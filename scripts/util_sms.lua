--[[
@module  util_sms
@summary 短信接收、发送和结果处理（双卡单持轮询）
@version 002.000.000
@date    2026.11.23
@usage
本模块吸收 ref/demo/sms/sms_app.lua 的 SMS_INC、SMS_SENT 和全局 sms.send(...)
用法，不 require LuatOS 核心 sms/mobile 模块；SMS_READY/CC_IND 槽位状态由
util_sim 维护。

**双卡单持轮询**：Air8000 同一时刻仅一张 SIM 激活，因此必须通过 sim_poll_task
在两张 SIM 之间周期性切换，确保两张卡都有机会接收短信。短信发送和手机号码
读取始终针对当前激活的 SIM。
]]

local config = require "config"
local status = require "util_status"
local sim = require "util_sim"
local notify = require "util_notify"
local common = require "util_common"
local kv = require "util_kv"

local sms_forwarder = {}

-- 运行时可调整的 SIM 轮询间隔（毫秒），由 MQTT 命令 set_poll_interval 更新
local runtime_poll_interval_ms = nil

local function sms_config()
    return config.SMS or {}
end

-- 号码与 SIM 槽位归一化统一由 util_common 提供
local normalize_number = common.normalize_number
local normalize_sim_id = common.normalize_sim_id


local function current_sim_id()
    return sim.get_current()
end

-- 收件箱独立于 MQTT 队列；只有管理端入库确认才能释放短信。
-- Flash 写失败时保留内存副本重试，绝不覆盖已持久化且未确认的旧短信。
local receive_queue = {}
local receive_overflow = 0
local inbox, inbox_loaded, inbox_valid = {}, false, true
local inbox_failures = 0
local volatile_log_count, volatile_log_tick = 0, nil
local INBOX_KEY = "sms_receive_inbox"
local publish_ticks, born_ticks = {}, {}
local priority, priority_cooldown_slot = nil, nil
local pending_send = nil
local send_quarantined = false
local started = false

local tick_ms = common.tick_ms
local elapsed_ms = common.elapsed_ms
local other_slot = common.other_slot

local function active_priority()
    if priority and elapsed_ms(priority.started_tick) >= priority.duration_ms then
        local other = other_slot(priority.sim_id)
        priority_cooldown_slot = sim.slot_has_card(other) == true and other or nil
        priority = nil
    end
    return priority
end

function sms_forwarder.priority_status()
    local current = active_priority()
    if not current then return { active = false, cooldown_sim_id = priority_cooldown_slot } end
    return { active = true, sim_id = current.sim_id, expected_iccid = current.expected_iccid,
        remaining_seconds = math.max(0, math.ceil((current.duration_ms -
            elapsed_ms(current.started_tick)) / 1000)) }
end

function sms_forwarder.prioritize_sim(args)
    local seconds = tonumber(args.duration_seconds)
    if seconds == 0 then
        if priority then priority.duration_ms = 0; active_priority() end
        sys.publish("SIM_POLL_WAKE")
        return true, nil, { priority = sms_forwarder.priority_status() }
    end
    local target = normalize_sim_id(args.sim_id)
    if target == nil or not seconds or seconds ~= math.floor(seconds) or seconds < 30 or seconds > 600 then
        return false, "sim_id and duration_seconds (30..600) required"
    end
    if not (config.SIM_POLL or {}).enabled then return false, "SIM polling is disabled" end
    active_priority()
    if priority_cooldown_slot ~= nil then return false, "other SIM must complete a polling visit first" end
    if priority then return false, "priority already active; cancel or wait for expiry" end
    return sim.with_operation(function()
        if priority or priority_cooldown_slot ~= nil then return false, "SIM priority state changed; retry later" end
        local ok, err = sim.switch_sim(target)
        if not ok then return false, err end
        local iccid = common.safe_call(mobile and mobile.iccid)
        if args.expected_iccid and tostring(iccid or "") ~= tostring(args.expected_iccid) then
            return false, "SIM identity changed"
        end
        priority = { sim_id = target, expected_iccid = iccid, started_tick = tick_ms(), duration_ms = seconds * 1000 }
        sys.publish("SIM_POLL_WAKE")
        return true, nil, { priority = sms_forwarder.priority_status() }
    end)
end

local function load_inbox()
    if inbox_loaded then return end
    inbox_loaded = true
    local stored
    stored, inbox_valid = kv.load(INBOX_KEY, {})
    if type(stored) ~= "table" then inbox_valid = false; return end
    for _, entry in ipairs(stored) do
        if type(entry) ~= "table" or type(entry.payload) ~= "table"
            or type(entry.payload.message_id) ~= "string" then
            inbox_valid = false
            log.error("sms", "invalid inbox; preserving storage")
            return
        end
    end
    inbox = stored
    for _, entry in ipairs(inbox) do born_ticks[entry.payload.message_id] = tick_ms() end
end

local function save_inbox()
    local ok = inbox_valid and kv.save(INBOX_KEY, inbox, sms_config().inbox_max_bytes or 128000)
    if not ok then
        inbox_failures = inbox_failures + 1
        log.error("sms", "inbox persistence failed", inbox_failures)
    end
    return ok
end

local function store_received(entry)
    load_inbox()
    if not inbox_valid or #inbox >= (sms_config().inbox_max_items or 64) then return false end
    inbox[#inbox + 1] = entry
    if save_inbox() then return true end
    table.remove(inbox)
    return false
end

local function capture_received(sender, content, metas)
    if not sender then return end
    local slot = current_sim_id()
    local payload = {
        message_id = status.message_id("sms-in"), ts = status.now(),
        direction = "inbound", sender = tostring(sender), content = tostring(content or ""),
        sim_id = slot,
        receiver = common.safe_call(sim.get_msisdn),
        iccid = common.safe_call(mobile and mobile.iccid),
        imsi = common.safe_call(mobile and mobile.imsi),
        status = "received", source = type(metas) == "table" and metas.source or "SMS_INC",
        receipt_protocol = 1
    }
    payload.carrier_code, payload.carrier_name = sim.get_carrier()
    local mode = notify.mode and notify.mode() or "direct"
    local entry = { payload = payload, notify_mode = mode, created_ts = status.now() }
    born_ticks[payload.message_id] = tick_ms()
    if store_received(entry) then sys.publish("SMS_RECEIVE_QUEUED"); return end
    if #receive_queue >= (sms_config().max_queue or 64) then
        receive_overflow = receive_overflow + 1
        log.error("sms", "inbox and emergency RAM full; incoming SMS is not durable", receive_overflow)
        payload.persistence_failed = true
        status.publish_event("sms_received", payload)
        -- 故障时尽力上报，不将未持久化短信控制指令作为可靠任务执行。
        return
    end
    -- Flash 暂不可写或收件箱满：放入内存队列，期间照常上报和通知，管理端确认后可直接释放。
    payload.persistence_failed = true
    receive_queue[#receive_queue + 1] = entry
    log.warn("sms", "incoming SMS kept in volatile memory", payload.message_id, #receive_queue)
    sys.publish("SMS_RECEIVE_QUEUED")
end

local function notification_done(value)
    return value == "delivered" or value == "not_requested" or value == "fallback"
end

local function receipt_complete(entry)
    return entry.stored and (entry.notify_mode ~= "auto" or notification_done(entry.notification)
        or (entry.notification == "failed" and entry.fallback_ack == "failed"))
end

local function apply_receipt(entry, args)
    entry.stored = true
    if args.fallback_state == "failed" and entry.payload.fallback_state == "failed" then
        entry.fallback_ack = "failed"
    end
    if notification_done(args.notification) or not notification_done(entry.notification) then
        entry.notification = args.notification
    end
end

-- 由已鉴权的 sms_receipt 调用；不依赖 Broker PUBACK，也不消耗命令历史。
function sms_forwarder.receipt(args)
    load_inbox()
    if type(args) ~= "table" or type(args.message_id) ~= "string" or args.stored ~= true then return false end
    -- 仅在内存中的短信：管理端已入库即可释放，无需等待 Flash 恢复。
    for index, entry in ipairs(receive_queue) do
        if entry.payload.message_id == args.message_id then
            apply_receipt(entry, args)
            if receipt_complete(entry) then
                if entry.notify_mode == "auto" and notify.cancel_fallback
                    and not notify.cancel_fallback(args.message_id) then return false end
                table.remove(receive_queue, index)
                publish_ticks[args.message_id], born_ticks[args.message_id] = nil, nil
            end
            return true
        end
    end
    for index, entry in ipairs(inbox) do
        if entry.payload.message_id == args.message_id then
            local previous = json.decode(json.encode(entry))
            apply_receipt(entry, args)
            local finished = receipt_complete(entry)
            if not save_inbox() then
                inbox[index] = previous
                return false
            end
            if finished then
                if entry.notify_mode == "auto" and notify.cancel_fallback
                    and not notify.cancel_fallback(args.message_id) then return false end
                table.remove(inbox, index)
                if not save_inbox() then table.insert(inbox, index, entry); return false end
                publish_ticks[args.message_id], born_ticks[args.message_id] = nil, nil
            end
            return true
        end
    end
    return true -- 重复确认已经释放的消息无副作用。
end

local function find_received(message_id)
    for _, entry in ipairs(inbox) do
        if entry.payload.message_id == message_id then return entry, false end
    end
    for _, entry in ipairs(receive_queue) do
        if entry.payload.message_id == message_id then return entry, true end
    end
    return nil
end

local function fallback_result(message_id, state)
    -- 兜底结果可能早于接收任务首次加载收件箱到达，必须先加载，避免空表上返回成功。
    load_inbox()
    local entry, volatile = find_received(message_id)
    if not entry then return true end
    local before = entry.payload.fallback_state
    entry.payload.fallback_state = state
    if not volatile and not save_inbox() then entry.payload.fallback_state = before; return false end
    publish_ticks[message_id] = nil
    sys.publish("SMS_RECEIVE_QUEUED")
    return true
end

local function process_received(entry, volatile)
    local payload, id = entry.payload, entry.payload.message_id
    if receipt_complete(entry) then
        sms_forwarder.receipt({ message_id = id, stored = true, notification = entry.notification,
            fallback_state = entry.fallback_ack })
        return
    end
    if not entry.dispatched then
        entry.dispatched = true
        if not volatile and not save_inbox() then entry.dispatched = nil; return end
        local reveal = ((config.LOG or {}).debug_secrets) == true
        log.info("sms", "SMS_INC", payload.sim_id, payload.sender,
            reveal and payload.content or ("len=" .. tostring(#tostring(payload.content or ""))))
        if volatile then
            -- 未持久化短信暂不执行控制指令，只上报和通知；转为持久化后再执行。
            entry.control_pending = true
            log.warn("sms", "control command deferred for volatile SMS", id, payload.sender)
        else
            sys.publish("SMS_CONTROL_COMMAND", payload.sender, payload.content, id)
        end
        if entry.notify_mode ~= "auto" then notify.send("sms_received", payload) end
    elseif entry.control_pending and not volatile then
        entry.control_pending = nil
        if not save_inbox() then entry.control_pending = true; return end
        sys.publish("SMS_CONTROL_COMMAND", payload.sender, payload.content, id)
    end
    if entry.notify_mode == "auto" and not notification_done(entry.notification) then
        local age = elapsed_ms(born_ticks[id] or tick_ms()) / 1000
        if entry.created_ts and entry.created_ts >= 1577808000 and status.now() >= entry.created_ts then
            age = math.max(age, status.now() - entry.created_ts)
        end
        if age >= ((config.NOTIFY or {}).fallback_timeout_seconds or 120) and notify.send_fallback
            and payload.fallback_state ~= "failed" then
            -- 稳定 message_id 对应同一组持久化通知；重启可重新请求入队。
            local accepted, err = notify.send_fallback(payload)
            if not accepted and err == "no enabled fallback channels" then fallback_result(id, "failed") end
        end
    end
    local last = publish_ticks[id]
    if not last or elapsed_ms(last) >= (sms_config().receipt_retry_ms or 30000) then
        publish_ticks[id] = tick_ms()
        status.publish_event("sms_received", payload, 1, { owner = "sms_inbox", key = id })
    end
end

local function receive_sms_task()
    load_inbox()
    while true do
        while #receive_queue > 0 do
            local pending = receive_queue[1]
            pending.payload.persistence_failed = nil
            if not store_received(pending) then pending.payload.persistence_failed = true; break end
            table.remove(receive_queue, 1)
            -- 已转为持久化，立即重发一次不带 persistence_failed 的上报。
            publish_ticks[pending.payload.message_id] = nil
        end
        -- 不依赖后来激活的 SIM 补身份，全部使用接收瞬间冻结的信息。
        for _, entry in ipairs(inbox) do process_received(entry) end
        -- 内存条目同样上报和通知；确认可能在遍历中移除条目，遍历副本。
        local volatile_entries = {}
        for i, entry in ipairs(receive_queue) do volatile_entries[i] = entry end
        for _, entry in ipairs(volatile_entries) do process_received(entry, true) end
        if #receive_queue > 0 then
            -- 数量变化或每 60 秒才告警一次，避免每秒刷屏。
            if #receive_queue ~= volatile_log_count or not volatile_log_tick
                or elapsed_ms(volatile_log_tick) >= 60000 then
                log.warn("sms", "SMS waiting in volatile memory", #receive_queue)
                volatile_log_count, volatile_log_tick = #receive_queue, tick_ms()
            end
        else
            volatile_log_count, volatile_log_tick = 0, nil
        end
        sys.waitUntil("SMS_RECEIVE_QUEUED", 1000)
    end
end

-- ========== SIM 轮询短信 ==========

--- 获取下一个有 SIM 卡的槽位（循环查找）
--- @param current_slot number 当前槽位
--- @return number|nil 下一个有卡的槽位，两个都无卡时返回 nil
local function next_available_slot(current_slot)
    local other = other_slot(current_slot)
    local other_status = sim.slot_has_card(other)
    local cur_status = sim.slot_has_card(current_slot)

    -- 另一个槽位已知有卡：优先切换
    if other_status == true then
        return other
    end

    -- 另一个槽位已知无卡：只能留在当前（如有卡）或放弃
    if other_status == false then
        if cur_status == true then
            return current_slot
        end
        -- 两个槽位都明确无卡
        return nil
    end

    -- 另一个槽位未知（nil，尚未探测）：优先返回以探测是否有卡
    -- 此分支必须在 cur_status 检查之前，否则当前卡在位时会短路返回当前槽位
    -- 导致永远不去探测另一个槽位
    if other_status == nil then
        return other
    end

    -- 兜底：当前槽位有卡则留，否则 nil
    return cur_status == true and current_slot or nil
end

-- 后台切卡不排队抢占命令；拿到互斥后再选卡，避免等待期间优先状态改变。
-- 在位判断只使用 SIM 状态，运营商未知或尚未注册不能当作无卡。
local function poll_switch_sim(target)
    return sim.with_operation(function()
        local selected = active_priority()
        if selected then
            target = selected.sim_id
        elseif priority_cooldown_slot ~= nil then
            target = priority_cooldown_slot
        elseif sim.is_absent() then
            local actual = sim.get_current() or target
            target = next_available_slot(actual) or other_slot(actual)
        elseif sim.slot_has_card(target) == false then
            target = next_available_slot(target) or other_slot(target)
        end
        local was_unknown = sim.slot_has_card(target) == nil
        log.info("sms", sim.get_current() == target and "sim_poll staying on SIM" or "sim_poll switching to SIM", target)
        local ok, err = sim.switch_sim(target)
        return ok, err, target, was_unknown
    end, 0)
end

--- 获取当前有效的轮询间隔（优先使用运行时动态值，否则使用配置值）
--- @return number 毫秒
local function get_poll_interval()
    if runtime_poll_interval_ms and runtime_poll_interval_ms > 0 then
        return runtime_poll_interval_ms
    end
    local poll_cfg = config.SIM_POLL or {}
    return poll_cfg.poll_interval_ms or 3600000
end

--- 在当前 SIM 停留 interval 毫秒，返回下一个目标槽位
--- 如果停留期间 SIM 被拔出，立即返回下一个有卡槽位
--- 对未知状态槽位（nil）使用加速探测间隔：
---   - 当前槽位已知有卡：60 秒（预留网络注册时间，避免过早切走中断注册）
---   - 当前槽位也未知/空：10 秒（无卡可失，快速完成探测）
--- 确认空槽后进入单卡暂停模式或双卡轮询模式
--- @param current_sim number 当前槽位
--- @param interval number 轮询间隔（毫秒）
--- @return number 下一个目标槽位
local function wait_and_next(current_sim, interval)
    local selected = active_priority()
    while selected do
        if sim.slot_has_card(selected.sim_id) == false then priority = nil; break end
        if sim.get_current() ~= selected.sim_id then return selected.sim_id end
        local remaining = selected.duration_ms - elapsed_ms(selected.started_tick)
        sys.waitUntil("SIM_POLL_WAKE", math.max(1, remaining))
        selected = active_priority()
    end
    if priority_cooldown_slot ~= nil and priority_cooldown_slot ~= current_sim then return priority_cooldown_slot end
    local next_target = next_available_slot(current_sim)

    -- 对未知状态槽位加速探测，但区分当前 SIM 是否已知在位
    local next_is_unknown = (next_target ~= nil and sim.slot_has_card(next_target) == nil)
    local current_is_good = sim.slot_has_card(current_sim) == true
    local wait_ms
    if next_is_unknown then
        wait_ms = current_is_good and 60000 or 10000
        log.info("sms", "sim_poll fast probe unknown slot", next_target,
            wait_ms .. "ms", current_is_good and "(current SIM good)" or "(current SIM unknown/empty)")
    else
        wait_ms = interval
    end

    if next_target == nil then
        -- 无可用槽位，等待 SIM 插入
        log.info("sms", "sim_poll no available slot, waiting for SIM insertion")
        local result = sys.waitUntil("SIM_READY_EVENT", wait_ms)
        if result then
            return sim.get_current() or 0
        end
        return current_sim
    elseif next_target == current_sim then
        -- 单卡：停留当前槽位，等待拔出事件
        log.info("sms", "sim_poll single SIM on slot", current_sim, ", staying " .. wait_ms .. "ms")
        local result = sys.waitUntil("SIM_POLL_WAKE", wait_ms)
        if active_priority() then return priority.sim_id end
        if result then
            local ns = next_available_slot(current_sim)
            return ns or current_sim
        end
        return current_sim
    else
        -- 双卡轮询或探测未知槽位：停留 wait_ms 后切换到另一张
        log.info("sms", "sim_poll waiting on SIM", current_sim, wait_ms .. "ms, next=" .. tostring(next_target))
        local visit_started = tick_ms()
        while true do
            local selected_now = active_priority()
            if selected_now then return selected_now.sim_id end
            if priority_cooldown_slot ~= nil then return priority_cooldown_slot end

            local actual = sim.get_current()
            if actual ~= current_sim then
                -- 命令/发信切卡尚未完成时等待收尾；完成后由主循环重新计算驻留时间。
                if not sim.is_switching() then return actual end
                sys.waitUntil("SIM_POLL_WAKE", 1000)
            elseif sim.is_switching() then
                sys.waitUntil("SIM_POLL_WAKE", 1000)
            elseif sim.is_absent() or sim.slot_has_card(current_sim) == false then
                log.warn("sms", "sim_poll SIM removed during wait, switching immediately")
                return next_available_slot(current_sim) or next_target
            else
                -- SIM_SWITCH_DONE 也会唤醒此任务，不能把任意唤醒误当作拔卡。
                -- 每秒复查一次，避免拔卡事件恰好早于 waitUntil 时丢失唤醒。
                local current_wait_ms = next_is_unknown and wait_ms or get_poll_interval()
                local elapsed = elapsed_ms(visit_started)
                if elapsed >= current_wait_ms then
                    return next_available_slot(current_sim) or current_sim
                end
                sys.waitUntil("SIM_POLL_WAKE", math.min(1000, current_wait_ms - elapsed))
            end
        end
    end
end

--- 更新 SIM 轮询间隔（运行时动态调整，不持久化到配置文件）
--- @param ms number 新的轮询间隔（毫秒），必须为 10000..86400000（10 秒到 24 小时）的有限数值
function sms_forwarder.set_poll_interval(ms)
    ms = tonumber(ms)
    if not ms or ms ~= ms or ms == math.huge or ms < 10000 or ms > 86400000 then
        return false, "interval must be between 10000ms and 86400000ms"
    end
    runtime_poll_interval_ms = ms
    sys.publish("SIM_POLL_WAKE")
    log.info("sms", "轮询间隔已更新", ms .. "ms")
    return true
end

--- 双卡单持轮询：周期性切换 SIM 以覆盖两张卡的短信接收
--- Air8000 同一时刻仅一张 SIM 激活，另一张离线无法接收短信
--- 参考 ref/demo/mobile/sim_switch_test.lua 的轮询切换模式
--- 与 util_sim 热插拔模块协调：当 SIM 被拔出时立即跳过等待切换另一张卡
--- 如果只插一张卡，则始终停留在有卡的槽位，不再盲切空槽
-- 当前激活 SIM 的身份日志片段，供轮询日志复用。
local function sim_identity_text()
    return "ICCID=" .. tostring(mobile and mobile.iccid and mobile.iccid() or "?")
        .. " 手机号码=" .. tostring(sim.get_msisdn() or "?")
end

local function sim_poll_task()
    local poll_cfg = config.SIM_POLL or {}
    if not poll_cfg.enabled then
        log.info("sms", "sim_poll disabled")
        return
    end

    -- 等待 SIM 初始化完成再开始轮询
    -- 设备上电时 modem 异步初始化 SIM，SIM_IND "RDY" 是 SIM 就绪的可靠信号
    -- 若不等待，首次 switch_sim 可能因已在目标 SIM 而跳过 SMS_READY 等待，
    -- 导致 ICCID/IMSI/MSISDN 等信息缺失
    -- 分两阶段等待：先等 30 秒，若未就绪再等 30 秒（共 60 秒）
    -- 若 60 秒后仍未就绪，上报 sim_init_failed 事件
    log.info("sms", "sim_poll waiting for SIM ready before first poll")
    local sim_ready_ok = sim.wait_ready(30000)
    if not sim_ready_ok then
        log.warn("sms", "sim_poll SIM ready timeout (30s), retrying another 30s")
        sim_ready_ok = sim.wait_ready(30000)
    end
    if sim_ready_ok then
        log.info("sms", "sim_poll SIM ready confirmed")
    else
        log.error("sms", "sim_poll SIM not ready after 60s, reporting failure")
        common.safe_call(errDump and errDump.record, "[sms] sim_poll SIM not ready after 60s")
        -- 上报 SIM 初始化失败事件（不依赖 SIM 信息，只报告已知状态）
        local fail_payload = {
            event = "sim_init_failed",
            device_id = status.device_id(),
            ts = status.now(),
            error = "SIM not ready within 60 seconds after boot",
            sim_absent = sim.is_absent(),
            sim_id = sim.get_current(),
            imei = mobile and mobile.imei and mobile.imei() or nil,
            mobile_status = mobile and mobile.status and mobile.status() or nil
        }
        status.publish_event("sim_init_failed", fail_payload)
        notify.send("sim_init_failed", fail_payload)
    end

    local current_sim = sim.get_current()
    -- 兜底：mobile.simid() 可能返回 -1（SIM 未就绪），Lua 中 -1 为 truthy，
    -- 不可用 or 0 兜底，需显式判断 nil 或负数
    if current_sim == nil or current_sim < 0 then
        log.warn("sms", "sim_poll current_sim invalid", tostring(current_sim), "fallback to 0")
        current_sim = 0
    end
    local interval = get_poll_interval()
    log.info("sms", "sim_poll start",
        "SIM=" .. tostring(current_sim),
        "间隔=" .. tostring(interval) .. "ms",
        sim_identity_text())

    -- 跟踪哪些槽位已完成初始探测（激活过至少一次）
    -- 两个槽位都探测过后，才能根据 slot_count 决定是否暂停轮询
    local slot_probed = { [0] = false, [1] = false }

    -- 单卡暂停唤醒标记：订阅热插拔插入和 SIM 拔出事件
    local suspend_wakeup = false
    local function on_suspend_wakeup()
        suspend_wakeup = true
    end
    sys.subscribe("SIM_HOTPLUG_INSERT_EVENT", on_suspend_wakeup)
    sys.subscribe("SIM_REMOVED_EVENT", on_suspend_wakeup)
    sys.subscribe("SIM_POLL_WAKE", on_suspend_wakeup)

    while true do
        -- 每次循环开始时检查是否有动态间隔更新
        interval = get_poll_interval()
        local switched, switch_err, target, slot_was_unknown = poll_switch_sim(current_sim)
        if switch_err == "SIM busy" then
            -- 命令切卡中的 NORDY 是过渡态，不能据此探测空槽或切到另一张卡。
            sys.wait(100)
        else
            current_sim = target
            local cooldown_completed = false
            if switched and priority_cooldown_slot == current_sim then
                -- 实际停留一个周期；发信临时切走后重新补足，不把离线时间算作收信时间。
                local visit_started = tick_ms()
                while priority_cooldown_slot == current_sim do
                    if sim.slot_has_card(current_sim) == false then priority_cooldown_slot = nil; break end
                    if sim.get_current() ~= current_sim or not sim.is_ready() then
                        poll_switch_sim(current_sim)
                        visit_started = tick_ms()
                    end
                    local remaining = interval - elapsed_ms(visit_started)
                    if remaining <= 0 then
                        priority_cooldown_slot = nil
                        cooldown_completed = true
                        break
                    end
                    sys.waitUntil("SIM_POLL_WAKE", math.min(1000, remaining))
                end
            end

            -- 初次探测空槽位兜底：切换后 SIM 仍未就绪，标记为空
            if slot_was_unknown and sim.get_current() == current_sim and not sim.is_ready() then
                log.warn("sms", "sim_poll initial probe slot", current_sim, "failed, marking empty")
                sim.mark_slot_empty(current_sim)
            elseif slot_was_unknown and sim.is_ready() then
                log.info("sms", "sim_poll initial probe slot", current_sim, "success, SIM found")
            end

            -- 记录当前槽位已完成探测（已激活过）
            if sim.get_current() == current_sim then
                slot_probed[current_sim] = true
            end

            -- 打印当前 SIM 详细信息
            log.info("sms", "sim_poll active SIM",
                "SIM=" .. tostring(current_sim),
                sim_identity_text(),
                "CSQ=" .. tostring(mobile and mobile.csq and mobile.csq() or "?"))

            -- 根据已知在位 SIM 卡数量决定轮询策略
            local slot_count = sim.get_slot_count()
            local both_probed = slot_probed[0] and slot_probed[1]

            if both_probed and slot_count == 1 then
                -- 单卡模式：两个槽位均已探测，确认只有一张 SIM 卡在位
                -- 激活有卡槽位后暂停轮询，等待热插拔插入第二张卡

                -- 如果当前停留在空槽位（探测空槽后），切回有卡槽位
                local good_slot = nil
                for s = 0, 1 do
                    if sim.slot_has_card(s) == true then
                        good_slot = s
                        break
                    end
                end
                if good_slot ~= nil and current_sim ~= good_slot then
                    log.info("sms", "sim_poll switching back to good slot", good_slot)
                    local _, _, actual_target = poll_switch_sim(good_slot)
                    current_sim = actual_target or current_sim
                end

                -- 将探测后仍为 nil（未知）的槽位标记为空，避免下次重复探测
                for s = 0, 1 do
                    if sim.slot_has_card(s) == nil then
                        sim.mark_slot_empty(s)
                    end
                end

                log.info("sms", "sim_poll single SIM on slot", current_sim, "polling suspended, awaiting hot-plug")

                -- 等待热插拔事件或 SIM 拔出
                suspend_wakeup = false
                while not suspend_wakeup do
                    sys.wait(2000)
                end

                -- 短暂等待以区分热插拔（flymode 周期会快速恢复）和真实拔卡
                -- flymode 周期：NORDY -> 500ms -> RDY，通常在 5 秒内完成
                local rdy_ok = sim.wait_ready(10000)
                if rdy_ok then
                    -- SIM 已恢复就绪，说明是热插拔事件
                    log.info("sms", "sim_poll SIM ready after wakeup, probing other slot for second SIM")

                    -- 查找未知槽位（热插拔后 GPIO 处理已将 false 重置为 nil）
                    local unknown_slot = nil
                    for s = 0, 1 do
                        if sim.slot_has_card(s) == nil then
                            unknown_slot = s
                            break
                        end
                    end
                    if unknown_slot ~= nil then
                        -- 快速探测未知槽位（wait_and_next 优先返回未知槽位）
                        current_sim = wait_and_next(current_sim, 5000)
                    end
                    -- 若探测到第二张卡，下一轮 slot_count == 2 进入双卡轮询
                    -- 若仍为空，下一轮 slot_count == 1 回到单卡暂停
                else
                    -- 10 秒内未恢复就绪，说明是真实拔卡，回到循环开头处理
                    log.info("sms", "sim_poll SIM not ready after 10s, treating as removal")
                end
            else
                -- 双卡模式（slot_count >= 2）、无卡模式（slot_count == 0）
                -- 或初始探测阶段：正常轮询
                current_sim = cooldown_completed and (next_available_slot(current_sim) or current_sim)
                    or wait_and_next(current_sim, interval)
            end
        end
    end
end

-- 发送超时后底层回执没有可靠请求 ID，隔离到本次启动结束，禁止污染下一条短信。
local function on_send_result(success)
    if send_quarantined or not pending_send or pending_send.done then
        log.warn("sms", "ignored late/duplicate send result", tostring(success))
        return
    end
    pending_send.done = true
    pending_send.success = success == true or success == 0
    sys.publish("SMS_SEND_DONE")
end

local function quarantined_result()
    return false, "SMS receipt isolation active; reboot required", "failed",
        { retryable = false, error_code = "send_quarantined" }
end

function sms_forwarder.send(receiver, content, command_id, opts)
    opts = opts or {}
    receiver = normalize_number(receiver)
    if type(content) ~= "string" or content == "" then
        return false, config.ERRORS.SMS_EMPTY_CONTENT.msg
    end
    if receiver == "" then return false, config.ERRORS.SMS_EMPTY_RECEIVER.msg end
    local target = normalize_sim_id(opts.sim_id)
    if opts.sim_id ~= nil and target == nil then return false, config.ERRORS.SIM_INVALID_SLOT.msg end
    if send_quarantined then return quarantined_result() end

    return sim.with_operation(function()
        if send_quarantined then return quarantined_result() end
        local attempted, uncertain = false, false
        local error_code = nil
        local payload = {
            message_id = status.message_id("sms-out"), command_id = command_id,
            direction = "outbound", receiver = receiver, content = content,
            schedule_task_id = opts.schedule_task_id, schedule_name = opts.schedule_name,
            schedule_task_uuid = opts.schedule_task_uuid, revision = opts.revision,
            attempt_no = opts.attempt_no, expected_iccid = opts.expected_iccid
        }
        local ran, ok, err = pcall(function()
            if target ~= nil and current_sim_id() ~= target then
                local switched, switch_err = sim.switch_sim(target)
                if not switched then return false, switch_err end
            end
            if not sim.wait_sms_ready(sms_config().ready_timeout_ms) then
                return false, config.ERRORS.SMS_READY_TIMEOUT.msg
            end
            payload.sim_id = current_sim_id()
            local deadline_ts = tonumber(opts.deadline_ts)
            if deadline_ts and deadline_ts == deadline_ts and common.now_ts() > deadline_ts then
                error_code = "deadline_exceeded"
                return false, "scheduled deadline exceeded"
            end
            payload.sender = common.safe_call(sim.get_msisdn)
            payload.iccid = common.safe_call(mobile and mobile.iccid)
            if opts.expected_iccid and tostring(payload.iccid or "") ~= tostring(opts.expected_iccid) then
                error_code = "sim_identity_mismatch"
                return false, "SIM identity does not match scheduled card"
            end
            payload.imsi = common.safe_call(mobile and mobile.imsi)
            local epoch = sim.get_generation()
            pending_send = { done = false }
            attempted = true
            local accepted = sms.send(receiver, content)
            if not accepted then
                attempted = false
                return false, config.ERRORS.SMS_SEND_FAILED.msg
            end
            local waited, timeout = 0, sms_config().send_timeout_ms or 15000
            while not pending_send.done and waited < timeout and epoch == sim.get_generation() do
                sys.waitUntil("SMS_SEND_DONE", 100)
                waited = waited + 100
            end
            if not pending_send.done or epoch ~= sim.get_generation() then
                uncertain = true
                return false, config.ERRORS.SMS_SEND_TIMEOUT.msg
            end
            if pending_send.success then return true end
            return false, config.ERRORS.SMS_SEND_FAILED.msg
        end)
        if not ran then
            err, ok = tostring(ok), false
            uncertain = attempted
            log.error("sms", "send exception", err)
        end
        pending_send = nil
        if uncertain then send_quarantined = true end
        -- 让同一底层发送可能产生的兼容别名回执在锁释放前被丢弃。
        if attempted and not uncertain then sys.wait(1000) end
        payload.status = uncertain and "unknown" or (ok and "sent" or "failed")
        payload.error = err
        payload.retryable = not ok and not attempted and not uncertain and error_code == nil
        payload.error_code = error_code
        status.publish_event("sms_sent", payload)
        return ok, err, payload.status, { retryable = payload.retryable, error_code = error_code, iccid = payload.iccid }
    end)
end

function sms_forwarder.diagnostics()
    return { receive_queued = #receive_queue, receive_overflow = receive_overflow,
        inbox_pending = #inbox, inbox_valid = inbox_valid, inbox_persist_failures = inbox_failures,
        send_quarantined = send_quarantined }
end

function sms_forwarder.start()
    if started then return end
    started = true
    sys.subscribe("SMS_INC", capture_received)
    sys.subscribe("SMS_SENT", on_send_result)
    sys.subscribe("SMS_SEND_RESULT", on_send_result)
    sys.subscribe("SIM_REMOVED_EVENT", function() sys.publish("SIM_POLL_WAKE") end)
    sys.subscribe("SIM_SWITCH_DONE", function() sys.publish("SIM_POLL_WAKE") end)
    if notify.set_fallback_result_handler then notify.set_fallback_result_handler(fallback_result) end
    -- SMS_READY / CC_IND 的槽位状态统一由 util_sim 维护。
    sys.taskInit(receive_sms_task)
    sys.taskInit(sim_poll_task)
end

return sms_forwarder
