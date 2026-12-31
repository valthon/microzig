# EFR32MG24 peripheral drivers

Covers: port/silabs/efr32/src/hal/, examples/silabs/efr32/src/

## Purpose

[Phase 3](efr32mg24.md) adds buffered UART, SPI and I²C hosts, TIMER/PWM,
one-shot IADC, watchdog and internal flash for the [key-value store](kv-store.md).
SPI and the EUSART0 DMA UART share polled LDMA. The drivers run in EM0/EM1
with fixed clocks while active. Each has a bare XIAO MG24 self-test.

## Code map

Each driver keeps its register order and state rules in a file that also runs
on the host against a traced register model.

- `port/silabs/efr32/src/hal/ownership.zig`: comptime claims from `microzig_options.hal.claims`.
- `hal/clocks.zig`: bus clock gates, kernel clocks, `Deadline` and the bounded waits.
- `hal/uart_buffered.zig:BufferedUart`, `uart_buffered_state.zig`: interrupt-driven UART and its
  FIFO and ring rules. `uart_receive.zig` classifies frames, `uart_stream.zig` is the stream adapter.
- `hal/eusart_sequence.zig`: EUSART enable, disable and errata steps shared by UART and SPI.
- `hal/spi.zig:Host`, `spi_logic.zig`, `spi_ldma.zig`: SPI host, transfer planning and paired DMA.
- `hal/ldma.zig`: channel registers, descriptors and stop sequence for SPI and UART.
- `hal/uart_dma.zig:DmaUart`, `uart_dma_state.zig`: foreground polled EUSART0 and its RX ring.
- `hal/i2c.zig:Host`, `i2c_transaction.zig`, `i2c_timing.zig`: I²C host, transaction and
  recovery, divider and wire budget.
- `hal/timer.zig`, `timer_sequence.zig`: counter, one-shot compare, PWM.
- `hal/adc.zig`, `adc_sequence.zig`: one-shot conversions.
- `hal/watchdog.zig`, `watchdog_sequence.zig`: period choice, start, feed and stop.
- `hal/flash.zig:KvFlash`, `flash_sequence.zig`: word program, page erase and the store backend.
- `examples/silabs/efr32/src/*_selftest.zig`: board images. `selftest.zig` is their shared report
  and LED frame.
- `examples/silabs/efr32/tools/check_flash_ram.py`: linked RAM placement of the flash path.

## Invariants

- **One owner per resource.** Two claims of a pin, instance, route or channel do not compile.
- **Every hardware wait is bounded** by the cycle counter and by an iteration count. A debugger
  that detaches can stop the counter, and the count then ends the wait. Minimum waits rely on the
  count the same way.
- **No register access with a write still synchronizing or the block disabling.** Either stalls the
  CPU or faults (RM §4.2.4.4).
- **First failure wins.** Cleanup never replaces the error that caused it, unless the caller has to
  retry the cleanup. That error has its own name.
- **DMA buffers remain borrowed until detached.** SPI detaches before returning. The DMA UART
  owns its stationary ring and descriptor while open and borrows TX data until completion or
  abort. If a channel cannot be stopped, the chip resets.
- **Flash is mutated from RAM** with interrupts masked, one word or page at a time.
  No DMA reads or writes flash during a mutation (RM §6.3.12).

## Configuration

The application claims instances, pins, routes, ADC analog bus fields and DMA
channels at comptime, as in the sibling ports. Reject conflicts with the boot
and panic console, debug and radio pins, and TIMER1 when it supplies the time
base. USART and EUSART instances are exclusive across UART and SPI. A panic
uses its configured console or the LED. Use fixed PRS routes only in the TIMER
test. A combined image must account for RAIL's hardware and vectors. SPI
and UART own distinct LDMA channels. DMA must stay out of flash during a
mutation. The combined image assigns no DMA channel to RAIL (SDK `sl_rail.h:sl_rail_use_dma`). ([Startup and board map](efr32mg24.md), [RAIL ownership](efr32-radio.md),
RM §§11, 13, 24.3.1, 24.3.9, 24.3.12, 25.5.)

Use the Secure image's SMU attribution for each peripheral, route and DMA
endpoint. Keep shared startup gates open, and close private gates after
disabling the block and removing its routes. Use generated Mmio and exact
flag/command writes. Observe register access classes, including synchronization
and DISABLING before reconfiguration or gating. (RM §§4.2.1.2, 4.2.4.4, 8.5, 11.)

Calls run in the owning foreground context, with stationary handles and caller
buffers borrowed through return. Use a checked, caller-supplied deadline for
the whole operation and a separate bounded setup or cleanup budget, using
`clocks.zig:Deadline` and the iteration ceiling in `clocks.wait`. Check visible
terminal status and errors before expiration, and start no new work once the
deadline expires. These bounds are for software observation. For setup, hold
and other minimum waits round up to account for clock quantization.

RM is the *EFR32xG24 Reference Manual* rev. 1.1, DS the *EFR32MG24 Wireless SoC
Data Sheet* rev. 1.2, ER the *EFR32MG24 Errata* rev. 0.9 and SCH the *XIAO
MGM240S KiCad schematic*. SDK file names refer to the Silicon Labs SDK.

## LDMA

Set `CTRL.NUMFIXED` to 4. SPI owns channels 0 (RX) and 1 (TX), the
EUSART0 DMA UART owns 2 (RX) and 3 (TX). Each driver prepares and stops
only its own channels. The copy self-test uses channel 0 in its own image.
ERROR is shared and cleared by the first observer. A missed fault ends at
the SPI deadline, the UART TX deadline or RX FIFO overrun on a disabled
channel. UART RX links to its own four-word descriptor in SRAM.
SPI and UART TX use direct descriptors with count-minus-one
encoding, DONEIEN set and global IEN clear. Use one-byte SPI blocks, so the RX
channel can win arbitration between TX bytes. Set IGNORESREQ except on USART0
RX: the USART raises a full request only with two bytes in its receive buffer
and a single request for one, so with IGNORESREQ the last byte of a transfer
would never move. Use
TXDATA/RXDATA with USART TXBL/RXDATAV or EUSART TXFL/RXFL, with one-frame
EUSART watermarks. Software copies use byte or aligned word elements over
disjoint SRAM ranges. (RM §§20.3.9, 21.3.8, 25.3.1–6, 25.4.1, 25.5,
25.7 LDMA_CTRL and CHx_CTRL.)

| Phase | Foreground and hardware |
| --- | --- |
| Prepare | With channels disabled and their old producers detached, set REQDIS, issue REQCLEAR, clear only DONE and CHDONE, and install descriptors. Publish SRAM writes before arming. Select the current producer only after the clear. Enable both channels, admit RX requests first, then allow TX requests to clock data. For a copy select NONE and start with SWREQ. |
| Transfer | Poll both DONE bits and shared ERROR with IRQs disabled at LDMA. ERROR wins over DONE and fails the entire pair. SPI FIFO faults and deadline expiry also stop the pair. The SPI host separately waits for the shifter. |
| Stop | Set REQDIS on both channels and issue CHDIS. Wait for CHBUSY and CHSTATUS to clear, since the last block can finish in flight. Select NONE to detach the producers, clear ERROR only if the stop sample saw it set, then issue REQCLEAR and verify REQPEND clear. Leave requests disabled and order DMA visibility before returning buffers. After 10 ms check once more and reset the MCU if the channel still has not stopped. |

SPI uses the stop sequence on success and failure. CHERROR identifies only the most
recent failing channel and is diagnostic only. Neither DONE nor request disable
ends hardware access to the buffers by itself. (RM §§25.3.5–6, 25.3.9–10,
25.7.4, 25.7.10–14, 25.7.17–20.)

## USART and EUSART UART

`DmaUart` runs in one foreground context without IRQ service. Use HF 8N1,
16× oversampling and single-frame watermarks (RM §§21.3.2.3, 21.3.2.14).
Both `DmaUart` and `hal.drivers.clock_device()` require TIMER1. Reject rates
above 921600 baud. At that rate a 653 µs callback spans about 60 octets.
The 64-octet reserve covers the interval from the final ring read to the
following DST sample. See the [serial tables](efr32-openthread.md#design-tables-serial-port).

TX is routed and released as in `BufferedUart`, above.

| DMA event or call | Open behavior |
| --- | --- |
| `init` | Validate the rate, then take the foreground owner flag shared across EUSART0 pin choices or return Busy. Initialize LDMA and detach both channels, configure clocks and routes, reset EUSART, clear RX errors and DONE and read STATUS. Arm the empty ring before enabling TX and RX. |
| `poll` / `receive` | Read time, DST, DONE and ERROR, EUSART errors, then time. Judge errors first. Measure from the previous first timestamp to the current second timestamp. Through 1536 octet times count modulo 2048, otherwise require DONE clear and a nonnegative raw delta. On wrap clear DONE and read the clock again. Report loss if the time from the first read through the clear exceeds half the remaining distance to the next wrap in octet times at the requested baud. Use DMB before and after copying. Sample again with the copied bytes still unread. On loss report Lost immediately and discard the copy, otherwise consume those bytes. |
| RX loss | Above 1984 unread octets, uncertain lap count, RXOF, FERR or PERR, drop unread data and report Lost once before subsequent bytes. Restart RX on every loss. Shared ERROR seen during sampling or stop also cuts TX. |
| `send` / `sent` | Check SRAM and idle phase in every build. Mark TX busy before enabling each transfer of up to 2048 octets and set its deadline after enabling. Read time before DONE. DONE wins over expiry at twice the wire time plus 10 ms. On expiry detach and clear TX, preserving RX. |
| `write` / `flush` | Copy into SRAM when free. Flush waits for the last transfer and STATUS.TXC within the deadline. |
| `abort` / `deinit` | Abort cuts busy TX and restarts RX without reporting loss. Deinit and failed setup disable EUSART, detach both channels, close routes and clock, then wait two octets at the old rate before releasing ownership if TX could have started. Flush before deinit to preserve queued output. Init, abort and deinit clear all transfer state. |

TIMER1 can run from FSRCO (−14% to +6%, DS Table 4.28) independently
of the UART. With a 2% fast host, 1536 nominal octet times cover fewer
than 1823 whole octets. At a DONE clear at least 65 positions remain.
Half that interval leaves room for clock error, a partial frame, 16 FIFO
entries and one pending LDMA store. Even a fast TIMER1 leaves over 1.8
wire times plus 9 ms for TX. UART command and channel stop limits use
the minimum CPU frequency, and the TX pause uses the maximum.

For every RX restart leave the receiver on. Stop and detach RX DMA before
clearing RXOF, FERR, PERR and DONE. Read STATUS, pop while RXFL is set
(up to 64 times), then clear RXUF alone. Reset position and unread to zero,
sample time and arm the descriptor at ring start. An empty FIFO alone
cannot rule out an LDMA store in flight (RM §§21.3.2.6.1, 25.7.11–13).

To cut TX, stop and detach its channel, disable TX, clear the FIFO and
enable TX again. Keep TX busy through each command and the two-octet
pause so a panic write cannot start early (RM §21.3.2.5.1). ERROR and timeout retire
only the running part. EUSART command waits have a 10 ms limit and a
final status check. Expiry returns Timeout during setup and resets the
chip during teardown or TX recovery.

### Buffered UART

Keep the polling boot/panic `Uart`. `BufferedUart` uses 8N1, HF clock, 16×
oversampling and EUSART RX watermark one. Report the actual baud and reject
dividers outside the caller's tolerance. Use caller-supplied RX and TX rings.
The RX ring holds bytes or frame errors in order. On both IPs, pop only when
FIFO status says data is ready. Use USART RXDATAX and EUSART RXDATA with its
per-frame error bits, and pass both through `uart_receive.zig:byte`. Queue the
result for that frame, so a parity or framing error replaces just that byte.
Hardware overrun or ring exhaustion is a sticky discontinuity: the ISR drops
the queued stream and discards incoming data. The read that reports the loss
acknowledges it and pends service in one critical section. That service pops
and discards until it sees the FIFO empty, and only then does the ISR accept
bytes again. (RM §§20.3.2.1–3,
20.3.2.9–14, 20.3.11, 21.3.2.1–3, 21.3.2.6–7, 21.3.2.15.)

Route TX to its pin only while the transmitter is on, except in loopback, which samples the pin. A pin routed to a
block with EN clear is low, and the other side receives an octet that nobody sent. Deinit leaves TX as an input with a
pull-up: on a board without one the line can fall within a few bit times.

| Event or call | Open behavior |
| --- | --- |
| RX IRQ | Service up to one FIFO depth using live RXDATAV/RXFL status for pops and per-frame bits for attribution. Account for overrun independently. At the end acknowledge the serviced RX flags using the IP's documented clear sequence, then recheck FIFO status and overrun. If RX data or unreported overrun remains, pend another service before leaving. Clear EUSART's latched RXFL even when the FIFO is empty. USART's level-driven RXDATAV follows FIFO occupancy. |
| TX IRQ / write | Enqueue and enable feed in the same critical section, pending service if TX space is already visible. Refill at most one FIFO depth according to live TX space, disable feed when the ring empties, otherwise acknowledge the serviced flags and recheck space to repend if needed. Clear stale latched TXC before the first hardware write of a burst. |
| `readv` / `writev` | Return zero for an empty vector. Read stops before a queued frame error if bytes have already been copied, and consumes and reports that error on the next read. A discontinuity found after bytes have been copied also ends the read with the short count and stays pending, and the next nonempty read reports it before any newer byte. Write returns a short count when space runs out after progress. With no progress, wait only for the first byte, error or space within the deadline. |
| `flush` / `deinit` | Flush waits for ring empty and shifter idle. Timeout leaves the queue live. Deinit requires that same TX state, then masks local sources and the vector, disables the block, discards residual RX, clears pending and removes the IRQ pointer. On disable timeout keep sources masked and reject I/O. The TX route is already off then. A subsequent deinit retries disable before removing the RX route or gating. |

Only the ISR services hardware FIFOs while open. Publish the initialized handle
before enabling IRQs. The ISR and foreground share rings and feed state under
short critical sections, copying at most one element per section. A blocking
call requires IRQ service. UART logical priority is 8, TIMER1 is 7, and RAIL
uses 3–6 in a combined image. See [RAIL vectors](efr32-radio.md) and
[interrupt handling](interrupts.md). At actual baud the wire takes
`10 / baud` seconds per byte. Size the rings in the application and qualify the
service gap against FIFO capacity without flow control. IR modes are excluded
(ER §§2.3–4).

## USART and EUSART SPI host

Use 8-bit MSB-first, four clock modes, GPIO CS and the fastest divider at or
below the requested SCK. Validate checked vector totals and disjoint,
equal-length full-duplex buffers before clocking. Skip empty chunks. Writes
discard replies, reads send 0xFF and combined transfers send the command before
dummy clocks. CS stays active across chunks and calls within one selection.
(RM §§20.3.3.1–6, 21.3.3.1–6.)

Poll transfers of up to 16 bytes with one outstanding byte. For longer
vectors gather TX (including flash-backed slices and dummy bytes) into a
256-byte SRAM buffer on the bus owner. Run paired DMA into a matching RX
buffer and scatter the replies into writable RAM. Within a staged run LDMA
keeps the TX FIFO fed and removes the foreground gap between bytes. Larger
vectors use successive runs under the same CS and deadline. There may be gaps
at staging boundaries or from bus contention. Use LDMA only up to the image's
qualified DMA SCK ceiling, polling above it. Await
both DMA completions and shifter idle. Minimum wire time is `8 * bytes /
actual_sck` plus CS setup and hold.

| Call or event | Selection and bus health |
| --- | --- |
| `connect` | Return DeviceBusy while selected. On an unselected unhealthy bus retry bounded reset before configuring. On success clear stale FIFO/error/completion state, apply the device's mode and speed with the GPIO SCK latch at the selected idle level, then assert CS and meet setup time. A failed connect leaves CS inactive and no selection. |
| I/O | Only the selected device can shift. Clear stale latched TXC before a burst. On failure cut the SCK route, stop any LDMA, observe the minimum hold and deassert CS. Preserve the first error and attempt bounded reset. Mark reset failure on the bus owner. Further I/O in this selection fails. |
| `disconnect` | The selected device observes hold and makes CS inactive if still asserted, then always ends the selection. Repeated disconnect is harmless. |
| Typed `deinit` | Require no selection. Retry bounded reset on an unhealthy bus before removing the remaining routes and closing its clock. |

For EUSART command TX/RX off while enabled, wait for SYNCBUSY and RXENS/TXENS
to clear, then disable EN and wait for DISABLING. The TX FIFO keeps its frames.
A reset that finds some enables the block in asynchronous mode with TX off,
issues CLEARTX, waits for CLEARTXBUSY and disables again. On every exit from SPI host
mode apply four CFG2.CLKPHA set/clear pairs with EN off before subsequent UART
enable. USART uses its TX/RX disable and FIFO clear with the clock on and
hardware CS off (`CSHOLD = 0`). (RM §§20.3.1, 20.3.3, 21.3.1, 21.5
EN/CFG2/CMD/SYNCBUSY, ER §§2.2, 2.11–12, SDK `em_eusart.c:EUSART_Disable`.)

## I²C host

Use one foreground transaction, either instance, wired-AND routes, external
pull-ups, 7-bit addressing and Standard or Fast timing. XIAO defaults to I2C0 on
PC4/PC5 (SCH sheet 5). Enable then ABORT on initial setup, even if BUSY reads
clear. A START without a STOP, from a glitch or a leader that vanished, keeps
BUSY set. So does a STOP that the controller misses, which happens when SDA is
held low for a while after one of its own transfers and then released. While
waiting to start, issue ABORT once BUSY is set and both lines have read high for
1 ms and over at least 100 samples in a row. An interrupt just before ABORT can
hide a START that ABORT then erases, so read both lines high for another 100
samples before the own START. A call with a shorter deadline returns Timeout and
leaves BUSY set. SMBus calls a bus idle after 50 µs. A hardware leader holds SCL
low while its software is late, so only a leader in software that pauses longer
than 1 ms with both lines high can lose the bus this way. BITO with GIBITO is
left off: its longest timeout is 160 prescaled clocks, which is shorter than
such a pause and depends on the bus speed. Admit START only with released lines
and idle state. Give each direction one address phase over all chunks. (RM
§§22.3.1–8, 22.3.13.5, 22.5 CTRL, 24.3.1, 24.3.12.)

Clear stale ARBLOST, BUSERR and MSTOP before the first START. In every phase
check ARBLOST, then BUSERR, before ACK, NACK or RXDATAV, as SDK
`em_i2c.c:I2C_Transfer` does. Either ends the transfer, even with an ACK
latched, and a seen ARBLOST is remembered through recovery. A misplaced STOP
during the host's own transmission raises BUSERR. MSTOP reports only the host's
own STOP and completes only a commanded one. If another leader takes the bus
before the first START, its STOP frees the bus and the queued START proceeds
within the deadline. (RM §§22.3.8.1–2, 22.3.10, 22.3.13.3, 22.5 IF.)

| Phase | Event, acknowledgement and exit |
| --- | --- |
| Address / write | Clear stale ACK/NACK before arming. Stage one byte, wait for and acknowledge its reply. Address or data NACK goes to STOP with the saved error. Final ACK chooses repeated START or STOP. |
| Read | Use RXDATAV to pop exactly the requested bytes, acknowledge the serviced flag and issue ACK/NACK in the order below. |
| Stop | Clear stale MSTOP before STOP and require fresh MSTOP and loss of local ownership. Clear the consumed flags and finish local cleanup before returning. |
| Recovery | Cancel pending commands, then sample local state and arbitration loss again. If START won the race and the controller still owns the bus, attempt STOP within the recovery budget. If it fails, use ABORT and CORERST. After ARBLOST never send STOP into the winning transfer. |

An ACK with the NACK armed behind it is one step, and so is a repeated START
with its address. The deadline is checked before the step, not inside it, so
recovery never meets a bus held halfway through one.

On every exit without local ownership, including failed admission, ARBLOST,
a deadline in WAIT and successful STOP, issue CLEARPC and CLEARTX, drain RX
and clear consumed IF bits. TXBL stays set while the buffer is empty and is not
one of them. Check pending command bits, empty TX and RX, and
local quiescence (no MASTER, BUSHOLD or WAIT/active phase). BUSY and the pins
may still reflect another leader. CLEARPC precedes rechecking ownership so
a queued START cannot be left live. If the controller cannot be made quiet,
disable its output routes, assert CORERST and verify quiescence within the
cleanup budget. Leave the routes off until reinitialization. If neither
cleanup nor CORERST establishes quiescence, reset the MCU without returning
to the caller. Preserve the first failure, or report a cleanup failure if
the transfer itself succeeded. Never pulse a held line as GPIO.
(RM §§22.3.2, 22.3.8, 22.5.3–5 and IF.)

Address NACK maps to `DeviceNotPresent`, data NACK to `NoAcknowledge`, wire
or arbitration failure to `UnknownAbort` and deadline to `Timeout`.

| Clause | Rule | Host command-trace check |
| --- | --- | --- |
| UM10204 §§3.1.4–6, 3.1.10, 3.1.12; RM §22.3.8 | Stage the first address before START. For repeated START issue START before writing TXDATA. Arm NACK before START for a one-byte read. For longer reads issue ACK then NACK while consuming the penultimate byte. Send STOP after the final NACK (SDK `em_i2c.c:I2C_Transfer`). | Trace 1-, 2- and multi-byte RX, empty chunks and repeated START. Verify every reply and STOP. |
| UM10204 §3.1.12 and Table 3; `I2C_Device.Address.check_reserved` | Allow general call only for standalone nonempty write. Validate addresses even on empty requests. Empty read is zero, empty write probes an ordinary address. One empty combined direction reduces to the other and two empty directions do no I/O. | Reserved and general-call rejection, empty-vector and probe cases. |
| UM10204 §§3.1.8–9, §6 Table 10; RM §§22.3.5–6, 22.3.13 | Use I2C0 LSPCLK or I2C1 PCLK. Pick the smallest valid divider across CLHR ratios, balanced first on a tie. Enforce frequency and high/low limits at zero added rise/fall cycles and include application rise/fall allowances in the wire budget. Allow nine clocks per address or data byte plus framing and stretching. | Divider limits, NACK, stretch timeout, late MSTOP, ARBLOST, ACK latched together with BUSERR, and timeout with pending START. Require a queued START to complete after another leader's STOP. Model a competing bus release immediately before and after CLEARPC and require no START after return. |

## TIMER and PWM

One owner configures the whole TIMER as a free-running counter, polled
one-shot compare, or up-count PWM with a shared period. Wait for disable
before configuring CFG and CC CFG, then enable before synchronized data
writes. Use the smallest prescaler that fits, with wide divider arithmetic,
and report the rate that results. Requested and reported rates are nominal, so
that a crystal's 40 ppm do not turn an exact rate into the next divider. A
caller for whom an early compare matters allows for `timer_tolerance`, which is
several percent on FSRCO. TIMER1 stays with `hal.time` when configured.

For PWM, seed CNT at zero and set TOP, active OC and the initial OCB before
START. With `period_ticks = TOP + 1`, accept `duty_ticks = 0..period_ticks`
and reserve compare-register room for TOP+1. Set COIST inactive for zero
duty and active for all other duties, with polarity applied by OUTINV.
While configuring, keep the route off and drive the pad at its initial
physical level in GPIO. Enable the route only once the compare output
has that level, then START. The first period is inactive throughout at
zero duty, active for the first `duty_ticks` ticks at interior duty, and
active throughout at full duty. Overflow sets active, compare clears it
and compare wins on a coincident match, giving the same endpoint behavior
in later periods. While running, duty writes update OCB only and take
effect at the next overflow, with the last write per channel winning.
(RM §§19.3.2, 19.3.3.5, 19.3.3.8–9, 19.5 CC CFG/CC CTRL.)

Clear stale compare before a one-shot. Use OSMEN and TOP one count beyond
the trigger count so overflow stops the counter after compare. Return the
latched result once, after confirming stop. Explicit stop issues STOP, waits
for the counter to report stopped, and only then reads the compare flag. A
latched compare is a completion, otherwise the stop reports cancellation.
After STOP is confirmed, turn off outputs and drive the declared idle
level. In the test-only PRS capture path stop the producer before draining
and fail on overcapture. Take modulo counter-width deltas within one wrap.
Use single-edge capture to avoid TIMER_E302. (RM §§19.3.5–7, ER §2.10.)

## XIAO MG24 flash and battery

SCH sheets 6 and 7 and the PCB pads agree on U8 (P25Q32SH-UXH-IR).
EUSART0 routes SCLK to PA0, TX to PB0 (DI), RX to PB1 (DO), all on
ports A/B (DS Table 6.7). PA6 is GPIO CS with R22 pulling up to 3V3.
Keep CS high, SCLK and DI low and DO disabled when unclaimed.

| Phase and entry | Foreground owner and completion |
| --- | --- |
| Open | Claim EUSART0, LDMA 0/1 and the four pads. Keep Host, Device and Adapter stationary. Use mode 0 and the TIMER1 clock from `hal.drivers.clock_device()`. After the power-up delay SPI_NOR sends ABh in case U8 slept through reset. A busy erase ignores it. Poll BUSY before reading JEDEC identity and deriving size. |
| Awake | Use the shared byte and sector operations. Before B9h poll BUSY with the same one-second limit as erase. A timeout prevents sleep. |
| Asleep | Send only ABh, without ID clocks. Each power command ends on rising CS. Keep CS high for 20 µs even on transfer error, then retry wake on uncertainty. Puya P25Q32SH v2.0 AC characteristics give tDP 3 µs and tRES1 8 µs. |
| Battery | Claim PD3 and IADC0 with PD4 and its even analog bus. With the ADC open, raise PD3, wait 10 ms, sample once against ground with a 200 µs deadline, lower PD3 on success or error. No ISR accesses either device. |

### Flash timing

[Puya P25Q32SH v2.0](https://www.puyasemi.com/download_path/%E6%95%B0%E6%8D%AE%E6%89%8B%E5%86%8C/Flash%20%E8%8A%AF%E7%89%87/P25Q32SH_Datasheet_V2.0.pdf),
Table 5-3-1 limits READ (03h) to 50 MHz. Mode 0 launches on falling
edges and samples on rising edges (RM §21.3.3.2). Budget 7 ns from
SCLK low to valid DO (tCLQV at 30 pF) plus 6 ns MISO setup at VSCALE2
(DS Table 4.44). The low phase must exceed 13 ns. At the default
78 MHz EM01GRPCCLK plus 40 ppm a tick is 12.82 ns. Divide by two
misses setup. Divide by three would need a guarantee of equal half
cycles that the RM does not give. Budget one tick for the shorter
phase of an odd divider.

Use a 20 MHz ceiling. `spi_logic.divider` rounds 78.00312 / 20 up to
four (SDIV = 3), giving 19.5 MHz nominal and 25.64 ns per half cycle.
MISO setup has 12.64 ns to spare. DO can change at the next falling
edge (tCLQX ≥0), so hold is ≥25.64 ns against −21 ns required.
SCLK-to-MOSI is −3 to +8 ns, leaving 17.64 ns setup and 22.64 ns
hold against DI's 2 and 3 ns. Both phases exceed 3.5 ns. At VSCALE1
(Table 4.45) budget 10 ns MISO setup, −13 ns hold and −6 to +13 ns
for MOSI. The 39 MHz crystal plan divides by two with the same SCK.

Set normal slew to 6 on A and B in the application as it affects whole
ports (RM §24.3.3). The DS characterizes consecutive pins on one DBUS
at 15 pF. U8 uses DBUSAB but the pins are not consecutive. Check timing
on the board with D15–D17 unloaded. CS setup and hold relative to SCLK
rising are 5 ns each. No extra whole microsecond is needed. After GPIO
assertion the host checks the deadline before it can write TXDATA, and
it waits for TXC after the last falling edge before GPIO release. Even
one CPU cycle takes 12.82 ns. Reset and configuration between selections
also cover the 20 ns read and 30 ns write-to-status deselect intervals.

`board_selftest` sets the LDMA ceiling to the same 20 MHz. A 4096-byte
read with four command/address bytes takes 17 stages of up to 256 bytes,
at least 1.68 ms on the wire at 19.5 MHz. Report the divider-derived
SCK and 4096 × 10⁶ / elapsed µs in B/s for the complete post-wake read,
including the status poll and staging. Compare outside the interval.
Leave U8 awake for raw SFDP reads after a processor reset.

### Battery voltage

SCH sheet 4 routes VBAT through U6 (TPS22916CYFPR) to equal 10 kΩ
R17/R18, with no filter capacitor. TI TPS22916 Rev F, Switching
Characteristics for TPS22916C, gives typical turn-on of 1.7 ms at
3.6 V and 3 ms at 1.8 V. Allow 10 ms including margin (no specified
maximum). The divider's 5 kΩ times 0.9 pF sampling capacitance is
4.5 ns typical. DS Table 4.32 gives full scale VREF/gain. With VBGR
1.21 V and gain 0.5 the range is 0–2.42 V. A 4.2 V cell or the
SGM40567-4.2 charger gives 2.1 V, at most 2.121 V with 1% resistors.
Even 4.4 V gives only 2.222 V. Round code × 4840 / 4096 to mV.
USB can energize BAT without a cell, so voltage alone cannot prove presence.

## IADC

IADC0 uses NORMAL, gain 1 (0.5 for the battery), OSR 2, 12-bit right-aligned output, internal
1.2 V reference and DEVINFO scale/offset as in SDK `em_iadc.c:IADC_init`.
Configure CFG0, SCALE0, SCHED0 and CTRL while disabled. GPIO inputs use a
comptime-claimed pin and the appropriate port/parity ABUS field. Keep the
route until disabled. Internal inputs need neither. Use immediate triggering
from SINGLESTART for one single-ended conversion with no scan (ER §2.5).
(RM §§23.3.1–6, 23.5 SINGLE/STATUS, 24.3.1.)

| Phase | Sequence |
| --- | --- |
| Prepare | With IADC enabled, wait for SINGLEQEN, SINGLEQUEUEPENDING, CONVERTING, SYNCBUSY, SINGLEWRITEPENDING and SINGLEFIFOFLUSHING clear before changing input. Write SINGLE, wait for SYNCBUSY and SINGLEWRITEPENDING clear, then flush the FIFO with the queue disabled. Wait for SINGLEFIFOFLUSHING clear and FIFO empty, clear stale errors, then issue SINGLESTART. |
| Convert | Poll FIFO count and status and pop one fresh result, never the retained SINGLEDATA. Allocation, polarity, overflow or deadline fails the call. Before success require the single queue disabled, conversion idle and no write pending, and check errors again. |
| Recover | Issue SINGLESTOP, wait for queue disabled, conversion idle and pending writes clear, then flush and wait for flush completion before clearing IF. If cleanup fails, disable and reinitialize before another start. Confirm DISABLING clear before removing routes or gating. |

Use HSCLKRATE for source ≤40 MHz, ADC_CLK from 100 kHz to 10 MHz and
TIMEBASE rounded up to a ≥1 µs interval. Include five warmup intervals,
conversion, synchronization and FIFO flush in the deadline.
(RM §§23.3.2–3, 23.3.7.5, 23.5 CMD/STATUS, DS §4.12.)

## Watchdog

Use WDOG0 with ULFRCO, reset action, EM1/2/3 run bits on, DEBUGRUN off and
unlocked operation. Warning, window, PRS and EM4 blocking are off. The
period is `(2^(PERSEL+3)+1) / f_ULFRCO`. Choose the smallest PERSEL whose
minimum meets the request, reject out-of-range requests and report the
min/max from oscillator bounds. Save raw reset cause before clearing it
at startup. (RM §§8.3.1.17, 12.3.11, 12.5.15, 26.3–26.3.7, DS Table 4.30.)

Start checks the lock and pending LFSYNC, disables an already armed
unlocked watchdog during initialization, then clears IF, configures and
enables with synchronization. Reject another start while armed. Feed an
armed watchdog with one CLEAR after draining CMD synchronization, then
confirm command acceptance. Include synchronization latency in the feed
margin. An enable takes up to three ULFRCO cycles and a command up to
four, and the first feed after start waits for both, because no status
bit tells when the enable is done. Stop drains LFSYNC, clears EN, waits
for DISABLING, clears IF and closes the private gate. A synchronization
timeout reports failure with the clock still on for cleanup. If stop fails
before it clears EN, the watchdog still counts and can be fed.
(RM §4.2.4.4.4–5, §26.5 CFG/CMD/SYNCBUSY.)

## MSC and KV region

Link whole 8192-byte main-flash pages outside the image, RAM load image,
bootloader and metadata. Validate region layout, runtime geometry, hardware
lock and the entire aligned relative range before issuing a mutation. Use
one foreground owner and stage each program word in SRAM. Bounded backend
reads and writes allow up to 256 bytes with byte-aligned caller buffers.
An aligned empty transfer at the end is valid. (RM §§6.2, 6.3, 6.8 MSC_STATUS.)

| Phase | MSC sequence |
| --- | --- |
| Issue | From RAM with local IRQs masked, save the policy and lock, unlock, enable WREN with LPWRITE and IRQERASEABORT clear and clear stale terminal flags. Set ADDRB, check INVADDR/LOCKED and readiness for the command. Issue one ERASEPAGE or one WDATA followed by WRITEEND. |
| Wait | Require BUSY and PENDING both clear on two observations, as in the SDK. Check terminal WRITE/ERASE and error status. Underflow at burst end can be normal for program if WRITE confirms success. On failure or deadline issue ERASEABORT or WRITEEND as appropriate and wait within the separate cleanup budget. If flash is still unavailable, reset from RAM. |
| Restore | Record the first failure even if bits landed. Clear WREN and restore policy/lock and cache coherency before restoring PRIMASK. An erase then checks the full physical page by mapped reads, unused halves included. A program is not read back: the store does that, where it matters. |

Flash instruction and data accesses stall the CPU for a mutation. The
command and busy wait execute from RAM with interrupts masked for one
32-bit word program or one page erase, then interrupts are restored between
commands. At 25 °C the flash busy maxima are 45 µs per word and 14 ms per
page, plus software overhead in the masked interval. Board self-test
operation and cleanup budgets are each 1 ms per word and 50 ms per page.
Qualify production budgets across the operating envelope. Check linked
RAM placement including literals, callees and the reset path, and keep any
enabled NMI path RAM-safe. (DS Table 4.11, RM §6.3.12 and §6.8
MSC_WRITECTRL/WRITECMD/STATUS/IF, SDK `em_msc.c:writeBurst` and
`MSC_ErasePage`.)

In an image that claims the Secure Engine, an erase or a program first waits
for a running engine command. The wait counts against the caller's deadline.
Without a deadline the command's own limit ends it. Where interrupts are
masked the call returns `Busy` instead
([Sleep and flash](efr32mg24-crypto.md#sleep-and-flash)).

### Packing and recovery

RM §6.3.12 permits two programs per 64-bit double-word per erase. Use its
lower 32 bits only, leaving the upper half erased so two logical units
cannot spend the same physical program allowance. Set `read_size =
write_size = 4` and `erase_size = 4096` logical. Map aligned offset `n`
to `base + 2*n` and an aligned logical erase to one 8192-byte page. Size
regions in physical bytes, including test scratch and journal.

A program goes over whatever the target words read, as the store's backend
contract asks, and skips all-ones words.
Surface a failed operation even if its target still reads erased or the
mutation landed. The store reopens and interprets the flash just as after
a cut. In a sector that it goes on using, it programs some units again
that a cut or an error left behind, whatever they read. One cut or error
leads to at most two programs of a double-word. Two of them before the
page is erased again can make three, which exceeds the allowance even
though readback may still show erased ([limits](kv-store.md#limits), RM
§6.3.12).

### Radio coexistence

Keep the radio running during synchronous store calls. A callback delayed
by the mask can run late by one word program or one page erase (up to
45 µs or 14 ms at 25 °C, plus the masked software overhead). Frames in
that window may be lost or miss their ACK deadline. App-level work may
wait for the whole store call. The vendor Zigbee stack also uses
foreground NVM3 with its radio on. NVM3 can repack during a write and
erases through MSC (`sl_zigbee_token.c`, `nvm3_generic.h` Repacking,
`nvm3_hal_flash.c`).

No DMA may read or write flash during a mutation (RM §6.3.12). The UART
continues between SRAM and EUSART0, with the descriptor, ring and TX
source in SRAM. SPI finishes in the foreground before a store call begins. Thread settings and Zigbee datasets
call the store inline. In particular, `otPlatSettingsSet` persists a
frame-counter reservation before returning success even while the radio is
receiving. Size the watchdog and account for UART service gaps against
the flash window in the application.

## Interface bindings

Publish adapters only for initialized stationary handles. Retire them
before teardown. Stream and datagram I/O on a retired handle returns
NotConnected, connect returns IoError and disconnect is harmless. These
interfaces pass no deadline, so each adapter is created with a checked timeout
and starts a fresh deadline from it for every call. The typed handles take the
deadline from the caller. The
erased I²C interface reports Unsupported on a retired handle and
UnknownAbort on reentry. The typed handles report their detailed errors.

| Interface and consumers | Contract |
| --- | --- |
| UART `StreamDevice`, TestDevice and std.Io wrappers | Connect checks that UART is open. Disconnect leaves it open. Vectored calls report copied bytes, mapping receive errors to IoError and deadlines to Timeout. Typed flush waits for wire completion. |
| SPI `DatagramDevice` for ST77xx, Sharp LCD, SSD1306, SH1106, nRF24L01 and MPU6050 | Connect/disconnect bracket command and data. The display owns D/C and SPI owns CS, including active-high selections. Combined operations fill all replies. Full duplex clocks equal totals. Map transfer faults to IoError or Timeout and contention to DeviceBusy. The WS2812 transport needs a stronger inter-byte timing guarantee. |
| `I2C_Device` and address-bound `DatagramDevice` | Unshifted address, exact successful read count, one vector per direction, repeated START for register reads, and standalone general call for TLV493D reset. The datagram binding supplies no-op selection for displays and PCA9685, leaves full duplex Unsupported and maps protocol failures to IoError except Timeout. |
| `KvFlash` for `Store`, Thread settings, Zigbee datasets and the reset workload | Init, fetch and visit read, and recovery can mutate. Store, remove, purge and format use ordered synchronous read/program/erase. Thread get/set/add/delete/wipe and Zigbee enumeration, updates and deletion keep this lifetime. The reset workload wraps calls at selected cut points and keeps its journal outside the store region. Retired backends fail before accessing flash. |

ESP UART supplies the enqueue/flush split. RP2xxx `hal/drivers.zig`
supplies the synchronous SPI selection and I²C repeated-START adapter
patterns. [CH32V peripherals](ch32v-peripherals.md) supplies compare/PWM
and watchdog reset-cause patterns. See also [base interfaces](base-interfaces.md)
and [linked RAM checks](esp-ram-placement.md).

## Evidence

The host tests named here run with `zig build test` in the port and in its examples.

- Claims: the rejection cases of `add_ownership_rejection_tests` in `port/silabs/efr32/build.zig`.
- UART receive attribution and discontinuity: `uart_buffered_state.zig`, "both UART RX traces
  attribute late errors and repend an arrival during acknowledgement" and "ring exhaustion and
  independent hardware overrun require acknowledgement and an empty FIFO".
- SPI recovery order: `spi_trace.zig`, "SPI I/O recovery cuts SCK before DMA stop and holds CS on
  fault and diagnostics". LDMA quiescence: "LDMA Stop observes both idle registers, detaches,
  judges late ERROR and drains requests".
- I²C recovery against a racing bus: `i2c_test.zig`, "I2C recovery reconciles events at each
  register access" and "I2C cancels pending START across competing STOP before or after CLEARPC".
- TIMER and IADC synchronization: `timer_sequence.zig`, "TIMER pending write prevents setup, count,
  duty, stop and START", and `adc_sequence.zig`, "IADC defers start independently for queue disable,
  write sync and FIFO flush".
- Watchdog synchronization: `watchdog_sequence.zig`, "watchdog feed drains both sides of its only
  CLEAR and rejects disabled hardware".
- Flash command order and recovery: `flash_sequence.zig`, "MSC Issue waits for both readiness bits
  and issues exactly one word and WRITEEND" and "MSC Restore aborts expired erase, waits for
  quiescence and preserves timeout". RAM placement: `check_flash_ram.py`.
- Hardware behavior: the self-tests below.

## Self-tests

Each bare XIAO image reports its stage and first failure over the console
when available, and signals pass/fail with the active-low PA7 LED
(SCH sheets 5–6). Run timing and reset cases without a debugger halt.
Keep persistence regions outside any probe erase/download during the tests. RAM
placement is checked in the linked image before running the flash tests.
(RM §§19.3.5, 20.3.5, 21.3.4, 25.3.10, 26.3.2, 6.3.12.)

- **SPI and LDMA.** On USART and both EUSARTs read U8 SFDP in mode 0 at ≤1 MHz
  (PA6 CS, PA0 SCK, PB0 MOSI, PB1 MISO). Check signature and BFPT density of
  32 Mbit through a short polled read and a long staged vectored read with
  flash-backed TX, plus full duplex with reply offset by the command length.
  Require actual DONE on both DMA channels, exact transferred counts and
  matching SFDP bytes against an independent polled read of the same range,
  with intact guards. For the stale-request case block RX DMA with REQDIS and
  clock one real byte, wait for it in the receiver, then clean up. REQPEND does
  not show a request that REQDIS holds. Drain
  the receiver while RX is detached and verify it empty, since a byte left in
  it raises a new request, and arm a replacement with RX admitted but TX held
  off. Require the replacement
  canary and count unchanged before a fresh clock and require the fresh reply
  afterwards. Use a host register trace with a request surviving detach to
  require REQDIS and REQCLEAR in both setup and cleanup. Inject a deadline
  during shifting and a reset timeout. Require CS inactive, disconnect to end
  selection and a successful new transfer after the next connect retries
  reset. Independently copy distinct SRAM patterns via SWREQ in byte and
  aligned word modes, requiring DONE, changed destinations and intact guards.
  After SPI teardown on each EUSART send UART loopback data, require the
  following disable to complete, then reopen and send again: E302 freezes at
  that disable, not in the transfer before it. (SCH sheet 6 U8, JESD216 SFDP/BFPT DWORD 2, RM §§25.3.4–5, 25.7.17–20,
  ER §2.2.)

- **UART.** On USART0 and both EUSARTs use internal LOOPBK, crossing both ring
  wraps with short vectored calls, and check every byte plus wire flush.
  Overflow the RX ring and require a discontinuity before accepting a new
  marker. After reopen drain exactly one character, then verify RX IRQ service
  settles and empty read times out without an empty FIFO pop. Host FIFO traces
  inject a bad frame after an IRQ status sample and before the pop, and
  arrivals during flag clear. Require the same ordered clean bytes and
  per-frame errors on both IPs. (RM §§20.3.2.14, 21.3.2.6–7.)

- **I²C.** At Standard timing with internal pulls, require an observed address
  NACK and fresh MSTOP for 0x50 on the unloaded board. Hold SDA low in
  wired-AND with its I²C output route off. Require a timeout with no START,
  empty staging and no pending commands. Release SDA and require another
  address NACK and fresh STOP. Then drive a START without a STOP, require BUSY
  with both lines high and one more address NACK and fresh STOP. Use the host command traces above for queued
  START, positive and multi-leader cases that the bare board cannot supply.
  (SCH sheet 5, RM §§22.3.2–3, 22.3.8, 24.3.1.)

- **TIMER/PWM.** Require advancing free-running count, one fresh compare
  completion and a stable stopped count. On TIMER0 CC0/PA7 use a slow first
  period and read the routed pad before START and on both sides of an interior
  compare, bracketing reads with CNT to prove their phase before the first
  overflow. Repeat the phase-checked pad reads at zero and full duty,
  requiring constant output. At 1 kHz use TIMER2 capture with a divider that
  fits the 16-bit counter and fixed synchronous PRS routes for compare and
  overflow. Check period, compare offsets at two duties and old/new offsets on
  the two sides of a buffered update. Require no further captures after stop
  and TIMER1 still advancing. (RM §§13.3.3–4, Table 13.4, 13.5.64–65,
  19.3.3.5, 19.3.3.9, 19.3.6–7, MG24B220 header `TIMER2_CNTWIDTH`, SCH sheet
  5.)

- **IADC.** Alternate SUPPLY/VSS and SUPPLY/AVDD/4 against GND in immediate
  back-to-back calls and repeat across reinit. Require one fresh FIFO pop per
  start, no FIFO/allocation error, ground below 1/16 scale and the AVDD/4
  sample above half scale and below saturation on the 3.3 V rail. Trace the
  status immediately before each START and at successful return, and on a host
  defer each queue-disable, flush or write completion independently to check
  that START waits for all three. (RM §23.3.5.2 Table 23.4, DS §4.12, SCH
  sheet 3.)

- **Watchdog.** With a 100 ms requested minimum, clear stale retained state
  and write a complemented attempt marker before arming. Feed at once, since
  the first feed takes longest, and again at half the earliest unfed expiry. Only after reaching the midpoint between latest unfed
  expiry and earliest fed expiry, write a distinct complemented checkpoint in
  BURAM, committing its check word last. Stop feeding and bound the reset wait
  using latest fed expiry plus synchronization margin. On reboot consume the
  markers before reporting. Pass only with a valid checkpoint for this attempt
  and a WDOG0 cause. WDOG0 with the attempt alone, a torn checkpoint or a
  missing reset fails. A power-on, pin or SYSREQ reset starts the test over,
  since a debug probe can cut a run short. Wait before arming, so that a probe
  can halt the chip. (RM §§12.3.11, 17, 26.3, DS Table 4.30,
  [retained reset state](efr32mg24.md).)

- **Flash.** Erase scratch, program distinct alternating words and confirm
  that upper halves remain erased. Program one word a second time and require
  that this only clears bits. Require an out-of-region write to fail without
  changing its target. Then erase the known dirty page, check
  every byte and verify image and adjacent page sentinels. Exercise an
  injected invisible program failure in the KV backend trace on initial open
  and at an append header. Return the error, reopen, and verify that the first
  case erases the sector before it is used and the second programs the failed
  double-word once more without an erase, and that both persist the value. (RM §§6.3, 6.3.12, [KV fault model](kv-store.md).)

- **KV reset.** Use an image-bound journal and prove each planned watchdog cut
  reached the selected boundary. Replace and remove distinct keys through
  compaction. Reboot after each cut at a program boundary or before erase, and
  repeat the workload with cuts inside erases and programs. Require that at
  least one cut fell inside an erase, and report what each left. After every
  cut require the workload's exact affected-key outcome at commit boundaries,
  old-or-new where allowed, and every unaffected key unchanged. Require a
  detached power cycle with a known committed key for the separate power-cycle
  result. A replayed verdict alone gives no new evidence of a cut. (See [KV
  evidence](kv-store.md#evidence).)

## Open questions

- What service gap and sustained UART baud hold against an independent peer
  under worst-case supported RAIL traffic?
- What SCK and staging cutoff keep each SPI FIFO supplied, and what CS and pad
  timing margins hold with the fitted device and all four modes?
- How do I²C rise/fall, stretch, repeated START and arbitration recovery look
  with a known target and a competing leader?
- What are the PWM pad timing limits under live update and the IADC errors
  with known low- and high-impedance sources?
- What are watchdog synchronization and flash busy times at operating corners?
  Measure abort during erase on scratch pages, and cut measured
  supply during program and erase to check for unstable cells across cold boots.
  A watchdog reset during either is [measured](kv-store.md#evidence).
- What does RAIL deliver, drop or acknowledge when a callback is delayed by a
  full page erase? Compare over-the-air frames and ACK timing with RAIL events
  during a synchronous settings write that compacts the store.
