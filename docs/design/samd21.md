# SAMD21 startup, clocks and time base

Covers: port/microchip/samd21/, examples/microchip/samd21/, drivers/src/storage/spi_nor.zig

Hardware citations: "DS" is the SAM D21/DA1 family data sheet DS40001882L, "ER" is the silicon
errata DS80000760M, "ARM" is the ARMv6-M Architecture Reference Manual DDI 0419E. The ATSAMD21G18A is
device variant A, so where the data sheet has one table per variant, the table for variant A is cited.

## Purpose

A port for the SAMD21 family, first chip ATSAMD21G18A, with one startup sequence that every
image shares: it sets the vector table, the flash wait states, the CPU clock and a microsecond time
base, in that order, before `main`. An image changes the clock or gives the time base away with a
comptime option; it does not write its own startup. The first board is the Adafruit Circuit
Playground Express, which boots through its UF2 bootloader.

This doc covers what later drivers build on: the chip definition, startup, clocks, time, GPIO, internal flash
and the memory layout of UF2 boards. Peripheral drivers that share a state machine with an ISR or with DMA get
their own design: [DMAC](samd21-dmac.md), [SERCOM](samd21-sercom.md), and one for each group of
[devices on the board](#drivers-for-the-devices). So does [USB](samd21-usb.md).

## Code map

- `port/microchip/samd21/src/chips/ATSAMD21G18A.atdf`: vendor register definition.
  `port/microchip/samd21/patches/serial_number.zon` adds the serial number words from DS 10.3.3.
- `tools/regz/src/atdf.zig`: turns an instance with several register blocks into one peripheral
  per block.
- `port/microchip/samd21/src/hal.zig:init`: the startup sequence. `HAL_Options`: its options.
- `port/microchip/samd21/src/hal/clocks.zig:Config`: a clock choice. `main_hz`: the CPU, AHB and
  APB rate, known at comptime. `enable_bus` and `disable_bus`: a peripheral's APB gate. `open_bus`
  also removes a write protection that an image inherited. `connect`
  and `disconnect`: a generic clock channel, named by its `CLKCTRL` ID. `hal/clock_channels.zig`: the
  record of the connected channels and the rules for them, apart from the registers. `lock`: a channel that
  nothing changes until the next power-up.
- `port/microchip/samd21/src/hal/time.zig`: `get_time_since_boot`, `get_ticks`, `Timeout`, `sleep_us`,
  `sleep_ms`, and the SysTick handler.
- `port/microchip/samd21/src/hal/calibration.zig`: factory calibration values and serial number.
- `port/microchip/samd21/src/hal/gpio.zig`, `hal/flash.zig`, `hal/drivers.zig`: pins, internal
  flash, and the adapters to the base driver interfaces.
- `port/microchip/samd21/src/hal/brown_out.zig:set`: the level at which a falling supply resets the chip. `check`:
  whether that level guards the flash. `restore`: puts an earlier setting back. `Group`: the levels of the data sheet in
  millivolts. See [Supply](#supply). `hal/clock_config.zig:least_supply_mv`: what a CPU clock and its wait states need.
- `port/microchip/samd21/src/hal/dmac.zig`: DMA channels, described in [DMAC](samd21-dmac.md).
- `port/microchip/samd21/src/hal/events.zig`: the owner of each channel of the event system. Its registers belong
  to these drivers, and nobody resets it.
- `port/microchip/samd21/src/hal/adc.zig`: analog readings, described in [ADC](samd21-adc.md).
- `port/microchip/samd21/src/hal/eic.zig`: pin interrupts and pin events, described in
  [external interrupts](samd21-eic.md).
- `port/microchip/samd21/src/hal/watchdog.zig`, `hal/reset.zig`: the watchdog, why the chip last reset, and a reset
  on request, described in [watchdog and reset cause](samd21-watchdog.md).
- `port/microchip/samd21/src/hal/rtc.zig`: the date and an alarm, described in [low power and RTC](samd21-low-power.md).
- `port/microchip/samd21/src/hal/power.zig`: sleep until a time or an interrupt, described in the same document.
- `port/microchip/samd21/src/hal/infrared.zig`: the infrared LED and receiver, described in
  [infrared](samd21-infrared.md).
- `port/microchip/samd21/src/hal/usb.zig`: the USB device controller, described in [USB](samd21-usb.md).
- `port/microchip/samd21/build.zig`: the chip and board targets, with the memory each may use.
- `port/microchip/samd21/src/hal/atomic.zig`: the atomic library calls the compiler emits, since
  ARMv6-M has no exclusive access instructions. Portable drivers use them.
- `port/microchip/samd21/src/boards/adafruit_circuit_playground_express.zig`: pin names, the
  clock choice, `reset_to_bootloader` and `least_supply_mv`, the least regular supply of the chip.

## Relation to the SAMD51 port

The two families share a peripheral naming style but not the blocks startup needs:

| Need | SAMD21 | SAMD51 |
| --- | --- | --- |
| Oscillators | SYSCTRL | OSCCTRL, OSC32KCTRL, SUPC |
| Generic clocks | GCLK v2: indirect `CLKCTRL`, `GENCTRL`, `GENDIV` with an ID field | GCLK v4: `PCHCTRL[n]`, `GENCTRL[n]` arrays |
| Bus clock gates | PM | MCLK |
| Main clock | 48 MHz DFLL | 120 MHz DPLL |
| CPU | Cortex-M0+ | Cortex-M4F with cache |

`port/microchip/samd51` holds a chip definition and no HAL. SAMD21 is therefore a separate,
self-contained port, as each family in this tree is. Module and option names here (`clocks.Config`,
`clocks.main_hz`, `time_base`) describe the job and not the block, so a SAMD51 HAL can use the same
names. SERCOM, TC/TCC and EIC are close enough across the two families to share code later; that
is decided when a second user exists.

The ATDF is stored in the port instead of being downloaded. The mirror this tree uses for Microchip
packs has no SAMD21 pack, and the vendor serves it with a content type that Zig's package
fetcher rejects. The file is Apache-2.0 and is never edited; corrections go in `patches/`.

The ATDF gives two peripherals more than one register block: PORT (the APB block and the
single-cycle IOBUS alias) and FUSES (factory calibration, temperature log, user row). `regz` emits
one peripheral per block, named after the block. An instance with a single block keeps the
instance's name.

## Invariants

- **One startup path.** `hal.init` establishes CPU, bus and clock state, then starts time.
  A peripheral driver resets its own peripheral, including any inherited interrupt setup and
  write protection. Handoff enters in privileged Thread mode on the image's main stack.
  A system reset is required if the previous image gated PM or its bridge, or made PAC0
  inaccessible while protecting PM (DS 11.6.1 and 16.6.2.6). A root `init` that
  replaces it calls `hal.init` first, or accepts that no HAL driver may be used.
  DS 10.3 and 17.6 tie brown-out configuration and oscillator calibration to the
  part and its supply, so startup preserves those settings. An image that knows its
  board [raises the brown-out level](#supply) itself. DS 15.6.3.4 write
  locks and an always-on watchdog survive a software handoff. The previous image
  must leave a usable supply and arrange service for an inherited watchdog.
- **Rates are comptime.** `clocks.main_hz` comes from the selected `Config`. No driver measures
  or stores a clock rate. A clock that cannot start panics; startup never continues at another rate.
- **Selection order.** `microzig_options.hal.clock`, then the board's `clock`, then the chip default.
- **Wait states first.** The flash wait states for the new rate are in place before generator 0
  changes to a faster clock.
- **`MANW` stays set.** Startup sets `NVMCTRL.CTRLB.MANW` and nothing clears it, so a stray write to
  a flash address cannot program flash (ER 1.11.2).
- **The DFLL is requested before it is configured.** Either generator 0 is running from it, or the
  first write is `DFLLCTRL` with `ENABLE` set and `ONDEMAND` clear, which is the errata's own way to
  request it. Every other DFLL write follows a wait for `DFLLRDY` (ER 1.2.1; DS 17.6.14 drops writes
  made while `DFLLRDY` is clear). The HAL writes `DFLLCTRL` whole and never reads it: a read of a
  DFLL register holds the bus until it is synchronized, unless the DFLL is disabled (DS 17.6.14).
- **Every wait in startup is bounded** by an iteration count, since no time base exists yet.
- **Startup never waits on an on-demand oscillator.** `ONDEMAND` is clear while the HAL waits for a
  ready bit, or generator 0 is requesting the oscillator, because a stopped on-demand oscillator need not report ready (DS 14.6, 17.8.9).
- **Startup enables interrupts.** `hal.init` returns with interrupts on, whatever the mask was.
- **Bus clock before generic clock.** A driver opens the APB gate, then connects its channel, and
  closes in the opposite order. A read-synchronized register read with its APB clock stopped and its
  generic clock running can freeze the bus (ER 1.5.1).
- **Generic clock channels can be shared.** TC4 with TC5, TCC2 with TC3, TCC0 with TCC1, and the slow
  clock of all SERCOMs are one channel each (DS 15.8.3). The APB gate belongs to one peripheral; the
  channel does not. `connect` does nothing when the channel is already connected to the requested
  generator, and returns an error when it is connected to another. The driver of a peripheral on a shared
  channel never calls `disconnect`; only the image does, when it has stopped every user. Such a driver
  leaves its APB gate open, since the channel keeps running.
- **A clear `CLKEN` does not mean that a channel is off.** A write to it reads back only after it has
  crossed into the channel's clock domain (DS 15.6.3.1). A generator that no peripheral uses may stand still,
  so a channel that is on can read as off until its peripheral asks for the clock. The HAL therefore keeps
  its own record of the channels it connected, and no code waits for `CLKEN` to read 1.
- **Delays use the fastest clock.** `sleep_us` and `sleep_ms` count for the highest rate
  the data sheet gives the selected clock, so a delay is not short. Timestamps use the nominal rate, but for the time of a
  [standby](samd21-low-power.md#time-across-a-standby), whose least possible length they gain.
- **SysTick priority is 0.** The SysTick handler runs at the highest maskable priority, so no
  interrupt can observe a wrap that hardware has acknowledged and the handler has not counted.
  NMI and HardFault handlers must not read time.
- **Interrupts are not masked for a whole SysTick period.** A longer mask loses one period of the time
  since boot. Driver time-outs end all the same (see Time base).
- **Shared registers.** `GCLK` indirect accesses, `PM.APBxMASK`, `PORT.PMUX` and `NVMCTRL` commands
  are read-modify-write or multi-step, and each runs in a critical section. Pin output,
  direction and toggle use the set, clear and toggle registers and need none.
- **Atomic calls mask interrupts** for a few instructions and nest inside a critical section.
- **The last 72 bytes of RAM belong to no image.** 64 of them hold the RTC's
  [record](samd21-low-power.md#record), and the last 8 are the bootloader's on a UF2 board. The linker never places
  the stack or data there. An image that derives its own memory map from the board target and
  covers these bytes, or the flash of the bootloader, does not compile.

## Design tables

### Phases

| Phase | Entered by | Truth holds in |
| --- | --- | --- |
| Reset | reset, or a jump from a bootloader or debugger | hardware; HAL state is undefined |
| Clocking | `hal.init` | `SYSCTRL.PCLKSR`, `GCLK.STATUS` |
| Ready | `time.init` returns | `SysTick.CSR.ENABLE`, `epoch` |
| Failed | a bounded wait expires | panic; the CPU stays on the last clock that worked, and time is not available |

### Ownership

| State | Writer | Reader | Rule |
| --- | --- | --- | --- |
| Generator 0 and the DFLL | `hal.init` | hardware | nothing writes them later, also not for a [sleep](samd21-low-power.md#what-sleep-does-to-the-port) |
| Generators 1, 3 to 8 | the image, through `clocks` | drivers | generator 1 is kept for a crystal reference; a driver takes a generator as a parameter. With a DFLL clock, they can select OSC8M as a 1 MHz source |
| Generator 2 | hardware reset (32 kHz, for the watchdog) | WDT, RTC, SERCOM time-outs | the software reset in step 6 restores its reset setting, unless an earlier image locked it until the next power-up; the HAL leaves it |
| Record of connected channels | `clocks.connect`, `disconnect`; startup step 6 clears it | `clocks` | starts empty with RAM, before a root `init` runs; only inside a critical section |
| SysTick | `time` when `time_base = .systick` | `time` | an image that installs its own SysTick handler must select `.none`; otherwise a compile error |
| `epoch` | the SysTick handler; `power`, for a wrap that came around a standby while the interrupt was off | `time`, any context | word-sized; read inside a critical section together with the counter |
| Offset of the time | `time.advance`, only upward; step 1 clears it | `time`, any context | critical section, the same as for `epoch` |
| `NVMCTRL.CTRLB` | `hal.init` | hardware | whole-register write, twice in startup and nowhere else. `SLEEPPRM` is `DISABLED` each time |
| `NVMCTRL` page buffer and command | `flash` | `flash` | one caller at a time; load, command and wait are one critical section |
| `SYSCTRL.BOD33` | the hardware at every reset, from the user row; then `brown_out`, for the image | `brown_out.check`, for the driver of a flash storage | foreground only, one call at a time. No critical section: no handler of the HAL uses the register. `hal.init` leaves it alone |

### Startup sequence

| Step | Action | Reason |
| --- | --- | --- |
| 1 | Mask interrupts; stop and clear SysTick; clear pending SysTick and PendSV and reset SCR; disable and clear all NVIC lines and reset system handler and NVIC priorities | A debugger or a serial bootloader can start the image without a reset |
| 2 | Write `VTOR` with the flash table, unless core already installed a RAM table | The UF2 bootloader does this; a debugger that starts the image does not |
| 2a | Unlock PM through PAC0, restore reset AHB and APB masks, and unlock SYSCTRL, GCLK, NVMCTRL, PORT and DMAC. Clear `DMAC.CTRL`, which holds `DMAENABLE`, and wait until `DMAENABLE` reads 0. Wait for NVMCTRL READY, set PM.SLEEP to Idle 0 and disable inherited PM, SYSCTRL and NVMCTRL interrupt sources | DS 11.6.1, 16.6.2.6, 16.8, 17.8, 20.6.2.2 and 22.8. A DMA channel of an earlier image could write to the new image's RAM |
| 3 | Set `NVMCTRL.CTRLB`: `MANW`, the larger of the current and the new wait states, and `SLEEPPRM` = `DISABLED` (3), which keeps the flash awake in every sleep mode | ER 1.11.2; DS Table 37-42; ER 1.14.2 and 1.5.8, see [low power](samd21-low-power.md#startup) |
| 4 | OSC8M: `ENABLE` set, `ONDEMAND` clear, `PRESC` divide by 1 for `.osc8m` and by 8 (the reset value) otherwise, calibration and range unchanged; wait `OSC8MRDY` | The next steps move the CPU to it; it resets to a divider of 8 (DS 17.8.9) |
| 5 | Wait for any inherited GCLK synchronization. If generator 0 runs from the DFLL: wait `DFLLRDY`, write `DFLLCTRL` as `ENABLE` and `ONDEMAND`, wait `DFLLRDY`. Then write generator 0 to OSC8M; wait `SYNCBUSY` | DS 15.6.2.6. After a reset this changes nothing |
| 6 | `GCLK.CTRL.SWRST`; wait for `SWRST` and `SYNCBUSY` to clear | Stops generators and peripheral clocks an earlier image left on (DS 15.6.2.2). The record of connected channels is cleared with them. A running RTC gets its channel back at once ([why](samd21-low-power.md#startup)) |
| 7 | Set `PM.CPUSEL` to divide by one, then each `APBxSEL`. Write only a divider that differs, clear CKRDY before the write and wait for it after. After a reset this changes nothing | One rate for CPU, AHB and APB. No APB clock may run faster than the CPU (DS 16.6.2.4), and DS 16.6.2.5 promises CKRDY only for a change |
| 8 | Start the DFLL, or stop it, for the selected clock (below) | |
| 9 | For a DFLL clock: set OSC8M's `ONDEMAND`; write generator 0's `GENDIV` then `GENCTRL`, one 32-bit write each; wait `SYNCBUSY` after each | DS 15.6.2.1; the changeover is free of glitches (15.6.2.6). With `ONDEMAND` set, OSC8M is disabled while no peripheral requests it (DS 14.6, 17.8.9) |
| 10 | Write `NVMCTRL.CTRLB` again, with exactly the wait states of the new rate | Fewer wait states when the clock slowed |
| 11 | Clear external pending interrupts again, start the time base, enable the line of the watchdog if its callback was set before `hal.init`, and enable interrupts | An inherited mask would otherwise stop time after one period. Step 1 disabled the line of a [watchdog that covers startup](samd21-watchdog.md#sequences) |

Step 5's two `DFLLRDY` waits go on when their bound expires instead of failing: an earlier image can
have left the DFLL in USB recovery mode, where the bit is not reliable (ER 1.2.3).

Step 5 waits for an idle GCLK before selecting and reading generator 0's source
(DS 15.6.4.1 and 15.6.6). An image started without a reset over a crystal or DPLL
clock relies on those sources still having `ONDEMAND` set, their reset value.

### Clock choices

| `clocks.Config` | Rate | Range without USB | Use |
| --- | --- | --- | --- |
| `.osc8m` | 8 MHz, `PRESC` divide by 1 | 7.8 to 8.16 MHz over temperature and supply (DS Table 37-57) | low power, or better serial timing without a crystal |
| `.dfll48m` | 48 MHz | 45 to 49 MHz with the factory calibration (DS Table 37-52) | chip default |
| `.dfll48m_usb` | 48 MHz | as `.dfll48m` | boards with USB and no crystal; follows the 1 ms start-of-frame once a host is connected |

Step 8 for each choice. "Wait" is a bounded wait for `DFLLRDY`:

- All three first write `DFLLCTRL` with only `ENABLE`, which requests the DFLL and stops any closed
  loop, and wait.
- `.osc8m` then writes `DFLLCTRL` with zero, which stops the DFLL. It does not read `DFLLCTRL` to
  find out whether it was running, because that read can stall the bus.
- `.dfll48m` then writes `DFLLVAL` with the factory `COARSE` and with `FINE` (default 512, the value
  the data sheet characterises), and waits.
- `.dfll48m_usb` then writes `DFLLMUL`, waits, writes `DFLLVAL` as above, waits, and writes `DFLLCTRL`
  once with `ENABLE`, `MODE`, `USBCRM` and `CCDIS`, and `QLDIS` clear (DS 17.6.7.2.2). `DFLLMUL` comes
  first because writing it resets `FINE` to its midpoint (DS 17.8.12). `MUL` is 48000, the DFLL cycles
  in one 1 ms frame; `FSTEP` is 10, the value the data sheet characterises, and `CSTEP` 7, the value
  the board's bootloader uses, although the coarse search does not run in this mode. Startup polls no
  DFLL status after the last write (ER 1.2.3).

Until a host sends frames the DFLL has no reference and runs as if open loop (DS 17.6.7.1.6), so
`.dfll48m_usb` also works on a battery.

`Config` also takes `fine`, for an image that knows a better value for its part, and `min_supply_mv`
(default 2700). The selected nominal rate and supply floor determine the wait
states. An image that sets `fine` vouches that it does not take the DFLL above the
49 MHz that delays allow for.

A factory calibration field that reads all ones was never programmed. The HAL then uses the values
Microchip's and Adafruit's own code use: DFLL `COARSE` 31, USB `TRANSN` 5, `TRANSP` 29, `TRIM` 3.

### Time base

SysTick counts CPU cycles from `period - 1` to 0 with `period = MHz × 2^18`. At 8 and 48 MHz the
period fits the 24-bit counter and lasts 262,144 µs, so

    µs = epoch × 2^18 + elapsed / MHz + offset

needs one 32-bit division. The offset is the time that passed while SysTick stood still, in whole microseconds.
`get_ticks` adds it at the nominal rate, so both agree. SysTick then wraps at multiples of its period plus the
offset, which `get_offset` returns. A delay compares `get_ticks`, a 64-bit cycle count, against a deadline
computed from the clock's highest rate and rounded up, so on a typical part it runs a few percent
long. `get_time_since_boot` uses the nominal rate; a driver that turns its difference into a minimum
time adds its own margin.

SysTick becomes pending in the cycle its counter reaches 0, and reloads one cycle later (ARM
B3.3.1). `elapsed` is therefore 0 when the counter reads 0, and `period - counter` otherwise: the
new period begins in the cycle that sets the pending bit.

Reading, inside a critical section:

1. Read the counter, then `ICSR.PENDSTSET`.
2. Not pending: the counter belongs to `epoch`.
3. Pending: the wrap happened and is not yet counted. Read the counter again; it belongs to
   `epoch + 1`.

**Time-outs of drivers** (`time.Timeout`). While interrupts are masked, one wrap stays pending
and later ones are lost, so `get_ticks` stops advancing beyond that and jumps back by one period at each
lost wrap. A plain comparison with a deadline further away than that would never end. Every driver wait
that is not a count of register reads therefore uses one helper:

- It holds the last value of `get_ticks`, the cycles counted so far, and the limit: the time-out in
  cycles of the clock's fastest rate, rounded up as for a delay.
- Each check adds the difference to the last value. If the value went back, a wrap was lost, and it adds
  one period to the difference. The value can go back by less than a period only, so the sum is right.
- An offset that `advance` adds between two checks counts as time. It can hide that a wrap was lost between the same
  two, and then the wait is a period longer.
- It has expired when the sum reaches the limit.
- `Timeout.since` counts from an earlier value of `get_ticks`. Until its first check it can miss lost wraps,
  which only makes the wait longer.

The sum never runs ahead of real time, so a wait never ends early. The offset does not change that, since a standby adds no
more than has passed. It ends with interrupts masked for any
length, in a critical section, an ISR or a panic handler. It misses time only if two checks are more than
a period, 262 ms, apart while interrupts are masked, and then the wait is longer. Waits check in a loop,
so this needs a foreign mask or a halt of that length. Drivers with such waits need
`time_base = .systick`; with `.none` they do not compile.

Alternatives considered: TC4 with TC5 is the only 32-bit timer pair on the 48-pin package, and the
Circuit Playground Express needs TC5 for audio pacing. The RTC counts at most
32 kHz and each read crosses clock domains. Both can become another `time_base` value if a
board needs `hal.time` to run in standby by itself. SysTick stops there, and `power.sleep` corrects the time from the
RTC afterwards.

### Events × phases

| Event | Reset | Clocking | Ready | Failed |
| --- | --- | --- | --- | --- |
| SysTick wrap | step 1 discards an inherited one | cannot happen, SysTick is stopped | handler increments `epoch` | cannot happen |
| Wrap while interrupts are masked | as above | cannot happen | stays pending; readers add it; one wrap is kept, a second is lost | cannot happen |
| Source not ready in its bound | cannot happen | to Failed | cannot happen | n/a |
| USB start-of-frame appears or stops | cannot happen, USB is off | cannot happen | DFLL starts to follow it, or holds its last value; `main_hz` is unchanged | cannot happen |
| Other interrupt | masked by step 1 | masked. An early warning of the watchdog stays pending until step 11 | runs | masked by the panic handler |
| Reset request | to Reset | to Reset | to Reset | to Reset |

### Entry points × phases

| Entry point | Reset, Clocking, Failed | Ready | From an ISR |
| --- | --- | --- | --- |
| `hal.init` | called once, from Reset | restarts time from 0; only startup calls it | no |
| `time.get_time_since_boot`, `get_ticks` | from startup step 1 on, returns 0: SysTick is stopped with its counter at 0, `epoch` is 0 and nothing is pending. A panic handler or logger may call it | yes | yes, except NMI and HardFault |
| `time.advance` | no | with interrupts masked, for a time that has passed at least | with interrupts masked |
| `time.sleep_us`, `sleep_ms` | panics: time does not advance. A panic handler must not call it | yes | only if the ISR's priority is below SysTick's, or for less than one period |
| `time.Timeout` | no driver can wait yet; time stands still | yes | yes, except NMI and HardFault |
| `clocks.enable_bus`, `disable_bus`, `connect`, `disconnect` | no, but for `watchdog.start` with a locked clock | yes | yes |
| `clocks.configure_generator` | as above | yes, before connecting users | no |
| `watchdog`, `reset` | yes; `watchdog.start` needs a locked clock | yes | [some](samd21-watchdog.md#entry-points--phases) |
| `rtc` | no | yes | [all but `init` and `calibrate`](samd21-low-power.md#rtc) |
| `power.sleep` | no | yes, with interrupts on | no: `NotForeground` |
| `gpio` | yes | yes | yes |
| `flash` | no | yes | no |
| `brown_out.set`, `configure`, `restore` | yes: they need no time base, only registers. Their waits are bounded by a count | yes. After an error of `set` or `configure` the setting that was found is back, with its action | no |
| `brown_out.check`, `level_of`, `read_control`, `read_status` | yes | yes | yes, but not while `set` runs |

With `time_base = .none`, the `time` functions are compile errors that name the option.

### Timing budget

| Interval | Limit | Source |
| --- | --- | --- |
| DFLL start | 9 µs maximum | DS Table 37-52 |
| OSC8M start | 3.3 µs maximum | DS Table 37-57 |
| Interrupts masked | under 262 ms | SysTick period |
| Flash page program, row erase | 2.5 ms, 6 ms maximum; code running from flash stalls | DS Table 37-45 |
| Page programs per row between erases | 8; 4 on parts for 105 °C | DS 37.12, note to Table 37-42; DS 38.7 |
| Start of the brown-out detector | 2.2 µs typical | DS Table 37-23 |

### Spec rules

| Rule | Source | Where it is met |
| --- | --- | --- |
| 1 wait state above 24 MHz at 2.7 V or more; up to 3 below that | DS Table 37-42 | startup steps 3 and 10 |
| `GENCTRL` and `GENDIV` are written as single 32-bit words | DS 15.6.2.1 | `clocks` |
| Disable a generic clock and see `CLKEN` clear before changing its generator | DS 15.6.3.3 | `clocks.connect` selects the generator with `CLKEN` clear. `clocks.disconnect` departs from the order, see "Clock channels" |
| Select a register through its ID with an 8-bit write before reading it | DS 15.6.4.1 | `clocks`, in a critical section |
| PA24 and PA25: no pull-down, pulls off before a peripheral takes the pin, input only by on-demand sampling through the APB | ER 1.13.1, 1.13.3, 1.13.4 | `gpio`: outputs use the IOBUS alias, reads use the APB block, and the upper byte of port A samples on demand when PA24 or PA25 are inputs |
| Flash page buffer takes 16- or 32-bit writes only | DS 22.6.4.3 | `flash` copies through words |
| `NVMCTRL.ADDR` counts 16-bit units | DS 22.6.4.5.1 | `flash` |
| After loading the page buffer and issuing Write Page, read once from flash as the AHB0 barrier; clear the page buffer before loading it | DS 22.6.4.3.1, 22.6.4.4 | `flash` |
| Clear `PROGE`, `LOCKE` and `NVME` before a command and check them after it | DS 22.8 | `flash`, as separate errors, then a read-back |
| The level of `BOD33` changes only while the detector is off, or it can reset the chip | DS 17.8.14 | `brown_out`: off without an action, then the new level, then on, then the action |
| `BOD33` ignores a write while an earlier one synchronizes | DS 17.6.9.3 | `brown_out` waits for `PCLKSR.B33SRDY` before and after each write, and then reads the register back |
| Disable the SysTick interrupt before entering Standby; run the sleep instruction from RAM or with `SLEEPPRM` 3 | ER 1.5.7, 1.5.8 | `SLEEPPRM` in startup steps 3 and 10. `power` turns the SysTick interrupt off around a standby and nothing else enters one |
| `SLEEPPRM` must be 3 before the Idle 1, Idle 2 or Standby modes | ER 1.14.2 | startup steps 3 and 10, on every revision. The item does not name Idle 0, the mode of a bare WFI |

### GPIO bias and sampling

On a pulled input the output latch selects the pull direction, so `put` and
`toggle` also change its bias (DS 23.6.3). On PA24 and PA25, selecting output
or clearing the latch disables the pull before the direction or latch changes.
The HAL rejects enabling a pull on these two pads while they are outputs or
assigned to a peripheral. Digital_IO leaves the input buffer enabled in both
directions and samples the pad through PORT.

### Clock channels

A channel is in use when the HAL's record has it or its `CLKEN` reads 1. The bit covers a channel that
something other than the HAL turned on, and the record covers one whose `CLKEN` reads 0. `GEN` reads back
right in both cases. Code that turns a channel on does it through `connect`, or the record misses it.

| Channel | `connect` to its generator | `connect` to another | `disconnect` |
| --- | --- | --- | --- |
| not in use | turns it on | selects the generator, then turns it on | nothing to do |
| in use | nothing to do | `ChannelInUse` | turns it off |
| write-locked | nothing to do | `ChannelLocked` | `ChannelLocked` |

A locked channel counts as connected to its generator whatever `CLKEN` reads. A watchdog reset clears the
record and keeps the lock, and the next `connect` to the same generator succeeds.

`connect` waits for `SYNCBUSY` only. `disconnect` also waits for `CLKEN` to clear, which takes
edges of the channel's clock, and its generator may have stopped with the peripheral. It therefore
selects generator 0, which always runs, before it clears `CLKEN`. This changes the generator of a channel
that is on, which can put a glitch on its clock (DS 15.6.3.3) and gives the peripheral the CPU clock for
a moment. The caller stops every peripheral on the channel first. The watchdog is one of them: it would
expire early.

A synchronization timeout is `Timeout`. The channel then stays in the record, so `disconnect` can be called
again. Keep the APB gate open until it succeeds.

An image configures its unused generators with `configure_generator` before connecting channels.
`lock` connects a channel and locks it with its generator, through every reset but a power-up (DS 15.6.3.4). It is for
the watchdog, which has to survive startup step 6. GCLK ignores a write to a locked generator, so
`configure_generator` reads the settings back and returns `ChannelLocked` if they are not the requested ones.
The image must use a generator it owns, at 1 kHz or more: the time-outs cover synchronization to such a
generator. A slower 32 kHz source in `configure_generator` does not compile.

## UF2 bootloader memory layout

The Circuit Playground Express runs Adafruit's `uf2-samdx1` bootloader:

| Range | Use |
| --- | --- |
| flash `0x00000` to `0x02000` | bootloader, protected by the `BOOTPROT` fuse |
| flash `0x02000` to `0x40000` | application, vector table first |
| RAM `0x20000000` to `0x20007FB8` | application |
| RAM `0x20007FB8` to `0x20007FF8` | the RTC's [record](samd21-low-power.md#record), which outlives resets and other images |
| RAM `0x20007FF8` to `0x20008000` | kept free; the last word is the bootloader's reset flag |

The bootloader checks the application's reset vector, loads its stack pointer, sets `VTOR` and jumps.
It does this before it sets up clocks, so an application normally starts with the reset clocks, the
brown-out detector armed and the watchdog off. Startup does not rely on any of it.

The reset flag says what the next reset does: one value keeps the bootloader running (the same as a
double press of reset), another skips its wait. `board.reset_to_bootloader` writes the first and
requests a system reset. RAM keeps its content across that reset. Without the reserved words the
initial stack would overwrite the flag, and an unlucky stack value could read as a request.

The bootloader also reads flash word `0x020B4`, which the vector table of this chip does not reach.
The value `0x87EEB07C` there makes every reset stay in the bootloader.

A bare-chip target keeps the whole flash, leaves out the same RAM and produces an ELF for a debug probe. The board
target produces a UF2 file for family `SAMD21`.

### Storage above the image

A program that keeps data in the internal flash takes it from the end, and the linker must leave it out. A target
derived from the board's does that: end its flash region where the storage starts, as `with_reserved_memory` in
`examples/microchip/samd21/build.zig` does for the self-tests. An image that grows into the storage then fails to link.
`hal.drivers.InternalFlash` compares its region with that end at comptime. A region that starts lower, in the image or
the bootloader, does not compile, and neither does one that ends beyond the flash. A UF2 file that covers only the
image leaves the storage as it is, since the bootloader erases only the rows in the file.

The bootloader's drive holds `CURRENT.UF2`, a copy of the whole flash from 0 to `0x40000`. An
image can therefore leave a result in flash and have it read back without a debug probe.
`startup_self_test` does this with the last row, which its linker script leaves out of flash.
Copying a UF2 to the drive erases only the rows that the file covers, so an earlier result stays
until the test overwrites it.

## Supply

A CPU at 48 MHz with one wait state needs 2.7 V (DS Table 37-42). Below that it may read wrong instructions, also while it
writes the flash. The brown-out detector `BOD33` has to reset it before, and the level with which the chip is delivered acts
only at about 1.65 V. So a program that writes the flash raises the level first:

```zig
try hal.brown_out.set(.{ .supply_mv = board.least_supply_mv });
```

`set` takes the least supply that the board has in regular operation. From then on the detector resets the chip before the
supply falls below the voltage that the clock and the wait states of the image need, or below `floor_mv` if that is given.
It chooses the least level that does this for the chip's revision, which it reads from `DSU.DID`. If any revision could
trip at the board's supply, the call does not compile.

| Least supply for the CPU | Revisions | Level | Resets below, at least | Never resets above |
| --- | --- | --- | --- | --- |
| 1.62 V: up to 14 MHz without a wait state, 28 MHz with one, 42 MHz with two, 48 MHz with three | A to F (DS Table 37-21) | 6 | 1.62 V | 1.745 V |
| | G and later (DS Table 37-22) | 7 | 1.62 V | 1.795 V |
| 2.7 V: up to 24 MHz without a wait state, 48 MHz with one | A to F | 39 | 2.72 V | 2.92 V |
| | G and later | 41 | 2.712 V | 3.07 V |

"Resets below" is the least `VBOD-` and "never resets above" is the greatest `VBOD+`, so tolerance and hysteresis are
inside. The data sheet has them for the levels 6, 7, 39 and 48 only. For a level between two of these the driver takes the
straight line between them and adds a margin of one step, 34 mV (DS Table 37-23), on both sides. That is why revision G
takes level 41 and not 40. There is no table for revisions after G, and the driver treats them as G.

**On the Circuit Playground Express the level is far enough from the supply.** Its regulator holds 3.2 V at least, with
its tolerance, load, temperature and input taken together (`least_supply_mv` in the board file has the sum and its
source). That is 280 mV above the greatest `VBOD+` on revisions A to F, and 130 mV on G. The level does act when the
board runs from a battery that is nearly empty, since the regulator then follows the battery down, or when a load goes
beyond what the regulator can give. Then the chip restarts with the level of the user row. A bootloader that sets a
level itself may wait there for the supply. If the image starts, `set` returns `SupplyTooLow` until the supply is back,
and the level that it found stays in force. If that is the delivered one, the image runs on with it, so a program that
got this error must not write the flash. A board with a lower supply can use three wait states or a slower clock, which
need 1.62 V.

### The brown-out detector

| Phase | Entered by | What a supply below the level does |
| --- | --- | --- |
| As found | every reset: the user row gives `ENABLE`, `ACTION`, `HYST` and `LEVEL` (DS 10.3.1 and 17.6.9.1, Tables 10-7 and 16-2). A bootloader may then have set another level | resets the chip, if the user row or the bootloader says so. As delivered that is at level 7, or at level 34 on parts qualified to AEC-Q100 (DS Table 10-7) |
| Off | `set`, with `ACTION` cleared in the same write | nothing |
| Watching | `ENABLE` with the new level and without an action | sets `PCLKSR.BOD33DET`. `set` waits for a run of reads that are ready and good, longer than the detector's start |
| Armed | the action, in a last write | resets the chip, with the cause `brown_out_supply` |
| Put back, which ends as As found | an error in Off or Watching | nothing until the last write, which has the action again. That write waits for no good supply, so a supply below the level that was found resets the chip then |

| Event | As found, armed | Off, watching |
| --- | --- | --- |
| The supply falls below the level | reset; the level of the user row is back | no reset for the new level. `set` puts the setting back that it found, whatever level that has, and returns `SupplyTooLow` |
| A reset of any kind | the level of the user row is back, so every start of the image calls `set` | the same |
| Standby | the detector is off unless `RUNSTDBY` is set, and starts again at the wake | cannot happen: `set` runs in the foreground and does not sleep |
| The register takes no write, or the detector never gets ready | noticed by the next `set` | `Timeout`, and the setting that was found is back |
| It does not take the setting that was found either | cannot happen | `NotRestored`: the detector may be off or without an action until the next reset |

- **The chip is not guarded for the time of `set`**, most of which is the run of good reads. An image calls it before it
  writes flash.
- **`set` writes the register only.** The user row keeps the delivered level, so a level that does not fit a board is gone
  with the next reset, and the bootloader never runs with it. The other side is that the bootloader writes flash with the
  level that it has chosen itself: newer versions of `uf2-samdx1` set level 39, older ones do not touch the detector.
- **That a reset by software or by the watchdog brings the delivered level back is a reading of the data sheet.** It names
  the power-on reset (17.6.9.1) and "a device reset" (10.3.1), and Table 16-2 has these resets clear all of the chip but a
  few blocks, of which `SYSCTRL.BOD33` is none. `brown_out_self_test` asks the chip. If the level stayed, the bootloader
  would run with it, and an image would not notice.
- **Standby keeps its old behavior.** `set` leaves `RUNSTDBY` as it finds it, and that is 0 after a reset. No driver
  writes flash in standby, and the CPU does not run.
- **ER 1.21.1 does no harm.** After an external or a watchdog reset between `VBOD-` and `VBOD+` the chip runs on without
  the hysteresis. The CPU is safe there, since `VBOD-` is above its need.
- **ER 1.20.2 does not apply.** It concerns the interrupt, which nothing uses.
- **A debugger that is attached at power-up masks the reset** (DS 17.5.5), and `check` cannot see that.

`check` reads the detector's setting, the revision and the present wait states, and returns an error if the detector is off,
samples only, has no reset as its action, or acts too late. It is for a driver that writes flash. It says nothing about the
supply itself: `set` has looked at that.

The driver of the [key-value store](kv-store.md#geometry-of-the-samd21) calls `check` when it starts. A detector that acts
during a flash operation cuts it, and the store recovers from such a cut.

## Peripherals the board needs

| Device on the board | Pins | Peripheral |
| --- | --- | --- |
| USB | PA24, PA25 | USB device, DFLL following start-of-frame |
| 10 NeoPixels | PB23 | SERCOM5 as SPI, fed by DMAC |
| LIS3DH accelerometer | PA00, PA01, interrupt PA13 | SERCOM1 I2C, EIC |
| 2 MB SPI flash | PA16, PA20, PA21, select PB22 | SERCOM3 SPI, DMAC |
| Microphone (PDM) | clock PA10, data PA08 | I2S receive on a generator of its own, DMAC ring |
| Speaker and its amplifier's shutdown | PA02, PA30 | DAC, DMAC ring paced by TC5 |
| Infrared transmit, receive, proximity | PA23, PA12, PA04 | TCC0 carrier and TCC1 envelope with DMAC; EIC, event system and TC3; ADC |
| Light sensor, thermistor | PA11, PA09 | ADC |
| Capacitive touch pads | the seven pads other than A0 | PTC on a generator of its own |
| Buttons, slide switch, red LED | PA28, PA14, PA15, PA17 | GPIO, or TCC2 for the LED |
| I2C and UART on the pads | PB02, PB03; PB08, PB09 | SERCOM5, SERCOM4 |

The board also fixes these pin properties:

| Pins | Property |
| --- | --- |
| PA28, PA14 (buttons A, B) | high when pressed; they need the internal pull-down |
| PA15 (slide switch) | high in the "+" position, low in the "-" position; it needs the internal pull-up |
| PA17 (red LED) | lit when high |
| PA30 (amplifier's shutdown) | high turns the speaker on. Reset gives the pin to the debug port with a pull-up (DS 13.5.1, 13.6.2), so the amplifier can be on until the image drives the pin low |
| PA00, PA01, PA14, PA15 | the crystal pins (DS Table 7-3), in use for other devices, so the board has no crystal |
| PA07 (pad A3) | driven low by the chip during its internal start-up on revisions A to D (ER 1.13.2) |

Other pins are inputs without a pull after reset (DS 23.6.2.1).

Three conflicts follow. The NeoPixels and I2C on the pads both use SERCOM5 and share it in time ([SAMD21
SERCOM](samd21-sercom.md)). TC5 belongs to audio, which is why the time base does not use the pair of TC4 and
TC5; the owner of each timer is listed in [SAMD21 infrared](samd21-infrared.md#timers-of-this-port). PA30 is
also the debug clock, SWCLK: once an image drives the amplifier's shutdown pin, a debug probe can attach only
under reset.

### Drivers for the devices

`examples/microchip/samd21` has a self-test for each driver that works on this chip's hardware; it needs no wiring.
Which of them have passed on a board, and what a board still has to show, is in their designs.

| Driver | Serves | Needs |
| --- | --- | --- |
| `hal/adc.zig` ([ADC](samd21-adc.md)) | light sensor, thermistor, proximity sensor, analog pads | nothing |
| `hal/eic.zig` ([external interrupts](samd21-eic.md)) | the accelerometer's interrupt pin, buttons, infrared receiver | nothing |
| `hal/watchdog.zig` ([watchdog](samd21-watchdog.md)) | a program that has to recover from a hang | nothing |
| `hal/rtc.zig` ([RTC](samd21-low-power.md#rtc)) | a program that needs the date across resets, or an alarm | a USB host for `calibrate` |
| `hal/power.zig` ([low power](samd21-low-power.md)) | a program that waits for interrupts or for a time | `hal/rtc.zig` for a sleep until a time |
| `hal/brown_out.zig` ([Supply](#supply)) | a program that writes flash | nothing |
| `InternalFlash` in `hal/drivers.zig` ([key-value store](kv-store.md#geometry-of-the-samd21)) | settings that outlive a loss of power | `hal/flash.zig`, and `hal/brown_out.zig` or another guard of the supply; `hal/watchdog.zig` for the self-test only |
| `drivers/src/ir/nec.zig` ([infrared](samd21-infrared.md)) | remote-control frames; portable, so it has host tests only | nothing |
| `hal/infrared.zig` ([infrared](samd21-infrared.md)) | infrared LED and receiver, light for the proximity sensor | `hal/adc.zig` for the proximity, `hal/eic.zig`, `nec.zig` |
| `hal/ptc.zig` ([touch](samd21-touch.md)) | the seven touch pads | `hal/adc.zig`, for the self-test only |
| `drivers/src/storage/spi_nor.zig`, [below](#the-spi-flash) | the SPI flash; portable | nothing |
| rings in `hal/dmac.zig` ([DMAC](samd21-dmac.md#rings)) | audio in both directions; `dma_self_test` covers them | nothing |
| `hal/pdm_microphone.zig` ([audio](samd21-audio.md)) | the microphone | the rings, and `hal/dac_audio.zig` for the tone in the self-test |
| `hal/dac_audio.zig` ([audio](samd21-audio.md)) | the speaker and its amplifier | the rings, portable `sample_queue`, and `hal/adc.zig` for the self-test only |
| `hal/usb.zig` ([USB](samd21-usb.md)) | USB, as a device | nothing |

These examples show the devices at work on the board:

| Example | Shows |
| --- | --- |
| `infrared` | sending and receiving a frame, proximity |
| `spi_flash` | identity and size, a read, and a write to a spare sector |
| `light_and_temperature` | the light sensor and, by the portable `BetaThermistor`, the thermistor |
| `motion` | sides, taps and falls, reported by the portable `LIS3DH` through its interrupt pin |
| `touch` | seven touch keys, by the portable `TouchPad` |
| `sound_level` | the microphone's level on the NeoPixels |
| `tune` | a tune on the speaker |
| `usb_cdc` | a USB serial port that sends back what it receives |
| `watchdog` | a program that stops feeding the watchdog, the reset, and its cause |

### The SPI flash

`drivers/src/storage/spi_nor.zig:SPI_NOR` is portable, over `DatagramDevice` and `ClockDevice`. On this port
`hal.drivers.SPI_Device` gives the `DatagramDevice`, whose `connect` and `disconnect` frame the chip select.

- `init`: identity and size (command 0x9F);
- `read` at any address;
- `write`, split at pages of 256 bytes, with write enable before each page and a bounded poll of the busy bit;
- `erase_sector`, 4 KiB, polled the same way.

Adafruit has fitted more than one chip. CircuitPython's board file names the S25FL216K, the GD25Q16C and the W25Q16JV
(`EXTERNAL_FLASH_DEVICES` of `circuitplayground_express`), and Arduino's variant the GD25Q16C. All are 2 MiB and
have the commands 0x02, 0x03, 0x05, 0x06, 0x20 and 0x9F in common, with 0x03 at 44 MHz or more, far above the bus's
8 MHz. The bounds cover the longest times in their data sheets:

| Wait | GD25Q16C rev. 3.0 | W25Q16JV rev. H | S25FL216K 002-00719 rev. *K | Bound |
| --- | --- | --- | --- | --- |
| Program a page | 2.4 ms; 6 ms at 125 °C | 3 ms | 5 ms | 10 ms |
| Erase 4 KiB | 300 ms; 500 ms at 125 °C | 400 ms | 200 ms | 1 s |
| Power-up to the first selection | 1.8 ms | 20 µs | 10 µs | 2 ms, by a sleep in `init` |
| Power-up to the first write | 1.8 ms | 5 ms | 10 ms | 12 ms, by repeating write enable until the status shows it |

- **The size comes from the identity.** The third byte is the base 2 logarithm of the size in these chips and many
  others. From 64 KiB to 16 MiB, the limit of a three-byte address, the driver takes an unknown chip. Otherwise `init`
  returns `UnknownCapacity`, because some makers number their chips differently.
- **Every command except the status read waits for the busy bit.** A busy chip ignores other commands. It can be busy
  before `init`, since a reset of the CPU does not stop an erase, and after a call that timed out.
- **Protected blocks are the caller's.** A chip ignores a write to one without an error, and the protection bits differ
  between chips. A caller who can't rule them out reads back.

The driver is polled. Its one shared state is the chip's busy bit, so a table of phases would have one row. An adapter
to `base.BlockMemory` waits for a consumer: that interface has no error for a bus fault or a time-out, and its
`write` erases first. The examples `spi_flash_w25q.zig` of the CH32V and the ATmega speak these commands to a similar
chip and are the prior art; the driver replaces neither. Reading 4 KiB at 8 MHz takes 4.1 ms on the bus.

The flash can hold a user's CircuitPython files. The example `spi_flash` writes only to a sector that is blank. The
self-test (`spi_flash_self_test`, record magic `FL21`) prefers the last blank sector and otherwise takes the last one:

- It copies the sector to RAM, and two reads must agree. The copy has a checksum and is in RAM that the linker leaves
  out.
- It erases, writes, restores and compares. The restore also runs after a failed step, with up to three attempts, and the
  record says whether it was verified.
- After a hang, a panic or a reset in between, the next start finds the copy and restores the sector before anything
  else. A copy stays until a restore has been verified.
- Loss of power, or another program that overwrites the copy, still loses the sector. The test does nothing in that
  window that can be done outside.

## Evidence

- The host tests of `hal/clock_channels.zig` run against a model of GCLK in which `CLKEN` follows a write
  only on a running clock.
- The host model in `hal/tests.zig` runs the startup sequence from reset and from inherited state,
  and covers the order of the steps and every bounded wait.
- `startup_self_test` reads the registers back on the chip. Generator 0 selects the DFLL in both
  DFLL modes, so the generator does not show which one was configured. The test reads `DFLLCTRL`,
  `DFLLMUL` and `DFLLVAL` as well, and `examples/microchip/samd21/src/dfll_check.zig` compares them
  with the selected mode; its host tests reject a state with any of those writes missing. A read
  without a read request holds the bus until it is synchronized (DS 17.6.14), and in USB recovery
  without start-of-frame there may be nothing to synchronize with. So the test requests each read,
  waits for `DFLLRDY` with a time limit, and skips the comparison if USB recovery does not set it.
- `startup_self_test` connects a channel that nothing uses, twice, then to another generator, before and after
  `disconnect`, and records how `CLKCTRL` read.
- Every self-test runs under the watchdog. After a hang or a panic the next start stores the test and
  the step it happened in and goes back to the bootloader. The tests start the [watchdog](samd21-watchdog.md) from
  generator 5 and lock that, because startup step 6 would undo it. A test whose watchdog does not start stores that
  and does not run.
- The examples build the same test for the board target. There it also shows that the image runs
  behind the bootloader, with its vector table at `0x2000`, and `CURRENT.UF2` returns the record.
- A run from reset cannot show the writes that restore a reset value. The example's README lists them.
- `hal/brown_out_tests.zig` runs `set` on a model of the detector: writes that are lost while one synchronizes, a
  start-up time in which the flags are those of before, a reset when the supply is below an armed level or the level
  changes while the detector is on, and every tolerance of the part. No supply and no part lets the change reset the
  chip. After each error the register holds the setting that was found with its action, for settings of a user row, of a
  bootloader and others. Each write in turn is one that the detector does not take. `check` is tested against each
  setting that does not guard the flash, for both groups of revisions.
- `brown_out_self_test` measures on the board that the supply is above the level, and above a higher one, before it arms
  the detector. It also asks which resets bring the delivered level back. It has not run on a board: an emulator with a model
  of the detector runs it, and with a supply that is too low, a detector that never gets ready or a level that outlives
  a reset it fails without a loop of resets. That a falling supply does reset the chip rests on the data sheet.
- `SPI_NOR` has host tests on a model of the chips (`drivers/src/storage/spi_nor_test.zig`): identities, page limits,
  a chip that can't be selected yet, is busy, refuses write enable or never gets ready, and a bus error at each transfer.
  `spi_flash_self_test` has passed on a Circuit Playground Express with silicon revision D, with this driver and an
  earlier form of the clock and DMA drivers below it. That RAM keeps the self-test's copy on the way through the UF2 bootloader rests on the bootloader's linker script, which
  puts its data and stack at the start of RAM.
- That OSC8M stops when nothing requests it rests on the data sheet. Startup guarantees only
  `ONDEMAND`. `PCLKSR.OSC8MRDY` set does not prove that the oscillator runs, since the data sheet does
  not say that the bit clears when an on-demand oscillator stops, and measuring the clock with a
  timer or a pin requests it.

## Prior art

- [`ch32v-startup.md`](ch32v-startup.md): the startup order, comptime rates, a time base that the
  image can give up, and deadlines in counter ticks. Reused as is. That port must migrate existing
  boards; this one starts with a single path.
- `port/nordic/nrf5x/src/hal/time.zig`: extends a short counter with an interrupt, and uses the
  counter's top bit to tell which half `epoch` belongs to. SysTick has one event per period, so
  this design reads the pending bit instead.
- `port/nordic/nrf5x/src/hal/nvmc.zig`: the `Region` shape for internal flash, its bounds checks and
  its verify step.
- `port/raspberrypi/rp2xxx`: `microzig_options.hal` as the place for startup options, and
  `hal/atomic.zig` for the atomic calls. RP2040 needs a hardware spinlock for its second core; one
  core needs only a critical section.
- Adafruit `uf2-samdx1` (MIT): the memory layout, the reset flag, and the DFLL sequence with USB
  recovery on this board.
- `uf2-samdx1`, in its newer versions, also sets `BOD33` at each start: level 39 with the hysteresis and without an
  action, a wait until `PCLKSR.BOD33DET` is clear, and then the reset as the action. `brown_out.set` takes over this
  order, which resets nothing on the way. Different here: bounded waits, an error instead of a wait for the supply, the
  earlier setting back after an error, a level from the clock and the revision, and no moment without the detector
  between the look and the action.
- Adafruit ArduinoCore-samd (LGPL, read for behavior only): the same clock order, and the
  calibration fallbacks. It uses a 1 ms SysTick interrupt; one interrupt every 262 ms costs less.
- CircuitPython `ports/atmel-samd` (MIT): saves the locked `FINE` value in flash on boards without a
  crystal. `Config.fine` is where such a value goes. Reading it back needs to know that the host has
  been sending frames, since the lock bits mean nothing in this mode (DS 17.6.7.2.2), so that belongs
  to the USB driver. That does not need it: hosts [enumerate the device](samd21-usb.md#clock-pads-and-start) without.
- `atsamd-rs` (MIT or Apache-2.0): typed clock ownership. Here the generator is a parameter, as
  in the other ports of this tree.

## Shared patterns

- [Interrupt handling](interrupts.md): the SysTick handler is a HAL default interrupt.
- [Base driver interfaces](base-interfaces.md): the GPIO and clock adapters.
- [Key-value flash store](kv-store.md): `InternalFlash` in `hal/drivers.zig` is its backend for the internal flash.

## Open questions

- Trim `FINE` against OSC8M at startup. OSC8M is several times more accurate than the open-loop
  DFLL, so this would improve serial timing without USB.
- A 48 MHz choice locked to a 32.768 kHz crystal, once a board with one is available to test.
