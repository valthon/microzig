#!/usr/bin/env python3
"""Collect an H2 sleep self-test over native USB using pyserial.

Run after flashing the app and resetting the board. Example on Windows:
    python sleep_h2_console.py COM40 --fixture sleep_h2_light --seconds 90

Keep the board powered. This program opens CDC with DTR and RTS inactive and
never resets the board. Give it the port that belongs to the flashed board.
The timer and boot-fault fixtures run automatically and report without a handshake.
"""

import argparse
from datetime import datetime
import re
import time


ARMED = b"SELFTEST ARMED? send S"
REQUEST = b"SELFTEST USJ? send USJ?"
NONCE = re.compile(rb"USJ nonce=([0-9a-fA-F]{8})$")
DONE = re.compile(rb"SELFTEST (sleep_h2_\w+) DONE pass=(\d+) fail=(\d+)$")
INTERACTIVE_FIXTURES = (
    "sleep_h2_light",
    "sleep_h2_deep",
    "sleep_h2_guard",
    "sleep_h2_wake",
    "sleep_h2_wake_manual",
    "sleep_h2_recovery",
)
AUTOMATIC_FIXTURES = ("sleep_h2_timer", "sleep_h2_boot_fault")


def log(kind, message):
    stamp = datetime.now().isoformat(timespec="milliseconds")
    print(f"{stamp} {kind} {message}", flush=True)


def open_port(serial, name):
    port = serial.Serial(baudrate=115200, timeout=0.1, write_timeout=1)
    port.port = name
    port.dtr = False
    port.rts = False
    port.open()
    return port


def run(serial, name, seconds, fixture):
    expected_fixture = fixture.encode("ascii")
    interactive = fixture in INTERACTIVE_FIXTURES
    end = time.monotonic() + seconds
    retry_until = min(end, time.monotonic() + 10)
    port = None
    buf = bytearray()
    sent_start = False
    reopened_for_request = False
    sent_request = False
    acked_nonce = None
    last_line = time.monotonic()

    while time.monotonic() < end:
        if port is None:
            try:
                port = open_port(serial, name)
                log("PORT", "open")
                last_line = time.monotonic()
                buf.clear()
            except OSError as err:
                if time.monotonic() >= retry_until:
                    log("PORT", f"reopen timed out ({err})")
                    return 2
                time.sleep(0.2)
                continue

        try:
            buf.extend(port.read(1))
            if not buf.endswith(b"\n"):
                if len(buf) > 4096:
                    buf.clear()
                if time.monotonic() - last_line > 4:
                    # Recover from a stale handle that stays enumerated.
                    port.close()
                    port = None
                    log("PORT", "reopen after 4 s without a complete line")
                    retry_until = min(end, time.monotonic() + 10)
                continue

            line = bytes(buf).strip()
            buf.clear()
            last_line = time.monotonic()
            log("RX", line.decode("utf-8", errors="replace"))
            done = DONE.search(line)
            if done and done[1] == expected_fixture:
                failed = int(done[2]) == 0 or int(done[3]) != 0
                if not interactive or (sent_start and (failed or acked_nonce is not None)):
                    port.close()
                    return int(failed)
            if not interactive:
                continue
            if line == ARMED and (not sent_start or acked_nonce is not None):
                port.write(b"S")
                log("TX", "S")
                sent_start = True
                acked_nonce = None
            elif line == REQUEST and sent_start:
                if not reopened_for_request:
                    acked_nonce = None
                    port.close()
                    port = None
                    reopened_for_request = True
                    log("PORT", "close after sleep return or reset")
                    retry_until = min(end, time.monotonic() + 10)
                    time.sleep(0.2)
                else:
                    port.write(b"USJ?")
                    log("TX", "USJ?")
                    sent_request = True
            elif (match := NONCE.fullmatch(line)) and (sent_request or match[1] == acked_nonce):
                ack = b"ACK " + match[1]
                port.write(ack)
                log("TX", ack.decode("ascii"))
                reopened_for_request = False
                sent_request = False
                acked_nonce = match[1]
        except OSError as err:
            if port is not None:
                port.close()
            port = None
            log("PORT", f"lost ({err})")
            retry_until = min(end, time.monotonic() + 10)

    if port is not None:
        port.close()
    log("TIMEOUT", f"no eligible {fixture} result before capture deadline")
    return 2


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("port")
    parser.add_argument("--fixture", required=True, choices=INTERACTIVE_FIXTURES + AUTOMATIC_FIXTURES)
    parser.add_argument("--seconds", type=int, default=90)
    args = parser.parse_args()
    if args.seconds <= 0:
        parser.error("--seconds must be positive")
    import serial

    return run(serial, args.port, args.seconds, args.fixture)


if __name__ == "__main__":
    raise SystemExit(main())
