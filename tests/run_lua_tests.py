"""Run device behavior tests without hardware (Python 3 + lupa)."""

import json
import sys
import unittest
from pathlib import Path

ROOT = Path(__file__).resolve().parents[1]
sys.path.insert(0, str(ROOT / ".test-deps"))
from lupa.lua54 import LuaRuntime


class DeviceTests(unittest.TestCase):
    def setUp(self):
        self.lua = LuaRuntime(unpack_returned_tuples=True)

        def from_lua(value):
            if hasattr(value, "items"):
                pairs = dict(value.items())
                if pairs and set(pairs) == set(range(1, len(pairs) + 1)):
                    return [from_lua(pairs[i]) for i in range(1, len(pairs) + 1)]
                return {str(k): from_lua(v) for k, v in pairs.items()}
            return value

        self.lua.globals().encode_json = lambda value: json.dumps(
            from_lua(value), ensure_ascii=False, separators=(",", ":")
        )

        def decode(value):
            parsed = json.loads(value)
            return (
                self.lua.table_from(parsed, recursive=True)
                if isinstance(parsed, (list, dict))
                else parsed
            )

        self.lua.globals().decode_json = decode
        self.lua.globals().scripts_dir = (ROOT / "scripts").as_posix()
        self.lua.execute((ROOT / "tests/harness.lua").read_text(encoding="utf-8"))

    def run_lua(self, name):
        self.lua.execute((ROOT / "tests" / name).read_text(encoding="utf-8"))

    def test_kv_atomic_snapshots_and_sequence(self):
        self.run_lua("test_kv.lua")

    def test_status_without_package_loaded(self):
        self.run_lua("test_status.lua")

    def test_command_authentication_and_replay(self):
        self.run_lua("test_commands.lua")

    def test_command_hardening(self):
        self.run_lua("test_commands_hardening.lua")

    def test_sim_and_sms(self):
        self.run_lua("test_sms.lua")

    def test_durable_sms_inbox(self):
        self.run_lua("test_inbox.lua")

    def test_volatile_inbox_and_fallback_load(self):
        self.run_lua("test_inbox_volatile.lua")

    def test_automatic_notification_fallback(self):
        self.run_lua("test_fallback.lua")

    def test_card_guard_and_temporary_priority(self):
        self.run_lua("test_card_priority.lua")

    def test_slow_sim_switch_and_priority_command(self):
        self.run_lua("test_sim_contention.lua")

    def test_poll_during_priority_switch(self):
        self.run_lua("test_priority_contention.lua")

    def test_led_switch_indication_is_bounded(self):
        self.run_lua("test_led.lua")

    def test_sim_operation_queue(self):
        self.run_lua("test_sim_operation_queue.lua")

    def test_scheduled_failure_compensation(self):
        self.run_lua("test_scheduler_retry.lua")

    def test_single_sim_poll_and_hotplug(self):
        self.run_lua("test_sim_poll.lua")

    def test_dual_sim_poll_residency(self):
        self.run_lua("test_sim_poll_residency.lua")

    def test_mqtt_ack_and_retain(self):
        self.run_lua("test_mqtt.lua")

    def test_mqtt_inflight_timeout(self):
        self.run_lua("test_mqtt_inflight.lua")

    def test_scheduled_task_persistence(self):
        self.run_lua("test_scheduler.lua")

    def test_scheduled_inflight_crash(self):
        self.run_lua("test_scheduler_crash.lua")

    def test_reboot_schedule_persistence_and_clock(self):
        self.run_lua("test_reboot_schedule.lua")

    def test_reboot_schedule_command_authentication(self):
        self.run_lua("test_reboot_command.lua")

    def test_network_time_sync_and_recovery(self):
        self.run_lua("test_time_sync.lua")

    def test_all_scripts_compile(self):
        for script in (ROOT / "scripts").glob("*.lua"):
            with self.subTest(script=script.name):
                self.lua.execute(
                    "assert(load(...))", script.read_text(encoding="utf-8")
                )

    def test_notification_business_results(self):
        self.run_lua("test_notifications.lua")

    def test_security_hardening(self):
        self.run_lua("test_security_hardening.lua")


if __name__ == "__main__":
    unittest.main(verbosity=2)
