-- 真实轮询占锁 20 秒时下发优先收信：不能在第 5 秒误报 busy。
cfg.SIM.switch_timeout_ms = 60000
cfg.SIM_POLL = { enabled = true, poll_interval_ms = 10000 }
mobile.imsi = function() return "234100000000000" end
mobile.getCellInfo = function() return {} end
local switches = {}
mobile.simid = function(slot)
    if slot ~= nil then
        active_slot = slot
        switches[#switches + 1] = { slot = slot, at = clock_ms }
        sys.publish("SIM_IND", "NORDY")
        defer(100, function() sys.publish("SIM_IND", "RDY") end)
        defer(20000, function() sys.publish("SMS_READY") end)
    end
    return active_slot
end
local sim = require "util_sim"
sim.start()
sys.publish("SIM_IND", "RDY")
sys.publish("SMS_READY")
local forwarder = require "util_sms"
forwarder.start()
run_for(59000)
assert(#switches == 0, "unknown carrier shortened initial SIM visit")
run_for(1100)
assert(active_slot == 1 and sim.is_switching())
local command = { command_id = "slow-priority", command = "prioritize_sim",
    args = { sim_id = 0, expected_iccid = "card-0", duration_seconds = 30 },
    auth = { token = "test-token" } }
sys.taskInit(require("util_commands").handle, command)
run_for(6000)
assert(#results("command_result") == 0, "priority failed while normal SIM switch was still in progress")
run_for(34300)
local replies = results("command_result")
assert(#replies == 1 and replies[1].success, "priority did not execute after slow switch")
assert(active_slot == 0 and forwarder.priority_status().active)
assert(sim.get_carrier() == nil and sim.get_slot_count() == 2, "unknown carrier changed card presence")
local count = #switches
run_for(20000)
assert(active_slot == 0 and #switches == count, "polling overrode priority with a stale target")
run_for(9000)
assert(forwarder.priority_status().active, "lock wait consumed the priority duration")
run_for(1200)
assert(not forwarder.priority_status().active and active_slot == 1, "expiry did not resume the other SIM")
-- 普通 switch_sim 命令也必须等待在途轮询，不能中断它或在 5 秒后误报。
sys.taskInit(require("util_commands").handle, { command_id = "slow-manual-switch", command = "switch_sim",
    args = { sim_id = 0 }, auth = { token = "test-token" } })
run_for(6000)
assert(#results("command_result") == 1, "manual switch failed before the active operation completed")
run_for(40000)
replies = results("command_result")
assert(#replies == 2 and replies[2].success, "manual switch failed after waiting for normal polling")
