--[[
@module  util_scheduler
@summary 定时短信与设备定时重启
@version 002.000.003
@date    2026.09.18
@usage
本地配置任务与管理端同步任务分别保存身份、版本和下一次执行时间。
发送前持久化执行意图，重启后不重发不确定的短信；结果保留至 MQTT 确认。
定时重启使用独立 KV，按北京时间与星期执行，重启前持 SIM 互斥并推进周期。
]]

local config = require "config"
local sms_forwarder = require "util_sms"
local status = require "util_status"
local kv = require "util_kv"
local common = require "util_common"
local sim = require "util_sim"

local scheduler = {}
local started, loaded, valid, running = false, false, true, false
local STATE_KEY = "scheduled_sms_state"
local MIN_VALID_TS = 1577808000
local state = { sync_version = 0, tasks = {}, progress = {}, results = {} }
local result_inflight = {}

-- 重启计划独立保存，短信任务同步不能覆盖；北京时间固定 UTC+8，星期一为 1。
local REBOOT_KEY = "reboot_schedule"
local reboot_state, reboot_valid, reboot_loaded, reboot_started, reboot_running
local function normalize_reboot(args)
    if type(args) ~= "table" or type(args.enabled) ~= "boolean"
        or type(args.version) ~= "number" or args.version < 1 or args.version > 9007199254740991
        or args.version ~= math.floor(args.version) or type(args.time) ~= "string"
        or type(args.weekdays) ~= "table" or #args.weekdays < 1 or #args.weekdays > 7 then
        return nil, "invalid reboot schedule"
    end
    local hour, minute = args.time:match("^(%d%d):(%d%d)$")
    if not hour or tonumber(hour) > 23 or tonumber(minute) > 59 then return nil, "invalid reboot time" end
    local weekdays, seen = {}, {}
    for index, day in pairs(args.weekdays) do
        if type(index) ~= "number" or index < 1 or index > #args.weekdays or index ~= math.floor(index)
            or type(day) ~= "number" or day < 1 or day > 7 or day ~= math.floor(day) or seen[day] then
            return nil, "invalid reboot weekdays"
        end
        seen[day] = true
        weekdays[#weekdays + 1] = day
    end
    table.sort(weekdays)
    return { version = args.version, enabled = args.enabled, time = args.time, weekdays = weekdays }
end

local function init_reboot()
    if reboot_loaded then return end
    reboot_loaded = true
    reboot_state, reboot_valid = kv.load(REBOOT_KEY, { version = 0, enabled = false })
    if type(reboot_state) ~= "table" then reboot_state, reboot_valid = {}, false end
    if reboot_state.version ~= 0 and not normalize_reboot(reboot_state) then reboot_valid = false end
    for _, key in ipairs({ "next_run_ts", "last_trigger_ts" }) do
        if reboot_state[key] ~= nil and (type(reboot_state[key]) ~= "number" or reboot_state[key] < MIN_VALID_TS) then
            reboot_valid = false
        end
    end
end

local function reboot_now()
    -- 未校时时不使用 rtos.tick，防止长时间运行的毫秒数被误认为日期。
    return tonumber(os.time and os.time()) or 0
end

local function next_reboot(plan, now)
    if not plan.enabled then return nil end
    now = math.max(now, plan.last_trigger_ts or 0)
    local day = math.floor((now + 28800) / 86400)
    local hour, minute = plan.time:match("^(%d%d):(%d%d)$")
    for offset = 0, 7 do
        local candidate = (day + offset) * 86400 - 28800 + tonumber(hour) * 3600 + tonumber(minute) * 60
        local weekday = (day + offset + 3) % 7 + 1
        for _, selected in ipairs(plan.weekdays) do
            if selected == weekday and candidate > now then return candidate end
        end
    end
end

local function save_reboot(candidate)
    local ok, err = kv.save(REBOOT_KEY, candidate)
    if not ok then log.error("scheduler", "reboot schedule save failed", tostring(err)); return false end
    reboot_state = candidate
    return true
end

function scheduler.reboot_schedule()
    init_reboot()
    local now = reboot_now()
    return { version = reboot_state.version or 0, enabled = reboot_state.enabled == true,
        time = reboot_state.time, weekdays = reboot_state.weekdays,
        next_run_ts = reboot_state.next_run_ts, last_trigger_ts = reboot_state.last_trigger_ts,
        persistence_valid = reboot_valid == true, clock_ready = now >= MIN_VALID_TS }
end

function scheduler.sync_reboot(args)
    init_reboot()
    if not reboot_valid then return false, "reboot schedule unreadable" end
    if reboot_running then return false, "scheduled reboot executing; retry" end
    local candidate, err = normalize_reboot(args)
    if not candidate then return false, err end
    if candidate.version < reboot_state.version then return false, "stale reboot version" end
    if candidate.version == reboot_state.version then
        if candidate.enabled ~= reboot_state.enabled or candidate.time ~= reboot_state.time
            or table.concat(candidate.weekdays, ",") ~= table.concat(reboot_state.weekdays, ",") then
            return false, "reboot version conflict"
        end
        return true
    end
    candidate.last_trigger_ts = reboot_state.last_trigger_ts
    local now = reboot_now()
    if now >= MIN_VALID_TS then candidate.next_run_ts = next_reboot(candidate, now) end
    if not save_reboot(candidate) then return false, "reboot schedule persistence failed" end
    sys.publish("REBOOT_SCHEDULE_UPDATED")
    log.info("scheduler", "reboot schedule saved", candidate.version, candidate.enabled, candidate.time)
    return true
end

local function copy_reboot()
    local candidate = {}
    for key, value in pairs(reboot_state) do candidate[key] = value end
    return candidate
end

local function reboot_task()
    while true do
        local now = reboot_now()
        if reboot_valid and now >= MIN_VALID_TS then
            if not reboot_started or (reboot_state.enabled and not reboot_state.next_run_ts) then
                -- 启动、断电或校时后跳过已错过的时间，不补重启。
                local candidate = copy_reboot()
                candidate.next_run_ts = next_reboot(candidate, now)
                if candidate.next_run_ts == reboot_state.next_run_ts or save_reboot(candidate) then reboot_started = true end
            elseif reboot_state.enabled and now >= reboot_state.next_run_ts then
                -- 与发信、切卡共用互斥；最多允许延后五分钟，超过窗口跳过本次。
                sim.with_operation(function()
                    now = reboot_now()
                    local due = reboot_state.next_run_ts
                    if not reboot_state.enabled or not due or now < due then return end
                    local candidate = copy_reboot()
                    candidate.next_run_ts = next_reboot(candidate, now)
                    local trigger = now - due < 300 and rtos and type(rtos.reboot) == "function"
                    if trigger then candidate.last_trigger_ts = now end
                    if not save_reboot(candidate) then return end
                    if not trigger then log.warn("scheduler", "reboot occurrence skipped", due); return end
                    reboot_running = true
                    log.info("scheduler", "scheduled reboot", common.ts_text(now), candidate.version)
                    status.publish()
                    sys.wait((config.INTERVALS or {}).reboot_delay_ms or 3000)
                    local ok, err = pcall(rtos.reboot)
                    reboot_running = false
                    if not ok then log.error("scheduler", "scheduled reboot failed", tostring(err)) end
                end)
            end
        end
        sys.waitUntil("REBOOT_SCHEDULE_UPDATED", 1000)
    end
end

local function task_key(task, source)
    return source .. ":" .. tostring(task.uuid or task.id or task.schedule_task_id or task.name)
end

local function interval_seconds(task)
    return math.max(1, math.floor((tonumber(task.interval_ms)
        or (tonumber(task.interval_days) or 1) * 86400000) / 1000))
end

local function save_state()
    local ok, err = kv.save(STATE_KEY, state)
    if not ok then log.error("scheduler", "state save failed", tostring(err)) end
    return ok
end

local function init_state()
    if loaded then return end
    loaded = true
    local stored
    stored, valid = kv.load(STATE_KEY, {})
    if type(stored) ~= "table" then valid = false; return end
    if stored.progress and stored.tasks then
        state = stored
        state.results = state.results or {}
        for _, progress in pairs(state.progress) do
            if progress.pending_result then
                state.results[#state.results + 1] = progress.pending_result
                progress.pending_result = nil
            end
        end
    else
        -- 旧 KV 只有按名称/ID 的下次执行时间；仅迁移已知本地配置任务。
        for _, task in ipairs((config.SCHEDULED_SMS or {}).tasks or {}) do
            local old = stored[tostring(task.id or task.schedule_task_id or task.name or task.receiver)]
            if type(old) == "table" then state.progress[task_key(task, "config")] = old end
        end
    end
end

function scheduler.sync_version()
    init_state()
    return state.sync_version or 0
end

function scheduler.sync_tasks(tasks, sync_version)
    init_state()
    if not valid then return false, "scheduled state unreadable" end
    if running then return false, "scheduled task executing; retry" end
    if type(tasks) ~= "table" then return false, "tasks must be an array" end
    for index in pairs(tasks) do
        if type(index) ~= "number" or index < 1 or index > #tasks or index ~= math.floor(index) then
            return false, "tasks must be an array"
        end
    end
    local version = tonumber(sync_version) or ((state.sync_version or 0) + 1)
    if version < (state.sync_version or 0) then return false, "stale sync_version" end
    if sync_version ~= nil and version == state.sync_version then return true, nil, #state.tasks end
    if version < 1 or version ~= math.floor(version) or #tasks > 64 then return false, "invalid sync version or task count" end

    local candidate, next_progress, seen = {}, {}, {}
    for key, progress in pairs(state.progress) do
        if key:sub(1, 7) == "config:" then next_progress[key] = progress end
    end
    for _, task in ipairs(tasks) do
        if type(task) ~= "table" or not (task.uuid or task.id or task.schedule_task_id)
            or type(task.receiver) ~= "string" or task.receiver == ""
            or type(task.content) ~= "string" or task.content == ""
            or (task.sim_id ~= nil and common.normalize_sim_id(task.sim_id) == nil) then
            return false, "invalid scheduled task"
        end
        local key = task_key(task, "manager")
        if seen[key] then return false, "duplicate scheduled task" end
        seen[key] = true
        local normalized = {
            id = task.id or task.schedule_task_id, uuid = task.uuid, name = task.name,
            enabled = task.enabled ~= false, sim_id = common.normalize_sim_id(task.sim_id),
            receiver = task.receiver, content = task.content,
            interval_ms = tonumber(task.interval_ms) or (tonumber(task.interval_days) or 180) * 86400000,
            initial_delay_ms = tonumber(task.initial_delay_ms) or 0,
            next_run_ts = tonumber(task.next_run_ts), revision = task.revision,
            expected_iccid = task.expected_iccid,
            grace_days = tonumber(task.grace_days) or 3,
            max_retries = tonumber(task.max_retries) or 3,
            retry_interval_minutes = tonumber(task.retry_interval_minutes) or 60,
            cycle_due_ts = tonumber(task.cycle_due_ts), deadline_ts = tonumber(task.deadline_ts),
            retry_count = tonumber(task.retry_count) or 0, last_success_ts = tonumber(task.last_success_ts)
        }
        if normalized.interval_ms < 1000 then return false, "invalid interval" end
        if normalized.grace_days < 1 or normalized.grace_days > 30 or normalized.max_retries < 0
            or normalized.max_retries > 10 or normalized.retry_interval_minutes < 1
            or normalized.retry_interval_minutes > 1440 then return false, "invalid retry policy" end
        candidate[#candidate + 1] = normalized
        local previous = state.progress[key]
        if task.revision ~= nil and previous and previous.revision == task.revision then
            next_progress[key] = previous
        else
            next_progress[key] = { next_run_ts = normalized.next_run_ts, revision = task.revision,
                cycle_due_ts = normalized.cycle_due_ts, deadline_ts = normalized.deadline_ts,
                attempt_no = normalized.retry_count, last_success_ts = normalized.last_success_ts }
        end
    end
    local previous = state
    state = { sync_version = version, tasks = candidate, progress = next_progress, results = state.results }
    if not save_state() then state = previous; return false, "scheduled state persistence failed" end
    sys.publish("SCHEDULED_SMS_UPDATED")
    log.info("scheduler", "scheduled_sms_sync", version, #candidate)
    return true, nil, #candidate
end

-- 回执独立于任务定义，删除任务或修改版本不会删除尚未确认的执行结果。
local function publish_results()
    for _, result in ipairs(state.results) do
        local id = result.execution_id
        if not result_inflight[id] then
            result_inflight[id] = true
            local accepted = status.publish_event("scheduled_sms_result", result, 1, { func = function(ok)
                result_inflight[id] = nil
                if not ok then return end
                for index, pending in ipairs(state.results) do
                    if pending.execution_id == id then
                        table.remove(state.results, index)
                        if not save_state() then table.insert(state.results, index, pending) end
                        break
                    end
                end
            end })
            if not accepted then result_inflight[id] = nil end
        end
    end
end

local function run_task(task, source, now)
    if task.enabled == false or not task.receiver or not task.content then return end
    local key = task_key(task, source)
    local progress = state.progress[key]
    if not progress then progress = {}; state.progress[key] = progress end
    if progress.paused_reason then return end
    if not progress.next_run_ts then
        progress.next_run_ts = tonumber(task.next_run_ts) or (now + math.floor(
            (tonumber(task.initial_delay_ms) or (config.INTERVALS or {}).scheduled_sms_initial_delay_ms or 30000) / 1000))
        if not save_state() then progress.next_run_ts = nil; return end
    end
    if progress.next_run_ts > now then return end
    if #state.results >= 64 then
        log.error("scheduler", "result queue full; execution deferred", key)
        return
    end
    local due = progress.next_run_ts
    local cycle_due = progress.cycle_due_ts or due
    local deadline = progress.deadline_ts or (cycle_due + (tonumber(task.grace_days) or 3) * 86400)
    local attempt = (progress.attempt_no or 0) + 1
    local execution_id = key .. ":" .. tostring(task.revision or 1) .. ":" .. tostring(cycle_due) .. ":" .. attempt
    local result = {
        schedule_task_id = task.id or task.schedule_task_id,
        schedule_task_uuid = task.uuid, schedule_name = task.name, source = source,
        execution_id = execution_id, scheduled_ts = cycle_due, sync_version = state.sync_version,
        revision = task.revision, next_run_ts = due, attempt_no = attempt,
        schedule_result_protocol = 2, cycle_due_ts = cycle_due, deadline_ts = deadline,
        expected_iccid = task.expected_iccid,
        sim_id = task.sim_id, receiver = task.receiver, content = task.content,
        success = false, result_status = "unknown", error = "device restarted during scheduled execution"
    }
    -- 先保存本次意图并暂停；断电恢复仅补报 unknown，不能推进到下一周期自动重发。
    progress.cycle_due_ts, progress.deadline_ts = cycle_due, deadline
    progress.attempt_no, progress.paused_reason = attempt, "unknown"
    result.paused_reason = "unknown"
    state.results[#state.results + 1] = result
    if not save_state() then
        progress.attempt_no, progress.paused_reason = attempt - 1, nil
        table.remove(state.results)
        return
    end
    running = true
    local ran, ok, err, outcome, detail
    if not task.expected_iccid or task.expected_iccid == "" then
        ran, ok, err, outcome, detail = true, false, "scheduled card identity is not verified", "failed", { error_code = "identity_unverified" }
    elseif now > deadline then
        ran, ok, err, outcome, detail = true, false, "scheduled deadline exceeded", "failed", { error_code = "deadline_exceeded" }
    else
        ran, ok, err, outcome, detail = pcall(sms_forwarder.send, task.receiver, task.content, execution_id, {
            sim_id = task.sim_id, schedule_task_id = result.schedule_task_id,
            schedule_task_uuid = task.uuid, schedule_name = task.name, expected_iccid = task.expected_iccid,
            revision = task.revision, attempt_no = attempt, deadline_ts = deadline
        })
    end
    running = false
    if not ran then err, ok, outcome = tostring(ok), false, "unknown" end
    detail = detail or {}
    if ok then
        progress.last_success_ts = now
        progress.next_run_ts = now + interval_seconds(task)
        progress.cycle_due_ts = progress.next_run_ts
        progress.deadline_ts = progress.next_run_ts + (tonumber(task.grace_days) or 3) * 86400
        progress.attempt_no, progress.paused_reason = 0, nil
    elseif outcome ~= "unknown" and detail.retryable == true
        and attempt <= (tonumber(task.max_retries) or 3)
        and now + (tonumber(task.retry_interval_minutes) or 60) * 60 <= deadline then
        progress.next_run_ts = now + (tonumber(task.retry_interval_minutes) or 60) * 60
        progress.paused_reason = nil
    else
        progress.paused_reason = outcome == "unknown" and "unknown" or detail.error_code
            or (detail.retryable and "retry_exhausted" or "send_failed")
    end
    result.success = ok == true
    result.error = err
    result.retryable, result.error_code = detail.retryable == true, detail.error_code
    result.iccid = detail.iccid
    result.next_run_ts, result.cycle_due_ts = progress.next_run_ts, progress.cycle_due_ts
    result.deadline_ts, result.paused_reason = progress.deadline_ts, progress.paused_reason
    result.last_success_ts = progress.last_success_ts
    result.retry_count = math.min(progress.attempt_no, tonumber(task.max_retries) or 3)
    result.result_status = outcome == "unknown" and "unknown" or (ok and "success" or "failed")
    save_state()
    publish_results()
end

local function scheduler_task()
    while true do
        local now = common.now_ts()
        if valid and now >= MIN_VALID_TS then
            publish_results()
            -- 本地与管理任务使用独立身份；同步只替换管理任务集合。
            if (config.SCHEDULED_SMS or {}).enabled then
                for _, task in ipairs((config.SCHEDULED_SMS or {}).tasks or {}) do
                    run_task(task, "config", now)
                end
            end
            for _, task in ipairs(state.tasks) do run_task(task, "manager", now) end
        end
        sys.waitUntil("SCHEDULED_SMS_UPDATED", 1000)
    end
end

function scheduler.diagnostics()
    init_state()
    return { pending_results = #state.results, sync_version = state.sync_version, persistence_valid = valid }
end

function scheduler.start()
    if started then return end
    started = true
    init_state()
    sys.taskInit(scheduler_task)
    init_reboot()
    sys.taskInit(reboot_task)
end

return scheduler
