# SAMD21 examples

`zig build -Doptimize=ReleaseSmall` builds these examples into `zig-out/firmware`:

| Example | `circuit_playground_express` | `atsamd21g18` |
| --- | --- | --- |
| `blinky` toggles PA17 using HAL time | yes | yes |
| `buttons` shows both buttons and the slide switch on the red LED | yes | no |
| `startup_self_test` checks startup, clocks, time and flash | yes | yes |
| `dma_self_test` checks the DMA channels and rings | yes | yes |
| `spi_self_test` checks the SPI driver with the board's flash chip | yes | no |
| `i2c_self_test` checks the I2C driver with the board's accelerometer | yes | no |
| `uart_self_test` checks the UART driver on pads A2, A5 and A7 | yes | no |
| `neopixels` turns a rainbow around the ten NeoPixels | yes | no |
| `neopixel_self_test` checks the NeoPixel driver and the time sharing of its SERCOM | yes | no |
| `adc_self_test` checks the ADC driver, the DAC and the analog sensors | yes | no |
| `eic_self_test` checks the external interrupt driver and a timer capture of a pin | yes | no |
| `light_and_temperature` shows the light sensor and the thermistor on the NeoPixels | yes | no |
| `motion` shows which side is up, taps and falls, which the accelerometer reports by interrupt | yes | no |
| `infrared` sends and receives remote-control commands and shows how near an object is | yes | no |
| `ir_self_test` checks the infrared transmitter and receiver | yes | no |
| `touch` shows on the NeoPixels which of the pads A1 to A7 are touched | yes | no |
| `touch_self_test` checks the touch driver on pads A1 to A7 | yes | no |
| `spi_flash` reads the flash chip and writes to a spare sector; pad A7 sends the results at 115200 baud | yes | no |
| `spi_flash_self_test` checks the flash chip's driver | yes | no |
| `tune` plays a tune on the speaker, and again for button A | yes | no |
| `audio_self_test` checks the speaker output's driver with the amplifier off | yes | no |
| `sound_level` shows on the ten NeoPixels how loud it is at the microphone | yes | no |
| `microphone_self_test` checks the microphone's driver, and that the microphone hears the speaker | yes | no |
| `usb_cdc` is a USB serial port that sends back what it receives | yes | no |
| `watchdog` recovers from a program that no longer feeds the watchdog | yes | no |
| `watchdog_self_test` checks the watchdog's times and resets, and the reset cause | yes | no |
| `rtc_self_test` checks the RTC's count, alarm and calibration, and that the date outlives resets | yes | no |
| `sleep_self_test` checks that the CPU wakes from Idle 0 on time and that no interrupt is slept over | yes | no |
| `standby_self_test` checks the same for Standby, and that `hal.time` is right after it | yes | no |
| `standby_driver_self_test` uses the drivers before and after a standby, and asks for one while they work | yes | no |
| `brown_out_self_test` sets the level of the brown-out detector, and checks that no reset follows | yes | no |
| `kv_store_self_test` checks that the key-value store in the internal flash survives resets | yes | no |
| `usb_self_test` and `usb_self_test_interrupt` check the USB driver, polled and in the interrupt, with a script on the host | yes | no |

File names start with the target, such as `circuit_playground_express-blinky.uf2`.

## Adafruit Circuit Playground Express

The board target keeps the board's UF2 bootloader and needs no debug probe:

1. Connect the board over USB and press its reset button twice, about as fast as a double
   click. The drive `CPLAYBOOT` appears.
2. Copy the example's `.uf2` file to that drive, or load it with
   [`uf2-upload`](../../../tools/uf2/README.md#load-a-uf2-file-onto-a-board). The board resets and runs it.

PA17 is the red LED. In `buttons`, button A turns it on, B
blinks it fast, and A with B blinks it slowly. Moving the slide switch to "+" swaps on
and off.

In `infrared`, each press of button A sends an NEC command to address 4, starting with 1. The first
eight NeoPixels show the last command that the receiver heard, one bit each in blue. It hears the board's own
frames, another board and remote controls. The last two turn red when something near the board sends the light of
the infrared LED back. That light waits until no frame arrives, but a frame that starts during it is
lost: then press the button of the remote control again. The LED also reaches the sensor directly, so keep everything
away from the board while the example starts and measures that.

In `touch`, each of the first seven NeoPixels stands for a pad, A1 first. Do not touch the pads while the board starts.
While button A is held, they show how far the highest pad reads above its lowest reading so far: the first LED comes
on at 32, and each next one at twice as much. The full scale is 16,368.

`usb_cdc` returns to the bootloader when the host opens its port at 1200 baud and closes it, as the Arduino IDE
and `uf2-upload --port` do before an upload.

In `watchdog`, the red LED blinks slowly while the program feeds the watchdog. Hold button A to stop the feeding. The
watchdog resets the chip three to five seconds later, and the LED blinks fast, because the program has read why the
chip was reset. Another kind of reset, such as a press of the reset button, makes it slow again.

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
- `SP21`: SPI
- `IC21`: I2C
- `UA21`: UART
- `NP21`: NeoPixels
- `AD21`: ADC
- `EI21`: external interrupts
- `IR21`: infrared
- `TO21`: touch
- `FL21`: flash chip
- `DA21`: audio output
- `MI21`: microphone
- `WD21`: watchdog
- `RT21`: RTC
- `LP21`: sleep (low power)
- `SB21`: standby
- `SD21`: drivers and the standby
- `BO21`: brown-out detector
- `KV21`: key-value store
- `US21`: USB

### Self-test console

While a self-test runs on the Circuit Playground Express, the board is a USB serial port at which the host can ask
where the test is, and end it. The test does not wait for a host and gives the same result with and without one.

Open the port with any terminal, or use the script `scripts/self_test_console.py`. The commands are lines:

| Command | While the test runs | After its record is written |
| --- | --- | --- |
| `status` | answers `test=dma step=ring_beats console=windows state=running` | the same with `state=passed` or `state=failed` |
| `abort` | ends the test | answers `nothing runs` |
| `bootloader`, or opening the port at 1200 baud and closing it | ends the test | opens the drive without waiting for the blinks |

A test that is ended this way leaves a [hang record](#hang-record) with its step and the text `aborted by host`, and
the board opens the drive. `spi_flash_self_test` first puts back what it has changed, as after a hang.

`console` in the answer is the mode of the test:

- `windows`: the console pauses while the test times something, and a command waits until then. All tests but those
  below have this mode.
- `live`: the console always answers. `watchdog_self_test` starts it after its measurements, about one and a half seconds
  after the start, and stops it before its first reset. So the script reports that the test no longer answers, or finds
  no port at all, and the result is in the record. `rtc_self_test` does the same from about five seconds after the start.
  `sleep_self_test` starts it for its last check, after about half a minute, and keeps it to the end.
  `standby_self_test` starts it after about a minute, only until it has calibrated the RTC. `brown_out_self_test` has it
  from the start until its first reset.
- `off`: there is no console. `standby_driver_self_test` has none, because USB prevents a standby.
  `startup_self_test` checks the clock without a host, and `usb_self_test` has [its own
  script](#usb-self-test). `kv_store_self_test` resets the chip several times a second, which would end the console. It
  is on USB only for five seconds at its start and after every hundredth reset, so that the host can end it. With
  `-Dself-test-clock=osc8m` no test has a console, because USB needs the other clock.

Nothing answers if a test hangs with interrupts masked or in an interrupt handler. Then the watchdog ends it.

Many of the tests take less than a second, so they are done before a host has opened the port. Only `audio_self_test`,
`dma_self_test`, `microphone_self_test` and `touch_self_test` run for longer. The timed parts of a test can also make
the host lose the enumeration, and it may then have no port for some seconds or until the board returns. If one of the
short tests hangs after that, the host may be unable to abort it. The watchdog ends it after about 16 seconds.

The script needs Python 3.8 or later and the package `pyserial` 3.5 or later, on Windows or Linux. Run it from
`scripts`, before or after you load the image:

```sh
python self_test_console.py status
python self_test_console.py watch
python self_test_console.py abort --at ring_beats --drive E:/
```

`watch` asks for the status without a pause until the test is over, and exits with 0 if it has passed. A test has to pass
with that as it does alone. `abort`, `bootloader` and `touch`, which is the close at 1200 baud, can wait for a step
(`--at`), for the end of the test (`--done`) and for some seconds after that (`--after`).

After each of these three the board leaves USB, but every test also does that by itself in the end. So the script asks
what proves that the command did it:

- the record of a test that was `aborted by host`, which it reads from the bootloader's drive if `--drive` has its path, or
- a board that has left sooner than the blinks after a test allow, about 4 s if it passed and 0.8 s if it failed. The
  script counts from the last request that was answered with `state=running`. A slow host only makes this proof harder.

| Exit status | The script has shown |
| --- | --- |
| 0 | that the board has left because of the command. For `status` and `watch`, that all went as expected |
| 1 | that something is wrong: the board stays, does not answer or answers something else, its record does not fit, or the test that `watch` followed has failed |
| 2 | nothing, because `pyserial` is missing |
| 3 | nothing, because the board has left and may have done so by itself. A line says why, and what would prove it |

These cases always end with 3: `abort` after the end of a test, which leaves nothing to abort, and any of the three if
the test was over at the first answer. Without `--drive` a panic at the moment of the command looks the same as the
command. `python -m unittest test_self_test_console` runs the tests of the script's own logic.

On a board, run each of these lines. `dma_self_test` lasts long enough for all of them. All but the last must exit with 0:

| Case | Arguments, with `--drive` |
| --- | --- |
| while the test loops in the foreground | `abort`, `bootloader` and `touch`, each with `--at ring_beats` |
| among masked sections and timed ones | `abort`, `bootloader` and `touch`, each with `--at ring_late` |
| after the test | `bootloader` and `touch`, each with `--done` |
| after the test, where nothing is left to end | `abort --done` exits with 3 |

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

`dma_self_test` claims all channels and rings and copies between buffers in RAM with every channel and
every beat size, by software trigger, once with `poll` and once with the interrupt. It checks each
beat after its own trigger and the memory on both sides of the buffer. It then stops transfers before
the first beat, between two triggers and in the middle of a block, and checks that the first
destination stays as it was while the same channel runs further transfers.

SERCOM3 supplies triggers in SPI mode. It has no pins, so nothing on the board sees a signal.

Then it runs rings, endless transfers through the two halves of a buffer. Timer TC3 triggers a beat every 960 CPU
cycles, and TC4 counts the triggers. A ring stores that count at each beat, so the values in its buffer count up, and
a beat that is missing, double or in a wrong place shows. For the other direction one ring writes a register that
does nothing while SERCOM3 is off, and the second ring reads it back. The ordinary channels start, end and stop
transfers beside them all the time.

- Both rings run for thousands of halves, and are stopped and started again at random times.
- Interrupts are masked until just before or after the end of a half, or for longer. The ring must go on, and report a
  pause for the half that began late and for no other one. The time at which the driver arms a channel again is aimed
  at the end of the other half, in steps of single cycles, and the record says what happened on both sides of it.
- Both rings are started and stopped in each order.

Its last part writes to an address without memory. After such a bus error the DMAC completes one transfer
without copying anything, which the driver has to absorb. The next copies on the same channel and on another one
must be right, and so must one that was under way on another channel. If the DMAC loses a transfer before anybody
has seen the error, that transfer must not end as `done`. A ring that runs beside such an error may go on or
report it, and one that uses that address must report it. Both must then run as before.

## SPI self-test

`spi_self_test` uses the 2 MB flash chip on SERCOM3 and only reads from it. It reads the chip's
identity, then the same bytes by CPU and by DMA, with lengths on both sides of the driver's DMA
threshold.

With the flash deselected it loops the output back through its own pad, PA20, at each clock
step and in each SPI mode, and compares the time of a transfer with the clock rate. The loop-back
buses share SERCOM3 with the flash bus, so every change between them configures the block again. One
long write out of the internal flash needs two DMA blocks.

It also measures the time of short transfers by CPU and by DMA. The driver's threshold follows from that.

## I2C self-test

`i2c_self_test` talks to the LIS3DH accelerometer on SERCOM1. It reads the identity register once and
many times over, reads eight configuration registers into two buffers, and calls an address where no
device is. A second bus at 100 kHz takes turns with the first on the same SERCOM and pins.

Then it breaks the bus twice. It masks interrupts in the middle of a read for longer than the
hardware lets anybody hold the clock, which must end the read with `Timeout`. And it starts a
read by GPIO and stops while the accelerometer drives the data line low, as a reset can do; `init` must
free the line.

During a read of 192 bytes the test watches how much CPU time the handler takes. A bus rate far below the
one requested points to slow rise times.

## UART self-test

`uart_self_test` drives pads A2, A5 and A7, so nothing else may drive them. Three UARTs loop their output back
through the output's own pad: 115200 baud on A7, 500000 baud on A2, and 460800 baud with seven data bits, even
parity and two stop bits on A5. The test compares what comes back, also for transfers longer than the
rings, and the time of a transfer with the baud rate. A build with `-Dself-test-clock=osc8m` uses 62500 and
57600 baud on A2 and A5, because the handlers take longer.

It loses bytes on purpose: once it masks interrupts, so that the receiver fills up, and once it does not
read. Both must report an overrun, keep the first bytes, and work again after it. Framing and parity errors need
another sender and are tested on the host only. The transmitter and the receiver run on the same clock, so the test says
nothing about the error of that clock.

## NeoPixel self-test

`neopixel_self_test` reads the data pin of the NeoPixels back while the driver sends. Nothing may be
connected to pads A4 and A5, which share a SERCOM with the LEDs.

- With interrupts masked, the CPU samples the pin for a whole frame. From the samples the test reads every bit
  back, compares it with the colors, checks the length of each pulse and its distance to the next, and takes the
  average bit times. The last sample shows the level of the SERCOM's output after a frame.
- With interrupts on, the driver takes the pin back at the end of the frame, while the CPU goes on with its
  samples. They must show exactly one pulse for each bit, and low level after the last one. They have two
  gaps: while the CPU runs the driver's own code to attach and to detach the pin, nobody samples it.
- `init` of an I2C bus on the pads must report the missing pull-ups, also during a frame, whose end it waits for.
- An SPI bus on the pads takes turns with the frames. Its output is looped back through its own pad, A5, and must
  bring the right bytes, and the frames must keep their bits.
- A UART on A5, looped back the same way, holds the SERCOM until its `deinit`. A frame gets `Busy` meanwhile and
  does not disturb the bytes on their way.

At the end the LEDs show red, green, blue and white in turn, dimly. Look at them once: the test can't tell
what the LEDs make of the signal. It needs a 48 MHz clock, so `-Dself-test-clock=osc8m` leaves it out.

## ADC self-test

`adc_self_test` reads the internal inputs: a quarter of the supply, the bandgap, and the DAC at five levels. Then
it reads the thermistor, the light sensor and the proximity sensor. Run it between 0 and 50 °C, and not in
direct sunlight. Nothing may be connected to pads A0 and A4. It keeps the speaker's amplifier off.

The readings of A4 with its pull-up and its pull-down on are stored but not judged. The data sheet
does not say whether a pull works on an analog pin.

## External interrupt self-test

`eic_self_test` makes its own edges and counts the calls of the driver. It inverts the polarity of the
accelerometer's interrupt pin over I2C, and it switches the pull resistor of pad A4 between up and down. Nothing
may be connected to pads A0, A4 and A5.

Then it holds A4 low for 400 µs of a 1 ms period and measures both times with TC3, which gets the level of the
pin through the event system without the CPU.

If only the checks that use A4 fail and the levels at 0x30 of the record are not 0x55, the pull does not work
while the interrupt controller has the pin, which the data sheet does not say.

## Infrared self-test

`ir_self_test` sends frames with the infrared LED. With interrupts masked it reads back at the LED's pin in which
units the carrier is on, and measures the carrier. It stops a frame in a mark, and makes the DMAC
read from an address without memory. After each step the LED must be dark. The proximity sensor must read more
during the carrier than without it.

Then the receiver listens to four frames. The light of the LED reaches it directly on this board. A run without any
received frame passes too, so look at the counts at 0x44 of the record. Other remote controls must be silent.

## Touch self-test

`touch_self_test` measures the pads A1 to A7. Nobody may touch them or the wires on them during the test, and
nothing else may drive them.

The data sheet has no description of the touch controller's registers. So most checks test the driver's assumptions:
that the registers hold what the driver writes, that the busy bits work, that sum and time grow with the
number of samples, and that the reading follows the compensation and the gain in one direction. The pull-down of
its own pin must take the reading of a pad to full scale and the pull-up to 0, and the pulls of the other pads must
change it much less.

For a fifth of a second a timer interrupt reads a quarter of the supply with the ADC while the test measures A1. Both
must read what they read without the other. The record keeps the lowest and highest values.

A finger is not part of the test. A build with `-Dself-test-clock=osc8m` does not require the short busy bit to
be seen, because the CPU can be too slow for it.

## Flash chip self-test

`spi_flash_self_test` erases and writes one 4 KiB sector of the 2 MB flash chip, which can hold files of
CircuitPython. It takes the last sector that is blank, so that there is nothing to lose. If none is, it
takes the last sector of the chip. In both cases it first copies the content to RAM, and puts it back and compares it at
the end, also after a failed step.

**Leave the board powered until the drive opens.** Between the erase and the restore the content is only in RAM.
The test keeps that time short, and the record says how long it was. If the test hangs or panics, or somebody
presses reset, the next start restores the sector before anything else. If the restore fails, the record says so
and the copy stays in RAM: press reset once to try again. Loss of power in that time, or another program that
overwrites the RAM, loses the content of the sector.

The test also reads the chip's identity, compares short reads with a long one, and compares the sectors on both sides
before and after.

## Audio self-test

`audio_self_test` plays constant samples through the DAC and reads the DAC's level with the ADC: at rest, during
each level and after its fade. It keeps the speaker's amplifier off, so it makes no sound. Nothing may be
connected to pad A0.

It also measures the sample rate, when `flush` returns, and how long the interrupt handler takes to refill a
half of the DMA ring. It plays while it erases and programs the result row, which must not make the ring pause, and
with interrupts masked for longer than two halves, which must count as one pause. At the end it stops, starts and
plays while the other DMA ring stores the count of a timer, and neither ring may lose a beat. The test needs a
48 MHz clock, so `-Dself-test-clock=osc8m` leaves it out.

## Microphone self-test

`microphone_self_test` measures the time to the first samples, their rate, and how much CPU time a `read`
takes. It reads with interrupts masked, and once too late, which must report the lost samples. Then it masks interrupts
for longer than two halves of the DMA ring, many times. The ring pauses, and afterwards it must go on and report the gap.

Then the I2S sends known bits to its own receiver, through a second DMA ring: a tone and random bits. The samples
that the driver makes of them must be those that the filter gives for the same bits in memory. The pins take no
part in this, and it does not show that the I2S receives the most significant bit first.

Then it listens to the microphone. The samples must change and stay below full scale, so do not
make a loud noise during the test. The record keeps their range and level: compare them between a quiet
and a noisy room.

At the end the speaker plays a tone of 1,065 Hz for less than half a second, and the microphone must hear it:
at that frequency the level must be four times as high as beside it. Do not cover the speaker or the
microphone. The test needs a 48 MHz clock, so `-Dself-test-clock=osc8m` leaves it out.

## Watchdog self-test

`watchdog_self_test` measures the watchdog's clock and its early warning against the CPU clock, and checks the feed, the
closed window, `stop` and the lock of the clock. Then it lets the chip reset five times: by a feed in the closed window,
by a time-out, by a time-out with a window, by `hal.watchdog.reset`, and by a system reset request. After each one it
checks the reset cause, and for the first three when the reset came. After the last one it starts the watchdog before
`hal.init`, and its early warning has to call back after that.

It takes about fifteen seconds until the drive opens, with the bootloader's short wait after each reset. The LED stays
dark until the blinks at the end. Do not press the reset button and do not disconnect the board before the blinks: a reset
that the test did not cause fails the check that waits for one.

The test keeps its progress in RAM that outlives a reset. Read the result as follows:

- Slow blinks, then the drive, and a [record](#watchdog-record) whose fail mask is zero: it passed.
- Fast blinks: the fail mask names the checks. The reset cause and the times of each reset are beside it.
- A [hang record](#hang-record) instead: a step did not end within 16 seconds, or panicked. In the step `stop` this
  can also mean that the watchdog went on after `stop`.
- An empty row, all bytes 0xFF: the run did not get to its end. The power was lost, or the RAM did not
  outlive a reset and the test started again.

A reset that never comes does not hold up the test. It gives up after two seconds, notes the cause as 0xFFFFFFFF and goes
on.

## RTC self-test

`rtc_self_test` compares the RTC's clock with the CPU clock, and checks the reads, alarms close to their moment, alarms
that move with the date, an overflow of the counter, and the mark in the driver's record, which has to follow the count.
Then it waits up to eight seconds for a USB host, and calibrates the RTC against the frames that the host sends. After that
it resets the chip six times:

- The date has to be there after the first two, a system reset request and `hal.watchdog.reset`. The driver has counted an
  overflow before each, and the count has gone on by an eighth of its range. If it started again at the reset, hours would
  be missing.
- Before the third the counter overflows and the driver does not see it. The date may be there only if it is right.
- Before each of the others, the test does something that makes the date worthless: it damages the driver's record in RAM,
  starts the count again, or takes the clock away. The driver must notice, and start without a date.

At the end it resets the chip shortly before an overflow until the driver has started at each of the 16 ticks before it. The
driver then reads the count while the overflow comes, and the date has to be right after each start. This takes 17 resets.
There are up to 40 if the time that the bootloader takes varies by several milliseconds. The test asks the bootloader to
leave out its wait for a second press of the button. One that does not know this request takes up to about a second for
each reset.

It takes about twenty seconds until the drive opens, and a few more without a host. With a bootloader that waits at each
reset it takes about twenty seconds more. The LED stays dark until the blinks at the end. Do not press the reset button and do
not disconnect the board before the blinks. Without a USB host only the check of the calibration fails.

At the end the test leaves a date. If the board keeps its power, the next run of the test finds it and notes the
time since then in its record.

Read the result as for the [watchdog self-test](#watchdog-self-test): slow blinks and a [record](#rtc-record) whose fail mask
is zero, a fail mask that names the checks, a [hang record](#hang-record), or an empty row if the run did not get to its
end.

The test cannot press the reset button or take the power away, so it does not show what becomes of the date then.

## Sleep self-test

`sleep_self_test` calls `power.sleep` with `.idle` some thousand times and measures when it returns, with SysTick, the
RTC and the timer TC4:

- One sleep goes from one interrupt of SysTick to the next, 262 ms later. All three clocks have to count through it.
- An alarm, a time, the accelerometer, the watchdog's early warning and a timer each end a sleep alone.
- Interrupts come at one moment after another while a call is about to stop the CPU. None may be slept over.
- Sleeps until a time have many lengths, also with an alarm at the same moment and across the points at which the RTC
  driver works for itself. They may not end early.
- Two sleeps are wrong on purpose, one that loses its wake and one that ends early. The result shows that the test
  notices both.
- At the end USB comes on, and the CPU sleeps for a second while the host sends its frames.

It takes about half a minute until the drive opens, and a few seconds more without a host. Until the last check the
board is not on USB, and the LED stays dark. No check needs a host.

Read the result as for the [watchdog self-test](#watchdog-self-test): slow blinks and a [record](#sleep-record) whose
fail mask is zero, a fail mask that names the checks, or a [hang record](#hang-record). The test does not measure a
current.

## Standby self-test

`standby_self_test` calls `power.sleep` with `.standby`. SysTick and all timers stand still then, so the RTC measures how
long a sleep was:

- Around a standby of a second the RTC, SysTick and TC4 are read. Only the RTC may have counted. The same with Idle 0 is
  the control: there all three count.
- An alarm, a time, the interrupt pin of the accelerometer and the watchdog's early warning each end a standby alone. A
  wake line is tried at both levels, also next to a line with an edge.
- An alarm, a sample of the accelerometer, a match of TC4 and the interrupt of SysTick come at one moment after another
  while a call is about to stop the clocks. None may be slept over.
- Sleeps until a time have many lengths. They may not end early, and `hal.time` may not be ahead of the RTC after them.
- The accelerometer has an oscillator of its own. Five of its samples have to take as many ticks of the RTC in standby as
  awake.
- A standby begins at each moment after a feed of the watchdog, which must count on in it.
- The date has to be there after a system reset request, and after a reset by the watchdog in a standby.
- Then USB comes on, and must keep the sleep at Idle 0. The RTC is calibrated against the frames of the host, USB goes
  off, and the sleeps until a time come once more.

It takes one to two minutes until the drive opens. The board is on USB only for some seconds after the first minute, and
the LED stays dark. No check needs a host, but without one the last sleeps have the rate from before. Let the board lie
still, and do not press the reset button or disconnect the board before the blinks. Nothing may be connected to the pads A4
and A5.

Read the result as for the [watchdog self-test](#watchdog-self-test): slow blinks and a [record](#standby-record) whose
fail mask is zero, a fail mask that names the checks, a [hang record](#hang-record), or an empty row if the run did not get
to its end. A sleep whose own end never comes is ended by the early warning of the watchdog after about eight seconds, or
by an alarm. If neither does, the watchdog resets the chip, and there is a hang record.

At the end the test leaves a date, as the [RTC self-test](#rtc-self-test) does.

## Standby driver self-test

`standby_driver_self_test` uses I2C, SPI, DMA, the ADC, touch, an external interrupt, the UART, the audio output and the
infrared transmitter, then again after each of ten standbys. Those that prevent a standby are off in it, the others stay
on. After that it asks for a standby while DMA, I2C, the UART, the audio output, and the infrared transmitter and receiver
work, and for one with a hold of the application and one that is too short. Each has to be an idle that names its reason,
the transfer has to be whole, and the next standby has to work.

It takes about ten seconds until the drive opens. The board is not on USB, and the LED stays dark. The test turns the
amplifier of the speaker off. Nothing may touch the board or be connected to the pads A1, A4 and TX.

Read the result as for the [watchdog self-test](#watchdog-self-test): slow blinks and a [record](#standby-driver-record)
whose fail mask is zero, a fail mask that names the checks, or a [hang record](#hang-record).

## Brown-out self-test

`brown_out_self_test` sets the level of the brown-out detector `BOD33` with `hal.brown_out`. It never sets a level that
the board's regulated supply could reach, and before it lets the detector reset the chip, it looks:

- The detector runs without an action, first at the level to come and then at the highest one that is still below the
  least supply of the board. Meanwhile the NeoPixels go on and off as a load. If the supply is below the level at a single
  moment, the test puts the setting back that it found and ends as failed.
- `hal.brown_out.set` sets the level, with a reset as the action, and the test reads it back. The load goes on, and no
  reset may come.
- `hal.brown_out.check` has to refuse a level that is too low, a detector without an action and one that is off.
  The flash driver of a settings store has to refuse the same, unless the program says that the supply is guarded
  elsewhere.
- After a system reset request the level has to be the delivered one again. The test sets it once more, sleeps in standby a
  number of times, in which the detector is off, and lets the watchdog reset the chip. After that the level has to be the
  delivered one, too.

The pixels blink white while the test looks at the supply, and again with the detector armed. Do not press the reset
button and do not disconnect the board before the drive opens and the red LED blinks. The test writes nothing to the
user row, which holds the delivered level, and nothing to the flash but its record.

If the detector resets the chip after all, the bootloader starts with the delivered level, and the test ends as failed with
that reset in the [record](#brown-out-record).

The test has not run on a board. It shows that the detector leaves a good supply alone, not that it acts on a falling one.

## Key-value store self-test

`kv_store_self_test` keeps seven keys in a store (`microzig.drivers.kv_store`) in the internal flash and lets the
watchdog reset the chip while the store writes a page or erases a sector. After each reset it opens the store again. The
key in work has to read its old or its new value, the same one at every later start, and every other key its own.

It resets the chip some hundred times:

- a few times to measure when the watchdog's reset comes,
- during page writes in a row outside the store, and then during erases of that row. This is the control. It finds the
  window, the moments at which a reset leaves a part of the operation. The search begins at the start and at the end of
  the driver's call, and goes outside if the window is not between them. Then resets inside have to leave a part, twice at
  least. Otherwise a reset would not stop the chip at work, and the resets below would prove nothing,
- while the store works: two thirds of these at page writes, half of them while the store moves its values to a new
  sector, and one third at sector erases. Three of four are cut in the window, or close to it. The other cuts come at
  moments from before the start of an operation to after its end. Every other one comes without a finished change since
  the one before,
- at the page that makes a change valid, at the moment at which its last bit is open. Then the test opens the store many
  times without letting it write to the flash. That is the control for the repair: the key in work has to read its old
  value at some of these starts and its new one at others. After that the store opens and repairs as in a program, and all
  later starts have to agree. These cuts go on until enough of them have shown both answers, or up to a limit,
- now and then after some seconds on USB. The frames of a host change the pace of the CPU clock, by which the test
  counts, so the reset after them is for no operation.

It takes a few minutes until the drive opens, and longer with a bootloader that waits after each reset. The LED stays
dark until the blinks at the end. Do not press the reset button and do not disconnect the board before: a reset that the
test did not cause ends it as failed, and without power the run is lost.

The test uses the flash from 0x3E000 to 0x3F8FF, which the linker leaves out of the image, and erases what is there. It
ends if a row reaches 500 erases, which is 2 % of the 25,000 cycles that the flash is good for at least (DS40001882L
Table 37-43).

Read the result like that of the [watchdog self-test](#watchdog-self-test). The [record](#key-value-store-record) says
where the window is, how many resets came inside an operation, and what they left of it. If only checks 2 to 6 fail, the
store did nothing wrong, but the resets did not try it enough to prove that. Run it again.

The test does not touch the brown-out detector, and tells the driver that something else guards the supply.

The test has passed on a Circuit Playground Express. Every value and every answer outlived the resets inside page writes
and row erases, and the control without the repair gave both answers. The brown-out detector had the level with which
the chip is delivered. A reset is not a loss of power: the supply stays good, and what a falling supply leaves in the
flash is not tested. See [the evidence in the design](../../../docs/design/kv-store.md#evidence).

A program of your own can use the store like this, with `Key` as an enum of its settings:

```zig
const Settings = microzig.hal.drivers.InternalFlash(.{ .start = 0x3f000, .end = 0x40000 });
var store: microzig.drivers.kv_store.Store(Settings, Key, .{ .sector_count = 2, .max_value_len = 64 }) = .{};

// At each start, since every reset brings the delivered level back.
try microzig.hal.brown_out.set(.{ .supply_mv = microzig.board.least_supply_mv });
try store.init(try Settings.init(.{}));
```

End the flash of its target at the start of the region, as `with_reserved_memory` in `build.zig` does. Otherwise it does
not compile. The flash must not be written while the supply is too low for the CPU, so `Settings.init` returns an error
if the brown-out detector does not guard it. If another part resets the chip in time, leave out `set` and write
`Settings.init(.{ .supply_guard = .elsewhere })`. See [Supply](../../../docs/design/samd21.md#supply).

## USB self-test

`usb_self_test` checks the USB driver together with a script on the host, and measures what the data sheet does not
say about the controller. `usb_self_test_interrupt` is the same test with the driver in the USB interrupt. The
board only needs its USB cable. Run the script before or after you load the
image:

```sh
python scripts/usb_self_test.py --log usb_self_test.log
```

The script finds the device by its strings, runs one step after the other, prints the record, and sends the board
back to its bootloader. It exits with 0 if every check has passed, 1 if one has failed, 2 if something that it
needs is missing, and 3 if a check has no result, for example because `--steps` left it out. If it cannot use the
device, the log has each reason once. It also has the first errors of each step in full, those that the device has seen
included. The script has tests of its own logic: `python -m unittest test_usb_self_test` in
`scripts`.

It needs Python 3.8 or later, and:

- **On Windows** 8.1 or later, nothing that has to be installed for most steps. The device has a vendor interface
  and tells Windows with Microsoft OS 2.0 descriptors to use its own driver WinUSB, which needs no administrator.
  The script calls `winusb.dll` directly. The last step, `serial`, needs the package `pyserial` 3.5 or later.
- **On Linux**, write access to the device in `/dev/bus/usb`, and `pyserial` for the last step. The step
  `suspended` writes to the device's files in `/sys`, so run it as root or leave the step out. Linux also resets
  the port.

The board never waits for a button. It returns to its bootloader

- when the script has ended the test,
- after 60 seconds without a host that configures it,
- after 120 seconds without a command, counted from the first configuration,
- 30 seconds after the last request or packet of a script that has fallen silent,
- after a hang or a panic, as described above.

In all of these cases the row in the flash has the measurements up to that point. The first steps check what the driver
depends on most. If a step fails, the script waits for the device and goes on with the
next one.

| Step | What happens |
| --- | --- |
| `setup_timing` | The host sends requests, and gives some of them up. The test watches the registers with interrupts masked while each SETUP arrives |
| `late_withdrawal` | The test answers requests by hand. It arms the status as soon as the request has come, and withdraws it after up to 10 µs. None may go out within the time in which the driver withdraws an answer that has come too late |
| `retire` | The driver takes packets back at swept times. None may be lost or doubled |
| `withdraw` | The same by hand, without the driver. If `retire` fails and this passes, the fault is in the driver |
| `clock_with_frames` | The CPU clock against OSCULP32K and against the host's frames |
| `echo` | Every length from 0 to 130 bytes |
| `abandoned` | The device answers late at random times, so that the host gives requests up in every stage. The next request must succeed |
| `halt` | Both endpoints halt during traffic, and the host clears each halt. Then the test sees what a packet does to a halted endpoint whose bank is closed, and to one whose bank is open. The driver always closes it, so the second is a measurement |
| `load` | Numbered packets in both directions while the DMA controller moves memory, a word every 16 cycles, and the microphone and the NeoPixels run. The interrupt image keeps the USB interrupt off for half of the time while it computes samples. `--load-seconds` sets the length |
| `suspended` | The host suspends the device twice. The device ends the first suspend, the host the second one. Without a suspend, the checks have no result |
| `reattach` | The device leaves the bus and comes back several times. The first time it attaches for less than the 100 ms that a host waits, and sends its own resume signal |
| `serial` | The device comes back as a serial port. The host closes it and opens it again during traffic in both directions, once at 1200 baud. In every other session the script raises DTR only after the port is open, and then every frame must arrive. A program that raises DTR when it opens the port, as pyserial does, can lose the first ones itself |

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
| 0x04 | Version, currently 3 |
| 0x08–0x0C | Pass and fail bitmasks |
| 0x10 | Nominal CPU frequency in Hz |
| 0x14–0x1C | Channels whose copy failed, for beats of 1, 2 and 4 bytes. Bits 5–11 are the runs with `poll` on channels 5 to 11, bits 21–27 those with the interrupt |
| 0x20–0x2C | Outcome codes, below: stop before the first beat, between triggers, in a block, then a bus error and a copy on the same channel |
| 0x30 | Beats moved when the transfer in the block test was stopped |
| 0x34 | Result of the access to an address without memory: 0 none, 1 done, 2 bus error |
| 0x38–0x3C | Shortest and longest time in CPU cycles from a software trigger until the CPU sees the new word |
| 0x40 | CPU cycles of the same measurement with nothing to wait for |
| 0x44–0x48 | Beats moved between buffers by a request that stays active, and the CPU cycles until the end or until the test gave up |
| 0x4C–0x54 | Outcome codes: a bus error and a copy on another channel, a bus error during a transfer on another channel, and a transfer that ends before the error is handled |
| 0x58–0x6C | What went wrong with rings in checks 8 to 13, one mask for each, below. 0xFFFFFFFF if the check did not run |
| 0x70 | Halves of rings that ran without a pause |
| 0x74–0x78 | Transfers on ordinary channels: ended beside rings, and stopped beside them and in check 10 |
| 0x7C | Rings stopped by check 10 |
| 0x80 | Late interrupts |
| 0x84–0x88 | Pauses after them, and those that lost no trigger |
| 0x8C–0x98 | Late interrupts by the time from the end of the other half to the return of `on_half`: 16 bytes for the 512 CPU cycles before that end, 32 cycles each, the earliest first. 255 stands for more |
| 0x9C | Bits 0–15: steps of that time with a pause. Bits 16–31: steps with a case that had none |
| 0xA0 | How many different values of that time occurred, of 512 |
| 0xA4–0xA8 | Signed: the latest such time without a pause, and the earliest one with a pause, in CPU cycles |
| 0xAC | Rings beside a bus error: those that went on in the low half, those that reported it in the high half |
| 0xB0–0xB8 | Zero |
| 0xBC | CRC-32 |

| Bit | Check |
| --- | --- |
| 0 | Seven channels and two rings, then `NoChannel` |
| 1 | Copies with every channel and beat size |
| 2 | Stop before the first beat |
| 3 | Stop between two triggers |
| 4 | Stop in the middle of a block |
| 5 | An address without memory gives `bus_error`, and no other transfer is lost without a report |
| 6 | A request that is already active starts the transfer |
| 7 | A software trigger is served within 42 CPU cycles, less those of the measurement |
| 8 | Each value of a ring from memory arrives in its place |
| 9 | Both rings make one beat for each trigger, without a pause |
| 10 | A ring stops at any time, with the beats of all triggers before, and starts again with its first beat. A ring and a channel also stop while the controller reads their descriptor right after the last beat of another channel |
| 11 | After a late interrupt a ring goes on, and reports a pause exactly for the half that began late |
| 12 | Both rings start and stop in each order |
| 13 | A bus error on a ring or beside it is reported at most once, and the ring works after it |

Outcome codes are 0 on success, 1 not run, 2 the first transfer went wrong, 3 the stop
timed out, 4 the next transfer on the channel went wrong and 5 the first destination changed
after the stop. The beats at 0x44 are 256 if the controller takes an active
request again after each beat; the test does not judge this value.

Bits of the masks for rings: 0 `start` failed, 1 no half ended in time, 2 halves out of turn, 3 the values in a half do
not count up, 4 triggers and beats differ in number between two halves without a report of a pause, 5 wrong first
beat, 6 wrong beats at the stop, 7 a pause reported for the wrong half, 8 a pause not reported, 9 a bus error where
none belongs or none where one does, 10 memory changed after the stop, 11 a transfer on an ordinary channel went
wrong, 12 the late interrupts did not cover the whole time around the end of the other half, 13 the controller still
names a stopped channel as the active one.

### SPI record

| Offset | Field |
| --- | --- |
| 0x00 | Magic bytes `53 50 32 31` (`SP21`) |
| 0x04 | Version, currently 1 |
| 0x08–0x0C | Pass and fail bitmasks |
| 0x10 | Nominal CPU frequency in Hz |
| 0x14 | Flash identity: manufacturer in the low byte, then type and capacity |
| 0x18 | Lengths whose DMA read differs from the CPU read, a bit for each entry of the test's list |
| 0x1C | Clock steps whose loop-back failed, a bit for each entry of the list below |
| 0x20 | SPI modes whose test failed, bits 1–3 |
| 0x24 | First driver error, below |
| 0x28–0x48 | CPU cycles of a 256-byte loop-back for requests of 8, 6, 4.8, 4, 3, 2, 1, 0.4 and 0.1 MHz |
| 0x4C | Shortest length from which on DMA is not slower than the CPU, up to 32. 33 if there is none |
| 0x50–0x5C | CPU cycles of 4, 8, 16 and 32 bytes by CPU, at 8 MHz |
| 0x60–0x6C | The same by DMA |
| 0x70 | CPU cycles of the write in two blocks |
| 0x74 | Bytes of the flash's first 1,024 that are not 0xFF. With 0 the read comparison says little |
| 0x78–0xB8 | Zero |
| 0xBC | CRC-32 |

| Bit | Check |
| --- | --- |
| 0 | A flash identity of 2 MB |
| 1 | DMA reads equal CPU reads |
| 2 | Loop-back at each clock step, also right after a write by DMA |
| 3 | A transfer lasts at least its time on the wire, and at most twice that |
| 4 | Loop-back in modes 1 to 3, and the flash identity in mode 3 |
| 5 | The flash works after the loop-back buses have used its SERCOM |
| 6 | A selected device keeps the bus: others get `Busy` or `DeviceBusy`, and a device that is not selected `NotConnected` |
| 7 | Transfers with interrupts masked |
| 8 | A write of more than 65,535 bytes |

Driver errors are 0 for none, 1 `Busy`, 2 `Timeout`, 3 `Overrun`, 4 `DmaFailed`, and 5 for an
error of `init`.

### I2C record

| Offset | Field |
| --- | --- |
| 0x00 | Magic bytes `49 43 32 31` (`IC21`) |
| 0x04 | Version, currently 1 |
| 0x08–0x0C | Pass and fail bitmasks |
| 0x10 | Nominal CPU frequency in Hz |
| 0x14 | Identity of the accelerometer, 0x33 |
| 0x18 | Lengths whose read failed, bits for 1, 2, 255, 256 and 600 bytes |
| 0x1C–0x20 | Eight configuration registers, read one by one |
| 0x24–0x28 | The same with one read into two buffers |
| 0x2C–0x30 | CPU cycles of a 192-byte read at 400 and at 100 kHz |
| 0x34–0x3C | CPU cycles in the handler during such a read at 400 kHz, the longest run, and the number of runs |
| 0x40–0x44 | Results, below: write to and read from an address without a device |
| 0x48 | Result of a second `start` during a transaction |
| 0x4C–0x50 | Result of the read with interrupts masked for 60 ms, and the CPU cycles from their end to the result |
| 0x54–0x58 | Lines after the abandoned read, and after `init`: SDA in bit 0, SCL in bit 1 |
| 0x5C–0x60 | Result of that `init`, and its CPU cycles |
| 0x64 | First error where none is expected |
| 0x68–0xB8 | Zero |
| 0xBC | CRC-32 |

| Bit | Check |
| --- | --- |
| 0 | The identity, also through `I2C_Device` |
| 1 | An address without a device gives `DeviceNotPresent`, and the bus is idle after it |
| 2 | Reads of each length |
| 3 | A read into two buffers |
| 4 | `Busy` for a second transaction, and `cancel` |
| 5 | A 192-byte read lasts at least its time at 400 kHz, and at most its time at the slowest rate plus 600 CPU cycles for each byte |
| 6 | A bus at 100 kHz shares the SERCOM, and has its rate |
| 7 | Transactions with interrupts masked |
| 8 | A clock held for too long gives `Timeout`, and the bus works after it |
| 9 | `init` frees the data line |

Results are 0 for none, 1 `DeviceNotPresent`, 2 `NoAcknowledge`, 3 `ArbitrationLost`, 4 `BusError`,
5 `Timeout`, 6 `BusStuck`, 7 `Busy`, 8 `NoData`, 9 `NoPullUp`, 10 a clock error of `init`, and 255
not run.

### UART record

| Offset | Field |
| --- | --- |
| 0x00 | Magic bytes `55 41 32 31` (`UA21`) |
| 0x04 | Version, currently 1 |
| 0x08–0x0C | Pass and fail bitmasks |
| 0x10 | Nominal CPU frequency in Hz |
| 0x14 | Baud rate of the fast UART |
| 0x18 | Lengths whose loop-back failed at that rate, bits for 1, 2, 255, 256, 257 and 600 bytes |
| 0x1C–0x24 | CPU cycles from the end of a `write` of 200 bytes to that of `flush`, at 115200 baud, at the fast rate, and at the rate of A5 with 11 bits for each byte |
| 0x28 | Bytes received while interrupts were masked, 2 or 3 |
| 0x2C | Position of the third of them in what was sent, or 255 |
| 0x30 | Bytes received into a 64-byte ring that nobody read |
| 0x34 | Result, below, of a read through `UART_StreamDevice` when no byte comes |
| 0x38 | Result of the `init` of an I2C bus on the SERCOM of a UART |
| 0x3C | Result of a write after `deinit` |
| 0x40 | CPU cycles of the read without a byte, whose time-out is 2 ms |
| 0x44 | First error where none is expected |
| 0x48 | Receive and transmit errors where none are expected: overrun in bit 0, frame, parity, failed transmission |
| 0x4C–0xB8 | Zero |
| 0xBC | CRC-32 |

| Bit | Check |
| --- | --- |
| 0 | The idle lines are high, and a loop-back at 115200 baud |
| 1 | Loop-back of each length at the fast rate |
| 2 | The time of 200 bytes is within 2 % of the baud rate, plus a fixed allowance for the CPU |
| 3 | Loop-back of all seven-bit values with parity and two stop bits |
| 4 | Interrupts masked for longer than the receiver has room: an overrun, and the first two bytes are good |
| 5 | A full ring: an overrun, and the bytes in the ring are good |
| 6 | `write` and `flush` of 600 bytes with interrupts masked |
| 7 | `UART_StreamDevice`, and `Timeout` from a read without a byte |
| 8 | `log` |
| 9 | Another driver on the same SERCOM gets `Busy`, and the UART goes on |
| 10 | `deinit` in the middle of a transfer leaves the line high, and the UART starts again |

Results are 0 for none, 1 `NotConnected`, 2 `Timeout`, 3 `DmaFailed`, 4 `Busy`, 5 `NoChannel`, 6 `IoError`, 7
another error, and 255 not run.

### NeoPixel record

| Offset | Field |
| --- | --- |
| 0x00 | Magic bytes `4E 50 32 31` (`NP21`) |
| 0x04 | Version, currently 1 |
| 0x08–0x0C | Pass and fail bitmasks |
| 0x10 | Nominal CPU frequency in Hz |
| 0x14–0x18 | CPU cycles of the samples of the first frame, and their number |
| 0x1C–0x24 | Average high time of a 0 and of a 1, and time of a bit, in 1/16 of a CPU cycle. Nominally 256, 512 and 1024 |
| 0x28–0x2C | Pulses and wrong bits of the first frame that failed, else of the first frame |
| 0x30 | Level of the output after a frame, while the pin still belongs to the SERCOM. 255 if not measured |
| 0x34–0x38 | Fewest and most samples from one pulse to the next, over all frames |
| 0x3C | Correct frames whose end the driver's handler saw in time |
| 0x40–0x44 | Results, below, of `init` of the I2C bus and of the SPI bus |
| 0x48 | Result of an SPI transfer during a frame |
| 0x4C–0x50 | Correct SPI transfers and correct frames, among 32 of each in turn |
| 0x54–0x58 | Results of `init` of the I2C bus and of the UART during a frame |
| 0x5C | Result of a `write` while the UART holds the SERCOM |
| 0x60 | CPU cycles of the `init` of the I2C bus during a frame |
| 0x64–0x68 | CPU cycles of an SPI transfer of 8 bytes, after a frame and after another transfer |
| 0x6C–0x70 | CPU cycles of a `write` without a wait, after an SPI transfer and after another frame |
| 0x74 | CPU cycles from the end of `flush` to that of the next `write` |
| 0x78 | First error where none is expected |
| 0x7C–0xB8 | Zero |
| 0xBC | CRC-32 |

The two values at 0x64, and those at 0x6C, differ by the time to configure the SERCOM for the other driver.

| Bit | Check |
| --- | --- |
| 0 | The pin is low after `init` |
| 1 | All bits of frames with different colors, each pulse 3 to 6 or 8 to 11 samples long and 17 to 21 after the one before |
| 2 | High times within 10 % and the time of a bit within 2 % of the nominal value |
| 3 | One pulse for each bit and no other, when the driver ends the frame in time |
| 4 | `NoPullUp` from the I2C bus on the open pads |
| 5 | SPI transfers and frames in turn, `Busy` and a wait during a frame, and the latch time between two frames |
| 6 | `Busy` from `write` while a UART holds the SERCOM, right bytes there, and a correct frame after it |
| 7 | `write` and `flush` with interrupts masked |
| 8 | `deinit` during a frame waits for its end, leaves the pin low, and the driver starts again |

Results are 0 for none, 1 `Busy`, 2 `DmaFailed`, 3 `Timeout`, 4 `TooManyLeds`, 5 `NoChannel`, 6 `NoPullUp`, 7
`BusStuck`, 8 `Overrun`, 9 `NotConnected`, 10 another error, and 255 not run.

### ADC record

A count goes from 0 to 4096, the supply. A reading that failed is stored as 0x10000 plus its result, below.

| Offset | Field |
| --- | --- |
| 0x00 | Magic bytes `41 44 32 31` (`AD21`) |
| 0x04 | Version, currently 1 |
| 0x08–0x0C | Pass and fail bitmasks |
| 0x10 | Nominal CPU frequency in Hz |
| 0x14 | Count of a quarter of the supply |
| 0x18 | Count of the bandgap |
| 0x1C | Supply in mV, from the bandgap's typical 1.1 V |
| 0x20–0x30 | Counts of the DAC at 0, 256, 512, 768 and 1023 of 1023 |
| 0x34–0x38 | Counts of pad A4 with its pull-up, and with its pull-down |
| 0x3C–0x44 | Counts of the thermistor, the light sensor and the proximity sensor |
| 0x48–0x4C | Shortest and longest of several readings of a quarter of the supply, in CPU cycles |
| 0x50–0x54 | Lowest and highest count of these readings |
| 0x58 | Count of a quarter of the supply, read with interrupts masked |
| 0x5C | First error where none is expected |
| 0x60–0xB8 | Zero |
| 0xBC | CRC-32 |

| Bit | Check |
| --- | --- |
| 0 | `NotReady` before `init` and after `deinit`, `init` and `deinit` twice each, and a reading after a second start |
| 1 | A quarter of the supply reads as 1024 |
| 2 | The supply is between 3.0 and 3.6 V, within the 2 % of the bandgap |
| 3 | The DAC's levels, in order and in proportion |
| 4 | A reading takes more than 320 µs and less than 1 ms |
| 5 | A reading with interrupts masked |
| 6 | The thermistor shows between 0 and 50 °C |
| 7 | The light sensor is not saturated |

Results are 0 for none, 1 `Timeout`, 2 `ChannelInUse`, 3 `ChannelLocked`, 4 `Busy` and 5 `NotReady`.

### External interrupt record

| Offset | Field |
| --- | --- |
| 0x00 | Magic bytes `45 49 32 31` (`EI21`) |
| 0x04 | Version, currently 1 |
| 0x08–0x0C | Pass and fail bitmasks |
| 0x10 | Nominal CPU frequency in Hz |
| 0x14 | Result, below, of an `attach` of A5 while A0 holds the line of both |
| 0x18–0x20 | Calls for four pulses of the accelerometer's pin: rising edges, falling edges, both |
| 0x24–0x2C | The same for four pulses of A4 |
| 0x30 | Levels of A4 after each of these pulls, up and down in turn, the first in bit 0. 0x55 if the pull works |
| 0x34 | Calls after `attach` without an edge |
| 0x38–0x3C | Calls while interrupts are masked, during which there are two edges, and after that |
| 0x40 | Calls for an edge right before `detach` |
| 0x44 | Calls when the first one makes another edge |
| 0x48–0x4C | CPU cycles of the low time and the period, as the CPU made them |
| 0x50–0x54 | The same, as the timer measured them |
| 0x58 | INTFLAG of the timer after the period |
| 0x5C | First error where none is expected |
| 0x60–0xB8 | Zero |
| 0xBC | CRC-32 |

| Bit | Check |
| --- | --- |
| 0 | `Busy` for a second pin on a line and for a second `attach`, and the line is free after `detach` |
| 1 | 4, 4 and 8 calls for the accelerometer's pin |
| 2 | 4, 4 and 8 calls for A4, and the levels follow the pull |
| 3 | No call without an edge |
| 4 | Two masked edges give one call, after the mask |
| 5 | No call after `detach`, also for the next user of the line |
| 6 | An edge during a call gives another one |
| 7 | The timer's times are within 200 cycles of the CPU's |

Results are 0 for none, 1 `Busy`, 2 `Timeout`, 3 `ChannelInUse`, 4 `ChannelLocked`, 5 `UnsupportedPull`, 6 an I2C
error, and 255 not run.

### Infrared record

| Offset | Field |
| --- | --- |
| 0x00 | Magic bytes `49 52 32 31` (`IR21`) |
| 0x04 | Version, currently 2 |
| 0x08–0x0C | Pass and fail bitmasks |
| 0x10 | Nominal CPU frequency in Hz |
| 0x14 | Units of a frame in whose middle the carrier was on or off when it should not be, or 0xFFFFFFFF |
| 0x18–0x1C | CPU cycles of this frame, and those that it should last |
| 0x20–0x24 | Periods of the carrier at the pin, and the CPU cycles that they took |
| 0x28 | Share of the time for which the pin was high in the mark before these, in thousandths |
| 0x2C | Checks after which the LED was not dark, by bit number |
| 0x30–0x34 | Results, below, of two waits after the DMAC read from an address without memory |
| 0x38 | CPU cycles of the carrier for the proximity sensor |
| 0x3C–0x40 | Counts of the proximity sensor without the carrier and with it, 4096 for the supply, or 0xFFFFFFFF |
| 0x44–0x48 | Frames that came back as sent, and others |
| 0x4C | The first of the others: the command in the low byte, and the address above it |
| 0x50–0x54 | Frames that the receiver dropped, and overruns |
| 0x58 | First error where none is expected |
| 0x5C–0xB8 | Zero |
| 0xBC | CRC-32 |

| Bit | Check |
| --- | --- |
| 0 | Calls in the wrong phase fail with the right error, and the transmitter starts again after `deinit` |
| 1 | The carrier is on and off as the frame says, and the frame lasts its time within 2,600 cycles |
| 2 | A carrier of 37.5 to 38.5 kHz against the CPU clock, high for 25 to 42 % of the time |
| 3 | `stop` in a mark turns the LED off, and the next frame can be sent |
| 4 | `BusError` once, then success, and the next frame can be sent |
| 5 | The proximity sensor reads at least 11 counts more with the carrier than without it, and the carrier lasts less than 4 ms |
| 6 | No received frame differs from the one sent, and the receiver reports a line that is taken |

Results are 0 for none, 1 `Busy`, 2 `NotReady`, 3 `Timeout`, 4 `TooLong`, 5 `BusError`, 6 `NoChannel`,
7 `ChannelInUse` and 8 `ChannelLocked`.

### Touch record

A reading is the sum of 16 samples, so its full scale is 16,368. Pads are in the order A1 to A7.

| Offset | Field |
| --- | --- |
| 0x00 | Magic bytes `54 4F 32 31` (`TO21`) |
| 0x04 | Version, currently 2 |
| 0x08–0x0C | Pass and fail bitmasks |
| 0x10 | Nominal CPU frequency in Hz |
| 0x14–0x2C | For each pad, the average of 100 readings in the low half and their spread in the high half |
| 0x30–0x48 | For each pad, its readings with the pull-down and with the pull-up of its own pin, in steps of 64 and one byte each, and in the high half the largest change by the pulls of all other pads |
| 0x4C–0x58 | Sums of 1, 2, 4, 8, 16, 32 and 64 samples of A1, 16 bits each |
| 0x5A | ADC readings beside measurements of A1, 100 at the end, 16 bits |
| 0x5C–0x74 | CPU cycles of the measurements of A1 with 1 to 64 samples |
| 0x78–0x82 | Readings of A1 with the compensation 0, 0x0800, 0x1000, 0x2000, 0x3000 and 0x3FFF, 16 bits each |
| 0x84–0x8E | Readings of A1 with the gain 1, 3, 7, 15, 31 and 63, 16 bits each |
| 0x90 | Compensation during the readings with different gains: the one whose reading is farthest from the middle of the range, but not at a limit |
| 0x94 | Registers that did not hold what the driver wrote, a bit for each register offset |
| 0x98 | First driver error, below |
| 0x9C | Most reads of `SYNC` that found it set after a write |
| 0xA0–0xA4 | Reads that found `SYNC`, and then `CONVERT`, set after the last start of a measurement by the test itself |
| 0xA8 | CPU cycles of a scan of the seven pads |
| 0xAC–0xB0 | A1 just before the ADC converts, and while it does: the average in the low half and the spread in the high half |
| 0xB4 | Lowest and highest count of the ADC in that time, 16 bits each. 1024 is a quarter of the supply |
| 0xB8 | First error of the ADC, with the numbers of the driver errors |
| 0xBC | CRC-32 |

| Bit | Check |
| --- | --- |
| 0 | `init` |
| 1 | Registers hold what the driver writes, for two settings and two pads |
| 2 | `SYNC` and `CONVERT` are seen set and then clear |
| 3 | All pads read clear of both limits by a 128th of the range |
| 4 | The sum grows with the number of samples, and so does the time from 16 to 64 samples |
| 5 | The reading rises or falls over all compensations |
| 6 | The reading rises or falls over all gains |
| 7 | The pull of its own pin takes the reading of a pad to within an eighth of the limits, and the others change it less than half as much |
| 8 | `deinit` closes the bus gate, `measure` then returns `NotReady`, and `init` starts the block again |
| 9 | While the ADC and the touch controller convert side by side, no call fails, the ADC's readings are a quarter of the supply, and those of A1 stay clear of both limits with the average of before |

Driver errors are 0 for none, 1 `Busy`, 2 `Timeout`, 3 `NotReady`, 4 `ChannelInUse` and 5 `ChannelLocked`. After an error the
test skips the checks that need the block.

### Flash chip record

| Offset | Field |
| --- | --- |
| 0x00 | Magic bytes `46 4C 32 31` (`FL21`) |
| 0x04 | Version, currently 1 |
| 0x08–0x0C | Pass and fail bitmasks |
| 0x10 | Nominal CPU frequency in Hz |
| 0x14 | Identity of the chip, first byte lowest: `C8 40 15` is a GD25Q16C, `EF 40 15` a W25Q16JV, `01 40 15` an S25FL216K |
| 0x18 | Status register. Set bits from bit 2 up can protect blocks |
| 0x1C | Size in bytes |
| 0x20 | Address of the sector that the test changed |
| 0x24 | 1 if that sector was blank |
| 0x28 | Content that an earlier run left in RAM, below |
| 0x2C | Content of the sector at the end, below |
| 0x30 | Attempts of the last restore |
| 0x34 | First driver error, below |
| 0x38–0x3C | CRC-32 of the sector's content before the erase and after the restore |
| 0x40 | CPU cycles of a read of 4 KiB |
| 0x44 | CPU cycles to find the sector |
| 0x48 | CPU cycles of the erase |
| 0x4C | CPU cycles of a write of 3,000 bytes |
| 0x50 | CPU cycles in which the content was only in RAM |
| 0x54–0xB8 | Zero |
| 0xBC | CRC-32 |

| Bit | Check |
| --- | --- |
| 0 | No content of an earlier run is left to restore |
| 1 | The chip answers and has 2 MiB |
| 2 | Short reads that start anywhere agree with one long read |
| 3 | Two reads of the sector agree, and its copy is in RAM |
| 4 | Ranges beyond the end and an unaligned erase are refused |
| 5 | The erased sector is blank |
| 6 | The sector holds what a write across pages put there, and is blank elsewhere |
| 7 | The sector has its content back |
| 8 | The sectors on both sides did not change |

The two contents are 0 if there was nothing to do, 1 if the restore was verified, and 2 if it failed. Driver
errors are 0 for none, 1 `IoError`, 2 `Timeout`, 3 `DeviceBusy`, 4 `NoDevice`, 5 `UnknownCapacity`, 6 `WriteRefused`, 7
another one, and 8 an error of the SPI bus's `init`.

After a hang or a panic between the erase and the restore, the text of the hang record starts with `restored.` or `NOT
RESTORED.`

### Audio record

A count goes from 0 to 4096, the supply. A reading that failed is stored as 0x10000 plus its result, below.

| Offset | Field |
| --- | --- |
| 0x00 | Magic bytes `44 41 32 31` (`DA21`) |
| 0x04 | Version, currently 1 |
| 0x08–0x0C | Pass and fail bitmasks |
| 0x10 | Nominal CPU frequency in Hz |
| 0x14 | First unexpected result, below |
| 0x18–0x1C | Results of `init` and `start` |
| 0x20 | CPU cycles of `start`, with its 50 ms of silence |
| 0x24 | Count of the DAC before the first `start` |
| 0x28–0x38 | Counts during samples of −32768, −16384, 0, 16384 and 32767 |
| 0x3C–0x4C | Counts after each of these, when the queue has run dry |
| 0x50 | Count after `stop` |
| 0x54 | Average CPU cycles of a half of the ring, nominally 384,000 |
| 0x58 | CPU cycles until `flush` returned after 512 samples, nominally 2,304,000 |
| 0x5C–0x60 | Longest interruption of the foreground in CPU cycles, with samples in the queue, and with an empty queue |
| 0x64–0x6C | While the flash was written: halves that ended, pauses of the output, and halves that the queue could not fill |
| 0x70–0x74 | Pauses counted right after interrupts were masked for two and a half halves, and five halves later |
| 0x78 | Result of `start` while the other DMA ring ran |
| 0x7C–0x80 | That ring: halves that ended, and its pauses, bus errors and values out of turn |
| 0x84 | Pauses of the output in all other checks |
| 0x88–0xB8 | Zero |
| 0xBC | CRC-32 |

| Bit | Check |
| --- | --- |
| 0 | `init`, `write`, `start`, `flush`, `stop` and `deinit` in the wrong order give the documented results |
| 1 | The DAC is at half of the supply before, between and after the sounds |
| 2 | The DAC follows the samples |
| 3 | The time of a half is within 10 CPU cycles of the nominal one |
| 4 | `flush` returns six halves after samples for four were queued |
| 5 | Neither interruption takes longer than two characters of a UART at 115,200 baud |
| 6 | No pause while the flash is written |
| 7 | One pause after masked interrupts, counted when the half that began late has ended, and none after that |
| 8 | `stop` drops the queue, and the output works after another `start` |
| 9 | `stop`, `start` and a sound work while the other DMA ring runs, and neither ring pauses or loses a beat |

Results are 0 for none, 1 `Busy`, 2 `Timeout`, 3 `ChannelInUse`, 4 `ChannelLocked`, 5 `NoChannel`, 6 `BusError`, 7
`NotReady`, 8 `NotPlaying`, 9 another error, and 255 not run.

### Microphone record

| Offset | Field |
| --- | --- |
| 0x00 | Magic bytes `4D 49 32 31` (`MI21`) |
| 0x04 | Version, currently 4 |
| 0x08–0x0C | Pass and fail bitmasks |
| 0x10 | Nominal CPU frequency in Hz |
| 0x14 | DSU.DID. Bits 8–11 are the silicon revision, 0 for A, whose I2S does not work |
| 0x18 | First unexpected result, below |
| 0x1C–0x20 | Results of `init` and `start` |
| 0x24 | CPU cycles from `start` to the first samples, nominally 5,767,168 and the time of a `read` |
| 0x28 | Average CPU cycles of a half of the ring, nominally 720,896 |
| 0x2C–0x30 | Shortest and longest `read` in CPU cycles that did not wait for samples |
| 0x34 | Halves that a late `read` reported as lost |
| 0x38 | Gaps reported where none is expected |
| 0x3C | Receive overruns, without those of the start-up |
| 0x40 | Loop-back: position in the pattern, in words, of the first sample. 0xFFFFFFFF if no position fits |
| 0x44–0x48 | Loop-back: samples that differ by more than 1, and halves without one, of 8 |
| 0x4C | I2S.INTFLAG at the end of the loop-back |
| 0x50–0x54 | Microphone: lowest and highest sample, signed |
| 0x58–0x5C | Microphone: signed sum of 4,096 samples, and the average of their squares |
| 0x60–0x64 | First four samples after a restart, 16 bits each, before the offset of the microphone has faded |
| 0x68 | Times, of 32, that the ring paused, went on and reported the gap |
| 0x6C | Bus errors of the DMAC after a pause |
| 0x70 | What went wrong after a pause, a mask: bit 0 a `read` or a new start failed, 1 the ring did not pause, 2 wrong count of lost halves or overruns, 3 no gap reported, 4 a gap reported later, 5 a bus error |
| 0x74 | Result of `start` of the speaker's output |
| 0x78–0x7C | Amplitude that the microphone hears at the tone's frequency, and the largest one beside it, in sixteenths of a sample's step |
| 0x80–0x84 | Pauses of the speaker's output, and halves that its queue could not fill |
| 0x88–0xB8 | Zero |
| 0xBC | CRC-32 |

| Bit | Check |
| --- | --- |
| 0 | `init`, `start`, `stop` and `deinit` in the wrong order give the documented results |
| 1 | The first samples come after eight halves, and before nine |
| 2 | The time of a half is within 156 CPU cycles of the nominal one, without a gap |
| 3 | A `read` takes less than half of the time that its samples last |
| 4 | Reads after interrupts were masked have no gap, and one with interrupts masked gives `Timeout` |
| 5 | A `read` after three halves reports two of them as lost |
| 6 | After interrupts were masked for longer than two halves, the ring goes on and `read` reports the gap once |
| 7 | Loop-back of the pattern |
| 8 | No error during the loop-back, and a restart that undoes its settings |
| 9 | The microphone's samples change and are not at full scale |
| 10 | The microphone hears the tone of the speaker, without a pause or a gap |

Results are 0 for none, 1 `Busy`, 2 `NotSupported`, 3 `Timeout`, 4 `ChannelInUse`, 5 `ChannelLocked`, 6
`NoChannel`, 7 `BusError`, 8 `NotRunning`, 9 another error, and 255 not run.

### Watchdog record

| Offset | Field |
| --- | --- |
| 0x00 | Magic bytes `57 44 32 31` (`WD21`) |
| 0x04 | Version, currently 2 |
| 0x08–0x0C | Pass and fail bitmasks |
| 0x10 | Nominal CPU frequency in Hz |
| 0x14 | First error: 0 none, 1 `Timeout`, 2 `ChannelInUse`, 3 `ChannelLocked`, 4 `AlwaysOn` |
| 0x18 | PM.RCAUSE at the start of the test |
| 0x1C–0x20 | CPU cycles from the start of the watchdog to the warning after 128 and after 512 of its cycles |
| 0x24 | Calls of the warning's callback in both |
| 0x28 | Rate of the watchdog's clock in Hz, from the difference of the two |
| 0x2C | CPU cycles of the longest feed |
| 0x30–0x34 | CPU cycles until a closed window of 128 cycles opens, after the start and after a feed |
| 0x38–0x48 | PM.RCAUSE after each reset, in the order of bits 6 to 10. 0xFFFFFFFF if the reset did not come |
| 0x4C–0x5C | CPU cycles until the warning before each reset, or zero |
| 0x60–0x70 | CPU cycles until each reset, from the feed for the first and from the start for the next two. Zero for the others |
| 0x74–0x7C | CPU cycles from a write of CONFIG, of EWCTRL and of CTRL, with the watchdog off, until SYNCBUSY is first seen set. Zero if it never is |
| 0x80–0x88 | The same until it is last seen set |
| 0x8C | CPU cycles from the end of `hal.init` until the warning 256 cycles after a start before it |
| 0x90 | Calls of the callback for that warning |
| 0x94–0x98 | As 0x1C–0x20, measured after it |
| 0x9C–0xB8 | Zero |
| 0xBC | CRC-32 |

| Bit | Check |
| --- | --- |
| 0 | The callback comes once for each warning, on time, and the rate is in the range of the data sheet |
| 1 | Feeds hold off the warning for longer than the period |
| 2 | A feed takes less than 1,000 CPU cycles, also right after another one |
| 3 | The warning comes when the closed window opens, and a feed after it closes the window again without a reset |
| 4 | No reset after `stop`, and the watchdog is off after it |
| 5 | `ChannelLocked` for another generator and for another divider than the locked ones |
| 6 | A feed in the closed window resets within 7 cycles of the slowest watchdog clock, with the cause `watchdog` |
| 7 | A period of 512 cycles ends within the limits of `times`, with the cause `watchdog` and with the warning on time |
| 8 | A period of 512 cycles after a closed window of 256 cycles ends with the cause `watchdog` and with the warning on time |
| 9 | `watchdog.reset` resets with the cause `watchdog` |
| 10 | `reset.request` resets with the cause `system_request` |
| 11 | After a start before `hal.init`, the callback comes once and on time. Skipped if the reset of bit 10 did not come |

"On time" allows 7 cycles of the watchdog's clock. SYNCBUSY stays set for up to 6 after a write (DS40001882L §14.3.1.8),
and the write acts within them, so the count can begin that long before a start returns or after a feed. In bit 11
the 7 cycles also cover the time that `hal.init` takes, less than a cycle. The length of a cycle comes from the same
part of the run: in bits 0, 3 and 11 from the difference of two warnings, and in bits 7 and 8 from the time between the
warning and the reset. Neither contains the delay of a write. Both have to be in the range of the data sheet. The times
of different parts do not compare, because the frames of a USB host change the rate of the CPU clock. So the test
measures without USB, and connects to the host only for the checks of the feed and of the lock.

The synchronization is only measured. The data sheet disagrees with itself on CONFIG (DS40001882L §18.6.5 and §18.8.2),
and the driver is right with both answers. On the chip that was measured, CONFIG does not synchronize. The write of CTRL
turns the watchdog on, which has to synchronize for about 5 to 6 cycles of the watchdog's clock. If CTRL has zeros
here, the measurement does not work and says nothing about the other two.

### RTC record

A tick is one period of the RTC's clock, about 30 µs.

| Offset | Field |
| --- | --- |
| 0x00 | Magic bytes `52 54 32 31` (`RT21`) |
| 0x04 | Version, currently 3 |
| 0x08–0x0C | Pass and fail bitmasks |
| 0x10 | Nominal CPU frequency in Hz |
| 0x14 | Byte: first error, 0 none, 1 `Timeout`, 2 `ChannelInUse`, 3 `ChannelLocked`, 4 `NotForeground`, 5 `NotRunning`, 6 `NotSet`, 7 `NoReference` |
| 0x15 | Byte: PM.RCAUSE at the start of the test |
| 0x16 | Byte: most rounds that one of 200 stamps took |
| 0x17 | Byte: calls of `calibrate` |
| 0x18 | Milliseconds since the end of an earlier run, or 0xFFFFFFFF if its date is gone |
| 0x1C | 16 bits: rate of the RTC's clock in Hz, if the CPU clock has its nominal rate |
| 0x1E | 16 bits: ticks from the start of an alarm in half a second to its callback |
| 0x20 | CPU cycles of the same time |
| 0x24, 0x26 | 16 bits each: CPU cycles of the shortest and the longest stamp |
| 0x28, 0x29 | Bytes: alarms up to 3 ms ahead that came, of 80, and the largest delay in ms |
| 0x2A | 16 bits: milliseconds until an alarm that had 100 left after `set_time` |
| 0x2C | 16 bits: most ticks between two stamps in a row across the overflow |
| 0x2E | 16 bits: ticks as in 0x1E, with the overflow before the alarm |
| 0x30, 0x32 | 16 bits each: milliseconds of the date in 1,000 frames of the host, before and after the last `calibrate` |
| 0x34–0x38 | Rate that the driver uses, in thousandths of a hertz, after `calibrate` and after the watchdog reset |
| 0x3C–0xB3 | Six resets of 20 bytes, in the order of bits 9 to 14 |
| 0xB4 | 16 bits: ticks from the write of the count to the end of `hal.init` after the reset, the last time |
| 0xB6 | 16 bits: the positions of the starts around an overflow. Bit 0 stands for a start of the driver 16 ticks before it, bit 15 for one |
| 0xB8, 0xB9 | Bytes: how many of these starts there were, and after how many the date was not right |
| 0xBA | Signed byte: where the first of the latter was, in ticks after the overflow |
| 0xBB | 0 |
| 0xBC | CRC-32 |

A value of 8 or 16 bits stops at its maximum. Each reset has the date on both sides of it, and the registers of the RTC as the
startup code finds them:

| Offset | Field |
| --- | --- |
| 0x00, 0x02 | 16 bits each: the date before and after the reset, in milliseconds since the date that the test sets, or 0xFFFF if there is none |
| 0x04 | RTC.COMP0 |
| 0x08 | 16 bits: GCLK.CLKCTRL of the RTC |
| 0x0A | 16 bits: RTC.CTRL |
| 0x0C | 16 bits: RTC.EVCTRL |
| 0x0E | Byte: RTC.INTENSET |
| 0x0F | Byte: RTC.INTFLAG |
| 0x10 | Byte: RTC.FREQCORR |
| 0x11 | Byte: RTC.DBGCTRL |
| 0x12 | Byte: PM.RCAUSE |
| 0x13 | Byte: 1 if RTC.COMP0 had the same value before the reset |

| Bit | Check |
| --- | --- |
| 0 | The rate is in the range of the data sheet |
| 1 | 200 stamps in a row go up by no more than their reads take, and each needs one round, or up to three at 8 MHz |
| 2 | `calibrate` without a host gives `NoReference` |
| 3 | An alarm in half a second comes once and on time, by the date, by the count and by the CPU clock |
| 4 | Alarms 0 to 3 ms ahead, at 80 phases of the RTC's clock, come once each, never early and no more than 1 ms late, or 2 ms at 8 MHz |
| 5 | An alarm follows a new date, comes at once if the new date has passed it, and does not come after it was cleared or replaced |
| 6 | The count goes on across an overflow, and an alarm behind it comes on time |
| 7 | A quarter of the counter's range moves the mark in the driver's record and sets the compare to the next one, without an alarm and after one was cleared |
| 8 | After `calibrate`, 1,000 frames of the host take 996 to 1,004 ms of the date. With a CPU clock that does not follow the frames, `NoReference` |
| 9 | The date and its rate outlive a system reset request, after an overflow that the driver has counted |
| 10 | The same for a reset by the watchdog |
| 11 | After a system reset request with an overflow that the driver has not seen, the date is right or there is none |
| 12 | No date after one bit of the driver's record has changed |
| 13 | No date if the counter has started again |
| 14 | No date if the RTC had no clock at the reset |
| 15 | The date is right after a start at each of the 16 ticks before an overflow, and stays right when the overflow has passed |

Bits 9 to 14 also check the reset cause. The checks that compare the RTC with an earlier measurement of its rate allow 0.2 %
and two ticks, since neither clock keeps its rate.

If bit 15 fails and no start was without the right date, some of the positions had no start: the time from the write of the
count to the end of `hal.init` varies too much.

If bits 9 and 10 fail with no date after the reset, the registers show why. A running RTC with its clock has 0x4204 in
GCLK.CLKCTRL, 0x0002 in RTC.CTRL, and zeros in RTC.EVCTRL, RTC.FREQCORR and RTC.DBGCTRL. The driver assumes nothing about
RTC.COMP0, RTC.INTENSET and RTC.INTFLAG.

### Sleep record

A tick is one period of the RTC's clock, about 30 µs.

| Offset | Field |
| --- | --- |
| 0x00 | Magic bytes `4C 50 32 31` (`LP21`) |
| 0x04 | Version, currently 1 |
| 0x08–0x0C | Pass and fail bitmasks |
| 0x10 | Nominal CPU frequency in Hz |
| 0x14 | Rate of the RTC's clock in Hz, if the CPU clock has its nominal rate |
| 0x18 | Byte: first error, 0 none, 1 `Timeout`, 2 `ChannelInUse`, 3 `ChannelLocked`, 4 `NotForeground`, 5 `RtcNotRunning`, 6 `NotRunning`, 7 `NotSet`, 8 `Busy`, 9 `AlwaysOn`, 10 the I2C bus, 11 no compare of the RTC |
| 0x19 | Byte: PM.RCAUSE at the start of the test |
| 0x1A | 16 bits: calls after which a mask or the RTC driver was not as before |
| 0x1C | Calls of `power.sleep` |
| 0x20–0x28 | One sleep between two interrupts of SysTick: CPU cycles by SysTick, ticks of the RTC, CPU cycles by TC4 in steps of 1,024 |
| 0x2C | CPU cycles of a call with an interrupt that is pending before the CPU stops |
| 0x30 | 16 bits: ticks from the start of an alarm in 100 ms to the end of the sleep |
| 0x32 | 16 bits: microseconds from a time in 100 ms to the end of the sleep, or 0xFFFF if it ended before |
| 0x34 | 16 bits: milliseconds until the accelerometer had 10 samples and ended the sleep |
| 0x36 | 16 bits: milliseconds until the watchdog's early warning after 128 of its cycles ended the sleep |
| 0x38 | Sleeps until a time, below |
| 0x40 | Sweep: a match of TC4 at each CPU cycle around the entry |
| 0x4C | Sweep: a match of TC4 at random moments, with a time that is further away |
| 0x58 | Sweep: an alarm around the entry, in steps of 5 CPU cycles |
| 0x64 | Sweep: the control, a WFI with interrupts on, for which the test asks too early |
| 0x70 | Sleeps until a time that is within 25 ticks of an alarm, below |
| 0x78 | Sweep: the interrupt of SysTick around the entry |
| 0x84 | 16 bits: frames of the host during a sleep of a second, or zero without a host |
| 0x86 | 16 bits: calls that this sleep took |
| 0x88 | CPU cycles, with a sign, from the moment that a count of the RTC and its rate give for a compare to the compare. A count is some ticks old when it can be read, so the compare comes earlier |
| 0x8C–0xB8 | Zero |
| 0xBC | CRC-32 |

A value of 16 bits stops at its maximum. Sleeps until a time have four of them: how many, how many ended early, the
longest delay in microseconds, and in how many the RTC and SysTick did not agree or the delay was too long. A check of
many rounds stops after 20 bad ones. A sweep has five fields:

| Offset | Field |
| --- | --- |
| 0x00 | 16 bits: rounds |
| 0x02 | 16 bits: rounds in which the CPU stopped. In the others the interrupt came before that |
| 0x04 | 16 bits: rounds in which the call returned too late, so the interrupt was slept over |
| 0x06 | 16 bits: the first round in which the CPU stopped |
| 0x08 | Most CPU cycles from the interrupt to the return, without the rounds that were too late |

| Bit | Check |
| --- | --- |
| 0 | `NotForeground` with interrupts masked and in a handler, and `RtcNotRunning` for a time without `rtc.init`, while a sleep without a time works |
| 1 | SysTick, the RTC and TC4 count through a whole period of SysTick, and agree |
| 2 | An interrupt that is already pending ends the sleep at once |
| 3 | An alarm ends a sleep on time |
| 4 | A time ends a sleep, not early and less than 4 ms late |
| 5 | The interrupt pin of the accelerometer ends a sleep, after a time of the accelerometer's own clock |
| 6 | The early warning of the watchdog ends a sleep on time |
| 7 | Sleeps until a time from 0 to 700 ms away, or past, are never early and at most 3 ms and 2 % of a period of SysTick late, and the RTC and SysTick agree on them |
| 8 | No match of TC4 around the entry is slept over, and matches came before and after the CPU stopped |
| 9 | The same while the call also sets the RTC for a time |
| 10 | The same for an alarm |
| 11 | A time and an alarm next to each other: neither early nor lost |
| 12 | A sleep goes on when the RTC driver moves the mark of its record, at each quarter of the counter's range |
| 13 | An overflow of the counter ends a call, and the time that the program waits for stays right |
| 14 | No interrupt of SysTick around the entry is slept over, or lost for the time |
| 15 | The control loses at least one match of TC4 |
| 16 | A sleep that an alarm ends before its time is judged as early |
| 17 | A sleep of a second with USB on is not early, and the host's frames were counted through it. Without a host only the former |
| 18 | After every call interrupts are on, the interrupt enables are as before, and the RTC driver has no end of a sleep left |

### Standby record

A tick is one period of the RTC's clock, about 30 µs.

| Offset | Field |
| --- | --- |
| 0x00 | Magic bytes `53 42 32 31` (`SB21`) |
| 0x04 | Version, currently 1 |
| 0x08–0x0C | Pass and fail bitmasks |
| 0x10 | Nominal CPU frequency in Hz |
| 0x14 | Rate of the RTC's clock in Hz, if the CPU clock has its nominal rate |
| 0x18 | Byte: first error, as in the [sleep record](#sleep-record), and 12 `NoReference` |
| 0x19 | Byte: PM.RCAUSE at the start of the test |
| 0x1A | 16 bits: calls after which a mask, a sleep mode or the RTC driver was not as before |
| 0x1C | Calls of `power.sleep` |
| 0x20–0x28 | A standby until an alarm in a second: ticks of the RTC, CPU cycles by SysTick, CPU cycles by TC4 in steps of 1,024 |
| 0x2C–0x34 | The same for an idle |
| 0x38 | 16 bits: ticks of the first standby |
| 0x3A | 16 bits: ticks until the end by an alarm in 100 ms |
| 0x3C | 16 bits: ticks until the end by a time in 100 ms. The sleep itself may take up to 3,804 before a calibration, and the way in and out comes on top |
| 0x3E | 16 bits: ticks until the accelerometer had 10 samples and ended the standby |
| 0x40 | 16 bits: ticks until the watchdog's early warning after 128 of its cycles ended the standby |
| 0x42 | 16 bits: a bit for each wake line that did not do what it should, below |
| 0x44 | A match of TC4 at each CPU cycle around the entry, below |
| 0x50 | A match of TC4 at random moments |
| 0x5C | An alarm around the entry, below |
| 0x64 | A sample of the accelerometer around the entry |
| 0x6C | A feed of the watchdog around the entry, and the early warning after it |
| 0x74 | The interrupt of SysTick around the entry: 16 bits each for the rounds, those in which it came before the clocks stopped, those with a wrong time afterwards, and the CPU cycles before it at which the two meet |
| 0x7C | Sleeps until a time that is within some ticks of an alarm, below |
| 0x84 | Sleeps until a time from 0 to 3 s away |
| 0x8C | The same after the calibration |
| 0x94, 0x96 | 16 bits each: ticks in which the accelerometer had five samples, awake and in standby |
| 0x98 | 16 bits: most rounds that a stamp right after a sleep took |
| 0x9A | 16 bits: most CPU cycles of the last round of such a stamp |
| 0x9C | Milliseconds since the end of an earlier run, or 0xFFFFFFFF if its date is gone |
| 0xA0–0xA6 | 16 bits each: the date before and after the system reset request, then before and after the watchdog reset, in milliseconds since the date that the test sets |
| 0xA8 | Rate of the RTC's clock by the frames of the host, in thousandths of a hertz, or zero without a host |
| 0xAC | Milliseconds from the end of USB to the end of the test. A host can compare them with its own clock |
| 0xB0 | Signed: as at 0x88 of the [sleep record](#sleep-record) |
| 0xB4–0xB8 | Zero |
| 0xBC | CRC-32 |

A value of 16 bits stops at its maximum. The bits at 0x42, for a wake line on pad A5 whose level comes from its own pull
resistor:

| Bit | Case |
| --- | --- |
| 0, 1 | A line for the low level, with the pin low and high |
| 2, 3 | A line for the high level, with the pin low and high |
| 4, 5 | A line for the low and for the high level, with the pin high, while pad A4 makes an edge for a callback |
| 6 | A line for the low level that the accelerometer drives |

A match of TC4 has six fields of 16 bits: rounds, rounds that the match has ended, rounds that went on until their time,
rounds that went on although the handler of the match had run, the latest match that has ended a round, and the earliest
that has not. TC4 stops with the clocks, so a match that comes after them does not count as lost.

An event around the entry has four fields of 16 bits: rounds, rounds in which it came after the test's last look, rounds in
which it was slept over, and most ticks from it to the return. Sleeps until a time have four too: how many, how many ended
early, in how many `hal.time` was ahead of the RTC or too far behind, and most ticks after the time that the driver
guarantees. A check of many rounds stops after some bad ones.

| Bit | Check |
| --- | --- |
| 0 | `RtcNotRunning` before `rtc.init`, and `NotForeground` with interrupts masked and in a handler |
| 1 | The first standby ends. An alarm, the accelerometer and the early warning would each end it |
| 2 | Only the RTC counts through a standby. SysTick and TC4 count less than 4 ms, or 7 ms at 8 MHz |
| 3 | All three count through an idle |
| 4 | An alarm ends a standby on time |
| 5 | A time ends a standby, not early and on time by the guarantee |
| 6 | The interrupt pin of the accelerometer ends a standby, and `Slept.lines` names it |
| 7 | The early warning of the watchdog ends a standby on time |
| 8 | A wake line ends a standby at its level and only there, and a line with an edge next to it calls back once |
| 9 | No match of TC4 around the entry is slept over, and matches came before and after the clocks stopped |
| 10 | The same for a match at a random moment of the call |
| 11 | No alarm around the entry is slept over |
| 12 | A time and an alarm next to each other: neither early nor lost |
| 13 | No sample of the accelerometer around the entry is slept over |
| 14 | A wrap of SysTick around the entry is counted once, whether it comes before or after the clocks stop |
| 15 | Sleeps until a time are never early, `hal.time` is never ahead, and both are late by no more than the driver allows |
| 16 | The samples of the accelerometer take the same time awake and in standby, to 2 % |
| 17 | The watchdog counts on in a standby that begins at any moment after a feed |
| 18 | A standby goes on when the RTC driver moves the mark of its record, at each quarter of the counter's range |
| 19 | An overflow of the counter ends a call, and the time that the program waits for stays right |
| 20 | The date outlives a system reset request, after an overflow in a standby |
| 21 | The same for a reset by the watchdog in a standby |
| 22 | With USB on the sleep is an idle that names USB, and without it a standby again |
| 23 | As bit 15 after the calibration. Without a host with the rate from before |
| 24 | After every call the interrupt enables, the sleep mode, SysTick and the wake lines are as before, and the RTC driver has no end of a sleep left |

### Standby driver record

| Offset | Field |
| --- | --- |
| 0x00 | Magic bytes `53 44 32 31` (`SD21`) |
| 0x04 | Version, currently 1 |
| 0x08–0x0C | Pass and fail bitmasks |
| 0x10 | Nominal CPU frequency in Hz |
| 0x14 | Byte: first error of the sleep and of its sources, as in the [standby record](#standby-record) |
| 0x15 | Byte: first error of another driver, 0 none, 1 any other, 2 `Busy`, 3 `Timeout`, 4 `NoChannel`, 5 `NotReady`, 6 `BusError`, 7 `DmaFailed`, 8 `Overrun`, 9 `NotPlaying`, 10 `ChannelInUse`, 11 `ChannelLocked` |
| 0x16 | 16 bits: calls after which a mask, a sleep mode or the RTC driver was not as before |
| 0x18 | Calls of `power.sleep` |
| 0x1C, 0x1E | 16 bits each: the drivers that did not work before the first standby, and after one. Bits 0 to 8 are I2C, SPI, DMA, ADC, touch, external interrupt, UART, audio, infrared |
| 0x20 | Standbys after which all drivers were used |
| 0x24–0x2C | A standby until an alarm in a second, after all this: ticks of the RTC, CPU cycles by SysTick and by TC4 |
| 0x30 | Touch: 16 bits each for the reading before the standbys, the lowest and the highest after one |
| 0x36 | The same for a quarter of the supply, read by the ADC |
| 0x3C | The same for the level of the DAC while the audio output plays |
| 0x42 | Zero |
| 0x44–0x8B | Calls for a standby while something works, 8 bytes each: DMA, I2C, UART, audio, audio that plays nothing, infrared transmitter, infrared receiver, application, too short |
| 0x8C–0xB8 | Zero |
| 0xBC | CRC-32 |

A value of 16 bits stops at its maximum. Calls while something works have four of them: how many, how many were a standby or
an idle for another reason, all reasons that they gave as the bits of `power.Holds`, and the milliseconds of the work.

| Bit | Check |
| --- | --- |
| 0 | Every driver works before the first standby |
| 1 | Every driver works after each standby, without a new setup of those that were on |
| 2 | Only the RTC counts through a standby after the DMA transfers and the audio output's ring |
| 3 | An enabled DMA channel keeps the sleep at Idle 0, and the transfer is whole |
| 4 | An I2C transaction does, until its result is taken |
| 5 | The UART does, and the bytes arrive |
| 6 | The audio output does, while it plays and while it does not, and it plays without a gap |
| 7 | The infrared transmitter does, and the frame has its length |
| 8 | The infrared receiver does |
| 9 | A hold of the application does, until the last one is released |
| 10 | A time less than 2 ms away does |
| 11 | After every call the masks, the sleep mode, SysTick, the wake lines and the RTC driver are as before |

### Brown-out record

| Offset | Field |
| --- | --- |
| 0x00 | Magic bytes `42 4F 32 31` (`BO21`) |
| 0x04 | Version, currently 1 |
| 0x08–0x0C | Pass and fail bitmasks |
| 0x10 | Nominal CPU frequency in Hz |
| 0x14–0x18 | PM.RCAUSE at the start of the test, and that of a reset which the test did not cause, or zero |
| 0x1C | DSU.DID. Bits 8 to 11 are the silicon revision, 0 for A |
| 0x20 | SYSCTRL.BOD33 as the test found it |
| 0x24–0x28 | The two words of the user row |
| 0x2C–0x38 | The detector without an action, at the level to come: the level, reads of its status, how many of them saw a supply below the level, and 1 if the interrupt flag has kept such a moment |
| 0x3C–0x48 | The same at the highest level below the least supply |
| 0x4C | SYSCTRL.BOD33 after `set` |
| 0x50–0x54 | Error of `set`, and its time in CPU cycles |
| 0x58 | 1 if the supply was below the level while the detector was armed |
| 0x5C–0x6C | Errors of `check`: as found, after `set`, with a low level, without an action, with the detector off |
| 0x70–0x74 | PM.RCAUSE after the system reset request and after the reset by the watchdog |
| 0x78–0x7C | SYSCTRL.BOD33 after these |
| 0x80 | First error of a driver |
| 0x84 | Sleeps in standby with the armed detector |
| 0x88–0x8C | SYSCTRL.BOD33 after them, and 1 if the supply was below the level |
| 0x90–0xB8 | Zero |
| 0xBC | CRC-32 |

The errors are 0 none, 1 `SupplyTooLow`, 2 `Timeout`, 3 `BrownOutDetectorOff`, 4 `BrownOutWithoutReset`,
5 `BrownOutLevelTooLow`, 6 one of another driver, and 7 `NotRestored`.
Error 8 means that the flash driver of a settings store does not say the same as `check`.

| Bit | Check |
| --- | --- |
| 0 | At both levels the detector was ready and saw no low supply |
| 1 | `set` returned no error, the register has the setting, and `check` accepts it |
| 2 | No low supply and no reset while the detector was armed and the load came and went |
| 3 | `check` refused the three settings that do not guard the flash |
| 4 | After the system reset request the cause was right and the level was the delivered one |
| 5 | All sleeps were standbys, with no low supply after them, and the setting was still there |
| 6 | As bit 4, for the watchdog |

### Key-value store record

A field of 16 bits has the lower address first. Moments are in CPU cycles from the start of the driver's call.

| Offset | Field |
| --- | --- |
| 0x00 | Magic bytes `4B 56 32 31` (`KV21`) |
| 0x04 | Version, currently 4 |
| 0x08–0x0C | Pass and fail bitmasks |
| 0x10 | Nominal CPU frequency in Hz |
| 0x14 | PM.RCAUSE at the start of the test |
| 0x18–0x1C | SYSCTRL.BOD33 and NVMCTRL.CTRLB, as the test found them |
| 0x20–0x24 | CPU cycles of a page write as the store does it, and of a row erase |
| 0x28 | Two fields of 16 bits: the shortest and the longest time in µs from the start of the watchdog to its reset, of the starts that measured it without USB |
| 0x2C | Two fields of 16 bits: bits after a page write and after a row erase without a reset, 512 and 2,048 if they are complete |
| 0x30 | Two fields of 16 bits: undecided bits, which did not read the same 64 times, after all resets in page writes of the control, and in row erases |
| 0x34–0x38 | Window of a page write, signed: the last reset that left nothing, and the first that left all of it |
| 0x3C–0x40 | The same for a row erase |
| 0x44–0x47 | One byte each for the control of the page write: all resets, those that left a part, those that came before the driver's call or after it, and the resets of the search |
| 0x48–0x4B | The same for the row erase |
| 0x4C–0x50 | The earliest and the latest moment, signed, that a page write of the store was cut at in the window |
| 0x54 | Two fields of 16 bits: resets that the test has seen, and all changes of the store |
| 0x58–0x63 | Six fields of 16 bits for the 120 resets at page writes of the store: how many came inside the write, how many of those left nothing, a part, or all of it, how many left undecided bits, and the most of these |
| 0x64–0x6F | The same for the 60 resets at sector erases |
| 0x70–0x7B | The same for the resets at the page that makes a change valid |
| 0x7C | Two fields of 16 bits: how often the key in work then had its old and its new value |
| 0x80 | Two fields of 16 bits: resets after the store had returned, and resets inside an operation without a finished change since the one before |
| 0x84 | 16 bits: resets after which starts without the repair gave both answers |
| 0x86 | Two fields of 16 bits: starts without the repair, and starts that had to agree after it |
| 0x8A | 16 bits: the most page writes to a row between two complete erases |
| 0x8C–0x93 | Four fields of 16 bits: erases of each of the three sectors, and of the row outside the store |
| 0x94 | Two fields of 16 bits: bytes of stack that `init` and a change of the store used |
| 0x98 | 16 bits: µs of an `init` without a repair |
| 0x9A | 32 bits: µs of the longest `init` after a reset |
| 0x9E | 16 bits: µs of the shortest change |
| 0xA0 | µs of the longest change, with a compaction, before the first reset |
| 0xA4 | Why the test ended early, or zero |
| 0xA8 | Detail of that |
| 0xAC | DSU.DID. Bits 8 to 11 are the silicon revision, 0 for A |
| 0xB0 | 16 bits: µs from the start of the watchdog to its reset in the first start, which had USB on |
| 0xB2 | 16 bits: resets after a time on USB, for no operation |
| 0xB4 | 16 bits: cuts after which the page that makes a change valid read as complete at times and not at others |
| 0xB6–0xB8 | Zero |
| 0xBC | CRC-32 |

| Bit | Check |
| --- | --- |
| 0 | A page write and a row erase take no longer than the data sheet allows, and a store goes round its sectors and opens again without a reset |
| 1 | The watchdog resets the chip within the limits of `times`, and nothing else does |
| 2 | At least two resets left a part of a page write, and one without a reset completes |
| 3 | The same for a row erase |
| 4 | At least half of the resets at page writes of the store came inside one, at least 20 left a part of it, and at least 10 left undecided bits |
| 5 | The same for sector erases |
| 6 | After at least 4 resets, starts without the repair gave both answers |
| 7 | After each reset the key in work had its old or its new value, the same at every later start, and every other key its own |
| 8 | No sector was erased 500 times, and no row was written more than eight times between two erases |

| Early end | Meaning | Detail |
| --- | --- | --- |
| 1 | The store returned an error | 1 `TransferTooLarge`, 2 `OutOfRegion`, 3 `Unaligned`, 4 `NotErased`, 5 `Timeout`, 6 `ProgrammingError`, 7 `LockError`, 8 `NvmError`, 9 `VerifyFailed`, 10 `Corrupt`, 11 `NotOpen`, 12 `FormatMismatch`, 13 `EmptyValue`, 14 `ValueTooLong`, 15 `NoSpace`, 16 `BufferTooSmall` |
| 2 | A reset that the test did not cause | PM.RCAUSE |
| 3 | The RAM did not outlive a reset | |
| 4 | A reset did not come, or not in time | CPU cycles, or zero |
| 5 | The watchdog did not start | |
| 6 | The row outside the store does not work | as for 1 |
| 7 | The store did not come to an operation that a reset is for | |
| 8 | A key has lost its value | the key, and in the upper half 0 for no value or 1 for another one |
| 9 | The key in work has neither its old nor its new value | as for 8 |
| 10 | The store had returned, and the key has its old value | as for 8 |
| 11 | A sector was erased 500 times | the sector, or 3 for the row outside the store |
| 12 | A key reads its old value at one time and its new one at another | as for 8 |
| 13 | The store wants to write to a row for the ninth time since its last erase | the row, from 0 |

### USB record

The script prints it in words. It also reads the record after each step, so its log has what was measured up to
then even if the board does not come back. Numbers of samples, errors and other events are 16 bits wide and stop at
65,535. So do times in CPU cycles.

| Offset | Field |
| --- | --- |
| 0x00 | Magic bytes `55 53 32 31` (`US21`) |
| 0x04 | Version, currently 3 |
| 0x08–0x0C | Pass and fail bitmasks |
| 0x10 | Nominal CPU frequency in Hz |
| 0x14 | One byte each: 1 if the driver runs in the interrupt, last step in the order of `Step` in the source, end of the test (below), silicon revision, 0 for A |
| 0x18–0x24 | CPU cycles in 2,048 periods of OSCULP32K: before the first attach, with the host's frames, suspended, after the resume |
| 0x28 | CPU cycles in 100 frames of the host |
| 0x2C–0x2E | Enumerations, and those with more than one address or more than two bus resets |
| 0x30–0x32 | Milliseconds from an attach to the configuration: the first one, the longest one |
| 0x34–0x38 | Before and after the first bus reset, one byte each: EPSTATUS of endpoint 1 with every bit set, of endpoint 2 with every bit clear, and of endpoint 0, and EPCFG of endpoint 1 |
| 0x3C–0x3E | From the last look before a SETUP changed BK0RDY or BK1RDY to RXSTP: samples, longest time in CPU cycles, too long by up to one look at each register |
| 0x40–0x43 | One byte each: EPSTATUS before that change and at it, times that RXSTP came first, times that it did not come |
| 0x44–0x4A | From the last look before the first byte of the buffer changed to RXSTP: samples and longest time on an idle endpoint, then after an abandoned status |
| 0x4C–0x50 | A status that was withdrawn by hand after `RXSTP`, which was cleared before: samples, the longest time in CPU cycles up to which none went out, and the next time in the sweep, 0 if none went out at all |
| 0x52–0x56 | The same with `RXSTP` still set |
| 0x58 | Longest time of an EP0 arm by the driver, in CPU cycles with interrupts masked |
| 0x5A–0x5C | Numbers of the requests that came twice, and gaps in them |
| 0x5E | Zero |
| 0x60–0x64 | Packets to a halted endpoint whose OUT bank is closed, one byte each: packets, those that set TRCPT0, moved the toggle, and wrote to the buffer. Then in 16 bits the largest BYTE_COUNT |
| 0x66–0x6A | The same with an open bank |
| 0x6C–0x76 | Packets that the driver took back: to the host, sent and not sent, from the host, received and not received, those that ended meanwhile, and errors |
| 0x78–0x82 | The same by hand |
| 0x84–0x86 | Echo: packets, errors |
| 0x88–0x8A | Abandoned requests, errors |
| 0x8C–0x90 | Halts, wrong packets of the host, wrong packets of the device |
| 0x92 | Serial port: closes at 1200 baud, of which the script makes one |
| 0x94–0x9A | Load: packets in 32 bits, times that RAMACER set, wrong packets |
| 0x9C–0x9F | Load: halves of the microphone's ring, and in one byte each its gaps and overruns |
| 0xA0–0xA4 | Load: NeoPixel frames, pauses within one, and in 32 bits the blocks of 4 KiB that the DMA controller moved |
| 0xA8–0xA9 | One byte each: suspends by the host, and the result of the remote wakeup (below) |
| 0xAA | What the flags did in `suspended`, a mask (below) |
| 0xAC–0xAE | Remote wakeup: microseconds from the call to the signal, and length of the signal |
| 0xB0–0xB2 | The same mask for the attachment without a host, and the length of the signal in microseconds |
| 0xB4–0xB8 | Serial port: sessions, errors, and in 32 bits the frames received |
| 0xBC | CRC-32 |

| Bit | Check |
| --- | --- |
| 0 | The driver takes packets back without losing or doubling one |
| 1 | The same by hand |
| 2 | RXSTP sets at most 1 µs after a SETUP takes back the first bank |
| 3 | RXSTP sets at most 10 µs after the first byte of a SETUP |
| 4 | A status that is withdrawn within 2.4 µs after RXSTP does not go out, and no request is lost or comes twice |
| 5 | The driver's arms of EP0 are short enough for that |
| 6 | The CPU clock is within 0.25 % of the host's |
| 7 | Each enumeration took one address and at most two bus resets |
| 8 | The state before the first bus reset was as written. What the reset changes is only recorded |
| 9 | Echo |
| 10 | Requests after abandoned ones succeed |
| 11 | Halts, set and cleared during traffic |
| 12 | Packets under load, without RAMACER |
| 13 | The microphone and the NeoPixels keep their deadlines under load |
| 14 | Suspend and resume by the host, and SUSPEND sets again after a remote wakeup |
| 15 | Remote wakeup: a signal of 1 to 15 ms, WAKEUP, and frames of the host after it |
| 16 | Without a host, SUSPEND sets, sets again after a signal, and SOF stays clear |
| 17 | Without a host, a signal of 1 to 15 ms, and WAKEUP |
| 18 | Serial port: no session gets data of another one, and none is lost. The close at 1200 baud counts once |

The end is 0 for none, 1 the script, 2 the script over the serial port, 3 no host, 4 no script, and 5 a silent
script. The remote wakeup is 0 not tried, 1 done, 2 `NotSuspended`, 3 `NotSupported`, 4 `NotConfigured`, 5
`NotEnabledByHost`, 6 `Timeout`, and 7 no suspend by the host. The bits of the masks are:

| Bit | Seen |
| --- | --- |
| 0 | SUSPEND set |
| 1 | SUSPEND set again after it was cleared, in the same silence |
| 2 | SUSPEND set again after a signal |
| 3 | SOF set, or FNUM moved, without a frame |
| 4–5 | The device's own signal began, and ended |
| 6 | The signal set WAKEUP |
| 7 | The signal cleared SUSPEND |
| 8 | SUSPEND was set when the signal began |
| 9–10 | The host's frames came back after the signal, and after the suspend that the host ended |

### Hang record

After a hang or a panic, if the host has ended the test, or if the watchdog did not start, the row holds this 64-byte
record instead:

| Offset | Field |
| --- | --- |
| 0x00 | Magic bytes `48 47 32 31` (`HG21`) |
| 0x04 | Version, currently 2 |
| 0x08 | Test: the magic bytes of the record that the test would have written |
| 0x0C | Step, in the order of `Step` in the source file of that test, from 0 for startup |
| 0x10 | PM.RCAUSE |
| 0x14 | Return address of a panic, otherwise zero |
| 0x18 | Start of the panic message, `the watchdog does not run`, or `aborted by host`, zero-filled. The flash chip's test puts a note before it |
| 0x3C | CRC-32/ISO-HDLC of bytes 0x00 through 0x3B |
