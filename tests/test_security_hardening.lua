-- 验证 P1 安全加固：MQTTS/TLS、命令时间窗防重放与 fail-closed 鉴权、日志脱敏、SMTP 防注入。

-- ===== 1. util_mqtt_client: MQTTS/TLS 配置、fail-closed 与下行日志脱敏 =====
local inbox = {}
function sys.sendMsg(name, event, ...)
    inbox[name] = inbox[name] or {}
    inbox[name][#inbox[name] + 1] = { event, ... }
    sys.publish("task:" .. name)
end
function sys.waitMsg(name)
    inbox[name] = inbox[name] or {}
    while #inbox[name] == 0 do sys.waitUntil("task:" .. name) end
    return table.remove(inbox[name], 1)
end
function sys.cleanMsg(name) inbox[name] = {} end
function sys.taskInitEx(fn) return sys.taskInit(fn) end
package.loaded.util_net.is_ready = function() return true end
package.loaded.util_status = {
    device_id = function() return "sec-dev" end, now = function() return 1700000000 end,
    snapshot = function() return {} end, down_topic = function() return "air8000/sec-dev/down/command" end,
    online_topic = function() return "air8000/sec-dev/status" end,
    up_topic = function(event) return "air8000/sec-dev/up/" .. event end
}

local function run_mqtt_case(mqtt_cfg, files)
    tasks, subscriptions, events, inbox = {}, {}, {}, {}
    local created, callback = {}, nil
    local client = {}
    function client:auth() return true end
    function client:on(cb) callback = cb end
    function client:keepalive() end
    function client:will() end
    function client:subscribe() callback(self, "suback", true); return true end
    function client:connect() callback(self, "conack"); return true end
    function client:publish() return 1 end
    function client:disconnect() end
    function client:close() end
    mqtt = {
        create = function(adapter, host, port, ssl)
            created[#created + 1] = { adapter = adapter, host = host, port = port, ssl = ssl }
            return client
        end
    }
    local orig_read = io.readFile
    io.readFile = function(path) return files and files[path] or nil end
    cfg.MQTT = mqtt_cfg
    package.loaded.util_mqtt_client = nil
    local transport = require "util_mqtt_client"
    transport.start()
    run_for(0)
    io.readFile = orig_read
    return created, callback, client
end

-- 明文模式：不传 ssl，默认 2883
local created = run_mqtt_case({ enabled = true, host = "mqtt.example.com", tls = false })
assert(#created == 1 and created[1].port == 2883 and created[1].ssl == nil, "plain MQTT args mismatch")

-- MQTTS 加密不校验证书：传 true，默认 8883
created = run_mqtt_case({ enabled = true, host = "mqtt.example.com", tls = true })
assert(#created == 1 and created[1].port == 8883 and created[1].ssl == true, "MQTTS without cert args mismatch")

-- MQTTS 单向 CA 证书（文件路径读取）
created = run_mqtt_case(
    { enabled = true, host = "mqtt.example.com", tls = true, server_cert = "/luadb/ca.crt" },
    { ["/luadb/ca.crt"] = "-----BEGIN CERTIFICATE-----\nMOCK\n-----END CERTIFICATE-----" }
)
assert(#created == 1 and type(created[1].ssl) == "table"
    and created[1].ssl.server_cert:find("MOCK", 1, true), "MQTTS CA cert table mismatch")

-- 证书读取失败：fail-closed，严禁降级为明文或无校验连接
created = run_mqtt_case({ enabled = true, host = "mqtt.example.com", tls = true, server_cert = "/luadb/missing.crt" }, {})
assert(#created == 0, "missing TLS cert must fail closed")

-- 仅提供 client_cert 缺少 client_key：fail-closed
created = run_mqtt_case({
    enabled = true, host = "mqtt.example.com", tls = true,
    client_cert = "-----BEGIN CERTIFICATE-----\nCLI\n-----END CERTIFICATE-----"
})
assert(#created == 0, "incomplete mutual TLS config must fail closed")

-- 下行 recv 串口日志默认脱敏 token；开启 debug_secrets=true 后输出原文
local _, cb, cli = run_mqtt_case({ enabled = true, host = "mqtt.example.com", tls = true })
local logs = {}
local orig_info = log.info
log.info = function(...)
    local parts = {}
    for i = 1, select("#", ...) do parts[i] = tostring(select(i, ...)) end
    logs[#logs + 1] = table.concat(parts, " ")
end
local secret_token = "ultra-secret-downlink-token"
local payload = json.encode({ command_id = "c1", command = "report_status", auth = { token = secret_token } })
cfg.LOG = { debug_secrets = false }
cb(cli, "recv", "air8000/sec-dev/down/command", payload)
assert(not table.concat(logs, "\n"):find(secret_token, 1, true), "MQTT downlink token leaked in default log")
assert(table.concat(logs, "\n"):find('"token":"***"', 1, true), "MQTT downlink token not masked")

logs = {}
cfg.LOG = { debug_secrets = true }
cb(cli, "recv", "air8000/sec-dev/down/command", payload)
assert(table.concat(logs, "\n"):find(secret_token, 1, true), "debug_secrets=true did not preserve downlink token")
log.info = orig_info

-- ===== 2. util_commands: fail-closed 鉴权与时间窗防重放 =====
tasks, subscriptions, events, storage = {}, {}, {}, {}
package.loaded.util_status = nil
local exec_count = 0
package.loaded.util_sms = { send = function() exec_count = exec_count + 1; return true end }

local function last_cmd_result()
    local list = results("command_result")
    return list[#list]
end

-- COMMAND_AUTH.enabled 未显式设置（nil）且无 token -> fail-closed 必须拒绝
cfg.COMMAND_AUTH = {}
cfg.MQTT = { enabled = true, host = "mqtt.example.com" }
package.loaded.util_commands = nil
local commands = require "util_commands"
commands.handle({ command_id = "nil-auth", command = "send_sms", args = { receiver = "10001", content = "a" } })
assert(exec_count == 0 and last_cmd_result().error == "CMD_AUTH_FAILED", "nil COMMAND_AUTH.enabled bypassed auth")

-- 仅在显式 enabled=false 且无 token 时允许跳过鉴权
cfg.COMMAND_AUTH = { enabled = false }
commands.handle({ command_id = "explicit-off", command = "send_sms", args = { receiver = "10001", content = "a" } })
assert(exec_count == 1 and last_cmd_result().success == true, "explicit disabled auth failed")

-- 时间窗防重放校验（设备已完成 SNTP 校时）
local now = os.time()
assert(now >= 1577808000, "test host clock expected to be valid")
cfg.COMMAND_AUTH = { enabled = true, token = "sec-token", max_clock_skew_sec = 300, require_timestamp = false }

-- 过期 ts 被拒
commands.handle({ command_id = "stale-1", command = "send_sms", args = { receiver = "10001", content = "a" },
    auth = { token = "sec-token" }, ts = now - 600 })
assert(exec_count == 1 and last_cmd_result().error == "command timestamp expired", "expired ts accepted")

-- 未来超窗 ts 被拒
commands.handle({ command_id = "future-1", command = "send_sms", args = { receiver = "10001", content = "a" },
    auth = { token = "sec-token" }, ts = now + 600 })
assert(exec_count == 1 and last_cmd_result().error == "command timestamp expired", "future ts accepted")

-- 非法格式 ts 被拒
commands.handle({ command_id = "bad-ts", command = "send_sms", args = { receiver = "10001", content = "a" },
    auth = { token = "sec-token" }, ts = "not-a-number" })
assert(exec_count == 1 and last_cmd_result().error == "invalid command timestamp", "invalid ts accepted")

-- 合法窗口内 ts 放行
commands.handle({ command_id = "fresh-1", command = "send_sms", args = { receiver = "10001", content = "a" },
    auth = { token = "sec-token" }, ts = now - 10 })
assert(exec_count == 2 and last_cmd_result().success == true, "valid ts rejected")

-- require_timestamp=true 时缺少 ts 被拒
cfg.COMMAND_AUTH.require_timestamp = true
commands.handle({ command_id = "missing-ts", command = "send_sms", args = { receiver = "10001", content = "a" },
    auth = { token = "sec-token" } })
assert(exec_count == 2 and last_cmd_result().error == "command timestamp required", "missing ts accepted when required")

-- ===== 3. lib_smtp: CRLF 头注入与 DATA 行首点转义防护 =====
tasks, subscriptions, events = {}, {}, {}
local connects, sent_packets = 0, {}
string.toBase64 = function(s) return "BASE64(" .. #s .. ")" end
zbuff = {
    create = function()
        local buf = { data = "" }
        function buf:used() return #self.data end
        function buf:toStr() return self.data end
        function buf:del() self.data = "" end
        return buf
    end
}
socket = {
    LINK = 1, ON_LINE = 2, EVENT = 3, TX_OK = 4, CLOSE = 5,
    create = function(_, cb) return { cb = cb } end,
    debug = function() end,
    config = function() end,
    wait = function() end,
    close = function() end,
    rx = function(_, rxbuf) rxbuf.data = "250 OK\r\n" end,
    tx = function(_, packet) sent_packets[#sent_packets + 1] = packet end,
    connect = function(netc)
        connects = connects + 1
        defer(10, function()
            for _ = 1, 7 do
                netc.cb(netc, socket.EVENT, 0)
                sys.wait(10)
            end
        end)
        return true
    end
}

local lib_smtp = require "lib_smtp"
local base_smtp = {
    host = "smtp.example.com", port = 465, username = "u", password = "p",
    mail_from = "from@example.com", mail_to = "to@example.com", tls_enable = true
}

-- 非法换行符 / 尖括号直接拒绝，不发起连接
local released = 0
socket.release = function() released = released + 1 end
local r1 = lib_smtp.send("hi", "ok", {
    host = "smtp.example.com\r\nRSET", port = 465, username = "u", password = "p",
    mail_from = "from@example.com", mail_to = "to@example.com"
})
assert(not r1.success and connects == 0, "CRLF in host not rejected")

local r2 = lib_smtp.send("hi", "ok", {
    host = "smtp.example.com", port = 465, username = "u", password = "p",
    mail_from = "from@example.com>\r\nRCPT TO:<evil@example.com", mail_to = "to@example.com"
})
assert(not r2.success and connects == 0, "CRLF/angle bracket in mail_from not rejected")

local r3 = lib_smtp.send("hi", "ok", {
    host = "smtp.example.com", port = 465, username = "u", password = "p",
    mail_from = "from@example.com", mail_to = "to@example.com\nBcc: evil@example.com"
})
assert(not r3.success and connects == 0, "CRLF in mail_to not rejected")

-- Subject 含 CRLF 注入企图与正文含裸 \n 与行首 '.'，并验证默认脱敏不泄漏短信正文且释放 socket
local smtp_logs = {}
local saved_info = log.info
log.info = function(...)
    local parts = {}
    for i = 1, select("#", ...) do parts[i] = tostring(select(i, ...)) end
    smtp_logs[#smtp_logs + 1] = table.concat(parts, " ")
end
cfg.LOG = { debug_secrets = false }
local smtp_result
sys.taskInit(function()
    smtp_result = lib_smtp.send("OTP-998877\n.\n.dot\nline4", "Alert\r\nBcc: evil@example.com", base_smtp)
end)
run_for(500)
log.info = saved_info
assert(smtp_result and smtp_result.success, "sanitized SMTP send failed")
assert(released == 1, "lib_smtp did not release socket after send")
assert(not table.concat(smtp_logs, "\n"):find("OTP-998877", 1, true), "SMTP body leaked in default serial log")
local wire = table.concat(sent_packets, "")
assert(not wire:find("\r\nBcc:", 1, true), "SMTP Subject CRLF header injection succeeded")
assert(wire:find("Subject: Alert Bcc: evil@example.com\r\n", 1, true), "SMTP Subject was not sanitized to single line")
assert(wire:find("OTP-998877\r\n..\r\n..dot\r\nline4\r\n.\r\n", 1, true), "SMTP body dot-stuffing / CRLF normalization failed")

-- ===== 4. 占位 command_token 拒绝、JSON 转义引号脱敏、轮询间隔边界与 Bark POST =====
local common = require "util_common"
local escaped_masked = common.mask_json_secrets('{"auth":{"token":"secret\\"tail","other":"ok"}}', false)
assert(not escaped_masked:find("secret", 1, true) and not escaped_masked:find("tail", 1, true),
    "mask_json_secrets leaked suffix after escaped quote: " .. escaped_masked)
assert(escaped_masked:find('"other":"ok"', 1, true), "mask_json_secrets corrupted adjacent field")

cfg.COMMAND_AUTH = { enabled = true, token = "change-me-strong-token" }
commands.handle({ command_id = "placeholder-1", command = "send_sms", args = { receiver = "10001", content = "a" },
    auth = { token = "change-me-strong-token" }, ts = os.time() })
assert(exec_count == 2 and last_cmd_result().error == "CMD_AUTH_FAILED", "placeholder command_token must be rejected")

package.loaded.util_sms = nil
local real_sms = require "util_sms"
assert(not real_sms.set_poll_interval("nan"), "NaN poll interval accepted")
assert(not real_sms.set_poll_interval("inf"), "Inf poll interval accepted")
assert(not real_sms.set_poll_interval(9999), "too small poll interval accepted")
assert(not real_sms.set_poll_interval(86400001), "too large poll interval accepted")
assert(real_sms.set_poll_interval(60000), "valid poll interval rejected")

local bark_calls = {}
http = {
    request = function(method, url, headers, body)
        bark_calls[#bark_calls + 1] = { method = method, url = url, headers = headers, body = body }
        return { wait = function() return 200, {}, '{"code":200,"message":"success"}' end }
    end
}
local channels = require "util_notify_channels"
local bok = channels.send({ type = "bark", config = { endpoint = "https://api.day.app", key = "bark-secret-key" } },
    "sms_received", { direction = "inbound", sender = "10086", receiver = "13800000000", content = "code 123456" })
assert(bok and #bark_calls == 1 and bark_calls[1].method == "POST", "Bark should use POST")
assert(bark_calls[1].url == "https://api.day.app/push", "Bark URL should not embed key or body")
assert(not bark_calls[1].url:find("bark-secret-key", 1, true), "Bark key leaked in URL")
assert(bark_calls[1].body:find("bark-secret-key", 1, true), "Bark device_key missing from POST JSON body")
