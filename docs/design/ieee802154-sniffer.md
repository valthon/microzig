# IEEE 802.15.4 sniffer

Covers: drivers/src/ieee802154/, examples/nordic/nrf5x/src/ieee802154_sniffer.zig, scripts/ieee802154_sniffer/

## Purpose

Captures 802.15.4 traffic over any `IEEE802154_Radio` and streams it as pcapng, so Wireshark shows
it live. The library is port-agnostic and does no I/O: the application moves its bytes to the host.
The first application is the nRF52840 over USB CDC. A Wireshark extcap script drives the device.
The sniffer never transmits, and decryption is Wireshark's job.

## Code map

- `drivers/src/ieee802154/Sniffer.zig:Sniffer`: capture state machine, output ring and commands
- `drivers/src/ieee802154/pcapng.zig`: pcapng block and TAP header encoders, pure functions
- `examples/nordic/nrf5x/src/ieee802154_sniffer.zig`: radio and USB CDC setup, main loop
- `scripts/ieee802154_sniffer/`: extcap script, Windows launcher, installation guide and tests

## Invariants

- Everything runs in one foreground context. The radio driver owns its interrupts; the sniffer
  polls it to null on every `step` and never registers a notify hook.
- `step` adds no wait to the radio driver's own bounded ones. The application consumes from the ring
  what the CDC buffer accepts and calls `flush` on every pass, also with an empty ring. It reads
  commands whether or not the host is reading the capture, so a stalled reader cannot lock out
  `stop` or `start`.
- Continuous receive is set once, while the radio is still disabled. Promiscuous mode and bad-FCS
  delivery are set before a capture's first `receive`, so the radio never acknowledges. A radio without bad-FCS delivery answers `fcs=all` with an error.
- The ring holds whole blocks. A block that does not fit is dropped whole, newest first.
- Every loss the sniffer can see reaches the capture: a frame dropped by the ring counts in the
  next frame's `epb_dropcount`; a radio overrun, aborted reception or fault, whose frame count is
  unknown, becomes a comment on the next frame. The driver reports a fault ahead of older frames, so
  its comment waits for the first frame after recovery. Totals are in every statistics block.
- A frame's channel, RSSI, LQI, FCS and time come from its own `RxFrame`, never from the request in
  force when it is encoded. Frames with a bad FCS keep their received FCS bytes.
- Between `start` and `stop` every output byte belongs to a pcapng block. Text goes out only while
  idle.
- An application that does not reference `drivers.ieee802154` contains none of this code.

## Wire format

Device to host is pcapng (draft-ietf-opsawg-pcapng), little-endian, instead of classic pcap,
because only pcapng has a per-packet drop count, error flags and comments.

| Block | When | Contents |
| --- | --- | --- |
| Section Header | `start` | `opt_comment` `id=<id>`, echoing the host's id |
| Interface Description | after it | link type 283 (IEEE 802.15.4 TAP), microsecond timestamps |
| Enhanced Packet | each frame | TAP header, PSDU with FCS, `epb_flags` (inbound, CRC error bit), and `epb_dropcount` and `opt_comment` when there is a loss to report |
| Interface Statistics | each second, and to answer a command | frames received and dropped, and `opt_comment` with a report line |

TAP TLVs (TAP Link Type Specification 1.2, §3): FCS type 16-bit CRC, RSS, channel assignment (page
0), start-of-frame and end-of-frame time, LQI. Start of frame is the end of the SFD, the instant the
driver captures. End of frame is computed from the PSDU length (§ Timing budget). Both count
nanoseconds on the radio clock. The packet block's own time is the same instant in microseconds,
offset to the host's clock by `time`, or left on the radio clock without it. A frame without a
hardware time omits both TLVs, takes the time it was polled, and says so in its comment.

A report line is `<tag> channel=<n> received=<n> dropped=<n> overruns=<n> aborted=<n> faults=<n>`,
counted since `start`. The tag tells a reply from a periodic report:

| Tag | Meaning |
| --- | --- |
| `stats` | periodic |
| `ok <command>` | the command took effect: `start`, `tune`, `stop` or `status` |
| `error <command> <reason>` | it did not, and nothing changed except that a failed `start` leaves the device idle; `<reason>` is one word. An unknown command is `error unknown command`. |
| `error capture fault` | unsolicited: the radio did not recover and the capture is over |

One reply answers each command, except that `start` and `stop` replace a reply not yet in the ring.
`start` replies after its section and interface blocks. `start` and `tune` reply once the radio
accepts the channel, so the host never shows a channel the radio is not on; if the radio never
recovers, `error capture fault` is the answer. Other commands wait for that reply.
While idle the same line goes out as text ending in CR LF instead, which is also how a failed
`start` replies; the blocks it may have queued first are discarded.

Host to device is one ASCII command per line:

| Command | Effect |
| --- | --- |
| `start channels=<list> [dwell=<ms>] [id=<hex>] [time=<unix µs>] [fcs=all\|good]` | Empty the ring, begin a section and receive. `<list>` is like `15`, `11-26` or `11,15,20-22`; with more than one channel, hop every `dwell`. `time` sets the wall clock that frame times are offset to. |
| `tune channels=<list> [dwell=<ms>]` | Change channels without ending the section. |
| `stop` | Stop receiving, record what was already received, end with statistics. |
| `status` | Report now. |

After a capture that ended without `stop`, old bytes can still be in the USB endpoint, and `start`
can cut a block short. The host discards everything up to the Section Header with its own `id`, and
forwards only complete blocks.

## Wireshark side

The extcap script answers `--extcap-interfaces` with one interface per attached sniffer, found by
USB ID and serial number without opening any port; `--extcap-dlts` with 283; and `--extcap-config`
with channels, dwell and bad-FCS options. `--capture --fifo` opens the port, sends `start`, and
forwards section, interface and packet blocks. Statistics blocks stay in the script, which reports
losses and errors to the toolbar log and status bar. A capture to a file keeps them. The toolbar's channel control, on
`--extcap-control-in`, sends `tune`. Wireshark repeats a toolbar edit at the start of each later
capture, and the script honors it over the configured channels, because the toolbar shows it. It
waits briefly for that edit before `start`, so no frame comes from another channel; TShark never
sends it. An edit repeated after `start` is not applied, so it cannot mix channels. It stays in the
toolbar for the next capture, and the log reports the channels in use. Wireshark forgets an edit when
the script sets the field to anything else, so a successful `tune` sets nothing, and Wireshark itself
refuses invalid channels. Clearing the field, or the Reset button, returns to the configured channels.
On exit the script sends `stop`.

## Design tables

### Phases

| Phase | Radio | Entered by | Left by |
| --- | --- | --- | --- |
| `idle` | asleep | init, `stop`, a fault the radio cannot recover from | `start` |
| `tuning` | as before: off, or still receiving on the old channel, whose frames are recorded | `start`, `tune`, dwell end | `receive` accepted |
| `capturing` | receiving | `receive` accepted | `tune`, dwell end, `stop`, fault |
| `recovering` | disabled by its fault path | fault event | `enable` accepted, or the retry limit |

`receive` returns `Busy` while the driver services a latched completion, so `tuning` retries it once
per step. `recovering` calls `enable` at intervals on a clock the application
passes to `step`, because a disabled radio's clock may stand still; each failure counts toward the limit, with or
without another fault event, and success goes to `tuning`. `start` enables a disabled radio or
reports the error and stays `idle`.

### Ownership

| Field | Written by | Read by | Guard |
| --- | --- | --- | --- |
| requested channels, dwell | commands | `step` | none, single context |
| current channel index, hop deadline | `step` | `step` | none |
| ring | `step`, commands append | application consumes | none |
| pending drop count and loss notes | `step` | next frame that fits clears them | none |
| unanswered `start` or `tune` | command; accepted `receive`, `stop`, `start` or recovery failure clears it | `step`, commands | none |
| pending reply or statistics | command, accepted `receive`, each second, recovery failure | `step`, until it fits | none, one slot: the host waits for each reply |

### Events × phases

| Radio event | `idle` | `tuning`, `capturing` | `recovering` |
| --- | --- | --- | --- |
| `rx` | discard | record | record: received before the fault |
| `rx_error` | discard | note the loss | note the loss |
| `fault` | record in status | note, enter `recovering` | count against the retry limit |
| others | ignore: the sniffer starts no such operation | ignore | ignore |

`stop` sleeps the radio and then polls to null before leaving `capturing`, so frames already queued
are recorded. `start` sleeps the radio, polls to null and empties the ring before it opens the
section, so frames from the last capture cannot enter the new one. `sleep` and a retuning `receive`
may turn a frame that just ended into `rx_error.aborted`, which is noted like any other loss.

### Entry points × phases

| Call | `idle` | `tuning`, `capturing` | `recovering` |
| --- | --- | --- | --- |
| `start` | run | run: restarts | run: restarts, with `enable` first |
| `tune` | error, text | run | run: used, and answered, after recovery |
| `stop` | text | run | run: cancels recovery; the radio is already off |
| `status` | text | statistics block, after any unanswered `start` or `tune` | same |
| malformed command | error, text | error, statistics block, in turn like `status`; capture unchanged | same |

### Timing budget

| Quantity | Value | Source | Used in |
| --- | --- | --- | --- |
| Octet on air | 32 µs | IEEE 802.15.4-2006 §6.5: 62.5 ksymbol/s, 4 bits each | end-of-frame time |
| Start to end of frame | 32 × (1 + PSDU length) µs | the PHR octet and the PSDU follow the SFD | end-of-frame time |
| Shortest delivered frame | 256 µs | IEEE 802.15.4-2006 §6.3: 6 octets before the PSDU; 2 octets is the least the nRF driver delivers, only with a bad FCS allowed | worst-case frame rate |
| Longest gap between `step` calls | 16 such frames | `event_capacity` in the nRF driver | main loop, including the driver's bounded stop when hopping |
| Worst-case output rate | one minimum block per such frame, under half of full-speed USB's bulk ceiling | this table; USB 2.0 §5.8.4 | ring absorbs host pauses only |
| Shortest dwell | 10 ms | several maximum-length frames | `dwell` validation |

## Prior art

- nRF Sniffer for 802.15.4 (Nordic, `nrfconnect/sdk-nrf` sample and extcap script; read, not
  copied: its licence limits use to Nordic chips) prints hex lines from a shell. Its script drops the
  FCS, so a corrupt frame cannot be seen; it tags frames with the requested channel, anchors time on
  the first frame's arrival, and ignores toolbar input, so changing channel means a new capture.
- Zephyr's `samples/net/ieee802154/sniffer` (Apache-2.0) also prints hex lines, recomputes the FCS
  on the host because its radios discard bad frames, refuses to retune while capturing, and keeps
  its drop count in a shell command. Its optional log file answers the same need as our toolbar log.
- This design keeps what both have (TAP metadata, extcap, plain CDC) and adds bad frames with their
  real FCS, hardware end-of-SFD times, retuning and hopping within a capture, and losses recorded
  where they happened.
- `PassiveCapture` in `examples/nordic/nrf5x/src/selftest/ieee802154.zig` is the same radio setup as
  text for the radio bench. `cdc_console` supplies line framing and USB polling here too.

## Shared patterns

- [IEEE 802.15.4 radio](ieee802154.md): § Zigbee and capture is this consumer's interface trace.
- [USB device stack](usb-device.md): CDC class driver.

## Evidence

- Wire format, losses and phases: host tests in `drivers/src/ieee802154/`, against a fake radio.
- Script framing, resynchronization and extcap answers: `scripts/ieee802154_sniffer/` tests.
- XIAO nRF52840 Sense, script on Windows: captured an ESP32-H2 transmitting back to back without
  ring drops or overruns, and existing Zigbee and Thread networks whose frames TShark decodes with a
  correct FCS. With the reader stalled, delivered plus dropped frames equal those received. Retuning
  and quitting over named pipes speaking Wireshark's control protocol work.
- Wireshark and TShark on Windows capture live from the same board: channel options, toolbar
  retuning, a rejected channel, stopping and restarting.
- TShark on Linux captures live through the script, with a replayed device.

## Open questions

- USB serial numbers are fixed at compile time, so Windows cannot tell two sniffers apart by serial.
