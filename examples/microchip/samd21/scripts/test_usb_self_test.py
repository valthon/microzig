"""Tests of the host script's own logic. They need no device, no driver and no pyserial."""

import argparse
import contextlib
import ctypes
import io
import os
import struct
import sys
import tempfile
import types
import unittest
import unittest.mock
import zlib

import usb_self_test as script

EVERY_CHECK = (1 << len(script.CHECKS)) - 1


def make_record(**values):
    fields = {name: bytes(int(kind[:-1])) if kind.endswith('s') else 0 for name, kind in script.RECORD_FIELDS}
    fields.update(magic=b'US21', version=3, nominal_hz=48_000_000)
    fields.update(values)
    data = struct.pack(script.RECORD_FORMAT, *fields.values())[:-4]
    return data + struct.pack('<I', zlib.crc32(data))


class RecordTest(unittest.TestCase):
    def test_layout_is_the_size_of_the_record(self):
        self.assertEqual(struct.calcsize(script.RECORD_FORMAT), script.RECORD_SIZE)

    def test_round_trip(self):
        record = script.parse_record(make_record(clock_alone=3000, terminal_frames=77, before_reset=b'\1\2\3\4'))
        self.assertEqual((record['clock_alone'], record['terminal_frames'], record['before_reset']),
                         (3000, 77, b'\1\2\3\4'))

    def test_damaged_records_are_refused(self):
        good = make_record()
        wrong_magic = b'AB21' + good[4:]
        for data in (good[:-1], b'', wrong_magic, good[:20] + b'\1' + good[21:], make_record(version=2)):
            with self.assertRaises(ValueError):
                script.parse_record(data)

    def test_exit_status(self):
        for passed, failed, status in ((EVERY_CHECK, 0, 0), (EVERY_CHECK, 4, 1), (EVERY_CHECK & ~4, 0, 3),
                                       (0, 1, 1), (0, 0, 3)):
            record = script.parse_record(make_record(passed=passed, failed=failed))
            self.assertEqual(script.exit_status(record), status)

    def test_a_failure_hides_a_pass(self):
        record = script.parse_record(make_record(passed=0b11, failed=0b10))
        self.assertEqual(script.check_results(record), (['retire'], ['withdraw'], list(script.CHECKS[2:])))

    def test_description(self):
        text = '\n'.join(script.describe(script.parse_record(make_record(
            passed=EVERY_CHECK, changes_cycles=24, changes_samples=9, clock_alone=3_000_000, frame_cycles=4_812_000,
            late_cleared_samples=120, late_cleared_longest_kept=144, late_cleared_shortest_sent=156,
            late_set_longest_kept=480, longest_arm=0xffff, last_step=99))))
        self.assertIn('BKnRDY to RXSTP: at most 0.50 us in 9', text)
        self.assertIn('alone 48.000 MHz, with frames not measured', text)
        self.assertIn('by the host\'s frames +0.250 %', text)
        self.assertIn('after RXSTP: none sent up to 3.00 us, one after 3.25 us, of 120;', text)
        self.assertIn('still set none sent up to 10.00 us, nor later, of 0;', text)
        self.assertIn('by the driver: at most more than 1365.31 us with', text)
        self.assertIn('Last step: 99', text)

    def test_log_of_the_bus(self):
        lines = script.describe_log(struct.pack('<IHBB', 1500, 0b1001, 0x40, 2))
        self.assertEqual(lines, ['     1.500 ms  attach             reset: SUSPEND EORST'])


    def test_errors_of_the_device(self):
        lines = script.describe_troubles(
            b''.join(script.TROUBLE.pack(*entry) for entry in (
                (11, 0, 64, 7, 8, 0xfffffff7), (11, 1, 0, 9, 8, 0), (15, 2, 0, 2 << 16 | 5, 3 << 16 | 4, 0),
                (15, 3, 0, 5, 0x04030201, 5))))
        self.assertEqual(lines, [
            'halt: packet 7 of the host: 64 bytes, number 8, then 0xfffffff7',
            'halt: the host has sent 9 packets, 8 have come',
            'serial: frame 5 of session 2: number 4 of session 3',
            'serial: frame 5 of session 0: 0102030405000000'])


class PacketTest(unittest.TestCase):
    def last(self, count):
        return struct.pack('<2I', count, 0)

    def errors(self, *packets):
        checker = script.PacketChecker()
        checker.add(b''.join(packets))
        self.assertTrue(checker.done)
        return checker.errors

    def test_good_sequence(self):
        self.assertEqual(self.errors(*map(script.make_packet, range(5)), self.last(5)), 0)
        self.assertEqual(self.errors(self.last(0)), 0)

    def test_errors(self):
        packets = [script.make_packet(i) for i in range(5)]
        lost = packets[:2] + packets[3:]
        doubled = packets[:3] + packets[2:]
        damaged = packets[:2] + [packets[2][:-1] + b'\0'] + packets[3:]
        for name, sequence in (('lost', lost), ('doubled', doubled), ('damaged', damaged)):
            with self.subTest(name):
                self.assertGreater(self.errors(*sequence, self.last(5)), 0)
        self.assertEqual(self.errors(*packets, self.last(6)), 1)

    def test_the_log_has_the_first_errors(self):
        checker = script.PacketChecker()
        for number in range(0, 20, 2):
            checker.add(script.make_packet(number))
        self.assertEqual((checker.errors, len(checker.wrong)), (9, 4))
        self.assertEqual(checker.wrong[0], 'packet 1 of the device: wrong, 64 bytes 02000000fdfffffffdffffff')

    def test_nothing_may_follow_the_last_packet(self):
        checker = script.PacketChecker()
        checker.add(self.last(0))
        checker.add(script.make_packet(0))
        self.assertEqual(checker.errors, 1)


class FrameTest(unittest.TestCase):
    def test_frames_in_any_pieces(self):
        data = b''.join(script.make_frame(b'N', 7, number) for number in range(4))
        for size in (1, 3, 8, 64):
            checker = script.FrameChecker({6})
            for i in range(0, len(data), size):
                self.assertIsNone(checker.add(data[i:i + size]))
            self.assertEqual((checker.session, checker.expected, checker.errors), (7, 4, 0))

    def test_errors(self):
        frames = [script.make_frame(b'N', 7, number) for number in range(4)]
        for name, data in (('lost', frames[:1] + frames[2:]), ('another session', frames[:1] + [script.make_frame(b'N', 6, 1)]),
                           ('not from the start', frames[1:]), ('noise', [b'x'] + frames)):
            with self.subTest(name):
                checker = script.FrameChecker(set())
                checker.add(b''.join(data))
                self.assertGreater(checker.errors, 0)

    def test_noise_does_not_hide_what_follows(self):
        checker = script.FrameChecker(set())
        checker.add(b'xyz' + script.make_frame(b'N', 1, 0) + script.make_frame(b'N', 1, 1))
        self.assertEqual((checker.errors, checker.expected), (3, 2))
        self.assertIn('not a frame: 78797aa54e', checker.wrong[0])

    def test_a_start_that_may_be_missing(self):
        frames = b''.join(script.make_frame(b'N', 7, number) for number in range(5, 9))
        checker = script.FrameChecker(set(), may_miss_start=True)
        checker.add(b'xyz' + frames)
        self.assertEqual((checker.errors, checker.first, checker.expected), (0, 5, 9))
        # But nothing after that.
        checker.add(script.make_frame(b'N', 7, 10) + b'x' + script.make_frame(b'N', 7, 11))
        self.assertEqual(checker.errors, 2)
        self.assertEqual(checker.wrong[0], 'frame 9 of session 7: number 10')

    def test_data_of_an_older_session(self):
        checker = script.FrameChecker({7})
        checker.add(script.make_frame(b'N', 7, 0))
        self.assertEqual(checker.errors, 1)

    def test_record_after_the_frames(self):
        record = make_record()
        checker = script.FrameChecker(set())
        data = script.make_frame(b'N', 1, 0) + script.make_frame(b'R', 1, len(record)) + record
        self.assertEqual(checker.add(data), len(record))
        self.assertEqual((checker.data, checker.errors), (record, 0))


class ArgumentsTest(unittest.TestCase):
    def test_steps(self):
        self.assertEqual(script.steps_of('retire,serial'), ['retire', 'serial'])
        # `attach` is a step of the device alone.
        for text in ('', 'attach', 'retire,nothing'):
            with self.assertRaises(argparse.ArgumentTypeError):
                script.steps_of(text)
        self.assertEqual(script.parse_arguments([]).steps, list(script.RUN))

    def test_port(self):
        self.assertTrue(script.is_test_port(0x1209, 3, 'USB-SELF-TEST-SERIAL'))
        for port in ((0x1209, 2, 'usb-self-test-serial'), (0x1209, 3, 'usb-self-test'), (None, None, None)):
            self.assertFalse(script.is_test_port(*port))


class FakeSystem:
    """A host whose time passes only in `sleep`."""

    def __init__(self, device=None, missing=(), has_serial=True):
        self.time = 0
        self.device = device
        self.has_serial = has_serial
        self.what_is_missing = list(missing)

    def now(self):
        return self.time

    def sleep(self, seconds):
        self.time += seconds

    def missing(self):
        return list(self.what_is_missing)

    def find_device(self, note):
        return self.device


class FakeDevice:
    """A device in its idle state that answers the first `fails` requests with an error."""

    def __init__(self, error=None, fails=0, tells_stalls=True, sees_all=False):
        self.error = error
        self.fails = fails
        self.tells_stalls = tells_stalls
        self.sees_all = sees_all
        self.number = 0
        self.requests = []

    def answer(self, request):
        self.requests.append(request)
        if self.fails:
            self.fails -= 1
            raise self.error

    def control_out(self, request, value, data, timeout):
        if request == script.NUMBER and (self.sees_all or not self.fails):
            self.number = value
        self.answer(request)

    def control_in(self, request, value, length, timeout):
        if request == script.STATUS:
            return struct.pack('<BBHIII', script.STEPS.index('waiting'), script.IDLE, self.number, 0, 0, 0)
        self.answer(request)
        return b'' if request == script.TROUBLES else make_record()

    def close(self):
        pass


class FakeDll:
    """Functions of a Windows library. They give success, but for those that a test replaces."""

    def __init__(self, **functions):
        self.functions = functions

    def __getattr__(self, name):
        return self.functions.get(name, lambda *arguments: 1)


def fill(address, data, size):
    data = data[:size]
    ctypes.memmove(address, data, len(data))
    return len(data)


def winusb_of(answer=b'', strings=(script.PRODUCT, script.SERIAL), **functions):
    """The three libraries with one device, which gives `answer` to every transfer to the host."""

    def control_transfer(interface, setup, data, size, count, overlapped):
        if setup.request_type & 0x80:
            count._obj.value = fill(data, answer, size)
        return 1

    def read_pipe(interface, pipe, data, size, count, overlapped):
        count._obj.value = fill(data, answer, size)
        return 1

    def get_descriptor(interface, kind, index, language, data, size, count):
        descriptor = bytes(15) + b'\1\2\1' if kind == 1 else b'\0\3' + strings[index - 1].encode('utf-16-le')
        count._obj.value = fill(data, descriptor, size)
        return 1

    def initialize(handle, interface):
        interface._obj.value = 5
        return 1

    winusb = {'WinUsb_ControlTransfer': control_transfer, 'WinUsb_ReadPipe': read_pipe,
              'WinUsb_GetDescriptor': get_descriptor, 'WinUsb_Initialize': initialize, **functions}
    kernel32 = {'CreateFileW': lambda *arguments: 7, **functions}
    return FakeDll(**functions), FakeDll(**kernel32), FakeDll(**winusb)


@contextlib.contextmanager
def windows(libraries, paths=('path',), error=0):
    """Makes `Winusb` see these libraries and paths. `error` is what GetLastError gives."""
    with unittest.mock.patch.object(script.Winusb, '_libraries', libraries), \
            unittest.mock.patch.object(script.Winusb, 'paths', lambda *arguments: list(paths)), \
            unittest.mock.patch.object(ctypes, 'get_last_error', lambda: error, create=True):
        yield


class BackendTest(unittest.TestCase):
    """The host writes into the buffer during the call, so what was in it before must not be the result."""
    answer = bytes(range(1, 17))

    def check_reads(self, device):
        for length, expected in ((16, self.answer), (4, self.answer[:4]), (64, self.answer)):
            with self.subTest(length=length):
                self.assertEqual(device.control_in(script.STATUS, 0, length, 1000), expected)
                self.assertEqual(device.read(length, 1000), expected)

    def test_winusb(self):
        with windows(winusb_of(self.answer)):
            self.check_reads(script.Winusb('path'))

    def test_usbfs(self):
        def ioctl(file, request, transfer):
            return fill(transfer.data, self.answer, transfer.length)

        device = script.Usbfs.__new__(script.Usbfs)
        device.file = 3
        with unittest.mock.patch.dict(sys.modules, fcntl=types.SimpleNamespace(ioctl=ioctl)):
            self.check_reads(device)


class FindTest(unittest.TestCase):
    """Whatever keeps the script from a device that Windows lists is in the log, each reason once."""

    def log_of(self, libraries, seconds=3, **options):
        system = FakeSystem()
        system.find_device = script.Winusb.find
        lines = []
        test = script.Test(system, script.parse_arguments([]), lines.append)
        with windows(libraries, **options), self.assertRaises(script.StepFailed) as caught:
            test.connect(seconds)
        return lines, str(caught.exception)

    def test_a_device_that_does_not_open(self):
        for name, result in (('CreateFileW', ctypes.c_void_p(-1).value), ('WinUsb_Initialize', 0),
                             ('WinUsb_GetDescriptor', 0)):
            with self.subTest(name):
                closed = []
                lines, end = self.log_of(winusb_of(CloseHandle=closed.append, **{name: lambda *arguments: result}),
                                         error=5)
                self.assertEqual(len(lines), 1)
                self.assertIn('error 5', lines[0])
                self.assertIn('path', lines[0])
                self.assertIn('error 5', end)
                self.assertEqual(bool(closed), name != 'CreateFileW')

    def test_every_new_reason(self):
        errors = iter([5, 5, 32, 5] + [32] * 1000)
        libraries = winusb_of(CreateFileW=lambda *arguments: None)
        system = FakeSystem()
        system.find_device = script.Winusb.find
        lines = []
        test = script.Test(system, script.parse_arguments([]), lines.append)
        with windows(libraries), unittest.mock.patch.object(ctypes, 'get_last_error', lambda: next(errors)), \
                self.assertRaisesRegex(script.StepFailed, 'error 32'):
            test.connect(1)
        self.assertEqual(['error 5' in line for line in lines], [True, False])
        self.assertIn('error 32', lines[1])

    def test_unexpected_strings(self):
        lines, end = self.log_of(winusb_of(strings=('Another device', script.SERIAL)))
        self.assertEqual(len(lines), 1)
        self.assertIn('Another device', lines[0])
        self.assertIn('Another device', end)

    def test_a_device_that_leaves_while_it_is_opened(self):
        system = FakeSystem()
        system.find_device = unittest.mock.Mock(side_effect=script.Gone('no such device'))
        lines = []
        with self.assertRaisesRegex(script.StepFailed, 'no such device'):
            script.Test(system, script.parse_arguments([]), lines.append).connect(1)
        self.assertEqual(len(lines), 1)

    def test_a_device_that_is_not_listed(self):
        lines, end = self.log_of(winusb_of(), paths=())
        self.assertEqual(lines, [])
        self.assertIn('the host lists none', end)

    def test_errors_of_the_list(self):
        error = None

        def fails_with(number):
            def fail(*arguments):
                nonlocal error
                error = number
                return 0
            return fail

        def one_device(*arguments):
            return 1 if arguments[3] == 0 else fails_with(259)()

        class InterfaceData(ctypes.Structure):
            _fields_ = [('size', ctypes.c_uint32)]

        with unittest.mock.patch.object(script.Winusb, 'InterfaceData', InterfaceData, create=True), \
                unittest.mock.patch.object(ctypes, 'get_last_error', lambda: error, create=True):
            for functions in ({'SetupDiGetClassDevsW': lambda *arguments: fails_with(5)() or None},
                              {'SetupDiEnumDeviceInterfaces': fails_with(5)},
                              {'SetupDiEnumDeviceInterfaces': one_device,
                               'SetupDiGetDeviceInterfaceDetailW': fails_with(5)}):
                with self.subTest(functions), \
                        unittest.mock.patch.object(script.Winusb, '_libraries', winusb_of(**functions)):
                    notes = []
                    self.assertIsNone(script.Winusb.find(notes.append))
                    self.assertEqual(len(notes), 1)
                    self.assertIn('error 5', notes[0])

    def test_the_device(self):
        with windows(winusb_of()):
            notes = []
            self.assertIsInstance(script.Winusb.find(notes.append), script.Winusb)
        self.assertEqual(notes, [])


class FakePort:
    """The serial port of a device that sends a frame for each read and has passed every check."""
    sessions = 0

    def __init__(self, name, rate, dtr, late=b'', purged=0, lost=0):
        FakePort.sessions += 1
        self.session = FakePort.sessions
        self.dtr = dtr
        # The host drops the start of a session that begins with the open.
        self.number = purged if dtr else lost
        self.late = late
        self.pending = b''

    def start(self):
        assert not self.dtr
        self.dtr = True

    def write(self, data):
        _, kind, *_ = script.FRAME.unpack_from(data)
        if kind == b'F':
            record = make_record(passed=EVERY_CHECK)
            trouble = script.TROUBLE.pack(15, 2, 0, 0, 1, 0)
            self.pending = (self.late + script.make_frame(b'R', self.session, len(record)) + record
                            + script.make_frame(b'T', self.session, len(trouble)) + trouble)

    def read(self):
        assert self.dtr
        if self.pending:
            data, self.pending = self.pending, b''
            return data
        self.number += 1
        return script.make_frame(b'N', self.session, self.number - 1)

    def close(self):
        pass


class RunTest(unittest.TestCase):
    def run_script(self, system, *arguments):
        with tempfile.TemporaryDirectory() as directory, contextlib.redirect_stdout(io.StringIO()) as output, \
                contextlib.redirect_stderr(output):
            status = script.main(['--log', os.path.join(directory, 'log'), *arguments], system)
        return status, output.getvalue()

    def test_missing_requirements(self):
        status, text = self.run_script(FakeSystem(missing=['WinUSB']))
        self.assertEqual((status, text), (2, 'needs WinUSB\n'))
        system = FakeSystem(missing=['pyserial 3.5'], has_serial=False)
        self.assertEqual(self.run_script(system)[0], 2)
        # Without the last step it does not matter.
        self.assertEqual(self.run_script(system, '--steps', 'echo', '--wait', '1')[0], 1)

    def test_a_platform_without_usb_support(self):
        with unittest.mock.patch.object(script.sys, 'platform', 'darwin'):
            status, text = self.run_script(None)
        self.assertEqual(status, 2)
        self.assertIn('darwin', text)

    def test_a_device_that_the_user_may_not_open(self):
        node = '/dev/bus/usb/001/002'
        system = FakeSystem()
        system.find_device = lambda note: script.Usbfs('/sys/bus/usb/devices/1-1', node)
        real_open = os.open
        # The error comes from opening the device, or from claiming its interface.
        for may_open in (False, True):
            with self.subTest(may_open=may_open), tempfile.TemporaryFile() as file:
                descriptors = []

                def open_(path, *arguments, **options):
                    if path != node:
                        return real_open(path, *arguments, **options)
                    if may_open:
                        descriptors.append(os.dup(file.fileno()))
                        return descriptors[-1]
                    raise PermissionError(13, 'Permission denied')

                with unittest.mock.patch.object(os, 'open', open_), \
                        unittest.mock.patch.object(script.Usbfs, 'ioctl', side_effect=PermissionError(13, 'refused')):
                    status, text = self.run_script(system)
                self.assertEqual(status, 2)
                self.assertIn('udev', text)
                self.assertEqual(bool(descriptors), may_open)
                # The script has closed the device each time.
                for descriptor in descriptors:
                    with self.assertRaises(OSError):
                        os.fstat(descriptor)

    def test_a_device_that_the_user_may_open_a_moment_later(self):
        system = FakeSystem()

        def find_device(note):
            if system.time < 1:
                raise script.Missing('write access')
            return device

        device = FakeDevice()
        system.find_device = find_device
        test = script.Test(system, script.parse_arguments([]), lambda line: None)
        test.connect(10)
        self.assertIs(test.device, device)

    def run_terminal(self, **options):
        """The run of a device whose record says that everything has passed."""
        system = FakeSystem(FakeDevice())
        system.find_port = lambda: 'port'

        def open_port(name, rate, dtr):
            port = FakePort(name, rate, dtr, **options)
            read = port.read

            def slow_read():
                system.time += 0.05
                return read()

            port.read = slow_read
            return port

        system.open_port = open_port
        return self.run_script(system, '--steps', 'serial')

    def test_terminal(self):
        status, text = self.run_terminal()
        self.assertEqual(status, 0)
        self.assertIn('the device: serial: frame 0 of session 0: number 1', text)

    def test_the_host_may_drop_the_start_of_a_session_only_at_its_open(self):
        status, text = self.run_terminal(purged=8)
        self.assertEqual(status, 0)
        self.assertIn('DTR at the open, sent', text)
        self.assertIn('received from 8 to', text)
        status, text = self.run_terminal(lost=8)
        self.assertEqual(status, 1)
        self.assertIn('number 8', text)

    def test_an_error_after_the_device_got_the_count_of_errors(self):
        status, text = self.run_terminal(late=b'x')
        self.assertEqual(status, 1)
        self.assertIn('Troubles: serial: 1 error', text)

    def test_no_device(self):
        system = FakeSystem()
        status, text = self.run_script(system, '--wait', '3')
        self.assertEqual(status, 1)
        self.assertIn('no device', text)
        self.assertLess(system.time, 4)

    def number_after_abandoned(self, device):
        system = FakeSystem(device)
        test = script.Test(system, script.parse_arguments([]), lambda line: None)
        test.device = device
        return test.send_number_after_abandoned(), system.time

    def test_a_request_that_was_not_seen_is_repeated(self):
        self.assertEqual(self.number_after_abandoned(FakeDevice(script.Failed(), 3))[0], 0)
        self.assertEqual(self.number_after_abandoned(FakeDevice(script.Stalled(), 3, tells_stalls=False))[0], 0)
        self.assertEqual(self.number_after_abandoned(FakeDevice(script.TimedOut(), 1)), (0, 0.005))
        errors, time = self.number_after_abandoned(FakeDevice(script.Failed(), 1000))
        self.assertEqual(errors, 1)
        self.assertLess(time, 1.1)

    def test_a_wrong_answer_after_an_abandoned_request_is_an_error(self):
        self.assertEqual(self.number_after_abandoned(FakeDevice(script.Stalled(), 1)), (1, 0))
        self.assertEqual(self.number_after_abandoned(FakeDevice(script.TimedOut(), 1, sees_all=True)), (1, 0))

    def test_a_time_out_that_the_host_reports_as_a_success(self):
        system = FakeSystem()
        device = FakeDevice()
        send = device.control_out

        def slow_send(request, value, data, timeout):
            system.time += timeout / 1000
            send(request, value, data, timeout)

        test = script.Test(system, script.parse_arguments([]), lambda line: None)
        test.device = device
        test.send_number()
        device.control_out = slow_send
        with self.assertRaises(script.TimedOut):
            test.send_number()


if __name__ == '__main__':
    unittest.main()
