"""Start the application on an ESP32-C6 with an RTC watchdog chip reset (Python 3, esptool 5).

esptool leaves download mode on the ESP32-C6 with an RTS pulse on its USB Serial/JTAG port, a
core reset that does not re-sample the strapping pins. If the application stays silent after
that and nobody can press the board's reset button or replug it, this script resets the whole
chip with the RTC watchdog: it enters ROM download mode (or uses it, with --before no-reset),
arms the watchdog, and exits. Normally the chip resets within a second, the USB Serial/JTAG
port drops and comes back, and any monitor has to reopen it. If the port does not come back,
the application may have turned USB Serial/JTAG off or gone to sleep, or the chip may have
frozen (see below); a power cycle recovers a frozen chip.

esptool resets the C3, C5, C61 and P4 this way for `--after watchdog-reset`, with the same
register writes except for the hold (ESP32C3ROM.watchdog_reset), and espflash does too
(Chip::rtc_wdt_reset). Both fall back to the RTS pulse on the C6: esptool's troubleshooting guide
("Watchdog Reset Limitations") says this reset can freeze an ESP32-C6 until it is power-cycled.
The register addresses are LP_WDT's in port/espressif/esp/src/chips/ESP32-C6.svd.

    python esp32c6_watchdog_boot.py COM12
    python esp32c6_watchdog_boot.py /dev/ttyACM0 --before no-reset
"""

import argparse
import sys

LP_WDT_CONFIG0 = 0x600B_1C00
LP_WDT_CONFIG1 = 0x600B_1C04
LP_WDT_WPROTECT = 0x600B_1C18
WDT_WKEY = 0x50D8_3AA1

# WDT_EN, WDT_STG0 = 5, WDT_CHIP_RESET_EN and WDT_CHIP_RESET_WIDTH = 2: esptool's value.
CONFIG0_CHIP_RESET = (1 << 31) | (5 << 28) | (1 << 8) | 2
# Stage 0 hold in RTC slow clock cycles. The C6 multiplies it by 2 ** (EFUSE_WDT_DELAY_SEL + 1)
# (TRM v1.2 §15.2.2.2). On the default RC_SLOW source, nominally 136 kHz (ESP-IDF v6.0 ESP32-C6
# "Clock Tree" guide), that is about 0.5 s with the selector at 0. esptool and espflash hold 2000
# cycles, about 30 ms, and the watchdog runs while the host sends the write-protect write and
# waits for its reply; the longer hold is margin for a slow host, not a guarantee.
CONFIG1_HOLD = 34000


def arm(esp):
    """Arm the RTC watchdog through an esptool loader that is connected to the ROM.

    Returns None when the write-protect relock was acknowledged too. Once the configuration
    write is acknowledged the watchdog is armed, so a failed relock is returned, not raised:
    usually its reply was lost to a reset racing a slow host, and the reset clears the lock.
    """
    if esp.CHIP_NAME != "ESP32-C6":
        raise ValueError(f"expected an ESP32-C6, found {esp.CHIP_NAME}")
    try:
        esp.write_reg(LP_WDT_WPROTECT, WDT_WKEY)
        esp.write_reg(LP_WDT_CONFIG1, CONFIG1_HOLD)
        esp.write_reg(LP_WDT_CONFIG0, CONFIG0_CHIP_RESET)
    except BaseException:
        # A write may have landed although its reply was lost: try to leave the watchdog
        # registers locked, and report the first error.
        try:
            esp.write_reg(LP_WDT_WPROTECT, 0)
        except Exception:
            pass
        raise
    try:
        esp.write_reg(LP_WDT_WPROTECT, 0)
    except Exception as e:
        return e
    return None


def boot(port, before="default-reset"):
    """Connect, arm the watchdog, close the port; returns arm()'s result."""
    from esptool.targets import CHIP_DEFS

    # Connect without esptool's own chip check, which only warns about a chip ID it does not
    # know, and without its post-connect hook, which writes to the watchdogs. Require the C6's
    # ID first, then run the hook as esptool --chip esp32c6 does.
    esp = CHIP_DEFS["esp32c6"](port)
    try:
        esp.connect(before, detecting=True)
        info = esp.get_security_info()
        if info["chip_id"] != esp.IMAGE_CHIP_ID:
            raise ValueError(
                f"expected an ESP32-C6 (chip ID {esp.IMAGE_CHIP_ID}), found chip ID {info['chip_id']}"
            )
        esp.secure_download_mode = info["parsed_flags"]["SECURE_DOWNLOAD_ENABLE"]
        esp._post_connect()
        relock_error = arm(esp)
    finally:
        try:
            esp._port.close()
        except Exception:
            # After a reset the port may already be gone; a failure before that is the error
            # already on its way out, so this one is not reported.
            pass
    return relock_error


def main(argv=None):
    parser = argparse.ArgumentParser(description=__doc__.splitlines()[0])
    parser.add_argument("port")
    parser.add_argument(
        "--before",
        choices=["default-reset", "no-reset"],
        default="default-reset",
        help="how to reach ROM download mode (no-reset: the chip is already in it)",
    )
    args = parser.parse_args(argv)
    relock_error = boot(args.port, args.before)
    if relock_error is not None:
        print(f"the watchdog is armed, but the final write-protect write was not confirmed:"
              f" {relock_error}")
    print(f"RTC watchdog armed on {args.port}: the chip should reset and its port re-enumerate;"
          " if the port does not come back and the application keeps USB Serial/JTAG on,"
          " power-cycle the board")
    return 0


if __name__ == "__main__":
    sys.exit(main())
