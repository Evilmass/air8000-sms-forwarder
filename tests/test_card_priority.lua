cfg.SIM_POLL = { enabled = true, poll_interval_ms = 1000 }
mobile.simid = function(slot)
    if slot ~= nil then
        active_slot = slot
        sys.publish("SIM_IND", "NORDY")
        defer(50, function() sys.publish("SIM_IND", "RDY"); sys.publish("SMS_READY") end)
    end
    return active_slot
end
local sim = require "util_sim"
sim.start()
sys.publish("SIM_IND", "RDY")
sys.publish("SMS_READY")
local forwarder = require "util_sms"
forwarder.start()
run_for(65000)
assert(sim.get_slot_count() == 2)
local accepted
sys.taskInit(function() accepted = forwarder.prioritize_sim({sim_id=1, duration_seconds=30, expected_iccid="card-1"}) end)
run_for(500)
assert(accepted and active_slot == 1)
run_for(20000)
assert(active_slot == 1 and forwarder.priority_status().active)
local extended
sys.taskInit(function() extended = forwarder.prioritize_sim({sim_id=1, duration_seconds=600}) end)
run_for(0)
assert(not extended, "priority was extended indefinitely")
run_for(12000)
assert(not forwarder.priority_status().active, "expired priority remained active")
assert(sim.slot_snapshots()[1].iccid == "card-0" and sim.slot_snapshots()[2].iccid == "card-1")
local result
sys.taskInit(function() result = table.pack(forwarder.send("10001", "protected", "wrong-card", {sim_id=0, expected_iccid="replacement"})) end)
run_for(500)
assert(result[1] == false and result[4].error_code == "sim_identity_mismatch" and not result[4].retryable)
assert(sms_count == 0, "wrong card submitted an SMS")
