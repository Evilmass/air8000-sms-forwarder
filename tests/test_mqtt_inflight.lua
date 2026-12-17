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
local closes = 0
function client:disconnect() closes = closes + 1; callback(self, "disconnect") end
function client:close() end
cfg.MQTT.inflight_timeout_ms = 5000
cfg.MQTT.reconnect_delay_ms = 100
local transport = require "util_mqtt_client"
transport.start()
run_for(0)
callback(client, "sent", 1)
run_for(0)
local writes_before = writes
sys.publish("SEND_DATA_REQ", "sms_sent", "air8000/test/up/sms_sent", "critical", 1)
run_for(0)
assert(transport.diagnostics().inflight, "critical item not in flight")
assert(writes - writes_before <= 3, "publishing rewrote snapshot beyond enqueue")
-- PUBACK 丢失但连接未断：超时后主动重连并重发同一条目。
local count_before = #published
run_for(4000)
assert(closes == 0, "reconnected before inflight timeout")
run_for(2000)
assert(closes == 1 and transport.diagnostics().inflight_timeouts == 1, "inflight timeout did not reconnect")
run_for(1000)
assert(#published > count_before and published[#published].body == "critical" or
    published[#published - 1].body == "critical", "timed-out item was not republished")
assert(#require("util_kv").load("mqtt_send_queue") == 1, "timed-out item lost from snapshot")
