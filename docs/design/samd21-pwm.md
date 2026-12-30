# SAMD21 PWM

Covers: port/microchip/samd21/src/hal/pwm.zig, port/microchip/samd21/src/hal/control_timers.zig, port/microchip/samd21/src/hal/pwm_tests.zig, examples/microchip/samd21/src/pwm_self_test.zig, examples/microchip/samd21/src/servo.zig, examples/microchip/samd21/src/stopping_panic.zig, examples/shared/servo_pulse.zig, port/silabs/efr32/src/hal/timer_servo_test.zig

Status: the driver is there and its host tests pass.
`pwm_self_test` passes on the chip in revision D. [Evidence](#evidence) names what that proves.

"DS" is the data sheet DS40001882L, "ER" the errata DS80000760M. The chip is the ATSAMD21G18A, which exists in the
silicon revisions A, B, C, D and H. Tables name the revisions that they depend on; everything else holds for all five.

## Purpose

`hal.pwm` puts a pulse-width signal on one or more pads of one timer: a servo, a dimmed LED, the inputs of a motor
driver. The hardware makes the signal, the CPU only changes it, and every pulse is whole while it runs.

It uses the three timers for control applications (TCC0, TCC1, TCC2). It has no interrupt, no DMA and no event. It
does not make tones of a changing rate, dead time, one-shot pulses or fades, and it does not measure pulses.

## Code map

- `pwm.zig:Pwm(timer, outputs)`: the driver. Its state is in the type, as in `hal.dac_audio` and `hal.infrared`.
  `outputs` is a `[channels]?Output`, indexed by the channel of the timer, with `null` for a channel without a pad.
  `channels` is 4 for TCC0 and 2 for TCC1 and TCC2.
  - `rate(target_hz: u32) error{InvalidRate}!PwmRate`: pure, so a constant rate can be found at compile time.
  - `start(rate: PwmRate, duties: [channels]u32) !void`, `stop() error{Timeout}!void`
  - `set_duty(comptime channel: u2, ticks: u32) !void`, `set_duties(duties: [channels]u32) !void`
  - `PwmRate`: `prescaler`, `period_ticks`, `hz()`, `ticks_for_us(us)`. Each `Pwm` has a `PwmRate` of its own.
- `pwm.zig:Output`: `pin`, `inverted = false`, `idle_high = false`.
- `pwm.zig:Driver(timer, outputs, clock_hz, Io)`: all of that without registers. `Pwm` is this over the registers, and
  the host tests run it over a model.
- `pwm.zig:route(timer, channel, pin)`: the pad table below as a pure function.
- `control_timers.zig`: who has TCC0, TCC1 and TCC2, and the bounded reset and synchronization of a TCC. Infrared and
  PWM both use it. `io` makes the time-outs, so that a host test can run them on a model:

```zig
pub const Timer = enum { tcc0, tcc1, tcc2 };
/// All of them or none, in one critical section.
pub fn claim(comptime timers: []const Timer) error{Busy}!void
pub fn release(comptime timers: []const Timer) void
/// Turns the timer off, with the other bits of `CTRLA` as they are, and resets it. Waits for `SWRST` and `ENABLE` only.
pub fn reset(io: anytype, registers: anytype) error{Timeout}!void
/// Waits until these bits of `SYNCBUSY` are 0.
pub fn synchronize(io: anytype, registers: anytype, busy: u32) error{Timeout}!void
```

Infrared calls `claim(&.{ .tcc0, .tcc1 })`, a `Pwm` claims its one timer.

- `examples/microchip/samd21/src/servo.zig`: a servo on A2, with a panic handler that calls `stop` and with the watchdog.

A servo on channel 0 of TCC1:

```zig
const Servo = hal.pwm.Pwm(.tcc1, .{ .{ .pin = board.a2 }, null });
const rate = comptime Servo.rate(50) catch unreachable;
try Servo.start(rate, .{ rate.ticks_for_us(1_500), 0 });
try Servo.set_duty(0, rate.ticks_for_us(2_000)); // from the next period on
```

## Why the TCCs only

A TC has a duty on one output or on two, depending on its mode (DS 30.6.2.6, Table 30-2):

| | TCC | TC, 8 bits, `NPWM` | TC, 16 bits, `NPWM` | TC, 16 bits, `MPWM` |
| --- | --- | --- | --- | --- |
| Period register | `PER`, buffered | `PER`, 8 bits, no buffer | none, always 65,536 ticks | `CC0` |
| Outputs with a duty | one per compare channel: TCC0 four, TCC1 and TCC2 two | `WO[0]` and `WO[1]` | `WO[0]` and `WO[1]` | `WO[1]` |
| New duty | at the end of the period (`CCB`, DS 31.6.2.6) | at once | at once | at once |
| Counter | 24 bits, TCC2 16 bits (DS Table 7-7) | 8 bits | 16 bits | 16 bits |
| Limits at 48 MHz | [below](#rate-and-duty) | 256 steps at most, and no rate below 183 Hz, so no servo | the clock over a prescaler and 65,536: 732 Hz, 366 Hz and so on | none that matters |
| What TC4 adds on the Circuit Playground Express | | A6 and A7 | A6 and A7 | A6 |

No mode of a TC has a buffer for the duty. A duty that is written at once can miss its match, which gives a pulse as
long as the period. Whole pulses would need an interrupt per period that writes the new value, a second mechanism for
the same promise. That would bring two pads at most, and it takes TC4, the one timer that no driver of this port has.
**Decision: TCC only.** [Decisions](#decisions) has A6 and A7.

## Pads

`Pwm` takes the function of each pad from this table and checks its channel, at compile time. The channel is the
output's number modulo the number of channels, as `WEXCTRL.OTMX` stays 0 (DS Table 31-4). Pads are from the register
definition and DS Table 7-1. An output is given at the index of its channel.

| Timer | Channel | Function E | Function F |
| --- | --- | --- | --- |
| TCC0 | 0 | PA04, PA08 (`WO[0]`) | PA14, PA22, PB10 (`WO[4]`) |
| TCC0 | 1 | PA05, PA09 (`WO[1]`) | PA15, PA23, PB11 (`WO[5]`) |
| TCC0 | 2 | | PA10, PA18 (`WO[2]`), PA12, PA20 (`WO[6]`) |
| TCC0 | 3 | | PA11, PA19 (`WO[3]`), PA13, PA21 (`WO[7]`) |
| TCC1 | 0 | PA06, PA10, PA30 (`WO[0]`) | PA08, PA24 (`WO[2]`) |
| TCC1 | 1 | PA07, PA11, PA31 (`WO[1]`) | PA09, PA25 (`WO[3]`) |
| TCC2 | 0 | PA00, PA12, PA16 (`WO[0]`) | |
| TCC2 | 1 | PA01, PA13, PA17 (`WO[1]`) | |

Compile errors, each naming the pad where there is one:

- The timer has no output on this pad.
- The pad belongs to another channel of the timer than the one it was given for.
- PA16 or PA17 with TCC0. Revision A does not have these two (ER 1.16.18), and both have TCC2.
- No channel has a pad.

Two pads of one channel cannot be written down. They could only have the same duty, and no consumer asks for that.

PA24 and PA25 are the USB pads, PA30 and PA31 the debug port. The table has them, since an image can do without
either.

On the Circuit Playground Express:

| Pad | Pin | Timer | Runs beside the infrared transmitter |
| --- | --- | --- | --- |
| A1 | PA05 | TCC0 channel 1 | no: the carrier is this same channel |
| A2 | PA06 | TCC1 channel 0 | no: TCC1 is the envelope |
| A3 | PA07 | TCC1 channel 1 | no |
| red LED | PA17 | TCC2 channel 1 | yes |
| A0 | PA02 | none. It is the output of the DAC | |
| A4, A5 | PB03, PB02 | none on this chip | |
| A6 | PB09 | TC4 `WO[1]` only | not offered |
| A7 | PB08 | TC4 `WO[0]` only | not offered |

Revisions A to D pull PA07 low during the start-up of the chip (ER 1.13.2), so a motor driver on A3 has to rest at
low.

## Invariants

- **Every pulse is whole from `start` to `stop`.** The first one begins after the pads belong to the timer, and a
  new duty replaces the old one between two periods. Only `stop` and a reset can cut a pulse.
- **Duty 0 is never active, and a duty of `period_ticks` is never inactive.** No spike, however long it runs.
- **A pad outside `start` and `stop` is a GPIO output at its idle level,** once the first `start` has touched it.
- **`stop` turns the pads off before it waits for anything, in every context.** In `starting` too it writes the idle
  level. Where it only returns, no pad belongs to the timer. Nothing that it interrupts can turn them on again: pads and
  duties change only in critical sections that look at the phase first.
- **`set_duties` changes all outputs in the same period.**
- **One owner per timer.** `Pwm` and infrared claim a TCC at run time, and the second one gets `Busy` before it
  touches a register or a pad.
- **`rate` never goes above the request.** The real rate is in the result.
- **A rate fits the timer that runs it.** The rate of another `Pwm` does not compile, and `start` refuses a hand-built
  one that the timer cannot make.
- **Counting is up, and nothing writes `PER` or `CC` while the timer runs.** Counting down would let a new period pass
  the lock (ER 1.16.21, all revisions), and an unbuffered write can miss its match (DS 31.6.2.6).
- **A register is written only when its own bit in `SYNCBUSY` is 0.** The chip discards a write that comes
  before that and reports an error (DS 14.3.2.2). Each wait ends after 1 ms at the latest.
- **A running `Pwm` holds off a standby.**

## Rate and duty

Normal PWM, counting up: an output goes active when the counter starts at 0 and inactive when the counter matches `CC`
(DS 31.6.2.5.5). `PER = period_ticks - 1` and `CC = duty`.

- `period_ticks` is `ceil(clock / (prescaler × target_hz))` with the smallest of the prescalers 1, 2, 4, 8, 16, 64,
  256 and 1024 with which the period fits. That gives the most steps.
- The period fits up to `2^bits - 1` ticks, one less than the counter could do, so that `CC = period_ticks` still fits
  the register. The counter never gets there, so there is no match and no inactive edge.
- `period_ticks` is at least 2. `rate` returns `InvalidRate` for 0 Hz and for more than half the clock.
- `PwmRate` is a type inside each `Pwm`, so a 24-bit period cannot get to TCC2, which would cut it to 16 bits without an
  error (DS 31.8.17). Its fields are open, as those of the EFR32's are. `prescaler` is an enum of the eight values, and
  `start` returns `InvalidRate` for `period_ticks` below 2 or above `2^bits - 1`, before it claims or touches anything.
- The rate is below the request by less than one part in `period_ticks`, plus the error of the clock.
- A duty is active time in ticks, 0 to `period_ticks`, both included. More is `InvalidDuty`, and so is a duty other than
  0 for a channel without a pad. Nothing changes then.
- `ticks_for_us` rounds to the nearest tick, ties up. It saturates at the largest `u32`, which every duty check
  refuses.

| Clock | Timer | 50 Hz | 1 kHz | 20 kHz |
| --- | --- | --- | --- | --- |
| 48 MHz | TCC0, TCC1 | 960,000 steps of 20.8 ns | 48,000 | 2,400 |
| 48 MHz | TCC2 | 60,000 steps of 333 ns | 48,000 | 2,400 |
| 8 MHz | TCC0, TCC1 | 160,000 steps of 125 ns | 8,000 | 400 |
| 8 MHz | TCC2 | 40,000 steps of 500 ns | 8,000 | 400 |

`target_hz` is a whole number, so every rate from 1 Hz to half the clock can be asked for on each timer.

The timers run from generator 0, the CPU clock. Without USB frames the DFLL is at 45 to 49 MHz (DS Table 37-52), so a
servo pulse of 1,500 µs can be anything from 1,469 to 1,600 µs long. With USB connected it follows the host.
The timers can take 96 MHz (DS 37.6), so generator 0 is always slow enough.

## Start, update and stop

`start`:

1. Check the rate and the duties. Then, in one critical section: change the phase from `off` to `starting`, claim the
   timer, hold off a standby and clear `stop_requested`. Or return `Busy`, with nothing changed.
2. Open the bus clock and the protection, connect the clock channel to generator 0, and reset the timer.
3. With the timer off: prescaler, normal PWM, `DRVCTRL.INVEN` for inverted outputs, `PER`, and 0 in each `CC`.
   `CTRLA` and `DRVCTRL` can only be written now (DS 31.6.2.1). `DBGCTRL` gets 0, since the reset leaves `DBGRUN` as an
   earlier image set it (DS 31.8.8).
4. Set each pad's latch to the idle level, then its direction to output, take it from any other peripheral, and turn its
   input buffer on, as every driver of this port does. `PORT.IN` then has the real level.
5. Enable the timer. All its outputs are inactive, since every `CC` is 0.
6. Set `CTRLB.LUPD` and wait until the timer has it. Then write the duties to `CCB` and wait until they have arrived.
   The hardware copies nothing yet.
7. In one critical section without a wait: if a `stop` has asked for it, go no further. Otherwise give the pads to the
   timer, clear `LUPD` and change the phase to `running`. The duties begin together, with the next period.

An error after step 1, or a `stop` that step 7 finds, takes the way of `stop` from its step 2. The pads are at idle
then. Only after an error before step 4, without a `stop`, are they untouched. `start` returns the error, or `Stopped`.

At step 7 a pad goes from its idle level to the inactive one. They are the same if `idle_high` equals `inverted`:

| `inverted` | `idle_high` | Idle | Inactive | Edges in step 7 |
| --- | --- | --- | --- | --- |
| no | no | low | low | none |
| yes | yes | high | high | none |
| no | yes | high | low | one, from high to low |
| yes | no | low | high | one, from low to high |

In the last two the pad rests at the active level, because the caller has asked for it, and the edge ends that. In all
four no other edge comes before the first pulse.

`set_duty` and `set_duties` write `CCB` under the lock:

1. Set `CTRLB.LUPD`, and wait until the timer has it. The hardware now copies nothing.
2. Write the `CCB` of one channel or of all, and wait until all have arrived.
3. Clear `CTRLB.LUPD`.

The hardware copies `CCB` into `CC` when the next period starts (DS 31.6.2.6). Of several calls in one period the last
one counts. A call in the last few clocks of a period can miss its end, since each of its writes needs up to 9 clocks to
arrive (DS 14.3.2.7), and then it counts one period later. So does an earlier duty of any channel that still waits in
its `CCB` then.

`set_duties` needs the lock to keep the end of a period from falling between two channels. Both need it because a `CCB`
that is written in the very clock in which a period ends is lost: the value is in `CCB`, but its valid bit is clear, so
the hardware never copies it, and the earlier duty stays until the next call. The data sheet does not say so
([Evidence](#evidence)). Under the lock such a write is not lost.

Both run in a critical section from their look at the phase to their last write, so that a handler and the foreground
cannot mix their duties, and `stop` cannot come between.

`stop`:

1. In one critical section, by the phase. `running` and `stuck`: write the pads as step 4 of `start` does, which takes
   them back from the timer, and change the phase to `stopping`. `starting`: write the pads in the same way, set
   `stop_requested` and return. `off` and `stopping`: return.
2. Disable and reset the timer. The write that takes `ENABLE` away leaves the prescaler as it is, since that is
   protected until the timer is off (DS 31.6.2.1).
3. In one critical section: release the claim and the hold, and change the phase to `off`. If step 2 has timed out,
   change it to `stuck` instead and return `Timeout`.

The pads are at rest after step 1, before anything that can time out. A pulse that `stop` cuts is shorter than
asked. A servo that has to see a last whole pulse gets duty 0 and one period of waiting before `stop`. The bus clock
and the clock channel stay on, as TCC1, TC3 and infrared share them.

A different rate needs `stop` and `start`. The chip could change the period without a gap through `PERB` under the
same lock, but not the prescaler, and none of the consumers below changes its rate.

### Calls from a handler

A handler that switches off a motor cannot wait for the foreground. So `stop` works in any handler, whatever it has
interrupted:

| Interrupted call | What `stop` in the handler does | What the interrupted call does then |
| --- | --- | --- |
| `set_duty`, `set_duties`, before their critical section | pads at idle, timer reset, phase `off` | returns `WrongMode` and touches no register |
| the same, after it | the same. It cannot come in the middle | returns without an error. Its duties count only if a period has ended in between |
| `start`, before step 1 | returns: phase `off` | starts the PWM. See below |
| `start`, steps 2 to 6 | pads at idle, also if step 4 has not come yet; sets `stop_requested` and returns. No pad belongs to the timer, and none will | finds it in step 7, cleans up and returns `Stopped`, or returns its own error |
| `start`, after step 7 | pads at idle, timer reset, phase `off` | returns without an error. The next call returns `WrongMode` |
| `start` that cleans up, or another `stop` | returns: phase `stopping`. The pads are GPIO, at idle, or untouched after an error before step 4 | finishes the reset and releases the timer |
| none, after a `Timeout` | tries the reset again: phase `stuck` | |

The handler can end while the timer is still claimed, in the rows where it does not reset it. No pad belongs to the
timer in any of them, and a `start` in the same handler gets `Busy`.

`stop` in `off` is not remembered. An application whose stop input can already be active when it calls `start` reads
that input once more after `start`.

`start` works in a handler too, as opening the bus and connecting the clock channel have critical sections of their
own. All its waits then run in the handler.

NMI and HardFault are no such handlers, because a critical section does not hold them off. One that does not return
can still turn a pad off with `pin.put` and `pin.set_function(null)`, which is all of `stop` that the pad needs.

## Design tables

### Phases

| Phase | Hardware doing | Entered by | Left by | Owner of the transition |
| --- | --- | --- | --- | --- |
| `off` | timer reset or someone else's; pads GPIO at idle, or untouched before the first `start` | reset, the end of `stop`, a `start` that failed | `start` | the caller of `start` |
| `starting` | being configured; pads GPIO, untouched and then at idle | `start` | the end of `start`: `running`. Its error or `stop_requested`: `stopping` | the running `start` alone |
| `running` | makes pulses | the end of `start` | `stop` | the caller of `stop` |
| `stopping` | pads GPIO at idle, or untouched after a `start` that failed before its step 4; timer being reset | `stop`, a `start` that failed | the reset is done: `off`. It times out: `stuck` | the call that entered it alone |
| `stuck` | unknown; pads GPIO as in `stopping` | a reset that timed out | `stop`, which tries again: `stopping` | the caller of `stop` |

`stuck` keeps the claim and the hold, since nobody knows what the timer does. Every call can come from the foreground or
from a handler, and every transition is made in a critical section that has just read the phase.

### Ownership

| Field | Written by | Read by | Guard |
| --- | --- | --- | --- |
| `phase` | `start`, `stop` | every call | critical section |
| `stop_requested` | `stop` in `starting`; step 1 of `start` clears it | step 7 of `start` | critical section |
| `period_ticks` | `start`, in `starting` | `set_duty`, `set_duties` | they read it only in `running`, and `starting` belongs to one call |
| owner of each TCC | `claim`, `release` | the same | critical section in `control_timers.zig` |
| `CTRLA`, `DRVCTRL`, `WAVE`, `PER`, `CC`, `DBGCTRL` | the call that owns `starting` or `stopping` | hardware | the claim, and the timer is off |
| `CCB`, `CTRLB.LUPD` | `start` in `starting`; `set_duty`, `set_duties` in `running` | hardware | `starting` belongs to one call; critical section in `running` |
| `CC` while running | hardware, from `CCB` | hardware | `LUPD` |
| Function, direction and latch of the pads | `start`, `stop` | hardware | the change between GPIO and timer: critical section. The application gives a pad to one driver only, as with every driver of this port |
| Clock channels of TCC0 with TCC1, and TCC2 with TC3 | `clocks.connect`, always to generator 0 | hardware | critical section; `connect` returns `ChannelInUse` for another generator; no driver disconnects them |
| `hold(.pwm)` | `start`, `stop` | `hal.power` | critical section in `power_holds.zig` |

### Events × phases

The driver enables no interrupt and no event output, so nothing can be latched in the interrupt controller. The
hardware still acts by itself:

| Event | `off` | `starting` | `running` | `stopping` | `stuck` | Cleared |
| --- | --- | --- | --- | --- | --- | --- |
| end of a period | impossible | copies nothing: no `CCB` is valid yet, or `LUPD` is set. The pads are GPIO | copies the `CCB` that are valid, unless `LUPD` is set. The first one after `start` copies the first duties together | no effect on the pads | no effect on the pads | the hardware clears the valid bits |
| end of a period while `set_duty` or `set_duties` has the lock | n/a | n/a | copies nothing; the new values, and earlier ones that still wait, count one period later | n/a | n/a | n/a |
| end of a period with an earlier duty that is still in `CCB` | n/a | n/a | before the lock: that duty counts for one period. Under the lock: it is overwritten and never counts | n/a | n/a | n/a |
| standby asked for | runs | impossible: `power.sleep` is a foreground call, and `start` has returned or runs in a handler | becomes an Idle through the hold | impossible, as in `starting` | becomes an Idle through the hold | n/a |
| Idle | n/a | impossible, as above | the timer goes on: `hal.power` uses Idle 0, which keeps its clocks | impossible, as above | no effect | n/a |
| a debugger halts the CPU | n/a | the counter halts, the pads are GPIO | the counter halts, and the pad keeps its level (`DBGCTRL.DBGRUN` is 0, DS 31.8.8) | as in `starting` | as in `starting` | the CPU goes on |
| panic | pads idle | pads idle or untouched | **the pulses go on** at the last duty until a reset, unless the application's panic handler calls `stop`, which works with interrupts masked. See [Decisions](#decisions) | pads idle or untouched | pads idle or untouched | a reset, from the watchdog for example, which makes the pads inputs |

### Entry points × phases

Each cell holds for the foreground and for a handler. A phase other than `off`, `running` and `stuck` is only seen by a
handler that has interrupted the call that owns it.

| Call | `off` | `starting` | `running` | `stopping` | `stuck` |
| --- | --- | --- | --- | --- | --- |
| `rate` | runs | runs | runs | runs | runs |
| `start` | runs. `InvalidRate`, `InvalidDuty` or `Busy` change nothing. `Timeout`, `ChannelInUse`, `ChannelLocked` and `Stopped` end in `off`, or in `stuck` if the reset times out too, which returns `Timeout` | `Busy` | `Busy` | `Busy` | `Busy` |
| `set_duty`, `set_duties` | `WrongMode` | `WrongMode` | runs, or `InvalidDuty`, `Timeout` | `WrongMode` | `WrongMode` |
| `stop` | returns | pads to idle at once. The rest is deferred: the running `start` does it and returns `Stopped` | runs, or `Timeout` | returns: the interrupted call finishes it | tries the reset again, or `Timeout` |

- `start` checks its arguments first, so a wrong one gives `InvalidRate` or `InvalidDuty` in every phase. `set_duty` and
  `set_duties` look at the phase first, as the EFR32's `set_duty` does.
- `start` also returns `Busy` in `off` if infrared or another `Pwm` type has the timer. That other type has a phase of
  its own, so a `stop` of this one cannot touch it.
- After `Timeout` from `set_duty` or `set_duties` some or none of the new duties count, and the lock can still be set, which
  keeps the old ones. The next call of either begins with the lock and clears it at the end.
- After `Timeout` from `stop` the pads are at idle, so a handler that only wants the power off can ignore it.

### Timing budget

| Quantity | Value | Source | Used in |
| --- | --- | --- | --- |
| A written register arrives | up to 6 timer clocks and 3 bus clocks: 0.19 µs at 48 MHz, 1.1 µs at 8 MHz. The prescaler is not in the formula. The self-test records the longest wait at the prescalers 1 and 1024 | DS 14.3.2.7 | each wait |
| Critical section of `stop`, and of step 7 of `start` | no wait, only writes to the pads and to one register | [Start, update and stop](#start-update-and-stop) | interrupt latency of the image |
| From an interrupt to the pad at idle, with `stop` first in its handler | the interrupt latency, with the longest critical section of the image. This driver's longest is that of `set_duty` and `set_duties`. The self-test measures it and fails at 50 µs. Its waits alone take up to 0.6 µs at 48 MHz and 3.4 µs at 8 MHz, and 3 ms for a timer without a clock | the rows around this one, and [Evidence](#evidence) | limit switch, fault input |
| Critical section of `set_duty` and `set_duties` | their instructions and up to three such waits: an unlock before, the lock, and the values, which go in parallel. An earlier value of a channel arrives during the wait for the lock | as above, and DS 14.3.2.2 | interrupt latency of the image |
| Bound of each wait | 1 ms, and one more look after it has expired | as infrared; `time.Timeout` works with interrupts masked | `Timeout`. Only a timer without a clock gets there |
| From the end of `set_duty` to the pad | up to one period and 9 clocks | DS 31.6.2.6, 14.3.2.7 | servo and motor loops |
| From the end of `start` to the first pulse | up to one period and 9 clocks | step 7 of `start`, DS 14.3.2.7 | a servo waits 20 ms |

### Errata

| Item | Revisions | What the driver does |
| --- | --- | --- |
| 1.13.2 PA07 is low during start-up | A to D | nothing can be done; [Pads](#pads) names A3 |
| 1.16.1 `WAVE` and the protection | A to D | the protection of the TCCs stays open, and no code depends on an error from it |
| 1.16.7 `SYNCBUSY` bits stay 1 after a standby | A to D | the hold keeps a running timer out of it. A standby before `start` can still leave bits set, so the reset waits only for `SWRST` and `ENABLE`, which the item does not name |
| 1.16.9 `RUNSTDBY` | A to D | not used |
| 1.16.18 no TCC0 on PA16 and PA17 | A | compile error |
| 1.16.20 `PATTB` does not reach `PATT` | H | no patterns |
| 1.16.21 `LUPD` does not lock `PER` when counting down | all | counts up, and does not write `PERB` |
| 1.16.8, 1.16.17 retrigger | A to D; all but H | no dual slope, dithering or retrigger |
| 1.16.22, 1.16.23, 1.17.1 to 1.17.3 events and DMA of the timers | differ | no events, no DMA and no TC |

No item affects the copy from `CCB` to `CC` when counting up with the lock.

The lock has a side effect that is no erratum: it can raise the Update Fault, `STATUS.UFS`, which makes the outputs
tri-state as `DRVCTRL` is set here (DS 31.8.13, 31.8.7). That takes a change of the ramp index or of the counting
direction while the lock is set, in RAMP2, RAMP2A or DSBOTH (DS 31.6.3.6). This driver uses RAMP1 and counts up. The
self-test reads the bit after its checks of the lock, and it has to be 0.

### Standby

Generator 0 stops in standby, and a timer that stops leaves its pad at the level of that moment: a motor could stay
on. So `start` takes a hold and `stop` returns it, also at duty 0, as a rule that depends on the duty would be a
surprise. The hold has a kind of its own, `pwm`. With it `power.sleep` makes an Idle of a standby, and `Slept.held_by`
names the PWM, which the kind `application` would not. An application that wants to sleep calls `stop` first, and the
pads keep their idle level, as they are GPIO outputs.

A PWM in standby would need a slow oscillator, a generator of its own and `RUNSTDBY`, which ER 1.16.9 affects on
revisions A to D. It is not part of this.

## Ownership against other drivers

| Driver | Shares | Result |
| --- | --- | --- |
| Infrared transmitter | TCC0 and TCC1, from its `init` to its `deinit` | the second of the two gets `Busy`. A PWM on the red LED runs beside it |
| Infrared receiver | the clock channel of TC3 with TCC2 | both on generator 0 |
| Audio output, microphone | nothing. TC5 paces the DAC, and the I2S has its own clock | independent |
| ADC, touch, SERCOM, USB, RTC, watchdog | nothing but pads | independent |
| Application code on TC3 | its clock channel, which is also that of TCC2 | has to use generator 0, as the infrared design says |
| Application code on TC4 | nothing. Its clock channel is that of TC5, which paces the audio output | independent |

The conflict with infrared cannot be a compile error: each is a type of its own, and neither sees whether the image
uses the other. An application may also use them in turn, with `deinit` and `stop` between. The claim is one owner
per TCC, with none of the time sharing of `sercom.zig`, because no user gives a TCC back by itself. Infrared claims
both timers in one call, and gets both or neither.

The infrared envelope needs no TCC. If A2 and A3 are ever wanted together with the transmitter, the envelope can
move to TC4, whose overflow is a trigger for the DMAC as well (the erratum 1.17.3 is about its compare match).

## Consumers

| Consumer | How it uses the driver |
| --- | --- |
| Servo on A1, A2 or A3 | `rate(50)`, `ticks_for_us` of 1,000 to 2,000, `set_duty`. A new position never makes a short or a double pulse. Duty 0 lets the servo go limp |
| LED dimmed by one pin, the red one on channel 1 of TCC2 | `rate(1_000)`, `set_duty(1, period_ticks × level / 255)`. Level 0 is dark and level 255 has no gap. An LED between supply and pin has `inverted` and `idle_high` |
| Several pins of one timer: A2 and A3, or the four channels of TCC0 for a color LED | one `Pwm` with a pad on several channels, one rate. `set_duties` changes a color in one period. A second `Pwm` on the same timer gets `Busy` |
| H bridge with two inputs, on A2 and A3, the channels 0 and 1 of TCC1 | `set_duties(.{ ticks, 0 })` forward, `.{ 0, ticks }` back, `.{ 0, 0 }` coasts and both at `period_ticks` brakes, for a driver chip that reads its inputs so. The lock keeps an old and a new duty from overlapping at a change of direction. `stop` is the off state: both pads are low, and the bridge coasts |
| Limit switch or fault output of that bridge, in an interrupt handler | the handler calls `stop`. Both pads are low before it waits for anything while the PWM runs or starts, and also if it returns `Timeout`. The foreground learns of it from its next `set_duties`, which returns `WrongMode`, or from `start`, which returns `Stopped`. It starts again when the application says so. After `start` the application reads the switch once, as a `stop` before `start` is not remembered. `set_duties(.{ 0, 0 })` in the handler is the soft way: the running pulse ends first |
| H bridge with direction and enable | one output, and a GPIO for the direction. `stop` takes the enable away, from a handler too |
| Bare half bridge, a complementary pair with dead time | not served. Only TCC0 has it (`WEXCTRL.DTIEN`, on the outputs x and x + 4), with dead times up to 255 timer clocks, 5.3 µs at 48 MHz. The Circuit Playground Express brings out no such pair. It would be a field of `Output` for the second pad, written in step 3 |

## Names, units and a common interface

What the HALs of this tree have:

| HAL | Rate given as | Duty | New duty counts | At rest |
| --- | --- | --- | --- | --- |
| EFR32 `Timer.configure_pwm`, `start_pwm`, `set_duty` | Hz; returns `period_ticks` and `hz()` | ticks, 0 to `period_ticks` | next period | the output's `idle_high` |
| ESP32-S31 LEDC `Group` | Hz and resolution in bits | ticks, 0 to 2^bits | next period | `idle_level` |
| ESP32-C3, C6, H2 LEDC | Hz and resolution | ticks | not said | none |
| ESP32-S31 MCPWM | divider and period in ticks | ticks | next period | `idle_level` |
| ESP32-C6, H2 MCPWM | divider and period in ticks | ticks, but not 0 and not the whole period | no update without a new configuration | none |
| CH32V `Timer` | ticks, or Hz with the resolution | ticks (`set_compare`) | next period | none. `stop` halts the counter |
| RP2xxx `pwm` | wrap and divider | ticks (`set_level`) | next period | none |
| nRF5x `pwm` | prescaler and `countertop` | percent or raw words, by DMA | next step of the sequence | `idle` per output |
| STM32 `timer_v1`, ATtiny | ticks | ticks | not said | none |
| ATmega | no PWM driver | | | |

The SAMD21 takes the interface of the EFR32, which is the closest in hardware and the most complete. These are the same
in both, so that code for a running PWM can be written once:

- `Output` with `pin`, `inverted` and `idle_high`, and an array of optional outputs indexed by the timer's channel. Its
  length is the number of channels, which is the hardware's: 3 there, 4 or 2 here.
- Duties as an array indexed by channel, 0 for a channel without an output, in ticks from 0 to `period_ticks`.
- `set_duty(comptime channel, ticks)`, which counts from the next period, and does not compile for a channel without an
  output.
- A request in Hz that is never exceeded, and a `PwmRate` inside the driver's type with `period_ticks` and `hz()`, which
  rounds down.
- `stop` to the idle level, which can be called again after a `Timeout`.
- The errors `Timeout`, `InvalidRate`, `InvalidDuty`, `Busy`, and `WrongMode` for a call in the wrong phase.

What is left differs for a reason:

| | EFR32 | SAMD21 | Why |
| --- | --- | --- | --- |
| State | in an instance, `self` in each call | in the type | a handler has no argument, and `hal.dac_audio` and `hal.infrared` of this port do it so. |
| Deadline | an argument of each call | none | the drivers of this port have their own bounds, and a deadline in the past would keep a handler's `stop` from finishing |
| Rate | the result of `configure_pwm` | a function `rate` of its own, before `start` | a duty in ticks can only be computed from `period_ticks`, and a constant rate that the timer cannot make becomes a compile error |
| Starting | `configure_pwm`, then `start_pwm` | `start` | the phase between the two has no consumer |
| First period | carries the first duties | up to one period without a pulse, then the first duties | the first pulse has to begin after the pads are the timer's, and in all channels together. The lock gives both. The EFR32 sets the pads and the first output level while its counter stands still |
| Rate type | `counter`, with `source_hz` and any divisor from 1 to 1024 | `prescaler`, one of eight | the TCC has only these eight, and its clock is a constant of the image |
| `ticks_for_us` | none | in `PwmRate` | a servo needs it. It can be added there |
| `set_duties` | none | several channels in one period | two inputs of a bridge need it, and the TCC has a lock |
| `stop` | returns `?Compare`; stops the timer, then moves the pads | returns nothing; moves the pads first | there is no compare mode here, and a stop from a handler must not wait before the pads are off |
| `deinit` | closes the clock | none | `stop` resets the timer and releases it. The clock channel is shared with another timer and stays on |
| Who has the timer | checked at compile time, from claims that the application lists | claimed by `start`, `Busy` | this port has no such list, and infrared and PWM can take turns |
| More errors | `InvalidCompare` | `Stopped`, `ChannelInUse`, `ChannelLocked` | no compare mode here; a `stop` can interrupt `start`; the clock channel is shared |

**No interface in `drivers/src/base` now.** No portable driver in `drivers/` takes a PWM output. The users are
examples and each is written for one HAL, so an interface would have nobody to call it and nothing to test it. The
traces above show what a servo or backlight driver would need: `period_ticks`, the length of a tick, and
`set_duty(ticks)` that counts from the next period. The EFR32, the ESP32-S31, the CH32V and the RP2xxx have that
under some name, and a [host test](#evidence) keeps it the same on the EFR32 and here. The first portable driver that
needs it should bring the interface, with a trace of its own calls.

## Prior art

- [EFR32 peripherals](efr32mg24-peripherals.md): the smallest prescaler that fits, room in the compare register for
  a full duty, and pads that stay in the GPIO until the timer's output is at rest. Reused as they are.
- [SAMD21 infrared](samd21-infrared.md): the reset of a TCC, bounded waits, the pad's way between GPIO and TCC0, and a
  state machine over an `Io` for host tests. The first two are in `control_timers.zig`. Its DMA is not needed: a duty
  changes far more rarely than once per period.
- `port/microchip/samd21/src/hal/sercom.zig`: a claim at run time for blocks that several drivers can use.
- [ESP32-S31 peripherals](esp32-s31-peripherals.md): update without a wait, callable from a handler.
- CircuitPython `pwmio` for the SAMD21 (MIT): TC and TCC, buffered duty under the lock. It accepts that a full duty
  leaves one tick, writes the duty of a TC unbuffered, and waits without a bound. Those are the cases that this
  design excludes.
- `atsamd-hal` `pwm` (MIT or Apache-2.0): ticks as units, and a type per timer. It writes `CC` directly, so a new
  duty can spoil the running period.
- Arduino core for the SAMD21 (LGPL, read for its behavior only): the same pads for the same timers on this board. Its
  Servo library makes the pulses with interrupts of TC4 on any pin, so they vary with the latency of the handlers.

## Shared patterns

- [SAMD21 startup, clocks and time base](samd21.md): generator 0, clock channels, `time.Timeout`.
- [SAMD21 infrared](samd21-infrared.md#timers-of-this-port): who has each timer of the port.
- [Low power](samd21-low-power.md#holds): what a hold is. That of this driver goes from `start` to `stop`.

## Evidence

**On the host** (`pwm_tests.zig`, where nothing else is named):

- `rate` over all prescalers, at 8 and 48 MHz and both widths: the limits, rounding, never above the request, the most
  steps. `ticks_for_us` at its ends.
- `start` with a hand-built rate of 0, 1, 2, `2^bits - 1` and `2^bits` ticks on both widths: `InvalidRate` for all but
  the third and the fourth, before any access and without a claim.
- The pad lookup against the generated register definition, both ways, and the reason for each refused pad. The test
  step of the port also builds a program for each compile error of [Pads](#pads), one with another timer's rate and one
  with `set_duty` for a channel without an output, and expects the error.
- `Driver` on a model of a TCC that has a synchronization per register, each of another length, drops writes to a busy
  one and counts them, copies `CCB` at the end of a period unless locked, loses a `CCB` that arrives there,
  and can end a period between any two accesses. For each position of that end: every pulse of the pad is one of the
  asked widths, and two channels never mix old and new duties.
- Every cell of the entry point table, called as the foreground and as a handler. For `starting` and `stopping` the
  model makes the call from inside the call that owns the phase.
- `stop` from a handler between any two accesses of `start`, `stop`, `set_duty` and `set_duties` that no critical
  section covers, and the same with `start` and `set_duties` in the handler. It begins with a first `start`, with the
  pads once as inputs and once as outputs at the opposite level. The pads are at idle when the handler's `stop` returns,
  unless it came before step 1 or after an error before step 4: then they are as they were. No pulse comes after it, the
  interrupted call returns what [the table](#calls-from-a-handler) says, claim and hold are free at the end, and the
  next `start` works.
- A timeout at each wait; claim, hold and pads after each error. No wait inside the critical sections of `stop` and of
  step 7 of `start`.
- The edges of the pad in `start` and `stop`, for each of the four combinations of `inverted` and `idle_high`.
- Infrared and PWM claim against each other in both orders, and infrared claims both timers or none
  (`control_timers.zig`, `infrared_tests.zig`).
- One generic servo routine, `examples/shared/servo_pulse.zig`, for the drivers of two HALs. It takes the driver's type
  and uses only `PwmRate`, `period_ticks` and `set_duty(channel, ticks)`. What differs, the instance before and the
  deadline after the arguments, comes as two tuples for `@call`. The tests of this port run it over the model. Those of
  the EFR32 port run it with `hal.timer.Timer` on the registers of its model.

**On a bare Circuit Playground Express, over USB, without wires** (`pwm_self_test`, started and read from the
console as the other self-tests). The input buffer of a pad works while a
peripheral drives it, and `PORT.IN` then has the level at the pin (DS 23.8.13). `ir_self_test` already measures the
carrier of TCC0 on PA23 so. The test masks interrupts and samples `IN` in a loop of equal steps against SysTick. The
longest masked section samples a little more than two periods of the slowest rate, 210 ms, so it stays below the 262 ms
of a SysTick period and the time base loses nothing. A longer check has several of them. `start` has turned the input
buffers on. The test covers the red LED (TCC2) and A1, A2 and A3 (TCC0, TCC1), with nothing connected to these pads:

| Check | Proves |
| --- | --- |
| `stop` with each prescaler on each timer | no write to the protected prescaler, which would be a hard fault |
| length and high time of each period at 50 Hz, 1 kHz and 20 kHz, several duties | pad table, prescaler, `PER`, `CC` |
| duty 0 and `period_ticks`: no edge over many periods | the two ends |
| at 10 Hz on each timer, with a tick of 5.3 µs, much longer than a step of the loop: duties 0, 1, `period_ticks - 1` and `period_ticks` | the ends to one tick, and that a match at the last tick makes a gap |
| `set_duty` at each of many positions in a period, up to its last clocks: every pulse has the old or the new width, in that order | whole pulses, buffer |
| `set_duties` on A2 and A3 in the same way. Both pins are bits of one read of `IN`. `STATUS.UFS` is 0 afterwards | the lock, no Update Fault |
| `set_duty` twice in a row, with the calls at every cycle around the end of a period, many times each | that a write which meets the end is not lost |
| `set_duty` and `set_duties` from a handler that interrupts the foreground's calls | critical sections |
| the longest time that `set_duty` and `set_duties` take, with all channels in use | the critical sections in the timing budget. The check fails at 50 µs, a period at 20 kHz, and the record has the times |
| the longest wait for `SYNCBUSY` at the prescalers 1 and 1024, the second at 2 Hz on TCC2 | that the prescaler does not lengthen the critical sections |
| the pad during `start` with `inverted` equal to `idle_high`, both ways: no edge until the first pulse, which is whole | handover |
| the same with the two different, both ways: one edge from idle to inactive, then none until the first pulse | handover |
| `stop` in the middle of a pulse and between two, in all four ways: the idle level at the next read, and no edge after it | pads before timer |
| an interrupt of TC4, at changing moments, whose handler calls `stop` during the foreground's `set_duties` on A2 and A3, and during `start`: both pads at idle at the first read after `stop`, no edge over the next two periods, `WrongMode` or `Stopped` for the foreground, and then a `start` that works | stop from a handler |
| infrared `init` during a PWM on A1 or A2, and the reverse: `Busy`, and the owner's signal goes on. An infrared loopback with the red LED at half: both work | claims |
| `power.sleep` for a standby during a PWM becomes an Idle and names `pwm`. The number of periods over it, from the timer's overflow flag polled before and after a sleep shorter than a period, shows that the timer went on. After `stop` it enters standby, and the next `start` works | hold, ER 1.16.7 |

The record has the silicon revision from the DSU, as the errata table needs it to say what was tested. A revision
that no board has stays unproven.

While `start` runs, an interrupt of TC4 looks at the pad every 5 µs, because the foreground is in the call. The critical
section of step 7 holds it off, so an edge that comes and goes within that section can escape the test.

What does not work as a measurement on the same pad: an external interrupt or a capture by a timer, since both need
the pad's one multiplexer for themselves, and an event of the TCC shows the timer and not the pad. The ADC wants
function B to turn the digital part off (DS 23.5.9, Table 7-1), so a reading beside a driving timer is not
documented.

**The panic path:** `pwm_self_test` panics once while the PWM runs, with the panic handler of `servo.zig`. After the
reset its record says that the pads read idle after the handler's `stop`.

**Not provable without a wire or a scope:** the rate itself, since SysTick has the same clock; edges closer than one
step of the loop, so spikes of a few clocks can escape it; rise times and levels under load; a real servo or motor.
The low level of A3 during start-up comes before any code runs. A dimmed red LED can be seen, but the test does not
need that.

**What the data sheet leaves open, and the chip has answered** (revision D, all three timers):

- DS 31.6.2.5.5 gives no result for `CC` above `PER`. There is then no match, and so no inactive edge: at duty
  `period_ticks` the pad stays high over whole periods, in the 10 Hz line of the table. The model takes that as given.
- DS 31.6.2.6 does not say what becomes of a `CCB` that is written in the clock in which a period ends. It is lost,
  whether an earlier duty waits or not (without one, tried on TCC1 only). Under `LUPD` it is not lost.
- A write that changes the prescaler of a running timer is a hard fault, also if the same write takes `ENABLE` away.
  DS 11.7 says so of protected registers in general, and DS 31.6.2.1 calls the prescaler protected.

## Decisions

- **A panic leaves the pulses running,** and the HAL does nothing about it. A motor keeps its last duty until a reset,
  which without a watchdog can be never. So the application's panic handler calls `stop`, and anything that moves
  runs with a watchdog. The example `servo.zig` does both. A stop in the port's own panic path would cost a hook in
  every image.
- **No PWM on A6 and A7.** Both hang on TC4 alone. It would need one interrupt per period for whole pulses and code of
  its own ([the modes](#why-the-tccs-only)). A project that needs more pads than A1 to A3 can reopen this.
- **No dead time for bare half bridges,** until there is a board that brings out a pair to test it on.
- **The infrared envelope stays where it is,** so PWM on A2 and A3 does not run beside the transmitter. `Busy` is a
  clear answer, and TC4 stays free for applications.
