local kv = require "util_kv"
local controls = {}
sys.subscribe("SMS_CONTROL_COMMAND", function(sender, text, id) controls[#controls + 1] = id end)
local forwarder = require "util_sms"

-- 收件箱加载前到达的兜底结果必须落盘，不能在空表上返回成功。
local stored_id = "sms-in-preloaded"
assert(kv.save("sms_receive_inbox", { { payload = { message_id = stored_id, sender = "s", content = "c",
    receipt_protocol = 1 }, notify_mode = "auto", created_ts = 1000, dispatched = true } }))
local notify = require "util_notify"
local handler
notify.set_fallback_result_handler = function(fn) handler = fn end
forwarder.start()
assert(handler(stored_id, "failed"))
assert(kv.load("sms_receive_inbox")[1].payload.fallback_state == "failed", "fallback result lost before inbox load")
assert(forwarder.receipt({ message_id = stored_id, stored = true, notification = "failed", fallback_state = "failed" }))
run_for(0)

-- Flash 持续写失败：内存短信仍需上报，控制命令延后到持久化成功后执行。
fail_write = function(key) return tostring(key):find("sms_receive_inbox", 1, true) ~= nil end
sys.publish("SMS_INC", "10000", "#status")
run_for(0)
local reported = results("sms_received")
local volatile = reported[#reported]
assert(volatile.content == "#status" and volatile.persistence_failed, "volatile SMS was not reported")
assert(#controls == 0, "volatile SMS executed control command")
assert(forwarder.diagnostics().receive_queued == 1)
run_for(31000)
assert(results("sms_received")[#results("sms_received")].message_id == volatile.message_id,
    "volatile SMS report was not retried")

fail_write = nil
run_for(1000)
assert(#kv.load("sms_receive_inbox") == 1 and forwarder.diagnostics().receive_queued == 0)
local latest = results("sms_received")[#results("sms_received")]
assert(latest.message_id == volatile.message_id and not latest.persistence_failed,
    "recovered SMS not republished as durable")
assert(#controls == 1 and controls[1] == volatile.message_id, "deferred control command not executed once")
run_for(31000)
assert(#controls == 1, "deferred control command executed twice")

-- 内存短信获管理端确认后直接释放。
fail_write = function(key) return tostring(key):find("sms_receive_inbox", 1, true) ~= nil end
sys.publish("SMS_INC", "sender", "ack in RAM")
run_for(0)
local ram = results("sms_received")[#results("sms_received")]
assert(ram.persistence_failed)
assert(forwarder.receipt({ message_id = ram.message_id, stored = true, notification = "delivered" }))
assert(forwarder.diagnostics().receive_queued == 0, "acknowledged volatile SMS was retained")
fail_write = nil

-- prioritize_sim 的 expected_iccid 允许数字类型。
cfg.SIM_POLL = { enabled = true }
mobile.iccid = function() return "12345678" end
local ok, err
sys.taskInit(function()
    ok, err = forwarder.prioritize_sim({ sim_id = 0, duration_seconds = 30, expected_iccid = 12345678 })
end)
run_for(1000)
assert(err ~= "SIM identity changed", "numeric expected_iccid compared without tostring")
