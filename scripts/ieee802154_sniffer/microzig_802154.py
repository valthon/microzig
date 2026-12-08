#!/usr/bin/env python3
"""Capture the MicroZig IEEE 802.15.4 sniffer's USB CDC stream."""

import argparse
from contextlib import ExitStack
import errno
import os
import re
import secrets
import signal
import struct
import sys
import time
from urllib.parse import quote


USB_IDENTITY = (0x1209, 0x0001, "MZ154")
MISSING_SERIAL = ("Install pyserial (python3 -m pip install pyserial or "
                  "py -3 -m pip install pyserial on Windows)")
INTERFACE_PREFIX = "microzig-802154:"
DEFAULT_CHANNELS = "15"
DEFAULT_DWELL = 100
MAX_DWELL = 2**31 - 1
POLL_INTERVAL = 0.05
PIPE_CONNECT_TIMEOUT = 10
PIPE_WRITE_TIMEOUT = 2
TOOLBAR_TIMEOUT = 1  # TShark never initializes the toolbar.
REPLY_TIMEOUT = 5
STATS_TIMEOUT = 5
BACKLOG_GRACE = 10
MAX_BLOCK_SIZE = 4096  # The firmware emits single-frame blocks and short ASCII reports.
SHB = b"\x0a\x0d\x0d\x0a"
SECTION, IDB, ISB, EPB = 0x0A0D0D0A, 1, 5, 6
MIN_BLOCK_SIZE = {SECTION: 28, IDB: 20, ISB: 24, EPB: 32}
IDLE_START_ERROR = re.compile(
    rb"error start [!-~]+ channel=[0-9]+ received=[0-9]+"
    rb" dropped=[0-9]+ overruns=[0-9]+ aborted=[0-9]+ faults=[0-9]+\r\n"
)
COUNTERS = re.compile(r"\b(?:dropped|overruns|aborted|faults)=([0-9]+)")
# Wireshark checks its input against this too. Braces would end the extcap field.
CHANNEL_RANGES = "|".join(
    [f"1{n}(?:-(?:1[{n}-9]|2[0-6]))?" for n in range(1, 10)]
    + [f"2{n}(?:-2[{n}-6])?" for n in range(7)]
)
CHANNEL_PATTERN = re.compile(rf"^\s*(?:(?:{CHANNEL_RANGES})(?:,(?=[0-9])|\s*$))+$")
CHANNEL_CONTROL, LOG_CONTROL, RESTORE_CONTROL = range(3)
INITIALIZED, SET, ADD, STATUS = 0, 1, 2, 6


class CaptureError(Exception):
    pass


class PipeClosed(Exception):
    pass


def load_serial():
    try:
        from serial import Serial
        from serial.tools.list_ports import comports
    except ImportError:
        raise CaptureError(MISSING_SERIAL) from None
    return Serial, comports


def sniffer_ports(comports):
    return sorted({
        port.device for port in comports()
        if (port.vid, port.pid, port.serial_number) == USB_IDENTITY
    })


def interface_name(port):
    return INTERFACE_PREFIX + quote(port, safe="")


def list_interfaces():
    print("extcap {version=1.0}{display=MicroZig IEEE 802.15.4}")
    try:
        _, comports = load_serial()
    except CaptureError:
        # A displayable row keeps the installation hint visible in Wireshark.
        print("interface {value=microzig-802154-install}{display=" + MISSING_SERIAL + "}")
        return
    for port in sniffer_ports(comports):
        display_port = re.sub(r"[{}\r\n]", "_", port)
        print(f"interface {{value={interface_name(port)}}}{{control=3}}"
              f"{{display=MicroZig IEEE 802.15.4 ({display_port})}}")
    print(f"control {{number={CHANNEL_CONTROL}}}{{type=string}}{{display=Channels}}"
          f"{{tooltip=Channel list such as 11,15,20-22}}{{validation={CHANNEL_PATTERN.pattern}}}")
    print(f"control {{number={LOG_CONTROL}}}{{type=button}}{{role=logger}}{{display=Sniffer log}}")
    print(f"control {{number={RESTORE_CONTROL}}}{{type=button}}{{role=restore}}{{display=Reset}}"
          "{tooltip=Clear the log, and start the next capture on the channels in the options}")


def list_config():
    print("arg {number=0}{call=--channels}{display=Channels}{type=string}"
          f"{{default={DEFAULT_CHANNELS}}}{{tooltip=Channel list such as 11,15,20-22}}"
          f"{{validation={CHANNEL_PATTERN.pattern}}}")
    print("arg {number=1}{call=--dwell}{display=Dwell (ms)}{type=integer}"
          f"{{default={DEFAULT_DWELL}}}{{range=10,{MAX_DWELL}}}")
    print("arg {number=2}{call=--bad-fcs}{display=Include bad FCS}{type=boolflag}")


def channel_list(value):
    if not CHANNEL_PATTERN.fullmatch(value):
        raise ValueError("Use channels 11–26, for example 11,15,20-22")
    channels = {}  # Each channel once, in the order given.
    for part in value.strip().split(","):
        first, _, last = part.partition("-")
        channels.update(dict.fromkeys(range(int(first), int(last or first) + 1)))
    return ",".join(map(str, channels))


def comments(block, offset):
    """Read pcapng comment options starting after this block's fixed fields."""
    end = len(block) - 4
    while offset + 4 <= end:
        code, length = struct.unpack_from("<HH", block, offset)
        offset += 4
        padded = (length + 3) & ~3
        if code == 0 or offset + padded > end:
            return
        if code == 1:
            yield block[offset:offset + length]
        offset += padded


class PcapStream:
    def __init__(self, capture_id):
        self.expected = b"id=" + capture_id.encode("ascii")
        self.buffer = bytearray()
        self.synced = False
        self.untagged_start_error = None

    def seek_section(self):
        # A new section can begin inside the declared length of a cut-short
        # older section. Inspect every marker, even after an incomplete one.
        keep = max(0, len(self.buffer) - 256)  # Also retain split idle error lines.
        offset = self.buffer.find(SHB)
        while offset >= 0:
            if len(self.buffer) - offset < 12:
                keep = min(keep, offset)
            else:
                size, magic = struct.unpack_from("<II", self.buffer, offset + 4)
                if 28 <= size <= MAX_BLOCK_SIZE and size % 4 == 0 and magic == 0x1A2B3C4D:
                    if offset + size > len(self.buffer):
                        keep = min(keep, offset)
                    else:
                        block = self.buffer[offset:offset + size]
                        if (struct.unpack_from("<I", block, size - 4)[0] == size
                                and self.expected in comments(block, 24)):
                            del self.buffer[:offset]
                            self.synced = True
                            return
            offset = self.buffer.find(SHB, offset + 1)
        # Idle failures have no capture ID. Keep the last one for diagnostics
        # if the matching section and startup reply never arrive.
        for failure in IDLE_START_ERROR.finditer(self.buffer):
            self.untagged_start_error = failure[0].decode("ascii").strip()
        del self.buffer[:keep]

    def feed(self, chunk):
        self.buffer.extend(chunk)
        if not self.synced:
            self.seek_section()
            if not self.synced:
                return
        offset = 0
        while len(self.buffer) - offset >= 8:
            kind, size = struct.unpack_from("<II", self.buffer, offset)
            if size < MIN_BLOCK_SIZE.get(kind, 12) or size > MAX_BLOCK_SIZE or size % 4:
                raise CaptureError("Invalid pcapng block length")
            if len(self.buffer) - offset < size:
                break
            if struct.unpack_from("<I", self.buffer, offset + size - 4)[0] != size:
                raise CaptureError("Mismatched pcapng block lengths")
            yield kind, bytes(self.buffer[offset:offset + size])
            offset += size
        del self.buffer[:offset]


def control_message(number, command, payload):
    body = bytes((number, command)) + payload
    return b"T" + len(body).to_bytes(3, "big") + body


class Toolbar:
    def __init__(self, source, sink):
        self.source = source
        self.sink = sink
        self.ready = False
        self.buffer = bytearray()

    def read(self):
        if self.source is None:
            return
        self.buffer.extend(self.source.read())
        while len(self.buffer) >= 4:
            size = int.from_bytes(self.buffer[1:4], "big")
            if size > 65537:
                raise CaptureError("Invalid Wireshark control message length")
            if len(self.buffer) < 4 + size:
                return
            kind = self.buffer[0]
            body = bytes(self.buffer[4:4 + size])
            del self.buffer[:4 + size]
            if kind == ord("Q"):
                raise PipeClosed
            if kind == ord("T") and len(body) >= 2:
                number, command = body[:2]
                if command == INITIALIZED:
                    self.ready = True
                    yield None
                elif number == CHANNEL_CONTROL and command == SET:
                    yield body[2:].decode("utf-8", errors="replace")

    def set_channels(self, channels):
        if self.ready and self.sink is not None:
            self.sink.write(control_message(CHANNEL_CONTROL, SET, channels.encode("utf-8")))

    def report(self, message):
        if self.ready and self.sink is not None:
            payload = message.encode("utf-8")
            try:
                self.sink.write(control_message(LOG_CONTROL, ADD, payload + b"\n"))
                self.sink.write(control_message(0, STATUS, payload))
            except (CaptureError, OSError, PipeClosed):
                self.sink = None
                print(message, file=sys.stderr)
                raise
        else:
            print(message, file=sys.stderr)


class PosixPipe:
    def __init__(self, path, reading):
        import stat

        self.path = path
        flags = os.O_RDONLY if reading else os.O_WRONLY
        self.fd = os.open(path, flags | os.O_NONBLOCK)
        if not stat.S_ISFIFO(os.fstat(self.fd).st_mode):
            self.close()
            raise CaptureError(f"Expected a FIFO at {path}")
        self.seen_writer = False

    def close(self):
        os.close(self.fd)

    def check_connected(self):
        # A quiet radio writes nothing that could fail, and Darwin's poll misses the
        # hangup. POSIX refuses a nonblocking open for writing without a reader.
        try:
            os.close(os.open(self.path, os.O_WRONLY | os.O_NONBLOCK))
        except OSError as error:
            if error.errno not in (errno.ENXIO, errno.ENOENT):
                raise
            raise PipeClosed from None

    def read(self):
        try:
            data = os.read(self.fd, 4096)
        except BlockingIOError:
            self.seen_writer = True
            return b""
        # A read FIFO can open before Wireshark connects its writer.
        if not data and self.seen_writer:
            raise PipeClosed
        self.seen_writer |= bool(data)
        return data

    def write_some(self, data):
        try:
            return os.write(self.fd, data)
        except BlockingIOError:
            return 0
        except BrokenPipeError:
            raise PipeClosed from None


class WindowsPipe:
    """Wireshark uses local duplex, byte-mode named pipes on Windows."""

    def __init__(self, path, reading):
        import ctypes
        from ctypes import wintypes as win

        self.ctypes = ctypes
        self.dword = win.DWORD
        kernel = ctypes.WinDLL("kernel32", use_last_error=True)

        def bind(name, result, *args):
            function = getattr(kernel, name)
            function.restype = result
            function.argtypes = args
            return function

        ptr = ctypes.c_void_p
        count_ptr = ctypes.POINTER(win.DWORD)
        self.close_handle = bind("CloseHandle", win.BOOL, win.HANDLE)
        create_file = bind("CreateFileW", win.HANDLE, win.LPCWSTR, win.DWORD, win.DWORD,
                           ptr, win.DWORD, win.DWORD, win.HANDLE)
        set_state = bind("SetNamedPipeHandleState", win.BOOL, win.HANDLE,
                         count_ptr, ptr, ptr)
        self.peek = bind("PeekNamedPipe", win.BOOL, win.HANDLE, ptr, win.DWORD,
                         ptr, count_ptr, ptr)
        self.read_file = bind("ReadFile", win.BOOL, win.HANDLE, ptr, win.DWORD, count_ptr, ptr)
        self.write_file = bind("WriteFile", win.BOOL, win.HANDLE, ptr, win.DWORD, count_ptr, ptr)
        generic_read, generic_write, write_attributes = 0x80000000, 0x40000000, 0x100
        access = generic_read | (write_attributes if reading else generic_write)
        self.handle = create_file(path, access, 0, None, 3, 0, None)  # OPEN_EXISTING
        if self.handle == ptr(-1).value:
            raise ctypes.WinError(ctypes.get_last_error())
        mode = win.DWORD(1)  # PIPE_NOWAIT | PIPE_READMODE_BYTE
        if not set_state(self.handle, ctypes.byref(mode), None, None):
            error = ctypes.WinError(ctypes.get_last_error())
            self.close()
            raise error

    def close(self):
        if not self.close_handle(self.handle):
            raise self.ctypes.WinError(self.ctypes.get_last_error())

    def check_connected(self):
        self.available()

    def available(self):
        available = self.dword()
        if not self.peek(self.handle, None, 0, None, self.ctypes.byref(available), None):
            self.raise_pipe_error(self.ctypes.get_last_error())
        return available.value

    def raise_pipe_error(self, code):
        if code in (109, 232, 233):  # BROKEN_PIPE, NO_DATA (closing), PIPE_NOT_CONNECTED
            raise PipeClosed
        raise self.ctypes.WinError(code)

    def read(self):
        available = self.available()
        if not available:
            return b""
        buf = self.ctypes.create_string_buffer(min(available, 4096))
        count = self.dword()
        if not self.read_file(self.handle, buf, len(buf), self.ctypes.byref(count), None):
            self.raise_pipe_error(self.ctypes.get_last_error())
        return buf.raw[:count.value]

    def write_some(self, data):
        count = self.dword()
        if not self.write_file(self.handle, data, len(data), self.ctypes.byref(count), None):
            self.raise_pipe_error(self.ctypes.get_last_error())
        return count.value


class PipeWriter:
    def __init__(self, pipe):
        self.pipe = pipe

    def check_connected(self):
        self.pipe.check_connected()

    def write(self, data):
        deadline = time.monotonic() + PIPE_WRITE_TIMEOUT
        while data:
            written = self.pipe.write_some(data)
            data = data[written:]
            if not data:
                return
            if time.monotonic() >= deadline:
                raise CaptureError("Wireshark pipe stopped reading")
            if not written:
                time.sleep(POLL_INTERVAL)


def open_pipes(stack, args, interrupted):
    endpoints = {}
    paths = {"input": args.extcap_control_in, "log": args.extcap_control_out, "data": args.fifo}
    paths = {name: path for name, path in paths.items() if path}
    deadline = time.monotonic() + PIPE_CONNECT_TIMEOUT
    while paths:
        if interrupted():
            raise PipeClosed
        for name, path in list(paths.items()):
            try:
                if os.name == "nt":
                    pipe = WindowsPipe(path, reading=name == "input")
                else:
                    pipe = PosixPipe(path, reading=name == "input")
            except OSError as error:
                # POSIX has no reader yet; Windows has no available pipe instance.
                if not (error.errno in (errno.ENXIO, errno.ENOENT)
                        or getattr(error, "winerror", None) in (2, 231)):
                    raise
            else:
                stack.callback(pipe.close)
                endpoints[name] = pipe if name == "input" else PipeWriter(pipe)
                del paths[name]
        if not paths:
            break
        if time.monotonic() >= deadline:
            raise CaptureError("Timed out connecting Wireshark pipes")
        time.sleep(POLL_INTERVAL)
    return endpoints


def write_pcapng_block(file, block):
    remaining = memoryview(block)
    while remaining:
        written = file.write(remaining)
        if written is None or not 0 < written <= len(remaining):
            raise CaptureError("Could not complete pcapng file block")
        remaining = remaining[written:]


def report_lines(block):
    for comment in comments(block, 20):
        yield comment.decode("ascii", errors="replace")


def capture(device, sink, toolbar, args, interrupted):
    capture_id = f"{secrets.randbits(31) | 0x80000000:08x}"
    stream = PcapStream(capture_id)
    channels = args.channels
    requested = None
    tuning = None
    losses = ("0",) * 4
    pending = None
    started = False
    late_edit = None
    quitting = False
    stop_sent = False
    serial_line_incomplete = False

    def read_toolbar():
        nonlocal requested, late_edit
        revert = False  # The toolbar shows something else than the channels in use.
        for selection in toolbar.read():
            if selection is None:
                # Wireshark first repeats an edit from before this capture.
                if late_edit is not None:
                    # It stays in the toolbar, so that Wireshark repeats it next time.
                    toolbar.report(f"Capturing on {channels}. The toolbar's {late_edit} came too"
                                   " late. Retype it to switch now.")
                elif requested is None and pending != "tune":
                    revert = True
                continue
            if not selection.strip():
                # Cleared by the user: back to the options, also for the next capture.
                requested = args.channels
                revert = True
                continue
            try:
                selected = channel_list(selection)
                if started and not toolbar.ready and selected != channel_list(channels):
                    # A repeated edit, too late: its frames would mix with the others unasked.
                    late_edit = selection.strip()
                    continue
                # Kept as typed, because Wireshark forgets an edit
                # when it is sent back any other text.
                requested = selection
                revert = False
            except ValueError as error:
                toolbar.report(str(error))
                revert = True
        if revert:
            toolbar.set_channels(requested or (tuning if pending == "tune" else channels))

    # A repeated edit arrives without waiting for the capture. Start on its channels.
    toolbar_deadline = time.monotonic() + TOOLBAR_TIMEOUT
    while toolbar.source is not None and not toolbar.ready:
        if interrupted():
            return
        read_toolbar()
        if toolbar.ready or time.monotonic() >= toolbar_deadline:
            break
        time.sleep(POLL_INTERVAL)
    if requested is not None:
        channels, requested = requested, None

    started = True
    pending = "start"
    reply_deadline = time.monotonic() + REPLY_TIMEOUT
    stats_deadline = time.monotonic() + STATS_TIMEOUT

    def send(command):
        nonlocal serial_line_incomplete
        data = (command + "\n").encode("ascii")
        serial_line_incomplete = True  # A write can raise after sending a prefix.
        if device.write(data) != len(data):
            raise CaptureError(f"Incomplete serial {command.split()[0]} command")
        serial_line_incomplete = False

    try:
        fcs = "all" if args.bad_fcs else "good"
        send(f"start channels={channel_list(channels)} dwell={args.dwell} id={capture_id}"
             f" time={time.time_ns() // 1000} fcs={fcs}")
        while True:
            if args.fifo and sink is not None:
                try:
                    sink.check_connected()
                except PipeClosed:
                    quitting = True
                    sink = None
            quitting = quitting or interrupted()
            if not quitting:
                try:
                    read_toolbar()
                except PipeClosed:
                    quitting = True

            now = time.monotonic()
            # A slow pipe write can outlast a deadline that queued input already meets.
            # Input before the section may come from another device.
            grace = BACKLOG_GRACE if stream.synced and device.in_waiting else 0
            if pending and now >= reply_deadline + grace:
                message = f"Sniffer timed out waiting for {pending} reply"
                if pending == "start" and not stream.synced and stream.untagged_start_error:
                    message += f". Last untagged startup error observed: {stream.untagged_start_error}"
                raise CaptureError(message)
            if not pending:
                if quitting:
                    pending = "stop"
                    send("stop")
                    stop_sent = True
                elif requested is not None:
                    tuning, requested = requested, None
                    if channel_list(tuning) == channel_list(channels):
                        channels = tuning  # As typed.
                    else:
                        pending = "tune"
                        send(f"tune channels={channel_list(tuning)} dwell={args.dwell}")
                if pending:
                    reply_deadline = time.monotonic() + REPLY_TIMEOUT
                elif now >= stats_deadline + grace:
                    raise CaptureError("Sniffer stopped sending periodic statistics")

            chunk = device.read(min(4096, max(1, device.in_waiting)))
            for kind, block in stream.feed(chunk):
                # Wireshark writes its own statistics. A file keeps the device's.
                forwarded = (SECTION, IDB, EPB) if args.fifo else (SECTION, IDB, EPB, ISB)
                if sink is not None and kind in forwarded:
                    try:
                        if args.fifo:
                            sink.write(block)
                        else:
                            write_pcapng_block(sink, block)
                    except PipeClosed:
                        quitting = True
                        sink = None
                if kind != ISB:
                    continue

                for line in report_lines(block):
                    fields = line.split()
                    if not fields:
                        continue
                    tag = fields[0]
                    if tag not in ("stats", "ok", "error"):
                        continue
                    stats_deadline = time.monotonic() + STATS_TIMEOUT
                    counters = tuple(COUNTERS.findall(line))
                    if tag == "error" and fields[1:3] == ["capture", "fault"]:
                        raise CaptureError(line)
                    reply = tag in ("ok", "error") and fields[1:2] == [pending]
                    stopped = reply and pending == "stop"
                    if stopped and tag == "error":
                        raise CaptureError(line)
                    if reply:
                        if pending == "tune" and tag == "ok":
                            channels = tuning
                        pending = None
                    try:
                        # Wireshark shows an extcap's stderr as an error, so without
                        # a toolbar it gets only losses and errors.
                        routine = tag == "stats" or (tag == "ok" and args.fifo and not toolbar.ready)
                        if not routine or counters != losses:
                            toolbar.report(line)
                        # After a successful tune the toolbar can already hold a newer edit.
                        failed = reply and fields[:2] == ["error", "tune"]
                        if failed and not quitting and requested is None:
                            toolbar.set_channels(channels)
                    except PipeClosed:
                        quitting = True
                    losses = counters
                    if stopped:
                        return
    except (CaptureError, OSError) as error:
        if toolbar.ready and toolbar.sink is not None:
            try:
                toolbar.report(str(error))
            except (CaptureError, OSError, PipeClosed):
                # The original failure still goes to stderr in main().
                pass
        raise
    finally:
        if not stop_sent:
            try:
                # End any incomplete command before attempting stop. Bound
                # retries even if pyserial reports no progress.
                data = b"\nstop\n" if serial_line_incomplete else b"stop\n"
                for _ in range(len(data) + 1):
                    data = data[device.write(data):]
                    if not data:
                        break
                else:
                    raise CaptureError("Incomplete serial stop command")
            except (CaptureError, OSError) as error:
                print(f"Could not stop sniffer: {error}", file=sys.stderr)
            else:
                print("Cleanup stop sent. Acknowledgment unverified.", file=sys.stderr)


def main(argv=None):
    parser = argparse.ArgumentParser(description=__doc__)
    mode = parser.add_mutually_exclusive_group()
    mode.add_argument("--extcap-interfaces", action="store_true")
    mode.add_argument("--extcap-dlts", action="store_true")
    mode.add_argument("--extcap-config", action="store_true")
    mode.add_argument("--capture", action="store_true")
    mode.add_argument("--output", metavar="PCAPNG", help="write a new pcapng file")
    parser.add_argument("--port", help="serial device for standalone capture")
    parser.add_argument("--channels", default=DEFAULT_CHANNELS, help="channel list, e.g. 11,15,20-22")
    parser.add_argument("--dwell", type=int, default=DEFAULT_DWELL, help="hop interval in ms")
    parser.add_argument("--bad-fcs", action="store_true", help="include frames with bad FCS")
    parser.add_argument("--extcap-interface")
    parser.add_argument("--extcap-version")
    parser.add_argument("--extcap-capture-filter")
    parser.add_argument("--extcap-control-in")
    parser.add_argument("--extcap-control-out")
    parser.add_argument("--fifo")
    args = parser.parse_args(argv)

    try:
        if args.extcap_interfaces:
            list_interfaces()
        elif args.extcap_dlts:
            print("dlt {number=283}{name=IEEE802_15_4_TAP}{display=IEEE 802.15.4 TAP}")
        elif args.extcap_config:
            list_config()
        elif args.capture or args.output:
            if args.capture and not (args.fifo and args.extcap_interface):
                parser.error("--capture requires --fifo and --extcap-interface")
            if args.output and (args.fifo or args.extcap_control_in or args.extcap_control_out):
                parser.error("--output cannot be combined with Wireshark pipes")
            if args.extcap_capture_filter:
                raise CaptureError("Capture filters are unsupported. Use a Wireshark display filter.")
            try:
                channel_list(args.channels)
            except ValueError as error:
                parser.error(str(error))
            if not 10 <= args.dwell <= MAX_DWELL:
                parser.error(f"--dwell must be between 10 and {MAX_DWELL} ms")
            run_capture(args)
        else:
            parser.print_help()
    except PipeClosed:
        return 0
    except (CaptureError, OSError) as error:
        print(f"microzig_802154: {error}", file=sys.stderr)
        return 1
    return 0


def run_capture(args):
    serial, comports = load_serial()
    if args.output and args.port:
        port = args.port
    else:
        ports = sniffer_ports(comports)
        if args.capture:
            if args.extcap_interface == "microzig-802154-install":
                raise CaptureError(MISSING_SERIAL)
            port = next((p for p in ports if interface_name(p) == args.extcap_interface), None)
            if port is None:
                raise CaptureError("The selected MicroZig sniffer is no longer attached")
        elif len(ports) == 1:
            port = ports[0]
        else:
            raise CaptureError(f"Found {len(ports)} MicroZig sniffers. Specify --port.")

    stopping = False

    def interrupted():
        return stopping

    def request_stop(_signum, _frame):
        nonlocal stopping
        stopping = True

    with ExitStack() as stack:
        for sig in (signal.SIGINT, signal.SIGTERM):
            stack.callback(signal.signal, sig, signal.signal(sig, request_stop))
        endpoints = open_pipes(stack, args, interrupted)
        device = stack.enter_context(serial(port, baudrate=115200, timeout=POLL_INTERVAL,
                                            write_timeout=1))
        sink = endpoints.get("data")
        if args.output:
            sink = stack.enter_context(open(args.output, "xb", buffering=0))
        toolbar = Toolbar(endpoints.get("input"), endpoints.get("log"))
        if not interrupted():
            capture(device, sink, toolbar, args, interrupted)


if __name__ == "__main__":
    sys.exit(main())
