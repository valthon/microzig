# nRF52840 peripheral drivers

Covers: port/nordic/nrf5x/src/hal.zig, port/nordic/nrf5x/src/hal/clocks.zig, port/nordic/nrf5x/src/hal/ecb.zig, port/nordic/nrf5x/src/hal/gpiote.zig, port/nordic/nrf5x/src/hal/nvmc.zig, port/nordic/nrf5x/src/hal/pdm.zig, port/nordic/nrf5x/src/hal/power.zig, port/nordic/nrf5x/src/hal/ppi.zig, port/nordic/nrf5x/src/hal/pwm.zig, port/nordic/nrf5x/src/hal/qspi.zig, port/nordic/nrf5x/src/hal/rng.zig, port/nordic/nrf5x/src/hal/rtc.zig, port/nordic/nrf5x/src/hal/saadc.zig, port/nordic/nrf5x/src/hal/temp.zig, port/nordic/nrf5x/src/hal/time.zig, port/nordic/nrf5x/src/hal/timer.zig, port/nordic/nrf5x/src/hal/wdt.zig, port/nordic/nrf5x/src/hal/drivers.zig, examples/nordic/nrf5x/src/selftest/timing.zig, examples/nordic/nrf5x/src/selftest/storage.zig, examples/nordic/nrf5x/src/selftest/analog.zig, examples/nordic/nrf5x/src/selftest/sense.zig, examples/nordic/nrf5x/src/selftest/circuit_playground.zig

## Purpose

Thin drivers for the nRF52840's timers, event routing, analog, flash and audio peripherals. Each one
wraps one peripheral: there is no scheduler, no allocator for timers or channels, and no background
work. This document gives what they have in common, who owns which instance, and how each gives DMA
memory back. The [port README](../../port/nordic/nrf5x/README.md) holds the drivers' usage and
limits, except for ECB and the clock and time functions, whose source comments do.

SPIM, TWIM and TWI are in [Base driver interfaces](base-interfaces.md), USB in [USB device
stack](usb-device.md), and the radios in [IEEE 802.15.4](ieee802154.md) and [Bluetooth
LE](nrf-ble.md). What is built on several of these drivers is in [PWM audio, addressable LEDs and
capacitive touch](nrf52840-pwm-audio-touch.md).

## Code map

All in `port/nordic/nrf5x/src/hal/`, exported from `hal.zig`.

| Kind | Files | API shape |
| --- | --- | --- |
| Timers | `timer.zig:Timer`, `rtc.zig:Rtc` | an enum value per instance; polled or interrupt |
| Event routing | `gpiote.zig:Channel`, `ppi.zig:Channel`, `Group` | an enum value per channel; `*_endpoint` functions give the register address to route |
| DMA streams | `pwm.zig:Pwm`, `pdm.zig:Pdm` | start, poll events, stop; PWM events can also raise an interrupt. Only `Pwm.wait_stopped` waits, up to the caller's limit |
| Blocking with DMA | `saadc.zig:sample_buffer`, `qspi.zig:QSPI`, `ecb.zig:encrypt_block` | returns once the DMA has finished; without that confirmation SAADC and QSPI return an error and keep the buffer, and ECB panics |
| Blocking without DMA | `nvmc.zig:Region`, `temp.zig:read`, `rng.zig:fill` | returns the result or a timeout |
| System | `clocks.zig`, `time.zig`, `power.zig`, `wdt.zig` | clocks, time base, sleep ([nrf52-fpu.md](nrf52-fpu.md#sleep)) and reset reason, watchdog |

`drivers.zig:InternalFlash` and `QspiFlash` put NVMC and QSPI behind the [key-value
store](kv-store.md).

## Resource ownership

The HAL does not record who uses an instance. An application picks its timers and channels, and
gives each one a single owner. What the HAL and the radios take first depends on the image:

| Resource | No radio | IEEE 802.15.4 only | BLE | BLE and IEEE 802.15.4 |
| --- | --- | --- | --- | --- |
| RTC0 | `hal.time` | `hal.time` | MPSL | MPSL |
| RTC1 | free | free | `hal.time` | `hal.time` |
| RTC2 | free | free | free | free |
| TIMER0 | free | free | MPSL | MPSL, and the driver in its slots |
| TIMER3 | free | radio driver | free | radio driver |
| TIMER1, TIMER2, TIMER4 | free | free | free | free |
| Free programmable PPI channels | 0–19 | 0–16 | 0–16 | 0–13 |
| EGU3 channel 15 | free | radio driver | free | radio driver |
| TEMP | free | radio driver | MPSL | MPSL |
| RNG | free | free after the radio's `init` | entropy pool | entropy pool |
| ECB | free | shared with the radio's enhanced MAC; each block runs with interrupts masked | MPSL | MPSL |
| Crystal clock (HFXO) | not counted, see below | radio driver keeps it on | MPSL | MPSL |
| NVMC write and erase | free | free, but it masks the radio's interrupts | compile error | compile error |

- **PPI channels 20–31 have fixed routes** between TIMER0, RTC0, RADIO, AAR and CCM (PS v1.11
  §6.16.1). Enabling one for its fork enables that route too, so leave them alone in an image with a
  radio.
- **BLE conflicts are refused; 802.15.4 conflicts mostly are not.** In a BLE image `Timer` has no
  `.timer0`, `Rtc` has no `.rtc1`, the clock, TEMP, RNG and NVMC-write functions are compile errors,
  and a PPI operation on a reserved channel resets the chip, because a channel number is only known
  at run time. Nothing stops an application from touching TIMER3 in an image with the 802.15.4
  driver, or channels 17–19 and TEMP in an 802.15.4-only image. A driver that gets its resources at
  compile time can refuse them there: `ppi.zig:Channel.is_reserved` knows the channels of every
  image, and `touch.zig:Sensor` checks them and TIMER3. The mechanisms and reasons are in
  [nrf-ble.md](nrf-ble.md#resource-ownership).
- **`rtc.zig` never offers RTC0,** which is the time base without BLE. PPI channels 28–31 depend on
  its compare 0, so they are of no use to an application.
- **The HFXO has no reference count without BLE.** The 802.15.4 driver starts it, and so does the
  application, for USB or for accurate TEMP readings. Drivers that stream through PWM only check
  that it runs. `clocks.hfxo.stop` turns it off for everyone. `lfclk.calibrate` stops it again only
  if it started it, so it runs before the others, in `hal.time.init`.
- **Interrupt vectors belong to the application,** except the time base's RTC and the radios' lines
  in `hal.zig:default_interrupts`. TIMER, RTC, GPIOTE and PWM can enable an interrupt at the
  peripheral; the application installs the handler and enables the line. The other drivers here are
  polled.

## Invariants

- **An interrupt handler reads an event back after it clears it** (PS v1.11 §6.1.8). Without the
  read, it can return before the clear reaches the peripheral and run again. `clear_compare`,
  `clear_event` and `clear_port` in TIMER, RTC and GPIOTE do this, and so does `take_event` in PWM
  and PDM. The time base's handler in `time.zig` does not.
- **DMA memory is data RAM.** PWM, PDM and SAADC check the caller's buffer and return an error.
  `Pwm.replace_words`, which an interrupt handler calls, leaves that to its caller. QSPI copies
  through a buffer in its handle, and ECB through its stack, so their callers can pass any memory.
- **A barrier orders memory against the DMA** (`dmb`): before the start task when the peripheral
  reads the memory, and after the event that gives it back when the peripheral wrote it.
- **A timeout does not prove that the DMA is done.** Memory goes back to the caller only on the
  hardware's confirmation. The next section gives, for each driver, what that is and what happens
  when it never comes.
- **TIMER compare channels are checked at compile time:** four on TIMER0–2, six on TIMER3–4 (PS
  v1.11 §6.30).
- **GPIOTE allows one channel per pin** (PS v1.11 §6.10.3). Configuring a second one returns
  `PinInUse`; the check and the configuration are one critical section.
- **A pin goes to GPIOTE event mode as an input,** not while it is driven. On a board, a pin that
  was still driven could fall early and without an event ([capacitive
  touch](nrf52840-pwm-audio-touch.md#touch)).
- **An errata workaround names its anomaly number in the code.** Some are left to the caller, in the
  function's comment: TIMER's extra current after STOP (78, `Timer.shutdown`), double triggers from
  fast GPIOTE edges (155), and register access while a routed RTC compare is pending (179).

## Design tables

### Giving DMA memory back

| Driver | The buffer is free | Deadline | No confirmation from the hardware |
| --- | --- | --- | --- |
| SAADC | on every return except `StopTimeout` | the caller's for the conversion, then a fixed one for the stop | `StopTimeout`: buffer reserved until reset. The peripheral stays enabled, so every later call returns `Busy` |
| QSPI | always the caller's own; the handle holds the DMA buffer | one per controller transaction and one per wait for the flash, from `Config`. A `program` or `erase` has several, so neither bounds the call | the handle is `faulted`: it and its buffer stay in place until system reset |
| ECB without BLE (with BLE, MPSL's service does the work) | on return (it is on the driver's stack) | a fixed number of polls | panic, because the stack frame cannot be kept |
| PWM | after STOPPED, or after SEQEND of a sequence that nothing replays | the caller's in `wait_stopped`; none when it polls | `Timeout` from `wait_stopped`; the caller keeps the buffers |
| PDM | after END and a later STARTED for another buffer that does not overlap it, or after STOPPED | none: the caller polls | the caller keeps the buffers |

A QSPI flash that stays busy is a different case. `wait_flash_ready` also returns `Timeout`, but the
handle's `state` stays `.active`, and the caller can wait again. With `.faulted` it cannot. READY
only says that an erase was sent (PS v1.11 §6.19.4), so `program` and `erase` also poll the flash's
own busy bit.

### PDM handle

| Call | `idle` | `running` | `stopping` | `closed` |
| --- | --- | --- | --- | --- |
| `start` | to `running` | `Busy` | `Busy` | `Closed` |
| `queue_buffer` | `NotRunning` | next buffer set | `NotRunning` | `NotRunning` |
| `request_stop` | nothing | to `stopping` | nothing | nothing |
| `take_event(.stopped)`, event latched | to `idle` | to `idle` | to `idle` | false |
| `deinit` | to `closed` | `Busy` | `Busy` | success |

A replacement buffer must have the length given to `start`. The address and count registers cannot
be written together, so a changed count could pair with the old address. If the caller queues too
late, the hardware fills the same buffer again; `queue_buffer`'s comment gives the reuse rule.

### PWM start

`start` returns `MissingSequence` if its slot has no sequence, or if the other slot has none and the
loop count and shortcuts let the hardware reach it: DMA would then run from a stale address.
`request_stop` clears the shortcuts first, so that a loop cannot restart the output. The caller then
waits for STOPPED, for example with `wait_stopped`, before `deinit` or another `start`; neither
checks.

Three calls let an interrupt handler keep a loop going. `replace_words` points a slot at another
buffer of the same length with one register write, so the DMA takes the old buffer or the new one.
After a stop, `set_shortcuts` puts back what `request_stop` cleared, and `restart` starts a slot
without the checks of `start`. [PWM audio](nrf52840-pwm-audio-touch.md) uses all three.

### Flash writes with NVMC

`Region` accepts only addresses inside the interval that the caller reserved. Each operation runs
with interrupts masked, a page erase included. A pending power-fail warning refuses the operation.
The driver turns the power-fail comparator off before a write or erase (anomaly 242), and back on
only once NVMC is confirmed idle in read mode. If a wait for NVMC times out in between, the
operation returns an error with the comparator still off, and NVMC may still be in write or erase
mode. An error before the comparator is turned off changes nothing.

`write_word` programs only a word that reads erased, and checks the result. `program_word` programs over
whatever the word reads and does not read it back, as the backend contract of the
[key-value store](kv-store.md) asks.

## Prior art

- nrfx: the QSPI disable sequence (anomalies 122 and 208) and the wait after stopping the HFXO
  follow it.
- [ESP shared registers](esp-shared-registers.md): the ESP HAL needs atomic updates for registers
  with several owners. Here the shared enables (PPI channels, RTC events and all interrupts) have
  set and clear registers. TIMER shortcuts do not, so that update is in a critical section.
- [RP2xxx PIO](../../port/raspberrypi/rp2xxx/src/hal/pio/common.zig): claims state machines at run
  time. The nRF drivers have no such record.

## Evidence

- Reserved PPI channels: "ppi: public Channel operations reset for 17-31 in a BLE image" and "ppi:
  public Group.set_channels resets for masks touching 17-31" in `ppi.zig`, and for `is_reserved`
  "ppi: the channels reserved in each kind of image". The missing enum values
  and compile errors: `examples/nordic/nrf5x/src/compile_error/ble_ownership.zig`.
- ECB retries and DMA release: the two "ECB …" tests in `ecb.zig`.
- Hardware, on a XIAO nRF52840 Sense with no wiring: `selftest/timing.zig` (TIMER, RTC compare,
  GPIOTE, PPI with fork and group), `selftest/storage.zig` (NVMC, QSPI), `selftest/analog.zig`
  (SAADC, TEMP, RNG, reset reason, watchdog status) and `selftest/sense.zig` (PWM timing and end
  levels, PDM microphone).
- Hardware, on an Adafruit Circuit Playground Bluefruit: `selftest/circuit_playground.zig` (SAADC with
  two sensors, PDM reusing buffers in one long recording, QSPI).

## Open questions

- The 802.15.4 driver's TIMER3 is not guarded in any image, and its PPI channels and TEMP are not
  guarded without BLE.
- The timeout paths inside `saadc.zig`, `qspi.zig` and `nvmc.zig` have no test.
- Without BLE, `time.zig:sleep_ms` multiplies in 32 bits, so a sleep of more than about 71 minutes
  overflows ([#246](https://github.com/valthon/microzig/issues/246)).
- `hal.time` uses the RC oscillator without BLE, calibrated once at start, even on a board with a
  32.768 kHz crystal. Later temperature changes are not corrected.
- SAADC, TEMP, RNG, WDT and the reset reason in `power.zig` are written for the nRF52840 but do not
  refuse other chips.
- The CryptoCell has no driver ([#187](https://github.com/valthon/microzig/issues/187)).
