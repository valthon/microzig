# ESP32-H2 BLE controller

Covers: port/espressif/esp/src/hal.zig, port/espressif/esp/src/hal/rng.zig, port/espressif/esp/src/hal/clocks/esp32_h2.zig, port/espressif/esp/src/hal/radio/esp32_h2.zig, port/espressif/esp/src/hal/radio/esp32_h2_clock_gates.zig, port/espressif/esp/src/hal/clocks/esp32_h2_ble.zig, port/espressif/esp/src/hal/radio/esp32_h2_bluetooth.zig, port/espressif/esp/src/hal/radio.zig, port/espressif/esp/src/hal/radio/bluetooth.zig, port/espressif/esp/src/hal/radio/ble/, port/espressif/esp/src/hal/radio/blob_osi.zig, port/espressif/esp/src/hal/radio/shared_heap.zig, port/espressif/esp/src/hal/radio/osi.zig, port/espressif/esp/src/hal/radio/callback_context.zig, port/espressif/esp/src/hal/analog/esp32_c6.zig, port/espressif/esp/build.zig, port/espressif/esp/ld/ble_heap.ld, port/espressif/esp/ld/esp32_h2/, port/espressif/esp/patches/esp32_h2_ble.zon, port/espressif/esp/src/hal/systimer.zig, port/espressif/esp/src/hal/sleep_h2.zig, examples/espressif/esp/build.zig

## Purpose

This doc adds the Espressif BLE controller (`libble_app.a`) on the ESP32-H2. The C6 controller
glue in `bluetooth.zig` is split into a chip-independent core, which both chips use, and a small
per-chip module. The H2 module brings up the controller without the Wi-Fi common init in
`radio.zig`.

BLE on both chips requires the build-level `with_ble` target and the comptime radio option. The design deliberately leaves out:

- BLE + IEEE 802.15.4 coexistence on H2, which has [its own design](esp32-h2-ieee802154-coex.md);
- modem sleep, light sleep and deep sleep in H2 BLE images;
- controller shutdown, as on the C6.

## Code map

- `ble/controller.zig` (new): `Core(Chip)`, the shared controller core. It holds `Controller`
  (queue, storage, overflow, phase, ISR table), `push`, the HCI event and ACL callbacks,
  `send_command`, `send_acl`, `receive`, the host transport adapters, `interrupt_handler`,
  `intr_alloc` and `intr_free` checked against `Chip.interrupt_sources`, `controller_assert`,
  the `ExtFuncs` table, the common `Config` fields, the `_putchar` and `os_mempool` exports,
  and the PHY tracker task. The file (not `Core(Chip)`) also holds `keys_enabled`, the
  process-wide flag that gates SMP key material, so `smp_hardware.zig` can read it without
  naming a `Chip`.
- `Chip` (a private adapter type in each chip's module): `interrupt_sources`, `InitError`, `Admission`, `Config`,
  `controller_init` (the `r_ble_controller_init` extern for that `Config`), `coex_funcs`,
  `reset_modem`, and the start steps `admit`, `pin_admission`, `prepare`, `clocks_on`, `configure`, `coex_init`,
  `public_address` and `phy_on`.
- `bluetooth.zig` (C6): becomes the C6 `Chip` plus re-exports of the core's public surface
  (`Controller`, `Error`, `Packet`, `PacketKind`, `host`, `SecurityProvider`,
  `interrupt_handler`). It keeps `radio.init`, the coex paths, `phy_enable`, the STA MAC + 2,
  the translate-c `Config`, the revision-dependent LP divider and the allowlist `4, 5, 7, 9, 10`.
- `esp32_h2_bluetooth.zig` (new): the H2 `Chip`, with the same re-exports. It holds the H2
  `Config` extern struct (in `ble/config_h2.zig` for the standalone layout check), clocks, LP timer, CPU check, MAC, PHY and the allowlist
  `15, 16, 3, 19, 20`.
- `esp32_h2.zig`: `bluetooth` imports `esp32_h2_bluetooth.zig` when `radios.ble` is set and
  stays `unsupported` otherwise. Use `hal.radio.ble_interrupt_handler` in the H2 interrupt
  options so vector selection can be resolved before `microzig.options`. Raw PHY and clock
  control helpers are available to H2 applications without BLE.
- `esp32_h2_clock_gates.zig`: applies shared modem gates. BLE applies a fixed BLE clock user
  during controller start under the interrupt mask. The portable 802.15.4 path keeps its own
  user state through the non-BLE clock helper.
- `clocks/esp32_h2_ble.zig`: holds the clock rates pinned by the H2 controller for its boot
  lifetime. The public clock configuration checks this state before changing the rates.
- `ble/abi.zig`: loses the `esp-wifi-driver` import, `Config` and `r_ble_controller_init`,
  which move to the chip modules. The other externs, `ExtFuncs` and `CoexFuncs` are shared.
- `ble/npl.zig`: `State` takes the callout service priority from the chip module, so the file
  no longer imports `timer.zig`. Its coex tests read
  `microzig.options.hal.radio.radios.coexistence()` instead of `radio.coex_enabled`.
- `callback_context.zig` (imported by `rtos.zig`) and `analog/esp32_c6.zig` (imported by
  `esp32_h2_clock_gates.apply` and the clock tree): the same `coex_enabled` routing.
- `blob_osi.zig` (new): the blob OSI pieces BLE needs, taken out of `osi.zig`: `gpa`,
  `callback_allocator`, `malloc`, `calloc`, `free`, `__assert_func`, and the task create and
  delete cores. It imports only `std`, `microzig`, `rtos.zig`, `shared_heap.zig` and
  `callback_context.zig` via the scheduler. `osi.zig` re-exports the allocator callbacks and keeps the Wi-Fi worker bookkeeping
  (`pp_task_hdl`, the retained worker) in thin wrappers.
- `drivers/src/ble/`: the shared Zig host, GATT and SMP stack. It uses `HCI_Transport`
  for controller I/O and `SMP_Crypto` for its crypto operations.
- `ble/smp_hardware.zig`: implements `SMP_Crypto` with `hal.aes` for AES-128 block
  encryption and `hal.ecc` for P-256. It uses the chip's BLE task RNG and refuses key
  operations outside task context or before `keys_enabled`.
- `sleep_h2.zig`: both sleep entry points reject H2 BLE images at compile time. Startup
  wake-cause capture and pad cleanup still run.
- `rng.zig`: a new `random_u32_spaced` for the controller hook. The H2 sampler re-checks
  the last data-register read in its critical section (see Spec rules).
- `hal.zig`: the H2 gate admits `ble` alone, and `ble` together with `ieee802154` in the
  coexistence layout. It rejects `wifi`.
- `build.zig`: `with_ble(target)` derives a C6 HP-core or H2 image-boot target with a RAM-resident heap.
  `with_ble_layout(target, layout)` derives the same BLE target for a custom linker script.
  On H2 it also adds the `esp-h2-ble-archives` module (`libble_app.a`, `libbtbb.a`).
- `ld/esp32_h2/rom_functions.ld`: PROVIDE lines from the IDF v6.1.1 `esp32h2.rom*.ld` scripts.

## Invariants

- Every non-radio image (C3, C6 and H2), and every H2 image without `radios.ble` (the portable
  802.15.4 images included), keeps the same flash payload as the base build, except where a
  shared change says otherwise: the scheduler's RAM placement ([esp-rtos.md](esp-rtos.md)
  invariant 11) changes every image that links `hal.rtos`, and the H2 ROM routine mapping
  changes H2 images that call those routines. The app descriptor's ELF digest and the image
  checksums derived from it may vary with ELF metadata. C3 and C6 radio images may change.
- No file in the H2 BLE import closure imports `hal/radio.zig`, the `hal/radio/` files
  `osi.zig`, `timer.zig`, `wifi.zig`, `coex.zig` and `bluetooth.zig`, or the `esp-wifi-driver`
  module. The closure follows every relative `@import` string from `esp32_h2_bluetooth.zig`,
  whether or not its branch is analyzed, so it does not depend on lazy analysis. Module
  imports (`microzig`, `std`) end the walk.
- The H2 `Config` is an `extern struct` that matches the pinned `esp32h2/esp_bt.h` layout,
  which has no `version_num` field between `main_xtal_freq` and `cpu_freq_mhz`.
- `ble` together with `ieee802154` on H2 is a compile error outside the
  `with_portable_ieee802154_coex` layout. In an H2 image with BLE alone the shared gates
  `CLK_BT_APB_EN`, `CLK_BT_EN`, `CLK_COEX_EN`, `CLK_ETM_EN` and `CLK_MODEM_SEC_APB_EN` are written only through
  the internal H2 clock gate helper during controller start.
- `hal.radio.bluetooth` exposes the controller, transport and host types on both chips.
  `Controller.start` owns the chip lifecycle hooks. The BLE RNG entry points and H2 clock pin
  are internal. `hal.rng.ble_spacing_timeouts` exposes the read-only timing diagnostic.
- The H2 BLE archives come only from `with_ble` and the coexistence layout built on it. The
  802.15.4-only target adds its own `libbtbb.a`, and the coexistence layout leaves that one out,
  so no H2 link line holds two copies.
- SMP key material is produced only in task context, only while a controller is `enabled`,
  and only from the chip's BLE task RNG.
- The ECC hardware block serves the SMP key pair and DH key on both chips. A second caller
  gets `Busy`.

## Decisions

- The controller transport, ISR table and hooks are shared through `ble/controller.zig`, and the
  C6 moves onto that core.
- The H2 BLE archives are a separate module that the BLE layout adds, never together with the
  802.15.4-only target.
- The controller task stack is 8192 on both chips. The IDF H2 default is 4096 (pinned
  `esp32h2/sdkconfig.h`); the H2 bench run reports the high-water mark.
- The H2 BLE examples reserve 48 KiB for the startup task's stack in `init_with_heap`,
  leaving RAM for the controller heap. Controller, worker and interrupt stacks are separate.
  The C6 examples retain their 160 KiB reserve.
- The controller `random` hook uses a bounded spin wait and is ISR-safe. SMP uses the task
  sampler for entropy and the shared host composes CMAC from hardware AES block operations.
- Both H2 sleep entry points are unavailable as soon as the image selects BLE. Light sleep
  changes the clock profile and can power down the modem, and deep sleep resets the digital
  domain (ESP32-H2 TRM v1.2 §§11.4–11.6). The controller pins clock frequencies and has
  no suspend, resume or shutdown path. See [ESP32-H2 sleep](esp32h2-sleep.md).
- `esp_restart` and the `_bss_*_btdm` and `_data_*_btdm` symbols get stubs only if the H2 link
  reports them undefined. The C6 links without them.

## Design tables

### Shared core

Phases of one `Controller`. The process-wide `active` pointer allows one claim per boot.

| Phase | Hardware doing | Entered by | Left by | Owner of the transition |
| --- | --- | --- | --- | --- |
| `idle` | off | declaration | `start` claims `active` after all admission checks pass | foreground |
| `starting` | clocks, PHY and controller coming up | `start` | `start` returns | `start` only |
| `enabled` | controller running | `start` success | never (no stop) | none |
| `failed` | partly started; ISRs may stay mapped | `start` error after the claim | never; needs a reboot | none |

`overflow` is a sticky flag in `starting`, `enabled` and `failed`: once set, `receive` returns
`ReceiveOverflow` until reboot. Failed enqueue and loss publication share one interrupt mask.
An oversized ACL packet or failed ACL copy queues a loss marker to wake a receiver on an empty
queue.

Ownership:

| Field | Written by | Read by | Guard |
| --- | --- | --- | --- |
| `active` | `start` (task), once | `interrupt_handler` (ISR), `intr_alloc` | critical section; never cleared |
| `Controller.phase` | `start` (task) | `send_command`, `send_acl`, `receive` (other tasks) | atomic store (release) and load (acquire); one writer |
| `keys_enabled` | `start`, on entering `enabled` | `smp_hardware` | atomic; set once in the same critical section as the enabled phase |
| `isrs` | `intr_alloc`, `intr_free` | `interrupt_handler` | critical section; the handler cannot run inside it |
| `queue` | `push` (controller task or ISR) | `receive` (one consumer task) | `rtos.Queue` |
| `overflow` | `push`, including ACL failure | `receive` | same critical section as enqueue |
| `npl_state` | `start` | NPL hooks | `npl.zig` |
| NPL event pool (free list and blocks) | `start` (task) creates it; `event_init`, `event_deinit`, `callout_init`, `callout_deinit` and the callout worker take and return blocks (any context) | the same functions | critical section in `os_memblock_get` and `os_memblock_put` |
| `blob_osi.gpa` | `radio.init` (C6), `prepare` (H2) | C6 BLE admission, `malloc`, `free`, task hooks | C6 BLE admission and radio init/deinit share the radio init lock. H2 assigns the supplied allocator during preparation. BLE registers its hooks after publication. |
| BLE task handles, live and retired lists, stack probe | task hooks, NPL callout worker | task hooks, stack probe, NPL callout worker | scheduler critical section for publication, list changes, detach, and the stack scan |
| RNG last-read time (H2) and controller timing failure count | `random_u32_spaced` (any context), the sampler (timestamp only) | both RNG paths and `ble_spacing_timeouts` | critical section |
| Callout deadline and queued expiry | NPL caller and worker | NPL caller and worker | critical section shared by reset, stop and expiry enqueue |
| H2 BLE clock profile | `start`, once | clock configuration, RNG hook | validation, pin, and claim share the interrupt mask used by clock configuration |
| H2 modem access mode | BLE `prepare`, once | APM on modem bus transactions | critical section for the field update and readback |

Events x phases. `idle` never sees an event: no source is mapped and the HCI callbacks are not
registered.

| Event | `starting` | `enabled` | `failed` | Cleared |
| --- | --- | --- | --- | --- |
| `interrupt29`, mapped source pending | dispatch to every slot whose source is pending | same | same | by the blob's callback (level type) |
| `interrupt29`, no slot pending | return | return | return | n/a |
| HCI event callback | queue; a full queue sets `overflow` and returns -1 | same | same | buffer freed in the callback |
| ACL callback | queue; a full queue, oversized packet or failed copy sets `overflow` and returns -1 | same | same | mbuf chain freed in the callback |

Packets queued in `starting` stay queued across the move to `enabled` or `failed`; no
reconciliation is needed because the queue outlives the transition. The callout worker clears the
deadline and queues a single expiry under the same critical section. Reset and stop remove that
expiry while it is queued, then publish the new deadline or clear it, respectively. An event
already dequeued belongs to the consumer.

Entry points x phases. "ISR" means `callback_context.in_isr()`.

| Call | Context | `idle` | `starting` | `enabled` | `failed` |
| --- | --- | --- | --- | --- | --- |
| `start` | Run the admission checks below in every phase | Claim and prepare | `AlreadyStarted` after admission | `AlreadyStarted` after admission | `AlreadyStarted` after admission |
| `send_command`, `send_acl` | task; ISR gets `WouldBlock` | `NotEnabled` | `NotEnabled` | run | `NotEnabled` |
| `receive` | task; ISR gets `WouldBlock` | `NotEnabled` | run | run | run |
| transport adapters | as the call they wrap | as wrapped | as wrapped | as wrapped | as wrapped |

Before checking the singleton, `start` rejects ISR calls with `WouldBlock` and checks for
`RtosNotInitialized`. After the scheduler is initialized, a marked C6 coexistence callback
also gets `WouldBlock`. The chip adapter checks its clock configuration. Before claiming an
idle controller, `start` requires the supplied allocator and the effective blob allocator
to have their vtable and `alloc`, `resize` and `free` entries in internal RAM. The effective
allocator on C6 is the attached heap in coexistence, the published allocator of an existing
exclusive radio owner, or the supplied allocator when acquiring the first exclusive reference.
C6 holds the radio init lock from before it reads the route until it acquires the reference.
The same lock protects init and deinit, including publication and release of the first owner's
allocator. `AllocatorNotResident` leaves the controller idle and preserves the radio reference
count. H2 uses the supplied allocator and publishes it before registering hooks.

The `ExtFuncs` hooks are registered in `starting`, so they are never called in `idle`. IDF marks
the `reset_modem`, `assert` and `random` wrappers `IRAM_ATTR` (IDF v6.1.1
`bt/controller/esp32h2/bt.c`: `esp_reset_modem`, `osi_assert_wrapper`, `osi_random_wrapper`),
so the core treats those three as callable from an ISR.

| Hook | Context | `starting` | `enabled` | `failed` |
| --- | --- | --- | --- | --- |
| `intr_alloc`, `intr_free` | task; critical section inside | run | run | run |
| `malloc`, `free` | task; asserted | run | run | run |
| `task_create`, `task_delete` | task; asserted | run | run | run |
| `assert` | any | panic | panic | panic |
| `random` | any | run, bounded spacing wait | run, bounded spacing wait | run, bounded spacing wait |
| `ecc_key`, `ecc_dh` with `hal.radio.ble_controller_p256` | task; ISR returns -1 | -1 | run | -1 |
| `ecc_key`, `ecc_dh` without it | task; logs a warning | -1 | -1 | -1 |
| `reset_modem` | any; critical section inside | run | run | run |

The hook return values on both chips follow these IDF v6.1.1 sources.

| Hooks | Source and failure result |
| --- | --- |
| Interrupt allocation and free | `bt/controller/{esp32c6,esp32h2}/bt.c` `esp_intr_alloc_wrapper` and `esp_intr_free_wrapper` forward `esp_hw_support/intr_alloc.c` errors. A rejected source or bad free handle returns `ESP_ERR_INVALID_ARG`, an unclaimed controller returns `ESP_ERR_INVALID_STATE` on allocation, and a full vector table returns `ESP_ERR_NOT_FOUND`. Free clears the output handle. |
| Blob allocation, assertion, random, task delete and modem reset | Both `bt.c` files' `ext_funcs_ro` use `bt_osi_mem_malloc_internal` (null on failure), the fatal `osi_assert_wrapper`, `osi_random_wrapper` (a word), and void free, delete and reset hooks. |
| Task create | Both `bt.c` `task_create_wrapper` functions forward `xTaskCreatePinnedToCore`. FreeRTOS `projdefs.h` defines allocation failure as -1. The pinned controller enable path checks that value. All Zig rejections return it. |
| ECC | Both `bt.c` `esp_ecc_gen_*` wrappers return -1 when the operation is unavailable. `ble_sm_alg_gen_*` return `BLE_SM_KEY_ERR` (0x17) when the operation fails. MicroZig's opt-in `ecc_dh` also returns Invalid HCI Command Parameters (0x12) for a peer key off the curve, the status Bluetooth Core v6.2 Vol 4 Part E §7.7.65.9 gives an invalid remote key. |
| Coexistence | Both `bt.c` `s_osi_coex_funcs_ro` tables expose void status-bit hooks and null optional sleep and priority hooks. |
| HCI delivery | `bt/porting/transport/src/hci_transport.c` EVT and ACL controller TX and `hci_driver_standard.c` signal an unavailable receiver with -1. MicroZig also uses it when an event or ACL cannot be delivered and retains the sticky overflow flag. It accepts packets during controller startup as described above. |
| NPL events and queues | `npl_os_freertos.c` `npl_freertos_event_init` and `npl_freertos_eventq_init` assert on allocation failure. `npl_freertos_eventq_get` returns null on empty or timeout. Other event and queue hooks return void, a Boolean state or an argument pointer. |
| NPL mutexes and semaphores | `npl_os_freertos.c` `npl_freertos_mutex_*` and `npl_freertos_sem_*` return `BLE_NPL_INVALID_PARAM` (3) for missing objects or object allocation failure, `BLE_NPL_TIMEOUT` (6) on pend timeout, and `BLE_NPL_BAD_MUTEX` (5) on a release by a non-owner. A failed semaphore give asserts. |
| NPL callouts | H2 follows the asserting pool paths in `npl_os_freertos.c:1014–1021` and `:255–266` and stops through the radio fail-stop. C6, BLE-only and coexistence, returns `BLE_NPL_ENOMEM` (`nimble_npl.h:36`) for either allocation and rolls back a partial allocation, where IDF returns -1 for the callout and asserts on its nested event. MicroZig serves callouts from its existing worker without creating a timer for each callout. `npl_freertos_callout_reset` maps invalid timer arguments to `BLE_NPL_INVALID_PARAM`. MicroZig uses this result for delays outside its signed millisecond range. Inactive or expired callout queries return zero as applicable. |
| Other NPL hooks | `npl_os_freertos.c` `npl_funcs_ro` leaves the optional ISR setter null and returns scheduler state, task ID, milliseconds or interrupt state. The ESP timer conversions are 32-bit millisecond identities and succeed for the full input range. |

#### Callbacks in RAM

The controller calls its porting callbacks from code it links into `.iram1`, and it keeps
pointers to the NPL and `ExtFuncs` tables, reading them on every call. On both chips the core
uses IDF v6.1.1's placement for the tables and the callbacks below.

| Placed in RAM | IDF v6.1.1 source |
| --- | --- |
| The NPL table and the `ExtFuncs` table (`.dram1`) | `npl_os_freertos.c` `npl_freertos_funcs_init` copies `npl_funcs_ro` into internal RAM; both `bt.c` files' `ext_funcs_ro` is writable data |
| Every NPL callback except the queue, mutex, semaphore and callout init and deinit callbacks (`.ram_text`) | `npl_os_freertos.c` `IRAM_ATTR` |
| The NPL event pool: every NPL event, a callout's included, comes from an `os_mempool` of `evt_count` events, where `r_ble_get_npl_element_info` reports `evt_count` for the controller configuration | `npl_os_freertos.c` `npl_freertos_mempool_init` with `OS_MEM_ALLOC`, and `npl_freertos_callout_init`, which initializes the callout's event from that pool; `BLE_HOST_EV_COUNT` is 0 without the NimBLE host |
| The scheduler code those callbacks call | `components/freertos/linker.lf`; see [esp-rtos.md](esp-rtos.md) invariant 11 |
| `os_memblock_get`, `os_memblock_put` and their helpers | `bt/porting/mem/os_mempool.c` `MEMPOOL_IRAM_ATTR` |
| The `assert`, `random` and `reset_modem` hooks | Both `bt.c` files: `osi_assert_wrapper`, `osi_random_wrapper`, `esp_reset_modem` |
| The SYSTIMER reads and waits those callbacks make, inlined (`systimer.Unit.*_resident`) | `esp_timer` and `esp_random`, which IDF keeps in IRAM |
| The 64-bit division routines, `memcpy`, `memmove` and `memset`, from ROM in every C6 and H2 image | `esp_rom/esp32h2/ld/esp32h2.rom.libgcc.ld`, `esp32h2.rom.libc.ld`, `esp32h2.rom.libc-suboptimal_for_misaligned_mem.ld`; see [esp-rtos.md](esp-rtos.md) table 7 |

The port's cache-off callbacks exit to flash on fatal errors through cold
`fail` or `fail_*` functions, as IDF's IRAM callbacks leave through `assert`.
Code in RAM avoids aggregate temporaries that would be copied from flash.

After `configure` builds the configuration, the core queries `r_ble_get_npl_element_info`
and allocates the pool from the allocator passed to `start`, before it initializes the
controller. IDF's `esp_bt_controller_init` also sizes the pool before controller init, though
it does so before enabling the BLE clocks. `event_init` keeps finding an existing event
by handle address, since the blob can pass uninitialized storage. An event the blob abandons
without `event_deinit` stays taken, so the pool turns that leak into exhaustion. Exhaustion in
`event_init` stops through the [radio fail-stop](esp-radio.md#radio-fail-stop) with
`BLE NPL event pool exhausted` in every image, as IDF's `BLE_LL_ASSERT(event)` aborts. A failed
`eventq_init` allocation stops with `BLE NPL allocation failed`. In `callout_init` a failed
callout or event allocation keeps its per-chip outcome: H2 stops through the fail-stop, and C6
returns `BLE_NPL_ENOMEM` after releasing the callout. Heap failures on these paths also update
the [exhaustion record](esp-radio.md#exhaustion-record): the controller wraps the allocator passed
to `Controller.start` in the recording allocator before the NPL uses it, on H2 and on C6 alike.
`ble/npl.zig:fail` is in `.ram_text` and stops through the radio fail-stop in every image, H2
included, so an H2 or single-radio C6 image no longer reaches its panic handler for an NPL fault.

For [#150](https://github.com/valthon/microzig/issues/150), the `ExtFuncs`
`malloc` and `free` hooks run from RAM. Their inlined size-prefix operations are
shared with `blob_osi`, whose Wi-Fi callbacks keep their ordinary placement and logging.
The BLE hooks reject ISR callers and return null on allocation failure without logging.
IDF v6.1.1 leaves its hook entry points `bt_osi_mem_malloc_internal` and
`bt_osi_mem_free_internal` in flash (`bt/porting/mem/bt_osi_mem.c`) and keeps the
underlying heap in IRAM (`HEAP_IRAM_ATTR` and `components/heap/linker.lf`).

The `with_ble` layouts keep the standard `microzig.Allocator` vtable,
its entries, the chunk helpers, the interrupt mutex methods and LLVM's merged
constant pool used by the allocator in internal RAM. Image boot uses
`ld/ble_heap.ld`. C6 direct boot places the heap sections at the start of the
contiguous RAM range copied by startup. C6 flashless loads all text and read-only
data into RAM. For a custom script, set the derived target's `linker_script`
before calling `with_ble_layout(target, .image_boot)`. On C6, use `.direct_boot`
or `.flashless` for scripts that follow those stock layouts. The helper preserves
the target's linker generation settings and supplies default
`__ble_heap_ram_start` and `__ble_heap_ram_end` symbols for every layout. They
span `IRAM`, through the end of `DRAM` on flashless C6.

Custom C6 direct-boot scripts follow `direct_boot_sections.ld`. Declare
`PROVIDE(_ble_heap_size = 0)` and use that size to place `.ram_text` and `.data`
after the BLE prefix at their RAM and load addresses. Startup copies the
entire initialized span from `microzig_data_load_start` to
`[microzig_data_start, microzig_data_end)`. The fragment places its sections
at the start of the copy, which can follow padding in flash.

The mutex state lives in
the allocator instance. The core allocator's explicit invariant panics form
their literal arguments in registers and call the panic handler directly.
Custom allocators must keep their state, backing memory and complete cache-off
paths resident. `AllocatorNotResident` checks the vtable and entry addresses in every
build mode. The linked-image cache-off guarantee for the standard allocator and BLE hooks
applies to ReleaseSmall. Debug and other modes can emit calls or safety checks in flash even
when the allocator passes the address check.
Callout, queue, mutex and semaphore init still use the allocator passed to `start`.

The checked images are linked with `--emit-relocs`, which changes only the order in which the
linker places `.eh_frame` and `.eh_frame_hdr`. `zig build test-ram-placement -Doptimize=ReleaseSmall`
in `examples/espressif/esp`, which the ReleaseSmall build also runs, reads C6 BLE
scan images for all three boot layouts, a C6 Wi-Fi + BLE image and an H2 BLE image.
For direct boot it checks that every nonempty, allocated RAM section with file
contents lies entirely inside the startup copy destination. This includes both
BLE heap sections, `.ram_text`, `.data` and any custom initialized RAM section.
The checker uses the ELF load segments to verify that each section's load and
RAM offsets from the start of the copy agree. The flash source is relative to
the C6 direct-boot mapping at `0x42000000`. [ESP32-C6 TRM v1.2 §5.3.3.1](https://documentation.espressif.com/esp32-c6_technical_reference_manual_en.pdf#page=172)

From the table roots it follows every retained relocation through
linked code and data in RAM, the scheduler's included, plus direct branches and
address loads resolved by the assembler. It requires every populated NPL slot and
the five RAM hooks in the ExtFuncs table, and checks the standard allocator's
vtable and all four entries as roots. It rejects unsupported relocations, addresses
outside linked RAM and ROM, and flash references outside documented panic paths.
For direct core allocator panics, it uses relocations for the literal address and
the immediate call to the panic handler, and checks the argument instructions
between them. The trap vector's interrupt-stack setup uses a local assembly
symbol and the paired stack address relocations. It fails on literal flash pointers in
initialized RAM data, follows a literal pointer into another linked symbol, at its
start or inside it, as it follows a relocated one (conservatively: a number that only
falls in such a symbol is followed too, which can report an access that cannot happen,
never miss one), and fails on a `lui` whose address, plus a
12-bit offset, could reach flash. The threat model is code Zig/LLVM emits from in-bounds Zig and the
pinned controller blobs. The walk does not trace accesses outside the object
named by a relocation, addresses built by shifts or arithmetic beyond LUI/AUIPC
pairs, packed unaligned literal pointers, fallthrough past the end of a function,
or addresses supplied at runtime. The standalone step fails unless it runs in
ReleaseSmall with at least one checked image selected. A flash address caught at
formation still fails if the value later moves through a branch join, a tail call,
or a stack spill. Linked fixtures with the same tables check that a clean image passes and that each
of those shapes, a RAM pointer to flash, a call into flash and a heap function
calling flash, fails. Debug and ReleaseSafe
images keep safety panics whose messages are in flash, so the check covers ReleaseSmall images.

The create hook requires output storage. The C6 and H2 pinned IDF v6.1 `libble_app.a`
callers `r_ble_controller_enable` and `r_ble_log_async_init` pass addresses for their handles.
The hook prepares the task off the ready queue, then registers its stack probe and publishes
an opaque handle before the task can run. The NPL current-task ID uses the same handle for a
blob-owned task. Handles are unique for the boot.

External deletion removes the handle and stack probe and detaches the task in the same
scheduler critical section. The deleting task owns reclamation after that section. Self-delete
removes the handle and probe, queues the task for reclamation, and switches stacks while still
in the critical section. The NPL callout worker reclaims the retired allocation from another
stack on its next poll. A delete using an already retired handle has no effect.

HCI receive treats zero as a poll. NPL event, mutex and semaphore waits treat zero as nonblocking
and preserve the forever sentinel. Positive finite waits and delays round up, add one scheduler
tick for the phase of the first tick, and saturate at the largest duration the scheduler represents.
The event queue takes both wrap-count and tick snapshots under the same interrupt mask that
covers the semaphore wait. NPL extends the SYSTIMER counter under the interrupt mask and samples
it even when no callout is armed. Dispatch allows one extra timer tick for clock phase. Callout
queries and the current time use the same extended timeline before conversion to IDF's 32-bit
millisecond ABI. The private PHY tracker and C6 coexistence timer also allow for clock phase.
The coexistence worker may rescan ahead of its deadline and dispatches only after its deadline.

Timing budget:

| Quantity | Value | Source | Used in |
| --- | --- | --- | --- |
| PHY tracking period | 1 s | IDF v6.1.1 `esp_phy/Kconfig` `ESP_PHY_PLL_TRACK_PERIOD_MS` default | tracker task |
| `random` hook | busy-wait the rest of the sampler spacing, 1536 APB cycles (48 us at 32 MHz APB, 96 us at the admission floor) plus up to two SYSTIMER ticks for rounding and phase, then one read; no RTOS call | IDF `bt.c` `osi_random_wrapper` is `IRAM_ATTR`; `hw_random.c` `esp_random` busy-waits the same spacing | `random_u32_spaced` |
| H2 sampler spacing | at least 1536 APB cycles between data-register reads | IDF v6.1.1 `esp_hw_support/hw_random.c` `APB_CYCLE_WAIT_NUM` (H2) | `rng.ble_random_u32` |
| RC32K power-up settle (H2) | 300 us | IDF v6.1.1 `esp_hw_support/port/esp32h2/include/soc/rtc.h` `SOC_DELAY_RC32K_ENABLE` | LP timer switch |
| BLE RTC ticks delay (H2) | at least two full 100 kHz ticks, with one extra count for phase | IDF `modem_clock_impl.c` `modem_clock_select_ble_rtc_timer_clk_workaround`; `bt.c` `s_bt_lpclk_freq` | LP timer switch |
| LP timer rate (H2) | 100 kHz = 32 MHz / (319 + 1) | IDF `bt.c` `MAIN_XTAL_FREQ_HZ`, `s_bt_lpclk_freq`, `esp_bt_rtc_slow_clk_select` | `Config.rtc_freq`, `LP_BLETIMER_DIV_NUM` |

Each SYSTIMER snapshot in a bounded BLE delay runs under the interrupt mask. A delay also caps the number of snapshots by the requested
tick count, so a stall between snapshots ends the wait independently of SYSTIMER. The BLE RTC
workaround polls the actual counter at most 4096 times and stops and clears it on every exit.
`patches/esp32_h2_ble.zon` records the register sequence used by the pinned controller archive
for the call from IDF v6.1.1 `modem_clock_impl.c`. H2 startup returns `ClockTimeout` if it cannot
prime the RNG, settle RC32K or observe the BLE RTC tick delay.

Spec rules:

- HCI packets: a command is 3 to 258 bytes with a matching length; ACL is 4 to 259 bytes with a
  matching length and no broadcast flags (Core Vol 4 Part E §5.4.2).
- `ExtFuncs` and `CoexFuncs` versions and magics are the same on both chips. The `Config`
  version `0x20260123` and magic `0x5a5aa5a5` match both pinned `esp_bt.h` headers.
- Controller task: priority `min(23, highest)` and stack 8192 on both chips.
- `random`: on H2, `random_u32_spaced` busy-waits whatever remains of the sampler spacing since
  the last data-register read, then reads once through the sampler's ECO-aware `sample`. IDF's
  `IRAM_ATTR` wrapper calls `esp_random`, which uses the same spacing constant and XORs
  multiple reads. The MicroZig hook never calls the RTOS. `prepare` enables and settles the RNG
  gates and establishes the first sample timestamp with one task-context `rng.ble_random_u32`.
  C6 uses a two-microsecond SYSTIMER delay with interrupts masked. If timing cannot be verified,
  the controller hook returns one hardware read and increments `ble_spacing_timeouts` because
  its ABI has no error result. H2 drops the unusable timestamp and waits a full interval after
  the next valid snapshot. The hook feeds the controller's link-layer PRNG (`r_ble_ll_rand`).
- SMP entropy (both chips): the provider performs key operations in task context, and so do
  the `ecc_key` and `ecc_dh` hooks in an image that sets `hal.radio.ble_controller_p256`;
  without it the hooks return -1 and perform none. Random bytes and private scalars come from
  the fallible `rng.ble_random_u32` on H2 and `rng.c6_ble_random_u32` on C6. A timing failure
  propagates as `CryptoFailed`. Key operations refuse (`CryptoFailed`, or -1 at the ABI) until
  `keys_enabled`. With the option, `ecc_dh` answers a peer key off the curve with 0x12
  (Invalid HCI Command Parameters) before any operation on the private key, and a hook whose
  key operation fails returns 0x17 (`BLE_SM_KEY_ERR`). While the controller is
  enabled, the RF subsystem feeds its ADC noise into the RNG (IDF v6.1.1
  `docs/en/api-reference/system/random.rst`; on ESP32-H2 the RF subsystem is "Bluetooth or
  802.15.4 Thread/Zigbee").
- All H2 RNG entry points share one sample history. The BLE task adapter and controller hook
  require BLE at compile time. H2 task reads recheck the last data-register read under the
  interrupt mask. A hook read during a task wait restarts spacing. If spacing still needs
  to be satisfied after eight waits, the caller keeps its FIFO ticket and begins another
  batch of waits. It sleeps for one RTOS tick between batches when the scheduler is running
  and retries with interrupts enabled before scheduler startup. Only a SYSTIMER snapshot
  or wait failure returns a timeout. The same retry applies to `random_u32`, buffer reads,
  and the H2 SMP entropy source.
- `reset_modem`: when `opts` is 5 and `start` is non-zero, pulse `RST_BTMAC` (bit 16)
  and `RST_BTBB` (bit 18) together. In a C6 coex image the C6 module arms the coex hardware
  timer before the pulse and disables the timer on a stop request. See IDF v6.1.1
  `bt/controller/{esp32c6,esp32h2}/bt.c:esp_reset_modem` and
  `soc/{esp32c6,esp32h2}/include/modem/modem_syscon_reg.h`.

### Per-chip start sequence

The core runs these steps in this order.

| Step | C6 | H2 |
| --- | --- | --- |
| Admission before the claim | Reject ISR and marked coexistence callbacks with `WouldBlock` and require an initialized RTOS. Check the CPU clock under the claim's interrupt mask. Under the radio init lock, check the supplied allocator and the effective heap, which can belong to an existing exclusive C6 owner or be the coexistence shared heap. `AllocatorNotResident` leaves the controller unclaimed and the radio reference count intact. Retry once both allocators are resident. | Reject ISR with `WouldBlock` and require an initialized RTOS. Check the supplied allocator and validate and pin the CPU and APB profile under the claim's interrupt mask. `AllocatorNotResident` leaves the controller unclaimed. Retry with a resident allocator. |
| `prepare` (after the claim; a failure enters `failed`) | Acquire the radio reference while still holding the radio init lock. | select TEE for modem master M4, verify readback (`ModemAccessDenied` on failure), and set `blob_osi.gpa` in one critical section. Then take one `rng.ble_random_u32` sample to enable and settle the RNG before the hooks are registered. |
| CPU check | PCR PLL root / 3, 160 MHz (C6 TRM §8.2.4.1, cited in `bluetooth.zig`) | `clocks.read_frequencies()` reports 48, 64 or 96 MHz (IDF v6.1.1 `esp_system/port/soc/esp32h2/Kconfig.cpu`, non-FPGA choices) and APB at least 16 MHz. The floor keeps the 1536-cycle wait from IDF v6.1.1 `esp_hw_support/hw_random.c` within the 100 us wait budget after adding the SYSTIMER phase allowance of one tenth of the default 1 ms tick in `rtos.Options`. Other rates return `InvalidCpuClock`. |
| `clocks_on` | MODEM_SYSCON and MODEM_LPCON gates | `esp32_h2_clock_gates.apply` with one BLE user, then `CLK_MODEM_SEC_EN`, `ECB`, `CCM`, `BAH`, `BLE_TIMER_EN`, `BLE_TIMER_APB_EN` directly |
| MAC reset | `RST_BTMAC`, `RST_BTMAC_APB`, `RST_BLE_TIMER`, `RST_MODEM_SEC` | pulse BT MAC, BT MAC APB, and BLE timer in order, then the modem security resets together with `ECB`, `CCM` and `BAH` (IDF `modem_clock.c` BT `mac_reset` and `modem_syscon_ll.h`) |
| LP timer | MODEM_LPCON `LP_TIMER_CONF`, XTAL, divider by revision | RC32K workaround (below), then `LP_SEL_XTAL` and `LP_BLETIMER_DIV_NUM` 319 |
| `configure` | common fields, `main_xtal_freq` 40, `version_num` = revision, `cpu_freq_mhz` 160 | common fields, `main_xtal_freq` 32, `cpu_freq_mhz` = the measured CPU MHz |
| NPL event pool | `r_ble_get_npl_element_info` on the configuration, then allocate `evt_count` events | same |
| `coex_init` | `coex_init` in a coex image | none; `CoexFuncs` are no-ops |
| `public_address` | STA MAC + 2, reversed | eFuse base MAC (`efuse_h2.read_mac`), reversed (IDF `Kconfig.mac`, `mac_addr.c`: BT uses the base MAC on H2) |
| `phy_on` | `phy_enable`, `bt_bb_v2_init_cmplx(1)`; in a coex image the shared PHY modem | `register_chipv7_phy(null, null, .full)`, `bt_bb_v2_init_cmplx(1)` (IDF `phy_init_esp32hxx.c` `esp_phy_enable`, `btbb_init.c`) |
| tracker | private task unless coex | private task |

The H2 RC32K workaround (`SOC_MODEM_CLOCK_BLE_RTC_TIMER_WORKAROUND`; IDF `modem_clock.c`
`modem_clock_select_lp_clock_source`, `modem_clock_impl.c`, `hal/esp32h2/modem_clock_hal.c`):
record PMU `HP_SLEEP_XPD_RC32K`; if it is off, power RC32K and wait the settle time; select RC32K
(`LP_SEL_XTAL32K` 1, `LP_BLETIMER_32K_SEL` 1); deselect all and select XTAL with the divider; if
RC32K was off, wait for two full BLE RTC ticks with a bounded poll and restore RC32K power.

### H2 ownership

| Resource | Owner | Rule |
| --- | --- | --- |
| `TEE.M4_MODE_CTRL.M4_MODE` | H2 BLE `prepare` in BLE images, portable RF lease in 802.15.4 images | BLE holds TEE mode for the boot because the controller has no shutdown API. The portable RF lease restores the previous mode when it releases the modem. In the combined image the common radio reference owns it ([ownership](esp32-h2-ieee802154-coex.md#2-ownership)). |
| BT MAC, BLE timer, modem security gates and resets | H2 BLE module | written in `clocks_on` and MAC reset |
| `CLK_BT_APB_EN`, `CLK_BT_EN`, `CLK_COEX_EN`, `CLK_ETM_EN`, `CLK_MODEM_SEC_APB_EN`, FE gates | H2 BLE startup or portable 802.15.4 lease; in the combined image, the clock user count | only through the shared clock gate helper, or in the combined image through `analog/esp32_c6.zig` |
| LP_CLKRST `LPPERI`: `LP_SEL_*`, `LP_BLETIMER_32K_SEL`, `LP_BLETIMER_DIV_NUM` | H2 BLE module, at start | field-wise updates in a critical section preserve `LP_I2C_CLK_SEL` and `LP_UART_CLK_SEL` |
| PMU `HP_SLEEP_XPD_RC32K` | H2 BLE module, during the switch | field-wise updates in a critical section preserve RNG oscillator settings and restore the recorded RC32K state |
| LP_CLKRST `LP_CLK_PO_EN` RNG gates | `rng.zig` | set, never cleared |
| ECC block | `hal.ecc` | one owner at a time |

The BT MAC fetches its schedule from SRAM. Modem master M4 resets to REE2, and the enabled
APM filters can deny that access. IDF opens the access paths in `bootloader_init_mem`.
MicroZig H2 BLE selects TEE for the modem before starting NPL or initializing the controller
and leaves the filters and other masters alone. See IDF v6.1.1
`esp_hal_security/include/hal/apm_types.h:APM_MASTER_MODEM`,
`soc/esp32h2/register/soc/tee_reg.h:TEE_M4_MODE`, and
`bootloader_support/src/bootloader_mem.c:bootloader_init_mem`.

### H2 events

| Source | C6 | H2 | Routed |
| --- | --- | --- | --- |
| BT MAC | 4 | 15 | yes |
| BT BB | 5 | 16 | yes |
| BT BB NMI | 6 | 17 | rejected |
| LP BLE timer | 7 | 3 | yes |
| Coex | 8 | 18 | rejected |
| BLE timer | 9 | 19 | yes |
| BLE security | 10 | 20 | yes |

The H2 sources come from IDF v6.1.1 `soc/esp32h2/include/soc/interrupts.h`. Both chips use
`interrupt29`, level type, highest priority, up to 8 slots. The rtos uses `interrupt31`. The
portable 802.15.4 driver also claims `interrupt29`, so BLE moves to `interrupt28` in the
combined image.

### H2 symbols and archives

`with_ble` adds `libble_app.a` and `libbtbb.a`; the stock H2 module already has `libphy.a`,
`libcoexist.a` and `libprintf.a`. The other `libble_app.a` externals resolve as follows:

- `os_mempool_*`, `os_memblock_*`, `os_ext_mempool_register_cb`: the core's `os_mempool` exports.
- `malloc`, `free`, `__assert_func`: strong exports of the `blob_osi` functions from the H2
  module. On the C6 they stay weak exports in `osi.export_symbols`.
- `memcpy`, `memmove`, `memset` and the signed and unsigned 64-bit division and remainder
  helpers: ROM bindings from `ld/esp32_h2/runtime_rom.ld`. Both the stock H2 target and
  `with_ble_layout` include this file so an older custom script can still resolve these calls to ROM.
- `memcmp`, `strlen`, `__popcountsi2`, and the soft-float helpers that `libprintf.a`
  needs: compiler_rt.
- `strcmp`, `strncmp` (`esp32h2.rom.libc-suboptimal_for_misaligned_mem.ld`), `abs`
  (`esp32h2.rom.libc.ld`), `ets_printf` and `rom_gpio_matrix_out` (`esp32h2.rom.ld`), and
  `esp_rom_gpio_connect_out_signal` (`esp32h2.rom.api.ld`): PROVIDE lines in
  `rom_functions.ld`.
- `printf`, `sprintf`: `libprintf.a`, whose `_putchar` is the core's silent export.
- `esp_restart`, `_bss_*_btdm`, `_data_*_btdm`: see Decisions.

The SMP self-test uses NVS through `hal.flash`. H2 BLE uses the image-boot path, so its flash
range check omits the weak `microzig_data_load_start` reference used for direct boot.

Selecting BLE on a stock target fails to compile. The HAL requires the `with_ble`
import on C6 and the `esp-h2-ble-archives` import on H2. The build helper accepts
C6 image-boot (including XIAO C6), direct-boot and flashless targets, and H2 image-boot targets.
It selects placement using the stock linker layout, which derived targets may
keep while selecting a different output format.

## Prior art

- `bluetooth.zig` (C6): the sequence, transport, allowlist and hooks the core is cut from.
- IDF v6.1.1 `components/bt/controller/esp32h2/bt.c`: the reference sequence. It differs from
  the C6 `bt.c` in the `Config` layout, the 32 MHz crystal and the missing Wi-Fi power-clock
  workaround.
- IDF v6.1.1 `esp_phy/src/phy_init_esp32hxx.c` `esp_phy_enable`: the H2 PHY enable differs from
  the C6 path. It calls `register_chipv7_phy(NULL, NULL, PHY_RF_CAL_FULL)` on the first enable and
  `phy_wakeup_init` after that, with no `phy_init_param_set` or `phy_bbpll_en_usb` (neither is
  in the H2 `libphy.a`).
- `radio/ieee802154/portable_variant.zig`: the H2 PHY bring-up and the `with_portable_ieee802154`
  pattern that `with_ble` uses. It keeps separate `ClockUsers` state because the two radios
  have separate images. Its `phy_tracker_h2.zig` needs the portable scheduler, so BLE keeps
  the core's tracker task.
- [esp-ieee802154.md](esp-ieee802154.md): the byte-identity method for an opt-in H2 radio.
- `rng.zig`: the H2 sampler and its host timing model, which the re-read rule extends.

## Shared patterns

- [esp-radio.md](esp-radio.md): NPL, OS memory pool, PHY tracking and the single-radio heap.
- [esp-shared-registers.md](esp-shared-registers.md): field-wise updates of MODEM_SYSCON, PCR
  and LP_CLKRST registers shared with other drivers.
- [interrupts.md](interrupts.md): the ISR slot table behind one CPU interrupt.

## Evidence

- Host tests in `port/espressif/esp` (`zig build test`): the H2 `Config` size and every field
  offset against a translate-c of the pinned `c/include/esp32h2/esp_bt.h`, with the include
  paths `c/headers`, `c/include`, `c/include/esp32h2` and `src/hal/radio/libc_dummy_include`
  (this translate-c already succeeds for RV32); the LP divider; both allowlists;
  both writes of the `reset_modem` pulse, the H2 M4 mode write and rejected readback;
  the H2 start-step order (clocks on before the ticks delay) with a recording
  fake, including both clock timeout paths; admission before a claim and with an existing
  claim on both chips, including marked C6 coexistence callbacks and masked clock pinning;
  H2 HCI/NPL positive waits and callout polling at 100 Hz; callout expiry across millisecond
  boundaries; both callout queries across native timer rollover; reset and stop after queued
  expiry and NPL failure return codes on both chips; H2 allocation
  fail-stops through the NPL table with an H2 host configuration and C6 coexistence allocation
  rollback; and the RNG interleaving, stall and fallback
  cases. The BLE task tests schedule deletion at
  publication and detach and verify deferred reclamation after self-delete.
- NPL event pool: host tests cover exhaustion in `event_init` (fail-stop) and in `callout_init`
  on each chip, re-initialization of a live handle without taking a block, and callout
  deinit returning the event. Hardware runs on C6 and H2 report the pool's lowest free
  count after scanning, connecting and the coexistence self-test.
- Import closure: a build step in `port/espressif/esp` walks the relative `@import` strings
  from `esp32_h2_bluetooth.zig` and fails on any file the Invariants name. The checker uses
  slash-separated paths for the forbidden-file and visited sets, and a host test covers
  Windows-style separators.
- Link: `zig build test-h2-ble-link -Doptimize=ReleaseSmall` in the ESP examples links the
  H2 HCI and SMP self-tests with the pinned archives. The links require no restart or BTDM
  section stubs.
- Negative builds in `examples/espressif/esp/build.zig`: `radio.bluetooth` leaves the
  `h2-unsupported-*` list; new builds check `ble` with `ieee802154` on H2 without the
  coexistence layout, and `ble` on the
  stock H2 target. Separate negative builds check both H2 sleep entry points with BLE selected
  and the internal task RNG through the public HAL. Host tests pin the Bluetooth namespaces
  to the application API. Negative BLE builds check the raw H2 PHY archive and clock helper.
- Byte identity: build every non-radio image and every non-BLE H2 image on the base commit and
  on the change with the same toolchain and options. Compare loadable ELF sections and the
  installed flash images. `elf2image` embeds an input-ELF digest, which can change
  with DWARF line numbers or paths. To distinguish that metadata from firmware differences,
  also package both builds from stripped copies of their ELFs with the same converter options.
- H2 hardware: `selftest_ble_hci` on an ESP32-H2 with no peer (start, HCI reset, local address,
  and the controller task's stack high-water mark through `paint_stack_byte`). On both chips
  the radio check requires Command Complete for enabling 100 ms non-connectable advertising,
  waits 350 ms, requires a Read Local Version Command Complete while advertising is still
  active, then requires Command Complete for disabling it. Each command wait is limited to
  2 s on a serialized microsecond clock. The test rounds up the receive wait and checks
  the absolute deadline after dequeue, before it accepts a completion.
  It takes its initial credit from the link-layer startup Command Complete
  for opcode zero before submitting Reset (IDF v6.1.1 NimBLE `ble_ll_hci_send_noop`,
  also present in both linked controller blobs). Each command requires its own valid
  Command Complete with credit. A successful Command Status for that opcode leaves the
  wait pending. Hardware Error, unrelated events, and malformed or rejected responses
  fail the test. The first failure reports the step and any event code, then enters the
  DONE loop. Advertising may remain active until the board is reset for the next test.
  The host regression verifies that a Hardware Error ends the wait before a queued
  successful probe reply is consumed, and rejects completions dequeued after the deadline
  for both startup and commands. The bench check tests liveness across scheduled
  advertising events without a receiver.
  Then run
  `selftest_ble_smp` between the ESP32-H2 and an ESP32-C6 in both roles, with the methods it
  lists.
- C6 regression after the core split: `selftest_ble_hci`, `selftest_ble_smp` and
  `selftest_coex_wifi_ble` on an ESP32-C6, and `selftest_wifi_lifecycle` on each chip whose
  Wi-Fi images changed.
- Examples: `selftest_ble_hci` and `selftest_ble_smp` use `with_ble` on both chips. Their
  sources register `hal.radio.interrupt_handler` on `interrupt30`, which is `unsupported` on
  H2, so that registration becomes chip-conditional and H2 uses `hal.radio.ble_interrupt_handler` for BLE on `interrupt29`. Both use the
  scheduler on `interrupt31`. The default H2 clock (96 MHz) passes the CPU check.
  The C6 scan, peripheral, central and coexistence examples also use `with_ble`.
- The host admission tests cover `AllocatorNotResident` before claim, including an existing
  C6 radio owner. The rejected start leaves the owner able to release its only reference
  and the controller able to retry. The C6 negative build checks for the missing `with_ble` import.
