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

- [OpenThread command line](src/openthread_cli.zig): a [Thread node](#thread-node) on the esp32c6,
  the XIAO ESP32C6 and the esp32h2.

- [Thread commissioning over Bluetooth LE](src/thread_ble_commissioning.zig): a Thread node that a
  phone or another board [gives its network](#thread-commissioning-over-bluetooth-le), on the esp32c6,
  the XIAO ESP32C6 and the esp32h2. [Its test peer](src/thread_ble_commissioner.zig) needs only
  Bluetooth LE.

- [SYSTIMER guard self-test](src/selftest_systimer_guard.zig) for ESP32-C6 and XIAO ESP32C6.
  `zig build -Dexample=selftest_systimer_guard -Doptimize=ReleaseSmall` builds the 1 kHz and
  1 Hz images. Each uses USB Serial/JTAG for its report and needs no peer or external wiring.

## Thread node

`openthread_cli_ftd` can lead or route a network; `openthread_cli_mtd` is an end device that can
sleep. Both are always built as ReleaseSmall, the only mode in which the radio driver offers the
timed operations that Thread 1.4 needs:

```sh
zig build -Dexample=openthread_cli
```

The settings are in a data partition named `openthread`, with subtype `0x40`, no flags and at least
20 KiB. The build writes a partition table with it, and leaves the bootloader to you:

```sh
esptool --chip esp32h2 write-flash 0x0 bootloader.bin \
        0x8000 zig-out/firmware/openthread_cli_partitions.bin \
        0x10000 zig-out/firmware/esp32_h2_openthread_cli_ftd.bin
```

Erase that partition before the first start, because the node refuses one that holds other data:

```sh
esptool --chip esp32h2 erase-region 0x110000 0x5000
```

Open the USB Serial/JTAG port in a terminal and type `help`. To form a network, enter
`dataset init new`, `dataset commit active`, `ifconfig up` and `thread start`; `dataset active -x`
prints the dataset that another node joins with. `stats` prints the radio's faults and the longest
passes of the main loop, `memory` the unused stack and heap, and `crypto` how many P-256
multiplications the ECC accelerator finished, declined or faulted on, for public and for secret
requests. On the XIAO ESP32C6, `-Dantenna=external` selects the U.FL connector.

The node has the radio to itself: the images contain neither Wi-Fi nor Bluetooth, so `scan` and
`scan energy` measure for the whole time they are given. In an application that also connects to
Wi-Fi, an energy scan's level can miss what was sent during Wi-Fi's share of the time.

`openthread_ecc_kat`, for the XIAO ESP32C6 and the esp32h2, is the same node with the P-256
known answers, qualification and slowdown measurement of
[`src/ecc_kat.zig`](src/ecc_kat.zig) ([design](../../../docs/design/esp-openthread.md#9-crypto-on-the-accelerators)).
It needs the same partitions, runs once at boot without input, prints `SELFTEST ecc_kat` lines up
to `DONE`, then repeats the report every few seconds, each copy after a
`SELFTEST ecc_kat REPORT bytes=<n> crc32=<hex>` line. Keep the first copy whose length and CRC-32
(as zlib.crc32) match. The SHA-256 checks of [`src/sha_kat.zig`](src/sha_kat.zig) run last.

On an ESP32-H2 v1.2 and an ESP32-C6 v0.1, the `openthread_cli_ftd`, `openthread_cli_mtd` and
`thread_ble_commissioning` images, and `bench_openthread_wifi` on the ESP32-C6, run each `public`
P-256 multiplication, such as an ECDSA verification's, on the accelerator, bound from the entries
that runs of this image on an ESP32-H2-Zero and a XIAO ESP32-C6 put in `esp_whole_multiply_record`
([`build.zig`](build.zig)). On another chip revision they use Mbed TLS software for those. Secret
operations, such as an ECDH multiplication, run on the accelerator's secret path by the image's
policy ([design](../../../docs/design/esp-ecc-blinding.md)), and the start line names the policy.

## Thread commissioning over Bluetooth LE

`thread_ble_commissioning` runs both radios in one image. It advertises as `MZ-THREAD`; a central
connects, pairs and writes an active dataset, and the node joins that network while the connection
stays open. It can become a router or the leader. A later dataset replaces the network without a
restart. The network is kept in flash: after a reset the node returns to it, and still advertises.

```sh
zig build -Dexample=thread_ble_commissioning
```

It is always built as ReleaseSmall. The settings partition is the one described under
[Thread node](#thread-node), and the build writes `thread_ble_commissioning_partitions.bin` with it
for the ESP32-C6 images. The ESP32-H2 image does not fit ESP-IDF's single-app slot: its table,
`esp32_h2_thread_ble_commissioning_partitions.bin`, gives the application 0x1c0000 bytes, so its
settings partition is at 0x1d0000 (`esptool --chip esp32h2 erase-region 0x1d0000 0x5000`).
OpenThread's command line is on USB Serial/JTAG as it is there, `memory` and `crypto` included. `factoryreset`
forgets the network. The node does not offer CSL, because the ESP32-H2's radio cannot promise
to listen at a set time beside Bluetooth LE; a sleepy end device attaches to it and polls instead.

The node prints a line every five seconds:

| Field | Meaning |
|---|---|
| `state`, `rloc16`, `failure`, `datasets` | what FFF2 holds, see below |
| `detaches` | times that the node lost its network, other than by a new dataset |
| `ble` | `off`, `connected`, or `encrypted` once the central has paired |
| `ble_disconnects`, `ble_reason` | connections that ended, and the HCI reason of the last one |
| `ble_errors`, `ble_error` | errors of the Bluetooth host that made the node drop the link, and the last one |
| `heap`, `main_stack`, `ble_stack` | bytes free, and bytes of each stack never used |

### The GATT service

The primary service is `FFF0`. All values fit the smallest ATT MTU, and integers are little-endian.

- **`FFF1`, write request, needs an encrypted link.** The dataset's TLVs, 1 to 254 bytes, in chunks of
  up to 20 bytes. The first chunk is `80`, the dataset's length in one byte, and up to 18 bytes of it.
  The chunks after it are the numbers 1, 2, … up to 127 in one byte and up to 19 bytes. A read returns an
  empty value. The node acts on the dataset only when the last chunk is in and the whole is a valid
  active dataset. An ATT error means that the chunk changed nothing and that the central has to start
  again from the first one; a disconnect has the same effect.

  | ATT error | Reason |
  |---|---|
  | `0d` | the chunk is empty, or a first chunk without a length |
  | `0f` | the link is not encrypted: pair first |
  | `80` | the chunk is not the next one |
  | `81` | no dataset has the length given |
  | `82` | the chunk has no data, more than the dataset still needs, or it is number 127 and not the last |
  | `83` | a TLV is a pending dataset's, cut short, repeated, missing or has a value that Thread cannot use |
  | `84` | the node has not taken the dataset before this one yet |

- **`FFF2`, read and notify.** Five bytes: the state (0 waiting for a dataset, 1 joining, 2 child,
  3 router, 4 leader), the failure of the last dataset (0 none, 1 refused by OpenThread, 2 Thread did
  not start), the RLOC16 (`fffe` while not attached) and the number of datasets taken since the
  node started, modulo 256. It is notified on every change.

### What the pairing protects

A dataset holds the network key, so whoever reads it can join the network. The node takes it only
over a link encrypted by LE Secure Connections. With no display and no buttons the pairing is Just
Works:

- It protects the dataset from a **listener**, even one that recorded the pairing.
- It does not protect it from an **active attacker** in the middle of the link while it pairs. That
  attacker can read the dataset.
- It does not say who the central is. **Anyone in range** can pair at any time, move the node to
  another network, or hold the one connection the node has.
- Anyone in range can read the state without pairing.

A product needs a passkey or a secret printed on it, checked before it accepts a dataset, and a time
limit or a button for its commissioning mode. No bonds are stored, so each connection pairs afresh.

### The test peer

`thread_ble_commissioner` is a central for a second esp32c6, XIAO ESP32C6 or esp32h2 that needs nobody at it. It
looks for the node, checks that a write before pairing and one out of order are refused, pairs, writes
the dataset, and then reads the state at a steady rate and prints each change. It connects again
whenever the link ends.

```sh
zig build -Dexample=thread_ble_commissioner -Doptimize=ReleaseSmall
```

| Option | Meaning |
|---|---|
| `-Dthread_dataset=<hex>` | the dataset, as `dataset active -x` prints it. The default is a fixed network for tests, whose key is public |
| `-Dthread_dataset_2=<hex>` | a second dataset. The connections take turns with the two, so each moves the node to the other network |
| `-Dthread_ping_ms=<n>` | time between two reads, 100 by default |
| `-Dthread_reconnect_s=<n>` | disconnect and connect again after this time. By default it stays connected |

Its `STATUS` line has the connections made, those lost and those that were not (`misses`), datasets
taken and refused, writes that the node should have refused and did not (`unprotected`), reads, the
slowest read since the last line in microseconds, and notifications.

The default dataset, which `dataset set active` on an [OpenThread command line](#thread-node) takes, is:

```text
0e080000000000010000000300000f35060004001fffe002084d5a5445535400010708fd4d5a5445535401051000112233445566778899aabbccddeeff030d4d6963726f5a69672d5465737401024d5a0410ffeeddccbbaa998877665544332211000c0402a0f7f8
```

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
