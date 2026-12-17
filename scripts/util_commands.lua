--[[
@module  util_commands
@summary MQTT 和短信控制命令处理
@version 002.000.003
@date    2026.11.23
@usage
本模块处理 MQTT_DOWNLINK 与 SMS_CONTROL_COMMAND，支持 send_sms、switch_sim、
device_info、report_status、set_poll_interval、test_notify、scheduled_sms_sync、
prioritize_sim、reboot、reboot_schedule_sync；另有鉴权业务确认 sms_receipt，
不进入普通命令历史。
MQTT 命令必须携带 command_id，缺失时拒绝执行，避免 QoS1 重投绕过防重放。
白名单短信命令仅支持 #status、#switch_sim、#send_sms，其余 # 命令一律返回不支持。
]]

local config = require "config"
local status = require "util_status"
local sms_forwarder = require "util_sms"
local sim = require "util_sim"
local notify = require "util_notify"
local scheduler = require "util_scheduler"
local common = require "util_common"

local commands = {}
local started = false

local kv = require "util_kv"
local HISTORY_KEY = "command_history"
local MIN_VALID_TS = 1577808000
local DEFAULT_MAX_CLOCK_SKEW_SEC = 300
local history, history_valid = nil, true

local function command_result(command, success, error_message, extra)
    local payload = extra or {}
    payload.command_id = command.command_id
    payload.command = command.command or "unknown"
    payload.success = success == true
    payload.error = error_message
    payload.result_status = payload.result_status or (success and "success" or "failed")
    status.publish_event("command_result", payload)
    return payload
end

local function is_placeholder_token(value)
    if type(value) ~= "string" then return true end
    local lower = value:match("^%s*(.-)%s*$"):lower()
    if lower == "" or lower == "admin" or lower == "public" then return true end
    for _, prefix in ipairs({ "change-me", "your-", "example-", "replace-with", "<replace-with-" }) do
        if lower:sub(1, #prefix) == prefix then return true end
    end
    return false
end

local function constant_time_equals(a, b)
    if type(a) ~= "string" or type(b) ~= "string" or #a ~= #b then
        return false
    end
    local diff = 0
    for i = 1, #a do
        diff = diff | (a:byte(i) ~ b:byte(i))
    end
    return diff == 0
end

local function token_ok(command)
    local cfg = config.COMMAND_AUTH or {}
    local expected = cfg.token
    if type(expected) ~= "string" or expected == "" then expected = (config.MQTT or {}).command_token end
    -- fail-closed：仅在显式配置 enabled = false 且未设置 token 时才允许跳过鉴权。
    if cfg.enabled == false and (not expected or expected == "") then return true end
    if is_placeholder_token(expected) then
        log.error("commands", "reject command because command_token is empty or placeholder")
        return false
    end
    return type(command.auth) == "table" and constant_time_equals(command.auth.token, expected)
end

-- 防重放时间窗口校验：设备已完成 SNTP 校时后，拦截过期或格式非法的 ts。
local function timestamp_ok(command)
    local cfg = config.COMMAND_AUTH or {}
    local max_skew = cfg.max_clock_skew_sec
    if max_skew == nil then max_skew = DEFAULT_MAX_CLOCK_SKEW_SEC end
    max_skew = tonumber(max_skew) or DEFAULT_MAX_CLOCK_SKEW_SEC
    if max_skew <= 0 then return true end
    local now = tonumber(os.time and os.time() or nil) or 0
    if now < MIN_VALID_TS then return true end
    if command.ts == nil then
        if cfg.require_timestamp == true then
            return false, "command timestamp required"
        end
        return true
    end
    if type(command.ts) ~= "number" or command.ts ~= command.ts then
        return false, "invalid command timestamp"
    end
    if math.abs(now - command.ts) > max_skew then
        return false, "command timestamp expired"
    end
    return true
end

-- 白名单比较使用号码比较键，兼容收件号码带 +86/0086 前缀的情况。
local function is_whitelisted(sender)
    local key = common.number_key(sender)
    if key == "" then return false end
    for _, number in ipairs(config.SMS_CONTROL_WHITELIST_NUMBERS or {}) do
        if common.number_key(number) == key then return true end
    end
    return false
end

local function load_history()
    if history then return end
    history, history_valid = kv.load(HISTORY_KEY, {})
    if type(history) ~= "table" then history, history_valid = {}, false end
    -- 上次启动未完成的命令可能已经发信，不能再次执行。
    for _, record in ipairs(history) do
        if record.state == "processing" then
            record.state = "unknown"
            record.result = { command_id = record.id, command = record.command,
                success = false, result_status = "unknown", error = "device restarted during execution" }
        end
    end
end

local function save_history()
    local ok, err = kv.save(HISTORY_KEY, history)
    if not ok then log.error("commands", "history save failed", tostring(err)) end
    return ok
end

-- 历史满时优先淘汰最旧的终态记录；全部为 unknown 时淘汰最旧 unknown 兜底，
-- 防止发送超时/执行中重启累积的 unknown 记录永久阻塞所有命令（包括 reboot）。
-- 本次启动仍在执行的 processing 记录永不淘汰。
local function evict_history_slot()
    local oldest_unknown
    for i, item in ipairs(history) do
        if item.state ~= "processing" and item.state ~= "unknown" then
            table.remove(history, i)
            return true
        end
        if item.state == "unknown" and not oldest_unknown then oldest_unknown = i end
    end
    if oldest_unknown then
        local dropped = table.remove(history, oldest_unknown)
        log.warn("commands", "history full, evict oldest unknown record", dropped.id, dropped.command)
        return true
    end
    return false
end

local function status_handler()
    status.publish()
    return true, nil, { status = status.snapshot() }
end

-- 路由只定义一次；各入口鉴权后统一执行、捕获异常和上报。
local HANDLERS = {
    send_sms = function(command)
        local ok, err, result, detail = sms_forwarder.send(command.args.receiver, command.args.content,
            command.command_id, command.args)
        detail = detail or {}
        return ok, err, { sim_id = command.args.sim_id,
            schedule_task_id = command.args.schedule_task_id, schedule_name = command.args.schedule_name,
            schedule_task_uuid = command.args.schedule_task_uuid, revision = command.args.revision,
            retryable = detail.retryable == true, error_code = detail.error_code, iccid = detail.iccid,
            result_status = result == "unknown" and "unknown" or nil }
    end,
    switch_sim = function(command)
        local args = command.args
        local target = common.normalize_sim_id(args.sim_id or args.sim or args.target)
        if target == nil then return false, "invalid sim_id" end
        return sim.switch_sim(target)
    end,
    device_info = status_handler,
    report_status = status_handler,
    set_poll_interval = function(command)
        local interval = tonumber(command.args.interval_ms or command.args.interval)
        local ok, err = sms_forwarder.set_poll_interval(interval)
        return ok, err, { interval_ms = interval }
    end,
    prioritize_sim = function(command) return sms_forwarder.prioritize_sim(command.args) end,
    test_notify = function(command)
        local channel = command.args.channel or command.args.type
        local ok, err = notify.test_channel(channel)
        return ok, err, { channel = channel }
    end,
    scheduled_sms_sync = function(command)
        local ok, err, count = scheduler.sync_tasks(command.args.tasks, command.args.sync_version)
        return ok, err, { task_count = count or 0, sync_version = command.args.sync_version }
    end,
    reboot_schedule_sync = function(command)
        local ok, err = scheduler.sync_reboot(command.args)
        return ok, err, { version = command.args.version, reboot_schedule = scheduler.reboot_schedule() }
    end,
    reboot = function()
        if not rtos or not rtos.reboot then return false, "reboot unavailable" end
        return true, nil, { restart = true }
    end,
}

-- 执行处理器并持久化、上报结果；返回处理器是否成功。
local function run_and_report(record, command, source, handler)
    local ran, ok, err, extra = pcall(handler, command)
    if not ran then
        err, ok, extra = tostring(ok), false, { result_status = "unknown" }
        log.error("commands", "execution exception", command.command_id, err)
    end
    extra = extra or {}
    extra.source = source
    extra.command_id, extra.command = command.command_id, command.command
    extra.success, extra.error = ok == true, err
    extra.result_status = extra.result_status or (ok and "success" or "failed")
    record.state, record.result = extra.result_status, extra
    save_history()
    status.publish_event("command_result", extra)
    return ok == true
end

local function execute(command, source)
    if type(command.args) ~= "table" or type(command.command) ~= "string" then
        command_result(command, false, "invalid command or args")
        return
    end
    load_history()
    if not history_valid then
        command_result(command, false, "command history is unreadable; execution blocked")
        return
    end
    for _, record in ipairs(history) do
        if record.id == command.command_id then
            if record.result then
                status.publish_event("command_result", record.result)
            else
                command_result(command, false, "command is already processing", { result_status = "processing" })
            end
            return
        end
    end
    local handler = HANDLERS[command.command]
    if not handler then
        command_result(command, false, config.ERRORS.CMD_UNSUPPORTED.msg)
        return
    end
    local limit = math.max(1, tonumber((config.COMMAND_AUTH or {}).history_limit) or 64)
    while #history >= limit do
        if not evict_history_slot() then
            command_result(command, false, "command history full")
            return
        end
    end
    local record = { id = command.command_id, command = command.command, state = "processing" }
    history[#history + 1] = record
    if not save_history() then
        table.remove(history)
        command_result(command, false, "command history unavailable; execution blocked")
        return
    end
    log.info("commands", "execute", source, command.command, command.command_id)
    if command.command ~= "reboot" then
        run_and_report(record, command, source, handler)
        return
    end

    -- 手动重启与定时重启一致：持 SIM 互斥贯穿回执、延时和重启，避免打断发信/切卡。
    local entered = false
    local _, lock_err = sim.with_operation(function()
        entered = true
        if run_and_report(record, command, source, handler) then
            sys.wait((config.INTERVALS or {}).reboot_delay_ms or 3000)
            rtos.reboot()
        end
        return true
    end)
    if not entered then
        log.warn("commands", "reboot blocked by SIM operation", command.command_id, tostring(lock_err))
        run_and_report(record, command, source, function()
            return false, lock_err or "SIM busy", { retryable = true }
        end)
    end
end

function commands.handle(command)
    if type(command) ~= "table" then return end
    command.command_id = command.command_id or command.id
    if command.command_id ~= nil and (type(command.command_id) ~= "string" or #command.command_id > 160) then return end
    command.args = command.args or {}
    if command.device_id and command.device_id ~= status.device_id() and command.device_id ~= "*" then return end
    if not token_ok(command) then
        command_result(command, false, config.ERRORS.CMD_AUTH_FAILED.msg)
        return
    end
    -- sms_receipt 按 message_id 幂等，不进入命令历史，因此不要求 command_id。
    if command.command == "sms_receipt" then
        sms_forwarder.receipt(command.args)
        return
    end
    -- 缺少 command_id 时设备无法防重放，QoS1 重投会再次执行副作用，直接拒绝。
    if type(command.command_id) ~= "string" or command.command_id == "" then
        log.warn("commands", "reject command without command_id", tostring(command.command))
        command_result(command, false, "command_id required")
        return
    end
    local ts_valid, ts_err = timestamp_ok(command)
    if not ts_valid then
        log.warn("commands", "reject command timestamp", tostring(command.command_id), tostring(ts_err))
        command_result(command, false, ts_err)
        return
    end
    execute(command, "mqtt")
end

local function mqtt_downlink_handler(topic, payload, metas)
    local ok, command = pcall(json.decode, payload or "")
    if not ok or type(command) ~= "table" then
        log.warn("commands", "invalid json", topic)
        return
    end
    sys.taskInit(commands.handle, command)
end

-- 短信命令操作符 -> 内部命令名映射表
-- 白名单短信命令仅保留三个核心控制入口，其余能力通过 MQTT 命令下发。
local SMS_CMD_MAP = {
    send_sms = "send_sms",
    switch_sim = "switch_sim",
    status = "report_status",
}

local function parse_sms_command(sender, text)
    text = tostring(text or "")
    local op, rest = text:match("^%s*#([%w_]+)%s*(.-)%s*$")
    if not op then
        return nil
    end

    local cmd_name = SMS_CMD_MAP[op]
    if not cmd_name then
        -- 不在映射表内的操作符不得透传为内部命令名。
        return { command_id = status.message_id("sms-cmd"), command = op, args = {}, unsupported = true }
    end

    -- send_sms 需要特殊解析 receiver 和 content
    if op == "send_sms" then
        local receiver, content = rest:match("^(%S+)%s+(.+)$")
        return { command_id = status.message_id("sms-cmd"), command = cmd_name, args = { receiver = receiver, content = content } }
    end

    local args = op == "switch_sim" and { sim_id = rest } or {}
    return { command_id = status.message_id("sms-cmd"), command = cmd_name, args = args }
end

local function sms_control_handler(sender, text, message_id)
    local command = parse_sms_command(sender, text)
    if not command then
        return
    end
    if message_id then command.command_id = "sms-control:" .. message_id end
    if not is_whitelisted(sender) then
        log.warn("commands", "短信命令被拒绝", sender)
        command_result(command, false, config.ERRORS.CMD_NOT_WHITELISTED.msg, { sender = sender })
        return
    end
    if command.unsupported then
        log.warn("commands", "不支持的短信命令", sender, command.command)
        command_result(command, false, config.ERRORS.CMD_UNSUPPORTED.msg, { sender = sender, source = "sms" })
        return
    end
    -- 白名单鉴权成功后直接进入统一执行器，来源只由内部入口指定。
    sys.taskInit(execute, command, "sms")
end

function commands.start()
    if started then
        return
    end
    started = true
    sys.subscribe("MQTT_DOWNLINK", mqtt_downlink_handler)
    sys.subscribe("SMS_CONTROL_COMMAND", sms_control_handler)
end

return commands
