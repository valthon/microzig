# ESP32-C6/H2 IEEE 802.15.4 radio

Covers: drivers/src/base/IEEE802154_Radio.zig, drivers/src/base/ieee802154_radio_tests.zig, port/espressif/esp/src/hal/radio.zig, port/espressif/esp/src/hal/radio/, port/espressif/esp/src/hal/analog/esp32_c6.zig, port/espressif/esp/src/hal/systimer.zig, port/espressif/esp/src/hal/system/esp32_c6.zig, port/espressif/esp/src/cpus/esp_riscv/esp32_c6.zig, examples/espressif/esp/src/selftest_ieee802154.zig, examples/espressif/esp/src/selftest_ieee802154_sec.zig, examples/espressif/esp/src/selftest_ieee802154_iface.zig, examples/espressif/esp/src/ieee802154_bench.zig, examples/espressif/esp/build.zig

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
  `ieee802154_enhanced` enabled, Resolve prepares the frame outside DMA and verifies the staged
  image before Notify as described in esp-openthread.md.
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
TX_ACK_STOP are commanded aborts for this handoff. RX_SFD or RX_DONE on the
retiring arm shows a missed bound and faults with `radio_timeout`. Publish the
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
| Measurement without an earned result in the final STOP snapshot | Publish `Aborted` before clearing stale latches or recovering from the status timeout, even without an abort latch. |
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
  and rearm suppressed. After its terminal, verify quiescence and close if needed.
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
ordering, including chained CCA→TX. If the first slot is already due at TX admission,
consume it and launch chained CCA from quiescence. Keep RX on the TX channel while
waiting for a future slot. At slot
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
An explicit true when true is already committed and RX is armed leaves the
generation, arm and timer intact after settlement. With an admitted operation that cannot start an idle arm, apply true at
the next continuation. An unchanged false keeps a pending one-shot. Apply
the new policy at the next continuation decision.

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
  qualification rules. `set_accept_unaddressed` enables the MAC's PAN coordinator filter and
  applies the Thread address rule in software.
- Source match uses 16 short and 16 extended entries. Add is idempotent, full is NoSpace, and
  removing a missing entry is NotFound. Clear by kind. Set Pending for an eligible possible Data
  Request from a matching source. With matching disabled, use the shared conservative Pending
  policy. Override legacy Pending with `ACK_FRAME_PENDING_EN` and encode Pending in the v2 ACK.
  Use `PAN_COORDINATOR` to admit destinationless same-PAN frames without ACK.
- `bad_fcs_delivery` is false. Vendor `esp_ieee802154_dev.c:ieee802154_rx_frame_info_update` shows
  RSSI/LQI in place of FCS. Recompute the exact received CRC only for CRC-good frames. Timed TX
  and RX are false. Reject `tx_at_us` with Unsupported. The timed RX and bad-FCS slots are null.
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
| B — listening backoff | Single data arms on TX channel between slot checks. RX off for an already-due admission slot, starvation, per-frame turnaround or a verified handoff. | TX admission, busy assessment, missing ACK retry | Due idle slot, owned frame generates ACK, cancel, exhaustion | Resolve |
| A — immediate ACK | MAC legacy auto-ACK or minimal v2 ACK. Holds completed data slot. | Eligible reserved RX END | ACK done or ACK-specific failure, then saved RX/TX or close | Resolve |
| C — CCA for TX | MAC assesses then auto-launches the admitted TX if clear | Due quiet slot or immediate CCA at zero budget | TX SFD, busy or failed assessment, control close | Resolve |
| T — TX | Data DMA on air or direct launch awaiting SFD | Direct TX, or SFD from C | TX done, abort, control close | Resolve |
| W — sender ACK wait | MAC TX→RX turnaround and filtered ACK DMA | TX_DONE for ACK-request TX | Matching ACK, MAC timeout, abort/control close | Resolve |
| M — measurement | Standalone peak ED or CCA, no packet owner | Admission after quiet handoff | ED_DONE or abort, control close | Resolve |

### 2. Ownership

Mask means one FG caller at a time and IRQ masking for shared state. MAC and software work
use the same IRQ. Keep departing context and staged changes local to close. Initial values are set before any producer is enabled.
GAP-close covers arm retirement. GAP-watchdog covers terminal deadlines and quarantine verification.

| Field | Written by | Read by | Guard |
| --- | --- | --- | --- |
| Routing owner, RF lease and IRQ resources | FG init/enable, teardown releases ownership in reverse order | FG lookup and the shared IRQ | Check the IRQ route before RF preparation and recheck under the same mask as MAC acquisition. Verify isolation before clearing owner |
| Phase, enabled/sealed flag, quarantine | FG admission and Resolve | FG and Resolve | Mask. Quarantine survives draining a fault |
| Requested RX channel, explicit and deferred sequences, idle policy | FG records/renews/cancels; Resolve consumes or promotes | Resolve restores RX | Mask. Keep arm binding and window generation separate |
| Active channel, arm ID, SFD sample and status | Resolve binds arm and samples time; hardware latches events | Resolve, FG RSSI and state | Mask. Retire identity after verified STOP or natural completion |
| Committed and arm-pinned settings and source-match generation | FG stages and commits, Resolve pins at arm | FG getters use committed; Resolve filters and generates ACK from the pin | Mask. Program new settings only on the next arm |
| TX staging and DMA bytes | FG writes; Resolve commits | HW TX, Resolve parses ACK identity | Private staging before admission. Retries reuse wire bytes. With `ieee802154_enhanced` enabled, Resolve verifies the DMA bytes before each launch |
| TX request context, NB/BE, PRNG, retries and last SFD | FG commits request/seed, Resolve advances | Resolve | Mask. Pin channel, effective power, CCA threshold and mode, and ACK wait at TX admission. Every launch uses that same configuration through backoff, reassessment and retry |
| Measurement context and saved result | FG snapshots logical CCA or explicit ED channel and duration; Resolve records result | Resolve | Mask. Terminal tied to measurement arm ID |
| MAC timer roles and terminal deadline | Resolve arms and retires; hardware latches | Resolve and FG close | Mask. TIMER0 serves response or backoff. TIMER1 serves the current terminal wait or synchronous STOP. |
| RX and ACK DMA slots, metadata, ACK disposition | Resolve leases slots, HW fills RX/reads TX, Resolve commits completion | Resolve and poll | Mask dispatch, fenced DMA, ACK cannot release RX slot early |
| FIFO descriptors, indices and reservation tokens | FG grants TX/ED/CCA slot budget, Resolve grants RX slot and publishes, poll releases | FG and Resolve | Mask. Retain terminal token through dequeue; account for staged RX and unused attempt credits |
| Delivered-frame slot | Poll pins/retire, caller borrows immutable view | Caller or TX staging copy | Valid to next poll; never rearm DMA into pinned slot |
| Overrun marker, episode and saturating count | Resolve marks, poll updates capacity and consumes | FG/Resolve backlog | Mask. No FIFO slot; preserve first unread marker position |
| Sticky fault | Resolve records; poll consumes | FG and Resolve | Mask. First reason and saturating count |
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
- **C3 Stop.** From the latch until recovery under C5, nothing starts. That covers RX_START, TX_START, CCA_TX_START, ED_START, the TIMER0/1 starts, enhanced-ACK Notify, the ACK pending-bit write and the K hook. STOP, isolate, reset, clear, timer stop, publish and wake are still allowed. Once it latches, the executor drops every remaining start action. In a retirement batch it still runs the other allowed actions but skips isolate and reset until publication. C2 then adds the fault's own isolate and reset: through `fault(.clock_stalled)` outside D, and through the `recovering` branch in D. The reducer ends live work with the fault result: TX fails with no retry, an owned RX is aborted, a measurement ends with null, and a reserved frame counter is returned. Evidence that a snapshot latched before its own clock read failed, or that C2's snapshot reads before publication, is still settled first, untimed: an SFD gives `tx_started`, a TX_DONE or peer ACK ends the TX, an RX END delivers the frame and an ED END the measurement, each with a null timestamp. Settlement then starts nothing, and the published fault ends only the work that evidence did not end; an ACK wait it ends fails without a no-ACK verdict. A reducer step that flushes and then continues (a due CSMA slot, settlement, admission) first checks whether that flush published the fault, and if so it launches nothing: the slot and settlement stop in D, and admission returns its credit and Aborted.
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
is outside this table.

| Read site | Clock | Detect | Publish | Stop | Recover |
| --- | --- | --- | --- | --- | --- |
| [portable.zig:362](../../port/espressif/esp/src/hal/radio/ieee802154/portable.zig#L362) Peer park backstop sample | Raw coex SYSTIMER | Snapshot timeout | Coex deadline rule | Coex error or panic | Coex lifecycle |
| [portable.zig:385](../../port/espressif/esp/src/hal/radio/ieee802154/portable.zig#L385) Cold park bound | Raw coex SYSTIMER | Snapshot timeout | Coex deadline rule | Coex error or panic | Coex lifecycle |
| [portable.zig:405](../../port/espressif/esp/src/hal/radio/ieee802154/portable.zig#L405) Bench mask-spin deadline | Raw coex SYSTIMER | Snapshot timeout | Coex deadline rule | End bench delay on timeout | Coex lifecycle |
| [portable.zig:406](../../port/espressif/esp/src/hal/radio/ieee802154/portable.zig#L406) Bench mask-spin poll | Raw coex SYSTIMER | Snapshot timeout | Coex deadline rule | End bench delay on timeout | Coex lifecycle |
| [portable.zig:436](../../port/espressif/esp/src/hal/radio/ieee802154/portable.zig#L436) Park transaction entry | Raw coex SYSTIMER | Snapshot timeout | Coex deadline rule | Coex error or panic | Coex lifecycle |
| [portable.zig:447](../../port/espressif/esp/src/hal/radio/ieee802154/portable.zig#L447) Bench owed-ACK park stimulus | Public SYSTIMER | C1 | C2 before park moves on | C4 panics at park step | Explicit Enable only |
| [portable.zig:460](../../port/espressif/esp/src/hal/radio/ieee802154/portable.zig#L460) Park settlement entry | Public SYSTIMER | C1 | C2 before park moves on | C4 panics at park step | Explicit Enable only |
| [portable.zig:705](../../port/espressif/esp/src/hal/radio/ieee802154/portable.zig#L705) Bench foreground SFD bracket | Public SYSTIMER | C1 | C2 before unmask | C3 drops starts | C5 |
| [portable.zig:991](../../port/espressif/esp/src/hal/radio/ieee802154/portable.zig#L991) Foreground RNG word check | Public SYSTIMER | C1 | C2 before unmask | C3 drops starts | C5 |
| [portable.zig:1000](../../port/espressif/esp/src/hal/radio/ieee802154/portable.zig#L1000) Foreground entropy time | Public SYSTIMER | C1 | C2 before unmask | C3 drops starts | C5 |
| [portable_coex_recovery.zig:39](../../port/espressif/esp/src/hal/radio/ieee802154/portable_coex_recovery.zig#L39) K overrun probe baseline | Public SYSTIMER | C1, raw progress distinguishes overrun | C2 for a clock fault | Retire K before probing | C5 for a clock fault |
| [portable_coex_recovery.zig:43](../../port/espressif/esp/src/hal/radio/ieee802154/portable_coex_recovery.zig#L43) K overrun probe progress | Public SYSTIMER | C1, raw progress distinguishes overrun | C2 for a clock fault | Retire K before probing | C5 for a clock fault |
| [portable_core.zig:128](../../port/espressif/esp/src/hal/radio/ieee802154/portable_core.zig#L128) Recovery baseline | Raw SYSTIMER | Timeout, backward step or no advance by bound | C2 on failed Enable | C3 blocks acquisition | C5 rebase on advance |
| [portable_core.zig:130](../../port/espressif/esp/src/hal/radio/ieee802154/portable_core.zig#L130) Recovery progress | Raw SYSTIMER | Timeout, backward step or no advance by bound | C2 on failed Enable | C3 blocks acquisition | C5 rebase on advance |
| [portable_core.zig:765](../../port/espressif/esp/src/hal/radio/ieee802154/portable_core.zig#L765) Listen admission time | Public SYSTIMER | C1 | C2 at flush or dispatch | C3 drops starts | C5 |
| [portable_core.zig:2069](../../port/espressif/esp/src/hal/radio/ieee802154/portable_core.zig#L2069) STOP deadline | Public SYSTIMER | C1 | C2 before retirement returns | C4 stops handoff | C5 |
| [portable_core.zig:2123](../../port/espressif/esp/src/hal/radio/ieee802154/portable_core.zig#L2123) STOP deadline after ACK drain | Public SYSTIMER | C1 | C2 before retirement returns | C4 stops handoff | C5 |
| [portable_core.zig:2131](../../port/espressif/esp/src/hal/radio/ieee802154/portable_core.zig#L2131) Remaining STOP budget | Public SYSTIMER | C1 | C2 before retirement returns | C4 stops handoff | C5 |
| [portable_core.zig:2164](../../port/espressif/esp/src/hal/radio/ieee802154/portable_core.zig#L2164) ACK STOP command lateness | Public SYSTIMER | C1 | C2 before retirement returns | C4 stops handoff | C5 |
| [portable_core.zig:2178](../../port/espressif/esp/src/hal/radio/ieee802154/portable_core.zig#L2178) Handoff cutoff after final snapshot | Public SYSTIMER | C1 | C2 before retirement returns | C4 stops handoff | C5 |
| [portable_core.zig:2291](../../port/espressif/esp/src/hal/radio/ieee802154/portable_core.zig#L2291) Disabled park sample | Public SYSTIMER | C1 | C2 before park moves on | C4 panics at park step | Explicit Enable only |
| [portable_core.zig:2302](../../port/espressif/esp/src/hal/radio/ieee802154/portable_core.zig#L2302) Park refusal cutoff diagnostics | Public SYSTIMER | C1 | C2 before park moves on | C4 panics at park step | Explicit Enable only |
| [portable_core.zig:2306](../../port/espressif/esp/src/hal/radio/ieee802154/portable_core.zig#L2306) Park loop cutoff | Public SYSTIMER | C1 | C2 before park moves on | C4 panics at park step | Explicit Enable only |
| [portable_core.zig:2320](../../port/espressif/esp/src/hal/radio/ieee802154/portable_core.zig#L2320) Park progress budget | Public SYSTIMER | C1 | C2 before park moves on | C4 panics at park step | Explicit Enable only |
| [portable_core.zig:2321](../../port/espressif/esp/src/hal/radio/ieee802154/portable_core.zig#L2321) Park retry cutoff | Public SYSTIMER | C1 | C2 before park moves on | C4 panics at park step | Explicit Enable only |
| [portable_core.zig:2344](../../port/espressif/esp/src/hal/radio/ieee802154/portable_core.zig#L2344) Final park sample | Public SYSTIMER | C1 | C2 before park moves on | C4 panics at park step | Explicit Enable only |
| [portable_core.zig:2369](../../port/espressif/esp/src/hal/radio/ieee802154/portable_core.zig#L2369) Bench owed-ACK wait start | Public SYSTIMER | C1 | C2 before park moves on | C4 panics at park step | Explicit Enable only |
| [portable_core.zig:2388](../../port/espressif/esp/src/hal/radio/ieee802154/portable_core.zig#L2388) Bench owed-ACK wait progress | Public SYSTIMER | C1 | C2 before park moves on | C4 panics at park step | Explicit Enable only |
| [portable_core.zig:2401](../../port/espressif/esp/src/hal/radio/ieee802154/portable_core.zig#L2401) Bench owed-ACK wait end | Public SYSTIMER | C1 | C2 before park moves on | C4 panics at park step | Explicit Enable only |
| [portable_core.zig:2419](../../port/espressif/esp/src/hal/radio/ieee802154/portable_core.zig#L2419) Park restore sample | Public SYSTIMER | C1 | C2 before park moves on | C4 panics at park step | Explicit Enable only |
| [portable_core.zig:2847](../../port/espressif/esp/src/hal/radio/ieee802154/portable_core.zig#L2847) Foreground now_us | Public SYSTIMER | C1 | C2 before unmask | C3 drops starts | C5 |
| [portable_core.zig:2960](../../port/espressif/esp/src/hal/radio/ieee802154/portable_core.zig#L2960) Immediate CSMA slot check | Public SYSTIMER | C1 | C2 at flush or dispatch | C3 drops starts | C5 |
| [portable_core.zig:2967](../../port/espressif/esp/src/hal/radio/ieee802154/portable_core.zig#L2967) Immediate CSMA launch time | Public SYSTIMER | C1 | C2 at flush or dispatch | C3 drops starts | C5 |
| [portable_enhanced.zig:181](../../port/espressif/esp/src/hal/radio/ieee802154/portable_enhanced.zig#L181) CSL command wait sample | Public SYSTIMER | C1 or CSL wait rejects stall/skew | C2 after the launch batch | Suppress TX or CCA→TX | C5 |
| [portable_enhanced.zig:227](../../port/espressif/esp/src/hal/radio/ieee802154/portable_enhanced.zig#L227) CSL launch target | Public SYSTIMER | C1 or CSL wait rejects stall/skew | C2 after the launch batch | Suppress TX or CCA→TX | C5 |
| [portable_events.zig:100](../../port/espressif/esp/src/hal/radio/ieee802154/portable_events.zig#L100) Common MAC snapshot timestamp | Public SYSTIMER | C1 | C2 at flush or dispatch | C3 drops starts | C5 |
| [portable_mac.zig:365](../../port/espressif/esp/src/hal/radio/ieee802154/portable_mac.zig#L365) K bench entry sample | Public SYSTIMER (bench) | C1 | C2 at flush or dispatched observation | C3 drops starts | C5 |
| [portable_mac.zig:384](../../port/espressif/esp/src/hal/radio/ieee802154/portable_mac.zig#L384) K admission | Public SYSTIMER | C1 | C2 before retirement returns | C4 stops handoff | C5 |
| [portable_mac.zig:416](../../port/espressif/esp/src/hal/radio/ieee802154/portable_mac.zig#L416) K bench measured interval | Public SYSTIMER (bench) | C1 | C2 at flush or dispatched observation | C3 drops starts | C5 |
| [portable_mac.zig:434](../../port/espressif/esp/src/hal/radio/ieee802154/portable_mac.zig#L434) K bench delay start | Public SYSTIMER (bench) | C1 | C2 at flush or dispatched observation | C3 drops starts | C5 |
| [portable_mac.zig:436](../../port/espressif/esp/src/hal/radio/ieee802154/portable_mac.zig#L436) K bench delay poll | Public SYSTIMER (bench) | C1 | C2 at flush or dispatched observation | C3 drops starts | C5 |
| [portable_mac.zig:460](../../port/espressif/esp/src/hal/radio/ieee802154/portable_mac.zig#L460) K final latches | Public SYSTIMER | C1 | C2 before retirement returns | C4 stops handoff | C5 |
| [portable_mac.zig:473](../../port/espressif/esp/src/hal/radio/ieee802154/portable_mac.zig#L473) K retirement cutoff | Public SYSTIMER | C1 | C2 before retirement returns | C4 stops handoff | C5 |
| [portable_mac.zig:532](../../port/espressif/esp/src/hal/radio/ieee802154/portable_mac.zig#L532) Raw native clock source selection | Public SYSTIMER | C1 | C2 at flush or dispatch | C3 drops starts | C5 |
| [portable_mac.zig:536](../../port/espressif/esp/src/hal/radio/ieee802154/portable_mac.zig#L536) Native public snapshot | Public SYSTIMER | C1 | C2 at flush or dispatch | C3 drops starts | C5 |
| [portable_mac.zig:540](../../port/espressif/esp/src/hal/radio/ieee802154/portable_mac.zig#L540) Public timeline extension | Public SYSTIMER | C1 | C2 at flush or dispatch | C3 drops starts | C5 |
| [portable_mac.zig:556](../../port/espressif/esp/src/hal/radio/ieee802154/portable_mac.zig#L556) Park sample adapter | Public SYSTIMER | C1 | C2 before park moves on | C4 panics at park step | Explicit Enable only |
| [portable_mac.zig:564](../../port/espressif/esp/src/hal/radio/ieee802154/portable_mac.zig#L564) Startup verification | Public SYSTIMER | C1 | C2 at flush or dispatch | C3 drops starts | C5 |
| [portable_mac.zig:573](../../port/espressif/esp/src/hal/radio/ieee802154/portable_mac.zig#L573) Bench guard timing start | Public SYSTIMER (bench) | C1 | C2 at flush or dispatched observation | C3 drops starts | C5 |
| [portable_mac.zig:575](../../port/espressif/esp/src/hal/radio/ieee802154/portable_mac.zig#L575) Bench delay before guard | Public SYSTIMER (bench) | C1 | C2 at flush or dispatched observation | C3 drops starts | C5 |
| [portable_mac.zig:576](../../port/espressif/esp/src/hal/radio/ieee802154/portable_mac.zig#L576) Bench guard trace | Public SYSTIMER (bench) | C1 | C2 at flush or dispatched observation | C3 drops starts | C5 |
| [portable_mac.zig:581](../../port/espressif/esp/src/hal/radio/ieee802154/portable_mac.zig#L581) MAC service, guard, ACK and final snapshots | Public SYSTIMER | C1 | C2 before retirement returns | C4 stops handoff | C5 |
| [portable_mac.zig:729](../../port/espressif/esp/src/hal/radio/ieee802154/portable_mac.zig#L729) Bench park injection deadline | Public SYSTIMER | C1 | C2 before park moves on | C4 panics at park step | Explicit Enable only |
| [portable_mac.zig:730](../../port/espressif/esp/src/hal/radio/ieee802154/portable_mac.zig#L730) Bench park injection wait | Public SYSTIMER | C1 | C2 before park moves on | C4 panics at park step | Explicit Enable only |
| [portable_mac.zig:740](../../port/espressif/esp/src/hal/radio/ieee802154/portable_mac.zig#L740) Park STOP commitment deadline | Public SYSTIMER | C1 | C2 before park moves on | C4 panics at park step | Explicit Enable only |
| [portable_mac.zig:746](../../port/espressif/esp/src/hal/radio/ieee802154/portable_mac.zig#L746) Park STOP commitment check | Public SYSTIMER | C1 | C2 before park moves on | C4 panics at park step | Explicit Enable only |
| [portable_mac.zig:765](../../port/espressif/esp/src/hal/radio/ieee802154/portable_mac.zig#L765) Park progress wait | Public SYSTIMER | C1 | C2 before park moves on | C4 panics at park step | Explicit Enable only |
| [portable_mac.zig:805](../../port/espressif/esp/src/hal/radio/ieee802154/portable_mac.zig#L805) Restore deadline in executor actions | Raw coex SYSTIMER | Snapshot timeout latches via C1 | C2 before park moves on | C4 panics at park step | Explicit Enable only |
| [portable_mac.zig:824](../../port/espressif/esp/src/hal/radio/ieee802154/portable_mac.zig#L824) Paired STOP wait cutoff | Public SYSTIMER | C1 | C2 before retirement returns | C4 stops handoff | C5 |
| [portable_mac.zig:833](../../port/espressif/esp/src/hal/radio/ieee802154/portable_mac.zig#L833) Instrumented STOP wait pre-check | Public SYSTIMER | C1 | C2 before retirement returns | C4 stops handoff | C5 |
| [portable_mac.zig:836](../../port/espressif/esp/src/hal/radio/ieee802154/portable_mac.zig#L836) Instrumented STOP retirement timestamp | Public SYSTIMER (bench) | C1 | C2 at flush or dispatched observation | C3 drops starts | C5 |
| [portable_mac.zig:846](../../port/espressif/esp/src/hal/radio/ieee802154/portable_mac.zig#L846) Standalone STOP wait cutoff | Public SYSTIMER | C1 | C2 before retirement returns | C4 stops handoff | C5 |
| [portable_mac.zig:855](../../port/espressif/esp/src/hal/radio/ieee802154/portable_mac.zig#L855) ACK drain cutoff | Public SYSTIMER | C1 | C2 before retirement returns | C4 stops handoff | C5 |
| [portable_mac.zig:863](../../port/espressif/esp/src/hal/radio/ieee802154/portable_mac.zig#L863) Peer STOP command timestamp | Public SYSTIMER | C1 | C2 at the handoff's final snapshot | C4 stops handoff | C5 |
| [portable_mac.zig:871](../../port/espressif/esp/src/hal/radio/ieee802154/portable_mac.zig#L871) Entropy word age check | Public SYSTIMER | C1 | C2 before unmask | C3 drops starts | C5 |
| [portable_mac.zig:942](../../port/espressif/esp/src/hal/radio/ieee802154/portable_mac.zig#L942) Timed launch adapter | Public SYSTIMER | C1 or CSL wait rejects stall/skew | C2 after the launch batch | Suppress TX or CCA→TX | C5 |
| [portable_mac.zig:967](../../port/espressif/esp/src/hal/radio/ieee802154/portable_mac.zig#L967) Bench stale-clear delay | Public SYSTIMER | C1 | C2 before retirement returns | C4 stops handoff | C5 |
| [portable_mac.zig:968](../../port/espressif/esp/src/hal/radio/ieee802154/portable_mac.zig#L968) Bench stale-clear traces | Public SYSTIMER | C1 | C2 before retirement returns | C4 stops handoff | C5 |
| [portable_mac.zig:974](../../port/espressif/esp/src/hal/radio/ieee802154/portable_mac.zig#L974) Bench post-clear trace | Public SYSTIMER | C1 | C2 before retirement returns | C4 stops handoff | C5 |
| [portable_mac.zig:1005](../../port/espressif/esp/src/hal/radio/ieee802154/portable_mac.zig#L1005) RX start timestamp | Public SYSTIMER | C1 | C2 at flush or dispatch | C3 drops starts | C5 |
| [portable_mac.zig:1016](../../port/espressif/esp/src/hal/radio/ieee802154/portable_mac.zig#L1016) Bench early RSSI age | Public SYSTIMER (bench) | C1 | C2 at flush or dispatched observation | C3 drops starts | C5 |
| [portable_mac.zig:1025](../../port/espressif/esp/src/hal/radio/ieee802154/portable_mac.zig#L1025) Bench RX start trace | Public SYSTIMER (bench) | C1 | C2 at flush or dispatched observation | C3 drops starts | C5 |
| [portable_mac.zig:1029](../../port/espressif/esp/src/hal/radio/ieee802154/portable_mac.zig#L1029) Bench pre-STOP delay | Public SYSTIMER | C1 | C2 before retirement returns | C4 stops handoff | C5 |
| [portable_mac.zig:1030](../../port/espressif/esp/src/hal/radio/ieee802154/portable_mac.zig#L1030) Bench pre-STOP timestamp | Public SYSTIMER | C1 | C2 before retirement returns | C4 stops handoff | C5 |
| [portable_mac.zig:1033](../../port/espressif/esp/src/hal/radio/ieee802154/portable_mac.zig#L1033) Bench post-STOP timestamp | Public SYSTIMER | C1 | C2 before retirement returns | C4 stops handoff | C5 |
| [portable_mac.zig:1041](../../port/espressif/esp/src/hal/radio/ieee802154/portable_mac.zig#L1041) Bench legacy pending delay | Public SYSTIMER (bench) | C1 | C2 at flush or dispatched observation | C3 drops starts | C5 |
| [portable_mac.zig:1045](../../port/espressif/esp/src/hal/radio/ieee802154/portable_mac.zig#L1045) Bench legacy pending trace | Public SYSTIMER (bench) | C1 | C2 at flush or dispatched observation | C3 drops starts | C5 |
| [portable_mac.zig:1050](../../port/espressif/esp/src/hal/radio/ieee802154/portable_mac.zig#L1050) Bench enhanced ACK delay | Public SYSTIMER (bench) | C1 | C2 at flush or dispatched observation | C3 drops starts | C5 |
| [portable_mac.zig:1054](../../port/espressif/esp/src/hal/radio/ieee802154/portable_mac.zig#L1054) Enhanced ACK deadline | Public SYSTIMER | C1 | C2 at flush or dispatch | C3 drops starts | C5 |
| [portable_mac.zig:1062](../../port/espressif/esp/src/hal/radio/ieee802154/portable_mac.zig#L1062) Bench enhanced ACK Notify trace | Public SYSTIMER (bench) | C1 | C2 at flush or dispatched observation | C3 drops starts | C5 |
| [portable_mac.zig:1087](../../port/espressif/esp/src/hal/radio/ieee802154/portable_mac.zig#L1087) Bench pre-TX trace | Public SYSTIMER (bench) | C1 | C2 at flush or dispatched observation | C3 drops starts | C5 |
| [portable_mac.zig:1090](../../port/espressif/esp/src/hal/radio/ieee802154/portable_mac.zig#L1090) Bench pre-CCA assessment sample | Public SYSTIMER (bench) | C1 | C2 at flush or dispatched observation | C3 drops starts | C5 |
| [portable_mac.zig:1108](../../port/espressif/esp/src/hal/radio/ieee802154/portable_mac.zig#L1108) Bench TX launch trace | Public SYSTIMER (bench) | C1 | C2 at flush or dispatched observation | C3 drops starts | C5 |
| [portable_mac.zig:1122](../../port/espressif/esp/src/hal/radio/ieee802154/portable_mac.zig#L1122) Bench pre-ED assessment sample | Public SYSTIMER (bench) | C1 | C2 at flush or dispatched observation | C3 drops starts | C5 |
| [portable_mac.zig:1126](../../port/espressif/esp/src/hal/radio/ieee802154/portable_mac.zig#L1126) Entropy arm start | Public SYSTIMER | C1 | C2 at flush or dispatch | C3 drops starts | C5 |
| [portable_mac.zig:1133](../../port/espressif/esp/src/hal/radio/ieee802154/portable_mac.zig#L1133) Bench ED launch trace | Public SYSTIMER (bench) | C1 | C2 at flush or dispatched observation | C3 drops starts | C5 |
| [portable_mac.zig:1153](../../port/espressif/esp/src/hal/radio/ieee802154/portable_mac.zig#L1153) Bench compare trial target | Public SYSTIMER (bench) | C1 | C2 at flush or dispatched observation | C3 drops starts | C5 |
| [portable_mac.zig:1388](../../port/espressif/esp/src/hal/radio/ieee802154/portable_mac.zig#L1388) Bench reset retirement trace | Public SYSTIMER | C1 | C2 before retirement returns | C4 stops handoff | C5 |
| [portable_mac.zig:1445](../../port/espressif/esp/src/hal/radio/ieee802154/portable_mac.zig#L1445) Bench delay deadline | Public SYSTIMER (bench) | C1 | C2 at flush or dispatched observation | C3 drops starts | C5 |
| [portable_mac.zig:1446](../../port/espressif/esp/src/hal/radio/ieee802154/portable_mac.zig#L1446) Bench delay wait | Public SYSTIMER (bench) | C1 | C2 at flush or dispatched observation | C3 drops starts | C5 |
| [portable_mac.zig:1452](../../port/espressif/esp/src/hal/radio/ieee802154/portable_mac.zig#L1452) Bench raw-state trace sample | Public SYSTIMER (bench) | C1 | C2 at flush or dispatched observation | C3 drops starts | C5 |
| [portable_mac.zig:1460](../../port/espressif/esp/src/hal/radio/ieee802154/portable_mac.zig#L1460) Bench assessment inactive sample | Public SYSTIMER (bench) | C1 | C2 at flush or dispatched observation | C3 drops starts | C5 |
| [portable_mac.zig:1474](../../port/espressif/esp/src/hal/radio/ieee802154/portable_mac.zig#L1474) Bench assessment initial upper bound | Public SYSTIMER (bench) | C1 | C2 at flush or dispatched observation | C3 drops starts | C5 |
| [portable_mac.zig:1501](../../port/espressif/esp/src/hal/radio/ieee802154/portable_mac.zig#L1501) Bench chained CCA pre-event sample | Public SYSTIMER (bench) | C1 | C2 at flush or dispatched observation | C3 drops starts | C5 |
| [portable_mac.zig:1504](../../port/espressif/esp/src/hal/radio/ieee802154/portable_mac.zig#L1504) Bench chained CCA post-event sample | Public SYSTIMER (bench) | C1 | C2 at flush or dispatched observation | C3 drops starts | C5 |
| [portable_mac.zig:1516](../../port/espressif/esp/src/hal/radio/ieee802154/portable_mac.zig#L1516) Bench assessment poll upper bound | Public SYSTIMER (bench) | C1 | C2 at flush or dispatched observation | C3 drops starts | C5 |
| [portable_mac.zig:1521](../../port/espressif/esp/src/hal/radio/ieee802154/portable_mac.zig#L1521) Bench compare inspection deadline | Public SYSTIMER (bench) | C1 | C2 at flush or dispatched observation | C3 drops starts | C5 |
| [portable_mac.zig:1524](../../port/espressif/esp/src/hal/radio/ieee802154/portable_mac.zig#L1524) Bench compare inspection wait | Public SYSTIMER (bench) | C1 | C2 at flush or dispatched observation | C3 drops starts | C5 |
| [portable_mac.zig:1538](../../port/espressif/esp/src/hal/radio/ieee802154/portable_mac.zig#L1538) Bench compare event timestamp | Public SYSTIMER (bench) | C1 | C2 at flush or dispatched observation | C3 drops starts | C5 |
| [portable_mac.zig:1554](../../port/espressif/esp/src/hal/radio/ieee802154/portable_mac.zig#L1554) Bench SFD bracket mask start | Public SYSTIMER | C1 | C2 before unmask | C3 drops starts | C5 |
| [portable_mac.zig:1557](../../port/espressif/esp/src/hal/radio/ieee802154/portable_mac.zig#L1557) Bench SFD bracket lower sample | Public SYSTIMER | C1 | C2 before unmask | C3 drops starts | C5 |
| [portable_mac.zig:1560](../../port/espressif/esp/src/hal/radio/ieee802154/portable_mac.zig#L1560) Bench SFD bracket upper sample | Public SYSTIMER | C1 | C2 before unmask | C3 drops starts | C5 |
| [portable_mac.zig:1565](../../port/espressif/esp/src/hal/radio/ieee802154/portable_mac.zig#L1565) Bench SFD bracket hold | Public SYSTIMER | C1 | C2 before unmask | C3 drops starts | C5 |
| [portable_mac.zig:1571](../../port/espressif/esp/src/hal/radio/ieee802154/portable_mac.zig#L1571) Bench SFD bracket mask end | Public SYSTIMER | C1 | C2 before unmask | C3 drops starts | C5 |
| [portable_mac.zig:1579](../../port/espressif/esp/src/hal/radio/ieee802154/portable_mac.zig#L1579) Shared executor cutoff check | Public SYSTIMER | C1 | C2 at flush or dispatch | C3 drops starts | C5 |
| [portable_mac.zig:1645](../../port/espressif/esp/src/hal/radio/ieee802154/portable_mac.zig#L1645) TIMER0 and TIMER1 arm | Public SYSTIMER | C1 | C2 at flush or dispatch | C3 drops starts | C5 |
| [portable_mac.zig:1688](../../port/espressif/esp/src/hal/radio/ieee802154/portable_mac.zig#L1688) Bench software-busy trace | Public SYSTIMER (bench) | C1 | C2 at flush or dispatched observation | C3 drops starts | C5 |
| [portable_mac.zig:1695](../../port/espressif/esp/src/hal/radio/ieee802154/portable_mac.zig#L1695) Bench generic trace timestamp | Public SYSTIMER (bench) | C1 | C2 at flush or dispatched observation | C3 drops starts | C5 |
| [portable_mac.zig:1699](../../port/espressif/esp/src/hal/radio/ieee802154/portable_mac.zig#L1699) Bench ACK write timestamp | Public SYSTIMER (bench) | C1 | C2 at flush or dispatched observation | C3 drops starts | C5 |
| [ieee802154_admission.zig:65](../../port/espressif/esp/src/hal/radio/ieee802154_admission.zig#L65) Lifecycle mailbox submit deadline | Raw coex SYSTIMER | Snapshot timeout | Coex deadline rule | Nothing submitted; the call returns the clock error | Coex lifecycle |
| [ieee802154_admission.zig:72](../../port/espressif/esp/src/hal/radio/ieee802154_admission.zig#L72) Lifecycle mailbox collect | Raw coex SYSTIMER | Snapshot timeout | Coex deadline rule | A queued request expires and the call returns Timeout | Coex lifecycle |
| [ieee802154_admission.zig:88](../../port/espressif/esp/src/hal/radio/ieee802154_admission.zig#L88) Lifecycle owner accept | Raw coex SYSTIMER | Snapshot timeout | Coex deadline rule | A queued request is cancelled unrun | Coex lifecycle |
| [ieee802154_coex.zig:264](../../port/espressif/esp/src/hal/radio/ieee802154_coex.zig#L264) Raw coex clock adapter | Raw coex SYSTIMER | Snapshot timeout | Coex deadline rule | Coex error or panic | Coex lifecycle |
| [ieee802154_coex.zig:427](../../port/espressif/esp/src/hal/radio/ieee802154_coex.zig#L427) BLE park lock time | Raw coex SYSTIMER | Snapshot timeout | Coex deadline rule | Coex error or panic | Coex lifecycle |
| [ieee802154_coex.zig:453](../../port/espressif/esp/src/hal/radio/ieee802154_coex.zig#L453) BLE NPL delay admission | Raw coex SYSTIMER | Snapshot timeout | Coex deadline rule | Coex error or panic | Coex lifecycle |
| [ieee802154_coex.zig:473](../../port/espressif/esp/src/hal/radio/ieee802154_coex.zig#L473) BLE NPL wait | Raw coex SYSTIMER | Snapshot timeout | Coex deadline rule | Coex error or panic | Coex lifecycle |
| [ieee802154_coex.zig:525](../../port/espressif/esp/src/hal/radio/ieee802154_coex.zig#L525) Coex lock admission | Raw coex SYSTIMER | Snapshot timeout | Coex deadline rule | Coex error or panic | Coex lifecycle |
| [ieee802154_coex.zig:658](../../port/espressif/esp/src/hal/radio/ieee802154_coex.zig#L658) Common release clock | Raw coex SYSTIMER | Snapshot timeout | Coex deadline rule | Coex error or panic | Coex lifecycle |
| [ieee802154_coex.zig:732](../../port/espressif/esp/src/hal/radio/ieee802154_coex.zig#L732) K hook and ordinary coex time callback | K hook SYSTIMER | Invalid or backward sample, or poll budget | C2 for a clock fault | Local sentinel sends hook to STOP | C5 for a clock fault |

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
  slot for the next service unless the handoff cancels TX. A verified STOP
  snapshot leaves the continuation latch for service or cancellation.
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
  on the retiring arm is a deadline failure.
  Retain verified flags through later retirement faults. Cases: `precedence/own_ack_reject`,
  `precedence/own_ack_abort`, `precedence/own_ack_stop_verified`, `precedence/own_ack_fault`,
  `C6 STOP retires an enhanced ACK wait before software notifies the MAC`.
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
- **Measurement (M).** ED_ABORT or ED_COEX_REJECT ends with Aborted and suppresses ED_DONE.
  Commanded ED STOP preserves an earned result or publishes Aborted. Unknown or uncommanded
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
| ED_DONE | Stale (`E/ed_end/D`) | Stale (`E/ed_end/I`) | Stale (`E/ed_end/R`) | Stale (`E/ed_end/B`) | Stale (`E/ed_end/A`) | Disabled for chained CCA; MAC owns launch (`E/ed_end/C`) | Stale (`E/ed_end/T`) | Stale (`E/ed_end/W`) | Measurement precedence; publish peak or clear (`E/ed_end/M`) | After reading peak/clear; before another assessment |
| MAC TIMER0 compare | Stale (`E/deadline/D`) | Stale (`E/deadline/I`) | Expire response; finish owned frame or close quiet RX (`E/deadline/R`) | Assess current owner; charge busy or start CCA (`E/deadline/B`) | Expire response or charge busy; finish ACK (`E/deadline/A`) | Stale (`E/deadline/C`) | Stale (`E/deadline/T`) | Stale; MAC owns sender wait (`E/deadline/W`) | Stale (`E/deadline/M`) | Mask, acknowledge and clear old role before arming next |
| MAC TIMER1 terminal deadline | Ignore isolated timer (`E/watchdog/D`) | Stale (`E/watchdog/I`) | Fault missing owned RX terminal (`E/watchdog/R`) | Fault missing owned RX terminal (`E/watchdog/B`) | Fault missing ACK terminal (`E/watchdog/A`) | Fault missing assessment or TX progress; apply ACK-wait result if reached (`E/watchdog/C`) | Fault missing TX terminal; apply ACK-wait result if reached (`E/watchdog/T`) | Retire a missing ACK outcome through verified STOP. Resolve no-ACK or retry after retirement. Settle any earned match first (`E/watchdog/W`) | Fault missing measurement terminal (`E/watchdog/M`) | Settle surviving completions first; clear retired role before rearm |
| Latch at foreground handoff | Isolate stale IRQ (`E/boundary/D`) | Verify retirement and clear stale bits before launch (`E/boundary/I`) | Apply quiet commitment, then reconcile STOP snapshot (`E/boundary/R`) | Apply quiet commitment or charge busy assessment (`E/boundary/B`) | Service ACK; Busy for disruptive admission (`E/boundary/A`) | Settle CCA and TX/peer evidence after STOP (`E/boundary/C`) | Settle TX/peer evidence after STOP (`E/boundary/T`) | Settle old ACK outcome after STOP (`E/boundary/W`) | Settle measurement after STOP (`E/boundary/M`) | Clear consumed snapshot bits, then clear stale bits before rearm |
| Software work/wake | Ignore isolated source (`E/wake/D`) | Resolve then notify (`E/wake/I`) | Resolve then notify (`E/wake/R`) | Resolve then notify (`E/wake/B`) | Resolve then notify (`E/wake/A`) | Resolve then notify (`E/wake/C`) | Resolve then notify (`E/wake/T`) | Resolve then notify (`E/wake/W`) | Resolve then notify (`E/wake/M`) | Save logical wake before clearing software source; consume at delivery |

Enable only the named MAC event bits per arm. Keep abort-reason masks appropriate to the arm,
including CRC/filter and restart when recovery needs them. CLK_MATCH and unrelated phase
events stay disabled. Initially enable both producers' routes for an autonomous transition.
In A keep RX_SFD and RX_DONE enabled through the STOP snapshot so a missed
post-ACK bound remains observable. In W disable the departing TX routes while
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
delivers exactly the results of a client-called Sleep. A client that still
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

| Call | D | I | R | B | A | C | T | W | M |
| --- | --- | --- | --- | --- | --- | --- | --- | --- | --- |
| Radio.init | Run (`F/init/D`) | Busy (`F/init/I`) | Busy (`F/init/R`) | Busy (`F/init/B`) | Busy (`F/init/A`) | Busy (`F/init/C`) | Busy (`F/init/T`) | Busy (`F/init/W`) | Busy (`F/init/M`) |
| Radio.deinit | Run Deinit guard and Close (`F/deinit/D`) | Run Deinit guard and Close (`F/deinit/I`) | Run Deinit guard and Close (`F/deinit/R`) | Run Deinit guard and Close (`F/deinit/B`) | Run Deinit guard and Close (`F/deinit/A`) | Run Deinit guard and Close (`F/deinit/C`) | Run Deinit guard and Close (`F/deinit/T`) | Run Deinit guard and Close (`F/deinit/W`) | Run Deinit guard and Close (`F/deinit/M`) |
| Radio.ieee802154_radio | Run masked observation without settlement (`F/view/D`) | Run masked observation without settlement (`F/view/I`) | Run masked observation without settlement (`F/view/R`) | Run masked observation without settlement (`F/view/B`) | Run masked observation without settlement (`F/view/A`) | Run masked observation without settlement (`F/view/C`) | Run masked observation without settlement (`F/view/T`) | Run masked observation without settlement (`F/view/W`) | Run masked observation without settlement (`F/view/M`) |
| enable | Run verified Enable (`F/enable/D`) | Settle without restart; HardwareFault on fault (`F/enable/I`) | Settle without restart; HardwareFault on fault (`F/enable/R`) | Settle without restart; HardwareFault on fault (`F/enable/B`) | Settle without restart; HardwareFault on fault (`F/enable/A`) | Settle without restart; HardwareFault on fault (`F/enable/C`) | Settle without restart; HardwareFault on fault (`F/enable/T`) | Settle without restart; HardwareFault on fault (`F/enable/W`) | Settle without restart; HardwareFault on fault (`F/enable/M`) |
| disable | Run no-op (`F/disable/D`) | Run bounded Close; seal (`F/disable/I`) | Run bounded Close; seal (`F/disable/R`) | Run bounded Close; seal (`F/disable/B`) | Run bounded Close; seal (`F/disable/A`) | Run bounded Close; seal (`F/disable/C`) | Run bounded Close; seal (`F/disable/T`) | Run bounded Close; seal (`F/disable/W`) | Run bounded Close; seal (`F/disable/M`) |
| sleep | InvalidState (`F/sleep/D`) | Run no-op (`F/sleep/I`) | Run bounded Close; sleep (`F/sleep/R`) | Run bounded Close; sleep (`F/sleep/B`) | Run bounded Close; sleep (`F/sleep/A`) | Run bounded Close; sleep (`F/sleep/C`) | Run bounded Close; sleep (`F/sleep/T`) | Run bounded Close; sleep (`F/sleep/W`) | Run bounded Close; sleep (`F/sleep/M`) |
| receive | InvalidState (`F/receive/D`) | Run (`F/receive/I`) | Run renewal or quiet retune; Busy for owned RX (`F/receive/R`) | Busy (`F/receive/B`) | Renew live response; Busy for a retune or conflicting renewal (`F/receive/A`) | Busy (`F/receive/C`) | Busy (`F/receive/T`) | Busy (`F/receive/W`) | Busy (`F/receive/M`) |
| receive_at (null) | Unsupported (`F/receive_at/D`) | Unsupported (`F/receive_at/I`) | Unsupported (`F/receive_at/R`) | Unsupported (`F/receive_at/B`) | Unsupported (`F/receive_at/A`) | Unsupported (`F/receive_at/C`) | Unsupported (`F/receive_at/T`) | Unsupported (`F/receive_at/W`) | Unsupported (`F/receive_at/M`) |
| transmit | InvalidState (`F/tx/D`) | Run admission; Busy if preflight finds owner or capacity unavailable (`F/tx/I`) | Run admission; Busy if preflight finds owner or capacity unavailable (`F/tx/R`) | Busy (`F/tx/B`) | Busy (`F/tx/A`) | Busy (`F/tx/C`) | Busy (`F/tx/T`) | Busy (`F/tx/W`) | Busy (`F/tx/M`) |
| energy_scan | InvalidState (`F/scan/D`) | Snapshot explicit channel on admission; Busy for conflicting guard (`F/scan/I`) | Busy for owned RX or unavailable credit; snapshot explicit channel on admission (`F/scan/R`) | Busy (`F/scan/B`) | Busy (`F/scan/A`) | Busy (`F/scan/C`) | Busy (`F/scan/T`) | Busy (`F/scan/W`) | Busy (`F/scan/M`) |
| cca | InvalidState (`F/cca/D`) | Snapshot logical channel on admission; Busy for conflicting guard (`F/cca/I`) | Busy for owned RX or unavailable credit; snapshot logical channel on admission (`F/cca/R`) | Busy (`F/cca/B`) | Busy (`F/cca/A`) | Busy (`F/cca/C`) | Busy (`F/cca/T`) | Busy (`F/cca/W`) | Busy (`F/cca/M`) |
| rssi | InvalidState (`F/rssi/D`) | InvalidState (`F/rssi/I`) | Run on a settled reserved arm; InvalidState if absent, starved or unsettled (`F/rssi/R`) | Run on a settled listening arm; InvalidState if absent, starved or unsettled (`F/rssi/B`) | Busy (`F/rssi/A`) | InvalidState (`F/rssi/C`) | InvalidState (`F/rssi/T`) | InvalidState (`F/rssi/W`) | InvalidState (`F/rssi/M`) |
| capabilities, now_us, state, receive_sensitivity, get_promiscuous, get_tx_power, get_cca_threshold | Run masked observation without settlement (`F/obs/D`) | Run masked observation without settlement (`F/obs/I`) | Run masked observation without settlement (`F/obs/R`) | Run masked observation without settlement (`F/obs/B`) | Run masked observation without settlement (`F/obs/A`) | Run masked observation without settlement (`F/obs/C`) | Run masked observation without settlement (`F/obs/T`) | Run masked observation without settlement (`F/obs/W`) | Run masked observation without settlement (`F/obs/M`) |
| fault_pending | Run masked observation without settlement (`F/fault/D`) | Run masked observation without settlement (`F/fault/I`) | Run masked observation without settlement (`F/fault/R`) | Run masked observation without settlement (`F/fault/B`) | Run masked observation without settlement (`F/fault/A`) | Run masked observation without settlement (`F/fault/C`) | Run masked observation without settlement (`F/fault/T`) | Run masked observation without settlement (`F/fault/W`) | Run masked observation without settlement (`F/fault/M`) |
| poll in both modes | Run drain/preserve semantics (`F/poll/D`) | Run drain/preserve semantics (`F/poll/I`) | Run drain/preserve semantics (`F/poll/R`) | Run drain/preserve semantics (`F/poll/B`) | Run drain/preserve semantics (`F/poll/A`) | Run drain/preserve semantics (`F/poll/C`) | Run drain/preserve semantics (`F/poll/T`) | Run drain/preserve semantics (`F/poll/W`) | Run drain/preserve semantics (`F/poll/M`) |
| set_notify | Run exclusive wake registration (`F/notify/D`) | Run exclusive wake registration (`F/notify/I`) | Run exclusive wake registration (`F/notify/R`) | Run exclusive wake registration (`F/notify/B`) | Run exclusive wake registration (`F/notify/A`) | Run exclusive wake registration (`F/notify/C`) | Run exclusive wake registration (`F/notify/T`) | Run exclusive wake registration (`F/notify/W`) | Run exclusive wake registration (`F/notify/M`) |
| set_pan_id, set_short_address, set_extended_address, set_pan_coordinator, set_promiscuous, set_tx_power, set_cca_threshold, set_rx_on_when_idle | Run (`F/settings/D`) | Publish or run explicit true startup (`F/settings/I`) | Apply Settings publication, including armed true no-op (`F/settings/R`) | Apply Settings publication, including armed true no-op (`F/settings/B`) | Apply Settings publication (`F/settings/A`) | Run publish for next data arm (`F/settings/C`) | Run publish for next data arm (`F/settings/T`) | Run publish for next data arm (`F/settings/W`) | Run publish for next data arm (`F/settings/M`) |
| set_src_match_enabled, add_src_match, remove_src_match, clear_src_match | Run (`F/match/D`) | Run (`F/match/I`) | Publish for next arm if owned; otherwise run quiet close and rearm if listening (`F/match/R`) | Publish for next arm if owned; otherwise run quiet close and rearm if listening (`F/match/B`) | Publish for next arm (`F/match/A`) | Run publish for next data arm (`F/match/C`) | Run publish for next data arm (`F/match/T`) | Run publish for next data arm (`F/match/W`) | Run publish for next data arm (`F/match/M`) |
| set_deliver_bad_fcs (null) | Unsupported (`F/bad_fcs/D`) | Unsupported (`F/bad_fcs/I`) | Unsupported (`F/bad_fcs/R`) | Unsupported (`F/bad_fcs/B`) | Unsupported (`F/bad_fcs/A`) | Unsupported (`F/bad_fcs/C`) | Unsupported (`F/bad_fcs/T`) | Unsupported (`F/bad_fcs/W`) | Unsupported (`F/bad_fcs/M`) |
| receive_blocking, transmit_blocking, energy_scan_blocking, cca_blocking | Aborted with sticky fault, else InvalidState; preserve backlog (`F/wrap/D`) | Run (`F/wrap/I`) | Run (`F/wrap/R`) | Run (`F/wrap/B`) | Run (`F/wrap/A`) | Run (`F/wrap/C`) | Run (`F/wrap/T`) | Run (`F/wrap/W`) | Run (`F/wrap/M`) |

An init row applies to the singleton as well as the handle: a second claim in D also returns
Busy and cannot touch the incumbent. An installed D handle may stage settings, register
the hook and drain. Unowned setters return
InvalidState when typed, and leave state unchanged when void. An unowned query returns Disabled,
no backlog, or a static/default value as appropriate. Initialize channel 11, ACK power 0 dBm,
energy CCA threshold −75 dBm and idle receive policy true. Enable starts quiescent;
Receive or an explicit idle-policy start arms RX. Report the effective quantized TX power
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
| SFD timestamp | Read EVENT_STATUS, order the peripheral reads, then sample the public clock in interrupt, foreground and retirement service. This is a post-observation service sample in the clock's whole-microsecond units. Use it as an end-of-SFD estimate for RX_SFD_DONE or TX_SFD_DONE. For valid data RX END without an SFD sample, subtract PHR length × 32 µs at END service per C10. For valid TX_DONE or a STOP with MAC status proving TX started without an SFD sample, subtract the remaining on-air time from SFD end to FCS end, (1 + PHR length) × 32 µs, at TX_DONE service. Saturate at the clock origin. These are estimates with service latency, including the synchronous STOP wait, and clock quantization. | Vendor `esp_ieee802154_dev.c:ieee802154_isr` RX SFD branch; `soc/{esp32c6,esp32h2}/register/soc/ieee802154_reg.h` (ETM definitions); TRM ETM chapters above | No fixed correction or hardware capture. SFD times are metadata only. ACK eligibility, ACK timeout, response expiry and backoff use hardware sequencers or timers |
| Quiet RX commitment | Qualify ≤40 µs on C6 and H2 from before the initial status read through the first idle process readback after STOP. The bench captures both endpoints without verbose tracing between them. | IEEE §§6.3, 6.4.1, 6.5.3.2, 7.2.1 (one PHR octet and two FCS octets at 32 µs/octet, at least 96 µs after SFD before counting the MAC header). 40 µs is the port's design budget on both chips. | A reception starting after the guard cannot earn an RX result or ACK before STOP. Verify RX status leaves RECEIVE_SFD early enough to protect an already started frame and that already earned END remains visible. |
| Post-ACK ISR entry allowance | Reserve 64 µs (`ack_stop_irq_entry_budget_us`) from the terminal to the service clock sample. This design allowance covers masking, ISR entry and clock uncertainty. | `bench_sfd_service_latency` tests the full SFD latch-to-service bound with mask intervals through 32 µs and competing IRQ load. | SFD is the observable proxy. Add the allowance to the measured terminal-sample-to-write time. The terminal has no hardware timestamp. |
| Post-ACK STOP commitment | Require less than 192 µs from ACK completion or loss to effective STOP, including interrupt latency and register setup. Allow 12 × 16 µs = 192 µs for the next exchange’s turnaround or short interframe spacing. Counting four preamble octets, one SFD octet, one PHR octet and a conservative minimum of one frame-control octet and two FCS octets gives RX_DONE no earlier than 192 + (4 + 1 + 1 + 1 + 2) × 32 = 480 µs for a frame following that gap. | [IEEE Std 802.15.4-2020](https://standards.ieee.org/ieee/802.15.4/7029/) §§7.2, 7.3.5, 10.1.4, 12.1, 12.3.3, 12.3.6 and Table 11-1 | Retire before the earliest next preamble in that exchange. Immediately after the STOP write, check that elapsed time since the service sample plus the ISR entry allowance is less than 192 µs. Check quiescence independently. Fault on any sampled successor RX evidence. |
| Immediate ACK and Pending | 12 symbols = 192 µs from FCS end to ACK preamble. Require `L < 192 µs − RX_DONE lag − setup lead − guard` for legacy Pending and separately for v2 DMA/notify. GAP-turnaround. | IEEE §§6.4.1, 7.5.6.4.2; vendor `esp_ieee802154_dev.c:isr_handle_rx_done`, `esp_ieee802154_ack.c:ieee802154_ack_config_pending_bit` | MAC launches legacy ACK and times the v2 response after generation notify |
| Peer ACK RX readiness | Peer preamble can start 192 µs after TX END. MAC turnaround must be ready by then. No foreground or ISR switch. GAP-turnaround. | IEEE §7.5.6.4.2; vendor `esp_ieee802154_dev.c:tx_init`, `isr_handle_tx_done` | Bind ACK DMA and `HW_AUTO_ACK_RX_EN` before launch |
| Legacy sender ACK wait | Program ACK_TIMEOUT=54 symbols (864 µs). The MAC waits for peer ACK after data TX and reports RX_ACK_TIMEOUT by TX_ABORT. | IEEE §7.4.2 Table 86 and Eq. (13), §7.5.6.4.3; vendor `ieee802154_common_ll.h:ieee802154_ll_set_ack_timeout`, `esp_ieee802154_dev.c:isr_handle_tx_abort` | Treat valid ACK_RX_DONE as hardware completion inside the programmed wait |
| Enhanced sender ACK wait | Program 282 symbols (4512 µs). Budget 400 µs from TX_DONE service through ACK SFD service, 4096 µs for the remaining longest PPDU and one symbol for completion. | IEEE §§6.3, 6.4.1, 7.2.2.3, 7.5.6.4; vendor v5.5.1 `esp_ieee802154.c:esp_ieee802154_set_ack_timeout` rounds up to symbols. The C6 turnaround capture shows the old 279-symbol wait expiring after the SFD of a good-FCS 125-byte ACK and before ACK_RX_DONE. | Support full-size enhanced ACKs. GAP-turnaround checks hardware waits and the cutoff. The host matrix also checks co-latched timeout and completion. |
| CSMA backoff and CCA | Slot 20 symbols = 320 µs. BE=3 through 5, delay 0–9920 µs. Backoffs 0–5, retries 0–7. CCA programs 8 symbols = 128 µs, using vendor CCA_DETECTION_TIME. Qualify standalone process occupancy separately. | IEEE §§6.9.9, 7.4.1–7.4.2, 7.5.1.4; vendor `esp_ieee802154_dev.c:ieee802154_transmit_internal`, `ieee802154_cca` | TIMER0 gives slot due. Require quiet-slot `L + STOP + CCA lead < 320 µs`. Resolve owner by live status and latches at service |
| Standalone ED/CCA process occupancy | C6 `bench_cca_ed/cca_quiet` and `cca_occupied_sample` bracketed ED_PROC occupancy at 214–229 µs with 128 µs programmed. `bench_cca_ed/ed_peak` bracketed 40,082–40,097 µs with 40,000 µs programmed. Bench acceptance places the whole occupancy bracket within programmed time − 8 µs to programmed time + 112 µs, with at most 24 µs bracket width. | ESP-IDF v6.1.1 `soc/{esp32c6,esp32h2}/register/soc/ieee802154_reg.h:IEEE802154_ED_PROC` specifies the process flag. The limits qualify flag occupancy and include measurement margin. | Keep the programmed symbol counts and the conservative ED/CCA watchdog ramp allowance. Recheck occupancy with the pre-command inactive sample on C6 and H2. The standalone flag does not yet qualify the chained assessment interval. |
| Ramp and rearm | Vendor scheduled-start leads RX 146 µs, TX 98 µs, CCA→TX 256 µs. GAP-ramp verifies readiness and retirement bounds. | Vendor `esp_ieee802154_dev.h:IEEE802154_{RX,TX,ED_TRIG_TX}_RAMPUP_TIME_US`, `esp_ieee802154_dev.c:next_operation`; IEEE §§7.4.1, 7.5.1.3, 7.5.6.3 | Require `L + retire + RX-ready` before the earliest next legal preamble including applicable IFS or data response |
| Response window | Arm TIMER0 for 100 ms at service of matching Pending ACK_RX_DONE. The delay from ACK END to arming is service latency. | [Portable timing policy](ieee802154.md#5-timing-budget), IEEE §7.5.6.3 and vendor `esp_ieee802154_timer.c:ieee802154_timer0_fire_at` | Expiry retires the window continuation. The reserved active arm keeps its data and ACK |
| Timeout register and ED argument | ACK field u16 × 16 µs, range 16–1,048,560 µs for positive settings. ED field 24 bits in 16 µs symbols, LL argument u16. Keep duration input within 1–65535 µs and reject any converted value that exceeds a verified backend bound or leaves no terminal guard. | Vendor `soc/{esp32c6,esp32h2}/register/soc/ieee802154_reg.h:IEEE802154_{ACK_TIMEOUT,ED_SCAN_DURATION}`, `ieee802154_common_ll.h:ieee802154_ll_set_ed_duration`, v5.5.1 `esp_ieee802154.c:esp_ieee802154_set_ack_timeout` | Round waits and ED up to whole symbols before budgeting the watchdog. Standalone ED selects MAX; CCA selects the configured assessment mode and threshold. |
| MAC compares | TIMER0/1 use relative µs and u32 thresholds. Limit positive deltas to 2³¹−1 µs. Stop and clear the old compare before programming its next role. | Vendor `esp_ieee802154_timer.c:ieee802154_timer{0,1}_fire_at` and `is_target_time_expired` | Service an already-due role in software. Both overflows reach the MAC IRQ. |
| Public clock | C6 and H2 SYSTIMER unit 0, 52 bits at 16 MHz. Wrap interval 2⁴⁸ µs. | C6 TRM §13, H2 TRM §12 and ESP-IDF `esp_hw_support/port/esp32h2/systimer.c` (32 MHz XTAL / 2) | Extend wrap within half the counter range. Use for public time, SFD metadata and synchronous checks. |
| Queuing and copy budgets | 16 FIFO descriptors, TX reserves at most 9 (8 starts and 1 terminal), measurement 1 and reserved RX 1. Keep one extra descriptor in escrow while a held poll head lends its credit to a recovery arm. Commit that head only after settling rearm evidence. Use 17 aligned 128-byte data result slots for queued/reserved RX and one borrowed result, plus one 128-byte MAC data RX buffer. Use two private sender-ACK RX slots so one can remain borrowed across a new TX. A matched ACK slot travels with its terminal. Separate 128-byte TX and outgoing ACK slots never serve as RX storage. | Software sizing and portable event/borrow contract | RX_DONE service copies at most 125 bytes before ACK setup. Include that copy in the GAP-turnaround budget. Capacity and DMA tests include co-latched RX, start and terminal, and cover foreground staging and cache-off dispatch. |

#### Terminal deadline arming

Use TIMER1 for these waits. Program it before issuing a producer command, or when accepting
SFD/END evidence for the next wait. Clear the previous role before rearming. Keep the RX or ACK deadline while its phase drains.
Switch to the STOP role only when issuing STOP.
Use surviving terminal evidence before an expired compare. With no terminal at the deadline,
record a sticky fault and retire the operation, except for the peer ACK timeout below, which every chip handles with the software peer watchdog.
TIMER1 remains off in enabled idle and quiet
RX. For SYSTIMER failure, see the [clock-fault rule](#clock-fault-rule).

Use a 320 µs service guard `G` as a design budget (one IEEE backoff unit). GAP-watchdog verifies
it covers worst-case status visibility and masked/IRQ service. Vendor launch offsets in the
timing table are provisional upper bounds until GAP-ramp passes. Save one watchdog launch
origin from SYSTIMER before issuing TX. Program remaining deltas from that origin for
C/T using a fresh clock read. Anchor W to the first serviced TX_DONE, since the MAC
starts its ACK wait at the end of data TX. These deadlines are only for terminal recovery.
A co-latched transition retires only the old compare role. Arm only the surviving wait.

| Wait | Arm point | Deadline budget | On expiry |
| --- | --- | --- | --- |
| Receiving frame in R/B | First SFD or current-RX status observation | 4096 µs (PHR + full PSDU after SFD) + G | Fault if no END or classified abort |
| Our ACK in A | Accepted RX_DONE before v2 notify; legacy auto-ACK already enabled. | 192 µs + at most 4256 µs ACK airtime + G | Fault if no ACK terminal; publish reserved RX with verified flags |
| CCA→TX in C | Before CCA_TX_START | 256 µs launch lead + 4256 µs maximum PPDU airtime + G | Fault if no valid TX_DONE or classified CCA abort within the assessment and transmission bound. A missing TX SFD cannot fault a transmission within that bound |
| Data TX in T | Before direct TX_START or on CCA TX SFD replay | From launch: (98 µs direct or 256 µs chained lead) + PPDU airtime + G | Fault if no TX_DONE or classified abort |
| ACK wait in W | On TX_DONE replay | From first serviced TX_DONE: MAC ACK wait + G | Issue STOP and settle its final snapshot. Verified retirement without a match earns no ACK or a retry. A candidate never extends the bound |
| Peer watchdog during Close | Keep any observed expiry. Otherwise sample immediately before the STOP write against the original compare | MAC TIMER1 and SYSTIMER service clock | Preserve a valid co-latched ACK after the STOP, verified or not. An unverified STOP then faults with `radio_timeout`, or under C4 with the clock's fault. Sleep, Disable and Deinit suppress retry and new receive admission |
| ED/CCA in M | Before ED_START | 146 µs + (ED duration or 128 µs CCA) + G | Fault if no ED_DONE or classified abort |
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
| IEEE §§7.2.2.3, 7.5.6.4 | Legacy RX ACK has exact legacy shape and matching DSN. Version 2 uses sequence or suppressed-sequence address correlation and valid IE structure. Raw security stays opaque in the portable view. Only correlated CRC-good ACKs completed by the MAC wait qualify. Ordinary filtered RX rejects unsolicited ACKs. | `wire/ack_identity_and_deadline` |
| IEEE §§7.2.4, 7.5.8, 7.6 | Bound IE parsing. Preserve opaque secured MPDUs and their MIC. Generate only minimal unsecured v2 ACKs. | `wire/secured_and_ie` and existing `header.zig` fixtures |
| IEEE §§7.3.4, 7.5.6.3 | Use known or possible Data Request and short/extended source-match policy for Pending. With idle RX disabled, a matching eligible Pending ACK to a Data Request opens response RX. Window frames never consume a deferred renewal. | `wire/pending_response` |
| IEEE §§7.4.1–7.4.2, 7.5.1.4, 7.5.6.4.3 | Unslotted CSMA resets NB and BE each attempt, saturates BE and uses post-increment exhaustion. Zero budget performs one immediate CCA. CCA-off ignores backoffs. Only no-ACK retries spend retry budget. | `wire/csma_retry` |
| IEEE §§6.8.3.4, 6.9.7, 6.9.9 | Standalone ED reports peak dBm. CCA uses configured energy/carrier mode and reports clear=true. RSSI reads the current settled arm without consuming packet evidence. | `wire/peak_cca_rssi` |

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
- **Filtering and measurements.** Use the IDF single-PAN hardware filter and PAN coordinator bit.
  nRF filters in software and retains FCS. The portable scan selects `IEEE802154_ED_SAMPLE_MAX`
  rather than IDF's default average. IDF timed operations use TIMER0/TIMER1 ETM launches.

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
   committed. Check credit, lease, startup and rollback on failure. With true already
   committed and RX armed, expect success without a new generation, STOP or RX_START.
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
C/T/W, and peak/clear for standalone ED/CCA in M. A drains before STOP. Check that its completion is published once and its later latch is stale.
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
  old generation and sticky fault on failure. Repeat true with RX already armed
  and require no generation change, STOP or rearm.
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
  deadline arming for a resolved wait.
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
| `bench_turnaround` (GAP-turnaround) | Air turnaround, RX_DONE-to-Pending and v2-notify margin, peer RX readiness, and MAC ACK cutoff | Report actual spacing against the 192 µs nominal turnaround. The C6 bench allows one symbol of guard at zero injected delay and locates the delay at which air timing exceeds that limit. The hardware receives the longest valid v2 ACK and expires missing ACKs at the normal 54- and 282-symbol waits. Shorter test-only waits bracket when the peer ACK completes. Any sampled tie must preserve one definitive result. |
| `bench_ramp` (GAP-ramp) | TX ramp, rearm after data/ACK at observed spacing, ED retirement and first valid RSSI | Verify TX ramp and command-before-preamble for independently captured receive pairs. RSSI eligibility stays false before its settle threshold. Report minimum-spacing qualification for each pair type. |
| `bench_cca_ed` (GAP-cca-ed) | Standalone occupancy, chained register programming, CCA trigger and outcome, and ED duration | Both paths program 128 µs. The quiet-slot handoff to the chained command fits 320 µs. Verify raw chain terminals and correlate transmissions, including corrupt frames, with the observer. Channel access failure requires a complete count of busy hardware assessments and recorded software busy slots. ED covers the requested interval. Absolute peak and duty-weighted mean qualification require a same-window level reference. |
| `bench_watchdog` (GAP-watchdog) | Suppress each MAC terminal with TIMER1 and SYSTIMER running. Sweep terminal visibility across the compare and check STOP/reset isolation. | Settle valid co-latched results. Otherwise take the fault path at the stated bound plus at most G dispatch latency. Verify the 10 ms STOP/reset bounds and quarantine without reuse when verification fails. |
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
(864 µs MAC wait plus the 320 µs service guard). Both chips must return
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
Standalone CCA and ED bracket `TXRX_STATUS.ED_PROC` from a confirmed
inactive sample before the command. Take the first post-command sample before
writing the launch trace. Phase the peak scan around two whole peer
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
- Resolve absolute SFD-to-service error at microsecond resolution. Two-way airtime causality bounds include unmeasured ESP launch and RX service latency.
- Find an H2 bad-CRC injection mechanism. The v6.1.1 H2 MAC header lacks the C6 SVD test control field.
- Define enhanced-ACK and TX-security interface contracts, migrate the security self-test, and delete the legacy driver.
- Define timed TX/RX with the MAC timer and ETM launch routes.
- Repeat the hardware gates on H2 after separate chip bring-up.
- Determine whether the HAL should bound a stalled SYSTIMER `Unit.read` waiting for VALUE_VALID.
