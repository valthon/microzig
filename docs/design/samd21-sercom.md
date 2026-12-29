# SAMD21 SERCOM: I2C, SPI, UART and NeoPixels

Covers: port/microchip/samd21/src/hal/sercom.zig, port/microchip/samd21/src/hal/sercom_rates.zig, port/microchip/samd21/src/hal/i2c.zig, port/microchip/samd21/src/hal/i2c_steps.zig, port/microchip/samd21/src/hal/spi.zig, port/microchip/samd21/src/hal/uart.zig, port/microchip/samd21/src/hal/ws2812.zig, port/microchip/samd21/src/hal/drivers.zig, port/microchip/samd21/src/boards/adafruit_circuit_playground_express.zig

Citations are those of [`samd21.md`](samd21.md): "DS" is the data sheet DS40001882L, "ER" the
silicon errata DS80000760M. The ATSAMD21G18A is device variant A, so where the data sheet has one table
per variant, the table for variant A is cited. "UM10204" is NXP's I2C-bus specification,
[Rev. 7.0](https://www.nxp.com/docs/en/user-guide/UM10204.pdf).

## Purpose

Host-side drivers for the SAMD21's serial blocks: an I2C controller, an SPI controller, a UART, and
WS2812 output through SPI. SPI, UART transmit and the NeoPixels move data by DMA
([`samd21-dmac.md`](samd21-dmac.md)), I2C and UART receive by interrupt, and every wait ends. The first
users are on the Adafruit Circuit Playground Express: the LIS3DH, the 2 MB flash, ten NeoPixels, and
I2C, SPI and UART on the pads.

Not covered: I2C and SPI client modes, Fast-mode Plus and High-speed I2C, 10-bit addresses, 9-bit
UART frames, RS-485, IrDA, LIN, auto-baud, and running in standby.

## Code map

In `port/microchip/samd21/src/hal/`:

- `sercom.zig`: `Block(number)` with `enter`, `acquire`, `release`, `leave` and `advance` for the claim of a
  SERCOM, `connect` for its clocks, `reset`, `synchronize`, and `attach` for a pin, checked against the pad
  table of DS Table 7-1. `Sharing(Io)`: the claim without registers.
- `sercom_rates.zig`: baud and timing arithmetic. Pure.
- `time.zig:Timeout`: the wait of all drivers, described in [`samd21.md`](samd21.md).
- `spi.zig:Bus(config)`: `init`, `deinit`, `write`, `read`, `transceive`; `select`, `deselect` and the
  same transfers for the adapter that holds the bus. `Engine(Io)`: the transfer state machine
  without registers.
- `i2c.zig:Bus(config)`: `init`, `deinit`, `writev_then_readv` and its shorter forms, `start`,
  `poll`, `cancel`, `recover`, `interrupt`. `i2c_steps.zig:Engine(Io)`: the transaction state machine
  without registers.
- `uart.zig:Port(config)`: `init`, `deinit`, `write`, `flush`, `read`, `take_errors`, `log`,
  `interrupt`. `Engine(Io)`: the rings and both handlers without registers.
- `drivers.zig`: `SPI_Device(Bus)`, with a chip-select pin; `I2C_Device(Bus)` for all devices of a bus and
  `I2C_DatagramDevice(Bus)` for one; `UART_StreamDevice(Port)`. Shaped as in `port/raspberrypi/rp2xxx/src/hal/drivers.zig`.
- `ws2812.zig:Ws2812(config)`: `init`, `write([]const Color)`, `flush`, `deinit`, with
  `drivers.led.ws2812.Color`. `Engine(Io, led_count)`: the state machine without registers.

Configurations are comptime, so a wrong pin, an unreachable rate or a missing interrupt handler is a
compile error. State lives in the instantiated type, because the interrupt handler has no argument.

## Pins and pads

| Function | Pins | SERCOM, pads (mux) | Register choice |
| --- | --- | --- | --- |
| LIS3DH I2C | SDA PA00, SCL PA01 | 1, PAD0 and PAD1 (D) | fixed by the I2C mode |
| LIS3DH interrupt | PA13 | `EXTINT[13]` (A) | read as a GPIO level by the driver |
| SPI flash | MISO PA16, MOSI PA20, SCK PA21; select PB22 | 3, PAD0, PAD2, PAD3 (D) | `DIPO` 0, `DOPO` 1; select by GPIO |
| NeoPixels | PB23 | 5, PAD3 (D) | `DOPO` 2. SCK is PAD1, left unconnected |
| Pad I2C | SDA A5 PB02, SCL A4 PB03 | 5, PAD0 and PAD1 (D) | fixed |
| Pad UART | TX A7 PB08, RX A6 PB09 | 4, PAD0 and PAD1 (D) | `TXPO` 0, `RXPO` 1 |
| Pad SPI | SCK A1 PA05, MISO A2 PA06, MOSI A3 PA07 | 0, PAD1, PAD2, PAD3 (D) | `DIPO` 2, `DOPO` 2 |

Sources: DS Table 7-1 for the mux, DS 26.8.1 and 27.8.1 for the pinout fields. PA16, PA20 and PA21
also have a second SERCOM mux, which the flash does not need; the other pins have one SERCOM each.

DS Table 7-5 names the 48-pin package's I2C pins: PA08, PA09, PA12, PA13, PA16, PA17, PA22 and PA23.
Neither I2C bus of this board is on them, although the vendor's Arduino core and CircuitPython use
these pins for I2C. They have the SERCOM function but not the I2C pad's input filter and drive (DS
Table 37-16), so:

- 100 and 400 kHz only. Faster modes are not offered on any pin.
- The pins use strong drive. A normal pin sinks 2.5 mA, below the 3 mA of the I2C specification
  (UM10204 Table 10), and 10 mA with `DRVSTR` (DS Table 37-15). This allows pull-ups down to 1 kΩ at
  3.3 V.
- External pull-ups are required. The internal ones, 20 to 60 kΩ, would give a rise time of 1.7 to 5.1 µs
  at 100 pF, and with them alone SCL stays low in I2C mode. A 300 ns rise at 100 pF needs 3.5 kΩ or less.

In USART and SPI mode `PULLEN` gives only a pull-down (DS 26.5.1, 27.5.1). A UART input without a
connected sender therefore floats, and may report framing errors.

## Sharing a SERCOM

PB23 has only one serial function, SERCOM5 PAD3, and no timer output on this package. PB02 and PB03
have only SERCOM5. The alternatives for an image that wants both:

| Option | Cost | Verdict |
| --- | --- | --- |
| **Share SERCOM5 in time.** The NeoPixel frame takes the block for about 0.34 ms, then gives it back | an I2C call can wait for one frame, plus the time to configure the block again (not known; the self-test measures it); no foreign I2C host on that bus | **chosen**: DMA does the timing, interrupts stay on, no other block is used |
| TCC-paced DMA to `PORT.OUTSET` and `OUTCLR` | three requests per bit, 2.4 million a second, so 20 CPU cycles for each including descriptor swaps; three channels, one TCC, one byte per bit; edges move with bus traffic, against ±7 cycles (150 ns) of tolerance | no: no measured margin, and it would starve audio |
| CPU-timed GPIO | interrupts off for 0.3 ms per frame (CircuitPython and the Arduino library do this). A 1 Mbaud UART overruns after 3 characters, 30 µs | no |
| Pad I2C on another SERCOM | PB02 and PB03 have none. PB08 and PB09 (SERCOM4) would work but are the UART pads and are not labelled SCL and SDA | possible in an image by configuration, not the board default |
| Bit-banged pad I2C | CPU time for the whole transfer, and new code for one board | no |

Sharing needs no special build. Any two drivers on one SERCOM work the same way:

- A driver acquires the SERCOM for one transaction or frame and releases it at the end. The UART
  holds it from `init` to `deinit`, because data can arrive at any time.
- `sercom.zig` remembers which driver configured the block last. If that is still the caller,
  `acquire` is two comparisons. If not, it calls the last driver's `detach`, which returns its pins
  to GPIO, and then the new driver resets and configures the block and attaches its pins.
- A driver's `init` goes through the claim before it touches a pin, since another driver can have the
  same pins. I2C and UART acquire the block. SPI and the NeoPixels only put their pins to rest, with
  `enter`: it makes the last user leave, so that its next `acquire` attaches its pins again. All
  return `Busy` if another driver holds the claim.
- I2C pins detach as inputs. Both lines are high at that time and stay high through the pull-ups, so
  devices on the bus see nothing. The NeoPixel pin detaches as an output at low. SPI pins detach at
  their idle levels, SCK as `CPOL` says and MOSI low, both as outputs, and MISO as an input. A device
  that stays selected while the block is lent out sees no clock edge.
- When the I2C driver takes the block back, it reads both pins as GPIO inputs first. If one is low,
  something happened on the bus meanwhile, and it runs `recover`. It does not test for pull-ups again.
- A frame ends by itself, so an I2C call waits for it within its own deadline. An I2C transaction
  started with `start` ends only when its owner calls `poll` or `cancel`, so `Ws2812.write` returns `Busy` at
  once instead of waiting. A wait for a frame calls the claim holder's `advance`, which is `poll` of
  its DMA channel, so it also works in an ISR and with interrupts masked.
- `deinit`, of every driver, first ends its own transfer as its table says. Then, in one critical section,
  it compares `last_user` with itself. If they are equal, nobody else can hold the claim, since `acquire`
  sets `last_user`: it returns its pins, so that none floats, resets and disables the block, and clears
  `last_user` and its own claim. If they differ, `detach` has already returned its pins, the block belongs to
  another driver, and `deinit` touches neither. It never waits for another driver's frame. This is `leave`
  in `sercom.zig`. A driver whose transfer or setup failed calls it too, so the next `acquire` configures
  the block again.

| Field, for each SERCOM | Written by | Read by | Guard |
| --- | --- | --- | --- |
| `owner`: the driver that holds the claim, or none | `acquire`, `release`, `leave` | every `acquire` and `enter` | critical section |
| `last_user`: the driver whose settings and pins are in place | `acquire`, `enter`, `leave` | `acquire`, `enter`, `leave` | critical section |
| `detach` and optional `advance` of a driver | comptime constants | `acquire`, `enter` and `leave` call `detach`, `advance` calls `advance` | none needed. `advance` exists only where a claim ends by itself, that is for the NeoPixels |
| SERCOM registers and pin mux | the owner; `detach` inside `acquire` and `enter` | hardware | the claim |

A claim that ends by itself always belongs to a running DMA channel. `Ws2812.write` takes the claim and
starts the channel in one critical section, and the channel's end releases the claim in the critical
section that takes the DMA result. So an ISR that preempts `Ws2812.write` finds either no claim, and
takes it, or a frame that `advance` can bring to its end. In the first case `Ws2812.write` returns
`Busy`.

A second I2C host could begin a transfer while the block is lent out and would not be seen. The
pads' bus must therefore have one host in an image that also uses the NeoPixels.

## Invariants

- **Bus clock, then generic clock, then reset.** `init` opens the APB gate, connects the core
  channel, and resets the block. The slow clock of all SERCOMs is one shared channel (DS 15.8.3): a
  driver connects it and never disconnects it, and then keeps its APB gate open (ER 1.5.1).
- **Every wait is bounded.** `SYNCBUSY` and reset waits by a count of 1,000 reads; everything longer by
  `time.Timeout`, which also ends with interrupts masked. A wait looks for its event once more after
  the limit has passed, so a long preemption alone is no time-out. A `null` timeout means the default
  given in this document, not forever.
- **Every handler exit from a running phase leaves no enabled interrupt flag set,** except `RXC` with
  unread data. An exit either clears the flag by its bus action or drops the enables and then clears
  the flags. The interrupt line follows the flags, so any other exit would enter the handler again
  without end.
- **After an error the block is reset** before the next transaction. A NACK and a lost arbitration
  are results, not errors of the block.
- **DMA channels are claimed in `init`,** which can fail with `NoChannel` or `Timeout`, and kept until
  `deinit`: two for each SPI bus, one for the UART and one for the NeoPixels.
- **I2C and UART hold off a standby while they need their clock** ([low power](samd21-low-power.md#holds)): the UART from
  `init` to `deinit`, since bytes can arrive at any time, and I2C from the start of a transaction until its result is
  taken. SPI holds nothing, because each call waits for its last bit. Nor do the NeoPixels: their DMA channel is enabled
  while a frame is sent.
- **Whole-register writes.** `INTFLAG` and `STATUS` are write-one-to-clear and never
  read-modify-written. I2C `STATUS` is written only to force the bus idle, right after enable, when
  there is no clock hold to disturb (ER 1.15.11).
- **`DBGCTRL.DBGSTOP` stays 0** (ER 1.15.2). The software reset does not clear it, so `init` writes
  it.
- **Every pin a driver takes has its input buffer on,** so `PORT.IN` shows the real level.

How the drivers treat the errors of a DMA channel's `start`:

| Error | SPI | UART | NeoPixels |
| --- | --- | --- | --- |
| `InvalidLength` | impossible: an empty transfer returns before it, a long one is split | impossible: a part of the ring has at least one byte, and the ring size is checked at comptime | impossible: the frame length is checked at comptime |
| `Timeout` (the channel does not reset) | as a DMA error, `DmaFailed`. If the receive channel already runs, it is stopped | as a DMA error, `transmit_failed` | as a DMA error, `DmaFailed` from this `write`; no frame has started |

## I2C

### Timing

The hardware counts the high time only after it sees SCL high, so the period grows with the rise
time: `fSCL = f / (10 + BAUD + BAUDLOW + f × tRISE)`, with `TLOW = (BAUDLOW + 5) / f` and `THIGH =
(BAUD + 5) / f` (DS 28.6.2.4.1). `TBUF` and the start and stop times follow `TLOW`.

The values are chosen so that even at the clock's fastest rate, with no rise time at all, the bus is
not over its limit. The high time gets its minimum and the low time gets the rest, which gives data
the most time to settle.

| Clock, bus | `BAUD`, `BAUDLOW` | `TLOW`, `THIGH` at the fastest clock | Rate at 0, 215 and 300 ns rise, nominal clock | Slowest: slowest clock, 300 ns |
| --- | --- | --- | --- | --- |
| 48 MHz, 400 kHz | 25, 88 | 1.90 µs, 0.61 µs | 390, 360, 349 kHz | 330 kHz |
| 48 MHz, 100 kHz | 225, 255 | 5.31 µs, 4.69 µs | 98, 96, 95 kHz | 89 kHz |
| 8 MHz, 400 kHz | 0, 11 | 1.96 µs, 0.61 µs | 381, 352, 342 kHz | 334 kHz |
| 8 MHz, 100 kHz | 28, 44 | 6.00 µs, 4.04 µs | 98, 96, 95 kHz | 92 kHz |

215 ns is the typical and 300 ns the maximum rise time in DS Table 37-68, at 400 pF. The I2C
minimums are 1.3 and 0.6 µs at 400 kHz, 4.7 and 4.0 µs at 100 kHz (UM10204 Table 11). Both fields are
8 bits, so at 48 MHz and 100 kHz `BAUDLOW` stops at 255 and `BAUD` takes the rest. At 48 MHz the
longest setting is 520 cycles, 92 kHz. It is 94.2 kHz at the fastest clock, so a request below that is
a compile error. `SDAHOLD` is 300 to 600 ns.

### Use of the hardware

- **One interrupt per byte, in both directions.** A byte takes 23 to 25 µs at 400 kHz, about 1,100
  CPU cycles at 48 MHz. The hardware holds SCL low until the handler has acted, so a late handler
  makes the transfer longer and loses nothing. There is no limit on length or on the number of
  buffers.
- **Smart mode is off** (`SMEN` 0). The handler reads `DATA` and then writes `ACKACT` and `CMD`
  together, so the acknowledge of each byte is one explicit command: 2 for ACK and the next byte, 3
  with NACK for STOP (DS 28.10.2).
- **SCL low time-out** (`LOWTOUTEN`): when SCL stays low for 25 to 35 ms, the hardware lets go of it,
  sends a STOP and reports an error (DS 28.10.1). This needs a 32 kHz slow clock (DS 28.6.3.1), which
  generator 2 provides. That oscillator runs between 25.6 and 38.0 kHz at up to 85 °C (DS Table
  37-56), so the real limits are 21.5 and 45 ms. `Config.stretch_limit = .none` turns the
  time-out off for devices that stretch longer.
- **The time-out also counts our own hold.** With interrupts masked for longer than 21.5 ms in the
  middle of a transaction, the hardware can end the transaction, and the result is `Timeout`. The
  longest mask in the HAL is the 6 ms of a flash row erase.
- **Not used:** `SEXTTOEN` and `MEXTTOEN`. These SMBus rules count the stretching of a whole message
  or byte and would end legal I2C transfers. `INACTOUT` is also off: its description says the bus
  counts as inactive while a device holds SCL low (DS 28.10.1), and it acts after 50 to 210 µs. This
  driver itself holds SCL low that long when an interrupt is late. The deadline covers the case it
  is meant for. `ADDR.LEN` is not used either.

**DMA for reads is a later step.** With smart mode and `ADDR.LEN` the DMAC can store 1 to 255 bytes
without the CPU (DS 28.6.4.1). It needs a second read path with its own phase, errors and data setup
time. The self-test measures the CPU time of a 192-byte read, the LIS3DH's full FIFO. DMA reads are
worth that path if the time is a load an application notices, or if audio or the UART miss a deadline
during such a read.

### Pull-up test

`init` tests for pull-ups before it attaches the pins, and drives neither line. A line that starts high
and has a strong pull-up stays high. A weak one can dip below a device's input threshold, which a device
can take for a START; the next real START resets it.

1. Both pins are GPIO inputs with the internal pull-down. After 50 µs a line that reads high has a
   pull-up. An external pull-up of up to 16 kΩ wins against the strongest pull-down, 20 kΩ, at the
   input's high level of 0.55 × VDD (DS Table 37-15). A weaker one is too slow for either bus speed at
   100 pF.
2. A line that reads low has no pull-up, or something holds it low. The pin changes to the internal
   pull-up for 50 µs. If the line rises, nothing holds it, and `init` returns `NoPullUp`. If it stays
   low, `init` runs `recover` and then the test once more. `BusStuck` ends `init` too.
3. The internal pulls are turned off.

50 µs is twice the time constant of 60 kΩ with 400 pF.

`NoPullUp` comes only from `init`. After it the bus is `off` and both pins are inputs, so no adapter
ever sees this error. A pull-up that disappears later makes the bus look low, which is `BusStuck`.

### Phases

| Phase | Bus | Entered by | Left by | Owner of the transition |
| --- | --- | --- | --- | --- |
| `off` | pins are inputs | reset, `deinit`, a failed `init` | `init` | foreground |
| `idle` | free | `init`, `poll` that returns a result, `cancel` after the STOP, `recover` | `start` | foreground |
| `writing` | address or data byte in flight | `start`, or a repeated start for a write | `MB` | ISR |
| `reading` | read address or byte in flight | `start` or a repeated start, with a read address | `SB`, `MB` | ISR |
| `stopping` | STOP being sent, or the bus belongs to another host | last byte, NACK, lost arbitration | `poll`: `BUSSTATE` idle, or at once after lost arbitration | foreground |
| `failed` | unknown | time-out, also of a blocking call that finds the bus busy, bus error, `cancel`, a failed `recover` | `recover`, called by the next transaction | foreground |

`start` writes `ADDR` only while `BUSSTATE` is idle, and returns `Busy` otherwise. In one critical
section it clears all interrupt flags, enables `MB`, `SB` and `ERROR`, and writes `ADDR`. The enables are
written only if this driver's handler is installed, since no other handler could clear the flags.

The blocking calls try again while another host has the bus or a NeoPixel frame has the SERCOM, for as
long as their time-out, and then return `Timeout`. After a busy bus the phase is then `failed`, because
the other host may have gone without a STOP. Any other `Busy` returns at once: a transaction of this bus
ends only when its owner polls. The transaction itself gets the whole time-out again when it starts. If
the bus becomes busy between the check and the write, the hardware waits for it (DS 28.10.9), and the
deadline covers that too.

A finished transaction keeps its result until `poll` returns it, and an error keeps the bus until then
too. Otherwise a transaction from an ISR could recover the bus and drop the error before its owner has
seen it. A transaction that fails releases the SERCOM with `leave`, so the block is reset and lets go of the
lines. A blocking call that only found a busy bus has started nothing: it releases the block as it is, and the next
transaction recovers the bus. `init` leaves the bus forced to
idle, because the state after enable is unknown and an address written then is an error (DS
28.6.2.3, 28.10.9).

### Ownership

| Field | Written by | Read by | Guard |
| --- | --- | --- | --- |
| `phase`, `result` | foreground, ISR | both | critical section |
| write and read position | ISR while a transaction runs; `start` before | both | phase |
| caller's buffers | ISR from `start` until `poll` returns the result or `cancel` returns | caller after that | phase |
| `deadline` | `start` | `poll` | foreground only |
| SERCOM claim | `start` acquires; the `poll` that returns a result or an error, or `cancel`, releases. `recover` and `init` acquire and release within the call | all drivers of that SERCOM | critical section in `sercom.zig` |

### Handler

`MB`, `SB` and `ERROR` share one handler. It first reads `INTFLAG` and `STATUS` once and decides from
that copy, in this order. The first row that matches is used.

| Found | Bus action | What clears the flags | Enables | Next phase, result |
| --- | --- | --- | --- | --- |
| no flag | none | nothing to clear | as they are | unchanged |
| `LOWTOUT`, `SEXTTOUT` or `MEXTTOUT`, with or without `MB` or `SB` | none: the hardware let go of the bus and sent a STOP | 1 written to `MB`, `SB` and `ERROR` | all dropped | `failed`, `Timeout` |
| `BUSERR` | none | same | all dropped | `failed`, `BusError` |
| `ARBLOST`, with or without `MB` | none: the bus is not ours | same | all dropped | `stopping`, `ArbitrationLost` |
| any other `ERROR` (`LENERR`), `MB` and `SB` together, `SB` in `writing`, `MB` without NACK in `reading` | none | same | all dropped | `failed`, `BusError` |
| `MB` with NACK | STOP (`CMD` 3) | the command | all dropped | `stopping`; `DeviceNotPresent` for an address, `NoAcknowledge` for data |
| `MB`, more to write | write `DATA` | the write | kept | `writing` |
| `MB`, all written, a read follows | write `ADDR`: repeated start | the write | kept | `reading` |
| `MB`, all written, no read | STOP (`CMD` 3) | the command | all dropped | `stopping`, done |
| `SB`, more to read | read and store `DATA`, then ACK and next byte (`CMD` 2) | the command | kept | `reading` |
| `SB`, last byte | read and store `DATA`, then NACK and STOP (`CMD` 3) | the command | all dropped | `stopping`, done |

- `ERROR` is cleared only by writing 1 to it. `MB` and `SB` are cleared by a write of `ADDR` or `DATA`,
  by a command, or by writing 1, which does not touch the bus (DS 28.10.6).
- Enables are dropped with a write to `INTENCLR` before the flags are cleared.
- The errors come first because a bus error also sets `ARBLOST` (DS 28.10.7), a time-out also sets
  `BUSERR` (DS 28.10.1), and all of them can come with `MB` or `SB`. After a lost arbitration or a bus
  error no command is allowed (DS 28.6.2.4.2).
- `LENERR`, `SEXTTOUT` and `MEXTTOUT` cannot occur, as `ADDR.LENEN` and their enables are 0. They have
  a row so that no state of the register can leave a flag set.
- `ADDR`, `DATA` and `CMD` are synchronized (DS 28.10.8). The handler waits, bounded, for
  `SYNCBUSY.SYSOP` after its action, so that it does not see the old flag again. If that wait runs
  out, the exit is that of a bus error.

### Events × phases

| Event | `idle`, `off` | `writing`, `reading` | `stopping` | `failed` |
| --- | --- | --- | --- | --- |
| `MB`, `SB`, `ERROR` | impossible: interrupts off | handler, table above | flags may be set, but no interrupt is enabled; the next `start` clears them | discarded by the reset in `recover` |
| Bus error or SCL time-out during the STOP | n/a | n/a | the bus does not become idle; at the deadline `poll` returns `Timeout` and goes to `failed` | n/a |
| Flag set while the foreground holds a critical section | n/a | `poll` runs the same handler function itself; `cancel` drops the enables, so the later entry finds none | n/a | n/a |
| Deadline | n/a | `poll` cancels and returns `Timeout` | `failed`, result `Timeout`; not after lost arbitration, where `poll` does not wait | n/a |
| Interrupts masked beyond the SCL time-out | n/a | `LOWTOUT`, found by the next handler run | no effect: SCL is not held by us | n/a |

### Entry points × phases

| Call | `off` | `idle` | `writing`, `reading` | `stopping`, result not taken | `failed` |
| --- | --- | --- | --- | --- | --- |
| `init` | runs: claim as for `start`, pull-up test, frees a stuck bus | assertion | assertion | assertion | assertion |
| `start` | assertion | runs; waits for a NeoPixel frame, 1 ms at most; `Busy` if another driver holds the SERCOM or the bus is busy | `Busy` | `Busy` | `Busy` before the error is taken, then runs `recover` first |
| `poll` | assertion | `null` | runs the handler function once; cancels after the deadline | result once the bus is idle | returns the error once, then `null` |
| `cancel` | assertion | returns | drops enables and flags, releases the claim, to `failed` | waits for the STOP, 1 ms at most, drops the result, releases the claim, to `idle`; without a STOP to `failed` | drops an error not yet taken; releases the claim if this bus still holds it, which it does not after a `poll` returned the error or after an earlier `cancel` |
| `recover` | assertion | runs; claim as for `start` | `Busy` | `Busy` | `Busy` before the error is taken, then runs; claim as for `start` |
| `write`, `read`, `write_then_read` | assertion | `start`, then `poll` until a result | `Busy` | `Busy` | `Busy` before the error is taken, then recovers and runs |
| `deinit` | returns | runs | cancels, then runs | waits for the STOP, bounded | runs |
| `interrupt` | returns: nothing enabled | returns | services the event | returns | returns |

`cancel` takes the place of the final `poll`: it returns no error, and the next `poll` returns `null`.
The next `start` runs `recover` if the bus is left in `failed`. When the deadline ends a transaction,
`poll` cancels it in the same way and returns `Timeout` itself.

The blocking calls work in any context, also with interrupts masked, since `poll` runs the handler
function. Only `start` needs the interrupt handler installed, and without it does not compile. A bus
shared by the foreground and an ISR is refused with `Busy`, not corrupted.

### Recovery

`recover` runs after `failed`, and `init` runs it when a line is held low, since a reset in the middle
of a read leaves a device driving SDA.

It resets the SERCOM, so it first acquires the claim as `start` does: it waits for a NeoPixel frame, and
returns `Busy` without touching the block or the pins if another driver holds the claim. This holds for a
direct call and inside `start`. `init` acquires before its pull-up test and holds the claim through the
`recover` it runs. A direct call and `init` release the claim at the end, also after an error.
`start` keeps it for the transaction, and releases it if the recovery fails.

1. Reset the SERCOM. A protocol violation can hang the block, and this is the documented way out (DS
   28.6.2.3).
2. Return both pins to GPIO as inputs. The driver sets the output latch low before it changes a direction to
   out, so out means low and in means released. The latch is also the direction of an internal pull.
3. SCL low: wait 1 ms for it to rise, else `BusStuck`. No pulse can help. The 1 ms is a choice.
4. SDA low: up to nine SCL pulses (UM10204 3.1.16) of 5 µs low and 5 µs high, until SDA is high; then
   a STOP. The STOP needs a pulse too, and a device that has bits left can drive the next one low there.
   Then the pulses go on, within the same nine. Still low: `BusStuck`.
5. Attach the pins, enable, force the bus state idle.

The pulses and the STOP take about 0.1 ms when SCL is free. The next transaction after `BusStuck` tries
again.

### Errors at the interfaces

A write of no bytes is an address probe. A read of no bytes is `NoData`, and nothing is written before
it. The adapters refuse reserved addresses. The functions of `Bus` take any address.

| Driver error | `I2C_Device` | `I2C_DatagramDevice` |
| --- | --- | --- |
| `DeviceNotPresent`, `NoAcknowledge` | unchanged | `IoError` |
| `Timeout`, `BusStuck` | `Timeout` | `Timeout` |
| `ArbitrationLost`, `BusError`, `Busy` | `UnknownAbort` | `IoError` |
| reserved or illegal address | unchanged | `Unsupported` |
| `NoData` | unchanged | a read of 0 bytes, no error. `write_then_read` only writes |
| `NoPullUp` | cannot occur: only `init` returns it, and an adapter needs an initialized bus | cannot occur |

`I2C_Device` has no error for a busy bus, hence `UnknownAbort`.

## SPI

Blocking, controlled by the foreground, with a claim of the SERCOM per transfer. Modes 0 to 3, 8 bits,
MSB or LSB first.

**Clock.** `fSCK = f / (2 × (BAUD + 1))` (DS Table 25-2). The host's shortest legal period is 84 ns
(DS Table 37-67), so the 12 MHz step, 81.6 ns at the fastest clock, is out. The steps are 8, 6, 4.8
and 4 MHz and down, at a 48 MHz clock. The driver takes the fastest step whose nominal rate is not
above the request, and 8 MHz when the request is higher. A step can run 2 % fast without USB.

**Transfers.** Below 16 bytes the CPU moves the data, as setting up two channels costs time too. The
limit is CircuitPython's; the self-test measures the real crossover and the constant follows it. An
image can set another one with `Config.dma_threshold`. Otherwise:

| Call | Receive channel | Transmit channel | Ends when |
| --- | --- | --- | --- |
| `transceive` | to the buffer | from the buffer | both channels done, then `TXC` |
| `read` | to the buffer | fixed fill byte | both channels done, then `TXC` |
| `write` | none; received bytes are dropped | from the buffer | transmit channel done, then `TXC` |

- The receive channel starts first and has the higher priority. In a transfer that receives,
  `BUFOVF` means `Overrun`. `IBON` is set, so that it shows at once. Without `IBON` the overflow adds a
  zero to the received data (DS 27.6.2.7), and the channel would store it.
- Every transfer ends with `TXC`, in the CPU path too. The last byte is in the receiver with its last
  sampled bit (DS 27.6.2.6.1), which in modes 0 and 2 is half a clock period before SCK is idle. The
  select must not rise before that.
- `TXC` is cleared before the last byte can be written, that is before the channel starts. A `write`
  then drains the receiver and clears `BUFOVF`, so that the next `read` starts empty.
- In the CPU path at most two bytes are in flight, so the two-level receive buffer cannot overflow
  even when interrupts stall the loop.
- `transceive` with unequal lengths is not offered. Transfers longer than 65535 bytes are split.
- Hardware chip select (`MSSEN`) is not used: it rises between characters (DS 27.6.3.5). The adapter
  drives a GPIO.
- `select` configures the block, if another driver has used it, before the adapter drives the select
  low. A bus with other settings on the same pins can have left SCK at the other level, and the change
  would be a clock edge. `selected` belongs to one configuration. An image with two on the same
  pins selects devices on one of them at a time, and initializes both before the first select.

| Phase | Entered by | Left by | `write`, `read`, `transceive` | `SPI_Device.connect` | `deinit` |
| --- | --- | --- | --- | --- | --- |
| `off` | reset, `deinit` | `init` | assertion | assertion | returns |
| `idle` | `init`, end of a transfer | a transfer | runs; `Busy` if another driver holds the SERCOM, or if another caller holds the bus | takes the bus, configures the block if needed, select low. `DeviceBusy` if the bus is taken, another driver holds the SERCOM, or the select is already low | runs; assertion if the bus is taken |
| `moving` | a transfer | done, DMA error, `Timeout` | `Busy` from a preempting ISR | `DeviceBusy` | assertion |

| Field | Written by | Read by | Guard |
| --- | --- | --- | --- |
| `phase` | the caller of a transfer | any caller | set and tested in a critical section |
| `selected`: the adapter that holds the bus, or none | `SPI_Device.connect` and `disconnect` | every transfer, `connect` | critical section. It keeps two devices from being selected at once |
| caller's buffers | the DMAC or the CPU during a transfer | the caller after the call returns | phase; an error return first stops both channels |
| results of the two channels | the transfer, through `poll` | the transfer | none: no `on_done`, so no handler takes them |
| SERCOM claim | the transfer acquires and releases | drivers of that SERCOM | critical section in `sercom.zig` |

`init` returns `Busy` if another driver holds the SERCOM, and `NoChannel` without two free DMA channels.

The deadline is twice the wire time plus 10 ms. In the DMA path it is for one block and starts after
both channels. In the CPU path it is for one flag and two bytes. So the hardware always goes on by
itself while a time-out runs, and a preemption of any length can't use it up. The margin covers a
preemption by a flash erase, which also stops a DMA that reads from flash. The clock comes from this
chip, so only a starved or failed DMA can reach the deadline. The driver then stops both channels,
resets the block and returns `Timeout`. A DMA error does the same and returns `DmaFailed`. No
interrupt is enabled, so there is no latched event to reconcile.

| Driver error | `DatagramDevice` |
| --- | --- |
| `Busy` | `DeviceBusy` from `connect`, `IoError` from a transfer |
| `Timeout` | `Timeout` |
| `Overrun`, `DmaFailed` | `IoError`. `BufferOverrun` is not used: there it means a datagram longer than the buffer |
| a transfer without `connect` | `NotConnected` |
| unequal lengths in `transceive` | the interface asserts equal totals. The adapter transfers the common length of two chunks at a time |

## UART

**Baud.** Sixteen samples per bit. At comptime the driver computes the arithmetic (16-bit) and the
fractional setting (DS Table 25-2) and takes the more exact one. Over 1 % is a compile error. The
largest rate is `f / 16`, 3 Mbaud.

| Baud | At 48 MHz: setting, error | At 8 MHz: setting, error |
| --- | --- | --- |
| 9600 | fractional, 0.00 % | arithmetic, −0.02 % |
| 31250 | fractional, 0.00 % | either, 0.00 % |
| 115200 | arithmetic, 0.02 % | arithmetic, 0.00 % |
| 460800 | arithmetic, 0.00 % | arithmetic, 0.00 % |
| 1000000 | fractional, 0.00 % | not reachable |

The clock's own error is far larger:

| Clock | Error | Against the receiver's limits for 8 data bits (−5.26 to +4.00 %, ±2 % recommended, DS Table 26-3) |
| --- | --- | --- |
| DFLL following USB | under 0.1 % with a 32 kHz reference (DS Table 37-53); no figure for USB | good |
| DFLL without USB | −6.25 to +2.08 % | can fail at the slow end |
| OSC8M | −2.5 to +2.0 % | works; little left for the other side's error |

So on battery the UART can fail on a part whose DFLL is slow. The remedies are `clocks.Config.fine`,
the `.osc8m` clock, or `Config.reference`: a generator fed by OSC8M. Under a DFLL clock it gives 1
MHz, which reaches 62500 baud. A slower reference is a compile error, since the waits for the block count
register reads.

**Receive: one interrupt per byte into a ring.** DMA is not used here. The error bits belong to the byte about
to be read and must be read before it (DS 26.8.8), the block has no idle-line time-out to report a partly
filled buffer, and an endless DMA ring takes one of the two pairs of channels that audio needs. The block
holds two characters and receives a third, so the handler may be late by two characters: 174 µs at 115200
baud, 40 µs at 500 kbaud. All handlers but USB's, which is lower, have the same priority, and the longest one
of them is that of the DMAC when it starts the next part of a UART's own transmission. By a count of its
instructions it takes longer than two characters at 1 Mbaud with a 48 MHz clock, so a UART that sends and
receives at the same time needs a lower rate. Sending alone works up to `f / 16`. `init` enables the receiver
only after the pins are attached, so it does not take the change of the pin for a start bit. A flash erase
masks interrupts for up to 6 ms, so bytes that arrive then are lost and reported.

**`RXC` is the only SERCOM interrupt that is enabled.** `ERROR` is not needed, because no error comes
without `RXC`: `FERR` and `PERR` belong to a received byte, and `BUFOVF` needs a full buffer. `COLL` and
`ISF` belong to features that are off. `DRE` serves the DMA, `flush` polls `TXC`, and `RXS`, `CTSIC` and
`RXBRK` are unused. The handler loops, at most four times, over: read `STATUS`, clear its error bits and
`INTFLAG.ERROR` by writing 1, read `DATA`, which clears `RXC` (DS 26.8.7), store the byte. If `RXC` is
still set at an exit, a further byte is waiting and the next entry reads it.

**Transmit: DMA out of a ring.** `write` copies into the ring; when no transfer runs it starts one
on the longest contiguous part. The end callback frees that part and starts the next.

| Field | Written by | Read by | Guard |
| --- | --- | --- | --- |
| receive head, receive error flags | SERCOM ISR | foreground | head: word-sized, written after the byte; flags: `take_errors` in a critical section |
| receive tail | foreground | SERCOM ISR | word-sized |
| transmit head | foreground | DMAC callback | word-sized, written after the bytes |
| transmit tail, `sending` length, `transmit_failed` | DMAC callback, or `write` when nothing runs | both | critical section |
| `used`: a DMA part has ended since `init` | DMAC callback | `flush` | one byte |
| SERCOM claim | `init` acquires, `deinit` leaves | drivers of that SERCOM | critical section in `sercom.zig` |

| Event | transmitter `idle` | transmitter `sending` | receiver on |
| --- | --- | --- | --- |
| DMA done | impossible | free the part; start the next, or go idle | n/a |
| DMA error, or a `start` that fails | drop the ring, set `transmit_failed` (`start` only) | drop the ring, set `transmit_failed`, go idle | n/a |
| `write` stores bytes while a completion is latched | starts a transfer | the callback runs later and sees the new head, so nothing is left behind. The check for `sending` and the start are one critical section | n/a |
| `RXC` | n/a | n/a | the loop above; a byte that finds the ring full sets `overrun` |
| `BUFOVF` (`IBON` set) | n/a | n/a | set `overrun`; the two bytes in the buffer are good and are read. The data sheet does not say which byte the shift register keeps |
| `FERR`, `PERR` | n/a | n/a | set the flag, drop the byte |

| Call | `off` | on |
| --- | --- | --- |
| `init` | runs. `Busy` if another driver holds the SERCOM, `NoChannel` without a free DMA channel | assertion |
| `write(bytes, timeout)` | `NotConnected` | copies what fits and returns the count. If nothing fits, waits until something does, else `Timeout`. `DmaFailed` if `transmit_failed` is set |
| `flush(timeout)` | `NotConnected` | waits until the ring is empty and `TXC` is set. `DmaFailed` if `transmit_failed` is set |
| `read(buffer, timeout)` | `NotConnected` | returns the bytes there are, waits only for the first one |
| `take_errors` | returns none | returns and clears all flags, `transmit_failed` too |
| `log` | drops the text | drops what does not fit; never waits |
| `deinit` | returns | disables `RXC`, stops DMA, drops the ring, disables the block |
| `interrupt` | returns: nothing enabled | drains the receiver, records errors |

| Call | Default timeout | Reason |
| --- | --- | --- |
| `write` | twice the wire time of a full ring, plus 10 ms | there is no flow control, so the ring always drains at the baud rate |
| `flush` | the same, for a full ring and two characters | the last characters are still in the block |
| `read` | 1 second | it waits for the other side, so no hardware time gives a limit. A choice |

`write`, `flush` and `log` belong to one context at a time, `read` to one. Waits call the DMA
channel's `poll`, so `flush` also works in a panic handler. `TXC` is cleared by each write of
`DATA`, so `flush` cannot see an old one while the ring drains. Before the first byte after `init` there is
none to wait for, and `flush` returns at once. `transmit_failed` stays set until `take_errors`, because the
bytes of an earlier `write` are lost too. Word formats: 5 to 8 data bits, parity, one or two stop bits. RTS
and CTS need PAD2 and PAD3, which SERCOM4 does not have on this board's pads, so they are not offered.

| Driver error | `StreamDevice` |
| --- | --- |
| `NotConnected`, `Timeout` | unchanged. A `read` without a byte is `Timeout`, not 0, which would mean end of stream |
| `DmaFailed` | `IoError` |
| `overrun`, `FERR`, `PERR` | not reported: the bytes that arrive are good, and `take_errors` tells the image that some are missing |
| `Busy` from `init`: another driver holds the SERCOM | cannot occur: an adapter needs an initialized port. The adapter has no `connect` hook |

## NeoPixels

Four SPI bits per LED bit at 3.0 MHz (`BAUD` 7), `1000` for 0 and `1100` for 1. An SPI bit is 333 ns,
and 327 to 356 ns over the clock's range of 45 to 49 MHz.

| Time | Nominal | 45 to 49 MHz | WS2812B, first version | WS2812B-V5 | Outside |
| --- | --- | --- | --- | --- | --- |
| high for 0 | 333 ns | 327 to 356 ns | 250 to 550 ns | 220 to 380 ns | no |
| high for 1 | 667 ns | 653 to 711 ns | 650 to 950 ns | 580 to 1000 ns | no |
| low for 0 | 1000 ns | 980 to 1067 ns | 700 to 1000 ns | 580 to 1000 ns | up to 67 ns over both maximums |
| low for 1 | 667 ns | 653 to 711 ns | 300 to 600 ns | 580 to 1000 ns | up to 111 ns over the first version's maximum |

The limits are those of Worldsemi's data sheets, table "Data transfer time":
[WS2812B, first version](https://cdn-shop.adafruit.com/datasheets/WS2812B.pdf), given there as 400, 800,
850 and 450 ns, each ± 150 ns, and [WS2812B, "Ver. No. V5"](https://cdn.eicom.ru/media/PDF/WS2812B-V5.pdf).

All high times and all minimum low times are inside the limits of both versions. Only maximum low times
are exceeded. The high time tells the LED which bit it receives, and a longer low only moves toward the
latch, which needs more than 50 µs in the first version and more than 280 µs in the V5. The first
version's sheet also allows a whole bit to last 1250 ± 600 ns; here it lasts 1306 to 1422 ns.

The alternatives, over the same clock range:

| Encoding | High times | Low times | Frame of ten LEDs |
| --- | --- | --- | --- |
| **`1000` and `1100` at 3.0 MHz** | inside both | minimums met; maximums exceeded by up to 67 and 111 ns | 336 µs |
| `1000` and `1110` at 3.43 MHz, the patterns of the shared `drivers/src/led/ws2812.zig` | inside both | the low for 1, 286 to 311 ns, is under the minimum: by up to 14 ns in the first version, 294 ns in the V5 | 294 µs |
| `100` and `110` at 2.4 MHz, Adafruit's DMA library | the high for 0, 408 to 444 ns, is up to 64 ns over the V5 maximum | the low for 1 is up to 172 ns under the V5 minimum | 420 µs |

No encoding meets the low time for a 1 of both sheets over the clock's range: the two ranges share
only 580 to 600 ns. An 8 MHz clock is a compile error, because no step is close to these times.
The shared driver itself cannot be used: it requires an SPI output that is low when idle, and this one is
high.

**The idle level.** The data output goes high after the last byte. The data sheet does not say so. Adafruit's
DMA library for these chips repeats its frame forever to hide that level; it also reports small glitches when
the pin was switched to GPIO after a frame. Here the pin is switched only while both sides drive low. It belongs
to the SERCOM only while zeros or colors are being shifted out:

    pin:   GPIO low ───┬── SERCOM ─────────────────────────────┬── GPIO low, 300 µs latch
    bytes:   0   0     │  0   0  120 bytes of color   0    0   │
                   attach                                  detach

1. `write` waits for the frame before and for the latch time, and encodes. No claim is held yet.
2. One critical section: acquire the SERCOM, enable the block with its receiver on, start the DMA. The
   buffer begins with four zero bytes. Wait for `RXC`, which means that one byte has been shifted out
   and the stream runs. Bounded, 20 µs. Attach the pin. Three zero bytes, 8 µs, remain for this. The
   section lasts a little over the 2.7 µs of one byte, plus the setup of the block if another driver
   used it last.
3. The end callback comes when the second trailing zero is written to `DATA`. The first trailing
   zero has then entered the shift register, so all colors are out. The callback detaches the pin
   and disables the block. It clears `CTRLB.RXEN` first, because that empties the receiver (DS 27.8.2)
   for the next `RXC` wait. Then it releases the SERCOM.

If the callback is late, the pin goes high after the trailing zeros. This is one extra pulse. It
comes within 6 µs after the last color, long before the latch time. Every LED already has its 24
bits and passes the pulse on, and the last LED passes it to nothing. So a late interrupt cannot
change a color. This holds only for a full chain, so a frame always contains all LEDs; those beyond
the given slice keep their colors.

| Phase | Entered by | Left by | `write` | `flush` | `deinit` |
| --- | --- | --- | --- | --- | --- |
| `off` | reset, `deinit` | `init` | assertion | returns | returns |
| `idle`: pin GPIO low | `init`, end of a frame | `write` | waits for the latch time, encodes, starts, returns. `Busy` if another driver holds the SERCOM | returns | runs |
| `sending`: the DMA owns the buffer | `write` | the DMA end | waits for `idle`, then runs | waits for `idle` | waits for `idle` |

| Field | Written by | Read by | Guard |
| --- | --- | --- | --- |
| `phase` | `write`; the end callback | `write`, `flush`, `deinit` | critical section |
| frame buffer | `write` in `idle`; the DMAC reads it in `sending` | DMAC | phase, and one caller at a time |
| `idle_since`, 64-bit time stamp of the detach | the end callback, `init` | `write`, which starts its `time.Timeout.since` from it | critical section on both sides: this core reads 64 bits in two accesses |
| `failed` flag | the end callback | `write` and `flush`, which clear it | critical section |
| SERCOM claim | `write` acquires, the end callback releases | drivers of that SERCOM | critical section in `sercom.zig` |

| Event | `idle` | `sending` |
| --- | --- | --- |
| DMA done | impossible | detach, disable the block, release the SERCOM, note the time, to `idle`. A block that does not disable is reset; the frame is complete, so this is no error |
| DMA error | impossible | detach, reset the block, release, to `idle`; the next `write` or `flush` returns `DmaFailed` |
| `start` of the channel fails, or no `RXC` in step 2 | stop the channel, reset the block, release; this `write` returns `DmaFailed` | n/a |
| The block does not reset or synchronize in step 2 | as in the row above, but this `write` returns `Timeout` | n/a |
| Done, latched while a caller holds a critical section | n/a | the wait's `poll` or the handler takes it, once, and runs the callback at once |
| Deadline of a wait | n/a | stop the channel, detach, reset the block, release, to `idle`. This wait returns `Timeout`, and the next call does not report the frame again. A channel that does not stop stays unusable: each `write` tries to stop it again and returns `DmaFailed` until that works |

`write` and `flush` belong to one context at a time. A wait for a frame is bounded by twice its length
plus 10 ms. More colors than LEDs is `TooManyLeds`. The next frame starts at least 300 µs after the pin
went low, so ten LEDs allow about 1,500 frames a second. The callback needs the DMAC handler installed,
checked at compile time.

## Timing budget

| Quantity | Value | Source | Used in |
| --- | --- | --- | --- |
| Core clock limit of a SERCOM | 48 MHz | DS Table 37-7 | generator 0 |
| I2C time-out by hardware | 25 to 35 ms; 21.5 to 45 ms with the oscillator's range | DS 28.6.3.1, Table 37-56 | `Timeout` |
| I2C default deadline | 50 ms plus twice the wire time | above the hardware limit, for one stretch | `poll` |
| I2C clock hold we cause | up to 6 ms during a flash erase | DS Table 37-45 | below the 21.5 ms limit |
| I2C byte at 400 kHz | 23 to 25 µs, 1,100 to 1,200 CPU cycles | rate table above | one handler run per byte. Its length is not known; the self-test measures it |
| NeoPixel byte | 2.7 µs, 128 CPU cycles | `BAUD` 7 | longest DMA delay allowed: the top priority level waits for the beat in progress, and for one word of [the DMA driver's own](samd21-dmac.md#the-drivers-own-transfer) |
| NeoPixel frame | 126 bytes, 336 µs; 358 µs at the slowest clock | 4 + 120 + 2 bytes | longest wait of an I2C call for the SERCOM |
| Configuring a SERCOM again | not known | the self-test measures it | that wait, and step 2 of a frame |
| SPI byte at 8 MHz | 1 µs, 48 cycles | `BAUD` 2 | two bytes of receive buffer, so 96 cycles of DMA delay |
| UART, two characters | 174 µs at 115200, 40 µs at 500 kbaud, 20 µs at 1 Mbaud | DS 26.6.2.6 | receive interrupt delay: every other handler and critical section |
| WS2812 latch | over 280 µs, 300 used | WS2812B-V5 data sheet; `drivers/src/led/ws2812.zig` also uses 300 | next frame |
| Margin of a deadline | 10 ms | a choice above the 6 ms erase | SPI, UART, NeoPixels |
| Synchronization of a register | a few core clock cycles | DS 25.6.8 | wait of 1,000 reads |

## Spec rules

| Rule | Source | Host test |
| --- | --- | --- |
| Low and high times and the rate stay inside the I2C limits over the clock's range | UM10204 Table 11; DS 28.6.2.4.1 | every clock and bus speed, both ends of the range |
| A NACK ends the transfer: no more data is sent | DS 28.6.2.4.3 | NACK at the address and at each data byte |
| No command after a lost arbitration | DS 28.6.2.4.2 | arbitration lost at each byte |
| The last byte read is answered by NACK, all others by ACK | UM10204 3.1.6 | reads of 1, 2, 255, 256 and 600 bytes |
| Reserved addresses are refused unless allowed | `I2C_Device.Address.check_reserved` | adapter test |
| Nine pulses free a device that drives SDA | UM10204 3.1.16 | model of a device with 0 to 9 bits left, and one that never lets go |
| No SPI step is shorter than 84 ns | DS Table 37-67 | every step at the fastest clock |
| WS2812 bit times as in the table above | WS2812B data sheets | the table, asserted at both ends of the clock's range |
| WS2812 bit order is green, red, blue, most significant bit first | WS2812B data sheet | encoded words of known colors |

## Errata

| Item | Handling |
| --- | --- |
| 1.5.1 APB clock stopped while the generic clock runs | gates stay open |
| 1.5.3 outputs in standby | no transfer runs there |
| 1.13.2 PA07 is low at start-up (A to D) | pad SPI's MOSI is low until `init`; no action |
| 1.15.1 `SEXTTOEN` and `MEXTTOEN` need `LOWTOUTEN` (A to D) | neither is used |
| 1.15.2, 1.15.7 debug stop | `DBGSTOP` is 0. A halted CPU stretches I2C, and the SCL time-out can end that transaction |
| 1.15.3 select detection | client only |
| 1.15.4, 1.15.15 auto-baud; 1.15.6 collision detection | not offered |
| 1.15.5, 1.15.13 repeated start in High-speed mode | mode not offered |
| 1.15.8, 1.15.9, 1.15.10, 1.15.14 client modes | not offered |
| 1.15.11 `CLKHOLD` can be written | `STATUS` written only right after enable |
| 1.15.12 quick command with `SCLSM` | `QCEN` and `SCLSM` are 0 |
| 1.7.1, 1.7.2 DMAC | [`samd21-dmac.md`](samd21-dmac.md) |

## Compared with other libraries

Harmony is Microchip's library for this chip (its `plib_sercom_*` sources). From the sources of
each; "not found" means that a search of them gave nothing.

| Feature | Harmony | CircuitPython | Adafruit's Arduino core | `atsamd-rs` | This design |
| --- | --- | --- | --- | --- | --- |
| I2C transfer | interrupt per byte | polled | polled | polled, DMA, or async | interrupt per byte |
| I2C hang | unbounded waits | a failed transfer is tried twice | unbounded waits | SCL time-out and `INACTOUT`, optional | deadline and SCL time-out, on by default |
| Stuck SDA | not found | not found | not found | not found | nine pulses and STOP, at `init` and after errors |
| Missing pull-ups | not found | reported | not found | not found | reported |
| SPI | polled or interrupt | DMA from 16 bytes | DMA on request | DMA on request, async | DMA from 16 bytes |
| UART receive | polled, or interrupts into the caller's buffer | interrupts, ring | interrupts, 350-byte ring | byte, DMA, or async | interrupts, ring, error flags kept |
| UART transmit | polled or interrupts | blocks | interrupts, ring | DMA or async | DMA out of a ring |
| NeoPixels on PB23 | none | interrupts off for the frame | interrupts off, or DMA in a separate library | none in the HAL | DMA, interrupts on |
| Pad I2C with NeoPixels | none | works, pixels are CPU-timed | works, pixels are CPU-timed | not found | works, time shared |

Left out on purpose: an async write for displays (CircuitPython has one). The board has no display;
`spi.zig` can add it on the same channel API.

## Consumers

| Consumer | Calls | Notes |
| --- | --- | --- |
| LIS3DH driver, over `I2C_Device` | register writes of 2 bytes; `write_then_read` of 1 to 192 bytes; the interrupt pin as `Digital_IO` | 192 bytes take 4.5 to 4.9 ms; an error leaves the bus usable, since the next call recovers it |
| SPI flash driver, over `DatagramDevice` | `connect`, command bytes, data, `disconnect` | the address phase uses the CPU path and the data phase DMA inside one select; buffers in flash or RAM |
| Displays and sensors on the pads, over `I2C_Device` or `I2C_DatagramDevice` | long writes | 1,024 bytes take 24 to 26 ms at 400 kHz, one interrupt per byte |
| `StreamDevice` reader and writer | `readv`, `writev` | short counts are normal; default timeouts as above |
| Board self-test and animations | `Ws2812.write`, `flush` | |

Correlation and buffers: one transaction per bus, and its buffers belong to the driver until the
result is returned. No interface changes.

## Prior art

- `port/raspberrypi/rp2xxx/src/hal/drivers.zig`: adapter names and shapes, `DeviceBusy` for a select
  that is already low. Reused.
- `port/nordic/nrf5x/src/hal/i2cdma.zig`: the rule that buffers stay with the DMA after a failed
  stop. There a stuck bus can block the peripheral until it frees itself; here a software reset
  always ends the transaction.
- `port/wch/ch32v/src/hals/i2c.zig`: a choice between CPU and DMA per transfer. The SPI driver chooses
  by length, not by the caller. `claim.zig` there is the model of the SERCOM claim; this one also
  remembers the last user.
- `drivers/src/led/ws2812.zig`: `Color`, the bit order and `write([]const Color)`. The nRF52840 WS2812
  driver in development, not part of this tree, has the same four calls and `TooManyLeds`. The colors
  and the error of `write` mean the same, but its `init` takes a pin and a clock, its calls take a
  pointer to the chain, its `flush` also waits for the latch, its error sets differ, and it sends only
  the given LEDs. An animation can share its frame code, not the setup.
- [CH32V peripherals](ch32v-peripherals.md) and [ESP32-S31 peripherals](esp32-s31-peripherals.md):
  comptime configuration, one result per accepted operation, exact write-one-to-clear masks.
- CircuitPython (MIT): the pull-up check with the internal pull-down, and the 16-byte DMA threshold.
  Adafruit's `NeoPixel_ZeroDMA` (LGPL, behavior only): the statement about the idle level.

## Shared patterns

- [SAMD21 DMA controller](samd21-dmac.md): channels, results, priorities.
- [SAMD21 startup](samd21.md): shared generic clock channels, rates, time and time-outs.
- [Base driver interfaces](base-interfaces.md): the contracts of the adapters.
- [Interrupt handling](interrupts.md): the image installs `SERCOMn` and `DMAC` handlers.

## Implementation steps

Each step is one reviewable commit that builds and passes its tests. Steps 3 to 6 depend on 1 and 2
only, except that 6 also uses 3.

| Step | Content | Accepted when |
| --- | --- | --- |
| 1 | `dmac.zig`, `dmac_rules.zig`, `dma_self_test`; startup clears `DMAENABLE` | host tests of the DMAC doc and of the startup order; self-test on the board |
| 2 | `sercom.zig`, `sercom_rates.zig`, `time.Timeout` | the rate tables above are asserted; a wrong pin fails to compile; every order of `enter`, `acquire`, `release` and `leave` for two drivers; time-outs with interrupts masked |
| 3 | `spi.zig`, `SPI_Device`, `spi_self_test` | host model for overflow, time-out and splitting; a second driver's `init` on the same block; on the board: flash ID, a DMA read equal to a CPU read, loop-back at each step |
| 4 | `i2c.zig`, `i2c_steps.zig`, adapters, `i2c_self_test` | every row of the handler table and cell of the event table on the host; on the board: the list below |
| 5 | `uart.zig`, `UART_StreamDevice`, `uart_self_test` | ring and callback interleavings on the host; a second driver on the same block gets `Busy`; loop-back on the board with parity, overrun and 500 kbaud |
| 6 | `ws2812.zig`, sharing of SERCOM5, `neopixels` example, `neopixel_self_test` | encoder and phase tests on the host; an I2C transaction in an ISR at any point of a frame; on the board: pin levels, and SPI, I2C and UART on the pads between frames |

DMA reads for I2C come after these steps, if the measurement above asks for them.

## Evidence

Three classes:

**On the host:** rates, encodings, ring buffers, the SERCOM claim, and bounded waits against registers that
never change. The I2C handler runs for every combination of `INTFLAG` and `STATUS` error bits in each phase,
on a register model with the clearing rules of DS 28.10.6. After every exit the model checks that no enabled
flag is set. For each pair of drivers on one block, the second one's `init` comes after a transfer of the
first, and the model checks for every byte that the settings and pins are those of the driver that moves it.
The UART handler gets the same check for each error bit. The NeoPixel tests decode the data line as a chain
of LEDs does. An ISR runs a whole I2C transaction, or only starts one, between any two register accesses of
`Ws2812.write` and of the end of a frame.

**On the board, without wiring:**

- I2C (`i2c_self_test`): the LIS3DH's identity register; a missing address gives `DeviceNotPresent` on a
  write and on a read, and the bus is idle after it; reads of 1, 2, 255, 256 and 600 bytes; two buffers; the
  bus rate and the CPU time, from a long read; a second configuration on the same block; a run with
  interrupts masked; interrupts masked for 60 ms in the middle of a read, which must give `Timeout` and then
  a working bus.
- I2C recovery: the test reads from the LIS3DH by GPIO, stops in the middle of a byte while the device
  drives SDA low, and then calls `init`. This is a real stuck bus.
- SPI (`spi_self_test`): the flash's identity, reads across the DMA threshold, and loop-back through one pad
  (DS 27.6.3.4) with the flash deselected, at each clock step and in each mode; the time of a transfer
  against its rate; a write in two DMA blocks; the crossover between CPU and DMA.
- UART (`uart_self_test`): loop-back through one pad (DS 26.6.3.6) at three rates, up to 500 kbaud and with
  parity; the time of a transfer against its rate; overruns with a late handler and with a full ring; a
  write with interrupts masked. The pad also shows the signal.
- NeoPixels (`neopixel_self_test`): PB23 stays readable through `PORT.IN` while the SERCOM drives it. The
  CPU samples it, since the DMAC does not reach `PORT` and the EIC sees a pin only with function A, which would
  take it from the SERCOM. With interrupts masked the samples give all bits of a frame, the length of every pulse
  and its distance to the next, and the idle level. With interrupts on, the driver's handler ends each frame in
  time, and there must be exactly one pulse for each bit and low level after the last. The samples do not cover
  the moments when the CPU itself runs the driver's `attach` or `detach`, so a glitch at a switch needs a scope.
  A person looks at the colors once.
- SERCOM5 (`neopixel_self_test`): without a device on the pads, `init` of the pad bus must return
  `NoPullUp`, also when it has to wait for a frame first. An SPI bus on the pads, looped back through its own
  output, takes turns with the frames and must get its own bytes back; during a frame it gets `Busy`. A UART
  there keeps the block until `deinit`, so `write` returns `Busy` and the bytes on the wire stay right. The test
  also measures the time to configure the block.

The checks of `neopixel_self_test` for pulses outside the colors and for SPI and UART on SERCOM5 have not run
on hardware in this form.

**With wiring:** an I2C device with pull-ups on the pads during an animation; the data pin at both ends of a
frame, and the rise time and SCL rate, on a scope; SCL held low by a jumper, for the hardware time-out; a USB
serial adapter for UART rates against another clock, with and without USB.

## Open questions

- The setup time of the first data bit after a held clock. The data sheet gives 6 APB cycles in smart
  mode, 125 ns at 48 MHz, and no figure without it (DS 28.6.2.4.1). The bus needs 100 ns at 400 kHz and
  250 ns at 100 kHz (UM10204 Table 11). To be measured on the pads. For
  more time the data sheet has software control the interval between the write of `DATA` and the clearing
  of the flag, without smart mode. How that fits with a write of `DATA` that itself clears `MB` (DS
  28.10.6) is part of the same measurement.
- Whether the board's LEDs accept the long low times. The self-test's colors show it.
- The rise time of the LIS3DH bus with the board's pull-ups is not known; it decides where between
  330 and 390 kHz that bus runs.
