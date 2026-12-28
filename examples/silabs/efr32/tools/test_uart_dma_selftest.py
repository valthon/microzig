import unittest
from unittest.mock import Mock, patch

import uart_dma_selftest as uart


class RateTest(unittest.TestCase):
    def bridge(self, reply):
        port = Mock(baudrate=115200)
        request = uart.frame("B", 3)
        port.write.return_value = len(request)
        port.read.return_value = request
        port.readline.return_value = reply
        return port

    def test_echo_alone_or_wrong_answer_keeps_old_rate(self):
        for reply in (b"", b"BAUD 921600", b"BAUD 460800\n", b"1 2 3 4 5\n"):
            port = self.bridge(reply)
            with self.assertRaises(OSError):
                uart.set_rate(port, 921600)
            self.assertEqual(port.baudrate, 115200)

    @patch("uart_dma_selftest.time.monotonic", side_effect=[1, 4])
    def test_late_answer_does_not_switch_rate(self, _clock):
        port = self.bridge(b"BAUD 921600\n")
        with self.assertRaises(OSError):
            uart.set_rate(port, 921600)
        self.assertEqual(port.baudrate, 115200)

    def test_acknowledgement_at_old_rate_in_both_directions(self):
        port = self.bridge(b"BAUD 921600\n")
        uart.set_rate(port, 921600)
        self.assertEqual(port.baudrate, 921600)
        port.read.return_value = uart.frame("B")
        port.readline.return_value = b"BAUD 115200\n"
        uart.set_rate(port, 115200)
        self.assertEqual(port.baudrate, 115200)


class RecoveryTest(unittest.TestCase):
    @patch("uart_dma_selftest.time.sleep")
    @patch("uart_dma_selftest.echo")
    @patch("uart_dma_selftest.counters")
    def test_require_loss_then_clean_echo(self, counters, echo, _sleep):
        port = Mock(baudrate=460800)
        port.write.return_value = 64
        for during, after in ((0, 0), (2, 3), (2, 2)):
            counters.side_effect = [(100, during), (4205, after)]
            if during == 2 and after == 2:
                uart.wrong_rate(port, 460800, (0, 0))
                echo.assert_called_with(port, bytes(range(256)) * 16)
            else:
                with self.assertRaises(OSError):
                    uart.wrong_rate(port, 460800, (0, 0))
            self.assertEqual(port.baudrate, 460800)


if __name__ == "__main__":
    unittest.main()
