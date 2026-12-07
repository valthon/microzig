# IEEE 802.15.4 enhanced MAC: secured ACKs, CSL and timed radio (design)

Covers: drivers/src/base/IEEE802154_Radio.zig, drivers/src/ieee802154/, port/nordic/nrf5x/src/hal/radio/ieee802154.zig, port/nordic/nrf5x/src/hal/ecb.zig

## Purpose

Thread 1.2 and later need a radio that answers IEEE 802.15.4-2015 frames with secured enhanced ACKs,
and that sends and listens at exact times. This doc defines those contracts in `IEEE802154_Radio`
and how the nRF52840 driver meets them. It extends [ieee802154.md](ieee802154.md): everything there
still holds. The ESP32-H2 and C6 implement the same contracts later.

It is the first step of [#50](https://github.com/valthon/microzig/issues/50). It does not verify
received frames (the stack does), and it does not implement Thread Direct's multipurpose frames or
`otPlatRadioScheduleTx`, which no OpenThread code calls yet.

This is a design. The code does not exist yet.

## Code map

Planned:

- `drivers/src/base/IEEE802154_Radio.zig`: the contracts in [Interface](#interface).
- `drivers/src/ieee802154/frame.zig`: 2015 header parsing, filtering and ACK matching.
- `drivers/src/ieee802154/ack.zig`: builds an enhanced ACK, its CSL and link-metrics IEs.
- `drivers/src/ieee802154/ccm.zig`: CCM* over a block cipher the caller passes in.
- `port/nordic/nrf5x/src/hal/ecb.zig`: one AES-128 block on the ECB peripheral.
- `port/nordic/nrf5x/src/hal/radio/ieee802154.zig`: the driver.

The three `drivers/src/ieee802154/` files are pure: no clock, no registers, no allocation. The ESP
driver will use the same ones.

## Decisions

### 1. The radio owns the frame counter

A secured ACK leaves 192 µs after the frame it answers, so the driver must pick its frame counter.
Data frames draw from the same counter under the same key. Two owners would reuse a nonce, so
`enhanced_ack` with security requires `transmit_security`, and both take keys and counters from the
driver. Nordic, Zephyr and ESP-IDF all reach the same conclusion.

### 2. A counter belongs to a key

OpenThread sets the counter to zero and then rotates the keys. Radios with one global counter then
answer frames that still use the previous key with low counters, which that key has already spent.
Here each of the three key slots has its own counter:

- Installing a key whose bytes are already in a slot keeps that slot's counter.
- Installing a new key starts at the `frame_counter` given with it.
- Nothing lowers a counter while its key is installed.

### 3. Counter and encryption at launch, not at submission

The driver writes the counter, the CSL phase and the ciphertext in the interrupt that starts the
frame on air, after CCA has passed. Counters then go out in order even when an ACK was sent during
the backoff, and a busy channel spends none. The packet buffer holds zeros where the ciphertext and
MIC will go until they are computed, so a late CPU sends a frame the peer rejects, never plaintext.

A retry repeats the same counter and bytes, so a receiver that only lost our ACK sees a duplicate.
A frame with a CSL IE is the exception: its phase has changed, so it takes a new counter.

### 4. ECB, not the CCM peripheral

The nRF52840's CCM block only does Bluetooth's packet format: its nonce is built from a BLE packet
counter and its associated data is one octet. CCM* for 802.15.4 runs block by block on ECB, as
Nordic's driver does on this chip. A BLE image goes through MPSL, which owns ECB there.

### 5. Opt-in

`HAL_Options.ieee802154_enhanced`, off by default, adds all of this at comptime. With it off the
capability bits are false, the new vtable slots are null, and images that use the radio today are
unchanged byte for byte.

## Interface

```zig
// Capabilities: enhanced_ack, transmit_security, transmit_timing and
// receive_timing get contracts, plus one new bit:
alternate_short_address: bool = false,

pub const TxSecurity = enum {
    /// Send the bytes as given.
    none,
    /// The driver writes the frame counter and any CSL IE, then encrypts.
    assign_counter,
    /// The header is final, including its counter. The driver encrypts.
    keep_counter,
};
// TxRequest gains:
security: TxSecurity = .none,

// TxStatus gains:
/// `tx_at_us` could not be met. Nothing was sent.
missed,

// TxDone gains:
/// With `assign_counter`, the MAC header as last sent. Null if nothing
/// reached the air. Valid until the next `poll`.
sent_header: ?[]const u8 = null,

// RxFrame gains:
/// The driver's ACK was secured with this counter and key.
ack_security: ?struct { frame_counter: u32, key_index: u8 } = null,

pub const MacKeys = struct {
    /// Key index of `current`, 1..128. The neighbours wrap within that range.
    index: u8,
    previous: [16]u8,
    current: [16]u8,
    next: [16]u8,
    /// First counter for a key not already installed.
    frame_counter: u32,
};
pub const Peer = struct { short: u16, extended: [8]u8 };
/// `period` and the phase on air are in units of 160 us.
pub const Csl = struct { period: u16, peer: Peer };
pub const LinkMetrics = packed struct(u8) { lqi: bool, link_margin: bool, rssi: bool, _: u5 = 0 };
pub const ClockAccuracy = struct { ppm: u8, uncertainty_10us: u8 };

// VTable gains, all optional:
set_mac_keys: fn (*anyopaque, *const MacKeys) Error!void,
/// Raise the current key's counter. A lower value changes nothing.
raise_frame_counter: fn (*anyopaque, u32) void,
/// Null turns CSL off.
set_csl: fn (*anyopaque, ?Csl) Error!void,
/// When the first symbol of a MAC header is expected, on the `now_us` clock.
set_csl_sample_time: fn (*anyopaque, u64) void,
clock_accuracy: fn (*anyopaque) ClockAccuracy,
/// No metrics removes the peer. NoSpace, NotFound.
set_ack_probing: fn (*anyopaque, Peer, LinkMetrics) Error!void,
set_alternate_short_address: fn (*anyopaque, ?u16) void,
```

`RxError.window_ended` goes away. OpenThread has no callback for it, and an event at the end of each
empty window would wake a sleeping CPU several times a second to say nothing happened.

**`enhanced_ack`.** Version-2 frames are filtered, delivered and ACKed, and a transmitted version-2
frame that requests an ACK waits for an enhanced one. The ACK to a secured frame is secured with the
same level and key index. If that cannot be done (key-id mode other than 1, unknown index,
encryption-only level, exhausted counter), no ACK is sent and the frame is delivered with `ack_sent`
false.

**`transmit_security`.** For `assign_counter` and `keep_counter`, `bytes` holds plaintext with room
for the MIC at the end and the key index already in the header. The frame must use key-id mode 1 and
an authenticating level, with an installed key, or `transmit` returns `InvalidFrame`. With
`keep_counter` the caller guarantees the header and payload match what that counter was first used
for. Only `assign_counter` fills a CSL IE.

**`transmit_timing`.** `tx_at_us` is when the end of the SFD is at the antenna. Backoffs are ignored,
one CCA runs if `csma_ca`, and `max_frame_retries` must be zero (`InvalidArgument`). Until launch the
radio keeps doing what it did before. A reception still in progress at launch is aborted. An ACK that
could not finish before launch is not sent. A time that has passed, or is too near, is accepted and
ends as `missed`: the driver never sends early or late. A time more than 2^31 µs ahead is
`InvalidArgument`.

**`receive_timing`.** `receive_at` registers a window and returns. The driver listens on `channel`
from `start_us` for `duration_us` whenever it would otherwise be off: transmit, scan, CCA, idle RX, a
live `receive` request and the window after a poll all come first, and the window resumes for
whatever remains. A frame whose SFD ends before the window does is received and ACKed in full.
Delivering a frame does not end the window. A second call while a window is open queues behind it and
takes over at its own start, without dropping a frame in progress; otherwise it replaces the pending
window. Zero duration cancels both. `sleep` ends the open window and keeps one that has not started;
`disable` and a fault cancel both.

**Keys and the rest.** Keys, counters, CSL and probing may be set in any state, disabled included.
They survive `disable` and faults, and `deinit` wipes them.

## Invariants

- **No nonce twice.** Within one `init`, a (key, counter) pair secures one set of bytes. Retries of
  identical bytes are the only repeat.
- **No plaintext on air.** A frame marked for encryption has zeros in DMA memory wherever ciphertext
  belongs until that ciphertext is written.
- **Order on air.** Counters under one key rise in the order frames start, retries excepted.
- **Counter reported.** Every counter put on air reaches the stack, in `RxFrame.ack_security` or
  `TxDone.sent_header`. The stack persists ahead of these.
- **ACK before crypto.** An ACK's launch is armed in hardware before its MIC is computed, and crypto
  never delays it.
- **One terminal.** A timed TX ends in exactly one `tx_done`, like any other.
- **Never late.** A timed TX starts on its tick or not at all.
- **Window is lowest.** A receive window never delays, refuses or retunes another operation.

## Design tables

These add rows to the tables in [ieee802154.md](ieee802154.md). A phase or event not listed behaves
as it does there.

### 1. Phases

| Phase | Hardware doing | Entered by | Left by | Owner of the transition |
| --- | --- | --- | --- | --- |
| `tx_wait` (new) | What idle policy gives: RX on the idle channel, or off | `transmit` with `tx_at_us` far enough ahead | CC1 at launch minus lead: close RX, arm the launch, go to `tx` or `tx_cca`. An ACK-requesting frame goes to `auto_ack` and comes back. Sleep, Disable or fault: abort | Masked resolver; foreground for explicit stops |
| `rx`, as a window | RX on the window's channel | CC1 at window start from `off`, or idle continuation while a window is open | Window end (as response cutoff: an SFD before it owns the frame), any foreground operation | Masked resolver |
| `auto_ack`, enhanced | As legacy, from a separate ACK buffer | END of an eligible version-2 frame | As legacy | Masked resolver |
| `tx`, `tx_cca`, timed | TIMER3 CC0 through PPI starts TXEN or RXEN; TXREADY shorts to START | `tx_wait` | As untimed. A busy CCA ends as `channel_access_failure` | Masked resolver |
| `ack_rx`, version 2 | As legacy | As legacy | SFD before the sender cutoff owns the candidate to its END. Only then does its content decide | Masked resolver |

A legacy ACK must end by the cutoff, as today. An enhanced ACK is too long for that, so its SFD must
arrive by the cutoff instead.

### 2. Ownership

| Field | Written by | Read by | Guard |
| --- | --- | --- | --- |
| `keys` (three slots: bytes, counter) | `set_mac_keys`, `raise_frame_counter`; resolver takes counters | resolver, at ACK build and TX launch | mask; a trio is replaced whole |
| `csl`, `csl_sample` | setters | resolver, as `keys` | mask |
| `probing` (fixed table) | `set_ack_probing` | resolver, at ACK build | mask |
| alternate short address | setter | RX classification | a settings generation, like the short address |
| `ack_packet` | resolver from arm to END of crypto, then EasyDMA | EasyDMA | phase `auto_ack`; separate from `packet`, whose received header the ACK is built from |
| `tx.launch_tick` | `transmit` | resolver | mask; set only in `tx_wait` and the timed attempt |
| `tx.secured` (counter taken by the first launch, sent header) | resolver at launch | retries, `take_event` | mask; cleared by the next admission |
| `windows` (current, next) | `receive_at`; resolver retires | resolver, idle continuation | mask; absolute ticks |
| ECB | `hal.ecb` | nobody else | critical section per block, so foreground crypto and this ISR can share it; MPSL in a BLE image |

CC1 stays the one protocol deadline. In `off` it holds a window's start, in a window its end, in
`tx_wait` the launch lead. Those phases are exclusive, so no compare is added.

### 3. Events × phases

| Event | `off` | `rx` | `tx_wait` | `tx`, `tx_cca` | `auto_ack` | `ack_rx`, `ack_drain` |
| --- | --- | --- | --- | --- | --- | --- |
| CC1 | open a due window | end a window; hand over to the next | launch | as untimed | a launch cannot fall here: such an ACK was withheld | sender cutoff |
| END, version-2 frame, ACK wanted | impossible | build, arm, secure | same, if the ACK ends before launch minus lead; else deliver unACKed | impossible | impossible | match as enhanced ACK if we sent version 2, else not ours |
| END latched as launch commits | n/a | n/a | a complete frame is delivered unACKed; an incomplete owned one is `rx_error.aborted` | n/a | n/a | n/a |
| TXREADY | impossible | impossible | impossible | untimed: START, then secure. Timed: already started, secure | not enabled | impossible |
| PHYEND before the ciphertext is done | n/a | n/a | n/a | end the attempt as `failed`, no retry | deliver with `ack_sent` false and no `ack_security` | n/a |
| ECB error | n/a | n/a | n/a | retry within a bound, then as the row above | same | n/a |
| no grant at launch (coexistence) | n/a | n/a | `missed` | n/a | n/a | n/a |

Opening a window and arming a launch both compare against the running counter after arming, so a
tick that passes during setup is serviced, not waited for.

### 4. Entry points × phases

A blank cell is as in ieee802154.md.

| Call | disabled | `off` | `rx` | `auto_ack` | `backoff` | `tx_wait` | `tx`, `tx_cca`, `ack_*` | `ed`, `cca` | `stopping` |
| --- | --- | --- | --- | --- | --- | --- | --- | --- | --- |
| `transmit`, timed | InvalidState | run | run; keeps receiving | Busy | Busy | Busy | Busy | Busy | as untimed |
| `transmit`, secured | as unsecured in every phase | | | | | | | | |
| `receive_at` | InvalidState | run | record | record | record | record | record | record | record |
| `set_mac_keys`, `raise_frame_counter`, `set_csl`, `set_csl_sample_time`, `set_ack_probing` | run | run | run | run; the ACK on air keeps its key | run | run | run; the attempt on air keeps its key | run | run |
| `set_alternate_short_address` | as `set_short_address` in every phase | | | | | | | | |
| `clock_accuracy` | run | run | run | run | run | run | run | run | run |
| `receive`, `energy_scan`, `cca`, untimed `transmit` | | | | | | Busy | | | |
| `rssi` | | | | | | as `rx` | | | |
| `sleep` | | | ends an open window | | | abort the TX | | | |
| `set_rx_on_when_idle(false)` | | | | | | closes idle RX, keeps the TX | | | |

`sleep` is the interface's hard stop, so it turns the receiver off. A stack that wants OpenThread's Sleep, which must not interrupt a window, uses `set_rx_on_when_idle(false)`,
as [the adapter already does](#7-consumer-trace).

### 5. Timing budget

| Quantity | Value | Source | Used in |
| --- | --- | --- | --- |
| ACK turnaround | 192 µs | IEEE 802.15.4 aTurnaroundTime, 12 symbols | ACK launch tick |
| END pipeline, fast ramp | 23 µs, 40 µs | as ieee802154.md | build and arm within 129 µs of captured END |
| SHR, PHR | 160 µs, 32 µs | IEEE 802.15.4 2.4 GHz PHY | ACK SFD = launch + 40 + 160; CSL reference = SFD + 32 |
| One octet | 32 µs | 250 kbit/s | when DMA reaches the first protected octet |
| ECB block | open: PS v1.11 ECB electrical specification, confirmed on hardware | PS v1.11 | crypto bound |
| ACK crypto | about four blocks, finished before the MIC's first octet is fetched: over 1 ms after END for any ACK that has a MIC | derived | no race in practice, checked anyway |
| TX crypto, longest frame | about twenty blocks, finished before the first protected octet: over 800 µs after START | derived | same |
| Launch lead | open: measured; covers closing RX and arming | hardware | `tx_wait`, `missed` |
| CCA before a timed SFD | RXEN at T − (40 + 128 + CCA-to-TX ramp + 160) µs | PS v1.11 §6.20 | timed launch |
| Enhanced ACK on air | at most 64 octets of PSDU; longer is never built | design choice | coexistence slot size, sender's END watchdog |
| CSL unit | 160 µs (10 symbols) | IEEE 802.15.4-2015, CSL IE | phase, period |
| Clock accuracy reported | 40 ppm default, a `Config` field; uncertainty from the measured SFD error | IEEE 802.15.4 PHY tolerance; hardware | `clock_accuracy` |
| Coexistence mask hold | re-derived for images with BLE and this option | hardware | slot margin in those images only |

CSL phase is computed, not sampled: an ACK's launch tick is known before it is armed, and a frame's
START is captured. Phase is the time from the CSL reference to the next sample, modulo the period,
rounded to the nearest unit. Zero becomes a whole period (Nordic `csl_phase_calc`).

### 6. Spec rules

IEEE means IEEE 802.15.4-2015, the edition Thread builds on. Each rule is a pure function with a host test.

| Source | Rule |
| --- | --- |
| IEEE §7.2.2.6, Table 7-2 | Which PAN IDs a version-2 header carries depends on both address modes and the compression bit. All combinations are tested, reserved ones rejected |
| IEEE §7.2.2.5 | The sequence number may be suppressed. Such a frame gets no ACK (OpenThread `GenerateEnhAck`) |
| IEEE §7.2.2, frame types | Version 3 and types above command are rejected unless promiscuous |
| IEEE §7.3.3; OpenThread `GenerateEnhAck` | An enhanced ACK echoes the sequence number, addresses the source, carries no source, and copies security level and key index. No source address, no ACK |
| OpenThread, Nordic `ack_match_check_version_2` | A version-2 frame accepts only a version-2 ACK whose sequence number and destination match. An older frame accepts only an immediate ACK |
| IEEE §9.3, Annex B | CCM* nonce is the extended address, counter and level. Annex C vectors, shared with the ESP tests |
| IEEE §9.2 | Counter 0xffffffff is never used |
| IEEE §7.4.2 | Header IE parsing: truncated lists, unknown IEs, both terminators. An ACK without payload needs no terminator |
| OpenThread `radio.h`, CSL | Only ACKs to the configured peer, by either address, carry the CSL IE |
| OpenThread `link_metrics.cpp` | Probing IE: vendor OUI eab89b, subtype 0, at most two metrics in the order LQI, margin, RSSI, each scaled to 0..255 |
| Nordic `pending_bit_should_be_set_thread` | Frame pending on a version-2 ACK follows source match for data frames as well as polls. Legacy ACKs keep today's rule |

### 7. Consumer trace

| OpenThread | Interface |
| --- | --- |
| `OT_RADIO_CAPS_TRANSMIT_SEC`, `TRANSMIT_TIMING`, `RECEIVE_TIMING`, `ALT_SHORT_ADDR` | the matching capability bits; `TRANSMIT_FRAME_POWER` is `TxRequest.tx_power`, already there |
| `SCHEDULED_TX` | not reported |
| `SetMacFrameCounter(n)` | remember `n`; `raise_frame_counter(n)` |
| `SetMacFrameCounterIfLarger(n)` | `raise_frame_counter(n)` |
| `SetMacKey` | `set_mac_keys` with the remembered `n`. OpenThread always sets zero first when it rotates, so a new key starts at zero and an old one is never rewound |
| `Transmit`: `mIsSecurityProcessed`, or security off | `.none` |
| else `mIsHeaderUpdated` | `.keep_counter` |
| else | `.assign_counter` |
| `mTxDelayBaseTime + mTxDelay`, if either is set | `tx_at_us`, extended to 64 bits against `now_us`; retries zero |
| `TxDone` | copy `sent_header` over the frame's header and set `mIsHeaderUpdated`. `missed` is `OT_ERROR_ABORT`: OpenThread reschedules at the next sample |
| `ReceiveDone`: `mAckedWithSecEnhAck`, `mAckFrameCounter`, `mAckKeyId` | `RxFrame.ack_security` |
| `ReceiveAt` | `receive_at`, start extended to 64 bits. Accepted in any enabled phase of the adapter |
| `Sleep`, `Receive` | unchanged: `set_rx_on_when_idle(false)`, and `receive` with it true |
| `EnableCsl`, `ResetCsl` | `set_csl`; addresses arrive big-endian and are reversed |
| `UpdateCslSampleTime` | `set_csl_sample_time`, extended to 64 bits |
| `GetCslAccuracy`, `GetCslUncertainty` | `clock_accuracy` |
| `ConfigureEnhAckProbing` | `set_ack_probing`; addresses reversed |
| `SetAlternateShortAddress` | `set_alternate_short_address`; 0xfffe is null |

OpenThread recommends its own software-timed receive. The radio does it here because the driver
opens and closes the window from an interrupt: the CPU can sleep through an empty window, and a busy
main loop cannot make the window late.

Other consumers:

- **RCP ([#51](https://github.com/valthon/microzig/issues/51))**: the same calls, made from Spinel.
- **Zigbee ([#53](https://github.com/valthon/microzig/issues/53))**: uses none of this; legacy frames
  keep legacy ACKs.
- **Sniffer ([#52](https://github.com/valthon/microzig/issues/52))**: promiscuous mode still delivers
  everything raw and ACKs nothing.

The questions in [DRIVER_DESIGN.md](../../DRIVER_DESIGN.md) §7: `sent_header` and `ack_security` live
as long as their event. No call blocks, and none needs new queue space: a timed or secured TX
reserves what any TX does, and a window reserves nothing until it hears a frame.

## Test plan

| Level | What runs |
| --- | --- |
| Host, pure | every row of table 6; IEEE Annex C vectors; parsers fuzzed against truncation |
| Host, driver | every cell of tables 3 and 4 on the register fixture the driver's tests already use; counter order and uniqueness over random interleavings of TX, retry, ACK and rotation |
| Build | every existing image unchanged (`scripts/image_compare.sh`, radio mode); one example with the option on |
| Hardware | two boards, one of them not running our code where that is possible |

Hardware measurements come first, because three of them set constants above:

1. Is ADDRESS on TX the end of the SFD, or one octet earlier as a comment in Nordic's IE writer says?
   Compare the ADDRESS and PHYEND captures of one frame with its length.
2. ECB block time, ACK and longest-frame crypto time, and the margin from END to the armed ACK for
   the longest secured frame.
3. Launch lead, and the SFD error of timed frames with and without CCA.

Then: ACKs accepted by an OpenThread peer, with and without CSL and probing IEs; timed frames heard
in the peer's window; windows that hear a timed peer and nothing else; counters across key rotation.
If the first measurement finds ADDRESS early, existing timestamps are wrong too, and that fix is its
own PR.

## Prior art

- **OpenThread v2026.12.0** `include/openthread/platform/radio.h`, `sub_mac.cpp`, `mac_frame.cpp`
  (BSD-3-Clause): the contract this serves.
- **Nordic `nrf_802154`, nrfxlib v3.4.2** (BSD-3-Clause): the same chip. `enh_ack_generator` builds
  the ACK as the frame arrives; we build it at END, which fits the turnaround and needs one parse.
  `aes_ccm_acc_ecb` encrypts after the frame has started on air, with zeros in the buffer until
  then; we do the same, but start from the TXREADY interrupt we already take. `ie_writer` computes
  CSL phase from the clock at ADDRESS; we compute it from the scheduled launch. `delayed_trx` keeps
  receiving until a timed transmission is due; so do we. Its keys share one global frame counter when
  Zephyr configures it ([Decision 2](#2-a-counter-belongs-to-a-key)).
- **Zephyr `ieee802154_nrf5.c`** (Apache-2.0): reports the same capabilities to OpenThread and
  returns the secured frame to the stack in place. We return only the header, and the stack keeps its
  plaintext.
- **ESP-IDF v6.1.1 `ieee802154`, v5.5.1 `esp_openthread_radio.c`** (Apache-2.0): the MAC has an AES
  engine on the transmit path and an interrupt for a software-built enhanced ACK, so these contracts
  fit it. It calls OpenThread's frame code from the ISR; ours calls nothing above the driver.
- **In this tree**: the legacy ESP driver's `header.zig` and `security.zig` parse 2015 headers and do
  CCM* over a caller's cipher. The shared files start from them, and the ESP driver moves to the
  shared ones when it implements this. [nRF BLE](nrf-ble.md) uses MPSL's ECB.

## Shared patterns

- [IEEE 802.15.4 radio](ieee802154.md): the masked resolver, capture freshness, the response window
  that a receive window copies.
- [BLE and 802.15.4 coexistence](nrf-ble-ieee802154-coex.md): grants, margins and the mask budget.

## Open questions

- The "open" rows of the timing budget.
- In a BLE image, ask MPSL for radio time ahead of a launch or window, or use whatever grant is held?
  The first version uses the normal requests and reports `missed`; hardware says whether that is enough.
