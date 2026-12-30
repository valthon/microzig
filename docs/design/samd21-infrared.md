# SAMD21 infrared

Covers: port/microchip/samd21/src/hal/infrared.zig, port/microchip/samd21/src/hal/events.zig, drivers/src/ir/nec.zig, examples/microchip/samd21/src/ir_self_test.zig

Citations are those of [`samd21.md`](samd21.md): "DS" is the data sheet DS40001882L, "ER" the silicon
errata DS80000760M, both for device variant A. Times are at the nominal 48 MHz unless said otherwise.

## Purpose

Sends and receives remote-control frames with the infrared LED and the receiver module of the Circuit
Playground Express. The carrier, its envelope and the time stamps of received marks are made by hardware.
The CPU encodes a frame before it is sent and handles one interrupt per received bit. A frame of a few units of
carrier is also the light for the proximity sensor.

The one protocol is NEC: 32 bits, address and command. Repeat frames and other protocols are left out. The
protocol is a portable module without hardware, `drivers/src/ir/nec.zig`.
The port part knows only units, marks and spaces.

## Code map

- `drivers/src/ir/nec.zig`:
  - `Frame{ address: u16, command: u8 }`.
  - `encode(Frame, *[max_units]bool) usize`: one entry per unit of 562.5 µs, true for carrier.
  - `Decoder.feed(mark_us, period_us) ?Frame`, `Decoder.reset`, `Decoder.is_receiving`. `period_us` runs from
    the start of a mark to the start of the next. `is_receiving` is true from a header to the last bit.
- `port/microchip/samd21/src/hal/infrared.zig`:
  - `Transmitter(options)`: `init`, `send([]const bool) error{ Busy, NotReady, Timeout, TooLong }!void`,
    `wait(timeout_us) error{ BusError, NotReady, Timeout }!void`, `stop`, `deinit() error{Busy}!void`. `init` can
    also return `NoChannel` and the errors of `clocks.connect`.
  - `Receiver(options)`: `init`, `poll() ?Frame`, `status`, `interrupt` (the TC3 handler), `deinit`. The
    decoder type is an option, so another protocol needs no change to the port.
  - `Sender(Io, pulse_width)` and `Listener(Io, Decoder, timer_hz)`: their state machines, over one method for
    each step of the hardware, so that host tests run them.

## Timers of this port

| Timer | Owner | Why this one |
| --- | --- | --- |
| SysTick | `hal.time` | keeps every timer free for drivers |
| TCC0 | infrared carrier | the LED's pin PA23 is `TCC0/WO[5]` (DS Table 7-1), and its compare values are buffered |
| TCC1 | infrared envelope | an overflow is all it gives, so any timer would do. It shares TCC0's clock |
| TC3 | infrared receiver | pulse and period capture. A TCC can do it too, but not on revision E (ER 1.16.14) |
| TC4 | the application | its outputs are on PA22, PA23, PB08 and PB09. With TC5 it is the one pair of 32 bits |
| TC5 | audio pacing | left free for the speaker, [`samd21-audio.md`](samd21-audio.md) |
| TCC2 | [PWM](samd21-pwm.md) | the red LED is on `TCC2/WO[1]` (PA17). PWM takes TCC0 or TCC1 instead while infrared has not claimed them |

TC4 with TC5, TCC0 with TCC1, and TCC2 with TC3 share a generic clock channel each (DS 15.8.3). The drivers here
connect all of them to generator 0, so `connect` finds the channel as it wants it whatever the order, and an
application that uses TC4 must use generator 0 as well.

The transmitter claims TCC0 and TCC1 in `hal/control_timers.zig` from `init` to `deinit`, both or neither. `init` returns
`Busy` before it touches anything if one of them belongs to another driver. That file also has the reset of a TCC and
the wait for its synchronization, which every driver of these timers uses ([PWM](samd21-pwm.md)).

## Invariants

- **The LED is dark unless a frame is sent.** PA23 is a GPIO output at 0 outside a frame. The last entry of every
  envelope is a pulse of width 0, and the DMAC writes it, so a late interrupt cannot leave the LED on. Before each
  frame `send` clears the compare value and its buffer, where a frame that was cut off can have left a pulse.
- **The envelope does not depend on the CPU.** One DMA beat per unit writes the width of the pulses. An
  interrupt can be 6 ms late without an effect on the frame.
- **Every pulse is whole**, except for the last one of a frame. TCC0 takes a new width at the end of a period of the
  carrier only. The end of the frame can cut one pulse, since it takes the pin back at once.
- **Capture times come from the timer.** The time at which the interrupt runs changes nothing, as long as it
  runs before the mark that it announces ends. If it comes later the hardware keeps the old values and sets
  `ERR` (DS 30.6.2.7.2), and the frame is dropped. `dropped` counts it once its header was received. The next
  interval can carry the old mark, which cannot make a wrong frame: a bit is judged by its period alone, and a
  header needs mark, period and space to fit.
- **A frame is delivered only if it is complete and its check byte matches.**
- **Transmitter and receiver each hold off a standby** from `init` to `deinit`, since their timers and events stop there
  ([low power](samd21-low-power.md#holds)).
- **The image installs the handlers.** Without `hal.dmac.interrupt` or the receiver's `interrupt` it does not
  compile.
- **An idle receiver costs nothing.** There is no interrupt without a mark.

## Transmitter

TCC0 runs in normal PWM: `PER` = 1262 gives 1263 clocks, 38.005 kHz, and a compare value `CC1` of 421 a third of
that as pulse (DS 31.6.2.5.5). A `CC1` of 0 gives no pulse. These numbers and the unit follow from `clocks.main_hz`.
The pin's `PMUX` selects function F, `TCC0/WO[5]`, which carries compare channel 1 (DS Table 31-4), from `init` on.
`PMUXEN` then decides who drives the pin: 1 is the timer, during a frame, 0 the GPIO's constant 0.

TCC1 overflows every 27,000 clocks, one unit. Its overflow triggers an ordinary one-block transfer of
[`hal.dmac`](samd21-dmac.md): one word from the envelope to `TCC0.CCB1`, the buffer of `CC1`, at priority level 0.
At the end of its period TCC0 moves the buffer to `CC1` (DS 31.6.2.6).

    unit       1    2         n   n+1
    TCC1 OVF   |    |    ...  |    |
    TCC0.CCB1  e0   e1       e(n-1) 0       then TCMPL, on_done takes the pin back and stops both timers

`send` copies the units into the driver's own buffer as compare values, so the caller's slice is free when it
returns. The buffer holds the longest NEC frame, 137 units, and the final 0: 552 bytes. The beats are words, the
width of the register. The input buffer of the pin stays on, so the CPU can read the level.

Other ways to switch the carrier, and why they are not used:

- *The pin's multiplexer, by DMA.* The DMAC cannot write to `PORT`: such a beat is a bus error
  ([DMA controller](samd21-dmac.md)).
- *Unbuffered compare values,* those of a TC or `CC1` of TCC0: a change in the middle of a period can cut a
  pulse or miss the match and stretch it.
- *The pattern generator* of TCC0, which can hold an output low: its buffer `PATTB` does not reach `PATT` on
  silicon revisions E and later (ER 1.16.20), and a write to `PATT` itself cuts pulses.
- *The unit timer off and on by software,* or an interrupt per unit: the frame would depend on interrupt delay.

The transmitter's calls look at the DMA channel themselves too, so `wait` works with interrupts masked. It
looks once more after its time-out has expired.

### Phases

| Phase | Hardware | Entered by | Left by | Owner of the transition |
| --- | --- | --- | --- | --- |
| `off` | timers stopped, pin an input, no DMA channel | reset, `deinit` | `init` | foreground |
| `idle` | timers stopped, pin low | `init`, `on_done`, `stop` | `send`, `deinit` | foreground |
| `sending` | TCC0 drives the pin, TCC1 runs, DMAC writes the envelope | `send` | `on_done`, `stop` | ISR; `stop` ends the DMA transfer first and then owns it |

### Ownership

| Field | Written by | Read by | Guard |
| --- | --- | --- | --- |
| `phase` | foreground in `off` and `idle`; `on_done` in `sending` | both | `on_done` runs with interrupts masked; `stop` uses a critical section |
| envelope buffer | `send` in `idle` | DMAC in `sending` | `phase` |
| `failed`, a bus error that nobody knows of yet | `on_done`; `send` and `wait` in `idle` | `wait` | `phase` |
| `TCC0.CCB1` | DMAC in `sending`; `send` in `idle` | TCC0 | `phase` |
| `PINCFG[23]`, the other registers of TCC0, TCC1 | whoever owns the transition | hardware | `phase` |

`send` sets `phase` before it enables the DMA channel, and connects the pin before it starts the timers. There is no
beat without the timers, so `on_done` cannot come before both. It can come before `send` returns, if a handler of
the application takes longer than the frame, and then it finds everything in place and takes the pin back.

### Events × phases

| Event | `off` | `idle` | `sending` | Cleared |
| --- | --- | --- | --- | --- |
| TCC1 overflow | impossible | impossible: stopped | one beat | by the DMA acknowledge (DS 31.6.4.1). `send` also clears an old flag before it enables the channel (ER 1.16.4) |
| End of a period of the carrier | impossible | impossible: stopped | `CCB1` goes to `CC1` if a beat has written it | by the hardware |
| DMA block done | impossible | impossible | `on_done`: pin to the GPIO, TCC1 and TCC0 stopped, to `idle` | by the DMAC driver |
| Overflows between the last beat and `on_done` | impossible | n/a | no effect: the channel is disabled, and the pulses have width 0 | the next `send` clears the flag |
| DMA bus error, or one of another channel that can have cost this one a beat | impossible | impossible | as for the end of the block; the next `wait` returns `BusError` once | by the DMAC driver |
| `on_done` pending while `stop` holds the critical section | n/a | n/a | `stop` discards the result (`Channel.stop`), so the callback does not run | `Channel.stop` |
| The channel does not start, or a timer does not synchronize | `init` fails | `send` returns `Timeout`, to `idle`. The next `send` tries again | n/a | n/a |
| The channel or a timer does not stop | n/a | n/a | pin to the GPIO and to `idle` all the same. A carrier that runs on has no pin, and overflows without a channel do nothing | the next `send` synchronizes again and clears the pulse and the flag |

### Entry points × phases

| Call | `off` | `idle` | `sending` |
| --- | --- | --- | --- |
| `init` | runs. `Busy` if TCC0 or TCC1 is claimed | returns | `Busy` |
| `send` | `NotReady` | runs and returns at once. `TooLong` for more units than the buffer has. Forgets an old bus error | `Busy` |
| `wait` | `NotReady` | returns, with `BusError` if the last frame had one, once | waits for `idle`, or `Timeout`; the frame goes on |
| `stop` | returns | returns | in one critical section: ends the DMA transfer, pin low, timers stopped |
| `deinit` | returns | runs | `Busy` |

### Light for the proximity sensor

The proximity input answers to the pulsed carrier and not to steady light, so there is no call that turns the LED on.
The application sends a few units of carrier and reads the ADC meanwhile: the input follows the carrier within about
a millisecond, up and down. Four units are 2.25 ms, too short for the header of any frame, so receivers ignore them.
The LED reaches the sensor directly too, so the reading with nothing near is not that without the carrier: the
example `infrared` takes both off.

## Receiver

The receiver module gives a low level while it sees the carrier. The path to the timer uses no CPU:

    PA12 -> EIC line 12, level low -> event, asynchronous channel 0 -> TC3, pulse and period capture

- The EIC line is an event line of [`samd21-eic.md`](samd21-eic.md). The event is active while the pin is low,
  that is, during a mark.
- The event system's channel is asynchronous, which needs no clock (DS 24.6.2.5.1) and is the only mode a TC
  works with (ER 1.17.2). `USER` is written before `CHANNEL` (DS 24.6.2.3). The driver has
  event channel 0. The other user of the event system is the [DMAC](samd21-dmac.md#rings), and
  `hal/events.zig` says who has which channel.
- TC3 has event action `PWP`: `CC0` holds the mark, `CC1` the period from one mark to the next, and the
  counter starts again with each mark (DS 30.6.2.7.2). With a prescaler of 16 a tick is a third of a
  microsecond and the counter wraps after 21.8 ms.
- The interrupt is on `MC1`, the start of a mark. It then has the mark and the space before it. A DMA
  transfer is not used: `MC0`, which would move the mark, triggers the DMAC only once (ER 1.17.3), and one short
  interrupt per bit is cheap.

A frame needs 33 intervals: the header, and 32 bits, whose last one ends where the stop mark begins.

### Phases

| Phase | Meaning | Entered by | Left by | Owner of the transition |
| --- | --- | --- | --- | --- |
| `off` | timer and event off | reset, `deinit` | `init` | foreground |
| `waiting` | the next good interval must be a header | `init`, a complete or bad frame, `ERR`, a gap | a header | ISR |
| `bits(n)` | `n` bits received | header, bit | next interval. A header starts again at `bits(0)` | ISR |

### Ownership

| Field | Written by | Read by | Guard |
| --- | --- | --- | --- |
| decoder state | ISR; `init` before the interrupt is on | ISR | none |
| `frame`, the received frame | ISR when empty, foreground when it empties it | both | `poll` takes it in a critical section |
| counters `dropped`, `overruns` | ISR; `init` before the interrupt is on | `status` | `status` copies them in a critical section |
| TC3 registers | ISR; foreground in `off` | hardware | phase |

### Events × phases

| Event | `off` | `waiting` | `bits(n)` | Cleared |
| --- | --- | --- | --- | --- |
| `MC1`, valid interval | impossible | a header goes to `bits(0)`; anything else is ignored | a bit; the 32nd delivers the frame if the check byte matches | the handler reads `CC0` and `CC1`, which clears `MC0` and `MC1` (DS 30.10.10), then `INTFLAG`, and clears `OVF` and `ERR` if it read them set. An `ERR` raised before that read is judged with this interval; a later `ERR` or `MC1` stays for the next interrupt |
| `OVF` set at the interrupt | impossible | the interval contains a wrap: ignored | the frame was broken off: to `waiting`, count `dropped` | same |
| `ERR` set at the interrupt | impossible | ignored | to `waiting`, count `dropped` | same |
| The next mark ends before the handler has cleared the flags | impossible | the hardware keeps the older `CC0` and sets `ERR`, for the next interrupt | same | same |
| Frame complete while the last one is not taken | n/a | n/a | the new one is lost, count `overruns` | n/a |
| Noise without a header | impossible | one interrupt per pulse | the first interval that is no bit ends the frame | n/a |

The clear of `OVF` cannot hide a wrap of the current interval. The counter has started again at the mark that
caused the interrupt, so its next wrap is 21.8 ms away, more than the longest delay of the handler.

### Entry points × phases

| Call | `off` | `waiting`, `bits(n)` |
| --- | --- | --- |
| `init` | runs. `Busy` if the EIC line is taken. The time from here to the first mark is no interval, but the captured mark of 0 makes it no header | returns |
| `poll` | `null` | a frame, once, or `null` |
| `status` | counters | counters |
| `deinit` | returns | interrupt off, EIC line detached, `USER` and `CHANNEL` cleared, timer stopped; a frame not taken is dropped. An interrupt that waits in the interrupt controller finds the receiver off |

A frame that the board sends is received by the board too, since the LED is near the receiver. The application
calls `poll` after `send` to discard it if it does not want it.

## The NEC protocol

A header of 16 units carrier and 8 units without, 32 bits with the lowest first, and a stop mark of one unit.
A 0 is one unit on and one off, a 1 one unit on and three off. The bits are the address and its complement, or
a 16-bit address, then the command and its complement. A new frame starts at the earliest 108 ms after the
last.

The decoder takes a bit from the *period*, not from the space: receiver modules stretch marks at the cost of
spaces, and the period does not change by that.

| Interval | Nominal | Accepted | Why |
| --- | --- | --- | --- |
| Header period | 13.5 ms | 10.8 to 16.2 ms | ± 20 %: the clock of this chip can be 6 % slow (DS Table 37-52), and the sender's is unknown |
| Header mark | 9 ms | 7.2 to 10.8 ms | same |
| Header space | 4.5 ms | 3.6 to 5.4 ms | same. A repeat frame has 2.25 ms and is therefore no header |
| Bit 0 | 1.125 ms | 0.9 to 1.35 ms | same |
| Bit 1 | 2.25 ms | 1.8 to 2.7 ms | same |

If the second byte is the complement of the first, `Frame.address` is the first byte alone; otherwise it is
both bytes, low byte first. The encoder writes an address below 256 with its complement. A 16-bit address whose
high byte is the complement of the low one has the same bits, so it comes back as the low byte alone.

A header is recognized at any time. If a frame breaks off and a new one follows, the new one is not lost.

## Timing budget

| Quantity | Value | Source | Used in |
| --- | --- | --- | --- |
| Carrier | 38.005 kHz; 35.6 to 38.8 kHz over the DFLL's 45 to 49 MHz | 48 MHz / 1263; DS Table 37-52 | with USB the DFLL follows the host and the carrier is exact; on a battery the range of the receiver is shorter, by an unknown amount |
| Unit | 562.5 µs; 551 to 600 µs over the same range | 27,000 clocks | inside the ± 20 % of the decoder |
| Longest frame | 137 units, 77 ms | NEC frame with a 16-bit address and all ones in it | `wait`, buffer |
| Edge of a mark | up to 26.3 µs after the beat, one period of the carrier | TCC0 takes a new width at the end of its period | 5 % of a unit, inside the ± 20 % of the decoder |
| Lead-in | up to one unit without carrier | the first beat comes with the first overflow. The count stays when the timer stops (DS 31.6.2.4), so it is shorter after `stop` | nothing |
| Time to stop the timers | a few clock periods, 1 ms for each of the two at most | DS 14.3.1.7; time-out of the driver | the longest time with interrupts masked, in `on_done` and `stop` |
| Interrupt deadline of the receiver | 562 µs, one mark | `MC0` of the next mark must find its flag clear | a frame that arrives while flash is erased (6 ms) is dropped, and counted if its header was received. Every other handler of the drivers is shorter |
| Interrupts while receiving | one per 1.1 ms at most | shortest bit | CPU load |
| Gap detection | 21.8 ms | 2^16 × 16 / 48 MHz | longer than the longest interval, 16.2 ms |

## Errata

| Item | Revisions | Handling |
| --- | --- | --- |
| 1.16.4 an old TCC overflow flag starts a DMA transfer | A | flag cleared before the channel is enabled; a beat too early would only shorten the lead-in |
| 1.16.7 synchronization bits of a TCC stay set after a standby, until its reset | A to D | before it resets a TCC, `init` waits only for `SYNCBUSY.SWRST` and `ENABLE`, which the item does not name |
| 1.16.14 TCC captures give the period twice | E | TC3 captures |
| 1.16.20 `PATTB` does not update `PATT` | E and later | buffered compare values instead of patterns |
| 1.17.1 spurious TC overflow and capture events | A to D | the interrupts are used, not the events |
| 1.17.2 TC with a synchronous event channel | A to J | asynchronous path |
| 1.17.3 `MC0` triggers DMA only once | A to F | interrupt |

## Prior art

- `port/espressif/esp/src/hal/rmt.zig`: a peripheral made for this job, a list of level and duration with a
  carrier. The envelope per unit used here is the same idea with a fixed duration.
- Adafruit's IRLib2 for SAMD21, which their Circuit Playground library uses: the carrier from TCC0 on
  the same pin, the envelope by busy waiting, the receiver by a 50 µs polling interrupt. That is 20,000
  interrupts per second and a frame stretched by every other interrupt; both are avoided here. Its NEC
  timing and the duty cycle of a third are reused.
- CircuitPython `PulseIn` on the SAMD21: an interrupt on both edges and the time from software, so interrupt
  delay goes into the result.
- `drivers/src/input/debounced_button.zig`: the shape of a pure decoder fed by a caller.

## Shared patterns

- [SAMD21 PWM](samd21-pwm.md): who has a TCC, and its reset.
- [SAMD21 DMA controller](samd21-dmac.md): one ordinary channel and its `on_done`.
- [SAMD21 external interrupts](samd21-eic.md): the event line.
- [SAMD21 ADC](samd21-adc.md): the proximity reading, with and without the carrier.

## Evidence

Host tests of `nec.zig`: every address and every command goes through `encode`, intervals and `Decoder`; the edges
of each window; a stretched mark; a wrong check byte; a repeat frame; a frame that breaks off at each bit,
followed by a good one; noise before a header.

Host tests in `hal/control_timers.zig`: the reset of a TCC whose other synchronization bits are set, and claims of
several timers.

Host tests of the port part (`hal/infrared_tests.zig`), over models of the timers, the DMA channel and the
capture: the value of each beat, and the number of pulses at the pin and their length, with nothing before the first
beat and after the last; a late `on_done` and the old overflow flag that it leaves; a frame that ends before `send`
returns; `stop` at any time, with and without interrupts, and a whole frame after it; a bus error at each beat; a
channel and timers that do not answer; a claim of one of the two timers by someone else; every entry point in
every phase; frames and gaps; a handler that comes late
by up to several marks, which gives the right frame or none; noise; `deinit` with a frame that completes meanwhile.

`ir_self_test` (record magic `IR21`) runs on the board without wiring. It checks that:

- with interrupts masked, the pin has the carrier in the units in which the envelope says so, and the time of a whole
  frame matches SysTick;
- the carrier at the pin has its frequency and duty cycle, against the CPU clock;
- after every frame, after `stop` and after a bus error the pin is low;
- the proximity reading rises with the carrier;
- a frame sent by the LED is received by the module, for a few addresses and commands. The light can come back
  directly or from an object, so the test stores "no light came back" apart from "wrong data came back", and
  only the second is a failure.

The same register accesses have passed this test on a Circuit Playground Express with silicon revision D, and
the board received its own frames. The code and the test have not run there in exactly this form.

Unproven by this: range, and other remote controls. The example `infrared` is for both, and lights
the LED for the proximity only while no frame arrives. The accuracy of the carrier is that of the CPU clock, which the
test uses too.

## Open questions

- Board: the range of the LED, and the readings of the proximity sensor for objects at known distances.
