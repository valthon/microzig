# Zigbee on the ESP32-H2 and ESP32-C6

Covers: modules/zigbee/, drivers/src/base/IEEE802154_Radio.zig, drivers/src/kv_store.zig, modules/foundation-libc/, examples/espressif/esp/build.zig

Status: the package is implemented. The coordinator and sleepy end-device examples run on the radio
on the ESP32-H2, ESP32-C6 and XIAO ESP32-C6, and every pairing of them forms and joins. The run
against the SDK's reference peers has not been done.

## Purpose

`modules/zigbee` packages the ESP Zigbee core (`esp-zigbee-lib` 2.1.1, chosen in
[zigbee.md, decision 1](zigbee.md#1-the-esp-zigbee-core-first-option-b)) for the H2 and C6.
Its platform layer uses [`IEEE802154_Radio`](ieee802154.md) for radio, `ClockDevice` for alarms,
the [key-value store](kv-store.md) for datasets, and Mbed TLS PSA for crypto with an optional
hardware AES hook. Applications call the core's translated `ezb_*` API (zigbee.md, decision 2).
Step 2 wires the ESP radio and entropy into the role examples and meets #53's acceptance on
hardware against the ESP Zigbee SDK's examples. Step 3 adds hardware SHA-256 and P-256 acceleration.

Sources read: the core archives `libesp-zigbee-core.{zczr,zed}.release.a` and the SDK headers
`include/ezbee/` of ESP Zigbee SDK v2.1.1, disassembled with `llvm-objdump -dr` (the
archives are Apache-2.0); the SDK's `components/esp-zigbee-lib/src/utils`; the ESP-IDF adapter
`libesp-zigbee-idf.native.release.a` for comparison; ESP-IDF's 802.15.4 driver; Mbed TLS 3.6.8. A "header line" below is a line in that SDK's `include/ezbee/` file.

## What the trial settled

| Question | Answer | Evidence |
| --- | --- | --- |
| Undefined symbols | the same set for both chips and roles: platform functions, PSA and Mbed TLS ECP, a small C runtime, compiler runtime; none left after the link | `llvm-nm` on each archive and each final ELF |
| Linker | Zig's own ELF linker rejects the core's objects ("section header table extends past the end of file"); LLD links them | trial build with `use_lld` off and on |
| Source-match form | Thread's: `set_src_match(true)` is ESP-IDF's `AUTO_PENDING_ENABLE` (a listed source gets the bit), `false` is `DISABLE` (every Data Request gets it) | `libesp-zigbee-idf` `ezb_plat_radio_set_src_match` passes its argument to `esp_ieee802154_set_pending_mode`; ESP-IDF v5.5.6 `esp_ieee802154_types.h` enum order |
| Contexts | the core runs in one context. Our rule: only `ezb_tasklet_signal_pending` runs in another, an ISR included | ESP-IDF adapter's main loop. `tasklet.h` lines 37–42 say only that the core calls it when the tasklet queue becomes non-empty; ISR safety is inferred from the ESP-IDF adapter, whose `esp_zigbee_task_queue_post` calls it on its `xQueueGenericSendFromISR` path |
| Size | table below | `llvm-size`, LLD map |

Trial sizes at ReleaseSmall, bytes. The split is core / Mbed TLS / rest.

| Image | Text | Text split | Static BSS |
| --- | --- | --- | --- |
| H2 coordinator or router | 303,632 | 219,539 / 55,474 / 28,619 | 19,616 |
| H2 end device | 245,864 | 166,064 / 55,474 / 24,326 | 19,600 |
| C6 coordinator or router | 301,152 | 219,615 / 55,474 / 26,063 | 19,616 |
| C6 end device | 247,174 | 166,136 / 55,474 / 25,564 | 19,616 |

The trial's static BSS includes a 16 KiB link-only heap. The run-time heap peak is unmeasured.

## Decisions

### 1. Report only ACK timeout; the core runs CSMA and retries

`ezb_plat_radio_get_capabilities` returns `EZB_RADIO_CAPS_ACK_TIMEOUT` (1), as both ESP-IDF
adapters do. The core then runs CSMA-CA and frame retries itself (`mac_pal.c.obj`:
`start_csma`, `mac_pal_handle_tx_done`). Every transmit is one `TxRequest` with `csma_ca = true`,
`max_csma_backoffs = 0` (one CCA, no backoff) and `max_frame_retries = 0`.

| | Report 1 (chosen) | Report 2 and 4 |
| --- | --- | --- |
| Backoff exponents | the core's per-frame `min_csma_be`, `max_csma_be` (radio.h lines 84–116) | `TxRequest` has no exponent fields, so the radio's own |
| Tested by Espressif | the path the reference adapters ship | not shipped |
| Cost | a backoff and a retry each pass through `process` | fewer wakes |

### 2. Hardware crypto under Mbed TLS, not under the weak hooks

The core encrypts and authenticates every NWK and APS frame with CCM\* through PSA directly
(`aes_ccm.c.obj`), not through the weak `ezb_plat_crypto_aes_*` hooks. Those serve only the MMO hash
(install codes, key hashing) and Touchlink. So hardware goes under Mbed TLS, where every AES block
passes, and no `ezb_plat_crypto_*` hook is replaced. Espressif does the same: the SDK's
`src/utils/esp_mbedtls.c` maps `mbedtls_aes_init`, `_free`, `_setkey_enc`, `_setkey_dec` and
`_crypt_ecb` to `esp_aes_*` under `CONFIG_MBEDTLS_HARDWARE_AES`. We replace only the block function
below, so Mbed TLS keeps its own context and key schedule.

| Operation | Core users | Hardware | Route | Fallback |
| --- | --- | --- | --- | --- |
| AES-128 encrypt block | CCM\* for NWK, APS and Green Power frames; MMO hash; Touchlink | AES, C6 and H2 TRM v1.2 ch. 19 | `MBEDTLS_AES_ENCRYPT_ALT` (Mbed TLS `aes.c` line 943): the module's `mbedtls_internal_aes_encrypt` calls the `.aes` hook | `std.crypto.core.aes.Aes128` on a hook error |
| AES-128 decrypt block | Touchlink only | none used | Mbed TLS | |
| SHA-256 | HMAC (`hmac.c.obj`), dynamic link keys (`dlk.c.obj`) | SHA, ch. 23 (step 3) | Mbed TLS today. Step 3 uses `MBEDTLS_SHA256_PROCESS_ALT` over the streaming `hal.sha` block function ([esp-openthread.md, proposal 9](https://github.com/valthon/microzig/issues/181)) | as there in step 3 |
| P-256 multiply | dynamic link keys (ECDH) | ECC, ch. 20 (step 3) | Mbed TLS today. Step 3 uses esp-openthread.md proposal 9's `ecp.c` replacement of `mbedtls_ecp_mul` | as there in step 3 |
| Curve25519 | dynamic link keys (ECDH) | none | Mbed TLS | |
| Random | key generation, ECDH | RNG | decision 3 | none: `fatal` |

`MBEDTLS_AES_ONLY_128_BIT_KEY_LENGTH` is set. With it, `mbedtls_aes_setkey_enc` stores the raw key
as the first four round-key words (`aes.c` line 676, `RK[i] = MBEDTLS_GET_UINT32_LE(key, i << 2)`),
so the replacement reads the key from the context without a second copy.

### 3. PSA's external RNG over the node's entropy hook

The module sets `MBEDTLS_PSA_CRYPTO_EXTERNAL_RNG` (Mbed TLS `mbedtls_config.h` line 1419) and defines
`mbedtls_psa_external_get_random` over `.entropy`. The weak `ezb_plat_crypto_random_get`
(`psa_generate_random`) and `ezb_plat_crypto_entropy_get` (the module's, crypto.h line 154: "MUST be
implemented using a true random number generator") then both reach the chip's RNG. CTR_DRBG,
`entropy.c` and `mbedtls_hardware_poll` drop out. The core asserts on either failing
(`random.c.obj`), so a failed draw is `fatal` first.

On ESP, step 2 wires `.entropy` to #181's `entropy_fill` (esp-openthread.md proposal 10). The RNG is truly random
only while the SAR ADC or the radio's ADC runs (C6 TRM v1.2 §§26.3–26.4, H2 TRM v1.2 §27.4).

### 4. The application's allocator serves the C heap

The core allocates its pools, tables and messages through `malloc`, `calloc`, `realloc` and `free`.
`heap.zig` exports them over the `std.mem.Allocator` that `Node.init` takes as `.allocator`. It is the
one the application already built for the radio: the ESP radio's `init` takes an allocator
(`hal/radio/ieee802154/portable.zig`), and the 802.15.4 self-test makes it with
`microzig.Allocator.init_with_heap(16384)` over the linker's `.heap` region
(`selftest_ieee802154.zig`). The stack occupies the end of that region, and the reserve keeps it
clear (`core/src/allocator.zig`; the ESP README's Wi-Fi images reserve 16 KiB too). A second
allocator over `.heap` would hand out the radio's memory, and one without the reserve the stack, so
the module makes none.

Each block is prefixed by its size, 8 bytes at 8-byte alignment, the layout of `blob_osi.zig`. On
the C6 the radio's `init` exports `blob_osi`'s weak `malloc`, `calloc` and `free` for the PHY blob
(`hal/radio.zig`, `osi.export_symbols`); our strong ones replace them and serve the blob from the
same allocator, so either side may free the other's blocks. The allocator takes its own lock
(`core/src/allocator.zig`), so the blob and the core may allocate from different contexts.

`malloc(0)` and `calloc` with a zero product allocate a freeable one-byte block, as the core
expects from newlib.

Exhaustion is partly recoverable. `mm_alloc` and `mm_calloc` call `abort` on NULL (`mem.c.obj`), and
the cluster servers' `init` functions assert on a NULL `calloc`; those end in `fatal`. `mm_alloc_notrap`
(APS, the trust center, ZDO security, the join server) and `mm_realloc` (the memory pool, descriptors,
service discovery) return NULL to their callers, and most ZCL and ZDO objects call `calloc` directly
and check for NULL. So exhaustion fails one request on some paths and is `fatal` on others, and a
heap that only just fits is not safe. The heap is sized for the peak of hardware item 8 with
margin; failures and the peak are counted for that run.

### 5. LLD for Zigbee executables only

The example selects LLD and section garbage collection on its Zigbee executables. Section
garbage collection discards the unused PSA APIs in Mbed TLS. The radio images select the module's
`platform_printf` option. Both radio builds link Espressif's `libprintf.a`, which exports
`snprintf` and `vsnprintf` alongside the PHY's formatters. The option builds Foundation's Zig libc
routines and newlib compatibility archive with the vendor formatters as the sole provider of the
printf family. The standalone crypto self-test uses the module's default libc configuration.

### 6. The pinned core runs R23

The 2.1.1 archives write `0x2e00` into `server_mask` each time `af_get_node_desc` runs
(offset `0xe2` in both `zczr` archives and `0xc8` in both `zed` archives). `af.h` line 88
defines bits 9–15 as the stack revision, so that value advertises R23. The public getter
returns a `const` descriptor (`af.h` line 247). The SDK headers only define the
`EZB_ZIGBEE_STACK_SPEC_*` constants (`core.h` lines 31–34). The archive symbols expose no
revision setter or spec-version configuration, and the internal `af_set_node_desc` copy
does not alter what the getter writes. An R22 option waits for a core with a selector.

## Code map

Files in `modules/zigbee/`:

- `build.zig`: the `role` option (`zczr` or `zed`), the lazy SDK and Mbed TLS dependencies,
  Mbed TLS sources and config.
- `src/radio.zig:Adapter`: `ezb_plat_radio_*` over `IEEE802154_Radio`.
- `src/alarm.zig`: `ezb_plat_milli_alarm_*` and `ezb_plat_micro_alarm_*` over `ClockDevice`.
- `src/datasets.zig`: `ezb_plat_datasets_*` over a key-value store.
- `src/crypto.zig`, `src/aes_alt.c`: entropy, the external RNG, the AES block replacement.
- `src/heap.zig`: `malloc`, `calloc`, `realloc`, `free` over the allocator given to `init`.
- `src/platform.zig`, `src/platform.c`: `ezb_tasklet_signal_pending`, `__assert_func` and `abort`
  to `fatal`; `ezb_plat_log` (variadic, so in C: `vsnprintf` into a buffer, then `std.log`).
- `src/owner.zig`: the singleton the context-free C functions route through.
- `src/abi.c`, `src/abi.zig`: layout checks (table 9).
- `src/root.zig:Node`: lifecycle, `process`, `next_deadline`, and the translated `ezb_*` API as `c`.
- `include/zigbee-mbedtls-config.h`: every Mbed TLS option we set.

`modules/foundation-libc` supplies a `qsort` implementation and newlib's `_ctype_` table in its
opt-in `foundation-newlib` archive, with declarations in `foundation/newlib.h`. In the ESP32-C6
Zigbee images, `qsort` resolves to the ROM alias in `esp32c6.rom.libc.ld`, and `_ctype_` is absent.
In the ESP32-H2 images, neither symbol survives link-time garbage collection.

The ESP build produces `zigbee_coordinator`, `zigbee_end_device` and `zigbee_crypto_selftest` for
both bare chips, plus `xiao_esp32_c6_zigbee_coordinator` and `xiao_esp32_c6_zigbee_end_device`.
It installs ELFs and ESP app images using the same slot-size check as the other ESP examples, including
`-Dapp_partition_size` for custom partition tables. The role examples use the standalone portable
802.15.4 target and the IRQ layout from the ESP 802.15.4 interface self-test. The C6 enables the
HAL RTOS for PHY work. Zigbee executes in the application's foreground on both chips.
Before radio initialization, the XIAO examples power the RF switch and select the antenna with
`-Dantenna=internal` (default) or `-Dantenna=external` through the
[XIAO ESP32-C6 board definition](../../port/espressif/esp/src/boards/xiao_esp32_c6.zig).

`zigbee_board_setup` follows esp-openthread.md proposals 9–11. This checkout has the ESP HAL
pieces from those proposals. The example adapts `hal.time.get_time_since_boot` and
`hal.flash.DataRegion` to `ClockDevice` and the dataset store in common code, since the H2 HAL
does not expose the `hal.drivers` facade. It supplies `hal.efuse.read_eui64` reversed to Zigbee's
least-significant-octet-first order, the portable driver's `entropy_fill` with `rng_sar_entropy`,
and one block of AES-128 ECB encryption via `hal.aes.crypt`. The board supplies one heap allocator
to both the radio and node (decision 4). A fatal error names the reason on USB Serial/JTAG and
halts through the MicroZig panic handler.

The examples use an unflagged data partition named `zigbee` with subtype `0x40` in the ESP-IDF
partition table. Table validation rejects overlap with any other partition. The HAL bounds all
store writes to the requested part of that partition and checks it against the running image.
The examples open five sectors (20 KiB) for the coordinator and three (12 KiB) for the sleepy end
device, using the compile-time geometry check for table 6. Erase the dataset partition when
changing roles or starting a fresh network.

The examples submit commissioning and permit-join requests in the foreground after processing SDK
signals. A refused submission or a failed initialization, formation or steering result is retried
after one second, following the ESP Zigbee SDK v2.1.1 example retry interval. The coordinator asks
for a 180-second join window on a restored network, as the SDK light example does. A positive
permit-join status confirms that joining opened, including after fresh coordinator steering. If
that signal is still missing three seconds after the request is accepted or steering completes,
the foreground schedules another permit-join request after one second. A late positive status
cancels the queued retry. The coordinator continues serving its network during the wait.
USB Serial/JTAG logs each attempt, the channel, PAN ID and short address, plus the coordinator's
permit-join status and peer announcements. Every ten seconds the status line reports
`Zigbee radio_faults=N heap_peak_bytes=N heap_failures=N fault_kinds=kind:N,...`.
Only nonzero kinds appear and `fault_kinds=none` means zero faults. The adapter drains
pending faults without forwarding SDK callbacks, then passes a formattable `FaultKinds`
snapshot to the fatal callback for inclusion in the panic line.
The per-change warning timestamps a fault when the adapter consumes it. The periodic line
repeats the totals so a lost warning does not erase the breakdown. If the driver coalesces
faults, the entire count is attributed to the reason carried by the event. The ESP examples
and the API self-tests also opt in to the 802.15.4 driver's first-fault record: just before each
per-change warning they log the decoded record as `Zigbee radio fault_record lost=N <record>`, or
`Zigbee radio fault_record held=none lost=N`, taken as poll hands the fault over, before the
adapter can enable again ([esp-ieee802154.md](esp-ieee802154.md), First-fault record).

A missed ACK yields the sender's ordinary `no_ack` transmit completion and is not a fault.
Only a driver `fault` event increments `radio_faults`; the kinds the ESP portable driver
reports, and what raises each, are in esp-ieee802154.md.

```zig
var heap = try microzig.Allocator.init_with_heap(16384); // the stack's reserve
try device.init(heap.allocator()); // the ESP radio
var node: zigbee.Node(.{ .Datasets = MyStore }) = undefined;
try node.init(.{
    .allocator = heap.allocator(), .radio = radio, .clock = clock, .flash = flash,
    .entropy = entropy_fill, .eui64 = eui64, .aes = encrypt_block, .fatal = fatal,
});
// zigbee.c.ezb_af_device_desc_register(...), ezb_bdb_start_top_level_commissioning(...)
while (true) node.process(); // or sleep until `wake` or `next_deadline`
```

Mbed TLS sources: `aes`, `bignum`, `bignum_core`, `bignum_mod`, `bignum_mod_raw`, `ccm`, `cipher`,
`cipher_wrap`, `constant_time`, `ecp`, `ecp_curves`, `md`, `platform_util`, `psa_crypto`,
`psa_crypto_aead`, `psa_crypto_cipher`, `psa_crypto_ecp`, `psa_crypto_hash`, `psa_crypto_mac`,
`psa_crypto_random`, `psa_crypto_slot_management`, `psa_util`, `sha256`: the trial's list without
`ctr_drbg` and `entropy`.

## Invariants

- **Opt-in.** An image that does not import the module gains no code, symbol, fetch or linker change.
  `scripts/image_compare.sh` shows other images unchanged.
- **Singleton.** The `ezb_plat_*` functions have no context argument, so one `Node` is routed
  through `owner`. A second `init` returns `Busy`.
- **Callbacks only from `process`.** A platform call never calls back into the core. It records what
  was asked and may start hardware. `process` polls radio events and alarms, makes the callbacks,
  then runs `ezb_tasklet_process`.
- **Commit before callback.** The adapter moves to its next phase before it calls the core.
- **One terminal.** Each transmit gets exactly one `transmit_started`, then exactly one
  `transmit_done`. Each accepted energy detect gets exactly one `energy_detect_done` for the
  whole request. `disable` retires outstanding operations and discards their callbacks.
- **Transmit never refuses.** `start_transmit` asserts that `ezb_plat_radio_receive` and
  `ezb_plat_radio_transmit` return NONE (`mac_pal.c.obj`). A radio that answers Busy has the frame
  staged; any other refusal ends as a `transmit_done` from `process`.
- **Only the errors the core accepts.** `mac_pal_handle_tx_done` asserts on every error but NONE,
  `MAC_NO_ACK` and `MAC_CHANNEL_ACCESS_FAILURE`, `EZB_ERR_ABORT` included, though radio.h lists it.
- **Own the bytes.** The transmit frame and its PSDU are the adapter's static storage; the core
  fetches them once at init and asserts they are non-null. A received frame is copied into adapter
  storage, valid for the callback.
- **Shadow settings.** The adapter keeps every radio setting the core last requested, so it can
  replay them after a fault.
- **Stored before spent.** The core stores the NWK frame counter plus 1024 under `NIB_CNTR` each
  time the counter reaches a multiple of 1024, before it uses it, and starts from that value at boot
  (`nwk_secur.c.obj`). It ignores the store's result. So a failed dataset write is `fatal`, never an
  error returned.
- **Entropy is cryptographic.** No fallback to a PRNG; a failed draw is `fatal`.

## Design tables

### 1. Phases

`Adapter` is the state machine; the ESP radio driver has its own
([esp-ieee802154.md](esp-ieee802154.md#1-phases)). The core's own states (`mac_pal.c.obj`: disabled,
sleep, receive, csma, tx) sit above these; its csma state is a backoff on the micro alarm, with the
radio in sleep or receive. The core has no energy-detect state: `mac_pal_energy_detect` refuses with
INV_STATE in disabled, csma and tx (and a sixth state that 2.1.1 never sets) and leaves the state as
it is, so during a scan the core is in sleep or receive.

| Phase | Radio doing | Entered by | Left by | Core state |
| --- | --- | --- | --- | --- |
| `disabled` | off | `init`, `disable` | `enable` | disabled |
| `sleep` | off, or finishing a frame and its ACK | `enable`, `sleep` (in a transmit or scan phase too) | `receive`, `energy_detect`, `disable` | sleep, or csma backing off |
| `receive` | listening, or about to (Busy) | `receive`, every transmit terminal, every scan terminal | `sleep`, `transmit`, `energy_detect`, `disable` | receive, or csma backing off |
| `tx_staged` | finishing an ACK | `transmit` the radio answered Busy | radio accepts; staging deadline; `sleep` | tx |
| `tx` | CCA, sending, waiting for the ACK | radio accepts | `tx_done`; `sleep` | tx |
| `scan_staged` | awaiting admission of a scan part | `energy_detect`, or the end of a part, completed or aborted, with time remaining | radio accepts; refusal or staging deadline; `sleep`; `disable` | sleep or receive |
| `scan` | measuring one part | radio accepts | part terminal; `sleep`; `disable` | sleep or receive |

**Sleep and receive.** As [openthread.md](openthread.md#1-phases): `receive` is
`receive(channel)` then `set_rx_on_when_idle(true)`; `sleep` is `set_rx_on_when_idle(false)`, which
lets a frame and its ACK finish. The core's own `ezb_plat_radio_set_rx_when_idle` is kept, not passed
on: the core already calls `receive` or `sleep` for every change (`start_csma`), and the interface's
`receive` with idle RX off would end after one frame.

**After a transmit or scan.** The core enters its receive state after every `transmit_done` and
`energy_detect_done` without calling `receive` (`mac_pal_handle_tx_done`, `energy_detect_done`). The
adapter requests `receive` on the channel the core last requested after a transmit, and on the
scanned channel after a scan. `mac_pal.c.obj`'s `start_transmit` passes the frame's channel to
`ezb_plat_radio_receive` (offset `0x1e`) before submitting the transmit. The adapter records the
receive request before the terminal callback. The pump applies it
even if `radio.state()` reports receive. `IEEE802154_Radio.VTable.state` reports no channel, and
the radio can restore a prior receive channel after measuring another channel (the nRF driver’s
`energy_scan`, `finish_measurement` and `start_disabled_arm`). The ESP-IDF adapter explicitly
selects the scanned channel (`ezb_plat_radio_energy_detect`, call at offset `0x08`).

**Long scans.** The adapter converts the request from milliseconds to microseconds and submits
consecutive parts on the same channel. Each part uses at most the portable radio limit. The pump
submits the next part after draining events, with a fresh admission deadline.
The adapter requests receive and reports the terminal once per core request.

*Result.* A request reports the highest RSSI of the parts that completed, and invalid RSSI only if none
did. Every level is a lower bound of what was on the channel, so it stays right whatever ended the other
parts.

| What happens | The request |
| --- | --- |
| A part ends as `energy_scan_failed` | Goes on with the next part if time remains, otherwise ends. The part's time was deducted at its admission and is not measured again, so the number of parts does not grow |
| A radio fault during a part | The driver publishes the part's Aborted and the fault. As above, but the next part is staged until recovery has replayed the settings and enabled the radio. If that fails, `fatal` |
| `energy_scan` refuses a part, or stays Busy to the staging deadline | Ends: a radio that does not start one part is not asked for the next |
| `sleep` | Starts no further part. The running part's terminal ends it, with that part's level included if it completed. A staged part ends it from the next `process` |
| `disable` | Is dropped with its levels, with no callback |

*Beside Wi-Fi.* On the C6 the driver ends a part as Aborted if the arbiter refused all of it
([refused scan pieces](esp-ieee802154-coex.md#refused-scan-pieces)). A full part, 65,535 µs, is longer
than the 51.2 ms slot of a connected station, so the slot alone cannot take all of it. A last part that
is shorter than the slot can lie wholly inside it, such as the 6,930 µs of a request of 138 ms. The
request then reports the other parts, and nothing sent during that last part is seen. A request
shorter than the slot can lose everything and report invalid RSSI.

All transitions are foreground.

### 2. Ownership

| Field | Written by | Read by | Guard |
| --- | --- | --- | --- |
| `wake` | ISR (`notify`), `ezb_tasklet_signal_pending` from any context, foreground | foreground | atomic; cleared before the drain it triggers |
| `phase`, `rx_channel`, `unapplied` | platform calls, terminals, recovery | pump | none |
| `retry_at` | pump, `disable` | pump, `next_deadline` | none |
| `scan_channel`, `scan_remaining_us`, `scan_peak` (null until a part has completed) | `energy_detect`, part admission and completion | pump, scan terminal handling | phase and `owed` |
| `tx_frame`, `tx_psdu` | core between terminals; adapter from `transmit` to `transmit_done` | adapter, radio (copies at acceptance) | phase |
| `rx_frame`, `rx_psdu`, `ack_frame`, `ack_psdu` | drain | core, during the callback | valid for that callback |
| `owed` (the terminal a `sleep` cancelled) | `sleep` in a transmit or scan phase | `process`, `disable` | none |
| `shadow` (PAN, short and extended address, power, source match on and its entries) | setters | fault recovery | none |
| `core_rx_when_idle` | `set_rx_when_idle` | nobody but tests | none |
| alarm deadlines | `ezb_plat_*_alarm_*` | `process`, `next_deadline` | none |
| `draining` | `process` | pump | none |
| heap (the allocator given to `init`) | the core's `malloc` family; the radio at its `init`; on the C6 the PHY blob through the same symbols | same | the allocator's own lock |

`pump` starts radio work: a staged transmit or scan, or an `unapplied` receive or sleep. A platform
call runs it before returning unless `draining`; `process` runs it after the drain.

Resources the module shares with the rest of the image, and who owns each:

| Resource | Owner | Shared with | Rule |
| --- | --- | --- | --- |
| `.heap` region | the application's one `microzig.Allocator`, made with the stack's reserve | radio, core, C6 PHY blob | decision 4; the module makes no allocator |
| `malloc`, `calloc`, `free`, `__assert_func` symbols | `heap.zig`, `platform.c` (strong) | `blob_osi`'s weak ones on the C6 | the same allocator and block layout as `blob_osi.zig`; an assertion from either side is `fatal` |
| radio | `Adapter`, from `init` to `deinit` | nobody: the application calls no radio method | replay restores the shadow settings and supplies the default TX power when no override is set |
| AES block | the HAL (`hal.aes.crypt` enters a critical section) | other users of the HAL | as esp-openthread.md proposal 9 |
| SHA and ECC blocks (step 3) | the HAL | other users of the HAL | as esp-openthread.md proposal 9 |
| RNG source (SAR ADC, step 2) | `entropy_fill` | `hal.adc` | as esp-openthread.md proposal 10 |
| flash region given as `.flash` | `datasets.zig` | nobody | sized as table 6 |

### 3. Events × phases

| Event | `disabled` | `sleep`, `receive` | `tx_staged`, `scan_staged` | `tx` | `scan` |
| --- | --- | --- | --- | --- | --- |
| `rx` | drop | `receive_done(frame, NONE)` | same, then pump | same (heard before the CCA) | same |
| `rx_error` `overrun` | drop | `receive_done(NULL, NO_MEM)` | same | same | same |
| `rx_error` `fcs`, `aborted` | drop | drop | drop | drop | drop |
| `tx_started` | drop | if `owed` is a transmit: `transmit_started`; else impossible | impossible | `transmit_started` if not yet made | impossible |
| `tx_done` | drop | if `owed` is a transmit: clear it, `transmit_started` if owed, then `transmit_done`, phase unchanged; else impossible | impossible | to `receive` on the core's requested channel, `transmit_started` if owed, then `transmit_done` | impossible |
| `energy_scan_done` | drop | if `owed` is a running scan: clear it, accumulate the level, report the request's [result](#1-phases), phase unchanged; else impossible | impossible | impossible | accumulate the level; if time remains, stage the next part, otherwise request `receive` on the scanned channel and report the result |
| `energy_scan_failed` | drop | if `owed` is a running scan: clear it, report the result, phase unchanged; else impossible | impossible | impossible | no level; otherwise as `energy_scan_done` |
| `fault` | note | recover | recover, then pump | drain its `tx_done` first, then recover | drain its terminal first, which stages the next part if time remains, then recover, then pump |
| staging refusal or deadline | n/a | n/a | same receive request as a running terminal, then `transmit_started`, `transmit_done(CHANNEL_ACCESS_FAILURE)`; or `energy_detect_done` with the result | n/a | n/a |
| `process` with a staged operation `owed` | n/a | clear it, then `transmit_started`, `transmit_done(CHANNEL_ACCESS_FAILURE)`; or `energy_detect_done` with the result; phase unchanged | n/a | n/a | n/a |

"Impossible" is a logged assertion in a safe build and a drop otherwise.

`tx_done` maps `sent` and `acked` to NONE, `no_ack` to `MAC_NO_ACK`, and `channel_access_failure`,
`aborted`, `failed` and `missed` to `MAC_CHANNEL_ACCESS_FAILURE`: the core retries after a backoff
and asserts on anything else. An `acked` result passes the ACK as a frame with `length` counting the
FCS; any other passes NULL. The timestamp is the radio's, or zero.

`receive_done` frames carry the PSDU with its FCS (`length` counts it, radio.h lines 32–33),
`channel`, `timestamp` (zero if null), `rssi` and `acked_with_pending` from
`acked_with_frame_pending`. For both RX and ACK frames, the SDK's LQI is derived from RSSI:
`clamp(rssi + 80, 0, 50) * 255 / 50` with integer truncation. The ESP-IDF native adapter
`esp_zigbee_plat_radio.c.obj` calls `rssi_to_lqi` from `convert_to_radio_frame` for both callbacks.
The core ignores a nonzero error (`mac_pal_callback_rx_done` returns at once), and radio.h allows
only NONE and NO_MEM, so FCS and abort errors are not passed.

In the v2.1.1 end-device release archive, `zdo_comm_perform_next_op+0x88` reports `0x1ea` when
`nwk_disc_table_next(NULL)` finds no network. `nwk_do_attach+0x398` returns `0x2c3` when the PAN
lookup fails or every prospective parent is rejected. The candidate check at `+0xc8` loads the
minimum join quality (75, set by `nwk_init`) before testing association permit and end-device
capacity. This path ends before submitting the association or NWK commissioning request.
`nwk_active_scan_callback+0x1e4` calculates the candidate quality with `nwk_calculate_lqa_raw`,
whose inputs are the beacon's LQI and RSSI. With the radio's raw LQI, a strong beacon can fall
below that minimum, so every parent is rejected. The adapter uses the reference conversion for
both callbacks.

`nwk_calculate_lqa_raw` returns `(clamp(rssi, -100, 8) + 101) * (lqi + 1) * 255 / 27904`. With
the LQI derived from RSSI, a beacon reaches the default minimum of 75 only at -49 dBm or better,
in ESP-IDF as in MicroZig, so a parent one room away can be rejected. The examples call
`ezb_nwk_set_min_join_lqi(20)` before starting, which accepts parents heard at -67 dBm or better.
An application chooses its own minimum with the same call.

A scan with no completed part reports 127, the header's invalid RSSI (radio.h line 47). The core drops it:
`mac_pal_callback_ed_done` makes no result for 127 and scans the next channel (`mac.c.obj`). So the
channel is unreported, not busy. Formation takes only reported channels below −59 dBm
(`nwk_formation_ed_scan_callback`), so it leaves the channel out; a ZDO `Mgmt_NWK_Update_notify`
lists it in neither its scanned channels nor its energy values (`zdo_mgmt_ed_scan_handler`).

**Recover.** As [openthread.md](openthread.md#3-events--phases): poll to null delivering saved
results, replay `shadow` with the radio disabled, `enable`, mark the phase's receive or sleep
`unapplied`, pump. If `enable` fails, `fatal`. Faults are counted.

**TX power.** On enable and after a radio fault, settings replay requests +20 dBm unless
the application has set a different value through `ezb_set_tx_power`. A radio that returns
`InvalidArgument` for the default keeps its configured power and continues startup or recovery.
The adapter saves an override for replay and forwards it immediately when the radio can accept
settings. A rejected application override follows the radio error path.
`ezb_plat_radio_get_tx_power` reads the driver's effective setting, including any clamping
or quantization. A request queued while disabled takes effect on enable. The underlying
ESP portable radio starts at 0 dBm for callers that provide no setting.

ESP-IDF v6.1.1 initializes all 16 channels to the last entry of the chip's power table.
The lookup and table initialization are in
[`esp_ieee802154_pib.c` lines 19–28](https://github.com/espressif/esp-idf/blob/v6.1.1/components/ieee802154/driver/esp_ieee802154_pib.c#L19-L28)
and [lines 68–70](https://github.com/espressif/esp-idf/blob/v6.1.1/components/ieee802154/driver/esp_ieee802154_pib.c#L68-L70).
In the ESP Zigbee SDK v2.1.1 C6 and H2 `libesp-zigbee-core.{zczr,zed}.{debug,release}.a`
archives, `objdump -r` shows that the sole reference to `ezb_plat_radio_set_tx_power`
is in `.text.ezb_nwk_set_tx_power`, the application API behind `ezb_set_tx_power`.
The native reference adapter, `libesp-zigbee-idf.native.debug.a`, references
`esp_ieee802154_enable` from `esp_zigbee_platform_radio_init` and
`esp_ieee802154_set_txpower` from `ezb_plat_radio_set_tx_power`.

The ESP portable driver's `effective_power` (`port/espressif/esp/src/hal/radio/ieee802154/portable_variant.zig`)
maps a +20 dBm request to power index 15 on both ESP32-C6 and ESP32-H2 and reports +20 dBm.
The MAC executor programs that index on transmit.

### 4. Entry points × phases

| Call | `disabled` | `sleep` | `receive` | `tx_staged`, `tx` | `scan_staged`, `scan` |
| --- | --- | --- | --- | --- | --- |
| `enable` | run | NONE | NONE | NONE | NONE |
| `disable` | NONE | run, drop `owed` | run | cancel, drop the terminal, run | cancel, drop the terminal, run |
| `is_enabled` | false | true | true | true | true |
| `sleep` | NONE | NONE | run | cancel, set `owed`, to `sleep`, NONE | cancel, set `owed`, to `sleep`, NONE |
| `receive(channel)` | INV_STATE | run, remember channel | run (retune), remember channel | INV_STATE | INV_STATE |
| `transmit` | INV_STATE | run | run | INV_STATE | INV_STATE |
| `energy_detect` | INV_STATE | run | run | BUSY | BUSY |
| `get_transmit_buffer` | the static frame | same | same | same | same |
| PAN, address, power, source-match setters | shadow | shadow, apply | shadow, apply | shadow, apply | shadow, apply |
| `get_macaddr`, `get_tx_power`, `get_capabilities` | run | run | run | run | run |
| `Node.process` | run; drops results | run | run | run | run |
| `Node.deinit` | run | `Busy` | `Busy` | `Busy` | `Busy` |

`mac_pal_enable` asserts that `enable` and the `sleep` after it return NONE. `mac_pal_disable` stops
the micro alarm and calls `sleep`. It returns a `sleep` error without calling `disable`; otherwise it
calls `disable` and returns its result. Its three callers assert NONE: `mac_set_enabled(false)`,
reached from `ezb_core_deinit` through `nwk_deinit`, `nwk_mm_disable_interface` and
`mac_iface_set_enabled`; `mac_pal_init` when the radio is already enabled; `mac_pal_deinit` from
`multimac_154_deinit`. So `sleep` and `disable` return NONE
in every phase, a transmit or scan included. `sleep` in `disabled` is NONE too: `mac_set_enabled`
does not check the radio, only `nwk_mm_disable_interface`'s interface flag does.

`sleep` in a transmit or scan phase stops the operation (the radio's `sleep`, or the staging
dropped), records it in `owed` and enters `sleep`. A running operation's terminal still arrives from
the radio and is delivered as table 3 says; a staged one ends as at the staging deadline, from the
next `process`. The core reaches this only through `mac_pal_disable`: `mac_do_idle` returns at once while
a MAC operation is current, and transmits and scans run as MAC operations (`mac_perform_next_op`).
So `disable` follows at once.

`disable` runs in every phase: it cancels a staged or running operation, polls to null and drops what
it finds and `owed`, since the core has already left its tx state and a late terminal would restart
CSMA or set the core's receive state (`mac_pal_handle_tx_done`, `ezb_plat_radio_energy_detect_done`).
A radio `disable` error is `fatal`. In the tx and scan phases the adapter returns NONE from `sleep`
even if the radio's own `sleep` fails; the `disable` that follows, and its `fatal`, handle the fault.

`receive` outside its phases returns INV_STATE: `mac_pal_receive` logs it and keeps its state. The
one caller that asserts on it, `start_transmit`, runs in the core's csma state, when no transmit or
scan is outstanding.

`transmit` takes `psdu[0 .. length - 2]` on `frame.channel`, with decision 1's request. Busy stages
it. Any other refusal (a fault, `InvalidFrame`) also returns NONE and ends the frame from `process`
with `transmit_started`, `transmit_done(CHANNEL_ACCESS_FAILURE)`. `transmit_started` is called from
`process`: on the radio's first `tx_started`, or just before `transmit_done` when the radio reported
none (a busy CCA). The core needs it only without ACK timeout (`ezb_plat_radio_transmit_started`).

`energy_detect(channel, ms)` keeps the total `ms * 1000` µs in a u64. The pump deducts a part
from that total when the radio accepts it. Busy leaves the part staged for retry up to its
admission deadline. Any other refusal ends the request from `process`, with the levels so far ("Long scans").

`add_src_match_entry` and `clear_src_match_entry` take a short address or an 8-byte little-endian
extended address, the interface's wire order. The ESP-IDF adapter passes the core's bytes unchanged to
`esp_ieee802154_add_pending_addr` and `esp_ieee802154_clear_pending_addr`, and ESP-IDF compares them
byte for byte with the source address as the frame carries it (`esp_ieee802154_ack.c`, ESP-IDF
v6.1.1). `NoSpace` is NO_MEM: the core then
turns matching off, so every Data Request gets the bit (`mac.c.obj` after `mac_pal_src_match_add`).
`NotFound` is NOT_FOUND. A replay that runs out of space leaves matching off and keeps the
requested matching mode and every entry in the shadow table. While the radio table is
incomplete, removing an entry, clearing an address kind, adding an entry or setting the
matching mode retries the rebuild. When all shadow entries fit, the adapter applies the
requested mode.

`get_macaddr` returns the EUI-64 least significant octet first: ESP-IDF's adapter byte-swaps
`esp_read_mac`'s result (`__bswapdi2` in `ezb_plat_radio_get_macaddr`). The EUI-64 is
esp-openthread.md proposal 11's.

`set_pan_coordinator` is never called: the core has no such hook, and Zigbee frames to a
coordinator carry a destination address.

`init` requires `ack_timeout`, `rx_on_when_idle`, `src_match` and `energy_scan` from the radio.

### 5. Timing budget

| Quantity | Value | Source | Used in |
| --- | --- | --- | --- |
| CSMA unit backoff | 320 µs, times a random count below 2^BE | `start_csma` (`0x140`) | micro alarm; a late `process` lengthens a backoff, never shortens it |
| Software ACK wait | 864 µs | `ezb_plat_radio_transmit_started` (`0x360`) | unused: the radio reports ACK timeout |
| Staging deadline | 10 ms per admission | design choice, as openthread.md table 5 | `tx_staged`, `scan_staged`; in `next_deadline` |
| Radio Busy retry | 1 ms after a refused attempt | adapter polling interval | deferred receive and sleep, staged TX and scan |
| Longest scan part | 65,535 µs | `IEEE802154_Radio.max_portable_scan_us` | cap each radio scan in a core request |
| Frame counter writes | one per 1024 frames | `nwk_secur.c.obj` | flash wear, erase rate |
| Flash sector erase, interrupts masked | the flash part's erase time | esp-openthread.md proposal 11 | a dataset write can stop the radio interrupt; a parent may miss a poll |
| ECDH on P-256 and Curve25519 | to be measured | step 3 | one `process` call during a dynamic-link-key join |
| Millisecond and microsecond clocks | u32, wrapping, with `dt` up to 2^31 − 1 | ESP Zigbee SDK v2.1.1, `ezbee/platform/alarm.h` and `esp_zigbee_plat_alarm.c.obj` in `libesp-zigbee-idf.native.release.a` | store `target = t0 +% dt` and fire when the signed wrapping difference `now_tick -% target` is nonnegative |
| Radio time | `IEEE802154_Radio.now_us` | [ieee802154.md](ieee802154.md) | frame timestamps and staging deadlines |

Like the ESP-IDF reference adapter, each drain compares the current tick with the wrapped
target, checking the microsecond alarm first. The sign test applies to all targets, including
those more than half a cycle away, and ignores the age of the original reference tick.
Exactly half a cycle away is still pending. The deadline query uses the same comparison.
It returns the current clock time for a due alarm and projects a pending alarm's tick
distance onto the microsecond clock from the current tick boundary.

`Node.next_deadline` returns a time on `ClockDevice`. It converts a radio deadline by adding
the remaining radio microseconds to the current `ClockDevice` time, then takes the earlier
of that result and the next alarm. The clocks can have different origins.
An unapplied receive or sleep request and a staged admission keep a radio deadline even
when Busy clears without a radio event. A Busy attempt schedules a retry in 1 ms. Every pump
waits for that deadline before attempting radio work, including after a radio event or stack
wake. A staged operation keeps its 10 ms expiry and ends as table 3 says if expiry comes first.
The receive request after that still honours the Busy retry deadline.

### 6. Datasets

The API is OpenThread's settings API in shape (datasets.h lines 48–120), and so is the store layout:
keys `{ key: u16, slot: u16 }`, the same operations as [openthread.md table 6](openthread.md#6-settings),
a leading format byte because `set` and `add` allow length 0 and the store refuses an empty value.

| Key | Bytes before format byte | Coordinator / sleepy end device slots | Evidence |
| --- | --- | --- | --- |
| `COMMON_DATA` (0x0001) | 68 | 1 / 1 | `ds_save_common_data`, length at `0x304` |
| `PARENT_INFO` (0x0003) | 68 reserved | 1 / 1 | `datasets.h` line 30 names the key. The trace found no separate writer in the pinned ZED archive, so the slot reserves the same bound as common data |
| `CHILD_INFO` (0x0004) | 20 | 64 / 0 | `nwk_neighbor_table_store_child`, length at `0x56` |
| `GROUP_INFO` (0x0005) | 34 | 16 / 16 | `aps_group_table_store_group`, length at `0x40` |
| `BIND_INFO` (0x0006) | 12 | 16 / 16 | `aps_bind_table_store_bind`, length at `0x40` |
| `IC_INFO` (0x0007) | 27 | 64 / 0 | `secur_ic_add`, length at `0x11a`. The example allows up to 64 trust center entries |
| `NIB_CNTR` (0x0008) | 4 | 1 / 1 | `nwk_process_transmit_security`, length at `0xc8`, result ignored |
| `APS_KEY_PAIR` (0x0009) | 48 | 64 / 4 | `aps_secur_store_key_pair`, length at `0x9a` |
| `ZCL_REPORTING_INFO` (0x000a) | 27 | 0 / 0 | `zcl_reporting_store_reporting_info`, length at `0xb4`. Capacity follows the reporting entries the app permits |
| `ZCL_SCENE_INFO` (0x000b) | 24 plus 3 and the payload length per extension field | 0 / 0 | `scene_table_store_scene`, `0x26` and `0xce`–`0xd6`. `scenes_desc.h` line 80 defaults to 15 entries per server |
| `ALARM_LOG` (0x000c) | 8 | 0 / 0 | `alarm_table_store_entry`, length at `0xc`. `alarms_desc.h` line 56 defaults to 15 per server |
| `IAS_ZONE_INFO` (0x000d) | 30 | 0 / 0 | `zone_table_store_zone`, length at `0x50`. `ias_ace_desc.h` line 47 defaults to 255 per server |
| `ZCL_ATTR_INFO` (0x000e) | 8 plus attribute value length | 0 / 0 | `zcl_set_attr_value`, length at `0x150`–`0x156`. One slot per persistent attribute |
| `ZGP_PROXY_INFO` (0x000f) | Up to 137 | 0 / 0 | `zgp_proxy_table_store_entry`, `0x34`–`0xae`: 41 bytes plus 10 for each of up to eight unicast entries and 4 for each of up to four groups |

`ds_internal_save_entry` writes only when the value differs. `ds_restore_common_data` takes NOT_FOUND
as a first boot and asserts on NOT_SUPPORTED, so `get` returns only NONE or NOT_FOUND.
As in `ezb_plat_datasets_get` in the ESP-IDF adapter, a short destination returns
NOT_FOUND and leaves the destination and length unchanged. A null destination queries
presence or length. A non-null destination with no length pointer has zero capacity.

Every store error is `fatal`, as in openthread.md, `add`'s full store included: the store is sized
for every single key plus each multi key's capacity, so a full store is a sizing defect, and a lost
entry would leave RAM and flash different after a reboot. The examples use `max_value_len = 69`
including the format byte. They register no persistent ZCL clusters or Green Power proxy and
reserve zero slots for those datasets. Applications configure those per-key limits from their
endpoints and proxy table. The store checks the resulting flash geometry at compile time.
Record byte limits apply to writes. Reads of previously stored values use the caller's
buffer capacity. With compatible KV geometry, reducing a slot count limits the dense
index exposed to the core. As in the ESP-IDF adapter's NVS search, `delete(key, -1)`
also removes persisted records outside that index, including for a key with zero slots.
Opening rebuilds the dense slot index by visiting live records. Delete-all walks those
records and appends a tombstone for each matching dataset key. It restarts the walk if an
append compacts the store. After a failed mutation that can leave the index stale, reopen
the dataset store before using the index again.

A lower `NIB_CNTR` than the last one stored is legal. At a network key switch
`nwk_secur_switch_key` sets the counter in RAM to 0 when it is above 0x80000000 and saves
`COMMON_DATA`; the next secured frame then stores 1024 under `NIB_CNTR` ("Stored before spent").
So `datasets.zig` stores what it is given and does not copy openthread.md's "No wrap" refusal.

`datasets.zig` is its own file, not `modules/openthread/src/settings.zig`: that file takes OpenThread's
keys and child count from `openthread_options`, the two packages do not import each other, and Zigbee
needs a capacity per key.

### 7. Platform rules

| Source | Rule | Host test |
| --- | --- | --- |
| `mac_pal.c.obj` `start_transmit` | `receive` and `transmit` return NONE in every phase the core calls them from | transmit answered Busy, InvalidFrame, a fault |
| `mac_pal.c.obj` `mac_pal_handle_tx_done` | only NONE, NO_ACK, CHANNEL_ACCESS_FAILURE reach `transmit_done` | every `TxStatus`, the staging deadline |
| radio.h `transmit_started` | once per transmit, before `transmit_done` | a busy CCA; a fault mid-frame |
| `mac_pal.c.obj` `mac_pal_enable` | `enable`, then `sleep`, return NONE | enable from `disabled`, with a fault pending |
| `mac_pal.c.obj` `mac_pal_disable`, asserted by `mac_set_enabled`, `mac_pal_init`, `mac_pal_deinit` | `sleep`, then `disable`, return NONE in every phase | `ezb_core_deinit` with a transmit staged, running, and done but undrained; the same for a scan; no callback afterwards |
| `mac_pal.c.obj` `mac_pal_init`, `mac_pal_get_tx_frame` | `get_transmit_buffer` is never null | init, deinit, init again |
| our rule for radio.h `energy_detect_done` | one level for a request: the highest of the parts that completed, 127 only if none did | `radio_test.zig`: "formation scan measures consecutive parts and reports one peak", also with the first, a middle, the last and every part aborted; "an aborted scan part costs its own time and the rest runs"; "a refused scan part ends the request with the level so far"; "sleep and disable stop a split scan with a part staged or running", with that level after `sleep`; "faults drain the current terminal before re-enabling RX", also with a split scan that goes on after recovery |
| radio.h `receive_done` | NULL only with NO_MEM | overrun, FCS, abort |
| radio.h line 33 | `length` counts the FCS | minimum and maximum frames both ways |
| datasets.h `set`, "Stored before spent" | no NWK counter repeats | cut power at every write of `NIB_CNTR`; fail the write: `fatal`, no frame leaves |
| datasets.h `get`, `add`, `delete` | positions are dense and `delete(key, -1)` removes all | random calls against a model and reopen with a reduced slot count |
| ESP-IDF `ezb_plat_datasets_get` | a short buffer returns NOT_FOUND with outputs unchanged | reopen and read via the platform hook |
| alarm.h and ESP-IDF's `esp_zigbee_platform_alarm_process` | an alarm fires once when the signed target comparison says it is due, cleared before its callback | restart from the callback, future and past reference ticks, 32-bit wrap, half-cycle comparisons |
| our rule, from the ESP-IDF adapter's `esp_zigbee_task_queue_post` | `ezb_tasklet_signal_pending` is safe from an ISR | call it from a test interrupt while `process` runs |
| crypto.h line 154; `random.c.obj` asserts | entropy is a TRNG; failure is `fatal` | hook that fails |
| `crypto_platform_psa.c.obj` `ezb_plat_crypto_init`; `aes.c.obj`, `hash.c.obj`, `ecc.c.obj` assert on the weak hooks | `psa_crypto_init` and the PSA and ECP calls under the weak hooks succeed: our config enables every algorithm and curve they use, with key slots to spare | the hooks over our config: AES, SHA-256, both curves |
| `datasets.c.obj` `ds_restore_common_data`, `ds_save_common_data` | `get` returns NONE or NOT_FOUND; `set` of `COMMON_DATA` returns NONE | table 6's store errors |
| decision 4 | the `malloc` family uses the allocator given to `init`; NULL on exhaustion, counted | exhaust the allocator; `realloc` grow, shrink, NULL and zero |

### 8. Consumer trace

Every function the core imports, and every callback the platform makes.

| Core call | Interface or service | Table |
| --- | --- | --- |
| `ezb_plat_radio_enable`, `_disable`, `_is_enabled` | `enable`, `disable`, `state` | 4 |
| `_sleep`, `_receive` | `set_rx_on_when_idle`, `receive`; `sleep` in a transmit or scan phase | 1, 4 |
| `_get_transmit_buffer`, `_transmit` | `transmit` (`TxRequest` of decision 1) | 4 |
| `_energy_detect` | one or more `energy_scan` calls on the requested channel | 4 |
| `_set_panid`, `_set_shortaddr`, `_set_extaddr` | `set_pan_id`, `set_short_address`, `set_extended_address` | 4 |
| `_set_tx_power`, `_get_tx_power` | `set_tx_power`, `get_tx_power` | 4 |
| `_set_rx_when_idle` | shadow only | 1 |
| `_set_src_match`, `_add_src_match_entry`, `_clear_src_match_entry`, `_clear_src_match_entries` | `set_src_match_enabled`, `add_src_match`, `remove_src_match`, `clear_src_match` | 4 |
| `_get_macaddr` | EUI-64 from `init` | 4 |
| `_get_capabilities` | constant 1 | decision 1 |
| platform → `ezb_plat_radio_receive_done`, `_transmit_started`, `_transmit_done`, `_energy_detect_done` | events `rx`, `rx_error`, `tx_started`, `tx_done`, `energy_scan_done`, `energy_scan_failed`. TX and scan request terminals schedule an explicit receive request unless completing an operation cancelled by `sleep` | 3 |
| `ezb_plat_milli_alarm_*`, `ezb_plat_micro_alarm_*` (start_at, stop, get_now) | `ClockDevice` | 5 |
| platform → `ezb_plat_signal_milli_alarm_fired`, `_micro_alarm_fired` | `process` | 2 |
| `ezb_plat_datasets_*` (init, deinit, get, set, add, delete, wipe) | `kv_store` | 6 |
| `ezb_plat_crypto_entropy_get` | `.entropy` | decision 3 |
| weak `ezb_plat_crypto_init` (imported by `core_api.c.obj`), `_random_*`, `_aes_*`, `_sha256_*`, `_ecdh_*` | kept; `psa_crypto_init`, PSA and Mbed TLS ECP below them | decision 2, table 7 |
| PSA AEAD, cipher, hash, key, random; Mbed TLS ECP and bignum | Mbed TLS 3.6.8 with the optional `.aes` hook. Step 3 adds `hal.sha` and `hal.ecc` | decision 2 |
| `ezb_plat_log` | `std.log` | code map |
| `ezb_tasklet_signal_pending` (strong over the weak default) | `wake` | 2 |
| `malloc`, `calloc`, `realloc`, `free` | `heap.zig` | decision 4 |
| `__assert_func`, `abort` | `fatal` | code map |
| `qsort`, `_ctype_` | C6 ROM alias for `qsort`; `_ctype_` absent on C6 and both absent on H2 | code map |
| `snprintf`, `vsnprintf` | ESP radio's `libprintf.a` in the role examples, Foundation by default | decision 5 |
| String functions | foundation-libc, ROM aliases | code map |

`ezb_plat_radio_set_promiscuous`, `_get_promiscuous` and `_get_rssi` are in radio.h but not imported
by the 2.1.1 archives, so the module does not define them.

The [radio interface's Zigbee trace](ieee802154.md#zigbee-and-capture) is unchanged: positive source
matching needs no new mode.

### 9. Layout

The core was compiled against Espressif's Mbed TLS headers, so our config must give the structures it
allocates or reads the same layout. `abi.c` checks each with `_Static_assert` against the size the
core allocates (read from the archives' stack frames and context sizes):

| Type | Ours (trial config) | Core allows |
| --- | --- | --- |
| `psa_key_attributes_t` | 24; type at 0, bits at 2, lifetime at 4, policy at 8, id at 20 | 24, fields read at those offsets |
| `psa_cipher_operation_t` | 72 | up to 84 |
| `psa_aead_operation_t` | 148 | up to 432 |
| `psa_hash_operation_t` | 112 | up to 232 |
| `mbedtls_ecp_keypair` | 128; `grp.G` at 0x1c, `d` at 0x60, `Q` at 0x68 | up to 128; the weak ECDH glue reads those fixed offsets (`crypto_platform_mbedtls.c.obj`) |
| `ezb_radio_frame_t` | psdu at 0, length 4, channel 5, info at 8, tx retries at 16 | radio.h lines 84–116 |
| AES ECB hook context | 8 bytes inline | `aes.c.obj` `crypto_aes_ecb_init` |

`abi.c` asserts the three `offsetof` values as well as the size, so a config that moves a field fails
the build too.

The ECDH glue we use is the core's weak one. ESP-IDF builds compile the SDK's `src/utils` into the
component (`WHOLE_ARCHIVE`), whose `esp_zigbee_plat_crypto.c` overrides only `ecdh_init`; the
generator, key generation, export and shared-secret functions stay the weak ones with the fixed
offsets on both paths. The two `ecdh_init`s differ only in their checks: the strong one also refuses a
null `ctx->ctx` and compares the context size with `sizeof(mbedtls_ecp_keypair)`, the weak one with 128.
The size assert makes them equal for our build, so the module does not compile the SDK's file.

A config change that grows a type past the core's allocation fails the build. Step 1 includes an
on-target self-test for field use. It exercises CCM\* without tag (`PSA_ALG_CCM_STAR_NO_TAG`) and
CCM vectors through PSA, and an ECDH round on both curves through the core's weak glue.

## Test plan

| Level | What runs | What it proves |
| --- | --- | --- |
| Host unit | `Adapter` over a scripted radio, with the `ezb_plat_radio_*` callbacks recorded by test doubles: every cell of tables 3 and 4 | the tables |
| Host unit | Source-match replay overflow followed by removal, clear, enable or disable, and add retries | pending replies stay conservative until the shadow fits and then the requested mode is restored |
| Host unit | `datasets.zig` over the store's flash model, cut at every write | table 6, old or new |
| Host unit | `alarm.zig` over a fake clock: future and past reference ticks, wrap, half-cycle comparisons, restart from the callback | table 7 |
| Host unit | Mbed TLS with our config: CCM\* and CCM vectors, the AES replacement with a fake block and a failing one, the external RNG | decisions 2 and 3 |
| Build | `abi.c` for each chip; zczr and zed for H2 and C6; custom app slots; `image_compare.sh` on everything else | table 9, size, opt-in |
| On-target self-test | crypto vectors and ECDH on the chip, through the core's weak glue | table 9 field use and the hardware AES route |
| Hardware (step 2) | our H2 or C6 against the ESP Zigbee SDK's examples on another H2 or C6, built from the pinned SDK with ESP-IDF v5.5.6 | #53 acceptance, the list below |

The core cannot run on the host, so there is no in-memory network.

The run against the reference peers has not been done. Run each item with our device in both roles
where it has two:

1. Our coordinator forms a network; the SDK's `on_off_light` (router) and `light_sleep_end_device`
   join, and on/off commands from the SDK sleepy switch reach the light. Configure the SDK light
   for router steering since its stock example forms a network as coordinator.
2. Our router and our sleepy end device join the SDK's `zigbee_gateway`.
3. Install codes: the trust center requires them, the joiner's code is added with
   `ezb_secur_ic_add`, and a joiner with a wrong code is refused. Both ways.
4. Our coordinator is parent of the SDK's sleepy end device: downlink by poll, across our dataset
   writes.
5. Reboot and power cut: the node rejoins with its datasets; a sniffer shows no NWK frame counter
   repeated.
6. R23 dynamic link key join, and an independent R22 peer with our R23 node.
7. Bindings and attribute reporting from the SDK's `temperature_sensor` to our coordinator.
8. A long soak with traffic, zero radio faults, and the heap peak and failures read out.

Then with the other chip as our device. A passive sniffer ([#52](https://github.com/valthon/microzig/issues/52))
confirms what was on air when a result is in doubt.

## Implementation steps

Each is one PR that stands on its own.

1. **Package.** Module, build with lazy dependencies, Mbed TLS config and sources, foundation-libc
   additions, heap, adapter, alarms, datasets, crypto with the AES replacement over a hook,
   `abi.c`, host tests; ESP examples that build for both chips and roles, and the on-target
   self-test. Measures the dataset sizes of table 6. Needs no radio driver change.
2. **ESP radio.** The H2, C6 and XIAO ESP32-C6 coordinator and sleepy end-device examples
   wire #169's ESP 802.15.4 driver and #199's `entropy_fill`. MicroZig coordinators and end
   devices on the three boards form, join and restore networks with each other. The hardware run against the SDK's reference peers (hardware items 1 to 8)
   completes the step and meets #53 on ESP.
3. **SHA-256 and P-256 on hardware**, reusing #181 step 1's `hal.sha` block and `ecp.c`
   replacement; ECDH time measured (table 5).

## Prior art

Versions read: ESP Zigbee SDK v2.1.1 (`esp-zigbee-lib` 2.1.1), ESP-IDF v5.5.6 (the SDK's
reference) and v6.1.1 (its 802.15.4 driver), Mbed TLS 3.6.8.

- **In this tree**: [OpenThread](openthread.md) for the platform-layer pattern this doc repeats
  (owner, adapter phases with staging, settings slots, alarms, "Stored before spent", fault
  recovery); [esp-openthread.md](https://github.com/valthon/microzig/issues/181) for ESP crypto,
  entropy, EUI-64 and the flash-erase question; [ESP radio](esp-radio.md) for the OSI heap that the C6 radio
  already exports, and its allocator hand-off at `init` (decision 4).
- **ESP-IDF adapter `libesp-zigbee-idf`** (Apache-2.0, closed source, read by disassembly): the
  reference for each platform call. It aborts on every radio error, sends `transmit_started` from
  inside `transmit`, keeps datasets in NVS, and returns capabilities 1. We map errors instead of
  aborting and call back only from `process`.
- **SDK `components/esp-zigbee-lib/src/utils`**: `esp_zigbee_plat_crypto.c`, the strong `ecdh_init`
  ESP-IDF builds link over the weak one (table 9), which shows the curves the core uses; and
  `esp_mbedtls.c`, hardware AES under Mbed TLS (decision 2).

## Shared patterns

- [IEEE 802.15.4 radio interface](ieee802154.md): events, Busy and fault contract.
- [Key-value flash store](kv-store.md): datasets.
- [Interrupt handling](interrupts.md): the ISR-to-foreground wake.

## Open questions

- **Heap symbol conflicts with Wi-Fi and BLE.** On the C6 the 802.15.4 radio alone already brings
  `blob_osi`'s weak `malloc` family, which ours replace over the same allocator (decision 4). A
  coexistence image routes `blob_osi` through `shared_heap.zig` instead, and
  `esp32_h2_bluetooth.zig` exports a strong `malloc`, a duplicate symbol. Until one heap serves both, a
  Zigbee image has no Wi-Fi or BLE.
- **Shared Mbed TLS glue.** The SHA-256 and `ecp.c` replacements of #181 live in `modules/openthread`.
  Step 3 needs them in a place both modules reach (a shared Mbed TLS package, or each module built
  over the same C sources).
- **Flash erase and polls.** A dataset write masks the radio interrupt for a sector erase
  (esp-openthread.md proposal 11). Item 4 measures whether a sleepy child notices.
- **Run-time heap peak** and the core's stack depth, from hardware item 8.
- **Report 2 and 4 instead of 1** (decision 1), if the `process`-paced backoffs cost throughput on a
  busy coordinator.
