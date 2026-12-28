# SAMD21 external interrupts

Covers: port/microchip/samd21/src/hal/eic.zig, examples/microchip/samd21/src/eic_self_test.zig

Citations are those of [`samd21.md`](samd21.md): "DS" is the data sheet DS40001882L, "ER" the silicon
errata DS80000760M, both for device variant A.

## Purpose

One owner for the 16 lines of the external interrupt controller. It calls a function on an edge of a pin, or
turns the level of a pin into an event for a timer. On the Circuit Playground Express the first form is for
the interrupt pin of the LIS3DH and the buttons, and the second for the infrared receiver.

It does not offer level interrupts, the hardware filter, the NMI, or wake-up from standby.

## Code map

In `port/microchip/samd21/src/hal/eic.zig`:

- `line_of(comptime pin) u4`: the pin's line. A pin without one, PA08, whose only function here is the NMI, and
  the USB pins PA24 and PA25 ([errata](#errata)) do not compile. `pin_line` is the table behind it, null for
  these pins.
- `attach(comptime pin, Edge, Callback) Error!void`, with `Edge` `rising`, `falling` or `both`.
- `attach_event(comptime pin, Level) Error!void`, with `Level` `low` or `high`: the line gives an event while
  the pin has that level, and no interrupt.
- `detach(comptime pin) void`. The pin is a GPIO afterwards.
- `Callback`: a function and its context. It is not the type of [`hal.dmac`](samd21-dmac.md), whose function
  takes the result of a transfer and whose `init` looks for the DMAC's handler.
- `interrupt`: the EIC handler. `Callback.init` does not compile unless the image installs it.
- `Error`: `Busy`, `Timeout`, and the clock errors of `clocks.connect`.
- `Lines(Io)`: the state machine, over one method for each register access, so that host tests run it.

## Invariants

- **A line has one pin.** Up to four pins share a line, and only one of them can use it (DS 21.6.6, note 2).
  A second pin on a line in use is `Busy`; nothing is taken over silently. `detach` takes the pin off the
  line's function, so that the next pin is alone on it.
- **A callback runs once per flag, with the flag cleared first.** An edge that arrives while the callback runs
  sets the flag again and gives another call. Edges that come faster than the handler runs are merged into
  one: the callback learns that there was an edge, not how many.
- **Callbacks run in the handler**, at the priority that all drivers of this port but USB share. They
  are short, as those of the DMAC are.
- **Interrupts are edges only.** A level interrupt sets its flag again at once while the level lasts (DS
  21.6.3), so a callback that cannot remove the cause would never leave the handler. A user that needs
  the level reads the pin after attaching and at the end of each service.
- **No filter.** Three samples at 48 MHz reject pulses below 0.1 µs, which helps neither a bouncing button nor
  a noisy cable, and with it ER 1.9.1 gives a spurious flag. A button is debounced in software
  (`drivers/src/input/debounced_button.zig`).
- **Shared registers are changed in critical sections**: `CONFIGn`, `EVCTRL`.
- **The driver never disables the block.** The first `attach` enables it, and later lines are set up while it
  runs: `CONFIGn` and `EVCTRL` are not enable-protected (DS 21.8.5, 21.8.10).

## Pins and lines of the board

DS Table 7-1. Lines without a conflict: 3, 11, 14, 15.

| Line | Pins | Conflict that matters |
| --- | --- | --- |
| 0 | PA00 (accelerometer SDA), PA16 (flash) | none: both are serial pins |
| 1 | PA01 (accelerometer SCL), PA17 (red LED) | none |
| 2 | PA02 (A0, speaker), PB02 (A5) | A5 is free for use |
| 3 | PB03 (A4) | |
| 4 | PA04 (proximity), PA20 (flash) | none |
| 5 | PA05 (A1), PA21 (flash) | A1 is free for use |
| 6 | PA06 (A2), PB22 (flash select) | A2 is free for use |
| 7 | PA07 (A3), PA23 (infrared LED), PB23 (NeoPixels) | A3 is free for use |
| 8 | PA28 (button A), PB08 (A7) | **button A or pad A7** |
| 9 | PA09 (thermistor), PB09 (A6) | A6 is free for use |
| 10 | PA10 (microphone clock), PA30 (amplifier) | none |
| 11 | PA11 (light sensor) | |
| 12 | PA12 (infrared receiver), PA24 (USB) | none: USB does not use the line |
| 13 | PA13 (accelerometer interrupt), PA25 (USB) | none |
| 14 | PA14 (button B) | |
| 15 | PA15 (slide switch) | |

The accelerometer, the infrared receiver, both buttons and the switch have five different lines, so all of
them can be attached together.

## Design tables

### Phases of a line

| Phase | Hardware | Entered by | Left by | Owner of the transition |
| --- | --- | --- | --- | --- |
| `free` | sense none, interrupt and event off, flag clear | reset, `detach` | `attach`, `attach_event` | caller |
| `edge` | edge detection, interrupt on | `attach` | `detach` | caller |
| `level` | level detection, event on, interrupt off | `attach_event` | `detach` | caller |

### Ownership

| Field | Written by | Read by | Guard |
| --- | --- | --- | --- |
| `table[16]`: pin and callback, or null | `attach`, `attach_event`, `detach` | handler, which copies the callback | critical section |
| `CONFIGn`, `EVCTRL` | same | hardware | critical section |
| `INTENSET`, `INTENCLR`, `INTFLAG` | all contexts | handler | one bit per line; the registers set, clear and acknowledge by ones |
| the block and its clock | first `attach` | hardware | critical section |

### Events × phases

| Event | `free` | `edge` | `level` |
| --- | --- | --- | --- |
| Selected edge | ignored | flag, handler, callback | n/a |
| Selected level begins or lasts | ignored | n/a | the event line follows the pin. The flag sets too, and nobody reads it |
| Edge while the callback runs | n/a | flag sets again; another round of the handler | n/a |
| Edge while interrupts are masked | n/a | the flag waits. Two edges give one call | n/a: the event does not need the CPU |
| Flag left by a line's former use or by the change of `SENSE` | cleared by `detach` | cleared by `attach` before it enables the interrupt | not used |
| `detach` while the flag is pending | n/a | the flag is dropped: the critical section of `detach` clears the enable, the sense, the flag, then the table entry | same |
| Handler entry without an enabled flag | returns | returns | returns |

### Entry points × phases

| Call | `free` | `edge`, `level` |
| --- | --- | --- |
| `attach`, `attach_event` | runs | `Busy`, also for the same pin |
| `detach` | returns | runs, if the line belongs to this pin; otherwise returns |
| `interrupt` | skips the line | one callback per flag, lowest line first |

All calls work in the foreground, in a callback and with interrupts masked. A callback can detach its own
line or another one: before each call the handler looks again, in a critical section, whether the line's
flag and enable are still set. One entry of the handler makes one
pass over the flags that are set when it starts; the NVIC runs it again for later ones, so no line can hold
the CPU.

### Sequences

First `attach`: open the APB gate and remove an inherited write protection; connect the generic clock to
generator 0, which edge detection needs (DS 21.6.2.1); reset the block, which also disables it (DS 21.6.2.2);
set `CTRL.ENABLE`; enable the interrupt line, if the image installs the handler. A bounded wait for `SYNCBUSY`
comes before the reset, after it, and after the enable. If one of them fails, no line is taken and the next
`attach` starts over.

`attach`, in one critical section: check and take the table entry; switch the pin to function A with its
input buffer on, so that the digital read keeps working; write the line's `SENSE`; wait 8 cycles, longer
than the 4 + 3 of the detector (DS Table 21-2), so that a flag caused by the change itself is set by then;
clear the flag; enable the interrupt. An edge during these steps can be lost, so a user that cares about the
level reads the pin after `attach`.

`attach_event` does the same with a level, sets the line's bit in `EVCTRL` and enables no interrupt.

### Timing budget

| Quantity | Value | Source | Used in |
| --- | --- | --- | --- |
| Edge to flag | up to 7 cycles, 0.15 µs | 4 `GCLK_EIC` and 3 APB periods (DS Table 21-2) | wait in `attach` |
| Level to event | up to 3 APB periods | DS Table 21-2 | negligible against the infrared timing |
| Shortest pulse seen | more than one period of `GCLK_EIC`, 21 ns | edge detection samples the pin (DS 21.6.3) | none of the board's signals is that short |
| Flag to callback | set by the longest critical section and handler: 6 ms while flash erases a row | [`samd21-dmac.md`](samd21-dmac.md) | a user that needs the time of an edge takes it from a timer capture, not from the callback |

### Errata

| Item | Revisions | Handling |
| --- | --- | --- |
| 1.9.1 spurious flag with the filter on | A to F | no filter; the flag is cleared before the interrupt is enabled |
| 1.13.1, 1.13.3, 1.13.4 PA24 and PA25 | see [`samd21.md`](samd21.md) | the two USB pins have lines, and `line_of` rejects them |

## Prior art

- `port/stmicro/stm32/src/hals/STM32F103/exti.zig`: one line per pin number, and a routing register that
  selects the port. The SAMD21 has no such register, so the claim has to show the conflict.
- `port/nordic/nrf5x/src/hal/gpiote.zig`: channels, and the event output that a timer uses without the CPU.
- Adafruit ArduinoCore-samd `WInterrupts.c` (LGPL, read for behavior only): generator 0 for the clock. It
  clears the flag after the callback, which loses an edge that arrives in between, and does not notice two
  pins on one line. Both are avoided here.
- `atsamd-rs` gives out one typed channel per line, the same rule at compile time. Here pins are
  values of one type, so the check is at run time.

## Shared patterns

- [Interrupt handling](interrupts.md): the image installs `hal.eic.interrupt` as
  `microzig_options.interrupts.EIC`.
- [SAMD21 DMA controller](samd21-dmac.md): the check in `Callback.init`, and the rule for what a callback may
  do.
- [SAMD21 infrared](samd21-infrared.md): the receiver's use of an event line.

## Evidence

Host tests (`hal/eic_tests.zig`), over a register model of `SENSE`, flags and enables: the line of every pin
of DS Table 7-1; `Busy` for two pins on a line; a flag raised by the `SENSE` change; an edge before, during and
after the callback; `detach` with a pending flag and from inside a callback; first `attach` with a `SYNCBUSY`
that never clears.

`eic_self_test` (record magic `EI21`) runs on the board without wiring. It checks that:

- edges on PA13 give exactly the expected calls for each edge setting. Bit 1 (`H_L`) of the LIS3DH's
  `CTRL_REG6` inverts its interrupt pin, so I2C writes make the edges;
- the same holds for the pad A4, line 3, with edges made by the pull-up and pull-down;
- pad A5 is refused while A0 holds line 2;
- `attach` itself gives no call, with the pin at either level;
- two edges while interrupts are masked give one call afterwards, an edge before `detach` none, and an edge
  during a callback another one;
- `attach_event` on A4 gives TC3 the low time and the period of the pin, through the event system and a
  pulse and period capture. The infrared receiver needs this path.

The test has passed on a Circuit Playground Express with silicon revision D, with this driver and an
earlier form of the clock set-up below it. So the pull of a pin stays on under function A, which the buttons
need; the data sheet's pin table (DS Table 23-2) does not mention the peripheral multiplexer.

Unproven by this: the buttons, which need a finger.
