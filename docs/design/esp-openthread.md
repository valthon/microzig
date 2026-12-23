# Thread on the ESP32-C6 and ESP32-H2 (design)

Covers: drivers/src/ieee802154/, port/espressif/esp/src/hal/radio/ieee802154/, port/espressif/esp/src/hal/aes.zig, port/espressif/esp/src/hal/sha.zig, port/espressif/esp/src/hal/ecc.zig, port/espressif/esp/src/hal/rng.zig, port/espressif/esp/src/hal/adc.zig, port/espressif/esp/src/hal/efuse.zig, port/espressif/esp/src/hal/flash/, modules/openthread/, examples/espressif/esp/, examples/nordic/nrf5x/src/openthread_cli.zig

Status: frozen for implementation; the GAP measurements and the open questions remain. Implementation step 4 of [Thread over OpenThread](openthread.md),
issue #181. Every "proposal" below is a recommendation that this design's review accepts or
changes. The decisions that are David's are listed apart under [Open questions](#open-questions).

## Purpose

Run a `modules/openthread` FTD or MTD node on the ESP32-C6 and ESP32-H2 from one source, meeting
#50's acceptance list against other Thread implementations. Three pieces are missing:

1. The ESP radio does not offer the Thread 1.4 contracts that `Node.init` requires
   (`enhanced_ack`, `transmit_security`, `transmit_timing`, `receive_timing`,
   `receive_after_transmit` in `drivers/src/base/IEEE802154_Radio.zig:Capabilities`; openthread.md
   decision 3).
2. OpenThread's and Mbed TLS's AES, SHA-256 and P-256 calls do not reach the chips' accelerators.
3. There is no entropy source, EUI-64, settings region or example for these chips.

Out of scope: a border router and RCP (#51), Thread on the H2 beside BLE (the portable 802.15.4
driver does not combine with `with_ble` on the H2), low-power sleep between polls (openthread.md
step 5), and the HMAC and digital-signature peripherals (their keys live in eFuse).

## Base and #169

The portable ESP driver this design extends is on main: [esp-ieee802154.md](esp-ieee802154.md)
defines its phases (D, I, R, B, A, C, T, W, M), the masked Resolve executor, the MAC timer roles,
the reference model and the tables every table here adds rows to. Its open questions include
"define enhanced-ACK and TX-security interface contracts" and "define timed TX/RX with the MAC
timer and ETM launch routes"; this design answers them. Without the opt-in of proposal 14 it sets
`enhanced_ack`, `transmit_security`, `transmit_timing`, `receive_timing` and
`receive_after_transmit` false.

PR #169 (open) adds C6 coexistence with Wi-Fi and BLE
([esp-ieee802154-coex.md](esp-ieee802154-coex.md) on that branch, with phase K for TX-break
recovery) and reworks `portable_core.zig`, `portable_mac.zig` and the harness matrix that the radio
changes here edit. The radio steps therefore start from #169's branch, not from main. #169 still
lists "repeat the hardware gates on H2 after separate chip bring-up" as open, as main does, so the
H2 half of this design's hardware run waits on that bring-up.

| Change | Needs #169 merged first |
| --- | --- |
| Secured enhanced ACK, CSL and probing IEs in Resolve at RX_DONE | yes: it edits the Resolve code #169 reworks |
| TX counter, CSL IE and MAC security engine at the launch command | yes: same reason |
| Timed TX, receive windows, radio deadline comparator, RX after a transmission | yes: same reason, and its K phase gets cells here |
| Coexistence priorities for timed operations (C6) | yes: the coexistence adapter and its PTI rules |
| Entropy arm and `entropy_fill` in the portable driver | yes: it edits the Resolve code #169 reworks |
| Retiring the legacy driver's secured-ACK path and its self-test cases (step 5) | yes |
| Key slots, seal history and probing hoisted into `drivers/src/ieee802154/` | no: nRF code and shared files only |
| Crypto hooks in `modules/openthread` and Mbed TLS (AES, SHA-256, P-256) | no |
| `hal.sha` streaming, `hal.ecc` constant-latency multiply, SAR entropy helper and hook, RF holds, EUI-64 | no: the hold that moves with #169 is proposal 10's "Holds and #169" |
| Flash transaction that lets the RAM-resident radio interrupt run | yes: it relies on #169's cache-off placement |
| Examples and hardware run | yes; the H2 run also needs H2 bring-up |

## Proposals

### 1. One source for C6 and H2

Both chips share the 802.15.4 MAC, SYSTIMER, AES, SHA and ECC blocks; the portable driver already
builds for both. The differences this design meets are the H2's extra ECC modes (point addition,
H2 TRM v1.2 §20.4.2.5) and constant-latency multiply (§20.4.3), the C6's Wi-Fi and BLE
coexistence, and the H2's APM setting that esp-ieee802154.md handles (H2 TRM v1.2 §15.4).

### 2. Enhanced ACK built in Resolve, sealed by the MAC security engine

At RX_DONE of an eligible version-2 frame, Resolve builds the ACK with the shared
`drivers/src/ieee802154/ack.zig` (header, CSL IE, probing IE), takes the counter from the key slot,
and seals it:

- Levels 5–7 (encrypt and authenticate, the levels Thread uses for MAC frames): program the MAC
  security engine (`SEC_CTRL`, `SEC_KEY0..3`, `SEC_EXTEND_ADDRESS0..1`), which encrypts and adds the
  MIC as the ACK goes on air. No CPU crypto in the turnaround.
- Levels 1–3 (MIC only): compute the MIC on the AES block under the mask, engine off
  (`ieee802154/ack_aes.zig`, C6 TRM v1.2 §§19.4.2–19.4.3). The in-tree legacy driver seals these
  levels in software because the engine did not produce valid MIC-only frames on the C6
  (`hal/radio/ieee802154/header.zig:seal_software`); neither TRM documents the MAC registers.
- Level 4 (encryption only), unknown or mute key, exhausted counter: deliver unACKed, as the
  `enhanced_ack` contract says.

Then Resolve signals generation done, and the MAC times the ACK. This is how the legacy in-tree
driver (`port/espressif/esp/src/hal/radio/ieee802154.zig:arm_enhanced_ack`, `configure_security`)
and ESP-IDF v6.1.1 (`components/ieee802154/driver/esp_ieee802154_dev.c:isr_handle_rx_done`,
`components/openthread/src/port/esp_openthread_radio.c:ot_radio_enh_ack_generator`) do it. The
shared builder appends Header Termination 2 to ESP ACKs carrying CSL or probing IEs. ESP peer
matching also accepts the implicit end of a header-only ACK at the MIC boundary, as allowed by
IEEE 802.15.4-2020 Table 7-6.

The ESP MAC times a version-2 ACK from the generation-done signal (esp-ieee802154.md table 5,
"Immediate ACK and Pending"), so "ACK before crypto" from
[ieee802154-enhanced.md](ieee802154-enhanced.md#invariants) becomes "ACK on time". The MAC has no
RX END capture (table 5, "SFD timestamp"), so the time from END to Resolve's first clock read (the
service sample) cannot be measured on the device. It is bounded instead by a design allowance `E`,
the same 64 µs post-ACK ISR entry allowance (`ack_stop_irq_entry_budget_us`) the portable driver
reserves from a terminal to its service sample. `E` holds only while every masked section in the
image stays within the mask lengths `bench_sfd_service_latency` qualifies (table 5 below). The
launch command's own masked section is outside that condition, because the receiver is off in it
(table 5, "Launch-command work"). `E` runs from END to the service sample, so it already contains the base budget's RX_DONE lag. Before
the notify, Resolve checks `(now − service sample) + E ≤ 192 µs − setup lead − guard`: the base
immediate-ACK budget with its RX_DONE lag term replaced by `E`, not subtracted a second time; the
right-hand side is `B`. Past it, the notify is withheld, the frame is
delivered with `ack_sent` false, and a counter already taken is still reported in
`ack_security`. Resolve still verifies STOP for the unnotified producer using the ordinary STOP
budget. The post-ACK STOP bound starts at an on-air ACK terminal. Whether the MAC sends a late
notify's ACK late or drops it is not documented;
GAP-enhack measures it, and the design does not rely on either.

The engine's own refusal is reachable once it is on: RX_ABORT reason 19
(`ENHACK_SECURITY_ERROR`, `ieee802154_common_ll.h`) means the ACK did not go out. The frame is
delivered with `ack_sent` false and the counter reported as spent (table 3). The portable driver
faults on this reason without a matching enhanced ACK obligation. When RX_DONE and reason 19 are
co-latched, the accepted frame settles unACKed before any notify or counter take.

### 3. Key slots, seal history and probing move to `drivers/`

The per-key counters (decision 2 of ieee802154-enhanced.md), the TX seal history for
`keep_counter`, and the probing table are chip-independent logic that today lives in
`port/nordic/nrf5x/src/hal/radio/ieee802154_enhanced.zig` (`Key`, `Keys.install`, `Keys.lookup`,
`Keys.raise`, `State.record_tx_seal`, `State.set_probe`, `State.probe_for`, `TxPlan.prepare`,
`TxPlan.admit`). They move to `drivers/src/ieee802154/` next to `ack.zig` and `ccm.zig`, and the
nRF and ESP drivers both use them, so both chips keep one counter rule. ESP-IDF instead keeps one
counter for all keys (`esp_openthread_radio.c`, `s_mac_frame_counter`), which our decision 2
rejects.

The shared code gains one rule both drivers use: **a taken counter goes back to its slot only if
the slot still holds the same key identity and its next counter is still the taken one plus one.**
`raise_frame_counter` and `set_mac_keys` run in foreground at any time, so a raise can land between
take and return, and `set_mac_keys` can replace the slot (`Keys.install`; the nRF launch guards
this with `TxPlan.live_key`). Otherwise the counter stays spent, which costs a gap, never a reused
nonce.

### 4. TX counter, CSL IE and encryption at the launch command

The ESP MAC runs CCA and the launch as one chained command (CCA→TX), so "after CCA has passed"
cannot be a software step here. Resolve instead takes the counter, writes it and the CSL IE into
the TX buffer, and seals or configures sealing immediately before it issues the TX or CCA→TX
command, under the mask:

- Levels 5–7: program the security engine (key, extended address, `SEC_CTRL` with
  `tx_security_en` and `security_offset`). The engine reads plaintext from the TX buffer and
  encrypts it on air, so the nRF rule "zeros until the ciphertext is written" does not apply.
- Levels 1–3: compute the MIC over the buffer with the CPU AES path of proposal 2, write it after
  the payload, and leave `tx_security_en` clear, as the legacy driver's `seal_software` does. This
  work sits in the launch command's masked section, so it moves whole words: the CCM* state, the
  AES accelerator's text registers and the staging copy with its compare work on 32-bit words, and
  bytes are handled only at the two ends of the header and payload. The key is loaded once for each
  frame. Table 5 bounds the work (GAP-mic).

The engine takes the level, key-id mode and counter-suppression flag from the frame's auxiliary
security header, not from a register: `security_ctrl` holds only `tx_security_en` and
`security_offset` (ESP-IDF v6.1.1 `soc/esp32c6/register/soc/ieee802154_struct.h`, same fields on
the H2). Resolve reads back the registers as written (key, address, enable and offset, all
read-write in the C6 SVD). With `ieee802154_enhanced` enabled, TX, CCA→TX, retries and
software-built enhanced ACKs prepare the intended bytes outside DMA. The same staging helper copies them, fences and compares every
byte in the DMA buffer, including the length, auxiliary security header, CSL phase and
period, CPU-written MIC and FCS placeholders. A mismatch ends TX as `failed` before the
command, with the counter returned under proposal 3's rule. For an enhanced ACK, a mismatch
withholds Notify and the reserved ACK counter stays spent.

Every clear of `tx_security_en` is read back: before sealing, after a refused TX or withheld
ACK, at TX and ACK retirement, when RX retires, at MAC configuration and acquisition, in the
coexistence break hook, and in the Deinit wipe. An engine that still reads enabled could seal or
decrypt the next frame, so a failed clear faults the radio with `producer_revocation` (Deinit
returns HardwareFault, the break hook reports failure, and startup reports a fault) and nothing
rearms RX until a reset has run. A refused TX or withheld ACK whose clear fails ends with that
fault, not with the TX `failed` or the ACK-less RX alone.

A busy CCA returns the counter under the same rule. The portable driver's phase C holds the
receiver from the command to the CCA result, so no ACK can take a later counter in between; a
raise or key change still can, and the rule covers it. A retry reuses the counter and bytes; a frame
with a CSL IE takes a fresh counter, as ieee802154-enhanced.md decision 3 says. Each launch
derives the phase and period from the current configuration. If CSL was disabled before launch,
ESP refuses a frame carrying a driver-managed CSL IE, including a matched resend whose
authenticated schedule cannot be edited. ESP-IDF sets the
counter at submission and leaves CCA to the chained command (`esp_openthread_radio.c`,
`otPlatRadioTransmit`); this design moves it to the command so counters go out in launch order.

With the engine on, TX_ABORT reason 19 (`TX_SECURITY_ERROR`) and its failure reasons
(`ieee802154_ll_tx_security_failed_reason_t`: security bit clear, reserved level, header parse,
payload error, counter suppressed) become reachable. The header check above rules each out, so the
abort means the engine and Resolve's parser disagree. The attempt ends `failed` with no retry, the
counter is reported as spent and never returned (the engine may have started), and the reason is
kept for diagnostics. ESP-IDF ends the transmission the same way (`isr_handle_tx_abort`).

### 5. CSL phase from a predicted SFD

The CSL IE is inside the authenticated header, so it must be final before the security engine
reads it. ESP-IDF rewrites it in the TX SFD interrupt (`esp_openthread_radio.c:ot_radio_transmit_sfd_done`),
racing the DMA; this design computes it before the command instead:

- timed TX: from the launch tick plus the command-to-SFD time (table 5), the best estimate of the
  SFD at the antenna. `tx_at_us` itself is not used: the launch offset places the SFD where a
  receiver's own SFD latch reports it (proposal 6);
- untimed TX: plan command time `T = now + preparation lead` and use the SFD following
  that command plus the PHR ("Preparation lead" below). Prepare, seal and verify before issuing TX or CCA→TX at `T`. One clock read can step
  over `T` by up to its own length, so the command counts as on time up to
  `tx_command_late_tolerance_us` (5 µs, table 5) past it;
  the wait for `T` ends by the clock. A stopped clock or a sample more than the preparation lead
  before `T` latches `clock_stalled`. Resolve returns any reserved counter,
  publishes the fault and TX terminal, and isolates the radio without restarting RX. If preparation
  misses `T`, plan a fresh `T` and repeat the write, seal and read-back once with the same counter
  reservation. If that misses too, refuse the launch and apply proposal 3's counter-return rule.
  Each on-air retry uses the same procedure with a new counter when it updates CSL;
- enhanced ACK: from the received frame's END estimate plus the turnaround and the SHR.

The ESP MAC has no hardware SFD or END capture (esp-ieee802154.md table 5), so an ACK's phase carries
the service-sample error. The two TX cases carry the error of the command-to-SFD time, and a timed
TX's SFD is off its target at the antenna by up to the RX latch delay (proposal 6, table 5).
`clock_accuracy` reports an uncertainty that covers the largest of these errors (table 5, "CSL
uncertainty"). The phase formula is `drivers/src/ieee802154/ack.zig:csl_phase`, shared with the nRF
driver.

**Preparation lead.** Preparation is the counter, the CSL IE, the seal, and the DMA copy with its
read-back. One lead of 64 µs (table 5) covers it for every frame that the driver accepts: every
security level, sealed by the MAC engine or by the CPU, up to the longest frame, with and without a
CSL IE, at the slowest qualified clock. The untimed target `T`, the clock check of its wait and the
stage lead of a timed TX (proposal 6) use the same constant, so the three cannot differ. A lead that
is too short is not a rare loss: the preparation takes the same time in both passes, so the same
frame misses every time.

Host tests: `the preparation lead covers a maximum-length frame at every security level`, on the
costed executor with a preparation cost for each seal, and `an untimed CSL frame of every accepted
level and length is issued on its first pass`. Hardware: `preparation`, `untimed_preparation` and
`untimed_command`, with no untimed launch left unissued at any level.

**Backoff.** An untimed CSL command comes later after its backoff than another command: by the
retirement of the backoff's receiver, by the steps before the first pass's clock sample and by one
preparation lead for each pass (table 5, "Untimed command delay"). With the entry allowance this can
exceed one backoff period of 320 µs, though it stays below two. It is accepted. Unslotted CSMA-CA has
no slot boundary to meet, and the CCA runs in the MAC directly before the frame, so the delay only
lengthens this backoff. It never makes a CCA result older. Rejected: starting the preparation before
the backoff ends, which would stop the receiver, and take a counter, for a channel that may be busy.

**Watchdog.** The terminal watchdog of an untimed TX is armed before these steps, so its budget has a
launch reserve that covers them (table 7). A reserve is a bound only if its steps have one, so the
clock sample that it counts from comes directly before the launch, after two things that can take
longer than any reading shows:

- code in flash. `transmit` runs its checks and its admission from flash. A cache miss costs a flash
  read, and other flash users, such as a Wi-Fi scan in a pair image, decide how many there are. The
  launch of a submitted TX therefore starts in a function of its own in RAM (`State.start_tx`), which
  takes the sample first;
- the retirement of the previous owner: its settlement, and in a pair image the recovery of a
  coexistence break.

This holds for each launch that follows a retirement: a submitted TX, the end of a backoff slot and a
retry after the ACK wait. A first backoff counts from the same sample. One launch follows none: if the
MAC ended the ACK wait itself and is already idle, the retry starts in the service that found it so,
and counts from the clock sample of that service. The rest of its settlement is then part of the
steps. That is short and runs from RAM. Rejected: a longer reserve,
sized for a miss on every line, since that time follows from the compiler's layout, the flash mode
and the other users of the flash bus; and RAM for the whole `transmit` path, which has no time
budget.

Host test: `an untimed TX counts its launch reserve from the end of the retirement before it`. The
placement check roots `State.start_tx` ([esp-ram-placement.md](esp-ram-placement.md), `--esp154`).
Hardware: `untimed_steps`.

### 6. Timed TX: a far deadline, then the MAC launch route

ESP-IDF arms MAC TIMER0 for the whole delay and routes its overflow through the MAC event matrix to
TX_START or ED_TRIG_TX (`esp_ieee802154_dev.c:ieee802154_transmit_at`). In the portable driver
TIMER0 also serves the CSMA backoff and the response-window cutoff, so holding it for a CSL period
would block them. Proposal, in two stages. The launch tick is `tx_at_us` minus the launch offset
(direct or CCA→TX, table 5).

1. **Far stage.** The radio deadline (proposal 8) fires at the launch tick minus the stage lead.
   Until then the timed TX is queued: the logical flag Q is set while the MAC stays in I, R, Rw
   or A for other work. As the interface's `tx_at_us` says, a window already open keeps
   listening until the launch stage, and a window due to open while Q is set stays closed until
   the timed TX ends (proposal 7).
2. **Launch stage.** In the far-stage service, Resolve retires the current owner (closes RX per
   the `tx_at_us` contract; an open window, Rw, is retired here and not before, and stays due),
   takes the counter and writes CSL IE and security as in proposal 4, and flushes its queued
   actions. It then makes one synchronous executor call, the timed-launch call, which runs steps
   1–5 under the mask and returns its outcome to Resolve, as the CSL launch's `launch_tx`
   (`portable_enhanced.zig`) returns its own. The call reads the clock through the executor and
   stops at the first clock fault, as `arm_timer` does. Neither of its timer arms goes through
   `arm_timer` (`portable_mac.zig`) or the `.timer_arm` action: `arm_timer` reads the clock again
   (the executor clock, with its SYSTIMER VALID poll), and in pair images `.timer_arm` first reads
   the lifecycle clock in `restore_in_time`. The call writes both thresholds from the one `now1`
   and records TIMER1's generation; TIMER0's launch overflow has none, as no settlement acts on it.
   The call:
   1. stops TIMER0 and clears its overflow latch, then enables the route TIMER0 → TX_START (or
      ED_TRIG_TX with CCA), so that every later TIMER0 overflow is a launch. The TIMER0 overflow
      event stays enabled in EVENT_EN for the launch role, as for every TIMER0 role
      (esp-ieee802154.md table 5, "MAC compares": both overflows reach the MAC IRQ), so the
      overflow that launches also latches the event that step 5 reads and table 3's TIMER0 row
      services;
   2. reads the clock (`now1`, floored to whole microseconds). If the launch tick is less than the
      launch margin `M` (table 5) after `now1`, it disables the route and returns a refusal: TIMER0
      never started, nothing was sent, and Resolve ends the TX `missed` and returns the counter
      under proposal 3's rule.
      A clock fault on this read also refuses, with the route disabled and no timer started, but
      the published fault then ends the TX `failed`, the counter returned as for any launch
      refused before its command (esp-ieee802154.md C3);
   3. arms TIMER1 for the terminal deadline from the same `now1` (table 7);
   4. programs TIMER0 with `tick − now1` and starts it. From this write on, the attempt's counter
      is spent on every end path except a busy CCA ("Ending a timed launch" below). TIMER0 counts
      from the start write, so the overflow is late by the time from the floored `now1` to that
      write. It is never before the tick: TIMER0's 1 µs prescaler runs on between timers and can cut
      the first count short by up to 1 µs, but the start write comes later than that after `now1`
      ("Qualified CPU clock and build" below, for a faster clock);
   5. reads the clock again (`now2`) and compares, in the clock's own 1/16 µs ticks, `now2` with the
      floored `now1` that the delay was computed from. Within the start skew `S` (table 5), it
      returns "armed" and the attempt proceeds as C or T. The start write lies before the `now2`
      read, so this difference bounds the overflow's lateness from above without any assumption
      about where in a clock read the sample is taken. The price is that an undisturbed launch is
      charged for the reads themselves, so `S` is larger than that charge. Past `S`, the launch
      could be later than the declared bound allows, so before it returns, and therefore before
      Resolve can queue any isolate, reset, clear or clear_stale, the call stops TIMER0, disables
      the route, reads the TIMER0 overflow latch and acknowledges it. If the latch is set the MAC
      has started its ramp, and the call issues STOP at once, inside the TX or CCA→TX ramp that
      comes before any SFD. It returns "skew stopped" with the latch value. Resolve ends the TX
      `missed` with the counter spent; after a STOP it first settles the producer under the base
      STOP budget, and nothing rearms before that. Two settlements differ. SFD or TX_DONE evidence
      means the STOP came after the SFD: the TX ends `failed` after its `tx_started`, never `sent`
      or `acked`. A busy CCA means the MAC itself never transmitted: the TX ends
      `channel_access_failure` and its counter is returned, as for any busy CCA. The margin `M`
      makes a stall before the start write catch TIMER0 before it overflows; a stall after the
      start write can reach the STOP branch. Whether a STOP in the ramp puts nothing on air is
      GAP-rampstop (Open questions); until a bench shows it, this branch is provisional, like the
      other step-4 measurements. A clock fault on the `now2` read itself makes the call stop TIMER0,
      disable the route and return without reading the latch; the published fault ends the TX
      `failed` with the counter spent (C3).

   With the route enabled before TIMER0 starts, the overflow latch answers "did the MAC start"
   without a MAC status predicate, which esp-ieee802154.md still lists as unestablished. The real
   start can be measured: ESP-IDF reads TIMER0's count (`esp_ieee802154_timer.c:
   ieee802154_timer0_get_value`, which reads the `timer0_value` register in
   `ieee802154_common_ll.h`), so GAP-launch reads it beside
   `now2` to place the actual start write against `now1`.

**Launch tolerance S in the contract.** The interface allows a timed launch to be late: it is never
early and at most `tx_at_lateness_us` late, a bound each driver declares
([ieee802154-enhanced.md](ieee802154-enhanced.md) decision 6). The bound is for the launch command,
which here is the TIMER0 overflow against the launch tick. The SFD follows the command by a time
that the driver knows only to a measured error, and that error is part of `uncertainty_10us`, not of
the bound. This driver declares `timed_launch_skew_us + 1`: `S` bounds the start write against the
tick, and one more count covers TIMER0's own resolution, since its run is known only to within a
count of the programmed delay. The bound is static and holds for every armed launch. A launch the
skew check finds later than `S` is stopped, never sent as on time.

`S` is set by cost, not by the smallest value that passes. The OpenThread adapter rounds the bound up
to whole 10 µs units, so every bound from 1 to 10 µs costs the same single unit. `S` = 9 µs is the
largest value inside it and leaves the most room above the undisturbed charge (table 5).

Options rejected for the check:

- charge only the first of the clock read's two latches, or arm TIMER1 before `now1`: a smaller
  charge, but the reported unit does not change and the call gains a second kind of read or another
  timer to undo on a refusal;
- subtract a constant start cost from the delay: an overflow before the tick if the cost is ever
  smaller;
- report each launch's lateness instead of bounding it: the contract is a static bound;
- no second read, as ESP-IDF: a stall sends a late frame as on time;
- declare a larger bound that covers the SFD's error too: it would charge the launch for an error of
  the measurement, and another unit of every CSL window, while `uncertainty_10us` covers it already.

**Qualified CPU clock and build.** `S`, `M`, the stage lead, the window service guard, the window
close latency and the untimed command tolerance are mostly CPU work. They were measured, in
microseconds, at one CPU clock per chip and with the HAL built ReleaseSmall. At a slower clock or in
a slower build the same work takes longer than its budget, and every ordinary launch would end
`missed`. The driver therefore offers timed TX and receive windows only where the budgets hold:

- *Build.* The HAL's own `builtin.mode` must be ReleaseSmall, checked at comptime. No other mode has
  been measured, so none is offered. Host tests, which model the cost, are exempt.
- *Clock.* The C6 needs a CPU clock of 80 MHz or more, the H2 its maximum of 96 MHz. An application
  chooses its clock at run time (`hal.clocks.init_sequence`), so `init` reads it back from the
  hardware inside a critical section. On the H2 `clocks/esp32_h2.zig:read_frequencies` already does
  this, for the BLE controller. The C6 needs a new read-back: its BLE check
  (`radio/ble/esp32_c6.zig:admit`) recognizes only 160 MHz, so the new one decodes the clock source,
  the high-speed divider and the 120 MHz force bit into 80, 120 or 160 MHz, the settings that
  `clocks/esp32_c6.zig:switch_to_pll` writes. A clock source that cannot be read as one of these
  counts as too slow.
- *Coexistence.* An image that shares the C6's radio with Wi-Fi or BLE runs more steps in these
  budgets. It is to offer timed operations at 160 MHz only, with the same constants as every other
  image. BLE needs 160 MHz, and no pair image has been measured at another clock. Its steps fit the
  budgets of table 5 at 160 MHz with the partner idle and active, so no budget is raised for it.
  That is not enough to offer the operations: until such images have met the conditions that
  GAP-launch lists for them, they report both timing capabilities false at every clock. An image
  whose root declares `esp_ieee802154_launch_bench` is exempt, so that the self-test can measure
  them. Rejected: offering them on the step costs alone, since those do not show what the arbiter
  does to a launch or a window; a second set of constants for pair images, since the common ones
  hold; 80 and 120 MHz for Wi-Fi images by extrapolation, since the time that an active partner adds
  is not all CPU time.
- *First-fault record.* An image with the driver's first-fault record
  (esp-ieee802154.md, "First-fault record") runs the record's copies in these budgets. On a C6 at
  80 MHz they leave the window service and the close service less than the margin that table 5 asks
  for, so such an image reports both timing capabilities false, with the same
  `esp_ieee802154_launch_bench` exemption. Rejected: larger budgets, which would cost every image
  longer windows for a diagnostic that most do not enable.
- *Outside any of these.* `init` succeeds, `transmit_timing` and `receive_timing` are false, and
  `ieee802154_radio()`, which a caller takes after `init`, returns a vtable whose
  `tx_at_lateness_us`, `receive_at`, `set_csl` and `set_csl_sample_time` are null. A request with
  `tx_at_us` is `Unsupported`. A stack that needs any of these is refused at its own `init`, as the
  OpenThread adapter does, instead of losing every launch. The rest of the radio is unaffected:
  enhanced ACKs check their own budget on each frame (proposal 2).
- *Faster.* An image without coexistence may run the C6 at 120 or 160 MHz. Every budget
  above is an upper bound that a faster CPU only leaves more room in. One bound is a lower one: the
  start write must come later after `now1` than the 1 µs that the prescaler can cut (table 5, "Start
  after `now1`"). It holds with the margin at 160 MHz, the fastest clock, in pair images too, and so
  at every slower one.
- *While in use.* The application must not lower the CPU clock below the qualified one while the
  driver is initialized. If it does, the checks above still hold: launches end `missed`, none is sent
  late.

Rejected: a compile error, since the clock is not known at comptime and an image that never uses
timed TX would no longer build in Debug; an error from `init`, which would take the untimed radio
away as well; budgets scaled by the clock, since `S` cannot grow past the reporting unit.

**Launch offset and SFD reference.** Two constants per chip and mode (table 5), because two different
instants matter:

- the *launch offset* is subtracted from `tx_at_us` to give the launch tick. It is the time from the
  tick to the SFD as a receiver of the same chip would stamp it, the RX latch delay included;
- the *command-to-SFD time*, `tx_csl_reference`, is the time from the command to the SFD at the
  antenna. The CSL phase counts from there.

The offset takes the receiver's view because that is where the target comes from: OpenThread computes
it from the timestamp of a received frame (`csl_tx_scheduler.cpp`, `GetLastRxTimestamp`), so the RX
latch delay in the target cancels the one in the offset, and the peer's window sees the difference.
At the antenna the SFD is then early by the RX latch delay `d_rx`. A radio exchange cannot measure
`d_rx` itself, so the driver declares it in `uncertainty_10us`, never in the lateness.

What each clock stamp adds, and how well it is known:

| Stamp | Adds to the SFD at the antenna | Evidence |
| --- | --- | --- |
| TX SFD latch | `d_tx`, not known in sign | only `d_rx − d_tx` is measured: about 27 to 48 µs over both chips and modes |
| RX SFD latch | `d_rx`, not negative, since a receiver cannot see an SFD before it ends | at most about 96 µs (C6) and 100 µs (H2): the time from the direct TX command to this latch, less the SHR, which cannot start before the command |
| Driver timestamp, RX and TX | the latch, plus the time from the latch to the service's clock sample | the 64 µs entry allowance of esp-ieee802154.md table 5; not measured against the latch (GAP-csl) |
| nRF52840 peer capture | the peer's address-event delay, corrected by the nRF driver's constant | the correction is a typical datasheet value; its error is part of `d_rx` as measured here |

Each launch gives an interval for its SFD, not a point: as wide as the brackets that read the latches,
the overflow and the peer clock. The launch offset is the lowest lower end of these intervals, rounded
down, so a receiver sees no measured SFD before its time. That puts it 3 to 4 µs below the middle of
the command-to-SFD time, so an SFD lands that much after `tx_at_us` on top of the launch's own
lateness. This is the offset's error, and it belongs to the uncertainty.

The intervals of one chip and mode together span 12 to 14 µs. That is no measure of radio jitter: one
common value of the time between the two latches fits all of them, and the span is no wider than the
brackets explain. A jitter smaller than the brackets is not excluded.

The H2 offset for direct TX is derived, not measured: in that mode one wide anchor bracket widened
the intervals. It is the lowest end for CCA→TX less the largest difference between the modes that the
DUT's own latches gave without the peer. Taking the largest difference keeps the SFD from being early
on the derivation's own spread. The offset stays marked as derived until a run under the anchor rule
of GAP-launch confirms it.

The CSL reference is the middle between the command-to-SFD time read at the TX latch and the one
read at the RX latch. If the antenna lies between the two latches, its error is at most half their
distance, 19 µs, against a CSL unit of 160 µs. Rejected: one constant for both uses, which puts
`d_rx` into the phase; adding the SHR to the vendor leads, which matches the RX latch within a few
microseconds for direct TX but falls about 65 µs short for CCA→TX.

The OpenThread adapter adds the bound to the CSL uncertainty it reports. An OpenThread child would
hear the late launch without it, since its `kMinReceiveOnAfter` pads the late side of its window
by a maximum frame and more; the addition is the conservative choice for receivers whose after
margin is tuned down or that are not OpenThread. It costs a 10 µs unit on each side of this
device's own CSL receive window and of its children's, and in parent selection
(`CalcParentCslMetric`) and the parent info (`router.cpp`). Any nonzero bound
departs from Thread 1.4 §3.2.6.3.4's SHALL that the CSL transmitter start the preamble at T_pa;
10 µs is less than one 16 µs symbol, and ieee802154-enhanced.md decision 6 gives why a bound is
accepted.

**Ending a timed launch.** Once the TIMER0 start write of step 4 has been issued, the attempt's
counter is spent on every end path, whatever the overflow latch says. Spending cannot reuse a
nonce, and it is what the code already does for an admitted TX: `record_fault` ends it through
`finish_tx`, which calls `spend_tx_counter` (`portable_core.zig`); only a launch refused before its
command reaches `return_tx_counter`. The one exception is a busy CCA, which the MAC itself reports
as no TX: it returns the counter as the untimed busy-CCA path does (proposal 4, table 3). Every end
before TX SFD evidence also stops TIMER0 and disables the route before any other retirement, so a
stale route cannot launch later. The overflow latch is read only by the skew check, which needs it
to decide whether to STOP; no other end reads it.

| End before TX SFD evidence | Order | Result | Counter |
| --- | --- | --- | --- |
| Refusal in steps 1–2: tick within `M` of `now1`, or a clock fault on `now1` | inside the call: route disabled; TIMER0 never started | `missed` for the margin; `failed` for the fault | returned under proposal 3's rule |
| Skew check (step 5) | inside the call, before it returns: stop TIMER0, disable the route, read and acknowledge the overflow latch, STOP if it is set; with the latch set, Resolve then retires the C or T through the normal handoff, which issues STOP again with its deadline, status wait and snapshot, as any Close of a C or T | `missed`; `failed` if settlement after the STOP finds SFD or TX_DONE evidence; `channel_access_failure` if it finds a busy CCA | spent, except on a busy CCA, which returns it |
| Fault of any kind after the start write, a clock fault on `now2` or a later read included | `record_fault` queues the TIMER0 stop and the route disable before its isolate (C3 keeps both after a clock fault); reset follows publication | `failed`, no retry | spent (C3) |
| Sleep, Disable, Deinit | Close stops TIMER0 and disables the route, then issues the base STOP of the C or T | `aborted`; with SFD or TX_DONE evidence from that settlement, the base Close result for a started attempt | spent |
| Shared-reset park (C6) | park settlement stops TIMER0 and disables the route, then retires the C or T as for an untimed one (proposal 12) | `missed`; with SFD or TX_DONE evidence, settled as an untimed C or T | spent, unless the untimed settlement is a busy CCA, which returns it (proposal 3) |

Every end of a timed TX leaves idle RX as an untimed TX does
([Settings publication](esp-ieee802154.md#settings-publication)), but the TX resumes a policy that
Sleep suspended when it leaves Q: at its launch stage, before the launch call, or when the far
stage comes too late and ends it `missed`. It does not resume it at admission, since a sleepy
device that queues a TX must not listen until then. The ends inside the launch stage and after it
need no step of their own. Close and a fault end Q or the attempt without resuming the policy.

The call is synchronous inside Resolve, so no foreground call or park lands between its steps.
Evidence that settles first under C3 (an SFD, TX_DONE) ends the attempt as untimed and spends the
counter as any started attempt does. The `aborted` and `missed` results after a STOP that cut a
ramp rest on GAP-rampstop as the skew branch does.

ESP-IDF instead launches immediately when the time has already passed (`esp_ieee802154_timer.c:
ieee802154_timer0_fire_at` programs zero), sending late; this design reports `missed`. ESP-IDF
also runs its timed launch with the TIMER0 overflow event disabled: `ieee802154_mac_init`
disables it, only the ACK-timeout timer enables it, and `ieee802154_isr` asserts that an overflow
arrives only while waiting for an ACK (`esp_ieee802154_dev.c`). Whether the overflow latch sets
while the event is disabled is not documented; this design keeps the event enabled and does not
rely on it.

A timed TX ignores backoffs and runs one CCA (interface contract), so TIMER0's backoff role is never
live at the same time. A response-window cutoff still armed at the launch stage is dropped: the
launch closes the window at most one stage lead later. The MAC private event matrix has only
TIMER0 and TIMER1 overflow as sources (esp-ieee802154.md table 5, vendor `ieee802154_reg.h`), so
the SYSTIMER comparator cannot drive the launch itself (C6 TRM v1.2 ch. 11, H2 TRM v1.2 ch. 10).

The interface says "abort incomplete RX at launch". Here RX is retired at the launch stage, one
stage lead before the tick, because the TX command cannot be issued over a live RX arm; the nRF
driver likewise retires its owner at its launch lead (ieee802154-enhanced.md table 3, CC1). A frame
whose SFD falls in that lead is lost, so table 5 budgets each term and adds no other reserve.

The stage lead is the same for every frame, because the preparation lead of proposal 5 that it
contains covers every security level and length (table 5). Host test: `the far stage of a queued TX
lies one stage lead before its tick at every security level`. Hardware: `stage_work`, `preparation`,
and every timed launch of the longest frame at each level sent.

The lead covers one masked public call of the driver before the interrupt is served, as long as the
call stays within the 64 µs allowance, as a poll does. A call that retires an RX arm does not (last
item below). The service latency differs between launches because of these calls: an application that
polls the driver holds its mask for most of the time, and a deadline that falls inside a call waits
for the call to end, or is served by the call itself. The delay follows the phase of the polling
loop, not the kind of launch.

The lead does not cover:

- a longer mask, such as a flash erase or write;
- a first call that runs from a cold flash cache;
- another interrupt handler at the same or a higher priority that outlasts the allowance;
- the STOP of an owned frame, or an ACK in progress;
- a pass that retires an RX arm just before the far stage. Its service and retirement take about
  126 µs (table 5), so with no mask in force the far stage can already be served up to about 130 µs
  late, past the 64 µs of the lead, and a mask adds its length. Any event that ends or replaces a quiet
  RX arm causes such a pass: the end of a kept window, the response-window cutoff,
  `set_rx_on_when_idle(false)`, another settings or source-match call, which arms RX again with the
  new settings, and an RX_DONE that wants no ACK. If the pass
  leaves the MAC idle, the far stage has no arm of its own to retire,
  and the 80 µs saved make up for the delay by the sum of the measured steps. If the continuation
  arms RX again, as it does after an RX_DONE or a settings call, the far stage retires a second arm and the
  lead is too short. No measurement covers either case, so neither is promised.

In all of them the `now1` check or the far stage ends the TX `missed`: nothing is sent and the counter
is returned, or was never taken. Extending the lead for the last case would make every launch deaf for
longer to save a launch that falls within about 100 µs of a received frame or a settings call.

Rejected: work before the far stage, which would take a counter and an RX buffer for a TX that Sleep
can still cancel; a shorter retirement, which would change the base STOP rules of every handoff;
accepting the refusals, which lose an ordinary share of CSL frames under polling load.

The alternative is ESP-IDF's single stage: TIMER0 for the whole delay, the response cutoff moved
to the radio deadline. It saves the far-stage interrupt but makes TIMER0 a long-held resource that
the backoff and cutoff rules would have to share; this design keeps those TIMER0 rules intact.

### 7. Receive windows on the radio deadline

`receive_at` windows open and close from the radio deadline, started in software at window start
minus the *open lead*: the RX ramp lead plus the window service guard (table 5), 310 µs. The guard
covers the service latency and the work up to RX_START, so that a window with no owner to retire is
listening at its start. ESP-IDF uses TIMER1 and a second event-matrix route
(`esp_ieee802154_dev.c:ieee802154_receive_at`), but TIMER1 is the portable driver's terminal
watchdog whenever a terminal wait is live (off only in enabled idle and quiet RX, esp-ieee802154.md
"Terminal deadline arming"), and a window spans owned RX. The cost of a software start is listening
earlier than asked, by at most the guard, 164 µs. Rejected: a shorter guard with the masked
allowance reduced to match, since `E` and the stage lead rest on the same allowance; opening late and
relying on OpenThread's widening, since `receive_at` promises the start to every caller. A frame
whose SFD arrived before the window end owns the radio to its END, as in ESP-IDF's `ieee802154_finish_receive_at` and the nRF driver.
The window's record goes at its end all the same, and the arm closes when the frame ends, whether it
is delivered or the MAC rejects it with or without an RX_DONE.

The end is a software deadline too, so the receiver listens past it until the close samples the MAC:
up to the window close latency of table 5. A frame whose SFD is latched by that sample is received
and acknowledged like any other; one latched later is stopped. This is within the contract.
`receive_at` promises to receive and ACK in full a frame whose SFD ends before the window ends, or
before a successor on another channel takes over ("Handover" below); it does not promise silence
afterwards, and a caller that needs silence uses `sleep`. The window end is judged at the receiver's
SFD latch, the same latch that OpenThread's window times come from, so a frame whose SFD reaches the antenna less than `d_rx` before the end can be latched after it and is
then not promised. Rejected: closing early by the latency, which would lose frames the contract
promises; discarding a late frame by its timestamp, which has the same latency in it and would drop a
frame the MAC may already have acknowledged. An open window is written Rw in the tables: R with the
window attribute.

Precedence follows the interface (`receive_at` and `tx_at_us` in
`drivers/src/base/IEEE802154_Radio.zig`) and ieee802154-enhanced.md ("Window is lowest",
`receive_timing`), as the nRF driver does (`windows_can_listen`, `keeps_open_window` in
`port/nordic/nrf5x/src/hal/radio/ieee802154.zig`):

- **Due.** A window is due from its start to its end, whether or not it listens. A due window
  counts as open for its successor's handover, as the interface says.
- **Handover.** The successor takes over when its own deadline is served, up to the open lead before
  its start. On the same channel the arm is kept, also through a gap shorter than the open lead, so
  the receiver listens in that gap. On another channel the open window's quiet arm is retired there,
  so a window whose successor follows within the open lead stops listening up to that long before its
  own end, and the successor opens up to about 80 µs late for the retirement. A frame that already
  owns the radio finishes first. The interface allows a handover up to 500 µs before the successor's
  start. The open lead of 310 µs stays within that, which a comptime check asserts, so neither the
  interface's `receive_at_handover_us` nor its rules for a successor change. OpenThread, as this
  module configures it, registers one CSL window per period on one channel, where neither case arises.
  A longer gap closes the first window at its own end.
- **Yield.** A window listens only in otherwise-off time. TX (B, C, T, W), scan and CCA (M),
  a live explicit receive request, idle RX and the post-poll response window take precedence,
  and so does the entropy arm, an internal energy detection. Resolve's continuation
  (`portable_core.zig:resume_rx`) serves those first, in its existing order, and chooses Rw only
  where it would otherwise choose I. While Q is set, the only window it chooses is the one that
  was open when Q was queued (the Timed TX bullet). Every rearm after RX_DONE, an ACK or an
  entropy arm goes through `resume_rx` (the `resume_listening` callers), so this is what keeps
  that window listening after a frame. A window never delays, refuses or retunes
  another operation: a call admitted in Rw gets the base R cell, a window frame that already owns
  the radio finishes to its END and ACK under the base retained-RX rules, and the operation then
  takes the radio.
- **Resume.** When the operations a window yielded to have ended, the continuation opens the due
  window on its channel for whatever remains of it. The window's end never moves.
- **Timed TX.** A window open (Rw) when a timed TX is queued stays eligible until the launch
  stage retires it or until its own end, whichever comes first. A due window that still waits for a
  frame of an ended one, or of one on another channel, is not open yet and stays closed. Q records
  the open window at admission, as the nRF driver records `keep_window` at submit (`desired_window() != null`) and lets
  `keeps_open_window` feed `windows_can_listen`. The continuation rearms it after each frame it
  delivers, after an ACK and after an entropy arm, as outside Q, and it still yields to the
  operations above. A window that would open while Q is set, a successor of the kept window
  included, stays closed until the timed TX ends; the continuation after that TX's terminal then
  opens it if it is still due and idle RX, which that TX resumes under a true policy, is off. The
  record is dropped at the kept window's end, as nRF clears `keep_window` in `advance_windows`.
- **Sleep, Disable, faults.** As the interface: Sleep ends an open window and keeps one that has
  not started. A window that is due but whose start is still ahead has not started: Sleep ends its
  arm with the rest, and the continuation opens it again. Disable and faults cancel both.

### 8. Radio deadline comparator

One SYSTIMER comparator (C6 TRM v1.2 §13.4.2, H2 TRM v1.2 §12.4.2) in target mode on unit 0, the
radio clock, wakes the earliest live radio deadline: the timed TX far stage, the next window
boundary. A target already passed alarms at once (C6 TRM v1.2 §13.4.2, table 13.4-2), and Resolve
also compares against the running counter after arming, as the nRF driver does with CC1, so a
deadline that passes during setup is serviced, not waited for.

- **Alarm.** `pub const ieee802154_deadline_alarm` in the image root, default `alarm2` when the
  root does not declare it. Like `ieee802154_enhanced`, a root declaration keeps the default HAL
  options type, so an image that does not set it keeps its DWARF; a field in `hal.radio.Options`
  would change every ESP image's. A comptime check rejects
  the RTOS's `systimer_alarm` (default `alarm0`, `hal/rtos.zig`), `alarm1` in images that link
  the radio timer worker's deadline lane (`hal/radio/timer.zig`, which the association pause
  uses), and, on the H2 portable target,
  alarm 0, which that target reserves for the scheduler (esp-ieee802154.md, "PHY tracking and
  teardown").
- **Interrupt.** Its `systimer_targetN` source maps to CPU slot 29 beside ZB_MAC and the software
  wake source, so the portable driver's one level-triggered handler, at slot 29's priority, services
  it inside Resolve. The comparator interrupt is level-type until cleared (C6 TRM v1.2 §13.4.5, H2
  TRM v1.2 §12.4.5). No second handler, priority or context exists, and its service code is part
  of the RAM-resident slot-29 closure that `with_portable_ieee802154` places.
- **Isolation.** Enable maps the source; Disable and fault teardown clear the comparator's work
  and interrupt enables and unmap it. The existing isolation readback (EVENT_EN zero, sources
  unmapped and deasserted, slot 29 disabled with no pending level) adds "comparator interrupt
  disabled and its source unmapped". The comptime collision check that guards slot 29's sources
  covers the third one. An image without `ieee802154_enhanced` maps nothing new.
- **Clock faults.** Arming the comparator counts as a start under esp-ieee802154.md C3, and the
  executor drops it after a latch. Nothing needs it then: the published fault ends Q `failed`
  and cancels both windows, so no radio deadline remains. Two comparator actions only retire a
  source, so C3 keeps them, and `ActionBatch.next` (`portable_core.zig`) must pass them after a
  latch as it passes timer stop: the clear of the comparator's interrupt at service, so a level
  raised before the fault cannot hold slot 29 pending while isolate waits for publication, and
  the disarm (work and interrupt enables off) that a fault queues beside its timer stops.
  Isolate then unmaps the source. Its post-arm comparison and the deadline service's clock read
  are C1 sites (esp-ieee802154.md, "Clock-read audit").

### 9. Crypto on the accelerators

Mbed TLS or Zig's `std.crypto` stays the fallback for every operation (openthread.md decision 5).

| Operation | OpenThread or Mbed TLS entry | Hardware | Route | Fallback |
| --- | --- | --- | --- | --- |
| AES-128 block | `otPlatCryptoAes*` (MAC and MLE frames, CCM*) | AES, C6 TRM v1.2 ch. 19, H2 TRM v1.2 ch. 19 | `Node.init` `.aes` hook over `hal.aes.crypt` in ECB, one block per call | the hook now returns an error (`hal.aes` has `Timeout`); the module then encrypts that block with `std.crypto.core.aes.Aes128` |
| SHA-256 | `MBEDTLS_SHA256_PROCESS_ALT`: the module defines `mbedtls_internal_sha256_process` (one 64-byte block over the context's state) | SHA, C6 TRM v1.2 ch. 23, H2 TRM v1.2 ch. 23; resume by restoring `SHA_H_n_REG` (§23.4.2.1, "interleaved") | new streaming `hal.sha` block function: restore state, one block, read state back, under the mask per block | the macro removes Mbed TLS's software block function, so on a hook error the module runs `std.crypto.hash.sha2.Sha256` over the same block with its state field set to the context's state, and copies the state back |
| HMAC-SHA-256, HKDF | Mbed TLS over SHA-256 | the HMAC peripheral takes keys from eFuse only (ch. 21 on both), so it cannot key OpenThread's HMAC | software HMAC over the hardware SHA-256 | as SHA-256 |
| P-256 multiply | `mbedtls_ecp_mul`, `mbedtls_ecp_mul_restartable` (EC-JPAKE, ECDSA sign, key generation, `pk` public-key derivation) | ECC, C6 TRM v1.2 ch. 20, H2 TRM v1.2 ch. 20 | module replacements, see below | every `hal.ecc` error (`Busy`, `Timeout`, `InvalidScalar`, `InvalidPoint`, `UnsupportedRevision`), any other curve, or a restart context: the renamed software function |
| P-256 linear combination | `mbedtls_ecp_muladd`, `mbedtls_ecp_muladd_restartable` (EC-JPAKE, ECDSA verify) | ECC multiply twice | two hardware multiplies, then the software function with both scalars 1, which only copies and adds (`ecp.c:mbedtls_ecp_mul_shortcuts`) | as P-256 multiply, for the whole call |
| Random | `otPlatEntropyGet`, Mbed TLS entropy | RNG, C6 TRM v1.2 ch. 26, H2 TRM v1.2 ch. 27 | proposal 10 | none: no source means `fatal` (openthread.md) |

The C6 has no point addition (C6 TRM v1.2 §20.4.2); the H2 has one (H2 TRM v1.2 §20.4.2.5), but
one software add on both chips keeps one source, and the add costs little beside the multiplies.

**ECC hook.** Mbed TLS 3.6, the version the module pins, has no `MBEDTLS_ECP_MUL_ALT`; that macro is
ESP-IDF's own (`components/mbedtls/port/include/mbedtls/esp_config.h`, over Espressif's Mbed TLS
fork). Its real hooks are coarser: `MBEDTLS_ECP_ALT` replaces the whole module,
`MBEDTLS_ECP_INTERNAL_ALT` replaces Jacobian double and add (the ESP ECC block offers neither alone
on the C6). The public multiply entry points are four functions in `ecp.c`, and two of them are
wrappers that call the other two inside the same file. A plain rename would leave the wrappers'
callers, EC-JPAKE above all, on software. Proposal, with a header the module force-includes into
`ecp.c` alone:

- `mbedtls_ecp_mul_restartable` and `mbedtls_ecp_muladd_restartable` are renamed to `*_sw` by
  macro, so `ecp.c` keeps both software bodies under those names, and every call inside `ecp.c`
  that reaches them is software calling software.
- `mbedtls_ecp_mul` and `mbedtls_ecp_muladd` are declared weak (`#pragma weak`). The module
  defines all four public names; its strong `mbedtls_ecp_mul` and `mbedtls_ecp_muladd` replace the
  weak wrappers at link time. A call to a weak definition is not bound inside its own translation
  unit, so `ecp.c`'s own callers of `mbedtls_ecp_mul` (`mbedtls_ecp_gen_keypair_base`,
  `mbedtls_ecp_check_pub_priv`, `mbedtls_ecp_keypair_calc_public`) reach the replacement too. The
  host test proves this binding for each caller rather than trusting it.
- Callers outside `ecp.c` reach the replacements by name: `ecjpake.c` (`mbedtls_ecp_mul`,
  `mbedtls_ecp_muladd`), `ecdsa.c` (both restartable forms), `pk_ecc.c` (`mbedtls_ecp_mul`). The
  module's configuration has no `MBEDTLS_ECDH_C` and no `MBEDTLS_ECP_RESTARTABLE`.

No Mbed TLS source file changes, and the header and replacements exist only when the image
declares an ECC hook, so other images keep the stock functions.

**Hook declaration.** The SHA and ECC replacements export C symbols, which are global, so they are
declared once per image, not per `Node`: a `Crypto` declaration in the module's build options
(`sha256_block`, `p256_multiply`, both optional), next to the existing per-node run-time `.aes`. A
`multiple_instances` image shares one declaration, so two nodes cannot ask for different hooks. The
module never imports port code (ARCHITECTURE.md); the example passes HAL functions in, as the nRF
example passes `ecb.encrypt_block`.

**H2 constant latency.** `hal.ecc` gains `multiply_constant_latency`, which on H2 wafer revision
1.2 and later sets `ECC_MULT_SECURITY_MODE` for that call (H2 TRM v1.2 §20.4.3, ESP-IDF v6.1.1
`components/esp_hal_security/esp32h2/include/hal/ecc_ll.h`). Earlier H2 revisions return
`UnsupportedRevision`, so Mbed TLS uses its software multiply. The existing `multiply`, and the BLE SMP code that calls
it (`hal/radio/ble/smp_hardware.zig`), are unchanged, so their images are too. The C6 has no such
mode; whether secret scalars go to it is an [open question](#open-questions).

### 10. Entropy

On both chips the RNG is truly random only while the SAR ADC or the radio's high-speed ADC runs
(C6 TRM v1.2 §§26.3–26.4, H2 TRM v1.2 §27.4; ESP-IDF v6.1.1
`docs/en/api-reference/system/random.rst`), and `hal.rng` says so (`hal/rng.zig`). The TRMs say
only that the high-speed ADC is enabled automatically when the Wi-Fi or Bluetooth module (C6 TRM
v1.2 §26.4) or the wireless module (H2 TRM v1.2 §27.4) is; random.rst adds that it "may only be
available when the respective RF subsystem is active (e.g., not in sleep mode)". Nothing says
whether it runs in portable Sleep (phase I, MAC quiescent with the RF lease held), or while Wi-Fi
or BLE holds RF but is itself asleep. The SAR ADC source may be switched on only while no RF user
is accessing RF (`components/bootloader_support/include/bootloader_random.h`, the
`bootloader_random_enable` warning; random.rst, "Startup").

OpenThread v2026.12.0 FTD and MTD builds call `otPlatEntropyGet` only as Mbed TLS's entropy
source: `otPlatCryptoRandomInit` installs `handleMbedtlsEntropyPoll`, which calls it, as the one
strong source and seeds the CTR_DRBG (`src/core/crypto/crypto_platform_mbedtls.cpp`, lines 541,
559 and 565; the module's Mbed TLS configuration sets `MBEDTLS_NO_DEFAULT_ENTROPY_SOURCES`, so that
branch is compiled). `Random::Manager`'s constructor calls `otPlatCryptoRandomInit` and seeds the
non-crypto PRNG from the DRBG (`src/core/common/random.cpp`, lines 58–59), inside `otInstanceInit`
and before the MAC is built (`src/core/instance/instance.hpp`, `mRandomManager` before `mMac`). The
DRBG then reseeds from the same source whenever its reseed counter reaches
`MBEDTLS_CTR_DRBG_RESEED_INTERVAL` (Mbed TLS 3.6.8 `library/ctr_drbg.c`, line 632;
prediction resistance is off), so draws also come long after init, in whatever radio phase the
node is in, a sleepy child's portable Sleep included.

Proposal: a draw reads the RNG only while a source is known to run, and otherwise briefly takes a
state in which one runs.

- **RF users.** Wi-Fi, the BLE controller and either 802.15.4 driver. Each brings the PHY up with
  `register_chipv7_phy` (first, full calibration) or `phy_wakeup_init` (later enables) and closes
  it with `phy_close_rf`. The functions that make those calls differ between main and #169's
  branch, which moves the C6 BLE controller into `radio/ble/`:

  | PHY user | Bring-up on main | Bring-up on #169 |
  | --- | --- | --- |
  | C6 Wi-Fi, both 802.15.4 drivers, coexistence BLE | `radio/osi.zig` `phy.enable`, `phy.enable_modem` (through `phy_enable`, `phy_modem_enable`) | the same |
  | C6 BLE alone | `radio/bluetooth.zig` `phy_enable` | `radio/ble/esp32_c6.zig` `phy_enable` |
  | H2 portable 802.15.4 | `radio/ieee802154/portable_variant.zig` `H2_Hardware.calibrate`, `wake` | the same |
  | H2 BLE | `radio/esp32_h2_bluetooth.zig` `phy_on` | the same |

  Coexistence BLE reaches `osi.zig` from `radio/bluetooth.zig` `phy_on` on main, and from
  `radio/ble/esp32_c6.zig` `phy_on` and `radio/bluetooth_coex.zig` on #169; its bring-up, and its
  hold, are the `osi.zig` ones.
- **RF holds.** `hal.rng.hold_rf(user)` switches the SAR source off, only if it is on, and sets
  `user`'s hold in one masked section; `hal.rng.release_rf(user)` clears it in a masked section. A user is one PHY owner
  (the `osi.zig` PHY, C6 BLE alone, H2 802.15.4, H2 BLE), and a second hold by the same user is a
  no-op. Every function in the table calls `hold_rf` before its first regi2c or PHY-blob access
  (on the H2 the caller's clock enable already ran: `set_clocks(true)` before `calibrate` or
  `wake`, `clocks_on` before `phy_on`), so the hold is set and the source off before the first
  PHY write. The switch-off stops the trigger timer and attempts every noise-source clear
  before resetting both pattern tables, zeroing both calibration codes, and restoring the
  controller clock to XTAL with divider fields 4/0/0. It leaves the analog
  I2C master clock or an ADC clock: those go through the port's clock ownership
  (`hal/analog` `analog_clock_owned`, `apply_h2_phy_clocks`, `hal.adc`), because the PHY, regi2c
  and `hal.adc` need them (ESP-IDF `regi2c_ctrl.h`, the comment on the analog clock); the paired disable calls
  `release_rf` only after `phy_close_rf` and the rest of its close have returned. "RF held" means
  any hold is set. A Wi-Fi or BLE task preempted anywhere inside bring-up (full calibration
  included) therefore leaves RF held, and a Thread-side `sar_entropy(true)` sees it, which is what
  the `bootloader_random_enable` warning requires.
- **Holds and #169.** Step 1 has no #169 dependency and is written against main's layout. Only
  the C6-BLE-alone path moves between the layouts, so the PR that merges second moves its hold:
  #169 on its rebase if step 1 merges first, step 1 on its rebase otherwise. A source check in the
  port's `zig build test`, which the Ports workflow runs, makes a missed path a build failure: it
  reads every `.zig` file under `port/espressif/esp/src/hal/` and, in each function body that calls
  `register_chipv7_phy` or `phy_wakeup_init`, requires a `hold_rf` call before it, and in each that
  calls `phy_close_rf`, a `release_rf` call after it. A bring-up call moved to a new file without
  its hold fails that check on whichever rebase moves it.
- **SAR helper and hook.** `hal.rng.sar_entropy(on: bool) bool`, modelled on ESP-IDF v6.1.1
  `components/bootloader_support/src/bootloader_random_esp32c6.c` and `bootloader_random_esp32h2.c`.
  On H2, entry 0 is ADC1 channel 0 at 2.5 dB. IDF also programs ADC2 channel 1 at 2.5 dB in
  entry 1. Only entry 0 runs because the length field encodes one entry as zero.
  With `on` true it switches the SAR ADC source on only if RF is not held, checked in the same
  masked section as the switch, records the switch-on time, and returns whether the source is on;
  with `on` false it switches the source off. An explicit switch-off or RF hold panics after
  attempting every write and names the first failed clear. The SAR analog writer returns
  errors on a drain timeout or failed readback. A failed setup attempts the same cleanup
  and returns false. If rollback cannot confirm the noise-source clear or drain a transfer,
  ADC access is refused and any RF hold retries cleanup before proceeding. A word read before
  the SAR settle time (table 5) has passed since switch-on does not count. The module never imports port code, so
  `owner.zig` gains the hook type `SarEntropy = *const fn (on: bool) bool` and `Node.Init` an
  optional `.sar_entropy`, which the ESP example supplies as `hal.rng.sar_entropy` and the nRF
  example leaves null.
- **Around init.** `Node.init` calls `.sar_entropy(true)` before `otInstanceInit` and
  `.sar_entropy(false)` on return. When no RF user holds RF, the seed draws in `otInstanceInit` read
  the SAR source, and the portable driver's Enable, reached from inside `otInstanceInit`, switches
  it off with its RF hold before the PHY bring-up. When Wi-Fi or BLE already holds RF, the hook
  leaves the source off and returns false, and the seed draws take the entropy arm below, as every
  later draw does.
- **Every draw.** The `.entropy` hook the ESP example supplies is the portable driver's
  `entropy_fill` (table 4). It reads each word through a new `hal.rng.random_u32_checked(check)`,
  which keeps `hal.rng`'s ticket order, word spacing and slow fallback (table 5) and runs `check`
  in the same masked section as the word's read, once before the read and once after it. A word
  counts only if both runs pass; otherwise it is discarded and another is read. The queue, spacing
  and slow fallback only delay a read; the check decides whether it counts. There are two states
  with a running source, and each has its check:
  - **SAR source.** Both runs: the source is on, RF is not held, and the SAR settle time has
    passed since the switch-on.
  - **Entropy arm.** A short internal energy detection (phase M with the entropy attribute,
    table 1) whose result is discarded. The arm start is the clock read in the masked section that
    issues the ED command. Before the read: the phase is still M for this arm, and the clock is at
    or after the arm start plus the RX ramp (table 5). After the read: EVENT_STATUS has neither ED_DONE nor RX_ABORT
    set (ED_ABORT and ED_COEX_REJECT are RX_ABORT reasons in RX_STATUS, not event bits:
    `ieee802154_common_ll.h`; esp-ieee802154.md, "Measurement (M)"). The MAC latches them while the CPU is masked, so a word read before the receiver ramp
    completes, after the ED has ended, or after a preemption that outlasts the arm (an RTOS task
    switch, the Wi-Fi task or interrupt, `hal.rng`'s queue or its slow delay) fails the check and
    does not count. When the arm ends before the draw has all its words, the counted words are
    kept and a new arm reads the rest.

  From D it reads the SAR source if `Node.init` has switched it on; else, with RF not held and the
  SAR ADC free, it switches the source on for the draw and off after; a PHY enable in between
  switches the source off with its hold, the next read's check sees it, and the draw continues on
  the arm. Else it takes the RF lease as Enable does, runs the arm, and releases the lease as
  Disable does. In a phase where `energy_scan` would be Busy, it waits for the phase to end in
  Resolve, as table 4 says.
- **Portable Sleep.** Until GAP-rng shows that the high-speed ADC runs in phase I, a draw in I
  takes the entropy arm; the RF lease that the portable driver holds through Sleep
  (esp-ieee802154.md, "PHY tracking and teardown") is not taken as proof that the source runs.
- **Coexistence refusal.** On the C6, an arm the arbiter refuses (RX_ABORT with reason
  ED_COEX_REJECT, which ends M as Aborted) is not a failure: the draw waits for the grant, starting a new arm after each refusal,
  with no deadline. A node whose arbiter never grants 802.15.4 cannot send or receive Thread
  frames either, so waiting loses nothing the radio would not already lose, while `fatal` would
  reset the node whenever Wi-Fi or BLE traffic outlasted the retry deadline.
- **Opt-in.** Set `pub const rng_sar_entropy = true;` alongside the image root's
  `microzig_options` declaration. The latter can be `.{}` when the image needs no other options.
  Keeping the flag separate preserves the default HAL options type in firmware DWARF.
  With the flag set, `hal.adc` refuses the SAR ADC while the entropy source is on. Otherwise that
  check and the `hold_rf` and `release_rf` calls are not compiled, so images that do not set it
  are unchanged. On the portable driver, `rng_sar_entropy` also enables the entropy arm and
  `entropy_fill` independently of `ieee802154_enhanced`, including in a Zigbee image.

A draw keeps its counted words, a charge in µs, and `borrowed` (whether the draw itself took the RF lease; tracked per lease taken, not once at entry).

| Outcome | Charge | Next |
|---|---|---|
| Admission Busy: an owner wait (table 4 "wait" cells), the association pause held, a shared-reset park; or Enable Busy because a shared-reset or coexistence transition is pending, or because interrupts are still being unmapped after isolation | none | sleep one scheduler tick, then retry admission or Enable. The context that ends the Busy (Resolve, the `radio_admission` worker, or another task, such as one starting Wi-Fi or BLE) runs during the sleep whatever its priority, so the retries end when that context finishes. Without a running scheduler no other task exists (Wi-Fi and BLE need it), only interrupts end the Busy, and the retry repeats at once. In an interrupt nothing that ends the Busy can run: release any borrowed lease, then `EntropyUnavailable` at once |
| Enable Busy because a radio callback scope is active (the draw runs inside a callback with the driver in D, at entry or after a fault) | — | release any borrowed lease, then `EntropyUnavailable` at once: the callback scope cannot end while the draw runs, so waiting would never finish |
| Enable finds the MAC or wake IRQ route occupied by another owner at admission, after RF preparation or after coexistence enrollment | — | cancel any enrollment and release any borrowed lease without changing the other owner's route, then `EntropyUnavailable` at once |
| ED_DONE | reset to 0 if the arm added a word, else none | a new arm if words are missing |
| RX_ABORT reason ED_ABORT | the arm's programmed duration, unless the arm added a word (then reset to 0) | a new arm |
| RX_ABORT reason ED_COEX_REJECT | none, no deadline | a new arm |
| STOP by the driver's own Sleep or park (association pause, shared reset) | none: a coexistence action | a new arm after the pause or park ends |
| Fault at any site: admission handoff, startup verification, Resolve during the arm (watchdog, unknown reason), or while waiting on an owner | `duration_us` (the programmed ED duration), also when the fault came before any arm was programmed (admission handoff, owner wait); reset to 0 instead if this arm added a word | the driver is in D: apply table 4's D cell again. Read SAR if RF is not held; else Enable as a borrowed lease (Busy: see the Enable Busy rows above; HardwareFault or quarantine: `EntropyUnavailable` at once, as openthread.md's Recover calls `fatal` when `enable` fails). The draw never polls the fault queue; the sticky fault survives Enable for the adapter's `process` |
| Charge reaches `retry_us` | — | release any borrowed lease (Disable), then `EntropyUnavailable` |
| End of draw | — | If the draw borrowed a lease, at entry or after a fault, Disable it; the driver is then in D, which the adapter's Recover expects. A draw that borrowed none leaves the phase as it found it. If that Disable fails, the counted words stand and the draw succeeds if complete; the sticky fault reaches the adapter's `process` |

An outcome reported by the call that admits the arm counts exactly as one reported later.

Implementation note: the arm's end distinguishes ED_DONE, ED_ABORT, ED_COEX_REJECT, a driver STOP (pause or park) and a fault; a STOP must not collapse into an abort.

The SAR path (`fill_from_sar`) gives up its own source after `retry_us` of foreground time
and falls through to the arms. That never fails the draw by itself.

### 11. EUI-64, settings, alarms, logging, context

- **EUI-64.** As ESP-IDF v6.1.1 `components/esp_hw_support/mac_addr.c` (`esp_read_mac` for
  `ESP_MAC_IEEE802154`): the first three octets of the base MAC, the two-octet `MAC_EXT` eFuse
  field as stored, then the last three octets of the base MAC. `hal.efuse` gains the read.
- **Settings.** `kv_store` over `hal.drivers.Flash` on a data partition from the partition table,
  as the nRF node does, so both platforms share kv-store.md's power-loss rules. `hal/nvs.zig`
  (ESP-IDF's NVS v2 format) could back the same `Settings` interface, but its commit is not a
  multi-key transaction and reading an ESP-IDF device's OpenThread keys is not a goal, so a device
  moved from ESP-IDF firmware starts uncommissioned.
- **Flash erase.** `hal/flash` runs a transaction with every interrupt masked. A sector erase then
  stops the radio interrupt (no ACKs, no RX) for the part's erase time, which can exceed the
  sleepy-child poll timeout (openthread.md table 5). ESP-IDF keeps IRAM interrupts running during
  flash operations. A change is an [open question](#open-questions); the proposal, complete:
  - The transaction (`hal/flash/esp32_c6.zig`, `esp32_h2.zig`) raises the CPU interrupt threshold
    (`INTPRI_CORE0_CPU_INT_THRESH_REG`, C6 TRM v1.2 §1.6, H2 TRM v1.2 §1.6) to slot 29's priority
    instead of masking, so every interrupt at that priority or above runs while the cache is off.
  - Code that then runs with the cache off, and its RAM placement: the slot-29 closure (Resolve,
    MAC service, the radio deadline of proposal 8, wake delivery), already placed by
    `with_portable_ieee802154` and `with_portable_ieee802154_coex`, constants included; the notify
    hook it calls, `modules/openthread/src/radio.zig:Adapter.notify`, whose code the module places
    in an IRAM section when the option is on (its `Adapter` context is static data in RAM), as
    esp-ieee802154.md requires of any hook that runs with the cache off; and every other handler at
    or above the threshold. Slot 29 runs at `.highest`, and so do the Wi-Fi interrupt
    (`hal/radio.zig`), the BLE controller and the BT coexistence interrupts on #169's branch, so
    in a C6 image with Wi-Fi or BLE their vendor interrupt closures run too. #169 keeps those
    closures resident in coexistence images (esp-ieee802154-coex.md, "Cache-off execution"), and
    its GAP-iram (static analysis cannot bound the cache-off call graph through indirect vendor
    calls) applies unchanged.
  - Opt-in: a HAL option, default off, keeps today's masked transaction. A comptime check accepts
    it only in an image target that places every `.highest` handler it installs in RAM (the
    portable 802.15.4 targets), so a standalone BLE or Wi-Fi image cannot select it. Priorities
    are set at run time, so the check cannot see a handler the application installs and raises to
    the threshold; the option's documentation makes keeping such a handler RAM-resident the
    application's duty.
- **Alarms.** `alarm.zig` over `hal.drivers.clock_device()`, which reads SYSTIMER unit 0, the same
  clock as the radio's `now_us` (esp-ieee802154.md table 5). One clock for both is required by CSL.
- **Logging.** `std.log` through the HAL's logger, unchanged.
- **Context.** Decision 4 holds: one foreground context, `notify` sets a flag. A C6 image with
  Wi-Fi runs under the RTOS that the Wi-Fi blob needs, and the node gets one task.

### 12. Coexistence on the C6

Thread runs through #169's coexistence adapter (`with_portable_ieee802154_coex`). Timed operations
add two priority scenes, TX-at and RX-at, at MIDDLE as ESP-IDF's default
(`components/ieee802154/driver/esp_ieee802154_util.c`, `txrx_at` MIDDLE). RX-at sits above
ordinary RX (LOW). Ordinary TX already launches at MIDDLE under the coexistence doc's fair
time-sharing rule (a departure from ESP-IDF's LOW), so TX-at matches it. MIDDLE is one of the
three fixed inputs the coexistence doc already passes (for ACKs and TX launches), so no new PTI value is added;
the PTI row of table 3 says when each is written. Between the launch stage and the TIMER0 overflow
the MAC runs no operation (RX is retired), so a coexistence break (TX_ABORT 18) in a timed C or T
ends an operation the MAC started: it follows #169's break rules as for an untimed one, is never
`missed`, and its counter is spent and reported, never returned. A window without a
grant listens for what remains of it, as ieee802154-enhanced.md table 2 says. The load limits of
#159 (GAP-load) bound what a router can promise under Wi-Fi traffic; this design does not change
them. The rules here for timed operations take effect in a coexistence image, at 160 MHz, once
GAP-launch has passed in such images. Until then, and at any other clock, the driver does not offer
them there, and `Node.init` refuses its radio (proposal 6, "Qualified CPU clock and build").

**Parks and the association pause.** The coexistence doc's
[shared reset transaction](esp-ieee802154-coex.md#shared-reset-transaction) parks the MAC and
carries its logical state across the reset, and its
[association pause](esp-ieee802154-coex.md#wi-fi-association-pause) runs ordinary Sleep and
delivers exactly the results of a client Sleep. Timed operations follow those two rules, as
proposal 10's entropy arm does. This table supersedes the coexistence doc's former "`receive_at`
unsupported" and "timed transmit unsupported" cells, which that doc now points here for.

| Item | Shared-reset park | Association pause |
| --- | --- | --- |
| Q at entry (launch stage not reached) | Kept, as the park keeps other logical intent. The park revokes the portable route on slot 29, the radio deadline's source included, so a far stage that falls due in the park stays latched (the comparator interrupt is level-type until cleared) and no far stage launches during the park. After restore republishes the route, Resolve services it through proposal 6 unchanged: if the launch tick is within `M` of `now1`, `missed`, the counter returned under proposal 3's rule. If park settlement or the restore ends the ACK or entropy arm that such a stage waited for too late for the launch, Q ends `missed` there, before listening resumes, so that the idle RX it resumes goes ahead of a window | The pause's ordinary Sleep ends Q `aborted` (table 4 `sleep`); no counter was taken |
| Timed C or T at entry, before TX SFD evidence | Park settlement stops TIMER0 and disables the route first, then retires the C or T as it retires an untimed one. Without SFD or TX_DONE evidence, `missed`; with either, settled as an untimed C or T. The counter is spent, unless the untimed settlement is a busy CCA, which returns it (proposal 6, "Ending a timed launch"; proposal 3) | Sleep's Close in the same order (table 4 `sleep`): `aborted`, or with SFD or TX_DONE evidence the base Close result for a started attempt; the counter spent either way |
| Timed C or T with TX SFD evidence | As an untimed C or T in the park | As an untimed C or T under Sleep |
| Open window (Rw) at entry | Park settles its RX as in R (an owned frame keeps its ACK on its original deadline). The window stays due; after restore's RX selection (response window, explicit Receive, idle RX), the continuation opens it for what remains if nothing it yields to is live. Restore decides "due" from the window's start and end against the clock, since it selects RX before Resolve services the deadlines latched during the park. A refused park can have settled the frame that held an ended window's arm; it arms the radio deadline at once, whose service closes that arm | The pause's Sleep ends it and keeps a window that has not started, as Sleep does |
| Window start or end falling due in the park or pause | Latched with the revoked route and serviced after restore: a start records the window as due, and the continuation opens it if still due; an end drops it | Serviced in Resolve, which records it. A window start opens no RX while the pause holds: the pause launches no RX until its release. At release, after base Enable and eligible idle-RX restore, the continuation opens a still-due window for what remains |
| `receive_at` during | Recorded. It is not a conflicting call: it writes only RAM and the SYSTIMER comparator, which is outside the reset; the comparator's level is serviced after restore | Recorded in Entering, Paused and Resuming; the window opens no RX until the release |
| Timed `transmit` during | Busy before touching hardware, as the park returns for other conflicting typed calls (coexistence table 4) | Busy in Entering, Paused and Resuming, as untimed `transmit`: no Q exists while the pause holds |
| TX with `receive_after` at entry (proposal 15) | The park keeps the request with its TX. Where the park's settlement ends the TX with a status that applies it, the TX channel and idle RX are the logical state that the restore arms. Q keeps its request | The pause's Sleep is the driver's own, so it does not supersede the request. A TX that it ends with a status that applies the request makes the release restore idle RX on the TX channel; an `aborted` one leaves the restore as it was at the claim. Q ends `aborted` |
| Fault during | Base: windows cancelled, Q ends `failed`; a timed C or T past its start write ends `failed` with the counter spent | Base fault result; windows cancelled |

K follows a C or T break. A timed C or T that breaks enters K as an untimed one does and is never
`missed`; Q never coexists with K (table 4 admits timed `transmit` only after masked recovery),
and a window that falls due during K opens on the continuation after K if still due.

With a Wi-Fi station connected, ordinary RX follows the coexistence doc's
[fair time-sharing](esp-ieee802154-coex.md#fair-time-sharing-with-a-connected-station) Rule 2: a
frame that overlaps the Wi-Fi slot (51.2 ms of each 102.4 ms period with BLE stopped, a measured
window of similar length with BLE running) may be lost, and the MAC reports no event for it. What
Thread on a C6 gets, with OpenThread v2026.12.0's defaults (`src/core/config/mac.h`,
`config/child_supervision.h`, `thread/mle.hpp`, `mac/data_poll_sender.cpp`):

| Traffic the C6 receives | Sender's recovery | What Thread gets |
| --- | --- | --- |
| Acknowledged unicast from an OpenThread sender: data, MLE, a child's data poll | Up to 15 MAC retries (`OPENTHREAD_CONFIG_MAC_DEFAULT_MAX_FRAME_RETRIES_DIRECT`). After each missing ACK the sender waits a random 0 to 2^be − 1 periods of 320 µs, `be` rising from 0 to 5 (`OPENTHREAD_CONFIG_MAC_ADD_DELAY_ON_NO_ACK_ERROR_BEFORE_RETRY`), then runs CSMA-CA | Those delays alone average 53.76 ms and reach 107.52 ms over 15 retries, so the 16 attempts usually span more than the slot and one lands outside it. They all fall in one slot only when the random delays stay near zero: 16 attempts at the 1664 µs minimum spacing cover 26.6 ms. A frame lost that way recovers only above the MAC |
| The same from a sender with the IEEE default `macMaxFrameRetries` (3) and no added delay | Four attempts that can cover as little as 6.7 ms | All four can fall in one slot. Recovers only above the MAC |
| MLE unicast | MLE retransmission after `kUnicastRetxDelay` (1000 ms) | Each retry moves about 24 ms earlier in the period, so the window is left within three retries; each attempt also has the MAC retries above. Recovers |
| Broadcast (MLE advertisements, multicast data) | No MAC retry | Lost in the slot. MLE advertisements recur on the Trickle timer; multicast data relies on its application |
| Downlink to a C6 sleepy child after its data poll | The child's poll is a TX at MIDDLE; its ACK (W) is MIDDLE. The parent sends the pending frame once per poll (`OPENTHREAD_CONFIG_MAC_DEFAULT_MAX_FRAME_RETRIES_INDIRECT` 0), for at most 4 polls (`OPENTHREAD_CONFIG_MAC_MAX_TX_ATTEMPTS_INDIRECT_POLLS`). A child that hears no frame within `OPENTHREAD_CONFIG_MAC_DATA_POLL_TIMEOUT` (100 ms) polls again at once, up to 5 times (`kQuickPollsAfterTimeout`) | The quick polls are about 100 ms apart, close to the 102.4 ms period, so each response lands only a few ms of phase from the last. All four attempts can fall in one window, and the parent then drops the frame; it recovers only above the MAC. GAP-timeshare |
| Child supervision | The parent sends a supervision message after 129 s without traffic (`OPENTHREAD_CONFIG_CHILD_SUPERVISION_INTERVAL`); the child times out after 190 s (`..._CHECK_TIMEOUT`) | Many polls and retries fit in that span, so a slot loss alone does not detach a child |
| CSL receive windows (C6 as a CSL receiver) | Timed RX-at at MIDDLE, above ordinary RX. The CSL sender tries at most 4 windows (`kMaxCslTriggeredTxAttempts`) | A CSL period is a whole number of 160 µs units, and 640 units are exactly 102.4 ms. A period at or near a multiple of the scheme period keeps every window at one phase. Whether the arbiter grants RX-at MIDDLE inside the Wi-Fi slot is unmeasured. GAP-timeshare |

### 13. Address filter

`set_accept_unaddressed` is required by the module. It enables the MAC's `PAN_COORDINATOR` setting
and tells the software filter to admit destinationless data and command frames from any source PAN
without ACKing them. The filter still checks a destination PAN when present. This software setting
is independent of `set_pan_coordinator`, whose own-PAN rule still applies when
`set_accept_unaddressed` is off. Step 2 advertises `enhanced_ack` with the enhanced opt-in. Step 4
measures whether the hardware admits these frames and clears the bit if GAP-filter fails.
`alternate_short_address` is reported false, so the call stays null; ESP-IDF has no alternate short
address either.

### 14. Opt-in and examples

- `pub const ieee802154_enhanced = true;` in the ESP image root enables the portable MAC extensions.
  With an interrupt stack, the image must raise `cpu.interrupt_stack.size` above its default to
  at least `ieee802154_portable.minimum_interrupt_stack`; a smaller one is a compile error.
  Like `rng_sar_entropy`, the root declaration preserves the default HAL options type. Off, the capability bits stay false and the new state and
  code are not referenced. An image without an 802.15.4 driver is then unchanged byte for byte. One with
  a driver can differ: the interface gains entries, and code that the driver uses with and without the
  option changes. The crypto hooks are reached only through `modules/openthread`; the SAR entropy helper and the flash threshold have their own
  options. The portable entropy arm and `entropy_fill` compile with `rng_sar_entropy` alone
  (proposal 10).
- `examples/espressif/esp/src/openthread_cli.zig`: one source for both chips, built FTD and MTD for
  each, using the module's `cli` and the lazy dependency as the nRF example does.
- `scripts/image_compare.sh` proves the opt-in for each step (Implementation steps).

### 15. RX after a transmission

With the opt-in the driver reports `receive_after_transmit` and honours `TxRequest.receive_after`.
The contract is the interface's (`TxRequest.receive_after`, `VTable.transmit`) and
[ieee802154-enhanced.md](ieee802154-enhanced.md) ("No deaf gap", tables 2 to 4): the interrupt that
ends the TX turns idle RX on, on the TX channel, as if `receive(channel)` and
`set_rx_on_when_idle(true)` had run then. OpenThread sets it on every request and calls no `receive`
after a TX ([openthread.md](openthread.md)). The capability does not depend on the timed ones: it
needs no deadline and no calibrated offset, so it holds at every CPU clock, in every build and in
pair images.

**The request.** `core.Tx` carries a `receive_after` flag, a field only with the opt-in, as
`security` is. `transmit` writes it at admission, with the rest of the request; it moves from Q to C
or T with the queued request, stays through backoff, reassessment and every retry, and ends with the
TX. A refused `transmit` writes nothing. Q and a TX on the radio exclude each other, so there is at
most one flag, and nothing can carry one TX's flag into the next. Rejected: a flag in the driver
state beside the TX, which every terminal and refusal would have to clear.

**Which terminals apply it.** The status decides, not the phase:

| Terminal | Applied |
| --- | --- |
| `sent`, `acked`, `no_ack` after the last retry, `channel_access_failure`, `missed` | yes |
| `failed` without a fault: an engine or seal refusal, a coexistence break, a skew stop that came too late | yes; after a break, RX starts when K ends |
| `aborted`: `sleep`, `disable` or `deinit` ended the TX (they have already cleared the flag), or the driver did, in a shared-reset park or the association pause's Sleep | no; the RX intent stands as after a TX without the flag. OpenThread's adapter calls `receive` after this status, and only after this one |
| any terminal that a fault publishes | no; the fault clears the flag first, enters D and drops every RX request |
| a terminal that was earned before a fault in the same snapshot | applied, then the fault discards the RX request. No RX starts, and `enable` starts none. The idle policy can be left true; the caller's recovery sets it, as after every fault |

A retry, a backoff slot and a reassessment are not terminals and apply nothing. While a backoff
listens, its arm is on the TX channel as in the base, and a frame that owns that arm, with its ACK,
finishes before an exhausted backoff ends the TX, so the flag is applied after it.

**Applying it.** One function does it. `finish_tx` and `finish_queued` call it while they publish
the terminal, in the same masked section, so no `poll` can see `tx_done` before it. It:

1. retires a live response window and discards its deferred renewal;
2. drops the explicit request, sets the persistent RX channel to the TX channel and sets the
   requested idle RX;
3. sets the idle policy true in all three settings generations.

It starts no RX. The settlement's ordinary continuation (`resume_rx`) does, and finds idle RX on the
TX channel as its first live intent. RX therefore starts through the one path that owns credit, DMA,
the scene and the start check, once the TX producer is quiet. With no free RX slot it starves and
starts at the poll that frees one, as idle RX does. The terminal has its own reserved slot, so it is
never lost for that.

In C6 coexistence images an RX break hold delays this RX as it delays any other
([esp-ieee802154-coex.md](esp-ieee802154-coex.md#rx-break-hold)). A TX producer that ends by itself
owes no hold: its admission, backoff slot or launch stage retired any earlier one. A terminal meets a
hold only where a data RX arm was the last to use the radio:

- the backoff is exhausted while a frame owns the B arm, and a live reason 7 break ends that frame.
  The break ends the arm and the TX in one service: `channel_access_failure` is published and
  applied, then the hold runs;
- a queued TX ends `missed` in R or Rw while a hold runs, or its service finds the break of the arm
  that it retires.

The terminal never waits for the hold. At the hold's compare idle RX starts on the TX channel. If the
flag was superseded and no other RX intent is left, the phase is I and there is no hold.

Step 3 writes every generation because a setter in progress has already copied the policy into its
candidate. A terminal in that setter's handoff would otherwise be undone when the setter commits.
The arm of a generation that is still pinned reads the policy only to decide whether an explicit
request was one-shot, and step 2 has dropped that request. Rejected: a second "forced idle" flag
beside the policy, which `state`, the pause, the pending-ACK rule and each setter would have to
combine with it.

**What supersedes it before the terminal.** `sleep`, `disable`, `deinit` and `set_rx_on_when_idle`
with either value clear the flag. They do so once the call is past its entry refusals and before the
dispatch settles anything, so also before the handoff. Two cases need that order:

- Close ends W with `no_ack`, which would apply the flag and leave the idle policy true behind a
  Sleep;
- `set_rx_on_when_idle` with the value already committed returns without publishing a generation,
  unless it is `true` and turns a suspended idle RX back on.

A terminal that the hardware had latched but no service had published counts as later than the call.
The caller cannot tell the two orders apart. After the call the ordinary rules hold: `false` keeps
the TX and leaves RX off after it, and `true` leaves idle RX or an explicit request on the channel
that `receive` chose, not on the TX channel. A call that is refused, Busy in a park or a pause
included, clears nothing. `receive` is Busy in B, C, T, W and Q, so it cannot supersede.
`receive_at`, the other setters and `poll` leave the flag alone.

**After the terminal** there is no flag, only idle RX on the TX channel. Every later call is an
ordinary call in R: `receive` retunes, `sleep` stops it and `set_rx_on_when_idle(false)` ends it.

**Precedence at the terminal.**

| Intent live at the terminal | Result |
| --- | --- |
| Pending-ACK response window | Not opened: the test that opens it counts a live flag as idle policy true. Idle RX on the same channel receives the pending frame, and has no cutoff after which the radio is off. Where the flag was superseded by `set_rx_on_when_idle(false)`, the window opens as in the base |
| Explicit `receive` request, also one on another channel | dropped, as a new `receive` on the TX channel would replace it |
| Idle RX on another channel | moves to the TX channel and stays there |
| `receive_at` windows | kept. They yield to idle RX (proposal 7) and open for what remains once it is off |
| Idle policy false | becomes true and stays true, until a setter changes it |

**A queued TX that ends `missed`** can find an RX arm still listening. The arm is kept only if it is
an ordinary arm, for idle RX or an explicit request, on the TX channel. Any other quiet arm is retired
by the quiet handoff in the same service, and the continuation starts idle RX. That includes a
response arm on the TX channel, although `receive` keeps one there: its window ended with the
terminal, so the base rule for an expired response would retire it at the next service, at a moment
that nothing chose. An arm that owns a frame finishes the frame and its ACK on its own channel first,
and the continuation then picks the TX channel.

For this `window_arm_stale` becomes a test of every arm: with no TX and no measurement, a quiet arm
whose origin or channel is not the one that the continuation would choose is stale. The test also
catches an arm whose frame the MAC rejected after the terminal. Elsewhere the call or the expiry that
changes the intent also retires the arm, so the test finds nothing, with one exception: any arm whose
intent has already ended and that is, or becomes, quiet in a service on behalf of `sleep`, `disable`
or `deinit`. The base leaves such an arm to that call's Close. Examples are the arm of a response
window that expires in that service, and one whose window expired earlier under a frame that the
service then finds rejected. The test finds the arm and retires it just before the Close would,
starts no RX, and the Close then has no arm to stop. The matrix checks both over every base cell: the
wider test finds an arm that the window test did not in that case only, and the call's result and the
state after it are those of the base.

**Entropy arm.** It runs with no TX, or in Q before the far stage. When it ends, the continuation
reads the channel as it is then, so nothing is added.

**Parks and the association pause.** Proposal 12's row. The pause samples the idle intent when it
claims the radio, and then its Sleep retires the TX. If that Sleep cleared the flag like a client's,
a TX that ended `sent` or `no_ack` would be followed by a radio that after the release
stays off, or listens on the channel saved before the TX, and OpenThread, which acts only on
`aborted`, would not know. So a pause's Sleep keeps the flag. The
terminal sets the channel and the idle policy, but not the requested idle RX: the continuation must
find nothing to start while the pause holds. It reports to the pause that idle RX is owed, and the
pause adds that to its sampled intent. The release then restores idle RX as it restores any other. A
client `sleep` or `set_rx_on_when_idle(false)` during the pause withdraws it, and `disable` ends it,
by the pause's own rules. A client Sleep that arrives while the pause's Sleep settles is serialized
after it.

**Without the opt-in** the capability is false, the interface wrapper refuses the flag as
Unsupported, and the field, the function and the wider stale-arm test do not exist. Such images stay
identical, byte for byte.

**When it listens.** Table 5 has the bounds, "TX terminal to idle RX". RX with the flag starts as soon
after a terminal as it does with idle RX already on, so the limits below are also the base's.

- After a frame without an ACK request, every other station senses the channel first. Its preamble
  begins no sooner than a CCA and a turnaround after the frame, 128 + 192 = 320 µs, and the receiver
  is up by then.
- After an unanswered frame, no station times itself from the end of the ACK wait, which only the
  sender knows. The driver's peer watchdog ends the wait, up to 64 + 1,184 + 64 = 1,312 µs after the end
  of the frame, unless the MAC reports its timeout first. The MAC can report later than its programmed
  864 µs, so the bound does not count on it (esp-ieee802154.md table 5, "Legacy sender ACK wait"). A
  peer that received the frame, and whose ACK was lost, counts from its ACK's end. A parent that answers
  a data request without CSMA-CA begins 192 to 512 µs after it (IEEE §7.5.6.3), at most 1,056 µs after
  the request's end. The watchdog's wait covers that, and by the same clause a device waits for the
  frame only once it has the ACK. A parent that uses CSMA-CA, as OpenThread does, can begin at any time,
  during the wait too. A frame that begins before the receiver is up is lost, and the repeat covers it:
  a unicast's sender gets no ACK, and a device whose request got no ACK asks again. So nothing requires
  the time after `no_ack` to be as short as after `sent`, or the wait to end when the ACK can no longer
  come.
- After an ACK with Frame Pending, a parent without CSMA-CA can begin after the turnaround alone, 192 µs,
  sooner than the bound. The receiver then has only the rest of the preamble and can lose the frame,
  which the parent sends again.
- After `missed`, nothing of the driver was on air for a station to time itself from. The bound counts
  from the call.

**Cost.** Applying it is a fixed number of RAM writes: no register, clock read, STOP or loop over a
table. A live response window at a `missed` terminal adds one TIMER0 stop, which retiring it always
costs. The RX start that follows is the one that a TX with idle RX already on has at its terminal.
The rows of table 5 whose service runs the wider stale-arm test need a reading (GAP-rxafter).

### 16. The adapter's requirements

`modules/openthread/src/radio.zig` checks two lists in `Adapter.init`: `required`, the capability
bits, and `required_calls`, the optional slots it calls. It also relies on behavior that no bit
states. The driver meets both, and a host test holds it to them:

| The adapter needs | The ESP driver |
| --- | --- |
| every bit of `required` | with the opt-in, at the qualified CPU clock and build (proposal 6). Elsewhere the timed bits are false and `init` refuses the radio, by design |
| every slot of `required_calls` | the same condition |
| RX on the TX channel after every terminal but `aborted`, with no call | proposal 15 |
| setters, `set_mac_keys`, `set_csl` and source match before the first `enable`, and again after a fault | they run in D |
| exactly one terminal for each admitted TX or scan, a fault included | base "One terminal", and `record_fault` publishes it |
| `transmit` and `energy_scan` give Busy only for a wait that ends | an owned frame, its ACK, a park or a pause. The adapter repeats the call until its staging deadline, 10 ms, and then ends the operation itself. For an untimed TX that is channel access failure, which is what a channel busy with frames for that long is |
| `rssi` right after `receive` | InvalidState until the arm has settled, Busy during an ACK. The adapter repeats both |
| energy scans of any length that `otPlatRadioEnergyScan` can ask for: 1 to 65,535 ms | with the opt-in, up to 65,535,000 µs (below) |

**Long energy scans.** `energy_scan` guarantees every caller only `max_portable_scan_us`, 65,535 µs,
and leaves longer scans to the driver. The adapter passes the whole duration in one call, so a
driver without longer scans reports no value for each OpenThread scan of 66 ms or more. With the
opt-in the ESP driver accepts up to 65,535,000 µs, the longest that the platform call can ask for.
That is 4,095,938 symbols, inside the 24-bit `ED_SCAN_DURATION` field (esp-ieee802154.md table 5),
and TIMER1's 32-bit microsecond compare holds its watchdog. The measurement's duration becomes a
`u32` with the opt-in only, and above the limit `energy_scan` returns InvalidArgument as before. A
scan stays one operation with one terminal. Rejected: splitting the scan in the adapter, which adds a
phase, gaps between the parts and a radio that must be restarted for each; raising
`max_portable_scan_us`, which binds drivers that no consumer asks for more.

The register field has 24 bits, but ESP-IDF writes at most 16
(`ieee802154_common_ll.h:ieee802154_ll_set_ed_duration` takes a `uint16_t`), so nothing shows that the
MAC counts the upper ones. Hardware must show that it measures for the whole programmed time and keeps
the maximum over it (GAP-rxafter). If a scan ends before its programmed time, the MAC does not honour
more than 16 bits. The limit is then 65,535 symbols, 1,048,560 µs, and a longer request keeps returning
InvalidArgument. OpenThread scans of up to 1,048 ms then work, and the adapter reports a longer one
without a value. A scan that runs for its whole time without the peak of a frame in it shows something
else: a level that the MAC did not measure or keep.

**A scan that coexistence refuses.** On the C6 a scan runs at LOW priority. RX_ABORT reason 26,
ED_COEX_REJECT, ends it whenever in M it arrives: the driver publishes one `energy_scan_failed` with
Aborted, drops the peak measured so far, which would not cover the requested time, and starts no
second try. The adapter reports the scan without a value. The name says that the arbiter refuses a
start. ESP-IDF does not say whether it can also end a running scan, or what the MAC measures while
another radio holds the RF: it treats the reason as a failed ED in any case, and the registers
have no separate reason for a break of a running one. The difference matters for a long scan. If only
a start can be refused, the length does not change the risk. If a running scan can be ended, a scan
longer than the Wi-Fi slot (51.2 ms in each 102.4 ms with a connected station, esp-ieee802154-coex.md)
always meets one and can fail every time. The reason would be 26 or 24, ED_ABORT, which also ends M as
Aborted. A third outcome ends no scan at all: `energy_scan_done` arrives on time, but the MAC measured
nothing during the Wi-Fi slots, so the peak misses a burst sent in one. GAP-rxafter measures which
holds. No result changes the driver's rule. If long scans beside a connected station give no value,
or a peak that can miss what was sent during the Wi-Fi slots, the documentation of the ESP example
must say so.

**The host test.** The table of driver calls and the translation of a `TxRequest` into the reducer's
call are in `portable.zig`, which only builds for the chip. A test with its own table would pass
while the driver drops a field. So both move to a file that the host builds too, generic over the
handle that dispatches them; `portable.zig` instantiates it with the radio, the test with a handle
over the production reducer and the matrix's executor. The move changes no opted-out image. Three
tests use it:

- *Declared.* `required` and `required_calls` move to a file of the module that imports neither
  OpenThread nor C, together with the check that `init` makes. The ESP port's `zig build test`
  compiles that file against the driver's table and `reported_capabilities()`, for the C6 and the
  H2, at a qualified clock. A bit or a slot that the module adds and the driver lacks fails there.
  The same check refuses the radio at an unqualified clock.
- *Translated.* A comptime loop over the fields of `TxRequest` gives each a non-default value and
  requires that it reaches the reducer's call, or that the test names why it does not. A new field
  fails to compile until it is handled.
- *Behaved.* The adapter itself, with the module's test owner, runs over the driver's table: each
  row above, and for each TX status that RX is on the TX channel, by the reducer's armed RX, before
  the adapter makes another call. It needs the module's C headers, so it is a step,
  `test-openthread`, that the port's test step runs as a separate build with a lazy dependency on the
  module, as the nRF port runs its Spinel fixtures (`port/nordic/nrf5x/build.zig`, `test-spinel`).

Rejected: the check only in the example's image, where a missing bit is an error at run time that no
build finds; copying the lists into the port, which goes stale silently.

## Code map

Planned changes; files marked new do not exist yet.

- `drivers/src/ieee802154/keys.zig` (new): key slots, counters and the return rule, seal history,
  probing table (moved from nRF).
- `drivers/src/base/IEEE802154_Radio.zig`: the `tx_at_lateness_us` slot, implemented by both
  drivers and required by the OpenThread adapter (ieee802154-enhanced.md decision 6 and its
  consumer table).
- `port/espressif/esp/src/hal/radio/ieee802154/portable_enhanced.zig` (new): ACK build and seal, TX
  launch security, CSL phase, Q, windows, radio deadline. Called from Resolve.
- `port/espressif/esp/src/hal/radio/ieee802154/portable_core.zig`: `Tx.receive_after`, its
  application at the terminals, the pending-ACK test and the stale-arm test (proposal 15); the scan
  limit at admission and the `u32` duration of `Measurement` and of the `ed_start` action (proposal
  16). `reference_model.zig` and `portable_matrix.zig`: the same rules in the oracle, with the scan
  limit, `start_measure` and the duration of `arm_measurement`.
- `port/espressif/esp/src/hal/radio/ieee802154/portable_timing.zig`: `rounded_symbols_us` takes a
  `u32`, for the watchdog (proposal 16).
- `port/espressif/esp/src/hal/radio/ieee802154/portable_mac.zig`: `inspect_assessment` takes a `u32`
  duration. The `ED_SCAN_DURATION` write already converts to 24 bits. The 13 bits of the programmed
  length in the launch trace stay: only the chained CCA's 8 symbols are read back from it (proposal
  16).
- `port/espressif/esp/src/hal/radio/ieee802154/portable_calls.zig` (new): the driver's call table
  and the `TxRequest` translation, generic over the handle; `portable.zig` instantiates it (proposal
  16).
- `port/espressif/esp/src/hal/radio/ieee802154_pause.zig`, `association_episode.zig`: the owed idle
  RX of a TX that the pause's Sleep ended (proposal 15).
- `modules/openthread/src/radio_requirements.zig` (new): `required`, `required_calls` and their
  check, used by `radio.zig` and by the ports' tests (proposal 16).
- `port/espressif/esp/src/hal/radio/ieee802154/portable_entropy.zig` (new): `entropy_fill` and
  the entropy arm (proposal 10, table 4).
- `port/espressif/esp/src/hal/sha.zig:block` (new function): one SHA-256 block over a caller's state.
- `port/espressif/esp/src/hal/ecc.zig:multiply_constant_latency` (new function).
- `port/espressif/esp/src/hal/rng.zig`: `sar_entropy`, `hold_rf`, `release_rf` and
  `random_u32_checked` (new functions), behind `rng_sar_entropy`. The PHY bring-up and close
  functions of proposal 10's table call `hold_rf` and `release_rf`, behind the same option: on
  main `radio/osi.zig`, `radio/bluetooth.zig`, `radio/ieee802154/portable_variant.zig` and
  `radio/esp32_h2_bluetooth.zig`; on #169 `radio/ble/esp32_c6.zig` in place of
  `radio/bluetooth.zig`. The source check of proposal 10 is a new host test in the port.
- `port/espressif/esp/src/hal/efuse.zig`: `MAC_EXT`, EUI-64.
- `modules/openthread/src/crypto.zig`, `owner.zig`, `root.zig`, `build.zig`: fallible `.aes` hook,
  the `SarEntropy` hook type in `owner.zig` and the optional `Node.Init.sar_entropy` that
  `Node.init` calls around `otInstanceInit`, image-wide `Crypto` hooks, `ecp.c` force-include
  header and replacements, SHA-256 block.
- `examples/espressif/esp/src/openthread_cli.zig` (new): passes `entropy_fill` as `.entropy` and
  `hal.rng.sar_entropy` as `.sar_entropy`; `examples/nordic/nrf5x/src/openthread_cli.zig` returns
  an error from its AES hook instead of panicking.
- Step 5 only: `port/espressif/esp/src/hal/radio/ieee802154.zig` loses the legacy secured-ACK path
  (`arm_enhanced_ack`, the `enhanced_ack` branch of its event service and option); its
  `configure_security` and `ieee802154/header.zig:seal_software` stay for its secured TX.
  `examples/espressif/esp/src/selftest_ieee802154_sec.zig` loses its secured-ACK cases.

## Invariants

The invariants of [ieee802154-enhanced.md](ieee802154-enhanced.md#invariants) hold, with these
ESP forms:

- **No plaintext on air.** A secured frame's command is issued only after the engine registers read
  back as written and the staged header re-parses as the frame requires (levels 5–7), or after the
  CPU MIC is in the buffer (levels 1–3).
- **ACK on time.** A secured ACK is notified only if `(now − service sample) + E ≤ B`
  (table 5); otherwise it is withheld. Its counter is reported either way.
- **Order on air.** Counters are taken in Resolve at the launch command, in command order.
- **No reused nonce.** A counter returns to its slot only with the same key identity and an
  untouched next counter (proposal 3). A timed launch's counter returns only on a refusal before
  its TIMER0 start write, or on a busy CCA; every other end after that write spends it
  (proposal 6).
- **Launch never early, late by at most `S` + 1 µs.** A timed launch's route is enabled before TIMER0
  starts and TIMER0 starts later after `now1` than its prescaler can cut from the count, so the
  overflow is not before the tick. This holds at every clock of the C6, 160 MHz included, where that
  time is shortest (table 5, "Start after `now1`"; proposal 6, "Faster"). It is late by at most `S` +
  1 µs, which the driver declares as `tx_at_lateness_us`, `timed_launch_skew_us + 1` (proposal 6). The SFD follows the overflow by the
  time in the launch offset, known to a measured error. That error and the RX latch delay, by which
  the SFD is early at the antenna, are in `uncertainty_10us`. A launch the skew
  check finds later than `S` is stopped: TIMER0 and the route first, then STOP in the ramp if the
  overflow latch is set, and it ends `missed` (GAP-rampstop). If that STOP comes too late to keep the
  frame off the air, the TX ends `failed`, never `sent` or `acked`.
  Every end of a timed C or T before its SFD evidence stops TIMER0 and disables the route first.
- **Window is lowest.** A receive window listens only where the continuation would otherwise
  choose I, and while a timed TX is queued only the window that was open when it was queued,
  until the launch stage or that window's end; it yields to every other operation and intent and
  resumes for what remains (proposal 7).
- **No deaf gap after TX.** Every terminal of a TX with `receive_after`, except `aborted` and a
  fault's, leaves idle RX requested on the TX channel before the terminal can be polled, and the
  same Resolve service starts it unless a rule delays every RX: K, a coexistence RX break hold, no
  free slot, a park or a pause. No foreground call but the `poll` that frees a slot is needed
  (proposal 15).
- **One radio clock.** The radio, the radio deadline, the alarms and the CSL computations use
  SYSTIMER unit 0.
- **One radio interrupt.** The radio deadline shares slot 29 and the Resolve executor; teardown
  isolates it with the other sources.
- **Crypto falls back.** Every foreground hardware crypto call that fails, for any reason the HAL
  can return, gives the software result, never an error, to OpenThread or Mbed TLS. Resolve's CPU
  AES path for levels 1–3 has no software fallback within its budget: a failure there withholds the
  ACK or fails the TX before any command (table 3).
- **Entropy only from a running source.** The entropy hook counts an RNG word only if checks run
  in that word's masked read section, before and after the read, show a running source at the
  read: the SAR source on, RF not held and the settle time passed; or an entropy arm still in M,
  at or after its start plus the RX ramp, with neither ED_DONE nor RX_ABORT set in EVENT_STATUS after the read. RF
  held, a started radio, portable Sleep or an arm's ED_DONE alone is never taken as a running
  source.
- **SAR off while RF is held.** A PHY user's hold is set, and the SAR source switched off, in one
  masked section before that user's first regi2c or PHY-blob access, and cleared only after its PHY close has
  returned; the SAR source is switched on only in a masked section that finds no hold. The
  switch-off clears only the noise-source bits and never gates a clock a PHY, regi2c or `hal.adc`
  needs.
- **Opt-in.** An image that sets none of `ieee802154_enhanced`, `rng_sar_entropy`, the flash
  threshold option, and does not use the module, has none of the new behavior. Without an 802.15.4
  driver it is unchanged; with one, code that it shares with opted-in images can change.

## Design tables

These add rows and columns to the tables in esp-ieee802154.md (base) and, in C6 coexistence images,
esp-ieee802154-coex.md (coex). Columns: D, I, R, B, A, C, T, W, M are the base phases; K exists
only in C6 coexistence images; Rw is R with an open window; Q is the timed-TX-queued flag, set while
the MAC is in I, R, Rw or A. "Base" in a cell means the base table's cell for that row and column
(the coex cell in coexistence images); it is used only in the columns those tables define.

### 1. Phases

| Phase | Hardware doing | Entered by | Left by | Owner of the transition |
| --- | --- | --- | --- | --- |
| Q, timed TX queued (logical flag) | I, R, Rw or A as before; radio deadline armed | `transmit` with `tx_at_us` beyond the stage lead | Launch stage: go to C or T, or end `missed`; both resume an idle RX policy that Sleep suspended. Sleep, Disable, Deinit: end `aborted`. Fault: end `failed` with no retry, as esp-ieee802154.md C3 and `record_fault` end an admitted TX; Q holds no counter yet, so none is returned. A shared-reset park keeps Q (proposal 12) | Resolve; FG for explicit stops |
| Rw, R with an open window | RX on the window channel | The continuation, where it would otherwise choose I: the radio deadline at window start, the end of the operations a due window yielded to, or the rearm after a window frame, its ACK or an entropy arm. While Q is set, only the window that was open when Q was queued (proposal 7) | Window end (an SFD before it owns the frame to END and its ACK); the launch stage of Q; or any operation the window yields to (TX, scan, CCA, the entropy arm, a live receive request, idle RX, the post-poll response window), after which the window stays due and resumes for what remains | Resolve |
| A, enhanced | Resolve builds the ACK, seals or configures the engine, signals done; MAC sends | Eligible version-2 RX_DONE | ACK done, withheld, engine refusal (reason 19), or the base ACK failures | Resolve |
| C, T, timed | TIMER0 overflow starts CCA→TX or TX through the MAC route | Launch stage of Q | As untimed; busy CCA is `channel_access_failure`. An end before TX SFD evidence stops TIMER0 and disables the route before any other retirement, and every end after the TIMER0 start write except a busy CCA spends the counter (proposal 6, "Ending a timed launch"). The continuation after the terminal starts idle RX under a true policy that is not suspended, else opens a still-due window | Resolve |
| M, entropy arm | ED on the current channel, result discarded; the foreground reads the RNG during it, and a word counts only if its per-read check passes (proposal 10) | `entropy_fill` where table 4 admits it (from D with the RF lease taken for it) | ED_DONE, ED_ABORT, ED_COEX_REJECT, driver STOP, or fault. Keep checked words and use proposal 10's outcome table. After a fault reapply the D cell | FG admits, reads and checks; Resolve services the terminal |
| W, version 2 | As base | As base | As base; match against the version-2 rules | Resolve |

### 2. Ownership

| Field or resource | Written by | Read by | Guard |
| --- | --- | --- | --- |
| Key slots, counters | `set_mac_keys`, `raise_frame_counter`; Resolve takes counters and returns them under proposal 3's rule (a timed launch's only before its TIMER0 start write, or on a busy CCA; proposal 6) | Resolve at ACK build and launch command | mask; a trio is replaced whole |
| CSL period, peer, sample time | setters | Resolve | mask |
| MAC state at successful Deinit | Resolve wipes key material and clears counters, seal history, CSL and probing after producer retirement and confirmed isolation, including zero write and read-back of all four MAC key registers. When that read-back or the `tx_security_en` clear fails, Deinit still writes the zeros and wipes the RAM keys, then faults with `producer_revocation` and returns HardwareFault | next Init | mask |
| Probing table | `set_ack_probing` | Resolve at ACK build, using the received frame's calibrated RSSI and the chip's advertised sensitivity | mask |
| TX seal history, sent header | Resolve at the launch command | `transmit` admission, `poll` | mask; SHA-256 digest computed in FG before the mask |
| MAC security engine registers | Resolve only | MAC on air | mask; read back before the command; every `tx_security_en` clear read back, a failed clear faults |
| AES block | `hal.aes` (FG: OpenThread, BLE SMP); Resolve (levels 1–3 ACK and TX) | same | mask per block; each masked section loads its own key and clears it, in RAM code |
| SHA block | `hal.sha` (FG only) | FG | mask per block, in RAM code; state lives in the caller's context |
| ECC block | `hal.ecc` (FG only) | FG | owner flag; a second caller gets `Busy` and the software path; interrupts stay enabled while it computes |
| TIMER0 | Resolve: backoff, response cutoff, or timed launch | Resolve | one role at a time; table 7 |
| TIMER1 | Resolve: terminal watchdog, STOP | Resolve | base rules; table 7 adds the timed-launch arm point |
| Radio deadline (SYSTIMER comparator, its source on slot 29) | Resolve; Enable maps, teardown unmaps | Resolve | mask; earliest live deadline |
| Windows (current, next) | `receive_at`; Resolve retires | Resolve | mask; absolute µs |
| `tx.receive_after` (field of the admitted TX, in Q of the queued one) | `transmit` at admission; cleared by `sleep`, `disable`, `deinit`, `set_rx_on_when_idle` before they settle, and by a fault; ends with the TX | Resolve at the TX terminal, which then writes the persistent RX channel, the requested idle RX and the idle policy of all three generations | mask |
| SAR ADC entropy source | `hal.rng.sar_entropy`: `Node.init` on (only with RF not held) and off; `entropy_fill` on and off around one draw in D; `hal.rng.hold_rf` off | `entropy_fill` | mask: the on switch shares a masked section with the RF-held check; each word's read shares one with its checks (source on, RF not held, settle time passed); with `rng_sar_entropy`, `hal.adc` refuses the SAR ADC while the source is on |
| RF holds (one per PHY user) | `hal.rng.hold_rf` first in every PHY bring-up function, `hal.rng.release_rf` after the paired close (proposal 10) | `sar_entropy(true)`, the SAR read check | mask: a hold is set in the same masked section that switches the SAR source off, before the user's first regi2c or PHY-blob access, and never gates a clock a PHY or `hal.adc` holds; the port's source check enforces the call sites |
| Entropy arm, its start time | `entropy_fill` admits it and records the start at the ED command; Resolve services its terminal | `entropy_fill`'s per-read check | as `energy_scan` (base); one foreground context, with the association pause permitted to STOP an arm from an interrupt; the check reads the phase, the clock and EVENT_STATUS in the word's masked read section |
| Crypto hooks | build options, once per image | Mbed TLS, the module | comptime |

### 3. Events × phases

"Return" means return the counter under proposal 3's rule. A cell that names a base cell applies it
unchanged.

| Event | D | I | R | Rw | Q | B | A | C | T | W | M | K |
| --- | --- | --- | --- | --- | --- | --- | --- | --- | --- | --- | --- | --- |
| Radio deadline, far stage | stale: teardown disarmed it; clear the latch | impossible without Q | impossible without Q | impossible without Q | launch stage (proposal 6): retire the I, R or Rw owner (quiet RX: STOP; owned frame: a complete one is delivered unACKed, an incomplete one is `rx_error.aborted`; an open window stays due and, unless the policy calls for idle RX, resumes for what remains after the TX); resume a suspended idle RX policy; then the timed-launch call: armed (C or T); refused in steps 1–2, `missed` and return; or stopped by the skew check, `missed` with the counter spent, unless it settles as a busy CCA (proposal 6) | impossible: `transmit` is Busy in B and untimed `transmit` is Busy in Q | with Q: finish the ACK first; if its terminal comes after the launch tick minus the stage lead, `missed` and nothing taken, and a suspended idle RX policy resumes | impossible (as B) | impossible (as B) | impossible (as B) | `energy_scan` and `cca` are Busy in Q; an entropy arm admitted in Q (table 4) ends first, and if its terminal comes after the launch tick minus the stage lead, as A | impossible: K follows a C/T break, never coexists with Q |
| Radio deadline, window start | stale: Disable cancels windows; clear the latch | open RX on the window channel: Rw | record as due; R keeps its channel and intent (idle RX, explicit request, response window or owned frame win); the continuation opens the window when R's intent ends, if it is still due | successor's start, less the open lead: the successor takes over (proposal 7, "Handover"); on the same channel the arm is kept, otherwise retune: the retune retires the quiet arm first, so a successor on another channel opens up to about 80 µs (the owner retirement of table 5's stage work) later than it would without an owner; a window frame that owns the radio finishes to END and ACK first | record as due: with no open Rw it becomes the current window but stays closed until the timed TX ends; a successor of an open Rw stays recorded as the next while the open Rw keeps its own end, and becomes current, still closed, at that end | record as due; the continuation after the operation opens it if still due | record as due, as B | record as due, as B | record as due, as B | record as due, as B | record as due, as B | record as due; the continuation after K opens it if still due |
| Radio deadline, window end | stale; clear | drop the record | drop the record (the window yielded throughout) | close unless an SFD latched by the close's guard sample owns the frame (then END and ACK first, or its rejection), even one after the window end (proposal 7); the continuation then serves the next due window or I | as the underlying I, R or Rw; a due successor stays closed while Q is set | drop the record | drop the record; an owned window frame's ACK finishes under the base A rules | drop the record | drop the record | drop the record | drop the record | drop the record |
| RX_DONE, version 2, ACK wanted | base (stale) | base (stale) | build, seal, check `E` against the budget, notify or withhold | as R | as R if the longest ACK ends before the launch tick minus the stage lead; else deliver unACKed. A legacy ACK, which the hardware sends with no build, is never cut: it still goes through A, and the far-stage A cell applies | as R | base (fault on the retiring arm) | base (stale) | base (stale) | match as enhanced ACK | base (stale) | base K rule |
| TIMER0 overflow | base | base | base (response cutoff role) | base R cell | base cell of the underlying phase; the launch role is not armed before the launch stage | base (backoff role) | base | timed: MAC has started CCA→TX; await SFD as untimed (a skew-stopped launch's overflow was acknowledged by the timed-launch call and never reaches this row). Untimed: base | timed: MAC has started TX; await SFD as untimed (as C for a skew-stopped launch). Untimed: base | base | base | base K rule |
| Busy CCA | base (stale) | base (stale) | base (stale) | base R cell | impossible (no CCA before launch) | base | base | timed: return, `channel_access_failure`, no backoff. Untimed: return, then base | impossible | base | base | base K rule |
| TX terminal with `receive_after` (proposal 15) | impossible: a fault clears the flag before D | impossible without Q | impossible without Q | impossible without Q | `missed`: apply; keep a quiet ordinary arm on the TX channel, retire any other quiet arm and start idle RX, after the RX break hold if one runs or is owed; an owned frame and its ACK finish first. `failed` before the launch command: the owner is already retired; apply. `aborted`: no | `channel_access_failure` on an exhausted backoff: a frame that owns the arm and its ACK finish first; then apply. If a live reason 7 break ends that frame, apply, then the RX break hold, then idle RX. `aborted`: no | with Q: the ACK finishes; the late TX ends `missed`; apply, then idle RX. With an exhausted backoff: `channel_access_failure` after the ACK; apply, then idle RX. A reason 7 break in A starts no hold. `aborted`: no | busy CCA with no budget left, `failed`, or `missed` (skew stop, or a park without evidence): apply; idle RX after the producer is quiet. `aborted`: no | `sent`, `failed`, or `missed` as in C: apply; idle RX after the producer is quiet. `aborted`: no | `acked`: apply; no response window opens. `no_ack` after the last retry, or because a Close ended the wait: apply if the flag is still set. `aborted`, a Close or park while a settled no-ACK waits to retry: no | with Q: the entropy arm ends first; the late TX ends `missed`; apply. `aborted`: no | impossible: the break's terminal was published, and the flag applied, when K began; idle RX starts when K ends |
| TX_ABORT 19, `TX_SECURITY_ERROR` | stale | stale | stale | stale | stale | stale | stale | `failed`, no retry; counter spent and reported, never returned; reason kept | as C | fault: the engine has no work after TX_DONE | stale | fault: base K rule for a foreign reason |
| RX_ABORT 19, `ENHACK_SECURITY_ERROR` | stale | stale | co-latched with a completed ACK-eligible v2 RX_DONE: as A; otherwise fault | as R | as the underlying phase | as R | ACK not sent: deliver with `ack_sent` false, any counter already taken reported spent; engine off after retirement; no fault | base RX_ABORT fault | base RX_ABORT fault | base RX_ABORT fault | base RX_ABORT fault | fault |
| Engine or DMA read-back mismatch | impossible (engine programmed only at a launch command or ACK build) | impossible | impossible | impossible | launch stage: `failed` before any command; return | impossible | withhold the ACK; deliver with `ack_sent` false; counter reported | untimed launch command: `failed`; return | as C | impossible | impossible | impossible |
| AES block `Timeout` in Resolve's levels 1–3 seal (`ack_aes.zig`) | impossible (Resolve seals only at an ACK build or launch command) | impossible | impossible | impossible | launch stage: `failed` before any command; return | impossible | withhold the ACK; deliver with `ack_sent` false; counter reported | untimed launch command: `failed` before any command; return | as C | impossible | impossible | impossible |
| ED_DONE, or RX_ABORT (reason ED_ABORT or ED_COEX_REJECT), of the entropy arm | impossible (the arm runs in M) | impossible | impossible | impossible | impossible | impossible | impossible | impossible | impossible | impossible | keep the checked words and use proposal 10's outcome table. Driver STOP ends the arm without charge. A fault re-applies the D cell | impossible (K follows a TX break, never an ED; an ED refusal ends M as Aborted) |
| TX_ABORT 18, coex break (C6) | coex | coex | coex | coex R cell | coex cell of the underlying phase | coex | coex | timed or untimed: coex Break TX and K; a timed one is never `missed` (proposal 12), its counter spent and reported | as C | coex | coex | coex |
| Fault at any site (C1 on `now1` or `now2` included) | base (Disable has already cancelled windows) | base; cancels both windows | base; cancels both windows | base R cell; cancels both windows | ends the queued TX `failed`, no counter taken; then the underlying phase's cell in this row | base; cancels both windows | base; cancels both windows | timed, C1 on `now1` inside the timed-launch call: the call disables the route and refuses; `failed`, counter returned (a refusal before the command, C3). Timed, after the TIMER0 start write and before TX SFD evidence: `record_fault` queues the TIMER0 stop and the route disable before its isolate, with no overflow latch read; `failed`, no retry, counter spent (C3). Untimed: base. Either way cancels both windows | as C | base; cancels both windows | base; cancels both windows | base K rule; cancels both windows |
| Shared-reset park (C6) | coex | coex | coex R cell; proposal 12 | coex R cell; the window stays due (proposal 12) | Q kept; a far stage due in the park runs after restore (proposal 12) | coex | coex | timed, before TX SFD evidence: TIMER0 stopped and the route disabled, then retired as untimed; `missed` without SFD or TX_DONE evidence, counter spent unless settled as a busy CCA (proposal 6). Untimed: coex | as C | coex | coex | coex |
| PTI at an arm (C6) | no writes | RX-AT MIDDLE before a window's RX_START | LOW (coex); R is never retuned into Rw, and the continuation that opens a due window after R writes RX-AT MIDDLE before its RX_START | RX-AT MIDDLE kept to the window end, or until an operation the window yields to arms at its own scene | no change until the launch stage, which writes TX-AT MIDDLE before enabling the TIMER0 route | LOW (coex) | ACK MIDDLE (coex) | timed: TX-AT MIDDLE before the route; untimed: MIDDLE (coex) | as C | coex | coex | coex K rule; restore the saved scene |
| Deadline latched at a foreground handoff | stale; clear | Resolve services it before the call's commitment | as I | as I | as I: on a commitment handoff the launch may have happened, and the call then sees C or T; on a Close handoff (sleep, disable, deinit) the deadline is serviced without a launch stage and Q ends `aborted` | as I | as I | as I | as I | as I | as I | after K retires |

### 4. Entry points × phases

| Call | D | I | R | Rw | Q | B | A | C | T | W | M | K |
| --- | --- | --- | --- | --- | --- | --- | --- | --- | --- | --- | --- | --- |
| `Radio.init` | base | base | base | Busy | Busy | base | base | base | base | base | base | base |
| `Radio.deinit`, `disable`; each clears `receive_after` first | base (Disable has already cancelled windows) | base; cancels windows | base; cancels windows | base R cell; cancels both windows | Close ends the queued TX `aborted`, then the underlying phase's cell in this row | base; cancels windows | base; cancels windows | base; cancels windows; a timed C before TX SFD evidence: TIMER0 stopped and the route disabled before the base STOP; `aborted`, counter spent (proposal 6, "Ending a timed launch") | as C | base; cancels windows | base; cancels windows | base; cancels windows |
| `enable` | base | base | base | base R cell | base cell of the underlying phase | base | base | base | base | base | base | base |
| `sleep`; clears `receive_after` first, unless it is the association pause's (proposal 15) | base | base; a window whose start has not been reached is kept, one already recorded as due included | base; kept | base R cell: ends a window whose start is reached, a next one that Q held closed included, and keeps every other; the continuation opens a kept one that is already due again | ends the queued TX `aborted`, then the underlying phase's cell in this row | base; kept | base; kept | base; kept; a timed C before TX SFD evidence: TIMER0 stopped and the route disabled before the base STOP; `aborted`, counter spent | as C | base; kept | base; kept | base; kept |
| `receive` | base | base | base | base R cell: the live request takes precedence, so a quiet window arm retunes to the request's channel (R) and a window frame that owns the radio finishes first; the window stays due and resumes for what remains after the request ends | Busy | base | base | base | base | base | base | base |
| `receive_at` | InvalidState | record | record | record the successor | record; the window stays closed until the timed TX ends | record | record | record | record | record | record | run after masked recovery |
| `transmit`, untimed, with or without `receive_after` | base | base | base | base R cell; the window yields and stays due. With the idle RX policy true, which `receive_after` makes it, the TX ends in idle RX; else the window resumes for what remains | Busy | base | base | base | base | base | base | base |
| `transmit`, timed, with or without `receive_after` | InvalidState | Q, or the launch stage if within the stage lead; a suspended idle RX policy stays suspended in Q | Q; keeps receiving | Q; the open window keeps listening until the launch stage or its own end. After the TX as untimed | Busy | Busy | Q; the ACK finishes first | Busy | Busy | Busy | Busy | run after masked recovery |
| `energy_scan` (up to 65,535,000 µs, proposal 16), `cca` | base | base | base | base R cell; the window yields and resumes for what remains after the measurement | Busy | base | base | base | base | base | base | base |
| `rssi` | base | base | base | base R cell | base cell of the underlying phase | base | base | base | base | base | base | base |
| `entropy_fill` (port; the `.entropy` hook) | SAR read if `Node.init` has switched the source on; else with RF not held and the SAR ADC free, SAR on for this draw; else take the RF lease as Enable does, run the arm, release as Disable does | run the arm, then I | quiet: run the arm, then R resumes; owned frame: wait | as R: quiet: run the arm, then the window resumes for what remains; a window frame that owns the radio: wait | the underlying phase's cell, the arm admitted only if its terminal comes before the launch tick minus the stage lead; else wait for the launch to finish | wait | wait | wait | wait | wait | wait | wait for K to retire |
| observation group, `Radio.ieee802154_radio`, `fault_pending`, `poll`, `set_notify` | base | base | base | base R cell | base cell of the underlying phase | base | base | base | base | base | base | base |
| settings setters except `set_rx_on_when_idle(false)`, of which `set_rx_on_when_idle(true)` clears `receive_after` first, so that idle RX after the TX is on the persistent RX channel; `set_accept_unaddressed` as `set_pan_coordinator` | base | base | base | base R cell; `set_rx_on_when_idle(true)` makes idle RX win, so a quiet window arm retunes to the idle channel (R), and the window resumes for what remains if idle RX is later turned off; while a window frame owns the radio it applies after that frame | the underlying phase's cell in this row, so idle RX also wins over the window that Q keeps open | base | base; an ACK sent from a window arm is not idle RX, so `set_rx_on_when_idle(true)` still applies after it | base | base | base | base | base |
| `set_rx_on_when_idle(false)`; clears `receive_after` first, also with the policy already false | base | base | base | the window stays open to its end | closes idle RX, keeps the queued TX | base | base | base | base | base | base | base |
| source-match calls | base | base | base | base R cell | base cell of the underlying phase | base | base | base | base | base | base | base |
| key, CSL and probing setters, `clock_accuracy`, `tx_at_lateness_us` | run | run | run | run | run; the launch stage uses the slot as it is then | run | run; the ACK in progress keeps its key | run; the attempt in progress keeps its key | as C | as C | run | run after masked recovery |
| `set_alternate_short_address`, `set_deliver_bad_fcs` (null) | Unsupported | Unsupported | Unsupported | Unsupported | Unsupported | Unsupported | Unsupported | Unsupported | Unsupported | Unsupported | Unsupported | Unsupported |
| blocking wrappers | base | base | base | run; the wrapped call's Rw cell applies | run; the wrapped call's Q cell applies, Busy retried to the deadline | base | base | base | base | base | base | base |

Outside the qualified CPU clock and build, which for a coexistence image means nowhere until
GAP-launch has passed in such images and 160 MHz from then on (proposal 6), `receive_at`, `set_csl`,
`set_csl_sample_time`, `tx_at_lateness_us` and a timed `transmit` are `Unsupported` in every phase, and
phases Q and Rw do not exist. `Radio.init` in D reads the clock that decides it. Before `init` the
handle reports no timed operation and refuses them the same way.

In the `entropy_fill` row, "wait" means the foreground polls, sleeping a scheduler tick between polls
(proposal 10; with no running scheduler the poll repeats at once, and in an interrupt the draw gives
up with `EntropyUnavailable`, as the draw-outcome table's Busy row says), until Resolve leaves the
phase, which
each such phase does without foreground work within a bound (B: the CSMA budget; Rw, as R, only a
window frame that owns the radio, to its END and ACK; Q: the stage lead and the TX; the others: the terminal watchdog, table 7), and then
applies the new phase's cell. The draw has one foreground context. The association pause can
STOP its arm from an interrupt, as described in proposal 10. A starved R holds no owned frame,
so it is quiet and runs the arm.

### 5. Timing budget

Values from esp-ieee802154.md table 5 are not repeated. Step 2 advertises the enhanced ACK and TX
security bits with the enhanced opt-in. Step 3 measures GAP-launch and step 4 the other GAP rows, on
both chips; a capability bit whose qualification fails is cleared.

**Margin rule.** It applies to every row below that budgets the driver's own steps:

- *Upper bounds.* The budget is at least 1.1 times the slowest reading of the steps, over every
  qualified chip, clock and image, rounded up to a multiple of 4 µs where no other limit fixes the
  value. The same steps take a few percent more or less from one image to the next, because code
  placement and bus contention change; ten percent is above every such difference seen. Steps that an
  active partner or a cold cache lengthens are read in that condition, not estimated by the factor.
- *Lower bounds.* The fastest reading divided by 1.1 still meets the bound.
- *Allowances and hardware times.* The 64 µs entry allowance is a limit that the image's masks must
  keep, not a reading, so it enters as it is. Airtime, ramps and offsets come from the MAC's
  sequencers, not from the CPU, and enter at their largest value.

A measuring item passes when its reading, times 1.1, is within the budget, not when the bare reading
is. Rejected: a fixed number of microseconds, which is too much for a clock read and too little for
the retirement; the slowest reading alone, which the next image can exceed; twice the reading, which
the retirement and the preparation would turn into hundreds of microseconds of lost listening for
each timed TX.

The host test `every budget keeps the margin over its slowest measured cost` applies the rule to the
cost table that `portable_launch_costs.zig` keeps for each chip.

| Quantity | Value | Source | Used in |
| --- | --- | --- | --- |
| Turnaround | 192 µs | IEEE 802.15.4-2015 aTurnaroundTime | ACK budget, ACK CSL reference |
| SHR, PHR | 160 µs, 32 µs | IEEE 802.15.4-2015 O-QPSK PHY | ACK SFD estimate |
| END to service sample, `E` | 64 µs design allowance, the post-ACK ISR entry allowance (`ack_stop_irq_entry_budget_us`) applied to RX_DONE | esp-ieee802154.md table 5; `bench_sfd_service_latency` qualifies it for masks up to its tested length | ACK budget check |
| ACK budget `B` | `192 µs − setup lead − guard`; provisional setup lead 48 µs and guard 16 µs on both chips, giving `B = 128 µs` | esp-ieee802154.md table 5, "Immediate ACK and Pending"; GAP-enhack qualifies the lead and guard. `E` already includes RX_DONE lag | notify only if `(now − service sample) + E ≤ B` |
| Enhanced ACK build, seal setup, notify | GAP-enhack | measured | must fit `B` |
| MIC-only ACK, AES blocks | GAP-enhack | measured; C6 TRM v1.2 §19.4 | the same budget; over it, levels 1–3 are withheld |
| Foreground masked sections this design adds: `hal.aes.crypt` per OpenThread block (clock, reset, key load, one block), `hal.sha` per block, an entropy read on either path (check, one word, check) | GAP-mask | measured | each must stay within the mask length `bench_sfd_service_latency` qualifies, or that bench is extended to it before `E` is relied on |
| Launch-command work in Resolve: counter, CSL IE, engine setup and read-back, DMA copy and read-back; levels 1–3 CPU MIC over the frame; for a CSL launch, the masked wait for `T` | untimed: the untimed command delay below, up to 286 µs with a second pass. Timed: the stage lead without its service latency, up to 252 µs | the rows below; GAP-launch, GAP-mic | the length of the mask. No receiver is armed from the retirement to the command, so no received frame waits for service and `E` does not depend on this section. `bench_sfd_service_latency` need not cover it. The section delays every other interrupt of the image: a pair image's run shows whether the partner bears it (GAP-launch). `transmit_security` is cleared if a budget is exceeded, after step 3 for GAP-launch and after step 4 for GAP-mic |
| Preparation lead | 64 µs for every frame | margin rule on the longest frame with a CSL IE at every security level. The CPU seal of levels 1–3 is slowest: 44.2 µs (C6 at 80 MHz) and 52.9 µs (H2), with the margin 58.2 µs. The MAC engine's levels take at most 22.4 µs. The rule alone would allow 60 µs; the 4 µs above it cost only that much masked wait or listening time for each launch | proposal 5; stage lead; untimed command delay |
| Untimed command delay | 286 µs from the clock sample that arms the watchdog to the command: 148 for the steps before the first pass's sample, and two passes of 64 + 5 µs, the preparation lead and the command tolerance | margin rule on the steps, 129 µs at most, on the H2, a reading that also has the end of the retirement in it, so an upper bound. They are the event flush, the timer and the MAC configuration, all from RAM and after a retirement (proposal 5, "Watchdog"), so neither a pair image's cache misses nor its break recovery count here | the launch reserve of table 7; the backoff (proposal 5) |
| Qualified CPU clock and build | C6: 80 MHz or more without coexistence; 160 MHz with it, once GAP-launch has passed in coexistence images. H2: 96 MHz. HAL built ReleaseSmall, without the first-fault record. The rows below that are CPU work hold there and nowhere else | the slowest clock of each chip gives the slowest readings; proposal 6 says what a faster C6 has to check | `transmit_timing` and `receive_timing`, and the slots that go with them |
| Launch offset, tick to end of SFD at a receiver's latch | C6: direct 253 µs, CCA→TX 478 µs. H2: direct 256 µs (derived), CCA→TX 482 µs | measured by GAP-launch: the lowest lower end of the interval for the SFD at the peer, on the DUT's RX latch, over all launches, rounded down (C6 253.6 and 479.0 µs less a margin of at most 1 µs; H2 482.8 µs for CCA→TX). H2 direct is that last value less 225.8 µs, the largest measured difference between the modes. The offset lies 2.9 to 3.9 µs below the middle of the command-to-SFD time. It contains the ordinary start delay and the RX latch delay. ESP-IDF subtracts 98 and 256 µs from the same kind of target (`ieee802154_transmit_at`); against this measurement that sends the SFD about 155 µs (direct) and 220 µs (CCA→TX) late | launch tick |
| Command to end of SFD at the antenna | C6: direct 237 µs, CCA→TX 463 µs. H2: direct 242 µs, CCA→TX 467 µs; error ±19 µs | middle of the times read at the TX latch (218, 444; 223, 448 µs) and at the RX latch (256, 481; 260, 485 µs); H2 direct is derived as the offset is; assumes that the antenna lies between them | `tx_csl_reference`, timed and untimed, plus the 32 µs PHR |
| Untimed command tolerance | 5 µs (`tx_command_late_tolerance_us`) | the wait for `T` polls the clock. One read takes 3.0 µs (C6) or 3.4 µs (H2) at the qualified clock, so the first sample after `T` can come later than `T` by that time and the loop's own. With the margin that is 3.8 µs, plus under 1 µs for the whole-microsecond compare. A tolerance below that would refuse undisturbed commands. It is rounded up to a whole microsecond, not to a multiple of 4: the compare works in whole microseconds, and every microsecond of tolerance is an error of the CSL phase in the frame | proposal 5; its error is small against the CSL unit |
| TIMER0 start skew `S` | 9 µs: the largest `now2 − floor(now1)` that the skew check accepts, compared in 1/16 µs ticks | undisturbed launches read at most 6.3 µs (C6) and 7.2 µs (H2), the floor included; with the margin 7.9 µs. The upper limit is the reporting unit (proposal 6). Pair images at 160 MHz read less | the skew check; `tx_at_lateness_us` declares `S` + 1 = 10 µs |
| Launch margin `M` | 8 µs: from TIMER0's start write to the skew path's TIMER0 stop write | the `now2` read, the stop write with its fence, and 1 µs that the prescaler can cut from the count: at most 5.0 µs (C6) and 5.7 µs (H2), with the margin 6.3 µs. It does not depend on `S`: TIMER0 counts the delay from the start write, so a stall before it moves the overflow by the same time | the `now1` check of proposal 6 step 2: a tick less than `M` after `now1` is refused `missed` |
| Start after `now1` | at least 1 µs from the latch behind `now1` to TIMER0's start write | the prescaler's cut (proposal 6 step 4). The time is shortest at the fastest clock: 1.9 µs at 160 MHz, in pair images too, and 1.7 µs with the margin as a lower bound | "never early" (proposal 6, "Faster") |
| Stage work | 180 µs: the far stage's service from its clock sample to `now1`, without the frame's preparation | margin rule on the sum of the slowest reading of each step on either chip, 162.8 µs: interrupt service up to the far stage 45.7, retirement 79.9, MAC configuration 29.9, route 3.9, `now1` 3.4. Retirement is a quiet owner's, with its STOP inside the 40 µs quiet RX commitment and the settlement after it. A pair image at 160 MHz stays below this sum, with the partner active too. A single launch is judged by its own sum: a service that finds a MAC event besides the deadline does the retirement inside its first step, so adding the slowest first step of one launch to the slowest retirement of another counts it twice | stage lead |
| Stage lead | masked service latency 64 + stage work 180 + preparation lead 64 + `M` 8: 316 µs for every frame | service latency: the post-ACK ISR entry allowance (`ack_stop_irq_entry_budget_us`, esp-ieee802154.md table 5), applied to the comparator's level on the same slot 29. The other terms carry their own margin. Proposal 6 lists what the lead does not cover, a pass that retires an RX arm just before the far stage among it. An overrun is never early: the `now1` check ends the TX `missed`, nothing sent, the counter returned. The nRF driver has the same kind of lead, `timed_launch_lead_us`. OpenThread hands a CSL frame over `kCslRequestAhead`, 2 ms, before its target (`csl_tx_scheduler.cpp`), well beyond lead plus offset | far stage; the retired owner stops receiving this long before the tick |
| Window service guard | 164 µs: masked service latency 64 + 100 from the interrupt's entry to RX_START | margin rule on 89.4 µs (C6 at 80 MHz; H2 86.0): the service, the MAC configuration, and the steps between them and up to the RX_START write, which the stage work row does not contain. No owner is retired: a window opens only where the continuation would choose I. GAP-ramp measures the window's first listening time | window start: the radio deadline is set to window start − RX ramp − this guard, the open lead of 310 µs. The window listens at its start if the service keeps the guard; a later service shortens the start of the window, which OpenThread's CSL widening covers (proposal 7). One case has an owner to retire: a successor on another channel than the open window retires that window's quiet arm first and so opens up to about 80 µs later (proposal 7, "Handover"; table 3). The stage lead does not grow with the guard: it has its own terms for the same steps, and a window that falls due while a timed TX is queued stays closed |
| Window close latency | 128 µs: from the window's end to the close's guard sample | masked service latency 64 µs, plus the steps from the interrupt's entry to the guard: at most 57.6 µs (C6) and 53.7 µs (H2), with the margin 63.4 µs. Pair images at 160 MHz need less, their counter folding included | the latest SFD after the end that can still be received (proposal 7) |
| TX terminal to idle RX with `receive_after` | 303 µs after the end of the frame or of its ACK: service latency 64 + terminal service 93 + RX ramp 146. After `no_ack`, 1,617 µs after the end of the frame: service latency 64 to the TX_DONE sample, the peer watchdog's 1,184 from there (the wait of 864 and the base guard of 320), service latency 64, terminal service 159 with the STOP and its settlement in it, RX ramp 146. With the 4,512 µs wait for an enhanced ACK it is 5,265 µs. RX is up sooner if the MAC reports its timeout before the watchdog. After a launch that is refused at once, 555 µs after the call: the stage lead 316, then 93 + 146 | service latency as in the stage lead; the ramp is "Ramp and rearm" (esp-ieee802154.md table 5). The terminal service runs from the interrupt's entry to RX_START. The margin rule applies to the slowest reading at the slowest qualified clock of each chip, on the C6: 84.3 µs for `sent` and 144.2 µs for `no_ack` at the watchdog, of which the RAM writes of proposal 15 are 1.5 µs. The bounds for an ACK and for a refusal use the reading for `sent`; GAP-rxafter has none for them | proposal 15, "When it listens". The stale-arm test also runs in the services behind stage work, window service guard, window close latency and untimed command delay: those rows are read again with it, and keep the margin rule as they stand |
| Longest energy scan | 65,535,000 µs with the opt-in, 65,535 µs without; its watchdog is the RX ramp + the duration in whole symbols + the base guard. 1,048,560 µs with the opt-in if GAP-rxafter shows that a longer scan ends early | OpenThread `radio.h`, `otPlatRadioEnergyScan` (a `uint16_t` of milliseconds); the 24-bit field of 16 µs symbols (esp-ieee802154.md table 5) | proposal 16 |
| RX ramp | 146 µs, provisional | vendor `IEEE802154_RX_RAMPUP_TIME_US` (ESP-IDF v6.1.1 `esp_ieee802154_dev.h`, used by `ieee802154_receive_at` to start the TIMER1 route that early); GAP-ramp | window start |
| SFD and END service error; timed-TX SFD error | a driver timestamp is late by at most `d_rx` + the 64 µs service allowance; a timed SFD at the antenna is early by at most `d_rx`, and late by the launch lateness plus the offset's error of about 4 µs | without any assumption about the latches: a timed SFD is at most 96 µs (direct) and 194 µs (CCA→TX) early, because the SHR, and the CCA before it, follow the overflow. The chained limit is wider only because the ramps around the CCA are not known, but it is the one without an assumption, so 194 µs is what the uncertainty has to cover | CSL uncertainty |
| CSL uncertainty | `uncertainty_10us` is 50 (±500 µs). A later reduction covers the limits of the row above without an assumption and at least the 64 µs allowance for the driver timestamp, so it is never below `ceil((194 + max(s, 64)) / 10) + 1` = 27 (±270 µs), with `s` the largest time from latch to timestamp that GAP-csl measures in µs. The last unit is for the peer's correction and the drift between anchors | a measured maximum of `s` holds for the masks the run had and can only raise the value, never lower it. 50 also covers a masked section longer than the allowance. It is not a claim that the error is that large. The launch lateness is not in it: the adapter adds `tx_at_lateness_us` | `clock_accuracy` |
| CSL unit | 160 µs | IEEE 802.15.4-2015 CSL IE | phase, period |
| Clock accuracy | SYSTIMER runs from the main crystal (C6 TRM v1.2 §13, H2 TRM v1.2 §12); ppm from the module's crystal tolerance | board crystal; ESP-IDF Kconfig `OPENTHREAD_CSL_ACCURACY` default | `clock_accuracy` |
| RNG word spacing | `hal.rng`'s spacing, unchanged: on the C6 one shared stamp spaces every read; on the C6 and the H2 the spacing waits run unmasked, so only the read and its checks share a masked section | `hal/rng.zig`; C6 TRM v1.2 §26.3 (5 MHz with the high-speed ADC, 1 MHz with the SAR ADC), H2 TRM v1.2 §27.3 (2 bits per SAR sampling cycle, typically 66 kHz); ESP-IDF v6.1.1 `esp_hw_support/hw_random.c` reads slower still | `entropy_fill` |
| SAR settle | design constant from the switch-on to the first word that counts, at least one SAR sampling cycle | design choice; C6 TRM v1.2 §26.3, H2 TRM v1.2 §27.3; GAP-rng | the SAR read check |
| Entropy arm length, retry deadline | ED duration ≥ RX ramp + the draw's words at that spacing + guard, so a draw that is not preempted needs one arm; each ED_ABORT or fault without a checked word charges the programmed ED duration, including a fault before admission; a checked word resets the charge; owner waits, driver STOP, scheduling gaps, coexistence refusals and normal ED_DONE add no charge | design choice; GAP-rng | `entropy_fill`; at `retry_us` charged, `EntropyUnavailable` |
| Flash sector erase with masked interrupts | the flash part's datasheet value | flash datasheet; GAP-erase | openthread.md table 5 poll timeout |

`hal.ecc` computes with interrupts enabled (`hal/ecc.zig`), so it adds no masked section.

### 6. Spec rules

The shared code and host tests apply the rules of ieee802154-enhanced.md table 6. For ACK
correlation, ESP keeps #169's rule of a sequence number or a version-2 source address. An ACK to a
request that has a source address is always sent to that address, as OpenThread's
`TxFrame::GenerateEnhAck` does: a peer can require it, and the nRF52840 driver does.

| Source | Rule | Host test |
| --- | --- | --- |
| IEEE 802.15.4-2020 §§7.5.6.4, 7.2.1.1.4 | ESP ACKs an eligible v2 request with a sequence number or a source address | `ESP enhanced ACK correlates by sequence or source address with and without security` |
| OpenThread `mac_frame.cpp`, `TxFrame::GenerateEnhAck` | the ACK's destination is the request's source address, its PAN the request's source PAN or else its destination PAN | `ESP enhanced ACK is addressed to the source of a request with a sequence number` |
| IEEE 802.15.4-2015 §9.3 | The engine (levels 5–7) and the CPU seal (levels 1–3) produce the Annex C vectors | known-answer tests on both paths; GAP-mic on air for every level |
| OpenThread `radio.h`, `mTxDelay`; Thread 1.4 §3.2.6.3.4 (quoted in `csl_tx_scheduler.cpp`) | `tx_at_us` is the end of the SFD; the launch is never early and late by at most `S` + 1 µs, which `tx_at_lateness_us` returns as `timed_launch_skew_us + 1`, a departure from the Thread SHALL that the CSL transmitter start the preamble at T_pa, accepted and covered in the reported CSL uncertainty as a conservative choice ([ieee802154-enhanced.md](ieee802154-enhanced.md) decision 6); the launch offset's error and the RX latch delay in it are reported in `uncertainty_10us`; a launch the skew check finds later than `S` is stopped and ends `missed`, `failed` if its STOP came after the SFD, or `channel_access_failure` on a busy CCA, never `sent` or `acked`; `missed` only when nothing went on air (GAP-rampstop) | launch in the past, less than `M` ahead, on the wrap, just inside the stage lead, and a skew-check failure with the TIMER0 latch clear and set, the latter with and without SFD evidence after the STOP; `tx_at_lateness_us` equal to `timed_launch_skew_us + 1` with the enhanced option and null without it; both timing capabilities false, the four slots null and `tx_at_us` `Unsupported` below the qualified CPU clock, with an unreadable clock source, in another build mode, in an image with the first-fault record, and in a coexistence image, at every clock until GAP-launch has passed there and below 160 MHz after that, and the OpenThread adapter's `init` refusing that radio; the costed executor of the test plan: an undisturbed launch at every sub-microsecond phase is armed on both chips, one just past `S` is stopped, and every armed one is within the declared bound |
| OpenThread `radio.h`, `otPlatRadioReceiveAt` | a frame whose SFD ends before the window ends is received in full, and one shortly after it may be (proposal 7); a successor on another channel can end the open window up to the open lead before its own start, within the 500 µs that `receive_at` allows; a window never delays, refuses or retunes another operation; it yields to TX, scan, CCA, the entropy arm, a live receive request, idle RX and the post-poll response window, and resumes for what remains after them; a window that would open while a timed TX is queued stays closed until that TX ends, and an open one listens until the launch stage | windows against every phase in the reference model, including a window that falls due under each operation it yields to, and a successor falling due while Q is set; a successor on another channel whose start is less, and more, than the open lead after the open window's end |
| `IEEE802154_Radio.zig`, `TxRequest.receive_after`; ieee802154-enhanced.md "No deaf gap" | every terminal except `aborted` and a fault's leaves idle RX on, on the TX channel, before `tx_done` can be polled; `sleep`, `disable` and `set_rx_on_when_idle` before the terminal supersede it, whatever policy was committed | every TX status × idle policy × an explicit request, idle RX or window on another channel × a superseding call before and after the terminal; Q `missed` with each kind of arm, quiet and with an owned frame, a quiet response arm on the TX channel being retired; an exhausted backoff behind an owned frame that a live reason 7 break ends, with the idle policy off: `channel_access_failure`, no RX_START before the hold's compare, then idle RX on the TX channel, and with the flag superseded I and no hold; Q `missed` while a hold runs; a reason 7 break in A before the terminal, with no hold; a pending ACK with the flag and with it superseded; a setter whose handoff settles the terminal keeps the policy true; Sleep in W leaves the policy as it was; a retry applies nothing; a full event queue; park and pause |
| OpenThread `radio.h`, state diagram: Transmit ends in Receive | the adapter makes no `receive` call after a TX | the adapter over the driver's table (proposal 16) |
| OpenThread `radio.h`, `otPlatRadioEnergyScan` | one scan of up to 65,535 ms gives one peak | 1 µs, 65,535 µs, 65,536 µs, 65,535,000 µs admitted with the opt-in and one more refused; without it the limit stays 65,535 µs; the field and the watchdog at the longest; reason 26 at the start and late in a long scan: one Aborted terminal and no ED_DONE. The MAC's side, beyond 65,535 symbols, is GAP-rxafter's |
| IEEE 802.15.4-2015 §9.2.2 (nonce uniqueness) | a returned counter is never sent twice | take, raise, key replacement and return in every order |
| FIPS 180-4 | the streaming SHA-256 equals `std.crypto` for every length around block boundaries, with the hook succeeding and failing | hardware test; host test of the fallback |
| SEC 1, NIST P-256 | the hardware multiply and the replacements give the same points as Mbed TLS software | hardware test with fixed scalars, the least and the greatest scalars, points with a small x, the generator, products of products, and an off-curve point |

### 7. MAC timer roles

| Resource | Role | Phases | Rule |
| --- | --- | --- | --- |
| TIMER0 | backoff slot | B | base |
| TIMER0 | response-window cutoff | R after a Pending ACK | base; dropped at a timed launch stage |
| TIMER0 | timed launch, route to TX_START or ED_TRIG_TX | C, T after Q | stopped and cleared, route enabled with the overflow event enabled in EVENT_EN, then started by the timed-launch call; the route is disabled at SFD evidence, and on every other end TIMER0 is stopped and the route disabled before any other retirement (proposal 6) |
| TIMER1 | terminal watchdog, STOP | every live terminal wait; off in I and quiet R | base "Terminal deadline arming" |
| TIMER1 | terminal watchdog for a timed C or T | from the launch stage | armed by the timed-launch call before TIMER0 starts, from the same clock read and never through `arm_timer` or the `.timer_arm` action, which read the clock again (proposal 6): `(tick − now1)` + the base CCA→TX or direct-TX budget (esp-ieee802154.md, "Terminal deadline arming"). That budget keeps the vendor leads of 98 and 256 µs, which are neither constant of table 5: it counts to the start of the PPDU, not to the end of the SFD |
| TIMER1 | terminal watchdog for an untimed C or T, with the enhanced option | from a clock sample taken directly before the launch, after the previous owner's retirement if there was one, and before configuration, preparation and the wait for `T` (proposal 5, "Watchdog") | base budget plus a *launch reserve* of 286 µs, the untimed command delay of table 5: 5118 µs for CCA→TX, and 98 µs + airtime + `G` + 286 µs for direct TX. The remaining deadline that the TX SFD arms counts from the same sample and contains the reserve too. One value serves both chips, every security level and pair images, since a longer watchdog delays no frame. From the command on, CCA→TX has its whole 4832 µs, as a timed launch has. It uses at most 485 to the SFD at the RX latch and 4096 for the longest frame after it, so about 250 µs are left. A first preparation that runs into a stall of up to that length, and so takes its second pass late, still completes. Direct TX has over 300 µs left. TX_DONE is latched before the expiry, and a service that finds both looks at the terminal evidence first, so its own latency needs no room. The cost: a MAC that never ends its TX is found up to 286 µs later |
| Radio deadline | far stage, window boundaries | Q, windows | earliest live deadline; compared after arming; slot 29 |

Rejected for the untimed watchdog:

- arming TIMER1 again at the command: it adds a clock read and a timer arm between the last check of
  `T` and the command, which the tolerance of 5 µs has no room for, and a second place that owns the
  deadline;
- counting from the first pass's clock sample instead: the base rule arms TIMER1 before the producer's
  setup, and the MAC configuration would then run without a deadline;
- the same reserve without the enhanced option: such an image has neither a CSL wait nor a seal at the
  command, and its budget is unchanged.

Host tests: `an untimed CSL command issued on its second pass ends the longest frame before the
watchdog`, with the costs of both seals and the steps before the first sample, for each chip and both
modes, and `the deadline that an untimed TX SFD arms keeps the launch reserve`. Hardware:
`untimed_watchdog` gives the time left after the longest frame with a second pass charged; the margin
rule counts for it on the steps before the first sample, which that run prints as an item of their own.

## Test plan

| Level | What runs | What it proves |
| --- | --- | --- |
| Host unit | the reference model and matrix extended with Q, Rw, enhanced A and timed C/T: every cell of tables 3, 4 and 7, K in the coexistence matrix, proposal 12's parks-and-pause cells, a frame that owns a window's arm at the window's end with every way that frame can end, with and without a successor, and every end of a timed launch in proposal 6's table, also after a Sleep with the idle RX policy true and false, with a check that the counter is spent on every end after the TIMER0 start write except a busy CCA; the skew check with the overflow latch clear and set; a clock fault on `now1` and on `now2`; `ActionBatch.next` passing the route disable and the comparator's interrupt clear and disarm after a clock fault and dropping the comparator arm; the entropy read check with a word read before the RX ramp, after each latched terminal, after a preemption past the arm, and with the SAR source switched off or RF held between the checks | the tables |
| Host unit | the timed launch on an executor whose time advances. Each step of the call costs its measured cycles in full at the chip's qualified clock: the route, both clock reads and each timer arm, whose fences and read-backs take far longer than their register writes (on the H2, 102 cycles for TIMER1, 121 for TIMER0 and 372 for the `now2` read). A clock read returns the time of its last latch, and the far-stage steps cost table 5's stage work. No step is free and no test sets the span directly. Per chip: an undisturbed call at each of the sixteen clock phases is armed; a stall before the start write, and one after it, is stopped once it passes `S`; a far stage served after the whole latency allowance still finds the tick at least `M` ahead. A second table checks the constants themselves by table 5's margin rule: the summed costs against `S`, `M`, the stage work, the preparation lead against the cost of each seal, the stage lead, the window service guard, the close latency, the open lead against `receive_at_handover_us`, and the watchdog's launch reserve | that the budgets hold for the code's own cost. Free clock reads hid a check that no real launch could pass |
| Host unit | the launch tick and `tx_csl_reference` from their separate constants, for each chip and mode; an untimed CSL command whose clock poll takes one read's time, at each phase, issued on the first pass, for every security level at the shortest and the longest frame; one issued on the second pass with the longest frame, whose TX_DONE comes before the watchdog | the two references stay apart; the watchdog outlasts the wait |
| Host unit | the capabilities and the vtable at each CPU clock the HAL accepts, with a source that cannot be read, in another build mode, in an image with the first-fault record, and in a coexistence image, the last two with and without `esp_ieee802154_launch_bench`, below 160 MHz too; the C6 read-back at 80, 120 and 160 MHz; a timed `transmit` and `receive_at` there; the OpenThread adapter's `init` against that vtable | no timed operation outside the qualified clock and build, or in an image whose budgets are not shown to hold |
| Host unit | proposal 15's rules in the reference model, compared with the reducer over the matrix of table 6's `receive_after` row, on both chips and with K. The model keeps the flag with the TX and has one rule for its application, one for its loss and one for the choice of RX after it. It checks the armed channel and intent after every settlement, not only at `poll`. The model has no RX break hold, so the hold cases of that row are reducer tests, `coex/rx_break_hold_receive_after` | the flag's whole life, and no deaf gap |
| Host unit | the adapter's requirements: declared, translated and behaved (proposal 16) | the driver cannot stop meeting the adapter unnoticed |
| Host unit | the receiver-side rule of GAP-launch on synthetic intervals of every width up to a symbol: a correct launch, at each lateness from 0 to the bound, each offset error from 0 to 3.9 µs and each place of the SFD in its interval, passes; an interval wholly before 0, or wholly past the bound plus 3.9 µs, fails; one wider than a symbol is unmeasured; a mode whose median is shifted out of 0 to the bound fails though each of its launches passes. The launch-command rule the same way, without the offset error: a launch at `S` whose interval crosses the bound passes. An anchor past its bound repeats the batch, up to the limit | no correct launch fails for its interval's width, and a wrong offset fails the mode |
| Host unit | the port's source check: every `register_chipv7_phy` and `phy_wakeup_init` call after a `hold_rf`, every `phy_close_rf` before a `release_rf`, and a fixture function without the hold that it rejects | the RF holds on every PHY path |
| Host unit | the shared key, counter-return, seal-history and probing code under both drivers' tests | one counter rule on both chips |
| Host unit | Annex C vectors through the ESP seal paths; the `ecp.c` replacements with a fake hardware multiply, called through `ecjpake`, `ecdsa` sign and verify, `pk`, and `mbedtls_ecp_gen_key`, and each `hal.ecc` error; the AES and SHA hooks failing | crypto routing and fallback |
| Hardware self-test | SHA-256 and P-256 against `std.crypto`; AES-CCM* against Annex C; the SAR entropy source on and off | the accelerators |
| Hardware self-test | GAP-rng: the RNG in D with no source, with the SAR source, in the entropy arm, in R, and in portable Sleep (phase I), on both chips, and on the C6 with Wi-Fi and with BLE holding RF | which states have a running source (proposal 10) |
| Hardware self-test | GAP-enhack, GAP-launch, GAP-rampstop, GAP-mic, GAP-mask, GAP-csl, GAP-ramp, GAP-filter, GAP-erase, measured against a peer with hardware SFD capture | table 5 |
| Hardware self-test | GAP-rxafter, between the ESP and an nRF52840 peer, on the C6 and the H2 | RX after each terminal, on air and in time; scans above 65,535 symbols, and scans beside Wi-Fi |
| Build | FTD and MTD for C6 and H2; `image_compare.sh` per step | size, opt-in |
| Hardware | the openthread.md list | #50's acceptance |

The hardware run is openthread.md's list with an ESP32-C6 and an ESP32-H2 each as the device under
test, and as peers ESP-IDF v6.1.1 `examples/openthread/ot_cli` built with CSL and link metrics
enabled (its defaults leave `OPENTHREAD_CSL_ENABLE` and `OPENTHREAD_LINK_METRICS` off) and the
nRF52840 node of step 3. #50's acceptance items: join a network the reference formed, ping across,
parent of a sleepy reference child, and child of another vendor's router or border router. On the
C6 the list runs again with Wi-Fi traffic and with BLE advertising, within #159's limits.

## Implementation steps

Each is one PR, after this design's review.

1. **Crypto and platform pieces** (no #169 dependency): `hal.sha` streaming, `hal.ecc`
   constant-latency multiply, `hal.rng.sar_entropy`, `random_u32_checked` and the RF holds on
   every PHY bring-up and close behind `rng_sar_entropy`, with the port's source check (proposal
   10, "Holds and #169", says which PR moves a hold), EUI-64, the module's fallible `.aes` hook,
   `.sar_entropy` hook and image-wide `Crypto` hooks with the `ecp.c` replacements, with their
   host and hardware tests. Gate: `image_compare.sh` requires byte identity for non-radio examples
   apart from the Thread examples and the SHA, ECC and RNG accelerator self-tests. The portable
   radio images that copy the whole HAL tree into a content-addressed DWARF path are excluded.
   The Thread host tests and nRF52840 hardware run are repeated.
   Step 1 rejects H2 portable 802.15.4 with `rng_sar_entropy` and exempts only its PHY file from the source check until step 2.
2. **Shared key slots, secured enhanced ACK and TX security** on #169's driver: the key-slot hoist
   (it changes the nRF52840 images built with `ieee802154_enhanced`: the Thread example and the
   enhanced self-test, whose host tests and hardware runs are repeated), `set_accept_unaddressed`,
   and `enhanced_ack` and `transmit_security` true with `ieee802154_enhanced`. Step 3 measures
   GAP-launch, step 4 GAP-filter and GAP-enhack, and each clears the corresponding capability if
   qualification fails. The entropy arm and `entropy_fill` compile with `rng_sar_entropy` alone, which the host
   tests cover. Step 2 also adds the H2 portable RF hold and release and removes its build guard
   and source-check exemption. The legacy driver is unchanged. Gate: `image_compare.sh` unchanged
   for every other image.
3. **Timed TX and receive windows**: radio deadline, Q, TIMER0 launch route;
   `transmit_timing` and `receive_timing` true at the qualified CPU clock and build, false elsewhere
   (proposal 6); coexistence scenes on the C6. Coexistence images report both false until GAP-launch
   has passed in them at 160 MHz, and the coexistence build probe asserts that. This step's
   bench round runs GAP-launch in them as in the other images. Once every condition that GAP-launch
   lists for them is met, 160 MHz is allowed for them, and the
   probe asserts the capabilities against the build option again. The interface's
   `tx_at_lateness_us`, with the nRF driver, the OpenThread adapter and its tests as
   ieee802154-enhanced.md's consumer table lists; it changes the nRF52840 images built with
   `ieee802154_enhanced`, whose host tests and hardware runs are repeated. Gate: `image_compare.sh`
   unchanged for every image without an 802.15.4 driver.
4. **RX after a transmission, the adapter's requirements, examples and hardware run**: proposals 15
   and 16 come first, since `Node.init` refuses the radio without them; then the examples and the
   hardware run, GAP-rng and GAP-rxafter among them, and the flash threshold option if David accepts
   it. Gate for proposals 15 and 16: `image_compare.sh` unchanged for every image without the
   opt-in, the one that links the moved call table included. The clock read-site table of
   esp-ieee802154.md is updated to the lines that move.
5. **Retire the legacy secured-ACK path**, after step 4 has shown secured enhanced ACKs from the
   portable driver on air (GAP-mic): `arm_enhanced_ack` and the `enhanced_ack` branch of the
   legacy event service, its option, and the secured-ACK cases of `selftest_ieee802154_sec`. The
   images that change are every image that installs the legacy driver's interrupt handler, since
   the branch is reached by a run-time condition and every such image links it: the legacy
   802.15.4 self-tests, `ieee802154_bench`, the `bench_*` examples and the coexistence examples on
   the legacy driver; the PR lists them from a search for the handler. Gate: `image_compare.sh`
   shows exactly that list changed and every other image unchanged; the legacy driver's host tests
   pass; each changed image builds and its hardware self-test or bench run is repeated.

## Prior art

Versions read: ESP-IDF v6.1.1, OpenThread v2026.12.0, Mbed TLS 3.6.8, ESPHome 2026.11.3.

- **ESP-IDF `components/openthread/src/port/esp_openthread_radio.c`** (Apache-2.0): the same
  hardware's Thread radio. Reused: enhanced-ACK generation in the RX_DONE interrupt, the MAC security
  engine, the TX-at and RX-at priority scenes, the timed-launch route with the route set before the
  timer. Differs: one counter for all keys (our decision 2 rejects it), counter set at submission,
  CSL IE rewritten at the SFD interrupt, TIMER1 for receive windows, a passed launch time sent late,
  the engine used for every level.
- **ESP-IDF `components/ieee802154/driver/esp_ieee802154_dev.c`, `esp_ieee802154_timer.c`,
  `esp_ieee802154_util.c`, `esp_ieee802154_sec.c`**: the launch and window routes, the ramp leads
  (cited as provisional in esp-ieee802154.md), the engine programming order and the security abort.
- **ESP-IDF `components/mbedtls/port/`**: `ecc/esp_ecc.c` (constant-time mode where the chip has
  it), `include/mbedtls/esp_config.h` (hardware ECC, SHA and AES on these chips). Differs: it
  patches Espressif's Mbed TLS fork; we keep upstream 3.6 and replace at link time.
- **ESP-IDF `bootloader_random.h`, `random.rst`**: the entropy source contract proposal 10 follows.
  Differs: ESP-IDF counts an enabled RF subsystem as a running source; proposal 10 draws only in
  the SAR state or the entropy arm until GAP-rng says more.
- **ESPHome 2026.11.3 `components/openthread`** (C++ under MIT): ESP-IDF's port in a task with a
  lock; enables Wi-Fi and 802.15.4 coexistence on the C6. Confirms the C6 Wi-Fi case is wanted.
- **In this tree**: the legacy ESP driver's `arm_enhanced_ack`, `transmit_once` and
  `header.seal_software` (secured ACK and TX, engine for levels 5–7 and software below; the
  secured-ACK path is retired in step 5);
  `port/nordic/nrf5x/src/hal/radio/ieee802154_enhanced.zig` (key slots, seal history, probing, to
  be shared); `drivers/src/ieee802154/ack.zig` and `ccm.zig` (ACK build, CSL phase,
  nonce); the portable driver on main and #169's coexistence adapter; `hal/nvs.zig` (considered
  for settings, proposal 11); `examples/nordic/nrf5x/src/openthread_cli.zig` (the node wiring this
  example copies); `port/nordic/nrf5x/src/hal/radio/ieee802154.zig:finish_tx` (`receive_after`: one
  application at the terminal, reused. Differs: the ESP policy lives in three settings generations, and
  the association pause owns a Sleep); `hal/radio/ble/smp_hardware.zig` (another user of the AES and ECC blocks).

## Shared patterns

- [ESP32-C6/H2 IEEE 802.15.4 radio](esp-ieee802154.md): the phases, Resolve and timer rules this extends.
- [IEEE 802.15.4 enhanced MAC](ieee802154-enhanced.md): the contracts and invariants.
- [Thread over OpenThread](openthread.md): the platform layer and its tables.
- [ESP radio stack and coexistence](esp-radio.md): the C6 coexistence owner.
- [Key-value flash store](kv-store.md): settings.

## Open questions

David's decisions:

- **C6 ECC timing.** The C6 ECC block has no constant-latency mode, so a secret scalar (EC-JPAKE,
  ECDSA signing) on it leaks timing. Use it anyway, as ESP-IDF does, or send secret scalars on the
  C6 to software and use the hardware only for public ones? Recommendation: hardware, as ESP-IDF,
  since commissioning is rare and over the air; this is a security trade-off, not a lookup.
- **Flash transaction threshold.** Let slot 29 and every other interrupt at its priority run during
  flash erase (proposal 11, with the RAM placement and opt-in it lists), or keep masking and accept
  missed polls during settings writes? Recommendation: the threshold.
- **Another vendor's router.** Which non-OpenThread or commercial Thread router or border router
  is the reference for the "child of another vendor's router" item?
- **H2 with BLE.** Thread beside BLE on the H2 (Matter commissioning) needs the portable driver to
  combine with `with_ble`, which neither main nor #169 does. A separate issue?

Capability qualification, and GAP-rng before the example ships. Each GAP is a hardware self-test.
Step 3 runs GAP-launch, GAP-rampstop and GAP-ramp, and the timestamp part of GAP-csl; step 4 runs the
others:

- GAP-enhack: build, seal and notify time against `B`; the MAC's behavior on a late notify.
- GAP-launch: the launch offset and the command-to-SFD time, the start skew `S`, the launch margin
  `M` and the terms of the stage lead have measured values at the qualified clocks (table 5), and so
  have the preparation at every security level that the driver sends (level 4, encryption without
  authentication, is refused by `transmit`), the window and close steps, and the start after `now1`
  at 160 MHz. Left to measure:
  - the budgets as they stand in table 5, by the margin rule, in every image, with the CPU seal inside
    the preparation lead: no timed or untimed launch of the longest frame is missed at any level, on
    each chip at its slowest qualified clock;
  - an owned frame's STOP in R or Rw, which the lead does not cover;
  - the H2 offset for direct TX, which is derived;
  - the pair images (coexistence), at 160 MHz. Coexistence adds these steps, which the measuring
    images include:

    | Budget | What a pair image adds |
    | --- | --- |
    | Stage work | `set_pti` before the route is enabled, with the blob's scene call and the proof of its registers; the read-back of the MAC configuration (`verify_rx`); folding the coexistence counters into the event snapshots; `recover_coex_break` in the retirement, which returns at once unless a break is due |
    | Window close latency | the counter folding in the service and in the guard sample |
    | Window service guard | the counter folding in the service; `verify_rx`; `set_pti` with its proof and the lifecycle clock read of `restore_in_time`, both before RX_START |
    | Skew `S`, margin `M`, the overflow and the untimed command tolerance | the clock read runs the same latch code with the pair image's placement |
    | Launch reserve of the untimed watchdog | the steps of the window service guard, which run before the command here too |

    They report `transmit_timing` and `receive_timing` false (proposal 6, "Coexistence") until all of
    these have been shown with BLE and with Wi-Fi, the partner active:

    1. every item of table 5 keeps the margin rule with the constants as they stand;
    2. each launch that does not end `sent` is explained. The self-test prints the MAC's abort reason
       and the driver's coexistence loss counts for each launch. A launch ended by a coexistence
       break (TX_ABORT 18) or by a busy CCA is an arbitration loss and is counted apart. Any other
       loss fails the run;
    3. the receiver-side rule below has its nine launches in ten measured. A peer frame that the
       arbiter took from the ESP is repeated like a wide anchor;
    4. each window opens and closes within its budgets, and one that has no reading is explained by a
       recorded coexistence loss;
    5. `selftest_ieee802154_timed` passes as a pair image on two boards, beside a BLE connection with
       traffic and beside a Wi-Fi station with traffic, not only a scan, and the partner keeps its
       connection through launches of levels 1–3, whose masked section does the most CPU work.

    The share of launches that arbitration takes is reported, not judged: the interface promises a
    launch time, not airtime, and #159's limits cover what a partner may take.

  How the measuring image reads them: the preparation is read at every security level against the
  one lead. `stage_work` is the largest sum within one launch, counted from the deadline or from the
  interrupt's entry, whichever is later, because a service that began before the deadline did part of
  its work early.

  The offsets hold for the code that was measured. A change between the `now1` read and TIMER0's
  start moves them, so the self-test's receiver-side check is repeated after one, and on the pair
  images.
- GAP-rampstop: a STOP issued after a timed launch's TIMER0 overflow, inside the TX ramp and
  inside the CCA→TX ramp, puts nothing on air, on both chips, observed by a peer with hardware
  SFD capture. Until it passes, proposal 6's skew-stop branch and the `missed` and `aborted`
  results that rest on a STOP in the ramp are provisional.

  `selftest_ieee802154_timed` runs GAP-launch, GAP-rampstop and GAP-ramp, and the Q and window
  results of tables 3 and 4, against `selftest_ieee802154_timed_peer` on an nRF52840. The peer
  captures SFDs in hardware. Its own frames before and after each launch, bracketed by the ESP in
  a masked loop, map that capture to the ESP clock without offset or drift. An image root that
  declares `esp_ieee802154_launch_bench` gets a record of each launch, with TIMER0 counts read
  after the skew check, and can hold a launch past its overflow, so that the driver's own skew
  check issues the STOP. The record gives the stage lead's terms as one sum, not one by one.

  The bench code waits on the clock with interrupts masked, so each wait has two ends. One is the
  clock. The other is a CPU cycle count of the same length at 160 MHz, the fastest clock, so it is
  never shorter than the wait at a slower one; it needs no clock and always ends the wait. A failed
  clock read is an absent value and never enters an arithmetic compare:

  - `bracket_sfd_ticks` returns no bracket as soon as a read fails, the first one included, and when
    either end is reached. The caller counts that launch as unmeasured.
  - `hold_launch` ends its hold as soon as a read fails or when either end is reached. The launch goes
    on to the driver's skew check, whose own clock read then finds the stopped clock and faults, as it
    does without a hold. The record says that the hold was cut short, and the case has no verdict.

  Rejected: the largest tick value as the mark of a failed read, which as a first sample makes the
  elapsed time zero for ever and as the base of an end puts that end out of reach; the clock's own
  timeout alone, which ends one read and not the loop around it. Host tests: `an SFD bracket ends when
  the clock stalls before, at or after its first read` and `a launch hold ends when any one of its
  clock reads fails`. No hardware item provokes a stopped clock.

  Its verdicts follow these rules:

  - *Armed.* A launch without a hold must be armed. A refusal, or a skew stop of an unheld launch, is
    counted per mode, and more than one launch in twenty lost that way fails the run. A complete run
    in which no launch is sent fails; it does not end without a verdict. The exception is a pair
    image in which a coexistence break (TX_ABORT 18) ended at least one launch and every other
    launch ended in a break or a busy CCA: with nothing sent there is nothing to judge, so the run
    has no verdict. It is never a pass. Without a break, a run of busy CCAs alone fails there too.
  - *Launch command.* The overflow's interval less the launch tick passes if it overlaps 0 to
    `tx_at_lateness_us` and fails if it lies wholly outside, held launch or not. A legal launch near
    `S` can have an interval that crosses the bound, so crossing it is no failure. This is the check
    of the declared bound.
  - *Receiver side.* The interval for the peer's capture on the DUT's RX latch, less `tx_at_us`, is
    judged for the SFD:
    - *Each launch* passes if its interval overlaps 0 to `tx_at_lateness_us` + 3.9 µs and fails if
      the interval lies wholly outside. 3.9 µs is the largest error of the offset (table 5: the
      middle of the command-to-SFD time less the offset, largest for H2 direct TX). The offset lies
      below that middle, so the error moves the SFD only to the late side. The interval holds the
      true SFD, so a correct launch passes at any width: each interval is its own tolerance, and no
      width is assumed.
    - *Each mode* passes only if the median of its intervals' middles lies between 0 and
      `tx_at_lateness_us`. This is what catches a wrong offset: a single launch can be off by up to
      its interval's width and still overlap, but an offset error moves every middle the same way.

    Rejected: judging each launch by its middle with a fixed tolerance, which holds only for the
    interval width it was computed from.

    This check needs no latch delay, and it is what a CSL peer sees.
  - *Interval width.* The check is as sharp as its intervals are narrow. A launch's interval is as
    wide as the brackets of its two anchors, weighted, plus 2 µs for the peer's floored stamps.
    - An anchor bracket spans two turns of the loop that polls the latch, each one read of the latch
      and one of the clock. The widest anchor bracket in the runs behind table 5's
      budgets was 5.3 µs (C6) and 6.8 µs (H2). The bound for an anchor is 8 µs, a chosen value above
      both, so an ordinary interval is at most about 10 µs wide.
    - If an anchor's bracket is wider than the bound, the batch of launches that it belongs to is run
      again, at most three times. After that the anchor is used with the width it has. The loop also
      runs once before its first use, so that a cold cache does not widen the first anchor.
    - A repeated batch replaces receiver-side measurements only. A failure in the discarded batch
      still counts: an interval wholly outside its bound, and every launch that was refused or that
      the skew check stopped.
    - The run prints the widest anchor bracket of each mode, apart from the widest bracket of the
      DUT's TX SFD, and the number of repeated batches.
    - An interval wider than one symbol, 16 µs, is unmeasured, not passed. This holds for the overflow
      too.
  - *Contract.* The receiver-side interval and the antenna limits below must lie between
    −uncertainty and `tx_at_lateness_us` + uncertainty, the uncertainty being the declared
    `uncertainty_10us`. The antenna's early limit is 96 µs (direct) or 194 µs (CCA→TX) before
    `tx_at_us` at worst, so a correct driver meets this rule in both modes with the declared value and
    with any value that table 5 allows.
  - *Enough data.* At least nine launches in ten must be measured. Unmeasured launches are counted
    and named by cause, so half of them cannot go missing behind a pass.
  - *Definite results.* A wrong status, a frame delivered twice, a frame in a closed window or an
    ACK the driver should not have sent is final: the case fails and is not repeated. Only what a
    lost frame on air explains is tried again, and a case that runs out of attempts has no verdict.
    The rule applies to every case with an attempt loop: the ACK cases, the queued receive, the
    window handover, Sleep and Disable with windows, a window that ends in a frame for another
    address, after which the receiver must be off, and a timed TX after Sleep, after which it must
    be on.
  - *Lost peer.* A peer that stops answering commands, or whose log cannot be read, says nothing
    about the driver. The case in hand is judged on what it has measured: a definite failure stands,
    and nothing passes. Launches that were not made count as planned and unmeasured, so a loss rate
    or a median of the part that ran decides nothing alone. The run then ends without a verdict, or
    failed if any check failed. Commands count as unanswered only if the driver put one on air: if
    it sent none, the driver has failed, as it has with a hardware fault or a TX without a result. A
    driver that no longer receives looks the same as a lost peer, so such a run never passes.
  - *Silence.* A case that expects no frame needs every trial, each with proof that the peer sent it
    and that the DUT hears the peer on that channel just before and after. One good trial is not
    enough. The last point before a window's start that must be silent lies before the open lead of
    table 5, and the first point past its end lies beyond the window close latency.
  - *Idle channel.* Before anything else a run scans the idle channel's energy and prints its
    minimum, median, maximum and number of different values. On some boots the reading is wrong until
    the next reset. If the median lies above −80 dBm, CCA finds every channel busy; if every scan
    gives the same value, the reading does not follow the channel. Either way the run ends at once
    without a verdict: it says nothing about the driver.
  - *Stacks.* The run paints the main stack when it starts, and a pair image that scans has the RTOS
    paint its scan task's. At the end, the paint left at the far end of each must be at least a
    margin that is larger than any frame that returns on that stack. A panic's frame can be larger, but
    a panic never reaches the check. A function that calls another saves its return address at the top
    of its frame, so a stack that went past its end has also written within the margin. Less paint fails
    the run, also in a measuring image and on an idle channel that cannot be used: the heap lies next to
    these stacks, so nothing that the run measured is safe.

  TIMER0's own run, from start to overflow, is printed without a verdict. Its brackets show that some
  runs are shorter than the programmed delay, as the prescaler explains, but they are too wide to
  bound the cut to 1 µs. The driver promises the overflow's distance from its tick, and the launch
  command check decides that.

  `selftest_ieee802154_timed_measure` repeats that self-test to find where the time goes. Its root
  also declares `esp_ieee802154_launch_probe`, which records the CPU cycles of each step of the
  launch stage and of each quiet close, and lets the image raise the skew limit and the stage lead.
  Every line names the override in force, and no check of this image prints PASS. It compares the
  slowest reading of each quantity above with its limit in table 5 by the margin rule, from launches
  without an override and rounded against the driver. The same measurement runs at 160 MHz in
  `selftest_ieee802154_timed_measure_160`, and in `selftest_ieee802154_timed_measure_ble` and
  `selftest_ieee802154_timed_measure_wifi` as the pair images: before the other protocol starts, with
  it idle, and with it active.

  Radio exchanges show only the difference between the distances of the ESP's TX and RX SFD
  latches from the antenna, never either distance. So for the SFD at the antenna the self-test has
  only two limits: not before the SHR (and the CCA) that follows the TIMER0 overflow, and not after
  the peer's capture mapped through the ESP's RX latch. It checks them against the declared
  uncertainty by the contract rule and prints them. They are too far apart to place the antenna SFD to
  `tx_at_lateness_us`, and nothing requires that: the bound is the launch command's, and OpenThread's
  transmit targets come from the timestamps of received frames, which the receiver-side check covers.
  The absolute time matters to a CSL receiver's phase, to time synchronization and to a caller with
  another clock, and for those the uncertainty covers it.
- GAP-rxafter: a peer transmits as soon as the standard lets it after the DUT's frame, or after its
  ACK. Where the peer first has to send an ACK or a carrier of its own, it transmits as soon as its
  driver can launch again. After an unanswered frame and after a launch that was refused at once it
  transmits when table 5's bound for the case ends, since the standard sets no time there, and a
  receiver that is up a preamble later misses the frame. After an unanswered frame that bound contains
  the whole peer watchdog, whether the MAC reports its timeout before it or not. The idle policy is
  off and the persistent RX channel is another one before each TX, and the
  DUT makes no radio call but `poll` until the peer has finished. The DUT must receive the frame and
  ACK it. The case runs for `sent`, `acked`, `no_ack`, a busy channel (the peer's own carrier) and
  `missed`, timed and untimed. A control without `receive_after` must miss the same frame. A second
  control calls `set_rx_on_when_idle(false)` during the TX and must be silent after it.
  `selftest_ieee802154_timed_rxafter` runs these cases and the scans below against the peer image
  of GAP-launch. The measuring image also reads the terminal's service up to RX_START with the flag
  and with idle RX already on, and table 5's services with the wider stale-arm test.

  For proposal 16 it runs scans of 65,535 symbols and of 2 s, which is above that, on both chips.
  `selftest_ieee802154_timed_scan` runs the longest scan. Each length runs with a single burst from the
  peer early in the scan and with a single burst late in it, and the two shorter ones also with a burst
  past the middle. In a scan of more than 65,535 symbols the later bursts come after 1,048,560 µs, when
  a MAC that truncates the field to 16 bits or stops at their maximum has already ended. The peer's log
  gives the burst's place. The peak must show each burst, and a control scan without a burst must not.
  The driver must serve the scan's end no earlier than the programmed duration after the start, and no
  later than the RX ramp and the interrupt's entry after that. The caller's poll returns later by the
  terminal's own service, which starts RX again.
  A scan that ends early shows that the MAC does not honour more than 16 bits: the driver's limit
  becomes 65,535 symbols (1,048,560 µs), a longer request keeps returning InvalidArgument, and the
  checks run again at that limit. A missing burst does not show that. The self-test therefore reads the
  MAC's level register during the scan, which the driver reads only at its end. If the register follows
  the scan, it tells a burst that the MAC did not measure from one that it measured and did not keep.

  On the C6 with a connected Wi-Fi station and traffic, `selftest_ieee802154_timed_rxafter_wifi`
  repeats scans shorter and longer than the Wi-Fi slot, and logs for each the terminal, the abort reason and the time from the start. A reason 26
  (ED_COEX_REJECT) or 24 (ED_ABORT) later than the start shows that a running scan can be ended. If
  there is none, a burst sent during a Wi-Fi slot shows whether the peak covers that time. A scan that
  ends as `energy_scan_done` without that burst is a limit to document, not a failure of the run.
- GAP-mic: CPU MIC time for levels 1–3 at the launch command, and every security level on air
  against a peer that verifies it.
- GAP-mask: the foreground masked sections this design adds, against the qualified mask length.
- GAP-csl: the driver's SFD timestamp less the latch bracket of the same SFD, for RX and TX, logged
  for every anchor and launch while the application polls the driver. The largest value is `s` in
  table 5's uncertainty rule. It holds for the masks of that run only, so it can show that the 64 µs
  allowance is too small, never that a smaller one is enough. The CSL phase error of untimed TX and
  of ACKs is checked against the declared uncertainty, without the launch lateness that
  `tx_at_lateness_us` declares.
- GAP-filter: destinationless data and command frames from a foreign PAN reach Resolve.
- GAP-erase: radio service during a settings erase, with and without the threshold change.
- GAP-timeshare (C6 with a Wi-Fi station connected): whether a sleepy child's downlink survives
  the quick-poll cadence (about 100 ms, near the 102.4 ms period) through the Wi-Fi slot, and
  whether the arbiter grants RX-at MIDDLE CSL windows inside the slot, at CSL periods that are and
  are not near a multiple of 102.4 ms. If either loses every attempt, the C6 port needs a remedy
  (for example poll or CSL period jitter), decided then.
- GAP-rng: whether the RNG output carries noise with the radio in phase I (portable Sleep), in R,
  in the entropy arm, with the SAR source, and with Wi-Fi or BLE holding RF on the C6, on both
  chips. The test must fail its negative control (D with no source, which the TRMs call
  pseudo-random). The entropy arm and the SAR source must pass it before the ESP Thread example
  ships; a draw in I skips the arm only if phase I passes it too and this design is revised to
  say so.
