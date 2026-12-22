# SAMD21 examples

`zig build -Doptimize=ReleaseSmall` builds these examples into `zig-out/firmware`:

| Example | `circuit_playground_express` | `atsamd21g18` |
| --- | --- | --- |
| `blinky` toggles PA17 using HAL time | yes | yes |
| `buttons` shows both buttons and the slide switch on the red LED | yes | no |
| `startup_self_test` checks startup, clocks, time and flash | yes | yes |
| `dma_self_test` checks the DMA channels | yes | yes |

File names start with the target, such as `circuit_playground_express-blinky.uf2`.

## Adafruit Circuit Playground Express

The board target keeps the board's UF2 bootloader and needs no debug probe:

1. Connect the board over USB and press its reset button twice, about as fast as a double
   click. The drive `CPLAYBOOT` appears.
2. Copy the example's `.uf2` file to that drive. The board resets and runs it.

PA17 is the red LED. In `buttons`, button A turns it on, B
blinks it fast, and A with B blinks it slowly. Moving the slide switch to "+" swaps on
and off.

An image can open the drive itself with `microzig.board.reset_to_bootloader()`.

## Bare ATSAMD21G18A

The chip target uses the whole flash, so loading it replaces a bootloader. Connect an
active-high LED through a resistor to PA17 and load the `.elf` file with a debug probe.

## Self-tests

The self-tests need no wiring. Each one writes its [record](#flash-result) to the last row of
the flash, then blinks slowly on success and quickly on failure. On the Circuit Playground
Express it blinks four times and then resets into the bootloader, which opens the drive that
holds the result.

The watchdog runs during each test. If a step hangs, the watchdog resets the chip after about 16
seconds, and a panic resets it at once. The next start stores where it happened (see
[Hang record](#hang-record)) and then opens the drive, or on a bare chip blinks fast for good.
The tests clock the watchdog from generator 5 and lock both, so that it also covers `hal.init`. The
lock lasts until the next power-up (DS40001882L §15.6.3.4), so disconnect the power before you run
an image that uses either. If the watchdog does not start, for example because the user row sets it
to always on, the test does not run and stores a hang record that says so.

All of them use the same row, so read one test's record before you load the next.
The first four bytes name the test:

- `ST21`: startup
- `DM21`: DMA

## Startup self-test

If timekeeping fails, the failure blink uses a software loop.

The test runs on its target's clock: USB recovery mode on the board, where no SOF
arrives, and the open-loop DFLL on the bare chip. `-Dself-test-clock=osc8m`,
`dfll48m` or `dfll48m_usb` selects another. Run the DFLL checks at room temperature
as specified in DS40001882L Table 37-52.

The test uses the RTC driven by OSCULP32K as its independent reference. The
comparison allows the oscillator's full range of 25,559 to 38,011 Hz from
DS40001882L Table 37-56 plus two RTC counts for sampling. Record values preserve
the measured ratios for comparison with a more accurate reference. The test
checks register settings, time across pending SysTick wraps, both delay calls
and internal flash. In DFLL modes it separately routes OSC8M through GCLK4
to the TC4/TC5 pair, then compares the 1 MHz counter with the RTC reference.
In OSC8M mode the CPU rate comparison covers that oscillator at full rate.
It also reads the LED pad back in output mode and records CPU and bus state
before opening any test peripheral gates. Compare the complete serial numbers from separate parts to
check uniqueness across those parts. A single part checks that its serial is
stable and that its words are neither all zero nor all ones. USB SOF tracking
requires a USB driver and host traffic.

The test reads the DFLL registers back to tell which mode startup configured:

| Build | DFLLCTRL | DFLLMUL | DFLLVAL |
| --- | --- | --- | --- |
| `osc8m` | 0, the DFLL is stopped | not read | not read |
| `dfll48m` | ENABLE only | recorded | factory COARSE and the configured FINE |
| `dfll48m_usb` | ENABLE, MODE, USBCRM and CCDIS | MUL 48000, FSTEP 10, CSTEP 7 | factory COARSE; FINE is recorded, because the loop can move it |

Each read follows a read request and a bounded wait for DFLLRDY (DS40001882L
§17.6.14), because a read without them holds the bus until it is synchronized. In
USB recovery the loop has no reference without SOF. If DFLLRDY then stays clear, the
test skips this check, and only the measured CPU rate covers that mode. A
build that finds another source on generator 0 fails without reading the registers.

The test connects the channel of TCC2 and TC3, which it does not use, to a generator of its own that
nothing else uses. CLKCTRL.CLKEN can read 0 on such a channel although it is on. The check is that
`connect` succeeds all the same, also a second time, that another generator gives `ChannelInUse`, and that
the channel connects to that one after `disconnect`. The record keeps CLKCTRL as it read after the first
call. It does not show that the clock reaches a peripheral. The RTC and TC4/TC5 comparisons do that for
their channels.

The test does not show that OSC8M stops when nothing requests it. It checks that
startup sets ONDEMAND and that OSC8M starts for a consumer. The record keeps
PCLKSR from before the first request: a clear OSC8MRDY bit there means OSC8M was
not ready, but a set bit does not mean that it was running, since DS40001882L
does not say that the bit clears when an on-demand oscillator stops. Routing
OSC8M to a timer or a GCLK_IO pin requests it. To check that it stops, run a
DFLL image that leaves OSC8M without a consumer, and compare the supply
current with OSC8M.ONDEMAND set and cleared. Clearing it keeps the oscillator
on. DS40001882L Table 37-57 gives its current consumption at divide by 1; these
images leave it at divide by 8.

A test started after a hardware reset only observes reset startup. A startup
that skipped one of these steps would then still pass, because the reset value
is the expected value: clearing pending exceptions, NVIC enables, priorities
and SCB.SCR, writing VTOR (the reset value is 0, and the UF2 bootloader writes it
before the jump), restoring PM.SLEEP,
the bus masks and dividers, removing write protection, disabling startup
interrupt sources, resetting GCLK, setting MANW on device variant B, setting the
OSC8M prescaler in a DFLL build, and setting the wait states in the `osc8m` build.
The USB recovery record also cannot show that DFLLMUL was written before DFLLVAL.
To exercise handoff on silicon, a prior image or debugger must set the
inherited state before entering this image. The host model covers the handoff order, bounded
wait failures, and clearing inherited pending exceptions. An unowned
peripheral can reassert an external pending interrupt while its NVIC line is
disabled, so the example checks NVIC enables and PendSV, and records ICSR
without requiring all pending flags to stay zero. The watchdog and locked
peripheral generators may retain state across handoff by design. Verify USB
pad mux and pull behavior, drive strength, and alternate pin functions with
external wiring or a peripheral-specific test. Flash timing and operation at
voltage and temperature limits require controlled supply, instrumentation
and temperature. Multi-part serial uniqueness requires multiple devices.

## DMA self-test

`dma_self_test` claims all channels and copies between buffers in RAM with every channel and
every beat size, by software trigger, once with `poll` and once with the interrupt. It checks each
beat after its own trigger and the memory on both sides of the buffer. It then stops transfers before
the first beat, between two triggers and in the middle of a block, and checks that the first
destination stays as it was while the same channel runs further transfers.

Its last part writes to an address without memory. After such a bus error the DMAC completes one transfer
without copying anything, which the driver has to absorb. The next copies on the same channel and on another one
must be right, and so must one that was under way on another channel. If the DMAC loses a transfer before anybody
has seen the error, that transfer must not end as `done`.

SERCOM3 supplies triggers in SPI mode. It has no pins, so nothing on the board sees a signal.

## Flash result

The self-test linker reserves row **0x0003FF00–0x0003FFFF**. Each run erases
this row and writes its record to the first three pages. `startup_self_test` first programs
a probe page at 0x0003FFC0. A write failure blinks failure even if the row cannot hold a
valid result.

On the Circuit Playground Express, read the row through the bootloader:

1. Wait until the LED has blinked and the `CPLAYBOOT` drive appears again.
2. Copy `CURRENT.UF2` from the drive. The file covers the whole flash, one
   256-byte row in each 512-byte UF2 block.
3. Find the block whose target address, the 32-bit word at byte 12 of the block, is
   0x0003FF00. It is the last block, and its data starts at byte 32.

On a bare chip, read the row with the debug probe.

Decode the first 192 bytes at 0x0003FF00 as little-endian 32-bit words. Offsets are in bytes
from the row start. Every record has its magic, version, pass mask and fail mask in the first four words
and a CRC-32/ISO-HDLC of the bytes before it in the last one, at 0xBC. A checksum mismatch
indicates an incomplete or corrupt record.

### Startup record

| Offset | Field |
| --- | --- |
| 0x00 | Magic bytes `53 54 32 31` (`ST21`) |
| 0x04 | Version, currently 5 |
| 0x08 | Pass bitmask |
| 0x0C | Fail bitmask |
| 0x10–0x14 | Nominal and upper-bound CPU frequency in Hz |
| 0x18–0x20 | RTC counts, SysTick cycles and HAL microseconds over the wrap check |
| 0x24 | Wraps observed with SysTick pending and interrupts masked |
| 0x28–0x34 | SysTick cycles and RTC counts for `sleep_us`, then for `sleep_ms` |
| 0x38–0x44 | Four serial number words in DS40001882L §10.3.3 order |
| 0x48–0x4C | Raw OTP4 words |
| 0x50 | Decoded calibration fields, below |
| 0x54 | DFLLVAL, zero when not read |
| 0x58–0x64 | Raw OSC8M, GENCTRL[0], GENDIV[0], NVMCTRL.CTRLB |
| 0x68 | PM CPUSEL, APBASEL, APBBSEL, APBCSEL in ascending byte order |
| 0x6C–0x70 | SysTick LOAD and CTRL |
| 0x74 | First word read from the probe page |
| 0x78 | Low byte: flash test error code. Second byte: clock channel step that failed. Both below. Upper half: CLKCTRL after the first `connect` of the clock channel check, with GEN in bits 24–27 and CLKEN in bit 30 of the word |
| 0x7C–0x80 | TC4/TC5 counts and RTC counts during the divided OSC8M comparison |
| 0x84 | SCB.SCR |
| 0x88 | PM.SLEEP, low byte of PM.AHBMASK, then PAC0 and PAC1 write protection for startup peripherals, in ascending byte order |
| 0x8C–0x94 | PM APBA, APBB and APBC masks |
| 0x98 | NVIC interrupt enables |
| 0x9C | Bitwise OR of system handler and external priorities |
| 0xA0 | SCB.ICSR snapshot |
| 0xA4 | Bitwise OR of PM, SYSCTRL and NVMCTRL interrupt enables |
| 0xA8 | Pad sample after low output in bit 0 and after high output in bit 1 |
| 0xAC | SCB.VTOR |
| 0xB0 | DFLLCTRL, 0xFFFFFFFF if the registers did not become ready in USB recovery, or 0xFFFFFFFE if reading them failed |
| 0xB4 | DFLLMUL, zero when not read |
| 0xB8 | SYSCTRL.PCLKSR before the test requests OSC8M; OSC8MRDY is bit 3 |
| 0xBC | CRC-32/ISO-HDLC of bytes 0x00 through 0xBB |

The masks use the following bits. A bit clear in both masks means the check was
skipped. A passing record has a zero fail mask and all pass bits set.
Bit 12 is skipped in OSC8M mode because bit 2 covers that oscillator. Bit 14 is
skipped when DFLLCTRL is 0xFFFFFFFF. Neither makes the test fail.

| Bit | Check |
| --- | --- |
| 0 | Startup clock, bus divider, flash and SysTick register settings |
| 1 | RTC reference advances and the clock channel follows the sharing rule |
| 2 | CPU cycle rate relative to the RTC reference |
| 3 | HAL timestamp rate relative to CPU cycles and RTC counts |
| 4 | Monotonic samples across pending SysTick wraps |
| 5 | `sleep_us` cycle budget and RTC comparison |
| 6 | `sleep_ms` cycle budget and RTC comparison |
| 7 | Row erase and read-back |
| 8 | Probe page program and read-back |
| 9 | Stable, populated serial |
| 10 | Factory fuse decoding |
| 11 | Vector table, sleep state, priorities, gates and startup interrupt state |
| 12 | Divided OSC8M rate measured through the TC4/TC5 consumer |
| 13 | Low and high pad samples in output mode |
| 14 | DFLL registers match the selected clock |
| 15 | A clock channel that nothing uses connects, refuses another generator and disconnects |

Calibration bits 0–5 hold DFLL COARSE, 6–10 USB TRANSN, 11–15 USB TRANSP,
16–18 USB TRIM, 19–26 ADC linearity and 27–29 ADC bias.

Flash error codes are 0 on success, 1 for bounds, 2 for alignment, 3 for a
non-erased page, 4 for timeout, 5 for a programming command error, 6 for a
lock error, 7 for an NVM error and 8 for read-back mismatch.

Clock channel steps are 0 on success, 1 for the generators, 2 for the first `connect`, 3 for the same call
again, 4 for the `connect` to the other generator that must give `ChannelInUse`, 5 for `disconnect`, 6 for
the `connect` to the other generator after it and 7 for the last `disconnect`.

### DMA record

| Offset | Field |
| --- | --- |
| 0x00 | Magic bytes `44 4D 32 31` (`DM21`) |
| 0x04 | Version, currently 1 |
| 0x08–0x0C | Pass and fail bitmasks |
| 0x10 | Nominal CPU frequency in Hz |
| 0x14–0x1C | Channels whose copy failed, for beats of 1, 2 and 4 bytes. Bits 0–11 are the runs with `poll`, bits 16–27 those with the interrupt |
| 0x20–0x2C | Outcome codes, below: stop before the first beat, between triggers, in a block, then a bus error and a copy on the same channel |
| 0x30 | Beats moved when the transfer in the block test was stopped |
| 0x34 | Result of the access to an address without memory: 0 none, 1 done, 2 bus error |
| 0x38–0x3C | Shortest and longest time in CPU cycles from a software trigger until the CPU sees the new word |
| 0x40 | CPU cycles of the same measurement with nothing to wait for |
| 0x44–0x48 | Beats moved between buffers by a request that stays active, and the CPU cycles until the end or until the test gave up |
| 0x4C–0x54 | Outcome codes: a bus error and a copy on another channel, a bus error during a transfer on another channel, and a transfer that ends before the error is handled |
| 0x58–0xB8 | Zero |
| 0xBC | CRC-32 |

| Bit | Check |
| --- | --- |
| 0 | Twelve channels, then `NoChannel` |
| 1 | Copies with every channel and beat size |
| 2 | Stop before the first beat |
| 3 | Stop between two triggers |
| 4 | Stop in the middle of a block |
| 5 | An address without memory gives `bus_error`, and no other transfer is lost without a report |
| 6 | A request that is already active starts the transfer |
| 7 | A software trigger is served within 64 CPU cycles, less those of the measurement |

Outcome codes are 0 on success, 1 not run, 2 the first transfer went wrong, 3 the stop
timed out, 4 the next transfer on the channel went wrong and 5 the first destination changed
after the stop. The beats at 0x44 are 256 if the controller takes an active
request again after each beat; the test does not judge this value.

### Hang record

After a hang or a panic, or if the watchdog did not start, the row holds this 64-byte record instead:

| Offset | Field |
| --- | --- |
| 0x00 | Magic bytes `48 47 32 31` (`HG21`) |
| 0x04 | Version, currently 2 |
| 0x08 | Test: the magic bytes of the record that the test would have written |
| 0x0C | Step, in the order of `Step` in the source file of that test, from 0 for startup |
| 0x10 | PM.RCAUSE |
| 0x14 | Return address of a panic, otherwise zero |
| 0x18 | Start of the panic message, or `the watchdog does not run`, zero-filled |
| 0x3C | CRC-32/ISO-HDLC of bytes 0x00 through 0x3B |
