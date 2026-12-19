# ESP32-P4 Ethernet

Covers: port/espressif/esp/src/hal/emac.zig, port/espressif/esp/src/hal/emac/, drivers/src/net/phy_c22.zig, drivers/src/net/phy_ip101.zig, drivers/src/net/frame_checksum.zig, port/wch/ch32v/src/hals/eth/checksum.zig, examples/shared/, examples/espressif/esp/src/p4_ethernet_echo.zig, examples/espressif/esp/src/p4_sd_ethernet.zig

Status: implemented; host-tested and firmware-built, awaiting board validation. Depends on [ESP32-P4 bring-up](esp32-p4.md).

## Purpose

Drive the ESP32-P4 EMAC with the board's IP101GRI PHY over RMII as a `Link` for the network module, so the
same lwIP netif, DHCP and TCP echo code that runs on the CH32V307 runs on a second, different MAC. 10 and
100 Mbit/s, full and half duplex, autonegotiation, RX checksum offload, DMA, flow control in full duplex,
polled from one foreground context. PTP, EEE, VLAN offload, wake-on-LAN, MII and an internally generated
REF_CLK are out of scope.

TRM is the ESP32-P4 TRM v1.0, chapter 57 (EMAC); IDF is ESP-IDF v6.1.1; 802.3 is IEEE 802.3-2022.

## Why this is a good test of the `Link`

The CH32V307 MAC has a built-in 10BASE-T PHY with WCH-specific pair and polarity handling, 4-word
descriptors and no cache. The P4 has an external 10/100 PHY reached over MDIO, 8-word enhanced descriptors
with extended RX status, a write-back L1 cache in front of the DMA's memory, and a 256-byte TX FIFO. Both
MACs descend from the same family (TDES0 `OWN`, `CIC` at bits 23:22, `DMASR`-style status; TRM §57.4.3,
CH32 RM ch. 27), so the descriptor rules look alike, but no CH32 driver code assumes the P4 layout, and the
design does not share descriptor code between them.

## Code map

- `hal/emac.zig:Emac`: clocks, RMII pins, MAC, MTL and DMA, descriptor rings, phases, `link()`.
- `hal/emac/ring.zig`: enhanced descriptor encoding, ring indices, RX status decode (RDES0 and RDES4), host-tested.
- `drivers/src/net/phy_c22.zig:Phy(Mdio, Vendor)`: a portable IEEE 802.3 clause 22 PHY driver (reset,
  autonegotiation, link, speed, duplex, pause resolution), generic over a port's MDIO type and an optional
  vendor status reader, host-tested with a simulated PHY.
- `drivers/src/net/phy_ip101.zig`: the IP101GRI vendor type (`resolved_speed` from page 16 register 30),
  needing only `Mdio`; the board selects it. Host-tested beside `phy_c22`.
- `drivers/src/net/frame_checksum.zig`: frame parser, software IPv4 header and TCP verification over IPv4 and
  IPv6, and the RX decision, with a portable `HardwareCheck = enum { good, bad, unchecked }` per checked
  layer; moved from `port/wch/ch32v/src/hals/eth/checksum.zig`. The CH32 port keeps `prepare_tx` (its TX
  insertion policy) and maps its RDES0 status onto `HardwareCheck`.
- `hal/emac/mdio.zig`: bounded MDIO bus and CSR divider selection, host-tested.
- `hal/emac/controller.zig`: foreground phase transitions and reset deadlines, host-tested.
- `boards/esp32_p4_function_ev_board.zig`: RMII pins, REF_CLK pin 50, PHY reset pin 51, PHY address 1.
- `examples/shared/ethernet_echo.zig`: the TCP echo application moved from the CH32V307 examples;
  both chips specialize it with a board adapter for link construction, clock, logging and LEDs.
  CH32V307 keeps its UART/USB queue and TX offload flags; P4 logs through USB Serial/JTAG
  and asks lwIP to generate every TX checksum.

## Invariants

- One foreground context calls every function ([network.md](network.md)). No EMAC interrupt is enabled in
  the interrupt matrix; the driver polls descriptors and `DMASTATUS`.
- **Clocking.** RMII with REF_CLK input on GPIO50 from the PHY (board schematic v1.5.2): `PHY_INTF_SEL` = 4
  (`HP_SYSTEM_SYS_PHY_INTF_SEL`) and the external-input clock path (`EMAC_RMII_CLK`, `EMAC_RX_CLK` and
  `EMAC_TX_CLK` from `PAD_EMAC_TXRX_CLK`, the pad clock enabled in `LP_CLKRST`), step by step as TRM §57.5.1 lists.
  `DMABUSMODE.SW_RST` clears only once the reset has completed in every EMAC clock domain (TRM Register 57.1),
  so without REF_CLK it never clears: a reset that does not complete in 100 ms returns `NoRefClock`. After
  it clears, `init` waits for `DMAAHBSTATUS` to read 0 (TRM §57.5.2). The RX and TX clock dividers
  (`HP_SYS_CLKRST_EMAC_RX_CLK_DIV_NUM`, `EMAC_TX_CLK_DIV_NUM`) depend on the line speed (TRM §57.5.1), so
  each link-up writes them with the MAC stopped.
- **PHY reset.** GPIO51 low for at least 10 ms, then high: "Set low to PHY_RSTN pin for at least 10ms will
  reset all functions available in IP101GRI" (board schematic v1.5.2, PHY page note). IDF's generic default
  (`PHY_RESET_ASSERTION_TIME_US`, `esp_eth/src/phy/esp_eth_phy_802_3.c:21`) is shorter than the board asks. Then BMCR soft reset,
  polled clear within 100 ms (IDF `reset_timeout_ms`).
- **MDIO.** Clause 22 frames, one register per call, polled with a 1 ms deadline. MDC ≤ 2.5 MHz
  (802.3 §22.2.2.13); the CSR clock divider follows IDF's table from the AHB clock
  (`esp_hal_emac/emac_hal.c`, `emac_hal_set_csr_clock_range`).
- **Descriptors.** Enhanced 8-word descriptors (`DMABUSMODE.ATDS`), chained, one frame per descriptor
  (1536-byte buffers ≥ 1518). The CPU accesses descriptors only through the uncached L2MEM alias; the DMA
  gets the cached address ([esp32-p4.md](esp32-p4.md#cache)). Software writes every other word first and
  `OWN` last, with a `fence` between; it reads a descriptor's other words only after seeing `OWN` clear,
  again across a `fence`.
- **Buffers.** Driver-owned, 64-byte aligned, 1536 bytes (a multiple of 64), stationary from `init` to
  `deinit`. RX: invalidated before being given to the DMA and again before the CPU copies out. TX: written
  back after the copy-in and before `OWN` is set. `recv` and `send` copy, so no caller buffer is borrowed.
- **FIFO modes.** RX and TX both run in threshold (cut-through) mode, not store-and-forward, as IDF does on
  every chip but the ESP32, because both FIFOs are 256 bytes (TRM §57.2; IDF `emac_hal.c`,
  `emac_hal_init_dma_default`). `DIS_DROP_TCPIP_ERR_FRAM` and `FWD_ERR_FRAME` stay clear as in IDF, so the
  MAC may drop error frames itself (TRM Register 57.7), but a cut-through frame can reach the ring before its
  status is known: the driver drops and counts every frame whose descriptor reports an error, whatever the MAC did.
- **TX checksums in software.** TX checksum insertion needs the whole frame in the TX FIFO
  (store-and-forward), which 256 bytes cannot hold for a full frame; esp-hal records the same limit
  (esp-hal c292eb9, `esp-metadata/devices/esp32p4/soc.toml:315-322`) and IDF never sets `CIC`. lwIP generates all TX checksums.
  This is the one offload the P4 has and the driver does not use; the bench measures it (Evidence) before
  the decision is final.
- **RX checksums in hardware.** `EMACCONFIG` checksum offload on (`EMACRXIPCOFFLOAD`). See [Checksums](#checksums).
- **Address filter.** Own unicast, broadcast and all multicast (`EMACFF` promiscuous clear, pass-all-multicast set), which
  IPv6 neighbour discovery and IGMP need. The MAC address is the eFuse base MAC itself: the P4 has one
  universally administered address and gives it to Ethernet (`esp_hw_support/port/esp32p4/Kconfig.mac`,
  "generated by adding 0"; `esp_hw_support/mac_addr.c:401-411` adds 3 only on chips with Wi-Fi or Bluetooth).
- **Speed and duplex** follow the PHY's resolution at every link-up: `EMACCONFIG` speed and duplex and the
  RX/TX clock dividers are written only with TX and RX stopped.
- **Flow control.** Only in full duplex with symmetric pause advertised by both sides (802.3 Annex 28B.3,
  Table 28B-3; IDF `esp_eth_phy_802_3.c:304`). Then `EMACFC` enables receive and transmit flow control, the
  pause time, zero-quanta pause and the pause low threshold as IDF's `emac_hal_enable_flow_ctrl` sets them, so
  the MAC obeys received pause frames. The driver asks for pauses from software as IDF does
  (`esp_eth_mac_esp.c:638-645`, `CONFIG_ETH_SOFT_FLOW_CONTROL`), through the sideband flow-control input
  `HP_SYSTEM.SYS_GMAC_CTRL0.SYS_SBD_FLOWCTRL` (IDF `emac_hal_send_pause_frame`, `esp32p4/emac_ll.h:1071-1074`),
  not the one-shot `EMACFC` busy bit: on release the MAC sends a zero-quanta pause (TRM §57.2). That the MAC repeats
  the pause at the pause low threshold while the input stays asserted is how IDF relies on it; the TRM
  describes repetition only for the FIFO-full and busy-bit triggers (§57.4.1.1), so the pause-watermark
  bench check captures the pause frames on the wire and confirms it. At the end of each `recv`,
  if fewer than a third of the RX descriptors are free (10 of 32) and frames remain, the driver asserts the
  input; once more than two thirds are free (21 of 32), or none remain, it releases it (IDF's watermarks,
  `esp_eth_mac_esp.c:43-44`). The MAC's own FIFO-full pause
  trigger is not relied on: with descriptor flushing on, frames are flushed when descriptors run out, before
  the 256-byte FIFO fills (IDF `emac_hal.c:204`; TRM §57.4.1.1). In half duplex no pause is sent.
- **Polling budget.** Each `recv` consumes at most 8 RX descriptors, then sets `next_packet_available = false`,
  so the foreground gets time for the logger and the SD poll hook.

### Checksums

lwIP checks a UDP or ICMP checksum over the reassembled datagram, and when a netif's check flag is cleared
it skips that check after reassembly too (`core/udp.c:332`, `core/ipv4/icmp.c:146`, `core/ipv6/icmp6.c:103`;
`IP_REASSEMBLY` is on). A link sees fragments, so it can vouch for UDP and ICMP only by dropping every
fragment, which would break large pings and EDNS DNS. The P4 therefore delegates exactly what the
CH32V307 delegates, the IPv4 header and TCP, and leaves UDP and ICMP to lwIP. `ChecksumOffload` does not
change.

| `ChecksumOffload` field | Value | Why |
| --- | --- | --- |
| `generate_ipv4`, `generate_tcp` | false | TX insertion not used (above) |
| `check_ipv4` | true | the IPv4 header is per fragment: RDES4, or `frame_checksum` when bypassed |
| `check_tcp` | true | as on the CH32V307: TCP over IPv4 and IPv6 without extension headers is checked by RDES4 or in software; TCP fragments and TCP behind IPv6 extension headers are dropped ([ch32v307-ethernet.md](ch32v307-ethernet.md#checksums)) |

RX decision per frame, from RDES0 and RDES4 (TRM §57.4.3.2). TCP in an IPv4 fragment or behind an IPv6
extension or fragment header is dropped first, whatever RDES4 says, as on the CH32V307; the table applies
to the rest.

| RDES4 says | IPv4 header | TCP | UDP, ICMP, other |
| --- | --- | --- | --- |
| checked, no error | deliver | deliver | deliver; lwIP checks |
| IP header error | drop, count | drop, count | drop, count |
| payload error | n/a | drop, count | drop, count (the MAC checked a whole unfragmented datagram, so the frame is bad) |
| checksum bypassed, or payload type not checked | verify in software | verify in software | deliver; lwIP checks |

## Design tables

### Phases

| Phase | Hardware doing | Entered by | Left by | Owner of the transition |
| --- | --- | --- | --- | --- |
| `off` | clocks gated, PHY held in reset | reset, failed `init`, `deinit` | `init` | foreground |
| `link_down` | PHY negotiating; MAC TX/RX and DMA stopped | `init`, link loss or PHY `failed`, `recovering` timeout | PHY reports link with a resolved mode, to `up` | foreground, in `recv` |
| `up` | MAC and DMA running at the resolved speed and duplex | `link_down`, `recovering` | link loss or PHY `failed`, to `link_down`; a fault, to `recovering` | foreground, in `recv` |
| `recovering` | stopping, DMA software reset, rings rebuilt, registers rewritten | `up` | restarted, to `up`; reset not complete in 100 ms, to `link_down` | foreground, in `recv` |

The hardware never changes the phase. Stopping (leaving `up`, `deinit`): clear the DMA TX start bit in `DMAOPERATION_MODE`, wait up to the
transmitter stop limit for the TX process state in `DMASTATUS` to read stopped, clear `EMACCONFIG` TX and RX
enable, clear the DMA RX start bit, flush the TX FIFO. A timeout continues, because the DMA software reset that precedes every
start ends any remaining activity.

### Ownership

| Field | Written by | Read by | Guard |
| --- | --- | --- | --- |
| RX/TX descriptor words | DMA while `OWN`, else foreground (through the alias) | both | `OWN` and `fence` |
| frame buffers | DMA while `OWN`, else foreground | both | `OWN`, cache rules |
| `phase`, ring indices, PHY state, counters | foreground | foreground | none |
| `DMASTATUS` | hardware sets; foreground writes 1 to clear | foreground | raw writes of the bits handled |
| missed-frame and overflow counters | hardware; cleared on read | foreground | read once per `recv` in `up` |
| PHY registers | PHY; foreground over MDIO | foreground | one MDIO transfer at a time |

### Events × phases

| Event | `off` | `link_down` | `up` | `recovering` | Cleared |
| --- | --- | --- | --- | --- | --- |
| RX descriptor returned | impossible | impossible (DMA stopped) | deliver or drop, return to DMA, write RX poll demand | discarded by the rebuild | by setting `OWN` |
| TX descriptor returned | impossible | impossible | slot free | discarded | by `send` reusing it |
| RX buffer unavailable (`RU`) | impossible | impossible | count; RX poll demand after returning descriptors | ignored | before the poll demand |
| TX buffer unavailable (`TU`), the idle state | impossible | impossible | `send` clears it, then TX poll demand | ignored | by `send` |
| fatal bus error (`FBI`), TX underflow (`UNF`), jabber (`TJT`), RX or TX process stopped while running | impossible | ignored (expected after a stop) | go to `recovering` | ignored | before every start |
| RX FIFO overflow (counter) | impossible | ignored | count; frames lost, TCP recovers | ignored | by the read |
| oldest TX descriptor owned by the DMA for longer than the TX expiry | impossible | impossible | go to `recovering` | n/a | by the rebuild |
| PHY link down (BMSR, latched low) | impossible | stays | stop, to `link_down` | finish, then `link_down` | by the BMSR read |
| PHY enters `failed` (reset limit, or three failed steps) | impossible | stays; counted | stop, to `link_down`; counted | finish, then `link_down` | by the PHY's next reset |
| PHY link up with resolved mode | impossible | program speed, duplex, clock dividers and flow control; start; to `up` | n/a | n/a | n/a |
| fewer than 10 RX descriptors free and frames remain at the end of `recv`, flow control on | impossible | impossible | assert the sideband input (the MAC repeats the pause while asserted) | released on entry | by the release |
| more than 21 free, or none left to process, while asserted | impossible | released when `link_down` is entered | release (the MAC sends a zero-quanta pause) | released on entry | n/a |
| link change seen while `recv` holds a frame | n/a | n/a | that frame is returned first with link `up`; the next call reports the change | n/a | by that call |

A fault counts once in `stats`, so a test can require that none occurred.

### PHY driver (`Phy(Mdio, Vendor)`)

`Mdio` provides `read(addr: u5, reg: u5) !u16` and `write(addr: u5, reg: u5, value: u16) !void`, each one
bounded transfer. `Phy` is stepped from `recv`: at most three register transfers per step (120 µs at the
MDC below), one step every 100 ms in `up` and every 50 ms in `link_down`. A failed transfer (MDIO busy past
its 1 ms deadline, or an error from `Vendor.resolved_speed`) ends the step without a state change and is
counted; the same step runs again at the next turn. If the first BMSR read already observed a
link interruption, preserve it across a failed second read and report link down immediately.
Three consecutive failed steps go to `failed`. The caller owns the polling
cadence and supplies monotonic milliseconds. It constructs the PHY state machine after releasing
hardware reset and uses the optional mode returned by `step` to decide whether the MAC can run.

| State | Action per step | Next |
| --- | --- | --- |
| `resetting` | read BMCR until bit 15 clears (100 ms limit); check PHY ID registers 2 and 3 read neither 0x0000 nor 0xFFFF | `advertising`; reset still set at the limit or an invalid ID: `failed` |
| `advertising` | write ANAR: 10/100 half and full, symmetric pause; BMCR autonegotiation enable and restart | `negotiating` |
| `negotiating` | read BMSR twice (link status latches low, 802.3 §22.2.4.2.13); on link and AN complete, read ANLPAR | `resolving`; 4 s without completion (IDF `autonego_timeout_ms`): restart negotiation |
| `resolving` | read ANER (register 6); if bit 6.0 (link partner autonegotiation able, 802.3 clause 28) is set, resolve from ANAR and ANLPAR; otherwise the speed comes from `Vendor.resolved_speed` (up to 2 transfers), duplex is half and pause off (802.3 §28.2.3.1) | `confirming` with a candidate mode or no common mode |
| `confirming` | read BMSR twice. The first read must show no latched link loss, and the second must show link up and autonegotiation complete | valid candidate: `up`; confirmed link without a mode: count `unresolved` once and go to `unresolved`; interrupted or incomplete link: discard the candidate and return to `negotiating` |
| `unresolved` | read both BMSR samples as in `confirming`; the EMAC link stays down | latched or current link loss, or incomplete negotiation: `negotiating` |
| `up` | read both BMSR samples as in `confirming` | latched or current link loss, or incomplete negotiation: report link down and return to `negotiating` |
| `failed` | none; the EMAC sees the link as down (Events) | after 1 s, write BMCR bit 15 (reset), clear the failed-step count and go to `resetting`, so a PHY that recovers needs no new `init`; retry a failed reset write at the next step |

Confirmation adds one 50 ms polling turn and keeps every step within the three-transfer budget,
including parallel detection. It validates the negotiation after all candidate reads.

Resolution: the highest mode both ANAR and ANLPAR list, in the 802.3 Annex 28B.3 priority order 100BASE-TX
full, 100BASE-TX half, 10BASE-T full, 10BASE-T half. No common mode keeps the link down and counts it
(`unresolved`).

A partner without autonegotiation is found by parallel detection, which gives half duplex at the detected
speed (802.3 §28.2.3.1). The clause 22 registers do not reliably say which speed was detected: the partner
sends no link code word, so ANLPAR need not list it, and BMCR holds what this side would force, not what
was found. IDF v6.1.1's generic driver resolves from ANLPAR alone (`esp_eth_phy_802_3.c:250-292`) and
fails with "invalid auto-nego speed/duplex advertising" when ANLPAR lists no common mode; it works for a
parallel-detected partner only if the PHY happens to fill ANLPAR, which none of the sources above promise.
Whether the IP101GRI does is a bench observation (Evidence), not a design input. `Phy(Mdio, Vendor)` therefore takes an optional vendor
type whose `resolved_speed(mdio, addr) !?Speed` reads the detected speed from the PHY's own status
register; duplex and pause are not taken from it, because parallel detection resolves half duplex by
definition and no pause was negotiated. For the IP101GRI the register is page 16 register 30 bits 2:0
(1 or 5: 10 Mbit/s; 2 or 6: 100 Mbit/s; anything else: null),
after writing 16 to the page-select register 20: IDF's IP101 driver before v6 did exactly this
(IDF v5.5.1 `esp_eth_phy_ip101.c:26-35, 60-73, 94-145`). Without a vendor type the generic driver keeps a
parallel-detected link down and counts it, rather than program the EMAC at a guessed speed.

### Entry points × phases

| Call | `off` | `link_down` | `up` | `recovering` |
| --- | --- | --- | --- | --- |
| `init` | run | `AlreadyInitialized` | `AlreadyInitialized` | `AlreadyInitialized` |
| `deinit` | no-op | run | run | run |
| `recv` | `InternalError` | step the PHY; no frame; link down | step the PHY; a frame or none; link up | run a step; no frame; link up |
| `send` | `InternalError` | `LinkDown` | run; `OutOfMemory` if the TX ring is full or the frame is outside 14–1514 bytes | `OutOfMemory` |
| `stats` | run | run | run | run |

`recovering` reports the link as up, so lwIP treats it as loss rather than restarting DHCP, as on the CH32V307.

### Timing budget

| Quantity | Value | Source | Used in |
| --- | --- | --- | --- |
| REF_CLK | 50 MHz from the PHY | 802.3 RMII; board schematic | `init` |
| DMA software reset limit | 100 ms | IDF `sw_reset_timeout_ms` (`esp_eth_mac.h:409`) | `init`, `recovering` |
| PHY hardware reset pulse | ≥ 10 ms | board schematic v1.5.2, PHY page note | `init` |
| PHY soft reset limit | 100 ms | IDF `reset_timeout_ms` | `resetting` |
| autonegotiation restart | 4 s | IDF `autonego_timeout_ms` | `negotiating` |
| MDC | ≤ 2.5 MHz | 802.3 §22.2.2.13 | CSR divider |
| one MDIO transfer | 64 MDC cycles, 40 µs at 1.6 MHz | 802.3 §22.2.4.5 | deadline 1 ms |
| full frame at 100 Mbit/s | 123 µs (1538 byte times with preamble and gap) | 802.3 §4.4.2 | RX ring |
| shortest frame spacing at 100 Mbit/s | 6.72 µs (84 byte times) | same | RX ring |
| RX ring | 32 × 1536 bytes: 3.9 ms of full frames, 215 µs of minimum frames between polls | this table | ring size; excess frames are counted and left to TCP |
| TX ring | 8 × 1536 bytes | this table | `send` |
| transmitter stop limit | 500 ms (a half-duplex frame at 10 Mbit/s after 16 attempts and back-off, as on the CH32V307) | 802.3 §4.2.3.2.5 | stop |
| TX expiry | 1 s from queueing | as on the CH32V307 | `up` fault check |
| RAM | 40 descriptors and buffers, about 62 KB of L2MEM | this table | default ring sizes |

### Spec rules

| Clause | Rule | Host test |
| --- | --- | --- |
| 802.3 §22.2.4.2.13 | link status latches low; read twice and use the latched interruption to invalidate a candidate or a previous link decision | `phy link status latch`, `phy resolves a new partner after a latched interruption between polls`, `phy retains a latched drop if the second BMSR read fails` |
| 802.3 Annex 28B.3 | resolve the highest common mode in priority order | `phy resolution priority` |
| 802.3 §28.2.3.1 | a parallel-detected partner gives half duplex and no pause; ANER bit 6.0 clear takes only the speed from the vendor status, never from ANLPAR | `phy parallel detection` (with and without a vendor type); `phy_ip101` with register 30 reading 6 (100 full) under parallel detection still gives 100 half |
| 802.3 Annex 28B.3, Table 28B-3 | pause only in full duplex when both advertise symmetric pause | `phy pause resolution` |
| TRM §57.4.3.2 (RDES0, RDES4) | decode every combination of error summary, IP header error, payload error and bypass | `rx status decode` |
| RFC 791 §3.1, RFC 8200 §4.5 | TCP fragments are dropped; UDP and ICMP fragments go to lwIP unjudged | `fragments by protocol` |
| RFC 9293 §3.1, RFC 8200 §8.1 | software TCP check over IPv4 and IPv6 includes the pseudo-header | the CH32 tests, moved with `frame_checksum` |
| 802.3 Annex 31B | pause only when flow control was resolved; release of the sideband input ends it | `pause watermarks` |

## Interface changes

| Change | Consumers | Trace |
| --- | --- | --- |
| `frame_checksum.zig` moves to `drivers/src/net/` with a portable `HardwareCheck` status, so `drivers/` never imports port types | CH32V307 Ethernet (`eth.zig` RX path and `checksum.zig:prepare_tx`, which keeps its CH32 `ChecksumMode`), P4 EMAC RX path | the CH32 host tests move to the `drivers` test root and keep their names; `port/wch/ch32v/build.zig`'s host-test entry for `checksum.zig` (now a bare test with no imports) gains the `drivers` import the way the DMA test entry wires its imports, and keeps `prepare_tx`'s tests; the CH32V307 builds and tests prove the move |
| `Phy(Mdio, Vendor)` in `drivers/src/net/` | P4 EMAC now, with the IP101 vendor type `phy_ip101.zig`; an external-PHY CH32V307 or S31 EMAC later | not a `base/` interface: a generic driver over a port type, like `SD_Card(Host)`; `Vendor` may be `void` |

The `Link` vtable and `Options.ChecksumOffload` do not change ([Checksums](#checksums)): the copy-in `recv`
and copy-out `send`, the up/down state and `next_packet_available` fit the P4. IDF also copies between DMA
buffers and lwIP pbufs (`esp_eth/src/mac/esp_eth_mac_esp_dma.c`), so the copy is not a quality gap against IDF.

## Prior art

- `port/wch/ch32v/src/hals/eth.zig` and [ch32v307-ethernet.md](ch32v307-ethernet.md): phases, ownership,
  stop sequence, `recovering`, TX expiry, polling budget, checksum policy and its spec rules; reused in
  shape. The WCH link machine (pair and polarity) does not apply to an external PHY.
- IDF v6.1.1 `esp_eth` (`esp_eth_mac_esp.c`, `esp_eth_mac_esp_dma.c`, `phy/esp_eth_phy_802_3.c`) and
  `esp_hal_emac` (`emac_hal.c`, `esp32p4/emac_ll.h`, `emac_clk.c`): register defaults, threshold modes,
  cache handling, generic clause 22 PHY with ANLPAR resolution and pause. MicroZig polls instead of taking
  the RX interrupt into a task, and checks RX checksums per protocol.
- Zephyr `drivers/ethernet/eth_esp32.c` (P4 uncached-alias descriptors, lines 45-57) and
  `drivers/ethernet/mdio/mdio_esp32.c`; esp-hal `esp-hal/src/ethernet/` (partial; cache write-back and
  invalidate in `dma.rs`, and the TX offload note).

## Shared patterns

- [Network and lwIP](network.md): foreground-only raw API, `Link`, buffer ownership, checksum flags.
- [ESP32-P4 bring-up](esp32-p4.md): cache rules, board pins.
- [CH32V307 Ethernet](ch32v307-ethernet.md): the first `Link` over this MAC family.

## Evidence

Host coverage is wired into `port/espressif/esp/build.zig`: `emac/ring.zig` checks
ring links, ownership barriers, wrap, RX status combinations and pause watermarks;
`emac/mdio.zig` checks frame fields, clock ranges and busy timeouts;
`emac/controller.zig` and `emac_test.zig` exercise transitions, reset deadlines,
link loss, PHY failure and recovery with simulated MAC registers and the portable PHY.
The vendor SVD omits DMAAHBSTATUS; `patches/esp32_p4.zon` supplies TRM Register 57.11.
Initialization bounds its AHB-idle wait to 100 ms after the software-reset wait.
A first link-up keeps reporting down while its reset is pending; fault recovery
keeps reporting up. PHY and fault samples taken while holding a copied frame are
applied on the next receive call, so sustained traffic cannot starve them.
On the ESP32-P4 Function-EV-Board with the IP101 PHY, a failing boot received
broadcast and multicast while unicast was absent despite correct address CSR
readback. Rewriting the same address High then Low restored ping and TCP echo.
With address publication after RX activation, repeated fresh resets acquired DHCP
and answered ping from the start of testing; TCP echo returned matching payloads
without reported errors. The verification image used the UART console and no
diagnostic probe. Host tests cover reset readiness, RX activation, split-address
write order, publication on repeated activation and readback failure.

The following broader wire tests remain bench evidence to collect, including
proof of the uncached alias under the listed stress conditions.

- Host tests: ring and RDES4 decode with the RX decision table, `Phy` against a simulated clause 22 PHY
  (resolution, latch, lost or incomplete negotiation before mode confirmation, parallel detection, pause,
  reset timeout, a transient MDIO error retried without a
  state change, three failed steps to `failed` and its timed return to `resetting` with the EMAC taken to
  `link_down`), `phy_ip101` decode (register 30 values 1 and 5 to 10 Mbit/s, 2 and 6 to 100 Mbit/s, any
  other to null, and the page-select write first), pause watermarks, `frame_checksum` (moved).
- On the Function-EV-Board, against a 100 Mbit/s full-duplex switch port: PHY ID at address 1, DHCP, TCP
  echo with data checked in both directions, link-up after power cycle, reset and cable replug, a UDP
  flood (RX overflow counted, echo intact), a partner with autonegotiation off and forced to 100 and to 10 Mbit/s half duplex (the bench host's `ethtool -s … autoneg off`), which must come up at that speed through the IP101 vendor status, and with ANLPAR logged to show what the PHY reports there,
  frames with bad IPv4 and TCP checksums from the host that the link drops, UDP with a bad checksum that
  lwIP drops, IPv4 UDP with checksum 0 ("none", RFC 768) that must be delivered, a fragmented ping, and, against a full-duplex partner with flow control, a capture of the pause
  frames while the RX ring is held below the low watermark (one per pause low threshold) and the zero-quanta
  pause on release.
- TX offload measurement: with `TSF` set, send TCP frames of 64, 256, 1024 and 1514 bytes with `CIC` = 3 and
  compare the wire checksums from the host capture. If full frames are inserted correctly, TX offload is
  turned on in the same PR and this doc changes.
- Shared SD-plus-Ethernet example under TCP echo load, as on the CH32V307.

## Open questions

- Does RDES4 flag an IPv4 UDP datagram with checksum 0 as a payload error? If it does, the RX decision
  table changes that row to "deliver; lwIP checks" for UDP (bench test above).
- TX checksum insertion with 256-byte TX FIFO (measured, above).

## Combined example

`p4_sd_ethernet` uses the same Ethernet adapter and shared TCP port-7 echo as
`p4_ethernet_echo`. The shared SD application continuously compares blocks 0–1
without writing, polling the network from the SD wait hook. Both use `board.console`
for v1.4 UART0 and v1.5 USB Serial/JTAG. Firmware builds cover both board selections
and chip revisions v1 and v3; simultaneous SD comparisons under TCP echo load
remain bench evidence to collect, with no hardware available for this change.

### Address publication on link-up

Every link-up and fault recovery waits for DMA software reset completion and
AHB idle before configuring the MAC. After enabling RX, publish Address 0 High
then Low, following ESP-IDF v6.1.1 P4 `emac_ll_set_addr` for the split-register
order. Read both words back; a mismatch stops the MAC and makes the controller
count a fault and retry through reset. Do not treat CSR readback as proof that
the receive filter is using the address.

The original code wrote Low before High. The board experiment does not
distinguish a split-write ordering problem from a clock-domain timing problem;
the activation sequence addresses both without a timed retry.

TRM v1.0 §57.5.1 and registers 57.29/57.30 specify configuration and address use,
but do not document the proposed internal filter-latch mechanism. No DWMAC
databook was available in the supplied references. The host fake models a Low
write committing High to test publication order; it is not hardware evidence.

Configuration audit: frame filter, MAC mode and flow control are written in
`start` only after reset completion, with the RMII clock gates already enabled.
RX/TX enable follows their configuration. Address publication now follows RX
enable on every such start. This driver does not program hash-table or VLAN
filter registers; they retain reset defaults. No diagnostics or delayed rewrite
remain in the example or driver.
