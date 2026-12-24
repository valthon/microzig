"""Host-only completeness checks; no serial port or board needed."""
import pio_hwtest as hw
import tempfile
import time
import unittest
from pathlib import Path
from types import SimpleNamespace
from unittest.mock import MagicMock, patch

from pio_hwtest import (CYW43_BOARD, CYW43_TEST, EXPECTED, LOW_POWER_BOARDS,
                        LOW_POWER_CHIP_CASES, LOW_POWER_COMMON_CASES, SELFTEST_SRC,
                        SHA_BOARD, SHA_SELFTEST_SRC, cmd_run, cmd_send, read_lines,
                        reconnect_port, table_names, verdict)


def transcript(board):
    """A complete run; its first TEST line (lines[1]) is the CYW43 test."""
    chip, package, count, skips = EXPECTED[board]
    cyw43 = "PASS" if board == CYW43_BOARD else "SKIP"
    other_skips = skips - (cyw43 == "SKIP")
    return [f"BOARD {board} chip={chip} package={package} sys_hz=150000000",
            f"TEST {CYW43_TEST} {cyw43} detail"] + [
        f"TEST case_{i} {'SKIP' if i < other_skips else 'PASS'} detail"
        for i in range(count - 1)
    ] + [f"SUMMARY pass={count - skips} fail=0 skip={skips} board={board}"]


def flip(line):
    return line.replace("PASS", "SKIP") if " PASS " in line else line.replace("SKIP", "PASS")


def consistent_summary(lines, board):
    outcomes = [line.split()[2] for line in lines if line.startswith("TEST ")]
    lines[-1] = (f"SUMMARY pass={outcomes.count('PASS')} fail={outcomes.count('FAIL')} "
                 f"skip={outcomes.count('SKIP')} board={board}")


class VerdictTests(unittest.TestCase):
    def test_all_boards_complete(self):
        for board in EXPECTED:
            with self.subTest(board=board):
                self.assertEqual(verdict(transcript(board)), (0, []))

    def test_cyw43_skips_cannot_be_swapped_with_other_tests(self):
        # Keep the total SKIPs and SUMMARY correct: the wireless case itself
        # must pass only on Pico 2 W, even when no source table is available.
        for board in EXPECTED:
            with self.subTest(board=board):
                lines = transcript(board)
                cyw43 = lines[1].split()[2]
                other = next(i for i, l in enumerate(lines) if l.startswith("TEST ") and l.split()[2] != cyw43)
                lines[1], lines[other] = flip(lines[1]), flip(lines[other])
                consistent_summary(lines, board)
                rc, problems = verdict(lines)
                self.assertEqual(rc, 1)
                self.assertEqual(len(problems), 1)
                self.assertIn("CYW43 outcome", problems[0])

    def test_cyw43_line_cannot_be_missing(self):
        # Without the source table, 39 unique names with the right counts
        # must still include the CYW43 test.
        for board in EXPECTED:
            with self.subTest(board=board):
                lines = transcript(board)
                lines[1] = lines[1].replace(CYW43_TEST, "case_extra")
                rc, problems = verdict(lines)
                self.assertEqual(rc, 1)
                self.assertEqual(problems, [f"0 {CYW43_TEST} lines, want 1"])

    def test_incomplete_and_duplicate_runs(self):
        for board in EXPECTED:
            lines = transcript(board)
            with self.subTest(board=board):
                self.assertEqual(verdict(lines[:-1])[0], 2)
                self.assertEqual(verdict(lines[:1] + lines[2:])[0], 1)
                lines[2] = lines[1]
                self.assertEqual(verdict(lines)[0], 1)

    def test_incorrect_package_or_skips(self):
        for board in EXPECTED:
            with self.subTest(board=board):
                lines = transcript(board)
                lines[0] = lines[0].replace("package=", "missing=")
                self.assertEqual(verdict(lines)[0], 1)
                lines = transcript(board)
                lines[1] = lines[1].replace("PASS", "SKIP") if "PASS" in lines[1] else lines[1].replace("SKIP", "PASS")
                self.assertEqual(verdict(lines)[0], 1)

    def test_fail_unknown_outcome_board_and_summary(self):
        board = next(iter(EXPECTED))
        for bad in ("TEST case_0 FAIL broken", "TEST case_0 UNKNOWN broken"):
            lines = transcript(board)
            lines[1] = bad
            self.assertEqual(verdict(lines)[0], 1)
        lines = transcript(board)
        lines[0] = "BOARD unknown chip=RP2350 package=RP2350B"
        self.assertEqual(verdict(lines)[0], 1)
        lines = transcript(board)
        lines[-1] = lines[-1].replace(f"board={board}", "board=other")
        self.assertEqual(verdict(lines)[0], 1)

    def test_board_count_with_consistent_summary(self):
        for board in EXPECTED:
            with self.subTest(board=board):
                lines = transcript(board)
                del lines[-2]  # Remove one PASS, preserving the expected SKIPs.
                consistent_summary(lines, board)
                rc, problems = verdict(lines)
                self.assertEqual(rc, 1)
                self.assertEqual(len(problems), 1)
                self.assertIn("TEST lines, want", problems[0])

    def test_board_skips_with_consistent_summary(self):
        for board in EXPECTED:
            with self.subTest(board=board):
                lines = transcript(board)
                lines[-2] = lines[-2].replace("PASS", "SKIP")
                consistent_summary(lines, board)
                rc, problems = verdict(lines)
                self.assertEqual(rc, 1)
                self.assertEqual(len(problems), 1)
                self.assertIn("SKIP, want", problems[0])

    def test_fail_with_consistent_summary(self):
        for board in EXPECTED:
            with self.subTest(board=board):
                lines = transcript(board)
                lines[-2] = lines[-2].replace("PASS", "FAIL")
                consistent_summary(lines, board)
                rc, problems = verdict(lines)
                self.assertEqual(rc, 1)
                self.assertEqual(len(problems), 1)
                self.assertTrue(problems[0].startswith("FAIL:"))

    def test_summary_counts_with_valid_test_lines(self):
        for board in EXPECTED:
            for field in ("pass", "fail", "skip"):
                with self.subTest(board=board, field=field):
                    lines = transcript(board)
                    # Only this SUMMARY field is wrong; all TEST lines are valid.
                    fields = lines[-1].split()
                    i = next(i for i, word in enumerate(fields) if word.startswith(field + "="))
                    fields[i] = f"{field}={int(fields[i].split('=')[1]) + 1}"
                    lines[-1] = " ".join(fields)
                    rc, problems = verdict(lines)
                    self.assertEqual(rc, 1)
                    self.assertEqual(len(problems), 1)
                    self.assertTrue(problems[0].startswith(f"SUMMARY {field}="))

    def test_names_must_match_the_table(self):
        board = next(iter(EXPECTED))
        lines = transcript(board)
        table = [l.split()[1] for l in lines if l.startswith("TEST ")]
        self.assertEqual(verdict(lines, table), (0, []))
        lines[-2] = lines[-2].replace(table[-1], "not_in_table")
        self.assertEqual(verdict(lines, table)[0], 1)

    def test_table_names_reads_the_firmware_table(self):
        names = table_names()
        self.assertIsNotNone(names)
        self.assertEqual(len(names), len(set(names)))
        self.assertEqual(len(names), EXPECTED[next(iter(EXPECTED))][2])

    def test_sha256_requires_the_selected_architecture_and_all_cases(self):
        cases = table_names(SHA_SELFTEST_SRC)
        self.assertTrue(cases)
        for arch in ("arm", "riscv"):
            with self.subTest(arch=arch):
                board = f"BOARD {SHA_BOARD} chip=RP2350 package=RP2350A arch={arch} suite=sha256"
                lines = [board] + [f"TEST {case} PASS ok" for case in cases]
                lines.append(f"SUMMARY pass={len(cases)} fail=0 skip=0 board={SHA_BOARD}")
                self.assertEqual(verdict(lines, cases, arch), (0, []))
                self.assertEqual(verdict(lines[:-2] + lines[-1:], cases, arch)[0], 1)
                self.assertEqual(verdict(lines, None, arch)[0], 1)
                wrong_arch = "arm" if arch == "riscv" else "riscv"
                self.assertEqual(verdict(lines, cases, wrong_arch)[0], 1)
                lines[1] = lines[1].replace(" PASS ", " SKIP ")
                consistent_summary(lines, SHA_BOARD)
                self.assertEqual(verdict(lines, cases, arch)[0], 1)


class TableNamesTests(unittest.TestCase):
    def test_missing_file(self):
        with tempfile.TemporaryDirectory() as directory:
            self.assertIsNone(table_names(Path(directory) / "missing.zig"))

    def test_absent_or_unterminated_table(self):
        with tempfile.TemporaryDirectory() as directory:
            path = Path(directory) / "selftest.zig"
            for source in ("const unrelated = 0;", "const tests = [_]Test{\n"):
                with self.subTest(source=source):
                    path.write_text(source)
                    self.assertIsNone(table_names(path))

    def test_commented_out_names(self):
        with tempfile.TemporaryDirectory() as directory:
            path = Path(directory) / "selftest.zig"
            path.write_text('''const tests = [_]Test{
    // .{ .name = "disabled", .run = disabled },
    .{ .name = "active", .run = active }, // .name = "comment"
};
''')
            self.assertEqual(table_names(path), ["active"])


class SavedLogTests(unittest.TestCase):
    def test_name_check_provenance(self):
        board = next(iter(EXPECTED))
        lines = transcript(board)
        names = [line.split()[1] for line in lines if line.startswith("TEST ")]
        for table in (names, None):
            with self.subTest(checked=table is not None), tempfile.TemporaryDirectory() as directory:
                log = Path(directory) / "run.log"
                args = SimpleNamespace(log=log, timeout=60, suite="pio", port="test-port", sha256=None)
                with patch("pio_hwtest.open_port", return_value=MagicMock(port="test-port")), \
                        patch("pio_hwtest.enumerated_ports", return_value=[]), \
                        patch("pio_hwtest.read_lines", side_effect=[lines[:1], lines[1:]]), \
                        patch("pio_hwtest.table_names", return_value=table), \
                        patch("builtins.print"):
                    self.assertEqual(cmd_run(args), 0)
                saved = log.read_text()
                expected = ("# test names checked against " if table is not None else
                            "# test names not checked: no table available at ")
                self.assertIn(expected + str(Path(SELFTEST_SRC).resolve()), saved)
                self.assertIn(lines[-1], saved)


class ReconnectTests(unittest.TestCase):
    def test_waits_for_original_serial_even_if_another_board_is_present(self):
        original = "PIOSELFTEST-0123456789ABCDEF"
        other = SimpleNamespace(device="COM1", serial_number="PIOSELFTEST-00000000DEADBEEF")
        returned = SimpleNamespace(device="COM3", serial_number=original)
        opened = MagicMock(port="COM3")
        serial = SimpleNamespace(Serial=MagicMock(return_value=opened))
        with patch.dict("sys.modules", serial=serial), \
                patch("pio_hwtest.enumerated_ports", side_effect=[[other], [other, returned], [other, returned]]), \
                patch("pio_hwtest.time.sleep"):
            self.assertIs(reconnect_port(original, time.monotonic() + 1), opened)
            self.assertEqual(serial.Serial.call_args.args[0], "COM3")
            serial.Serial.assert_called_once()

    def test_reopen_resends_only_a_confirmed_zero_byte_write(self):
        for command in (b"i", b"r", b"ab"):
            for written in (0, 1, OSError("unknown delivery")):
                with self.subTest(command=command, written=written):
                    initial = MagicMock(port="COM1", in_waiting=0)
                    if isinstance(written, OSError):
                        initial.write.side_effect = written
                    else:
                        initial.write.return_value = written
                    initial.read.side_effect = OSError("CDC disconnected")
                    replacement = MagicMock(port="COM3", in_waiting=0)
                    replacement.write.side_effect = len
                    replacement.read.return_value = b"DONE\n"
                    self.assertEqual(read_lines(initial, "DONE", 1, False,
                                                reopen=lambda *_: replacement, command=command)[-1], "DONE")
                    if written == 0:
                        replacement.write.assert_called_once_with(command)
                    else:
                        replacement.write.assert_not_called()

    def test_single_run_command_across_cdc_reenumeration(self):
        board, (chip, package) = next(iter(LOW_POWER_BOARDS.items()))
        names = LOW_POWER_COMMON_CASES + LOW_POWER_CHIP_CASES[chip]
        serial_number = "PIOSELFTEST-0123456789ABCDEF"
        selected = SimpleNamespace(device="COM1", serial_number=serial_number)
        initial = MagicMock(port="COM1", in_waiting=0)
        initial.write.side_effect = len
        initial.read.side_effect = [f"BOARD {board} chip={chip} package={package}\n".encode(),
                                    OSError("CDC reenumerated after run command")]
        replacement = MagicMock(port="COM3", in_waiting=0)
        replacement.write.side_effect = len
        replacement.read.return_value = "\n".join([
            *(f"TEST {name} PASS" for name in names),
            f"SUMMARY board={board}", "",
        ]).encode()
        with tempfile.TemporaryDirectory() as directory, \
                patch("pio_hwtest.open_port", return_value=initial), \
                patch("pio_hwtest.enumerated_ports", return_value=[selected]), \
                patch("pio_hwtest.reconnect_port", return_value=replacement), patch("builtins.print"):
            args = SimpleNamespace(port="COM1", timeout=0.05, suite="low_power", log=Path(directory) / "run.log")
            self.assertEqual(cmd_run(args), 0)
        self.assertEqual([call.args for call in initial.write.call_args_list], [(b"i",), (b"r",)])
        replacement.write.assert_not_called()

    def test_selected_serial_survives_disconnect_during_first_open(self):
        board, (chip, package) = next(iter(LOW_POWER_BOARDS.items()))
        serial_number = "PIOSELFTEST-0123456789ABCDEF"
        original = SimpleNamespace(device="COM1", serial_number=serial_number)
        replacement = MagicMock(port="COM3", in_waiting=0)
        names = LOW_POWER_COMMON_CASES + LOW_POWER_CHIP_CASES[chip]
        replacement.write.side_effect = len
        stale_summary = f"SUMMARY pass=0 fail=1 skip=0 board={board}"
        identity = f"{stale_summary}\nBOARD {board} chip={chip} package={package}\n".encode()
        payload = "\n".join([*(f"TEST {name} PASS" for name in names),
                             f"SUMMARY pass={len(names)} fail=0 skip=0 board={board}", ""]).encode()
        for open_fails in (False, True):
            with self.subTest(open_fails=open_fails), tempfile.TemporaryDirectory() as directory:
                log = Path(directory) / "run.log"
                stale = MagicMock(port="COM1")
                replacement.read.side_effect = [identity, payload]
                with patch("pio_hwtest.enumerated_ports", side_effect=[[original], []]), \
                        patch("pio_hwtest.open_port", return_value=stale,
                              side_effect=OSError("removed before open") if open_fails else None), \
                        patch("pio_hwtest.reconnect_port", return_value=replacement) as reconnect, \
                        patch("builtins.print"):
                    self.assertEqual(cmd_run(SimpleNamespace(port=None, suite="low_power", timeout=1, log=log)), 0)
                saved = log.read_text()
                self.assertIn("# port reopened: COM3", saved)
                self.assertIn(f"# before BOARD: {stale_summary}", saved)
                self.assertEqual(reconnect.call_args.args[0], serial_number)
                stale.write.assert_not_called()

    def test_identification_purge_reopens_before_sending(self):
        initial = MagicMock(port="COM1", in_waiting=0)
        initial.reset_input_buffer.side_effect = OSError("disconnected during purge")
        replacement = MagicMock(port="COM3", in_waiting=0)
        replacement.write.return_value = 1
        replacement.read.return_value = b"BOARD example\n"
        keep_port = MagicMock()
        lines = read_lines(initial, "BOARD ", 1, False, reopen=lambda *_: replacement,
                           command=b"i", purge=True, keep_port=keep_port)
        self.assertEqual(lines[-1], "BOARD example")
        initial.write.assert_not_called()
        replacement.reset_input_buffer.assert_called_once_with()
        replacement.write.assert_called_once_with(b"i")
        keep_port.assert_called_once_with(replacement)

    def test_send_run_keeps_the_standalone_pio_command(self):
        port = MagicMock()
        args = SimpleNamespace(cmd="r", listen=1, port="COM1")
        with patch("pio_hwtest.open_port", return_value=port), patch("pio_hwtest.read_lines") as read:
            cmd_send(args)
        port.write.assert_called_once_with(b"r")
        read.assert_called_once_with(port, None, 1, True)

    def test_only_explicit_core1_unavailability_is_a_valid_low_power_skip(self):
        board, (chip, package) = next(iter(LOW_POWER_BOARDS.items()))
        names = LOW_POWER_COMMON_CASES + LOW_POWER_CHIP_CASES[chip]
        lines = [f"BOARD {board} chip={chip} package={package}"]
        lines += [f"TEST {name} PASS" if name != "sleep_core1" else
                  "TEST sleep_core1 SKIP requested core 1 state unavailable" for name in names]
        lines.append(f"SUMMARY pass={len(names)-1} fail=0 skip=1 board={board}")
        self.assertEqual(verdict(lines, suite="low_power"), (0, []))
        lines[1] = "TEST sleep_system_timer SKIP requested core 1 state unavailable"
        self.assertEqual(verdict(lines, suite="low_power")[0], 1)

    def test_core1_skip_is_rejected_for_every_other_low_power_case(self):
        for board, (chip, package) in LOW_POWER_BOARDS.items():
            names = LOW_POWER_COMMON_CASES + LOW_POWER_CHIP_CASES[chip]
            for skipped in names:
                if skipped == "sleep_core1":
                    continue
                with self.subTest(board=board, skipped=skipped):
                    lines = [f"BOARD {board} chip={chip} package={package}"]
                    lines += [f"TEST {name} PASS" if name != skipped else
                              f"TEST {name} SKIP requested core 1 state unavailable" for name in names]
                    lines.append(f"SUMMARY pass={len(names)-1} fail=0 skip=1 board={board}")
                    rc, problems = verdict(lines, suite="low_power")
                    self.assertEqual(rc, 1)
                    self.assertTrue(any(p.startswith(f"unexpected SKIP: TEST {skipped} ") for p in problems))

    def test_run_does_not_resend_after_successful_write(self):
        initial = MagicMock(port="COM1", in_waiting=0)
        initial.write.return_value = 1
        initial.read.side_effect = OSError("CDC disappeared after write")
        replacement = MagicMock(port="COM3", in_waiting=0)
        replacement.read.return_value = b"SUMMARY pass=1 fail=0 skip=0 board=example\n"
        lines = read_lines(initial, "SUMMARY ", 1, False, reopen=lambda *_: replacement, command=b"r")
        self.assertTrue(lines[-1].startswith("SUMMARY "))
        replacement.write.assert_not_called()

    def test_shared_legacy_serial_cannot_reconnect(self):
        serial = SimpleNamespace(Serial=MagicMock())
        with patch.dict("sys.modules", serial=serial):
            self.assertIsNone(reconnect_port("PIOSELFTEST", time.monotonic() + 1))
        serial.Serial.assert_not_called()

    def test_keeps_complete_lines_and_discards_fragment_across_reopen(self):
        initial = MagicMock(port="COM1", in_waiting=0)
        initial.read.side_effect = [b"TEST first PASS\r\nTEST interrup", OSError("unplugged")]
        replacement = MagicMock(port="COM2", in_waiting=0)
        replacement.read.return_value = b"TEST second PASS\nSUMMARY pass=2 fail=0 skip=0 board=example\n"
        reopen = MagicMock(return_value=replacement)

        self.assertEqual(read_lines(initial, "SUMMARY ", 1, False, reopen=reopen), [
            "TEST first PASS", "# port closed: unplugged", "# port reopened: COM2",
            "TEST second PASS", "SUMMARY pass=2 fail=0 skip=0 board=example",
        ])
        self.assertEqual(reopen.call_args.args[0], "COM1")
        initial.close.assert_called_once_with()
        replacement.close.assert_called_once_with()

    def test_empty_read_from_disappeared_interface_reopens(self):
        initial = MagicMock(port="COM1", in_waiting=0)
        initial.read.return_value = b""
        replacement = MagicMock(port="COM3", in_waiting=0)
        replacement.read.return_value = b"SUMMARY pass=1 fail=0 skip=0 board=example\n"
        present = MagicMock(return_value=False)
        reopen = MagicMock(return_value=replacement)

        lines = read_lines(initial, "SUMMARY ", 1, False, reopen=reopen, present=present)
        present.assert_called_once_with("COM1")
        self.assertIn("# port reopened: COM3", lines)
        self.assertTrue(lines[-1].startswith("SUMMARY "))

    def test_timeout_leaves_run_incomplete(self):
        initial = MagicMock(port="COM1", in_waiting=0)
        initial.read.side_effect = OSError("unplugged")
        lines = read_lines(initial, "SUMMARY ", 1, False, reopen=lambda *_: None)
        self.assertEqual(lines, ["# port closed: unplugged"])
        self.assertEqual(verdict(lines, suite="low_power")[0], 2)

    def test_low_power_verdict_checks_chip_specific_cases(self):
        for board, (chip, package) in LOW_POWER_BOARDS.items():
            with self.subTest(board=board):
                names = LOW_POWER_COMMON_CASES + LOW_POWER_CHIP_CASES[chip]
                lines = [f"BOARD {board} chip={chip} package={package}"]
                lines.extend(f"TEST {name} PASS" for name in names)
                lines.append(f"SUMMARY pass={len(names)} fail=0 skip=0 board={board}")
                self.assertEqual(verdict(lines, suite="low_power"), (0, []))
                lines[-2] = "TEST unexpected PASS"
                self.assertEqual(verdict(lines, suite="low_power")[0], 1)


class XoscVerdictTests(unittest.TestCase):
    handshake = (
        "C6 XOSC CHECK_READY id=42",
        "C6 XOSC PREFLIGHT id=42 status=ok",
        "C6 XOSC ARMED id=42",
        "INFO XOSC READY id=42",
    )
    pico = "INFO XOSC id=42 dormant_writes=1 gpio=10000 timer_us=800 restore_us=900 guard_budget_us=307972"
    c6 = "C6 XOSC id=42 strobe_us=10 drive_us=500010 wake_us=501010 status=ok"

    def test_join_checks_handshake_order(self):
        from pio_hwtest import xosc_verdict

        check, preflight, armed, ready = self.handshake
        for reports in ((self.pico, self.c6), (self.c6, self.pico)):
            self.assertTrue(xosc_verdict([*self.handshake, *reports], "42"))
        for lines in (
            [check, armed, preflight, ready, self.pico, self.c6],
            [check, preflight, armed, self.c6, ready, self.pico],
            [check, preflight, ready, self.pico, self.c6],
            [check, preflight, armed, ready, armed, self.pico, self.c6],
        ):
            with self.subTest(lines=lines):
                self.assertFalse(xosc_verdict(lines, "42"))

    def test_join_checks_terminal_reports(self):
        from pio_hwtest import xosc_verdict

        pico, c6 = self.pico, self.c6
        for reports in (
            [pico], [pico, c6, c6], [pico, c6.replace("id=42", "id=43")],
            [pico, c6.replace("wake_us=501010", "wake_us=12")],
            [pico.replace("dormant_writes=1", "dormant_writes=0"), c6],
            [pico.replace("gpio=10000", "gpio=10001"), c6],
            [pico.replace("restore_us=900", "restore_us=0"), c6],
            [pico.replace("restore_us=900", "restore_us=307972"), c6],
            [pico.replace("restore_us=900", "restore_us=307973"), c6],
            [pico.replace("timer_us=800", "timer_us=250500"), c6],
            [pico.replace("timer_us=800", "timer_us=250501"), c6],
            [pico, c6.replace("drive_us=500010", "drive_us=500009")],
        ):
            with self.subTest(reports=reports):
                self.assertFalse(xosc_verdict([*self.handshake, *reports], "42"))




class NonSecureVerdictTests(unittest.TestCase):
    def transcript(self):
        return (["BOARD Raspberry Pi Pico 2 W chip=RP2350 package=RP2350A arch=arm suite=non_secure"]
                + [f"TEST {name} PASS observed" for name in hw.NON_SECURE_CASES]
                + [f"SUMMARY pass={len(hw.NON_SECURE_CASES)} fail=0 skip=0 board=Raspberry Pi Pico 2 W"])

    def test_complete(self):
        self.assertEqual(hw.verdict(self.transcript(), suite="non_secure"), (0, []))

    def test_incomplete_or_wrong_image(self):
        for index in range(len(self.transcript())):
            lines = self.transcript()
            del lines[index]
            self.assertNotEqual(hw.verdict(lines, suite="non_secure")[0], 0)

    def test_failure_skip_duplicate_and_wrong_arch(self):
        for before, after in (("PASS", "FAIL"), ("PASS", "SKIP"),
                              ("no_fpu", "no_dcp"), ("arch=arm", "arch=riscv"),
                              ("suite=non_secure", "suite=sha256")):
            lines = [line.replace(before, after) for line in self.transcript()]
            self.assertNotEqual(hw.verdict(lines, suite="non_secure")[0], 0)


if __name__ == "__main__":
    unittest.main()
