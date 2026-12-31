# ESP32-C6 IEEE 802.15.4 coexistence

Covers: port/espressif/esp/build.zig, port/espressif/esp/ld/esp32_c6/, port/espressif/esp/src/hal/radio.zig, port/espressif/esp/src/hal/radio/, port/espressif/esp/src/hal/temperature/esp32_c6_coex.zig, examples/espressif/esp/build.zig, examples/espressif/esp/scripts/check_standalone_154_identity.py, examples/espressif/esp/scripts/coex_wifi_control.py, examples/espressif/esp/src/

## Purpose

The ESP32-C6 portable MAC shares radio lifetime and RF arbitration with Wi-Fi,
BLE or both. The ESP32-H2 shares the same code between BLE and 802.15.4;
[its own document](esp32-h2-ieee802154-coex.md) gives what differs there, and
this one describes the C6. The MAC classifies sender and receiver grant loss and preserves portable
ownership across shared modem reset. Applications can select either pair or the
triple. The hardware qualification below evaluates the supported workload profile.

## Code map

- `port/espressif/esp/build.zig:with_portable_ieee802154_coex` supplies the C6
  portable target with the coexistence linker layout and archive ABI. It also
  supplies the H2 one.
- `radio/coex_chip.zig` holds the arbiter, baseband and PHY values that differ
  between the C6 and the H2.
- `radio/ieee802154/portable.zig:Radio` owns the common reference.
  `portable_lifecycle.zig:Adapter` prepares the task-context lease.
  `portable_variant.zig:C6_Rf` uses the shared hardware.
  `portable_mac.zig:Executor` applies PTI and snapshots abort evidence.
  `portable_core.zig` retains the portable reducer and reservations. Extend the
  existing admission and RF transition in `radio/ieee802154_admission.zig` into
  the reset coordinator below, reusing STOP, isolation and MAC configuration.
- `radio/ble/controller.zig` owns HCI, blob hooks and controller startup.
  `radio/ble/esp32_c6.zig` supplies the C6 clock, reset and PHY operations.
  `radio/bluetooth_coex.zig` supplies the park-aware BLE lifecycle, session
  generations and the guarded reset hook.
- `radio.zig:init/deinit`, `radio/coex.zig:init`, `coex_abi.zig:Adapter`,
  `osi.zig:phy_modem_enable/phy_modem_disable`, `phy_modems.zig:State` and
  `shared_clocks.zig:Users/Btbb` supply common lifetime, tracking and arbitration.
- Association pause observes the Wi-Fi-specific entries in
  `wifi.zig:g_wifi_osi_funcs` before they call the shared
  `osi.zig:pair_schm_status_bit_set/clear` forwarders. Use
  `ieee802154_admission.zig` for service and serialization and the ordinary
  portable Sleep, Enable and idle-RX settings paths.
- `radio/ieee802154_pause.zig` holds the admission task, which runs association
  pauses and makes the status changes of [Status during Sleep](#status-during-sleep).
  `radio/coex_sleep_status.zig` decides those changes.
- `examples/espressif/esp/scripts/coex_wifi_control.py` judges a qualification
  session's unexplained Wi-Fi echo loss against its interleaved Wi-Fi-only
  control from the bench logs, under
  [Wi-Fi echo loss against a Wi-Fi-only control](#wi-fi-echo-loss-against-a-wi-fi-only-control).

## Invariants

**Selection.** `supported_coex_sets` admits Wi-Fi + 802.15.4, BLE + 802.15.4
and Wi-Fi + BLE + 802.15.4 through `microzig_options.hal.radio.radios`. The
ESP32-H2 admits only BLE + 802.15.4.
Use `with_portable_ieee802154_coex` on the image-boot target to provide the
cache-off linker layout. The root radio flags are the sole protocol selection.
Require the root `esp_ieee802154_portable` declaration, RTOS,
the existing shared heap and PLL checks, and valid noncolliding interrupt resources.
Keep IEEE 802.15.4 on slot 29. Move the BLE dispatcher and all its source mappings
to slot 28 in any selected set with BLE. Example images reserve slot 30 for common
radio and slot 31 for RTOS. Validate handlers, routes and software wake sources at comptime.
Bench and application images use the same selection and target. The standalone
portable target retains its separate linker layout. Reject an incompatible layout,
legacy 802.15.4 coexistence and coexistence on every chip but the C6 and the
H2 at build time.

**Boot stack and application RAM.** The C3 and C6 HP section scripts check for
at least 12 KiB between the end of static RAM and the end of DRAM, which is
the default stack top. An application that moves the stack owns the size
check for its chosen placement. Applications that allocate from the gap
must reserve space below the stack top before creating their heap.

The benches compute the available main stack from the linked bounds and the
optional local heap partition. They paint below the live stack pointer with
interrupts masked before starting the workload. The terminal report measures
the high-water mark from the first changed word and includes the unpainted
startup frames in usage. It reports usage and total capacity on success or
failure, and requires at least 2 KiB of untouched space to pass. This measures
writes to the main stack during the run, including the pre-switch interrupt
frames. RTOS task stacks and the separate interrupt stack have their own
storage. Static analysis of linked frames can help locate large visible
call paths. Indirect vendor calls and ROM code prevent a static bound on
total foreground use.

**Driver stacks.** The admission task and the MAC interrupt handler each run
the driver's reducer to its full depth. `radio/ieee802154/stacks.zig` holds the
admission task's stack size and the least `cpu.interrupt_stack.size`. Both are
larger with `ieee802154_enhanced`, whose frames are larger, and each belongs to
an optimize mode, because inlining and safety checks change the frames. The
driver rejects a smaller interrupt stack at compile time, and Wi-Fi with
802.15.4 in Debug, whose image does not fit the ESP32-C6.
`port/espressif/esp/tools/check_stack_depth.zig` adds up the frames along the
deepest direct call chain in a linked image. The `test-coex-ieee802154` step
checks the images of every radio combination and optimize mode that links, and
building a coexistence example in ReleaseSmall checks that image. Both fail if a
chain and a fixed reserve do not fit. The reserve stands for what the walk does
not see: indirect calls, ROM code and nested interrupts. An overflow is silent:
the task writes into the shared heap below its stack, where another task's stack
can lie, and the interrupt handler into the code and data that the linker placed
below the interrupt stack.

**Bench evidence.** The coex qualification examples opt into MAC probe sidecars
and extra snapshots with `esp_ieee802154_coex_bench`. The register, reset and
RX-trace benches enable their own stimuli and trace buffers in the image root.
Applications can read grant totals and the first MAC proof failure without
enabling bench storage.

**BLE observations.** The BLE coexistence workloads select `.writes` through the
root's `ble_observation` declaration for connection, subscription and ATT write
observations. The echo peer selects `.echo_peer` for discovery timing and
notifications. In the default mode, the ESP transport takes no receipt timestamps
and the shared host retains its stock packet-processing path. The ATT callback
field is assignable in every mode. Applications can select BLE coexistence with
no observer declaration.
An observing host takes caller-owned `Observations` storage and a session
transport by value. The storage stays at a fixed address while the host uses
it. Reusing storage across a restart preserves the generation captured in
each earlier transport, so its send and receive operations stay retired.

**Supported workloads.** IDF v6.1.1 `docs/en/api-guides/coexist.rst`, Overview,
describes the shared RF path for all three radios. Its C6 support tables rate pairs.
Use their stable intersection for the triple's supported profile, then qualify it
under simultaneous traffic. Wi-Fi STA scan, connecting and connected are rated stable
both with BLE advertising or connected and with an 802.15.4 Thread or Zigbee end
device. BLE advertising and connected are also stable with the end device.
Use that profile for triple qualification and the corresponding profiles for the pairs.
Wi-Fi STA with 802.15.4 scan or router is rated unstable. SoftAP and Wi-Fi
sniffer RX with a router are unsupported. BLE scan with an end device is unstable,
and with 802.15.4 scan or router is unsupported. The radio flags select protocols.
The IDF matrix's operating roles apply to the workload profile.
The matrix supplies workload guidance. RF is time-shared and 802.15.4 regular RX
remains opportunistic. Radio selection checks protocol bits. Network role and BLE
procedure belong to the application, and portable operations remain available in
admitted images.
[ESP-IDF v6.1.1 C6 coexistence guide](https://docs.espressif.com/projects/esp-idf/en/v6.1.1/esp32c6/api-guides/coexist.html#supported-coexistence-scenario)

**Shared lifetime.** Attach the heap from a task before any init. Reuse the coex adapter,
semaphore split, timer reservation and worker from [ESP radio stack, Invariants and
Design tables](esp-radio.md#design-tables). Init claims the stationary portable handle and
one common reference with its MAC off. Roll back the claim if common init fails.
Retain the portable PHY priority reservation from [ESP MAC PHY tracking](esp-ieee802154.md#phy-tracking-and-teardown).
Start the shared timer/PHY worker at the reserved priority above every application
task on first common acquisition, including Wi-Fi-first and BLE-first. Later
portable Init reuses it. Use the timer wait policy of [ESP radio stack](esp-radio.md#design-tables): arms wake the worker only when due or ahead of its committed tick.
Enable acquires C6 modem clocks, the IEEE 802.15.4 PHY flag and one BTBB reference in that
order. Prepare the shared scheme before first PTI use. Reset and configure the MAC with
producers and IRQ routes off. Capture the reset `CLOSE_RF_SEL` as the normal policy
until the next verified MAC reset. Program ACK MIDDLE and TX/RX IDLE, publish 802.15.4 status in
task context, then publish the IRQ route and admit work. Roll back acquired steps in reverse
order after verifying isolation. Scheme startup failure admits no work. Return the common
init error from Init when it occurs there, or use the portable startup hardware-fault
path for Enable failure. Disable settles the MAC, verifies isolation with leases
held, clears 802.15.4 status, releases its scheme-enable vote, drops BTBB, clears its
PHY flag and drops its clocks. Pin the lease and storage on unverified retirement.
The common reference lives from Init through verified Deinit, including Disable and Sleep.
Perform status and vote calls with task scheduling available. On Enable, recheck
process flags and stale latches under the executor mask before publishing the route.
On Disable, keep launch routes revoked and verify isolation again after those calls
and before dropping BTBB, PHY or clocks.

**Pinned startup and stop.** The first common owner creates the worker and disarmed
PHY timer and acquires the arbiter clock lease below. Use the boot-resident adapter, semaphore and
ROM-table storage. Register the adapter, reserve a scheme timer node from the attached
heap, then call `coex_pre_init`. The pinned `coex_core_pre_init` calls `coex_schm_init`,
which installs the default scheme and consumes the timer reservation synchronously
through `setfn`. Next the core initializes ROM callbacks and data and clears arbiter
registers. The clear routine briefly borrows the gate and clears it on exit. Reapply
and verify the common lease on every return from pre-init, including error, before
publishing a reference or starting rollback. The ROM data initializer sets
`coex_pti_tab_ptr`. Check it before PTI use.
Protocol-specific callbacks may be absent during pre-init, with their producers off.
Additional references skip pre-init. After final release, repeat it with a fresh scheme
timer node and the retained boot storage. On failure use the common
retirement sequence below before releasing the gate. If no arbiter writer ran, join
any created worker and release only acquired resources.

After common acquire, Wi-Fi installs its OSI table and boot locks before driver init.
BLE registers ext/NPL and `ble_osi_coex_funcs_register` before controller init or
enable. Forward the later protocol `coex_init` requests through the existing driver
and OSI hooks. The pinned `coex_core_init` returns success immediately. This request
consumes no timer and establishes no callback readiness. `coex_core_deinit` also
returns immediately. Final common cleanup balances votes, retires timer producers
and joins the worker before freeing its nodes.

Forward one successful `coex_enable` and one matched `coex_disable` per live
protocol. The pinned core counts successful enables and sets the active flag
above one owner. The triple adds a third independent vote. Dropping to two keeps
the active flag set and dropping to one clears it. Route Wi-Fi OSI and BLE direct
requests through the existing per-protocol vote owner. Portable Enable holds its
own vote through Sleep and a temporary reset park. Withdraw vote and status
on verified Disable or fault retirement. In an image with Wi-Fi the status alone
is also released in a longer Sleep ([Status during Sleep](#status-during-sleep)). Keep Wi-Fi and BLE registration ready
before a vote makes their scheme callbacks reachable. Coalesce duplicate
requests, unwind only the failing protocol's successful acquisitions on verified
rollback and retain its vote if producer retirement is unverified.

The first initializer installs the common worker, clock lease and scheme. Later
initializers reuse them, including when the first portable Init has its MAC off.
Enroll 802.15.4 at Enable. Apply the following sequences to the triple and the
corresponding two-radio orders to the pairs. Each column names a completed lifecycle
step before the next starts.

| First live protocol | Second | Third and incumbent behavior |
| --- | --- | --- |
| Wi-Fi | BLE | 802.15.4 Enable acquires BTBB already initialized by BLE, configures only its ZB path and adds status and vote |
| Wi-Fi | 802.15.4 | BLE start uses the reset coordinator, restores the parked ZB path and adds its vote. Wi-Fi remains active |
| BLE | Wi-Fi | 802.15.4 Enable reuses verified BTBB and adds status and vote. Both incumbents retain their callbacks and clocks |
| BLE | 802.15.4 | Cold Wi-Fi init and start leave RX armed and add the Wi-Fi vote |
| 802.15.4 | Wi-Fi | Cold Wi-Fi init leaves RX armed. BLE start then parks and restores the live ZB path with Wi-Fi active |
| 802.15.4 | BLE | BLE start parks and restores the live ZB path. Cold Wi-Fi init leaves RX armed with BLE active |

In every order a Wi-Fi stop retires Wi-Fi producers before dropping its vote.
Warm start reacquires it. A BLE controller stop retires controller work and
timer 4 before dropping the BLE vote, BTBB, PHY and clocks. Advertising stop
or disconnect alone changes only activity. Portable Disable drops only the
portable lease and vote. Survivors retain callbacks, status and RF ownership
through each departure and rejoin. Retire the shared worker, adapter and clock
only at final common release. The BLE stop contract applies to a port-internal
controller shutdown path used for qualification, with the public controller
lifetime described in [ESP radio stack](esp-radio.md#protocols).

**Clock and RF leases.** All gate updates go through
`analog/esp32_c6.zig:shared_clocks_set_enabled` or its existing guarded private
gate path. In portable coexistence images add a distinct common arbiter owner to the clock
accounting. A gate stays enabled while any of its owners hold it. In particular,
add the common arbiter owner to `Users.coex()`; it adds no BT or ETM use.

| Gate or lease | Owner and acquire | Release |
| --- | --- | --- |
| Modem bus and arbiter `CLK_COEX_EN`, source/divider and power-state mapping | First common reference owns the portable coexistence arbiter vote under `coex_init_mutex`. Open modem APB and establish the existing power-state map before taking the vote. Snapshot the previous COEX LP clock selection and open and read back `CLK_COEX_EN` before pre-init. Permit the pinned clear routine's temporary gate write only inside unpublished startup, with clocks otherwise sealed against concurrent reconfiguration | Keep through protocol Disable, nonfinal release, startup rollback and final timer retirement. Close timer dispatch atomically and join the worker, then close adapter timer submissions and reclaim the worker and nodes. Keep the arbiter clock open while disabling hardware timer requests, verifying the persistent request-enable bits and restoring the prior COEX LP clock selection. Remove the common vote, read back the gate, and check the release deadline under the same interrupt mask. A failed proof, or a release deadline that passes, panics with the failed step named. Inside a parked reset the release deadline is the parked backstop, and a release that takes longer than the 50 ms retirement bound records the lateness. Outside a park the 50 ms bound is the deadline |
| Private modem clocks | Each protocol owns its guards. Wi-Fi OSI owns Wi-Fi MAC and BB/APB/44 MHz users. BLE controller owns its security, BLE timer and LP timer gates. Enabled 802.15.4 owns ZB MAC/APB. A separate temporary ZB register vote belongs to the task doing BLE-first BTBB init or shared reset verification | Release only the caller's successfully acquired private gates after verified producer retirement. Keep the temporary vote through the last ZB verification. Preserve incumbent ownership across reset, and Wi-Fi initialized ownership across warm stop |
| Shared BT clock and ETM | `shared_clocks.zig:Users` accounts BLE/802.15.4 for BT and ETM, plus calibration for BT. Calibration also owns the temporary Wi-Fi BB clocks under the PHY mutex | Drop calibration after calibration/wake returns. Remove each protocol vote only after its own producers retire |
| PHY and RF clocks | `osi.zig:phy` owns per-modem flags and opens common PHY clocks and tracking on first modem. Enabled 802.15.4 takes only its flag. Later modem enable and tracking use the same mutex | Last modem disarms tracking under the mutex and closes RF/PHY before dropping PHY clocks. Never shut down a peer's lease |
| BTBB blob lifetime | `coex.zig:btbb` under its mutex initializes on first acquisition by BLE or 802.15.4 and restores after an invalidating reset, with BT and required ZB clocks enabled | Each protocol drops its own count after producer retirement. Count release performs no reset or register writes |

The last common reference closes timer dispatch under the same interrupt mask
that selects a callback. A callback selected before close may finish and use
the ordinary hooks. Protocol teardown drains its own producers before dropping
its reference. The owner joins the worker before reclaiming its storage and
verifies hardware retirement before dropping the arbiter vote. Join and
readback failures, and a release deadline that passes, panic with the failing
step named.

### Shared lifecycle faults

Wi-Fi init and start leave the portable MAC armed. Station association has
the separate [pause policy](#wi-fi-association-pause). Common acquisition reuses
the incumbent's worker and arbiter lease. Later Wi-Fi startup writes use its
private gates and the guarded shared PHY paths. Normal RF grants still
time-share the antenna. The Wi-Fi lifecycle permit excludes competing reset
transactions and admits no shared reset edge. The same ownership applies
through a stage-aware startup rollback.

| Phase | Hardware and ownership | Entry and exit |
| --- | --- | --- |
| Common reference held | Each protocol owns its route and vote. The common mutex serializes references. The PHY and vote mutexes serialize their respective shared state | Init adds a reference. A verified protocol retirement drops its reference. Only BLE and explicit shared reset may park an incumbent |
| Final retirement | Protocol producers are retired. Timer dispatch is closed. A selected callback can finish before the worker exits | Successful join allows reclamation. Verified hardware retirement allows removal of the arbiter vote |

| Event or entry point | Common reference held | Final retirement |
| --- | --- | --- |
| Wi-Fi init or start | Preserve armed RX, latched events and the incumbent's DMA. Vendor completion and callback routing proceed normally | A new common acquire waits for the lifecycle mutex |
| BLE start/stop or explicit reset | Use the bounded park and restore sequence below. Retry a refused admission before mutation. A disabled MAC with an RF lease awaiting foreground cleanup returns `Busy` | A new common acquire waits for the lifecycle mutex |
| Shared vote, lock, reset or hardware readback fault, failed park or restore proof, a parked backstop that passes, or unretired worker | Panic with the failing step named. Exception: a radio init lock (`radio.zig:lock_init`) that times out before the pulse, in the final scheduler tick before the backstop, unparks and returns `Timeout`; if the backstop passes during the unpark, `PeerPark.finish_sample` panics | Panic with the failing step named |
| Parked reset past its budget, before its backstop | Record the lateness ([Parked reset cutoff overrun](#parked-reset-cutoff-overrun)) and continue: before the pulse, proceed to it; after it, finish restore, rearm and publication | A final release inside the park is bounded by the backstop and records any time past its 50 ms bound the same way. A release outside a park keeps the fatal 50 ms bound |
| Timer callback | Follow the existing shared timer and protocol dispatch ownership rules | Finish the callback selected before close. Join the worker before reclaiming timers |

During shared lifecycle transitions, `WouldBlock` permits retry from task
context, and `Timeout` is returned where the request can be retried or cleanup
can resume. `WifiRollbackPending` directs the Wi-Fi owner to retry cleanup through
Deinit. The portable interface uses `Busy` for admission refusals.

| Timing | Budget and source |
| --- | --- |
| Wi-Fi lifecycle MAC park | Zero. Vendor semaphore and PP completion waits retain their ABI semantics while the incumbent can service RX |
| Final common worker retirement | 50 ms port policy from the start of release; expiry is terminal after final release commits. Inside a parked reset the deadline is the inherited parked backstop, and time past the 50 ms bound is recorded as lateness |

The esp-hal BLE NPL adapter also asserts on failed coex initialization and in
`osi_assert` (`esp-radio/src/ble/npl/mod.rs`). These faults stop through the port-level
[radio fail-stop](esp-radio.md#radio-fail-stop), which every radio image links and which
keeps this bench's `PASS` and `FAIL` verdict. Allocation exhaustion in a coexistence image
follows the [allocation exhaustion rules](esp-radio.md#allocation-exhaustion) and updates the
image's exhaustion record, through the shared heap or, for BLE NPL objects, through the
recording allocator over the controller allocator. The fail-stop follows ESP-IDF v6.1.1 `components/esp_phy/src/phy_init.c:294`
(clock readback assertion), `components/esp_hw_support/modem/modem_clock.c:63–70`
(refcount assertion), `components/bt/controller/esp32c6/bt.c:572–579`
(controller assert), and `components/ieee802154/driver/esp_ieee802154_dev.c:153`
(`IEEE802154_ASSERT`). The C6 coex adapter's blocking semaphore slot uses
`portMAX_DELAY` (`components/esp_coex/esp32c6/esp_coex_adapter.c:87–93`).
ESP-IDF's Wi-Fi lifecycle (`components/esp_wifi/src/wifi_init.c:372–471`
and the vendor start entry) relies on arbitration with 802.15.4 left enabled. This lifecycle change leaves IEEE frame and ACK rules unchanged.

**Shared hardware producers.** Install clocks before first and last PHY work,
BTBB initialization or reset. Later modem enable and tracking can adjust RF
with an enrolled MAC active. Keep leases pinned and abort latches armed for that
vendor-managed change. Resolve attributes grant changes to the current arm.
Qualify that live PHY paths cannot initiate, reset or rebind the ZB producer.
First BTBB init calls `ieee802154_txon_delay_set` in the pinned archive. Bar BLE
and ZB launches during init and hold a temporary ZB register clock lease when
needed. Reapply and verify ZB timing after a ZB MAC reset before routing IRQs.

### Shared reset transaction

**Admit and park.** BLE controller start and stop and any task-owned shared
BTBB/APB reset can begin in any healthy portable phase, including Sleep. Cold
Wi-Fi init uses the same transition to serialize shared resource acquisition.
A Wi-Fi path whose write footprint is verified free of shared reset and peer
producer writes can proceed without parking ZB, as can warm start/stop.
Advertising, scanning and connection changes that keep the BLE controller
running use the ordinary paths.

The common radio lifecycle owns reset authority. With a portable handle
installed, run the transition on its owning task. Hand off a request from any
other task before reserving the transition. The caller and owner use the same
absolute acknowledgement deadline. The caller cancels the queued token under
the admission mask on timeout. The owner checks the deadline under that mask
before accepting the token. An expired or cancelled token can never run.
Once the owner acknowledges a request, the operation uses its own lifecycle
bounds. Reject callback/ISR entry before claim or mutation. Reserve the transition against Enable, Disable, Deinit and
other peer transitions, then drop lifecycle locks before draining ACKs or
invoking the vendor. Keep the handle installed, pin all reachable DMA and retain
its common, clock, PHY, BTBB and scheme ownership. Verified D or Deinit supplies
the stored isolation proof without off-MAC reads. Quarantine or unverified
isolation blocks the reset. If the reset affects an incumbent BLE controller,
complete [BLE controller retirement](#ble-controller-retirement) before arming
the reset. Restore the controller through the verified start path, with a fresh
HCI session and the normal connection loss semantics of controller stop. A
running Wi-Fi producer may continue only for a reset with a verified footprint
outside its clocks, registers and producers. Other shared
resets require equivalent park and restore proofs for every affected owner.
A standalone reset with no live BLE or 802.15.4 lease acquires its own
temporary BT, BT APB and arbiter leases and verifies the gates before pulse.
Release those leases only after verified restore. Keep them pinned if
retirement or restore cannot be verified.

**Park settlement.** Use a distinct reducer handoff mode for park, from the
first pre-STOP settlement through final STOP and any K recovery. Reuse Close's
producer checks, ACK drain, deadlines and cancellation terminals. Skip its
request-discard step. Suppress fresh arms, TX retry, new CCA assessments and
measurement replay throughout, including after processing timer or co-latched
events. Allow the existing own-ACK path to finish an owned RX. An eligible END
owns its reserved slot and ACK. Keep their DMA pinned and service the ACK on its
original deadline. Settle late END or ACK in the final STOP snapshot under base
precedence. Use the clock sample immediately before the STOP write to
decide whether the original peer watchdog expired through timer reprogramming.
Publish the RX once, with only verified ACK and Pending flags, and apply the
base request-consumption rule to the matching explicit Receive.
A rejected or pre-END RX does not consume the request.

Use the [quiet RX commitment](esp-ieee802154.md#invariants) before issuing
STOP. Recheck RX substate and latches immediately before the MMIO command
and bound the commitment through the inactive process readback. If an
eligible RX END arrives after the preliminary guard, the final guard
defers STOP, settles the legacy or enhanced ACK on its original deadline,
and retries retirement. An ACK already in A uses its own deadline before
the guard runs.

The final guard protects a live RX arm only. An arm whose frame or ACK the park
has settled has no slot for a successor, while its MAC may keep receiving and
acknowledging. Issue its STOP at once, as an ordinary service does, under the
[post-ACK STOP commitment](esp-ieee802154.md#5-timing-budget) where it sent an ACK.
A successor still on air then goes unacknowledged and its sender retries.

This exceeds the pinned IDF flow in
`esp_ieee802154_dev.c:stop_rx` and `stop_tx_ack`, which issues STOP without
waiting for an owed ACK. The pinned controller hook in
`bt.c:esp_reset_modem` also pulses shared BTBB without checking ZB RX.
STOP can terminate an enhanced ACK waiting for
Notify. Do not use STOP to discover whether an ACK was owed.

Bound the number of guard retries under the original park deadline. On
exhaustion, return retryable `Busy` before any shared write. A Busy park
leaves the radio in service. Its settlement can consume the last event of a
producer whose STOP the park cutoff then prevents, or of a peer ACK wait whose
watchdog expired. No later event retires that producer. Before returning
`Busy`, the park therefore issues its STOP, bounded by the synchronous STOP
budget instead of the park cutoff, and settles it as an ordinary service does:
a retry or backoff continues, a backoff CCA that is already due starts, and
otherwise RX rearms. It also arms TIMER0 for a response
window it recorded, at the window's original cutoff. The bench
forces RX END between the preliminary and final guard and scores it
separately from an ACK already in phase A. Both the local ACK flag and
the peer's matching ACK result must pass.

Settle a valid matching peer ACK as an earned terminal in W, including when a
single snapshot advances C/T through TX_DONE into W. At the same SYSTIMER
service sample where ordinary settlement would open a Pending response window,
record its channel and absolute cutoff using the base response duration and
eligibility checks. Park records this logical window even in the final STOP
snapshot. It neither arms RX nor programs TIMER0 for the window unless it
returns `Busy`. Reject
ambiguous or grant-lost ACK evidence under the base rules. W without a match
ends with no_ack and no retry. C/T preserves earned starts and completion,
and otherwise uses the base interruption terminal or classified loss. Cancel
a pending backoff TX that has no earned terminal. Publish an earned ED/CCA
result or Aborted if unfinished.

Carry forward the reducer's settled state, including any existing window with
its original cutoff, the deferred Receive behind it (channel and request
identity), any unconsumed explicit Receive, the logical channel, and the
active idle-RX request independently of its configured idle policy. Preserve
the committed settings, fault record, earned FIFO and its ordering, result
credits, borrowed buffers, notify registration and pending wake. Keep the
public clock epoch. Retire hardware identities and invalidate old-arm RSSI.
D or Deinit has no receive continuation to restore. I and Sleep remain quiet
if no receive intent was active, even with idle policy enabled. In R, B, A,
C, T, W and M derive continuation from settled logical intent, never from the
old hardware phase. In K use the settled successor's intent and results and
its actual reset-entry cutoff. Record grant counters before reset.

After the final snapshot, revoke MAC and software wake routes, disable launch
sources, ETM and timer roles owned by the portable arm, and fence MMIO. With
`ieee802154_enhanced`, revoking the routes also unmaps the radio deadline's
source on slot 29, whose level stays latched for service after restore. A
timed launch's TIMER0 route is already retired by then: park settlement stops
TIMER0 and disables the route before it retires the timed C or T, and the
attempt's counter is spent ([ESP OpenThread](esp-openthread.md) proposals 6
and 12). Verify
all RX/TX/ACK/ED process flags, DMA retirement, event mask, slot mapping and
pending levels. Clear retired latches after settlement. Publish the parked proof
under the executor mask with the affected leases still live. K recovery must
finish and verify its own producer under its existing deadline before this proof
can be published.

**Pulse and restore.** Tie the scoped reset permit to the reserved transition,
its verified parked owners, allowed fields and absolute deadline. Exclude PHY
tracking and other writers to affected fields during the pulse and restore.
Keep the shared scheme worker available. Recheck the launch fences before the
pulse. The masked IRAM hook may use that permit to execute the approved pulse and record assertion
and deassertion readbacks, never to call task locks, drain ACKs or restore drivers.
A compatible `opts=5, start=0` outside the permit may only cancel BLE's own timer
4. Other reset requests outside the permit perform no shared write. Latch a
denied supported request for task handling, and fail its enclosing operation if
the blob expected a synchronous reset. Qualify that the pinned controller's
necessary reset hooks run at the authorized lifecycle boundary. Keep BLE's
timer request fenced until BLE and the restored hardware are ready. If stop
only cancels that timer and its write footprint is verified local, it can
complete without interrupting ZB. ZB-only fault recovery continues to pulse
only ZB MAC reset.

Every authorized BTBB/APB pulse invalidates shared BTBB programming independently
of its reference count. The coordinator assigns restore to the BTBB owner in
`coex.zig` under its BTBB mutex, with BT and ZB register clocks held and affected
launches still fenced. Run the audited pinned BTBB initializer on the normal
first acquire or once for a reset that invalidated an existing lease. The restore
does not acquire or release a logical reference. Verify the BLE and ZB baseband
fields in the register ledger, including the combined shared timing word. Mark
the programming valid only for the latest verified reset. Account for any pulse
inside controller startup before allowing either protocol to launch. If the
pinned lifecycle combines a reset with a launch that cannot be fenced until
restore, the selection cannot qualify.

The portable executor owns ZB restore for an enabled handle. With launch routes
off, use its verified ZB MAC reset and isolated configuration path. For D and
Deinit, verify isolation and any borrowed ZB timing fields with the temporary
clock lease. Configure the portable PIB on the next Enable. Restore the applicable PIB
(channel, addressing, filtering, source match/Pending policy, power, CCA/ED and
ACK settings), ZB timing and security defaults from software policy. Restore ACK
MIDDLE, idle TX/RX PTI and the verified normal `CLOSE_RF_SEL` policy established
by the ZB MAC reset. Retain settings publication and per-arm snapshots. Read back the programmed fields
and clock/reset state, check no DMA/producer or stale IRQ is live, and establish
fresh counter baselines. Never replay a command, DMA binding, live timer,
event latch or reserved bit from a raw snapshot. The BLE lifecycle owner verifies
controller, IRQ and timer 4 state for the requested start/stop. Reopen BLE
through the retirement contract below. Keep the arbiter lease, Wi-Fi callbacks
and unaffected votes intact. If reset changes any owned
scheme or timer state, verify and repair only those fields with their owner
before admitting traffic.

Revoke pulse authority before reopening launches. Under the executor mask,
sample the public clock. If a saved response window is due or past its cutoff,
retire it once and promote its deferred Receive exactly as on base window
expiry, updating the explicit request and logical channel. Without a deferred
Receive, fall through to any surviving explicit request or active idle-RX
request. If the window still survives, retain its deferred Receive and arm
TIMER0 for the remaining duration only. Republish the portable route and select
RX in the base order: live response window, explicit Receive, then active
idle-RX request allowed by policy, then, with `ieee802154_enhanced`, a due
receive window for what remains of it. Restore reads "due" from the window's
start and end against the clock, since it selects RX before Resolve services
any radio deadline latched during the park (a timed TX's far stage, a window
boundary) as [ESP OpenThread](esp-openthread.md) proposal 12 says. Preserve
the logical intent without an arm when capacity is unavailable. Any new arm
gets a fresh identity and reservation with the ordinary PTI and DMA rules. Deliver pending notifications under the
base contract. D stays off. A verified rollback uses the same restore proof
and resumes the surviving owners. A terminal shared reset or restore fault panics. Before asserting reset, verify
the park proof and that the parked backstop has not passed. A sample past the
budget records the lateness and proceeds. Assert and deassert each authorized reset edge
before reporting its readback failure.

### BLE controller retirement

Use this sequence for internal stop, for rollback after a partially published
start, and to park an incumbent BLE controller for a shared reset. Track the
BLE controller session separately from the common scheme and the portable
park. Serialize its transitions on the lifecycle task. The session progresses
from starting to running, closing, then retired. Stage the BLE
retirement work before fencing 802.15.4 when it only uses BLE-owned resources.
Charge any BLE step that must run during portable park to that window.

A controller session handle carries its generation by value. Direct command,
ACL and receive calls check that generation at admission and when committing
their result. A stale handle fails even when the call first enters after
restart. A call admitted before closure keeps its backing resources pinned
through retirement. A dequeue committed before closure keeps its copied packet.

| Entry or route | Fence and drain | Publish or reopen |
| --- | --- | --- |
| Direct HCI command/ACL and host transport wrappers | Close command and ACL admission atomically before stopping producers. Refuse with `NotEnabled` before validation, buffer allocation or vendor send. The host adapter uses its existing transport error mapping. Track admitted calls through allocation, copy, ownership transfer and return. Wait for them to leave, then verify controller disable retires blob-owned submissions and buffers | Admit only after verified controller readiness and publication of the running session. Bind the host transport to that session so a previous binding cannot submit into a restarted controller |
| Direct and wrapped HCI receive | Make queue wait registration and the closing check atomic. Seal delivery and wake a blocked receiver immediately with `NotEnabled` (mapped by the wrapper), including when the queue is empty. A dequeue committed before close keeps its copied packet. Close wins over a pending wait, overflow or timeout after close commits. Drop undelivered packets and reset overflow for the retired session after callbacks and receivers leave | Create an empty queue for the fresh session. After restart the host obtains a fresh binding and resets command/ACL credits and connection state. Never replay old HCI packets or allow an old waiter to consume new packets. The transport clock remains a boot-time observation |
| Controller-to-host event and ACL callbacks | On close, switch delivery to discard while freeing vendor packets through their original pool. Drain invocations that already acquired a route. Detach host delivery after controller disable, using a drop-and-free stub if the pinned transport needs a callback address. Verify HCI producers and transport routes are retired before reclaiming queues, contexts or pools | Install fresh callbacks with live backing state during startup. Allow verified startup callbacks to queue only for the new session. Host delivery opens with running publication |
| BLE IRQ and timer 4 | Allow IRQ service needed by admitted sends and the controller disable path. Then mask producers, cancel and verify timer 4, disable the BLE slot, unmap its sources, clear owned latches and verify deassertion and no pending dispatch. Drain in-flight handlers before clearing callback/argument slots | Install the fresh dispatcher entries while sources are fenced. Enable only the sources needed for the audited start sequence, after their backing state is ready and shared reset fences permit. Publish running after route and timer readbacks |
| BLE NPL and vendor tasks | Close new work submissions at retirement. Keep only audited shutdown progress, cancellation and release paths available through controller/stack disable and deinit. Cancel callouts and queued work, fence new callbacks, unregister ext/NPL hooks, and join all BLE-owned workers and admitted invocations before reclaiming their arguments, pools, task or allocator state | Prepare new NPL state and workers before registering hooks. Open only the paths required for audited startup until full running publication |
| BLE scheme callbacks | Seal new BLE-specific scheme dispatch at close, except for calls proved necessary to complete controller disable. Fence those remaining calls when disable returns and drain all admitted BLE calls before releasing BLE state. Keep boot-resident guards for any vendor registration that can remain reachable while the common scheme runs. A sealed guard returns the ABI's inert result or no-op without referring to retired BLE state. Retire only owned BLE status and vote after producer retirement. Preserve Wi-Fi and 802.15.4 dispatch and votes | Install current BLE callback state before registration or any vote exposes it. Enable a callback only when its dependencies are ready for the current startup or running session. Common pre-init is reused while incumbents hold references |

Hold the masks or route locks only for admission, accounting and publication.
Wait with scheduling enabled and without locks needed by admitted calls or
vendor shutdown. Verify the controller and route fences before releasing
BLE clocks, PHY, BTBB, its common reference or any reachable state. Hardware
reset and resource reuse require verified retirement, including on failed
startup. Bound all drains and joins by an absolute transition deadline.
Park before closing HCI so quiet-guard refusal leaves the incumbent session
open. After the park is verified, recheck BLE idle under the admission mask
and close HCI. Bound admitted HCI drain and producer retirement by the parked backstop
([Parked reset cutoff overrun](#parked-reset-cutoff-overrun)). The
lifecycle task uses the remaining backstop for coex vote, PHY, BTBB, timer
and radio init mutexes; a radio init mutex that times out before the pulse
unparks and returns `Timeout`, and the others panic. NPL event queue, NPL
semaphore and mutex and NPL delay waits on that task follow the wait table
there: each returns its ABI result when its own timeout ends it and panics,
naming the wait, when the backstop ends it. A blocking coex semaphore take
panics when either its own timeout or the backstop ends it; a non-blocking
take returns 0 before the backstop and panics only past it
(`osi.zig:semphr_take`). Sample the clock again before each retirement
mutation. A sample past the budget records the lateness and continues, and
one past the backstop panics. Bench builds keep a separate `.park_cutoff`
diagnostic even when an earlier watchdog was recorded.
Capture park failures while masked and report them after the lifecycle
owner has restored the routes and released the interrupt mask.
Retirement wakes the idle NPL callout worker immediately so joining it can
begin before the next periodic poll. Disarming or deleting an absent legacy
timer is idempotent, as in ESP-IDF v6.1.1 `esp_timer/src/ets_timer_legacy.c`.
An incumbent restart keeps the MAC parked through both controller shutdown and
startup under the same budget and backstop. The lifecycle task temporarily runs one priority
above the lowest application priority where the scheduler has room, or keeps
its higher priority. Lowest-priority application work can run during lifecycle
waits. The scheduler applies the floor independently of mutex inheritance
and removes only the floor on exit. The shared-reset bench
captures the startup-entry clock and the common cutoff and reports them after
restore or isolation. Failure after HCI close panics at the failed retirement
step. Release BLE's vote and backing state only after its producers retire.

A failure before the HCI fence leaves the old session open if preflight has
changed nothing. Once retirement commits the HCI fence, that session stays
closed. A verified rollback that restores BLE follows fresh startup
publication. Before the first NPL worker exists, startup failure releases the
provisional common reference and resumes the incumbent from its verified park.
Fresh BLE startup can retry. Retain the common worker while a surviving
protocol holds a reference. An incumbent restart allocates the replacement
NPL worker before the stop can close HCI. A refused stop discards that unpublished
worker. The pinned `r_ble_controller_init` and `r_esp_ble_msys_init` ABI takes no
reservation, as shown in ESP-IDF v6.1.1 `components/bt/controller/esp32c6/bt.c`
and `components/bt/porting/mem/os_msys_init.c`. The pinned archive's
`ble_ll_mem.c.o:r_ble_ll_mem_alloc` uses the registered ExtFuncs allocator.
Capture controller and MSYS allocations through that hook and NPL object
allocations through the NPL allocator during successful startup. The archive's
`ble_interface_rom.c.o:r_ble_controller_enable` and `r_ble_controller_disable`
also create and delete the link-layer task through ExtFuncs. Reserve its
stack and task backing through the same allocator. Hold those
blocks for the incumbent. Verify they all retire at stop, then reuse them by
size and alignment under the same configuration. A committed restart carries
these blocks, the common reference and the empty NPL event pool into startup.
Steady-state allocations use the backing heap and leave the startup reserve
available. A request outside the recorded startup allocation plan panics.
A final BLE stop returns the reserve to its original allocator.

**Deinit preflight.** Split common release into a fallible task-context admission and an
infallible commit in the portable coexistence path. Run admission before dispatch, owner changes or
`release_idle_rf`, including error cleanup. A rejection returns `WouldBlock` from the concrete
HAL lifecycle and leaves phase, results, routes, MAC, BTBB, PHY, clocks and common refcount
as they were at entry. A permit represents the handle's existing live ref and is local to
the serialized task call. Hold no common mutex during Close or ACK drain. If Close fails,
retain the common ref and apply the base fault/isolation rules. On success keep the singleton
excluded until MAC isolation, RF release and final common commit complete. Commit takes the
common mutex without a second fallible callback check. This is the fix for the issue's
release-on-shared-error requirement. No portable vtable error or result is added.

### Parked reset cutoff overrun

A parked reset (an incumbent BLE restart, or a task-owned shared reset that
parks the 802.15.4 MAC) holds two absolute SYSTIMER instants that start
together: a qualification budget and a fatal backstop. The budget is
`ParkBudget.ordinary` (10 ms), or `.triple_restart` (12.25 ms) for an
incumbent BLE restart with a live parked MAC in a Wi-Fi + BLE image
(`coex_reset_transaction.zig:ParkBudget`,
`ieee802154/portable.zig:park_for_peer`). The backstop is
`coex_reset_transaction.zig:park_backstop_us` (1.5 s, port policy). Once the
park is verified, the owner finishes reset, restore and rearm however late,
up to the backstop. A clock sample past the budget records the lateness and
the transaction continues. Every lock, wait, drain and join on the lifecycle
task is bounded by the backstop, and a sample or wait past it panics with the
step named. Readback, proof, lease and duplicate-pulse failures stay fatal.

**The delays this tolerates.** The budget is wall time, and the lifecycle
task runs one priority above the lowest application priority
([BLE controller retirement](#ble-controller-retirement)). Anything that
keeps the owner off the CPU after commitment delays the restore by its own
duration:

| Source of delay | Masked or busy | Handling |
| --- | --- | --- |
| Public temperature read during the 10 ms TSENS settle | Would hold the PHY mutex across the settle | Settle runs with the mutex released and the CPU yielded |
| USB Serial/JTAG `reconnect` and `Disconnect` | Masked up to `bus_reset_timeout` (1 s by default) | Refused with `RadioActive` while a radio is live |
| Flash program and sector erase | Masked, cache suspended, one ROM call | None: delays the restore by its duration |
| Any application task above the lifecycle task's priority, and interrupt load. A 3072-bit RSA exponentiation in such a task takes about 753 ms on the C6 and 1.8 s on the H2, and longer with the random divider against power analysis ([ESP RSA accelerator](esp-rsa.md)) | Busy, not masked | None possible: no gate can refuse a computation |

The last row is why per-caller gates cannot close the class, and why the
budget is a qualification limit instead of a fatal deadline.

**Where the 10 ms comes from.** No C6 TRM section, ESP-IDF source or
pinned blob ABI that this design cites imposes a deadline between the BTBB
reset pulse and its restore. The figure is port policy:

- Table 5's parked-reset row cites only "measured intervals and the
  characterization used to select the restart policy". The
  `.triple_restart` comment records that Wi-Fi + BLE traces reached
  10.211 ms at the failed start marker and adds a margin. So the restart's
  own work already reaches the budget it is held to.
- The 10 ms matches the base port's synchronous STOP and reset-verification
  bounds, which [base table 5](esp-ieee802154.md#5-timing-budget) sources to
  "the in-tree legacy `Radio.stop` budget", also port policy.
- ESP-IDF v6.1.1 `bt/controller/esp32c6/bt.c:esp_reset_modem` (the
  `CONFIG_IDF_TARGET_ESP32C6` block at lines 550–570) pulses BTMAC and BTBB reset with no 802.15.4 park, restore or
  deadline ([Prior art](#prior-art)). IDF has no counterpart to the budget.

The budget bounds the 802.15.4 interruption, which this design chose to
exceed IDF on ("a bounded interruption with fail-closed recovery",
[Prior art](#prior-art)), by qualification: the bench fails on any recorded
lateness, so a regression in the restart's own work still fails it. The
backstop bounds a hang.

#### Lateness checks

Each of these compares the clock with the park instants. Past the budget
each records the lateness and the transaction continues; past the backstop
each panics with the step named.

| Check | Where | Past the backstop |
| --- | --- | --- |
| `PeerPark.sample_before`, and through it `in_time`, `transaction.authorize`, `ieee802154_coex.zig:whole_ticks_while_parked` and `lock_while_parked` | `ieee802154/portable.zig`; the rule is `ieee802154_coex.zig:check_park_sample` | Records and returns `ParkBackstop`. `ieee802154_shared_reset.zig:verify_time` turns it into the same `false` as a failed readback, so `coex_reset_transaction.zig:run` returns `HardwareFault` and `on_owner` panics. `bluetooth_coex.zig:check_park`, `pulse_while_parked`, `reset_pair_modem`, `verify_timer4_arm` and `PeerPark.finish_sample` panic directly. `bluetooth_coex.zig:park_timing` returns it to `start_parked` or `stop_on_owner`, whose `errdefer` or caller (`Restart.start_parked`) panics |
| The `MacProof` `.cutoff` check (`portable_mac.zig:restore_in_time`) | Executor actions `rx_start` and `timer_arm`, `acquire`, `reset` (before and after the ZB MAC reset edge) and `update_event_enable`, while `restore_backstop` is set | `PeerPark.finish_with` sets `restore_backstop` to the park backstop. A late check fails like a readback: `pair_reset` returns false and `finish_with` panics "shared radio 802.15.4 reset backstop passed", or rearm sets `startup_fault` and `portable_core.zig:State.restore_peer_park` panics "shared radio 802.15.4 rearm backstop passed". Lateness before the backstop is recorded by the `finish_sample` calls that bracket the restore |
| `ieee802154_admission.zig:Admission.reset_permitted` | Permit set to the backstop by `bluetooth_coex.zig:allow_reset` and by the cold rebind in `pulse_while_parked` | A blob reset hook that runs past the backstop inside `r_ble_controller_enable` or `r_ble_controller_disable` fails `pulse_while_parked.permission` and panics |
| `bluetooth_coex.zig:HciDrain.in_time` and `HciDrain.wait` | Read the clock directly against the backstop | `ble/session.zig:drain_hci` returns `Timeout`, and `stop_on_owner` panics "shared radio BLE HCI callbacks did not drain" |
| `ble/npl.zig:State.finish_retirement` | `now.before(backstop)` | Returns false, and `stop_on_owner` panics "shared radio BLE worker did not join" |
| Locks with an explicit deadline | `osi.zig:phy_temperature_lock_before`, `phy_bt_enable_before`, `phy_bt_disable_before`; `coex.zig:pair_enable_before`, `pair_disable_before`, `btbb_disable_parked` | Refuse even a free lock and panic with the lock named |
| Vote checks | `coex.zig:check_vote_cutoff` before and after `coex_enable` and `coex_disable` | Panic "shared radio vote enable timed out" or "disable timed out" |
| Common release | `radio.zig:deinit_parked` and `release_pair`, then `retire_common` and `coex.zig:retire_pair`. Inside a park the release deadline is the backstop; it feeds `ieee802154_coex.zig:require_release_time`, `timer.zig:join_for_pair_retirement`, `lock_for_release`, `timer.zig:reclaim_retired_pair` and `coex.zig:verify_pair_retirement`, and time past 50 ms from the start of release is recorded as lateness. It runs inside a park when a parked transaction drops the last radio reference after restore (`ieee802154_shared_reset.zig:on_owner`, `bluetooth_coex.zig:stop_on_owner`), and from `radio.zig:finish_start_step` when a first-owner start fails inside a park. Two callers have no park and keep the fatal 50 ms deadline: `radio.zig:deinit`, and `finish_start_step` when the start runs outside a park, such as a failed cold BLE start before its reset rebind | Panic "common release backstop passed", the join timeout, or the lock named. Outside a park, past 50 ms: "common release cutoff expired" |
| Waits that read the registered backstop | See [Waits on the lifecycle task](#waits-on-the-lifecycle-task) | Per wait |

#### Waits on the lifecycle task

`ieee802154_coex.zig:begin_park_wait` registers the park backstop for the
calling task, from `ieee802154_shared_reset.zig:on_owner` (live park only),
`bluetooth_coex.zig:start_parked` (warm start and restart, and a cold start
after its reset rebind) and `stop_on_owner`. `parked_backstop` returns it
only to that task outside ISRs. These waits read it, directly or through
`coex.zig:vendor_wait_cutoff`, which also folds in a vote callback's own
cutoff:

| Wait | Past the backstop | Why |
| --- | --- | --- |
| `osi.zig:semphr_take` (coex adapter and blob semaphores) | A blocking take panics "shared radio arbitration semaphore timed out" when either its own timeout or the backstop ends it. A non-blocking take returns 0 before the backstop and panics past it | The C6 coex adapter's blocking semaphore slot uses `portMAX_DELAY` in IDF (`esp_coex_adapter.c:87–93`), so a take still blocked at the backstop is a hang |
| `ble/npl.zig:eventq_get` | Takes a queued event first and returns it, even past the backstop. With the queue empty, a non-blocking get returns no event. A blocking get waits for the requested timeout, and panics naming the wait if the backstop has passed at entry or ends the wait | An empty result the controller did not request is outside the ABI the port qualifies, where a timeout is only the requested one (`npl.zig:timeout`). Dequeuing a queued event does not wait, so the backstop has nothing to bound there. A transaction past its backstop still stops at its next park sample, at the latest at the final sample that ends every park ([Where lateness is recorded](#parked-reset-cutoff-overrun)) |
| `ble/npl.zig:mutex_pend`, including a recursive pend, and `sem_pend` | Return `timed_out` only when the requested timeout ends the wait; a non-blocking pend and a recursive pend return at once as the ABI says. A blocking pend panics naming the wait if the backstop has passed at entry or ends the wait | As for `eventq_get` |
| `ble/npl.zig:time_delay` | Sleeps the requested delay. Panics only when the delay would end past the backstop | A blob delay is a fixed sleep the controller asked for. A delay that ends past the backstop cannot finish in time |
| `coex.zig:lock_pair_timer`, `pair_enable_before`, `pair_disable_before`, `check_vote_cutoff` | Panic. A Wi-Fi caller's own cutoff passed to `pair_enable_before` still applies | These locks guard short register and vote work. Waiting past the backstop is a hang |
| `timer.zig:lock_mutation` | Panics "shared radio timer mutation lock timed out" | As above |
| `radio.zig:lock_init` (`init_ble`, `init_radio`) | Returns `Timeout` in the final scheduler tick before the backstop: `ieee802154_coex.zig:lock_before` waits only whole ticks (`WaitDeadline`), so a held lock times out up to one tick (1 ms) early. It runs before the pulse, where `ieee802154_shared_reset.zig:on_owner` and `bluetooth_coex.zig:start_parked` unpark (`park.finish(false)`) and return it. The backstop is registered only for a live park, so the unpark runs `PeerPark.finish_with` with a live MAC. If the backstop passes during it, `finish_with` panics at one of three points: "shared radio park backstop passed at PeerPark.finish.entry" at its first `finish_sample`, "shared radio 802.15.4 rearm backstop passed" when `transaction.authorize` refuses the rearm, or "shared radio park backstop passed at PeerPark.finish.rearm" at its final sample | The only wait that fails the request instead of panicking, and only before the pulse. It is the one exception to "a wait past the backstop panics" |

The registered backstop is a port addition. Outside a park the same waits
use only their requested timeouts. The NPL waits enforce it through
`ieee802154_coex.zig:NplBackstop`, whose remaining ticks never reach zero
before the backstop, so a scheduler timeout can only be the requested one.

**What a late owner breaks.** From the design and code; the
`bench_coex_shared_reset` injection below measures it on hardware. This
table covers lateness before the backstop. Past the backstop the chip stops:

| Party | Effect of restoring late | Source |
| --- | --- | --- |
| Parked 802.15.4 MAC | Its state survives the delay under the design's rules. Park verified producer, DMA, process-flag and route retirement and drained any owed ACK under its own deadline before the budget starts. `portable_core.zig:State.resume_park` compares a saved Pending response window with the clock at resume, retires it when due and promotes its deferred Receive under the base expiry rule | [Park settlement](#shared-reset-transaction), base table 5 |
| 802.15.4 peers | The interface stays deaf for longer. A frame sent to it gets no ACK, and the sender applies its own retry rules, as during any parked interval | IEEE 802.15.4 §7.5.6.4, as in the spec-rule rows |
| 802.15.4 clients | Notifications stay deferred from park entry until the final restore check ([table 5 prose](#5-timing-budget)), so a client waiting on one waits through the overrun | Deferred notification rule |
| BLE | An incumbent restart has already closed the session with controller-stop semantics. A late restart delays the new session | [BLE controller retirement](#ble-controller-retirement) |
| Wi-Fi | A reset whose verified footprint excludes Wi-Fi keeps Wi-Fi running through the park. The owner holds the PHY mutex across `transaction.run` (`ieee802154_shared_reset.zig:on_owner`), across controller enable and disable and across BTBB restore (`bluetooth_coex.zig`). A PHY tracking pass that falls due in that hold blocks the shared timer worker in `osi.zig:phy.track` until the owner releases the mutex, with the radio timers queued behind it. Mutex inheritance (`rtos.zig:inherited_priority`) lends the worker's priority to the owner meanwhile. A Wi-Fi association pause admission defers until the transition ends | [Admit and park](#shared-reset-transaction), [Pause timing budget](#pause-timing-budget) |
| Pinned blobs | The port injects the backstop into the BLE controller's NPL waits and the coex semaphore ([Waits on the lifecycle task](#waits-on-the-lifecycle-task)). Before it the controller sees only the timeouts it requested. IDF has no such deadline. Whether the controller tolerates a reset hook that returns late is measured by the bench | `bt.c:esp_reset_modem`, `ble/npl.zig`, `osi.zig:semphr_take` |
| The transaction | Every check in [Lateness checks](#lateness-checks) records and continues | `ieee802154_shared_reset.zig`, `coex_reset_transaction.zig:run`, `ieee802154/portable.zig:PeerPark.finish_with` |

**Alternatives.**

| Option | Change | Cost | Long masked work, higher-priority tasks |
| --- | --- | --- | --- |
| (a) Overrun is recorded, not fatal (this design) | After the park is verified, the owner finishes reset, restore and rearm however late, up to a backstop. Aborting and retrying the reset gains nothing: after the pulse, restore is mandatory and a retry meets the same delay. Reporting an error to the lifecycle caller gives it nothing to act on. Before the pulse, proceeding is better than refusing: a refusal unparks and retries, which costs a second interruption | The interruption bound is a measured qualification limit, not an enforced invariant | Each delays the restore by its own duration and stops the chip only past the backstop. Nothing to add per caller |
| (b) Owner-runnable time | Charge the budget only for time the owner could run, or extend it by masked time | Needs timestamps at every critical-section entry and exit, a core primitive shared by every port (core is port-agnostic), or scheduler preemption accounting. ROM and blob code that masks internally is invisible to it. Each SYSTIMER read has a real cost (table 5's K row budgets one) | Covers masked sections that use the primitive. Still panics on preemption by higher-priority tasks unless the scheduler accounts for it too |
| (c) One rule and one gate for long masked work | Any masked section above a budget yields or checks a single reset-window gate | `enter_critical_section` is infallible and runs in interrupts and in the reset owner itself, so it cannot wait or refuse. The gate becomes a HAL helper that each long operation adopts, which is per-caller again | Covers the HAL operations that adopt it. Cannot cover application code that masks through core, or higher-priority tasks |
| (d) Document application constraints | State that no code may mask or keep the lifecycle task off the CPU for longer than the remaining budget during a radio lifecycle transition | Unenforceable. The HAL itself violates it (flash erase). The failure is a field panic | Each remains a panic |

Prior art. ESP-IDF v6.1.1 avoids long masking while radios run instead of
gating it. Its MPI and AES drivers wait on an interrupt by default
(`mbedtls/Kconfig`: `MBEDTLS_MPI_USE_INTERRUPT`, `MBEDTLS_AES_USE_INTERRUPT`,
both `default y`), and SHA serializes on a peripheral lock with interrupts
enabled (`mbedtls/port/sha/core/sha.c:esp_sha_acquire_hardware`). On a
single-core chip, a flash operation suspends the scheduler and disables only
non-IRAM interrupts (`spi_flash/cache_utils.c:spi_flash_disable_interrupts_caches_and_other_cpu`,
the `CONFIG_FREERTOS_UNICORE` branch), and an erase yields between commands
(`spi_flash/Kconfig`: `SPI_FLASH_YIELD_DURING_ERASE`, `default y`). This
tree's `analog.sleep_blocked()` refuses sleep entry and, through
`RadioActive`, a USB detach while a radio is live: a per-caller gate that
closes one caller and covers no higher-priority task. By contrast,
`ieee802154_coex_clocks.zig:arbiter_gate` derives the arbiter clock gate in
one place from the whole owner set, so no owner can close it for another.
That is the shape (a) gives the budget: one rule at the checks and waits,
not one check per delaying caller.

A long masked HAL operation delays every radio interrupt, not only the reset
owner. The flash operations are the ones that remain
([ESP flash and NVS](esp-flash-nvs.md)).

**The backstop.** `park_backstop_us` starts at the same instant as the
budget: at verified live settlement, or at the cold rebind. Its bounds:

- From below, the longest delay the owner can legitimately meet: a flash sector
  erase (the flash part's own erase time), higher-priority application work,
  and a zero-hold USB `reconnect` from a task above the lifecycle task. That
  reconnect busies the CPU for up to 3 ms of SOF sampling, the 10 ms detach hold and its
  `bus_reset_timeout` (1 s by default), about 1.013 s at the defaults
  (`usb_serial_jtag.zig:Disconnect`, `ReattachOptions`). Delays stack within
  one park: a reconnect then a sector erase both land on the same
  park. A total delay longer than the backstop stops the chip. One 3072-bit
  exponentiation can be longer by itself: about 1.8 s on the H2, and up to
  four times 753 ms on the C6 with the random divider against power analysis.
  An application runs such an operation at a priority below the lifecycle
  task ([ESP RSA accelerator](esp-rsa.md)).
- From above, client timeouts that wait through the park. Notifications stay
  deferred through the overrun, and the lifecycle call returns only after
  restore. For example, an RCP host waits at most `kMaxWaitTime` (2000 ms)
  for a spinel response (OpenThread 2026.12.0
  `src/lib/spinel/radio_spinel.hpp`). A backstop above a client's timeout
  turns a hang the chip would report into a client-side failure first.

So the usable window is about 1.013 s to 2.0 s, less any masked work that
stacks with a reconnect in one park. The design covers higher-priority tasks
and masked work only while their total stays below the backstop, the 50 ms
release bound inside a park included, and the backstop must sit below every
client timeout that a park can hold.

The value is 1.5 s from the budget's start. That leaves about 487 ms above a
default zero-hold reconnect, enough for the reconnect and a stacked erase,
and 500 ms below the RCP host's 2000 ms, which also covers the spinel
request's time before the park starts.

**Where lateness is recorded.** `ieee802154_coex.zig` keeps, in every
portable coexistence image, the largest lateness of the current transaction
and a running count of late transactions and maximum lateness, written under
the mask by `check_park_sample` (through `PeerPark.sample_before`) and by a
final common release inside a park that runs past its 50 ms bound. The
restore path's `.cutoff` proof fails only past the backstop; the
`PeerPark.finish_sample` calls that bracket the restore record any lateness
before it. `PeerPark.finish_with` takes a final sample on every path,
including a cold reset with no live parked MAC, after publication and before
it returns, so the record sees every overrun up to park end; past the
backstop that sample panics with the step named. `report_park_diagnostics`
logs the transaction's lateness at error level after restore and clears it,
as it does for `park_failure`. The start, restart, stop and shared-reset
paths each call it. `park_overrun_snapshot`, shaped like
`park_failure_snapshot`, returns the running count and maximum for the bench
and the application (`ieee802154_portable.Radio.park_overrun_snapshot`).
Bench builds also keep `record_cutoff_at`'s `.park_cutoff` record.

**The overrun bench.** Without injection, every suite in
`coex_ieee802154.zig` ends with the check `park_overrun_none`, which fails
the run if any parked reset, BLE start or BLE stop recorded lateness. On the
H2 the suites print the lateness and do not fail on it
([timing budget](esp32-h2-ieee802154-coex.md#5-timing-budget)).
`-Dcoex_inject_mask_us` builds `bench_coex_shared_reset` with a spin of that
many microseconds under the interrupt mask in every parked reset, standing in
for masked HAL work such as a flash erase. By default the spin runs at the
start of `PeerPark.finish_with`, after the pulse and before restore.
`-Dcoex_inject_before_pulse` moves it to just before every pulse is authorized
(`ieee802154_shared_reset.zig:Hardware.pulse`,
`bluetooth_coex.zig:pulse_while_parked`). A BLE start pulses twice, the local
reset in `start_parked` and the BTBB reset in the controller's reset hook, so
its park spins twice. The late sample records the
lateness and the transaction proceeds to the pulse. Above the longest budget,
the run logs `COEX park_overrun` with the count and largest lateness and
checks `park_overrun_recorded`: every shared reset records its lateness and
completes, and the run's other checks still apply, except the triple
restart's budget check, which the spin fails by construction. A spin that
reaches the backstop stops the chip. After the pulse the panic is "shared
radio park backstop passed at PeerPark.finish.entry", or at
`PeerPark.finish.cold` for a cold reset with no live MAC. Before the pulse it
is "shared radio BTBB reset or restoration verification failed" for a
standalone reset, and "pulse_while_parked.permission" in a BLE controller
reset hook.

**Related mitigations.**

| Mitigation | Rule | Reason |
| --- | --- | --- |
| No flash gate | A flash program or sector erase runs whether or not a reset is parked | An erase in a park delays the restore by its duration, as it delays radio interrupt service outside one. The backstop exceeds the erase time |
| USB Serial/JTAG `RadioActive` for a masked detach (`Disconnect.begin`, and `reconnect` with holding enabled) | Refused while a radio is live | With holding enabled every detach masks for up to 3 ms of SOF sampling, the 10 ms detach hold and `bus_reset_timeout` (1 s by default). That stalls every radio interrupt far beyond the radio masked-interval allowance ([USB Serial/JTAG logger](usb_serial_jtag_logger.md#masked-interval-budget)), whatever the park does (`usb_serial_jtag.zig:RadioError`) |
| USB Serial/JTAG `RadioActive` for a zero-hold `reconnect` (one check at entry) | Refused while a radio is live | Its waits run at the caller's interrupt level, so they only delay the owner like any busy task. Deleting the check would be safe only while `bus_reset_timeout` stays below the backstop, and `ReattachOptions` lets every caller choose it |
| Temperature settle without the PHY mutex, with the restore-after-PHY rule | Settle with the mutex released | The shared timer worker runs above every application task and takes the PHY mutex for each tracking pass (`osi.zig:phy.track`). Holding that mutex across a 10 ms settle would block every radio timer behind it. IDF's sensor driver takes no PHY lock across its settle (`esp_driver_tsens/src/temperature_sensor.c:temperature_sensor_enable`) |
| Temperature settle yielding the CPU | Sleep through the scheduler | A task-context wait of 10 ms sleeps through the scheduler as the canonical wait |

The USB callers that return or panic on `RadioActive`
(`sleep.zig` and `sleep_c6.zig` through `Disconnect.begin`, and
`wdt/esp32_c6.zig:recover_usb_at_startup` through `reconnect`) keep the
refusal.

A failed cold BLE start before its reset rebind runs no park, so its final
common release keeps the fatal 50 ms join.

## Design tables

These are deltas to [ESP portable MAC tables](esp-ieee802154.md#design-tables). Phase names,
FG and Resolve have the same meanings. Hardware grant and the shared reset
transaction are orthogonal to the public MAC phase. The reset transaction moves through reserved, draining, parked, restoring
and reopened. During drain, Resolve remains the sole producer owner.
Parked and restoring have no live portable producer or service route.
Resolve never waits on a software grant or extends an admitted deadline for a grant.

### 1. Phases

| Phase | Hardware doing | Entered by | Left by | Transition owner |
| --- | --- | --- | --- | --- |
| D | MAC isolated or quarantined. Keep common ref while installed. | Init, Disable or base fault rules | Enable acquires the shared lease and enrolls status before arm | FG publishes lifecycle. Resolve seals and isolates |
| I | MAC quiet with TX/RX IDLE after retirement | Enable, Sleep or a settled operation without continuation | Base admission or teardown | Resolve sets IDLE only with no live producer. FG owns lifecycle |
| R | Reserved data RX (including response window) at LOW when armed, IDLE while unarmed | Base Receive or continuation | Grant loss settles old arm and resumes only a live continuation, or base exit. A live reason 7 break resumes after an [RX break hold](#rx-break-hold) | Resolve owns old arm and rearm. FG chooses request |
| B | LOW while listening on TX channel, IDLE with no producer | Base backoff or peer ACK retry | Base slot assessment or ACK handoff. RX grant loss preserves slot and deadline. A live reason 7 break listens again after an [RX break hold](#rx-break-hold). If it ends the frame that held back an exhausted backoff, the TX terminal is published first and the hold runs in R | Resolve |
| A | MAC immediate legacy or enhanced ACK at ACK MIDDLE, data slot pinned | Base eligible RX END | ACK terminal or classified loss, then verify retirement before rearm or close | Resolve |
| C | Chained CCA→TX at TX/RX MIDDLE ([fair time-sharing](#fair-time-sharing-with-a-connected-station)) | Base quiet slot or immediate CCA | Base assessment or TX start, or TX break terminates admitted TX | Resolve |
| T | Direct or chained TX at MIDDLE | Base launch or proven chained start | Base TX DONE/control close or TX break | Resolve |
| W | Automatic peer ACK RX under the TX scene (MIDDLE) with ACK MIDDLE programmed; keep attempt identity | Base TX_DONE of ACK-requesting TX | Match, timeout, grant loss or base close | Resolve |
| M | Standalone CCA or ED with RX scene LOW. Between the pieces of an energy scan after a refusal, quiet at IDLE ([refused scan pieces](#refused-scan-pieces)) | Base admission | ED_DONE of the last piece or of the CCA, or a classified abort, then base continuation | Resolve |
| K — TX-break recovery | Pinned hook may override PTI, launch TX, poll, STOP and restore PTI with recovery DMA bound | Resolve after old C/T producer retires and its evidence is consumed | Verify the recovery producer retired, drain its latches, then resume base continuation or finish Close. Otherwise isolate or quarantine. K's deadline is the earlier of K entry + `k_budget_us` and the handoff's STOP/park cutoff. The settled attempt's terminal does not bound K | Same masked resolver owns both the old-to-K handoff and all of K |
| Reset park (internal) | Producers, launch sources, timer roles and IRQ routes fenced. Logical deadlines remain absolute | Verified D proof or Resolve settles and retires the incumbent | Verified restoration and fresh RX admission or fault isolation | Common coordinator owns the permit. Resolve owns the parked proof and route |

### 2. Ownership

| Field or resource | Written by | Read by | Guard |
| --- | --- | --- | --- |
| Common ref, release permit and routing claim | FG | FG and IRQ route lookup | Single calling task, masked route publication, common mutex for ref commit. Quarantine pins route ownership |
| BLE session and route admission | BLE lifecycle task publishes the session. HCI and callback entries acquire and release route ownership | Host calls, IRQ dispatcher, HCI, NPL and scheme callbacks | Publish a fence under the entry guard. Drain before freeing arguments or reusing the controller. Bookkeeping and gates reachable with cache off stay resident |
| Shared scheme votes and 802.15.4 status | Protocol task hooks. In an image with Wi-Fi the admission task changes the 802.15.4 status between Enable and Disable ([Status during Sleep](#status-during-sleep)) | Protocol lifecycle and scheduler blob | Serialize common pre-init and final release. Serialize each vote with its protocol lifecycle. Do not hold a lock through callbacks that can reacquire it |
| Shared clock, PHY and BTBB leases | Common lifecycle owns arbiter; FG and protocol adapters own their leases | FG, Resolve and timer/PHY worker | Common mutex and named clock votes above, using clock mask, PHY mutex and BTBB mutex. Rollback and final release verify timer retirement before gate removal |
| TSENS power and continuous temperature configuration | Task-context PHY adapter and public C6 temperature HAL | PHY tracking and public reads | Same PHY mutex for both paths. Preserve public ownership and power on last-modem retirement |
| Register policy, applied PTI and arm identity | Resolve owns `COEX_PTI`, including `CLOSE_RF_SEL`, and lends the word to K | Resolve and MAC arbiter | Same mask as arm actions. Save the defined bits before K, hold bit 8 at the qualified zero during K and verify all defined bits after restoring policy |
| Parked logical receive state | Resolve settles explicit and idle-RX requests, response channel/cutoff and deferred Receive | Resolve and portable observers | Preserve request identities and idle policy independently. Record earned window before STOP clears timer state. Only restore an unexpired window, or apply expiry promotion. Park programs no continuation timer |
| Shared transition, parked proof and reset permit | Common lifecycle task claims transition. Resolve publishes parked proof. Masked hook records permitted pulse and readbacks | Lifecycle task, Resolve and reset hook | Serialize admission under lifecycle mutex; publish and check proof and permit under mask. Bind permit to scope and deadline. No mutex held while draining or executing blob lifecycle callbacks |
| Coex reason and TX-break recovery due | HW latches, Resolve snapshots, classifies and consumes | Resolve | One classification and one recovery admission per attributed break, including Close. Reject retired and K reasons as ordinary break triggers |
| Recovery identity, private TX DMA, clock poll budget | Resolve before K and through retirement. HW may read recovery DMA | Resolve and time callback | Mask and fence as for normal DMA. Pin old reservations, all reachable DMA and the clock/PHY/BTBB leases through K verification or quarantine. The clock poll budget ends at K's deadline (min of entry + `k_budget_us` and the STOP/park cutoff) |
| Task-side PHY, BTBB, reset and delay writes | PHY owner/worker, common reset coordinator and BTBB owner | Shared hardware and Resolve | PHY mutex for PHY work, BTBB mutex for init and restore. Fenced launches, pinned clock leases and verified parked owners for shared reset and restore |
| Coex loss diagnostics | Resolve records current-arm events and samples hardware counters | FG masked port diagnostic snapshot | Keep saturating software event totals and independent hardware deltas across reset. Never add overlapping counts. See GAP-count |
| Reservations, DMA, timer roles and pending wake | Base owners | Base consumers | Base ownership rows apply, including retirement quarantine. Settle coex evidence with other latches before changing guards, capacity or continuation |
| TIMER1 `rx_hold` role and hold record | Resolve only | Resolve | Executor mask. Overrides the base rule that TIMER1 serves only the current terminal wait or synchronous STOP and stays off in quiet RX. See [Hold ownership](#hold-ownership) |
| TIMER1 `scan_hold` role | Resolve only | Resolve | Executor mask. Only in M, between two pieces of an energy scan. See [Refused scan pieces](#refused-scan-pieces) |

The common/RF lease and route row replaces the base ownership row. The active channel,
arm and SFD row gains the applied PTI association. The ACK disposition row gains the
same-arm coex-loss outcome. Keep other base fields and guards.

### 3. Events × phases

Keep C6 RX_ABORT reasons 7, 18 and 26 and TX_ABORT reasons 7 and 18 in the
base producer masks. Reason enables are indexed by reason minus one, as in
ESP-IDF `ieee802154_mac_init`. The enums are defined in
`components/esp_hal_ieee802154/include/hal/ieee802154_common_ll.h`.
In the table, **stale** means discard retired-arm evidence without touching an off MAC.
**Fault** means apply base wrong-producer precedence (`producer_revocation`).
**Peer** applies after valid TX_DONE of this attempt, including in the same snapshot.
An unexplained live mismatch faults. Snapshot and clear through the base executor.

| Event | D | I | R | B | A | C | T | W | M | K | Cleared |
| --- | --- | --- | --- | --- | --- | --- | --- | --- | --- | --- | --- |
| TX_ABORT / TX_COEX_BREAK (18) | Stale | Stale | Fault on live arm | Fault on live arm | Fault on live arm | Break TX | Break TX | Fault if still attributed to live W | Fault | Record K break. No recursive hook | W1C old break before entering K; W1C K evidence only after its own retirement |
| TX_ABORT / RX_ACK_COEX_BREAK (7) | Stale | Stale | Fault | Fault | Fault | Peer loss after TX_DONE, otherwise fault | Peer loss after TX_DONE, otherwise fault | Peer loss | Fault | Fault: peer ACK producer must be off | W1C with rejected companion ACK evidence; clear before next attempt |
| RX_ABORT / ordinary reject (2–6, 8, 9) | Stale | Stale | Apply base reject precedence and retain RX for unambiguous rejects | Apply base reject precedence under the existing backoff deadline | Base own-ACK rules | Base wrong-source fault | Base wrong-source fault | Base wrong-source fault | Fault | Fault: data RX must be off | W1C after base co-latch settlement |
| RX_ABORT / COEX_BREAK (7) | Stale | Stale | Retire the interrupted RX arm, hold RX for `rx_hold_us` ([RX break hold](#rx-break-hold)), then issue RX_START at LOW for the request or response still eligible | Retire, hold, then restart at LOW under the existing backoff deadline. With the backoff exhausted: retire, publish `channel_access_failure`, then hold as in R if RX intent survives | Preserve saved result and apply base successor checks. The ACK goes on to its own terminal or deadline, also where a handoff waits for it | Base wrong-source fault | Base wrong-source fault | Base wrong-source fault | Fault | Fault: data RX must be off | W1C after reconciling companion latches and before restart |
| RX_ABORT / TX_ACK_COEX_BREAK (18) | Stale | Stale | Own ACK loss only after accepted END | Own ACK loss only after accepted END | Publish saved frame with both ACK flags clear | Base wrong-source fault | Base wrong-source fault | Base wrong-source fault | Fault | Fault: own ACK must be off | W1C after saving disposition; clear before rearm |
| RX_ABORT / ED_COEX_REJECT (26) | Stale | Stale | Fault | Fault | Fault | Fault on RX-side reason; kept distinct from chained CCA_BUSY/FAILED | Fault | Fault | Suppress ED_DONE, whenever in M it arrives. CCA: Aborted. Energy scan: drop this piece and [try again](#refused-scan-pieces) until the end time; Aborted if no piece completed | Fault: ED must be off | W1C after saving terminal; clear before next measurement |
| PTI change at arm boundary | No writes to isolated MAC | Apply IDLE | LOW before RX_START; IDLE when retired and quiet, including an RX break hold | LOW before RX_START; IDLE between arms, including an RX break hold | ACK MIDDLE preprogrammed before RX so auto-ACK can launch at END | MIDDLE before CCA_TX_START | MIDDLE before direct TX_START; keep C scene through chained start | Keep TX/RX MIDDLE and ACK MIDDLE through autonomous turnaround | LOW before each ED_START; IDLE through a scan hold | Hook may overwrite the word. Resolve restores bit 8 and verifies defined bits before retirement | Synchronous configuration, no latch. Reapply after MAC reset and before first arm |
| MAC TIMER1 compare, role `rx_hold` | Stale | Stale | Replaces the base R cell for this role: restart RX at LOW per [Hold events](#hold-events) | Replaces the base B cell for this role: restart at LOW under the backoff deadline | Stale: retired before any producer arm | Stale | Stale | Stale | Stale | Stale | Settle TIMER0 first. Stop and clear before RX_START |
| MAC TIMER1 compare, role `scan_hold` | Stale | Stale | Stale | Stale | Stale | Stale | Stale | Stale | Replaces the base M cell for this role: start the next piece at LOW, or end the scan ([refused scan pieces](#refused-scan-pieces)) | Stale | Stop and clear before ED_START |
| Coex latch at FG handoff | No off-MAC access | Pre-arm stale clear | Reconcile loss/END before retune and again after verified STOP | Reconcile before charging slot or committing Close | Finish owed ACK or resolve its loss under the original deadline | Settle break, CCA and sender evidence before Close result | Settle break and sender evidence before Close result | Settle peer evidence before Close result; suppress retry on Close | Settle reject before Close result | Verify K retirement and drain K evidence before Close or rearm | Consume old snapshot once; after verified retirement clear remaining stale bits before successor |

ESP-IDF v6.1.1 `esp_ieee802154_dev.c:ieee802154_mac_init` masks ordinary
data RX breaks. On this portable C6 RX path, the MAC stops listening after
a coexistence break and stays deaf until a fresh RX_START. Leave reason 7
enabled even before SFD and use the interrupt to retire or restart the arm.
Keep the request or response policy and its deadline through the restart.
The [RX break hold](#rx-break-hold) keeps this rule and
delays the fresh RX_START. It does not mask the reason.

In A the frame has already been received, so the break ends nothing. ESP-IDF routes only
reasons 16 and 18, except during a timed reception. If reason 7 does reach its
`isr_handle_tx_ack_phase_rx_abort`, that clears security and returns, without ending the
ACK or delivering the frame. This port counts the break and leaves the ACK its remaining
time.

- **Break TX.** Emit a start only with base on-air proof for the original attempt.
  Schedule K once for the consumed current-producer TX break, including final STOP
  settlement. Report `tx_done.failed`
  for an interrupted C/T attempt, no retry or CCA busy credit. This includes a break before
  SFD. An independently settled completion stands. A co-latched TX_DONE with attributable
  TX break and no independent completion proof earns no sent or peer result. Keep existing
  unknown-evidence fault handling.

**K handoff.** After classifying the old break, revoke launch routes and verify the
old producer is inactive. If STOP is needed, preserve the sampled break before STOP
and reconcile the ordinary final snapshot first. Consume the old latches with DMA
still pinned. Keep RX and ACK producers, ETM and launch timers off. Bind a separate,
static, aligned TX DMA slot with a bounded valid PSDU requesting no ACK and with
security disabled. Never replay an application frame through this path. Fence and
clear stale packet latches while quiescent before assigning the recovery identity.
Hold the route claim and live PHY, BTBB, common, clock and DMA leases.

Enter K under the same mask. Admit K only if `k_budget_us` fits before the STOP/park cutoff. Refusal and overrun settle the old result and fault, counted apart. Check the whole defined `COEX_PTI` word against the
executor's policy. Save bits 8:0, including the arm's `CLOSE_RF_SEL` setting.
The executor owns bit 8 and temporarily programs zero before calling
`esp_coex_ieee802154_coex_break_notify`. Zero is the hook's forced setting and
is permitted only for isolated recovery, subject to the bench criterion below.
The pinned hook returns without writes when TX CCM schedule-status bit 18 is
set. Otherwise it writes the entire PTI word to `0xff`, issues TX_START, polls
time, issues STOP and writes back only the saved low byte, leaving bit 8 clear.
Keep the old terminal staged. No watchdog, ISR or foreground continuation can
independently launch work during K.

After either return, verify all base process flags are inactive. Confirm the hook
left the saved PTI byte intact and bit 8 at zero. Restore the saved bit 8 with a
field write, then verify all defined bits against the saved policy before any
rearm or release. Never restore reserved bits from a raw snapshot. Take a fresh
post-quiescence event-and-reason snapshot. Use these steps after normal service
and final Close, including Deinit. Any mismatch faults, with leases held through
isolation. Clear K's own STOP/break abort
and any K latches before rebinding DMA. K events earn no application result,
attempt-start, ACK or retry credit and cannot recursively trigger the hook. Account
for them as recovery diagnostics. On-air start or completion, RX/ACK/ED evidence,
an unexplained reason, clock failure or unverified retirement faults. Preserve
the original earned result and apply base fault/isolation, with DMA quarantined
if reset cannot be verified. Restore only the surviving ordinary continuation and
reapply its PTI before launch. K must never emit a PPDU or leave an
armed producer.
- **Peer loss.** Reject the co-latched ACK candidate. Keep the original deadline if the
  current peer producer is demonstrably still active. On retirement without a match, use
  the normal `no_ack` outcome and existing missing-ACK retry policy. During Close suppress
  retries. A separately earned match stands. No response window from lost ACK evidence.
- **Data loss.** Count the rejection and suppress the same-arm co-latched END/ACK
  credit per base data-reject precedence for reason 7. The portable ESP receive arm earns frame
  ownership at eligible END, so a lost pre-END frame spends no result slot and
  consumes no explicit request. Ambiguous successor DMA follows the existing post-ACK
  retirement fault path. Publish any previously saved frame once. ACK loss defeats
  co-latched ACK_TX_DONE as in the base. Count all observed grant losses, including
  retry-hidden ones. RF denial with no observable MAC activity is measured by peer
  sequence gaps. GAP-count covers what the silicon can count locally.
- **Other base rows.** RX_SFD_DONE, RX_DONE, TX_SFD_DONE, TX_DONE, ACK_TX_DONE, ACK_RX_DONE
  and ED_DONE use the co-latched precedence above. RX_ABORT and TX_ABORT gain only
  the listed current-producer reasons. The STOP reason table retains its commanded
  reasons. In the final snapshot, recognized coex reasons go through these rules
  before the uncommanded-abort fault row. A STOP reason can overwrite a break reason.
  Preserve reasons already recorded.
  TIMER0 keeps its response and backoff roles, and applies the slot rule only after
  reconciling coex evidence. TIMER1 settles any categorized abort before deciding that
  progress is missing. The `rx_hold` and `scan_hold` roles are the TIMER1 roles that are not a
  terminal wait. Their compares restart RX or an energy scan and never fault missing progress. TIMER0/TIMER1 roles cannot launch during K. Settle due logical
  work once after its retirement, under the original deadlines. Software wake follows
  the base settlement and drain rules after K completes or faults.

An authorized reset request takes the handoff below after ordinary latch
settlement. Once parked, pending IRQs cannot dispatch the old owner. Any fresh
process flag, packet latch or DMA activity during park/restore invalidates the
proof and faults. Sample process flags and latches immediately before each
shared pulse and retain the observation before any ZB reset. Check the clock
after the readback used to authorize the pulse or accept STOP retirement.
Rebaseline counters after reset. A rearm requires the restored PTI and event
routes to read back, and faults complete notification even when both routes
have been isolated. The park
mode retains earned FIFO entries and logical RX intent while discarding hardware
arm and timer identity. Timer0 cannot launch work during the handoff. Any due
window expiry promotes its deferred Receive once.

### 4. Entry points × phases

Run the base entry-point cell after the specified guard. **Resolve** means use the
base admission, Busy, configuration or poll rule with coex evidence settled first wherever
the base requires settlement. **Close** includes that same evidence through final retirement.
The task-only lifecycle guard rejects callback/ISR before locks, lease preparation, dispatch
or deferred release. Concrete Init/Deinit return `WouldBlock`; portable Enable/Disable
return `Busy`. Sleep and other interface calls keep their existing single-task and notify
non-reentry contract. They do not acquire or release a scheme vote in a callback.

| Call | D | I | R | B | A | C | T | W | M | K |
| --- | --- | --- | --- | --- | --- | --- | --- | --- | --- | --- |
| Radio.init | Guard, then claim and acquire common ref | Guard, then Busy | Guard, then Busy | Guard, then Busy | Guard, then Busy | Guard, then Busy | Guard, then Busy | Guard, then Busy | Guard, then Busy | Run after masked recovery finishes |
| Radio.deinit | Guard and admit common release; verify isolation and commit | Guard, admit, Close and commit | Guard, admit, Close and commit | Guard, admit, Close and commit | Guard, admit, drain then Close and commit | Guard, admit, Close and commit | Guard, admit, Close and commit | Guard, admit, Close and commit | Guard, admit, Close and commit | Run after masked recovery finishes |
| enable | Guard, acquire lease, configure and enroll before first arm | Guard, Resolve | Guard, Resolve | Guard, Resolve | Guard, Resolve | Guard, Resolve | Guard, Resolve | Guard, Resolve | Guard, Resolve | Run after masked recovery finishes |
| disable | Guard, base no-op | Guard, Close and release | Guard, Close and release | Guard, Close and release | Guard, drain then Close and release | Guard, Close and release | Guard, Close and release | Guard, Close and release | Guard, Close and release | Run after masked recovery finishes |
| sleep | InvalidState | No-op, retain lease | Close to IDLE | Close to IDLE | Drain then Close to IDLE | Close to IDLE | Close to IDLE | Close to IDLE | Close to IDLE | Run after masked recovery finishes |
| receive | InvalidState | Resolve, arm LOW | Resolve renewal or quiet retune | Busy | Resolve response renewal or Busy | Busy | Busy | Busy | Busy | Run after masked recovery finishes |
| transmit, energy_scan, cca | InvalidState | Resolve, arm the admitted phase at its table 1 scene: C or T MIDDLE, B LOW (IDLE with no producer), M LOW | Resolve quiet handoff, then arm the admitted phase at its table 1 scene, as in I | Busy | Busy | Busy | Busy | Busy | Busy | Run after masked recovery finishes |
| rssi | InvalidState | InvalidState | Resolve; require live settled RX sample | Resolve; require live settled RX sample | Busy | InvalidState | InvalidState | InvalidState | InvalidState | Run after masked recovery finishes |
| poll, set_notify, settings, source-match calls, blocking wrappers | Base D rules | Resolve | Resolve | Resolve | Resolve | Resolve | Resolve | Resolve | Resolve | Run after masked recovery finishes |
| Port coex diagnostic snapshot | Read retained totals | Read totals | Read totals | Read totals | Read totals | Read totals | Read totals | Read totals | Read totals | Run after masked recovery finishes |
| BLE controller start or stop, or task-owned shared reset | Use stored isolation proof, including Deinit. Wait for RF release after verified local recovery. Panic on unverified retirement | Verify quiet park; preserve idle-RX request separately from policy | Settle RX; retain window, deferred Receive and surviving ordinary intent | Settle RX/ACK; cancel pending TX and retain ordinary intent | Drain owed ACK; preserve earned RX and surviving intent | Settle CCA→TX, retaining any earned Pending window | Settle TX, retaining any earned Pending window | Settle match or no_ack; record an eligible Pending window | Settle the last piece's or the CCA's sample, or Aborted; retire a scan hold; retain surviving RX intent | Finish and verify K by its deadline (entry + `k_budget_us`, at most the park cutoff), then use successor cell |

The base `Radio.ieee802154_radio`, observation group and `fault_pending` stay
observation-only. `set_deliver_bad_fcs` remains unsupported. `receive_at` and timed
`transmit` require `ieee802154_enhanced`, ReleaseSmall, 160 MHz and one partner, and no first-fault
record unless the image is a launch bench. Proposals 6, 7 and 12 in [ESP OpenThread](esp-openthread.md)
give the Q and Rw cells of this table's shared-reset row and the association pause's. All settings
continue to publish for the next eligible arm. Deinit preserves the base backlog and
quarantine checks before committing the permit. Port diagnostics never drain results or touch
an off MAC. Serialize port lifecycle and interface calls on the same task. A callback only
schedules work, including any release deferred after fault isolation.
K never yields to foreground and has no public entry. The K column means retry
the entry against the settled successor phase, with its normal callback guard.
Cold Wi-Fi init takes the shared transition and uses the same phase row if its
audited footprint requires a park. Serialize portable mutating calls against the
transition, returning Busy for conflicting typed calls before touching hardware.
Keep observation, result drain and notification semantics, with no hardware
settlement or producer rearm in park. Serialize void mutations on the owning
task and defer their hardware application to the next eligible arm. Reconcile
capacity and pending wake when the launch guard reopens.

### 5. Timing budget

If W reaches the terminal compare without a peer ACK or a terminal abort, bounded STOP
settles one final snapshot before reporting no-ACK or retrying. This follows the
software peer timeout in ESP-IDF v6.1.1 `esp_ieee802154_dev.c`. A failed STOP still
faults. The console reports process, events, RX and TX state, PTI, ACK timeout,
and the RX ACK coex abort counter delta from command launch. The MAC starts
ACK reception before TX_DONE is serviced, so software captures the counter
before each ACK-bearing TX or chained CCA/TX command and tags it with the arm.
On a settlement fault, the console also retains the phase, close reason,
settlement mode, matched arm, event bits and RX/TX status before RESET or
isolation. This distinguishes a live loss from a reason observed after STOP.
ESP-IDF v6.1.1 `esp_ieee802154_dev.c:isr_handle_tx_abort` treats a qualified peer
coex break as an invalid ACK and a sender TX coex break as coexistence
failure. The peer counter alone cannot prove which abort a STOP replaced.

Use [base timing and watchdog budgets](esp-ieee802154.md#5-timing-budget) without extending
air deadlines. Charge coex cost to the applicable original budget. Measure the combined
image under competing load before admitting it.

| Quantity | Value or bound | Source | Used in |
| --- | --- | --- | --- |
| Grant latency, blackout and inter-protocol service | No software wait for a grant and no assumption of a minimum airtime share for 802.15.4 | IDF `coexist.rst`, Coexistence Policy | RX stays opportunistic. Keep original backoff, response and terminal deadlines |
| PTI and K cost including cache-off | The pinned hook leaves its poll when elapsed integer microseconds exceed 3. Account for start-to-first-sample cost, quantization up to the fourth clock tick, one full poll/read overshoot, and STOP, PTI restore and fresh retirement. GAP-iram and GAP-recovery qualify the bound. `k_budget_us` covers the longest recorded K, from the admission clock read to the return of the retirement check, with a stated margin and one SYSTIMER read, rounded up to 8 µs. The masked charge to other interrupt entries is the pre-admission segment plus `k_budget_us` | Pinned `coexist_hw.o:hal_ieee802154_coex_break_notify`, C6 TRM SYSTIMER chapter, base table 5 and the register bench K record in [Evidence](#evidence) | Admission against the STOP/park cutoff only. K's masked time counts in other interrupts' entry latency. Preprogram ACK PTI before RX |
| Listening RX break | Service the reason 7 interrupt, hold RX for `rx_hold_us` (1 ms) on the terminal compare, then restart eligible RX at LOW | C6 `RX_ABORT_INTR_CTRL`, portable RX grant-loss behavior and the bounds in [RX break hold timing budget](#hold-timing-budget) | Preserve RX progress when the grant returns. The hold limits break service to one interrupt per hold while Wi-Fi or BLE keeps the RF |
| Grant-lost RX, ACK or TX close | Require base process-status retirement and post-ACK STOP bound | Base STOP settlement and Terminal watchdog rows, IDF LL abort enums | Resolve classified abort before watchdog. Keep original DMA pin and fault if retirement cannot be proved |
| RX/TX/ACK bounds, chained CCA, ED and ramp | Requalify base Immediate ACK and Pending, Peer ACK RX readiness, both sender ACK waits, CSMA and CCA, standalone occupancy, Ramp and rearm and every terminal watchdog row on each coexistence set | Base table 5, IEEE clauses cited there | Include PTI and ISR latency in launch, settle, rearm and retirement qualification |
| Live park settlement | At most 14,768 µs from entry to verified isolation. Drain any owed ACK under its original watchdog (up to 4,768 µs). STOP has up to 10 ms from its own start, subject to the existing quiet commitment bound and the settlement ceiling. A park that ends `Busy` with a producer still retiring adds that producer's own STOP budget | Base ACK watchdog and Synchronous STOP rows | Preserve earned evidence and refuse or fault per the original air and STOP deadlines |
| Parked reset, restore and eligible RX rearm | A 10 ms SYSTIMER budget starts after verified live settlement. A cold reset starts it at the reset window and rebinds it after cold setup. An incumbent BLE restart with a live parked MAC in a Wi-Fi + BLE image uses the configured `ParkBudget.triple_restart` policy. A separate backstop, `park_backstop_us`, starts at the same instant | The budget is port policy: record measured intervals and the characterization used to select the restart policy in the bench evidence. No C6 TRM section, IDF source or pinned blob ABI cited here imposes a deadline between the BTBB pulse and its restore. The backstop's bounds are in [Parked reset cutoff overrun](#parked-reset-cutoff-overrun) | The budget is a qualification limit shared across all reset edges, vendor operations, restore readbacks, MAC rearm and BLE publication, in wall time including higher-priority service and blocking waits. A sample past it, before or after the pulse, records the lateness and the transaction continues. The bench fails qualification on any recorded lateness. Locks, waits, drains and joins on the lifecycle task are bounded by the backstop, and a sample or wait past it panics with the step named. The shared-reset bench checks the SYSTIMER sample accepted by the HAL before releasing deferred notification |
| Public temperature HAL hold of the PHY mutex | Configuration (register writes and one analog I²C range write) or one register read. The 10 ms TSENS settle wait runs with the mutex released and the CPU yielded to the scheduler | C6 TRM v1.2 §39.3.3 settle after XPD_WAIT, `temperature/esp32_c6.zig:settle_us`, `temperature/settle_gate.zig` | The shared timer worker runs above every application task and takes the PHY mutex for each tracking pass (`osi.zig:phy.track`), so a reader holding it across the settle would block every radio timer queued behind that pass. The settle sleeps through the scheduler as the canonical task-context wait. IDF's sensor driver takes no PHY lock across its settle (`esp_driver_tsens/src/temperature_sensor.c:temperature_sensor_enable`) |
| Public USB Serial/JTAG detach (`reconnect`, `Disconnect.begin` through `finish`) | Up to 3 ms SOF sampling, a 10 ms detach hold and up to `bus_reset_timeout` (1 s by default) waiting for the host's bus reset. `Disconnect` and `reconnect` with holding enabled run these waits with interrupts masked. At hold size zero `reconnect` runs them at the caller's interrupt level | `usb_serial_jtag.zig:Disconnect.begin`, `reconnect`, `RadioError`; [USB Serial/JTAG logger](usb_serial_jtag_logger.md) | A masked detach stalls every radio interrupt for its whole duration, far beyond the radio masked-interval allowance ([USB Serial/JTAG logger](usb_serial_jtag_logger.md#masked-interval-budget)). Both entries return `RadioActive` while `analog.sleep_blocked()` holds, as sleep entry does. That check holds from radio initialization through the final release of the common arbiter reference. A masked detach checks under the same mask as its waits, so no radio lifecycle starts before it returns. A zero-hold `reconnect` checks once on entry and then waits at the caller's interrupt level. A radio lifecycle that another task starts during those waits is delayed as by any busy task at the caller's priority, which reaches a parked backstop only if `bus_reset_timeout` does |
| Controller disable and masked PHY recovery | Require the blob's protocol-busy check to report idle, no current or queued scheduler entry, and the pinned PHY recovery selector clear. Check before HCI closure and again after draining admitted work and parking ZB. The vendor call retains IDF's potentially unbounded masked recovery poll if the hardware state changes after admission. A clock sample after return records any lateness, and one past the backstop panics. Neither can interrupt the vendor poll | Pinned `r_ble_ll_is_controller_busy`, `r_ble_lll_sched_get_cur_entry`, `r_ble_lll_sched_get_first_item` and `r_ble_phy_disable` | Score the inclusive `r_ble_controller_disable` wall time, which bounds every PHY disable invocation it contains, in `bench_coex_shared_reset`. Report minimum and maximum SYSTIMER ticks and sample count over the run. An incomplete run fails qualification |
| Shared worker service | Preserve the base PHY tracking period and above-application priority. An arm wakes the worker only when due or ahead of its committed tick. The worker never walks all registrations under an interrupt guard. Masked time per timer operation is constant; the bench evidence records its maximum. | Base PHY tracking section, `timer.zig:prioritize_phy_worker`, and IDF v6.1.1 `esp_timer.c:394–419`, `:579–582` | Bound coex-timer and PHY refresh delay without starving Wi-Fi or BLE workers |
| Last-modem frequency-hop retirement | Poll readiness bit 8 at `0x600a00cc` or until the unsigned counter delta at `0x600ad000` exceeds 1000 ticks. The timeout path calls ROM `freq_module_resetn`. An independent 80,000 CPU-cycle limit caps the poll if the modem counter stalls. If retirement cannot be verified afterwards, panic before dropping the PHY clocks | Pinned `phy_api.o:phy_wait_freq_hw_hop_done` and `phy_hw_freq.o:phy_wait_freq_set_busy` | Verify frequency-hop retirement before dropping last-modem clocks |
| Counter observation | GAP-count. Read the C6 per-source hardware counters before reset or clock removal and at diagnostic observation boundaries | IDF LL counter getters and C6 `soc/ieee802154_reg.h` COEX counter and clear fields | Fold positive differences within a MAC generation. Harvest and clear saturated counters through ERROR_CNT_CLEAR. Rebase after reset and retain sampled totals across Disable/Enable |
| Bench echo break evidence | Capture from the request terminal through the inclusive response cutoff. At most two windows overlap under the bench offer schedules | MAC snapshot service time and qualification offer budgets | Record eligible breaks before W1C. Preserve a sequence bit across foreground delays |
| Wi-Fi bench ARP/UDP probe admission | Use the original absolute cutoff for immediate probes and for probes waiting on ARP. Sample the clock with interrupts masked on the IRAM entry path to `esp_wifi_internal_tx`. Refuse admission within 32 µs of the cutoff to cover the final SYSTIMER sample, comparison and call. Restore interrupts at the vendor's global-lock callback. | Pinned C6 `ieee80211_output_do` | Expiry prevents vendor admission. Record each retired offer by run and sequence, including ARP expiry, vendor timeout, and link shutdown, so both ordinary qualification and shared-reset scoring can explain local loss. The pinned blob owns subsequent buffering, scheduling and retries and has no deferred cutoff. |
| Bench loss and latency acceptance | Apply the protocol-derived limits under Qualification inputs and scoring | Link protocol and vendor timing rules, plus the bench observation window | Require progress in the applicable observation windows and a cause for every loss with the same traffic and peer configuration. The exception is a Wi-Fi UDP echo lost without a recorded cause in a qualification self-test: the attempt reports it and fails only on ten such losses in a row, and the session fails only if coexistence loses clearly more Wi-Fi echoes than its interleaved Wi-Fi-only control under [Wi-Fi echo loss against a Wi-Fi-only control](#wi-fi-echo-loss-against-a-wi-fi-only-control). The shared-reset bench allows no unexplained loss |

Keep base SFD service-time semantics. A grant or abort has no new timestamp exposed.
Never infer over-the-air order from ISR arrival order. Preserve the base timer ranges,
MAC and public clock contracts and reservation sizes. Recheck queue and copy budgets with
coex activity using the same tests and no new per-loss FIFO allocation.

Before K, check that `k_budget_us` fits before the handoff's synchronous STOP
cutoff, which is already the earlier of 10 ms and the park cutoff. These are K's
only hard limits, in service and in Close. The settled attempt's terminal guard
has no live producer and does not bound K. A live response window or backoff slot
is soft: its due service runs after K, at most `k_budget_us` late. Include
blocking of other MAC, Wi-Fi and BLE interrupts in their measured entry latency.
Never start a fresh STOP budget for the hook. If `k_budget_us` does not fit, or
the verified runtime crosses K's deadline, settle the old result and fault. Count
skipped and failed recovery apart. No successor can launch on an unverified radio.

Budget the reset window before parking. Use absolute SYSTIMER instants for
the budget and the backstop of the handoff and restore, with no fresh
budget or backstop for repeated pulses or rollback. Cold BLE setup with no
live 802.15.4 producer enables and calibrates the PHY before starting the
reset window. With the ZB clocks readable, require an unrouted, idle MAC
with no latched events before masking its event enables. Read back the mask
and recheck the retirement proof before authorizing the reset. A live park
preserves its latches and uses the existing retirement proof. Sample the
parked clock at verified isolation. A live incumbent keeps this budget and
backstop through restore and final-reference timer worker retirement. Hold
pending client notifications from park entry until the final restore check
or fault isolation, including through an overrun. Queued results retain
their normal order. Sample the clock after temporary clock acquisition and
after acquiring the PHY and BTBB locks, before the next operation. All
opaque blob work in the window must have an audited bound, including
scheduling delay. Keep the mask short except for the already bounded
executor paths. A sample past the budget, before or after the pulse,
records the lateness and the transaction continues: before the pulse,
refusing would unpark and retry at the cost of a second interruption, and
after it, restore is mandatory. A sample or wait past the backstop panics
with the step named, before or after the pulse, except a radio init lock
that times out before the pulse, which unparks and returns `Timeout`. This
bounds interruption by qualification and stops the chip on a hang. Retire a
Pending window that expires while parked and promote its deferred Receive
under the ordinary expiry rule.
If settlement, STOP, or rearm fails, verify producer isolation and retirement
before delivering the fault notification. An unverified MAC stays quarantined
with its DMA pinned. Gate the MAC producer and read back the fallback gates.
Once sealed, subsequent cleanup neither reopens the ZB clocks nor retries
retirement. A cold cutoff read failure before reset-clock acquisition drops
the provisional common reference and finishes admission using the verified
retirement result.

### 6. Spec rules

All base wire rule rows apply. The following rows protect rules touched by coex.
Host test names identify cases to add to the portable reducer and executor fixtures.

| Clause | Rule | Host test |
| --- | --- | --- |
| IEEE §§7.2.1.1.4, 7.5.6.2, 7.5.6.4 | RX loss before owned END earns no ACK. ACK loss on a validated owned frame clears ACK and Pending credit without dropping the frame | `coex/data_end_and_own_ack_loss` |
| IEEE §§7.2.2.3, 7.5.6.4 | Preserve matching rules and original ACK window. Grant break cannot validate a co-latched matching buffer | `coex/peer_loss_and_ack_precedence` |
| IEEE §§7.3.4, 7.5.6.3 | Open a response receive window only on a verified matching Pending ACK. RX grant loss leaves the admitted window's cutoff unchanged | `coex/pending_and_window_loss` |
| IEEE §§7.4.1–7.4.2, 7.5.1.4, 7.5.6.4.3 | TX grant break is a failed transmission. CCA_BUSY still charges the existing assessment and only a failed peer ACK wait can consume a frame retry | `coex/cca_tx_break_and_retry` |
| IEEE §§6.8.3.4, 6.9.7, 6.9.9 | Rejected ED or CCA cannot return a sample or clear channel. An energy scan reports only the pieces that completed. RSSI requires a settled current arm and must not return a sample from a different modem or retired arm | `coex/measurement_reject_and_rssi` |
| IEEE §§7.2.2.3, 7.5.6.2–7.5.6.4 | Drain the ACK owed at park under its original deadline. Preserve verified ACK outcomes across reset and retain an earned Pending window on its original cutoff. Promote deferred Receive on expiry | `coex/shared_reset_ack_ownership` |

### RX break hold

Status: implemented. The maintainer adopted this rule in place of the
immediate restart, together with the
[connect pause in every Wi-Fi image](#connect-pause-in-every-wi-fi-image).
On the bench, with the hold and 802.15.4 listening through association,
association mostly ran to its retry limit in the triple image and failed
on every rejoin in the Wi-Fi pair (see [Evidence](#evidence)). Why the
hold has that effect is an open question.

The hold overrides three base TIMER1 rules for the `rx_hold` role only:
TIMER1 serves the current terminal wait or synchronous STOP, TIMER1
remains off in enabled idle and quiet RX, and the R and B cells of the
base TIMER1 terminal deadline row. Tables 2 and 3 above name the same
override.

**Problem.** While Wi-Fi or BLE holds the RF, the arbiter breaks a LOW
data RX arm soon after it starts. The former rule restarted at once, so
each restart requested the RF again and drew the next break. The break
rate was then bounded only by break service time and restart latency.
Bench diagnostics on the C6 recorded break service taking a large share
of the CPU while Wi-Fi was active under that immediate restart.

Masking reason 7, as ESP-IDF does, does not work on this RX path. The
MAC stays deaf after an unserviced break (see above). If the break follows
an SFD, the owned-RX terminal watchdog then finds no terminal and faults
the arm. A bench diagnostic with reason 7 masked recorded that fault
(`site=terminal_watchdog phase=R role=rx`).

**Rule.** Keep reason 7 enabled and keep its row's settlement. After a
live reason 7 break of the current data RX arm in R or B, Resolve retires
the arm and consumes the evidence. Where the former rule issued
RX_START, Resolve instead arms the terminal compare (TIMER1) with
role `rx_hold` for `rx_hold_us`, measured from a clock sample taken at
the end of break service, after the arm's retirement and evidence
consumption. At that compare, Resolve restarts RX at LOW for the
request, response or idle intent eligible at that moment, under the
original deadlines. The hold leaves the request policy, response cutoff,
backoff slot and every other deadline unchanged.

No hold follows evidence that does not come from a live break of the
current arm. This covers stale or retired-arm evidence, reason 7 in A, C,
T, W, M or K (their cells are unchanged) and breaks found in the final
STOP snapshot of Close. If no RX intent survives the retirement, the
phase goes to I with no hold. If the backoff slot is already due where the
hold would start, or where an owed restart would listen, the CCA launches at
once instead ([base driver](esp-ieee802154.md)). It drops the hold like any
other producer.

The hold belongs to the break, not to the operation around it. It also
applies when the break ends a TX: a frame owns the B arm, the backoff is
exhausted behind it, and a live reason 7 break ends that frame. No
producer has used the radio since the break, so an immediate RX_START
would draw the next one like any other. Resolve publishes the TX terminal
first, which can set idle RX on the TX channel (`receive_after`,
[ESP OpenThread](esp-openthread.md) proposal 15), and then holds for the
RX intent that is left, in R. The terminal does not wait for the hold. A
queued timed TX that ends without a launch leaves a running or owed hold
as it is.

A producer that ends by itself is the other case. Its admission, backoff
slot or launch stage retired the earlier hold, it then used the radio, and
no RX arm has broken since. Its continuation starts RX with no hold.

PTI is IDLE through the hold under the existing R and B rule for an
unarmed MAC. With no 802.15.4 request, the arbiter has nothing to break.
ACK MIDDLE stays preprogrammed. The restart writes LOW before RX_START,
as for any arm.

`rx_hold_us` is a port constant, not a client option. The timing budget
below gives its bounds.

**Cost.** A break takes two interrupts, the break service and the restart
at the compare. The service retires the arm through the ordinary verified
STOP, which with its second sample and settlement is about half of its
time. The MAC does not retire by itself: without a STOP, `TXRX_STATUS`
still shows it busy long after the service would have ended. The remaining
savings are small and lie in the STOP and event-enable paths that every
operation uses, so the break keeps the general path.
[Interrupt load](#interrupt-load-beside-wi-fi) describes the measurement.

#### Hold phases

The hold is a sub-state of R and B. It adds no public phase.

| Phase | Hardware doing | Entered by | Left by | Transition owner |
| --- | --- | --- | --- | --- |
| R, holding | MAC quiet, TX/RX PTI IDLE, TIMER1 armed with `rx_hold`. A response window's TIMER0 cutoff stays armed | Live reason 7 break of the current R arm, or of a B arm whose exhausted backoff ends the TX in the same service, with RX intent surviving | Hold compare (restart at LOW), admitted TX, CCA or ED, Close, park, fault, or response expiry leaving no RX intent | Resolve |
| B, holding | MAC quiet, TX/RX PTI IDLE, TIMER1 armed with `rx_hold`, TIMER0 backoff slot armed | Live reason 7 break of the B listening arm, unless the backoff is exhausted | Hold compare (restart at LOW under the backoff deadline, or the CCA of a slot already due), slot assessment, Close, park or fault | Resolve |

#### Hold ownership

| Field or resource | Written by | Read by | Guard |
| --- | --- | --- | --- |
| Hold record: break evidence pending a hold, a restart owed by a consumed compare, and the TIMER1 `rx_hold` role | Resolve only | Resolve | Executor mask, as for the other MAC timer roles. FG reaches the hold only through Resolve entries. The compare carries the timer generation it was armed with, so a stale compare is discarded |
| RX intent during a hold (request, response window, idle policy, channel and settings) | FG through the base entries. Resolve for expiry promotion | Resolve at restart | Base ownership. Changes publish for the restart and never start RX early |

#### Hold events

Rows apply only while a hold is armed. All other events keep the rows
above. When one snapshot holds the hold compare with a TIMER0 compare,
settle TIMER0 first: response expiry and promotion in R, or the slot
assessment in B. Then apply the hold compare to the settled result, which
is stale if the TIMER0 row retired the hold.

| Event | R, holding | B, holding | Cleared |
| --- | --- | --- | --- |
| TIMER1 compare, role `rx_hold`, matching generation | Restart RX at LOW for the eligible request, response or idle intent, retuning first if the channel changed | Restart at LOW under the existing backoff deadline, or launch the CCA if its slot is already due | Stop and clear the compare before RX_START (base rule) |
| TIMER1 compare with a stale generation | Stale | Stale | Clear and discard |
| TIMER0 response cutoff | Apply base expiry and promotion. Keep the hold if RX intent survives. Otherwise retire the hold and enter I | Not applicable | Base |
| TIMER0 backoff slot | Not applicable | Retire the hold, then run the base slot assessment. That producer arms its own terminal role. When it ends by itself, also with a TX terminal, its continuation listens again with no new hold. If a frame owns the arm at the slot instead, no producer starts, and a live reason 7 break that ends the frame owes a new hold: in B while the backoff has a slot left, in R after the terminal of an exhausted one | Stop and clear the hold compare before the assessment arms TIMER1 |
| RX, ACK or ED latch, or reason 7 | Stale under the base retired-arm rule. An unexplained live latch faults | Same | Base |
| Retirement of another TIMER1 role | Never touches `rx_hold`. Code that retires a producer's terminal wait checks the role first | Same | None |
| Hold compare latched at FG handoff (transmit, energy_scan, cca, receive, settings or Close while the compare is pending) | Settle any TIMER0 compare first as above. A producer admission or Close retires the hold and discards the latched compare as stale. A receive or settings call publishes its intent, then the compare restarts RX with it | Close retires the hold and discards the compare. Other calls return Busy or publish as in the entry table, and the compare then restarts RX | Consume the compare once under the executor mask before the handoff completes |
| Fault | Base fault. The hold retires with the other timer roles | Same | Base |
| Shared reset park, or Sleep from the association pause | Park and Sleep discard timer identity with the hold. Restore or resume arms fresh RX under the park and pause rules | Same | Base |

#### Hold entry points

| Call | R, holding | B, holding |
| --- | --- | --- |
| receive | Resolve renewal. The restart applies it. No RX_START before the compare | Busy (base) |
| transmit, energy_scan, cca | Resolve quiet handoff. Retire the hold, then, if admitted, arm the admitted phase at its table 1 scene: C or T MIDDLE, B LOW (IDLE with no producer), M LOW. When that producer ends by itself, its continuation listens again with no new hold. A B arm that breaks later owes one as any arm does, also at the terminal of an exhausted backoff | Busy (base) |
| sleep, disable, Radio.deinit | Close. Retire the hold with no restart and apply IDLE | Same |
| rssi | Base result for a missing live settled RX sample | Same |
| settings, `set_rx_on_when_idle` | Publish for the restart. If idle RX turns off with no explicit request, retire the hold and enter I | Publish for the restart |
| poll, set_notify, source-match calls, blocking wrappers, observations, port diagnostic snapshot | The R cell of table 4. Never restarts RX early. Source-match changes publish for the restart | The B cell of table 4, with the same rule |
| Radio.init | Guard, then Busy (table 4) | Same |
| enable | Guard, Resolve: idempotent on an enabled MAC. The hold stays armed | Same |
| BLE controller start or stop, or task-owned shared reset | The R cell of table 4. Park discards the hold with the arm's timer identity. Restore arms fresh RX for the retained intent | The B cell of table 4, with the same rule |

Every call not listed uses its R or B cell of table 4.

#### Hold timing budget

| Quantity | Value or bound | Source | Used in |
| --- | --- | --- | --- |
| `rx_hold_us` | 1000 µs, a port constant | Port policy, inside the bounds below | Programmed on TIMER1 from the clock sample at the end of break service |
| Break rate during a run of breaks | At most one per `rx_hold_us` + `t_svc`, where `t_svc` is the break interrupt service up to the hold's clock sample plus the restart service at the compare. The hold starts after break service, so neither service overlaps it | This design | Replaces the former immediate-restart rate, bounded only by service and restart latency |
| CPU share of break service | At most `t_svc` / (`rx_hold_us` + `t_svc`). On the C6 at 160 MHz `t_svc` is about 140 µs. Breaks come only in the part of the period in which Wi-Fi has the RF, so a listening receiver costs about 6 % of the CPU, with Wi-Fi traffic or without, and a few percent of the UDP echo rate that the measurement gets through Wi-Fi | This design, measured as in [Interrupt load](#interrupt-load-beside-wi-fi) | Wi-Fi, BLE and application service keep their existing per-link and bench-task gap criteria under that load |
| Retrying sender's minimum attempt spacing | 1664 µs = 480 µs shortest ACK-requesting PPDU (6-octet SHR and PHR plus a 9-octet addressed MPDU, at 32 µs per octet) + 864 µs `macAckWaitDuration` (54 symbols) + 128 µs CCA (8 symbols) + 192 µs `aTurnaroundTime` (12 symbols), with a zero initial backoff | IEEE Std 802.15.4-2020 O-QPSK 2450 MHz PHY timing, `macAckWaitDuration`, `aTurnaroundTime` and the unslotted CSMA-CA and retransmission rules | The deaf interval from the break to RX ready again (`rx_hold_us` + `t_svc` + the base RX ramp and rearm time) stays below this spacing, so it covers at most one attempt start from a given sender. Each break costs that sender at most one attempt in the hold, plus the one the break itself cut |
| Arbiter phases | With BLE stopped, the scheme cited in [Qualification inputs and scoring](#qualification-inputs-and-scoring) has a 102.4 ms period with a 51.2 ms Wi-Fi slot, far longer than a hold. With BLE running, a refusal window of similar length was measured ([fair time-sharing](#fair-time-sharing-with-a-connected-station)) | Pinned C6 `libcoexist.a`; bench measurement | A hold delays listening after the RF returns by at most `rx_hold_us`. Through a long Wi-Fi phase, breaks recur at most once per hold. Frames inside the slot are not heard ([fair time-sharing](#fair-time-sharing-with-a-connected-station)) |

#### Hold spec rules

| Clause | Rule | Host test |
| --- | --- | --- |
| IEEE 802.15.4-2020 `macAckWaitDuration`, CSMA-CA and retransmission rules | The deaf interval of a hold (hold, service, RX ramp and rearm) is shorter than a retrying sender's minimum attempt spacing | `coex/rx_break_hold_bounds` |
| IEEE §§7.3.4, 7.5.6.3 | A hold leaves the response cutoff unchanged. Expiry during a hold follows base expiry and promotion | `coex/rx_break_hold_window_expiry` |
| IEEE unslotted CSMA-CA backoff | A hold leaves the backoff slot unchanged. When one snapshot holds the hold compare and the slot, the slot assessment runs first and retires the hold | `coex/rx_break_hold_backoff` |
| `IEEE802154_Radio.zig`, `TxRequest.receive_after`; one TX terminal | A break that ends the frame behind which a backoff was exhausted publishes the terminal at once and starts idle RX on the TX channel at the hold's compare, not before. With no RX intent left the phase is I, with no hold. A reason 7 break in A before the terminal owes no hold | `coex/rx_break_hold_receive_after` |
| Portable receive contract | A hold restarts the latest eligible intent. Admitted producers, the backoff slot, Close, park and fault retire it. Retiring another role never retires it. A stale compare is discarded | `coex/rx_break_hold_restart_and_retire` |
| C6 RX path deafness | Reason 7 stays enabled in every R and B arm, including the arm a hold restarts | `coex/rx_break_reason7_enabled` |

### Refused scan pieces

Status: implemented with host tests, and measured beside a connected Wi-Fi station. The BLE pair remains
to be measured.

An energy scan runs as short detections
([Energy scans in pieces](esp-ieee802154.md#energy-scans-in-pieces)), and each one is a new request to the
arbiter at LOW.

**Problem.** RX_ABORT reason 26 (ED_COEX_REJECT) reports that the arbiter refused a detection. With a connected
station the Wi-Fi slot takes 51.2 ms of each 102.4 ms, so a scan longer than the slot always has
pieces inside one. If one refusal ended a scan, every such scan would fail.

**Rule.** After a refusal Resolve retires the piece, drops its level and holds for `scan_hold_us`, 1 ms
from a clock sample at the end of the service, on TIMER1 with role `scan_hold`. At the compare it starts the
next piece. The scan's end time does not move. If less than 1274 µs (the hold, 146 µs and the
shortest piece of 128 µs) are left at a refusal, the scan ends at once.

If ED_PROC still reads active at the refusal, a STOP retires the piece first. It does not end the scan,
and the hold starts after it is verified
([between pieces](esp-ieee802154.md#pieces-states-and-ownership)).

| Pieces | Terminal |
| --- | --- |
| At least one completed | `energy_scan_done` with the highest level of those that completed |
| None completed | `energy_scan_failed` with Aborted |

So a level is a lower bound, for the part of the time that 802.15.4 had the RF. That is what
time-sharing already means for reception: frames inside the slot are not heard
([fair time-sharing](#fair-time-sharing-with-a-connected-station)). Aborted without a sample is what
`IEEE802154_Radio.zig` asks for ("Slot starvation reports `energy_scan_failed` with `Aborted`"). The
portable event does not say how much was measured, and gets no field for it, because no consumer has a
place for it: OpenThread's `otPlatRadioEnergyScanDone` and Zigbee's `ezb_plat_radio_energy_detect_done`
each take one level. The coexistence loss count of the port's diagnostic snapshot counts every refused
piece, and is the only place where a client can see it.

The end time is the first start + 146 µs + the duration, so at a refusal the duration + 146 µs, less
the time since the first start, is left. A second try therefore needs a duration of at least 1128 µs
(1274 − 146) plus the time that the refusal took to arrive and be served. A scan of up to 1120 µs
(70 symbols) never gets one and ends as Aborted at its first refusal. Standalone CCA is not a scan and
stays Aborted too.

**Prior art.** ESP-IDF v6.1.1 (`esp_ieee802154_dev.c:isr_handle_rx_abort`) fails the ED at ED_ABORT and at
ED_COEX_REJECT, with no second try. The [RX break hold](#rx-break-hold) paces a restart that the
arbiter would refuse again, for the same reason and with the same length. The nRF driver admits each
ED sample by itself ([Nordic BLE and 802.15.4](nrf-ble-ieee802154-coex.md)) and extends the scan until it has
all its samples; here the end time is fixed, because the caller's channel time is.

Rejected: ending the scan at its first refusal (above); trying again at once, which requests the RF
as often as the service allows during a whole Wi-Fi slot; raising the scan to MIDDLE, which would take
RF from Wi-Fi for a measurement that can wait.

**Ownership and events.** `scan_hold` is a second TIMER1 role that is not a terminal wait. Resolve arms
and retires it under the mask, with its own timer generation, and it can only exist in M. Every place
that exempts `rx_hold` from the rules of a terminal wait exempts `scan_hold` too: `finish_wait`, which
retires a producer's wait, the retirement of a producer after its STOP, and the due compare in a
settlement, which would otherwise fault as `terminal_watchdog`.

| Event while holding | Action |
| --- | --- |
| Compare, matching generation | Write LOW and start the next piece, or end the scan if less than 146 + 128 µs are left |
| Compare, stale generation | Clear and discard |
| ED latch or abort of the refused piece | Stale. Clear and discard. The state decides this, not the arm ID, which stays the refused piece's until the next start |
| Sleep, Disable, Deinit, park | No producer is active, so there is no STOP and no final snapshot. The call itself retires the hold, applies IDLE and publishes the scan's Aborted |
| Refused park | Keep the hold, or start the piece if its compare has passed. A refusal that the park itself settled has left the scan Owed with no hold, and the resume starts the piece |
| Fault | Base fault. The hold retires with the other timer roles |
| Foreground calls | The M cell of table 4 |

PTI is IDLE through the hold, as in an RX break hold, and LOW is written before each ED_START. The
executor writes IDLE for a stopped MAC in I, R and B; it does so in M only while Holding, never while a
piece runs or a CCA is live.

A refusal that Close or park settles follows the rule above. With less than 1274 µs left it ends the
scan, with the terminal of the table. With more left the scan has not ended, and Close and a park that
succeeds publish Aborted.

**Load.** While the arbiter refuses, at most one piece starts per `scan_hold_us` + `t_svc`, where `t_svc` is
the refusal's service and the restart's at the compare. The CPU share is at most
`t_svc` / (`scan_hold_us` + `t_svc`), as for the RX break hold. One start escapes that pace: a refused
park that settled a refusal itself leaves no hold, so its resume starts a piece at once. That is at
most one piece for each refused park.

**Measurements** (GAP-scan). `selftest_ieee802154_timed_rxafter_wifi` takes them beside a connected
station with traffic. The BLE pair has no measurement yet:

- the refused pieces of a scan, the share of its time that was measured, and scans with no piece at all,
  for 7, 20, 65 and 300 ms;
- whether the arbiter can also end a running piece, and with which reason. Beside Wi-Fi it does, with
  reason 26, which takes the rule above whenever it arrives. Reason 24 (ED_ABORT) ends the scan with
  Aborted; if the arbiter reports its breaks for BLE that way, reason 24 takes the rule above in
  coexistence images;
- whether a piece can finish on time without having measured, while another radio holds the RF. Its level
  is then the noise floor, the scan can report done without a sample, and the documentation of the
  example must say so. Beside Wi-Fi nothing shows it: every scan without a refusal heard the peer;
- the scan's end. A scan with a refusal must not end before its end time − 1274 µs
  ([timing of a scan](esp-ieee802154.md#timing-of-a-scan));
- `t_svc`, and what a scan costs the Wi-Fi link, against the same traffic without a scan.

| Host test | Shows |
| --- | --- |
| `coex/scan_refused_piece_retries` | Refusals in the first, a middle and the last piece, at the start and late in a piece; the hold's length and PTI; the end time does not move; the level comes from completed pieces only. ED_PROC still active at the refusal: the STOP publishes nothing and the hold starts after it. A late ED_DONE or abort during the hold is discarded. The hold's compare never faults as a watchdog. Close, park and fault during a hold, and Close with a refusal latched: one terminal, and no STOP during a hold. A park that settles a refusal itself: if it succeeds, the scan ends as Aborted; if it is then refused, its resume starts the next piece without a hold |
| `coex/scan_all_refused_aborts` | No completed piece gives one Aborted terminal at the end; a scan of 1120 µs ends at its first refusal, and one of 1504 µs that is refused at once tries again; standalone CCA does not try again |

### Fair time-sharing with a connected station

Status: implemented. It changes the TX
scene and the 802.15.4 RX bounds of Wi-Fi intervals. The
[RX break hold](#rx-break-hold) and every other rule are unchanged.

**Problem.** Measured on hardware with the RX break hold and a connected
station, in the triple image:

- With TX_START and CCA_TX_START at LOW, as in ESP-IDF, Wi-Fi took the RF
  before the SFD of a large share of the 802.15.4 TX offers, and 154_tx
  intervals failed. With both launches at MIDDLE, only a small share of TX
  offers lost the RF before the SFD, every 154_tx interval and every Wi-Fi
  stage passed, and the Wi-Fi echo median rose but stayed far below the
  Wi-Fi latency bound.
- The arbiter refuses 802.15.4 RX at LOW in a window of more than half of
  each 102.4 ms period, in intervals with BLE running as well as with BLE
  stopped. An air observer received the peer's echoes in that window with
  a good FCS for most lost offers, and the DUT recorded a reason 7 break in
  every lost window. The steady offer period (100 ms) is close to the
  scheme's period, so the offer phase drifts slowly through the window and
  loses offers in streaks longer than the one-second service gap.
- Holds of 250 µs and 100 µs lost offers in streaks as long as the 1 ms
  hold's. That they did not shrink the window is an inference from those
  losses: no window was measured for those arms. RX at MIDDLE starved
  Wi-Fi: DHCP missed its stage deadline. Only the former immediate restart
  heard through the window, at the cost of its break storm and a Wi-Fi echo
  median several times higher.

The window is the arbiter's time division. No RX rule at LOW hears through
it without the break storm. The rules below accept the division for RX,
give TX the priority to start inside the 802.15.4 share, and score the bench
against the division.

**Rule 1: TX at MIDDLE.** Resolve writes the TX/RX scene MIDDLE before
TX_START and before CCA_TX_START (phases C and T). The scene stays through
the chained start and the autonomous peer ACK turnaround (W), as LOW did.
Data RX (R, B, response windows and hold restarts), standalone CCA and ED
(M) stay LOW. ACK stays MIDDLE. The IDLE rules, IDLE through a hold
included, are unchanged. K saves and restores the scene it finds, now
MIDDLE. The rule holds in every image that compiles the coexistence
adapter. MIDDLE is already one of the three fixed `coex.PtiScene` inputs,
and `portable_mac.zig:Executor.set_pti` already maps it to its `COEX_PTI`
word and proves it, so the scene table and its proof need no new entry.

This departs from ESP-IDF v6.1.1, whose
`esp_ieee802154_util.c:ieee802154_set_txrx_pti` selects LOW for ordinary
TX. The measurement above is the reason. A launch holds the RF for one
attempt only, at most the `mac_attempt_us` budget (initial backoff, CCA,
maximum PPDU and ACK wait, 7488 µs with the workload's zero CSMA retries).
RX at MIDDLE holds the RF for as long as the MAC listens, which is what
starved DHCP. The Wi-Fi cost of TX at MIDDLE is the median rise measured
above, with Wi-Fi echo loss still judged against the
[Wi-Fi-only control](#wi-fi-echo-loss-against-a-wi-fi-only-control).

**Rule 2: RX contract while Wi-Fi is connected.** While a Wi-Fi station is
connected, 802.15.4 RX is time-shared. With BLE stopped, the pinned C6
`libcoexist.a` connected scheme has a 102.4 ms period whose first 51.2 ms
is a Wi-Fi slot (see [Qualification inputs and scoring](#qualification-inputs-and-scoring)).
With BLE running, the port has not read the scheme's table. There the
window rests on measurement: the bench lost echoes in a window of the same
period and similar length in the intervals with BLE running (Problem
above). The ESP-IDF v6.1.1 coexistence guide describes the connected
period as TBTT-aligned. 102.4 ms is 100 TU, so the period may follow the
AP's beacon interval; the loss bound below takes that interval as an input.

A frame whose reception or own ACK overlaps the Wi-Fi slot may be lost: the
arbiter breaks the arm with reason 7 and the hold restarts it after the
slot. The MAC reports no event for a frame it never received. The portable
interface is unchanged. Pending responses and ACK rules are unchanged, and
a response that falls in the slot is lost like any other frame.

What recovers and what does not:

- A sender whose attempts at one frame span more than the slot gets an
  attempt outside it. OpenThread's default retry delay does span it in most
  cases ([OpenThread on the C6](esp-openthread.md#12-coexistence-on-the-c6)).
- MAC retransmission at the IEEE spacing alone does not. A sender's attempts
  can be as close as the 1664 µs in the
  [hold timing budget](#hold-timing-budget), so all four attempts of the
  IEEE default `macMaxFrameRetries` (3) can fall in one slot. Such a frame
  recovers only through a retry above the MAC that lands at another phase.
- Frames without an ACK request (broadcasts) get no MAC retry and recover
  only above the MAC.

This design does not own remote senders. It states the contract their
traffic meets.

Consumers of the C6 RX contract in this tree:
[OpenThread on the C6](esp-openthread.md#12-coexistence-on-the-c6) traces it.
The Zigbee stack ([#53](https://github.com/valthon/microzig/issues/53)) and
the OpenThread RCP ([#51](https://github.com/valthon/microzig/issues/51))
have no design in this tree yet, and each must trace it before it targets a
C6 with Wi-Fi. The [802.15.4 sniffer](ieee802154-sniffer.md) runs on the
nRF52840 only, so the contract does not apply to it.

**Rule 3: bench scoring of 154_rx in Wi-Fi intervals.** The rule applies
to the 154_rx link in every steady interval that the frozen lifecycle
schedule runs with the station connected and 802.15.4 enabled, with BLE
running or stopped. It replaces the BLE-stopped exception for 154_rx only.
Startup stages keep their own rules. 154_tx keeps its current bounds,
including the BLE-stopped exception. Intervals with Wi-Fi paused, and
images without Wi-Fi (the BLE pair and standalone images), keep the strict
bounds and the fixed 100 ms cadence.

The limits live in `coex_qualification.zig` beside
`ble_stopped_wifi_limits`. `wifi_timeshare_rx_limits`, which the 154_rx
scoring of these intervals selects, returns the gap and latency limits
below, and `WifiTimeshare.score_losses` checks the lost-count and run
limits. `mac_rx_limits` is unchanged: `WifiStartup.offer_period_us` derives
from `mac_rx_limits.gap_us`.

*Offer jitter.* In those intervals the DUT spaces its shared offers by
100 ms plus `U`, with `U` uniform over whole microseconds in
[0, 102 400), from a PRNG seeded from the hardware RNG at image start and
logged with the run. The jitter goes on the offer's period edge in
`coex_ieee802154.zig:run_interval` (`edge = sent + probe_period_us`), so
Wi-Fi and BLE offers follow it too, which stretches their spacing as well
(see [Open questions](#open-questions)). Because `U` spans a whole period,
each offer's phase modulo the period is uniform and independent of earlier
offers. The echo follows its offer by the peer's turnaround guard,
admission and settlement, which do not depend on `U`. So each offer is lost
with probability equal to the loss window's share of the period,
independently of the other offers. A period that differs from 102.4 ms by δ
leaves the phase density within δ / 102.4 ms of uniform. The peer's echo
turnaround keeps its fixed guard (`ieee802154_coex_peer.zig`,
`mac_turnaround_guard_us`). Jitter there over a whole period would push
echoes past the next offer at 100 ms, onto that offer's exchange. The
minimum spacing stays 100 ms, so the
`mac_rx_limits.max_us < probe_period_us` assertion, the Wi-Fi pending
table and the reset-bank wrap check still hold. The Wi-Fi-only control runs
the same jitter in the same intervals.

*Loss bound.* A frame is lost when its SFD, PPDU or own ACK overlaps the
Wi-Fi slot, or when its SFD arrives before RX is ready again after the
slot:

| Quantity | Value | Source | Used in |
| --- | --- | --- | --- |
| Scheme period | 102.4 ms (100 TU) | Pinned C6 `libcoexist.a` connected scheme with BLE stopped. The ESP-IDF coexistence guide describes the connected period as TBTT-aligned, so the AP's beacon interval is an input. The bounds assume 100 TU; the bench records the AP's interval with the run ([Open questions](#open-questions)) | Jitter span, loss window share |
| Wi-Fi slot | 51.2 ms | Pinned C6 `libcoexist.a`, BLE stopped. With BLE running, the measurement below | Loss window |
| Overlap at the slot start | 4.8 ms for any frame length: 4256 µs maximum PPDU, 192 µs `aTurnaroundTime`, 352 µs ACK PPDU. 1.28 ms for the bench echo: a 17-octet MPDU in a 736 µs PPDU | IEEE Std 802.15.4-2020 O-QPSK 2450 MHz PHY timing | Loss window |
| RX ready after the slot | `rx_hold_us` (1 ms) + `t_svc` + RX ramp | [Hold timing budget](#hold-timing-budget) | Loss window |
| Loss window `W`, model | 57.0 ms + `t_svc` + RX ramp for a maximum-length frame; 53.48 ms + `t_svc` + RX ramp for the bench echo | Sum of the rows above | Loss bound |
| Loss window, measured | About 56 ms for the bench echo, from echo phases against anchors inferred from delayed Wi-Fi echo replies. Per 10.24 ms phase bin, the loss rate averaged about 0.56 over the period, and about 1 % in the bins outside the window. The window is about 2.5 ms wider than the echo model before `t_svc` and RX ramp, which is unexplained ([Open questions](#open-questions)) | Bench, TX at MIDDLE with the 1 ms hold | Loss bound |
| Loss bound `p` | 0.6 (61.44 ms of each period) | The measured per-phase loss rate (about 0.56) with margin. If the unexplained width adds to a maximum-length frame's window too, `W` reaches about 59.5 ms + `t_svc` + RX ramp (0.58 of the period), leaving about 1.9 ms of the bound for `t_svc`, RX ramp and loss outside the window | Count and run limits |
| Offers per interval `n` | 23 | Existing one-byte sequence layout | Count and run limits |
| Lost offers | Fail at 22 or more of 23 | P(Bin(23, 0.6) ≥ 22) = 1.3 × 10⁻⁴ | Interval verdict |
| Longest loss run | Fail at 21 or more | P(longest run ≥ 21 in 23, p = 0.6) = 3.9 × 10⁻⁵ | Interval verdict |
| Poll allowance per spacing | 25 ms, `WifiStartup.poll_allowance_us` | Bench polling lateness: the loop's `pause_ms(1)` and its Wi-Fi and BLE service before the next offer is sent | Service gap |
| Service gap | 4856.248 ms = 21 × (202.4 ms + 25 ms) + 80.848 ms | (longest passing run + 1) × (longest spacing + poll allowance) + `mac_rx_limits.max_us` | `service_gap` limit |
| Echo latency | `mac_rx_limits.max_us`, unchanged | [Qualification inputs and scoring](#qualification-inputs-and-scoring) | Late outcome |

An interval passes with at most 21 lost offers, a longest loss run of at
most 20, a gap within the limit above and every delivery within the latency
bound. With at most 21 lost, at least two echoes arrive, so the progress
rule holds. At the bound, one interval fails falsely, by either limit, with
probability 1.40 × 10⁻⁴. A triple session at the stop rule's 15 pairs runs
75 such intervals (five per attempt), so it fails falsely with probability
1 − (1 − 1.40 × 10⁻⁴)⁷⁵ ≈ 0.010. The figure grows by about 7 × 10⁻⁴ for
each further pair the stop rule runs.
A failed coexistence attempt in a pair after the stopping pair still fails the
session ([script](#wi-fi-echo-loss-against-a-wi-fi-only-control)), so those
pairs add to the figure as well.
The gap limit follows from the run limit at the longest spacing with the poll
allowance, and adds no check of its own unless polling runs later than the
allowance. Each lost offer still needs its sequence-specific cause (a
reason 7 break or RX coex counter increase within its exchange window), as
before.

The `pending_response` check needs at least one Pending response per
interval. With 11 or 12 data requests per interval, a random phase loses
them all with probability up to 0.6¹¹ ≈ 3.6 × 10⁻³ at the bound. In these
intervals it is therefore checked once over the attempt's Wi-Fi intervals,
not per interval.

Host tests in `coex_qualification.zig` derive the window, bound, limits and
gap above from their sources, check `wifi_timeshare_rx_limits` beside an
unchanged `mac_rx_limits`, and check the jittered spacing range. The
recovery fixtures in `ieee802154_coex.zig` cover K's saved MIDDLE scene. No
host test launches a TX: the register bench reads MIDDLE after a TX launch
(`tx_launch_pti`) and LOW after an RX arm (`rx_arm_pti`) on the device.

### Wi-Fi association pause

Every C6 image selecting both Wi-Fi and the portable MAC compiles the
association pause, which gives the first Wi-Fi connection attempt priority
once the port's request is eligible for admission. No option removes it
([connect pause in every Wi-Fi image](#connect-pause-in-every-wi-fi-image)).
`microzig_options.hal.radio.wifi_connect_pause` chooses how much of the
connection it covers. `.shared`, the default, lets 802.15.4 listen while Wi-Fi
scans and while the station waits for the access point's key handshake
([shared connect](#shared-connect)). `.whole` holds from the connect request
until the station is connected. The text and tables from here to
[Shared connect](#shared-connect) describe `.whole`, and that section says what
`.shared` changes.
Images without both protocols compile no pause-side status inspection,
publications or signals, allocate no pause task, wake, alarm, route,
deadline slot or priority, and run no pause work.

Register `radio.wifi_connect_154_interrupt_handler` at the configured
`wifi_connect_154_interrupt` (default CPU interrupt 26). The pause owns
SYSTIMER alarm 1 and uses UNIT0, the same clock as the timer worker.

In those images, bind Wi-Fi-specific wrappers in the Wi-Fi OS-adapter
scheme status slots. Before calling the shared vendor forwarders, those
wrappers observe Wi-Fi kind 0 with bit `0x2` set in the mask as an update
to CONNECTING. They forward each original kind and mask exactly once.
The BLE scheme slots keep their existing guards and call the shared
forwarders directly. Neither the BLE slots nor the shared forwarders
inspect or publish pause state.
The pause session belongs to the installed Wi-Fi handle. The port brackets
the vendor connect handler on the Wi-Fi task. Before calling the handler,
it reads station state under the admission mask and publishes a request
when the station is idle or disconnected, with no connect pending and no
live episode. A preceding claim can still pin the MAC after its episode
ends. A fresh request can inherit that claim's quiet. If the preceding claim
has a terminal observation, the worker records it at handoff. This applies to
application reconnects through `Wifi.connect`. Blob-internal retries use
the scheme adapter.

During its internal scan the pinned blob clears kind 0 with mask `0xffff`
and sets SCAN (`0x1`). Ignore scheme clears until the episode has observed
a CONNECTING set. The first CONNECTING set supersedes the request sequence
and transfers its claim without reopening the MAC. A later clear records
the low edge. For a claim carrying a `Wifi.connect` request, including
a successor that inherits it, a clear can release only after both
`StaConnected` and the low settle interval. In the pinned
C6 ESP-IDF v6.1.1 `libnet80211.a`, `cnx_auth_done` calls
`pm_on_coex_schm_status_config(0)` at +0x204, before saving the AP channel
and posting `StaConnected` at +0x4b8. The worker can run between those
calls. An episode started solely by a scheme set can release on settled
clear without a station event.

An immediate connect error or a `StaDisconnected` event accepted by the
port ends the request and records a `connect_failed` observation for a
matching held episode. An immediate error is scoped to the original request,
even if a CONNECTING set superseded its sequence during the vendor call.
It cannot retire a newer request. Asynchronous disconnect reports belong
to the installed Wi-Fi session. `StaConnected` publishes qualification
evidence, completes the request and wakes admission to check any
recorded low edge. The absolute expiry remains armed during the request.

The scheme observer lives for the installation, including warm stop and
restart. `StaStop` ends the station episode on any station removal, even
during the initial scan. This includes changing to AP-only or null mode.
`WifiShutdown.stop` also records a stop at verified completion after driver
stop, Wi-Fi vote removal and the ioctl ownership check. Retain the first
stop observation. Both paths make a held claim due immediately regardless
of CONNECTING. Warm stop uses its existing completion check and leaves the
PP worker installed. It invalidates the current sequence for new claims
without changing vendor status. A subsequent scheme set gets a fresh
sequence. Scan and DHCP alone do not request a pause.

Only removal of the installed handle at successful Deinit or completed
rollback ends the session. Close status observation at the existing handle
removal publication. A retained handle keeps its session. If the shutdown
already observed `StaStop` or verified Stop, keep its first observation even if later teardown
fails. If removal still has a live claim with no stop observation,
record `stopped` at removal. Keep already recorded release work by session
identity until admission services it.

Each admitted connect request and each matching CONNECTING set advance the
sequence, including a set while CONNECTING is high. Publish the Wi-Fi
session, sequence and absolute microsecond timestamp at ingress under the
interrupt mask. A clear after CONNECTING has been asserted closes the
latest sequence of that session. Signal a resident, coalescing
RTOS wake. Leave the mask before vendor dispatch and preserve its calling
convention. The added ingress path performs no MAC dispatch, blocking wait
or allocation.

A dedicated coexistence admission task owns Sleep and resume. It runs in
normal task context at a reserved priority above the portable PHY worker
and vendor tasks. This lets the expiry wake preempt an ordinary timer
callback after interrupts are unmasked. The radio timer worker owns
a reserved one-shot deadline on its absolute microsecond clock. Back this
deadline with a dedicated SYSTIMER one-shot alarm and an IRQ route reserved
at build time, distinct from the RTOS tick and MAC timers. Program the
absolute microsecond target into the SYSTIMER counter domain at its native
width. Disable and clear old evidence before loading a target and deliver
an immediate wake if a post-arm clock sample finds it due. The alarm ISR
clears its latch, checks the current deadline record and signals admission
directly through the RTOS ISR wake path. This deadline lane in the timer
worker arms the expiry independently of the normal timer queue, vendor
callbacks, fairness sleep and scheduler tick quantization. The ISR can
invoke the installed wake hook for an unclaimed expiry. MAC dispatch and
RF work remain in task context. Dispatch follows the ordinary RTOS
ready-queue rules, including the cache-off retry described in the timing
budget.
Status, expiry and admission-release signals share the admission wake.
Before blocking, check the pending predicate under the same guard as wait
enrollment.

`Wifi.connect` stays non-blocking for the pause. The request becomes eligible
when the call publishes it or when the last blocking 802.15.4 client, peer
or RF transition ends, whichever is later. This includes the RF lock held
by `Wifi.start`. Until then the scan may start with 802.15.4 active, as it did
before association pause. The existing turn bounds this deferral. Its
release wakes admission without another Wi-Fi event. The first eligible
worker dispatch claims the pause under the admission mask and runs the
usual Sleep settlement. Pin the handle for the claim and permit
the admission task's ordinary MAC calls under that claim. Client and reset
entries use the same guard and can serialize with the pause as specified
below. Keep application calls on their ordinary owning task.
A healthy pause permits audited warm Wi-Fi stop. When MAC settlement
faults, end the RF pause and record outcome `fault` under the admission
mask, then retain the same handle pin in Fault cleanup. This applies to
Sleep, restore, poll, settings and IRQ settlement. All of these paths
record the fault and transfer the cleanup obligation to admission,
without running the RF cleanup defer while masked. Record the new fault
before poll can consume its queued fault event. Invalidate the pause
deadline. Never restore idle RX after the fault.

After unmasking, the admission task performs the existing verified RF
cleanup, including `rf_transition` and vote and lease release where
permitted. If base fault handling quarantines the MAC, keep its backing
resources pinned per the base quarantine rules and finish admission
ownership once that disposition is established. Publish cleanup
completion and drop the admission pin under the mask. Client lifecycle
calls and peer park can wait for this handoff outside the mask and RF
transition lock, then use their base rules. Wi-Fi stop
waits for the cleanup pin outside the mask and outside `rf_transition`.
If stop already owns that lock when the fault commits, it exits its
admitted lock scope before waiting for cleanup and before publishing
verified stop. Admission cleanup can wait for the lock with interrupts
enabled. A successful healthy Sleep or restore does not need that lock.
The faulted episode cannot claim again, and a later set cannot claim a
faulted incumbent.

Reserve the pause task, deadline slot and alarm route before publishing
status ingress. On final common release close ingress, disarm and clear
the alarm under the timer guard, and retire its route before joining the
admission task or reclaiming its storage. Clear the coalesced service
signal and wake the task to exit. Further service signals are ignored
until the next common initialization. On warm stop or Wi-Fi removal with
a surviving radio, the admission task services the stopped observation and
disarms its deadline. The common alarm route and task remain reserved.
Claim release drops the MAC pin, and completed fault cleanup wakes its
waiters before final common release can proceed.

**Sleep and restore.** Run ordinary Sleep once. It settles earned evidence
and owed ACKs, runs Close recovery as needed, and retains the healthy MAC's
RF lease, coexistence vote and queued results. A clear after claim still
lets Sleep settle before resume. Admission retains the idle policy and
active idle-RX intent where Sleep clears the request. The public Sleep
return and events keep their ordinary behavior. The pause takes no
channel or request snapshot at claim. Pending expiry may promote a
deferred Receive and update the persistent logical channel as part of
Sleep. Resume runs the existing idempotent Enable settlement, then the
ordinary idle-RX setting settlement on the MAC's logical channel by
setting `rx_on_when_idle` to true. Call the masked settlement path
directly from admission. The public wrapper's RF cleanup defer runs
outside the mask for ordinary client calls. The admission path hands
any cleanup obligation to its task after unmask. Restore only if policy and requested idle RX
were active before Sleep retired the request and the base reducer has
accepted neither client Sleep nor an idle-RX-off request. A TX with
`receive_after` that this Sleep ends other than `aborted` or by a fault counts as
that policy and request, on the TX channel ([ESP OpenThread](esp-openthread.md)
proposal 15). Use the ordinary starvation and poll continuation
if RX storage is exhausted. A canceled explicit or deferred Receive is
never rearmed. The next client Receive is a fresh request.

**Client notification.** The pause delivers only the ordinary Sleep
results and preserves the usual Receive admission and poll contracts.
A one-shot Receive follows ordinary Sleep retirement and is never
rearmed. A client that still wants it issues a fresh Receive after the
resume notification. With `ieee802154_enhanced`, a receive window
(`receive_at`) follows Sleep too: the pause's Sleep ends an open window and
keeps one that has not started, a window that falls due while the pause holds
opens no RX, and at release the continuation opens a still-due window for what
remains. A queued timed TX ends `aborted` as under client Sleep
([ESP OpenThread](esp-openthread.md) proposal 12). The timed operations follow the image and
clock requirements of proposal 6.

`Radio.coex_pause_status` exposes read-only, masked coexistence status with
admission phase, pause episode, transition timestamps and last release
outcome (`cleared`, `connect_failed`, `expired`, `stopped`, `client_retired`, `shared` or `fault`,
with its observation time and sequence). Publish status and wake through
the existing `set_notify` hook on admission closure and verified quiet.
Each release publication raises one client wake, including faults and
unclaimed expiry. Either the alarm ISR or the admission task can publish
an unclaimed expiry and wake a client while the MAC is disabled. Fault
cleanup completion publishes its own phase change. Installing or replacing
the hook wakes for any recorded status, including an outstanding hold,
a completed release or an expired episode. Wakes coalesce.
Drain the ordinary results and sample status before waiting again using
a latched client wake. Public portable state retains its ordinary MAC
meaning.

#### Pause phases

| Admission phase | MAC activity | Entry | Exit | Owner |
| --- | --- | --- | --- | --- |
| Available | Base | Startup or prior claim committed | Claim current eligible sequence or mark that sequence ineligible | Admission task |
| Entering | Base Sleep settlement with ordinary MAC deadlines | Publish claim before calling Sleep | Verified quiet or release if already due. A fault enters Fault cleanup | Admission task or masked fault settlement |
| Paused | Enabled and quiet as after Sleep | Sleep succeeds for a live claim | Settled current sequence clear (also requires `StaConnected` for an explicit connect request), connect failure or disconnect, observed expiry, station stop, verified Wi-Fi stop, Wi-Fi handle removal, client Disable/Deinit commitment or MAC fault. A sequence transfer stays Paused | Admission task, client lifecycle owner or masked fault settlement |
| Resuming | Base Enable then eligible idle RX restore, then (with `ieee802154_enhanced`) a still-due receive window | Under the mask, select the earliest matching release observation | Retire the healthy claim and reopen in the same transaction. A fault enters Fault cleanup | Admission task or masked fault settlement |
| Fault cleanup | Base fault isolation, with RF resources held until cleanup or quarantine | Masked fault commit ends restore and transfers the pin to cleanup | Admission task finishes post-unmask cleanup or establishes base quarantine, then drops the pin | Admission task |
| Expired | Base admission | Expiry won and its sequence remains current and live | Clear of this sequence, newer set, station stop or handle removal | Admission task or timer ISR for an unclaimed episode |

#### Pause ownership

| State | Writer | Reader | Guard |
| --- | --- | --- | --- |
| Installed Wi-Fi handle identity, latest set sequence and time, sequence eligibility | Wi-Fi scheme ingress, station stop, verified stop and handle removal | Admission task | Resident, under interrupt mask. Ignore status for an uninstalled handle. Stop invalidates the current sequence |
| Claimed sequence, deadline, release observations, MAC handle identity and settled idle intent | Ingress starts the clear settle interval. Connect errors and disconnects record failure. `StaStop`, verified stop and removal record stopped. Timer ISR or admission task records settled clear and expiry. Admission owns Sleep and release. Accepted client Sleep or idle-RX-off withdraws idle restore. Client Disable/Deinit takes ownership at retirement commitment | Admission and client entries | Publish under the admission mask. Latch the first observation of each trigger per installation and sequence. Discard old sequence observations on transfer. Publish a stopped or failed claim's outcome at handoff or release. Unpin at healthy release, completed fault cleanup or completed client retirement |
| Timer worker's deadline record and alarm | Arm or retire from admission through the timer worker; ISR consumes a due one-shot | Timer ISR and admission task | Use the common mask. Record session, sequence and the earliest eligible absolute target for clear settlement or expiry. A pending explicit connect request leaves only expiry eligible. Disarm and clear before reprogramming. IRQ carries no handle pointer |
| Results and status | MAC publishes results. Admission publishes ordinary pause transitions, the masked fault outcome and later cleanup completion | Client poll and status query | Existing FIFO and notify rules. Publish before each matching wake |

#### Pause events × phases

| Event | Available | Entering | Paused | Resuming | Fault cleanup | Expired | Consumption |
| --- | --- | --- | --- | --- | --- | --- | --- |
| Connect request or CONNECTING set | Publish new sequence and wake | Transfer immediately or queue for release arbitration. Finish the same Sleep | Transfer immediately or queue for release arbitration | Ingress serializes after release commit | Record new sequence for eligibility after cleanup | Publish a fresh sequence and wake | Every request or set advances the sequence. Release arbitration hands the quiet MAC to a successor that is live or has a recorded low edge |
| CONNECTING clear | Close latest unclaimed sequence | Start low settle interval and finish Sleep | Start low settle interval and keep the MAC quiet. Keep a queued successor's low edge for handoff | Serialized after release commit | Close latest sequence. Fault outcome is already committed | Close matching sequence | Latch the first low edge for the matching installed sequence. A held request requires `StaConnected` and 1 ms continuously low for a clear to release |
| `StaConnected` | Complete the outstanding request | Complete the request and finish Sleep | Complete the request and wake admission to check the low edge | Serialized after release commit | Complete the request | Complete the request | Publish the station state and qualification timestamp before waking admission |
| Connect error or accepted station disconnect | Invalidate the current unclaimed episode | Record failure and finish Sleep | Record failure and wake admission to arbitrate release | Serialized after release commit | Preserve the fault outcome | Invalidate current sequence | End the outstanding request. A synchronous error checks the request identity. An asynchronous event applies to the installed session |
| `StaStop`, verified Wi-Fi stop or handle removal | Invalidate current sequence | Record the stopped observation and finish Sleep | Record stopped and wake admission to arbitrate release | Serialized after release commit | Wait for cleanup outside the guard and RF transition lock before verified completion | Invalidate current sequence | End the outstanding request and latch the first stop timestamp. Removal also closes ingress. Stop applies before and after CONNECTING |
| Clear settle prompt | Base | Latch settled clear if eligible and finish Sleep | Latch settled clear if eligible and wake admission for release | Retire the alarm with the release | Ignore | Ignore | The timer ISR or admission task latches the first observation of a settled clear for the current sequence when no explicit connect request is outstanding. Clear-based release of an explicit request requires `StaConnected` |
| Absolute expiry prompt | Publish expiry and its observation time for the checked, current live unclaimed sequence | Record matching expiry when observed. Finish Sleep | Record matching expiry and wake for release | Retire the alarm with the release | Ignore the faulted claim's prompt | Ignore | The timer ISR or admission task latches the first due observation |
| Foreground mutation or peer park finishes | Recheck current episode | Wait for the current local settlement before admitting peer park | Peer park may run with the MAC already asleep. Resume keeps the held MAC quiet | Same serialization as Entering | Wake cleanup after the competing RF lock holder exits | Base | Signal after publishing transition release |
| Client Sleep or idle-RX-off | Base | Serialize the base call after local settlement and withdraw restore on success | Run the base call and withdraw restore on success | Guard orders client intent before restore, or base call after restore | Serialize after cleanup and run the base call | Base | Same client Sleep results as outside a pause |
| Client Disable or Deinit | Base | Give the client the next lifecycle turn and hold off automatic restore until base preflight completes | At base commitment, retire the claim and hand its pin to the client lifecycle call | Guard orders client commitment before restore, or base retirement after restore | Serialize after cleanup and run the base call | Base | Suppress reacquisition for the retired sequence. Ignore its late deadline and release signals |
| RX, ACK, TX, ED, CCA and MAC timers | Base | Sleep reconciliation and retirement | Base quiet or stale evidence retirement | Base Enable and fresh arm rules | Base fault isolation | Base | Base latch and arm rules |
| Radio deadline (`ieee802154_enhanced`, where the image offers timing: [ESP OpenThread](esp-openthread.md) proposal 6): window start or end, timed TX far stage | Base ([ESP OpenThread](esp-openthread.md) table 3) | Before Sleep commits: ESP OpenThread table 3, so a far stage may run its launch stage and Sleep then closes the timed C or T in that design's order. After: a window boundary is recorded only; no Q remains | Record a window boundary only; a window start opens no RX. No Q exists: timed `transmit` is Busy | After base Enable and idle-RX restore, the continuation opens a still-due window for what remains | Base fault: windows cancelled, latch cleared | Base | Resolve clears the comparator latch at service. The pause never starts RX for a window |
| MAC settlement fault from Sleep, restore, poll, settings or IRQ | Base | Record fault and transfer the pin | Leave Paused, record fault and transfer the pin | Stop restore, record fault and transfer the pin | Retain base faults. Continue the same cleanup obligation | Base | Fault takes precedence over ordinary triggers. The masked path never releases RF or waits on its lock |
| Post-unmask RF cleanup completes | Base | No cleanup owned | No cleanup owned | No cleanup on healthy restore | Drop the pin and wake waiting lifecycle work | Base | Publish verified retirement or base quarantine disposition before dropping the pin |

Sample the installed handle identity, current sequence, clock and incumbent
MAC identity together when claiming under the admission mask. A clear
before claim closes that sequence without calling Sleep. A set supersedes
earlier unclaimed sequences. A live claim can transfer directly to a
new request or set in the same installation even if its clear or deadline
was pending. If stop, disconnect or connect failure already made the
claim due, the worker selects and records the old release outcome before
handing the MAC to the successor. This also applies across Wi-Fi handle
removal and installation. A clear while the successor waits for the pin
carries its first low timestamp into the claim. A clear can release the
successor after 1 ms continuously low and, if it inherits an explicit
connect request, after `StaConnected` as well. Connect failure, stop or
expiry can still release the claim without `StaConnected`.
Both transfers keep the admission fence, quiet proof and settled idle
intent. The worker reprograms the alarm for the successor's deadline. A
stale alarm carries the old sequence and cannot end the new hold. When no
successor is live or has a recorded low edge, the worker restores normally.

At release, recheck the handle installation identity, claim sequence and
its observations under the admission mask. Compare observation timestamps
on the same absolute clock. For each installation and sequence, latch the
first observation of each trigger. Repeated observations never overwrite
their timestamps. A matching OSI clear starts the 1 ms low interval.
A matching set transfers the hold and cancels the pending clear. Repeated
clears keep the first low edge. While an explicit request awaits its
station outcome, the worker uses the expiry target for a held claim.
`StaConnected` wakes the worker to check the recorded low edge. If the
interval is still running, the radio timer worker's one-shot lane prompts
admission when it ends. A scheme-only claim can arm that prompt on clear.
The timer ISR or admission task latches a settled clear at the first
observation after the low interval has elapsed and no explicit request
is outstanding. A connect error, disconnect or stop ends the request
and can make a recorded low edge eligible for settlement without
`StaConnected`. Admission checks both settled clear and expiry before
selecting a release, even when failure or stop already made release due.
When failure or stop ends the request, its observation is earlier than
or tied with the newly latched clear and takes precedence over it. The
alarm publishes an unclaimed expiry directly under the mask, so a later
clear or stop preserves its first observation even
if the worker has not run. The earliest observation
wins. At equal timestamps the order is `expired`, `stopped`,
`connect_failed`, then `cleared`, preserving the order of the existing
triggers. Preserve the winning observation and timestamp through
release and publish them together. A MAC fault commits the separate
`fault` outcome immediately and bypasses timestamp arbitration. A due
time alone is the timer target.
A masked alarm can be observed after a clear or stop, and the earlier
observation then wins.

Keep the guard through the healthy, enabled MAC's idempotent Enable,
idle-RX settlement and admission publication. The settlement entry has
no RF cleanup defer. On fault, publish the outcome and cleanup ownership,
unmask, then run RF cleanup in the admission task before dropping the pin.
Deliver notifications through the existing wake path after publication. Mark Expired only when expiry won
and the released sequence is still the latest live sequence. A cleared
or stopped latest sequence leaves admission Available even if an earlier
expiry observation won. Preserve any newer pending sequence at release
and reconsider it from Available. Apply the same identity check when
expiring an unclaimed sequence.

**Client lifecycle.** Serialize an admitted client lifecycle call with
any in-flight Sleep or restore settlement or post-unmask cleanup. A client
that arrives before automatic restore commits reserves the next lifecycle
turn under the admission mask. Wait for settlement or cleanup with
interrupts enabled and outside the lifecycle and RF transition locks.
Admission yields the turn and wakes the caller before automatic restore.
If the caller arrives after a masked restore commits, run the base call
against the restored MAC. Client Sleep clears the saved idle-RX intent
before automatic restore can use it. Also apply that rule to
`set_rx_on_when_idle(false)`, which OpenThread uses for sleep. Keep the
withdrawal across Sleep settlement and sequence transfer, so a later
settlement result cannot restore the old intent. Client Enable on an
enabled, quiet MAC is the usual idempotent call.

Client Disable or Deinit runs the ordinary preflight. On commitment,
cancel the pause with outcome `client_retired`, invalidate its timer and
transfer the handle pin to the normal lifecycle owner through retirement.
Admission grants no automatic Enable or idle RX for that claim. A later
Enable is a client action, and a stale status level cannot re-claim the
retired sequence. A preflight refusal from the base contract leaves
ownership intact and releases the waiting lifecycle turn. Pause alone
adds no Busy or WouldBlock result to these calls. Existing callback and
ISR restrictions, unread-result preflight and hardware fault results keep
their base meaning.

If a peer park already holds the guard, let it finish under its own budget
before checking eligibility. A park arriving during a pause can serialize
after local settlement or fault cleanup through the existing lifecycle
owner handoff, then run on an already-asleep MAC. Keep admission closed and
reverify quiet across the park before releasing or restoring. A due
release waits for a park that already owns the guard. A resumed MAC has
no saved Pending or backoff from Sleep.

#### Pause entry points × phases

Apply this table before the base coexistence entry table in every Wi-Fi and portable MAC image.
Base capability and invalid-handle checks keep their precedence.

| Entry | Available / Expired | Entering / Resuming | Paused | Fault cleanup |
| --- | --- | --- | --- | --- |
| Untimed `transmit`, untimed diagnostic echo TX, `receive`, `energy_scan`, `cca` | Base | Busy before staging or reservation | Busy, no queued work or terminal | Base fault result before hardware access |
| Timed `transmit` with `ieee802154_enhanced`, where offered ([ESP OpenThread](esp-openthread.md) proposal 6; Unsupported elsewhere) | Base ([ESP OpenThread](esp-openthread.md) table 4) | Busy before staging or reservation | Busy, no queued work or terminal | Base fault result before hardware access |
| Timed transmit without `ieee802154_enhanced`, timed diagnostic echo TX | Base | Unsupported at staging or commit | Unsupported at staging or commit | Base fault result before hardware access |
| `receive_at` with `ieee802154_enhanced`, where offered ([ESP OpenThread](esp-openthread.md) proposal 6; Unsupported elsewhere) | Base (ESP OpenThread table 4) | Record the window; it opens no RX until release | Record the window; it opens no RX until release | Base fault result before hardware access |
| `receive_at` without `ieee802154_enhanced`, other unsupported operations | Unsupported | Unsupported | Unsupported | Unsupported |
| Client Enable | Base | Serialize, then base Enable | Run idempotent base Enable with no RX launch | Serialize after cleanup, then base Enable |
| Client Disable, Deinit | Base | Reserve lifecycle turn, then run base lifecycle. On commit retire the claim without restore | Run base lifecycle. On commit retire the claim without restore | Serialize after cleanup, then base lifecycle |
| Client Sleep, `set_rx_on_when_idle(false)` | Base | Withdraw restore intent and serialize the base call | Withdraw restore intent and run the base call | Serialize after cleanup, then base call |
| `set_rx_on_when_idle(true)` | Base | Busy | Busy. Retry after release | Base fault or cleanup rules |
| Competing peer park | Base | Serialize after local settlement, then base park | Base park of the quiet MAC with the pause held | Serialize after cleanup, then base park |
| Other supported settings and source-match setters | Base | Ordinary publication for the next arm under the MAC mask | Same | Base disabled or quarantined setting rules, with no RF cleanup by the caller |
| `rssi` | Base | Busy until settlement commits | InvalidState | Base fault result |
| Observations, both poll modes and `set_notify` | Base | Normal masked observation, result drain and wake rules, serialized with Sleep and restore | Same | Base fault observation and drain, with no RF cleanup by the caller |
| Audited warm Wi-Fi stop | Run. Successful stop invalidates the current sequence | Run. Successful stop records `stopped` and wakes admission | Same | Wait for the cleanup pin outside the mask and RF transition lock before verified completion |
| Blocking wrappers | Base | Existing Busy retry for new submissions within the original timeout. Receive-only wait drains existing results and retains its timeout | Same | Base fault result |

An absent, disabled or quarantined incumbent is never auto-enabled by an
episode. Check eligibility after any client Enable completes while CONNECTING
is live. An already sleeping incumbent still closes admission for the episode,
with no automatic idle-RX start on release. The port diagnostic snapshot has
no hardware side effects.

#### Pause timing budget

| Quantity | Value and source | Enforcement |
| --- | --- | --- |
| Admission deferral during an existing turn | The remaining time until the last blocking client, peer or RF turn ends. `Wifi.start` holds the RF lock across the pinned C6 `libnet80211.a` `esp_wifi_start+0x34` call to `ieee80211_ioctl`. The posted ioctl uses an indefinite completion wait at `ieee80211_ioctl+0x1b2..0x1b6` (`osi.zig:semphr_take` maps the blocking sentinel to `.never` without a scoped cutoff). This path has no finite wall-clock ceiling. The explicit Wi-Fi vendor stop budget is 6 s (`osi.zig:wifi_vendor_stop_us`), and a parked BLE restart has a 12.25 ms qualification budget after live park settlement (`coex_reset_transaction.zig:ParkBudget.triple_restart`) and finishes, or stops the chip, by the parked backstop | Turn release signals admission. Scheduler dispatch and Sleep settlement follow their existing rules |
| CONNECTING low settle | 1 ms on the radio timer worker's absolute microsecond clock. The pinned Wi-Fi blob clears kind 0 with mask `0xffff` and sets the replacement status microseconds later. Without the settle, these updates reopen the MAC several times per connection before StaConnected, although association takes seconds | Clear-based release requires the full low interval and, for an explicit connect request, `StaConnected`. Rearm the same one-shot lane for the earliest eligible trigger and discard the clear when a matching new set transfers the hold |
| Stuck-CONNECTING liveness deadline | 75 s (`association_episode.zig:hold_us`) after the current sequence's connect request or CONNECTING set on the radio timer worker's absolute microsecond clock. It covers three connect cycles under the scan coexistence term, 70.76 s, derived under [connect pause in every Wi-Fi image](#connect-pause-in-every-wi-fi-image) | Program the alarm to fire at the deadline. When the bit is stuck without another set, begin release on the first admission-task run at or after the deadline, after any Sleep settlement already in progress. A new sequence transfers the claim and gets a fresh deadline |
| Expiry dispatch | Scheduler service after the alarm or an already-ready task's next eligible dispatch. C6 TRM §13 supplies the SYSTIMER timebase | Interrupt masking can delay even the alarm ISR, including across a C6 ROM flash sector erase. Cache-off periods can defer task dispatch after the ISR wake. These periods delay release by their duration, with any further wait to the next eligible scheduler opportunity. Record the delay without treating it as a timing fault |
| Sleep settlement | Base Close and recovery retain their own deadlines. Protocol-relative quiet qualification is independent of stuck-bit expiry | Do not claim a sequence already due. If the deadline arrives during Sleep, finish settlement and check the current sequence before release |
| Association quiet qualification | The port freezes the trace on the first StaConnected or StaDisconnected, under the same mask that publishes station state. The callback reads the snapshot | Log connect-request-to-claim latency and require verified quiet with zero reopens between the first claim and StaConnected. If a new trace inherits a quiet claim, record the handoff time as its claim and quiet evidence. Association Response and EAPOL receive times require separate air or ingress evidence |

Use the same wrap-safe time comparison for ingress, eligibility and expiry.
An unavailable clock denies a new pause. If the clock fails with a claim
live, take the existing radio lifecycle fault path with the failing step
named. The alarm deadline guarantees release service when admission can run,
with no wall-clock guarantee on dispatch or reopening. The
[RTOS cache-off rule](esp-rtos.md#invariants) leaves a declined task ready
after clearing the software dispatch interrupt. The next eligible scheduler
interrupt reconsiders it, including the next serviced periodic tick with
cache available if no software dispatch comes first. Release opens admission
even when RX storage is full. The normal poll capacity wake can arm idle RX
later.

#### Pause spec rules

| Clause or contract | Rule | Planned host check |
| --- | --- | --- |
| ESP-IDF v6.1.1 coexistence scheme status ABI and pinned Wi-Fi blob | Only the Wi-Fi OS-adapter entries observe CONNECTING. Both protocols forward unmodified status calls. Each matching Wi-Fi set starts an episode, and expiry leaves vendor status intact | `association_pause/wifi_status_ingress_and_stale_wake` |
| IEEE Std 802.15.4-2020 MAC ACK and Pending response procedures, including §7.5.6.3 | Preserve earned results and owed ACKs during ordinary Sleep. Cancel continuation through ordinary Sleep, keeping all MAC compare roles under the MAC | `association_pause/sleep_settlement_and_restore` |
| Portable Sleep and queue ownership | Match client Sleep results and ordinary FIFO semantics. Notify pause and resume, and restore only idle RX | `association_pause/sleep_results_and_notify` |
| Coexistence admission and lifecycle | Serialize claim with park, client admission and handle removal. Verified stop releases without a clear or producer fence. Warm restart uses the same session and its next set claims afresh | `association_pause/warm_stop_and_reconnect` |
| Connect during an existing admission turn | The worker keeps the request pending while a client, RF or peer turn excludes a claim and claims when the turn releases | `association worker claims on client, RF or peer release without another Wi-Fi event` |
| Early station connect ingress | An idle or disconnected station can request a pause before the blob call. The internal scan leaves that pause in force, and a duplicate connect leaves any existing episode alone. An error from the admitted request or a disconnect can release before CONNECTING | `blob scan and CONNECTING status writes preserve a single claim without a reopen`, `duplicate connect while connecting leaves the accepted request and hold intact`, `connect while connected publishes nothing even when no episode is live`, `connect error or station disconnect releases before any CONNECTING set` |
| Release outcome | Latch the first observation of each matching trigger per installation and sequence. Compare those times with ties in expiry, stop, connect failure, clear order. Reject stale observations after transfer or owner turnover | `association_pause/release_observation_order` |
| MAC fault during a claim | Masked settlement records fault and transfers the pin. Admission releases RF after unmask and drops the pin after cleanup or base quarantine. A stop holding the RF lock drops it before waiting | `association_pause/fault_cleanup_after_unmask` |
| Portable lifecycle during a pause | Sleep and idle-RX-off suppress restore. Successful Disable and Deinit retire the claim and never restore. Client lifecycle preflight and faults use base results | `association_pause/client_lifecycle_during_hold` |
| Compile-time selection | Every Wi-Fi and portable MAC image compiles the pause, and `wifi_connect_pause` selects `.shared` or `.whole`. Setting the removed `wifi_connect_154_policy` option fails to compile | `association_pause/selected_in_every_wifi_image` |
| C6 TRM §13 and radio timer deadline | Arm the microsecond one-shot without scheduler tick rounding. If masking or cache-off defers dispatch, release on the first eligible run | `association_pause/expiry_wake_at_low_tick_rate` |
| Association quiet qualification | Record the first claim and quiet proof before StaConnected and retain the count of intervening reopens across fresh claims. Keep the claim quiet if the blob clears CONNECTING before posting StaConnected | `association quiet trace retains a reopen across a fresh claim and freezes at StaConnected`, `association stays quiet when the blob clears CONNECTING before StaConnected` |
| Qualification offer and receipt contract | Exclude 802.15.4 for the whole association stage. Keep ordinary scoring and the blocking stage drain elsewhere. A link without an eligible reservation is unscored for that stage | `association_pause/stage_exclusion_and_recovery` |

Sweep clear before claim, during Sleep and at expiry. Include repeated
high sets, a clear/set pair during Sleep, a newer set before expiry commit
for claimed and unclaimed sequences, a stale wake after retirement, and
capacity starvation on idle restore. Verify that claim transfer never
rearms idle RX or opens admission. Stop with CONNECTING high and no clear,
then warm-start the same handle and set CONNECTING again. Include a new
set before the stopped claim has finished releasing. Verify all trigger
orderings and timestamp ties, including two clears straddling expiry, and
repeat stop and expiry observations after their first latched timestamps.
Inject a fault while Paused through each settlement entry and verify
no further idle RX restore with CONNECTING still asserted. Hold the RF
transition lock from Wi-Fi stop across fault publication. Verify that
stop waits only outside the lock and that the MAC pin survives until
admission completes cleanup. At 10 Hz
exercise a stalled vendor timer
callback, masking across expiry, and a cache-off scheduler refusal with
the next tick as the only subsequent scheduler opportunity. Exercise Pending
and backoff at the Sleep boundary with ACK or timer evidence already latched.
Check ordinary Sleep settlement and compare its results with pause.
Repeat portable Receive and Sleep with only the ordinary event drain,
and check that no extra report or admission credit is required.
Exercise an identical kind and mask from the BLE scheme slots and
verify that only the Wi-Fi call changes the pause sequence. Verify zero
802.15.4 offers in association and ordinary offers in the next stage.
Sweep client Sleep, idle-RX-off, Disable and Deinit against entry, quiet,
restore and fault cleanup, including an incumbent already asleep. Check
that preflight still preserves unread base results and canceled claims
cannot restore. Exercise the OpenThread Sleep-to-Disable path and Sniffer
stop while CONNECTING remains high. Check each scheme call's original
arguments at the vendor stub. Check that stages with no reserved offer log
`no_opportunity` and that ordinary scoring resumes at the next eligible
stage. Check that the stage end drains existing offers before the next
stage starts.

#### Connect pause in every Wi-Fi image

Status: implemented. The maintainer adopted it together with the
[RX break hold](#rx-break-hold) and dropped the former `.keep_active`
policy.

**Change.** Every C6 image that selects both Wi-Fi and the portable MAC
compiles the association pause path above. The former
`microzig_options.hal.radio.wifi_connect_154_policy` option and its policy
type are gone. An image that still sets the option fails to compile on the
unknown field. The pause task, alarm, interrupt route and deadline slot are
unconditional in those images. BLE + 802.15.4 images are unchanged.

`.keep_active` meant "listen through association". Its remaining meaning
was "listen while Wi-Fi is connected", and every image already does that
once the pause releases. No choice was left for an option to select.

**Span.** The pause starts at the `Wifi.connect` request, before the
blob's internal scan. It ends at the existing release: a
settled CONNECTING clear together with `StaConnected`, connect failure or
disconnect, expiry, stop, client retirement or fault. This differs from a
pause that runs from scan start until the station has an IP address in
two ways:

- A standalone `Wifi.scan` keeps ordinary 802.15.4 admission. Pausing it
  would silence 802.15.4 for every background scan. The scan stage budget
  below covers that case instead.
- The HAL observes no IP or DHCP event, so the pause cannot wait for an
  address. DHCP runs under the connected scheme with 802.15.4 listening.
  Bench runs that associated under the former `.keep_active` policy also
  completed DHCP with 802.15.4 listening, with and without the hold. Holding the pause through DHCP needs a network
  interface hook, which is an open question.

**TX and peers during the pause.** The pause entry table gives each call's
result. Untimed TX, Receive, ED and CCA return Busy and queue nothing. With
`ieee802154_enhanced`, and in an image that offers timing
([ESP OpenThread](esp-openthread.md) proposal 6), timed TX returns Busy too, and
`receive_at` records its window, which opens no RX until the release. The MAC is
asleep and sends no ACK. A peer's ACK-requesting frame goes unacknowledged.
The peer retries under its own retry policy and then reports no ACK, as
for a parked MAC. The liveness deadline releases a stuck pause 75 s after
its latest connect request or CONNECTING set. A reconnect starts a new
pause.

**No image without the pause.** Listening through the whole of association is
not offered. With the RX break hold and listening during connect, association
mostly ran to its retry limit in the triple image and failed on every rejoin in
the Wi-Fi pair. `.shared` therefore keeps 802.15.4 quiet for the exchanges that
such a loss ends, and opens only the time in which Wi-Fi has nothing to send or
to receive.

**Liveness deadline.** The stuck-CONNECTING deadline is 75 s. One failed
cycle with the scan coexistence term below is 10.92 s scan + 1 s
authentication + 1 s association + 10 s WPA-Personal timeout + 1 s for
timeout dispatch, departure and return to scan, which is 23.92 s. The
pinned blob retries inside one connect call, and the doc does not show
that it sets CONNECTING again, or reports `StaDisconnected`, on every
failed cycle. So one sequence may span three cycles: two failed cycles
and a final scan and association, 2 × 23.92 s + 22.92 s = 70.76 s. The
deadline covers that worst case with margin. A shorter deadline on a
per-cycle basis waits on the hardware trace listed under
[Open questions](#open-questions).

**Reserved resources.** SYSTIMER alarm 1 and the configured
`wifi_connect_154_interrupt` (CPU interrupt 26 by default) are reserved in
every Wi-Fi and portable MAC image.

**Bench rules.**

- *Reconnect.* The self-test calls `Wifi.connect` again after each
  `StaDisconnected` that arrives during the association stage, until the
  stage deadline. The ESP-IDF station example does the same on
  `WIFI_EVENT_STA_DISCONNECTED`. Each call is a fresh pause request and a
  new association epoch. First-handshake qualification is unchanged, so a
  second epoch still fails it. The reconnect keeps the run going, so later
  stages still run, score and show recovery. A connect that fails to
  submit is retried after 100 ms, also only until the stage deadline. The
  stage line logs the reconnect count
  (`coex_qualification.zig:Reconnect`).
- *Scan coexistence term.* The pinned `libcoexist.a` picks its scheme by
  the 802.15.4 status bit. The pause keeps the bit as it found it, and it
  is set where the MAC listened before. The
  scan stage and the connect call's internal scan then get only Wi-Fi's
  share `s` of the scan scheme's period. The scan budget becomes
  14 × (360 + 30) ms / `s`, and the association budget grows by the same
  amount. The scheme table format is undocumented. The port reads
  `coex_schm_ble_default_bt_idle_wifi_scan` as equal Wi-Fi and 802.15.4
  shares, so `s` = 1/2. That gives 10.92 s for the scan and 22.92 s for
  association. Bench diagnostics recorded longer scans with the status bit
  set than with it withheld, whether paused or not. The bench uses
  `s` = 1/2 until that reading is confirmed. The term lengthens the stage
  deadlines only. Each stage keeps its probe bank, sized from the budgets
  without the term (7 scan slots, 20 association slots), so the one-byte
  sequence layout still fits. A stage that outlasts its bank follows the
  `bank_exhausted` rule in
  [Qualification inputs and scoring](#qualification-inputs-and-scoring)
  (`coex_qualification.zig:WifiStartup.bank_us`).

### Shared connect

After association the station waits for message 1 of the four-way handshake.
Some access points send it at once and some take seconds, and an access point
that gets no answer repeats it after about a second (hostapd's
`AUTHENTICATOR`: `eapol_key_timeout_first` 100 ms, then
`eapol_key_timeout_subseq` 1 s). A pause over that wait silences 802.15.4 for
seconds, so a Thread neighbour drops frames for as long as the access point
takes. ESP-IDF does not pause at all and lets the arbiter divide the connection.

`.shared` pauses in these intervals only:

1. from the first CONNECTING set until the station is associated;
2. for `key_quiet_us` = 150 ms after association and after each EAPOL-Key frame
   from the access point;
3. between the shares after that: the MAC listens for `share_open_us` = 50 ms of
   every `share_period_us` = 105 ms, until the next EAPOL-Key frame, the end of
   the connection attempt or `StaConnected`.

The blob's internal scan runs before the first CONNECTING set, with ordinary
802.15.4 admission, as a standalone `Wifi.scan` does. A connect request alone
pauses nothing. A connect that finds no access point therefore never silences
802.15.4.

**Why these values.** An access point that answers association at once finishes
the handshake inside `key_quiet_us`, so it never meets a share. The period must
not divide the access point's repeat time. With a period of 200 ms, every repeat
of a frame that fell in a share would fall in a share again. With 105 ms, a
repeat after 1 s moves by 1000 mod 105 = 55 ms, so it falls between the shares.
A first repeat after 100 ms moves by only 5 ms and can be
lost too. The repeat 1 s after that one moves by 50 ms in all and falls between
the shares. The period is also close to the 102.4 ms beacon interval and does not
lock to it.

**Cost.** Message 1 can be lost when it arrives in a share, and so can message 3
when the access point takes longer than `key_quiet_us` to send it. The connection
then takes the access point's repeat time longer, about 1 s. A frame lost at the
very end of a share, or while the MAC settles after it, can meet the start of a
later share with its repeat, and then costs one repeat more. An application that
prefers the shortest connection to a listening 802.15.4 radio selects `.whole`.

**Signals.** Two vendor events bound the wait.

- *Associated.* `cnx_sta_associated` in the pinned `libnet80211.a` registers its
  handshake timer with the callback `cnx_handshake_timeout` through the
  `timer_setfn` slot and arms it. The adapter compares the callback in
  `timer_setfn` with that symbol, remembers the timer, and reports the arm. The
  symbol is a link-time reference, so a blob without it fails to link. A disarm
  or `timer_done` of the same timer ends the wait: `cnx_auth_done` and the
  vendor's failure paths do so. Authentication, SAE and OWE frames precede
  association, so a share can never cut them.
- *EAPOL-Key frame.* The blob passes each frame to the supplicant through
  `wpa_funcs.wpa_sta_rx_eapol`, entry 5 of the table that
  `esp_supplicant_init` allocates (`wpa_cb`). After that call the port checks
  that the entry is `wpa_sm_rx_eapol` and replaces it with a wrapper that
  reports the frame and calls the original. `Wifi.init` fails with
  `error.SupplicantTableMismatch` and its ordinary rollback when the entry
  differs, because a wrong table would call a wrong function. The check is an
  init step of its own after the supplicant's, so that the rollback deinitializes
  the supplicant and the driver releases its table. The wrapper
  runs on the Wi-Fi task. The admission task has a higher priority, so the MAC is
  quiet before the supplicant builds its answer, unless a client turn or a peer
  park delays the claim.

Only an image with the pause and `.shared` compiles the timer comparison and the
wrapper.

The port offers neither WPA-Enterprise nor WPS, so every handshake is one of
EAPOL-Key frames. A station without encryption has no wait: `cnx_auth_done`
follows association at once.

A wrong passphrase makes the access point repeat message 1 until it gives up.
Each repeat starts `key_quiet_us` again, and between them the shares go on.

**Qualification.** The association stage of the coexistence self-test proves an
uninterrupted pause ([qualification inputs and
scoring](#qualification-inputs-and-scoring)), so its images select `.whole`. The
trace counts a share as a reopen, and an image with `.shared` does not qualify
that stage.

**State.** The association state (`association_episode.zig`) gains `wait`: the
time of the last association or key frame, and the time at which the vendor's
handshake timer ends. `gate(now)` derives from it, without further state, whether
the claim may hold, and the time of the next change:

| Condition, first match | Gate | Next change |
| --- | --- | --- |
| Policy `.whole` | Closed | None |
| Connect request without a CONNECTING set yet | Open | None |
| No `wait`, or its handshake timer's time has passed | Closed | None |
| Less than `key_quiet_us` since the last event | Closed | End of `key_quiet_us` |
| `(now - event - key_quiet_us) mod share_period_us < share_open_us` | Open | End of the share |
| Otherwise | Closed | Next share |

`event` is the time of the association or of the last key frame. The first share
starts when `key_quiet_us` ends: after an association at 0, the MAC listens from
150 to 200 ms, 255 to 305 ms and 360 to 410 ms. Closed means that 802.15.4 is
kept quiet while the sequence is live. The position is computed from the last event and not from the previous change, so a
late task run does not shift later shares.

#### Shared connect ownership

| State | Writer | Reader | Guard |
| --- | --- | --- | --- |
| Handshake timer identity | Wi-Fi task in `timer_setfn` | The timer slots | Admission mask |
| `wait` | Start: the handshake timer's arm. Restart: the key frame wrapper. End: disarm or done of that timer, `StaConnected`, connect failure or disconnect, station stop, handle removal, a new connect request | Admission task, timer ISR | Admission mask |
| Share release and claim | Admission task | Client status | As for every claim |

#### Shared connect events × phases

The rows add to or replace those of [Pause events × phases](#pause-events--phases).

| Event | Available | Entering | Paused | Resuming | Fault cleanup | Expired |
| --- | --- | --- | --- | --- | --- | --- |
| Connect request | Publish the sequence and arm its expiry. No claim | Transfer, then release as shared | Transfer, then release as shared | Serialized after release commit | As `.whole` | As `.whole` |
| First CONNECTING set | Claim | Transfer | Transfer | Serialized after release commit, then claim | As `.whole` | As `.whole` |
| Handshake timer armed | Start `wait`, wake. The claim follows, as the gate is closed | Start `wait` | Start `wait`, rearm for the next change | Serialized after release commit | Start `wait`. A faulted sequence claims nothing | Start `wait`, no claim |
| CONNECTING clear and set during `wait` | `wait` survives both: the blob writes the status again right after it arms the timer. The new sequence follows the same gate | Transfer, keep `wait` | Transfer, keep `wait` | Serialized after release commit | Keep `wait` | Keep `wait`. The set publishes a fresh sequence |
| Key frame during `wait` | Restart `wait` and wake: the claim follows before the supplicant runs | Restart `wait` | Restart `wait` and rearm | Serialized after release commit, then claim | Restart `wait` | Restart `wait`, no claim |
| Key frame outside `wait` | Ignored in every phase: a group key update of a connected station | | | | | |
| Gate opens | None | Finish Sleep, then release as shared | Release with outcome `shared`. The sequence stays live | None | Ignore | Ignore |
| Gate closes | Claim | None | None | Recheck after release commit | Ignore | Ignore |
| Handshake timer disarmed or done | End `wait`. A live sequence claims until its clear | End `wait` | End `wait`. Hold until the ordinary release | Serialized after release commit | End `wait` | End `wait` |

A share release restores idle RX as every release does, and the next claim
samples the idle intent again, so a client that slept during a share stays
asleep. A transmission that is under way when the share ends finishes as under
every claim's Sleep. `shared` ranks after every other outcome: a connect failure,
stop, expiry or settled clear that is due with it wins and ends the sequence.

A client turn or peer park that spans a change delays the claim or the release
until it ends, and its end wakes the task. The task then applies the gate for the
current time and skips the changes that passed.

The alarm target is the earliest of expiry, clear settlement and the gate's next
change. A target for a gate change wakes the task and records nothing, so a stale
one is harmless. The 75 s expiry counts from the latest sequence as before.

#### Shared connect timing budget

| Quantity | Value | Source |
| --- | --- | --- |
| Key frame to quiet MAC | The base Sleep settlement | The wrapper wakes the admission task before the supplicant builds message 2 |
| Longest silence during the wait | 150 ms after an event, then 55 ms per period | `key_quiet_us`, `share_period_us` - `share_open_us` |
| Longest silence before it | The vendor's authentication and association time-outs, 1 s each | The blob's retries |
| Task wakes | Two per 105 ms while the station waits, none otherwise | One alarm |

#### Shared connect rules

| Rule | Host check |
| --- | --- |
| `.whole` never opens before its ordinary release | Every existing pause test, run with `.whole` |
| A scan before the first CONNECTING set pauses nothing | Connect request, status writes of a scan, no claim. First set claims |
| No share before association | CONNECTING sets for longer than two periods, no release |
| The status writes after association keep the shares | Arm, clear, set, then a share at `key_quiet_us` |
| Shares follow the last event | Sweep the time over several periods, with a late task run and with a client turn across a change |
| A key frame closes a share at once and restarts the quiet time | Key frame inside a share, in the last microsecond before one, and repeated |
| The end of the wait from every trigger | Disarm, done, `StaConnected`, disconnect, stop, removal and a handshake timer that expired |
| A finished connection leaves no wait | Reconnect after each of those ends, and a group key frame while connected |
| A changed supplicant table | Fail the check's init step: one supplicant deinit, and the table is not freed under the driver |
| A share keeps the sequence, its expiry and the client's idle intent | Release as `shared`, then expiry in a share, and client Sleep in a share |
| Precedence | Each other outcome due together with a gate change |
| Adapter | Only the timer registered with `cnx_handshake_timeout` reports. Other timers with the same storage after `timer_done` do not |

### Status during Sleep

While the 802.15.4 status is set, the pinned scheme keeps a share of each
period for 802.15.4, whether its MAC listens or sleeps. In an image with Wi-Fi,
the port clears the status once the MAC has slept for `sleep_release_us`, and
sets it again when the MAC leaves Sleep. The 802.15.4 vote stays. ESP-IDF sets
the status once and never clears it.

`Portable802154.sleep_release_us` is 10,000 by default. Null holds the status
through Sleep, as ESP-IDF does. Zero clears it as soon as the admission task
runs. Other values are rounded up to scheduler ticks. The delay keeps a client
that sleeps between the frames of one exchange from changing the scheme for
each frame.

Images without Wi-Fi keep the status through Sleep. They have no admission
task, and no station gains from the release.

`coex_schm_status_bit_set` and `coex_schm_status_bit_clear` take the arbiter's
lock without a timeout, so neither an ISR nor masked code can call them. The
MAC leaves Sleep in both. The coexistence admission task therefore makes every
change between Enable and Disable, and the driver only records what the MAC does
and wakes it. No operation waits for the status. The first operation after
Sleep starts with the hardware's packet priorities but no share of its own.

The driver records one of three activities at the end of each service: *off*
(phase D, with or without quarantine), *asleep* since a time, or *awake*.
Asleep means that the reducer has no transmission, receive, open window, ACK,
idle-receive request or measurement. It is not the public state: a CCA or an
entropy measurement started in Sleep reports `sleep`, and the MAC is awake. A
window that is only queued leaves the MAC asleep. A queued transmission makes
it awake.

The task wants the status set when the MAC is awake, and clear when it has been
asleep for the delay. With the MAC off it wants no change: the client's
lifecycle call or the fault cleanup withdraws the status. The task compares only
when no other admission work is pending, and records the activity itself in the
same critical section just before. A MAC that the pause resumes into receive is
therefore awake at the compare, and one that a clock fault turned off is off. The
task makes a change only
when `pause_transition_available_locked` holds (no peer transition or Wi-Fi
rollback pending, `rf_transition` free), no client has a lifecycle turn and no
association pause holds the MAC. It takes
`rf_transition` in the same critical section and runs one vendor call without
the mask. After each call it compares again, so a change of activity during a
call starts the opposite call next.

An association pause keeps the status that it found. The pause's own Sleep and
resume thus never change the scheme while the station connects.

A clear only selects the next scheme. A set while Wi-Fi's only status bit is
scan (0x1), connecting (0x2) or connectionless (0x40) also restarts the
scheme's phases. A radio that sleeps and wakes in a scan would restart them at
each wake, and 802.15.4's phase would never come. The task therefore starts no
clear while Wi-Fi scans or connects, nor for 1 ms after Wi-Fi clears any of these bits:
Wi-Fi clears all of its bits and then sets one, also between two channels of a
scan. A set stays allowed. A radio that sleeps through the scan leaves its air
to it, and one that wakes takes its share back once and keeps it until the scan
ends.

Wi-Fi has the connectionless bit for as long as a module such as ESP-NOW is
registered and the station neither scans, connects nor is connected. That may
never end, so the task clears the status there too, but only after a Sleep of at
least 1 s. A radio that wakes more often keeps its share and never restarts the
phases.

A set also runs the registered Wi-Fi and Bluetooth
callbacks in the calling task. No callback path takes `rf_transition`: only
MAC retirement, `Wifi.start` and Wi-Fi shutdown do.

#### Status phases

| Phase | Arbiter | Entered by | Left by | Owner of the transition |
| --- | --- | --- | --- | --- |
| None | Clear, no vote | Init, Disable, Deinit, a failed Enable, fault cleanup | Enable has voted and set the status | Client lifecycle task or fault cleanup |
| Held | Set, vote held | Enable, or the set call has returned | The task wants the status clear and may change it | Admission task |
| Releasing | Clear call in progress | From Held | The call returns: always to Released | Admission task |
| Released | Clear, vote held | The clear call has returned | The task wants the status set and may change it | Admission task |
| Restoring | Set call in progress | From Released | The call returns: always to Held | Admission task |

Disable, a failed Enable and fault cleanup move Held or Released to None. They
hold `rf_transition`, so they cannot meet Releasing or Restoring. They clear the
status whether it is set or not: clearing a clear bit changes no scheme. A
quarantined MAC keeps its RF, its vote and the status it had.

#### Status ownership

| Field | Written by | Read by | Guard |
| --- | --- | --- | --- |
| Target: none, held or released. Releasing already has `released`, Restoring already has `held` | Client lifecycle task at enroll and unenroll, admission task when it starts a call | Driver at the end of a service, admission task | Interrupt mask |
| Activity: off, asleep since a time, or awake | Driver at the end of a service, in any context | Admission task | Interrupt mask |
| Whether Wi-Fi scans or connects, or has only a connectionless module, and when a clear may follow it | The status calls that Wi-Fi makes through the port's adapter. The end of the Wi-Fi session resets it | Admission task | Interrupt mask |
| The vendor's status bit | Client lifecycle task before it publishes the enrollment and, with `rf_transition`, when it withdraws it. Admission task with `rf_transition` between them | Vendor scheme | As written |

#### Status events × phases

"Wake" means the coalesced admission wake, which is kept until the task has
looked at the activity and the target again.

| Event | None | Held | Releasing | Released | Restoring | Consumption |
| --- | --- | --- | --- | --- | --- | --- |
| Newly asleep | Record | Record and wake. The task waits for the rest of the delay | Impossible as the first event. After a wake in the same phase: record and wake | Record and wake. Reached when a blocked restore is overtaken by a new Sleep: nothing is left to restore | Record and wake. The delay runs from the recorded time | The task compares under the mask |
| Newly awake | Record | Record. No wake: the task's timed wait finds nothing due | Record and wake | Record and wake | Record | As above |
| Newly off (Disable, Deinit, fault) | Record | Record. No call | Record. No opposite call follows | Record. No call | Record. No opposite call follows | Base lifecycle or cleanup withdraws both under `rf_transition`. A quarantined MAC keeps them |
| The delay ends | Nothing | Start Releasing if the task may change the status, else wait for the wake of whatever blocks it | Impossible | Nothing | Impossible | Timed wait on the admission wake |
| Wi-Fi sets scan, connecting or connectionless | Record | Record. No clear until a scan or connect ends, or until a Sleep of 1 s beside a connectionless module | Record. The call completes | Record. A wake still restores | Record | The task compares under the mask |
| Wi-Fi clears that bit | Record | Record the time and wake. A due clear waits for 1 ms more | Record | Record | Record the time and wake | As above. Without the time, Wi-Fi's next clear counts |
| A change is blocked by `rf_transition`, a peer transition, a client's lifecycle turn or a pause | Nothing | Stay | Impossible | Stay | Impossible | The end of each of them wakes the task. Until then it waits without a timeout for the status: a due delay never makes a wait of zero |
| Association pause claimed or released | Impossible | Stay. A delay that ended in the pause is due at its end if the MAC is still asleep | The claim waits: the same task runs both | Stay | As Releasing | The release wakes the task |
| A peer claims a shared reset | Base | No change until the transition ends | The call completes. It touches only the arbiter, and its lock orders it against the peer's own calls | No change until the transition ends | As Releasing | `settle_peer` wakes the task |
| The clock cannot be read | Nothing | Stay | Impossible | Restore needs no clock | Impossible | A failed read never releases the status |

#### Status entry points × phases

| Call | None | Held | Releasing | Released | Restoring |
| --- | --- | --- | --- | --- | --- |
| `enable` | Vote, set, publish Held. The end of the client's turn wakes the task, whose own service records the MAC asleep | Base | Base | Base. It arms nothing by itself, so the MAC stays asleep | Base |
| `transmit`, `receive`, `energy_scan`, `cca`, idle receive on, an opening window, entropy measurement | Base refusal | Run | Run, then wake the task | Run, then wake the task | Run |
| `receive_at` | Base refusal | Run. Awake only when the window opens | Same | Same | Same |
| `sleep`, idle receive off | Base refusal | Run, and the delay starts if the MAC is now asleep | Same | Same | Same |
| `disable`, `deinit` | Base | Withdraw both | Wait for the lock, then withdraw both | Withdraw both | Wait for the lock, then withdraw both |
| `Wifi.start`, `Wifi.stop` | Run | Run | Wait for the lock | Run | Wait for the lock |

#### Status timing budget

| Interval | Budget | What depends on it |
| --- | --- | --- |
| From awake to the status set | No guarantee. Usually the admission task's wake and one vendor call | Nothing waits. The first frame may lose more of its attempts to Wi-Fi |
| The same while `Wifi.start`, `Wifi.stop` or a Wi-Fi rollback runs | Until the call gives `rf_transition` up or the teardown ends. A stop that drains its transmissions can take seconds | The MAC works without a share. The station has no traffic to protect either |
| Mask time added to a service | One comparison of the MAC's state. On a change, also a clock read and a task wake | It follows the ACK work of the service, which keeps the budget measured for it. It can delay the next interrupt, so the ACK timing bench runs with the release enabled |
| From asleep to the status cleared | `sleep_release_us` or more, at least 1 s beside a connectionless module without a station connection, and not before 1 ms after Wi-Fi clears one of its three bits | Nothing |

#### Status contract

| Rule | Evidence |
| --- | --- |
| Each call ends in the phase it was made for, and a change of activity inside it is followed by the opposite call | Host test "a change of activity during a status call starts the opposite call" |
| Off never causes a call: Disable, a cleaned fault and a quarantined fault, each from Released | Host test "a MAC that is turned off after a release gets no status back" |
| A CCA from Sleep counts as awake, though its public state is `sleep` | Host test "activity counts work that the public state calls sleep" |
| Released, awake and asleep again while the lock is held makes no call | Host test "a blocked status change waits for the end of what blocks it" |
| A blocked due change waits without a timeout and starves no other task | The same test |
| No call while a client's turn, a peer transition or a Wi-Fi rollback is pending, one after it | The same test |
| A pause that resumes the MAC into receive causes no call, and one that leaves it asleep one clear | Host test "an association pause keeps the status that it found" |
| Enable without another call releases the status after the delay | Host test "a sleeping MAC releases its status after the delay and takes it back when it wakes" |
| A MAC that wakes in a scan gets one set and no clear until the scan ends | Host test "a MAC that wakes in a scan changes its status once until the scan ends" |
| A connectionless module delays the clear and does not prevent it | Host test "beside ESP-NOW only a long Sleep gives the status up" |
| The end of a Wi-Fi session ends its scan | Host test "the end of a Wi-Fi session ends the scan it was in" |
| Zero, the largest delay and a failed clock read | Host tests in `coex_sleep_status.zig` |
| Wi-Fi gets its air time in Sleep, and a radio that wakes often still sends and receives | Board run against null, in alternate rounds |
| Scans find as many access points, associations succeed as often and 802.15.4 receives as much meanwhile | Board run against null, with the MAC cycling through Sleep |
| The task's stack holds the vendor calls | Stack high-water mark in the same runs |

#### Status prior art

| Source | What it does | Used here |
| --- | --- | --- |
| ESP-IDF `esp_coex_wifi_i154_enable` | Votes and sets the status once. No driver, OpenThread port or example clears it | The two vendor calls and their order at Enable. Holding the status through Sleep is kept as an option |
| esp-hal `esp-radio` | Sets packet priorities for 802.15.4 and never sets the status | Nothing |
| [Association pause](#wi-fi-association-pause) | One admission task owns every MAC change that a scheme edge causes. ISRs and clients only record and wake | The task, its wake and its guard |
| [Shared reset transaction](#shared-reset-transaction) | `rf_transition` excludes RF retirement from Wi-Fi entry | The same lock excludes status changes from both |

## Prior art

Association pause reuses the entry guards and bounded retirement in
[shared reset](#shared-reset-transaction) and the producer fence and wake
ordering in [BLE stop](#ble-controller-retirement). The
[portable port design](esp-ieee802154.md) supplies Sleep settlement, Enable
and idle receive. The diagnostic `coex_assocdiag_quiet` variant uses Sleep
with the radio still enrolled during connect. ESP-IDF v6.1.1
`components/esp_coex` supplies the scheme status ABI and
`components/ieee802154` supplies the receive-abort and Sleep reference.
The esp-hal esp-radio Wi-Fi OS adapter forwards the coexistence status
slots to its vendor library. The port adds an admission consumer of
those status edges.

**RX break hold and connect pause.** ESP-IDF v6.1.1
`ieee802154/driver/esp_ieee802154_dev.c:ieee802154_mac_init` enables RX
abort events only for TX_ACK_TIMEOUT and TX_ACK_COEX_BREAK, so IDF never
services a listening break. This port cannot mask reason 7 because its RX
path stays deaf after a break and its owned-RX watchdog faults the arm.
The hold keeps the interrupt and gets the effect IDF's mask has on load: at
most one break serviced per hold. The hold reuses the terminal compare's
arm and clear rules and the existing R and B rule that sets IDLE while
unarmed.

IDF's border router example
(`examples/openthread/ot_br/main/esp_ot_br.c`) starts the border router,
calls `esp_coex_wifi_i154_enable` and starts the Thread network.
`ot_examples_br.c:ot_br_init` blocks in `example_connect` until the station
has an IP address, in its own task, while Thread starts beside it. IDF
therefore does not pause 802.15.4 during connect. Its default
configuration uses a UART radio co-processor on a second chip. The
`sdkconfig.ci.native_radio` configuration uses the native radio with
software coexistence. IDF `docs/en/api-guides/coexist.rst` rates a
connecting station beside a Thread or Zigbee router C1 and recommends a
dual-SoC design for border routers. This port pauses instead, because on
the bench, with the hold, association mostly failed while 802.15.4
listened under the pinned scheme. The connect pause reuses this tree's association pause without
change apart from its selection, and its peer-visible effect matches a
parked MAC.

IDF `examples/wifi/getting_started/station/main/station_example_main.c`
calls `esp_wifi_connect` again on `WIFI_EVENT_STA_DISCONNECTED`, up to
`EXAMPLE_ESP_MAXIMUM_RETRY` times.
`examples/common_components/protocol_examples_common/wifi_connect.c`
reconnects the same way. The bench reconnect follows them.

ESP-IDF v6.1.1 is the reference release. Keep the port's pinned esp-wifi-sys C6
v6.1 radio archives so this feature and the existing Wi-Fi/BLE paths use the same ABI.
The issue's v5.5.1 PTI scene defaults, ACK MIDDLE and sender break notification survive
in v6.1.1. The C shim `esp_coex_wifi_i154_enable` now invokes
`esp_coex_ieee802154_status_enable` after `coex_enable` instead of setting the
scheme bit directly. v6.1.1 also supplies the status-disable counterpart in the
802.15.4 header. Use the named API pair. The C6 coexistence adapter layout,
version and magic are the same in both headers.
[ESP-IDF v6.1.1 release](https://github.com/espressif/esp-idf/releases/tag/v6.1.1)

The pinned C6 `coexist_hw.o:hal_ieee802154_coex_break_notify` loads
`TX_CCM_SCHEDULE_STATUS` from `0x600a308c` with `lw` at offset `0x08`.
`lui a3, 0x40` and `and a4, a4, a3` isolate bit 18. `bnez` at `0x10`
returns through `.L51` when the bit is set. The fallthrough at `0x12` forces
PTI to `0xff`, writes COMMAND `0x41` (TX_START), polls the adapter clock,
writes COMMAND `0x45` (STOP) and restores the saved PTI byte. The register
header names the status word without defining the bit or how it changes.
The register bench tests the normal entry for bypass and uses a bench-only
trampoline for the launch stimulus. It checks the linked instruction prefix,
supplies the same MAC base in `a5` and enters the original fallthrough. Both
entries use the same masked DMA, PTI and retirement checks in service and Close.

IDF file names below are relative to `components/`. esp-hal paths are relative to
`esp-radio/src/`.

| Stage | ESP-IDF v6.1.1 | esp-hal esp-radio | Port decision |
| --- | --- | --- | --- |
| Init | `ieee802154/esp_ieee802154.c:esp_ieee802154_enable` enables clocks, RF and BTBB before MAC init. `ieee802154/driver/esp_ieee802154_dev.c:ieee802154_mac_init` resets, enables abort masks and initializes PTI. `esp_coex/src/coexist.c:init_coexist` registers adapter and pre-inits | `ieee802154/raw.rs:esp_ieee802154_enable, ieee802154_mac_init` acquire PHY, clocks and BTBB and seed the ROM PTI table pointer. `wifi/mod.rs:coex_initialize, coex_init` and `ble/npl/mod.rs` exercise coex in their own lifecycle. `coex_utils.rs:coex_fns, extern_coex_fns` gate hooks | Reuse one adapter and shared lifetime. Let common pre-init seed the pointer before producers start. Own counted scheme votes and 802.15.4 status independently of protocol start order |
| TX / CCA | `esp_ieee802154_dev.c:ieee802154_transmit_internal, ieee802154_cca` set TX or RX scene before launch. `esp_ieee802154_util.c:ieee802154_set_txrx_pti` uses LOW for ordinary TX/RX | `ieee802154/raw.rs:transmit_internal, ieee802154_set_txrx_pti` set scene before TX/CCA. `ieee802154_transmit` defers behind RX/ACK | Use MIDDLE for TX_START and CCA_TX_START and LOW for standalone CCA ([fair time-sharing](#fair-time-sharing-with-a-connected-station)), a departure from IDF. Retain portable Busy and quiet handoff, plus existing CSMA, without a second pending TX queue |
| RX / ACK | `esp_ieee802154_dev.c:enable_rx, isr_handle_rx_done, isr_handle_tx_done, isr_handle_ack_tx_done` set RX scene, let MAC do legacy ACK and peer turnaround, and notify MAC of software-built enhanced ACK | `ieee802154/raw.rs:enable_rx, isr_handle_rx_done, deliver_pending_rx, isr_handle_tx_done` use RX LOW and hold frame until own ACK terminates. `ieee802154_mac_init` sets ACK MIDDLE | Set LOW before data RX and program ACK MIDDLE in advance. Keep portable DMA, filtering, matching and verification, including hardware turnaround |
| Coex break | `esp_ieee802154_dev.c:isr_handle_tx_abort` notifies on TX break, reports failure, and recognizes peer break as invalid ACK. `isr_handle_rx_phase_rx_abort, isr_handle_tx_ack_phase_rx_abort` distinguish lost RX from loss of its ACK. `esp_ieee802154_debug.c:ieee802154_txrx_statistic` samples debug counters | `ieee802154/raw.rs:isr_handle_tx_abort` notifies and emits TX failure. The two RX abort handlers and `deliver_pending_rx` deliver a saved frame after own ACK loss | Keep the portable outcomes and count reasons, with IRQ masks to classify data/peer loss during normal service. Restart portable RX after a listening break and retain classified frame evidence through Close |
| Deinit | `esp_ieee802154.c:esp_ieee802154_disable` deinitializes MAC, BTBB, RF then clocks. `esp_ieee802154_dev.c:ieee802154_mac_deinit` releases IRQ/sleep resources and disables external force-RX if used | `ieee802154/raw.rs:RadioStopGuard, RadioClockGuard` stop producers and release PHY before shared clocks. `ble/npl/mod.rs:ble_deinit` owns NPL controller shutdown | Preflight shared release before mutation, preserve quarantine, remove 802.15.4 status and leases only after isolation. Use the verified BLE stop transaction for controller shutdown in portable coexistence images |

**Reset and restore precedents.** In IDF v6.1.1,
`bt/controller/esp32c6/bt.c:esp_reset_modem` handles `mdl_opts == 0x05`.
On start it calls `coex_hw_timer_set(4, 2, 15, 0, 5000)` and enables timer 4
when software or external coex is enabled, then unconditionally pulses modem
reset bits 16 and 18 (BTMAC and BTBB, respectively, in
`soc/esp32c6/include/modem/modem_syscon_reg.h`). On stop it cancels timer 4
under the same build guard. Other options do nothing. The hook contains no ZB
producer handoff, paired restore or park deadline. The periodic argument of
5000 belongs to the coex request. This path exposes no ZB park duration.
The controller enable path
takes BT PHY, BTBB and a coex vote before enabling the stack and controller.
`esp_bt_controller_disable` stops the controller and stack, then releases its
coex vote, BTBB and PHY. `esp_bt_controller_deinit` requires an initialized,
disabled controller. It deinitializes HCI transport and the controller environment
and unregisters NPL and ext functions before reclaiming the NPL backing state.
`bt/porting/transport/src/hci_transport.c:hci_transport_deinit` replaces host
delivery callbacks with dummy handlers and tears down the transport driver.
`bt/porting/transport/driver/vhci/hci_driver_standard.c` gates host sends and
callback registration on enabled controller status. Follow that disable-then-deinit
lifecycle and enabled-only HCI admission. This port also closes admission before
disable, drains admitted calls, wakes blocked queue receivers and verifies IRQ,
NPL and BLE scheme dispatch retirement while surviving protocols stay active.

`ieee802154/esp_ieee802154.c:esp_ieee802154_sleep` delegates to
`driver/esp_ieee802154_dev.c:ieee802154_sleep`, which stops the current
operation and enters Sleep. Its RF-disable macro drops the 802.15.4 PHY flag
on the REGDMA tickless build and expands to nothing otherwise. The PM path
`ieee802154_sleep_init/ieee802154_sleep_retention_init` attaches a MAC
retention module depending on BTBB and modem-clock retention. On the REGDMA
tickless build it registers a continuous save/restore from the MAC base through
the date register. Disable/re-enable takes the re-init path, with
`ieee802154_mac_init` resetting ZB MAC, initializing PIB, event and abort masks,
ED, PTI and TX-on delay, and installing IRQ and sleep support. In
`esp_phy/src/btbb_init.c:esp_btbb_enable/esp_btbb_disable`, the first
reference initializes BTBB and conditionally attaches modem-sleep retention.
Further references skip initialization. Final release tears down the optional
retention. These retention paths serve system sleep and the reset hook does
not invoke them.

esp-hal's `esp-radio/src/lib.rs:acquire_modem_domain, btbb_enable` powers and
resets the shared modem domain on first ownership and initializes BTBB on the
first BTBB reference. `ieee802154/raw.rs:esp_ieee802154_enable` holds the
domain before configuring ZB so later BLE acquisition avoids the domain reset.
Its `ieee802154_mac_init` installs PIB, events, PTI and delays. Its Sleep
path stops work, fails pending TX and optionally releases PHY.
`ble/npl/mod.rs` uses shared BTBB acquisition and releases it after controller
deinit. The C6 `ble/npl/os_adapter_esp32c6.rs:reset_modem` hook registered
in the NPL ext table is a `todo!()` in the reference checkout. The
`ble/mac_bb_regdma.rs` retention path handles BLE modem sleep. The 802.15.4 module documents Wi-Fi coexistence
as unsupported.

This design exceeds those paths with verified producer and DMA retirement
before a live reset, explicit BTBB restore at a nonzero refcount, verified ZB
policy replay, preserved ACK obligations and earned results, and a bounded
interruption with fail-closed recovery. Hardware qualification must establish
that behavior with the pinned v6.1 archives.

IDF calls the pinned-style `r_ble_controller_disable` and leaves
`r_ble_phy_disable` and its masked recovery poll intact. The port uses the
same vendor leaf after checking protocol, queued and current scheduler activity
and the PHY fast-path selector. The scheduler getters are read-only. The
selector is bit 31 at `0x600a1900` in the pinned leaf's initial branch.
An idle observation cannot prove the subsequent hardware poll will terminate.
The reset bench measures the full disable call, including the vendor poll
and any controller work around it, without interposing on the leaf.

### Blob ABI

C signatures below cover the port's 802.15.4 coexistence path, including shared lifecycle calls
it reaches. The Wi-Fi/BLE adapters retain their protocol-only symbol calls.
`esp_coex_wifi_i154_enable` is IDF C glue, so implement its two steps using
the scheme owner and status hook. External coex hooks and internal blob-to-blob
calls are outside the port bindings.

| Archive | C declaration | v6.1 source and use |
| --- | --- | --- |
| libcoexist | `esp_err_t esp_coex_adapter_register(coex_adapter_funcs_t *funcs)`, `esp_err_t coex_pre_init(void)` | `esp_coexist_internal.h`, common adapter startup |
| libcoexist | `esp_err_t coex_init(void)`, `void coex_deinit(void)`, `esp_err_t coex_enable(void)`, `void coex_disable(void)` | `esp_coexist_internal.h`, existing protocol lifecycle requests and counted votes. Actual scheme setup is in pre-init |
| libcoexist | `void esp_coex_ieee802154_status_enable(void)`, `void esp_coex_ieee802154_status_disable(void)` | `esp_coex_i154.h`, enroll and withdraw an enabled lease, and the changes of [Status during Sleep](#status-during-sleep) in an image with Wi-Fi |
| libcoexist | `void esp_coex_ieee802154_txrx_pti_set(ieee802154_coex_event_t event)`, `void esp_coex_ieee802154_ack_pti_set(ieee802154_coex_event_t event)` | `esp_coex_i154.h`, TX/RX scenes and ACK MIDDLE |
| libcoexist | `void esp_coex_ieee802154_coex_break_notify(void)` | `esp_coex_i154.h`, consume TX break |
| libcoexist | `void coex_hw_timer_set(uint8_t idx, uint8_t src, uint8_t pti, uint32_t latency, uint32_t periodic)`, `void coex_hw_timer_enable(uint8_t idx)`, `void coex_hw_timer_disable(uint8_t idx)` | C6 `bt/controller/esp32c6/bt.c` declarations for the BLE reset hook in BLE-bearing selections |
| libphy | `int register_chipv7_phy(const esp_phy_init_data_t *init_data, esp_phy_calibration_data_t *cal_data, esp_phy_calibration_mode_t cal_mode)`, `void phy_bbpll_en_usb(bool en)` | `phy.h`, shared first calibration |
| libphy | `void phy_init_param_set(uint8_t param)`, `void phy_wifi_enable_set(uint8_t enable)` | `esp_phy_init.h`, first calibration and Wi-Fi-only modem hook of the same helper |
| libphy | `void phy_wakeup_init(void)`, `void phy_close_rf(void)`, `void phy_xpd_tsens(void)`, `void phy_wait_freq_hw_hop_done(void)` | `phy.h`, warm reopen and last PHY release |
| libphy callback | `void phy_set_tsens_power(bool en)` | `esp_phy/src/phy_override.c`. Portable coexistence replacement for the pinned weak definition arbitrates public and PHY power ownership |
| libphy | `void phy_param_track_tot(bool en_wifi, bool en_ble_154)` | IDF `esp_phy/src/phy_common.c` declares it locally. Shared PLL tracking |
| libbtbb | `void bt_bb_v2_init_cmplx(int print_version)` | `btbb.h`, initialize BTBB on first reference and after reset invalidation. Final release updates software ownership |
| libbtbb | `uint32_t bt_bb_get_cur_rx_info(void)` | IDF `ieee802154/driver/esp_ieee802154_dev.c` declares it locally. Read settled RX RSSI |
| libbtbb | `void ieee802154_txon_delay_set(void)` | Same IDF source declares it locally. Program the TX-on delay after reset |

Use translated pinned C headers for declarations they expose. Instantiate C fixtures
with the vendor source declarations for tracking, RSSI, TX-on delay and BLE reset timers. In an RV32 build, compare Zig
function types against those C signatures, including the BTBB signed `int` in the portable coexistence hook and C
`bool`. Check enum width and all PTI enumerators, adapter field offsets, size,
alignment, version and magic against v6.1 `esp_coexist_adapter.h` using `coex_abi.zig`.
Compare the BLE controller's existing coex registration table in BLE-bearing selections. Link every production-shaped
selection, compare the used externs with archive definitions and check the link map for
IRAM code and data closure. The pinned `coex_rom_data_init` already installs
`coex_pti_tab` in `coex_pti_tab_ptr` through `coex_rom_osi_funcs_init`. Confirm the
pointer width, relocation and RAM address. Leave table contents and pointer
installation vendor-owned. Require every bound entry in the pinned archive or ROM.
The two named status calls are present in the pinned `coexist_api.o` and call
the set/clear hooks for the same mask. The v6.1.1 shim is reference C glue.
Do not depend on behavior available only in v6.1.1.

### Vendor register writes

Use the pinned archive's store width and mask as the contract, including writes
through leaf helpers. RMW below means a 32-bit read, modification and store that
preserves bits outside the stated mask. Use the generated C6 definitions or
vendor source for field names. The offsets identify the pinned binary stores
where the vendor header does not publish a name.

| Hook and register | Full-width effect | Ownership and verification |
| --- | --- | --- |
| Both PTI setters, ZB `COEX_PTI` at `0x600a3070` | TX/RX setter RMWs bits 3:0. ACK setter RMWs bits 7:4. Each preserves bit 8 and all other bits | Resolve owns bits 8:0, with the arbiter reading the applied policy. Verify the requested scene and unchanged non-target defined bits before arming |
| Break hook, ZB `COEX_PTI` | Early return writes nothing. Launch branch writes the full word `0x000000ff`, then writes back only the previous low byte as a zero-extended word. Both writes clear bit 8 and bits 31:9 | K borrows the word with bit 8 at qualified zero. Resolve checks low byte, restores its own saved bit 8 and verifies bits 8:0 on either return. Bits 31:9 are unowned reserved bits and are never replayed |
| Break hook, ZB `COMMAND` at `0x600a3000` | Pinned `hal_ieee802154_coex_break_notify` returns without writes when bit 18 of `TX_CCM_SCHEDULE_STATUS` is set. Launch branch stores full `0x00000041` then `0x00000045`. Other bits are zero. The hook writes no DMA address or event-clear register | K is sole command producer. The executor pins recovery DMA, fences launch routes and verifies fresh post-call quiescence and latch settlement. The register bench samples the status word immediately before the hook. The IDF C6 header names the word and leaves bit 18 unnamed |
| `coex_hw_timer_freq_set`, `MODEM_LPCON.COEX_LP_CLK_CONF` at `0x600af008` | Two RMWs replace bits 3:0 (source) and 15:4 (divider minus one). Preserve bits 31:16 | Common arbiter owner grants pre-init access. Verify source/divider, retain during live callbacks and restore the prior defined fields after timer retirement |
| `coex_hw_clear_reg`, `MODEM_LPCON.CLK_CONF` at `0x600af018` | Sets bit 1 by RMW before clearing the arbiter bank and clears it by RMW on exit regardless of the incoming bit. Other bits are preserved | Common owner lends access only during sealed pre-init and reapplies its clock vote on return. Verify gate and preserved adjacent defined fields before publishing or unwinding |
| `coex_hw_clear_reg`, all aligned arbiter words `0x600af400..0x600af4d8` inclusive | Full 32-bit replacement. `0x600af49c=0x40000000`, `0x600af4a0=1`, `0x600af4c0=1`, `0x600af4c4=2`, `0x600af4c8=3`. Every other word in the span receives zero | Common pre-init owns the whole bank while no protocols or timers own it. Verify inactive sources before handing the bank to the scheme. No reset or bulk restore while a protocol owns it |
| BLE reset hook's `coex_hw_timer_*`, timer 4 words `0x600af440/444/448/44c` | Set RMWs source bits 29:28, PTI bits 27:24 and converted period bits 23:0 of `440`, and latency bits 23:0 of `444`. Enable clears bit 0 of `44c` then sets bit 0 of `448`. Disable clears `448` then sets `44c`. Other bits are preserved | BLE owns timer 4 under the arbiter lease and scoped reset permit. Check owned setup and no adjacent timer change. Disable and verify its inactive request before release. The cancel write issues the command. Retirement uses the persistent enable bit and requires the arbiter clock. A timer-only stop touches only those timer words. Verify no request can issue during reset and restore |
| BLE shared reset, `MODEM_SYSCON.MODEM_RST_CONF` | Guarded writes pulse `RST_BTBB` and `RST_BTBB_APB` at bits 18 and 17, respectively (ESP-IDF v6.1.1 C6 `modem_syscon_reg.h`). The proof mask comes from the written fields. Preserve other reset controls. Cold BLE clock setup pulses only BLE MAC/APB/timer/security reset fields under the same transaction | Common coordinator grants the pulse after affected owners park. Verify assertion/deassertion, restore BTBB and ZB MAC, and verify controller readiness before launch. The ZB-only reset path pulses only `RST_ZBMAC` |
| `ieee802154_txon_delay_set`, ZB `TXON_DELAY`, `TXOFF_DELAY`, `RXON_DELAY` and `TXRX_SWITCH_DELAY` at `0x600a3104/310c/3110/3114` | RMW the low 10, 6, 11 and 10 bits to `0x23`, zero, `0x32` and `0x7f` respectively. Preserve other bits | BTBB init or restore borrows these fields under the verified park and ZB clock lease. Resolve restores them after ZB MAC reset. Reapply and check all four fields before allowing ZB launch |
| BTBB init, shared ZB baseband timing word `0x600a2010` | BLE delay setup RMWs low 13 bits. The subsequent ZB delay write preserves bits 20:0, clears bits 23:21, and sets bits 31:24 from its delay argument. It is not a write of only the upper byte | BTBB owner has temporary whole-word authority during init or restore with affected launches barred. Verify the combined word and ordinary second-acquire preservation |
| Direct `bt_bb_v2_init_cmplx` writes at `0x600a08fc/0x600a2014/0x600a200c` | The blob writes bits 15:8 with `0xc8`, bits 23:16 with `0x0c`, and bit 7 with zero, respectively. Preserve other bits | Quiescent BTBB init or restore owner. Verify bits 14:8 of `0x600a08fc` on standalone restore and bits 15:8 on live restore. The register bench records bit 15 before and after the blob write. The public TRM and IDF register headers do not define that bit. Verify the remaining programmed fields before launch |
| `bt_bb_v2_tx_set` in the first BTBB init tree at `0x600a200c/0x600a2008/0x600a2018` | 32-bit RMW sets bits 11:8 of `200c` to 1 and bits 22:17 of `2008` to zero for the init argument. Two RMWs at `2018` set bits 15:8 to `0x28` and bits 7:0 to `0x0a` | Quiescent BTBB init or restore owner. Check the programmed fields and preserved bits |
| `bt_bb_tx_cca_period` in the first BTBB init tree at `0x600a20b8` | First 32-bit RMW clears bits 30:20 and sets bits 30:23 from `(a0 - a1 - 5) & 0xff`. The next RMW replaces bits 19:9 with the masked shifted `a0 - 5` value minus `0x200` | Quiescent BTBB init or restore owner. Check the programmed fields and preserved bits |
| `phy_xpd_tsens` → weak `phy_set_tsens_power`, `APB_SARADC.APB_TSENS_CTRL` at `0x6000e058` | Pinned 32-bit RMW with mask `0x00400000` (`TSENS_PU`). Shutdown requests zero. Also called on PHY temperature startup | The PHY and public temperature HAL share the PHY mutex and power ownership under it. In portable coexistence images the port's weak-symbol override keeps bit 22 high while the public sensor owns it, and applies the PHY request otherwise. Last modem releases only the PHY request. Preserve other fields |
| `tsens_read_init_new`, `PCR.TSENS_CLK_CONF` at `0x60096088` and `APB_SARADC.TSENS_CTRL2` at `0x6000e05c` | 32-bit RMWs set bit 22 and clear bit 23 of `TSENS_CLK_CONF`, then set bit 15 of `TSENS_CTRL2`. Other bits are preserved | PHY adapter and public sensor serialize on the PHY mutex. Keep the publicly owned clock and continuous configuration through the last modem's shutdown |
| `tsens_dac_cal_new`, analog I²C SARADC slave `0x69`, register 6 | Indirect 8-bit masked analog write to bits 3:0, preserving bits 7:4 | The PHY mutex also covers this range change. Reapply the public HAL's fixed range and existing settle requirement before the next public sample if PHY calibration changed it |
| Direct `phy_xpd_rf` stores during `phy_close_rf_` | 32-bit RMW clears bit 1 at `0x600a981c` and bits 31:28 at `0x600b0154` | Last PHY owner after all RF users retire. Keep PHY clocks until close returns and retirement is verified |
| `phy_wifi_enable_set` at `0x600a981c` | 32-bit RMW sets bit 1 on Wi-Fi PHY enable and clears it on disable. Preserve other bits | Wi-Fi PHY flag owner under the PHY mutex |

The public C6 temperature HAL takes the PHY mutex before its existing short
analog/IRQ guards and holds it during configuration and sample reads, never
across a wait. Each configuration, its own or the restore after a PHY path,
records its time under the mutex. A read samples under the mutex only once the
latest configuration has settled. Otherwise it releases the mutex, sleeps
through the scheduler for the rest of the settle time, rounded up to whole
ticks, and checks again, so a configuration made during the wait restarts it.
A successful public init owns continuous power for the
boot and leaves the first settle wait to the first read. The portable coexistence callback runs under
the calling PHY path's lock and does not take it again. Keep the public
configuration valid when returning from PHY calibration, tracking and shutdown.
Retain the temperature HAL's existing cache and task context constraints.

The PHY paths restore, and so restart the settle time, only where the PHY may
have reprogrammed the sensor: the first modem's enable, a PHY tracking pass
(from the tracking timer or an overdue group at a later modem's enable) and the
last modem's disable. Another modem's enable with no tracking due leaves the
configuration alone. The tracking timer and an overdue-group pass run on
independent phases, so the two can fall within one settle time of each other.
Every pass stamps each enabled group, so after either one no group is due again
for a tracking period, which is far longer than the settle time. In steady
operation a read therefore waits at most about three settle times plus
scheduler latency: one for the configuration before it and one for each of
those two passes. It waits one more when a failed restore leaves the read to
reconfigure the range. A read has no upper bound only while the application
keeps powering the PHY up and down, with the first enable or the last disable
recurring within each settle time.

Before the scheduler starts, no parked reset can run, because BLE refuses to
start without it, and no PHY tracking pass can run. The temperature HAL then
skips the PHY mutex, which needs the scheduler, and polls through the settle
wait.

BTBB configuration belongs to the shared baseband owner and stays valid for the current reset generation.
Private RF/PHY tuning belongs to the PHY mutex owner and stays programmed while
the corresponding modem flag is live. Live scheme timer writes belong to the common
arbiter owner, except the reserved BLE timer. Any store into another owner's
fields, a command or DMA write outside the owned producer, or a shared reset
outside the admitted transaction fails `bench_coex_register_ownership`.
Record asynchronous status and write-only actions using process, request and
latch evidence. The inventory excludes indirect and ROM writes
that no bench exercises.

### Cache-off execution

On the C6 portable coexistence target, claim the required archive member input sections in IRAM
before the image-boot linker script's flash `.text*` wildcard. The portable
slot-29 interrupt enters `dispatch_interrupt`. Keep that closure resident and
place the separate foreground dispatch, admission, match and lifecycle paths in
flash.
In every 802.15.4 coexistence image with Wi-Fi, keep `wifi_log` in IRAM and leave its OSI `_log_writev` slot
null so that the failed `pp_post` path returns before dispatching logging. Include both
`.text.esp_coex_ieee802154_*_pti_set` sections, `.text.coex_ieee802154_pti_get`,
`.text.coex_pti_get`, both `.text.hal_set_IEEE802154_*_pti` leaves,
`.text.esp_coex_ieee802154_coex_break_notify` and
`.text.hal_ieee802154_coex_break_notify`. Include any other reachable
`.text*` such as BTBB delay setup, and keep `bt_bb_get_cur_rx_info` in its
existing IRAM location. Put the PTI table, adapter, recovery state, callback
targets and all referenced constants in internal RAM. Allow direct on-chip ROM
only after verifying its reachable instructions and data against the C6 ROM map.
Pass only the fixed, checked IDLE, LOW and MIDDLE inputs. The invalid-enum path
in the pinned `coex_ieee802154_pti_get` logs, so prove it unreachable from both PTI
setters at every coexistence call site.

K's recovery PSDU is written only at initialization, into its own static slot,
with security disabled and no ACK requested. Its bytes must remain unchanged
after initialization. Enhanced read-back applies to bytes Resolve writes at
launch. It does not apply to the K recovery slot.

Replace the portable coexistence adapter's `esp_timer_get_time` slot with an IRAM C-ABI callback
that samples SYSTIMER unit 0 directly using bounded coherent reads and returns
boot-relative integer microseconds in the existing epoch. It reaches no logger,
allocator, lock, scheduler wait or flash. While K owns the callback, capture its
first returned value and enforce a finite poll-call budget, including stalled and
invalid samples. If the first sample fails, use the last valid value as the local
baseline and latch a fault. On the next poll after failure, or when the budget is
exhausted, return the baseline plus four microseconds. This makes the pinned poll
execute STOP and restore PTI. Keep that sentinel local to K. It must never feed public
timestamps or scheme timers. Establish the call cap from an audited per-call cycle
bound and table 5 slack. Failure goes through post-call isolation before release. Poll exhaustion is
a K overrun if the public clock still advances. See the
[public-clock rule](esp-ieee802154.md#clock-fault-rule) for the post-overrun
clock check and fault publication.

Audit reachability in each linked pair and triple image, including Debug and ReleaseSmall.
Roots are the entire masked portable executor and ISR, its helpers and indirect
hooks, and coex paths run by the Wi-Fi/BLE IRQs or masked port callbacks, including
the BLE reset hook and its `coex_hw_timer_*` calls. The C6 TRM, System and Memory
(Modules/Peripherals Address Mapping), and ESP-IDF C6 modem clock headers identify
the clock and address context. The timer command sequence comes from the archive
and the ESP-IDF BLE reset hook. The arm and stop readback transition comes from
hardware sampling. Check code, relocations, compiler
helpers, jump tables, ROM continuations and indirect adapter/NPL/OSI callbacks.
Every reachable path must stay in internal RAM or verified on-chip ROM with
resident data and no logging. Keep scheme init, status, vote, PHY and BTBB task
work out of the masked executor. Defer any task-only hook before entering a mask.
Retain cache-off placement for application notification hooks and context under
the base contract. Reject qualification if an indirect target or bounded recovery
path cannot be verified.

The coexistence linker maps read-only data from the pinned Wi-Fi scan, ioctl,
and designated management archive members to flash, along with the software
AES tables used by the flash-resident WPA code. It also maps the constants of
designated `libnet80211`, `libpp` and `libregulatory` members that place no code in RAM
and whose constants no RAM-resident section refers to, and those of OpenThread's archive,
which runs from flash as a whole.

On C6 image boot, place function-local string pools from libpp, libnet80211,
libphy, libcoexist and libwpa_supplicant and Wi-Fi log formats in mapped
flash. Keep pools with resident table or diagnostic references in RAM,
including the format at the failed pp_post call and wifi_log's own strings.
The remaining resident references to flash formats pass addresses in a3 to
wifi_log. The null OSI slot at offset 336 makes it return before use. Recheck
the archive relocations and argument flow when updating the blobs. Zig
constants stay resident. The paired placement walk follows the IRQ, TX,
resident task executor and wake callbacks without task exits. The pinned
invalid-priority call described above is unreachable. No flash data edge is
exempt.

For foreground 802.15.4 operations, check every relocation in each function
that masks interrupts, including references before the MIE clear. Follow
all callees and their data through RAM and flash, including jump tables.
Do not follow a call to `hal.radio.init`: it can block on a mutex, so it may
only be called with interrupts enabled.
Even when foreground code can execute from flash, no such path may reach
the relocated Wi-Fi code range or the mapped vendor strings.

`with_portable_ieee802154_coex_options` selects Wi-Fi code for flash per image.
All flags default off. Following ESP-IDF v6.1.1 esp_wifi/linker.lf, `power_save`
moves .wifislpiram, `receive` moves .wifirxiram, `hot_path` moves .wifi0iram
and `extra` moves .wifiextrairam. The shared .wifislprxiram needs both
`power_save` and `receive`, and .wifiorslpiram needs both `power_save` and
`hot_path`. Both border routers choose power_save, receive and hot_path, trading
sleep current and Wi-Fi throughput for SRAM. Thread carries far less than
Wi-Fi either way. Some vendor functions mask interrupts through
wifi_int_disable for a few instructions, ppTask among them. From flash each
of these sections can add a few cache line fills to the 802.15.4 interrupt
latency, as those in vendor code that always runs from flash do. Keep the remaining vendor IRQ sections
resident. Debug coexistence builds retain
symbols and use size optimization for the common code. The BLE-only pair HAL
uses checked optimization. In Wi-Fi coexistence images the HAL also uses size
optimization to fit both vendor IRQ closures and the shared heap in SRAM.
Qualify timing with the same firmware configuration that is used on air.

## Shared patterns

The C6 MAC and RF arbiter execute requests, PTI and shared antenna grants in hardware.
The MAC still handles DMA, CCA→TX, legacy ACK and sender ACK turnaround. Firmware and
the coexistence blob choose priorities and Wi-Fi/BLE scheme, then service abort latches.
Software builds enhanced ACKs and schedules the existing CSMA, response and watchdog
roles. See the [ESP32-C6 Series Datasheet, Product Overview and functional block diagram](https://documentation.espressif.com/esp32-c6_datasheet_en.pdf),
IDF
`docs/en/api-guides/coexist.rst`, RF Resource Allocation Mechanism and Coexistence Policy,
and C6 `soc/ieee802154_reg.h`, `COEX_PTI_REG`, `COEX_ARB_DELAY` and abort counter fields.

Reuse [ESP interrupt routing](interrupts.md), [ESP radio callback guards and shared
timer lifetime](esp-radio.md#invariants) and [portable consumer contracts](ieee802154.md#contract-across-consumers).
Correlation, result credits, buffer lifetime, liveness errors and coalesced notification
stay as specified there. The [common lifecycle](esp-radio.md#invariants) and
[ESP MAC entry rules](esp-ieee802154.md#4-entry-points--phases) reference the portable coexistence
selection, replacement tests and guards defined here.

## Evidence

With 802.15.4 receiving through association, the station often misses WPA2
message 1. The blob's handshake timer expires and the second association
succeeds. Sleeping the enrolled radio from connect through connected lets
the first handshake succeed. Restricting receive aborts to ACK timeout and
ACK coexistence break as in the IDF receive setup does not recover the first
handshake. In ESP-IDF v6.1.1, Wi-Fi with active 802.15.4 fails to associate
without BLE. With BLE also present, it associates on the first handshake.

**RX break hold and connect pause, bench diagnostics on the C6.** Each class below comes from diagnostic builds, not qualification
runs.

- With the immediate restart, break service took a large share of the CPU
  while Wi-Fi was active. A 1 ms hold cut that share to a small one and
  left no deaf RX interval in the listening samples.
- With reason 7 masked as in IDF, the owned-RX terminal watchdog faulted
  the arm (`site=terminal_watchdog phase=R role=rx`).
- With the hold or the mask, association under the former `.keep_active`
  policy mostly ran to its retry limit in the triple image, and in the
  Wi-Fi pair it failed on every rejoin. With the immediate restart, it completed in both. The
  handshake failures appeared only in builds without the break storm.
- Withholding the 802.15.4 status bit until the station connected did not
  recover association. The triple failed on handshake timeouts, and in the
  pair the reconnect scans found no AP.
- The pause with the hold associated on every attempt. Those attempts
  still failed other link bounds, which remain open for qualification.
- Scans took longer with the status bit set than with it withheld,
  whether 802.15.4 was paused or not.

**Build and host.** Run `zig build test` in `port/espressif/esp` for the radio
selections, linked negative placement fixtures, Wi-Fi init with RX active,
the shared arbitration backstop panic, atomic timer close, and the final join,
clock readback and backstop panic probes. The examples' `test-coex-ieee802154` step links the portable pair
and triple images, checks their [driver stacks](#invariants) and rejects legacy, wrong-layout and non-C6 selections.
The portable event fixtures exercise the reducer and lifecycle contracts.
Test current versus retired break evidence, pre-SFD TX break, both ACK break directions,
ED reject, co-latched DONE, backoff and response cutoffs, callback refusal before
mutation, rollback and failed Close, and balanced votes in every start and
departure order. Verify the scheme stays active when one voter leaves the triple,
and verify callbacks, status and hardware timer ownership for each surviving pair.
Inject a K hook that starts the MAC after old retirement, reasserts the old abort bit,
or returns with DMA active. Assert new producer attribution and no ordinary terminal
or DMA reuse from K. Exercise a stalled clock, exhausted deadline, lost bit 8,
wrong PTI byte and fault quarantine. Check first and later common acquire, including
the scheme timer reservation, boot-resident ROM data, gate repair after pre-init
and BLE table readiness. Inject startup and stop failures before the pulse,
between assertion and deassertion, and during BTBB or ZB restore and route publication. Verify
successful rollback, nonzero-refcount restore and fail-stop behavior after unverified shared
failure. Exercise a reset request in D, I (including Sleep), R, B, A, C, T, W,
M and across K. Inject final END, ACK and measurement evidence around STOP.
Compare earned result order, ACK flags and borrowed-buffer identity across the
pulse, and prove no old timer, latch or DMA binding can reach the new arm.
Test a Pending ACK in W and co-latched with TX_DONE in C/T, with park ending
before, at and after its original cutoff. Assert the logical window is
recorded without hardware arming. Cover an existing window with a deferred
Receive on both sides of expiry, eligible and rejected RX END, live idle RX
and quiet I with idle policy enabled. Test grant counter rebasing, insufficient
RX credits, and unauthorized, expired and timer-only reset hook calls.
Suspend HCI send and ACL calls after admission, block receive on an empty queue,
and race queue delivery, timeout and overflow with close. Hold IRQ, HCI, NPL and
scheme callbacks across the fence. Verify backing state stays live until drain,
including when Wi-Fi and 802.15.4 hold scheme votes, and stale callers and
callbacks stay fenced after rollback and fresh startup. Test expired drains.
Reject scoring input with a missing peer selector on any active link.
Feed the scorer an underperforming link beside healthy ones and require failure.
Inject shared-release refusal with active DMA, pending latches and an undrained FIFO.
Assert that refusal changes none of the original ownership or results. Test later
successful task-context retry.

**Identity.** Apply [the base identity method](esp-ieee802154.md#invariants) to the
implementation and its parent built sequentially at identical paths with the same
toolchain, blob inputs and options. Enumerate every existing image without a selected
802.15.4 coexistence set, including non-radio, C6 Wi-Fi-only, BLE-only, Wi-Fi+BLE, legacy
and portable 802.15.4-only, plus H2 and C3 controls. Compare stripped ELFs and
flash images. When stripped ELFs match, the ESP image may differ in the embedded
ELF SHA-256 and the checksum and digest derived from it. Verify those fields
against their inputs and require all other flash bytes to match. Standalone portable C6 and H2
images include the peer watchdog correction for a verified STOP that reports
TX_STOP after software has already processed TX_DONE. Compare symbols and slot
disassembly for unexpected routes, blob changes or coexistence storage.

From `examples/espressif/esp`, the standalone 802.15.4 check compares the
802.15.4-only part of that enumeration with the change's parent:

```sh
zig build test-standalone-154-identity -Dstandalone_identity_base=HEAD~1
```

It builds ReleaseSmall and compares every image the examples build installs
for an example marked `portable_ieee802154` or `legacy_ieee802154` in
`examples/espressif/esp/build.zig`, on each board target it is built for, and
the HP images of `selftest_lp_ieee802154` and `selftest_lp_ieee802154_pmu`. The
loops that install those images add them to the step, so `-Dexample` narrows it
like any other step. Images with a coexistence set are excluded, since coexistence
changes them on purpose. The other images in the enumeration above (non-radio,
Wi-Fi, BLE and Wi-Fi+BLE, and the non-802.15.4 C3 and H2 controls) and the link fixtures of
`zig build test` are not part of this step. The base can be any Git revision
that builds every listed image; an image either revision does not build fails
the step. The step compares loadable ELF sections and flash payloads,
accounting for the verified ELF SHA-256 and its derived fields.

**Hardware characterization.** For an interleaved comparison with ESP-IDF v6.1.1,
use matched hardware, peer traffic, channels and start order. Retain the measured
delivery, latency and loss in the bench evidence for each start order.
Apply the link criteria under Qualification inputs and scoring.

**Hardware qualification.** Use the existing dual-radio images
`selftest_coex_wifi_ble.zig` and `selftest_coex_udp_loss.zig` for start order and
traffic/reporting patterns. Reuse the sequence-tagged sender/receiver exchange and
ACK probes from `ieee802154_bench.zig` with an ESP32-H2 or nRF52840 peer.
Use serial, display or an existing radio reporting channel for logs and peer sequence
summaries without extra wiring. Tag run, direction and sequence. Collect offered load,
unique deliveries, ACK/start/terminal and loss accounting, loss bursts, latency and
max service gaps. Read back endpoint summaries after a bounded run defined by the
qualification workload. Missing or incomplete evidence fails qualification.
Each image that offers Wi-Fi echoes runs in a session interleaved with its
Wi-Fi-only control, and the session also needs the control comparison's PASS under
[Wi-Fi echo loss against a Wi-Fi-only control](#wi-fi-echo-loss-against-a-wi-fi-only-control).

| Image | Run | Pass |
| --- | --- | --- |
| `selftest_coex_wifi_ieee802154` | Wi-Fi STA scans, connects and exchanges UDP sequence probes through an AP while 802.15.4 exchanges acknowledged end-device frames and Pending response traffic. Run both start orders, including cold Wi-Fi init during live RX. Stop and warm-start Wi-Fi during live RX | Both links make progress within their protocol timing limits and account for every loss. A Wi-Fi echo lost without a recorded cause is counted for the control comparison instead, and ten in a row fail the attempt. Wi-Fi cycling and 802.15.4 disable/re-enable preserve the surviving link. All results and register writes are accounted for |
| `selftest_coex_ble_ieee802154` | Observe BLE advertising and exchange connected data during the same 802.15.4 workload. Run both start orders, including BLE start during Sleep and during active work. Cycle the BLE controller during live RX, then exercise advertising stop and disconnect/reconnect | The peer observes advertising and connected traffic within their Bluetooth timing limits. Sleep stays idle. Live work resumes or settles under the park rules, with verified BTBB/ZB restore and bounded interruption. The controller reports advertising active before stop and idle through the activity-only pause, with the same HCI session on resume |
| `selftest_coex_wifi_ble_ieee802154` | Run every start order above. Exercise STA scan, connection and connected UDP traffic with BLE advertising and connected exchanges while the 802.15.4 end-device and Pending workload is active. Cycle each protocol while scoring the surviving pair, including BLE controller stop/start with Wi-Fi traffic and live RX. Rejoin and score all links again | Each link meets its timing and loss-accounting criteria during triple operation and departure/rejoin, with unexplained Wi-Fi echo loss judged by the control comparison. Restore and progress checks pass across shared reset. Verify scheme votes for each surviving subset, with no unaccounted result, missed ACK credit, leaked ownership or stuck producer |
| `bench_coex_register_ownership` | Trace the listed shared writes in every start order, across live reset and restoration, during protocol Disable, pre-init rollback, final timer retirement and fresh acquire. Run both K branches in ordinary service and final Close, starting with each restorable bit-8 setting. Record CCM status before TX, after launch and at the hook, so a missing launch distinguishes an already-set bypass bit from one set during TX or STOP. Initialize the public C6 temperature sensor and continue reads through last-modem shutdown. Repeat every K case with the instruction cache suspended around K. Delay break service so K entry lands 100 µs before, `k_budget_us`/2 before, and 50 µs after the settled frame's terminal. Record K time per branch and cache state | Observed writes match the address, width, mask and owner ledger. Keep the arbiter gate through final timer and request readback. Score the failed pre-init, each final retirement and each fresh acquisition in separate trace windows. Verify the fresh opening precedes its close and reject any reopening after a scored close. In both K branches bit 8 is zero during the call and bits 8:0 match the saved policy before release or rearm, with no PPDU or late DMA. With public TSENS ownership, bit 22 stays set through PHY shutdown and readings continue under the shared lock. A PHY-only sensor follows the PHY power request. Every delayed case runs and verifies K, with zero skipped or failed recoveries. Each delay bucket is reached in both branches. The largest K time is at most `k_budget_us` |
| `bench_coex_shared_reset` | Request BLE start, BLE stop and shared reset at each portable phase and around END, ACK, STOP, K and Pending expiry boundaries. Include W and co-latched C/T TX_DONE plus Pending ACK, a deferred Receive behind an expiring window, and quiet I with idle policy enabled. Include Disabled, Deinit, Sleep, active RX with Wi-Fi traffic and quarantined D. Inject failed retirement, reset readback, restore and rollback | Verify retirement before pulse, both reset edges, explicit BTBB restore with an incumbent lease and ZB policy readbacks before rearm. Preserve earned results and the original ACK deadline and flags. Check interruption against the original budget, where any lateness fails qualification, and that no step passed the backstop, promotion of deferred Receive before ordinary RX when due, no spurious RX start from idle policy, and fresh DMA identity. Verified local recovery defers admission until RF cleanup. Unverified retirement or restore panics |
| BLE transport retirement in `bench_coex_shared_reset` | Overlap BLE stop and incumbent reset with HCI command/ACL submissions, a blocked receiver and active IRQ, NPL and scheme callbacks. Run with both surviving protocols generating traffic. Exercise failed drain, verified rollback and restart | The HCI fence rejects new work and wakes the blocked receiver. Both trial tasks observe closure before the reset exit boundary, and the receiver returns before its queue timeout. Admitted work retires within the frozen pre-park budget or, after the park, within the applicable budget, and any lateness fails qualification. A BLE drain that reaches the backstop panics before the pulse. No stale packet or callback reaches retired state or the replacement session. Verify BLE-local IRQ, timer and worker retirement and continued survivor progress while BLE dispatch is sealed |

Establish isolated and contended measurements under matched channels, traffic, peer
placement and power. Use IDF's qualitative matrix to choose scenarios. Record
the offered-load schedule, run length and scored intervals with the bench evidence. Force and observe classified breaks, verify held ACK flags and
sequence/terminal accounting, and rerun the base close, turnaround, ramp, CCA/ED
and watchdog probes under the same competing load. Capture both K branches in
service and Close. Prove fresh post-hook retirement and no PPDU or stale DMA
attribution with peer traces. Exercise both PTI setters, and K with the
instruction cache suspended around it, with the installed adapter clock. Record
K's entry-to-retire time in each branch and cache state, and in the triple image.
Run with the highest application priority busy and verify PHY refresh, scheme
service and every active link against their budgets. Record bench-task gaps of
10 ms or more at the lowest application priority, and the per-operation masked
maximum of timer arm, heap and RNG.
Unobserved required break cases leave the set unqualified.

### Qualification inputs and scoring

Build `bench_turnaround` with `-Dcoex_154_peer=true` and select its peer role.
Build `selftest_coex_ble_peer` with `-Dcoex_ble_echo=true` to return notification tags.
The DUT timestamps each received ACL packet at the controller callback.
The echo central uses the ESP-IDF v6.1.1 NimBLE defaults (30–50 ms connection
interval, zero peripheral latency and 2.56 s supervision timeout). See NimBLE
`ble_gap.c:ble_gap_conn_params_dflt` and `host/ble_gap.h`. The ESP-IDF
coexistence guide's *Coexistence Strategies* section describes automatic RF
slicing and supplies no shorter connection interval for this workload. The DUT
reports negotiated parameters at connection and on updates. After the first
subscription, the peer pins the advertiser address and type. It accepts the
next advertising sequence or sequence zero from that same advertiser after a
DUT restart.
Use `-Dcoex_ieee802154_first=true` for pair order and `-Dcoex_start_order`
for a triple permutation in the lifecycle table. The `-Dcoex_bench_peer=wifi|ble`
option chooses a companion for pair-specific diagnostic benches. The shared
reset bench defaults to BLE and also accepts `wifi` and `wifi_ble`. For both
Wi-Fi selections, a separate task offers UDP traffic throughout the test.
Entry and return are recorded in the lifecycle owner. At entry, check the
age of the last matching receipt against its one-second budget. A reset
without a BLE restart and an explicit BLE stop require a vendor UDP submission
inside the half-open operation window and a matching receipt by the offer's
original cutoff. AP scheduling and Wi-Fi power saving can put the reply after
return. These transitions arm their offer at entry.

For an incumbent BLE restart, require continuity. At entry, the lifecycle
owner snapshots the worker's pending offers under the interrupt mask.
The worker accounts for each using its original tag, submission and deadline.
Each must complete on time or have a recorded loss cause. The vendor can
service Wi-Fi work during lifecycle waits. Continuous access is not guaranteed.
ESP-IDF v6.1.1 `components/bt/controller/esp32c6/bt.c:esp_reset_modem`
uses the high-priority coexistence timer 4 request and pulses modem reset on
BLE startup. The port arms timer 4 after restoration and raises the restart
owner above the UDP offer worker while it is runnable. The bench keeps that
priority and the peer's ACK stimulus timing. In-call submissions and matching
echoes remain diagnostic. The worker uses the regular 100 ms UDP offer cadence
and keeps at most one unresolved ARP probe. The port
timestamps vendor entry at the masked SYSTIMER check immediately before
`esp_wifi_internal_tx`. A distinct offer and matching receipt must follow
an observed live RX arm within one observation window. With a station
connected the arbiter breaks RX through each Wi-Fi slot and an RX break
hold follows each break, so the bench waits for phase R with an armed
producer for up to the slot's loss window for a maximum-length frame,
widened by its measured excess, plus the admission allowance and the poll
allowance: 57.0 ms (`max_frame_window_us`) + 2.5 ms
(`unexplained_width_us`) + 10 ms (`mac_admission_us`) + 25 ms
(`WifiStartup.poll_allowance_us`) = 94.5 ms (`rx_live_wait_us`), before
`t_svc` and RX ramp as in
[Fair time-sharing with a connected station](#fair-time-sharing-with-a-connected-station).
A hold does not count as an arm. The worker retains tags
through their original observation windows. After portable retirement,
require a fresh offer and matching receipt. In the triple, run
the ACK stimuli with BLE already enabled. Verify the old HCI session rejects
commands and the replacement returns a successful Read Local Version result.
The no-pulse exhaustion trial precedes controller startup.

Every pair or triple image that scores link progress takes separate peer
selectors for the links under test. Use `-Dcoex_wifi_peer=<IPv4>:<UDP port>`
for the Wi-Fi echo endpoint with the existing STA SSID/password and DHCP
inputs. Use `-Dcoex_ble_peer=<echo peer ID>` to select and validate the
advertiser/connection peer, and `-Dcoex_ieee802154_peer=<short address>`
to select the acknowledged frame peer on the workload's PAN and channel.
Use a distinct `-Dcoex_run` tag shared by the DUT and the peer probes.
Reject a report with a mismatched peer, run, protocol, direction or interval.

Set `-Dcoex_isolation` to `wifi_only`, `ble_only` or `ieee802154_only` to
select the link for an isolated characterization, or `contended` to exercise
the selected protocols together. In an image that offers Wi-Fi echoes,
`wifi_only` is also the Wi-Fi control of the qualification comparison and runs the
contended Wi-Fi offer schedule (see
[Wi-Fi echo loss against a Wi-Fi-only control](#wi-fi-echo-loss-against-a-wi-fi-only-control)).
Grouped builds include the self-tests that
support the isolated link. Selecting an incompatible self-test by name fails
at build time. ReleaseSmall images check RAM placement for the scheduler and
linked radio adapters, and require the BLE controller and heap tables when
the image exercises BLE. The BLE startup allocator's default table and
callbacks are resident even before a backing heap is installed.
The frozen lifecycle schedule identifies the
links expected to be active in each scored interval, including surviving links
while another protocol is off. Apply association survivor requirements only
to links scheduled active at association with an eligible opportunity.
Wi-Fi-first cold start scores association and DHCP before 802.15.4 init.
Rejoin exercises the association pause with the incumbent MAC active.
Apply BLE survivor scoring at the first eligible stage after BLE is
scheduled active, including rejoin. Score Wi-Fi scan, association and DHCP
against a separate completion deadline for each stage. Capture completion timestamps
in the Wi-Fi event and lwIP status callbacks. Set the idle-RX policy off for
the Pending workload in both pairs and the triple. Score the other scheduled links
under the rules below. After cold start and Wi-Fi rejoin, score
the first two UDP probes as a separate `startup_wifi_udp_echo` stage within
the regular offered load. Score each startup offer through its own observation
deadline, even after steady offers begin. Retain the cohort tags through those
deadlines. This captures first-exchange costs while other active radios
continue their scheduled traffic. Before the first probe (sequence 0), the
Wi-Fi workload resolves the echo peer's next hop for at most one observation
window, requesting ARP at the qualification offer cadence, so the first echo
measures the echo path rather than neighbor resolution. If the neighbor is
still unresolved, the workload holds
unicast probes in a bench queue during neighbor resolution and retries pending
ARP at the qualification offer cadence. It submits queued probes only with a
resolved neighbor and before each probe's original cutoff. A queued offer
still needs a matching echo within its original observation window.
Determine expected activity from that schedule
before observing traffic. A failed start or missing report cannot remove a link
from scoring. Include reset interruption and survivor progress in departure
and rejoin scoring.

In `bench_coex_startup_admission`, the timer-only stop stimulus uses the
same timer arguments as IDF v6.1.1
`components/bt/controller/esp32c6/bt.c:esp_reset_modem`. The pinned
`coex_hw_timer_tick_get` converts its period using the active COEX LP
source and divider. The bench records the gate, clock, configuration and
latency words and samples ENABLE and CANCEL across the arm and stop, over
multiple LP clock edges within the programmed period. The IDF hook supplies
no arm readback contract and the archive supplies no meaning for CANCEL bit 1.
The stop test requires an observed enabled-to-disabled transition and
unchanged shared registers.

Use `zig build coex-elf -Doptimize=Debug -Dexample=<name>` to inspect a
coexistence ELF without packaging an app image. Wi-Fi coexistence images
use a size-optimized Debug link with symbols to fit the radio archives and
probe evidence in SRAM. The normal install step checks the packaged image
against the app partition capacity.

Use `-Dcoex_admission_after_deinit=true` to exercise the admission sequence after
the bench deinitializes a never-enabled portable handle. It starts the peer,
reinitializes the portable handle and exercises both links.

Use `-Dcoex_qualify=true` to score a run.
The three-radio bench uses DHCP and UDP probes. Its lwIP build omits TCP to
fit the factory app partition.

Each expected protocol and direction
with a scored opportunity must deliver at least once per scored interval,
including surviving-link intervals. A link with no
reserved offer in a startup stage is unscored for that stage for
delivery, gap, latency and progress. Log `no_opportunity` and check its health
in the next eligible stage. Log the whole 802.15.4 association stage as
excluded. Every missing scored delivery needs a recorded,
sequence-specific cause, except a Wi-Fi UDP echo, whose unexplained loss is
counted for the control comparison and fails the attempt only as the tenth in a row.
Service gaps and individual latencies have the limits below. The median,
nearest-rank p95 and longest loss burst are diagnostics. Before traffic, the
image validates the peer selectors for every expected link.

- **BLE connected echo.** Bluetooth Core Vol 6 Part B §§4.5.1–4.5.2 defines
  connection events and supervision. Use the interval, Peripheral latency and
  supervision timeout from the successful HCI connection and update events.
  Timestamp these events at controller receipt. Apply the limit in force when
  each echo was offered and enforce service gaps across parameter updates.
  For the unsubrated connection, reserve two attendance periods of
  `connInterval × (connPeripheralLatency + 1)` for a notification and echo.
  The service gap is the supervision timeout less that reserve. The echo
  latency uses the smaller of that budget and the one-second observation
  window. These are bench service requirements based on the connection's
  timing, since link supervision measures valid Link Layer packets.
  [Bluetooth Core Link Layer](https://www.bluetooth.com/wp-content/uploads/Files/Specification/HTML/Core_v6.3/out/en/low-energy-controller/link-layer-specification.html)
- **BLE discovery and subscription.** Vol 6 Part B §§4.4.2.2.1, 4.4.3,
  4.4.4 and 4.5 supply the timing model. The peripheral advertises every
  100 ms plus up to 10 ms `advDelay`. The central scans in a 30 ms
  window every 60 ms. The bench budgets one opportunity on each of the three
  primary channels, scaled by the scan duty cycle, using the longest
  advertising event spacing plus one scan interval per opportunity. Score
  the advertising report and CCCD write using their controller receipt times. This
  gives a discovery deadline of 1.02 s. For subscription, add the same
  calculation for the continuous 10 ms initiating scan, six maximum
  requested connection intervals (50 ms each), and one requested supervision
  interval (2.56 s) for ATT discovery and the CCCD write. Arbitrary scan
  phase, collisions and coexistence preemption can still cause a timeout.
- **Wi-Fi startup.** The scan budget covers 14 channels at the ESP-IDF
  `esp_wifi_set_scan_parameters` default passive dwell (360 ms) plus
  home dwell (30 ms), covering the 120 ms active case, divided by the
  [scan coexistence term](#connect-pause-in-every-wi-fi-image) `s` = 1/2:
  10.92 s. The association
  clock starts at `Wifi.connect`, after the explicit scan and its results
  have been cleared. Budget 10.92 s for the connect call's internal scan,
  1 s each for 802.11 authentication and association, and 10 s for the
  WPA-Personal four-way handshake, for a total of 22.92 s. In the pinned
  C6 `libnet80211.a`, `ieee80211_sta_new_state` arms the first two timers
  and `cnx_sta_associated` arms `cnx_handshake_timeout` via the millisecond
  OS timer callback. The latter has a 10,000 ms WPA-Personal path and a
  separate 1,000 ms path. The station uses `WIFI_FAST_SCAN`, while
  `wifi_sta_config_t.failure_retry_cnt` is documented for
  `WIFI_ALL_CHANNEL_SCAN`. The bench calls connect again after each
  `StaDisconnected` during the stage, under the
  [bench rules](#connect-pause-in-every-wi-fi-image).
  The AP's association precedes key negotiation on the station. The
  supplicant's `wpa_supplicant_key_neg_complete` calls `wpa_neg_complete` on
  success. The firmware bench checks `StaConnected` against 22.92 s,
  measured from the original connect call. Hardware qualification requires
  first-handshake success.

  The pinned `cnx_handshake_timeout_process` reenters the station state
  transition and leaves the failed association. Identify
  association epochs by entry to key negotiation and
  handshake timer arm, cancel and dispatch, in a trace collected separately
  from the firmware verdict. Correlate WPA2 M1/M3 reception
  and M2/M4 transmission in the successful epoch by direction and replay
  counters. EAPOL retransmissions within an epoch are allowed. A timeout or
  a second epoch fails qualification. Incomplete attempt evidence fails even with on-time connected status.
  [ESP-IDF station connection phases](https://docs.espressif.com/projects/esp-idf/en/stable/esp32c6/api-guides/wifi-driver/station-scenarios.html#esp32-c6-wi-fi-station-connecting-scenario)

  Preserve the existing per-stage slot counts and one-byte sequence layout,
  with seven steady banks and two startup cycles. Keep
  the existing BLE reservation schedule, including the ordinary BLE-only
  survivor schedule when association excludes 802.15.4. In every stage,
  schedule the next shared offer one existing offer
  period after the actual reservation (about 0.903 s). With MAC work
  scheduled, BLE reserves once the MAC terminal is collected, or at once
  when the MAC offer was refused. The scan coexistence term lengthens the
  scan and association deadlines and leaves the offer period and tag
  capacity unchanged, including the 7 scan and 20 association slots. When a stage
  spends its bank and continues beyond the last reserved offer's observation
  window, stop delivery and receipt-gap scoring for all links at the end of
  that window, including progress from a receipt timestamped exactly at
  its end. Each submitted offer keeps its original observation window.
  Log one `bank_exhausted` line with the start and end of the unscored span.
  Drain submitted probes before starting the next stage.

  For DHCP, lwIP 2.2.1 `dhcp_discover` and `dhcp_select` start at 2 s.
  Budget the initial response slot for each, the subsequent 4 s
  slot for one retransmission, and `DHCP_FINE_TIMER_MSECS` (500 ms).
  This bench expects an early exchange on the local network. The client
  itself continues exponential backoff if the server does not respond.
  Add the address-conflict detection budget from lwIP `acd.c` and
  `prot/acd.h` (`PROBE_WAIT`, `PROBE_NUM`, `PROBE_MAX`, `ANNOUNCE_WAIT`,
  `ANNOUNCE_NUM`, `ANNOUNCE_INTERVAL` and one `ACD_TMR_INTERVAL` tick).
  [RFC 2131 §4.1](https://www.rfc-editor.org/rfc/rfc2131.html#section-4.1)

  The ESP-IDF coexistence guide's *Coexistence Period and Time Slice*
  section gives Wi-Fi longer priority slices during scan and connection.
  IDF `esp_ieee802154_util.c:ieee802154_set_txrx_pti` selects LOW for
  ordinary TX and RX. The portable MAC applies LOW to RX, standalone CCA
  and ED, and MIDDLE to TX launches (the CCA chained by CCA_TX_START
  included) and ACKs
  ([fair time-sharing](#fair-time-sharing-with-a-connected-station)). Wi-Fi DHCP follows association and uses the connected scheme.
  Its packets still compete with low-priority 802.15.4 work. Latch and
  grant-denial counter changes show contention. Timed ACKs and received
  responses between denials show that 802.15.4 regains the RF.

  For the coexistence matrix's Thread sleepy end-device profile, use the
  child-supervision margin for 802.15.4 service gaps during Wi-Fi scan,
  association and DHCP. Thread child supervision queues a parent message
  when the supervision interval elapses. The end device polls for indirect
  data and reattaches if the supervision check times out. ESP-IDF v6.1.1
  OpenThread `src/core/config/child_supervision.h` uses 129 s for the parent
  interval and 190 s for the child check. Reserve 129 s and limit the gap to
  the remaining 61 s. `src/core/config/mle.h` defaults the child lease to
  240 s and `DataPollSender::GetDefaultPollPeriod` schedules keepalive
  polls ahead of its expiry. The margin budgets contention between
  exchanges. Scan and DHCP use their ordinary stage scoring. Association
  applies the pause rules below. The arbiter supplies no
  protocol bound on how long it can deny RF during scan, association or
  DHCP. Bound startup offer-to-ACK and offer-to-echo latency by each offer’s
  observation window. Steady-state latency retains the MAC protocol bound.
  [Thread Specification](https://www.threadgroup.org/ThreadSpec)
  [OpenThread child supervision configuration](https://openthread.io/reference/config/group/config-child-supervision)
- **Association survivor scoring.** Run the Wi-Fi pair
  and triple across the existing start orders and rejoin. BLE follows the
  existing reservation and scoring rules for the links scheduled in the
  stage, including BLE-only survivor runs. A link with no reserved offer
  is unscored for that stage.

  Record the port's connect request, the first matching
  CONNECTING set, the first claim and verified quiet. Measure claim latency
  from the connect request and count every reopening after the first claim
  through StaConnected publication. The port freezes the qualification
  trace with the station state at the first StaConnected or StaDisconnected.
  The application callback reads the published connection timestamp. A
  disconnect first freezes a failed quiet trace. Require verified quiet before
  StaConnected, with zero intervening reopens or MAC faults. The count
  survives a fresh claim. Sequence transfer within a hold preserves its
  quiet proof. The bench uses publication order under the interrupt mask.
  Association Response and EAPOL receive timestamps are separate hardware
  evidence and do not set a cutoff for this bench check.

  Without the pause request, a reconnect can pass its scan and still reach
  the association cutoff, then 17.46 s, with no AP JOIN, CONNECTING set or
  claim. The pinned blob waits until around the first authentication response
  to set CONNECTING. Loss during authentication or association is a
  hypothesis without an air capture. With the MAC asleep from `Wifi.connect`
  through StaConnected, association completed on every run. The port
  therefore requests pause before entering the blob so it can protect the
  earlier exchange.

  Offer no 802.15.4 probes during the association stage.
  Log the whole stage as excluded for 802.15.4. Adjacent stages keep
  their ordinary scoring rules. BLE remains eligible at its scheduled reservation
  points. Scan and DHCP use their ordinary traffic and scoring.
  Demonstrate 802.15.4 recovery through the next stage's ordinary offers
  and scoring. Check for verified reopening after draining the first
  subsequent stage with a reserved 802.15.4 offer. A stage with no such
  offer leaves the recovery check pending for the next eligible stage. A missed pause, a fault outcome, a release or reopening before
  StaConnected, a missing clear or missing verified reopening after the
  handshake fails normal qualification for an incumbent. Exercise failure,
  verified stop and stuck-bit expiry
  separately. For stop, keep CONNECTING asserted and suppress clear so the
  release outcome is `stopped`. Warm-start the same handle and verify the
  next set pauses again. For stuck-bit expiry, provide no clear, stop or
  newer set before release. Require `expired` on the first eligible
  admission run at or after the current deadline and resumed service
  without a further Wi-Fi status call.
- **Wi-Fi startup and steady UDP echo.** The ESP-IDF v6.1.1 coexistence
  guide describes a TBTT-aligned connected period longer than 100 ms and
  gives the Wi-Fi/BLE connected 50/50 example. A slice raises arbitration
  priority. Dynamic preemption, AP scheduling and UDP provide no bounded
  echo or gap. Use the application's one-second observation window for both.
  Start the startup service window at the first UDP offer. The next cohort
  can begin while the first two offers are still waiting for their echoes.
  Score each cohort with its own tags and retain the original offer deadlines.
  These limits apply per attempt. The same guide states no per-frame loss
  bound, so the rate of echoes lost without a recorded cause is judged against
  the Wi-Fi-only control below, not per attempt.
  [ESP-IDF RF Coexistence](https://docs.espressif.com/projects/esp-idf/en/latest/esp32c6/api-guides/coexist.html#coexistence-period-and-time-slice)
- **IEEE 802.15.4.** Use IEEE Std 802.15.4-2020 MAC PIB
  `macAckWaitDuration` (54 O-QPSK symbols for legacy ACKs),
  `macMaxFrameRetries`, `macMaxCSMABackoffs` and unslotted CSMA-CA.
  One attempt budgets the maximum PHY frame, the ACK wait, and the worst
  backoff and CCA duration. With the workload's zero retry settings, a
  CSMA attempt includes the initial backoff of at most seven 20-symbol
  periods and an eight-symbol CCA. The benchmark adds bounded port
  admission and terminal settlement time. Settlement takes the base
  terminal deadline rows (launch lead, T and W each with `G`, Synchronous
  STOP) plus K and one polling interval. A terminal collected after that
  cutoff is still collected and scored within the offer's observation
  window, and fails the settlement check. Once the cutoff has passed,
  Wi-Fi and BLE service and the offer period continue while it is
  outstanding. The next 802.15.4 offer counts as refused until that
  terminal is collected, and its admission retries, up to the admission
  budget, do not service the other links. UDP and BLE submissions still
  follow terminal collection and
  the ordinary RX request (see the ordinary probe rules below). The service
  pass that collects the terminal submits them, timed from that submission.
  A steady offer's submissions still held at the end of its offer period
  are abandoned and logged, and those links do not score that offer. This
  happens only behind a terminal that missed its cutoff. Only a terminal
  missing through the window stops the run. A Wi-Fi stage offer uses its
  observation edge as the cutoff. It returns once admitted, and the stage's
  polls collect its terminal while Wi-Fi and BLE are serviced. The poll that
  collects it submits the offer's BLE probe, and the stage holds its next
  offer until then. The stage end abandons a BLE probe still held, and
  collects the terminal or stops the run before the next stage.
  Echo RX also budgets the peer's
  turnaround guard, admission and acknowledged response. Pending responses
  still need an SFD before the original Pending cutoff. The coexistence
  priority scheme gives no guaranteed grant interval. Use the one-second
  application service gap in steady operation. In steady intervals with the
  station connected, 154_rx instead follows the time-share limits of
  [fair time-sharing](#fair-time-sharing-with-a-connected-station), and
  the shared offers of those intervals take its jitter. For 154_tx, the
  exception is the scored
  interval after the bench stops BLE (controller deinitialized) while Wi-Fi
  stays connected. There the pinned C6 `libcoexist.a` runs a scheme with a
  102.4 ms period whose first 51.2 ms is a Wi-Fi slot with no 802.15.4 phase.
  Bench phase readbacks put the long 802.15.4 refusal runs in that slot.
  Refusal there is not deterministic, and the scheme gives no bound on a run
  shorter than the interval, so the interval bounds the service gap.
  802.15.4 must still deliver at least once in that interval within the MAC
  latency bound, and an interval refused throughout fails. Record denied,
  preempted and
  retired operations by sequence. During Wi-Fi startup a missing scored probe needs
  a matching coexistence abort or, for RX, a counter increase within its own
  exchange window. A stage-wide delta or an echo without ACK leaves the cause open.
  [IEEE Std 802.15.4-2020](https://standards.ieee.org/standard/802_15_4-2020.html)

Service progress and gaps use only completions in the half-open scored interval. Offers made
before a stage closes can still earn delivery and latency credit through
their observation windows. Qualification requires timed receipt evidence.
The network ends a Wi-Fi startup stage, so one can close before the latency
bound of every offer in it, and then no delivery is due inside it. If none
arrives inside a startup stage, the stage makes progress when every offer is
delivered on time after the close. As in any interval, a late delivery fails
the stage, and a lost offer needs its recorded cause even if another delivery
inside the stage makes the progress.

Characterization emits one `COEX summary` per selected probe link before
the final self-test verdict, including startup or scoring failure. It reports
eventual delivery, lateness against the same latency bound, loss, timing
unknown, median, nearest-rank p95 and maximum. Log excluded association
and `no_opportunity` stages without adding them to delivery denominators.
Unreached links print zero offers.

Peer summary retrieval uses a bounded retry of the same run and sequence
outside the scored intervals. The triple stops BLE and Wi-Fi after the
last scored interval while keeping the MAC enabled to retrieve the ledger.
Each page uses the IEEE Std 802.15.4-2020 MAC PIB default retry count as an
application retry budget. Each attempt budgets both control sends through
terminal retirement, the peer's ordinary turnaround guard and one polling
interval at each end. The DUT requires a request ACK and a valid locally
ACKed response for the page. It also observes matching responses while
settling a retry and reports matching responses that lacked a local ACK.
Missing Pending delivery still fails the scored interval.

### Wi-Fi echo loss against a Wi-Fi-only control

A Wi-Fi echo probe or its reply can be lost where the DUT has no per-frame
evidence. Bench evidence puts these losses on the downlink: the lost echo never
reaches the DUT's Wi-Fi RX callback, no pbuf or netif drop is counted, and the AP
logs that it received and echoed the probe. The loss is over the air or inside the
vendor Wi-Fi library (GAP-downlink), and its rate moves with air conditions from
one sitting to the next. A fixed per-attempt allowance is therefore either too
strict in noisy air or too loose in quiet air. Qualification instead compares the
session's unexplained Wi-Fi echo loss with a Wi-Fi-only control interleaved on the
same bench, and fails only if coexistence loses clearly more. The bar is meant to
be realistic: coexistence that matches its control within the margins passes in
any air, and a regression of a few percentage points fails.

**Scope.** Only Wi-Fi UDP echo losses with no recorded cause enter the
comparison. Every other rule stays as it is.

| Loss or limit | Rule |
| --- | --- |
| Wi-Fi UDP echo, startup cohort or steady interval, lost with `cause=unknown` | Logged per sequence and counted in the attempt's tally. Judged once per session by the comparison and the determinism check below. Fails the attempt only through the consecutive-loss limit |
| Wi-Fi UDP echo lost with a recorded cause (submission rejected, ARP expiry, vendor timeout, link shutdown, peer failure notice) | Unchanged: the cause accounts for it. Counted as `classified` and left out of both arms' rates |
| Any BLE or 802.15.4 loss, including peer ledger and Pending results | Unchanged: each needs a sequence-specific cause, and one unexplained loss fails the attempt |
| `bench_coex_shared_reset` retained Wi-Fi offers | Unchanged: no unexplained loss. It may later be judged against a control too, once its unexplained losses are shown not to be deterministic: they must scatter across sequence positions and attempts, not repeat at the same reset point |
| Wi-Fi service gap, echo latency, per-interval delivery, scan, association and DHCP deadlines | Unchanged, per attempt |

Wi-Fi echoes are offered only in scored intervals. The 802.15.4 offers of the
Wi-Fi startup stages use the sequences from `first_stage_sequence` up, and no
Wi-Fi echo is offered in a stage.

**Per-attempt verdict.** An attempt no longer fails on its second unexplained
Wi-Fi echo. It still logs each one as `COEX loss_evidence ... cause=unknown`.
After the remaining network evidence and before its final verdict, every
image that offers Wi-Fi echoes, the control included, logs one line, in both
qualification and characterization, on the success and the error path:

```
COEX wifi_echo_tally run=<run> isolation=<isolation> start_order=<order> ieee802154_first=<bool> scheduled=<s> offered=<o> delivered=<d> unexplained=<u> classified=<c> longest_unexplained_run=<r>
```

| Field | Definition |
| --- | --- |
| `isolation` to `ieee802154_first` | The build options that identify the image's configuration |
| `scheduled` | Wi-Fi echo offers in the image's schedule, a comptime constant: offers per interval times Wi-Fi-scored intervals. The same in an image and its control |
| `offered` | Scored Wi-Fi echo offers of the attempt, startup cohorts included. Offers abandoned unscored are not offered. `offered = delivered + unexplained + classified` |
| `delivered` | Echoes received, late and timing-unknown receipts included, since the latency limit already scores them |
| `unexplained`, `classified` | Losses with `cause=unknown`, and losses with a recorded cause |
| `longest_unexplained_run` | The longest run of unexplained losses in sequence order over all the attempt's Wi-Fi offers. A delivered echo ends a run. A classified loss neither extends nor ends it |

The comparison counts one quantity everywhere, in the rates, the minimum sample,
the boundary tables and the script's test vectors: `n = delivered + unexplained`,
the scored offers less the classified losses, startup cohorts included.

**Consecutive-loss limit.** A qualification attempt fails when
`longest_unexplained_run` reaches 10. Every Wi-Fi offer has its own sequence and
offers stop between intervals, so sequence order is offer order and a run continues
across interval boundaries, the Wi-Fi pause included. The interval scores reset
`service_gap` and `loss_burst` at each boundary, so an outage that straddles one
can pass both intervals' gap limits. This limit catches it. Ten offers at the
100 ms steady cadence span the one-second steady service gap, and the
jittered spacing of [fair time-sharing](#fair-time-sharing-with-a-connected-station)
is never shorter. Under independent
loss the limit costs nothing: ten in a row within one attempt has a probability
below 10⁻¹⁰ at a 5% loss rate in either image. The gap, latency and per-interval
delivery limits stay. No count ceiling per attempt remains, since any ceiling low
enough to matter would again fail attempts for the air. The per-interval loss
burst stays a diagnostic.

**The control.**

| Item | Definition |
| --- | --- |
| Build | The qualified example from the same commit with the same options, plus `-Dcoex_isolation=wifi_only`. One control build: start order and `-Dcoex_ieee802154_first` change nothing when only Wi-Fi starts. The control compiles the same association path as the coexistence images, under [connect pause in every Wi-Fi image](#connect-pause-in-every-wi-fi-image), with the same scan and association stage budgets and the same reconnect after each `StaDisconnected`, so only the competing radios differ. All coexistence builds of a session share one `-Dcoex_run` tag and all control builds share another, because the BLE echo peer takes its tag at compile time, drops frames with any other tag and advertises under a tag-bearing name. The tally's configuration fields, not the tag, tell the configurations apart |
| Schedule | The contended Wi-Fi offer schedule, in the table below, with the offer jitter of [fair time-sharing](#fair-time-sharing-with-a-connected-station) in the same intervals. The transitions of the absent radios are skipped and their intervals score Wi-Fi alone. An interval in which the contended image offers no Wi-Fi still runs its offer period in the control, with nothing scored, so the pause lasts as long |
| Bench | The same DUT board, AP, channel and peer placement as the coexistence attempts. The 802.15.4 and BLE peers stay powered and placed |
| Pair | One coexistence attempt and one control attempt. Odd pairs run coexistence first and even pairs run the control first, so a drift that is linear in time cancels over each two pairs. A rerun of a void pair keeps its pair number, its order and its configuration, and the next pair number follows it |
| Rotation | Pair numbers cycle through every configuration of the image in a fixed order before repeating one: the six start orders in the triple, 802.15.4 first or not in the pair. A void pair is rerun next, under the same pair number |
| Coexistence attempt | Final verdict `FAIL`, or no final verdict, fails the session whatever the rates, as before |
| Void pair | A control attempt with final verdict `FAIL`, or with no final verdict (a hang, a reset or a cut log), voids its pair. Its coexistence attempt is still judged by its per-attempt rules. A void pair is left out of both rates. The session ends INCOMPLETE at its fourth void pair |
| Stop rule | Run pairs until, over the complete pairs, there are at least 15, each arm's `n` is at least 2,000, and every configuration has one. The session stops at the first complete pair after which all three hold. The rule depends on offer counts only. With no classified loss, the pair image stops at 22 pairs (`n` = 2,024) and the triple at 15 (`n` = 2,070) |
| Pooling | One verdict per qualified image, pooled over its configurations. The limit this sets is stated under the figures below |

| Image | Contended schedule | Wi-Fi offers | Control schedule |
| --- | --- | --- | --- |
| `selftest_coex_wifi_ieee802154` | Interval 0 with Wi-Fi startup cohort. Wi-Fi pause, interval 1 without Wi-Fi. Wi-Fi resume, interval 2 with startup cohort. 802.15.4 disable, interval 3. 802.15.4 enable, interval 4 | Intervals 0, 2, 3 and 4: 92 per attempt, 4 of them in startup cohorts | Interval 0, Wi-Fi pause, interval 1 unscored, Wi-Fi resume, intervals 2, 3 and 4 |
| `selftest_coex_wifi_ble_ieee802154` | Interval 0 with Wi-Fi startup cohort. Wi-Fi pause, interval 1 without Wi-Fi. Wi-Fi resume, interval 2 with startup cohort. BLE stop, interval 3. BLE start, interval 4. 802.15.4 disable, interval 5. 802.15.4 enable, interval 6 | Intervals 0 and 2 to 6: 138 per attempt, 4 of them in startup cohorts | Interval 0, Wi-Fi pause, interval 1 unscored, Wi-Fi resume, intervals 2 to 6 |

Both schedules are comptime tables of steps, each a transition and an interval
with its scored links, run by one executor. The control's table is derived from
the contended table by dropping the absent radios' transitions and scored flags. A
comptime check compares the two tables' Wi-Fi-scored intervals, startup cohorts
and offers per interval, and the tally's `scheduled` field lets the script check
the match again from the logs.

**The statistic.** Over the complete pairs, let `k_x` and `k_c` be the
unexplained Wi-Fi echo losses of the coexistence and control arms, and `n_x` and
`n_c` their `n`, with rates `p̂ = k / n`. Coexistence loses clearly more only if it
loses both at least twice the control's rate and at least 0.7 percentage points
more. The session fails only when both one-sided tests reject:

| Test | Null hypothesis | Computation | Rejects when |
| --- | --- | --- | --- |
| R, rate ratio | `p_x ≤ 2·p_c` | Exact conditional test for two rare-event rates. Given `k = k_x + k_c`, `k_x` is binomial on `k` trials with `π₀ = 2·n_x / (2·n_x + n_c)` at the null boundary. `p_R = Σ_{j=k_x}^{k} C(k, j)·π₀^j·(1 − π₀)^(k−j)`, and `p_R = 1` when `k = 0` | `p_R < 0.05` |
| D, rate difference | `p_x − p_c ≤ 0.007` | One-sided Farrington–Manning score test (Farrington and Manning, *Statistics in Medicine* 9:1447–1454, 1990). `z = (p̂_x − p̂_c − 0.007) / √(p̃_x(1 − p̃_x)/n_x + p̃_c(1 − p̃_c)/n_c)`, where `p̃_x = p̃_c + 0.007` are the closed-form maximum-likelihood rates under the null boundary. `p_D = 1 − Φ(z)` | `p_D < 0.025` |

The verdict is FAIL when R and D both reject or the determinism check below
flags a position, PASS otherwise, and INCOMPLETE
when the stop rule is not reached or the void limit is. With matched schedules
every pair offers the same counts, so `π₀` is the same in every pair, and for rare
losses R equals the test conditioned on each pair's own total, up to the few
offers a run leaves unscored or classified. A loss rate that drifts between pairs
but hits both attempts of a pair alike therefore cancels out of R. D has no such
property.

**Figures.** Every figure below comes from exact enumeration of both arms'
binomial counts. That model assumes each echo is lost independently with one fixed
probability per arm. Losses that cluster in time, or a rate that varies between
attempts, spread the counts more than the model does, and the real false-fail
probability of D is then above the figure given. The combined level is taken from
the enumeration, not from the two tests' nominal levels: D's normal approximation
does not hold near `p_c = 0`, where D alone exceeds its nominal level (at
`p_c = 0`, 0.032 in the pair and 0.039 in the triple at `α_D = 0.025`, and 0.052
and 0.063 at `α_D = 0.05`). On the null boundary `p_x = max(2·p_c, p_c + 0.007)`,
for every control rate from 0 to 5% in steps of 0.05 points, the false-fail
probability stays below 0.04 in both images.

The most coexistence losses that pass, at the stop rule's `n` with no classified
loss:

| Control losses `k_c` | Pair, `n` = 2,024 per arm | Triple, `n` = 2,070 per arm |
| --- | --- | --- |
| 0 | 21 (1.04%) | 21 (1.01%) |
| 5 | 29 (1.43%) | 30 (1.45%) |
| 10 | 37 (1.83%) | 37 (1.79%) |
| 20 | 62 (3.06%) | 62 (3.00%) |
| 33 | 93 (4.59%) | 93 (4.49%) |
| 62 | 159 (7.86%) | 159 (7.68%) |

The probability of a FAIL, at the same `n`:

| Control rate | Coexistence rate | Pair | Triple |
| --- | --- | --- | --- |
| Any from 0 to 3% | The same | below 0.001 | below 0.001 |
| 0 | 1% | 0.38 | 0.42 |
| 0 | 1.5% | 0.95 | 0.96 |
| 0.25% | 1.25% | 0.22 | 0.23 |
| 1% | 3% | 0.45 | 0.45 |
| 1% | 4% | 0.90 | 0.91 |

A regression below about one percentage point in quiet air can pass.

**Determinism check.** A rate comparison passes a defect that loses the same
offer in every attempt, as long as the total stays within the margins. The
session therefore also fails on any sequence position that coexistence lost
without a recorded cause in at least `m` of its complete attempts while the
control lost it in at most one. A position the control also loses more than once
is a property of the schedule or the bench, shared by both arms, and is reported
but does not fail. A position lost in a fifth of all attempts of both arms is
flagged with probability at most 0.03 in either image. The check counts the complete pairs up to the stopping pair.

| Image | Positions | `m` | False flag at 1.5% independent loss | at 3% | Flag probability for a defect losing one position in half the attempts, 1.5% air |
| --- | --- | --- | --- | --- | --- |
| Pair, 22 pairs | 92 | 6 | 6.1·10⁻⁵ | 2.8·10⁻³ | 0.95 |
| Triple, 15 pairs | 138 | 5 | 2.7·10⁻⁴ | 7.2·10⁻³ | 0.93 |

The false-flag figures are exact binomial enumerations over all positions, each
lost independently in each attempt of both arms at the stated rate, and grow
slowly if a classified loss adds a pair (pair, 24 pairs: 1.1·10⁻⁴ at 1.5%;
triple, 17 pairs: 5.4·10⁻⁴). A defect that loses a position in every attempt is
flagged unless the control's own air loss hits that position twice: with
probability 0.96 for the pair and 0.98 for the triple at 1.5% air. The check, like
the rate test, cannot see a defect confined to one configuration of the triple,
which gets two or three attempts. This is also the check that
qualifies a relaxed shared-reset rule later: losses that scatter across sequence
positions and attempts are noise, and losses that repeat at one position are not.

**What pooling hides.** A regression confined to some configurations is diluted
by the others. The coexistence loss rate in the affected pairs at which the session
FAILs with probability 0.5 and 0.9, with every other attempt and the control at the
stated rate. The figures come from the same exact enumeration, with the affected
configuration's offers and the rest's binomial at their own rates. The rotation
sets how many of the stopping pairs a configuration gets: the triple's 15 give
three of its six start orders 3 pairs and the other three 2, and the pair's 22
give each of its two configurations 11.

| Image | Affected pairs | Rest at 0% | Rest at 1% |
| --- | --- | --- | --- |
| Triple | One start order with 2 pairs | 7.8%, 10.1% | 16.6%, 23.0% |
| Triple | One start order with 3 pairs | 5.2%, 6.7% | 11.4%, 15.7% |
| Pair | One configuration (802.15.4 first or not), 11 pairs | 2.1%, 2.8% | 5.2%, 7.0% |

The rule states this limit instead of adding per-configuration minimums or a
per-configuration screen. In the triple a start order has two or three
attempts, and a screen on so few offers cannot tell a regression from the air,
which is the failure this rule replaces. In the pair a configuration has eleven
attempts, 1,012 offers per arm, enough for the session's own test: applied to
one configuration alone it keeps its false-fail probability on the null boundary
below 0.04 and FAILs with probability 0.5 at 1.3% against a quiet control. Two
independent screens, one per configuration, would together false-fail with probability
up to 0.073, against the session rule's 0.04, so the pair keeps one pooled
verdict and states the dilution instead. A minimum that gave each configuration
its own sample of the session's size would multiply the bench time by the number
of configurations. The worst one-configuration cases are outages, and
those fail per attempt in any configuration: ten consecutive unexplained losses,
a service gap, or an interval without delivery. The consecutive-loss limit does
not catch a diffuse rise confined to one configuration; such a rise must reach the
rates above to fail.

**Why these margins.** Both margins are decided. The ratio of 2 allows for
spread between builds and between sittings that is not a coexistence defect. With
a ratio of 1, R can call one of two builds that differ only in a pause length
worse than the other. The 0.7 points keep the former
allowance, one unexplained loss per attempt, as an excess over the control. One
loss is 0.72% of the triple's 138 offers and 1.09% of the pair's 92, and one
difference margin serves both images at the stricter value. A quiet session in
which the control loses nothing then does not fail coexistence for a fraction of
a percent. The minimum applies to both arms because a small control widens the
uncertainty of its rate, and both tests then pass large losses: against a control
of a few hundred offers, coexistence can lose several percent and pass.

**Script.** `examples/espressif/esp/scripts/coex_wifi_control.py` computes the
verdict from the bench's DUT logs. The firmware cannot, since one attempt never
sees the control. Its input is a manifest of `pair,arm,log` rows in run order,
with `arm` either `coex` or `control`.

| Step | Rule |
| --- | --- |
| Final verdict | The last `SELFTEST <suite> DONE run=<run>` line, printed by `main`, or `SELFTEST <suite> FAIL run=<run> error=<reason>`, printed by `report_failed` from `main` or the trap handler. A log with neither, or with a second `BOOT` line, has no final verdict |
| Attempt outcome | A coexistence attempt with `FAIL` or no final verdict makes the session FAIL. A control attempt with `FAIL` or no final verdict voids its pair. A `DONE` attempt is complete |
| Complete attempt | Exactly one `COEX wifi_echo_tally`. Its counts must match the attempt's per-sequence Wi-Fi outcome lines and `loss_evidence` lines, `longest_unexplained_run` must match a recount and stay below 10, and every line's run tag must be the tally's |
| Session | Every coexistence log carries one run tag and every control log another, different one. Coexistence logs are `contended` and control logs `wifi_only`. The configuration comes from the tally's `isolation`, `start_order` and `ieee802154_first`. Every complete attempt has the same `scheduled`. Every occurrence of a pair number has one configuration, and the complete pairs cover every configuration. Each occurrence follows its pair number's order, and every occurrence of a pair number but the last is void |
| Determinism | Count, per sequence position, the complete coexistence and control attempts up to the stopping pair that lost it with `cause=unknown`, and flag the positions under the determinism check. A flag makes the session FAIL |
| Stop | Rates use the complete pairs up to the stop rule's stopping pair. Later pairs are reported as ignored, but a failed coexistence attempt among them still makes the session FAIL. Without the stop rule met, or at the fourth void pair, the verdict is INCOMPLETE |

A breach of the complete-attempt or session checks is malformed input, not a
verdict. The script prints the pairs used, voided and ignored, the configuration
of each, both arms' counts and rates, `π₀`, `p_R`, `z` and `p_D`, each flagged or
shared position with both arms' counts, then one line:

```
WIFI-CONTROL verdict=<PASS|FAIL|INCOMPLETE> reason=<rate|determinism|attempt|sample|voids|none> pairs=<n> void=<n> ignored=<n> coex=<k_x>/<n_x> control=<k_c>/<n_c> p_R=<p> p_D=<p>
```

It exits 0 on PASS, 1 on FAIL, 2 on INCOMPLETE and 3, with a message and no
verdict line, on malformed input, a usage error or an internal error. `--help`
prints the usage and exits 0 with no verdict line, so a caller reads PASS from
the verdict line, not from the exit status alone. It uses
the Python standard library only, and `test_coex_wifi_control.py` beside it holds
its host tests.

**Bench request.** For each qualified image that offers Wi-Fi echoes:

1. Build, from one commit with the same options, one coexistence image per
   configuration with one `-Dcoex_run` tag, and one control
   with `-Dcoex_isolation=wifi_only` and a second tag. Build the peers once for
   the session: the `softap` UDP peer with `-Dcoex_wifi_echo=true`, the
   802.15.4 peer from `bench_turnaround` with `-Dcoex_154_peer=true`, which
   takes its tag from the frames, and for the triple the BLE peer
   `selftest_coex_ble_peer` with `-Dcoex_ble_echo=true` and the coexistence
   tag.
2. In one sitting with the coexistence bench unchanged, run pairs in the rotation
   and order above until the stop rule holds or the fourth pair is void. Rerun a
   void pair next under its own pair number, order and configuration. Keep every
   DUT log, and the AP log for diagnosis.
3. Run the script over the session manifest. The request reports the per-attempt
   results, including each attempt's 802.15.4 and BLE accounting, and the
   script's verdict line.

The PR's hardware evidence names, per image, the number of complete, void and
ignored pairs, the verdict line, and that every coexistence attempt passed its
per-attempt rules.

**Prior art.**

| Existing | Reused | Differs |
| --- | --- | --- |
| Per-sequence `COEX loss_evidence ... cause=` lines from `coex_ieee802154.zig:report_remaining_network_evidence` | The script reads `cause=unknown` from them | A Wi-Fi loss goes to the attempt's tally in `account_network_loss`, not to a per-attempt allowance |
| `coex_qualification.zig:UnexplainedLosses` and `max_unexplained_wifi_losses`, one unexplained Wi-Fi echo per attempt | The BLE and 802.15.4 rule, which fails on the first unexplained loss: `require_loss_cause`, which `account_network_loss` applies to every link but Wi-Fi | `UnexplainedLosses` is removed. The Wi-Fi allowance moves from a per-attempt count to a session rate against the control, plus a consecutive-loss limit per attempt |
| Interval summary and per-sequence outcome lines from `coex_ieee802154.zig:report_probes`, with the per-interval `loss_burst` | The script's cross-check of the tally | The consecutive-loss count spans interval boundaries |
| The imperative interval sequences of `coex_ieee802154.zig:run` and `run_triple` | Their transitions and interval order | Become comptime step tables, so the control's schedule is derived and checked |
| `-Dcoex_isolation=wifi_only` for isolated characterization (Evidence) | The control build | Runs the contended Wi-Fi offer schedule and is scored |
| Interleaved comparison under Hardware characterization, and the interleaved build comparisons of the bench requests | Interleaving and matched bench | Now a qualification verdict with alternating order, not a characterization |
| `ResetTrafficWindow.retained_unknown` in the shared-reset bench | Nothing | Stays strict: its retained offers prove continuity across a reset |
| `check_standalone_154_identity.py` and `usj_hold.py` with `test_usj_hold.py` | Script location, standard-library-only rule, `unittest` host tests | None |

## Implementation and bench notes

The C6 system startup establishes the DMA permission state for all radio
selections. It follows ESP-IDF v6.1.1 `bootloader_init_mem` and C6 TRM
§§16.3.1, 16.3.2.3 and 16.4 by disabling access-path filters and putting the
implemented masters in TEE mode. Portable C6 enable, Wi-Fi and BLE start, and
the BTBB reset do not write the APM or TEE registers. The BTBB reset targets
the modem reset register. The portable timeout report retains the reducer
site, role and enforced cutoff, the MAC status before recovery, the DMA addresses,
and the observed M4 mode and APM filters.

Wi-Fi rollback fences producer admission under the interrupt mask. The
operational check and disconnect gate entry use the same mask. The owner
charges the failing startup call and subsequent drain to one deadline.
An ordinary Wi-Fi stop budgets the synchronous vendor TX drain separately
from the disconnect gate, coexistence vote removal and driver retirement.
Rollback keeps the inherited deadline through all these steps. A verified
fence and portable restore allow the owning Wi-Fi
handle to retry teardown after a transient driver rejection. Successful teardown
reopens startup and Wi-Fi producer admission together. The replacement
driver enables its IRQ through the ordinary OSI path. Expiry or failed verification keeps producers closed
and backing state pinned.
In the qualification workload, a probe reservation and the Wi-Fi completion
use the same mask. A reservation accepted before completion counts once,
including when the timestamps round to the same microsecond. Stage close ends
offers. Surviving links drain outstanding probes before the next stage.
The Wi-Fi stage deadline still uses the producer's completion timestamp.

Ordinary probes use explicit receive and give the peer a turnaround guard.
The idle-RX policy remains off throughout scoring. TX admission can retire
quiet RX and returns Busy while a preceding reply owns RX or its ACK.
The DUT drains and rearms before retrying within the settlement budget.
The Pending ACK opens its dedicated response window ahead of ordinary RX.
The terminal retains the original cutoff even if polling happens after expiry.
The DUT collects the terminal and requests ordinary RX before submitting UDP
or BLE work. The reducer promotes that request after the Pending window or
opens RX immediately when no window exists. Pending credit requires a
matching acknowledged reply with SFD before the original cutoff.

Both endpoints use the portable interop power setting. A stage drains and
rearms receive independently of whether a frame qualifies for its cutoff.
UDP, BLE and IEEE 802.15.4 retain the first matching receipt for every offered
tag, including across subsequent offers. The steady-state interval offers at a
nominal 100 ms cadence and observes each offer for up to one second. At the
observation edge, the cutoff predicate includes the FIFO, separate fault and
overrun backlog, logical RX and ACK ownership, and pending RX SFD, RX end
and own ACK hardware latches. Poll services RX aborts, including aborts
co-latched with a completed RX DMA. A listening break alone does not extend the drain. Drain within
the portable PHY and ACK budget.
Use the frame SFD estimate to place it in the observation window. A valid
matching receipt can confirm delivery with unknown timing. A peer ACK confirms
TX delivery and a valid matching response with its local ACK sent confirms
RX delivery. Both latencies use the DUT clock.

IEEE 802.15.4 loss reports retain per-operation abort reasons alongside
window-level diagnostic counts. For a triple, a TX coexistence break after
request launch explains the missed echo only if the complete peer ledger
shows no valid request. A launched request may have elicited an echo.
Counter order is data RX, own ACK, peer ACK,
TX and ED. Tagged data frames have an independent checksum over probe
identity so a completed rejected DMA can identify a sequence even when the
MAC FCS fails. Partial DMA and aggregate counter movement leave the cause open.
The ready exchange opens the peer ledger before any scored offer, including
Wi-Fi startup stages. It also resets the ledger on a new DUT run with the
same tag. Ordinary requests cannot reset it. The peer summary encodes
concrete causes and valid request observations by sequence in two acknowledged pages with matching aggregate counts. Both
pages are read in characterization and qualification. Record valid requests
before using the peer's local ACK
outcome to distinguish an unobserved request from a missed ACK. Feed receive
events polled during peer transmit admission and completion into the same
ledger. Each page carries a run-level completeness flag. An RX overrun or
an unattributed RX error clears it for the rest of the run.
A missing echo requires a data RX or own-ACK coexistence break during its
own response window. Under the MAC interrupt mask the scored TX submission
registers its sequence, offer deadline and peer response budget. Terminal
publication opens the window at the terminal service timestamp. Its inclusive
end is the earlier of the offer deadline and the terminal plus response
budget. Break settlement records the bit for each matching window using the
MAC snapshot timestamp. The bit survives the cutoff and delayed polling.
Aggregate hardware counter deltas are diagnostic. A peer echo without an
ACK leaves the cause open by itself.
If a launched request terminates with a TX coexistence break, a complete
summary without a valid peer request lets the DUT attribute the missing echo
to that break. A peer-ACK watchdog alone leaves the cause open. Use the matching peer
firmware for the summary encoding. Unknown loss fails qualification, with one
exception. A Wi-Fi echo probe or its reply can be lost on the air or inside
the vendor library, where the DUT has no per-frame evidence, so a
qualification self-test reports each unexplained Wi-Fi echo, counts it in
`COEX wifi_echo_tally` and fails only on ten such losses in a row. The session's rate is judged
against the Wi-Fi-only control under
[Wi-Fi echo loss against a Wi-Fi-only control](#wi-fi-echo-loss-against-a-wi-fi-only-control).
Any unexplained BLE or 802.15.4 loss fails the attempt. The shared-reset bench
allows no unexplained loss.

#### Interrupt load beside Wi-Fi

`selftest_coex_wifi_ieee802154` built with `-Dcoex_irq_load` measures what
listening costs instead of scoring traffic. It needs the UDP peer and no
802.15.4 peer. Under a quiet station, paced datagrams and a full echo
window in turn, the 802.15.4 radio sleeps for one phase and listens for the
next. Two measurements stand beside each other: the driver's interrupts by
class with their CPU cycles, and the time left to a task of the lowest
priority, which also shows the trap entry and exit. The run fails when a
sleeping radio takes a break, or when a listening one takes none under the
full echo window. An image without the option holds no counters.

#### UDP and BLE echo peers

The in-tree UDP peer is the `softap` image built with `-Dcoex_wifi_echo=true`
on UDP port 7. It returns the datagrams of the interrupt load measurement
unchanged. Its normal echo returns `CZ` followed by run and sequence. This peer and the BLE echo peer
can send a failure notice containing the bytes `C!`, run, sequence and
one reason byte. The UDP reason is echo submission failure (1).
The BLE reasons are ATT echo write failure (2), peer queue overflow (3)
and disconnect with the echo still queued (4). The DUT accepts notices only
from the selected endpoint and only for the offered tag and protocol.
BLE keeps unsent notices for later attempts, including across reconnects
within a run. A notice may explain a matching absence. A valid receipt still
determines delivery, and a failed notice submission leaves the loss unknown.
Compare durations within each clock domain.

The shared-reset DUT sends each trigger from a live RX arm and retries an
unconfirmed trigger with a fresh sequence after settling any admitted TX and
draining the previous stimulus. A data RX break between the trigger and the
park can still leave RX in an RX break hold when the park begins, and a
park during a hold retires it without the RX END guard. The late stimulus
parks with no dispatch after the reset takes the executor mask, so its park
can meet any part of the hold record: a break or a hold compare latched
before the mask, or a break that ends the stimulus's masked delay before
STOP. The park counts each retirement of any part of the hold record in the
bench diagnostic `park_hold_retirements`. The owed stimulus first waits
under the mask, servicing the MAC as its interrupt would, for its ACK to
become owed, and each wait also ends at a running hold's compare. A hold
that begins in that wait so restarts RX `rx_hold_us` after its break, and a
frame that then arrives makes its ACK owed. A frame the arm owns at the
wait's deadline is waited out to its RX END, bounded by its RX watchdog.
A stimulus that never makes
its ACK owed parks like any other reset, and the bench diagnostic
`park_owed_wait` records how the wait ended, with the holds it met and
served. An attempt that misses its boundary, local ACK or peer ACK after
its park retired a hold, or after its owed wait met a hold and ended with
no ACK owed, is void: a break may have cut the frame short, or the frame
may have arrived while RX was held. Such an attempt is not void if the DUT
published a copy of the stimulus before the park began, or by the owed
wait's end: no hold cost that frame, so its miss fails. Nor is it void if a
hold the owed wait met ended without restarting RX and was not the one live
at the wait's end: that is a failed restart, not a hold's cost. The arbiter
can also refuse the DUT's own ACK of a stimulus the park met, in a Wi-Fi
slot or a BLE event (TX_ACK_COEX_BREAK, reason 18), and the DUT then
publishes the frame with both ACK flags clear. An attempt whose park met
the stimulus, with no local ACK and a peer verdict reporting no ACK, is
void when the DUT published a copy of the stimulus with its ACK lost to
that break (observation cause `own_ack_coex`), published no copy without
an ACK for another reason, and latched an own ACK coexistence break from
the confirmed trigger's send to the end of the verdict query. Without
that evidence a missing ACK fails, and a refused ACK voids no other miss.
A STOP that cuts the ACK reports reason 17, not 18. The DUT logs
the void attempt and repeats the whole reset with
a fresh trigger, within a fixed attempt budget. Any other miss fails, and
so does a stimulus whose budget ends void. The DUT logs the data RX and
own ACK breaks latched from the trigger to the end of the reset as a
diagnostic only. Every attempt gets the full reset checks, and in the
triple each attempt's reset restarts BLE, so the BLE disable samples
include void attempts. The DUT
parks only on a timely, confirmed trigger. After RX is restored it queries
the peer for the original stimulus terminal, tagged by run and sequence.
The peer rearms RX before logging the stimulus terminal and keeps the result
for duplicate queries. The DUT spaces bounded retries across coexistence
slices and leaves the original stimulus sequence unchanged. The boundary, local ACK completion and
peer ACK receipt must all match the same stimulus. The bench logs the first
in-window Wi-Fi submission, if observed, and any matching stimulus SFD if the
required park boundary was absent. The bench buffers restart
stage boundaries as signed SYSTIMER tick offsets from the original
park cutoff and retains each attempt through cleanup. The trap handler also
snapshots any active restart. The drain bounds USB retries per record and
continues with later records after a delivery failure. Missing clock samples
and attempts without stage records are reported explicitly. BTBB enable and
restore distinguish an unavailable clock, a lateness record past the budget,
an elapsed backstop, a lock timeout and a failed proof. Reset authorization uses the same clock sample as the deadline check. The bench reports trigger, reset and peer-verdict errors
at their respective call sites.

The ESP-IDF v6.1.1 coexistence guide describes automatic scheme selection for
connected Wi-Fi and BLE. Its Wi-Fi power-save guide describes Wi-Fi sleeping
outside its coexistence slice even with `WIFI_PS_NONE`. The port uses the
controller status callbacks and the IDF default idle and ordinary RX
802.15.4 priorities, MIDDLE for TX launches
([fair time-sharing](#fair-time-sharing-with-a-connected-station)), and the
IDF middle ACK priority. The qualification
workload uses the automatic scheme and applies no application preference or
BLE Mesh status flags.

Register ownership tests read idle PTI after using Sleep to retire the listening
arm. The pre-init rollback check samples the prior COEX LP clock after common
startup opens the modem APB domain and before acquiring the arbiter gate.
This also covers boots with only PHY temperature ownership. The tests bracket each recovery stimulus with a tagged peer arm
and verdict. The peer enters promiscuous RX for the window. The window's controls
carry a sequence tag from a range the peer reserves for them (`RecoveryControl` in
`examples/espressif/esp/src/coex_qualification.zig`). Consecutive windows take
different tags, so the peer can distinguish a duplicate control from a new window,
including a repeat of the same stimulus. The arm, close and
verdict controls use unacknowledged data frames, and the DUT allows peer RX
turnaround after receiving the arm verdict. Bounded, phase-spaced retries
retrieve the cached close verdict and report each control terminal. The DUT
keeps receipts it reads while a control send is pending or while polling the
stimulus. Arm retries also report any valid frames already counted. The peer counts
every other valid received frame, including standalone ACKs, even when dequeued
while sending a reply. A valid 2003 or 2006 format beacon, data or MAC command
frame whose PAN ID (the destination PAN, or the source PAN when only a source
address is present) is not the bench PAN came from another network: the peer logs
it and does not count it. It also counts every data RX CRC reject in the window,
since a corrupted frame cannot be attributed.
A valid frame reported in either receipt fails the off-air
check. If only CRC rejects occurred, the DUT repeats the same stimulus
once in a fresh window with its own control tag and the same per-window timing.
The repeat must report zero receptions. The DUT logs one decision for each attempt,
including failures during arm, stimulus, or close. The peer logs the frame and CRC
counts at close. An RX overrun or missing verdict fails the check.

The coexistence DUT and the portable peer count data RX and peer ACK CRC aborts
while settling the active MAC arm. The DUT reports CRC and arbiter deltas by stage
and by scored interval. A peer ACK CRC rejection explains a particular TX only
when a completed ACK candidate matches the current sequence. Unmatched
CRC aborts contribute only to the observation-window counters.
A verified software peer-ACK watchdog retirement identifies the terminal
path for that TX. It does not establish what happened to the request or echo
on air.

### Fail-stop injection

A core heap invariant failure with the cache off stops through a CPU exception
and reset outside the radio fault reporter.

Build the triple coexistence self-test in `examples/espressif/esp` with
`zig build -Doptimize=ReleaseSmall -Dexample=coex_wifi_ble_ieee802154` and the
options below. Run each mode from a fresh boot. The live case connects the
Wi-Fi and BLE peers and arms 802.15.4 RX before forcing the vote-lock timeout.
Set `-Dwifi_ssid` and, for a protected network, `-Dwifi_password` for the live image.
The final-release cases take a single common reference. The readback case
feeds a mismatched clock word to the production verifier.

| Build options | Expected line on UART0 and USB-Serial-JTAG |
| --- | --- |
| `-Dcoex_isolation=contended -Dcoex_fault=live` | `PASS shared radio vote enable lock timed out` |
| `-Dcoex_fault=join` | `PASS common release timer worker join timed out` |
| `-Dcoex_fault=readback` | `PASS common release clock readback mismatch` |

The resident reporter requires the injection site marker and the exact fault
message before printing `PASS`; an unexpected panic or trap prints `FAIL`, and a
returned test error logs `FAIL <error name>` once. A fault image repeats a
verdict line once a second, because it can stop before the capture host reopens the port
after reset. The fault-image placement check walks from the trap handler through
the resident reporter.

The startup admission bench covers the startup reset proof the same way:
`zig build -Doptimize=ReleaseSmall -Dexample=bench_coex_startup_admission
-Dcoex_admission_quarantine=true` repeats `PASS shared radio 802.15.4 startup
reset readback failed`. That image hands every `@panic` message to the reporter,
and the HAL sets its marker only when the injected term alone fails the reset
proof. Its CPU traps take the ordinary trap log, which prints a single
`SELFTEST ... FAIL` line.

## Out of scope

- Router, SoftAP and BLE scan performance qualification.
- External GPIO coexistence.
- Timed TX/RX without `ieee802154_enhanced` (with it, [ESP OpenThread](esp-openthread.md)
  proposal 12), custom PTI configuration and modem-sleep retention.
- New public BLE controller shutdown API and legacy driver deletion.
- Thread/Zigbee stack and portable interface extensions.

## Open questions

- Verify CONNECTING edges and release on successful, failed and stopped association on hardware. Qualify first-handshake completion under the pause in the Wi-Fi pair and triple.
- Correlate verified quiet with the accepted Association Response and first EAPOL reception on the bench air trace. Exercise transfers, clear and stuck-bit release under IRQ load, flash masking, cache-off dispatch, admission contention and shared reset, including at the lowest supported RTOS tick rate. Compare pause results with ordinary Sleep, verify pause and resume notifications, and check idle RX restoration and recovery through the next stage's ordinary offers.

- GAP-iram: static analysis cannot bound the cache-off call graph through indirect vendor and ROM calls. Hardware runs cover the paths they exercise; the register bench runs K with the cache suspended in both branches.
- GAP-recovery: the natural condition that clears C6 CCM status bit 18 is unknown. The register bench forces it.
- GAP-count: the wrap and clear behavior of the C6 coexistence counters is undocumented, so they support diagnostics and not accounting.
- GAP-scan: how often a scan's pieces are refused beside BLE, with which reason a running piece ends, and whether a piece can finish without having measured ([refused scan pieces](#refused-scan-pieces)).
- GAP-downlink: whether an unexplained Wi-Fi echo is lost over the air or inside the vendor Wi-Fi library is unknown without an air capture. The control comparison bounds its rate, not its cause.
- Whether the pinned blob sets CONNECTING again, or reports `StaDisconnected`, on every failed association cycle inside one connect call. A hardware trace that shows it allows a per-cycle liveness deadline of 23.92 s plus margin in place of 75 s.
- Whether to hold the pause through DHCP. The HAL has no IP event today, so that needs a network interface hook.
- The scan coexistence share `s`: confirm the reading of the pinned `coex_schm_ble_default_bt_idle_wifi_scan` table as equal shares, or measure it.
- The 154_rx bounds that the pause-with-hold attempts failed are replaced by [fair time-sharing](#fair-time-sharing-with-a-connected-station), pending qualification on hardware: the triple and the Wi-Fi pair with the offer jitter, and the BLE pair with TX at MIDDLE, which has no measurement yet.
- Fair time-sharing: the per-interval 154_rx limits detect little short of an interval refused almost throughout. At a loss probability of 0.8 an interval fails with probability about 0.04. A pooled limit over the attempt's Wi-Fi intervals at the same false-fail level (about 1.4 × 10⁻⁴) would fail at 56 or more lost of 69 in the Wi-Fi pair and 88 or more of 115 in the triple, and detect a loss probability of 0.8 with probability about 0.5 and 0.85.
- Fair time-sharing: the offer jitter stretches every shared link's spacing to as much as 202.4 ms, and 154_tx, Wi-Fi and BLE keep their gap limits. The spacing alone then exceeds the one-second gap of 154_tx and of Wi-Fi after four consecutive losses, against ten at the fixed 100 ms cadence, and the BLE gap (2.46 s at the bench's logged connection parameters: 50 ms interval, peripheral latency 0, 2.56 s supervision timeout) after twelve, against twenty-four. Latency differences between the deliveries around a run can exceed them one or more losses earlier. Qualification shows whether those links lose such runs; if they do, their gap limits take the run-based form of the 154_rx limits.
- Fair time-sharing: the measured loss window is about 2.5 ms wider than the model for the bench echo (slot, overlap and `rx_hold_us`) before `t_svc` and RX ramp. The excess is unexplained.
- Fair time-sharing: the period's source. The pinned blob's table gives 102.4 ms with BLE stopped and the guide calls the connected period TBTT-aligned. Whether the period follows the AP's beacon interval is unknown, and the scheme's table with BLE running is unread. The bench AP's beacon interval is not yet recorded with the runs; the jitter span and the loss bound assume 100 TU.
- Why the hold stops association while 802.15.4 listens is unexplained. PTI is IDLE through a hold, so the hold should lower 802.15.4 demand on the RF, yet association completed with the immediate restart and mostly failed with the hold. The bench has not separated the scheme's behavior from the MAC's restarts.
