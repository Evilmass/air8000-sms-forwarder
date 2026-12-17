-- 优先命令正在切卡时轮询到期，后台不能使用之前选定的目标反向切回。
cfg.SIM.switch_timeout_ms = 60000
cfg.SIM_POLL = { enabled = true, poll_interval_ms = 10000 }
local sim = require "util_sim"
sim.start()
for slot = 1, 0, -1 do
    active_slot = slot
    sys.publish("SIM_IND", "RDY")
    sys.publish("SMS_READY")
end
local switches = 0
mobile.simid = function(slot)
    if slot ~= nil then
        active_slot = slot
        switches = switches + 1
        sys.publish("SIM_IND", "NORDY")
        defer(100, function() sys.publish("SIM_IND", "RDY") end)
        defer(20000, function() sys.publish("SMS_READY") end)
    end
    return active_slot
end
local forwarder = require "util_sms"
forwarder.start()
run_for(9000)
local accepted
sys.taskInit(function()
    accepted = forwarder.prioritize_sim({ sim_id = 1, duration_seconds = 30, expected_iccid = "card-1" })
end)
run_for(20100)
assert(accepted and active_slot == 1)
run_for(25000)
assert(switches == 1 and active_slot == 1 and forwarder.priority_status().active,
    "polling queued a switch that escaped the active priority")
