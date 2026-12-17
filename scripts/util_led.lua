--[[
@module  util_led
@summary LED 状态指示模块（单灯：WiFi 连接 + SIM 卡槽状态 + SIM 切换指示 + 静默时段）
@version 002.000.001
@date    2026.09.27
@usage
仅使用 Air8000 板载网络指示灯 GPIO146（蓝色），通过不同闪烁次数
在一个 LED 上同时反映 WiFi 和 SIM 状态。

config.LED.patterns 定义各状态的闪烁次数（0=该状态下不亮灯）：
- no_sim       WiFi 已连接，当前无 SIM 在位
- sim0         WiFi 已连接，SIM0 槽激活
- sim1         WiFi 已连接，SIM1 槽激活
- unknown_sim  未知 SIM 槽兜底

长亮只用于 SIM 切换：以 sim.is_switching() 为真值，并受 switch_timeout_ms + 宽限期
绝对上限约束；切换结束或超时后立即恢复闪烁。WiFi 未连接和静默时段显式熄灭，
不依赖 gpio.setup 的初始电平。

参考 ref/demo/led_blink/led_blink_app.lua 和
ref/demo/gpio/gpio_output_task.lua 的 GPIO 控制模式。

注意：Air8000 仅有一个板载网络指示灯（GPIO146，蓝色），不支持多色。
]]

local config = require "config"
local sim = require "util_sim"

local led = {}

-- WiFi 连接状态，由 NET_READY / NET_LOSE 事件维护
local wifi_connected = false

-- SIM 切换信号标记：由 SIM_SWITCH_START 事件设置，只用于唤醒 led_task 尽快进入长亮。
-- 切换是否仍在进行以 sim.is_switching() 为准，避免事件竞态导致误长亮。
local sim_switch_active = false

-- SIM 切换长亮宽限期（毫秒）：在 config.SIM.switch_timeout_ms 之上多等一小段时间，
-- 覆盖切换收尾和事件调度延迟，避免灯在实际切换结束前先熄灭。
local SIM_SWITCH_LED_GRACE_MS = 5000

--- SIM 切换长亮的绝对上限（毫秒）
--- SIM_SWITCH_DONE 只唤醒当前等待者、不补发历史事件：若切换在 LED 任务开始等待前
--- 就已结束（如 mobile.simid 快速拒绝），只看事件会把灯白亮满整个超时。
--- 因此长亮统一受本上限约束。
--- @return number 毫秒
local function sim_switch_solid_limit_ms()
    return ((config.SIM or {}).switch_timeout_ms or 60000) + SIM_SWITCH_LED_GRACE_MS
end

--- 当前是否真的有 SIM 切换在执行（以 util_sim 状态为真值）
--- @return boolean
local function switch_running()
    return (sim.is_switching and sim.is_switching() == true) or false
end

-- ========== 静态配置 ==========

--- 获取 config.lua 中的 LED 配置
--- @return table 合并后的配置表
function led.get_effective_config()
    local defaults = config.LED or {}

    return {
        enabled = defaults.enabled,
        pin = defaults.pin or 146,
        interval_ms = tonumber(defaults.interval_ms) or 5000,
        pulse_ms = tonumber(defaults.pulse_ms) or 150,
        gap_ms = tonumber(defaults.gap_ms) or 300,
        quiet_start_hour = tonumber(defaults.quiet_start_hour) or 0,
        quiet_end_hour = tonumber(defaults.quiet_end_hour) or 8,
        patterns = {
            no_sim = tonumber((defaults.patterns or {}).no_sim) or 1,
            sim0 = tonumber((defaults.patterns or {}).sim0) or 2,
            sim1 = tonumber((defaults.patterns or {}).sim1) or 3,
            unknown_sim = tonumber((defaults.patterns or {}).unknown_sim) or 1
        }
    }
end

-- ========== LED 控制辅助 ==========

--- 短闪：拉高 pulse_ms 毫秒后拉低
--- @param pin number GPIO 引脚号
--- @param pulse_ms number 点亮时长（毫秒）
local function flash(pin, pulse_ms)
    pcall(gpio.set, pin, 1)
    sys.wait(pulse_ms or 150)
    pcall(gpio.set, pin, 0)
end

--- 连闪 count 次，每次亮 pulse_ms，间隔 gap_ms
--- count=0 时跳过（该状态下不亮灯）
--- @param pin number GPIO 引脚号
--- @param count number 闪烁次数（0=不闪）
--- @param pulse_ms number 点亮时长（毫秒）
--- @param gap_ms number 两次闪烁之间的间隔（毫秒）
local function flash_n(pin, count, pulse_ms, gap_ms)
    if count <= 0 then
        return
    end
    for i = 1, count do
        flash(pin, pulse_ms)
        if i < count then
            sys.wait(gap_ms or 300)
        end
    end
end

-- ========== 单灯组合指示任务 ==========

--- 在指定间隔内分段等待并检查 SIM 切换标记
--- @param interval_ms number 等待间隔
local function wait_interval_with_switch_check(interval_ms)
    local elapsed = 0
    while elapsed < interval_ms and not sim_switch_active do
        sys.wait(100)
        elapsed = elapsed + 100
    end
end

--- 单灯综合指示任务：
--- 每 N 秒根据 WiFi 和 SIM 状态闪烁不同次数。
--- 闪烁次数从 config.LED.patterns 读取。
--- patterns.xxx.count = 0 时该状态下不亮灯（跳过该周期）。
local function led_task()
    local cfg = led.get_effective_config()
    if not cfg.enabled then
        log.info("led", "disabled by config")
        return
    end

    local pin = cfg.pin
    gpio.setup(pin, 0)
    log.info("led", "init", "pin=" .. tostring(pin),
        "interval=" .. tostring(cfg.interval_ms) .. "ms",
        "patterns no_sim=" .. tostring(cfg.patterns.no_sim) ..
        " sim0=" .. tostring(cfg.patterns.sim0) ..
        " sim1=" .. tostring(cfg.patterns.sim1))

    while true do
        if not cfg.enabled then
            pcall(gpio.set, pin, 0)
            sys.wait(60000)
        else
            -- 静默时段检查：quiet_start_hour <= hour < quiet_end_hour 时关闭 LED
            -- 使用 os.date("*t") 获取 Asia/Shanghai (UTC+8) 本地时间
            local now = os.date("*t")
            local hour = now and now.hour or 12
            if hour >= cfg.quiet_start_hour and hour < cfg.quiet_end_hour then
                pcall(gpio.set, pin, 0)
                -- 每分钟检查一次是否离开静默时段
                sys.wait(60000)
            elseif sim_switch_active then
                -- SIM 切换：长亮直到切换真正结束（sim.is_switching() 为假）或到达绝对上限
                sim_switch_active = false
                if switch_running() then
                    log.info("led", "SIM switch active, solid on until done")
                    pcall(gpio.set, pin, 1)
                    -- SIM_SWITCH_DONE 只用于快速唤醒；切换是否结束以 sim.is_switching() 为准，
                    -- 避免 DONE 早于本次等待发布时把灯白亮满超时。
                    local limit = sim_switch_solid_limit_ms()
                    local waited = 0
                    while switch_running() and waited < limit do
                        sys.waitUntil("SIM_SWITCH_DONE", 100)
                        waited = waited + 100
                    end
                    pcall(gpio.set, pin, 0)
                    if switch_running() then
                        log.warn("led",
                            "SIM switch LED timeout after " .. tostring(limit) .. "ms, force resume")
                    else
                        log.info("led", "SIM switch done, resume normal blink")
                    end
                else
                    -- 切换已在收到信号前结束：不点亮，避免事件竞态造成无效长亮
                    log.info("led", "SIM switch already finished, skip solid")
                end
            elseif not wifi_connected then
                -- WiFi 未连接：明确熄灭（不依赖 gpio.setup 初始电平），等待 NET_READY
                -- 等待期间每 100ms 检查 SIM 切换标记，切换开始立即转长亮
                pcall(gpio.set, pin, 0)
                local elapsed = 0
                while elapsed < 5000 and not sim_switch_active do
                    if wifi_connected then
                        break
                    end
                    sys.waitUntil("NET_READY", 100)
                    elapsed = elapsed + 100
                end
            elseif sim.is_absent() then
                -- WiFi 已连接，但当前 SIM 槽无卡
                flash_n(pin, cfg.patterns.no_sim, cfg.pulse_ms, cfg.gap_ms)
                local state_label = cfg.patterns.no_sim == 0 and "off" or (tostring(cfg.patterns.no_sim) .. "x")
                log.info("led", "blink", state_label, "WiFi OK, no SIM")
                wait_interval_with_switch_check(cfg.interval_ms)
            else
                local slot = sim.get_current()
                local count
                local state_label
                if slot == 0 then
                    count = cfg.patterns.sim0
                    state_label = "SIM0"
                elseif slot == 1 then
                    count = cfg.patterns.sim1
                    state_label = "SIM1"
                else
                    count = cfg.patterns.unknown_sim
                    state_label = "unknown"
                end
                flash_n(pin, count, cfg.pulse_ms, cfg.gap_ms)
                local label_text = count == 0 and "off" or (tostring(count) .. "x")
                log.info("led", "blink", label_text, "WiFi OK", state_label)
                wait_interval_with_switch_check(cfg.interval_ms)
            end
        end
    end
end

-- ========== 事件订阅 ==========

local function on_net_ready(adapter, ip)
    wifi_connected = true
end

local function on_net_lose(adapter)
    wifi_connected = false
end

local function on_sim_switch_start()
    sim_switch_active = true
    log.info("led", "SIM switch start signal received")
end

local function on_sim_switch_done()
    -- SIM_SWITCH_DONE 仅用于唤醒 led_task 的等待
    -- 切换是否结束以 sim.is_switching() 为准，led_task 在长亮循环中自行收尾
end

-- ========== 启动入口 ==========

function led.start()
    local led_cfg = led.get_effective_config()
    if not led_cfg.enabled then
        log.info("led", "disabled by config")
        return
    end

    sys.subscribe("NET_READY", on_net_ready)
    sys.subscribe("NET_LOSE", on_net_lose)
    sys.subscribe("SIM_SWITCH_START", on_sim_switch_start)
    sys.subscribe("SIM_SWITCH_DONE", on_sim_switch_done)

    sys.taskInit(led_task)

    log.info("led", "started", "pin=" .. tostring(led_cfg.pin))
end

return led
