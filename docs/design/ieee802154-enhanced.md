# IEEE 802.15.4 enhanced MAC: secured ACKs, CSL and timed radio

Covers: drivers/src/base/IEEE802154_Radio.zig, drivers/src/ieee802154/, port/nordic/nrf5x/src/hal/radio/ieee802154.zig, port/nordic/nrf5x/src/hal/ecb.zig

## Purpose

Thread 1.2 and later need a radio that answers IEEE 802.15.4-2015 frames with secured enhanced ACKs,
and that sends and listens at exact times. This doc defines those contracts in `IEEE802154_Radio`
and how the nRF52840 driver meets them. It extends [ieee802154.md](ieee802154.md): everything there
still holds. The ESP32-H2 and C6 implement the same contracts later.

It is the first step of [#50](https://github.com/valthon/microzig/issues/50). It does not verify
received frames (the stack does), and it does not implement Thread Direct's multipurpose frames or
`otPlatRadioScheduleTx`, which no OpenThread code calls yet.

The [Interface](#interface) defines the portable contracts.

## Code map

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
- Only a key that is, or was, `current` while installed secures a frame. The other two slots are
  mute: a stack stores the counter of its current key alone, so after a reboot nobody knows how far
  a neighbouring key got.

Frames under a mute key are delivered but not ACKed. A peer that rotates first waits for our stack to
rotate, which OpenThread does on verifying its first frame unless its key switch guard is running.
After our reboot, a peer still on the previous key waits until it learns the new one.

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
capability bits are false and the new vtable slots are null. An image without the radio is unchanged
byte for byte. One with it changes by the wider interface structs, and where its driver changes code
that it also uses with the option off.

### 6. A timed launch may be late by a bound its driver declares

The launch of a timed TX, the command that starts the radio, is never early. It may be late by at most
`tx_at_lateness_us`, which each driver with `transmit_timing` declares: the ceiling, in whole
microseconds, of the worst real lateness of the launch behind its tick. A driver places its launch by
a fixed launch-to-SFD time that it measures. The SFD carries the launch's lateness and the error of
that time, and the error is in `ClockAccuracy.uncertainty_10us`, not in the bound. Zero means on the
tick. The nRF52840 launches from a TIMER3 compare through PPI, in hardware, and declares zero: the
PPI delay, at most 62.5 ns, falls inside the measured TXEN-to-SFD time and its error (table 5,
"TXEN to end of SFD on air" and "Launch lateness reported"). The ESP32-C6 and H2 MAC can launch
only from a TIMER0 or TIMER1 overflow, which count a delay from their start, not the radio clock.
Software starts TIMER0 after one read of the radio clock, so the launch can follow the tick by the
span from that read to the start write. The skew check accepts a launch when a second clock read after
that write is at most the start skew `S` past the first, compared in the clock's own ticks. The first
read is floored to whole microseconds, as the delay is, so the difference bounds the start write's
lateness from above with nothing left out. One more microsecond covers TIMER0's one-count resolution,
and the ESP declares `timed_launch_skew_us + 1`, 10 µs
([esp-openthread.md](esp-openthread.md) proposal 6). The launch offset, a hardware measurement, places
the SFD, and a check at a receiver corrects it if it finds an early or late SFD. A launch the driver
finds past its bound is stopped, never reported as on time.

The bound is a vtable query, like `receive_sensitivity` and `clock_accuracy`, because it differs
per driver and a stack reads it through runtime dispatch. `Capabilities` holds only flags, and an
interface constant cannot differ per driver. The query is optional, as `clock_accuracy` is, and is
present exactly when `transmit_timing` is reported. A stack that needs it lists it among its
required calls, so a driver that omits it fails at `init` and is never assumed to be on time.

The bound is kept apart from `ClockAccuracy.uncertainty_10us`, which stays the SFD error a driver
measures, so each value has one source. The stack that reports CSL uncertainty adds the two, as a
conservative choice: an OpenThread v2026.12.0 child does not need it. The parent sends its
`otPlatRadioGetCslUncertainty` to the child in the CSL Clock Accuracy TLV (`mle.cpp`,
`AppendCslClockAccuracyTlv`, from `SendParentResponse` and `SendChildUpdateResponseToChild` in
`mle_ftd.cpp`). The child's `DetermineWindow` (`sub_mac_csl_receiver.cpp`) widens each side of its
window by the parent's uncertainty plus its own, then opens `kMinReceiveOnAhead` before the sample
and stays `kMinReceiveOnAfter` after it. `config/mac.h` sets these to 6 × 32 = 192 µs and
`OPENTHREAD_CONFIG_MIN_RECEIVE_ON_AFTER`, (127 + 6 + 39) × 32 = 5504 µs "after the MHR start". A
launch is never early, so its lateness lands on the late side, which that margin already pads: the
ESP's 10 µs cannot reach the late edge of an OpenThread child's window.

The bound is added for receivers that do not pad that side: an OpenThread platform that tunes
`OPENTHREAD_CONFIG_MIN_RECEIVE_ON_AFTER` down, as `config/mac.h` encourages "for energy efficiency
purposes", and CSL receivers on other stacks. The uncertainty is the one fixed timing error this
device advertises to its CSL peers, so the bound goes where they can see it. `radio.h` defines the
value on the receive side, "the fixed uncertainty (i.e. random jitter) of the arrival time of CSL
transmissions received by this device", the "worst case constant positive or negative deviation of
the actual arrival time of a transmission from the transmission time calculated relative to the
local radio clock", by which the CSL sample "must be extended by twice this deviation". Adding the
bound makes the advertised value cover this device's own transmit lateness as well.

Any nonzero bound departs from a Thread SHALL. Thread 1.4 §3.2.6.3.4, as OpenThread quotes it
(`csl_tx_scheduler.cpp`, `DetermineNextCslWindow`), says "The CSL Transmitter SHALL start
transmitting the first symbol of the preamble of the frame to transmit at the preamble time T_pa";
only the receiver's side is a SHOULD ("SHOULD stay ready to receive until after the time specified
in CSL Phase"). `radio.h` gives `mTxDelay` no tolerance either: `mTxDelayBaseTime + mTxDelay`
"SHALL point to the point in time when the end of the SFD will be present at the local antenna".
The nRF52840 meets both within its measured error. The ESP's bound, 10 µs, is under two thirds of the
16 µs symbol.
The departure is accepted because the ESP MAC has no radio-clock compare that starts a
transmission, only the TIMER0 and TIMER1 overflows; because the receiver's SHOULD margin and the
advertised uncertainty both cover it; and because a launch past the bound is stopped, not sent.

A nonzero bound costs its rounded-up units wherever OpenThread reads the uncertainty, one 10 µs
unit with the ESP's 10 µs, and nothing on the nRF52840:

- this device's own receive window as a CSL receiver, which `DetermineWindow` widens by its own
  `GetCslUncertainty` on each side (`sub_mac_csl_receiver.cpp`, `uncertainty =
  mParentAccuracy.GetUncertainty() + Get<Radio::Radio>().GetCslUncertainty()`): 10 µs more on
  each side of every sample, though its lateness as a transmitter does not move the frames it
  receives;
- every CSL child of this device, which widens each side of its window by the parent's
  uncertainty the same way, the early side included, which lateness never reaches;
- parent selection: a CSL child ranks candidate parents by `CalcParentCslMetric` (`mle.cpp`),
  which adds twice the parent's uncertainty in microseconds to the drift term, and compares the
  metrics in `Mle::Attacher::IsBetterParent`, so this device ranks below an otherwise equal parent;
- parent info: `Router::Info::SetFrom` (`router.cpp`) copies the parent's uncertainty into
  `mCslUncertainty`, which `otThreadGetParentInfo` returns and the NCP's parent-info property
  sends (`ncp_base_mtd.cpp`).

### 7. A driver declares how early it wants a timed TX

A stack has to call `transmit` some time before `tx_at_us`: the driver checks and copies the frame,
queues it, and prepares the launch before the launch command itself. A driver that needs more than a
stack would allow of its own accord declares the time with `tx_at_lead_us`, from the call to
`tx_at_us`, for the longest secured frame and with cold instruction caches. The stack adds the time
for its own work before the call. The ESP32-C6 and H2 run part of `transmit` from flash through a
cache and declare the sum of their admission, stage lead and launch offset
([esp-openthread.md](esp-openthread.md) table 5, "Request lead").

The OpenThread adapter returns it from `otPlatRadioGetBusLatency`, or zero without the slot.
OpenThread's CSL transmitter adds that value to `kCslRequestAhead`, 2 ms, when the instance is made
(`csl_tx_scheduler.cpp`), and has no other user of it. `radio.h` describes the latency of a bus
between the MAC and the radio and says to return zero when both are on one chip. The adapter departs
from that wording, not from the purpose, which is to have the frame at the radio in time. A CSL
transmitter is part of an FTD only, so a child is not affected. The nRF52840 driver leaves the slot
null.

An RCP does not use the value either: the CSL transmitter is in its host, and Spinel does not carry the
lead to it. The host knows only the `bus-latency` of its radio URL. For an RCP whose driver declares a
lead, that parameter must therefore be the latency of the bus plus the lead, which is 1.69 ms for the
ESP32-C6 and H2 ([openthread-rcp.md](openthread-rcp.md#5-timing-budget)).

The cost is that a parent commits to a frame that much earlier, and that the radio refuses other TX
from the call to the launch; it keeps receiving. The slot is optional in the interface and not among
the adapter's required calls: without it a frame can only be late and end `missed`, never go out at a
wrong time.

Rejected: a package option of `modules/openthread`, which would leave every user to find a number
that the driver knows; a larger `OPENTHREAD_CONFIG_MAC_CSL_REQUEST_AHEAD_US`, one value for every
radio that the package is built for; `Capabilities`, which holds only flags.

## Interface

```zig
// Capabilities: enhanced_ack, transmit_security, transmit_timing and
// receive_timing get contracts, plus two new bits:
alternate_short_address: bool = false,
/// `TxRequest.receive_after` is honoured.
receive_after_transmit: bool = false,

pub const TxSecurity = enum {
    /// Add no security: the frame has none, or is already secured.
    none,
    /// The driver writes the frame counter, then encrypts.
    assign_counter,
    /// Reuse a counter for a matching TX seal, or assign a fresh counter.
    keep_counter,
};
// TxRequest gains:
security: TxSecurity = .none,
/// When the transmission ends, turn idle RX on, on its channel.
receive_after: bool = false,

// TxStatus gains:
/// `tx_at_us` could not be met. Nothing was sent.
missed,

// TxDone gains:
/// The MAC header for the last counter spent by this request, even if
/// the attempt was cut before the end of the SFD. Valid until the next `poll`.
sent_header: ?[]const u8 = null,

// RxFrame gains:
/// Securing an ACK to this frame spent this counter of this key, even if
/// `ack_sent` is false.
ack_security: ?struct { frame_counter: u32, key_index: u8 } = null,

pub const MacKeys = struct {
    /// Key index of `current`, 1..128. The neighbours wrap within that range.
    /// Zero removes every key.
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
/// `uncertainty_10us`: the measured ± error of SFD timestamps and of a
/// timed SFD about its tick, without `tx_at_lateness_us`.
pub const ClockAccuracy = struct { ppm: u8, uncertainty_10us: u8 };

/// More than the counters any driver spends before the stack can store the first of them.
pub const unreported_counters = 256;

// VTable gains, all optional:
set_mac_keys: fn (*anyopaque, *const MacKeys) Error!void,
/// Raise the current key's counter. A lower value changes nothing.
/// After a restart, pass `unreported_counters` more than the value stored.
raise_frame_counter: fn (*anyopaque, u32) void,
/// Null turns CSL off.
set_csl: fn (*anyopaque, ?Csl) Error!void,
/// When the first symbol of a MAC header is expected, on the `now_us` clock.
set_csl_sample_time: fn (*anyopaque, u64) void,
clock_accuracy: fn (*anyopaque) ClockAccuracy,
/// The ceiling, in whole microseconds, of the lateness that the launch adds
/// to a timed SFD. The error in `uncertainty_10us` is apart. Never early.
/// Zero is on the tick. Present exactly when `transmit_timing` is reported.
tx_at_lateness_us: fn (*anyopaque) u16,
/// How long before `tx_at_us` the driver wants the call to `transmit`.
tx_at_lead_us: fn (*anyopaque) u16,
/// No metrics removes the peer. NoSpace, NotFound.
set_ack_probing: fn (*anyopaque, Peer, LinkMetrics) Error!void,
set_alternate_short_address: fn (*anyopaque, ?u16) void,
/// Thread's filter: frames without a destination address. The driver checks no
/// source PAN, but a radio's own filter may drop frames of another PAN.
set_accept_unaddressed: fn (*anyopaque, bool) void,
```

`RxError.window_ended` goes away. OpenThread has no callback for it, and an event at the end of each
empty window would wake a sleeping CPU several times a second to say nothing happened.

**`enhanced_ack`.** Version-2 frames are filtered, delivered and ACKed, and a transmitted version-2
frame that requests an ACK waits for an enhanced one. The ACK to a secured frame is secured with the
same level and key index. If that cannot be done (key-id mode other than 1, unknown or mute key,
encryption-only level, exhausted counter), no ACK is sent and the frame is delivered with `ack_sent`
false.

**`transmit_security`.** For `assign_counter` and `keep_counter`, `bytes` holds plaintext with room
for the MIC at the end and the key index already in the header. The frame must use key-id mode 1 and
an authenticating level, with a key that is not mute, or `transmit` returns `InvalidFrame`.
At admission, `keep_counter` matches the key identity, counter, header fingerprint and payload
digest against the TX seal history. A keyed fingerprint covers the authenticated
header around the counter field. The driver hashes the payload with SHA-256 before taking the radio
mask. Each TX seal that spends a counter records the fingerprint of the header used for CCM,
including the CSL fields written at launch, and the precomputed payload digest. The ring holds
eight TX seal records.
A miss uses `assign_counter` semantics, including updating the header and reporting it through
`sent_header`. The key identity is checked again at launch. Replacement between admission and
launch ends the request as `failed`.

While CSL is on, a CSL IE is filled when assigning a fresh counter and in a `none` frame without
security. A matched resend preserves the CSL bytes that the caller supplied.

**`transmit_timing`.** `tx_at_us` is when the end of the SFD is at the antenna. Backoffs are ignored,
one CCA runs if `csma_ca`, and `max_frame_retries` must be zero (`InvalidArgument`). Until launch the
radio keeps doing what it did before. A driver that sets up the launch in software stops that a fixed
lead earlier, at its launch commitment. A reception still in progress then is aborted. An ACK that
could not finish by then is not sent. A time that has passed, or is too near, is accepted and
ends as `missed`. The launch is never early and at most `tx_at_lateness_us` late, and the end of the
SFD keeps to `tx_at_us` in the same way, give or take the error in `uncertainty_10us`
([Decision 6](#6-a-timed-launch-may-be-late-by-a-bound-its-driver-declares)). A launch the
driver finds past that bound is stopped: `missed` if nothing went on air, `failed` if the attempt
did, never `sent` or `acked`. A time more than 2^31 µs ahead is
`InvalidArgument`. Accepted during an ACK, it waits for that ACK to end, and is `missed` if that is
too late. A driver whose hardware sends an ACK it cannot suppress (the ESP MAC's legacy ACK,
[esp-openthread.md table 3](esp-openthread.md#3-events--phases)) treats that ACK the same way:
the transmission waits for it and is `missed` if it ends too late. An open receive window can keep listening until launch commitment.
Windows waiting to open stay closed until the timed transmission ends.

The caller keeps the TX request's bytes unchanged throughout `transmit()`.

**`receive_after_transmit`.** A request with `receive_after` ends, with any status but a cancellation
or a fault, as if `receive(channel)` and `set_rx_on_when_idle(true)` had run at that instant. The
driver does it in the interrupt that ends the transmission, so a reply to a broadcast, such as a
beacon, is heard however late the consumer polls, within the limits of
[No deaf gap](#invariants). `sleep`, `disable` or a `set_rx_on_when_idle` after
submission wins over it. Without the capability, `transmit` returns `Unsupported`.

**`receive_timing`.** `receive_at` registers a window and returns. The driver listens on `channel`
from `start_us` for `duration_us` whenever it would otherwise be off: transmit, scan, CCA, idle RX, a
live `receive` request and the window after a poll all come first, and the window resumes for
whatever remains. A frame whose SFD ends before the window does is received and ACKed in full.
Delivering a frame does not end the window. A second call while a window is open queues behind it and
takes over at its own start, at once if that has passed, without dropping a frame in progress. Until
then the open window keeps its own end, and the radio is off in any gap before the next one starts,
both except for the early handover below. A successor that has already ended is dropped.
With no window open, a call replaces the pending one.
A due window counts as open for scheduling its successor even while a higher-priority operation
uses the radio. A same-channel handover keeps the existing RX arm if the windows overlap or touch.
Across a gap that no early handover bridges, the old arm closes at its own cutoff, even if service is
late. An operation admitted while a window frame owns the radio uses the normal retained RX handoff. Zero duration cancels both.
`sleep` ends the open window and keeps one that has not started. `disable` and a fault cancel both.
A driver that opens windows in software starts each one a fixed lead early. It may make the handover
at that point. A successor on another channel can then end the open window up to the lead before the
successor's start, and a frame whose SFD ends after that is not promised. On the same channel the
receiver can stay on through a gap shorter than the lead. The lead is at most 500 µs in every driver,
so a caller that needs the whole open window starts a successor on another channel at least 500 µs
after its end. The nRF52840 driver hands over at the start itself, a lead of zero. The ESP does both,
with the open lead of [esp-openthread.md](esp-openthread.md) proposal 7, "Handover". The limit is a
chosen value, above the ESP's open lead with room for coexistence to raise it. Rejected: a query for
each driver's lead, since no caller needs more than a safe distance.

**`set_accept_unaddressed`.** OpenThread's `otPlatRadioEnable` asks for a filter that IEEE 802.15.4's is
not: data and command frames without a destination address are accepted and not ACKed, and no source
PAN is checked, a beacon's included. A destination PAN that is present must match. A switch of its own
leaves `set_pan_coordinator`, the IEEE rule, as it is for other stacks. OpenThread sets it once, before
the radio is enabled.
A driver has to deliver the data and command frames without a destination address that come from the
radio's own PAN. A radio that filters in hardware may drop frames from another PAN before its driver
sees them, beacons included. The ESP chips drop some forms; [esp-openthread.md](esp-openthread.md)
proposal 13 lists them, and the forms that are not measured. The nRF52840 driver filters in software
and delivers all of them.

**Keys and the rest.** Keys, counters, CSL and probing may be set in any state, disabled included.
They survive `disable` and faults, and `deinit` wipes them.
The nRF and ESP portable MACs use the same key slots, seal history and probing table in
`drivers/src/ieee802154/keys.zig`. An ESP chained CCA can reserve a counter before the channel is
assessed. An unused counter goes back only when the key identity is still live and its next
counter still equals the taken counter plus one. The nRF takes its TX counter at launch.

## Invariants

- **No nonce twice.** While a key is installed, a (key, counter) pair secures one set of bytes.
  Retries of identical bytes are the only repeat.
- **No plaintext on air.** A frame marked for encryption has zeros in DMA memory wherever ciphertext
  belongs until that ciphertext is written.
- **Order on air.** Counters under one key rise in the order frames start, retries excepted.
- **Counter reported.** Every spent counter is reported in `RxFrame.ack_security` or
  `TxDone.sent_header`. The stack stores ahead of the counters it has seen. Each outstanding
  report holds an event slot, so the queue bounds the number of unreported counters and
  `unreported_counters` exceeds that bound.
- **ACK before crypto.** An ACK's launch is armed in hardware before its MIC is computed, and crypto
  never delays it. Where the MAC starts the ACK from a software signal, as on the ESP, the signal is
  given with the MIC already in place, and before any other work on the received frame
  ([ESP OpenThread](esp-openthread.md) proposal 17).
- **One terminal.** A timed TX ends in exactly one `tx_done`, like any other.
- **Launch never early, late within the bound.** A timed TX's launch is on its tick or at most
  `tx_at_lateness_us` after it; otherwise the TX ends `missed` or `failed`. The SFD follows the launch
  by a measured time whose error is in `uncertainty_10us`. On the nRF52840 the bound is zero: the
  launch is on its tick or does not happen.
- **No deaf gap.** After `receive_after`, idle RX is on before `tx_done` can be polled, and RX
  restarts from the interrupt that ends the transmission. Two things can delay it, as they delay any
  RX: a driver that listens only with a free RX slot starts at the `poll` that frees one, and a driver
  that shares the radio starts when coexistence lets it. The caller never has to ask for RX again.
- **Window is lowest.** A receive window never delays, refuses or retunes another operation.
  A frame that already owns the RX arm and its immediate ACK retire under the normal rules for
  that owner. Timed TX applies its launch-specific close rule.

## Design tables

These add rows to the tables in [ieee802154.md](ieee802154.md). A phase or event not listed behaves
as it does there.

### 1. Phases

| Phase | Hardware doing | Entered by | Left by | Owner of the transition |
| --- | --- | --- | --- | --- |
| `tx_wait` (logical TX state) | The existing RX, auto-ACK or off phase retains the hardware | `transmit` with `tx_at_us` far enough ahead | CC1 at launch minus lead: close RX, arm the launch, go to `tx` or `tx_cca`. An ACK-requesting frame goes to `auto_ack` and comes back. Sleep, Disable or fault: abort | Masked resolver; foreground for explicit stops |
| `rx`, as a window | RX on the window's channel | CC1 at window start from `off`, or idle continuation while a window is open | Window end (as response cutoff: an SFD before it owns the frame), any foreground operation | Masked resolver |
| `auto_ack`, enhanced | CC0 launches TXEN while the resolver builds the separate ACK buffer. TXREADY starts TX once the resolver enables its shortcut | END of an eligible version-2 frame | PHYEND, a stop, or a withheld ramp | Masked resolver |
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
| `ack_packet` | resolver builds the PHR and header during the launch and ramp, then seals the MIC after arming START | EasyDMA | phase `auto_ack`; START can read the separate buffer only once its PHR and header are visible and any counter is spent |
| `tx.receive_after` | `transmit`; cleared by `sleep`, `disable`, `set_rx_on_when_idle` | resolver, at the terminal | mask |
| `tx.launch_tick` | `transmit` | resolver | mask; set only in `tx_wait` and the timed attempt |
| TX seal history | resolver after sealing with a fresh counter | `transmit` at admission | mask; FIFO eviction |
| TX seal and sent header | resolver at launch | retries, `take_event` | mask; cleared by the next admission |
| `windows` (current, next) | `receive_at`; resolver retires | resolver, idle continuation | mask; absolute ticks |
| ECB | `hal.ecb` | nobody else | critical section per block, so foreground crypto and this ISR can share it; MPSL in a BLE image |

CC1 wakes the earliest live deadline, including the launch lead, the next window boundary, and
the existing protocol deadline. A response window retains priority over a scheduled receive
window. Between coexistence slots the deadlines stay armed, as a backoff's does. A launch without
a grant ends as `missed`. The driver requests a normal grant shortly before launch commitment.
A receive window without a grant requests normal listening for its remaining time.

In `tx_wait`, RX, the auto-ACK launch and the owned-RX close watchdog retain CC0 and the ACK-launch
PPI channel under their existing rules. At the CC1 launch commitment, the resolver must quiesce
that owner, revoke its route, then clear CC0's event and read it back before enabling the timed
launch route. The route is released once the ramp is observed, or on miss or abort. A timed CCA
uses the launch tick plus the ramp for its origin and does not capture RXREADY in CC0.

An enhanced ACK must reserve room for the maximum ACK length before taking CC0.
The resolver retires the RX arm and takes CC0 for TXEN with TXREADY_START clear.
It then builds the ACK and enables TXREADY_START once the PHR and header are ready.
The shortcut owns START. If TXREADY races its enable, TX shows that the
shortcut fired, while a radio left in TXIDLE missed the edge (nRF52840 PS v1.11 §6.20,
Radio states and SHORTS). A withdrawing grant prevents TXEN arming. A build failure
or missed edge withholds an ACK after TXEN arming. The resolver revokes CC0 and SHORTS
before DISABLE and delivers the RX frame with `ack_sent` false. Every spent counter
is reported in `ack_security`, including on a withheld ACK. A successful cancellation
resumes the selected continuation. A disable timeout faults the radio. A stop or slot
end uses the same revocation order. In coexistence, RX completion and the slot margin
are handled at the same callback priority, and ACK admission reserves time before
the margin for the full ACK.

### 3. Events × phases

| Event | `off` | `rx` | `tx_wait` | `tx`, `tx_cca` | `auto_ack` | `ack_rx`, `ack_drain` |
| --- | --- | --- | --- | --- | --- | --- |
| CC1 | open a due window | end a window at its own end; hand over to a successor at its start | launch after old owner retires | as untimed | when an ACK still owns the radio at commitment, publish its RX disposition before completing the timed TX as `missed` | sender cutoff |
| END, version-2 frame, ACK wanted | impossible | arm TXEN, build header, spend counter, arm START, secure | same, if the maximum ACK ends before launch minus lead; else deliver unACKed | impossible | impossible | match as enhanced ACK if we sent version 2, else not ours |
| END latched as launch commits | n/a | n/a | a complete frame is delivered unACKed; an incomplete owned one is `rx_error.aborted` | n/a | n/a | n/a |
| TXREADY | impossible | impossible | impossible | untimed: START, then secure. Timed: already started, secure | shortcut starts TX once armed; an earlier edge withholds the ACK. Interrupt stays masked | impossible |
| Octets written after START are done too late for DMA | n/a | n/a | n/a | end the attempt as `failed`, no retry | deliver with `ack_sent` false | n/a |
| ECB error | n/a | n/a | n/a | retry within a bound, then as the row above | same | n/a |
| any TX terminal, `receive_after` set | n/a | n/a | idle RX on, on the TX channel | same | n/a | same |
| no grant at launch (coexistence) | n/a | n/a | `missed` | n/a | n/a | n/a |

Opening a window and arming a launch both compare against the running counter after arming, so a
tick that passes during setup is serviced, not waited for.

### 4. Entry points × phases

A blank cell is as in ieee802154.md.

| Call | disabled | `off` | `rx` | `auto_ack` | `backoff` | `tx_wait` | `tx`, `tx_cca`, `ack_*` | `ed`, `cca` | `stopping` |
| --- | --- | --- | --- | --- | --- | --- | --- | --- | --- |
| `transmit`, timed | InvalidState | run | run; keeps receiving | run; `tx_wait` after the ACK | Busy | Busy | Busy | Busy | run when retained RX is the only owner |
| `transmit`, secured | as unsecured in every phase | | | | | | | | |
| `receive_at` | InvalidState | run | record | record | record | record | record | record | record |
| `set_mac_keys`, `raise_frame_counter`, `set_csl`, `set_csl_sample_time`, `set_ack_probing` | run | run | run | run; the ACK on air keeps its key | run | run | run; the attempt on air keeps its key | run | run |
| `set_alternate_short_address`, `set_accept_unaddressed` | as `set_short_address` in every phase | | | | | | | | |
| `clock_accuracy`, `tx_at_lateness_us`, `tx_at_lead_us` | run | run | run | run | run | run | run | run | run |
| `receive`, `energy_scan`, `cca`, untimed `transmit` | | | | | | Busy | | | |
| `rssi` | | | | | | as `rx` | | | |
| `sleep` | | | ends an open window | | | abort the TX | | | |
| `set_rx_on_when_idle(false)` | | | | | | closes idle RX, keeps the TX | | | |

`sleep` turns the receiver off and suspends the configured idle RX policy. An explicit receive,
enabling idle RX, or completing a TX restores the policy, including a timed TX cut short by a
coexistence margin. Future receive windows can listen while
the policy is suspended. A stack that wants
OpenThread's Sleep, which must not interrupt a window, uses `set_rx_on_when_idle(false)`, as [the adapter already does](#7-consumer-trace).

### 5. Timing budget

| Quantity | Value | Source | Used in |
| --- | --- | --- | --- |
| ACK turnaround | 192 µs | IEEE 802.15.4 aTurnaroundTime, 12 symbols | ACK launch tick |
| END pipeline, fast ramp | 23 µs, 40 µs | as ieee802154.md | arm TXEN within 129 µs of captured END, finish the PHR and header by TXREADY |
| SHR, PHR | 160 µs, 32 µs | IEEE 802.15.4 2.4 GHz PHY | ACK SFD = launch + 203; CSL reference = SFD + 32 |
| TXEN to end of SFD on air | 203 µs: 40.5 to TXREADY, then 162.5 | measured; the end of SFD is PHYEND less the frame's air time | every launch tick, CSL phase |
| TX ADDRESS to end of SFD | 22 µs | measured the same way | TX timestamps |
| One octet | 32 µs | 250 kbit/s | when DMA reaches the first octet written after START: the frame counter, the CSL IE or the first protected octet |
| ECB block | 7.2 µs at most; 18 µs with the CPU's share | PS v1.11, ECB electrical specification; measured | crypto bound |
| ACK crypto | about four blocks, 0.1 ms, finished before the MIC's first octet is fetched: about 800 µs after END for the shortest | derived | checked against the MIC's first octet, less one octet for prefetch |
| TX crypto, longest frame | about twenty blocks, 0.5 ms, finished before the first protected octet: about 670 µs after START for a short-address header | derived | checked the same way; a longest frame whose header is much shorter ends as `failed` |
| Launch lead | `timed_launch_lead_us` | driver setup budget: a masked foreground call that holds off CC1, then closing a reception and delivering the longest frame, if it ended before the close. Estimated with an instruction-level model of a ReleaseSmall image; the self-test measures a launch without a reception | `tx_wait`, `missed`; a reception that would end after the commitment is aborted |
| CCA before a timed SFD | RXEN at T − 352 µs: ramp 40.5, CCA 128.5, CCA to TXREADY 20.5, SHR 162.5 | measured | timed launch |
| Enhanced ACK on air | at most 64 octets of PSDU; longer is never built | design choice | coexistence slot size for our ACK and for the one we wait for, sender's END watchdog |
| CSL unit | 160 µs (10 symbols) | IEEE 802.15.4-2015, CSL IE | phase, period |
| Clock accuracy reported | 40 ppm default, a `Config` field; uncertainty from the measured SFD error | IEEE 802.15.4 PHY tolerance; hardware | `clock_accuracy` |
| Launch lateness reported | 0 µs | TIMER3 CC0 starts TXEN or RXEN through PPI with no CPU step (table 1); PPI synchronization is at most one 16 MHz period, 62.5 ns (PS v1.11 §6.16, as [ieee802154.md](ieee802154.md) cites it); a tick crossed before the route is enabled ends `missed` (`arm_timed_launch`). The PPI delay is inside the measured "TXEN to end of SFD on air" time above, and its variation inside that time's error, which the uncertainty reports, so no lateness is left beyond it and the ceiling is zero ([Decision 6](#6-a-timed-launch-may-be-late-by-a-bound-its-driver-declares)) | `tx_at_lateness_us` |
| Coexistence mask hold | key binding, header fingerprints, digest comparison and seal publication under the mask | driver, with payload hashing before the mask | coexistence slot margin |

CSL phase uses the ACK launch tick, the requested SFD for timed TX, or the captured START
for untimed TX. Phase is the time from the CSL reference to the next sample, modulo the period,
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
| `Enable`, its address filter | `set_accept_unaddressed(true)` |
| `Transmit` | always `receive_after`: the radio API ends every transmission in Receive. The adapter's phase follows at `tx_done` and needs no `receive` call. `init` requires the capability |
| `SetMacFrameCounter(n)` | while `init` restores: `raise_frame_counter(n + unreported_counters)`, saturating, or zero if `n` is. After `init`: start a hold with `n` as its counter; the radio is left alone |
| `SetMacKey` | while `init` restores: `set_mac_keys`, then `raise_frame_counter` with the restored counter, as above. After `init`: add the keys to the hold. `process` stores OpenThread's state, then calls `set_mac_keys` and `raise_frame_counter` with the held counter: a key already installed keeps its own counter, so the held one still has to reach it. OpenThread always sets zero first when it rotates, so a new key starts at zero and an old one is never rewound |
| `SetMacFrameCounterIfLarger(n)` | during a hold, raise the held counter to `n`; otherwise `raise_frame_counter(n)`. Adding `unreported_counters` here could take the radio past what OpenThread has stored |
| `Transmit`: `mIsSecurityProcessed`, or security off | `.none` |
| else `mIsHeaderUpdated` | `.keep_counter` |
| else | `.assign_counter` |
| `mTxDelayBaseTime + mTxDelay`, if either is set | `tx_at_us`, extended to 64 bits against `now_us`; retries zero. `init` requires `tx_at_lateness_us` |
| `TxDone` | if `sent_header` is not null, copy it over the frame's header and set `mIsHeaderUpdated`. `missed` is `OT_ERROR_ABORT`: OpenThread reschedules at the next sample. That covers a CSL transmission an unsuppressible hardware ACK made late, as `transmit_timing` allows |
| `ReceiveDone`: `mAckedWithSecEnhAck`, `mAckFrameCounter`, `mAckKeyId` | `RxFrame.ack_security` |
| `ReceiveAt` | `receive_at`, start extended to 64 bits. Accepted in any enabled phase of the adapter |
| `Sleep`, `Receive` | unchanged: `set_rx_on_when_idle(false)`, and `receive` with it true |
| `EnableCsl`, `ResetCsl` | `set_csl`; addresses arrive big-endian and are reversed |
| `UpdateCslSampleTime` | `set_csl_sample_time`, extended to 64 bits |
| `GetCslAccuracy` | `clock_accuracy().ppm` |
| `GetCslUncertainty` | `clock_accuracy().uncertainty_10us` plus `tx_at_lateness_us` rounded up to 10 µs units, saturating at 255, a conservative addition ([Decision 6](#6-a-timed-launch-may-be-late-by-a-bound-its-driver-declares)). The RCP's `RCP_CSL_UNCERTAINTY` property calls the same function (`ncp_base.cpp`). OpenThread reads the value in the CSL Clock Accuracy TLV it sends to children, in this device's own CSL receive window (`sub_mac_csl_receiver.cpp`, `DetermineWindow`), and, through a child, in `CalcParentCslMetric` and the parent info (`router.cpp`) |
| `GetBusLatency` | `tx_at_lead_us`, or 0 without it ([Decision 7](#7-a-driver-declares-how-early-it-wants-a-timed-tx)) |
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

Every user of `transmit_timing`, `tx_at_us` and `ClockAccuracy`, and what `tx_at_lateness_us`
([Decision 6](#6-a-timed-launch-may-be-late-by-a-bound-its-driver-declares)) changes for it:

| Consumer | Reads today | Change |
| --- | --- | --- |
| `drivers/src/base/IEEE802154_Radio.zig` | defines `transmit_timing`, `tx_at_us` ("past or too-near times end as missed"), `ClockAccuracy` | the optional slot and its wrapper, which returns `Unsupported` when the slot is null; `tx_at_us` and `transmit_timing` state the bound; `ClockAccuracy` says its uncertainty excludes it |
| `modules/openthread/src/radio.zig`, `init` | the `required` capabilities, `transmit_timing` among them, and `required_calls` | `tx_at_lateness_us` joins `required_calls` |
| `radio.zig`, `request_tx` | `mTxDelayBaseTime + mTxDelay` into `tx_at_us` | none |
| `radio.zig`, `otPlatRadioGetCslUncertainty` | `clock_accuracy().uncertainty_10us` | adds the bound, as table 7 |
| OpenThread's CSL Clock Accuracy TLV (`mle.cpp`, `AppendCslClockAccuracyTlv`) and the child's window built from it (`sub_mac_csl_receiver.cpp`, `DetermineWindow`) | the parent's `otPlatRadioGetCslUncertainty` | each side of every child's window grows by the bound, rounded up to 10 µs units ([Decision 6](#6-a-timed-launch-may-be-late-by-a-bound-its-driver-declares)) |
| OpenThread's own CSL receive window (`sub_mac_csl_receiver.cpp`, `DetermineWindow`, the `GetCslUncertainty` term) | this device's `otPlatRadioGetCslUncertainty`, beside its parent's | each side of this device's window, when it is a CSL child, grows the same way, though its transmit lateness does not move what it receives |
| OpenThread parent selection (`mle.cpp`, `CalcParentCslMetric`, compared in `Mle::Attacher::IsBetterParent`) | a candidate parent's uncertainty from its TLV | a parent whose driver declares a nonzero bound can rank below an otherwise equal one |
| OpenThread parent info (`router.cpp`, `Router::Info::SetFrom`; `otThreadGetParentInfo`; the NCP's parent-info property in `ncp_base_mtd.cpp`) | the parent's uncertainty from its TLV | reports the larger value; no code change |
| `radio.zig`, `otPlatRadioGetCslAccuracy` | `clock_accuracy().ppm` | none: the bound is fixed, not drift |
| OpenThread RCP (`modules/openthread`, `owner.is_rcp`) | the same `radio.zig` functions, through Spinel | none beyond the rows above |
| `modules/openthread/test/sim.zig` | implements `transmit_timing` and `clock_accuracy`; launches exactly on `tx_at_us` or reports `missed` | implements the slot from a per-radio lateness setting, zero by default, and puts each timed SFD that many microseconds after `tx_at_us` |
| `modules/openthread/test/sim_tests.zig` | drives `SimRadio` directly; "timed TX uses local SFD time, honors timed CCA and misses past deadlines" checks the SFD at `tx_at_us` | the same test with a nonzero lateness setting: the SFD lands that far after `tx_at_us` and the slot returns the setting |
| `modules/openthread/test/rcp_tests.zig` | the RCP over Spinel against `SimRadio`, timed TX among the calls | lateness stays zero, so its timed-TX tests are unchanged; a test reads `SPINEL_PROP_RCP_CSL_UNCERTAINTY` with a nonzero setting and finds the rounded sum |
| `modules/openthread/src/network_test.zig`, beside "CSL delivers queued echo with secured enhanced ACKs and no child poll" | OpenThread nodes on `SimRadio`, a CSL child among them, all launching on the tick | a new test: the parent's radio launches every timed TX late by its declared bound, and the CSL child still receives the queued echo |
| `modules/openthread/src/radio_tests.zig`, `package_test.zig` | mock radios with `transmit_timing` and `clock_accuracy` | implement the slot; `radio_tests.zig` checks the uncertainty sum, its rounding and its saturation, and that `init` refuses a radio without the slot |
| `examples/nordic/nrf5x/src/selftest/ieee802154_enhanced.zig`, `timing_tx_case` | `tx_at_us`; accepts an SFD within ±`uncertainty_10us` of it | accepts from −`uncertainty_10us` to +`uncertainty_10us` + `tx_at_lateness_us` |
| `examples/espressif/esp/build.zig`, the enhanced portable probes without coexistence | both timing capabilities against the build option; one window and one timed TX | none: they are built ReleaseSmall at the chip's default clock, where the ESP reports the capabilities ([esp-openthread.md](esp-openthread.md) proposal 6) |
| `examples/espressif/esp/build.zig`, the coexistence probe | `transmit_timing` against the build option; with it, one window and one timed TX | asserts that both timing capabilities are false, with the option too, and that `receive_at` and the timed TX return `Unsupported`. Once GAP-launch has passed in coexistence images, it asserts them against the option again, at 160 MHz ([esp-openthread.md](esp-openthread.md) proposal 6, "Coexistence") |
| `port/nordic/nrf5x/src/hal/radio/ieee802154.zig` | implements `transmit_timing` and `clock_accuracy` with `ieee802154_enhanced` | the slot, zero, with `ieee802154_enhanced`; null without it |
| `port/espressif/esp/src/hal/radio/ieee802154/portable.zig` | implements `transmit_timing` and `clock_accuracy` with the enhanced option | the slot, `timed_launch_skew_us + 1` (the start skew and TIMER0's resolution, [Decision 6](#6-a-timed-launch-may-be-late-by-a-bound-its-driver-declares)), with the enhanced option; null without it. Outside its qualified CPU clock and build, and in coexistence images until GAP-launch has passed in them and below 160 MHz after that, the ESP reports neither timing capability and leaves this slot, `receive_at` and the CSL setters null ([esp-openthread.md](esp-openthread.md) proposal 6) |
| `port/espressif/esp/src/hal/radio/ieee802154/portable_enhanced.zig`, the comment on `timed_launch_skew_us` | says the launch tolerance is "pending a contract decision" | cites Decision 6 and says the slot declares the constant plus one |
| `modules/zigbee` | `capabilities()` for ACK timeout, idle RX, source match and energy scan; not `transmit_timing` | none. A Green Power timed reply ([zigbee.md](zigbee.md)) reads the bound when it is added |
| `drivers/src/ieee802154/Sniffer.zig`; the mocks in `drivers/src/base/ieee802154_radio_tests.zig`, `drivers/src/ieee802154/tests.zig` (its fake radio's vtable), `modules/zigbee/src/radio_test.zig` and the `Blocking` adapter's vtable in `port/espressif/esp/src/hal/radio/ieee802154/portable_matrix.zig` | capabilities other than `transmit_timing` | none: they report no `transmit_timing`, so the slot stays null |

The questions in [DRIVER_DESIGN.md](../../DRIVER_DESIGN.md) §7: `sent_header` and `ack_security` live
as long as their event. No call blocks, and none needs new queue space: a timed or secured TX
reserves what any TX does, and a window reserves nothing until it hears a frame.

## Test plan

| Level | What runs |
| --- | --- |
| Host, pure | every row of table 6; IEEE Annex C vectors; parsers fuzzed against truncation |
| Host, driver | every cell of tables 3 and 4 on the register fixture the driver's tests already use; counter order and uniqueness over random interleavings of TX, retry, ACK and rotation |
| Host, OpenThread | the test changes in the consumer trace, among them a parent whose simulated radio launches late by its declared `tx_at_lateness_us` still reaching its CSL child, and one whose radio misses every frame that comes later than its declared `tx_at_lead_us` (`network_test.zig`) |
| Build | every image without the radio unchanged (`scripts/image_compare.sh`, radio mode lists the rest); one example with the option on |
| Hardware | two boards, one of them not running our code where that is possible |

Hardware measurements come first, because they set constants above:

1. Done: ADDRESS on TX comes 22 µs before the end of SFD, not at it. Existing TX timestamps are early
   by that much; the fix is its own PR.
2. ECB block time, ACK and longest-frame crypto time, and the margin from END to the armed ACK for
   the longest secured frame.
3. Launch lead, and the SFD error of timed frames with and without CCA.

Then: a beacon-style broadcast answered before the sender polls, the answer received; ACKs accepted
by an OpenThread peer, with and without CSL and probing IEs; timed frames heard in the peer's window;
windows that hear a timed peer and nothing else; counters across key rotation.

## Prior art

- **OpenThread v2026.12.0** `include/openthread/platform/radio.h`, `sub_mac.cpp`, `mac_frame.cpp`
  (BSD-3-Clause): the contract this serves.
- **Nordic `nrf_802154`, nrfxlib v3.4.2** (BSD-3-Clause): the same chip. `enh_ack_generator` builds
  the ACK as the frame arrives; we build it at END, which fits the turnaround and needs one parse.
  `aes_ccm_acc_ecb` encrypts after the frame has started on air, with zeros in the buffer until
  then; we do the same, but start from the TXREADY interrupt we already take. `ie_writer` computes
  CSL phase from the clock at ADDRESS; we compute it from the scheduled launch. `delayed_trx` keeps
  receiving until a timed transmission is due; so do we. Zephyr's OpenThread
  platform asks it for one frame counter shared by all keys
  ([Decision 2](#2-a-counter-belongs-to-a-key)).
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

- In a BLE image, ask MPSL for radio time ahead of a launch or window, or use whatever grant is held?
  The first version uses the normal requests and reports `missed`; hardware says whether that is enough.
