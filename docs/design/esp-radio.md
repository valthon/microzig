# ESP radio stack and coexistence

Covers: port/espressif/esp/README.md, port/espressif/esp/build.zig, port/espressif/esp/src/hal.zig, port/espressif/esp/src/hal/radio.zig, port/espressif/esp/src/hal/radio/, port/espressif/esp/src/hal/rtos.zig, port/espressif/esp/src/hal/analog/esp32_c6.zig, port/espressif/esp/src/hal/coex_callback_test.zig

## Purpose

The [ESP32-H2 BLE design](esp32-h2-ble.md) documents the chip adapters and the common HCI
controller that H2 and C6 share. H2 selects BLE through `with_ble` and the BLE radio option.
The controller registers the shared blob allocation and task hooks directly. The Wi-Fi OSI
wraps those task primitives to retain its PP worker during teardown.

The C3 and C6 radio HAL connects vendor libraries to MicroZig's RTOS and keeps the timer worker
live while a radio holds a reference. In C6 Wi-Fi + BLE images the HAL installs the coexistence
adapter for the vendor RF arbiter. The IEEE 802.15.4 MAC has its own state machine.

## Code map

- `port/espressif/esp/src/hal.zig:HAL_Options` carries the radio selection, checked at compile
  time against `port/espressif/esp/src/hal/radio/radios.zig:supported_coex_sets`.
- `port/espressif/esp/src/hal/radio.zig:init` takes a common reference and
  `port/espressif/esp/src/hal/radio.zig:deinit` releases it.
- `port/espressif/esp/src/hal/radio/coex.zig:init` installs the coexistence adapter and runs pre-init.
- `port/espressif/esp/src/hal/radio/osi.zig:export_symbols` exports C shims, and
  `port/espressif/esp/src/hal/radio/wifi.zig:g_wifi_osi_funcs` is the Wi-Fi callback table.
- `port/espressif/esp/src/hal/radio/osi.zig:phy` holds shared PHY state.
  `port/espressif/esp/src/hal/radio/timer.zig:task_fn` dispatches PHY and blob timers.

## Invariants

**Select the image first.** Validation accepts one radio or Wi-Fi + BLE. Wi-Fi is the default and
supplies ESP-NOW. The BLE controller and IEEE 802.15.4 HAL are C6-only. The 802.15.4 coexistence
branches have no supported image selection.

**Acquire from a task.** Enable the RTOS and install the radio handler. Each acquire checks for
the PLL CPU clock (C6 TRM v1.2 §8.2.4.4, as cited at `port/espressif/esp/src/hal/radio.zig:init`).
The first starts the timer worker, installs a reserved PHY timer, sets up power and clocks, maps
interrupts and calibrates the slow clock on C6. Coex startup registers the adapter and reserves
its scheme timer before calling pre-init, whose synchronous `setfn` takes the reservation.

**Keep the allocation route live.** In coexistence, call
`port/espressif/esp/src/hal/radio.zig:attach_shared_heap` once before init. Keep the heap handle
and backing buffer stationary and dedicated for the boot. The heap backs the timer worker,
timer nodes, Wi-Fi eloop reservations and heap-backed OSI allocations for both radios. BLE NPL uses
the controller allocator. Before attach, a valid common init returns `SharedHeapNotAttached` and OSI
allocations fail. A second attach from a task returns `SharedHeapAlreadyAttached` and keeps the first heap.
The shared heap is a two-level segregated-fit (TLSF) heap with an 8-byte granule. Allocation and free
take constant time under its interrupt guard. Its code and vtable are placed in RAM with the BLE heap sections.
`Tlsf.usage` returns the pool size and the peak of bytes outside free blocks after any completed allocation
or resize. The heap counts that peak itself, because init writes its sentinel into the buffer's last word.
Its buffer may be at most 256 KiB (`SharedHeap.max_buffer_len`), the top of the pool range for which
ESP-IDF's TLSF picks 16 second-level classes; a longer buffer makes `SharedHeap.init` return
`BufferTooLarge`. The control block's first level is sized for that maximum at compile time.
In single-radio images, serialize common acquire and release and keep the first acquire's
allocator and storage live through final release. Later acquires reuse that allocator.

The C3, C6 and H2 `libphy.a` archives pinned by `esp-wifi-sys` define weak
`phy_i2c_enter_critical` and `phy_i2c_exit_critical`. The HAL overrides both with strong
definitions. The IRQ mask is shared with the C3 ROM regi2c wrappers and the C6 analog
bus guard. The first PHY entry saves the interrupt state and the last exit restores it,
including when a wrapper already holds a critical section. ESP-IDF v6.1.1 forwards the
same ABI to the bus lock used by other analog clients.
[PHY overrides](https://github.com/espressif/esp-idf/blob/v6.1.1/components/esp_phy/src/phy_override.c),
[regi2c lock](https://github.com/espressif/esp-idf/blob/v6.1.1/components/esp_hw_support/regi2c_ctrl.c)

An `llvm-nm` audit of the pinned C3, C6 and H2 radio archives found these two as the
only weak lock or critical-section hooks. The C3/C6 radio exports them from common
init. The H2 blob module exports them when linked by the H2 probe. The pinned package
keeps the blob ABI used by the existing radio adapters.

**Keep the counts separate.** The common count tracks successful acquires. The coexistence PHY
uses per-modem flags under its mutex. The first enable opens the PHY, runs calibration on first
use or restores it on wake, and arms tracking. Only the last enabled modem's disable disarms
tracking and closes the PHY. Wi-Fi and BT/802.15.4 have separate tracking timestamps. Update C6
coexistence clock counts for Wi-Fi, BLE, 802.15.4 and calibration in the same critical section
that applies the gates (`port/espressif/esp/src/hal/analog/esp32_c6.zig:shared_clocks_set_enabled`).
The coexistence BT baseband has its own mutex and runs blob init on the first acquire.

**Keep timer keys and callback arguments live.** Register a stable key from a task before arming
and keep it stable while registered. The blob's void registration hook panics if it cannot allocate
a new timer. Millisecond arms accept the full `u32` range. The worker disarms a one-shot or advances
a repeating timer under the timer critical section and invokes the selected callback after leaving.
Keep the argument valid until the selected callback returns, even after re-registration, disarm or removal.
Quiesce timer producers before final release. Run final release from another task. A single-radio
final release from the timer worker panics before attempting the join.
In either image, timer callbacks must return without waiting for deferred work that can trigger final release.
In a coexistence image they must also not wait for work that takes the common lifecycle mutex, even
work that only acquires a reference: final release holds `coex_init_mutex` while it joins the timer
worker (`port/espressif/esp/src/hal/radio.zig:deinit`), so a callback waiting on a task blocked in
`radio.init` deadlocks teardown.

**Respect the ABI at the adapter boundary.** Pass a non-returning C entry point and a non-null,
aligned, writable `usize` handle slot to both task-create hooks
(`port/espressif/esp/src/hal/radio/osi.zig:task_create_common`). Keep the C task-name storage valid
for the life of the task because `port/espressif/esp/src/hal/rtos.zig:spawn` stores the slice by reference.
Creation ignores core affinity and returns 1 on success or 0 on spawn failure. The delete slot
exits the calling task for a null or current-task handle. Given another blob task's
handle, it removes that task from the scheduler and frees it through the callback allocation route.
Wi-Fi teardown retains ownership of the packet worker's allocation until it joins the worker.
Task queue send and
receive return 1 or −1 and copy exactly the requested item width; every queue keeps both
requested dimensions. The OSI allocators reject
zero-sized or overflowing allocations before reaching the allocator. The static Wi-Fi queue also
rejects negative dimensions.
Pass an initialized, aligned, writable `u32` wake flag to
`port/espressif/esp/src/hal/radio/osi.zig:queue_send_from_isr`, which ORs the result into it.
Task queue operations and semaphore take use zero ticks to probe and the blocking sentinel to
wait indefinitely. BLE's void NPL event and event-queue init hooks panic on exhaustion. C6 NPL
callout init, BLE-only and coexistence, returns `ENOMEM` for either object allocation. Wi-Fi event-group and NVS slots panic.
The C6 Wi-Fi modem-sleep retention hooks are unimplemented.

### Protocols

**Wi-Fi** takes a common reference before driver init and calls the blob's coex init in a
coexistence image. Both selections install the OSI table and boot locks before driver init
(`port/espressif/esp/src/hal/radio/wifi.zig:install_boot_locks`). The blob calls the PHY and clock hooks.
Coex Wi-Fi reserves the eloop timer and mutex before supplicant init and an ioctl for stop.
Driver deinit can still fail to allocate its own ioctl. The [ESP Wi-Fi handle](esp-wifi-handle.md)
describes packet worker cleanup before common release.

**ESP-NOW** borrows Wi-Fi's common reference. Give
`port/espressif/esp/src/hal/radio/espnow.zig:Session` a Wi-Fi handle with a started STA or AP.
Use one calling task and keep the session stationary. Wait for session deinit to succeed before
stopping or reconfiguring Wi-Fi. Use only the wrapper to call ESP-NOW while the session is active.
An outstanding send completion makes deinit return `Busy` in either image.

**BLE** checks task context, RTOS initialization, the coexistence heap and the CPU clock before
checking the singleton claim. The C6 clock check follows C6 TRM §8.2.4.1. After claiming, C6
acquires a common reference before
starting NPL and enabling controller clocks. In coexistence it registers status callbacks before
coex init, then initializes the controller and stack. It enables the BT PHY modem, baseband and coex
before enabling the stack and controller. The higher-priority coex NPL callout worker must block
for at least one RTOS tick between polls so startup can resume after spawn. BLE-only uses a private
PHY and tracking task. Keep the controller and allocator live and stationary for the boot. BLE
holds its reference for the boot because it has no shutdown API. A failure after claim requires reboot.
On H2, BLE startup verifies that modem bus master M4 is in TEE mode so the MAC can access
SRAM. BLE holds that mode for the boot. See [ESP32-H2 BLE](esp32-h2-ble.md) for the
ownership and source references. The C6 and H2 reset hooks pulse BT MAC and BT baseband
together, with the coex timer armed first on C6 when coex is enabled.

**IEEE 802.15.4** acquires the common layer before clocks, PHY, baseband and MAC setup. Serialize calls
on one task and keep the handle and DMA buffers stationary through teardown. Teardown stops and
resets the MAC before releasing PHY, clocks and the common reference (`port/espressif/esp/src/hal/radio/ieee802154.zig:Radio`).

## Design tables

| Phase | Owners and transitions |
| --- | --- |
| No references | The first acquire starts common setup. |
| Starting | A failure drops the reference and joins any worker it started. Earlier clock and interrupt setup is left in place. |
| In use | Wi-Fi and 802.15.4 release their own references at teardown. Call `radio.deinit` only for a reference you acquired directly. Later acquires and nonfinal releases leave the worker running. |
| Final release | The releasing task sets the atomic exit flag and gives the reload semaphore to wake a worker waiting on it. During an overdue timer sleep the worker checks the flag when the sleep ends at the next RTOS tick. If a callback is running, the worker checks the flag when the callback returns. The releasing task joins the worker, then frees it and the timer nodes through the original route. |

The coex init mutex serializes heap attachment, acquire and release. Timer handles store the registered node pointer
and generation in the words reserved by the legacy timer ABI. A guarded generation
change invalidates all handles at final release. The detached registration list is freed outside
the guard. Allocation and callbacks also run outside the guard. The static coex adapter, semaphore
slots and ROM table survive final release. The blob can reuse the core semaphore on retry after calling the delete hook during
failed pre-init. Preserve the slot's state and ownership in `port/espressif/esp/src/hal/radio/coex.zig:keep_semaphore`.
The core lock uses the RTOS context query to select task or ISR slots. The scheme lock uses task
slots. Coex Wi-Fi selects the ISR slots for zero-tick take and give during an interrupt. See `port/espressif/esp/src/hal/radio/coex.zig:adapter`.

| Entry or event | Context and contract |
| --- | --- |
| Heap attach, common acquire and release, and BLE start | In coexistence they return `WouldBlock` in ISRs or callbacks marked by `port/espressif/esp/src/hal/radio/callback_context.zig:Scope`. BLE checks the context even when its singleton is already claimed. Defer these calls to an application task. ESP-NOW init and deinit return `Busy` in these contexts. |
| Coex task semaphore slots | They panic on ISR entry. Take forwards the timeout and give returns 0 when full. |
| Coex ISR semaphore slots | Take polls and ignores its wake pointer. Give returns 0 when full and sets the optional wake flag on a higher-priority wake. |
| Coex scheme timer slots | They panic on ISR entry. Scheme `setfn` requires the pre-init reservation. |
| ISR queue send and yield | These hooks are silent in all images. Coex BLE status set/clear hooks are also silent. |
| Wi-Fi interrupt dispatch | The initial callback slot is empty. Registration and removal publish the callback and argument together with interrupts masked. Dispatch calls an installed handler. |
| Vendor task deletion | By-handle deletion drops an already granted wake through `detach_task`. Self-deletion exits from the running task. The Wi-Fi PP fallback deletes by handle and retains the worker for the teardown owner to reap. |
| Wi-Fi semaphore take | A zero-tick take can poll from an ISR. Blocking takes require task context. |
| Wi-Fi semaphore give | Gives in task or ISR context, returns 0 when full, and requests deferred dispatch on a higher-priority ISR wake. IDF v6.1.1 uses the task give wrapper for this slot. |
| Wi-Fi legacy timers | Arm (ms or µs) and disarm can run in a task or an ISR, matching the IDF legacy timer start and stop paths. Setfn and done require task context. |
| Wi-Fi ISR context query | Reports the RTOS interrupt context, including false from tasks. |
| OSI random | C3/C6: reads are spaced at least 1 µs plus one SYSTIMER tick from the previous read by any caller, including the clock-gate enable (C6 TRM v1.2 §26.3; C3 TRM v1.4 §24.3). The wait runs with interrupts enabled. The ownership guard, the gate check, the register read and the shared timestamp update run under one short guard. |
| Timer deadline | Arm publishes the deadline and pushes the node onto a pending stack under one interrupt guard. The worker drains the stack under its mutex into a list ordered by deadline, outside any interrupt guard, and dispatches from its head. Each dispatched node records the generation, which advances only after the worker blocks or sleeps. The worker releases the mutex around each callback and drains again after it. Repeats advance by whole periods from the prior deadline and coalesce periods already missed at selection. Explicit rearm replaces the deadline. The worker never blocks while a node it has drained is due and has not dispatched in the generation. Before blocking, under the same guard as the block, it rechecks the head against the clock read under that guard and dispatches it if due, then checks the pending stack, rounds the wait up to a scheduler tick, and publishes the earliest instant that tick can begin. An arm gives the reload semaphore only while the worker waits, and only for a deadline already due or earlier than that instant. If all due nodes already dispatched in the generation, or arms keep arriving at two consecutive checks with no dispatch between them, the worker sleeps one RTOS tick. |
| Wakes with interrupts masked | The semaphore, queue, mutex and timer reload paths pend the scheduler interrupt when they wake a higher-priority task inside an outer critical section. Dispatch can occur after the outer section restores interrupts. |
| Finite radio waits | BLE NPL event retrieval keeps the original scheduler deadline through the semaphore wait and rechecks expiry before consuming a woken event. The timer worker and H2 PHY tracker anchor their rounded waits to the scheduler tick sampled alongside their native clock. They recheck the native deadline before dispatch or tracking. |

| Timer state | Transition and guard |
| --- | --- |
| Unregistered or prior generation | The handle lookup misses. A task can allocate and publish a registration under the timer mutex. |
| Registered, disarmed | Arm publishes a deadline and period in a short critical section. |
| Armed | Arm replaces the deadline and period. Disarm clears the deadline. The worker claims a due callback and clears or advances the deadline under the same critical section. Disarm leaves a stale ordered entry, which the worker drops at selection. It costs at most one early wake. |
| Callback selected | The mutex is released before dispatch. Task deletion takes the node off the pending stack and the worker lists before freeing it. The callback and argument were copied at selection. |
| Deregistered | A task clears the handle under the interrupt guard, unlinks the node under the mutex and frees it. |

| Timing quantity | Bound and source |
| --- | --- |
| Arm and disarm under the interrupt guard | Constant work per handle, with no loop over timers. Arm reads the native clock once, updates one node and pushes it. It gives the reload semaphore at most once per worker wait, only when its deadline is due or precedes the waiting worker's committed tick. Disarm clears one deadline and never wakes the worker. |
| Worker walk | No walk over registrations. Each drained node costs one guarded read and one unguarded ordered insert, linear in ordered nodes. Each selection step and the commit cost one guarded constant step. Callbacks run outside both guards. A wait costs at most one extra wake from tick rounding. |
| Timer wait rounding | The worker waits until the first scheduler tick whose count covers the deadline from the tick sampled with the native clock. The wait ends less than one tick before or after the deadline; an early end costs one more one-tick wait. |
| Delayed tick service | The tick ISR catches up from its dedicated periodic counter. Radio timers use the native microsecond clock for callback deadlines and the serviced scheduler count for the reload wait. See [ESP RTOS timing](esp-rtos.md#5-timing-budget). |

## Prior art

- The RV32 legacy ABI stores the node pointer at byte 16 of the 20-byte handle.
  ESP-IDF v6.1.1 `components/esp_timer/src/ets_timer_legacy.c:29–36` calls the pointer
  field `timer_arg`. The Wi-Fi blob headers spell the same field `priv`. The adapter
  allocates the node at registration, reuses it on arm and disarm, and clears the pointer
  and frees the node on deregistration. [esp-radio’s timer adapter](https://github.com/esp-rs/esp-hal/blob/main/esp-radio/src/compat/timer_compat.rs)
  also keeps its timer pointer in that field.
- ESP-IDF v6.1.1 `timer_process_alarm` advances periodic alarms from their prior deadline.
  [`components/esp_timer/src/esp_timer.c`](https://github.com/espressif/esp-idf/blob/v6.1.1/components/esp_timer/src/esp_timer.c)
- The same file keeps armed timers in a list ordered by deadline. Insertion programs the alarm
  only for a new head (`esp_timer.c:394–419`), and removal only when it takes the head
  (`:423–437`). The alarm ISR wakes the dispatch task only when a task-dispatched alarm is due
  (`:579–582`). The radio timer worker drains a pending stack into such a list, so an arm under
  the interrupt guard stays constant.
- ESP-IDF v6.1.1 `components/heap/multi_heap.c:216` allocates through TLSF
  (`components/heap/tlsf/`). The shared radio heap uses the same two-level segregated fit.

The HAL credits esp-rs esp-radio. The coex layout and PHY bookkeeping follow IDF v5.5.1 as cited
at `port/espressif/esp/src/hal/radio/coex_abi.zig:Adapter` and `port/espressif/esp/src/hal/radio/phy_modems.zig:State`.

## Shared patterns

[Interrupt handling and ISR routing](interrupts.md) covers slot routing, singleton owners and
handoff, including the ESP-NOW session.

## Evidence

The ESP port's `test` step (`port/espressif/esp/build.zig:build`) runs these host checks. Paths starting with `radio/` are relative to `port/espressif/esp/src/hal/`.

- `hal-host-coex` imports the shared tests via the HAL. Selection is checked by “each single radio is accepted and Wi-Fi is the default” and “Wi-Fi + BLE is the supported coexistence set” in `radio/radios.zig`. The `invalid-radio-selection` builds check rejected selections.
- Common lifetime, allocation and entry guards are checked by “coexistence radio allocations come from the shared heap and survive release of the first radio owner”, “a coexistence radio init before attach_shared_heap returns SharedHeapNotAttached and acquires nothing”, “attach_shared_heap attaches once; a second attach is rejected and keeps the first heap” and “host radio rejects interrupt entry and a non-PLL clock before acquiring resources” in `port/espressif/esp/src/hal/radio.zig`.
- “deinit returns every node to the allocator it is given” in `radio/timer.zig` checks list reclamation. “high priority repeating 500 us timer lets a lower priority task run” in `radio/coex_timer_wait.zig` models the shared wait policy. The timer worker tests cover phase-preserving repeat rearm, deadlines crossed during callbacks, self-rearming and cross-rearming one-shots, arms during a callback, a later arm that does not wake the waiting worker, an earlier or due arm that does, an arm during the fairness sleep, registration during a callback, removal during a callback, exit between selection and commit, disarm of the committed head, and masked work that does not grow with the registration count.
- “first enable powers on and only the last modem's disable powers off”, “tracking groups Wi-Fi apart from BT and 802.15.4 with separate stamps” and “802.15.4 shares the BT tracking group” in `radio/phy_modems.zig` check bookkeeping. “calibration and 802.15.4 release only their own references” and “baseband init runs only on transition from zero users” in `radio/shared_clocks.zig` check the counter rules.
- The legacy timer ISR tests exercise millisecond and microsecond arm, disarm, and task-only registration and deletion. The Wi-Fi semaphore tests cover a full semaphore and deferred dispatch after an ISR wakes a higher-priority task.
- `coex-layout` compiles the adapter layout assertions for RV32. `coex-callback-test` checks silent status/yield, task semaphore panics, the timer guards with a stub target, and BLE start resuming after spawn in a 100 Hz scheduler model where a one-millisecond wait would round down to zero. “core ISR slots report a wake and ordinary scheme slots forward the task timeout” and “coex and Wi-Fi retain boot locks and ROM callbacks across fresh radio arenas” in `radio/coex.zig` check slot behavior and boot storage with fakes, including core semaphore reuse after failed pre-init.
- “public Wi-Fi deinit completes when StaStop calls public init” checks common lifecycle refusal from a Wi-Fi callback. “public Wi-Fi stop hands every stop step the reserved ioctl” checks the coex stop allocation. `hal-host-wifi_only` runs “single-radio adapter runs before driver init and releases the radio on failure”. All three are in `radio/wifi.zig`. See the [Wi-Fi evidence](esp-wifi-handle.md#evidence) for the other handle and cleanup tests.
- “a driver deinit without heap for its ioctl stays pending and is retried” and “a deleted blob task is freed into the callback route, the PP task only by teardown” in `radio/osi.zig` check deinit allocation and worker reclamation.
- The separate ESP-NOW host test artifact runs “ownership, start requirement, init rollback, and late callback after deinit”, “delayed completion prevents teardown and reuse until the old send completes”, “ESP-NOW rejects lifecycle re-entry before changing ownership” and “a Wi-Fi + BLE selection runs ESP-NOW over Wi-Fi” in `radio/espnow_session.zig`. These tests exercise the wrapper and leave Wi-Fi ordering and vendor API exclusivity to callers.
- In `radio/ble/npl.zig`, “C6 BLE-only and coexistence callout init returns ENOMEM when callout allocation fails” and “BLE-only NPL callout init handles event pool exhaustion” cover both C6 failure paths, which release the callout and return `BLE_NPL_ENOMEM`. The port's panic probes check that `event_init` panics on an exhausted event pool on both chips and that H2 `callout_init` panics on one.
- The port records both start orders and Wi-Fi cycling under a live BLE link with
  `selftest_coex_wifi_ble` on Super Mini ESP32-C6. [Port README](../../port/espressif/esp/README.md)
- The host verifies PHY hook nesting with and without an outer critical section. The
  C3 `selftest_wifi_phy_i2c` ELF is checked for strong definitions of both blob hooks.
  On a board, this test cycles a station without associating, while an RTOS task reads
  the die-temperature DAC and raw output under one guard. Only samples between the
  Wi-Fi started event and the call to stop count toward the temperature result.
  Each cycle needs a plausible reading and reports invalid raw samples, invalid DAC
  codes and samples discarded while settling. The sampler waits 300 µs from observing a
  range change or power-on before using the output.
  [ESP-IDF v6.1.1 range change](https://github.com/espressif/esp-idf/blob/v6.1.1/components/esp_hal_ana_conv/temperature_sensor_hal.c#L74-L80)
  USB Serial/JTAG also reports Wi-Fi start/stop and balanced hook counts for the whole
  cycle. An uncounted start and stop calibrates the PHY and establishes the first
  stopped phase. The Wi-Fi event callback masks interrupts before dispatch.
  StaStart and StaStop capture and publish their arrival times under that guard
  so another task cannot delay dispatch or replace the SYSTIMER latch during the
  bounded read.
  Each transition requires a fresh event recorded before the five-second deadline
  measured from its call. A lifecycle error or timeout fails the cycle, ends Wi-Fi
  calls, and leaves the self-test repeating its final summary. This includes a stop
  that posts StaStop and then reports a hardware shutdown error.
- There are no direct tests of common hardware bring-up and rollback, hardware PHY or clock
  updates, worker join or timer key and argument lifetime, or single-radio allocator
  routing across overlapping references. Blob core lock routing, the general OSI task and queue
  contracts, BLE start admission and post-claim failure, and
  802.15.4 teardown order also lack direct tests.

## Open questions

- `port/espressif/esp/src/hal/radio/osi.zig:WifiShutdown.delete_task` leaves a self-deleting task's stack and control block allocated, and Wi-Fi teardown reclaims only the packet worker.
