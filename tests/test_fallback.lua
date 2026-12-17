local sent = 0
package.loaded.util_notify_channels = {
    send = function() sent = sent + 1; return true end,
    log_status = function() end
}
package.loaded.util_notify = nil
cfg.NOTIFY = { mode = "auto", enabled = true, fallback_timeout_seconds = 2,
    channels = {{ type = "feishu", enabled = true, config = {} }} }
local notify = require "util_notify"
local forwarder = require "util_sms"
local kv = require "util_kv"
forwarder.start()
notify.start()
sys.publish("SMS_INC", "sender", "server available")
run_for(0)
local id = kv.load("sms_receive_inbox")[1].payload.message_id
assert(forwarder.receipt({message_id=id, stored=true, notification="pending"}))
assert(#kv.load("sms_receive_inbox") == 1, "ingest ack incorrectly completed notification")
run_for(1000)
assert(sent == 0)
assert(forwarder.receipt({message_id=id, stored=true, notification="delivered"}))
run_for(2000)
assert(sent == 0, "cloud success still triggered fallback")

sys.publish("SMS_INC", "sender", "server unavailable")
run_for(3000)
assert(sent == 1, "timeout did not trigger local notification")
local entry = kv.load("sms_receive_inbox")[1]
assert(entry.payload.fallback_state == "sent")
id = entry.payload.message_id
run_for(5000)
assert(sent == 1, "completed fallback was enqueued repeatedly")

tasks, subscriptions = {}, {}
package.loaded.util_notify, package.loaded.util_sms = nil, nil
notify = require "util_notify"
forwarder = require "util_sms"
forwarder.start()
notify.start()
run_for(3000)
assert(sent == 1, "restart resent a confirmed local notification")
assert(forwarder.receipt({message_id=id, stored=true, notification="fallback"}))
assert(#kv.load("sms_receive_inbox") == 0)
assert(next((kv.load("sms_fallback_state"))) == nil)

-- 云端和设备端均失败时先回报最终失败，再凭管理端确认释放已有云端副本。
cfg.NOTIFY.channels = {}
sys.publish("SMS_INC", "sender", "no fallback channels")
run_for(3000)
entry = kv.load("sms_receive_inbox")[1]
assert(entry.payload.fallback_state == "failed")
assert(forwarder.receipt({message_id=entry.payload.message_id, stored=true, notification="failed"}))
assert(#kv.load("sms_receive_inbox") == 1, "unreported fallback failure discarded")
assert(forwarder.receipt({message_id=entry.payload.message_id, stored=true, notification="failed", fallback_state="failed"}))
assert(#kv.load("sms_receive_inbox") == 0, "terminal failure leaked inbox capacity")

-- 最后一次外部请求中断后，重启不能突破最大尝试次数。
cfg.NOTIFY.channels = {{type="feishu", enabled=true, config={}}}
cfg.NOTIFY.max_retry = 0
assert(kv.save("sms_fallback_state", { interrupted = {payload={message_id="interrupted"},
    state="sending", jobs={{channel_index=1, channel_type="feishu", attempts=1}}} }))
tasks, subscriptions = {}, {}
package.loaded.util_notify = nil
notify = require "util_notify"
notify.start()
local before = sent
run_for(2000)
assert(sent == before, "restart exceeded retry limit")
assert(kv.load("sms_fallback_state").interrupted.state == "failed")
