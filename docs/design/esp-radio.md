# ESP radio stack and coexistence

Covers: port/espressif/esp/README.md, port/espressif/esp/build.zig, port/espressif/esp/src/hal.zig, port/espressif/esp/src/hal/radio.zig, port/espressif/esp/src/hal/radio/, port/espressif/esp/src/hal/rtos.zig, port/espressif/esp/src/hal/analog/esp32_c6.zig, port/espressif/esp/src/hal/coex_callback_test.zig

## Purpose

The [ESP32-H2 BLE design](esp32-h2-ble.md) documents the chip adapters and the common HCI
controller that H2 and C6 share. H2 selects BLE through `with_ble` and the BLE radio option.
The controller registers the shared blob allocation and task hooks directly. The Wi-Fi OSI
wraps those task primitives to retain its PP worker during teardown.

The C3 and C6 radio HAL connects vendor libraries to MicroZig's RTOS and keeps the timer worker
live while a radio holds a reference. In C6 and H2 coexistence images the HAL installs the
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
- `port/espressif/esp/src/hal/radio/fatal.zig:stop` is the radio fail-stop, and
  `port/espressif/esp/src/hal/radio/heap_record.zig` holds the allocation exhaustion record.

## Invariants

**Select the image first.** Wi-Fi is the default and supplies ESP-NOW.
ESP32-C6 supports Wi-Fi + BLE, Wi-Fi + portable 802.15.4, BLE + portable
802.15.4 and Wi-Fi + BLE + portable 802.15.4. Set the protocol flags in
`microzig_options.hal.radio.radios`. The [C6 portable coexistence
design](esp-ieee802154-coex.md#invariants) specifies the image-boot linker
layout, root opt-in and IRQ routes for a set that includes 802.15.4.
ESP32-H2 supports BLE + portable 802.15.4 through the same lifecycle; the
[H2 coexistence design](esp32-h2-ieee802154-coex.md) gives its clock check, power-up steps and
chip values. Standalone portable 802.15.4 also supports H2.

**Acquire from a task.** Enable the RTOS and install the radio handler. Each acquire checks for
the PLL CPU clock (C6 TRM v1.2 §8.2.4.4, as cited at `port/espressif/esp/src/hal/radio.zig:init`).
The first starts the timer worker, installs a reserved PHY timer, sets up power and clocks, maps
interrupts and calibrates the slow clock on C6. Coex startup registers the adapter and reserves
its scheme timer before calling pre-init, whose synchronous `setfn` takes the reservation.
In a portable 802.15.4 coexistence image the common owner also acquires the arbiter clock before
pre-init and verifies the vote after the blob returns. It keeps the gate through
startup rollback, all nonfinal releases and final timer retirement. The shared worker
uses the portable PHY's above-application priority from first acquire.
Each active protocol holds a separate scheme vote. Wi-Fi and BLE stops drop
only their own votes after producer retirement. The common radio owns a scoped
reset permit after each affected producer has been verified parked. The reset hook
rereads parked MAC evidence and checks the permit cutoff immediately before the
pulse. The portable lease and vote survive verified restore and rearm. A fault
after BLE closes HCI seals its timer, worker and IRQ dispatch and retains backing
state still reachable by admitted work.

The [association pause](esp-ieee802154-coex.md#wi-fi-association-pause)
adds a common-lifetime coexistence admission task for C6 Wi-Fi with portable
802.15.4. Reserve its wake and the radio
timer worker's microsecond deadline slot before publishing Wi-Fi status
ingress. A dedicated SYSTIMER one-shot wakes the admission task through
the scheduler's ISR signal path, independently of the ordinary timer
worker's tick waits and vendor callback dispatch. Reserve a free alarm
and IRQ route with the other radio resources. Only the Wi-Fi OS-adapter
scheme entries signal admission from their resident path before calling
the shared vendor forwarders. The BLE entries keep their ordinary route
through those forwarders. The
admission task serializes ordinary MAC Sleep and resume against the shared
transition. Final release fences ingress, disarms and retires the alarm
route, then joins the admission task before reclaiming its backing state.
Images without both Wi-Fi and the portable MAC compile the entire pause
path out, including the task, deadline reservation, wake, alarm and IRQ
route, and the installation, status, stop, rollback and retirement hooks.
Their Wi-Fi scheme status slots forward every original call straight to
the vendor unchanged. The ordinary common radio and timer worker retain
their existing work.

**Keep the allocation route live.** In coexistence, call
`port/espressif/esp/src/hal/radio.zig:attach_shared_heap` once before init. Keep the heap handle
and backing buffer stationary and dedicated for the boot. The heap backs the timer worker,
timer nodes, Wi-Fi eloop reservations and heap-backed OSI allocations for both radios. BLE NPL uses
the controller allocator, which the controller wraps in the recording allocator. Before attach, a
valid common init returns `SharedHeapNotAttached` and OSI allocations fail. A second attach from a
task returns `SharedHeapAlreadyAttached` and keeps the first heap. Every allocation that fails
through the shared heap, a single-radio image's callback route or the BLE NPL allocator updates the
[exhaustion record](#exhaustion-record).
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
Portable coexistence also restores BTBB under that mutex after an invalidating
reset, including with a live baseband reference.

**Keep timer keys and callback arguments live.** Register a stable key from a task before arming
and keep it stable while registered. The blob's void registration hook cannot report a failed
timer allocation, so it stops through the [radio fail-stop](#radio-fail-stop) with
`radio timer_setfn: out of memory`. Millisecond arms accept the full `u32` range. The worker disarms a one-shot or advances
a repeating timer under the timer critical section and invokes the selected callback after leaving.
Keep the argument valid until the selected callback returns, even after re-registration, disarm or removal.
Quiesce timer producers before final release. Run final release from another task. A single-radio
final release from the timer worker panics before attempting the join.
In either image, timer callbacks must return without waiting for deferred work that can trigger final release.
In a coexistence image they must also not wait for work that takes the common lifecycle mutex, even
work that only acquires a reference: final release holds `coex_init_mutex` while it joins the timer
worker (`port/espressif/esp/src/hal/radio.zig:deinit`), so a callback waiting on a task blocked in
`radio.init` deadlocks teardown.
In a portable coexistence image, the final decrement closes worker dispatch
under the same interrupt mask that selects a timer callback. The selected
callback may finish using the ordinary hooks. The owner joins the worker
before reclaiming storage. Shared faults fail-stop, including a failed final
join, readback or cutoff. The [radio fail-stop](#radio-fail-stop) names the
failing step on UART0 and USB Serial/JTAG. ESP-IDF v6.1.1 asserts on required PHY clocks
(`components/esp_phy/src/phy_init.c:294`), modem clock reference counts
(`components/esp_hw_support/modem/modem_clock.c:63–70`), and BLE controller
invariants (`components/bt/controller/esp32c6/bt.c:572–579`).

Lifecycle cutoffs use typed SYSTIMER UNIT0 instants. The RTOS converts the
remaining duration to whole scheduler ticks at wait enrollment.
Wi-Fi init leaves an incumbent 802.15.4 receiver armed. If Wi-Fi init fails
and unwind needs retry, retain the Wi-Fi owner for cleanup and close
Wi-Fi interrupt dispatch, event delivery and TX/RX callbacks. After verified
fencing, the owner can retry teardown and reopen startup
and producer admission together on success. The replacement driver enables the
Wi-Fi IRQ through normal startup. A failed interrupt-mask readback panics. Fenced RX callbacks still release
their vendor receive buffers. Check the operational state and enter the
disconnect gate in one interrupt-masked operation. An ordinary C6 Wi-Fi stop
allows six seconds for the synchronous vendor stop and keeps separate drain
deadlines for closing the disconnect gate and dropping the coexistence vote.
The vote deadline covers mutex acquisition, the pinned archive's synchronous
disable and its semaphore and timer-lock callbacks. The callbacks use the
earlier of that task's vote deadline and any enclosing park cutoff. The RTOS
samples absolute time with interrupts masked at wait enrollment and on each
retry before a new wait. Expiry panics with the shared arbitration fault named.
The pinned C6 `libnet80211.a:esp_wifi_stop` can wait through 500 TX-drain
retries with a 10 ms delay per retry. Deinit still bounds worker retirement
separately. Startup and its rollback hold no 802.15.4 park. Rollback uses the
teardown budgets when it begins. An overdue synchronous teardown after mutation
panics before reclaiming worker storage.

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
wait indefinitely. BLE's void NPL event-queue init and event init hooks stop through the radio
fail-stop on exhaustion in every image, and so does H2 NPL callout init. C6 NPL callout init,
BLE-only and coexistence, returns `ENOMEM` for either object allocation. The blob allocation
slots return null and set the exhaustion record; the [allocation exhaustion
table](#allocation-exhaustion) gives the outcome of every route. Wi-Fi event-group and NVS slots panic.

### Protocols

**Wi-Fi** takes a common reference before driver init and calls the blob's coex init in a
coexistence image. Both selections install the OSI table and boot locks before driver init
(`port/espressif/esp/src/hal/radio/wifi.zig:install_boot_locks`). The blob calls the PHY and clock hooks.
In IEEE 802.15.4 coexistence, failed init and teardown bound the drain of admitted callbacks,
disconnects, and the packet worker. A retryable drain timeout fences producers and keeps
their backing state so teardown can resume. `WouldBlock` permits a retry from
task context. `WifiRollbackPending` directs the owner to retry cleanup through
Deinit. An RF transition lock timeout before the vendor stop also permits a
retry. A parked reset checks the same cutoff before acquisition,
vendor setup, restoration, and release.

For IEEE 802.15.4 coexistence, timed TX and public disconnect check that
the driver is running inside the same critical section as admission. If
driver deinit has completed but worker or producer retirement times out,
keep the worker and radio reference for retry. Close event, TX-done, AP
receive and station receive admission and mask the Wi-Fi interrupt. The
owner can retry the join with those routes closed. Reopen admission only
after verified teardown. A failed interrupt-mask readback panics.

BLE controller assertions can run from link-layer RX with the flash cache
disabled. The assertion target masks interrupts and halts in IRAM without
entering the general exception handler.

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
before enabling the stack and controller. The C6 portable coexistence link keeps the BLE extended
mempool get and put callbacks and their silent OSI allocation slots in IRAM. The
link-layer IRQ can reach those slots through the controller's `r_ext_funcs_p`
table. The slots use the resident shared-heap vtable and allocator closure with
the C6 interrupt-masking mutex. The higher-priority coex NPL callout worker must block
for at least one RTOS tick between polls so startup can resume after spawn.
Failure before the worker is created drops the provisional common reference
and restores an incumbent portable park. BLE-only uses a private
PHY and tracking task. Keep the controller and allocator live and stationary for the boot. BLE
holds its reference for the boot in the current public lifecycle. Outside portable
coexistence, a failed start after claiming the singleton requires reboot. Portable
coexistence defines an internal controller stop and rollback path for
qualification. The [BLE retirement contract](esp-ieee802154-coex.md#ble-controller-retirement)
closes command, ACL and receive admission before disable, wakes blocked receivers,
and drains HCI, IRQ, NPL and BLE scheme callbacks before backing state is freed.
The common scheme stays live for Wi-Fi and 802.15.4. Verified rollback or restart
publishes a fresh HCI session. Failure after HCI close panics.
On H2, BLE startup verifies that modem bus master M4 is in TEE mode so the MAC can access
SRAM. BLE holds that mode for the boot. See [ESP32-H2 BLE](esp32-h2-ble.md) for the
ownership and source references. The C6 and H2 reset hooks pulse BT MAC and BT baseband
together, with the coex timer armed first on C6 when coex is enabled.

**IEEE 802.15.4** serializes calls on one task and keeps the handle and DMA buffers
stationary through teardown. The legacy C6 single-radio `ieee802154.zig:Radio`
stops and resets the MAC before releasing PHY, clocks and the common reference.
The [portable MAC](esp-ieee802154.md#4-entry-points--phases) verifies Close and
isolation, using reset for fault recovery. In a [C6 portable coexistence image](esp-ieee802154-coex.md#invariants),
Disable withdraws only 802.15.4's status, vote and RF lease. Deinit releases its
common reference after Close. Shared PHY tracking and the timer worker survive
while their respective modem or common owners remain.

## Design tables

| Phase | Owners and transitions |
| --- | --- |
| No references | The first acquire starts common setup. |
| Starting | A failure drops the provisional reference and joins any worker it started. Earlier common platform clock and interrupt setup stays in place. A portable coexistence image verifies rollback retirement before dropping the arbiter vote. Failed retirement panics. |
| In use | Wi-Fi and 802.15.4 release their own references at teardown. Verified internal BLE stop also releases its own reference in portable coexistence. Call `radio.deinit` only for a reference you acquired directly. Later acquires and nonfinal releases leave the worker running. |
| Final release | The releasing task sets the atomic exit flag and gives the reload semaphore to wake a worker waiting on it. During an overdue timer sleep the worker checks the flag when the sleep ends at the next RTOS tick. If a callback is running, the worker checks the flag when the callback returns. The releasing task joins the worker, then frees it and the timer nodes through the original route. A portable coexistence image verifies final arbiter retirement before dropping its common gate. |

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
| Heap attach, common acquire and release, and BLE start or internal stop | In coexistence they return `WouldBlock` in ISRs or callbacks marked by `port/espressif/esp/src/hal/radio/callback_context.zig:Scope`. BLE checks the context even when its singleton is already claimed. Defer these calls to an application task. ESP-NOW init and deinit return `Busy` in these contexts. |
| Portable 802.15.4 coexistence lifecycle | Concrete portable `Radio.init` and `Radio.deinit` return `WouldBlock` from a callback or ISR. Portable vtable Enable and Disable return `Busy` there. Refusals precede settlement, hardware writes and release. Deinit preflights common release before touching the MAC. |
| Cold Wi-Fi init and start in portable coexistence | Task context. Reuse the common lease and keep the portable MAC armed. No shared reset permit is granted. |
| BLE controller start or stop, or shared reset in portable coexistence | Task context. Use the [shared reset transaction](esp-ieee802154-coex.md#shared-reset-transaction). A live portable producer parks and verifies retirement with its leases held. Only the scoped permit authorizes a shared pulse. Restore and verify affected hardware before launch. A terminal shared failure panics. |
| Final common release in portable coexistence | Close timer dispatch under the selection mask and join the worker before reclaiming. A failed join, readback or cutoff panics with the failed step named. |
| Portable coexistence BLE HCI and callbacks | Command, ACL and receive require the current running HCI session. Close wakes blocked receivers and drains admitted calls. The BLE IRQ, NPL and scheme routes have separate shutdown fences and reopen only with verified current backing state. See [BLE controller retirement](esp-ieee802154-coex.md#ble-controller-retirement). |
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
| Association pause release (C6 Wi-Fi with portable 802.15.4) | The timer worker's reserved one-shot uses the native microsecond deadline and its own SYSTIMER alarm. Its ISR signals admission directly. The ordinary timer queue, vendor dispatch and rounded waits have no role in arming the alarm. A declined cache-off dispatch leaves admission ready for the next eligible scheduler interrupt. Images without the pause reserve no one-shot and run no release work. See [pause timing](esp-ieee802154-coex.md#pause-timing-budget). |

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

## Allocation exhaustion

A radio image has one recording route: every allocator that a blob or a radio HAL callback
allocates from passes through a writer of the image's one [exhaustion record](#exhaustion-record).
The Zigbee core is not on this route: `modules/zigbee/src/platform.zig` gives it its own `malloc`
family over the allocator the application passes to the node, normally the one it gave the radio,
and a failure there does not write the record. The route has two allocators:

- The callback allocator: the attached shared heap in a coexistence image
  (`port/espressif/esp/src/hal/radio/shared_heap.zig:route`), which writes the record itself, or
  the first owner's allocator in a single-radio image, which
  `port/espressif/esp/src/hal/radio/blob_osi.zig:callback_allocator` returns wrapped in the
  recording allocator. The OSI slots, blob timer nodes, blob task create, the eloop and stop-ioctl
  reservations, the coex scheme timer reserve and the BLE `ExtFuncs` hooks allocate from it; the
  portable coexistence hooks reach the shared heap through `ble/startup_memory.zig`.
- The BLE NPL allocator: the controller's session allocator, in every image class. The controller
  wraps it in a recording allocator before it reaches the NPL. `npl.State`'s `allocator` field
  becomes two fields: `backing`, the allocator passed to `Controller.start` exactly as received,
  and `recording`, a `heap_record.Recording` over `backing`. The method `State.allocator()`
  returns the recording allocator, or `backing` itself when `backing` already records (below).
  The State is built in place (`ble/controller.zig:admit_and_claim` for single-radio C6 and H2,
  `bluetooth_coex.zig:start_parked` for portable coexistence, each through `State.init_in_place`),
  because the recording allocator points into it. In portable coexistence `npl_memory.backing` is
  `State.allocator()` rather than the raw session allocator, so `hook_allocator`
  (`npl_memory.allocator()`) records too. `ble/npl.zig:callback_allocator` therefore records on
  both branches. The C6 BLE `AllocatorNotResident` check runs on `backing`, as today, and the
  wrapper's own code and vtable are in RAM. The BLE restart (`bluetooth_coex.zig:Restart.start_parked`)
  passes `Controller.start_parked` only the worker `Restart.prepare` reserved, and no allocator: the
  restart keeps the existing State and does not rebuild it, so it cannot wrap the session allocator
  a second time. `Restart.cancel` frees the prepared worker through `State.allocator()`, which
  allocated it.

A recording allocator is never wrapped around an allocator that already records, so a failure is
counted once. `heap_record.records(a)` is true when `a.vtable` is the address of one of the two
record writers' vtables, `tlsf.zig:Tlsf.vtable` (every `Tlsf` records in `do_alloc`, including the
shared heap's) or `heap_record.Recording.vtable`. Each is a single `const` declaration, so its
address identifies the writer. `records` reads the TLSF address from `heap_record.tlsf_vtable`,
which `Tlsf.allocator` stores before it returns an allocator with that vtable, so a single-radio
image that builds no TLSF heap does not link the heap for the compare. Every place that builds a recording allocator (`npl.State`,
`blob_osi.zig:callback_allocator` and `shared_heap.zig:TestRoute.install`) checks it first and
uses the allocator unwrapped when it is true: an application that passes the shared heap's
allocator, or an allocator the port already wrapped, gets no second count.

H2 BLE uses the single-radio callback allocator and the NPL allocator. No other allocator reaches
a radio blob; the Zigbee core's own allocations are outside the record. Exhaustion follows the ESP-IDF v6.1.1 defaults: an allocation that the C ABI can report
returns null, an allocation behind a void ABI or an IDF assertion stops the system with the
failure named, and a record of the failure stays readable from a task, an ISR and the fail-stop,
and to a debugger through an exported symbol.

| Route (call site) | Caller and context | Outcome |
| --- | --- | --- |
| Blob timer registration: `osi.zig:timer_setfn`, reached directly and through `osi.zig:wifi_timer_setfn` after the eloop reservation is spent, allocating through `timer.zig:setfn` | Wi-Fi and coex blobs, task context only (`timer.zig:require_lifecycle_context`), void ABI | Record, then fail-stop `radio timer_setfn: out of memory`. No timer-node reserve |
| BLE NPL event-queue init: `ble/npl.zig:eventq_init` through `alloc` from the NPL allocator | BLE blob, task context, void ABI | Record (NPL recording allocator), then fail-stop `BLE NPL allocation failed` through `ble/npl.zig:fail` in every image |
| BLE NPL event init: `ble/npl.zig:event_init` on an empty event pool | BLE blob, task or link-layer IRQ, void ABI | Fail-stop `BLE NPL event pool exhausted` through `ble/npl.zig:fail` in every image. The pool is allocated from the NPL allocator at controller start, so a pool emptied later is not a heap failure and the record is not updated; a failed pool allocation at start is a Zig error (last row but one) |
| BLE NPL callout init: `ble/npl.zig:callout_init` | BLE blob, task context | H2: record (NPL recording allocator), then fail-stop `BLE NPL allocation failed` for the callout, or the pool message for its event. C6: record, release the callout and return `BLE_NPL_ENOMEM` |
| BLE NPL mutex and semaphore init: `ble/npl.zig:mutex_init`, `sem_init` | BLE blob, task context | Record (NPL recording allocator), return `BLE_NPL_INVALID_PARAM`, no log |
| BLE controller `ExtFuncs` hooks: `ble/controller.zig:hook_malloc` (single-radio and Wi-Fi + BLE) and `bluetooth_coex.zig:hook_malloc` through `ble/startup_memory.zig` (portable coexistence) | BLE controller, task context, and link-layer IRQ for the portable hooks | Record, return null, no log. The startup replay's own plan check (`startup_memory.zig`) is unchanged |
| Blob `malloc` and `calloc`: `blob_osi.zig:malloc`, `calloc`, the weak exports in `osi.zig:export_symbols` and the strong H2 export in `esp32_h2_bluetooth.zig:export_symbols` | Closed blobs, task or ISR | Record, return null. A task-context caller logs at most once per [episode](#exhaustion-record); an ISR caller never logs. This replaces the flash-resident `log.warn` |
| Wi-Fi adapter allocation slots: `osi.zig:realloc_internal`, `zalloc_internal`, `wifi_shutdown` malloc and zalloc | Wi-Fi blob, task or ISR | Record through `blob_osi.zig:malloc_at` with the slot's own return address, return null. `realloc` leaves the old block valid |
| Paired Wi-Fi slots: `osi.zig:PairWifiSlots` | Wi-Fi blob in portable coexistence, task or ISR, RAM-resident | Record, return null, no log |
| OSI semaphore, mutex, recursive mutex and queue create, and `wifi_create_queue` | Blobs, task context | Record, return null with the existing warning |
| Task create: `osi.zig:task_create` and `task_create_pinned_to_core` through `task_create_common` and `blob_osi.zig:spawn_task`, the single-radio and Wi-Fi + BLE `ble/controller.zig:hook_task_create`, and the portable coexistence `bluetooth_coex.zig:hook_task_create` through `spawn_task_from` | Blobs, task context | Record with the slot's return address, return the existing error code with the existing warning |
| Radio HAL init allocations (the NPL event pool and NPL task at controller start included), and every blob call whose `ESP_ERR_NO_MEM` or init failure the HAL returns as a Zig error (the reported blob calls below), the driver deinit ioctl that `osi.zig:WifiShutdown.deinit` leaves pending and retries included | Zig callers, task context | `error.OutOfMemory` or the named error, in every image class, whether or not `fail_stop_on_allocation_failure` is set. A failure that passes a record writer (the shared heap, the recording callback allocator or the NPL allocator) updates the record; a failure inside a blob call still returns null to the blob, which reports it. A single-radio radio HAL init that allocates from the session allocator directly is outside the record |
| Coex adapter storage (`coex.zig`) | libcoexist | Static; cannot exhaust |

With `microzig_options.hal.radio.fail_stop_on_allocation_failure` set (default `false`), a
failure that would hand a null, or the create slot's failure code, to a closed blob with no Zig
caller to report it stops through the fail-stop with `radio heap allocation failed` after the
record is updated, from whichever context failed. Those are the rows whose outcome is "Record,
return …" above, from a blob call the HAL does not report: blob `malloc` and `calloc`, the Wi-Fi
adapter and paired slots, the `ExtFuncs` hooks, OSI object and task create, and the NPL mutex,
semaphore and C6 callout init. A failure that surfaces as a Zig error (the last row but one) stays
`error.OutOfMemory` in every image class, option or not, and still updates the record where it
passes through a record writer.

The stop is decided at the slot, not in the record writers, which only record. Each slot's failure
path calls `heap_record.slot_failed()`, which stops when the option is set and the caller is not
inside a reported blob call. A reported blob call is any HAL call into a blob whose allocation
failure the HAL returns as a Zig error, in every image class. The HAL marks each one with
`reports_allocation_failure` on the calling `rtos.Task` for the whole call: every `wifi.zig` call
that returns a blob status as an error (init, start, stop, connect, disconnect, deinit, the mode
and configuration ioctls, scan and its result iterator, the candidate scan and transmit, packet
send, RSSI, station count, power save, protocol and inactive time), `osi.zig:WifiShutdown.deinit`
and `stop`, every ESP-NOW session call (`espnow_session.zig`), BLE controller start and HCI
command and ACL send (`ble/controller.zig`, `bluetooth_coex.zig`) and the coexistence controller's
stop, and 802.15.4 init.
The 802.15.4 configure, receive and transmit calls and the coexistence calls return no blob
allocation status, so they carry no mark. Every HAL Zig call into a slot, such as `wifi.zig` connect's
`_wifi_malloc` and `start_session`'s `osi.calloc`, is made inside a mark too, because its failure
returns `error.OutOfMemory`. A Zig `try` allocation through the shared heap or a recording
allocator never reaches `slot_failed`. The mark is set in the function that runs on the owner
task, after any `pair_admission.run_on_owner` redirection, so it lands on the task that makes the
blob call.

Marks nest: `wifi.zig:Wifi.init` (marked) calls `start_session`, which runs
`InitBackend.run`'s driver step, `esp_wifi_init_internal`, itself a reported blob call with its
own mark. The mark is saved and restored, not cleared: `heap_record.begin_reported()` sets the
field and returns its previous value, and the caller restores that value with
`defer heap_record.end_reported(saved)`. An inner call therefore leaves an outer mark set. Save
and restore is chosen over a depth counter because `defer` balances it on every return and error
path by construction, it needs no width or overflow rule, and an unbalanced exit cannot leave a
count that never returns to zero; the nesting is static and shallow, so a counter would carry no
information a Boolean does not.

`slot_failed` tests `rtos.in_isr()` first and treats an ISR as unmarked: in an ISR,
`rtos.get_current_task()` is the interrupted task, whose mark belongs to the call the ISR
interrupted, not to the ISR's allocation. An ISR-context slot failure therefore stops when the
option is set.

The mark is per task. Blob work that a reported call hands to another task (the Wi-Fi PP or event
task, the BLE controller task, the timer worker) runs on that task, which is unmarked, so a slot
failure there stops when the option is set, even where the reported call that caused it could
have returned `error.OutOfMemory`. The option stops at that boundary: the outcome is the conservative one,
a stop where a Zig error might have been possible, never a null handed silently to a blob.

The mark costs nothing when the option is off. The `rtos.Task` field is
`reports_allocation_failure: if (fail_stop) bool else void`, declared the way `Task.ble` is gated
on `radios.ble` (`rtos.zig:Task`), where `fail_stop` is
`microzig.options.hal.radio.fail_stop_on_allocation_failure` and is `false` on a CLIC chip, whose
`S31_RadioOptions` (`hal.zig`) has no such field. With the option off, `begin_reported` and
`end_reported` are empty inline functions, no image carries the field, and `slot_failed` compiles
to nothing: the record is written by the record writers before the slot's failure path runs, so
the slot needs no code of its own for it.

This is the port's form of IDF's `HEAP_ABORT_WHEN_ALLOCATION_FAILS`. It covers the blob-facing
slots only, where IDF covers every `heap_caps` allocation, including the ones whose callers
report `ESP_ERR_NO_MEM`. The option exists in the C3/C6 `radio.Options` and the H2 `Options`.

**Wi-Fi modem sleep.** `Wifi.InitConfig.power_save_mode` and `Wifi.set_power_save_mode` select
`.none`, `.min` (wake for each DTIM beacon) or `.max` (wake for each listen interval) on every
chip with Wi-Fi. The default is `.none`, and `.min` in an image that also selects IEEE 802.15.4:
an idle station that stays awake keeps its coexistence slot, and the 802.15.4 radio is then deaf
for about half of each beacon interval. MAC-layer retries hide that for acknowledged frames. A
broadcast has none, so Thread loses address queries to it. An application that needs the shortest
Wi-Fi latency selects `.none`. ESP-IDF's default is `WIFI_PS_MIN_MODEM`. The
Wi-Fi command of its OpenThread CLI extension, with which its Thread border router example
can connect, selects `WIFI_PS_MAX_MODEM`.

On the ESP32-C6, init also applies the parameters that ESP-IDF's `esp_wifi_init` sets, with the
defaults of its Kconfig: the modem-sleep defaults, 50 ms minimum active time, 10 s keep-alive and
15 ms wait for broadcast data. The Wi-Fi blob turns its MAC and RF off and on through the adapter's
PHY hooks and keeps the modem powered. The adapter's sleep retention hooks report that they are
unavailable, as ESP-IDF's do without `ESP_PHY_MAC_BB_PD`. Retention would only be needed to power
the modem down, which the port does not do while a radio is initialized. No mode is refused.

### Radio fail-stop

`port/espressif/esp/src/hal/radio/fatal.zig` replaces `coex_fatal.zig` and is compiled into every
radio image, single-radio, coexistence and H2 BLE. It keeps the coex reporter's behavior: mask
interrupts, release a USB IN buffer left full from boot, write each byte to the UART0 and USB
Serial/JTAG transmit FIFOs directly, and halt in RAM with interrupts masked. It never calls
`@panic`, so it reports and halts the same way under `std.debug.no_panic`, which has no handler
to run. A root that declares `esp_coex_expected_fatal` keeps the bench verdict: `PASS` needs
`esp_coex_fault_reached` and the exact step, and the verdict repeats once a second.

Named steps go through `fatal.stop(comptime step)`, which places the text in a RAM-resident
`.dram1.radio_fatal` constant so a fault with the flash cache off can read it. The existing
constants (`vote_timeout`, `join_timeout`, `clock_readback`) and the allocation steps above
(`timer_setfn`, `npl_alloc`, `npl_event_pool`, `heap_exhausted`) are declared there. The
runtime-text entry used by `radio.zig:bench_report_panic` stays for panic messages whose storage
the caller guarantees. After the step line the fail-stop writes one exhaustion line when the record
holds a failure: the count, the last requested size and the last return address, formatted in RAM
without `std.fmt`.

`ble/npl.zig:fail` moves to `.ram_text` in every image, where today it is in
`.text.hal.radio.ble.npl.fail` (flash) in single-radio images and `.iram1.esp154` only in
portable coexistence, and calls `fatal.stop(message)` in every image. An event pool emptied from
the link-layer IRQ with the flash cache off therefore stops without a flash fetch. The same holds
for every instance of the class: `ble/controller.zig:fail`, which `.ram_text` hooks reach through
`require_task` and `hook_allocator`, moves to `.ram_text` and calls `fatal.stop`, and
`ble/startup_memory.zig:fail` calls `fatal.stop` in place of `coex_fatal.panic`.

Behavior change: every `ble/npl.zig:fail` and `ble/controller.zig:fail` message (the allocation
and pool steps, "BLE NPL object not initialized", the retirement checks, "BLE controller called a
task-only hook from an ISR" and the rest) now stops through the radio fail-stop in every image,
single-radio C6 and H2 included. In a single-radio image the application's panic handler no
longer runs for them: the step goes to UART0 and USB Serial/JTAG directly, followed by the
exhaustion line when the record holds a failure, and the core halts with interrupts masked. A
single-radio image that relied on its panic handler to log, reset or retry after one of these
messages no longer gets that call.

On the host, `fatal.stop` calls the root's `radio_fatal_hook(step, record)` when the test root
declares one and `@panic(step)` otherwise, so the existing panic probes keep working.

Its code is in `.ram_text`, its text in `.dram1.*`, and the record in `.bss`. Every ESP linker
script in the tree that a radio image can use keeps all three in RAM:

| Script | Images | `.ram_text` lands in | `.dram1.*` lands in |
| --- | --- | --- | --- |
| `ld/esp32_c3/image_boot_sections.ld` | C3 image boot | `.ram.text` (IRAM) | `.data.wifi` (DRAM) |
| `ld/esp32_c3/direct_boot_sections.ld` | C3 direct boot | `.ram_text` (IRAM), copied at startup | `.data` (DRAM), copied at startup |
| `ld/esp32_c3/flashless_sections.ld` | C3 flashless | `.ram_text` (IRAM) | `.data` (RAM) |
| `ld/esp32_c6/image_boot_sections.ld` | C6 image boot, H2 (`build.zig:chip_esp32_h2`), and the portable 802.15.4 standalone and coexistence links that include it (`build.zig:with_portable_ieee802154`); `with_ble` places `ld/ble_heap.ld` before it | `.ram.text` (IRAM) | `.data.wifi` (IRAM) |
| `ld/esp32_c6/direct_boot_sections.ld` | C6 direct boot, with `ld/esp32_c6/direct_boot_ble_heap.ld` for BLE | `.ram_text` (IRAM) after `_ble_heap_size`, copied at startup | `.data`, copied at startup |
| `ld/esp32_c6/flashless_sections.ld` | C6 flashless | `.ram_text` (IRAM) | `.data` (RAM) |
| An application script passed to `with_ble_layout` | Custom layouts, such as the legacy copies in `examples/espressif/esp/src/legacy_ble_layout/` | Must keep `.ram_text` in RAM, as MicroZig requires of every ESP script | Must keep `.dram1*` in RAM |

P4 and S31 scripts have no radio image: `hal.radio` is a compile error there. The fail-stop moves
off `.iram1.esp154` because that name says 802.15.4 and only reaches RAM through the `.iram1.*`
wildcard of the port's own scripts, which an application script need not carry. `.ram_text` is
the section every ESP script in the tree keeps. Other `.iram1.esp154` users are unchanged.

### Exhaustion record

`port/espressif/esp/src/hal/radio/heap_record.zig` holds one record per image, because an image
has one recording route. The record stores the failure count, which saturates, a failure
sequence number, which wraps, the last failed request's size and the `ret_addr` the allocator
received for it. The count is for reports; the sequence number is only for the episode close.

For an allocation a blob slot makes, `ret_addr` is the blob's call site. Each C-ABI slot the blob
calls is a non-inline function that reads `@returnAddress()` once at entry and passes it as
`caller` to every allocation it makes; no slot reaches the allocator through another slot's
entry. `blob_osi.zig:malloc` becomes `malloc_at(len, caller)` behind a `malloc` entry that passes
its own `@returnAddress()`. `calloc`, `osi.zig:realloc_internal` and `zalloc_internal` (and
through them `wifi_realloc`, `wifi_zalloc`, `calloc_internal` and `wifi_calloc`), and
`wifi_shutdown_malloc` and `wifi_shutdown_zalloc` call `malloc_at` with their own return address
instead of calling `malloc`. The object-create slots (OSI semaphore, mutex, recursive mutex, queue
and `wifi_create_queue`, `timer_setfn` through `timer.zig:setfn`, and the NPL `eventq_init`,
`callout_init`, `mutex_init` and `sem_init` through `npl.zig:alloc`) allocate with
`rawAlloc(…, caller)` in place of `Allocator.create` and `alloc`, whose `ret_addr` is their own
caller in the port.

Task create threads the slot's address through both scheduling paths, because
`blob_osi.zig:spawn_task_from` picks `task_prepare.zig:prepare_task` for a task that starts
suspended and `rtos.spawn` otherwise, and both allocate the stack and control block. The
signatures that change:

| Function | Change |
| --- | --- |
| `radio/task_prepare.zig:prepare_task` | Gains a trailing `caller: ?usize` and allocates with `caller` as the return address in place of `alignedAlloc`, whose `ret_addr` would be inside the port. It is `inline`, so it cannot read a useful `@returnAddress()` itself. `null` keeps `alignedAlloc` |
| `rtos.zig:spawn_at` (new, public for the radio adapters) | `spawn`'s body with a trailing `caller: usize` passed to `prepare_task` |
| `rtos.zig:spawn` | Signature unchanged, because applications and examples call it and an image without a radio records nothing. Its call to `prepare_task` gains the `null` argument, so its allocation keeps the address inside `spawn` |
| `blob_osi.zig:spawn_task` and `spawn_task_from` | Each gains a trailing `caller: usize`; `spawn_task_from` calls `prepare_task` or `rtos.spawn_at` with it |
| `osi.zig:task_create_common` | Gains a trailing `caller: usize`; the C-ABI entries `task_create` and `task_create_pinned_to_core` each pass their own `@returnAddress()`, the blob's call site (`wifi.zig:g_wifi_osi_funcs` `_task_create` and `_task_create_pinned_to_core`) |
| `ble/controller.zig:hook_task_create` and `bluetooth_coex.zig:hook_task_create` | Signature unchanged (`ExtFuncs.task_create`); each passes its own `@returnAddress()` to `spawn_task` or `spawn_task_from` |

The other `prepare_task` callers, `ble/npl.zig:State.prepare_worker` and the `rtos.zig`
interleave test, pass `@returnAddress()`: their allocations are the HAL's own. The `ExtFuncs`
malloc hooks and `PairWifiSlots` already pass the slot's address. Allocations the HAL makes for
itself record the Zig caller's address.

The shared heap writes the record in `tlsf.zig:Tlsf.do_alloc` when `alloc_locked` returns null,
before it leaves the interrupt guard the allocation already holds. `do_alloc` keeps the `ret_addr`
argument it ignores today. The recording allocator (`heap_record.Recording`) forwards to the
allocator it wraps and writes the record under a short interrupt guard when that returns null. A
single-radio image's `blob_osi.zig:callback_allocator` returns one over the owner's allocator, and
`npl.State` holds one over the controller's session allocator in every image. Its functions are in
`.ram_text` and its vtable in `.dram1.*`, because the BLE `ExtFuncs` hooks and NPL callbacks can
reach it from RAM code. The C6 BLE `AllocatorNotResident` check still applies to the allocator
behind it. Resize and remap refusals are not exhaustion and are not counted.

Before `attach_shared_heap`, a coexistence image's callback route is `Allocator.failing`
(`shared_heap.zig:callback_allocator`) and the paired slots return null at `route() orelse
return null`; neither touches the record, because no radio init can run before attach (it returns
`SharedHeapNotAttached`), so such a call is a lifecycle fault with no heap behind it, not
exhaustion.

`hal.radio.heap_exhaustion()` (C3/C6 `radio.zig`, H2 `esp32_h2.zig`) returns a snapshot from task
or ISR context. It and `heap_record.snapshot` are in `.ram_text`, so it also runs with the flash
cache off. The record is also exported as the symbol `esp_radio_heap_record`, which a
debugger or a memory dump reads after any stop.

The trap handler, `cpus/esp_riscv.zig:unhandled`, does not print the record. It is the default
handler of every ESP image, radio or not, and nothing at compile time tells it whether the image
links a radio: the radio selection defaults to Wi-Fi on C3 and C6, so no option there tells it
whether a radio is linked, and `@hasDecl` on `hal.radio` is true in every C3, C6 and H2 image,
because the namespace exists whether or not the image calls into it. H2's selection defaults to no
Wi-Fi, so there `radios.ble` would tell; H2 is left ungated too, so one rule covers every chip and
the record stays readable to a debugger. The forms left, a weak-extern read of
`esp_radio_heap_record` or a function pointer that radio init registers for the handler to call,
each compile a load, a test and a call into every image's trap handler; a build of the non-radio
`blinky` images with the weak-extern read changed every one of them, against the rule that an
image without a radio keeps its code. A trap
after an allocation failure therefore reports through its existing lines only, and the record
stays in RAM for a debugger. The fail-stop's exhaustion line covers every stop the port makes for
an allocation failure.

| Field | Written by | Read by | Guard |
| --- | --- | --- | --- |
| `count`, `last_size`, `last_return_address` | The route's failure path, task or ISR | Snapshot, episode logger, fail-stop | Interrupt mask: the shared heap's guard, or the recording allocator's own. The fail-stop reads with interrupts already masked; the chips are single-core |
| `sequence` (`u32`, wrapping `+%`) | Incremented by every failure, task or ISR, after `count` has saturated too | Success-path episode close only | Same mask |
| `episode_open` | Set by a failure; cleared by a later successful allocation through a record writer when no failure was counted after it began | Episode logger | Same mask. A success closes only under the guard, and only when `sequence` read there equals the snapshot it took before allocating |
| `episode_logged` | Cleared by a failure that opens an episode; set by the episode log claim | Episode logger | Same mask. Closing an episode does not change it |

A successful allocation closes an episode by snapshot compare on `sequence`, never on `count`:
once `count` saturates it stops changing, so a compare on it would let a success close an episode
that a later failure reopened. The recording allocator loads `sequence` before it forwards the
request; on success it loads `episode_open`, and when that is set it takes its guard and clears
`episode_open` only if `sequence` still equals the snapshot. A failure counted after the snapshot,
in an ISR or another task, leaves the episode open. A false match needs exactly 2^32 failures
from other contexts while one allocation is between its snapshot and its compare. The shared heap
takes the snapshot and makes the compare inside the one guard `do_alloc` already holds, so no
failure can fall between them. A task-context failure path claims the log under the guard when
`episode_logged` is clear, whether or not a success has closed the episode since its own failure
was counted, so a close between the record write and the claim cannot drop the log.

| Record phase | Failure | Successful allocation | Task-context log claim |
| --- | --- | --- | --- |
| No failure | Count, store size and address, open an unlogged episode | Nothing | Nothing to log |
| Episode open, unlogged | Count, store size and address | Close the episode if `sequence` equals the success's snapshot; otherwise leave it open | Claim it and log once |
| Episode open, logged | Count, store size and address | Close the episode if `sequence` equals the success's snapshot; otherwise leave it open | Nothing to log |
| Episode closed, unlogged (a success closed it before the failing task claimed) | Count, store size and address, open an unlogged episode | Nothing | Claim it and log once |
| Episode closed, logged | Count, store size and address, open an unlogged episode | Nothing | Nothing to log |

An ISR failure never claims the log. The next task-context failure path to run the claim logs it,
and the fail-stop prints the record regardless. One log line can cover a failure
that opened a later episode in an ISR between a task's record write and its claim.

`heap_record.reset_for_test()`, compiled only when `builtin.is_test`, clears the count, sequence
number, size, address, both episode flags, the current task's mark and the bench fault's armed
state. Every host test that reads the
record or the log count calls it first, and the radio-probes runner calls it before each probe,
so the once-per-episode and saturation results do not depend on test order.

| Entry point | Task | ISR or flash cache off |
| --- | --- | --- |
| Record writer failure path (`Tlsf.do_alloc`, `heap_record.Recording`) | Run | Run: RAM code under the guard |
| Success-path episode close | Run | Run: RAM code under the guard |
| `heap_record.slot_failed()` (option stop) | Run; skipped while the current task's `reports_allocation_failure` mark is set | Run: tests `rtos.in_isr()` first and treats an ISR as unmarked, whatever the interrupted task's mark, so it stops when the option is set |
| `begin_reported` and `end_reported` (the mark) | Run, on the owner task around a reported blob call | Never called |
| `heap_exhaustion()` snapshot | Run | Run: RAM code under the guard |
| Episode log claim (`blob_osi.zig:malloc` failure path) | Run | Skipped |
| `fatal.stop` | Run | Run |

| Timing quantity | Bound and source |
| --- | --- |
| Record update on failure | Constant work inside the guard the shared heap already holds, or one constant critical section in a recording allocator |
| Episode close on success | Shared heap: constant work inside its existing guard. Recording allocator: one load of `sequence` before forwarding and one of `episode_open` after; one constant critical section only when an episode is open |
| Snapshot | One constant critical section |
| Fail-stop output | Each byte waits at most 50 ms on each output before that output drops it, as in the coex reporter (port policy). The UART TX FIFO depth and register map are C3 TRM v1.4 §26.6, C6 TRM v1.2 §27.6 and H2 TRM v1.2 §28.4.2 and §28.6, and USB Serial/JTAG EP1 is C3 TRM v1.4 §30.6, C6 TRM v1.2 §32.7 and H2 TRM v1.2 §33.7, as cited in the source |
| Bench verdict repeat | One second, port policy |

| ESP-IDF v6.1.1 source | Rule | Port | Host test |
| --- | --- | --- | --- |
| `components/esp_coex/esp32c6/esp_coex_adapter.c:111–114`, `components/esp_timer/src/ets_timer_legacy.c:43–59` | Timer `setfn` wraps `esp_timer_create` in `ESP_ERROR_CHECK` (`:58`), which aborts with the code, file and line, and does nothing under `NDEBUG` (`components/esp_common/include/esp_err.h:102–121`) | Named fail-stop in every build mode | "timer_setfn fail-stops with the record when the timer node allocation fails" |
| `components/bt/porting/npl/freertos/src/npl_os_freertos.c:106`, `:143`, `:155` | Event and event-queue init `BLE_LL_ASSERT` their object; the controller build maps it to `assert` (`components/bt/host/nimble/nimble/nimble/controller/include/controller/ble_ll.h:53`) | Named fail-stop | "BLE NPL eventq init fail-stops when its allocation fails", "BLE NPL event init fail-stops when the event pool is exhausted" |
| `npl_os_freertos.c:878`, `:917–920` | Callout init asserts on an empty pool and returns -1 when its allocation fails | H2 fail-stop, C6 `BLE_NPL_ENOMEM` (existing per-chip outcome) | "H2 callout init fail-stops when the callout allocation fails", "C6 BLE-only and coexistence callout init returns ENOMEM when callout allocation fails" |
| `npl_os_freertos.c:590–595` | Mutex init returns `BLE_NPL_INVALID_PARAM` when its allocation fails | Same, and the record is set | "BLE NPL mutex and semaphore init return INVALID_PARAM and set the record" |
| `components/bt/controller/esp32c6/bt.c:536`, `components/bt/porting/mem/bt_osi_mem.c:22–41` | Controller `_malloc` returns null without a log | Same, and the record is set | "BLE ExtFuncs malloc returns null and sets the record" |
| `components/esp_wifi/esp32c6/esp_adapter.c:68–71`, `:336–340` | Wi-Fi adapter `malloc` and `zalloc` return null | Same, and the record is set | "blob malloc returns null, sets the record and logs once per episode" |
| `components/heap/heap_caps.c:49–60` | A failed allocation calls the registered failure callback, then aborts if `CONFIG_HEAP_ABORT_WHEN_ALLOCATION_FAILS` is set | The record replaces the callback: no application code runs in the failing context. The option stops through the fail-stop at a blob slot outside a reported blob call | "the fail-stop option stops on the first failed blob slot allocation", "the fail-stop option leaves init and the retried deinit ioctl as error.OutOfMemory" |
| `components/heap/Kconfig:120–124` | `HEAP_ABORT_WHEN_ALLOCATION_FAILS` defaults to `n` | `fail_stop_on_allocation_failure` defaults to `false` | Compile coverage in `radio-probes` |

IDF v6.1.1 builds the NPL with `OS_MEM_ALLOC` set (`npl_os_freertos.c:35`), so its event-queue,
callout and mutex objects come from pools that assert. The port allocates those objects from the
NPL allocator, which records, and keeps the return codes of IDF's allocation branch where the ABI
has one.

### Test plan

Host tests run in the radio-probes harness (`port/espressif/esp/build.zig`, test runner
`src/hal/radio/stop_panic_runner.zig`). The runner declares `radio_fatal_hook`, which keeps the
record it is passed and exits as `check_panic` does for the step. A probe can also name a
scenario that requires a nonzero count, the expected last size, a return address at the probe's
own slot call, or a log count from `count_osi_logs`. `shared_heap.zig:TestRoute` routes allocations to a failing allocator; its
`install` wraps the test allocator in the recording allocator, so a refusal updates the record as
in the single-radio callback allocator. Shared-heap record tests attach a real `SharedHeap` over a short buffer
through `shared_heap.zig:swap_for_test`.

- Each fail-stop row above, in each image class that reaches it: single-radio Wi-Fi, BLE-only, H2
  BLE and coexistence.
- The record: count, size and return address after a failed shared-heap allocation, a failed
  single-radio callback allocation and a failed NPL allocation in single-radio C6, H2 and portable
  coexistence (the NPL through `hook_allocator`); saturation; episode open, log claim and close;
  an ISR failure that does not log; resize refusal not counted.
- Counted once: a recording allocator built over the shared heap's allocator, and one built over
  a recording allocator, return the allocator unwrapped, and one failure through them counts one.
- The return address: a failed `calloc`, `realloc_internal`, `zalloc_internal`,
  `wifi_shutdown_malloc` and `wifi_shutdown_zalloc` each record the address its own caller passed,
  not an address inside the port; `malloc` and an object-create slot record their own, and so do
  the slots that stop, `timer_setfn`, `wifi_timer_setfn`, the NPL `eventq_init` and the H2
  `callout_init`, whose probes make the call once with memory and once without. Task create records the
  slot's address on every path: `osi.zig:task_create` and `task_create_pinned_to_core` through
  `rtos.spawn_at`, `ble/controller.zig:hook_task_create` through `prepare_task`, and
  `bluetooth_coex.zig:hook_task_create` through `rtos.spawn_at`. An image without a radio keeps
  `rtos.spawn`'s code.
- The episode snapshot: a failure counted between a success's snapshot and its close leaves the
  episode open; a success that closes the episode between a task failure's record write and its
  claim does not drop the log; with `count` saturated, a failure after a success's snapshot still
  leaves the episode open.
- Each record test starts from `heap_record.reset_for_test()`, and the tests pass in any order.
- The opt-in option, in a probe configuration that sets it: stopping on a failed blob `malloc`,
  NPL mutex init and task create; not stopping on a failed init allocation, on a blob
  allocation inside a reported blob call, or on the driver deinit ioctl, which still returns
  `error.OutOfMemory` and is retried; a failed configuration ioctl and the driver release of a
  single-radio `Wifi.deinit` return `error.OutOfMemory`, in the coexistence and in a Wi-Fi-only
  probe configuration; every ESP-NOW session call is a reported blob call. Nesting: a failure after an inner reported call returns,
  still inside the outer one, does not stop. ISR: a slot failure in an ISR that interrupted a
  marked task stops. Per task: a slot failure on another task during a marked call stops.
- The option off: a probe that reads `@sizeOf(rtos.Task)` with and without the option shows the
  field only with it, and with the option off a failed blob slot neither stops nor reads a mark.
- The exhaustion line's RAM formatter against known values.

`zig build test-ram-placement -Doptimize=ReleaseSmall` in `examples/espressif/esp` roots
`hal.radio.fatal.stop`, the record writers (the shared heap's and both recording allocators'),
`heap_record.slot_failed`'s stop (`slot_failed_stop`, which only an image with
`fail_stop_on_allocation_failure` links), `ble/npl.zig:fail` and `ble/controller.zig:fail`, and
`heap_exhaustion` and `heap_record.snapshot` where an image links them out of line, in every radio
image class and layout that links them: C3 Wi-Fi (`compile_wifi`), image, direct and flashless
boot; C6 BLE-only (`ble_scan`), image, direct and flashless boot; H2 BLE; C6 coexistence; and the
bench images, among them C6 Wi-Fi, C6 BLE-only and C6 coexistence with the option set. It checks
that their call graphs, the step text and the record stay in RAM. A RAM function's calls to plain
helpers (`callback_context.zig:in_isr` and `current_task`) are forced inline, and the record masks
interrupts with its own `csrrci`/`csrsi` pair instead of core's critical section, whose CPU helpers
(`globally_enabled`, `fence`) are plain functions that every image shares, so the walk holds without
the optimizer's inlining and no non-radio image changes: the C6 BLE-only option bench is also built
Debug and checked with
`--radio-fatal-only`, which roots these functions alone, because the scheduler and vendor-table
roots still rely on ReleaseSmall inlining. The fail-stop and the exhaustion
line's formatter run with runtime safety off: a failed safety check in a Debug or ReleaseSafe
build would call the flash-resident panic handler, which a stop with the flash cache off cannot
run.

The hardware bench backs the radio allocators with a slice of the image's `.heap` region and starts
the radio. A root declaration `esp_radio_heap_fault: heap_record.FaultSite` (public as
`hal.radio.HeapFaultSite`) names one call site (`.timer_setfn`, `.npl_eventq_init` or `.blob_malloc`). `std.mem.Allocator` carries no site tag,
so the site tags itself: immediately before its allocation each injectable site calls
`heap_record.fault_site(comptime site)`. The site is the blob's slot, never a function the HAL
also calls: `.timer_setfn` is armed in `osi.zig:timer_setfn_at`, around its call to
`timer.zig:setfn_at`, because the HAL registers the PHY tracking timer through `timer.zig:setfn`
and returns that failure as a Zig error. When `site` equals the root's and the fault has not
fired, that call arms the fault with the current task, and `heap_record.fault_site_done(site)`
after the allocation disarms it. The record writers (`Tlsf.do_alloc` and
`heap_record.Recording.alloc`) check the armed state first. On a call from the arming task outside
an ISR they disarm it, take their real failure path without touching the heap they guard (write
the record under the guard and return null) and set `esp_coex_fault_reached`. The slot's own
failure handling then runs unchanged, so the fail-stop, return code or option stop that follows
is the production one. An allocation from an ISR or another task in between is not consumed and
proceeds. The site disarms after its allocation returns, so an armed fault never outlives its
site. When the root does not declare `esp_radio_heap_fault`, `fault_site` is an empty inline
function and the writers' check is comptime-false, so non-bench images compile neither the arm
nor the check. Allocations at other sites, including the HAL's own start allocations, proceed,
so the step that follows is fixed by the site rather than by the blob's allocation order. Only the
BLE blob's vendor table reaches the `.npl_eventq_init` site, which has no error to return. The
`.blob_malloc` site arms only outside a reported blob call, so its fault lands on a blob task's
allocation after Wi-Fi start rather than on init, which would return `error.OutOfMemory`. It is a
compile error in an image without `fail_stop_on_allocation_failure`, because only such an image
carries the mark it reads. In host tests the radio-probes runner declares
`esp_radio_heap_fault_host` and `esp_coex_fault_reached`, a test selects the site at run time in
`heap_record.test_fault_site`, and the runner's `reached` scenario word requires the fault to have
fired. The verdict line ends with `; heap fault <site> fired in task <name>`, the task the fault
fired on (copied to RAM when it fires), or `; heap fault <site> not fired`. The `bench_heap_fault_*` examples in `examples/espressif/esp` build the images below; their
fault code and the record writers are in `test-ram-placement`. The Wi-Fi + BLE + 802.15.4 images
start 802.15.4, then Wi-Fi, then BLE on the shared heap, so the NPL fault lands with the other two
radios running and the timer fault on the first registration the Wi-Fi blob makes. The PHY tracking
timer, registered when 802.15.4 starts, and the nodes the port reserves for the coexistence and
eloop timers do not pass through the site. An image whose fault does not stop the radio repeats
`FAIL heap fault <site> fired without a stop` or `FAIL heap fault <site> never fired`, then the
error the radio start returned or `radio start succeeded`, and the record's count.
Expected lines, from a fresh boot on each chip:

| Image and fault site | Expected lines on UART0 and USB Serial/JTAG |
| --- | --- |
| C3 Wi-Fi, `timer_setfn` | `PASS radio timer_setfn: out of memory; heap fault timer_setfn fired in task <name>`, then the exhaustion line |
| C6 BLE-only and H2 BLE, NPL `eventq_init` (NPL recording allocator over the session allocator) | `PASS BLE NPL allocation failed; heap fault npl_eventq_init fired in task <name>`, then the exhaustion line |
| C6 Wi-Fi + BLE + 802.15.4, NPL `eventq_init` (NPL recording allocator behind `hook_allocator`) | `PASS BLE NPL allocation failed; heap fault npl_eventq_init fired in task <name>`, then the exhaustion line |
| C6 Wi-Fi + BLE + 802.15.4 on the shared heap, `timer_setfn` | `PASS radio timer_setfn: out of memory; heap fault timer_setfn fired in task <name>`, then the exhaustion line |
| C6 Wi-Fi with the option set, blob `malloc` | `PASS radio heap allocation failed; heap fault blob_malloc fired in task <name>`, a blob task's name, then the exhaustion line |
| C6 BLE-only and C6 Wi-Fi + BLE + 802.15.4 with the option set, NPL `eventq_init` | As without the option: the NPL fail path, not the slot stop, handles the fault |

Each image is built with `std.debug.no_panic` as its panic handler, as
`examples/espressif/esp/src/coex_ieee802154.zig` is.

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
- The radio fail-stop is `port/espressif/esp/src/hal/radio/coex_fatal.zig` generalized. Reused
  unchanged: the interrupt mask, the stuck USB IN buffer release, the bounded per-byte console
  writes to both FIFOs, the RAM halt and the `esp_coex_expected_fatal` and
  `esp_coex_fault_reached` verdict. Changed: it is compiled into every radio image, its code
  moves to `.ram_text` and its step text to `.dram1.*`, it appends the exhaustion line, and the
  host build calls `radio_fatal_hook`. Its callers, and the root in
  `port/espressif/esp/tools/check_ram_placement.zig:add_radio_table_roots`, follow the rename;
  `ble/npl.zig:fail` and `ble/controller.zig:fail` join them in every image, where today only the
  portable coexistence `npl.fail` reaches it.
- The recording allocator reuses the shape of `ble/startup_memory.zig:StartupMemory`, which already
  wraps a backing allocator for the BLE hooks with its functions in `.ram_text`, and
  `blob_osi.zig:malloc_from`'s explicit `caller` argument, which the slot entries now use throughout.
- Reservations cover allocations at known points with a known owner: the Wi-Fi eloop timer and
  mutex (`osi.zig:EloopReservation`), the stop ioctl (`osi.zig:WifiShutdown.reserve_ioctl`) and the
  coex scheme timer taken during pre-init (`timer.zig:setfn_coex_reserved`, with the startup
  reservation in `coex_abi.zig`). They stay. A general blob timer registration has no such point,
  so it fail-stops instead of drawing on a timer-node reserve, as IDF aborts.
- The host tests reuse the radio-probes harness (`port/espressif/esp/build.zig`, the
  `radio-probes-*` steps, and `stop_panic_runner.zig` with its `count_osi_logs` counter) and
  `shared_heap.zig:TestRoute`.
- `Tlsf.usage` reports how close the shared heap came to its pool size. The exhaustion record
  reports when, how often and for which caller it failed. ESP-IDF v6.1.1 reports a failure through
  an application callback (`components/heap/heap_caps.c:49–60`); the record runs no application
  code in the failing context, which can be the BLE link-layer IRQ.

The HAL credits esp-rs esp-radio. The coex layout and PHY bookkeeping follow IDF v5.5.1 as cited
at `port/espressif/esp/src/hal/radio/coex_abi.zig:Adapter` and `port/espressif/esp/src/hal/radio/phy_modems.zig:State`.

## Shared patterns

[Interrupt handling and ISR routing](interrupts.md) covers slot routing, singleton owners and
handoff, including the ESP-NOW session.

## Evidence

The [portable coexistence evidence](esp-ieee802154-coex.md#evidence) adds
live reset, restore and vote checks for the portable pairs and triple.

The ESP port's `test` step (`port/espressif/esp/build.zig:build`) runs these host checks. Paths starting with `radio/` are relative to `port/espressif/esp/src/hal/`.

- `hal-host-coex` imports the shared tests via the HAL. Selection is checked by “each single radio is accepted and Wi-Fi is the default” and “each C6 pair and the triple are accepted” in `radio/radios.zig`. The `invalid-radio-selection` probe rejects the empty set. The examples' `test-coex-ieee802154` step checks the target and layout restrictions.
- Allocation exhaustion is checked by “timer_setfn fail-stops with the record when the timer node allocation fails”, “blob malloc returns null, sets the record and logs once per episode” and the other host tests named in the [spec rules table](#exhaustion-record).
- Common lifetime, allocation and entry guards are checked by “coexistence radio allocations come from the shared heap and survive release of the first radio owner”, “a coexistence radio init before attach_shared_heap returns SharedHeapNotAttached and acquires nothing”, “attach_shared_heap attaches once; a second attach is rejected and keeps the first heap” and “host radio rejects interrupt entry and a non-PLL clock before acquiring resources” in `port/espressif/esp/src/hal/radio.zig`.
- “deinit returns every node to the allocator it is given” in `radio/timer.zig` checks list reclamation. “high priority repeating 500 us timer lets a lower priority task run” in `radio/coex_timer_wait.zig` models the shared wait policy. The timer worker tests cover phase-preserving repeat rearm, deadlines crossed during callbacks, self-rearming and cross-rearming one-shots, arms during a callback, a later arm that does not wake the waiting worker, an earlier or due arm that does, an arm during the fairness sleep, registration during a callback, removal during a callback, exit between selection and commit, disarm of the committed head, and masked work that does not grow with the registration count.
- “an arm after exit leaves nothing on the pending stack after reclaim” and “paired final close lets only the selected worker callback finish” in `radio/timer.zig` check the paired final release: an arm that lands after exit and before reclaim, and dispatch closed by the last reference.
- “first enable powers on and only the last modem's disable powers off”, “tracking groups Wi-Fi apart from BT and 802.15.4 with separate stamps” and “802.15.4 shares the BT tracking group” in `radio/phy_modems.zig` check bookkeeping. “calibration and 802.15.4 release only their own references” and “baseband init runs only on transition from zero users” in `radio/shared_clocks.zig` check the counter rules.
- The legacy timer ISR tests exercise millisecond and microsecond arm, disarm, and task-only registration and deletion. The Wi-Fi semaphore tests cover a full semaphore and deferred dispatch after an ISR wakes a higher-priority task.
- `coex-layout` compiles the adapter layout assertions for RV32. `coex-callback-test` checks silent status/yield, task semaphore panics, the timer guards with a stub target, and BLE start resuming after spawn in a 100 Hz scheduler model where a one-millisecond wait would round down to zero. “core ISR slots report a wake and ordinary scheme slots forward the task timeout” and “coex and Wi-Fi retain boot locks and ROM callbacks across fresh radio arenas” in `radio/coex.zig` check slot behavior and boot storage with fakes, including core semaphore reuse after failed pre-init.
- “public Wi-Fi deinit completes when StaStop calls public init” checks common lifecycle refusal from a Wi-Fi callback. “public Wi-Fi stop hands every stop step the reserved ioctl” checks the coex stop allocation. `hal-host-wifi_only` runs “single-radio adapter runs before driver init and releases the radio on failure”. All three are in `radio/wifi.zig`. See the [Wi-Fi evidence](esp-wifi-handle.md#evidence) for the other handle and cleanup tests.
- “a driver deinit without heap for its ioctl stays pending and is retried” and “a deleted blob task is freed into the callback route, the PP task only by teardown” in `radio/osi.zig` check deinit allocation and worker reclamation.
- The separate ESP-NOW host test artifact runs “ownership, start requirement, init rollback, and late callback after deinit”, “delayed completion prevents teardown and reuse until the old send completes”, “ESP-NOW rejects lifecycle re-entry before changing ownership” and “a Wi-Fi + BLE selection runs ESP-NOW over Wi-Fi” in `radio/espnow_session.zig`. These tests exercise the wrapper and leave Wi-Fi ordering and vendor API exclusivity to callers.
- In `radio/ble/npl.zig`, “C6 BLE-only and coexistence callout init returns ENOMEM when callout allocation fails” and “BLE-only NPL callout init handles event pool exhaustion” cover both C6 failure paths, which release the callout and return `BLE_NPL_ENOMEM`. The radio-probes harness checks, through `radio_fatal_hook`, that `event_init` on an exhausted event pool, `eventq_init` on a failed allocation and H2 `callout_init` reach the fail-stop with their named step in every image class that links them.
- The [allocation exhaustion test plan](#test-plan) lists the record, fail-stop, option and RAM placement checks and the `.heap` bench faults.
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

- `fail_stop_on_allocation_failure` is a `microzig_options.hal.radio` field. A `-D` build flag that
  sets it for every example is not designed.
- `port/espressif/esp/src/hal/radio/osi.zig:WifiShutdown.delete_task` leaves a self-deleting task's stack and control block allocated, and Wi-Fi teardown reclaims only the packet worker.
