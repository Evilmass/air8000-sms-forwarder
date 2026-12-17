package.loaded.util_scheduler = nil
local scheduler = require "util_scheduler"
local commands = require "util_commands"
local command = { command_id = "reboot-plan", command = "reboot_schedule_sync",
    args = { version = 1, enabled = true, time = "03:00", weekdays = { 7 } },
    auth = { token = "wrong" } }
sys.taskInit(commands.handle, command)
run_for(0)
assert(scheduler.reboot_schedule().version == 0, "unauthenticated plan accepted")
command.auth.token = "test-token"
sys.taskInit(commands.handle, command)
run_for(0)
assert(scheduler.reboot_schedule().version == 1)
local replies = results("command_result")
assert(replies[#replies].success and replies[#replies].version == 1)
assert(replies[#replies].reboot_schedule.enabled)
local writes_before = writes
sys.taskInit(commands.handle, command)
run_for(0)
assert(writes == writes_before, "duplicate command rewrote persisted schedule")
