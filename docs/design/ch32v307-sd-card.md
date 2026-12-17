# CH32V307 SD card

Covers: drivers/src/root.zig, drivers/src/base/BlockDevice.zig, drivers/src/base/SD_Host.zig, drivers/src/storage/sd_card.zig, drivers/src/storage/sd_card_test.zig, port/wch/ch32v/build.zig, port/wch/ch32v/src/hals/ch32v30x.zig, port/wch/ch32v/src/hals/sdio.zig, port/wch/ch32v/src/hals/sdio_params.zig, port/wch/ch32v/src/hals/dma.zig, port/wch/ch32v/src/hals/time.zig, port/wch/ch32v/src/hals/eth.zig, examples/wch/ch32v/build.zig, examples/wch/ch32v/build.zig.zon, examples/wch/ch32v/src/fat_disk.zig, examples/wch/ch32v/src/sd_card.zig, examples/wch/ch32v/src/sd_ethernet.zig, examples/wch/ch32v/src/sd_status_log.zig, examples/wch/ch32v/src/net/usb_console.zig

## Purpose

Read and write SD, SDHC and SDXC cards on the CH32V307's SDIO host in 1-bit or 4-bit mode with DMA, and
open FAT files on them. The SD protocol and the block interface are portable, so another port only adds a host
controller. eMMC, SDIO cards, UHS (1.8 V) modes and SPI mode are out of scope.

RM is the WCH CH32F/V20x_V30x_V31x Reference Manual V2.5, DS the CH32V303/305/307/317 Datasheet
V3.9, SD the SD Physical Layer Simplified Specification 3.01, the protocol revision used by the reviewed design.

## Code map

- `drivers/src/base/BlockDevice.zig`: read, write and sync whole blocks.
- `drivers/src/storage/sd_card.zig:SD_Card(Host)`: identification, bus width, speed, block
  transfers and errors over the native-SD host interface.
- `drivers/src/base/SD_Host.zig`: command, response, data path and poll types for the host.
- `drivers/src/storage/sd_card_test.zig`: stateful SD card and host controller simulation.
- `drivers/src/root.zig`: exports `base.BlockDevice`, `base.SD_Host` and `storage.SD_Card`.

- `port/wch/ch32v/src/hals/sdio.zig:Host`: CH32V307 commands, data path, clocks, pins and DMA2 channel 4.
- `port/wch/ch32v/src/hals/sdio_params.zig`: pin routing, clock divider and transfer arithmetic with host tests.
- `port/wch/ch32v/src/hals/dma.zig`: DMA1 and DMA2 channels 1–7.
- `port/wch/ch32v/src/hals/time.zig:PolledClock`: SysTick deadlines in microseconds and milliseconds.
- `port/wch/ch32v/src/hals/eth.zig:Ethernet.init`: rejects conflicting SDIO pin ownership.
- `examples/wch/ch32v/src/fat_disk.zig`: FatFs drive zero over a borrowed `BlockDevice`.
- `examples/wch/ch32v/src/sd_card.zig` and `sd_ethernet.zig`: standalone FAT and concurrent TCP echo examples.
- `examples/wch/ch32v/src/sd_status_log.zig`: latest SDIO and DMA2 samples and the first fault sample.
- `examples/wch/ch32v/src/net/usb_console.zig`: optional polled USB CDC console shared with Ethernet echo.

## Data pin routing

D0 and D1 move with one clock bit. SDIO alone uses PC8 and PC9. With `AHBPCENR.ETHMACEN` also set,
the chip moves them to PB14 and PB15; CK, CMD, D2 and D3 stay on PC12, PD2, PC10 and PC11 (RM Table 10-44,
DS pin-table note 7). PC8 and PC9 are the PHY's transmit pair. Only lots whose fifth digit from the end is
above 1, or whose sixth is not 0, have the move (note 7); on others identification fails on PB14 and PB15.
Software cannot read the lot.

So the software never selects the pins directly; it sets or checks `ETHMACEN` and configures the matching GPIOs:

| `data_pins` option | `ETHMACEN` at SD `init` | Result |
| --- | --- | --- |
| `.auto` (default) | clear | use PC8, PC9 |
| `.auto` | set | use PB14, PB15 |
| `.pc8_pc9` | clear | use PC8, PC9 |
| `.pc8_pc9` | set | `PinsRoutedToEthernet` |
| `.pb14_pb15` | clear | set `ETHMACEN`, use PB14, PB15 (a board with the two wires works without Ethernet) |
| `.pb14_pb15` | set | use PB14, PB15 |

Rules that follow:

- `sdio.Host` records its route. Every command compares it with `ETHMACEN` first and returns
  `PinRouteChanged` if they differ, instead of timing out on the wrong pins. Recovery is a new `init`.
- Ethernet `init` returns `PinsInUse` if `AHBPCENR.SDIOEN` is set while `ETHMACEN` is clear: an SD host holds PC8 and
  PC9. SD `deinit` and a failed SD `init` clear `SDIOEN`. The application starts Ethernet first, or uses `.pb14_pb15`.
- Neither driver clears `ETHMACEN`. Only a chip reset returns the route to PC8 and PC9.
- `ETHMACEN` alone does not drive PC8 and PC9: the PHY is off until `EXTEND_CTR.ETH10M` is set.
- The GPIOs of the unused pair are left alone. `deinit` and a failed `init` return every SD pin to a floating
  input, so that Ethernet can start on PC8 and PC9.

On the YD-CH32V307VCT6, the slot's D0 and D1 reach PC8 and PC9 through solder jumpers TF_D0 and TF_D1, and
the Ethernet jack through six more. Using both needs TF_D0 and TF_D1 open, the Ethernet jumpers
closed, and wires from the slot side of TF_D0 to PB14 and of TF_D1 to PB15. Closing both sets
of jumpers ties the card to the PHY's transmit pair.

## Invariants

- One foreground context owns a card and its host. Transfers poll with a deadline; no interrupt is used.
- An optional `poll` hook runs on every turn of a wait, so that Ethernet keeps draining its ring (4.9 ms) through a
  long transfer or a busy card. The hook may poll the network but not call the card, which returns `Busy`.
  The driver reads status flags after the hook and before checking the software deadline. The software deadline
  bounds a stalled wait, while hardware timeouts (64 command clocks and DTIMER) judge command and data lateness.
  An application that sets the hook does not call the card from a network callback, so the network stack is not re-entered.
- The application reserves DMA2 channel 4 exclusively for the host from card `init` through host
  `disable`, including between transfers and during the poll hook. A channel with EN set is rejected
  at enable, even if its transfer-complete flag is set (RM §11.3.3).
- DMA buffers are word aligned and borrowed only until the call returns. Every exit, errors included,
  stops the DMA channel and the data path before returning. An unaligned caller buffer goes through one aligned 512-byte block.
- A transfer is at most 160 blocks. DMA counts up to 65535 words of four bytes (RM §11.3.4), and the
  32-bit data timer must cover a 750 ms budget per write block at the fastest supported clock
  (HCLK/3, with HCLK at most 102.8 MHz). Longer requests are split.
- The identification clock is at most 400 kHz. `SDIO_CK` = HCLK / (`CLKDIV` + 2) with an 8-bit `CLKDIV`
  (RM §28.6.2), so HCLK above 102.8 MHz is rejected with `UnsupportedClock`. The YD board runs at 96 MHz, which
  configured by the board.
- The SD clock runs continuously from host enable through teardown, including between ACMD41 polls.
  Keep `PWRSAV` clear (RM §28.6.2). Before shutting down the clock, supply at least eight cycles
  after the last transaction (SD §4.4).
- `CLKDIV` is at least 1 and clock bypass stays off (RM §28.6.2 requires flow control with bypass).
- `CLKCR` changes only with the command and data paths idle.
- One block uses CMD17 or CMD24 with no CMD12. Several use CMD18 or CMD25, always ended by CMD12, on success too.
- A read arms the DMA and data path before its command; a write starts them after the command's R1. Clearing
  `DTEN` empties the FIFO (RM §28.6.15) before anything is retried.
- DATAEND means the byte counter reached zero, and DBCKEND can still reflect an earlier block
  (RM §§28.6.11–12). In Figure 28-3, the write packet is followed by a Busy phase. After DATAEND,
  DMA completion and TXACT going clear, the host allows 64 SD clocks for turnaround and the
  CRC status token to reach DAT0 before accepting a high DAT0 as busy release (SD §§3.6, 4.4).
  It samples STA and DMA again after that release. On reads, it waits 18 clocks after transfer
  counters and RXACT indicate completion to allow for the data CRC and end bit.
  `data_status` waits out either window in the call that first sees completion, so a
  completion latched before the driver's deadline gets its final CRC, DMA and idle-state
  sample in that call. A write whose card still holds DAT0 low stays pending, with a fresh
  sample so that a fault latched during the wait is reported.
  The RM does not specify the timing of the flags relative to DAT0 or the CRC token.
  Verify both guard durations and fault visibility on hardware.
- Before sending CMD0, including during reinitialization, the driver gives an earlier programming
  operation up to 750 ms to release DAT0. It proceeds on release or timeout. No programming
  state needs to survive teardown (SD §4.3 warns that a reset can terminate programming).
- Every valid R1b response is followed by a bounded DAT0 busy check (SD §4.9.2).
  After CMD7 this precedes CMD16 or the first application command. After CMD12 it precedes
  CMD13. If the CMD12 response is lost or invalid, CMD13 can still determine the card state.
- A write returns success only after polling CMD13 until the card is in `tran` with ready-for-data, with no error
  bit in CMD12's R1 or any of those polls. A lost or invalid CMD13 response may have cleared a card
  error (SD §4.10.1), so the driver keeps polling for recovery and preserves the failure for the
  chunk retry. `sync` uses the same check and returns the error.
- Recovery from a failed transfer: stop the DMA and data path, then poll CMD13. CMD12 is sent only if the card
  reports `data` or `rcv`, the states where it is legal. Once the card is in `tran` and ready for data, the chunk is retried whole, once; a
  second failure is returned. How many blocks of a failed write reached the card is not reported.
- A CMD6 data error falls back to default speed only after a clean CMD13 reports `tran` and ready-for-data.
  SD §4.3.10.1 recommends a power cycle after a status-data CRC error. The reviewed fallback keeps the
  clock within default-mode limits because the switch result is unknown.
- A card that disappears during a call fails commands. A host with card detect can report `CardRemoved`
  directly. Without card detect, an unanswered card is detected through command timeouts. After a
  terminal failure the driver stays in `failed` until `init` runs again. Reinitialize after a known swap.

## Design tables

### Phases

| Phase | Hardware doing | Entered by | Left by | Owner |
| --- | --- | --- | --- | --- |
| `off` | SDIO off | reset, `deinit` | `init` | foreground |
| `identifying` | commands at ≤ 400 kHz, 1 bit | `init` | card in transfer state, to `ready`; any error, to `failed` | foreground (inside `init`) |
| `ready` | bus idle, card selected | `identifying`, `settling` | `init`, `read`, `write`, `sync`, `deinit` | foreground |
| `transferring` | data path and DMA2 channel 4 running | `read`, `write`, the one retry | data end, error or timeout, all to `settling` | foreground (inside the call) |
| `settling` | CMD12 where needed, CMD13 polls | `transferring`, `sync` | card ready in `tran`: to `ready`, or `transferring` for the retry; terminal error, to `failed` | foreground (inside the call) |
| `failed` | data path and DMA stopped | `init` error, second transfer failure, `PinRouteChanged` | `init`, `deinit` | foreground |

### Ownership

| Field | Written by | Read by | Guard |
| --- | --- | --- | --- |
| caller's block buffer | DMA during a read, caller otherwise | both | the call does not return while DMA runs |
| bounce block | DMA or foreground | both | same |
| SDIO `STA` flags | hardware sets, foreground clears through `ICR` | foreground | none |
| `phase`, card data, recorded route | foreground | foreground | none |
| `AHBPCENR.ETHMACEN` | SD or Ethernet `init` (set only) | both drivers | foreground only |

### Events × phases

| Event | `identifying` | `ready` | `transferring` | `settling` | Cleared |
| --- | --- | --- | --- | --- | --- |
| command sent with no response (CMDSENT) | CMD0 completes with zero payload | impossible | impossible | impossible | `ICR`, before the next command |
| response received | next step, after DAT0 release for CMD7 | impossible | data phase continues | CMD13: act on the card state; CMD12: wait for DAT0 release, then poll CMD13 | `ICR`, before the next command |
| command timeout (64 clocks) | probe result for CMD8, and for the first CMD55; else error | impossible | go to `settling`, failed | CMD12: poll CMD13; CMD13: preserve the first error and poll through up to 3 consecutive misses, then `failed` | same |
| response CRC fail | ignored for R3 (ACMD41 has no CRC); else error | impossible | go to `settling`, failed | as a timeout | same |
| echoed command index mismatch | error | impossible | go to `settling`, failed | as a timeout | same |
| DAT0 low | wait before CMD0 or after CMD7 | n/a | n/a | wait after CMD12 | card releases DAT0 |
| `DATAEND` | SCR and CMD6 reads also require the final CRC, DMA and a clean teardown | impossible | wait for the final CRC and DMA, and for DAT0 release on writes. Recheck faults at teardown before entering `settling` | ignored after teardown | `ICR`, before starting the data path |
| `DCRCFAIL`, `DTIMEOUT`, `STBITERR`, `RXOVERR`, `TXUNDERR`, DMA error | error, except CMD6 (Invariants) | impossible | stop DMA and data path, go to `settling`, failed | ignored | same |
| `DATAEND` and an error flag both latched when polled | error wins | n/a | error wins | n/a | same |
| software deadline | proceed after a pre-CMD0 DAT0 timeout, otherwise error | n/a | go to `settling`, failed | `failed` | n/a |
| Ethernet sets `ETHMACEN` | Ethernet init normally refuses with `PinsInUse` when SD holds PC8/PC9. A route change observed by the host returns `PinRouteChanged` and enters `failed` | next host operation detects the change | as `identifying` | as `identifying` | by `init` |

No event reaches `off` or `failed`: the peripheral or its data path is stopped there.

### Entry points × phases

`identifying`, `transferring` and `settling` exist only inside a call. A call that arrives in them comes from the `poll` hook and
returns `Busy`, `init` and `deinit` included.

| Call | `off` | `ready` | `failed` |
| --- | --- | --- | --- |
| `init` | run | run (re-identifies) | run |
| `deinit` | no-op | run | run |
| `read_blocks`, `write_blocks` | `NotInitialized` | run; out of range is `InvalidBlock` with no bus traffic | `NotInitialized` |
| `sync` | `NotInitialized` | run | `NotInitialized` |
| `block_count` | `NotInitialized` | run | `NotInitialized` |

### Timing budget

| Quantity | Value | Source | Used in |
| --- | --- | --- | --- |
| identification clock | 100 to 400 kHz | SD, bus timing (default mode) | `init` |
| power-up | 1 ms, then at least 74 clocks | SD §6.4.1 | `init` |
| ACMD41 limit | 1.5 s from the first (SD asks for more than 1 s) | SD §4.2.3 | `init` |
| transfer clock | ≤ 25 MHz default, ≤ 50 MHz after CMD6 high speed | SD §4.3.10 | 96 MHz HCLK gives 24 MHz default and 32 MHz high speed |
| read timeout | 100 ms per block | SD §4.6.2.1 | deadline |
| write timeout | 750 ms per block (SD recommends more than 500 ms for every card) | SD §4.6.2.2 | deadline; `DTIMER` counts `SDIO_CK` cycles (RM §28.6.7), so it follows the clock |
| command timeout | 64 clocks in hardware, 100 ms software ceiling | RM §28.6.11 and driver fallback | command wait, also bounded by its enclosing phase |
| pre-CMD0 DAT0 wait | up to 750 ms per reset | driver uses the write-settling ceiling to give programming time to finish (SD §4.3) | initialization and reinitialization |
| CMD7 selection | 750 ms total | SD §4.9.2 requires checking busy. The driver uses the write-settling ceiling. | R1b response and DAT0 wait |
| settling | 100 ms after a successful read, 750 ms after a write or for recovery and sync | driver budget based on SD §§4.6.2.1–2 | CMD12, its DAT0 wait and CMD13 share this fresh deadline |
| CMD0 and CMD6 switch settling | at least 8 clocks | SD §4.3.10.1 | before identification after CMD0 or raising the clock after CMD6 |
| trailing clock | at least 8 clocks | SD §4.4 | host shutdown, including reinitialization and error cleanup |
| FIFO | 128 bytes, about 10 µs at 24 MHz and 4 bits | RM §28.2.1 | DMA priority very high; overruns are errors, never silent |

### Spec rules

| Clause (SD) | Rule | Host test |
| --- | --- | --- |
| §4.2.2 | CMD8 echo must match; no answer means CMD0 again, version 1 and HCS = 0 | `identification: v1, v2, bad echo` |
| §4.2.3 | busy ACMD41 repeats up to the limit; CCS selects block or byte addressing | `addressing by capacity` |
| §4.2.2, Table 4-29 | an incompatible OCR voltage leaves the card inactive | `ACMD41 voltage mismatch enters inactive and rejects later commands` |
| §4.3 | before CMD0, give a previously programming card a bounded wait for DAT0 release | `init gives programming a bounded wait before CMD0 after teardown` |
| §4.3.9.1 | an undefined ACMD falls back to the corresponding regular command | `reinitialization after a lost CMD55 recognizes regular CMD0` |
| §4.4 | the host clock stays on between ACMD41 polls | Not observed on the board: needs a logic analyzer |
| §4.4 | the host runs eight cycles after the final transaction before shutdown | `host clocks trail deinit, reinit and failure cleanup` models teardown. Electrical timing needs a logic analyzer and was not observed. |
| §4.9 | R1, R1b, R6 and R7 must echo the submitted command | `host rejects a CRC-valid response with the wrong command index` |
| §4.9.2 | a valid R1b is followed by a bounded DAT0 busy check | `CMD7 waits for DAT0 before identification continues`, `CMD12 checks DAT0 before status queries` |
| Table 4-29 | SCR and CMD6 reads remain in data state until the card finishes sending | `register reads occupy data state until completion` |
| §4.10.1 | a lost CMD13 response can clear a card error and leaves the result uncertain | `lost CMD13 can consume a write or sync error` |
| §4.10.1 | R1 error bits fail the command even with a good CRC, except the two that describe the previous command (illegal command, command CRC) | `R1 errors fail` |
| §4.3.3 | out-of-range during settlement after a complete CMD18 read through the last block is ignored | `last block read` |
| §4.3.3, Table 4-29 | several blocks end with CMD12; CMD12 only in `data` or `rcv` | `multi-block ends`, `recovery by card state` |
| §4.8 | CMD9 before CMD7; CMD16 sets 512 on standard-capacity cards | `identification order` |
| §5.3 | capacity from CSD version 1 and 2; anything else is rejected | `CSD capacity` |
| §5.6 | 4-bit only if SCR lists it, ACMD6 sent before the host widens | `bus width` |
| §4.3.10 | CMD6 only on cards with command class 10, high speed only if it reports the function selected | `speed switch` |
| §4.3.4 | a write ends with the card out of programming state | `write waits for programming` |

### Interface consumers: `BlockDevice`

`read_blocks(first, buf)`, `write_blocks(first, buf)`, `sync()`, `block_count()`; 512-byte blocks, 64-bit
block index, buffers a whole number of blocks.

| Consumer call | Maps to |
| --- | --- |
| FatFs `disk_initialize`, `disk_status` | the application initializes the card; status is `block_count` succeeding |
| FatFs `disk_read`, `disk_write` | `read_blocks`, `write_blocks` |
| FatFs `disk_ioctl` `CTRL_SYNC`, `GET_SECTOR_COUNT`, `GET_SECTOR_SIZE`, `GET_BLOCK_SIZE` | `sync`, `block_count`, 512, 1 |
| USB mass storage READ/WRITE (10), SYNCHRONIZE CACHE, READ CAPACITY | `read_blocks`, `write_blocks`, `sync`, `block_count` |

- **Correlation, notification:** calls are synchronous; the return value is the completion.
- **Buffer lifetime:** borrowed until the call returns. Any alignment is accepted.
- **Unavailable:** before `init` and after a failure every call returns `NotInitialized`.
- **Same meaning across ports:** success from `write_blocks` means accepted by the medium; `sync` means durable.

`drivers/src/base/BlockMemory.zig` is not reused: it erases a sector before each write and addresses bytes with 32 bits, so it stops at 4 GiB.

### Host controller contract

`SD_Card(Host)` borrows a stationary `*Host` configured by the application. It uses these
methods and types from `base.SD_Host` (here imported as `sd`):

```zig
pub const max_blocks: usize = 160; // Implementations may use a limit from 1 to 511.
pub const EnableError = ...;

pub fn enable(host: *Host, max_hz: u32) EnableError!void;
pub fn disable(host: *Host) void;
pub fn now_us(host: *Host) u64;
pub fn idle_clocks(host: *Host, delay_us: u32, clocks: u16, poll: ?sd.Poll) sd.Error!void;
pub fn set_clock(host: *Host, max_hz: u32) sd.Error!void;
pub fn set_bus_width(host: *Host, width: sd.BusWidth) sd.Error!void;

pub fn start_command(host: *Host, command: sd.Command) sd.Error!void;
pub fn command_status(host: *Host) sd.Error!sd.CommandStatus;
pub fn stop_command(host: *Host) void;
pub fn dat0_high(host: *Host) sd.Error!bool;

pub fn dma_capable(host: *const Host, bytes: []const u8) bool;
pub fn start_data(host: *Host, data: sd.Data, block_bytes: u16, timeout_us: u64) sd.Error!void;
pub fn data_status(host: *Host) sd.Error!sd.DataStatus;
pub fn finish_data(host: *Host) sd.Error!void;
pub fn stop_data(host: *Host) void;
```

- `enable` configures an idle 1-bit bus at 100 kHz to `max_hz` and owns the peripheral
  until `disable`. It can return controller-specific setup errors such as `PinsRoutedToEthernet`.
  The clock stays on continuously from enable through disable, including between ACMD41 polls.
  `disable` is safe after a failed enable and after a route change. Application teardown may call it
  again after failure cleanup. Once disabled, it leaves the peripheral and pins alone. If it started the SD clock,
  the host must supply at least eight cycles before stopping it, counted after the final command end bit,
  response end bit, last read block end bit, or write CRC status token as applicable (SD §4.4).
  The host can supply eight extra idle cycles during teardown once both paths are stopped.
  This applies to deinit, reinit and failure cleanup.
- `now_us` advances monotonically while the driver is polling. `idle_clocks` waits at least
  `delay_us`, then supplies at least `clocks` cycles with CMD idle. It polls the hook on
  every wait iteration and checks route and completion before checking the deadline.
  `set_clock` chooses an actual frequency at or below its argument. Configuration methods
  run with both paths idle.
- Start methods clear the corresponding stale flags before arming. On start failure the host
  releases any resources acquired by that start. Status methods sample without waiting, except that
  `data_status` may wait a bounded time to confirm a completion it has just seen. On CH32V307
  that is 64 SD clocks for writes and 18 for reads, rounded up to whole microseconds plus 1 µs.
  They preserve latched outcomes until the path stops. They report route changes and card-detect
  removal when available. Stop methods release their path immediately, including after a route change.
- A command with no response completes with `.response = 0` after the command is sent (CMDSENT,
  RM §28.6.11).
- `command_status` returns a short response in bits 31:0 or R2 in SD register bit order
  (127:0). For every response that carries an echoed index (R1, R1b, R6, R7),
  validate it against the submitted command before reporting a CRC-valid response. Return
  `IoError` for a mismatch. Hosts can use `sd.Command.validate_response_index` with the
  captured header index, available on CH32V307 in `RESPCMD` (RM §28.6.5).
  R2 and R3 have reserved header bits, and R3 may report a CRC flag with usable payload.
- For R1b, `command_status` reports the validated response frame. The driver stops the command
  path and polls `dat0_high` within the enclosing deadline before continuing. The same
  method samples DAT0 before CMD0. The host samples the routed line at a point where any
  R1b busy signal is valid and reports route changes and card-detect removal as errors.
- `start_data` borrows the aligned slice until `stop_data` returns, using `block_bytes` of
  8 for SCR, 64 for switch status, or 512 for block I/O. `dma_capable` says whether
  `start_data` can borrow a slice; the driver asks before it sends a block command and copies
  through its own bounce block otherwise, since refusing a write buffer after CMD24 or CMD25
  would leave the card waiting for data. CH32V307 DMA reaches SRAM only, so a `const` block
  image in flash takes the bounce path. Report `data_end`,
  successful block CRC, DMA completion and faults from the same poll. CRC success must cover
  the final requested block. An earlier good block does not finish the transfer.
- `data_status` reports provisional completion. `finish_data` requires a fault-free completion
  sample for the current transfer. An early call returns `IoError` and leaves the data path active.
  After provisional completion, it stops DMA and the data path before the driver sends CMD12
  or CMD13. It checks for faults at teardown before the next start can clear flags. A late fault
  fails the chunk and uses the normal recovery path.
- `stop_data` aborts the data path, clears the FIFO and ends buffer access on an error.
  It is safe when idle, including after `finish_data`.
  Choose `max_blocks` and the hardware data timer together so the per-chunk budget fits.
  RM §28.6.7 limits DTIMER to 32 bits in SD clock cycles. Keep the portable software deadline too.

## Prior art

- `port/wch/ch32v/src/hals/spi.zig` and `i2c.zig`: DMA polled against a deadline, stopped on every exit. Same pattern.
- `drivers/src/kv_store.zig`: portable logic over a port's flash backend, tested on a simulated
  medium with injected faults. `SD_Card(Host)` copies that split.
- EVT `SDIO/SDIO_SD` and `ch32-rs/ch32-hal` `src/sdio.rs`: DMA2 channel 4 and flow control off. EVT's fixed
  identification divider exceeds 400 kHz at 96 MHz and above; here it is computed.

## Shared patterns

- [CH32V307 Ethernet](ch32v307-ethernet.md): owns PLL3 and the PHY, and shares `ETHMACEN`.
- [Base driver interfaces](base-interfaces.md): handle lifetime and buffer borrowing.

## Evidence

`zig build test` in the CH32V port covers all six route combinations, every clock divider, and the
DMA word count and data timer for SCR, switch status and block transfers.

The linker exposes the RAM above static data, which is the stack, through
`microzig_stack_free_start_0` and `microzig_stack_free_end_0`.

`zig build test` in `drivers/` runs the spec-rule tests above through `drivers/src/root.zig`. The simulator
rejects illegal commands with a timeout and latches the previous-command error for the next R1.
These tests cover the portable parts of the active-phase event and entry-point tables:

| Event or behavior | Host tests |
| --- | --- |
| Identifying responses, probe timeouts, R3 CRC exception and other CRC failures | `identification: v1, v2, bad echo`, `addressing by capacity`, `identifying command failures and probes` |
| Identifying SCR and CMD6 data completion, fault precedence, software deadline and fallback in both CMD6 modes | `identifying data completion and faults`, `each data completion event is required during identification and transfer`, `CMD6 data faults require a responsive card in tran`, `speed switch` |
| Transferring responses, timeouts, CRC, data completion and error precedence | `transferring command errors recover from both sides of acceptance`, `transferring data faults win over completion and retry once`, `block device validation and transfer splitting` |
| Settling CMD12 and CMD13 responses, accepted commands with lost responses, and status errors | `recovery by card state`, `recovery checks the state again after a lost stop command`, `CMD12 response loss is reconciled by CMD13 before retry`, `settling retries CMD13 response errors up to three times`, `lost CMD13 can consume a write or sync error`, `write and sync check CMD12 and CMD13 error bits` |
| Settling excludes DMA polls and ends on readiness, deadline or removal | `write waits for programming`, `settling software deadline and removal require init`. The simulator rejects command/data overlap and data polls without an active data path. |
| Route changes and guard checks for all active phases | `host route invalidation is terminal in every active phase`, `poll hook rejects every reentrant entry point and samples completion before timeout` |
| Alignment, DMA reach, splitting and block-device lifetime | `unaligned transfers bounce one block at a time`, `buffers the host cannot reach by DMA bounce one block at a time`, `block device validation and transfer splitting` |

Run on the YD-CH32V307VCT6:

- SD alone on PC8 and PC9: identify, raw write and read-back, FAT files, and recovery after the card
  is pulled and reinserted.
- With the two wires: D0/D1 move to PB14/PB15 while `ETHMACEN` is set, and a host left on PC8/PC9
  fails as expected. Read-back stays correct under sustained TCP echo traffic with the poll hook, at
  the high-speed clock and at 12 MHz, with no driver retries.

Not observed, because they need a logic analyzer: continuous SDIO_CK across ACMD41 polls, the
trailing clocks at shutdown, and the timing of DATAEND, DBCKEND and the final CRC/status token
relative to DAT0 on multi-block writes, including cards with short busy pulses or errors on the
final block, the read tail, and whether late faults are latched by teardown.

## Open questions

The RM does not say when the last block's CRC result is available relative to DATAEND.
DBCKEND may remain set from an earlier block, and a high DAT0 may precede the final
write status token. Verify the final CRC result and DAT0 busy release on hardware.
Also verify how a poll hook that spans a software deadline affects confirmation of a
completed data transfer or R1b response.

## Examples

Build from `examples/wch/ch32v` with `-Doptimize=ReleaseSmall`. Use
`-Dexample=yd_ch32v307vct6_sd_card` for FAT or `-Dexample=yd_ch32v307vct6_sd_ethernet` for TCP echo.
Both default to USART1 at 115200 baud on PA9/PA10. Use `-Dusb_console=true` for USB CDC.
USB output is held until a program opens the port (sets DTR). On a Windows host, lines sent before
the open never reached the program. The standalone example waits up to 15 seconds for the port to open, polls USB during
SD waits, and repeats its final results every five seconds for a host that opens the port later.
The Ethernet poll hook services both the network and USB. Both examples log the first latched
fault, including its DMA2 flags, alongside the latest samples. Each verification read starts with
the destination filled with the complement of the expected bytes so a stale buffer fails the compare.

- SD alone defaults to `-Ddata_pins=auto`. It creates, syncs, and compares `SDTEST.BIN` on an existing
  FAT volume. It uses exclusive creation and removes the test file on success.
- `-Draw_test=true` enables destructive testing of the last two sectors before mounting. Use only
  expendable media. The example attempts to restore and verify both sectors even after a test failure.
  It verifies the card CID if it has to reinitialize before restoring.
- `-Dexfat=true` enables exFAT, long file names and 64-bit LBAs. The default is FAT12/16/32.
  The build uses only the portable FatFs sources from STM32Cube's R0.16 patch 2 snapshot.
  zfat HEAD vendors R0.15b. FatFs is fetched only if the SD-alone target is selected.
- Ethernet starts first and the SD driver runs the network poll hook during each wait. This example
  reads and compares the first two sectors and reports SD compare errors alongside Ethernet statistics.
