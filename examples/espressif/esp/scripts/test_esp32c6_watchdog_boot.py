"""Host checks for esp32c6_watchdog_boot.py. They run without esptool or a board."""

import sys
import unittest
from types import SimpleNamespace
from unittest.mock import Mock, call, patch

import esp32c6_watchdog_boot as boot


def loader(chip="ESP32-C6", chip_id=13):
    info = {"chip_id": chip_id, "parsed_flags": {"SECURE_DOWNLOAD_ENABLE": False}}
    return SimpleNamespace(CHIP_NAME=chip, IMAGE_CHIP_ID=13, write_reg=Mock(), _port=Mock(),
                           connect=Mock(), get_security_info=Mock(return_value=info),
                           _post_connect=Mock())


class ArmTest(unittest.TestCase):
    def test_writes_unlock_hold_config_lock_in_order(self):
        esp = loader()
        boot.arm(esp)
        self.assertEqual(
            esp.write_reg.call_args_list,
            [
                call(0x600B1C18, 0x50D83AA1),
                call(0x600B1C04, 34000),
                call(0x600B1C00, 0x80000000 | 0x50000000 | 0x100 | 2),
                call(0x600B1C18, 0),
            ],
        )

    def test_relocks_and_keeps_the_error_when_arming_fails(self):
        esp = loader()
        esp.write_reg.side_effect = [None, OSError("port gone"), None]
        with self.assertRaisesRegex(OSError, "port gone"):
            boot.arm(esp)
        self.assertEqual(esp.write_reg.call_args_list[-1], call(0x600B1C18, 0))

    def test_keeps_the_error_when_the_relock_fails_too(self):
        esp = loader()
        esp.write_reg.side_effect = [None, OSError("port gone"), OSError("still gone")]
        with self.assertRaisesRegex(OSError, "port gone"):
            boot.arm(esp)

    def test_relocks_when_the_unlock_reply_is_lost(self):
        esp = loader()
        esp.write_reg.side_effect = [OSError("reply lost"), None]
        with self.assertRaisesRegex(OSError, "reply lost"):
            boot.arm(esp)
        self.assertEqual(esp.write_reg.call_args_list[-1], call(0x600B1C18, 0))

    def test_armed_with_a_lost_relock_reply_is_not_an_error(self):
        esp = loader()
        lost = OSError("port gone")
        esp.write_reg.side_effect = [None, None, None, lost]
        self.assertIs(boot.arm(esp), lost)

    def test_reports_a_confirmed_relock(self):
        self.assertIsNone(boot.arm(loader()))

    def test_refuses_other_chips_before_writing(self):
        esp = loader("ESP32-C3")
        with self.assertRaises(ValueError):
            boot.arm(esp)
        esp.write_reg.assert_not_called()


class BootTest(unittest.TestCase):
    def run_boot(self, esp, before):
        rom = Mock(return_value=esp)
        targets = SimpleNamespace(CHIP_DEFS={"esp32c6": rom})
        with patch.dict(sys.modules, {"esptool": SimpleNamespace(), "esptool.targets": targets}):
            boot.boot("COM12", before)
        return rom

    def test_connects_as_a_c6_with_the_requested_mode_and_closes_the_port(self):
        esp = loader()
        esp.connect = Mock()
        rom = self.run_boot(esp, "no-reset")
        rom.assert_called_once_with("COM12")
        esp.connect.assert_called_once_with("no-reset", detecting=True)
        esp._post_connect.assert_called_once_with()
        esp._port.close.assert_called_once_with()

    def test_a_close_error_after_arming_is_not_an_error(self):
        esp = loader()
        esp.connect = Mock()
        esp._port.close.side_effect = OSError("port gone")
        rom = Mock(return_value=esp)
        targets = SimpleNamespace(CHIP_DEFS={"esp32c6": rom})
        with patch.dict(sys.modules, {"esptool": SimpleNamespace(), "esptool.targets": targets}):
            self.assertIsNone(boot.boot("COM12", "default-reset"))

    def test_a_close_error_does_not_hide_a_connect_error(self):
        esp = loader()
        esp.connect = Mock(side_effect=RuntimeError("no sync"))
        esp._port.close.side_effect = OSError("port gone")
        with self.assertRaisesRegex(RuntimeError, "no sync"):
            self.run_boot(esp, "default-reset")

    def test_refuses_an_unknown_chip_id_before_any_watchdog_write(self):
        esp = loader(chip_id=99)
        with self.assertRaisesRegex(ValueError, "chip ID 99"):
            self.run_boot(esp, "default-reset")
        esp._post_connect.assert_not_called()
        esp.write_reg.assert_not_called()
        esp._port.close.assert_called_once_with()

    def test_closes_the_port_when_connecting_fails(self):
        esp = loader()
        esp.connect = Mock(side_effect=RuntimeError("This chip is ESP32-C3, not ESP32-C6"))
        with self.assertRaises(RuntimeError):
            self.run_boot(esp, "default-reset")
        esp.write_reg.assert_not_called()
        esp._port.close.assert_called_once_with()

    def test_closes_the_port_when_arming_fails(self):
        esp = loader("ESP32-H2")
        esp.connect = Mock()
        with self.assertRaises(ValueError):
            self.run_boot(esp, "default-reset")
        esp._port.close.assert_called_once_with()

    def test_main_reports_an_unconfirmed_relock_with_its_error(self):
        with patch.object(boot, "boot", return_value=RuntimeError("status 0x05")), \
                patch("builtins.print") as out:
            self.assertEqual(boot.main(["COM12"]), 0)
        self.assertIn("status 0x05", out.call_args_list[0].args[0])

    def test_main_defaults_to_entering_download_mode(self):
        with patch.object(boot, "boot", return_value=None) as run, patch("builtins.print"):
            self.assertEqual(boot.main(["COM12"]), 0)
        run.assert_called_once_with("COM12", "default-reset")


if __name__ == "__main__":
    unittest.main()
