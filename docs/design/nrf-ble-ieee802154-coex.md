# nRF52840 Bluetooth LE and IEEE 802.15.4 coexistence

Covers: port/nordic/nrf5x/src/hal.zig, port/nordic/nrf5x/src/hal/ppi.zig, port/nordic/nrf5x/src/hal/radio/ble.zig, port/nordic/nrf5x/src/hal/radio/ble/nrf_sdc.h, port/nordic/nrf5x/src/hal/radio/ieee802154.zig, drivers/src/base/IEEE802154_Radio.zig, examples/nordic/nrf5x/build.zig, examples/nordic/nrf5x/src/compile_error/ble_ownership.zig

## Purpose

This design runs the SoftDevice Controller (SDC) with our Zig BLE host and our IEEE 802.15.4
driver in the same nRF52840 image ([#136](https://github.com/valthon/microzig/issues/136)).
MPSL arbitrates the single RADIO. BLE runs as MPSL's own protocol, and 802.15.4 runs inside
MPSL timeslots.

The portable 802.15.4 interface (`drivers/src/base/IEEE802154_Radio.zig`) gains no entry point,
event or enum value. Three of its doc comments widen (Invariants). The BLE host API does not
change. [Public API behavior under preemption](#8-public-api-behavior-under-preemption) says what
a consumer sees when BLE takes the radio.

The design was reviewed before implementation. Enable both HAL options to select coexistence.

Nordic sources are nrfxlib v3.4.2 and sdk-nrf v3.4.2. As of 2026-12-01, v3.4.2 is the newest
nrfxlib release. v3.4.3-rc1 is a pre-release and is not used (AGENTS.md rule 9). Line numbers
cited below are from v3.4.2.

Out of scope:

- Timed TX and RX (`transmit_at`, `receive_at`). The driver does not offer them today. When it
  does, they map onto MPSL *normal* requests (Prior art, NCS delayed timeslots).
- Flash writes while MPSL runs ([nrf-ble.md](nrf-ble.md) open question; KV store
  [#45](https://github.com/valthon/microzig/issues/45)).
- A front-end module (FEM), and external PTA arbitration through the MPSL coexistence interface
  (`mpsl_cx_abstract_interface.h`). There is no board here for either.
- ESP32-C6/H2 802.15.4 coexistence, which has its own design
  ([#40](https://github.com/valthon/microzig/issues/40)).

## Code map

Abbreviations used throughout:

- `R` = `port/nordic/nrf5x/src/hal/radio/ieee802154.zig`
- `B` = `port/nordic/nrf5x/src/hal/radio/ble.zig`
- `H` = `port/nordic/nrf5x/src/hal.zig`
- `I` = `drivers/src/base/IEEE802154_Radio.zig`
- `N` = the nrfxlib v3.4.2 package root

| Site | Role |
| --- | --- |
| `H:coex_enabled` | `options.hal.ble and options.hal.ieee802154`. Every coexistence branch is a comptime `if (coex_enabled)`, so single-radio images compile the same code as today. |
| `H:ieee802154` | Coexistence image: `R` itself. BLE-only image: `struct {}`, as in any image without the option (Decision 13). The `hal.ble`-with-`hal.ieee802154` compile error at `H:85` is removed. |
| `H:default_interrupts` | Coexistence image: RADIO, RTC0, TIMER0, ECB, SWI5 and RNG are routed as in a BLE image, and TIMER3 routes to `R:timer_interrupt`. RADIO is never routed to the driver. |
| `B:Backend.set_priorities` | Coexistence image: TIMER3 at priority 1 (Decision 2). Today all lines other than MPSL's priority-0 lines and SWI5/CLOCK_POWER at 6 are at 2 (`B:381-385`). |
| `B:Controller.init` | Coexistence image: right after `mpsl_init`, calls `mpsl_timeslot_session_count_set` for one session on a static, 4-byte-aligned block of `MPSL_TIMESLOT_CONTEXT_SIZE` bytes. |
| `B:Controller.enable` | Coexistence image: Extended Connection Events off (`sdc_hci_cmd_vs_conn_event_extend`) and the connection event length set to 7500 µs (`sdc_hci_cmd_vs_event_length_set`), as in NCS (Decision 10). |
| `B:Controller.service` | Calls `R:coex_service` at the end of every call while MPSL runs, whether or not `mpsl_low_priority_process` ran (it runs only when SWI5 left work pending, `B:168-178`), so requests and the rate bound are serviced on every pump. |
| `B:random_bytes` (new public) | `hal.ble.random_bytes(out) error{NotInitialized, Timeout}!void`, a wrapper over `entropy.take` (`ble/entropy.zig:78`). The driver uses the bounded internal seed draw over the same pool. |
| `B:swi5_interrupt` (`B:134`) | Coexistence image: after setting `low_priority_pending`, while the driver's `slot.lp_wake` is set, also sets the driver's atomic `slot.wake_req` and pends TIMER3 (Decision 12, Wake). |
| `port/nordic/nrf5x/src/hal/ppi.zig:reserved_channels` | Coexistence image only: also refuses channels 14–16 to applications (Resource ownership). |
| `port/nordic/nrf5x/src/hal/radio/ble/nrf_sdc.h` | Includes `mpsl_timeslot.h`, which is deferred there today with a comment that says so. |
| `R:Config` | Coexistence image: today's fields (`R:68-83`) plus `coex_priority`, `coex_hfclk`, `csma_wait_for_slot` and `t_defer_us`. It is a second struct type chosen at comptime, so single-radio images keep today's `Config` unchanged. |
| `R:Slot` | Slot phase, timing under a generation counter, pending flags, the precomputed action, request bookkeeping and diagnostics. In coexistence it occupies the field otherwise used for the TEMP compare deadline, preserving the standalone handle layout. |
| `R:slot_signal` | The `mpsl_timeslot_callback_t` passed to `mpsl_timeslot_session_open`. High-priority signals run here at priority 0. Low-priority signals arrive inside `B:Controller.service` (`mpsl_timeslot.h:90-98`). |
| `R:coex_service` | The foreground slot pump. It issues requests, applies the low-priority signal results, samples temperature through `hal.ble.temperature` and publishes counters. It is non-reentrant (Decision 12). |
| `R:coex_pump` | The first step of the NORMAL prologue of every public entry in a coexistence image: `hal.ble.service()` in thread mode, outside the driver mask (Decision 12). |
| `R:DriverMask` | The driver mask in a coexistence image: BASEPRI plus the RADIO NVIC line inside a slot (Decision 2). Single-radio images keep `microzig.interrupt.enter_critical_section`. |
| `R:Slot.kick` | Writes a TIMER0 CC2 compare a few ticks ahead, so that MPSL calls `R:slot_signal` with `MPSL_TIMESLOT_SIGNAL_TIMER0` and the callback can return a precomputed action (Decision 5). |
| `R:Radio.coex_stats` | nRF-only diagnostics. Counters: slots granted, blocked, cancelled, stale signals, request `EAGAIN`, extensions granted and refused, RX aborted by slot end, ACKs withheld, TX deferred, deferral expiries, escalations, entropy fallbacks, H10 check failures, unexpected `SESSION_CLOSED`, entry waits and deferred TIMER3 entries (`timer_deferred`). It also records the longest in-slot ordinary mask hold and its call site, armed, stale and ambiguous TIMER0 compare samples, and the smallest margin slack at `END`. |
| `examples/nordic/nrf5x/build.zig` and `src/compile_error/ble_ownership.zig` | Compile-error cases per Decision 13. A new `coex` example builds the combination. |
| `examples/nordic/nrf5x/src/selftest/coex.zig` | The bench self-test (Test plan). |

## Invariants

- **Opt-in at comptime.** An image that enables neither radio, or only 802.15.4, is
  byte-identical to the same image before this change (`scripts/image_compare.sh`).
  - A BLE-only image differs only where Decision 13 replaces the `hal.ieee802154` stubs. Those
    are comptime-only declarations, so the firmware bytes must still be identical; T2 checks
    this.
  - Only `hal.ble` plus `hal.ieee802154` selects coexistence. There is no third option.
- **RADIO only inside a granted slot.** The driver writes RADIO registers, its PPI routes, the
  RADIO NVIC line and TIMER0 only between `MPSL_TIMESLOT_SIGNAL_START` and the return of `END`.
  - This applies to setters and `configure` too: outside a slot they stage values, and `START`
    applies them (Entry points × phases).
  - Before returning `END`, the driver leaves RADIO powered off and back on (reset values), with
    its PPI channels disabled, its TIMER0 interrupts disabled and cleared, and the RADIO NVIC line
    disabled and unpended.
  - Source, `N/mpsl/doc/mpsl.rst:141`: "If the Timeslot API is used for ``RADIO`` access, the
    application is responsible for enabling and disabling the interrupt for ``RADIO``."
  - NCS power-cycles RADIO at both ends of its slot (`nrf_802154_trx.c:717`, `:884-890`).
- **Every slot is ended in time.** The driver never relies on `OVERSTAYED`, which is followed by
  an MPSL assert (`mpsl_timeslot.h:106-108`). MPSL resets the chip when its assert handler returns.
  - The margin compare is armed unconditionally at `START`.
  - The margin `M` covers callback entry latency, an extension still in flight when the margin
    compare fires, the longest ordinary mask hold, teardown, the kick and clock drift. Every term
    has a value or is an open measurement (Timing budget).
  - The slot age is capped so that the drift term holds.
- **Started slots are not interrupted.** BLE preempts 802.15.4 only by refusing an extension, by
  blocking a request, or by cancelling a slot that has not started (`timeslot.rst:74`, under
  "Scheduling": "a timeslot that has already started cannot be interrupted or canceled";
  `scheduling.rst:20`). A procedure that is cut is cut by the driver's own margin decision.
- **Admission before airtime.** These start only if their full duration fits before the margin,
  after any extension they asked for (Decision 4):
  - a TX attempt, with its CCA and ACK wait;
  - a standalone CCA;
  - an ED sample;
  - an RSSI sample;
  - our immediate ACK.

  A received frame asks for an extension sized from its header at BCMATCH (Decision 4). Admission reserves the full
  TX, ACK wait and ACK transmission. The margin still settles an interrupted
  procedure and records its ordinary radio outcome.
- **The in-slot mask is bounded.** No `R:DriverMask` hold that overlaps a slot lasts longer than
  `T_mask_max`, except the START work and the teardown, which have their own bounds. Hardware
  waits use timer ticks with independent iteration backstops for stalled counters. Long waits
  release the mask between checks (Decision 2). An immediate ACK uses its own
  captured-END deadline (Decision 4).
- **MPSL calls from the foreground only.** These run in thread mode, never inside
  `mpsl_low_priority_process`, and never concurrently with another MPSL call (`mpsl.rst:182-186`):
  - `mpsl_timeslot_session_open`, `_request` and `_close`;
  - `hal.ble.temperature`;
  - `hal.ble.hfclk_request` and `hal.ble.hfclk_release`;
  - `hal.ble.service` when the driver calls it (`R:coex_pump`, Deinit's close wait).

  Init, Deinit, Enable and Disable refuse handler mode, and the pump is skipped there
  (Decision 2, caller context). Slot actions from priority 0 go only through the callback's
  return value.
- **Priority 0 belongs to MPSL, priority 1 to the driver.** No driver IRQ runs at priority 0.
  - Driver work at priority 0 happens only inside `R:slot_signal`.
  - Applications may not use priority 0 (as in any BLE image) or priority 1 in a coexistence
    image. `selftest/coex.zig` checks NVIC IPR at boot. This matches NCS
    (`nrf_802154/doc/rd_limitations.rst:9-10`).
- **One timebase.** TIMER3 keeps running across slots, so `now_us`, capture timestamps, CSMA
  backoffs, response windows and the deferral deadline keep their single-radio meaning. TIMER0 is
  used only for slot bookkeeping inside a slot.
- **The slot machine is pumped.** Every NORMAL public entry runs `R:coex_pump` first. A blocking
  wrapper that loops on `poll` and `now_us` therefore drives MPSL low-priority work and slot
  requests without any extra call from the application (Decision 12).
- **One terminal per operation still holds.** Every admitted TX, ED and CCA ends with exactly one
  terminal, even when BLE starves the driver. The deferral bound `T_defer` turns "no radio time"
  into a terminal (Decision 6).
- **No portable interface addition.** No enum value, field or entry point is added to `I`. Three
  doc comments widen in the same PR:
  - `TxStatus.channel_access_failure` (`I:141`): "CCA failed after all backoffs, or the driver
    had no radio time within its deferral bound".
  - `rssi` (`I:286-287`): `Busy` while a shared radio has no slot (retry; the next call returns
    the sample taken for it), and `Timeout` when no slot came within the deferral bound.
  - `energy_scan` and `cca` (`I:279-284`): `energy_scan_failed` or `cca_done` carries `Aborted`
    when the radio had no time within the deferral bound.

## Decisions

1. **MPSL timeslots arbitrate; BLE first by default, with an escalation option.** One session is
   opened by `Radio.init` and closed by `Radio.deinit`. The request priority is a `Config` field,
   `coex_priority`:
   - **`.ble_first` (default).** Every request uses `MPSL_TIMESLOT_PRIORITY_NORMAL`, SDC's fifth
     and lowest scheduling priority, which is the one listed for "802.15.4 radio driver"
     (`scheduling.rst:84-85`). This is Nordic's stated policy: "Bluetooth Low Energy has always
     priority over 802.15.4 protocols" (`nrf_802154/doc/multiprotocol_support.rst:70`).
   - **`.escalate_starved`.** A TX, ED, CCA or RSSI intent that has had no radio time for
     `T_escalate` is re-requested with `MPSL_TIMESLOT_PRIORITY_HIGH`, SDC's third priority
     (`scheduling.rst:77-78`). The outstanding NORMAL request times out by then (Decision 3), so
     the HIGH request goes out at `T_escalate` plus the pump latency, even when a listening
     request was outstanding when the TX was admitted.
     - **CSMA under this option.** `slot.high_requested` remembers a HIGH request through
       subsequent on-air progress. Admission and terminal clear the sticky flag. Each request
       recomputes priority from the live operation or RSSI deadline. The accepted HIGH request
       and any CSMA denial are attributed to the operation that owned the request at build time. Until the operation has had a HIGH request, a denial of its
       NORMAL request (`BLOCKED`, `CANCELLED`, or a refused extension at backoff expiry) is
       treated as a pending request: NB and BE stay, and the TX waits for the next request
       (Decision 6). Otherwise a prompt `BLOCKED` (H6 true) would exhaust the default five
       backoffs (`ieee802154.md:1700`; worst case (7 + 15 + 31 + 31 + 31) × 320 µs ≈ 37 ms)
       and end the TX with `channel_access_failure` before `T_escalate`, and the MAC's retry
       would restart the starvation clock, so a CSMA TX would never escalate. After the HIGH
       request, denials count as busy, as under `.ble_first`. A busy CCA always advances NB
       and BE. TX without CSMA, ED, CCA and RSSI have no NB to exhaust and are unchanged.
     - This is the pattern SDC documents for the Timeslot API: it "uses a higher priority if it has
       been blocked many times by other timing-activities and is in a critical state"
       (`scheduling.rst:705-707`). `timeslot.rst:103-107` allows HIGH "for running a radio
       protocol with certain timing requirements".
     - HIGH beats a fourth-priority continuous scanner and ties normal BLE roles (first request
       wins, `scheduling.rst:18`).
     - It never beats first- or second-priority activities: connections about to time out, and
       connection setup (`scheduling.rst:50-75`). That is what protects the BLE link.
     - Idle listening is never escalated.

   What NCS offers, read from source:
   - `nrf_802154` asks its scheduler (`rsch`) for per-procedure timeslots. They use
     `RSCH_TIMESLOT_PRIO_LOW` for TX, CCA and received-frame time (`nrf_802154_core.c:1205`,
     `:1344`, `:2132`, `:2242`). HIGH is used only after the PHR of an expected ACK
     (`nrf_802154_core.c:1783`).
   - The CSMA backoff slot is requested at `RSCH_PRIO_TX` or `RSCH_PRIO_IDLE_LISTENING`, depending
     on the coex TX request mode (`nrf_802154_csma_ca.c:235-270`).
   - SDC's only priority knob is `sdc_hci_cmd_vs_set_role_priority`, which covers the initiator
     secondary channel only (`sdc_hci_vs.h:167-172`).

   The mapping from `rsch` priorities to MPSL priorities lives in the closed service layer and is
   unpublished, so "equivalent" is our reading, labelled H9.

   We cover the one NCS use of HIGH (ACK reception) without escalation: the ACK wait is admitted
   inside the TX attempt's slot (Decision 4). `.escalate_starved` is the closest public-API
   equivalent of NCS's raised `rsch` priorities.

   Every request uses `MPSL_TIMESLOT_HFCLK_CFG_XTAL_GUARANTEED` by default, the "preferred option
   for events that use the radio" (`mpsl_timeslot.h`). `coex_hfclk` can select
   `NO_GUARANTEE`, which the header says allows earlier and tighter scheduling. NO_GUARANTEE is
   safe here only because the driver holds `hal.ble.hfclk_request` while enabled (Decision 8).
   Whether XTAL_GUARANTEED costs scheduling time while the crystal is already held is
   hypothesis H5, A/B-tested in T5.

2. **The driver mask becomes BASEPRI plus the RADIO line in a coexistence image.**
   - **Why.** Today every driver critical section is PRIMASK. MPSL's priority-0 handlers must not
     be delayed ("Interrupting or delaying these handlers leads to undefined behavior",
     `mpsl.rst:174`).
   - **Why not NVIC lines alone.** Masking only TIMER3 and RADIO in NVIC would let every
     priority-2 application or HAL ISR preempt a mask holder, so the hold would have no bound.
   - **What NCS does.** NCS solves the same problem by forbidding application IRQs above its SWI
     priority (`rd_limitations.rst:9-10`). It also refuses to start a critical section with less
     than `MAX_CRIT_SECT_TIME` = 60 µs of slot left (`nrf_802154_core.c:100`, `:774-789`).
     MicroZig allows 275 µs for ordinary holds, 30 µs above the hour-soak peak of
     245 µs. BASEPRI leaves priority-0 MPSL work runnable throughout the hold.
     The closed RADIO line defers only the 802.15.4 RADIO dispatch inside the
     grant. The entry check reserves these holds before CC0 and the margin
     budgets deferred teardown. The soak retained at least 97 µs at END and
     withheld 39 ACKs at the margin. The captured-END guard can also decline
     a late ACK. These observations support the hold budget for this workload
     (Timing budget, Evidence).

   In a coexistence image, `R:DriverMask` keeps a nesting count and works as follows. NCS
   `nrf_802154_critical_section.c` has the same shape: entry and exit inside one MCU critical
   section, and the count kept above zero while pending work runs; zero is stored only in the
   final critical section, when nothing is pending (`:147-186`, `:178`).

   - **Caller context.** Public entries are called from thread mode or from a handler below
     priority 1, never with PRIMASK set: the callback could not run, and the entry wait below
     would end in `OVERSTAYED`. In a coexistence image every entry checks PRIMASK first and resets
     through the BLE glue reset path (PRIMASK, then `NVIC_SystemReset`) if it is set (a programming error, like `EINVAL`).
   - **Lifecycle entries are thread-mode only.** `Radio.init` (session open), `Radio.deinit`
     (session close and its `service` pump), `enable` (`hal.ble.hfclk_request`, which pumps
     `service` for up to 14 ms) and `disable` (`hal.ble.hfclk_release`) make MPSL calls. From a
     handler such a call could run concurrently with a thread-mode MPSL call, which
     `mpsl.rst:182-186` forbids. In a coexistence image these four check IPSR after PRIMASK,
     and from a handler they return `InvalidState` with no effect. The other entries reach MPSL
     only through `R:coex_pump` and `R:coex_service`, which already run only in thread mode.
   - **Entry from thread mode, a handler, or TIMER3.** Inside one PRIMASK section of a few
     instructions:
     1. If `count == 0`, a slot is `granted` and `margin3 − now < T_mask_max` (read under
        `slot.gen`), entry is refused:
        - Thread mode and handlers release PRIMASK and wait with the mask free until the slot
          phase is no longer `granted` or `ending`, or a re-read under `slot.gen` shows
          `margin3 − now ≥ T_mask_max` (an extension moved the margin). Then they retry. The
          margin callback runs with the mask free. Without an extension in flight, the
          wait to teardown is budgeted at 275 + 225 + 160 = 660 µs. An in-flight extension
          adds up to 175 µs for processing and its callback. CC1 is placed 500 µs before
          CC0, so its callback has 225 µs to enter before the 275 µs entry-refusal window.
          When an extension moves the margin far enough, entry retries before teardown.
          The independent spin backstop uses the maximum slot age plus M.
        - The TIMER3 ISR does not wait, since a wait at priority 1 would stall all foreground
          work. It disables its own TIMER3 NVIC line (ICER, then DSB/ISB), sets
          `slot.timer_deferred` and returns. Its compare events stay set, and the disabled line
          keeps them from re-entering the ISR. The refusal check, line disable and flag set run
          in one PRIMASK section. At `END` or `EXTEND_SUCCEEDED` the callback clears the flag
          and re-enables and pends TIMER3 unless the driver is quarantined. The ACK launch
          is a PPI route, and the resolver settles deadlines against absolute captures.
     2. Raise BASEPRI to the priority-1 level, which masks everything except priority 0.
     3. If a slot is granted, disable the RADIO NVIC line (ICER, then DSB/ISB).
     4. Increment `count`.
   - **Inside `R:slot_signal` (priority 0).** Entry increments and exit decrements `count`;
     nothing else. Nothing preempts priority 0 except MPSL's own priority-0 handlers.
   - **Exit from thread mode, a handler, or TIMER3.** A loop of PRIMASK sections:
     1. `count > 1`: decrement and return.
     2. `count == 1` with `start_pending` or `end_pending` set: take the flags in this PRIMASK
        section and choose the work:
        - `end_pending` is taken only while the phase is `granted` or `ending` and
          `slot.exit_work` is not `torn_down`; otherwise it is cleared and no work runs for it.
        - If both flags are set, `end_pending` wins and clears `start_pending`: the slot ends
          without the START work, so no RADIO programming follows a teardown.
        - The section records the work in `slot.exit_work` (`start` or `teardown`), then releases
          PRIMASK with `count` still 1, runs the work (the START work, or the teardown and its
          `END` kick, after which it stores `torn_down`), and loops.

        The callback keeps seeing the mask held. During the START work, a margin compare or a
        `STOP` kick sets `end_pending`, and the loop then tears down. During the teardown, CC0 and
        a `STOP` at CC1 or CC2 return `NONE` without setting the flag, because the teardown in
        progress already ends the slot; once it is `torn_down`, they return `END`.
     3. Otherwise, still inside the PRIMASK section: re-read the slot phase, re-enable the RADIO
        line only if a slot is still granted, store `slot.exit_work = none` and `count = 0`, and
        restore BASEPRI.

   Consequences:
   - The callback still preempts a mask holder. While `count > 0` it writes no mask-guarded
     field: it records `start_pending` or `end_pending`, or returns a self-contained action
     (Decision 5), and touches only the fields Ownership marks "priority 0 only".
   - The `START` callback always captures the slot timing and arms the TIMER0 margin compare, even
     with the mask held. Only RADIO programming waits for mask exit.
   - **Hold bounds.** `T_mask_max` bounds every ordinary hold, whether it started inside a slot or
     before `START`. The two pending-work items at exit have their own bounds, `T_start_work` and
     `T_teardown` (Timing budget).
   - Every "Mask" guard in [ieee802154.md](ieee802154.md) keeps its meaning (it serializes
     foreground, TIMER3 and RADIO work), because those contexts are exactly the ones masked.
   - An ordinary hold can consume the entire 129 µs ACK-arm window. The resolver
     uses the actual captured END and skips an ACK if it cannot arm on time.
     The START work cannot have a pending RADIO END, and teardown arms no ACK.
   - Fallback named in [nrf-ble.md](nrf-ble.md) (lines 733-734): this is that BASEPRI section,
     sparing priority 0.

   **Mask holds that today are bounded only by a CPU loop count** (one class; each becomes
   tick-bounded or releases the mask between checks inside a slot):

   | Site | Today | Coexistence image |
   | --- | --- | --- |
   | `R:wait_settings_cutover` (`R:851-880`) | `transition_checks * 8` spins under the mask; up to 4280 µs by design (`ieee802154.md:1729`) | Waits with the mask released between checks, bounded by 4280 TIMER3 ticks. A frame END in between is handled by the RADIO signal. If the slot ends between checks, its teardown retires the RX arm as a forced stop, so the next check finds no armed RX and the publication only stages, as outside a slot. Each check re-reads the slot phase under the mask. Every settings and source-match edit stays local to the caller until it can apply the edit to the current generation under the mask. |
   | `R:Dispatch.rssi` RSSIEND spin (`R:2581-2619`) | `transition_checks` | Bounded by 4 TIMER3 ticks (RSSI_PERIOD 0.25 µs typical, `ieee802154.md:1692`). At the timer limit, return `Busy` with the intent kept. If the independent loop limit expires first, fault as `clock_stalled`. |
   | Resolver measurement wait (`R:2257`) | `transition_checks` when waiting | Bounded by the measurement's own TIMER3 duration plus 4 ticks. |
   | `R:wait_event`, `R:wait_disabled` (`R:3004-3015`) | `transition_checks` | Bounded by `T_disable_cap` = 50 TIMER0 ticks inside a slot. A missing event at either bound triggers fault recovery. RADIO is power-cycled and its reset state verified before handoff. |
   | Independent limits | — | The hardware spin limits use the maximum 64 MHz CPU rate (nRF52840 PS v1.11, §4.1). Mask acquisition and the lifecycle waits also have independent iteration limits. Expiry runs the applicable fault or reset path. |
   | Explicit stops (`disable`, `sleep`, `deinit`, retune) | Masked bounded DISABLED wait | Inside a slot, Disable, Deinit and a fault end the slot with `STOP` through the kick, and the caller waits with the mask free. Sleep and retune stop only the radio phase; their DISABLED wait is the `R:wait_disabled` row. |
   | `capture_checks` (32), `producer_checks` (128) loops | CPU-bounded | Unchanged. They are a few register reads each, and part of the measured `T_mask_max` (T7). |
   | `startup_checks` (`1 << 21`) in Init | CPU-bounded HFXO wait | Removed. A coexistence Init does not start HFXO or touch RADIO. |

3. **Request what the next procedure needs, then extend before the margin.**
   - **First request.** The first request of an episode is *earliest possible*, with length
     `L(need) = max(MPSL_TIMESLOT_LENGTH_MIN_US, T_start + need + M)`, where `need` is one of:
     - `T_tx` for an admitted TX;
     - the CCA, ED or RSSI sample time for a measurement;
     - `S_idle` for listening.

     `T_start` is the slot time spent before the procedure can begin: the `START` latency, a mask
     hold that delays the START work, and the START work itself (Timing budget).
   - **Request timeout.** `timeout_us` = `min(T_req_max, time to the intent's next deadline)`,
     where the deadline is `T_defer` and, under `.escalate_starved` before escalation, `T_escalate`.
     When the time to that deadline is zero or less, no request is issued: the deadline is due,
     and it is settled first (the CC5 agenda ends the operation at `T_defer`; `T_escalate`
     escalates, and the request is then built against `T_defer`).
     A request cannot be withdrawn except by closing the session, and no new request is accepted
     while one is outstanding (`mpsl_timeslot.h:347`). The cap bounds how long a stale or
     lower-priority request can hold back the next one, whether `BLOCKED` comes early or only at
     the timeout (H6).
   - **Extending.** TIMER0 CC1 starts with a short listening step and doubles it after successful
     idle extensions, up to 16 ms and bounded by the slot age cap. An idle grant with no
     waiting procedure or RSSI sample needs no TIMER3 readmission. Procedure extensions are
     still sized from the missing time. If the ideal CC1 tick has passed when
     the slot starts or an extension succeeds, arm CC1 three ticks ahead
     when listening or procedure intent still permits an offer before CC0.
     The callback rechecks the offer's end slack and slot age. CC0 takes
     precedence if both are due.
   - **Refused extension.** A refused long listening step gets one retry at the MPSL minimum if
     it can finish before the margin. This uses shorter gaps between BLE events. Otherwise the
     driver ends at the margin. After `END`, the foreground waits for `SESSION_IDLE` before
     requesting again (`mpsl_timeslot.h`, session-idle signal and request preconditions).
   - **Rejected alternative.** Returning `REQUEST` with a *normal* request at slot end needs a
     distance we cannot know: MPSL does not publish when the BLE event ends, and the request is
     blocked whenever the guess is short.

4. **Admission against the slot end, extension sized from the frame header.** The resolver
   computes `left = margin3 − now` in TIMER3 ticks. A procedure whose airtime to the margin is `need`
   starts only if `need ≤ left`. Otherwise it asks for `EXTEND(ext(need − left))`, where:

   `ext(x) = max(MPSL_TIMESLOT_EXTENSION_TIME_MIN_US, x + L_ext)`

   - `MPSL_TIMESLOT_EXTENSION_TIME_MIN_US` is 200 µs (`mpsl_timeslot.h:52`).
   - `L_ext` covers the extension's own latency: 25 µs processing
     (`EXTENSION_PROCESSING_TIME_MAX_US`), plus `T_kick`, plus `T_entry`, plus `T_readmit`, the
     wait from `EXTEND_SUCCEEDED` to re-admission in the TIMER3 pend (Timing budget).
   - The request is made only if it can be returned at least `EXTENSION_MARGIN_MIN_US` = 87 µs
     before the slot end (`mpsl_timeslot.h:58`).
   - If not, or if the extension is refused, the procedure follows the `slot_wait` refusal rule
     (TX counts a CSMA denial; CCA, ED and RSSI wait for the next slot), a frame that cannot end is
     stopped, and an ACK is withheld.

   `need` per radio phase:

   | Radio phase | `need` (airtime that must end before the margin) | When it is checked |
   | --- | --- | --- |
   | `rx`, before BCMATCH | 0 (listening; the idle step keeps the slot) | Idle extension compare |
   | `rx`, at BCMATCH (PHR and frame control received) | Rest of the PSDU, `(PHR − 2) × 32` µs, + RX END pipeline 23 µs + the immediate ACK budget if AR is set. | RADIO signal for BCMATCH, which returns `EXTEND` directly. Refused: a frame that fits without its ACK keeps receiving; one that does not is stopped (`rx_error.aborted`). |
   | `rx`, at END with AR | Turnaround, ACK PPDU and terminal dispatch from the captured END | RADIO signal for END: a second `EXTEND` if the BCMATCH one was refused and it can be returned within the ACK-arm budget (H8); else the ACK is withheld (`ack_sent = false`). |
   | `auto_ack` | Committed at END; nothing new | n/a |
   | `backoff` (listening) | 0 until expiry; at expiry, `T_tx` | TIMER3 backoff expiry |
   | `tx_cca`, `tx`, `ack_rx` | Admitted as part of `T_tx` | Admission at backoff expiry or no-CCA start |
   | `ed` | One ED sample: RX ramp 40 + 128 µs | Each sample |
   | `cca` | RX ramp 40 + 128 µs | Admission |
   | RSSI sample | RX ramp 40 + settle 16 + the 4-tick RSSIEND bound = 60 µs | Admission |
   | `stopping` | 0 (teardown is in `M`) | n/a |

   The sender ACK arm closes at the captured TX-based ACK deadline, including the RX END
   pipeline allowance. After stopping, a current-arm END capture can establish completion
   while the CPU latch is still hidden. It accepts an ACK only if the capture places completion
   within the on-air ACK window. An unfinished candidate cannot
   qualify, so admission allows for the ACK window and stop service without reserving a
   maximum-length unrelated frame after the cutoff. Standalone sender ACK draining is unchanged.

   This follows NCS, which arms BCMATCH at 24 bits (PHR and frame control,
   `nrf_802154_core.c:95`) and there requests the frame's own duration with its ACK from the PHR
   and the AR bit (`:2126-2134`), then ACK time after the filter if it had none (`:2240-2245`),
   using `nrf_802154_rx_duration_get` (`nrf_802154_procedures_duration.h`). It exceeds NCS in one
   place: NCS disables the receiver when the header-time request is refused, and we keep a frame
   that still fits without its ACK. BCMATCH is a new RADIO event in the `rx` arm of a coexistence
   image (section 7). When a header or END requiring a slot decision arrives under the
   foreground mask, the resolver leaves the latch for the RADIO callback after mask exit.
   This also covers TIMER3 dispatch and a retained arm in `stopping`. When DISABLED is
   visible before END, the callback reconciles current-arm PPI evidence before deciding on the
   ACK. Slot teardown, a refused RX extension, and explicit stops check the same current-arm
   capture before retiring a quiesced arm. Disable, Deinit, Sleep and retune publish a completed
   owned RX without launching a new ACK. An explicit stop also preserves a timely matching
   sender ACK without opening a response window. An unfinished owned frame reports an abort.
   Forced close uses the same due-backoff ownership boundary as the normal resolver. A frame
   with DISABLED already visible at an expired backoff must have established ADDRESS ownership
   to be delivered or charged as busy. A refused extension settles the departing owner's
   backoff and any earned TX terminal before rearming. A competing foreground admission, sleep or retune can return Busy until the priority-0 decision runs.
   Standalone images do not arm BCMATCH.

5. **TIMER0 inside the slot: four channels, real compares.** Only a TIMER0 interrupt makes MPSL
   call us with `MPSL_TIMESLOT_SIGNAL_TIMER0` (`mpsl_timeslot.h:75-79`, `:286-287`). Every action
   the foreground wants returned therefore goes through a real compare. TIMER0 has CC0–CC3 on the
   nRF52840 (PS v1.11 §6.30, "TIMER"; unverified here). The SVD models every TIMER with six CC
   registers, so the implementation pins the channel set with a comment and uses no CC above 3.
   SDC's fixed PPI channels 20–22 and 26–27 have TIMER0 CC0–CC2 at one end (`ppi.zig:26-33`); the
   design assumes they are disabled inside our slot, as NCS does when it drives TIMER0 CC0–CC3
   inside MPSL slots (H10, checked at every `START`).

   | TIMER0 channel | Use |
   | --- | --- |
   | CC0 | Margin compare: slot start + granted length − `M`. It only ends the slot. |
   | CC1 | Extension compare: margin − `T_ext_lead`, armed while listening intent, a frame or a waiting procedure needs more slot (section 3). |
   | CC2 | `R:Slot.kick`: the compare written a few ticks ahead so the callback can return `slot.action`. |
   | CC3 | Captures: the `START` timing capture and in-slot "now" reads. |

   - **The action.** `slot.action` is `NONE`, `EXTEND(n)`, `END` (teardown done) or `STOP` (an
     explicit stop: the callback tears down if the mask is free, else sets `end_pending` unless a
     mask-exit teardown is already running, Decision 2 Exit step 2).
   - **The kick** is one PRIMASK section, so the callback cannot run inside it and the slot cannot
     end between its steps:
     1. Re-read `slot.phase`. If it is not `granted` or `ending`, the slot is over: drop the action
        and return.
     2. Write `slot.action` unless the stored action ranks higher. The ranking is `END` >
        `STOP` > `EXTEND(n)` > `NONE`, and an `EXTEND` does not replace a stored `EXTEND`. A kick
        that loses is dropped, and a dropped `EXTEND` counts as refused for its procedure (the
        `slot_wait` refusal rule). Then capture TIMER0 into CC3,
        write CC2 = CC3 + `K_kick` (3 ticks) and capture again.
     3. If the counter has reached CC2 without `EVENTS_COMPARE[2]`, write CC2 = capture +
        `K_kick` once more. The section is shorter than `K_kick` (3 µs is 192 cycles at 64 MHz;
        T7 measures it), so that second write cannot be missed and there is no third.
   - **A due TIMER0 compare takes the action first.** An interrupt source must be enabled and
     its latched event must match a reached CC deadline. Writing a new CC before clearing its
     old event and reading the event back retires the old compare without losing a new deadline.
     CC0 and CC1 use the same bounded rewrite as CC2 when the programmed
     tick passes without leaving an event. An already-pending IRQ with no
     due compare leaves the current compares and action armed.
     CC0, CC1 and CC2 swap `slot.action` to `NONE`. CC0 returns a pending `END`; it drops a pending `EXTEND` (its procedure sees a refusal)
     and goes on to end the slot. A late kick is therefore never needed. A lost procedure extension posts a denial
     even if another extension is in flight or END wins. The waiting procedure sees the
     denial before another request or admission.
   - **Why the action is safe to return under a mask hold.** It is self-contained: `END` follows a
     completed teardown, and `EXTEND` touches only priority-0 fields.
   - **Before `END`.** INTEN for CC0–CC2 is cleared and their events are cleared.

6. **Preemption outcomes reuse existing results; CSMA follows NCS.**

   **RX and ACK outcomes.**
   - A frame in progress when the margin arrives without an extension is `rx_error.aborted`.
     CC0 quiesces and verifies hardware before settling the old arm. A completed sender ACK
     candidate uses the captured TX-based cutoff. A missing candidate takes the normal no-ACK
     or retry path even if TIMER3 is still pending. Completed TX and measurements publish their
     normal results, and an unfinished TX, CCA or ED reports `Aborted`. An unfinished automatic
     ACK publishes its RX with `ack_sent = false`. Backoff and retained RX settle their
     continuation without starting radio work inside the ending slot.
   - An RX whose immediate ACK cannot fit is delivered with `ack_sent = false`.

   **TX and CSMA.** A TX waits for radio time. Config `csma_wait_for_slot` defaults to `true`,
   matching NCS `NRF_802154_CSMA_CA_WAIT_FOR_TIMESLOT` = 1 (`nrf_802154_config.h:434-448`; it
   sets `.immediate = false`, `nrf_802154_csma_ca.c:185`).
   - With `true`: a backoff that expires with no slot, or without enough slot time, issues or
     keeps a request, and the CCA runs when the slot is granted.
   - As in NCS, a request that is denied counts as a busy channel: NB and BE advance and a new
     backoff starts. NCS counts `TIMESLOT_DENIED`, `TIMESLOT_ENDED` and `BUSY_CHANNEL` alike
     through `channel_busy()` (`nrf_802154_csma_ca.c:293`, `:458-461`). For us a denial is
     `BLOCKED` or `CANCELLED` of the CCA's request, or a refused extension at expiry.
   - Waiting for a pending request does not change NB or BE.
   - Under `.escalate_starved`, a denial before the operation's HIGH request is treated as
     pending, not busy (Decision 1).
   - With `false`: a backoff that expires without a slot that can hold the attempt counts as busy
     at once.

   **Deferral.** A TX, ED or CCA that reaches `T_defer` ends:
   - TX with `channel_access_failure`, as NCS ends a CSMA that ran out of channel access
     (no new status is added);
   - ED and CCA with `Aborted`.

   **RSSI.** `rssi` follows Decision 11. Init entropy and Enable HFCLK also use independent CPU backstops. A timeout uses the existing entropy fallback or Enable `Timeout`, respectively.

   **`T_defer` scope.** One bound per operation. The configured interval must be at least
   two TIMER3 ticks and less than half the wrapping counter range. It is measured from admission, or from the
   operation's last on-air progress (an attempt that reached SFD, an ED sample, a CCA result),
   whichever is later. It spans all backoffs and retries of that operation. It lives on TIMER3
   CC5, the coexistence agenda (Decision 7). A committed attempt can drain through its
   physical completion, including ACK reception. An expired deadline forbids another attempt
   or ED sample unless completed on-air progress has already moved the deadline forward.
   When a TX needs no further attempt, it keeps its earned terminal, including a matching ACK
   or a final no-ACK result.

7. **TIMER3 stays the protocol timer.**
   - NCS uses a timer inside the slot for ACK IFS, plus a separate always-on timer for timestamps
     (`nrf_802154_peripherals.h`). We already run TIMER3 continuously, with the ACK launch on
     TIMER3 CC0 → PPI → TXEN, so we keep it and move it to priority 1.
   - TIMER3 compare use is unchanged except CC5: the TEMP compare is replaced by the coexistence
     agenda. CC5 holds the earliest deferral deadline, re-request time, or pending RSSI settle
     time. The ISR settles the due entries and re-arms the next one. CC0 (ACK launch, measurement-origin
     capture and owned-close watchdog, `R:32-36`), CC1 (deadline), CC2 (`now_cc`), and the
     CC3 and CC4 captures keep their roles (`R:40-44`): TX uses ADDRESS→CC3 and PHYEND→CC4,
     and RX uses END→CC3 and ADDRESS→CC4 (`ieee802154.md:1695`).
   - The `START` capture uses TIMER3 CC2 (`now_cc`). This is safe for a preempted foreground
     capture of CC2: whichever capture it then reads lies between its own capture and its own
     read, so it is still a valid "now".

8. **HFCLK is held while the driver is enabled.** TIMER3 runs on HFCLK, and between slots the
   crystal would otherwise fall back to the RC oscillator.
   - The driver holds one `hal.ble.coex_hfclk_request` from Enable to Disable, as it holds
     `TASKS_HFCLKSTART` today, so off-slot deadlines and timestamps keep crystal accuracy.
   - `hfclk_request` polls `service` for up to 14 ms (`B:266-279`), so it runs outside the mask
     (Decision 12).
   - `NotInitialized` maps to `InvalidState`.
   - `HfclkUnavailable` maps to `Timeout`. Enable is not applied and no fault is recorded, so the
     caller may retry. After a successful clock request, Enable rechecks the session phase because
     the clock wait can service an unexpected `SESSION_CLOSED`. Enable releases the new request
     and returns `InvalidState` if the session closed.

9. **Resources move off MPSL's list.** See Resource ownership.
   - PPI channels 17–19 move to 14–16, written through the driver-private register path.
   - The direct HFCLK start becomes the bounded `hal.ble.coex_hfclk_request`.
   - TEMP becomes `hal.ble.temperature` from the foreground.
   - RTC0 reads become `hal.time`: Init bounds and `R:sample_clock` (`R:1066-1086`).
   - The RNG seed comes from the bounded coexistence draw over the BLE entropy pool.
   - The notify and dispatch pends (`R:829`, `R:985-988`, `R:1441-1447`) move from RADIO to
     TIMER3.

10. **BLE connection events are 7.5 ms with extension off**, the NCS multiprotocol defaults:
    - `BT_CTLR_SDC_MAX_CONN_EVENT_LEN_DEFAULT` is 7500 µs
      (`sdk-nrf/subsys/bluetooth/controller/Kconfig:143-147`), applied with
      `sdc_hci_cmd_vs_event_length_set` (`hci_driver.c:1428-1431`).
    - `BT_CTLR_SDC_CONN_EVENT_EXTEND_DEFAULT` is `default y if !NRF_802154_RADIO_DRIVER`
      (`Kconfig:159-161`), so it is off with 802.15.4.
    - BLE-only images keep today's settings.

11. **`rssi` raises a one-sample intent.** Outside a slot, `rssi` records an RSSI intent on the
    current channel and returns `Busy`.
    - The intent requests an earliest slot of `L(RSSI need)` (Decision 3).
    - The slot takes one sample and keeps the value and the channel.
    - The next `rssi` call on that channel returns that sample and consumes it, whatever its age:
      the sample was taken for that caller, so a caller that retries slowly still gets it. A
      channel change drops it. Otherwise the call raises a new intent and returns `Busy`.
    - An intent that waits `T_defer` without a slot is cleared, and that call returns `Timeout`.
      This is the non-retryable result that keeps a retry loop from spinning forever under 100%
      BLE scan duty.
    - Inside a slot, `rssi` follows today's rules.

12. **The pump, and the re-entrancy rule.**
    - Low-priority signals (`BLOCKED`, `CANCELLED`, `SESSION_IDLE`) are delivered only in
      `mpsl_low_priority_process`, which runs inside `hal.ble.service`. MPSL wants that work done
      "as soon as possible (at least within a couple of ms)" (`mpsl.rst:153`).
    - In a coexistence image, `R:coex_pump` therefore runs first in the NORMAL prologue of every
      public entry: `poll`, `now_us`, `state`, `transmit`, the setters and the rest.
    - `R:coex_pump` runs only in thread mode (IPSR = 0), outside the driver mask, at entry depth 0.
    - The blocking wrappers (`I:500-570`) loop on `poll` and `now_us`, so they pump (section 9
      trace).
    - An application that makes no driver call keeps calling `hal.ble.service`, which a BLE image
      already requires ([nrf-ble.md](nrf-ble.md)).

    **Wake.** A consumer that sleeps until `notify` (`I:289-290`: after a notification, poll
    until null) must not wait on slot work that only a later call would do. Every slot-layer
    change that needs a foreground call sets today's progress-only wake (`notify_pending`,
    delivered by `R:timer_interrupt`), and the consumer's `poll` then pumps. `notify_pending` is
    mask-guarded, so contexts that cannot take the mask (the callback, the SWI5 handler) set the
    atomic `slot.wake_req` and pend TIMER3 instead; `R:timer_interrupt` swaps `wake_req` clear
    under the mask and sets `notify_pending`. Mask holders set `notify_pending` directly. The
    sources:
    - the callback returns `END` with live intent, or stores an `ext_result` (it pends TIMER3);
    - `R:timer_interrupt` sets `request_wanted` (backoff expiry, a re-admission);
    - the CC5 agenda reaches `request_after`;
    - MPSL pends SWI5 while `slot.lp_wake` is set (a request outstanding, `ending_wait_idle` or
      `closing`): in a coexistence image the SWI5 handler (`B`) also pends TIMER3 then, so
      `BLOCKED`, `CANCELLED`, `SESSION_IDLE` and `SESSION_CLOSED` reach a sleeping consumer.

    Re-entrancy rules for `R:coex_service`:
    - It is non-reentrant: a `servicing` flag makes a nested call return at once.
    - It never calls a public driver entry.
    - It takes the driver mask itself, and asserts `count == 0` on entry.
    - It may run inside `hal.ble.hfclk_request`'s polling loop (Enable), because Enable calls that
      outside the mask, between consistent states.

13. **Compile-time surface.**
    - **BLE-only image.** `hal.ieee802154` is `struct {}`, as in any image without the option. The
      seven BLE-only cases in `ble_ownership.zig` (`config_type`, `cca_mode`, `error`, `ed_level`,
      `deinit`, `configure`, `interface`) keep their shape. Their expected message becomes the
      compiler's "has no member named" text.
    - **Coexistence image.** `hal.ieee802154` is the full driver. `ieee802154_init` becomes the
      passing `coex` example build. `ieee802154_timer_interrupt` is removed as a failure case,
      since TIMER3 routes to the driver. `ieee802154_radio_interrupt` stays a compile error with
      both options set, because RADIO belongs to MPSL.

14. **Pass bar.** Zero BLE disconnects in any window where both radios run (T3, T5, T8).
    - 802.15.4 loss is measured per BLE connection interval: RX delivery, ACK success, and TX
      outcomes against the interleaved 802.15.4-only window.
    - Delivery is a measurement with no loss threshold. Sparse peer samples leave
      traffic coverage inconclusive. Outside scan cells, an independent listen
      after BLE stops distinguishes an insufficient window from a silent peer.
      An empty probe establishes silence only after observing 500 ms of
      RX-ready airtime within a bounded two-second probe. Count confirmed
      airtime per receive arm from its captured RXREADY while RADIO is
      receiving. Credit runs of at least 25 ms so each provides time for a
      peer transmission period (20 ms) plus a maximum PPDU (4.256 ms).
      A receive request without a grant contributes no airtime.
      The in-window timestamp cutoff stays fixed while RX is settled and its
      queued frames are drained. Before and after counter probes likewise stop
      and drain RX before recording the snapshot. The standalone self-test
      continues normal polling until RX is idle or ADDRESS has stayed clear
      for a frame and its ACK, with a bounded wait before the explicit stop.
      An unresolved tail leaves empty evidence inconclusive.
    - A bench stop reports an interrupted run at the next boot. An unexpected
      reboot during measurement fails the interrupted run. Retained watchdog and
      lockup causes still fail across a UF2 recovery boot.

15. **100% BLE scan duty starves 802.15.4 under `.ble_first`, and every NCS capability is
    kept.**
    - A scanner with window equal to interval runs at fourth priority, above NORMAL timeslots,
      while it has run recently (`scheduling.rst:80-82`), and it returns to scanning after an
      interleaved event (`scheduling.rst:443-445`).
    - With `.ble_first`, 802.15.4 therefore gets no time. TX, ED and CCA end at `T_defer` at the
      latest (a CSMA TX ends sooner with `channel_access_failure` if early denials exhaust NB,
      H6), and `rssi` returns `Timeout`.
    - Nothing is refused or warned at configuration time. NCS allows every BLE role alongside
      802.15.4, and so do we.
    - `.escalate_starved` (HIGH, third priority) gives TX, ED, CCA and RSSI time against such a
      scanner. A CSMA TX reaches its HIGH request because its NORMAL denials do not advance NB
      before it (Decision 1). T5 measures both settings.
    - A scan window shorter than the interval leaves gaps that NORMAL requests use.

## Design tables

### 1. Phases

Two state machines run together: the slot layer (this table) and the radio phases of
[ieee802154.md](ieee802154.md). Radio phases other than `off` and the new `slot_wait` exist only
while the slot layer is `granted` or `ending`.

Terms used in every table below:
- **Slot phases:** `granted`, `ending`.
- **Waiting phases:** `idle`, `blocked`, `cancelled`, `ending_wait_idle` (session open, no
  request outstanding).
- **Outside a slot:** every phase except the slot phases.
- The resolver represents `slot_wait` with a saved continuation and its pending flag. The
  physical radio can be off or listening while that continuation waits for admission.
  At teardown a deferred arm replacement takes precedence over the old physical phase.
  Teardown clears the deferred copy, retains absolute backoff and response deadlines, and
  carries the one remaining continuation to START.

There is no `extending` phase. `EXTEND_SUCCEEDED` and `EXTEND_FAILED` arrive in the
priority-0 context of the signal that returned `EXTEND` (`mpsl_timeslot.h:83-88`), within the
25 µs processing time, so only priority-0 signals can run while an extension is in flight.
`slot.ext_for` records what it is for; a signal that finds it set returns no second `EXTEND`.

| Slot phase | Hardware doing | Entered by | Left by (event or call) | Owner of the transition |
| --- | --- | --- | --- | --- |
| `closed` | No session. RADIO is MPSL's. Unowned before Init and after Deinit; owned and disabled after an unexpected `SESSION_CLOSED` or a request `ENOENT`. | Before Init; `SESSION_CLOSED`; request `ENOENT`. | Unowned: Init opens the session → `idle`. Owned: only Deinit, which releases the handle without a close call (section 4). | FG (Init, Deinit). |
| `idle` | Session open and idle; no request outstanding. RADIO is MPSL's. | Init; `SESSION_IDLE` in `ending_wait_idle`, `blocked` or `cancelled`. | Intent rises (receive with idle RX, admitted TX/ED/CCA, RSSI intent, live response window) and sets `request_wanted`; `R:coex_service` writes `requested` and then requests (Decision 12); `EAGAIN` restores `idle`. Deinit → `closing`. | FG. |
| `requested` | Earliest request outstanding (timeout capped, Decision 3). RADIO is MPSL's. | `R:coex_service`, under the mask and before it calls `mpsl_timeslot_request`, sets `slot.lp_wake` and writes `requested` by compare-and-swap from the waiting phase it read. It then releases the mask and makes the call, so a `START` that arrives inside the call or right after it finds `requested`. If the call returns `EAGAIN`, it restores the prior phase and `lp_wake` by compare-and-swap from `requested` (no `START` can follow a refused request); `ENOENT` → `closed`; `EINVAL` resets (section 3). | `START` → `granted`. `BLOCKED` → `blocked`. `CANCELLED` → `cancelled`. Deinit → `closing` (close cancels the request). If intent drops, the phase stays until `START`, which ends at once, or until the timeout. | MPSL signals (`START` at priority 0; others in FG `service`); FG. |
| `blocked` | No request outstanding. RADIO is MPSL's. | `BLOCKED` (low priority, inside `service`). | `R:coex_service` re-requests if intent remains and the rate bound allows, writing `requested` first (`EAGAIN` restores `blocked` or `cancelled`). `SESSION_IDLE` → `idle`. No intent → `idle`. Deinit → `closing`. | FG. |
| `cancelled` | As `blocked`. | `CANCELLED` (low priority). | As `blocked`. | FG. |
| `granted` | RADIO, TIMER0 and the in-slot PPI are ours, and radio phases run. | `START`, which captures the timing, checks H10 and arms CC0 and, with listening intent, CC1. If the mask is free, it also runs the START work (power-cycle RADIO, program 802.15.4 mode and staged settings, resume the saved continuation) and then enables the RADIO line. With the mask held it leaves the line disabled and sets `start_pending`; mask exit runs the START work with `count` still 1, and only its final section (Decision 2, Exit step 3) enables the line. | CC0 margin → `ending` (the callback tears down and returns `END` when the mask is free). Disable, Sleep without a live operation, Deinit, a fault, the age cap, or no intent → `ending` through `STOP` and the kick. `EXTEND` returns stay `granted` (no `extending` phase, see above). | Priority-0 callback; mask exit. |
| `ending` | The driver tears down: stop or finish the radio phase, wait for DISABLED (`T_disable_cap`), power-cycle RADIO, retire PPI 14–16, clear RADIO INTEN, disable and unpend the RADIO line, clear TIMER0 INTEN and events. | CC0 margin; `STOP`; fault; age cap; no intent. | The callback returns `END` → `ending_wait_idle`. | Priority-0 callback (teardown by the callback when the mask is free, otherwise by mask exit with `count` still 1, then the kick). |
| `ending_wait_idle` | No slot; `END` returned. RADIO is MPSL's. | `END` returned. | `SESSION_IDLE` → `idle` (and `R:coex_service` requests in the same call if intent remains). Deinit → `closing`. No request is attempted here (H3). | FG. |
| `closing` | `mpsl_timeslot_session_close` called; waiting for `SESSION_CLOSED`. | Deinit from any no-slot phase, which writes `closing` and `lp_wake` by compare-and-swap from the phase it read, under the mask, before it calls `mpsl_timeslot_session_close`. If `START` won the race (`requested` → `granted`), the swap fails and Deinit ends that slot first, as from a slot phase. | `SESSION_CLOSED` → `closed`. Close returns `EAGAIN` (already closed) → `closed`. | FG. |

Re-request rate bound (`timeslot.rst:186-189`: a re-request after `BLOCKED` "is likely" blocked
too, and costs CPU):
- `R:coex_service` issues at most one request per call.
- After `BLOCKED` or `CANCELLED`, it issues none sooner than `T_reblock`.
- After `EAGAIN`, it issues none before the next `SESSION_IDLE` or the next call at least
  `T_reblock` later.
- `request_after` is on the CC5 agenda (Decision 7), so a consumer that waits for `notify` is
  woken when the bound passes (Decision 12).

New radio phase, added to the [ieee802154.md](ieee802154.md) phase table:

| Phase | Hardware doing | Entered by | Left by (event or call) | Owner of the transition |
| --- | --- | --- | --- | --- |
| `slot_wait` | An admitted TX, ED, CCA or RSSI sample, or RX intent, waits for radio time. Outside a slot: no RADIO access. Inside a slot: an `EXTEND` for the waiting procedure's need is in flight or was refused, and RADIO keeps the listening arm of `backoff` if idle RX is on, else stays disabled. TIMER3 runs; response-window cutoffs, CSMA backoffs and the CC5 agenda stay armed. | Admission outside a slot, or inside one with `need > left`; slot `ending` with a live operation or intent (the continuation is saved, as `after_stop` saves one today). | Re-admission (`need ≤ left`) at `START` and at each `EXTEND_SUCCEEDED` resumes the continuation (`rx`, `backoff`→`tx_cca`, `tx`, `ed`, `cca`, RSSI sample). A refused extension inside a slot: TX counts a CSMA denial (NB/BE advance, `backoff`); ED, CCA and RSSI keep waiting, CC1 stops extending the slot, and the next episode requests `L(need)`. Re-admission after `EXTEND_SUCCEEDED` runs from the TIMER3 pend with a 295 µs `T_readmit` allowance. A procedure asks for the current deficit plus `L_ext` (548 µs), including that allowance. If the available time is still short at re-admission, the resolver checks the new deficit and can ask again within the slot age and operation deadlines. Outside a slot, a CSMA denial (`BLOCKED`/`CANCELLED` of the CCA's request) → NB/BE advance, `backoff` (under `.escalate_starved` before the HIGH request, a denial is pending and the TX keeps waiting, Decision 1). CC5 deferral deadline → terminal (Decision 6). Window expiry → no event. Disable, Sleep, Deinit → `off`. | Masked resolver; FG for explicit stops. |

### 2. Ownership

These are new and changed fields. "Driver mask" means `R:DriverMask` (Decision 2). The
priority-0 callback can preempt a mask holder. While `count > 0` it writes no mask-guarded
field; it writes only the fields marked "priority 0 only" and the atomic flags.

| Field | Written by | Read by | Guard |
| --- | --- | --- | --- |
| `slot.phase` | Callback (`requested`→`granted` at START, →`ending`, `ending`→`ending_wait_idle` at END); mask exit (→`ending`); FG in `R:coex_service` and entries (the outside-a-slot phases) | Resolver admission, FG entries, `R:coex_service`, mask entry and exit, the kick | One word. The callback writes →`ending` only when `count == 0` (else mask exit does), and `requested`→`granted` and →`ending_wait_idle` at any time: a mask holder re-reads the phase inside the PRIMASK section of mask exit and of the kick before it touches the RADIO line or TIMER0. FG writes the outside-a-slot phases under the mask, each as a compare-and-swap from the phase it read (an exclusive load and store, which a callback that preempts it makes fail; on failure the writer re-reads and decides again). FG writes `requested` before `mpsl_timeslot_request` and `closing` before `mpsl_timeslot_session_close`, never after the call returns (section 1). |
| `slot.count` (mask nesting) | `R:DriverMask` entry and exit; it stays 1 while exit runs pending work and becomes 0 only in the final PRIMASK section (Decision 2) | Callback (mask held?) | Written inside PRIMASK; read at priority 0, which cannot interrupt a PRIMASK section. |
| `slot.start_pending`, `slot.end_pending` | Callback when it finds `count > 0` (never `end_pending` while `slot.exit_work` is `teardown` or `torn_down`) | Mask exit | Atomic flags; taken by mask exit inside PRIMASK before acting, `end_pending` first (Decision 2, Exit step 2). |
| `slot.exit_work` (`none`, `start`, `teardown`, `torn_down`) | Mask exit: in the PRIMASK section that takes a flag, after its teardown's `END` kick, and `none` in its final section | Callback at CC0, CC1 and CC2 while `count > 0`; mask exit | Written by mask exit only, inside PRIMASK or by a single-word store; read at priority 0. |
| `slot.action` (`NONE`, `EXTEND(n)`, `END`, `STOP`) | The kick (mask exit, FG stops, the resolver's in-slot extension requests) | Every TIMER0 signal (CC0, CC1, CC2) | Written inside the kick's PRIMASK section after a phase check, never over a higher-ranked action (Decision 5); the callback takes it with an atomic swap to `NONE`. |
| `slot.ext_for`, `slot.ext_result` | Callback when it returns `EXTEND` and at `EXTEND_*` | Callback; the resolver (from the TIMER3 pend the callback raises) | Priority 0 only for `ext_for`; `ext_result` is an atomic word taken by the resolver. |
| `slot.timer_deferred` | TIMER3 ISR when its mask entry is refused, after it disables the TIMER3 NVIC line | Callback at `END` and `EXTEND_SUCCEEDED` (clears it and re-enables and pends TIMER3 unless quarantined) | Atomic flag. The TIMER3 NVIC line is disabled exactly while it is set. |
| `slot.request_wanted` | Resolver and FG when intent rises outside a slot; callback at END with live intent; `R:coex_service` on `EAGAIN` and `BLOCKED` | `R:coex_service` | Atomic flag, set from any context and taken by `R:coex_service` with an atomic swap before it requests. |
| `slot.lp_wake` | FG on entering `requested` or `closing` (before the MPSL call, with the phase), the callback on entering `ending_wait_idle`; cleared on leaving them | The SWI5 handler (`B`), which pends TIMER3 while it is set (Decision 12) | Atomic flag. |
| `slot.wake_req` | Callback (`END` with live intent) and the SWI5 handler (`lp_wake` set), each before it pends TIMER3 | `R:timer_interrupt`, which swaps it clear under the mask and sets `notify_pending` | Atomic flag (Decision 12, Wake). |
| `slot.signal_flags` (`blocked`, `cancelled`, `session_idle`, `session_closed`) | Low-priority signals inside `mpsl_low_priority_process` | `R:coex_service` after it returns | Atomic flags. `SESSION_CLOSED`'s context is not specified (`mpsl_timeslot.h:105`), so its handler only sets a flag. |
| Callback return records | Priority-0 callback initializes the action record. Lower-priority signals return permanently initialized NONE storage. | MPSL after each callback returns | Both records are stationary. A priority-0 callback can interrupt a lower-priority callback without changing that callback's return action. |
| `slot.denied_in_hold` | Resolver when an attempt is denied; cleared by mask exit in its final section and by the callback at its return when `count == 0` | Resolver, before it runs a due backoff | Driver mask, or priority 0 with the mask free (section 3). |
| `slot.request` | FG | MPSL | Static storage; written only in a waiting phase, before `requested` is written and the request is made. |
| `slot.high_requested` | Request builder | CSMA denial handling | Driver mask. Sticky from the operation's HIGH request through terminal, including on-air progress. |
| Request intent and priority | The builder records the owning operation generation for a HIGH or CSMA request and derives priority from the live deadline. | Request acceptance and denial handling | Driver mask. RSSI completion, timeout, retune and cancellation drop the RSSI deadline. |
| `rx_settings` staging (`ieee802154.md` `rx_settings`) and `tx_power` staging | FG setters, `configure` | START (applies before resuming), the in-slot resolver as today | Driver mask; applied by the START work, which runs with the mask free or at mask exit. |
| `rssi_cache` (value and channel) | Resolver in slot takes the sample; FG `rssi` raises the intent and consumes the sample | FG `rssi` | Driver mask. |
| `adjustment` (TEMP) | `R:coex_service` from `hal.ble.temperature`, once per second | Resolver (RSSI, ED, LQI, CCA) | Driver mask. Replaces the CC5 TEMP sample of a single-radio image. |
| `random` seed | Init from `hal.ble.coex_random_bytes` (before any mask hold, since it needs the priority-2 RNG IRQ); on `Timeout`, today's fallback mix (`R:3084`, device ID with `hal.time` in place of RTC0) and a `coex_stats` counter | Resolver | Unchanged guard after Init. |
| `notify` hook delivery | `R:timer_interrupt` at priority 1 (today the RADIO IRQ at priority 0: `R:829`, `R:987`, `R:1441`, `R:2366`) | Consumer callback | Unchanged Notify swap. The callback now runs at priority 1 and must not call MPSL or the driver (as today: "schedules a drain outside the ISR", `I:Notify`). |
| `notify_pending` delivery | Resolver pends TIMER3, not RADIO; the slot-layer wakes of Decision 12 set it too, from `slot.wake_req` when the source cannot take the mask | `R:timer_interrupt` | Unchanged guard. RADIO is MPSL's vector, and a pend there outside our slot would reach MPSL. |
| Denial receipt time | `R:slot_signal` records the first BLOCKED or CANCELLED receipt on the HAL boot-time clock. | Foreground request service consumes the receipt with its signal flag and compares it with request submission. | Both run in thread mode via the MPSL low-priority process and foreground pump. |
| Compare programming age and TIMER0 samples | CC0/CC1 programming and the masked CC2 kick record the arm time. TIMER0 callback records peak samples with the INTEN and deadline result. | Foreground via `R:Radio.coex_stats`. | Callback owns CC0/CC1 and runs after the CC2 kick's short critical section. |
| Coexistence counters (`R:Radio.coex_stats`) | Callback (priority-0-only counters) and resolver (saturating) | FG snapshot | PRIMASK protects the snapshot, including the paired timing fields. |

#### Clock epochs and deadline ownership

TIMER3 absolute ticks wrap within an Enable epoch. A live procedure never compares ticks
from two epochs. The BLE HAL clock on RTC1 survives a TIMER3 restart.

| Timestamp or deadline | Clock and writer | Carry, rebase or retirement | Host exercise |
| --- | --- | --- | --- |
| `slot.timing.start` | TIMER3; START samples TIMER3 before TIMER0. | The earlier TIMER3 sample keeps its margin at or before the physical margin. Each START replaces the anchor. Extensions preserve it. | START gives TIMER3 no more time than TIMER0 |
| `slot.timing.end` | TIMER3; START adds the request length, successful extension adds its grant. | Valid only inside this grant. Readers use the atomic timing generation. Replaced at next START. | TIMER0 callback extension boundaries |
| `slot.timing.margin` | TIMER3; START subtracts `M` from end, successful extension advances it. | Used for entry and admission until END. Reprogram CC0 when margin moves. | Exact-budget completion and mask-entry tests |
| `slot.timing.age_limit` | TIMER3; START adds the configured clock drift cap duration. | Survives extensions unchanged. Replaced at next START. | Extension arithmetic and callback age bound |
| TIMER0 CC0 margin | Current slot; callback programs it from the mapped margin. | Reprogram after extension. Consume on margin and retire at END. | Exact-budget completion at CC0 |
| TIMER0 CC1 extension | Current slot; callback programs it before margin. | Consumed on extension decision. Reprogram on success, or retire at END. | CC0–CC2 denial tests |
| TIMER0 CC2 kick | Current slot; kick programs the compare for the current action. | Retire on consumption or when CC0/CC1/END wins. | Kick rewrite and CC0–CC2 denial tests |
| TIMER0 CC3 counter capture | Current slot; snapshots TIMER0 when read. | Transient sample. CC3 never owns an interrupt. | Orphaned compares |
| `slot.request_after` | TIMER3; foreground service sets the rate bound after EAGAIN, BLOCKED or CANCELLED. | Survives normal slot transitions. Clears on expiry, session close or successful Enable after TIMER3 restart. | Request pacing across restart |
| `slot.requested_at` | HAL time; foreground stamps the request before the MPSL call. | Carries if the request survives Disable. A fresh request replaces it. | Request age across restart, both early and late |
| Submitted MPSL timeout | Duration; request builder caps the difference between now and the operation/RSSI deadline or escalation threshold. | Retained with the request until the next submission. | Request size and capped/due timeout |
| `slot.defer_at` | TIMER3; admission sets it, SFD, ED sample or CCA result can move it forward. | Retained across slot end, backoff and ACK drain. A committed arm withdraws CC5 for this deadline. Settle it before another attempt or sample; terminal and Disable clear it. | On-air ACK wait deferral and ED sample completion |
| `slot.defer_interval` | Duration; snapshotted from configuration at admission. | Used through all backoffs/samples of this operation. Replaced by the next admission. | On-air ACK wait deferral and ED sample completion |
| Escalation threshold | TIMER3; derived as the live intent deadline minus half its interval. | Progress moves the threshold. Accepted HIGH stays with the operation generation until terminal; RSSI completion, timeout and retune remove its own threshold. | NORMAL then HIGH denial after SFD, RSSI timeout and retune |
| `slot.rssi_intent.expiry` | TIMER3; set when the entry raises intent. | Carries across grants. Sample, expiry, retune, Disable or close retire the intent. Cached value has no age. | RSSI admission and cached sample/timeout |
| `slot.rssi_sample_at` | TIMER3; resolver adds settle time to RXREADY capture. | Belongs to that RX arm and retires with it. Cancelling intent retires its RXREADY interrupt too. | Expired RSSI intent and suspended receiver tests |
| `deadline` (CC1) | TIMER3; current phase programs its next protocol compare. | Retire with its phase, or hand over to a surviving window/backoff before END or cancellation. | Cancelled CC1 owners |
| `backoff_tick` | TIMER3; busy assessment or first backoff draws an absolute expiry. | Carries across grants. Take once before next CCA, or retire on TX terminal/Disable. | Cross-slot retry and cancelled CC1 owners |
| `poll_response.end_deadline` | TIMER3; derived from accepted pending-bit ACK END. | Carries across grants until cutoff, retune, new operation or Disable. | Response-window cancellation and CC1 ownership |
| `close.watchdog` | TIMER3; armed on a retained close. | Ends with close consumption, retirement or fault; cannot carry to a replacement arm. | Masked stopping and orphaned compares |
| `tx.on_air_end` | TIMER3; PHYEND capture anchors sender ACK cutoff. | Applies through drain of that attempt. The next attempt owns a new capture and cutoff. | Retained ACK drain and on-air deferral |
| `measurement_origin` | TIMER3 CC0; ED READY or CCA RXREADY capture. | One measurement holds the origin through result and deferral refresh. Retire it with the arm, including between ED samples. | ED progress across grants, exact ED/CCA budgets |
| `rx_ready_tick` | TIMER3 CC0; packet RXREADY capture. | Valid only until that RX arm retires. | RSSI admission, timeout and cache tests |
| `capture_prime` and arm captures | TIMER3; driver primes sentinel, PPI produces arm captures. | Consume before ending that arm. Re-prime on replacement or new grant. | Masked BCMATCH and retained ACK drain |
| RX settings history ticks | TIMER3; foreground stamps a generation when it commits. | Pin settings by captured END while the arm owns them. END and new arm retire stale generations. | Private settings cutover |
| Immediate ACK CC0 launch | TIMER3; RX END plus hardware launch offset. | Retire launch PPI/compare on completion, cancellation or failure. Recompute for the next ACK. | Exact ACK budget and callback threshold tests |
| `public_time` | Public monotonic microseconds; resolver accumulates validated timer increments. | Keeps its value across Disable/Enable while the handle is owned. | Public observations and clock-stall tests |
| `public_tick` | TIMER3; resolver stamps each advance. | Enable rebases it to the new timer without moving public time backwards. | Timer restart and public clock observation |
| `progress_rtc` | RTC1; resolver stamps last TIMER3 progress. | Enable resets the observation anchor. | Stalled TIMER3 tests |
| `slot.mask_started_at` | TIMER3; outer-mask entry stamps the hold. | Ends at final mask exit or transition to START/teardown work. | Mask deferral and margin-held tests |
| `slot.extension_finished_at` | TIMER3; successful procedure/idle extension stamps the pending result. | Read once at re-admission. END invalidates undelivered extension latency. | Extension wake and re-admission tests |
| `slot.temp_due` | HAL time; foreground temperature service sets its next sample time. | Survives TIMER3 restarts. Removed with the handle. | Foreground and live phase entry tests |
| Lifecycle startup, stop and closure wait origins | HAL time; each lifecycle invocation takes its own origin. | Invocation-local. Independent iteration limits apply even if HAL time stops. | Stopped clock and missing lifecycle completion |

#### Resource ownership

| Resource | Single-radio 802.15.4 image (today) | Coexistence image |
| --- | --- | --- |
| RADIO | Driver, RADIO vector at priority 0 | MPSL. Ours from `START` to `END`; RADIO interrupts reach us as `MPSL_TIMESLOT_SIGNAL_RADIO`. Power-cycled at each `START` and before each `END` (`nrf_802154_trx.c:717`, `:884-890`; sequence at `R:2967-2982`). |
| RADIO NVIC line | Driver | Enabled by us after the START work (by the callback, or by mask exit's final section after a held `START`), disabled and unpended before `END` (`mpsl.rst:141`). Masked by `R:DriverMask` only inside our slot. |
| TIMER0 | Unused by the driver | MPSL. Ours inside a slot: "No stack will … access … the TIMER0 peripheral during the timeslot" (`mpsl_timeslot.h:338-339`). CC0–CC3 per Decision 5; the fixed PPI channels at their ends per H10. Written through `microzig.chip.peripherals.TIMER0` directly, because `hal.timer` has no `.timer0` in a BLE image ([nrf-ble.md](nrf-ble.md) lines 751-753). |
| TIMER3 | Driver, priority 0 | Driver, priority 1. Runs across slots (Decision 7). CC5 is the coexistence agenda. |
| RTC0 | `rtc_elapsed` during Init (`R:3017`); `R:sample_clock` (`R:1066-1086`); the RNG fallback (`R:3084`) | MPSL. All three use `hal.time` (RTC1 in a BLE image). |
| HFCLK | `TASKS_HFCLKSTART`, left running | `hal.ble.coex_hfclk_request` from Enable to Disable; slots use `coex_hfclk` (default `XTAL_GUARANTEED`). No HFXO wait in Init. |
| TEMP | Driver: Init sample, then CC5 every 1 s | MPSL. `hal.ble.temperature` (`mpsl_temperature_get`, about 50 µs, "same execution priority as `mpsl_low_priority_process`", `mpsl_temp.h`) from `R:coex_service`. |
| RNG | Driver: 8 seed bytes at Init | `entropy.zig` owns it in a BLE image; the seed comes from the bounded `hal.ble.coex_random_bytes`. |
| PPI | 17 (capture into TIMER3 CC3: ADDRESS in TX, END in RX), 18 (capture into CC4: PHYEND in TX, ADDRESS in RX), 19 (ACK launch; RXREADY or READY→TIMER3 CC0 for In-place RSSI and the measurement origin; EGU3→DISABLE and TIMER3 CC0 to stop a frame on air) | SDC owns 17–31 (`sdc_soc.h` `SDC_PPI_CHANNELS_USED_MASK`); the timeslot grants only 19 (`timeslot.rst:16-22`), and MPSL reserves 19, 30 and 31 (`mpsl.rst:32`). The three routes move to 14, 15 and 16, enabled only inside a slot. The fixed channels 20–27 stay SDC's; the driver only reads their `CHEN` bits (H10). The driver writes `CH[n].EEP/TEP` and `CHENSET/CHENCLR` through `microzig.chip.peripherals.PPI` directly. The public `ppi.Channel` operations reset the chip for reserved channels in a BLE image (`ppi.zig:16-21`, `:41-58`), and in a coexistence image 14–16 join that reserved set for applications. |
| EGU3 channel 15 | Driver: stops a frame on air and captures TIMER3 together | Unchanged. |
| CCM, AAR, ECB | Unused | SDC and MPSL, unchanged. |
| SWI5 | Unused | MPSL low-priority signal, unchanged. |
| NVIC priorities 0 and 1 | 0: RADIO, TIMER3 | 0: MPSL only. 1: TIMER3 only. Applications use 2 or lower (Invariants). |

### 3. Events × phases

These are slot-layer events. "Mask held" is the cell DRIVER_DESIGN.md asks for: the event
arrives while the foreground, a handler or TIMER3 holds `R:DriverMask` (`count > 0`), including
the pending-work loop at mask exit, where `count` stays 1 (Decision 2).

The high-priority signals (`START`, `TIMER0`, `RADIO`, `EXTEND_*`) run at priority 0. The others
run in FG inside `hal.ble.service`.

| Event (context) | `closed` | `idle` | `requested` | `blocked` / `cancelled` | `granted` | `ending` | `ending_wait_idle` | `closing` | Mask held | Cleared |
| --- | --- | --- | --- | --- | --- | --- | --- | --- | --- | --- |
| `START` (0) | impossible (no session) | impossible (no request: `requested` is written before any request call) | → `granted`: capture timing; H10 check (on failure: count, fault `radio_reset`, return `END` with nothing armed); arm CC0, and CC1 with listening intent; START work. With no intent left: tear down and return `END`. | impossible (no request: as `idle`) | impossible (`timeslot.rst:74`) | impossible | impossible: `R:coex_service` writes `requested` before it calls `mpsl_timeslot_request`, so a request accepted here (H3 false) is already in `requested` | Close raced the start (Deinit wrote `closing` before its close call): return `END` with nothing touched; stay `closing` | Capture, check, arm CC0/CC1; set `start_pending`; return `NONE`. The RADIO line stays disabled, as it is outside a slot (the hold began before `START`, so entry step 3 did not run); the callback does not enable it. Mask exit runs the START work with `count` still 1 and enables the line in its final section, or tears down and kicks if intent dropped. | n/a (signal) |
| TIMER0 CC0 margin (0) | impossible | impossible | impossible | impossible | Take `slot.action` (an `EXTEND` is dropped: its procedure sees a refusal). → `ending`; tear down and return `END`. | `END` pending or teardown done: return `END`. Otherwise finish the teardown now and return `END`. | impossible | impossible | Take the action as in `granted`. `slot.exit_work` = `none` or `start`: set `end_pending`, return `NONE`; mask exit tears down with `count` still 1 and kicks `END`, inside `M`. `teardown` (a mask-exit teardown in progress): return `NONE` without setting the flag; that teardown kicks `END`. `torn_down`: return `END`. | `EVENTS_COMPARE[0]` in the callback, before any re-arm |
| TIMER0 CC1 idle extension (0) | impossible | impossible | impossible | impossible | Take `slot.action`. `EXTEND(n)` or `END` is returned; `STOP` is handled as at CC2 (tear down and return `END`). Else, with `ext_for` clear and the return at least 87 µs before the end, return `EXTEND(ext(x))`: x is the waiting procedure's `need − left`, else a frame's outstanding need, else the adaptive listening step with listening intent; `ext_for` records which. Nothing to extend, or a waiting procedure was refused in this slot: disarm CC1, CC0 ends the slot. | Take the action (`END` is returned, as at CC2); disarm | impossible | impossible | Same, touching only priority-0 fields, except `STOP`, which follows the CC2 Mask held cell | `EVENTS_COMPARE[1]` in the callback |
| TIMER0 CC2 kick (0) | impossible | impossible | impossible | impossible | Return the swapped `slot.action`: `EXTEND(n)`; `END` → `ending_wait_idle`; `STOP` → tear down, return `END`; `NONE` if CC0 or CC1 took it | As `granted` | impossible | impossible | `EXTEND` and `END` as in the cell. `STOP`: with `slot.exit_work` = `none` or `start`, set `end_pending` and return `NONE`; with `teardown`, return `NONE` without the flag; with `torn_down`, return `END` | `EVENTS_COMPARE[2]` in the callback |
| `RADIO` (0) | impossible (line disabled) | impossible | impossible | impossible | Run the resolver for RADIO events (today's `R:radio_interrupt` body). BCMATCH in `rx` and END with an owed ACK may return `EXTEND` (Decision 4), unless `ext_for` is set. | Finish the teardown wait | impossible | impossible | impossible: the line is NVIC-masked while the mask is held, so the event stays pending until mask exit | per [ieee802154.md](ieee802154.md) |
| `EXTEND_SUCCEEDED` (context of the signal that returned `EXTEND`) | stale: count, ignore | same | same | same | New end, `margin3`, CC0, CC1 and age check, under `slot.gen`; pend TIMER3 if `timer_deferred`. RADIO origin (`count` is 0 there): continue in this context (the frame keeps receiving, or the ACK is armed). TIMER0 origin: store `ext_result` and pend TIMER3; the masked resolver re-admits the waiting procedure. | stale: count, ignore | same | same | TIMER0 origin only (RADIO never runs under a hold): priority-0 fields and `ext_result` only | n/a |
| `EXTEND_FAILED` (same) | stale: count, ignore | same | same | same | Old end; CC0 decides. RADIO origin, BCMATCH: a frame that fits without its ACK keeps receiving and its ACK is decided at END; one that does not fit is stopped now (`rx_error.aborted`). RADIO origin, END: the ACK is withheld (`ack_sent = false`). TIMER0 origin: store `ext_result` and pend TIMER3; the resolver applies the refusal rule of `slot_wait`. | stale: count, ignore | same | same | As `EXTEND_SUCCEEDED` | n/a |
| `BLOCKED` (FG) | impossible | stale: count, ignore | → `blocked`; `request_after` = now + `T_reblock`; CSMA denial if the request was a CCA's (pending, not busy, under `.escalate_starved` before the HIGH request, Decision 1) | impossible | stale (request already served): count, ignore | stale: count, ignore | stale: count, ignore | ignore (close in progress) | Delivered in FG `service`, which never runs inside a mask hold | n/a |
| `CANCELLED` (FG) | impossible | stale: count, ignore | → `cancelled`; as `BLOCKED` | impossible | stale: count, ignore | stale: count, ignore | stale: count, ignore | ignore (close cancels) | As above | n/a |
| `SESSION_IDLE` (FG) | impossible | stay `idle` (duplicate, H2): count | stale (our request is pending): count, ignore | → `idle`; re-request in the same service call if intent remains and `request_after` has passed | stale: count, ignore | stale: count, ignore | → `idle`; re-request in the same call if intent remains | stay `closing` | As above | n/a |
| `SESSION_CLOSED` (context unspecified; flag only) | stay `closed` | → `closed` with the handle still owned (unexpected: counted): ops terminal `Aborted`, radio `off`, and the owner disabled as by `disable` (intent dropped, `hfclk_release` in this `R:coex_service` call). Only Deinit leaves this state (section 4, `closed`, owned). | as `idle` | as `idle` | impossible before `END` (close is issued only outside a slot) | impossible | as `idle` | → `closed` | Flag only | n/a |
| `mpsl_timeslot_request` result (FG call; `requested` and `lp_wake` were written before it, section 1) | not issued (no session) | 0 → nothing to write: the phase is `requested`, or `granted` if `START` already came. `EAGAIN` → restore `idle` and clear `lp_wake` by compare-and-swap from `requested`, keep `request_wanted` (H3). `EINVAL` → programming error: reset through the BLE glue reset path (PRIMASK, then `NVIC_SystemReset`) (host test T1 proves it unreachable). `ENOENT` → `closed` by compare-and-swap from `requested`, as an unexpected `SESSION_CLOSED` (counted). | not issued (one request at a time) | as `idle`, restoring `blocked` or `cancelled` on `EAGAIN` | not issued | not issued | not issued until `SESSION_IDLE` | not issued | The phase and `lp_wake` writes are under the mask; FG releases the mask before the call | n/a |
| `INVALID_RETURN`, `OVERSTAYED` (0) | Programming errors in every phase. `INVALID_RETURN` is unreachable by construction (T1 covers every return against the 200 µs and 87 µs limits) and resets through the BLE glue reset path (PRIMASK, then `NVIC_SystemReset`) if reached. `OVERSTAYED` is followed by MPSL's assert (`mpsl_timeslot.h:106-108`); T7 and T8 count it as a failure. | same | same | same | same | same | same | same | same | n/a |

Radio events and the slot (changes to the [ieee802154.md](ieee802154.md) events table):

| Event | `slot_wait` | Radio phase inside a slot | At CC0 margin (no extension) | Cleared |
| --- | --- | --- | --- | --- |
| RADIO events (ADDRESS, END, PHYEND, CCAIDLE, CCABUSY, EDEND, RSSIEND, DISABLED, READY, RXREADY, TXREADY) | impossible outside a slot (RADIO not ours); inside one, the listening arm's events as in `backoff` | Delivered as `MPSL_TIMESLOT_SIGNAL_RADIO`; today's handling, plus the BCMATCH and END rows below | Retain current-arm captures and reconcile TX, RX, immediate ACK and measurement results at quiescence before `END`. Give ACK PHYEND, EDEND and CCA results a bounded latch visibility check. An interrupted procedure keeps its abort outcome. | As [ieee802154.md](ieee802154.md); all RADIO events are cleared by the power cycle before `END` |
| RADIO BCMATCH in `rx` (new; armed with BCC = 24 bits, PHR plus frame control, as NCS `BCC_INIT`, `nrf_802154_core.c:95`) | impossible | Read PHR and the AR bit from the RX buffer. `need` = rest of the PSDU + RX END pipeline + the immediate ACK budget if AR. If `need > left`, return `EXTEND(ext(need − left))` from this signal; a refusal follows `EXTEND_FAILED`. | n/a (the frame was extended or stopped at BCMATCH) | `EVENTS_BCMATCH` cleared by the resolver; BCC set at each RX arm |
| ADDRESS without END by the margin | impossible | n/a | Owned data RX reports `rx_error.aborted`. Sender ACK RX settles through the missing-ACK path. | Power cycle |
| END with an owed immediate ACK whose captured END plus its budget is after the margin | impossible | If an extension can be returned at least 87 µs before the end and within the ACK-arm budget (H8), return an extension for the deficit between TIMER3's margin and the captured END plus its ACK budget; `EXTEND_SUCCEEDED` arms the ACK. Otherwise, or on `EXTEND_FAILED`: deliver the frame with `ack_sent = false`; count. | Deliver the eligible frame with `ack_sent = false` and count the withheld ACK without arming TX. Applies to ordinary, backoff and retained RX. | As today |
| TIMER3 CC1 backoff expiry | `csma_wait_for_slot`: set `request_wanted` for `L(T_tx)`, or keep the outstanding request; NB/BE unchanged while it is pending. `false`: busy (NB/BE advance). | As today if `left ≥ T_tx`; else `EXTEND(ext(T_tx − left))` through the kick, into `slot_wait`; a refusal counts as a denial (NB/BE advance; under `.escalate_starved` before the HIGH request it is pending, Decision 1) | n/a | As today |
| TIMER3 CC1 response-window cutoff | Ends the window with no event | Same | n/a | Cancellation retires CC1 or transfers it to the remaining backoff. Backoff cancellation similarly restores a remaining window. The resolver clears CC1 if neither owns it outside a grant. |
| Orphaned compares | TIMER3 clears an asserted source without an owner. CC0 belongs to an owned close or the immediate ACK, CC1 to its live deadline, and CC5 to the coexistence agenda. | TIMER0 retires the interrupt and latch when it consumes each compare. CC3 is a capture and never owns an interrupt. | END retires TIMER0 compares and the slot PPI routes. TIMER3 retains only live work and notification. | Applies on cancellation and teardown. |
| TIMER3 CC5 agenda (new): earliest runnable deferral, request pacing, RSSI expiry or settle tick | Deferral deadline: terminal per Decision 6; the request stays outstanding and its slot, if it comes, ends at once without intent. `request_after`: progress wake (Decision 12). | The compare for a committed operation is disarmed. Its saved deadline remains through drain and is checked before another attempt or sample; `request_after` as in `slot_wait` | n/a | `EVENTS_COMPARE[5]` in `R:timer_interrupt` before re-arming |
| TIMER3 CC5 TEMP | Removed in a coexistence image | Removed | Removed | n/a |
| Software TIMER3 pend (notify, deferred RX replacement, settings change; from the callback: `ext_result`, `timer_deferred`, `END` with live intent; from SWI5: `lp_wake`) | Delivered by `R:timer_interrupt` | As in `slot_wait` | As in `slot_wait` | NVIC pend clears on entry |
| Fault: bounded RADIO check fails inside a slot | impossible (no RADIO access) | Power-cycle RADIO and verify its reset state and disabled PPI routes before returning `END`; enter fault (`radio_timeout`) and quarantine per [ieee802154.md](ieee802154.md); operations terminal through the fault path | As inside a slot | By the fault path |
| Fault: RADIO verification or the H10 check at `START` fails | impossible | H10: nothing armed, return `END`. RADIO: in the START work, power-cycle and return `END`. Both: fault `radio_reset`, quarantine, count. | n/a | As above |
| Fault: TIMER3 or HFCLK stall confirmed outside a slot | `clock_stalled` fault; retire TIMER3 only, with no RADIO access; withdraw intent (an outstanding request's slot ends at once) | As in `slot_wait`, plus the teardown before `END` | n/a | By the fault path |

If teardown cannot verify RADIO at reset values and its PPI routes disabled, the driver resets
through the BLE glue reset path instead of returning END. The reset reason is the report.
This also applies if any other shared peripheral would be handed back in an unknown state.

A slot-wide extension refusal suppresses further offers. Every later CSMA attempt that still
needs an extension takes one denial through the same NB/BE policy, including backoffs that
expire while the radio is listening and attempts whose kick was queued before the refusal.
An earlier attempt’s denial is consumed before its next backoff runs.

The backoff drawn after a denial can be zero. Its attempt is due at once, but it waits until the
mask hold, with any START work or teardown at its exit, or the callback that took the denial ends.
TIMER3, which the driver pends, then runs it at the latest. One mask hold therefore takes at most one
denial, and `T_mask_max` does not depend on how many zero backoffs are drawn in a row.

### 4. Entry points × phases

Columns are slot phases; "Waiting" is the waiting phases of section 1. `closed` is split: the
unowned column is today's unowned column of [ieee802154.md](ieee802154.md) (Entry points,
lines 1249-1291), except where the cell names a coexistence change, and the owned column is a
handle whose session closed unexpectedly (section 3, `SESSION_CLOSED` and request `ENOENT`).
Within `granted`, the radio phase rules of [ieee802154.md](ieee802154.md) apply unless stated.
In the Waiting and `requested` columns, a disabled owner first gets today's disabled-owner
guards (the `off` column of ieee802154.md, such as `disable` succeeding and `receive` returning
`InvalidState`); a cell describes the enabled owner unless it names both.

Every entry first checks PRIMASK (Decision 2, caller context). In a coexistence image,
`Radio.init`, `Radio.deinit`, `enable` and `disable` then check IPSR: they are thread-mode only,
and from a handler they return `InvalidState` with no effect. Every NORMAL entry in thread mode
then runs `R:coex_pump`, and one that raised intent runs `R:coex_service` again after it releases
the mask, so its request goes out in the same call. In handler mode an entry only sets
`request_wanted` and the progress wake (Decision 12).

| Call | `closed`, unowned | `closed`, owned | Waiting | `requested` | `granted` | `ending` | `closing` |
| --- | --- | --- | --- | --- | --- | --- | --- |
| `Radio.init` | Requires `hal.ble` initialized (`InvalidState` before). Seeds from `hal.ble.coex_random_bytes` before any mask hold, then opens the session (`ENOMEM` → `Busy`) → `idle`. No RADIO, RTC0, TEMP or HFXO access. | `Busy` (occupied) | `Busy` (occupied) | `Busy` | `Busy` | `Busy` | `Busy` |
| `Radio.deinit` | Run: no-op, as today (`ieee802154.md:1250`) | Unread-backlog rules as today; then release the handle with no close call (the session is already gone) → unowned | Unread-backlog rules as today; close the session → `closing`; wait in FG for `SESSION_CLOSED`, pumping `service`, bounded by 100 ms on `hal.time`; on timeout, reset through the BLE glue reset path (PRIMASK, then `NVIC_SystemReset`) (the session state is unknown) | As Waiting (close cancels the request) | Explicit stop: kick `STOP`, wait with the mask free for `ending_wait_idle`, then close | Wait for `ending_wait_idle`, then close | Wait for `closed` |
| `configure` | `InvalidState`, as today | Stage; no RADIO write | Stage the settings; no RADIO writes; applied at the next `START` | Stage | Stage and apply as today, with the settings cutover wait released between checks (Decision 2) | Stage | `InvalidState` |
| `ieee802154_radio` | Run: return the inert facade, as today | Runs | Runs | Runs | Runs | Runs | Runs |
| `queued_event_count` | Run: 0, as today | Runs (diagnostic) | Runs | Runs | Runs | Runs | Runs |
| `radio_interrupt` | Compile error in a coexistence image (RADIO is MPSL's; Decision 13) | same | same | same | same | same | same |
| `timer_interrupt` (TIMER3, priority 1) | Run: return without dispatch, as today | Ignored (driver disabled) | Backoff, window, deferral and notify work; may set `request_wanted` | Same | Same, plus admission against `margin3` | Same; no new admission | Ignored |
| `capabilities`, `receive_sensitivity` | Run: the same bits and −100 dBm, as today | Runs | Runs | Runs | Runs | Runs | Runs |
| `now_us` | Run: inert observation without hardware access, as today | Last valid clock value | TIMER3 advances while enabled, including outside a grant | Same | Same | Same | Last valid clock value |
| `state` | Run: Disabled, as today | Disabled | Logical overlay: Receive while RX intent waits | Same | Same | Same | Same |
| `enable` | `InvalidState`, as today | `InvalidState`: there is no session (Deinit, then Init opens a new one) | Already enabled: run NORMAL and return success, as today (`ieee802154.md:1260`). Disabled: `hal.ble.hfclk_request` outside the mask (`NotInitialized` → `InvalidState`; `HfclkUnavailable` → `Timeout`, not applied); start TIMER3; no RADIO access (RADIO verification moves to the first `START`) | As Waiting | Already enabled (a disabled owner's slot ends in the `START` callback, or in the mask exit that took `start_pending`, before a thread-mode entry can run): run NORMAL and return success, as today | As `granted` | `InvalidState` |
| `disable` | Run: no-op, as today (`ieee802154.md:1261`) | Succeeds: already disabled | Synchronous as today: saved results, drop intent, `hfclk_release` | Drop intent (`START` ends at once); release | Explicit stop: kick `STOP`; returns after `END` with RADIO powered off and back on; then release | Wait for `ending_wait_idle`; release | `InvalidState` |
| `sleep` | `InvalidState`, as today | `InvalidState` (disabled, as today) | Drop RX intent | Drop RX intent | Mode stop as today, its DISABLED wait bounded by `T_disable_cap` (Decision 2); then `STOP` through the kick if no operation or intent is live | Drop RX intent | `InvalidState` |
| `receive` | `InvalidState`, as today | `InvalidState` (disabled, as today) | Record intent; `request_wanted` for `L(S_idle)` | Record intent (the slot, when it starts, serves it) | Today's rules | Record intent; the next episode serves it | `InvalidState` |
| `receive_at` | Null vtable slot, as today | same | same | same | same | same | same |
| `transmit` | `InvalidState`, as today | `InvalidState` (disabled, as today) | Admit (FIFO reservation as today), arm the CC5 deferral, `request_wanted` for `L(T_tx)` → radio `slot_wait` | Admit; the outstanding request serves it if long enough, else the attempt extends in the slot | Admit; start if `T_tx ≤ left`, else `EXTEND` through the kick, into `slot_wait` | Admit into `slot_wait` | `InvalidState` |
| `energy_scan` | `InvalidState`, as today | `InvalidState` (disabled, as today) | Admit into `slot_wait`, arm the CC5 deferral, `request_wanted` for `L(need)` | Admit | Admit; samples run only in a slot | Admit into `slot_wait` | `InvalidState` |
| `cca` | `InvalidState`, as today | `InvalidState` (disabled, as today) | As `energy_scan` | Admit | Admit; a CCA cut by the margin is impossible by admission | Admit into `slot_wait` | `InvalidState` |
| `rssi` | `InvalidState` (In-place RSSI step 1, as today) | `InvalidState` (disabled, as today) | A sample taken for the last intent on the current channel → return and consume it; else raise the RSSI intent, `request_wanted`, return `Busy`; an intent older than `T_defer` → `Timeout` (Decision 11) | Same | Today's rules | As Waiting | `InvalidState` |
| `poll` | Run: null, as today | Today's rules: saved results, including the `Aborted` terminals of the close | Today's rules | Same | Same | Same | Today's rules (saved results) |
| `fault_pending` | Not pending, zero count, as today | Same | Same | Same | Same | Same | Same |
| `coex_stats` | Diagnostic, no prologue or pump: a snapshot under the mask; after Deinit, the last counters | Same; the unexpected close is counted | Same | Same | Same | Same | Same |
| `set_notify` | Run: no-op, as today | Notify swap as today | Same | Same | Same | Same | Same |
| `set_pan_id`, `set_short_address`, `set_extended_address`, `set_pan_coordinator`, `set_promiscuous`, `set_deliver_bad_fcs` | Run: no-op without a write, as today (`ieee802154.md:1272-1276`); `set_deliver_bad_fcs` returns `InvalidState`, as today | Stage in `rx_settings`; no RADIO write | Stage in `rx_settings`; no RADIO write; applied at `START` | Stage | Today's publication, cutover wait released between checks | Stage | `InvalidState` |
| `set_rx_on_when_idle` | Run: no-op without a write, as today (`ieee802154.md:1284`) | Stage; no request (no session) | Stage; changes RX intent (may request or drop) | Stage; intent | Today's rules (idle-policy close) | Stage; intent | `InvalidState` |
| `set_tx_power` | `InvalidState`, as today | Stage | Stage; TXPOWER is written at `START` (today `R:2936` writes it at once) | Stage | Write as today | Stage | `InvalidState` |
| `set_cca_threshold` | `InvalidState`, as today | Stage | Stage; CCACTRL is written when a CCA is prepared in a slot (`R:1810`) | Stage | As today | Stage | `InvalidState` |
| `set_src_match_enabled`, `add_src_match`, `remove_src_match`, `clear_src_match` | `set_src_match_enabled` and `clear_src_match`: no-op without a write; `add_src_match` and `remove_src_match`: `InvalidState`; all as today (`ieee802154.md:1280-1283`) | Memory-only tables; run as today | Memory-only tables; run as today | Run | Run | Run | `InvalidState` |
| `get_tx_power`, `get_promiscuous`, `get_cca_threshold` | 0, false and `InvalidState`, as today | Return the staged value | Return the staged value | Same | Same | Same | Same |
| `receive_blocking`, `transmit_blocking`, `energy_scan_blocking`, `cca_blocking` | Query `fault_pending`; no clock, submission or poll, as today | The underlying calls' rules for a disabled owner | They loop on `poll`/`now_us`, which pump (Decision 12); the caller deadline bounds them, and TIMER3 keeps `now_us` advancing | Same | Same | Same | Same |
| `hal.ble.service` → `R:coex_service` | No-op | Applies the close once (terminals, `hfclk_release`); then no-op | Apply signal flags; request if `request_wanted` and the rate bound allows, with the capped timeout (Decision 3); escalate per `coex_priority`; TEMP when due | Apply signal flags; TEMP | TEMP; counters | TEMP | Apply `SESSION_CLOSED` |
| Fault while the driver is enabled | n/a | n/a | `clock_stalled` path: retire TIMER3, no RADIO access | Same; the slot, when it starts, ends at once | Teardown, power cycle, `END`, quarantine | Complete the teardown, `END`, quarantine | n/a |

### 5. Timing budget

`M` is the margin: the TIMER0 CC0 margin compare fires at slot start + granted length − `M`.

| Quantity | Value | Source (document, section) | Used in |
| --- | --- | --- | --- |
| Slot length | 100 µs to 100,000 µs per request | `mpsl_timeslot.h` `MPSL_TIMESLOT_LENGTH_MIN_US`, `_MAX_US` | Request lengths |
| Earliest timeout | Up to 256,000,000 − 1 µs | `mpsl_timeslot.h` `MPSL_TIMESLOT_EARLIEST_TIMEOUT_MAX_US` | Not used: every request's timeout is capped at `T_req_max` and the intent's next deadline (Decision 3) |
| Start jitter | 1 µs (nRF52) | `mpsl_timeslot.h` `MPSL_TIMESLOT_START_JITTER_US` | +1 tick on `start3` |
| `START` latency | 10 µs allowance, with a measured maximum of 8 µs at START. TIMER0 counts from the slot start per `timeslot.rst`; capturing TIMER0 and TIMER3 back to back removes the elapsed START latency from the slot-end calculation. | T7, H1; `mpsl_timeslot.h:330-332`, `timeslot.rst:121-122` | `slot.end3`, `slot.margin3`, `T_start` |
| `T_start_work` | 140 µs allowance for power cycle, programming, staged settings and continuation. Peak 129 µs. | T7 | `T_start`, hold bounds |
| `T_start` | 10 + `T_mask_max` + 140 = 425 µs | Rows here | `L(need)` |
| `L(need)` (first request length) | `max(100, 1588 + need)` µs, since `T_start` + `M` = 425 + 1163 µs. Listening requests 2588 µs. The largest TX with CCA and ACK requests 8264 µs. | Decision 3 | Every first request |
| `T_req_max` | Longest request timeout; proposed 10 ms, below `T_escalate`, swept in T5 | Design parameter; bounds the H6 cases | Request timeouts |
| Extension | ≥ 200 µs; returned ≥ 87 µs before the end; ≤ 25 µs processing | `mpsl_timeslot.h:52` `EXTENSION_TIME_MIN_US`, `:58` `EXTENSION_MARGIN_MIN_US`, `EXTENSION_PROCESSING_TIME_MAX_US` | `ext()`; CC1 placement |
| `T_ext_inflight` | 25 µs processing + 150 µs handler = 175 µs. The instrumented handler reached 138 µs, including paths that settle radio work. | `mpsl_timeslot.h` `EXTENSION_PROCESSING_TIME_MAX_US`; T7 | `M`, entry wait |
| `L_ext` | 25 + 3 + 225 + 295 = 548 µs. Procedure extensions request `max(200, deficit + 548)` µs. | Rows here | `ext()` |
| `T_readmit` | 295 µs = `T_mask_max` + 20 µs TIMER3 dispatch allowance, with 96 µs measured in the final soak. RADIO-origin extensions continue in the callback. The driver uses the same conservative extension length formula for both. | T7; TIMER3 dispatch allowance is provisional | `L_ext`; `slot_wait` |
| `T_kick` | `K_kick` = 3 TIMER0 ticks from the CC2 write (TIMER0 at 1 MHz, `mpsl_timeslot.h:333`); at most one rewrite (Decision 5). Measured kick section peak 1 µs. | Design constant; T1; T7 | `M`, `L_ext` |
| `T_entry` (TIMER0 callback entry) | 225 µs allowance, including MPSL dispatch and interference before callback entry. Peak 208 µs measured from an armed CC1 compare. | T7 | `M`, `T_ext_lead`, entry wait, `L_ext`, procedure service |
| `T_mask_max` (ordinary mask hold) | 275 µs, giving 30 µs headroom over the 245 µs soak peak at transmit. Applies to ordinary holds that overlap a grant. START work and teardown have separate allowances. | T7 (TIMER3 captures) | `M`, `T_start`, mask entry, `T_ext_lead`, `T_setup`, `T_service`, `T_readmit` |
| `T_disable_cap` | 50 µs wait for DISABLED, then power cycle. NCS caps its wait at 50 µs worth of loop cycles (`nrf_802154_trx.c:146`); the expected ramp-down is 6 µs (`nrf_802154_procedures_duration.h` `MAX_RAMP_DOWN_TIME`) | NCS sources | `T_teardown` |
| RADIO power cycle | Open measurement (POWER = 0 then 1, then the `R:reset_radio` program at `R:2967-2982`). PS v1.11 §6.20, POWER register: switching the peripheral off and on resets it (unverified here). | T7 | `T_teardown`, START work |
| Completion visibility | Coexistence result visibility allowance after DISABLED, bounded by TIMER0 and an iteration cap | PS v1.11 §6.20 for RADIO events and shortcuts. Driver allowance fits within terminal service in the margin. | Immediate ACK and measurement settlement |
| `T_teardown` | 160 µs allowance for the DISABLED wait, completion visibility, power cycle and PPI/INTEN/NVIC retirement. Peak 79 µs in the soak and 147 µs in the earlier faulting run. | T7 and rows above | `M`, entry wait, hold bounds |
| Drift | Slot age × (HF ppm + LF ppm). HF: ±50 ppm, the BLE active clock requirement (Core v6.2 Vol 6 Part B §4.2.1), met by the held HFXO. LF: the accuracy given to MPSL, 250 ppm on the XIAO crystal and 500 ppm on RC ([nrf-ble.md](nrf-ble.md) lines 1973-1974). MPSL schedules on LFCLK; TIMER0 and TIMER3 count HFCLK (`mpsl_timeslot.h:332-337`, `timeslot.rst:117-129`). | As cited | `T_drift_cap`, age cap |
| `T_drift_cap` | 100 µs | Design constant | `M` |
| Slot age cap | `T_drift_cap` / (HF + LF ppm): 181 ms on RC (550 ppm), 333 ms on the crystal (300 ppm), measured from `START` across extensions (H4: extensions are assumed not to re-anchor drift) | Arithmetic from the rows above | Past the cap: `ending`, then a re-request |
| Margin `M` | `T_ext_inflight` + 2 × `T_entry` + `T_mask_max` + `T_teardown` + `T_kick` + `T_drift_cap` = 175 + 450 + 275 + 160 + 3 + 100 = 1163 µs. Budget an extension already in flight, CC0 and CC2 dispatch, the ordinary hold and teardown, the kick and drift. The 87 µs extension return rule applies to EXTEND; MPSL requires END before the slot end (`timeslot.rst:114-115`). | Rows above | CC0 |
| Mask entry wait | 275 + 225 + 160 = 660 µs to complete teardown if no extension is in flight. Add 175 µs for one already in flight. The independent spin limit uses slot age + M (334496 µs at 250 ppm LF). | Decision 2 and rows above | Foreground and lower-priority mask entry |
| `T_ext_lead` | 275 + 225 = 500 µs before CC0. A failed long listening extension may retry the minimum 200 µs step with at least 25 + 225 = 250 µs left to CC0 and the separate 87 µs end slack. | Decisions 2–3 and rows above | CC1 placement and fallback |
| `T_setup` | 275 µs for register setup and issuing the launch task | `T_mask_max` | Every procedure |
| `T_service` | 275 + 225 + 25 = 525 µs for masked work, callback entry allowance and MPSL extension processing | Decision 2 and rows above | Software TX START, terminal publication, RSSI settle dispatch |
| Immediate ACK from RX END | 192 + 352 + 525 = 1069 µs before the margin for turnaround, ACK PPDU and terminal service. The launch deadline below also applies. | IEEE §§6.4.1, 7.5.6.4.2 via [ieee802154.md](ieee802154.md) "Immediate ACK launch" | ACK admission at END |
| ACK launch arm | PPI TXEN at captured END + 129 µs. The compare must be armed before END + 125 µs (4 µs guard). The 275 µs mask bound alone exceeds this window, so there is no worst-case ACK-arm guarantee under an arbitrary hold. The driver checks actual elapsed time, including any hold and RADIO dispatch. END can ask for an extension only at elapsed < 129 − 4 − 25 − 20 = 80 µs, reserving 25 µs for MPSL and a provisional 20 µs for local work around EXTEND. The final compare check still applies. | [ieee802154.md](ieee802154.md) "Immediate ACK launch"; H8 | ACK admission and END extension |
| `T_tx` (one attempt) | 1325 µs = 275 + 2 × 525 for setup, TXREADY and terminal service. Add RX ramp 40 + CCA 128 if requested, TX ramp 40, PPDU ≤ 4256, and 887 µs to the sender ACK cutoff if requested. Maximum 6676 µs. | [ieee802154.md](ieee802154.md) rows "PSDU", "CCA assessment", "ACK timeout", "RX END pipeline" | TX admission; first request length |
| RX need at BCMATCH | `(PHR − 2) × 32` + 23 µs, plus 1069 µs if AR is set. | IEEE §§6.3, 6.4.1 via [ieee802154.md](ieee802154.md); RX END pipeline row there | BCMATCH extension |
| CSMA backoff | Unit 320 µs | IEEE §§7.4.1–7.4.2, 7.5.1.4 via [ieee802154.md](ieee802154.md); NCS `nrf_802154_csma_ca.c` | Backoff expiry |
| CCA, ED sample | `T_setup` + 40 µs ramp + 128 µs measurement + `T_service` through terminal = 968 µs | IEEE §§6.9.7, 6.9.9 via [ieee802154.md](ieee802154.md) | Measurement admission |
| RSSI sample | A new arm reserves 275 + 40 + 16 + 525 + 4 = 860 µs. A ready arm still reserves 275 + 4 = 279 µs for the sample and publication. | [ieee802154.md](ieee802154.md) "RX settle", "Packet and diagnostic RSSI" | RSSI admission; `L(RSSI need)` |
| `S_idle` | Initial listening request and extension step, 1000 µs. Later listening extensions grow to 16 ms. | Design parameter, Decision 3 | CC1 |
| `T_defer` | Per-operation deferral bound (Decision 6); a `Config` field; proposed default 100 ms, set by T5 (Open questions) | Design parameter | CC5 agenda; request timeouts |
| `T_escalate` | Time without radio time before a HIGH re-request under `.escalate_starved`; proposed default `T_defer` / 2 | Design parameter, swept in T5 | `R:coex_service`; request timeouts |
| `T_reblock` | Minimum spacing of re-requests after `BLOCKED`, `CANCELLED` or `EAGAIN`; proposed 2 ms | Design parameter; `timeslot.rst:186-189` motivates a bound | `R:coex_service`; CC5 agenda |
| Low-priority signal latency | `BLOCKED`, `CANCELLED` and `SESSION_IDLE` wait for the next pump; MPSL wants "at least within a couple of ms" | `mpsl.rst:153` | The listening gap after a refused extension = rest of the BLE event + this latency; a notify-driven consumer is woken for it (Decision 12, Wake) |
| Session close wait (Deinit) | 100 ms bound on `hal.time` | Design constant; `SESSION_CLOSED` timing is unpublished | Deinit |
| BLE connection event | 7500 µs, extension off | `Kconfig:143-147`, `:159-161`; `hci_driver.c:1428-1431` | Decision 10; T5 |
| Protocol switch cost | Informational: NCS measured 185–380 µs per BLE↔802.15.4 switch on nRF52 with a FEM | `nrf_802154/doc/multiprotocol_switching_tables.rst` | Test plan comparison only |
| TEMP | About 50 µs per `hal.ble.temperature`, once per second in FG | `mpsl_temp.h` | `R:coex_service` |

### 6. Spec rules

| Clause | Rule | Host test |
| --- | --- | --- |
| IEEE §7.5.1.4 (unslotted CSMA-CA) | NB and BE advance on a busy CCA and, as in NCS (`nrf_802154_csma_ca.c:458-461`), on a denied slot (`BLOCKED`/`CANCELLED` of the CCA's request, or a refused extension at backoff expiry). With `csma_wait_for_slot`, waiting for a pending request does not advance them; without it, an expiry without slot time is busy at once. Under `.escalate_starved`, a denial before the operation's HIGH request is treated as pending. The wait is bounded by `T_defer`. Counting a denial as busy is NCS's extension of the clause, not the clause itself. | `coex driver: denial bursts preserve CSMA until HIGH, then charge after progress`; `coex driver: no-wait CSMA charges a zero-backoff CCA without granting airtime` |
| IEEE §7.5.6.4.2 (immediate ACK timing) | Never start an ACK that cannot end before the margin; deliver the frame with `ack_sent = false`. The sender retries; duplicate filtering stays in the MAC. | `coex: ACK extension has both independent deadlines`; `coex driver: RX END can extend for ACK and publishes the frame after refusal` |
| IEEE §7.5.6.4.3 (ACK wait) | An ACK wait is admitted with its TX attempt and is never cut by the slot. | `coex driver: admission budgets include CCA, sender ACK and one ED or RSSI sample` |
| `mpsl_timeslot.h`, `timeslot.rst` | The first request is earliest. No request while the session is not idle (handle `EAGAIN`). Actions other than `NONE` only from high-priority signals. The return pointer is static. `EXTEND` is ≥ 200 µs and returned ≥ 87 µs before the end. `END` is returned before the end with RADIO reset. | `coex: extension arithmetic, minimum slack and slot age cap`; `coex driver: low-priority return storage survives a priority-0 extension` |

### 7. Changes to ieee802154.md tables

The implementation PR applies these to [ieee802154.md](ieee802154.md), each guarded "coexistence
image", so the single-radio rows stay as they are. This lane checked them row by row against
ieee802154.md's Code map (line 29), Invariants (lines 39-111), Phases (150-161), Ownership
(172-214), Receive request ownership (220), RADIO arms (739-750), Events × phases (518-539),
Entry points (1249-1291) and Timing budget (1688-1733).

| Table and row | Change |
| --- | --- |
| Invariants, lines 39-42 "Both IRQs run at equal highest priority" | Coexistence image: RADIO events arrive through MPSL at priority 0 and TIMER3 runs at priority 1. The TIMER3 ISR takes `R:DriverMask` explicitly, because it no longer shares a priority with RADIO, and defers instead of waiting when the entry wait would apply (Decision 2). |
| Invariants, lines 43-52 (NORMAL prologue) | Coexistence image: `R:coex_pump` runs before "Settle due deadlines first". Entries that have no NORMAL prologue today (`deinit`, `disable` when enabled, `sleep`; ieee802154.md 1250, 1261-1262) gain none: they reach the slot only through `STOP` or the bounded DISABLED wait. |
| Invariants, lines 53-59 (bounded check, fault model) | Inside a slot the RADIO check is bounded by `T_disable_cap` in TIMER0 ticks with the power-cycle backstop. The IRQ and masked-foreground service bound adds `T_mask_max` and the hold bounds of Decision 2. |
| Invariants, lines 60-78 (non-preemptive admission, Settings pin) and 94-101 (continuations, one terminal) | Unchanged inside a slot; outside a slot no RADIO is armed, so publication only stages. |
| Invariants, lines 79-93 (Settings history bound) | The wait for room is bounded by 4280 TIMER3 ticks, with the mask released between checks inside a slot, and an independent iteration limit (Decision 2, the `R:wait_settings_cutover` row). A slot that ends during the wait retires the arm, and the next check publishes. |
| Invariants, lines 102-111 (preemptive admission, lifecycle teardown, RTC backstop) | The masked DISABLED spin of a fault, enabled Disable or enabled Deinit is bounded by `T_disable_cap` inside a slot and ends the slot with `STOP` through the kick; outside a slot there is no RADIO to stop. The RTC clock-fault backstop reads `hal.time` (RTC1), not RTC0. |
| Phases `off` | "Verified physical off" becomes "no RADIO access". Verification happens at each `START` (power cycle plus program); RADIO verification in Init and Enable moves to `START`. |
| Phases `off`, quarantined | Quarantine covers TIMER3 and the PPI routes. RADIO is always power-cycled before `END`, so quarantine never hands BLE an unverified RADIO. |
| Phases `stopping` | Gains the slot-end close kind (margin, age cap, `STOP` through the kick). |
| Phases `rx` | BCMATCH at 24 bits gains the PHR-sized extension request (Decision 4). |
| Phases `auto_ack` | Entered only if the immediate ACK budget fits before the margin, after the END extension when one is returned (Decision 4). |
| Phases `backoff` | Expiry follows Decision 6. |
| Phases `tx_cca`, `tx`, `ack_rx` | Entered only after `T_tx` admission. At timeout, `ack_rx` closes and resolves without entering `ack_drain`. |
| Phases `ed`, `cca` | Unchanged inside a slot; per-sample admission. |
| Phases (new) | `slot_wait`. |
| Ownership `owner`, `enabled` | Unchanged. |
| Ownership `rx_settings`, `idle_close_pending` | Staged outside a slot; applied at `START`. The idle close's pended RADIO dispatch (line 176) is a TIMER3 pend. |
| Ownership `poll_response` | Unchanged; a window that expires outside a slot ends as today, from TIMER3. |
| Ownership `phase`, `after_stop`, `after_auto_ack`, `stopped_phase`, `operation` through a stop, `stopping_rx`, `close` | Gain the slot-end continuation into `slot_wait`. The teardown is a forced stop through the same records. |
| Ownership compare records `deadline`, `housekeeping`, `temp_deadline` | `deadline` and `housekeeping` unchanged (CC1). `temp_deadline` (CC5 TEMP) is single-radio only; the coexistence image has the CC5 agenda rows (`slot.defer_at`, `slot.request_after`). The CC0 owned-close watchdog keeps its role. |
| Ownership `public_time`, `public_tick`, `progress_rtc` | `progress_rtc` reads `hal.time` (RTC1), not RTC0. |
| Ownership `deadline` | Unchanged (CC1). |
| Ownership `quarantined` | As Phases. |
| Ownership `temp_started` and clock-fault observation | TEMP part: single-radio only. Clock-fault observation: unchanged. |
| Ownership `adjustment` | Written by `R:coex_service` from `hal.ble.temperature`. |
| Ownership `random` | Seed from `hal.ble.coex_random_bytes`; fallback mix as today with `hal.time`. |
| Ownership `notify` | Delivery from TIMER3 at priority 1. |
| Ownership `notify_pending` | Pends TIMER3. |
| Ownership `capture_prime`, `captures` | PPI 14/15 replace 17/18. TIMER3 CC2 is shared with the `START` capture (Decision 7). |
| Ownership synchronous lifecycle stop intent (fault, enabled Disable, enabled Deinit) | Outside a slot: no RADIO access, so the intent only retires TIMER3 and PPI. Inside a slot: the stop is `STOP` through the kick, and the caller waits with the mask free (Decision 2, Explicit stops). |
| Ownership `backoff_tick`, `backoff_listening` | `backoff_tick` unchanged, but after a denial it is due only once the hold ends (section 3); `backoff_listening` is true only inside a slot, because listening needs RADIO. |
| Ownership RX owner capture and owed continuation | Unchanged inside a slot; a slot end with an owed continuation follows the `rx` slot-end rows (section 3). |
| Ownership `rx_channel`, `packet`, `tx`, `tx_attempt`, `pending_rx`, `rx_settled`, `measurement_channel`, `ed_samples`, `queue`, `read_index`, `queued`, `reservation`, `rx_reserved`, `fault`, `overrun`, `delivered`, `operation`, `I:IEEE802154_Radio.ptr` | Unchanged; their writers run only in a slot or touch memory only. |
| Receive request ownership `rx_request`, `next_request`, `arm_request` (220) | Unchanged; an RX arm happens only in a slot, so `arm_request` binds at the arm inside it. |
| RADIO arms `off` (739) | "CC5 stays armed only in enabled idle" becomes: CC5 is the coexistence agenda, armed while enabled whenever a deferral deadline or `request_after` is pending (Decision 7). No RADIO INTENSET, as today. |
| RADIO arms `off`, quarantined (740) | "Disables the two NVIC lines" becomes: disables the TIMER3 line. The RADIO line is touched only inside a slot; a quarantine entered there disables and unpends it in the teardown before `END`, and outside a slot it is MPSL's. |
| RADIO arms (741-750), every other row | Arms only inside a slot; the teardown clears INTEN and the power cycle resets the rest. PPI 16 replaces 19 in the `rx` In-place RSSI route (RXREADY→CC0), the `auto_ack` launch and the `tx_cca`, `ed` and `cca` measurement-origin routes (RXREADY or READY→CC0). PPI 14/15 replace 17/18 wherever they appear. The `rx` row also arms BCMATCH with BCC = 24. |
| Events: RADIO RXREADY … READY (518-528) | Arrive as `MPSL_TIMESLOT_SIGNAL_RADIO`, only in a slot; "ignored while off" stays true, because the line is disabled outside a slot. A BCMATCH row is added (section 3). |
| Events: TIMER3 compare 0 (529), 1 (531), 2–4 (530) | Unchanged. |
| Events: TIMER3 compare 5 / TEMP DATARDY (532) | Single-radio only; the coexistence image has the CC5 agenda row. |
| Events: software RADIO notification (533) | Becomes a software TIMER3 pend. |
| Events: races (534-536, 538-539) | Unchanged inside a slot. The slot-end teardown is a new forced stop that uses the same reconciliation. Row 539 (RX END vs settings publication): outside a slot there is no RX, so publication only stages. |
| Events: bounded RADIO check fails (537) | Inside a slot, adds power cycle and `END`; outside a slot, only the TIMER3/HFCLK part applies. |
| Entry points (1249-1291), every row | As section 4 of this doc: one row each. `configure`, setters and `set_tx_power` stage outside a slot. `radio_interrupt` is a compile error. `timer_interrupt` runs at priority 1. `set_notify` delivers from TIMER3. `rssi` follows Decision 11. `enable` maps the HFCLK errors. The blocking wrappers pump. |
| Timing: Immediate ACK launch | Uses the observed END age to account for mask delay and MPSL RADIO dispatch, and reserves 25 µs processing for an END extension (H8). |
| Timing: IRQ and masked-foreground service (1702) | Names priority 1 for TIMER3, `R:DriverMask` as BASEPRI plus the RADIO line, and `T_mask_max` inside a slot. |
| Timing: HF crystal startup (1708), RNG seed and TEMP (1709), TEMP retirement (1710), RNG retirement (1711) | Single-radio rows. |
| Timing: TIMER3 retirement (1712) | Also retires CC5 as the coexistence agenda. |
| Timing: PPI and RADIO retirement (1713) | PPI 14–16; RADIO retirement includes the power cycle. |
| Timing: TIMER3 phase `off` (1715) | CC5 runs as the coexistence agenda in enabled idle, not TEMP. |
| Timing: RADIO wait budget (1727) | Inside a slot: `T_disable_cap` in TIMER0 ticks with an independent iteration bound and power-cycle recovery (answers the open question at `ieee802154.md:2165` for coexistence images). |
| Timing: Sleep and accepted retune (1728) | Inside a slot, the DISABLED wait is bounded by `T_disable_cap`; outside a slot there is no radio to stop, so only the mode change runs. |
| Timing: Settings history retention and wait (1729) | The wait releases the mask between checks. |
| Timing: Init and enable (1732), Disable and deinit (1731) | HFCLK through `hal.ble`; session open and close; the close wait bound. |
| Timing: Portable blocking wrappers (1733) | They pump. |
| Timing: RADIO timestamp capture (1695) | Unchanged: it names the CC3 and CC4 roles, not PPI channel numbers (the routes move to PPI 14/15, Ownership `capture_prime`). |
| Timing: Idle-policy close (1730) | The close's pended RADIO dispatch is a TIMER3 pend; outside a slot there is no RX to close, so the change only stages. |
| Code map `R:Radio.finish_rx_transition` (29) | `R:Radio.defer_rx_replacement` hands the replacement arm to a pended TIMER3 dispatch, not a RADIO one (as the deferred replacement at line 1010). |
| Timing: all other rows (1688-1694, 1697-1701, 1703-1707, 1714, 1716-1726) | Unchanged. |
| Spec rules | Add the rows of section 6. |
| Interface consumer trace | Add the section 8 outcomes and the section 9 trace. |

### 8. Public API behavior under preemption

| Situation | Single-radio image today | Coexistence image |
| --- | --- | --- |
| Frame on air while BLE has the radio | Received | Not received, no event (as if the radio were tuned away). `coex_stats` counts the blocked and cancelled requests. |
| BLE activity due while our frame is mid-air | n/a | The extension request at BCMATCH, sized from the PHR, decides. If it is refused, a frame that ends before the margin is still received; one that cannot is stopped at BCMATCH with `rx_error.aborted`. |
| Our immediate ACK does not fit the slot | ACK sent | END asks for an extension for the ACK; if it is refused or cannot be returned within the ACK-arm budget, the frame is delivered with `ack_sent = false`. |
| `transmit` with no slot | Starts at once (after CSMA) | Waits in `slot_wait`; `tx_started` and `tx_done` come later. |
| CSMA backoff expires without slot time | n/a | `csma_wait_for_slot`: the CCA runs when the pending slot starts; a denial counts as busy. Without it: busy at once. |
| No usable radio time for `T_defer` | n/a | TX: `channel_access_failure`. ED, CCA: `Aborted`. |
| TX attempt or ACK wait cut by slot end | n/a | Admission reserves the full attempt. If the slot ends first, an unfinished TX reports `aborted` and a missing sender ACK takes the retry or `no_ack` path. |
| `rssi` outside a slot | Reads RSSI | `Busy` with a one-sample intent; the next call on that channel returns the sample taken for it, whatever its age; `Timeout` after `T_defer` without a slot. |
| Energy scan across BLE events | Contiguous | Sampled only in slots. The duration counts sampled time. The deferral deadline is measured from admission or the last sample, whichever is later. |
| 100% BLE scan duty | n/a | `.ble_first`: TX/ED/CCA end by `T_defer` (a CSMA TX sooner if denials exhaust NB) and `rssi` times out. `.escalate_starved`: they get time at HIGH priority. |
| `state()` | Logical state | Same logical state; Receive while RX intent waits for a slot. |
| `now_us`, timestamps | TIMER3 | Same TIMER3, continuous across slots. |
| Notify callback | Runs from the RADIO IRQ at priority 0 | Runs from TIMER3 at priority 1. After protocol timer retirement, TIMER3 remains available for software pends once its peripheral interrupt sources are verified clear. Slot-layer progress (a re-request due, a session signal) also wakes it (Decision 12), so a consumer that sleeps until notify keeps the requests going. |
| Deinit after a drained fault | Standalone quarantine rules | End the grant, release HFCLK, verify TIMER3 retirement and close the session. A fresh Init can then acquire it. If local retirement cannot be verified, Deinit reports `HardwareFault` and retains ownership. |
| Init, Deinit, Enable or Disable from a handler | Today's lifecycle rules | `InvalidState`, with no MPSL call or state change. |
| BLE host API | n/a | Unchanged. Connection events are 7.5 ms and not extended (Decision 10), so a long BLE data burst spans more connection intervals. |

### 9. Interface consumer trace

No portable entry point, event or enum value is added, so the trace covers changed behavior and
the three widened doc comments.

| Consumer | Calls affected | Effect | Answer to the DRIVER_DESIGN.md questions |
| --- | --- | --- | --- |
| OpenThread platform ([#50](https://github.com/valthon/microzig/issues/50)) | `otPlatRadioTransmit` → `transmit`; `otPlatRadioTxDone` | `channel_access_failure` after `T_defer` maps to `OT_ERROR_CHANNEL_ACCESS_FAILURE`; OpenThread's MAC retries it like a busy channel | Correlation and buffer lifetime unchanged; the TX buffer stays owned until `tx_done`, which may come later |
| OpenThread platform | `otPlatRadioReceiveDone` | `rx_error.aborted` → `OT_ERROR_ABORT`, which OpenThread accepts from a radio | Event completeness unchanged: one RX result per owned frame |
| OpenThread platform | `otPlatRadioEnergyScan` | The scan takes longer in wall time; `Aborted` at `T_defer` | One terminal per scan holds |
| OpenThread platform | `otPlatRadioGetRssi` | `Busy` → the platform returns its last value or `OT_RADIO_RSSI_INVALID` and polls again; `Timeout` → `OT_RADIO_RSSI_INVALID` | Unavailable: defined; never a permanent retryable state |
| Notify consumers (`set_notify`): the driver's host tests (`R:4394`, `R:4399`, `R:4597`), `drivers/src/base/ieee802154_radio_tests.zig:463`, `port/nordic/nrf5x/README.md` (line 395, "can run under the driver's interrupt"), and the new `selftest/coex.zig` | Hook delivery | Runs at priority 1 from TIMER3, not priority 0 from RADIO, and also for slot-layer progress with no event to poll (Decision 12); the consumer's `poll` returns null and pumps. No in-tree firmware consumer relies on priority 0; the README sentence still holds. | Notification: a progress-only wake already exists (`notify_pending`); one coalesced wake per drain, unchanged |
| `examples/nordic/nrf5x/src/selftest/ieee802154.zig`, `ieee802154_passive.zig` | All | None: single-radio images, byte-identical | n/a |
| `drivers/src/base/ieee802154_radio_tests.zig`, ESP portable driver | All | None in code. Doc comments widen for `channel_access_failure`, `rssi` and the `Aborted` measurement results | Same meaning across ports: "no radio time" is channel access failure for TX and `Aborted` for measurements; ESP already ends a coexistence-rejected ED with `Aborted` |
| Blocking wrappers (`transmit_blocking`, `energy_scan_blocking`, `cca_blocking`, `receive_blocking`; `I:500-570`) | All | Each loop iteration calls `poll(.preserve_fault)` and `now_us`, whose prologues run `R:coex_pump`, so `BLOCKED`, `CANCELLED`, `SESSION_IDLE` and re-requests are serviced inside the wait. TIMER3 advances `now_us` across slots, and the caller deadline bounds the wait. | Do not spin on a stopped clock: holds. T6 runs a blocking TX across BLE events. |
| BLE host and `hal.ble` users (`selftest/ble.zig`, `ble_gate.zig`, `usbd`) | `init`, `enable`, `service`, `hfclk_request` | BLE-only images unchanged. Coexistence: `init` also sets the session count; `enable` sets event length and extension; `service` also runs `R:coex_service`; the HFCLK request count includes the driver's | `service` cadence also bounds 802.15.4 re-request latency |
| Applications using PPI | `ppi.Channel` | Coexistence: 14–16 refused, as 17–31 are in a BLE image | Unavailable: refused at run time with the existing reset |
| Applications using NVIC priorities | `microzig.interrupt.set_priority` | Coexistence: priority 0 and 1 not allowed; the coex self-test checks IPR at boot | Documented in [nrf-ble.md](nrf-ble.md) and [interrupts.md](interrupts.md) |
| `examples/nordic/nrf5x/src/compile_error/ble_ownership.zig` | Ten cases | Per Decision 13: seven keep failing with the "has no member named" text; `ieee802154_init` and `ieee802154_timer_interrupt` stop being failures (the `coex` example builds them); `ieee802154_radio_interrupt` stays | n/a |

## Hypotheses and how they are settled

Each of these is a point Nordic has not published. The design works in both outcomes unless the
row says otherwise.

| Id | Hypothesis | Design if false | Test |
| --- | --- | --- | --- |
| H1 | TIMER0 counts from the slot start (`timeslot.rst:121-122`: "started from zero at the start of the timeslot"), so TIMER0 read at `START` entry equals the `START` latency. `mpsl_timeslot.h:332` says only that TIMER0 "is reset when" `START` triggers. | `start3` is then the signal time and the real end is earlier by the latency: `M` gains the measured `START` latency, taken from the margin-floor sweep, and `T_start` keeps it. | T7 margin-floor sweep in a debug image that counts `OVERSTAYED` across a reboot: H1 fails if the floor exceeds the measured terms of `M` by more than the start jitter. T7 also logs TIMER0 at `START` entry: H1 fails if it reads 0–1 ticks at every `START`. |
| H2 | `SESSION_IDLE` follows `BLOCKED` and `CANCELLED` | Handled both ways: `blocked`/`cancelled` re-request on the rate bound, and `SESSION_IDLE` there is legal | T1 fake MPSL in both orders; T6 bench signal log |
| H3 | `mpsl_timeslot_request` returns `EAGAIN` while the session is not idle (`mpsl_timeslot.h`, request return codes) | The driver waits for `SESSION_IDLE` after `END`. `EAGAIN` elsewhere remains rate-limited. | T1 holds the request until `SESSION_IDLE`. T6 logs return codes. |
| H4 | Extensions do not re-anchor the LF/HF drift, so drift grows with age from `START` | Conservative as designed; if they re-anchor, the age cap can be relaxed | T7 margin-floor sweep at long ages |
| H5 | `XTAL_GUARANTEED` costs no scheduling delay while the driver holds HFCLK | `coex_hfclk = .no_guarantee` becomes the default | T5 A/B, interleaved |
| H6 | `BLOCKED` on an earliest request comes as soon as MPSL finds no start within `timeout_us`. The round-one NORMAL denial counters were sampled at foreground service, leaving callback timing open. | The design covers both outcomes. If `BLOCKED` comes only at the timeout, every timeout is capped (Decision 3), so a late `BLOCKED` delays the next request by at most `T_req_max`. If it comes early (H6 true), a CSMA TX would see many denials before `T_escalate`; under `.escalate_starved` those denials do not advance NB or BE before the HIGH request (Decision 1), so the HIGH request still goes out at `T_escalate`. Under `.ble_first`, an early `BLOCKED` ends a CSMA TX sooner with `channel_access_failure`, as in NCS. | T6 compares the BLOCKED callback receipt time with the foreground request submission time and timeout. T6 self-test that fails on hardware: under 100% scan with `.escalate_starved`, a TX admitted while a listening request is outstanding reaches a HIGH request within `T_escalate` + `T_reblock` + 5 ms, and a terminal within `T_defer` of admission or last on-air progress, whichever is later |
| H7 | `.escalate_starved` causes no BLE disconnect, because first-priority "about to time out" connections still win (`scheduling.rst:50-55`) | `.escalate_starved` is documented as unsafe for links; default unchanged | T5 at every interval with zero-disconnect bar |
| H8 | RX END service and ACK setup usually fit before the 125 µs arm deadline, including 25 µs processing when END extends for the ACK. | The actual-time checks withhold late ACKs. If measured loss warrants it, evaluate presetting the ACK compare at BCMATCH. | T7 measures elapsed END-to-arm with and without an END extension. The pre-extension service counter is partial. |
| H9 | `.escalate_starved` is the public-API equivalent of NCS's raised `rsch` priorities (the `rsch`→MPSL mapping is in the closed service layer) | The option stays; the doc drops the equivalence claim | Read-only: a future nrfxlib release or Nordic documentation |
| H10 | Inside our slot, the TIMER0 and fixed-PPI state is what NCS's use of them implies: `PPI.CHEN` bits 20–27 clear (no fixed route from TIMER0 CC0–CC2, BCMATCH, READY, ADDRESS or END to RADIO, TIMER0, AAR or CCM, `ppi.zig:26-33`), `TIMER0.SHORTS` = 0, `BITMODE` 32-bit, and the CC0–CC3 interrupts ours. The timeslot docs grant RADIO, TIMER0 and PPI 19 (`timeslot.rst:16-22`, `mpsl_timeslot.h:338-339`) and say nothing about `CHEN`. NCS drives TIMER0 CC0–CC3 (`nrf_802154_trx.c:593`, `:1519`, `:1569`) and BCMATCH (`:1185`) inside MPSL slots on TIMER0 (`nrf_802154_peripherals.h:89-90`) without touching channels 20–27. | Bits 20–27 set: save them at `START`, clear them, and set the saved bits again after the teardown, before `END`; T7 then also checks that nothing else changed `CHEN` during the slot. `SHORTS` set: save, clear and restore the same way. `BITMODE` below 32: compares modulo the width (no compare is set more than 2^16 µs ahead). | Every `START` reads `CHEN`, `SHORTS` and `BITMODE` before it arms anything. A mismatch counts, faults `radio_reset` and returns `END` (section 3), and the T3 and T7 self-tests fail on a nonzero count. T7 also counts unexpected TIMER0 signals. |

## Test plan

All tests are hands-free:
- Every image starts its test at boot and reports over USB CDC (XIAO nRF52840) or USB
  Serial/JTAG (ESP).
- Reflashing is UF2 for the XIAO nRF52840 and the ESP bench flow for the peers.
- There is no wiring between boards.
- Radio comparisons are interleaved in one sitting, never compared across sittings.

The bench:
- **Device under test:** XIAO nRF52840 running a new `selftest/coex.zig` (BLE peripheral plus
  802.15.4 node in one coexistence image). At boot it checks the NVIC priorities (no application
  line at 0 or 1).
- **802.15.4 peer:** ESP32-H2 running the portable bench image (`ieee802154_bench.zig` peer role,
  channel 25, PAN 0x1234).
  - It sends a sequence-numbered stream with AR set at a fixed rate.
  - It ACKs the DUT's frames in hardware.
  - Every frame carries its own cumulative TX, ACK-received and RX counts, so the DUT computes
    both directions without a second link.
- **BLE peer:** ESP32-C6 running a central like `selftest_coex_ble_peer.zig`. It connects to the
  DUT, subscribes, and logs notifications, counter gaps, links made and disconnect reasons.

| Id | What | Verdict source |
| --- | --- | --- |
| T1 | Host tests against a fake MPSL. Covers: every Events × phases cell, including stale signals and both orders of H2 and the wait for idle in H3; every Entry points × phases cell; every request return (`0`, `EAGAIN`, `EINVAL`, `ENOENT`); the callback return table at the 200 µs and 87 µs boundaries and `S_idle` ≥ 200; `ext()` arithmetic; the BCMATCH need from PHR and AR, and the END ACK extension against the 87 µs return and ACK-arm limits; `L(need)` with `T_start` and the capped request timeout, including a deadline already due (no request issued); admission arithmetic per radio phase; the rssi consume rule (a caller retrying slower than any age gets the sample on its next call); the kick: its phase check against a slot that ended, the single missed-compare rewrite, and CC0 taking the action first; mask deferral (`start_pending`, `end_pending`), including CC0 during mask-exit START work and during mask-exit teardown (`count` stays 1), CC0 during that teardown followed by CC2 `END` and the loop's re-check (no second teardown), and both flags set at once (`end_pending` wins, no START work); `START` delivered by the fake MPSL inside `mpsl_timeslot_request`, and between its return and the caller's next instruction, from every waiting phase (the phase ends `granted`, never `requested`); `START` racing Deinit's `closing` write; every foreground phase write against a callback that changes the phase between its read and its write; the mask entry rule, including an extension that moves the margin during an entry wait and a refused TIMER3 entry (`timer_deferred`: the refusal check, disable and flag set exclude END between the steps, and the ISR runs once until the callback re-enables its line at `END` or `EXTEND_SUCCEEDED` unless quarantined); PRIMASK set at entry; Init, Deinit, Enable and Disable called with IPSR ≠ 0 (`InvalidState`, no MPSL call, no state change); every Entry points cell of the owned `closed` column, including Deinit releasing the handle without a close call; error mapping (Enable HFCLK, rssi `Timeout`); CSMA denial vs pending (`csma_wait_for_slot` both values); under `.escalate_starved`, prompt `BLOCKED` on every NORMAL request (H6 true) leaves NB and BE unchanged until the HIGH request at `T_escalate`, and a denial after it advances them even after on-air progress moves the escalation deadline; `T_defer` scope across backoffs and retries. | `zig build test` in `port/nordic/nrf5x` |
| T2 | Byte identity: no-radio, BLE-only and 802.15.4-only images against the base commit | `scripts/image_compare.sh` |
| T3 | Interleaved A/B/C windows: A = 802.15.4 only (BLE idle, not advertising), B = BLE only (802.15.4 disabled), C = both. Each window measures 802.15.4 RX delivery and ACK success in both directions, TX outcomes (`acked`, `no_ack`, `channel_access_failure`), BLE notification delivery, and BLE disconnects with reasons, reported per BLE connection interval. Repeated cycles. Pass: zero BLE disconnects in C (Decision 14); 802.15.4 loss per interval is reported without a pass threshold. | DUT report; the C6 log for BLE gaps |
| T4 | Compare mode A against the same H2/DUT traffic built with `-Dexample=selftest_coex -Dcoex-154-only=true`. The latter emits `image=ieee802154_only` and runs the A windows with the standalone driver. A matched BLE-only image is a separate baseline. | DUT report |
| T5 | Sweeps, interleaved: BLE connection interval (7.5 ms, 30 ms, 100 ms); advertising only; scanning at several duty cycles up to window = interval; 802.15.4 RX-on-when-idle on and off; `S_idle`; `coex_priority` `.ble_first` vs `.escalate_starved` (H7); `coex_hfclk` A/B (H5); `T_defer`, `T_escalate` and `T_req_max` values. Zero BLE disconnects in every cell. | DUT report with `coex_stats` |
| T6 | Edge cases forced on the bench: maximum-length frames at a slot end (aborted RX counted, never a fault); ACK withheld near the margin; TX deferral to `T_defer` since admission or the last on-air progress under 100% scan duty; a `transmit_blocking` across BLE events (the pump); `rssi` under BLE load (`Busy` then a value, `Timeout` at 100% scan); Disable and Deinit while a slot is granted; ED and CCA across BLE events; the signal and request-return log for H2, H3, H6; the H6 self-test (under 100% scan with `.escalate_starved`, a TX admitted while a listening request is outstanding reaches a HIGH request within `T_escalate` + `T_reblock` + 5 ms and a terminal within `T_defer` of admission or last on-air progress, whichever is later); a consumer that sleeps in WFI and runs only on `notify`, with TX, ED and `rssi` across BLE events, which must reach a terminal for each; `rssi` retried every 50 ms under BLE load, which must return a value. | DUT report |
| T7 | Measurements kept as design constants: the longest in-slot `R:DriverMask` hold (`T_mask_max`); `T_entry` for TIMER0 signals and captured END age for RADIO ACK arming; TIMER0 at `START` (H1); the power cycle and teardown time; RADIO dispatch against the 129 µs ACK arm (H8); margin slack at each `END`; a margin-floor sweep in a debug image that counts `OVERSTAYED` across a reboot (H1, H4); the H10 `CHEN`, `SHORTS` and `BITMODE` check count, which must be zero, and unexpected TIMER0 signals; the kick's PRIMASK section length (`T_kick`); `T_start_work`; the `EXTEND_*` handler time (`T_ext_inflight`) and `T_readmit`; the longest hold that starts before `START` and straddles into the slot. | DUT report |
| T8 | Soak: C windows for an hour with no reset, no MPSL assert, no `OVERSTAYED` and no BLE disconnect | DUT report |

## Prior art

- **[nrf-ble.md](nrf-ble.md), "Coexistence with the 802.15.4 driver".** This design completes
  that sketch, which covered: a timeslot session; RADIO only between `START` and the slot end;
  extensions for continuous RX; re-request after block or cancel; and the resource moves. Kept.
  It differs in three places:
  - TIMER3 moves to priority 1, rather than "below 0".
  - The driver mask becomes BASEPRI sparing priority 0. This is the fallback that doc names at
    lines 733-734.
  - The claim that Nordic's multiprotocol 802.15.4 work is unreadable is narrowed. The
    `nrf_802154` driver core, its CSMA-CA, its critical section and its scheduler interface
    (`rsch`) are open source (BSD-3, `nrf_802154/LICENSE`); only the service layer library with
    the MPSL arbiter is closed.

  The resource table and the PRIMASK open question there are reused.
- **Nordic MPSL timeslot API** (`mpsl/doc/timeslot.rst`, `mpsl_timeslot.h`, nrfxlib v3.4.2).
  Reused as the arbitration mechanism, with its documented patterns: the TIMER0 margin compare,
  extension, an earliest re-request after a refused extension, and blocked and cancelled
  handling. Read for behavior only.
- **NCS `nrf_802154` multiprotocol.** Sources: `nrf_802154_core.c`, `nrf_802154_rsch.h`,
  `nrf_802154_csma_ca.c`, `nrf_802154_procedures_duration.h`, `nrf_802154_critical_section.c`
  and `nrf_802154_trx.c`; docs `multiprotocol_support.rst` and `rd_limitations.rst`.
  - Reused:
    - the BLE-first policy;
    - no TX started without a slot that holds its full duration;
    - the duration formulas;
    - frame-plus-ACK time requested once the frame header is known;
    - CSMA waiting for slot time by default, and counting a denied slot as busy;
    - RX ended by the slot reported as an error;
    - ED and CCA resuming in the next slot;
    - the critical section that masks RADIO in NVIC only inside the slot, processes deferred
      slot work at exit with its count still held, and stores zero only in the final
      interrupt-disabled section (`nrf_802154_critical_section.c:147-186`), and refuses entry
      near the slot end (`MAX_CRIT_SECT_TIME`);
    - BCMATCH after the PHR and frame control (`BCC_INIT`, `nrf_802154_core.c:95`) to size the
      RX extension from the real frame length (`:2126-2134`);
    - the IRQ priority limit for applications;
    - RADIO power-cycled at slot start and end.
  - Differs:
    - NCS asks its closed scheduler for per-procedure slots through `rsch` priorities. We have only
      the public timeslot API, so frames are protected by admission and extensions, and
      escalation is the `coex_priority` option.
    - NCS maps slot shortage to new error codes (`TIMESLOT_ENDED`, `TIMESLOT_DENIED`). We reuse
      portable codes, so no consumer changes.
    - NCS uses TIMER0 in the slot plus a high-precision TIMER1 and RTC2. We keep one TIMER3.
    - NCS asks for the ACK time separately after its address filter (`nrf_802154_core.c:2240-2245`).
      We ask frame and ACK together at BCMATCH, and if that is refused we keep a frame that fits
      without its ACK and ask again at END for the ACK alone (Decision 4).
- **NCS BLE controller configuration** (`sdk-nrf/subsys/bluetooth/controller/Kconfig`,
  `hci_driver.c`, `subsys/mpsl/init/mpsl_init.c`, v3.4.2). Reused:
  - Extended Connection Events default off with the 802.15.4 driver.
  - Connection event length 7500 µs.
  - Timeslot context memory sized as `MPSL_TIMESLOT_CONTEXT_SIZE` × sessions and set right after
    `mpsl_init`.
- **OpenThread + BLE dynamic multiprotocol (NCS samples).** The same `nrf_802154` + MPSL stack
  under Zephyr, with behavior as above. The NCS documentation's mitigation for 802.15.4 loss is
  longer BLE intervals (`multiprotocol_support.rst:76`), which the T5 sweep measures.
- **ESP coexistence** ([esp-radio.md](esp-radio.md), [esp-ieee802154.md](esp-ieee802154.md)).
  - Reused: the radio combination is chosen at compile time, and an unsupported combination is a
    compile error (`supported_coex_sets`); a coexistence abort of our ACK delivers the frame with
    ACK flags clear; an ED rejected for coexistence ends with `Aborted`.
  - Differs: ESP arbitrates in a vendor RF arbiter with its own abort reasons. The nRF arbitrates
    in software by time division, so an ED resumes in the next slot and ends `Aborted` only at
    `T_defer`.
- **[interrupts.md](interrupts.md).** HAL-owned vectors chosen at comptime and singleton routing,
  reused. RADIO is the first vector whose handler is a vendor library forwarding to us.

## Shared patterns

- [Interrupt handling and ISR routing](interrupts.md): `default_interrupts`, singleton owner,
  IRQ-as-wakeup with foreground work (`R:coex_service` in `hal.ble.service`).
- [nRF52840 Bluetooth LE](nrf-ble.md): MPSL resource ownership, foreground-only MPSL calls,
  HFCLK request counting.
- [nRF52840 IEEE 802.15.4 radio](ieee802154.md): every radio phase, guard and terminal rule not
  changed here.

### Docs the implementation PR updates

- [nrf-ble.md](nrf-ble.md):
  - the Coexistence section points here;
  - the Resource ownership rows RADIO, TEMP, CLOCK and PPI name the coexistence behavior;
  - the compile error for the combination is gone;
  - `hal.ble.random_bytes`;
  - the priority 0/1 rule for applications;
  - the Code map entry for `ieee802154.zig`.
- [ieee802154.md](ieee802154.md): the changes in section 7.
- [interrupts.md](interrupts.md): RADIO forwarded through MPSL in a coexistence image; TIMER3 at
  priority 1; BASEPRI masking.
- `drivers/src/base/IEEE802154_Radio.zig` doc comments: the three widenings in Invariants.

## Evidence

The `coex driver:` host tests run the real driver against fake MPSL and register operations.
The `coex:` tests exercise request length, timeout and return handling, extension and ACK
limits, PHR arithmetic, and CSMA/deferral rules. The driver tests cover session callbacks,
entry points, phase publication, mask exit, kick ordering, deferred TIMER3 delivery,
HFCLK errors and the unexpected close race, RSSI sample lifetime, CSMA policy, and H10.

| T1 area | Test names |
| --- | --- |
| Signals, returns and races | `low-priority events across every session phase`, `low-priority denial and idle orderings, cancellation and stale signals`, `EAGAIN preserves waiting state and ENOENT closes the owned handle`, `every MPSL request return selects the documented action`, `EINVAL resets through the public request path`, `invalid callback return resets and overstayed returns for the MPSL assert`, `request pacing clears at TIMER3 restart and request age survives`, `START inside a request wins from every waiting phase`, `late START after request return wins from each waiting phase`, `START racing the closing write leaves the phase closing`, `low-priority return storage survives a priority-0 extension`, `stale high-priority signals cannot touch TIMER0 outside a grant` |
| Admission and timing | `earliest request size, capped timeout and due deadline`, `extension arithmetic, minimum slack and slot age cap`, `admission budgets include CCA, sender ACK and one ED or RSSI sample`, `BCMATCH asks for the PHR-sized extension and aborts if the frame cannot fit`, `ACK extension has both independent deadlines`, `TIMER0 callback enforces extension length and return slack boundaries`, `RADIO callback honors the exact ACK-arm extension boundary`, `exact TX CCA ED and ACK budgets cover terminal service at CC0`, `START gives TIMER3 no more time than TIMER0`, `public CCA ED and RSSI enforce the airtime boundary`, `RX END can extend for ACK and publishes the frame after refusal` |
| Mask, kick and wake | `CC0 wins over a queued extension and defers teardown at mask exit`, `margin during deferred START and teardown does not repeat teardown`, `when both flags are set END wins before any START work`, `missed CC2 compare rewrites once, and an ended slot ignores kicks`, `foreground wait retries after extension moves the margin`, `refused TIMER3 entry is atomic and END wakes the deferred timer`, `END posted between TIMER3 disable and flag set runs after both`, `extension moves the margin and re-enables an IRQ deferred near the old margin` |
| Entry points and results | `settings and observation entry points across live session phases`, `operation entry points admit, wait and close across session phases`, `live radio phases keep entry ownership under a grant`, `active radio phases retire on sleep disable and deinit`, `blocking wrappers pump real grant submissions and completions`, `settings cutover applies the private edit to the intervening ISR generation`, `closed owned handle stages settings and preserves its inert facade`, `PRIMASK blocks public entry before pumping`, `handler lifecycle checks and HFCLK failure mapping`, `Enable rechecks the phase after the HFCLK wait pumps a close`, `Disable and Deinit retire a grant before releasing the clock or closing`, `RX sample remains available without an age limit, then RSSI expires` |
| Denial, deferral and hardware assumptions | `denial bursts preserve CSMA until HIGH, then charge after progress`, `no-wait CSMA charges a zero-backoff CCA without granting airtime`, `CSMA denial preserves NB and BE until HIGH, including progress after HIGH`, `H10 failure returns the untouched grant and quarantines the driver`, `prior slot refusal charges each later CSMA attempt once`, `idle refusal reaches a procedure queued before its result`, `a refused procedure charges its next backoff in the same grant`, `a run of zero backoffs after a refusal takes one mask hold per attempt`, `a START or END deferred past a refusal leaves the next zero backoff to a later hold`, `cancelled CC1 owners leave no repeat TIMER3 interrupt`, `ownerless compare sources cannot repend their interrupt`, `stalled TIMER3 with absent RSSIEND faults without spinning`, `stalled TIMER0 bounds both END and DISABLED waits`, `on-air deferral survives ACK wait and forbids another attempt`, `ED sample progress and peak carry to the next grant`, `expired RSSI intent retires its RXREADY wake`, `public Init falls back when the bounded entropy draw times out`, `coexistence seed times out with stopped HAL time and an empty pool`, `coexistence HFCLK acquisition releases an unready clock even when HAL time stops`, `stopped time bounds timer startup slot stop and session closure` |

Review regressions exercise deferred ACK terminal and retry handoff, a maximum non-ACK
frame stopped at the sender cutoff, the exact TX admission boundary, masked BCMATCH and late-visible END while
stopping, lost procedure extensions on CC0–CC2, software-only TIMER3 notification, RSSI
priority cancellation, and entry ownership during live operations. The matrices also
cover closing void setters and SESSION_CLOSED. Linux host tests use a child process to
observe the reset edge through the real entry or callback.

A zero portable-wrapper timeout expires before submission. The same tests use a positive
deadline to verify completions delivered while the wrapper pumps the fake RADIO and MPSL paths.

The `coex` build example starts both radios and exercises RX and TX while BLE advertises.
`IMAGE_COMPARE_RADIO=1` includes all previously excluded images present on both sides in T2.
The portable API comment edits keep declaration line numbers stable because the ESP image
format embeds a hash of the ELF, including its debug locations.
### First bench run

The XIAO nRF52840 Sense ran with an ESP32-H2 802.15.4 peer and a XIAO ESP32-C6 BLE
central. The first 15 ms scan window on a 30 ms interval faulted after 5.808 s of
traffic with `unexpected_disabled`. Subsequent cells reported `HardwareFault` for
radio reinitialization and cleanup, including the zero-duration soak.

| Cell | Measured traffic |
| --- | --- |
| A, BLE initialized and idle | The first window received 359 of 398 H2 frames. The DUT observed 25 no-ACKs in 250 on-air TXs. There were 5,863 granted extensions, 17 request retries, 167 entry waits and 3 RX aborts. A matched standalone baseline is pending. |
| C, 7.5 ms | The primary window received 30 of 393 H2 frames, about 8%. Other settings included 22 of 342 and a window without sufficient peer samples. RX aborts reached 187 and extension refusals reached 1,165 in a window. |
| C, 30 ms | Incoming delivery ranged from 62% to 93% across settings in the first cycle. |
| C, 100 ms | Incoming delivery ranged from 75% to 94% across settings in the first cycle. |

All completed C windows recorded zero BLE disconnects. The old NORMAL `BLOCKED`
counters show foreground service at or after the configured timeout, with no
foreground service observed early. A callback received before the timeout could
have been consumed afterward. H6 remains open. The driver now uses the HAL boot
clock at request submission and at BLOCKED or CANCELLED receipt in `slot_signal`.
The scan fault prevented the full-duty escalation probe from running.

Ordinary mask peaks were 169–209 µs against the original 60 µs estimate. Mode A showed up to
13 unexpected TIMER0 signals, and a 100 ms C window showed 20. A 7.5 ms C window
reported 1,029 µs from compare to TIMER0 callback entry. Raw timer entry also
wrapped to 4294962605/4294962606, and readmission wrapped to 4294967266/4294967267.

- **RADIO and recovery.** `resolve_enabled` could call `coex_admit` on an extension
  grant while a completed RX already had a replacement queued. Both paths armed
  RADIO, and the second primed captures and rewrote live PPI routes. A DISABLED
  from the first arm can then appear without its END. Fake RADIO catches the
  double arm at the live PPI write. The bench log has no register snapshot to
  identify which path produced its DISABLED. MPSL documents exclusive access
  during a grant in `mpsl_timeslot.h` (session open and request), so a BLE scan
  alone is insufficient evidence of a controller-owned DISABLE. A separate fake
  test injects DISABLED without END and exercises the full fault, END, drain,
  Deinit, Init and new grant path. Deinit now checks the local timer after the
  RADIO teardown has verified shared hardware and before releasing the session.
- **Mask holds.** Duplicate readmission could run two register setups in one
  TIMER3 hold. `timer_interrupt` also called the application notify hook under
  the RADIO mask, and `CoexMask.leave` could count deferred START again when
  CC0 requested teardown during START. Readmission has one arm owner, idle
  extensions with no waiting work avoid readmission, and hooks run after the
  mask is released. Foreground scheduler passes with no work skip the mask.
  The source of the 206–207 µs A peaks remains an open hardware measurement.
  Those windows had no notify hook.
  `longest_mask_site` now names the exact public entry, TIMER3 dispatch or
  scheduler section that held the ordinary mask for `longest_mask_us`.
- **TIMER0 and readmission.** `coex_timer0_signal` used any compare latch, including
  disabled channels and a latch from a replaced CC, as if it belonged to the
  current deadline. That can wrap the subtraction for a future CC, credit a
  long delay from an old CC, or end a slot early. A pending NVIC interrupt can
  also arrive after the event has been cleared or the compare moved.
  Signals without a due compare now have their own counter and leave the
  active compares intact. An enabled CC3 compare remains an error. The
  next run records the longest armed entry delay and the stale latch observed
  latest in a slot. Both report the CC number, source classification and
  callback entry age. Bracket the compare-latch snapshot with TIMER0 samples.
  An armed, latched compare already due at the first sample supplies arm and
  deadline ages. A compare that becomes due across the snapshot, or a latch
  first observed after it, is ambiguous. If the replacement is due, dispatch
  its action independently of attribution. A cleared pending IRQ with no
  latch has no recoverable compare identity.
  The source of the 1,029 µs round-one
  sample remains an open hardware measurement because the old aggregate
  lacked this evidence. The extension handler peak covers every in-slot exit,
  including a refused idle extension that returns a second `EXTEND`.
  `resolve_enabled` now captures the
  readmission time after acquiring the extension result, so a priority-0 grant
  arriving during that dispatch cannot postdate the measurement.
- **Short gaps.** NCS uses a procedure-sized TX request and asks for more time
  after inspecting a candidate ACK PHR (`nrf_802154_core.c:1205`, `:1783`).
  MicroZig accepts a legacy ACK only if it finishes by the ACK cutoff, so it
  now stops incomplete candidates there and removes the full PSDU tail
  from every ACK-requesting TX grant. Its RX header-time request still uses
  PHR and AR like NCS (`:2126–2134`). The configured 7.5 ms SDC event length
  equals the shortest tested connection interval, before the peripheral
  listening window. The central sets the peripheral anchor. Available
  time between events depends on the actual BLE exchanges and window
  widening. There is no guaranteed gap for 802.15.4 in this configuration.
  [SDC scheduling, ACL timing and peripheral role timing](https://github.com/nrfconnect/sdk-nrfxlib/blob/v3.4.2/softdevice_controller/doc/scheduling.rst#peripheral-connection-setup-and-connection-timing)

### Second bench run

The XIAO nRF52840 Sense received about 89% of H2 frames in standalone A
windows (typically 355 of 399) and about 92% in coexistence A windows.
The comparison showed no measurable added receive loss with BLE idle.
In C windows the DUT received about 27% with a 7.5 ms BLE interval. In the
30 ms BLE-first reference window it received about 63%. The coexistence image
recorded zero BLE disconnects.

The standalone image reported `unexpected_disabled` in about one third of
its A windows. The coexistence image reported it in both A and C. The traffic
loop recorded `RadioFault`, then the next submission returned `InvalidState`.
Deinit and Init allowed later windows to run. Each faulted standalone window
had one accepted TX that had yet to reach air. The self-test ran with idle RX
enabled and retried Busy admissions between accepted attempts.

The shared TX CCA resolver on main can see DISABLED after an empty CCA
result sample. CCABUSY triggers DISABLE in hardware (nRF52840 PS v1.11
§6.20), so the resolver must recheck the measurement before dispatching
the TX terminal. The fake RADIO reproduces this ordering. The bench logs
contain window totals, so attribution of individual faults to this race
remains an inference. A main-based standalone control with the same traffic
workload is available for the next bench run.

### Standalone control and coexistence sweep

The standalone control on main reproduced `unexpected_disabled`, with no BLE
controller running. The fixed standalone image completed the same traffic
without radio faults. The shared measurement resolver now rechecks for the
current CCA or ED result when it sees DISABLED after an empty result sample.
CCABUSY and EDEND can trigger DISABLE in that gap (nRF52840 PS v1.11 §6.20,
RADIO SHORTS). The controlled comparison supports the race fix. Individual
faults lack a hardware event trace.

The corrected coexistence sweep reported zero radio faults and zero BLE
disconnects. With BLE initialized and idle, incoming delivery was about 91%,
at least as high as the matched fixed 802.15.4-only image in aggregate.
Connected delivery from ESP32-H2 to XIAO nRF52840 Sense depended on the BLE
interval. Setups with insufficient samples or idle RX disabled are excluded
from these incoming delivery estimates.

| BLE connection interval | Incoming 802.15.4 delivery |
| --- | --- |
| 7.5 ms | About 27% in the soak rerun's sweep |
| 30 ms | About 62–94% |
| 100 ms | About 74–95% |

The updated H6 counters compare callback receipt to request submission plus
timeout. NORMAL requests were observed BLOCKED before expiry as well as at
or after expiry. The scheduler must handle both timings. Under full-rate
scan, the `.escalate_starved` probe observed a HIGH request within 53.434 ms
of admission and an acknowledged TX. The trace lacks the slot and request
ordering needed to credit the full H6 escalation criterion.

### One-hour soak

At a 30 ms BLE connection interval with bidirectional 802.15.4 traffic, the
XIAO nRF52840 Sense reported zero driver faults, zero BLE disconnects and
zero unexpected TIMER0 signals. All 35,970 BLE notifications were acknowledged.
The DUT received 133,268 of 180,002 ESP32-H2 frames and sent ACKs for all but
42 received frames, including 39 withheld at the slot margin. The peer
acknowledged 103,255 of 113,737 DUT transmits. The other terminals were
10,391 `no_ack` and 91 `channel_access_failure`. Slot cutoffs aborted 26,675
receives. MPSL granted about 121,000 slots and refused about 639,000 extensions.

The longest ordinary mask hold was 245 µs at transmit. Minimum remaining
slack at END was 97 µs. The longest valid TIMER0 entry delay was 208 µs
from an armed CC1. TIMER0 read up to 8 µs at START, consistent with H1.
There were zero H10 resource mismatches. The partial RX END service
measurement peaked at 57 µs, before any ACK extension or final compare arm.
The soak measured the earlier budget. Its margin and ACK outcomes are the
basis for revising the budgets above, which still need a hardware rerun.

The bench stopped the preceding attempt before reflashing. Its retained
interruption marker appeared at boot in the completed soak. The bench
observed no reset during the completed run. Sparse peer samples in sweep
cells also affected the aggregate verdict. These reports now distinguish
prior operator interruption and incomplete peer coverage from a failed
measurement.

## Open questions

- Confirm the revised admission and margin budgets and per-interval delivery
  on hardware. Measure the margin floor (H1 and H4), isolated RADIO power
  cycling, holds that straddle START, end-to-end ACK arming with and without
  the END extension (H8), and TIMER3 re-admission dispatch separately.
- The longest PRIMASK section elsewhere in the HAL ([nrf-ble.md](nrf-ble.md)
  open question) remains unmeasured outside instrumented sites.
- Capture per-request and per-signal ordering for H2, H3 and the full H6 probe.
  The relative HFCLK scheduling cost (H5) also needs a controlled comparison.
- The default `coex_priority` stays `.ble_first`. Choosing
  `.escalate_starved` for a Thread router remains a policy decision.
