"""Host-side acceptance checks. These tests run without pyserial or USB."""

import contextlib
import io
import sys
from types import SimpleNamespace
import unittest
from unittest.mock import Mock, call, patch

with patch.dict(sys.modules, {"serial": Mock()}):
    import usj_hold
    from usj_hold import Capture, arm, completion, require_action_reset, run


REPORT = b"[usb logger: lost at most 1 lines since last confirmed report]\r\n"


def seq(number):
    return f"[0.123456] info (usj_bench): USJ SEQ {number} END\r\n".encode("ascii")


class MaskReportTest(unittest.TestCase):
    def report(self, chip="esp32_c6", cycles=80, edge=8, adjacency="PASS", nested_only=None, missing=None, residual="1.1"):
        report = usj_hold.MaskReport()
        applicable = usj_hold.MASK_SITES | (usj_hold.DETACH_SITES if chip == "esp32_c3" else frozenset())
        with contextlib.redirect_stdout(io.StringIO()) as output:
            hz = usj_hold.DEFAULT_CPU_HZ[chip]
            report.add(f"EDGE cycles={edge} us=0.1 cpu_hz={hz} adjacency={adjacency}".encode())
            for name in applicable - {missing}:
                count = int(name != nested_only)
                report.add(f"SITE {name} count={count} max_cycles={cycles} max_us=1.0 nested=1 nested_max_cycles=10000".encode())
            passed = report.report(chip, usj_hold.residual_us(residual) if residual is not None else None)
        return passed, output.getvalue()

    def test_limit_includes_edge_and_uses_exact_cpu_frequency(self):
        self.assertTrue(self.report()[0])
        passed, output = self.report(cycles=81)
        self.assertFalse(passed)
        self.assertIn("89 cycles 1.112 us FAIL", output)

    def test_missing_and_nested_only_sites_are_unmeasured(self):
        passed, output = self.report(nested_only="raw_request", missing="clock_finish")
        self.assertFalse(passed)
        self.assertIn("MASK raw_request UNMEASURED", output)
        self.assertIn("MASK clock_finish UNMEASURED", output)
        self.assertNotIn("MASK detach_mark", output)

    def test_adjacency_is_required_with_a_residual(self):
        passed, output = self.report(adjacency="FAIL")
        self.assertFalse(passed)
        self.assertIn("MASK FAIL adjacency", output)

    def test_c3_and_reports_without_a_residual_have_no_verdict(self):
        for chip, residual in (("esp32_c3", "0"), ("esp32_h2", None)):
            with self.subTest(chip=chip):
                passed, output = self.report(chip=chip, residual=residual, adjacency="FAIL", missing="producer_claim")
                self.assertTrue(passed)
                self.assertIn("MASK producer_claim UNMEASURED", output)
                self.assertNotIn(" us FAIL", output)
                self.assertEqual("MASK detach_mark" in output, chip == "esp32_c3")

    def test_selftest_ledger_sites_cannot_supply_or_fail_the_product_verdict(self):
        report = usj_hold.MaskReport()
        report.edge = 8, 80_000_000, True
        report.sites = dict.fromkeys(usj_hold.MASK_SITES, (1, 80, 0, 0))
        report.sites.update(dict.fromkeys(usj_hold.LEDGER_SITES.values(), (1, 8000, 0, 0)))
        residual = usj_hold.residual_us("1.1")
        with contextlib.redirect_stdout(io.StringIO()) as output:
            self.assertTrue(report.report("esp32_c6", residual))
            self.assertTrue(report.report("esp32_c6", residual, ledger=True))
        self.assertIn("SELF-TEST MASK selftest_retire 8008 cycles 100.100 us", output.getvalue())
        self.assertNotIn("us FAIL", output.getvalue())
        del report.sites["body_retire"]
        with contextlib.redirect_stdout(io.StringIO()) as output:
            self.assertFalse(report.report("esp32_c6", residual))
        self.assertIn("MASK body_retire UNMEASURED", output.getvalue())


class CaptureTest(unittest.TestCase):
    def verdict(self, data, expected, *responses):
        capture = Capture()
        port = Mock(in_waiting=len(data))
        port.read.return_value = data
        with contextlib.redirect_stdout(io.StringIO()) as output:
            list(capture.lines(port))
            for line in responses:
                capture.record_confirmed_losses(line)
            passed = capture.report(expected)
        return passed, output.getvalue()

    def test_complete_capture_passes_even_with_an_aggregate_report(self):
        passed, output = self.verdict(seq(1) + REPORT + seq(2), 2)
        self.assertTrue(passed)
        self.assertIn("  2 delivered", output)

    def test_repeated_unconfirmed_report_cannot_cover_two_gaps(self):
        passed, output = self.verdict(seq(1) + REPORT + REPORT + seq(4), 4)
        self.assertFalse(passed)
        self.assertIn("  2 UNVERIFIED", output)
        self.assertIn("  3 UNVERIFIED", output)

    def test_report_does_not_cover_a_later_gap(self):
        passed, output = self.verdict(seq(1) + REPORT + seq(2) + seq(4), 4)
        self.assertFalse(passed)
        self.assertIn("  3 UNVERIFIED", output)

    def test_capture_keeps_numbers_received_after_the_acknowledgement(self):
        capture = Capture()
        data = seq(1) + REPORT + b"ARMED D mode=service\r\n" + seq(2)
        port = Mock(in_waiting=len(data))
        port.read.return_value = data
        with contextlib.redirect_stdout(io.StringIO()):
            arm(port, b"D", "service", capture)
        self.assertEqual(capture.delivered, {2})
        self.assertFalse(capture.saw_loss_report)

    def test_reset_prompt_does_not_discard_the_rest_of_the_read(self):
        capture = Capture()
        chunk = seq(1) + b"RESET NOW\r\n" + seq(2) + b"partial"
        port = Mock(in_waiting=len(chunk))
        port.read.return_value = chunk
        self.assertIn(b"RESET NOW", capture.lines(port))
        self.assertEqual(capture.delivered, {1, 2})
        self.assertEqual(capture.partial, b"partial")

    def test_completion_finishes_a_split_line_and_excludes_lines_after_marker(self):
        capture = Capture()
        first = seq(1)
        reply = b"COMPLETE flush=ok max_cycles=12 confirmed_losses=" + b"00" * 20
        chunks = [first[:16], first[16:] + reply[:8], reply[8:] + b"\r\n" + seq(2) + b"partial"]
        port = Mock(in_waiting=128)
        port.read.side_effect = chunks
        capture.lines(port)
        with contextlib.redirect_stdout(io.StringIO()):
            self.assertEqual(completion(port, capture), reply)
        self.assertEqual(capture.delivered, {1})
        self.assertEqual(capture.partial, b"partial")
        port.write.assert_called_once_with(b"M")

    def test_completion_requires_the_handler_cycle_maximum(self):
        for fields in (b"max_cycles=unknown", b"sync_max_cycles=456"):
            port = Mock(in_waiting=1)
            port.read.return_value = b"COMPLETE flush=ok " + fields + b"\r\n"
            with (
                self.subTest(fields=fields),
                contextlib.redirect_stdout(io.StringIO()),
                self.assertRaisesRegex(RuntimeError, "handler cycle maximum"),
            ):
                completion(port, Capture())

    def test_exactly_reported_losses_pass(self):
        evidence = b"COMPLETE flush=ok confirmed_losses=02" + b"00" * 19
        passed, output = self.verdict(seq(1) + REPORT + seq(3), 3, evidence)
        self.assertTrue(passed)
        self.assertIn("  2 covered by a confirmed loss report", output)

    def test_retried_numbered_evidence_only_covers_its_own_numbers(self):
        evidence = b"COMPLETE flush=ok confirmed_losses=02" + b"00" * 19
        passed, output = self.verdict(seq(1) + REPORT + seq(4), 4, evidence, evidence)
        self.assertFalse(passed)
        self.assertIn("  2 covered by a confirmed loss report", output)
        self.assertIn("  3 UNVERIFIED", output)

    def test_gap_without_a_report_is_missing(self):
        passed, output = self.verdict(seq(2), 2)
        self.assertFalse(passed)
        self.assertIn("  1 MISSING", output)


class FullPacketTest(unittest.TestCase):
    def test_zero_residual_includes_reconnect_and_requires_stalled_branch(self):
        for chip in ("esp32_c6", "esp32_h2"):
            with self.subTest(chip=chip), contextlib.redirect_stdout(io.StringIO()) as output:
                report = usj_hold.MaskReport()
                report.edge = 8, usj_hold.DEFAULT_CPU_HZ[chip], True
                report.latch = 1, 0, 0, 3, 6
                report.sites = dict.fromkeys(usj_hold.ZERO_FULL_SITES | usj_hold.ZERO_NO_READER_SITES, (1, 80, 0, 0))
                report.sites["zero_start_hold"] = (0, 0, 1, 80)
                residual = usj_hold.residual_us("1.1")
                self.assertFalse(report.report(chip, residual, zero_hold=True))
                self.assertIn("NESTED MASK zero_drop_line UNMEASURED", output.getvalue())
                report.sites["zero_drop_line"] = (1, 80, 1, 70)
                self.assertTrue(report.report(chip, residual, zero_hold=True))
                report.sites["zero_detach_pads"] = (1, 2_000_000, 0, 0)
                self.assertFalse(report.report(chip, residual, zero_hold=True))
                self.assertRegex(output.getvalue(), r"MASK zero_detach_pads 2000008 cycles .* FAIL")

    def test_zero_reports_all_observed_sites_and_fails_on_unknown_zero_sites(self):
        report = usj_hold.MaskReport()
        report.edge = 8, 80_000_000, True
        report.sites = dict.fromkeys(usj_hold.ZERO_FULL_SITES | usj_hold.ZERO_NO_READER_SITES, (1, 80, 0, 0))
        report.sites.update(dict.fromkeys(usj_hold.ZERO_NESTED_SITES, (1, 80, 1, 70)))
        report.latch = 1, 0, 0, 3, 6
        report.sites["extra_clock"] = (1, 80, 0, 0)
        with contextlib.redirect_stdout(io.StringIO()) as output:
            self.assertTrue(report.report("esp32_c6", None, zero_hold=True))
            report.sites["zero_new_site"] = (0, 0, 1, 70)
            self.assertFalse(report.report("esp32_c6", None, zero_hold=True))
        self.assertIn("OBSERVED MASK extra_clock 88 cycles", output.getvalue())
        self.assertIn("NESTED MASK zero_new_site 70 cycles", output.getvalue())
        self.assertIn("MASK zero_new_site FAIL unknown zero-hold site", output.getvalue())

    def test_zero_latch_requires_success_and_poll_margin(self):
        report = usj_hold.MaskReport()
        report.edge = 8, 80_000_000, True
        sites = usj_hold.ZERO_FULL_SITES | usj_hold.ZERO_NO_READER_SITES | usj_hold.ZERO_NESTED_SITES
        report.sites = dict.fromkeys(sites, (1, 80, 1, 70))
        for metrics, passed in (
            (None, False),
            (b"LATCH attempts=0 retries=0 exhausted=0 max_valid_polls=0 limit=6", False),
            (b"LATCH attempts=5 retries=5 exhausted=5 max_valid_polls=0 limit=6", False),
            (b"LATCH attempts=5 retries=1 exhausted=1 max_valid_polls=2 limit=6", False),
            (b"LATCH attempts=5 retries=0 exhausted=0 max_valid_polls=6 limit=6", False),
            (b"LATCH attempts=5 retries=1 exhausted=0 max_valid_polls=5 limit=6", True),
            (b"LATCH attempts=5 retries=0 exhausted=0 max_valid_polls=3 limit=3", False),
            (b"LATCH attempts=5 retries=0 exhausted=0 max_valid_polls=6 limit=7", True),
        ):
            with self.subTest(metrics=metrics), contextlib.redirect_stdout(io.StringIO()) as output:
                report.latch = None
                if metrics is not None:
                    report.add(metrics)
                self.assertEqual(passed, report.report("esp32_c6", None, zero_hold=True))
                expected = "LATCH FAIL missing measurement" if metrics is None else (
                    metrics.decode() + (" PASS" if passed else " FAIL")
                )
                self.assertIn(expected, output.getvalue())

    def test_zero_reports_a_systematic_latch_miss_before_acknowledgement(self):
        port = Mock(in_waiting=1)
        port.read.return_value = b"[0.123456] info: LATCH FAIL attempts=5 retries=5 exhausted=5 max_valid_polls=0 limit=6\r\n"
        args = SimpleNamespace(port="COM12", mode="zero", case="full", residual_us=None)
        with (
            patch.object(usj_hold, "open_port", return_value=port),
            contextlib.redirect_stdout(io.StringIO()) as output,
        ):
            with self.assertRaisesRegex(RuntimeError, "Every masked latch attempt retried"):
                run(args)
        self.assertIn("LATCH FAIL attempts=5 retries=5 exhausted=5 max_valid_polls=0 limit=6", output.getvalue())
        port.write.assert_called_once_with(b"F")
        port.close.assert_called_once()

    def test_zero_hold_requires_both_phases_and_their_site_samples(self):
        payload = b"x" * 128
        for chip, missing_line, missing_site in (
            ("esp32_c3", False, None),
            ("esp32_c6", False, None),
            ("esp32_c6", True, None),
            ("esp32_c6", False, "zero_guarded_packet"),
            ("esp32_c6", False, "zero_guarded_timeout"),
            ("esp32_c6", False, "zero_disconnect_sample"),
            ("esp32_c3", False, "zero_reenumerate_detach"),
        ):
            with self.subTest(chip=chip, missing_line=missing_line, missing_site=missing_site):
                reading = Mock(in_waiting=1)
                reopened = Mock(in_waiting=1)
                log_lines = b"".join(
                    b"[0.123456] info: USJ FULL %d %s END\r\n" % (number, payload)
                    for number in range(1, 9)
                )
                raw_lines = b"".join(
                    b"USJ RAW %d %s END\r\n" % (number, payload)
                    for number in range(1, 8 if missing_line else 9)
                )
                sites = usj_hold.ZERO_FULL_SITES | usj_hold.ZERO_NO_READER_SITES
                if chip == "esp32_c3":
                    sites |= usj_hold.ZERO_C3_SITES
                site_lines = b"".join(
                    f"SITE {name} count={int(name in sites)} max_cycles=80 max_us=1.000 "
                    f"nested={int(name in usj_hold.ZERO_NESTED_SITES)} nested_max_cycles=70\r\n".encode()
                    for name in sorted((sites | usj_hold.ZERO_NESTED_SITES) - {missing_site})
                )
                reading.read.side_effect = [
                    b"ARMED F mode=zero\r\n" + log_lines,
                    raw_lines + b"FULL DONE\r\n",
                    b"ARMED N mode=zero\r\n",
                ]
                reopened.read.side_effect = [
                    b"ARMED G mode=zero\r\n",
                    site_lines + b"EDGE cycles=8 us=0.100 cpu_hz=80000000 adjacency=PASS\r\n"
                    + b"LATCH attempts=1 retries=0 exhausted=0 max_valid_polls=3 limit=6\r\n"
                    + f"COMPLETE flush=ok chip={chip} max_cycles=0\r\n".encode(),
                ]
                events = Mock()
                events.attach_mock(reading, "reading")
                events.attach_mock(reopened, "reopened")
                events.open.side_effect = [reading, reopened]
                args = SimpleNamespace(port="COM12", mode="zero", case="full", residual_us=None)
                with (
                    patch.object(usj_hold, "open_port", events.open),
                    patch.object(usj_hold.time, "sleep"),
                    contextlib.redirect_stdout(io.StringIO()) as output,
                ):
                    if missing_line:
                        with self.assertRaisesRegex(RuntimeError, "full-packet"):
                            run(args)
                    else:
                        self.assertEqual(missing_site is None, run(args))
                self.assertLess(events.mock_calls.index(call.reading.close()), events.mock_calls.index(call.open("COM12"), 1))
                self.assertEqual([entry.args for entry in reading.write.call_args_list], [(b"F",), (b"N",)])
                self.assertEqual([entry.args for entry in reopened.write.call_args_list], [(b"G",), (b"M",)])
                reopened.close.assert_called_once()
                self.assertNotIn("zero_compact UNMEASURED", output.getvalue())
                self.assertNotIn("zero_count_drop UNMEASURED", output.getvalue())


class LateOpenTest(unittest.TestCase):
    def test_missing_autonomous_line_fails_before_requesting_completion(self):
        arming = Mock(in_waiting=1)
        # Even a line on the original connection cannot satisfy the reopened case.
        arming.read.return_value = b"ARMED L mode=service\r\n" + seq(4)
        reopened = Mock(in_waiting=1)
        reopened.read.side_effect = [seq(1) + seq(2) + seq(3), seq(4)]
        args = SimpleNamespace(port="COM12", case="late", mode="service")
        with (
            patch.object(usj_hold, "open_port", side_effect=[arming, reopened]),
            patch.object(usj_hold, "time", Mock(**{"monotonic.side_effect": [0, 0, 0, 0, 10, 10, 14]})),
            contextlib.redirect_stdout(io.StringIO()),
            self.assertRaisesRegex(RuntimeError, r"autonomous late-open delivery.*\[4\]"),
        ):
            run(args)
        reopened.write.assert_not_called()
        reopened.read.assert_called_once()
        reopened.close.assert_called_once()

    def test_autonomous_delivery_is_still_followed_by_completion(self):
        arming = Mock(in_waiting=1)
        arming.read.return_value = b"ARMED L mode=service\r\n"
        reopened = Mock(in_waiting=1)
        measured = Mock(in_waiting=1)
        reply = (
            b"EDGE cycles=8 us=0.1 cpu_hz=80000000 adjacency=PASS\r\n"
            b"COMPLETE flush=ok chip=esp32_c6 max_cycles=12 confirmed_losses=" + b"00" * 20 + b"\r\n"
        )
        reopened.read.side_effect = [b"".join(seq(number) for number in range(1, 5)), reply]
        measured.read.return_value = reply
        args = SimpleNamespace(port="COM12", case="late", mode="service")
        with (
            patch.object(usj_hold, "open_port", side_effect=[arming, reopened, measured]),
            patch.object(usj_hold, "time", Mock(**{
                "monotonic.side_effect": [0, 0, 0, 0, 10, 10, 14, 14, 14, 15, 15, 18, 18],
            })),
            contextlib.redirect_stdout(io.StringIO()) as output,
        ):
            self.assertTrue(run(args))
        self.assertIn("SELF-TEST MASK selftest_sample UNMEASURED", output.getvalue())
        self.assertEqual([entry.args for entry in reopened.write.call_args_list], [(b"M",), (b"H",)])
        measured.write.assert_called_once_with(b"M")


class PadAndOverflowTest(unittest.TestCase):
    def run_case(self, mode, case, chip, lost, reported_only=()):
        bitmap = bytearray(20)
        for number in lost.union(reported_only):
            bitmap[(number - 1) // 8] |= 1 << ((number - 1) % 8)
        command = b"O" if case == "overflow" else b"D"
        metrics = b""
        if mode in ("service", "timing"):
            metrics = f"EDGE cycles=8 us=0.1 cpu_hz={usj_hold.DEFAULT_CPU_HZ[chip]} adjacency=PASS\r\n".encode()
        if mode == "timing":
            metrics += b"".join(
                f"SITE {name} count=1 max_cycles=80 max_us=1.000 nested=0 nested_max_cycles=0\r\n".encode()
                for name in sorted(usj_hold.MASK_SITES)
            )
        evidence = f" confirmed_losses={bitmap.hex()}" if mode != "timing" else ""
        port = Mock(in_waiting=1)
        port.read.side_effect = [
            b"ARMED " + command + b" mode=" + mode.encode("ascii") + b"\r\n",
            b"".join(seq(number) for number in range(1, 161) if number not in lost)
            + (REPORT if lost or reported_only else b""),
            metrics + f"COMPLETE flush=ok chip={chip} action_resets=1 max_cycles=12{evidence}\r\n".encode(),
        ]
        args = SimpleNamespace(port="COM12", case=case, mode=mode,
                               residual_us=usj_hold.residual_us("1.1") if mode == "timing" else None)
        with (
            patch.object(usj_hold, "open_port", return_value=port),
            patch.object(usj_hold, "time", Mock(**{
                "monotonic.side_effect": [0, 0, 0, 0, 10, 10, 25, 25, 25],
            })),
            contextlib.redirect_stdout(io.StringIO()),
        ):
            passed = run(args)
        self.assertEqual([entry.args for entry in port.write.call_args_list], [(command,), (b"M",)])
        return passed

    def test_pad_accepts_zero_loss_across_chips_and_modes(self):
        for chip in ("esp32_c3", "esp32_c6", "esp32_h2"):
            for mode in ("service", "call"):
                with self.subTest(chip=chip, mode=mode):
                    self.assertTrue(self.run_case(mode, "pad", chip, set()))

    def test_timing_pad_and_overflow_skip_numbered_loss_evidence(self):
        for case in ("pad", "overflow"):
            with self.subTest(case=case):
                self.assertTrue(self.run_case("timing", case, "esp32_c6", {30}))

    def test_pad_accepts_a_delivered_line_also_in_the_confirmed_loss_bitmap(self):
        self.assertTrue(self.run_case("service", "pad", "esp32_c6", set(), reported_only={31}))

    def test_only_c3_may_lose_the_first_detached_line_in_pad_capture(self):
        self.assertTrue(self.run_case("service", "pad", "esp32_c3", {17}))
        for chip, lost in (("esp32_c3", {17, 31}), ("esp32_c6", {17}), ("esp32_h2", {17})):
            with self.subTest(chip=chip, lost=lost), self.assertRaisesRegex(RuntimeError, "Unexpected pad capture losses"):
                self.run_case("service", "pad", chip, lost)

    def test_overflow_requires_confirmed_loss_in_the_detached_burst(self):
        for mode in ("service", "call"):
            with self.subTest(mode=mode):
                self.assertTrue(self.run_case(mode, "overflow", "esp32_c3", {17, 30, 31}))
                with self.assertRaisesRegex(RuntimeError, "small queue did not produce"):
                    self.run_case(mode, "overflow", "esp32_c3", {17})


class ResetEvidenceTest(unittest.TestCase):
    def test_a_reset_before_the_action_cannot_pass(self):
        for line in (b"COMPLETE flush=ok resets=1", b"COMPLETE flush=ok resets=2 action_resets=0 runs=17"):
            with self.subTest(line=line), self.assertRaises(RuntimeError):
                require_action_reset(line)

    def test_a_reset_after_the_action_passes(self):
        require_action_reset(b"COMPLETE flush=ok action_resets=1 runs=17")


if __name__ == "__main__":
    unittest.main()
