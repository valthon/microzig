# ESP USB Serial/JTAG logger

Covers: port/espressif/esp/src/hal/usb_serial_jtag.zig, port/espressif/esp/src/hal/usb_serial_jtag/, port/espressif/esp/src/hal.zig, port/espressif/esp/src/cpus/esp_riscv.zig, port/espressif/esp/src/hal/systimer_read.zig, core/src/interrupt.zig, examples/espressif/esp/src/selftest_usj_hold.zig, examples/espressif/esp/scripts/usj_hold.py, examples/espressif/esp/src/i2c_bus_scan.zig

## Purpose

The ESP32-C3/C6/H2 logger holds lines across boot, reset, reattach and TX timeout. A fresh IN
token, probe drain and settle interval gate replay. Service mode delivers without another log
call. Service mode and zero hold use short global sections with measured sites and a
limit taken from the radio. The holding logger's call-driven mode, a caller's own mask
and the fatal path are outside that bound. The held call-driven fallback runs from flash.
The C3 destructive re-enumeration sections
are outside the service co-run budget and are measured by the zero-hold self-test.
Loss reports give an upper bound on lost or truncated lines.

## Code map

- `usb_serial_jtag.zig:Logger` owns the queue, `service`, and call-driven `hold_wait` and `replay`.
- `usb_serial_jtag/state.zig` holds the claim and loss accounting. `test_host.zig` models USB and time.
- `hal.zig:HAL_Options` selects the configuration. `esp_riscv.zig` installs the vector, and
  `_handle_interrupt` gives the handler its level.
- `systimer_read.zig:State` holds the clock's synthetic state behind the resident read.

## Invariants

### Modes

- **Service** owns all `INT_ENA` bits and USJ source mapping after `init_interrupt`. The shared
  slot dispatches once for USB, FROM_CPU or both. Either form of RTOS startup rejects that FROM_CPU source.
- **Call-driven** applies before activation or with a null slot. The application owns interrupt
  enables, leaves TOKEN disabled, and uses `fold_bus_reset`. Calls reserve this mode before
  waiting or claiming the writer. Activation panics while any user remains. The claim holder
  runs each probe, poll, wait and replay step under one global mask, as before this design.
- **Zero hold** sends synchronously. The application serializes raw TX and logging.

### Service-mode contexts

- **The body runs only in the logger handler**, at the level `_handle_interrupt` gives it:
  the slot's priority is the lowest, the threshold is one above it and `mstatus.MIE` is set.
  Every higher priority, the radio included, preempts it. It does not nest and nothing else
  runs it, so its state needs no guard.
- The RTOS dispatch slot takes its priority from the same constant, so a task switch never
  lands inside the body.
- Every other context **defers** to the body: it publishes or writes a request in a global
  section, pends, and reads back what the body published. It never reads or writes body state.
- A **global section** holds only loads, stores and arithmetic on the shared state below. It
  holds no clock read, loop, peripheral access other than the FROM_CPU pend write, or
  out-of-line call, and its code and constants are in RAM. Formatting, ring copies, FIFO
  staging and latch clears run outside it. The numbered-loss test also updates its ledger
  at publication so it can associate counted losses with the right line.
- One test separates callers, `caller_masked`: `MIE` clear or a non-zero threshold.
  - **Thread level** fails it. The logger interrupt is taken there, so a call can wait: each
    pass reads the published state, checks its deadline and pends.
  - A **masked caller** and a **handler** pass it. The pend is taken only after the mask ends
    or the handler returns, so a call that would wait returns `Busy` instead.
- No rule depends on telling a handler from a masked caller, so the logger keeps no handler
  test. `rtos.zig:in_isr` reads `mscratch`, which the trap path maintains only with
  `cpu.interrupt_stack.enable`; an image without the RTOS can leave that off.
- On CLIC chips (ESP32-S31) the body runs at interrupt level 1 and the
  threshold stays where it was, so `caller_masked` becomes the CPU's `interrupt.dispatch_masked()`:
  `MIE` clear, `mintstatus.MIL` ≥ 1, or a threshold that masks level 1. The
  S31 logger init powers and qualifies the BBPLL when needed ([ESP CLIC design](esp-clic.md#consumer-trace),
  [ESP32-S31 bring-up](esp32-s31.md#usj-needs-the-bbpll)).

| State | Written by | Read by | Guard |
| --- | --- | --- | --- |
| Ring tail, used bytes, line count, line progress, drain-allowed and unit-in-flight flags | Producers publish; the body retires | Producers, the body, waiters | Global section |
| Producer claim and loss total | Producers and the TX owner count; confirmation subtracts the report snapshot | Producers, the body, fatal takeover | Global section |
| Self-test loss ledger | Producers and the TX owner | Self-test report | Global section. The TX owner snapshots the ledger and loss total together, and updates both on retirement. Fatal takeover already holds the mask. |
| Requests: raw deadline, release, detach, hold count | Any context | The body; fatal takeover | Global section, except `service_stopped` reads the single-word hold mark through a volatile load to stop FIFO work when a request is published after the body's sample. |
| Grant flag and applied-request marks | The body; the holder clears the grant when it releases | Waiters, raw writers, the body | Global section |
| Release mark | The holder on release, or the waiter when it cancels a raced grant | The body | Global section. It is independent of the raw request mark so a new waiter cannot erase the resync. |
| `bus_reset.attach_mark` and the attachment record | `Reenumeration.attach`, `Disconnect.finish`, `wait_for_host` | `wait_for_host`, `Disconnect.begin` | Global section |
| Phase, ring head, in-flight unit, poll and retry stamps, detach state, applied reset and hold counts, `INT_ENA`, wake latch clears, and EP1 FIFO and `WR_DONE` outside a grant | The body | The body; fatal takeover once it has stopped the body | None: one context |
| `bus_reset.count` | The body's reset fold | Any context, one word | None: one writer |
| RESET latch | The body folds it; `Disconnect.finish` clears it before reattaching, under the caller's mask | Samples without a clear from any context | None |
| EP1 FIFO and `WR_DONE` under a grant | The grant holder | The grant holder | The grant; the application serializes holders |
| Body-active flag | The logger handler, on entry and exit | Fatal takeover, the co-run's radio hook | None: one writer |

### Service mode

- The run-to-completion body owns latch clears, FIFO TX, `INT_ENA` and phase during ordinary
  service. A raw grant transfers EP1 TX to its holder, who writes packets at its own level.
  Fatal takeover transfers EP1 TX to the fatal writer and stops the body.
- A run acknowledges the pend and clears the sampled wake latches before it samples the
  shared state and `DATA_FREE`, so a later publish or request pends another run. It folds
  reset, then applies requests, then does phase work. While a raw grant or detach holds
  the endpoint, the body retains the wake latches other than reset. A full release clears
  wakes from the old owner and starts a fresh pending interval.
  Full-only retries and stall recovery revalidate readiness regardless of the wake source.
  A drain pends another run and skips the re-commit. After readiness and the clock read,
  reset invalidates the sample.
  EMPTY is a wakeup. A hold clears old wake latches and ends phase work.
- A run reads the clock once, after sampling readiness. Every due check, stamp and grant
  check in the run uses that sample. A stamp can precede its FIFO write by one body step plus
  preempting handlers, so `packet_timeout` and `probe_retry_interval` can end that much early.
- Every clock read the logger makes in service mode, from any context, goes through one
  RAM-resident extended read on the `hal.time` state. It polls SYSTIMER at the caller's
  level and takes two global sections on the synthetic state, both measured sites. In the
  body the poll's worst case ([rule 5](esp-shared-registers.md#invariants)) lengthens the
  run, never a mask, and a preempting reader is that design's nested-read case.
- Both modes accept a token arriving after the wake clear but before `WR_DONE` as a pending
  poll on the next pass. A call-driven retry can clear a token that arrives between its last
  latch check and its clear. The next eligible retry can recover a still-full FIFO.
- Every FIFO byte, including the byte that commits a full packet, and every `WR_DONE` has an
  adjacent reset check. The loop folds only when the latch is set. Reset counts a touched line,
  leaves an untouched one queued, and leaves an unconfirmed report owed. A preempting handler
  can separate a check from its write. Reset was already asynchronous to both, and the next
  check or run counts the unit.
- The producer claim pins the unpublished tail during one formatting pass. A large reservation
  uses one physical ring span because a writable slice cannot cross the wrap. The body never
  takes the claim and reads only published bytes, which stay in place until it retires them.
  Appends, truncations and drops publish in one global section, and every publish pends,
  whatever the body's phase.
- An oversized service line keeps a prefix ending in CRLF and counts a loss if it can reserve
  a full payload span. Without room, a masked or handler caller drops immediately. A thread-level
  caller waits only while draining can make room, then drops on timeout or if draining stops.
  Line packets and retirement renew the space wait. Loss-report packets never renew it.
- A request is acknowledged by the body. A thread-level caller that needs the result waits
  a bounded number of passes for the mark and panics without it; any other caller proceeds, and the body applies the request before its next
  hardware work. EMPTY and SOF wake draining.
  A standalone `WR_DONE` and its final register checks form one bounded operation, like packet staging.

### Delivery limits

- Flush before returning from `main`, masking interrupts, resetting or sleeping.
  A log from a masked caller or a handler is queued and pended, not sent, until the mask ends.
  There, `flush` with work owed, `lock_tx` and `write_blocking` return `Busy`.
  Core has no HAL shutdown hook. A host can discard bytes consumed before detach. [#42](https://github.com/valthon/microzig/issues/42)
- A raw grant is available at an attached unit boundary, including across reset. With holding
  enabled, `tx_fifo_write`, `tx_fifo_flush` and standalone `Writer` need a grant from `lock_tx`.
  Without that grant, `tx_fifo_full` only reads status. An authorized raw poll shares
  the logger and blocking writers’ boot check. A poll with room reads only EP1 status.
  A raw byte starts or continues a new packet and clears the previous retry stamp.
  On full, the owner samples the extended clock at the caller's interrupt level, then
  rechecks FIFO status, ownership, attachment and the current retry stamp. Reset
  preserves the grant but can free EP1. A newer stamp defers recovery. The first
  boot release issues WR_DONE even if the latch fails. A release takes a second
  clock sample after WR_DONE, then repeats the same checks to stamp a still-full
  FIFO without issuing another write. If that sample fails, the next valid
  sample starts the interval. Retries are at least 500 ms apart while full.
  After a free poll, write at most
  64 bytes and flush before polling again. Byte 64 commits automatically.
  `write_blocking` acquires its own grant and checks the deadline before service-mode packet
  writes. Serialize raw users across detach. C3 reenumeration allows service logs to queue.
  Call-driven detach reserves its mode through attach. Call-driven and zero-hold callers quiesce logging.
- [Panic preparation](esp-fault.md) installs the fault vector and, for restart, arms
  the RTC watchdog before taking over the logger. A completed panic drains and finishes
  under the CPU fatal policy. Unhandled traps, radio assertions and the fallback for a
  silent logger write directly to the FIFOs.
- Fatal takeover reclaims the writer once. Replay in attached `.idle` or `.draining` requires
  no raw grant, no unapplied request and a clear body-active flag. The grant flag and the
  detach state are what the body last applied, so a detach or an unlock resync still waiting
  for the body refuses replay. A completed `Disconnect` publishes a new service hold from `finish` before the
  caller unmasks interrupts. Reset aborts replay before acknowledgement. Unreplayed lines and skipped or
  failed diagnostics count as losses. Fatal diagnostics check reset per byte. A stalled FIFO
  gets one recovery write, after the cap check resamples readiness; a drain there is delivery.
  The writer checks its deadline before a data packet or ZLP.
  Takeover abandons an unfinished in-flight loss report without confirming it. A report whose
  final packet is committed is confirmed by a reset-checked replay drain, or stays owed when
  replay is not allowed. Fatal loss reports follow
  successful panic text and require a reset-checked final drain.
- The fatal path runs with interrupts masked throughout. A takeover that finds the
  body-active flag set preempted the body mid-step: it counts every queued line and the
  in-flight unit as lost and does not replay, and an uncommitted packet fragment can precede
  the panic text. A detach or hold requested from a handler can also stop replay
  with a fragment staged. If it survives the detach or hold, the next FIFO flush
  can send it. A touched line interrupted this way is counted as lost, and an
  interrupted loss report remains owed until a complete report is confirmed.

## Design tables

### Service events

Cells describe observations on any run. RESET supersedes other events. RESET is enabled while
attached, EMPTY in pending and draining, TOKEN for an owed probe or first pending poll, and SOF
for due-time checks in settle, drain and retry. A raw grant enables only RESET.

| Phase or owner | RESET | TOKEN | EMPTY | SOF | Software pend | Readiness and clock |
| --- | --- | --- | --- | --- | --- | --- |
| `.idle` | Start hold | Clear | Clear | Clear | Ack, check owed work | Drain if owed |
| `.probe` | Restart hold | Probe if owed | Clear, sample | Check blind retry | Ack, recheck | Free clears full timer |
| `.probe_pending`, `.tx_pending` | Void sample, start hold | Pace retry if full | Clear, sample | Check drain or retry | Ack, resample | Free starts settle |
| `.settling` | Void settle, start hold | Clear | Clear | Check deadline | Ack, check deadline | Due enters draining |
| `.draining` | Count touched unit, start hold | Clear | Clear, sample | Check drain or stall | Ack, resample | Free confirms final drain; timed-out full enters `.tx_pending` |
| Raw grant | Start hold, keep grant | Retain | Retain | Retain | Ack, keep grant | Unlock resamples; full enters `.tx_pending` |
| Detached | Fold and restart hold | Retain | Retain | Retain | Ack, stay detached | No phase work |
| Fatal owner | Abort TX; acknowledge before retry | Ignore | Ignore | Ignore | No body | Poll FIFO with reset check |

A stall after `packet_timeout` from the last commit or first full sample re-commits once
after a reset check, retires the touched unit as lost, and starts `.tx_pending` with a fresh
retry timestamp, no poll timestamp and zero blind retries used. Unlock also folds reset
before using readiness. A full unlock starts `.tx_pending` with the resync timestamp, clears
`polled_at`, and carries the blind-retry count only from a pending phase. A free unlock
keeps the hold phase, or returns `.draining` to `.idle`. Pending retry requires a full sample,
`probe_retry_interval` since the recorded timestamp, and `packet_timeout` since a recorded poll.

### Call-driven events

The claim holder drives probe and replay. A reset fold or quiescent hold start enters `.probe`.
A probe commit or TX timeout enters pending. A free sample after the reset fold starts settle.

| Phase or owner | RESET | TOKEN | EMPTY | SOF | Software pend | Readiness and clock |
| --- | --- | --- | --- | --- | --- | --- |
| `.inactive` | Start hold | Clear before commit | App owned | App owned | Unused | Confirm after reset fold |
| `.probe` | Restart hold | Probe on unmasked pass | App owned | App owned | Unused | Free clears full timer |
| `.probe_pending`, `.tx_pending` | Void sample, start hold | Pace retry if full | App owned | App owned | Unused | Free starts settle |
| `.settling` | Void settle, start hold | Clear before next commit | App owned | App owned | Unused | Due replays in `.inactive` |
| Fatal owner | Ignore | Ignore | Ignore | Ignore | Unused | Poll FIFO for fatal TX |

### Entry points

| Entry | Zero hold | Call-driven inactive | Call-driven probe / pending | Call-driven settle | Service running | Raw granted | Service detached | Fatal |
| --- | --- | --- | --- | --- | --- | --- | --- | --- |
| Unmasked `log` | Direct | Fold and send | Probe, poll or queue | Wait and replay | Publish and pend | Queue | Queue | Bounded write |
| Masked `log` | Direct | Fold and send | Queue; retry if due | Queue | Publish and pend | Queue | Queue | Bounded write |
| `flush` | Claim and return | Claim and drain | Poll under claim | Wait and replay | Pend and wait | Wait if owed | Wait if owed | Return |
| `lock_tx` | No-op | Fold and claim | Same | Same | Request; grant at unit boundary | Wait for holder | Wait for attach | Outside fatal path |
| `unlock_tx` | No-op | Release claim | Release; stamp full probe | Release claim | Requires grant | Release; the body resyncs | Requires grant | Outside fatal path |
| `write_blocking` | Caller serializes | Acquires its own grant | Same | Same | Acquires its own grant | Release before calling | Waits for attach | Outside fatal path |
| Raw FIFO TX, `Writer` | Caller serializes | Require grant | Same | Same | Require grant | Write with grant | Require grant | Fatal writer |
| `fold_bus_reset` | Fold reset | Fold and start hold | Fold and restart hold | Fold and void settle | Pend; the body folds | Same | Same | No normal fold |
| `wait_for_host` | Poll frame and reset | Same | Same | Same | Poll frame, reset latch and count | Same | Return false with pads off | Outside fatal path |
| `Disconnect.begin` / `drop_pads` / `finish`, `reconnect` | Save and restore caller enables | Same | Same | Same | Leave INT_ENA programmed. Drop pads, then hold and reattach. Publish a reattach hold from finish | Release grant first | Request a hold | Outside fatal path |
| `Reenumeration` | Fold, reset, reattach | Same | Same | Same | Request detach, then reset | Release grant first | Restore pads, request attach and hold | Outside fatal path |
| `init_interrupt` | No-op | Activate if quiescent | Same | Same | Already active | Already active | Already active | Outside fatal path |
| `prepare_panic` | Abandon claim | Abandon claim | Count queue and take over | Same | Replay in idle or draining with no unapplied request; count all if the body was preempted | Count queue | Count queue | Retain takeover |

A busy producer claim drops competing logs. The service grant ignores the claim.

Service-mode entries by caller context. A masked caller and a handler differ in no cell.

| Entry | Thread level | Masked caller | Handler |
| --- | --- | --- | --- |
| `log` | Claim, format, publish, pend | Same; sent after the mask ends | Same; sent after it returns |
| `flush` | Pend and wait until nothing is owed or the deadline | Pend; `Busy` if work is owed | Same |
| `lock_tx` | Request, pend, wait for the grant flag; cancel at the deadline | `Busy` | `Busy` |
| `write_blocking` | `lock_tx`, write packets, `unlock_tx` | `Busy` | `Busy` |
| `tx_fifo_write`, `tx_fifo_flush`, `Writer` under a grant | Check the grant flag, write EP1 at the caller's level | Same, with a grant taken at thread level | Same |
| `unlock_tx` | Clear the grant, request a resync, pend | Same; the resync follows the mask | Same |
| `fold_bus_reset` | Pend | Pend | Pend |
| `wait_for_host` | Poll frame index, reset latch and count without a clear; pend each pass; record in a global section | Same; the count moves only after the mask | Same |
| `Disconnect.begin` / `drop_pads` / `finish` | Assert: the caller masks through `finish`. On the C6, `begin` first returns `RadioActive` while a radio is live, under that mask | Sample host evidence without consuming reset or token latches, then use the prepared CONF0 store to drop pads. After the clocks are restored and the watchdog is released, wait the detach hold, clear the RESET latch, reattach, and wait on the latch when a host was counted. Publish a new service hold on reattach. If the pads stayed on, restore the caller's interrupt enables and release the call-driven reservation. Leave pads off if the PHY clock failed | Same; a unit the body had in flight counts as touched |
| `reconnect` | Masks, then as masked, including the radio check | As `Disconnect` | Same |
| `Reenumeration` | Request detach, pend, wait for the mark, mask for the reset pulse; attach requests attach and hold | Request and proceed; the body applies it after the mask | Same; a unit in flight counts as touched |
| `init_interrupt` | Adopt the call-driven queue under call-driven rules, enable the slot, pend | Same | Same |
| `prepare_panic` | Mask and take over; replay only if the body-active flag is clear and no request is unapplied | Same | Same |
| Logger handler | Not applicable | Not applicable | Set the flag, run the body, clear the flag |

| State | Owner and entry-point rule |
| --- | --- |
| Ring cursors | Producer publishes tail; body retires head; call-driven claim owns both. |
| Phase and in-flight unit | Body owns service transitions; activation adopts queued bytes and phase, with call-driven `hold.inflight` empty. |
| Loss total | Producers and TX owner count under mask; confirmation subtracts the report snapshot. |
| Grant and detach | Only the body's first run after a request, at an attached unit boundary, bypasses the deadline. Later grants require time remaining by the run's clock sample; an overdue waiter cancels, and releases a grant that raced it. Once `lock_tx` returns success, reset starts a hold without revoking the grant, even after the deadline. |
| Boot, stall and panic | Hold start clears boot and stall; boot recovery marks EP1 checked; a caller-deadline timeout on a full FIFO clears the mark so the next writer re-commits within its own deadline; fatal takeover owns panic. |

| Budget | Bound |
| --- | --- |
| Normal service | One packet or terminating ZLP per run. One run per USB event, publish, request and wait pass. Without a polling host, periodic SOF wakes stop at settle or stall, or when blind retries are spent. SOF is absent during USB suspend. |
| Caller waits | A thread-level waiter checks its deadline on every pass, before it pends. Queue backpressure stops after `packet_timeout` without line progress. |
| Service fatal TX | At most `packet_timeout` per replay packet and `panic_replay_limit` total. Loss reporting has its own `panic_report_limit`; a fatal diagnostic has a separate bounded writer deadline. |

### Masked-interval budget

The portable radio driver reserves part of the ACK turnaround budget for masking,
interrupt entry and clock uncertainty. On attributed trials without injected load,
the stock fixture measures local entry from mask release to interrupt service.
For the per-site check, subtract the largest attributed stock entry for the sitting
and the clock guard from the radio allowance to get the residual available to a site. The radio co-run measures
entry directly from bracketed references and applies the full allowance with the
clock guard.

| Interval in service mode | Bound |
| --- | --- |
| Logger global section, and each of the resident clock read's two state sections | One site each: longest reading plus the edge allowance, within the residual. Straight-line and in RAM. |
| Adjacent global sections | Separate intervals on a chip where the adjacency probe passes. A chip where it fails is an [open question](#open-questions). |
| Trap entry and exit around each handler run | Masked, straight-line, in RAM, shared with every handler. Not instrumented. The co-run includes every interrupt-serviced logging trial in the latency verdict, including trials whose radio IRQ lands after a trap mask and sees the body inactive. |
| The body, any length, including its SYSTIMER poll | No mask. It delays thread level, RTOS dispatch and other lowest-priority handlers by one run plus preempting handlers. Reported, not budgeted. |
| Raw packet writes and FIFO polls under a service grant | No mask from the logger around the poll or recovery. The grant excludes the body and detach. A full poll uses the resident clock's two RAM state sections. |
| C3 destructive `Reenumeration` | The detach reset pulse and pad writes, and the attach section around the attachment mark, CONF0 write and hold request, are outside the service co-run budget. The zero-hold self-test checks both sections and counts the nested hold request separately. |
| A caller's own mask | The caller's. `Disconnect` holds it through the pad hold and the reset wait, and a clock read under it polls masked. Logger sites nested in it are counted apart. Not budgeted. |

| Interval outside service mode | Bound |
| --- | --- |
| Call-driven step | One global mask around a packet stage with its per-byte reset checks and its `hal.time` reads, whose poll is then masked ([ESP shared registers](esp-shared-registers.md#entry-points)). Not bounded by this design. |
| Call-driven hold, full raw poll | After the clock sample, one fallback mask per pass in flash protects the recheck, token clear, possible WR_DONE and phase update. If the sample failed, unlock can stamp a probe. Pending phases read the clock under this mask and share the call-driven step budget. |
| Zero hold, full raw poll | After the resident clock read, one straight-line RAM section per pass at `zero_raw_recover` rechecks status, pads and retry state and issues at most one WR_DONE. No latch poll or packet copy under this mask. |
| Zero hold, guarded log | The logger's writer claim excludes other log calls. The global mask spans the reset checks and at most a FIFO packet of writes so fatal takeover cannot inherit a partial packet. Readiness and timeout rechecks use separate sections. The guarded deadline poll runs at the caller's interrupt level. |
| Zero hold, raw TX | The application serializes raw writers and the logger. The mask covers the final deadline check and at most a FIFO packet of writes. Boot recovery keeps the FIFO-full sample, deadline check, boot flag and possible recommit together. A finite deadline gets a short, bounded latch attempt in the section. If it cannot sample the counter, the caller reads the clock and checks the deadline before retrying at the caller's interrupt level. The zero-hold self-test reports retries, VALID poll exhaustion and the largest successful VALID poll count. |
| Zero hold, clock | The shared extended clock used by the logger, `hal.time` and fatal diagnostics updates the timeline in RAM. The self-test measures the synthetic check and timeline finish as separate sites. The full snapshot handshake runs at the caller's interrupt level. |
| Zero hold, reconnect | Attachment sampling, detach preparation, pad restore and interrupt-enable restoration use separate sections. Preparation saves CONF0 and clears INT_ENA. The prepared pad store runs between sections at the caller’s interrupt level. Finish holds for 10 ms before restoring the pads and restores the saved INT_ENA after any reset wait. On the C6 it first returns `RadioActive` while a radio is live, checked once at entry. SOF detection, the detach hold and the reset wait run at the caller's interrupt level. Callers quiesce ISR-side users that share the FIFO or change configuration. Sleep callers of the split detach and attach API retain their own mask. |
| Fatal path | Masked throughout. Out of scope. |

Zero-hold masked functions and their callees are RAM-resident. Raw and guarded writers
copy packet bytes to stack storage before masking, since the source may be in flash.
Formatting and writer reset run outside the zero-hold sections. The linked-image check
rejects interrupt masking in flash outside the named exemptions for work outside the
radio budget.

Candidates weighed for the service body:

| Candidate | Result |
| --- | --- |
| Body only in the logger handler; every other context publishes, requests and pends | Chosen. The radio preempts FIFO staging and the clock poll, the masked work is constant, and the level is the one `_handle_interrupt` already sets. Cost: one handler run per log line and wait pass, and no delivery or grant under a mask. |
| Thread-level and masked callers also run the body, at a raised threshold | Rejected. It adds a fenced threshold write outside the trap path, a re-entry flag, a handler test that exists only with the interrupt stack, and a rule for application threshold writes. |
| One clock read per run, through the resident read | Chosen. It keeps stamps in the clock domain that waiters and fatal TX share. |
| Body clock from the CPU cycle counter or the SOF frame index | Rejected. The HAL does not own the cycle counter, and self-tests and H2 sleep write it; the frame index stops without SOF. Both leave the `hal.time` domain. |
| Keep the global mask and release it between packets or bytes | Rejected. One interval still holds a clock read, and a SYSTIMER read under a mask extends it by the whole poll. |

### Measurement

- Enum-indexed timing masks and then samples on entry. On exit it samples, records
  and then restores the mask. Recording under the mask makes the per-site maximum
  update atomic with respect to handlers. The timed image also pays the recording
  cost. The nRF BLE return-address hook retains its outer samples and records
  after restoring the previous mask.
- Service-mode and zero-hold global sections enter through `critical_sections(site)`
  with a member of the logger site enum. The clock state uses its own enum.
- `selftest_usj_hold` declares the root hook on the machine cycle counter it already starts,
  read inline. It keeps an entry count and the longest interval per site, both updated
  before the unmask. A section that
  does not unmask on exit was nested in a caller's mask and is counted apart, without a
  verdict. A site with no unmasked entry is unmeasured, not short.
- Product-site readings include the timing hook's counter reads.
  The loss ledger and numeric counter must agree across interrupt preemption. The service
  evidence image samples and retires reports and claims and publishes producer entries
  in their own self-test-only sites, `selftest_sample`, `selftest_retire`, `selftest_claim`
  and `selftest_publish`. Their maxima are reported separately and excluded from the
  residual verdict. Missing self-test samples appear as `UNMEASURED` for diagnostics.
  Use `selftest_usj_hold_timing_service` or its overflow variant with
  runner mode `timing` for the service residual. These images compile out the ledger.
  Use mode `service` with the loss-traced images for numbered delivery and loss evidence.
  The ELF placement check scans all linked functions in the service product and
  both zero-hold configurations for interrupt masking, then follows calls and data
  references from budgeted sections. Held fallback exceptions name the separate
  flash functions that implement those masks. For the portable radio interface
  self-test, the placement check follows only the shared extended clock sections.
- Edge allowance: the inside samples leave out the mask and fence before the first and the
  fence and unmask after the second. With the logger slot disabled and nothing pending, an
  empty section is timed from outside and from inside; the longest difference is added to
  every site.
- Adjacency probe, with untimed sections and a test handler above the logger: pend it at the
  start of a global section, at least the controller's latency before the exit, then exit
  and enter the next section with nothing between. It passes when the handler ran before the
  second section's first instruction.
- The per-site runner takes the residual as input, converts cycles at the default
  clock rate, fails a site over the residual and names unmeasured sites. With no
  residual supplied it prints readings for diagnosis.
- The zero-hold image and the runner's `zero full` case first check delivery of
  full-packet log lines and raw writes with a reading host. The runner then closes
  the port while firmware disconnects the pads, since the USB host can drain packets
  with the port closed. The detached logs exercise the guarded timeout and the
  subsequent stalled-FIFO path before a bounded raw write times out. The firmware
  restores the connection and exercises the reconnect wrapper. After the host
  reopens, firmware flushes the raw endpoint and sends and confirms a loss report.
  The runner requires measurements for both phases, including a nested `zero_drop_line`
  sample from the stalled-FIFO branch of `zero_stalled`. It reports all observed sites
  and fails the zero-hold check for unknown sites. Reconnect's short sections enter
  the same verdict as the packet and clock sections. The runner requires a successful
  latch, zero exhaustions, and a maximum successful poll count below the limit
  reported by the firmware. Nested samples from starting
  the hold and dropping a line are coverage evidence. The enclosing mask accounts
  for their duration.

| Site class | Chips | Unmasked entry | Caller-owned |
| --- | --- | --- | --- |
| Producer claim, space check, publish | C3, C6, H2 | Thread `log`; the overflow cases reach the space check | A `log` under a mask |
| Waiter read, request write, cancel, release, raw grant check and pend | C3, C6, H2 | `flush`, `lock_tx`, `write_blocking`, `unlock_tx`, raw TX and reset fold | The same entry points under a caller's mask where the context table allows them |
| Body sample, retire, line progress, grant, loss report | C3, C6, H2 | The logger handler | None |
| Attachment record | C3, C6, H2 | `wait_for_host` | `Disconnect.finish` records and marks under the caller's mask |
| Detach request and its mark | C3 | `Reenumeration` | `Disconnect.finish` publishes the service reattach hold on all three chips |
| Clock state, both sections | C3, C6, H2 | Every thread-level and body clock read | A read under a caller's mask |

A service-mode chip qualifies when every applicable site class has unmasked entries, each site is
within the residual, and the adjacency probe passes.

- The radio co-run interleaves unmasked logging trials with reference trials
  without logger traffic. A reference uses the stock fixture's masked SFD
  bracket, releases the mask without a deliberate hold and lets the radio
  interrupt service the latch. Receive references bracket the peer request.
  Transmit references wait for the peer exchange and bracket the local
  transmission. Causal launch and reply service stamps bound the mapped air SFD,
  together with the relative clock rates consistent with the exchanges and the
  crystal tolerance band described in the radio bench design.
  Within the window the conversion assumes a constant relative rate. A late
  service stamp in the clock exchange can widen the causal interval, and an empty intersection
  disqualifies the run. The TX-side slope must fit the crystal band with an
  allowance for launch jitter, and the observer must report a running crystal
  at capture end. The difference between the apparent launch and service
  rates is reported for diagnosis. A logging trial reports the service sample
  less the upper bound of the mapped SFD as its diagnostic reading.
- The co-run build turns service mode on with a host reading the port. The clock
  exchanges start and stop the peer's requests. Each direction runs reference and
  logging pairs until it reaches the overlap minimum or the pair cap, then ends
  with a closing reference. The radio stays in receive mode
  while the logger flushes, and the thread drains radio events during longer flushes
  so reception can continue. Transmit trials are separated by a full peer receive
  window and launch shortly after acknowledging a peer request. Receive logging
  trials build a backlog and continue logging while waiting for the peer, with
  release driven by host polling. Before the opening air-clock exchange, calibration
  queues replay traffic with the logger interrupt disabled, enables it, and samples
  the time to a new packet commit. Flushes separate the samples and follow the last
  sample. Transmit logging trials queue replay with the interrupt disabled across
  launch, then read the launch trace in a critical section. They target release
  a lead interval before the earliest launch-to-latch lower bound measured on
  a same-arm transmit reference, subject to the trial deadline. The lead uses
  the shortest calibration sample or a default if no sample commits or a
  calibration flush times out. The slot enable and its timestamp share a critical section.
  `release_before_sfd_us` reports the signed interval from that stamp to the
  local SFD trace stamp. Before measuring a transmit latch, the bench enables
  the slot after the launch trace scan and leaves the interval unreported. The thread logs
  during the remaining wait for the radio interrupt's
  SFD trace or the trial deadline before polling the radio. A matching foreground
  SFD is reported and counted separately. Reference and overlap evidence both
  require interrupt service. The radio handler's body-active flag on entry qualifies as an
  **overlap** only if the trial
  also records a committed replay packet. Per direction the build reports
  overlaps and diagnostic totals for handler runs, replay packets and thread
  publishes. The per-trial packet count covers new packets staged by the service body
  and excludes probe commits and recommits. The logger attempts a flush before the
  opening air-clock exchange and must flush successfully before the closing exchange.
  Each interrupt-serviced trial asks for the observer's SFD timestamp and matching ACK count.
- A reference requires a matching terminal, a same-arm interrupt service,
  matching local and observer ACK evidence, and overlap between the mapped
  air SFD and the latch bracket with its visibility guard. A trial with
  incomplete or invalid reference evidence supplies no reference. When a
  terminal can be matched to an interrupt service trace, the observer still
  receives both prompts before reference qualification. A radio clock fault
  stops the run before a wait can depend on the frozen radio clock. For each
  interrupt-serviced logging trial, use the nearest valid same-direction
  reference before and after it in schedule order. A missing neighbour
  disqualifies the run. The bound assumes the following:
  - The observer's SFD stamps come from hardware captures quantised to 1 µs.
    The [observer firmware](../../examples/nordic/nrf5x/src/selftest/ieee802154.zig)
    records `rx.timestamp_us` for the observed frames. In the
    [nRF radio HAL](../../port/nordic/nrf5x/src/hal/radio/ieee802154.zig),
    `start_rx` uses `connect_capture` to route RADIO `EVENTS_END` through PPI
    to TIMER3 `TASKS_CAPTURE`. `received_frame` subtracts the frame duration
    after SFD and the RX END delay from that capture. The observer's own
    synchronization replies use the TX captures from `tx_capture`. TIMER3
    runs with prescaler 4 (nRF52840 Product Specification v1.11 §6.30, TIMER;
    PPI §6.16).
  - The ESP delay from air SFD to `EVENT_STATUS` latch is the same for frames
    in a direction.
  - The interrupt request follows `EVENT_STATUS`, so the latch is never later
    than the interrupt becoming pending. The ESP32-C6 TRM v1.2 §§10.3.3–10.3.4
    describes interrupt routing and status without specifying this ordering.
    The reference-pair check below is the in-run evidence, limited to the
    consistency of the reference latches with the air intervals.

  Advance each reference's latch lower bound by the smallest signed air
  interval allowed by the clock rate band, rounding outwards. This gives a
  lower bound on the logging trial's pending time. Subtract it from the
  logging service time for each reference. `USJ_TRIAL` reports the larger
  result as `entry_bound_us` and the smaller as `min_entry_bound_us`, along
  with the largest air span and rate uncertainty relative to equal clock
  rates. Any negative per-reference bound makes the run unqualified with
  `reason=negative_entry_bound`.
- In each direction, the pair check compares consecutive valid references
  against one another. Logging trials never enter this check. It tests whether
  their elapsed latch interval overlaps the elapsed air interval mapped through
  the rate band and widened by the clock guard. The pair's tolerance includes
  both latch bracket widths, the mapped rate-band width, and the guard.
  `USJ_DIRECTION` reports the largest pair tolerance as
  `max_reference_tolerance_us` and the largest interval gap before applying the
  guard as `max_reference_latch_disagreement_us`. The run is unqualified if
  any gap exceeds the guard. A direction without a judged logging trial makes
  the run unqualified with `reason=no_judged_logging_trial`. Transmit must meet
  the overlap minimum, and each entry bound plus the clock guard must fit the
  allowance.
- A sitting is three co-runs on the same images. Each co-run must pass and the sum
  of receive overlaps from the `USJ_SITTING dir=rx overlaps=<n>` lines must reach
  `min_overlaps`. Receive coverage is judged across the sitting because untargeted
  receive overlap is probabilistic and the air observer's capacity bounds the
  number of trials per co-run.
- Every interrupt-serviced logging trial is judged even when a thread-level mask
  or the logger handler's trap entry or exit delays the radio IRQ past the
  body-active window. The per-site test separately measures the thread-level
  logger sections. Trap entry and exit, RTOS dispatch and caller-owned masks
  are outside the per-site hook. No BLE or Wi-Fi example reports interrupt-entry
  latency.

### Default in radio images

Service mode becomes the default in an image that declares `esp_ieee802154_portable` when the
chip qualifies at the HAL default clock and the radio co-run sitting passes. The change that
turns the default on carries those runs for each supported radio chip. A site over the residual
is shortened.
Until then portable radio images default to zero hold and the co-run opts in explicitly.
Call-driven mode keeps today's behaviour. The C3 has no
portable 802.15.4 image; its sites are reported without a radio verdict.

| Hardware rule | Reference |
| --- | --- |
| EP1 `DATA_FREE`, automatic commit on a full packet and explicit `WR_DONE`; EMPTY, token and reset latches have separate enables and clears. | C3 TRM v1.4 §30.3.2 and §30.6, C6 TRM v1.2 §32.3.2 and §32.7, H2 SVD `USB_DEVICE` |
| A reset invalidates old endpoint evidence. SOF paces work on an active bus. A device without IN data can NAK the token. | USB 2.0 §7.1.7.5–6, §8.4.3, Table 8-4, §9.1.2 |
| The software source stays pending until cleared. | C3 TRM v1.4 §16.3.3, C6 TRM v1.2 register 10.70, H2 SVD `INTPRI.CPU_INTR_FROM_CPU_n` |
| An interrupt is taken only at or above the threshold, and the controller can take several cycles to act on a register change, so a pend is not taken at the next instruction. | C3 TRM v1.4 §1.5.2 and §1.5.3.1, C6 TRM v1.2 §1.6.2 and §1.6.3.1, H2 TRM v1.2 §1.6.2 |
| C6 and H2 local CLINT interrupts ignore the threshold. `interrupt.enable` panics on them, so none can run under the body. | C6 TRM v1.2 §1.6.2, H2 TRM v1.2 §1.6.2 and §1.7 |

## Prior art

- ESP-IDF's driver queues TX in the task and sends one packet per IN-empty interrupt from a
  ring buffer, at its default interrupt level. This design takes the same split and keeps
  reset-checked staging and loss accounting in the body.
- `esp_riscv.zig:_handle_interrupt` already nests handlers by raising the threshold and
  setting `MIE`; the body uses that level unchanged. `rtos.zig:in_isr` is the tree's handler
  test, and the body-active flag is not one: only the fatal path and the co-run read it.
- The timing hook and its report (per-site count and longest interval, unmeasured sites named)
  come from the nRF BLE self-test. This one differs in its counter, in indexing by enum, and
  in running sites from handlers, which is why the samples move inside the mask.
- The [ESP shared register design](esp-shared-registers.md) sets the rule for short sections,
  gives the cost of a clock read under a mask, and has the resident read (`Unit.read_resident`)
  that the extended resident read follows.
- `test-ram-placement` already checks scheduler and BLE code that must not run from flash.
  [Interrupt handling](interrupts.md) lists the shared slot and the deferred-work pattern.

## Evidence

- Host tests cover reset and readiness ordering, token and SOF wakeups, raw
  grant deadlines, boot recovery, and loss report confirmation and retry.
- Deferred-body host tests cover publication and context checks, preemption by
  producers and request writers, raw grant ownership, detach and fatal takeover.
  The loss-ledger test checks that retired reports preserve drops made after
  the snapshot.
- The latch diagnostic checks token gating and reset ordering. The USB hold
  self-test checks numbered-line delivery and confirmed losses. It reports
  service-mode and zero-hold mask maxima, edge cost and interrupt adjacency.
- The stock SFD bench measures the radio entry bound. The USB replay co-run
  reports per-trial entry bounds from the neighbouring references, per-direction
  overlap counts and reference agreement diagnostics, and the overall verdict.
  Host tests cover overlap qualification, entry bounds, missing references,
  reference disagreement, negative bounds, and directions without a judged
  logging trial.

## Open questions

- Can a host-driven reset on C6 or H2 make `DATA_FREE` rise before reset latches?
- How much interrupt time does a polling host with a stalled FIFO leave for radio work?
- Hypothesis until the probe runs on each chip: a pending interrupt is taken between
  adjacent global sections.
- What separates adjacent global sections on a chip where the adjacency probe fails?
  Padding section exit until the probe passes is one candidate.
- Which H2 TRM section gives the controller's latency after a register change?
- Owner default, pending: a panic that interrupts a body step counts queued and in-flight
  lines as lost and does not replay them.
- Owner default, pending: under a mask or in a handler, `log` only publishes and pends, and
  `flush` with work owed, `lock_tx` and `write_blocking` return `Busy`.
- Owner default, pending: `Disconnect` and `Reenumeration` defer to the body from every
  context instead of refusing a handler.
- Owner default, pending: call-driven keeps today's behaviour; it is not a radio-image default.
- Owner decision: which mode a portable radio image defaults to until its chip qualifies.
- What masked interval do the BLE and Wi-Fi blobs tolerate? No doc in this tree states one.
- Do the budgeted zero-hold sites meet the measured radio residual on C6 and H2?
- Non-extended SYSTIMER maskers remain in flash. What bound do callers that hold
  their own global mask need for the full shared-clock snapshot handshake?
- What do the resident sections cost in RAM?
