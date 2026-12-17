local reboots = 0
rtos.reboot = function() reboots = reboots + 1 end
cfg.SMS_CONTROL_WHITELIST_NUMBERS = { "10000", "13800000000" }
local kv = require "util_kv"
local sim = require "util_sim"
local commands = require "util_commands"
commands.start()

local function last_result()
    local messages = results("command_result")
    return messages[#messages]
end

-- 白名单短信不在映射表内的 # 命令不得透传执行。
sys.publish("SMS_CONTROL_COMMAND", "10000", "#reboot", "m1")
run_for(5000)
assert(reboots == 0, "whitelisted SMS executed unmapped reboot")
assert(last_result().error == "CMD_UNSUPPORTED", "unmapped SMS command not reported unsupported")
sys.publish("SMS_CONTROL_COMMAND", "10000", "#set_poll_interval 20000", "m2")
run_for(100)
assert(last_result().error == "CMD_UNSUPPORTED")

-- 收件号码带 +86/0086 前缀仍能匹配 11 位白名单号码。
sys.publish("SMS_CONTROL_COMMAND", "+8613800000000", "#unknown_op", "m3")
run_for(100)
assert(last_result().error == "CMD_UNSUPPORTED", "+86 sender rejected by whitelist")
sys.publish("SMS_CONTROL_COMMAND", "008613800000000", "#unknown_op", "m4")
run_for(100)
assert(last_result().error == "CMD_UNSUPPORTED", "0086 sender rejected by whitelist")
sys.publish("SMS_CONTROL_COMMAND", "+8613800000001", "#status", "m5")
run_for(100)
assert(last_result().error == "CMD_NOT_WHITELISTED", "different number accepted")

-- 缺少 command_id 的 MQTT 命令直接拒绝，不临时生成 ID。
sys.taskInit(commands.handle, { command = "set_poll_interval", args = { interval_ms = 20000 },
    auth = { token = "test-token" } })
run_for(100)
assert(last_result().error == "command_id required", "command without id executed")
assert(last_result().command_id == nil)

-- 历史全部为 unknown 时淘汰最旧 unknown，不能永久阻塞。
local filled = {}
for i = 1, 64 do filled[i] = { id = "old-" .. i, command = "send_sms", state = "unknown",
    result = { command_id = "old-" .. i, result_status = "unknown" } } end
assert(kv.save("command_history", filled))
package.loaded.util_commands = nil
commands = require "util_commands"
sys.taskInit(commands.handle, { command_id = "fresh", command = "set_poll_interval",
    args = { interval_ms = 20000 }, auth = { token = "test-token" } })
run_for(100)
assert(last_result().command_id == "fresh" and last_result().success, "unknown records blocked history")
local history = kv.load("command_history")
assert(#history == 64 and history[1].id == "old-2" and history[64].id == "fresh")

-- 手动重启与定时重启一致，持 SIM 互斥，不在其他 SIM 操作期间重启。
sys.taskInit(function()
    sim.with_operation(function() sys.wait(1000); return true end)
end)
run_for(10)
sys.taskInit(commands.handle, { command_id = "reboot-1", command = "reboot", args = {},
    auth = { token = "test-token" } })
run_for(800)
assert(reboots == 0, "manual reboot ignored SIM mutex")
run_for(5000)
assert(reboots == 1, "manual reboot did not run after mutex release")
assert(last_result().command_id == "reboot-1" and last_result().success)
