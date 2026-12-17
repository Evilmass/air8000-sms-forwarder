local epoch = os.time()
os.time = function() return epoch + math.floor(clock_ms / 1000) end
local sends, mode = 0, "retry"
package.loaded.util_sms = { send = function()
    sends = sends + 1
    if mode == "retry" then return false, "not ready", "failed", {retryable=true} end
    if mode == "unknown" then return false, "timeout", "unknown", {retryable=false} end
    return true, nil, "sent", {iccid="card-0"}
end }
package.loaded.util_scheduler = nil
local scheduler = require "util_scheduler"
local task = { id=1, uuid="retry", revision=1, expected_iccid="card-0", receiver="10001", content="keepalive",
    next_run_ts=epoch, interval_ms=86400000, max_retries=2, retry_interval_minutes=1, grace_days=1 }
assert(scheduler.sync_tasks({task}, 1))
scheduler.start()
run_for(0)
local kv = require "util_kv"
local progress = kv.load("scheduled_sms_state").progress["manager:retry"]
assert(sends == 1 and progress.next_run_ts == epoch + 60 and not progress.paused_reason)
mode = "success"
run_for(60000)
progress = kv.load("scheduled_sms_state").progress["manager:retry"]
assert(sends == 2 and progress.last_success_ts == epoch + 60 and progress.next_run_ts == epoch + 60 + 86400)
assert(progress.attempt_no == 0)
task.revision, task.next_run_ts, mode = 2, os.time(), "unknown"
assert(scheduler.sync_tasks({task}, 2))
run_for(1000)
progress = kv.load("scheduled_sms_state").progress["manager:retry"]
assert(progress.paused_reason == "unknown")
run_for(180000)
assert(sends == 3, "uncertain SMS was automatically retried")
