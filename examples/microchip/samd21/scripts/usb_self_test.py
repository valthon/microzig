#!/usr/bin/env python3
"""The host's side of the SAMD21 USB self-test (src/usb_self_test.zig). See README.md, "USB self-test".

It finds the device by its strings, so it can start before the board does. It runs each step, prints what the
device has measured, and sends the board back to its bootloader. It needs Python 3.8 or later:

- On Windows 8.1 or later, winusb.dll and setupapi.dll, which are part of Windows. No driver has to be installed and
  no rights are needed. The last step needs the package pyserial 3.5 or later.
- On Linux, write access to the device in /dev/bus/usb, and pyserial for the last step. The step `suspended`
  needs write access to the device's files in /sys, so usually root.

Exit status: 0 if every check has passed, 1 if one has failed, 2 if something that the script needs is missing, and
3 if a check has no result.
"""
import argparse
import ctypes
import os
import random
import struct
import sys
import threading
import time
import zlib

VENDOR_ID = 0x1209
PRODUCT, SERIAL = 'SAMD21 USB self-test', 'usb-self-test'
PORT_PRODUCT_ID, PORT_SERIAL = 0x0003, 'usb-self-test-serial'
# In src/usb_test_function.zig.
INTERFACE_GUID = '{7F1E2B7C-52D4-4E0B-9C3B-6A1D0C5E21D1}'

STATUS, RECORD, LOG, READ_PATTERN, TROUBLES = 1, 2, 3, 4, 5
START, STOP, VERDICT, NUMBER, GIVE_UP, WRITE_PATTERN, FINISH = 16, 17, 18, 19, 20, 21, 22

IDLE, RUNNING, MEASURED = 0, 1, 2

STEPS = ('startup', 'clock_alone', 'attach', 'waiting', 'setup_timing', 'late_withdrawal', 'retire', 'withdraw',
         'clock_with_frames', 'echo', 'abandoned', 'halt', 'load', 'suspended', 'reattach', 'serial', 'record', 'blink')
RUN = STEPS[STEPS.index('setup_timing'):STEPS.index('record')]

CHECKS = ('retire', 'withdraw', 'setup_changes', 'setup_bytes', 'status_withdrawn', 'arm_time', 'clock', 'enumeration',
          'reset_state', 'echo', 'abandoned', 'halt', 'load_packets', 'load_deadlines', 'suspended', 'remote_wakeup',
          'idle_flags', 'idle_signal', 'terminal')

ENDS = ('none', 'finished', 'finished over the serial port', 'no host', 'no script', 'the script fell silent')
WAKEUPS = ('not tried', 'ok', 'NotSuspended', 'NotSupported', 'NotConfigured', 'NotEnabledByHost', 'Timeout',
           'the host does not suspend the device')
BUS_SEEN = ('suspended', 'suspended_again_alone', 'suspended_again', 'false_frame', 'signal_began', 'signal_ended',
            'wakeup_set', 'suspended_cleared', 'suspended_before_signal', 'resumed', 'resumed_by_host')

RECORD_SIZE = 192
RECORD_FIELDS = (
    ('magic', '4s'), ('version', 'I'), ('passed', 'I'), ('failed', 'I'), ('nominal_hz', 'I'),
    ('dispatch', 'B'), ('last_step', 'B'), ('end', 'B'), ('revision', 'B'),
    ('clock_alone', 'I'), ('clock_with_frames', 'I'), ('clock_suspended', 'I'), ('clock_resumed', 'I'),
    ('frame_cycles', 'I'),
    ('enumerations', 'H'), ('enumeration_retries', 'H'), ('first_configured_ms', 'H'), ('longest_configured_ms', 'H'),
    ('before_reset', '4s'), ('after_reset', '4s'),
    ('changes_samples', 'H'), ('changes_cycles', 'H'), ('changes_before', 'B'), ('changes_first', 'B'),
    ('changes_reversed', 'B'), ('changes_unfinished', 'B'),
    ('bytes_idle_samples', 'H'), ('bytes_idle_cycles', 'H'), ('bytes_abandoned_samples', 'H'),
    ('bytes_abandoned_cycles', 'H'),
    *((f'{name}_{field}', 'H') for name in ('late_cleared', 'late_set')
      for field in ('samples', 'longest_kept', 'shortest_sent')),
    ('longest_arm', 'H'), ('number_repeats', 'H'), ('number_gaps', 'H'), ('reserved', 'H'),
    *((f'{name}_{field}', 'H' if field == 'byte_count' else 'B') for name in ('halted_closed', 'halted_open')
      for field in ('packets', 'completed', 'toggled', 'stored', 'byte_count')),
    *((f'{name}_{field}', 'H') for name in ('retired', 'withdrawn')
      for field in ('in_taken', 'in_kept', 'out_dropped', 'out_kept', 'in_flight', 'errors')),
    ('echo_packets', 'H'), ('echo_errors', 'H'), ('abandoned', 'H'), ('abandoned_errors', 'H'),
    ('halts', 'H'), ('halt_errors_out', 'H'), ('halt_errors_in', 'H'), ('touches', 'H'),
    ('load_packets', 'I'), ('late_accesses', 'H'), ('load_packet_errors', 'H'),
    ('microphone_halves', 'H'), ('microphone_gaps', 'B'), ('microphone_overruns', 'B'),
    ('pixel_frames', 'H'), ('pixel_gaps', 'H'), ('memory_blocks', 'I'),
    ('suspends', 'B'), ('wakeup_result', 'B'), ('suspend_seen', 'H'),
    ('wakeup_delay_us', 'H'), ('wakeup_signal_us', 'H'),
    ('idle_seen', 'H'), ('idle_signal_us', 'H'),
    ('terminal_sessions', 'H'), ('terminal_errors', 'H'), ('terminal_frames', 'I'),
    ('checksum', 'I'),
)
RECORD_FORMAT = '<' + ''.join(kind for _, kind in RECORD_FIELDS)


class UsbError(Exception):
    pass


class TimedOut(UsbError):
    pass


class Stalled(UsbError):
    pass


class Failed(UsbError):
    """No answer from the device to several attempts, or another error of the transfer."""


class Gone(UsbError):
    """The device has left the bus."""


class StepFailed(Exception):
    pass


class Missing(Exception):
    """Something that the script needs. The exit status is 2."""


# Records and packets


def parse_record(data):
    if len(data) != RECORD_SIZE:
        raise ValueError(f'{len(data)} bytes instead of {RECORD_SIZE}')
    record = dict(zip((name for name, _ in RECORD_FIELDS), struct.unpack(RECORD_FORMAT, data)))
    if record['magic'] != b'US21' or record['version'] != 3:
        raise ValueError(f'not a record of this test: {data[:8].hex()}')
    if zlib.crc32(data[:-4]) != record['checksum']:
        raise ValueError('wrong checksum')
    return record


def check_results(record):
    """The names of the checks that passed, that failed, and that have no result."""
    results = ([], [], [])
    for bit, name in enumerate(CHECKS):
        failed = record['failed'] >> bit & 1
        results[1 if failed else 0 if record['passed'] >> bit & 1 else 2].append(name)
    return results


def exit_status(record):
    _, failed, open_ones = check_results(record)
    return 1 if failed else 3 if open_ones else 0


def flags_of(value):
    return ' '.join(name for bit, name in enumerate(BUS_SEEN) if value >> bit & 1) or 'nothing'


def describe(record):
    """What the record says, as lines."""
    r = record
    mhz = r['nominal_hz'] / 1e6

    def us(cycles):
        return ('more than ' if cycles == 0xffff else '') + f'{cycles / mhz:.2f} us'

    def clock(cycles):
        return f'{cycles * 32768 / 2048 / 1e6:.3f} MHz' if cycles else 'not measured'

    def retired(name):
        return (f"IN sent {r[name + '_in_taken']}, IN kept {r[name + '_in_kept']}, OUT dropped "
                f"{r[name + '_out_dropped']}, OUT kept {r[name + '_out_kept']}, "
                f"during a packet {r[name + '_in_flight']}, errors {r[name + '_errors']}")

    def halted(name):
        return (f"{r[name + '_packets']} packets, of these completed {r[name + '_completed']}, toggle moved "
                f"{r[name + '_toggled']}, stored {r[name + '_stored']}, BYTE_COUNT at most {r[name + '_byte_count']}")

    def late(name):
        sent = r[name + '_shortest_sent']
        return (f"none sent up to {us(r[name + '_longest_kept'])}, " + (f'one after {us(sent)}' if sent else 'nor later')
                + f", of {r[name + '_samples']}")

    frames = f"{(r['frame_cycles'] / 100 / (mhz * 1000) - 1) * 100:+.3f} %" if r['frame_cycles'] else 'not measured'
    reset = '; '.join(f'{name} {before:#04x} -> {after:#04x}' for name, before, after in zip(
        ('EP1 EPSTATUS', 'EP2 EPSTATUS', 'EP0 EPSTATUS', 'EP1 EPCFG'), r['before_reset'], r['after_reset']))
    passed, failed, open_ones = check_results(r)
    return [
        f"Poll: {'interrupt' if r['dispatch'] else 'foreground'}. Last step: "
        f"{name_of(STEPS, r['last_step'])}. End: {name_of(ENDS, r['end'])}. DSU revision {r['revision']}.",
        f"Packets taken back by the driver: {retired('retired')}",
        f"Packets taken back by hand: {retired('withdrawn')}",
        f"BKnRDY to RXSTP: at most {us(r['changes_cycles'])} in {r['changes_samples']}; RXSTP first "
        f"{r['changes_reversed']}, no RXSTP {r['changes_unfinished']}; EPSTATUS {r['changes_before']:#04x} -> "
        f"{r['changes_first']:#04x}",
        f"EP0 status withdrawn after RXSTP: {late('late_cleared')}; with RXSTP still set {late('late_set')}; request "
        f"repeats {r['number_repeats']}, gaps {r['number_gaps']}",
        f"EP0 arm by the driver: at most {us(r['longest_arm'])} with interrupts masked",
        f"First byte to RXSTP: at most {us(r['bytes_idle_cycles'])} in {r['bytes_idle_samples']}; after an "
        f"abandoned status {us(r['bytes_abandoned_cycles'])} in {r['bytes_abandoned_samples']}",
        f"Clock by OSCULP32K: alone {clock(r['clock_alone'])}, with frames {clock(r['clock_with_frames'])}, "
        f"suspended {clock(r['clock_suspended'])}, resumed {clock(r['clock_resumed'])}; by the host's frames {frames}",
        f"Enumerations: {r['enumerations']}, with a retry {r['enumeration_retries']}; first after "
        f"{r['first_configured_ms']} ms, longest {r['longest_configured_ms']} ms",
        f"Before the first reset: {flags_of(r['idle_seen'])}; own signal {r['idle_signal_us']} us",
        f"Suspended {r['suspends']} times: {flags_of(r['suspend_seen'])}; remote wakeup "
        f"{name_of(WAKEUPS, r['wakeup_result'])}, signal after {r['wakeup_delay_us']} us for "
        f"{r['wakeup_signal_us']} us",
        f"Bus reset: {reset}",
        f"Load: {r['load_packets']} packets, {r['load_packet_errors']} errors, RAMACER {r['late_accesses']}; "
        f"microphone {r['microphone_halves']} halves, gaps {r['microphone_gaps']}, overruns "
        f"{r['microphone_overruns']}; NeoPixels {r['pixel_frames']} frames, gaps {r['pixel_gaps']}; "
        f"{r['memory_blocks']} blocks of memory",
        f"Echo: {r['echo_packets']} packets, {r['echo_errors']} errors. Abandoned requests: {r['abandoned']}, "
        f"{r['abandoned_errors']} errors.",
        f"Halts: {r['halts']}, wrong packets of the host {r['halt_errors_out']}, of the device {r['halt_errors_in']}",
        f"Packets to a halted endpoint, bank closed: {halted('halted_closed')}; bank open: {halted('halted_open')}",
        f"Terminal: {r['terminal_sessions']} sessions, {r['terminal_frames']} frames, {r['terminal_errors']} errors, "
        f"{r['touches']} closed at 1200 baud",
        f"Passed: {' '.join(passed) or '-'}",
        f"Failed: {' '.join(failed) or '-'}",
        f"No result: {' '.join(open_ones) or '-'}",
    ]


def name_of(names, value):
    return names[value] if value < len(names) else str(value)


# FSMSTATUS, DS40001882L 32.10.4.
LINK_STATES = {1: 'off', 2: 'on', 4: 'suspended', 8: 'sleep', 0x10: 'host resume', 0x20: 'own resume', 0x40: 'reset'}
EVENTS = ('SUSPEND', 'MSOF', 'SOF', 'EORST', 'WAKEUP', 'EORSM', 'UPRSM', 'RAMACER', 'LPMNYET', 'LPMSUSP')


def describe_log(data):
    lines = []
    for us, events, link_state, step in struct.iter_unpack('<IHBB', data):
        names = ' '.join(name for bit, name in enumerate(EVENTS) if events >> bit & 1)
        lines.append(f'{us / 1000:10.3f} ms  {name_of(STEPS, step):18} {LINK_STATES.get(link_state, link_state)}: '
                     f'{names or "-"}')
    return lines


TROUBLE = struct.Struct('<BBHIII')


def describe_troubles(data):
    """The first errors of each step that the device has seen, in full."""
    lines = []
    for step, kind, length, expected, got, more in TROUBLE.iter_unpack(data):
        lines.append(f'{name_of(STEPS, step)}: ' + (
            f'packet {expected} of the host: {length} bytes, number {got}, then {more:#010x}' if kind == 0 else
            f'the host has sent {expected} packets, {got} have come' if kind == 1 else
            f'frame {expected & 0xffff} of session {expected >> 16}: number {got & 0xffff} of session {got >> 16}'
            if kind == 2 else
            f'frame {expected & 0xffff} of session {expected >> 16}: {struct.pack("<2I", got, more).hex()}'))
    return lines


def make_packet(number):
    return struct.pack('<16I', number, *[~number & 0xffffffff] * 15)


class PacketChecker:
    """Follows the numbered packets of the device up to the short one that ends them."""

    def __init__(self):
        self.expected = 0
        self.errors = 0
        self.done = False
        # The first wrong packets, for the log.
        self.wrong = []

    def fail(self, packet, what):
        self.errors += 1
        if len(self.wrong) < 4:
            self.wrong.append(f'packet {self.expected} of the device: {what}, {len(packet)} bytes {packet[:12].hex()}')

    def add(self, data):
        for offset in range(0, len(data), 64):
            packet = data[offset:offset + 64]
            if self.done:
                self.fail(packet, 'after the last one')
            elif len(packet) == 8:
                count, _ = struct.unpack('<2I', packet)
                if count != self.expected:
                    self.fail(packet, f'the last one, after {count}')
                self.done = True
            elif packet == make_packet(self.expected):
                self.expected += 1
            else:
                self.fail(packet, 'wrong')
                if len(packet) >= 4:
                    self.expected = struct.unpack_from('<I', packet)[0] + 1 & 0xffffffff


FRAME = struct.Struct('<BcHHH')


def make_frame(kind, session, number):
    check = number * 31 + session * 257 + kind[0] + 0x5a5a & 0xffff
    return FRAME.pack(0xa5, kind, session, number, check)


class FrameChecker:
    """Follows the device's frames in one session of the terminal. If the start may be missing, the first frame that
    comes whole counts as the first one."""

    def __init__(self, old_sessions, may_miss_start=False):
        self.old_sessions = old_sessions
        self.may_miss_start = may_miss_start
        self.data = b''
        self.session = None
        self.first = None
        self.expected = 0
        self.errors = 0
        # The first errors, for the log.
        self.wrong = []

    def fail(self, what):
        self.errors += 1
        if len(self.wrong) < 4:
            self.wrong.append(f'frame {self.expected} of session {self.session}: {what}')

    def add(self, data):
        """Returns the size of the record or of the list of errors that follows, once its frame has come."""
        self.data += data
        while len(self.data) >= FRAME.size:
            _, kind, session, number, _ = FRAME.unpack_from(self.data)
            if self.data[:FRAME.size] != make_frame(kind, session, number) or kind not in (b'N', b'R', b'T'):
                if self.session is not None or not self.may_miss_start:
                    self.fail(f'not a frame: {self.data[:32].hex()}')
                self.data = self.data[1:]
                continue
            self.data = self.data[FRAME.size:]
            if self.session is None:
                self.session = session
                self.first = number
                if session in self.old_sessions:
                    self.fail('a session that is over')
                if self.may_miss_start:
                    self.expected = number
            if session != self.session:
                self.fail(f'session {session}')
            if kind != b'N':
                return number
            if number != self.expected:
                self.fail(f'number {number}')
            self.expected = number + 1 & 0xffff
        return None


# The steps


class Test:
    def __init__(self, system, arguments, log):
        self.system = system
        self.arguments = arguments
        self.log = log
        self.random = random.Random(arguments.seed)
        self.device = None
        self.record_data = None
        self.number = 0
        self.unseen = 0
        self.troubles = []
        # Of the device's list of errors.
        self.known_troubles = 0
        # What has kept the script from the device so far, and the latest of it since the last search began.
        self.obstacles = set()
        self.obstacle = None

    # Requests

    def send(self, request, value=0, data=b'', timeout=1000):
        self.device.control_out(request, value, data, timeout)

    def send_number(self, timeout=1000):
        self.number = self.number + 1 & 0xffff
        start = self.system.now()
        self.send(NUMBER, self.number, timeout=timeout)
        if self.system.now() - start >= timeout / 1000 - 0.02:
            # WinUSB reports success also when a request without data ends by its time-out. Clocks can be coarse.
            raise TimedOut('no error')

    def status(self):
        data = self.device.control_in(STATUS, 0, 16, 1000)
        if len(data) != 16:
            raise StepFailed(f'a status of {len(data)} bytes')
        return struct.unpack('<BBHIII', data)

    def wait_for(self, step, state, seconds):
        deadline = self.system.now() + seconds
        while True:
            now = self.status()
            if now[:2] == (STEPS.index(step), state):
                return
            if self.system.now() > deadline:
                raise StepFailed(f'the device is in {name_of(STEPS, now[0])}, state {now[1]}, not in {step}')
            self.system.sleep(0.02)

    def read_record(self):
        data = self.device.control_in(RECORD, 0, RECORD_SIZE, 1000)
        parse_record(data)
        self.record_data = data

    def read_troubles(self):
        self.show_troubles(self.device.control_in(TROUBLES, 0, 256, 1000))

    def show_troubles(self, data):
        lines = describe_troubles(data)
        for line in lines[self.known_troubles:]:
            self.log(f'the device: {line}')
        self.known_troubles = len(lines)

    # The device

    def note(self, obstacle):
        self.obstacle = obstacle
        if obstacle not in self.obstacles:
            self.obstacles.add(obstacle)
            self.log(obstacle)

    def connect(self, seconds, gives_up_step=False):
        deadline = self.system.now() + seconds
        self.obstacle = None
        refused_at = None
        while True:
            try:
                self.device = self.system.find_device(self.note)
            except Missing:
                # Linux gives the user the access a moment after the device has appeared.
                if refused_at is None:
                    refused_at = self.system.now()
                if self.system.now() > refused_at + 2:
                    raise
            except UsbError as error:
                self.note(f'the device does not open: {error!r}')
            if self.device:
                try:
                    if gives_up_step:
                        self.send(START, STEPS.index('waiting'))
                        gives_up_step = False
                    self.wait_for('waiting', IDLE, 5)
                    return
                except (UsbError, StepFailed) as error:
                    self.note(f'the device does not answer yet: {error!r}')
                    self.disconnect()
            if self.system.now() > deadline:
                raise StepFailed(f'no device "{PRODUCT}" for {seconds} s, at last: '
                                 + (self.obstacle or 'the host lists none'))
            self.system.sleep(0.05)

    def disconnect(self):
        if self.device:
            self.device.close()
        self.device = None

    def wait_until_gone(self):
        deadline = self.system.now() + 3
        while self.system.now() < deadline:
            try:
                self.status()
            except Gone:
                break
            except (UsbError, StepFailed):
                pass
            self.system.sleep(0.005)
        self.disconnect()

    # Steps

    def run(self):
        self.log(f'waiting for the device "{PRODUCT}"')
        self.connect(self.arguments.wait)
        for name in self.arguments.steps:
            if name == 'serial':
                continue
            if not self.run_step(name):
                return self.finish_early()
        if 'serial' in self.arguments.steps and self.system.has_serial:
            self.log('serial')
            self.send(START, STEPS.index('serial'))
            self.wait_until_gone()
            self.test_terminal()
        else:
            self.send(FINISH)
        return self.report()

    def run_step(self, name):
        """Returns whether the device is ready for the next step."""
        self.log(name)
        start = self.system.now()
        try:
            self.start(name)
            if name != 'reattach':
                self.wait_for('waiting', IDLE, 5)
            self.read_record()
            self.read_troubles()
            if name in ('suspended', 'reattach'):
                self.read_log()
            self.log(f'{name}: done in {self.system.now() - start:.1f} s')
            return True
        except (UsbError, StepFailed, ValueError) as error:
            self.troubles.append(f'{name}: {error!r}')
            self.log(self.troubles[-1])
        self.disconnect()
        try:
            self.connect(self.arguments.recovery, gives_up_step=True)
            self.read_record()
            self.read_troubles()
            return True
        except (UsbError, StepFailed, ValueError) as error:
            self.log(f'the device does not come back: {error!r}')
            return False

    def start(self, name):
        if name == 'reattach':
            return self.test_reattach()
        argument = self.arguments.load_seconds if name == 'load' else 0
        self.send(START, STEPS.index(name) | argument << 8)
        if name in ('retire', 'withdraw', 'halt', 'load'):
            return self.test_packets(name, 60 + argument)
        self.wait_for(name, RUNNING, 5)
        errors, count = getattr(self, 'test_' + name)() or (0, 0)
        self.send(STOP, 0, struct.pack('<I', count))
        self.wait_for(name, MEASURED, 5)
        self.send(VERDICT, 0, struct.pack('<I', errors))

    def test_setup_timing(self):
        errors = count = 0
        for i in range(500):
            self.system.sleep(self.random.uniform(0.001, 0.004))
            abandons = i % 10 == 9
            if abandons:
                try:
                    self.send(GIVE_UP, 0, make_packet(i), 20)
                    errors += 1
                except TimedOut:
                    pass
            count += 1
            try:
                self.send_number()
            except (Stalled, TimedOut, Failed) as error:
                # A refusal: the device has offered a packet that belonged to no request.
                errors += isinstance(error, Stalled)
                self.log(f'request {self.number}: {error!r}')
                self.send_number()
        return errors, count

    def test_late_withdrawal(self):
        """More requests than the device looks at, so that the last ones find it idle."""
        errors = 0
        count = 320
        for _ in range(count):
            self.system.sleep(self.random.uniform(0, 0.003))
            try:
                self.send_number()
            except (TimedOut, Stalled, Failed) as error:
                errors += 1
                self.log(f'request {self.number}: {error!r}')
        return errors, count

    def test_packets(self, name, seconds):
        # In `halt`, so that a packet is either sent or not when a transfer fails.
        packets = 1 if name == 'halt' else 16
        stops = threading.Event()
        checker = PacketChecker()
        sent = 0
        resets = [0, 0]

        def send_packets():
            nonlocal sent
            while not stops.is_set():
                try:
                    self.device.write(b''.join(make_packet(sent + i) for i in range(packets)), 10_000)
                    sent += packets
                except Stalled:
                    if name != 'halt':
                        raise
                    resets[0] += 1
                    self.device.reset_pipe(0x01)

        def receive_packets():
            while not checker.done:
                try:
                    checker.add(self.device.read(64 * packets, 10_000))
                except Stalled:
                    if name != 'halt':
                        raise
                    resets[1] += 1
                    self.device.reset_pipe(0x81)

        self.wait_for(name, RUNNING, 5)
        sender = self.system.start_thread(send_packets)
        receiver = self.system.start_thread(receive_packets)
        try:
            self.wait_for(name, MEASURED, seconds)
            stops.set()
            sender.join()
            self.send(STOP, 0, struct.pack('<I', sent))
        except (UsbError, StepFailed) as error:
            self.log(f'{name}: {sent} packets sent, {checker.expected} received, {checker.errors} wrong, {error!r}')
            for line in checker.wrong:
                self.log(f'{name}: {line}')
            stops.set()
            # The device sends no more, so both end after a time-out at the latest.
            checker.done = True
            for thread in (sender, receiver):
                try:
                    thread.join()
                except UsbError as thread_error:
                    self.log(f'{name}: {thread_error!r}')
            raise
        receiver.join()
        for line in checker.wrong:
            self.log(f'{name}: {line}')
        self.log(f'{name}: {sent} packets sent, {checker.expected} received, stalls {resets}')
        self.send(VERDICT, 0, struct.pack('<I', checker.errors))

    def test_clock_with_frames(self):
        pass

    def test_echo(self):
        errors = 0
        lengths = list(range(131))
        self.random.shuffle(lengths)
        for length in lengths:
            data = self.random.getrandbits(8 * length).to_bytes(length, 'little') if length else b''

            def send(data=data):
                if data:
                    self.device.write(data, 2_000)
                if len(data) % 64 == 0:
                    self.device.write(b'', 2_000)

            sender = self.system.start_thread(send)
            try:
                received = self.device.read(256, 2_000)
            finally:
                sender.join()
            if received != data:
                errors += 1
                self.log(f'echo of {length} bytes: {received.hex()} instead of {data.hex()}')
        return errors, len(lengths)

    def test_abandoned(self):
        pattern = bytes(i * 7 + i // 256 & 0xff for i in range(64 + 1024))
        errors = abandoned = 0
        self.unseen = 0
        for _ in range(200):
            self.system.sleep(self.random.uniform(0, 0.003))
            first = self.random.randrange(64)
            timeout = self.random.randint(1, 30)
            reads = self.random.random() < 0.5
            length = self.random.randint(1, 512 if reads else 128)
            expected = pattern[first:first + length]
            try:
                if reads:
                    data = self.device.control_in(READ_PATTERN, first | length << 6, length, timeout)
                    if data != expected:
                        errors += 1
                        self.log(f'read {length} bytes from {first}: {data.hex()}')
                else:
                    self.send(WRITE_PATTERN, first, expected, timeout)
            except TimedOut:
                abandoned += 1
            except Stalled:
                errors += 1
                self.log(f'{"read" if reads else "write"} of {length} bytes from {first} refused')
            errors += self.send_number_after_abandoned()
        self.log(f'abandoned: {abandoned} requests, {self.unseen} that the device has not seen, {errors} errors')
        return errors, abandoned

    def send_number_after_abandoned(self):
        """The device does not see a request while it has not looked at the one before. After three attempts the
        host's controller gives up, so this tries again for longer than the device's longest pause. A request that the
        device has seen must succeed."""
        end = self.system.now() + 1
        while True:
            try:
                return self.send_number(200) or 0
            except (TimedOut, Stalled, Failed) as error:
                last = error
            is_refused = isinstance(last, Stalled) and self.device.tells_stalls
            try:
                is_seen = self.status()[2] == self.number
            except (TimedOut, Stalled, Failed):
                is_seen = False
            if is_refused or is_seen or self.system.now() > end:
                seen = ', which the device has seen' if is_seen else ''
                self.log(f'request {self.number} after an abandoned one{seen}: {last!r}')
                return 1
            self.unseen += 1
            self.system.sleep(0.005)

    def test_suspended(self):
        try:
            self.device.allow_suspend(True)
        except OSError as error:
            self.log(f'suspended: this host does not let the script suspend the device: {error}')
            return
        # The device ends the first suspend itself. The next request ends the second one.
        self.system.sleep(8)
        self.device.allow_suspend(False)
        self.status()
        self.system.sleep(0.2)

    def test_reattach(self):
        for _ in range(5):
            self.send(START, STEPS.index('reattach'))
            self.wait_until_gone()
            self.connect(10)
            self.send_number()
        for _ in range(3 if self.device.can_reset_port else 0):
            self.device.reset_port()
            self.wait_for('waiting', IDLE, 5)

    def test_terminal(self):
        errors = 0
        old_sessions = set()
        name = None
        deadline = self.system.now() + 15
        while not name:
            if self.system.now() > deadline:
                raise StepFailed(f'no serial port with the serial number "{PORT_SERIAL}"')
            self.system.sleep(0.05)
            name = self.system.find_port()
        last = 5
        for i in range(last + 1):
            # The device counts the closes at 1200 baud, which ask other images for the bootloader.
            # A program that opens a port raises DTR, and then drops what the host's driver has received until then. So
            # only a session whose DTR comes after that must have everything from its first byte on.
            raises_dtr = i % 2 == 0
            port = self.open_port(name, 1200 if i == 3 else 115200, not raises_dtr)
            if raises_dtr:
                self.system.sleep(0.1)
                port.start()
            checker = FrameChecker(old_sessions, not raises_dtr)
            number = 0
            end = self.system.now() + self.random.uniform(0.3, 0.6)
            while self.system.now() < end:
                port.write(b''.join(make_frame(b'N', i, number + k & 0xffff) for k in range(8)))
                number += 8
                checker.add(port.read())
            if checker.session is None:
                errors += 1
                self.log('serial: the device has sent nothing')
            if i == last:
                port.write(make_frame(b'F', i, min(errors + checker.errors, 0xffff)))
                self.receive_record(port, checker)
            for line in checker.wrong:
                self.log(f'serial: {line}')
            errors += checker.errors
            old_sessions.add(checker.session)
            port.close()
            self.log(f'serial: session {i}, DTR {"after" if raises_dtr else "at"} the open, sent {number} frames, '
                     f'received from {checker.first} to {checker.expected}, errors {checker.errors}')
        if errors:
            # The device has the count up to its last request only, so its record can still say that all is well.
            self.troubles.append(f'serial: {errors} errors')

    def open_port(self, name, rate, dtr):
        # Another program of the host may look at a new port first.
        deadline = self.system.now() + 10
        while True:
            try:
                return self.system.open_port(name, rate, dtr)
            except OSError as error:
                if self.system.now() > deadline:
                    raise StepFailed(f'{name} does not open: {error}') from error
            self.system.sleep(0.1)

    def receive_record(self, port, checker):
        data = self.receive_part(port, checker, RECORD_SIZE)
        parse_record(data)
        self.record_data = data
        self.show_troubles(self.receive_part(port, checker))

    def receive_part(self, port, checker, expected_size=None):
        deadline = self.system.now() + 5
        size = checker.add(b'')
        while size is None or len(checker.data) < size:
            if self.system.now() > deadline:
                raise StepFailed('no record over the serial port')
            data = port.read()
            if size is None:
                size = checker.add(data)
            else:
                checker.data += data
        if expected_size not in (None, size):
            raise StepFailed(f'a record of {size} bytes')
        data, checker.data = checker.data[:size], checker.data[size:]
        return data

    # The end

    def finish_early(self):
        """The device has ended the test itself, or does so after 30 s."""
        self.log('the record in the flash has more, see README.md')
        self.report()
        return 1

    def report(self):
        if self.troubles:
            self.log('Troubles: ' + '; '.join(self.troubles))
        if self.record_data is None:
            self.log('no record')
            return 1
        self.log(f'record {self.record_data.hex()}')
        record = parse_record(self.record_data)
        for line in describe(record):
            self.log(line)
        return 1 if self.troubles else exit_status(record)

    def read_log(self):
        """The changes of the bus around the attachments and the suspends."""
        data = b''
        while True:
            part = self.device.control_in(LOG, len(data) // 8, 512, 1000)
            data += part
            if len(part) < 512:
                break
        self.log('bus:')
        for line in describe_log(data):
            self.log('  ' + line)


# Windows


class Winusb:
    """The synchronous calls of WinUSB. Several threads can use them at the same time."""
    can_reset_port = False
    # A request without any answer may give the same error.
    tells_stalls = False

    AUTO_SUSPEND, SUSPEND_DELAY = 0x81, 0x83
    PIPE_TRANSFER_TIMEOUT = 3
    NO_MORE_ITEMS = 259
    # Of winerror.h: SEM_TIMEOUT and GEN_FAILURE, and then those of a device that has left: FILE_NOT_FOUND,
    # INVALID_HANDLE, BAD_COMMAND, NO_SUCH_DEVICE, DEVICE_NOT_CONNECTED and DEVICE_REMOVED.
    ERRORS = {121: TimedOut, 31: Stalled, **dict.fromkeys((2, 6, 22, 433, 1167, 1617), Gone)}

    class Guid(ctypes.Structure):
        _fields_ = [('data1', ctypes.c_uint32), ('data2', ctypes.c_uint16), ('data3', ctypes.c_uint16),
                    ('data4', ctypes.c_uint8 * 8)]

        @classmethod
        def parse(cls, text):
            parts = text.strip('{}').split('-')
            return cls(int(parts[0], 16), int(parts[1], 16), int(parts[2], 16),
                       (ctypes.c_uint8 * 8)(*bytes.fromhex(parts[3] + parts[4])))

    class Setup(ctypes.Structure):
        _fields_ = [('request_type', ctypes.c_uint8), ('request', ctypes.c_uint8), ('value', ctypes.c_uint16),
                    ('index', ctypes.c_uint16), ('length', ctypes.c_uint16)]

    _libraries = None

    @classmethod
    def libraries(cls):
        if cls._libraries:
            return cls._libraries
        from ctypes import wintypes as w
        byte_count = ctypes.POINTER(w.ULONG)
        setupapi = ctypes.WinDLL('setupapi', use_last_error=True)
        kernel32 = ctypes.WinDLL('kernel32', use_last_error=True)
        winusb = ctypes.WinDLL('winusb', use_last_error=True)

        class InterfaceData(ctypes.Structure):
            _fields_ = [('size', w.DWORD), ('guid', cls.Guid), ('flags', w.DWORD), ('reserved', ctypes.c_void_p)]

        cls.InterfaceData = InterfaceData
        guid, data = ctypes.POINTER(cls.Guid), ctypes.POINTER(InterfaceData)
        for library, name, result, arguments in (
            (setupapi, 'SetupDiGetClassDevsW', w.HANDLE, (guid, w.LPCWSTR, w.HWND, w.DWORD)),
            (setupapi, 'SetupDiEnumDeviceInterfaces', w.BOOL, (w.HANDLE, ctypes.c_void_p, guid, w.DWORD, data)),
            (setupapi, 'SetupDiGetDeviceInterfaceDetailW', w.BOOL,
             (w.HANDLE, data, ctypes.c_void_p, w.DWORD, ctypes.POINTER(w.DWORD), ctypes.c_void_p)),
            (setupapi, 'SetupDiDestroyDeviceInfoList', w.BOOL, (w.HANDLE,)),
            (kernel32, 'CreateFileW', w.HANDLE,
             (w.LPCWSTR, w.DWORD, w.DWORD, ctypes.c_void_p, w.DWORD, w.DWORD, w.HANDLE)),
            (kernel32, 'CloseHandle', w.BOOL, (w.HANDLE,)),
            (winusb, 'WinUsb_Initialize', w.BOOL, (w.HANDLE, ctypes.POINTER(w.HANDLE))),
            (winusb, 'WinUsb_Free', w.BOOL, (w.HANDLE,)),
            (winusb, 'WinUsb_GetDescriptor', w.BOOL,
             (w.HANDLE, w.BYTE, w.BYTE, w.USHORT, ctypes.c_void_p, w.ULONG, byte_count)),
            (winusb, 'WinUsb_ControlTransfer', w.BOOL,
             (w.HANDLE, cls.Setup, ctypes.c_void_p, w.ULONG, byte_count, ctypes.c_void_p)),
            (winusb, 'WinUsb_ReadPipe', w.BOOL,
             (w.HANDLE, ctypes.c_ubyte, ctypes.c_void_p, w.ULONG, byte_count, ctypes.c_void_p)),
            (winusb, 'WinUsb_WritePipe', w.BOOL,
             (w.HANDLE, ctypes.c_ubyte, ctypes.c_void_p, w.ULONG, byte_count, ctypes.c_void_p)),
            (winusb, 'WinUsb_SetPipePolicy', w.BOOL, (w.HANDLE, ctypes.c_ubyte, w.ULONG, w.ULONG, ctypes.c_void_p)),
            (winusb, 'WinUsb_SetPowerPolicy', w.BOOL, (w.HANDLE, w.ULONG, w.ULONG, ctypes.c_void_p)),
            (winusb, 'WinUsb_ResetPipe', w.BOOL, (w.HANDLE, ctypes.c_ubyte)),
        ):
            function = getattr(library, name)
            function.restype, function.argtypes = result, arguments
        cls._libraries = setupapi, kernel32, winusb
        return cls._libraries

    @classmethod
    def paths(cls, note):
        setupapi, _, _ = cls.libraries()
        guid = cls.Guid.parse(INTERFACE_GUID)
        # DIGCF_PRESENT | DIGCF_DEVICEINTERFACE
        devices = setupapi.SetupDiGetClassDevsW(ctypes.byref(guid), None, None, 0x12)
        if devices is None or devices == ctypes.c_void_p(-1).value:
            note(f'no list of devices: Windows error {ctypes.get_last_error()}')
            return []
        paths = []
        try:
            data = cls.InterfaceData(size=ctypes.sizeof(cls.InterfaceData))
            while setupapi.SetupDiEnumDeviceInterfaces(devices, None, ctypes.byref(guid), len(paths),
                                                       ctypes.byref(data)):
                detail = ctypes.create_string_buffer(4096)
                # SP_DEVICE_INTERFACE_DETAIL_DATA_W: the size of its fixed part, and then the path.
                struct.pack_into('=I', detail, 0, 8 if ctypes.sizeof(ctypes.c_void_p) == 8 else 6)
                if setupapi.SetupDiGetDeviceInterfaceDetailW(devices, ctypes.byref(data), detail, len(detail),
                                                             None, None):
                    paths.append(ctypes.wstring_at(ctypes.addressof(detail) + 4))
                else:
                    note(f'a device without a path: Windows error {ctypes.get_last_error()}')
                    paths.append(None)
            if ctypes.get_last_error() != cls.NO_MORE_ITEMS:
                note(f'the list of devices ends early: Windows error {ctypes.get_last_error()}')
        finally:
            setupapi.SetupDiDestroyDeviceInfoList(devices)
        return [path for path in paths if path]

    @classmethod
    def find(cls, note):
        for path in cls.paths(note):
            try:
                device = cls(path)
            except UsbError as error:
                note(f'{path} does not open: {error!r}')
                continue
            try:
                strings = device.strings()
                if strings == (PRODUCT, SERIAL):
                    return device
                note(f'{path} has other strings: {strings}')
            except UsbError as error:
                note(f'{path} does not give its strings: {error!r}')
            device.close()
        return None

    def __init__(self, path):
        _, self.kernel32, self.winusb = self.libraries()
        self.handle = self.interface = None
        # GENERIC_READ | GENERIC_WRITE, FILE_SHARE_READ | FILE_SHARE_WRITE, OPEN_EXISTING, FILE_FLAG_OVERLAPPED
        handle = self.kernel32.CreateFileW(path, 0xc0000000, 3, None, 3, 0x40000000, None)
        if handle is None or handle == ctypes.c_void_p(-1).value:
            raise Gone(f'CreateFile: error {ctypes.get_last_error()}')
        self.handle = handle
        interface = ctypes.c_void_p()
        if not self.winusb.WinUsb_Initialize(handle, ctypes.byref(interface)):
            error = ctypes.get_last_error()
            self.close()
            raise Gone(f'WinUsb_Initialize: error {error}')
        self.interface = interface
        self.timeouts = {}

    def close(self):
        if self.interface:
            self.winusb.WinUsb_Free(self.interface)
        if self.handle:
            self.kernel32.CloseHandle(self.handle)
        self.handle = self.interface = None

    def check(self, result):
        if result:
            return
        error = ctypes.get_last_error()
        raise self.ERRORS.get(error, Failed)(f'Windows error {error}')

    def strings(self):
        def read(kind, index, language, length):
            data = ctypes.create_string_buffer(length)
            count = ctypes.c_ulong()
            self.check(self.winusb.WinUsb_GetDescriptor(self.interface, kind, index, language, data, length,
                                                        ctypes.byref(count)))
            return data.raw[:count.value]

        descriptor = read(1, 0, 0, 18)
        return tuple(read(3, index, 0x409, 255)[2:].decode('utf-16-le', 'replace') for index in descriptor[15:17])

    def set_timeout(self, pipe, timeout):
        if self.timeouts.get(pipe) == timeout:
            return
        value = ctypes.c_ulong(timeout)
        self.check(self.winusb.WinUsb_SetPipePolicy(self.interface, pipe, self.PIPE_TRANSFER_TIMEOUT, 4,
                                                    ctypes.byref(value)))
        self.timeouts[pipe] = timeout

    def control(self, request_type, request, value, data, timeout):
        self.set_timeout(0, timeout)
        count = ctypes.c_ulong()
        setup = self.Setup(request_type, request, value, 0, len(data))
        self.check(self.winusb.WinUsb_ControlTransfer(self.interface, setup, data, len(data), ctypes.byref(count),
                                                      None))
        return count.value

    def control_in(self, request, value, length, timeout):
        data = ctypes.create_string_buffer(length)
        count = self.control(0xc1, request, value, data, timeout)
        return data.raw[:count]

    def control_out(self, request, value, data, timeout):
        self.control(0x41, request, value, ctypes.create_string_buffer(data, len(data)), timeout)

    def read(self, length, timeout):
        self.set_timeout(0x81, timeout)
        data = ctypes.create_string_buffer(length)
        count = ctypes.c_ulong()
        self.check(self.winusb.WinUsb_ReadPipe(self.interface, 0x81, data, length, ctypes.byref(count), None))
        return data.raw[:count.value]

    def write(self, data, timeout):
        self.set_timeout(0x01, timeout)
        count = ctypes.c_ulong()
        self.check(self.winusb.WinUsb_WritePipe(self.interface, 0x01, ctypes.create_string_buffer(data, len(data)),
                                                len(data), ctypes.byref(count), None))

    def reset_pipe(self, address):
        self.check(self.winusb.WinUsb_ResetPipe(self.interface, address))

    def allow_suspend(self, allowed):
        delay, enable = ctypes.c_ulong(500), ctypes.c_ubyte(allowed)
        for policy, value in ((self.SUSPEND_DELAY, delay), (self.AUTO_SUSPEND, enable)):
            if not self.winusb.WinUsb_SetPowerPolicy(self.interface, policy, ctypes.sizeof(value),
                                                     ctypes.byref(value)):
                raise OSError(f'Windows error {ctypes.get_last_error()}')


# Linux


class Usbfs:
    """The synchronous calls of usbfs, see linux/usbdevice_fs.h. Several threads can use them at the same time."""
    can_reset_port = True
    tells_stalls = True

    CLAIM_INTERFACE, CLEAR_HALT = 0x8004550f, 0x80045515
    RESET, FORBID_SUSPEND, ALLOW_SUSPEND = 0x5514, 0x5521, 0x5522

    class ControlTransfer(ctypes.Structure):
        _fields_ = [('request_type', ctypes.c_uint8), ('request', ctypes.c_uint8), ('value', ctypes.c_uint16),
                    ('index', ctypes.c_uint16), ('length', ctypes.c_uint16), ('timeout', ctypes.c_uint32),
                    ('data', ctypes.c_void_p)]

    class BulkTransfer(ctypes.Structure):
        _fields_ = [('endpoint', ctypes.c_uint), ('length', ctypes.c_uint), ('timeout', ctypes.c_uint),
                    ('data', ctypes.c_void_p)]

    @classmethod
    def request_code(cls, number, structure):
        # _IOWR('U', number, structure)
        return 3 << 30 | ctypes.sizeof(structure) << 16 | ord('U') << 8 | number

    @classmethod
    def find(cls, note):
        root = '/sys/bus/usb/devices'
        for name in os.listdir(root):
            path = os.path.join(root, name)
            try:
                if (read_text(path, 'product'), read_text(path, 'serial')) != (PRODUCT, SERIAL):
                    continue
                if not read_text(path, 'bConfigurationValue'):
                    continue
                node = '/dev/bus/usb/{:03}/{:03}'.format(*(int(read_text(path, n)) for n in ('busnum', 'devnum')))
            except (OSError, ValueError):
                # Another device, or this one is just leaving.
                continue
            return cls(path, node)
        return None

    def __init__(self, path, node):
        self.path = path
        self.file = None
        try:
            self.file = os.open(node, os.O_RDWR)
            self.ioctl(self.CLAIM_INTERFACE, ctypes.c_uint(0))
        except PermissionError as error:
            self.close()
            message = f'write access to the device: run the script as root, or add a udev rule ({error})'
            raise Missing(message) from error
        except OSError as error:
            self.close()
            raise Gone(str(error)) from error

    def close(self):
        if self.file is not None:
            os.close(self.file)
        self.file = None

    def ioctl(self, request, argument=0):
        import errno
        import fcntl
        try:
            return fcntl.ioctl(self.file, request, argument)
        except PermissionError:
            raise
        except OSError as error:
            kind = {errno.ETIMEDOUT: TimedOut, errno.EPIPE: Stalled, errno.ENODEV: Gone, errno.ENOENT: Gone,
                    errno.ESHUTDOWN: Gone}.get(error.errno, Failed)
            raise kind(str(error)) from error

    def control(self, request_type, request, value, data, timeout):
        transfer = self.ControlTransfer(request_type, request, value, 0, len(data), timeout, ctypes.addressof(data))
        return self.ioctl(self.request_code(0, transfer), transfer)

    def control_in(self, request, value, length, timeout):
        data = ctypes.create_string_buffer(length)
        count = self.control(0xc1, request, value, data, timeout)
        return data.raw[:count]

    def control_out(self, request, value, data, timeout):
        self.control(0x41, request, value, ctypes.create_string_buffer(data, len(data)), timeout)

    def bulk(self, endpoint, data, timeout):
        transfer = self.BulkTransfer(endpoint, len(data), timeout, ctypes.addressof(data))
        return self.ioctl(self.request_code(2, transfer), transfer)

    def read(self, length, timeout):
        data = ctypes.create_string_buffer(length)
        count = self.bulk(0x81, data, timeout)
        return data.raw[:count]

    def write(self, data, timeout):
        self.bulk(0x01, ctypes.create_string_buffer(data, len(data)), timeout)

    def reset_pipe(self, address):
        self.ioctl(self.CLEAR_HALT, ctypes.c_uint(address))

    def reset_port(self):
        self.ioctl(self.RESET)

    def allow_suspend(self, allowed):
        for name, value in (('autosuspend_delay_ms', '500'), ('wakeup', 'enabled'),
                            ('control', 'auto' if allowed else 'on')):
            with open(os.path.join(self.path, 'power', name), 'w') as file:
                file.write(value)
        self.ioctl(self.ALLOW_SUSPEND if allowed else self.FORBID_SUSPEND)


def read_text(*path):
    with open(os.path.join(*path)) as file:
        return file.read().strip()


# The host


class Port:
    """The serial port of one session."""

    def __init__(self, name, rate, dtr=True, write_timeout=2):
        import serial
        self.port = serial.Serial(baudrate=rate, timeout=0.02, write_timeout=write_timeout)
        self.port.port = name
        self.port.dtr = dtr
        self.port.open()
        self.errors = serial.SerialException
        self.timed_out = serial.SerialTimeoutException

    def start(self):
        """Opens the session of a port that was opened without DTR. Linux raises DTR for a moment all the same."""
        try:
            self.port.reset_input_buffer()
            self.port.dtr = True
        except (self.errors, OSError) as error:
            raise Gone(str(error)) from error

    def write(self, data):
        try:
            self.port.write(data)
        except self.timed_out as error:
            raise TimedOut(str(error)) from error
        except self.errors as error:
            raise Gone(str(error)) from error

    def read(self):
        """What has arrived, after a short wait if that is nothing."""
        try:
            return self.port.read(max(1, self.port.in_waiting))
        except (self.errors, OSError) as error:
            raise Gone(str(error)) from error

    def close(self):
        try:
            self.port.dtr = False
        except (self.errors, OSError):
            # The device has left first.
            pass
        self.port.close()


class Thread:
    """`join` raises what the function has raised."""

    def __init__(self, function):
        self.error = None

        def run():
            try:
                function()
            except Exception as error:
                self.error = error

        self.thread = threading.Thread(target=run, daemon=True)
        self.thread.start()

    def join(self):
        self.thread.join()
        if self.error:
            raise self.error


class System:
    now = staticmethod(time.monotonic)
    sleep = staticmethod(time.sleep)
    start_thread = Thread
    open_port = Port

    def __init__(self):
        backends = {'win32': Winusb, 'linux': Usbfs}
        if sys.platform not in backends:
            raise Missing(f'Windows or Linux, not {sys.platform}')
        self.backend = backends[sys.platform]
        self.has_serial = True

    def missing(self):
        """What the script needs and does not find."""
        missing = []
        if self.backend is Winusb:
            if sys.getwindowsversion()[:2] < (6, 3):
                missing.append('Windows 8.1 or later, which gives the device its driver')
            try:
                Winusb.libraries()
            except (OSError, AttributeError) as error:
                missing.append(f'WinUSB: {error}')
        elif not os.path.isdir('/sys/bus/usb/devices') or not os.path.isdir('/dev/bus/usb'):
            missing.append('/sys/bus/usb/devices and /dev/bus/usb')
        try:
            import serial
            if tuple(int(part) for part in serial.VERSION.split('.')[:2]) < (3, 5):
                raise ImportError(f'found {serial.VERSION}')
        except (ImportError, AttributeError) as error:
            self.has_serial = False
            missing.append(f'pyserial 3.5 or later ({error}); --steps without "serial" does not need it')
        return missing

    def find_device(self, note):
        """The device if it can be used. `note` gets what keeps the script from one that is there."""
        return self.backend.find(note)

    def find_port(self):
        from serial.tools import list_ports
        for port in list_ports.comports():
            if is_test_port(port.vid, port.pid, port.serial_number):
                return port.device
        return None


def is_test_port(vendor, product, serial):
    # Windows gives the serial number in capitals.
    return (vendor, product, (serial or '').lower()) == (VENDOR_ID, PORT_PRODUCT_ID, PORT_SERIAL)


class Log:
    def __init__(self, file, now):
        self.file = file
        self.now = now
        self.start = now()

    def __call__(self, line):
        line = f'{self.now() - self.start:8.3f}  {line}'
        print(line, flush=True)
        self.file.write(line + '\n')
        self.file.flush()


def steps_of(text):
    steps = text.split(',')
    unknown = set(steps) - set(RUN)
    if unknown:
        raise argparse.ArgumentTypeError(f'no such step: {", ".join(sorted(unknown))}')
    return steps


def parse_arguments(arguments):
    parser = argparse.ArgumentParser(description=__doc__, formatter_class=argparse.RawDescriptionHelpFormatter)
    parser.add_argument('--log', default='usb_self_test.log', help='default: %(default)s')
    parser.add_argument('--wait', type=float, default=120, help='seconds to wait for the device (default: %(default)s)')
    parser.add_argument('--recovery', type=float, default=45,
                        help='seconds to wait for the device after a step that has failed (default: %(default)s)')
    parser.add_argument('--steps', type=steps_of, default=list(RUN),
                        help='comma-separated, in this order (default: ' + ','.join(RUN) + ')')
    parser.add_argument('--load-seconds', type=int, choices=range(1, 256), default=5, metavar='1..255',
                        help='length of the step "load" (default: %(default)s)')
    parser.add_argument('--seed', type=int, default=1, help='for the random times and data (default: %(default)s)')
    return parser.parse_args(arguments)


def main(arguments=None, system=None):
    arguments = parse_arguments(arguments)
    try:
        system = system or System()
        missing = system.missing()
    except Missing as error:
        missing = [str(error)]
    else:
        if not system.has_serial and 'serial' not in arguments.steps:
            missing = [text for text in missing if 'pyserial' not in text]
    if missing:
        for text in missing:
            print(f'needs {text}', file=sys.stderr)
        return 2
    with open(arguments.log, 'w', encoding='utf-8') as file:
        log = Log(file, system.now)
        test = Test(system, arguments, log)
        try:
            status = test.run()
        except Missing as error:
            log(f'needs {error}')
            status = 2
        except (UsbError, StepFailed, ValueError) as error:
            log(f'stopped: {error!r}')
            test.report()
            status = 1
        finally:
            test.disconnect()
        log(f'exit status {status}')
        return status


if __name__ == '__main__':
    sys.exit(main())
