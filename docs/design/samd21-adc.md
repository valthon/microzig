# SAMD21 ADC

Covers: port/microchip/samd21/src/hal/adc.zig,
examples/microchip/samd21/src/adc_self_test.zig

Citations are those of [`samd21.md`](samd21.md): "DS" is the data sheet DS40001882L, "ER" the silicon
errata DS80000760M, both for device variant A.

## Purpose

Single, averaged readings of one analog input at a time, as a fraction of the supply. On the Circuit
Playground Express that is the light sensor, the thermistor, the infrared proximity sensor and the pads A1
to A7. Turning the thermistor's fraction into a temperature is the job of a portable driver.

It does not offer differential inputs, gain above one half, the window monitor, event triggers, or readings
through DMA. No device of the board needs them; [below](#why-no-dma) is how a paced block fits when one does.

## Code map

In `port/microchip/samd21/src/hal/adc.zig`:

- `init() Error!void`, `deinit() Error!void`.
- `read(Input) Error!Reading`: one average of 16 conversions. Blocks for less than 1 ms.
- `Input`: `.{ .pin = Pin }`, checked against the analog pins at compile time by `Input.from_pin`, or an
  internal one: `.supply_quarter`, `.bandgap`, `.dac`. The positive multiplexer has no ground input (DS
  33.8.8).
- `Reading`: `count: u16`, 0 to `full_scale`, and `is_saturated()`. `full_scale` is 4096.
- `Error`: `Timeout`, `Busy`, `NotReady`, and the clock errors of `clocks.connect`.
- `Engine(Io)`: the state machine, over one method for each register access, so that host tests run it.

## Invariants

- **A reading is ratiometric.** The reference is half the analog supply (`INTVCC1`) and the gain one half, so
  full scale is the supply itself (DS 33.8.2, 33.8.8). The light sensor, the thermistor divider and the
  proximity sensor all hang on that supply, so its value cancels. `INTVCC1` needs a supply above 2.0 V.
- **Full scale reads as full scale.** The converter's largest code is 4095. The driver returns 4096 for it, so
  that a driver above it sees a saturated input as `count == full_scale` and can answer with an open or short
  circuit, not with a value. Code 0 stays 0, the other end.
- **The first conversion after the reference is set is dropped** (DS 33.6.2.1). `init` sets it, and so does
  the recovery after a time-out.
- **One owner at a time.** `read`, `init` and `deinit` take the block in a critical section and give it back when they return.
  A second caller, which can only be an ISR, gets `Busy`; it never disturbs the reading that runs.
- **Factory calibration is always loaded.** `hal.calibration.adc()` gives linearity and bias for `CALIB`
  (DS 33.5.10, 33.8.19).
- **Every wait is bounded** by `hal.time.Timeout`. A reading that fails still leaves the ADC ready for the next
  one, or, if the reset fails too, off.

## Settings

| Setting | Value | Reason |
| --- | --- | --- |
| Generic clock | generator 0 | no generator is spent |
| Prescaler | 48 MHz: 32, for 1.5 MHz; 8 MHz: 8, for 1 MHz | the fastest clock whose 32 periods last 20 µs, twice what the bandgap input needs. The limits are 30 kHz and 2.1 MHz (DS Table 37-24) |
| Sample time | `SAMPLEN` = 63, 64 half clocks: 21.3 µs at 1.5 MHz | above the 10 µs that the bandgap input needs and the 3 µs of the DAC input (DS Table 37-24). By the formula of DS 37.11.4.3 it settles sources up to about 670 kΩ, so the unknown output resistance of the light sensor does not matter, and all inputs share one setting |
| Resolution and averaging | `RESSEL` = 16 bit, 16 samples, `ADJRES` = 4: a 12-bit average (DS Table 33-3) | removes the converter's noise at the cost of a fraction of a millisecond |
| Mode | single-ended, negative input internal ground | sensors never go below ground |

`OFFSETCORR` and `GAINCORR` stay off (ER 1.4.2).

The prescaler is chosen from `clocks.main_hz` at compile time; a rate without a prescaler inside the limits
does not compile.

## Design tables

### Phases

| Phase | Hardware | Entered by | Left by | Owner of the transition |
| --- | --- | --- | --- | --- |
| `off` | generic clock off. The APB gate is open after a reset (DS 16.8.10) and shut after `deinit` | reset, `deinit` | `init` | foreground |
| `idle` | enabled, no conversion | end of `init`, end of `read` | `read`, `deinit` | whoever takes the block |
| `converting` | averaging, or on its way up or down | `init`, `read`, `deinit` | `RESRDY`. After a time-out, a reset, `init`'s settings and its dropped conversion lead back to `idle`; if they fail too, the ADC goes `off` | the caller that took the block |

A `deinit` that fails also ends in `off`. If the generic clock did not stop, or `init` could not connect it, so that
it may run from another generator, the APB gate stays open (ER 1.5.1).

### Ownership

| Field | Written by | Read by | Guard |
| --- | --- | --- | --- |
| `phase` | `init`, `deinit`, `read` | same | critical section to take the block; one store by its holder to give it back |
| All ADC registers | the call that holds the block | same | `phase` |
| `PINCFG`, `PMUX` of an input pin | `read`, which selects function B and leaves it | the pin's other driver | the image: see Sharing |

### Events × phases

| Event | `off` | `idle` | `converting` |
| --- | --- | --- | --- |
| `RESRDY` | impossible | impossible: `read` clears it before it starts | the read of `RESULT` clears it and ends the reading |
| `OVERRUN` | impossible | impossible | impossible: one result per start |
| The calling thread is held up by an ISR or a flash erase | n/a | n/a | no effect: the average runs in hardware and the result waits. The deadline is checked before one last look at `RESRDY`, so a late look is not a time-out |

No interrupt is enabled.

### Entry points × phases

| Call | `off` | `idle` | `converting` (from an ISR) |
| --- | --- | --- | --- |
| `init` | runs | returns, no change | `Busy` |
| `read` | `error.NotReady` | runs | `Busy` |
| `deinit` | returns | runs: disables, then resets (DS 33.6.2.2), then clock, then gate | `Busy` |

### Sequence of `read`

1. Take the block. Switch the pin to function B; that also disconnects its digital input buffer.
2. Write `INPUTCTRL` and wait for `SYNCBUSY`. Accesses while it is set stall the bus (DS 33.6.15), so the
   driver never makes one.
3. For `.bandgap` set `VREF.BGOUTEN` first; clear it after the reading.
4. Clear `RESRDY` and `OVERRUN`, write `SWTRIG.START`, wait for `RESRDY`, read `RESULT`.

### Sharing

| User | Input | Rule |
| --- | --- | --- |
| Light sensor, thermistor, proximity | PA11, PA09, PA04 | not used for anything else. A sequence of `read` calls in the foreground |
| Proximity | PA04 | two readings, without the infrared LED and during the carrier of a short [`Transmitter.send`](samd21-infrared.md#light-for-the-proximity-sensor). The sensor ignores steady light |
| Analog pads | A1 to A7 | the same pins are PTC lines and serial pins. A pad has one user at a time, and the image decides which. The touch driver sets function B as well, so a pad can go from one to the other without a step between |
| Audio output | PA02 | the DAC and `AIN0` share function B. The ADC reads the DAC through its internal input instead |
| PTC | none | it has its own converter (DS Figure 36-2). See [`samd21-touch.md`](samd21-touch.md) |

### Timing budget

| Quantity | Value | Source | Used in |
| --- | --- | --- | --- |
| One conversion | 21.3 µs of sampling plus 5.7 µs: 27 µs | `(1 + 12/2 + 1.5) / f` is the propagation time in single-shot mode with gain one half (DS 33.6.3, Table 33-1), of which half a clock is the shortest sample time | below |
| One `read` | 16 conversions, 0.43 ms | product | blocking time |
| Bound of a conversion | 2 ms | four times the above, rounded up | `Timeout`. A reading that fails also resets the ADC, with the same bound for each part, so it can take several times as long |
| Rate | 37 ksps | the reciprocal of one conversion; the limit is 300 ksps (DS Table 37-24) | none |
| Gain error of `INTVCC1` | ± 1 % | DS Table 37-24 | ± 0.5 °C at 25 °C and ± 1.1 °C at 50 °C on the board's thermistor |

The gain error has one more effect. An input at the supply can read a little below full scale, and is then
not reported as saturated: a shorted thermistor can come out as a temperature above 200 °C. An image
therefore treats a result outside the range the board can survive as a fault.

### Errata

| Item | Revisions | Handling |
| --- | --- | --- |
| 1.4.1 linearity of single-shot conversions at 125 °C | A to D | not reached: the board's parts end at 85 °C |
| 1.4.2 `OFFSETCORR` does not work with 8- and 10-bit results | A to J | not used |

### Why no DMA

A continuous stream needs one timer for its pace, one DMA channel and a buffer for a consumer. The board's
sensors change slowly, so a reading on demand is enough and the CPU waits less than a millisecond for it. A
later consumer gets a paced block without a change to this design: the timer's overflow starts a
conversion, `RESRDY` triggers an ordinary one-block DMA transfer (DS 33.6.11), and the block takes the phase
`converting` for that time. Pacing from a timer is preferred over free-running mode, whose rate is a
by-product of sample time and prescaler. ER 1.17.1 makes the timer's overflow *event* unreliable, so the
start would be a second DMA channel writing `SWTRIG`, or a TCC event.

## Prior art

- `port/nordic/nrf5x/src/hal/saadc.zig` and `port/raspberrypi/rp2xxx/src/hal/adc.zig`: blocking single
  readings by input. `port/wch/ch32v/src/hals/adc.zig` with its pure half `adc_logic.zig`: compile-time
  choice of the prescaler and the bounded wait. Reused; new here are averaging in hardware and the
  full-scale mapping.
- Adafruit ArduinoCore-samd (LGPL, read for behavior only), `wiring_analog.c`: the same reference and gain,
  and the dropped conversion. It enables and disables the ADC around each reading, which is why it drops one
  each time.
- Adafruit's Circuit Playground library reads proximity as one value with the LED on; the difference of two
  readings, which the application takes here, removes what the sensor reads without the LED.

## Shared patterns

- [SAMD21 startup](samd21.md): bus gate before generic clock, `Timeout`, generator 0 on several channels.

## Evidence

Host tests (`hal/adc_tests.zig`), over a register model with synchronization: the order of `init` and `deinit`,
the prescaler for both clocks, one start per reading, codes at both ends, a `RESRDY` that never comes and the
next reading after it, a reset that fails, `Busy` for an ISR at every register access, every pin against DS
Table 7-1.

`adc_self_test` (record magic `AD21`) runs on the board without wiring. It checks that:

- `supply_quarter` reads a quarter of full scale, within the errors of DS Tables 37-24 and 37-27;
- the bandgap input, 1.08 to 1.12 V (DS Table 37-38), gives a supply voltage between 3.0 and 3.6 V;
- the DAC at five levels, from 0 to its largest code, reads back in order and in proportion. This also covers
  the DAC's register path, which the speaker needs, and both ends of the range, less the 50 mV that the DAC
  does not reach (DS Table 37-32);
- a reading takes the time of 16 samples of 20 µs or more, and works with interrupts masked;
- the thermistor gives between 0 and 50 °C, and the light sensor is not saturated.

The test has passed on a Circuit Playground Express with silicon revision D, with this driver and an
earlier form of the clock set-up below it.

It also stores readings of the pad A4, which nothing on the board drives, with its internal pull-up and then
its pull-down on. If the pull stays on under function B they are 4096 and 0; the test does not judge
them, because the data sheet does not say what a pull does there.

Unproven by this: absolute accuracy, and that the light sensor follows light. The example
`light_and_temperature` has shown the second on the same board: from covered to a flashlight, the LEDs for the light
went from none to all five.

## Open questions

- Board: whether a pull stays on while function B is selected (the A4 test). Without it, the reading of 4096
  at the supply rail is proven only by the host test. The driver itself never uses a pull.
