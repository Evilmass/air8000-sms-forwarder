--[[
@module  util_notify_channels
@summary 设备端兜底通知的渠道实现与 HTTP 工具
@version 002.000.001
@date    2026.09.14
@usage
被 util_notify.lua 复用，只负责「事件负载 -> 各渠道发送」：

支持 feishu / dingding / wecom / telegram / bark / gotify / vocechat / smtp
共 8 种渠道，注册表见 channels.senders，新增渠道只需增加一个 send_xxx 函数
并在此登记，无需修改调用方分支逻辑。

本模块不维护通知队列和重试状态，队列与重试由 util_notify.lua 负责。
]]

local config = require "config"
local common = require "util_common"

local channels = {}

local function debug_secrets_enabled()
    return ((config.LOG or {}).debug_secrets) == true
end

local DEFAULT_BROWSER_HEADERS = {
    ["User-Agent"] =
    "Mozilla/5.0 (Windows NT 10.0; Win64; x64) AppleWebKit/537.36 (KHTML, like Gecko) Chrome/131.0.0.0 Safari/537.36",
    ["Accept"] = "application/json, text/plain, */*",
    ["Accept-Language"] = "zh-CN,zh;q=0.9,en;q=0.8",
    ["Cache-Control"] = "no-cache",
    ["Pragma"] = "no-cache",
    ["Connection"] = "keep-alive",
}

local function notify_timeout_ms()
    return (config.NOTIFY or {}).timeout_ms
end

-- ========== HTTP 工具 ==========

local function urlEncode(s)
    -- LuatOS 简单 URL 编码（仅编码特殊字符）
    s = tostring(s)
    local function hex(c)
        return string.format("%%%02X", string.byte(c))
    end
    s = s:gsub("\n", "\\n")
    s = s:gsub("\r", "\\r")
    s = s:gsub("([^%w%.%-%_%~])", hex)
    return s
end

local function copy_headers(headers)
    local result = {}
    if type(headers) == "table" then
        for k, v in pairs(headers) do
            result[tostring(k)] = tostring(v)
        end
    end
    return result
end

local function has_header(headers, name)
    local target = tostring(name):lower()
    for k, _ in pairs(headers or {}) do
        if tostring(k):lower() == target then
            return true
        end
    end
    return false
end

local function set_header_if_missing(headers, name, value)
    if not has_header(headers, name) and value ~= nil and value ~= "" then
        headers[name] = tostring(value)
    end
end

local function referer_for(url)
    local origin = tostring(url or ""):match("^(https?://[^/]+)")
    if origin then
        return origin .. "/"
    end
    return ""
end

local function build_headers(url, custom_headers, content_type)
    local headers = copy_headers(custom_headers)
    if content_type then
        set_header_if_missing(headers, "Content-Type", content_type)
    end
    for k, v in pairs(DEFAULT_BROWSER_HEADERS) do
        set_header_if_missing(headers, k, v)
    end
    set_header_if_missing(headers, "Referer", referer_for(url))
    return headers
end

local function channel_headers(ch, extra)
    local headers = {}
    if type(extra) == "table" then
        for k, v in pairs(extra) do
            headers[tostring(k)] = tostring(v)
        end
    end
    if ch and ch.config and type(ch.config.headers) == "table" then
        for k, v in pairs(ch.config.headers) do
            headers[tostring(k)] = tostring(v)
        end
    end
    return headers
end

local function http_post(url, headers, body, timeout)
    local opts = { timeout = timeout or 10000 }
    local req_headers = build_headers(url, headers)
    local code, _, resp = http.request("POST", url, req_headers, body, opts).wait()
    local ok = type(code) == "number" and code >= 200 and code < 300
    if ok then
        return true, nil, resp
    end
    -- 失败时返回 HTTP code + response body 作为详细错误信息
    local err_detail = "HTTP " .. tostring(code)
    if type(resp) == "string" and #resp > 0 then
        err_detail = err_detail .. " | " .. tostring(resp):sub(1, 300)
    end
    return false, err_detail, resp
end

local function http_post_form(url, form, timeout, headers)
    local parts = {}
    for k, v in pairs(form) do
        parts[#parts + 1] = urlEncode(k) .. "=" .. urlEncode(tostring(v))
    end
    local body = table.concat(parts, "&")
    local req_headers = build_headers(url, headers, "application/x-www-form-urlencoded")
    return http_post(url, req_headers, body, timeout)
end

-- ========== 通知文本格式化 ==========

local function fmt_text(event_type, payload)
    local lines = {}
    lines[#lines + 1] = (config.DEVICE_MODEL or "Air8000") .. " " .. tostring(event_type)
    if type(payload) == "table" then
        -- 短信事件：不要求 content 非空才进入，避免空短信落到错误分支
        if payload.direction and payload.sender then
            local dir = payload.direction == "inbound" and "收" or "发"
            local sim_slot = tonumber(payload.sim_id)
            local sim_label = "SIM " .. (sim_slot and sim_slot or "?")
            if payload.carrier_name and payload.carrier_name ~= "" then
                sim_label = sim_label .. " | " .. tostring(payload.carrier_name)
            end
            lines[#lines + 1] = "[" .. dir .. "信] | " .. sim_label .. " | " .. tostring(payload.receiver or "?")
            lines[#lines + 1] = "[发送方] | " .. tostring(payload.sender)
            lines[#lines + 1] = tostring(payload.content or "(无内容)")
        elseif payload.device_id then
            lines[#lines + 1] = "设备: " .. tostring(payload.device_id)
            if payload.sim_id then
                lines[#lines + 1] = "SIM: " .. tostring(payload.sim_id)
            end
            if payload.msisdn then
                lines[#lines + 1] = "手机号码: " .. tostring(payload.msisdn)
            end
            if payload.iccid then
                lines[#lines + 1] = "ICCID: " .. tostring(payload.iccid)
            end
            if payload.imsi then
                lines[#lines + 1] = "IMSI: " .. tostring(payload.imsi)
            end
            lines[#lines + 1] = "网络: " .. tostring(payload.network or "?")
            if payload.ip then
                lines[#lines + 1] = "IP: " .. tostring(payload.ip)
            end
            if payload.csq then
                lines[#lines + 1] = "信号: " .. tostring(payload.csq)
            end
            if payload.mobile_status then
                lines[#lines + 1] = "注册状态: " .. tostring(payload.mobile_status)
            end
            if payload.message then
                lines[#lines + 1] = tostring(payload.message)
            end
        else
            -- 通用事件：用于通知渠道测试和未专门格式化的事件。
            for k, v in pairs(payload) do
                if type(k) == "string" and k ~= "ts" and k ~= "event" and k ~= "device_model" then
                    local val = type(v) == "table" and json.encode(v) or tostring(v)
                    lines[#lines + 1] = tostring(k) .. ": " .. val
                end
            end
        end
    end
    return table.concat(lines, "\n")
end

local function fmt_event_markdown(event_type, payload)
    local t = type(payload) == "table" and payload or {}
    local lines = {}
    lines[#lines + 1] = "**" .. (config.DEVICE_MODEL or "Air8000") .. " · " .. tostring(event_type) .. "**"

    -- 短信事件
    if t.direction and t.sender then
        local dir = t.direction == "inbound" and "[收信]" or "[发信]"
        local sim_slot = tonumber(t.sim_id)
        local sim_label = "SIM `" .. (sim_slot and sim_slot or "?") .. "`"
        if t.carrier_name and t.carrier_name ~= "" then
            sim_label = sim_label .. " | `" .. tostring(t.carrier_name) .. "`"
        end
        lines[#lines + 1] = ""
        lines[#lines + 1] = "> " .. dir .. " | " .. sim_label .. " | `" .. tostring(t.receiver or "?") .. "`"
        lines[#lines + 1] = "> [发送方] | `" .. tostring(t.sender) .. "`"
        lines[#lines + 1] = ""
        local sms_content = tostring(t.content or "")
        if sms_content == "" then
            lines[#lines + 1] = "> *(无内容)*"
        else
            -- 逐行引用，兼容 VoceChat 的 Markdown 渲染（代码块可能不渲染）
            for line in sms_content:gmatch("[^\r\n]+") do
                lines[#lines + 1] = "> " .. line
            end
        end

        -- 设备状态事件
    elseif t.device_id then
        lines[#lines + 1] = ""
        lines[#lines + 1] = "| 项目 | 值 |"
        lines[#lines + 1] = "|------|-----|"
        lines[#lines + 1] = "| 设备 | `" .. tostring(t.device_id) .. "` |"
        if t.sim_id then
            lines[#lines + 1] = "| SIM | `" .. tostring(t.sim_id) .. "` |"
        end
        if t.msisdn then
            lines[#lines + 1] = "| 手机号码 | `" .. tostring(t.msisdn) .. "` |"
        end
        if t.iccid then
            lines[#lines + 1] = "| ICCID | `" .. tostring(t.iccid) .. "` |"
        end
        if t.imsi then
            lines[#lines + 1] = "| IMSI | `" .. tostring(t.imsi) .. "` |"
        end
        if t.network then
            lines[#lines + 1] = "| 网络 | `" .. tostring(t.network) .. "` |"
        end
        if t.ip then
            lines[#lines + 1] = "| IP | `" .. tostring(t.ip) .. "` |"
        end
        if t.csq then
            lines[#lines + 1] = "| 信号 CSQ | `" .. tostring(t.csq) .. "` |"
        end
        if t.mobile_status then
            lines[#lines + 1] = "| 注册状态 | `" .. tostring(t.mobile_status) .. "` |"
        end
        -- 通用事件：遍历 payload 键值
    else
        local count = 0
        for k, v in pairs(t) do
            if type(k) == "string" and k ~= "ts" then
                count = count + 1
                if count == 1 then
                    lines[#lines + 1] = ""
                end
                local val = type(v) == "table" and json.encode(v) or tostring(v)
                lines[#lines + 1] = "> **" .. k .. "**: `" .. val .. "`"
            end
        end
    end

    return table.concat(lines, "\n")
end

-- ========== 各渠道发送逻辑 ==========

local function check_response(channel, ok, resp, err)
    if not ok then return false, err end
    local parsed, data = pcall(json.decode, resp or "")
    if parsed and channel == "vocechat" and type(data) == "number" and data == math.floor(data) then return true end
    if not parsed or type(data) ~= "table" then return false, "invalid JSON response" end
    local success = false
    if channel == "feishu" then success = (data.code or data.StatusCode) == 0
    elseif channel == "dingding" or channel == "wecom" then success = data.errcode == 0
    elseif channel == "telegram" then success = data.ok == true
    elseif channel == "bark" then success = data.code == 200
    elseif channel == "gotify" then success = type(data.id) == "number" and not data.error
    elseif channel == "vocechat" then success = data.code == 0 and not data.error end
    if success then return true end
    return false, tostring(data.msg or data.errmsg or data.description or data.error or "business response failed")
end

local function send_webhook_like(ch, event_type, payload)
    local url = ch.config.url or ch.config.webhook
    if not url or url == "" then
        return false, "missing url"
    end
    local body
    if ch.type == "feishu" then
        -- 飞书 v2 机器人 Webhook 格式: msg_type + content.text
        body = json.encode({
            msg_type = "text",
            content = { text = fmt_text(event_type, payload) },
        })
    else
        -- 钉钉 / 企业微信 / 通用 webhook 格式: msgtype + text.content
        body = json.encode({
            msgtype = "text",
            text = { content = fmt_text(event_type, payload) },
        })
    end
    local ok, err_detail, resp = http_post(
        url,
        channel_headers(ch, { ["Content-Type"] = "application/json" }),
        body,
        notify_timeout_ms()
    )
    return check_response(ch.type, ok, resp, err_detail)
end

local function send_gotify(ch, event_type, payload)
    local url = ch.config.url or ch.config.webhook
    if not url or url == "" then
        return false, "missing url"
    end
    local ok, err_detail, resp = http_post_form(
        url,
        {
            title = (config.DEVICE_MODEL or "Air8000") .. " " .. event_type,
            message = fmt_text(event_type, payload),
            priority = tonumber(ch.config.priority) or 5,
        },
        notify_timeout_ms(),
        channel_headers(ch)
    )
    return check_response(ch.type, ok, resp, err_detail)
end

local function send_telegram(ch, event_type, payload)
    local token = ch.config.bot_token
    local chat_id = ch.config.chat_id
    if not token or token == "" or not chat_id then
        return false, "missing bot_token or chat_id"
    end
    local url = "https://api.telegram.org/bot" .. token .. "/sendMessage"
    local body = json.encode({
        chat_id = chat_id,
        text = fmt_text(event_type, payload),
    })
    local ok, err_detail, resp = http_post(url, { ["Content-Type"] = "application/json" }, body,
        notify_timeout_ms())
    return check_response(ch.type, ok, resp, err_detail)
end

local function send_bark(ch, event_type, payload)
    local key = ch.config.key
    if not key or key == "" then
        return false, "missing key"
    end
    local endpoint = (ch.config.endpoint or "https://api.day.app"):gsub("/+$", "")
    local url = endpoint .. "/push"
    local body = json.encode({
        device_key = tostring(key),
        title = (config.DEVICE_MODEL or "Air8000") .. " " .. tostring(event_type),
        body = fmt_text(event_type, payload),
    })
    local ok, err_detail, resp = http_post(
        url,
        channel_headers(ch, { ["Content-Type"] = "application/json" }),
        body,
        notify_timeout_ms()
    )
    return check_response(ch.type, ok, resp, err_detail)
end

local function send_vocechat(ch, event_type, payload)
    -- 兼容 server 与 server_url 两种键名
    local server_url = (ch.config.server_url or ch.config.server or ""):gsub("/+$", "")
    local api_key = ch.config.api_key
    local target_type = (ch.config.target_type or "user"):lower()
    local target_id = ch.config.target_id
    local content_type = ch.config.content_type or "text/markdown"

    -- 参数校验
    local reveal = debug_secrets_enabled()
    if server_url == "" or not api_key or api_key == "" or not target_id or target_id == "" then
        log.warn("notify", "VoceChat配置不完整",
            "server_url=" .. tostring(server_url),
            "api_key=" .. common.mask_secret(api_key, reveal),
            "target_id=" .. tostring(target_id or "nil"))
        return false, "missing server_url, api_key or target_id"
    end

    if target_type ~= "user" and target_type ~= "group" then
        log.warn("notify", "VoceChat未知目标类型", target_type, "回退为user")
        target_type = "user"
    end

    -- 只支持 text/plain 与 text/markdown 两种 content type
    if content_type ~= "text/plain" and content_type ~= "text/markdown" then
        log.warn("notify", "VoceChat未知内容类型", content_type, "回退为text/markdown")
        content_type = "text/markdown"
    end

    -- 构造请求 URL
    local endpoint = target_type == "group" and "send_to_group" or "send_to_user"
    local url = server_url .. "/api/bot/" .. endpoint .. "/" .. tostring(target_id)

    -- 构造消息体：markdown 用格式化文本，plain 用纯文本
    local body
    if content_type == "text/markdown" then
        body = fmt_event_markdown(event_type, payload)
    else
        body = fmt_text(event_type, payload)
    end

    log.info("notify", "VoceChat发送中",
        "url=" .. url,
        "api_key=" .. common.mask_secret(api_key, reveal),
        "type=" .. target_type,
        "id=" .. tostring(target_id),
        "ct=" .. content_type,
        reveal and ("body=" .. tostring(body)) or ("body_len=" .. tostring(#tostring(body or ""))))

    local headers = {
        ["Content-Type"] = content_type,
        ["X-API-Key"] = api_key,
    }
    local timeout_ms = notify_timeout_ms() or 10000
    local ok, err_msg, resp = http_post(url, headers, body, timeout_ms)

    -- 官方 bot 接口返回 JSON 消息 ID，同时兼容已有代理的 code=0 响应。
    local final_err
    ok, final_err = check_response(ch.type, ok, resp, err_msg)
    if not ok then
        log.warn("notify", "VoceChat发送失败",
            "err=" .. tostring(final_err),
            "resp=" .. tostring(resp and resp:sub(1, 200) or "nil"))
    else
        log.info("notify", "VoceChat发送成功")
    end

    return ok, ok and nil or final_err
end

-- 根据事件类型和负载生成 SMTP 邮件主题
-- 配置中的 subject 非空时优先使用，否则自动生成中文标题
local function build_smtp_subject(event_type, payload, custom_subject)
    -- 自定义主题（非空字符串）优先
    if type(custom_subject) == "string" and custom_subject ~= "" then
        return custom_subject
    end

    local labels = {
        boot         = "设备启动通知",
        sms_received = "收到新短信",
        sms_sent     = "已发送短信",
    }
    local label = labels[event_type] or tostring(event_type)
    local subject = (config.DEVICE_MODEL or "Air8000") .. " " .. label

    -- 短信事件：附加发送方号码，方便邮件客户端按主题分类
    if payload and type(payload) == "table" and payload.sender then
        subject = subject .. " | " .. tostring(payload.sender)
    end

    return subject
end

local function send_smtp(ch, event_type, payload)
    local smtp_cfg = ch.config
    local host = smtp_cfg.host
    local to_addr = smtp_cfg.mail_to
    local from_addr = smtp_cfg.mail_from

    if not host or host == "" or not to_addr or to_addr == "" or not from_addr or from_addr == "" then
        log.warn("notify", "SMTP配置不完整")
        return false, "missing host, mail_to or mail_from"
    end

    -- 使用 lib_smtp 发送（参考 air780e-forwarder）
    local ok, lib_smtp = pcall(require, "lib_smtp")
    if not ok or not lib_smtp then
        log.warn("notify", "lib_smtp不可用")
        return false, "lib_smtp not available"
    end

    local smtp_config = {
        host = host,
        port = tonumber(smtp_cfg.port) or 465,
        username = smtp_cfg.username or "",
        password = smtp_cfg.password or "",
        mail_from = from_addr,
        mail_to = to_addr,
        tls_enable = smtp_cfg.tls_enable ~= false,
    }

    local subject = build_smtp_subject(event_type, payload, smtp_cfg.subject)
    local text = fmt_text(event_type, payload)
    local result = lib_smtp.send(text, subject, smtp_config)
    log.info("notify", "SMTP发送", result.success and "成功" or "失败",
        result.message or "",
        result.is_retry and "重试" or "")
    if result.success then
        return true
    end
    return false, result.message or "smtp failed"
end

-- ========== 渠道注册表 ==========

-- 渠道类型 -> 发送函数注册表。新增渠道只需增加一个 send_xxx 函数并在此登记，
-- 发送与测试共用这一张表，无需修改调用方分支逻辑。
channels.senders = {
    feishu = send_webhook_like,
    dingding = send_webhook_like,
    wecom = send_webhook_like,
    telegram = send_telegram,
    bark = send_bark,
    gotify = send_gotify,
    vocechat = send_vocechat,
    smtp = send_smtp,
}

--- 测试通知使用的固定负载
channels.test_payload = { message = "通知渠道测试" }

--- 发送结果日志，发送与重试路径共用
function channels.log_status(channel_type, ok, err)
    local name = tostring(channel_type or "unknown")
    if ok then
        log.info("notify", name .. " 渠道发送成功")
        return
    end
    log.warn("notify", name .. " 渠道发送失败，失败原因：" .. tostring(err or "unknown"))
end

--- 按渠道类型分发事件负载
--- @param ch table 渠道配置（含 type 与 config）
--- @param event_type string 事件类型
--- @param payload table 事件负载
--- @return boolean, string|nil
function channels.send(ch, event_type, payload)
    if type(ch) ~= "table" or type(ch.config) ~= "table" then return false, "invalid channel configuration" end
    local sender = channels.senders[ch.type]
    if sender then
        local ran, ok, err = pcall(sender, ch, event_type, payload)
        if not ran then return false, tostring(ok) end
        return ok == true, err
    end
    return false, "unsupported channel type: " .. tostring(ch.type)
end

--- 渠道类型是否受支持
--- @param channel_type string|nil
--- @return boolean
function channels.supports(channel_type)
    return channels.senders[tostring(channel_type or "")] ~= nil
end

return channels
