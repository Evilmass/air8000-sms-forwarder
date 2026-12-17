local kv = require "util_kv"
local forwarder = require "util_sms"
forwarder.start()
local body = string.rep("长短信", 600)
sys.publish("SMS_INC", "sender", body)
local durable = kv.load("sms_receive_inbox")
assert(#durable == 1 and durable[1].payload.content == body, "capture did not persist complete long SMS")
local id = durable[1].payload.message_id
run_for(0)
assert(#results("sms_received") == 1)
run_for(31000)
assert(#results("sms_received") == 2, "lost application receipt was not retried")
assert(results("sms_received")[2].message_id == id)
assert(#kv.load("sms_receive_inbox") == 1, "transport publication deleted inbox")

tasks, subscriptions = {}, {}
package.loaded.util_sms = nil
forwarder = require "util_sms"
forwarder.start()
run_for(0)
local replay = results("sms_received")
assert(replay[#replay].message_id == id and replay[#replay].content == body)
assert(not forwarder.receipt({ message_id = id, stored = false }))
fail_write = function(key) return key == "sms_receive_inbox:meta" end
assert(not forwarder.receipt({ message_id = id, stored = true, notification = "delivered" }))
assert(#kv.load("sms_receive_inbox") == 1, "failed acknowledgement write removed inbox")
fail_write = nil
assert(forwarder.receipt({ message_id = id, stored = true, notification = "not_requested" }))
assert(#kv.load("sms_receive_inbox") == 0)

cfg.SMS.inbox_max_items = 1
sys.publish("SMS_INC", "sender", "first retained")
sys.publish("SMS_INC", "sender", "second waits")
assert(#kv.load("sms_receive_inbox") == 1)
assert(forwarder.diagnostics().receive_queued == 1)
local first = kv.load("sms_receive_inbox")[1].payload.message_id
assert(forwarder.receipt({ message_id = first, stored = true, notification = "delivered" }))
run_for(1000)
assert(kv.load("sms_receive_inbox")[1].payload.content == "second waits")
assert(forwarder.diagnostics().receive_queued == 0)

local second = kv.load("sms_receive_inbox")[1].payload.message_id
local commands = require "util_commands"
commands.handle({ command = "sms_receipt", args = {message_id=second, stored=true}, auth={token="bad"} })
assert(#kv.load("sms_receive_inbox") == 1, "unauthenticated receipt removed SMS")
commands.handle({ command = "sms_receipt", args = {message_id=second, stored=true}, auth={token="test-token"} })
assert(#kv.load("sms_receive_inbox") == 0)
