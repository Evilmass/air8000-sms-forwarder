local count = 0
package.loaded.util_sms = { send = function()
    count = count + 1
    sys.wait(100)
    return true
end }
local commands = require "util_commands"
commands.start()
sys.publish("SMS_CONTROL_COMMAND", "10000", "#send_sms 10001 hello")
run_for(200)
assert(count == 1, "whitelist SMS incorrectly requires MQTT token")
sys.publish("SMS_CONTROL_COMMAND", "99999", "#send_sms 10001 rejected")
local command = { command_id = "one", command = "send_sms", args = { receiver = "10001", content = "hi" },
    auth = { token = "invalid" }, source = "sms" }
sys.taskInit(commands.handle, command)
run_for(200)
assert(count == 1, "external source bypasses MQTT authentication")
command.auth.token = "test-token"
sys.taskInit(commands.handle, command)
sys.taskInit(commands.handle, command)
run_for(200)
assert(count == 2, "concurrent duplicate executed")
package.loaded.util_commands = nil
commands = require "util_commands"
sys.taskInit(commands.handle, command)
run_for(200)
assert(count == 2, "reboot duplicate executed")
local kv = require "util_kv"
local history = kv.load("command_history")
history[#history + 1] = { id = "inflight", command = "send_sms", state = "processing" }
assert(kv.save("command_history", history))
package.loaded.util_commands = nil
commands = require "util_commands"
command.command_id = "inflight"
sys.taskInit(commands.handle, command)
run_for(200)
assert(count == 2, "uncertain command after reboot executed")
local messages = results("command_result")
assert(messages[#messages].result_status == "unknown")
command.command_id = "storage-error"
fail_write = function() return true end
sys.taskInit(commands.handle, command)
run_for(200)
assert(count == 2, "side effect executed without durable intent")
