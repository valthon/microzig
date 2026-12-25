# EFR32MG24 low power

Covers: port/silabs/efr32/src/hal/power.zig, port/silabs/efr32/src/hal/clocks.zig, port/silabs/efr32/src/hal/time.zig, port/silabs/efr32/src/hal/ownership.zig, port/silabs/efr32/src/boards/seeed_xiao_mg24.zig

Status: implemented, except [deep sleep with the radio](#deep-sleep-with-the-radio). Every number is cited, chosen,
derived, measured on a board or marked as to be measured.

Sources: "DS" is the EFR32MG24 data sheet Rev 1.2, "RM" the EFR32xG24 reference manual Rev 1.1, "ER" the EFR32MG24
errata Rev 0.9, "SCH" Seeed's XIAO MG24 schematic v1.1, "SDK" Silicon Labs' Simplicity SDK 2026.12.0 with paths
relative to `platform_core/platform/`, and "RAIL" its public header `sl_rail.h`, cited by symbol.

## Purpose

An application calls one function to sleep in EM1 or EM2 until a time, a pin or an interrupt, and goes on where it
stopped, with `hal.time` continuous. Another call enters EM4, from which the chip wakes through a reset with a few
words kept. An image that sleeps can always be reflashed.

Deep sleep, which is EM2 and EM4 here, needs the 32.768 kHz crystal: without `.lfxo` an image has EM1 only. While the
radio library is initialized the chip stays in EM1 too. [Deep sleep with the radio](#deep-sleep-with-the-radio) is a
second step.

| Mode | Runs | Stands still | Current at 3.0 V, 25 °C, typical (DS Table 4.7) |
| --- | --- | --- | --- |
| EM1 | all clocks, peripherals, DMA, radio | the CPU, its cycle counter | 32.2 µA/MHz, so 2.5 mA at 78 MHz. EM0 takes 46 to 70 µA/MHz at that clock |
| EM2 | LFXO, ULFRCO; SYSRTC, BURTC, watchdog, pin wake | HFXO, DPLL, FSRCO, TIMER1, radio | 4.2 µA with 256 kB and radio RAM kept |
| EM4 | BURTC with LFXO, EM4 wake pins | everything else, RAM lost | 0.64 µA with BURTC, 0.26 µA without |

An enabled peripheral keeps its power domain on in EM2 (RM §12.3.4). The domain of the watchdog, EUSART0 and I2C0
costs 1.6 µA, that of the IADC 1.4 µA (DS Table 4.7).

Not covered: sleep inside `time.sleep_us` or an idle hook, reception in EM2 by EUSART0 or I2C0, LETIMER, PCNT and
analog wake sources, RAM bank power-down, and the DC-DC converter, whose inductor pin the board leaves open (SCH
sheet 5).

### Later

| Left out | Reason |
| --- | --- |
| EM3 | saves about 0.3 µA against EM2 (DS Table 4.7) and loses the crystal's time |
| LFRCO as the sleep clock | the board has the crystal; the RC is off by up to 3 %, or 500 ppm in its precision mode (DS Table 4.29) |
| choosing the deep mode at run time | there is only one that keeps RAM |
| time spent in EM4 | BURTC starts before the entry and `hal.time` after the boot, so the interval needs its own definition |
| a reset in place of EM4 under a debugger | `enter_em4` returns an error instead |
| pads held past the wake from EM4 (`SWUNLATCH`) | no consumer |
| waking on a pin that another driver owns, such as a UART's RX | a claim does not say how its owner set up the pad, and the wake logic needs an input with glitch filter (RM §24.3.8) |
| VSCALE1 in EM0 in an image that sleeps deep | the clock restore would need its own voltage steps |

## Code map

- `port/silabs/efr32/src/hal/power.zig`: `sleep`, `max_overrun_us`, `enter_em4`, `em4_wake`, `Retained`,
  `set_voltage`.
- `hal/power_rules.zig`: the pure part: the end of a sleep, depth, wake tick, elapsed time, sleep rules.
- `hal/power_sequence.zig`: the order of the steps, over a hardware type, so that it runs on the host against a
  model.
- `hal/clocks.zig`: `suspend_high_frequency`, `resume_high_frequency`, `low_frequency_ready`.
- `hal/time.zig`: `stop`, `restore` and the EM1 alarm on TIMER1 channel 1.
- `hal/ownership.zig`: `Peripheral` gains `SYSRTC0`, `BURTC` and `BURAM`, `Resource` gains `exti_line`.
- `boards/seeed_xiao_mg24.zig`: `quiet_pins`.
- `examples/silabs/efr32/src/sleep_selftest.zig`.

## Use

```zig
pub const microzig_options: microzig.Options = .{ .hal = .{
    .low_power = .{ .wake_pins = &.{.{ .pin = xiao.pins[0], .level = .low, .pull = .up }} },
} };

const slept = try hal.power.sleep(.em2, next_sample_us, &guard);
```

| Call | Result |
| --- | --- |
| `sleep(comptime mode, until: ?u64, guard)` | `error{NotForeground}!Slept`. `mode` is `.em1` or `.em2`, the deepest allowed. `until` is an absolute `hal.time` in µs. `guard.ready() bool` is asked with interrupts masked; true means that there is work |
| `enter_em4(.{ .after_us })` | an [error](#em4) with the chip awake, or no return |
| `em4_wake()` | null, or what ended EM4: the time, a set of pins, or neither if no flag tells |
| `Retained(T, version)` | `save`, `load() ?T`, `clear` for one value of up to 120 bytes in BURAM |

`Slept` is `{ reason, depth, held_by }`:

- `reason`: `ready` (the guard said so), `deadline`, `pin`, `interrupt` (an enabled interrupt was pending) or `limit`
  (the longest single sleep). A wake pin comes first: if it was reached beside another reason, the result is `pin`,
  because only the result tells of it. An interrupt still runs its handler. One that is handled between two parts of a
  call ends it only through the guard, so a caller that waits for an interrupt lets its handler set what the guard asks.
- `depth`: the deepest mode this call entered, or `awake`. It is `em1` too if an interrupt that was already pending
  ended the wait at once.
- `held_by`: what kept it from EM2: `none`, `debug_window`, `low_frequency_clock`, `too_short`, `radio`, or a
  peripheral.

One call is one sleep. The caller loops, as with WFI. A driver that is busy is no error: the call then sleeps in EM1
and says so, and `held_by` shows a developer why the current is high.

`HAL_Options.low_power` is null by default. Then only `sleep(.em1, ...)` compiles, and it needs the TIMER1 time base.
`low_power` needs `low_frequency = .lfxo`, the board's default; anything else is a compile error that names the
option. Its fields are `wake_pins`, `debug_window_ms` (8000 by default) and `allow_unreachable`.

### With a watchdog

The watchdog runs on in EM1 and EM2, as `hal/watchdog.zig` configures it. `sleep` neither feeds it nor ends for it, so
the caller passes an `until` before its next feed:

```zig
const reserve_us = hal.power.max_overrun_us + hal.watchdog.sync_margin_us + own_work_us;
if (period.min_us <= reserve_us) return error.WatchdogTooShort; // Once, after the start.

const fed_at = hal.time.get_time_since_boot(); // Read before the feed.
try hal.watchdog.feed(limit);
const feed_by = fed_at + (period.min_us - reserve_us);
const slept = try hal.power.sleep(.em2, @min(next_sample_us, feed_by), &guard);
```

`period` is what `watchdog.start` returned. `sleep` returns at most `max_overrun_us` (150 ms) after `until`; the
interrupt handlers that run before it returns come on top. That bound holds for the slowest restore that does not
panic. A normal one fits into the lead, and `sleep` returns a few µs after `until`. If the time base runs from FSRCO,
the caller also allows for [that clock's tolerance](efr32mg24.md#time-base). A period that does not cover the reserve
leaves no time to sleep, so the check comes before the subtraction. A `feed_by` that has already passed is safe: `sleep`
returns `deadline` without sleeping.

The watchdog does not run in EM4 (RM §26.3.3), and the wake is a reset, after which the application starts it again.
Before that, `enter_em4` can [wait](#em4) in EM1, where it does run: until `hal.time` is past the debug window, or past
the startup limit of LFXO if that has not started.

## Invariants

- **One end for the call.** `end` is the earlier of `until` and the longest sleep, computed once when the call starts.
  It bounds EM1, the debug window and the wait for LFXO as it bounds EM2. A driver that has to act by itself at a time
  does so from its own interrupt, which works in EM1; none of those allowed in EM2 has such a time.
- **`hal.time` never goes back. Interrupts stay masked from the guard to the end of the restore.** No handler sees a
  stopped `hal.time`, FSRCO or a half-restored clock. WFI still ends on an enabled pending interrupt with PRIMASK set.
- **No lost wake-up.** Whatever sets the guard's condition does so in an interrupt. One that comes after the guard was
  asked ends WFI, and between two parts of a call the guard is asked again.
- **A flag is cleared before the state behind it is read, never after.** An alarm is compared with its live counter,
  the level of a wake pin and the status of LFXO are read, each after its flag was cleared and enabled.
- **Nothing that needs a high-frequency clock is under way** when it stops. [One rule per peripheral](#sleep-rules),
  checked at comptime for completeness.
- **All RAM is kept in EM2.** The driver never writes the retention controls (RM §6.6.1), because static data and the
  stack can be in any bank.
- **Every wait is bounded.** On wake a clock that does not start panics, as in [startup](efr32mg24.md#invariants). EM0
  on FSRCO is reachable by the debugger.
- **A debugger gets in.** After a power-on, pin or software reset, no image goes deep during the
  [window](#debugging-and-recovery).
- **EMU registers are unlocked first and written as a whole**, by the [rule of the
  port](efr32mg24.md#what-a-reset-leaves-alone).

## The sleep sequence

### Entry

| # | Step | Why |
| --- | --- | --- |
| 1 | Return `NotForeground` unless IPSR, PRIMASK, FAULTMASK and BASEPRI are all zero. Compute `end` | a handler cannot wait for others; BASEPRI also masks WFI's wake-up |
| 2 | With `.em2`, in an image that claims the Secure Engine, look at it: `se.settle_until` with a deadline that has passed. True means quiet; a timeout or false means busy | it does not wait, and answers only with interrupts enabled. No command can start after it, because only the foreground sends one |
| 3 | Mask interrupts. Ask the guard. Return if it is ready, an enabled interrupt is pending, or `hal.time` has reached `end` | the order closes the race with handlers |
| 4 | Arm the wake pins. The first time in a call, with edge detection off: route and polarity, turn detection on, then clear the flags. Every time: enable their interrupts, then read flags and levels. Disarm and return if one is set or reached | setting `EM4WUEN` latches the flag of a quiet pin, so the clear comes after it. No flag is cleared after that, so a pulse that ends before the read counts. The detection stays on past the last read of the flags, so a pulse between two parts counts too |
| 5 | Choose the [depth](#depth). If EM1: [one part in EM1](#em1), then back to 2 or return | — |
| 6 | [Arm SYSRTC](#sysrtc). If the target is too near by the live counter: EM1 | everything before this took time |
| 7 | Wait for a tick of SYSRTC, stop TIMER1, read both counters; `time.running` = false | the tick makes the pair exact to the time of one poll |
| 8 | SYSCLK, EM01GRPA and EM01GRPC to FSRCO. Disable the DPLL, wait for `DISABLING` to clear, disconnect its reference | the reference may otherwise go on running in EM2 (RM §9.4.3.1); its mux is locked while the DPLL is enabled (RM §8.3.8) |
| 9 | Compare the target with the live counter again. If it is too near or behind, skip step 10 | the exit then restores everything, and EM1 covers the rest |
| 10 | Clear `EMU_IF.EM23WAKEUP`. Set SLEEPDEEP, DSB, WFI, ISB, clear SLEEPDEEP | SLEEPDEEP selects EM2 (RM §12.3.2.2) |

HFXO needs no step: startup leaves it on demand, no clock asks for it after step 8, and hardware stops it on entry (RM
§9.2.3.5). `HFXO_CTRL.EM23ONDEMAND` and `KEEPWARM` stay zero.

**Voltage.** Startup sets `EMU_CTRL.EM23VSCALE` to VSCALE0 if the image has `low_power`. Hardware then lowers the
voltage in EM2 and returns to the EM0 level on exit by itself (RM §12.3.5.2). It costs 37 µs more on wake than no
scaling (DS Table 4.12: 50.7 against 13.7 µs). `set_voltage(.low)` panics in an image with `low_power`, so the EM0
level is always VSCALE2 there. It also panics in an image with a radio, until a test shows that RAIL works at VSCALE1.

### Exit

The CPU runs steps 1 and 2 from FSRCO with interrupts masked, so no handler runs at the wrong clock.

| # | Step |
| --- | --- |
| 1 | `clocks.resume_high_frequency`, which is steps 6 to 9 of [startup](efr32mg24.md#startup-sequence) with the crystal's trim and core bias kept: force HFXO on, wait for `RDY`, wait states and dividers, DPLL, EM01 groups, SYSCLK, release `FORCEEN` |
| 2 | Compute the time for the next SYSRTC tick, write TIMER1's counter and `half_periods`, clear both flags, start TIMER1 at that tick. `time.running` = true |
| 3 | Disarm SYSRTC. Read the flags of the wake pins, then disable their interrupts. Restore these lines in the NVIC. Look for a pending enabled interrupt |
| 4 | Unmask. Return if step 3 found one of these or `end` is reached, with `pin` before any other reason; otherwise go back to step 2 of the entry |

The core bias search is skipped because HFXO sets `SKIPCOREBIASOPT` after the first one and reuses the stored value
(RM §9.2.5.3). Registers of EM1 peripherals are kept in EM2 (RM §12.3.6). `clocks.Deadline` counts CPU cycles, which
stop in every sleep, EM1 included. No bounded wait is open across a sleep, since each belongs to a synchronous call;
crypto jobs measure on `hal.time`.

### Depth

In this order, the first that applies decides. All of them end at `end` or earlier:

| Condition | Depth | Ends earlier at |
| --- | --- | --- |
| `mode` is `.em1` | EM1 | — |
| the radio library is initialized | EM1, `radio` | — |
| inside the debug window | EM1, `debug_window` | the end of the window |
| LFXO is not ready | EM1, `low_frequency_clock` | its ready interrupt |
| the Secure Engine was busy in step 2, `radioaes.quiet()` is false now, or another [rule](#sleep-rules) says busy | EM1, the peripheral | after `busy_recheck_us` |
| less than `min_deep_us` to `end` | EM1, `too_short` | — |
| otherwise | EM2 | `restore_lead_us` before `end` |

A busy driver may finish without an interrupt, as a Secure Engine command or a polled UART does. So the chip
looks again after `busy_recheck_us`, and goes to EM2 once the driver is quiet.

The radio rule asks `sl_rail_is_initialized`, and only in an image with `HAL_Options.radio`. RAIL has no call that
undoes its start. Code that starts it waits for its completion before it calls `sleep`.

### EM1

TIMER1 channel 1 gets the low 32 bits of the part's end, then its flag is cleared and its interrupt enabled. If the
part waits for LFXO, `LFXO_IF.RDY` is cleared and enabled too. After that `hal.time` and `LFXO_STATUS.RDY` are read
again. With less than `min_light_us` left, or with LFXO ready by now, there is no WFI. An `end` more than 2^32 µs ahead
only gives an early look. After WFI the driver looks for a wake pin's flag and for a pending enabled interrupt other
than its own, disarms, and unmasks. For TIMER1 it reads the flags, because a half period and channel 1 share a line. If
it found one, or `end` is reached, the call ends. Otherwise the entry goes on at step 2.

### SYSRTC

The first use opens the gate, configures SYSRTC, sets `EN`, sends `START`, and waits for `STATUS.RUNNING`. Then it
sets `GRP0_CTRL.CMP0EN` and waits for `GRP0_SYNCBUSY.CTRL`. The counter then runs until the next reset, because
disabling it clears the count (RM §15.3.5). For each sleep:

1. Wait until `GRP0_SYNCBUSY.CMP0VALUE` is clear. A write while one is pending is a bus fault (RM §4.2.4.4.4).
2. Write the target less one to `GRP0_CMP0VALUE`: the flag follows the match by one tick (RM §15.3.3).
3. Wait until `CMP0VALUE` is clear in `GRP0_SYNCBUSY`. Until then the old value can still match.
4. Clear `GRP0_IF.CMP0`, set `GRP0_IEN.CMP0`, clear and enable the SYSRTC_APP line in the NVIC.
5. Read `CNT`. With wrapping 32-bit arithmetic `target − CNT` has to be at least `sysrtc_margin` and below 2^31.
   Otherwise the target is too near or has passed: disarm and use EM1.

Step 5 comes after the write has arrived, so a match cannot fall between the two. Without it, a missed match would
come a whole turn of the counter later. The synchronization bits of the compare are in `GRP0_SYNCBUSY` (RM §15.5.16);
`SYSRTC_SYNCBUSY` has only those of the counter (RM §15.5.8). One limit, `sysrtc_limit_us`, covers all of this, the
first use included. If it passes, LFXO has stopped: the chip stays in EM1 until `end`, with `low_frequency_clock` and
without the alarm for LFXO. The next sleep goes on where this one stopped, and writes no register whose busy bit is
still set.

### Time

The time asleep is the difference of two counts:

    asleep_us = ticks × 1 000 000 / 32 768          (64-bit, rounded to nearest)
    hal.time  = time at step 7 + asleep_us

TIMER1 does not start again on the compare value of its half period, because that start raises the compare flag and the
handler would count the half twice. Such a restore goes on 1 µs later.

Both ends are aligned to a tick, so the error of a sleep is a few µs, whatever its length, plus the crystal's 20 ppm
(SCH sheet 5, X1) and its load and temperature error.

The wake tick is rounded down, so the chip is up before `end` and waits for the rest in EM1. `Slept.reason` is
`deadline` only once `hal.time` has reached `until`. A restore longer than the lead makes the return late, never
early. SysTick is not corrected.

## Sleep rules

`power_rules.zig` has one `switch` over `ownership.Peripheral` without an `else`. A new driver adds its peripheral
there already, to be claimable, and the build then fails until the switch says what it does in deep sleep. The power
driver walks the image's claims and the console's at comptime. There is no registration at run time and no cost for a
driver that is not in the image.

| Rule | Peripherals | Before EM2 | Around it |
| --- | --- | --- | --- |
| `synchronous` | I2C0, I2C1, IADC0, MSC | nothing: no call is open, and LDMA is part of the calls | registers kept; the next call works without a new open. An open IADC or I2C0 costs its power domain |
| `engine` | SEMAILBOX, RADIOAES | EM1 unless the look at the Secure Engine before the mask and `radioaes.quiet` under it both say quiet | a finished job is collected as usual |
| `transmits` | USART0, EUSART0, EUSART1 | EM1 while a byte is in the ring, FIFO or shifter | **Bytes that arrive in EM2 are lost.** An image that has to receive sleeps with `.em1` |
| `runs` | TIMER0, TIMER2, TIMER3, TIMER4 | EM1 while `STATUS.RUNNING` is set | a PWM image that should go deep stops the output first; pads keep their level (RM §24.3.6) |
| `continues` | WDOG0 | nothing | runs from ULFRCO through EM1 and EM2 (RM §26.3.3); [the caller](#with-a-watchdog) ends the sleep in time |
| `power` | TIMER1 as the time base, SYSRTC0, BURTC, BURAM | owned by the driver itself | — |

A rule looks at hardware or calls the driver's own function. It never waits with interrupts masked.

The engines are strict because both read and write RAM as bus managers, from clocks that the entry changes. EM2 asks
for finished DMA (RM §12.3.2.2), and no source says that a command survives. A late command only costs EM1 until its
answer arrives; the next look finds the engine quiet.

## Wake sources

| Source | EM1 | EM2 | EM4 |
| --- | --- | --- | --- |
| time | TIMER1 channel 1 | SYSRTC group 0, compare 0 | BURTC compare |
| wake pin on port A or B | external interrupt line | external interrupt line (RM §24.3.10.1) | only the EM4WU pins |
| wake pin on port C or D | the same as in EM2 | only the EM4WU pins, through their own flag (RM §24.3.10.2) | the same |
| any other enabled interrupt | yes | those of RM Table 12.3 whose block runs | no |
| reset pin, power-on, watchdog reset | reset | reset | reset, but [not by the watchdog](#with-a-watchdog) |

Pins of the XIAO's header:

| Wakes from | Pins |
| --- | --- |
| EM2 and EM4 (DS Table 6.5) | D0 PC0 (EM4WU6); D5 PC5 (EM4WU7), the board's I²C clock; D7 PC7 (EM4WU8), the header's RX; D10 PA5 (EM4WU0); D14 PB3 (EM4WU4); D16 PB1 (EM4WU3), also the on-board flash's data output; D18 PD2 (EM4WU9) |
| EM2 only | D8 PA3; D9 PA4; D11 PA9 and D12 PA8, wired to the USB serial chip; D13 PB2; D15 PB0 and D17 PA0, also the on-board flash's data and clock |
| neither | D1 to D4 and D6: PC1 to PC4 and PC6 |

A wake pin has a pin, a `level`, a `pull` (`.up`, `.down` or `.none`) and `em4`, false by default. The list is
comptime, and each pin is claimed for the power driver, so no other driver can own it. A pin that cannot wake the
wanted mode does not compile. Pins on ports A and B get a line from their group of four (RM §24.3.10.1); a fifth pin in
a group does not compile. Startup sets each pad to an input with its pull and with the glitch filter that RM §24.3.8 and
§24.3.10.1 ask for, and nothing changes it afterwards.

An EM4WU pin on port C or D needs both `GPIO_IEN.EM4WUIEN` and `EM4WUEN` to wake from EM1 or EM2; with `EM4WUEN` alone
it wakes only from EM4 (RM Table 24.2). So `EM4WUEN` is what the entry calls edge detection there. The level means
"awake as long as it lasts": a pin that is already there ends the call at once. A pulse that comes and goes is caught
by the edge flag from the moment step 4 has cleared the flags until the call reads the flags for the last time. One
that is over before that moment, or starts after that read, is not; a level that lasts counts at the next call.

The power driver needs no vector: it enables its lines in the NVIC only while interrupts are masked. SYSRTC_APP and LFXO
belong to it, and TIMER1 with all its channels to `hal.time`, so an image with `low_power` that installs a handler of
its own there does not compile. GPIO_ODD and GPIO_EVEN are shared with the application. Before the unmask the driver
disables and clears its own pins' flags, then clears the line's pending bit if no other enabled flag is set on it, and
puts the line's enable back. So a wake by the driver's own pin never runs a handler of the application, and an event of
the application is never lost. TIMER1's handler counts only its own two flags, so a pending bit left by channel 1 does
nothing.

## EM4

EM4 keeps BURAM, pad states and BURTC. The wake is a reset, `main` starts again, and `hal.time` starts at zero.

| # | `enter_em4` | Error, chip awake |
| --- | --- | --- |
| 1 | Check the context, the radio, the wake sources and the range of `after_us` | `NotForeground`; `RadioOn` while the radio library is initialized; `NoWakeSource` without `after_us` and without an EM4 pin; `TooShort`, `TooLong` |
| 2 | Wait in [EM1](#em1) for the end of the debug window. Open BURTC's gate, and wait for LFXO too, with `after_us` or if `BURTC_EN` shows BURTC on. LFXO's startup limit counts from the reset, or from an error that asked for LFXO again | `ClockStopped` |
| 3 | Look at the Secure Engine as `sleep` does. Mask. Ask all [sleep rules](#sleep-rules). Look for a debugger: `C_DEBUGEN` in the core's DHCSR, as the SDK does (SDK `emlib/inc/em_dbg.h:DBG_Connected`). Read the levels of the EM4 pins | `Busy`: a driver is under way, and EM4 loses its RAM; `DebuggerAttached`; `WakeActive` if a pin is at its level |
| 4 | [Reset BURTC](#burtc). With `after_us`, start it | `ClockStopped` |
| 5 | With `EM4WUEN` off, set the polarity of the EM4 pins. Set `EM4WUEN`, then clear their flags in `GPIO_IF`, which also clears the wake logic (RM §24.3.8). Read flags and levels | `WakeActive` if one is set or reached. A later pulse stays in the wake logic and ends EM4 at once |
| 6 | SYSCLK to FSRCO, as the SDK does against a hard fault on entry (SDK `emlib/src/em_emu.c:EMU_EnterEM4`). TIMER1's clock stays as it is. Without `after_us`, release LFXO | — |
| 7 | With `after_us`: read BURTC's flag and counter | `TooShort` if the compare is reached or fewer than 2 counts away |
| 8 | Arm TIMER1 channel 1 `em4_entry_limit_us` ahead. `EMU_EM4CTRL` with pad mode `EM4EXIT`, then 2, 3 four times and 2 into `EM4ENTRY` (RM §12.3.2.3) | — |
| 9 | WFI until channel 1 shows that the chip is still awake | `EntryBlocked` |

**Steps 1 to 3 refuse before anything of EM4 has changed.** An error from step 4 on has one outcome:

- `EM4WUEN` of BURTC and of GPIO is cleared, so no wake source is left on. Neither needs LFXO: BURTC's is not
  synchronized (RM §16.5.10). `EMU_EM4CTRL` goes back to its reset value.
- BURTC gets no further command. It may still run, which does nothing, since its interrupts are never enabled. The count
  and compare it had before the call are lost. The next call starts with its reset.
- LFXO is asked for again, SYSCLK is back, interrupts are unmasked. RAM, `hal.time` and all pads are as they were.

**A debugger is refused by step 3 only.** RM §12.3.2.3 says that an active debugger prevents EM4. With step 3 left out
and probe-rs attached, the chip enters EM4 all the same, wakes by time, and the probe has lost it (measured). Should a
probe or anything else keep the chip awake, step 9 ends the wait: neither BURTC nor an EM4 pin raises an interrupt with
only its EM4 enable set, so WFI would not end by itself.

**After the wake.** If the reset cause says EM4, `power.init` reads `BURTC_IF` and `GPIO_IF` before anything clears
them, and `em4_wake` returns that answer for the rest of the run. BURTC counts on during the startup, so a pin that
ends EM4 just before the time can come back with both. Pads and pulls hold through EM4 and reset at the
wake (RM §24.3.7). The reset default, no retention, is not offered: a wake pin would lose its pull.

**BURAM** has 32 words (RM §17). `Retained` has a word for its magic number, version and size, a word for a checksum,
and 30 words for the value. It claims BURAM, so an image has one. BURAM is undefined after a power-on or
a brown-out and survives any other reset (RM §17.4.1), so a value counts only if both words match.

### BURTC

BURTC belongs to the power driver alone. It runs from LFXO through its divider by 32, 1024 counts per second, 0.98 ms
each (RM Table 16.1). `after_us` is rounded up to counts and runs from the start of BURTC. The range is
`burtc_min_ticks` to 2^32 − 1, which is 48.5 days; 2^32 does not fit the compare.

BURTC keeps running through a soft reset and an EM4 wake, and it has no reset command (RM §16.2, §16.4). So its reset is
steps 1 to 3, and the start brings every other register to a known value. The order follows RM §16.3.2:

1. Unlock it. Clear `EM4WUEN` and `IEN`.
2. If `EN` is set: wait until `SYNCBUSY` is clear, send `STOP`, wait for its busy bit, clear `EN`.
3. Wait until `DISABLING` is clear. `CFG` may only be written while BURTC is disabled. Without `after_us` this is all: disabling
   has cleared `IF` (RM §16.5.2), so an old match is not taken for the end of this EM4.
4. Select LFXO in `CMU_EM4GRPACLKCTRL`. Write `CFG`: divide by 32, `COMPTOP` off, `DEBUGRUN` off. Set `EN`. Only now may
   the synchronized registers be written.
5. Write `CNT` and `PRECNT` to zero, because disabling does not clear them (RM §16.5.2), and `COMP`. Wait for their
   `SYNCBUSY` bits.
6. Clear `IF`, set `EM4WUEN.COMPEM4WUEN`. `START`. Wait for `SYNCBUSY.START` and `STATUS.RUNNING`.

A second write to a register whose busy bit is set is a bus fault, and so is clearing `EN` with one pending (RM
§4.2.4.4.4, §4.2.4.4.5). No step does either: each wait comes before the next write, and when `burtc_limit_us`, which
covers all six steps, has passed, no further one follows. The error is `ClockStopped`. As long as LFXO stands still,
each later call ends in the same way.

## Debugging and recovery

The debug port does not answer in EM2 (RM §7.3.3), and in EM4 the core is off (RM §12.3.1.6). A failed wake panics in
EM0, where the port answers. Two things keep a sleeping board reachable:

1. **The window.** After a power-on, pin or software reset, or with an unknown cause, `sleep` stays in EM1 and
   `enter_em4` waits until `hal.time` is past `debug_window_ms`. Software resets count because startup itself can ask
   for one after a cause it does not know. Other resets, the wake from EM4 among them, have no window. To recover a
   board, try to connect in a loop on the computer and press Reset. The window is longer than the longest refused try,
   so one reset is enough. Once a debugger is connected, the chip only emulates EM2, with its
   high-frequency clocks on and the port usable (RM §7.3.3, §12.3.2.2), and EM4 is refused. The probe need not drive
   the reset line, which the board's factory firmware does not do.
2. **`HAL_Options.em2_debug`** keeps the port alive in EM2 for about 0.5 µA plus its power domain (RM §12.3.1.4, DS
   Table 4.7). Use it during development. It is off by default.

Values of `debug_window_ms` below 100 do not compile unless `allow_unreachable` is true. An image that calls WFI with
SLEEPDEEP on its own is outside this protection. Current is measured without `em2_debug`, without a debugger, and
after the window.

## Board

What the XIAO MG24 draws beside the chip on battery (SCH sheets 3 to 6). A load that stays on outweighs what the chip
saves in EM2.

| Load | Switched by | In sleep |
| --- | --- | --- |
| 3.3 V converter U2 | always on | its data sheet gives a typical quiescent current of 275 nA (Texas Instruments SLVSFU8C) |
| USB serial and debug chip U3 | supplied from USB through U10 | off on battery. Its signals stay connected: a high console TX (PA8) can feed it through its input protection, so `quiet_pins` disables PA8 and PA9 when the console is not in use |
| SPI flash U8 | always on 3.3 V, chip select pulled up by R22 | standby until it gets the deep power-down command, which belongs to its driver |
| antenna switch U9 | PB5 | off with PB5 low |
| battery divider R17, R18 | load switch U6, PD3 | off with PD3 low; on, 20 kΩ across the battery, so 0.21 mA at 4.2 V |
| user LED | PA7, active low | off when the pin is high or disabled |
| Sense variant: motion sensor U7; microphone supply U11 | PD5; PC8, pulled down by R21 | off with PD5 low; off with PC8 low or disabled |

`board.quiet_pins()` puts every pin of this table that the image has not claimed into the state of the last column.
The application calls it once. Seeed states 1.95 µA for the whole board in deep sleep at 3.7 V (Seeed wiki, XIAO MG24,
specification table).

## Errata

| Item | Applies to this chip (revision B) | Handling |
| --- | --- | --- |
| CUR_E302, FSRCO stays on in EM1 if the FPU is off | yes | startup turns the FPU on, and nothing turns it off |
| EUSART_E302, disabling a synchronous main can lock up | yes | handled by the [EUSART sequence](efr32mg24-peripherals.md). The power driver never disables a EUSART |
| CUR_E303, DCDC_E302, EMU_E304, higher EM2 current and unwanted wakes | no, revision A only | none. A board with a revision A chip is not supported |

## Deep sleep with the radio

The second step. Until it is designed and measured, an image whose radio library is initialized sleeps in EM1, where
RAIL's interrupts and timer work and end the sleep. The consumer is a Thread sleepy end device or a Zigbee end device
with its radio off between polls.

RAIL offers `sl_rail_sleep`, which stops its timer and says whether deep sleep is allowed, and `sl_rail_wake`, which
adds an elapsed time and starts the timer again. Its documentation does not answer these questions, so an image has to:

| Question | Measured by |
| --- | --- |
| Does RAIL keep its configuration, calibration and AES use over EM2? | frames in both directions with hardware ACKs and secured frames, before and after sleeps of 1 s to 30 min, with nothing configured again |
| Does its clock follow the elapsed time given to `sl_rail_wake`? | RAIL's clock against `hal.time` after each sleep and after many short ones; a peer's time stamps for the rate |
| How long does the way back take? | cycle counter over `sl_rail_sleep`, `sl_rail_wake`, arming its timer, and from the wake to the first possible reception, minimum and maximum over many sleeps |
| What do the calls return when they fail? | `sl_rail_sleep` while receiving, with a scheduled receive, with a timer due soon, and twice in a row; `sl_rail_wake` without a sleep; the timer armed for a time that has passed |
| Does the antenna switch work directly after PB5 goes high? | signal strength of the first frame |

The measurement image is a radio trial with a second board as the peer, with the clock steps of this driver. It uses
RAIL without its own timer synchronization, which would take a PRS channel and SYSRTC (`sl_rail_config_sleep`), and
without `sl_rail_init_power_manager`, which excludes the two calls.

Requirements on the contract between the power driver and a radio driver:

- **A deadline query that changes nothing.** The radio driver tells its earliest own deadline, such as the start of a
  `receive_at` window, or that it is busy. It bounds the part beside `end`, and is known before the depth is chosen.
- **A plan after `prepare`.** Stopping RAIL takes time. Afterwards the depth is chosen again from the live clock, and
  if the time is too short, the radio is woken and the chip stays in EM1.
- **One `finish` for each `prepare`,** whether the chip slept, skipped WFI or RAIL refused. Each `sl_rail_sleep` is
  followed by `sl_rail_wake`.
- **A failure is a fault.** If RAIL does not wake or its timer cannot be armed again, the driver raises its fault,
  notifies, and lets no operation start until the MAC is reset. It never reports only "busy". The power driver goes on
  with a running `hal.time`.
- **The masked-section budget holds.** The 802.15.4 driver allows 50 µs. The entry and the restore are longer, so they
  may only happen while the receiver is off, no operation is admitted, and no deadline of the driver falls into them.
  The guard and each part in EM1 stay within the budget.
- **No late window.** The lead covers the longest restore that counts as a success, not a typical one. A window or a
  launch nearer than that stays in EM1.
- **One time.** `hal.time` and RAIL's clock are set from the same value after a sleep, and stay within the driver's
  drift bound over any number of sleeps. RAIL's clock is 32 bits of µs, which also limits the longest sleep.
- **The consumers fit.** `clock_accuracy` tells a parent the error of LFXO in sleep. [OpenThread](openthread.md) gives
  `next_deadline` for `until` and `wake` for the guard.

## Design tables

### 1. Phases

| Phase | Hardware doing | Entered by | Left by | Owner of the transition |
| --- | --- | --- | --- | --- |
| `awake` | EM0, configured clocks | reset, end of a call, between two parts | `sleep`, `enter_em4` | foreground |
| `arming` | EM0, configured clocks, masked | step 3 of `sleep` or `enter_em4` | a reason to return, an error, `light`, `switching` or `leaving` | foreground |
| `light` | EM1, masked | step 5; step 2 of `enter_em4` | any enabled interrupt, then `awake` | hardware |
| `switching` | EM0 on FSRCO, TIMER1 stopped, masked | step 7 | WFI, or a target too near: `restoring` | foreground |
| `asleep` | EM2 | WFI | any enabled interrupt that runs there | hardware |
| `restoring` | EM0, FSRCO then configured clocks, masked | wake, or step 9 | time restored: `awake`; or panic | foreground |
| `leaving` | EM0 on FSRCO, TIMER1 running, then EM4; masked | step 6 of `enter_em4` | reset, or an error: `awake` | hardware, foreground for an error |

### 2. Ownership

| State | Written by | Read by | Guard |
| --- | --- | --- | --- |
| SYSCLK, HFXO, DPLL, EM01 muxes | `clocks`: startup, `suspend`, `resume`; SYSCLK by `enter_em4` | hardware | interrupts masked |
| TIMER1 counter, `half_periods`, `time.running` | `time.stop` and `restore`; the handler adds halves | any context | interrupts masked |
| TIMER1 channel 1 | power driver | power driver | interrupts masked; off in `awake` |
| SYSRTC configuration, count, group 0 | power driver; first use starts it | power driver | foreground; group 1 belongs to the radio's sequencer (RM §15.3.1) and is never written |
| BURTC, `EMU_EM4CTRL` | `enter_em4`; startup selects the same clock for BURTC | `power.init` reads the flag; hardware | foreground, by the claim of BURTC |
| LFXO on or off | startup; `enter_em4` | hardware | foreground |
| what ended EM4 | `power.init` | `em4_wake` | written once, before `main` |
| BURAM | `Retained` | `Retained` | foreground; checksum written last |
| routes, edge detection and flags of the wake pins | power driver | power driver | comptime claims; on from the first arming to the end of the call |
| `GPIO_IEN` of the wake pins | power driver | hardware | comptime claims; off in `awake` |
| pads | their drivers; wake pins by startup, once; unclaimed board pins by `quiet_pins` | hardware | comptime claims |
| `EMU_CTRL` | startup | hardware | written as a whole |
| SLEEPDEEP | power driver | hardware | set only around WFI |
| UART transmitters, timers, engines | their drivers | sleep rules | read only |

### 3. Events × phases

| Event | `awake` | `arming` | `light` | `switching` | `asleep` | `restoring` | Cleared |
| --- | --- | --- | --- | --- | --- | --- | --- |
| SYSRTC compare | impossible: line off | can latch before the live check, against the old value too while the new one is on its way: cleared after that. A passed target means EM1 | not armed | step 9 skips WFI, or it is pending and WFI returns at once | wakes | recorded in exit step 3 | flag after the compare has arrived; at the source in exit step 3 |
| wake pin | between two parts: latched, found in the next step 4. Otherwise the level counts at the next call | flag and level read after arming: return `pin` | wakes, `pin` | pending: WFI returns at once | wakes | recorded in exit step 3 | once per call, before its detection is turned on |
| another enabled interrupt; RAIL's, up to `light` only | its handler | pending in step 3: return `interrupt`. Later: WFI returns at once | wakes, `interrupt` | pending: WFI returns at once | wakes if its block runs | stays pending; the reason is `interrupt`, or `pin` if one was reached too | by its handler after the unmask |
| any event latched while the foreground changes phase | its handler, before step 3 masks | stays pending | WFI does not wait with one pending | the same | n/a | its handler runs first after the unmask | by its owner |
| TIMER1 channel 1 | impossible | less than `min_light_us` left: no WFI | wakes: `end`, or the next part | impossible: off | impossible | impossible | after the compare is written, before the time is read |
| TIMER1 half period or overflow | its handler | as another interrupt | wakes, `interrupt` | impossible: stopped in step 7. One latched just before is in the time that step 7 reads | impossible | flags are cleared with the new count | handler or `time.restore` |
| LFXO ready | the next depth reads its status | its status is read after the flag is armed: no WFI, next part | wakes: next part | impossible: it was ready | impossible | impossible | before its status is read |
| `end` passes | step 3 returns | step 3 returns `deadline` or `limit`; later the live check finds it | channel 1, then that reason | step 9 or the compare; the reason after the restore | the wake was the lead before it | the reason after the restore | n/a |
| watchdog expires, Reset, power-on | reset | reset | reset | reset | reset | reset | startup |
| engine finishes a command | seen by the next look | RADIOAES by `quiet`, the Secure Engine by the look of the next part | no interrupt: seen after `busy_recheck_us` | impossible: it was quiet | impossible | impossible | its driver |
| HFXO or DPLL not ready in time | n/a | n/a | n/a | DPLL still disabling: panic | n/a | panic on FSRCO | n/a |
| LFXO stops | not noticed | a wait for SYSRTC times out: EM1. One for BURTC: `ClockStopped` | not noticed | not noticed | only a pin, the watchdog or Reset wakes | the wait for a tick times out: panic | n/a |
| debugger connects | allowed | allowed | allowed | allowed | with `em2_debug` only | allowed | n/a |
| debugger halts the CPU | `hal.time` stands still | the same | the same | SYSRTC stands still too (`DEBUGRUN` = 0) | the same | the same | n/a |

In `leaving` interrupts stay masked. A BURTC or pin wake is a reset. An enabled interrupt that pends before the chip is
in EM4 is lost with the RAM, or handled after an error. A pin that reaches its level after its last read sets its flag,
and the EM4 that follows ends at once. A debugger that connects there loses the chip. If the chip does not enter EM4,
channel 1 of TIMER1 ends the wait.

### 4. Entry points × phases

The phases from `arming` on run with interrupts masked in the only foreground, so no call can come there, except from
the guard and from a fault or NMI handler. Such a handler may only panic.

| Call | `awake`, foreground | `awake`, from an ISR or masked | from the guard, in `arming` | `light` to `leaving` |
| --- | --- | --- | --- | --- |
| `sleep`, `enter_em4` | run | `NotForeground` | `NotForeground` | impossible |
| `Retained.save`, `load`, `clear` | run | not allowed: assert in safe builds | not allowed: the same assert | impossible |
| `set_voltage` | run; `.low` panics with `low_power` or a radio | the same | the same | impossible |
| `em4_wake`, `board.quiet_pins` | run | run | run | impossible |
| `watchdog.start`, `feed`, `stop` | run | by its own contract | not allowed: the wait for synchronization is too long with interrupts masked | impossible |
| `time.get_time_since_boot` | run | run | run | impossible for others; 0 while stopped, seen by no one |

### 5. Timing budget

| Quantity | Value | Source | Used in |
| --- | --- | --- | --- |
| Entry; wake to the first instruction from flash | EM1 1.5 µs, EM2 6.1, EM4 11.2; from EM2 50.7 µs with the voltage scaled, from EM4 21.7 ms | DS Table 4.12 | lead, margins |
| HFXO start with stored bias; DPLL lock | 188 µs typical, 1.2 ms measured, limit 4.2 ms; 0.3 ms measured, limit 50 ms | DS Table 4.25, RM §9.2.5.2: [startup's formula](efr32mg24.md#timing-budget) without the bias search | restore |
| Tick alignment | up to 30.5 µs at each end | LFXO | entry, restore |
| Restore, wake to unmask, which is also the interrupt latency of EM2 | 1.5 ms measured, as `last_restore_us` | self-test | `restore_lead_us` |
| `restore_lead_us` | 2000 µs | chosen: the measured restore plus a quarter, rounded up | wake tick |
| `max_overrun_us` | 150 ms | derived: disabling and locking the DPLL, 50 ms each, HFXO 4.2 ms and two ticks of 1 ms are the limits of the waits after entry step 6. They count cycles for 22 MHz, so on FSRCO at 17.2 MHz (DS Table 4.28) they sum up to 136 ms. Past a limit the driver panics | contract of `sleep` |
| `min_deep_us` | 4000 µs | chosen: twice the lead, and above `sysrtc_limit_us`. A shorter sleep would spend most of its time in the entry and the restore | depth |
| `min_light_us` | 10 µs | chosen: above the entry to EM1 and the time from the look to WFI | EM1 |
| `sysrtc_margin` | 3 ticks, 92 µs | SDK `service/sleeptimer/src/sl_sleeptimer_hal_sysrtc.c` (`SLEEPTIMER_COMPARE_MIN_DIFF`), which also writes the target less one | both live checks |
| `sysrtc_limit_us`; `burtc_limit_us`; a wait for a tick | 2 ms; 5 ms; 1 ms | chosen: one synchronization takes 3 to 4 ticks, 122 µs (RM §4.2.4.4.4), the whole of either sequence below 1 ms | entry, EM4 step 4, exit |
| `busy_recheck_us` | 1000 µs | chosen: a UART frame or a Secure Engine command ends within a few looks, and a look takes a few µs | depth |
| Longest single sleep | 2^30 ticks, 9.1 h, from the start of the call | derived: leaves half of the signed range of the live check | `end`, reason `limit` |
| Error per sleep, beside the crystal's ppm | 2 µs measured over sleeps up to 60 s; accepted up to 10 µs | chosen | self-test |
| Masked time around EM1: mask to WFI with the guard, and wake to unmask | at most 50 µs each with a radio | the 802.15.4 driver's budget; to be measured | radio images |
| LFXO start | 52 ms typical, 1.832 s limit | DS Table 4.26, [startup](efr32mg24.md#timing-budget) | depth, EM4 |
| `burtc_min_ticks` | 10 counts, 9.8 ms | chosen: above `burtc_limit_us` and the pin checks between `START` and the entry | EM4 range |
| `em4_entry_limit_us` | 1000 µs | chosen: far above the entry time | EM4 step 9 |
| Debug window | 8000 ms | a refused try of probe-rs takes up to 5.4 s (measured), and the next one has to end inside | depth, EM4 |

### 6. Spec rules

| Source | Rule | Host test in `power_rules.zig` or `power_sequence.zig` |
| --- | --- | --- |
| — | `end` is the earlier of `until` and limit, each at and beside its bound, in every row of the depth table | `end bounds every depth` |
| — | `until` null: the wake before the limit, the restore and the rest in EM1 end with `limit` at the time set when the call started | `limit is fixed at the call` |
| — | an alarm due before LFXO is ready or the window ends returns at the alarm. One that passes while channel 1 is programmed: no WFI | `deadline before LFXO is ready`, `deadline passes while arming EM1` |
| RM §9.5.3.3 | LFXO gets ready at each step between the depth and WFI: the next part starts, also with a far `end` | `LFXO ready at every step` |
| RM §12.3.2.2 | EM2 needs the radio off, DMA and flash quiet; anything busy means EM1 | `each condition holds the depth at EM1` |
| RM §12.3.2.2 | a command that is running or late keeps the chip in EM1; the entry sequence of EM2 starts only after its answer, and no look waits. The same for RADIOAES, with the block started just before the mask | `busy engine holds EM1 until it answers` |
| RM §9.4.3.1, §8.3.8 | DPLL disabled and its `DISABLING` clear before the reference is disconnected, before WFI | `entry order` |
| RM §9.4 | the CPU never runs from HFRCO while the DPLL locks | `restore order` |
| RM §4.2.4.4.4, §15.3.3 | the compare is written only when none is pending, the flag cleared after it arrived, the counter read after that | `SYSRTC arm order` |
| RM §15.3.3 | the target passes between planning and arming, and between arming and WFI, also across the wrap at 2^32: EM1, no lost turn | `SYSRTC target passes` |
| RM §15.3.3 | compare one tick early; wake tick and elapsed time across the wrap; no result before the start; round trip within one µs | `wake tick across the wrap`, `elapsed time` |
| — | time restored in each half period, with a half or an overflow pending at the stop | `restored time never goes back` |
| — | a restore just before, on and after a half period and a wrap: each counts once | `a restore beside a half period or a wrap counts it once` |
| — | a restore longer than the lead: late return, right time, no second sleep | `restore beyond the lead` |
| RM §24.3.10, Table 24.2 | ports A and B get a free line of their group; C and D only as EM4WU with both enables; a fifth pin fails | `wake pin assignment` |
| RM §24.3.8 | a pin that reaches its level before, during and after arming ends the sleep, and so does a pulse in the gap between two parts or during the restore. On both routes, and for step 5 of EM4, a pulse that starts and ends between any two register accesses after the flags are cleared and before the last read of them | `a wake pin is never missed` |
| — | channel 1 pending together with a half period or an overflow, which share a line: the part of EM1 ends for the interrupt, the handler counts the half once | `channel 1 with a half period` |
| — | a period just below, at and just above the reserve, and a `feed_by` in the past: no wrap, no WFI | `watchdog reserve` |
| Cortex-M33 | an interrupt that comes at each step after the guard: WFI returns, clocks and time are restored, the handler runs once | `interrupt at every step` |
| RM §16.3.1, §16.3.2 | the model faults on `CFG` while enabled and on synchronized registers while disabled or busy; from reset, and from a running BURTC; LFXO is selected before `EN` | `BURTC order` |
| RM §4.2.4.4.4, §4.2.4.4.5 | each busy bit, `DISABLING` and `RUNNING` stuck in turn, then a second call with it still stuck and a third with it free: `ClockStopped` twice within the limit, no write against a busy bit, then EM4 | `BURTC timeout and retry` |
| RM §16.3.5 | zero, one below the shortest, the shortest, 2^32 − 1 and 2^32 counts; a compare reached before the commit | `BURTC range` |
| RM §12.3.2.3 | the writes of `EM4ENTRY` in order, pad mode kept in each | `EM4 entry sequence` |
| — | a pin at its level, a bad range, a busy driver, `C_DEBUGEN` set: the error, with a running BURTC and every EM4 register unchanged | `EM4 refusals change nothing` |
| — | each later error, a pin that reaches its level after step 3 and a blocked entry included: both `EM4WUEN` clear, no command to BURTC after the error, SYSCLK, LFXO, mask and pads as before | `EM4 errors have one outcome` |
| RM §17 | `Retained`: wrong magic, version, size or checksum, every single flipped bit | `retained words are checked` |
| — | the window for each reset cause, unknown included | `debug window by reset cause` |
| — | a radio library that is initialized: EM1 with `radio`, and `RadioOn` | `radio holds EM1` |
| — | `sleep` and `enter_em4` from a handler, with a mask set and from the guard; `set_voltage(.low)` with `low_power` or a radio | `context and voltage are refused` |
| — | each clock and synchronization bit that never comes: its wait ends, with the result of table 3. A restore just inside all limits stays below `max_overrun_us` | `every wait is bounded` |
| — | a peripheral without a rule does not compile | the `switch` without `else` |

### 7. Consumers

| Consumer | Needs | Answer |
| --- | --- | --- |
| Sensor logger, button or alarm input | EM2 or EM4 for minutes, I²C or SPI, key-value store; pin wake | drivers stay open in EM2; state in flash or `Retained` in EM4; wake pins |
| Serial console, PWM, crypto job | complete output, no pause, a result after the sleep | the [sleep rules](#sleep-rules) keep EM1 while needed; `.em1` to receive |
| Image with a watchdog | no reset by a long sleep | an `until` [before the next feed](#with-a-watchdog) |
| Thread node ([OpenThread](openthread.md)), sleepy or not | sleep without a lost wake-up, wake for alarms and radio events | EM1: the guard returns `node.wake()`, `until` is `node.next_deadline()`, RAIL's own timer interrupts. EM2 is the [second step](#deep-sleep-with-the-radio) |
| `ClockDevice.sleep`, `time.sleep_us` | exact short delays in drivers | unchanged: busy waiting. An application uses `sleep` in a loop until its deadline |

## Prior art

- [RP2xxx low power](rp2xxx-low-power.md): reused are the masked transaction, the check after arming, a pure plan for
  host tests, the order "source, then NVIC", and time as an argument of the wake. It differs in that an owner conflict
  there is an error and here means EM1, since a driver is often busy only for a moment. There is no restore record:
  the clock plan is comptime.
- [ESP32-C3](esp32c3-sleep.md), [ESP32-H2 sleep](esp32h2-sleep.md) and the [ESP32-C6 LP core](esp32c6-lp-core.md):
  deep sleep as a restart with validated retained data that has one owner, and time continued from a slow counter.
  Their RC clock is calibrated for each sleep; the crystal here does not need it.
- [ESP USB across sleep](esp-usb-sleep.md): a debug link that disappears in sleep needs a designed way back. There the
  host link is restored; here the probe is a separate chip, so a window is enough.
- SDK `service/power_manager`: the order of the clock steps. It counts requirements at run time, runs handlers on
  FSRCO before the crystal is back, and starts HFXO early through PRS. None of the three is copied.

## Shared patterns

The [port](efr32mg24.md) gives the startup steps, the time base and what a reset leaves alone, the [peripheral
drivers](efr32mg24-peripherals.md) claims, bounded waits and register models on the host, and
[crypto](efr32mg24-crypto.md) `settle_until` and `quiet`. The driver needs no [interrupt](interrupts.md) vector.

## Test plan

**Host.** The tests of table 6. The sequence runs against a model of CMU, EMU, SYSRTC, BURTC, TIMER1, GPIO and NVIC in
which an interrupt, a stuck flag, a delay or a wrap can be placed at each step. Compile-fail cases: `.em2` and
`enter_em4` without `low_power`, `low_power` without `.lfxo`, a wake pin without the ability or with another owner, a
missing rule, a window below 100 ms, a handler for SYSRTC_APP or LFXO.

**`sleep_selftest`** runs on one bare XIAO MG24 without a current meter. It reports over the serial port, waits for
the last byte, sleeps, and reports after the wake.

| Part | Check |
| --- | --- |
| Really asleep | `EMU_IF.EM23WAKEUP` is set after EM2 and not after EM1. The core's sleep counter moves in EM1 and not while awake. The cycle counter stops in EM2 |
| Time | sleeps from `min_deep_us` to 60 s, compared with a stopwatch that sleep does not touch: BURTC, run by a self-test hook of the power driver, on the same LFXO for the errors at the ends, and the computer's clock on the serial line for the rate. A long run of short sleeps shows whether the end errors add up |
| Limits | `until` in the past, at and beside `min_light_us` and `min_deep_us`; SYSRTC preset before its wrap; TIMER1 restored just before, on and after its half period and wrap |
| Restore | HFXO, DPLL and whole restore time, minimum and maximum; clock ratios and `EMU_STATUS.VSCALE` afterwards, as in `boot_selftest`; a pattern in all free RAM |
| Lost wake-ups | a TIMER2 interrupt that sets a flag, placed at every microsecond around the guard, over the entry. The guard or the wake reports each one, and each handler runs once |
| Pins | the driver's own pull on a free header pin is changed by a timer handler before WFI. LETIMER0, which counts in EM2, drives the same pin on port A high there: the wake names the pin and comes on time. After `quiet_pins` the pad modes and levels are those of the [board table](#board) |
| Drivers | UART output is complete around many sleeps. SPI and I²C registers and an IADC reading of the supply before and after. PWM holds EM1, and stopped it does not. A flash word after a sleep. A key agreement started just before `sleep` gives the right result, and the chip reaches EM2 after it |
| Watchdog | the loop of the [usage example](#with-a-watchdog) runs over many periods without a reset, in EM1 and in EM2. Without a feed the watchdog resets the chip in each. An EM4 longer than its period ends by time |
| Wake pin | an image of its own, because nothing on a bare board moves a pin in EM4, or one of port C or D in EM2: D0 is pulled to GND again and again by a wire or another board, while the LED is on. It ends several sleeps in EM2, then in EM4 with a time as the way back, then one in EM4 without a time. Each sleep starts after a touch that the awake chip saw, and a sleep without a wake-up counts as missed only if the touches still come often enough after it |
| EM4 | by time and by D0: cause, source, `Retained`. The shortest `after_us`. `WakeActive` with a pin pulled to its level, with a running BURTC unchanged. A pin-only EM4 after a timed one is not ended by the old BURTC compare |
| EM4 with a probe attached | `DebuggerAttached`, the chip goes on, `hal.time` is right. |
| Reachable | After a pin reset the first EM2 starts after the window, after an EM4 wake at once. An image that calls `enter_em4` first in `main`, and one that sleeps in EM2 at once, reset the chip by software after a while, in place of a hand on the button: the same window follows. Each is replaced by a loop of tries, ten times, at the first of these resets. The images stay awake for good after ten minutes, counted in `Retained`, so a failure here does not cost the board. This part runs first, because all others rely on it. With `em2_debug` the probe attaches while the chip is in EM2 |

**A radio image**, with a second board: `sleep(.em2, ...)` stays in EM1 with `radio`, frames are received and
acknowledged during it, and the masked time around EM1 stays within its budget.

**A current meter** on the battery pads adds what no register shows: that EM2 and EM4 reach the data sheet's order of
current, what VSCALE0 saves, the charge of one wake and so the true value of `min_deep_us`, and each load of the
[board table](#board) with `quiet_pins` and by switching it. It would find a pin that feeds an unpowered chip, a
floating input, or a power domain that stays on.

## Open questions

Each has a safe default in the design.

| Question | Default | Settled by |
| --- | --- | --- |
| Can LFXO stop in EM2 without a sign? Its failure detector is off | a product uses the watchdog, which runs from ULFRCO | not settled on a bare board; the detector can be added with its interrupt |
| Does an unpowered USB serial chip draw current from PA8 on battery? | `quiet_pins` disables the pin | a meter |
| Do `GPIO_IF` and `BURTC_IF` survive the EM4 wake until `power.init` reads them? | `em4_wake` may name neither | "EM4", by D0 and by time |
