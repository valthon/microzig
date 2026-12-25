import io
import struct
import unittest

from rail_measure import packets, summarize


def pad(data):
    return data + bytes(-len(data) % 4)


def block(kind, body):
    size = len(body) + 12
    return struct.pack("<II", kind, size) + body + struct.pack("<I", size)


def field(kind, data):
    return struct.pack("<HH", kind, len(data)) + pad(data)


def capture_header():
    return block(0x0A0D0D0A, struct.pack("<IHHq", 0x1A2B3C4D, 1, 0, -1)) + block(
        1, struct.pack("<HHI", 283, 0, 187) + field(9, b"\x06")
    )


def epb(stamp, mac, rssi=-70, bad=False):
    tap = (field(0, b"\x01") + field(1, struct.pack("<f", rssi)) +
           field(3, b"\x19\x00\x00") + field(5, struct.pack("<Q", stamp * 1000)))
    data = struct.pack("<BBH", 0, 0, len(tap) + 4) + tap + mac + bytes(2)
    flags = 1 | ((1 << 24) if bad else 0)
    return block(6, struct.pack("<IIIII", 0, stamp >> 32, stamp & 0xFFFFFFFF, len(data), len(data)) +
                 pad(data) + field(2, struct.pack("<I", flags)))


def frame(phase, setting, seq):
    return (bytes.fromhex("01 88") + bytes([seq]) + bytes.fromhex("ff ff ff ff 47 4d 24 00") +
            b"RM24" + struct.pack("<BBIH", phase, setting, 1, seq))


def peer(seq):
    return bytes.fromhex("41 88") + bytes([seq]) + bytes.fromhex("34 12 ff ff 01 00") + b"coex"


class MeasureTest(unittest.TestCase):
    def test_summary(self):
        capture = capture_header()
        stamp = 5_000_000_000
        capture += epb(stamp, frame(1, 95, 0))
        capture += epb(stamp + 5_999_940, frame(1, 95, 30))
        capture += epb(stamp + 11_999_880, frame(1, 95, 60))
        capture += epb(stamp + 12_000_000, frame(2, 0, 0), -60)
        capture += epb(stamp + 12_200_000, frame(2, 1, 1), -80)
        capture += epb(stamp + 12_300_000, frame(2, 1, 2), -110, bad=True)
        capture += epb(stamp + 13_000_000, frame(3, 0, 0))
        capture += epb(stamp + 13_250_000, peer(255))
        capture += epb(stamp + 14_250_000, peer(0))
        capture += epb(stamp + 14_500_000, frame(3, 0, 2))
        capture += epb(stamp + 15_000_000, frame(4, 0, 0))
        log = io.StringIO("""UART prefix MEASURE HFXO_BASE 1 95 135 95
MEASURE LFXO_BASE 1 44
MEASURE LFXO 1 44 -45000
MEASURE LFXO 1 48 -9000
MEASURE TX hfxo 95 1 0 4290000000
MEASURE TX hfxo 95 1 30 1032704
MEASURE TX hfxo 95 1 60 7032704
MEASURE RX antenna 0 1 254 -64
MEASURE RX loss 0 1 255 -62
MEASURE TX loss 0 1 0 8000000
MEASURE TX loss 0 1 1 8200000
MEASURE TX loss 0 1 2 8400000
MEASURE LINK loss 1 3
""")
        output = io.StringIO()
        summarize(io.BytesIO(capture), log, output)
        report = output.getvalue()
        for expected in ("+10.000", "preamble capture", "hfxo_tuning=95", "lfxo_tuning=48",
                         "-60.0", "-64.0", "-80.0", "2/3 captured, 1 missing",
                         "1/2 seen by MG24, 1 missing"):
            self.assertIn(expected, report)
        self.assertNotIn("-110", report)

        # A log that lost a TX record cannot give a loss figure.
        output = io.StringIO()
        partial = log.getvalue().replace("MEASURE TX loss 0 1 1 8200000\n", "")
        summarize(io.BytesIO(capture), io.StringIO(partial), output)
        self.assertIn("full loss interval unavailable", output.getvalue())

    def test_rejects_two_runs(self):
        capture = capture_header() + epb(1_000_000, frame(3, 0, 5))
        for again in (frame(3, 0, 5), frame(3, 0, 0), frame(1, 87, 0)):
            with self.assertRaisesRegex(ValueError, "capture spans a reset"):
                summarize(io.BytesIO(capture + epb(9_000_000, again)), io.StringIO(), io.StringIO())
        log = io.StringIO("MEASURE LOOP 0\nMEASURE LOOP 1\nMEASURE LOOP 0\n")
        with self.assertRaisesRegex(ValueError, "log spans a reset"):
            summarize(io.BytesIO(capture), log, io.StringIO())

    def test_rejects_truncated_block(self):
        with self.assertRaisesRegex(ValueError, "truncated"):
            list(packets(io.BytesIO(capture_header()[:-1])))


if __name__ == "__main__":
    unittest.main()
