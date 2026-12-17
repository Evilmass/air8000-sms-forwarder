local base = 1704038400 -- 2024-01-01 周一 00:00:00，Asia/Shanghai
local wall = base
os.time = function() return wall + math.floor(clock_ms / 1000) end
local count = 0
local kv = require "util_kv"
local status = require "util_status"
status.publish = function() end
rtos.reboot = function()
    local saved = kv.load("reboot_schedule")
    assert(saved.next_run_ts > os.time(), "reboot before durable next occurrence")
    count = count + 1
end
local function reload()
    tasks = {}
    package.loaded.util_scheduler = nil
    local module = require "util_scheduler"
    module.start()
    run_for(0)
    return module
end
local scheduler = reload()
local plan = { version = 1, enabled = true, time = "00:01", weekdays = { 1, 3, 5 } }
assert(scheduler.sync_reboot(plan))
run_for(30000)
assert(count == 0)
local due = scheduler.reboot_schedule().next_run_ts
assert(due == base + 60, "Shanghai weekday/time calculation incorrect")
assert(scheduler.sync_reboot(plan))
assert(scheduler.reboot_schedule().next_run_ts == due, "retry reset next execution")
local stale = { version = 1, enabled = true, time = "00:02", weekdays = { 1 } }
assert(not scheduler.sync_reboot(stale), "same version changed definition")
-- 与发信共用真实 SIM 互斥，不能在操作中途重启。
local sim = require "util_sim"
sys.taskInit(function() sim.with_operation(function() sys.wait(35000); assert(count == 0) end) end)
run_for(34000)
assert(count == 0)
run_for(5000)
assert(count == 1)
assert(scheduler.reboot_schedule().next_run_ts == base + 2 * 86400 + 60)
scheduler = reload()
run_for(5000)
assert(count == 1, "restart repeated the same occurrence")
-- 回拨时钟不能重复执行已持久化消费的周期。
wall = base - 60
scheduler = reload()
run_for(60000)
assert(count == 1, "clock rollback repeated occurrence")
-- 禁用计划和旧版本重放。
plan.version, plan.enabled = 2, false
assert(scheduler.sync_reboot(plan))
assert(not scheduler.sync_reboot(stale))
assert(not scheduler.reboot_schedule().next_run_ts)
-- 写入失败不改变生效配置，也不能执行重启。
fail_write = function(key) return key:find("reboot_schedule", 1, true) == 1 end
plan.version, plan.enabled = 3, true
assert(not scheduler.sync_reboot(plan))
assert(scheduler.reboot_schedule().version == 2)
fail_write = nil
-- 设备关机错过的计划直接跳至下一次。
wall, clock_ms = base, 0
assert(scheduler.sync_reboot(plan))
wall = base + 120
scheduler = reload()
assert(scheduler.reboot_schedule().next_run_ts == base + 2 * 86400 + 60)
assert(count == 1)
-- 本次执行意图持久化失败，保留下一次重试但不重启。
plan.version, plan.time, plan.weekdays = 4, "00:03", { 1, 2, 3, 4, 5, 6, 7 }
assert(scheduler.sync_reboot(plan))
fail_write = function(key) return key == "reboot_schedule:meta" end
run_for(65000)
assert(count == 1)
fail_write = nil
run_for(4000)
assert(count == 2)
-- 墙钟向前跳超过五分钟时跳过，不能补执行。
wall = wall + 86400 + 600
run_for(1000)
assert(count == 2)
assert(scheduler.reboot_schedule().next_run_ts > os.time())
-- 校时前即使运行计时器很大也不能触发。
os.time = function() return 0 end
rtos.tick = function() return 2000000000 end
plan.version = 5
assert(scheduler.sync_reboot(plan))
run_for(2000)
assert(count == 2 and not scheduler.reboot_schedule().clock_ready)
os.time = function() return base + 10 * 86400 end
run_for(1000)
assert(count == 2 and scheduler.reboot_schedule().next_run_ts > os.time())
-- 明确拒绝错误格式与异常星期集合。
for _, value in ipairs({ "24:00", "3:00", "03:60", "03:00:00" }) do
    assert(not scheduler.sync_reboot({ version = 6, enabled = true, time = value, weekdays = { 1 } }))
end
for _, value in ipairs({ {}, { 0 }, { 8 }, { 1, 1 }, { "1" }, { monday = 1 } }) do
    assert(not scheduler.sync_reboot({ version = 6, enabled = true, time = "03:00", weekdays = value }))
end
storage["reboot_schedule:meta"] = { bank = 0, count = 1, bytes = 100 }
storage["reboot_schedule:0:1"] = nil
scheduler = reload()
assert(not scheduler.reboot_schedule().persistence_valid)
plan.version = 6
assert(not scheduler.sync_reboot(plan), "corrupt storage silently overwritten")
