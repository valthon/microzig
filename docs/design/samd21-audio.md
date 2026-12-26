# SAMD21 audio

Covers: port/microchip/samd21/src/hal/pdm_microphone.zig, port/microchip/samd21/src/hal/pdm_decimator.zig, examples/microchip/samd21/src/microphone_self_test.zig, examples/microchip/samd21/src/sound_level.zig

Citations are those of [`samd21.md`](samd21.md): "DS" is the data sheet DS40001882L, "ER" the silicon
errata DS80000760M, both for device variant A. Times are at the nominal 48 MHz unless said otherwise.

## Purpose

Drivers for sound share one shape. The DMAC runs without end through a buffer of two halves (a *ring* of
[`hal.dmac`](samd21-dmac.md)), and the CPU works on the half that the hardware does not use.

- `pdm_microphone.Microphone`: records the board's PDM microphone and gives 16-bit mono samples at 17 kHz.

Nothing here decodes files, mixes, changes rates, or drives the I2S pins for other devices. There is no stereo
and no second microphone.

## Code map

- `hal/pdm_microphone.zig:Microphone(options)`: `init`, `start`, `read(*[frames]i16, timeout)`, `stop`,
  `status`, `deinit`, and the comptime numbers `clocks_per_sample` and `rate_hz`, which is rounded. Options:
  clock generator, its divider, `frames` per half. The pins are fixed, since the board has no other choice.
- `hal/pdm_microphone.zig:Engine(Io, …)`: the state machine, which host tests run on a model.
- `hal/pdm_decimator.zig:Decimator`: bits to samples. Pure, tested on the host.

## Invariants

- **The sample rate is made by hardware.** How late an interrupt runs never shifts a sample. The microphone's
  rate comes from the I2S clock.
- **A half belongs to the CPU from the interrupt that ends it until the next one.** The driver checks after
  its work that this is still so. If not, it counts a late or lost half; it does not hide it. The microphone's
  driver checks the count of ended halves.
- **A half is longer than the longest time without interrupts.** Erasing a flash row masks them for up to
  6 ms (DS Table 37-45).
- **Decimation runs in the foreground**, in `read`. It takes more than a millisecond per half, and a handler
  of that length would lose UART characters and infrared bits, since all handlers have one priority.
- **The I2S is disabled when it is reset** (ER 1.10.5): a reset of the chip leaves it so, and `start` turns off
  what an earlier `start` or `stop` left on. Its registers are not touched while their
  `SYNCBUSY` bit is set: such an access is a bus error (DS 29.6.10).
- **The I2S goes off in three writes to `CTRLA`**: the serializer, then clock unit 0, then `ENABLE`, each
  synchronized before the next. One write for all of them leaves `SYNCBUSY.SEREN1` set for ever, measured on
  silicon revision D. The data sheet and the errata do not mention it. To turn on, one write is enough.
- **The CPU has to run once in every half.** A ring goes on by itself for one half, and then waits until the
  DMAC's handler has run ([rules](samd21-dmac.md#rules)). A longer time without interrupts makes a gap, and
  the result after it says so.
- **The ring stops before the I2S does**, as the rules of a ring ask.

## Microphone

### Clock

The bit clock is a generator of the image, 48 MHz / 44 = 1.0909 MHz, and with a decimation of 64 the rate is
17,045 Hz, 2816 CPU clocks.

| Divider | Bit clock | At 45 MHz | Rate | |
| --- | --- | --- | --- | --- |
| 40 | 1.200 MHz | 1.125 MHz | 18,750 Hz | possible, 10 % more CPU time |
| **44** | **1.091 MHz** | **1.023 MHz** | **17,045 Hz** | the largest even divider that stays above 1 MHz at the slowest clock |
| 46 | 1.043 MHz | 0.978 MHz | 16,304 Hz | too slow without USB |
| 48 | 1.000 MHz | 0.938 MHz | 15,625 Hz | too slow without USB |

The board's microphone is not named in the data sheets used here. 1 MHz as its lowest clock comes from
CircuitPython's driver for the same board, and is an assumption. The divider is even because
`configure_generator` leaves `GENCTRL.IDC` clear, and an odd one then gives an uneven clock (DS 15.6.2.8). A
rate of exactly 16 kHz with a decimation of 64 needs 46.875 as divider; a resampler is left to a consumer that
needs one.

### Path

    clock PA10 (I2S SCK0), data PA08 (SD1) -> serializer 1
          -> DMAC, one word per RX_1 trigger -> ring half -> read: Decimator

The I2S receives in normal mode, two slots of 32 bits in each frame, most significant bit first, on clock unit 0.
DS 29.6.6 asks for one slot, but with one slot in each frame the chip receives no word, measured on silicon
revision D. Both slots go to the same `DATA` register, so the words come at the same rate with either number.
ER 1.10.6 asks for the normal mode instead of the PDM2 mode on revision B, and with one microphone PDM2 would only
double the data. With 32-bit slots ER 1.10.1 and 1.10.7 do not apply. DMA trigger 0x2A (`RX_1`) moves one word per 32 bits,
every 29 µs. Two words make one sample.

A half holds 256 samples, 512 words, 15 ms. The ring takes 4 KiB of RAM. Halves shorter than 6 ms do not
compile, since the ring could then pause while a flash row is erased.

`start` claims the ring, opens the clocks, disables and resets the I2S, configures it, starts the ring and then the
I2S, so that the first word already finds the DMAC ready. The reset needs the generic clocks of both units (DS
29.9.1), so channel 0x24 of the unused unit is connected to the same generator. `stop` stops the ring, turns the
I2S off in its three writes, and then closes the clocks. The driver remembers the last write to `CTRLA`, so another
`stop`, or a `start` after one that failed, goes on from there and turns nothing on again.

After a pause of the ring the DMAC reads the word that waited in `DATA` at once, and the next word can come at any
time after it. DS 29.6.10 makes a second access a bus error while the first one still synchronizes. The general
rules for such registers (DS 14.3.2.3) say that a read does not start a synchronization. The board agrees with
these: pauses that end at any time in a word give no bus error (silicon revision D). If one came, `read` would
return `BusError`.

### Decimation

One FIR filter turns 64 bits into a sample: three moving averages of 64 bits in a row (sinc³, 190
taps, which fit in 24 bytes). A table per 4 bits holds the sum of their coefficients, so a sample is 48
lookups and additions and no multiplication. Bits are in table order after a word is received, so the
table rows are permuted instead of the bytes.

Compared with a model of a second-order modulator, a 1 kHz tone at half of full scale, noise in 0 to 8.5 kHz:

| Filter | Signal to noise | Aliases at rate − 1 kHz | At 6 kHz | Verdict |
| --- | --- | --- | --- | --- |
| 64-tap table of Adafruit's ZeroPDM | 49 dB | − 4 dB | − 0.5 dB | aliases pass almost unweakened |
| sinc¹, 64 taps | 28 dB | − 24 dB | − 1.8 dB | |
| sinc², 127 taps | 60 dB | − 48 dB | − 3.7 dB | |
| **sinc³, 190 taps** | **73 dB** | **− 72 dB** | − 5.5 dB | chosen |
| sinc⁴, 253 taps | 77 dB | − 97 dB | − 7.4 dB | a third more time for 4 dB |

The droop towards 6 kHz is accepted; a consumer that needs a flat response adds a short filter. Coefficients
are scaled to a sum of 2^18: with less, rounding them costs noise (2^16 gives 70 dB), and the largest table
entry still fits in 16 bits.

| Table | Size | Cycles per sample | Share of 48 MHz |
| --- | --- | --- | --- |
| **4 bits, 24 × 2 × 16 entries** | 1.5 KiB | 515 | 18 % |
| 8 bits, 24 × 256 entries | 12 KiB | 393 | 14 % |

The cycles are counted from the instructions of a `ReleaseSmall` build with the timing of the Cortex-M0+
and without flash wait states, for the filter alone. The whole `read`, with the high-pass, takes about 570
cycles per sample in the same count, 20 %, and 41 % if every instruction took twice as long. The self-test
measures it. The small table wins: 10 KiB of flash for 4 % of the CPU is a bad trade on this chip.

The filter needs the last 16 bytes before a half, which `read` keeps from the half before. After a gap they do
not belong to the new half, so its first two samples are wrong; the gap flag covers them.

The FIR's sum counts a 1 bit as plus and a 0 bit as minus its coefficient, so it lies between −2^18 and 2^18. A
one-pole high-pass removes the microphone's DC offset from it at that resolution. Then it is divided by 8 with
rounding, so that a stream of ones, before the high-pass acts, is full scale, and clamped to 16 bits. The
high-pass has its corner at about 20 Hz, so the microphone's offset fades out in the first 50 ms of samples.

### Phases

| Phase | Hardware | Entered by | Left by | Owner of the transition |
| --- | --- | --- | --- | --- |
| `off` | I2S off, clock stopped | reset, `stop`, `init` | `start` | foreground |
| `starting` | clock and ring run; halves are counted and dropped | `start` | the seventh half, 105 ms after `start`; the eighth is the first that `read` returns | foreground, in `read` |
| `recording` | clock and ring run | `read` | `stop`, an error | foreground; the ISR for an error |
| `faulted` | ring stopped | ISR | `stop` | foreground |

### Ownership

| Field | Written by | Read by | Guard |
| --- | --- | --- | --- |
| ring half | DMAC | `read`, while the DMAC fills the other one | `ended` before and after |
| `ended`: number of halves ended | ISR | foreground | aligned word, one writer |
| `pauses`: number of halves that began after a pause | ISR, before `ended` | foreground, after `ended` | aligned word, one writer |
| `taken`, the `pauses` seen, filter history (the last four words of the half before), high-pass state | foreground | foreground | none |
| `faulted` flag | ISR | foreground | aligned word |

### Events × phases

| Event | `off` | `starting` | `recording` | `faulted` |
| --- | --- | --- | --- | --- |
| Half ended | impossible | counted | counted; `read` takes it | impossible |
| The ring paused, since interrupts were masked for about a half or more | impossible | counted, and the count is not used | the ring goes on when the DMAC's handler has run, since the serializer's request stays until `DATA` is read (DS Table 29-4). The half that began after the pause sets the gap flag of its result. The words that `DATA` could not hold are a receive overrun as well, see below | impossible |
| `read` finds more than one new half | n/a | expected, and not counted as lost; the first result has the gap flag | the older ones are lost: count them, take the newest, set the gap flag of the result | n/a |
| The half was overwritten while `read` worked on it | n/a | n/a | seen by `ended` having moved on since the half's own end, because the DMAC then writes into it again: the samples are thrown away and leave no trace in the filter, the half is counted as lost, and `read` takes the newest one | n/a |
| Receive overrun (`RXOR1`) | impossible | cleared, not counted | `read` clears it, counts it, sets the gap flag of this result and the next: the word is missing in one of them | the words come without the ring, so the flag is set soon. `read` returns `BusError` before it looks at it, and nothing is counted. The next `start` resets the I2S |
| DMA error | impossible | `faulted` | `faulted` | impossible |

### Entry points × phases

| Call | `off` | `starting`, `recording` | `faulted` |
| --- | --- | --- | --- |
| `init` | runs; `NotSupported` on revision A, whose I2S does not work (ER 1.10.2), by `DSU.DID` | `Busy` | `Busy` |
| `start` | runs, or `NoChannel`, `Timeout` or the error of a clock channel that is taken, which leave it in `off`; panics without `init` | returns | `BusError` |
| `read` | `NotRunning` | waits for a half, decimates it, returns 256 samples and whether samples are missing before them; `Timeout` | `BusError` |
| `stop` | returns | ring off, then serializer, clock unit and I2S off, then the clocks. If one of them does not stop, it returns `Timeout`, or the error of the clock channel, and stays in its phase, so that another `stop` can try again | same |
| `status` | runs | runs | runs |
| `deinit` | runs | `Busy` | `Busy` |

`read` must be called every 15 ms to lose nothing, and takes about 3 ms of that, so a consumer has about 12 ms
per half. With interrupts masked it ends with `Timeout`.

## Timing budget

| Quantity | Value | Source | Used in |
| --- | --- | --- | --- |
| DMA deadline, microphone | 29 µs | the serializer holds one word, and the next arrives in 32 bits | priority level 2 |
| Interrupt delay allowed, microphone | one half, 15 ms | the ring would pause | 15 ms against 6 ms of a row erase |
| `GCLK_I2S` | at most 13 MHz | DS Table 37-7 | 1.09 MHz |
| Start-up of the microphone | 100 ms | CircuitPython's comment, 10 to 100 ms for this kind of part; assumption | seven dropped halves, 105 ms |

## Errata

| Item | Revisions | Handling |
| --- | --- | --- |
| 1.10.1, 1.10.7 receiving with slots under 32 bits | A to J; B to D | 32-bit slots |
| 1.10.2 I2S does not work | A | `init` returns `NotSupported` |
| 1.10.3, 1.10.4 reset and client mode | B | client mode is not used. If the reset leaves a `SYNCBUSY` bit set, `start` returns `Timeout` |
| 1.10.5 `CKEN0` stuck after a reset while enabled | B | `ENABLE` = 0 first |
| 1.10.6 PDM2 | B | normal receive mode |

## Prior art

- `port/nordic/nrf5x/src/hal/pdm.zig`: a double buffer that a peripheral fills. There the peripheral
  decimates.
- CircuitPython `PDMIn` and `AudioOut` for this chip: two linked descriptors in a circle, the clock limit and
  the start-up time. The [rings](samd21-dmac.md#rings) say why this driver does not link.
- Adafruit's ZeroPDM, used by their Circuit Playground library: receive in normal mode, 64 taps, polled bit by
  bit. The table above shows why its filter is not reused.

## Shared patterns

- [SAMD21 DMA controller](samd21-dmac.md): rings, priorities.

## Evidence

### Microphone

Host tests, `pdm_decimator.zig`: every table entry against the sum of its coefficients; all ones and all
zeros, through the FIR alone and as a decay to zero through the high-pass; the rounding; tones through a
second-order modulator at several levels, with the signal to noise ratio against a limit; the droop at 6 kHz
and an alias; the filter across a half boundary equals the filter over one long buffer.

Host tests, the driver over a register and ring model: every call in every phase; the order of clocks, reset
and ring; a `read` that is late, that is overtaken at any time, and that has interrupts masked; a ring that
pauses; an overrun; a DMA error in every phase; each step of `start` and `stop` failing; a ring and a clock
that do not stop. The model leaves the synchronization flag set when one write turns off more than one part
of the I2S.

`microphone_self_test` (magic `MI21`) runs on the board without wiring. `SERCTRL1.RXLOOP` connects
serializer 0 as transmitter to serializer 1 (DS 29.6.11), so a known bit pattern, among it a PDM tone made
at compile time, goes through clock, DMA ring and filter and is compared. The test sets this up itself, with
a second ring, so the driver has no option for it. It also checks the start-up time, the rate against
SysTick, the cycles of `read`, reads that are late or have interrupts masked, interrupts masked for longer
than two halves, a restart, and the real microphone in silence, whose samples must not be constant and not
be clamped.

The loop-back cannot show the order of the bits in a word: transmitter and receiver use the same one, and it
rests on DS 29.9.7.

The test has passed on a Circuit Playground Express with silicon revision D.

## Open questions

- Board: whether 100 ms is right for the start-up of the microphone.
- Board: whether the microphone's bit is stable at the rising edge of the clock, where the I2S samples
  (DS 29.6.6). It depends on how the board ties the microphone's select pin. Adafruit's library reads it in
  the same mode.
