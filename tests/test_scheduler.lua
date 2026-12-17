local count = 0
package.loaded.util_sms = { send = function() count = count + 1; return true end }
package.loaded.util_scheduler = nil
local scheduler = require "util_scheduler"
local now = os.time()
local definitions = { { id = 1, uuid = "stable", name = "task", receiver = "10001", content = "hello", revision = 1, expected_iccid = "card-0",
    next_run_ts = now + 3600, interval_ms = 86400000 } }
assert(scheduler.sync_tasks(definitions, 1))
scheduler.start()
run_for(0)
assert(count == 0)
assert(scheduler.sync_tasks(definitions, 1))
assert(not scheduler.sync_tasks(definitions, 0))
package.loaded.util_scheduler = nil
tasks = {} -- 模拟整机重启，清除旧协程
scheduler = require "util_scheduler"
assert(scheduler.sync_version() == 1)
scheduler.start()
run_for(0)
assert(count == 0, "restart lost next execution time")
definitions[1].revision, definitions[1].next_run_ts = 2, now - 1
assert(scheduler.sync_tasks(definitions, 2))
run_for(1000)
assert(count == 1, "explicit schedule update did not replace old progress")
assert(scheduler.sync_tasks(definitions, 2))
run_for(1000)
assert(count == 1, "same version sync repeated execution")
local results = results("scheduled_sms_result")
assert(results[1].execution_id and results[1].next_run_ts > now and results[1].schedule_task_uuid == "stable")
assert(scheduler.sync_tasks({}, 3))
local kv = require "util_kv"
assert(#kv.load("scheduled_sms_state").results == 1, "task deletion lost unacknowledged result")
package.loaded.util_scheduler = nil
tasks = {}
scheduler = require "util_scheduler"
scheduler.start()
run_for(0)
assert(count == 1, "result replay resent SMS")
local callback
for _, event in ipairs(events) do
    if event.name == "SEND_DATA_REQ" and event.args[1] == "scheduled_sms_result" then callback = event.args[5] end
end
assert(callback and #kv.load("scheduled_sms_state").results == 1)
callback.func(true)
assert(#kv.load("scheduled_sms_state").results == 0, "confirmed result retained forever")
assert(not scheduler.sync_tasks({ invalid = true }, 4), "object mistaken for empty task list")
definitions[1].revision = 3
assert(scheduler.sync_tasks(definitions, 4))
run_for(1000)
assert(count == 2)
assert(kv.load("scheduled_sms_state").results[1].execution_id ~= results[1].execution_id,
    "explicit revision reused old execution identity at the same scheduled time")
