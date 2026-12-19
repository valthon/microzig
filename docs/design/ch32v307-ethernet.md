# CH32V307 Ethernet

Covers: port/wch/ch32v/build.zig, port/wch/ch32v/patches/ch32v307.zon, port/wch/ch32v/src/hals/ch32v30x.zig, port/wch/ch32v/src/hals/clocks.zig, port/wch/ch32v/src/hals/pllmul.zig, port/wch/ch32v/src/hals/time.zig, port/wch/ch32v/src/hals/eth.zig, port/wch/ch32v/src/hals/eth/, port/wch/ch32v/src/boards/YD_CH32V307VCT6.zig, examples/wch/ch32v/

Status: implemented with host tests and firmware build coverage, and run on the YD-CH32V307VCT6.

## Purpose

Drive the CH32V307's Ethernet MAC with its built-in 10BASE-T PHY as a `Link` for the network
module, so the CH32V307 gets lwIP's TCP, UDP and DHCP. External PHYs (MII, RMII, RGMII), PTP and
wake-on-LAN are out of scope. Sharing pins with the SD card is in
[CH32V307 SD card](ch32v307-sd-card.md).

RM is the WCH CH32F/V20x_V30x_V31x Reference Manual V2.5, EVT is `openwch/ch32v307`.

## Code map

- `port/wch/ch32v/src/hals/eth.zig:Ethernet`: clocks, PHY, MAC, descriptor rings, `link()`.
- `port/wch/ch32v/src/hals/eth/link_machine.zig`: the link and polarity decisions as a pure
  function of time and PHY registers, tested on the host.
- `port/wch/ch32v/src/hals/eth/ring.zig`: descriptor encoding and ring indices, tested on the host.
- `port/wch/ch32v/src/boards/YD_CH32V307VCT6.zig`: the board, with its LINK and ACT LEDs (PC0, PC1, low is on).
- `port/wch/ch32v/src/hals/eth/checksum.zig`: CH32 TX insertion policy. The parser and RX verification live in `drivers/src/net/frame_checksum.zig`.
- `port/wch/ch32v/patches/ch32v307.zon`: the chip ID and factory address words.
- `examples/wch/ch32v/src/net/ethernet_echo.zig`: DHCP, one TCP echo session at a time on port 7
  (a new connection replaces the current one),
  USART1 logging at 115200 baud (PA9/PA10), and LINK and ACT LEDs. A free-running SysTick clock
  supplies the driver, USART logger and lwIP with milliseconds. The example masks CPU interrupts.
  The logger queues complete lines and sends at most eight ready bytes between network polls.
  It counts and drops lines when the queue fills.
  IPv4 and IPv6 reassembly can each keep three of the twelve pool buffers. The example disables
  out-of-order TCP queuing so six buffers remain outside the reassembly budget for RX and TX.
- `examples/wch/ch32v/src/sd_ethernet.zig`: reuses the TCP echo and polls the same network interface
  while the SD driver waits. SD read-back comparisons and failures share the console with Ethernet stats.
- `examples/wch/ch32v/src/net/usb_console.zig`: optional USB CDC logging for both examples.
  With `-Dusb_console=true`, the poll hook services USB while SD is busy.

## Invariants

- One foreground context calls every function, as [Network and lwIP](network.md) requires. The
  driver uses no interrupt. It polls descriptors and `DMASR`.
- Each network poll consumes at most four RX descriptors, including dropped frames. The final
  delivered frame in a full batch sets `next_packet_available = false`, giving the foreground time
  for the UART and LEDs even if DMA has already filled another descriptor.
- A descriptor belongs to the DMA while OWN is set (RM Tables 27-12, 27-17). Software writes the other
  words first and OWN last, with RISC-V fences for compiler and bus ordering. Software acquires
  the buffer only after seeing OWN clear.
- Descriptors and buffers are driver-owned, aligned (16 bytes for descriptors, RM §27.1.8.4.4; 4 for buffers) and stationary from `init` to `deinit`.
  `recv` and `send` copy, so no caller buffer is borrowed past a return.
- One frame uses one descriptor (RM §27.1.6.4.1). The delivered length is RDES0 `FL` minus the 4 CRC bytes.
  A frame returned by DMA that spans descriptors, has ES, has a checksum error (FT set and
  IPHCE or PCE set, RM Table 27-18), or does not fit the caller's buffer is dropped and counted.
- `DMASR` is cleared with raw writes of the flags just handled; a read-modify-write would clear all of them.
- `init` returns `PinsInUse` if SDIO owns PC8/PC9 (`SDIOEN` set and `ETHMACEN` clear, RM Table 10-44).
  Otherwise it enables `ETHMACEN`, `ETHMACTXEN` and `ETHMACRXEN`. The link-change interrupt is enabled in `DMAIER`
  so that `PLS` latches, and stays disabled in the interrupt controller.
- `MACCR.PR` is set, connecting the PHY's 50 ohm resistors. Pair and polarity "automatic" is the value EVT
  writes (`PHY_PN_SWITCH_AUTO`), which the RM calls reserved.
- HCLK is at least 50 MHz (RM §27.1) and HSE is running; otherwise `init` returns `UnsupportedClock`.
- The MAC accepts its own address, broadcast and all multicast (`MACFFR.PAM`), which IPv6 and IGMP need.
- `deinit` leaves `ETHMACEN` set, because it also routes SDIO data pins.
- PLL3 belongs to this driver and must be exactly 60 MHz (RM §27.1.4.5.1). PREDIV2 also feeds PLL2,
  so `init` fails if PLL2 or PLL3 is already on. An HSE that cannot make 60 MHz returns `UnsupportedClock`.
- `clocks.zig` encodes and decodes `PLLMUL` with the D8C table on the V305 and V307 (RM §3.4, `RCC_CFGR0`).
  With an 8 MHz HSE, code 0 gives 144 MHz and code 10 gives the YD board's 96 MHz. Code 15
  is x16 on D8C. The tables represent x6.5 exactly. A board that declares its crystal frequency
  must pass the same `hse_frequency` to `clocks.init`. Firmware with no board declaration passes its own.
  `clocks.init` records that frequency for clock readback and the Ethernet PLL. Until then, both
  use the board's declaration or 8 MHz.
- All bit updates to `RCC` and `EXTEN` registers happen in the foreground.

### Checksums

The Ethernet netif delegates IPv4 header and TCP generation and verification to the link.
lwIP continues to generate and verify UDP and ICMP in software. Other netifs retain all
software checks by default.

On TX, TDES0 `CIC` is full insertion (11) for unfragmented IPv4 TCP, IPv4 header only (01)
for other IPv4 frames, and none (00) otherwise. `DMAOMR.TSF` is set before enabling TX
(RM §27.1.8.4.7). The driver fills the TCP checksum in its own copy of an IPv6 frame because
the RM does not specify IPv6 insertion and the lwIP TCP generation flag applies to both IP
versions. lwIP sends these IPv6 TCP segments without extension headers.

On RX, `MACCR.IPCO` enables the IPv4 header and transport checks, with `DMAOMR.DTCEFD`
and `FEF` clear. For the descriptor use the FT-first ordering in RM Table 27-18. FT set
with both error bits clear reports checked and good. With FT set, either error bit
rejects the frame. With FT clear, the driver verifies the IPv4 header in software and
uses the same software TCP checksum routine to verify a whole TCP segment for either
IP version. `stats.rx_software_tcp` counts each TCP fallback attempt, including failed
verification. Fragmented TCP and TCP behind IPv6 extension headers are dropped even
if the descriptor reports checked and good. A later IPv6 fragment that points to an
extension header is also dropped because its transport cannot be determined.

## Design tables

### Phases

| Phase | Hardware doing | Entered by | Left by | Owner of the transition |
| --- | --- | --- | --- | --- |
| `off` | nothing | reset, failed `init`, `deinit` | `init` | foreground |
| `negotiating` | PHY on, MAC and DMA stopped | `init`, end of `cooldown` | [link machine](#link-machine): link, to `up`; incomplete link with a partner page, to `cooldown`; PHY reset without a partner page stays in `negotiating` | foreground, in `recv` |
| `up` | MAC and DMA running | `negotiating`, `recovering` | link lost, to `cooldown`; a fault, to `recovering` | foreground, in `recv` |
| `cooldown` | stop the MAC and DMA, then hold the PHY off (`EXTEND_CTR.ETH10M` = 0) | `up`, `negotiating` | 500 ms, to `negotiating` with a PHY reset | foreground, in `recv` |
| `recovering` | the steps below | `up` | restarted, to `up`; second reset timeout, to `cooldown` | foreground, in `recv` |

The hardware never changes the phase by itself. Each `recv` checks the current step once.
SMI transfers issue a command on one step and check completion on later polls. `init` waits
for PLL3 lock and `deinit` waits for the stopped transmitter, both with deadlines; `deinit`
then resets the MAC on AHB to end all remaining DMA accesses.

Stopping the MAC (leaving `up`, or `deinit`): clear `DMAOMR.ST`, wait up to 500 ms for the transmitter to stop,
clear `SR`, then `MACCR.TE` and `RE`, then set `FTF`. A timeout continues with the next step, because the
DMA reset that precedes every start ends any remaining activity. Only `deinit` and `cooldown` turn off the PHY, and last.

`recovering`, after EVT `ReInitMACReg`: stop the transmitter as above; swap the PHY's pairs so that nothing
arrives; start the DMA software reset; when it completes, rebuild both rings and write every MAC, filter, DMA
and MMC register again from the configuration; start; swap the pairs back. The phase is then `up`, where the link is not
judged for 250 ms. If the reset is not complete in 100 ms, pulse `ETHMACRST` and try once more; after that, go to
`cooldown`.

### Ownership

| Field | Written by | Read by | Guard |
| --- | --- | --- | --- |
| RX/TX descriptor words | DMA while OWN, else foreground | both | OWN |
| frame buffers | DMA while OWN, else foreground | both | OWN |
| `phase`, ring indices, link machine, counters | foreground | foreground | none |
| `DMASR` flags | hardware sets, foreground writes 1 to clear | foreground | none (write-1-to-clear) |
| `DMAMFBOCR` | hardware, cleared by reading | foreground | read only in `recv` |
| `AHBPCENR.ETHMACEN` | Ethernet or SD `init` (set only) | SD driver | foreground only |

### Events × phases

| Event | `off` | `negotiating` | `up` | `cooldown` | `recovering` | Cleared |
| --- | --- | --- | --- | --- | --- | --- |
| RX descriptor returned | impossible | impossible (DMA stopped) | `recv` delivers or drops, sets OWN, writes `DMARPDR` | discarded | discarded by ring rebuild | setting OWN |
| TX descriptor returned | impossible | impossible | slot free for `send` | ring rebuilt on `up` | ring rebuilt | by `send` reusing it |
| TX buffer unavailable (`TBUS`), the normal idle state | impossible | impossible | `send` sets OWN, clears `TBUS`, writes `DMATPDR` | ignored | ignored | by `send`, before `DMATPDR` |
| RX buffer unavailable (`RBUS`) | impossible | impossible | revision 1x: go to `recovering`; else clear, and write `DMARPDR` after freeing a descriptor | ignored | ignored | before writing `DMARPDR` |
| RX or TX stopped (`RPSS`, `TPSS`), bus error (`FBES`), TX underflow (`TUS`), jabber (`TJTS`) | impossible | ignored (expected after a stop) | go to `recovering` | ignored | ignored | before every start |
| oldest TX descriptor owned by the DMA for 1 s from queueing | impossible | impossible | go to `recovering` | n/a | n/a | by the ring rebuild |
| RX FIFO overflow (`DMAMFBOCR` & `0x1FFE0000`) on revision 2x | impossible | ignored | go to `recovering`; frames missed for want of a descriptor (low half) only count | ignored | ignored | by the read; read once before `up` |
| PHY link change (`PLS`) | impossible | start a new PHY sample. A stale sample cannot start the MAC | same, but not within 250 ms of `recovering` | ignored (PHY off) | ignored | before reading the PHY |
| link change latched while `recv` handles a frame | n/a | n/a | frame is returned first with link `up`; subsequent calls read the PHY and report the change | n/a | n/a | by that `recv` |

A fault counts once in `stats`, so a test can require that none occurred.

### Link machine

`negotiating` runs one step every 50 ms, or at once when the partner's base page first appears. "Partner" means
the low five bits of ANLPAR are nonzero. In this phase every change of pair or of P/N
restarts negotiation; the changes made at link-up, after `up` and in `recovering` only write the PHY register.

| State | Partner seen | Partner not seen |
| --- | --- | --- |
| `pair_unknown` (after a PHY reset; pair and polarity automatic) | swap the pair, to `pair_check` | 5 s: reset the PHY |
| `pair_check` (steps 50 to 149 ms apart, random) | set polarity P, to `polarity` | swap the pair; after 8 steps, automatic, to `pair_unknown` |
| `polarity` P | to `settling` | after 5 steps, set polarity N |
| `polarity` N | to `settling` | after 16 steps, automatic, to `pair_unknown` |
| `settling` | after 6 steps without negotiation complete, flip the polarity | after 16 steps, automatic, to `pair_unknown` |

Link up is judged from BMSR on `PLS` and at every step. Reading the partner page and
writing polarity can span multiple polls. Clear `PLS` before the BMSR read that services it.
Check it again just before starting the MAC. If another change latched, read BMSR again and keep the
link down until the new sample is confirmed.

| BMSR link | ANLPAR | Negotiation complete | Action |
| --- | --- | --- | --- |
| up | nonzero | yes | to `up`; full duplex if the partner offers 10BASE-T full duplex (ANLPAR bit 6) or the selector is not 00001, else half |
| up | nonzero | no | to `cooldown` |
| up | zero | yes | to `up`, half duplex; revision 2x sets the remembered polarity (P first) |
| up | zero | no | reset the PHY |
| down, was up | any | any | to `cooldown`; revision 2x, up for less than 100 ms with ANLPAR zero: remember the other polarity |

After `up`, polarity is checked every 100 ms: the filter is open (`RA`, `PM`) until the MAC counts one good unicast
frame, which ends the check. Three CRC errors with no good frame flip the polarity and reset the counters.
The driver itself drops unicast frames for other addresses at all times, because frames received while the filter was
open can still be queued when it closes.

### Entry points × phases

| Call | `off` | `negotiating` | `up` | `cooldown` | `recovering` |
| --- | --- | --- | --- | --- | --- |
| `init` | run, or `PinsInUse` if SDIO holds PC8/PC9 | `AlreadyInitialized` | `AlreadyInitialized` | `AlreadyInitialized` | `AlreadyInitialized` |
| `deinit` | no-op | run | run | run | run |
| `recv` | `InternalError` | step link, no frame, link down | step link, return a frame or none, link up | step link, no frame, link down | run a step, no frame, link up |
| `send` | `InternalError` | `LinkDown` | run; `OutOfMemory` if the TX ring is full or frame is outside 14–1514 bytes; `InternalError` for malformed IP | `LinkDown` | `OutOfMemory` |
| `stats` | run | run | run | run | run |

`recovering` reports the link as up, so lwIP treats it as loss rather than restarting DHCP.

### Timing budget

| Quantity | Value | Source | Used in |
| --- | --- | --- | --- |
| PHY clock | 60 MHz from PLL3 | RM §27.1.4.5.1 | `init` |
| PLL3 lock and DMA/PHY reset limit | 100 ms each | EVT `eth_driver_10M.c` (`ETH_SetClock`, `ReInitMACReg`) and the same limit for the PHY reset | `init`, `recovering` |
| SMI transfer limit | 2 ms | RM §27.1.8.1.4 gives the system clock divided by 42. The limit leaves time for a full SMI frame and polling. | PHY reads and writes |
| link steps and counts | in the link machine | EVT `WCHNET_LinkProcess`, `ETH_PHYLink`, `UPDATE_LINKTASKPERIOD` | link machine |
| link not judged after `recovering` | 250 ms | EVT `WCHNET_HandlePhyNegotiation` | `recovering` |
| transmitter stop limit | 500 ms: one frame on a busy half-duplex link takes up to 16 attempts and 7151 slots of back-off, 0.37 s at 10 Mbit/s, plus the attempts and deferral | IEEE 802.3 clause 4.2.3.2.5 | stop, `deinit` |
| TX expiry | 1 s from queueing: the oldest of two queued frames can wait for the other, each within the stop limit | this table | `up` fault check |
| PHY off after link loss | 500 ms | EVT `WCHNET_HandlePhyNegotiation` | `cooldown` |
| shortest frame spacing | 67.2 µs (84 byte times at 10 Mbit/s) | IEEE 802.3 clause 4.4.2 | RX ring size: 4 full frames buffer 4.9 ms, 4 minimum frames 269 µs; excess is counted and left to TCP; a longer gap between polls can overflow the FIFO, so an application that blocks polls inside its waits ([SD card](ch32v307-sd-card.md)) |
| RX buffer size | 1524 bytes | RM §27.1.6.3 | ring |
| RAM | 4 RX and 2 TX buffers are about 9 KB of 64 KB | this table | default ring sizes; the example uses twelve 1514-byte pool buffers and a 12 KiB lwIP heap |

### Spec rules

| Clause | Rule | Host test |
| --- | --- | --- |
| RM Table 27-12 (TDES0 `DP` = 0) | the MAC pads frames from 14 through 59 bytes | `short frames are accepted` |
| IEEE 802.3 clause 28 | no base page from the partner means half duplex once negotiation settles | `link machine duplex` |
| IEEE 802.3 Annex 28B.2–3 | full duplex when the partner offers 10BASE-T full duplex (bit 6), the highest ability both pages share; half otherwise when the selector is IEEE 802.3 (00001) | `link machine duplex` |
| RFC 791 §3.1, RFC 8200 §4.5 | fragments never get a hardware payload checksum | `checksum mode by frame` |
| RFC 791 §3.1 (IHL) | TX IPv4 options leave the IP protocol field in its fixed position | `checksum mode by frame` |
| RM Table 27-18 | decode every FT/IPHCE/PCE combination | `RX checksum status follows the FT-first table` |
| RFC 9293 §3.1, RFC 8200 §8.1 | compute IPv6 TCP and verify unchecked TCP over either IP version, using the IP length | `IPv6 TCP writes and verifies the checksum including odd payload, excluding padding`, `unchecked IPv4 checks both header and TCP and rejects invalid lengths` |
| RFC 8200 §4 | drop TCP following an IPv6 extension or fragment header | `IPv6 TCP behind extensions and fragments never passes RX` |
| RFC 8200 §4.5 | drop a noninitial fragment when its next header is an extension | `noninitial IPv6 fragment pointing to an extension is dropped` |
| RM §3.4, RCC_CFGR0 | encode and decode each main PLL multiplier for both tables | `PLLMUL encodes and decodes every standard and D8C setting` |

## Prior art

- `drivers/src/wireless/cyw43439.zig`: the same `Link` contract, polled from the foreground. Reused as is.
- EVT `NetLib/eth_driver_10M.c`: link, polarity and revision workarounds. Its licence limits it to
  WCH chips, so the behavior is re-implemented, not copied. Its interrupt handler is not needed here.
  It takes the duplex from PHY register 0x10 bit 2, which on hardware read half on some link-ups with a
  full-duplex partner. The driver resolves duplex from the partner's base page instead (IEEE 802.3 Annex 28B.3).
- `ch32-rs/ch32-hal` `src/eth/v1`: resets the MAC through `AHBRSTR` after enabling the PHY, because
  otherwise it advertises half duplex only. Same order here.

## Shared patterns

- [Network and lwIP](network.md): foreground-only raw API, `Link`, buffer ownership.

## Evidence

- Host tests cover the link search and revision-specific polarity decisions, ring indices and
  descriptor rules, frame checksum policy, and PLL encoding in `port/wch/ch32v`.
  `modules/network` tests checksum flag isolation across two netifs.
- The `yd_ch32v307vct6_ethernet_echo` firmware builds with the 64 KiB RAM layout.
- Run on the YD-CH32V307VCT6: DHCP, TCP echo with data verification in both directions, link-up
  after power cycle, reset and cable replug (full duplex each time against a full-duplex partner), a
  UDP flood, RX FIFO overruns under load that recover with the echo intact, and, in MAC loopback,
  frames with bad IPv4 header or TCP checksums that the MAC flags and the driver drops.

## Open questions

- Whether the factory address at `0x1FFFF7E8` (EVT `WCHNET_GetMacAddr`) is a globally assigned MAC; the example prints the stored value.
- The example prints the silicon revision. The board that ran was revision 2x, and its RX FIFO overflow recovery worked on hardware. The revision 1x rules (`RBUS` recovery and no polarity memory) follow EVT and have not run on hardware. Neither has the revision 2x polarity memory, which acts only when the partner sends no base page.
