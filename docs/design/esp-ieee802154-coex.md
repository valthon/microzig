# ESP32-C6 IEEE 802.15.4 coexistence

Covers: port/espressif/esp/build.zig, port/espressif/esp/ld/esp32_c6/, port/espressif/esp/src/hal/radio.zig, port/espressif/esp/src/hal/radio/, port/espressif/esp/src/hal/temperature/esp32_c6_coex.zig, examples/espressif/esp/build.zig, examples/espressif/esp/src/

## Purpose

The ESP32-C6 portable MAC shares radio lifetime and RF arbitration with Wi-Fi,
BLE or both. It classifies sender and receiver grant loss and preserves portable
ownership across shared modem reset. Applications can select either pair or the
triple. The hardware qualification below evaluates the supported workload profile.

## Code map

- `port/espressif/esp/build.zig:with_portable_ieee802154_coex` supplies the C6
  portable target with the coexistence linker layout and archive ABI.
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

## Invariants

**Selection.** `supported_coex_sets` admits Wi-Fi + 802.15.4, BLE + 802.15.4
and Wi-Fi + BLE + 802.15.4 through `microzig_options.hal.radio.radios`.
Use `with_portable_ieee802154_coex` on the ESP32-C6 image-boot target to provide
the cache-off linker layout. The root radio flags are the sole protocol selection.
Require the root `esp_ieee802154_portable` declaration, RTOS,
the existing shared heap and PLL checks, and valid noncolliding interrupt resources.
Keep IEEE 802.15.4 on slot 29. Move the BLE dispatcher and all its source mappings
to slot 28 in any selected set with BLE. Example images reserve slot 30 for common
radio and slot 31 for RTOS. Validate handlers, routes and software wake sources at comptime.
Bench and application images use the same selection and target. The standalone
portable target retains its separate linker layout. Reject an incompatible layout,
legacy 802.15.4 coexistence and coexistence on other chips at build time.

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
portable Init reuses it. Keep the existing timer wait policy.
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
own vote and status through Sleep and a temporary reset park. Withdraw them only
on verified Disable or fault retirement. Keep Wi-Fi and BLE registration ready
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
| Modem bus and arbiter `CLK_COEX_EN`, source/divider and power-state mapping | First common reference owns the portable coexistence arbiter vote under `coex_init_mutex`. Open modem APB and establish the existing power-state map before taking the vote. Snapshot the previous COEX LP clock selection and open and read back `CLK_COEX_EN` before pre-init. Permit the pinned clear routine's temporary gate write only inside unpublished startup, with clocks otherwise sealed against concurrent reconfiguration | Keep through protocol Disable, nonfinal release, startup rollback and final timer retirement. Close timer dispatch atomically and join the worker, then close adapter timer submissions and reclaim the worker and nodes. Keep the arbiter clock open while disabling hardware timer requests, verifying the persistent request-enable bits and restoring the prior COEX LP clock selection. Remove the common vote, read back the gate, and check the cutoff under the same interrupt mask. A failed proof panics with the failed step named |
| Private modem clocks | Each protocol owns its guards. Wi-Fi OSI owns Wi-Fi MAC and BB/APB/44 MHz users. BLE controller owns its security, BLE timer and LP timer gates. Enabled 802.15.4 owns ZB MAC/APB. A separate temporary ZB register vote belongs to the task doing BLE-first BTBB init or shared reset verification | Release only the caller's successfully acquired private gates after verified producer retirement. Keep the temporary vote through the last ZB verification. Preserve incumbent ownership across reset, and Wi-Fi initialized ownership across warm stop |
| Shared BT clock and ETM | `shared_clocks.zig:Users` accounts BLE/802.15.4 for BT and ETM, plus calibration for BT. Calibration also owns the temporary Wi-Fi BB clocks under the PHY mutex | Drop calibration after calibration/wake returns. Remove each protocol vote only after its own producers retire |
| PHY and RF clocks | `osi.zig:phy` owns per-modem flags and opens common PHY clocks and tracking on first modem. Enabled 802.15.4 takes only its flag. Later modem enable and tracking use the same mutex | Last modem disarms tracking under the mutex and closes RF/PHY before dropping PHY clocks. Never shut down a peer's lease |
| BTBB blob lifetime | `coex.zig:btbb` under its mutex initializes on first acquisition by BLE or 802.15.4 and restores after an invalidating reset, with BT and required ZB clocks enabled | Each protocol drops its own count after producer retirement. Count release performs no reset or register writes |

The last common reference closes timer dispatch under the same interrupt mask
that selects a callback. A callback selected before close may finish and use
the ordinary hooks. Protocol teardown drains its own producers before dropping
its reference. The owner joins the worker before reclaiming its storage and
verifies hardware retirement before dropping the arbiter vote. Join, readback
and cutoff failures panic with the failing step named.

### Shared lifecycle faults

Wi-Fi init and start leave the portable MAC armed. Common acquisition reuses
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
| Shared vote, lock, reset or hardware readback fault, expired cutoff or unretired worker | Panic with the failing step named | Panic with the failing step named |
| Timer callback | Follow the existing shared timer and protocol dispatch ownership rules | Finish the callback selected before close. Join the worker before reclaiming timers |

During shared lifecycle transitions, `WouldBlock` permits retry from task
context, and `Timeout` is returned where the request can be retried or cleanup
can resume. `WifiRollbackPending` directs the Wi-Fi owner to retry cleanup through
Deinit. The portable interface uses `Busy` for admission refusals.

| Timing | Budget and source |
| --- | --- |
| Wi-Fi lifecycle MAC park | Zero. Vendor semaphore and PP completion waits retain their ABI semantics while the incumbent can service RX |
| Final common worker retirement | 50 ms port policy, or the inherited absolute reset cutoff when shorter. Expiry is terminal after final release commits |

The esp-hal BLE NPL adapter also asserts on failed coex initialization and in
`osi_assert` (`esp-radio/src/ble/npl/mod.rs`). The fail-stop follows ESP-IDF v6.1.1 `components/esp_phy/src/phy_init.c:294`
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
the guard runs. This exceeds the pinned IDF flow in
`esp_ieee802154_dev.c:stop_rx` and `stop_tx_ack`, which issues STOP without
waiting for an owed ACK. The pinned controller hook in
`bt.c:esp_reset_modem` also pulses shared BTBB without checking ZB RX.
STOP can terminate an enhanced ACK waiting for
Notify. Do not use STOP to discover whether an ACK was owed.

Bound the number of guard retries under the original park deadline. On
exhaustion, return retryable `Busy` before any shared write. The bench
forces RX END between the preliminary and final guard and scores it
separately from an ACK already in phase A. Both the local ACK flag and
the peer's matching ACK result must pass.

Settle a valid matching peer ACK as an earned terminal in W, including when a
single snapshot advances C/T through TX_DONE into W. At the same SYSTIMER
service sample where ordinary settlement would open a Pending response window,
record its channel and absolute cutoff using the base response duration and
eligibility checks. Park records this logical window even in the final STOP
snapshot. It neither arms RX nor programs TIMER0 for the window. Reject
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
sources, ETM and timer roles owned by the portable arm, and fence MMIO. Verify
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
idle-RX request allowed by policy. Preserve the logical intent without an arm
when capacity is unavailable. Any new arm gets a fresh identity and reservation
with the ordinary PTI and DMA rules. Deliver pending notifications under the
base contract. D stays off. A verified rollback uses the same restore proof
and resumes the surviving owners. A terminal shared reset or restore fault panics. Before asserting reset, verify
the park proof and the cutoff. Assert and deassert each authorized reset edge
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
and close HCI. Bound admitted HCI drain and producer retirement by the
applicable table 5 cutoff. The lifecycle task uses the remaining cutoff for
coex vote, PHY, BTBB and timer
mutexes. NPL event queue, NPL semaphore and coex semaphore waits on that task use only remaining whole
scheduler ticks. Check time again before each retirement mutation and keep a
separate `.park_cutoff` diagnostic even when an earlier watchdog was recorded.
Capture park failures while masked and report them after the lifecycle
owner has restored the routes and released the interrupt mask.
Retirement wakes the idle NPL callout worker immediately so joining it can
begin before the next periodic poll. Disarming or deleting an absent legacy
timer is idempotent, as in ESP-IDF v6.1.1 `esp_timer/src/ets_timer_legacy.c`.
An incumbent restart keeps the MAC parked through both controller shutdown and
startup under the same cutoff. The lifecycle task temporarily runs one priority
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
| R | Reserved data RX (including response window) at LOW when armed, IDLE while unarmed | Base Receive or continuation | Grant loss settles old arm and resumes only a live continuation, or base exit | Resolve owns old arm and rearm. FG chooses request |
| B | LOW while listening on TX channel, IDLE with no producer | Base backoff or peer ACK retry | Base slot assessment or ACK handoff. RX grant loss preserves slot and deadline | Resolve |
| A | MAC immediate legacy or enhanced ACK at ACK MIDDLE, data slot pinned | Base eligible RX END | ACK terminal or classified loss, then verify retirement before rearm or close | Resolve |
| C | Chained CCA→TX at TX/RX LOW | Base quiet slot or immediate CCA | Base assessment or TX start, or TX break terminates admitted TX | Resolve |
| T | Direct or chained TX at LOW | Base launch or proven chained start | Base TX DONE/control close or TX break | Resolve |
| W | Automatic peer ACK RX at LOW with ACK MIDDLE programmed; keep attempt identity | Base TX_DONE of ACK-requesting TX | Match, timeout, grant loss or base close | Resolve |
| M | Standalone CCA or ED with RX scene LOW | Base admission | ED_DONE or classified abort, then base continuation | Resolve |
| K — TX-break recovery | Pinned hook may override PTI, launch TX, poll, STOP and restore PTI with recovery DMA bound | Resolve after old C/T producer retires and its evidence is consumed | Verify the recovery producer retired, drain its latches, then resume base continuation or finish Close. Otherwise isolate or quarantine | Same masked resolver owns both the old-to-K handoff and all of K |
| Reset park (internal) | Producers, launch sources, timer roles and IRQ routes fenced. Logical deadlines remain absolute | Verified D proof or Resolve settles and retires the incumbent | Verified restoration and fresh RX admission or fault isolation | Common coordinator owns the permit. Resolve owns the parked proof and route |

### 2. Ownership

| Field or resource | Written by | Read by | Guard |
| --- | --- | --- | --- |
| Common ref, release permit and routing claim | FG | FG and IRQ route lookup | Single calling task, masked route publication, common mutex for ref commit. Quarantine pins route ownership |
| BLE session and route admission | BLE lifecycle task publishes the session. HCI and callback entries acquire and release route ownership | Host calls, IRQ dispatcher, HCI, NPL and scheme callbacks | Publish a fence under the entry guard. Drain before freeing arguments or reusing the controller. Bookkeeping and gates reachable with cache off stay resident |
| Shared scheme votes and 802.15.4 status | Protocol task hooks | Protocol lifecycle and scheduler blob | Serialize common pre-init and final release. Serialize each vote with its protocol lifecycle. Do not hold a lock through callbacks that can reacquire it |
| Shared clock, PHY and BTBB leases | Common lifecycle owns arbiter; FG and protocol adapters own their leases | FG, Resolve and timer/PHY worker | Common mutex and named clock votes above, using clock mask, PHY mutex and BTBB mutex. Rollback and final release verify timer retirement before gate removal |
| TSENS power and continuous temperature configuration | Task-context PHY adapter and public C6 temperature HAL | PHY tracking and public reads | Same PHY mutex for both paths. Preserve public ownership and power on last-modem retirement |
| Register policy, applied PTI and arm identity | Resolve owns `COEX_PTI`, including `CLOSE_RF_SEL`, and lends the word to K | Resolve and MAC arbiter | Same mask as arm actions. Save the defined bits before K, hold bit 8 at the qualified zero during K and verify all defined bits after restoring policy |
| Parked logical receive state | Resolve settles explicit and idle-RX requests, response channel/cutoff and deferred Receive | Resolve and portable observers | Preserve request identities and idle policy independently. Record earned window before STOP clears timer state. Only restore an unexpired window, or apply expiry promotion. Park programs no continuation timer |
| Shared transition, parked proof and reset permit | Common lifecycle task claims transition. Resolve publishes parked proof. Masked hook records permitted pulse and readbacks | Lifecycle task, Resolve and reset hook | Serialize admission under lifecycle mutex; publish and check proof and permit under mask. Bind permit to scope and deadline. No mutex held while draining or executing blob lifecycle callbacks |
| Coex reason and TX-break recovery due | HW latches, Resolve snapshots, classifies and consumes | Resolve | One classification and one recovery admission per attributed break, including Close. Reject retired and K reasons as ordinary break triggers |
| Recovery identity, private TX DMA, clock poll budget | Resolve before K and through retirement. HW may read recovery DMA | Resolve and time callback | Mask and fence as for normal DMA. Pin old reservations, all reachable DMA and the clock/PHY/BTBB leases through K verification or quarantine |
| Task-side PHY, BTBB, reset and delay writes | PHY owner/worker, common reset coordinator and BTBB owner | Shared hardware and Resolve | PHY mutex for PHY work, BTBB mutex for init and restore. Fenced launches, pinned clock leases and verified parked owners for shared reset and restore |
| Coex loss diagnostics | Resolve records current-arm events and samples hardware counters | FG masked port diagnostic snapshot | Keep saturating software event totals and independent hardware deltas across reset. Never add overlapping counts. See GAP-count |
| Reservations, DMA, timer roles and pending wake | Base owners | Base consumers | Base ownership rows apply, including retirement quarantine. Settle coex evidence with other latches before changing guards, capacity or continuation |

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
| RX_ABORT / COEX_BREAK (7) | Stale | Stale | Retire the interrupted RX arm and issue RX_START at LOW for the eligible request or response | Retire and restart at LOW under the existing backoff deadline | Preserve saved result and apply base successor checks | Base wrong-source fault | Base wrong-source fault | Base wrong-source fault | Fault | Fault: data RX must be off | W1C after reconciling companion latches and before restart |
| RX_ABORT / TX_ACK_COEX_BREAK (18) | Stale | Stale | Own ACK loss only after accepted END | Own ACK loss only after accepted END | Publish saved frame with both ACK flags clear | Base wrong-source fault | Base wrong-source fault | Base wrong-source fault | Fault | Fault: own ACK must be off | W1C after saving disposition; clear before rearm |
| RX_ABORT / ED_COEX_REJECT (26) | Stale | Stale | Fault | Fault | Fault | Fault on RX-side reason; kept distinct from chained CCA_BUSY/FAILED | Fault | Fault | Aborted; suppress ED_DONE | Fault: ED must be off | W1C after saving terminal; clear before next measurement |
| PTI change at arm boundary | No writes to isolated MAC | Apply IDLE | LOW before RX_START; IDLE when retired and quiet | LOW before RX_START; IDLE between arms | ACK MIDDLE preprogrammed before RX so auto-ACK can launch at END | LOW before CCA_TX_START | LOW before direct TX_START; keep C scene through chained start | Keep TX/RX LOW and ACK MIDDLE through autonomous turnaround | LOW before ED_START | Hook may overwrite the word. Resolve restores bit 8 and verifies defined bits before retirement | Synchronous configuration, no latch. Reapply after MAC reset and before first arm |
| Coex latch at FG handoff | No off-MAC access | Pre-arm stale clear | Reconcile loss/END before retune and again after verified STOP | Reconcile before charging slot or committing Close | Finish owed ACK or resolve its loss under the original deadline | Settle break, CCA and sender evidence before Close result | Settle break and sender evidence before Close result | Settle peer evidence before Close result; suppress retry on Close | Settle reject before Close result | Verify K retirement and drain K evidence before Close or rearm | Consume old snapshot once; after verified retirement clear remaining stale bits before successor |

ESP-IDF v6.1.1 `esp_ieee802154_dev.c:ieee802154_mac_init` masks ordinary
data RX breaks. On this portable C6 RX path, the MAC stops listening after
a coexistence break and stays deaf until a fresh RX_START. Leave reason 7
enabled even before SFD and use the interrupt to retire or restart the arm.
Keep the request or response policy and its deadline through the restart.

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

Enter K under the same mask. Check the whole defined `COEX_PTI` word against the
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
  progress is missing. TIMER0/TIMER1 roles cannot launch during K. Settle due logical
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
| transmit, energy_scan, cca | InvalidState | Resolve, arm LOW | Resolve quiet handoff, arm LOW if admitted | Busy | Busy | Busy | Busy | Busy | Busy | Run after masked recovery finishes |
| rssi | InvalidState | InvalidState | Resolve; require live settled RX sample | Resolve; require live settled RX sample | Busy | InvalidState | InvalidState | InvalidState | InvalidState | Run after masked recovery finishes |
| poll, set_notify, settings, source-match calls, blocking wrappers | Base D rules | Resolve | Resolve | Resolve | Resolve | Resolve | Resolve | Resolve | Resolve | Run after masked recovery finishes |
| Port coex diagnostic snapshot | Read retained totals | Read totals | Read totals | Read totals | Read totals | Read totals | Read totals | Read totals | Read totals | Run after masked recovery finishes |
| BLE controller start or stop, or task-owned shared reset | Use stored isolation proof, including Deinit. Wait for RF release after verified local recovery. Panic on unverified retirement | Verify quiet park; preserve idle-RX request separately from policy | Settle RX; retain window, deferred Receive and surviving ordinary intent | Settle RX/ACK; cancel pending TX and retain ordinary intent | Drain owed ACK; preserve earned RX and surviving intent | Settle CCA→TX, retaining any earned Pending window | Settle TX, retaining any earned Pending window | Settle match or no_ack; record an eligible Pending window | Settle sample or Aborted; retain surviving RX intent | Finish and verify K under its original budget, then use successor cell |

The base `Radio.ieee802154_radio`, observation group and `fault_pending` stay
observation-only. `receive_at` and `set_deliver_bad_fcs` remain unsupported. All settings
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
| PTI and K cost including cache-off | The pinned hook leaves its poll when elapsed integer microseconds exceed 3. Account for start-to-first-sample cost, quantization up to the fourth clock tick, one full poll/read overshoot, and STOP, PTI restore and fresh retirement. GAP-iram and GAP-recovery qualify the bound | Pinned `coexist_hw.o:hal_ieee802154_coex_break_notify`, C6 TRM SYSTIMER chapter and base table 5 | Charge the whole masked path to the base entry and rearm budgets. Preprogram ACK PTI before RX |
| Listening RX break | Service the reason 7 interrupt and restart eligible RX at LOW | C6 `RX_ABORT_INTR_CTRL` and portable RX grant-loss behavior | Preserve RX progress when the grant returns |
| Grant-lost RX, ACK or TX close | Require base process-status retirement and post-ACK STOP bound | Base STOP settlement and Terminal watchdog rows, IDF LL abort enums | Resolve classified abort before watchdog. Keep original DMA pin and fault if retirement cannot be proved |
| RX/TX/ACK bounds, chained CCA, ED and ramp | Requalify base Immediate ACK and Pending, Peer ACK RX readiness, both sender ACK waits, CSMA and CCA, standalone occupancy, Ramp and rearm and every terminal watchdog row on each coexistence set | Base table 5, IEEE clauses cited there | Include PTI and ISR latency in launch, settle, rearm and retirement qualification |
| Live park settlement | At most 14,768 µs from entry to verified isolation. Drain any owed ACK under its original watchdog (up to 4,768 µs). STOP has up to 10 ms from its own start, subject to the existing quiet commitment bound and the settlement ceiling | Base ACK watchdog and Synchronous STOP rows | Preserve earned evidence and refuse or fault per the original air and STOP deadlines |
| Parked reset, restore and eligible RX rearm | A separate 10 ms SYSTIMER ceiling starts after verified live settlement. A cold reset starts its ceiling at the reset window. An incumbent BLE restart with a live parked MAC in a Wi-Fi + BLE image uses the configured `ParkBudget.triple_restart` policy | Record measured intervals and the characterization used to select the restart policy in the bench evidence | Share this cutoff across all reset edges, vendor operations, restore readbacks, MAC rearm and BLE publication. The shared-reset bench checks the SYSTIMER sample accepted by the HAL before releasing deferred notification. Include higher-priority service and blocking waits in the wall-time cutoff. Panic on overrun after commitment |
| Controller disable and masked PHY recovery | Require the blob's protocol-busy check to report idle, no current or queued scheduler entry, and the pinned PHY recovery selector clear. Check before HCI closure and again after draining admitted work and parking ZB. The vendor call retains IDF's potentially unbounded masked recovery poll if the hardware state changes after admission. A cutoff check after return detects an overrun. It cannot interrupt the vendor poll | Pinned `r_ble_ll_is_controller_busy`, `r_ble_lll_sched_get_cur_entry`, `r_ble_lll_sched_get_first_item` and `r_ble_phy_disable` | Score the inclusive `r_ble_controller_disable` wall time, which bounds every PHY disable invocation it contains, in `bench_coex_shared_reset`. Report minimum and maximum SYSTIMER ticks and sample count over the run. An incomplete run fails qualification |
| Shared worker service | Preserve the base PHY tracking period and above-application priority. | Base PHY tracking section and `timer.zig:prioritize_phy_worker` | Bound coex-timer and PHY refresh delay without starving Wi-Fi or BLE workers |
| Last-modem frequency-hop retirement | Poll readiness bit 8 at `0x600a00cc` or until the unsigned counter delta at `0x600ad000` exceeds 1000 ticks. The timeout path calls ROM `freq_module_resetn`. An independent 80,000 CPU-cycle limit caps the poll if the modem counter stalls. If retirement cannot be verified afterwards, panic before dropping the PHY clocks | Pinned `phy_api.o:phy_wait_freq_hw_hop_done` and `phy_hw_freq.o:phy_wait_freq_set_busy` | Verify frequency-hop retirement before dropping last-modem clocks |
| Counter observation | GAP-count. Read the C6 per-source hardware counters before reset or clock removal and at diagnostic observation boundaries | IDF LL counter getters and C6 `soc/ieee802154_reg.h` COEX counter and clear fields | Fold positive differences within a MAC generation. Harvest and clear saturated counters through ERROR_CNT_CLEAR. Rebase after reset and retain sampled totals across Disable/Enable |
| Bench echo break evidence | Capture from the request terminal through the inclusive response cutoff. At most two windows overlap under the bench offer schedules | MAC snapshot service time and qualification offer budgets | Record eligible breaks before W1C. Preserve a sequence bit across foreground delays |
| Wi-Fi bench ARP/UDP probe admission | Use the original absolute cutoff for immediate probes and for probes waiting on ARP. Sample the clock with interrupts masked on the IRAM entry path to `esp_wifi_internal_tx`. Refuse admission within 32 µs of the cutoff to cover the final SYSTIMER sample, comparison and call. Restore interrupts at the vendor's global-lock callback. | Pinned C6 `ieee80211_output_do` | Expiry prevents vendor admission. Record each retired offer by run and sequence, including ARP expiry, vendor timeout, and link shutdown, so both ordinary qualification and shared-reset scoring can explain local loss. The pinned blob owns subsequent buffering, scheduling and retries and has no deferred cutoff. |
| Bench loss and latency acceptance | Apply the protocol-derived limits under Qualification inputs and scoring | Link protocol and vendor timing rules, plus the bench observation window | Require in-window progress and a cause for every loss with the same traffic and peer configuration |

Keep base SFD service-time semantics. A grant or abort has no new timestamp exposed.
Never infer over-the-air order from ISR arrival order. Preserve the base timer ranges,
MAC and public clock contracts and reservation sizes. Recheck queue and copy budgets with
coex activity using the same tests and no new per-loss FIFO allocation.

Before K, check that the qualified worst-case recovery fits before the earliest
applicable existing limit. Charge retirement to the original synchronous STOP
deadline during Close. Charge normal ISR recovery to the base masked service,
terminal guard and rearm budgets, including any still-live response or backoff
role. Include blocking of other MAC, Wi-Fi and BLE interrupts in their measured
entry latency. Never start a fresh STOP budget for the hook. If the remaining
budget cannot contain K or the verified runtime crosses it, settle the old
result and fault/isolate. Count skipped or failed recovery. No successor can
launch on an unverified radio.

Budget the reset window before parking. Use absolute SYSTIMER cutoffs for the
handoff and restore, with no fresh timeout for repeated pulses or rollback.
Cold BLE setup with no live 802.15.4 producer enables and calibrates the PHY
before starting the reset window. With the ZB clocks readable, require an
unrouted, idle MAC with no latched events before masking its event enables. Read back the mask and
recheck the retirement proof before authorizing the reset. A live park
preserves its latches and uses the existing retirement proof. Sample the
parked clock at verified isolation. A live incumbent keeps this cutoff through
restore and final-reference timer worker retirement. Hold pending client
notifications from park entry until the final restore check or fault isolation.
Queued results retain their normal order. Check the
cutoff after temporary clock acquisition and after acquiring the PHY and BTBB
locks, before the next operation.
All opaque blob work in the window must have an audited bound, including
scheduling delay. Keep the mask short except for the already bounded executor
paths. If there is insufficient time before the pulse, fail the peer request
and reopen only from verified state. If the deadline expires after the pulse,
fault and isolate. This bounds interruption on success and the decision to fail
closed on timeout. Retire a Pending window that expires while parked and promote its deferred
Receive under the ordinary expiry rule.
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
| IEEE §§6.8.3.4, 6.9.7, 6.9.9 | Rejected ED or CCA cannot return a sample or clear channel. RSSI requires a settled current arm and must not return a sample from a different modem or retired arm | `coex/measurement_reject_and_rssi` |
| IEEE §§7.2.2.3, 7.5.6.2–7.5.6.4 | Drain the ACK owed at park under its original deadline. Preserve verified ACK outcomes across reset and retain an earned Pending window on its original cutoff. Promote deferred Receive on expiry | `coex/shared_reset_ack_ownership` |

## Prior art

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
| TX / CCA | `esp_ieee802154_dev.c:ieee802154_transmit_internal, ieee802154_cca` set TX or RX scene before launch. `esp_ieee802154_util.c:ieee802154_set_txrx_pti` uses LOW for ordinary TX/RX | `ieee802154/raw.rs:transmit_internal, ieee802154_set_txrx_pti` set scene before TX/CCA. `ieee802154_transmit` defers behind RX/ACK | Use LOW for both. Retain portable Busy and quiet handoff, plus existing CSMA, without a second pending TX queue |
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
| libcoexist | `void esp_coex_ieee802154_status_enable(void)`, `void esp_coex_ieee802154_status_disable(void)` | `esp_coex_i154.h`, enroll and withdraw once per enabled lease |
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
analog/IRQ guards and holds it during configuration and sample reads. A successful
public init owns continuous power for the boot. The portable coexistence callback runs under
the calling PHY path's lock and does not take it again. Keep the public
configuration valid when returning from PHY calibration, tracking and shutdown.
Retain the temperature HAL's existing cache and task context constraints.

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
bound and table 5 slack. Failure goes through post-call isolation before release.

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
AES tables used by the flash-resident WPA code. Keep the remaining portable
constants and vendor IRQ sections resident. Debug coexistence builds retain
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

**Build and host.** Run `zig build test` in `port/espressif/esp` for the radio
selections, linked negative placement fixtures, Wi-Fi init with RX active,
the shared arbitration deadline panic, atomic timer close, and the final join,
clock readback and cutoff panic probes. The examples' `test-coex-ieee802154` step links the portable pair
and triple images and rejects legacy, wrong-layout and non-C6 selections.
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

| Image | Run | Pass |
| --- | --- | --- |
| `selftest_coex_wifi_ieee802154` | Wi-Fi STA scans, connects and exchanges UDP sequence probes through an AP while 802.15.4 exchanges acknowledged end-device frames and Pending response traffic. Run both start orders, including cold Wi-Fi init during live RX. Stop and warm-start Wi-Fi during live RX | Both links make progress within their protocol timing limits and account for every loss. Wi-Fi cycling and 802.15.4 disable/re-enable preserve the surviving link. All results and register writes are accounted for |
| `selftest_coex_ble_ieee802154` | Observe BLE advertising and exchange connected data during the same 802.15.4 workload. Run both start orders, including BLE start during Sleep and during active work. Cycle the BLE controller during live RX, then exercise advertising stop and disconnect/reconnect | The peer observes advertising and connected traffic within their Bluetooth timing limits. Sleep stays idle. Live work resumes or settles under the park rules, with verified BTBB/ZB restore and bounded interruption. The controller reports advertising active before stop and idle through the activity-only pause, with the same HCI session on resume |
| `selftest_coex_wifi_ble_ieee802154` | Run every start order above. Exercise STA scan, connection and connected UDP traffic with BLE advertising and connected exchanges while the 802.15.4 end-device and Pending workload is active. Cycle each protocol while scoring the surviving pair, including BLE controller stop/start with Wi-Fi traffic and live RX. Rejoin and score all links again | Each link meets its timing and loss-accounting criteria during triple operation and departure/rejoin. Restore and progress checks pass across shared reset. Verify scheme votes for each surviving subset, with no unaccounted result, missed ACK credit, leaked ownership or stuck producer |
| `bench_coex_register_ownership` | Trace the listed shared writes in every start order, across live reset and restoration, during protocol Disable, pre-init rollback, final timer retirement and fresh acquire. Run both K branches in ordinary service and final Close, starting with each restorable bit-8 setting. Record CCM status before TX, after launch and at the hook, so a missing launch distinguishes an already-set bypass bit from one set during TX or STOP. Initialize the public C6 temperature sensor and continue reads through last-modem shutdown | Observed writes match the address, width, mask and owner ledger. Keep the arbiter gate through final timer and request readback. Score the failed pre-init, each final retirement and each fresh acquisition in separate trace windows. Verify the fresh opening precedes its close and reject any reopening after a scored close. In both K branches bit 8 is zero during the call and bits 8:0 match the saved policy before release or rearm, with no PPDU or late DMA. With public TSENS ownership, bit 22 stays set through PHY shutdown and readings continue under the shared lock. A PHY-only sensor follows the PHY power request |
| `bench_coex_shared_reset` | Request BLE start, BLE stop and shared reset at each portable phase and around END, ACK, STOP, K and Pending expiry boundaries. Include W and co-latched C/T TX_DONE plus Pending ACK, a deferred Receive behind an expiring window, and quiet I with idle policy enabled. Include Disabled, Deinit, Sleep, active RX with Wi-Fi traffic and quarantined D. Inject failed retirement, reset readback, restore and rollback | Verify retirement before pulse, both reset edges, explicit BTBB restore with an incumbent lease and ZB policy readbacks before rearm. Preserve earned results and the original ACK deadline and flags. Check interruption and original cutoff, promotion of deferred Receive before ordinary RX when due, no spurious RX start from idle policy, and fresh DMA identity. Verified local recovery defers admission until RF cleanup. Unverified retirement or restore panics |
| BLE transport retirement in `bench_coex_shared_reset` | Overlap BLE stop and incumbent reset with HCI command/ACL submissions, a blocked receiver and active IRQ, NPL and scheme callbacks. Run with both surviving protocols generating traffic. Exercise failed drain, verified rollback and restart | The HCI fence rejects new work and wakes the blocked receiver. Both trial tasks observe closure before the reset exit boundary, and the receiver returns before its queue timeout. Admitted work retires before release within the frozen pre-park budget or the applicable park cutoff. A timed-out BLE drain panics before the pulse. No stale packet or callback reaches retired state or the replacement session. Verify BLE-local IRQ, timer and worker retirement and continued survivor progress while BLE dispatch is sealed |

Establish isolated and contended measurements under matched channels, traffic, peer
placement and power. Use IDF's qualitative matrix to choose scenarios. Record
the offered-load schedule, run length and scored intervals with the bench evidence. Force and observe classified breaks, verify held ACK flags and
sequence/terminal accounting, and rerun the base close, turnaround, ramp, CCA/ED
and watchdog probes under the same competing load. Capture both K branches in
service and Close. Prove fresh post-hook retirement and no PPDU or stale DMA
attribution with peer traces. Exercise both PTI setters and K with cache off and
the installed adapter clock. Run with the highest application priority busy and
verify PHY refresh, scheme service and every active link against their budgets.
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
observed RX rearm within one observation window. The worker retains tags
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
the selected protocols together. Grouped builds include the self-tests that
support the isolated link. Selecting an incompatible self-test by name fails
at build time. The frozen lifecycle schedule identifies the
links expected to be active in each scored interval, including surviving links
while another protocol is off. Score Wi-Fi scan, association and DHCP separately
against a completion deadline for each stage. Capture completion timestamps
in the Wi-Fi event and lwIP status callbacks. Set the idle-RX policy off for
the Pending workload in both pairs and the triple. Score the other scheduled links
during each of those stage intervals. After cold start and Wi-Fi rejoin, score
the first two UDP probes as a separate `startup_wifi_udp_echo` stage within
the regular offered load. Score each startup offer through its own observation
deadline, even after steady offers begin. Retain the cohort tags through those
deadlines. This captures first-exchange costs such as neighbor resolution while
other active radios continue their scheduled traffic. The Wi-Fi workload holds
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

Use `-Dcoex_qualify=true` to score a run. Each expected protocol and direction
must deliver at least once per scored interval, including surviving-link
intervals. Every missing delivery needs a recorded, sequence-specific cause.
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
  home dwell (30 ms), covering the 120 ms active case. The association
  clock starts at `Wifi.connect`, after the explicit scan and its results
  have been cleared. Budget 5.46 s for the connect call's internal scan,
  1 s each for 802.11 authentication and association, and 10 s for the
  WPA-Personal four-way handshake, for a total of 17.46 s. In the pinned
  C6 `libnet80211.a`, `ieee80211_sta_new_state` arms the first two timers
  and `cnx_sta_associated` arms `cnx_handshake_timeout` via the millisecond
  OS timer callback. The latter has a 10,000 ms WPA-Personal path and a
  separate 1,000 ms path. The station uses `WIFI_FAST_SCAN`, while
  `wifi_sta_config_t.failure_retry_cnt` is documented for
  `WIFI_ALL_CHANNEL_SCAN`. The bench issues one connect call.
  The AP's association precedes key negotiation on the station. The
  supplicant's `wpa_supplicant_key_neg_complete` calls `wpa_neg_complete` on
  success, and the station must post `StaConnected` by the cutoff for the
  bench to pass the stage.
  [ESP-IDF station connection phases](https://docs.espressif.com/projects/esp-idf/en/stable/esp32c6/api-guides/wifi-driver/station-scenarios.html#esp32-c6-wi-fi-station-connecting-scenario)

  Set the survivor offer period to the steady 802.15.4 receive service-gap limit
  minus the round-trip latency limit and a 25 ms foreground polling allowance.
  Each stage reserves enough tags for an offer at entry and once per period
  up to its cutoff, rounded up to cover the final partial period. Wi-Fi
  qualification uses one fewer steady offer per interval to fit both
  startup cycles in the existing sequence space. The scorer checks actual
  receipt gaps, including at the stage boundaries.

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
  ordinary TX and RX. The portable MAC applies that priority and uses MIDDLE
  for ACKs. Wi-Fi DHCP follows association and uses the connected scheme.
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
  exchanges. Each startup stage must show timed progress. The arbiter supplies no
  protocol bound on how long it can deny RF during scan, association or
  DHCP. Bound startup offer-to-ACK and offer-to-echo latency by each offer’s
  observation window. Steady-state latency retains the MAC protocol bound.
  [Thread Specification](https://www.threadgroup.org/ThreadSpec)
  [OpenThread child supervision configuration](https://openthread.io/reference/config/group/config-child-supervision)
- **Wi-Fi startup and steady UDP echo.** The ESP-IDF v6.1.1 coexistence
  guide describes a TBTT-aligned connected period longer than 100 ms and
  gives the Wi-Fi/BLE connected 50/50 example. A slice raises arbitration
  priority. Dynamic preemption, AP scheduling and UDP provide no bounded
  echo or gap. Use the application's one-second observation window for both.
  Start the startup service window at the first UDP offer. The next cohort
  can begin while the first two offers are still waiting for their echoes.
  Score each cohort with its own tags and retain the original offer deadlines.
  [ESP-IDF RF Coexistence](https://docs.espressif.com/projects/esp-idf/en/latest/esp32c6/api-guides/coexist.html#coexistence-period-and-time-slice)
- **IEEE 802.15.4.** Use IEEE Std 802.15.4-2020 MAC PIB
  `macAckWaitDuration` (54 O-QPSK symbols for legacy ACKs),
  `macMaxFrameRetries`, `macMaxCSMABackoffs` and unslotted CSMA-CA.
  One attempt budgets the maximum PHY frame, the ACK wait, and the worst
  backoff and CCA duration. With the workload's zero retry settings, a
  CSMA attempt includes the initial backoff of at most seven 20-symbol
  periods and an eight-symbol CCA. The benchmark adds bounded port
  admission and terminal settlement time. Echo RX also budgets the peer's
  turnaround guard, admission and acknowledged response. Pending responses
  still need an SFD before the original Pending cutoff. The coexistence
  priority scheme gives no guaranteed grant interval. Use the one-second
  application service gap in steady operation. Record denied, preempted and
  retired operations by sequence. During Wi-Fi startup a missing probe needs
  a matching coexistence abort or, for RX, a counter increase within its own
  exchange window. A stage-wide delta or an echo without ACK leaves the cause open.
  [IEEE Std 802.15.4-2020](https://standards.ieee.org/standard/802_15_4-2020.html)

Service progress and gaps use only completions in the half-open scored interval. Offers made
before a stage closes can still earn delivery and latency credit through
their observation windows. Qualification requires timed receipt evidence.
Characterization emits one `COEX summary` per selected probe link before
the final self-test verdict, including startup or scoring failure. It reports
eventual delivery, lateness against the same latency bound, loss, timing
unknown, median, nearest-rank p95 and maximum. Unreached links print zero
offers.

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
firmware for the summary encoding. Unknown loss fails qualification.

The in-tree UDP peer is the `softap` image built with `-Dcoex_wifi_echo=true`
on UDP port 7. Its normal echo
returns `CZ` followed by run and sequence. This peer and the BLE echo peer
can send a failure notice containing the bytes `C!`, run, sequence and
one reason byte. The UDP reason is echo submission failure (1).
The BLE reasons are ATT echo write failure (2), peer queue overflow (3)
and disconnect with the echo still queued (4). The DUT accepts notices only
from the selected endpoint and only for the offered tag and protocol.
BLE keeps unsent notices for later attempts, including across reconnects
within a run. A notice may explain a matching absence. A valid receipt still
determines delivery, and a failed notice submission leaves the loss unknown.
Compare durations within each clock domain.

The shared-reset DUT retries an unconfirmed trigger with a fresh sequence
after settling any admitted TX and draining the previous stimulus. The DUT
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
restore distinguish an unavailable clock, elapsed cutoff, lock timeout and
failed proof. Reset authorization uses the same clock sample as the deadline check. The bench reports trigger, reset and peer-verdict errors
at their respective call sites.

The ESP-IDF v6.1.1 coexistence guide describes automatic scheme selection for
connected Wi-Fi and BLE. Its Wi-Fi power-save guide describes Wi-Fi sleeping
outside its coexistence slice even with `WIFI_PS_NONE`. The port uses the
controller status callbacks and the IDF default idle and ordinary TX/RX
802.15.4 priorities, with the IDF middle ACK priority. The qualification
workload uses the automatic scheme and applies no application preference or
BLE Mesh status flags.

Register ownership tests read idle PTI after using Sleep to retire the listening
arm. The pre-init rollback check samples the prior COEX LP clock after common
startup opens the modem APB domain and before acquiring the arbiter gate.
This also covers boots with only PHY temperature ownership. The tests bracket each recovery stimulus with a tagged peer arm
and verdict. The peer enters promiscuous RX for the window. The arm, close and
verdict controls use unacknowledged data frames, and the DUT allows peer RX
turnaround after receiving the arm verdict. Bounded, phase-spaced retries
retrieve the cached verdict and report each control terminal. The peer counts
every other received frame, including standalone ACKs, and every data RX CRC
reject in the window. A nonzero count, an RX overrun or a missing verdict fails
the off-air check.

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
- H2 coexistence and external GPIO coexistence.
- Timed TX/RX, custom PTI configuration and modem-sleep retention.
- New public BLE controller shutdown API and legacy driver deletion.
- Thread/Zigbee stack and portable interface extensions.

## Open questions

- GAP-iram: static analysis cannot bound the cache-off call graph through indirect vendor and ROM calls. Hardware runs cover the paths they exercise.
- GAP-recovery: the natural condition that clears C6 CCM status bit 18 is unknown. The register bench forces it.
- GAP-count: the wrap and clear behavior of the C6 coexistence counters is undocumented, so they support diagnostics and not accounting.
- GAP-load (#159): the interrupt load of RX coexistence breaks while Wi-Fi is active is unmeasured.
