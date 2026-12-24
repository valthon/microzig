#!/usr/bin/env python3
"""Control the Pico 2 W RAM ESP peer (Windows python.exe + pyserial).

Usage: python pico_peer.py load --port <MicroPython-port> <RAM-UF2>
then python pico_peer.py mode --port <peer-port> <uart|spi|i2s|rmt|parl|lpuart|i2c> <c3|c6>.
Use the pico2_w_ram_esp_peer UF2. Start the matching ESP self-test after
selecting the mode, then run `python pico_peer.py status --port <peer-port>` after ESP DONE.
Each command opens a new CDC terminal session, and the peer never delivers text from
one session in the next: verdicts produced while the port is closed are dropped. Judge
a run by `status` (its errors count and the clock, parity and width verdicts it repeats)
or `lp_status`, or keep `log` open across the run to watch verdicts as they happen.
Wire C6 GPIO0..7 to Pico GP8..15, GPIO18/19 to GP16/17; C3 GPIO0/1/3/10
to Pico GP0/1/2/3. Connect GNDs, power each board from its own USB.
UART uses L0 peer TX/L1 peer RX; SPI L0 MISO/L1 MOSI/L2 SCLK/L3 CS;
I2S L0 ESP DIN/L1 ESP DOUT/L2 BCK/L3 WS; RMT L1 capture/L0 replay;
PARL L0..7 data, GPIO18 clock, GPIO19 valid. L0..3 means C6 GP8..11
or C3 GP0..3. LP UART uses C6 GPIO4 RX <- GP12 TX, GPIO5 TX -> GP13 RX;
I2C uses C6 GPIO6 SDA <-> GP14, GPIO7 SCL <-> GP15, target 0x42.
Require no PEER FAIL, status errors=0, and ESP DONE fail=0 with pass counts
uart=7, spi_dma=8, i2s=8, rmt=3, parl_io=16, lp_uart=5, lp_i2c=7.
Require clk PASS within 1% for UART/LP UART (baud), SPI/I2S/PARL (1 MHz),
uart parity_rx PASS and rmt tx_widths_64/137 PASS (width error <=2 us).

Loading interrupts MicroPython and enters its raw REPL without displaying its
output. The RAM UF2 leaves flash intact; `reset` returns to that flash image.
Peer discovery requires both VID:PID and the product string. --port selects the
initial MicroPython port for load and the peer CDC port for other commands.
Use run-lp-deep <variant> --esp-port <port> --peer-port <peer-port>
to run a flashed LP deep-sleep wired image and check both devices' reports.
With a MicroPython Pico, use --micropython-port and --uf2 in place of --peer-port.
The debugger and power-on variants use run-lp-deep with just --esp-port.
No board I/O occurs on import. Every device/volume/reply wait has a deadline.
SPI and I2S require >=100 ms between frames: hold SPI CS high/SCLK idle,
or I2S BCK/WS idle, while the peer decodes and rearms. An early frame is FAIL.
"""
import argparse
import base64
import os
from pathlib import Path
import re
import secrets
import subprocess
import sys
import time


PRODUCT = "MicroZig ESP peer"
# Matches hal.usb.Polled's IDs; product string distinguishes other MicroZig CDCs.
VID_PID = (0x2E8A, 0x000F)
MODES = ("idle", "uart", "spi", "i2s", "rmt", "parl", "lpuart", "i2c")
VERDICT = re.compile(r"^PEER \w+ [\w]+: (PASS|FAIL)(?: |$)")
STATUS = re.compile(r"^PEER (?:" + "|".join(MODES) + r") c[36] frames=\d+ bytes=\d+ edges=(?:\d+,){9}\d+ errors=\d+ clk_hz=\d+$")


def open_port(port):
    import serial

    device = serial.Serial()
    device.port = port
    device.baudrate = 115200
    device.timeout = 0.05
    device.write_timeout = 2
    device.dtr = True
    device.rts = False
    device.open()
    return device


def discover(timeout=15):
    import serial
    from serial.tools import list_ports

    deadline = time.monotonic() + timeout
    while time.monotonic() < deadline:
        peers = [p.device for p in list_ports.comports()
                 if (p.vid, p.pid) == VID_PID and is_peer_product(p)]
        if len(peers) > 1:
            raise RuntimeError("multiple ESP peers found; select --port")
        if peers:
            try:
                with open_port(peers[0]):
                    return peers[0]
            except (OSError, serial.SerialException):
                pass  # Windows may list the CDC before usbser can open it.
        time.sleep(0.2)
    raise TimeoutError("ESP peer CDC did not enumerate")


def powershell(script):
    encoded = base64.b64encode(script.encode("utf-16-le")).decode("ascii")
    result = subprocess.run(
        ["powershell.exe", "-NoProfile", "-NonInteractive", "-EncodedCommand", encoded],
        capture_output=True, text=True, timeout=15, check=True)
    return result.stdout.strip()


def ps_literal(text):
    return "'" + str(text).replace("'", "''") + "'"


def is_peer_product(port):
    if port.product == PRODUCT:
        return True
    if os.name != "nt":
        return False
    # pyserial 3.5's list_ports_windows.py fills VID/PID, description and
    # manufacturer, but leaves product unset. Read the USB bus-reported
    # description from the CDC node or its composite-device parent.
    pattern = r" \(" + re.escape(port.device) + r"\)$"
    script = (
        "$ErrorActionPreference='Stop'; "
        "$ports=@(Get-PnpDevice -Class Ports -PresentOnly | "
        "Where-Object { $_.FriendlyName -match " + ps_literal(pattern) + " }); "
        "if($ports.Count -ne 1){exit 0}; $id=$ports[0].InstanceId; "
        "for($i=0; $i -lt 3 -and $id; $i++){ "
        r"if($id -notmatch '^USB\\VID_2E8A&PID_000F'){break}; "
        "(Get-PnpDeviceProperty -InstanceId $id "
        "-KeyName DEVPKEY_Device_BusReportedDeviceDesc "
        "-ErrorAction SilentlyContinue).Data; "
        "$id=(Get-PnpDeviceProperty -InstanceId $id "
        "-KeyName DEVPKEY_Device_Parent -ErrorAction SilentlyContinue).Data }"
    )
    return PRODUCT in powershell(script).splitlines()


def read_until(device, marker, timeout):
    deadline = time.monotonic() + timeout
    received = bytearray()
    while time.monotonic() < deadline:
        received.extend(device.read(512))
        if marker in received:
            return
        if len(received) > 16384:
            del received[:-len(marker)]
    raise TimeoutError("MicroPython raw REPL acknowledgement missing")


def load(uf2, initial_port):
    import serial

    if os.name != "nt":
        raise RuntimeError("load requires Windows python.exe and PowerShell")
    image = Path(uf2).resolve(strict=True)
    if image.suffix.lower() != ".uf2":
        raise ValueError("load expects a UF2 file")
    device = open_port(initial_port)
    try:
        device.write(b"\x03\x03")
        time.sleep(0.3)
        device.reset_input_buffer()
        device.write(b"\x01")
        read_until(device, b"raw REPL; CTRL-B to exit\r\n>", 3)
        device.write(b"import machine\nmachine.bootloader()\n\x04")
        try:
            read_until(device, b"OK", 3)
        except serial.SerialException:
            # The reset into BOOTSEL can remove the CDC port before "OK" is
            # read; the volume wait below is what confirms the bootloader.
            pass
    finally:
        try:
            device.close()
        except (serial.SerialException, OSError):
            pass
    deadline = time.monotonic() + 30
    drive = None
    while time.monotonic() < deadline:
        volumes = powershell("$ErrorActionPreference='Stop'; Get-Volume -FileSystemLabel 'RP2350' -ErrorAction SilentlyContinue | Where-Object DriveLetter | ForEach-Object { $_.DriveLetter }").splitlines()
        volumes = [v.strip() for v in volumes if re.fullmatch(r"[A-Za-z]", v.strip())]
        if len(volumes) > 1:
            raise RuntimeError("multiple RP2350 volumes; refusing ambiguous copy")
        if volumes:
            drive = volumes[0]
            break
        time.sleep(0.3)
    if drive is None:
        raise TimeoutError("RP2350 BOOTSEL volume did not appear")
    powershell("$ErrorActionPreference='Stop'; Copy-Item -LiteralPath " +
               ps_literal(image) + " -Destination " + ps_literal(drive + ":\\" + image.name))
    port = discover(30)
    print("peer port=" + port)
    # Confirm the running firmware, not just successful copying/enumeration.
    return exchange(port, "mode idle c6", "OK mode idle c6", 5)


def lines(device, deadline):
    pending = bytearray()
    while time.monotonic() < deadline:
        data = device.read(512)
        for byte in data:
            if byte == 10:
                yield pending.decode("ascii", "replace").rstrip("\r")
                pending.clear()
            else:
                pending.append(byte)
                if len(pending) > 4096:
                    raise RuntimeError("overlong peer console line")


PIN_TRIALS = {
    "uart_irq": ("lpuart", ("lp_wake", "lp_closed_match", "lp_match")),
    "uart_pmu": ("lpuart", ("lp_wake", "lp_closed_match", "lp_match")),
    "independent_wake": ("idle", ("lp_ext1", "lp_boundary")),
}
PROMPT_TRIALS = ("lp_irq_uart", "lp_irq_gpio")
NEW_TRIAL_MODES = {"gpio": "idle", "pulse": "idle", "i2c": "i2c",
                   "lp_irq_uart": "lpuart", "lp_irq_gpio": "idle"}
LP_DEEP_VARIANTS = (*PIN_TRIALS, *NEW_TRIAL_MODES)
DEBUG_VARIANTS = {"debug_attached": 2, "debug_irq_attached": 1, "debug_pmu_attached": 1}
POWER_VARIANTS = ("ocode_snapshot_timeout", "power_cycle")
TRIAL_ID = re.compile(r"[0-9a-f]{32}")
PEER_RECORD = re.compile(r"LP_PEER id=([0-9a-f]{32}) (PEER .+) END")
TRIAL_REPORT = r"PEER lp_trial start_us=(\d+)"
TRIAL_WINDOW_US = 30_000_000
# receive_trial and await_stimulus in selftest_lp_deep.zig each allow 30 s.
TRIAL_ID_TIMEOUT = 35
IRQ_STIMULUS_TIMEOUT = 30
# Readiness, UART retry, two software-pending checks and two acknowledgements
# each allow 1 s. Leave time for USB reconnect and verdict replay.
IRQ_RESULT_TIMEOUT = 2 * IRQ_STIMULUS_TIMEOUT + 11
# Allow the peer stimulus window and the firmware's final wake/drain or
# watchdog recovery, including time for the console to reopen.
TRIAL_RESULT_TIMEOUT = 50
POWER_TIMEOUT = 125
POWER_READY = "LP_POWER ready END"
POWER_REPLY = re.compile(
    r"LP_POWER id=([0-9a-f]{32}) variant=(\w+) reset=0x([0-9a-f]+) ticks=(\d+) (pass=1 fail=0|pass=0 fail=1) END")
# Conservative floor for the default 136 kHz RC_SLOW clock (C6 TRM v1.2
# §8.2). Include slack for power-up and host clock granularity.
POWER_TICKS_PER_SECOND = 50_000
POWER_AGE_MARGIN = 0.1
PAIRED_DONE = re.compile(
    r"LP_TRIAL id=([0-9a-f]{32}|-) SELFTEST lp_deep_(\w+) DONE (.+) END")
STANDALONE_DONE = re.compile(r"SELFTEST lp_deep_(\w+) DONE (pass=\d+ fail=0|pass=0 fail=1)")
# Bench stimulus limits, inside the firmware's recovery and LP wait budgets.
UART_FIRST_ENTRY_WINDOW_US = 400_000
UART_FRESH_ENTRY_WINDOW_US = 50_000


def required_report(reports, pattern):
    matches = {m.groups() for line in reports if (m := re.fullmatch(pattern, line))}
    if len(matches) != 1:
        raise ValueError("missing or conflicting peer evidence for " + pattern)
    return matches.pop()


def passing_payload(variant, passes):
    success = rf"pass={passes} fail=0"
    if variant == "independent_wake":
        success += r" outcome=(rejected|woke) cause=0x(?:2|800|802) gpio_captures=1"
    return success


def expected_passes(variant):
    return 3 if variant in PIN_TRIALS else 2 if variant == "i2c" else 1


def paired_done(line):
    if match := PAIRED_DONE.fullmatch(line):
        trial_id, variant, payload = match.groups()
        success = passing_payload(variant, r"\d+")
        if (trial_id != "-" and re.fullmatch(success, payload)
                or re.fullmatch(r"pass=0 fail=1 error=\w+", payload)):
            return trial_id, variant, payload
    return None


def validate_lp_deep(variant, trial_id, esp_log, reports, status):
    reports = [m[2] for line in reports if (m := PEER_RECORD.fullmatch(line)) and m[1] == trial_id]
    start, = required_report(reports, TRIAL_REPORT)
    match = PEER_RECORD.fullmatch(status)
    status = match[2] if match and match[1] == trial_id else ""
    for line in reports:
        if (verdict := VERDICT.match(line)) and verdict[1] == "FAIL":
            raise ValueError("Pico status reports failure: " + line)
    if not STATUS.fullmatch(status) or " errors=0 " not in status:
        raise ValueError("missing passing Pico status for the requested trial: " + status)

    # A replay starts on a new line. Ignore partial records and other IDs.
    records = set()
    for line in esp_log.split("\n")[:-1]:
        if (match := paired_done(line.rstrip("\r"))) and match[:2] == (trial_id, variant):
            records.add(match[2])
    if len(records) != 1 or not re.fullmatch(
            passing_payload(variant, expected_passes(variant)), next(iter(records))):
        raise ValueError("missing or conflicting passing ESP verdict for " + variant
                         + ": " + (", ".join(sorted(records)) or "no complete verdict"))

    if variant in NEW_TRIAL_MODES:
        if not status.startswith(f"PEER {NEW_TRIAL_MODES[variant]} c6 "):
            raise ValueError("wrong Pico mode for " + variant)
        validate_stimuli(variant, int(start), reports)
        return

    if variant == "independent_wake":
        if not status.startswith("PEER idle c6 "):
            raise ValueError("boundary test requires peer mode idle c6")
        required_report(reports, r"PEER lp_ext1 gpio=0x08")
        required_report(reports, r"PEER lp_boundary gpio=0x0c")
        return

    start = int(start)
    if not status.startswith("PEER lpuart c6 "):
        raise ValueError("UART test requires peer mode lpuart c6")

    def event(name):
        at, = required_report(reports, rf"PEER lpuart {name} at_us=(\d+)")
        return int(at)

    def tx(trial, frame):
        sent, baud, start, end = required_report(
            reports, rf"PEER lpuart {trial} tx=(\S+) baud=(\d+) start_us=(\d+) end_us=(\d+)")
        start, end = int(start), int(end)
        if sent != frame or baud != "9600" or not 3000 <= end - start <= 5000:
            raise ValueError("invalid UART frame or TX duration for " + trial)
        return start, end

    nonmatch = tx("nonmatch", "LP?")
    first_match = tx("first_match", "LP!")
    closed_match = tx("closed_match", "LP!")
    fresh_match = tx("fresh_match", "LP!")
    entry1, gate, rearmed, entry2 = map(event, ("entry1", "gate_closed", "rearmed", "entry2"))
    if not (start <= entry1 <= nonmatch[0] < nonmatch[1] + 250_000 <= first_match[0]
            < first_match[1] <= gate <= closed_match[0] < closed_match[1] <= rearmed
            <= entry2 <= fresh_match[0] < fresh_match[1] <= start + TRIAL_WINDOW_US
            and first_match[1] <= entry1 + UART_FIRST_ENTRY_WINDOW_US
            and fresh_match[1] <= entry2 + UART_FRESH_ENTRY_WINDOW_US
            and fresh_match[1] <= first_match[1] + 5_000_000):
        raise ValueError("invalid timing of HP entry, UART TX and detector rearm")


def validate_stimuli(variant, start, reports):
    if variant == "i2c":
        low, high = required_report(reports, r"PEER lp_i2c addr=0x42 low=0x40 reads=(\d+) high=0x80 reads=(\d+)")
        if int(low) != 3 or int(high) < 1:
            raise ValueError("Pico did not serve both I2C sample values")
        return
    count = {"gpio": 1, "pulse": 3, "lp_irq_gpio": 2, "lp_irq_uart": 2}[variant]
    previous = start
    for ordinal in range(1, count + 1):
        if variant == "lp_irq_uart":
            begin, end = required_report(
                reports, rf"PEER lp_irq_uart ordinal={ordinal} tx=LP! baud=9600 start_us=(\d+) end_us=(\d+)")
            begin, end = int(begin), int(end)
            if not previous <= begin or not 3000 <= end - begin <= 5000:
                raise ValueError(f"invalid Pico UART timing for ordinal {ordinal}")
        else:
            rise, = required_report(reports, rf"PEER lp_gpio ordinal={ordinal} rise_us=(\d+)")
            end = int(rise)
            gap = 100_000 if variant == "pulse" and ordinal > 1 else int(ordinal > 1)
            if end < previous + gap:
                raise ValueError(f"invalid Pico GPIO spacing for ordinal {ordinal}")
        previous = end
    # The LP IRQ waits start on HP, after readiness and acknowledgement.
    # Pico timestamps establish stimulus order. HP enforces each wait limit.
    if variant not in PROMPT_TRIALS and previous > start + TRIAL_WINDOW_US:
        raise ValueError("Pico stimulus arrived after the trial window")


def exchange(port, command, expected, timeout=3, lp_deep=None, *, resync=False, snapshot_only=False):
    deadline = time.monotonic() + timeout
    if lp_deep or snapshot_only:
        request = secrets.token_hex(16)
        command += " " + request
        snapshot = f"LP_SNAPSHOT id={request} "
    with open_port(port) as device:
        # A new session: only this command's replies arrive, never text queued
        # in an earlier one. Invalidate any command interrupted partway through a write.
        if resync:
            device.write_timeout = max(0, deadline - time.monotonic())
        message = (("\0\n" if resync else "") + command + "\n").encode("ascii")
        if device.write(message) != len(message):
            raise OSError("short Pico console write")
        failed = False
        reports = None
        statuses = set()
        for line in lines(device, deadline):
            if line.startswith(("OK ", "PEER ", "LP_PEER ", "LP_SNAPSHOT ", "ERR ")):
                print(line, flush=True)
            if lp_deep or snapshot_only:
                if line == snapshot + "BEGIN END":
                    reports = set()
                    statuses.clear()
                elif line == snapshot + "ERR trial_not_started END":
                    raise ValueError("Pico trial is no longer active")
                elif line == snapshot + "OK END" and reports is not None:
                    if snapshot_only:
                        return 0
                    if len(statuses) != 1:
                        raise ValueError("missing or conflicting Pico trial status")
                    validate_lp_deep(*lp_deep, reports, statuses.pop())
                    return 0
                elif (lp_deep and reports is not None and (record := PEER_RECORD.fullmatch(line))
                      and record[1] == lp_deep[1]):
                    if STATUS.fullmatch(record[2]):
                        statuses.add(line)
                    else:
                        reports.add(line)
                continue
            if line.startswith("ERR "):
                if resync:
                    continue
                raise ValueError(f"Pico rejected {command}: {line}")
            verdict = VERDICT.match(line)
            failed |= not resync and verdict is not None and verdict.group(1) == "FAIL"
            is_reply = ((expected is None and STATUS.fullmatch(line)) or line == expected
                        or (isinstance(expected, re.Pattern) and expected.fullmatch(line)))
            if is_reply:
                if expected is None:
                    failed |= " errors=0 " not in line
                return int(failed)
    raise TimeoutError("expected Pico reply missing for " + command)


def peer_command(port, command, *, resync=False, timeout=3):
    expected = "OK " + command + (" END" if resync else "")
    if exchange(port, command, expected, timeout, resync=resync):
        raise ValueError("Pico reported failure during " + command)


def idle_peer(port):
    deadline = time.monotonic() + 8
    # Correlate the ACK even if an earlier mode command left output queued.
    command = "mode idle c6 " + secrets.token_hex(16)
    while True:
        remaining = deadline - time.monotonic()
        try:
            peer_command(port, command, resync=True, timeout=min(1, max(0, remaining)))
            return
        except OSError:
            remaining = deadline - time.monotonic()
            if remaining <= 0:
                raise
            time.sleep(min(0.1, remaining))


class EspConsole:
    """Follow one USB Serial/JTAG device and discard fragments on reconnect."""

    def __init__(self, port, list_ports):
        self.port = port
        self.list_ports = list_ports
        self.device = None
        self.pending = b""
        self.last_data = 0
        self.identity = None
        for info in list_ports():
            if info.device == port and info.serial_number:
                self.identity = (info.vid, info.pid, info.serial_number)
                break

    def close(self):
        if self.device is not None:
            try:
                self.device.close()
            except OSError:
                pass
            self.device = None
        self.pending = b""

    def write_id(self, trial_id):
        # Reset the firmware's input parser if a previous write was cut short.
        message = b"\n" + trial_id.encode("ascii") + b"\n"
        try:
            if self.device.write(message) != len(message):
                raise OSError("short ESP console write")
        except OSError:
            self.close()
            return False
        return True

    def ports(self):
        if self.identity is None:
            return [info.device for info in self.list_ports() if info.device == self.port]
        matches = [info.device for info in self.list_ports()
                   if (info.vid, info.pid, info.serial_number) == self.identity]
        if len(matches) > 1:
            raise ValueError("ambiguous ESP USB serial number")
        return matches

    def events(self, deadline, service=lambda: None):
        while time.monotonic() < deadline:
            service()
            if b"\n" in self.pending:
                line, self.pending = self.pending.split(b"\n", 1)
                yield line.rstrip(b"\r").decode("ascii", "replace")
                continue
            if self.device is None:
                try:
                    port = self.port
                    if self.identity is not None:
                        matches = self.ports()
                        if not matches:
                            time.sleep(0.1)
                            continue
                        port = matches[0]
                    self.device = open_port(port)
                    self.last_data = time.monotonic()
                except OSError:
                    time.sleep(0.1)
                    continue
            try:
                data = self.device.read(min(512, self.device.in_waiting or 1))
            except OSError:
                self.close()
                continue
            if not data:
                if time.monotonic() - self.last_data > 2:
                    self.close()
                continue
            self.last_data = time.monotonic()
            self.pending += data
            if len(self.pending) > 8192 and b"\n" not in self.pending:
                raise ValueError("overlong ESP console line")


def wired_trial(variant, trial_id, console, peer, boot, snapshot):
    mode, arm = PIN_TRIALS[variant] if variant in PIN_TRIALS else (
        NEW_TRIAL_MODES[variant], ("lp_arm " + variant,))
    peer(f"mode {mode} c6")
    peer("lp_trial " + trial_id)
    for command in arm:
        peer(command)
    boot()

    def verdict(line):
        record = paired_done(line)
        if record is None or record[0] not in ("-", trial_id):
            return False
        if record[0] == "-" and record[1] != variant:
            return False
        if record[1] != variant:
            raise ValueError("wrong ESP firmware: " + line)
        if not re.fullmatch(passing_payload(variant, expected_passes(variant)), record[2]):
            raise ValueError("ESP self-test failed: " + line)
        return True

    id_prompt = "LP_TRIAL send 32 lowercase hex digits END"
    for line in console.events(time.monotonic() + TRIAL_ID_TIMEOUT):
        print(line, flush=True)
        verdict(line)
        if line == id_prompt:
            peer("lp_start")
            id_written = console.write_id(trial_id)
            break
    else:
        raise TimeoutError(f"missing ESP LP_TRIAL prompt for {variant}")

    next_ordinal = 1
    prompt = re.compile(rf"LP_TRIAL id={trial_id} SELFTEST lp_deep_{variant} STIMULUS (\d+) END")
    result_timeout = IRQ_RESULT_TIMEOUT if variant in PROMPT_TRIALS else TRIAL_RESULT_TIMEOUT
    for line in console.events(time.monotonic() + result_timeout):
        print(line, flush=True)
        if line == id_prompt and not id_written:
            id_written = console.write_id(trial_id)
        elif match := prompt.fullmatch(line):
            ordinal = int(match[1])
            if variant not in PROMPT_TRIALS or not 1 <= ordinal <= 2 or ordinal > next_ordinal:
                raise ValueError("unexpected ESP stimulus prompt: " + line)
            if ordinal == next_ordinal:
                peer(f"lp_fire {ordinal}")
                next_ordinal += 1
        elif verdict(line):
            if variant in PROMPT_TRIALS and next_ordinal != 3:
                raise ValueError("ESP verdict arrived before both stimulus prompts")
            snapshot((variant, trial_id, line + "\n"))
            return
    raise TimeoutError(f"missing ESP paired DONE for {variant}")


def standalone_trial(variant, events):
    for line in events:
        print(line, flush=True)
        if STANDALONE_DONE.fullmatch(line):
            if line != f"SELFTEST lp_deep_{variant} DONE pass={DEBUG_VARIANTS[variant]} fail=0":
                raise ValueError("ESP self-test failed or wrong firmware: " + line)
            return
    raise TimeoutError("missing complete ESP report for " + variant)


def power_trial(variant, console, notify):
    if variant == "power_cycle":
        for line in console.events(time.monotonic() + 35):
            print(line, flush=True)
            if line == "SELFTEST lp_deep_power_cycle POWER_CYCLE END":
                break
            if STANDALONE_DONE.fullmatch(line) and " fail=1" in line:
                raise ValueError("ESP failed before POWER_CYCLE: " + line)
        else:
            raise TimeoutError("missing ESP POWER_CYCLE prompt")

    # Sample after printing the instruction. Only a boot strictly newer
    # than this timestamp can satisfy the witness below.
    setup = "Set GPIO18 high while ESP power is disconnected. " if variant == "power_cycle" else ""
    notify(setup + "Remove ESP power, wait a few seconds, then restore power.")
    prompted = time.monotonic()
    console.close()
    challenge = None
    sent = prompted - 2
    for line in console.events(prompted + POWER_TIMEOUT):
        print(line, flush=True)
        now = time.monotonic()
        if line == POWER_READY and now - sent >= 2:
            challenge = secrets.token_hex(16)
            sent = now
            if not console.write_id(challenge):
                challenge = None
        elif (match := POWER_REPLY.fullmatch(line)) and match[1] == challenge:
            challenge = None
            # The RTC was sampled after receiving the challenge. Compare its
            # upper age bound with the host time *before* sending the probe.
            ticks = int(match[4])
            if ticks == 0 or ticks / POWER_TICKS_PER_SECOND + POWER_AGE_MARGIN >= sent - prompted:
                continue
            # LP_CLKRST.RESET_CAUSE is the low five bits (C6 TRM v1.2, Table 8.1-1).
            if int(match[3], 16) & 0x1F != 1:
                continue
            if match[2] != variant or match[5] != "pass=1 fail=0":
                raise ValueError("ESP self-test failed or wrong firmware: " + line)
            return
    raise TimeoutError("missing fresh power-on ESP report for " + variant)


class OpenOcd:
    def __init__(self, executable):
        self.command = [executable, "-f", "board/esp32c6-builtin.cfg",
                        "-c", "gdb_port disabled; tcl_port disabled; telnet_port disabled",
                        # Target examination can briefly halt HP. Preserve its bench watchdog.
                        "-c", "foreach target [target names] { $target configure -event halted {} }",
                        "-c", "init"]
        self.process = None
        self.retry_at = 0
        self.attempts = 0

    def service(self):
        if self.process is not None and self.process.poll() is None:
            return
        if time.monotonic() < self.retry_at:
            return
        if self.attempts == 5:
            raise RuntimeError("OpenOCD could not stay attached over ESP USB-JTAG")
        self.process = subprocess.Popen(self.command, stdin=subprocess.DEVNULL)
        # The download-mode reset can briefly remove the JTAG interface.
        self.attempts += 1
        self.retry_at = time.monotonic() + 1

    def close(self):
        if self.process is not None and self.process.poll() is None:
            self.process.terminate()
            try:
                self.process.wait(timeout=3)
            except subprocess.TimeoutExpired:
                self.process.kill()
                self.process.wait(timeout=3)


def run_lp_deep(args):
    from serial.tools.list_ports import comports

    console = EspConsole(args.esp_port, comports)

    def boot():
        from ble_smp_user import wdt_reset
        from esptool import FatalError

        try:
            wdt_reset(args.esp_port, connect_mode="no-reset")
        except FatalError as error:
            raise RuntimeError("ESP download-mode watchdog start failed: " + str(error)) from error

    debugger = None
    try:
        if args.variant in LP_DEEP_VARIANTS:
            port = args.peer_port
            if args.uf2:
                if load(args.uf2, args.micropython_port):
                    raise RuntimeError("Pico RAM peer did not start")
                port = discover()
            completed = False
            trial_id = secrets.token_hex(16)
            try:
                wired_trial(args.variant, trial_id, console,
                            lambda command: peer_command(port, command),
                            boot, lambda trial: exchange(port, "lp_status", None, lp_deep=trial))
                completed = True
            except Exception:
                # Print what the Pico did before teardown discards it. The
                # trial has already failed, so the validation is moot.
                try:
                    exchange(port, "lp_status", None, snapshot_only=True)
                except Exception as status_error:
                    print("Pico status after failure: " + str(status_error), file=sys.stderr)
                raise
            finally:
                try:
                    idle_peer(port)
                except BaseException as cleanup_error:
                    if completed:
                        raise
                    print("Pico cleanup failed: " + str(cleanup_error), file=sys.stderr)
        elif args.variant in POWER_VARIANTS:
            if args.variant == "power_cycle":
                boot()
            power_trial(args.variant, console, lambda message: print(message, flush=True))
        else:
            boot()
            debugger = OpenOcd(args.openocd)
            standalone_trial(args.variant, console.events(time.monotonic() + 40, debugger.service))
            if debugger.process is None or debugger.process.poll() is not None:
                raise RuntimeError("OpenOCD exited before the ESP verdict")
    finally:
        console.close()
        if debugger is not None:
            debugger.close()
    return 0


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    commands = parser.add_subparsers(dest="command", required=True)
    run = commands.add_parser("run-lp-deep", help="run a flashed C6 LP companion bench variant")
    run.add_argument("variant", choices=(*LP_DEEP_VARIANTS, *DEBUG_VARIANTS, *POWER_VARIANTS))
    run.add_argument("--esp-port", required=True)
    peer = run.add_mutually_exclusive_group()
    peer.add_argument("--peer-port", help="CDC port of a running Pico RAM peer")
    peer.add_argument("--micropython-port", help="Pico MicroPython CDC port for loading --uf2")
    run.add_argument("--uf2", help="Pico RAM peer image to load")
    run.add_argument("--openocd", default="openocd", help="Espressif OpenOCD executable")
    for name in ("load", "mode", "status", "reset", "boot", "log",
                 "lp_wake", "lp_closed_match", "lp_match", "lp_ext1", "lp_boundary", "lp_trial", "lp_start"):
        sub = commands.add_parser(name, description=__doc__)
        sub.add_argument("--port", required=True)
        if name == "load":
            sub.add_argument("uf2")
        elif name == "mode":
            sub.add_argument("mode", choices=MODES)
            sub.add_argument("bank", choices=("c3", "c6"))
        elif name == "status":
            sub.add_argument("--lp-deep", choices=LP_DEEP_VARIANTS)
            sub.add_argument("--esp-log", type=Path)
            sub.add_argument("--trial-id")
        elif name == "lp_trial":
            sub.add_argument("trial_id")
        elif name == "log":
            sub.add_argument("seconds", type=float)
    args = parser.parse_args()
    if args.command == "run-lp-deep":
        if bool(args.uf2) != bool(args.micropython_port):
            run.error("--uf2 and --micropython-port must be used together")
        if (args.variant in LP_DEEP_VARIANTS) != bool(args.peer_port or args.uf2):
            run.error("wired variants require a Pico peer, debugger and power-on variants use ESP USB only")
        return run_lp_deep(args)
    if args.command == "load":
        return load(args.uf2, args.port)
    port = args.port
    if args.command == "log":
        if not 0 < args.seconds <= 3600:
            raise ValueError("log duration must be in (0, 3600] seconds")
        seen = False
        failed = False
        with open_port(port) as device:
            for line in lines(device, time.monotonic() + args.seconds):
                if line.startswith(("OK ", "PEER ", "LP_PEER ", "ERR ")):
                    print(line, flush=True)
                paired = PEER_RECORD.fullmatch(line)
                record = paired[2] if paired else line
                verdict = VERDICT.match(record)
                seen |= verdict is not None or STATUS.fullmatch(record) is not None
                failed |= (verdict is not None and verdict.group(1) == "FAIL") or line.startswith("ERR ")
                failed |= STATUS.fullmatch(record) is not None and " errors=0 " not in record
        return int(not seen or failed)
    if args.command == "mode":
        command = "mode " + args.mode + " " + args.bank
        return exchange(port, command, "OK " + command)
    if args.command == "status":
        if args.lp_deep or args.esp_log or args.trial_id:
            if not (args.lp_deep and args.esp_log and args.trial_id and TRIAL_ID.fullmatch(args.trial_id)):
                parser.error("paired status requires --lp-deep, --esp-log and a 32-digit lowercase hex --trial-id")
            paired = (args.lp_deep, args.trial_id, args.esp_log.read_bytes().decode(errors="replace"))
            return exchange(port, "lp_status", None, lp_deep=paired)
        return exchange(port, "status", None)
    if args.command == "lp_trial":
        if not TRIAL_ID.fullmatch(args.trial_id):
            parser.error("lp_trial requires a 32-digit lowercase hex ID")
        command = "lp_trial " + args.trial_id
        return exchange(port, command, "OK " + command)
    return exchange(port, args.command, "OK " + args.command)


if __name__ == "__main__":
    import serial

    try:
        sys.exit(main())
    except (OSError, ValueError, RuntimeError, TimeoutError, serial.SerialException,
            subprocess.SubprocessError) as error:
        # No raw REPL contents or captured PowerShell output in diagnostics.
        print("pico_peer: " + str(error), file=sys.stderr)
        sys.exit(1)
