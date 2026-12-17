package.path = scripts_dir .. "/?.lua;" .. package.path
json = { encode = encode_json, decode = decode_json }
log = { info = function() end, warn = function() end, error = function() end }
errDump = { record = function() end }
clock_ms, tasks, subscriptions, events = 0, {}, {}, {}
sys = {}
function sys.taskInit(fn, ...)
    local task = { co = coroutine.create(fn), at = clock_ms, args = table.pack(...) }
    tasks[#tasks + 1] = task
    return task
end
function sys.subscribe(name, fn)
    subscriptions[name] = subscriptions[name] or {}
    table.insert(subscriptions[name], fn)
end
function sys.publish(name, ...)
    local args = table.pack(...)
    events[#events + 1] = { name = name, args = args }
    for _, task in ipairs(tasks) do
        if task.event == name then
            task.event, task.at, task.args = nil, clock_ms, table.pack(true, ...)
        end
    end
    for _, fn in ipairs(subscriptions[name] or {}) do fn(table.unpack(args, 1, args.n)) end
end
function sys.wait(ms) return coroutine.yield(nil, ms) end
function sys.waitUntil(name, ms) return coroutine.yield(name, ms or 10000000) end
function run_for(ms)
    local finish, steps = clock_ms + ms, 0
    while true do
        local candidate
        for _, task in ipairs(tasks) do
            if task.at <= finish and (not candidate or task.at < candidate.at) then candidate = task end
        end
        if not candidate then break end
        clock_ms = candidate.at
        local args = candidate.args or table.pack(false)
        candidate.args, candidate.event = nil, nil
        local ok, event, delay = coroutine.resume(candidate.co, table.unpack(args, 1, args.n))
        assert(ok, event)
        if coroutine.status(candidate.co) == "dead" then
            candidate.at = math.huge
        else
            candidate.event, candidate.at = event, clock_ms + (delay or 0)
        end
        steps = steps + 1
        assert(steps < 10000, "scheduler runaway")
    end
    clock_ms = finish
end
function defer(ms, fn) sys.taskInit(function() sys.wait(ms); fn() end) end
storage, writes, fail_write = {}, 0, nil
fskv = {
    init = function() return true end,
    get = function(key) return storage[key] end,
    set = function(key, value)
        writes = writes + 1
        if fail_write and fail_write(key, value) then return false end
        local bytes = type(value) == "string" and value or json.encode(value)
        assert(#bytes <= 4095, "single value overflow")
        storage[key] = type(value) == "table" and json.decode(json.encode(value)) or value
        return true
    end,
    del = function(key) storage[key] = nil; return true end
}
cfg = {
    DEVICE_ID = "test-device", DEVICE_MODEL = "air8000",
    COMMAND_AUTH = { enabled = true, token = "test-token" }, MQTT = { enabled = true, host = "test" },
    SMS_CONTROL_WHITELIST_NUMBERS = { "10000" },
    SIM = { switch_timeout_ms = 300 }, SIM_POLL = { enabled = false },
    SMS = { ready_timeout_ms = 200, send_timeout_ms = 300 },
    ERRORS = setmetatable({}, { __index = function(_, k) return { msg = k } end })
}
package.loaded.config = cfg
package.loaded.util_notify = { send = function() end, test_channel = function() return true end }
package.loaded.util_scheduler = { sync_tasks = function() return true end, reboot_schedule = function() return {} end }
package.loaded.util_net = { get_public_ip = function() end }
active_slot, sms_count = 0, 0
mobile = {
    simid = function(slot) if slot ~= nil then active_slot = slot end; return active_slot end,
    iccid = function() return "card-" .. active_slot end,
    imsi = function() return "460001234567890" end,
    number = function() return "number-" .. active_slot end,
    imei = function() return "test-device" end
}
rtos = { tick = function() return clock_ms end }
sms = { send = function() sms_count = sms_count + 1; return true end }
function results(event)
    local found = {}
    for _, item in ipairs(events) do
        if item.name == "SEND_DATA_REQ" and item.args[1] == event then
            found[#found + 1] = json.decode(item.args[3])
        end
    end
    return found
end
