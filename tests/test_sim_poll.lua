cfg.SIM_POLL = { enabled = true, poll_interval_ms = 1000 }
local hotplug, switched = nil, 0
local present = { [0] = true, [1] = false }
gpio = { WAKEUP6 = 6, debounce = function() end, setup = function(_, fn) hotplug = fn end }
mobile.simid = function(slot)
    if slot ~= nil then
        switched = switched + 1
        active_slot = slot
        sys.publish("SIM_IND", "NORDY")
        if present[slot] then
            defer(50, function() sys.publish("SIM_IND", "RDY"); sys.publish("SMS_READY") end)
        end
    end
    return active_slot
end
mobile.flymode = function(_, on)
    if not on and present[active_slot] then
        defer(50, function() sys.publish("SIM_IND", "RDY"); sys.publish("SMS_READY") end)
    end
end
local sim = require "util_sim"
sim.start()
sys.publish("SIM_IND", "RDY")
sys.publish("SMS_READY")
require("util_sms").start()
run_for(65000)
assert(active_slot == 0 and sim.slot_has_card(1) == false, "empty slot probe did not return to good SIM")
local paused_count = switched
run_for(10000)
assert(switched == paused_count, "single SIM kept switching to empty slot")
present[1] = true
hotplug(0)
run_for(70000)
assert(sim.get_slot_count() == 2 and switched > paused_count, "hotplug did not resume two-SIM polling")
