# Examples for the Port `espressif-esp`

- [Blinky](src/blinky.zig) on [ESP32-C3-32S-Kit](https://www.waveshare.com/wiki/ESP-C3-32S-Kit)
  Showcases how to do a simple RGB cycling.

- [XIAO blinky](src/xiao_esp32_c6_blinky.zig) on a
  [Seeed Studio XIAO ESP32C6](https://wiki.seeedstudio.com/xiao_esp32c6_getting_started/)
  Blinks the user led through the board definition and logs over the USB-C connector.

Most examples build for both the esp32c3 and the esp32c6; the `chips` field of each entry in
[build.zig](build.zig) lists its targets. `rtos`, `tcp_server`, `i2c_display_ssd1306_c3_oled_042`,
`selftest_ledc_fade` and the `selftest_sleep` stages are esp32c3 only, and `selftest_c6_core` and
`selftest_c6_ledc` are esp32c6 only. The pin numbers in the examples are the ones of the C3 kit, so
pick the pads of your own board. On a Seeed XIAO ESP32C6 the user led sits on GPIO15 and the usb
serial/jtag port is the USB-C connector itself.

## Verify standalone 802.15.4 image identity

From this directory, check that a committed change leaves the standalone 802.15.4
images byte-identical to its parent:

```sh
zig build test-standalone-154-identity -Dstandalone_identity_base=HEAD~1
```

The checked images are the ReleaseSmall images of every example marked
`portable_ieee802154` or `legacy_ieee802154` in `build.zig`, on each board target
it is built for, and the HP images of `selftest_lp_ieee802154` and
`selftest_lp_ieee802154_pmu`. Images with a coexistence set are left out, since
coexistence changes them on purpose. With `-Dexample`, only the matching
examples are checked.

Supply a commit, branch or tag as `-Dstandalone_identity_base`. The check builds
that revision and `HEAD` in a scratch worktree, compares loadable ELF bytes and
flash payloads, and verifies and accounts for the ELF-derived flash fields. An
image that either revision does not build fails the check.

## How to flash the image onto the device

The commands use [esptool](https://github.com/espressif/esptool) v5 (`pip install esptool`).
Its default `--before default-reset` enters download mode and `--after hard-reset` starts the
image when it is done.

- esp image

```sh
esptool --chip esp32c3 --baud 460800 write-flash \
        0x0 bootloader.bin 0x8000 partition_table.bin 0x10000 zig-out/firmware/esp32_c3_blinky.bin
```
NOTE: you have to provide a [bootloader](https://docs.espressif.com/projects/esp-idf/en/stable/esp32c3/api-guides/bootloader.html) and a [partition table](https://docs.espressif.com/projects/esp-idf/en/stable/esp32c3/api-guides/partition-tables.html).

The build packages esp images for the factory app slot of ESP-IDF's single-app partition
table (`partitions_singleapp.csv`) and fails an image that does not fit it. Some images do
not fit that slot, for example Debug builds of the Wi-Fi and BLE coexistence self-tests.
With a partition table whose app slot is larger, pass the slot size in decimal bytes, here
2 MiB:

```sh
zig build -Dexample=selftest_coex_wifi_ble -Dapp_partition_size=2097152
```

The build still fails an image that does not fit the slot you give.

- [direct boot image](https://github.com/espressif/esp32c3-direct-boot-example)

```sh
esptool --chip esp32c3 --baud 460800 write-flash 0x0 \
    zig-out/firmware/esp32_c3_direct_boot_blinky.bin
```

- flashless image

```sh
esptool --chip esp32c3 --baud 460800 --no-stub load-ram zig-out/firmware/esp32_c3_flashless_blinky.bin
```

For the esp32c6, and for the XIAO ESP32C6 board example, the commands are the same with
`--chip esp32c6` and the matching firmware name, for example:

```sh
esptool --chip esp32c6 --baud 460800 write-flash 0x0 \
    zig-out/firmware/esp32_c6_direct_boot_blinky.bin
```

On the esp32c6, esptool's hard reset is an RTS pulse on the USB Serial/JTAG port: a core reset
that does not re-sample the strapping pins, and the port stays connected. If an esp32c6
application stays silent after flashing, press the board's reset (EN) button or power-cycle it.
esptool does not offer its `--after watchdog-reset` on the esp32c6, because its
[troubleshooting guide](https://docs.espressif.com/projects/esptool/en/latest/esp32c6/troubleshooting.html#watchdog-reset-limitations)
says that reset can freeze the chip until a power cycle. Where nobody can reach the board,
`scripts/esp32c6_watchdog_boot.py` does that RTC watchdog chip reset anyway. The port should
re-enumerate. If it does not come back and the application keeps USB Serial/JTAG on, the chip
may have frozen; power-cycle it:

```sh
python scripts/esp32c6_watchdog_boot.py COM12
```

The script enters download mode first; pass `--before no-reset` if the chip is already in it,
for example after `esptool --chip esp32c6 --after no-reset write-flash ...`.
