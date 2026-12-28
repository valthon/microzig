# Silicon Labs EFR32

Examples and self-tests for the Seeed Studio XIAO MG24. The
[port's README](../../../port/silabs/efr32/README.md) has how to build and flash
them, and what the self-tests of the peripherals need.

## On-board flash and battery voltage

`zig build -Dexample=board_selftest -Doptimize=ReleaseSmall` builds a
no-wires test. Leave D15–D17 free. **Each boot erases the last 4 KiB of
the external SPI NOR flash.** The test prints the JEDEC ID and size,
writes and verifies all 16 pages and times a second 4 KiB read after
deep power-down and wake. It prints SCK in Hz and read throughput in B/s,
then leaves the chip awake. It reports the lowest and highest of 50 battery
readings in mV. No battery is needed. USB can put a voltage on the
empty battery pad. Look for `board_selftest: PASS` at 115200 baud.

## OpenThread node

Select an image explicitly. Both Thread images use the closed RAIL library and
require acceptance of the Silicon Labs MSLA.

```sh
zig build -Dexample=openthread_cli -Drail-msla=true -Doptimize=ReleaseSmall
zig build -Dexample=openthread_cli -Dthread-role=mtd -Drail-msla=true -Doptimize=ReleaseSmall
```

The default `-Dthread-role=ftd` builds a full device with commissioner support.
The last four flash pages hold settings for up to seven children. The storage
self-tests and the flash cases of `uart_dma_selftest` use the same pages and
can destroy these settings. The node refuses pages that hold another store and
restarts over and over. Erase them first if the board ran one of those
self-tests:

```sh
head -c 32768 /dev/zero | tr '\0' '\377' > erased.bin
probe-rs download --chip EFR32MG24B220F1536IM48 --binary-format bin --base-address 0x08178000 erased.bin
```

Open the USB serial port at 115200 baud, 8N1 without flow control. Enter
`help` for commands or `stats` for radio faults and loop timings. To form a
network on the FTD, enter these commands one at a time.

```text
dataset init new
dataset commit active
ifconfig up
thread start
```

Use `dataset active -x` on the first node and `dataset set active <hex>`
on another node, then `ifconfig up` and `thread start` there.

## OpenThread radio co-processor

```sh
zig build -Dexample=openthread_rcp -Drail-msla=true -Doptimize=ReleaseSmall
```

The serial port carries only Spinel over HDLC. Give `ot-br-posix` this radio
URL, substituting the bridge's device name on the host.

```text
spinel+hdlc+uart:///dev/ttyACM0?uart-baudrate=460800
```

Use `ot-ctl` on the host. Set `-Drcp-baud` and `uart-baudrate` to the same
value, either 115200, 230400, 460800 (default) or 921600.

`otbr-agent` exits when the co-processor resets, so its service must start it
again. The systemd unit of `ot-br-posix` does (`Restart=on-failure`). The init
script that it installs without systemd's development files does not: add a
drop-in or a unit with `Restart=on-failure` there.

## Bluetooth LE scan

`ble_observer` scans for Bluetooth LE devices and prints the address, name and
signal strength of each advertisement at 115200 baud.

```sh
# The option downloads the closed radio and Bluetooth libraries.
zig build -Drail-msla=true -Dexample=ble_observer -Doptimize=ReleaseSmall
```

## Bluetooth LE self-test

`ble_selftest` tests the Bluetooth driver on the air. It takes two boards, some
20 cm apart, with nothing wired between them:

| Board | Image | Built in |
| --- | --- | --- |
| XIAO MG24 | `ble_selftest` | `examples/silabs/efr32` |
| ESP32-H2 | `ble_mg24_peer` | `examples/espressif/esp` |

```sh
# In examples/silabs/efr32.
zig build -Drail-msla=true -Dexample=ble_selftest -Doptimize=ReleaseSmall
# In examples/espressif/esp.
zig build -Dexample=ble_mg24_peer -Doptimize=ReleaseSmall
```

Start the ESP32-H2 first. It prints `H2 ready` when it can be found. Then start
the XIAO MG24, with the debugger detached. It prints a line for each part at
115200 baud, resets itself twice in the last one, and ends after about two
minutes with this line:

```text
ble_selftest: PASS
```

`FAIL` names the reason in the line of the part. `INCOMPLETE` means that the peer
was not found. The part `No polling` prints nothing for a minute. The test erases
the scratch page behind the image. For another run reset the XIAO MG24.

`losses_0x3E` counts new connections that failed because their first packets were
lost. The test tries again, and a few of them are normal.

[The driver's design](../../../docs/design/efr32-ble.md) has what each part shows.

## IEEE 802.15.4 self-test

`ieee802154_selftest` tests the IEEE 802.15.4 driver on the air. It takes two
boards, some 20 cm apart, with nothing wired between them:

| Board | Image | Built in |
| --- | --- | --- |
| XIAO MG24 | `ieee802154_selftest` | `examples/silabs/efr32` |
| XIAO nRF52840 or XIAO nRF52840 Sense | `xiao_nrf52840_sense_selftest_ieee802154_mg24_peer` | `examples/nordic/nrf5x` |

The XIAO MG24 runs the test and has the verdict. The other board sends the frames
that a trial needs, and reports what it heard.

```sh
# In examples/silabs/efr32. The option downloads the closed radio library.
zig build -Drail-msla=true -Dexample=ieee802154_selftest -Doptimize=ReleaseSmall
# In examples/nordic/nrf5x.
zig build -Dexample=ieee802154_mg24_peer -Doptimize=ReleaseSmall
```

Copy the peer's UF2 file to its bootloader drive. It works only while it is
connected to a computer, and goes back to the bootloader when its USB serial port
gets the line `uf2`. Flash the XIAO MG24 with its on-board probe, and detach the
debugger: a stopped CPU misses its times. Start the boards in any order. Each may
be reset at any time; a reset of the peer costs a few repeated trials, a reset of
the XIAO MG24 starts the run again.

The boards use channel 25, and channel 26 for a few trials. A busy network on
either one leads to repeated trials.

The XIAO MG24 prints a line for each part at 115200 baud, with the number of its
trials, its measurements and `PASS` or `FAIL`. A run of all parts takes less than
20 minutes. It ends with this line, which is then repeated:

```text
ieee802154_selftest: PASS
```

Anything else is a failure: `ieee802154_selftest: FAIL (<parts>)`, or
`FAIL (peer not heard, waiting)` as long as there is no peer. The peer prints the
result of each part as well, and confirms it only if the line is in its log. The
XIAO MG24 prints `confirmed by the peer` or `not confirmed by the peer` below the
line of the part, and for the whole run. `PASS` does not depend on that. Unless a
program reads the peer's serial port, its log is full after a few minutes.

A trial passes only if both boards have evidence for everything that it is about. If
some is missing, for instance because a frame got lost on the air, the trial has no
result and runs again, and the part counts it under `repeated`, and by its cause
under `no result by`. A part fails if a trial stays without a result, or if there
are too many of one cause. What contradicts a correct driver fails at once and is
not repeated. A part with a control also has to see that break, under `control
broke`. The first failed trials of a part have a line each, with their index and the
times that the driver reported, in microseconds from the start of the trial.

A part also fails if the driver masks the interrupts or stays in a callback for too
long. Its line counts that apart from the failed trials, under `mask too long` and
`callback too long`, so that it hides no other failure. `mask` is the longest time
where something else can be pending, and `mask at a start` where a call begins an
operation at once. They have different limits.

`late by` compares a timed frame with its time on the clock of the peer, which gives
whole microseconds. A frame that is on time can be at -1 there.

`-Dselftest-part=<name>` builds an image that runs one part. The names are in
[cases.zig](src/ieee802154_selftest/cases.zig). `link` is a short check that the
boards hear each other.
[The driver's design](../../../docs/design/efr32-ieee802154.md) has what each part
is for.

`timed_under_traffic` adds a request to calibrate to RAIL's events in a quarter of
its trials. It shows that the driver calls the calibration only when it may, and
that launches and reception get along with the call. RAIL has nothing to calibrate
then, so the trials do not show what a real calibration does or how long it takes.

## Sleep self-test

Build the standard image from this directory.

```sh
zig build -Dexample=sleep_selftest -Doptimize=ReleaseSmall
```

Flash the image using the [EFR32 port instructions](../../../port/silabs/efr32/README.md).
Detach the debugger for the standard run and open the board's USB serial port
at 115200 baud, 8N1. The timed EM4 checks reset the MCU. Keep the serial
capture open until the final `sleep_selftest` line. Press Reset to recover
the board while an erase request is retrying.

Set `microzig_options.hal.low_power` to enable EM2 and EM4. The XIAO uses
LFXO by default. Declare each wake pin and its input level and pull. Set
`em4 = true` for pins that also wake from reset. Call `hal.power.sleep`
with the deepest permitted mode, an absolute deadline in microseconds, and
a guard with a `ready` method. The method runs with interrupts masked,
so keep it brief. Check the returned reason before sleeping again.
Use EM1 if UART reception must continue. If the watchdog is running,
reserve `hal.power.max_overrun_us` plus feed synchronization and application
time before the earliest feed deadline.

Call `board.quiet_pins()` once to turn off unused board loads. Flush
serial output before sleeping. Use `hal.power.enter_em4` for a timed or a
pin wake that restarts the application, and inspect `hal.power.em4_wake()`
after boot. Choose one `Retained` payload type and version for the image.

Build individual variants by appending `-Dsleep-variant=<name>`. The
recovery variants stop deep sleeping after their retained ten-minute
budget. A power cycle starts a new trial.

| Variant | Board check |
| --- | --- |
| `em4_reset`, `em2_reset` | Get back into a chip that sleeps from its first instruction. The image resets the chip after ten seconds of sleep, in place of a hand on the Reset button. |
| `em2_debug` | Attach a probe while the image is in EM2. |
| `watchdog_em1` | Check that an unfed watchdog resets the MCU in EM1. |
| `watchdog_em2` | Check that an unfed watchdog resets the MCU in EM2. |
| `em4_probe` | With a probe attached, check refusal of timed EM4. |
| `wake_pin` | Wake from EM2 and from EM4 by bridging D0 to GND. |

The [low-power design](../../../docs/design/efr32mg24-low-power.md) describes
the timing contract, wake pin assignments, and current measurements.

The standard image starts with a power-on, a press on Reset or a software
reset, each of which gets the debug window. Keep the serial capture running
through the EM4 restarts. Leave D0 open. Timestamp the
`Time rate start` and `Time rate end` lines on the host and compare their
separation with the elapsed microseconds reported by the second line.

For `em4_reset` and `em2_reset`, flash the image, reset the chip, and check
twelve seconds later that the probe is refused. Then follow the
[recovery steps](../../../port/silabs/efr32/README.md). They have to succeed
the first time that the image resets the chip. Record ten outcomes for each.

`wake_pin` needs D0 to be pulled to GND again and again, by a wire or by an
open-drain output of another board: low for 20 ms or more, then open for 100 ms
or more, at least once a second. The image drives D0 low itself for one check, so
nothing on the wire may drive it high. It has no time limit. Go on while the LED
is on, until it blinks. The image counts only wake-ups from a sleep that a touch
had preceded, so a wire that is loose while the chip is awake is reported as
`No contact` and not as a failure. The last sleep has no time limit: if the
console stays silent, one more touch ends it.

For `em2_debug`, flash and run detached, then attach during the sleep
interval before the escape. Record whether the probe can halt and read the
core registers.

For the UART check, verify that each numbered Drivers UART pair has
a complete before line and a complete after line.

## XIAO MG24 DMA UART

Build `zig build -Dexample=uart_dma_selftest -Doptimize=ReleaseSmall` and
load the image with the board's debug probe. SWD remains available. Run
`python3 tools/uart_dma_selftest.py PORT` with pyserial on the USB bridge.
The flash cases **erase and program the reserved scratch page** used by
`flash_selftest`. The script checks all four rates with simultaneous reads
and writes, then repeats with 1 ms masked pauses and with flash traffic.
At each rate the host also sends zeros at half speed, restores the rate,
pauses, checks that the loss counter advanced and verifies 4096 echoed
bytes without another loss.

Every byte echoes, including commands. A frame consists of NUL, ASCII
`MG24`, opcode, one argument byte, opcode XOR argument XOR 0xa5, and 0x7e.
`B` selects 115200, 230400, 460800 or 921600 by index 0–3. The
board echoes the command and sends `BAUD <rate>` followed by LF at the old
rate. The host verifies that line before switching. Three seconds without
a valid command restores 115200. At 115200 only three seconds of silence
clear an incomplete command. `P` enables
(1) or disables (0) pauses. With argument zero, `K` keeps the rate active,
`F` starts a page cycle and `C` appends a decimal line giving received
octets, losses, pauses, verified pages and flash failures. Send rate and
counter commands separately and wait for their responses.
