# EFR32 radio: RAIL, IEEE 802.15.4 and Bluetooth LE

Covers: port/silabs/efr32/src/hal/radio/, port/silabs/efr32/tools/, examples/silabs/efr32/

Status: linking RAIL and the radio trial are implemented. The portable driver and Bluetooth are designs.

Sources: "SDK" is Silicon Labs' Simplicity SDK 2026.12.0, "RM" the EFR32xG24 reference manual
Rev 1.1, "SCH" Seeed's XIAO MG24 schematic v1.1.

## Purpose

The EFR32MG24 radio behind the interfaces the rest of the tree already uses:
[`IEEE802154_Radio`](ieee802154.md) for Thread, the radio co-processor, the sniffer and Zigbee, and
`HCI_Transport` for the shared [Bluetooth host](ble-host.md). An image that does not ask for a radio
downloads, links and reserves nothing for it.

The port itself, its clocks and its phases are in [efr32mg24.md](efr32mg24.md).

## What the radio needs

The reference manual describes the radio only in outline (RM chapter 5) and documents none of its registers.
Silicon Labs' closed library, RAIL, is the only documented way to use it. Zephyr uses the same
libraries.

| Part | Licence | Needed for | How it is used |
| --- | --- | --- | --- |
| RAIL library | unclear: Zlib or the Master Software License Agreement (MSLA) | everything | linked, downloaded by the person who builds |
| RAIL radio settings and output power tables (source) | Zlib | everything | compiled |
| Radio AES and Secure Engine drivers (source) | Zlib | frame security, keys | read as reference for Zig drivers |
| Bluetooth link layer library | unclear, as RAIL | Bluetooth | linked, downloaded by the person who builds |
| `libbgcommon`, the buffer pool under the link layer | MSLA | Bluetooth | linked, downloaded by the person who builds |
| Prebuilt OpenThread and coexistence plugins | MSLA | nothing | not used |

The SDK contradicts itself on RAIL and the link layer. Its `License.txt` puts all libraries under the MSLA except
two directories, which it puts under Zlib. Those are the directories where the two libraries lived in earlier
releases; this release moved them and did not update the text. The component files of both libraries say MSLA.
Zephyr's module lists both as Zlib, from the earlier paths.

Zlib allows redistribution. The MSLA does not allow publishing the files, limits them to Silicon Labs
chips, and forbids reverse engineering; it allows shipping them inside firmware for those chips.
Therefore the port treats every closed library as MSLA:

- No closed library is committed or mirrored. The build downloads it from Silicon Labs, only when an image sets
  a radio option, whose name and help text say which licence applies.
- The design holds under either reading. A clear Zlib statement from the vendor would only allow a mirror.
- The [nRF SoftDevice Controller](nrf-ble.md) is the precedent for a vendor library behind an option.

Alternatives for Bluetooth: no Bluetooth on this chip, or a link layer of our own on RAIL's
Bluetooth physical layer. The second is as large as the rest of the port together.

## Getting the libraries

Zig's package manager cannot fetch them: the SDK repository stores libraries through Git LFS, so an
archive holds only pointers, and an archive of the whole SDK is well over 100 MB. The port has a small host tool instead.

- `tools/fetch_sdk.zig` reads `tools/sdk_manifest.zon`: SDK version, and the path, SHA-256 and size of each file.
- It downloads each file from the vendor's public servers, straight for source files and through the
  LFS batch interface for libraries, using host curl. The tool verifies each size and SHA-256 before writing
  it to the local Zig build cache. A matching build reuses that cache entry.
- The manifest has one set for the radio, one for multiprotocol and one for Bluetooth. A build
  step pulls only the sets its options need.
- In the EFR32 examples, `-Drail-msla=true` enables the `rail_*` images. An optional
  `-Dsdk_path=<absolute SDK root>` takes the files from a local copy, with the same size and hash checks.
  The offline files are build inputs, so changes invalidate the cache entry.
- Applications call the EFR32 port's `link_rail_msla` for their firmware and set
  `microzig_options.hal.radio` to enable the RAIL vectors. The build exposes the vendor API as
  `@import("rail")`.
- An update of the SDK changes the version and the manifest in one PR.

## Linking RAIL

- **Library variant.** The LLVM build, `librail_efr32xg24_llvm_release.a`. Its enums use the same C ABI as the
  translated headers; the GCC build uses short enums and would corrupt structures. The "release" variant expects the
  Non-secure peripheral addresses that [startup](efr32mg24.md#startup-sequence) sets up.
- **Platform functions.** For IEEE 802.15.4, RAIL calls a dozen functions of the vendor's platform code: clock gate,
  critical and atomic sections, chip revision, clock rates, two GPIO writes and one DC-DC setting.
  `hal/radio/platform.zig` implements them over the HAL. The build fails on any other unresolved symbol, so an
  SDK update that needs more says so. C library routines come from `modules/foundation-libc` and ARM ABI
  helpers from compiler-rt. Critical sections save and restore PRIMASK. Atomic sections save and
  restore BASEPRI and apply the SDK level 3 threshold without relaxing a stronger existing mask.
  The DC-DC request changes only the PFMX timeout and restores the register clock and lock
  (RM §12.7.5, §12.7.9–11). It leaves the converter disabled.
- **Vectors.** RAIL defines the handlers of the radio blocks (AGC, BUFC, FRC, MODEM, PROTIMER, RAC, SYNTH, RFECA,
  HOSTMAILBOX, SYSRTC_SEQ, EMUDG). The HAL installs them only in radio images, at one priority
  that `radio.Options` sets. Priorities 3 through 15 are masked by RAIL's atomic sections.
  RAIL controls when the lines are enabled. An application handler on one of these lines is a compile error.
- **Hardware RAIL owns.** The radio blocks, PROTIMER, and the SYSRTC sequencer group. PRS and LDMA channels that a
  feature needs are taken through the HAL's owners.
- **Antenna.** The antenna switch needs power and a selected path before the radio is on. The trial images
  do both themselves and use the on-board antenna. The driver takes the path, on-board antenna or U.FL
  connector, from a board option.

## IEEE 802.15.4 driver

`hal/radio/ieee802154.zig` implements `IEEE802154_Radio`, and follows the state machine in
[ieee802154.md](ieee802154.md) and the decisions in [ieee802154-enhanced.md](ieee802154-enhanced.md).
Its own phase, ownership, event and entry point tables are written and reviewed before the
code, after the radio trial has answered the questions below.

| Interface | RAIL |
| --- | --- |
| `receive`, `sleep`, `disable` | `sl_rail_start_rx`, `sl_rail_idle` |
| `receive_at`, timed transmit | scheduled RX and TX on RAIL's microsecond clock |
| CSMA, `cca`, `energy_scan`, `rssi` | CSMA and LBT transmit, RSSI average |
| Filtering, coordinator, promiscuous mode | `sl_rail_ieee802154_set_addresses` and the matching calls; it holds three address sets, enough for the alternate short address |
| Immediate ACKs | sent by hardware, frame pending set through `sl_rail_ieee802154_toggle_frame_pending` in the data request event |
| Enhanced ACKs | built by `drivers/src/ieee802154/ack.zig`, passed to `sl_rail_ieee802154_write_enh_ack` in the same event. RAIL passes version-2 frames only with `SL_RAIL_IEEE802154_E_OPTION_GB868`, and raises the event for data frames only with data frame pending on. Early frame pending raises it before the payload |
| Frame security | not in RAIL: `drivers/src/ieee802154/ccm.zig` over the RADIOAES block, which needs its own clock and the radio's, and a mask descriptor before the key |
| `now_us` | RAIL's 32-bit microsecond clock, extended to 64 bits |
| Bluetooth beside it | the multiprotocol library, selected at comptime |

The driver reuses the pure frame, ACK and CCM code in `drivers/src/ieee802154/`, as the nRF52840 and ESP
drivers do. It adds nothing to the shared interface.

## Bluetooth LE

The vendor's link layer gives an HCI controller; `hal/radio/ble.zig` puts it behind
`HCI_Transport`. It needs the multiprotocol RAIL library, a memory pool, random numbers, AES and a
sleep timer, all from the HAL. Pairing uses the Secure Engine through `SMP_Crypto`. With both radios
on, RAIL's scheduler shares the antenna. How the 802.15.4 driver reports a preempted operation follows
[nRF coexistence](nrf-ble-ieee802154-coex.md).

## Invariants

- **Opt-in.** Without a radio option, an image has no radio download, symbol, vector or RAM.
- **Nothing restricted in the tree.** No closed library, nor any other file under the MSLA, is committed,
  attached to a release or stored in the CI cache, which pull requests from forks can read.
- **Pinned.** Every downloaded file is checked against a hash in the repository.
- **RAIL calls** come from one owner: the radio driver, in foreground code with the radio lines masked, or in RAIL's own
  callback.
- **Portable code stays portable.** Nothing under `drivers/` names RAIL.

## Radio trial

The trial images answer these on a board, before the driver is designed in detail:

| Question | Test |
| --- | --- |
| Does RAIL run on our startup, clocks and vectors? | `sl_rail_init`, calibration and receive, with no assertion |
| Is the crystal tuning right? | HFXO against the sniffer clock, LFXO against TIMER1 |
| Does the antenna selection work? | signal strength on both paths |
| Is there time to build a secured enhanced ACK? | time from the data request event to the last moment `write_enh_ack` succeeds, against the cost of the ACK and its CCM on RADIOAES |
| Can a frame be secured at launch? | rewrite the transmit buffer in the channel clear event, as [decision 3](ieee802154-enhanced.md#3-counter-and-encryption-at-launch-not-at-submission) asks, and check it at the receiver |
| How exact are timed operations? | requested against captured start times |
| Which events come, and what does a call do while a frame arrives? | every callback recorded, with the call stepped across the frame |
| What does it cost? | flash, RAM and interrupt load of the trial image |

If a frame cannot be secured at launch, the driver takes the counter at submission and holds back ACKs that would use a
higher one, or reports the limit in `capabilities`. That choice is made with the measurement.

### Link

The `rail_link` image stays in EM0. It starts the 39 MHz IEEE 802.15.4 PHY in promiscuous
mode on channel 25, then sends a short broadcast at 0 dBm once per second. RAIL maintains
the RX state after RX and TX. Foreground code serializes the RAIL calls and owns the UART.
The callback reads packet metadata and copies a bounded prefix into a 64-frame print queue
before the RAIL packet expires. If serial output falls behind, the foreground reports the
number of frame records dropped. Invalid packet-info results and failed packet-details calls
have separate counters. The report includes the first and last failing details status.
The callback records calibration requests and TX completions. It saves the first eight
assertion codes and line numbers for foreground printing and counts any further assertions.
Short interrupt-masked sections protect queue access and counter snapshots.
The foreground reports every five seconds. PASS requires an RX frame and a TX completion
without a radio error or assertion. A full print queue does not make the radio trial fail.

For frequency offset, the SDK's public `sl_rail.h` describes a live synthesizer estimate and
warns that a radio state transition can replace it. The link image samples at primary sync-word
detection, attaches the value to the next successful completion, and discards it on RX errors or
when sync and completion arrive together. The IEEE 802.15.4 public header gives no PHY-specific
guarantee that this estimate is populated. A zero is a reported synthesizer value and is
insufficient evidence of matching clocks.

### Link measurements

`rail_measure` uses the same RAIL startup and PA configuration as `rail_link`. It stays in EM0
on channel 25 at 0 dBm. The foreground owns the schedule, packet FIFO submissions, antenna
switch, trims and UART. The callback records events and timestamps, copies peer sequence and RSSI
before the RAIL packet expires, and requests calibration. The foreground snapshots these records
with interrupts masked and services calibration between operations. It waits for a terminal event
or aborts on a bounded timeout before submitting again. Each phase reports a local verdict.

| Phase | Measurement and output |
| --- | --- |
| HFXO | Sweep symmetric code changes around the active XI/XO pair with the radio idle, alternating one-code writes and allowing each step to settle (RM §9.2.3.8 and `HFXO_XTALCFG`, SDK `em_cmu.c` oscillator access sequence). Print actual TX preamble timestamps. Compare their slope to the sniffer's hardware SFD timestamps. The fixed RAIL schedule also lets a capture estimate the slope from sequence numbers alone. Restore the active trims. |
| LFXO | Sweep from the startup value to the largest load, changing CAPTUNE by one code while CAL synchronization is idle (RM §9.5.3.8), and restore the startup value after measuring. Print signed parts per billion from SYSRTC edges against TIMER1. The host combines that ratio with the board-setting HFXO ratio to propose the closest measured `lfxo_tuning` and `hfxo_tuning` relative to the peer. Factory or manufacturing trims may override the HFXO board option. |
| Antenna | Alternate PB4 between the on-board and U.FL paths with the radio idle (SCH sheets 4–6). Tag broadcasts with the path and print path and RSSI for received Nordic coexistence broadcasts. |
| Loss | Broadcast and listen at startup trims on the on-board path. Tag sequenced frames with the loop and phase, and print completed TX and received peer sequences. The host counts MG24 broadcasts captured by the sniffer and compares the MG24's receive log with peer broadcasts captured inside the loss interval. The reverse measurement is relative to what the sniffer heard. |
| Timed | Reduce the submission lead and report start offset extrema and median, misses, submit rejections and the shortest tested lead with all starts observed. TX uses RAIL's captured on-air preamble start. RX uses the RAIL time read on entry to the scheduled-window start event, so it includes callback delivery latency and measures the start of receiver turn-on (SDK `sl_rail.h` and `sl_rail_types.h`). |
| Cost | Sample DWT cycles around the RAIL vector handlers and inside the callback. Print IRQ and callback cycles per TX in idle-to-idle runs, idle RX interrupt load from quiet windows, and RX cycles per frame after subtracting the measured quiet-window rate. IRQ cycles include callback cycles and omit exception entry and exit and the sampling code. |

The broadcast payload identifies the trial (`RM24`), phase, setting, loop and sequence. The
HFXO setting is XI CTUNE, the link setting is the antenna path, and the timed TX setting is the
index in the descending lead sweep. See `rail_measure.zig` for the schedule.

Build and flash `rail_measure` with `zig build -Drail-msla=true -Dexample=rail_measure -Doptimize=ReleaseSmall`
from the EFR32 examples directory. Record its UART at 115200 baud. Flash
`xiao_nrf52840_sense_ieee802154_sniffer` from the Nordic examples and capture with the
`microzig_802154.py --channels 25 --port <sniffer port> --output <capture>` script in
`scripts/ieee802154_sniffer`. Hold the MG24's reset button, start the capture and the log, release the
button and record a whole loop. The capture and the log must each hold a single run, and the script
rejects one in which the loops start again. For the reverse measurements and receive cost, run
`xiao_nrf52840_sense_coex` on another nRF52840. A sniffer on its own is passive. Run
`python3 tools/rail_measure.py <capture> <UART log>` from the EFR32 examples directory to print the
crystal, RSSI and loss tables.

### Acknowledgment and launch

`rail_ack` runs on the MG24 and `xiao_nrf52840_sense_selftest_ieee802154_rail_peer` on an nRF52840.
Both follow the schedule in `examples/silabs/efr32/src/rail_ack_plan.zig`, where the sequence number of
a frame is the number of its trial. The peer paces the sweep, so the boards start in any order.

| Part | Owner | Rule |
| --- | --- | --- |
| Trial sample, frame counter, prepared frame | RAIL callback | the foreground takes a sample, or loads a launch, with the RAIL lines masked |
| Transmit FIFO | foreground until CSMA starts, then the callback and the radio | application memory with a fixed start offset, so the offset of each octet is known |
| RADIOAES descriptors | callback, or the foreground with the lines masked | static, because the engine can still use them after a timeout |
| Serial output | foreground | nothing prints from the callback |

**Enhanced ACK.** The data request event is the earliest one in which RAIL allows
`sl_rail_ieee802154_write_enh_ack`. The callback waits for the rest of the header with a bound, builds and
secures the ACK, holds until the delay of the trial, and writes. The trials cross plain, software AES and
RADIOAES ACKs with short and full frames. The first step of each has no delay, so its write time is the
cost of the ACK. The others step across the end of the frame and the ACK's turnaround. The largest
write time that sends an ACK, less the cost, is the time to spare.

**Launch.** The MG24 loads a frame with zeros for counter, ciphertext and MIC. In the channel clear event it
either rewrites the FIFO memory, or, after a CSMA run with `SL_RAIL_TX_OPTION_CCA_ONLY`, writes the FIFO
and starts the transmitter itself. The public calls that write the transmit FIFO append, reset or replace
it, and RAIL does not allow a reset during a transmit. Only `SL_RAIL_TX_OPTION_CCA_ONLY` is documented for a
change of the data after the CCA. There the turnaround after the CCA depends on software. The direct
rewrite keeps RAIL's turnaround, but rests on when the radio reads the memory, which RAIL does not
document. The peer reports the frame as valid, all zeros or partly rewritten.

The trials cover the longest frame and the two shortest secured frames that Thread sends: a data
request command and data without a payload, both with short addresses, a key index and a four-octet MIC. They use
version 2, which encrypts the command identifier and so costs more AES than version 1. The rewrite starts with the
frame counter, whose offset is the same in all three. A short frame has fewer octets behind it, so more of it can
already be in the radio. Its delays step by half an octet around the time when the counter goes on the air,
less what the radio reads ahead.

The MG24's summary gives, for each frame, when the rewrite sealed on RADIOAES started and ended. The peer's gives the
last delay of a valid frame and the first of a bad one. Both count from the channel clear event, so the last
valid delay less the end of the sealed rewrite is the margin. It is slightly pessimistic, because a delay
marks the start of a rewrite.

**Controls.** An unsecured ACK written at once and a frame sealed before its submission must arrive. An ACK written
after its slot and, for each launch frame, a rewrite after its end must fail. The peer sends a trial again a few times
if it got no usable answer, or no ACK, because one lost frame also looks like that. Whatever arrives with a good FCS is
an answer and is not asked for again, except that the nRF52840 driver hides an immediate ACK of the wrong length or
number. An ACK that does not verify, a launch frame of the wrong shape and a late rewrite that reaches the air in part
break the measurement at once. A control that has failed on either board stays failed, whatever a repetition of its
trial shows. If a control breaks or a trial has no usable answer in the end, the summary is a FAIL, whatever the other
trials show. PASS says that the measurement is valid.

On the MG24 a watchdog turns a hang into a reset, which the next start reports. The peer never waits, so
its USB console stays up. A radio fault is printed and restarts the radio.

Build `rail_ack` with `zig build -Drail-msla=true -Dexample=rail_ack -Doptimize=ReleaseSmall` in
`examples/silabs/efr32`, and the peer with its name as `-Dexample` in `examples/nordic/nrf5x`.

### Events and calls in flight

`rail_events` runs on the MG24 and `xiao_nrf52840_sense_selftest_ieee802154_events_peer` on an nRF52840.
Both follow the schedule in `examples/silabs/efr32/src/rail_events_plan.zig`. The MG24 starts each trial with a
task frame, whose SFD is the time base for both boards. The peer sends its probe at a fixed time after it, or
listens for a frame of the MG24, and reports by radio what it sent and heard. The boards start in any order.
No frame is encrypted: a secured one has only the header fields.

| Phase | Trials |
| --- | --- |
| `classes` | Each class of frame, with and without an ACK request |
| `take_back` | Cancel the ACK in the filter event or in the data request event, or pause automatic ACKs before and during a frame |
| `in_flight` | One call at a delay that steps from before the preamble to the end of the ACK: receive or CSMA on the same or the other channel, both idle modes, an address change, frame detection off, a closed frame filter. A second frame shows whether the call shut the receiver |
| `cca_alone` | CCA without a transmit at steps around the start of a frame, with a scheduled transmit behind it, and stopped in each mode |
| `stop` | Stop and then idle at steps across the MG24's own transmit and across its automatic ACK. In the `held` trials the events already wait when the call comes, which shows whether it deletes them |
| `underflow` | A transmit with too few octets in the FIFO |
| `calibration` | Each calibration for temperature, then two frames |
| `lag` | RAIL's count of received octets against the air |
| `power` | Output power set in the filter event, against the ACK's strength at the peer |

| Part | Owner | Rule |
| --- | --- | --- |
| Trial record with the ring of events | RAIL callback while the trial is live | the foreground sets it up and copies it with the RAIL lines masked |
| Call under test | foreground | made at its time with the RAIL lines masked. The line has its true start |
| Progress | foreground | in the backup RAM, during a trial, between two trials and until the first trial after a reset, so that a reset costs one case at most |
| Serial output | foreground | nothing prints from the callback |

A `t` line has one trial: the calls with status, start, duration and the radio state after them, what the peer
saw, and each callback with its events, time, octets received and radio state. `held_rx` and `held_tx` say whether a
reception and a transmit ended while a `held` trial kept the interrupts masked. Times are in microseconds from the
end of the probe's SFD, or from the start of the MG24's own operation. An `s` line summarizes the repetitions
of a case for each distinct sequence of events. Events that RAIL reports in one callback are joined, because their order is unknown.

**Controls.** Each phase has undisturbed exchanges that must succeed, or a check of its own. A trial counts only with
its own evidence:

- The task, the probe and the report arrived, and the FIFO took exactly the octets of the case.
- RAIL accepted the operation that the call is to meet, and every call was made. An error status of the call under test
  is a result.
- The call came at its step, within less than half the distance to the next one. It counts from the zero of the line:
  the probe's SFD as RAIL received it, or else as the peer sent it. The steps start after the call that submits the
  operation has returned, because no other call can come before that.
- In the trials that stop the MG24's own transmit, its frame started where the sweep expects it. RAIL puts the frame off
  if the CCA finds the channel busy. The start comes from the event of the transmit. If the call deleted that, it comes
  from the event of the clear channel, which precedes the preamble by a fixed time. The line also has the start that the
  foreground reads after its calls, but RAIL documents that only for the event, so it admits no trial. The stop that
  clears events has no step just after the CCA, where it would delete both.
- In the `held` trials the events were pending when the call came. The foreground polls RAIL's radio state during the
  hold and must see the transmit or the reception end there. No earlier callback may have had the event, and the first
  completions after the hold must be the expected ones. If the call deleted it, the peer must have seen the exchange
  undamaged, and the trial without a call at the same step shows that the event waits there.

The radio state does not tell a good FCS from a bad one, and the peer does not see how its ACK arrived. So a damaged ACK
goes unnoticed if the call deletes its event. The trials that hold the reception of a probe do not have this gap.

A trial that lacks some of this is repeated a few times, and is lost if that does not help. The same holds for a control in
which a frame or its ACK was not heard. A control that went wrong is lost at once: RAIL sent an ACK that nobody asked for
or none for a frame that it received, the peer heard an ACK that is of the wrong kind or that RAIL did not report, or the
MG24's own transmit broke off or came twice. A lost trial, a cut trace or a failed call around the trials makes the phase a
FAIL. PASS says that the measurement is valid, whatever it shows.

The nRF52840 driver refuses frames that its MAC would not send, and hides an ACK of the wrong format. The peer
sends such probes through the RADIO registers while the driver is disabled. It listens until the ACK or the end of its
window. If another frame or a damaged one came instead, it reports the probe as disturbed, and the trial is repeated.
The sweeps need the driver's exact start time and use only frames that it takes.

A trial that hangs ends in a watchdog reset, and one in which RAIL asserts in a software reset. The next start
goes on behind it, and the phase is a FAIL. The same holds for a watchdog reset between two trials, as while a summary
prints, and for another one before the next trial starts.

Build `rail_events` with `zig build -Drail-msla=true -Dexample=rail_events -Doptimize=ReleaseSmall` in
`examples/silabs/efr32`, and the peer with its name as `-Dexample` in `examples/nordic/nrf5x`.

## Prior art

- **Zephyr** `drivers/ieee802154/ieee802154_silabs_efr32.c` (Apache-2.0): the same RAIL calls under
  another interface. It takes the frame counter when the frame is submitted.
- **Silicon Labs' OpenThread platform**: how the vendor maps Thread onto RAIL. OpenThread itself comes from our own
  [package](openthread.md).
- [nRF52840 802.15.4](ieee802154.md) and [ESP 802.15.4](esp-ieee802154.md): the state machine, queue and
  self-tests that this driver reuses.
- [nRF Bluetooth LE](nrf-ble.md): a closed controller under the Zig host, and one execution context for its calls.
- [Zigbee stack choice](zigbee.md): how licences are weighed for closed libraries.

## Open questions

- Bluetooth channel sounding is not available on this board: the vendor's settings exist only for 40 MHz crystals.
- Which licence covers RAIL and the link layer in the current SDK. Only the vendor can say.
- CI builds of radio images depend on the vendor's servers, and no mirror is possible while that is open.
