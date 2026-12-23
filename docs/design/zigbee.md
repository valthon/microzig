# Zigbee stack choice

Covers: drivers/src/base/IEEE802154_Radio.zig, port/nordic/nrf5x/build.zig, modules/openthread/

Status: decided. The [ESP package](zigbee-esp.md) and its [application API](zigbee-api.md) are
implemented for the ESP32-H2 and ESP32-C6. The nRF52840 has no backend. The runs against the
reference peers, which close #53, have not been done.

## Purpose

Choose how MicroZig runs Zigbee over [`IEEE802154_Radio`](ieee802154.md) in all three roles: end
device (sleepy or not), router, and coordinator with trust center
([#53](https://github.com/valthon/microzig/issues/53)). nRF52840 comes first, then ESP32-H2 and C6.
#53 is done when our device joins a network formed by a reference stack (ESP Zigbee SDK examples on
an H2 or C6) and forms a network that a reference end device joins.

The bar is the reference stacks: Zigbee 4.0 (Zigbee PRO R23, ZCL 8) with Zigbee 3.0 (R22)
compatibility, install codes, and the R23 security features (dynamic link keys, device interview,
trust center swap-out). This doc compares the candidates against that bar and against how
[OpenThread](openthread.md) was wrapped, and ends with a recommendation.

## Candidates

Versions are the newest at design time.

| | ZBOSS for nRF | ESP Zigbee core | Zig-native stack | ziggurat | zigbee-on-host |
| --- | --- | --- | --- | --- | --- |
| Release | ZBOSS 5.0.5.2 in Nordic's Zigbee R23 add-on v2.0.0 | `esp-zigbee-lib` 2.1.1 (ESP Zigbee SDK v2.1.1) | none | `dev` branch, beta | v0.3.4 |
| Spec | Zigbee 4.0 (R23.2), with an R22 mode for Zigbee 3.0 | Zigbee 4.0 (R23), ZCL 8; R23 default since v2.1.0 | ours to write | R23 "planned" | R23 "40%" by its own table |
| Roles | coordinator/TC, router, ED, sleepy ED | coordinator/TC, router, sleepy ED, Touchlink, GP proxy | ours to write | coordinator only | coordinator/TC only |
| Form | precompiled `.a`, Cortex-M4 and M33, hard-float only, GCC LTO bytecode (non-LTO trace build also shipped) | precompiled `.a`, RISC-V and Xtensa only | Zig source | Rust, on a host or inside OpenThread RCP firmware | TypeScript on a host |
| Licence | Nordic 5-Clause (OSIF glue and headers) and ZBOSS 4-Clause (binaries and stack API headers) | Apache-2.0 | this repo's (zlib) | Apache-2.0 | GPL-3.0 |
| Chips allowed | Nordic only | any | any | any | host + any OpenThread RCP |
| Radio reached through | `zb_trans_*` (`include/osif/zb_transceiver.h`) | `ezb_plat_radio_*` (`include/ezbee/platform/radio.h`) | `IEEE802154_Radio` | OpenThread's radio platform | OpenThread RCP over Spinel |

Ruled out without a column:

- **Silicon Labs EmberZNet** and **TI Z-Stack**: each runs only on its vendor's radios.
- **NXP Zigbee** (`mcuxsdk-middleware-zigbee`): NXP's proprietary licence grants use only in a
  system built on an NXP product.
- **ESP Zigbee SDK v1.x** (`esp-zboss-lib` 1.6.9, ZBOSS-based): maintenance only; v2 replaced it.
- **ZBOSS 1.0** (GPL-2.0, a mirror of DSR's early open release): unmaintained, Linux and 8051 builds.

### What each licence lets us do

- **ZBOSS for nRF.** Both licences restrict use to Nordic integrated circuits and forbid reverse
  engineering, decompiling, modifying or disassembling the binaries (`LICENSE` clauses 4 and 5;
  `lib/license.txt` clauses 3 and 4). Linking the archives and replacing the open OSIF layer is
  allowed. The OSIF headers our layer implements, such as `zb_transceiver.h`, are Nordic 5-Clause,
  so that layer is Nordic-only code even though nothing is copied from `zb_nrf_transceiver.c`. One
  header, `include/osif/zb_cfg_psa.h`, carries DSR's commercial-licence notice instead; whether
  building against it is covered needs an answer before the trial link. As with the SoftDevice
  Controller ([nRF BLE](nrf-ble.md)), the archives are a build dependency, never vendored.
  The stack API headers an application includes (`zboss_api.h`, `zboss_api_core.h`, `zb_osif.h`)
  are DSR's, under the ZBOSS 4-Clause terms, so they are Nordic-only as well.
- **ESP Zigbee core.** Apache-2.0 for the component, binaries included, with no chip restriction.
  The binaries exist only for Espressif cores, so in practice it is ESP-only.
- **Zig-native.** The Zigbee specifications are published by the Connectivity Standards Alliance;
  as with the Thread specification ([openthread.md, decision 1](openthread.md#1-wrap-openthread)),
  the download terms are to be read for a right to implement before this option is taken. For every
  option, shipping a certified product or using the Zigbee mark goes through the Alliance, and falls
  on whoever ships the product.

## Porting surface

Both vendor stacks keep their MAC and everything above it inside the binary and call a documented
platform layer, the same shape as OpenThread's `otPlat*`. Each would get a Zig adapter over
`IEEE802154_Radio`, alarms over `ClockDevice` and settings over the [key-value store](kv-store.md),
as `modules/openthread` does.

| Need | ZBOSS for nRF | ESP Zigbee core |
| --- | --- | --- |
| Radio | `zb_trans_*`: PAN id, addresses, channel, power, PAN coordinator, promiscuous, receive, sleep, transmit (immediate, CSMA, or at a time for Green Power), CCA, RSSI, pending bit, source-match drop, receive queue | `ezb_plat_radio_*`: enable, disable, receive, sleep, PAN id, addresses, MAC address, TX power, rx-when-idle, transmit buffer, transmit, energy detect, source match, capabilities |
| Timers | `zb_osif_timer_*` (`include/osif/zb_osif_platform.h`), `zb_timer_get` | `ezb_plat_milli_alarm_*`, `ezb_plat_micro_alarm_*` |
| Settings | OSIF NVRAM (`zb_nrf_nvram.c` is the model) | `ezb_plat_datasets_*` (key, index, value) |
| Crypto | PSA Crypto: ZBOSS 5's OSIF runs AES through `psa_*` and keeps a persistent PSA master key (`zb_nrf_crypto.c`) | PSA Crypto (AEAD, cipher, hash, random) and Mbed TLS ECP on P-256 and Curve25519; `ezb_plat_crypto_aes_*`, `_sha256_*`, `_ecdh_*`, `_random_*` are weak defaults a platform may replace |
| Scheduling | ZBOSS main loop, one context | `ezb_tasklet_process`, `ezb_tasklet_signal_pending`: one context, like `Node.process` |
| C runtime | to be listed from the trial link | heap (`malloc`, `calloc`, `realloc`, `free`), `snprintf`, `vsnprintf`, `qsort`, `abort`, `__assert_func`, newlib's `_ctype_` table, string and soft-float helpers |

What this costs beyond an adapter:

- **ZBOSS for nRF needs GCC at the final link.** Its default archives are GCC LTO bytecode
  (`include/osif/libzboss_config.h`: `CONFIG_ZBOSS_STACK_LTO`, "LTO is finalized at the application
  link"; `lib/zboss/CMakeLists.txt` stops the build without LTO). Zig's linker cannot finish GCC
  LTO, and LTO bytecode generally needs the GCC release that wrote it (to be confirmed by the
  trial). The only machine-code archives are the trace build under `lib/zboss/trace/`, which differs from
  the default build only in having every trace category enabled (`CONFIG_ZB_TRACE_MASK 0xFFFFFFFF`
  against `0x0000`) at trace level 2 (error to info2, `zb_trace.h`); where that output goes is for
  the trial to settle. The nRF backend either links the image with
  `arm-none-eabi-gcc` instead of Zig's linker, or ships the trace build and pays its flash and
  run-time cost.
- **ZBOSS for nRF is hard-float only.** `lib/zboss/lib/` and `lib/zboss/trace/lib/` hold only
  `cortex-m4/hard-float` and `cortex-m33/hard-float`, while every nRF5x target in
  `port/nordic/nrf5x/build.zig` is `.eabi` (soft-float) and `with_ble` panics on anything else. It
  needs an nRF52840 `eabihf` target. nrfxlib ships hard-float SoftDevice Controller and MPSL archives
  too, so BLE can follow, but every image built for that target changes ABI.
- **ZBOSS coordinators and routers carry Green Power.** The add-on refuses a coordinator or router
  build without a Green Power library (`CONFIG_ZIGBEE_GP_PB` by default), and Green Power replies
  are timed transmissions (`ZB_MAC_TX_WAIT_ZGP`). That needs `Capabilities.transmit_timing`, which
  the nRF52840 driver has with `ieee802154_enhanced`. (The ESP core's transmit frame has no
  transmit time, so its backend does not need it.)
- **Zigbee frame pending is the inverse of Thread's.** Nordic sets
  `NRF_802154_SRC_ADDR_MATCH_ZIGBEE`: the pending bit is set for every Data Request from an
  extended address, and for a short address that is not in the table. `IEEE802154_Radio`'s source
  match has only the Thread form (a listed address gets the bit), and the
  [Zigbee consumer trace](ieee802154.md#zigbee-and-capture) does not cover the difference. The
  interface needs a source-match mode, with its contract, before a ZBOSS parent works. The ESP
  core expects Thread's form (the trial link; [zigbee-esp.md](zigbee-esp.md#what-the-trial-settled)),
  so the ESP driver needs no mode.
- **The ESP core is portable within ESP.** `libesp-zigbee-core.{zczr,zed}.*.a` needs only
  `ezb_plat_*`, PSA Crypto, Mbed TLS ECP and the C runtime above. The ESP-IDF coupling
  (`esp_ieee802154_*`, NVS, FreeRTOS queues, `esp_timer`) sits in `libesp-zigbee-idf.*.a` and the
  `esp_zigbee` wrapper (`libesp-zigbee.*.a`), which we would not link. It needs an Mbed TLS build of
  its own: the one in `modules/openthread` has no PSA and no Curve25519. The core runs CCM\* through
  PSA directly, past the weak `ezb_plat_crypto_*` hooks, so the C6/H2 AES, SHA and ECC blocks go under
  Mbed TLS instead ([zigbee-esp.md, decision 2](zigbee-esp.md#2-hardware-crypto-under-mbed-tls-not-under-the-weak-hooks)).
  foundation-libc has no heap, `qsort`, `abort`, `__assert_func` or `_ctype_` today.

Neither binary runs on the host, so neither can join the in-memory network the OpenThread host
tests use. Their tests run on the board.

## Options

**A. Two vendor stacks behind one Zig module.** ZBOSS 5 on nRF52840, the ESP Zigbee core on H2 and
C6, each under our own platform layer. One `modules/zigbee` package picks the backend from the
chip, as `modules/openthread` has one platform layer for many chips.

- For: both are the stacks their vendors ship, at Zigbee 4.0, with all roles; a defect found is
  most likely in our platform layer. On nRF, the #53 acceptance test is two independent stacks
  interoperating.
- Against: blobs we cannot fix or debug past their API; two C APIs above the platform layer (ZBOSS
  `zb_*`, ESP `ezb_*`); no host tests of the stack; on nRF, a GCC final link or the trace build,
  plus the `eabihf` target; ZBOSS is Nordic-only, so a third chip family needs another stack.

**B. ESP core first, nRF later.** The ESP backend has none of ZBOSS's toolchain costs. It inverts
the planned chip order, and on ESP the reference network runs the same core, so the acceptance test
shows our platform layer, not two stacks, interoperating.

**C. A Zig-native Zigbee stack.** NWK, APS, ZDO, BDB, security (AES-CCM*, MMO hash, R23 link-key
exchange) and the ZCL clusters an application needs, on `IEEE802154_Radio`.

- For: one source on every chip; host tests with the in-memory network; no blob, ABI, toolchain or
  chip restriction; sized to what an application uses.
- Against: matching the reference stacks across routers, sleepy children and trust-center key
  rotation is the bulk of the work, and every defect is ours to find against theirs. The closest
  open stacks are coordinator-only and do not yet reach R23, though ziggurat (Apache-2.0) already
  runs as a coordinator inside OpenThread RCP firmware on nRF52840 and ESP32-C6.

**D. A now, C later.** A meets #53; a Zig-native stack can replace a backend later behind the same
module API, tested against A's backends as references.

## Decisions

### 1. The ESP Zigbee core first (option B)

H2 and C6 come first, on the ESP Zigbee core 2.1.1 under our own platform layer, with its own Mbed
TLS configuration and the chips' crypto blocks under Mbed TLS. It carries
none of ZBOSS's toolchain or licence costs. The nRF52840 backend is chosen afterwards, with what
the ESP backend teaches; option A's ZBOSS route and its toolchain questions stay as written above
until then.

A trial link on the H2 and C6 came first, as the Thread trial build preceded
[decision 1](openthread.md#1-wrap-openthread): the core archives for each role, a stub platform
layer, Mbed TLS with PSA and Curve25519, and the C runtime the core needs. It covered every
undefined symbol, measured flash and RAM per role, and showed that the core expects Thread's
source-match form. Zig's own linker cannot read the core's objects, so Zigbee images link with LLD.
The platform layer's `DRIVER_DESIGN.md` tables are in [zigbee-esp.md](zigbee-esp.md).

### 2. Translated C API

Applications call the core's `ezb_*` C API, translated by Zig, as `openthread.c` does for
OpenThread. A Zig API over the core is its own design
([#185](https://github.com/valthon/microzig/issues/185)), kept free of the core's types so a
later backend can implement it.

### 3. Zigbee 4.0 by default

The ESP Zigbee core 2.1.1 runs R23 (Zigbee 4.0). Its four H2/C6 archives write revision
23 in `af_get_node_desc` and expose no runtime selector (see [Zigbee on ESP](zigbee-esp.md)).
An R22 build option waits for a core that offers it. Hardware test 6 pairs an R22
(Zigbee 3.0) peer with our R23 node.

## Open decisions

- **nRF52840 backend**: ZBOSS (with an `eabihf` target, and a GCC final link or the trace build),
  or another option, once the ESP backend works.

## Prior art

Versions read: Nordic Zigbee R23 add-on v2.0.0 (ZBOSS 5.0.5.2), ESP Zigbee SDK v2.1.1, ziggurat
`dev`, zigbee-on-host v0.3.4.

- **In this tree**: [OpenThread](openthread.md) for wrapping a vendor-neutral C stack behind a
  platform layer, one context and lazy dependencies; [nRF BLE](nrf-ble.md) for linking a Nordic
  binary under the Nordic 5-Clause licence; [ESP radio](esp-radio.md) for an ESP binary's OS
  interface; the [802.15.4 interface](ieee802154.md) and its Zigbee consumer trace.
- **Nordic `ncs-zigbee` `subsys/osif`**: the OSIF layer ZBOSS expects, built on Zephyr, PSA and
  `nrf_802154_*`. Our layer replaces it; it is the reference for what each call must do, including
  the Zigbee source-match mode.
- **ESP `esp-zigbee-lib` `include/ezbee/platform/`**: the documented platform API; the closed
  `libesp-zigbee-idf` implements it on ESP-IDF, and `src/utils` holds the open crypto glue.
- **ziggurat** and **zigbee-on-host**: open coordinators over OpenThread's radio layer. They show a
  second route to the coordinator role: our RCP ([#51](https://github.com/valthon/microzig/issues/51))
  under a host stack, or ziggurat inside it.

## Open questions

- Flash and RAM per role for ZBOSS. The ESP core's are in [zigbee-esp.md](zigbee-esp.md#what-the-trial-settled).
- Whether building against ZBOSS's DSR-noticed PSA header is covered by the add-on's licences.
- Whether a Zigbee and Thread image on one radio is wanted, and how the two would share it.
- Zigbee Direct (BLE onboarding) is left for later.
