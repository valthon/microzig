# ESP32-H2 Bluetooth LE and IEEE 802.15.4 coexistence

Covers: port/espressif/esp/src/hal/radio/coex_chip.zig, port/espressif/esp/src/hal/radio/ble/esp32_h2_coex.zig, port/espressif/esp/src/hal/radio/ble/esp32_h2_clocks.zig, port/espressif/esp/src/hal/radio/esp32_h2_modem_access.zig, port/espressif/esp/src/hal/temperature/, port/espressif/esp/ld/esp32_h2/coex_rom.ld, port/espressif/esp/ld/esp32_h2/coex_sram.ld

## Purpose

An ESP32-H2 image can select `radios.ble` and `radios.ieee802154` together. Bluetooth LE and the
portable IEEE 802.15.4 driver then share the one 2.4 GHz radio, and a Thread node stays attached
while a BLE connection is open. A device can advertise, take a Thread dataset over a BLE
connection and join without a restart.

The H2 runs the lifecycle, arbitration and MAC state machine of
[ESP32-C6 IEEE 802.15.4 coexistence](esp-ieee802154-coex.md) (the *C6 design* below). This
document gives only what the H2 changes: each table is a delta, and a row that is not listed is
the C6 row for its BLE + 802.15.4 pair.

## Code map

`R` is `port/espressif/esp/src/hal/radio`.

- `R/coex_chip.zig`: the values and small operations that differ between the C6 and the H2
  arbiter, baseband and PHY. Everything else in the shared files is chip independent.
- `R/ble/esp32_h2_coex.zig`: the H2 BLE clocks, resets, admission and controller configuration
  behind the interface that `R/bluetooth_coex.zig` uses from `R/ble/esp32_c6.zig`.
- `R/ble/esp32_h2_clocks.zig`: the BLE clock, timer source and admission steps that the pair and
  the BLE-only controller share.
- `R/esp32_h2_modem_access.zig`: sets, verifies and restores the modem's bus-master mode.
- `R/coex.zig`, `R/bluetooth_coex.zig`, `R/ieee802154_coex.zig`, `R/ieee802154_shared_reset.zig`,
  `R/osi.zig`, `R/timer.zig` and `hal/radio.zig`: the shared lifecycle, used unchanged in shape.
- `R/ieee802154/portable_variant.zig`: `pair` is chip independent. The H2 pair takes its RF from
  the shared PHY reference count, not from the exclusive lease of `portable_h2_rf.zig`.
- `port/espressif/esp/src/hal/analog/esp32_c6.zig`: the one clock user count for all radios.
- `port/espressif/esp/build.zig:with_portable_ieee802154_coex`: selects the layout for an H2
  image boot target.
- `port/espressif/esp/ld/esp32_h2/coex_rom.ld`: ROM addresses of the 64-bit shift helpers that the
  802.15.4 fault path calls while the flash cache can be off.
- `port/espressif/esp/ld/esp32_h2/coex_sram.ld`: the bound on what the bootloader may load.

## Supported combinations

ESP-IDF's coexistence guide (`docs/en/api-guides/coexist.rst`, v6.1.1) gives this table for the
ESP32-H2. The port admits the same operations. It refuses none of them at run time.

| 802.15.4 | BLE scanning | BLE advertising | BLE connected |
| --- | --- | --- | --- |
| Scan | not supported | supported | supported |
| Router | not supported | supported | supported |
| End device | unstable | supported | supported |

"Not supported" and "unstable" are ESP-IDF's results: BLE scanning can hold the radio for its whole
scan window, so 802.15.4 loses frames. The port runs these combinations with the same priorities and
makes no promise about them.

## Invariants

- **Selection.** An H2 image admits exactly `{ble, ieee802154}` as a coexistence set, only with the
  portable driver, only through `with_portable_ieee802154_coex`, and only in image boot. Any other
  target with both radios is a compile error. `wifi` on H2 stays a compile error.
- **Single radio images do not change.** An H2 image with one of the two radios, and every C6 and
  C3 image, links the same flash payload as without the pair. Every H2 pair branch is chosen at
  comptime from `ieee802154_admission.selected`.
- **BLE-only closure.** The import rule of [esp32-h2-ble.md](esp32-h2-ble.md#invariants) holds: no
  file reachable from `esp32_h2_bluetooth.zig` imports the shared radio files. The pair uses
  `ble/esp32_h2_coex.zig`, which may import from that closure but never the reverse.
- **One `libbtbb.a`.** The pair links one copy of each H2 archive: `libble_app.a`, `libbtbb.a`,
  `libcoexist.a` and `libphy.a`, all from the pinned package.
- **One owner per shared thing.** Gates, PHY, BTBB, the modem bus-master mode and arbiter state are
  written only by the owner that table 2 names. Neither protocol writes them directly.
- **No full modem reset beside a live user.** `MODEM_SYSCON` full reset runs at most once per boot,
  before the first PHY calibration, when neither MAC is configured. Any later reset is the shared
  reset transaction or the 802.15.4 MAC's own reset.
- **No Wi-Fi code.** The H2 pair maps no Wi-Fi interrupt, exports no Wi-Fi symbol and runs no
  association pause.
- **Hooks in RAM.** Everything reachable from the BLE and 802.15.4 interrupts, and the arbiter code
  they call, is resident, as in the C6 design's *Cache-off execution*.

## Decisions

1. **Share the C6 machine, with a chip module.** The C6 and H2 have the same `coex_adapter_funcs_t`,
   the same `esp_coex_ieee802154_*` hooks, the same scheme timers and the same BLE retirement
   symbols. They differ in addresses, constants and in what the vendor PHY exports. A copy of the
   lifecycle for H2 would duplicate the hardest code in the port.
2. **Interrupt slots.** BLE has 28, 802.15.4 has 29 and the scheduler has 31, as on the C6. Slot 30
   serves only Wi-Fi and stays free on the H2.
3. **PHY tracking.** A pair image uses the radio worker for `phy_param_track_tot`, as the C6 does.
   `phy_tracker_h2.zig`, with its private scheduler timer, serves only 802.15.4-only images. The
   802.15.4 MAC still gets its RSSI compensation from `bt_bb_get_rssi_comp` after the first
   baseband initialization.
4. **PHY enable.** `register_chipv7_phy(null, null, full)` on the first modem user, as ESP-IDF does
   on H2. `phy_init_param_set`, `phy_bbpll_en_usb` and `phy_wifi_enable_set` do not exist there.
   The last modem user closes the RF through the vendor's `phy_wait_freq_hw_hop_done`, which is
   bounded, and then checks that the hop has ended (*Chip values*).
5. **BLE low-power clock.** The BLE timer's source is selected once per boot, inside the first BLE
   start's reserved transition and before it parks 802.15.4. Selecting it needs RC32K for about
   330 µs, which does not belong in a parked section, and no other code changes the source
   afterwards. Later starts verify it. ESP-IDF selects it on each controller init. The selection
   holds the shared clocks through the temporary owner that a standalone reset uses, and turns on
   `CLK_BLE_TIMER_EN` and `CLK_BLE_TIMER_APB_EN` itself. It releases both, and restores RC32K, on
   success and on failure. A failed selection leaves the source unselected, so the next start tries
   again.
6. **CPU clock.** The pair admits 48, 64 and 96 MHz with an APB clock of at least 16 MHz. The first
   common radio reference checks this for either start order, and each BLE start checks it again.
   The C6 check (`SOC_CLK_SEL` is the PLL) does not carry over: 64 MHz comes from the flash PLL, a
   different source. The first BLE start pins the clocks for the boot, because the controller is
   told the CPU clock at init. Timed 802.15.4 operations stay unavailable in the pair image, except to the launch bench:
   their budgets have not been measured beside BLE on this chip. A software enhanced ACK keeps the H2's own budget (`ack_timing`), and an ACK
   that cannot meet it is not sent. The STOP after our own ACK has 128 µs from the sample that finds
   the ACK's end, and the settlement of that sample takes most of that time at 48 MHz. In every
   coexistence image STOP therefore precedes the settlement
   ([post-ACK STOP commitment](esp-ieee802154.md#5-timing-budget)).
7. **TX-break recovery.** `hal_ieee802154_coex_break_notify` is an empty function in the H2 archive,
   and ESP-IDF calls it on both chips. Phase K keeps its MAC retirement and proof on the H2 and
   omits the notification, together with the bench branch that launches it and the build check of
   its instructions. K's budget is a chip value (table 5).
8. **Entropy.** The pair holds the RF entropy source through the shared PHY reference, like the C6.
9. **Temperature sensor.** The PHY reads and powers the same sensor as `hal.temperature`. The pair
   uses the C6 design's arbiter for it (`temperature/esp32_c6_coex.zig`: PHY mutex, power hook,
   restore after the PHY), over the H2 sensor's range, clock divider and conversion.

## Design tables

### 1. Phases

No phase is added or removed. The Wi-Fi association pause phases do not exist on the H2.

### 2. Ownership

| Field or resource | Written by | Read by | Guard |
| --- | --- | --- | --- |
| Shared gates `CLK_BT_EN`, `CLK_BT_APB_EN`, `CLK_COEX_EN`, `CLK_ETM_EN`, `CLK_ZB_MAC_EN`, FE gates | The clock user count, for BLE, 802.15.4, PHY and temporary reset owners | Every radio path | Critical section |
| `CLK_MODEM_SEC_APB_EN` | The clock user count, with `CLK_BT_APB_EN`, as in ESP-IDF's H2 `modem_clock_hal.c`. BLE stop never clears it | BLE security, BTBB | Critical section |
| `CLK_MODEM_SEC_EN`, ECB, CCM, BAH, `CLK_BLE_TIMER_EN`, `CLK_BLE_TIMER_APB_EN` | BLE lifecycle | BLE controller | BLE reference, critical section |
| `TEE.M4_MODE_CTRL` | The first radio reference sets the modem bus master to TEE mode and verifies it. The final release restores the earlier value | Both MACs' DMA | Common radio lifecycle |
| BLE timer source in `LP_CLKRST.LPPERI`, RC32K power, and the "source selected" flag | First BLE start of the boot, before park. RC32K power is restored to what it was | BLE controller | The reserved peer transition, which excludes a second BLE start. Critical section per write, since the RNG also uses RC32K |
| `CLK_BLE_TIMER_EN` and `CLK_BLE_TIMER_APB_EN` during the selection | The selection, before BLE holds its reference. Off again when it returns | `BLE_RTC_TIMER` tick wait | The reserved peer transition, critical section per write |
| Temperature sensor power, range and sampling | `hal.temperature` and the PHY | Application, PHY tracking | PHY mutex once the scheduler runs (Decision 9) |
| CPU, AHB and APB clocks | Pinned by the first BLE start until reset | BLE, RNG waits | Clock pin |
| Arbiter timers, 0x600AD400 + 16 × index | `libcoexist.a` from the scheme worker, and the BLE reset hook for timer 4 | Shared reset verification | C6 rule: only BLE's lifecycle and hook write timer 4 |
| BTBB programming | `coex.zig` BTBB owner | Both MACs | BTBB mutex |
| Phase K notification | None (Decision 7) | None | None |

### 3. Events × phases

Every event keeps its C6 row, except:

| Event | Change on the H2 |
| --- | --- |
| Wi-Fi interrupt, Wi-Fi status, pause events | Do not exist |
| BLE interrupt sources | 15, 16, 3, 19 and 20 in place of the C6's 4, 5, 7, 9 and 10 |
| TX_ABORT reason 18 (phase K) | The recovery is unchanged, and its deadline follows `k_budget_us` (table 5). There is no vendor notification |
| TX_ABORT and RX_ABORT reason encodings | Unchanged: `ieee802154_ll.h` is the same for both chips |

### 4. Entry points × phases

| Call | Change on the H2 |
| --- | --- |
| First common radio reference (`hal/radio.zig` init, from either radio) | Kept: allocator, worker, PHY timer, arbiter init. Replaced: the clock check (Decision 6); the power and clock-map step becomes opening the modem clock and setting and verifying the bus-master mode, which can return `ModemAccessDenied`. Dropped: Wi-Fi power domain, Wi-Fi low-power clock calibration, Wi-Fi interrupt mapping and Wi-Fi log level |
| Last common radio release | The C6 release, then restore the bus-master mode |
| BLE `Controller.start` | Check the clocks and prime the RNG. Reserve the transition. On the first start of the boot, select the BLE timer source (Decision 5), then check the clocks again and pin them in one critical section; the controller gets the pinned frequency. Park 802.15.4, then the C6 start. A failure before the park returns its error with every gate, RC32K and the transition as they were |
| BLE `Controller.stop` | The C6 stop. It gates BLE's private clocks and leaves `CLK_MODEM_SEC_APB_EN` to the user count |
| `Radio.init`, `enable`, `disable`, `deinit` | The C6 pair rows, for both orders of starting the two radios |
| First enable of either radio | Full modem reset, then PHY calibration (Invariants) |
| `hal.radio` sleep entry points | Refused at compile time, as in every H2 BLE image |

### 5. Timing budget

| Quantity | Bound | Source | Used in |
| --- | --- | --- | --- |
| Scheme timer tick | 32 MHz crystal ÷ 50 per unit. BLE's timer 4 is `0x2f00_0c80` (source 2, PTI 15, 5000 µs) | `libcoexist.a` `coex_hw_timer_set`; `coex_xtal_freq_get` returns 32 | Shared reset verification |
| Arbiter low-power clock | Crystal ÷ 50, `COEX_LP_CLK_CONF` = 0x314 | `libcoexist.a` `coex_pre_init`; the same field on both chips | `coex_pre_init` check |
| Phase K run, `k_budget_us` | 112 µs on the H2, 40 µs on the C6 | The C6 formula with its longest run scaled from 160 to 48 MHz: ceil8(1.25 × 26 × 160 / 48 + 2.1). Confirmed at 48 MHz (Evidence) | K admission and deadline |
| BLE timer source selection | 300 µs RC32K settle and at least 3 ticks of 10 µs, once per boot, outside any park | ESP-IDF `rtc.h` `SOC_DELAY_RC32K_ENABLE`, `modem_clock_impl.c` | BLE start |
| Parked section of a BLE start or stop | The C6's 10 ms budget and 1.5 s backstop. The H2's BLE restart holds the park for about 15 ms at 48 MHz, 13 ms at 64 MHz and 11 ms at 96 MHz. So it always overruns the 10 ms, which is recorded as lateness and is not a fault. 802.15.4 frames that arrive in that time are lost, and their senders repeat them | C6 design, *Parked reset cutoff overrun* | Shared reset |
| Automatic ACK turnaround | 192 µs, with the ACK priority written before RX starts | IEEE Std 802.15.4-2020 `aTurnaroundTime` | RX arm |
| Hop end at RF close | 1000 units of the vendor's PHY clock, which reads `LP_TIMER` and so runs with the modem gated. Then the vendor resets the frequency module | `libphy.a` `phy_wait_freq_set_busy`, `phy_time_now` | Last PHY release |

### 6. Spec rules

The C6 rows apply. The H2 register addresses come from the ESP32-H2 TRM v1.2 and ESP-IDF v6.1.1
`soc/esp32h2`.

### Chip values

| Value | ESP32-C6 | ESP32-H2 | Read by |
| --- | --- | --- | --- |
| Arbiter base | 0x600AF000 | 0x600AD000 | Timer retirement and verification |
| PTI table | ROM pointer `coex_pti_tab_ptr` | Data in `libcoexist.a`, always present | `coex_pre_init` check |
| Frequency hop ended | 0x600A00CC bit 8 set | 0x600A00C4 bit 15 clear | RF close check |
| Phase K notification | Checked at build time | Absent | `ieee802154_coex.zig` |
| Crystal | 40 MHz | 32 MHz | `rtc_clk_xtal_freq_get`, timer 4 |

The baseband proof reads these fields after each `bt_bb_v2_init_cmplx`. A mismatch is the C6
design's restore fault. The H2 values are what the pinned `libbtbb.a` writes.

| Field | Mask | ESP32-C6 | ESP32-H2 |
| --- | --- | --- | --- |
| 0x600A08FC | C6 0xff00, H2 0xffff | 0xC800 | 0x5004 |
| 0x600A2008, 0x600A2014 | C6 only | The checks in `coex.zig` | Not checked: the H2 routine does not program them |
| 0x600A200C | 0xF80 | 0x100 | 0x100 |
| 0x600A2010, 802.15.4 delay | bits 31:24 | 24 | 39 |
| 0x600A2010, BLE delay | from bit 5 | 24 or 44 | 39 or 59 |
| 0x600A2018 | 0xffff | 0x280A | 0x2801 |
| 0x600A20B8 | 0x7ffffe00 | (23 << 23) \| ((43 << 12) − 0x200) | (38 << 23) \| ((58 << 12) − 0x200) |
| 802.15.4 MAC TXON, TXOFF, RXON, TXRX_SWITCH delays | each field | 0x23, 0, 0x32, 0x7F | 0x28, 1, 0x32, 0x7A |

The four delay registers get their names in the H2 register patch.

### Build layout

`with_portable_ieee802154_coex` composes the BLE layout and the portable layout. On the H2 the BLE
layout's archive module holds the only `libbtbb.a` beside `libble_app.a`, and the chip's radio
module holds `libcoexist.a` and `libphy.a`. The layout applies both H2 register patches, and uses
the H2 ROM and image-boot scripts with the shared coexistence RAM fragments. `with_ble` and the
802.15.4-only target keep their modules and keep refusing each other.

The RAM region of a pair image goes up to the ROM's boot stack top, past the second-stage
bootloader's own SRAM where other H2 images end. That SRAM and the boot stack are free once the
application runs, and ESP-IDF gives them to its heap (`heap/port/esp32h2/memory_layout.c`). The
sections that the bootloader loads must still end below its SRAM, which the link checks. `.bss`, the
heap and the main stack may be anywhere in the region.

## Prior art

- [esp-ieee802154-coex.md](esp-ieee802154-coex.md): the lifecycle, shared reset, park, RX break
  hold, priorities and fault rules. Reused whole for the BLE pair. The Wi-Fi parts do not apply.
- [nrf-ble-ieee802154-coex.md](nrf-ble-ieee802154-coex.md): the nRF52840 shares its radio by time
  slots that MPSL grants. The ESP arbiter decides per operation in hardware, so none of its slot
  machine applies. Its public behavior is the model for a consumer: BLE taking the radio appears
  only as ordinary 802.15.4 results.
- [esp32-h2-ble.md](esp32-h2-ble.md): the H2 controller's clocks, resets, bus-master mode and timer
  source. Reused by the pair, except that the shared gates and the bus-master mode move to the
  common owner.
- [esp-openthread.md](esp-openthread.md): the enhanced MAC and its coexistence rules (proposal 12).
- ESP-IDF v6.1.1 `esp_phy/src/phy_init_esp32hxx.c`, `bt/controller/esp32h2/bt.c`,
  `esp_coex/esp32h2/esp_coex_adapter.c` and `ieee802154/`: the order of PHY, baseband and arbiter
  bring-up. ESP-IDF pulses the shared baseband on a BLE start without parking 802.15.4. The port
  parks and restores it, as on the C6.

## Shared patterns

- [esp-radio.md](esp-radio.md): shared heap, clocks and radio worker.
- [esp-rtos.md](esp-rtos.md): the scheduler and its RAM placement.
- [esp-ram-placement.md](esp-ram-placement.md): the checker that proves the resident closure.

## Evidence

Each question that only hardware can answer has a test on an ESP32-H2 board:

| Question | Test | Pass |
| --- | --- | --- |
| Does the baseband read back as *Chip values* says? | `bench_coex_shared_reset` prints each proof word and the four MAC delays after the first bring-up and after each shared reset | Every word equals the table |
| How does an armed and a cancelled timer 4 read back? | The same bench prints its settings, ENABLE and CANCEL words | Settings `0x2f00_0c80`, and the driver's check accepts both states |
| Does phase K fit its budget? | `bench_coex_register_ownership` with a BLE peer, at 48 and 96 MHz, instruction cache on and suspended | The longest K × 1.25, plus one clock read, is within `k_budget_us` |
| Does the RF close end the hop? | `bench_coex_startup_admission` releases the last modem user after each start order and prints 0x600A00C4 | Bit 15 clear each time |
| Does the pair start at 64 MHz? | `bench_coex_startup_admission` at 64 MHz | Both radios start |
| Does the temperature sensor survive PHY use? | `bench_coex_startup_admission` reads it during PHY tracking and across the last modem release | Sensor still powered, readings plausible |
| How long is the parked section at 48 and 96 MHz? | The restart trace of `bench_coex_shared_reset` | Below 10 ms, or recorded lateness with no lost link |
| Do automatic ACKs arrive in time under BLE load? | `selftest_coex_ble_ieee802154` against an 802.15.4 peer and a BLE peer | No worse per link than on the C6 |
| Does a node stay attached with a BLE connection open, as child and as parent? | `thread_ble_commissioning` with a second Thread node | No detach, and pings answered, over the run |
| Does a device join from a dataset received over BLE, with the connection kept open? | The same example with a BLE central | Role child or router, connection still open |
| Do stacks and heap fit? | High-water marks printed by the example | Free stack and heap above the checker's reserve |

Host tests protect the rest: the clock check at each frequency, the timer source selection with a
timeout at each step and with two concurrent starts, the hop check for busy, ended and stuck, and
the user count of the H2 gates.
