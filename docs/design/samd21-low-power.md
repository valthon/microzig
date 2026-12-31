# SAMD21 low power and RTC

Covers: port/microchip/samd21/src/hal/power.zig, port/microchip/samd21/src/hal/power_steps.zig, port/microchip/samd21/src/hal/power_holds.zig, port/microchip/samd21/src/hal/rtc.zig, examples/microchip/samd21/src/rtc_self_test.zig, examples/microchip/samd21/src/sleep_self_test.zig, examples/microchip/samd21/src/standby_self_test.zig, examples/microchip/samd21/src/standby_driver_self_test.zig

Status: built. Every number is cited, derived, chosen or measured, and says which.

Citations are those of [`samd21.md`](samd21.md): "DS" is the data sheet DS40001882L, "ER" the silicon errata
DS80000760M, both for device variant A. "Measured" means on an ATSAMD21G18A revision D at room temperature: it shows
how that chip behaves and is no limit for others. "Tick" is one period of the RTC's clock.

## Purpose

An application calls one function to sleep until a time, a pin or an interrupt, and goes on where it stopped, with
`hal.time` corrected for the sleep. An RTC driver supplies the wake by time and keeps the date across sleep and
resets, though not across a loss of power.

| Mode of the driver | Hardware | Runs | Supply current of the chip, typical at 25 °C (DS Table 37-8) | Wake, typical (DS Table 37-11) |
| --- | --- | --- | --- | --- |
| awake | active | everything | 3.4 to 6.3 mA at 48 MHz | |
| `.idle` | Idle 0 | all but the CPU clock: DMA, USB, timers | 2.04 mA at 48 MHz | 4.0 µs |
| `.standby` | Standby | OSCULP32K, RTC, watchdog, pin levels; RAM is kept | 4.06 µA, 12.8 µA at most, plus about 20 µA for the flash setting below | 19.6 µs |

The standby current is the row with the RTC running, at 1 kHz from the crystal; there is none for 32 kHz from
OSCULP32K. At 85 °C that row has 55 µA. The 20 µA are from ER 1.14.2. The wake times are for OSC8M as the main clock.

Not covered:

| Left out | Reason |
| --- | --- |
| Idle 1 and Idle 2 | they save 0.6 and 0.9 mA against Idle 0, but stop the AHB clock and with it DMA (DS 20.6.7) and USB, and ER 1.14.2 applies to them |
| standby while USB is attached | the clock of the block stops. A sleep during a bus suspend would have to answer the bus in time after the wake; no consumer |
| standby with a peripheral at work (`RUNSTDBY`, SleepWalking) | no driver of the port has a use for it; it needs a clock source that runs on, and ER 1.5.3, 1.16.7 and 1.16.9 apply |
| sleep inside `time.sleep_us` | it may be called with a driver at work that the caller does not know of |
| RTC calendar mode, periodic events, frequency correction | see [RTC](#rtc) |
| a wall-clock interface shared with the RP2350 and the CH32V | a design of its own. `get_time` and `set_time` have the names and the unit of the RP2350's, so that it can fit |

## Code map

- `hal/rtc.zig`: `init`, `get_time`, `set_time`, `is_set`, `set_alarm`, `clear_alarm`, `calibrate`, `interrupt`, and
  `stamp`, which `calibrate` uses. `hal/rtc_tests.zig` runs it against a model of the RTC.
- `hal/rtc.zig` also has what `power` needs: `is_running`, `set_sleep_end`, `clear_sleep_end`, `has_sleep_end`,
  `fastest_rate`, `slowest_rate` and `is_early_compare`.
- `hal/dmac.zig`: `has_enabled_channel`, for a standby that DMA has to prevent.
- `hal/power_holds.zig`: `Hold`, `Holds`, and the counters behind `hold` and `release`. `hal/usb.zig`, `hal/uart.zig`, `hal/i2c.zig` with
  `hal/i2c_steps.zig`, `hal/dac_audio.zig` and `hal/infrared.zig` use them ([Holds](#holds)).
- `hal/infrared.zig` waits for less before it resets a TCC ([Errata](#errata)).
- `hal/ptc.zig` leaves `RUNSTDBY` at 0 ([What sleep does to the port](#what-sleep-does-to-the-port)).
- `hal/power.zig`: `sleep`, `Mode`, `Slept`, `Error`, `Hold`, `Holds`, `hold`, `release`. `hal/power_steps.zig`: the
  order of the steps of `sleep` over a hardware type, which `hal/power_tests.zig` runs against a model.
- `hal/eic.zig`: `attach_wake`, and the two calls with which `power` turns the lines on and off ([Pins](#pins)).
- `hal/time.zig`: the offset of `hal.time` ([Time across a standby](#time-across-a-standby)). `.idle` counts it when it
  looks for the next wrap of SysTick.
- `hal/startup.zig` and `hal/clocks.zig`: the RTC's clock across a start, and `SLEEPPRM` ([Startup](#startup)).
- `examples/microchip/samd21/src/rtc_self_test.zig` checks the driver on a board ([Evidence](#evidence)).
- `examples/microchip/samd21/src/sleep_self_test.zig` checks `.idle` on a board ([Evidence](#evidence)).
- `examples/microchip/samd21/src/standby_self_test.zig` checks `.standby` on a board.
- `examples/microchip/samd21/src/standby_driver_self_test.zig` checks the drivers before, after and against a standby.

`rtc` uses `hal.reset.cause`. `power` reads one status bit of the watchdog and calls nothing of its driver
([`samd21-watchdog.md`](samd21-watchdog.md)).

The API of `power`:

```zig
pub const Mode = enum { idle, standby };
pub const Slept = struct {
    reason: enum { ready, pin, deadline, interrupt },
    /// Mode of the last WFI, null if there was none. It is what was asked of the chip; an interrupt that was
    /// already pending ends either at once.
    depth: ?Mode,
    /// Lines whose level ended the sleep, or was there when it ended.
    lines: u16,
    /// Why a requested standby was an idle. Empty otherwise.
    held_by: Holds,
};
pub fn sleep(comptime mode: Mode, until: ?time.Absolute, guard: anytype) Error!Slept;

pub const Hold = enum { usb, uart, i2c, audio_output, infrared, application };
/// One flag for each `Hold`, and three that are not held but found.
pub const Holds = packed struct(u16) {
    usb: bool, uart: bool, i2c: bool, audio_output: bool, infrared: bool, application: bool,
    /// A channel is enabled.
    dma: bool,
    /// Less than `min_standby` was left until `until`.
    too_short: bool,
    /// A write to the watchdog did not arrive in time.
    watchdog: bool,
    padding: u7 = 0,
};
pub fn hold(kind: Hold) void;
pub fn release(kind: Hold) void;
```

`guard.ready()` says whether there is work. `sleep` calls it with interrupts masked before the WFI, and with interrupts
on while it waits instead of sleeping. One call is one sleep and the caller loops: any interrupt that comes while the
CPU is stopped ends it, but not the ones that `sleep` arms for itself. A handler that runs before the CPU stops, or
between two parts of the sleep, ends the call only through the guard. In idle, the SysTick wrap ends it every 262 ms. If
several reasons apply, the first one in this order is given: `ready`, `pin`, `deadline`, `interrupt`.

`Error` is `NotForeground` (called from a handler or with interrupts masked) or `RtcNotRunning` (`rtc.init` has not
succeeded, or its clock does not answer). `.idle` without `until` needs no RTC; every other form does. With
`time_base = .none`, `sleep` is a compile error.

## Invariants

1. Work that a handler announces before the WFI is never slept over: `guard.ready` is asked with interrupts masked,
   and they stay masked until the CPU is awake again. A pending interrupt ends WFI also with `PRIMASK` set
   (DS 16.6.2.8.2; measured in both modes). An interrupt that is disabled in the NVIC does not (measured).
2. No handler runs between the wake and the correction of `hal.time`. `hal.time` never goes back.
3. **`hal.time` never runs ahead because of a sleep.** It gains the least time that can have passed, so no time-out
   and no wait ends early. It may fall behind, see [Time across a standby](#time-across-a-standby). As for the
   watchdog, this holds up to 85 °C.
4. `SCR.SLEEPDEEP` is set only from just before the WFI until just after it. A bare WFI anywhere else is Idle 0.
5. The SysTick interrupt is off, and none is pending, when the chip enters standby (ER 1.5.7).
6. `NVMCTRL.CTRLB.SLEEPPRM` is `DISABLED` from startup on, on every revision (ER 1.5.8, 1.14.2).
7. The chip enters standby only with no hold, no enabled DMA channel and no write on its way to the watchdog. Each of
   them makes the sleep shallower, never an error or an endless wait, and `held_by` names it.
8. No RTC register that needs synchronization is touched unless `STATUS.SYNCBUSY` read 0 in the same critical
   section. Otherwise the bus, and every interrupt with it, waits up to 0.24 ms (DS 19.6.8).
9. The date is believed only if the counter is shown to have run without a break since the record was written, and to
   have wrapped no more than once. In doubt it is unset, never wrong. [Record](#record) has the limits. Nothing is
   assumed about the RTC's flags and interrupt enables after a reset.
10. No oscillator is starting when the chip enters standby (DS 17.6.2, note). The port starts one only in `hal.init`,
    and the DFLL, which starts again on each wake, has run for at least one synchronization of the RTC before the next
    entry.
11. The RTC uses generator 2 as `hal.init` leaves it and configures none. The other generators belong to the image, as
    they do for the watchdog.

## Design tables

### What sleep does to the port

| Part | Idle 0 | Standby | Rule |
| --- | --- | --- | --- |
| DFLL, OSC8M, generator 0 and the others on them | run | stop: the DFLL always (DS Table 17-1), OSC8M because its `RUNSTDBY` is 0 (DS Table 17-2). The DFLL starts again on the wake with its settings (DS 17.6.7.2.3) | no register is written for sleep and no DFLL status is read, which ER 1.2.3 makes useless in USB recovery mode |
| OSCULP32K, generator 2 | run | the oscillator always runs (DS Table 17-2), and the generator while the RTC asks for it (DS 16.6.2.8.2) | `GENCTRL.RUNSTDBY` stays 0. It only concerns a clock output on a pin (DS 15.8.4); measured, the RTC wakes the chip without it |
| SysTick, `hal.time` | runs (measured) | stops | corrected from the RTC |
| `time.Timeout`, `sleep_us` | go on | an open `Timeout` sees the sleep, since `get_ticks` has the correction too | right for a deadline. A driver that cannot bear it holds |
| RTC | runs | runs | |
| Watchdog | runs | runs (DS 18.5.2; measured, with its early warning ending the standby), unless a write to it is still on its way | no standby before that write has arrived; the rest is the caller's, see [Watchdog](#watchdog) |
| USB | runs, also in bus suspend | clock stops, the bus is lost | holds |
| DMAC | runs in Idle 0 only (DS 20.6.7) | stops | an enabled channel keeps the sleep at idle. This is read from `ENABLE`, not from the driver's claims: a claimed channel is off between its transfers |
| Event system | runs | stops with generator 0. A DMA ring that was once claimed leaves `CTRL.GCLKREQ` set, which asks for the clocks of its channels all the time (DS 24.6.2.5.3), but the DFLL does not answer that in standby (DS Table 17-1) | none; the self-test covers a ring that was used |
| UART | runs | what arrives is lost | holds |
| I2C | runs | stops | holds during a transaction |
| SPI | runs | stops, settings kept | no hold: each call waits until the last bit is out. A device that the program has selected stays selected |
| ADC | runs | stops, settings kept. Its analog part is off and starts again (DS 33.6.14) | no hold: a reading ends before the call returns. The driver needs no change: measured, the first `adc.read` after a standby is at most 3 of 4096 above the following ones, and the first one after 10 ms in Idle 0 as much below. It is the average of 16 conversions that hides the first one, which alone is off by about 20 after either sleep |
| Touch | runs | its clock stops, settings kept | no hold: a measurement ends before the call returns. `init` leaves `RUNSTDBY` at 0, because nothing measures in standby. Measured, a standby begins and ends with the bit at 1 and at 0, and readings before and after agree. What the PTC draws with the bit set and no clock is not known |
| Flash | ready | low power, and the page buffer is lost (DS 22.5.1) | none: a flash call returns after its write, so the buffer is never in use |
| NeoPixels | run | stop | no hold: while a frame is sent, its DMA channel is enabled. After that the serializer has only the zeros of the reset gap left |
| Microphone | runs | stops | no hold: from `start` to `stop` its DMA ring is enabled. After a bus error the ring is off, so a standby is possible, and `read` goes on to report the error |
| Audio output | runs | the DAC output is off (DS 35.6.6), also in mid-scale between two sounds. Without a switch for the amplifier this is heard | holds |
| Infrared receiver and transmitter | run | their timers and events stop, and the synchronization bits of the transmitter's TCCs can stick (ER 1.16.7) | hold |
| EIC edges | seen | not seen: they need `GCLK_EIC`, and generator 0 stops | see [Pins](#pins) |
| GPIO, pulls | hold | hold | the caller switches off loads such as LEDs and the amplifier |
| BOD33 | works | off, unless the caller set `RUNSTDBY`, which the user row does not have (DS Table 10-7) | [`brown_out.set`](samd21.md#the-brown-out-detector) leaves the bit as it is. No driver writes flash in standby |
| TC4, TCC2, other blocks the application drives | run | stop | the application holds, or stops them |
| Voltage regulator | normal | low power. It must not be overloaded by clocks that run on (DS 16.6.2.8) | no driver sets a `RUNSTDBY` bit, so only OSCULP32K, RTC and watchdog run |
| Debugger | | with a probe attached the clocks go on (DS 16.5.7), and a halted CPU stops RTC and watchdog | sleep works and time stays right; its depth means nothing |

### Phases

| Phase | Hardware doing | Interrupts | Entered by | Left by | Owner of the transition |
| --- | --- | --- | --- | --- | --- |
| `awake` | everything | on | return of `sleep` | `sleep` | foreground |
| `arming` | as before; the watchdog or the RTC synchronizes | on | `sleep`; `deciding` or `waking`, to arm again | compare written and stamp taken; the guard or `until` in step 2 or 3; an error | foreground |
| `deciding` | as before | masked | arming done | a reason to return or to arm again, or WFI | foreground |
| `asleep` | Idle 0 or Standby | masked | WFI | any enabled interrupt, a reset | hardware |
| `waking` | as awake | masked | WFI returns | time, pins and SysTick restored: `awake`, or `arming` after an early compare | foreground |

The steps:

**Arming.**

1. Fail with `NotForeground` unless `IPSR` and `PRIMASK` are 0, and with `RtcNotRunning` if the call needs the RTC and
   it is `off`.
2. Take *left* = `until` − `hal.time`. With less than `min_idle` left, do not arm at all: ask the guard and look at
   `hal.time` in a loop with interrupts on until one of them ends it. Otherwise choose the depth: `.idle` if
   requested, if anything holds, if a DMA channel is enabled, if less than `min_standby` is left, or if step 3 has used
   up its time.
3. For a standby: if `WDT.STATUS.SYNCBUSY` is 1, wait with interrupts on until it is 0, the guard is ready, or `until`
   has passed. Then return the reason, or go back to step 2, since *left* is shorter now. All these waits of one call
   together take 10 ms at most, so handlers that feed all the time do not keep the call here. If the bit is still set then, the rest of the call sleeps in Idle 0 with `held_by.watchdog`, where the
   write can still arrive. The next call waits afresh.
4. With `until`: if handlers have run past it by now, go back to step 2. Otherwise compute the
   [end](#time-across-a-standby) from a stamp and hand it to `set_sleep_end`. For idle, only if `until` comes before the
   next SysTick wrap, which ends the sleep anyway. No end of an earlier round is left, since each round clears its own.
5. For a standby: take the [stamp](#rtc) (*C0*, *E*, *D*): an RTC count, `hal.time`, and by how much that can be after
   the synchronization of the count at most.

**Deciding**, with interrupts masked.

6. Return `ready` if `guard.ready()`, then `deadline` if `until` has passed.
7. Arm again if
   - the end of the sleep was set and is gone, since the RTC handler has seen it pass;
   - an idle has no end, and `until` now comes before the next SysTick wrap;
   - a hold came or went, or a DMA channel was enabled or finished, and step 2 would now choose another depth;
   - for a standby, the watchdog synchronizes again.
8. Switch the wake lines on.
9. For a standby: read `SysTick.CTRL`, which clears `COUNTFLAG` (ARM B3.3). Write it with `TICKINT` 0. If a SysTick
   interrupt is pending now, write it back, go through step 14, unmask, and arm again or return `pin` if a wake line had
   its flag set: the handler must count the wrap.
10. For a standby set `SLEEPDEEP`. DSB, WFI, ISB. Clear `SLEEPDEEP`.

**Waking**, still masked.

11. After a standby: write `SysTick.CTRL` with `TICKINT` 1, then read it. If `COUNTFLAG` is set and no SysTick
    interrupt is pending, a wrap fell into the time without its interrupt: count it in `epoch`. If both are set, the
    handler counts it. `CTRL` is written whole and never read in between, because each read clears the flag.
12. After a standby: take the stamp (*C1*, *X*) and correct `hal.time`.
13. Note what is pending: `interrupt` unless it is the compare alone, early for the sleep or for the
    [refresh](#record). That is, only the RTC's interrupt is pending, its only enabled flag that is set is `CMP0`,
    `armed` is the end of the sleep or `refresh`, and the alarm is later. If nothing is pending, WFI has ended for
    a reason that nobody knows, and that is an `interrupt` too.
14. Note the flags of the wake lines in `lines` and switch the lines off.
15. Clear the end of the sleep and unmask. The handlers run now, and the RTC's does a refresh that is due. Return `pin`
    if `lines` is not empty, `deadline` if `until` had passed in step 13, `interrupt` if step 13 noted it, and otherwise
    arm again. So a refresh interrupts a long standby for a moment and does not end it.

Every return clears the end of the sleep. An error in step 4 or 5 returns `RtcNotRunning` with `hal.time`, pins and
SysTick untouched. One in step 12 goes through steps 14 and 15 first, and `hal.time` has missed the sleep.

### Time across a standby

`hal.time` keeps one offset in microseconds. `get_time_since_boot` adds it, and `get_ticks` adds it times the nominal
MHz of the clock, so that `Timeout` and `sleep_us` see the same time as a deadline. Only `power` raises it, with
interrupts masked; nothing lowers it; `reset_epoch` clears it.

The correction is

- *M* = (*C1* − *C0* − 1) / *fastest*, rounded down: the least time that can lie between the two stamps, and 0 if
  that is negative;
- *S* = *X* − *E* + *D*, rounded up: what SysTick counted from the synchronization of the first count on. Step 11 keeps
  *X* − *E* from being negative. Without *D*, a first stamp whose `hal.time` came long after that, as at
  [8 MHz](#rtc), would let `hal.time` run ahead;
- the offset grows by *M* − *S* if that is positive, and stays otherwise.

Between the stamps `hal.time` then advances by *M* − *D*, or by *X* − *E* if that is more, which is what it would have
done awake. *M* is never more than the time that has passed, whatever WFI did: it may have returned at once, SysTick may
have gone on under a debugger and lost several wraps, or the chip may have slept for hours. A count is some ticks older
than the `hal.time` of its stamp ([Stamp](#rtc)). *C1* − *C0* does not have this age as long as it is the same in both
stamps. The one tick covers a difference: *M* is right while *C1* is younger than *C0* by at most one tick. A `Timeout`
counts CPU cycles against the fastest CPU clock, and the offset adds only the nominal number of cycles for each
microsecond, so it still never expires early.

*fastest* is the highest rate that the RTC's clock may have:

| | For the date | *fastest* | *slowest* |
| --- | --- | --- | --- |
| before `calibrate` | 32,768 Hz | 38,011 Hz | 25,559 Hz |
| after `calibrate` | the measured rate | measured rate × (1 + drift + 0.4 %), at most 38,011 Hz | measured rate × (1 − drift − 0.4 %), at least 25,559 Hz |

The limits are the range of OSCULP32K from −40 to 85 °C and over the supply (DS Table 37-56). The drift is the
caller's statement of how far the rate can move until the next calibration. The 0.4 % cover the error of the
[measurement](#rtc).

The price is that `hal.time` falls behind real time in standby by the ratio of *fastest* to the actual rate: 16 % at
32,768 Hz and 49 % on the slowest chip without a calibration, and up to twice the sum of drift and 0.4 % after one. It
also loses up to two ticks and *D* for each standby.

The end of a sleep, in ticks after the count of the stamp of step 4, with *left* = `until` − `hal.time`:

| Depth | End | Why |
| --- | --- | --- |
| standby | *left* × *fastest*, rounded up, plus 2 | `hal.time` has reached `until` when the compare wakes the chip, or is short of it by a part of the time that handlers took between steps 4 and 5, and by a tick if the ages of the two counts differ; `sleep` arms again then. In real time the sleep is longer by the ratio above |
| idle | *left* × *slowest*, rounded down | SysTick runs, is more accurate, and decides. The compare is never late in real time, and `sleep` arms again for the rest |

*left* counts for at most 2^38 µs here, so that the products fit into 64 bits. That is longer than a wrap of the RTC,
which ends the sleep.

In idle at most 37 % of *left* remain after the first compare: 25,559 Hz against 38,011 Hz, with a CPU clock that is
6.25 % slow. The next one has at most 37 % of that, until it is less than `min_idle`. A count is some ticks old when it
can be read, which brings each compare forward by as many. With a CPU clock that is 2.1 % fast and an RTC near its slowest
rate, `hal.time` can have passed `until` by up to 5.5 ms when the compare comes, 2.1 % of the one SysTick period that an
armed idle lasts at most.

### Ownership

| Item | Written by | Read by | Guard |
| --- | --- | --- | --- |
| `SCR`, `SysTick.CTRL` | `power`; `time.init` at startup | hardware | interrupts masked, restored before the unmask |
| `epoch` of `hal.time` | the SysTick handler; `power` in step 11 | all | masked, and never both for one wrap |
| offset of `hal.time` | `power`, only upward | all | interrupts masked; readers in the critical section of `sample` |
| hold counters | the drivers and the application, through `hold` and `release` | `power` | critical section |
| RTC `COUNT` request, `COMP0` | `rtc` in any context | hardware | invariant 8, and `turn` |
| `turn`, a counter of all that can make a read invalid | `rtc`, with each request, each write of `COMP0` and each wrap that the handler counts | the read | critical section |
| `alarm`, `sleep_end`: the two requests for the compare | `set_alarm`, `clear_alarm`, the RTC handler; `power` through `rtc` | the choice of the compare | critical section |
| `refresh`: the count at which `mark` has to move | whatever writes the record or, without a date, would | the choice of the compare, the RTC handler | critical section, together with `mark` |
| `armed`: the target that `COMP0` has now | the choice of the compare | RTC handler, `power` in step 13 | critical section |
| `high`, base, rate, *fastest*, *slowest* | `init`, `set_time`, `calibrate`; the RTC handler writes `high` | `rtc`, `power` | critical section |
| the retained record | `init`, `set_time`, `calibrate`, the RTC handler | `init` of a later start | critical section; erased before anything changes that it describes, and a checksum |
| RTC `INTFLAG`, `INTENSET`, `INTENCLR` | `rtc` | `rtc`, `power` | one bit each, not synchronized |
| `kept`: whether the RTC's channel was on at startup | `hal.init`, before interrupts are on | `rtc.init` | written once |
| EIC table entry of a wake line | `attach_wake`, `detach` | `power` through `eic` | critical section |
| `SENSE`, `WAKEUP`, `INTENSET` of a wake line; the EIC's NVIC bits | `eic`, asked by `power` | hardware | interrupts masked; back to off before the unmask |
| Watchdog | the caller | hardware | `power` reads `STATUS.SYNCBUSY` and nothing else, and never feeds |

### Holds

Each `Hold` has a counter, because the drivers are generic over their instance and two may be on at once, and because
two modules of an application may hold for their own reasons. `hold` adds one and `release` takes one off. A
`release` without a `hold` and a 256th `hold` are panics, since either would mean a lost count.

| Hold | From | To |
| --- | --- | --- |
| `usb` | `init`, before the block is attached | whatever leaves the driver off or `stopped`: `stop`, an `init` that fails, or a restart in `poll` that fails. A restart that succeeds keeps the hold |
| `uart` | `init` | `deinit` that turned it off |
| `i2c` | the start of a transaction, by `start` or by a synchronous call. A call that is refused before it has started one takes none | its end: `poll` gives the result, or `cancel`, `deinit` or an error ends it. A result that nobody has fetched keeps the hold |
| `audio_output` | the `init` that brings the DAC to mid-scale | `deinit` that leaves the driver off, also if it returns an error. `stop` keeps the hold |
| `infrared` | the `init` of the receiver or the transmitter that turns it on, one count for each | its `deinit` that turned it off |
| `application` | the application | the application |

A driver holds in the critical section, or in the foreground call, that changes its own phase, before the hardware
starts, and releases as its last step when it stops the hardware. That can be in a handler, as for a USB restart. An
`init` that fails releases again. Calls that return early in a driver, such as a second `init` or a `deinit` of a
driver that is off, change nothing here either.

The I2C driver sends its last STOP without an interrupt, and only `poll` looks at its end and at the time-out. A
program that sleeps while a transaction runs therefore may see it end only at the next SysTick wrap. The synchronous
calls do not sleep.

`dma` is not a hold: `power` reads `ENABLE` of each of the 12 channels, in a critical section because `CHID` selects
the channel. A channel that has just finished has cleared the bit and, if anybody waits for it by interrupt, has that
interrupt pending. A channel that a driver could not stop keeps its bit, and so the sleep at idle.

### Events × phases

| Event | `awake`, `arming` | `deciding` | `asleep` | `waking` | Cleared |
| --- | --- | --- | --- | --- | --- |
| Interrupt that makes work | handler runs, the guard sees it | stays pending; WFI returns at once | wakes; handler runs at the unmask | stays pending until the unmask | by its handler |
| Same, from a block without a clock in standby | handler runs | pending if raised before the clock stops; later impossible, so its driver holds | cannot occur | pending | by its handler |
| Compare, for the sleep | the handler finds the end passed and clears `sleep_end`; step 7 arms again | pending; WFI returns at once | wakes: `deadline`, or arm again if early | pending; the handler finds nothing due | `CMP0` by the handler, before it reads the count |
| Compare, for the alarm | alarm callback | pending; WFI returns at once | wakes, `interrupt`, or `deadline` if `until` has passed too | pending | same |
| Compare, for the refresh, up to three times in a wrap | the handler moves `mark` and chooses the compare again | pending; WFI returns at once | wakes; arm again, or `deadline` if `until` has passed too | pending | same |
| Compare of a target that is no longer wanted | the handler reads the count, finds nothing due and chooses the compare again | same as above | wakes, `interrupt` | pending | same |
| RTC overflow, every 31.4 to 46.7 h | handler extends the count and sets `mark` to 0 | pending | wakes, `interrupt` | pending; the stamp counts it from the flag | `OVF` by the handler |
| SysTick wrap | counted by its handler | up to step 9: pending, arm again. After: `COUNTFLAG` | idle: wakes, `interrupt`. Standby: none, or `COUNTFLAG` under a debugger | step 11, or pending | `COUNTFLAG` by the reads of steps 9 and 11, `PENDSTSET` by the handler |
| Level of a wake line appears | nothing | before step 8: found by step 8. After: flag; WFI returns at once | wakes, `pin` | before step 14: in `lines`. After: nothing | step 14 |
| Level of a wake line was there already | nothing | the switch in step 8 raises the flag (measured), so WFI returns at once with `pin` | n/a | in `lines` | step 14 |
| Edge of an attached line | callback | pending; WFI returns at once | idle: wakes, `interrupt`. Standby: not seen | pending | EIC handler |
| Watchdog early warning, if it has a callback | callback runs | pending | wakes, `interrupt` | pending | WDT handler |
| Hold or release by a handler, a DMA channel that it enables | takes effect in step 2 or 7 | cannot run | cannot run | takes effect after the unmask | |
| DMA block ends | step 2 or 7 chooses again | its interrupt, if it is on, is pending; WFI returns at once | idle: wakes if its interrupt is on. Standby: cannot occur | pending | DMAC handler |
| Feed by a handler | step 3 or 7 waits for it | cannot run | cannot run | runs after the unmask | the watchdog clears `SYNCBUSY` |
| Write to the watchdog does not arrive | idle after 10 ms, with `held_by.watchdog` | n/a: the depth is idle, and step 7 sees the bit before a standby | idle, ended as any other | n/a | |
| RTC clock does not answer | `RtcNotRunning` | n/a | only another source wakes the chip | `RtcNotRunning`, and `hal.time` misses the sleep | |
| Reset, by the watchdog or the pin | startup | startup | startup | startup | |

### Entry points × phases

`sleep` runs in the foreground only, so while it runs other calls come from handlers, in `arming`. In the masked
phases no code of the application runs but `guard.ready`, which must be short and may not call these functions.

| Call | `awake` | `arming`, from a handler | masked phases |
| --- | --- | --- | --- |
| `sleep` | runs; `NotForeground` from a handler or with interrupts masked | `NotForeground` | impossible |
| `hold`, `release` | run in any context | run | impossible |
| `rtc.get_time`, `is_set` | run in any context | run | impossible |
| `rtc.set_time`, `set_alarm`, `clear_alarm` | run in any context | run; the end of the sleep stays in the choice of the compare | impossible |
| `rtc.init`, `calibrate` | run in the foreground, otherwise `NotForeground` | `NotForeground` | impossible |
| `eic.attach_wake`, `attach`, `attach_event`, `detach` | run in any context | run; step 8 uses the table as it is then | impossible |
| `watchdog.feed` | runs in any context | runs; step 3 or 7 waits for it | impossible |
| `watchdog.start`, `stop` | run in the foreground | not allowed by that driver | impossible |

### Pins

Edge detection needs `GCLK_EIC`; a level without the filter is detected without any clock (DS 21.6.3). Measured, level
pulses of 1 µs end a standby and set their flag, and edges on generator 0 do neither.

`eic.attach_wake(comptime pin, Level) Error!void` takes a line for waking and nothing else. It is a third kind of line
beside those of [`samd21-eic.md`](samd21-eic.md):

| Phase of the line | Hardware | Entered by | Left by | Owner of the transition |
| --- | --- | --- | --- | --- |
| `wake`, chip awake | function A, sense none, interrupt and event off, flag clear | `attach_wake` | `detach` | caller |
| `wake`, during a sleep | sense is the level, `WAKEUP` and `INTENSET` on, NVIC line on | step 8 | step 14 | `power` |

| Call | `free` | `edge`, `level` | `wake` |
| --- | --- | --- | --- |
| `attach`, `attach_event` | as before | `Busy`, as before | `Busy` |
| `attach_wake` | runs | `Busy` | `Busy`, also for the same pin |
| `detach` | returns | as before | runs, if the line belongs to this pin; otherwise returns |
| `interrupt` | skips the line | as before | skips the line: its interrupt is off whenever a handler can run |

`attach_wake` sets the block up like the other two, takes no callback and does not need the EIC handler in the image.

- Step 8 writes, for each wake line, `SENSE`, then `WAKEUP` and `INTENSET`, and enables the EIC in the NVIC. It clears
  no flag after that: a flag is a level that was there, and has to end the sleep.
- Step 14 reads the flags, turns `INTENSET`, `WAKEUP` and `SENSE` off, waits the 8 cycles of `attach`, and clears the
  flags of these lines. The NVIC keeps the interrupt pending after that (measured), so step 14 clears the pending bit,
  and sets it again if any flag is left whose `INTENSET` is on: an edge of another line. Then it gives the NVIC enable
  back the value it had. An image without the handler so never enters it.
- Wake lines take part in idle too, so a pin still ends a sleep that a hold made shallower.
- A level that comes and goes while the chip is awake leaves no trace. This includes the arming inside `sleep`, up to
  1 ms and after a feed up to 10 ms more, and the last millisecond before `until`. A program that needs it uses
  `attach`, whose callback makes the guard ready. One line cannot do both at once: the program changes it with `detach`
  and `attach_wake` before a standby. If the pin already has the level then, the sleep returns at once.
- A line with an edge callback does not wake the chip from standby. If its pin has another level after the sleep than
  before, there may be a callback or not. The program reads the pin, as after `attach`.
- With a held button as the wake level each sleep returns at once. The program then waits for the release, by
  attaching the other level.

Clocking the EIC from generator 2 for good, as the Arduino library does, would make edges work in standby. It delays
each edge by up to four periods, about 0.12 ms, in active mode too, and spoils the infrared receiver.

### Startup

- Steps 3 and 10 of [`samd21.md`](samd21.md) write `NVMCTRL.CTRLB` whole, both with `SLEEPPRM` = `DISABLED` (3) on every
  revision. This covers ER 1.14.2 for A to C and is the first workaround of ER 1.5.8 for all.
  Measured, standbys with the WFI in flash and this setting alone resume right, at four alignments of the WFI. It also
  covers an image that uses WFI without this driver. What it costs in current is not measured. ER 1.14.2 names 20 µA on
  average, and only for its own revisions.
- Step 6 resets the generic clock controller and so takes the clock from a running RTC. Before the reset, startup looks
  whether the RTC's channel is on with generator 2, and that with OSCULP32K undivided. If so it connects the channel again
  right after the reset and notes that in `kept`. The counter stands still in between: measured, about 9 ticks or
  0.3 ms for each reset, by which the date falls behind.
- `CLKEN` can read 0 on a channel that is on and that nothing uses ([`samd21.md`](samd21.md)). An enabled RTC uses its clock,
  so its channel has to read as on. If it did not, the date would be unset after each reset, and never wrong.
- An RTC that startup has connected again keeps its channel in use. An image that wants the channel on another
  generator calls `clocks.disconnect(.RTC)` first.
- Startup does this in every image, so that the date survives an image that does not use the RTC. Such an image does
  not extend the count, see the limits under [Record](#record).

### RTC

Mode 0, a 32-bit counter, on generator 2 (OSCULP32K, 32.768 kHz) without prescaler: a tick is 26 to 39 µs, and the
counter wraps after 31.4 to 46.7 h. `rtc.init` does not compile unless the image installs `hal.rtc.interrupt` as
`microzig_options.interrupts.RTC`.

**Count.** 64 bits: `high`, which the overflow handler counts, and `COUNT`. In one critical section the reader takes
both and adds one to `high` if `OVF` is set and `COUNT` is below 2^31. The handler has all of the first half of a wrap,
more than 15 h, to run. `OVF` comes one tick after the wrap (DS 19.6.3.1). So a count of 0 or 1 without `OVF` can belong
to either wrap, and the read begins again. A count can also be older than the flag that is read with it (see "Age of a
count"). One from before a wrap then comes with `OVF` set. It is not below 2^31 and so stays in its own wrap.

**Read.** Critical section: if `SYNCBUSY` is 0, write `READREQ.RREQ` and note `turn`. Poll `SYNCBUSY` with interrupts
on (DS 14.3.1.5). Critical section again: if `SYNCBUSY` is 0 and `turn` is unchanged, read `COUNT`, `high` and `OVF`;
if `turn` has changed, another context has used the registers or counted a wrap, so begin again. After two such rounds
the third one stays in one critical section, which bounds the call. A fourth follows only if the third met the moment
after an overflow. A read costs one synchronization, up to 0.24 ms, and works in a handler and with interrupts masked.
Continuous reading is not used: a register write ends it and it pauses in sleep.

**Age of a count.** The data sheet does not say when the synchronizer takes the value. It is some ticks old when the
synchronization ends, measured against the flag of a match. It is never from before the request, so it is not older than
one synchronization. This has three consequences:

- A count is a value that has passed, never one to come. A count that has reached a target proves that the target has
  passed.
- A flag that is read with a count can show something that came after it. Only a read that was requested after the
  flag was seen has a count from after it.
- The difference of two counts belongs to the time between the ends of their reads, as long as the age is the same. It
  was, to within a tick, for all reads of the measurement.

**Stamp.** A read that also takes `hal.time` in its last critical section. The count is some ticks older than
`hal.time`, so a stamp does not show the count of its moment, and only differences of stamps have a meaning. For them
each count has to have the same age, so the stamp begins again if more than 20 µs lie between the last poll that found
`SYNCBUSY` set and `hal.time`. Again the third round is masked. Measured, the end of the synchronization keeps its
distance to the edge of the RTC's clock within about 1 µs; together with the 20 µs, two ages differ by less than the
tick that *M* gives away, which lasts at least 26.3 µs. At 8 MHz the limit is 160 CPU cycles, and the way through the
code takes more. The third round counts all the same, so each stamp there takes three rounds, and its count can be a
tick older. The stamp says by how much, and a [standby](#time-across-a-standby) takes that off. `calibrate` never runs at
8 MHz.

**Compare.** Its targets, in the 64-bit count, are `alarm`, `sleep_end` and `refresh`, the count at which the `mark` of the
[record](#record) has to move. `refresh` exists in every phase but `off`, and is at most half a wrap after `mark`. So
there always is a target, and the low half of the earliest one is not ambiguous. Each call that sets a target or changes
the base or the rate computes the targets anew and then chooses:

1. Wait until `SYNCBUSY` is 0. In the critical section that found it so, set `armed` to the earliest target, write
   `COMP0` with its low half and advance `turn`.
2. Read the count, which first waits for the synchronization of `COMP0`. A target that has already passed gives no match
   any more, so if it has, set the RTC interrupt pending in the NVIC. The read is requested after the value has
   arrived, so its count is from after that at any age, and shows each target that was passed before.

The `CMP0` interrupt stays on from `init` on. The old value can still match until the new one has arrived, and so can one
whose target was cleared. Both only run the handler. An outdated compare comes before every target that is still wanted,
so none is missed.

**Handler.** Clear `CMP0`. If `OVF` is set, account for the wrap. Read the count. If `refresh` is due, write the record
with the count as its `mark`; if the alarm is due, take it off and call its callback; clear a `sleep_end` that has
passed; choose the compare again unless `armed` is still the earliest target. So the alarm and the refresh get the
compare back after a sleep that something else has ended. The count decides and never the flag alone, so an outdated
match does no harm. It is requested after the match, so it has reached the target. The callback may call `set_alarm`,
`clear_alarm`, `set_time` and `get_time`.

**Date.** `get_time` and `set_time` use Unix time in milliseconds, as the RP2350's always-on timer does, and
[`DateTime`](../../drivers/src/base/DateTime.zig) turns it into a calendar date. The time is a base in milliseconds
plus the ticks since a base count, divided by the rate, which is kept in thousandths of a hertz. The 64-bit
arithmetic lasts for 15 years from the last `set_time` or `calibrate`. `set_time` moves the base and never the
counter, so a sleep under way and `hal.time` are not disturbed.

**Alarm.** One, in Unix milliseconds. It fires when the date reaches it, in the RTC handler, within one read of the
count after the match. An alarm in the past, also one that `set_time` has put there, fires at once. It does not
survive a reset, since its callback belongs to the image.

**Rate.** `calibrate(max_drift_ppm)` measures the RTC's clock against the CPU clock between two stamps one second apart,
during which it does not return. A watchdog with a shorter period has to be fed from an interrupt meanwhile. The call
starts a new base with the new rate, so the date does not jump, and computes the targets anew. The CPU clock is a
reference only while it follows the USB frames; open loop it is off by up to 6 % (DS Table 37-52). So the result is
`NoReference` unless the clock source is `.dfll48m_usb` and the frame number has advanced by the milliseconds that the
CPU clock counted, ±2, and no more than 1.5 s have passed, since the frame number wraps after 2048 frames. Without a
calibration the date is off by −4.5 to +5.5 % at 25 °C (DS Table 37-56), up to more than an hour a day.

The result can be off by 0.3 % that the comparison with the frame number lets through, by 0.05 % of the host's frames
(USB 2.0 §7.1.12) and by the two ticks of the stamps, 0.008 %. The bounds *fastest* and *slowest* allow 0.4 %.
Measured, the CPU clock is within 0.01 % of 48 MHz with frames, so the usual error is far smaller.

| Call | `off` | `unset` | `set` |
| --- | --- | --- | --- |
| meaning | since the reset, or after a failed `init` | counts, no date | counts, with a date |
| `init` | runs: to `set` with a valid record, otherwise to `unset`. `ChannelInUse`, `ChannelLocked`, `Timeout`: stays | returns, nothing changes | same |
| `is_set` | false | false | true |
| `get_time` | `NotRunning` | `NotSet` | runs |
| `set_time` | `NotRunning` | runs, to `set` | runs |
| `set_alarm` | `NotRunning` | `NotSet` | runs; replaces an earlier one |
| `clear_alarm` | returns | returns | runs: only clears the request and leaves `COMP0`, whose match then puts the earliest target in again. A callback that is already due may still come if a handler calls this from a higher priority |
| `calibrate` | `NotRunning` | runs, new rate and bounds | runs, new base too |
| `stamp`, `set_sleep_end` | `NotRunning`, which `sleep` gives as `RtcNotRunning` | run | run |
| `clear_sleep_end` | returns | runs, as `clear_alarm` does | same |
| `interrupt` | cannot run: startup and `init` keep it off in the NVIC | runs | runs |

Each call that touches a synchronized register can also give `Timeout`. It means that the RTC has lost its clock,
which nothing in this port takes away after `init`. After it, `set_time`, `set_alarm` and `calibrate` leave no alarm. The
date and the rate are as before the call, or the new ones if the clock stopped in its last part, which moves the
compare. `get_time` and `stamp` change nothing with any error, and the other calls nothing with any other error. The
errors of `init` are below.
`get_time`, `set_time` and the alarm calls run in any context, `init` and `calibrate` in the foreground.

`init`:

1. Startup has turned the RTC off in the NVIC. Open the bus gate. Check that generator 2 is OSCULP32K undivided
   (`clocks.generator_has`), which only a lock by an earlier image can prevent (`ChannelLocked`). Connect the channel.
2. Wait for `SYNCBUSY`. Clear `INTENSET` whole and `READREQ`.
3. If the [record](#record) is valid, take `high`, base, rate and bounds from it, and account for the wrap if `OVF` is
   set. The counter is not touched.
4. Otherwise erase the record first. Disable the RTC, reset it (`SWRST` needs a disabled RTC, DS 19.6.2.2), write
   mode 0 without prescaler, and enable it. The rate is the nominal one.
5. Choose the compare, turn the `CMP0` and `OVF` interrupts on, and turn the RTC on in the NVIC. Only the refresh is
   armed.

An error in any step leaves the phase at `off` and erases the record, since a clock that failed can have stood still.

Why not the calendar mode: it counts whole seconds, the block cannot be calendar and counter at once, and a divider of
2^15 cannot be adapted to a clock that is off by percents. `FREQCORR` cannot either: 127 steps of about 1 ppm, and it
needs the prescaler (DS 19.6.9.2).

### Record

The RTC keeps counting through every reset but power-on, brown-out and its own `SWRST` (DS 19.5.2, Table 16-2), and
through the UF2 bootloader. The record in RAM says what the count means. The flags of the RTC are another matter. Measured,
`COUNT`, `CTRL` and the channel's `CLKCTRL` outlive software and watchdog resets and the way through the bootloader, but an
`OVF` that was set before a software reset was 0 for the next image. Either the reset or the bootloader clears it, which is
not known, and the table of the data sheet does not say it. So the driver relies on the counter alone, and is right whether
or not `INTFLAG` and `INTENSET` outlive a reset.

| Field | |
| --- | --- |
| magic with a version, checksum over all of it | whether the record is whole |
| `high`, `mark` | the two halves of a count that has passed. The counter is not below `mark` until its next wrap |
| base in milliseconds, base count, rate, *fastest*, *slowest* | |

It exists only in the phase `set`. There is one copy. Each change is one critical section: erase the checksum, change
what the record describes, write the record, its checksum last. Each step is complete before the next one starts. A
reset within these few microseconds, which come with each wrap, refresh, `set_time` and `calibrate`, leaves no valid
record, and the date is unset.

To account for a wrap that way, the change is: clear `OVF`, add one to `high`, set `mark` to 0. No record is written while
`OVF` is set: `set_time`, `calibrate` and the refresh account for the wrap first, in the same critical section. In `unset`
there is only `high` and `OVF`.

`mark` follows the count, so that a lower count shows a wrap also without the flag. The compare moves it at one, two and
three quarters of a wrap, and the wrap itself does the rest. While the handler runs, `mark` is never more than a quarter of
a wrap behind. `init` reads `OVF` and `COUNT` in one critical section. With `OVF` set and a count that is not below `mark`,
the count can be from right before a wrap that the flag shows already, so `init` reads both once more. That count is from
after the flag. The last read decides:

| `OVF` | `COUNT` ≥ `mark` | Since the record was written | Date |
| --- | --- | --- | --- |
| 0 | yes | no wrap | kept |
| 1 | no | one wrap | kept, and the wrap is accounted for |
| 0 | no | a wrap whose flag a reset has taken, or a counter that another image has started again | unset |
| 1 | yes, also in the second read | more than a wrap, or a flag whose origin is not clear | unset |

`init` believes a whole record only if all of these hold:

| Condition | What it rules out |
| --- | --- |
| `hal.reset.cause()` is `external`, `watchdog` or `system_request` | RAM that outlived a loss of power which reset the counter |
| `kept`: the RTC's channel was on, with generator 2 as after a reset, when startup looked, and is connected again | a counter without a clock for an unknown time, and a reset value after a loss of power that a later reset hides |
| the RTC is enabled, in mode 0, with `PRESCALER` DIV1 and `MATCHCLR` 0 | a counter that another image has set up; `MATCHCLR` would clear it at each match |
| `EVCTRL`, `FREQCORR` and `DBGCTRL` are 0 | other uses of the block, and a rate that is not that of the clock |
| either `OVF` is set or `COUNT` ≥ `mark`, not both | the last two rows of the table above |

The record lies in 64 bytes directly below the 8 that belong to the bootloader, 0x20007FB8 to 0x20007FF7, on every
target of the port. The linker's RAM ends below it, so that no image of this port writes there by accident, and an
update can find it. The self-tests' crash trace moves down by as much, and with it what the SPI flash and watchdog
self-tests keep below it. The bootloader's linker script puts its data and stack at the start of RAM. Measured, this
place keeps its contents through software resets with and without the bootloader's wait, through watchdog resets awake
and in standby, and through an upload. The reset pin is not measured ([open question 1](#open-questions)).

Limits, which a user has to know:

- A wrap that comes while the driver is away, and whose flag a reset takes before `init`, loses the date, however short the
  absence is. Away means in the bootloader, in an image without the driver, or with the RTC's handler held up.
- A date can be wrong only if the driver was away for three quarters of a wrap or more, 23.5 h at the fastest rate. After
  that the counter can have wrapped and passed `mark` again, and the date is behind by whole wraps.
- An image of another origin may start the counter again and let it pass `mark`. Nothing shows that.
- An image that uses the 64 bytes for its stack destroys the record, and the date is unset.

### Watchdog

The watchdog of [`samd21-watchdog.md`](samd21-watchdog.md) runs on in standby, and `power` never feeds it.

**A write on its way.** A feed reaches the watchdog's clock domain only after some of its clocks, and standby can stop
it halfway:

| | With the watchdog at 1 kHz and its warning due 128 clocks after the feed |
| --- | --- |
| measured | With the WFI up to two clocks after the feed, standby begins at once. The warning does not come in some 300 clocks of standby. After the wake `SYNCBUSY` is still set, and the warning comes about 130 clocks after the wake. With the WFI three clocks or more after the feed, the warning comes on time, although `SYNCBUSY` is set for one or two clocks more |
| inferred | The write waits for the wake, and until then the watchdog does not count, so it would not reset a chip that fails to wake. A write of `CTRL` behaves the same, and so does each other rate |
| not measured | a reset that stays away, a write of `CTRL`, the undivided 32 kHz |

`SYNCBUSY` covers each of these writes, so steps 3 and 7 look at nothing else: the chip does not enter standby while the
bit is set. This costs up to 7.5 ms awake after a feed. The bit stays set for good only if the watchdog has no clock,
which `hal.watchdog` avoids. Then each `sleep` waits 10 ms, sleeps in Idle 0 and says so in `held_by.watchdog`. `power`
does not read `CTRL` to find out whether the watchdog is on, because that read can hold the bus while the bit is set
(DS 14.3.1.2).

A program keeps the watchdog fed in one of two ways:

- **By time.** `times(config).feed_before_us` of `hal.watchdog` counts at 38,011 Hz, on the same oscillator as the
  RTC. Read `hal.time` before a feed, and let `until` be at most that time plus 80 % of `feed_before_us`, then feed
  and sleep again. This is safe at every rate of the oscillator, although `hal.time` falls behind: in standby it
  advances by at least one second for each 38,011 ticks, less at most 2 ticks and the delay *D* of the stamp for each
  sleep; awake and in idle the CPU clock can be 6.25 % slow (DS Table 37-52). A standby with `until` is awake for five
  synchronizations of 5 ticks or more. At 48 MHz the 2 ticks and the 20 µs of *D* are less than 3 ticks together, so at
  most 12 % of that time, and with the CPU clock at most 19 %. At 8 MHz *D* is longer, but a stamp then takes three
  rounds, which keeps the chip awake for longer still. A sleep can also end late by the wake path, under 1 ms, so
  `feed_before_us` should not be below 20 ms.
- **By the warning.** With `early_warning` and its callback, the watchdog ends the sleep itself. The callback feeds or
  makes the guard ready. `has_warned` alone does not end a sleep, since only a callback turns the interrupt on.

### Timing budget

| Quantity | Value | Source | Used in |
| --- | --- | --- | --- |
| Rate of OSCULP32K | 25,559 to 38,011 Hz | DS Table 37-56, −40 to 85 °C, all supplies | *slowest*, *fastest* |
| Age of a count | some ticks, the same for all reads to within one tick | measured, see [RTC](#rtc). The data sheet does not say it | *M*, the record at `init` |
| One synchronization | 131 to 235 µs | 5 to 6 periods plus up to 3 of the bus (DS 14.3.1.8); measured 5.1 to 6.0 periods, for a read and for a compare | read, stamp, compare |
| Bound of each wait for the RTC | 10,000 register reads, over 1 ms at 48 MHz | chosen, more than four times the longest | `Timeout`, `RtcNotRunning` |
| Bound of the wait for the watchdog | 10 ms for each call of `sleep` | chosen: 6 clocks at 799 Hz, the slowest generator that `configure_generator` takes, are 7.5 ms (DS 14.3.1.8) | step 3 |
| Arming | one synchronization for a standby without `until`, four with it: up to 0.94 ms. Three for an idle that arms the compare, none for another | a stamp, a compare and its check, a stamp | `min_standby` |
| Bound within a stamp | 20 µs | chosen: with 1 µs of jitter below the shortest tick of 26.3 µs | [stamp](#rtc). A path that is longer at 8 MHz would cost three rounds for each stamp |
| Error of `calibrate` | 0.4 % | chosen, above 0.3 % + 0.05 % + 0.008 % | *fastest*, *slowest* |
| `min_standby` | 2 ms | chosen, above arming and waking together, 1.2 ms | step 2 |
| `min_idle` | 1 ms | chosen, about one arming | step 2 |
| Start of the DFLL | 9 µs at most | DS Table 37-52 | invariant 10: the stamp after the wake alone takes 131 µs |
| Wake from standby to the first instruction | 11 to 13 µs at 48 MHz | measured; DS Table 37-11 has 19.6 µs typical for OSC8M | latency |
| CPU clock right after a standby, open loop | within 0.4 % of its value before | measured, without USB frames. Standby needs USB off, so this is the only case | `hal.time` after the wake |
| Interrupts masked by a standby | the wake and one synchronization, about 0.25 ms | the stamp of step 12 | latency of the interrupt that woke the chip |
| Same in idle | the wake and some registers | no stamp | |
| RTC handler | one read of the count, 0.24 ms, and two more synchronizations if it chooses a compare: up to 0.71 ms | [RTC](#rtc) | latency of the other handlers, once for each alarm, sleep end, refresh and wrap. It works at any priority. A UART at 115,200 baud has room for two bytes, 0.17 ms, so its handler needs a higher one |
| `set_time`, `set_alarm` | three synchronizations and two: up to 0.71 and 0.47 ms | a read, a compare and its check; no read for the alarm | |
| Time between two refreshes | 7.8 to 11.7 h, and twice that with the wrap between them | a quarter of a wrap | a standby is awake for one handler and one arming each time |
| `hal.time` for each standby | behind by up to 2 ticks, by the 20 µs of a stamp or what its third round takes, and by the ratio of the rates. Never ahead | [above](#time-across-a-standby) | tested |
| Longest `sleep` in standby without `until` | one wrap, 46.7 h or less | overflow interrupt, which ends it | the count stays unambiguous |
| RAM for all images | 64 bytes | [Record](#record) | |

### Spec rules

The host tests run `power_steps`, `rtc` and the EIC's state machine against models, as the other drivers of the port do.
Each row names the file in `hal/` that has its tests.

| Rule | Source | Test |
| --- | --- | --- |
| A pending interrupt ends WFI with `PRIMASK` set | DS 16.6.2.8.2 for Standby, measured in both modes | `power_tests.zig`: an interrupt raised at every access is never slept over |
| `TICKINT` off and nothing pending at standby | ER 1.5.7 | `power_tests.zig`: wrap at every step: the model rejects a standby with either, and `hal.time` counts each wrap once |
| `SLEEPPRM` 3 | ER 1.5.8, 1.14.2 | `tests.zig`: startup writes 3 both times, after a reset and after another image. `power_tests.zig`: the model rejects a standby with another value |
| No access while `SYNCBUSY` | DS 19.6.8 | `rtc_tests.zig`: the model fails on any; also with a handler that reads or sets the alarm between any two accesses |
| A match sets its flag one tick later, and only if the count reaches the value after the write | DS 19.6.3.1 | `rtc_tests.zig`: target at, before and after the count and across a wrap; match and handler between any two steps |
| A count is up to one synchronization old, a flag is not | derived and measured, see [RTC](#rtc) | `rtc_tests.zig`: counts of several ages, from none to a whole synchronization: a reset at each quarter of a tick around a wrap keeps the right date unless the flag is gone; counts across a wrap, stamps and alarms are right |
| `MODE`, `PRESCALER`, `MATCHCLR`, `EVCTRL` need a disabled RTC | DS 19.6.2.1 | `rtc_tests.zig`: order of the writes in `init`; none when it keeps the counter |
| `WAKEUP` needs `INTENSET` | DS 21.6.8 | `eic_tests.zig`: for each wake line; both off while awake |
| A level flag returns while the level lasts | DS 21.6.3 | `eic_tests.zig`: step 14 turns the sense off before it clears the flag; an edge of another line at every access of steps 8 and 14 still gives its callback |
| Time across a sleep never early | | `power_steps.zig`: the bound of the correction. `power_tests.zig`: a `Timeout` and a deadline against real time with the RTC at both ends of its range and the CPU clock at both of its own; stamps of a slow CPU; many immediate returns; early wakes; a wrap at every step; clocks that go on under a debugger |
| `until` in idle | | `power_tests.zig`: never early, and late by no more than [above](#time-across-a-standby), at both ends of the range; no compare if a SysTick wrap comes first, also if it comes in `arming` |
| `until` in standby | | `power_tests.zig`: reached on `hal.time` at both ends of the range, with and without a calibration, and with a hold and a DMA channel that come and go in `arming` |
| No standby with a write to the watchdog on its way | measured, see [Watchdog](#watchdog) | `power_tests.zig`: the model rejects it, with a feed by a handler at every step. With `until` and the guard changing during the wait, and with a bit that never clears: idle, `held_by.watchdog`, and every call returns |
| A hold or a DMA channel keeps a standby at idle | | `power_tests.zig`: each one alone, and one that comes, goes or changes at every access: the depth fits what holds at the WFI, and `held_by` names it |
| A level of a wake line | DS 21.6.3 | `power_tests.zig`: there before the call, and one that comes and goes at each moment around the entry and the wake: `pin` with its line, or no trace |
| Holds count | | `power_holds.zig`: each kind has its own count, down to 0 and up to its limit. `usb_tests.zig`, `uart_tests.zig`, `i2c_tests.zig`, `dac_audio_tests.zig` and `infrared_tests.zig`: each hold is there before the hardware starts and gone after the driver stops, also after an `init` or a USB restart that fails, a second `init` or `deinit`, an I2C call that is refused, and an audio `deinit` with an error |
| Counter kept or not | DS Table 16-2 | `rtc_tests.zig`: a valid record with each condition of the table broken in turn gives `unset` and an erased record; so does the next start |
| Count across resets, whether or not they take `INTFLAG` and `INTENSET` | measured, see [Record](#record) | `rtc_tests.zig`, with a model that drops them at a reset and one that keeps them: a reset at every access of every call and of the handler, with a wrap or a refresh at every point: the date is right or unset. The time away from 0 to 2 wraps against each phase of `mark`, with and without another reset in between: right or unset below three quarters of a wrap |
| `mark` follows the count | | `rtc_tests.zig`: after every call, with another one from a handler between any two accesses, and after an alarm that was cleared, the compare still moves `mark` in each quarter |
| A refresh does not end a sleep | | `power_tests.zig`: an idle goes on after it, and a standby through three of them until the overflow; an alarm, a pin and `until` around the same moment still end it |
| The synchronization bits of a TCC stick after a standby | ER 1.16.7 | `infrared_tests.zig`: the reset at the start of `init` succeeds on a model with these bits set |
| Alarm | | `rtc_tests.zig`: `calibrate` to a faster and a slower rate, and `set_time` to both sides of it, move the compare |
| A sleep leaves the alarm | | `power_tests.zig`: one that ends early leaves it armed or arms it at the old end |

### Errata

| Item | Revisions | Handling |
| --- | --- | --- |
| 1.5.7 lockup if the SysTick interrupt meets the entry into standby | all | step 9 |
| 1.5.8 first instruction after a standby with `PRIMASK` 1 may be corrupted | all | `SLEEPPRM` 3, the first of two independent workarounds. The other is a function in RAM |
| 1.14.2 no wake from standby, Idle 1, Idle 2 | A to C | `SLEEPPRM` 3; Idle 1 and 2 not used |
| 1.19.1 low-power regulator fails above 85 °C | A to D | `VREG.RUNSTDBY` stays 0. A product above 85 °C on these revisions must set it |
| 1.5.3 outputs of TC, AC, GCLK and SERCOM frozen in standby | A, B | no such output runs in standby |
| 1.5.1 read of a synchronized register with the APB clock off freezes the chip | all | `rtc` opens its bus clock first and never closes it |
| 1.16.7 TCC synchronization bits stick after standby | A to D | infrared holds. Its `init` waits, before it resets a TCC, only for `SYNCBUSY.SWRST` and `ENABLE`, which the item does not name, since a standby before it can have left the others set. An application that uses TCC2 resets it after a standby |
| 1.16.9 TCC bus stall by a late `RUNSTDBY` | A to D | the bit is not used |
| 1.16.2 some TCC interrupts do not wake | A | not a wake source |
| 1.20.1 XOSC blocks standby | E to J | the port does not start it |
| 1.20.2 BOD33 interrupt fires once | C to J | not used |
| 1.21.1 no BOD33 hysteresis after an external or a watchdog reset | all | [harmless](samd21.md#the-brown-out-detector) |
| 1.2.3 DFLL status wrong in USB recovery mode | all | not read |
| 1.6.1 DAC empty flag set after standby | all | audio output holds |
| 1.9.1 spurious EIC flag with the filter | A to F | no filter |
| 1.8.1, 1.14.1 debugger and resets | A to D | no test claims depth with a probe attached |

ER 1.14.2 and DS 22.5.1 do not fit together: the data sheet says that flash enters low power in standby whatever
`SLEEPPRM` says. The driver follows the errata.

## Prior art

- [EFR32MG24 low power](efr32mg24-low-power.md): the call, the guard asked with interrupts masked, holds that make a
  sleep shallower, the steps over a hardware model. Different here: the correction comes from two stamps and a bound,
  since the sleep clock needs a slow synchronization and there is no crystal; pins must change from edge to level.
- RP2xxx (`hal/low_power*.zig`, `always_on_timer.zig`): time in Unix milliseconds. Its `wall_clock.zig` only guards the
  owner of a block.
- CH32V RTC ([`ch32v-peripherals.md`](ch32v-peripherals.md)): a counter with an alarm, and an `init` that keeps a
  running one.
- nRF5x (`hal/power.zig`): WFI inside a critical section.
- ESP32-H2 ([`esp32h2-sleep.md`](esp32h2-sleep.md)): time carried across sleep by a slow clock that was measured.
- `crash_report.zig` of the self-tests: retained RAM that counts only together with the cause of the reset.
- External, read for behavior only: Arduino's SAMD core, ArduinoLowPower and RTCZero (`SLEEPPRM` 3, SysTick interrupt
  off, EIC on the 32 kHz generator, alarms by the second, `millis` stands still, no guard); CircuitPython (mode 0 on
  OSCULP32K, extension by software, warns that a compare write can block interrupts for 0.18 ms); Zephyr's RTC timer
  (request and poll); atsamd-hal (polls before each access without a bound). CircuitPython and Zephyr reset the
  counter at startup and so lose the time.

## Shared patterns

- [Interrupts](interrupts.md)
- [SAMD21 startup, clocks and time base](samd21.md)
- [SAMD21 external interrupts](samd21-eic.md)
- [SAMD21 DMA controller](samd21-dmac.md)
- [SAMD21 watchdog and reset cause](samd21-watchdog.md)
- [SAMD21 USB device](samd21-usb.md): self-test console

## Evidence

The hardware properties that are marked as measured above have been measured one by one with register code. The three
self-tests of the sleep pass on a Circuit Playground Express.

**RTC on the host.** The model of the RTC in `hal/rtc_tests.zig` fails a test at each access that would hold the bus or
that the hardware would discard. It raises the RTC's interrupt, other callers and resets at every access. A reset takes
`INTFLAG` and `INTENSET`, or keeps them. A count is four ticks old, and in the tests around a wrap, an alarm and a stamp
also of other ages up to a whole synchronization. The tests cover the count across wraps, how `mark` follows it, the
alarm around its moment, the calibration at both ends of the oscillator's range, each condition of a valid record, and a
clock that stops. `hal/tests.zig` covers the RTC's clock in startup.

**Sleep on the host.** `hal/power_tests.zig` runs the steps with the RTC driver on the same model, to which it adds
SysTick, the watchdog's synchronization, a pin, and a WFI that ends as the data sheet says and stops SysTick in a standby.
At every access an interrupt comes, or the RTC loses its clock. The guard is asked in each phase, the masks are as before
after every call, and `until` is tried against several rates of the RTC, next to the wrap of SysTick, together with the
alarm, a refresh and an overflow, in the past and far beyond the counter, and with an offset of `hal.time`. After every call
of any test `hal.time` is not ahead of the model's time, and the wraps of SysTick are counted once.

**RTC on a board.** `rtc_self_test` needs a Circuit Playground Express and no hand; the
[README](../../examples/microchip/samd21/README.md#rtc-self-test) has its checks and its record. All checks have passed on
that board, also run after run, where the test finds the date that the run before has left.

- It compares times of the RTC and of the CPU clock only while USB is off, since the frames of a host move the
  rate of the CPU clock. After that the frames are the reference, for `calibrate`.
- It moves the count to just before an overflow, so that nobody waits for one.
- It goes through a software and a watchdog reset with the date set and an overflow counted since. The count is an eighth
  of its range past the overflow, so that hours are missing if it starts again at the reset. Before the third reset comes
  an overflow that no handler has counted. Then it damages the record, starts the count again, and takes the clock away,
  each before a reset of its own.
- It resets the chip many times shortly before an overflow with the date set, so that the driver starts at each of the
  16 ticks before the overflow. In some of these starts the count of `init` is from before the overflow and its flag is
  there. The date has to be right after each start. After the reset the test reads the count itself and waits for the
  position before it calls `init`, which cannot tell this from a longer bootloader. So the check depends neither on the time
  of the bootloader nor on the age of a count.
- It keeps what startup found of the RTC and its channel after each reset, flags and enables too. If the date is lost,
  that says why.
- It does not press the reset pin or cut the power. Both need a hand ([open questions](#open-questions)).

**An emulator run** of `rtc_self_test`, by hand, on a model of the RTC from the data sheet: the synchronization, the
accesses that it stalls or discards, the read request, the compare, the overflow, and what each reset leaves. The test
passes at both ends of the oscillator's range, with a CPU clock that changes its rate when the frames of a host arrive,
with all three clocks of the self-tests, with counts of no age and of four and five ticks, and whether a reset takes
`INTFLAG` and `INTENSET` or keeps them. No access stalls or is discarded. With counts of four ticks, a driver whose
`init` reads the count only once fails at the starts around an overflow. Then the model does one thing wrong at a time,
and the run fails there: the rate, a lost match, a late match, a lost overflow, a count that starts again on a reset, a
record that a reset damages, and a clock that a reset takes away. After a hang or a panic in any step the image returns
to the bootloader. This proves the test and the logic of the driver, not the chip.

**Sleep on a board.** `sleep_self_test` needs a Circuit Playground Express and no hand; the
[README](../../examples/microchip/samd21/README.md#sleep-self-test) has its checks and its record.

- USB is off until the last check, since the frames of a host move the rate of the CPU clock and their interrupts end
  sleeps. SysTick stays on and ends every idle after 262 ms, so a lost wake shows as a late one.
- The proof of an idle is one sleep from one wrap of SysTick to the next, through which SysTick, the RTC and TC4 on
  generator 0 count the same time.
- Each source ends one sleep alone: an alarm, `until`, the accelerometer through the EIC, the early warning of the
  watchdog, and TC4.
- A match of TC4 comes at each CPU cycle around the entry, and its handler makes the guard ready. A second match, or
  `until`, ends a sleep that has missed the first. The compare of the RTC is moved over the entry by an alarm, since one
  for `until` is never set that late. A count is some ticks old when it can be read, so the compare comes before the
  moment that a stamp and the rate give for it. The test first measures by how much. A sweep with no event on one side of
  the entry fails.
- `until` has many lengths, up to several periods of SysTick, and is compared with `hal.time` and the RTC. It falls on
  both sides of an alarm that shares the compare, and it is kept across the refresh and the overflow, which the test
  brings about by moving the count.
- Two controls have to fail: a WFI with interrupts on, for which the test asks too early, loses a match, and a sleep
  that an alarm ends is found to be earlier than its `until`.
- The masks and the end of the sleep in the RTC driver are looked at after each call.

**An emulator run** of `sleep_self_test`, by hand, with a WFI and the timers as the data sheet has them. The test passes
at both ends of the oscillator's range, with counts of no age and of four and five ticks, and with all three clocks of
the self-tests, also when the frames of a host change the rate of the CPU clock. It fails if the model of the chip does one thing wrong: a WFI that is not ended by an
interrupt that was pending before it, a source that does not end it, a counter that stands still in the sleep, a lost or
late compare, or a lost overflow. It also fails with a driver that lets interrupts in between the guard and the WFI,
that reports an early compare as the deadline, that ends the sleep with a refresh, or that leaves the end of the sleep
behind. After a hang or a panic in any step the image returns to the bootloader. This proves the test and the logic of
the driver, not the chip.

**Standby on a board.** `standby_self_test` needs a Circuit Playground Express that lies still and untouched, and no hand;
the [README](../../examples/microchip/samd21/README.md#standby-self-test) has its checks and its record.

`standby_driver_self_test` checks the drivers on the same terms
([README](../../examples/microchip/samd21/README.md#standby-driver-self-test)).

**Proof of a standby.** Around one sleep `standby_self_test` reads three counters: the RTC, SysTick, and TC4 on
generator 0 without `RUNSTDBY`.

| What happened, for a sleep of 1 s | RTC | SysTick | TC4 |
| --- | --- | --- | --- |
| WFI returned at once | about 0 | about 0 | about 0 |
| Idle 0 | 1 s | 1 s | 1 s |
| Standby | 1 s | a few ms, for the way in and out | the same |

The same with `.idle` is the control, which must not pass for a standby. This proves that the main clocks stood still. It
does not prove the low-power states of regulator and flash. `Slept` makes no such claim: `depth` is the mode that was
asked for.

**A clock that is not the chip's.** The accelerometer has its own oscillator. At a low data rate its interrupt pin wakes
the chip, and the RTC time between wakes must match the time measured awake. The record also says how long the test ran
after its console went off, which the host can compare with the gap between the loss of USB and the new enumeration. This
catches an RTC that stopped along with everything else.

**Always back to the bootloader.** The image writes each step to the retained trace of the self-tests before it takes
it. The watchdog runs throughout on the locked generator of the self-tests with the longest period, and its early warning
ends a sleep whose own end never comes. If nothing ends it, the reset by the watchdog enters the bootloader through the
trace. The generator needs no `RUNSTDBY`, which the lock would not let the image set anyway. The first standby arms three
sources: RTC, accelerometer, and the early warning, in this order in time.

**Races at the entry.** TC4 stops with the clocks. So a match that is late stays away until the standby is over, and a lost
one shows only if its handler has run and the sleep went on. The compare of the RTC and the pin of the accelerometer do not
stop. Each of them comes at one moment after another around the WFI, and one that is slept over shows as a late return.
For the compare the test first measures how long before its prediction by a stamp it comes, as `sleep_self_test` does.

| Test | In | Shows |
| --- | --- | --- |
| each source alone: alarm, `until`, accelerometer, early warning | `standby_self_test` | wake sources |
| rounds and length of the stamps right after a standby | `standby_self_test` | whether the 20 µs are enough for one round |
| TC4 match moved over the entry by single cycles, and at random moments of the call; its handler makes the guard ready | `standby_self_test` | no work of a handler is slept over |
| the same with the compare of an alarm, and with the level of a sample | `standby_self_test` | same for compare and pin |
| `until` next to an alarm that shares the compare | `standby_self_test` | neither is lost |
| SysTick wrap moved over the WFI by single cycles | `standby_self_test` | steps 9 and 11 |
| many standbys of random length, with the rate by the CPU clock, and by the frames of the host after `calibrate` | `standby_self_test` | `hal.time` never ahead, and behind by no more than the budget |
| a wake line with its pin at either level, also next to an edge line | `standby_self_test` | `lines`, and no lost callback |
| `sleep` from right after a feed until the feed has arrived | `standby_self_test` | the early warning comes on time after the feed, in the standby |
| the refresh and the overflow in a standby | `standby_self_test` | one goes on, the other ends the call |
| a software reset, and a watchdog reset out of a standby, with an overflow since the clock was set | `standby_self_test` | count and date continue |
| USB on, and off again | `standby_self_test` | `held_by.usb`, then a standby |
| I2C, SPI, DMA, ADC, touch, EIC edge, UART, audio and infrared before and after | `standby_driver_self_test` | nothing that was on needs a new setup |
| a standby after a DMA ring was used and stopped | `standby_driver_self_test` | `GCLKREQ` keeps no clock on |
| each driver at work, then `.standby` | `standby_driver_self_test` | `held_by`, idle depth, the transfer is whole |
| an overflow that the driver has not seen, `calibrate` without frames, a run after another one or after an upload | `rtc_self_test` | the date is right or unset; `NoReference`; the date continues |

**An emulator run** of both, by hand, on a model of a standby from the data sheet: which clocks stop, how the EIC detects a
level without one, and that a write to the watchdog does not arrive. The tests pass at both ends of the oscillator's
range, with each clock that they can be built for, and with a CPU clock that is a few percent fast or slow.
`standby_self_test` also passes with counts of no age and of four and five ticks. Both tests fail if the model does one
thing wrong at a time: a wake that is lost, late or missing for one of the sources, a sleep that is
an idle, an idle that stops the clocks, a level that is ignored or mistaken, an RTC, a watchdog or a SysTick that does not
keep its count, and a block that is off after the standby. They also fail with a driver without one of its holds, without
the check of the caller, that ends the sleep with a refresh, or that leaves the end of the sleep behind. After a hang or a
panic in any step, and if nothing ends a sleep, the image returns to the bootloader. This proves the tests and the logic
of the drivers, not the chip.

**Needs a hand.** A short loss of USB power with the clock set, after which `is_set` has to be false, and the reset pin
([open questions](#open-questions)).

Not provable here: any current, regulator and flash states, revisions other than that of the board, temperature and
supply, brown-out in standby. Rare lockups (ER 1.5.7, 1.5.8, 1.14.2) are handled by the vendor's workaround; runs
without one are no proof. On this board the loads outside the chip decide what a battery sees.

## Open questions

| # | Question | Test | Until then |
| --- | --- | --- | --- |
| 1 | Do the RTC's clock channel and the record outlive the reset pin? DS Tables 15-4 and 16-2 say so for the channel and the RTC | set the clock, press reset, read the date | if either is lost, the date is unset |
| 2 | Can a short loss of power leave a valid record? | the test above, with interruptions from milliseconds to seconds | the cause, `kept` and the enabled RTC each rule it out |

## Order of the work

It needs `hal.watchdog` and `hal.reset`. Each step is one pull request and updates the documents with it.

1. Built: RTC driver, its channel in startup, the reserved RAM, `rtc_self_test`. Useful alone. [`samd21.md`](samd21.md):
   startup step 6, the owners of generator 2, the memory layout with the last 8 bytes of RAM.
2. Built: `.idle` with guard and `until`; `SLEEPPRM` in startup. [`samd21.md`](samd21.md): steps 3 and 10, the owner of
   `CTRLB`, the row for ER 1.14.2.
   `sleep_self_test` checks the sleep on a board.
3. Built: `.standby`: offset in `hal.time`, holds in the drivers, the look at the DMA channels, the wait before the reset
   of a TCC, touch without `RUNSTDBY`, wake lines in `eic`, `standby_self_test` and `standby_driver_self_test`. The touch
   self-test runs before and after its change. [`samd21.md`](samd21.md): "Timestamps use the nominal rate", which gets the
   exception of a standby; "The sum never runs ahead of real time", which stays true and now covers the offset; the
   owners of `epoch`; the alternative of the RTC as a time base; the rows for ER 1.5.7 and 1.5.8.
   [`samd21-eic.md`](samd21-eic.md): purpose, phases and entry points. [`samd21-touch.md`](samd21-touch.md): the
   sequence of `init`. [`samd21-watchdog.md`](samd21-watchdog.md): what it says about standby, in its purpose and its
   spec rules. [USB](samd21-usb.md), [SERCOM](samd21-sercom.md), [audio](samd21-audio.md) and
   [infrared](samd21-infrared.md): their holds and what they say about standby. [DMAC](samd21-dmac.md): the new entry
   point.

## Decisions

| Question | Decision | Consequence | Rejected alternative |
| --- | --- | --- | --- |
| How long a standby with `until` lasts without a calibration | the guaranteed time | never early, but at the nominal rate of the oscillator a sleep of 10 minutes takes 11.6, and at its slowest 14.9. A user who minds calibrates once over USB | the nominal rate: −14 to +28 % over the range of the oscillator, and every time-out that is open across a standby can end up to 14 % early |
| Where the record lies | 64 bytes reserved in every image of the port | 0.2 % of the RAM, also for images without the RTC. The date survives such images and updates | a section that only images with the RTC have: no cost for the others, but any of them destroys the date, and its place moves with the image |
| `SLEEPPRM` 3 on revisions that ER 1.14.2 does not name | yes, one setting for all | it covers both errata and needs no code in RAM, but can cost up to about 20 of 24 µA in standby, a large part of what a small battery gives. That is from the errata and the data sheet; no current has been measured | from revision D on, the function in RAM of ER 1.5.8 and the sleeping flash. Only a current measurement can show the gain |
