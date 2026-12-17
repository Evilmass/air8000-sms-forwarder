-- 使用真实业务模块，复现设备只有 require、没有 package.loaded 的运行环境。
package.loaded.util_notify = nil
package.loaded.util_scheduler = nil
local status = require "util_status"
require "util_sms"
require "util_mqtt_client"
require "util_scheduler"
require "util_notify"
package.loaded = nil

status.start()
run_for(0)
sys.publish("NET_READY")
run_for(13000)

local heartbeat = results("status")
local retained = results("status-retain")
local boot = results("boot")
local device_info = results("device_info")
assert(#heartbeat == 2, "heartbeat task stopped after its first snapshot")
assert(#retained == 2 and retained[2].online == true, "online status was not published")
assert(#boot == 1, "boot snapshot was not published")
assert(#device_info == 1, "device information was not published")
assert(#results("firmware_version") == 1, "firmware version was not published")

for _, payload in ipairs({ heartbeat[1], heartbeat[2], retained[2], boot[1], device_info[1] }) do
    assert(payload.device_id == cfg.DEVICE_ID)
    assert(payload.schedule_sync_version == 0)
    assert(#payload.sim_slots == 2 and payload.sim_priority.active == false)
    local diagnostics = assert(payload.diagnostics, "snapshot lost diagnostics")
    assert(diagnostics.sequence_readable == true)
    assert(diagnostics.util_mqtt_client.queued == 0)
    assert(diagnostics.util_sms.inbox_pending == 0)
    assert(diagnostics.util_notify.mode == "direct")
    assert(diagnostics.util_scheduler.sync_version == 0)
end
