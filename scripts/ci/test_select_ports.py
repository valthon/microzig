#!/usr/bin/env python3
"""Tests of select_ports.py against this tree's real build files."""
import re
import unittest

import select_ports
from select_ports import ROOT, port_names, select


class SelectPorts(unittest.TestCase):
    def assertSelects(self, path, ports):
        self.assertEqual(select([path]), sorted(ports), path)

    def test_a_port_selects_itself(self):
        self.assertSelects("port/espressif/esp/src/hal/gpio.zig", ["espressif/esp"])
        self.assertSelects("examples/nxp/mcx/src/blinky.zig", ["nxp/mcx"])

    def test_an_example_without_a_port_directory_follows_the_port_it_enables(self):
        self.assertSelects("port/stmicro/stm32/build.zig", ["no_hal/stm32_l031", "stmicro/stm32"])

    def test_host_tests_that_read_another_ports_examples_select_both(self):
        self.assertSelects("examples/nordic/nrf5x/src/usb_hid.zig", ["nordic/nrf5x", "raspberrypi/rp2xxx"])
        self.assertSelects("examples/wch/ch32v/src/usb_cdc.zig", ["raspberrypi/rp2xxx", "wch/ch32v"])

    def test_a_module_selects_the_ports_that_use_it(self):
        self.assertSelects("modules/openthread/build.zig", ["espressif/esp", "nordic/nrf5x", "silabs/efr32"])
        self.assertSelects("modules/zigbee/src/root.zig", ["espressif/esp"])
        self.assertSelects("modules/freertos/build.zig", ["raspberrypi/rp2xxx"])

    def test_shared_inputs_select_every_port(self):
        for path in (
            "build.zig",
            "build.zig.zon",
            "build-internals/build.zig",
            "core/src/microzig.zig",
            "drivers/src/root.zig",
            "modules/bounded-array/build.zig",
            "tools/generate_linker_script.zig",
            "tools/regz/src/main.zig",
            "tools/uf2/build.zig",
            ".tool-versions",
            ".github/workflows/ports.yml",
            ".github/actions/fetch-deps/action.yml",
        ):
            self.assertSelects(path, port_names())

    def test_unrelated_paths_select_nothing(self):
        for path in ("README.md", "docs/design/imu.md", "tools/linter/src/main.zig", "sim/aviron/build.zig"):
            self.assertSelects(path, [])

    def test_every_dependency_exists(self):
        for port in port_names():
            for path in select_ports.dependencies(port) - {f"port/{port}", f"examples/{port}"}:
                self.assertTrue((ROOT / path).exists(), f"{port}: {path}")

    def test_the_workflow_covers_every_port(self):
        workflow = (ROOT / ".github/workflows/ports.yml").read_text()
        jobs = re.split(r"(?m)^  (unit-test|build):\n", workflow)
        for job, top in ((jobs[2], "port"), (jobs[4], "examples")):
            steps = re.findall(r"if: contains\(.*, '([^']+)'\)\n.*\n      working-directory: (\S+)", job)
            self.assertEqual(len(steps), job.count("working-directory:"), "a step has no port condition")
            for port, directory in steps:
                self.assertEqual(directory.split("/", 1)[1], port)
            have = {directory for _, directory in steps}
            want = {str(p.parent.relative_to(ROOT)) for p in ROOT.glob(f"{top}/*/*/build.zig")}
            self.assertEqual(want - have, set())


if __name__ == "__main__":
    unittest.main()
