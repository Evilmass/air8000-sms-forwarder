-- util_led 行为回归：
-- 1) SIM 切换长亮以 sim.is_switching() 为准，DONE 早于等待发布时不得无效长亮
-- 2) 真实切换期间长亮，切换结束立即恢复闪烁
-- 3) 切换卡死时受绝对上限约束，不无限长亮
-- 4) WiFi 断开后显式熄灭且不再闪烁
cfg.SIM = { switch_timeout_ms = 300 }
cfg.LED = {
    enabled = true,
    pin = 146,
    interval_ms = 1000,
    pulse_ms = 50,
    gap_ms = 50,
    quiet_start_hour = 0,
    quiet_end_hour = 0,
    patterns = { no_sim = 1, sim0 = 2, sim1 = 3, unknown_sim = 1 }
}

local level, pulses, setup_pin = 0, 0, nil
gpio = {
    setup = function(pin, value) setup_pin, level = pin, value end,
    set = function(_, value)
        if value == 1 and level == 0 then pulses = pulses + 1 end
        level = value
    end
}

-- 只保留 LED 模块依赖的切换状态查询，避免加载真实 SIM 轮询逻辑
local sim_state = { switching = false }
package.loaded.util_sim = {
    is_switching = function() return sim_state.switching end,
    is_absent = function() return false end,
    get_current = function() return 0 end
}

local led = require "util_led"
led.start()
run_for(10)
assert(setup_pin == 146, "LED task did not initialize configured pin")
assert(level == 0, "LED must start off")

-- 1) 事件竞态：切换在 LED 任务开始等待前已经结束，不应长亮
sys.publish("SIM_SWITCH_START")
sys.publish("SIM_SWITCH_DONE")
run_for(2000)
assert(level == 0, "finished SIM switch must not leave LED solid")

-- 2) WiFi 已连接：按当前 SIM 槽位闪烁
sys.publish("NET_READY", "wifi", "1.2.3.4")
pulses = 0
run_for(2500)
assert(pulses >= 2, "connected WiFi must blink current slot pattern")

-- 3) 真实切换：长亮，结束后立刻熄灭并恢复闪烁
sim_state.switching = true
sys.publish("SIM_SWITCH_START")
run_for(1000)
assert(level == 1, "running SIM switch must keep LED solid")
pulses = 0
sim_state.switching = false
sys.publish("SIM_SWITCH_DONE")
run_for(200)
assert(level == 0, "LED must leave solid right after switch finished")
run_for(1500)
assert(pulses >= 2, "LED must resume normal blinking after switch")

-- 4) 切换卡死：超过 switch_timeout_ms + 宽限期后被强制恢复
sim_state.switching = true
sys.publish("SIM_SWITCH_START")
run_for(1000)
assert(level == 1, "switch start must go solid again")
run_for(5000)
assert(level == 0, "stuck switch must not keep LED solid beyond absolute limit")
sim_state.switching = false

-- 5) WiFi 断开：显式熄灭，且不再闪烁
sys.publish("NET_LOSE", "wifi")
run_for(300)
assert(level == 0, "LED must turn off when WiFi is lost")
local stable = pulses
run_for(2000)
assert(pulses == stable, "disconnected WiFi must not blink")
