"""Tests of the console script's own logic. They need no board and no pyserial."""

import contextlib
import io
import itertools
import struct
import types
import unittest
import unittest.mock
import zlib

import self_test_console as script
from usb_self_test import Gone, Port, TimedOut


def make_hang(text=b'aborted by host', step=4):
    data = struct.pack(script.HANG_FORMAT, b'HG21', 2, b'UA21', step, 0x20, 0, text, 0)[:-4]
    return (data + struct.pack('<I', zlib.crc32(data))).ljust(256, b'\xff')


def make_uf2(row, start=0x3FE00):
    """A block of 256 bytes for each part of the flash, as the bootloader makes them."""
    blocks = []
    for address in range(start, 0x40000, 256):
        payload = row if address == script.RESULT_ROW else bytes(256)
        head = struct.pack('<8I', 0x0A324655, 0x9E5D5157, 0x2000, address, 256, 0, 0, 0x68ED2B88)
        blocks.append((head + payload).ljust(508, b'\0') + struct.pack('<I', 0x0AB16F30))
    return b''.join(blocks)


class RecordTest(unittest.TestCase):
    def test_status(self):
        self.assertEqual(script.parse_status('test=uart step=rate console=windows state=running'),
                         {'test': 'uart', 'step': 'rate', 'console': 'windows', 'state': 'running'})
        for line in ('', 'aborting', 'commands: status, abort, bootloader', 'test=uart step=rate'):
            self.assertIsNone(script.parse_status(line))

    def test_lines_in_any_pieces(self):
        data = b'one\r\n\r\ntwo\r\nthr'
        for size in range(1, len(data) + 1):
            lines = script.Lines()
            found = [line for i in range(0, len(data), size) for line in lines.add(data[i:i + size])]
            self.assertEqual((found, lines.rest), (['one', '', 'two'], b'thr'))

    def test_row(self):
        row = make_hang()
        self.assertEqual(script.find_row(make_uf2(row)), row)
        for data in (b'', make_uf2(row)[:512], b'x' + make_uf2(row)[1:]):
            with self.assertRaises(script.Unexpected):
                script.find_row(data)

    def test_hang_record(self):
        self.assertEqual(script.parse_hang(make_hang()), ('UA21', 4, 'aborted by host'))
        self.assertIsNone(script.parse_hang(b'UA21'.ljust(256, b'\0')))
        with self.assertRaises(script.Unexpected):
            script.parse_hang(make_hang()[:20] + b'\1' + make_hang()[21:])

    def test_port(self):
        self.assertTrue(script.is_console(0x1209, 4, 'SELF-TEST-CONSOLE'))
        for port in ((0x1209, 3, 'self-test-console'), (0x1209, 4, 'usb-self-test'), (None, None, None)):
            self.assertFalse(script.is_console(*port))

    def test_errors_of_a_write(self):
        class SerialException(OSError):
            pass

        class SerialTimeoutException(SerialException):
            pass

        serial = types.SimpleNamespace(SerialException=SerialException, SerialTimeoutException=SerialTimeoutException,
                                       Serial=unittest.mock.Mock())
        with unittest.mock.patch.dict('sys.modules', serial=serial):
            port = Port('COM9', 115200, write_timeout=7)
        self.assertEqual(serial.Serial.call_args.kwargs['write_timeout'], 7)
        for error, expected in ((SerialTimeoutException, TimedOut), (SerialException, Gone)):
            port.port.write.side_effect = error
            with self.assertRaises(expected):
                port.write(b'')


class Board:
    """A test with the steps `one`, `two` and `blink`. The first two last for a second each. The time passes only in
    `sleep` and `read`, and in the calls of a slow host."""

    has_pyserial = True

    def __init__(self, appears=0.5, hangs_at=None, crashes_in=None, keeps_usb=False, ignores=None, ignores_touch=False,
                 answers=True, ends_at_command=False, blinks_for=4, reopens_in=0.05, reads_in=0.02, notices_in=0,
                 starts_at=0):
        self.time = starts_at
        self.appears = appears
        self.over_at = appears + 2
        self.hangs_at = hangs_at
        self.crashes_in = crashes_in
        self.keeps_usb = keeps_usb
        # A command that does nothing: 'answers' to it all the same, or 'silent'.
        self.ignores = ignores
        self.ignores_touch = ignores_touch or bool(ignores)
        # Whether the host can still read the last answer.
        self.answers = answers
        self.ends_at_command = ends_at_command
        self.blinks_for = blinks_for
        self.reopens_in = reopens_in
        self.reads_in = reads_in
        self.notices_in = notices_in
        self.write_timeouts = []
        self.gone_at = None
        self.row = None
        self.is_flooded = False

    # The board

    def step(self):
        steps = ('one', 'two', 'blink')
        step = 'blink' if self.time >= self.over_at else 'one' if self.time < self.appears + 1 else 'two'
        return self.hangs_at if self.hangs_at and steps.index(step) > steps.index(self.hangs_at) else step

    def is_done(self):
        return self.step() == 'blink'

    def state(self):
        return 'running' if not self.is_done() else 'passed' if self.blinks_for == 4 else 'failed'

    def is_there(self):
        if self.is_done() and self.time > self.over_at + self.blinks_for:
            self.leave(self.over_at + self.blinks_for)
        return self.time >= self.appears and (self.gone_at is None or self.keeps_usb)

    def leave(self, at=None):
        if self.gone_at is None:
            self.gone_at = self.time if at is None else at
            text = b'panic' if self.crashes_in else b'aborted by host'
            self.row = b'UA21'.ljust(256, b'\0') if self.is_done() else make_hang(text, 1 if self.step() == 'one' else 2)

    def end_now(self):
        if self.ends_at_command and not self.is_done():
            self.over_at = self.time

    def answer(self, line):
        if self.step() == self.hangs_at:
            return b''
        if line == b'status':
            return f'test=uart step={self.step()} console=windows state={self.state()}\r\n'.encode()
        self.end_now()
        if self.ignores == 'silent':
            return b''
        if line == b'abort' and self.is_done():
            return b'nothing runs\r\n'
        answer = b'leaving\r\n' if self.is_done() else b'aborting\r\n'
        if not self.ignores:
            self.leave()
            if not self.answers:
                raise Gone('detached')
        return answer

    # The host

    def now(self):
        return self.time

    def sleep(self, seconds):
        self.time += seconds

    def missing(self):
        return None if self.has_pyserial else 'pyserial'

    def find_port(self, name=None):
        is_there = self.is_there() or self.gone_at is not None and self.time < self.gone_at + self.notices_in
        return 'COM9' if is_there and name in (None, 'COM9') else None

    def open_port(self, name, rate, dtr=True, write_timeout=2):
        # The parameters of `Port`.
        assert dtr is True
        # A host needs some time for this.
        self.sleep(self.reopens_in if self.write_timeouts else 0.05)
        self.write_timeouts.append(write_timeout)
        if not self.is_there():
            raise OSError('no such port')
        return BoardPort(self, rate, write_timeout)

    def start_thread(self, function):
        return BoardThread(self)

    def read_file(self, path):
        if self.gone_at is None or self.time < self.gone_at + 3:
            raise OSError('no such drive')
        return make_uf2(self.row)


class BoardPort:
    def __init__(self, board, rate, write_timeout):
        self.board = board
        self.rate = rate
        self.write_timeout = write_timeout
        self.data = b''

    def write(self, data):
        if not self.board.is_there():
            raise Gone('detached')
        if self.board.step() == self.board.hangs_at and not self.board.is_flooded:
            # The hang has left the endpoint full.
            self.board.sleep(self.write_timeout)
            raise TimedOut('Write timeout')
        for line in data.split(b'\n')[:-1]:
            self.data += self.board.answer(line)

    def read(self):
        self.board.sleep(self.board.reads_in)
        if self.board.is_flooded:
            self.write(b'status\n')
        if not self.data and not self.board.is_there():
            raise Gone('detached')
        data, self.data = self.data, b''
        return data

    def close(self):
        if self.rate == 1200 and self.board.is_there():
            self.board.end_now()
            if not self.board.ignores_touch:
                self.board.leave()


class BoardThread:
    """Stands for the loop that writes: one write for each read of the other side."""

    def __init__(self, board):
        self.board = board
        board.is_flooded = True

    def join(self):
        self.board.is_flooded = False
        if self.board.step() == self.board.hangs_at:
            raise TimedOut('Write timeout')


class RunTest(unittest.TestCase):
    def run_script(self, board, *arguments):
        with contextlib.redirect_stdout(io.StringIO()) as output, contextlib.redirect_stderr(output):
            status = script.main(list(arguments), board)
        return status, output.getvalue()

    def test_pyserial_is_missing(self):
        board = Board()
        board.has_pyserial = False
        self.assertEqual(self.run_script(board, 'status'), (2, 'needs pyserial\n'))

    def test_no_board(self):
        board = Board(appears=1000)
        status, text = self.run_script(board, 'status', '--wait', '5')
        self.assertEqual(status, 1)
        self.assertIn('no serial port', text)
        self.assertLess(board.time, 6)

    def test_status(self):
        status, text = self.run_script(Board(), 'status')
        self.assertEqual(status, 0)
        self.assertIn('test=uart step=one console=windows state=running', text)

    def test_watch(self):
        status, text = self.run_script(Board(), 'watch')
        self.assertEqual(status, 0)
        for step in ('one', 'two', 'blink'):
            self.assertEqual(text.count(f'step={step} '), 1)
        self.assertIn('state=passed', text)
        self.assertIn('the board has left USB', text)

    def test_watch_of_a_test_that_fails(self):
        status, text = self.run_script(Board(blinks_for=0.8), 'watch')
        self.assertEqual(status, 1)
        self.assertIn('the test has not passed', text)

    def test_a_test_that_hangs(self):
        for command in ('watch', 'abort'):
            status, text = self.run_script(Board(hangs_at='two'), command, *(('--at', 'blink') if command == 'abort' else ()))
            self.assertEqual(status, 1)
            self.assertIn('no answer' if command == 'abort' else 'does not answer', text)

    # The verdict about each command. The first two columns say when the board gets it, and the last two are the exit
    # status with the record and without. With --done the script has seen the test run, unless it started too late.
    RUNNING = dict(options=())
    AT_STEP = dict(options=('--at', 'two'))
    PASSED = dict(options=('--done',))
    FAILED = dict(options=('--done',), blinks_for=0.8)
    ENDED = dict(options=(), ends_at_command=True)
    ENDED_FAILED = dict(options=(), ends_at_command=True, blinks_for=0.8)
    TOO_LATE = dict(options=(), starts_at=3)
    TABLE = (
        ('abort', RUNNING, 0, 0), ('bootloader', RUNNING, 0, 0), ('touch', RUNNING, 0, 0),
        ('abort', AT_STEP, 0, 0), ('bootloader', AT_STEP, 0, 0), ('touch', AT_STEP, 0, 0),
        # There is nothing to abort.
        ('abort', PASSED, 3, 3), ('bootloader', PASSED, 0, 0), ('touch', PASSED, 0, 0),
        ('abort', FAILED, 3, 3), ('bootloader', FAILED, 0, 0), ('touch', FAILED, 0, 0),
        ('abort', ENDED, 3, 3), ('bootloader', ENDED, 0, 0), ('touch', ENDED, 0, 0),
        ('abort', ENDED_FAILED, 3, 3), ('bootloader', ENDED_FAILED, 0, 0), ('touch', ENDED_FAILED, 0, 0),
        # Nobody knows when the blinks have begun.
        ('abort', TOO_LATE, 3, 3), ('bootloader', TOO_LATE, 3, 3), ('touch', TOO_LATE, 3, 3),
    )

    def rows(self):
        for command, when, *expected in self.TABLE:
            for drive, status in zip((('--drive', 'E:'), ()), expected):
                yield command, {name: value for name, value in when.items() if name != 'options'}, when['options'] + drive, status

    def test_verdicts(self):
        for (command, when, options, expected), answers in itertools.product(self.rows(), (True, False)):
            with self.subTest(command=command, when=when, options=options, answers=answers):
                status, text = self.run_script(Board(answers=answers, **when), command, *options)
                self.assertEqual(status, expected, text)
                self.assertEqual('not proven' in text, expected == 3)

    def test_verdicts_of_a_slow_host(self):
        for command, when, options, expected in self.rows():
            with self.subTest(command=command, when=when, options=options):
                board = Board(reopens_in=0.4, notices_in=0.5, **when)
                status, text = self.run_script(board, command, *options)
                # To open the port again takes too long for the blinks after a failure.
                is_too_slow = command == 'touch' and when == {'blinks_for': 0.8}
                self.assertEqual(status, 3 if is_too_slow else expected, text)

    def test_no_verdict_passes_a_board_that_ignores_the_command(self):
        """At any time, with any host, whether it answers or not."""
        commands = [row for row in self.rows() if row[1] in ({}, {'ends_at_command': True}, {'starts_at': 3})]
        hosts = ({}, {'reopens_in': 0.4, 'notices_in': 0.5}, {'reads_in': 0.4})
        found = set()
        for (command, when, options, _), ignores, blinks_for, host in itertools.product(
                commands, ('answers', 'silent'), (4, 0.8), hosts):
            for after in range(60):
                board = Board(ignores=ignores, blinks_for=blinks_for, **when, **host)
                status, text = self.run_script(board, command, *options, '--after', str(after / 10))
                found.add(status)
                if status not in (1, 3):
                    self.fail(f'{command} {options} {when} {ignores} {blinks_for} {host} {after}: {status}\n{text}')
        self.assertEqual(found, {1, 3})

    def test_a_board_that_shows_that_it_ignores_the_command(self):
        for arguments, options, reason in (
                (('abort',), dict(ignores='silent'), 'no answer to "abort"'),
                (('abort', '--at', 'two', '--after', '0.5', '--drive', 'E:'), dict(ignores='answers', blinks_for=0.8),
                 'went on to its end'),
                (('touch',), dict(ignores_touch=True), 'stays on USB'),
                (('bootloader', '--done'), dict(ignores='answers'), 'stays on USB')):
            with self.subTest(arguments=arguments):
                status, text = self.run_script(Board(**options), *arguments)
                self.assertEqual(status, 1, text)
                self.assertIn(reason, text)

    def test_a_working_board_is_never_accused(self):
        for (command, when, options, _), after in itertools.product(self.rows(), range(0, 60, 3)):
            board = Board(reopens_in=0.4, notices_in=0.5, **when)
            status, text = self.run_script(board, command, *options, '--after', str(after / 10))
            self.assertIn(status, (0, 3), f'{command} {options} {when} {after}: {text}')

    def test_a_wrong_answer(self):
        for command, answer, options in (('abort', b'leaving', ()), ('bootloader', b'nothing runs', ()),
                                         ('bootloader', b'aborting', ('--done',)), ('abort', b'aborting', ('--done',)),
                                         ('abort', b'commands: status, abort, bootloader', ())):
            with self.subTest(command=command, answer=answer):
                board = Board()
                right = board.answer
                board.answer = lambda line: right(line) if line == b'status' else answer + b'\r\n'
                status, text = self.run_script(board, command, *options)
                self.assertEqual(status, 1)
                self.assertIn('the wrong answer', text)

    def test_a_record_that_does_not_fit(self):
        # The test panics at the moment of the command, and the time alone would be a proof.
        status, text = self.run_script(Board(crashes_in='one'), 'touch', '--drive', 'E:')
        self.assertEqual(status, 1)
        self.assertIn('UA21 in step 1: panic', text)
        self.assertIn('not the record of a test that was ended', text)

    def test_a_board_that_leaves_before_the_command(self):
        for board, options in ((Board(blinks_for=0.8, reopens_in=1), ('--done',)), (Board(), ('--after', '9'))):
            status, text = self.run_script(board, 'touch', *options)
            self.assertEqual(status, 3)
            self.assertIn('has left before the command', text)

    def test_another_port_is_not_the_console(self):
        # The script could not see it leave.
        status, text = self.run_script(Board(), 'abort', '--port', 'COM7', '--wait', '1')
        self.assertEqual(status, 1)
        self.assertIn('no serial port', text)

    def test_a_write_waits_for_longer_than_a_test_may_be_silent(self):
        for arguments, silence in (((), 3), (('--silence', '8'), 8)):
            board = Board()
            self.assertEqual(self.run_script(board, 'touch', *arguments)[0], 0)
            self.assertEqual(len(board.write_timeouts), 2)
            self.assertGreater(min(board.write_timeouts), silence)

    def test_a_board_that_stays(self):
        status, text = self.run_script(Board(keeps_usb=True), 'abort')
        self.assertEqual(status, 1)
        self.assertIn('stays on USB', text)

    def test_a_step_that_does_not_come(self):
        status, text = self.run_script(Board(), 'abort', '--at', 'three')
        self.assertEqual(status, 1)
        self.assertIn('without an answer from the step "three"', text)


if __name__ == '__main__':
    unittest.main()
