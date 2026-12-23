# Thread on the ESP32-C6 and ESP32-H2 (design)

Covers: drivers/src/ieee802154/, port/espressif/esp/src/hal/radio/ieee802154/, port/espressif/esp/src/hal/aes.zig, port/espressif/esp/src/hal/sha.zig, port/espressif/esp/src/hal/ecc.zig, port/espressif/esp/src/hal/rng.zig, port/espressif/esp/src/hal/adc.zig, port/espressif/esp/src/hal/efuse.zig, port/espressif/esp/src/hal/flash/, modules/openthread/, examples/espressif/esp/, examples/nordic/nrf5x/src/openthread_cli.zig

Status: frozen for implementation; the GAP measurements and the open questions remain. Implementation step 4 of [Thread over OpenThread](openthread.md),
issue #181. Every "proposal" below is a recommendation that this design's review accepts or
changes. The decisions that are David's are listed apart under [Open questions](#open-questions).

## Purpose

Run a `modules/openthread` FTD or MTD node on the ESP32-C6 and ESP32-H2 from one source, meeting
#50's acceptance list against other Thread implementations. Three pieces are missing:

1. The ESP radio does not offer the Thread 1.4 contracts that `Node.init` requires
   (`enhanced_ack`, `transmit_security`, `transmit_timing`, `receive_timing` in
   `drivers/src/base/IEEE802154_Radio.zig:Capabilities`; openthread.md decision 3).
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
timer and ETM launch routes"; this design answers them. It sets `enhanced_ack`,
`transmit_security`, `transmit_timing` and `receive_timing` false.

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
| Timed TX, receive windows, radio deadline comparator | yes: same reason, and its K phase gets cells here |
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
image stays within the mask lengths `bench_sfd_service_latency` qualifies (table 5 below). `E`
runs from END to the service sample, so it already contains the base budget's RX_DONE lag. Before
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
  work sits in the launch command's masked section; table 5 bounds it (GAP-mic).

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

- timed TX: from `tx_at_us`, which is the SFD by contract;
- untimed TX: plan command time `T = now + tx_preparation_lead_us` and use the SFD following
  that command plus the PHR. The lead is provisionally 64 µs, based on the usable enhanced ACK
  service window. GAP-launch must qualify it together with the quiet-slot and command-to-SFD
  budgets. Prepare, seal and verify before issuing TX or CCA→TX at `T`. One clock read can step
  over `T`, so the command counts as on time up to `tx_command_late_tolerance_us` (2 µs) past it;
  the wait for `T` ends by the clock. A stopped clock or a sample that falls behind the
  preparation interval latches `clock_stalled`. Resolve returns any reserved counter,
  publishes the fault and TX terminal, and isolates the radio without restarting RX. If preparation
  misses `T`, plan a fresh `T` and repeat the write, seal and read-back once with the same counter
  reservation. If that misses too, refuse the launch and apply proposal 3's counter-return rule.
  Each on-air retry uses the same procedure with a new counter when it updates CSL;
- enhanced ACK: from the received frame's END estimate plus the turnaround and the SHR.

The ESP MAC has no hardware SFD or END capture (esp-ieee802154.md table 5), so the last two carry
the service-sample error. `clock_accuracy` reports that error as uncertainty, from GAP-csl. The
phase formula is `drivers/src/ieee802154/ack.zig:csl_phase`, shared with the nRF driver.

### 6. Timed TX: a far deadline, then the MAC launch route

ESP-IDF arms MAC TIMER0 for the whole delay and routes its overflow through the MAC event matrix to
TX_START or ED_TRIG_TX (`esp_ieee802154_dev.c:ieee802154_transmit_at`). In the portable driver
TIMER0 also serves the CSMA backoff and the response-window cutoff, so holding it for a CSL period
would block them. Proposal, in two stages. The launch tick is `tx_at_us` minus the launch offset
(direct or CCA→TX, table 5).

1. **Far stage.** The radio deadline (proposal 8) fires at the launch tick minus the stage lead.
   Until then the timed TX is queued: the logical flag Q is set while the MAC stays in I, R or A
   for other work.
2. **Launch stage.** In the far-stage service, Resolve retires the current owner (closes RX per
   the `tx_at_us` contract), takes the counter and writes CSL IE and security as in proposal 4,
   then:
   1. stops TIMER0 and clears its overflow latch, then enables the route TIMER0 → TX_START (or
      ED_TRIG_TX with CCA), so that every later TIMER0 overflow is a launch. The TIMER0 overflow
      event stays enabled in EVENT_EN for the launch role, as for every TIMER0 role
      (esp-ieee802154.md table 5, "MAC compares": both overflows reach the MAC IRQ), so the
      overflow that launches also latches the event that step 5 reads and table 3's TIMER0 row
      services;
   2. reads the clock (`now1`); if the launch tick is not after `now1`, it disables the route and
      ends the TX `missed`: TIMER0 never started, nothing was sent, and the counter goes back under
      proposal 3's rule;
   3. arms TIMER1 for the terminal deadline from the same `now1` (table 7);
   4. programs TIMER0 with `tick − now1` and starts it. The overflow is never before the tick and
      is late by at most the time from `now1` to the start write, the start skew `S` (table 5);
   5. reads the clock again (`now2`). If `now2 − now1` exceeds `S`, the skew bound has failed: it
      stops TIMER0 and disables the route, then reads the TIMER0 overflow latch. No overflow means
      nothing started: `missed`, counter returned under the rule. An overflow means the MAC
      launched, late by at most `now2 − now1`: the attempt continues as an ordinary one, its
      counter spent and reported, its SFD time reported as measured, and the late launch counted
      in diagnostics. With the route enabled before TIMER0 starts, the overflow latch answers
      "did the MAC start" without a MAC status predicate, which esp-ieee802154.md still lists as
      unestablished.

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
whose SFD falls in that lead is lost, so the stage lead is the smallest table 5 allows.

The alternative is ESP-IDF's single stage: TIMER0 for the whole delay, the response cutoff moved
to the radio deadline. It saves the far-stage interrupt but makes TIMER0 a long-held resource that
the backoff and cutoff rules would have to share; this design keeps those TIMER0 rules intact.

### 7. Receive windows on the radio deadline

`receive_at` windows open and close from the radio deadline, started in software at window start
minus the RX ramp lead and the service guard. ESP-IDF uses TIMER1 and a second event-matrix route
(`esp_ieee802154_dev.c:ieee802154_receive_at`), but TIMER1 is the portable driver's terminal
watchdog whenever a terminal wait is live (off only in enabled idle and quiet RX, esp-ieee802154.md
"Terminal deadline arming"), and a window spans owned RX. A software start adds the masked service
latency to the window's lead; OpenThread already widens CSL windows by both sides' reported
uncertainty, so the cost is listening a little longer, not missing frames. A frame whose SFD
arrived before the window end owns the radio to its END, as in ESP-IDF's
`ieee802154_finish_receive_at` and the nRF driver. An open window is written Rw in the tables:
R with the window attribute.

### 8. Radio deadline comparator

One SYSTIMER comparator (C6 TRM v1.2 §13.4.2, H2 TRM v1.2 §12.4.2) in target mode on unit 0, the
radio clock, wakes the earliest live radio deadline: the timed TX far stage, the next window
boundary. A target already passed alarms at once (C6 TRM v1.2 §13.4.2, table 13.4-2), and Resolve
also compares against the running counter after arming, as the nRF driver does with CC1, so a
deadline that passes during setup is serviced, not waited for.

- **Alarm.** A HAL option, `ieee802154_deadline_alarm`, default `alarm2`. A comptime check rejects
  the RTOS's `systimer_alarm` (default `alarm0`, `hal/rtos.zig`) and, on the H2 portable target,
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
them.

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
  Like `rng_sar_entropy`, the root declaration preserves the default HAL options type. Off, the capability bits stay false, the new state and code
  are not referenced, and images are unchanged byte for byte. The crypto hooks are reached only
  through `modules/openthread`; the SAR entropy helper and the flash threshold have their own
  options. The portable entropy arm and `entropy_fill` compile with `rng_sar_entropy` alone
  (proposal 10).
- `examples/espressif/esp/src/openthread_cli.zig`: one source for both chips, built FTD and MTD for
  each, using the module's `cli` and the lazy dependency as the nRF example does.
- `scripts/image_compare.sh` proves the opt-in for each step (Implementation steps).

## Code map

Planned changes; files marked new do not exist yet.

- `drivers/src/ieee802154/keys.zig` (new): key slots, counters and the return rule, seal history,
  probing table (moved from nRF).
- `port/espressif/esp/src/hal/radio/ieee802154/portable_enhanced.zig` (new): ACK build and seal, TX
  launch security, CSL phase, Q, windows, radio deadline. Called from Resolve.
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
  untouched next counter (proposal 3).
- **Never early, never silently late.** A timed launch's route is enabled before TIMER0 starts and
  TIMER0 starts only before the tick, so the overflow is at or after the tick and late by at most
  `S`. A failed skew check is classified from the TIMER0 overflow latch, and `missed` is reported
  only when nothing started.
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
  threshold option, and does not use the module, is unchanged.

## Design tables

These add rows and columns to the tables in esp-ieee802154.md (base) and, in C6 coexistence images,
esp-ieee802154-coex.md (coex). Columns: D, I, R, B, A, C, T, W, M are the base phases; K exists
only in C6 coexistence images; Rw is R with an open window; Q is the timed-TX-queued flag, set while
the MAC is in I, R, Rw or A. "Base" in a cell means the base table's cell for that row and column
(the coex cell in coexistence images); it is used only in the columns those tables define.

### 1. Phases

| Phase | Hardware doing | Entered by | Left by | Owner of the transition |
| --- | --- | --- | --- | --- |
| Q, timed TX queued (logical flag) | I, R, Rw or A as before; radio deadline armed | `transmit` with `tx_at_us` beyond the stage lead | Launch stage: go to C or T, or end `missed`. Sleep, Disable, Deinit, fault: end `aborted` | Resolve; FG for explicit stops |
| Rw, R with an open window | RX on the window channel | Radio deadline at window start | Window end (an SFD before it owns the frame to END and its ACK), or any operation R yields to | Resolve |
| A, enhanced | Resolve builds the ACK, seals or configures the engine, signals done; MAC sends | Eligible version-2 RX_DONE | ACK done, withheld, engine refusal (reason 19), or the base ACK failures | Resolve |
| C, T, timed | TIMER0 overflow starts CCA→TX or TX through the MAC route | Launch stage of Q | As untimed; busy CCA is `channel_access_failure` | Resolve |
| M, entropy arm | ED on the current channel, result discarded; the foreground reads the RNG during it, and a word counts only if its per-read check passes (proposal 10) | `entropy_fill` where table 4 admits it (from D with the RF lease taken for it) | ED_DONE, ED_ABORT, ED_COEX_REJECT, driver STOP, or fault. Keep checked words and use proposal 10's outcome table. After a fault reapply the D cell | FG admits, reads and checks; Resolve services the terminal |
| W, version 2 | As base | As base | As base; match against the version-2 rules | Resolve |

### 2. Ownership

| Field or resource | Written by | Read by | Guard |
| --- | --- | --- | --- |
| Key slots, counters | `set_mac_keys`, `raise_frame_counter`; Resolve takes counters and returns them under proposal 3's rule | Resolve at ACK build and launch command | mask; a trio is replaced whole |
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
| SAR ADC entropy source | `hal.rng.sar_entropy`: `Node.init` on (only with RF not held) and off; `entropy_fill` on and off around one draw in D; `hal.rng.hold_rf` off | `entropy_fill` | mask: the on switch shares a masked section with the RF-held check; each word's read shares one with its checks (source on, RF not held, settle time passed); with `rng_sar_entropy`, `hal.adc` refuses the SAR ADC while the source is on |
| RF holds (one per PHY user) | `hal.rng.hold_rf` first in every PHY bring-up function, `hal.rng.release_rf` after the paired close (proposal 10) | `sar_entropy(true)`, the SAR read check | mask: a hold is set in the same masked section that switches the SAR source off, before the user's first regi2c or PHY-blob access, and never gates a clock a PHY or `hal.adc` holds; the port's source check enforces the call sites |
| Entropy arm, its start time | `entropy_fill` admits it and records the start at the ED command; Resolve services its terminal | `entropy_fill`'s per-read check | as `energy_scan` (base); one foreground context, with the association pause permitted to STOP an arm from an interrupt; the check reads the phase, the clock and EVENT_STATUS in the word's masked read section |
| Crypto hooks | build options, once per image | Mbed TLS, the module | comptime |

### 3. Events × phases

"Return" means return the counter under proposal 3's rule. A cell that names a base cell applies it
unchanged.

| Event | D | I | R | Rw | Q | B | A | C | T | W | M | K |
| --- | --- | --- | --- | --- | --- | --- | --- | --- | --- | --- | --- | --- |
| Radio deadline, far stage | stale: teardown disarmed it; clear the latch | impossible without Q | impossible without Q | impossible without Q | launch stage (proposal 6): retire the I, R or Rw owner (quiet RX: STOP; owned frame: a complete one is delivered unACKed, an incomplete one is `rx_error.aborted`); then route, check, arm, or `missed` and return | impossible: `transmit` is Busy in B and untimed `transmit` is Busy in Q | with Q: finish the ACK first; if its terminal comes after the launch tick minus the stage lead, `missed` and nothing taken | impossible (as B) | impossible (as B) | impossible (as B) | `energy_scan` and `cca` are Busy in Q; an entropy arm admitted in Q (table 4) ends first, and if its terminal comes after the launch tick minus the stage lead, `missed` and nothing taken | impossible: K follows a C/T break, never coexists with Q |
| Radio deadline, window start | stale: Disable cancels windows; clear the latch | open RX on the window channel: Rw | quiet: retune to the window channel (Rw); owned frame or a response window: record, open on the continuation | record the successor | as the underlying I, R or Rw; a window that would end after the launch tick is closed by the launch stage | record; open on the next idle continuation if before its end | record; open on the continuation after the ACK | record, as B | record, as B | record, as B | record, as B | record; open on the continuation after K |
| Radio deadline, window end | stale; clear | drop the record (never opened) | drop the record | close unless an SFD owns the frame; with an explicit receive or idle RX request, continue as R instead | as the underlying I, R or Rw | drop the record | the window frame's ACK finishes; continue per idle policy | drop the record | drop the record | drop the record | drop the record | drop the record |
| RX_DONE, version 2, ACK wanted | base (stale) | base (stale) | build, seal, check `E` against the budget, notify or withhold | as R | as R if the longest ACK ends before the launch tick minus the stage lead; else deliver unACKed | as R | base (fault on the retiring arm) | base (stale) | base (stale) | match as enhanced ACK | base (stale) | base K rule |
| TIMER0 overflow | base | base | base (response cutoff role) | base R cell | base cell of the underlying phase; the launch role is not armed before the launch stage | base (backoff role) | base | timed: MAC has started CCA→TX; await SFD as untimed. Untimed: base | timed: MAC has started TX; await SFD as untimed. Untimed: base | base | base | base K rule |
| Busy CCA | base (stale) | base (stale) | base (stale) | base R cell | impossible (no CCA before launch) | base | base | timed: return, `channel_access_failure`, no backoff. Untimed: return, then base | impossible | base | base | base K rule |
| TX_ABORT 19, `TX_SECURITY_ERROR` | stale | stale | stale | stale | stale | stale | stale | `failed`, no retry; counter spent and reported, never returned; reason kept | as C | fault: the engine has no work after TX_DONE | stale | fault: base K rule for a foreign reason |
| RX_ABORT 19, `ENHACK_SECURITY_ERROR` | stale | stale | co-latched with a completed ACK-eligible v2 RX_DONE: as A; otherwise fault | as R | as the underlying phase | as R | ACK not sent: deliver with `ack_sent` false, any counter already taken reported spent; engine off after retirement; no fault | base RX_ABORT fault | base RX_ABORT fault | base RX_ABORT fault | base RX_ABORT fault | fault |
| Engine or DMA read-back mismatch | impossible (engine programmed only at a launch command or ACK build) | impossible | impossible | impossible | launch stage: `failed` before any command; return | impossible | withhold the ACK; deliver with `ack_sent` false; counter reported | untimed launch command: `failed`; return | as C | impossible | impossible | impossible |
| AES block `Timeout` in Resolve's levels 1–3 seal (`ack_aes.zig`) | impossible (Resolve seals only at an ACK build or launch command) | impossible | impossible | impossible | launch stage: `failed` before any command; return | impossible | withhold the ACK; deliver with `ack_sent` false; counter reported | untimed launch command: `failed` before any command; return | as C | impossible | impossible | impossible |
| ED_DONE, or RX_ABORT (reason ED_ABORT or ED_COEX_REJECT), of the entropy arm | impossible (the arm runs in M) | impossible | impossible | impossible | impossible | impossible | impossible | impossible | impossible | impossible | keep the checked words and use proposal 10's outcome table. Driver STOP ends the arm without charge. A fault re-applies the D cell | impossible (K follows a TX break, never an ED; an ED refusal ends M as Aborted) |
| TX_ABORT 18, coex break (C6) | coex | coex | coex | coex R cell | coex cell of the underlying phase | coex | coex | timed or untimed: coex Break TX and K; a timed one is never `missed` (proposal 12), its counter spent and reported | as C | coex | coex | coex |
| PTI at an arm (C6) | no writes | RX-AT MIDDLE before a window's RX_START | LOW (coex); RX-AT MIDDLE when retuning into Rw | RX-AT MIDDLE kept to window end | no change until the launch stage, which writes TX-AT MIDDLE before enabling the TIMER0 route | LOW (coex) | ACK MIDDLE (coex) | timed: TX-AT MIDDLE before the route; untimed: MIDDLE (coex) | as C | coex | coex | coex K rule; restore the saved scene |
| Deadline latched at a foreground handoff | stale; clear | Resolve services it before the call's commitment | as I | as I | as I: the launch may have happened, and the call then sees C or T | as I | as I | as I | as I | as I | as I | after K retires |

### 4. Entry points × phases

| Call | D | I | R | Rw | Q | B | A | C | T | W | M | K |
| --- | --- | --- | --- | --- | --- | --- | --- | --- | --- | --- | --- | --- |
| `Radio.init` | base | base | base | Busy | Busy | base | base | base | base | base | base | base |
| `Radio.deinit`, `disable` | base | base; cancels windows | base; cancels windows | base R cell; cancels both windows | Close ends the queued TX `aborted`, then the underlying phase's base cell | base; cancels windows | base; cancels windows | base; cancels windows | base; cancels windows | base; cancels windows | base; cancels windows | base |
| `enable` | base | base | base | base R cell | base cell of the underlying phase | base | base | base | base | base | base | base |
| `sleep` | base | base; a window not yet started is kept | base; kept | base R cell: ends the open window, keeps the next | ends the queued TX `aborted`, then the underlying phase's base cell | base; kept | base; kept | base; kept | base; kept | base; kept | base; kept | base |
| `receive` | base | base | base | base R cell; the request outlives the window end | Busy | base | base | base | base | base | base | base |
| `receive_at` | InvalidState | record | record | record the successor | record | record | record | record | record | record | record | run after masked recovery |
| `transmit`, untimed | base | base | base | base R cell; the window ends | Busy | base | base | base | base | base | base | base |
| `transmit`, timed | InvalidState | Q, or the launch stage if within the stage lead | Q; keeps receiving | Q; the window runs until the launch stage | Busy | Busy | Q; the ACK finishes first | Busy | Busy | Busy | Busy | run after masked recovery |
| `energy_scan`, `cca` | base | base | base | base R cell | Busy | base | base | base | base | base | base | base |
| `rssi` | base | base | base | base R cell | base cell of the underlying phase | base | base | base | base | base | base | base |
| `entropy_fill` (port; the `.entropy` hook) | SAR read if `Node.init` has switched the source on; else with RF not held and the SAR ADC free, SAR on for this draw; else take the RF lease as Enable does, run the arm, release as Disable does | run the arm, then I | quiet: run the arm, then R resumes; owned frame: wait | wait for the window end | the underlying phase's cell, the arm admitted only if its terminal comes before the launch tick minus the stage lead; else wait for the launch to finish | wait | wait | wait | wait | wait | wait | wait for K to retire |
| observation group, `Radio.ieee802154_radio`, `fault_pending`, `poll`, `set_notify` | base | base | base | base R cell | base cell of the underlying phase | base | base | base | base | base | base | base |
| settings setters except `set_rx_on_when_idle(false)`; `set_accept_unaddressed` as `set_pan_coordinator` | base | base | base | base R cell | base cell of the underlying phase | base | base | base | base | base | base | base |
| `set_rx_on_when_idle(false)` | base | base | base | the window stays open to its end | closes idle RX, keeps the queued TX | base | base | base | base | base | base | base |
| source-match calls | base | base | base | base R cell | base cell of the underlying phase | base | base | base | base | base | base | base |
| key, CSL and probing setters, `clock_accuracy` | run | run | run | run | run; the launch stage uses the slot as it is then | run | run; the ACK in progress keeps its key | run; the attempt in progress keeps its key | as C | as C | run | run after masked recovery |
| `set_alternate_short_address`, `set_deliver_bad_fcs` (null) | Unsupported | Unsupported | Unsupported | Unsupported | Unsupported | Unsupported | Unsupported | Unsupported | Unsupported | Unsupported | Unsupported | Unsupported |
| blocking wrappers | base | base | base | run; the wrapped call's Rw cell applies | run; the wrapped call's Q cell applies, Busy retried to the deadline | base | base | base | base | base | base | base |

In the `entropy_fill` row, "wait" means the foreground polls, sleeping a scheduler tick between polls
(proposal 10; with no running scheduler the poll repeats at once, and in an interrupt the draw gives
up with `EntropyUnavailable`, as the draw-outcome table's Busy row says), until Resolve leaves the
phase, which
each such phase does without foreground work within a bound (B: the CSMA budget; Rw: the window
length; Q: the stage lead and the TX; the others: the terminal watchdog, table 7), and then
applies the new phase's cell. The draw has one foreground context. The association pause can
STOP its arm from an interrupt, as described in proposal 10. A starved R holds no owned frame,
so it is quiet and runs the arm.

### 5. Timing budget

Values from esp-ieee802154.md table 5 are not repeated. Step 2 advertises the enhanced ACK and TX
security bits with the enhanced opt-in. Step 4 measures their GAP rows on both chips and clears
each capability bit whose qualification fails.

| Quantity | Value | Source | Used in |
| --- | --- | --- | --- |
| Turnaround | 192 µs | IEEE 802.15.4-2015 aTurnaroundTime | ACK budget, ACK CSL reference |
| SHR, PHR | 160 µs, 32 µs | IEEE 802.15.4-2015 O-QPSK PHY | ACK SFD estimate |
| END to service sample, `E` | 64 µs design allowance, the post-ACK ISR entry allowance (`ack_stop_irq_entry_budget_us`) applied to RX_DONE | esp-ieee802154.md table 5; `bench_sfd_service_latency` qualifies it for masks up to its tested length | ACK budget check |
| ACK budget `B` | `192 µs − setup lead − guard`; provisional setup lead 48 µs and guard 16 µs on both chips, giving `B = 128 µs` | esp-ieee802154.md table 5, "Immediate ACK and Pending"; GAP-enhack qualifies the lead and guard. `E` already includes RX_DONE lag | notify only if `(now − service sample) + E ≤ B` |
| Enhanced ACK build, seal setup, notify | GAP-enhack | measured | must fit `B` |
| MIC-only ACK, AES blocks | GAP-enhack | measured; C6 TRM v1.2 §19.4 | the same budget; over it, levels 1–3 are withheld |
| Foreground masked sections this design adds: `hal.aes.crypt` per OpenThread block (clock, reset, key load, one block), `hal.sha` per block, an entropy read on either path (check, one word, check) | GAP-mask | measured | each must stay within the mask length `bench_sfd_service_latency` qualifies, or that bench is extended to it before `E` is relied on |
| Launch-command work in Resolve: counter, CSL IE, engine setup and read-back, DMA copy and read-back; levels 1–3 CPU MIC over the frame; for a CSL launch, the masked wait for `T` (up to `tx_preparation_lead_us`, 64 µs, about twice that when a miss reseals, plus the sealing of each pass) | GAP-launch, GAP-mic | measured | untimed: must fit the quiet-slot budget (esp-ieee802154.md table 5, "CSMA backoff and CCA"); timed: part of the stage lead. The whole masked section, a CSL launch's wait included, must stay within the mask length `bench_sfd_service_latency` qualifies (proposal 2's condition on `E`), or that bench is extended to it first. Step 4 clears `transmit_security` if a budget is exceeded |
| Command to end of SFD, direct and CCA→TX (launch offset) | GAP-launch | vendor leads TX 98 µs and CCA→TX 256 µs are provisional (esp-ieee802154.md table 5). ESP-IDF subtracts only the lead from the end-of-SFD time (`ieee802154_transmit_at`); whether that lead includes the SHR is unverified | launch tick, untimed CSL phase |
| TIMER0 start skew `S` | design bound on the masked span from the clock read to the TIMER0 start write | design choice; GAP-launch checks it | timed launch lateness; the skew check of proposal 6 |
| Stage lead | a design constant ≥ masked service latency + launch-command work + `S` | design choice; checked by GAP-launch | far stage |
| RX ramp | 146 µs, provisional | vendor `IEEE802154_RX_RAMPUP_TIME_US`; GAP-ramp | window start |
| SFD and END service error | from the SFD service bound | `bench_sfd_service_latency` | CSL uncertainty (GAP-csl) |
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
| OpenThread `radio.h`, `mTxDelay` | `tx_at_us` is the end of the SFD; never early, late by at most `S`; `missed` only when nothing started | launch in the past, on the wrap, just inside the stage lead, and a skew-check failure with and without the TIMER0 latch |
| OpenThread `radio.h`, `otPlatRadioReceiveAt` | a window never delays or refuses another operation | windows against every phase in the reference model |
| IEEE 802.15.4-2015 §9.2.2 (nonce uniqueness) | a returned counter is never sent twice | take, raise, key replacement and return in every order |
| FIPS 180-4 | the streaming SHA-256 equals `std.crypto` for every length around block boundaries, with the hook succeeding and failing | hardware test; host test of the fallback |
| SEC 1, NIST P-256 | the hardware multiply and the replacements give the same points as Mbed TLS software | hardware test with fixed scalars, the least and the greatest scalars, points with a small x, the generator, products of products, and an off-curve point |

### 7. MAC timer roles

| Resource | Role | Phases | Rule |
| --- | --- | --- | --- |
| TIMER0 | backoff slot | B | base |
| TIMER0 | response-window cutoff | R after a Pending ACK | base; dropped at a timed launch stage |
| TIMER0 | timed launch, route to TX_START or ED_TRIG_TX | C, T after Q | stopped and cleared, route enabled with the overflow event enabled in EVENT_EN, then started by the launch stage; the route is disabled at SFD, miss or abort |
| TIMER1 | terminal watchdog, STOP | every live terminal wait; off in I and quiet R | base "Terminal deadline arming" |
| TIMER1 | terminal watchdog for a timed C or T | from the launch stage | armed before TIMER0 starts, from the same clock read: `(tick − now1)` + launch lead + longest PPDU airtime + `G`, the base CCA→TX and direct-TX budgets shifted by the wait to the tick |
| Radio deadline | far stage, window boundaries | Q, windows | earliest live deadline; compared after arming; slot 29 |

## Test plan

| Level | What runs | What it proves |
| --- | --- | --- |
| Host unit | the reference model and matrix extended with Q, Rw, enhanced A and timed C/T: every cell of tables 3, 4 and 7, K in the coexistence matrix; the entropy read check with a word read before the RX ramp, after each latched terminal, after a preemption past the arm, and with the SAR source switched off or RF held between the checks | the tables |
| Host unit | the port's source check: every `register_chipv7_phy` and `phy_wakeup_init` call after a `hold_rf`, every `phy_close_rf` before a `release_rf`, and a fixture function without the hold that it rejects | the RF holds on every PHY path |
| Host unit | the shared key, counter-return, seal-history and probing code under both drivers' tests | one counter rule on both chips |
| Host unit | Annex C vectors through the ESP seal paths; the `ecp.c` replacements with a fake hardware multiply, called through `ecjpake`, `ecdsa` sign and verify, `pk`, and `mbedtls_ecp_gen_key`, and each `hal.ecc` error; the AES and SHA hooks failing | crypto routing and fallback |
| Hardware self-test | SHA-256 and P-256 against `std.crypto`; AES-CCM* against Annex C; the SAR entropy source on and off | the accelerators |
| Hardware self-test | GAP-rng: the RNG in D with no source, with the SAR source, in the entropy arm, in R, and in portable Sleep (phase I), on both chips, and on the C6 with Wi-Fi and with BLE holding RF | which states have a running source (proposal 10) |
| Hardware self-test | GAP-enhack, GAP-launch, GAP-mic, GAP-mask, GAP-csl, GAP-ramp, GAP-filter, GAP-erase, measured against a peer with hardware SFD capture | table 5 |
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
   and `enhanced_ack` and `transmit_security` true with `ieee802154_enhanced`. Step 4 measures
   GAP-filter, GAP-enhack and GAP-launch and clears the corresponding capability if qualification
   fails. The entropy arm and `entropy_fill` compile with `rng_sar_entropy` alone, which the host
   tests cover. Step 2 also adds the H2 portable RF hold and release and removes its build guard
   and source-check exemption. The legacy driver is unchanged. Gate: `image_compare.sh` unchanged
   for every other image.
3. **Timed TX and receive windows**: radio deadline, Q, TIMER0 launch route;
   `transmit_timing` and `receive_timing` true; coexistence scenes on the C6. Gate as step 2.
4. **Examples and hardware run**, GAP-rng among them, and the flash threshold option if David
   accepts it.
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
  example copies); `hal/radio/ble/smp_hardware.zig` (another user of the AES and ECC blocks).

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

Step 4 capability qualification and GAP-rng before the example ships (each GAP is a hardware
self-test):

- GAP-enhack: build, seal and notify time against `B`; the MAC's behavior on a late notify.
- GAP-launch: command to end of SFD, direct and CCA→TX, the start skew `S` and the launch-command
  work, on both chips.
- GAP-mic: CPU MIC time for levels 1–3 at the launch command, and every security level on air
  against a peer that verifies it.
- GAP-mask: the foreground masked sections this design adds, against the qualified mask length.
- GAP-csl: CSL phase error for untimed TX and for ACKs, reported as uncertainty.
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
