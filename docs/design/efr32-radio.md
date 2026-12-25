# EFR32 radio: RAIL, IEEE 802.15.4 and Bluetooth LE

Covers: port/silabs/efr32/src/hal/radio/, port/silabs/efr32/tools/

Status: design. The paths below are where the code goes.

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
  LFS batch interface for libraries, and rejects a wrong hash or size. The output is a normal Zig cache
  entry, so a file is downloaded once.
- The manifest has one set for the radio, one for multiprotocol and one for Bluetooth. A build
  step pulls only the sets its options need.
- An `sdk_path` build option uses a local copy instead, for offline builds. The hashes still apply.
- An update of the SDK changes the version and the manifest in one PR.

## Linking RAIL

- **Library variant.** The LLVM build, `librail_efr32xg24_llvm_release.a`. Its enums are 32 bits wide, as
  Zig's are; the GCC build uses short enums and would corrupt structures. The "release" variant expects the
  Non-secure peripheral addresses that [startup](efr32mg24.md#startup-sequence) sets up.
- **Platform functions.** For IEEE 802.15.4, RAIL calls a dozen functions of the vendor's platform code: clock gate,
  critical and atomic sections, chip revision, clock rates, two GPIO writes and one DC-DC setting.
  `hal/radio/platform.zig` implements them over the HAL. The build fails on any other unresolved symbol, so an
  SDK update that needs more says so. The C library functions come from `modules/foundation-libc`.
- **Vectors.** RAIL defines the handlers of the radio blocks (AGC, BUFC, FRC, MODEM, PROTIMER, RAC, SYNTH, RFECA,
  HOSTMAILBOX, SYSRTC_SEQ, EMUDG). The HAL installs them only in radio images, at one priority
  that `radio.Options` sets. An application handler on one of these lines is a compile error.
- **Hardware RAIL owns.** The radio blocks, PROTIMER, and the SYSRTC sequencer group. PRS and LDMA channels that a
  feature needs are taken through the HAL's owners.
- **Antenna.** The board powers the antenna switch and selects a path before the radio is on. The board
  option picks the on-board antenna or the U.FL connector.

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
| Enhanced ACKs | built by `drivers/src/ieee802154/ack.zig`, passed to `sl_rail_ieee802154_write_enh_ack` in the same event |
| Frame security | not in RAIL: `drivers/src/ieee802154/ccm.zig` over the RADIOAES block |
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

Phase 2 answers these on a board before the driver is designed in detail:

| Question | Test |
| --- | --- |
| Does RAIL run on our startup, clocks and vectors? | `sl_rail_init`, calibration and receive, with no assertion |
| Is the crystal tuning right? | frequency offset and packet loss against a known peer |
| Does the antenna selection work? | signal strength on both paths |
| Is there time to build a secured enhanced ACK? | time from the data request event to the last moment `write_enh_ack` succeeds, against the cost of the ACK and its CCM on RADIOAES |
| Can a frame be secured at launch? | rewrite the transmit buffer in the channel clear event, as [decision 3](ieee802154-enhanced.md#3-counter-and-encryption-at-launch-not-at-submission) asks, and check it at the receiver |
| How exact are timed operations? | requested against captured start times |
| What does it cost? | flash, RAM and interrupt load of the trial image |

If a frame cannot be secured at launch, the driver takes the counter at submission and holds back ACKs that would use a
higher one, or reports the limit in `capabilities`. That choice is made with the measurement.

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
