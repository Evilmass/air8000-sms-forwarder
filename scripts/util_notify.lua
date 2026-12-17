--[[
@module  util_notify
@summary 设备端多渠道通知（兜底直推的队列、重试与渠道启用解析）
@version 002.000.001
@date    2026.09.14
@usage
本模块默认关闭，正常通知由后端统一处理。启用后按 config.NOTIFY.channels
逐渠道入队，由 worker 任务串行发送并在失败时重试。

渠道实现与注册表位于 util_notify_channels.lua（feishu / dingding / wecom /
telegram / bark / gotify / vocechat / smtp 共 8 种）。本模块只负责：
渠道启用解析、事件白名单、fskv 持久化队列、重试与队列满丢弃策略。
]]

local config = require "config"
local kv = require "util_kv"
local channels = require "util_notify_channels"

local notify = {}
local started = false
local notify_queue = {}
local queue_loaded = false
local notify_seq = 0
local persist_failures, queue_overflow = 0, 0
local persistence_valid = true
local active_notify_item = nil
local fallbacks, fallbacks_loaded, fallbacks_valid = {}, false, true
local fallback_handler = nil
local fallback_reported = {}

local NOTIFY_QUEUE_KEY = "notify_send_queue"
local FALLBACK_KEY = "sms_fallback_state"

-- 通知渠道可上报的消息类型：短信转发、开机启动、设备错误
local NOTIFY_WHITELIST = { boot = true, sms_received = true, sms_sent = true, device_error = true, sim_init_failed = true, command_result = true }

local function notify_config()
    return config.NOTIFY or {}
end

local function enabled_channels()
    local cfg = notify_config()
    local result = {}
    if cfg.enabled == false then
        return result
    end
    for index, ch in ipairs(cfg.channels or {}) do
        -- 同时检查 ch.enabled 和 ch.type/ch.config 有效性
        if ch and ch.enabled and ch.type and ch.config then
            ch._notify_index = index
            result[#result + 1] = ch
        end
    end
    return result
end

function notify.mode()
    return notify_config().mode == "auto" and "auto" or "direct"
end

function notify.set_fallback_result_handler(handler)
    fallback_handler = handler
end

local function load_fallbacks()
    if fallbacks_loaded then return end
    fallbacks_loaded = true
    fallbacks, fallbacks_valid = kv.load(FALLBACK_KEY, {})
    if type(fallbacks) ~= "table" then fallbacks, fallbacks_valid = {}, false end
end

local function save_fallbacks()
    local ok = fallbacks_valid and kv.save(FALLBACK_KEY, fallbacks, notify_config().persist_max_bytes or 64000)
    if not ok then
        persist_failures = persist_failures + 1
        log.error("notify", "fallback persistence failed", persist_failures)
    end
    return ok
end

-- 一个 message_id 只建立一组渠道任务；各渠道完成状态持久化，重启不重发已确认成功项。
function notify.send_fallback(payload)
    load_fallbacks()
    local id = payload and payload.message_id
    if type(id) ~= "string" or not fallbacks_valid then return false end
    if fallbacks[id] then return true end
    local jobs = {}
    for _, ch in ipairs(enabled_channels()) do
        jobs[#jobs + 1] = { channel_index = ch._notify_index, channel_type = ch.type, attempts = 0 }
    end
    if #jobs == 0 then return false, "no enabled fallback channels" end
    fallbacks[id] = { payload = payload, jobs = jobs, state = "sending" }
    if not save_fallbacks() then fallbacks[id] = nil; return false end
    sys.publish("NOTIFY_FALLBACK_UPDATED")
    return true
end

function notify.cancel_fallback(message_id)
    load_fallbacks()
    local previous = fallbacks[message_id]
    fallbacks[message_id] = nil
    if not save_fallbacks() then fallbacks[message_id] = previous; return false end
    fallback_reported[message_id] = nil
    return true
end

-- ========== 持久化队列 ==========

local function next_notify_id()
    notify_seq = notify_seq + 1
    local now = os.time and os.time() or (rtos and rtos.tick and rtos.tick() or 0)
    return tostring(config.DEVICE_MODEL or "air8000") .. "-" .. tostring(now) .. "-" .. tostring(notify_seq)
end

local function save_notify_queue()
    local ok = persistence_valid and kv.save(NOTIFY_QUEUE_KEY, notify_queue, notify_config().persist_max_bytes or 64000)
    if not ok then
        persist_failures = persist_failures + 1
        log.error("notify", "queue save failed", persist_failures)
    end
end

local function load_notify_queue()
    if queue_loaded then
        return
    end
    queue_loaded = true

    local stored
    stored, persistence_valid = kv.load(NOTIFY_QUEUE_KEY, {})
    if type(stored) == "table" then
        notify_queue = stored
    else
        notify_queue = {}
    end
    if #notify_queue > 0 then
        log.info("notify", "restored queue", #notify_queue)
    end
end

local function find_queue_channel(item)
    for _, ch in ipairs(enabled_channels()) do
        if ch._notify_index == item.channel_index and ch.type == item.channel_type then
            return ch
        end
    end
    return nil
end

local function max_queue()
    return tonumber((notify_config()).max_queue) or 64
end

local function max_retry()
    return tonumber((notify_config()).max_retry) or 3
end

local function retry_interval_ms()
    return tonumber((notify_config()).retry_interval_ms) or 300000
end

local function enqueue_notify_item(ch, event_type, payload)
    load_notify_queue()

    while #notify_queue >= max_queue() do
        queue_overflow = queue_overflow + 1
        local index = notify_queue[1] == active_notify_item and 2 or 1
        if not notify_queue[index] then
            log.error("notify", "queue full, active delivery retained", queue_overflow)
            return false
        end
        local dropped = table.remove(notify_queue, index)
        log.error("notify", "queue full, drop oldest", dropped and dropped.channel_type or "", queue_overflow)
    end

    notify_queue[#notify_queue + 1] = {
        id = next_notify_id(),
        event_type = event_type,
        payload = payload,
        channel_index = ch._notify_index,
        channel_type = ch.type,
        retry = 0,
        created_at = os.time and os.time() or nil
    }
    save_notify_queue()
    sys.publish("NOTIFY_QUEUE_UPDATED")
    return true
end

local function drop_current_item(reason)
    local item = table.remove(notify_queue, 1)
    log.warn("notify", "drop queue item",
        item and item.channel_type or "",
        item and item.event_type or "",
        tostring(reason or "unknown"))
    save_notify_queue()
end

local function retry_current_item(item, err)
    item.retry = tonumber(item.retry or 0) + 1
    item.last_error = tostring(err or "unknown")
    if item.retry > max_retry() then
        drop_current_item(item.last_error)
        return
    end
    save_notify_queue()
    sys.waitUntil("NOTIFY_QUEUE_UPDATED", retry_interval_ms())
end

-- ========== worker ==========

local function notify_worker_task()
    load_notify_queue()
    while true do
        if #notify_queue == 0 then
            sys.waitUntil("NOTIFY_QUEUE_UPDATED", 10000)
        else
            local item = notify_queue[1]
            local ch = find_queue_channel(item)
            if not ch then
                log.warn("notify", "queued channel unavailable",
                    tostring(item.channel_type),
                    tostring(item.channel_index))
                retry_current_item(item, "channel unavailable")
            else
                log.info("notify", "worker send",
                    "event=" .. tostring(item.event_type),
                    "channel=" .. tostring(item.channel_type),
                    "ts=" .. tostring(os.time and os.time() or 0))
                active_notify_item = item
                local ok, err = channels.send(ch, item.event_type, item.payload)
                active_notify_item = nil
                channels.log_status(ch.type, ok, err)
                if ok then
                    table.remove(notify_queue, 1)
                    save_notify_queue()
                else
                    retry_current_item(item, err)
                end
            end
        end
    end
end

local function fallback_worker_task()
    load_fallbacks()
    while true do
        for id, group in pairs(fallbacks) do
            if group.state == "sending" then
                for _, job in ipairs(group.jobs) do
                    if fallbacks[id] ~= group then break end -- 管理端确认可能在 HTTP 等待期间取消。
                    if not job.done and job.attempts >= max_retry() + 1 then
                        -- 重启可能发生于最后一次请求中，不能超出已持久化的尝试上限。
                        job.done, job.success, job.error = true, false, "interrupted at retry limit"
                        if not save_fallbacks() then break end
                    end
                    if not job.done and (not job.next_at or job.next_at <= os.time()) then
                        local ch = find_queue_channel(job)
                        job.attempts = job.attempts + 1
                        -- 每次外部操作前保存尝试次数；HTTP 已接收但回执前断电仍可能重复。
                        if not save_fallbacks() then job.attempts = job.attempts - 1; break end
                        local ran, ok, err = pcall(function()
                            if not ch then return false, "channel unavailable" end
                            return channels.send(ch, "sms_received", group.payload)
                        end)
                        if not ran then err, ok = tostring(ok), false end
                        if fallbacks[id] ~= group then break end
                        job.success, job.error = ok == true, err
                        job.done = ok == true or job.attempts >= max_retry() + 1
                        job.next_at = os.time() + math.ceil(retry_interval_ms() / 1000)
                        if not save_fallbacks() then break end
                    end
                end
                local done, success = true, true
                for _, job in ipairs(group.jobs) do
                    done = done and job.done == true
                    success = success and job.success == true
                end
                if fallbacks[id] == group and done then
                    group.state = success and "sent" or "failed"
                    if not save_fallbacks() then group.state = "sending" end
                end
            end
            if fallbacks[id] == group and group.state ~= "sending" and not fallback_reported[id]
                and fallback_handler and fallback_handler(id, group.state) then
                fallback_reported[id] = true
            end
        end
        sys.waitUntil("NOTIFY_FALLBACK_UPDATED", 1000)
    end
end

-- ========== 公共接口 ==========

--- 向所有已启用的通知渠道发送事件
--- @param event_type string 事件类型
--- @param payload table 事件负载
--- @return boolean 是否已接受入队
function notify.send(event_type, payload)
    if not NOTIFY_WHITELIST[event_type] then
        log.info("notify", "send rejected whitelist", event_type)
        return false, "event type not in notify whitelist"
    end

    local channels_list = enabled_channels()
    if #channels_list == 0 then
        log.info("notify", "send no enabled channels", event_type)
        return false, "no enabled channels"
    end

    local accepted = true
    for _, ch in ipairs(channels_list) do
        log.info("notify", "send enqueue",
            "event=" .. tostring(event_type),
            "channel=" .. tostring(ch.type),
            "name=" .. tostring(ch.config and ch.config.name or ch.type),
            "ts=" .. tostring(os.time and os.time() or 0))
        if not enqueue_notify_item(ch, event_type, payload) then accepted = false end
    end

    if not accepted then return false, "notification queue full" end
    return true
end

-- ========== 通知渠道测试 ==========

--- 测试单个通知渠道（通过 MQTT 命令触发）
--- @param channel_type string|nil 渠道类型，为 nil 时测试所有已启用渠道
--- @return boolean, string|nil
function notify.test_channel(channel_type)
    local channels_list = enabled_channels()
    if #channels_list == 0 then
        return false, "没有已启用的通知渠道"
    end

    -- 指定渠道类型时只测试该渠道
    if channel_type and channel_type ~= "" then
        if not channels.supports(channel_type) then
            return false, "不支持的渠道类型: " .. tostring(channel_type)
        end
        local found = nil
        for _, ch in ipairs(channels_list) do
            if ch.type == channel_type then
                found = ch
                break
            end
        end
        if not found then
            return false, "渠道未启用或不存在: " .. tostring(channel_type)
        end

        local ok, err = channels.send(found, "test", channels.test_payload)
        channels.log_status(channel_type, ok, err)
        return ok, err
    end

    -- 未指定类型时测试所有已启用渠道
    local all_ok = true
    local results = {}
    for _, ch in ipairs(channels_list) do
        local ok, err = channels.send(ch, "test", channels.test_payload)
        channels.log_status(ch.type, ok, err)
        results[#results + 1] = ch.type .. "=" .. (ok and "ok" or "fail")
        if not ok then all_ok = false end
    end
    if not all_ok then return false, "测试结果: " .. table.concat(results, ", ") end
    return true
end

function notify.diagnostics()
    local fallback_pending = 0
    for _ in pairs(fallbacks) do fallback_pending = fallback_pending + 1 end
    return { queued = #notify_queue, persist_failures = persist_failures,
        queue_overflow = queue_overflow, persistence_valid = persistence_valid,
        mode = notify.mode(), fallback_pending = fallback_pending, fallback_valid = fallbacks_valid }
end

function notify.start()
    if started then
        return
    end
    started = true
    local channels_list = enabled_channels()
    local names = {}
    for _, ch in ipairs(channels_list) do
        names[#names + 1] = tostring(ch.type)
    end
    log.info("notify", #channels_list > 0 and ("已启用" .. #channels_list .. "个渠道: " .. table.concat(names, ", ")) or "已禁用")
    if #channels_list > 0 then
        sys.taskInit(notify_worker_task)
    end
    if notify.mode() == "auto" then sys.taskInit(fallback_worker_task) end
end

return notify
