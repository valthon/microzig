from contextlib import ExitStack, redirect_stderr, redirect_stdout
from io import BytesIO, StringIO
import os
from pathlib import Path
import re
import signal
import struct
import tempfile
from types import SimpleNamespace
import unittest
from unittest.mock import patch

import microzig_802154 as sniffer


def block(kind, body):
    size = 12 + len(body)
    return struct.pack("<II", kind, size) + body + struct.pack("<I", size)


def comment(value):
    return (struct.pack("<HH", 1, len(value)) + value
            + b"\0" * (-len(value) % 4) + b"\0" * 4)


def section(capture_id):
    return block(0x0A0D0D0A, struct.pack("<IHHq", 0x1A2B3C4D, 1, 0, -1)
                 + comment(b"id=" + capture_id))


def report(tag, dropped=0):
    line = (f"{tag} channel=15 received=4 dropped={dropped} overruns=0 aborted=0 faults=0")
    return block(5, struct.pack("<III", 0, 0, 0) + comment(line.encode("ascii")))


INTERFACE = block(1, struct.pack("<HHI", 283, 0, 65535))
PACKET = block(6, struct.pack("<IIIII", 0, 0, 42, 4, 4) + b"\0\0\x04\0")
ID = b"f0234567"
IDLE_ERROR = b"error start enable channel=15 received=0 dropped=0 overruns=0 aborted=0 faults=0\r\n"


class FakeDevice:
    def __init__(self, behavior="capture", final_packet=b""):
        self.behavior = behavior
        self.final_packet = final_packet
        self.stop_report = report("ok stop", 4)
        self.read_limit = 13
        self.commands = []
        self.buffer = bytearray()
        self.capture_bytes = b""  # What Wireshark gets.
        self.file_bytes = b""  # What a file gets.
        self.closed = False
        self.on_idle = lambda: None

    def __enter__(self):
        return self

    def __exit__(self, *_):
        self.closed = True

    @property
    def in_waiting(self):
        return len(self.buffer)

    def read(self, size):
        if not self.buffer:
            if self.behavior == "unplug":
                raise OSError("USB device unplugged")
            self.on_idle()
        size = min(size, self.read_limit)
        data = bytes(self.buffer[:size])
        del self.buffer[:size]
        return data

    def write(self, data):
        command = data.decode("ascii").strip()
        self.commands.append(command)
        if command.startswith("start"):
            capture_id = re.search(rb"\bid=([0-9a-f]+)\b", data)[1]
            if self.behavior == "reject":
                self.buffer.extend(IDLE_ERROR)
            elif self.behavior != "silent":
                shb = section(capture_id)
                stale = section(b"00000000") + INTERFACE + PACKET[:12]
                self.capture_bytes = shb + INTERFACE + PACKET
                self.file_bytes = (shb + INTERFACE + report("ok start") + PACKET
                                   + report("stats", 2) * 2)
                self.buffer.extend(stale + self.file_bytes)
                if self.behavior == "fault":
                    self.buffer.extend(report("error capture fault"))
        elif command.startswith("tune"):
            if self.behavior != "silent-tune":
                self.buffer.extend(report("ok tune"))
        elif command == "stop":
            self.buffer.extend(self.final_packet + self.stop_report)
            self.file_bytes += self.final_packet + self.stop_report
        return len(data)


class RecordingSink(BytesIO):
    def check_connected(self):
        pass


class PcapStreamTest(unittest.TestCase):
    def test_resync_with_split_marker_and_truncated_old_section(self):
        stream = sniffer.PcapStream(ID.decode("ascii"))
        stale = section(b"deadbeef") + INTERFACE
        incomplete = section(b"00000000")[:12]
        incomplete = incomplete[:4] + struct.pack("<I", 4096) + incomplete[8:]
        wire = b"garbage" + stale + IDLE_ERROR + incomplete + section(ID) + INTERFACE + PACKET
        wire += PACKET[:17]
        blocks = []
        for byte in wire:
            blocks.extend(stream.feed(bytes([byte])))
        self.assertEqual([data for _, data in blocks], [section(ID), INTERFACE, PACKET])

    def test_checks_both_block_lengths(self):
        stream = sniffer.PcapStream(ID.decode("ascii"))
        self.assertEqual(len(list(stream.feed(section(ID)))), 1)
        with self.assertRaisesRegex(sniffer.CaptureError, "Mismatched"):
            list(stream.feed(PACKET[:-4] + b"\0" * 4))

    def test_rejects_unbounded_length_after_sync(self):
        stream = sniffer.PcapStream(ID.decode("ascii"))
        list(stream.feed(section(ID)))
        with self.assertRaisesRegex(sniffer.CaptureError, "Invalid"):
            list(stream.feed(struct.pack("<II", 6, 2**30)))


class ExtcapTest(unittest.TestCase):
    def run_cli(self, args, backend):
        stdout, stderr = StringIO(), StringIO()
        with backend, redirect_stdout(stdout), redirect_stderr(stderr):
            code = sniffer.main(args)
        return code, stdout.getvalue(), stderr.getvalue()

    @staticmethod
    def interrupt():
        # Use the installed handler without sending a platform-specific signal.
        signal.getsignal(signal.SIGINT)(signal.SIGINT, None)

    def test_metadata_queries(self):
        ports = [
            SimpleNamespace(device=name, vid=0x1209, pid=pid, serial_number=serial)
            for name, pid, serial in (
                ("COM1", 1, "MZ154"), ("COM2", 1, "MZ154"),
                ("COM3", 2, "MZ154"), ("COM4", 1, "other")
            )
        ]
        with patch.object(sniffer, "load_serial", return_value=(self.fail, lambda: ports)):
            stdout = StringIO()
            with redirect_stdout(stdout):
                self.assertEqual(sniffer.main(["--extcap-interfaces", "--extcap-version=5.0"]), 0)
                self.assertEqual(sniffer.main(["--extcap-dlts", "--extcap-interface=anything"]), 0)
                self.assertEqual(sniffer.main(["--extcap-config", "--extcap-interface=anything"]), 0)
        result = stdout.getvalue()
        self.assertEqual(result.count("\ninterface "), 2)
        for expected in ("COM1", "COM2", "{control=3}", "{number=283}", "{role=logger}",
                         "{role=restore}", "{validation=^", "{call=--channels}", "{call=--dwell}", "{call=--bad-fcs}"):
            self.assertIn(expected, result)

    def test_missing_pyserial_hint(self):
        with patch.dict("sys.modules", {"serial": None}):
            output = StringIO()
            with redirect_stdout(output):
                self.assertEqual(sniffer.main(["--extcap-interfaces"]), 0)
            self.assertIn("interface {value=", output.getvalue())
            self.assertIn("pip install pyserial", output.getvalue())

    def test_device_vanished_before_capture_opens(self):
        backend = patch.object(sniffer, "load_serial", return_value=(self.fail, lambda: []))
        rc, _, error = self.run_cli(
            ["--capture", "--fifo", "unused", "--extcap-interface", "microzig-802154:COM9"],
            backend,
        )
        self.assertEqual(rc, 1)
        self.assertIn("no longer attached", error)

    def test_channel_validation(self):
        self.assertEqual(sniffer.channel_list(" 11,15,20-22\n"), "11,15,20,21,22")
        self.assertEqual(sniffer.channel_list("13,11-13,26-26"), "13,11,12,26")
        for low in range(100):
            for high in range(100):
                value = f"{low}-{high}"
                if 11 <= low <= high <= 26:
                    sniffer.channel_list(value)
                else:
                    self.assertRaises(ValueError, sniffer.channel_list, value)
        for value in ("", " ", "10", "27", "99", "15,", ",15", "15,,16", "15-", "15 16",
                      "15\nstop", "１５"):
            with self.subTest(value=value), self.assertRaises(ValueError):
                sniffer.channel_list(value)

    def test_standalone_capture_to_real_file(self):
        device = FakeDevice()
        connected = SimpleNamespace(device="COM9", vid=0x1209, pid=1, serial_number="MZ154")
        device.stop_report = report("stats", 3) + device.stop_report
        device.on_idle = self.interrupt
        with tempfile.TemporaryDirectory() as directory:
            output = Path(directory) / "test.pcapng"
            with patch.object(sniffer, "load_serial") as load:
                load.return_value = (lambda port, **_: device, lambda: [connected])
                stderr = StringIO()
                with redirect_stderr(stderr):
                    self.assertEqual(sniffer.main(["--output", str(output), "--bad-fcs"]), 0)
            self.assertEqual(output.read_bytes(), device.file_bytes)
        self.assertEqual(len(device.commands), 2)
        self.assertRegex(device.commands[0],
                         r"^start channels=15 dwell=100 id=[0-9a-f]{8} time=[0-9]+ fcs=all$")
        self.assertEqual(device.commands[-1], "stop")
        self.assertTrue(device.closed)
        self.assertRegex(stderr.getvalue(), r"stats .*dropped=3")
        self.assertRegex(stderr.getvalue(), r"ok stop .*dropped=4")

    def test_standalone_rejected_or_unacknowledged_stop_is_an_error(self):
        for stop_report, message in (
            (report("error stop busy"), "error stop busy"),
            (b"", "timed out waiting for stop reply"),
        ):
            with self.subTest(message=message), tempfile.TemporaryDirectory() as directory:
                device = FakeDevice()
                device.stop_report = stop_report
                clock = [0]

                def on_idle():
                    self.interrupt()
                    clock[0] += 1

                device.on_idle = on_idle
                output = Path(directory) / "test.pcapng"
                backend = patch.object(sniffer, "load_serial",
                                       return_value=(lambda *_, **kw: device, self.fail))
                with patch.object(sniffer.time, "monotonic", side_effect=lambda: clock[0]):
                    rc, _, error = self.run_cli(["--output", str(output), "--port", "COM9"], backend)
                self.assertEqual(rc, 1)
                self.assertIn(message, error)
                self.assertEqual(device.commands[-1:], ["stop"])
                self.assertTrue(device.closed)

    def test_extcap_capture_with_toolbar_retune_and_quit(self):
        device = FakeDevice(final_packet=PACKET)
        data = RecordingSink()
        log = BytesIO()
        startup = (b"T\0\0\x04\0\x01" + b"12"  # An earlier edit precedes Initialized.
                   + b"T\0\0\x02\0\0")

        def read_control():
            nonlocal startup
            if startup:
                chunk, startup = startup[:5], startup[5:]
                return chunk
            if not device.commands:
                return b""
            if "tune channels=20,21,22 dwell=100" not in device.commands:
                return b"T\0\0\x09\0\x01" + b" 20-22 "
            if not device.buffer:
                return b"Q\0\0\0"
            return b""

        source = SimpleNamespace(read=read_control)
        connected = SimpleNamespace(device="COM9", vid=0x1209, pid=1, serial_number="MZ154")
        with patch.object(sniffer, "load_serial", return_value=(lambda *_, **kw: device,
                                                                lambda: [connected])), \
             patch.object(sniffer, "open_pipes", return_value={"data": data, "input": source,
                                                               "log": log}):
            rc = sniffer.main(["--capture", "--extcap-interface", "microzig-802154:COM9",
                               "--fifo", "data", "--extcap-control-in", "in",
                               "--extcap-control-out", "out"])
        self.assertEqual(rc, 0)
        self.assertEqual(data.getvalue(), device.capture_bytes + PACKET)
        self.assertEqual(log.getvalue().count(b"stats channel=15"), 2)  # Log and status bar.
        # Wireshark forgets an edit when a different one comes back.
        self.assertEqual(self.channel_sets(log), [])
        self.assertRegex(device.commands[0], "^start channels=12 ")
        self.assertIn(b"ok stop channel=15 received=4 dropped=4", log.getvalue())
        self.assertEqual(device.commands[1:], ["tune channels=20,21,22 dwell=100", "stop"])
        self.assertTrue(device.closed)

    @staticmethod
    def channel_sets(log):
        wire, sets = log.getvalue(), []
        while wire:
            size = int.from_bytes(wire[1:4], "big")
            if wire[4:6] == bytes((sniffer.CHANNEL_CONTROL, sniffer.SET)):
                sets.append(wire[6:4 + size])
            wire = wire[4 + size:]
        return sets

    def run_toolbar(self, device, read):
        log = BytesIO()
        args = SimpleNamespace(channels="15", dwell=100, bad_fcs=False, fifo=None)
        toolbar = sniffer.Toolbar(SimpleNamespace(read=read), log)
        with redirect_stderr(StringIO()):
            sniffer.capture(device, BytesIO(), toolbar, args, lambda: False)
        self.log = log.getvalue()
        return self.channel_sets(log)

    def test_edits_while_a_tune_is_in_flight(self):
        for later, after_reply, sets, tunes in (
            # Typed in flight but read after the reply, which must not set 20 over it.
            (b"T\0\0\x04\0\x0125", True, [b"15"], ["20", "25"]),
            # Rejected: back to the 20 in flight.
            (b"T\0\0\x04\0\x0199", False, [b"15", b"20"], ["20"]),
            # Cleared: back to the options.
            (b"T\0\0\x02\0\x01", True, [b"15", b"15"], ["20", "15"]),
            # Rejected, but already replaced by 25 in the toolbar.
            (b"T\0\0\x04\0\x0199" + b"T\0\0\x04\0\x0125", False, [b"15"], ["20", "25"]),
        ):
            with self.subTest(later=later):
                device = FakeDevice()
                messages = [b"T\0\0\x02\0\0", b"T\0\0\x04\0\x0120", later]

                def read():
                    in_flight = any(c.startswith("tune") for c in device.commands)
                    due = in_flight and not (after_reply and device.buffer)
                    if len(messages) > 1 or (messages and due):
                        return messages.pop(0)
                    done = not device.buffer and len(device.commands) > len(tunes)
                    return b"Q\0\0\0" if done else b""

                self.assertEqual(self.run_toolbar(device, read), sets)
                self.assertEqual(device.commands[1:],
                                 [f"tune channels={c} dwell=100" for c in tunes] + ["stop"])

    def test_start_waits_for_the_toolbar_but_not_forever(self):
        for messages, ready, channels, sets in (
            ([b"", b"", b"T\0\0\x04\0\x0112", b"", b"T\0\0\x02\0\0"], True, "12", []),
            ([b"", b"T\0\0\x02\0\0"], True, "15", [b"15"]),
            ([], False, "15", []),
        ):
            with self.subTest(channels=channels, ready=ready):
                device = FakeDevice()
                pending = iter(messages)
                clock = [0]

                def read():
                    return b"Q\0\0\0" if device.commands else next(pending, b"")

                def sleep(seconds):
                    clock[0] += seconds

                with patch.object(sniffer.time, "monotonic", side_effect=lambda: clock[0]), \
                     patch.object(sniffer.time, "sleep", side_effect=sleep):
                    self.assertEqual(self.run_toolbar(device, read), sets)
                self.assertRegex(device.commands[0], f"^start channels={channels} ")
                self.assertEqual(device.commands[1:], ["stop"])
                if not ready:
                    self.assertAlmostEqual(clock[0], sniffer.TOOLBAR_TIMEOUT, delta=0.1)

    def test_repeated_edit_after_start_does_not_mix_channels(self):
        for edit, reported in ((b"12", True), (b" 15", False)):
            for split in (False, True):
                with self.subTest(edit=edit, split=split):
                    device = FakeDevice()
                    repeated, ready = bytes((ord("T"), 0, 0, 2 + len(edit), 0, 1)) + edit, b"T\0\0\x02\0\0"
                    messages = [repeated, ready] if split else [repeated + ready]
                    messages.append(b"T\0\0\x04\0\x0120")  # The user's own edit still tunes.

                    def read():
                        if not device.commands or device.buffer:
                            return b""  # Until the packets on channel 15 are out.
                        return messages.pop(0) if messages else (
                            b"Q\0\0\0" if len(device.commands) > 1 else b"")

                    with patch.object(sniffer, "TOOLBAR_TIMEOUT", 0):
                        sets = self.run_toolbar(device, read)
                    # Nothing that would make Wireshark forget the edit.
                    self.assertLessEqual(set(sets), {edit})
                    self.assertRegex(device.commands[0], "^start channels=15 ")
                    self.assertEqual(device.commands[1:], ["tune channels=20 dwell=100", "stop"])
                    self.assertEqual(b"Capturing on 15. The toolbar's 12 came too late" in self.log, reported)

    def test_late_repeated_edit_is_repeated_to_the_next_capture(self):
        saved = b"12"
        for late, channels in ((True, "15"), (False, "12")):
            device = FakeDevice()
            repeated = b"T\0\0\x04\0\x01" + saved if saved else b""
            messages = [repeated + b"T\0\0\x02\0\0"]

            def read():
                if messages:
                    return b"" if late and not device.commands else messages.pop()
                return b"Q\0\0\0" if device.commands else b""

            with patch.object(sniffer, "TOOLBAR_TIMEOUT", 0 if late else 1):
                sets = self.run_toolbar(device, read)
            if any(value != saved for value in sets):
                saved = None  # As Wireshark does.
            self.assertRegex(device.commands[0], f"^start channels={channels} ")

    def test_new_edit_read_with_a_late_repeated_one(self):
        device = FakeDevice()
        messages = [b"T\0\0\x04\0\x0112" + b"T\0\0\x02\0\0" + b"T\0\0\x04\0\x0120"]

        def read():
            if not device.commands or device.buffer:
                return b""
            return messages.pop() if messages else b"Q\0\0\0" if device.commands[1:] else b""

        with patch.object(sniffer, "TOOLBAR_TIMEOUT", 0):
            self.assertEqual(self.run_toolbar(device, read), [])  # Wireshark already shows 20.
        self.assertEqual(device.commands[1:], ["tune channels=20 dwell=100", "stop"])

    def test_quit_before_the_toolbar_is_ready_starts_nothing(self):
        device = FakeDevice()
        with self.assertRaises(sniffer.PipeClosed):
            self.run_toolbar(device, lambda: b"Q\0\0\0")
        self.assertEqual(device.commands, [])

    def test_failures_attempt_stop(self):
        cases = (
            ("silent", "waiting for start reply"),
            ("capture", "stopped sending periodic statistics"),
            ("reject", "timed out waiting for start reply.*untagged startup error.*"
                       "error start enable"),
            ("unplug", "USB device unplugged"),
            ("fault", "error capture fault"),
        )
        for behavior, error in cases:
            with self.subTest(behavior=behavior):
                device = FakeDevice(behavior)
                # Advance time only on empty reads, after all fragments have arrived.
                clock = [0]
                device.on_idle = lambda: clock.__setitem__(0, clock[0] + 6)
                args = SimpleNamespace(channels="15", dwell=100, bad_fcs=False, fifo=None)
                with patch.object(sniffer.time, "monotonic", side_effect=lambda: clock[0]), \
                     redirect_stderr(StringIO()), self.assertRaisesRegex(
                         (sniffer.CaptureError, OSError), error
                     ):
                    sniffer.capture(device, BytesIO(), sniffer.Toolbar(None, None), args,
                                    lambda: False)
                self.assertEqual(device.commands[-1], "stop")

    def test_startup_times_out_on_endless_foreign_input(self):
        device = FakeDevice("silent")
        clock = [0]

        def read(size):
            clock[0] += 1
            return b"telemetry\r\n"

        device.read = read
        device.buffer.extend(b"telemetry")
        args = SimpleNamespace(channels="15", dwell=100, bad_fcs=False, fifo=None)
        with patch.object(sniffer.time, "monotonic", side_effect=lambda: clock[0]), \
             redirect_stderr(StringIO()), \
             self.assertRaisesRegex(sniffer.CaptureError, "timed out waiting for start reply"):
            sniffer.capture(device, BytesIO(), sniffer.Toolbar(None, None), args, lambda: False)

    def test_startup_timeout_reports_latest_untagged_error_as_an_observation(self):
        device = FakeDevice("silent")
        device.read_limit = 4096
        device.buffer.extend(IDLE_ERROR + IDLE_ERROR.replace(b"enable", b"channel"))
        clock = [0]
        device.on_idle = lambda: clock.__setitem__(0, 6)
        args = SimpleNamespace(channels="15", dwell=100, bad_fcs=False, fifo=None)
        with patch.object(sniffer.time, "monotonic", side_effect=lambda: clock[0]), \
             redirect_stderr(StringIO()), \
             self.assertRaisesRegex(sniffer.CaptureError,
                                    "timed out waiting for start reply.*"
                                    "untagged startup error.*error start channel"):
            sniffer.capture(device, BytesIO(), sniffer.Toolbar(None, None), args, lambda: False)

    def test_serial_write_failure_recovers_stop_line_after_short_cleanup_write(self):
        for command in ("start", "tune", "stop", "start with exception"):
            with self.subTest(command=command), redirect_stderr(StringIO()):
                device = FakeDevice()
                accept_command = device.write
                wire = bytearray()
                lines = []
                failed = False
                empty_cleanup = False
                short_cleanup = False

                def write(data):
                    nonlocal failed, empty_cleanup, short_cleanup
                    fail_now = not failed and data.startswith(command.split()[0].encode() + b" ")
                    fail_now |= not failed and command == "stop" and data == b"stop\n"
                    sent = len(data)
                    if fail_now:
                        failed = True
                        sent = 2
                    elif failed and not empty_cleanup:
                        empty_cleanup = True
                        return 0
                    elif failed and not short_cleanup:
                        short_cleanup = True
                        sent = 3
                    wire.extend(data[:sent])
                    while b"\n" in wire:
                        line, rest = wire.split(b"\n", 1)
                        wire[:] = rest
                        lines.append(bytes(line))
                        if line:
                            accept_command(bytes(line) + b"\n")
                    if fail_now and command == "start with exception":
                        raise OSError("write timed out")
                    return sent

                device.write = write
                messages = iter([b"T\0\0\x02\0\0", b"T\0\0\x04\0\x0120"])
                source = None
                if command == "tune":
                    source = SimpleNamespace(read=lambda: next(messages, b""))
                args = SimpleNamespace(channels="15", dwell=100, bad_fcs=False, fifo=None)
                with self.assertRaisesRegex((sniffer.CaptureError, OSError), "Incomplete|timed out"):
                    sniffer.capture(device, BytesIO(), sniffer.Toolbar(source, None), args,
                                    lambda: command == "stop" and not device.buffer)
                self.assertTrue(short_cleanup)
                self.assertEqual(lines[-2:], [command[:2].encode(), b"stop"])
                self.assertEqual(wire, b"")

    def test_short_final_file_write_completes_or_fails(self):
        for stall in (False, True):
            with self.subTest(stall=stall), redirect_stderr(StringIO()):
                device = FakeDevice(final_packet=PACKET)
                sink = BytesIO()

                def write(data):
                    offset = sink.tell() - len(device.capture_bytes)
                    if stall and offset >= 5:
                        return 0
                    return sink.write(data[:5])

                args = SimpleNamespace(channels="15", dwell=100, bad_fcs=False, fifo=None)
                output = SimpleNamespace(write=write)
                toolbar = sniffer.Toolbar(None, None)
                interrupted = lambda: not device.buffer
                if stall:
                    with self.assertRaisesRegex(sniffer.CaptureError, "Could not complete pcapng"):
                        sniffer.capture(device, output, toolbar, args, interrupted)
                else:
                    sniffer.capture(device, output, toolbar, args, interrupted)
                    self.assertEqual(sink.getvalue(), device.file_bytes)
                self.assertEqual(device.commands.count("stop"), 1)

    def test_reader_closes_while_radio_is_quiet(self):
        device = FakeDevice()
        sink = RecordingSink()

        def check():
            if not device.buffer:
                raise sniffer.PipeClosed

        sink.check_connected = check
        args = SimpleNamespace(channels="15", dwell=100, bad_fcs=False, fifo="data")
        with redirect_stderr(StringIO()):
            sniffer.capture(device, sink, sniffer.Toolbar(None, None), args, lambda: False)
        self.assertEqual(sink.getvalue(), device.capture_bytes)
        self.assertEqual(device.commands[-1], "stop")

    def test_tune_reply_timeout_does_not_send_queued_tune(self):
        device = FakeDevice("silent-tune")
        clock = [0]
        messages = iter([b"T\0\0\x02\0\0",
                         b"T\0\0\x04\0\x0120" + b"T\0\0\x04\0\x0124"])
        source = SimpleNamespace(read=lambda: next(messages, b""))

        def on_idle():
            device.buffer.extend(report("stats"))
            clock[0] += 2

        device.on_idle = on_idle
        args = SimpleNamespace(channels="15", dwell=100, bad_fcs=False, fifo=None)
        with patch.object(sniffer.time, "monotonic", side_effect=lambda: clock[0]), \
             redirect_stderr(StringIO()), self.assertRaisesRegex(sniffer.CaptureError, "tune reply"):
            sniffer.capture(device, BytesIO(), sniffer.Toolbar(source, None), args, lambda: False)
        self.assertEqual(device.commands[1:], ["tune channels=24 dwell=100", "stop"])


class PipeTest(unittest.TestCase):
    @unittest.skipUnless(os.name == "posix", "POSIX FIFOs")
    def test_real_fifo_delivery_and_read_disconnect(self):
        with tempfile.TemporaryDirectory() as directory, ExitStack() as stack:
            path = Path(directory) / "capture.fifo"
            os.mkfifo(path)
            reader = sniffer.PosixPipe(path, reading=True)
            self.assertEqual(reader.read(), b"")
            args = SimpleNamespace(fifo=path, extcap_control_out=None, extcap_control_in=None)
            try:
                sink = sniffer.open_pipes(stack, args, lambda: False)["data"]
                self.assertEqual(reader.read(), b"")
                sink.write(PACKET)
                self.assertEqual(reader.read(), PACKET)
                sink.check_connected()
            finally:
                reader.close()
            with self.assertRaises(sniffer.PipeClosed):
                sink.check_connected()

    @unittest.skipUnless(os.name == "posix", "POSIX FIFOs")
    def test_real_fifo_full_at_disconnect(self):
        with tempfile.TemporaryDirectory() as directory:
            path = Path(directory) / "capture.fifo"
            os.mkfifo(path)
            reader = sniffer.PosixPipe(path, reading=True)
            writer = sniffer.PosixPipe(path, reading=False)
            try:
                while writer.write_some(b"x" * 4096):
                    pass
                writer.check_connected()
                reader.close()
                with self.assertRaises(sniffer.PipeClosed):
                    writer.check_connected()
            finally:
                writer.close()

    @unittest.skipUnless(os.name == "nt", "Windows named pipes")
    def test_windows_pipe_delivery_and_disconnect(self):
        import ctypes
        from ctypes import wintypes as win
        import msvcrt
        from uuid import uuid4

        kernel = ctypes.WinDLL("kernel32", use_last_error=True)
        create = kernel.CreateNamedPipeW
        create.argtypes = (win.LPCWSTR, win.DWORD, win.DWORD, win.DWORD, win.DWORD,
                           win.DWORD, win.DWORD, ctypes.c_void_p)
        create.restype = win.HANDLE
        path = r"\\.\pipe\microzig-test-" + str(uuid4())
        handle = create(path, 3, 1, 1, 4096, 4096, 0, None)  # Duplex byte pipe, PIPE_NOWAIT
        if handle == ctypes.c_void_p(-1).value:
            raise ctypes.WinError(ctypes.get_last_error())
        fd = msvcrt.open_osfhandle(handle, os.O_BINARY | os.O_RDWR)
        with ExitStack() as stack:
            args = SimpleNamespace(fifo=path, extcap_control_out=None, extcap_control_in=None)
            try:
                sink = sniffer.open_pipes(stack, args, lambda: False)["data"]
                sink.write(PACKET)
                self.assertEqual(os.read(fd, len(PACKET)), PACKET)
            finally:
                os.close(fd)
            with self.assertRaises(sniffer.PipeClosed):
                sink.check_connected()

    def test_writer_that_stops_reading_is_bounded(self):
        pipe = SimpleNamespace(write_some=lambda data: 0)
        with patch.object(sniffer.time, "monotonic", side_effect=[0, 3]), \
             self.assertRaisesRegex(sniffer.CaptureError, "stopped reading"):
            sniffer.PipeWriter(pipe).write(b"capture")


if __name__ == "__main__":
    unittest.main()
