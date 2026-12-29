# SAMD21 audio

Covers: port/microchip/samd21/src/hal/pdm_microphone.zig, port/microchip/samd21/src/hal/pdm_decimator.zig, examples/microchip/samd21/src/microphone_self_test.zig, examples/microchip/samd21/src/sound_level.zig, port/microchip/samd21/src/hal/dac_audio.zig, examples/microchip/samd21/src/audio_self_test.zig, examples/microchip/samd21/src/tune.zig

Citations are those of [`samd21.md`](samd21.md): "DS" is the data sheet DS40001882L, "ER" the silicon
errata DS80000760M, both for device variant A. Times are at the nominal 48 MHz unless said otherwise.

## Purpose

Drivers for sound share one shape. The DMAC runs without end through a buffer of two halves (a *ring* of
[`hal.dmac`](samd21-dmac.md)), and the CPU works on the half that the hardware does not use.

- `dac_audio.Output`: plays 16-bit mono samples through the DAC on pad A0 and the board's speaker. Samples
  come from `drivers/src/audio/sample_queue.zig`.
- `pdm_microphone.Microphone`: records the board's PDM microphone and gives 16-bit mono samples at 17 kHz.

Nothing here decodes files, mixes, changes rates, or drives the I2S pins for other devices. There is no stereo
and no second microphone.

## Code map

- `hal/dac_audio.zig:Output(options)`: `init`, `start`, `write`, `flush`, `stop`, `status`, `deinit`, as
  the nRF52840's `pwm_audio.Output`. Options: `rate_hz`, `frames` per half, `queue_frames`, the amplifier's
  enable pin as a `Digital_IO` with its active level or null, and `settle_ms`.
- `hal/dac_audio.zig:Engine(Io, …)`: the output's state machine, which host tests run on a model.
- `hal/pdm_microphone.zig:Microphone(options)`: `init`, `start`, `read(*[frames]i16, timeout)`, `stop`,
  `status`, `deinit`, and the comptime numbers `clocks_per_sample` and `rate_hz`, which is rounded. Options:
  clock generator, its divider, `frames` per half. The pins are fixed, since the board has no other choice.
- `hal/pdm_microphone.zig:Engine(Io, …)`: the state machine, which host tests run on a model.
- `hal/pdm_decimator.zig:Decimator`: bits to samples. Pure, tested on the host.

## Invariants

- **The sample rate is made by hardware.** How late an interrupt runs never shifts a sample. The microphone's
  rate comes from the I2S clock.
  The output's comes from TC5.
- **A half belongs to the CPU while `on_half` runs.** The output fills it there, and the DMAC can't use it before
  that is done. The microphone's `read` works on it later, until the next interrupt. It checks after its work, by
  the count of ended halves, that this is still so. If not, it counts a lost half; it does not hide it.
- **A half is longer than the longest time without interrupts.** Erasing a flash row masks them for up to
  6 ms (DS Table 37-45).
  The output needs at least 7.5 ms per half at the fastest clock, checked at compile time.
- **The amplifier is on only while the DAC holds a level or plays.** It is off before the
  CPU writes to the DAC, and stays off if a step fails.
- **No standby while the DAC holds its level.** It is off there (DS 35.6.6), and without a switch for the amplifier
  that is heard. `init` holds one off and `deinit` releases it, also if the DAC's clock does not stop
  ([low power](samd21-low-power.md#holds)). The microphone holds nothing: its DMA ring is enabled while it runs.
- **Decimation runs in the foreground**, in `read`. It takes more than a millisecond per half, and a handler
  of that length would lose UART characters and infrared bits, since all handlers but USB's have one priority.
- **The I2S is disabled when it is reset** (ER 1.10.5): a reset of the chip leaves it so, and `start` turns off
  what an earlier `start` or `stop` left on. Its registers are not touched while their
  `SYNCBUSY` bit is set: such an access is a bus error (DS 29.6.10).
- **The I2S goes off in three writes to `CTRLA`**: the serializer, then clock unit 0, then `ENABLE`, each
  synchronized before the next. One write for all of them leaves `SYNCBUSY.SEREN1` set for ever, measured on
  silicon revision D. The data sheet and the errata do not mention it. To turn on, one write is enough.
- **The CPU has to run once in every half.** A ring goes on by itself for one half, and then waits until the
  DMAC's handler has run ([rules](samd21-dmac.md#rules)). A longer time without interrupts makes a gap, and
  the output's `pauses` or the microphone's next result says so.
- **The ring stops before the I2S or TC5 does**, and starts before it, as the rules of a ring ask.

## Output

### Path

    write -> SampleQueue -> on_half: take, offset -> ring half
          -> DMAC, one beat per TC5 overflow -> DAC.DATA -> pin

- TC5 runs in match-frequency mode, `CC0` = clocks per sample − 1. The DMAC's trigger is its overflow (0x1E,
  DS 20.8.19), since `MC0` triggers only once (ER 1.17.3).
- A half-word beat to `DAC.DATA` starts a conversion (DS 35.6.2.4). `CTRLB.LEFTADJ` takes the ten bits
  from the top of the half-word, so a sample needs only its sign bit inverted: `sample ^ 0x8000`.
- **The rounding error is carried on.** The DAC drops the lower six bits of a sample. The handler keeps them and
  adds them to the next sample, so that the average is exact and most of the error of a sound moves to high
  frequencies, which a small speaker plays weakly. Without this, the error of a quiet tone is a buzz at
  multiples of its frequency. A sum above full scale stays there. While samples are zero the error does not change, so the DAC does not move.
- The handler works in the ring itself and needs no other buffer, since the half is its own until it returns.
- The other path, a timer event to `DAC.START` with `DATABUF` refilled at `EMPTY`, is what CircuitPython uses.
  It uses the timer's overflow event, which can be spurious on revisions A to D (ER 1.17.1), and an event
  channel. The time from overflow to conversion differs by at most the DMAC's wait for a beat, under a
  microsecond.
- The reference is the analog supply. `EOEN` drives pad A0.

### Rate

`clocks = round(48 MHz / rate)`. Exact for 8, 16, 32 and 48 kHz and within 60 ppm at 11.025 and 22.05 kHz, 400
ppm at 44.1 kHz. An error above half a percent does not compile. 2816 clocks give the microphone's rate
exactly, so a recording plays back at its own speed: `rate_hz` accepts `Microphone.rate_hz` through the option
`clocks_per_sample` instead, from the constant of the same name.

`frames` defaults to the smallest power of two that lasts 8 ms: 128 at 16 kHz, 512 at 48 kHz. Memory for the
default at 16 kHz is 512 bytes of ring and 1024 bytes of queue (512 samples, 32 ms). A queue that is shorter
than a half does not compile, and neither does a sample of less than 960 clocks, 50 kHz: the hand-over of a
[ring](samd21-dmac.md#timing-budget) is tested up to that rate. The DAC itself could go to 350 ksps.

### Phases

| Phase | Hardware | Entered by | Left by | Owner of the transition |
| --- | --- | --- | --- | --- |
| `off` | DAC and TC5 off, amplifier off | reset, `deinit` | `init` | foreground |
| `ready` | DAC holds mid-scale, timer stopped, amplifier off | `init`, `stop` | `start`, `deinit` | foreground |
| `settling` | ring runs with silence, amplifier off, queue untouched | `start` | the settle time, inside `start` | foreground |
| `playing` | ring runs, amplifier on | `start` | `stop`, a DMA error | foreground; the ISR for an error, by the `failed` flag |
| `faulted` | ring stopped by an error, timer stopped by the ISR, amplifier as it was, DAC holds the last sample | ISR | `stop` | foreground |

An error cannot switch the amplifier off itself: a `Digital_IO` may be an expander on a bus, and the ISR must
not use one. The held level is silent.

### Ownership

| Field | Written by | Read by | Guard |
| --- | --- | --- | --- |
| queue head; queue tail and the value where a fade starts | foreground; ISR, and the foreground's `discard` while no ring runs | both | inside `SampleQueue` |
| ring half | ISR, in `on_half`; foreground before the ring starts | DMAC | the ring arms the half's channel after `on_half` |
| `released` | foreground, after the amplifier is on | ISR | aligned word, one writer |
| `ended` counter, `pauses` counter, `failed` flag | ISR; foreground before the ring starts | foreground | aligned words, one writer |
| `residue`: the rounding error of the last sample | ISR; foreground before the ring starts | ISR | none |
| `CTRLA` of TC5 | foreground; ISR after an error | hardware | order: an error needs a beat, so none comes before the timer runs, and the foreground writes again only after the ring has stopped |
| `phase` | foreground | foreground | none: `playing` with `failed` set is `faulted` |
| `ring`, `dac_clock_open`, `underruns_before` | foreground | foreground | none |

### Events × phases

| Event | `off`, `ready` | `settling` | `playing` | `faulted` |
| --- | --- | --- | --- | --- |
| Half played | impossible | fill it with silence; count the half | `take` from the queue into it; count the half | impossible |
| Queue runs dry | n/a | n/a | the samples fade to zero, which is mid-scale; one underrun per half | n/a |
| The ring paused, since the handler was not done with one half when the other one ended | n/a | count `pauses` | the DAC holds the last sample until the handler has run, and the queue goes on where it was. No sample is lost, and at most the first one of a half is played twice. `pauses` counts it at the end of the half that began late. The hold is heard as a click | n/a |
| DMA error | impossible | to `faulted`; `start` returns `BusError` with the amplifier off. After its last look at the flag it switches the amplifier on and succeeds, and the next call shows the error | to `faulted` | impossible |
| Half played while `stop` stops the ring | n/a | n/a | `Ring.stop` discards it, in its own critical section | n/a |

### Entry points × phases

| Call | `off` | `ready` | `playing` | `faulted` |
| --- | --- | --- | --- | --- |
| `init` | runs; an error leaves everything off, except a DAC clock that does not stop | returns | `Busy` | `Busy` |
| `write` | returns 0 | runs: queues ahead of `start` | runs, returns how many fitted, never waits | returns 0 |
| `start` | `NotReady` | runs; `NoChannel`, `Timeout`, the error of a clock channel that is taken or the amplifier's error leave it in `ready` with the queue as it was, `BusError` in `faulted`. If the ring, the timer or the DAC does not answer after that either, nobody gets the ring again | `Busy` | `BusError` |
| `flush(timeout)` | returns if the queue is empty, else `NotPlaying` | same | waits until the queue is empty and two more halves have ended, so that the last sample was heard; or `Timeout` | `BusError` |
| `stop` | returns | returns | runs, drops what is queued. If the ring, the timer or the DAC does not answer, it returns `Timeout` and stays in its phase, so that another `stop` can try again | same |
| `status` | runs | runs | runs | runs |
| `deinit` | returns | runs, drops what is queued. If the DAC's clock does not stop, it returns `Timeout` in `off`, and the bus gate stays open (ER 1.5.1) | `Busy` | `Busy` |

`settling` is not in the table: it exists only inside `start`. All calls belong to the foreground.

### No pop

1. `init`: amplifier off, its level before its direction, then the DAC on at mid-scale. The reset leaves the amplifier's pin pulled up
   ([`samd21.md`](samd21.md)), so an image that never plays drives it low itself.
2. `start`: the ring plays silence. After `settle_ms`, in which the coupling capacitor charges, the amplifier
   goes on, and only then does the ISR take from the queue. The first sample follows one to two halves later.
3. `stop`: amplifier off, `settle_ms`, ring off, then the timer, DAC back to mid-scale. It stays there, so the
   next `start` meets a charged capacitor.
4. `deinit`: the DAC goes off with the amplifier already off.

If the amplifier cannot be switched, `start` ends in `ready` with that error. `stop` goes on and returns the
error at the end.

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

## Playing and recording together

Both rings, their triggers and their clocks are independent, so the two drivers start and stop in any order. Together
they use both rings of `hal.dmac`, and another `claim_ring` returns `NoChannel`. `start` and `stop` of the output
wait for `settle_ms`, by default longer than a half of the microphone's ring, so a recording that runs meanwhile
loses samples, and `read` reports that. What a program with USB has to know is in [SAMD21
USB](samd21-usb.md#beside-the-speaker-and-the-microphone).

CPU time is about 20 % for the microphone, and up to 2 % for the output at 16 kHz.

## Timing budget

| Quantity | Value | Source | Used in |
| --- | --- | --- | --- |
| Conversion time of the DAC | 350 ksps, 2.9 µs | DS Table 37-33 | far below the shortest sample, 20 µs |
| Sample period | 960 clocks or more, 20 µs | [triggers of a ring](samd21-dmac.md#timing-budget) | a shorter one does not compile |
| DAC output range | 0.05 V to supply − 0.05 V | DS Table 37-32 | the loudest samples clip slightly |
| DMA deadline, output | one sample period | one request is kept (DS 20.6.2.6) | priority level 2 |
| DMA deadline, microphone | 29 µs | the serializer holds one word, and the next arrives in 32 bits | priority level 2 |
| Refill of 128 samples (16 kHz) | 120 µs, and 155 µs when the queue is empty and the samples fade | 46 and 58 cycles per sample with the entry of the interrupt, counted from the instructions of a `ReleaseSmall` build without flash wait states | below two UART characters at 115200 baud (174 µs); the self-test measures both. After a pause one entry refills both halves |
| Refill of 256 samples (22.05 kHz) and of 512 (48 kHz) | 245 to 310 µs, 490 to 620 µs | same | above that limit: a program that receives on a UART at 115200 baud stays at 16 kHz or below |
| Interrupt delay allowed, output | one half less the refill | the ring would pause | 8 ms against 6 ms of a row erase. Two erases in a row are safe: the handler runs between them |
| Interrupt delay allowed, microphone | one half, 15 ms | the ring would pause | 15 ms against 6 ms of a row erase |
| `GCLK_I2S` | at most 13 MHz | DS Table 37-7 | 1.09 MHz |
| Start-up of the microphone | 100 ms | CircuitPython's comment, 10 to 100 ms for this kind of part; assumption | seven dropped halves, 105 ms |
| Settling of the speaker path | open | depends on the board's capacitor | `settle_ms`, default 50 |

## Errata

| Item | Revisions | Handling |
| --- | --- | --- |
| 1.6.1 DAC `EMPTY` after standby | A to J | `DATABUF` is not used |
| 1.10.1, 1.10.7 receiving with slots under 32 bits | A to J; B to D | 32-bit slots |
| 1.10.2 I2S does not work | A | `init` returns `NotSupported` |
| 1.10.3, 1.10.4 reset and client mode | B | client mode is not used. If the reset leaves a `SYNCBUSY` bit set, `start` returns `Timeout` |
| 1.10.5 `CKEN0` stuck after a reset while enabled | B | `ENABLE` = 0 first |
| 1.10.6 PDM2 | B | normal receive mode |
| 1.17.1, 1.17.3 TC events, TC compare trigger | A to D; A to F | overflow as DMA trigger |

## Prior art

- `port/nordic/nrf5x/src/hal/pwm_audio.zig` and its
  [design](nrf52840-pwm-audio-touch.md):
  the calls, the settle time before the amplifier, `released`, and the counters. Simpler here: the ring itself
  pauses and goes on when a refill is late, so there is no `resyncing` and no sample is dropped.
- `port/nordic/nrf5x/src/hal/pdm.zig`: a double buffer that a peripheral fills. There the peripheral
  decimates.
- CircuitPython `PDMIn` and `AudioOut` for this chip: two linked descriptors in a circle, the clock limit and
  the start-up time. The [rings](samd21-dmac.md#rings) say why this driver does not link.
- Adafruit's ZeroPDM, used by their Circuit Playground library: receive in normal mode, 64 taps, polled bit by
  bit. The table above shows why its filter is not reused.

## Shared patterns

- [SAMD21 DMA controller](samd21-dmac.md): rings, priorities.
- [SAMD21 infrared](samd21-infrared.md): the table of timers.
- [Base driver interfaces](base-interfaces.md): `Digital_IO` for the amplifier.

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

The last step plays a tone on the speaker and records it with the microphone, both on the same board, and compares
the level at the tone's frequency with that beside it. It makes a short sound. This also covers the amplifier and
both rings at once, and it shows whether the microphone's bits are valid at the rising edge of the clock, where the
I2S samples (DS 29.6.6). That depends on how a board ties the microphone's select pin.

The test has passed on a Circuit Playground Express with silicon revision D, so there the rising edge is right.

### Output

Host tests over a register and ring model: `start`, `stop` and `deinit` in every phase; the order of amplifier,
DAC, timer and ring; an amplifier that cannot be switched; the rounding; a ring that pauses at any end; `flush` with the last
sample in either half; an error in every phase, and an error or the end of a half at each access of `start`
and `stop`; each step of `init`, `start` and `stop` failing; a DAC clock that does not stop.

`audio_self_test` (magic `DA21`) runs on the board without wiring and with the amplifier off. It checks the DAC's
level through the ADC's internal input ([`samd21-adc.md`](samd21-adc.md)) at rest, during a sound and after it;
the time of many halves against SysTick; when `flush` returns; the time of a refill; that nothing pauses while
the test erases and programs flash, and that one pause is counted after masked interrupts; `stop` and restart; and
a restart while the other ring runs. It has passed on a Circuit Playground Express with silicon revision D.

Unproven by it: how it sounds, the amplifier, the absence of a pop, and the frequency response. The example
`tune` is for the ear. On the same board a listener heard the tune with some static, and nothing worse.

## Open questions

- Board: the shortest settle time that avoids a pop.
- Board: whether 100 ms is right for the start-up of the microphone.
- A portable audio output interface over this driver and the nRF52840's: the calls match, and the first
  consumer that has to run on both defines it.
