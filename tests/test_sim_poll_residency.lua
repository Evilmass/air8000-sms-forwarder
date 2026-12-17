-- 双卡轮询的切换完成事件只负责唤醒，不能缩短当前卡的驻留时间。
cfg.SIM_POLL = { enabled = true, poll_interval_ms = 180000 }
local switches = {}
local removal_warnings = 0
log.warn = function(tag, message)
    if tag == "sms" and message == "sim_poll SIM removed during wait, switching immediately" then
        removal_warnings = removal_warnings + 1
    end
end
mobile.simid = function(slot)
    if slot ~= nil then
        active_slot = slot
        switches[#switches + 1] = { slot = slot, at = clock_ms }
        sys.publish("SIM_IND", "NORDY")
        defer(50, function()
            sys.publish("SIM_IND", "RDY")
            sys.publish("SMS_READY")
        end)
    end
    return active_slot
end

local sim = require "util_sim"
sim.start()
sys.publish("SIM_IND", "RDY")
sys.publish("SMS_READY")
local forwarder = require "util_sms"
forwarder.start()

-- 第二槽初始未知，先在 SIM0 停留 60 秒探测，再按配置各停留 180 秒。
run_for(61000)
assert(#switches == 1 and active_slot == 1 and sim.get_slot_count() == 2,
    "initial probe did not discover the second SIM")
run_for(10000)
assert(#switches == 1, "SIM_SWITCH_DONE caused an immediate second switch")
run_for(180000 - (clock_ms - switches[1].at) - 100)
assert(#switches == 1, "SIM1 visit ended before 180 seconds")
run_for(2000)
assert(#switches == 2 and switches[2].at - switches[1].at >= 180000,
    "SIM1 did not complete its 180-second visit")

run_for(10000)
assert(#switches == 2, "SIM0 switched again after a spurious wake")
run_for(180000 - (clock_ms - switches[2].at) - 100)
assert(#switches == 2, "SIM0 visit ended before 180 seconds")
run_for(2000)
assert(#switches == 3 and switches[3].at - switches[2].at >= 180000,
    "SIM0 did not complete its 180-second visit")
assert(removal_warnings == 0, "normal SIM switches were reported as removals")

-- 运行时缩短间隔应重算当前驻留时间，不再等待旧的 180 秒。
run_for(12000)
assert(forwarder.set_poll_interval(10000))
run_for(1000)
assert(#switches == 4, "runtime interval update did not advance an overdue visit")
assert(forwarder.set_poll_interval(180000))
run_for(170000)
assert(#switches == 4, "SIM switched before the restored 180-second interval")

-- 临近旧截止时间时外部切卡，新槽位必须重新驻留完整周期。
local external_target = active_slot == 0 and 1 or 0
local external_ok
sys.taskInit(function() external_ok = sim.switch_sim(external_target) end)
run_for(1000)
assert(external_ok and #switches == 5 and active_slot == external_target,
    "external switch did not complete")
run_for(15000)
assert(#switches == 5, "polling used the old slot's deadline after an external switch")

-- 真实 NORDY 应唤醒轮询，立即切回另一张已知在位的卡。
sys.publish("SIM_IND", "NORDY")
run_for(1000)
assert(#switches == 6 and active_slot ~= external_target and sim.slot_has_card(external_target) == false,
    "SIM removal did not trigger a prompt switch")
assert(removal_warnings == 1, "confirmed SIM removal was not reported once")
