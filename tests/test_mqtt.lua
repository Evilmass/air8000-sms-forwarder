local inbox = {}
function sys.sendMsg(name, event, ...)
    inbox[name] = inbox[name] or {}
    inbox[name][#inbox[name] + 1] = { event, ... }
    sys.publish("task:" .. name)
end
function sys.waitMsg(name)
    inbox[name] = inbox[name] or {}
    while #inbox[name] == 0 do sys.waitUntil("task:" .. name) end
    return table.remove(inbox[name], 1)
end
function sys.cleanMsg(name) inbox[name] = {} end
function sys.taskInitEx(fn, name) return sys.taskInit(fn) end
package.loaded.util_net.is_ready = function() return true end
package.loaded.util_status = {
    device_id = function() return "test" end, now = function() return 1000 end,
    snapshot = function() return {} end, down_topic = function() return "air8000/test/down/command" end,
    online_topic = function() return "air8000/test/status" end,
    up_topic = function(event) return "air8000/test/up/" .. event end
}
local published, callback, will = {}, nil, nil
local client = {}
function client:auth() return true end
function client:on(cb) callback = cb end
function client:will(topic, body, qos, retain) will = { qos, retain } end
function client:subscribe() callback(self, "suback", true); return true end
function client:connect() callback(self, "conack"); return true end
function client:publish(topic, body, qos, retain)
    published[#published + 1] = { topic = topic, body = body, retain = retain }
    return #published
end
mqtt = { create = function() return client end }
local transport = require "util_mqtt_client"
transport.start()
run_for(0)
assert(will[1] == 1 and will[2] == 1)
assert(published[1].retain == 1, "online must be retained")
for i = 1, 4 do sys.publish("SEND_DATA_REQ", "sms_received", "air8000/test/up/sms_received", string.rep("x", 1500), 1) end
run_for(0)
local queue = require("util_kv").load("mqtt_send_queue")
assert(#queue == 4, "multi-shard queue lost items")
callback(client, "sent", 999)
run_for(0)
assert(#published == 1 and transport.diagnostics().ack_mismatch == 1)
callback(client, "sent", 1)
run_for(0)
assert(#published == 2 and published[2].retain == 0)
callback({}, "sent", 2)
run_for(0)
assert(#published == 2, "ack from stale client consumed current item")
cfg.MQTT.max_queue = 4
for i = 1, 10 do sys.publish("SEND_DATA_REQ", "sms_received", "air8000/test/up/sms_received", "queued", 1) end
assert(transport.diagnostics().overflow > 0, "queue overflow was silent")
fail_write = function() return true end
sys.publish("SEND_DATA_REQ", "sms_received", "air8000/test/up/sms_received", "not-persisted", 1)
assert(transport.diagnostics().persist_failures > 0, "Flash failure was silent")
