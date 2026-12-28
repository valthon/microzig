#!/usr/bin/env python3
"""Replaces the image behind the serial loader of a Wio-E5 Development Kit, over its USB serial port.

    python upload.py PORT IMAGE.elf [--baud 115200]

PORT is COM7 or /dev/ttyUSB0, for example. IMAGE.elf is built for the board target wio_e5_dev_serial. The
speed is 9600 to 115200 baud, whatever the running image uses. Nothing else may be connected to the Grove
UART or to PB7 on the headers. Needs Python 3.8 or newer and pyserial.

docs/design/stm32wle5-serial-loader.md describes the loader and the steps taken here.
"""

import argparse
import struct
import sys
import time

FLASH_START = 0x08000000
FLASH_END = 0x08040000
IMAGE_START = 0x08002000
PAGE_SIZE = 2048
RAM_START = 0x20000000
RAM_END = 0x20010000

NOTE_SECTION = ".note.microzig.board"
BOARD = b"wio_e5_dev"

SYNC = b"\x7f"
ACK = b"\x79"
CHIP_ID = b"\x01\x04\x97"

BLOCK = 256
# How often 0x7F is repeated. A damaged session needs less than this to end.
SYNC_INTERVAL_S = 0.1
# How long to repeat it after each reset. The board listens for half a second.
SYNC_S = 1
RESETS = 3
ATTEMPTS = 4
READ_TIMEOUT_S = 0.1


class ImageError(Exception):
    """The file is not an image for this loader."""


class LoaderError(Exception):
    """The board did not answer as expected."""


def load_image(data):
    """The bytes from IMAGE_START on that the ELF file `data` puts into the flash."""
    try:
        return _load_image(data)
    except (struct.error, IndexError) as error:
        raise ImageError("the ELF file is damaged") from error


def _load_image(data):
    if data[:4] != b"\x7fELF":
        raise ImageError("not an ELF file")
    if data[4:6] != b"\x01\x01":
        raise ImageError("not a 32-bit little-endian ELF file")
    header = struct.unpack_from("<HHIIIIIHHHHHH", data, 16)
    kind, machine, _, _, segments, sections, _, _, segment_size, segment_count, section_size, section_count, names = header
    if kind != 2 or machine != 40:
        raise ImageError("not an executable for Arm")
    _check_board(data, [struct.unpack_from("<IIIIIIIIII", data, sections + i * section_size) for i in range(section_count)], names)

    stored = []
    for i in range(segment_count):
        kind, offset, _, address, size, _, flags, _ = struct.unpack_from("<IIIIIIII", data, segments + i * segment_size)
        # A segment without stored bytes only reserves RAM.
        if kind != 1 or size == 0:
            continue
        if address < IMAGE_START or address + size > FLASH_END:
            raise ImageError(
                f"it has bytes at 0x{address:08x}, outside 0x{IMAGE_START:08x} to 0x{FLASH_END:08x}. "
                "Build it for the board target wio_e5_dev_serial"
            )
        if offset + size > len(data):
            raise ImageError("the ELF file is damaged")
        stored.append((address, data[offset : offset + size], flags))
    if not stored:
        raise ImageError("it stores nothing in the flash")

    end = max(address + len(content) for address, content, _ in stored)
    image = bytearray(b"\xff" * ((end - IMAGE_START + 7) // 8 * 8))
    for address, content, _ in stored:
        image[address - IMAGE_START : address - IMAGE_START + len(content)] = content

    stack_pointer, reset = struct.unpack_from("<II", image)
    if stack_pointer % 8 or not RAM_START < stack_pointer <= RAM_END:
        raise ImageError(f"its first word, 0x{stack_pointer:08x}, is no stack pointer")
    executable = any(address <= reset - 1 < address + len(content) for address, content, flags in stored if flags & 1)
    if reset % 2 == 0 or not executable:
        raise ImageError(f"its reset vector, 0x{reset:08x}, does not point at code")
    return bytes(image)


def _check_board(data, sections, names):
    wanted = NOTE_SECTION.encode() + b"\0"
    if names < len(sections):
        for section in sections:
            name, offset, size = section[0], section[4], section[5]
            if data.startswith(wanted, sections[names][4] + name):
                name_size, text_size, _ = struct.unpack_from("<III", data, offset)
                text = offset + 12 + (name_size + 3) // 4 * 4
                if text + text_size <= offset + size and data[text : text + text_size] == BOARD:
                    return
                break
    raise ImageError("it is not an image for the Wio-E5 Development Kit")


def checksum(data):
    result = 0
    for byte in data:
        result ^= byte
    return bytes([result])


class Loader:
    def __init__(self, port, say=lambda text: print(text, flush=True), sleep=time.sleep, now=time.monotonic):
        self.port = port
        self.say = say
        self.sleep = sleep
        self.now = now
        # Only here: on Windows pyserial sets up the whole port again when this changes, and a USB serial chip
        # garbles what it receives meanwhile.
        port.timeout = READ_TIMEOUT_S

    def connect(self):
        """Resets the board, whatever its image does, and talks to the loader before that starts the image again."""
        while True:
            for _ in range(RESETS):
                # DTR reaches the reset pin through a capacitor, so it is the change that resets the chip.
                self.port.dtr = False
                self.sleep(0.05)
                self.port.dtr = True
                self.sleep(0.01)
                self.port.dtr = False
                end = self.now() + SYNC_S
                while self.now() < end:
                    # Not reset_input_buffer: on Linux its error for a port that is gone is no OSError.
                    self.port.read(self.port.in_waiting)
                    self.port.write(SYNC)
                    self.sleep(SYNC_INTERVAL_S)
                    # Text from an image can contain the same byte.
                    if self.port.read(self.port.in_waiting) == ACK:
                        return
            self.say("No answer. Is the loader installed? The button RST may help; this goes on trying. Ctrl+C ends it.")

    def receive(self, count, timeout):
        end = self.now() + timeout
        data = b""
        while len(data) < count:
            if self.now() >= end:
                raise LoaderError(f"{len(data)} of {count} bytes received")
            data += self.port.read(count - len(data))
        return data

    def expect_ack(self, timeout=2):
        answer = self.receive(1, timeout)
        if answer != ACK:
            raise LoaderError(f"answer 0x{answer[0]:02x} instead of an ACK")

    def command(self, code):
        self.port.write(bytes([code, code ^ 0xFF]))
        self.expect_ack()

    def send(self, argument, timeout=2):
        self.port.write(argument + checksum(argument))
        self.expect_ack(timeout)

    def get_id(self):
        self.command(0x02)
        answer = self.receive(len(CHIP_ID) + 1, 2)
        if answer != CHIP_ID + ACK:
            raise LoaderError(f"chip ID {answer.hex()}")

    def erase_image(self):
        self.command(0x44)
        pages = range((IMAGE_START - FLASH_START) // PAGE_SIZE, (FLASH_END - FLASH_START) // PAGE_SIZE)
        self.send(struct.pack(">H", len(pages) - 1) + b"".join(struct.pack(">H", page) for page in pages), timeout=10)

    def write(self, address, data):
        self.command(0x31)
        self.send(struct.pack(">I", address))
        self.send(bytes([len(data) - 1]) + data)

    def read(self, address, count):
        self.command(0x11)
        self.send(struct.pack(">I", address))
        self.port.write(bytes([count - 1, (count - 1) ^ 0xFF]))
        self.expect_ack()
        return self.receive(count, 2)

    def go(self):
        self.command(0x21)
        self.send(struct.pack(">I", IMAGE_START))

    def program(self, image, blocks):
        blocks = list(blocks)
        for offset in blocks:
            self.write(IMAGE_START + offset, image[offset : offset + BLOCK])
        for offset in blocks:
            data = image[offset : offset + BLOCK]
            if self.read(IMAGE_START + offset, len(data)) != data:
                raise LoaderError(f"wrong data at 0x{IMAGE_START + offset:08x}")

    def upload(self, image):
        for attempt in range(1, ATTEMPTS + 1):
            try:
                self.connect()
                self.get_id()
                self.say("Connected. Erasing.")
                self.erase_image()
                self.say(f"Writing {len(image)} bytes.")
                self.program(image, range(BLOCK, len(image), BLOCK))
                # The vectors come last: until then the loader starts nothing.
                self.program(image, [0])
                self.go()
                self.say("Done. The image runs.")
                return
            # The port raises OSError or a subclass, when a write times out for example.
            except (LoaderError, OSError) as error:
                self.say(f"Attempt {attempt} of {ATTEMPTS} failed: {error}.")
        raise LoaderError("the upload failed. The board may have no image now, so try again")


def main():
    parser = argparse.ArgumentParser(description=__doc__, formatter_class=argparse.RawDescriptionHelpFormatter)
    parser.add_argument("port")
    parser.add_argument("image")
    parser.add_argument("--baud", type=int, default=115200)
    args = parser.parse_args()

    try:
        with open(args.image, "rb") as file:
            image = load_image(file.read())
    except (OSError, ImageError) as error:
        sys.exit(f"{args.image}: {error}")

    import serial

    try:
        with serial.Serial(args.port, args.baud, parity=serial.PARITY_EVEN, write_timeout=5) as port:
            Loader(port).upload(image)
    except (OSError, LoaderError) as error:
        sys.exit(f"{args.port}: {error}")
    except KeyboardInterrupt:
        sys.exit("\nStopped.")


if __name__ == "__main__":
    main()
