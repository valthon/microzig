#!/usr/bin/env python3
"""Summarize a channel-25 MicroZig sniffer capture and rail_measure UART log."""

import argparse
from collections import defaultdict
from dataclasses import dataclass
import math
import statistics
import struct

PHASES = {1: "hfxo", 2: "antenna", 3: "loss", 4: "timed", 5: "cost"}
TRIAL_HEADER = bytes.fromhex("01 88 00 ff ff ff ff 47 4d 24 00") + b"RM24"
PEER_FRAME = bytes.fromhex("41 88 00 34 12 ff ff 01 00") + b"coex"
INTERVAL_US = 200_000


@dataclass(frozen=True)
class Packet:
    time: int
    rssi: float | None
    mac: bytes


def fields(data):
    while data:
        if len(data) < 4:
            raise ValueError("truncated pcapng option or TAP field")
        kind, size = struct.unpack_from("<HH", data)
        end = 4 + ((size + 3) & ~3)
        if end > len(data):
            raise ValueError("truncated pcapng option or TAP value")
        yield kind, data[4:4 + size]
        data = data[end:]


def packets(stream):
    """Read little-endian microsecond IEEE 802.15.4 TAP from the repo sniffer."""
    interfaces = []
    section = False
    while header := stream.read(8):
        if len(header) != 8:
            raise ValueError("truncated pcapng block header")
        kind, size = struct.unpack("<II", header)
        if size < 12 or size % 4 or size > 1_048_576:
            raise ValueError("invalid pcapng block size")
        body = stream.read(size - 12)
        if len(body) != size - 12 or stream.read(4) != struct.pack("<I", size):
            raise ValueError("truncated pcapng block or mismatched trailer")
        if kind == 0x0A0D0D0A:
            if len(body) < 16 or body[:4] != b"\x4d\x3c\x2b\x1a":
                raise ValueError("expected little-endian pcapng")
            interfaces.clear()
            section = True
        elif not section:
            raise ValueError("pcapng section header missing")
        elif kind == 1:
            link_type, = struct.unpack_from("<H", body)
            resolution = dict(fields(body[8:])).get(9, b"\x06")
            interfaces.append(link_type == 283 and resolution == b"\x06")
        elif kind == 6:
            interface, high, low, captured, original = struct.unpack_from("<IIIII", body)
            if interface >= len(interfaces) or not interfaces[interface]:
                raise ValueError("expected IEEE 802.15.4 TAP with microsecond timestamps")
            if captured != original or 20 + ((captured + 3) & ~3) > len(body) or captured < 4:
                raise ValueError("truncated IEEE 802.15.4 TAP packet")
            tap = body[20:20 + captured]
            version, reserved, length = struct.unpack_from("<BBH", tap)
            if version != 0 or reserved != 0 or not 4 <= length <= captured:
                raise ValueError("invalid IEEE 802.15.4 TAP header")
            options = dict(fields(body[20 + ((captured + 3) & ~3):]))
            if struct.unpack("<I", options.get(2, bytes(4)))[0] & (1 << 24):
                continue
            metadata = dict(fields(tap[4:length]))
            if metadata.get(3) != b"\x19\x00\x00" or metadata.get(0) != b"\x01":
                continue
            if 5 not in metadata:
                continue  # Require the sniffer's hardware SFD capture.
            rssi, = struct.unpack("<f", metadata.get(1, struct.pack("<f", math.nan)))
            yield Packet((high << 32) | low, rssi if math.isfinite(rssi) else None, tap[length:-2])


def matches(mac, signature):
    return mac[:2] == signature[:2] and mac[3:len(signature)] == signature[3:]


def restarted(where):
    """Loops count from zero after a reset, so frames of two runs look alike."""
    return ValueError(f"the {where} spans a reset of the MG24; use one that starts after it")


def read_log(lines):
    tx, rx, lfxo, hfxo_base, lfxo_base, complete = {}, defaultdict(dict), defaultdict(dict), {}, {}, set()
    last_loop = -1
    for line in lines:
        _, marker, record = line.partition("MEASURE ")
        if not marker:
            continue
        match record.split():
            case ["LOOP", loop]:
                if int(loop) <= last_loop:
                    raise restarted("log")
                last_loop = int(loop)
            case ["TX", phase, setting, loop, seq, stamp]:
                tx[int(loop), phase, int(setting), int(seq)] = int(stamp)
            case ["RX", phase, setting, loop, seq, rssi]:
                rx[int(loop), phase, int(setting)][int(seq)] = int(rssi)
            case ["LFXO", loop, setting, ppb]:
                lfxo[int(loop)][int(setting)] = int(ppb) / 1000
            case ["HFXO_BASE", loop, xi, xo, board]:
                hfxo_base[int(loop)] = (int(xi), int(xo), int(board))
            case ["LFXO_BASE", loop, trim]:
                lfxo_base[int(loop)] = int(trim)
            case ["LINK", "loss", loop, count]:
                sent = sum(key[:3] == (int(loop), "loss", 0) for key in tx)
                if sent == int(count):
                    complete.add(int(loop))
    return tx, rx, lfxo, hfxo_base, lfxo_base, complete


def clock_error(samples, logged):
    """Fit MG24 elapsed microseconds to peer elapsed microseconds."""
    sequences = sorted(samples.keys() & logged.keys()) if logged else sorted(samples)
    if len(sequences) < 2:
        return None
    first = sequences[0]
    peer = [samples[seq].time - samples[first].time for seq in sequences]
    if peer[-1] < 8_000_000:
        return None
    if logged:
        mg24 = [(logged[seq] - logged[first]) & 0xFFFFFFFF for seq in sequences]
    else:
        mg24 = [(seq - first) * INTERVAL_US for seq in sequences]
    slope = statistics.linear_regression(peer, mg24, proportional=False).slope
    return (slope - 1) * 1_000_000, peer[-1] / 1_000_000, len(peer)


def rssi_text(values):
    values = [value for value in values if value is not None and value != -128]
    if not values:
        return "n/a"
    return f"{statistics.median(values):.1f} [{min(values):g}, {max(values):g}] (n={len(values)})"


def summarize(capture, log, output):
    tx, rx, lfxo, hfxo_base, lfxo_base, complete = read_log(log)
    air = defaultdict(dict)
    peer = []
    position = (0, 0)
    for packet in packets(capture):
        mac = packet.mac
        if len(mac) == 23 and matches(mac, TRIAL_HEADER):
            phase, setting, loop, sequence = struct.unpack_from("<BBIH", mac, 15)
            if phase in PHASES and mac[2] == sequence % 256:
                sent = air[loop, PHASES[phase], setting]
                if (loop, phase) < position or sequence <= max(sent, default=-1):
                    raise restarted("capture")
                position = loop, phase
                sent[sequence] = packet
        elif len(mac) == len(PEER_FRAME) and matches(mac, PEER_FRAME):
            peer.append(packet)
    if not air and not tx:
        raise ValueError("no measurement frames in capture or log")

    for loop in sorted({key[0] for key in air.keys() | tx.keys()}):
        def line(*args):
            print(*args, file=output)

        line(f"Loop {loop}")
        line("CTUNE  MG24 vs peer (ppm)   Span (s)  Frames  RAIL timing source")
        estimates = {}
        settings = sorted({key[2] for key in air.keys() | tx.keys() if key[:2] == (loop, "hfxo")})
        for setting in settings:
            logged = {key[3]: stamp for key, stamp in tx.items() if key[:3] == (loop, "hfxo", setting)}
            estimate = clock_error(air.get((loop, "hfxo", setting), {}), logged)
            if estimate is None:
                line(f"{setting:5}  insufficient capture span")
                continue
            error, span, count = estimate
            estimates[setting] = error
            line(f"{setting:5}  {error:+18.3f}  {span:9.3f}  {count:6}  {'preamble capture' if logged else 'scheduled grid'}")
        if loop in hfxo_base and estimates:
            base, xo, board = hfxo_base[loop]
            best = min(estimates, key=lambda trim: abs(estimates[trim]))
            line(f"Proposed hfxo_tuning={best} (closest tested to peer, active XI/XO={base}/{xo}, board option={board})")
            if loop in lfxo_base and base in estimates and lfxo[loop]:
                # Compose frequency ratios, using the HF error at the setting
                # restored for the LF sweep.
                corrected = {trim: error + estimates[base] + error * estimates[base] / 1_000_000
                             for trim, error in lfxo[loop].items()}
                nearest = min(corrected, key=lambda trim: abs(corrected[trim]))
                line(f"Proposed lfxo_tuning={nearest} (closest tested to peer, active={lfxo_base[loop]}, {corrected[nearest]:+.3f} ppm)")

        line("Path      Sniffer RSSI median [min, max] dBm     MG24 peer RSSI median [min, max] dBm")
        for setting, path in enumerate(("on-board", "U.FL")):
            key = (loop, "antenna", setting)
            forward = rssi_text(packet.rssi for packet in air.get(key, {}).values())
            reverse = rssi_text(rx.get(key, {}).values())
            line(f"{path:8}  {forward:37} {reverse}")

        sent = {key[3] for key in tx if key[:3] == (loop, "loss", 0)}
        heard = air.get((loop, "loss", 0), {})
        phases = {key[1] for key in air if key[0] == loop}
        if loop in complete and sent and "antenna" in phases and phases & {"timed", "cost"}:
            count = len(sent & heard.keys())
            line(f"MG24 -> sniffer: {count}/{len(sent)} captured, {len(sent) - count} missing")
        else:
            line(f"MG24 -> sniffer: {len(heard)} captured, full loss interval unavailable")

        if len(heard) >= 2:
            first = min(packet.time for packet in heard.values())
            last = max(packet.time for packet in heard.values())
            reference = {packet.mac[2] for packet in peer if first < packet.time < last}
        else:
            reference = set()
        if reference and loop in complete:
            count = len(reference & rx.get((loop, "loss", 0), {}).keys())
            line(f"Peer -> MG24: {count}/{len(reference)} seen by MG24, {len(reference) - count} missing (within captured loss markers)")
        else:
            line("Peer -> MG24: no usable peer reference in loss interval")


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("capture", type=argparse.FileType("rb"))
    parser.add_argument("log", type=argparse.FileType("r"))
    args = parser.parse_args()
    import sys
    try:
        summarize(args.capture, args.log, sys.stdout)
    except (ValueError, struct.error) as err:
        parser.exit(1, f"rail_measure: {err}\n")


if __name__ == "__main__":
    main()
