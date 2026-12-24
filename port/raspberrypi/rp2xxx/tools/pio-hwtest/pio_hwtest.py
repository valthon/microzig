#!/usr/bin/env python3
"""Host side of the rp2xxx PIO self-test (examples/raspberrypi/rp2xxx/src/pio_selftest.zig).

Needs pyserial. Runs wherever the board's COM port and BOOTSEL drive are visible
(on WSL: through Windows Python, see run.sh).

    pio_hwtest.py find                         COM ports of RP2xxx boards and BOOTSEL drives
    pio_hwtest.py wait-drive --chip RP2350     wait for a BOOTSEL drive, print its root
    pio_hwtest.py backup --drive E: --out X    save the drive's CURRENT.UF2, print size and sha256
    pio_hwtest.py copy --drive E: --uf2 F      copy a UF2 onto a BOOTSEL drive
    pio_hwtest.py wait-port                    wait for the self-test's COM port, print it
    pio_hwtest.py run --log F                  run every test, save the log; exit 0 only for
                                               every expected test, no FAIL, no unexpected SKIP
    pio_hwtest.py run --suite low_power --log F    run low_power_selftest across USB reconnects
    pio_hwtest.py send --cmd b                 send one command byte (b, q, i, P, H, F)

The self-test enumerates as USB CDC with serial PIOSELFTEST-<board ID>.
Older PIO firmware uses a shared PIOSELFTEST serial, which supports discovery.

Build (in examples/raspberrypi/rp2xxx):
    zig build -Doptimize=ReleaseSafe -Dexample=pio-selftest
gives nine UF2 files under zig-out/firmware/:
    xiao_rp2040_ram_pio-selftest{,-nousb,-exit}.uf2  Seeed XIAO RP2040
    xiao_rp2350_ram_pio-selftest{,-nousb,-exit}.uf2  Seeed XIAO RP2350 (RP2350A)
    pizero_rp2350_ram_pio-selftest{,-nousb,-exit}.uf2  Waveshare RP2350-PiZero (RP2350B)
The BOARD line identifies the board, chip and package. All boards report 38 tests:
RP2040 skips 18, RP2350A skips 6, and RP2350B skips none. The PiZero tests drive
only bare header GPIO 9-12, 16-17, 20-21 and HDMI TMDS GPIO 32-39; leave those
connections unloaded. GPIO 28-31 and 40-47 retain their reset function and OE.
They are RAM images: copying one to a BOOTSEL drive never writes flash, and a
normal reset returns the board to the firmware in flash.

    pio-selftest        the test firmware
    pio-selftest-nousb  never starts USB: shows the 10 s fall-back to BOOTSEL
    pio-selftest-exit   reboots straight into the flash firmware

Sequence: BOOTSEL drive -> copy pio-selftest -> wait-port -> run -> send q
(back to the flash firmware) or send b (back to BOOTSEL). Panics, faults and a
USB that does not come up within 10 s reboot into BOOTSEL; on RP2350 a watchdog
timeout (3 s) does too. On RP2040 a watchdog timeout boots the flash firmware,
because its bootrom has no BOOTSEL watchdog boot type. A test that does not
return within 1 s is reported as FAIL by name, and the board then reboots into
BOOTSEL without a SUMMARY line (exit 2).
"""
import argparse
import hashlib
import os
import re
import shutil
import string
import sys
import time

SELFTEST_SERIAL = "PIOSELFTEST"
SUMMARY = "SUMMARY "


def enumerated_ports():
    from serial.tools import list_ports
    return list_ports.comports()


def unique_selftest_serial(serial_number):
    return re.fullmatch(r"PIOSELFTEST-[0-9A-F]{16}", serial_number or "", re.IGNORECASE) is not None


def selftest_ports(serial_number=None):
    ports = enumerated_ports()
    if serial_number is not None:
        return [p.device for p in ports if (p.serial_number or "").upper() == serial_number.upper()]
    return [p.device for p in ports
            if (p.serial_number or "").upper() == SELFTEST_SERIAL or unique_selftest_serial(p.serial_number)]


def drive_roots():
    if os.name == "nt":
        return [f"{letter}:\\" for letter in string.ascii_uppercase[3:]]
    return [os.path.join("/media", d) for d in os.listdir("/media")] if os.path.isdir("/media") else []


# INFO_UF2.TXT's Board-ID line per chip. The RP2040 bootrom says
# "Model: Raspberry Pi RP2" and "Board-ID: RPI-RP2"; RP2350's says RP2350 in both.
BOARD_IDS = {"RP2040": "RPI-RP2", "RP2350": "RP2350"}


def bootsel_drives(chip=None):
    """BOOTSEL drives as (root, INFO_UF2.TXT text); chip filters on the Board-ID line."""
    found = []
    for root in drive_roots():
        try:
            with open(os.path.join(root, "INFO_UF2.TXT"), errors="replace") as f:
                info = f.read(512)
        except OSError:
            continue
        if chip is None or f"Board-ID: {BOARD_IDS[chip]}" in info.splitlines():
            found.append((root, info))
    return found


def wait_for(what, check, timeout):
    end = time.monotonic() + timeout
    while True:
        got = check()
        if got:
            return got
        if time.monotonic() >= end:
            raise SystemExit(f"timed out after {timeout} s waiting for {what}")
        time.sleep(0.5)


def cmd_find(args):
    from serial.tools import list_ports
    for p in list_ports.comports():
        if p.vid in (0x2E8A, 0x1209):
            print(f"port {p.device} {p.vid:04X}:{p.pid:04X} serial={p.serial_number}")
    for root, info in bootsel_drives():
        model = next((l for l in info.splitlines() if l.startswith("Model")), "")
        print(f"drive {root} {model}")


def cmd_wait_drive(args):
    drives = wait_for(f"a {args.chip} BOOTSEL drive", lambda: bootsel_drives(args.chip), args.timeout)
    if len(drives) > 1:
        raise SystemExit(f"several {args.chip} BOOTSEL drives: {[d for d, _ in drives]}")
    print(drives[0][0])


def sha256(path):
    h = hashlib.sha256()
    with open(path, "rb") as f:
        for chunk in iter(lambda: f.read(1 << 16), b""):
            h.update(chunk)
    return h.hexdigest()


def cmd_backup(args):
    src = os.path.join(args.drive, "CURRENT.UF2")
    if os.path.exists(args.out):
        raise SystemExit(f"{args.out} exists; refusing to overwrite a backup")
    shutil.copyfile(src, args.out)
    print(f"backup {args.out} size={os.path.getsize(args.out)} sha256={sha256(args.out)}")


def cmd_copy(args):
    dest = os.path.join(args.drive, os.path.basename(args.uf2))
    try:
        with open(args.uf2, "rb") as src, open(dest, "wb") as dst:
            shutil.copyfileobj(src, dst)
            dst.flush()
            os.fsync(dst.fileno())
    except OSError as e:
        # The bootloader reboots as the last block lands and the drive can go
        # away under the final flush; the board's state tells whether it worked.
        print(f"copy ended with: {e}")
    print(f"copied {os.path.basename(args.uf2)} sha256={sha256(args.uf2)}")


def cmd_wait_port(args):
    print(select_port(args.timeout))


def select_selftest_device(timeout):
    def candidates():
        return [p for p in enumerated_ports()
                if (p.serial_number or "").upper() == SELFTEST_SERIAL or unique_selftest_serial(p.serial_number)]

    ports = wait_for("the self-test COM port", candidates, timeout)
    if len(ports) != 1:
        raise SystemExit(f"several self-test ports: {[p.device for p in ports]}. Select one with --port.")
    return ports[0]


def select_port(timeout):
    return select_selftest_device(timeout).device


def open_port(device):
    import serial
    return serial.Serial(device, 115200, timeout=0.2, write_timeout=0.2)


def reconnect_port(serial_number, end):
    if not unique_selftest_serial(serial_number):
        return None
    while time.monotonic() < end:
        ports = selftest_ports(serial_number)
        if len(ports) == 1:
            try:
                port = open_port(ports[0])
                if selftest_ports(serial_number) == [port.port]:
                    return port
                port.close()
            except OSError:
                # Enumeration can report the port before it is ready to open.
                pass
        time.sleep(min(0.1, max(0, end - time.monotonic())))
    return None


def read_lines(ser, until, timeout, echo, *, reopen=None, present=None, command=None, keep_port=None, purge=False, read_size=None):
    """Lines until one starts with `until` (or the timeout); returns them all."""
    lines, pending = [], b""
    end = time.monotonic() + timeout
    original = ser
    needs_purge = purge
    try:
        while time.monotonic() < end:
            try:
                if needs_purge:
                    ser.reset_input_buffer()
                    needs_purge = False
                if command is not None:
                    request, command = command, None
                    sent = ser.write(request)
                    if sent == 0:
                        command = request
                    if sent != len(request):
                        raise OSError("command write was incomplete")
                # A short line can be lost on disconnect if it waits in a
                # 256-byte read. Drain all available bytes without waiting.
                chunk = ser.read(read_size or max(1, ser.in_waiting))
                if not chunk and present is not None and not present(ser.port):
                    raise OSError("USB serial interface disappeared")
            except OSError as e:
                line = f"# port closed: {e}"
                lines.append(line)
                if echo:
                    print(line, flush=True)
                if reopen is None:
                    break
                previous = ser.port
                try:
                    ser.close()
                except OSError:
                    pass
                ser = reopen(previous, end)
                if ser is None:
                    break
                # Do not join a partial pre-reset line to post-reset output.
                pending = b""
                needs_purge = purge
                line = f"# port reopened: {ser.port}"
                lines.append(line)
                if echo:
                    print(line, flush=True)
                continue
            pending += chunk
            while b"\n" in pending:
                raw, pending = pending.split(b"\n", 1)
                line = raw.decode(errors="replace").rstrip("\r")
                lines.append(line)
                if echo:
                    print(line, flush=True)
                if until and line.startswith(until):
                    return lines
    finally:
        if ser is not None and ser is not original:
            if keep_port is not None:
                keep_port(ser)
            else:
                try:
                    ser.close()
                except OSError:
                    pass
    return lines


def cmd_send(args):
    ser = open_port(args.port or select_port(10))
    ser.reset_input_buffer()
    try:
        ser.write(args.cmd.encode())
        ser.flush()
    except Exception as e:
        # b, q, P, H and F reboot the board, which can take the port away
        # before the write completes; whether it acted shows in what appears next.
        print(f"# port closed during write: {e}")
        return
    read_lines(ser, None, args.listen, True)
    try:
        ser.close()
    except Exception:
        pass


# Exact board identities and (chip, package, total tests, expected SKIPs).
EXPECTED = {
    "Seeed XIAO RP2040 (ram image)": ("RP2040", "RP2040", 39, 19),
    "Seeed XIAO RP2350 (ram image)": ("RP2350", "RP2350A", 39, 7),
    "Raspberry Pi Pico 2 W (ram image)": ("RP2350", "RP2350A", 39, 6),
    "Waveshare RP2350-PiZero (ram image)": ("RP2350", "RP2350B", 39, 1),
}
# The one board whose CYW43 test must PASS; every other board must SKIP it.
CYW43_BOARD = "Raspberry Pi Pico 2 W (ram image)"
CYW43_TEST = "cyw43_init_mac_led_scan"

LOW_POWER_BOARDS = {
    "Seeed XIAO RP2040 (ram image)": ("RP2040", "RP2040"),
    "Raspberry Pi Pico 2 W": ("RP2350", "RP2350A"),
    "Raspberry Pi Pico 2 W (RISC-V)": ("RP2350", "RP2350A"),
}
LOW_POWER_COMMON_CASES = (
    "sleep_system_timer", "sleep_platform_timer", "sleep_gpio", "sleep_core1", "sleep_core1_parked",
    "deadlines", "dormant_timer", "dormant_gpio", "dormant_asserted", "busy_and_stopped",
)
LOW_POWER_CHIP_CASES = {
    "RP2040": ("rtc_already_matching",),
    "RP2350": ("aon_tick_switch", "p1_alarm", "p1_gpio", "p1_waiting", "p1_core1", "p1_debugger"),
}


# The firmware's test table, when this runner sits in its MicroZig checkout.
SELFTEST_SRC = os.path.join(os.path.dirname(os.path.abspath(__file__)), "..", "..", "..", "..", "..",
                            "examples", "raspberrypi", "rp2xxx", "src", "pio_selftest", "selftest.zig")
SHA_SELFTEST_SRC = os.path.join(os.path.dirname(os.path.dirname(SELFTEST_SRC)),
                               "rp2350_only", "sha256_selftest.zig")
SHA_BOARD = "Raspberry Pi Pico 2 W"
NON_SECURE_CASES = ("core1_fpu", "init_default", "init_granted", "no_dcp", "no_fpu")


def table_names(path=SELFTEST_SRC):
    """Test names in selftest.zig's `tests` table, or None if unavailable."""
    try:
        with open(path, encoding="utf-8") as f:
            src = f.read()
    except OSError:
        return None
    # Zig comments run to the end of the line, including commented-out entries.
    src = re.sub(r"//[^\n]*", "", src)
    _, start, table = src.partition("const tests = [_]Test{")
    table, end, _ = table.partition("\n};")
    if not start or not end:
        return None
    return re.findall(r'\.name = "([A-Za-z0-9_]+)"', table)


def verdict(lines, names=None, sha_arch=None, *, suite="pio"):
    """(exit code, problems) for one run's lines: 0 only for a complete run
    with the expected test count, no FAIL and no SKIP beyond the board's own.
    With names (the firmware's test table), the TEST lines must be exactly those."""
    board = next((l for l in lines if l.startswith("BOARD ")), None)
    chip = next((w[5:] for w in (board or "").split() if w.startswith("chip=")), None)
    package = next((w[8:] for w in (board or "").split() if w.startswith("package=")), None)
    board_name = (board or "")[6:].split(" chip=", 1)[0]
    tests = [l.split(" ", 3) for l in lines if l.startswith("TEST ")]
    outcomes = [t[2] if len(t) > 2 else "?" for t in tests]
    summary = next((l for l in lines if l.startswith(SUMMARY)), None)
    problems = [f"FAIL: {' '.join(t)}" for t in tests if len(t) > 2 and t[2] == "FAIL"]
    problems += [f"unknown outcome: {' '.join(t)}" for t, o in zip(tests, outcomes) if o not in ("PASS", "FAIL", "SKIP")]
    expected = EXPECTED.get(board_name)
    if suite == "low_power":
        expected = None
        if board_name in LOW_POWER_BOARDS:
            low_power_chip, low_power_package = LOW_POWER_BOARDS[board_name]
            names = LOW_POWER_COMMON_CASES + LOW_POWER_CHIP_CASES[low_power_chip]
            expected = (low_power_chip, low_power_package, len(names), 0)
    if suite == "non_secure":
        fields = dict(w.split("=", 1) for w in (board or "").split() if "=" in w)
        names = NON_SECURE_CASES
        expected = ("RP2350", "RP2350A", len(names), 0)
        if (board_name, fields.get("suite"), fields.get("arch")) != (
                SHA_BOARD, "non_secure", "arm"):
            problems.append(f"expected Pico 2 W Non-secure Arm firmware (got {board!r})")
    if sha_arch is not None:
        fields = dict(w.split("=", 1) for w in (board or "").split() if "=" in w)
        if (board_name, chip, package, fields.get("suite"), fields.get("arch")) != (
                SHA_BOARD, "RP2350", "RP2350A", "sha256", sha_arch):
            problems.append(f"expected Pico 2 W SHA256 {sha_arch} firmware (got {board!r})")
        if not names:
            problems.append("SHA256 test table unavailable")
        if outcomes.count("SKIP") != 0:
            problems.append("SHA256 suite must run every test")
    elif expected is None:
        problems.append(f"no BOARD line with a known board (got {board!r})")
    else:
        expected_chip, expected_package, count, skips = expected
        if (chip, package) != (expected_chip, expected_package):
            problems.append(f"board chip/package {chip}/{package}, want {expected_chip}/{expected_package}")
        if len(tests) != count:
            problems.append(f"{len(tests)} TEST lines, want {count} on {board_name}")
        if suite == "low_power":
            for test in tests:
                if len(test) > 2 and test[2] == "SKIP" and (
                    test[1] != "sleep_core1"
                    or len(test) != 4 or test[3] != "requested core 1 state unavailable"
                ):
                    problems.append(f"unexpected SKIP: {' '.join(test)}")
        elif outcomes.count("SKIP") != skips:
            problems.append(f"{outcomes.count('SKIP')} SKIP, want {skips} on {board_name}")
    if sha_arch is None and suite == "pio" and board_name in EXPECTED:
        cyw43_outcome = "PASS" if board_name == CYW43_BOARD else "SKIP"
        cyw43 = [t for t in tests if len(t) > 1 and t[1] == CYW43_TEST]
        if len(cyw43) != 1:
            problems.append(f"{len(cyw43)} {CYW43_TEST} lines, want 1")
        for test in cyw43:
            if len(test) > 2 and test[2] != cyw43_outcome:
                problems.append(f"CYW43 outcome {test[2]}, want {cyw43_outcome} on {board_name}")
    table = names
    names = [t[1] for t in tests if len(t) > 1]
    if len(names) != len(set(names)):
        problems.append("duplicate TEST names")
    if table is not None and sorted(names) != sorted(table):
        missing = sorted(set(table) - set(names))
        unknown = sorted(set(names) - set(table))
        problems.append(f"TEST names differ from the firmware's table: missing {missing}, unknown {unknown}")
    if summary is None:
        problems.append("no SUMMARY line: the run did not finish")
        return 2, problems
    if not summary.endswith(f" board={board_name}"):
        problems.append("SUMMARY board does not match BOARD identity")
    fields = dict(w.split("=", 1) for w in summary.split()[1:4] if "=" in w)
    if suite == "low_power" and summary == f"SUMMARY board={board_name}":
        return (1 if problems else 0), problems
    for key, outcome in (("pass", "PASS"), ("fail", "FAIL"), ("skip", "SKIP")):
        if fields.get(key) != str(outcomes.count(outcome)):
            problems.append(f"SUMMARY {key}={fields.get(key)} but {outcomes.count(outcome)} {outcome} lines")
    return (1 if problems else 0), problems


XOSC_REPLIES = ("C6 XOSC CHECK_READY", "C6 XOSC PREFLIGHT", "C6 XOSC ARMED", "INFO XOSC READY")
XOSC_REPORTS = ("C6 XOSC id=", "INFO XOSC id=")


def xosc_verdict(lines, run_id):
    """Check the handshake and join one terminal record per board."""
    prefixes = [prefix for line in lines for prefix in (*XOSC_REPLIES, *XOSC_REPORTS)
                if line.startswith(prefix)]
    # Independent USB ports may deliver the two terminal records in either order.
    if tuple(prefixes[:4]) != XOSC_REPLIES or sorted(prefixes[4:]) != sorted(XOSC_REPORTS):
        return False

    def fields(prefix):
        record_line = next(line for line in lines if line.startswith(prefix))
        pairs = [word.split("=", 1) for word in record_line[len(prefix) - len("id="):].split()]
        record = dict(pairs)
        if len(record) != len(pairs) or record.get("id") != run_id:
            raise ValueError("wrong witness ID or duplicate field")
        return record

    try:
        c6, pico = map(fields, XOSC_REPORTS)
        strobe, drive, wake = (int(c6[key]) for key in ("strobe_us", "drive_us", "wake_us"))
        timer = int(pico["timer_us"])
        return (c6["status"] == "ok" and int(pico["dormant_writes"]) == 1
                and int(pico["gpio"], 16) == 1 << 16
                and 0 <= strobe and drive - strobe >= 500_000 and 0 < wake - drive <= 20_000
                and 0 <= timer and 2 * timer < wake - strobe
                and 0 < int(pico["restore_us"]) < int(pico["guard_budget_us"]))
    except (KeyError, ValueError):
        return False


def run_xosc_witness(pico, c6_serial, reopen, present, keep_port):
    import secrets
    import serial

    run_id = str(secrets.randbits(63))
    lines = []
    c6 = None
    complete_handshake = False

    def emit(line):
        lines.append(line)
        print(line, flush=True)

    def send(port, command):
        request = f"{command} {run_id}\n".encode()
        if port.write(request) != len(request):
            raise OSError(f"incomplete {command} write")

    def expect(port, prefix, reply, disconnect_check):
        # Leave bytes after the expected reply available for the next read.
        received = read_lines(port, prefix, 1, True, present=disconnect_check, read_size=1)
        lines.extend(received)
        if not received or received[-1] != reply or "C6 XOSC BOOT" in received:
            raise OSError(f"missing or invalid {reply}")

    def c6_present(device):
        return any(p.device == device and (p.serial_number or "").casefold() == c6_serial.casefold() for p in enumerated_ports())

    try:
        devices = [p.device for p in enumerated_ports() if (p.serial_number or "").casefold() == c6_serial.casefold()]
        if len(devices) != 1 or devices[0] == pico.port:
            raise OSError("C6 must have a separate, unique USB serial")
        c6 = serial.Serial(port=None, baudrate=115200, timeout=0.05, write_timeout=0.2,
                           rtscts=False, dsrdtr=False)
        c6.rts = False
        c6.dtr = False
        c6.port = devices[0]
        c6.open()
        c6.reset_input_buffer()
        send(c6, "xosc-check")
        expect(c6, "C6 XOSC CHECK_READY", f"C6 XOSC CHECK_READY id={run_id}", c6_present)
        send(pico, "xosc-strobe-check")
        expect(c6, "C6 XOSC PREFLIGHT", f"C6 XOSC PREFLIGHT id={run_id} status=ok", c6_present)
        send(c6, "xosc-arm")
        expect(c6, "C6 XOSC ARMED", f"C6 XOSC ARMED id={run_id}", c6_present)
        send(pico, "xosc-run")
        expect(pico, "INFO XOSC READY", f"INFO XOSC READY id={run_id}", present)
        send(c6, "xosc-pulse")
        complete_handshake = True

        # Capture both ports through the observation window. Never reopen C6.
        end = time.monotonic() + 10
        terminal_at = None
        pending = [b"", b""]
        seen = [False, False]
        while time.monotonic() < end:
            for i, port in enumerate((c6, pico)):
                if i == 0 and not c6_present(port.port):
                    raise OSError("C6 disconnected")
                try:
                    chunk = port.read(max(1, port.in_waiting))
                    if i == 1 and not chunk and not present(port.port):
                        raise OSError("Pico CDC disconnected")
                except OSError:
                    if i == 0:
                        raise
                    if seen[1]:
                        raise OSError("Pico disconnected after terminal report")
                    pico.close()
                    pico = reopen(pico.port, end)
                    if pico is None:
                        raise OSError("Pico CDC did not reopen; manual power reset may be required")
                    keep_port(pico)
                    pending[1] = b""
                    continue
                pending[i] += chunk
                while b"\n" in pending[i]:
                    raw, pending[i] = pending[i].split(b"\n", 1)
                    line = raw.decode(errors="replace").rstrip("\r")
                    if line.startswith("TEST "):
                        emit(f"# unexpected firmware verdict: {line}")
                        raise OSError("firmware reported a verdict during the host-owned witness")
                    emit(line)
                    if line == "C6 XOSC BOOT":
                        raise OSError("C6 reset during the witness")
                    if line.startswith(XOSC_REPORTS[1 - i]):
                        raise OSError("witness report from the wrong serial port")
                    if line.startswith(XOSC_REPORTS[i]):
                        seen[i] = True
            if all(seen):
                if terminal_at is None:
                    terminal_at = time.monotonic()
                if time.monotonic() - terminal_at >= 0.25:
                    break
        passed = all(seen) and xosc_verdict(lines, run_id)
    except OSError as err:
        emit(f"# XOSC witness: {err}")
        passed = False
    finally:
        if c6 is not None and c6.is_open:
            if not complete_handshake:
                try:
                    send(c6, "xosc-disarm")
                except OSError:
                    pass
            c6.close()
    emit(f"TEST dormant_xosc_guarded {'PASS' if passed else 'FAIL'}")
    return passed, lines


def cmd_run(args):
    sha_arch = getattr(args, "sha256", None)
    if sha_arch and args.suite != "pio":
        raise SystemExit("--sha256 requires --suite pio")
    c6_serial = getattr(args, "c6_serial", None)
    if c6_serial and (args.suite != "low_power" or not getattr(args, "manual_recovery", False)):
        raise SystemExit("--c6-serial requires --suite low_power and --manual-recovery")
    witness_ok, witness_lines = True, []
    timeout = args.timeout if args.timeout is not None else (180 if args.suite == "low_power" else 60)
    if args.port:
        port = args.port
        usb_serial = next((p.serial_number for p in enumerated_ports() if p.device == port), None)
    else:
        selected = select_selftest_device(min(10, timeout))
        port, usb_serial = selected.device, selected.serial_number

    reopen = present = None
    if unique_selftest_serial(usb_serial):
        reopen = lambda _previous, end: reconnect_port(usb_serial, end)
        present = lambda device: device in selftest_ports(usb_serial)
    elif args.suite == "low_power":
        raise SystemExit(f"{port} does not report a unique self-test USB serial. Load current firmware.")

    end = time.monotonic() + timeout
    lines = []
    try:
        ser = open_port(port)
        if present is not None and not present(port):
            ser.close()
            raise OSError("selected USB serial interface disappeared")
    except OSError as err:
        lines.append(f"# port closed: {err}")
        ser = reopen(port, end) if reopen is not None else None
        if ser is not None:
            lines.append(f"# port reopened: {ser.port}")

    def keep_identified_port(active):
        nonlocal ser
        ser = active

    if ser is not None:
        try:
            identification = read_lines(ser, "BOARD ", max(0, end - time.monotonic()), True,
                                        reopen=reopen, present=present, command=b"i",
                                        keep_port=keep_identified_port, purge=True)
            identity = next((line for line in identification if line.startswith("BOARD ")), None)
            # Preserve diagnostics from before identification without scoring them.
            lines.extend(line if line.startswith(("BOARD ", "#")) else f"# before BOARD: {line}"
                         for line in identification)
            if identity is not None:
                lines += read_lines(ser, SUMMARY, max(0, end - time.monotonic()), True,
                                    reopen=reopen, present=present, command=b"r",
                                    keep_port=keep_identified_port)
                if c6_serial and any(line.startswith(SUMMARY) for line in lines):
                    if identity.split(" chip=", 1)[0] not in (
                        "BOARD Raspberry Pi Pico 2 W", "BOARD Raspberry Pi Pico 2 W (RISC-V)"
                    ) or verdict(lines, suite="low_power")[0] != 0:
                        witness_ok = False
                        witness_lines = ["# XOSC witness unrun: requires a complete Pico 2 W suite"]
                    else:
                        witness_ok, witness_lines = run_xosc_witness(
                            ser, c6_serial, reopen, present, keep_identified_port)
        finally:
            try:
                ser.close()
            except OSError:
                pass
    if args.suite == "non_secure":
        table = NON_SECURE_CASES
        name_check = "# test names checked against the Non-secure case list"
    elif args.suite == "low_power":
        table = None
        name_check = "# test names checked against the low-power case list"
    else:
        source = os.path.abspath(SHA_SELFTEST_SRC if sha_arch else SELFTEST_SRC)
        table = table_names(source)
        name_check = (f"# test names checked against {source}" if table is not None else
                      f"# test names not checked: no table available at {source}")
    print(name_check)
    stamp = time.strftime("%Y-%m-%dT%H:%M:%S")
    with open(args.log, "w", newline="\n") as f:
        suite = f"sha256 {sha_arch}" if sha_arch else args.suite
        f.write(f"# {suite} self-test {stamp} port={port}\n")
        f.write(name_check + "\n")
        f.write("\n".join(lines + witness_lines) + "\n")
    rc, problems = verdict(lines, table, sha_arch, suite=args.suite)
    rc = rc or int(not witness_ok)
    tests = [l for l in lines + witness_lines if l.startswith("TEST ")]
    print(f"log {args.log}: {len(tests)} tests, exit {rc}")
    for p in problems:
        print(p)
    return rc


def main():
    ap = argparse.ArgumentParser(description=__doc__, formatter_class=argparse.RawDescriptionHelpFormatter)
    sub = ap.add_subparsers(dest="command", required=True)
    sub.add_parser("find").set_defaults(run=cmd_find)
    p = sub.add_parser("wait-drive")
    p.add_argument("--chip", default="RP2350", choices=sorted(BOARD_IDS), help="matched on INFO_UF2.TXT's Board-ID line")
    p.add_argument("--timeout", type=float, default=30)
    p.set_defaults(run=cmd_wait_drive)
    p = sub.add_parser("backup")
    p.add_argument("--drive", required=True)
    p.add_argument("--out", required=True)
    p.set_defaults(run=cmd_backup)
    p = sub.add_parser("copy")
    p.add_argument("--drive", required=True)
    p.add_argument("--uf2", required=True)
    p.set_defaults(run=cmd_copy)
    p = sub.add_parser("wait-port")
    p.add_argument("--timeout", type=float, default=20)
    p.set_defaults(run=cmd_wait_port)
    for name, fn in (("run", cmd_run), ("send", cmd_send)):
        p = sub.add_parser(name)
        p.add_argument("--port", help="COM port; default: the one with serial PIOSELFTEST")
        p.set_defaults(run=fn)
    sub.choices["run"].add_argument("--log", required=True)
    sub.choices["run"].add_argument("--timeout", type=float, help="seconds (default: pio 60, low_power 180)")
    sub.choices["run"].add_argument("--suite", choices=("pio", "low_power", "non_secure"), default="pio")
    sub.choices["run"].add_argument("--c6-serial", help="opt in to XOSC using this companion USB serial")
    sub.choices["run"].add_argument("--manual-recovery", action="store_true",
                                    help="confirm an operator can power-cycle the Pico")
    sub.choices["run"].add_argument("--sha256", choices=("arm", "riscv"), help="expect the Pico 2 W SHA256 image for this architecture")
    sub.choices["send"].add_argument("--cmd", required=True)
    sub.choices["send"].add_argument("--listen", type=float, default=1.5)
    args = ap.parse_args()
    sys.exit(args.run(args) or 0)


if __name__ == "__main__":
    main()
