# Portable SD card

Covers: drivers/src/base/BlockDevice.zig, drivers/src/base/SD_Host.zig, drivers/src/storage/

`SD_Card(Host)` implements native SD identification, block I/O and recovery over a
foreground-polled host. See the [CH32V307 host](ch32v307-sd-card.md) and the
[ESP32-P4 host design](esp32-p4-sd-card.md) for controller-specific rules.

The driver settles a failed transfer by releasing the data path, polling CMD13
and issuing CMD12 if the card reports `data` or `rcv`. Once the card reports
`tran` and ready-for-data, the driver retries the whole chunk once. A failed
CMD6 data read falls back to default speed only after a clean CMD13 reports
`tran` and ready-for-data.

## Design tables

### Phases

| Phase | Hardware doing | Entered by | Left by | Owner |
| --- | --- | --- | --- | --- |
| `off` | host off | reset, `deinit` | `init` | foreground |
| `identifying` | commands at ≤ 400 kHz, 1 bit | `init` | card in transfer state, to `ready`; any error, to `failed` | foreground (inside `init`) |
| `ready` | bus idle, card selected | `identifying`, `settling` | `init`, `read`, `write`, `sync`, `deinit` | foreground |
| `transferring` | data path armed before the command, then active | `read`, `write`, the one retry | data end, error or timeout, all to `settling` | foreground (inside the call) |
| `settling` | CMD12 where needed, CMD13 polls | `transferring`, `sync` | card ready in `tran`: to `ready`, or `transferring` for the retry; terminal error, to `failed` | foreground (inside the call) |
| `failed` | data path and DMA stopped | `init` error, second transfer failure, `PinRouteChanged` | `init`, `deinit` | foreground |

### Ownership

| Field | Written by | Read by | Guard |
| --- | --- | --- | --- |
| caller's block buffer | DMA borrows it during a direct transfer, caller otherwise | both | the call does not return while DMA runs |
| bounce block | DMA or foreground | both | same |
| `phase`, card data | foreground | foreground | none |

### Events × phases

| Event | `identifying` | `ready` | `transferring` | `settling` | Cleared |
| --- | --- | --- | --- | --- | --- |
| command sent with no response | CMD0 completes with zero payload | impossible | impossible | impossible | host, before the next command |
| response received | next step, after DAT0 release for CMD7 | impossible | data phase continues | CMD13: act on the card state; CMD12: wait for DAT0 release, then poll CMD13 | host, before the next command |
| command timeout | probe result for CMD8, and for the first CMD55; else error | impossible | go to `settling`, failed | CMD12: poll CMD13; CMD13: preserve the first error and poll through up to 3 consecutive misses, then `failed` | same |
| response CRC fail | ignored for R3 (ACMD41 has no CRC); else error | impossible | go to `settling`, failed | as a timeout | same |
| echoed command index mismatch | error | impossible | go to `settling`, failed | as a timeout | same |
| DAT0 low | wait before CMD0 or after CMD7 | n/a | n/a | wait after CMD12 | card releases DAT0 |
| data end | SCR and CMD6 reads also require the final CRC, DMA and a clean teardown | impossible | wait for the final CRC and DMA, and for DAT0 release on writes. Recheck faults at teardown before entering `settling` | ignored after teardown | host, before starting the data path |
| data or DMA fault | error, except recoverable CMD6 failures | impossible | stop DMA and data path, go to `settling`, failed | ignored | same |
| data end and an error flag both latched when polled | error wins | n/a | error wins | n/a | same |
| software deadline | proceed after a pre-CMD0 DAT0 timeout, otherwise error | n/a | go to `settling`, failed | `failed` | n/a |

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
| transfer clock | ≤ 25 MHz default, ≤ 50 MHz after CMD6 high speed | SD §4.3.10 | host chooses an attainable clock |
| read timeout | 100 ms per block | SD §4.6.2.1 | deadline |
| write timeout | 750 ms per block (SD recommends more than 500 ms for every card) | SD §4.6.2.2 | deadline |
| command timeout | 100 ms software ceiling | driver fallback | command wait, also bounded by its enclosing phase |
| pre-CMD0 DAT0 wait | up to 750 ms per reset | driver uses the write-settling ceiling to give programming time to finish (SD §4.3) | initialization and reinitialization |
| CMD7 selection | 750 ms total | SD §4.9.2 requires checking busy. The driver uses the write-settling ceiling. | R1b response and DAT0 wait |
| settling | 100 ms after a successful read, 750 ms after a write or for recovery and sync | driver budget based on SD §§4.6.2.1–2 | CMD12, its DAT0 wait and CMD13 share this fresh deadline |
| CMD0 and CMD6 switch settling | at least 8 clocks | SD §4.3.10.1 | before identification after CMD0 or raising the clock after CMD6 |
| trailing clock | at least 8 clocks | SD §4.4 | host shutdown, including reinitialization and error cleanup |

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
pub const dma_alignment: comptime_int = 4; // Power of two from 4 through 512.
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
pub fn stop_data(host: *Host, poll: ?sd.Poll) void;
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
  `data_status` may wait a bounded time to confirm a completion in the same sample.
  They preserve latched outcomes until the path stops. They report route changes and card-detect
  removal when available. `stop_command` releases the command path immediately, including after a route change.
- A command with no response completes with `.response = 0` after the command is sent.
- `command_status` returns a short response in bits 31:0 or R2 in SD register bit order
  (127:0). For every response that carries an echoed index (R1, R1b, R6, R7),
  validate it against the submitted command before reporting a CRC-valid response. Return
  `IoError` for a mismatch. Hosts can use `sd.Command.validate_response_index` with the
  captured header index.
  R2 and R3 have reserved header bits, and R3 may report a CRC flag with usable payload.
- For R1b, `command_status` reports the validated response frame. The driver stops the command
  path and polls `dat0_high` within the enclosing deadline before continuing. The same
  method samples DAT0 before CMD0. The host samples the routed line at a point where any
  R1b busy signal is valid and reports route changes and card-detect removal as errors.
- The driver calls `start_data` before `start_command` for reads and writes. The host starts
  sending a write only after a response. A response timeout leaves the write armed without
  sending data. An R1 error still fails the command, and the driver stops the data path before
  settling and retrying the chunk.
- `start_data` borrows its slice until `stop_data` returns. The slice starts on a
  `dma_alignment` boundary, and any bytes needed to round its end up to that alignment
  belong to the transfer for its duration. Block I/O uses 512-byte blocks, so the alignment
  must divide 512. The 8-byte SCR and 64-byte switch-status reads use the start of the
  512-byte bounce block, which owns the rest of those alignment units. The driver bounces
  buffers that fail its alignment check or `dma_capable`. Initialization returns
  `UnsupportedBuffer` when `dma_capable` rejects the bounce block itself.
- Report `data_end`,
  successful block CRC, DMA completion and faults from the same poll. CRC success must cover
  the final requested block. An earlier good block does not finish the transfer.
- `data_status` reports provisional completion. `finish_data` requires a fault-free completion
  sample for the current transfer. An early call returns `IoError` and leaves the data path active.
  After provisional completion, it stops DMA and the data path before the driver sends CMD12
  or CMD13. It checks for faults at teardown before the next start can clear flags. A late fault
  fails the chunk and uses the normal recovery path.
- `stop_data` aborts the data path, clears the FIFO and ends buffer access on an error.
  It is safe when idle, including after `finish_data`. It releases the path even after a
  route change. Any wait is bounded and calls `sd.Poll.run(poll)` on every turn. The card
  remains busy throughout teardown, so reentry from the hook returns `Busy`.
  Choose `max_blocks` and the hardware data timer together so the per-chunk budget fits.
  Keep the portable software deadline too.
