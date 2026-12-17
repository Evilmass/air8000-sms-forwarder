local sends = 0
package.loaded.util_sms = { send = function()
    sends = sends + 1
    sys.wait(10000)
    return true
end }
package.loaded.util_scheduler = nil
cfg.SCHEDULED_SMS = { enabled = true, tasks = {
    { name = "local", receiver = "10001", content = "local", expected_iccid = "card-0", initial_delay_ms = 0, interval_ms = 86400000 }
} }
local scheduler = require "util_scheduler"
scheduler.start()
run_for(0)
assert(sends == 1)
assert(not scheduler.sync_tasks({}, 1), "sync replaced an executing schedule")
package.loaded.util_scheduler = nil
tasks = {}
scheduler = require "util_scheduler"
assert(scheduler.sync_tasks({}, 1))
scheduler.start()
run_for(0)
assert(sends == 1, "restart repeated ambiguous execution")
local stored = require("util_kv").load("scheduled_sms_state")
assert(stored.progress["config:local"], "sync removed local task progress")
assert(stored.results[1].result_status == "unknown")
assert(results("scheduled_sms_result")[1].result_status == "unknown")
