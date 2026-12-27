"""Full-duplex XIAO MG24 bridge test. Requires Python 3 and pyserial."""

import argparse
from concurrent.futures import ThreadPoolExecutor
import time

RATES = (115200, 230400, 460800, 921600)


def frame(op, arg=0):
    return b"\x00MG24" + bytes((ord(op), arg, ord(op) ^ arg ^ 0xA5, 0x7E))


def echo(port, data):
    # A blocking write can outlast the host's receive queue.
    with ThreadPoolExecutor(max_workers=1) as worker:
        reader = worker.submit(port.read, len(data))
        if port.write(data) != len(data):
            raise IOError("short write")
        received = reader.result()
    if data != received:
        first = next((i for i, (x, y) in enumerate(zip(data, received)) if x != y),
                     len(received))
        raise IOError(f"echo mismatch at {first}, received {len(received)}/{len(data)}")


def counters(port):
    echo(port, frame("C"))
    line = port.readline()
    if not line.endswith(b"\n") or len(line.split()) != 5:
        raise IOError(f"bad counters {line!r}")
    return tuple(map(int, line.split()))


def set_rate(port, rate):
    started = time.monotonic()
    echo(port, frame("B", RATES.index(rate)))
    reply = port.readline()
    if reply != f"BAUD {rate}\n".encode():
        raise IOError(f"bad rate acknowledgement {reply!r}")
    # Leave time for the bridge to switch before the board's fallback.
    if time.monotonic() - started >= 2.9:
        raise IOError("late rate acknowledgement")
    port.baudrate = rate
    time.sleep(0.05)


def wrong_rate(port, rate, initial):
    # At half speed a zero holds the line low across the expected stop bit.
    port.baudrate = rate // 2
    try:
        noise = bytes(64)
        if port.write(noise) != len(noise):
            raise IOError("short wrong-rate write")
        port.flush()
        time.sleep(0.05)
    finally:
        port.baudrate = rate
    time.sleep(0.05)
    port.reset_input_buffer()
    recovered = counters(port)
    losses = (recovered[1] - initial[1]) % (1 << 32)
    if not losses:
        raise IOError("wrong rate caused no reported loss")
    data = bytes(range(256)) * 16
    echo(port, data)
    final = counters(port)
    count = (final[0] - recovered[0]) % (1 << 32)
    if final[1] != recovered[1] or count != len(data) + len(frame("C")):
        raise IOError(f"recovery counters {recovered} -> {final}")
    return f"{losses} losses, {len(data)} bytes verified after recovery"


def case(port, rate, mode):
    set_rate(port, rate)
    echo(port, frame("P", int(mode == "pause")))
    initial = counters(port)
    if mode == "wrong-rate":
        result = wrong_rate(port, rate, initial)
        set_rate(port, RATES[0])
        return result
    # Distinct blocks expose reordered or duplicated data, including all octets.
    blocks = [bytes((j + i) % 256 for j in range(1024)) + frame("K")
              for i in range(24)]
    if mode == "flash":
        blocks[1] = frame("F") + blocks[1]
    data = b"".join(blocks)
    echo(port, data)
    final = counters(port)
    count, losses, pauses, pages, failures = [
        (end - start) % (1 << 32) for start, end in zip(initial, final)
    ]
    if (count != len(data) + len(frame("C")) or losses or failures
            or pages != int(mode == "flash") or bool(pauses) != (mode == "pause")):
        raise IOError(f"unexpected counters {initial} -> {final}")
    echo(port, frame("P"))
    set_rate(port, RATES[0])
    return f"{len(data)} bytes each way, {pauses} pauses, {pages} pages"


def main():
    import serial

    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("port")
    args = parser.parse_args()
    failed = False
    with serial.Serial(args.port, RATES[0], timeout=4, write_timeout=4) as port:
        # Also recover after a previous interrupted run at an unknown rate.
        time.sleep(3.2)
        for rate in RATES:
            for mode in ("echo", "pause", "flash", "wrong-rate"):
                port.reset_input_buffer()
                try:
                    result = case(port, rate, mode)
                except (OSError, ValueError) as exc:
                    print(rate, mode, "FAIL", exc, flush=True)
                    failed = True
                    port.reset_output_buffer()
                    time.sleep(3.2)
                    port.baudrate = RATES[0]
                else:
                    print(rate, mode, "PASS", result, flush=True)
    return int(failed)


if __name__ == "__main__":
    raise SystemExit(main())
