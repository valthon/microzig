# ESP32-P4 SD card

Covers: port/espressif/esp/src/hal/sdmmc.zig, port/espressif/esp/src/hal/sdmmc/, port/espressif/esp/src/hal/cache.zig, port/espressif/esp/src/hal/ldo.zig, drivers/src/base/SD_Host.zig, drivers/src/storage/sd_card.zig, drivers/src/storage/sd_card_test.zig, examples/shared/, examples/espressif/esp/src/p4_sd_card.zig, examples/espressif/esp/src/p4_sd_ethernet.zig

Status: implemented and host-tested. The raw and FAT tests, and injected aborts with recovery, pass on
an ESP32-P4-Function-EV-Board v1.4 with a 4-bit SDHC card at 40 MHz; chip revision v3.x is built only. Depends on [ESP32-P4 bring-up](esp32-p4.md).

## Purpose

Implement `base.SD_Host` on the ESP32-P4 SD/MMC host, so that the portable `storage.SD_Card(Host)`,
`base.BlockDevice` and the FatFs example run unchanged on a second chip. Scope matches the CH32V307
driver: SD, SDHC and SDXC cards, 1-bit and 4-bit, default and high speed, 3.3 V signalling, DMA, polled
from one foreground context. eMMC, SDIO cards, 8-bit, UHS-I (1.8 V, SDR50/DDR50/SDR104), card detect,
write protect and slot 1 are out of scope; nothing below prevents adding them later.

The [portable SD design](sd-card.md) holds the protocol driver's phases, events, spec rules
and host tests. This doc adds the P4 host and the interface changes the P4 needs.

TRM is the ESP32-P4 TRM v1.0, chapter 59 (SDHOST); IDF is ESP-IDF v6.1.1; SD is the SD Physical Layer
Simplified Specification 3.01, as in the CH32V307 doc.

## The P4 host in one paragraph

The SD/MMC host at 0x50083000 has a command path, a data path with a 512-word FIFO and an internal DMA
(IDMAC) that walks a chain of 4-word descriptors (TRM §59.6–59.8). Two slots share one engine (TRM §59.2).
Slot 0 has fixed IO MUX pins, which the Function-EV-Board wires to its microSD socket; its IO bank is powered
by LDO VO4 ([esp32-p4.md](esp32-p4.md#ldo)). The register layout is the one IDF drives for the ESP32 and
ESP32-S3 (CTRL, CLKDIV, CLKENA, TMOUT, CTYPE, BLKSIZ, BYTCNT, CMDARG, CMD, RESP0–3, RINTSTS, STATUS, BMOD,
DBADDR, IDSTS), with P4 additions for clock edge selection (`soc/esp32p4/register/hw_ver3/soc/sdmmc_struct.h`).

## Mapping onto `SD_Host`

| `SD_Host` call | P4 host | Source |
| --- | --- | --- |
| `enable(max_hz)` | VO4 to 3300 mV and on; SD/MMC bus clock on (`HP_SYS_CLKRST.soc_clk_ctrl1.reg_sdmmc_sys_clk_en`) and a peripheral reset pulse (`LP_AON_CLKRST.hp_sdmmc_emac_rst_ctrl.rst_en_sdmmc`, a word shared with the EMAC reset, so written through `guarded_update`); slot-0 IO MUX functions for CLK, CMD, D0–D3 with pull-ups; PLL_F160M host clock and divider configured before the controller reset (the reset needs `sdhost_cclk_in`); controller, FIFO and DMA reset (`CTRL` reset bits, polled clear with a deadline); IDMAC on, descriptor base in `DBADDR`; all interrupts masked at the CPU (polled); `CTYPE` 1-bit; clock at ≤ 400 kHz; `CLKENA` with low-power gating off, so the clock runs continuously | IDF `sd_host_sdmmc.c`, `esp_hal_sd/esp32p4/include/hal/sdmmc_ll.h:159-182`; TRM §59.9.1 |
| `disable` | from `idle`: wait out eight clocks after the last end bit, stop the clock (`CLKENA` 0 plus a clock-update command, 1 ms CIU bound); from any phase: IDMAC off, the peripheral reset pulse (no wait), IO MUX pins back to inputs, gate the bus clock. It never runs the abort sequence, so it waits only from `idle` (eight clocks and the 1 ms CIU bound); a clock stop that times out carries on to the reset pulse, and `disable` always ends in `off`. VO4 is left on: other loads may share it. Safe after a failed `enable` and in `broken`. | SD §4.4; IDF `sdmmc_ll.h:177-182` |
| `now_us` | SYSTIMER microseconds | [esp32-p4.md](esp32-p4.md) |
| `idle_clocks(delay_us, clocks)` | the clock runs continuously, so wait `delay_us + ceil(clocks / f_card)`, with a microsecond of margin for timer quantization, polling the hook (the portable contract requires the clocks after the delay) | |
| `set_clock(max_hz)` | source PLL_F160M (IDF's default), divided in two stages: the host divider `h` (1 to 16, in `HP_SYS_CLKRST`) and the card divider `c` in `CLKDIV` (0 bypasses it; 1 to 255 divide by 2c), so the card clock is 160 MHz / h, or 160 MHz / (h × 2c). The host picks the highest rate ≤ `max_hz`; among settings that give that rate it prefers c 0, then the largest h (for 400 kHz, h × c = 200 and the largest h ≤ 16 dividing 200 is 10, which matches IDF's probing setting): the driver's 400 kHz, 25 MHz and 50 MHz requests give 400 kHz (h 10, c 20, IDF's probing setting), 22.86 MHz (h 7, c 0) and 40 MHz (h 4, c 0); stop and latch the card clock before changing its parent, latch the new divider, then enable and latch the card clock again, using the clock-update command (`CMD.update_clock_registers_only` + `start_cmd`), polled until the CIU takes each update | IDF `clk_tree_defs.h:757-766`, `sd_host_sdmmc.c:1013-1015, 1110-1160` (the two-stage formula is the comment at 1159-1161; the 400 kHz setting is 1153) |
| `set_bus_width` | `CTYPE` bit for slot 0 | |
| `start_command(cmd)` | wait for `CMD.start_cmd` clear (CIU took the last command) within 1 ms, else `Timeout`; write `CMDARG`; write `CMD` with the index, response expected/long, CRC check (not for R3), `use_hold_reg` 1, `send_init` on the first command after `enable`, and `data_expected`/`read_write` from the armed data phase (below). `stop_abort_cmd` 1 for CMD12 (IDF `sd_trans_sdmmc.c:197-199`) and for CMD0 (TRM §59.5: a card reset during a transfer needs it; Linux `dw_mci_prepare_command`), so the CIU ends any data transfer it still runs. `wait_prvdata_complete` 1 only for a command that carries data, so a status poll or a stop is never held behind a transfer (Linux `drivers/mmc/host/dw_mmc.c`, `dw_mci_prepare_command`; IDF sets it on every command but CMD12, CMD0 and CMD11, and blocks on it, which the poll hook forbids). Never `send_auto_stop`: the portable driver owns CMD12 | IDF `sd_trans_sdmmc.c:195-231`, `sd_host_sdmmc.c:959-1000` |
| `command_status` | `RINTSTS.CMD_DONE` → response from `RESP0` (short) or `RESP0..3` (R2, reordered to SD bit order 127:0); `RTO` → `.timeout`; `RCRC` → `.crc_fail`; `RE` (response error) → `IoError`; CRC-valid indexed responses are checked against `STATUS.RESPONSE_INDEX` | TRM §59.11 (RINTSTS); IDF `sd_trans_sdmmc.c:249-265` |
| `stop_command` | clear the command flags; the DW command path cannot be aborted and finishes on its own (response or `RTO`) | |
| `dat0_high` | `!STATUS.data_busy` | IDF `sd_trans_sdmmc.c:458` |
| `dma_capable(bytes)` | address in internal L2MEM, start 64-byte aligned; flash, PSRAM, the uncached alias and SPM are refused (the driver bounces) | [Cache](#cache-rules) |
| `start_data(data, block_bytes, timeout_us)` | arm: write back (TX) or write back and invalidate (RX) the buffer lines; build the descriptor chain; `BLKSIZ`, `BYTCNT`, `TMOUT` data field; clear stale data flags and `IDSTS`; record direction for the next `start_command` | TRM §59.8 |
| `data_status` | `DATA_OVER` (DTO) → `data_end` and `block_crc_ok` (no `DCRC`, and for writes no `EBE`); `IDSTS.RI`/`TI` → `dma_done`; faults from `DCRC`, `EBE`, `DRTO`, `SBE`, `FRUN`, `HLE` and `IDSTS` bus or descriptor errors | IDF `sd_trans_sdmmc.c:305-330, 412-420` |
| `finish_data` | require a fault-free completion sample; for a read, invalidate the buffer lines; stop IDMAC; sample faults again | |
| `stop_data` | if the transfer completed (`finish_data` succeeded, or `DATA_OVER` with IDMAC done and the data state machine idle): IDMAC stop, FIFO and DMA reset (polled clear under the abort-wait bound, with the hook). Otherwise abort, as in [Aborting a transfer](#aborting-a-transfer). On any wait timeout, turn IDMAC off and pulse the guarded SDMMC peripheral reset before entering `broken`, ending DMA access before returning. Then release the descriptor chain and invalidate a read buffer. Safe when idle | TRM §59.5, CTRL register; IDF `sd_trans_sdmmc.c:323` |

### Data fault map

| P4 flag | `DataStatus.Fault` | Meaning |
| --- | --- | --- |
| `DCRC` | `crc` | read data CRC error, or write CRC status negative |
| `HTO` | `underrun` (write) or `overrun` (read) | data starvation by the host: the card clock stopped because the FIFO ran empty on a write or full on a read and stayed so for the timeout (TRM §59.11, `TMOUT`); with IDMAC, the DMA stalled, which happens when the response that releases it failed (TRM §59.9.4) |
| `EBE` on a write | `crc` | no CRC status token from the card (IDF reports it as a timeout; for the driver both are a failed block) |
| `EBE` on a read | `crc` | end bit missing |
| `DRTO` | `timeout` | read data did not start within `TMOUT` |
| `SBE` | `start_bit` | start bit missing on a data line |
| `FRUN` | `overrun` (read) or `underrun` (write) | FIFO over- or underrun; with IDMAC it is a DMA bandwidth failure |
| `HLE` | `dma` | a command was written while the CIU was busy: a host bug, reported as a fault, in data and command phases alike |
| `IDSTS.FBE`, `DU`, `CES`, `AIS` | `dma` | bus error, descriptor unavailable, card error summary |

### Aborting a transfer

The protocol driver tears the data path down mid-transfer on a failed R1, a data fault, or its software
deadline, and then sends CMD12 itself if CMD13 shows the card in `data` or `rcv`
([ch32v307-sd-card.md](ch32v307-sd-card.md#invariants)). With change 1 below, a failed R1 on a write leaves
the CIU sending data (TRM §59.4.3.1), so `stop_data` must stop a live CIU transfer by itself:

The steps follow Linux `drivers/mmc/host/dw_mmc.c:dw_mci_reset` for a host with an internal DMA:

1. Stop IDMAC (`BMOD` DMA enable clear).
2. Set `CTRL.controller_reset`, `fifo_reset` and `dma_reset` together and poll all three clear (each is
   self-clearing, TRM CTRL register). The controller reset ends the CIU's command and data state machines
   without touching the card; the card is left in `data` or `rcv`.
3. Wait for `STATUS.dma_req` to clear, then reset the FIFO a second time and poll it clear ("when using DMA
   next we reset the fifo again", `dw_mci_reset`).
4. Re-initialise the IDMAC: `BMOD` software reset, polled clear, then `BMOD` as `enable` set it, `DBADDR`
   rewritten, `IDSTS` and `RINTSTS` cleared (Linux `dw_mci_idmac_init`).
5. Issue the clock-update command, because the reset clears the CIU's copy of the clock settings
   (`dw_mci_reset`: "After a CTRL reset we need to have CIU set clock registers").
6. Return. The driver's settling path then sends CMD12 (with `stop_abort_cmd`) to the card if it is still
   in `data` or `rcv`, polls CMD13, and retries the chunk.

This avoids the TRM's open-ended-write hazard (a card clock stopped by an empty FIFO must be restarted
before a stop command, §59.5): after step 2 no CIU transfer is running, so CMD12 is an ordinary command.

Each wait in steps 2–5 is bounded at 500 ms, Linux's bound (IDF allows 5 s,
`SD_HOST_SDMMC_RESET_TIMEOUT_US`, `esp_private/sd_host_private.h:49`). Every turn of these waits runs the
poll hook, which `stop_data` now receives ([interface change 4](#4-stop_data-takes-the-poll-hook)), so a
slow or broken controller never stalls the Ethernet ring that shares the foreground. A healthy controller
finishes them in a few card clocks. A wait that reaches its bound ends the abort at once: `stop_data`
turns IDMAC off, pulses the guarded SDMMC peripheral reset, then returns with the host in `broken` (Host phases). This ends DMA buffer access before the call returns; the reset has destroyed controller and clock configuration, so only `disable` may leave `broken`. Every path entering `broken` while a transfer may own a buffer applies this rule. There every call that would start or sample a command or
transfer returns `IoError` without touching the hardware, the stop calls are no-ops, `dat0_high` and the
time calls run, and `disable` resets the peripheral with the reset pulse instead of repeating the abort
(the entry-points table has each cell). The settling path's CMD13 polls fail on those `IoError`s, which ends the
chunk before its retry (`settle` returns the fault as an error), and the failure cleanup (`fail`) calls `disable`; a new `init` starts clean. The bench
measures the abort's duration and injects each abort cause (Evidence).

## Interface changes

Three changes to the portable driver and its contract, one documentation move. Each lists its consumers.

### 1. Arm the data phase before every data command

**Now:** `sd_card.zig:transfer_data` calls `start_data` before the command for reads and after the R1 for
writes. **Why it fails on the P4:** the P4 host learns that a command carries data only from the
`data_expected` and `read_write` bits of the `CMD` write that issues it, and starts sending write data two
clocks after the response, even if the response had an error (TRM §59.4.3.1). A write cannot be started
after the fact.

**Change:** the driver calls `start_data` before `start_command` for writes too. The host starts the
write data after a received response: the P4 in hardware, the CH32V307 by enabling its data path from
`command_status` when it returns `.response` for an armed write. `read_register` already arms first.

**Consequence:** the driver still checks R1 before waiting for data and still returns the R1 error, but the
host may already be sending the block when it does. `stop_data` then aborts the live transfer
([Aborting a transfer](#aborting-a-transfer)); a card that did not enter `rcv` ignored the bits, a card in
`rcv` gets CMD12 from the settling path, and the chunk is retried once as today. A response timeout sends
no data on either host (TRM §59.4.3.1). On the CH32V307 the same applies to its data path started from
`command_status`. The simulator's write model and the `transferring command errors recover from both sides
of acceptance` test change with it: the simulated host starts the write on any received response.

**Consumers:** `SD_Card` (`transfer_data`), the CH32V307 host (`command_status` starts the armed write),
the simulated host in `sd_card_test.zig`. The CH32V307 hardware run of the raw and FAT examples is repeated.

### 2. Host DMA alignment

**Now:** `Data` slices are `align(4)`, the driver's direct check is `ptr % 4`, and the bounce block is
`align(4)`. **Why it fails on the P4:** the CPU sees L2MEM through a write-back L1 data cache with 64-byte
lines and the DMA does not; a buffer that shares a line with other data can lose that data's write when the
line is invalidated (TRM §9.3.3.2; IDF requires cache-line-aligned address and size or a bounce buffer,
`esp_driver_sdmmc/src/sd_trans_sdmmc.c:535-581`).

**Change:** `Host.dma_alignment: comptime_int`, a power of two from 4 through 512, so it divides the block size (CH32V307 4, P4 64). The driver's direct
path requires `ptr % Host.dma_alignment == 0`; the bounce block is `align(Host.dma_alignment)` and
`block_size` long. Contract: every slice the driver passes to `start_data` starts on `dma_alignment`, and
the bytes from its start up to the next multiple of `dma_alignment` past its end belong to that transfer for
its duration. Block transfers are 512-byte multiples; the 8-byte SCR and 64-byte switch-status reads use the
start of the bounce block, whose lines the driver owns.

The bounce block itself must be reachable: `init` returns `UnsupportedBuffer` unless
`host.dma_capable(&bounce)` holds, so an `SD_Card` placed in PSRAM or SPM fails at `init` instead of
corrupting a transfer.

**Consumers:** `SD_Card` (direct check, bounce, `init`), both hosts (declare the constant), the simulated
host (declares 4, and a second instance with 64 so the host tests cover the bounce decision at both values).

### 3. The portable contract gets its own doc

`SD_Host.zig` and [base-interfaces.md](base-interfaces.md) point to [ch32v307-sd-card.md](ch32v307-sd-card.md)
for the host contract and the `BlockDevice` consumer trace. Both move to a portable `docs/design/sd-card.md` with the phase, event and
spec-rule tables of the protocol driver; the CH32V307 doc keeps its pin routing, DMA2, CMDSENT,
`RESPCMD`, `DTIMER` and the 64- and 18-clock completion guards, which are that host's way of meeting the
contract. The P4 host is expected to meet "completion confirmed in the same sample" without a guard window, if
`DATA_OVER` is raised only after the write CRC status token and the last read CRC. The TRM does not say
so; this is a hypothesis until the bench check in Evidence, and if it fails the P4 host adds its own guard
like the CH32V307's.

### 4. `stop_data` takes the poll hook

**Now:** `pub fn stop_data(host: *Host) void`, with no hook (ch32v307-sd-card.md). The CH32V307 stops its
DMA channel and data path in a few register writes, so it never needed one. **Why it fails on the P4:** an
abort waits on the controller, FIFO and IDMAC resets ([Aborting a transfer](#aborting-a-transfer)), each
bounded at 500 ms. Without the hook a controller that is slow to reset holds the only foreground context
far past the 3.9 ms the Ethernet RX ring lasts ([esp32-p4-ethernet.md](esp32-p4-ethernet.md#timing-budget)).

**Change:** `pub fn stop_data(host: *Host, poll: ?sd.Poll) void`. The host runs the hook on every turn of
any wait inside `stop_data`, as `idle_clocks` already does; the hook's rules are unchanged (it may poll the
network, and a call into the card from it returns `Busy`). `SD_Card` passes its own `poll` at both call
sites. The contract's "Stop methods release their path immediately" becomes "Stop methods release their
path within bounded waits that run the hook on every turn"; `stop_command` keeps no wait.

**Consumers:** `SD_Card` (`read_register`, `transfer_data`: the deferred `stop_data` calls), the CH32V307
host (`sdio.zig`: takes the argument and ignores it, since it does not wait; its own internal call from
`disable` passes `null`), the simulated host in `sd_card_test.zig` (its default instance ignores the hook;
a second instance whose `stop_data` waits a set number of turns runs it, and a test checks that the hook
ran on each turn and that a call into the card from it returns `Busy`; its own `stop_data` call from
`finish_data` and the test's direct `sim.stop_data()` pass `null`). The portable contract in
`sd-card.md` (change 3) states the new signature and the wording above.

### Not changed

| Item | Why it holds on the P4 |
| --- | --- |
| `max_blocks` = 160 | 160 × 512 = 80 KiB, 20 descriptors of 4096 bytes (IDF's chunk, `SDMMC_DMA_MAX_BUF_LEN`; `BS1` holds up to 8191) |
| software deadline per chunk | the P4 data timer (`TMOUT` bits 31:8, 24 bits of card clocks) covers read latency only; write busy has no hardware timeout, so the portable deadline is the bound, as the contract already says |
| `Poll` hook, `Busy` on reentry | unchanged in meaning; `stop_data` now receives it (change 4). The P4 host waits without it only on the 1 ms CIU bound and, in `disable` from `idle`, eight card clocks (20 µs at 400 kHz); `disable` never runs the abort ([Timing budget](#timing-budget)) |
| `PinRouteChanged`, `CardRemoved` | the P4 returns neither (no route sharing; no card detect wired) |
| R3 CRC rule | `check_response_crc` off for ACMD41, as the contract says R3 has no CRC |

## Cache rules

- The IDMAC descriptors (20 × 16 bytes) live in a driver-owned, 64-byte-aligned array that the CPU writes
  only through the uncached alias ([esp32-p4.md](esp32-p4.md#cache)); `DBADDR` gets the cached address,
  which the DMA reaches directly.
- TX (write): write back the buffer before the command. The buffer is `const` to the driver and the CPU
  does not write it during the transfer.
- RX (read): write back and invalidate before arming, so no dirty line is evicted over DMA data; invalidate
  again in `finish_data` and `stop_data`, so the CPU does not read lines it speculatively loaded meanwhile.
- `dma_capable` refuses any slice the rules cannot serve; the driver then bounces.

## Design tables

The protocol driver's phases, ownership, events and entry points are unchanged
([ch32v307-sd-card.md](sd-card.md#design-tables)), with change 1 applied: in `transferring`, a write
is armed before its command. This section lists only the host's own state.

### Host phases

| Phase | Hardware doing | Entered by | Left by | Owner |
| --- | --- | --- | --- | --- |
| `off` | clock gated, pins inputs | reset, `disable` | `enable` | foreground |
| `idle` | card clock running, no command | `enable`, end of a command without data, `stop_data` (a release from `armed` or from a completed `data`, or a successful abort) | `start_command`, `start_data`, `set_clock` | foreground |
| `armed` | descriptors built, IDMAC on, no data moving | `start_data`; a data command's `RTO` | `start_command` (data command), `stop_data` | foreground |
| `command` | CIU sending a command, waiting for its response | `start_command` | sampled by `command_status`, then `stop_command`: a command without data to `idle`; a data command with any received response to `data` (the host starts the data phase even after a response error, TRM §59.4.3.1); a data command's `RTO` to `armed`, since no data moves, where `stop_data` releases the chain | hardware, sampled by foreground |
| `data` | data path and IDMAC moving blocks | a data command's response (hardware) | `stop_data` only, to `idle` (a release when `finish_data` succeeded, or `DATA_OVER` with IDMAC done and the data state machine idle, otherwise an abort) or to `broken`; `DATA_OVER` and faults are sampled, not exits | hardware, sampled by foreground |
| `clock_update` | CIU applying `CLKDIV`/`CLKENA` | `set_clock`, `enable`, `disable` | CIU takes the update command | hardware, polled with a deadline |
| `broken` | controller configuration lost after a bounded wait; IDMAC off and peripheral reset pulsed before returning if a transfer may own a buffer | a bounded wait in `stop_data`, `enable` or `set_clock` timing out, or a clock-update hardware error | `disable` (reset pulse) | foreground |

### Ownership

| Field | Written by | Read by | Guard |
| --- | --- | --- | --- |
| IDMAC descriptors | foreground while not `armed`/`data`; DMA while `OWN` | both | `OWN`, and the call does not return while DMA runs |
| caller buffer or bounce block | DMA in `data`; caller otherwise | both | cache rules above; the call holds it |
| `RINTSTS`, `IDSTS` | hardware sets; foreground write-1-to-clear | foreground | raw writes of the bits handled, never read-modify-write |
| armed direction, slot state | foreground | foreground | none |

### Events × host phases

| Event | `idle` | `armed` | `command` | `data` | Cleared |
| --- | --- | --- | --- | --- | --- |
| `CMD_DONE` | stale: cleared by the next start | stale | response ready | n/a | `start_command`, before `CMD` write |
| `RTO`, `RCRC`, `RE` | stale | stale | reported by `command_status` | n/a | same |
| `DATA_OVER` | stale | stale | possible for a fast read: kept for `data_status` | completion candidate | `start_data`, before arming |
| data faults (table above) | stale | stale | kept for `data_status` | reported, error wins over completion | same |
| `IDSTS.RI`/`TI` | stale | stale | kept | `dma_done` | same |
| `IDSTS` bus or descriptor errors | stale | reported at `start_command` | kept | fault | same |
| `HLE` | host bug: next status call reports it (`IoError` from `command_status`, `dma` from `data_status`) | same | same | same | by the next start |

### Host entry points × phases

The protocol driver calls these in a fixed order; a cell marked "contract violation" cannot happen from
`SD_Card` and returns `IoError` without touching the hardware, so a bad caller cannot raise `HLE`.

| Call | `off` | `idle` | `armed` | `command` | `data` | `clock_update` | `broken` |
| --- | --- | --- | --- | --- | --- | --- | --- |
| `enable` | run | contract violation | contract violation | contract violation | contract violation | n/a (inside a call) | contract violation |
| `disable` | no-op | clock stop, then reset pulse | reset pulse (no clock stop) | reset pulse (no clock stop) | reset pulse (no clock stop) | n/a (inside a call) | reset pulse (no clock stop) |
| `set_clock`, `set_bus_width` | contract violation | run | contract violation | contract violation | contract violation | n/a (inside `set_clock`) | `IoError` |
| `start_data` | contract violation | run | contract violation | contract violation | contract violation | n/a | `IoError` |
| `start_command` | contract violation | run (no data) | run (data command) | contract violation | run only for CMD12 or CMD13 (status or stop, §59.5) | n/a | `IoError` |
| `command_status`, `stop_command` | contract violation | stale sample | stale sample | run | run (CMD12/CMD13 issued in `data`) | n/a | `IoError` from `command_status`; `stop_command` no-op |
| `data_status`, `finish_data` | contract violation | run (reports nothing) | run (pending) | run | run | n/a | `IoError` |
| `stop_data` | no-op | no-op | release the chain | abort | release if the transfer completed, else abort | n/a | no-op |
| `dat0_high`, `now_us`, `idle_clocks`, `dma_capable` | run | run | run | run | run | n/a | run (`dat0_high` reads the pin through `STATUS`, `idle_clocks` waits on `now_us`) |

In `broken` no event is acted on: the hardware state is unknown until `disable` resets the peripheral.

### Timing budget

| Quantity | Value | Source | Used in |
| --- | --- | --- | --- |
| identification clock | 400 kHz | IDF `sd_protocol_types.h:199-206`; SD default-mode timing | `enable` |
| default speed | 22.86 MHz (PLL_F160M / 7, the highest ≤ the driver's 25 MHz); IDF uses 20 MHz | SD §4.3.10; IDF `SDMMC_FREQ_DEFAULT` | after identification |
| high speed | 40 MHz (PLL_F160M / 4, the highest ≤ 50 MHz) | IDF `SDMMC_FREQ_HIGHSPEED`; SD §4.3.10 | after CMD6 |
| parent clock propagation | 10 µs plus 1 µs timer margin | IDF `sd_host_set_clk_div` | after programming the host divider, before reset or CIU update |
| response timeout | 255 card clocks (`TMOUT` bits 7:0) | IDF `sd_host_sdmmc.c:638`; SD NCR ≤ 64 clocks | command path |
| read data timeout | 100 ms in card clocks, capped at 2^24 − 1 | SD §4.6.2.1; `TMOUT` bits 31:8 | `start_data` |
| CIU accept wait | 1 ms, then `Timeout`: the CIU takes a command within a few card clocks when no `wait_prvdata_complete` hold applies, and the host only sets that bit on data commands, which the driver issues with the card in `tran`; 1 ms stays well under the 3.9 ms Ethernet ring that the poll hook protects | this table; IDF bounds it at 1 s (`esp_private/sd_host_private.h:48`) but may block | the waits that run without the hook: `start_command`, the clock update in `enable`, `set_clock` and `disable` (from `idle`), and the `CTRL` reset in `enable` (just after the peripheral reset pulse, so nothing is in flight). A timed-out reset or clock update in `enable` or `set_clock` leaves the host in `broken`; one in `disable` carries on to the reset pulse and ends in `off`; a timed-out `start_command` returns `Timeout` |
| abort waits | 500 ms each (Linux's bound), running the poll hook on every turn; a timeout turns IDMAC off and pulses the guarded peripheral reset before ending the abort in `broken`, releasing the buffer | Linux `dw_mci_reset`; [Aborting a transfer](#aborting-a-transfer) | `stop_data`: abort steps 2–5, its clock-update command included, and the FIFO and DMA reset of a release |
| FIFO | 512 words; at 40 MHz 4-bit, 2 KiB lasts 102 µs | TRM §59.6 | IDMAC keeps it; `FRUN` is a fault, never silent |

The protocol driver's timings (power-up, ACMD41, read 100 ms and write 750 ms per block, settling) are
unchanged.

## Prior art

- `port/wch/ch32v/src/hals/sdio.zig` and [ch32v307-sd-card.md](ch32v307-sd-card.md): the first host; the
  contract and the tests this host must pass.
- IDF v6.1.1 `esp_driver_sdmmc` (`sd_host_sdmmc.c`, `sd_trans_sdmmc.c`) and `esp_hal_sd/esp32p4/include/hal/sdmmc_ll.h`:
  register sequences, command flags, error classification, cache handling. MicroZig polls, never uses
  `send_auto_stop` (the portable driver owns CMD12), and bounds every wait.
- Zephyr `drivers/sdhc/sdhc_esp32.c` (P4 paths at lines 25-45 and 1020-1035) and esp-hal
  `esp-hal/src/sdmmc/esp32p4.rs` (partial, no UHS): cross-checks for the slot-0 pins, the LDO and clocking.

## Shared patterns

- [ESP32-P4 bring-up](esp32-p4.md): cache API, LDO, board pins.
- [Portable SD card](sd-card.md): the protocol driver and its tables.
- [Base driver interfaces](base-interfaces.md): handle lifetime and buffer borrowing.

## Examples

The CH32V307 FAT example's application code (`fat_disk.zig` and the test sequence) moves to
`examples/shared/` and both chips build it: the P4 example differs only in how it constructs the host. A
combined `p4_sd_ethernet.zig` example runs TCP echo on port 7 while continuously comparing reads of
blocks 0–1 against an initial baseline. It shares `examples/shared/sd_ethernet.zig` with the CH32V307,
never writes to the card, and reports `SD compares N, errors M` every five seconds. The SD poll hook
services the network during command, data, busy and abort waits; it never reenters the card.
All three P4 SD/Ethernet examples use `board.console` (UART0 on v1.4, USB Serial/JTAG on v1.5).

## Evidence

- Host tests: changes 1, 2 and 4 in `drivers/` (simulator), descriptor-chain and divider arithmetic in
  `port/espressif/esp` (including the tie-break in `set_clock`), and the `broken` phase: every entry point's
  result from the table, and `disable` from it without an abort.
- On the Function-EV-Board: identify, raw write and read-back of the last sectors, FAT create-sync-compare,
  multi-block transfers at 22.86 and 40 MHz, a caller buffer at a non-64-byte offset (bounce path), card pulled
  and reinserted (failure then re-`init`), and the shared SD-plus-Ethernet example under TCP echo load.
- The CH32V307 examples rerun on the YD board after change 1.
- Write completion: after `DATA_OVER` on a multi-block write, `STATUS.data_busy` and the data state
  machine are sampled to show whether the host reports completion after the CRC status (the guard-window
  hypothesis above).
- Aborts: each cause is injected once on a multi-block write and a multi-block read: a write armed against
  a card that answers with an R1 error (issued by the self-test through the host directly, CMD24 past the
  card's capacity, since `SD_Card` rejects that address before any bus traffic), a deadline forced mid-transfer, and a
  card pulled mid-transfer. Each ends with the chunk retried or `failed`, never a hung CIU.

## Open questions

- TRM §59.1 says SD/MMC signals connect only through the GPIO matrix with DDR50 as the maximum; IDF and
  DS §4.2.2.14 give slot 0 fixed IO MUX pins. The design follows IDF and the board; the bench confirms.
- Electrical timing and write completion after the final CRC token still need the board checks above.

## Implementation details

`STATUS.RESPONSE_INDEX` (TRM §59.11, bits 16:11; IDF v6.1.1
`soc/esp32p4/register/hw_ver3/soc/sdmmc_struct.h`) exposes the previous response index.
The implementation checks it for R1/R1b/R6/R7, closing the design's earlier evidence gap without relying
on undocumented `RE` behavior. R2/R3 retain their reserved-header exception.

The parent divider is configured before the initial controller reset, whose self-clear needs the host
clock (TRM §59.11, CTRL). A parent divider change gets the IDF `sd_host_set_clk_div` 10 µs propagation
interval, padded by one microsecond for timer quantization. The clock-update, reset and abort waits
keep the bounds in the timing table. The `CTRL` DMA-enable bits 5 and 25 are missing from the vendor SVD;
they are written through its generated Mmio register using the IDF `sdmmc_ll_enable_dma` masks.

A clock-update hardware lock error also enters `broken`: the host cannot prove which clock settings
the CIU accepted. It uses the same IDMAC-off and guarded-reset path as a timeout.

The shared FAT workload retains the CH32V307 FatFs revision
`620520d23f72b49503f7cd030a14197a3598a36a` and its configuration to preserve that example's behavior.
ESP-IDF v6.1.1 is the reference release used for this implementation.

Verified locally: all 11 simulated host/logic tests, the ESP port host suite, and `p4_sd_card`
ReleaseSmall builds for v1/v3 with `-Draw_test=false` and `-Draw_test=true`. The shared workload also
builds for CH32V307. Both applications expose `-Dexfat=true` with the same FatFs configuration.

The CH32V307 FAT images build with both raw-test and USB-console options in all four combinations,
on the base and after the move. Loaded bytes differ (the extracted workload changes compiler layout);
with both options enabled, `.data` remains 560 bytes and `.bss` 10268 bytes on both builds. The shared
FAT and raw-test algorithms, adapter callbacks and FatFs configuration are retained.

The shared FAT test exclusively creates the first free name in `SDTEST.BIN`,
`SDTEST1.BIN` through `SDTEST9.BIN`. Existing files are never opened for writes
or removed. Exhaustion fails without cleanup; cleanup after successful creation
removes only that run's file, including on a workload failure. Interrupted runs
can leave files behind without blocking the next run until all ten names are occupied.
`-Draw_test=true` stays an opt-in destructive test: it overwrites the last two
sectors and restores them, so an interruption between write and restore loses
their contents. Use it only on expendable media.
