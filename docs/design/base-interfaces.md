# Base driver interfaces

Covers: drivers/src/storage/sd_card.zig, drivers/src/storage/spi_nor.zig, drivers/build.zig, drivers/src/root.zig, drivers/src/base/, drivers/src/display/, drivers/src/input/, drivers/src/io_expander/, drivers/src/led/ws2812.zig, drivers/src/sensor/, drivers/src/stepper/, drivers/src/wireless/cyw43/bus.zig, drivers/src/wireless/nrf24l01.zig, port/espressif/esp/src/hal/drivers.zig, port/espressif/esp/src/hal/i2c.zig, port/espressif/esp/src/hal/spi.zig, port/espressif/esp/src/hal/uart.zig, port/microchip/atmega/src/hals/atmega328p/drivers.zig, port/microchip/atmega/src/hals/atmega328p/time.zig, port/nordic/nrf5x/src/hal/drivers.zig, port/nordic/nrf5x/src/hal/i2c.zig, port/nordic/nrf5x/src/hal/i2cdma.zig, port/nordic/nrf5x/src/hal/spim.zig, port/nordic/nrf5x/src/hal/time.zig, port/nxp/mcx/src/mcxn947/hal/flexcomm/LP_I2C.zig, port/raspberrypi/rp2xxx/src/hal/drivers.zig, port/raspberrypi/rp2xxx/src/hal/i2c.zig, port/raspberrypi/rp2xxx/src/hal/spi.zig, port/stmicro/stm32/src/hals/STM32F103/drivers.zig, port/stmicro/stm32/src/hals/STM32F103/i2c.zig, port/stmicro/stm32/src/hals/common/i2c_v2.zig, port/stmicro/stm32/src/hals/common/pins_v2.zig, port/stmicro/stm32/src/hals/common/spi_v2.zig, port/stmicro/stm32/src/hals/common/systick_timer.zig, port/stmicro/stm32/src/hals/common/systick.zig, port/wch/ch32v/src/hals/drivers.zig, port/wch/ch32v/src/hals/gpio.zig, port/wch/ch32v/src/hals/i2c.zig, port/wch/ch32v/src/hals/spi.zig, port/wch/ch32v/src/hals/dma.zig, port/wch/ch32v/src/hals/time.zig, port/wch/ch32v/src/chips/, examples/espressif/esp/build.zig, examples/espressif/esp/src/selftest_i2c.zig, examples/espressif/esp/src/selftest_uart.zig, port/espressif/esp/README.md, examples/nordic/nrf5x/src/selftest/sense.zig, examples/nxp/mcx/src/lp_i2c.zig, examples/raspberrypi/rp2xxx/src/rp2350_only/always_on_timer.zig, drivers/src/ble/, port/espressif/esp/src/hal/radio/bluetooth.zig, port/nordic/nrf5x/src/hal/radio/ble.zig, port/nordic/nrf5x/src/hal/radio/ble/

## Purpose

Portable drivers call device operations supplied by a HAL, another driver or a test.
The application configures the concrete device and lends a handle to the consumer.

## Code map

- `drivers/src/root.zig:base` exports the runtime device types. Some consumers also accept concrete adapters.
- `drivers/src/root.zig:DateTime` exports the calendar value, and `drivers/src/root.zig:time` supplies monotonic types.
- `drivers/src/base/BlockDevice.zig` supplies a whole-block handle, first implemented by
  `drivers/src/storage/sd_card.zig:SD_Card.block_device`.
- `drivers/src/base/HCI_Transport.zig` and `drivers/src/base/SMP_Crypto.zig` define the controller
  and pairing-provider boundaries for `drivers/src/ble/host.zig` and `drivers/src/ble/smp.zig`.

## Invariants

Hand out handles after peripheral initialization and retire them before teardown.
Handles borrow an erased context and point to a constant vtable. `BlockMemory` stores
its table by value. Keep contexts stationary and tables alive while borrowed.

Calls may report acceptance before hardware finishes. End the borrow of caller buffers
and their vectors on every return, including errors. Use adapter-owned storage for DMA
that outlives the call. Serialize unguarded shared buses and staging storage, and reserve
the bus from selection through deselection. Check the adapter's timeout scope and ISR rules.

- `drivers/src/base/BlockDevice.zig:VTable` requires whole-block reads and writes, a durability
  barrier and a block count. Indices and counts are 64-bit, and a logical block is 512 bytes.
  Buffers may have any alignment and must hold whole blocks. An empty request may start at
  the end of the medium. The handle borrows buffers until return. A failed write may have
  modified the medium, and a failed read may have modified the buffer. The SD adapter
  reports `Busy` on reentry through its poll hook and `NotInitialized` outside its usable lifetime.
- `drivers/src/base/BlockMemory.zig:VTable` has optional write enable and disable hooks
  that default to no-ops. Absent data or sector-size slots return `Unsupported`.
  `write` checks capacity and write support before erasing the indexed sector.
  A failure in the write callback can leave the sector erased. Read by byte offset
  and use the count to bound valid data.
- `drivers/src/base/ClockDevice.zig:VTable` requires a monotonic microsecond clock since
  boot. `sleep_us` uses the blocking hook or polls a deadline, so keep the clock
  advancing in the caller's context. A saved `Timeout` borrows the clock through its handle.
  `Timeout.diff` samples the clock once and returns zero at or after the deadline.
- `drivers/src/base/DateTime.zig:from_timestamp` converts Unix epoch milliseconds to UTC
  from `1970-01-01T00:00:00.000Z` through `65535-12-31T23:59:59.999Z`, saturating at the
  upper bound. Formatting uses caller storage.
  `to_timezone` returns the source as-is when the requested timezone matches. Otherwise it
  propagates source `timestamp` errors, including `InvalidYear` for a pre-epoch source.
  After successful source conversion it applies the destination offset, preserving the
  instant, or returns `InvalidOffset` if the destination calendar cannot represent it.
  A westward timezone can display a local date in 1969 for an instant at or after the UTC epoch.
  `offset` returns the source as-is for a zero shift, without calling `timestamp`.
  For a nonzero shift it propagates source timestamp errors, including `InvalidYear`
  for a pre-epoch source. After successful conversion it shifts by signed milliseconds,
  keeps the source timezone and returns `InvalidOffset` if the shifted instant precedes
  the UTC epoch or falls outside the source timezone's representable calendar.
  For `%Y`, `to_string` checks the remaining buffer space before rejecting a local year
  above 9999. A five-digit year returns `NotEnoughSpace` with fewer than five bytes
  remaining and `InvalidYear` with enough space. `to_iso_8601` checks the local year
  limit before checking buffer space and returns `InvalidYear` above 9999.
  `to_rfc_7231` checks the year limit in UTC.
- `drivers/src/base/DatagramDevice.zig:VTable` has optional connect and disconnect hooks.
  They default to no-ops. Pair a successful connect with disconnect when using device
  selection. Absent slots return `Unsupported`. Read returns a count and on `BufferOverrun`
  fills the buffers and discards the rest. Fill every RX byte before returning success from
  write-then-read or full duplex. For full duplex, match the total lengths of both vectors.
- `drivers/src/base/Digital_IO.zig:VTable` requires direction, bias, write and read
  slots. Direction is input or output, state is electrical low or high, and null bias
  requests no pull. A slot can return `Unsupported`, and a bus-backed pin can block.
- `drivers/src/base/I2C_Device.zig:VTable` has optional vectored write, read and
  write-then-read slots with an unshifted seven-bit address. Erased scalar calls wrap
  each buffer in a one-slice vector. Standalone reads return counts. Fill every RX byte
  on success from write-then-read, which returns no count.
  Select an adapter whose slots, framing and address rules meet the consumer's needs.
  A combined slot can issue a STOP between phases, and vector splits can change framing.
- `drivers/src/base/StreamDevice.zig:VTable` has optional connect and disconnect hooks
  that default to no-ops. Pair successful selection with `disconnect`. Optional
  vectored reads and writes return byte counts and can be short. The std.Io
  adapters retain caller-provided buffers and cache the underlying error. Keep
  the enclosing adapter stationary while its embedded interface is borrowed.
  The reader treats a zero-byte read as end of stream.
  The writer sends new data only after it drains buffered bytes. The splat count
  specifies how many copies of the final chunk to request. Check the returned count
  for new data consumed. It can be zero if buffered bytes remain, or short if the
  underlying device writes fewer bytes than requested.

### HCI_Transport

The shared BLE host owns the transport in foreground context. Start the port controller
successfully before using the transport.

- On nRF52840, call `Ble.init` and then `Ble.enable`. `send_command`, `send_acl`, and `receive`
  return `error.NotEnabled` in every phase except `enabled`, including `failed` after an
  unsuccessful enable sequence. `now_ms` panics on a handle whose `Ble.init` did not succeed.
  After successful init the clock runs before enable and after an enable failure.
- On ESP32-C6, call `Controller.start`. Both sends return `error.NotEnabled` while the
  controller's `enabled` flag is false. A late startup failure can leave that flag set.
  Calling `receive` before `Controller.start` succeeds violates the contract and has no
  defined return. It can access an undefined queue if startup has yet to initialize it.
  `now_ms` reads the port clock independently of controller startup.

`send_command` and `send_acl` take HCI packets without the H4 type byte. On success the port
copies the input before returning. Every failed send accepts no packet and consumes no
credit. The host restores the credit on every send error and retries only `Busy` and
`Timeout`. The host serializes commands and correlates replies by opcode.

`receive` returns a packet by value. Received packets omit the H4 type byte and carry their
event or ACL type in `Packet.kind`. A zero timeout skips waiting for a packet. The nRF
transport returns a pending command reply first. With an empty reply slot it runs a service
pass before checking the controller, even for `receive(0)`. That pass can wait for entropy
through `rand_poll`, so include MPSL work in the foreground budget for zero-timeout receives.
With a positive timeout, the nRF transport checks the deadline only after an empty controller
read. It can return a packet after the timeout has elapsed. The ESP transport waits on an RTOS
queue that looks for a packet before checking expiry, so it too can return a packet posted
after the deadline but before the receiver ran. On neither port does the timeout bound when
the call returns. The ESP transport latches `error.ReceiveOverflow` if its receive queue
fills. The host uses the monotonic `now_ms` clock for deadlines.

### SMP_Crypto

Keep the provider stationary while the host borrows its interface. The session uses it in
foreground context for synchronous `random` and for P-256 jobs. `random` fills the caller's
buffer on success. Coordinates, private scalars and the shared X value are big-endian.

Call `start` with no outstanding job. A key-pair job generates a fresh pair and excludes the
debug key (Bluetooth Core v6.2 Vol 3 Part H §2.3.5.6.1). A DH job copies the private scalar and
peer point and validates the point before returning. A failed start returns `error.CryptoFailed`
and leaves no job active.

The caller advances an active job with `step`. A null result means it needs another step. A
result or error ends the job and wipes provider job storage. The caller owns returned secrets
and wipes them when finished. Calling `step` without an active job violates the contract.
`cancel` wipes a pending job and is a no-op when idle. If hardware missed its
limit and may still write to that storage, the provider wipes what it holds now, never returns
what arrives later, and wipes that before it uses the storage again.

On nRF52840 the provider slices P-256 across steps. Key-pair draws check for entropy without
waiting inside a step. `random` can wait up to an entropy deadline and may write a prefix
before returning `error.CryptoFailed`. Before `Ble.init` succeeds, `random` and key-pair
start return `error.CryptoFailed`. DH needs no entropy on this port.

On ESP32-C6, `random` and key-pair generation through `SecurityProvider` require an active
entropy source. The provider reads the hardware RNG without checking PHY readiness, so a call
can succeed with output unsuitable for key material. In a BLE-only image, successful
`Controller.start` establishes the entropy prerequisite. The provider waits for hardware point
verification when starting DH and runs the ECC operation to completion or error in the first step.

## Design tables

### Implementations

Each dispatched interface has a local `TestDevice`. Port names refer to the `drivers.zig` files in Covers.

| Interface | Adapter | Operations provided |
| --- | --- | --- |
| BlockMemory | Local test double only | It exercises sector writes and byte-offset reads. |
| ClockDevice | ESP, RP2xxx, CH32V and nRF5x | They report boot time. CH32V time stays monotonic across reinitialization. TIM2 ticks between a system clock switch and `time.init()` are scaled at the old rate, which can skew elapsed time and deadlines spanning the switch. Let `port/wch/ch32v/src/hals/time.zig:tim2_handler` run during CH32V adapter sleeps and deadline polling. Keep `port/nordic/nrf5x/src/hal/time.zig:rtc_interrupt` servicing RTC0 compare and overflow events to extend the nRF5x counter. |
| ClockDevice | ATmega328P | Install `port/microchip/atmega/src/hals/atmega328p/time.zig:timer0_overflow` on `TIMER0_OVF`, call `hal.time.init()`, and leave interrupts enabled during sleeps. |
| ClockDevice | `port/stmicro/stm32/src/hals/common/systick_timer.zig:clock_device` | It rejects creation before SysTick initialization. Let `port/stmicro/stm32/src/hals/common/systick.zig:SysTick_handler` run during sleeps so the wrap count advances. |
| DatagramDevice | `I2C_DatagramDevice` on ESP, RP2xxx, nRF5x and STM32F103 | They bind an address, with combined transfer slots on RP2xxx and nRF5x. |
| DatagramDevice | `SPI_Device` on ESP, RP2xxx and nRF5x, `SPI_DatagramDevice` on ATmega328P and CH32V | They provide selection and transfer, with combined transfer slots on ESP, ATmega328P and CH32V. |
| Digital_IO | `GPIO_Device` on ESP, RP2xxx, nRF5x, CH32V and ATmega328P, plus `port/stmicro/stm32/src/hals/common/pins_v2.zig:Digital_IO_Pin` | These adapt concrete GPIO pins. CH32V remembers bias requests made in output or analog mode and applies them when the adapter selects input. |
| Digital_IO | `drivers/src/io_expander/pcf8574.zig:PCF8574.digital_IO` | Pins support read and write but return `Unsupported` for direction and bias. |
| I2C_Device | ESP and nRF5x `I2C_Device` | The combined slot uses a repeated START under one deadline. ESP starts with a write address even for an empty write, and nRF5x rejects either empty phase. |
| I2C_Device | RP2xxx `I2C_Device` | The combined slot shares a deadline and uses a repeated START by default. Set `Config.repeated_start` to false for STOP followed by START. The read starts only if time remains after the intermediate STOP. An empty direction leaves a standalone transfer in the other direction. General Call is accepted for write-only transfers. Standalone and combined transfers wait for STOP and local controller completion. If completion is first observed at or after the deadline, the transfer returns `Timeout`. |
| I2C_Device | CH32V `I2C_Device` | The combined slot uses separate write and read transactions with a fresh timeout for each. |
| I2C_Device | STM32F103 `I2C_Device` | Each transaction uses the configured timeout or defaults to 100 ms when it is null. Combined calls use separate write and read transactions with a fresh budget for each. An empty read still sends the read address and discards one byte if the target acknowledges. A finite poll limit applies if the clock is unavailable or stalled. Receive recovery preserves the original error, discards buffered bytes, and resets the peripheral if its STOP fails to clear. |
| I2C_Device | `port/stmicro/stm32/src/hals/common/i2c_v2.zig:I2C_Device` | Each standalone chunk gets a fixed 100 ms budget. Combined calls validate matching vector counts and `u8` chunk lengths before starting, then give the write and read phases of each pair their own 100 ms budgets. A finite poll limit applies if the clock is unavailable or stalled. |
| I2C_Device | `port/nxp/mcx/src/mcxn947/hal/flexcomm/LP_I2C.zig:LP_I2C.i2c_device` | It submits the combined write and read in one transfer. It bounds each wait for TX space and RX data with a software poll budget. Limit the total across all RX chunks to `get_fifo_sizes().tx * 256` bytes. |
| StreamDevice | `port/espressif/esp/src/hal/uart.zig:Stream` | UART uses an optional per-call deadline, and a successful write enqueues bytes whose final stop bit can be awaited with `port/espressif/esp/src/hal/uart.zig:UART.flush_blocking`. |

MCX LPI2C bounds STOP polling and checks controller errors in the same status sample
as STOP detection. After a software timeout on an active transfer, it uses a fresh
poll budget to wait for a queued STOP or to send and wait for STOP after discarding
queued commands. It discards incoming RX bytes until the local controller is idle
and the TX FIFO is empty. Before returning from recovery without a controller
reset, it acknowledges the error flags in a fresh status sample. If the budget
expires first, it resets the local controller and restores its configuration.
The target can still hold the bus.
Direct STOP calls use the same recovery. Low-level vectored reads and writes
also use it on Timeout after they queue START. If an attempt to queue a repeated
START times out, the caller must close the open transfer with `send_stop_blocking`.

Oversized MCX reads return `BufferOverrun` before any START, including the write
phase of a combined transfer.

Only the datagram test double supplies full duplex. The nRF5x SPI datagram slots stage
each chunk in adapter-owned RAM and copy received bytes back after the chunk completes.
They balance a split that would leave a one-byte RX tail to avoid Nordic anomaly 58.
On nRF52832 and nRF52840 Engineering A, SPIM returns `Unsupported` before
DMA for a one-byte RX operation with zero or one TX byte. Read vectors are
validated before any chunk starts. Nordic's anomaly 58 workaround requires
an unused PPI channel and an unused GPIOTE channel, which this adapter
does not reserve. [nRF52832 Revision 3 Errata, anomaly 58](https://docs.nordicsemi.com/r/bundle/errata_nrf52832_rev3/page/err/nrf52832/rev3/latest/err_832.html?contentId=biq9IinNiCDwkuI15k6nMw)
Concrete SPIM transfers also balance a one-byte DMA tail, including when
one direction runs out of bytes before the other.
They reject caller vectors and chunks that overlap staging. Keep writable chunks
disjoint from their vector descriptors. A pending STOP reserves the staging used by
that transfer until release on the original bus, even if the adapter's binding changes.
The SPI datagram slots release caller buffers on every return and report
`BusStuck` as `IoError`. Keep SPI staging stationary in DMA-accessible RAM until
recovery completes. SPI connect checks recovery on both the current bus and any
original bus that still owns staging before asserting chip select.
After `BusStuck` from a concrete SPIM transfer, keep its DMA buffers alive and
untouched until a later transfer, apply, or deinit confirms DMA release.
SPIM `apply` and `deinit` leave the configuration intact on `BusStuck`.
The Sense TWIM adapter stages both phases of a combined transaction, copies the
reply after success, and releases caller buffers on every return. Keep its staging
stationary in DMA-accessible RAM until recovery completes.
After `BusStuck` from a concrete TWIM transfer, keep its DMA buffers alive and
untouched until a later transfer, apply, or deinit confirms DMA release.
TWIM `apply` and `deinit` leave the configuration intact on `BusStuck`.
Recovery leaves the controller enabled and waits for STOPPED before a new transfer or
teardown. SPIM also checks END for DMA release. The HAL records which mode has an
unfinished STOP when the final latch read at the cleanup deadline still cannot
confirm release. Serialize calls on each shared instance
across modes. The guard checks the record until the required completion events arrive.
After recovery, mode changes clear the shared DMA pointers and counts while the
instance is disabled.
Both I²C HALs also check before validating the target address or cycling ENABLE.
Legacy TWI accepts TXDSENT or RXDREADY only after observing the event and
sampling the clock before the transfer deadline.
Legacy TWI confirms STOPPED before reporting success for write, read and
combined transfers. It checks the transfer deadline using the clock sample
taken when it observes STOPPED. The bounded STOP wait can outlast the
transfer deadline.
Legacy TWI requests STOP after a byte error or timeout and preserves the
original error when it observes STOPPED, even at the cleanup deadline.
If STOPPED is still missing when the budget expires, it returns `BusStuck`
and holds the shared instance until STOPPED arrives. A target holding a bus
line low may require board-level bus recovery.
[I²C-bus specification and user manual, §3.1.16](https://www.nxp.com/docs/en/user-guide/UM10204.pdf)
The legacy TWI adapters map that error to `IoError` for datagrams and to
`UnknownAbort` for addressed I²C. Legacy TWI `reset` leaves the instance intact
and logs a warning if recovery is still pending. [nRF52840 Product Specification v1.2, §§6.1.2, 6.25.4–5 and 6.31.1, 6.31.3, 6.31.5](https://docs-be.nordicsemi.com/bundle/nRF52840_PS_v1.2/raw/resource/enus/nRF52840_PS_v1.2.pdf?save_local=true)

CH32V SPI creates deadlines per phase and DMA chunk. With DMA configured, CH32V I²C uses a transaction and timeout
per chunk even when polling. Limit CH32V SPI and I²C DMA chunks to 65,535 bytes so the
count fits `CNTR.NDT` in the port's register definitions. If CH32V I²C recovery
expires while this controller still owns the bus, the failed transfer returns its
original error and leaves the controller disabled. If START is still queued behind
another controller, recovery cancels the request and leaves the controller enabled
for an ordinary retry. The adapter maps later `RecoveryRequired` errors to `UnknownAbort`.
If recovery left the controller disabled, wait for an idle bus and reapply the
original configuration and pin remap with `i2c.Setup.apply` before retrying.

STM32 I²C v2 clears BERR during controller transfers on the parts covered by ES0246 §2.5.7,
ES0204 §2.5.7, ES0261 §2.6.6, ES0250 §2.20.4 and ES0506 §2.7.2, then continues polling for progress or a
terminal flag.

After an RP2xxx error with a transaction still open, the controller issues an
abort and waits under a separate recovery deadline. If the abort stalls, the HAL
resets the local controller and restores its configuration when it sees
`RESET_DONE`. Both recovery waits sample completion again when their deadlines
expire and honor completion observed in that final sample. Recovery preserves
the original error and clears the abort latch. A target can still hold the bus.
The command deadline is checked immediately before submission. An interrupt
between that check and the FIFO write can delay submission past the deadline.
A hardware abort ends a STOP wait even if no STOP was observed.

### Consumer calls

| Interface | Consumer | Calls and obligations |
| --- | --- | --- |
| BlockDevice | `examples/shared/fat_disk.zig`, the FatFs disk adapter | Read and write logical blocks, get capacity with `block_count` and flush accepted writes with `sync`. The application owns initialization. |
| BlockMemory | Local test only | It enables writes, checks overrun and reads by byte offset. |
| ClockDevice | A4988, DRV8825 and ULN2003 | They read time and delay between steps. |
| ClockDevice | nRF24L01 and WS2812 | They use sleeps and poll deadlines for sends or the spacing between writes. |
| ClockDevice | DS18B20, ICM_20948, MPU_6050, MLX90640 and TLV493D | They use sleep to sequence wire operations or device commands. |
| DatagramDevice | SSD1306, SH1106, ST77xx, SharpMemory LCD and WS2812 | They bracket display or color writes with selection. |
| DatagramDevice | MPU_6050 and nRF24L01 | They select the bus for register writes and combined command/read calls. |
| ClockDevice, DatagramDevice | SPI_NOR | It selects the chip for each command, since deselecting starts a write, and polls the chip's status against a deadline. Init wakes the chip before polling, since it can outlive a processor reset. Serialize all commands. After deep_power_down only wake is valid. Both commands wait with CS high before returning. |
| DatagramDevice | PCA9685 | It reads and writes an already usable link, with no selection calls. |
| Digital_IO | DebouncedButton, RotaryEncoder and KeyboardMatrix | They configure direction and bias and sample inputs. The matrix also drives columns. |
| Digital_IO | SSD1306, SH1106, ST77xx, SharpMemory LCD and HD44780 | They drive control pins or the parallel data bus. SharpMemory's display-enable pin is optional. |
| Digital_IO | DS18B20, A4988, DRV8825, ULN2003, nRF24L01 and CYW43_Bus | DS18B20 switches its wire between input and output, and the others drive step, CE or power pins. |
| Digital_IO | `port/stmicro/stm32/src/hals/common/spi_v2.zig:SPI` | Software NSS borrows a pin handle, configures it as an output with null bias, and drives it low during transfer and high on return. |
| I2C_Device | AHT30, PCF8574, AS5600 and TMP117 | They use separate writes and reads. |
| I2C_Device | HTS221, ICM_20948, LM75A, LSM6DS3TR_C and MLX90640 | They require the combined slot for register reads and also use standalone writes. |
| I2C_Device | TLV493D | It uses vectored I/O and writes a general call when reset is enabled. |
| I2C_Device | `examples/nxp/mcx/src/lp_i2c.zig:main` | It calls standalone write, read and combined transfer. |
| DateTime | `examples/raspberrypi/rp2xxx/src/rp2350_only/always_on_timer.zig:main` | It converts epoch milliseconds and formats them with `to_rfc_7231`. |
| StreamDevice | Local test only | It connects and calls read and write, while the std.Io adapters have no in-tree consumer. |

## Prior art

- `port/raspberrypi/rp2xxx/src/hal/drivers.zig:I2C_Device` stores its timeout policy in a borrowed adapter.
- `drivers/src/wireless/nrf24l01.zig:NRF24L01_Generic` defers disconnect around an SPI command/read.

## Shared patterns

- [Interrupt handling and ISR routing](interrupts.md) covers handoff inside an adapter.
- [Network and lwIP](network.md) covers the Ethernet link vtable.

## Evidence

`zig build test` in `drivers/` runs the following host tests through `drivers/src/root.zig`.

- CYW43439 ioctl response alignment uses "parse response from unaligned bytes" in
  `drivers/src/wireless/cyw43439/ioctl.zig`.
- The SD simulator exercises the `BlockDevice` adapter through
  "block device validation and transfer splitting", "addressing by capacity" and "write waits for programming".
  [SD card design](sd-card.md)
- Block size and enable gates use "TestDevice" in `drivers/src/base/BlockMemory.zig`.
- A missing write slot leaves the sector unerased, as checked by "write without a write slot does not erase"
  in `drivers/src/base/BlockMemory.zig`.
- Independent read and write permissions use "TestDevice gates reads independently of writes"
  in `drivers/src/base/BlockMemory.zig`.
- Deadline checks and widened ms conversion use "TestDevice" and "sleep_ms" in `drivers/src/base/ClockDevice.zig`.
  Expiration uses "timeout diff returns zero after the deadline" in the same file.
- Selection, short buffer prefix and vectored writes use "TestDevice" in `drivers/src/base/DatagramDevice.zig`.
  Full-duplex lengths and slot absence use "transceive", "transceive fails if the reply doesn't fill the buffer"
  and "transceive is unsupported without transceivev_fn" in that file.
  Combined transfers with incomplete replies use "writev_then_readv rejects a short reply" in the same file.
- nRF24L01 command/read, CE and send polling use "read_register sends R_REGISTER and reads one byte",
  "send loads the payload, pulses CE and waits for TX_DS" and "send flushes the payload and fails on timeout"
  in `drivers/src/wireless/nrf24l01.zig`.
- Epoch and timezone conversion, formatting and boundaries use "DateTime-Conversion", "TimeZone-Compare",
  "DateTime to string", "Boundary Conditions - Year", "Boundary Conditions - Feb/Mar - Non-Leap Year"
  and "Boundary Conditions - Feb/Mar - Leap Year" in `drivers/src/base/DateTime.zig`.
  The final day of a leap year and upper-bound saturation use "from_timestamp handles the last day of a leap year"
  and "from_timestamp handles the full year range".
  Local-to-local conversion and the epoch boundary use "timezone conversion preserves the instant and HTTP date"
  and "timezone conversion crosses the local epoch boundary".
  Signed shifts use "offset checks negative offsets and both calendar bounds" and
  "negative offsets preserve the source timezone".
  Saturday weekday calculation and HTTP-date formatting use "day of week and HTTP date handle Saturday".
  Year formatting limits use "strftime rejects years wider than four digits",
  "HTTP date rejects wide years in UTC" and "ISO 8601 rejects wide local years".
- Direction and levels use "TestDevice" in `drivers/src/base/Digital_IO.zig`. Input consumers use
  "DebouncedButton" in `drivers/src/input/debounced_button.zig`, "RotaryEncoder" in
  `drivers/src/input/rotary_encoder.zig` and "KeyboardMatrix" in `drivers/src/input/keyboard_matrix.zig`.
- Address classes, byte counts and vectors use "Address.check_reserved returns correct error types"
  and "TestDevice" in `drivers/src/base/I2C_Device.zig`. Combined register reads use
  "LSM6DS3TR-C register commands and signed axis order" in `drivers/src/sensor/LSM6DS3TR_C.zig`
  and "read_byte" in `drivers/src/sensor/ICM_20948.zig`.
  Incomplete combined replies use "writev_then_readv rejects a short reply" in `drivers/src/base/I2C_Device.zig`.
- PCA9685 register reads use "read_register requires a returned byte" and
  "PCA9685 accepts full-buffer reads returning void" in `drivers/src/io_expander/pca9685.zig`.
- PCF8574 pin decoding and empty reads use "read masks the received port byte" in
  `drivers/src/io_expander/pcf8574.zig`.
- Stream selection, short reads and vectored writes use "TestDevice" in `drivers/src/base/StreamDevice.zig`.
  The std.Io writer ordering and splat handling use "writer drains buffered bytes before new data after a short write"
  and "writer repeats the final chunk exactly splat times" in the same file.
- The HAL check "repeated_start" in `examples/espressif/esp/src/selftest_i2c.zig` ran on Super Mini ESP32-C6 with
  a Pico 2 W peer. Build with `-Dexample=selftest_i2c`. [I²C peer self-test](../../port/espressif/esp/README.md#i2c-master-peer-self-test)
- The direct HAL checks "timing_115200" and "timing_1000000" in `examples/espressif/esp/src/selftest_uart.zig`
  ran on ESP32-C3, Super Mini ESP32-C6 and XIAO ESP32-C6. Build with `-Dexample=selftest_uart`.
  [Driver evidence](../../port/espressif/esp/README.md#drivers)
- The STM32 HAL host tests check pending SysTick rollover, F103 I²C receive register ordering,
  transaction deadlines for both I²C versions, I²C v2 vector validation and polling errors, and SPI
  GPIO writes in both NSS modes. The F103 scalar `write_then_read` test forces compilation of the
  method body by taking its address.
- No host test verifies hardware framing or timing, adapter and DMA lifetimes, on-device erase
  side effects, the clock polling fallback or electrical GPIO bias.

## Open questions

- `port/microchip/atmega/src/hals/atmega328p/drivers.zig:SPI_DatagramDevice` waits without a timeout.
- `port/wch/ch32v/src/hals/time.zig:get_time_since_boot` can read a torn `u64` on RV32 when the TIM2 interrupt increments it across a low-word rollover. ([#78](https://github.com/valthon/microzig/issues/78))
- `port/wch/ch32v/src/hals/gpio.zig:Pin.set_pull` can put an output into floating input when bias is disabled. ([#78](https://github.com/valthon/microzig/issues/78))
- `port/espressif/esp/src/hal/spi.zig:SPI.wait_for_transfer_blocking` has no software deadline.
- `port/raspberrypi/rp2xxx/src/hal/spi.zig:SPI.writev_blocking` and `SPI.readv_blocking` wait without software deadlines.
- `port/wch/ch32v/src/hals/spi.zig:SPI.write_dma` waits for DMA without a deadline and uses an incrementing RX slice over a one-byte dummy, which can overwrite adjacent stack bytes. ([#78](https://github.com/valthon/microzig/issues/78))
- `port/wch/ch32v/src/hals/spi.zig:SPI.read_dma` waits for DMA without a deadline and uses an incrementing TX slice over a one-byte dummy, which can transmit adjacent stack bytes. ([#78](https://github.com/valthon/microzig/issues/78))
- `port/wch/ch32v/src/hals/i2c.zig:I2C.write_dma` and `I2C.read_dma` also wait for DMA completion without a deadline. ([#78](https://github.com/valthon/microzig/issues/78))
- `port/wch/ch32v/src/hals/dma.zig:Channel.setup_transfer` writes the count without checking that it fits `CNTR.NDT`, so an oversized DMA slice can be only partly transferred. ([#78](https://github.com/valthon/microzig/issues/78))
- `port/stmicro/stm32/src/hals/common/i2c_v2.zig:I2C_Device.writev_fn` rejects reserved addresses including TLV493D's general call.
