# nRF52840 PWM audio, addressable LEDs and capacitive touch

Covers: port/nordic/nrf5x/src/hal/pwm_audio.zig, port/nordic/nrf5x/src/hal/ws2812.zig, port/nordic/nrf5x/src/hal/touch.zig, port/nordic/nrf5x/src/hal/pwm.zig, port/nordic/nrf5x/src/hal/timer.zig, port/nordic/nrf5x/src/hal/gpiote.zig, port/nordic/nrf5x/src/hal/gpio.zig, port/nordic/nrf5x/src/hal/ppi.zig, drivers/src/audio/sample_queue.zig, drivers/src/input/touch_pad.zig

## Purpose

Three small drivers a board with a speaker, a WS2812 chain and bare touch pads needs, each with
the timing left to hardware: continuous PCM playback through PWM, WS2812 output through one PWM
sequence, and touch sensing by timing the discharge of a pad through its pull-down. The parts
that are not nRF-specific (the sample queue and its behavior when it runs dry, and the touch
decision) live in `drivers/`, so a board with a DAC or another timer reuses them.

It does not decode audio files, mix, or play animations, and it does not detect touch while the
chip sleeps.

Citations are to the nRF52840 Product Specification (PS), PWM and GPIOTE chapters, by heading.

## Code map

- `drivers/src/audio/sample_queue.zig:SampleQueue(capacity)`: single-producer, single-consumer
  queue of `i16`. `take(out)` fills any number of samples, fading when the queue runs dry, and
  knows nothing of the output format, so a DAC's DMA interrupt can use it. Pure, host-tested.
- `port/nordic/nrf5x/src/hal/pwm_audio.zig:Output(options)`: `init`, `start`, `write`, `flush`,
  `stop`, `status`, `interrupt`, `deinit`.
- `port/nordic/nrf5x/src/hal/ws2812.zig:Ws2812(options)`: `init`, `write([]const Color)`,
  `flush`, `deinit`, with `drivers.led.Color`.
- `port/nordic/nrf5x/src/hal/touch.zig:Sensor(options)`: `init`, `measure(pin, timeout)`. There
  is no `deinit`: between measurements the timer and both channels are off.
- `drivers/src/input/touch_pad.zig:TouchPad`: raw readings to pressed, held and released. Pure,
  host-tested.
- `port/nordic/nrf5x/src/hal/pwm.zig:Pwm.set_interrupt`, `Pwm.event_latched` (looks without
  clearing), `Pwm.replace_words`, `Pwm.set_shortcuts` and `Pwm.restart`: what the audio interrupt
  needs. `pwm.Wait` bounds a polling loop and `Pwm.wait_stopped` waits for `STOPPED` with it. What
  touch needs: `hal/timer.zig:Timer.capture_endpoint`, `Timer.stop_endpoint`, `Timer.shutdown`,
  `Timer.quiesce` (stops the timer and drops the shortcuts and interrupts of an earlier user),
  `Timer.captured` (reads a capture register without triggering it),
  `hal/gpiote.zig:Channel.enabled` and `Channel.check_pin`, and `hal/gpio.zig:Pin.config_register`
  (to switch the pull off with one write).

## Invariants

- One driver owns one PWM instance from `init` to `deinit`, and the touch sensor its timer, PPI
  channel and GPIOTE channel from `init` on. The caller picks them and guarantees that nobody else
  uses them in that time; the check at `init` only catches a resource that is already active. For
  the touch sensor, what the radio stack of the image uses is a compile error: PPI channels by
  `hal/ppi.zig:Channel.is_reserved`, TIMER0 beside BLE by the `Timer` type, and TIMER3 beside IEEE
  802.15.4.
- EasyDMA buffers are fields of the driver, in RAM, and are written only while no sequence points
  at them or can still be reading them. Audio fills a buffer no
  pointer names and hands it over by one pointer write; how late the interrupt runs changes what is
  heard, never who owns a buffer.
- What is heard, however late the interrupt runs: a delay longer than a buffer is an underrun, and
  while it lasts, and until the `STOP` of the resync takes effect, whole buffers that were already
  played may be heard again. The driver never plays a torn buffer and never plays queued samples
  out of order: each sample taken from the queue is played in order or counted in `dropped`. A
  delay that misses a start is always detected and counted in `resyncs`, and playback then goes on
  in queue order.
- Playback never depends on `REFRESH` or `ENDDELAY`: both are ignored at `LOOPSDONE` (PS PWM,
  "Decoder with EasyDMA"), so using them would shorten one sample of every second buffer.
- A PWM pin idles low (GPIO `OUT` = 0) whenever the instance is stopped. A WS2812 chain or
  amplifier without power is not fed through its input.
- The portable queue uses only atomic loads and stores: every index and counter has one writer, so
  it also works on cores without atomic read-modify-write instructions. On Cortex-M0 and M0+ and on
  RISC-V without the A extension it makes them itself, from aligned word accesses and barriers,
  because the compiler turns atomic accesses into library calls there and not every port provides
  those.
- Audio and WS2812 output run from the crystal oscillator (HFXO): `start` and `write` return
  `ClockNotRunning` when HFCLKSTAT does not show it running. The caller owns it and keeps it on.
- Every wait is bounded. Where the hardware fails to finish, the call returns `Timeout`.
- A bound is never shorter than stated, whatever the resolution of the clock. A clock can step right
  after it was first read, so `pwm.Wait` counts from the first step it sees, and gives up only after
  another look at the hardware. With a coarse clock a failure is reported up to two steps later.

## Design tables

### Audio: format

Each sample becomes `K` words, one per PWM period, interpolated linearly from the previous sample.
`K` and `COUNTERTOP` are chosen at compile time so that the carrier 16 MHz / `COUNTERTOP` is at
least `min_carrier_hz`, by default 62.5 kHz, `K × COUNTERTOP` is as near as possible to 16 MHz /
rate, and among equal errors `COUNTERTOP` is largest (most amplitude steps). The achieved rate is a
declaration; an error above half a percent is a compile error. For 16 kHz this is `K` = 4 and
`COUNTERTOP` = 250, exact, and with a limit of 32 kHz `K` = 2 and `COUNTERTOP` = 500. A word is
mid-scale plus the scaled sample, with falling-edge polarity, clamped to 1 to `COUNTERTOP − 1`.

The carrier itself is above hearing, but a class-D amplifier that gets it without a filter in front
hisses as long as it is on, also during silence (Evidence). The likely reason is that the amplifier
mixes the carrier with its own oscillator; that has not been tested.
What helps is a high level, but below the one where the amplifier distorts (Evidence), muting the amplifier when nothing plays, a carrier chosen for
the amplifier with `min_carrier_hz`, and for tones alone no carrier at all: a 50% PWM at the
frequency of the note through `hal/pwm.zig`, as Adafruit's Arduino `playTone` does.

### Audio: phases

| Phase | Hardware | Entered by | Left by | Owner of the transition |
| --- | --- | --- | --- | --- |
| `off` | instance stopped, pin low, amplifier muted unless muting it failed | `init`, `stop` | `start` | foreground |
| `playing` | sequences 0 and 1 alternate, `LOOP` = 1 with `LOOPSDONE_SEQSTART0`; interrupts on both `SEQSTARTED` | `start`, `STOPPED` in `resyncing` | `stop`; a missed start | `stop` wins: it disables the interrupt first |
| `resyncing` | `STOP` requested after a missed start; interrupt on `STOPPED` only | ISR | `STOPPED`, back to `playing`; `stop` | ISR, or `stop` as above |
| `stopping` | interrupt off, `STOP` requested, waiting for `STOPPED` | `stop` | `STOPPED`, to `off`; on `Timeout` stays here and `stop` can be called again | foreground |

- `start` requires the crystal clock (timing budget). It primes one buffer of each slot with
  mid-scale silence, starts sequence 0 and enables the interrupt. While the output settles for the
  caller's time (the coupling capacitor charging to mid-scale) refills are silence too. Then it
  unmutes and sets `released`, and only from then on does the ISR take from the queue, so nothing
  queued before `start` is lost.
- Muting is a `Digital_IO` with its active level, or null. If unmuting fails, `start` stops the
  instance as `stop` does and returns the error. `stop` mutes first and stops the instance even if
  muting fails; then it returns that error, and the amplifier's state is unknown. In both, a
  `STOPPED` that does not come leaves `stopping`, not `off`.

### Audio: ownership

| Field | Written by | Read by | Guard |
| --- | --- | --- | --- |
| queue head | foreground (`write`) | ISR | atomic, release after the samples |
| queue tail | ISR | foreground | atomic, release after the copy |
| the buffer of a slot its pointer does not name | the ISR; foreground before `start` | nobody | the hand-over below |
| `SEQ[n].PTR` | the ISR, one word; foreground before `start` | EasyDMA, at `SEQSTART[n]` | taken whole or not at all |
| `next` slot, fade state, previous sample | ISR | ISR | none; foreground only in `off` |
| `released` | foreground | ISR | atomic |
| `underruns`, `resyncs` counters | ISR | foreground | atomic |
| `dropped`, starts seen | ISR | foreground | atomic |
| `playing` or `resyncing` | ISR; foreground in `off` | ISR | none; the foreground reads it only in `stop`, after disabling the interrupt |

### Audio: hand-over

Each slot has two buffers. Its pointer always names one and the ISR fills the other. Starts must
alternate, so the ISR knows which event comes `next`. On `SEQSTARTED[n]`, with `m` = `1−n`, slot
`m` has just finished and will start again after one buffer. The ISR:

1. clears the event, and `SEQEND[m]`, which slot `m` raised when it ended just now. Its next one
   then tells the next hand-over whether that was late. `SEQEND[n]` was cleared by the hand-over
   before and is not cleared here: if it is latched, slot `n` has already ended;
2. fills the buffer of slot `m` that `SEQ[m].PTR` does not name;
3. a barrier, so that the samples are in memory before the pointer can be seen, then writes
   `SEQ[m].PTR`, one word;
4. looks at `SEQEND[n]`, which latches when slot `n` applies its last word. If it is clear, the new
   pointer was in place in time. This assumes that EasyDMA reads the pointer of slot `m` no earlier
   than `SEQEND[n]`. The PS says that `SEQSTART[m]` takes the pointer into account (PS PWM,
   "When to safely update PWM registers"), and here `LOOP` or a shortcut triggers that task when
   slot `n` is done, but it does not give the time between the two.

The first `SEQSTARTED[0]` after sequence 0 is started, by `start` or by a resync, is only cleared:
slot 1 has not played its first buffer yet. `next` is then slot 1. If slot 1 has started as well by
then, its event stays latched for the next pass, and step 4 of that pass tells whether it is late.

If at any other entry the event is not `next` alone, or in step 4 `SEQEND[n]` is latched, the ISR
was too late, or too close to be sure. It does not work out what the hardware played. It goes to
`resyncing`: shortcuts off, `STOP`, count one `resync`, and count as `dropped` the samples that step
2 took from the queue, whether or not some of them are still heard before the stop. A miss found at
entry loses nothing: slot `n` has played its buffer to the end and slot `m` repeats an old one. On
`STOPPED`, when EasyDMA uses nothing, the ISR fills one buffer of each slot in order, from the
queue, or with silence while `released` is false, restores the shortcuts that the stop cleared, and
starts sequence 0 again. Order is kept.

No buffer is written while EasyDMA can read it, however late the ISR runs: it writes only a buffer
no pointer names, and leaves that path at the first sign that a start was missed.

### Audio: events × phases

| Event | `off` | `playing` | `resyncing` | `stopping` | Cleared |
| --- | --- | --- | --- | --- | --- |
| `SEQSTARTED[next]` alone | impossible: disabled | the hand-over | its interrupt is off; ignored | ignored | step 1 |
| `SEQSTARTED` of the other slot, or both | impossible | to `resyncing` | ignored | ignored | before the restart |
| `STOPPED` | impossible | impossible: no stop shortcut | refill, clear every event, restart | polled by `stop` | before `STOP` is triggered |
| any event latched while `stop` disables the interrupt | n/a | the NVIC pending bit is cleared after `STOPPED` | same; `stop`, now alone, reads the phase, and here `STOP` is already requested, so it neither triggers it again nor clears `STOPPED`, and only waits | n/a | `stop`; `start` clears every event |
| queue empty during a refill | n/a | remaining samples fade from the last value to zero; count one `underrun` for the buffer | same | n/a | n/a |

### Audio: entry points × phases

The foreground does not see `resyncing`: every call treats it as `playing`.

| Call | `off` | `playing` | `stopping` |
| --- | --- | --- | --- |
| `write(samples) usize` | run: queues ahead of `start` | run: returns how many fitted, never waits | returns 0 |
| `flush(timeout)` | returns at once if nothing is queued, else `NotPlaying` | run: waits until the queue is empty and the buffer that holds the last sample has ended. `SamplesDropped` if `dropped` has changed since `start` or the last `flush` that ended without `Timeout` | `NotPlaying` |
| `start` | run | `Busy` | `Busy` |
| `stop` | only mutes again, in case that failed before | run: also drops what is queued | run: waits again |
| `status` | run | run | run |
| `interrupt` | returns | run | returns |
| `deinit` | run | `Busy` | `Busy` |

### WS2812

One PWM period is one bit, in 62.5 ns ticks. Data words are falling-edge polarity (bit 15 set), so
the compare value is the high time. The parts sold under the name disagree: no multiple of 62.5 ns
meets both the original maximum and the V5 minimum for T1L. The caller therefore names the part,
with no default:

| `part` | `COUNTERTOP` | 0: high, low (µs) | 1: high, low (µs) | Limits: T0H, T0L, T1H, T1L (µs) |
| --- | --- | --- | --- | --- |
| `.ws2812b` | 20 | 6: 0.375, 0.875 | 13: 0.8125, 0.4375 | 0.25–0.55, 0.70–1.00, 0.65–0.95, 0.30–0.60 |
| `.ws2812b_v5` | 20 | 5: 0.3125, 0.9375 | 10: 0.625, 0.625 | 0.22–0.38, 0.58–1.00, 0.58–1.00, 0.58–1.00 |
| `.sk6812` | 20 | 5: 0.3125, 0.9375 | 10: 0.625, 0.625 | 0.15–0.45, 0.75–1.05, 0.45–0.75, 0.45–0.75 |

Each row keeps the largest distance from its part's limits that whole ticks allow: 125 ns for
`.ws2812b`, 45 ns for `.ws2812b_v5` and 112.5 ns for `.sk6812`. The crystal's tens of ppm move a bit
time by less than 0.1 ns, so what is left is for the edges of the signal and the LED's own clock.

The limits are from the "Data transfer time" tables of these datasheets:

- `.ws2812b`: Worldsemi WS2812B, typical times ± 150 ns, latch above 50 µs.
- `.ws2812b_v5`: Worldsemi WS2812B, "Ver. No.: V5" (V5.0 of 2019-03-23 in its modification record),
  page 3, latch above 280 µs. Read from a
  [distributor's copy](https://cdn.eicom.ru/media/PDF/WS2812B-V5.pdf); a
  [second one](https://learn.watterott.com/kb/ws281x/WS2812B-v5.pdf), for the V5/W, has the same
  times.
- `.sk6812`: Opsco SK6812MINI, Rev. 01 (2015-07-22), section 10, typical times ± 150 ns, latch above
  80 µs.

The sequence ends with words of 8000h (falling-edge polarity, zero compare: low for the period)
that last at least 300 µs, more than any of these parts needs to latch (the V5 asks for more than
280 µs). The latch time is thus made
by the hardware and does not depend on the resolution of a clock. `SEQEND0_STOP` then stops the
instance with the pin low. A PWM sequence has no gaps between bytes, which the SPI-based
`drivers.led.WS2812` depends on the bus for, and needs no clock pin.

The chain has to accept the chip's logic level: an original WS2812B needs 0.7 × its supply on its
input, so a 5 V chain needs a level shifter, and one powered from 3.3 V does not.

| Phase | Entered by | Left by | `write` | `flush` | `deinit` |
| --- | --- | --- | --- | --- | --- |
| `idle`: stopped, chain latched | `init`, `STOPPED` | `write` | encode, start, return | no-op | run |
| `sending`: EasyDMA owns the buffer until `STOPPED` | `write` | `STOPPED` polled by the next call | waits for `idle`, then runs | waits for `idle` | waits for `idle` |

Everything runs in the foreground and no interrupt is used; `STOPPED` is polled and cleared before
each start. A wait is `Timeout` when twice the length of the longest sequence the driver was built
for plus 1 ms have passed since the wait began, on a clock of any resolution. More colors than the
driver was built for is `error.TooManyLeds`.

### Touch

A pad has a resistor to ground (1 MΩ on the boards this was written for). Every time in `measure`
is taken from its own 16 MHz, 32-bit timer, so the resolution of the system clock does not matter.
`CC0` holds the release, `CC1` the edge, and `CC2` is for software reads of the counter.

`init` takes the timer over: it stops it, clears its shortcuts and interrupts, which an earlier user
may have left, and sets mode, width and prescaler.

1. Check that no GPIOTE channel holds the pad. Turn off an internal pull that an earlier user left
   on the pad. Start the timer. It is not cleared: the PS guarantees `CLEAR` only once
   the timer is started, so the count starts anywhere, can wrap, and only differences of counts are
   used.
2. Drive the pad high, input buffer connected. Capture `CC2` until it changes, which shows that the
   timer counts and captures. Then capture `CC1`: this count is the marker for "no edge yet". The
   PPI channel is still off, so nothing else writes it. Hold the pad high for the charge time
   (10 µs) from there. This charges a touched pad too, whatever its capacitance, so the pull-up of
   the next step only has to hold the level.
3. Turn on the internal pull-up, then make the pin an input. Against 1 MΩ the pull-up keeps the pad
   within a few percent of the supply. Configure the GPIOTE channel for a falling edge. Only then
   connect the PPI channel from the GPIOTE event to the capture task of `CC1`, set its fork to the
   timer's stop task (step 7 of the measurement before removed the fork), and enable it: an event
   from the change to event mode finds the channel off. All of this happens while the pad is held
   high, so an interrupt can take any time in between, and the edge detector and the capture are
   ready before the pad can fall.

   The pin must not be driven when event mode takes it over. The PS says only that event mode makes
   it an input whatever `DIR` says (PS GPIOTE, "Tasks and events pin configuration"). Measured on a
   board, a pad that was driven until then fell at another time than one that had been let go
   before, and on one pin it read low several times sooner and gave no event on any channel. With
   the pin made an input first, or held by the pull-up, every pad gave its event each time. Why is
   not known. The PS does not say either that the pull stays on in event mode. The same run shows
   that it does: in event mode a pad with the pull-up on stayed high for longer than its discharge
   takes, and rose when the pull changed from down to up.
4. In a critical section, trigger the capture to `CC0` and switch the pull-up off, with one write
   each and nothing in between. From here the pad discharges through its resistor and hardware does
   the timing. Then look at the pad, still in the critical section. A pad with 1 MΩ needs a
   microsecond or more to fall, so one that is low already was not held by the pull-up.
5. Read `CC1`, with an accessor that triggers no capture, until it is no longer the marker. An edge
   comes after the charge, and the timer takes 268 s to return to a count, so no edge can have the
   marker's count, whichever it is. That is the only sign of an edge: the GPIOTE event is not used,
   since it can be set before the capture has happened, or without one. Give up when a capture to
   `CC2`, taken before the read of `CC1`, is past the timeout: an edge captured later is past it
   too.

   Look at the level of the pad then. If it is low, wait 4 µs, counted from a capture taken after
   the level was read, for an edge that is still on its way to the timer. If none comes, the pad
   fell without an event. That must not pass for a touch, which is what a saturated count looks
   like.
6. The result is `CC1 − CC0`. The captured count decides the timeout, not the moment software
   looked: a count above the timeout is saturated, and one below it is valid even if the foreground
   was held up meanwhile. If `CC1` was never written and the pad is still high, the result is
   saturated. An edge before step 4 stopped the timer, so then `CC1` is not after `CC0`, and the pad
   did not stay high.
7. On every exit after step 1: disable the PPI channel and remove its fork. Make the pad an input,
   because an error can end the measurement while it is still driven, release the GPIOTE channel
   and switch the pull-up off. Stop the timer and trigger its `SHUTDOWN`
   task, since a stopped timer alone keeps drawing current on affected silicon (anomaly 78). If the
   pad now reads low, drive it low; if something still holds it high, or its charge does, leave it
   an input, so that the driver does not fight it.

| Step fails how | Result |
| --- | --- |
| no edge before the timeout, pad still high (held high, or a very large capacitance) | the timeout count, `saturated` = true |
| no edge before the timeout, pad low and no edge within 4 µs more | `error.EdgeMissed` |
| timeout argument zero or above one second | `error.InvalidTimeout`: keeps a measurement far shorter than the 268 s in which the count returns to the marker |
| pad shorted to ground, or with a resistance too low to stay high on the pull-up: it is low right after the release, or its edge came before | `error.PadLow`, without waiting for the timeout |
| a low resistance that the pull-up can just hold high | `error.PadLow` if the pad is low by the look in step 4, else its short discharge time |
| an interrupt before the release | no effect: the pull-up holds the pad |
| an interrupt during the discharge | no effect: capture and stop are in hardware |
| an interrupt between the capture, the release and the look in step 4 | excluded by the critical section |
| a slow edge that makes several events | the first one stops the timer; later captures read the same count |
| GPIOTE or PPI channel already enabled at `init` | `error.Busy`: the driver needs both to itself, and `configure_event` would silently take over the GPIOTE channel |
| pad held by another GPIOTE channel, pin outside the chip | the GPIOTE error, before the pad is driven |
| the timer does not count | `error.Timeout`, after a fixed number of equal reads |

The count is ticks of 62.5 ns. It includes the time between the two writes of step 4 and the time an
edge takes through GPIOTE and PPI to the timer. The detector is relative, so neither is corrected.
A caller adds several measurements to suppress mains pickup.

`TouchPad` keeps a baseline, learned from the first readings. Let `delta` be the reading minus the
baseline. `delta` at or above the press threshold for a set number of consecutive readings is a
press; `delta` below the release threshold, which is positive and smaller, for as many is a release.
The baseline follows upward drift slowly and only while released. It follows downward after the same
number of consecutive readings below it, to the highest of them, so a pad touched during start-up
recovers when the finger leaves. One low reading does not move it: a baseline that is too low would
look like a touch that never ends, and while the pad is pressed nothing raises it. Readings are
unitless: the caller sets both thresholds in raw counts, and the baseline keeps fractional bits, so
drift is followed on a source where a touch moves the reading by only tens of counts as well as on
this one. `update` returns `DebouncedButton.Event` (`idle`, `pressed`, `released`), the last two
once per change, and `is_pressed` answers whether the pad is held.

### Timing budget

| Quantity | Value | Source | Used in |
| --- | --- | --- | --- |
| Refill time before a resync | one buffer: `frames` / rate, 8 ms for 128 at 16 kHz | `SEQSTARTED[n]` to `SEQSTART[1−n]` is sequence `n` | buffer size, documented to the caller |
| Pointer update window | after `SEQSTARTED[n]` of the same slot; used at its next `SEQSTART[n]` | PS PWM, "When to safely update PWM registers" | the ISR |
| `STOP` to `STOPPED` | one PWM period | PS PWM, `TASKS_STOP` | `stop`, bound 1 ms, on a clock of any resolution |
| Sequence 1 longer than one word | always | anomaly 183 (false `SEQEND` with a one-value sequence 1 and `LOOPSDONE` shortcuts) | compile-time check |
| 16 MHz source | HFXO, within tens of ppm. The internal oscillator is less accurate: a clock 8 % fast breaks the V5 T1H and latch limits, and any error shifts the audio rate | PS CLOCK; the limits above | `ClockNotRunning` |
| WS2812 bit and latch times | above | the datasheets named in the table | compare values, trailing words |
| Pull-up that holds the pad | 11 to 16 kΩ, typically 13 kΩ. With the input limits of 0.3 and 0.7 VDD, a pad with more than about 37 kΩ to ground reads high on it and one with less than about 5 kΩ low; in between it depends on the chip | PS GPIO electrical specification | steps 3 and 4, `error.PadLow` |
| Pad discharge | estimate only: 0.36 to 1.2 R·C, so 0.4 to 1.2 µs per pF at 1 MΩ. The input switches somewhere between `VIH` and `VIL`; neither is the switching point | PS GPIO electrical specification | default timeout 1 ms, far above a touched pad; the caller can change it |
| Wait for an edge that is still on its way | 4 µs. The capture came at most about 1 µs after the pin first read low | measured on the board; the PS gives no figure | step 5, `error.EdgeMissed` |

## Prior art

- `port/nordic/nrf5x/src/hal/pwm.zig`: sequences, shortcuts and the stop request are reused; this
  adds interrupt enables, and updating a pointer and restarting without the checks of the first
  start.
- `port/nordic/nrf5x/src/hal/pdm.zig`: the same double-buffer capture, and what a missed hand-over
  does there.
- `drivers/src/led/ws2812.zig`: same `write` shape and latch time over a datagram device.
- nrfx `nrfx_pwm` looped playback and CircuitPython `audiopwmio` on the nRF: two alternating
  sequences, refilled at `SEQEND` by nrfx and at `SEQSTARTED`, as here, by CircuitPython. The latter
  repeats samples with `REFRESH`; interpolated words avoid the ignored `REFRESH` at `LOOPSDONE` and
  lower the sampling images.
- CircuitPython `touchio` times the same discharge by polling the pin, so interrupts stretch the
  result; hardware capture does not have that error.

## Shared patterns

- [Interrupt handling and ISR routing](interrupts.md): the application routes the PWM interrupt to
  `interrupt`.
- [Base driver interfaces](base-interfaces.md): `Digital_IO`, `ClockDevice`.

## Evidence

Host tests, in the file they test unless named. `SampleQueue`: every interleaving of one producer
and one consumer step, wrap, fade, underrun count and discard.

`hal/pwm_audio_test.zig` runs the audio driver against a model of the sequencer that moves on
between any two steps of the interrupt, for as long as a test asks, and fails when a buffer changes
that EasyDMA can read. It covers a delay of any length up to several buffers at every step of the
first hand-overs, the deadline just below and just above the last word and the end of a buffer,
random delays in both contexts, a delay during the muted start-up, `flush` across a resync,
underruns, `stop` in every phase and at every moment of a resync, a `STOP` that never completes,
clocks that step during `flush` and `stop`, a mute that fails, and the choice of format and words.
When EasyDMA reads the pointer of the next slot is an assumption of the model, not a statement of
the PS. The hand-over tests run with both ends of what is plausible: at the end of the last period,
when the slot starts, and together with `SEQEND` of the slot before. A read before `SEQEND` would
break the hand-over. The board did not make one (below).

`hal/ws2812_test.zig` checks that no other timing in whole ticks is farther from a part's datasheet
limits, the words for known colors and the latch, and that the buffer is left alone until `STOPPED`,
on clocks of different resolution and on ones that step while the sequence is sent.

`TouchPad` is tested on two scales, one where a touch adds thousands of counts and one where it
adds tens to a reading of about ten bits: noise, drift both ways, a long hold, a touch during
start-up, a single low reading and saturation.

`hal/touch_test.zig` runs a measurement against a model of the pad, GPIO, GPIOTE, PPI and TIMER, in
which time passes at every register access. It covers the order of the register writes and the state
left behind on every exit, an interrupt of several lengths at every point, an edge around the
timeout, a bouncing edge, an inherited timer, a timer that ignores `CLEAR` while stopped and starts
from any count, so that it wraps at each tick of a measurement in turn, captures that do nothing
until it counts, an internal pull left on the pad, a pad held high or shorted to ground, a pad that
falls on the pull-up at any point before the release or right after it, an edge and an event before
the release, an edge that reaches the timer after the pad already reads low, a pad that falls
without an event, one that falls around the timeout, with its edge on either side of the 4 µs, a
timer that does not count, and channels and pins in use. The model takes from the PS that event mode
overrides `DIR`, and from the measurement in step 3 that a pin still driven at that moment can fall
without an event. How long an edge takes to the timer is a parameter of the model: the PS gives no
figure, and on the board it was at most about 1 µs.

### Hardware

"The board" in this document is an Adafruit Circuit Playground Bluefruit, on USB power. It has a
PAM8301 amplifier with no filter between the pin and its input. The self-test and the
`hardware_probe` example in `examples/nordic/nrf5x` repeat many of these measurements.

- Audio: the board's microphone heard two tones from its speaker. Playback kept its rate, without a
  resync or an underrun, while the NeoPixels, the light sensor and the accelerometer were in use. An
  interrupt that was held back until it missed a start gave one resync, dropped no sample and kept
  the queue order.
- Sound: with the pin held at one level the amplifier is silent, and with a carrier it hisses, at
  carriers from 32 kHz to 1 MHz and at every duty in the range that sound needs. In silence 32 kHz
  and 64 kHz are the same by ear, but while a tone plays the board's microphone hears about half as
  much noise beside it at 32 kHz. A tune at a quarter of full scale is easy to recognize, but the
  hiss is almost as loud. At full scale the volume is comfortable and the hiss minor. As a square
  wave at the frequency of each note the tune is loud and without a hiss.
- Level: the board's microphone compared sine tones from 523 Hz to 1568 Hz at levels up to full
  scale. The noise beside the tone does not follow the level. Up to 1047 Hz the harmonics rise
  sharply from 7/8 of full scale to full scale, and at half scale they are about half as strong as
  the tone. At 1568 Hz they pass the tone well below half scale. Whether the speaker or the
  microphone causes the harmonics at the lower levels is not known.
- Pointer: hand-overs were delayed to end at any moment around the end of the running buffer. After
  every one that step 4 judged to be in time, up to 16 µs before the end, the new buffer was played.
  Every one that ended in the last 12 µs or later was a resync. The old buffer was never played
  after a hand-over judged to be in time.
- LEDs: the board's light sensor saw its ten NeoPixels, driven as `.ws2812b`, light up,
  and a person saw a color wheel move over them smoothly.
- Touch: the hand-over to event mode, as step 3 describes it, on all seven pads. The pads gave
  steady counts, none of them saturated, and `TouchPad` reported no press. A fingertip on a pad
  raised a sum of eight counts more than tenfold. The smallest rise was several times the press
  threshold of the examples, and the other pads moved by less than a fiftieth of it.
- Edge: the capture came at most about 1 µs after the pin first read low.

Not run on hardware: the other two LED parts, a pad held high, and touch on battery power.

## Open questions

- How much smaller the rise of a touched pad is with the board on battery, where the body is not
  coupled to its ground. It decides how far below the rise on USB power a threshold must stay.
- A portable audio output interface: wait for a second implementation, a DAC for example.
