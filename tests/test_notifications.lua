local channels = require "util_notify_channels"
local response = '{"code":403,"errcode":403,"ok":false,"error":"denied"}'
http = { request = function() return { wait = function() return 200, {}, response end } end }
local configs = {
    feishu = { url = "https://example.invalid" }, dingding = { url = "https://example.invalid" },
    wecom = { url = "https://example.invalid" }, gotify = { url = "https://example.invalid" },
    telegram = { bot_token = "test", chat_id = "test" }, bark = { key = "test" },
    vocechat = { server = "https://example.invalid", api_key = "test", target_id = 0 }
}
for name, config in pairs(configs) do
    assert(not channels.send({ type = name, config = config }, "test", {}), "business failure accepted: " .. name)
end
response = '{"code":0}'
assert(channels.send({ type = "feishu", config = configs.feishu }, "test", {}))
response = '123'
assert(channels.send({ type = "vocechat", config = configs.vocechat }, "test", {}))
response = '{"code":0}'
assert(not channels.send({ type = "unknown", config = {} }, "test", {}))
assert(not channels.send({ type = "feishu", config = {} }, "test", {}))
cfg.NOTIFY = { channels = {
    { enabled = true, type = "feishu", config = configs.feishu },
    { enabled = true, type = "telegram", config = configs.telegram }
} }
package.loaded.util_notify = nil
assert(not require("util_notify").test_channel(), "partial failure was reported as success")

-- HTTP 非 2xx 失败必须保留状态码与响应摘要，不能因错误解包丢失为 nil。
local http_code = 500
response = "server exploded"
http = { request = function() return { wait = function() return http_code, {}, response end } end }
for name, config in pairs(configs) do
    local ok, err = channels.send({ type = name, config = config }, "test", {})
    assert(not ok, "HTTP 500 accepted as success: " .. name)
    assert(type(err) == "string" and err:find("HTTP 500", 1, true) and err:find("server exploded", 1, true),
        "HTTP 500 error detail lost for " .. name .. ": " .. tostring(err))
end

http_code, response = -8, nil
local ok_timeout, err_timeout = channels.send({ type = "feishu", config = configs.feishu }, "test", {})
assert(not ok_timeout and err_timeout == "HTTP -8", "timeout error detail mismatch: " .. tostring(err_timeout))

-- VoceChat 串口日志默认对 api_key 与正文脱敏；仅在 LOG.debug_secrets=true 时输出原文。
local logged = {}
local orig_info = log.info
log.info = function(...) logged[#logged + 1] = table.concat({ ... }, " ") end
http_code, response = 200, "123"
local secret_key = "vocechat-super-secret-api-key"
cfg.LOG = { debug_secrets = false }
assert(channels.send({ type = "vocechat", config = {
    server = "https://example.invalid", api_key = secret_key, target_id = 1
} }, "sms_received", { direction = "inbound", sender = "10086", content = "OTP-998877" }))
local masked_joined = table.concat(logged, "\n")
assert(not masked_joined:find(secret_key, 1, true), "VoceChat api_key leaked in default logs")
assert(not masked_joined:find("OTP-998877", 1, true), "VoceChat body leaked in default logs")

logged = {}
cfg.LOG = { debug_secrets = true }
assert(channels.send({ type = "vocechat", config = {
    server = "https://example.invalid", api_key = secret_key, target_id = 1
} }, "sms_received", { direction = "inbound", sender = "10086", content = "OTP-998877" }))
local reveal_joined = table.concat(logged, "\n")
assert(reveal_joined:find(secret_key, 1, true), "debug_secrets=true did not log api_key")
assert(reveal_joined:find("OTP-998877", 1, true), "debug_secrets=true did not log body")
log.info = orig_info
