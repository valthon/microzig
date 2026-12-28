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

At RX_DONE of an eligible version-2 frame, Resolve builds the ACK by the rules of the shared
`drivers/src/ieee802154/ack.zig` (header, CSL IE, probing IE), takes the counter from the key slot,
and seals it, before it settles anything else (proposal 17):

- Levels 5–7 (encrypt and authenticate, the levels Thread uses for MAC frames): program the MAC
  security engine (`SEC_CTRL`, `SEC_KEY0..3`, `SEC_EXTEND_ADDRESS0..1`), which encrypts and adds the
  MIC as the ACK goes on air. No CPU crypto in the turnaround.
- Levels 1–3 (MIC only): compute the MIC on the AES block under the mask, engine off
  (`ieee802154/ack_aes.zig`, C6 TRM v1.2 §§19.4.2–19.4.3). The in-tree legacy driver seals these
  levels in software because the engine did not produce valid MIC-only frames on the C6
  (`hal/radio/ieee802154/header.zig:seal_software`); neither TRM documents the MAC registers.
- Level 4 (encryption only), unknown or mute key, exhausted counter: deliver unACKed, as the
  `enhanced_ack` contract says.

Then Resolve signals generation done, and the MAC times the ACK. This is how ESP-IDF v6.1.1
(`components/ieee802154/driver/esp_ieee802154_dev.c:isr_handle_rx_done`,
`components/openthread/src/port/esp_openthread_radio.c:ot_radio_enh_ack_generator`) does it. The
shared builder appends Header Termination 2 to ESP ACKs carrying CSL or probing IEs. ESP peer
matching also accepts the implicit end of a header-only ACK at the MIC boundary, as allowed by IEEE
802.15.4-2020 Table 7-6.

The ESP MAC times a version-2 ACK from the generation-done signal (esp-ieee802154.md table 5,
"Immediate ACK and Pending"), so "ACK before crypto" from
[ieee802154-enhanced.md](ieee802154-enhanced.md#invariants) becomes "ACK on time". The MAC has no
RX END capture (table 5, "SFD timestamp"), so the time from END to Resolve's first clock read (the
service sample) cannot be measured on the device. It is bounded instead by a design allowance `E`,
the same 64 µs post-ACK ISR entry allowance (`ack_stop_irq_entry_budget_us`) the portable driver
reserves from a terminal to its service sample. `E` holds only while every masked section in the
image stays within the mask lengths `bench_sfd_service_latency` qualifies (table 5 below). The
launch command's own masked section is outside that condition, because the receiver is off in it
(table 5, "Launch-command work"). The masked section of an entropy read is an exception too: it has no
limit. A receiver can be armed only during a read that rejects its word, and that read is over before
a frame can end (table 5, "Masked section of an entropy read"). `E` runs from END to the service sample, so it already contains the
base budget's RX_DONE lag. It is a bound for the first sample of a masked service only; the END of a
later sample is dated from the previous sample or recorded poll (proposal 17, "The age of the END").
Before the notify, Resolve checks `age ≤ 192 µs − setup lead − guard`, where the age of the first
sample's END is `(now − service sample) + E`: the base
immediate-ACK budget with its RX_DONE lag term replaced by `E`, not subtracted a second time; the
right-hand side is `B`. Past it, the notify is withheld, the frame is
delivered with `ack_sent` false, and a counter already taken is still reported in
`ack_security`. Resolve still verifies STOP for the unnotified producer using the ordinary STOP
budget. The post-ACK STOP bound starts at an on-air ACK terminal. The ACK of a
late notify may or may not reach the air. No manual says what the MAC does with one, and the design
relies on neither answer (GAP-enhack, `late_ack_forced`).

The engine's own refusal is reachable once it is on: RX_ABORT reason 19
(`ENHACK_SECURITY_ERROR`, `ieee802154_common_ll.h`) means the ACK did not go out. The frame is
delivered with `ack_sent` false and the counter reported as spent (table 3). The portable driver
faults on this reason without a matching enhanced ACK obligation. When RX_DONE and reason 19 are
co-latched, the accepted frame settles unACKed, with no notify and no counter taken: the ACK step of
proposal 17 does not run on such a sample.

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
read-write in the C6 SVD). With `ieee802154_enhanced` enabled, TX, CCA→TX and retries prepare the
intended bytes outside DMA. A staging helper copies them, fences and compares every
byte in the DMA buffer, including the length, auxiliary security header, CSL phase and
period, CPU-written MIC and FCS placeholders. A mismatch ends TX as `failed` before the
command, with the counter returned under proposal 3's rule. An enhanced ACK is not staged: it is
built in its DMA buffer, so there is no copy to compare, and only the engine's registers are read
back (proposal 17).

The engine is off whenever a receiver is armed, and Resolve relies on that only where a read shows
it. A TX clears `tx_security_en` before it seals. The ACK step clears nothing: at levels 5–7 it
writes the whole register set and reads it back, and for every other ACK it reads once that the
engine is off; an engine found on withholds the ACK. Every clear of `tx_security_en` is read back:
before a TX is sealed, after a refused TX or withheld ACK, at TX and ACK retirement, when RX retires, at MAC configuration and acquisition, in the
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

- code in flash. `transmit` runs its checks from flash, and without `ieee802154_enhanced` its
  admission too. A cache miss costs a flash read, and other flash users, such as a Wi-Fi scan in a pair
  image, decide how many there are. The launch of a submitted TX therefore starts in a function of its
  own in RAM (`State.start_tx`), which takes the sample first;
- the retirement of the previous owner: its settlement, and in a pair image the recovery of a
  coexistence break.

This holds for each launch that follows a retirement: a submitted TX, the end of a backoff slot and a
retry after the ACK wait. A first backoff counts from the same sample. One launch follows none: if the
MAC ended the ACK wait itself and is already idle, the retry starts in the service that found it so,
and counts from the clock sample of that service. The rest of its settlement is then part of the
steps. That is short and runs from RAM. Rejected: a longer reserve,
sized for a miss on every line, since that time follows from the compiler's layout, the flash mode
and the other users of the flash bus; and RAM for the part of `transmit` ahead of its mask, which has no
time budget. With the opt-in the part under the mask is in RAM for proposal 17's limits ("What `E`
rests on").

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
- *Coexistence.* An enhanced C6 image that shares the radio with Wi-Fi or BLE offers timed
  operations at 160 MHz in ReleaseSmall. It uses the same constants as the standalone images.
  An H2 that shares its radio with BLE reports both timing capabilities false, and so does an image
  that selects Wi-Fi and BLE beside 802.15.4: the budgets have been measured on the C6 beside one
  partner. The launch bench is exempt from both rules, but not from the clock rule.
- *First-fault record.* An image with the driver's first-fault record
  (esp-ieee802154.md, "First-fault record") runs the record's copies in these budgets. On a C6 at
  80 MHz they leave the window service and the close service less than the margin that table 5 asks
  for, so such an image reports both timing capabilities false, with the same
  `esp_ieee802154_launch_bench` exemption. Rejected: larger budgets, which would cost every image
  longer windows for a diagnostic that most do not enable.
- *Outside any of these.* `init` succeeds, `transmit_timing` and `receive_timing` are false, and
  `ieee802154_radio()`, which a caller takes after `init`, returns a vtable whose
  `tx_at_lateness_us`, `tx_at_lead_us`, `receive_at`, `set_csl` and `set_csl_sample_time` are null. A request with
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
| Shared-reset park | park settlement stops TIMER0 and disables the route, then retires the C or T as for an untimed one (proposal 12) | `missed`; with SFD or TX_DONE evidence, settled as an untimed C or T | spent, unless the untimed settlement is a busy CCA, which returns it (proposal 3) |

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
deadline that passes during setup is serviced, not waited for. During an ACK of ours nothing is armed: the
service that finds its terminal does it (proposal 17, "The radio deadline in A").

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

The common contract is [OpenThread §5](openthread.md#5-one-hardware-crypto-provider).
That design replaces the former image `Crypto.sha256_block`/`p256_multiply` interface and the
separate CC310 Node hooks. The common module and Nordic binding implement that provider.
Each ESP OpenThread image (`examples/espressif/esp/src/openthread_cli.zig`,
`bench_openthread_wifi.zig` beside Wi-Fi, and `thread_ble_commissioning.zig` beside Bluetooth LE)
supplies one `openthread_crypto` descriptor, the same in all three, with the module's streaming SHA
adapter over `hal.sha.sha256_block` and explicit `{ sha256 = retry_software, p256 = retry_software }`.
`thread_ble_commissioning.zig` runs the multiplication above its Bluetooth host's task: the
accelerator refuses a task that interrupts another's multiplication, and a refused one fails the
pairing. Its `p256.multiply` is `ecc_provider.multiply` with `run` wrapped to raise the calling
task's priority for the call, every other field the same.
Per-image policy preserves recovery for valid operations; invalid input and RNG failures are
returned as their own errors rather than hidden by a catch-all. Entropy still has no fallback.

**Whole multiplication binding.** The descriptor's `p256.multiply` is `ecc_provider.multiply`,
an adapter that serves `public` requests over `hal.ecc.multiply` (verify-then-multiply) and
`secret` requests over `hal.ecc`'s secret path by the image's secret policy
([ESP ECC blinding](esp-ecc-blinding.md), Secret policy), with `generator = true` because the
accelerator takes the generator like any other point. The `public` mode needs a measured cost
(OpenThread §5, timing table), so the image binds it through the nRF image's qualification-record
rule
(`examples/nordic/nrf5x/src/whole_multiply_binding.zig`, [nRF CC310](nrf-cc310.md), Binding),
reimplemented in `examples/espressif/esp/src/ecc_binding.zig` with an ESP key:

| Image | Binding | Record entry |
| --- | --- | --- |
| `openthread_cli_ftd`, `openthread_cli_mtd`, `bench_openthread_wifi`, `thread_ble_commissioning` | The public entry for the image's chip (C6 or H2) and optimize mode binds `public_max_us`; with no public entry the `public` mode is unbound. The adapter reads the chip revision at run time and declines a `public` request on any revision but the entry's, so software takes it. `secret` service is bound on every key but Debug, with or without a secret entry: `ecc_provider.start()` selects the candidate secret entry of the policy OpenThread runs where its revision and eFuse state are the board's, which gives the secret cost and the record status `qualified`; otherwise the cost is the no-entry cost (`ecc_binding.no_entry_cost`, the test cost, a cost no admission accepts) and the status `no record` | Public: `{ chip, optimize, revision, public_max_us }`: what one run of the KAT image measured under exactly that key, on the chip revision of that run, which its `build_key` line printed, naming the board in a comment. `public_max_us` is the largest hold of a `public` request with its software retry. At most one per key, no zero cost. Secret (`esp_secret_record`): `{ chip, optimize, policy, revision, force_const_time, secret_max_us }`, from one passing secret qualification of that policy ([ESP ECC blinding](esp-ecc-blinding.md#evidence)) on the revision and `EFUSE_ECC_FORCE_CONST_TIME` state its `build_key` line printed. `secret_max_us` is the largest secret `mbedtls_ecp_mul` on that policy's path the qualification measured, alone or as a hold with its software retry; a secret muladd term's hold, whose fault retry is the whole muladd in software, is not measured ([Timing budget](esp-ecc-blinding.md#timing-budget)). At most one per `(chip, optimize, policy)`, no zero cost, none under Debug, none for `none` and none for a C6 `blinded_secure` or `secure_only`. Both checked when `build.zig` runs |
| `openthread_ecc_kat` | Both modes at a cost no admission accepts, whatever the record holds | None |

In a CLI image whose key has no public entry in the record (`esp_whole_multiply_record` in
`examples/espressif/esp/build.zig`), every `public` P-256 operation runs in Mbed TLS software;
`secret` operations run on the accelerator by the policy, at the no-entry cost where the secret
record (`esp_secret_record`, in `examples/espressif/esp/src/ecc_secret_record.zig`) has no entry for the board. The nRF binding and qualification rules stay in the nRF tree: they key on its TRNG
mode and harvest states, which the ESP image does not have, so the ESP tree restates the rule
rather than importing it.

The record holds two ReleaseSmall entries, from runs of the KAT image on an ESP32-H2-Zero
(ESP32-H2 v1.2) and a XIAO ESP32-C6 (ESP32-C6 v0.1), on both of which `public` qualified. An
entry's key names the chip and the revision, not the board, so the CLI and Wi-Fi bench images
of every board with that chip bind it, and the accelerator takes `public` requests on any board whose chip has
that revision: an ESP32-C6 v0.1 on a DevKit as on a XIAO. On any other revision, such as an
ESP32-C6 v0.0 or v0.2 or an earlier ESP32-H2, the adapter declines and software takes every
`public` request. A key holds at most one entry, so a run on another revision can replace an entry but
not join it.

The adapter (`examples/espressif/esp/src/ecc_multiply.zig`, host-tested against a fake engine)
answers each request as follows. The dispatcher has already checked in constant time that the
scalar is in [1, n) and that the point is canonical and on the curve, so the HAL's refusals
can only mean what the table says:

| Request or HAL result | Provider answer | Why |
| --- | --- | --- |
| `secret` request, secret service not bound (Debug, the KAT image's own path) | `unavailable`, the accelerator untouched | Mbed TLS software takes it (Secret scalars and RNG, below) |
| `secret` request, secret service bound | the secret path's outcome with the request's RNG, on every revision: `hal.ecc.multiply_secret` where OpenThread runs the image's policy, `hal.ecc.multiply_blinded` where it runs `blinded` in its place (under `none`, under an explicit `secure_only` or `blinded_secure` on an H2 before 1.2, and before `start`) | [ESP ECC blinding](esp-ecc-blinding.md), Per consumer; an RNG failure is `rng_failed` with its status, never software |
| Product | `done`; the bridge checks it is on the curve | |
| `error.Busy` | `unavailable` | Another caller owns the accelerator; nothing was written |
| `error.Timeout` | `hardware_fault` | Retried in software under `retry_software` |
| `error.InvalidPoint` | `hardware_fault` | The accelerator's verification refused a point the dispatcher accepted. `invalid_input` would reject a valid peer; a fault recomputes it in software. |
| `error.InvalidScalar` | `invalid_input` | Only a caller other than the dispatcher can pass a scalar outside [1, n) |

The image counts each answer of the adapter by mode (`Tally` in `ecc_multiply.zig`), in the
foreground, where the provider and the command line both run. The command line's `crypto` command
prints those counts with the provider's fault and retry counts and the image's binding, so a
bench run reads whether the accelerator served the `public` requests or software took them.

**KAT image.** `openthread_ecc_kat` (XIAO ESP32-C6 and ESP32-H2) runs once after the node's
`init`, inside its scope, and needs no operator input. It prints `SELFTEST ecc_kat` lines up to
a `DONE` line, then repeats the report for a host that opens the port later. It checks the
adapter's answers on the accelerator, then runs known answers through Mbed TLS's entry points
(NIST CAVP KAS ECC CDH and SigVer, RFC 6979 A.2.5, a verification against an off-curve key, and
the Mbed TLS ECP and EC-JPAKE self-tests) at three dispatcher settings: the image's adapter, no
bound mode, and the dispatcher's whole route with every request, `secret` and `public`, sent to
`hal.ecc.multiply_constant_latency`, the call main's former hook made. That setting is not
main's routing, which went through main's own `ecp_alt.c`; on an H2 before revision 1.2 the call
declines and software takes every request. Each case must make exactly the whole requests
`ecc_kat_rules.zig` expects for the chip and revision the run prints: at that setting every
request reaches the provider, and on an H2 before revision 1.2 none completes
(`main_way=declines`), elsewhere every one does. The slowdown's accelerator side, below, follows
the same rule, and its copy of main's multiply-add, which stops at the first term that fails,
attempts there one term of two. The `public` qualification follows the nRF image's: verifications
on the whole route, the dispatcher's software route and the reference copy, each call counted
and then timed on the same inputs. Each round then times one whole-route verification whose
second accelerator call, the last a verification makes, reports a fault after the accelerator
ran it, so that the dispatcher recomputes the request in software; the provider must count one
fault and one retry. The whole route qualifies when its largest timed call is below the smallest
of each other route, and the run prints the `public_max_us` an entry would carry, with the chip
revision: the larger of the largest counted `run` interval and the largest of those faulted
verifications, plus one microsecond. The verification encloses the multiply-add's hold with its
retry, so the figure bounds it from above. The image also times the secret operations
OpenThread makes (key generation, ECDH and EC-JPAKE multiplication, ECDSA signing, EC-JPAKE's
proof check) in software against main's accelerator routing, as the slowdown's copy of main's
`ecp_alt.c` made them, for the cost of keeping them in software. Last, it checks SHA-256 on the
accelerator through Mbed TLS (`sha_kat.zig`): every message length up to two blocks and one
byte, in one update and in three, with the blocks each must run; a context cloned part way with
both copies continued in turn; RFC 4231 HMAC-SHA-256 cases 1 to 7 and RFC 5869 HKDF-SHA-256
A.1 to A.3; and, for each block of four messages, a fault reported on that block, after which
the call must finish in software with the same digest, one fault and one retry counted. Each
repeat of the report is a `SELFTEST ecc_kat REPORT bytes=<n> crc32=<hex>` line and then the
whole report, written in one piece once the buffer is empty, so a host keeps the first copy
whose length and CRC-32 match and discards one it joined part way. The image ran ReleaseSmall on an
ESP32-H2-Zero (ESP32-H2 v1.2) and a XIAO ESP32-C6 (ESP32-C6 v0.1): on both every check passed,
`public` qualified and `secret` did not (no blinding), and the record's entries come from those
runs.

| Operation | Entry and provider capability | Hardware and document | Recovery |
| --- | --- | --- | --- |
| AES-128 block | Existing `otPlatCryptoAes*`, per-node `.aes` over `hal.aes.crypt` | AES, C6/H2 TRM v1.2 ch.19 | Existing software AES after a foreground hook error; radio Resolve retains its separate budget and failure rules. |
| SHA-256 | Full `MBEDTLS_SHA256_ALT` context → common streaming adapter → `hal.sha` block function | State restored/read back per block, C6/H2 TRM v1.2 §23.4.2.1, interleaved hashing | Retain pre-call checkpoint; retry the same update bytes or finish padding in software after cleanup, with no partial state committed. |
| HMAC-SHA-256, HKDF, DRBG, DTLS | Existing Mbed TLS composition over the same SHA context | HMAC eFuse-only keys, both TRMs ch.21 functional description, cannot key general Thread/DTLS HMAC | SHA policy applies; no second OpenThread hash/HMAC route. |
| P-256 multiply | Common `ecp_mul`/restartable dispatcher → `public` requests to the whole capability where the record binds one, otherwise Mbed TLS software; `secret` requests to the secret path by the policy on every key but Debug | ECC scalar operation in verify-then-multiply mode, C6/H2 TRM v1.2 §20.4.2; the secret path's engine calls ([ESP ECC blinding](esp-ecc-blinding.md)) | Valid accepted hardware faults retry in private hardware-free Mbed TLS, after cleanup. A `public` mode no record entry binds, or a chip revision other than the entry's, chooses software before acceptance; `hal.ecc.multiply` itself serves every revision. A `secret` request without a record entry for the board is served at the no-entry cost, not sent to software. |
| P-256 muladd | Common dispatcher, two eligible multiplies and one software add; otherwise upstream composition | C6 has no standalone add (§20.4.2); H2 has it (§20.4.2.5), but this adapter does not require it | Retry the complete request from original inputs; preserve zero/±1 shortcuts and legal infinity results. |
| Random | Existing `otPlatEntropyGet` → proposal 10 | RNG, C6 TRM v1.2 ch.26, H2 ch.27 | No source means `fatal`. |

`MBEDTLS_SHA256_PROCESS_ALT` disappears from module configuration. The block operation remains
inside the streaming adapter, with RAM count/tail/chaining state and clone support. This permits
RP2350's non-restorable engine to use the same public interface. ESP's mask per block and
bounded HAL polls remain; no peripheral lease is retained in ESP hash contexts between calls.

Mbed TLS 3.6.8 has no upstream `MBEDTLS_ECP_MUL_ALT`; ESP-IDF's macro belongs to its fork. Keep
the existing `ecp.c` force-include/rename integration under the one dispatcher, with binding tests
for `ecjpake`, `ecdsa`, `pk`, key generation and public derivation inside `ecp.c`. Internal point
ALT exports for CC310 coexist with whole dispatch in the same build. A fully namespaced private
software ECP copy, with internal ALT disabled, ensures software retry cannot re-enter hardware.
The common configuration keeps restartable ECP disabled; a non-null restart context is rejected,
not silently converted into a blocking hardware call. No per-node SHA/P-256 fields remain.

**Secret scalars and RNG.** The former whole hook discarded Mbed TLS's RNG and sent secret C6
scalars to a variable-latency engine. The unified contract requires constant-time secret service
and blinding using the passed RNG, or, under OpenThread §5's amendment, an engine whose vendor
documents constant latency. The ESP whole capability serves secret key generation, ECDSA signing
and EC-JPAKE multiplication on `hal.ecc`'s secret path by the policy OpenThread runs: `blinded`
(the passed RNG blinds the scalar), `blinded_secure`, or `secure_only` (the H2's documented
security mode, the engine given the key), never `none`, under which OpenThread runs `blinded`
([ESP ECC blinding](esp-ecc-blinding.md), Secret policy and Per consumer). Its start line says
which value runs, on which chip revision, and whether that triple has a record entry
(`qualified`) or not (`no record`). ECDSA verify's public linear combination reaches a bound
capability through the explicitly public verification entry (a force-include binding on
`ecdsa.c`'s verification muladd call, tested separately from EC-JPAKE and signing). Generic ECP
calls default to secret classification; a null RNG is never evidence of public data. This
intentionally changes acceleration eligibility while retaining software results and explicit
retry for accepted hardware faults.

H2 revision ≥1.2 offers `ECC_MULT_SECURITY_MODE` (H2 TRM v1.2 §20.4.3; ESP-IDF v6.1.1
`components/esp_hal_security/esp32h2/include/hal/ecc_ll.h`), and `hal.ecc.multiply_constant_latency`
declines on earlier revisions. On v0.0 and v0.1 point multiplication does not run in constant
time (ESP32-H2 Series SoC Errata, ECC-11400, "Timing Attack-Related Security Vulnerability"). Both
concern secret scalars: the H2's default policy is `secure_only` from 1.2 and `blinded` below it,
and on an H2 before 1.2 OpenThread runs an explicit `secure_only` or `blinded_secure` as `blinded`.
The adapter's `public` requests use plain `hal.ecc.multiply` on every revision.
C6 has no equivalent mode (C6 TRM v1.2 §20.9 Register 20.5); its default and only OpenThread
values are `blinded` and, run as `blinded`, `none`. Do not infer eligibility from a function
name. BLE's HAL/SMP adapter calls `hal.ecc.multiply_secret` under the same policy. The secret
path for both chips, the policy and the qualification that records its entries are designed in
[ESP32-C6/H2 ECC blinded secret multiplication](esp-ecc-blinding.md).

The provider is image-wide because Mbed TLS entry points lack a Node identity. Multiple nodes
and host tests share its capabilities/policy, immutable but for the secret cost, record status
and path its `start()` sets once before OpenThread's first request, with independent hash contexts; host
roots supply explicit fake providers. HAL ownership arbitrates against other chip users.
Whole calls include validation, randomness, cleanup and possible software retry in their hold
budget. BLE coexistence admission follows OpenThread §5; enabling interrupts during ECC polling
does not by itself allow foreground BLE service during the enclosing Mbed TLS call.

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
- **Portable Sleep.** No noise reaches the RNG in phase I on either chip (GAP-rng), although the
  portable driver holds the RF lease through Sleep (esp-ieee802154.md, "PHY tracking and teardown").
  So a draw in I takes the entropy arm.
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

### 12. Coexistence on the C6 and the H2

Thread runs through #169's coexistence adapter (`with_portable_ieee802154_coex`), on the C6 beside
Wi-Fi, BLE or both, and on the H2 beside BLE
([esp32-h2-ieee802154-coex.md](esp32-h2-ieee802154-coex.md)). Timed operations
add two priority scenes, TX-at and RX-at, at MIDDLE as ESP-IDF's default
(`components/ieee802154/driver/esp_ieee802154_util.c`, `txrx_at` MIDDLE). RX-at sits above
ordinary RX (LOW). Ordinary TX already launches at MIDDLE under the coexistence doc's fair
time-sharing rule (a departure from ESP-IDF's LOW), so TX-at matches it. MIDDLE is one of the
three fixed inputs the coexistence doc already passes (for ACKs and TX launches), so no new PTI value is added;
the PTI row of table 3 says when each is written. Between the launch stage and the TIMER0 overflow
the MAC runs no operation (RX is retired), so a coexistence break (TX_ABORT 18) in a timed C or T
ends an operation the MAC started: it follows #169's break rules as for an untimed one, is never
`missed`, and its counter is spent and reported, never returned. A window without a
grant listens for what remains of it, as ieee802154-enhanced.md table 2 says. The RX break hold and
its [load](esp-ieee802154-coex.md#hold-timing-budget) bound what a router can promise under Wi-Fi
traffic; this design does not change them. An enhanced C6 image with Wi-Fi or BLE at 160 MHz in
ReleaseSmall without the first-fault record offers the timed operations that `Node.init` requires
(proposal 6, "Qualified CPU clock and build"). Except for the launch bench, no other coexistence
image offers any, the H2's included: there `Node.init` refuses the radio unless the node was built without CSL, the
only user of timed operations
([openthread.md](openthread.md#3-thread-14-from-the-start), "Without timed operations").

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
`set_accept_unaddressed` is off. Step 2 advertises `enhanced_ack` with the enhanced opt-in.
`alternate_short_address` is reported false, so the call stays null; ESP-IDF has no alternate short
address either.

`PAN_COORDINATOR` alone is not enough on the ESP32-H2. With it, the MAC drops every version 2 frame
that names no source PAN, also those addressed to this device, and all frames of a CSL child are of
that kind. The H2 driver therefore sets `FILTER_ENHANCE` in the same register whenever it sets
`PAN_COORDINATOR`, for `set_pan_coordinator` too. The MAC then admits these frames, and with them
version 2 frames without a destination from other PANs. The software filter judges every frame that
the MAC passes, so `set_pan_coordinator` still delivers those of its own PAN only. The C6 keeps the
bit clear. Espressif does not document the bit, and ESP-IDF never sets it: the rule rests on
measurement.

Software cannot get back what the MAC drops. With these settings both chips pass data and command
frames without a destination address of versions 0 and 2 whose source PAN is the radio's own. Of those
from another PAN they pass version 2 and drop version 0. Not measured, from either PAN: version 1,
version 2 frames without a PAN ID field, and beacons from another PAN. The limit is the chips', and the
contract allows it ([ieee802154-enhanced.md](ieee802154-enhanced.md), `set_accept_unaddressed`). It
clears no capability, and the driver keeps offering the setting: OpenThread requires it, and the
frames that OpenThread builds with a destination address name the destination PAN too.

The two filters matter for ACKs. An enhanced ACK goes out only when the driver orders it, after the
software filter, so a refused version 2 frame gets none. The MAC answers versions 0 and 1 by its own
filter. `selftest_ieee802154_filter` checks both on air: its peer sends frames that ask for an ACK to
other PANs and addresses and must get none.

Rejected: leaving `PAN_COORDINATOR` off and filtering in software alone. The MAC then drops
destinationless version 0 frames before the software sees them.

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
  each, using the module's `cli` and the lazy dependency as the nRF example does. The two examples
  share `examples/shared/openthread_console.zig`; each supplies its serial port and clock. The build
  fixes ReleaseSmall, since the driver offers timed operations in no other mode, and leaves out
  unwind tables, which this layout would load into RAM. The settings are in five sectors of an
  unflagged data partition named `openthread` with subtype `0x40`. `stats` prints the count of each
  fault reason, and a fault is also printed when it occurs. That text and OpenThread's log go through
  the command line's output, which never waits for the host as the USB logger does.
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

In coexistence images an RX break hold delays this RX as it delays any other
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
  the request's end, so during the wait. By the same clause a device waits for that frame only once it
  has the ACK. A parent that uses CSMA-CA, as OpenThread does, can begin at any time, during the wait
  too. The wait receives only the ACK, so a frame that begins before the receiver is up is lost. For a
  unicast the repeat covers that: its sender gets no ACK, and a device whose request got no ACK asks
  again. Nothing covers a broadcast. It has no ACK and the MAC does not repeat it, so this station misses
  one that begins during the wait, as it misses one that begins while it transmits, and only a layer
  above can send it again. That holds for every length of the wait, so nothing requires the time after
  `no_ack` to be as short as after `sent`, or the wait to end when the ACK can no longer come.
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
Above the limit `energy_scan` returns InvalidArgument as before. A scan stays one operation with one
terminal, and the driver runs it as short detections
(esp-ieee802154.md, [Energy scans in pieces](esp-ieee802154.md#energy-scans-in-pieces)). So the limit does not depend on how
many bits of the `ED_SCAN_DURATION` field the MAC honours. Rejected: splitting the scan in the adapter, which
adds a phase, longer gaps between the parts and a radio that must be restarted for each, and leaves the
wrong level to every other caller; raising `max_portable_scan_us`, which binds drivers that no
consumer asks for more.

**A scan that coexistence refuses.** On the C6 a scan runs at LOW priority, and the arbiter can refuse any
of its detections. The driver tries again until the scan's end time and reports the highest level that it
measured, or Aborted if it measured nothing
(esp-ieee802154-coex.md, [Refused scan pieces](esp-ieee802154-coex.md#refused-scan-pieces)). The adapter then reports
that level, or the scan without a value. Beside a connected station the level can miss what was sent
during the Wi-Fi slots. The command-line example has no Wi-Fi, so its scans have the radio to
themselves; its README says so, and what changes in an image that adds Wi-Fi.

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

### 17. The enhanced ACK before everything else

An ACK that waits for the settlement of its frame is always late: the settlement, the copy of the
frame, its publication and the timers take most of the time that `B` leaves after the entry
allowance `E`, before the build has begun. So with `ieee802154_enhanced` the service answers first and
settles afterwards. The limit does not move: a notify past `B` can put the ACK on air late, and the
check of proposal 2 stays the last word on every ACK.

**The ACK step.** `settle` begins with it, after `Executor.read` has sampled the latches and before
anything else changes. It is one function, it writes no action into the batch, and it runs on the
executor directly. In order:

1. *Admission.* A pure test over the sample and the reducer's state (the table below). If it fails,
   the step ends with the outcome `none` and nothing has changed.
2. *One parse* of the frame where it lies in `rx_dma`. It gives offsets and lengths, copies nothing,
   and accepts exactly what `wire.parse` accepts. Every later user takes this result: the filter, the
   ACK rule, the source match, the build, and `finish_data`, which no longer decodes, parses or
   matches again.
3. *Filter and ACK rule* of `wire.receive` for a frame that wants an ACK, against the arm's pinned
   settings: data or command, ACK requested, this PAN, the broadcast PAN or no destination PAN, this
   station's address, and a sequence number or a source. Any other frame ends the step, and the
   settlement decides its delivery. The coordinator and `accept_unaddressed` rules belong there: they
   only concern beacons and frames without a destination address, which are never ACKed.
4. *Source match* with the pinned generation: the pending decision. A legacy ACK is sent by the MAC
   without software, so for a version-0 or version-1 frame the step writes the pending bit here and
   ends. The write needs `B` as the notify does (esp-ieee802154.md table 5, "Immediate ACK and
   Pending"). This is the only writer of the bit in these images; `.pending_bit` leaves the batch
   ("Who writes what", below).
5. *Launch rule.* `ack_cut` as in proposal 6: in the launch stage, or if the longest ACK would not end
   before the far stage of a queued TX, the ACK is not built.
6. *Key.* The slot by key identifier; level 4, an unknown or mute key and an exhausted counter end the
   step as `unanswered`, with no counter taken.
7. *Build in place.* The header, the CSL IE with its phase from the service sample, the probing IE from
   the frame's calibrated RSSI and LQI, and Header Termination 2 go straight into the ACK's DMA
   buffer.
8. *Counter.* Taken from the slot only after the build, which cannot fail, and recorded at once in the
   outcome. Every end after this point reports it.
9. *Seal.* Levels 5–7: write the engine's registers and read all of them back. Levels 1–3: the MIC on
   the AES block, then one read that shows the engine off. Unsecured: only that read.
10. *Hand over the buffer.* Write TXDMA, clear the MAC's latches that the sample holds in
    EVENT_STATUS, and fence. The two timer overflows and the software flags (wake, soft-due) are not
    cleared here.
11. *Check and notify.* One read of the clock's raw ticks, less the date that the sample carries,
    gives the age of the END ("The age of the END" below), which is at most `B` for an ACK on time.
    Then the generation-done write.

The step then wipes the AES key registers if it has loaded them, on every path: after the notify, or
right after the decision to withhold (AES `Timeout`, engine not off, late, a failed clock read). Only
then does the rest of the service run: `settle` copies the frame, publishes it, arms TIMER1 and queues
its actions as before, with the step's outcome in place of the build. `.install_own_ack_dma`, `.fence`
and `.notify_enhanced_ack` do not come from the batch in these images.

**Who clears the sampled latches.** Each latch of a sample is cleared once.

| The step | It clears | The settlement's `.clear` |
| --- | --- | --- |
| ran step 10: `notified`, or `withheld` by the check or its clock read | the sampled MAC latches | the sampled timer overflows and software flags only |
| ended earlier: `none`, `unanswered`, any other `withheld` | nothing | every sampled bit, as in the base |

The outcome says which of the two holds. A second clear of the same mask would erase what the MAC has
latched since the first: the abort (reason 18 or 19) that ends the ACK, when the sample held an
RX_RESTART, or a successor's SFD or END. The ACK would then end at the watchdog as a
`radio_timeout`, or table 3's successor rule for A would miss its evidence. The timer overflows stay
with the settlement because it alone decides whether TIMER0's is left for a caller that keeps the
continuation (a park, a stop).

**The age of the END.** The MAC does not capture the END, so the check takes an upper bound of its
age:

- *First sample of a masked service:* `(now − sample) + E`. The END may have been latched before the
  service, and `E` bounds how long. The check is `now − sample ≤ B − E`, 64 µs.
- *Any later sample of the same service:* `(now − previous sample) + L`. The previous sample's latches
  were cleared or it did not hold this END, so the END was latched after that sample's read of
  EVENT_STATUS. The previous sample's time is taken a few register reads after that one, and `L`, the
  sample allowance of table 5, covers them. `E` is not in this bound: it says nothing about work that
  the driver itself does under the mask. The check is `now − previous sample ≤ B − L`, 120 µs.

A service begins where the driver takes the mask: at interrupt entry, and at each foreground entry. It
does not begin again at a new dispatch, a loop turn or a handoff under the same mask, nor after a
service whose last look found an END ("The last look" below). Every sample that
reads the latches counts as a previous one, whatever its kind; the startup snapshot reads none and
does not count.

**The date is fixed at the sample.** The executor keeps the raw ticks of the last sample or recorded
poll, and the state of the service: *first*, *later* or *carried* ("The last look" below). `read` turns
them into a date and puts it into the evidence: `sample − E` in *first*, `previous sample − L` in the
others, in raw ticks. Only then does it store its own ticks as the last sample and enter *later*. The END is never older
than this date. The check compares `now − date` with `B`. It cannot use the executor's two fields,
because by then they describe the sample that found the END.

**A loop that polls.** `wait_park_progress` reads EVENT_STATUS again and again under the mask, for up to
1 ms, between two turns of a park. It records the raw ticks of its last poll without RX_DONE as the
last sample. It takes them just before each poll, so `L` covers them too. A poll that shows RX_DONE
records nothing. If the first poll shows it, the sample before the wait stays the previous one. An
older time only makes the age longer, never shorter, so a loop or a single read that records nothing
is safe. The others record nothing:

| Read of EVENT_STATUS in `portable_mac.zig` | Why it needs no record |
| --- | --- |
| `wait_ack` | it runs in A, where no arm waits for an END. It ends in a sample, which is the previous one for whatever follows |
| the quiet guard in `park_rx_stop` | a single read. If it refuses, the park's wait follows |
| the injected delay in `park_rx_stop`, `inspect_compare` | only in images of the base benches, which are built without the opt-in. With it, the first would withhold ACKs. The second must not be used with it: it holds the mask for up to 2.5 ms with a receiver armed, which `E` does not cover |
| `inspect_assessment`, `launch_waits.hold` | no receiver is armed |
| `bracket_sfd`, `bracket_sfd_ticks` | benches, under a mask of their own without a sample: the next sample opens a new service |
| the last look before the unmask | it sets a flag and no time ("The last look" below) |

`wait_stop` polls TXRX_STATUS, and the waits for the clock or an engine do not read EVENT_STATUS.

A later sample decides the ACK on these paths:

- the guard before a STOP: a due backoff slot, an expired response window, a settings renewal, an
  exhausted backoff, the end of a receive window, a successor window on another channel, the arm of an
  overdue `receive_at`, the far stage of a queued TX (where the launch rule already refuses);
- a foreground call, which samples once for the service and once for its decision, and its guard:
  Sleep, Disable, Deinit, `receive` on another channel, a TX, scan or CCA admission, the entropy arm,
  a setter; and the sample after a `poll` that has rearmed RX;
- each turn of a park's loop after the first, and its guard. A turn that waited is dated from the
  wait's last poll without RX_DONE, so an END late in the wait is still answered.

The cost: a frame whose END falls between two samples of one service loses its ACK when the driver's
work between them, or since the last recorded poll, and the ACK step together exceed 120 µs, and the
sender repeats it. The close of a window still fits at every level: with the margin, 63.4 µs (C6) and
59.1 µs (H2) from the interrupt's entry to the guard, plus level 3's 49.4 and 53.9 µs (table 5), are
112.8 and 113.0 µs. A longer stretch withholds levels 1–3 first; levels 5–7 need at least 7 µs less. The
stretches of the other paths
are not known until GAP-enhack reads them (`ack_places`).

An END in an open tail can lose its ACK the same way. The last look finds it but does not date it, so its
age counts from the section's last sample, wherever in the tail it came. The tail that matters most is that
of a `poll` with nothing to deliver, since a client that waits for frames spends its time there. Its dispatch
skips what an empty `poll` cannot need: the actions that nobody queued and the guard's comparison. That tail
and the way to the next service's first sample then take at most 59.3 µs (C6) and 56.4 µs (H2) with the
margin. Both are estimates from an instruction-timing emulation of the driver, not readings of a board. They
are within the 66 µs that the slowest ACK step leaves ("What it costs" below), so every level is answered.
The host test `an END in the tail of an empty poll is answered at every level` holds the driver's cost to
that. In a longer tail, of a `poll` that delivers a frame or of a call that changes something, the ACK can be
withheld, levels 1–3 first. It is never late, and the sender repeats the frame. An END that the look does not
find is dated by the next service's first sample and gets its ACK. Rejected: a sample of its own at the end of
each open tail, which costs every section a clock read under the mask.

**What `E` rests on.** For a first sample the driver assumes that an END waits at most `E` for its
service. Two kinds of masked section can make it wait:

- *Other code's.* No such section may mask the driver's interrupt for longer than
  `bench_sfd_service_latency` qualifies: 32 µs, with competing interrupts on top. Nothing enforces it
  at run time. An application that masks for longer can put an ACK on air late without any report,
  since no capture of the END exists to find it by. `hal.rng.random_u32` is not such a section: its
  masked sections are in flash, and with a cold cache one can take more than 32 µs. Beside a live receiver an
  application takes its random words from `entropy_fill`, which draws them while no frame can arrive. The
  masked section of such a draw is the exception: it has no limit, because no receiver is armed during a
  read whose word counts, and no frame can end during one that rejects its word (table 5).
- *The driver's own.* An END that is latched after a service's last sample waits for the unmask and the
  next entry. The way there, the *tail*, holds a settlement, a flush or a copy, and is longer than
  32 µs. `E` does not cover it. The last look does.

**Which tails matter.** A tail can hold the END of a wanted frame only if the receiver that was live at
the last sample is still live at the unmask:

| Tail of a service that | Earliest END after its last sample | `E` needs the look |
| --- | --- | --- |
| left the arm as it found it, in R, Rw or B | at once | yes: an *open* tail |
| is in A, whether it notified an ACK, found a legacy frame or found nothing | none before the ACK's terminal and another RX_START | no. "The STOP after an ACK" below limits it |
| delivered or rejected a frame and armed RX again | the shortest frame that wants an ACK after RX_START: SHR, PHR and seven octets (FCF, sequence number, short destination and FCS), 416 µs | no |
| ended in another phase | none that is wanted (table 3) | no |

**No flash under the mask.** With the opt-in, whatever the driver runs or reads under its mask while a
receiver may be live or an ACK of ours is owed is in RAM. A flash cache miss reads a 32-byte line. By
calculation, not by a measurement, that is 152 flash clocks in dual I/O: 3.8 µs with a flash clock of 40 MHz
(C6) and 4.75 µs with one of 32 MHz (H2). One line for each eight to sixteen instructions is several times
what the instructions take, so a call that is not in the cache would exceed `E`, the tail in A and the whole
section alike. Which lines are in the cache depends on what ran before, so no reading of a warm call bounds
it. The rules:

- A call enters its masked section by a call into RAM. What it needs from the caller's memory it has
  copied before, since a request can be a constant in flash.
- Work that does not depend on what the interrupt changes stays outside the mask. `set_mac_keys`,
  `set_csl` and `set_ack_probing` prepare what they change in a copy and publish it by words in a short
  section. The task that owns the radio is the only one that calls them. A frame counter that the
  interrupt took meanwhile is kept.
- A call that only reads, such as `now_us` or `channel`, answers under the mask without a sample. It
  does not run the reducer.
- The CSMA/CA backoffs come from a generator whose seed is drawn when the radio is enabled. A backoff
  needs spread, not secrecy, and the RNG's spacing wait has no place under the mask.
- The client's notify callback runs under the mask, so it is in RAM as well, with everything that it calls
  and reads. `set_notify` panics for a callback in the flash window, since the address comes at run time and
  no check of the image can see it. The clients of this tree, the OpenThread adapter and the Zigbee owner,
  only set a flag. They place their callback in RAM if the image has the opt-in, at the cost of its few
  instructions.

Exempt are the start of RF and its stop once the MAC is off, since no receiver is live there. The placement
check makes every function of the driver that can mask interrupts a root, and `notify` of a struct
`WakeCallback`, as this tree's clients declare their callback. It fails for one in flash, and for an image in
which it finds no such function or no such callback
([esp-ram-placement.md](esp-ram-placement.md), `--esp154`). It does not read coexistence images: there the
pauses, the parks and the partner's callbacks mask interrupts from flash. Those images have no limit from this
proposal until they are qualified, and a self-test prints their readings without a verdict. The rule for the
client's callback holds there too.

The cost is RAM. In Debug an image with the opt-in fits the C6 only without unwind tables and without the
first-fault record. It does not fit the H2.

Rejected: a larger `E` and `T` for a cold cache. `T` can grow by 16 µs at most, and `E` takes its time
from the ACK step. Also rejected: a run of each call ahead of its use to fill the cache, since any other
code can evict the lines.

So the ACK step, the copy of the frame and the verification of a new RX arm lie in tails that need no
bound for `E`. The look runs after them too, since its condition is only a live receiver in R, Rw or B: a
second condition would save one register read and could be wrong.

**The last look.** The driver reads EVENT_STATUS once more as its last act before it gives the mask up,
if this section has taken a sample and a receiver is live in R, Rw or B. Otherwise it reads nothing: with
no live receiver the MAC's clock can be off.

- *RX_DONE is latched.* The END came after the last sample, which would have cleared it. The service is
  *carried*: the next sample, whoever takes it, is a later sample of it and is dated
  `previous sample − L`. The date is sound for any length of the mask and of the wait after it,
  because it rests on what the previous sample saw and not on `E`.
- *RX_DONE is not latched.* An END that comes now waits only for the rest of the way out, and the pending
  interrupt runs at the unmask. The next service is a first one. The driver's part of the way out is at most
  4 µs. After an interrupt, the vector table's exit goes on with the mask. That is other code, and with the
  driver's part ahead of it, it has to stay within the 32 µs of a qualified section.

The look changes nothing else. It clears no latch, takes no time, writes no hardware and starts no
work under the mask. The interrupt that the END has raised is pending, so the carried service begins
right after the unmask.

The state behind the date:

| State | Entered by | Left by |
| --- | --- | --- |
| *first*: the next sample is dated `sample − E` | `init`; the start of a service, unless it is carried | a sample or a recorded poll: *later* |
| *later*: the next sample is dated `previous − L` | a sample or a recorded poll | the start of a service: *first*; a look that shows RX_DONE: *carried* |
| *carried*: as *later*, and the start of a service does not end it | a look that shows RX_DONE | the next sample or recorded poll: *later* |

Only a sample ends *carried*. A masked section that takes none, such as a refused call, can run between
the look and the interrupt: it starts a service, and the state stays. A look in *first* does not
happen, since its section has taken no sample.

*Each entry.* The interrupt, `poll` and every other call end their section with the look; the code map
lists them. A section that samples and does not look is an error, since its tail is then neither short
nor carried. A section that takes no sample does not look, and has to stay within the 32 µs of other
code's sections as a whole. That limit protects a live receiver and an ACK of ours, so a section that
begins with neither, such as Enable, or Deinit after Disable, is exempt. A caller that holds a mask of
its own around a driver call extends the way out. Its section is other code's from the end of the
driver's own, whether that ended with a look or in A.

*The client's notify callback* runs under the mask, inside `complete_dispatch`, at the end of a park or
in a pause's turn, and always before the look. It has to be in RAM ("No flash under the mask" above). Its
length counts in every limit of a masked section, it is the client's to keep short, and the driver does not
bound it. The estimates of table 5 contain one that sets a flag.

*No loop, no livelock.* A section has one look and no turn that depends on it, so the look makes no
mask longer than one register read. A carried service is an ordinary interrupt service. Another one can
only follow it when another END has come, at least 416 µs later (the shortest frame in the table above).
The foreground runs between the two.

*What it costs.* An END in an open tail is answered if the tail, the entry, `L` and the ACK step fit in `B`.
The slowest step takes 53.9 µs with the margin (table 5), which leaves 66 µs for the tail and the entry
together, from the section's last sample to the first one of the next service. In a longer one the check
withholds the ACK, the frame is delivered and the sender repeats it. The length of an open tail decides how
many ACKs are lost, never whether one is late.

*What else a tail can hold.* An SFD: its END comes later and is judged by its own wait. A terminal of an
operation of ours: the ordinary entry allowance of its row, and "The STOP after an ACK" below for A. An
RX_ABORT without RX_DONE ends the frame without an ACK. A look that finds RX_DONE and RX_ABORT carries
the service, and the next sample decides as ever.

**Less work under the mask.** Two changes shorten what is left:

1. *The FCS after the unmask.* `poll` computes the FCS of a delivered frame, over up to 125 octets, and
   of the ACK in a TX result. The octets lie in a queue slot that the caller borrows until its next
   `poll`, and until then no service, DMA or teardown writes that slot. So `portable.zig:poll` computes
   it after it has given the mask up, for both kinds of event. This is the only production path that
   returns an event. It shortens the open tail of `poll`.
2. *The copy of a received frame goes by words* (`words.copy`), from the RX DMA buffer to its queue slot.
   A library copy can be an octet loop. It lies between an ACK's notify and the next sample or the
   unmask, so it counts in the limits of the next paragraph.

**The STOP after an ACK.** The base driver makes its STOP effective less than 192 µs after the terminal
of our ACK. Its check is that STOP comes less than 128 µs after the sample that shows the terminal. The
other 64 µs stand for the terminal's age at that sample (esp-ieee802154.md table 5). In these images the
ACK step and the settlement of its frame lie between two samples, so that age needs limits of its own.
One rule gives them, for every section that is in A:

> Count from the *mark*: the latest sample, or the clock read of the ACK step's check, `c`, if that is
> later. The next sample under the same mask reads EVENT_STATUS at most 64 µs after the mark, the *sample
> limit*. The unmask comes at most `T` = 96 µs after it.

The limit ends at the read, since that is where a sample finds the terminal. The base check runs from the
clock read that follows, at most `L` later, and gives STOP 128 µs from there. The next entry reads its
clock at most 64 µs after the unmask. So STOP comes before the mark + 192 µs + `L` if the same section finds
the terminal, and before the mark + `T` + 192 µs if the next one does. How old the terminal can be at the
mark depends on when it was latched:

- *After the mark's sample:* at most `L`, the time between that sample's read of EVENT_STATUS and its
  clock read. The sample limit counts from the first of the two.
- *During the ACK step*, between the sample that found the END and `c`: at most 64 µs + `L`, since the
  step takes at most 64 µs. Step 10 leaves such an abort, since that sample did not hold it. ACK_TX_DONE
  cannot be so early: it comes 544 µs after the END or later, after the turnaround (192 µs), SHR and PHR
  (192 µs) and the five octets of the shortest ACK.

| The ACK's terminal | STOP, at the latest | First SFD of a station that hears this exchange |
| --- | --- | --- |
| ACK_TX_DONE | terminal + `T` + 192 + `L` = 296 µs | terminal + 352 µs from the frame's sender: an interframe space of 192 µs, then the SHR. Terminal + 312 µs from a station that senses the channel after the ACK |
| an abort, with the ACK on air | abort + 296 µs. Latched during the step of a legacy frame too late for its pending bit: abort + 360 µs | abort + 312 µs if its CCA begins after the break. END + 312 µs if its CCA fell between the frame and the ACK |
| an abort of an ACK that did not start, whenever it is latched | abort + 296 µs. Latched during the ACK step: abort + 360 µs | END + 312 µs, since no ACK holds the channel |

The 312 µs are the CCA (128.5), the way to the transmitter (20.5) and the SHR (162.5) of an nRF52840, as
measured ([ieee802154-enhanced.md](ieee802154-enhanced.md), "Timing budget"). A CSMA station can be that
fast. The standard's turnaround of 192 µs is a maximum for it, so a station can also be faster, down
to 288 µs with no turnaround at all. For the frame's sender after our ACK the 192 µs are a minimum, the
interframe space, and another station's SFD falls within the ACK or follows a CCA after it. So STOP comes
before every SFD of the first row, unless a station turns around in less than 8 µs. In the other two rows
it can come after one.

The two limits are budgets. They bound how long the receiver stays unserviced after an exchange has ended,
and with it the window in which a frame can meet the STOP. They do not prove that none does.

- *Sample limit, 64 µs.* The base check counts on a terminal no older than that. With it, STOP comes less
  than 192 µs + 2 × `L` = 208 µs after any terminal that a sample of the same section finds, or less than
  272 µs after an abort latched during the ACK step. Both are within the 296 and 360 µs of the table, where
  the next section finds the terminal.
- *`T`, 96 µs.* It keeps out a station whose CCA begins after the terminal: 312 − 192 − `L` = 112 µs is the
  most that does, and 96 leaves 16 µs of room. It holds for the interrupt, a `poll` and every call alike. An
  abort latched during the ACK step is the exception.

Neither depends on `B`. Sleep, Disable, Deinit and a park wait for the terminal under the mask
(`wait_ack`), so they have no tail in A; the first poll of the wait keeps the sample limit. In a
coexistence image a reason 7 break ends one `wait_ack`, but not A: its settlement clears that latch alone,
and the wait resumes with the same deadline or park cutoff. The resumed wait's first poll keeps the sample
limit too, counted from the sample that showed the break.

**A frame that meets the STOP.** An SFD of another frame that a sample in A or STOP's final snapshot
shows faults with `radio_timeout`. One case of it is accepted, in every image:

- *Which breaks.* Our ACK is lost, broken or refused: RX_ABORT 16, 19 for an ACK that the engine sealed,
  or 18 in a coexistence image, a grant lost at the ACK's launch included. Reason 7 does not end A, so no
  STOP follows it, whether an interrupt or a wait under the mask finds it. The STOP follows the ACK's own
  terminal.
- *Which stations.* One whose CCA begins at or after the END with no ACK on air. One whose CCA fell between
  the frame and the ACK: it sends into the ACK, and a break before its SFD lets the receiver hear it. One
  that we hear and the frame's sender does not reach: nothing told it to wait.
- *The window.* From the break to STOP, so at most 296 µs, or 360 µs for a break during the ACK step. The
  first two kinds can meet it only from about END + 312 µs on. If the ACK was on air, a station whose CCA
  begins after the break can meet only about the last 48 µs of the 360. The third kind can meet all of
  it, also the 296 µs after ACK_TX_DONE, and any sample in A before that.
- *What happens.* The frame that we received is delivered, with `ack_sent` false if an abort ended its ACK.
  The other station's frame is lost. The driver resets the MAC and is disabled: a TX in backoff or in Q
  ends `failed`, and the receive requests and both windows end. The client sees the fault
  `radio_timeout`.
- *Recovery.* The driver receives again when the client has called `enable` and repeated its requests.
  Frames that arrive before that are lost. The OpenThread adapter does it in its next `process`
  ([openthread.md](openthread.md), "Recover"); another client has to do it itself.
- *Why it is accepted.* No limit removes it: the first two kinds can meet the base check's own 192 µs, with
  no tail at all, and the third has no first time. The rule that any evidence of a successor faults
  stays, because the driver cannot tell which of two frames the latches and the DMA buffer belong to, and a
  wrong frame or a false `ack_sent` is worse than a reset. The case takes a broken ACK and such a
  station in the same window.

A STOP that cuts the preamble before the SFD costs only that frame, without a report, as any quiet STOP of
the driver can.

*Room in the limits.* The slowest tail is that of a call whose `.decision` sample finds the END: no sample
follows the check, so the tail holds the settlement of the frame, its copy included, and then the call's
own work. By the estimates of table 5, which contain the margin, that is at most 81.2 µs for the resend of
a secured frame as a timed TX, 78.9 µs for a setter, 74.1 µs for `receive_at` and 54.0 µs for the
interrupt. `T` is the same for every call, and no call needs a longer one. A guard that finds the END
refuses the call, or waits for the ACK. After a `.decision` sample in A no ACK work is left. If
qualification fails, the capability is cleared ("Implementation steps", step 2).

Four rules keep the calls within `T`:

- No line of the section comes from flash ("No flash under the mask"). The estimates contain no miss.
- A setter copies its settings generation by words, as the driver copies the frame.
- `transmit` checks the frame and hashes the header of a resend before it takes the mask. The hash goes
  with the identity of its key, and the driver hashes again under the mask if the slot holds another one by
  then. Only the caller installs keys, so that does not happen in practice.
- A timed `transmit` in A reads no clock. It uses the time of its own `.decision` sample.

**The radio deadline in A.** The window boundaries and the far stage of a queued TX take a clock read, the
window records and a comparator arm, for which neither limit has room. Table 3 lets the ACK finish before
any of them takes effect, so A leaves them to the service that finds the ACK's terminal:

| Service | What it does with a window boundary, the far stage and the comparator |
| --- | --- |
| The one that enters A | nothing. A level that is due stays latched, and its interrupt follows the unmask. A service whose guard finds the frame while it closes an ended window has cleared that window's level before the guard |
| A later one in A | it clears a level that is due, once, since the level would otherwise repeat the interrupt until the ACK ends. It marks a queued TX whose far stage is due as late. Both compare with the time of its sample, without another clock read. No window opens, closes or hands over |
| The one that finds the terminal | it reads the clock, ends and starts the windows by it, ends a TX that is late as `missed`, and arms the comparator for the earliest deadline that is left |

- *The next service.* A ends only with ACK_TX_DONE, with an abort or with TIMER1's deadline for the ACK, and
  each of them raises the interrupt. So the third service always comes, whether a level was latched or not.
  A clock fault or a park that ends A does its work instead: a fault ends Q and both windows, and a park
  arms the comparator again when it restores.
- *A window that has to open or close.* It would have waited for the ACK in any case, since no RX_START and
  no STOP can come before the terminal. A window that ends during A is dropped there, and a successor that
  became due opens for what remains.
- *A queued TX.* A far stage that falls due in A makes the TX late, as a terminal after the launch tick minus
  the stage lead does. An enhanced ACK that could cause it is not built (step 5), so it takes a legacy ACK or
  a TX that was queued during A.
- *Calls in A.* `receive_at` and a timed `transmit` record their request and leave the comparator to the
  terminal. A Sleep, a Disable and a Deinit wait for the terminal under the mask and then treat Q and the
  windows as in any other phase (table 4).

The driver's run-time check stays as it is and does not use `c`: see "Rejected" below. `withheld` and
`unanswered` are exempt from it, as before: they stop at once, under the same mask. A section that ends
without a receiver and without an ACK of ours, such as Enable, Deinit or the end of a Sleep, has no
terminal in its tail and no limit from this rule. Nothing enforces the two limits at run time;
GAP-enhack reads them.

**The time under the mask.** What the driver's interrupt does not see, every other interrupt of the image
does: its latency grows by the whole masked section, not by the tail. The sections of a `poll` and of a
call, from the first sample to the unmask, have a limit of 448 µs in two parts:

- 252 µs for the call's own work, the shorter of the two timed launch sections, which GAP-launch qualifies
  beside an active partner;
- 196 µs for work that falls due in the section. The most is a window that ends while the next one, on
  another channel, is due: the section retires one more receiver and arms another. Taking a frame that asks
  for no ACK is shorter.

The mask itself starts up to 10 µs before the first sample, so another interrupt can wait that much longer
than each limit says. Neither change above makes a section longer by more than the look's one read.

*Any section that launches an untimed TX* is exempt. That is a `transmit` that finds the radio free to start,
and any interrupt, `poll` or other call whose sample finds a backoff slot due, or the end of an exchange whose
retry goes out without CSMA/CA. Such a section holds a service, the end of the receiver, the launch steps and
the seal of the frame, up to the command, and has a limit of its own, 672 µs, or 746 µs for a CSL frame, which
can wait for its command and need a second pass (table 5). The limit includes the work that falls due, as
above, and the receiver of a window that has just opened ends in the same section. A `transmit` that arms its
backoff instead does all of that but the launch, and the same limit covers it. The limit protects only the
latency of other interrupts. No ACK, END or STOP rule rests on it: no receiver is armed from the retirement to
the command, and A admits no untimed launch. A timed `transmit` within the stage lead launches in its own
call. That takes at most 592 µs: the call up to its launch stage, at most 312 µs with that same work, then the
252 µs of the timed launch section and the 28 µs after a command. Sleep, Disable and a park also wait in A
under the mask, for as long as the ACK takes; that is the base driver's, and the ACK step does not change it.

**Admission.** All of these hold; otherwise the outcome is `none`. They are the conditions under which
the settlement of the same sample would find nothing but an ACK to send, so the order changes when an
ACK is decided, not whether one is owed.

| Condition | Why |
| --- | --- |
| The sample belongs to the live arm, in R (Rw included) or B, with a reserved slot | elsewhere RX_DONE is stale (table 3) |
| RX_DONE with its DMA finished, and a good CRC | nothing else owns a frame |
| The snapshot is a service, a guard or a drain, not one taken after STOP | the MAC no longer waits for the notify |
| No RX_ABORT, except RX_RESTART with the base proof that this END is the frame's | every other reason rejects the frame, ends the ACK or faults; 7 and 18 are coexistence breaks, 19 the engine's refusal |
| For a version-2 frame, no ACK_TX_DONE | an ACK that nobody sent. It faults with `ack_stop_unlaunched`, live or after STOP, unless reason 16, 18 or 19 reports the ACK as lost |
| For a version-0 or version-1 frame, no ACK_TX_DONE | the MAC's own ACK is over, so the pending bit comes too late. The frame ends with that ACK, as in the base |
| In coexistence images, no TX_ABORT 7 or 18 | a wrong source: it faults |
| Not a new SFD together with this END when an SFD was already recorded | the DMA can hold parts of two frames (base ambiguity rule) |
| No clock fault, no failure in the sample, no startup fault | C3: nothing starts |
| For a version-2 frame, the ACK DMA buffer is not live | a busy one faults with `enhanced_ack_dma_busy`. A legacy ACK does not use it, and its pending bit is written |
| The filter is not promiscuous | promiscuous RX sends no ACK |

**Outcome.** `settle` takes it as an input beside the evidence. It exists for one sample only. Besides
its name it carries the parse, the pending decision, the counter and key index if one was taken, the
seal (none, CPU or engine), and whether step 10 has cleared the MAC's latches.

| Outcome | Meaning | What `finish_data` does with an ACK-wanting version-2 frame |
| --- | --- | --- |
| `none` | the step was not admitted | the base cell for the evidence that refused it: stale, reject, fault, or the final snapshot's delivery with both flags clear. Where that evidence allows none of these, the frame is delivered as after `unanswered` |
| `unanswered` | admitted, but no counter was taken: launch rule, level 4, key or counter | publish with `ack_sent` false; retire the MAC's wait with STOP under the ordinary STOP budget |
| `withheld` | a counter may have been taken, and no notify was written: late, AES `Timeout`, engine read-back mismatch, engine not off, or a clock read that failed | as `unanswered`, with the counter in `ack_security`; the engine is switched off with read-back first. A failed clock read is a clock fault: C3 and C4 end the frame |
| `notified` | the notify was written | enter A, arm TIMER1 for the ACK, publish at the ACK's terminal |

**Who writes what.** The step writes hardware, the ACK buffer and the key slot; the settlement writes
everything else that belongs to the reducer.

| State | Written by |
| --- | --- |
| ACK DMA buffer, TXDMA, engine registers, AES block | the step |
| The key slot's next counter | the step (8) |
| The executor's `enhanced_ack` flag | the step, just before the notify, as RX_START clears it. Without it the ACK's terminal would take the pending flag from the legacy register |
| The MAC's pending bit | the step (4), for a legacy ACK only |
| `own_ack_dma_live` | the settlement, as its first act on `notified`, before anything in it can fault. Its rule that a quiescent sample ends the DMA's life does not apply to this mark: the sample is older than the notify. The mark ends at the ACK's verified retirement, as in the base |
| `data.engine_ack` | the settlement, from the outcome's seal, before the ACK can end. `finish_own_ack` needs it to read reason 19 as an ACK that was not sent and not as a `producer_revocation` |
| `data.pending` | the settlement, from the outcome |
| `ack_security` of the saved frame | the settlement, from the outcome, when it saves the frame. It is set for `notified` and `withheld` if a counter was taken, so never for an unsecured ACK |
| Phase A, the TIMER1 role of our ACK | the settlement, on `notified` |
| `retiring` and `ack_never_launched` | the settlement, on `unanswered` and `withheld`, through `finish_unlaunched_ack`. Both outcomes always retire by STOP, as an unnotified ACK does in the base: the MAC still waits for the notify. `ack_never_launched` exempts that STOP from the post-ACK bound, which has no terminal to count from |
| Engine off with read-back, foreground wake | the settlement, on `withheld`, before `finish_unlaunched_ack` |
| `security_results.ack_withheld` | nobody: the outcome replaces it, and the flush has no branch for it |
| Bench delay and trace of the pending write and the notify | the step, around its own writes |

With `none` nobody writes the pending bit, and `data.pending` is false. Most conditions that refuse a
legacy frame leave no ACK that the bit could still change: there is no live frame, the ACK is over or
lost, or the MAC is stopped. Where a fault ends the arm, or the DMA can hold parts of two frames, the
MAC may still send its ACK. It then goes out with pending 0, and the driver reports no other value.

For any other frame the outcome carries only the parse and the pending decision, and
the settlement is as before. A sample on which the step did not run, such as the one after STOP, is
parsed by `finish_data`, once.

`notified` is only accepted in R, Rw and B, where it leads to A. In every other phase it is a
programming error that an assertion in the host build catches. The reducer never writes a notify by
itself, and a frame whose outcome is not `notified` never enters A with an enhanced ACK owed.

**What else the sample can hold.**

- *A duplicate* is ACKed as any other frame. The driver has no replay check; the sender repeats
  because it has lost the first ACK. Each ACK takes its own counter.
- *A full queue* cannot meet the step. An arm exists only with a reserved slot, and the terminal of a
  TX has its own reservation.
- *An abort or a break in the same sample* refuses the step (admission). One that arrives after
  step 10 has its own latch. Neither the step nor the settlement clears it, and it is served in A, or
  in the retirement of a withheld ACK, by the next sample.
- *A fault.* One that is latched before the step refuses it. One that `settle` raises after a notify,
  such as a failed clock read at the TIMER1 arm, ends the frame through `record_fault`: delivered with
  `ack_sent` false, since no terminal was seen, and its counter reported as spent. The teardown then
  stops the MAC, which may already be sending.
- *Sleep, Disable, Deinit, a new operation.* Each takes a guard snapshot before its STOP. If that one
  holds the frame's END, the step runs in it, under the caller's mask and with the age bound of a
  later sample, and the call then waits for the ACK in A as before. An END that is first seen after
  STOP is delivered with both flags clear.
- *A park or a pause* takes the same guard and drain, so the step runs there too. The park's cutoff
  bounds the wait in A, not the step. A park that has to wait for a frame's END dates it from the
  wait's last poll without RX_DONE. Under a pause that has already gone quiet there is no arm.
- *An expired TIMER0 or TIMER1 in the same sample* is judged by `settle` from the sample, after the
  step. A complete frame comes before the deadline of its reception, as before.
- *An open receive window and a listening backoff* are R and B arms like any other. An ACK that has been
  notified runs past the end of either. The service that finds the ACK's terminal serves the window's end
  ("The radio deadline in A"); `settle` serves the backoff's slot after the notify.
- *A queued timed TX.* The launch rule of step 5 is the only one. The far stage never finds an ACK that
  cannot end in time, and the skew check of a launch is never delayed by a step, since the step does
  not run in the launch stage.

**Setters.** Key, CSL, probing, sample-time and source-match setters run under the mask, so none falls
between two steps of one ACK. The step reads the key slot, the CSL state and the probing table as they
are at that moment; the filter and the source match come from the generation that the arm pinned.

**What makes the build short.** Table 5 gives the time of each stage. It rests on these choices:

- the ACK's DMA buffer is word aligned and the PHR stands in its second octet. The two octets before
  the header are the length that CCM\* puts in front of the authenticated data, whose low octet
  becomes the PHR once the MIC is written. The MIC then reads the frame word by word, in place;
- nothing is staged and copied, so nothing is compared. The staged image and its second parse guard a
  copy that no longer exists;
- the address words of the source-match and probing entries and of the CSL peer are prepared when they
  are set, and the source-match words are published with their generation. A match compares two words,
  not eight octets, and then the entry's valid bit: an empty entry has none, so an all-zero address
  matches nothing. The words of the probing and CSL peers live in the ESP reducer's enhanced state.
  The ESP setters rebuild them from the shared state of `keys.zig` in the masked section that
  changed it, and Deinit wipes them with it. The shared file does not hold them;
- the 64-bit clock of the sample is the one that `read` has already made. The check uses raw ticks and
  does not extend the public clock;
- no library copy, fill or compare runs before the notify, and the step is one function in RAM.

Whether the MAC reads a frame from an odd TXDMA address is open. ESP-IDF hands it an octet array
without any declared alignment (`esp_ieee802154_dev.c`, `s_enh_ack_frame`), which allows an odd address
but does not show that one occurs, and no manual documents the register. GAP-enhack checks it before
anything else (`ack_dma_odd`). If it fails, the PHR stands at the buffer's word-aligned start. The
unsecured ACK and levels 5–7 are then built there directly. Levels 1–3 are built and sealed in a
private buffer with the layout above and moved to the DMA buffer in shifted words, at most fourteen of
them. That copy comes on top of the seal in table 5, where the H2 has about 4 µs left at level 3; it
is read with the stages, and the relief named there is taken if the margin needs it.

**The deadline of the wait.** The base rule arms TIMER1 before the command. For this ACK the arm comes
after the notify, in the same masked service. Its compare is counted from the sample that held the
END, so it is the same instant. No interrupt can be served between the two, every path of `settle` after `notified`
arms it or faults, and the wait it bounds is thousands of microseconds long. Until then TIMER1 keeps
the role of the reception, if it had one.

**First-fault record.** `read` saves the raw sample, before the step. The settlement context is copied
after the notify, with the phase that the sample found, as today. The step adds no site: its refusals
are no faults, and the faults it can lead to are raised by `settle` at the sites they have. The copy
of the raw sample is the only cost of the record that falls inside the budget; the check covers it on
each frame.

**Images without the opt-in** are byte-identical. The step, the outcome, the in-place buffer, the
prepared words, the date in the evidence and the fields and the recorded poll that it comes from, the
last look, the FCS after the unmask and the copy by words exist only with `ieee802154_enhanced`;
`finish_data` keeps its minimal ACK build and its batch for the others. The post-ACK STOP check of the
base driver stays as it is in every image, on every sample.

**Model and matrix.** The reference model gets one rule for the admission and one for the outcome, each
written from the tables above and not from the reducer's code. Its trace of an ACK is TXDMA, clear,
fence, notify, then the watchdog, and the publication after the ACK's terminal. The matrix gives the
executor each cause of `unanswered` and `withheld`, on service, guard, drain and park snapshots, as the
first and as a later sample of its service, in R, Rw, B and with Q. For each it compares the frame's
flags, the counter, the seal, the engine's state, the AES key registers, the latches left in
EVENT_STATUS, the STOP and the armed timers.

Host tests:

- `nothing precedes the notify of an enhanced ACK`: over the matrix, with an executor that records
  every call. It fails if a timer write, a wake or any action of the batch comes before the notify, or
  before the decision to withhold it. At that call it also compares the result slots, the event queue
  and the batch, octet for octet, with their state before the step, since a plain copy in the reducer
  calls nothing that an executor could record.
- `an abort latched after the ACK step survives the settlement`: reasons 18 and 19, a successor's SFD
  and its END, each raised between step 10 and the settlement's clear, with a sample that held the same
  bit and one that did not, for `notified` and for `withheld`. Reason 18, and reason 19 after an engine
  seal, end A with `ack_sent` false and without a fault.
- `every ACK that loaded the AES key wipes it`: over each end of levels 1–3, a withheld one included.
- `every enhanced ACK fits its budget`: `portable_ack_costs.zig`, in the manner of
  `portable_launch_costs.zig`. It holds the cost of each stage, for each chip and level, and an
  executor whose clock advances by them. At each of the sixteen clock phases the longest ACK is
  notified; with a stall that takes the check one tick past the limit it is withheld, with the counter
  reported. It does the same for a later sample against `B − L`, with an END latched just after the
  previous sample's read, and with two dispatches under one mask. The margin rule is a test of its own
  over the sums.
- `an END late in a park's wait is answered on time`: the END comes after most of the wait, and the ACK
  is notified. With the same END and a stall between the last poll without RX_DONE and the check that
  takes the age one tick past `B`, the ACK is withheld. An END that the wait's first poll shows is
  dated from the sample before the wait, and one that a later poll shows from the last poll without
  RX_DONE, whatever else either poll holds. A poll that shows only ACK_TX_DONE or RX_ABORT is
  recorded like any other without RX_DONE, and dates the END that follows it. For a legacy frame the
  pending bit is written, or left out, at the same limits.
- `the date of an END is the one its sample took`: for a first and for a later sample, the date in the
  evidence does not change when `read` stores its own ticks or when another sample follows.
- `a service starts once per mask`: over every entry that the code map lists, with the pause worker's
  Sleep and resume under one mask. Only the first sample is dated with `E`.
- `an END in the driver's tail is dated from the last sample`: the END is latched at each step between
  the last sample and the unmask, for the interrupt, `poll` with and without a new RX arm, and a call.
  Before the look, the next sample is dated `previous − L`; after it, `sample − E`. The ACK is notified
  at the last tick of `B` and withheld one tick later, and the pending bit of a legacy frame is written
  or left out at the same limits. A fixture without the look puts the late ACK on air.
- `a carried service waits for its sample`: a refused call, a call that observes and a second start of
  a service between the look and the interrupt leave it carried. The sample ends it, and the service
  after that is a first one. So does a park's recorded poll.
- `the last look reads nothing without a receiver`: phases D, I, A, C, T, W, M and K, a park, a pause
  and a stopped clock, with an executor that fails on the read.
- `every section that samples ends with one look`: over every entry that the code map lists, with a
  ledger of the mask, the samples and the looks. A section that is left by an error counts too.
- `a poll computes the FCS after the unmask`: for a frame of each length and for the ACK of a TX, the
  value equals `wire.fcs`, and the ledger shows no access to the octets by it under the mask. A service
  that delivers into every free slot between the unmask and the FCS does not change it.
- `the STOP after an ACK keeps its limit`: from the constants, the sample limit equals the entry allowance,
  `T` + 192 + `L` is less than 312 µs, and ACK_TX_DONE of the shortest ACK lies beyond the sample limit.
  Then on the costed executor, for each row of the table of terminals: reasons 16 and 18 latched at each
  tick from the END on, 19 from the notify on for an ACK that the engine sealed, and ACK_TX_DONE at its
  time, found by the `.decision` sample, by the first poll of `wait_ack` and by the next interrupt after a
  tail of exactly `T`, with the END found by the `.service` and by the `.decision` sample. STOP comes
  before the time in that row, and `ack_sent` is false after an abort. Without an SFD there is no fault.
  The same, without reason 19, for a legacy frame, whose settlement enters A without a notify, with its bit
  on time and late, and for a `poll` and a call that find nothing in A. Reason 19 for an ACK with a CPU
  seal or without security, or for a legacy frame, faults with `producer_revocation`. Reason 7 in a
  coexistence image does not end A and issues no STOP. When it ends a `wait_ack` of Sleep, Disable, Deinit
  or a park, once or repeatedly, the wait goes on to the ACK's terminal, and the STOP after it keeps the
  time in its row. If no terminal comes, the fault comes at the deadline or cutoff that held before the
  break. A stall that takes the STOP to 128 µs after its sample still faults.
- `a frame that meets the STOP resets the radio once`: an SFD at each tick from the terminal to STOP, and
  at the first times of the table of terminals. If a sample in A or the final snapshot shows it, there is
  one `radio_timeout`, the received frame is delivered once, with `ack_sent` false after an abort, a TX in
  backoff or in Q ends `failed`, and after `enable` and a new receive request the next frame is received and
  ACKed. If STOP comes first, there is no fault. After ACK_TX_DONE the SFDs at 312 and 352 µs come after
  STOP.
- `every tail in A fits its limit`: over the costs of `portable_ack_costs.zig`, each entry of the code map,
  each call of table 4 in A, with the margin. A tail that counts from the check and one that counts from a
  later sample are judged apart, each against `T`. Each runs with no window and no queued TX, with a pending
  and with an open window, with a queued timed TX, and with a deadline that falls due in the section, and
  the reducer reads the clock no more often than the row allows.
- `every later sample in A keeps the sample limit`: the same states, up to the next sample and up to the
  first poll of `wait_ack`. The reducer reads no clock before either.
- `our ACK leaves the windows to its terminal`: a window's start and its end, each due in the section that
  enters A, in a later one, or not before the terminal. Nothing is armed and no window changes before the
  terminal, a level that is due is cleared once, and the terminal's service leaves the windows and the
  comparator as table 3 says.
- `what a call records during our ACK gets its deadline from the terminal`: `receive_at` and a timed
  `transmit` in A. If the TX's far stage passes before the terminal, the TX ends `missed`.
- `a section that launches an untimed TX fits its limit`: for a `transmit`, a slot that is due, and a retry
  after the watchdog's end of the ACK wait and after the MAC's own, with the work that falls due, the costs of
  the parts and of the whole section, with the margin, against the row of table 5. `a section that launches no
  TX fits its limit`: the same for the two parts of that row.
- `an ended window owes nothing once its last frame is answered`: a guard finds the frame while the service
  closes its window. No comparator is written between the check and the next sample.
- `an ACK without a counter spends none`, `the one parse accepts what wire.parse accepts` (every
  header form and every truncation of it), `an ACK built in place equals the shared builder's`, for
  every address form, level and IE.

The order test does not depend on costs, so a later change that puts work back before the notify fails
in the host tests of any machine.

Rejected:

- *A larger limit*, or notifying without the check: see above.
- *`E` for every sample.* A guard's sample can follow the service's by most of `E`, on top of the
  latency that `E` stands for, so an ACK would pass the check and leave late.
- *Withholding every ACK of a later sample.* Simple, but it drops ACKs that are provably on time.
- *The same date for the post-ACK STOP*, or `c` in its check. An abort that ends our ACK right after the
  notify is found by a later sample, so the settlement between the two would count towards the STOP's
  limit at run time. An ACK that was only lost would then end in `stop_unverified` and a radio reset. Without
  that, it resets the radio only if a frame meets the STOP (above).
- *A larger sample limit*, or none because the ACK is still on air: the ACK can be broken before its first
  octet, and the base check would then count on a terminal younger than it is.
- *One limit from `c` for the whole section.* A `poll` and a call take their second sample late in it, and
  an abort can be latched right after that one, so a time from `c` says nothing about its STOP.
- *The first SFD or preamble of any station as the limit of a tail.* There is no such time for a station
  that the frame did not hold off, and after a break the base check alone can last past the others.
- *A longer tail for one call*, such as 112 µs for `receive_at`. Its STOP after a broken ACK would come at
  the abort + 312 µs, just when a station whose CCA begins after the break has its SFD. Without the
  comparator arm the call fits in `T`.
- *Leaving the radio deadline out of the section that enters A only.* A level that is due then runs the same
  work in a later section of A, and a timed `transmit` or `receive_at` there arms the comparator in a tail
  that has no room for it.
- *Other code's 32 µs for a tail in A.* The tail holds a settlement and a flush, for a legacy frame as for
  an enhanced one, and does not fit.
- *A look in A, for the terminal of our ACK.* If it finds one, it needs one more service under the same
  mask, and a terminal right after the look still waits for the rest of the section.
- *One more turn of the service when the look finds an END.* It answers no sooner than the interrupt
  that is already pending, makes the mask longer, and needs a bound of its own.
- *A look with a clock read, to date the next sample from it.* A read costs 3.0 to 3.4 µs in every
  section. When the look shows RX_DONE its time is no bound, and when it does not, `E` is one.
- *A look between the stages of a tail.* It gives a later previous sample, so fewer ACKs are withheld,
  but every one needs a clock read. Shorter tails do the same for less.
- *An `E` that contains the longest tail.* `B` would leave nothing for the ACK step.
- *The CPU's cycle counter for the check.* It costs less than a SYSTIMER read, but the application may
  use or stop it, and a stopped counter reads as on time.
- *Preparing at RX_SFD.* It would move the key and the peer lookup out of the budget, but the SFD and
  the END of a short frame can be served together, and a mask can cover both for a longer one. The
  budget would have to hold without it, and it does.
- *Keeping the AES key loaded from the SFD on.* The foreground uses the same block.
- *Notify first, MIC after*, as the nRF driver does with its START. There the CPU knows how far the
  DMA has read; here it does not, and a failed MIC could no longer be withheld.
- *AES-DMA* for a few blocks: its descriptors and their setup cost more than the blocks.
- *TIMER1 before the notify.* A clock read, two fences and a read-back inside the budget, for a
  deadline that cannot be served before the notify in either order.
- *Notify in the batch, but first.* The batch exists to be complete before it runs. The parse, the copy
  and the publication would still precede it.

## Code map

- `drivers/src/ieee802154/keys.zig`: key slots, counters and the return rule, seal history,
  probing table (moved from nRF). `TxPlan.prepare_hashed` takes the port's SHA-256 for the payload
  digest, which every secured TX needs for the resend that may follow; the software hash, `prepare`'s,
  is most of the flash that a `transmit` from a cold cache would fetch. `TxPlan.hash_header` hashes a resend's header before the mask, and
  `admit_hashed` takes the hash if the key is still the same (proposal 17, "Room in the limits").
- `drivers/src/base/IEEE802154_Radio.zig`: the `tx_at_lateness_us` slot, implemented by both
  drivers and required by the OpenThread adapter (ieee802154-enhanced.md decision 6 and its
  consumer table), and the `tx_at_lead_us` slot, implemented by this driver alone and passed on by
  the adapter as the bus latency (decision 7 there).
- `port/espressif/esp/src/hal/radio/ieee802154/portable_enhanced.zig`: ACK build and seal, TX
  launch security, CSL phase, Q, windows, radio deadline. Called from Resolve.
- `port/espressif/esp/src/hal/radio/ieee802154/portable_core.zig`: `Tx.receive_after`, its
  application at the terminals, the pending-ACK test and the stale-arm test (proposal 15); the scan
  limit at admission (proposal 16), and the end time, highest level and restart of a scan in pieces.
  `reference_model.zig` and `portable_matrix.zig`: the same rules in the oracle.
- `port/espressif/esp/src/hal/radio/ieee802154/portable_ack_first.zig`: the ACK step of
  proposal 17: admission, the offsets parse, the source match over words, the build in place.
  `portable_enhanced.zig` has the TX side, `stage_and_verify` among it. `portable_core.zig`: `settle`
  calls the step and passes its outcome to `finish_data`; the clear mask that the outcome leaves to the
  settlement; the ACK DMA buffer's layout; the prepared words and
  valid bits of the source-match generations and, in the enhanced state, of the CSL and probing peers.
  `portable_mac.zig`: the register writes of the step, the clear of the sampled MAC latches, the raw
  ticks of the previous sample, the service's state, the date that `read` puts into the evidence,
  the recorded poll of `wait_park_progress`, the age check and the AES wipe. `portable_calls.zig`: the
  setters of the keys, CSL and probing prepare outside the mask, the peers' words included, and publish
  under it. `portable_core.zig:masked_text` is the section of every function that the driver runs under
  its mask only from a task; `masked_call` keeps its body out of the caller.
- `port/espressif/esp/src/hal/radio/ieee802154/portable_ack_bench.zig`: the holds, the forced
  notify and the readings of GAP-enhack and GAP-mask. Only an enhanced image whose root sets both
  `esp_ieee802154_launch_bench` and `esp_ieee802154_ack_bench` contains them.
- *Where a service starts*, with the opt-in. Each of these starts it once, after it has taken the mask
  and after any wait in which it gives the mask up (`wait_for_cleanup_locked`, the pause worker's
  wait):
  - `portable.zig`: `irq_entry`, before `dispatch_interrupt`; `init`, `deinit` and
    `PairRelease.close`; `enable_pair_checked`, `disable_pair_masked`; `park_for_peer`,
    `PeerPark.finish_with`; `dispatch_section`, `dispatch_pause`; `poll_section`, `rssi_masked`,
    `arm_status_masked`; `dispatch_echo_section`, the dispatch of `submit_tx` with an echo offer.
    `observe_masked` and `check_tx_section` take no sample and start none;
  - `portable_lifecycle.zig`: the two masked sections of `enable_checked`, `enable_running`, which
    answers an Enable outside D, and `disable_masked`, for the images without a pair. `enable_pair_startup` needs no start: its Enable runs in phase D, which samples
    nothing;
  - `ieee802154_pause.zig`: `Worker.next_locked`, after its wait loop and before `service_locked`. One
    turn can call `pause_sleep_locked` and `pause_resume_locked` under the same mask.

  Nothing below them starts one: not `dispatch_interrupt`, which `pause_resume_locked` and
  `bench_wait_owed_ack` also call under a mask already held, nor `State.dispatch`, `State.park`,
  `dispatch_locked` or `settle_locked`. The benches `bench_coex_break` and `bench_receive_pti` hold the
  mask around an ordinary entry. That entry starts the service, since nothing was sampled before it,
  and the second dispatch of `bench_coex_break` continues it. A start that is missing makes a bound too
  long; one too many makes it too short, which is the unsafe side.
- *Where a section ends with the last look*, with the opt-in: in the same section as each of these
  starts, on every way out, errors included, as the last act before the mask is given up. `rssi`,
  `arm_status`, `submit_tx`, the lifecycle calls, the park's and the pause's entries are among them, not
  only the interrupt, `poll` and `dispatch`. `Worker.next_locked` looks before it returns.
  `portable_mac.zig:end_service` is the look. The bench takes its reading just before it, so a reading of a
  tail lacks the look and the way out, which have a row of their own in table 5. `portable_ack_first.zig`
  keeps the state beside the time of the previous sample. A section that samples and does not look dates
  the next END too late, which is unsafe. The last act means after a client's callback too:
  `PeerPark.finish_with` and `park_for_peer` defer `end_peer_park`, which calls it, before they start the
  service. Their look is deferred ahead of `end_peer_park`, so that it runs after it, and only the
  release of the mask follows.
- `port/espressif/esp/src/hal/radio/ieee802154/portable_core.zig:call_inner` returns the event of a
  `poll` without its FCS in these images, and `portable.zig:poll` fills it in after the unmask.
  `finish_data` copies with `words.zig:copy` (proposal 17, "Less work under the mask").
- `port/espressif/esp/src/hal/radio/ieee802154/portable_ack_costs.zig`: the cost of each stage
  of the step for each chip and level, of the tails and gaps in A and of a section that launches an
  untimed TX, and the tests over them (proposal 17).
- `reference_model.zig`, `portable_matrix.zig`, `portable_fixture.zig`: the admission and the outcome
  as rules, the trace order, and a ledger of every executor call.
- `port/espressif/esp/src/hal/radio/ieee802154/portable_ack_witness.zig`: the comparison of the
  reducer and the batch, before the ACK step and at each of its calls, for the host executors.
- `port/espressif/esp/src/hal/radio/ieee802154/portable_timing.zig`: `rounded_symbols_us` takes a
  `u32`, for the end time of a scan (proposal 16), and the length of a piece.
- `port/espressif/esp/src/hal/radio/ieee802154/portable_assessment.zig`: the ED_SCAN_CFG write
  before every ED and CCA, with ED_SAMPLE_MODE in every build. A detection's length fits the 13 bits that the launch trace keeps of it.
- `port/espressif/esp/src/hal/radio/ieee802154/portable_calls.zig`: the driver's call table
  and the `TxRequest` translation, generic over the handle; `portable.zig` instantiates it (proposal
  16).
- `port/espressif/esp/src/hal/radio/ieee802154_pause.zig`, `association_episode.zig`: the owed idle
  RX of a TX that the pause's Sleep ended (proposal 15).
- `modules/openthread/src/radio_requirements.zig`: `required`, `required_calls` and their
  check, used by `radio.zig` and by the ports' tests (proposal 16).
- `port/espressif/esp/src/hal/radio/ieee802154/portable_entropy.zig`: `entropy_fill` and
  the entropy arm (proposal 10, table 4).
- `port/espressif/esp/src/hal/sha.zig:sha256_block`: one SHA-256 block over a caller's state.
- `port/espressif/esp/src/hal/ecc.zig:multiply`, `multiply_constant_latency`: the P-256
  multiply that a whole capability of the image's provider would run.
- `port/espressif/esp/src/hal/rng.zig`: `sar_entropy`, `hold_rf`, `release_rf` and
  `random_u32_checked`, behind `rng_sar_entropy`. The PHY bring-up and close
  functions of proposal 10's table call `hold_rf` and `release_rf`, behind the same option:
  `radio/osi.zig`, `radio/ble/esp32_c6.zig`, `radio/ieee802154/portable_variant.zig` and
  `radio/esp32_h2_bluetooth.zig`. The source check of proposal 10 is a host test in the port.
- `port/espressif/esp/src/hal/efuse.zig`: `MAC_EXT`, EUI-64.
- `modules/openthread/src/aes.zig`, `owner.zig`, `root.zig`, `build.zig`: fallible `.aes` hook,
  the `SarEntropy` hook type in `owner.zig` and the optional `Node.Init.sar_entropy` that
  `Node.init` calls around `otInstanceInit`, the unified image provider, the one ECP dispatcher
  and private software namespace, and the full SHA context bridge (OpenThread §5 migration).
- `examples/espressif/esp/src/openthread_cli.zig`: the image's `openthread_crypto` descriptor,
  passes `entropy_fill` as `.entropy` and
  `hal.rng.sar_entropy` as `.sar_entropy`; `examples/nordic/nrf5x/src/openthread_cli.zig` returns
  an error from its AES hook instead of panicking.
- `examples/shared/openthread_console.zig`: the command line that both examples put on their serial
  port.
- `port/espressif/esp/src/hal/radio/ieee802154.zig`: the legacy driver, which sends no enhanced ACK
  and uses no interrupt. Its `configure_security` and `ieee802154/header.zig:seal_software` secure
  its own TX, which `examples/espressif/esp/src/selftest_ieee802154_sec.zig` checks.

## Invariants

The invariants of [ieee802154-enhanced.md](ieee802154-enhanced.md#invariants) hold, with these
ESP forms:

- **No plaintext on air.** A secured frame's command is issued only after the engine registers read
  back as written and the staged header re-parses as the frame requires (levels 5–7), or after the
  CPU MIC is in the buffer (levels 1–3). An ACK is built in its DMA buffer with no staged image, so
  its notify needs the engine's read-back, or the MIC and a read that shows the engine off, and no
  second parse (proposal 17).
- **ACK first.** With the enhanced opt-in, nothing but the clear of the sampled MAC latches happens
  between the sample of a frame that wants an enhanced ACK and that ACK's notify, or the
  decision to withhold it: no publication, no copy of the frame, no timer, no wake and no action from
  the batch (proposal 17).
- **Cleared once.** Each latch of a sample is cleared once, by the ACK step or by the settlement. A
  latch that is set after the step's clear is still there for the next sample (proposal 17).
- **ACK on time.** An enhanced ACK is notified only if the age of its END is at most `B` (table 5):
  `(now − sample) + E` for the first sample of a masked service, `(now − previous sample or recorded
  poll) + L` for a later one. The date is fixed when the END is sampled. Otherwise the ACK is
  withheld. Its counter is reported either way.
- **No END waits unseen in the driver's own tail.** Every masked section that has sampled ends with one
  look at EVENT_STATUS while a receiver is live in R, Rw or B. An END that it finds is dated from the last
  sample, whatever masks lie between (proposal 17, "The last look").
- **No key left in the AES block.** Resolve wipes the AES key registers in the masked section that
  loaded them, whether the frame was sent, withheld or failed.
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
- **Explicit crypto recovery.** ESP images select `retry_software` in the common provider for
  accepted SHA/P-256 hardware faults on valid inputs, with intact checkpoints/inputs and completed
  cleanup. Invalid input and RNG failures propagate; ineligible capabilities select software
  before acceptance. Secret whole multiply is ineligible until it meets the common contract.
  Resolve's CPU AES path for levels 1–3 has no software fallback within its budget: a failure
  there withholds the ACK or fails the TX before any command (table 3).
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

These add rows and columns to the tables in esp-ieee802154.md (base) and, in coexistence images,
esp-ieee802154-coex.md (coex). Columns: D, I, R, B, A, C, T, W, M are the base phases; K exists
only in coexistence images; Rw is R with an open window; Q is the timed-TX-queued flag, set while
the MAC is in I, R, Rw or A. "Base" in a cell means the base table's cell for that row and column
(the coex cell in coexistence images); it is used only in the columns those tables define.

### 1. Phases

| Phase | Hardware doing | Entered by | Left by | Owner of the transition |
| --- | --- | --- | --- | --- |
| Q, timed TX queued (logical flag) | I, R, Rw or A as before; radio deadline armed, in A by the ACK's terminal | `transmit` with `tx_at_us` beyond the stage lead | Launch stage: go to C or T, or end `missed`; both resume an idle RX policy that Sleep suspended. Sleep, Disable, Deinit: end `aborted`. Fault: end `failed` with no retry, as esp-ieee802154.md C3 and `record_fault` end an admitted TX; Q holds no counter yet, so none is returned. A shared-reset park keeps Q (proposal 12) | Resolve; FG for explicit stops |
| Rw, R with an open window | RX on the window channel | The continuation, where it would otherwise choose I: the radio deadline at window start, the end of the operations a due window yielded to, or the rearm after a window frame, its ACK or an entropy arm. While Q is set, only the window that was open when Q was queued (proposal 7) | Window end (an SFD before it owns the frame to END and its ACK); the launch stage of Q; or any operation the window yields to (TX, scan, CCA, the entropy arm, a live receive request, idle RX, the post-poll response window), after which the window stays due and resumes for what remains | Resolve |
| A, enhanced | MAC times and sends the ACK whose notify was written before the phase began | The outcome `notified` of the ACK step on an eligible version-2 RX_DONE (proposal 17). `unanswered` and `withheld` never enter A: they retire the MAC's wait by STOP | ACK done, engine refusal (reason 19), or the base ACK failures | Resolve |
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
| TX seal history, sent header | Resolve at the launch command | `transmit` admission, `poll` | mask; SHA-256 digest of the payload computed in FG before the mask, by the SHA block, or by `std.crypto` if that times out |
| MAC security engine registers | Resolve only | MAC on air | mask; read back before the command; every `tx_security_en` clear read back, a failed clear faults. A TX clears the engine before it seals. The ACK step never clears it: it reads back the whole set at levels 5–7 and reads the engine off otherwise; the settlement clears it for a withheld ACK |
| Outgoing ACK DMA buffer | the ACK step, in place, while the buffer is not live (proposal 17) | MAC, from the notify to the ACK's verified retirement | mask; fence before the notify; `own_ack_dma_live`, which the settlement sets first on `notified` |
| Sampled MAC latches in EVENT_STATUS | cleared by the ACK step if it reached step 10, otherwise by the settlement (proposal 17) | every sample | mask; the outcome names who cleared |
| Raw ticks of the previous sample, service state (*first*, *later*, *carried*) | the executor at each latch sample, and `wait_park_progress` at each poll without RX_DONE; *first* is set where a service starts, unless it is carried (code map); *carried* is set by the last look and ended by the next sample or recorded poll | the next `read`, which turns them into the date in its evidence before it stores its own ticks | mask; the state outlives the section only as *carried* or for the next start to replace |
| Octets of a polled frame, for their FCS | the settlement, before the event is queued | `poll`, after the unmask | the borrow: the slot is the caller's until its next `poll` |
| Date of the sample's END, raw ticks | `read`, in the evidence | the age check of the ACK step | the evidence of one sample |
| Outcome of the ACK step | the ACK step | `settle` of the same sample | a value on the stack; it does not outlive the settlement |
| Prepared address words and valid bits: source match, probing and CSL peers | their setters; the source-match words with their settings generation, the peers' words in the ESP reducer after the shared state has changed; Deinit wipes the peers' words | the ACK step | mask; the pinned generation |
| AES block | `hal.aes` (FG: OpenThread, BLE SMP); Resolve (levels 1–3 ACK and TX) | same | mask per block; each masked section loads its own key and clears it, in RAM code. Resolve does so on every path that loaded its key; the ACK step does it after the notify or the decision to withhold |
| SHA block | `hal.sha` (FG only): the OpenThread provider's SHA adapter, and `transmit` for the seal history | FG | mask per block, in RAM code, which loads the state and reads it back; state lives in the caller's context, so the callers can alternate at any block |
| ECC block | `hal.ecc` (FG only) | FG | owner flag; a second caller gets `Busy` and the software path; interrupts stay enabled while it computes |
| TIMER0 | Resolve: backoff, response cutoff, or timed launch | Resolve | one role at a time; table 7 |
| TIMER1 | Resolve: terminal watchdog, STOP | Resolve | base rules; table 7 adds the timed-launch arm point |
| Radio deadline (SYSTIMER comparator, its source on slot 29) | Resolve; Enable maps, teardown unmaps | Resolve | mask; earliest live deadline |
| Windows (current, next) | `receive_at`; Resolve retires | Resolve | mask; absolute µs |
| `tx.receive_after` (field of the admitted TX, in Q of the queued one) | `transmit` at admission; cleared by `sleep`, `disable`, `deinit`, `set_rx_on_when_idle` before they settle, and by a fault; ends with the TX | Resolve at the TX terminal, which then writes the persistent RX channel, the requested idle RX and the idle policy of all three generations | mask |
| SAR ADC entropy source | `hal.rng.sar_entropy`: `Node.init` on (only with RF not held) and off; `entropy_fill` on and off around one draw in D; `hal.rng.hold_rf` off | `entropy_fill` | mask: the on switch shares a masked section with the RF-held check; each word's read shares one with its checks (source on, RF not held, settle time passed); with `rng_sar_entropy`, `hal.adc` refuses the SAR ADC while the source is on |
| RF holds (one per PHY user) | `hal.rng.hold_rf` first in every PHY bring-up function, `hal.rng.release_rf` after the paired close (proposal 10) | `sar_entropy(true)`, the SAR read check | mask: a hold is set in the same masked section that switches the SAR source off, before the user's first regi2c or PHY-blob access, and never gates a clock a PHY or `hal.adc` holds; the port's source check enforces the call sites |
| Entropy arm, its start time | `entropy_fill` admits it and records the start at the ED command; Resolve services its terminal | `entropy_fill`'s per-read check | as `energy_scan` (base); one foreground context, with the association pause permitted to STOP an arm from an interrupt; the check reads the phase, the clock and EVENT_STATUS in the word's masked read section |
| Crypto provider | image root, one immutable descriptor | every Mbed TLS context in image | comptime capabilities/policy; hash contexts own runtime state |

### 3. Events × phases

"Return" means return the counter under proposal 3's rule. A cell that names a base cell applies it
unchanged.

| Event | D | I | R | Rw | Q | B | A | C | T | W | M | K |
| --- | --- | --- | --- | --- | --- | --- | --- | --- | --- | --- | --- | --- |
| Radio deadline, far stage | stale: teardown disarmed it; clear the latch | impossible without Q | impossible without Q | impossible without Q | launch stage (proposal 6): retire the I, R or Rw owner (quiet RX: STOP; owned frame: a complete one is delivered unACKed, an incomplete one is `rx_error.aborted`; an open window stays due and, unless the policy calls for idle RX, resumes for what remains after the TX); resume a suspended idle RX policy; then the timed-launch call: armed (C or T); refused in steps 1–2, `missed` and return; or stopped by the skew check, `missed` with the counter spent, unless it settles as a busy CCA (proposal 6) | impossible: `transmit` is Busy in B and untimed `transmit` is Busy in Q | with Q: finish the ACK first; a later service clears the level, once, and marks the TX late. The ACK's terminal decides: after the launch tick minus the stage lead, `missed` and nothing taken, and a suspended idle RX policy resumes (proposal 17, "The radio deadline in A") | impossible (as B) | impossible (as B) | impossible (as B) | `energy_scan` and `cca` are Busy in Q, and a scan leaves no gap for a launch between its pieces; an entropy arm admitted in Q (table 4) ends first, and if its terminal comes after the launch tick minus the stage lead, as A | impossible: K follows a C/T break, never coexists with Q |
| Radio deadline, window start | stale: Disable cancels windows; clear the latch | open RX on the window channel: Rw | record as due; R keeps its channel and intent (idle RX, explicit request, response window or owned frame win); the continuation opens the window when R's intent ends, if it is still due | successor's start, less the open lead: the successor takes over (proposal 7, "Handover"); on the same channel the arm is kept, otherwise retune: the retune retires the quiet arm first, so a successor on another channel opens up to about 80 µs (the owner retirement of table 5's stage work) later than it would without an owner; a window frame that owns the radio finishes to END and ACK first | record as due: with no open Rw it becomes the current window but stays closed until the timed TX ends; a successor of an open Rw stays recorded as the next while the open Rw keeps its own end, and becomes current, still closed, at that end | record as due; the continuation after the operation opens it if still due | a later service clears the level, once; the ACK's terminal records the window as due and opens it as B | record as due, as B | record as due, as B | record as due, as B | record as due, as B | record as due; the continuation after K opens it if still due |
| Radio deadline, window end | stale; clear | drop the record | drop the record (the window yielded throughout) | close unless an SFD latched by the close's guard sample owns the frame (then END and ACK first, or its rejection), even one after the window end (proposal 7); the continuation then serves the next due window or I | as the underlying I, R or Rw; a due successor stays closed while Q is set | drop the record | an owned window frame's ACK finishes under the base A rules; a later service clears the level, once, and the ACK's terminal drops the record | drop the record | drop the record | drop the record | drop the record | drop the record |
| RX_DONE, version 2, ACK wanted | base (stale) | base (stale) | the ACK step first: build, seal, check the END's age against the budget, notify or withhold; then settle with its outcome (proposal 17). In a snapshot after STOP: no step, delivered unACKed | as R | as R if the longest ACK ends before the launch tick minus the stage lead; else deliver unACKed. A legacy ACK, which the hardware sends with no build, is never cut: it still goes through A, and the far-stage A cell applies | as R | base (fault on the retiring arm) | base (stale) | base (stale) | match as enhanced ACK | base (stale) | base K rule |
| RX_DONE in the driver's own tail, after a service's last sample | stale; no look, the MAC's clock can be off | stale; no look | the last look carries the service; the next sample is dated from the last one and decides as the row above | as R | the underlying phase's cell | as R | impossible: no receiver is live before the ACK's terminal | stale; no look | stale; no look | no look; the base watchdog bounds the wait, and no ACK of ours depends on it | stale; no look | stale; no look |
| ACK terminal in the driver's own tail | impossible | impossible | impossible | impossible | as the underlying phase | impossible | no look; the next entry serves it. The tail is at most 96 µs from the last sample or the ACK step's check (proposal 17, "The STOP after an ACK"). An SFD latched before STOP faults with `radio_timeout` ("A frame that meets the STOP" there) | impossible | impossible | impossible | impossible | impossible |
| TIMER0 overflow | base | base | base (response cutoff role) | base R cell | base cell of the underlying phase; the launch role is not armed before the launch stage | base (backoff role) | base | timed: MAC has started CCA→TX; await SFD as untimed (a skew-stopped launch's overflow was acknowledged by the timed-launch call and never reaches this row). Untimed: base | timed: MAC has started TX; await SFD as untimed (as C for a skew-stopped launch). Untimed: base | base | base | base K rule |
| Busy CCA | base (stale) | base (stale) | base (stale) | base R cell | impossible (no CCA before launch) | base | base | timed: return, `channel_access_failure`, no backoff. Untimed: return, then base | impossible | base | base | base K rule |
| TX terminal with `receive_after` (proposal 15) | impossible: a fault clears the flag before D | impossible without Q | impossible without Q | impossible without Q | `missed`: apply; keep a quiet ordinary arm on the TX channel, retire any other quiet arm and start idle RX, after the RX break hold if one runs or is owed; an owned frame and its ACK finish first. `failed` before the launch command: the owner is already retired; apply. `aborted`: no | `channel_access_failure` on an exhausted backoff: a frame that owns the arm and its ACK finish first; then apply. If a live reason 7 break ends that frame, apply, then the RX break hold, then idle RX. `aborted`: no | with Q: the ACK finishes; the late TX ends `missed`; apply, then idle RX. With an exhausted backoff: `channel_access_failure` after the ACK; apply, then idle RX. A reason 7 break in A starts no hold. `aborted`: no | busy CCA with no budget left, `failed`, or `missed` (skew stop, or a park without evidence): apply; idle RX after the producer is quiet. `aborted`: no | `sent`, `failed`, or `missed` as in C: apply; idle RX after the producer is quiet. `aborted`: no | `acked`: apply; no response window opens. `no_ack` after the last retry, or because a Close ended the wait: apply if the flag is still set. `aborted`, a Close or park while a settled no-ACK waits to retry: no | with Q: the entropy arm ends first; the late TX ends `missed`; apply. `aborted`: no | impossible: the break's terminal was published, and the flag applied, when K began; idle RX starts when K ends |
| TX_ABORT 19, `TX_SECURITY_ERROR` | stale | stale | stale | stale | stale | stale | stale | `failed`, no retry; counter spent and reported, never returned; reason kept | as C | fault: the engine has no work after TX_DONE | stale | fault: base K rule for a foreign reason |
| RX_ABORT 19, `ENHACK_SECURITY_ERROR` | stale | stale | co-latched with a completed ACK-eligible v2 RX_DONE: as A; otherwise fault | as R | as the underlying phase | as R | an ACK that the engine sealed is not sent: deliver with `ack_sent` false, the counter it took reported spent; engine off after retirement; no fault. Any other ACK: fault | base RX_ABORT fault | base RX_ABORT fault | base RX_ABORT fault | base RX_ABORT fault | fault |
| Engine read-back mismatch at an ACK or a launch command; DMA read-back mismatch at a launch command | impossible (engine programmed only at a launch command or ACK build) | impossible | in the ACK step: `withheld`; deliver with `ack_sent` false; counter reported | as R | launch stage: `failed` before any command; return. In the ACK step: as R | as R | impossible: the notify is already written | untimed launch command: `failed`; return | as C | impossible | impossible | impossible |
| AES block `Timeout` in Resolve's levels 1–3 seal (`ack_aes.zig`) | impossible (Resolve seals only at an ACK build or launch command) | impossible | in the ACK step: `withheld`, key wiped; deliver with `ack_sent` false; counter reported | as R | launch stage: `failed` before any command; return. In the ACK step: as R | as R | impossible: the MIC precedes the notify | untimed launch command: `failed` before any command; return | as C | impossible | impossible | impossible |
| ED_DONE, or RX_ABORT (reason ED_ABORT or ED_COEX_REJECT), of the entropy arm | impossible (the arm runs in M) | impossible | impossible | impossible | impossible | impossible | impossible | impossible | impossible | impossible | keep the checked words and use proposal 10's outcome table. Driver STOP ends the arm without charge. A fault re-applies the D cell | impossible (K follows a TX break, never an ED; an ED refusal ends M as Aborted) |
| TX_ABORT 18, coex break | coex | coex | coex | coex R cell | coex cell of the underlying phase | coex | coex | timed or untimed: coex Break TX and K; a timed one is never `missed` (proposal 12), its counter spent and reported | as C | coex | coex | coex |
| Fault at any site (C1 on `now1` or `now2` included) | base (Disable has already cancelled windows) | base; cancels both windows | base; cancels both windows | base R cell; cancels both windows | ends the queued TX `failed`, no counter taken; then the underlying phase's cell in this row | base; cancels both windows | base; cancels both windows | timed, C1 on `now1` inside the timed-launch call: the call disables the route and refuses; `failed`, counter returned (a refusal before the command, C3). Timed, after the TIMER0 start write and before TX SFD evidence: `record_fault` queues the TIMER0 stop and the route disable before its isolate, with no overflow latch read; `failed`, no retry, counter spent (C3). Untimed: base. Either way cancels both windows | as C | base; cancels both windows | base; cancels both windows | base K rule; cancels both windows |
| Shared-reset park | coex | coex | coex R cell; proposal 12 | coex R cell; the window stays due (proposal 12) | Q kept; a far stage due in the park runs after restore (proposal 12) | coex | coex | timed, before TX SFD evidence: TIMER0 stopped and the route disabled, then retired as untimed; `missed` without SFD or TX_DONE evidence, counter spent unless settled as a busy CCA (proposal 6). Untimed: coex | as C | coex | coex | coex |
| PTI at an arm | no writes | RX-AT MIDDLE before a window's RX_START | LOW (coex); R is never retuned into Rw, and the continuation that opens a due window after R writes RX-AT MIDDLE before its RX_START | RX-AT MIDDLE kept to the window end, or until an operation the window yields to arms at its own scene | no change until the launch stage, which writes TX-AT MIDDLE before enabling the TIMER0 route | LOW (coex) | ACK MIDDLE (coex) | timed: TX-AT MIDDLE before the route; untimed: MIDDLE (coex) | as C | coex | coex | coex K rule; restore the saved scene |
| Deadline latched at a foreground handoff | stale; clear | Resolve services it before the call's commitment | as I | as I | as I: on a commitment handoff the launch may have happened, and the call then sees C or T; on a Close handoff (sleep, disable, deinit) the deadline is serviced without a launch stage and Q ends `aborted` | as I | as I | as I | as I | as I | as I | after K retires |

### 4. Entry points × phases

| Call | D | I | R | Rw | Q | B | A | C | T | W | M | K |
| --- | --- | --- | --- | --- | --- | --- | --- | --- | --- | --- | --- | --- |
| `Radio.init` | base | base | base | Busy | Busy | base | base | base | base | base | base | base |
| `Radio.deinit`, `disable`; each clears `receive_after` first | base (Disable has already cancelled windows) | base; cancels windows | base; cancels windows | base R cell; cancels both windows | Close ends the queued TX `aborted`, then the underlying phase's cell in this row | base; cancels windows | base; cancels windows | base; cancels windows; a timed C before TX SFD evidence: TIMER0 stopped and the route disabled before the base STOP; `aborted`, counter spent (proposal 6, "Ending a timed launch") | as C | base; cancels windows | base; cancels windows | base; cancels windows |
| `enable` | base | base | base | base R cell | base cell of the underlying phase | base | base | base | base | base | base | base |
| `sleep`; clears `receive_after` first, unless it is the association pause's (proposal 15) | base | base; a window whose start has not been reached is kept, one already recorded as due included | base; kept | base R cell: ends a window whose start is reached, a next one that Q held closed included, and keeps every other; the continuation opens a kept one that is already due again | ends the queued TX `aborted`, then the underlying phase's cell in this row | base; kept | base; kept | base; kept; a timed C before TX SFD evidence: TIMER0 stopped and the route disabled before the base STOP; `aborted`, counter spent | as C | base; kept | base; kept | base; kept |
| `receive` | base | base | base | base R cell: the live request takes precedence, so a quiet window arm retunes to the request's channel (R) and a window frame that owns the radio finishes first; the window stays due and resumes for what remains after the request ends | Busy | base | base | base | base | base | base | base |
| `receive_at` | InvalidState | record | record | record the successor | record; the window stays closed until the timed TX ends | record | record; the ACK's terminal arms the radio deadline | record | record | record | record | run after masked recovery |
| `transmit`, untimed, with or without `receive_after` | base | base | base | base R cell; the window yields and stays due. With the idle RX policy true, which `receive_after` makes it, the TX ends in idle RX; else the window resumes for what remains | Busy | base | base | base | base | base | base | base |
| `transmit`, timed, with or without `receive_after` | InvalidState | Q, or the launch stage if within the stage lead; a suspended idle RX policy stays suspended in Q | Q; keeps receiving | Q; the open window keeps listening until the launch stage or its own end. After the TX as untimed | Busy | Busy | Q; the ACK finishes first, and its terminal arms the radio deadline | Busy | Busy | Busy | Busy | run after masked recovery |
| `energy_scan` (up to 65,535,000 µs, proposal 16), `cca` | base | base | base | base R cell; the window yields and resumes for what remains after the measurement | Busy | base | base | base | base | base | base | base |
| `rssi` | base | base | base | base R cell | base cell of the underlying phase | base | base | base | base | base | base | base |
| `entropy_fill` (port; the `.entropy` hook) | SAR read if `Node.init` has switched the source on; else with RF not held and the SAR ADC free, SAR on for this draw; else take the RF lease as Enable does, run the arm, release as Disable does | run the arm, then I | quiet: run the arm, then R resumes; owned frame: wait | as R: quiet: run the arm, then the window resumes for what remains; a window frame that owns the radio: wait | the underlying phase's cell, the arm admitted only if its terminal comes before the launch tick minus the stage lead; else wait for the launch to finish | wait | wait | wait | wait | wait | wait | wait for K to retire |
| observation group, `Radio.ieee802154_radio`, `fault_pending`, `poll`, `set_notify` | base | base | base | base R cell | base cell of the underlying phase | base | base | base | base | base | base | base |
| settings setters except `set_rx_on_when_idle(false)`, of which `set_rx_on_when_idle(true)` clears `receive_after` first, so that idle RX after the TX is on the persistent RX channel; `set_accept_unaddressed` as `set_pan_coordinator` | base | base | base | base R cell; `set_rx_on_when_idle(true)` makes idle RX win, so a quiet window arm retunes to the idle channel (R), and the window resumes for what remains if idle RX is later turned off; while a window frame owns the radio it applies after that frame | the underlying phase's cell in this row, so idle RX also wins over the window that Q keeps open | base | base; an ACK sent from a window arm is not idle RX, so `set_rx_on_when_idle(true)` still applies after it | base | base | base | base | base |
| `set_rx_on_when_idle(false)`; clears `receive_after` first, also with the policy already false | base | base | base | the window stays open to its end | closes idle RX, keeps the queued TX | base | base | base | base | base | base | base |
| source-match calls | base | base | base | base R cell | base cell of the underlying phase | base | base | base | base | base | base | base |
| key, CSL and probing setters, `clock_accuracy`, `tx_at_lateness_us`, `tx_at_lead_us` | run | run | run | run | run; the launch stage uses the slot as it is then | run | run; the ACK in progress keeps its key, its counter and its CSL phase | run; the attempt in progress keeps its key | as C | as C | run | run after masked recovery |
| `set_alternate_short_address`, `set_deliver_bad_fcs` (null) | Unsupported | Unsupported | Unsupported | Unsupported | Unsupported | Unsupported | Unsupported | Unsupported | Unsupported | Unsupported | Unsupported | Unsupported |
| blocking wrappers | base | base | base | run; the wrapped call's Rw cell applies | run; the wrapped call's Q cell applies, Busy retried to the deadline | base | base | base | base | base | base | base |

Outside the qualified CPU clock and build (proposal 6), `receive_at`, `set_csl`,
`set_csl_sample_time`, `tx_at_lateness_us`, `tx_at_lead_us` and a timed `transmit` are `Unsupported` in every phase, and
phases Q and Rw do not exist. `Radio.init` in D reads the clock that decides it. Before `init` the
handle reports no timed operation and refuses them the same way.

With the opt-in, every call of this table that samples ends its masked section with the last look, in
each phase with a receiver live in R, Rw or B (proposal 17); in the others it reads nothing. `poll`
computes the FCS of its event after that, unmasked, in every phase. A call that only observes, or is
refused before its first sample, does not look and leaves a carried service as it is.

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
| END to service sample, `E` | 64 µs design allowance, the post-ACK ISR entry allowance (`ack_stop_irq_entry_budget_us`) applied to RX_DONE | esp-ieee802154.md table 5; `bench_sfd_service_latency` qualifies it for masks of other code up to 32 µs with competing interrupts. Nothing enforces that limit at run time (proposal 17, "What `E` rests on") | ACK budget check, for the first sample of a masked service only |
| Sample allowance `L` | 8 µs: from a sample's read of EVENT_STATUS to the time it carries | margin rule on two status reads and one clock read, of which the clock read takes 3.0 µs (C6) or 3.4 µs (H2). The status reads are an estimate until GAP-enhack reads the whole | ACK budget check, for every later sample of the service, from the previous sample or recorded poll |
| ACK budget `B` | `192 µs − setup lead − guard`; provisional setup lead 48 µs and guard 16 µs on both chips, giving `B = 128 µs` | esp-ieee802154.md table 5, "Immediate ACK and Pending"; GAP-enhack qualifies the lead and guard. `E` already includes RX_DONE lag | notify only if the END's age is at most `B`, compared in raw ticks: at most 64 µs from the first sample of a service to the check, or at most `B − L` = 120 µs from the previous sample or recorded poll |
| Enhanced ACK: service sample to notify | at most 58.1 µs as read on the board, 64 µs with the margin | GAP-enhack `ack_time_l<n>`: the slowest is level 3, 44.9 µs (C6) and 49.0 µs (H2), with the margin 49.4 and 53.9 µs; levels 5–7 take at most 38.4 and 39.7 µs. The stages in the table "The ACK step" below are estimates from an instruction-timing emulation of the driver | the check above; `portable_ack_costs.zig` |
| Sample limit in A: from the ACK step's check, or from a sample, to the next sample's read of EVENT_STATUS | 64 µs, a budget | proposal 17, "The STOP after an ACK": the age of a terminal that the base STOP check counts on (`ack_stop_irq_entry_budget_us`). The clock read of that sample comes at most `L` later and is not in the limit. GAP-enhack `stop_sample_gaps` reads it. Estimates from an instruction-timing emulation of the driver, scaled to the board, for the longest frame, with the margin: to the next sample at most 54.7 µs (C6) and 51.3 µs (H2), also from a guard that finds the END while its service closes an ended window; to the first poll of `wait_ack` in a Sleep or a Disable 57.8 and 53.6 µs. Another recorded or open window and a queued timed TX do not lengthen either | the STOP after an ACK that a break or the engine ends, when a sample of the same section finds it. A longer reading shortens the settlement; the limit does not move |
| Tail in A, `T`: the last sample, or the ACK step's check if later, to the unmask | 96 µs, a budget; at most 312 − 192 − `L` = 112 µs | proposal 17, "The STOP after an ACK": STOP comes before the SFD of a station whose CCA begins after the terminal, 312 µs as measured on an nRF52840 (ieee802154-enhanced.md table 5). It does not keep out every SFD. GAP-enhack `stop_sample_gaps` reads it for each way a section ends in A. Estimates as in the row above, with the margin. From the check, when the `.decision` sample of a call finds the END: at most 81.2 µs (C6) and 73.0 µs (H2), for the resend of a secured frame as a timed TX; `receive_at` 74.1 and 69.3 µs. From a sample: at most 67.9 and 60.8 µs. An interrupt: 54.0 and 50.0 µs from the check | the STOP after an ACK whose terminal comes after the section's last sample |
| Last look to the unmask, the driver's part | 4 µs | the look, the state's write and the mask's restore; an estimate until GAP-mask reads it. An END in it is served at the unmask, so it does not add to a section of other code. After an interrupt the vector table's exit follows it under the mask: both together stay within 32 µs, as a section of other code | `E` |
| Open tail and entry | 66 µs = `B` − `L` − 53.9 for a `poll` with nothing to deliver, which every ACK then follows in time; no limit for any other, whose ACK is withheld if it comes later | the ACK step of level 3 with the margin, above. The empty `poll`, by the emulation and with the margin: at most 59.3 µs (C6) and 56.4 µs (H2), with a window recorded | how many ACKs the driver withholds, not whether one is late. GAP-mask reads the tail |
| Masked section of an interrupt, a `poll` or a call that launches no TX, first sample to unmask | 448 µs: 252 for its own work and 196 for what falls due in it | the first part is the timed launch section below, which GAP-launch qualifies beside an active partner. By the emulation, with the margin, the slowest is a change of the source match, 240.7 µs (C6) and 236.7 µs (H2) with no window recorded. The second part is a window that ends while the next one, on another channel, is due: at most 187.3 and 195.7 µs more. The whole is then 428.0 and 432.4 µs. The mask starts up to 10 µs before the first sample. Sums of the slowest separate readings, `.service` to `.decision` and last sample to unmask: `poll` 192.3 µs (H2) and 207.0 µs (C6) with the FCS under the mask, a call 179.9 and 208.9 µs, with the margin at most 229.8 µs. The two parts need not come from one section, so each sum is an upper bound of what was read, and the second sample of a `poll` that arms RX is not in it | the latency of every other interrupt of the image |
| Any masked section that launches an untimed TX, first sample to unmask: a `transmit`, or an interrupt, a `poll` or another call that finds a backoff slot or a retry without CSMA/CA due, or whose slot falls due before it listens again. Also a `transmit` that arms its backoff | 672 µs: 432 to the clock sample that arms the watchdog, 148 for the steps after it, 64 for the preparation lead and 28 from the command to the unmask. A CSL frame: 746 µs, with the two passes of 64 + 5 µs of the untimed command delay | margin rule on the first and the last part of a `transmit` in whose section an open window ends and the next one, on another channel, is due: 358.9 µs (C6) and 359.4 µs (H2), with the margin 394.8 and 395.4 µs; 22.1 and 21.8 µs, with it 24.3 and 24.0 µs. The other two are the rows below. A slot or a retry does some of the first part after the command; its two parts come to at most 254.6 and 280.2 µs together, within the 460 µs of the two. All of it is an estimate from the emulation, which GAP-mask settles. For a frame of full length at security level 3, sealed by the CPU, with a CSL IE, the whole section with the wait for its command comes to at most 549.1 µs (C6, one pass) and 653.1 µs (H2, two passes) with the margin when `transmit` launches at once, to 385.3 and 520.9 µs at a slot, and to 369.3 and 476.2 µs for a retry. A `transmit` that arms its backoff takes at most 468.2 and 474.1 µs. When the slot falls due before a section listens again, the launch replaces that RX start and has no arm to retire. The section then takes at most the longest one that launches nothing, the row above, the part of a slot's section that begins at the watchdog's sample, and 32 µs for the check, the TIMER0 stop and that sample. `portable_ack_costs.zig` checks that sum against the limit | the latency of every other interrupt of the image, and nothing else (proposal 17, "The time under the mask") |
| Foreground masked sections this design adds: `hal.aes.crypt` per OpenThread block (clock, reset, key load, one block), `hal.sha` per block. With them the driver's sections that take no sample, except those that begin with neither a live receiver nor an ACK of ours (Enable, Deinit after Disable) | 32 µs each | the mask length that `bench_sfd_service_latency` qualifies; GAP-mask reads them, the HAL's two from inside the mask: with the margin a block of AES takes 7.4 µs (C6) and 11.0 µs (H2), a block of SHA 9.7 and 14.6 µs. The driver's own, by the emulation and with the margin, take at most 14.0 µs (C6) and 8.9 µs (H2) | `E` and the post-ACK entry allowance. A section that is longer needs that bench extended to it before `E` is relied on. The driver's tails need no such bound: the last look covers an open one, the row above on `T` limits one in A, and the rest hold neither an END nor a terminal of ours (proposal 17, "Which tails matter") |
| Masked section of an entropy read on either path (check, one word, check) | no limit. The whole read, of which the section is a part, takes at most 102.4 µs (C6) and 211.8 µs (H2) from the SAR source, 96.1 and 177.2 µs from the arm | measured with the flash cache empty; GAP-mask reads the section alone | the length of the mask, without a limit. No receiver is armed during a read whose word counts: the SAR source runs only with RF not held, and the arm is an energy detection. If the arm ends before the masked read, the interrupt can arm RX again. The read then rejects the word, so a receiver can be armed during a rejected read. No frame ends during it: the draw looks at the arm just before each read, so RX_START comes after that look, and the shortest frame that wants an ACK ends 416 µs after RX_START at the earliest (proposal 17, "Which tails matter"), when the whole read is over. This does not hold if a task or a long interrupt runs between the look and the masked section. The section then counts as one of the application's (proposal 17, "What `E` rests on"). A queued launch does not wait for an entropy read either, because the arm is admitted only if it ends before the stage (table 4). It delays the other interrupts of the image |
| Launch-command work in Resolve: counter, CSL IE, engine setup and read-back, DMA copy and read-back; levels 1–3 CPU MIC over the frame; for a CSL launch, the masked wait for `T` | untimed: the untimed command delay below, up to 286 µs with a second pass. Timed: the stage lead without its service latency, up to 252 µs | the rows below; GAP-launch, GAP-mic | the length of the mask. No receiver is armed from the retirement to the command, so no received frame waits for service and `E` does not depend on this section. `bench_sfd_service_latency` need not cover it. The section delays every other interrupt of the image: a pair image's run shows whether the partner bears it (GAP-launch). `transmit_security` is cleared if a budget is exceeded, after step 3 for GAP-launch and after step 4 for GAP-mic |
| Preparation lead | 64 µs for every frame | margin rule on the longest frame with a CSL IE at every security level. The CPU seal of levels 1–3 is slowest: 44.2 µs (C6 at 80 MHz) and 52.9 µs (H2), with the margin 58.2 µs. The MAC engine's levels take at most 22.4 µs. The rule alone would allow 60 µs; the 4 µs above it cost only that much masked wait or listening time for each launch | proposal 5; stage lead; untimed command delay |
| Untimed command delay | 286 µs from the clock sample that arms the watchdog to the command: 148 for the steps before the first pass's sample, and two passes of 64 + 5 µs, the preparation lead and the command tolerance | margin rule on the steps, 129 µs at most, on the H2, a reading that also has the end of the retirement in it, so an upper bound. They are the event flush, the timer and the MAC configuration, all from RAM and after a retirement (proposal 5, "Watchdog"), so neither a pair image's cache misses nor its break recovery count here | the launch reserve of table 7; the backoff (proposal 5) |
| Qualified CPU clock and build | C6: 80 MHz or more without coexistence; 160 MHz with Wi-Fi or BLE, not offered with both. H2: 96 MHz without coexistence, none with it. HAL built ReleaseSmall, without the first-fault record. The rows below that are CPU work hold there and nowhere else | the slowest clock of each chip gives the slowest readings; proposal 6 says what a faster C6 has to check | `transmit_timing` and `receive_timing`, and the slots that go with them |
| Launch offset, tick to end of SFD at a receiver's latch | C6: direct 253 µs, CCA→TX 478 µs. H2: direct 256 µs (derived), CCA→TX 482 µs | measured by GAP-launch: the lowest lower end of the interval for the SFD at the peer, on the DUT's RX latch, over all launches, rounded down (C6 253.6 and 479.0 µs less a margin of at most 1 µs; H2 482.8 µs for CCA→TX). H2 direct is that last value less 225.8 µs, the largest measured difference between the modes. The offset lies 2.9 to 3.9 µs below the middle of the command-to-SFD time. It contains the ordinary start delay and the RX latch delay. ESP-IDF subtracts 98 and 256 µs from the same kind of target (`ieee802154_transmit_at`); against this measurement that sends the SFD about 155 µs (direct) and 220 µs (CCA→TX) late | launch tick |
| Command to end of SFD at the antenna | C6: direct 237 µs, CCA→TX 463 µs. H2: direct 242 µs, CCA→TX 467 µs; error ±19 µs | middle of the times read at the TX latch (218, 444; 223, 448 µs) and at the RX latch (256, 481; 260, 485 µs); H2 direct is derived as the offset is; assumes that the antenna lies between them | `tx_csl_reference`, timed and untimed, plus the 32 µs PHR |
| Untimed command tolerance | 5 µs (`tx_command_late_tolerance_us`) | the wait for `T` polls the clock. One read takes 3.0 µs (C6) or 3.4 µs (H2) at the qualified clock, so the first sample after `T` can come later than `T` by that time and the loop's own. With the margin that is 3.8 µs, plus under 1 µs for the whole-microsecond compare. A tolerance below that would refuse undisturbed commands. It is rounded up to a whole microsecond, not to a multiple of 4: the compare works in whole microseconds, and every microsecond of tolerance is an error of the CSL phase in the frame | proposal 5; its error is small against the CSL unit |
| TIMER0 start skew `S` | 9 µs: the largest `now2 − floor(now1)` that the skew check accepts, compared in 1/16 µs ticks | undisturbed launches read at most 6.3 µs (C6) and 7.2 µs (H2), the floor included; with the margin 7.9 µs. The upper limit is the reporting unit (proposal 6). Pair images at 160 MHz read less | the skew check; `tx_at_lateness_us` declares `S` + 1 = 10 µs |
| Launch margin `M` | 8 µs: from TIMER0's start write to the skew path's TIMER0 stop write | the `now2` read, the stop write with its fence, and 1 µs that the prescaler can cut from the count: at most 5.0 µs (C6) and 5.7 µs (H2), with the margin 6.3 µs. It does not depend on `S`: TIMER0 counts the delay from the start write, so a stall before it moves the overflow by the same time | the `now1` check of proposal 6 step 2: a tick less than `M` after `now1` is refused `missed` |
| Start after `now1` | at least 1 µs from the latch behind `now1` to TIMER0's start write | the prescaler's cut (proposal 6 step 4). The time is shortest at the fastest clock: 1.9 µs at 160 MHz, in pair images too, and 1.7 µs with the margin as a lower bound | "never early" (proposal 6, "Faster") |
| Stage work | 180 µs: the far stage's service from its clock sample to `now1`, without the frame's preparation | margin rule on the sum of the slowest reading of each step on either chip, 162.8 µs: interrupt service up to the far stage 45.7, retirement 79.9, MAC configuration 29.9, route 3.9, `now1` 3.4. Retirement is a quiet owner's, with its STOP inside the 40 µs quiet RX commitment and the settlement after it. A pair image at 160 MHz stays below this sum, with the partner active too. A single launch is judged by its own sum: a service that finds a MAC event besides the deadline does the retirement inside its first step, so adding the slowest first step of one launch to the slowest retirement of another counts it twice | stage lead |
| Stage lead | masked service latency 64 + stage work 180 + preparation lead 64 + `M` 8: 316 µs for every frame | service latency: the post-ACK ISR entry allowance (`ack_stop_irq_entry_budget_us`, esp-ieee802154.md table 5), applied to the comparator's level on the same slot 29. The other terms carry their own margin. Proposal 6 lists what the lead does not cover, a pass that retires an RX arm just before the far stage among it. An overrun is never early: the `now1` check ends the TX `missed`, nothing sent, the counter returned. The nRF driver has the same kind of lead, `timed_launch_lead_us`. The lead begins when the frame is queued, not when `transmit` is called: the two rows below | far stage; the retired owner stops receiving this long before the tick |
| Timed admission | 892 µs from the call to `transmit` until the frame is queued | margin rule on the longest secured frame with nothing of the path in the cache, as a node finds it that has slept or run its own code since the last frame. An instruction-timing emulation of a build that also ran the masked sections from flash gives 312 µs of execution and 185 cache lines (H2), 276 µs and 161 lines (C6). A line of 32 bytes takes 2.7 µs on the H2, scaled to the board, so the H2 is slowest at 808 µs. With the masked sections in RAM (proposal 17) the same emulation gives 243 µs and 77 lines (H2), 268 µs and 74 lines (C6). The budget keeps the larger figure until GAP-csl reads the call: a budget that is too long only hands the frame over earlier, and one that is too short loses it. The payload digest is the SHA block's (table 1): the software hash alone would more than double the lines. The estimate assumes that the cache reads the flash as the bootloader set it, two bits at a time at the chip's default clock; a slower read makes each line take longer | request lead |
| Request lead | admission 892 + stage lead 316 + CCA→TX launch offset: 1,686 µs (C6), 1,690 µs (H2) | the sum of the three rows, each with its own margin. The offset is the longer of the two, since OpenThread's CSL frames use CCA. OpenThread adds it to its own `kCslRequestAhead`, 2 ms before the target (`csl_tx_scheduler.cpp`), which is left for its own work between its timer and the call: the choice of the frame and the MAC's preparation of it, also from a cold cache. The millisecond timer only makes the call earlier: both of its roundings are down. Those 2 ms alone do not hold the two parts. Their sum, 3.7 ms, is below the shortest CSL period, 10 ms (`OPENTHREAD_CONFIG_MAC_CSL_MIN_PERIOD`) | `tx_at_lead_us` |
| Window service guard | 164 µs: masked service latency 64 + 100 from the interrupt's entry to RX_START | margin rule on 89.4 µs (C6 at 80 MHz; H2 86.0): the service, the MAC configuration, and the steps between them and up to the RX_START write, which the stage work row does not contain. No owner is retired: a window opens only where the continuation would choose I. GAP-ramp measures the window's first listening time | window start: the radio deadline is set to window start − RX ramp − this guard, the open lead of 310 µs. The window listens at its start if the service keeps the guard; a later service shortens the start of the window, which OpenThread's CSL widening covers (proposal 7). One case has an owner to retire: a successor on another channel than the open window retires that window's quiet arm first and so opens up to about 80 µs later (proposal 7, "Handover"; table 3). The stage lead does not grow with the guard: it has its own terms for the same steps, and a window that falls due while a timed TX is queued stays closed |
| Window close latency | 128 µs: from the window's end to the close's guard sample | masked service latency 64 µs, plus the steps from the interrupt's entry to the guard: at most 57.6 µs (C6) and 53.7 µs (H2), with the margin 63.4 µs. Pair images at 160 MHz need less, their counter folding included | the latest SFD after the end that can still be received (proposal 7) |
| TX terminal to idle RX with `receive_after` | 303 µs after the end of the frame or of its ACK: service latency 64 + terminal service 93 + RX ramp 146. After `no_ack`, 1,617 µs after the end of the frame: service latency 64 to the TX_DONE sample, the peer watchdog's 1,184 from there (the wait of 864 and the base guard of 320), service latency 64, terminal service 159 with the STOP and its settlement in it, RX ramp 146. With the 4,512 µs wait for an enhanced ACK it is 5,265 µs. RX is up sooner if the MAC reports its timeout before the watchdog. After a launch that is refused at once, 555 µs after the call: the stage lead 316, then 93 + 146 | service latency as in the stage lead; the ramp is "Ramp and rearm" (esp-ieee802154.md table 5). The terminal service runs from the interrupt's entry to RX_START. The margin rule applies to the slowest reading at the slowest qualified clock of each chip, on the C6: 84.3 µs for `sent` and 144.2 µs for `no_ack` at the watchdog, of which the RAM writes of proposal 15 are 1.5 µs. The bounds for an ACK and for a refusal use the reading for `sent`; GAP-rxafter has none for them | proposal 15, "When it listens". The stale-arm test also runs in the services behind stage work, window service guard, window close latency and untimed command delay: those rows are read again with it, and keep the margin rule as they stand |
| Longest energy scan | 65,535,000 µs with the opt-in, 65,535 µs without. The watchdog is each piece's (esp-ieee802154.md, [Timing of a scan](esp-ieee802154.md#timing-of-a-scan)) | OpenThread `radio.h`, `otPlatRadioEnergyScan` (a `uint16_t` of milliseconds) | proposal 16 |
| RX ramp | 146 µs, provisional | vendor `IEEE802154_RX_RAMPUP_TIME_US` (ESP-IDF v6.1.1 `esp_ieee802154_dev.h`, used by `ieee802154_receive_at` to start the TIMER1 route that early); GAP-ramp | window start |
| SFD and END service error; timed-TX SFD error | a driver timestamp is late by at most `d_rx` + the 64 µs service allowance; a timed SFD at the antenna is early by at most `d_rx`, and late by the launch lateness plus the offset's error of about 4 µs | without any assumption about the latches: a timed SFD is at most 96 µs (direct) and 194 µs (CCA→TX) early, because the SHR, and the CCA before it, follow the overflow. The chained limit is wider only because the ramps around the CCA are not known, but it is the one without an assumption, so 194 µs is what the uncertainty has to cover | CSL uncertainty |
| CSL uncertainty | `uncertainty_10us` is 50 (±500 µs). A later reduction covers the limits of the row above without an assumption and at least the 64 µs allowance for the driver timestamp, so it is never below `ceil((194 + max(s, 64)) / 10) + 1` = 27 (±270 µs), with `s` the largest time from latch to timestamp that GAP-csl measures in µs. The last unit is for the peer's correction and the drift between anchors | a measured maximum of `s` holds for the masks the run had and can only raise the value, never lower it. 50 also covers a masked section longer than the allowance. It is not a claim that the error is that large. The launch lateness is not in it: the adapter adds `tx_at_lateness_us` | `clock_accuracy` |
| CSL unit | 160 µs | IEEE 802.15.4-2015 CSL IE | phase, period |
| Clock accuracy | SYSTIMER runs from the main crystal (C6 TRM v1.2 §13, H2 TRM v1.2 §12); ppm from the module's crystal tolerance | board crystal; ESP-IDF Kconfig `OPENTHREAD_CSL_ACCURACY` default | `clock_accuracy` |
| RNG word spacing | `hal.rng`'s spacing, unchanged: on the C6 one shared stamp spaces every read; on the C6 and the H2 the spacing waits run unmasked, so only the read and its checks share a masked section | `hal/rng.zig`; C6 TRM v1.2 §26.3 (5 MHz with the high-speed ADC, 1 MHz with the SAR ADC), H2 TRM v1.2 §27.3 (2 bits per SAR sampling cycle, typically 66 kHz); ESP-IDF v6.1.1 `esp_hw_support/hw_random.c` reads slower still | `entropy_fill` |
| SAR settle | design constant from the switch-on to the first word that counts, at least one SAR sampling cycle | design choice; C6 TRM v1.2 §26.3, H2 TRM v1.2 §27.3; GAP-rng | the SAR read check |
| Entropy arm length, retry deadline | ED duration ≥ RX ramp + the draw's words at that spacing + guard, so a draw that is not preempted needs one arm; each ED_ABORT or fault without a checked word charges the programmed ED duration, including a fault before admission; a checked word resets the charge; owner waits, driver STOP, scheduling gaps, coexistence refusals and normal ED_DONE add no charge | design choice; GAP-rng | `entropy_fill`; at `retry_us` charged, `EntropyUnavailable` |
| Flash sector erase with masked interrupts | the flash part's datasheet value; about 45 ms on a XIAO ESP32-C6 and 20 ms on an ESP32-H2-Zero | flash datasheet; GAP-erase | openthread.md table 5 poll timeout |
| Whole P-256 multiplication hold of a `public` request, its software retry included | 283 128 µs on an ESP32-H2 v1.2, 320 783 µs on an ESP32-C6 v0.1, ReleaseSmall | `public_max_us` of one `openthread_ecc_kat` run on an ESP32-H2-Zero and one on a XIAO ESP32-C6 (§9) | the record entries, which bind `public` requests to the accelerator in the CLI images (§9) |

`hal.ecc` computes with interrupts enabled (`hal/ecc.zig`), so it adds no masked section.

**The ACK step** (proposal 17). Each cell is the time in µs, C6 at 80 MHz / H2 at 96 MHz, for the most
expensive case that a stack can set up: a security-protected MAC command that finds its sender in the
last entry of full source-match and probing tables, an ACK with the extended address, its PAN, a CSL
IE, a probing IE with all its metrics and Header Termination 2.

| Stage | Unsecured | Level 1 | Level 2 | Level 3 | Level 5 | Level 6 | Level 7 |
| --- | --- | --- | --- | --- | --- | --- | --- |
| From the clock sample: the rest of `read`, admission | 7.4 / 7.4 | 7.4 / 7.4 | 7.4 / 7.4 | 7.4 / 7.4 | 7.4 / 7.4 | 7.4 / 7.4 | 7.4 / 7.4 |
| Parse | 1.9 / 1.6 | 2.4 / 2.0 | 2.4 / 2.0 | 2.4 / 2.0 | 2.4 / 2.0 | 2.4 / 2.0 | 2.4 / 2.0 |
| Filter, source match, key, build with IEs | 7.9 / 6.7 | 8.8 / 7.4 | 8.8 / 7.4 | 8.8 / 7.4 | 9.1 / 7.7 | 9.1 / 7.7 | 9.1 / 7.7 |
| Seal, buffer address, clear, fence | 1.3 / 1.5 | 19.3 / 23.6 | 19.4 / 23.7 | 19.6 / 23.9 | 7.4 / 8.5 | 7.4 / 8.5 | 7.4 / 8.5 |
| Clock read, check, notify | 5.0 / 6.2 | 5.0 / 6.2 | 5.0 / 6.2 | 5.0 / 6.2 | 5.0 / 6.2 | 5.0 / 6.2 | 5.0 / 6.2 |
| Sum | 23.4 / 23.4 | 42.9 / 46.7 | 43.0 / 46.8 | 43.2 / 46.9 | 31.2 / 31.8 | 31.2 / 31.8 | 31.2 / 31.8 |
| Expected on the board: sum × 1.15 | 27.0 / 26.9 | 49.3 / 53.7 | 49.4 / 53.8 | 49.7 / 54.0 | 35.9 / 36.5 | 35.9 / 36.6 | 35.9 / 36.5 |
| With the margin: × 1.1, against 64 | 29.6 / 29.6 | 54.2 / 59.1 | 54.4 / 59.2 | 54.6 / 59.4 | 39.5 / 40.2 | 39.5 / 40.2 | 39.5 / 40.2 |
| Largest factor in place of 1.15 that keeps the margin | 2.48 / 2.48 | 1.35 / 1.24 | 1.35 / 1.24 | 1.34 / 1.23 | 1.86 / 1.83 | 1.86 / 1.82 | 1.86 / 1.83 |

Every number is an estimate. The emulation counts instructions, register accesses and their waits. It
leaves out bus contention and the run time of the AES block, which the factor of 1.15 stands for. It
runs the driver's own service of an image without pair support, from the clock sample to the notify.
The coordinator and `accept_unaddressed` rules cost the step nothing, since the settlement applies
them. The first-fault record and the coexistence conditions of the admission are not in the numbers.
`portable_ack_costs.zig` holds the cycles of each stage. The readings that decide the numbers, all of
GAP-enhack:

| Estimate | Decided by |
| --- | --- |
| each stage | the cycle marks of the step's stages, per level |
| the sum, and the factor | `ack_time_l<n>`: the slowest sample-to-notify time of a level, times 1.1, at most 64 µs |
| the AES block's run time | the seal mark of levels 1–3 less that of the unsecured ACK |
| the clear, the buffer address and the engine-off read | the mark between the seal and the check |
| `L` | the marks around the latch reads and the clock read of a sample, times 1.1, at most 8 µs |
| the added cost in pair images and with the first-fault record | the same items in those images, at their slowest clock. The check covers each frame there meanwhile |

Levels 1–3 on the H2 have the least room. If their reading breaks the margin rule, the step first
moves the reads of `read` that no ACK needs (the energy-detection result and the RSSI sample) behind
the notify, for a sample with RX_DONE, and is read again. A level that still fails is not a wrong ACK:
its slowest frames are withheld by the check, and `enhanced_ack` is cleared on that chip as for any
failed qualification. Thread's MAC frames use level 5.

One request can cost more than the table: the parse walks every header IE, about 0.2 µs each, so a
frame filled with empty IEs passes the margin at levels 1–3, and on a slower board the limit. No
stack sends one. The check withholds that ACK like any late one.

### 6. Spec rules

The shared code and host tests apply the rules of ieee802154-enhanced.md table 6. For ACK
correlation, ESP keeps #169's rule of a sequence number or a version-2 source address. An ACK to a
request that has a source address is always sent to that address, as OpenThread's
`TxFrame::GenerateEnhAck` does: a peer can require it, and the nRF52840 driver does.

| Source | Rule | Host test |
| --- | --- | --- |
| IEEE 802.15.4-2020 §§7.5.6.4, 7.2.1.1.4 | ESP ACKs an eligible v2 request with a sequence number or a source address | `ESP enhanced ACK correlates by sequence or source address with and without security` |
| OpenThread `mac_frame.cpp`, `TxFrame::GenerateEnhAck` | the ACK's destination is the request's source address, its PAN the request's source PAN or else its destination PAN | `ESP enhanced ACK is addressed to the source of a request with a sequence number` |
| IEEE 802.15.4-2015 aTurnaroundTime | an ACK starts one turnaround after the frame's end, or not at all | `nothing precedes the notify of an enhanced ACK`, `every enhanced ACK fits its budget`, for the first and for a later sample of a service; `an END late in a park's wait is answered on time` (proposal 17) |
| IEEE 802.15.4-2015 aTurnaroundTime | the same, for an END that comes after a service's last sample | `an END in the driver's tail is dated from the last sample`, `a carried service waits for its sample`, `every section that samples ends with one look` (proposal 17) |
| IEEE 802.15.4-2020 §§7.4.1, 7.4.2, 7.5.1.4 | after a complete ACK the receiver is stopped before the sender's next SFD, which follows at least one interframe space and the SHR. For another station the turnaround after its CCA is a maximum, so after a broken ACK its SFD can meet the STOP: accepted (proposal 17, "A frame that meets the STOP") | `the STOP after an ACK keeps its limit`, `a frame that meets the STOP resets the radio once`, `every tail in A fits its limit` (proposal 17) |
| IEEE 802.15.4-2015 §9.3 | The engine (levels 5–7) and the CPU seal (levels 1–3) produce the Annex C vectors | known-answer tests on both paths; GAP-mic on air for every level, checked with a software CCM\* |
| OpenThread `radio.h`, `mTxDelay`; Thread 1.4 §3.2.6.3.4 (quoted in `csl_tx_scheduler.cpp`) | `tx_at_us` is the end of the SFD; the launch is never early and late by at most `S` + 1 µs, which `tx_at_lateness_us` returns as `timed_launch_skew_us + 1`, a departure from the Thread SHALL that the CSL transmitter start the preamble at T_pa, accepted and covered in the reported CSL uncertainty as a conservative choice ([ieee802154-enhanced.md](ieee802154-enhanced.md) decision 6); the launch offset's error and the RX latch delay in it are reported in `uncertainty_10us`; a launch the skew check finds later than `S` is stopped and ends `missed`, `failed` if its STOP came after the SFD, or `channel_access_failure` on a busy CCA, never `sent` or `acked`; `missed` only when nothing went on air (GAP-rampstop) | launch in the past, less than `M` ahead, on the wrap, just inside the stage lead, and a skew-check failure with the TIMER0 latch clear and set, the latter with and without SFD evidence after the STOP; `tx_at_lateness_us` equal to `timed_launch_skew_us + 1` with the enhanced option and null without it; both timing capabilities false, the timed slots null and `tx_at_us` `Unsupported` below the qualified CPU clock, with an unreadable clock source, in another build mode, in an image with the first-fault record, below 160 MHz in a C6 coexistence image, in a C6 image with all three radios, and in an H2 image with BLE, and the OpenThread adapter's `init` refusing that radio; the costed executor of the test plan: an undisturbed launch at every sub-microsecond phase is armed on both chips, one just past `S` is stopped, and every armed one is within the declared bound |
| OpenThread `radio.h`, `otPlatRadioReceiveAt` | a frame whose SFD ends before the window ends is received in full, and one shortly after it may be (proposal 7); a successor on another channel can end the open window up to the open lead before its own start, within the 500 µs that `receive_at` allows; a window never delays, refuses or retunes another operation; it yields to TX, scan, CCA, the entropy arm, a live receive request, idle RX and the post-poll response window, and resumes for what remains after them; a window that would open while a timed TX is queued stays closed until that TX ends, and an open one listens until the launch stage | windows against every phase in the reference model, including a window that falls due under each operation it yields to, and a successor falling due while Q is set; a successor on another channel whose start is less, and more, than the open lead after the open window's end |
| `IEEE802154_Radio.zig`, `TxRequest.receive_after`; ieee802154-enhanced.md "No deaf gap" | every terminal except `aborted` and a fault's leaves idle RX on, on the TX channel, before `tx_done` can be polled; `sleep`, `disable` and `set_rx_on_when_idle` before the terminal supersede it, whatever policy was committed | every TX status × idle policy × an explicit request, idle RX or window on another channel × a superseding call before and after the terminal; Q `missed` with each kind of arm, quiet and with an owned frame, a quiet response arm on the TX channel being retired; an exhausted backoff behind an owned frame that a live reason 7 break ends, with the idle policy off: `channel_access_failure`, no RX_START before the hold's compare, then idle RX on the TX channel, and with the flag superseded I and no hold; Q `missed` while a hold runs; a reason 7 break in A before the terminal, with no hold; a pending ACK with the flag and with it superseded; a setter whose handoff settles the terminal keeps the policy true; Sleep in W leaves the policy as it was; a retry applies nothing; a full event queue; park and pause |
| OpenThread `radio.h`, state diagram: Transmit ends in Receive | the adapter makes no `receive` call after a TX | the adapter over the driver's table (proposal 16) |
| OpenThread `radio.h`, `otPlatRadioEnergyScan` | one scan of up to 65,535 ms gives one peak | 1 µs, 65,535 µs, 65,536 µs, 65,535,000 µs admitted with the opt-in and one more refused; without it the limit stays 65,535 µs; one terminal at the longest. The pieces are the `scan/*` tests' (esp-ieee802154.md), and refusals the `coex/scan_*` tests' (esp-ieee802154-coex.md) |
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
| TIMER1 | terminal watchdog of an enhanced ACK | A, from the settlement that follows the notify | the base deadline, counted from the sample that held the END. Armed after the notify, in the same masked service (proposal 17). A `withheld` or `unanswered` ACK arms the STOP role instead |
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
| Host unit | the ACK step (proposal 17): the order test over the matrix; each admission condition false on its own; each cause of `unanswered` and `withheld`, on service, guard, drain and park snapshots, in R, Rw, B and with Q; a fault, a break and a Sleep in the sample and one service after it; an abort and a successor latched between the step and the settlement; reason 19 after an ACK that the engine sealed and after one that it did not; the AES key wiped on every end; an all-zero source address against empty tables; the one parse against `wire.parse`; the build in place against the shared builder; the dates of proposal 17: an END late in a park's wait, on both sides of the limit, the date fixed at the sample, and one service per mask; the last look, on every entry, with an END on either side of it; the FCS after the unmask; the STOP after an ACK, enhanced or legacy, that ends at any time from its frame's END, for each way a section can end in A, and with another station's SFD before its STOP | the ACK comes first, and no frame is lost, ACKed twice or left with an unreported counter |
| Host unit | `portable_ack_costs.zig`: the stages at their cost for each chip and level, at each clock phase, notified in time, and withheld one tick past the limit, against `B − E` for a first sample and `B − L` for a later one; the margin rule over the sums, over `L` and over the window's close followed by the step. It takes the readings of GAP-enhack; until they exist it holds table 5's estimates and says so, and it then proves the arithmetic, not the board | that the budget holds for the code's own cost |
| Host unit | the launch tick and `tx_csl_reference` from their separate constants, for each chip and mode; an untimed CSL command whose clock poll takes one read's time, at each phase, issued on the first pass, for every security level at the shortest and the longest frame; one issued on the second pass with the longest frame, whose TX_DONE comes before the watchdog | the two references stay apart; the watchdog outlasts the wait |
| Host unit | the capabilities and the vtable at each CPU clock the HAL accepts, with a source that cannot be read, in another build mode, in an image with the first-fault record, in an image with all three radios, and in a coexistence image, the last three with and without `esp_ieee802154_launch_bench`, below 160 MHz too; the C6 read-back at 80, 120 and 160 MHz; a timed `transmit` and `receive_at` there; the OpenThread adapter's `init` against that vtable | no timed operation outside the qualified clock and build, or in an image whose budgets are not shown to hold |
| Host unit | proposal 15's rules in the reference model, compared with the reducer over the matrix of table 6's `receive_after` row, on both chips and with K. The model keeps the flag with the TX and has one rule for its application, one for its loss and one for the choice of RX after it. It checks the armed channel and intent after every settlement, not only at `poll`. The model has no RX break hold, so the hold cases of that row are reducer tests, `coex/rx_break_hold_receive_after` | the flag's whole life, and no deaf gap |
| Host unit | the adapter's requirements: declared, translated and behaved (proposal 16) | the driver cannot stop meeting the adapter unnoticed |
| Host unit | the receiver-side rule of GAP-launch on synthetic intervals of every width up to a symbol: a correct launch, at each lateness from 0 to the bound, each offset error from 0 to 3.9 µs and each place of the SFD in its interval, passes; an interval wholly before 0, or wholly past the bound plus 3.9 µs, fails; one wider than a symbol is unmeasured; a mode whose median is shifted out of 0 to the bound fails though each of its launches passes. The launch-command rule the same way, without the offset error: a launch at `S` whose interval crosses the bound passes. In standalone images an anchor past its bound repeats the batch, up to the limit | no correct launch fails for its interval's width, and a wrong offset fails the mode |
| Host unit | the port's source check: every `register_chipv7_phy` and `phy_wakeup_init` call after a `hold_rf`, every `phy_close_rf` before a `release_rf`, and a fixture function without the hold that it rejects | the RF holds on every PHY path |
| Host unit | the shared key, counter-return, seal-history and probing code under both drivers' tests | one counter rule on both chips |
| Host unit | Annex C seal vectors; unified provider with whole+step fakes; `ecjpake`, ECDSA sign/verify, `pk` and keygen routing; secret requests stay software initially; accepted faults retry hardware-free, invalid input/RNG errors do not; SHA clone/interleaving/padding and pre-call checkpoint retry; the payload digest of every length, from the SHA block and with it timing out; AES failure | one interface, eligibility and transactional recovery |
| Hardware self-test | SHA-256 and P-256 against `std.crypto`; AES-CCM* against Annex C; the SAR entropy source on and off | the accelerators |
| Host unit | the rank of bursts from a model shift register, without outside bits and with them, and the verdicts of `rng_rank.zig` for every kind of control | the method of GAP-rng: a control that shows no missing noise decides nothing |
| Hardware self-test | GAP-rng: the RNG in D with no source, with the SAR source, in the entropy arm, in R, and in portable Sleep (phase I), on both chips, in `selftest_ieee802154_rng`; and on the C6 with Wi-Fi and with BLE holding RF | which states have a running source (proposal 10) |
| Host unit | `timed_gaps_verdict.zig`: every fault of a captured ACK or frame, the CSL phase across a period's end, whether the peer sent a frame, the MAC's drop count, the frames that the chips drop, matched ACKs, and the outage of a stream | the rules of GAP-enhack, GAP-mic, GAP-csl, GAP-filter and GAP-erase: what was not measured does not pass |
| Hardware self-test | GAP-launch, GAP-rampstop, GAP-ramp and the timestamps of GAP-csl in `selftest_ieee802154_timed`; the CPU MIC time of GAP-mic in `selftest_ieee802154_timed_measure`; the ACK step of GAP-enhack and the driver's tails of GAP-mask in `selftest_ieee802154_timed_ack`; the ACKs' content and the late notify of GAP-enhack, GAP-mic on air, the foreground sections of GAP-mask, the phases of GAP-csl, GAP-filter and GAP-erase in `selftest_ieee802154_timed_gaps`; all with a peer that captures SFDs in hardware | table 5 |
| Hardware self-test | GAP-rxafter, between the ESP and an nRF52840 peer, on the C6 and the H2 | RX after each terminal, on air and in time; long scans, and scans beside Wi-Fi |
| Build | FTD and MTD for C6 and H2; `image_compare.sh` per step | size, opt-in |
| Hardware | the openthread.md list | #50's acceptance |

The hardware run is openthread.md's list with an ESP32-C6 and an ESP32-H2 each as the device under
test, and as peers ESP-IDF v6.1.1 `examples/openthread/ot_cli` built with CSL and link metrics
enabled (its defaults leave `OPENTHREAD_CSL_ENABLE` and `OPENTHREAD_LINK_METRICS` off) and the
nRF52840 node of step 3. #50's acceptance items: join a network the reference formed, ping across,
parent of a sleepy reference child, and child of another vendor's router or border router. On the
C6 the list runs again with Wi-Fi traffic and with BLE advertising, within the
limits of the RX break hold.

## Implementation steps

Each is one PR, after this design's review.

1. **Crypto and platform pieces** (no #169 dependency): `hal.sha` streaming, `hal.ecc`
   constant-latency multiply, `hal.rng.sar_entropy`, `random_u32_checked` and the RF holds on
   every PHY bring-up and close behind `rng_sar_entropy`, with the port's source check (proposal
   10, "Holds and #169", says which PR moves a hold), EUI-64, the module's fallible `.aes` hook,
   `.sar_entropy` hook and unified image provider/ECP dispatcher/full SHA context bridge, with their
   host and hardware tests. Gate: `image_compare.sh` requires byte identity for non-radio examples
   apart from the Thread examples and the SHA, ECC and RNG accelerator self-tests. The portable
   radio images that copy the whole HAL tree into a content-addressed DWARF path are excluded.
   The Thread host tests and nRF52840 hardware run are repeated.
   Step 1 rejects H2 portable 802.15.4 with `rng_sar_entropy` and exempts only its PHY file from the source check until step 2.
2. **Shared key slots, secured enhanced ACK and TX security** on #169's driver: the key-slot hoist
   (it changes the nRF52840 images built with `ieee802154_enhanced`: the Thread example and the
   enhanced self-test, whose host tests and hardware runs are repeated), `set_accept_unaddressed`,
   and `enhanced_ack` and `transmit_security` true with `ieee802154_enhanced`. Step 3 measures
   GAP-launch, step 4 GAP-enhack, and each clears the corresponding capability if
   qualification fails. The entropy arm and `entropy_fill` compile with `rng_sar_entropy` alone, which the host
   tests cover. Step 2 also adds the H2 portable RF hold and release and removes its build guard
   and source-check exemption. The legacy driver is unchanged. Gate: `image_compare.sh` unchanged
   for every other image.
3. **Timed TX and receive windows**: radio deadline, Q, TIMER0 launch route;
   `transmit_timing` and `receive_timing` true at the qualified CPU clock and build, false elsewhere
   (proposal 6); coexistence scenes on the C6. At 160 MHz the coexistence build probe checks both
   capabilities against the enhanced build option in ReleaseSmall with one partner, exercises a window and a timed TX,
   and checks that unqualified builds return `Unsupported`. The host test
   "the OpenThread adapter accepts an enhanced ReleaseSmall C6 with coexistence at 160 MHz" exercises
   the radio requirements used by `Node.init`. The interface's
   `tx_at_lateness_us`, with the nRF driver, the OpenThread adapter and its tests as
   ieee802154-enhanced.md's consumer table lists; it changes the nRF52840 images built with
   `ieee802154_enhanced`, whose host tests and hardware runs are repeated. Gate: `image_compare.sh`
   unchanged for every image without an 802.15.4 driver.
4. **RX after a transmission, the adapter's requirements, the ACK first, examples and hardware run**:
   proposals 15 and 16 come first, since `Node.init` refuses the radio without them, then proposal 17,
   without which no enhanced ACK leaves in time; then the examples and the hardware run, GAP-rng and
   GAP-rxafter among them, and the flash threshold option if David accepts it. Gate for proposals 15
   to 17: `image_compare.sh` unchanged for every image without the opt-in, the one that links the
   moved call table included. The step also changes two files that the nRF driver shares: proposal 17
   lets `keys.zig` take the port's hashes, and the radio interface gains the `tx_at_lead_us` slot. So
   the nRF52840 images with an 802.15.4 driver can change, and that driver's host tests are repeated.
   The clock read-site table of esp-ieee802154.md is updated to the lines that move. Proposal 17 starts
   with GAP-enhack's `ack_dma_odd`, which decides the ACK buffer's layout.
5. **Retire the legacy secured-ACK path**, after step 4 has shown secured enhanced ACKs from the
   portable driver on air (GAP-mic): the ACK generator and its option, the interrupt handler that
   only it needs, and the secured-ACK cases of `selftest_ieee802154_sec`. The images that change are
   those that install the legacy driver's interrupt handler, which is `selftest_ieee802154_sec`
   alone: the other 802.15.4 examples use the portable driver. Gate: `image_compare.sh` shows
   exactly that image changed; the legacy driver's host tests pass; the self-test is repeated on
   hardware.

## Prior art

Versions read: ESP-IDF v6.1.1, OpenThread v2026.12.0, Mbed TLS 3.6.8, ESPHome 2026.11.3.

- **ESP-IDF `components/openthread/src/port/esp_openthread_radio.c`** (Apache-2.0): the same
  hardware's Thread radio. Reused: enhanced-ACK generation in the RX_DONE interrupt, the MAC security
  engine, the TX-at and RX-at priority scenes, the timed-launch route with the route set before the
  timer. Differs: one counter for all keys (our decision 2 rejects it), counter set at submission,
  CSL IE rewritten at the SFD interrupt, TIMER1 for receive windows, a passed launch time sent late,
  the engine used for every level.
- **ESP-IDF `esp_ieee802154_dev.c:isr_handle_rx_done`**, the order of an enhanced ACK. The interrupt
  clears its events first, then decides the pending bit, calls the generator (build, counter, engine
  key), writes the TX address, updates the engine and signals generation done. The frame reaches the
  application only at ACK_TX_DONE. Reused in proposal 17: the clear before the work, and nothing but
  the ACK before the notify. Differs: ESP-IDF has no lateness check, so a late ACK goes to the MAC as
  it is, and it seals every level in the engine.
- **`port/nordic/nrf5x/src/hal/radio/ieee802154.zig`**, the ACK path: one parse serves filter, pending
  decision and build, the counter is spent only after the build, and the frame is copied and published
  after nothing on air depends on the CPU. Reused. Differs: the nRF arms the launch in hardware and
  computes the MIC while the header is on air (ieee802154-enhanced.md, "ACK before crypto"); the ESP
  MAC reads the buffer at a time it does not tell, so everything is in it before the notify.
- **ESP-IDF `components/ieee802154/driver/esp_ieee802154_dev.c`, `esp_ieee802154_timer.c`,
  `esp_ieee802154_util.c`, `esp_ieee802154_sec.c`**: the launch and window routes, the ramp leads
  (cited as provisional in esp-ieee802154.md), the engine programming order and the security abort.
- **ESP-IDF `components/mbedtls/port/`**: `ecc/esp_ecc.c` (constant-time mode where the chip has
  it), `include/mbedtls/esp_config.h` (hardware ECC, SHA and AES on these chips). Differs: it
  patches Espressif's Mbed TLS fork; we keep upstream 3.6 and replace at link time.
- **ESP-IDF `bootloader_random.h`, `random.rst`**: the entropy source contract proposal 10 follows.
  Differs: ESP-IDF counts an enabled RF subsystem as a running source; proposal 10 draws only in
  the SAR state or the entropy arm, because the RF lease alone brings no noise (GAP-rng).
- **ESPHome 2026.11.3 `components/openthread`** (C++ under MIT): ESP-IDF's port in a task with a
  lock; enables Wi-Fi and 802.15.4 coexistence on the C6. Confirms the C6 Wi-Fi case is wanted.
- **In this tree**: the legacy ESP driver's `transmit_once` and `header.seal_software` (secured TX,
  engine for levels 5–7 and software below);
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

- **Secret ECC eligibility (settled by this interface design).** Use software for C6 and H2
  secret operations until the provider meets OpenThread §5's constant-time and RNG/blinding
  contract. This supersedes the former recommendation to accelerate C6 secret scalars anyway.
  No claim of side-channel resistance is made for the current HAL; H2's mode alone is insufficient.
- **Flash transaction threshold.** Let slot 29 and every other interrupt at its priority run during
  flash erase (proposal 11, with the RAM placement and opt-in it lists), or keep masking and accept
  missed polls during settings writes? Recommendation: the threshold.
- **Another vendor's router.** Which non-OpenThread or commercial Thread router or border router
  is the reference for the "child of another vendor's router" item?
- **H2 with BLE.** Thread beside BLE on the H2 (Matter commissioning) needs the portable driver to
  combine with `with_ble`, which neither main nor #169 does. A separate issue?

Capability qualification. Each GAP is a hardware self-test.
Step 3 runs GAP-launch, GAP-rampstop and GAP-ramp, and the timestamp part of GAP-csl; step 4 runs the
others:

- GAP-enhack: the ACK step against `B`, and the MAC's behavior on a late notify, between the ESP and an
  nRF52840 peer that captures SFDs in hardware and verifies each ACK, on the C6 at 80 MHz and the H2 at
  96 MHz. The build is the driver's own: no item forces an ACK out that the check would withhold,
  apart from the one that asks what the MAC does with it. The items:
  - `ack_dma_odd`, which runs first: an unsecured ACK, one of level 5 and one of level 3, each sent
    from an odd and from a word-aligned TXDMA address. The peer returns every octet, and the image compares
    them with the ACK that the software codec and cipher build for the same request and counter, MIC
    included. If an odd address fails in any of them, the build takes proposal 17's fallback layout before
    anything else is read;
  - `ack_time_l<n>`, for the unsecured ACK and levels 1–3 and 5–7: the time from the service sample to
    the notify, for the shortest request and for table 5's most expensive one, with its full tables,
    the match last. The slowest reading times 1.1 must be at most 64 µs, with every ACK sent and none
    withheld. It prints each stage's slowest time;
  - `ack_frame_l<n>`: the peer verifies every ACK: address, pending bit, IEs, counter, MIC;
  - `ack_turnaround`: from the end of the request to the ACK's SFD at the peer, one turnaround and the
    SHR, with no ACK outside the band of the MAC's own legacy ACKs. This qualifies the setup lead and
    the guard in `B`;
  - `ack_pending`: legacy and enhanced requests from a matched and an unmatched peer, by short and by
    extended address;
  - `ack_places`: the same exchange in idle RX, in an open window, in a listening backoff, and in front
    of a queued timed TX just inside and just outside the launch rule. The launch rule counts from the END, so
    the peer's request is timed to it. Then with the END placed between
    two samples of one service, by a hold ahead of the later sample: in the guard of a due backoff
    slot, of an expired response window, of a settings renewal, of an exhausted backoff, of a window's
    close, of a successor window on another channel, of an overdue `receive_at`, and of a Sleep, a
    Disable, a channel change and a TX admission; in the decision sample of a foreground call; after a
    `poll` that rearms RX; and, in the pair images, in a park's later turn, in its guard and late in
    its wait, where the ACK must be sent. Each ACK is either on time at the peer or withheld, with the
    frame delivered. The item prints, for each place, the slowest time between the two samples and how
    many ACKs were withheld;
  - `stop_sample_gaps`, for the base driver's post-ACK STOP. With the longest request at level 3 and with
    the longest legacy request, it reads two things, each against its limit in proposal 17, "The STOP
    after an ACK", with the margin:
    - *sample limit*, 64 µs: in a `poll` and a call whose `.service` sample found the END, the time from
      the ACK step's check to the read of the `.decision` sample; in a Sleep and a Disable, the time from
      the later of that check and the `.decision` sample to the read of the first poll of `wait_ack`. A time
      from a sample is read with `L` on top;
    - *tail in A*, 96 µs: the time from the last sample, or from the check if that is later, to the
      unmask. Apart for the interrupt, a `poll` and a call; for a section that notified, one that found a
      legacy frame and one that found nothing; and with no sample after the check and with one after it.
      The calls include a source-match and a filter setter, which copy the settings, `receive_at` and a
      timed `transmit`. With no sample after
      the check, the `.decision` sample of the `poll` or the call finds the END, so the settlement of the
      frame and the call both follow the check. That is the slowest tail. The hold of `ack_places` ahead of
      the decision sample of a foreground call reaches it.

    Both are read with nothing recorded, with a pending and with an open window, with a window boundary that
    falls due in the section, and with a queued timed TX. The two kinds of tail, from the check and from a
    sample, are judged apart. A reading of a tail ends at the unmask.

    The item reads only images with the opt-in: base images have the same check, and it does not read
    them;
  - `ack_back_to_back`: requests that follow each ACK as soon as the standard allows, a repeated one
    among them. Each is delivered once for each time it was sent, with a new counter for each ACK;
  - `late_ack_withheld`: a hold in the check itself, which then judges the reading that ends the hold.
    It lasts until the END is 4 µs younger than `B`, which leaves room for one clock read, or 1 µs older.
    Just inside the limit the ACK is sent and on time. Just past it nothing is on air, the frame is delivered with `ack_sent` false and its
    counter, the engine is off and the next request is ACKed;
  - `csl_ack_phase`: the CSL phase in the ACK against the peer's own capture;
  - `ack_match`: an ordinary version 2 request, with a sequence number and a source address. Its ACK
    ends the wait of the peer's driver, which matches the sequence number and the addresses;
  - `late_ack_forced`: a notify after the limit, later and later. What the MAC does with it is a result
    without a verdict. On both chips the peer heard an ACK at every age that the self-test tries, and the
    later the notify, the later the ACK. Nothing says that it always does.
    `late_ack_recovery`: the driver then serves the next requests, after a disable and an enable if a
    late ACK ended in a fault;
  - the pair images and the first-fault record: `ack_time_l<n>` again, with the partner active and,
    when selected, connected with echo traffic.

  `selftest_ieee802154_timed_ack` runs `ack_dma_odd`, `ack_places`, `late_ack_withheld`,
  `stop_sample_gaps`, `ack_time_l<n>` and the driver's tails of GAP-mask, in this order, with the
  harness and the peer of GAP-launch's self-test. A failure of an odd address ends the run.
  Any other case that ends with an error prints its own line and the run goes on: the holds are cleared and the
  radio is disabled, enabled and set to listen again. Only a peer that is lost in several cases in a row ends
  the run.
  `selftest_ieee802154_timed_ack_ble` and `selftest_ieee802154_timed_ack_wifi` are the pair images, with
  the first-fault record: they add the park's places and `ack_time_l<n>` with the partner active, and
  leave out `stop_sample_gaps`. The connected load repeats the ACK step at every level with its own
  echo peer. The root of these images
  declares `esp_ieee802154_ack_bench` (`portable_ack_bench.zig`).

  `selftest_ieee802154_timed_gaps` runs `ack_frame_l<n>`, `ack_turnaround`, `csl_ack_phase`, `ack_match`
  and the forced notify, with the same harness, peer and bench. The peer sends the shortest and the
  longest request at every level that gets an ACK, with and without the CSL and probing IEs in the ACK.
  They have no sequence number, so the ACK repeats the request's source, and the peer hears it without
  matching it. The whole ACK is compared with the one that the software codec and cipher build for the
  request, and a request with an ACK has to be delivered exactly once. The turnaround is printed and
  not judged. The forced notify comes last, since the radio
  can end it in a fault.

  A hold keeps the driver's own masked section ahead of the sample that the item names until EVENT_STATUS
  shows the END. It can first hold the sample before that one until a time that the item sets, so the age of
  that sample at the END does not depend on how long the call takes to reach it. The call itself starts
  early enough for its work ahead of the mask. The item never masks interrupts around a call, since a mask of
  other code is outside `E`.
  A guard that asks for a quiet receiver does not run while a frame is received, so for a due slot, an
  expired response window, a settings renewal and a window's close the hold spans
  the whole frame. The sample before it is then older than `B`, and the ACK has to be withheld with the
  frame delivered. In a Sleep, a Disable, a channel change, the decision sample and a park's later turn
  the hold can start late in the frame, and an ACK there may be on time.
  A backoff that is exhausted by a frame reaches its guard only when that frame gives the receiver back
  without an END. It takes a TX that may back off once more, since the MAC assesses the channel of one
  without a backoff, and the driver then has no slot. So the peer sends a frame to another station, which the
  filter rejects, for each of the two slots, and the request follows the second. The service of the second
  reject is held until that frame is over. The guard could otherwise find a further abort of the frame
  together with the request's END, and the driver delivers nothing from such a sample (esp-ieee802154.md,
  "Other reject + RX_END"). A place prints how many requests ended in it without a frame.

  The exit from an interrupt is read by the main program, from where the driver gives the mask up. A
  second interrupt that is pending there runs first, and the reading would hold all of it. So the driver's
  bench counts its sections. A reading is left out when the count rose by more than one, or when the CPU
  last took another interrupt than the radio's. The item prints how many were left out.

  Every reading leaves out the time that the bench itself takes in the section.

  A new setup lead or guard from `ack_turnaround` changes `B`, and with it the limits
  of an open tail and of the hold in `late_ack_withheld`. So does a change of the ACK buffer's
  layout, through the time of the ACK step.
- GAP-launch: the H2 offset for direct TX is derived. Check the budgets in table 5 at the
  qualified clocks, including an owned frame's STOP in R or Rw and preparation of the longest
  frame at each supported security level. At 160 MHz the pair images include these steps:

    | Budget | What a pair image adds |
    | --- | --- |
    | Stage work | `set_pti` before the route is enabled, with the blob's scene call and the proof of its registers; the read-back of the MAC configuration (`verify_rx`); folding the coexistence counters into the event snapshots; `recover_coex_break` in the retirement, which returns at once unless a break is due |
    | Window close latency | the counter folding in the service and in the guard sample |
    | Window service guard | the counter folding in the service; `verify_rx`; `set_pti` with its proof and the lifecycle clock read of `restore_in_time`, both before RX_START |
    | Skew `S`, margin `M`, the overflow and the untimed command tolerance | the clock read runs the same latch code with the pair image's placement |
    | Launch reserve of the untimed watchdog | the steps of the window service guard, which run before the command here too |

    Check the pair images with BLE and Wi-Fi under the specified loads:

    1. Each table 5 budget keeps its margin with the common constants.
    2. A launch that does not end `sent` needs a cause. A coexistence break (TX_ABORT 18) or a
       busy CCA counts as arbitration. The self-test reports the abort reason and coexistence loss
       counts. Every other unexplained terminal fails.
    3. For receiver-side launch timing, terminal service and ACK step timing, keep every usable
       reading and replace samples taken by arbitration until the planned count is reached. A
       recorded arbitration loss explains one missing frame when its kind matches and the
       counter increments during that frame's interval. Use RX loss for an incoming reference
       or ACK request, own-ACK loss for its reply, and TX loss for a launch. Sample the counters
       around the frame's expected airtime, allowing for clock and scheduling uncertainty.
       For RX loss the interval also reaches back over one [RX break
       hold](esp-ieee802154-coex.md#rx-break-hold), the restart after it and the same uncertainty:
       a frame that begins while RX is still closed is lost to a break that is already over and
       draws none of its own.
       Count a shared reference as one frame even when both adjacent launches need it. This
       interval rule draws on hundreds of samples. A driver fault that loses frames also loses
       some in intervals with no recorded break. Air loses a frame now and then without any
       partner, so each launch mode and ACK request kind allows one such loss and one more for
       every 20 readings, and fails above that. The rejected
       alternative, frame identities in the counters, adds interrupt-path driver work solely for
       the test.
       Replace a delivered frame whose timing could not be measured. An interval wholly
       outside the legal range still proves a failure at any width.
       A partial peer log preserves any failure its received pages already establish.
       Collect the planned count for each launch mode, terminal case and ACK request kind. Stop
       after at most eight attempts per planned reading, and then require at least nine in ten of
       each.
       A missing final page at the attempt limit leaves the verdicts to the readings already in
       hand. Report attempts, readings and classified losses. An out-of-limit reading, or evidence
       that contradicts the driver's report, fails even at the bound: a launch that the peer heard
       but the driver reported neither as sent nor as broken by coexistence, a delivered request
       without an ACK and without a recorded own-ACK loss, or a terminal without the RX start it
       owes. A break can come between a frame's last symbol and TX_DONE: the driver then reports a
       failure and the peer has the whole frame. No break explains that, so such a launch counts
       as one of the few unexplained samples. Too few readings without a definite failure yield no
       verdict.
    4. Each observed window opens and closes within its budgets. In half of the trials nothing
       calls the radio, so that the interrupt can serve both deadlines. A window with no reading
       needs a recorded coexistence loss.
    5. Apply the same rules with `-Dtimed_pair_connected=true`. The measuring image reports
       `unmet` on the END line for every load, counting criteria that failed or had insufficient
       evidence before the measuring image demotes passes, and names each in an `UNMET`
       line. At each ACK security level the peer must time at least eight ACKs, and nine in ten of those that the driver reported sending. When the
       peer's log is incomplete, a driver-reported ACK that the received pages do not time is left
       out of both counts, because its entry may be on a missing page. Every observed turnaround must stay in band.
       The starting connection or association must survive. Echo gaps, including the tail to the
       end of measurement, must stay within 250 ms for Wi-Fi. For BLE the limit is the supervision
       timeout less two attendance periods, using the connection parameters in force during the gap.

    The measuring image reads CPU work and interrupt latency from the driver's records. The
    ACK image and the receiver-side rule above cover what the partner can change on air.
    Rejected: running the whole `selftest_ieee802154_timed` suite as a pair image. Its verdicts
    require the peer to hear every frame, while arbitration can close reception during an
    otherwise correct exchange.

    The share of launches that arbitration takes is reported, not judged: the interface promises a
    launch time, not airtime, and #159's limits cover what a partner may take.

  The measuring image reports step extrema over all readings and the median over the first
  readings that fit its bounded buffer. It prints both counts. Preparation is read at every
  security level against the common lead. `stage_work` is the largest sum within one launch, counted from the deadline or from the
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
    - In a standalone image, if an anchor's bracket is wider than the bound, its batch is run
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
  - *Enough data.* A standalone image needs at least nine launches in ten measured. Pair images use
    the replacement rule in condition 3. Both report why a launch gave no reading.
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
  it idle, and with it active. The connected load repeats those measurements with an associated
  Wi-Fi station with an IPv4 address or a subscribed BLE connection and bidirectional echo traffic.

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
  The connected run applies the table's terminal-service bounds to the measured
  `receive_after` cases with the margin rule.

  For proposal 16 it runs scans of 2 s on both chips, and `selftest_ieee802154_timed_scan` runs the
  longest scan. Each length runs with a single burst from the peer early in the scan and with a single
  burst late in it, and the peak must show each burst. A scan of 2 s with the burst after its end is
  the control: its peak must not show it.

  The longest scan nearly always hears another sender too, so its peak alone proves nothing. There the
  self-test also reads the MAC's level register during the scan. In a short window around the burst the
  register must show the burst's level, and the peak must be at least that level. The scan decides only
  if the register was low just before the window and stayed below the burst's level at all other times.
  Those times replace the control, together with the time of the result: it must arrive before a burst
  after the scan could be on air.

  Every scan must end within the bounds of esp-ieee802154.md, [Timing of a scan](esp-ieee802154.md#timing-of-a-scan). No
  other radio runs, so the bound is the one without a refusal: not before the end time − 274 µs. A
  strong frame after a faint one is GAP-scan's (esp-ieee802154.md, [Bench](esp-ieee802154.md#bench-gap-scan)).

  On the C6 with a connected Wi-Fi station and traffic, `selftest_ieee802154_timed_rxafter_wifi`
  repeats scans shorter and longer than the Wi-Fi slot, and takes the measurements that
  esp-ieee802154-coex.md, [Refused scan pieces](esp-ieee802154-coex.md#refused-scan-pieces), asks for. It holds each scan's end to
  the bound with a refusal: not before the end time − 1274 µs. A scan that ends as
  `energy_scan_done` without a burst sent during a Wi-Fi slot is a limit to document, not a failure of
  the run.
- GAP-mic: CPU MIC time for levels 1–3 at the launch command, and every security level on air
  against a verifier that is not the driver's.

  `selftest_ieee802154_timed_measure` measures the time. `selftest_ieee802154_timed_gaps` sends the
  shortest and the longest frame at each level, directly and after a CCA, and reads back from the
  peer what it received. A CCM\* on a software AES, which neither radio uses, gives the expected
  payload and MIC. It takes the key and the extended address that the driver was given, so it shows
  a wrong engine setup but not a wrong reading of the nonce rules; the Annex C vectors cover those.
  On both chips the frames of every level are right in every octet.
- GAP-mask: the masked sections of table 5, each against its own limit. The bench keeps apart:
  - *open tails*, from a service's last sample to its unmask when the same arm was live in R, Rw or B at both,
    for the interrupt, a `poll` that delivers the longest frame, and a call. They have no limit. The item
    prints the slowest, how many looks found an END, and how many of those ACKs were withheld;
  - the driver's part of the way from the last look to the unmask, apart for a call, a `poll` and the
    interrupt, against 4 µs. The time that an interrupt then spends in the vector table's exit is read on its
    own, and the slowest of it, added to the driver's part, is held to the 32 µs of other code;
  - sections that take no sample while a receiver is live or an ACK of ours is owed, against 32 µs. The line
    gives the address of the slowest;
  - whole sections, from the first sample to the unmask, against 448 µs, with windows recorded, due and
    changed and with a queued timed TX;
  - sections that launch an untimed TX, against 672 µs: `transmit` without CSMA and with it, and the interrupt
    of the backoff slot that launches, each with a frame of full length at level 3, which the CPU seals. Each
    runs from idle RX, and with an open window that has ended while the next one, on another channel, is due;
  - the foreground sections that this design adds, against 32 µs. An entropy read has no limit (table 5). The
    times of `hal.aes` and `hal.sha` come from inside their critical sections, by the HAL's timing hook, since
    a call also has work outside the mask.

  The pair images have none of these limits ("No flash under the mask"). There the item prints the same
  readings without a verdict.

  A tail with a new arm, or one in A, is not an open one. The first has no limit but the whole section's.
  `stop_sample_gaps` reads the second, whatever its service found. A hold ahead of the unmask then
  places an END in an open tail, before and after the look, on both sides of the limit of the check: the
  peer must hear each ACK on time or not at all. Behind a sample older than the limit the ACK must be withheld
  if the look found the END, and sent if the END came after the look. Behind a younger sample, an END that the
  look found has to be answered if the next service's first sample comes within 66 µs of that sample, and may
  go either way if it comes later. The two are rows of their own.

  `selftest_ieee802154_timed_ack` reads the driver's own sections, and the foreground sections as they run.
  `selftest_ieee802154_timed_gaps` calls each foreground section with the flash cache empty and with
  interrupts masked, and times it with the CPU's cycle counter. The masked sections of the RNG time
  themselves there like those of AES and SHA (interrupts.md, `critical_sections`), however long the rest of
  the call is. To AES and SHA it applies the margin rule and the limit. The length of an entropy read is a
  result without a verdict in both self-tests, since table 5 sets it no limit. A larger bus load than the
  self-test's is not covered.
- GAP-csl: the driver's SFD timestamp less the latch bracket of the same SFD, for RX and TX, logged
  for every anchor and launch while the application polls the driver. The largest value is `s` in
  table 5's uncertainty rule. It holds for the masks of that run only, so it can show that the 64 µs
  allowance is too small, never that a smaller one is enough. The CSL phase error of untimed TX and
  of ACKs is checked against the declared uncertainty, without the launch lateness that
  `tx_at_lateness_us` declares. The time from a CSL parent's call to `transmit` to the queued frame,
  with a cold cache, is checked against table 5's timed admission.

  `selftest_ieee802154_timed` reports the timestamps. `selftest_ieee802154_timed_gaps` checks the
  phase of every ACK of GAP-enhack that has a CSL IE and of every frame of GAP-mic. The peer's SFD
  capture, on the ESP's clock, plus the announced phase must meet the sample time that was set,
  within the uncertainty and half a phase unit. The phase that the frames announce does so on both chips.
- GAP-filter: destinationless data and command frames reach Resolve, from this PAN in versions 0 and 2
  and from a foreign PAN in version 2 only. The chip's own filter drops the foreign version 0 frames
  (proposal 13).

  `selftest_ieee802154_timed_gaps` has the peer send both, in version 0 and in version 2, from the
  ESP's own PAN and from another one. With `set_accept_unaddressed` they have to be delivered and not
  ACKed. Without it none may be: that passes only if the same frames arrive with it. A form that
  proposal 13 lists as dropped passes if none arrives and the MAC's drop counter shows them. If such
  a form arrives, the list is wrong and not the driver, and the check has no verdict. The peer's
  driver sends a version 0 frame without a destination only without an ACK request, so an ACK to one
  with it is not tested. Each form has its own stream, and its line shows how many frames the MAC's
  filter dropped meanwhile (`RX_FILTER_FAIL_CNT`) and the reasons that it gave (`FILTER_FAIL_STATUS`,
  a bit for each). Neither the C6 TRM nor ESP-IDF names the reasons, so they only compare one form
  with another.
- GAP-erase: radio service during a settings erase, with and without the threshold change.

  `selftest_ieee802154_timed_gaps` erases a written sector while the peer sends frames that ask for
  an ACK. It reports the length of the erase, the frames without an ACK, those that the MAC ACKed and
  the driver never delivered, and the time between the last good frame before the losses and the
  first after them. Those numbers have no limit yet. An erase of a sector takes about 45 ms on the XIAO
  ESP32-C6 and 20 ms on the ESP32-H2-Zero. The frames that arrive meanwhile are lost, and the driver
  serves the next ones without a fault. The only check is that the driver serves the
  frames after the erase: it delivers each frame with an ACK exactly once. A failed run counts even if
  a later one cannot be made. It covers the masked transaction; the threshold change needs its own run.
  The sector is the one that the partition table reserves for flash tests. Without that table the
  self-test erases nothing and the check has no verdict.
- GAP-timeshare (C6 with a Wi-Fi station connected): whether a sleepy child's downlink survives
  the quick-poll cadence (about 100 ms, near the 102.4 ms period) through the Wi-Fi slot, and
  whether the arbiter grants RX-at MIDDLE CSL windows inside the slot, at CSL periods that are and
  are not near a multiple of 102.4 ms. If either loses every attempt, the C6 port needs a remedy
  (for example poll or CSL period jitter), decided then.
- GAP-rng: whether the RNG output carries noise. On both chips it does with the SAR source, in the
  entropy arm and in R, and it does not in D with no source, which the TRMs call pseudo-random, or in
  phase I (portable Sleep). Open is the C6 with Wi-Fi or BLE holding RF. No draw relies on that
  state: it takes the entropy arm there.

  `selftest_ieee802154_rng` runs it, without a peer, for every state but those that Wi-Fi or BLE
  holds. A test of the words' distribution cannot see a missing source: a generator passes it with
  or without one. The self-test looks for the generator itself. Without outside bits, words read at
  fixed times after a moment are a function of the state at that moment. If that function is
  linear, as in a shift register or a CRC, bursts of words read with one timing span no more
  dimensions than the state has bits, however many bursts are taken. Outside bits that arrive
  between the reads add dimensions. So the self-test reads masked bursts, keeps those whose read
  times are equal to the CPU cycle, and compares the rank over GF(2) of each state with that of the
  negative control. The control is read before and after the other states.

  - RC_FAST_CLK seeds the RNG as well (C6 TRM v1.2 §26.3, H2 TRM v1.2 §27.3), which would hide a
    missing ADC source. Its oscillator is off while bursts are read, and a calibration that counts
    its edges shows that it is. The H2 TRM says that this clock cannot be closed for the RNG (§27.4).
  - On the C6 the SAR ADC's bits reach the RNG with RC_FAST_CLK (§26.3). With that clock off, a SAR
    reading without noise is therefore no verdict there.
  - A control whose rank is as high as that of noise decides nothing: every check then has no
    verdict. That is also the result for a generator that is not linear.
  - A pass shows that outside bits reached the RNG in that state, and in how many directions. It
    does not measure how unpredictable they are, or whether they suffice for the rate of the draws.
  - Phase I prints a result without a verdict, because the driver takes no words there.
