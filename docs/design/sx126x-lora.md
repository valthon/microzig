# SX126x LoRa radio and the STM32WLE5's built-in one

Covers: drivers/src/wireless/sx126x.zig, drivers/src/wireless/sx126x_test.zig, port/stmicro/stm32/src/hals/STM32WLE/subghz.zig, port/stmicro/stm32/src/boards/WIO_E5_DEV.zig, examples/stmicro/stm32/src/wio_e5/lora.zig

Sources: "RM" is RM0461 Rev 11, "DS" DS13105 Rev 12, "ES" ES0506 Rev 5, "AN" AN5457 Rev 3, "SX" Semtech's SX1261/2 data sheet Rev 1.2,
and "CFR" title 47 of the US Code of Federal Regulations.

## Purpose

Sends and receives single LoRa packets with a radio of Semtech's SX126x family. The first one is the radio inside
the STM32WLE5, on the [Wio-E5 Development Kit](stm32wle5.md), and it is the only one covered here. The same radio exists as
a separate chip on an SPI bus, so the driver is kept free of port code and the port supplies the connection. A separate chip
also has errata of its own (SX chapter 15), and maybe a crystal instead of a TCXO, or an antenna switch on its DIO2 pin. That is
added with the first board that has one.

The driver covers LoRa modulation with every spreading factor and bandwidth of the chip and coding rates 4/5 to 4/8, channel activity
detection, signal strength, sleep and time on air. It does not cover FSK, the radio's own receive duty cycle (its timer is
wrong, ES 2.2.19), the low-power amplifier, or any protocol above a packet: addresses, acknowledgments,
retries, channel hopping and LoRaWAN belong in a layer above.

An image that does not name the driver contains nothing of it, and the HAL does not touch the radio. Only the
STM32WLE5 has the LoRa modem (RM 4.3.1). On an STM32WLE4 the port's part is a compile error.

## Code map

- `drivers/src/wireless/sx126x.zig:SX126x`: the driver, generic over the connection.
- `drivers/src/wireless/sx126x.zig:time_on_air_us`: how long a packet occupies the channel.
- `port/stmicro/stm32/src/hals/STM32WLE/subghz.zig:Connection`: SUBGHZSPI, reset, busy and interrupt line,
  generic over the board's antenna switch and supplies.
- `port/stmicro/stm32/src/boards/WIO_E5_DEV.zig:Radio`: the driver with this board's connection.
- `examples/stmicro/stm32/src/wio_e5/lora.zig`: prints what it receives, and sends when a button is pressed.
- `drivers/src/wireless/sx126x_test.zig`: the host tests and the model of the radio.

## Decisions

| Topic | Pick and reason |
| --- | --- |
| Execution | Polled, with no interrupt handler. LoRa events are milliseconds apart, and without a handler no state is shared between contexts. The radio's interrupt line only tells `poll` that there is something to read. |
| Asynchronous | An operation starts, and `poll` later returns its one result. Nothing in the driver waits for a packet. |
| Receiving | One operation, `listen`. The radio receives one packet and stops, and `poll` starts it again after reading the packet. The radio's continuous mode has no gap, but stores packets one after another in a ring of 256 bytes. A late reader then gets a packet overwritten by the next one, with nothing to show it. Here a late reader misses a packet, but never gets a damaged one. |
| No receive timeout | The caller knows how long it wants to listen, and calls `stop`. The radio's own timer would add races between its end and a packet's, a different rule for packets without header, and the correction of ES 2.2.17. |
| Bad header | Restarts the reception. On the board the radio goes on receiving after a bad header, but the manual does not say so. Stopping it, looking for a finished packet and starting again is right in both cases. It cuts off a packet that began after the bad header and has not ended, which is a missed packet like any other. |
| Length of the gap | Between two packets the radio stays in frequency synthesis mode, with the PLL locked, so it receives again within microseconds instead of milliseconds (RM Table 25). |
| Bytes to the radio | By CPU. The largest packet takes less than 0.2 ms at 12 MHz, so DMA would add an owner and an interrupt for little. |
| Power amplifier | High power, the one output the module wires, always at the setting for +22 dBm: duty cycle 4, size 7 (RM Table 27). The settings for less power need another output filter (SX 13.1.14.1). RM 4.8.4 asks for a duty cycle below 4 and contradicts its own table. ST's application note and Semtech both allow 4 ("must not be higher than 0x04", AN; SX 13.1.14.1), and ST measures with it at +22 dBm (AN A.1.1). Lower power changes only the power parameter, −9 to +22 dBm. The kit's module is the Wio-E5-HF, which Seeed's data sheet gives +22 dBm at both 868 and 915 MHz; one table there lists 14 dBm at 868 MHz, the figure of the LE version. |
| Regulator | The radio's step-down converter on this board, as in Zephyr's board description. Seeed's receive current is only reachable with it. The driver's default is the linear regulator, since a board without the inductor cannot run the converter. |
| Coding rate 4/4 | Not offered. It is a setting of the chip without error correction, but SX 6.1.4 gives the time on air only for 4/5 to 4/8, and the transmit timeout depends on that time. |
| Sync word | One of a fixed list: `private` (0x12), `public` (0x34) and `meshtastic` (0x2B). RM 4.10.33 lists the values of the first two and calls all others reserved. The third is in use on this very chip: Meshtastic's firmware has a port for the Wio-E5 and sends it. A free byte would promise values nobody has tried. The list grows with evidence of the same kind. |
| Configuration after sleep | Written again in full. The radio keeps only part of it (SX 9.6), and the full set takes well under a millisecond. |

## Connection

`SX126x(comptime Connection: type)` needs the following.

| Declaration | Meaning | STM32WLE5 |
| --- | --- | --- |
| `acquire()`, `release()` | claims the radio for one driver. A second claim fails | one flag for the one radio |
| `transfer(write, read)` | one exchange with chip select low from first to last byte: `write`, then `read` | SUBGHZSPI, chip select in PWR_SUBGHZSPICR. Waits are bounded by a loop count |
| `is_busy()` | the radio does not accept a command. Valid from the end of `transfer` on | PWR_SR2.RFBUSYS. It rises up to 600 ns after chip select (RM 4.7.8), so `transfer` returns only after that time, which it measures in CPU cycles and not with the driver's clock. Not RFBUSYMS: it stays set after a transfer that starts no work, such as Get_Status |
| `hold_reset()` | the radio is in reset when it returns, and stays there | RCC_CSR.RFRST set, wait for RFRSTF (RM 6.1.4), bounded by a loop count |
| `release_reset()` | ends the reset. The radio then starts up by itself | resets SUBGHZSPI, since a failed transfer may have left it busy, and sets it up again, then RFRST cleared, wait for RFRSTF to clear, bounded likewise |
| `select(low)` | chip select without a transfer, to start or wake the radio. The driver times it | PWR_SUBGHZSPICR |
| `take_interrupt()` | true if the interrupt line was high since the last call. May be true for nothing, never false for an event that `poll` has not read | pending bit 50 of the NVIC, read and cleared. The interrupt stays disabled. While the line is high the bit sets itself again within microseconds, so a later call finds it. EXTI line 44 is unmasked, as in Zephyr |
| `power_tcxo()` | gives the TCXO its supply from the radio. The driver calls it after Set_TcxoMode has set the voltage, and before any command that starts the oscillator. Nothing to do if it is already on | RCC_CR.HSEBYPPWR, which hands PB0 to the regulator. An error if HSEON or HSERDY is set, because the bit cannot be written then (RM 6.4.1) |
| `set_antenna(off, receive, transmit)` | the antenna switch. Has taken effect when it returns | board function |
| `options` | TCXO voltage and startup time, regulator, frequency range: the lowest and the highest carrier frequency, both allowed, with no gaps | from the board. On the Wio-E5: 863 to 928 MHz |

`transfer` and the resets can fail. Their error set is part of the driver's.

The range of the Wio-E5 is that of the regional plans that Seeed lists for the board, from the lower end of EU868 to the upper end of US915
and AU915, IN865 included. It limits the carrier frequency, not the edges of the signal. Seeed's own measurements cover 868 to 928 MHz.
Below that, support rests on the list alone.

On the Wio-E5 module the switch receives with PA4 high and PA5 low, and transmits with PA4 low and PA5 high (Seeed's
wiki). `off` is both low.

On the STM32WLE5 the connection keeps the SPI clock at or below 16 MHz (RM 6.2.13): PCLK3 divided by 2 up to 24 MHz, by 4 above. At 32 MHz a
divider of 2 would only do if MSI never ran fast (DS Table 63). The TCXO's voltage has to be set before its supply is turned on (RM 6.2.1),
and only the driver knows when that is done, so `acquire` leaves the supply alone. Once on, it stays on until the CPU resets: the radio
alone decides when its regulator runs. The HAL never turns HSE on for the CPU ([port design](stm32wle5.md#decisions)).

The interrupt line does not wake the CPU. A caller that sleeps between calls of `poll` wakes itself, for instance with a timer.
Sleeping until the radio has something, and the Stop modes, need an interrupt handler and are not covered.

## Interface

| Call | Result |
| --- | --- |
| `init(clock, config)` | Checks the [configuration](#rules-of-the-modem), then claims, resets, calibrates and configures the radio. `error.InUse` if another driver has it. After an error of the radio the claim is held and `restart` tries again |
| `restart(config)` | The same without the claim: the way out of any failure. During an operation it is refused, so that it cannot drop a result. `stop` comes first: it returns the result, or fails and leaves `failed`, from which `restart` runs |
| `configure(config)` | New channel, modulation, packet format and power. It calibrates the image rejection and then checks Get_Error, which must be zero. The channel may be one that can only be received on. Repeat it after the temperature changes by more than 20 °C (RM 4.7.3) |
| `transmit(payload)` | Starts sending 1 to 255 bytes. The payload is copied before it returns. `error.ReceiveOnly` on a channel less than 1.5 MHz from a multiple of 32 MHz (ES 2.2.14) |
| `listen()` | Starts receiving packets until `stop`. A caller that wants one packet stops after the first, and one with a time limit stops when it is over. A packet still arriving is then cut off |
| `detect_activity()` | Starts looking for a LoRa signal on the channel. SF7 to SF12 only: ST gives no settings for SF5 and SF6 (RM Table 28), and they get `error.Unsupported` |
| `poll(buffer)` | The next event, or null. An event can be the last one: if the radio failed right after it, the next call gives `error.Failed`. The caller owns `buffer`, 255 bytes, which then holds the payload |
| `stop(buffer)` | Ends any operation. Returns its result if it had already finished, unless the radio fails before the result is read |
| `rssi()` | Signal strength on the channel now |
| `sleep()`, `wake()` | Lowest power, and back. `sleep` returns once the radio is asleep, after about a millisecond |
| `deinit()` | Radio in reset, antenna off, claim released. Fails if the reset does, and during an operation, for the same reason as `restart`. Does nothing without the claim |

Events: `sent`, `packet` (length, RSSI, SNR, signal RSSI), `corrupt` (a packet with a bad CRC, or without the CRC
that the configuration has, with the same signal values), `timed_out` (a transmission that the radio gave up), `activity` (true or false). Bad headers are not reported.

## Invariants

- One context calls the driver. It has no locks. One driver owns a radio from `init` to
  `deinit`, also after an error. A driver without the claim never touches the radio.
- The amplifier never drives an open switch: the antenna is switched to transmit before Set_Tx, and away from it
  only when the radio has left transmit mode or is in reset. A reset of the CPU releases
  the pins and also puts the radio in reset, where it stays until the driver releases it (RM 6.4.31).
- Every transmission ends without software. Set_Tx always carries a timeout, longer than the packet's time on
  air. `transmit` rejects a packet whose timeout would not fit the radio's 24-bit timer. This holds when
  the CPU hangs.
- After an error of the radio or the connection, the radio is in reset, the antenna off and the phase `failed`. Only `restart` and `deinit` leave
  that state. A refused call (`Busy`, `InUse`, `Off`, `Failed`, `NotReceiving`, `ReceiveOnly`, `Unsupported`, `InvalidConfig`, a wrong length)
  changes nothing.
- If the radio does not confirm its reset, it may still transmit. The caller gets the connection's error for that, in place of the error
  before it, or from `restart` or `deinit` if the call had a result to return. The antenna switch then stays where it is, the reset
  stays requested, the claim stays held, and `restart` and `deinit` try again. So no other driver gets a radio in an unknown state.
- No command goes out while the radio is busy, except the wake from sleep. Every wait for busy has a deadline.
- The end of busy means that the radio takes the next command, not that the last one worked (RM 4.7.8). So after every command, and after
  every read of a register, of the buffer, of the errors and of a packet's place and signal, the driver reads Get_Status. A command status of 3, 4 or 5 (RM 4.8.5) is `error.CommandRejected`. Get_Error does
  not show these: it has only failures of the oscillators, the PLL, the calibrations and the amplifier. The radio's own
  calibration at the start fails without its TCXO and leaves a 5, but the first command replaces it. Three kinds of command are judged
  in another way. After Set_Sleep the driver sends nothing, waits 500 µs, and then the radio must be busy, which it is all the time it sleeps (RM 4.7.2),
  else `error.CommandRejected`. The starting commands Set_Tx, Set_Rx and Set_Cad are judged under [Start of an
  operation](#start-of-an-operation), because an operation that has already ended leaves a status of its own.
  For the same reason there is no such check after a read of the interrupt status and of the RSSI.
- An answer whose status byte is 0x00 or 0xFF is `error.RadioStuck`: no mode of RM 4.8.5 gives such a status, so nobody answers.
- After Set_Standby and Set_Fs the mode in the same status must be the requested one, else `error.RadioStuck`. Both errors reset the radio before
  the antenna moves.
- The interrupt status is cleared before each start of the radio, while it is in standby or frequency synthesis and no new event
  can come.
- The buffer in the radio is read before the radio may receive again.
- Set_PaConfig comes before the write to the overcurrent limit, because it resets the limit (SX 5.3).
- Only `transmit` refuses a channel near a multiple of 32 MHz, before it sends anything to the radio. So every way to set a channel accepts
  it for receiving, and none can get around the refusal.
- The corrections under [Errata](#errata) are applied whenever their row says.
- Set_PacketParams precedes each operation with that operation's length: the payload's for sending, 255 for
  receiving with explicit header, where it is the longest accepted (SX Table 13-68), the agreed one with implicit header.
- The driver itself has two minimum waits, the 20 µs and the 500 µs of [Timing budget](#timing-budget), both only while it starts the
  radio, wakes it or puts it to sleep. Each first waits for the clock to change, and from that reading on for twice the required time. The change makes it
  long enough whatever the clock's step is, also a millisecond, and the factor covers a CPU oscillator that runs fast (DS Table 63).
- Every wait for busy ends at its deadline or after a number of polls that no working clock reaches first, as in `PollDeadline` of
  `hals/common/systick.zig`. If the clock stands still, a minimum wait ends the same way and is `error.RadioStuck`. A wait for busy that
  succeeds needs no clock, and neither does a reset. So with a clock that stands still `poll` still delivers what the interrupt line
  announces, `stop` works on a healthy radio and fails on a dead one, and only `init`, `restart`, `sleep` and `wake` cannot succeed.
- The deadlines of `transmitting` and `detecting` run from one `poll` to the next and need a clock that runs. They are only for a radio that
  has died after it accepted the command: the radio ends each transmission by its own timer and each search after its symbols, and reports
  both. If the clock stands still as well, `poll` goes on returning null, and the caller's way out is `stop`.

## Design tables

### Phases

| Phase | Radio | Entered by | Left by |
| --- | --- | --- | --- |
| `off` | not claimed | start, `deinit` | `init` |
| `failed` | in reset, or in an unknown state if the reset is not confirmed. Claimed | an error of the radio or the connection, also one behind a result that the call still returned | `restart`, `deinit` |
| `idle` | standby on its RC oscillator | `init`, `restart`, `wake`, `stop`, end of an operation | `transmit`, `listen`, `detect_activity`, `sleep`, `restart`, `deinit` |
| `transmitting` | sending; standby by itself afterwards | `transmit` | `poll` that reads the end, `stop` |
| `listening` | receiving; frequency synthesis by itself after a packet | `listen` | `stop` |
| `detecting` | activity detection; standby by itself afterwards | `detect_activity` | `poll` that reads the end, `stop` |
| `asleep` | sleep with its memory kept | `sleep` | `wake`, `restart`, `deinit` |

Only the caller's context changes the phase. The radio leaves an operation on its own, and the phase follows when
`poll` or `stop` reads the interrupt status. `restart` and `deinit` leave `idle`, `asleep` and `failed`.

### Ownership

| Field | Written by | Read by | Guard |
| --- | --- | --- | --- |
| `phase`, `config`, `deadline` | caller's context | caller's context | none needed |
| radio's packet buffer | driver in `transmit`, radio while receiving | radio while sending, driver in `poll` and `stop` | phase: the driver touches it only when the radio is in standby or frequency synthesis |
| interrupt status | set by the radio, cleared by the driver | driver | cleared bit by bit, only bits that were read |
| antenna switch | driver | hardware | phase |

### Events and phases

`poll` returns null without talking to the radio when `take_interrupt` is false and no deadline has passed. Otherwise it reads the interrupt
status and handles what it shows. The end of a transmission takes one more step. The radio raises the interrupt first, and then ramps the
amplifier down and goes to standby (SX 13.1.4). So `poll` reads the mode until it is standby, and only then moves the antenna. If that takes
longer than the busy deadline, the radio is stuck: `poll` puts it in reset and still returns the result, as described below.

While listening, `poll` reads the interrupt status first and leaves the radio alone. Only RxDone, CrcErr or HeaderErr is a reason to stop
the reception. Without one of them the call was for nothing: `poll` clears the bits it read, if any, returns null, and the radio goes on
receiving. An event that comes after the read raises the line again, for the next call.

With one of them, `poll` stops the radio: Set_Fs, confirm the mode, read the interrupt status again, and only then handle what it shows. The
bits of the first read are still there, since nothing cleared them. After a packet the radio has stopped already, whether its CRC was
right or wrong (measured on the board; the manual says it for a good one). So the bits, the payload and the signal values belong to the
one packet that ended the reception. After a bad header the radio goes on receiving, so a packet can end before Set_Fs. It then
counts, and the bad header is dropped.

| Event | `transmitting` | `listening` | `detecting` |
| --- | --- | --- | --- |
| TxDone | wait for standby, antenna off, `idle`, `sent`. If standby does not come: `failed`, `sent` | impossible | impossible |
| RxDone | impossible | read packet, start receiving again, `packet`. If the start fails: `failed`, `packet` | impossible |
| CrcErr, with RxDone or alone | impossible | start receiving again, `corrupt`, payload not read. If the start fails: `failed`, `corrupt` | impossible |
| RxDone, but the header announces no CRC and the configuration has one | impossible | as CrcErr | impossible |
| HeaderErr alone | impossible | start receiving again, null | impossible |
| Timeout alone | wait for standby, antenna off, `idle`, `timed_out`. If standby does not come: `failed`, `timed_out` | impossible: no timeout set | impossible |
| CadDone | impossible | impossible | antenna off, `idle`, `activity` = CadDetected in the same status |
| CadDetected alone | impossible | impossible | null. The bit is not cleared, so it is still there with CadDone |
| none of the above | null. After the deadline `error.RadioStuck` | null, still receiving. No deadline | null. After the deadline `error.RadioStuck` |

- Several bits at once: RxDone and TxDone win over Timeout and HeaderErr, and CrcErr makes the packet `corrupt`. The others are cleared with them.
- An event marked impossible does not change the phase. Its bit is cleared.
- **Latched before `stop`.** `stop` reads the status, sends Set_Standby, waits until the radio is not busy, confirms the standby mode, and
  reads the status again, since the operation may have ended in between. The bits of both reads count. If the operation had finished,
  `stop` handles the event as `poll` would, except that listening does not start again. HeaderErr alone gives null. The other starting calls are refused during an operation, so no event is ever lost to a new one.
- **A step fails after the result is known.** The call returns the result, and the failure shows on the next call. The radio is put in reset
  as after any error and the phase is `failed`, so the next call gives `error.Failed`. A result is known once the status with its bit was
  read, for `packet` once the payload and the signal values were read too, and for `corrupt` once the signal values were. This covers every step after that: Set_Standby in `stop`
  after a first read that showed the end, confirming standby after `sent` and `timed_out`, clearing the status, and starting to receive again after `packet` and `corrupt`. An error before that point, and
  one after a bad header, is returned at once: a packet, good or bad, in a radio that no longer answers is lost, and the error says so.
- **Transmission cut off by `stop`.** The mode is standby, the status shows no TxDone, and `stop` returns null. Part of the packet was on
  the air.
- **Latched before an operation starts.** Impossible: the radio is in standby, and the status is cleared first.
- Interrupts for preamble, sync word and valid header stay disabled. CadDetected is enabled in the status, but does not raise the
  interrupt line.

### Entry points and phases

| Call | `off` | `failed` | `idle` | `transmitting`, `detecting` | `listening` | `asleep` |
| --- | --- | --- | --- | --- | --- | --- |
| `init` | run | `error.InUse` | `error.InUse` | `error.InUse` | `error.InUse` | `error.InUse` |
| `restart` | `error.Off` | run | run | `error.Busy` | `error.Busy` | run |
| `configure`, `transmit`, `listen`, `detect_activity`, `sleep` | `error.Off` | `error.Failed` | run | `error.Busy` | `error.Busy` | `error.Busy` |
| `poll`, `stop` | null | `error.Failed` | null | run | run | null |
| `rssi` | `error.Off` | `error.Failed` | `error.NotReceiving` | `error.NotReceiving` | run | `error.NotReceiving` |
| `wake` | `error.Off` | `error.Failed` | nothing | nothing | nothing | run |
| `deinit` | nothing | run | run | `error.Busy` | `error.Busy` | run |

`rssi` can meet a radio that has just finished a packet. The mode byte of the answer shows it, and the call returns
`error.NotReceiving`. An invalid configuration or length is reported before anything is sent, and leaves the phase alone.

### Start of an operation

1. Clear the interrupt status and `take_interrupt`.
2. Send the packet parameters, the payload for a transmission, and Set_CadParams for a detection: thresholds and symbols of RM
   Table 28, standby afterwards. Set the mode after a packet: frequency synthesis for `listen`, standby otherwise.
3. Switch the antenna, set the deadline and the phase, and send the starting command: Set_Tx with its timeout, Set_Rx with 0, which means one
   packet and no timeout (RM 4.8.3), or Set_Cad.
4. Wait until the radio is not busy. For Set_Tx and Set_Rx, read mode and status without clearing it. The mode is the requested one, or the
   interrupt status is not empty and `poll` will handle it. Anything else, also in a second read, is `error.RadioStuck`. The manual gives no
   mode for a search, so for Set_Cad read the command status: 3, 4 or 5 with an empty interrupt status is `error.CommandRejected`.

To start again after a packet or a bad header, the driver goes through all four steps. The antenna already is on receive.

### Initialization

1. Hold and release reset. Pull chip select low, keep it low for at least 20 µs and until the radio is not busy, then release it, as ST's HAL
   does. Busy is high both while the radio starts up and while it sleeps (RM 4.7.1, 4.7.2), and this way works from either. The calibration that
   the radio does by itself fails with a TCXO, because its supply is still off. That leaves an error in Get_Error (SX 13.3.6).
2. Set_TcxoMode. Then write 0 to register 0x0911, the smallest load capacitor on the clock input, which ST asks for with a TCXO (RM Figures
   22 and 23). In this order, because Set_TcxoMode may change the register by itself (SX 4.1.3). Then `power_tcxo`, Clr_Error with
   two zero bytes (SX 13.6.2; RM 4.8.7 shows one, which clears nothing), Calibrate for all blocks, then Get_Error, which must be zero
   (RM 4.8.7, 4.8.8).
3. Regulator mode, after enabling its clock detection (RM 5.1), and ES 2.2.16.
4. Set_PacketType, first of the configuration commands (RM 4.8.4). Buffer addresses, interrupts on line 1, and the configuration.

`init` and `restart` go through all steps, `restart` with the supply already on. `wake` holds chip select low as in step 1, sends
Set_TcxoMode, writes register 0x0911 again after it, clears the errors that a TCXO leaves, and repeats steps 3 and 4. The
radio wakes on its RC oscillator, so the voltage is set again before the TCXO starts. `wake` relies on two things from before the sleep: the
supply is still on, and the calibration is valid, because `sleep` keeps the radio's memory (RM 4.7.3).

### Errata

ST's sample code for the first two does not do what the text above it says, so the driver follows the text. Each is a read and a write of
one register.

| Source | Change | When |
| --- | --- | --- |
| ES 2.2.15 | register 0x0889, bit 2: clear at 500 kHz, set at every other bandwidth | before each Set_Tx |
| ES 2.2.18 | register 0x0736, bit 2: clear with inverted IQ, set with standard IQ | after each Set_PacketParams |
| ES 2.2.16 | register 0x08D8, bits 1 to 4: set | after each reset and each wake |
| ES 2.2.14 | no transmission less than 1.5 MHz from a multiple of 32 MHz | each `transmit`, before anything else |
| ES 2.2.17 | not needed: no reception has a timeout | |

### Timing budget

| Quantity | Value | Source | Used in |
| --- | --- | --- | --- |
| Wake from cold sleep to standby | 3.5 ms typical | RM Table 25 | busy deadline |
| Full calibration | 1.6 ms | RM 4.7.3 | busy deadline |
| Standby to transmit or receive | 126 µs and 83 µs, both typical, plus the TCXO's startup | RM Table 25 | busy deadline |
| TCXO startup | 5 ms on this board, as in Zephyr. The radio always waits this long in full before it uses the clock (SX 13.3.6), at every start from standby or sleep. The self-test finds the shortest time without an error, which has to be far below | choice | Set_TcxoMode, busy deadline |
| Busy deadline | TCXO startup and 20 ms: the manual gives no maximum, only the typical values above | choice | every command |
| End of a transmission to standby | the amplifier's ramp, set to 200 µs as in Zephyr. Limit: the busy deadline | choice, RM 4.8.4 | `poll` |
| Chip select low to wake | 20 µs | RM 4.7.2 | `init`, `restart`, `wake`, as a minimum wait |
| Chip select high after Set_Sleep | 500 µs | RM 4.7.2 | `sleep`, before it returns, as a minimum wait. So `wake` can pull chip select low at once |
| Frequency synthesis to receive | 41 µs typical | RM Table 25 | gap while listening |
| Gap while listening | time until `poll`, reading (0.2 ms for the largest packet at 12 MHz, in proportion longer with a slower CPU clock) and starting again. The radio needs the last four symbols of the preamble, so with the usual eight the gap may take four symbols: 4 ms at SF7 and 125 kHz, 32 times as long at SF12 | measured at SF7 and SF9 | `listen` |
| Radio timer | 15.625 µs steps, rounded up, 1 to 0xFFFFFF | RM 4.8.3 | `transmit` rejects longer times |
| Time on air | formulas for SF5 and SF6, for SF7 to SF12, and with low data rate optimization. RM 4.5.2 has only the second | SX 6.1.4 | transmit timeout |
| Transmit timeout | time on air, an eighth more, 10 ms and the TCXO's startup | choice | Set_Tx |
| Deadline of `transmitting` | twice the transmit timeout | choice | `poll` |
| Deadline of `detecting` | 16 symbols and the busy deadline. The search takes 2 or 4 symbols and half a symbol more | RM 4.5.2, Table 28 | `poll` |

Events carry no time stamp, only the moment of `poll`. A layer that opens receive windows at a fixed time after a
transmission needs one, and has to add it here.

### Rules of the modem

| Source | Rule | Host test |
| --- | --- | --- |
| RM 4.5.2, SX 6.1.4 | time on air, in integers, rounded up to a microsecond, over every spreading factor, bandwidth, coding rate and length | against the formulas in floating point |
| ES 2.2.15, 2.2.18 | the bits of [Errata](#errata) | 500 kHz, then 125 kHz; inverted IQ, then standard |
| RM 4.5.1 | low data rate optimization from 16.38 ms per symbol on: SF11 at 125 kHz has it, SF10 not | each spreading factor at each bandwidth |
| SX Table 13-68 | after sending one byte, a packet of 255 bytes is received | send, then receive |
| SX 6.1.3, RM 4.5.1 | the preamble has at least 10 symbols on the air. The radio adds 4.25, so the setting is at least 6. With SF5 and SF6 it is at least 12 | 5, 6, 11, 12 |
| RM 4.8.4 | a configuration has a frequency in the board's range, −9 to +22 dBm, and with implicit header a length of 1 to 255. Spreading factor, bandwidth, coding rate and sync word are lists. `init`, `restart` and `configure` give `error.InvalidConfig` for anything else. `wake` repeats a configuration that has passed | both ends of each range, and one step beyond: 863 and 928 MHz are accepted, 1 Hz less and 1 Hz more are not |
| RM 4.8.5 | a rejected command is an error, and so is a rejected read, except of the interrupt status and the RSSI. Also Set_Sleep, the commands of `wake` and the packet parameters before each start | each command status, at each command. The model starts with status 5, which the first command replaces |
| ES 2.2.14 | `transmit` is refused near 864, 896 and 928 MHz and `listen` is not | 865.5 and 926.5 MHz are accepted, 863, 865.4, 896, 926.6 and 928 MHz are not, after `init`, `restart`, `configure` and `wake` |
| RM 4.7.1, 4.7.2 | chip select stays low until the radio is not busy. The model starts up either into standby or into sleep, where only a low chip select wakes it | `init`, `restart`, also from `failed` |
| SX 13.6.2 | Clr_Error has two zero bytes. The model keeps its errors after a shorter one | `init`, `restart`, `wake` |
| RM Figures 22, 23 | register 0x0911 is 0 before the first explicit Calibrate, and after each Set_TcxoMode | `init`, `restart`, `wake` |
| RM 4.8.4 | while listening, the bits of a reception are only cleared after the radio was stopped | a second packet ends at each step of a bad CRC, a bad header and a good packet |
| `DRIVER_DESIGN.md` | no call drops a result it has read | each completion before, during and after each step of `stop`, before `restart` and `deinit`, and with an error in each step after the result is known. With a clock that stands still too |
| RM 4.8.4 | a call of `poll` for nothing does not stop the reception | `take_interrupt` true with an empty status, and with a bit that does not belong to receiving, then a packet |
| SX 13.1.4 | the antenna stays on transmit until the radio is in standby | TxDone and Timeout while the mode is still transmit |
| RM 4.5.2 | a receiver's preamble setting is at least the sender's. With a shorter one the radio receives nothing at some pairs of lengths and everything at others (measured), so the rule is what counts | documented on the field |
| RM 4.10.33, 4.10.34 | sync word: a byte `0xXY` goes out as `0xX4`, `0xY4`, which gives the two documented pairs. RadioLib, the radio driver in Meshtastic, does the same with 0x2B | the three pairs |
| RM 4.8.4 | frequency is `f × 2^25 / 32 MHz`, rounded to nearest | band edges |
| RM Table 30 | image calibration uses the band of the table that the channel is in. For a channel between two bands it is the one that ST's driver takes. Outside the range that was calibrated the radio uses the coefficient of the nearer end (RM 4.8.7), so such a channel works, but may reject its image less well. A narrower range around the channel, 0xE4 to 0xE5, is refused (measured), although the table's text allows any | 863, 915 and 928 MHz. The model refuses a range that is not in the table |
| RM 4.8.4 | implicit header: both sides know the length, `transmit` rejects any other | wrong length |

A header says whether the payload has a CRC. Its own checksum has only a few bits, so now and then noise or a damaged header passes
for a good one. If that announces no CRC, the radio reports the bytes after it as a good packet (seen on the board). So where
the configuration has a CRC, the driver asks the radio what the header said, and a packet without one is `corrupt`. The bit for that is in
register 0x076B, which the manuals do not list; RadioLib reads it there. A receiver of LoRaWAN downlinks, which have no payload CRC, sets `crc` to false.
Then any packet is delivered, and one with a CRC is still checked.

The host tests run the driver against a model of the radio behind `Connection`. The model checks the busy rule, the antenna
invariant and the order of commands, and can latch any event at any point of a call.

## Transmitting in the United States

The driver enforces the board's frequency range and power, not the law of a country. The examples send on 915.0 MHz, in the
middle of the band from 902 to 928 MHz, at the lowest power, −9 dBm, whatever the bandwidth. The rule for that is a
field of at most 50 mV/m at 3 m (CFR 15.249), which is about −1 dBm from an antenna without gain. Seeed's approval lists an antenna with 2 dBi.
That leaves 6 dB by calculation.

Nothing is measured here, neither the field nor harmonics and emissions outside the band, which have limits of their own. The examples
are for tests at the bench. A product needs measurements and an approval with its own antenna (CFR 15.203).

More power is a setting for someone who knows which rule applies:

| Use | Rule |
| --- | --- |
| One fixed channel, digital modulation | measured 6 dB bandwidth of at least 500 kHz, at most 1 W, at most 8 dBm in any 3 kHz (CFR 15.247 (a)(2), (b)(3), (e)), and the limits outside the band (d) |
| Frequency hopping, below 250 kHz of measured 20 dB bandwidth | at least 50 channels, and at most 0.4 s in total on one of them in 20 s (CFR 15.247 (a)(1)(i)). The channels are at least the 20 dB bandwidth and 25 kHz apart, used equally on average in a pseudorandom order, and the receiver follows (a)(1). All of this belongs to a layer above, which also adds up `time_on_air_us` per channel. The limits outside the band (d) apply here too |

An example transmits only after a button press on the board, so nobody powers up a transmitter without its antenna by
surprise.

## Prior art

- `drivers/src/storage/sd_card.zig:SD_Card`: a portable protocol driver, generic over a host that the port supplies, which it owns. Same
  split here.
- `drivers/src/wireless/nrf24l01.zig`: the packet radio over `DatagramDevice`. It waits for the end of each transmission.
  A LoRa packet can take seconds, so this driver does not. `DatagramDevice` has no busy, reset or interrupt line.
- [IEEE 802.15.4 interface](ieee802154.md): one completion for each accepted operation. Its timing needs an interrupt handler; LoRa does not.
- [RadioLib](https://github.com/jgromes/RadioLib), used by [Meshtastic](https://github.com/meshtastic/firmware) on the Wio-E5: it treats the same
  three command statuses as errors.
- Zephyr's native SX126x driver and its STM32WL part: order of initialization, errata, TCXO errors. It uses continuous reception.
  It gives up a command that stays busy, where this driver also resets the radio.

## Shared patterns

- [Base driver interfaces](base-interfaces.md): `ClockDevice` for deadlines.
- [Serial loader](stm32wle5-serial-loader.md): replaces a hung radio image without a probe.

## Open questions

- Channels below 903 MHz and packets without a header are not tried on the board yet.
