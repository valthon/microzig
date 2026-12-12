"""Windows USB Serial/JTAG hold bench (Python 3 and pyserial).

Flash selftest_usj_hold_service or selftest_usj_hold_call for late, pad and reset.
Flash selftest_usj_hold_overflow_service or selftest_usj_hold_overflow_call for
the small-ring overflow case. Both pad and overflow detach data in firmware.
Flash selftest_usj_hold_zero for the full-packet and no-reader phases.
For a service-mode residual verdict, flash selftest_usj_hold_timing_service
(or selftest_usj_hold_overflow_timing_service) and select mode timing. Those
images omit the loss ledger. Use mode service for numbered loss evidence.
The pad case expects zero loss except for the first detached line on C3.
The overflow case requires a confirmed loss from within the detached burst.
For reset, pass the USB Serial/JTAG PnP instance ID and run from an elevated
terminal. Reset, pad and overflow require a reset after the firmware's action
mark and by the end of the numbered burst. For late-open service replay, all
numbered lines must arrive before the runner requests completion. Call-driven
late-open sends an extra log trigger.

The firmware flushes before replying with COMPLETE. Score only the lines
through that boundary. Each missing line needs a matching identity in the
confirmed-loss bitmap. An aggregate loss report alone cannot account for it.
The parser retains fragments across reads on one connection and discards them
on close.

max_cycles covers handler entry, demultiplexing and service return.
SITE reports instrumented mask intervals and caller-owned nested entries.
The runner adds EDGE to each unmasked maximum and reports it at the HAL CPU
clock. Supply --residual-us from the stock radio entry measurement to score the
mask intervals. The co-run's differential verdict is checked separately.
Zero mode requires a successful masked latch attempt, zero exhausted attempts,
and a maximum successful poll count below the limit reported by the firmware.

    py usj_hold.py COM12 service late
    py usj_hold.py COM12 timing late --residual-us 10
    py usj_hold.py COM12 call pad
    py usj_hold.py COM12 zero full
    py usj_hold.py COM12 service overflow
    py usj_hold.py COM12 service reset --instance-id DEVICE_INSTANCE_ID
"""

import argparse
from decimal import Decimal, InvalidOperation
import re
import subprocess
import time

import serial


SEQ = re.compile(rb"^\[\d+\.\d+\] info \(usj_bench\): USJ SEQ (\d+) END$")
FULL = re.compile(rb"^(?:\[\d+\.\d+\] info: USJ FULL|USJ RAW) (\d+) x{128} END$")
LOSS = re.compile(rb"^\[usb logger: lost at most (\d+) lines since last confirmed report\]$")
SITE = re.compile(rb"^SITE (\w+) count=(\d+) max_cycles=(\d+) max_us=[0-9.]+ nested=(\d+) nested_max_cycles=(\d+)$")
EDGE = re.compile(rb"^EDGE cycles=(\d+) us=[0-9.]+ cpu_hz=(\d+) adjacency=(PASS|FAIL)$")
LATCH = re.compile(rb"^LATCH attempts=(\d+) retries=(\d+) exhausted=(\d+) max_valid_polls=(\d+) limit=(\d+)$")
LATCH_FAILURE = re.compile(rb"^\[\d+\.\d+\] info: (LATCH FAIL attempts=\d+ retries=\d+ exhausted=\d+ max_valid_polls=\d+ limit=\d+)$")
MASK_SITES = frozenset("""
    producer_claim producer_space producer_publish waiter raw_request raw_status raw_cancel
    raw_release raw_check body_sample body_retire body_progress body_grant body_publish
    attachment pend clock_synthetic clock_finish
""".split())
ZERO_FULL_SITES = frozenset("""
    zero_fold_reset zero_attachment zero_boot_recover zero_raw_packet zero_guarded_packet
    zero_guarded_poll zero_release zero_claim zero_log_claim zero_stalled zero_log_finish
    clock_synthetic clock_finish
""".split())
ZERO_NO_READER_SITES = frozenset("""
    zero_guarded_timeout zero_raw_recover zero_drop_line zero_confirm_report
    zero_raw_flush zero_disconnect_sample zero_detach_pads zero_attach_pads zero_restore_interrupts
""".split())
ZERO_NESTED_SITES = frozenset({
    "zero_start_hold", "zero_drop_line",
})
ZERO_C3_SITES = frozenset({"zero_reenumerate_detach", "zero_reenumerate_attach"})
LEDGER_SITES = {
    "body_sample": "selftest_sample",
    "body_retire": "selftest_retire",
    "producer_claim": "selftest_claim",
    "producer_publish": "selftest_publish",
}
DETACH_SITES = frozenset({"detach_request", "detach_mark"})
DEFAULT_CPU_HZ = {"esp32_c3": 80_000_000, "esp32_c6": 80_000_000, "esp32_h2": 96_000_000}
FIRST_DETACHED = 17
FIRST_REATTACHED = 37


def open_port(name):
    port = serial.Serial(baudrate=115200, timeout=0.05, write_timeout=0.25)
    port.port = name
    port.dtr = False
    port.rts = False
    port.open()
    return port


class MaskReport:
    def __init__(self):
        self.sites = {}
        self.edge = None
        self.latch = None

    def add(self, line):
        if match := SITE.fullmatch(line):
            name = match[1].decode("ascii")
            if name in self.sites:
                raise RuntimeError(f"Duplicate masked-interval site {name}")
            self.sites[name] = tuple(map(int, match.groups()[1:]))
            print(line.decode("ascii"))
        elif match := EDGE.fullmatch(line):
            if self.edge is not None:
                raise RuntimeError("Duplicate masked-interval edge measurement")
            self.edge = int(match[1]), int(match[2]), match[3] == b"PASS"
            print(line.decode("ascii"))
        elif match := LATCH.fullmatch(line):
            if self.latch is not None:
                raise RuntimeError("Duplicate masked latch measurement")
            self.latch = tuple(map(int, match.groups()))

    def report(self, chip, residual, zero_hold=False, ledger=False):
        if self.edge is None:
            raise RuntimeError("Firmware did not report the masked-interval edge measurement")
        edge, hz, adjacency = self.edge
        if hz != DEFAULT_CPU_HZ[chip]:
            raise RuntimeError(f"{chip} measurements used {hz} Hz instead of the HAL default")
        c3 = chip == "esp32_c3"
        if zero_hold:
            applicable = ZERO_FULL_SITES | ZERO_NO_READER_SITES | (ZERO_C3_SITES if c3 else frozenset())
        else:
            applicable = MASK_SITES | (DETACH_SITES if c3 else frozenset())
        if ledger:
            applicable -= LEDGER_SITES.keys()
        # C3 has no portable radio image.
        if c3:
            residual = None

        def report_site(name, category, count, longest, budget=None, nested=False):
            if not count:
                print(f"{category} {name} UNMEASURED")
                return False
            # A nested entry doesn't have an outer mask or unmask edge.
            total_cycles = longest if nested else longest + edge
            total_us = Decimal(total_cycles) * 1_000_000 / hz
            within = budget is None or total_us <= budget
            verdict = "" if budget is None else " PASS" if within else " FAIL"
            print(f"{category} {name} {total_cycles} cycles {total_us:.3f} us{verdict}")
            return within

        passed = True
        for name in sorted(applicable):
            count, longest, _, _ = self.sites.get(name, (0, 0, 0, 0))
            passed = report_site(name, "MASK", count, longest, residual) and passed
        if ledger:
            for name in sorted(LEDGER_SITES.values()):
                count, longest, _, _ = self.sites.get(name, (0, 0, 0, 0))
                report_site(name, "SELF-TEST MASK", count, longest)
        if zero_hold:
            if self.latch is None:
                print("LATCH FAIL missing measurement")
                passed = False
            else:
                attempts, retries, exhausted, max_polls, limit = self.latch
                latch_passed = retries < attempts and exhausted == 0 and 0 < max_polls < limit
                verdict = "PASS" if latch_passed else "FAIL"
                print(
                    f"LATCH attempts={attempts} retries={retries} exhausted={exhausted} "
                    f"max_valid_polls={max_polls} limit={limit} {verdict}"
                )
                passed = latch_passed and passed
            for name in sorted(ZERO_NESTED_SITES):
                _, _, count, longest = self.sites.get(name, (0, 0, 0, 0))
                passed = report_site(name, "NESTED MASK", count, longest, nested=True) and passed
            for name in sorted(self.sites.keys() - applicable - ZERO_NESTED_SITES):
                count, longest, nested_count, nested_longest = self.sites[name]
                if count or not nested_count:
                    report_site(name, "OBSERVED MASK", count, longest)
                if nested_count:
                    report_site(name, "NESTED MASK", nested_count, nested_longest, nested=True)
                if name.startswith("zero_") and name not in ZERO_C3_SITES:
                    print(f"MASK {name} FAIL unknown zero-hold site")
                    passed = False
        if residual is None and not zero_hold:
            return True
        if not adjacency:
            print("MASK FAIL adjacency")
        return passed and adjacency


def residual_us(value):
    try:
        result = Decimal(value)
    except InvalidOperation as err:
        raise argparse.ArgumentTypeError("residual must be a finite nonnegative number") from err
    if not result.is_finite() or result < 0:
        raise argparse.ArgumentTypeError("residual must be a finite nonnegative number")
    return result


class Capture:
    def __init__(self):
        self.partial = b""
        self.delivered = set()
        self.confirmed_losses = set()
        self.saw_loss_report = False
        self.mask_report = MaskReport()

    def read_lines(self, port):
        data = port.read(port.in_waiting or 1)
        *lines, self.partial = (self.partial + data).split(b"\n")
        return [raw.rstrip(b"\r") for raw in lines]

    def record_lines(self, lines):
        for line in lines:
            seq = SEQ.fullmatch(line)
            loss = LOSS.fullmatch(line)
            if seq:
                self.delivered.add(int(seq[1]))
            elif loss:
                self.saw_loss_report = True
                print(line.decode("ascii"), flush=True)

    def lines(self, port):
        lines = self.read_lines(port)
        self.record_lines(lines)
        return lines

    def record_confirmed_losses(self, line):
        match = re.search(rb"(?:^| )confirmed_losses=([0-9a-f]{40})(?: |$)", line)
        if not match:
            raise RuntimeError("Firmware did not return confirmed numbered loss evidence")
        for index, byte in enumerate(bytes.fromhex(match[1].decode("ascii"))):
            for bit in range(8):
                if byte & (1 << bit):
                    self.confirmed_losses.add(index * 8 + bit + 1)

    def report(self, count):
        complete = True
        for seq in range(1, count + 1):
            if seq in self.delivered:
                verdict = "delivered"
            elif seq in self.confirmed_losses:
                verdict = "covered by a confirmed loss report"
            else:
                complete = False
                # Reports carry an aggregate upper bound. They have neither
                # a sequence interval nor an identity that survives retries.
                verdict = "UNVERIFIED (aggregate loss report)" if self.saw_loss_report else "MISSING"
            print(f"{seq:3} {verdict}")
        return complete


def arm(port, command, mode, capture):
    deadline = time.monotonic() + 5
    expected = b"ARMED " + command + b" mode=" + mode.encode("ascii")
    next_write = 0
    while time.monotonic() < deadline:
        if time.monotonic() >= next_write:
            port.write(command)
            next_write = time.monotonic() + 0.5
        lines = capture.read_lines(port)
        if expected in lines:
            capture.delivered.clear()
            capture.confirmed_losses.clear()
            capture.saw_loss_report = False
            capture.record_lines(lines[lines.index(expected) + 1:])
            return
    raise RuntimeError("Firmware did not acknowledge the selected scenario and mode")


def completion(port, capture):
    capture.mask_report = MaskReport()
    port.write(b"M")
    deadline = time.monotonic() + 3
    while time.monotonic() < deadline:
        lines = capture.read_lines(port)
        for index, line in enumerate(lines):
            if line.startswith(b"COMPLETE "):
                capture.record_lines(lines[:index])
                print(line.decode("ascii"))
                if not line.startswith(b"COMPLETE flush=ok "):
                    raise RuntimeError("Firmware could not flush the numbered capture")
                if re.search(rb"(?:^| )max_cycles=\d+(?: |$)", line) is None:
                    raise RuntimeError("Firmware did not report the handler cycle maximum")
                return line
            capture.mask_report.add(line)
        capture.record_lines(lines)
    raise RuntimeError("Firmware did not complete the capture")


def require_action_reset(line):
    match = re.search(rb"(?:^| )action_resets=(\d+)(?: |$)", line)
    if not match or int(match[1]) == 0:
        raise RuntimeError("Firmware did not observe a USB bus reset between the action and the end of the numbered burst")


def require_pad_capture(line, capture):
    chip = re.search(rb"(?:^| )chip=(esp32_c3|esp32_c6|esp32_h2)(?: |$)", line)
    if not chip:
        raise RuntimeError("Pad capture did not identify the chip")
    # On C3 the first detached line can commit before a reset is latched.
    allowed = {FIRST_DETACHED} if chip[1] == b"esp32_c3" else set()
    missing = capture.confirmed_losses - capture.delivered
    unexpected = sorted(missing - allowed)
    if unexpected:
        raise RuntimeError(f"Unexpected pad capture losses for numbers {unexpected}")


def require_overflow_capture(capture):
    missing = capture.confirmed_losses - capture.delivered
    if not missing.intersection(range(FIRST_DETACHED + 1, FIRST_REATTACHED)):
        raise RuntimeError("The small queue did not produce a confirmed loss during the detached burst")


class FullPacketCapture(Capture):
    def __init__(self):
        super().__init__()
        self.logged = set()
        self.raw = set()
        self.full_done = False

    def read_lines(self, port):
        lines = super().read_lines(port)
        for line in lines:
            if match := LATCH_FAILURE.fullmatch(line):
                print(match[1].decode("ascii"), flush=True)
                raise RuntimeError("Every masked latch attempt retried")
        return lines

    def record_lines(self, lines):
        for line in lines:
            if match := FULL.fullmatch(line):
                captured = self.raw if line.startswith(b"USJ RAW") else self.logged
                captured.add(int(match[1]))
            elif line == b"FULL DONE":
                self.full_done = True
        super().record_lines(lines)


def report_masks(capture, result, residual, zero_hold=False, ledger=False):
    chip = re.search(rb"(?:^| )chip=(esp32_c3|esp32_c6|esp32_h2)(?: |$)", result)
    if not chip:
        raise RuntimeError("Firmware did not identify the chip for the masked intervals")
    return capture.mask_report.report(chip[1].decode("ascii"), residual, zero_hold, ledger)


def reopen_port(name):
    reopen_by = time.monotonic() + 5
    while time.monotonic() < reopen_by:
        try:
            port = open_port(name)
            print(f"Opened {name}", flush=True)
            return port
        except serial.SerialException:
            time.sleep(0.1)
    raise RuntimeError("Could not reopen after the detach measurement")


def run_full_packets(args):
    port = open_port(args.port)
    capture = FullPacketCapture()
    try:
        arm(port, b"F", "zero", capture)
        full_deadline = time.monotonic() + 5
        while not capture.full_done and time.monotonic() < full_deadline:
            capture.lines(port)
        if not capture.full_done:
            raise RuntimeError("Firmware did not finish the full-packet phase")
        arm(port, b"N", "zero", capture)
        port.close()
        port = None
        capture.partial = b""
        time.sleep(2)
        port = reopen_port(args.port)
        arm(port, b"G", "zero", capture)
        result = completion(port, capture)
        expected = set(range(1, 9))
        if capture.logged != expected or capture.raw != expected:
            raise RuntimeError("Missing or malformed full-packet log or raw lines")
        return report_masks(capture, result, args.residual_us, zero_hold=True)
    finally:
        if port is not None:
            port.close()


def run(args):
    if args.case == "full":
        return run_full_packets(args)
    command = {"late": b"L", "pad": b"D", "reset": b"R", "overflow": b"O"}[args.case]
    port = open_port(args.port)
    capture = Capture()
    restarted = False
    service_late = args.case == "late" and args.mode in ("service", "timing")
    try:
        arm(port, command, args.mode, capture)
        if args.case == "late":
            port.close()
            port = None
            capture.partial = b""
            if service_late:
                capture.delivered.clear()
            time.sleep(5.5)
        deadline = time.monotonic() + (4 if args.case == "late" else 15)
        trigger = args.mode == "call" and args.case == "late"
        while time.monotonic() < deadline:
            try:
                if port is None:
                    port = open_port(args.port)
                    print(f"Opened {args.port}", flush=True)
                if trigger:
                    port.write(b"T")
                    trigger = False
                lines = capture.lines(port)
                if b"RESET NOW" in lines and args.case == "reset" and not restarted:
                    port.close()
                    port = None
                    capture.partial = b""
                    subprocess.run(
                        ["pnputil", "/restart-device", args.instance_id],
                        check=True, timeout=12,
                    )
                    restarted = True
            except serial.SerialException:
                if port is not None:
                    port.close()
                port = None
                capture.partial = b""
                time.sleep(0.1)

        expected = (5 if args.mode == "call" else 4) if args.case == "late" else 160
        if service_late:
            missing = sorted(set(range(1, expected + 1)) - capture.delivered)
            if missing:
                raise RuntimeError(f"Missing autonomous late-open delivery for numbers {missing}")
        if port is None:
            port = open_port(args.port)
        result = completion(port, capture)
        passed = True
        if args.mode != "timing":
            capture.record_confirmed_losses(result)
            passed = capture.report(expected)
        if args.case != "late":
            require_action_reset(result)
        if args.mode != "timing":
            if args.case == "pad":
                require_pad_capture(result, capture)
            elif args.case == "overflow":
                require_overflow_capture(capture)
        if service_late:
            port.write(b"H")
            port.close()
            port = None
            capture.partial = b""
            time.sleep(0.75)
            port = reopen_port(args.port)
            time.sleep(3)
            result = completion(port, capture)
        if args.mode in ("service", "timing"):
            mask_passed = report_masks(capture, result, getattr(args, "residual_us", None), ledger=args.mode == "service")
            passed = passed and mask_passed
        return passed and (args.case != "reset" or restarted)
    finally:
        if port is not None:
            port.close()


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("port", help="Windows COM port")
    parser.add_argument("mode", choices=("service", "call", "zero", "timing"))
    parser.add_argument("case", choices=("late", "pad", "reset", "overflow", "full"))
    parser.add_argument("--instance-id", help="USB device PnP instance ID for the reset case")
    parser.add_argument("--residual-us", type=residual_us, help="radio mask residual in microseconds")
    args = parser.parse_args()
    if (args.mode == "zero") != (args.case == "full"):
        parser.error("zero mode requires the full case, and full requires zero mode")
    if args.residual_us is not None and args.mode not in ("timing", "zero"):
        parser.error("--residual-us requires timing or zero mode")
    if args.case == "reset" and not args.instance_id:
        parser.error("the reset case requires --instance-id")
    try:
        return 0 if run(args) else 1
    except (serial.SerialException, subprocess.SubprocessError, RuntimeError) as err:
        parser.exit(1, f"FAIL {err}\n")


if __name__ == "__main__":
    raise SystemExit(main())
