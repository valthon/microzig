#!/usr/bin/env python3
"""Host side of the nRF52840 USBD EP0 race probe (issue #132).

Bench procedure (Linux host, Seeed XIAO nRF52840 Sense):

1. Build the image in examples/nordic/nrf5x:
       zig build -Dexample=usbd_ep0_probe -Doptimize=ReleaseSmall
   The image is zig-out/firmware/xiao_nrf52840_sense_usbd_ep0_probe.uf2.
2. Flash it through the UF2 bootloader: double-tap the board's reset button (or send the
   line "uf2" to the CDC console of an image that supports it), wait for the USB drive
   XIAO-SENSE, and copy the .uf2 file onto it:
       cp zig-out/firmware/xiao_nrf52840_sense_usbd_ep0_probe.uf2 /media/$USER/XIAO-SENSE/
   (or mount the drive's block device and copy, then `sync`). The board reboots into the
   probe, which enumerates as a CDC device, VID 0x1209, PID 0x0001, serial "ep0probe".
3. Run this script with sudo (it needs raw access to the device; pyusb must be installed
   for root):
       sudo python3 scripts/usb/usbd_ep0_probe.py --reps 20
   Probe mode needs no manual step: the script reads the device descriptor from the HAL's
   driver, writes the line "raw" to the board's CDC tty (found through sysfs), which stops
   the firmware polling the driver, then sends the vendor request ENTER, which raw register
   mode answers, and sends LEAVE at the end. The tty must be writable by the user running
   the script. The line "uf2" on the CDC console (outside probe mode)
   reboots the board into the bootloader.

The script runs the controls (C0a-C0e) first, then the K cases, then the cases that test the
confirm design (CF, D, DI, DMA, SA). Each repetition is ARM (case, sequence number), the
request under test B, GET_DESCRIPTOR(device) checked against the driver's descriptor (K4),
and RESULT, the device's record of what it saw; the SA cases send a request A, which the
device leaves unanswered and the host abandons, before B. It prints one line per
repetition, a summary table per case, and at the end one line per CF, D, DI, DMA, SA or
C0e case run. `--cases controls,design2` runs the controls and those cases.

Exit status: 0 when every K4 was answered and every control gave its expected outcome in at
least one repetition that was not interfered with;
1 when the device was not found, did not enter probe mode, or stopped answering K4;
2 for a bad argument (`--reps` below 1, or `--cases` naming no case);
3 when a control gave an unexpected outcome, or no repetition of a control escaped
interference (the instrument, not the race, is in doubt).
K4 answers with the wrong bytes are a measured outcome: counted and reported, not fatal.

If the kernel sends a request of its own between ARM and B, the device takes it for B; the
record's SETUP bytes then differ from B's and the repetition is marked "interfered".
"""

import argparse
import errno
import glob
import os
import statistics
import struct
import sys
import time

import usb.core
import usb.util

VENDOR_ID = 0x1209
PRODUCT_ID = 0x0001
SERIAL = "ep0probe"

VENDOR_OUT = 0x40
VENDOR_IN = 0xC0
REQ_ARM = 0x10
REQ_RESULT = 0x11
REQ_PING = 0x12
REQ_LEAVE = 0x13
REQ_ENTER = 0x14
REQ_B = 0x20
REQ_A = 0x21

PING_REPLY = b"EP0PROBE"
MARKER = b"EP0MARK!"

# The device's 64 MHz CPU clock (nRF52840 PS v1.11 §4.1.3.1) counted by the DWT.
CYCLES_PER_US = 64

# Record layout: see `Record` in examples/nordic/nrf5x/src/usbd_ep0_probe.zig.
RECORD_FORMAT = "<HHHBBH8sH10I"
RECORD_SIZE = struct.calcsize(RECORD_FORMAT)
RECORD_MAGIC = 0x5045
OUTCOMES = {0: "b_seen", 1: "no_b", 2: "reset", 3: "early_setup", 4: "not_a", 0xFF: "none"}
FLAG_NAMES = [
    "datadone_at_settle",
    "datadone_at_b",
    "datadone_after_b",
    "window_ended_by_setup",
    "window_ended_by_reset",
    "stall_written",
    "seen_at_guard",
    "setup_during_dma",
    "stall_during_dma",
    "b_before_task",
    "stall_skipped",
    "out_matched",
    "status_after_datadone",
]

# SA cases: the host gives up on A after A_TIMEOUT_MS and sends B A_TO_B_GAP_S after that;
# the device writes the stale task STALE_AFTER_A_MS after it sees A (`stale_after_a_cycles`
# in the firmware), which must fall between the two.
A_TIMEOUT_MS = 50
A_TO_B_GAP_S = 0.030
STALE_AFTER_A_MS = 65

# The design's confirm poll (`confirm_cycles` in the firmware).
CONFIRM_CYCLES = 256

# Case id -> (name, B direction and length, host delay after ARM in s, expected outcome for
# a control or None for a measurement). An expected outcome is the host's, optionally with
# a device flag that must be set too: "+dd" EP0DATADONE after B, "+match" OUT data matched.
# A_IN_8 and A_OUT_0 send A first, then B as IN_8 or NO_DATA.
NO_DATA, IN_8, OUT_8 = "out0", "in8", "out8"
A_IN_8, A_OUT_0 = "a_in8", "a_out0"
CASES = [
    (8, "C0a answered", NO_DATA, 0.010, "ok"),
    (9, "C0b marker", IN_8, 0.010, "marker"),
    (10, "C0c stalled", NO_DATA, 0.010, "stall"),
    (11, "C0d no answer", NO_DATA, 0.010, "timeout"),
    (38, "C0e RCVOUT answered", OUT_8, 0.010, "ok+match"),
    (1, "K1 cancel point", NO_DATA, 0.010, None),
    (2, "K2a stale STATUS", NO_DATA, 0.050, None),
    (3, "K2b stale STARTEPIN", IN_8, 0.050, None),
    (4, "K3a STATUS+STALL", NO_DATA, 0.010, None),
    (5, "K3b STARTEPIN+STALL", IN_8, 0.010, None),
    (6, "K3c STARTEPIN,END,STALL", IN_8, 0.010, None),
    (7, "K3d RCVOUT+STALL", OUT_8, 0.010, None),
    (12, "K1s2 sweep 2us", NO_DATA, 0.010, None),
    (13, "K1s5 sweep 5us", NO_DATA, 0.010, None),
    (14, "K1s10 sweep 10us", NO_DATA, 0.010, None),
    (15, "K1s20 sweep 20us", NO_DATA, 0.010, None),
    (16, "K1s50 sweep 50us", NO_DATA, 0.010, None),
    (17, "K1s100 sweep 100us", NO_DATA, 0.010, None),
    (18, "CF2 confirm 2us", NO_DATA, 0.010, None),
    (19, "CF5 confirm 5us", NO_DATA, 0.010, None),
    (20, "CF10 confirm 10us", NO_DATA, 0.010, None),
    (21, "D0.5 STATUS,0.5us,STALL", NO_DATA, 0.010, None),
    (22, "D1 STATUS,1us,STALL", NO_DATA, 0.010, None),
    (23, "D2 STATUS,2us,STALL", NO_DATA, 0.010, None),
    (24, "D4 STATUS,4us,STALL", NO_DATA, 0.010, None),
    (25, "D8 STATUS,8us,STALL", NO_DATA, 0.010, None),
    (26, "D16 STATUS,16us,STALL", NO_DATA, 0.010, None),
    (27, "D32 STATUS,32us,STALL", NO_DATA, 0.010, None),
    (28, "D1000 STATUS,1ms,STALL", NO_DATA, 0.010, "ok"),
    (29, "DI0 IN,END,0us,STALL", IN_8, 0.010, None),
    (30, "DI2 IN,END,2us,STALL", IN_8, 0.010, None),
    (31, "DI8 IN,END,8us,STALL", IN_8, 0.010, None),
    (32, "DI32 IN,END,32us,STALL", IN_8, 0.010, None),
    (33, "DI1000 IN,END,1ms,STALL", IN_8, 0.010, "stall+dd"),
    (34, "DMAa SETUP mid-DMA", IN_8, 0.010, None),
    (35, "DMAb SETUP mid-DMA,STALL", IN_8, 0.010, None),
    (36, "SAin stale IN for A", A_IN_8, 0.010, None),
    (37, "SAstatus stale STATUS for A", A_OUT_0, 0.010, None),
]

# Names (first word, lower case) that --cases also accepts for a group of cases.
GROUPS = {
    "controls": ["c0a", "c0b", "c0c", "c0d", "c0e"],
    "design2": [c[1].split()[0].lower() for c in CASES if 18 <= c[0] <= 37],
}


class K4Lost(Exception):
    pass


def find_device():
    return usb.core.find(
        idVendor=VENDOR_ID,
        idProduct=PRODUCT_ID,
        custom_match=lambda d: usb.util.get_string(d, d.iSerialNumber) == SERIAL,
    )


def find_tty(dev):
    """The CDC ACM tty the kernel created for dev, from sysfs, or None."""
    port = "%d-%s" % (dev.bus, ".".join(str(p) for p in dev.port_numbers))
    found = glob.glob("/sys/bus/usb/devices/%s:1.0/tty/tty*" % port)
    return "/dev/" + os.path.basename(found[0]) if found else None


def enter_raw_mode(dev, timeout_ms):
    """Tell the firmware over its CDC console to stop polling the driver, then send ENTER,
    which raw mode answers. Returns an error string, or None."""
    tty = find_tty(dev)
    if tty is None:
        return "no CDC tty for the device under /sys/bus/usb/devices"
    with open(tty, "wb", buffering=0) as f:
        f.write(b"raw\r\n")
    last = None
    for _ in range(10):
        try:
            dev.ctrl_transfer(VENDOR_OUT, REQ_ENTER, 0, 0, None, timeout=timeout_ms)
            return None
        except usb.core.USBError as e:
            last = e
            time.sleep(0.05)
    return "ENTER failed after writing 'raw' to %s: %s" % (tty, last)


def get_device_descriptor(dev, timeout_ms):
    return bytes(dev.ctrl_transfer(0x80, 6, 0x0100, 0, 18, timeout=timeout_ms))


def classify(fn):
    """Run one transfer; return (outcome, data). Outcome: ok, marker, data, stall, timeout,
    error."""
    try:
        result = fn()
    except usb.core.USBTimeoutError:
        return "timeout", None
    except usb.core.USBError as e:
        if e.errno == errno.EPIPE:
            return "stall", None
        if e.errno == errno.ETIMEDOUT:
            return "timeout", None
        return "error:%s" % e, None
    if isinstance(result, int):
        return "ok", None
    data = bytes(result)
    if data == MARKER:
        return "marker", data
    return "data", data


def b_kind(kind):
    """B's direction and length for a case kind."""
    return {A_IN_8: IN_8, A_OUT_0: NO_DATA}.get(kind, kind)


def send_b(dev, kind, seq, timeout_ms, request=REQ_B):
    if kind == NO_DATA:
        return classify(lambda: dev.ctrl_transfer(VENDOR_OUT, request, seq, 0, None, timeout=timeout_ms))
    if kind == IN_8:
        return classify(lambda: dev.ctrl_transfer(VENDOR_IN, request, seq, 0, 8, timeout=timeout_ms))
    # C0e checks that the device's EasyDMA copy holds these bytes.
    return classify(lambda: dev.ctrl_transfer(VENDOR_OUT, request, seq, 0, MARKER, timeout=timeout_ms))


def b_setup_bytes(kind, seq):
    request_type = VENDOR_IN if kind == IN_8 else VENDOR_OUT
    length = 0 if kind == NO_DATA else 8
    return struct.pack("<BBHHH", request_type, REQ_B, seq, 0, length)


def decode_record(raw):
    if len(raw) != RECORD_SIZE:
        return None
    (magic, case, seq, outcome, _, flags, setup, _, k1_iter, k1_cyc, stale_to_b, setup_to_stall,
     endepin, datadone, window, seen_delay, task_to_stall, a_to_task) = struct.unpack(RECORD_FORMAT, raw)
    if magic != RECORD_MAGIC:
        return None
    return {
        "case": case,
        "seq": seq,
        "outcome": OUTCOMES.get(outcome, "?%d" % outcome),
        "flags": {name: bool(flags >> i & 1) for i, name in enumerate(FLAG_NAMES)},
        "setup": setup,
        "k1_iterations": k1_iter,
        "k1_cycles": k1_cyc,
        "stale_to_b_cycles": stale_to_b,
        "setup_to_stall_cycles": setup_to_stall,
        "endepin_cycles": endepin,
        "datadone_cycles": datadone,
        "window_cycles": window,
        "seen_delay_cycles": seen_delay,
        "task_to_stall_cycles": task_to_stall,
        "a_to_task_cycles": a_to_task,
    }


def run_rep(dev, case_id, kind, delay_s, seq, ref_desc, args):
    dev.ctrl_transfer(VENDOR_OUT, REQ_ARM, case_id, seq, None, timeout=args.timeout_ms)
    time.sleep(delay_s)
    a = None
    if kind in (A_IN_8, A_OUT_0):
        # A, which the device does not answer; then, after the host has given up on it, B.
        t_a = time.monotonic()
        a_host, _ = send_b(dev, b_kind(kind), seq, A_TIMEOUT_MS, request=REQ_A)
        t_a_end = time.monotonic()
        time.sleep(A_TO_B_GAP_S)
        t_b = time.monotonic()
        a = {"host": a_host, "a_ms": (t_a_end - t_a) * 1000, "a_end_to_b_ms": (t_b - t_a_end) * 1000,
             "a_to_b_ms": (t_b - t_a) * 1000}
    host, data = send_b(dev, b_kind(kind), seq, args.b_timeout_ms)

    # K4: the device must still answer a standard request correctly.
    try:
        desc = get_device_descriptor(dev, args.timeout_ms)
    except usb.core.USBError as first:
        # One retry: a single lost K4 is reported, two in a row end the run.
        try:
            desc = get_device_descriptor(dev, args.timeout_ms)
        except usb.core.USBError as second:
            raise K4Lost("K4 GET_DESCRIPTOR(device) failed twice: %s; %s" % (first, second))
        k4 = "retry-ok" if desc == ref_desc else "retry-mismatch"
    else:
        k4 = "ok" if desc == ref_desc else "mismatch"
    k4_bytes = None if k4 in ("ok", "retry-ok") else desc

    raw = bytes(dev.ctrl_transfer(VENDOR_IN, REQ_RESULT, 0, 0, RECORD_SIZE, timeout=args.timeout_ms))
    rec = decode_record(raw)
    interfered = rec is None or rec["case"] != case_id or rec["seq"] != seq or rec["outcome"] in ("not_a", "early_setup", "reset", "no_b") or (
        rec["outcome"] == "b_seen" and rec["setup"] != b_setup_bytes(b_kind(kind), seq))
    if a is not None and rec is not None:
        # The stale task must fall after the host gave up on A and before B. The device sees A
        # no earlier than the host submitted it, so the task comes at least
        # STALE_AFTER_A_MS - a_ms after the host's timeout returned; the device measures the
        # task-to-B time itself.
        a["timeout_to_task_ms_min"] = STALE_AFTER_A_MS - a["a_ms"]
        a["task_to_b_ms"] = rec["stale_to_b_cycles"] / CYCLES_PER_US / 1000
        a["timing_ok"] = (a["host"] == "timeout" and a["timeout_to_task_ms_min"] > 0 and
                          rec["outcome"] == "b_seen" and not rec["flags"]["b_before_task"] and
                          rec["stale_to_b_cycles"] > 0)
    return {
        "host": host,
        "data": data,
        "k4": k4,
        "k4_bytes": k4_bytes,
        "rec": rec,
        "interfered": interfered,
        "a": a,
    }


def meets(expected, r):
    """Whether a control's result is the expected one (see CASES)."""
    host, _, flag = expected.partition("+")
    if r["host"] != host:
        return False
    if not flag:
        return True
    need = {"dd": "datadone_after_b", "match": "out_matched"}[flag]
    return r["rec"] is not None and r["rec"]["flags"][need]


def us(cycles):
    return cycles / CYCLES_PER_US


def format_line(name, rep, r):
    rec = r["rec"]
    parts = ["%-28s rep %3d  B=%-7s" % (name, rep, r["host"])]
    a = r.get("a")
    if a is not None:
        parts.append("A=%s A_ms=%.1f A->B_ms=%.1f" % (a["host"], a["a_ms"], a["a_to_b_ms"]))
    if r["data"] is not None and r["host"] != "marker":
        parts.append("data=%s" % r["data"].hex())
    parts.append("K4=%s" % r["k4"])
    if r["k4_bytes"] is not None:
        parts.append("K4bytes=%s" % r["k4_bytes"].hex())
    if r["interfered"]:
        parts.append("INTERFERED")
    if rec is None:
        parts.append("record=unreadable")
        return "  ".join(parts)
    flags = rec["flags"]
    parts.append("dev=%s" % rec["outcome"])
    parts.append("DATADONE settle/atB/afterB=%d/%d/%d" % (
        flags["datadone_at_settle"], flags["datadone_at_b"], flags["datadone_after_b"]))
    if flags["datadone_after_b"]:
        parts.append("DATADONE@%.1fus" % us(rec["datadone_cycles"]))
    if rec["k1_iterations"]:
        parts.append("iter=%d cyc/iter=%.2f" % (
            rec["k1_iterations"], rec["k1_cycles"] / rec["k1_iterations"]))
    if rec["seen_delay_cycles"]:
        parts.append("write->seen=%dcyc" % rec["seen_delay_cycles"])
    for flag in ("stall_written", "seen_at_guard", "setup_during_dma", "stall_during_dma",
                 "b_before_task", "stall_skipped", "out_matched", "status_after_datadone"):
        if flags[flag]:
            parts.append(flag)
    if rec["task_to_stall_cycles"]:
        parts.append("task->STALL=%dcyc" % rec["task_to_stall_cycles"])
    if rec["a_to_task_cycles"]:
        parts.append("A->task=%.1fms" % (us(rec["a_to_task_cycles"]) / 1000))
    if a is not None and "timing_ok" in a:
        parts.append("timeout->task>=%.1fms task->B=%.1fms %s" % (
            a["timeout_to_task_ms_min"], a["task_to_b_ms"], "timing-ok" if a["timing_ok"] else "TIMING-MISS"))
    if rec["stale_to_b_cycles"]:
        parts.append("stale->B=%.0fus" % us(rec["stale_to_b_cycles"]))
    if rec["setup_to_stall_cycles"]:
        parts.append("SETUP->STALL=%dcyc" % rec["setup_to_stall_cycles"])
    if rec["endepin_cycles"]:
        parts.append("ENDEPIN=%dcyc" % rec["endepin_cycles"])
    parts.append("window=%.0fus%s" % (us(rec["window_cycles"]), "(setup)" if flags["window_ended_by_setup"] else ""))
    return "  ".join(parts)


def tally(values):
    counts = {}
    for v in values:
        counts[v] = counts.get(v, 0) + 1
    return ", ".join("%s %d" % (k, counts[k]) for k in sorted(counts))


def spread(values, fmt="%.0f"):
    if not values:
        return "-"
    return ("min " + fmt + " / median " + fmt + " / max " + fmt) % (
        min(values), statistics.median(values), max(values))


def summarize(name, results):
    recs = [r["rec"] for r in results if r["rec"] is not None]
    print("\n== %s: %d repetitions" % (name, len(results)))
    print("  host B outcome       %s" % tally(r["host"] for r in results))
    print("  K4                   %s" % tally(r["k4"] for r in results))
    print("  interfered           %d" % sum(r["interfered"] for r in results))
    print("  device outcome       %s" % tally(rec["outcome"] for rec in recs))
    for flag in ("datadone_at_settle", "datadone_at_b", "datadone_after_b"):
        print("  %-20s %d of %d" % (flag, sum(rec["flags"][flag] for rec in recs), len(recs)))
    by_outcome = {}
    for r in results:
        if r["rec"] is not None:
            by_outcome.setdefault(r["host"], []).append(r["rec"]["flags"]["datadone_after_b"])
    for outcome in sorted(by_outcome):
        flags = by_outcome[outcome]
        print("    B=%-8s with DATADONE after B: %d of %d" % (outcome, sum(flags), len(flags)))
    k1 = [rec for rec in recs if rec["k1_iterations"]]
    if k1:
        print("  iterations           %s" % spread([rec["k1_iterations"] for rec in k1]))
        print("  cycles/iteration     %s" % spread(
            [rec["k1_cycles"] / rec["k1_iterations"] for rec in k1], "%.2f"))
    stall = [rec["setup_to_stall_cycles"] for rec in recs if rec["setup_to_stall_cycles"]]
    if stall:
        print("  SETUP->STALL cycles  %s" % spread(stall))
    endepin = [rec["endepin_cycles"] for rec in recs if rec["endepin_cycles"]]
    if endepin:
        print("  ENDEPIN[0] cycles    %s" % spread(endepin))
    stale = [us(rec["stale_to_b_cycles"]) for rec in recs if rec["stale_to_b_cycles"]]
    if stale:
        print("  stale task -> B us   %s" % spread(stale))
    seen_delay = [rec["seen_delay_cycles"] for rec in recs if rec["seen_delay_cycles"]]
    if seen_delay:
        print("  write -> seen cycles %s" % spread(seen_delay))
    task_to_stall = [rec["task_to_stall_cycles"] for rec in recs if rec["task_to_stall_cycles"]]
    if task_to_stall:
        print("  task -> STALL cycles %s" % spread(task_to_stall))
    for flag in ("stall_written", "seen_at_guard", "setup_during_dma", "b_before_task",
                 "stall_skipped", "out_matched", "status_after_datadone"):
        n = sum(rec["flags"][flag] for rec in recs)
        if n:
            print("  %-20s %d of %d" % (flag, n, len(recs)))


def ok_count(results):
    return sum(r["host"] == "ok" for r in results)


def final_line(name, results):
    """One line per CF, D, DI, DMA, SA or C0e case for the end of the run; None for others."""
    token = name.split()[0]
    valid = [r for r in results if not r["interfered"] and r["rec"] is not None]
    recs = [r["rec"] for r in valid]
    head = "%-8s %3d valid of %3d  B: %s" % (token, len(valid), len(results), tally(r["host"] for r in valid) or "-")
    if token.startswith("CF"):
        stalled = [rec for rec in recs if rec["flags"]["stall_written"]]
        guard = [r for r in valid if r["rec"]["flags"]["seen_at_guard"]]
        max_delay = max((rec["seen_delay_cycles"] for rec in stalled), default=None)
        turn = [rec["k1_cycles"] / rec["k1_iterations"] for rec in recs if rec["k1_iterations"]]
        return "%s  STALL written %d  seen at guard %d (B=ok %d)  max write->visible %s  cyc/turn %s  B=ok %d (design holds only at 0)" % (
            head, len(stalled), len(guard), ok_count(guard),
            "-" if max_delay is None else "%d cyc (%.2f us)" % (max_delay, us(max_delay)),
            spread(turn, "%.0f"), ok_count(valid))
    if token.startswith("DMA"):
        during = [r for r in valid if r["rec"]["flags"]["setup_during_dma"]]
        after = [r for r in valid if not r["rec"]["flags"]["setup_during_dma"]]
        return "%s  seen during DMA %d (B: %s; DATADONE %d)  after END %d (B: %s; DATADONE %d)" % (
            head, len(during), tally(r["host"] for r in during) or "-",
            sum(r["rec"]["flags"]["datadone_after_b"] for r in during),
            len(after), tally(r["host"] for r in after) or "-",
            sum(r["rec"]["flags"]["datadone_after_b"] for r in after))
    if token.startswith("DI") or token.startswith("D"):
        return "%s  STALL written %d skipped %d  DATADONE after B %d  task->STALL cyc %s" % (
            head, sum(rec["flags"]["stall_written"] for rec in recs),
            sum(rec["flags"]["stall_skipped"] for rec in recs),
            sum(rec["flags"]["datadone_after_b"] for rec in recs),
            spread([rec["task_to_stall_cycles"] for rec in recs if rec["task_to_stall_cycles"]]))
    if token.startswith("SA"):
        timed = [r for r in valid if r["a"] is not None and r["a"].get("timing_ok")]
        return "%s  timing ok %d  B among those: %s  DATADONE %d  timeout->task ms %s  task->B ms %s" % (
            head, len(timed), tally(r["host"] for r in timed) or "-",
            sum(r["rec"]["flags"]["datadone_after_b"] for r in timed),
            spread([r["a"]["timeout_to_task_ms_min"] for r in timed], "%.1f"),
            spread([r["a"]["task_to_b_ms"] for r in timed], "%.1f"))
    if token == "C0e":
        return "%s  OUT data matched %d" % (head, sum(rec["flags"]["out_matched"] for rec in recs))
    return None


def positive_int(text):
    """An argparse type: an integer of at least 1."""
    value = int(text)
    if value < 1:
        raise argparse.ArgumentTypeError("must be at least 1, not %d" % value)
    return value


def main():
    parser = argparse.ArgumentParser(description=__doc__.split("\n")[0])
    parser.add_argument("--reps", type=positive_int, default=20, help="repetitions per case (default 20)")
    parser.add_argument("--cases", default="",
                        help="comma-separated case names (first word) or groups (%s) to run, e.g. K1,K3b "
                             "or controls,design2 (default all)" % ", ".join(sorted(GROUPS)))
    parser.add_argument("--timeout-ms", type=int, default=1000, help="timeout for ARM, K4 and RESULT")
    parser.add_argument("--b-timeout-ms", type=int, default=300,
                        help="timeout for B; above the device's 20 ms observation window")
    args = parser.parse_args()

    wanted = set()
    for c in args.cases.split(","):
        c = c.strip().lower()
        if c:
            wanted.update(GROUPS.get(c, [c]))
    cases = [c for c in CASES if not wanted or c[1].split()[0].lower() in wanted]
    if not cases:
        print("no case matches --cases %s" % args.cases, file=sys.stderr)
        return 2

    dev = find_device()
    if dev is None:
        print("device %04x:%04x serial %r not found" % (VENDOR_ID, PRODUCT_ID, SERIAL), file=sys.stderr)
        return 1

    ref_desc = get_device_descriptor(dev, args.timeout_ms)
    print("driver's device descriptor: %s" % ref_desc.hex())
    status = 0
    seq = 0
    finals = []
    # The firmware enters raw mode on the "raw" line that enter_raw_mode writes, before ENTER:
    # from there every way out sends LEAVE, so the driver serves the device again (raw mode
    # stalls string descriptors, which find_device needs). A LEAVE the driver gets is stalled.
    try:
        err = enter_raw_mode(dev, args.timeout_ms)
        if err:
            print(err, file=sys.stderr)
            return 1
        try:
            ping = bytes(dev.ctrl_transfer(VENDOR_IN, REQ_PING, 0, 0, 8, timeout=args.timeout_ms))
        except usb.core.USBError as e:
            print("device did not answer PING after ENTER: %s" % e, file=sys.stderr)
            return 1
        if ping != PING_REPLY:
            print("unexpected PING reply %s" % ping.hex(), file=sys.stderr)
            return 1
        try:
            raw_desc = get_device_descriptor(dev, args.timeout_ms)
        except usb.core.USBError as e:
            print("raw mode did not answer GET_DESCRIPTOR(device): %s" % e, file=sys.stderr)
            return 1
        if raw_desc != ref_desc:
            print("raw mode's device descriptor %s differs from the driver's; K4 would be meaningless"
                  % raw_desc.hex(), file=sys.stderr)
            return 1
        print("probe mode entered")

        for case_id, name, kind, delay_s, expected in cases:
            results = []
            for rep in range(args.reps):
                seq = (seq + 1) & 0xFFFF
                r = run_rep(dev, case_id, kind, delay_s, seq, ref_desc, args)
                results.append(r)
                print(format_line(name, rep, r), flush=True)
                if expected is not None and not r["interfered"] and not meets(expected, r):
                    print("  control expected B=%s" % expected)
                    status = 3
            # A control that every repetition's interference excluded has shown nothing.
            if expected is not None and all(r["interfered"] for r in results):
                print("control %s: no repetition escaped interference, so it was not observed" % name,
                      file=sys.stderr)
                status = 3
            summarize(name, results)
            line = final_line(name, results)
            if line is not None:
                finals.append(line)
    except K4Lost as e:
        print("\nFATAL: %s" % e, file=sys.stderr)
        return 1
    except usb.core.USBError as e:
        print("\nFATAL: ARM or RESULT failed after K4 was answered: %s" % e, file=sys.stderr)
        return 1
    finally:
        try:
            dev.ctrl_transfer(VENDOR_OUT, REQ_LEAVE, 0, 0, None, timeout=args.timeout_ms)
        except usb.core.USBError as e:
            print("LEAVE failed: %s" % e, file=sys.stderr)
    if finals:
        print("\n== Summary")
        for line in finals:
            print(line)
    if status == 3:
        print("\nA control gave an unexpected outcome or was not observed: the measurements above are"
              " in doubt.", file=sys.stderr)
    return status


if __name__ == "__main__":
    sys.exit(main())
