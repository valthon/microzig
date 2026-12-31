# ESP32-C6/H2 IEEE 802.15.4 radio

Covers: drivers/src/base/IEEE802154_Radio.zig, drivers/src/base/ieee802154_radio_tests.zig, port/espressif/esp/src/hal/radio.zig, port/espressif/esp/src/hal/radio/, port/espressif/esp/src/hal/analog/esp32_c6.zig, port/espressif/esp/src/hal/systimer.zig, port/espressif/esp/src/hal/system/esp32_c6.zig, port/espressif/esp/src/cpus/esp_riscv/esp32_c6.zig, examples/espressif/esp/src/selftest_ieee802154.zig, examples/espressif/esp/src/selftest_ieee802154_sec.zig, examples/espressif/esp/src/selftest_ieee802154_iface.zig, examples/espressif/esp/src/selftest_ieee802154_filter.zig, examples/espressif/esp/src/ieee802154_bench.zig, examples/espressif/esp/src/zigbee_fault_log.zig, examples/espressif/esp/build.zig

## Purpose

Implement [the portable radio contract](ieee802154.md#interface-guarantees) for the ESP raw MAC
([#49](https://github.com/valthon/microzig/issues/49)). Build and validate C6 first. H2 uses the
same state machine after its separate chip bring-up.

- The [C6 coexistence delta](esp-ieee802154-coex.md) governs candidate and qualified
  portable pair and triple images for [#40](https://github.com/valthon/microzig/issues/40).
  Production admits each set after independent hardware qualification. Legacy
  coexistence remains excluded. For exclusive operation, an incumbent RF owner
  prevents acquisition before any MAC, clock or PHY change or launch.
- OpenThread adapter internals ([#50](https://github.com/valthon/microzig/issues/50)) are out of scope.
- Retrofitting the harness to the nRF52840 driver is out of scope.

## Code map

- `port/espressif/esp/src/hal/radio/ieee802154.zig:Radio` and its helpers keep the synchronous
  API and behavior in legacy mode. Its host fixtures stay there.
- `ieee802154/portable.zig:Radio` provides the portable facade and slot 29 entry.
  `ieee802154/portable_mac.zig:Executor` supplies shared MMIO and timer evidence.
  `ieee802154/portable_variant.zig` selects the MAC bank, PHY lifecycle and power encoding.
  Portable image-boot targets use `with_portable_ieee802154` to place ISR helpers
  and compiler-generated constant data in internal RAM. C6 coexistence uses
  `with_portable_ieee802154_coex` for its linker layout and ABI. An application hook
  that runs with cache disabled must also keep its code and context in RAM.
  Their HAL declares every top-level name of the shared HAL, so features such as the C6 LP
  companion work unchanged. A missing one fails the build.
- Portable mode uses a reducer and MMIO executor. Reuse clock/reset, register protocol and pure
  frame/header/ACK helpers where the legacy fixtures keep passing unchanged. The reducer takes
  state, calls, hardware evidence, timer events and entropy, and emits state changes and register
  actions. Foreground and ISR use the same executor. The reducer imports no chip, blob or MMIO.
- Migrate `selftest_ieee802154` to the portable API. Keep its peer, antenna and boot-test presets.
  Keep the security self-test in legacy mode.
- The linked portable coexistence tests and selection failure probes run
  under `test-coex-ieee802154` in the ESP examples. Legacy stays single-radio.

Portable applications can opt into probe evidence by declaring
`pub const esp_ieee802154_probe_peer = {};` in the firmware root module.
This enables `Radio.probe_diagnostics`, including per-poll observations
and cumulative CRC rejection counts. A rejected frame's bytes remain
borrowed until the next poll.

Portable applications can also opt into the [first-fault record](#first-fault-record)
by declaring `pub const esp_ieee802154_fault_record = {};`. This enables
`Radio.fault_record`.

## Invariants

- `microzig_options.hal.radio.radios.ieee802154` gates both modes. An enabled image selects exactly
  one of legacy or portable at comptime. Selecting both is a compile error. A portable image
  explicitly installs one level-triggered handler in slot 29. Map ZB_MAC and one image-selected
  `system.CPU_Interrupt` source to that slot on Enable. The software source pends work and wakes.
  Use `expect_handler` and reject resource collisions at comptime. An opted-out image has no
  802.15.4 vector binding, handler, timer state or new blob reference. Compare loadable ELF
  sections and final flash bytes with the base at identical build paths, with the same toolchain
  and options. Require exact ELF and flash identity for images without radio code. For stock
  radio images, compare loadable sections and allow the ELF hash, checksum and digest in the ESP
  image to reflect debug changes. Compare symbols and slot disassembly for the C6, H2 and C3
  controls.
- Use one stationary handle and a masked singleton route. Follow the portable [consumer
  trace](ieee802154.md#7-interface-consumer-trace), [contract across consumers](ieee802154.md#contract-across-consumers),
  [Overrun report](ieee802154.md#3-events--phases) and [Sticky fault](ieee802154.md#lifecycle-result-paths).
  Only dequeue of a terminal releases its operation token. Poll invalidates the previous frame
  view. Transmit can copy from that view first. Preserving poll leaves the FIFO and fault intact
  when disabled or faulted, including a fault discovered during the call.
- Reserve a result slot and bind the aligned data DMA buffer before any data RX arm. Hold both through its ACK.
  Sender ACK RX has private DMA and uses the TX terminal reservation. With no data RX capacity,
  keep packet RX and both ACK producers off. Mark starvation only when RX would otherwise arm.
  Poll reopens a live RX context when capacity returns.
- Resolve old latches at foreground commitment before admitting work, changing a request or taking a FIFO head. Sample evidence before clearing it. Use STOP,
  clear and rearm to delimit the active arm. Masking IRQs leaves hardware live.
- Keep descriptors and ISR data in internal RAM. Copy an accepted data frame from the
  MAC's RX buffer into its reserved result slot at RX_DONE. A later reception on the
  same arm can write DMA without modifying the saved frame. Peer ACK RX uses its
  reserved slot directly. Poll borrows the result slot and reconstructs valid FCS in foreground.
  TX stages at most 125 MAC bytes
  outside the mask in a 128-byte slot with PHR and FCS placeholders. Recheck admission before
  committing the staged slot. The ISR writes an enhanced ACK into its dedicated slot. With
  `ieee802154_enhanced` enabled, Resolve builds and seals it there before it settles the received
  frame, and copies that frame only after Notify ([ESP OpenThread](esp-openthread.md) proposal 17).
  The ISR copies no frame or event union by value and never logs, allocates or waits for foreground.

### Admission and handoff

Settle pending latches and any due role under the admission mask before changing the
request, dequeueing a FIFO head or choosing a successor.

**Quiet RX commitment.** Prepare the STOP deadline before the final guard. Revoke only
launch routes that are already obsolete. If the guard declines STOP, keep the active
arm's timer roles and discard the tentative STOP deadline. Under the same mask, read `ieee802154_ll_is_current_rx_frame`
and check for an owed or active legacy or v2 ACK. Check for already latched RX END
and ACK evidence after the status read. If the status or evidence shows a live
exchange, settle it in R, B or A with its existing deadline. TX, ED, CCA and retune
return Busy while that guard holds and get the shared progress wake when it reopens.
Setters publish for the next arm. Response expiry suppresses window rearm and leaves
the exchange to finish. A quiet backoff transition instead charges a busy assessment
if it finds an exchange. Same-channel renewal follows the Receive request rules.

If the guard is clear, issue STOP in the same fast masked section. Enforce the
guard-to-effective-STOP bound in table 5. A reception beginning after the guard can
reach at most an unfinished frame before STOP takes effect. Frame ownership starts
at a valid RX END on a reserved arm. The arm binds request identity. SFD supplies a
timestamp but earns no result. An unfinished reception cut by STOP is an ordinary
wire loss without a result, ACK or overrun.

**STOP settlement.** Follow the vendor producer order with one event snapshot after
verified STOP. Arm the deadline before the command. Wait only on process status until
the MAC is stopped, then take the snapshot with its latched abort reasons. Check
`TX_PROC`, `RX_PROC`, `ED_PROC` and `ED_TRIGGER_TX_PROC` in
`IEEE802154_TXRX_STATUS_REG`. ESP-IDF's C6/H2 `soc/ieee802154_reg.h` defines these
fields. Its `ieee802154_common_ll.h` exposes RX/TX substate and abort reasons through
`ieee802154_ll_get_rx_status` and `ieee802154_ll_get_tx_status`. The in-tree legacy
`Radio.stop` uses the combined process flags for retirement.

In service, decision, guard, ACK drain and final snapshots, sample process status
first, then EVENT_STATUS, then the reasons for latched aborts ahead of the
SYSTIMER sample. The register order follows ESP-IDF v6.1.1
`esp_ieee802154_dev.c:ieee802154_isr`. An idle process
sample precedes all latch evidence used to conclude that the producer has retired.
A busy sample can settle an earned result, but retains the producer's identity and
blocks DMA reuse and successor launch until verification. A busy TX or chained CCA
can still enter peer ACK wait, so an inactive RX flag alone cannot prove that no ACK
is owed. A snapshot that advances TX through ACK wait retires the peer RX producer,
even when the same snapshot settles the peer terminal.
After ACK_TX_DONE, ACK timeout (16) or ACK coex abort (18), a busy sample
still requires retirement of the same DMA arm. Issue STOP in the same masked
dispatch under the post-ACK timing bound in table 5. Both RX_STOP and
TX_ACK_STOP are commanded aborts for this handoff. RX_SFD or RX_DONE in STOP's
final snapshot faults with `radio_timeout`: the bound was missed, or a frame met
the STOP within it (table 5). Publish the
reserved frame using its own ACK terminal before recovery. Coalesced latches
cannot establish the ordering of a successor's events.

The STOP latch follows the MAC substate at the command boundary. These encodings
come from ESP-IDF v6.1.1 `ieee802154_common_ll.h`. The vendor paths are in
`esp_ieee802154_dev.c`.

| MAC substate at STOP | Commanded abort | Vendor path |
| --- | --- | --- |
| Data RX before our ACK or after ACK_TX_DONE, ACK timeout (16) or ACK coex abort (18) | RX_ABORT, RX_STOP (1) | `stop_rx`. The C6/nRF52840 interop trace confirms RX_STOP after ACK_TX_DONE. |
| Our ACK in flight | RX_ABORT, TX_ACK_STOP (17) | `stop_tx_ack` |
| Chained CCA or sender TX | TX_ABORT, TX_STOP (17) | `stop_tx_cca` delegates to `stop_tx` because TX may already have started. CCA_FAILED (24) and CCA_BUSY (25) are assessment outcomes. |
| Peer ACK RX after ACK-requesting TX_DONE | TX_ABORT, RX_ACK_STOP (1) or TX_STOP (17) after the peer watchdog's STOP, verified or not (an unverified one faults with `radio_timeout`, or under C4 with the clock's fault) | `isr_handle_tx_done` advances to RX_ACK, handled by `stop_rx_ack`. The MAC can report sender STOP after software entered W. This applies to the software peer watchdog on every chip, standalone C6 included. A valid co-latched ACK still earns completion. |
| Standalone ED or CCA | RX_ABORT, ED_STOP (25) | `stop_ed`, `stop_cca` |

A data RX retirement can also see TX_ACK_STOP after software releases a busy
arm without an ACK obligation when hardware auto-ACK is enabled. RX_DONE with
finished DMA or ACK_TX_DONE can establish this retirement path even when a
co-latched reject that retires the arm suppresses delivery and ACK credit. Accept
this commanded abort or a classified ACK timeout or coexistence loss after
STOP with no successor SFD or END, and keep the DMA pin through the final snapshot and stale clear. After a data
reject that retires the arm, such as reason 7, a late RX_DONE can precede STOP. Accept
reason 17 with that RX_DONE and no new SFD or ACK_TX_DONE, and drop the frame:
its ACK was stopped, so the sender retries. For an active
data arm whose first RX_DONE is in the final snapshot, reason 17 requires a
classified ACK obligation. C6 can latch TX_ACK_STOP while waiting for software
to generate the enhanced ACK, as observed in req-023 `B-c6test-close-test.log`
(arm 176, close 106). Its guard had no RX_DONE, the first reducer observation
of RX_DONE was in the verified final snapshot with reason 17, and the capture
shows the request without an ACK. ESP-IDF v6.1.1
`esp_ieee802154_dev.c:isr_handle_rx_done` installs the enhanced ACK buffer and
calls `ieee802154_ll_enhack_generate_done_notify` after RX_DONE. When STOP cuts
this wait before Notify, publish the received frame with both ACK flags clear.
For enhanced ACK in this path, a claimed ACK completion faults with
`producer_revocation`: software never launched that ACK. For legacy ACK,
independent ACK completion still earns its result. On an unverified STOP
either kind settles the same way before the retirement fault, `radio_timeout`.
ESP-IDF v6.1.1
`esp_ieee802154_dev.c:isr_handle_rx_done` likewise issues STOP for frames
rejected by its software frame-type policy.

All earned completions must be visible by the snapshot after the process flags
certify quiescence. Settle it in the order below, suppressing rearm and retries. Clear only the
bits consumed from that snapshot. Any later latch belongs to the verified retired
producer. Discard it at the pre-arm stale clear with producers still off, before
enabling the successor or releasing its DMA for reuse. If the status wait times out, take one final snapshot before reset or isolation.
An abort only the issued STOP explains settles in it as after a verified STOP, and the fault is
`radio_timeout`, or under C4 the clock's: what failed is verifying that the MAC retired, not the producer.
Settle only complete evidence with finished DMA: RX END with its frame, own ACK done,
TX_DONE for a frame that requested no ACK, a matching ACK_RX_DONE, and ED/CCA done.
TX_DONE without an earned match for an ACK-requesting frame yields no_ack. Apply the lifecycle fault results to the
remaining work. No normal close returns before verified retirement.

Use this precedence for the final snapshot. Only current-producer reasons qualify.

| Evidence | Final snapshot result |
| --- | --- |
| Successor RX evidence before or during retirement after our ACK | Fault with `radio_timeout`. In R/B, an already serviced SFD followed by a fresh RX_SFD and RX_DONE makes ACK evidence ambiguous, including TX_ACK_STOP. The same pair on a busy auto-ACK arm cannot establish the pre-STOP retirement marker. Report the owned RX as aborted without copying DMA. In A, publish the saved payload. Clear `ack_sent` and `acked_with_frame_pending` if the successor has reached RX_DONE or the terminal evidence cannot otherwise identify the first frame's ACK, regardless of the latest abort reason. Preserve an ACK result already settled before the successor appeared. |
| First RX_DONE in the final snapshot with RX_STOP and no ACK terminal | Publish the ACK-eligible frame with both ACK flags clear. Verified RX_STOP can replace an ACK-loss reason. |
| First RX_DONE for a classified enhanced ACK request with TX_ACK_STOP and no ACK_TX_DONE | Publish the frame with both ACK flags clear. The STOP interrupted the wait for Notify. An unverified STOP then faults with `radio_timeout`. |
| Unknown or uncommanded abort for the retiring producer | Fault with `producer_revocation`, even if the status wait timed out. Preserve earlier results. |
| Chained CCA_FAILED or CCA_BUSY with current or remembered on-air or peer SFD evidence | Fault with `producer_revocation`. MAC status can prove transmission even when SFD is missing. |
| Chained CCA_FAILED or CCA_BUSY with no conflicting evidence | Commit only after verified retirement. FAILED publishes `failed`. BUSY charges one assessment and reports channel-access failure if exhausted. Cancellation prevents another attempt. |
| Complete RX, ACK, TX or measurement evidence with finished DMA | Settle the earned result before release or recovery. Apply the arm-specific precedence below to co-latched evidence. |
| Measurement without an earned result in the final STOP snapshot | Publish `Aborted` before clearing stale latches or recovering from the status timeout, even without an abort latch. A STOP that only retires a piece of an energy scan publishes nothing ([between pieces](#pieces-states-and-ownership)). |
| Status wait expired without an invalid abort | Record `radio_timeout` after settling complete evidence. Apply lifecycle fault results to the remaining work. |
| Verified retirement with no earned terminal | Publish any owed lifecycle cancellation before stale clear. Hold DMA leases until retirement and stale clear are complete. |

- **R/B** use `stop_rx`. Use SFD metadata, then settle valid END and any latched
  own-ACK completion in that order. A valid END owns its reserved result and its
  owed ACK finishes before publication. An ACK still owed at the guard finishes
  in R/B/A before STOP commitment. A completed frame that fails wire validation
  drops result ownership without consuming the explicit request, even if STOP
  faults. Its DMA remains pinned until verified retirement and stale clear or reset.
- **A** finishes normally before a control handoff. Sleep, Disable and enabled Deinit
  may synchronously wait on the existing ACK deadline in A with IRQ service available
  and rearm suppressed. The wait ends when a settlement ends A. A latch that leaves A
  in place, such as RX_ABORT 7 in a coexistence image, is settled and cleared alone, and
  the wait goes on to the same deadline or park cutoff. The ACK has the same time here as
  under interrupt service. After its terminal, verify quiescence and close if needed.
  IDF `stop_tx_ack` and the enhanced-ACK branch of `stop_tx` can stop the ACK and
  deliver RX immediately. The portable drain preserves the owed ACK and its verified flags.
- **C/T** use `stop_tx_cca` or `stop_tx`. Settle a proven TX SFD first, then TX_DONE,
  then any peer completion already latched for that attempt. If STOP cuts a TX
  that MAC status proves started, reconstruct a missing SFD before its abort terminal. A completed non-ACK TX
  yields sent. A TX that reached ACK wait yields the earned match or no_ack. Unfinished
  TX yields its reserved abort unless fault or an earned terminal dictates its result.
- **W** uses `stop_rx_ack`. Retire the ACK wait and settle an earned matching candidate
  before clearing the peer latch set. Without a match, publish no_ack without retry.
- **M** uses `stop_ed` or `stop_cca`. Capture a valid peak or clear result before the
  vendor clear. Publish the reserved Aborted result if the measurement was unfinished.
- **I/D** have no arm to settle. Skip STOP when already quiescent. D observes the
  stored retirement state without accessing the MAC.

A STOP snapshot can contain an earned RX END and its ACK terminal. Use the original
reservation and preserve the verified flags. `bench_close` must establish that the
quiet guard and STOP preserve ACK ownership, that earned latches are visible by the
post-quiescence snapshot, and that the stale clear cannot erase successor evidence.

Sleep, Disable and enabled Deinit may retire unfinished RX, TX and measurements. They finish
an ACK already owed in A, or use the fault path if its terminal fails. Retirement is synchronous.
A timeout faults and attempts reset and isolation. Fault terminals cannot retain a producer
for STOP. After verified reset, the next Enable starts with no retiring producer. Quarantine
storage if retirement cannot be verified. Keep every admitted operation's terminal reservation
through dequeue. Never advance
the FIFO on a preserving poll that encounters a fault, including during recovery rearm. The
sticky record survives verified retirement and Enable. Results staged by the faulting call
use null timestamps, including a nested peer ACK timestamp. Preserve earlier results, verified
ACK flags and FIFO order. Publish one wake after final commitment and preserve it across isolation.
A refused admission or retiring arm raises no overrun. Only an RX continuation that would arm
without capacity starts a starvation episode at the current FIFO boundary.

Rearm with vendor `enable_rx` ordering. Bind the data RX DMA, then issue RX_START.
TX after a quiet backoff slot uses vendor `tx_init` and `ieee802154_transmit_internal`
ordering, including chained CCA→TX. Keep RX on the TX channel while waiting for a future
slot. Where backoff listening would start or restart, at TX admission or after any service that
retired its arm, flush the pending actions and sample the clock first. If the slot is already due
by then, stop TIMER0 with its latch, consume the slot and launch chained CCA from quiescence in the
same service. Starting RX there would only delay the CCA by an RX start, a second service entry
and a STOP. No frame is lost by it: no arm was live. This check charges no busy assessment, because
nothing owns RX: a slot that settles in the same sample as an RX or ACK owner is charged before,
and only the slot drawn after it reaches the check. A slot that falls due after the check waits
for its TIMER0 service. At slot
service, a live RX/ACK owner or its co-latched completion charges one busy assessment.
A busy CCA resumes listening for the next slot. Only a failed sender ACK wait consumes
a frame retry.

Follow the nRF [Receive request context, Window renewal, Window expiry and RX continuation](ieee802154.md#receive-request-context)
with these ESP rules:

- An ordinary arm binds the current explicit request sequence when it starts. The binding
  survives a missing SFD latch and a same-channel renewal that does not rearm. A delivered
  frame consumes the one-shot sequence bound to its arm without consuming a later renewal.
  Whether the request was one-shot comes from the arm's pinned idle policy.
  Response, backoff and sender ACK arms bind no request. The STOP snapshot and immediate ACK
  carry the original binding. Rejects and aborts consume none.
- Receive checks Disabled and then admitted TX/ED/CCA before channel validation. A request matching
  the live response channel renews in R or response-origin A. Replace the deferred channel and
  sequence. Keep the original timer and let the current arm finish. A request matching only the
  outstanding ordinary channel renews behind the window if no conflicting frame or ACK owns RX.
  A mismatch with both channels needs a quiet mode close. An active frame or owed ACK returns Busy.
- On natural expiry, consume the TIMER0 role once and promote a deferred renewal to the explicit
  request and persistent channel. An ESP arm owns a valid END before STOP takes effect,
  including an END after the timer expired while the arm was finishing. nRF uses an ADDRESS-time cutoff.
  ESP uses the reservation and vendor receive status/STOP sequence because auto-ACK can already
  have launched. Finish an owned frame or ACK in its ordinary phase. Close a quiet arm immediately.
  Expiry prevents another response arm. It never suppresses a frame or its ACK flags.
- Before renewal or operation admission, settle a pending or reached TIMER0 compare under
  the mask. An expiry that becomes due after commitment cannot replace the new continuation.
  A successful TX, ED or CCA retires a still-live response and discards only its deferred
  renewal. A renewal already promoted by expiry survives.
  Sleep, Disable, Deinit and fault retire both kinds of request. At verified quiescence resume the
  admitted operation first, then a live response, then an explicit request, then the idle policy.

For standalone CCA in I or R, use [Logical assessment channel](ieee802154.md#receive-request-context).
Under the admission mask, settle the final TIMER0 cutoff. Snapshot the channel before an accepted
operation retires any still-live response. Prefer live response, then explicit request, then
the persistent RX channel. An old response arm on B does not override a request on A after expiry.
A deferred renewal promoted on B selects B. ED validates and snapshots its explicit channel at
the same point and keeps it across retirement. Follow the [nRF post-expiry CCA regressions](ieee802154.md#6-spec-rules).

### Settings publication

Setters validate and publish one complete generation without returning Busy. If a frame
is on air or an ACK is owed, publish the committed generation in memory and return.
The exchange still uses its arm's pinned generation for filtering, ACK power and Pending.
The next arm applies the latest committed generation. With quiet listening RX, run the
single-snapshot STOP sequence and rearm with the staged generation before returning, if
the resulting policy still calls for RX. Keep the existing channel and timer role for a
continuing response or backoff. With no listening arm, publish for the next arm. TX and
measurement keep their own settings.

On a handoff or replacement-arm fault during the setter, preserve the previously
committed generation and latch the sticky fault. Fallible setters return Aborted and
void hooks return with the fault pollable. A later dispatch that fails to arm RX after
a successful publication reports its own fault and keeps the committed generation.

An idle-policy true→false retires the ordinary request and deferred renewal at publication.
A live response keeps its cutoff. An explicit `set_rx_on_when_idle(true)` in I
starts RX on the saved channel before returning, even when true was already committed. Reserve credit and DMA and
verify startup before publishing the generation. If capacity is unavailable, commit the policy, report starvation and start RX when
capacity returns. A startup fault
keeps the previous generation and returns Aborted with the sticky fault pollable.
An explicit true while idle RX is already requested leaves the generation, arm and
timer intact after settlement. An armed RX is not such a request: the arm of a receive
window, or the ACK it owes, serves its window. There an explicit true records the request
and publishes like any other setting. With an admitted operation that cannot start an idle arm, apply true at
the next continuation. An unchanged false keeps a pending one-shot. Apply
the new policy at the next continuation decision.

A committed true policy can be suspended: no idle RX starts then. Enable starts with it
suspended, and Sleep, Disable and a fault suspend it. An accepted Receive, an explicit true or
an admitted TX resumes it. A TX therefore ends in idle RX on the saved channel after every
outcome, also one that a coexistence break cut short, and that RX takes the place of a Pending
response window. The admission decides this, not the completion: a later Sleep, false or fault
suspends the policy or turns it off before the TX ends. A timed TX resumes the policy only when
it leaves its queue, at its launch stage or as `missed`: until then nothing listens after a
Sleep. Its later ends follow the same rule. A refused TX, ED and CCA leave a
suspended policy suspended. A client that must stay off the air after its TX turns the policy
off.

With `ieee802154_enhanced`, a TX terminal can set the policy too. A request with `receive_after` that ends
other than `aborted` or by a fault replaces the ordinary request with idle RX on the TX channel and sets the policy
true in all three generations, so that a setter in progress commits it. `sleep`, `disable`, `deinit`
and `set_rx_on_when_idle`, an unchanged value included, withdraw that request before they settle
([ESP OpenThread](esp-openthread.md) proposal 15).

### Review rulings

R3, R7, R10 and R12 apply in the ordinary phases and, where relevant, the single STOP
snapshot. Their H cells are moot. R4 retains the original arm's reservation through END
and any owed ACK. R8's vendor sequence qualifies quiet close at the status-to-STOP race.

C1's ownerless H admission restriction and C8's deadline for producers launched inside
or after STOP are moot. The STOP sequence admits no other call and starts no producer.
C3's retained-W case reduces to W and the C/T STOP snapshot. C10's retained-H case reduces to the data END
rule in R/B and the STOP snapshot. Every actual launch still has a deadline.
The reference model below specifies C7's oracle.

### Capability decisions

Report `energy_scan`, `csma_backoff`, `transmit_retries`, `ack_timeout`, `sleep_to_tx`,
`rx_on_when_idle` and `src_match` as true, matching nRF. The portable implementation depends on
all hardware gates below. A failed gate reopens the design.

- Without `ieee802154_enhanced`, both security capabilities are false. Generate a minimal unsecured ACK for eligible
  unsecured v2 requests. Deliver secured v2 RX raw without a secured ACK. TX preserves caller
  wire bytes including the MIC. Match v2 ACK identity by DSN or suppressed-sequence addressing.
  A correlated secured peer ACK can be returned raw. Its unauthenticated Pending does not start
  a response window.
- With `ieee802154_enhanced`, the portable driver reports `enhanced_ack` and `transmit_security`.
  It admits the same ACK correlation forms, secures eligible v2 replies and takes a TX counter at
  the TX or CCA→TX command. [ESP OpenThread](esp-openthread.md) defines the timing, security and
  qualification rules. It also reports `receive_after_transmit`, at every CPU clock (proposal 15 there), and accepts
  energy scans longer than 65,535 µs (proposal 16 there). Without the option that bit is false and the
  interface refuses `receive_after` as Unsupported. In every build a scan runs as
  [short detections](#energy-scans-in-pieces). `set_accept_unaddressed` enables the MAC's PAN coordinator filter and
  applies the Thread address rule in software to the frames that this filter passes (proposal 13 there).
- Source match uses 16 short and 16 extended entries. Add is idempotent, full is NoSpace, and
  removing a missing entry is NotFound. Clear by kind. Set Pending for an eligible possible Data
  Request from a matching source. With matching disabled, use the shared conservative Pending
  policy. Override legacy Pending with `ACK_FRAME_PENDING_EN` and encode Pending in the v2 ACK.
  Use `PAN_COORDINATOR` to admit destinationless same-PAN frames without ACK. The H2 sets
  `FILTER_ENHANCE` with it, see [ESP OpenThread](esp-openthread.md#13-address-filter).
- `bad_fcs_delivery` is false. Vendor `esp_ieee802154_dev.c:ieee802154_rx_frame_info_update` shows
  RSSI/LQI in place of FCS. Recompute the exact received CRC only for CRC-good frames. Without
  `ieee802154_enhanced`, timed TX and RX are false: reject `tx_at_us` with Unsupported, and the
  timed RX slot is null. With it, where [ESP OpenThread](esp-openthread.md) proposal 6 offers them
  (its qualified CPU clock and build, and its coexistence exception), they follow its proposals 6 and
  7 and its tables. The bad-FCS slot is null.
- Emit one `tx_started` per on-air SFD before `tx_done`, including retries. An immediate ACK or
  busy CCA spends no attempt. A nonfault terminal without an on-air attempt uses timestamp zero.
  Valid TX_DONE proves an attempt even when its SFD latch was missed. Use the
  end-based SFD estimate in table 5 and emit the owed start before any terminal.

## Design tables

### 1. Phases

FG means serialized foreground. Resolve means ISR or masked foreground executor.
GAP-close covers synchronous STOP. GAP-watchdog covers failed retirement. Backoff and response
roles can remain live in A.

| Phase | Hardware doing | Entered by | Left by | Transition owner |
| --- | --- | --- | --- | --- |
| D — disabled | Sources isolated, no DMA. An unverified retirement holds storage in quarantine. | Init, Disable, fault teardown | Enable after verified retirement and successful acquisition | FG publishes enable, FG/Resolve seals disable |
| I — enabled idle | MAC quiescent, RF lease and clock held | Enable, drained operation without RX continuation, Sleep | Receive, accepted TX/ED/CCA, teardown | FG admits, Resolve arms |
| R — receive | One reserved data arm, or stopped while starved. Ordinary or response context. | RX continuation or Receive | RX completion/refusal, response cutoff, accepted handoff, controls | Resolve resolves ownership, FG chooses request |
| B — listening backoff | Single data arms on TX channel between slot checks. RX off for a slot already due when listening would start, starvation, per-frame turnaround or a verified handoff. | TX admission, busy assessment, missing ACK retry | Due idle slot, owned frame generates ACK, cancel, exhaustion | Resolve |
| A — immediate ACK | MAC legacy auto-ACK or minimal v2 ACK. Holds completed data slot. | Eligible reserved RX END | ACK done or ACK-specific failure, then saved RX/TX or close | Resolve |
| C — CCA for TX | MAC assesses then auto-launches the admitted TX if clear | Due quiet slot or immediate CCA at zero budget | TX SFD, busy or failed assessment, control close | Resolve |
| T — TX | Data DMA on air or direct launch awaiting SFD | Direct TX, or SFD from C | TX done, abort, control close | Resolve |
| W — sender ACK wait | MAC TX→RX turnaround and filtered ACK DMA | TX_DONE for ACK-request TX | Matching ACK, MAC timeout or peer watchdog, whichever comes first, abort/control close | Resolve |
| M — measurement | Standalone peak ED or CCA, no packet owner. An energy scan runs one piece after another ([pieces](#energy-scans-in-pieces)) | Admission after quiet handoff | The last piece's or the CCA's ED_DONE, an abort, control close | Resolve |

### 2. Ownership

Mask means one FG caller at a time and IRQ masking for shared state. MAC and software work
use the same IRQ. Keep departing context and staged changes local to close. Initial values are set before any producer is enabled.
GAP-close covers arm retirement. GAP-watchdog covers terminal deadlines and quarantine verification.

| Field | Written by | Read by | Guard |
| --- | --- | --- | --- |
| Routing owner, RF lease and IRQ resources | FG init/enable, teardown releases ownership in reverse order | FG lookup and the shared IRQ | Check the IRQ route before RF preparation and recheck under the same mask as MAC acquisition. Verify isolation before clearing owner |
| Phase, enabled/sealed flag, quarantine | FG admission and Resolve | FG and Resolve | Mask. Quarantine survives draining a fault |
| Requested RX channel, explicit and deferred sequences, idle policy | FG records/renews/cancels; Resolve consumes or promotes, and with `ieee802154_enhanced` replaces them at the terminal of a TX with `receive_after` | Resolve restores RX | Mask. Keep arm binding and window generation separate |
| Active channel, arm ID, SFD sample and status | Resolve binds arm and samples time; hardware latches events | Resolve, FG RSSI and state | Mask. Retire identity after verified STOP or natural completion |
| Committed and arm-pinned settings and source-match generation | FG stages and commits, Resolve pins at arm | FG getters use committed; Resolve filters and generates ACK from the pin | Mask. Program new settings only on the next arm |
| TX staging and DMA bytes | FG writes; Resolve commits | HW TX, Resolve parses ACK identity | Private staging before admission. Retries reuse wire bytes. With `ieee802154_enhanced` enabled, Resolve verifies the DMA bytes before each launch |
| TX request context, NB/BE, PRNG, retries and last SFD | FG commits request/seed, Resolve advances | Resolve | Mask. Pin channel, effective power, CCA threshold and mode, and ACK wait at TX admission. Every launch uses that same configuration through backoff, reassessment and retry. With `ieee802154_enhanced` the context holds `receive_after`, which the calls that supersede it clear |
| Measurement context and saved result | FG snapshots logical CCA or explicit ED channel and the scan's end time; Resolve records each piece's level and the result | Resolve | Mask. ED_DONE is tied to the arm ID of its piece, the terminal to the operation ([pieces](#energy-scans-in-pieces)) |
| MAC timer roles and terminal deadline | Resolve arms and retires; hardware latches | Resolve and FG close | Mask. TIMER0 serves response or backoff. TIMER1 serves the current terminal wait or synchronous STOP. |
| RX and ACK DMA slots, metadata, ACK disposition | Resolve leases slots, HW fills RX/reads TX, Resolve commits completion | Resolve and poll | Mask dispatch, fenced DMA, ACK cannot release RX slot early |
| FIFO descriptors, indices and reservation tokens | FG grants TX/ED/CCA slot budget, Resolve grants RX slot and publishes, poll releases | FG and Resolve | Mask. Retain terminal token through dequeue; account for staged RX and unused attempt credits |
| Delivered-frame slot | Poll pins/retire, caller borrows immutable view | Caller or TX staging copy | Valid to next poll; never rearm DMA into pinned slot |
| Overrun marker, episode and saturating count | Resolve marks, poll updates capacity and consumes | FG/Resolve backlog | Mask. No FIFO slot; preserve first unread marker position |
| Sticky fault | Resolve records; poll consumes | FG and Resolve | Mask. First reason and saturating count. An opt-in image also keeps the [first-fault record](#first-fault-record) |
| Wake pending and saved wake | FG/Resolve request; IRQ or direct delivery consumes | FG and Resolve | Mask. Preserve across source clears |
| Notify hook | FG swaps before settlement | IRQ or direct delivery reads current hook | Mask. Hook schedules a drain without reentry |
| Public clock | Backend samples SYSTIMER; Resolve extends wrap | FG clock and SFD queries, reset verification | Mask. See the [clock-fault rule](#clock-fault-rule) |

### 3. Events × phases

GAP-close covers single-snapshot STOP settlement. GAP-turnaround covers ACK sequencing and GAP-watchdog
covers lost progress. `E/x/y` names the event and phase harness case. Discard retired-arm
evidence. Impossible evidence on a live arm faults.

### Clock-fault rule

- **C1 Latch.** Every failed public-clock read latches `clock_fault` exactly once, through a single latch function. A failed read is a snapshot timeout, a backward or ambiguous sample, or `stall_reads` identical reads. The first latch also sets `clock_unpublished`.
- **C2 Publish.** The masked section that latched the fault publishes it before it unmasks, if `clock_unpublished` is set:
  - in a phase other than D, the reducer applies `fault(.clock_stalled)`;
  - in D, it records `clock_stalled` in the sticky queue, marks the dispatch faulted and sets the wake. If `recovering` is set (a reset was already under way when the fault latched), it also adds isolate and reset; otherwise it adds no reset actions.

  Then it clears `clock_unpublished`. The choke points are the end of `State.flush`, after the executor applies its actions, and the end of dispatch. A foreground clock read outside a dispatch (`now_us`, `entropy_time`, entropy word checks, the park sample) calls the same publish helper before it leaves its critical section. Outside D and I a producer may be live, so the helper first reads one service snapshot and settles it under C3, and that settlement publishes the fault; if settlement faults for a reason of its own first, the next flush publishes the clock fault in D. Only settlement itself, which has just settled its own snapshot, publishes without this step. A flush that issued the handoff's STOP does not publish: the handoff's final snapshot does (C4). While `clock_unpublished` is set, the executor skips isolate and reset and `.clear` keeps the pending wake; the isolate and reset that publication adds while `recovering` run once `clock_unpublished` is clear. Publication never depends on whether this handle holds an IRQ route. An unrouted handle publishes through the queue, and it never writes a software-interrupt pending bit it does not own. As a result, `fault_pending` reports every latched fault, in D too.
- **C3 Stop.** From the latch until recovery under C5, nothing starts. That covers RX_START, TX_START, CCA_TX_START, ED_START, the TIMER0/1 starts, enhanced-ACK Notify, the ACK pending-bit write and the K hook, and with `ieee802154_enhanced` the timed-launch call and the radio deadline comparator arm ([ESP OpenThread](esp-openthread.md) proposals 6 and 8). STOP, isolate, reset, clear, timer stop, publish and wake are still allowed. With `ieee802154_enhanced`, so are the timed launch's route disable and the comparator's interrupt clear and disarm: each only retires a launch or wake source, so `ActionBatch.next` (`portable_core.zig`) must pass them after a latch as it passes timer stop. Once it latches, the executor drops every remaining start action. In a retirement batch it still runs the other allowed actions but skips isolate and reset until publication. C2 then adds the fault's own isolate and reset: through `fault(.clock_stalled)` outside D, and through the `recovering` branch in D. The reducer ends live work with the fault result: TX fails with no retry, an owned RX is aborted, a measurement ends with null, and a reserved frame counter is spent: `record_fault` ends the TX through `finish_tx`, which calls `spend_tx_counter`. A fault never returns a counter; a launch refused before its command returns it (`return_tx_counter`) before the refusal's fault publishes. A timed launch whose TIMER0 start write has been issued ([ESP OpenThread](esp-openthread.md) proposal 6) ends the same way, a clock fault on its own `now2` read included: `record_fault` queues the TIMER0 stop and the route disable before its isolate, so a stale route cannot launch later, and no overflow latch is read, since the counter is spent whatever the latch says. Evidence that a snapshot latched before its own clock read failed, or that C2's snapshot reads before publication, is still settled first, untimed: an SFD gives `tx_started`, a TX_DONE or peer ACK ends the TX, an RX END delivers the frame and an ED END the measurement (for an energy scan, only the ED END of a piece that was started as its last one), each with a null timestamp. Settlement then starts nothing, and the published fault ends only the work that evidence did not end; an ACK wait it ends fails without a no-ACK verdict. A reducer step that flushes and then continues (a due CSMA slot, settlement, admission) first checks whether that flush published the fault, and if so it launches nothing: the slot and settlement stop in D, and admission returns its credit and Aborted.
- **C4 Teardown.** A fault found at any point in Sleep, Disable, Deinit or a park counts as a handoff fault. That covers the guard, the ACK drain, the STOP wait, the final snapshot, any read after the final snapshot, K, clear_stale and isolate.
  - Disable and Deinit return HardwareFault, Sleep returns Aborted, and `clock_stalled` stays pollable.
  - Reset and isolation still run, and Deinit leaves the handle installed.
  - A park panics and names the step.
  - Handoff takes no clock read after its final snapshot. If it does, it checks C2 before it reports retired.
  - A fault found before STOP is published through C2's snapshot, so a TX the radio finished before the fault ends as sent and a peer ACK it latched as acked, not failed.
  - A fault in the STOP batch itself (its TIMER1 arm, `restore_in_time`, peer STOP's clock sample) still issues its STOP, and its flush does not publish. Handoff goes on to the STOP wait, which the faulted clock ends at once, and settles its final snapshot under C3 as stopped if that wait saw the MAC retired, an ACK STOP was not issued late and a park finished before its cutoff, and as uncertain otherwise; that settlement publishes the fault. An abort only this STOP explains (TX_STOP, RX_ACK_STOP, TX_ACK_STOP, ED_STOP, or TX_STOP after a peer watchdog) settles as this STOP's abort in both cases, as after any STOP: the fault reports `clock_stalled` once, not a revocation. Earned evidence still ends its work as before: a finished TX as sent, a latched peer ACK as acked.
- **C5 Recover.** Only an explicit Enable from D clears the fault, and only once any reset the fault started has been verified (the driver is neither recovering nor quarantined).
  - Recovery needs a raw advance within `stall_reads` reads with no backward step. The public timeline is then rebased so that public time continues monotonically from the last accepted value.
  - If recovery fails, the fault is published and Enable returns HardwareFault.
  - Restoring after a park never recovers a clock fault: it panics.

A `lifecycle_now` failure in an executor action (`restore_in_time`) latches through C1 and follows C2–C5. The K hook's clock follows the K paragraph below. Every other `lifecycle_now` site keeps the coex rule (ClockUnavailable, HardwareFault, or a panic, per esp-ieee802154-coex.md). The table says which clock each site reads. A park sample that fails publishes through C2 first, then panics under C4.

`run_break` reports an exhausted poll budget separately from a failed or backward read. Only a failed or backward read latches. When the budget runs out, the executor reads the public clock through C1 until the raw count changes or `stall_reads` reads pass. If C1 latches, the fault is `clock_stalled`; otherwise it is a K overrun under esp-ieee802154-coex.md's K deadline rule. This check runs only after K has already overrun, so it does not count against the qualified K budget; GAP-launch records its duration.

### Clock-read audit

“Public SYSTIMER” uses the extended public timeline backed by unit 0. Raw coex
reads retain the shared lifecycle deadline and error policy. For a public-clock
fault, “C5” always means recovery on explicit Enable from verified D. It never
means that the read site clears the latch. A bench trace may leave a partial
record, but it cannot launch an operation after C1. The H2 PHY tracker reads
HAL time (`get_time_since_boot`), neither the public nor the coex clock, so it
is outside this table. The timed-launch and radio-deadline rows are the read
sites of [ESP OpenThread](esp-openthread.md) proposals 6 and 8.

The “Raw public SYSTIMER” rows call `bench_ticks`, which reads the ticks of
unit 0 without the extended timeline. A timeout there gives no value and does
not latch C1; the next `clock` call that times out does. The hold and the SFD
bracket also end after as many CPU cycles as their time has at the fastest
clock, so a clock that stands still without a timeout ends them too. These reads
are compiled in only for an enhanced image whose root declares
`esp_ieee802154_launch_bench`. The latch-pair cost sample also needs
`esp_ieee802154_launch_probe`. No other image contains them.

An image that also sets `esp_ieee802154_ack_bench` reads the same ticks at
the end of each service, at the first poll of `wait_ack` and in the holds of
`portable_ack_bench.zig`. Those reads give no value on a timeout either, which
ends a hold.

| Read site | Clock | Detect | Publish | Stop | Recover |
| --- | --- | --- | --- | --- | --- |
| [portable.zig:452](../../port/espressif/esp/src/hal/radio/ieee802154/portable.zig#L452) Peer park backstop sample | Raw coex SYSTIMER | Snapshot timeout | Coex deadline rule | Coex error or panic | Coex lifecycle |
| [portable.zig:475](../../port/espressif/esp/src/hal/radio/ieee802154/portable.zig#L475) Cold park bound | Raw coex SYSTIMER | Snapshot timeout | Coex deadline rule | Coex error or panic | Coex lifecycle |
| [portable.zig:495](../../port/espressif/esp/src/hal/radio/ieee802154/portable.zig#L495) Bench mask-spin deadline | Raw coex SYSTIMER | Snapshot timeout | Coex deadline rule | End bench delay on timeout | Coex lifecycle |
| [portable.zig:496](../../port/espressif/esp/src/hal/radio/ieee802154/portable.zig#L496) Bench mask-spin poll | Raw coex SYSTIMER | Snapshot timeout | Coex deadline rule | End bench delay on timeout | Coex lifecycle |
| [portable.zig:526](../../port/espressif/esp/src/hal/radio/ieee802154/portable.zig#L526) Park transaction entry | Raw coex SYSTIMER | Snapshot timeout | Coex deadline rule | Coex error or panic | Coex lifecycle |
| [portable.zig:540](../../port/espressif/esp/src/hal/radio/ieee802154/portable.zig#L540) Bench owed-ACK park stimulus | Public SYSTIMER | C1 | C2 before park moves on | C4 panics at park step | Explicit Enable only |
| [portable.zig:553](../../port/espressif/esp/src/hal/radio/ieee802154/portable.zig#L553) Park settlement entry | Public SYSTIMER | C1 | C2 before park moves on | C4 panics at park step | Explicit Enable only |
| [portable.zig:847](../../port/espressif/esp/src/hal/radio/ieee802154/portable.zig#L847) Bench foreground SFD bracket | Public SYSTIMER | C1 | C2 before unmask | C3 drops starts | C5 |
| [portable.zig:1448](../../port/espressif/esp/src/hal/radio/ieee802154/portable.zig#L1448) Foreground RNG word check | Public SYSTIMER | C1 | C2 before unmask | C3 drops starts | C5 |
| [portable.zig:1457](../../port/espressif/esp/src/hal/radio/ieee802154/portable.zig#L1457) Foreground entropy time | Public SYSTIMER | C1 | C2 before unmask | C3 drops starts | C5 |
| [portable_coex_recovery.zig:39](../../port/espressif/esp/src/hal/radio/ieee802154/portable_coex_recovery.zig#L39) K overrun probe baseline | Public SYSTIMER | C1, raw progress distinguishes overrun | C2 for a clock fault | Retire K before probing | C5 for a clock fault |
| [portable_coex_recovery.zig:43](../../port/espressif/esp/src/hal/radio/ieee802154/portable_coex_recovery.zig#L43) K overrun probe progress | Public SYSTIMER | C1, raw progress distinguishes overrun | C2 for a clock fault | Retire K before probing | C5 for a clock fault |
| [portable_core.zig:236](../../port/espressif/esp/src/hal/radio/ieee802154/portable_core.zig#L236) Recovery baseline | Raw SYSTIMER | Timeout, backward step or no advance by bound | C2 on failed Enable | C3 blocks acquisition | C5 rebase on advance |
| [portable_core.zig:238](../../port/espressif/esp/src/hal/radio/ieee802154/portable_core.zig#L238) Recovery progress | Raw SYSTIMER | Timeout, backward step or no advance by bound | C2 on failed Enable | C3 blocks acquisition | C5 rebase on advance |
| [portable_core.zig:1468](../../port/espressif/esp/src/hal/radio/ieee802154/portable_core.zig#L1468) Slot check before backoff listening | Public SYSTIMER | C1 | C2 at flush or dispatch | C3 drops starts | C5 |
| [portable_core.zig:1470](../../port/espressif/esp/src/hal/radio/ieee802154/portable_core.zig#L1470) CSMA launch time after that check | Public SYSTIMER | C1 | C2 at flush or dispatch | C3 drops starts | C5 |
| [portable_core.zig:1507](../../port/espressif/esp/src/hal/radio/ieee802154/portable_core.zig#L1507) Listen admission time | Public SYSTIMER | C1 | C2 at flush or dispatch | C3 drops starts | C5 |
| [portable_core.zig:2137](../../port/espressif/esp/src/hal/radio/ieee802154/portable_core.zig#L2137) Radio deadline service (far stage, window boundary) | Public SYSTIMER | C1 | C2 at flush or dispatch | C3 drops starts: no launch stage, no window RX_START | C5 |
| [portable_core.zig:2314](../../port/espressif/esp/src/hal/radio/ieee802154/portable_core.zig#L2314) Timed TX admission, except in A, where the call uses the time of its own sample | Public SYSTIMER | C1 | C2 at flush or dispatch | C3 drops starts; the call returns `Aborted` | C5 |
| [portable_core.zig:2336](../../port/espressif/esp/src/hal/radio/ieee802154/portable_core.zig#L2336) Receive window admission | Public SYSTIMER | C1 | C2 at flush or dispatch | C3 drops starts; the call returns `Aborted` | C5 |
| [portable_core.zig:2366](../../port/espressif/esp/src/hal/radio/ieee802154/portable_core.zig#L2366) Entropy arm fit before the far stage | Public SYSTIMER | C1 | C2 at flush or dispatch | C3 drops starts; the call returns `Aborted` | C5 |
| [portable_core.zig:2419](../../port/espressif/esp/src/hal/radio/ieee802154/portable_core.zig#L2419) Untimed launch, before the reserve | Public SYSTIMER | C1 | C2 at flush or dispatch | C3 drops starts | C5 |
| [portable_core.zig:2669](../../port/espressif/esp/src/hal/radio/ieee802154/portable_core.zig#L2669) Scan piece start | Public SYSTIMER | C1 | C2 at flush or dispatch | C3 drops the start | C5 |
| [portable_core.zig:3587](../../port/espressif/esp/src/hal/radio/ieee802154/portable_core.zig#L3587) STOP deadline | Public SYSTIMER | C1 | C2 before retirement returns | C4 stops handoff | C5 |
| [portable_core.zig:3647](../../port/espressif/esp/src/hal/radio/ieee802154/portable_core.zig#L3647) STOP deadline after ACK drain | Public SYSTIMER | C1 | C2 before retirement returns | C4 stops handoff | C5 |
| [portable_core.zig:3655](../../port/espressif/esp/src/hal/radio/ieee802154/portable_core.zig#L3655) Remaining STOP budget | Public SYSTIMER | C1 | C2 before retirement returns | C4 stops handoff | C5 |
| [portable_core.zig:3693](../../port/espressif/esp/src/hal/radio/ieee802154/portable_core.zig#L3693) ACK STOP command lateness | Public SYSTIMER | C1 | C2 before retirement returns | C4 stops handoff | C5 |
| [portable_core.zig:3708](../../port/espressif/esp/src/hal/radio/ieee802154/portable_core.zig#L3708) Handoff cutoff after final snapshot | Public SYSTIMER | C1 | C2 before retirement returns | C4 stops handoff | C5 |
| [portable_core.zig:3831](../../port/espressif/esp/src/hal/radio/ieee802154/portable_core.zig#L3831) Disabled park sample | Public SYSTIMER | C1 | C2 before park moves on | C4 panics at park step | Explicit Enable only |
| [portable_core.zig:3848](../../port/espressif/esp/src/hal/radio/ieee802154/portable_core.zig#L3848) Park refusal cutoff diagnostics | Public SYSTIMER | C1 | C2 before park moves on | C4 panics at park step | Explicit Enable only |
| [portable_core.zig:3852](../../port/espressif/esp/src/hal/radio/ieee802154/portable_core.zig#L3852) Park loop cutoff | Public SYSTIMER | C1 | C2 before park moves on | C4 panics at park step | Explicit Enable only |
| [portable_core.zig:3867](../../port/espressif/esp/src/hal/radio/ieee802154/portable_core.zig#L3867) Park progress budget | Public SYSTIMER | C1 | C2 before park moves on | C4 panics at park step | Explicit Enable only |
| [portable_core.zig:3868](../../port/espressif/esp/src/hal/radio/ieee802154/portable_core.zig#L3868) Park retry cutoff | Public SYSTIMER | C1 | C2 before park moves on | C4 panics at park step | Explicit Enable only |
| [portable_core.zig:3891](../../port/espressif/esp/src/hal/radio/ieee802154/portable_core.zig#L3891) Final park sample | Public SYSTIMER | C1 | C2 before park moves on | C4 panics at park step | Explicit Enable only |
| [portable_core.zig:3906](../../port/espressif/esp/src/hal/radio/ieee802154/portable_core.zig#L3906) Refused park window rearm | Public SYSTIMER | C1 | C2 before park moves on | C4 panics at park step | Explicit Enable only |
| [portable_core.zig:3938](../../port/espressif/esp/src/hal/radio/ieee802154/portable_core.zig#L3938) Bench owed-ACK wait start | Public SYSTIMER | C1 | C2 before park moves on | C4 panics at park step | Explicit Enable only |
| [portable_core.zig:3957](../../port/espressif/esp/src/hal/radio/ieee802154/portable_core.zig#L3957) Bench owed-ACK wait progress | Public SYSTIMER | C1 | C2 before park moves on | C4 panics at park step | Explicit Enable only |
| [portable_core.zig:3970](../../port/espressif/esp/src/hal/radio/ieee802154/portable_core.zig#L3970) Bench owed-ACK wait end | Public SYSTIMER | C1 | C2 before park moves on | C4 panics at park step | Explicit Enable only |
| [portable_core.zig:3988](../../port/espressif/esp/src/hal/radio/ieee802154/portable_core.zig#L3988) Park restore sample | Public SYSTIMER | C1 | C2 before park moves on | C4 panics at park step | Explicit Enable only |
| [portable_core.zig:4317](../../port/espressif/esp/src/hal/radio/ieee802154/portable_core.zig#L4317) Foreground now_us, with `ieee802154_enhanced` | Public SYSTIMER | C1 | C2 before unmask | C3 drops starts | C5 |
| [portable_core.zig:4488](../../port/espressif/esp/src/hal/radio/ieee802154/portable_core.zig#L4488) Foreground now_us | Public SYSTIMER | C1 | C2 before unmask | C3 drops starts | C5 |
| [portable_enhanced.zig:183](../../port/espressif/esp/src/hal/radio/ieee802154/portable_enhanced.zig#L183) CSL command wait sample | Public SYSTIMER | C1 or CSL wait rejects stall/skew | C2 after the launch batch | Suppress TX or CCA→TX | C5 |
| [portable_enhanced.zig:285](../../port/espressif/esp/src/hal/radio/ieee802154/portable_enhanced.zig#L285) CSL launch target | Public SYSTIMER | C1 or CSL wait rejects stall/skew | C2 after the launch batch | Suppress TX or CCA→TX | C5 |
| [portable_enhanced.zig:439](../../port/espressif/esp/src/hal/radio/ieee802154/portable_enhanced.zig#L439) Timed launch `now1` | Public SYSTIMER | C1 | C2 after the launch batch | Before the TIMER0 start: the timed-launch call starts neither timer, disables the route and refuses; TX `failed`, counter returned as for any launch refused before its command | C5 |
| [portable_enhanced.zig:452](../../port/espressif/esp/src/hal/radio/ieee802154/portable_enhanced.zig#L452) Timed launch `now2` skew check | Public SYSTIMER | C1 | C2 after the launch batch | After the TIMER0 start write: the call stops TIMER0, disables the route and returns without reading the overflow latch; TX `failed`, no retry, counter spent (C3) | C5 |
| [portable_events.zig:100](../../port/espressif/esp/src/hal/radio/ieee802154/portable_events.zig#L100) Common MAC snapshot timestamp | Public SYSTIMER | C1 | C2 at flush or dispatch | C3 drops starts | C5 |
| [portable_mac.zig:576](../../port/espressif/esp/src/hal/radio/ieee802154/portable_mac.zig#L576) K bench entry sample | Public SYSTIMER (bench) | C1 | C2 at flush or dispatched observation | C3 drops starts | C5 |
| [portable_mac.zig:595](../../port/espressif/esp/src/hal/radio/ieee802154/portable_mac.zig#L595) K admission | Public SYSTIMER | C1 | C2 before retirement returns | C4 stops handoff | C5 |
| [portable_mac.zig:627](../../port/espressif/esp/src/hal/radio/ieee802154/portable_mac.zig#L627) K bench measured interval | Public SYSTIMER (bench) | C1 | C2 at flush or dispatched observation | C3 drops starts | C5 |
| [portable_mac.zig:645](../../port/espressif/esp/src/hal/radio/ieee802154/portable_mac.zig#L645) K bench delay start | Public SYSTIMER (bench) | C1 | C2 at flush or dispatched observation | C3 drops starts | C5 |
| [portable_mac.zig:647](../../port/espressif/esp/src/hal/radio/ieee802154/portable_mac.zig#L647) K bench delay poll | Public SYSTIMER (bench) | C1 | C2 at flush or dispatched observation | C3 drops starts | C5 |
| [portable_mac.zig:671](../../port/espressif/esp/src/hal/radio/ieee802154/portable_mac.zig#L671) K final latches | Public SYSTIMER | C1 | C2 before retirement returns | C4 stops handoff | C5 |
| [portable_mac.zig:684](../../port/espressif/esp/src/hal/radio/ieee802154/portable_mac.zig#L684) K retirement cutoff | Public SYSTIMER | C1 | C2 before retirement returns | C4 stops handoff | C5 |
| [portable_mac.zig:739](../../port/espressif/esp/src/hal/radio/ieee802154/portable_mac.zig#L739) Raw native clock source selection | Public SYSTIMER | C1 | C2 at flush or dispatch | C3 drops starts | C5 |
| [portable_mac.zig:743](../../port/espressif/esp/src/hal/radio/ieee802154/portable_mac.zig#L743) Native public snapshot | Public SYSTIMER | C1 | C2 at flush or dispatch | C3 drops starts | C5 |
| [portable_mac.zig:747](../../port/espressif/esp/src/hal/radio/ieee802154/portable_mac.zig#L747) Public timeline extension | Public SYSTIMER | C1 | C2 at flush or dispatch | C3 drops starts | C5 |
| [portable_mac.zig:773](../../port/espressif/esp/src/hal/radio/ieee802154/portable_mac.zig#L773) Park sample adapter | Public SYSTIMER | C1 | C2 before park moves on | C4 panics at park step | Explicit Enable only |
| [portable_mac.zig:781](../../port/espressif/esp/src/hal/radio/ieee802154/portable_mac.zig#L781) Startup verification | Public SYSTIMER | C1 | C2 at flush or dispatch | C3 drops starts | C5 |
| [portable_mac.zig:791](../../port/espressif/esp/src/hal/radio/ieee802154/portable_mac.zig#L791) Bench guard timing start | Public SYSTIMER (bench) | C1 | C2 at flush or dispatched observation | C3 drops starts | C5 |
| [portable_mac.zig:793](../../port/espressif/esp/src/hal/radio/ieee802154/portable_mac.zig#L793) Bench delay before guard | Public SYSTIMER (bench) | C1 | C2 at flush or dispatched observation | C3 drops starts | C5 |
| [portable_mac.zig:794](../../port/espressif/esp/src/hal/radio/ieee802154/portable_mac.zig#L794) Bench guard trace | Public SYSTIMER (bench) | C1 | C2 at flush or dispatched observation | C3 drops starts | C5 |
| [portable_mac.zig:800](../../port/espressif/esp/src/hal/radio/ieee802154/portable_mac.zig#L800) MAC service, guard, ACK and final snapshots | Public SYSTIMER | C1 | C2 before retirement returns | C4 stops handoff | C5 |
| [portable_mac.zig:966](../../port/espressif/esp/src/hal/radio/ieee802154/portable_mac.zig#L966) Bench park injection deadline | Public SYSTIMER | C1 | C2 before park moves on | C4 panics at park step | Explicit Enable only |
| [portable_mac.zig:967](../../port/espressif/esp/src/hal/radio/ieee802154/portable_mac.zig#L967) Bench park injection wait | Public SYSTIMER | C1 | C2 before park moves on | C4 panics at park step | Explicit Enable only |
| [portable_mac.zig:977](../../port/espressif/esp/src/hal/radio/ieee802154/portable_mac.zig#L977) Park STOP commitment deadline | Public SYSTIMER | C1 | C2 before park moves on | C4 panics at park step | Explicit Enable only |
| [portable_mac.zig:983](../../port/espressif/esp/src/hal/radio/ieee802154/portable_mac.zig#L983) Park STOP commitment check | Public SYSTIMER | C1 | C2 before park moves on | C4 panics at park step | Explicit Enable only |
| [portable_ack_first.zig:75](../../port/espressif/esp/src/hal/radio/ieee802154/portable_ack_first.zig#L75) Park progress wait | Public SYSTIMER | C1 | C2 before park moves on | C4 panics at park step | Explicit Enable only |
| [portable_mac.zig:1047](../../port/espressif/esp/src/hal/radio/ieee802154/portable_mac.zig#L1047) Restore deadline in executor actions | Raw coex SYSTIMER | Snapshot timeout latches via C1 | C2 before park moves on | C4 panics at park step | Explicit Enable only |
| [portable_mac.zig:1066](../../port/espressif/esp/src/hal/radio/ieee802154/portable_mac.zig#L1066) Paired STOP wait cutoff | Public SYSTIMER | C1 | C2 before retirement returns | C4 stops handoff | C5 |
| [portable_mac.zig:1076](../../port/espressif/esp/src/hal/radio/ieee802154/portable_mac.zig#L1076) Instrumented STOP wait pre-check | Public SYSTIMER | C1 | C2 before retirement returns | C4 stops handoff | C5 |
| [portable_mac.zig:1079](../../port/espressif/esp/src/hal/radio/ieee802154/portable_mac.zig#L1079) Instrumented STOP retirement timestamp | Public SYSTIMER (bench) | C1 | C2 at flush or dispatched observation | C3 drops starts | C5 |
| [portable_mac.zig:1089](../../port/espressif/esp/src/hal/radio/ieee802154/portable_mac.zig#L1089) Standalone STOP wait cutoff | Public SYSTIMER | C1 | C2 before retirement returns | C4 stops handoff | C5 |
| [portable_mac.zig:1101](../../port/espressif/esp/src/hal/radio/ieee802154/portable_mac.zig#L1101) ACK drain cutoff | Public SYSTIMER | C1 | C2 before retirement returns | C4 stops handoff | C5 |
| [portable_mac.zig:1109](../../port/espressif/esp/src/hal/radio/ieee802154/portable_mac.zig#L1109) Peer STOP command timestamp | Public SYSTIMER | C1 | C2 at the handoff's final snapshot | C4 stops handoff | C5 |
| [portable_mac.zig:1117](../../port/espressif/esp/src/hal/radio/ieee802154/portable_mac.zig#L1117) Entropy word age check | Public SYSTIMER | C1 | C2 before unmask | C3 drops starts | C5 |
| [portable_mac.zig:1179](../../port/espressif/esp/src/hal/radio/ieee802154/portable_mac.zig#L1179) Bench delay before the deadline of the ACK step | Public SYSTIMER (bench) | C1 | C2 at flush or dispatched observation | C3 drops starts | C5 |
| [portable_mac.zig:1182](../../port/espressif/esp/src/hal/radio/ieee802154/portable_mac.zig#L1182) Deadline of the ACK step, with `ieee802154_enhanced` | Public SYSTIMER | C1. The step withholds its ACK, or leaves the pending bit as it is | C2 at flush or dispatch | C3 drops starts | C5 |
| [portable_mac.zig:1236](../../port/espressif/esp/src/hal/radio/ieee802154/portable_mac.zig#L1236) Bench trace of the ACK step's write | Public SYSTIMER (bench) | C1 | C2 at flush or dispatched observation | C3 drops starts | C5 |
| [portable_mac.zig:1274](../../port/espressif/esp/src/hal/radio/ieee802154/portable_mac.zig#L1274) Timed launch adapter | Public SYSTIMER | C1 or CSL wait rejects stall/skew | C2 after the launch batch | Suppress TX or CCA→TX | C5 |
| [portable_mac.zig:1450](../../port/espressif/esp/src/hal/radio/ieee802154/portable_mac.zig#L1450) Bench clock-read cost sample | Public SYSTIMER (bench) | C1 | C2 at flush or dispatched observation | C3 drops starts | C5 |
| [portable_mac.zig:1451](../../port/espressif/esp/src/hal/radio/ieee802154/portable_mac.zig#L1451) Launch bench latch-pair cost sample | Raw public SYSTIMER (launch bench and probe) | No value on a timeout | None | Nothing depends on the value | No latch to clear |
| [portable_launch_waits.zig:46](../../port/espressif/esp/src/hal/radio/ieee802154/portable_launch_waits.zig#L46) Launch bench hold start | Raw public SYSTIMER (launch bench) | No value on a timeout | None | Ends the hold, which the record marks as cut short; the skew check after it reads the clock itself | No latch to clear |
| [portable_launch_waits.zig:52](../../port/espressif/esp/src/hal/radio/ieee802154/portable_launch_waits.zig#L52) Launch bench hold poll | Raw public SYSTIMER (launch bench) | No value on a timeout | None | As for the hold's start. A clock that stands still ends the hold at its CPU cycle count | No latch to clear |
| [portable_mac.zig:1504](../../port/espressif/esp/src/hal/radio/ieee802154/portable_mac.zig#L1504) Launch bench first count bracket | Raw public SYSTIMER (launch bench) | No value on a timeout | None | The record has no counts; the launch is already armed | No latch to clear |
| [portable_mac.zig:1508](../../port/espressif/esp/src/hal/radio/ieee802154/portable_mac.zig#L1508) Launch bench later count brackets | Raw public SYSTIMER (launch bench) | No value on a timeout | None | The record keeps the counts before it; the launch is already armed | No latch to clear |
| [portable_launch_waits.zig:62](../../port/espressif/esp/src/hal/radio/ieee802154/portable_launch_waits.zig#L62) Launch bench SFD bracket start | Raw public SYSTIMER (launch bench) | No value on a timeout | None | No bracket; the bracket starts nothing | No latch to clear |
| [portable_launch_waits.zig:69](../../port/espressif/esp/src/hal/radio/ieee802154/portable_launch_waits.zig#L69) Launch bench SFD bracket poll | Raw public SYSTIMER (launch bench) | No value on a timeout | None | No bracket. A clock that stands still ends it at its CPU cycle count | No latch to clear |
| [portable_mac.zig:1567](../../port/espressif/esp/src/hal/radio/ieee802154/portable_mac.zig#L1567) Radio deadline arm target | Public SYSTIMER | C1 | C2 at flush or dispatch | C3 drops the comparator arm before any alarm write; the fault ends Q and cancels both windows | C5 |
| [portable_mac.zig:1577](../../port/espressif/esp/src/hal/radio/ieee802154/portable_mac.zig#L1577) Radio deadline post-arm comparison | Public SYSTIMER | C1 | C2 at flush or dispatch | C3 drops the comparator arm and keeps its interrupt clear and disarm; the fault ends Q and cancels both windows | C5 |
| [portable_mac.zig:1613](../../port/espressif/esp/src/hal/radio/ieee802154/portable_mac.zig#L1613) Bench stale-clear delay | Public SYSTIMER | C1 | C2 before retirement returns | C4 stops handoff | C5 |
| [portable_mac.zig:1614](../../port/espressif/esp/src/hal/radio/ieee802154/portable_mac.zig#L1614) Bench stale-clear traces | Public SYSTIMER | C1 | C2 before retirement returns | C4 stops handoff | C5 |
| [portable_mac.zig:1620](../../port/espressif/esp/src/hal/radio/ieee802154/portable_mac.zig#L1620) Bench post-clear trace | Public SYSTIMER | C1 | C2 before retirement returns | C4 stops handoff | C5 |
| [portable_mac.zig:1657](../../port/espressif/esp/src/hal/radio/ieee802154/portable_mac.zig#L1657) RX start timestamp | Public SYSTIMER | C1 | C2 at flush or dispatch | C3 drops starts | C5 |
| [portable_mac.zig:1669](../../port/espressif/esp/src/hal/radio/ieee802154/portable_mac.zig#L1669) Bench early RSSI age | Public SYSTIMER (bench) | C1 | C2 at flush or dispatched observation | C3 drops starts | C5 |
| [portable_mac.zig:1678](../../port/espressif/esp/src/hal/radio/ieee802154/portable_mac.zig#L1678) Bench RX start trace | Public SYSTIMER (bench) | C1 | C2 at flush or dispatched observation | C3 drops starts | C5 |
| [portable_mac.zig:1682](../../port/espressif/esp/src/hal/radio/ieee802154/portable_mac.zig#L1682) Bench pre-STOP delay | Public SYSTIMER | C1 | C2 before retirement returns | C4 stops handoff | C5 |
| [portable_mac.zig:1683](../../port/espressif/esp/src/hal/radio/ieee802154/portable_mac.zig#L1683) Bench pre-STOP timestamp | Public SYSTIMER | C1 | C2 before retirement returns | C4 stops handoff | C5 |
| [portable_mac.zig:1686](../../port/espressif/esp/src/hal/radio/ieee802154/portable_mac.zig#L1686) Bench post-STOP timestamp | Public SYSTIMER | C1 | C2 before retirement returns | C4 stops handoff | C5 |
| [portable_mac.zig:1694](../../port/espressif/esp/src/hal/radio/ieee802154/portable_mac.zig#L1694) Bench legacy pending delay | Public SYSTIMER (bench) | C1 | C2 at flush or dispatched observation | C3 drops starts | C5 |
| [portable_mac.zig:1698](../../port/espressif/esp/src/hal/radio/ieee802154/portable_mac.zig#L1698) Bench legacy pending trace | Public SYSTIMER (bench) | C1 | C2 at flush or dispatched observation | C3 drops starts | C5 |
| [portable_mac.zig:1703](../../port/espressif/esp/src/hal/radio/ieee802154/portable_mac.zig#L1703) Bench enhanced ACK delay | Public SYSTIMER (bench) | C1 | C2 at flush or dispatched observation | C3 drops starts | C5 |
| [portable_mac.zig:1708](../../port/espressif/esp/src/hal/radio/ieee802154/portable_mac.zig#L1708) Bench enhanced ACK Notify trace | Public SYSTIMER (bench) | C1 | C2 at flush or dispatched observation | C3 drops starts | C5 |
| [portable_mac.zig:1732](../../port/espressif/esp/src/hal/radio/ieee802154/portable_mac.zig#L1732) Bench pre-TX trace | Public SYSTIMER (bench) | C1 | C2 at flush or dispatched observation | C3 drops starts | C5 |
| [portable_mac.zig:1735](../../port/espressif/esp/src/hal/radio/ieee802154/portable_mac.zig#L1735) Bench pre-CCA assessment sample | Public SYSTIMER (bench) | C1 | C2 at flush or dispatched observation | C3 drops starts | C5 |
| [portable_mac.zig:1753](../../port/espressif/esp/src/hal/radio/ieee802154/portable_mac.zig#L1753) Bench TX launch trace | Public SYSTIMER (bench) | C1 | C2 at flush or dispatched observation | C3 drops starts | C5 |
| [portable_mac.zig:1766](../../port/espressif/esp/src/hal/radio/ieee802154/portable_mac.zig#L1766) Bench pre-ED assessment sample | Public SYSTIMER (bench) | C1 | C2 at flush or dispatched observation | C3 drops starts | C5 |
| [portable_mac.zig:1770](../../port/espressif/esp/src/hal/radio/ieee802154/portable_mac.zig#L1770) Entropy arm start | Public SYSTIMER | C1 | C2 at flush or dispatch | C3 drops starts | C5 |
| [portable_mac.zig:1772](../../port/espressif/esp/src/hal/radio/ieee802154/portable_mac.zig#L1772) Launch bench scan start | Public SYSTIMER (launch bench) | C1 | C2 at flush or dispatch | C3 drops starts | C5 |
| [portable_mac.zig:1778](../../port/espressif/esp/src/hal/radio/ieee802154/portable_mac.zig#L1778) Bench ED launch trace | Public SYSTIMER (bench) | C1 | C2 at flush or dispatched observation | C3 drops starts | C5 |
| [portable_mac.zig:1798](../../port/espressif/esp/src/hal/radio/ieee802154/portable_mac.zig#L1798) Bench compare trial target | Public SYSTIMER (bench) | C1 | C2 at flush or dispatched observation | C3 drops starts | C5 |
| [portable_mac.zig:2082](../../port/espressif/esp/src/hal/radio/ieee802154/portable_mac.zig#L2082) Bench reset retirement trace | Public SYSTIMER | C1 | C2 before retirement returns | C4 stops handoff | C5 |
| [portable_mac.zig:2145](../../port/espressif/esp/src/hal/radio/ieee802154/portable_mac.zig#L2145) Bench delay deadline | Public SYSTIMER (bench) | C1 | C2 at flush or dispatched observation | C3 drops starts | C5 |
| [portable_mac.zig:2146](../../port/espressif/esp/src/hal/radio/ieee802154/portable_mac.zig#L2146) Bench delay wait | Public SYSTIMER (bench) | C1 | C2 at flush or dispatched observation | C3 drops starts | C5 |
| [portable_mac.zig:2152](../../port/espressif/esp/src/hal/radio/ieee802154/portable_mac.zig#L2152) Bench raw-state trace sample | Public SYSTIMER (bench) | C1 | C2 at flush or dispatched observation | C3 drops starts | C5 |
| [portable_mac.zig:2160](../../port/espressif/esp/src/hal/radio/ieee802154/portable_mac.zig#L2160) Bench assessment inactive sample | Public SYSTIMER (bench) | C1 | C2 at flush or dispatched observation | C3 drops starts | C5 |
| [portable_mac.zig:2174](../../port/espressif/esp/src/hal/radio/ieee802154/portable_mac.zig#L2174) Bench assessment initial upper bound | Public SYSTIMER (bench) | C1 | C2 at flush or dispatched observation | C3 drops starts | C5 |
| [portable_mac.zig:2201](../../port/espressif/esp/src/hal/radio/ieee802154/portable_mac.zig#L2201) Bench chained CCA pre-event sample | Public SYSTIMER (bench) | C1 | C2 at flush or dispatched observation | C3 drops starts | C5 |
| [portable_mac.zig:2204](../../port/espressif/esp/src/hal/radio/ieee802154/portable_mac.zig#L2204) Bench chained CCA post-event sample | Public SYSTIMER (bench) | C1 | C2 at flush or dispatched observation | C3 drops starts | C5 |
| [portable_mac.zig:2216](../../port/espressif/esp/src/hal/radio/ieee802154/portable_mac.zig#L2216) Bench assessment poll upper bound | Public SYSTIMER (bench) | C1 | C2 at flush or dispatched observation | C3 drops starts | C5 |
| [portable_mac.zig:2221](../../port/espressif/esp/src/hal/radio/ieee802154/portable_mac.zig#L2221) Bench compare inspection deadline | Public SYSTIMER (bench) | C1 | C2 at flush or dispatched observation | C3 drops starts | C5 |
| [portable_mac.zig:2224](../../port/espressif/esp/src/hal/radio/ieee802154/portable_mac.zig#L2224) Bench compare inspection wait | Public SYSTIMER (bench) | C1 | C2 at flush or dispatched observation | C3 drops starts | C5 |
| [portable_mac.zig:2238](../../port/espressif/esp/src/hal/radio/ieee802154/portable_mac.zig#L2238) Bench compare event timestamp | Public SYSTIMER (bench) | C1 | C2 at flush or dispatched observation | C3 drops starts | C5 |
| [portable_mac.zig:2254](../../port/espressif/esp/src/hal/radio/ieee802154/portable_mac.zig#L2254) Bench SFD bracket mask start | Public SYSTIMER | C1 | C2 before unmask | C3 drops starts | C5 |
| [portable_mac.zig:2257](../../port/espressif/esp/src/hal/radio/ieee802154/portable_mac.zig#L2257) Bench SFD bracket lower sample | Public SYSTIMER | C1 | C2 before unmask | C3 drops starts | C5 |
| [portable_mac.zig:2260](../../port/espressif/esp/src/hal/radio/ieee802154/portable_mac.zig#L2260) Bench SFD bracket upper sample | Public SYSTIMER | C1 | C2 before unmask | C3 drops starts | C5 |
| [portable_mac.zig:2265](../../port/espressif/esp/src/hal/radio/ieee802154/portable_mac.zig#L2265) Bench SFD bracket hold | Public SYSTIMER | C1 | C2 before unmask | C3 drops starts | C5 |
| [portable_mac.zig:2271](../../port/espressif/esp/src/hal/radio/ieee802154/portable_mac.zig#L2271) Bench SFD bracket mask end | Public SYSTIMER | C1 | C2 before unmask | C3 drops starts | C5 |
| [portable_mac.zig:2279](../../port/espressif/esp/src/hal/radio/ieee802154/portable_mac.zig#L2279) Shared executor cutoff check | Public SYSTIMER | C1 | C2 at flush or dispatch | C3 drops starts | C5 |
| [portable_mac.zig:2348](../../port/espressif/esp/src/hal/radio/ieee802154/portable_mac.zig#L2348) TIMER0 and TIMER1 arm | Public SYSTIMER | C1 | C2 at flush or dispatch | C3 drops starts | C5 |
| [portable_mac.zig:2391](../../port/espressif/esp/src/hal/radio/ieee802154/portable_mac.zig#L2391) Bench software-busy trace | Public SYSTIMER (bench) | C1 | C2 at flush or dispatched observation | C3 drops starts | C5 |
| [portable_mac.zig:2398](../../port/espressif/esp/src/hal/radio/ieee802154/portable_mac.zig#L2398) Bench generic trace timestamp | Public SYSTIMER (bench) | C1 | C2 at flush or dispatched observation | C3 drops starts | C5 |
| [portable_mac.zig:2402](../../port/espressif/esp/src/hal/radio/ieee802154/portable_mac.zig#L2402) Bench ACK write timestamp | Public SYSTIMER (bench) | C1 | C2 at flush or dispatched observation | C3 drops starts | C5 |
| [ieee802154_admission.zig:65](../../port/espressif/esp/src/hal/radio/ieee802154_admission.zig#L65) Lifecycle mailbox submit deadline | Raw coex SYSTIMER | Snapshot timeout | Coex deadline rule | Nothing submitted; the call returns the clock error | Coex lifecycle |
| [ieee802154_admission.zig:72](../../port/espressif/esp/src/hal/radio/ieee802154_admission.zig#L72) Lifecycle mailbox collect | Raw coex SYSTIMER | Snapshot timeout | Coex deadline rule | A queued request expires and the call returns Timeout | Coex lifecycle |
| [ieee802154_admission.zig:88](../../port/espressif/esp/src/hal/radio/ieee802154_admission.zig#L88) Lifecycle owner accept | Raw coex SYSTIMER | Snapshot timeout | Coex deadline rule | A queued request is cancelled unrun | Coex lifecycle |
| [ieee802154_coex.zig:262](../../port/espressif/esp/src/hal/radio/ieee802154_coex.zig#L262) Raw coex clock adapter | Raw coex SYSTIMER | Snapshot timeout | Coex deadline rule | Coex error or panic | Coex lifecycle |
| [ieee802154_coex.zig:425](../../port/espressif/esp/src/hal/radio/ieee802154_coex.zig#L425) BLE park lock time | Raw coex SYSTIMER | Snapshot timeout | Coex deadline rule | Coex error or panic | Coex lifecycle |
| [ieee802154_coex.zig:451](../../port/espressif/esp/src/hal/radio/ieee802154_coex.zig#L451) BLE NPL delay admission | Raw coex SYSTIMER | Snapshot timeout | Coex deadline rule | Coex error or panic | Coex lifecycle |
| [ieee802154_coex.zig:471](../../port/espressif/esp/src/hal/radio/ieee802154_coex.zig#L471) BLE NPL wait | Raw coex SYSTIMER | Snapshot timeout | Coex deadline rule | Coex error or panic | Coex lifecycle |
| [ieee802154_coex.zig:523](../../port/espressif/esp/src/hal/radio/ieee802154_coex.zig#L523) Coex lock admission | Raw coex SYSTIMER | Snapshot timeout | Coex deadline rule | Coex error or panic | Coex lifecycle |
| [ieee802154_coex.zig:656](../../port/espressif/esp/src/hal/radio/ieee802154_coex.zig#L656) Common release clock | Raw coex SYSTIMER | Snapshot timeout | Coex deadline rule | Coex error or panic | Coex lifecycle |
| [ieee802154_coex.zig:730](../../port/espressif/esp/src/hal/radio/ieee802154_coex.zig#L730) K hook and ordinary coex time callback | K hook SYSTIMER | Invalid or backward sample, or poll budget | C2 for a clock fault | Local sentinel sends hook to STOP | C5 for a clock fault |

### Settlement and rearm

Before direct TX or CCA→TX, bind the peer ACK DMA and RX SFD to the attempt. Clear old
latches before enabling the automatic ACK transition. Enable the peer abort reasons before
launch. Use the process, event and reason sampling order from STOP settlement for
every read. Classify by arm and recorded STOP,
using `ieee802154_common_ll.h` RX/TX abort enums. Ignore reason registers without their abort bit.
Apply the same arm rule to the STOP snapshot. In the host fixture, keep sampled retired
producer latches and reasons distinct from current evidence even when the register bits
overlap. A retired reason cannot classify a current abort. Clear consumed bits before any
rearm. Settle surviving
evidence in dependency order: data RX SFD → RX_DONE → ACK_TX_DONE, or TX SFD → TX_DONE →
optional peer SFD → ACK_RX_DONE. Sample the clock on first SFD service and keep it through
settlement. A current-attempt matching ACK_RX_DONE is sufficient without an RX SFD sample
(ESP-IDF v6.1.1 `esp_ieee802154_dev.c:isr_handle_ack_rx_done`). In that case publish a null
ACK timestamp. Clear both peer latches before arming each attempt.

- **Data RX (R/B).** Before STOP, reasons 2–6, 8 and 9 without an END or ACK
  terminal release frame ownership while retaining the RX command, DMA, reserved
  slot and continuation timer. Clear the saved SFD and cancel the RX terminal
  timer. Settings, transmit, sleep, channel changes and parking use their normal
  unowned-arm paths. The settings generation pin, expired response arm and
  exhausted CSMA backoff keep quiet handoff work pending across a Busy guard.
  Retry on a fresh unowned sample. If the guard sees a reject without an END
  or ACK terminal, proceed to STOP even if the earlier RX state sample showed
  an active reception. If the guard consumes a pending CSMA slot, rearm the
  slot unless the handoff cancels TX. A verified STOP snapshot leaves the
  continuation latch. The check before listening, or else the next service,
  then launches the CCA.
  Reason 7 retires the arm
  because the MAC needs RX_START after grant loss. Preserve existing handling for
  uncommanded RX_STOP (1), unknown reasons and own-ACK reasons. Once STOP is
  issued, use the retirement rules with the departing arm's DMA pinned.
  The diagnostic retention path can consume the arm's slot for tagged CRC or
  coex evidence and retire the arm before reserving another slot.
- **Our ACK (R/B → A, A).** Use the co-latch table below for data rejects. After accepted
  RX, ACK timeout or coex abort defeats co-latched ACK_TX_DONE and publishes the frame with flags
  clear. An ACK-security error faults in portable mode. Quiet RX commitment excludes a
  STOP that interrupts an owed ACK.
  A clean ACK_TX_DONE verifies completion, including one accompanied by either
  commanded STOP reason. After ACK completion or loss, a fresh RX_SFD or RX_DONE
  in the sample that settles A or in STOP's final snapshot faults with `radio_timeout`.
  Retain verified flags through later retirement faults. Cases: `precedence/own_ack_reject`,
  `precedence/own_ack_abort`, `precedence/own_ack_stop_verified`, `precedence/own_ack_fault`,
  `C6 STOP retires an enhanced ACK wait before software notifies the MAC`.
  With `ieee802154_enhanced`, settlement does not start this ACK. It takes as an input whether the
  ACK step that ran on the same sample has notified, withheld or refused it. If the step has cleared
  the sampled MAC latches, settlement clears only the sampled timer overflows and software flags;
  otherwise it clears every sampled bit ([ESP OpenThread](esp-openthread.md) proposal 17).
- **Sender TX (C/T).** Preserve a proven on-air start before any terminal. If valid TX_DONE
  arrives without a serviced SFD, reconstruct the SFD timestamp from TX END service and
  emit the start in ordinary settlement and in the STOP snapshot. A fault in that
  dispatch clears the timestamp without removing the start or an earned peer ACK. CCA_BUSY charges
  one assessment without an attempt. CCA_FAILED terminates failed. Hold each assessment
  until MAC retirement is verified. Reconcile later TX or peer evidence, including a
  latch exposed for the first time in the final read, before committing the assessment.
  Either CCA abort faults on conflicting current or saved evidence. Commanded TX STOP preserves
  earned TX_DONE and cancels unfinished work. Other live TX aborts fault. Apply sender RX_ABORT precedence from the event table in live and final reads.
  Current or saved on-air proof can establish the owed start before RX_ABORT even without either TX latch.
  For a retained sender producer, classify both abort sources in the final read and
  preserve published results. A peer TX_ABORT reason goes to the ACK rule after valid TX_DONE. Cases: `precedence/tx_cca_abort`, `precedence/tx_stop_end`, `precedence/tx_fault`.
- **ACK candidate (C/T settlement, W).** Reasons 2–6, 8 and 9 reject the candidate and suppress its
  co-latched ACK_RX_DONE. A CRC-good but nonmatching DMA candidate also rejects. For a
  hardware reject, keep the original wait for the matching ACK or timeout. For a
  nonmatching ACK_RX_DONE without a reject reason, resolve no-ACK if ACK RX ended.
  MAC timeout resolves no-ACK unless valid matching ACK_RX_DONE also proves completion, following
  vendor ISR ordering. Commanded ACK RX STOP preserves an earned match or resolves no-ACK
  without retry. Coex break under exclusive ownership, other unexpected aborts and unreadable
  producer state fault. Once valid TX_DONE establishes sender ACK wait, a fault or
  unexpected abort in C/T or W terminates no_ack unless a valid matching ACK survives
  precedence. An earned match yields acked. Neither fault outcome retries. Cases: `precedence/peer_reject_active`, `precedence/peer_reject_inactive_sample`,
  `precedence/peer_timeout_done`, `precedence/peer_stop_done`, `precedence/peer_fault`.
- **Measurement (M).** ED_ABORT and ED_COEX_REJECT suppress ED_DONE and end with Aborted, except that
  a coexistence image tries a refused scan piece again
  ([refused scan pieces](esp-ieee802154-coex.md#refused-scan-pieces)).
  A commanded ED STOP that cancels the operation preserves an earned result or publishes Aborted. One
  that only retires a scan piece that has ended publishes nothing. The ED_DONE of a piece that is
  not the last earns no result ([pieces](#energy-scans-in-pieces)). Unknown or uncommanded
  STOP reasons fault. Cases: `precedence/ed_abort`, `precedence/ed_stop_done`,
  `precedence/ed_fault`. Standalone CCA uses the same rule.

For ordinary data rejects before STOP, reconcile co-latched evidence before clearing it.

| Co-latched evidence in R/B | Result |
| --- | --- |
| Reject with neither RX_END nor ACK_TX_DONE | Discard any co-latched SFD and its watchdog. Keep the arm unclaimed and accept a subsequent END. |
| RX_RESTART + RX_END with finished DMA, no ACK_TX_DONE, no active reception and no competing SFD | Validate and deliver with the END-based timestamp. Settle a later ACK terminal normally. If filter, CRC or DMA validation fails, retire the arm and account for any hardware ACK while retiring. |
| Other reject + RX_END, or any reject + ACK_TX_DONE | Release the arm and preserve the retirement evidence for STOP. Suppress delivery and ACK credit. Tagged diagnostics can retain eligible CRC-rejected DMA. A fresh SFD after a saved SFD with a co-latched END or ACK terminal is the existing ambiguity fault. |

ESP-IDF v6.1.1 masks ordinary RX and peer ACK RX rejects in
`esp_ieee802154_dev.c:ieee802154_mac_init` and restores the ordinary RX mask in
`next_operation` after timed RX. The C6 and H2 LL share the reason codes and
interrupt-mask helpers in `ieee802154_common_ll.h`. The peer path enables
RX_ACK_TIMEOUT and leaves the per-candidate aborts to the test path in
`isr_handle_tx_abort`. The portable driver keeps the reject interrupts for
ownership and diagnostics while retaining the existing hardware ACK wait.

| Event | D | I | R | B | A | C | T | W | M | Cleared |
| --- | --- | --- | --- | --- | --- | --- | --- | --- | --- | --- |
| RX_SFD_DONE | Stale; do not read off MAC (`E/rx_sfd/D`) | Stale (`E/rx_sfd/I`) | Record time on the bound arm (`E/rx_sfd/R`) | Record time on reserved arm (`E/rx_sfd/B`) | If sampled with the ACK terminal or during its retirement, fault `radio_timeout` | Save peer SFD in software and acknowledge the latch (`E/rx_sfd/C`) | Save peer SFD in software and acknowledge the latch (`E/rx_sfd/T`) | Record peer SFD for current attempt (`E/rx_sfd/W`) | Stale (`E/rx_sfd/M`) | W1C once after recording the SFD sample; clear stale RX SFD before RX or TX launch |
| RX_DONE | Stale (`E/rx_end/D`) | Stale (`E/rx_end/I`) | Data precedence; commit or filter and estimate an unobserved SFD from END (`E/rx_end/R`) | Data precedence and END-based SFD fallback; retain backoff slot (`E/rx_end/B`) | If sampled with the ACK terminal or during its retirement, fault `radio_timeout` | Stale (`E/rx_end/C`) | Stale (`E/rx_end/T`) | Stale (`E/rx_end/W`) | Stale (`E/rx_end/M`) | W1C after saving metadata; clear before RX rearm |
| TX_SFD_DONE | Stale (`E/tx_sfd/D`) | Stale (`E/tx_sfd/I`) | Only co-latched own ACK after RX END (`E/tx_sfd/R`) | Only co-latched own ACK after RX END (`E/tx_sfd/B`) | Record ACK evidence only (`E/tx_sfd/A`) | Emit start and enter T (`E/tx_sfd/C`) | Emit start once (`E/tx_sfd/T`) | Discard consumed start (`E/tx_sfd/W`) | Stale (`E/tx_sfd/M`) | W1C after recording start or own ACK evidence; clear before launch |
| TX_DONE | Stale (`E/tx_end/D`) | Stale (`E/tx_end/I`) | Stale (`E/tx_end/R`) | Stale (`E/tx_end/B`) | Stale (`E/tx_end/A`) | Sender precedence; reconstruct missing start before terminal (`E/tx_end/C`) | Sender precedence; reconstruct missing start; sent or W (`E/tx_end/T`) | Stale duplicate (`E/tx_end/W`) | Stale (`E/tx_end/M`) | W1C after resolving TX_DONE; clear before the next launch |
| ACK_TX_DONE | Stale (`E/our_ack/D`) | Stale (`E/our_ack/I`) | Data then own-ACK precedence (`E/our_ack/R`) | Data then own-ACK precedence (`E/our_ack/B`) | Own-ACK precedence; publish once (`E/our_ack/A`) | Stale (`E/our_ack/C`) | Stale (`E/our_ack/T`) | Stale (`E/our_ack/W`) | Stale (`E/our_ack/M`) | After saving old ACK result; before next RX |
| ACK_RX_DONE | Stale (`E/peer_ack/D`) | Stale (`E/peer_ack/I`) | Stale (`E/peer_ack/R`) | Stale (`E/peer_ack/B`) | Stale (`E/peer_ack/A`) | Peer precedence after valid TX_DONE, using peer SFD when present (`E/peer_ack/C`) | Peer precedence after valid TX_DONE, using peer SFD when present (`E/peer_ack/T`) | Apply peer candidate precedence even without a peer SFD (`E/peer_ack/W`) | Stale (`E/peer_ack/M`) | W1C after resolving candidate; clear before next launch |
| RX_ABORT with reason | Stale (`E/rx_abort/D`) | Stale (`E/rx_abort/I`) | Apply data or own-ACK precedence by reason (`E/rx_abort/R`) | Apply data or own-ACK precedence; keep slot (`E/rx_abort/B`) | Apply own-ACK precedence (`E/rx_abort/A`) | After saving a proven start, fault ahead of every co-latched sender or peer outcome (`E/rx_abort/C`) | After saving a proven start, fault ahead of TX_DONE and TX_ABORT (`E/rx_abort/T`) | Fault ahead of ACK_RX_DONE and TX_ABORT (`E/rx_abort/W`) | Apply measurement precedence (`E/rx_abort/M`) | W1C after classification, including rejected companion latches |
| TX_ABORT with reason | Stale (`E/tx_abort/D`) | Stale (`E/tx_abort/I`) | Stale (`E/tx_abort/R`) | Stale (`E/tx_abort/B`) | Stale (`E/tx_abort/A`) | Sender or peer precedence by reason (`E/tx_abort/C`) | Sender or peer precedence by reason (`E/tx_abort/T`) | Apply peer candidate precedence (`E/tx_abort/W`) | Stale (`E/tx_abort/M`) | W1C after classification, including rejected companion latches |
| ED_DONE | Stale (`E/ed_end/D`) | Stale (`E/ed_end/I`) | Stale (`E/ed_end/R`) | Stale (`E/ed_end/B`) | Stale (`E/ed_end/A`) | Disabled for chained CCA; MAC owns launch (`E/ed_end/C`) | Stale (`E/ed_end/T`) | Stale (`E/ed_end/W`) | Measurement precedence; publish peak or clear, or keep the level and start the next [piece](#energy-scans-in-pieces) (`E/ed_end/M`) | After reading peak/clear; before another assessment |
| MAC TIMER0 compare | Stale (`E/deadline/D`) | Stale (`E/deadline/I`) | Expire response; finish owned frame or close quiet RX (`E/deadline/R`) | Assess current owner; charge busy or start CCA (`E/deadline/B`) | Expire response or charge busy; finish ACK (`E/deadline/A`) | Stale (`E/deadline/C`) | Stale (`E/deadline/T`) | Stale; MAC owns sender wait (`E/deadline/W`) | Stale (`E/deadline/M`) | Mask, acknowledge and clear old role before arming next |
| MAC TIMER1 terminal deadline | Ignore isolated timer (`E/watchdog/D`) | Stale (`E/watchdog/I`) | Fault missing owned RX terminal (`E/watchdog/R`) | Fault missing owned RX terminal (`E/watchdog/B`) | Fault missing ACK terminal (`E/watchdog/A`) | Fault missing assessment or TX progress; apply ACK-wait result if reached (`E/watchdog/C`) | Fault missing TX terminal; apply ACK-wait result if reached (`E/watchdog/T`) | Retire a missing ACK outcome through verified STOP. Resolve no-ACK or retry after retirement. Settle any earned match first (`E/watchdog/W`) | Fault missing terminal of the running piece or CCA (`E/watchdog/M`) | Settle surviving completions first; clear retired role before rearm |
| Latch at foreground handoff | Isolate stale IRQ (`E/boundary/D`) | Verify retirement and clear stale bits before launch (`E/boundary/I`) | Apply quiet commitment, then reconcile STOP snapshot (`E/boundary/R`) | Apply quiet commitment or charge busy assessment (`E/boundary/B`) | Service ACK; Busy for disruptive admission (`E/boundary/A`) | Settle CCA and TX/peer evidence after STOP (`E/boundary/C`) | Settle TX/peer evidence after STOP (`E/boundary/T`) | Settle old ACK outcome after STOP (`E/boundary/W`) | Settle measurement after STOP; a close starts no further piece, and ends a scan between pieces without a STOP (`E/boundary/M`) | Clear consumed snapshot bits, then clear stale bits before rearm |
| Software work/wake | Ignore isolated source (`E/wake/D`) | Resolve then notify (`E/wake/I`) | Resolve then notify (`E/wake/R`) | Resolve then notify (`E/wake/B`) | Resolve then notify (`E/wake/A`) | Resolve then notify (`E/wake/C`) | Resolve then notify (`E/wake/T`) | Resolve then notify (`E/wake/W`) | Resolve then notify (`E/wake/M`) | Save logical wake before clearing software source; consume at delivery |

Enable only the named MAC event bits per arm. Keep abort-reason masks appropriate to the arm,
including CRC/filter and restart when recovery needs them. CLK_MATCH and unrelated phase
events stay disabled. Initially enable both producers' routes for an autonomous transition.
In A keep RX_SFD and RX_DONE enabled through the STOP snapshot so a successor
remains observable. In W disable the departing TX routes while
retaining the live abort routes. CCA→TX, RX→ACK and TX→RX-ACK remain live
under the IRQ mask. Keep the active event mask through the STOP snapshot. Fence DMA at publication and before consuming
completed data. Read the RX and TX abort reasons after sampling EVENT_STATUS. Only
the guard takes a separate, earlier RX-state sample for the quiet commitment.

For C6 DMA receive and peer ACK, decode the low seven bits of the length byte
once before validation. The decoded length selects the MAC slice, RSSI and LQI
at the FCS positions, and the RX END timestamp fallback. These offsets come
from ESP-IDF v6.1.1 `esp_ieee802154_dev.c:ieee802154_rx_frame_info_update`.

### 4. Entry points × phases

GAP-close and GAP-watchdog qualify the bounded Close and lifecycle calls.
The table gives base results. In C6 portable coexistence images apply the
[coexistence entry guards](esp-ieee802154-coex.md#4-entry-points--phases) first.
The [Wi-Fi association pause](esp-ieee802154-coex.md#wi-fi-association-pause)
also guards foreground admission. It calls ordinary Sleep and Enable from
task context. Sleep retains enrollment and the idle policy. Association
resume restores eligible idle RX on the logical channel left by Sleep,
including a channel committed by Pending expiry during Sleep. The pause
delivers exactly the results of a client-called Sleep. A TX with
`receive_after` that this Sleep ends other than `aborted` or by a fault also makes idle RX on the
TX channel eligible ([ESP OpenThread](esp-openthread.md) proposal 15). A client that still
needs one-shot Receive issues a new request after the resume notification.
Client Sleep and idle-RX-off withdraw automatic restore. At base
commitment, client Disable and Deinit end the claim without restoring
RX. Treat an in-flight pause settlement or cleanup as a serialized handoff
before the normal lifecycle call. Pause adds no lifecycle refusal.
During an association pause claim, publish a new MAC settlement fault to
coexistence admission under the existing settlement mask. The masked entry
records the result and transfers the handle pin to admission cleanup.
It does not run the ordinary wrapper's deferred RF lease or vote release.
The admission task runs that cleanup after unmask, then drops the pin
after verified retirement or base quarantine. Regular client calls
retain their usual post-unmask cleanup when admission owns no claim or
cleanup pin.
Concrete Init/Deinit return `WouldBlock` from a callback or ISR. Portable Enable/Disable
return `Busy`. A shared-release refusal precedes Close and leaves all state and
leases intact. BLE controller start/stop and shared reset may enter with the
portable MAC live or asleep. The [shared reset transaction](esp-ieee802154-coex.md#shared-reset-transaction)
fences launches, drains owed ACKs, settles results and verifies retirement before
reset. Park settlement differs from cancellation by retaining the earned
Pending window and its original cutoff, deferred Receive, unconsumed explicit
Receive and active idle-RX request independently of policy. Apply ordinary
window expiry before reopening any RX. Restore BTBB and ZB policy before
reopening service. Quarantine blocks the reset. After a TX break, Close
includes separate verified recovery retirement under the existing deadline.
`F/x/y` selects call row `x` under phase `y`. A grouped row expands to every named call.
`Run` includes ownership checks and synchronous settlement where the call changes hardware.
Admission queries see the settled phase, including A entered in the prologue. Unowned handles
use D entry results except init and the static observations. A handoff fault returns HardwareFault
for Disable or Deinit, or Aborted for Sleep, Receive or an interrupted normal call before admission,
with the fault record pollable. After admission, return success and expose the reserved terminal,
even if launch fails before the call returns. For settings use Settings publication.
Validations and Busy leave old work intact except natural progress during reconciliation.
The `receive_at` row and the `tx_at_us` rejection hold without `ieee802154_enhanced`, and with it
where [ESP OpenThread](esp-openthread.md) proposal 6 does not offer timed operations; otherwise
`receive_at` and timed `transmit` take that document's table 4 cells.

| Call | D | I | R | B | A | C | T | W | M |
| --- | --- | --- | --- | --- | --- | --- | --- | --- | --- |
| Radio.init | Run (`F/init/D`) | Busy (`F/init/I`) | Busy (`F/init/R`) | Busy (`F/init/B`) | Busy (`F/init/A`) | Busy (`F/init/C`) | Busy (`F/init/T`) | Busy (`F/init/W`) | Busy (`F/init/M`) |
| Radio.deinit | Run Deinit guard and Close (`F/deinit/D`) | Run Deinit guard and Close (`F/deinit/I`) | Run Deinit guard and Close (`F/deinit/R`) | Run Deinit guard and Close (`F/deinit/B`) | Run Deinit guard and Close (`F/deinit/A`) | Run Deinit guard and Close (`F/deinit/C`) | Run Deinit guard and Close (`F/deinit/T`) | Run Deinit guard and Close (`F/deinit/W`) | Run Deinit guard and Close (`F/deinit/M`) |
| Radio.ieee802154_radio | Run masked observation without settlement (`F/view/D`) | Run masked observation without settlement (`F/view/I`) | Run masked observation without settlement (`F/view/R`) | Run masked observation without settlement (`F/view/B`) | Run masked observation without settlement (`F/view/A`) | Run masked observation without settlement (`F/view/C`) | Run masked observation without settlement (`F/view/T`) | Run masked observation without settlement (`F/view/W`) | Run masked observation without settlement (`F/view/M`) |
| enable | Run verified Enable (`F/enable/D`) | Settle without restart; HardwareFault on fault (`F/enable/I`) | Settle without restart; HardwareFault on fault (`F/enable/R`) | Settle without restart; HardwareFault on fault (`F/enable/B`) | Settle without restart; HardwareFault on fault (`F/enable/A`) | Settle without restart; HardwareFault on fault (`F/enable/C`) | Settle without restart; HardwareFault on fault (`F/enable/T`) | Settle without restart; HardwareFault on fault (`F/enable/W`) | Settle without restart; HardwareFault on fault (`F/enable/M`) |
| disable | Run no-op (`F/disable/D`) | Run bounded Close; seal (`F/disable/I`) | Run bounded Close; seal (`F/disable/R`) | Run bounded Close; seal (`F/disable/B`) | Run bounded Close; seal (`F/disable/A`) | Run bounded Close; seal (`F/disable/C`) | Run bounded Close; seal (`F/disable/T`) | Run bounded Close; seal (`F/disable/W`) | Run bounded Close; seal (`F/disable/M`) |
| sleep | InvalidState (`F/sleep/D`) | Run no-op (`F/sleep/I`) | Run bounded Close; sleep (`F/sleep/R`) | Run bounded Close; sleep (`F/sleep/B`) | Run bounded Close; sleep (`F/sleep/A`) | Run bounded Close; sleep (`F/sleep/C`) | Run bounded Close; sleep (`F/sleep/T`) | Run bounded Close; sleep (`F/sleep/W`) | Run bounded Close; sleep (`F/sleep/M`) |
| receive | InvalidState (`F/receive/D`) | Run (`F/receive/I`) | Run renewal or quiet retune; Busy for owned RX (`F/receive/R`) | Busy (`F/receive/B`) | Renew live response; Busy for a retune or conflicting renewal (`F/receive/A`) | Busy (`F/receive/C`) | Busy (`F/receive/T`) | Busy (`F/receive/W`) | Busy (`F/receive/M`) |
| receive_at (null without `ieee802154_enhanced`) | Unsupported (`F/receive_at/D`) | Unsupported (`F/receive_at/I`) | Unsupported (`F/receive_at/R`) | Unsupported (`F/receive_at/B`) | Unsupported (`F/receive_at/A`) | Unsupported (`F/receive_at/C`) | Unsupported (`F/receive_at/T`) | Unsupported (`F/receive_at/W`) | Unsupported (`F/receive_at/M`) |
| transmit | InvalidState (`F/tx/D`) | Run admission; Busy if preflight finds owner or capacity unavailable (`F/tx/I`) | Run admission; Busy if preflight finds owner or capacity unavailable (`F/tx/R`) | Busy (`F/tx/B`) | Busy (`F/tx/A`) | Busy (`F/tx/C`) | Busy (`F/tx/T`) | Busy (`F/tx/W`) | Busy (`F/tx/M`) |
| energy_scan | InvalidState (`F/scan/D`) | Snapshot explicit channel on admission; Busy for conflicting guard (`F/scan/I`) | Busy for owned RX or unavailable credit; snapshot explicit channel on admission (`F/scan/R`) | Busy (`F/scan/B`) | Busy (`F/scan/A`) | Busy (`F/scan/C`) | Busy (`F/scan/T`) | Busy (`F/scan/W`) | Busy (`F/scan/M`) |
| cca | InvalidState (`F/cca/D`) | Snapshot logical channel on admission; Busy for conflicting guard (`F/cca/I`) | Busy for owned RX or unavailable credit; snapshot logical channel on admission (`F/cca/R`) | Busy (`F/cca/B`) | Busy (`F/cca/A`) | Busy (`F/cca/C`) | Busy (`F/cca/T`) | Busy (`F/cca/W`) | Busy (`F/cca/M`) |
| rssi | InvalidState (`F/rssi/D`) | InvalidState (`F/rssi/I`) | Run on a settled reserved arm; InvalidState if absent, starved or unsettled (`F/rssi/R`) | Run on a settled listening arm; InvalidState if absent, starved or unsettled (`F/rssi/B`) | Busy (`F/rssi/A`) | InvalidState (`F/rssi/C`) | InvalidState (`F/rssi/T`) | InvalidState (`F/rssi/W`) | InvalidState (`F/rssi/M`) |
| capabilities, now_us, state, receive_sensitivity, get_promiscuous, get_tx_power, get_cca_threshold | Run masked observation without settlement (`F/obs/D`) | Run masked observation without settlement (`F/obs/I`) | Run masked observation without settlement (`F/obs/R`) | Run masked observation without settlement (`F/obs/B`) | Run masked observation without settlement (`F/obs/A`) | Run masked observation without settlement (`F/obs/C`) | Run masked observation without settlement (`F/obs/T`) | Run masked observation without settlement (`F/obs/W`) | Run masked observation without settlement (`F/obs/M`) |
| fault_pending | Run masked observation without settlement (`F/fault/D`) | Run masked observation without settlement (`F/fault/I`) | Run masked observation without settlement (`F/fault/R`) | Run masked observation without settlement (`F/fault/B`) | Run masked observation without settlement (`F/fault/A`) | Run masked observation without settlement (`F/fault/C`) | Run masked observation without settlement (`F/fault/T`) | Run masked observation without settlement (`F/fault/W`) | Run masked observation without settlement (`F/fault/M`) |
| poll in both modes | Run drain/preserve semantics (`F/poll/D`) | Run drain/preserve semantics (`F/poll/I`) | Run drain/preserve semantics (`F/poll/R`) | Run drain/preserve semantics (`F/poll/B`) | Run drain/preserve semantics (`F/poll/A`) | Run drain/preserve semantics (`F/poll/C`) | Run drain/preserve semantics (`F/poll/T`) | Run drain/preserve semantics (`F/poll/W`) | Run drain/preserve semantics (`F/poll/M`) |
| set_notify | Run exclusive wake registration (`F/notify/D`) | Run exclusive wake registration (`F/notify/I`) | Run exclusive wake registration (`F/notify/R`) | Run exclusive wake registration (`F/notify/B`) | Run exclusive wake registration (`F/notify/A`) | Run exclusive wake registration (`F/notify/C`) | Run exclusive wake registration (`F/notify/T`) | Run exclusive wake registration (`F/notify/W`) | Run exclusive wake registration (`F/notify/M`) |
| set_pan_id, set_short_address, set_extended_address, set_pan_coordinator, set_promiscuous, set_tx_power, set_cca_threshold, set_rx_on_when_idle | Run (`F/settings/D`) | Publish or run explicit true startup (`F/settings/I`) | Apply Settings publication, including the no-op for true while idle RX is requested (`F/settings/R`) | Apply Settings publication, including the no-op for true while idle RX is requested (`F/settings/B`) | Apply Settings publication (`F/settings/A`) | Run publish for next data arm (`F/settings/C`) | Run publish for next data arm (`F/settings/T`) | Run publish for next data arm (`F/settings/W`) | Run publish for next data arm (`F/settings/M`) |
| set_src_match_enabled, add_src_match, remove_src_match, clear_src_match | Run (`F/match/D`) | Run (`F/match/I`) | Publish for next arm if owned; otherwise run quiet close and rearm if listening (`F/match/R`) | Publish for next arm if owned; otherwise run quiet close and rearm if listening (`F/match/B`) | Publish for next arm (`F/match/A`) | Run publish for next data arm (`F/match/C`) | Run publish for next data arm (`F/match/T`) | Run publish for next data arm (`F/match/W`) | Run publish for next data arm (`F/match/M`) |
| set_deliver_bad_fcs (null) | Unsupported (`F/bad_fcs/D`) | Unsupported (`F/bad_fcs/I`) | Unsupported (`F/bad_fcs/R`) | Unsupported (`F/bad_fcs/B`) | Unsupported (`F/bad_fcs/A`) | Unsupported (`F/bad_fcs/C`) | Unsupported (`F/bad_fcs/T`) | Unsupported (`F/bad_fcs/W`) | Unsupported (`F/bad_fcs/M`) |
| receive_blocking, transmit_blocking, energy_scan_blocking, cca_blocking | Aborted with sticky fault, else InvalidState; preserve backlog (`F/wrap/D`) | Run (`F/wrap/I`) | Run (`F/wrap/R`) | Run (`F/wrap/B`) | Run (`F/wrap/A`) | Run (`F/wrap/C`) | Run (`F/wrap/T`) | Run (`F/wrap/W`) | Run (`F/wrap/M`) |

An init row applies to the singleton as well as the handle: a second claim in D also returns
Busy and cannot touch the incumbent. An installed D handle may stage settings, register
the hook and drain. Unowned setters return
InvalidState when typed, and leave state unchanged when void. An unowned query returns Disabled,
no backlog, or a static/default value as appropriate. Initialize channel 11, the default TX and ACK power,
energy CCA threshold −75 dBm and idle receive policy true. The default power is the chip's maximum,
20 dBm, which ESP-IDF v6.1.1 also starts every channel with
([`esp_ieee802154_pib.c`](https://github.com/espressif/esp-idf/blob/v6.1.1/components/ieee802154/driver/esp_ieee802154_pib.c#L68-L70)),
except on the C6's channel 26, where it is 15 dBm. At higher power a C6 can lose most frames that
it sends there, with ESP-IDF's driver too. TI also names less than the maximum power as a way to
keep the band edge at 2483.5 MHz on the upper channels
([CC2651P3 data sheet](https://www.ti.com/lit/ds/symlink/cc2651p3.pdf), 802.15.4 transmit).
`set_tx_power` replaces the default on every channel, so an application can still send at 20 dBm
on channel 26. Until then `get_tx_power` reports the default of the channel in use: that of
the TX, scan, CCA or armed RX, otherwise the one last selected for ordinary reception. Enable starts quiescent;
Receive, an explicit idle-policy start or the end of a TX arms RX. Report the effective quantized TX power
and the committed CCA threshold. Keep the v5.5.1 C6 power conversion in the backend.
Same-channel ordinary renewal keeps DMA and the active owner. A matching request after window
expiry follows ordinary continuation. It can renew without retuning the retiring window arm.
A reads as `receive` unless it interrupts an admitted TX. An admitted TX reads as `transmit`
even in B or A. An admitted ED reads as `energy_scan`. CCA retains its prior `sleep` or
`receive` state. D enable refuses quarantine. Deinit returns Busy for any unread result before starting,
seals via Disable when enabled, then rechecks backlog and freshly reads isolation in the same
masked section as owner release, including when the handle entered Deinit in D. The executor
temporarily opens the ZB clock gates for MMIO when RF has already been dropped. Init remains
excluded while task-context PHY and timer cleanup completes.
Disable verifies EVENT_EN is zero, the MAC and software wake sources are unmapped and
deasserted, and slot 29 is disabled with no pending level. Both teardown paths use those
readbacks. Failure records
`interrupt_isolation` and attempts reset. Retain the singleton and quarantine storage
if reset does not verify isolation and DMA retirement.

Use the existing blocking wrappers. They retain the original deadline across Busy. In D they
check sticky fault before disabled state, preserving fault and FIFO in both cases.
The shared IRQ ignores an isolated owner.

### Notifications

Follow [Admission reopening, Notify swap and Wake preservation](ieee802154.md#lifecycle-result-paths).
While enabled, compare admission guards under the mask before and after filtered RX release, normal RX/ACK
completion, verified quiet close, response expiry, operation completion and poll releasing a token.
Request a wake if any Busy guard opens. Publication also requests a wake on a backlog edge.
Backlog includes FIFO, overrun and sticky fault. Poll requests another wake if backlog remains. Carry wake delivery through the whole masked
dispatch so a poll that drains a teardown fault does not notify twice.

Keep one logical wake across every MAC, matrix or software-pending clear. Before each clear,
OR pending into the saved bit. After the final clear, merge saved, new and backlog wakes.
During enabled service pend the shared slot via `system.CPU_Interrupt.set_pending`. The IRQ
clears its software source and consumes the logical wake before calling the current hook.
Without a hook, keep the wake in memory with the software source deasserted.
Teardown masks MAC events, deasserts the software source and unmaps both sources. Deliver
the saved wake directly under the mask after isolation and state commitment.
Disabled poll and hook registration use the direct path. Retain a wake when no hook is installed.
Swap the hook before settlement. Registration or replacement observes backlog or a saved wake
even with an empty FIFO. Never call the old hook after swap returns. Do not deliver twice when
settlement already delivered directly. The hook schedules a drain outside the driver.

#### Lifecycle callers during association pause

| Portable consumer | Existing path | Pause behavior |
| --- | --- | --- |
| `Sniffer.stop`, `reset_radio_for_start`, `retire_failed_receive` | Use Sleep to enter idle, with Disable as fault fallback or to seal admission after failed Receive. Start and recovery may call Enable | Sleep clears restore intent and does not invoke the Disable fallback on a healthy MAC. A client Disable ends the claim. Enable and base fault paths keep their ordinary results |
| `otPlatRadioSleep`, `otPlatRadioDisable`, `otPlatRadioEnable` | Sleep applies idle-RX-off through `Adapter.apply_idle`. Disable from the adapter's Sleep phase calls portable Disable, and its fault handling does not accept Busy. Enable from Disabled calls portable Enable | Idle-RX-off suppresses pause restore. Disable succeeds on a healthy pause, including in an already-asleep incumbent. Enable is an explicit client action |

### 5. Timing budget

IEEE references use IEEE Std 802.15.4-2020. The
[C6 TRM, ch. 11](https://www.espressif.com/sites/default/files/documentation/esp32-c6_technical_reference_manual_en.pdf)
and [H2 TRM, ch. 10](https://www.espressif.com/sites/default/files/documentation/esp32-h2_technical_reference_manual_en.pdf)
describe ETM but list no MAC SFD/END route. The vendor MAC register headers for both chips
list only TIMER0/1 overflow as MAC ETM sources. Neither TRM documents the MAC registers.
`L` includes interrupt masking, IRQ entry and service through the required action.
Reserve a positive guard for quantization and register visibility.

| Quantity | Value or bound | Source | Used in |
| --- | --- | --- | --- |
| Symbol and PHY serialization | 16 µs/symbol, 32 µs/octet. Maximum PPDU 4256 µs (6 PHY overhead + 127 PSDU octets). | IEEE §§6.3, 6.4.1, 6.5.3.2 | Bound frame progress and size enhanced ACK wait |
| SFD timestamp | Read EVENT_STATUS, order the peripheral reads, then sample the public clock in interrupt, foreground and retirement service. This is a post-observation service sample in the clock's whole-microsecond units. Use it as an end-of-SFD estimate for RX_SFD_DONE or TX_SFD_DONE. For valid data RX END without an SFD sample, subtract PHR length × 32 µs at END service per C10. For valid TX_DONE, or a STOP, security abort or coex break with MAC status proving TX started, without an SFD sample, subtract the remaining on-air time from SFD end to FCS end, (1 + PHR length) × 32 µs, at that service. The TX result carries the same time; it is zero only when no attempt started, and null only on the fault path. Saturate at the clock origin. These are estimates with service latency, including the synchronous STOP wait, and clock quantization. | Vendor `esp_ieee802154_dev.c:ieee802154_isr` RX SFD branch; `soc/{esp32c6,esp32h2}/register/soc/ieee802154_reg.h` (ETM definitions); TRM ETM chapters above | No fixed correction or hardware capture. SFD times are metadata only. ACK eligibility, ACK timeout, response expiry and backoff use hardware sequencers or timers |
| Quiet RX commitment | Qualify ≤40 µs on C6 and H2 from before the initial status read through the first idle process readback after STOP. The bench captures both endpoints without verbose tracing between them. | IEEE §§6.3, 6.4.1, 6.5.3.2, 7.2.1 (one PHR octet and two FCS octets at 32 µs/octet, at least 96 µs after SFD before counting the MAC header). 40 µs is the port's design budget on both chips. | A reception starting after the guard cannot earn an RX result or ACK before STOP. Verify RX status leaves RECEIVE_SFD early enough to protect an already started frame and that already earned END remains visible. |
| Post-ACK ISR entry allowance | Reserve 64 µs (`ack_stop_irq_entry_budget_us`) from the terminal to the service clock sample. This design allowance covers masking, ISR entry and clock uncertainty. | `bench_sfd_service_latency` tests the full SFD latch-to-service bound with mask intervals through 32 µs and competing IRQ load. | SFD is the observable proxy. Add the allowance to the measured terminal-sample-to-write time. The terminal has no hardware timestamp. The allowance bounds the first sample of a masked service. An event that a later sample of the same service finds is no older than the sample before it. The post-ACK STOP check uses the same allowance for it, although it holds only if the two samples are at most 64 µs apart and nothing enforces that. With `ieee802154_enhanced` the time counts from the notify where that is later than the sample before. The row "Which sample finds our ACK's terminal" says what follows from a longer gap. The enhanced ACK's check does not rely on it: it dates such an END from the previous sample ([ESP OpenThread](esp-openthread.md) proposal 17). |
| Post-ACK STOP commitment | Require less than 192 µs from ACK completion or loss to effective STOP, including interrupt latency and register setup. Allow 12 × 16 µs = 192 µs for the next exchange’s turnaround or short interframe spacing. Counting four preamble octets, one SFD octet, one PHR octet and a conservative minimum of one frame-control octet and two FCS octets gives RX_DONE no earlier than 192 + (4 + 1 + 1 + 1 + 2) × 32 = 480 µs for a frame following that gap. | [IEEE Std 802.15.4-2020](https://standards.ieee.org/ieee/802.15.4/7029/) §§7.2, 7.3.5, 10.1.4, 12.1, 12.3.3, 12.3.6 and Table 11-1 | Retire before the earliest next preamble in that exchange. In a coexistence image STOP precedes the settlement of the sample that finds the terminal (`portable_core.zig:stop_ended_ack`). It is issued only where that settlement retires the arm or faults, and the handoff then waits for it. Immediately after the STOP write, check that elapsed time since the service sample plus the ISR entry allowance is less than 192 µs. Check quiescence independently. Fault on any successor RX evidence in STOP's final snapshot. A terminal that is latched under the driver's own mask, after a section's last sample, also waits for the rest of that section. With `ieee802154_enhanced` that rest is limited to 96 µs ([ESP OpenThread](esp-openthread.md) proposal 17, "The STOP after an ACK"). In every image the 192 µs hold off only the frame's sender after a complete ACK. After a lost or broken ACK another station's SFD can come before STOP and fault: "A frame that meets the STOP" there says when, what it costs and why it is accepted. |
| Which sample finds our ACK's terminal | Every sample: STOP less than 128 µs (`ack_stop_budget_us` − `ack_stop_irq_entry_budget_us`) after it. | `portable_core.zig:handoff`, `portable_core.zig:dispatch`, `portable_mac.zig:wait_ack` | **First sample of a service:** the entry allowance covers the time before it. **`.decision` sample of a foreground call:** the terminal can be as old as the time since the `.service` sample. With `ieee802154_enhanced` the ACK is notified between the two, and its settlement follows: the time counts from the notify's check, with a limit of 64 µs that [ESP OpenThread](esp-openthread.md) proposal 17, "The STOP after an ACK", sets. An abort that is older than the notify is covered there. **None of the section's samples:** a terminal latched after the last one is found by the next service. It is older than the entry allowance by the rest of the section, for which the same place sets a limit of 96 µs, for enhanced and legacy ACKs. **`wait_ack`:** a terminal in a later poll is at most one turn of the loop old. One in the first poll can be as old as the time since the sample before the wait, or since the notify if that is later. Where the time to the sample that finds the terminal is above 64 µs, a STOP that comes more than 192 µs after the terminal can pass the check. If the next frame's preamble is then on air, STOP cuts it, and that frame is lost without a report. Its sender repeats it if it asked for an ACK. If its SFD is already latched, the final snapshot faults. GAP-enhack reads these times ([ESP OpenThread](esp-openthread.md)). **Park:** it guards the STOP of a live RX arm only. The STOP after an ACK's terminal is issued at once, with no sample between the two, so this check applies to it as to any other. |
| Immediate ACK and Pending | 12 symbols = 192 µs from FCS end to ACK preamble. Require `L < 192 µs − RX_DONE lag − setup lead − guard` for legacy Pending and separately for v2 DMA/notify. GAP-turnaround. With `ieee802154_enhanced` the notify is written only if the END's age keeps this budget ([ESP OpenThread](esp-openthread.md) proposal 17). | IEEE §§6.4.1, 7.5.6.4.2; vendor `esp_ieee802154_dev.c:isr_handle_rx_done`, `esp_ieee802154_ack.c:ieee802154_ack_config_pending_bit` | MAC launches legacy ACK and times the v2 response after generation notify |
| Peer ACK RX readiness | Peer preamble can start 192 µs after TX END. MAC turnaround must be ready by then. No foreground or ISR switch. GAP-turnaround. | IEEE §7.5.6.4.2; vendor `esp_ieee802154_dev.c:tx_init`, `isr_handle_tx_done` | Bind ACK DMA and `HW_AUTO_ACK_RX_EN` before launch |
| Legacy sender ACK wait | Program ACK_TIMEOUT=54 symbols (864 µs). The MAC waits for peer ACK after data TX. If none comes, the wait ends with the MAC's RX_ACK_TIMEOUT, reported by TX_ABORT, or with the software peer watchdog, 864 µs + `G` from the first serviced TX_DONE, whichever is first. The MAC's report can come later than the programmed time and after the watchdog: read at about 1,725 µs after the end of the frame on both chips, and at about the programmed time too. Only the watchdog bounds the wait. | IEEE §7.4.2 Table 86 and Eq. (13), §7.5.6.4.3; vendor `ieee802154_common_ll.h:ieee802154_ll_set_ack_timeout`, `esp_ieee802154_dev.c:isr_handle_tx_abort` | Treat valid ACK_RX_DONE as hardware completion inside the programmed wait. Accept the MAC's timeout whenever it comes, and let no deadline depend on its time |
| Enhanced sender ACK wait | Program 282 symbols (4512 µs). Budget 400 µs from TX_DONE service through ACK SFD service, 4096 µs for the remaining longest PPDU and one symbol for completion. An unanswered wait ends as the legacy one does, with the watchdog at 4512 µs + `G`. | IEEE §§6.3, 6.4.1, 7.2.2.3, 7.5.6.4; vendor v5.5.1 `esp_ieee802154.c:esp_ieee802154_set_ack_timeout` rounds up to symbols. The C6 turnaround capture shows the old 279-symbol wait expiring after the SFD of a good-FCS 125-byte ACK and before ACK_RX_DONE. | Support full-size enhanced ACKs. GAP-turnaround checks hardware waits and the cutoff. The host matrix also checks co-latched timeout and completion. |
| CSMA backoff and CCA | Slot 20 symbols = 320 µs. BE=3 through 5, delay 0–9920 µs. Backoffs 0–5, retries 0–7. CCA programs 8 symbols = 128 µs, using vendor CCA_DETECTION_TIME. Qualify standalone process occupancy separately. | IEEE §§6.9.9, 7.4.1–7.4.2, 7.5.1.4; vendor `esp_ieee802154_dev.c:ieee802154_transmit_internal`, `ieee802154_cca` | TIMER0 gives slot due, and the clock sample before listening RX starts finds a slot that fell due in the service before it. The longest `L` is then that of a slot that falls due just after this sample: RX start, unmask, service entry and STOP. A settings call during backoff can add its own publication to it, which only lengthens the backoff. Require quiet-slot `L + STOP + CCA lead < 320 µs` for a command without a CSL wait or a seal at the command. An untimed launch with either starts its CCA later, by less than two slots, which only lengthens the backoff ([ESP OpenThread](esp-openthread.md) proposal 5, "Backoff"). Resolve owner by live status and latches at service |
| Standalone ED/CCA process occupancy | C6 `bench_cca_ed/cca_quiet` and `cca_occupied_sample` bracketed ED_PROC occupancy at 214–229 µs with 128 µs programmed. `bench_cca_ed/ed_peak` bracketed 40,082–40,097 µs for one detection with 40,000 µs programmed. Bench acceptance places the whole occupancy bracket within programmed time − 8 µs to programmed time + 112 µs, with at most 24 µs bracket width. | ESP-IDF v6.1.1 `soc/{esp32c6,esp32h2}/register/soc/ieee802154_reg.h:IEEE802154_ED_PROC` specifies the process flag. The limits qualify flag occupancy and include measurement margin. | Keep the programmed symbol counts and the conservative ED/CCA watchdog ramp allowance. Recheck occupancy with the pre-command inactive sample on C6 and H2. The standalone flag does not yet qualify the chained assessment interval. |
| Ramp and rearm | Vendor scheduled-start leads RX 146 µs, TX 98 µs, CCA→TX 256 µs. The TX leads reach the start of the PPDU, not the end of its SFD: measured from the command to the SFD at a receiver's latch, less the 160 µs SHR, direct TX takes about 96–100 µs and CCA→TX about 321–325 µs. A timed launch and the CSL phase use the measured constants of [ESP OpenThread](esp-openthread.md) table 5 instead. GAP-ramp verifies readiness and retirement bounds. | Vendor `esp_ieee802154_dev.h:IEEE802154_{RX,TX,ED_TRIG_TX}_RAMPUP_TIME_US`, `esp_ieee802154_dev.c:next_operation`; IEEE §§7.4.1, 7.5.1.3, 7.5.6.3 | Require `L + retire + RX-ready` before the earliest next legal preamble including applicable IFS or data response. The end of an ACK wait sets no such time, because no other station knows it, and one data response can come sooner ([ESP OpenThread](esp-openthread.md) proposal 15, "When it listens") |
| Response window | Arm TIMER0 for 100 ms at service of matching Pending ACK_RX_DONE. The delay from ACK END to arming is service latency. | [Portable timing policy](ieee802154.md#5-timing-budget), IEEE §7.5.6.3 and vendor `esp_ieee802154_timer.c:ieee802154_timer0_fire_at` | Expiry retires the window continuation. The reserved active arm keeps its data and ACK |
| Timeout register and ED argument | ACK field u16 × 16 µs, range 16–1,048,560 µs for positive settings. ED field 24 bits in 16 µs symbols, LL argument u16. Keep duration input within 1–65535 µs, or with `ieee802154_enhanced` 1–65,535,000 µs. An energy scan programs at most 95 symbols at a time ([pieces](#energy-scans-in-pieces)), so its length never meets the field's limit. Reject any converted value that exceeds a verified backend bound or leaves no terminal guard. | Vendor `soc/{esp32c6,esp32h2}/register/soc/ieee802154_reg.h:IEEE802154_{ACK_TIMEOUT,ED_SCAN_DURATION}`, `ieee802154_common_ll.h:ieee802154_ll_set_ed_duration`, v5.5.1 `esp_ieee802154.c:esp_ieee802154_set_ack_timeout` | Round waits and ED up to whole symbols before budgeting the watchdog. Standalone ED selects MAX, which the driver writes ([pieces](#energy-scans-in-pieces)); CCA selects the configured assessment mode and threshold. |
| MAC compares | TIMER0/1 use relative µs and u32 thresholds. Limit positive deltas to 2³¹−1 µs. Stop and clear the old compare before programming its next role. | Vendor `esp_ieee802154_timer.c:ieee802154_timer{0,1}_fire_at` and `is_target_time_expired` | Service an already-due role in software. Both overflows reach the MAC IRQ. |
| Public clock | C6 and H2 SYSTIMER unit 0, 52 bits at 16 MHz. Wrap interval 2⁴⁸ µs. | C6 TRM §13, H2 TRM §12 and ESP-IDF `esp_hw_support/port/esp32h2/systimer.c` (32 MHz XTAL / 2) | Extend wrap within half the counter range. Use for public time, SFD metadata and synchronous checks. |
| Queuing and copy budgets | 16 FIFO descriptors, TX reserves at most 9 (8 starts and 1 terminal), measurement 1 and reserved RX 1. Keep one extra descriptor in escrow while a held poll head lends its credit to a recovery arm. Commit that head only after settling rearm evidence. Use 17 aligned 128-byte data result slots for queued/reserved RX and one borrowed result, plus one 128-byte MAC data RX buffer. Use two private sender-ACK RX slots so one can remain borrowed across a new TX. A matched ACK slot travels with its terminal. Separate 128-byte TX and outgoing ACK slots never serve as RX storage. | Software sizing and portable event/borrow contract | RX_DONE service copies at most 125 bytes before ACK setup. Include that copy in the GAP-turnaround budget. With `ieee802154_enhanced` the copy follows the pending-bit write and the notify. Capacity and DMA tests include co-latched RX, start and terminal, and cover foreground staging and cache-off dispatch. |

#### Terminal deadline arming

Use TIMER1 for these waits. Program it before issuing a producer command, or when accepting
SFD/END evidence for the next wait. The one exception is an enhanced ACK with `ieee802154_enhanced`
(the "Our ACK in A" row). Clear the previous role before rearming. Keep the RX or ACK deadline while its phase drains.
Switch to the STOP role only when issuing STOP.
Use surviving terminal evidence before an expired compare. With no terminal at the deadline,
record a sticky fault and retire the operation, except for the peer ACK timeout below, which every chip handles with the software peer watchdog.
TIMER1 remains off in enabled idle and quiet
RX. For SYSTIMER failure, see the [clock-fault rule](#clock-fault-rule).

Use a 320 µs service guard `G` as a design budget (one IEEE backoff unit). GAP-watchdog verifies
it covers worst-case status visibility and masked/IRQ service. The vendor launch leads in
the timing table are not upper bounds: CCA→TX takes longer, and G absorbs the difference. Save one watchdog launch
origin from SYSTIMER before issuing TX. Program remaining deltas from that origin for
C/T using a fresh clock read. Anchor W to the first serviced TX_DONE. The frame has ended by
then, so the peer's ACK has its whole time. The deadline does not follow from the MAC's own timeout,
which can come later than the programmed time. In W the deadline is an ordinary end of an
unanswered wait. The others are only for terminal recovery.
A co-latched transition retires only the old compare role. Arm only the surviving wait.

| Wait | Arm point | Deadline budget | On expiry |
| --- | --- | --- | --- |
| Receiving frame in R/B | First SFD or current-RX status observation | 4096 µs (PHR + full PSDU after SFD) + G | Fault if no END or classified abort |
| Our ACK in A | Accepted RX_DONE before v2 notify; legacy auto-ACK already enabled. With `ieee802154_enhanced`, after the notify, in the same masked service, with the deadline counted from the same sample ([ESP OpenThread](esp-openthread.md) proposal 17). | 192 µs + at most 4256 µs ACK airtime + G | Fault if no ACK terminal; publish reserved RX with verified flags |
| CCA→TX in C | Before CCA_TX_START | 256 µs launch lead + 4256 µs maximum PPDU airtime + G. The measured lead is up to about 70 µs longer (table 5, "Ramp and rearm"), which leaves about 250 µs of G. With the enhanced option, an untimed launch adds a launch reserve for the seal and the CSL wait before its command ([ESP OpenThread](esp-openthread.md) table 7) | Fault if no valid TX_DONE or classified CCA abort within the assessment and transmission bound. A missing TX SFD cannot fault a transmission within that bound |
| Data TX in T | Before direct TX_START or on CCA TX SFD replay | From launch: (98 µs direct or 256 µs chained lead) + PPDU airtime + G, plus the same launch reserve as C for an untimed launch with the enhanced option | Fault if no TX_DONE or classified abort |
| ACK wait in W | On TX_DONE replay | From first serviced TX_DONE: programmed ACK wait + G | If the MAC has not reported its timeout by then, issue STOP and settle its final snapshot. Verified retirement without a match earns no ACK or a retry. A candidate never extends the bound |
| Peer watchdog during Close | Keep any observed expiry. Otherwise sample immediately before the STOP write against the original compare | MAC TIMER1 and SYSTIMER service clock | Preserve a valid co-latched ACK after the STOP, verified or not. An unverified STOP then faults with `radio_timeout`, or under C4 with the clock's fault. Sleep, Disable and Deinit suppress retry and new receive admission |
| ED/CCA in M | Before each ED_START | 146 µs + (length of this piece, or 128 µs CCA) + G | Fault if no ED_DONE or classified abort |
| Synchronous STOP | Before STOP | 10 ms, the in-tree legacy `Radio.stop` budget | Wait on process flags before the only event snapshot. Settle complete evidence and finished DMA even on timeout. Quiet RX also meets the fast commitment bound. Fault if retirement fails. GAP-close |
| Reset verification | At reset escalation after failure | Check readback immediately in ISR. In synchronous FG allow at most 10 ms on SYSTIMER | Isolate IRQ sources. Quarantine if DMA retirement or isolation cannot be verified |

### 6. Spec rules

GAP-close covers filter/ACK conformance. GAP-turnaround covers ACK timing.
GAP-cca-ed covers CCA and peak measurement.

| Clause | Rule | Host test family |
| --- | --- | --- |
| IEEE §§6.1.2, 6.5.3.2 | Admit 2.4 GHz channels 11–26. Use the variant's validated channel/power encoding. | `wire/channel_range` |
| IEEE §§6.3, 6.4.1, 7.2.1.9 | Check length before indexing. PHR includes the two FCS bytes, which TX hardware generates. RX exposes the CRC-good wire MAC slice and exact recomputed FCS. Bad CRC cannot earn an ACK. | `wire/phr_crc` |
| IEEE §§7.2.1, 7.2.2, 7.5.6.2 | Validate version-dependent field presence, including PAN compression, sequence suppression, reserved modes and truncation. Accept beacons per PAN/discovery, and destinationless same-PAN data/commands only as coordinator. Promiscuous delivers CRC-good frames without parsing or ACK. | `wire/filter_and_malformed` |
| IEEE §§7.2.1.1.4, 7.5.6.2, 7.5.6.4 | A data or command frame to a broadcast PAN and local unicast address may earn ACK. A short destination of 0xfffe or 0xffff, a destinationless frame, or a beacon cannot earn ACK. Wrong PAN/address, malformed requests and reserved frame version cannot earn ACK. Validate TX ACK-request correlation inputs before DMA. | `wire/ack_eligibility` |
| OpenThread `mac_frame.cpp`, `TxFrame::GenerateEnhAck` | A version-2 ACK we send echoes the request's sequence number and is addressed to its source, if it has one. A peer can require the destination. | `wire/ack_identity_and_deadline` |
| IEEE §§7.2.2.3, 7.5.6.4 | Legacy RX ACK has exact legacy shape and matching DSN. Version 2 uses sequence or suppressed-sequence address correlation and valid IE structure. Raw security stays opaque in the portable view. Only correlated CRC-good ACKs completed by the MAC wait qualify. Ordinary filtered RX rejects unsolicited ACKs. | `wire/ack_identity_and_deadline` |
| IEEE §§7.2.4, 7.5.8, 7.6 | Bound IE parsing. Preserve opaque secured MPDUs and their MIC. Generate only minimal unsecured v2 ACKs. | `wire/secured_and_ie` and existing `header.zig` fixtures |
| IEEE §§7.3.4, 7.5.6.3 | Use known or possible Data Request and short/extended source-match policy for Pending. With idle RX disabled, a matching eligible Pending ACK to a Data Request opens response RX, unless the TX has `receive_after` (`ieee802154_enhanced`): its idle RX on the same channel takes that role. Window frames never consume a deferred renewal. | `wire/pending_response` |
| IEEE §§7.4.1–7.4.2, 7.5.1.4, 7.5.6.4.3 | Unslotted CSMA resets NB and BE each attempt, saturates BE and uses post-increment exhaustion. Zero budget performs one immediate CCA. CCA-off ignores backoffs. Only no-ACK retries spend retry budget. | `wire/csma_retry` |
| IEEE §§6.8.3.4, 6.9.7, 6.9.9 | Standalone ED reports peak dBm. CCA uses configured energy/carrier mode and reports clear=true. RSSI reads the current settled arm without consuming packet evidence. | `wire/peak_cca_rssi` |

### Energy scans in pieces

Status: implemented with host tests, and measured on the C6 and the H2 ([GAP-scan](#bench-gap-scan)).
Scans beside Wi-Fi are measured on the C6. Scans beside BLE remain to be measured.

**Problem.** The receiver chooses its gain when it first detects a frame, or something it takes for
one, and keeps that gain until the hardware energy detection (ED) ends. If the first signal is
faint, the gain is high and a strong frame later in the same ED reads 24 to 28 dB too low, on the
C6 and the H2. A scan of one long ED therefore misses what it is for. A new ED chooses its gain
again. A STOP between two EDs changes nothing.

**Rule.** An energy scan is a run of short EDs, the *pieces*, until the scan's end time. Its result is
the highest level of its pieces. It stays one operation: one admission, one reserved credit, one
`energy_scan` state and one terminal. The rule holds in every build of the portable driver.

- `scan_piece_us` is 1 ms: 63 symbols, 1008 µs.
- The end time is the clock at the first arm + 146 µs + the requested duration in whole symbols. It
  is fixed at admission, so the time between pieces does not lengthen the scan.
- At each start, let `rest` be the end time − now − 146 µs. If `rest` is at most 1520 µs (95 symbols:
  a piece and 512 µs), one last piece takes all of it, rounded down to symbols. Otherwise the piece
  is 63 symbols.
- After a piece, the next one starts only if `rest` is at least 128 µs, the shortest detection that
  the driver already uses (CCA). Otherwise the scan ends with the highest level so far.
- So without a refusal, a scan of up to 1520 µs is one ED with the length that was asked for. In a
  coexistence image a refusal can be followed by a second, shorter ED for what is left, but only in a
  scan of more than 1120 µs ([refused scan pieces](esp-ieee802154-coex.md#refused-scan-pieces)).

**What is not guaranteed.** The result is a lower bound of the highest level on the channel:

- A strong frame that lies wholly in one piece, behind a faint one, can still read low. That takes a
  frame that ends within a piece, so in the normal case only one shorter than a piece and the gap
  before the next, about 1.2 ms of air: a PSDU of up to about 30 octets. A longer frame reaches a new
  piece. In the last piece, or a scan of one piece, the limit is its own length, up to 1520 µs.
- A signal in the time between two pieces is not measured. The shortest frame is 352 µs, longer than
  the normal gap, so only a gap that a masked section or a refusal lengthens can hide a whole frame.

**Length of a piece.** The choice is between hiding and load:

| Piece | Restarts per second | CPU share at the slowest qualified clock | Time between pieces | Strong frames that can hide behind a faint one |
| --- | --- | --- | --- | --- |
| 1 ms | about 850 | about 6 % | about 15 % | PSDU up to about 30 octets |
| 2 ms | about 460 (estimate) | 3 to 4 % (estimate) | about 8 % (estimate) | up to about 60 octets (estimate) |
| 10 ms | about 98 (estimate) | 0.7 % (estimate) | 1.7 % (estimate) | every frame: the longest is 4256 µs |

The first row is measured with the driver's own scan (GAP-scan), on the C6 at 80 MHz and on the H2 at
96 MHz. Both chips lose about 170 µs between two pieces, and the service of a piece's end takes about
70 µs. The other rows are calculated from the same two times.

1 ms is chosen because a scan exists to find other networks, whose beacons are short: at 10 ms a
faint beacon hides a strong one a few milliseconds later. The load lasts only as long as the scan,
when the radio has no other work. The lost share costs little: a frame that overlaps a gap is
measured by the piece before or after it. If a change to the driver takes the load above 10 % at a
qualified clock, the length becomes 2 ms, and nothing else in this section changes but its numbers.

#### Pieces: states and ownership

M has these internal states. `state()`, admission and the other phases do not see them.

| State | Hardware doing | Entered by | Left by | Transition owner |
| --- | --- | --- | --- | --- |
| Running | One ED | Admission, or a start from the two states below | ED_DONE, abort, watchdog, STOP | Resolve |
| Owed | Nothing | A piece's ED_DONE that is not the scan's end. In a coexistence image also a refusal that is not the scan's end, when the settlement that finds it may not rearm | The start at the end of the same settlement. After a refused park, the resume. Close, park or fault ends the scan | Resolve |
| Holding (coexistence image) | Nothing, PTI IDLE, TIMER1 `scan_hold` | A refused piece ([refused scan pieces](esp-ieee802154-coex.md#refused-scan-pieces)) | The compare, Close, park, fault | Resolve |

| Field | Written by | Read by | Guard |
| --- | --- | --- | --- |
| End time | FG at admission | Resolve at each start | Mask |
| Highest level, null until a piece has completed | Resolve at a piece's ED_DONE | Resolve at the scan's end | Mask |
| Internal state | FG at admission, Resolve | Resolve, Close, park | Mask. No producer is active in Owed or Holding, so Close and park issue no STOP there and publish the scan's Aborted themselves |
| Arm ID and timer generation | Resolve at each start | Resolve | Each piece takes a new arm ID and a new TIMER1 generation, and clears stale latches first. ED_DONE or an abort of the piece before is stale for the new one. Between pieces the ID is still that of the piece before, so there the internal state decides |

**Who restarts.** Settlement records the level and retires the piece. The continuation at the end of a
settlement that may rearm (`resume_listening`) starts the next one, as it restarts RX. Every read
that can consume ED_DONE passes there: the interrupt's, both foreground reads of one dispatch
(`.service`, then `.decision`) and the extra read of `poll`. After a restart by the first foreground
read, the second sees the new arm with its latches clear.

Settlements that may not rearm (Sleep, Disable, Deinit, park and clock publication) never start a
piece. *Invariant:* every masked section that leaves the driver in M leaves a piece running or a hold
armed. A host test checks it after every dispatch.

**Between pieces.** The measurement is still live in Owed and Holding, but no producer is active:

- *A STOP that retires a piece does not end the scan.* If ED_PROC still reads active after a piece has
  ended, by ED_DONE or by a refusal, `handoff(.retire)` stops the MAC first, as after any natural
  completion. The piece is then retiring while its measurement stays live. ED_STOP in the final
  snapshot is that STOP's own, an ED_DONE there is stale, and the snapshot publishes nothing. The next
  piece or the hold starts after the STOP is verified, because the STOP uses TIMER1 too. A STOP that is
  not verified faults, and the fault ends the scan.
- *The internal state decides what is stale.* The arm ID changes only at the next start, so a late
  latch of the piece before still carries the current ID. In Owed and Holding every ED_DONE and ED
  abort is stale, whatever its ID: clear it and discard it.
- *Close and park publish the terminal themselves.* `active_producer` returns null, so the handoff
  issues no STOP, returns `retired` at once and has no final snapshot that could end the measurement.
  Sleep (the association pause's too), Disable, Deinit and park then retire a hold and finish the
  measurement that is still live: one Aborted, and its credit is spent.

Rejected:

- restarting where the executor reads ED_DONE: a dispatch has more than one read, a restart in only
  some of them ends the scan early, and the reducer's arm ID and watchdog would not know the piece;
- splitting the scan in each adapter: every consumer would need it, with a terminal, an RX restart
  and a call for each piece;
- a STOP between pieces, which frees nothing that a new ED does not;
- reception with RSSI, or ED and RX in turn: both read a strong frame right, but reception needs RX
  slots, filters and ACK rules for frames nobody asked for, and turns are deaf to energy that is not
  a frame.

#### Pieces: events

| Event in M | Energy scan |
| --- | --- |
| ED_DONE | Keep the higher level. Start the next piece, or publish `energy_scan_done` with the highest level at the scan's end |
| RX_ABORT 24, ED_ABORT | `energy_scan_failed` with Aborted. No further piece |
| RX_ABORT 25, ED_STOP | Only from the driver's own STOP. Otherwise fault |
| RX_ABORT 26, ED_COEX_REJECT | Aborted. In a coexistence image, [try again](esp-ieee802154-coex.md#refused-scan-pieces) |
| RX_ABORT 7, or another reason | Fault, as before |
| TIMER1 with no terminal | Fault. A compare that a masked section let pass together with ED_DONE settles as ED_DONE: the terminal wins, as for every wait |
| Sleep, Disable, Deinit, park for a peer's radio reset | Settle a piece that has ended by the rules above first, also from the final STOP snapshot. If that is the scan's end, publish its terminal. Whether an ED_DONE is the last is decided by `rest` when it is settled, whoever settles it: a full piece settled here with `rest` below 128 µs is the last and publishes `energy_scan_done`. Otherwise Aborted, also in Owed and Holding: the levels so far do not cover the time that was asked for |
| Park that is refused | The scan goes on. The resume starts an owed piece or keeps the hold |
| Clock fault | Rule C3 drops the start of a piece. The published fault ends the scan with Aborted, unless a piece that was started as the last one has earned its ED_DONE. Without a clock there is no `rest`, so a full piece never counts as the last here |
| `transmit`, `receive`, `energy_scan`, `cca` | Busy, between pieces too: no foreground call runs there |
| Settings, source match | Publish for the next data arm. The pieces do not change |
| Timed TX or an RX window due (`ieee802154_enhanced`) | A timed TX cannot be queued: `energy_scan` is Busy with one queued, and `transmit` is Busy in M. A window that falls due is recorded and opens after the scan's terminal, never between pieces |
| Entropy arm (`ieee802154_enhanced`) | Not a scan: always one ED with its own outcomes ([ESP OpenThread](esp-openthread.md) proposal 10) |
| Wake | None between pieces. The terminal wakes as before |

A piece's level is read at the service of its own ED_DONE, before the next start.

**Masked sections.** A client's masked section delays the service of ED_DONE, and the receiver is off
until then. The lost time is at most the length of that section. It does not lengthen the scan,
because the end time is fixed, and does not fault. With sections of 64 µs, the driver's allowance
for interrupt entry, at the end of every piece, the scan loses 5 % more of its time (estimate). A
delay past the end time ends the scan late by that delay, as with one ED.

#### Timing of a scan

| Quantity | Value or bound | Source | Used in |
| --- | --- | --- | --- |
| Piece | 63 symbols, 1008 µs. The last one 8 to 95 symbols. A scan of 1 to 112 µs is one piece of 1 to 7 symbols | This section | `ED_SCAN_DURATION` of each start |
| Watchdog of a piece | 146 µs + its length + G | "Terminal deadline arming" | TIMER1, new generation at each start |
| Normal time from one start to the next | At most 1.2 ms on the C6 and the H2 | GAP-scan | Restarts per second, time between pieces |
| End of the scan | *Without a refusal:* not before the end time − 274 µs (146 + 128). *With a refusal, in a coexistence image:* not before the end time − 1274 µs (1000 + 146 + 128). Counted from the first start, that is the duration in whole symbols less 128 µs, or less 1128 µs. After the end time only by the MAC's occupancy (the ED row of table 5) and the service delay. Close, park, a fault and RX_ABORT 24 end a scan at any time | This section and [refused scan pieces](esp-ieee802154-coex.md#refused-scan-pieces). A full piece starts only with more than 1666 µs left, so in the normal case at least about 450 µs are left for the last one, and only a delayed service or a refusal ends a scan early | One operation's timeout; `energy_scan_blocking`; the self-tests below |
| Load | At most 10 % of the CPU at the slowest qualified clock, while a scan runs | This section; GAP-scan measures about 6 % | Choice of the piece's length |

**ED_SAMPLE_MODE.** The reset value is 0, MAX, while ESP-IDF v6.1.1
(`esp_ieee802154_dev.c:ieee802154_mac_init`) writes AVG. A level that is an average over a piece is
not a peak. `portable_assessment.zig:configure`, which rewrites `ED_SCAN_CFG` before every
standalone ED, CCA and CCA→TX, writes MAX in every build. No reset or earlier user of the MAC can then
change it.

**CCA.** Standalone and chained CCA stay one ED of 128 µs and are not affected. Each one is a new ED, so
it does not inherit a gain. A faint frame that comes first could only hide a strong one that starts
inside the same 128 µs, and two frames that follow each other are at least 192 µs apart. What
remains are two senders that overlap, where the later one is judged low.

**Legacy driver.** `ieee802154.zig:energy_detect` blocks, reports an average and has no scan operation.
It is out of scope, and is to be deleted ([Open questions](#open-questions)).

#### Consumers of energy scans

| Consumer | What it asks for | Effect |
| --- | --- | --- |
| `IEEE802154_Radio.zig`, `energy_scan`, `energy_scan_blocking` | 1 to 65,535 µs, one terminal, the highest RSSI seen | Contract unchanged. The blocking call's timeout is unaffected, because the end time is fixed |
| `modules/openthread`, active and energy scans | One call for the whole time, 300 ms for each channel by default | Pieces inside the one call |
| `modules/openthread`, MGMT_ED_SCAN | One call for each of the commissioner's counts, up to 65,535 ms | As above |
| OpenThread's channel monitor | Single RSSI samples (scan duration 0) | Never calls `energy_scan`; not affected |
| `modules/zigbee`, formation scan | Parts of up to 65,535 µs, and the highest level of those that completed | Each part runs in pieces. An aborted part does not discard the others, because every level is a lower bound ([long scans](zigbee-esp.md#1-phases), which also says what Wi-Fi's slot can cost) |
| `ieee802154_bench`, `cca` and self-tests of 128 and 1024 µs | One ED | One piece, as before. After a refusal too, since they are too short for a second try |
| `selftest_ieee802154_timed_rxafter`, `_timed_rxafter_wifi`, `_timed_scan` | Long scans, their end, abort reason and the MAC's level register during them | The bench record keeps the first start, the last terminal and the last abort of a scan. The checks for a MAC that cuts the duration are dropped. `timed_rxafter_verdict.zig`, `Scan.ended_early`, asks for the whole duration, which is more than either bound of the [timing](#timing-of-a-scan) table: it takes the one that applies to the image. The record's last terminal is that of a piece, not of the scan. A refusal that leaves just enough time starts a hold, and if the scan then ends behind it, that terminal is older than the scan's end by the hold and by the services of the refusal and of the compare. The check of the record allows two service allowances for them |
| `ieee802154_bench`, the two scans of 40 ms | The level of a quiet channel, and the peak of two whole frames of a peer. One bracket of ED_PROC gives the scan's length and shows that both frames were on air during it | The levels hold. ED_PROC falls between pieces, so the window runs from the first piece's start, after its ramp, to the last piece's terminal, both from the bench trace. Both frames must lie wholly inside it, and the bounds of the [timing](#timing-of-a-scan) table replace the check of the bracket's length. A frame of 4256 µs is longer than a piece and a gap, so a new piece meets each. `inspect_assessment` is off for both scans: it polls in every start until ED_PROC falls, which would mask interrupts for each whole piece. It stays on for CCA and the scan of 1024 µs, which keep the bracket |
| `ieee802154_bench`, the scan of 10 ms (GAP-ramp) | No level: Sleep follows the start at once and must end the scan as Aborted, with its STOP verified in time | Unchanged. Sleep meets the first piece running, and cancels it with a STOP |

#### Pieces: host tests

The oracle (`reference_model.zig`) models the scan by its end time and the levels of its pieces, and
`portable_matrix.zig` drives both. The oracle has no coexistence hold, so the cases of
[refused scan pieces](esp-ieee802154-coex.md#refused-scan-pieces) are reducer tests.

| Test | Shows |
| --- | --- |
| `scan/pieces_keep_highest_peak` | The highest level wins in the first, a middle and the last piece; one terminal, one credit |
| `scan/pieces_end_on_time` | Lengths of the pieces for 1521 µs, 65,535 µs and 65,535,000 µs, and the end's bounds with delays between pieces |
| `scan/short_scan_is_one_ed` | Without a refusal, 1, 112, 128, 1024 and 1520 µs program one ED of the requested length in whole symbols |
| `scan/restart_from_every_read` | ED_DONE seen by the interrupt, by either read of a dispatch and by `poll` starts exactly one piece; a stale ED_DONE starts none; the invariant holds after every call |
| `scan/late_service_with_watchdog` | ED_DONE together with the watchdog's compare, and a service after the end time |
| `scan/retiring_stop_goes_on` | ED_PROC still active after a piece's ED_DONE: the STOP and its final snapshot publish nothing, the next piece starts after the STOP is verified, and one terminal follows at the end. A STOP that is not verified faults |
| `scan/late_latch_between_pieces` | An ED_DONE or abort of the piece before, with the current arm ID, changes neither the level nor the state |
| `scan/close_and_park_between_pieces` | Sleep, Disable, Deinit and park with a piece running, with the ED_DONE of a full piece latched and `rest` above and below 128 µs, in the last piece, and in Owed: exactly one terminal each, and no STOP when no piece runs; a refused park goes on |
| `scan/clock_fault_between_pieces` | A clock fault at the restart drops the start and ends the scan once; with it, the ED_DONE of a full piece gives Aborted and that of a piece started as the last one its level |
| `scan/window_waits_for_scan` | A due RX window opens after the terminal |
| `scan/entropy_arm_is_one_ed` | An entropy arm longer than a piece is one ED |
| `scan/sample_mode_written` | MAX is written before every ED, CCA and CCA→TX, whatever the register held |

#### Bench: GAP-scan

`selftest_ieee802154_timed_scan` uses the driver's own `energy_scan` on the C6 and the H2, with a peer
that sends a faint and then a strong frame. The self-test first reads both levels alone, as references.

| Arm | Scan | Peer |
| --- | --- | --- |
| `faint_*` | 100 ms | faint frame at 30 ms, strong one at 70 ms |
| `close_*` | 50 ms | short faint frame at 32 ms, short strong one at 37.5 ms |
| `long_*` | 2 s | strong frames at 1.5 s and 1.8 s |

Each arm runs with the driver's scan and, as a control, with one ED for the whole time. *Pass:* the
driver's scan reports the strong frame within 6 dB of its reference in every run, and the control
of `faint_*` reads it low. A control that reads it right shows that the test did not produce the
problem, and the run gives no verdict. A run with foreign traffic above the reference is
repeated.

The same image logs the time from a piece's ED_DONE to the next ED_START, the service of a piece's end
at the slowest qualified clock and its share of the CPU, and the scan's end against its end time.
Each must stay in the bounds of the [timing](#timing-of-a-scan) table. No other radio runs, so the
scan's end is held to the bound without a refusal, the end time − 274 µs. The bound with a refusal is
checked beside Wi-Fi ([refused scan pieces](esp-ieee802154-coex.md#refused-scan-pieces)).

## First-fault record

The sticky fault keeps the first reason and a saturating count. A `radio_timeout` from a
standalone C6 then names neither the check that raised it nor the frame on air. The opt-in
first-fault record keeps, for the first fault of each fault batch, enough evidence to name
the raising check and to match the fault to a sniffer capture: the operation's channel, MAC
header and attempts, the radio clock, and the deadlines the check compared against. It
changes no reducer decision, result or poll event. It holds the driver's evidence only: the
calls a stack or an SDK makes around the fault belong to the caller's own log.

A fault batch opens with a fault when no batch is open. It closes when poll consumes the
`.fault` event, when Enable moves the radio from D to I, or when `take` hands the record
out, whichever comes first. A batch
that opens in I to M moves the radio to D with its first fault. A batch can also open in D,
for example when poll or `take` closed the earlier batch before its recovery ended: an unverified
reset, a clock publication or a security-engine readback in D. The radio is already in D then. Only
Enable leaves D, so every later fault of a batch occurs in D, after the first fault and
before any Enable: a deferred fault in the same settlement, an unverified reset, a clock
publication or a security-engine readback during the same recovery. The first fault of a
batch opened in I to M is the one that ended the operation. A batch opened in D has no
operation of its own.

A fault after Enable opens a new batch even when the sticky fault is still pending. That
happens when an adapter enables before it polls, or after a base blocking wrapper, which
polls with `.preserve_fault` and leaves the fault pending. `.enable` does not clear the
sticky fault, so poll then reports both batches in one `.fault` with their summed count. The
record keeps the batches apart.

### Site identifiers

Every call that raises a fault names a `FaultSite`. The site names the check, not a source
line, so a record keeps its meaning across edits. `FaultSite` is an `enum(u8)` with explicit
values. Sites append, and a retired site keeps its value reserved. `FaultSite` is also the
type of `Timeout.site`, so it includes `park_cutoff`, the value a park record uses, which no
fault raises.

| Site | Raising check | Usual reason |
| --- | --- | --- |
| `data_unfinished` | Data RX without END or without finished RX DMA, with an RX abort that classifies as a fault, an RX abort reason 16–19, or our ACK latched | `producer_revocation` |
| `data_undelivered` | Data RX after END with finished DMA whose frame the filter does not deliver, with an RX abort that classifies as a fault, an RX abort reason 16–19, or our ACK latched. The data context is released first. | `producer_revocation` |
| `data_deliverable_abort` | An RX abort that classifies as a fault on a deliverable frame, before the frame is saved | `producer_revocation` |
| `data_unowed_ack` | A saved frame that owes no ACK, published first, with our ACK latched or an RX abort reason 16–19 | `producer_revocation` |
| `ack_stop_unlaunched` | An own-ACK completion for a non-legacy ACK software never launched: after STOP, and with `ieee802154_enhanced` also live | `producer_revocation` |
| `enhanced_ack_dma_busy` | Enhanced ACK generation found its DMA slot live | `producer_revocation` |
| `enhanced_ack_build` | Software enhanced ACK generation failed, in an image without the enhanced MAC | `producer_revocation` |
| `own_ack_abort` | Unclassified abort while sending our ACK | `producer_revocation` |
| `peer_slot_unavailable` | No reserved event slot for a sender-ACK result, at admission, at an untimed launch or in a timed TX's launch stage | `event_reservation` |
| `sender_abort` | Unclassified TX abort, RX abort during TX, or a peer abort before W | `producer_revocation` |
| `cca_conflict` | CCA evidence contradicts the assessment owner | `producer_revocation` |
| `peer_ack_outside_wait` | Peer ACK evidence outside W | `producer_revocation` |
| `peer_abort` | Unclassified abort in W | `producer_revocation` |
| `peer_active_unknown_after_ack` | Peer RX state unknown after a matched ACK. The TX is finished first. | `producer_revocation` |
| `peer_active_unknown` | Peer RX state unknown when W ends without an ACK | `producer_revocation` |
| `measurement_abort` | Unclassified ED or CCA abort | `producer_revocation` |
| `snapshot_failure` | The settled evidence reports a failure while no clock fault waits for publication: for example a clock stall whose fault was already published. A clock fault still waiting for publication settles as `clock_in_settlement` instead. The evidence also carries a pair image's failed-proof flag, but an earlier check publishes a fault or panics first. | the executor's reason |
| `clock_in_settlement` | A latched, unpublished clock fault published at the end of a settlement. The site names where the fault is published, not which clock read latched it: that read can be the settled snapshot's own, or any earlier one, such as the handoff's clock read, a TIMER1 arm or a peer STOP's clock sample. | `clock_stalled` |
| `retiring_abort` | Abort evidence that the retiring producer's STOP does not explain | `producer_revocation` |
| `wrong_tx_source` | Coexistence: a TX abort that names another radio's source in R, B, A or M | `producer_revocation` |
| `stop_unverified` | STOP settlement could not verify retirement | `radio_timeout` |
| `successor_during_ack_retirement` | Successor RX evidence while retiring our ACK | `radio_timeout` |
| `coex_tx_break` | RX or peer-ACK evidence latched with a coexistence TX break. The TX is finished first. | `producer_revocation` |
| `ambiguous_rx_dma` | A new RX SFD latched with an END or ACK whose frame the RX DMA cannot attribute | `radio_timeout` |
| `successor_during_ack` | Successor RX evidence during our ACK. The received frame is published first. | `radio_timeout` |
| `terminal_watchdog` | TIMER1 terminal deadline with no terminal | `radio_timeout` |
| `clock_publication` | A latched, unpublished clock fault published outside settlement, in D or I, where no producer evidence is left to settle | `clock_stalled` |
| `security_engine_stuck` | The SEC_EN clear readback still shows the engine selected | `producer_revocation` |
| `rearm_failed` | Pair images: after a batch applied outside D, the executor's failed-proof flag is set. A failed check of the acquisition at Enable or at a park's restore, of the RX configuration, of the interrupt event masks and routes, of a coexistence priority or of the restore cutoff sets it. Preparing an Enable clears it. A fault published first at the same point, such as a clock fault or a failed TX-break recovery, takes its own site. | `producer_revocation` |
| `ack_drain` | An owed own ACK did not finish by a park cutoff that comes before its deadline. At its deadline the site is `terminal_watchdog` | `radio_timeout` |
| `stop_budget` | No time was left in the synchronous STOP budget at handoff | `radio_timeout` |
| `saved_rx_after_stop` | Saved RX still held after the handoff STOP settled | `producer_revocation` |
| `coex_recovery_failed` | Coexistence TX-break recovery retirement failed | `producer_revocation` |
| `startup_check` | The evidence read after Enable, a launch or a restart reported a failure that no earlier check published. A pair image's failed-proof flag never reaches it: see `rearm_failed`. | the executor's reason |
| `isolation_unverified` | IRQ isolation readback failed | `interrupt_isolation` |
| `security_wipe` | Key wipe readback failed | `producer_revocation` |
| `reset_unverified` | Reset retirement could not be verified | `interrupt_isolation` |

The reason column gives the reason each site raises. The record stores the actual reason, so
a site whose reason comes from its caller stays exact.

Each call has one site. The deferred fault in settlement carries its site beside its reason,
assigned at every assignment to the deferred reason, so the last assignment names both.
`publish_settled_clock_fault` takes the site as an argument: settlement passes
`clock_in_settlement`, and the publication outside settlement passes `clock_publication`. A
latched clock fault takes precedence over a deferred reason, as in C4. The record's `mode` and
STOP part still show the STOP state it displaced.

Settlement tests `clock_fault_pending`, which is the executor's `clock_unpublished` flag, so
it publishes a fault that any earlier read latched. These paths all end in
`clock_in_settlement`:

| Latch | Publication |
| --- | --- |
| The settled snapshot's own clock read | That settlement |
| The handoff's clock read, or a fault pending at handoff entry | `handoff_clock_fault`, through `settle_then_publish_clock_fault`, in a `.drain` settlement |
| The TIMER1 STOP arm or a peer STOP's clock sample, in the flush that issues STOP | The handoff's final settlement |
| An action applied by a flush in R to M | `flush`, through `publish_clock_fault`, in a `.drain` settlement |
| With `ieee802154_enhanced`, either clock read of the timed-launch call (`now1`, `now2`) | The launch stage's next flush, in C or T with the TX live, through `publish_clock_fault`, in a `.drain` settlement |

A radio deadline's service read, comparator arm or post-arm comparison ([ESP
OpenThread](esp-openthread.md) proposal 8) follows the same split by phase: with nothing to
settle, in I, it ends in `clock_publication`, and in R to M in `clock_in_settlement`.

The record does not say where the clock latched. `latch_clock_fault` belongs to the executor.
It runs from the executor's `clock()` and from `extend_public_clock`, which most clock reads
reach, and from the restore cutoff read, the coexistence hook clock and the enhanced launch
wait. A field for the latch point was rejected. It would need a site argument on
`latch_clock_fault` and on `clock()`, with callers in both the reducer and the executor, and a
byte written by the executor, outside the record's single writer. Every latch point reads the
same counter, so the field would name the read that met the stall, not why the counter stalled.
The record's `origin`, `entry_phase` and `mode` name the dispatch and settlement that published
it.

### Operation context

Several sites, and settlement itself, tear the operation down before the fault:

| Path | Teardown before the fault | Context gone at a capture in `record_fault` |
| --- | --- | --- |
| `stop_unverified` with W | The final block's `no_ack` finishes the TX before the deferred fault. When the hardware ACK timeout settled first, the TX finished in an earlier settlement and the peer is retiring. | TX |
| `peer_active_unknown_after_ack` | `finish_tx(.acked)` | TX |
| `coex_tx_break` | `finish_tx(.failed)`, then the deferred fault | TX |
| `successor_during_ack` | `publish_rx` | data |
| `data_undelivered` | `release_data` | data |
| `data_unowed_ack` | `publish_rx` | data |
| A deferred fault in final settlement of M | The final block's `finish_measurement` | measurement |

The record keeps a snapshot of each operation, taken when the operation is torn down. Two
alternatives were rejected:

- **Select the retiring producer at capture.** `retiring` holds only the STOP kind.
  `finish_tx` drops the `Transmission` with its pinned channel and attempts, and `publish_rx`
  and `release_data` drop `Data` with its channel, origin and SFD stamp. `tx_dma` keeps the
  bytes, but no channel or attempts, and RX DMA is one buffer that every RX arm reuses.
  Nothing is left to select.
- **Snapshot at dispatch or settlement entry.** That copies a context on every interrupt. A
  park can also settle several snapshots in one dispatch, so the operation that a fault's
  handoff retires is not always the one its entry held.

Teardown runs once per operation and is the last point its fields exist.

| Snapshot | Written at | Contents |
| --- | --- | --- |
| Ended TX | Entry of `finish_tx`, before it drops `tx` | Arm, clock, the pinned launch channel, the request length, the first three MPDU bytes, attempts, phase, status, started, seen on air, ACK requested. The bytes come from `tx_bytes`, the buffer the foreground staged: `tx_dma` in an image without the enhanced MAC, `staged_tx` in one with it. That buffer holds this TX's frame from admission until its terminal is polled, whether or not its launch reached the radio. In an enhanced image `tx_dma` does not: only a launch that runs copies the staged frame there, so after a dropped launch it holds an earlier frame. A launch that runs edits the staged frame past its first three bytes only (the frame counter, the CSL IE, the payload and the MIC), so the header is also the one on air. |
| Ended RX | `publish_rx`, `release_data`, and `reject_data` where it publishes a retained reject, each before it drops `data` | Arm, clock, channel, origin, phase, SFD seen, owned, saved, END complete, the frame length and the first three MPDU bytes. The bytes come from the saved frame, or from RX DMA when the caller saw END with finished DMA; otherwise none. RX DMA bytes are marked by the RX DMA rule below. |
| Ended measurement | Entry of `finish_measurement`, before either of its branches, entropy arm or scan and CCA, drops `measurement` | Arm, channel, operation |

`release_data` and `reject_data` take an argument, `void` in an opt-out image, that says
whether the caller saw END with finished DMA and whether it proved RX DMA still holds that
frame. The teardowns inside `record_fault` run after the capture, which has already copied
their live contexts.

RX DMA rule: RX DMA bytes are marked after END only when END is latched, RX DMA has
finished, the MAC is not receiving, and no second SFD has latched since the data context's
first. That is the proof `finish_data` asks before it trusts RX DMA on an arm that keeps
listening (`restart_end`): every RX arm reuses the one buffer, so a MAC that is receiving
again, or a second SFD, means the next frame may already be in it. Any other RX DMA bytes
are marked unproven. The rule is the same for every writer: the ended snapshot of
`release_data`, of `reject_data` and of a retained reject, and the live part a capture in
settlement copies.

No other point drops a context. This table covers every assignment to `tx`, `data` and
`measurement` and every move to phase I in `portable_core.zig`, and a new one needs a row:

| Point | Drops | Snapshot |
| --- | --- | --- |
| `release_data`, including its call at the end of a retiring handoff | `data` | Ended RX |
| `publish_rx` | `data` | Ended RX |
| `reject_data`, retained reject under the observation probes | `data` | Ended RX |
| `finish_tx` | `tx`, then moves to I | Ended TX |
| `launch_stage`, with `ieee802154_enhanced` | Nothing: it assigns `tx` from the queued request, after its handoff has dropped any `data` | None |
| `finish_queued`, with `ieee802154_enhanced` | Nothing: a queued TX has no context | None |
| `finish_measurement`, both branches | `measurement`, then moves to I | Ended measurement |
| `arm_rx`, TX admission, measurement admission and the entropy arm | Nothing: they assign a context where none is live. `resume_rx` reaches `arm_rx` only without `data`, and admission requires no `tx` or `measurement`. | None |
| `resume_rx` moving to I, after a hold with no intent or with nothing to listen for | Nothing: it runs only without `data` | None |
| A park that retired, and `.deinit`, `.disable` and `.sleep` outside D, moving to I | Nothing of their own: their handoff, `finish_tx` and `finish_measurement` have already dropped the contexts | Through those |
| `.enable`, D to I | Nothing: no context is live in D | None |

At capture, each of the record's TX, RX and measurement parts holds the live context when
one exists, otherwise the ended snapshot of that kind, otherwise none. The part says which.
An ended TX or RX part carries its arm and its age at capture. An ended measurement part
carries its arm only: no sniffer match uses a measurement's time. The capture does not decide
whether an ended snapshot belongs to the fault: the reader compares the part's arm with the
record's `arm`.

A live part means that the reducer holds the operation, not that its start command reached
the radio. The executor drops the rest of a launch after a failed coexistence proof or a
clock fault, and the fault that follows, at `rearm_failed` or a clock site, finds the
operation live. The timed-launch call likewise leaves the TX live when a clock read fails,
before its TIMER0 start or after it. What the part says of the air comes from evidence, never from a queued
action: started, seen on air and attempts for TX, and SFD, owned, saved, END seen and END
complete for RX.

#### Timed operations

With `ieee802154_enhanced`, timed TX and receive windows ([ESP OpenThread](esp-openthread.md)
proposals 6 and 7) add no fault site. Each of their faults comes from a check that untimed
work shares:

| Phase | Faults | Record |
| --- | --- | --- |
| Q, a queued timed TX, over I, R, Rw, B or A | Any fault of the operation the MAC runs, or of the clock | The site and parts of that operation. The queued TX has started nothing and holds no `tx` context, so it has no TX part and no snapshot: `flags` names it. A TX part beside that flag is an earlier frame's, and its age says so. |
| Launch stage | The STOP of the owner it retires, and its settlement | The handoff's sites. The TX is still queued, so `flags` names it. An owned frame that the launch stage ends has an ended RX part without bytes, since no END was seen. |
| Launch stage, once the TX has left Q | `peer_slot_unavailable`; a failed seal whose engine stays selected, `security_engine_stuck`; `rearm_failed` in a pair image; a clock fault on `now1` or `now2` | The TX part names the TX it launches: live, or for the seal ended as `failed` |
| Timed C and T, armed | The sites of an untimed C and T | The live TX. `terminal_watchdog` compares the deadline counted from the launch tick. |
| Launch stopped by the skew check | The sites of the STOP it settles | An ended TX, `missed`, when the STOP is unverified |
| Rw, an open receive window | The sites of an ordinary R and A | The RX part's origin is window |

An end that is not a fault leaves no record: a tick already passed or refused on its margin,
a launch the skew check stops whose STOP is verified, a busy CCA, a refused seal, Sleep, a
park, a handover, and a window that ends or is cancelled. The TX teardown among them still
writes the ended TX snapshot, with the status the TX ended with.

### Contents

The record is an `extern struct` with a comptime size and offset assertion, written in one
piece. Enum values are stored as their `u8` codes, with zero for none where a field is
optional. The foreground decodes them.

| Offset | Field | Size | Contents |
| --- | --- | --- | --- |
| 0 | `now` | 8 | Reducer clock at capture, the public clock in µs. The sniffer match uses it with the channel and header. |
| 8 | `check_target` | 8 | The deadline the raising check compared against, by the rule below, or zero |
| 16 | `terminal_target` | 8 | TIMER1 compare target: the compare at settlement entry for a capture in settlement, otherwise the live one |
| 24 | `stop_target` | 8 | STOP part: the STOP wait target, by the rule below, or zero |
| 32 | `arm` | 4 | Arm ID at capture |
| 36 | `terminal_generation` | 4 | TIMER1 compare generation |
| 40 | `batch` | 4 | Fault batch number, incremented when a batch opens. A gap shows batches lost while the record was full. |
| 44 | `sample_age_us` | 4 | `now` minus the clock sample of the raw MAC words, saturated. All ones means no settled sample since Init. |
| 48 | `mac` | 16 | Raw MAC words of the last settled evidence: process status, raw event latches, RX status, TX status, in the order of the executor's `Diagnostics.mac_sample` |
| 64 | `tx` | 20 | TX part, below |
| 84 | `rx` | 20 | RX part, below |
| 104 | `measurement` | 8 | Measurement part, below |
| 112 | `routed` | 2 | Routed event bits of the last settled evidence (`Bits`, packed) |
| 114 | `flags` | 2 | In settlement, live evidence, checking retirement, retiring data held, retiring peer slot held, recovering, quarantined, timed TX queued |
| 116 | `site` | 1 | `FaultSite` |
| 117 | `reason` | 1 | `Radio.FaultReason` |
| 118 | `phase` | 1 | Phase at capture, before the fault moves it to D |
| 119 | `entry_phase` | 1 | Phase when the current settlement began; outside settlement, phase at dispatch entry, or at pair reset entry for a capture in the pair reset |
| 120 | `mode` | 1 | Settlement mode, or none outside settlement |
| 121 | `close` | 1 | Close kind, or none |
| 122 | `retiring` | 1 | Retiring STOP kind, or none |
| 123 | `origin` | 1 | What began the dispatch: IRQ, the call tag of a foreground dispatch, park, resume park, a clock observation, or service for a dispatch without a call. A capture in the executor's pair reset, which runs outside any dispatch, stores pair reset |
| 124 | `terminal_role` | 1 | TIMER1 role, or none, from the same compare as `terminal_target` |
| 125 | `continuation_role` | 1 | TIMER0 role, or none: at settlement entry for a capture in settlement, otherwise live |
| 126 | `check_role` | 1 | Role of `check_target`, or none |
| 127 | `rx_reason` | 1 | MAC RX abort reason of the last settled evidence |
| 128 | `tx_reason` | 1 | MAC TX abort reason of the last settled evidence |
| 129 | `tx_security_reason` | 1 | TX security abort reason in enhanced images, otherwise zero |
| 130 | `sample_kind` | 1 | The `Read` kind that took the raw words: service, decision, guard, ack or final |
| 131 | `stop_producer` | 1 | STOP part: the producer the STOP was issued for, or none |
| 132 | `stop_flags` | 1 | STOP part: issued, guarded, wait finished, inactive verified, command late, within cutoff |
| 133 | `channel` | 1 | Active channel at capture |
| 134 | `later` | 1 | Faults recorded after this one in the same batch, saturating |
| 135 | reserved | 1 | Zero |

| TX part offset | Field | Size | Contents |
| --- | --- | --- | --- |
| 0 | `arm` | 4 | The arm at teardown, or at capture when live. `arm` also advances for each RX arm during CSMA backoff (`arm_rx`), so this is the latest arm of the TX's exchange, not necessarily the arm its first attempt launched on. |
| 4 | `age_us` | 4 | `now` minus the teardown clock, saturated; zero when live |
| 8 | `context` | 1 | None, live or ended |
| 9 | `channel` | 1 | The TX's pinned launch channel |
| 10 | `phase` | 1 | Phase at teardown, or the phase at capture when live |
| 11 | `status` | 1 | `TxStatus` it finished with, or none when live |
| 12 | `attempts` | 1 | Attempts started |
| 13 | `flags` | 1 | Started, seen on air, ACK requested |
| 14 | `length` | 1 | The TX request's `len` |
| 15 | `header` | 3 | First three MPDU bytes, or fewer when `length` is shorter |
| 18 | reserved | 2 | Zero |

| RX part offset | Field | Size | Contents |
| --- | --- | --- | --- |
| 0 | `arm` | 4 | Arm of the data context |
| 4 | `age_us` | 4 | As for TX |
| 8 | `context` | 1 | None, live or ended |
| 9 | `channel` | 1 | The data context's channel |
| 10 | `phase` | 1 | As for TX |
| 11 | `origin` | 1 | Ordinary, response, backoff or window |
| 12 | `flags` | 1 | SFD seen, owned, saved, END seen, END complete (END with finished DMA), ACK pending: the frame-pending value the driver chose for the own ACK, replaced by the one the MAC sent once a legacy ACK has finished |
| 13 | `header_source` | 1 | None, saved frame, RX DMA after END (by the RX DMA rule), or RX DMA unproven |
| 14 | `length` | 1 | Length of the frame bytes, or zero when unknown |
| 15 | `header` | 3 | First three MPDU bytes from `header_source` |
| 18 | reserved | 2 | Zero |

| Measurement part offset | Field | Size | Contents |
| --- | --- | --- | --- |
| 0 | `arm` | 4 | Arm of the measurement |
| 4 | `context` | 1 | None, live or ended |
| 5 | `channel` | 1 | Measured channel |
| 6 | `operation` | 1 | Measurement operation |
| 7 | reserved | 1 | Zero |

A live data context takes its header from RX DMA, marked by the RX DMA rule above. Without
that proof the bytes can be partial, or belong to an earlier or a later frame, since every
RX arm reuses that buffer. A capture in settlement takes the proof from the settlement's
evidence; any other capture has none. The header keeps three raw bytes, not a decoded
sequence number. The foreground prints them raw and decodes them by the rule in the spec
table below.

`check_target` and `check_role` follow the deadline each check compared against:

| Site | `check_target` | `check_role` |
| --- | --- | --- |
| `terminal_watchdog` | The TIMER1 compare the settlement saw at its entry | That compare's role |
| `ack_drain` | The park cutoff that came before the own-ACK deadline | `own_ack` |
| `stop_budget` | The end of the synchronous STOP budget, or an earlier park cutoff | `stop` |
| `stop_unverified`, `successor_during_ack_retirement` | The STOP part's target when the STOP settled as uncertain, otherwise the TIMER1 compare at settlement entry | `stop`, or that compare's role |
| Every other site | Zero | None |

The STOP part has its own target, because the TIMER1 compare does not hold it in two cases.
An own-ACK STOP issued late is judged against the terminal sample plus the ACK STOP budget
less its IRQ-entry part, and a guarded park STOP arms no TIMER1 STOP and waits for the
target `park_rx_stop` returns. The target follows this rule:

| STOP outcome | `stop_target` |
| --- | --- |
| Command late | Terminal sample + (`ack_stop_budget_us` − `ack_stop_irq_entry_budget_us`) |
| Not verified | The wait target: `park_rx_stop`'s target for a guarded STOP, otherwise the TIMER1 STOP compare |
| Otherwise | The STOP budget target |

### Capture point and writer

The record has one writer: `State.capture_fault`. It is called as the first statement of
`State.record_fault` and of the direct `queue.record_fault` paths: unverified reset, clock
publication in D and the security engine in D. It runs in the reducer under the executor
mask, in the ISR or in masked foreground dispatch, and lives in IRAM with the rest of the
reducer. The one capture outside a dispatch is the unverified reset of the executor's pair
reset, at startup and at a peer park's restore: `State.begin_pair_reset` sets the dispatch
context for it, so it names the pair reset and the phase at its entry, not the last dispatch. It never logs, allocates, reads MMIO or waits.

The capture comes before `record_fault`'s own teardown and before the move to D. The MAC
latches are acknowledged by `.clear` before the fault actions run, and `.reset` clears the
MAC, so the raw words come from the read the reducer settled. The reducer writes every
input the capture reads, all in the opt-in storage, under the same mask:

| Input | Written | Cleared or replaced |
| --- | --- | --- |
| Ended TX, RX and measurement snapshots | At teardown, as above | Replaced by the next teardown of that kind; Init |
| Dispatch context: origin, entry phase | Each dispatch's entry, beside `begin_dispatch`, and the pair reset's entry, in `begin_pair_reset` | The next dispatch or pair reset |
| Settlement context: entry phase, mode, close, the TIMER1 compare and the TIMER0 role at entry, the in-settlement flag | Settlement entry | In-settlement flag cleared at settlement exit; the rest at the next settlement |
| Last read: raw MAC words and `Read` kind | Each executor `read` but the startup read, through `State.note_raw_read`, under the reducer's mask | The next read |
| Last settled sample: raw MAC words, their clock sample and `Read` kind, routed bits, RX and TX abort reasons, TX security reason | Settlement entry: the words and kind from the last read, the rest from the evidence | The next settlement |
| STOP part | Handoff: producer, issued and guarded at the STOP issue; target and outcome flags when the wait finishes, before the final settlement | Cleared at each dispatch's and pair reset's entry, at handoff entry and on every handoff return |

Clearing the STOP part at dispatch and handoff entry means a capture copies only a STOP that
this handoff issued. At `ack_drain`, at `stop_budget` and at the `terminal_watchdog` of a
settlement inside a handoff, which raise before this handoff's STOP, the part reads none and
`check_target` carries the deadline. A fault the handoff raises has copied the part before the
handoff returns, and the return clears it. At a site outside handoff, such as the
`terminal_watchdog` of an interrupt's settlement, or one after a handoff in the same dispatch, such
as `isolation_unverified` after Close or `peer_slot_unavailable` after TX admission, the part reads
none.

A retirement never outlives its dispatch. A handoff issues at most
one STOP and settles it before it returns. An unguarded STOP is settled through `wait_stop`
and the final snapshot. A park guards the STOP of a live RX arm only, and issues it only when
`park_rx_stop` returns a wait target: it writes the command only then. A producer that is
already retiring gets an unguarded STOP. A handoff that returns busy either issued no STOP,
or settled and retired it:

| Busy return | STOP |
| --- | --- |
| `park_rx_stop` deferred: the RX state past SFD search, TX processing, an RX SFD, RX END or own-ACK latch, its commitment cutoff passed, or a bench-injected coexistence break | Not issued |
| A park whose synchronous STOP budget had run out | Not issued |
| A quiet close whose guard read saw a live exchange, with no producer retiring | Not issued |
| A quiet close in A | Not issued |
| A park whose guard read saw a live exchange outside A | Not issued |
| A quiet close whose guard read saw a live exchange while a producer was retiring | Issued, settled and retired before the return |

The next handoff, in the same park or a later dispatch, starts again from `retiring`
or the active producer and issues its own STOP. A park that ends busy with a producer still
retiring runs that handoff itself, outside its cutoff, before it returns
([park settlement](esp-ieee802154-coex.md#shared-reset-transaction)). The STOP part, cleared at that handoff's
entry, therefore holds the STOP of the handoff that faults. The STOP that a timed launch's
skew check issues inside its call is not in the part: the handoff that settles that launch
issues STOP again, and the part holds that one.

The raw sample is the last *settled* one. A read that no settlement consumes, such as a
guard read that ends in busy, is not copied. The startup read takes no raw words, so a
`startup_check` record carries the sample of the settlement before it, which
`sample_age_us` dates. `wait_stop` and the executor's reset read registers but produce no
evidence, so they never supply the sample. Every settlement follows the read that produced
its evidence, with no other read between them, so the last read's words are the settled
evidence's. The executor notes them in the opt-in storage, not on `Evidence`, so an opt-out
image's `read` and `Evidence` carry nothing of the record.

`fault` takes the site as an argument, `SiteArg`: `FaultSite` in an opt-in image and `void`
otherwise, so an opt-out image passes nothing.

`capture_fault` follows the batch rule:

| Batch open | Record | Effect |
| --- | --- | --- |
| No | Empty | Open a batch: the batch counter increments. Capture, and mark the record as holding the open batch. |
| No | Full | Open a batch: the batch counter increments. Count a lost batch. The record keeps the earlier batch. |
| Yes | Holds this batch | `later` increments |
| Yes | Holds an earlier batch | Nothing |

### Record tables

The record adds no radio phase. Its own states change only on a fault, on poll of `.fault`, on
Enable, on `take` and on Init.

| Record state | Hardware doing | Entered by | Left by (event or call) | Owner of the transition |
| --- | --- | --- | --- | --- |
| Empty | Any radio phase | Init, `take` | A capture that opens a batch | Resolve fills, FG empties |
| Full | Isolated and reset in D when entered; any phase after Enable | A capture with the record empty | `take` | FG `take` only |

| Field | Written by | Read by | Guard |
| --- | --- | --- | --- |
| Record and its full flag | Resolve `capture_fault` fills; FG `take` empties | FG `take`, `coex_diagnostics` | Executor mask in Resolve; critical section in FG |
| Batch counter, open flag, lost count | Resolve on a capture; masked dispatch on poll of `.fault` and on Enable; FG `take` closes the open flag and zeroes the lost count | FG `take` | Mask in Resolve and dispatch; critical section in FG |
| Ended snapshots, dispatch and settlement context, last settled sample | Resolve, and masked FG dispatch | Resolve capture | Mask |
| STOP part | Resolve or masked FG handoff | Resolve capture | Mask |

| Event | I to M | D | Cleared |
| --- | --- | --- | --- |
| Fault, no batch open | Opens a batch; capture if empty, else count a lost batch | The same: a recovery fault after poll or `take` closed the batch, such as an unverified reset or a clock publication, opens a new batch | Batch open flag, by poll of `.fault`, Enable or `take` |
| Fault, batch open | Impossible: only Enable leaves D, and it closes the batch | `later` +1 if the record holds this batch, else nothing | As above |
| Unverified reset | Impossible: reset runs in D | As a fault, with `reset_unverified` | As above |
| Poll consumes `.fault` | Closes the batch | Closes the batch | The open flag; the record stays |
| Enable, D to I | n/a | Closes the batch before it acquires the interrupt route, so a fault from the acquisition on opens a new one. A fault while a pair image prepares the MAC comes before that and joins a batch still open. | The open flag; the record stays |
| `take` | Returns and empties the record; closes an open batch | Returns and empties the record; closes an open batch, so a later fault of the same recovery opens a new batch and is captured, not dropped | The record, its full flag, the lost count and the open flag |
| Init | n/a | Re-creates the state: record empty, no batch open, counters zero | Everything |

| Call | D | I to M |
| --- | --- | --- |
| `poll`, `fault_pending` | Same results as without the record; poll of `.fault` closes the batch | Same results as without the record; poll of `.fault` closes the batch |
| `enable` | Same result as without the record; closes the batch | Same result as without the record |
| `fault_record.take` | Run masked observation without settlement | Run masked observation without settlement |
| `coex_diagnostics` | Reads the record without taking it | Reads the record without taking it |

### Hand-off

`Radio.fault_record.take()` runs in the foreground under the critical section, like
`probe_diagnostics`. It returns the record, if any, and the lost-batch count since the last
take, and it empties both. It also closes an open batch, as poll does, so a fault after the
take opens a new batch. It exists only in opt-in images and dispatches nothing.

Poll and `fault_pending` return the same with and without the record. Poll returns
`.fault{reason,count}` and clears the sticky fault. The record survives poll and keeps the
oldest batch until it is taken. An adapter takes the record after it polls the `.fault`
event and before it enables again. If an adapter enables first, the next fault opens a new
batch. That batch is counted as lost while the record still holds the earlier one.

The record is the driver's only capture path for faults. The coexistence bench's
`coex_diagnostics` reads it without taking it, so the record keeps the first fault of the run,
and fills `Diagnostics` from it and from the bench's own samples:

| `Diagnostics` field | Source | Holds |
| --- | --- | --- |
| `fault_record`, `fault_record_lost` | The record and its lost count | The first fault of the run, from any site |
| `timeout` | `Timeout.of_record` | The first fault when its reason is `radio_timeout`, otherwise empty: the site, the arm, the clock, `check_role` and `check_target`, with the settlement entry phase for `stop_unverified` and `successor_during_ack_retirement` and the phase at capture for every other site. A `radio_timeout` after a first fault of another reason does not appear here: `later`, the lost count and the sticky count show that more followed. `ambiguous_rx_dma` and `successor_during_ack` compare no deadline, so their role is none and their target zero; the record's `terminal_role` and `terminal_target` hold the TIMER1 compare. |
| `stop_timeout` | `StopTimeout.of_record` | The first fault's STOP part when that STOP failed: not verified, command late, or past the cutoff. Otherwise empty. |
| `fault_abort` | The executor's `note_settlement_fault` | The coexistence ACK abort delta of the run's first settlement that ended with a fault. It comes from an executor counter the reducer does not see, so the record cannot hold it. |
| `mac_sample` | The executor's `read` | The last read of any kind but startup. The record holds a different sample, the last one the reducer settled. `first_peer_expiry`, `timeout_hardware` and the bench's fault-isolation line use the last read. |
| `timeout_hardware` | The executor's reset, the first time it finds a full record | DMA addresses and APM state, which the record does not hold |
| `park_timeout` (`park_cutoff`), `first_peer_expiry` | `lifecycle_state().timeout`, or `unowned_park_timeout` for a park with no radio owner; the executor's `note_peer_expiry` | Events that are not faults |

### Second fault before the drain

Count only. A later fault of a batch happens in D, after the first fault and before poll, Enable or `take`:
a deferred fault settling evidence the first fault already isolated, an unverified reset, a
clock publication or a security-engine readback. The first fault has already torn down the
operation and stopped both timers, so a later fault has no operation, frame or deadline of
its own. The first fault's record answers which check failed and which frame was on air,
and `later` and the sticky count show that more followed. A fault after Enable is a new
batch, not a later fault, and the record's batch number shows it.

A ring of records would multiply the DRAM and the capture copies without a question it
answers. A batch that opens before the take is counted as lost and keeps the earlier
record, so a burst still yields its first cause.

### Cost and opt-in

The record is off by default, so an image without it carries none of its bytes or ISR cost.
Root decl `esp_ieee802154_fault_record` enables it, and the coexistence bench root
decl implies it. The ESP Zigbee examples and API self-tests declare it (Consumer
trace). In the C6 Wi-Fi, BLE and 802.15.4 self-test
(`selftest_coex_wifi_ble_ieee802154`) the record's IRAM, RAM-placed constants (the
coexistence layout places all `.rodata` in RAM) and `.data` would leave the HP image short
of the 12 KiB it must keep for the boot stack, and the energy scans' code in IRAM takes more.
That image's shared radio heap is 5 KiB smaller to keep that room, in both its ReleaseSmall
build and its Debug link check. The self-test prints the heap's high-water mark, so each bench
run shows how much room the heap has left.

Opt-in storage holds the record, its full flag, the batch counter, open flag and lost count,
the ended snapshots, the dispatch and settlement context, the last settled sample and the STOP
part. It is one type, selected whole for the `lifecycle` field: an opt-out image selects
`PlainLifecycle` (`Lifecycle` or `ExtendedLifecycle`), and an opt-in image selects
`RecordedLifecycle`, which holds that same type beside the storage. Code reaches the extension
through `extension()` and the base through `lifecycle_state()`. Code that writes the storage
reaches it through `faults()`; readers that hold a `*const State` use `self.lifecycle.record`.
Appending `void` fields to `State` or `ExtendedLifecycle` would perturb Zig's auto layout of
their other fields. Function arguments that are `void` in an opt-out image, such as the site
arguments, change no layout.

| Quantity | Value | Source | Used in |
| --- | --- | --- | --- |
| Opt-out image change | None. An image that declares neither root decl is the image it would be without the record. | The per-class checks under Image identity | The opt-in decision |
| DRAM, opt-in | The record plus the opt-in storage, with alignment | Section sizes of an opt-in and an opt-out build of the same example | The opt-in decision |
| IRAM, opt-in | The capture, the teardown snapshots and the settlement copy | Same section comparison | The opt-in decision |
| Settlement copy and teardown snapshot, opt-in | Bound: with the rest of the own-ACK path, the work between the terminal sample and the STOP command must stay within `ack_stop_budget_us` − `ack_stop_irq_entry_budget_us` (192 µs − 64 µs). | C6 MPCCR cycle counter around settlement entry and around each teardown snapshot, in an opt-in build | `command_late` in handoff |
| Dispatch entry, raw-word copy, settlement copy and teardown snapshots on the timed paths, opt-in with `ieee802154_enhanced` | On a C6 at 80 MHz they leave the window service and the close service less than the margin that the timed budgets ask for, so such an image offers no timed operation ([ESP OpenThread](esp-openthread.md) proposal 6, "Qualified CPU clock and build") | The timed-launch self-test's budgets, in an opt-in build | The stage, preparation, window service and close budgets of [ESP OpenThread](esp-openthread.md) table 5 |
| Capture, once per batch | No bound | C6 MPCCR around `capture_fault` on the bench, in an opt-in build | Nothing: `record_fault` isolates and resets the radio, so no on-air deadline follows the capture |

Root decl `esp_ieee802154_fault_record_cost`, set to true in an opt-in image, adds one counter
per measured span: the settlement copy, each teardown snapshot and the capture. Each counter
keeps its count, its longest span and a saturating sum, in MPCCR cycles, and
`Radio.fault_record.cost` reads them under the critical section. The counters read MPCCR and
never configure the counter, so the image enables cycle counting itself in MPCER and MPCMR.
The coexistence benches set the root decl with `-Dcoex_fault_record_cost`, enable counting
in MPCER and MPCMR at start and print the
counters as a `COEX fault_record_cost` line at the end of the run. A passing run also prints
the record the driver holds as a `COEX fault_record held …` line, or `held=none`. An image
without the root decl has no counters and no counter reads.

A bench run that recovers from no fault holds no record, so its raw words go unchecked. The
coexistence pair self-tests take `-Dcoex_fault_record_inject`, which sets root decl
`esp_ieee802154_fault_record_inject`; every other coexistence image ignores the option. After
the scored traffic the image sends one frame while
the executor keeps TX_DONE and TX_ABORT out of EVENT_EN, and `read` acknowledges them unseen
after it notes the raw words. Only the TX terminal watchdog or a park can end that TX. The
watchdog faults the radio at `terminal_watchdog` with the TX live, and the image enables again
before it retires. A park ends the TX as aborted, and the image's
`injected_terminal_watchdog` check then reports FAIL. A cost or injection image prints the record it holds, or `held=none`, in every
attempt.

The per-frame cost is measured on the bench before any fault hunt relies on the record. An
opt-in image whose settlement copy and teardown snapshots push the own-ACK STOP past its
budget raises `command_late` itself. That STOP settles as uncertain and ends in
`radio_timeout`, so the record would then report a fault that the record caused.
The coexistence benches print the longest time from the terminal sample to that STOP as a
`COEX own_ack_stop` line, and `-Dcoex_fault_record=false` builds them without the record.

#### Image identity

A change to the record leaves every opt-out image identical. Each image class has its own
check of a revision, `<tip>`, against the one before it, `<base>`:

| Class | Images | Mechanism | Identical means |
| --- | --- | --- | --- |
| Standalone portable 802.15.4 | Every installed image of an example marked `portable_ieee802154` in `examples/espressif/esp/build.zig`, on each target it builds for, and the HP images of `selftest_lp_ieee802154` and `selftest_lp_ieee802154_pmu` | `zig build test-standalone-154-identity -Dstandalone_identity_base=<base>` in `examples/espressif/esp` | The ELF's loadable segments match: addresses, sizes, flags, alignment and bytes. The flash image matches except the embedded ELF SHA-256 and the checksum and footer digest derived from it, which the script first verifies against each side's ELF. |
| Legacy 802.15.4 | Every installed image of an example marked `legacy_ieee802154` | The same step | As above |
| Enhanced and entropy portable | The installed examples among them, the timed-launch self-tests, are in the first row. The `test-portable-step2` probes `portable-c6-enhanced-probe`, `portable-h2-enhanced-probe` and `portable-h2-entropy-probe` | The same step, as ELF-only images (below) | The ELF's loadable segments match |
| Coexistence without the bench root decl | The `test-coex-ieee802154` link probes `coex-wifi-rtos-slot28`, `coex-ble-unobserved`, `coex-triple-unobserved`, `coex-wifi-enhanced` and `coex-ble-enhanced`. They stand for the class: its installed examples, `selftest_ieee802154_timed_measure_ble` and `selftest_ieee802154_timed_measure_wifi`, have no check of their own | The same step, as ELF-only images (below) | The ELF's loadable segments match |
| Coexistence with the bench root decl | Every installed `selftest_coex_*_ieee802154` and `bench_coex_*` image, and `selftest_ieee802154_timed_rxafter_wifi`. With them go `selftest_ieee802154_timed_ack_ble` and `selftest_ieee802154_timed_ack_wifi`, whose roots declare the record itself | None: the bench root decl opts them in, so a change to the record changes them. Their evidence is a ReleaseSmall build of each, the section-size comparison the table above names, and the host tests. | Not applicable |
| Zigbee radio examples | Every installed `zigbee_coordinator` and `zigbee_end_device` image, and the `zigbee_api_selftest_coordinator` and `zigbee_api_selftest_sleepy` images | None: they declare the root decl, so a change to the record changes them. Their evidence is a ReleaseSmall build of each and the examples' host test of the poll hand-off. | Not applicable |
| Every other image | Every image of `examples/nordic/nrf5x` and `examples/espressif/esp` outside the rows above, the ESP Wi-Fi, BLE and Wi-Fi with BLE images among them, which import `ieee802154_coex.zig` through `hal/radio.zig` | `IMAGE_COMPARE_RADIO=1 scripts/image_compare.sh <base> <tip>`. It also compares the classes above by whole flash image, so the run exits non-zero when one of those differs. Each image of this class must read `MATCH`. | The stripped ELF and every flash image match whole |

`scripts/image_compare.sh` is not the check for the portable images. By default it skips
every image on its exclusion list, and each entry names its own reason. The list holds the
portable 802.15.4 self-tests and bench images, the coexistence self-tests and benches, the
SFD-latency USJ and LP images, and many images outside 802.15.4: Wi-Fi, BLE, ESP-NOW,
Zigbee, the crypto self-tests and the nRF radio images. With `IMAGE_COMPARE_RADIO=1` it
compares every image it skips, but it compares each flash image whole. The entry for the
SFD-latency USJ and LP images gives the reason that rules out a whole-image check: the
portable build copies the whole HAL tree into a content-addressed path that the ELF's DWARF
records, so the image changes with any HAL source. The ESP flash image embeds the SHA-256
of the unstripped ELF, so its whole-file hash changes with the DWARF, even when no flashed
byte does.
`check_standalone_154_identity.py` does not depend on that path: it builds both revisions
at one scratch path, compares only loadable segments, and verifies the embedded ELF digest
against each side's own ELF before it clears it.

The step also covers images that have no flash image. The examples' `identity-elf-probes` step
installs the ELFs of the `test-portable-step2` and `test-coex-ieee802154` probes above. The
script builds that step in both revisions and compares the loadable segments, as it does for
every other ELF. An ELF-only image the base does not build is reported and skipped, as
`image_compare.sh` does for a radio image only the tip builds under `IMAGE_COMPARE_RADIO=1`.
One the tip does not build fails the step.

### Consumer trace

`fault_record` belongs to the concrete ESP portable `Radio`, like `probe_diagnostics`. No
base-interface type carries it, so the code that owns the concrete radio takes and logs the
record, not a type-erased adapter.

| Consumer | Uses | With the record |
| --- | --- | --- |
| Zigbee adapter, `modules/zigbee/src/radio.zig` | Polls `.fault`, adds the count and logs a `Zigbee radio fault kind=… count=…` line when a kind's count changes, recovers by Enable; `fault_pending` in its staging and readiness checks | The adapter holds only the type-erased `Radio`. The ESP Zigbee examples (`zigbee_node_example.zig`) and API self-tests (`zigbee_api_selftest_board.zig`), which own the concrete radio, opt in and, through `zigbee_fault_log.zig`, hand the adapter an interface whose `poll` takes the record after it dequeues a `.fault` and before it returns it. Poll has closed the batch by then, and the adapter enables only after poll returns. They log the decoded record, as `Zigbee radio fault_record lost=… <record>` or `held=none lost=…`, just before the adapter's fault line. Every other entry of the interface is the driver's own. |
| OpenThread adapter, `modules/openthread/src/radio.zig` | Polls `.fault`, adds the count, recovers by Enable; `fault_pending` in staged TX refusal | The adapter holds only the type-erased `Radio`. An opt-in Thread application, which owns the concrete radio, takes the record after the adapter's fault count rises, which is after the adapter's Enable, and logs it decoded, as the Zigbee examples do. A batch that opens before the take counts as lost and leaves the earlier record, so the first cause still arrives. An ESP image with the record offers no timed operation, and the adapter's `init` refuses such a radio, so an ESP Thread application runs without the record. |
| `drivers/src/ieee802154/Sniffer.zig` | Counts faults | Does not read the record |
| Base blocking wrappers | `fault_pending`, poll with `.preserve_fault` | Do not read the record. A fault after their caller's Enable opens a new batch, as above. |
| C6 coexistence bench (`coex_ieee802154.zig`) | `coex_diagnostics`, as under Hand-off | Prints the decoded record with the lost count and the abort delta. `fault_abort` belongs to the run's first settlement fault, so the line prints the delta only when the record holds a settlement fault (`in_settlement`), through `Record.settlement_abort_delta`; a first fault raised outside settlement prints none. |
| Bench executor (`portable_mac.zig`) | `fault_record_full` in its reset | Supplies `fault_abort`, `mac_sample`, `timeout_hardware` and `first_peer_expiry` |
| Every executor | `State.note_raw_read` | In an opt-in image, `read` notes the raw words and their kind |
| Other ESP portable examples and self-tests | Poll faults | None, unless they opt in |
| nRF52840 driver | Its own sticky fault | None |

### Spec rules

| Clause | Rule | Host test |
| --- | --- | --- |
| IEEE Std 802.15.4-2020 §7.2.2, Frame Control field | The header decode reads the frame version from frame control bits 12–13. Versions 0 and 1 always carry a sequence number, whatever bit 8 holds. Version 2 carries one unless sequence number suppression (bit 8) is set. Version 3 is reserved and decodes to no sequence number. The rule applies to frame types 0–4 (frame control bits 0–2). Frame types 5–7, multipurpose, fragment and extended (§7.3), lay out frame control differently: they decode to the first two bytes as frame control and no sequence number. A header shorter than three bytes decodes to frame control only, or nothing. The record's line prints the raw header bytes beside the decode. | `fault_record/header_decode`, `fault_record/format prints the raw header bytes` |

The record adds no other timing or protocol rule.

### Tests

The site, batch and trace tests are in `portable_fault_record_tests.zig` and the format tests in
`portable_fault_record.zig`. Their names below omit the `fault_record/` prefix.

| Invariant | Host test |
| --- | --- |
| Each site stamps its own site and reason | One test named after each site; the two clock sites share `clock sites by where the fault is published`. `enhanced_ack_build` has none: building the enhanced ACK fails only for a header that the frame decode already refuses as not ACK-eligible or not correlatable, so no received frame reaches the site. |
| While nothing takes the record, a pending sticky fault implies a full record. The step that fills the record gives it the sticky fault's reason, or the reason of the `.fault` that the same step's poll returned | `Scenario.compare_record` in `portable_matrix.zig`, after every step of the fault matrix |
| A TX whose launch never reached the radio keeps its own header, not the frame an earlier TX left in `tx_dma` | `a refused launch keeps the header from the staging buffer`, and the `a launch dropped …` tests for a failed coexistence proof and a clock fault |
| A path that tears its operation down before the fault records that operation's part, context, arm, channel and header and, for TX, attempts | The tests of the sites in the operation context table |
| The raw words are the faulting settlement's | `raw words are the faulting settlement's, not the reset's`, `the record's raw words are the ones the settled read noted` |
| A pair reset names itself | `a pair reset outside a dispatch names itself, not the last dispatch`, `a parked pair reset names itself, not the park` |
| The STOP part belongs to the handoff that faults, or is none | The `STOP part is none …` tests |
| `stop_target`, `check_target` and `check_role` follow the deadline rules | `STOP part carries the late-command target`, `STOP part carries the park wait target`, and the tests of each site that has a deadline |
| The record keeps the oldest batch, and the batch number and lost count show the others | `keep-oldest: a batch before take counts as lost`, `a later fault of the batch increments later only` |
| `take` and Enable close the batch, and Init empties everything | `take before poll closes the batch, so a later fault opens a new one`, `enable before poll opens a new batch that poll reports with the first`, `init empties the record and the counters` |
| A clock fault names where it is published, not where it latched | `clock sites by where the fault is published` |
| Poll and `fault_pending` do not depend on the record | `poll and fault_pending results do not depend on the record`, in the host configurations with and without the opt-in |
| An ended RX part has bytes only from a saved frame, or from RX DMA after END with finished DMA | The `ended RX: …` tests, `a retained reject followed by a fault keeps the header from RX DMA` |
| The RX DMA rule marks bytes the next frame may have overwritten as unproven | The `RX DMA after END is unproven …` tests, `ambiguous_rx_dma` |
| The sender and receiver paths of a `radio_timeout` name their site, operation and STOP | `sender trace: ACK seen and ACK expiry under verified and unverified STOP`, `sender trace: C and T terminal watchdog without TX_END`, `receiver trace: SFD without END, END without own ACK, then a successor` |
| The bench's `timeout` and `stop_timeout` follow the Hand-off table | `the bench's timeout and STOP lines come from the record` |
| Each measured span has its own counter | `the cost counters measure each span of the cost table` |
| The abort delta appears only beside a settlement fault, and unknown codes print as such | `abort delta only beside a settlement fault`, `format decodes codes and marks unknown ones` |
| A fault while a timed TX is queued marks it and claims no TX context for it | `a fault in Q marks the queued TX and claims no TX context for it`, `a clock fault in Q is published with the queued TX marked`, `launch stage: an unverified STOP of the RX owner keeps the TX queued` |
| A fault of the launch stage, of an armed timed C or T and of a stopped launch names its site and the TX | The `launch stage: …` tests, `terminal_watchdog of a timed C and T compares the deadline counted from the tick`, `a fault in a timed TX's settlement names its site as in an untimed TX`, `an unverified STOP of a skew-stopped launch keeps the TX that ended missed` |
| A receive window's arm names itself | `a receive window's arm and its call name themselves` |
| A timed operation that ends or is refused without a fault leaves no record | `a timed operation that ends or is refused without a fault leaves no record`, and `Scenario.compare_record` after every step of the timed matrix |
| The Zigbee images take the record before poll hands `.fault` over | `a polled fault runs the report before poll returns it, and nothing else changes` in `zigbee_fault_log.zig`, run by the examples' tests |

### Prior art

- ESP-IDF v6.1.1 has `CONFIG_IEEE802154_RECORD` with `_EVENT`, `_STATE`, `_CMD`, `_ABORT`
  and `_TXRX_FRAME` (`components/ieee802154/Kconfig`, `driver/esp_ieee802154_debug.c`,
  `private_include/esp_ieee802154_util.h`). All are off by default, and the assert option
  selects the record. Each enabled kind keeps a fixed-size ring, written on every event, state
  change, command, abort or frame, with a timestamp. State and command entries keep the
  source line, and frame entries keep the whole frame. `ieee802154_assert` prints the rings
  and then asserts, so the process stops. This design differs where the driver differs: it
  recovers and keeps running, so a ring would need freezing at the first fault to keep its
  cause, and it would cost a write on every event in the ISR. The record writes once per
  operation teardown and settlement, and copies once per batch. It names sites with stable
  identifiers, not source lines, and it never logs in the ISR. It keeps the meaning of IDF's
  per-entry state, abort reason and timestamp, and keeps only the header, not the frame.
- The nRF52840 driver keeps first reason and count, with no site
  ([sticky fault](ieee802154.md)). This record adds site and context only on ESP, behind an
  opt-in, without changing the shared interface.
- The C6 LP companion `FaultRecord` in `lp_companion_abi.zig` is a fixed `extern struct` with
  comptime layout assertions and a single committed record. This record copies that shape.
  It needs no capturing state, since one masked writer commits it whole.
- `Radio.probe_diagnostics` is the root-decl opt-in with a foreground getter under the
  critical section. `fault_record` follows it.
- `ExtendedLifecycle` selects its whole extension at comptime so opt-out images keep their
  layout. The opt-in storage is selected the same way.
- The coexistence `Diagnostics` keep first-only samples under the bench opt-in. The record
  follows that rule for every fault site, and fills their `timeout` and `stop_timeout`.
- The executor's instrumented bench trace records every sample in test images. The record
  keeps one, so it can stay in a deployed image.

## Prior art

`dev.c` below means ESP-IDF v6.1.1 vendor `components/ieee802154/driver/esp_ieee802154_dev.c`.
Use the v5.5.1 equivalents to verify the actual blob ABI on C6.

- **Buffer pressure.** IDF `set_next_rx_buffer` installs the stub with no auto-ACK change.
  `enable_rx` issues RX_START. `isr_handle_rx_done` takes the legacy auto-ACK path when enabled,
  including for the stub index. `isr_handle_ack_tx_done` reaches `ieee802154_receive_done`, which
  silently suppresses the stub delivery. The vendor code thus permits on-air legacy auto-ACK
  followed by a discard, for an otherwise eligible frame. The enhanced branch also lacks a
  stub guard. Our DMA-plus-result reservation prevents either case. Nordic
  `nrf_802154_core.c:rx_init_free_buffer_find_and_update` also reports buffer exhaustion before
  owning a frame. Stopping packet RX during starvation avoids relying on an ESP equivalent
  of nRF's buffer-less front end.
- **Stop and admission.** Use IDF RX status, STOP, rearm and CCA→TX sequencing as above.
  IDF `ieee802154_transmit` excludes current RX and both ACK TX states. The timed RX
  path uses `ieee802154_finish_receive_at` to let an on-air frame finish at expiry.
  The nRF driver gates admission with ADDRESS/DISABLED and uses PPI for its ACK.
- **Settings publication.** IDF `esp_ieee802154_pib.c:ieee802154_pib_is_pending` and
  `ieee802154_pib_update` separate pending values from hardware. In `dev.c`,
  `ieee802154_receive` keeps an unchanged live arm and `rx_init` stops before applying
  pending values. Use that split with the portable [settings publication
  pattern](ieee802154.md#4-entry-points--phases) in `Radio.publish_rx_settings`.
- **Listening CSMA.** IDF submits a single CCA→TX. Use its chained assessment on every attempt.
  Follow Nordic `mac_features/nrf_802154_csma_ca.c:random_backoff_start` and its busy path for
  listening backoff and NB/BE. ESP observes slot ownership at service because it lacks ADDRESS capture.
- **ACKs.** Use IDF turnaround, legacy Pending override and v2 generation notification.
  The source-match hook uses positive matching rather than IDF's inverse Zigbee mode. MAC ACK
  timeout governs RX eligibility. TIMER1 bounds waits for missing terminals.
- **Filtering and measurements.** Use the IDF single-PAN hardware filter and PAN coordinator bit,
  and on the H2 a filter bit that IDF leaves clear.
  nRF filters in software and retains FCS. The portable scan selects `IEEE802154_ED_SAMPLE_MAX`
  rather than IDF's default average, and runs as short detections where IDF programs one for the
  whole duration ([pieces](#energy-scans-in-pieces)). IDF timed operations use TIMER0/TIMER1 ETM launches.

- **Power and sampling.** IDF `ieee802154_sleep` drops the PHY reference. Hold the exclusive
  RF/PHY lease through portable Sleep so first use and retries need no ISR-time PHY start;
  release on Disable. Use the vendor settled-RSSI source `ieee802154_get_recent_rssi`
  (`bt_bb_get_cur_rx_info`) once readiness and variant calibration have been validated.

### PHY tracking and teardown

For standalone 802.15.4, the RF lease runs the default BT/802.15.4 tracking group through
`phy_param_track_tot(false, true)`. ESP-IDF v6.1.1
`esp_phy/src/phy_common.c:phy_track_pll_internal` uses this call for
temperature-driven RFPLL and TX power correction. The tracker checks for
an overdue refresh on Enable and runs every 1000 ms while RF is held,
including portable Sleep. The period comes from `ESP_PHY_PLL_TRACK_PERIOD_MS`
in `esp_phy/Kconfig`. Use scheduler tasks on both chips because the vendor
tracking call performs temperature sampling and RF adjustments in task
context. Portable images reserve a scheduler priority above every
application priority, including when `priority_bits = 1`. Mutex inheritance
can temporarily lend that priority to the task holding the PHY lock.
The H2 portable image-boot configuration adds the scheduler's private vector
through the shared CPU source.

In a [C6 portable coexistence image](esp-ieee802154-coex.md#invariants), the first common
reference starts the worker at the same reserved priority and allocates the
disarmed timer. The first active PHY modem arms tracking. The worker passes
the live Wi-Fi flag and the live BT/802.15.4 group to `phy_param_track_tot`.
Portable Enable adds its flag. Disable clears only its flag after verified
retirement, and only the last active modem disarms tracking and closes RF.
Portable Deinit releases its common reference. Only final common release joins
the worker and frees its nodes.

The portable scheduler interrupt, its queue operations and its constants
are RAM-resident. A tick still accounts for time and wakes expired tasks
while flash is unavailable. Dispatch waits until the cache is accessible,
so the interrupted cache owner can restore it before a task resumes.
A cache-off foreground owner must restore access before blocking.
Cache checks use the instruction, data, bypass and freeze controls in
ESP-IDF v6.1.1 `soc/{esp32c6,esp32h2}/register/soc/extmem_reg.h`.
The rev0 ROM implementations of `Cache_Disable_ICache` and
`Cache_Suspend_ICache` set both `CACHE_L1_CACHE_SHUT_BUS` bits.

| Phase | Standalone C6 | Standalone H2 |
| --- | --- | --- |
| Init, RF off | The common radio allocates a disarmed PHY timer. | Allocate the disarmed tracking task from the caller's allocator. The portable HAL initializes the scheduler on CPU slot 31 with SYSTIMER alarm 0 and CPU software source 0. These are reserved by this image target. |
| Enable, first RF lease | Calibrate or wake under the existing PHY mutex, then start the common timer. The portable timer worker preempts the foreground. | Give modem master M4 DMA access before calibration or wake in the owner task, then arm the tracking worker. Its mutex guards the deadline and vendor tracking call. |
| RF held | The timer task holds the PHY mutex for tracking at the reserved priority. | The tracking task uses the reserved priority, outside radio IRQ context. It rechecks the lease deadline under the mutex on each wake. |
| Release after MAC isolation | The existing PHY mutex serializes disarm with tracking before RF and the PHY temperature sensor are shut down. | Disarm under the tracker mutex before shutting down RF and the PHY temperature sensor. This waits for a tracking call that already started. Restore M4's previous mode after verified retirement. |
| Verified Deinit | The common radio joins its worker and frees the timer. | Wake and join the worker before freeing it and releasing the handle. |

The port uses full cold calibration and warm wake with the pinned PHY, and
lets the blob manage temperature sensing and power correction. C6 does
without IDF's default NVS calibration reuse because this radio has no
calibration storage policy. The lease does not install modem retention links
or antenna switching because this driver retains RF in Sleep and does not
expose IDF's antenna configuration. Debug temperature overrides and usage
recording are off by default in IDF. The pinned C6
`phy_wait_freq_hw_hop_done` forwards to `phy_wait_freq_set_busy`.
Do not infer a bounded wait from the entry point's name. Release relies on
verified MAC retirement and the pinned PHY close sequence.

H2 resets the whole modem between opening the PHY clocks and each cold
calibration. ESP-IDF v6.1.1 does not do this in `esp_phy_enable`; it
resets the modem only in `esp_restart`
(`esp_system/port/soc/esp32h2/system_internal.c`). On hardware, modem
registers keep their values across a reset from the USB Serial/JTAG port. If
that reset arrives during 802.15.4 reception, the receive DC offsets measured
by the boot's first calibration are wrong. The H2 PHY library measures them
once per boot (`set_rx_gain_table`) and reuses them in every later full
calibration, so the idle RSSI stays wrong until the next reset. Where it
reads high, CCA reports a busy channel. A warm wake keeps the measured
offsets and does not reset the modem.

Only the H2 802.15.4 lease needs this. An H2 BLE start after a reset during
scanning, and a C6 802.15.4 start after a reset during reception, both
calibrated correctly on hardware without it.

### C6 and H2 backend

Paths below are under ESP-IDF v6.1.1 `components/`. Only the backend selects these values,
interrupt routes, calibration, clock/PHY lifecycle and register definitions. Use generated
MMIO and port patches for missing metadata. Keep each target's PHY ABI and
archives already packaged by the port. The H2 portable target adds its matching BTBB
archive only when selected. H2 hardware qualification is pending.

| Item | C6 | H2 | Vendor source |
| --- | --- | --- | --- |
| MAC register map | Base 0x600A3000. MAC_DATE at +0x184. ETM base 0x600A8800. | Same base and operational offsets. A port patch supplies the bank at the vendor address because the H2 SVD places it at 0x60047000. Debug selects at +0x184/+0x188, MAC_DATE at +0x18c, ETM base 0x600A4000. | `soc/{esp32c6,esp32h2}/register/soc/{reg_base,ieee802154_reg}.h` |
| MAC IRQ | `ETS_ZB_MAC_SOURCE` = 12, existing Zig `zb_mac`; app binds MAC and a software wake source to CPU slot 29. | `ETS_ZB_MAC_INTR_SOURCE` = 21. Uses the same CPU slot and image-selected software wake source. | `esp_hal_ieee802154/{esp32c6,esp32h2}/ieee802154_periph.c:ieee802154_periph`, `soc/*/include/soc/interrupts.h` |
| MAC DMA access | C6 common HAL startup opens the APM paths and sets the master modes. | The portable RF lease puts modem master M4 in TEE mode. Verify the write before arming DMA and preserve all other masters and filters. Reset mode is REE2 and the enabled APM denies its SRAM access by default. IDF removes that restriction during application startup. | `esp_hal_security/include/hal/apm_types.h:APM_MASTER_MODEM`, `soc/esp32h2/register/soc/tee_reg.h:TEE_M4_MODE`, `bootloader_support/src/bootloader_mem.c:bootloader_init_mem`, `esp_system/port/cpu_start.c`, [H2 TRM §15.4](https://documentation.espressif.com/esp32-h2_technical_reference_manual_en.pdf) |
| Modem clocks and reset | ZB APB and MAC, shared BT/15.4 BB, ETM and coex. ZB MAC reset, APB reset helper is a no-op. C6 LL also exposes ZB force-clock and power-state map fields. | Same dependencies and MAC reset contract through H2 clock fields. APB reset helper is also a no-op. H2 LL lacks those C6 force/map helpers. H2 is 15.4/BLE only. | `esp_hw_support/modem_clock.c:IEEE802154_CLOCK_DEPS`, `modem_clock_module_mac_reset`, `hal/*/include/hal/modem_syscon_ll.h`, `soc/*/include/soc/soc_caps.h` |
| PHY, BTBB and RSSI | PHY_MODEM_IEEE802154 through `phy_init.c`. First calibration passes the C6 init/calibration data to `register_chipv7_phy`. C6 BTBB blob; RSSI compensation zero. Then MAC reset/PIB and `ieee802154_txon_delay_set`. | Same public lifecycle. `phy_init_esp32hxx.c:esp_phy_enable` enables the PHY module clock and first calibrates with `register_chipv7_phy(NULL, NULL, PHY_RF_CAL_FULL)`. H2 BTBB blob and `bt_bb_get_rssi_comp()`. Then MAC reset/PIB and H2 TX timing hook. Validate the H2 backend after chip bring-up. | `ieee802154/esp_ieee802154.c:esp_ieee802154_enable`, `dev.c:ieee802154_rf_enable`, `esp_phy/src/btbb_init.c:esp_btbb_enable`, `esp_phy/CMakeLists.txt`, `esp_phy/src/phy_init{,_esp32hxx}.c`, `esp_hal_ieee802154/*/include/hal/ieee802154_ll.h` |
| TX power encoding | Index 3 at −15 dBm with 3 dB steps through index 14. Index 15 is 20 dBm. | Index 0 at −24 dBm with 3 dB steps through index 14. Index 15 is 20 dBm. | v5.5.1 `hal/{esp32c6,esp32h2}/include/hal/ieee802154_ll.h` and `ieee802154_pib.c:ieee802154_txpower_convert`. H2 v6.1.1 `libbtbb.a:bt_bb_get_tx_pwr_table` exposes the same values. |
| Receive sensitivity | Report −104 dBm typical at 1% PER. | Report −102 dBm, rounded toward zero from −102.5 dBm typical at 1% PER. | [C6 datasheet §6.3.2](https://documentation.espressif.com/esp32-c6_datasheet_en.html), [H2 datasheet §6.2.2](https://documentation.espressif.com/esp32-h2_datasheet_en.pdf) |

## Shared patterns

Use the [ESP radio lifecycle](esp-radio.md) and [ESP interrupt routing](interrupts.md).
Use base-interface [consumer and wrapper rules](ieee802154.md#contract-across-consumers)
for event correlation, ordering, borrow lifetime and notification. Keep the portable
surface identical across C6 and H2 when their capability gates are met.

## Evidence

### Reference model

Give the reference model and the reducer fixture separate copies of one scenario.
The model reads only the following inputs:

- Initial public configuration and a semantic fixture or a setup script of public calls
  and hardware stimuli. The fixture identifies the operation, request/window and arm in
  progress, clock and entropy, capacity and queued or borrowed results.
- Calls with arguments, hook installation and poll modes. The air schedule gives frame
  bytes, channels, physical SFD and END occurrences, CRC outcome, measurement samples
  and entropy. Independently script which latches become visible and when, including
  suppressed SFD latches, abort reasons, timer ticks, service times and process-status
  responses. Tag each latch with its producer and visibility boundary. The script can
  fail retirement or reset and seed stale evidence. An unexpected or missing boundary
  fails the test. Reducer actions, returns and state are never model inputs.

Compute outcomes with a ledger of operation, attempt, frame, result and lease identities.

1. **Admission and configuration.** Settle due timers and evidence at the decision
   point. Apply quiet RX commitment and the logical channel rule to the independent
   ledger. A refusal allocates nothing. Owned exchanges keep their arm pin across
   setter publication. Quiet setters require verified retirement and replacement setup
   before committing. In I, explicit idle-policy true attempts startup even if already
   committed. Check credit, lease, startup and rollback on failure. With idle RX
   already requested, expect success without a new generation, STOP or RX_START; the ledger
   tracks that request apart from the armed RX.
   Evaluate observations and blocking wrappers from the model clock, FIFO and fault.
2. **RX and ACK.** The reserved arm binds the request at launch. SFD records metadata. Valid END
   establishes ownership. A STOP that cuts a reception before END yields no RX result
   or ACK. Independently parse the raw frame and apply table 6 to record acceptance or
   rejection and cause. An eligible CRC-good legacy data or command request triggers an
   autonomous ACK from the reserved RX arm. Cover each supported legacy version and
   address mode. Compute ACK identity and Pending using pinned settings and source
   entry. Derive the expected v2 ACK and DMA/notify separately. Use the terminal to
   set verified ACK flags. At expiry let the live exchange finish without window rearm.
3. **Operation outcomes.** Apply table 3 precedence. The fixture samples process flags
   before the latches so a terminal between the reads cannot change the sampled
   retirement decision. For STOP, use the scripted status to verify quiescence
   or time out, then sample only the departing producer's latches
   at the single snapshot boundary. On timeout settle only complete evidence with
   finished DMA before the lifecycle fault, including TX_DONE for a frame that requested no ACK.
   Count later verified retired-producer latches as stale.
   Use the air schedule for attempt identity and the separate latch schedule for time
   samples. In C/T, valid TX_DONE with no observed SFD owes one reconstructed start
   before the terminal, in ordinary service and the STOP snapshot. MAC status proving
   a started TX cut by STOP also owes a start before the abort. Use the TX END
   fallback in table 5. Match peer ACKs by shape, CRC and identity against the admitted
   bytes and MAC wait. Once TX_DONE establishes sender ACK wait, a fault or unexpected
   abort in C/T or W yields no_ack or, if a valid match was earned, acked with its ACK.
   Neither outcome retries. Use scripted CCA and entropy for assessment and backoff.
   For ED/CCA use the injected peak/clear outcome or Aborted as specified in table 3.
   On fault clear this dispatch's timestamps, including any reconstructed start and
   matching ACK. Keep verified flags and earlier results.
4. **Resources and publication.** Debit credits before launch for RX or its abort
   alternative, TX starts and terminal, and each measurement terminal. Convert reserved
   credits to FIFO entries and release unused credits on retirement. Keep each operation
   token until terminal dequeue. Track each DMA lease by role as free, armed, held
   for ACK, queued, borrowed, retired or quarantined. Release only after its retirement
   or borrow boundary. Apply starvation coalescing at the first unread marker's position.
   Model sticky fault drain priority and roll back a held dequeue on rearm fault.
   Derive wakes from guard reopening and backlog, and preserve them through isolation
   and hook replacement.

Output the exact ordered event stream and poll order, call results, FIFO credits and
operation tokens, MAC-launched ACKs and their dispositions, DMA leases and wake deliveries.
Include payload identity, timestamps and flags. Derive register obligations from the same
rules, including producer and deadline order, STOP count, latch set to consume or clear,
DMA fences and forbidden early reuse.

### Matrix and live sweep

Compute expectations before comparing observations. The model imports no reducer or
reducer helpers. The fake register block records actual actions and MAC behavior for
comparison. Its action-driven state never feeds the model.

`E/<event>/<phase>` checks event disposition and clears. `F/<call>/<phase>` checks returns,
ordered publication and register obligations. In both, drive synchronous closes to
verified completion or timeout and assert before cleanup. A suspended close cannot count
as success. Append the call or poll mode for grouped cells.

For each producer in the `E/boundary/*` and closing `F/*` cells, inject earned
evidence during the STOP status wait and stale evidence between the snapshot and
clear. Sweep data END and own ACK for R/B, TX SFD and TX_DONE for C/T, peer ACK for
C/T/W, and peak/clear for standalone ED/CCA in M (for an energy scan, the peak of its last piece). A drains before STOP. Check that its completion is published once and its later latch is stale.
The first clear covers consumed bits only. The stale clear precedes the next arm,
and a fresh successor latch raised after launch remains pending.

In every phase, sweep every enabled event and abort reason through every call, including
blocking wrappers. Inject at mask entry, around evidence reads and clears, reservation,
STOP and its status wait, both sides of the snapshot and final stale clear, phase
commit, DMA binding, arm and unmask. Sweep companion latches
and legal service orders. Cover stale latches, timer wrap, queue pressure, borrowed frames
and faults during poll, reset and Deinit. At each boundary compare the ordered prefix,
call outcomes available there, credits, air ACKs and lease ownership. Report the first
divergence with the scenario and observations. Verify that a missing start, reordered or
lost FIFO item, spurious terminal, wrong return, ACK without a lease and premature DMA
reuse each fail comparison.

- `interleave/frame_conservation` accounts for each owned valid END, explicit abort and overrun.
- `interleave/response_cutoff_late_sfd` co-latches TIMER0 expiry, a post-cutoff SFD on the live arm,
  RX_DONE and ACK_TX_DONE. Require one RX with correct ACK flags and promotion of a deferred renewal without consumption
  by the window frame. Forbid old-window rearm. Sweep R and A and include the STOP snapshot
  when the status check at expiry found quiet RX.
- `interleave/peer_ack_before_tx_done_service` co-latches TX SFD, TX_DONE, peer SFD and ACK_RX_DONE
  in C and T, including the single STOP snapshot. Require one TX start followed by one ACK
  terminal. Clear the peer SFD only after binding or rejecting the evidence. A stale peer
  SFD cannot timestamp the next attempt.
- `interleave/window_renewal` covers matching and nonmatching receives in R and A, natural
  promotion, and early retirement by TX, ED and CCA. An early retirement never revives the window.
- `interleave/attempt_order` suppresses TX_SFD_DONE with physical SFD and valid TX_DONE
  present in C/T. In ordinary service and in the STOP snapshot, require a reconstructed
  start before the terminal, with and without an earned peer ACK and with a fault
  that nulls the reconstructed timestamp.
- `interleave/ack_ownership` checks the live DMA and event reservation at ACK launch and ensures
  every foreground close preserves an owed ACK. Sweep a new SFD after a clear
  guard and a pending END at the final guard. An unfinished frame cut by STOP yields
  no result or overrun. A live exchange at the guard finishes without a STOP.
- `interleave/source_match_settings_generation_and_pending` checks old-generation filter,
  power and Pending on the live exchange, the latest committed generation on the next arm,
  and synchronous rearm on quiet RX in R or B. Check both setter families.
  `interleave/replacement_arm_fault_leaves_every_settings_generation_uncommitted` covers
  typed Aborted, void completion and the sticky fault on quiet handoff failure.
- `interleave/immediate_arm_fault_aborts_receive_and_idle_policy` checks explicit true in
  enabled idle with both initial policy values and with startup failure. Require the
  old generation and sticky fault on failure. Repeat true with idle RX already
  requested and require no generation change, STOP or rearm.
- `an explicit idle RX request takes effect in every phase while the policy is already true`
  requests idle RX after Enable and after Sleep, in I and during each operation, with B both
  quiet and owning a frame. Require idle RX after the operation, and I without the request
  unless the operation is a TX, whose admission requests it.
- `a TX after Sleep restores the idle RX policy at every completion` ends a TX after Sleep as
  sent, acknowledged with and without Pending, unacknowledged and refused by CCA. With the
  policy true, require RX, no response window and an own ACK for the next request. With it
  false, require I, or the response window after Pending.
- `interleave/credits` tracks descriptors, leases and tokens through terminal poll.
- `interleave/repeated_enable_fault` latches a fault before repeated Enable in every enabled
  phase. Require HardwareFault and no restart. The fault-free case settles pending evidence
  and returns success without restarting.
- `interleave/sticky_fault` covers first reason, saturating count, wake and preserving poll.
  Run both D variants of every blocking wrapper and verify no fault or FIFO consumption.
- Run every `precedence/*` combination in each phase that uses its arm rule. Include abort
  latched before STOP and in the STOP snapshot, verified ACK before close, invalid active versus terminal candidates, and no new attempt after commanded STOP.
- `interleave/wake_reopen` checks filtered RX, RX/ACK completion, quiet close, expiry and
  terminal commitment or poll release. Require a wake when each changes a Busy guard with no
  result. `interleave/wake_isolation_and_swap` checks pending clears, direct delivery after
  isolation, no-hook retention and empty-FIFO replacement.
- `interleave/assessment_channel` checks live response B, expiry to explicit A while old B
  retires, and expiry with a promoted B renewal. ED keeps its explicit channel in all three.
- `interleave/ack_wait_lifecycle_reports_no_ack_or_earned_result` checks fault,
  watchdog, unexpected abort and commanded close after earned TX_DONE in C/T and W. With an earned match expect acked including the ACK. Otherwise expect no_ack.
  Check that neither path retries. `interleave/ack_watchdog_precedes_notify_and_resolved_rx_is_never_armed`
  checks that launch follows its deadline and that a co-latched terminal suppresses
  deadline arming for a resolved wait. With `ieee802154_enhanced` it expects the notify of an
  enhanced ACK before the deadline, in the same service, and the pending bit of a legacy ACK before
  both the copy of the frame and the deadline.
- `interleave/preserve_poll_keeps_head_when_rearm_faults` and
  `interleave/fault_timestamps_apply_only_to_results_from_this_dispatch` check fault
  atomicity. `interleave/deinit_backlog_guard_precedes_reads_and_empty_entry_seals`,
  `interleave/unowned_observations_return_defaults_after_deinit` and
  `interleave/verified_recovery_allows_enable_with_diagnostics_and_fifo` check
  lifecycle guard order and verified retirement independently of diagnostics.
- `interleave/missing_terminal` suppresses each expected MAC terminal separately. Inject the
  TIMER1 compare before, at and after the terminal boundary. Check one fault, the owed results
  and no early DMA reuse. A quiet idle handle arms no terminal deadline.

Run the `wire/*` families and portable wrapper fixtures. The legacy build retains
its host fixtures and security self-test. The linked portable C6 pair and triple
images exercise production selection. Compile-failure probes cover legacy coexistence,
layout mismatch and unsupported targets.
Use the [coexistence qualification and byte-identity checks](esp-ieee802154-coex.md#evidence).
Declare `esp_ieee802154_portable` in the image root to select
the portable driver and derive the target for its internal-RAM layout. The declaration
also defaults the USB Serial/JTAG logger to zero hold and immediate writes while
held replay is qualified against the radio IRQ entry budget. Other images default
to 2048 bytes. Set `microzig_options.hal.usb_serial_jtag_log_hold_size` to a positive
size to opt back into holding. On the stock C6 target, an unused declaration
compiles without selecting the portable RAM layout. The declaration makes access
to the legacy driver a compile error. The derived target requires the
declaration and rejects legacy access. An image without the declaration uses the
stock target and existing radio options. Inspect
ReleaseSmall ISR copies and compare opted-out images as above. Use the C6 portable raw self-test
with a peer and independent air observation for these hardware gates:

| Bench test | Measures | Pass bound |
| --- | --- | --- |
| `bench_close` (GAP-close) | Sweep RX acquisition, END and own ACK around the guard and effective STOP. Sweep TX SFD, TX_DONE, peer ACK and standalone ED/CCA completion through the status wait, snapshot and clear. Exercise both an earned terminal and cancellation per producer where STOP is needed. Record snapshot coincidences and stale latches when observed. The host matrix injects latches between the final snapshot and clear. Exercise filter and full-queue cases. | Verify the quiet RX bound, ACK drain, and STOP-to-quiescence readback. All earned latches are visible at the single post-quiescence snapshot, including valid END and its ACK flags. Check consumed-only clear, stale retirement before rearm, and fresh successor evidence after the final clear. No cross-arm DMA or canceled owed ACK. Observe the full ACK-eligibility matrix on air, including no ACK without storage, for wrong address/CRC, malformed or reserved-version requests, destinationless frames or promiscuous RX. An otherwise eligible request to a broadcast PAN and local unicast address earns ACK. |
| `bench_turnaround` (GAP-turnaround) | Air turnaround, RX_DONE-to-Pending and v2-notify margin, peer RX readiness, and MAC ACK cutoff | Report actual spacing against the 192 µs nominal turnaround. The C6 bench allows one symbol of guard at zero injected delay and locates the delay at which air timing exceeds that limit. The hardware receives the longest valid v2 ACK. An unanswered wait of 54 or 282 symbols ends as `no_ack` with one terminal, by the MAC's own timeout or, since the MAC can report that later, by the driver's peer watchdog at the wait + `G`. Each end has its bounds, and the result names which came. Shorter test-only waits bracket when the MAC stops taking the peer ACK. There too the watchdog may end the wait, at its normal time, and an ACK that the MAC takes after the programmed wait leaves the bracket unqualified and is no failure of the driver. Any sampled tie must preserve one definitive result. |
| `bench_ramp` (GAP-ramp) | TX ramp, rearm after data/ACK at observed spacing, ED retirement and first valid RSSI | Verify TX ramp and command-before-preamble for independently captured receive pairs. RSSI eligibility stays false before its settle threshold. Report minimum-spacing qualification for each pair type. |
| `bench_cca_ed` (GAP-cca-ed) | Standalone occupancy, chained register programming, CCA trigger and outcome, and ED duration | Both paths program 128 µs. The quiet-slot handoff to the chained command, without a CSL wait or a seal at the command, fits 320 µs. Verify raw chain terminals and correlate transmissions, including corrupt frames, with the observer. Channel access failure requires a complete count of busy hardware assessments and recorded software busy slots. One ED covers its programmed interval; the bracket uses a scan that runs as one piece. A longer scan's exposure window runs from its first start to its last terminal. Absolute peak and duty-weighted mean qualification require a same-window level reference. |
| `bench_watchdog` (GAP-watchdog) | Suppress each MAC terminal with TIMER1 and SYSTIMER running. Sweep terminal visibility across the compare and check STOP/reset isolation. | Settle valid co-latched results. Otherwise take the fault path at the stated bound plus at most G dispatch latency. Verify the 10 ms STOP/reset bounds and quarantine without reuse when verification fails. |
| `selftest_ieee802154_timed_scan` (GAP-scan) | Energy scans with a faint and a strong frame from a peer, the time between pieces, their service and the scan's end ([bench](#bench-gap-scan)) | The scan reports the strong frame's level in every arm, and its end and load stay in the [timing](#timing-of-a-scan) table's bounds, the end in the one without a refusal |
| `bench_sfd_service_latency` | Compare reported RX and TX SFD with on-air end of SFD while varying mask length and IRQ load | Use the measured latch-to-service interval and clock guard to qualify the post-ACK ISR entry allowance. Report stress when the fixture alone exceeds the allowance. |

The C6 and H2 benches log raw events and abort reasons by arm and close.
For first-arm failures, run `bench_close` with `i` to trace the first interop
TX on channel 25. Run once with the peer off, then with the peer active and an
air capture. A timeout in R or A before `tx_launch` points to RX or own-ACK
settlement. After launch, T with no TX_SFD or TX_DONE points to TX launch or
event delivery. W means the MAC finished sending and the peer-ACK path is
under test. The snapshot reports the terminal role and target alongside the
raw latch so a premature TIMER1 event can be distinguished from an elapsed
software deadline. On H2, the normal close run also records the RX state and
the first 12 DMA bytes at RX_DONE. Bounded captures cover storage, successor
TX and both filter matrices. Compare the PHR and MAC bytes with the air
capture to distinguish unexpected DMA contents from a frame the software
intentionally rejected. A drain poll logs any fault it consumes before the
next operation could report InvalidState on the disabled handle. The retune
and RX storage trials end on a drained fault.

For H2 MAC DMA qualification, use `i` without the peer and require M4
readback in TEE mode, TX_SFD followed by TX_DONE before TIMER1, and an
ordinary `no_ack` completion. Use the passive air observer to verify that
the frame itself was transmitted. Then use `t` with the C6 peer flooding
channel 25 and check `rx_storage` and `successor`. The trace records the
original M4 mode and HP APM path enables. If recovery resets the MAC,
it also captures both DMA addresses and the HP APM exception status, master,
mode and address before reset.

For cross-target close qualification, flash `bench_close` on both ESPs and
`selftest_ieee802154_passive` on the nRF52840. Confirm `PASSIVE READY channel=25 bad_fcs=true`
before starting. Run H2 `t` with C6 `p`, then reboot both ESPs and run C6 `t` with H2
`p`. Capture both serial streams and the passive stream through DONE, following the
close prompts including the first `a` trial. If that trial gets no ACK on the air,
expect the peer to log `status=no_ack` and remain ready for the next trial. On a peer
fault, retain the trace from the failing attempt and compare TX_DONE, the phase W target,
TX_ABORT reason 16, and the watchdog snapshot. The req-018 peer trace filled before the
failure, so the air capture establishes data TX and lack of an ACK on the first `a`
trial. The watchdog cause on that run remains unverified.

Power off all unused transmitters before running close. After CCA/ED, send `h`
to its peer and wait for DONE before moving to another suite. The req-022 close
captures contain 125-byte broadcasts with the CCA/ED peer's `PR` and `0xa5`
payload, including broadcasts received into the storage queue without an ACK
obligation. The close storage trial aborts on foreign queued frames so that a
mixed RX queue cannot qualify the intended peer's ACK and overrun behavior.

At each matrix OBSERVE prompt, derive the masks from its own capture window starting
at the corresponding `m` or `n` command. Both prompts arrive after `n`. A shared
start time gives the filtered matrix an empty window. Identify the data probes by
their `FM` payload prefix and DSN. Match valid ACKs by DSN and nRF SFD time to the preceding
probe. For the C6 peer the expected decimal pairs (probe, ACK) are (255, 3) and (255, 0).
The H2 peer lacks the test-control CRC injector, so its pairs are (247, 3) and (247, 0).
The first probe in each matrix carries `FMC` for a CRC-capable peer or `FMH` for an
H2 peer. The test image reads that marker from the received frame and requires the
corresponding full probe mask, independently of the air result.
Expect no `CLOSE_MATRIX fault` and both ESP runs to reach DONE.

Run `bench_watchdog` in roles `t` and `p` to qualify the sender watchdog. For
`missing_peer_ack`, check the 1184 µs budget from the `tx_done` trace point
(864 µs programmed wait plus the 320 µs service guard). Both chips must return
`no_ack` after verified STOP with no fault. Other missing terminals still use fault recovery.

The H2 peer capture in req-021 shows TX_DONE for DSN 133 and TX_PROC still
active in W at the compare, with neither ACK_RX_DONE nor TX_ABORT. The
passive capture shows data TX and no ACK. ESP-IDF v6.1.1
`components/ieee802154/driver/esp_ieee802154_dev.c:isr_handle_tx_done`
arms a software timeout in production mode, and
`ieee802154_rx_ack_timeout_callback` reports NO_ACK. The portable fallback on both chips uses bounded STOP and the protocol wait above. A matching terminal
in the final read still wins. With idle RX disabled, a matching Pending ACK to
a Data Request opens the 100 ms response window after automatic verified STOP.
Cancellation and failed STOP suppress that window. Retry starts only after verified retirement and
stale clear. Failed STOP still faults. The vendor source does not attribute the
missing terminal to an H2-specific register difference.

Run iface interop with the unused ESP powered off. Both images use PAN 0x1234
and short address 0x0001. The req-021 timeline left the H2 iface on while the
C6 iface ran, so the nRF ACK result cannot identify the ESP that replied.
The iface image now sleeps its receiver before starting the broadcast-only
sniffer phase, which removes that previous responder's auto-ACK.

For own-ACK close trials, the peer sends both legacy and enhanced requests.
A bench hook retains the actual drained ACK terminal through the final
snapshot when the ACK arm still needs STOP. It masks the retained latch's
level interrupt until stale clear. An ACK that is already quiescent drains
with no synthetic retention or STOP. The sweep requires a fresh, DSN-identified
successor ACK on another arm. The watchdog logs reset entry and the verified
isolation and reset readbacks. It checks that failed verification pins the
owner and Deinit refuses release.

For the other close producers, `hardware_close_service` requires ordinary service
and a separate canceled trial. `hardware_close_sweep` requires an earned terminal,
a separate cancellation, and error-free samples. Record `at_final` when the
terminal bit is clear in the pre-command STOP sample and set in the final
snapshot after verified STOP. A terminal already latched at the pre-command sample is reported
as `before_stop` when ordinary service has not consumed it. The executor reads
EVENT_STATUS immediately before the ordering fence and command write. A latch
between that read and the write can still appear as `at_final`. This MMIO gap
is the resolution limit for attribution to the command boundary.
Run the full original close-delay grid, including its 0/4/8 µs STOP padding,
before testing adaptive delays. Narrow the interval using observed outcomes.
Retry near a narrow bracket with small changes in the pre-command wait to vary
the timer polling phase. Use fresh delays outside the bracket when local
retries are exhausted. When the bounds disagree by more than the retry band,
replace the contradicted bound with a compatible control or reacquire it before narrowing.
The search has a fixed trial limit. A natural or unknown RX or TX abort in
service or the verified STOP snapshot cannot qualify a cancellation. A valid
peer ACK co-latched with ACK timeout still qualifies as an earned terminal.
Chained CCA_BUSY and CCA_FAILED in service
or the verified STOP snapshot complete with no TX start and earn no STOP
coverage. A natural RX rejection or ED/CCA abort also earns no STOP coverage.
Attribute RX evidence to the arm that latched the probe's SFD. RX_RESTART can
clear frame ownership within the same arm. A probe that ends with RX_RESTART latched
is delivered and scored normally; one whose evidence was discarded earns no
timing coverage. For own-ACK trials,
derive RX delivery from RX_DONE and verify ACK flags separately. A request with
its first RX_DONE in the verified STOP snapshot and a commanded RX or ACK abort
can be delivered with both flags clear before any Pending or Notify write.
A legacy ACK can complete with RX_DONE and ACK_TX_DONE in one snapshot before
software writes Pending. An enhanced ACK completion requires Notify. An ACK
timeout or coexistence abort preserves delivery with both flags clear. A
separate trial with a write and a successful drain earns owed-ACK coverage. Stale latches
after that snapshot are covered by host injection. Dump the guard capture after the
timed retunes and before rearming for RX storage. Sum dropped samples across all
close stages and trials for the final trace verdict.

After STOP may have truncated a transmitted frame, allow its declared airtime
before sending the successor. Require a matching ACK on a fresh arm. A clean
`no_ack` gets one logged retry with a fresh DSN and arm. A matching retry ACK
passes the successor check and is counted on the sweep line.

The observer starts an air capture on the nonce-bearing opening probe. Each
exchange sends a burst of numbered replies and timestamp follow-ups. The test
radio selects the tightest complete pair with the matching nonce and DSN.
A missed frame can erase a pair without invalidating the exchange.

The request's pre-command stamp bounds its air SFD from below and the reply's
IRQ service stamp bounds its air SFD from above. Over the short trial the
conversion assumes a constant relative clock rate. The gap from opening
service to closing launch bounds that rate from below. Each launch and later
reply service bound it from above. The conversion intersects the causal interval
with the ratio of the opposing crystal limits and rejects an empty
intersection. Both timestamp clocks use the crystals that reference their
carriers. Use the O-QPSK transmit centre-frequency tolerance in IEEE Std
802.15.4-2011 §10.3.9. The request launch stamps and observer request SFDs
provide a separate rate check against the crystal band widened by the measured
command bracket and timestamp guard over the reference span. The observer
reports whether HFCLKSTAT still showed a running crystal at capture end and
requires it for capture qualification.

The conversion projects both exchanges using the intersected interval and
rounds outwards. Differences in launch or IRQ service delay can widen the causal
interval. The crystal band constrains rate and leaves launch and service
uncertainty in the offset bounds. Use overlap with the local timing window for
event attribution and the relevant adverse bound for deadline checks.
Air-to-air intervals use the observer's hardware timestamps directly.
The observer reports the capture over USB CDC.

The logger co-run brackets the local SFD latch without logger traffic on
reference trials. It assumes that the delay from the air SFD to the local latch
is the same for frames in a direction. Each interrupt-serviced logging trial
needs a valid same-direction reference on either side. Adding the outward-rounded
lower bound on signed air elapsed time to a reference's latch lower bound gives
a lower bound on the logging trial's pending time. Subtract each pending-time
bound from the logging service stamp and use the larger entry bound. The
verdict checks each entry bound plus the clock guard against the allowance.
A negative bound from either reference makes the run unqualified.
The pair check compares consecutive valid references in each direction
against one another. Logging trials never enter this check. The elapsed latch
interval must overlap the elapsed air interval mapped through the rate band
and widened by the clock guard. The pair's tolerance includes both latch
bracket widths, the mapped rate-band width, and the guard. The direction
reports the largest pair tolerance as `max_reference_tolerance_us`. An
interval gap larger than the guard disqualifies the run.

The turnaround tests qualify ACK preamble spacing and sweep the separate
legacy Pending and enhanced Notify cutoffs. The peer request has a distinct
DSN from the test board's trigger. Take the FCS end from the peer request.
Take Frame Pending from the matching legacy ACK. Only a measured ACK
above the timing band qualifies the late setup endpoint.
The peer RX verdicts consume the synchronized request and ACK captures.
The passive boundary sweep requires a good-FCS request and a matched
good-FCS ACK of the expected MAC length for each trial. It brackets the
on-air ACK end against the tested windows. The peer uses its ordinary
auto-ACK path throughout. The ramp test requires the first delivered peer
DSN on the original post-ED arm and asks for observer timestamps for
consecutive arms of each pair type. It checks that the successor RX command
precedes the mapped preamble and the successor is delivered. The verdict uses
the shortest qualifying gap measured on the observer clock. The peer fixture cannot reliably
supply a pair at the minimum spacing. The bench reports the minimum-spacing
check as unqualified for each pair type that lacks a qualifying stimulus.
`RECEIVE_SFD` can first appear
during the incoming preamble and is insufficient as a readiness bound.
It asks the public RSSI API immediately after Receive. Qualify early
rejection only when that invocation samples the original arm before the
settle threshold and returns InvalidState. The bench records the actual sample arm, command
time and process status. Its TX command-to-preamble upper bound also uses
the ESP TX SFD service timestamp as a conservative limit. The SFD bench correlates each trial's
masked latch with service from slot 29 against the entry allowance.
It abandons and rearms a candidate after a recoverable abort before SFD,
during frame completion, or when a successor frame is delivered instead.
It verifies that a higher-priority ISR actually delayed loaded samples,
requires the mapped SFD interval to overlap the latch bracket with its
visibility allowance, and records post-load IRQ entry from the local mask
release and attributed same-arm service stamp. With no attributable stock
service stamp, the bench reports no stock entry. The longest mask and competing ISR
combinations can exhaust the entry allowance before the radio ISR can run.
Trials with a measured service interval on the bracketed arm report stress
when the entire fixture interval exceeds the allowance. A fixture interval
that straddles the allowance leaves the budget check unqualified.
Standalone CCA and an energy scan of one piece bracket `TXRX_STATUS.ED_PROC`
from a confirmed inactive sample before the command. Take the first post-command
sample before writing the launch trace. The exposure window of a longer scan runs from
its first start to its last terminal
([consumers](#consumers-of-energy-scans)). Phase the peak scan around two whole peer
bursts. The observer qualifies exposure. Bad-FCS records invalidate
the ED exposure comparison. The stock fixture has no calibrated packet
power at the ESP antenna for those bursts. Enter zero at each level prompt
to leave the level check unqualified. An independent calibrated level
for each named burst allows a peak and duty-weighted mean comparison.
The preceding phase marker's RSSI is diagnostic.
The peer starts quiet. Each capture uses an acknowledged trigger after
its start reference to request a bounded train, and waits for that train
to end before its finish reference. The observer retains the first train
for ED exposure. During the second train it retains trial records and
corrupt frames while omitting recognized good peer bursts.
`ED_PROC` stays low during C6 chained CCA.
Verify the programmed duration by register readback and qualify the
slot-to-command interval, `ED_TRIGGER_TX_PROC`, and the SFD or abort latch.
Missing or ambiguous captures leave the affected trials and aggregate
unqualified. An attributable corrupt transmission contradicts a busy-only result.
A qualified aggregate needs at least three independently captured clear
outcomes, at least one busy arm and zero duplicates. Internal
chained assessment duration and exact preamble ordering remain open.
The quiet STOP budget starts before the initial guard reads and runs through the first MAC process readback that
verifies retirement.

The coexistence bench reads diagnostic metadata from the last polled result.
The TX terminal keeps any original Pending cutoff and its recorded MAC cause.
An opt-in RX diagnostic can retain completed rejected DMA for independent
identity checking by the caller. It borrows the frame until the next poll.
The cutoff query keeps the producer armed and considers event backlog,
owned RX and ACK settlement, and the RX abort latch. See
[coexistence qualification](esp-ieee802154-coex.md#qualification-inputs-and-scoring).

## Open questions

- Status-based on-air reconstruction stays disabled until `bench_close` establishes a C6 TX status predicate from chained CCA launch, TX SFD and TX_DONE samples.
- **GAP-close:** Verify the guard-to-STOP bound, earned-latch visibility, stale clears and filter eligibility with `bench_close`.
- **GAP-turnaround:** Resolve absolute legacy Pending and v2 Notify setup margin with an air reference tighter than the ESP launch and service uncertainty. Qualify automatic peer RX and programmed ACK waits with `bench_turnaround`.
- **GAP-ramp:** Find an RX-ready hardware transition after ED and after data/ACK rearm that proves readiness before the next preamble. Reception and RSSI policy alone do not establish that instant.
- **GAP-cca-ed:** Establish register units and CCA/ED observation and scaling with `bench_cca_ed`.
- **GAP-watchdog:** Verify the terminal service guard, STOP/reset bounds and isolation with `bench_watchdog`.
- **GAP-scan:** Measure scans beside BLE ([refused scan pieces](esp-ieee802154-coex.md#refused-scan-pieces)).
- Resolve absolute SFD-to-service error at microsecond resolution. The driver's timestamp less a bracket of the same SFD latch gives the latch-to-service part ([ESP OpenThread](esp-openthread.md) GAP-csl); the latch's own delay from the antenna stays inside the declared uncertainty. Two-way airtime causality bounds include unmeasured ESP launch and RX service latency.
- Find an H2 bad-CRC injection mechanism. The v6.1.1 H2 MAC header lacks the C6 SVD test control field.
- Migrate the security self-test and delete the legacy driver.
- Repeat the hardware gates on H2 after separate chip bring-up.
- Determine whether the HAL should bound a stalled SYSTIMER `Unit.read` waiting for VALUE_VALID.
