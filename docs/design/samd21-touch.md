# SAMD21 capacitive touch

Covers: port/microchip/samd21/src/hal/ptc.zig, examples/microchip/samd21/src/touch.zig, examples/microchip/samd21/src/touch_self_test.zig

Citations are those of [`samd21.md`](samd21.md): "DS" is the data sheet DS40001882L, "ER" the silicon
errata DS80000760M, both for device variant A. "FreeTouch" is Adafruit's library of that name (MIT), the only
open description of the registers that this design found.

## Purpose

Measures the capacitance of one pad at a time with the Peripheral Touch Controller (PTC). A finger raises the
reading. To turn readings into presses and releases is not its job. The portable driver `TouchPad` of
[#255](https://github.com/valthon/microzig/pull/255) keeps a baseline and thresholds for that. This driver does
not depend on it, and the text below says how an application uses the two together.

On the Circuit Playground Express the PTC serves the seven pads A1 to A7. A0 has a PTC line too, but the DAC and
the amplifier use the pin.

It does not offer mutual capacitance (X lines), sliders, wake-up by touch, frequency hopping, or automatic
tuning of the compensation. There is no interrupt.

## Code map

In `port/microchip/samd21/src/hal/ptc.zig`:

- `Touch(options)`: options are the pads to measure, the clock generator and its divider. The generator divides the
  oscillator that the CPU clock comes from. A divider that leaves 400 kHz to 4 MHz anywhere in the oscillator's tolerance
  does not compile. The bounds of the waits follow from the slowest clock.
- `init() Error!void`, `deinit() Error!void`.
- `measure(comptime Pad, Settings) Error!u16`: one accumulated measurement, polled. A pad that is not in the
  options does not compile. The result is the sum over the samples, not their average, so 16 samples give 16 times the
  resolution for `TouchPad`'s thresholds.
- `Pad.from_pin(Pin)`: the Y line of a pin, checked at compile time.
- `Settings`: `samples` (1 to 64, default 16), `series_resistor`, `compensation`, `gain`. The defaults of the
  last three are FreeTouch's.
- `Error`: `Timeout`, `Busy`, `NotReady`, and the errors of `clocks.connect`.
- `registers`: raw access to the register block, written by hand, for tests. The vendor's ATDF names the block and its
  address, 0x42004C00, and leaves it empty. It does not list the block's clock channel either.
- `Controller(Io)`: the state machine. `Io` makes single register accesses, so host tests run it on a model.

## What the design rests on

The data sheet describes the block in general and sends the reader to the vendor's binary library (DS 36.6).
Each fact below is therefore marked with its source, and has a test on the board.

| Fact | Source | How the self-test confirms it |
| --- | --- | --- |
| Address, interrupt number, bus gate | ATDF | the block answers at all |
| Y lines: PA02 to PA07 are Y0 to Y5, PB00 to PB09 are Y6 to Y15; pin function B | DS Table 7-1; FreeTouch agrees | the pull-down of its own pin takes the reading of a line to full scale and the pull-up to 0, and the pulls of all the others change it less than half as much |
| Generic clock 400 kHz to 4 MHz | DS 36.5.2 | none. DS Table 37-7 gives 48 MHz as the limit of the same clock. The design keeps to the narrower range |
| `YENABLE` and `YSELECT` connect a line, whatever the pin's `PMUXEN` says | a measurement on the board: the reading is the same with `PMUXEN` = 0 | the pulls of the row above work with `PMUXEN` = 0 |
| `YENABLE` is written while `ENABLE` is 0 | FreeTouch writes it only there. Whether the block takes a write while enabled is not documented, so the driver never needs one | the bits read back after `init`, and the reading of every pad depends on its own pin |
| Series resistor 0, 20, 50 or 100 kΩ | DS Figure 36-2, FreeTouch | none needed: 0 is used |
| Own converter with a 10-bit result | DS Figure 36-2 | a reading with one sample stays below 1024 |
| Register offsets and field widths | FreeTouch | fields read back what was written, and unused bits read 0 |
| Bit 7 of `SYNC` is busy while an access crosses the clock domains | FreeTouch | the bit is seen set after a write to one of three registers, and it clears |
| `SWRST` clears itself when the reset is over | CircuitPython waits for it | `deinit` waits for it before it stops the clock, and succeeds |
| `CONVERT` starts a measurement and clears at its end | FreeTouch | seen set, then clear, within the bound |
| `ADCACCUM` = n adds up 2^n samples | FreeTouch | sum and time grow by the same factor |
| `COMPCAP`, 14 bits, cancels the pad's own capacitance; `INTCAP`, 6 bits, sets the gain | names in FreeTouch | the reading changes in one direction while each is swept |
| A touch raises the reading | CircuitPython compares with "greater than" | only a finger shows it. The example `touch` does |
| `RESULT` can be read with one access of 16 bits | assumed | the sums of 1 to 64 samples agree, and need both bytes |
| `BURSTMODE` = 0xA4 and the cleared bits of the register at offset 4 | FreeTouch, without an explanation | cannot be confirmed; they are written as FreeTouch does |

### Registers used

| Offset | Name | Fields |
| --- | --- | --- |
| 0x00 | `CTRLA` | 0 `SWRST`, 1 `ENABLE`, 2 `RUNSTDBY` |
| 0x01 | `SYNC` | 7 busy |
| 0x04 | unnamed | bits 3 to 0 cleared by `init`; FreeTouch's register dump calls it a prescaler |
| 0x05 | `CTRLC` | 0 `INIT` |
| 0x08, 0x0A | `INTENCLR`, `INTFLAG` | 0 end of conversion, 1 window comparator |
| 0x0C | `FREQCTRL` | 3:0 sample delay, 4 frequency spread, 6:5 cleared by `init`; bit 7 is left as it is |
| 0x0D | `CONVCTRL` | 2:0 `ADCACCUM`, 7 `CONVERT` |
| 0x10, 0x14 | `YSELECT`, `YENABLE` | one bit per Y line, two bytes each |
| 0x18 | `COMPCAP` | 13:0, two bytes |
| 0x1A | `INTCAP` | 5:0 |
| 0x1B | `SERRES` | 1:0 |
| 0x1C | `RESULT` | 16 bits |
| 0x20 | `BURSTMODE` | whole byte |

## Invariants

- **One measurement at a time, one pad selected.** `measure` takes the block in a critical section and gives
  it back at its end.
- **Every register access follows a bounded wait for `SYNC`.** The wait for `CONVERT` looks at both bits under one bound,
  since `SYNC` could stay set during a measurement. Only the reset after an error does not wait first.
- **A failed measurement leaves the block off, not half running.** After a `Timeout` the block is reset, and
  the next `measure` returns `NotReady` until `init` has succeeded. If the generic clock may still be on, because it
  did not start or stop in time, the gate stays open (ER 1.5.1). `init` can run again all the same.
- **The driver never judges a reading.** Baseline, thresholds and debouncing are `TouchPad`'s.
- **A pad has one user.** While a pad is measured, no other driver uses its pin. `measure` selects function B
  with the pulls off. The multiplexer does not shield a measurement from another user, since the line stays connected
  to the pin without it. A pull or a driven level then takes the reading to a limit. Function B also turns the digital
  input buffer off.

## Design tables

### Phases

| Phase | Hardware | Entered by | Left by | Owner of the transition |
| --- | --- | --- | --- | --- |
| `off` | generic clock off, gate shut | reset, `deinit`, a time-out | `init` | foreground |
| `idle` | enabled | `init`, end of `measure` | `measure`, `deinit` | whoever takes the block |
| `taken` | charge transfers and accumulation; also while `init` and `deinit` work | `measure`, `init`, `deinit` | `CONVERT` reads 0, or the time-out | the caller |

### Ownership

| Field | Written by | Read by | Guard |
| --- | --- | --- | --- |
| `phase` | `init`, `measure`, `deinit` | same | critical section |
| All other PTC registers | the call that holds the block | same | `phase` |
| `YENABLE` | `init`, while the block is disabled | hardware | `phase` |
| `PINCFG`, `PMUX` of a pad | `measure`, which leaves function B on | the pad's other driver | the image |

### Events × phases

| Event | `off` | `idle` | `taken` |
| --- | --- | --- | --- |
| End of conversion | impossible | impossible: the flag is cleared before each start | `CONVERT` reads 0; `RESULT` is read after `SYNC` |
| Window comparator | impossible | disabled | disabled. ER 1.12.1 concerns this flag on revisions A to D |
| The caller is held up by an ISR or a flash erase | n/a | n/a | no effect: the result waits. The deadline is checked before one last look at `CONVERT` |

### Entry points × phases

| Call | `off` | `idle` | `taken` (from an ISR) |
| --- | --- | --- | --- |
| `init` | runs | returns, no change | `Busy` |
| `measure` | `NotReady` | runs | `Busy` |
| `deinit` | returns | disable, reset, generic clock off, gate shut | `Busy` |

### Sequences

`init`: write protection off (DS 11.6.2.3); gate; `configure_generator` with 48 MHz / 14, 3.43 MHz, then `connect`; `ENABLE` = 0; bits 3 to 0 at
offset 4 cleared; bits 6 to 0 of `FREQCTRL` cleared; `INIT` = 1; both interrupts off; `YENABLE` = the lines of all pads
in the options; `ENABLE` = 1. This is FreeTouch's order, with all lines at once instead of one per call. FreeTouch also
sets `RUNSTDBY`. The driver leaves it 0, since nothing measures in standby: a measurement ends before the call returns.
Then the block's clock stops there, and its settings stay ([low power](samd21-low-power.md#what-sleep-does-to-the-port)).

`measure`: pin to function B, input, no pull; flags cleared; `YSELECT` = this
line only; `SERRES`, `ADCACCUM`, `COMPCAP`, `INTCAP`, `BURSTMODE`; `CONVERT` = 1; wait; read `RESULT`.

14 is the smallest even divider that keeps the clock inside the range when the DFLL runs at its upper limit of
49 MHz without USB (DS Table 37-52): 12 would give 4.08 MHz. With the CPU on OSC8M the same rule gives 4.

### Scan

A scan measures the seven pads one after the other. `TouchPad.update` wants a steady rate, so the application
calls it from its loop once per pad and scan, for example every 20 ms. With three readings in a row a touch is
then reported after about 60 ms.

    for each pad: readings[i] = touch.measure(pad); events[i] = pads[i].update(readings[i])

The example `touch` does this for A1 to A7, with `drivers/src/input/touch_pad.zig`, and shows the pressed pads on the
NeoPixels. Its thresholds are twice CircuitPython's 100, scaled from its 4 samples to 16, which is far above the noise that
the self-test finds.

`TouchPad` learns the baseline from its first readings and follows drift, so compensation need not be tuned
per pad as long as an untouched pad reads clear of 0 and of full scale. The self-test checks that for all
seven. A long wire on a pad can exceed the largest load, 16 to 23 pF by line (DS Table 37-61); the reading
then ends at its limit and does not follow a touch.

### Together with the ADC and others

| Neighbour | What can happen | Rule |
| --- | --- | --- |
| ADC | the PTC has a converter of its own (DS Figure 36-2), and the data sheet does not speak of using both at once | `adc.read` and `measure` both wait in the foreground, so they do not overlap. No lock joins them. If a program overlaps them through an ISR, each result is still its own, but noise is not specified. The self-test overlaps them and stores the spread |
| ADC on a pad | same pin, same function B | the image gives a pad to one of them. Going from one to the other needs no step between |
| UART, I2C, SPI on pads | same pin, other function | same |
| NeoPixels, amplifier | supply noise during a measurement | `TouchPad` needs several readings in a row |
| Start-up | PA07 (A3) is driven low by the chip (ER 1.13.2, A to D) | over long before `init` |

### Timing budget

| Quantity | Value | Source | Used in |
| --- | --- | --- | --- |
| Clock | 3.43 MHz; 3.21 to 3.5 MHz over the DFLL's range. From OSC8M 2 MHz; 1.95 to 2.04 MHz | 48 MHz / 14, 45 to 49 MHz (DS Table 37-52); 8 MHz / 4, 7.8 to 8.16 MHz (DS Table 37-57) | above |
| One measurement | not documented; the self-test stores it for each number of samples | none | scan time |
| Scan of the seven pads at the default 16 samples | below 10 ms, a choice: half of the 20 ms between scans [above](#scan) | the self-test measures it, and it stays well below | default of `samples` |
| Bound of one measurement | 96,000 PTC clocks at the slowest rate, a choice: 30 ms at 3.21 MHz | far above any use of a pad: 64 samples of 1,500 clocks | `Timeout` |
| Largest sum | 64 × 1023 = 65,472 | 10-bit result | fits `RESULT` and `u16` |
| Bound of a wait for `SYNC` | 4,000 PTC clocks at the slowest rate, a choice: 1.2 ms at 3.21 MHz | far more than an access needs to cross the clock domains | `Timeout` |

### Spec rules

| Rule | Source | Where it is met |
| --- | --- | --- |
| Bus gate before generic clock, reverse order at the end | ER 1.5.1 | `init`, `deinit` |
| No pull-up on a PTC pin while the supply is below the power-on threshold | ER 1.5.2, A to C | pads have no pull at reset; the chip is not powered by its pads on this board |
| Window comparator flag | ER 1.12.1, A to D | not used |

## Prior art

- FreeTouch: registers, sequence and default settings. Different here: `RUNSTDBY` stays 0, bounded waits, one block reset after an
  error, the sum instead of the average, one `init` for all lines, and a clock from a parameter instead of
  generator 3.
- CircuitPython `touchio` on the same chip: FreeTouch's sequence, one threshold fixed at start-up 100 counts
  above the first reading. `TouchPad` follows drift instead.
- [Touch on the
  nRF52840](https://github.com/valthon/microzig/pull/255):
  the pads need a resistor and a timer there, because the chip has no touch block. `TouchPad` comes from it.
  The common contract is "a number that a touch raises", so no interface is needed.

## Shared patterns

- [SAMD21 startup](samd21.md): generators, `Timeout`.
- [SAMD21 ADC](samd21-adc.md): the same shape of a polled block with one owner.

## Evidence

Host tests over a register model with a busy flag (`hal/ptc_tests.zig`): the order of `init`, `measure` and
`deinit`; one line selected; an old end-of-conversion flag; a `SYNC` and a `CONVERT` that never clear, then
`NotReady` and a new `init`; a caller held up past the bound; errors of the clocks; `Busy`; dividers at both
ends of an oscillator's tolerance; the bounds of the waits at any rate; every pad's line against DS Table 7-1.

`touch_self_test` (record magic `TO21`) runs on the board without wiring and without a finger. It checks the last column
of the table [above](#what-the-design-rests-on), and

- that all seven pads read clear of both limits with the default settings;
- the spread of a hundred readings per pad, as a base for thresholds;
- the time of a measurement and of a scan;
- that the pad A1 and a quarter of the supply read the same as before while the ADC converts from a timer interrupt and the
  foreground measures the pad. The spread of both is stored.

It has passed on a Circuit Playground Express with silicon revision D. That a pull or a driven level takes the reading
to a limit, and that `PMUXEN` has no effect on it, was measured there too. The self-test needs the bare board: a device on a pad, such as a
pull-up of an I2C bus, moves the reading.

The self-test cannot show that a finger is detected, nor check the thresholds. A person has to touch each
pad while a program shows the readings. A pull is no substitute: it takes the reading to a limit, and a finger adds
a little capacitance. The example `touch` is such a program, and shows touches of all seven pads. With button A held it
shows on a scale of powers of two by how much a reading rises.

## Open questions

- Thresholds for a glove or a long wire on a pad. The example `touch` shows the readings for them.
