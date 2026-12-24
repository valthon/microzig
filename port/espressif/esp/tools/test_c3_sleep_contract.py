"""Check source-level boundary contracts and actual linked RAM handoff calls."""

import re
import unittest
from pathlib import Path

PORT = Path(__file__).resolve().parents[1]
HAL = PORT / "src/hal"
BENCH = PORT.parents[2] / "examples/espressif/esp/src/selftest_sleep_c3_deep.zig"


class SleepContract(unittest.TestCase):
    def test_watchdog_flashboot_default(self):
        source = (HAL / "sleep_c3_deep.zig").read_text()
        arm = source.split("fn install_watchdog(", 1)[1].split("\n}", 1)[0]
        writes = re.findall(r"rtc\.WDTCONFIG0\.write\((.*?)\);", arm, re.S)
        self.assertEqual(len(writes), 2)
        self.assertEqual(writes, ["config", "config"])
        self.assertRegex(arm, r"\.WDT_FLASHBOOT_MOD_EN\s*=\s*0")
        self.assertRegex(arm, r"\.WDT_EN\s*=\s*0")

    def test_light_diagnostics_pointer(self):
        source = (HAL / "sleep_c3_api.zig").read_text()
        wrapper = source.split("pub fn enter_light_sleep(", 1)[1]
        self.assertIn("}, config.diagnostics);", wrapper)
        self.assertNotIn("defer", wrapper)

    def test_bench_records_pad_settle_mode(self):
        bench = BENCH.read_text()
        self.assertIn(".mode = command.mode", bench)
        self.assertIn("entry.mode", bench.split("fn consume(", 1)[1].split("fn wake_failure(", 1)[0])

    def test_reject_diagnostics_precede_request_clear(self):
        source = (HAL / "sleep_c3_deep.zig").read_text()
        disarm = source.split("inline fn disarm_attempt(", 1)[1].split("const PadPreparation", 1)[0]
        self.assertLess(disarm.index("clear_request();"), disarm.index("disable_gpio_selection();"))
        handoff = source.split("fn Handoff(", 1)[1].split("noinline fn request(", 1)[0]
        self.assertLess(handoff.index("disarm_attempt(self.requested, mask != 0);"), handoff.index("self.undo.restore(mask);"))
        plan = (HAL / "sleep_c3_plan.zig").read_text().split("pub inline fn commit_attempt", 1)[1]
        self.assertLess(plan.index("io.capture_reject();"), plan.index("io.rollback(mask, true);"))

    def test_bench_runs_hardware_admission_probes(self):
        source = BENCH.read_text()
        self.assertIn("refusal_failure(held_gpio", source)
        self.assertIn("refusal_failure(incompatible_watchdog", source)

    def test_bench_checks_writable_pad_and_rollback_state(self):
        bench = BENCH.read_text()
        wake_failure = bench.split("fn wake_failure(", 1)[1].split("const Command", 1)[0]
        order = [r"FUN_IE\s*=\s*1", r"FUN_IE\s*==\s*1", r"FUN_IE\s*=\s*0", r"FUN_IE\s*==\s*0"]
        for pattern in order:
            match = re.search(pattern, wake_failure)
            self.assertIsNotNone(match, pattern)
            wake_failure = wake_failure[match.end():]
        active = bench.split("const Active = struct", 1)[1].split("fn seed_alarm", 1)[0]
        entry = (HAL / "sleep_c3_deep.zig").read_text().split("fn expect_event(", 1)[0]
        undo = entry.split("fn save(", 1)[1].split("noinline fn restore", 1)[0]
        changed = set(re.findall(r"rtc\.([A-Z0-9_]+)\.(?:write(?:_raw)?|modify)\(", entry))
        changed -= {"TIME_UPDATE", "SLP_TIMER0", "SLP_TIMER1", "INT_CLR_RTC", "WDTFEED"}
        changed.update(f"WDTCONFIG{i}" for i in range(5))
        for register in sorted(changed):
            with self.subTest(register=register):
                self.assertIn(f"rtc.{register}.", active)
        self.assertIn("p.GPIO.ENABLE.", active)
        self.assertIn("p.GPIO.OUT.", active)
        self.assertIn("p.GPIO.PIN[", active)
        self.assertIn("p.GPIO.FUNC_OUT_SEL_CFG", active)
        self.assertIn("p.IO_MUX.GPIO", active)
        self.assertIn("p.SYSTEM.SYSCLK_CONF", active)
        self.assertIn("p.USB_DEVICE.CONF0", active)
        for selector in re.findall(r"rom\.regi2c_read_mask(\([^)]*\))", undo):
            self.assertIn(f"rom.regi2c_read_mask{selector}", active)

    def test_design_documents_strobe_fence_clear(self):
        source = (PORT.parents[2] / "docs/design/esp32c3-sleep.md").read_text()
        self.assertNotIn("Write target, clear MAIN_TIMER, then arm", source)
        self.assertIn("Strobe the compare, fence, then W1C MAIN_TIMER", source)

if __name__ == "__main__":
    unittest.main()
