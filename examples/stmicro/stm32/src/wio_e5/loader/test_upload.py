"""Host tests of upload.py: python -m unittest test_upload, in this directory."""

import struct
import unittest

import upload
from upload import IMAGE_START, ImageError, Loader, LoaderError, load_image

CODE = struct.pack("<II", 0x20008000, IMAGE_START + 0x101) + bytes(0xF8) + b"\x70\x47" * 100


def elf(segments, board=b"wio_e5_dev", machine=40, kind=2):
    """`segments` holds (address, stored bytes, bytes in memory, flags)."""
    note = struct.pack("<III", 9, len(board or b""), 1) + b"MicroZig\0\0\0\0" + (board or b"")
    names = b"\0.note.microzig.board\0" if board else b"\0.note.other\0"
    data = bytearray(52 + 32 * len(segments))
    programs = []
    for address, content, size, flags in segments:
        programs.append(struct.pack("<IIIIIIII", 1, len(data), 0x20000000, address, len(content), size, flags, 4))
        data += content
    note_at = len(data)
    data += note
    names_at = len(data)
    data += names
    sections_at = len(data)
    data += bytes(40)
    data += struct.pack("<IIIIIIIIII", 1, 7, 0, 0, note_at, len(note), 0, 0, 4, 0)
    data += struct.pack("<IIIIIIIIII", 0, 3, 0, 0, names_at, len(names), 0, 0, 1, 0)
    data[:16] = b"\x7fELF\x01\x01\x01" + bytes(9)
    data[16:52] = struct.pack("<HHIIIIIHHHHHH", kind, machine, 1, 0, 52, sections_at, 0, 52, 32, len(segments), 40, 3, 2)
    data[52 : 52 + 32 * len(segments)] = b"".join(programs)
    return bytes(data)


class Images(unittest.TestCase):
    def test_segments_become_one_block(self):
        gap = IMAGE_START + 0x1800
        image = load_image(elf([(IMAGE_START, CODE, len(CODE), 5), (gap, b"data!", 5, 6), (0x20000000, b"", 0x4000, 6)]))
        self.assertEqual(image[: len(CODE)], CODE)
        self.assertEqual(set(image[len(CODE) : 0x1800]), {0xFF})
        self.assertEqual(image[0x1800:], b"data!\xff\xff\xff")

    def test_refused_files(self):
        code = (IMAGE_START, CODE, len(CODE), 5)
        end = upload.FLASH_END
        for reason, data in {
            "not an ELF": b"raw bytes",
            "not a 32-bit": b"\x7fELF\x02\x01" + bytes(80),
            "damaged": elf([code])[:60],
            "for Arm": elf([code], machine=243),
            "executable": elf([code], kind=1),
            "not an image for the Wio-E5": elf([code], board=b"other_board"),
            "an image for the Wio-E5": elf([code], board=None),
            "outside": elf([(0x08000000, CODE, len(CODE), 5)]),
            "0x0803fffc": elf([code, (end - 4, bytes(8), 8, 6)]),
            "0x20000000": elf([code, (0x20000000, bytes(4), 4, 6)]),
            "stores nothing": elf([(IMAGE_START, b"", 64, 6)]),
            "no stack pointer": elf([(IMAGE_START, struct.pack("<I", 0x20010008) + CODE[4:], len(CODE), 5)]),
            "does not point at code": elf([(IMAGE_START, CODE, len(CODE), 4)]),
            "reset vector": elf([(IMAGE_START, CODE[:4] + struct.pack("<I", IMAGE_START + 0x100) + CODE[8:], len(CODE), 5)]),
        }.items():
            with self.subTest(reason), self.assertRaisesRegex(ImageError, reason):
                load_image(data)


class Board:
    """The serial port of a board with the loader. Time passes in `sleep`."""

    def __init__(self, listens=lambda time: True):
        self.flash = bytearray(b"\x00" * 0x40000)
        self.time = 0.0
        self.listens = listens
        self.connected = False
        self.argument = None
        self.output = b""
        self.writes = []
        self.erases = 0
        self.fail_write = None
        self.started = None
        self.timeout = None
        self.read_limit = None
        self.dtr_level = True
        self.resets = []

    # The parts of serial.Serial that Loader uses.
    @property
    def in_waiting(self):
        return len(self.output)

    @property
    def dtr(self):
        return self.dtr_level

    @dtr.setter
    def dtr(self, level):
        if level and not self.dtr_level:
            self.connected = False
            self.argument = None
            self.resets.append(self.time)
        self.dtr_level = level

    def read(self, count):
        count = min(count, self.read_limit or count)
        data, self.output = self.output[:count], self.output[count:]
        if not data and count:
            self.time += self.timeout
        return data

    def write(self, data):
        if not self.connected:
            if data == b"\x7f" and self.listens(self.time):
                self.connected = True
                self.output += b"\x79"
            elif data == b"\x7f":
                # Text of the running image.
                self.output += b"my"
            return
        if self.argument is None:
            self.output += b"\x79"
            code = data[0]
            assert data[1] == code ^ 0xFF
            if code == 0x02:
                self.output += b"\x01\x04\x97\x79"
            else:
                self.argument = (code, None)
            return
        code, address = self.argument
        if code == 0x11 and address is not None:
            assert data[1] == data[0] ^ 0xFF
            self.output += b"\x79" + self.flash[address : address + data[0] + 1]
            self.argument = None
            return
        body = data[:-1]
        assert upload.checksum(body) == data[-1:]
        self.output += b"\x79"
        if code == 0x44:
            count = struct.unpack_from(">H", body)[0] + 1
            self.erases += 1
            for page in struct.unpack(f">{count}H", body[2:]):
                self.flash[page * 2048 : (page + 1) * 2048] = b"\xff" * 2048
            self.argument = None
        elif address is None:
            address = struct.unpack(">I", body)[0] - 0x08000000
            if code == 0x21:
                self.started = address
                self.argument = None
            else:
                self.argument = (code, address)
        else:
            content = body[1:]
            assert len(content) == body[0] + 1
            self.argument = None
            if len(self.writes) == self.fail_write:
                self.fail_write = None
                self.output = b"\x1f"
                self.connected = False
                return
            assert set(self.flash[address : address + len(content)]) == {0xFF}
            self.flash[address : address + len(content)] = content
            self.writes.append(address)


def loader(board):
    lines = []

    def sleep(seconds):
        board.time += seconds

    return Loader(board, lines.append, sleep, lambda: board.time), lines


class Uploads(unittest.TestCase):
    image = bytes(range(256)) * 3 + b"12345678"

    def check(self, board):
        self.assertEqual(board.flash[0x2000 : 0x2000 + len(self.image)], self.image)
        self.assertEqual(set(board.flash[0x2000 + len(self.image) :]), {0xFF})
        self.assertEqual(set(board.flash[:0x2000]), {0})
        self.assertEqual(board.started, 0x2000)

    def test_vectors_come_last(self):
        board = Board()
        loader(board)[0].upload(self.image)
        self.assertEqual(board.writes, [0x2100, 0x2200, 0x2300, 0x2000])
        self.check(board)

    def test_a_failed_write_starts_over_with_an_erase(self):
        board = Board()
        board.fail_write = 2
        loader(board)[0].upload(self.image)
        self.assertEqual(board.erases, 2)
        self.check(board)

    def test_a_port_that_fails_starts_over_with_an_erase(self):
        board = Board()
        real_write = board.write
        # serial.SerialTimeoutException is an OSError.
        errors = [OSError("Write timeout"), OSError("Write timeout")]

        def write(data):
            # The second one comes while the tool asks for an answer again.
            if errors and len(board.writes) == 2:
                raise errors.pop()
            real_write(data)

        board.write = write
        loader(board)[0].upload(self.image)
        self.assertEqual(board.erases, 2)
        self.check(board)

    def test_answers_may_come_in_pieces(self):
        board = Board()
        board.read_limit = 7
        loader(board)[0].upload(self.image)
        self.assertEqual(board.erases, 1)
        self.check(board)

    def test_the_port_is_set_up_only_once(self):
        class Port(Board):
            def __setattr__(self, name, value):
                if name == "timeout" and getattr(self, name, None) is not None:
                    raise AssertionError("the port is set up again")
                super().__setattr__(name, value)

        board = Port()
        loader(board)[0].upload(self.image)
        self.check(board)

    def test_an_answer_that_never_comes_ends_the_attempt(self):
        board = Board()
        subject, _ = loader(board)
        with self.assertRaisesRegex(LoaderError, "0 of 4 bytes"):
            subject.receive(4, 2)
        self.assertAlmostEqual(board.time, 2, delta=0.2)

    def test_wrong_data_is_noticed(self):
        board = Board()
        real_write = board.write

        def write(data):
            real_write(data)
            if board.flash[0x2100] != 0xFF:
                board.flash[0x2100] = 0x55

        board.write = write
        with self.assertRaises(LoaderError):
            loader(board)[0].upload(self.image)
        self.assertIsNone(board.started)
        self.assertNotIn(0x2000, board.writes)

    def test_a_board_that_listens_only_after_a_reset(self):
        board = Board()
        board.listens = lambda time: board.resets and time - board.resets[-1] < 0.5
        subject, lines = loader(board)
        subject.connect()
        self.assertEqual(lines, [])
        self.assertEqual(len(board.resets), 1)
        self.assertLess(board.time, 0.2)

    def test_asks_for_the_button_when_nothing_else_helps(self):
        board = Board(lambda time: time > 5)
        subject, lines = loader(board)
        subject.connect()
        self.assertEqual(len(lines), 1)
        self.assertIn("RST", lines[0])


if __name__ == "__main__":
    unittest.main()
