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
- Reads and writes both arm before the command. For a write, `command_status` enables the
  data path when it returns the validated response. Clearing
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

## Host implementation

The [portable SD design](sd-card.md) defines the protocol phases, host contract and
`BlockDevice` consumers.

- The host reports CMD0 complete on CMDSENT, checks the echoed index using RESPCMD
  and uses the hardware's 64-clock response timeout (RM §§28.6.5, 28.6.11).
- DTIMER counts SDIO_CK cycles and is 32 bits wide (RM §28.6.7).
- The FIFO holds 128 bytes, about 10 µs at 24 MHz and 4 bits (RM §28.2.1).
- `stop_data` stops the DMA and data paths in register writes and needs no wait.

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
  FAT volume. It creates the first free name of `SDTEST.BIN`, `SDTEST1.BIN` … `SDTEST9.BIN`
  exclusively, never opens an existing file for writing, and removes only the file it created.
- `-Draw_test=true` enables destructive testing of the last two sectors before mounting. Use only
  expendable media. The example attempts to restore and verify both sectors even after a test failure.
  It verifies the card CID if it has to reinitialize before restoring.
- `-Dexfat=true` enables exFAT, long file names and 64-bit LBAs. The default is FAT12/16/32.
  The build uses only the portable FatFs sources from STM32Cube's R0.16 patch 2 snapshot.
  zfat HEAD vendors R0.15b. FatFs is fetched only if the SD-alone target is selected.
- Ethernet starts first and the SD driver runs the network poll hook during each wait. This example
  reads and compares the first two sectors and reports SD compare errors alongside Ethernet statistics.
