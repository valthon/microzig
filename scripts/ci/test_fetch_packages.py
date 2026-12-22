#!/usr/bin/env python3
"""Tests of fetch_packages.py against this tree's real manifests. They use no network."""
import contextlib
import http.client
import io
import os
import tempfile
import unittest
from pathlib import Path
from unittest import mock

import fetch_packages
from fetch_packages import cache_key, every_directory, packages, write_project


class FetchPackages(unittest.TestCase):
    def urls(self, *directories):
        return " ".join(packages(directories).values())

    def test_lazy_packages_are_included(self):
        self.assertIn("Atmel.ATmega_DFP", self.urls("port/microchip/atmega"))
        self.assertIn("esp-zigbee-sdk", self.urls("examples/espressif/esp"))

    def test_an_example_does_not_bring_in_other_ports(self):
        urls = self.urls("port/nxp/lpc", "examples/nxp/lpc")
        self.assertIn("libxml2", urls)
        self.assertNotIn("atpack", urls)
        self.assertNotIn("mcux-soc-svd", urls)

    def test_an_example_brings_in_the_port_it_enables(self):
        self.assertIn("stm32-data-generated", self.urls("examples/no_hal/stm32_l031"))

    def test_the_full_set_contains_every_other_set(self):
        full = packages(every_directory()).items()
        for directory in every_directory() + [".", "tools/regz", "modules/openthread"]:
            self.assertLessEqual(packages([directory]).items(), full, directory)

    def test_the_key_depends_on_the_hashes_only(self):
        self.assertEqual(cache_key({"b": "x", "a": "y"}), cache_key({"a": "z", "b": "x"}))
        self.assertNotEqual(cache_key({"a": "x"}), cache_key({"a": "x", "b": "x"}))

    def test_the_project_lists_each_package_without_lazy(self):
        package_set = packages(every_directory())
        with tempfile.TemporaryDirectory() as directory:
            write_project(Path(directory), package_set)
            manifest = (Path(directory) / "build.zig.zon").read_text()
        self.assertEqual(manifest.count(".hash ="), len(package_set))
        self.assertNotIn("lazy", manifest)

    def test_a_retry_ignores_what_a_cut_off_attempt_left(self):
        with tempfile.TemporaryDirectory() as directory:
            store = Path(directory) / "p"
            store.mkdir()
            (store / "outdated.tar.gz").touch()
            attempts = []

            def zig(command, env, **_):
                unpacked = Path(env["ZIG_LOCAL_PKG_DIR"])
                unpacked.mkdir(exist_ok=True)
                attempts.append(command)
                if len(attempts) == 1:
                    (unpacked / ".tmp-0123").mkdir()
                    raise fetch_packages.subprocess.CalledProcessError(1, command)
                (unpacked / "hash").mkdir()
                (store / "hash.tar.gz").touch()

            with (
                mock.patch.dict(os.environ, {"ZIG_GLOBAL_CACHE_DIR": directory}),
                mock.patch.object(fetch_packages.subprocess, "run", zig),
                mock.patch.object(fetch_packages.time, "sleep"),
                # Its ::warning:: lines would become annotations of the run.
                contextlib.redirect_stdout(io.StringIO()),
            ):
                fetch_packages.fetch({"hash": "https://example.com/package.tar.gz"})
            self.assertEqual(len(attempts), 2)
            self.assertEqual([path.name for path in store.iterdir()], ["hash.tar.gz"])

    def test_a_cut_off_vendor_download_is_only_a_warning(self):
        response = mock.MagicMock()
        response.__enter__.return_value.read.side_effect = http.client.IncompleteRead(b"")
        output = io.StringIO()
        with (
            tempfile.TemporaryDirectory() as directory,
            mock.patch.object(fetch_packages.urllib.request, "urlopen", return_value=response),
            contextlib.redirect_stdout(output),
        ):
            package_set = {"hash": fetch_packages.ATPACK_HOST + "a.atpack"}
            fetch_packages.fetch_atpacks_from_vendor(Path(directory), package_set, Path(directory))
        self.assertIn("::warning::" + fetch_packages.ATPACK_VENDOR, output.getvalue())


if __name__ == "__main__":
    unittest.main()
