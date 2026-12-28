#!/usr/bin/env python3
"""Drives the console of a SAMD21 self-test over USB. See README.md, "Self-test console".

  status      asks once and prints the answer
  watch       asks without a pause until the test is over, and prints each new step
  abort       ends the test
  bootloader  ends the test, or leaves one that is over
  touch       the same with a close of the port at 1200 baud

The last three can wait for a step, for the end of the test, and for a time after that. Every test leaves USB by itself
in the end, so they pass only with a proof that the command did it: the record in the bootloader's drive (--drive), or
that the board has left sooner than the blinks after a test allow.

The script finds the port by its serial number, so it can start before the board does. It needs Python 3.8 or later and
the package pyserial 3.5 or later, on Windows or Linux.

Exit status: 0 if all went as expected, 1 if not, 2 if pyserial is missing, and 3 if the board has left and nothing
proves that the command did it.
"""
import argparse
import os
import struct
import sys
import time
import zlib

from usb_self_test import Gone, Port, Thread, TimedOut, UsbError

VENDOR_ID, PRODUCT_ID, SERIAL = 0x1209, 0x0004, 'self-test-console'
LEAVING = ('abort', 'bootloader', 'touch')

RESULT_ROW = 0x3FF00
HANG_FORMAT = '<4s I 4s 3I 36s I'
ABORTED = 'aborted by host'
# How long the board stays on USB after a test, in seconds. It is 4 and 0.8 (src/self_test.zig), less a margin.
BLINKS = {'passed': 3.5, 'failed': 0.7}
# A command waits for a quiet window of the test, which is well under a second, and the host needs some time to notice.
LEAVES_WITHIN = 3


class Unexpected(Exception):
    pass


class NotProven(Exception):
    """The board has left, or will leave, and the reason is unknown."""


def parse_status(line):
    """The fields of an answer to `status`, or None for another line."""
    fields = dict(part.split('=', 1) for part in line.split(' ') if '=' in part)
    return fields if set(fields) == {'test', 'step', 'console', 'state'} else None


class Lines:
    """The whole lines of what arrives in any pieces."""

    def __init__(self):
        self.rest = b''

    def add(self, data):
        *lines, self.rest = (self.rest + data).split(b'\r\n')
        return [line.decode('ascii', 'replace') for line in lines]


def find_row(uf2):
    """The 256 bytes of the result row, from a file CURRENT.UF2."""
    for start in range(0, len(uf2) - 511, 512):
        first, second, _, address, size = struct.unpack_from('<5I', uf2, start)
        if (first, second) != (0x0A324655, 0x9E5D5157):
            raise Unexpected('CURRENT.UF2 is damaged')
        if address <= RESULT_ROW < address + size:
            offset = start + 32 + RESULT_ROW - address
            return uf2[offset:offset + 256]
    raise Unexpected('CURRENT.UF2 does not have the result row')


def parse_hang(row):
    """The test's magic bytes, the number of its step, and the text. None if the row holds another record."""
    magic, _, test, step, _, _, text, checksum = struct.unpack_from(HANG_FORMAT, row)
    if magic != b'HG21':
        return None
    if zlib.crc32(row[:struct.calcsize(HANG_FORMAT) - 4]) != checksum:
        raise Unexpected('the hang record is damaged')
    return test.decode('ascii', 'replace'), step, text.rstrip(b'\0').decode('ascii', 'replace')


class Console:
    def __init__(self, system, arguments):
        self.system = system
        self.arguments = arguments
        self.start = system.now()
        self.port = None
        self.port_name = None
        self.lines = Lines()
        self.status = None
        self.answers = 0
        # The last request that was answered with `running`. The test has ended after it, if at all.
        self.running_at = None

    def log(self, line):
        print(f'{self.system.now() - self.start:8.3f}  {line}', flush=True)

    def open(self, rate=115200, name=None):
        """Waits for the board, unless `name` is the port that it had."""
        deadline = self.system.now() + self.arguments.wait
        while True:
            self.port_name = self.system.find_port(name or self.arguments.port)
            if name and not self.port_name:
                raise Gone(f'no {name}')
            try:
                if self.port_name:
                    # Longer than the silence that is allowed, so that `watch` says what is wrong.
                    self.port = self.system.open_port(self.port_name, rate, write_timeout=self.arguments.silence + 1)
                    self.lines = Lines()
                    return
            # Another program of the host may look at a new port first.
            except (OSError, UsbError) as error:
                if self.system.now() > deadline:
                    raise Unexpected(f'{self.port_name} does not open: {error}') from error
            if self.system.now() > deadline:
                raise Unexpected(f'no serial port with the serial number "{SERIAL}"')
            self.system.sleep(0.05)

    def close(self):
        if self.port:
            self.port.close()
        self.port = None

    def read(self):
        """The answers that have arrived. Keeps the newest status."""
        lines = self.lines.add(self.port.read())
        for line in lines:
            status = parse_status(line)
            if status:
                self.answers += 1
                last, self.status = self.status, status
                if last is None or (last['step'], last['state']) != (status['step'], status['state']):
                    self.log(line)
        return lines

    def ask(self, command):
        """The answer to one command."""
        asked_at = self.system.now()
        try:
            self.port.write(command.encode() + b'\n')
        except TimedOut as error:
            raise Unexpected(f'no answer to "{command}", and the port takes no more: {error}') from error
        deadline = self.system.now() + self.arguments.silence
        while self.system.now() < deadline:
            for line in self.read():
                if bool(parse_status(line)) != (command == 'status'):
                    continue
                if command == 'status' and self.state() == 'running':
                    self.running_at = asked_at
                return line
        raise Unexpected(f'no answer to "{command}"')

    def watch(self):
        """Asks for the status without a pause until the test is over."""
        done = False

        def send():
            while not done:
                self.port.write(b'status\n')

        sender = self.system.start_thread(send)
        try:
            silent = self.system.now() + self.arguments.silence
            while self.state() in (None, 'running'):
                answers = self.answers
                self.read()
                if self.answers != answers:
                    silent = self.system.now() + self.arguments.silence
                if self.system.now() > silent:
                    raise Unexpected('the test does not answer')
        except (Unexpected, UsbError):
            done = True
            try:
                sender.join()
            except UsbError as error:
                self.log(f'the last request: {error}')
            raise
        done = True
        sender.join()

    def state(self):
        return self.status['state'] if self.status else None

    def run_watch(self):
        start = self.system.now()
        self.watch()
        self.log(f'{self.answers} answers in {self.system.now() - start:.1f} s')
        self.close()
        # More than the blinks, and less than the watchdog, which would hide a console that does nothing.
        self.wait_until_gone(10)
        if self.state() != 'passed':
            raise Unexpected('the test has not passed')

    def leave(self, command):
        try:
            self.wait_for_the_moment()
            self.log(command)
            if command == 'touch':
                self.close()
                self.open(1200, self.port_name)
                # Opening can take long, so this says whether the test still runs.
                self.ask('status')
        except Gone as error:
            raise NotProven(f'the board has left before the command: {error}') from error
        answer = None if command == 'touch' else self.send(command)
        self.close()
        gone_at = self.wait_until_gone(LEAVES_WITHIN)
        if self.arguments.drive and self.check_record(answer):
            return
        self.check_time(gone_at)

    def wait_for_the_moment(self):
        # One request at a time, since a queue of them would delay the command.
        self.ask('status')
        step = self.arguments.at
        while (step or self.arguments.done) and self.status['step'] != step and self.state() == 'running':
            self.ask('status')
        if step and self.status['step'] != step:
            raise Unexpected(f'the test has ended without an answer from the step "{step}"')
        if self.arguments.after:
            self.system.sleep(self.arguments.after)
            self.ask('status')

    def send(self, command):
        """The answer, or None if the board was gone before it could be read."""
        was_running = self.state() == 'running'
        try:
            answer = self.ask(command)
            self.log(answer)
        except UsbError:
            answer = None
        over = 'nothing runs' if command == 'abort' else 'leaving'
        # The test can end between the status and the command, but not begin.
        if answer not in ((over, 'aborting', None) if was_running else (over, None)):
            raise Unexpected(f'the wrong answer to "{command}" after "state={self.state()}"')
        if command == 'abort' and (answer == over or not was_running):
            raise NotProven('the test was over, so there was nothing to abort. Abort one that runs')
        return answer

    def check_record(self, answer):
        """Whether the record in the drive proves that the host has ended the test."""
        row = find_row(self.read_drive())
        hang = parse_hang(row)
        if hang:
            test, step, text = hang
            self.log(f'{test} in step {step}: {text}')
            # The flash chip's test puts a note in front of it.
            if ABORTED in text and self.state() == 'running' and answer != 'leaving':
                return True
            raise Unexpected('that is not the record of a test that was ended here')
        self.log(f'the record of the test itself: {row[:4]!r}')
        if answer == 'aborting':
            raise Unexpected('the test has answered "aborting", but went on to its end')
        # The test was over when the board left. That does not say why it left.
        return False

    def check_time(self, gone_at):
        """Whether the board has left before its blinks can have been over. The time of a slow host only counts against
        a proof."""
        if self.running_at is None:
            raise NotProven('the test was over at the first answer, so nobody knows how long the board would have '
                            'stayed. Start the script while the test runs')
        # Nobody knows the result of a test that has ended after the last answer.
        stays = BLINKS.get(self.state(), min(BLINKS.values()))
        passed = gone_at - self.running_at
        if passed < stays:
            self.log(f'that was {passed:.3f} s after the test still ran, sooner than its blinks can end')
            return
        raise NotProven(f'the board has left {passed:.3f} s after the test still ran, and it can do so by itself after '
                        f'{stays} s. ' + self.hint())

    def hint(self):
        if self.state() == 'running':
            return ('Either the test has ended by itself just then, or the board has ignored the command. Repeat it in '
                    'an earlier step'
                    if self.arguments.drive else 'The record can prove it: use --drive')
        return ('Send the command sooner after the end' if self.state() == 'passed'
                else 'Use a test that passes, since its blinks last longer')

    def wait_until_gone(self, seconds):
        """Returns when the board was certainly gone."""
        deadline = self.system.now() + seconds
        while self.system.find_port(self.port_name):
            if self.system.now() > deadline:
                raise Unexpected(f'the board stays on USB for more than {seconds} s')
            self.system.sleep(0.02)
        self.log('the board has left USB')
        return self.system.now()

    def read_drive(self):
        path = os.path.join(self.arguments.drive, 'CURRENT.UF2')
        deadline = self.system.now() + 30
        while True:
            try:
                return self.system.read_file(path)
            except OSError as error:
                if self.system.now() > deadline:
                    raise Unexpected(f'no file {path}: {error}') from error
            self.system.sleep(0.5)

    def run(self):
        self.open()
        command = self.arguments.command
        if command == 'status':
            self.ask('status')
        elif command == 'watch':
            self.run_watch()
        else:
            self.leave(command)


class System:
    now = staticmethod(time.monotonic)
    sleep = staticmethod(time.sleep)
    start_thread = Thread
    open_port = Port

    def missing(self):
        try:
            import serial
            if tuple(int(part) for part in serial.VERSION.split('.')[:2]) < (3, 5):
                raise ImportError(f'found {serial.VERSION}')
        except (ImportError, AttributeError) as error:
            return f'pyserial 3.5 or later ({error})'
        return None

    def find_port(self, name=None):
        """The console's port. With `name`, only if it is that one."""
        from serial.tools import list_ports
        for port in list_ports.comports():
            if is_console(port.vid, port.pid, port.serial_number) and name in (None, port.device):
                return port.device
        return None

    def read_file(self, path):
        with open(path, 'rb') as file:
            return file.read()


def is_console(vendor, product, serial):
    # Windows gives the serial number in capitals.
    return (vendor, product, (serial or '').lower()) == (VENDOR_ID, PRODUCT_ID, SERIAL)


def parse_arguments(arguments):
    parser = argparse.ArgumentParser(description=__doc__, formatter_class=argparse.RawDescriptionHelpFormatter)
    parser.add_argument('command', choices=('status', 'watch') + LEAVING)
    parser.add_argument('--port', help='if several boards have a console')
    parser.add_argument('--wait', type=float, default=60, help='seconds to wait for the port (default: %(default)s)')
    parser.add_argument('--silence', type=float, default=3,
                        help='seconds without an answer after which the test counts as hung (default: %(default)s)')
    when = parser.add_mutually_exclusive_group()
    when.add_argument('--at', metavar='STEP', help='leave when the status names this step')
    when.add_argument('--done', action='store_true', help='leave when the test is over')
    parser.add_argument('--after', type=float, default=0, help='and then wait this many seconds (default: %(default)s)')
    parser.add_argument('--drive', help='where the drive of the bootloader appears, to prove with the record that the '
                                        'host has ended the test')
    return parser.parse_args(arguments)


def main(arguments=None, system=None):
    arguments = parse_arguments(arguments)
    system = system or System()
    missing = system.missing()
    if missing:
        print(f'needs {missing}', file=sys.stderr)
        return 2
    console = Console(system, arguments)
    try:
        console.run()
    except (Unexpected, UsbError) as error:
        console.log(f'stopped: {error}')
        return 1
    except NotProven as error:
        console.log(f'not proven: {error}')
        return 3
    finally:
        console.close()
    return 0


if __name__ == '__main__':
    sys.exit(main())
