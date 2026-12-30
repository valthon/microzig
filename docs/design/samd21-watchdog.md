# SAMD21 watchdog and reset cause

Covers: port/microchip/samd21/src/hal/watchdog.zig, port/microchip/samd21/src/hal/reset.zig, examples/microchip/samd21/src/watchdog_self_test.zig

Citations are those of [`samd21.md`](samd21.md): "DS" is the data sheet DS40001882L, "ER" the silicon
errata DS80000760M, both for device variant A.

## Purpose

`hal.watchdog` starts the WDT with a time-out, optionally with a closed window, an early warning and the always-on
mode, whatever an earlier image, a bootloader or the NVM user row left running. `hal.reset` says why the chip last
reset and requests a reset. The cause covers every kind of reset, so it is not part of the watchdog.

Nothing here feeds the watchdog on its own, measures the rate of its clock, or manages it in standby, where it goes
on. [Low power](samd21-low-power.md#watchdog) says how to keep it fed there.

## Code map

In `port/microchip/samd21/src/hal/watchdog.zig`:

- `Period`: the twelve lengths that the block offers, 8 to 16384 cycles of its clock. `Period.at_least(us, clock)`
  is the shortest one that does not end before `us` at up to 85 °C; a time that none can promise does not compile.
- `Clock`: generator, divider and lock. The default is generator 2, 32 kHz, for time-outs up to 0.4 s. A generator
  with the divider 32 gives 1 kHz and up to 13.7 s.
- `Config`: clock, period, closed window, early warning, always-on mode. A config that the block cannot run does
  not compile.
- `times(config)`: what the config promises in microseconds over the range of the oscillator up to 85 °C.
- `start(config)`, `stop()`, `feed()`, `has_warned()`, `is_running()`, `reset()`.
- `interrupt`: the WDT handler. A config with a callback does not compile unless the image installs it.
- `enable_line`: `hal.init` calls it at its end, for a callback that was set before. It is empty in an image that
  does not install the handler.
- `State(Io)`: the state machine, over one method for each register access, so that host tests run it.

In `port/microchip/samd21/src/hal/reset.zig`: `cause()`, and `request()`, which `reset_to_bootloader` of the board
uses too.

In `port/microchip/samd21/src/hal/clocks.zig`: `lock`, and the check in `configure_generator` that a generator has
taken its settings.

## Invariants

- **A time in microseconds is a promise at the worst clock.** OSCULP32K runs at 25.6 to 38.0 kHz from −40 to
  85 °C and over the supply (DS Table 37-56), so the same setting lasts up to half as long again on one part as on
  another. A guaranteed time counts at the fastest rate, a latest time at the slowest. Nothing is rounded to a
  shorter time. Above 85 °C nothing is promised: the grades for 105 and 125 °C reach 40.3 kHz (DS Tables 38-28 and
  39-43).
- **No access holds the bus.** An access that the data sheet says stalls while `SYNCBUSY` is set (DS 18.6.5,
  14.3.1.2, 14.3.1.6) comes after a read of `SYNCBUSY`. That is each write of `CTRL`, `CONFIG` and `CLEAR`, and a
  read of a register that is on its way. While the watchdog is on, a write is in one critical section with that
  read, because a feed can come in between. Otherwise a stall lasts for six periods of the watchdog's clock, 7.5 ms
  at 799 Hz, with every interrupt pending, and for good without a clock.
- **Every wait is bounded by a count of register reads**, so `start`, `stop` and `reset` work before `hal.init`,
  with interrupts masked, and in a panic handler, where no time base runs.
- **`hal.init` undoes nothing of a `start` with a locked clock.** It disables all lines of the NVIC, so it enables the
  one of the watchdog again if there is a callback.
- **The configuration is written only while the watchdog is off.** The block discards other writes silently (DS
  18.6.2.1).
- **A successful `start` means the requested settings and the requested rate.** An always-on watchdog, a locked
  channel or a locked generator with other settings is an error, never a different time-out.
- **`feed` belongs to any context** but NMI and HardFault: foreground, callbacks, handlers, critical sections.
  `start` and `stop` have one caller at a time, in the foreground.
- **The generator is the caller's.** The driver configures it, as the touch driver does, but which one, and whether
  it is locked, is the image's decision.

## Hardware behavior

| Mode | Counting starts | Early warning | Reset |
| --- | --- | --- | --- |
| normal | at the feed | `EWOFFSET` clocks later; never if that is not before the end of the period (DS 18.6.4) | `PER` clocks after the feed |
| window | at the feed, with the closed window | when the window opens, `WINDOW` clocks later. `EWOFFSET` is not used (DS 18.6.2.5) | a feed in the closed window, or `WINDOW` + `PER` clocks after the feed |

A feed is the key 0xA5 in `CLEAR`. Any other value resets at once (DS 18.6.2.4). `CTRL` and `CLEAR` cross into the
watchdog's clock domain. `SYNCBUSY` stays set for five to six of its periods (DS 14.3.1.8), and the write acts at some
point within them. The data sheet does not say when. Until then the watchdog goes on as before, so a warning can
still come after a feed or while it is turned off.

The data sheet disagrees with itself on `CONFIG`: its register page has it synchronize too (DS 18.8.2), but the list
of such registers has only the other two (DS 18.6.5). The driver waits after that write all the same, which is right
either way.

On the board that runs the [self-test](#evidence), a write acts after two to three periods. A write of `CONFIG` with
the watchdog off does not set `SYNCBUSY` there, so that wait costs one read.

The watchdog stands while a debugger holds the CPU (DS 18.5.7). ER 1.5.4 changes the closed window that the user
row presets on some revisions; the driver writes its own.

## Design tables

### Phases

| Phase | `ENABLE` | `ALWAYSON` | Entered by | Left by |
| --- | --- | --- | --- | --- |
| `off` | 0 | 0 | reset, `stop` | `start` |
| `running` | 1 | 0 | `start`; the user row at power-up; an image or a bootloader before a jump without a reset | `stop`, `start`, a reset |
| `always_on` | any | 1 | `start` with `always_on`; the user row | power-up only (DS 18.6.3.1) |

The phase is read from the hardware each time and never kept in RAM, because a reset clears one and may keep the
other. Beside it `SYNCBUSY` says whether a write is on its way.

### Ownership

| State | Written by | Read by | Guard |
| --- | --- | --- | --- |
| `CTRL` | `start`, `stop` | all, after a read of `SYNCBUSY` | one caller at a time; critical section against `feed`, which writes only while the watchdog is on |
| `CONFIG`, `EWCTRL` | `start`, while off | hardware, `start` | as above |
| `CLEAR` | `feed`, `reset` | hardware | critical section with the read of `SYNCBUSY` |
| `INTFLAG.EW` | hardware sets it; `start`, `stop`, `feed` and the handler clear it | the handler, `has_warned` | one bit, cleared by a one |
| `INTENSET`, `INTENCLR` | `start`, `stop` | the handler | written while the watchdog is off, or before the write that turns it off |
| NVIC line of the WDT | `start`, if there is a callback; `hal.init` disables it and enables it again | hardware | `hal.init` runs once, with interrupts masked |
| `callback` | `start` | the handler, `hal.init` | written while the interrupt is off |
| clock channel and generator | `start`, through `clocks` | hardware | the caller owns the generator; locked ones belong to nobody until power-up |
| `PM.RCAUSE` | hardware at each reset | `hal.reset.cause` | read only |

### Events × phases

| Event | `off` | `running`, `always_on` |
| --- | --- | --- |
| Early warning | cannot happen. One that came while the watchdog turned off has set the flag, and `stop` or `start` cleared it after that | the handler clears the flag and calls the callback once in each period |
| Warning in the clocks after a feed | n/a | the feed has not arrived yet. The callback comes although the program has just fed. Feeding again does no harm in the normal mode, and cannot happen in the window mode, where a feed follows the warning |
| Warning cleared by a feed before the handler ran | n/a | the handler finds no flag and returns |
| Feed while an earlier write synchronizes | n/a | dropped: the earlier feed or start restarts the period, at most seven clocks before the dropped one would have |
| Feed in the closed window | n/a | reset. The driver does not stop it, because this is what the mode is for |
| Feed while off | nothing. A write to `CLEAR` without a clock would keep `SYNCBUSY` set | n/a |
| Time-out | cannot happen | reset with the cause `watchdog` |
| Another reset | off | `running` ends. An always-on watchdog goes on (DS Table 16-2) |
| `hal.init` disables the NVIC lines | none | without a callback, none. With one, a warning stays pending in `INTFLAG` until the end of `hal.init` enables the line again, and calls back then |
| Reset of GCLK, in `hal.init` | none | with a locked clock, none. An unlocked channel and its generator are back at their reset settings, so the watchdog stands, or counts at 32 kHz. The data sheet disagrees with itself on that channel (DS 8.3.1 and 14.8, but Tables 15-3 and 15-4) |
| Clock channel locked by an earlier image | `start` with the same settings succeeds, with others `ChannelLocked` | same |

### Entry points × phases

| Call | `off` | `running` | `always_on` |
| --- | --- | --- | --- |
| `start` | runs | turns it off first, then runs | succeeds if window, period, warning and clock are those of the config, otherwise `AlwaysOn` or a clock error. A reserved length of the user row is never that of a config. It then turns the warning on, and in the normal mode feeds |
| `stop` | returns | runs | `AlwaysOn`; the warning stays |
| `feed` | returns | runs | runs |
| `has_warned` | false, unless an earlier image has left the flag and nothing has started the watchdog since | the flag | the flag |
| `is_running` | false; true in a handler while `start` or `stop` waits, and after a `Timeout` | true | true |
| `reset` | a system reset request | by the watchdog | by the watchdog |
| `interrupt` | returns | runs | runs |

An error of `start` leaves the watchdog off, unless it is always on, or was on and does not take writes
(`Timeout`).

### Sequences

`start`:

1. Open the APB gate and remove an inherited write protection.
2. Settle: wait until `SYNCBUSY` is clear. A write waits for good if the watchdog has no clock, as after a GCLK
   reset, so if the bound expires connect the clock and wait once more.
3. If it is always on, compare and return, as above.
4. If it is on, turn the interrupt off, clear the flag, write `CTRL` = 0, settle, and clear the flag again.
5. Connect the clock. `ChannelInUse` means another generator: disconnect and connect again. This is safe only
   because the watchdog is off now, since `disconnect` gives the channel the CPU clock for a moment. Lock both if
   the config says so.
6. Bring `WEN` to its value with a write of its own, since writes together with `ENABLE` are discarded or not
   depending on how DS 18.6.2.1 is read. Settle.
7. Write `EWCTRL` and `CONFIG`, wait until `SYNCBUSY` is clear, clear the flag, set the callback and `INTENSET`.
8. Write `ENABLE`, or for the always-on mode `ALWAYSON` alone, and settle. Until the write has arrived, `feed`
   would be dropped.

**The lock.** Without it, call `start` after `hal.init`, because of the GCLK reset there. With it, `start` can come
first, and the watchdog also covers `hal.init`. The callback stays, but cannot run while `hal.init` does. In the
window mode it still feeds in time if `hal.init` is shorter than the open part of the window. Before `hal.init`, the
callback needs the vector table of the image, which the UF2 bootloader has set and a debugger has not ([startup step
2](samd21.md#startup-sequence)). An interrupt priority that was set before is 0 after it, as for each line. No later
image can take a locked clock (DS 15.6.3.4). The price is that channel and generator keep their settings until the
next power-up, in every image that is loaded meanwhile.

`always_on` does not compile without the lock. The bit must never be set while the clock can stop (DS 18.6.3.1),
and the GCLK reset of a later image can stop an unlocked one. The UF2 bootloader turns the watchdog off when it
stays, cannot do that with an always-on one, and does not feed it. So its drive disappears after each time-out
until the board has lost power.

**Generator read-back.** Writes to a locked generator are ignored without a trace, so `configure_generator` reads
source, enable and divider back and returns `ChannelLocked` if they are not the requested ones. This holds for each
of its users.

`reset`: with interrupts masked and memory writes complete, if the watchdog runs and settles, write 0 to `CLEAR`
and wait for the whole bound, because the reset can come later than the end of the synchronization. If the chip is
still there, or the watchdog did not run, request a system reset. The cause tells which.

### Timing budget

| Quantity | Value | Source | Used in |
| --- | --- | --- | --- |
| Rate of OSCULP32K | 25,559 to 38,011 Hz | DS Table 37-56, −40 to 85 °C, all supplies | `Period.at_least`, `times` |
| `SYNCBUSY` after a write | 5 to 6 watchdog clocks and up to 3 bus clocks | DS 14.3.1.8 | the write acts within them |
| Margin at each promise | 8 watchdog clocks: 6 + 1 + 1 | below | `Period.at_least`, `times` |
| Two feeds that must not reset | `PER` − 8 clocks at the fastest rate. In the window mode `WINDOW` + `PER` − 8 | above | `feed_before_us` |
| Latest reset without a feed | `PER` + 8 clocks at the slowest rate, or `WINDOW` + `PER` + 8 | above | `resets_by_us` |
| Earliest safe feed in the window mode | `WINDOW` + 8 clocks at the slowest rate | above | `feed_after_us` |
| Longest wait for `SYNCBUSY` | 6 clocks at 799 Hz: 7.5 ms | slowest generator that `configure_generator` takes | the bound of 200,000 reads is over 20 ms at 48 MHz |
| `feed` | some register accesses, no wait | | any context |

**The margin.** A feed is dropped while an earlier write is busy, so up to 6 clocks after that write. The period then
runs from the moment at which the earlier write acts. How long a write takes to act does not count, because it moves
the start of the period and the next feed alike. That holds if two writes take equally long but for one clock, which is
the second part. It is an assumption: the data sheet gives only the 6 clocks as the limit for each. The last clock is
the phase of the counter against the program.

A window whose open part can end at the fastest rate before the closed part has ended at the slowest cannot be
served by time alone. `times` shows it as `feed_before_us` below `feed_after_us`. Such a program feeds by the
warning or `has_warned`, which run on the watchdog's own clock.

### Spec rules

| Rule | Source | Where it is met |
| --- | --- | --- |
| Configure while disabled | DS 18.6.2.1 | step 4 before 6 and 7 |
| Do not write a core register while `SYNCBUSY` is set | DS 18.6.5, 18.8.1, 18.8.2, 18.8.8 | every write of `CTRL`, `CONFIG` and `CLEAR` follows a read of it, in one critical section while the watchdog is on |
| Do not write `EWCTRL`, `INTENCLR`, `INTENSET` and `INTFLAG` while `ENABLE` synchronizes | DS 14.3.1.6 | they are written before a write of `CTRL`, or after the wait for it |
| Do not read a register while it synchronizes | DS 14.3.1.2 | `CTRL` and `CONFIG` are read after a read of `SYNCBUSY` |
| Never set `ALWAYSON` without a running clock | DS 18.6.3.1 | step 5 before 8, and the lock |
| Change a channel's generator only while its users are off | DS 15.6.3.3 | step 4 before 5 |
| Standby: a watchdog whose source runs goes on | DS 18.5.2 | none here. `power.sleep` does not enter standby while a write is on its way, since the watchdog would not count until the wake ([low power](samd21-low-power.md#watchdog)) |

## Prior art

- `port/raspberrypi/rp2xxx/src/hal/watchdog.zig` and `port/nordic/nrf5x/src/hal/wdt.zig`: period, feed and reset
  cause. Both chips have no window, no warning before the reset that may end in a feed, and no synchronized
  registers.
- `port/silabs/efr32`: keeps the reset cause out of the watchdog driver, as here.
- `atsamd-rs` `peripherals/watchdog.rs`: feeds with a bare write, which stalls the bus if the last one still
  synchronizes, and waits without a bound.
- CircuitPython `common-hal/watchdog` for the SAM D: rounds a time-out up to the next period at the nominal rate.
  On a fast oscillator this is still shorter than asked.
- The self-tests' own watchdog code, which this driver replaces: the locked generator, the bounded waits and the
  reset through `CLEAR` come from there.

## Shared patterns

- [Interrupt handling](interrupts.md): the image installs `hal.watchdog.interrupt` as
  `microzig_options.interrupts.WDT`.
- [SAMD21 external interrupts](samd21-eic.md): the state machine over `Io`, and the compile-time check for the
  handler.
- [Clock channels](samd21.md#clock-channels): `connect`, `disconnect`, `lock`.

## Evidence

Host tests (`hal/watchdog_tests.zig`) run the state machine on a register model that fails at each access that
would stall the bus or that the block would discard. They cover each row of the tables above, with a feed from an
interrupt between any two accesses of `feed`, `start` and `stop`. `start` is tested with a `CONFIG` that
synchronizes and with one that does not, and the margin with writes that act early and late in the time that `SYNCBUSY`
is set. The tests of the startup sequence (`hal/tests.zig`) run a watchdog on the same model through `hal.init`, with
its clock locked and not, and with a warning after each step.

`watchdog_self_test` checks the driver on a Circuit Playground Express without wiring; the
[README](../../examples/microchip/samd21/README.md#watchdog-self-test) has its checks and its record.

- **It measures without resets first.** The early warning shows the period of the counter against the CPU clock.
  The difference of two warnings is free of the time that a start takes, and gives the rate for the times in this
  part. USB is off, because the frames of a host would change the rate of the CPU clock between two measurements. The
  console runs only after that, in the checks that compare no time.
- **Then it lets the chip reset**, one step for each kind. Before each, it puts its record and the step in RAM
  below the crash trace, with a checksum. The next start judges the cause and goes on with the next step. While a
  step waits, it keeps writing the time to that RAM, so the last value is the time of the reset. The time between the
  warning and the reset is free of what the start takes, and gives the rate for this step.
- **Then it starts before `hal.init`.** In the last of these runs, the watchdog starts with a callback between the crash
  trace and `hal.init`. The callback has to come once, and as long after `hal.init` as the warning takes.
- **A hang is still a hang.** The crash trace ends only when the watchdog runs with the settings of the step, and
  every wait for a reset is bounded. A step that does not end is stored by the next start, as in every self-test,
  and a reset that does not come fails its check. A panic and an abort by the host mark the trace themselves, so
  they count at any time, also while the watchdog is off.
- **It asks the chip which answer on `CONFIG` is right**, and the chip says the list. With the watchdog off, it writes
  `CONFIG`, `EWCTRL` and `CTRL`, and stores when `SYNCBUSY` is set. That is a measurement and no check. The write of
  `CTRL` is the control: it turns the watchdog on, with the longest period. Every write changes its register, because
  one that changes nothing need not synchronize.
- **An emulator run**, by hand, on a model of the WDT from the data sheet: the clock domain and its delay, the
  discarded writes, the stalls, the closed window, and the settings that the user row can load. The test passes at
  both ends of the oscillator's range, and with a watchdog that the user row has started, with and without a
  window, with either answer on `CONFIG`, and with a CPU clock that changes its rate when the frames of a host
  arrive. Then the model does one thing wrong at a time, and the run fails there: the period, the rate, a late warning,
  a late reset, no reset, a window that does not reset or has another length, a feed without effect, and a wrong reset
  cause. With the call to `enable_line` taken out of `hal.init`, only the check of the start before it fails. After a
  hang or a panic in a step, the record names the step. In each case the image returns to the bootloader. This proves
  the test, not the chip.

No self-test covers the always-on mode, which only a loss of power would end, a watchdog that the user row has
started, or the 32 kHz clock of generator 2: the self-tests lock the watchdog's clock to another generator.
