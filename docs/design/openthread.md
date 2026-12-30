# Thread over OpenThread

Covers: modules/openthread/, drivers/src/base/IEEE802154_Radio.zig, drivers/src/kv_store.zig, modules/foundation-libc/

## Purpose

`modules/openthread` runs a Thread node on any chip whose HAL implements
[`IEEE802154_Radio`](ieee802154.md)
([#50](https://github.com/valthon/microzig/issues/50)). An application picks a role at build time:
an FTD (router, leader, parent of sleepy children) or an MTD (end device, sleepy or not). The same
package later builds the RCP role ([#51](https://github.com/valthon/microzig/issues/51)), so the
files that role needs depend on nothing else in the package.

A node does not go through lwIP: OpenThread carries its own IPv6, UDP, CoAP, DNS and SRP.
[Thread border router](thread-border-router.md) joins the package to lwIP and a second network.
nRF52840 comes first, then ESP32-H2. Nothing in the package names a chip.

The radio-only `rcp` role shares the adapter and alarms. Its host owns the Thread stack and
settings, and the radio adapter remembers spent counters across Spinel resets. See
[OpenThread radio co-processor](openthread-rcp.md).

## Decisions

### 1. Wrap OpenThread

| | Wrap OpenThread | Write a Thread stack in Zig |
| --- | --- | --- |
| Scope | a platform layer: radio, alarms, settings, entropy, crypto hooks, logging | MLE, 6LoWPAN, mesh routing, network data, DTLS with EC-JPAKE, CoAP, SRP, and the same platform layer |
| Interoperability | the stack the other vendors ship, so a defect found here is in our platform layer | every defect is ours to find against their stack |
| Right to build it | BSD-3-Clause, plus Mbed TLS under Apache-2.0 | needs the Thread specification, whose download agreement grants no right to implement it |
| RCP (#51) | upstream source, same platform layer | Spinel as well |
| Cost | C++ in the build; a node takes a large share of a small chip's flash | years |

The trial build behind this choice compiled OpenThread's core and Mbed TLS with Zig's own C and C++
compilers for Cortex-M4 and RV32, with no C++ standard library and no static constructors. It fits
an nRF52840 and an ESP32-H2 with most of the flash left.

**Licences.** Both are build dependencies, never vendored. Mbed TLS is dual-licensed and we take
Apache-2.0. The module's README carries what a firmware author owes: the BSD and Apache notices in
the product's documentation. It also says what neither licence covers. The Thread Group states that
membership is necessary to ship Thread technology, and OpenThread's `NOTICE` reserves members'
patents. That falls on whoever ships a product, whichever stack it runs, and is why we neither
claim certification nor use the Thread mark for our own code.

### 2. Versions

OpenThread's newest monthly release, pinned by tag (v2026.12.0 at design time), with the Mbed TLS
that release pins (3.6 LTS). Mbed TLS 4 is newer, but OpenThread selects 3.6, and its DTLS and
EC-JPAKE code is tested against that. GitHub's archive omits submodules, so each is its own
`build.zig.zon` entry. Both are lazy: an image without Thread fetches neither.

### 3. Thread 1.4 from the start

Every build reports Thread 1.4, the version OpenThread implements. A node that reports 1.2 or later
invites IEEE 802.15.4-2015 frames: its CSL children, and neighbours probing link metrics, send them
(`message_framer.cpp:PrepareMacHeaders`, gated by `mle.cpp:IsCslSupported` on the parent's version).

So a chip ships Thread only once its driver has enhanced ACK with security, timed transmit and
receive, and `receive_after_transmit`, which leaves the receiver on after a transmission with no call
from the node ("After a transmit"). `Node.init` refuses a radio without them. The nRF52840, ESP32-C6 and
ESP32-H2 drivers have them when built with `ieee802154_enhanced`. That driver work has its own design,
[ieee802154-enhanced.md](ieee802154-enhanced.md), and [esp-openthread.md](esp-openthread.md) for the
ESP chips. The consumer trace in the first says how each 1.4 platform call maps to the radio; the
tables below say when. Reporting 1.1 would let a node ship without them, but also without CSL and
link metrics.

**Without timed operations.** Only CSL uses timed transmit and receive (`sub_mac_csl_receiver.cpp`,
`csl_tx_scheduler.cpp`). A radio shared with another protocol may be unable to promise them, as on the
ESP32-C6 with Bluetooth LE or Wi-Fi ([esp-openthread.md](esp-openthread.md#12-coexistence-on-the-c6)).
For such a radio the build option `csl` turns off both the CSL transmitter and the CSL receiver.
`Node.init` then does not ask for the timed operations, and `otPlatRadioGetCaps` does not report them.
Everything else stays required, and the node still reports 1.4. Its parent responses omit the CSL
accuracy, and it ignores the CSL elements in a child's frames, so a child that listens only on a CSL
schedule needs another parent. Children that poll are served as before. The option is on by default, so
that a radio without timed operations is refused unless the image has given CSL up. The RCP has no such
option: its host holds the CSL schedule.

### 4. One context, no RTOS

Every `ot*` call, and every `otPlat*` call back, runs in one foreground context. The radio's
`notify` hook sets a flag and nothing else. An RTOS application gives the node one task.

### 5. Hardware crypto where the chip has it

Mbed TLS is the fallback for every operation. Two routes put hardware under it. OpenThread declares
its crypto functions weak, so the module replaces the four AES ones as a set, over a block cipher
the application passes in. Mbed TLS's own replacement hooks (`MBEDTLS_*_ALT`) cover what OpenThread
gives no useful hook for: EC-JPAKE's curve arithmetic, and SHA-256 inside HMAC and DTLS.

| Operation | Use | nRF52840 | ESP32-H2, C6 |
| --- | --- | --- | --- |
| AES-128 block | MAC and MLE security on every frame | ECB (`hal.ecb`; `mpsl_ecb` with BLE) | `hal.aes` |
| SHA-256 | key derivation | Mbed TLS | `hal.sha`, extended from one-shot to streaming |
| P-256 multiply | joining (EC-JPAKE), SRP keys | Mbed TLS | `hal.ecc` |

On nRF52840 the CryptoCell would also do SHA-256 and P-256, but its only driver is Nordic's closed
library (Nordic 5-Clause, the licence of the SoftDevice Controller this port already links). Both
operations are rare in Thread, so the CryptoCell is an [open question](#open-questions).

## Code map

Files in `modules/openthread/`:

- `build.zig`: the role option; compiles the C++ core and Mbed TLS.
- `src/radio.zig:Adapter`: `otPlatRadio*` over `IEEE802154_Radio`. Shared with the RCP.
- `src/alarm.zig`: millisecond and microsecond alarms over `ClockDevice`. Shared with the RCP.
- `src/settings.zig`: `otPlatSettings*` over a key-value store.
- `src/crypto.zig`, `src/platform.zig`: crypto hooks; entropy, logging, reset.
- `src/cli.zig`, `src/cli.cpp`: OpenThread's command line, behind the `cli` build option.
  `examples/nordic/nrf5x/src/openthread_cli.zig` and `examples/espressif/esp/src/openthread_cli.zig`
  are nodes that use it, over the serial side in `examples/shared/openthread_console.zig`.
- `src/shim.cpp`: the calls into OpenThread's core that its C API lacks ("Stored before spent").
- `src/root.zig:Node`: lifecycle, `process`, and the translated OpenThread C API as `c`.
- `include/openthread-core-microzig-config.h`: every OpenThread option we set.

`modules/foundation-libc` gains C++-safe headers, `snprintf`, `vsnprintf` and the few string
functions OpenThread and Mbed TLS call.

```zig
var node: openthread.Node(.{ .Settings = MyStore }) = undefined;
try node.init(.{
    .radio = radio, .clock = clock, .flash = flash,
    .entropy = fill_random, .eui64 = eui64, .aes = encrypt_block, .fatal = reset,
});
// openthread.c.otDatasetSetActiveTlvs(node.instance, ...), otIp6SetEnabled, otThreadSetEnabled
while (true) node.process(); // or sleep until `wake` or `next_deadline`
```

## Invariants

- **Opt-in.** An image that does not import the module gains no code, symbol, vector or fetch.
  `scripts/image_compare.sh` shows non-Thread images unchanged.
- **Singleton.** The C functions have no context argument in places, so one `Node` is routed through
  an `owner` pointer set by `init`. A second `init` returns `Busy`. The node is stationary. Host tests
  build OpenThread with multiple instances and look the node up by `otInstance` in that one place.
- **Callbacks only from `process`.** An `otPlat*` call never calls back into OpenThread. It records
  what was asked and may start hardware. `process` polls events and makes the callbacks.
- **Commit before callback.** The adapter moves to its next phase before it calls OpenThread, which
  may call straight back in.
- **One terminal.** Each accepted transmit or scan gets exactly one `TxDone` or `EnergyScanDone`. A
  refused one gets none.
- **Own the bytes.** The adapter copies each received frame before the callback: OpenThread decrypts
  in place and wants the FCS appended, and the interface's slice dies at the next `poll`. Transmit
  storage is the adapter's and stays valid through `TxDone`.
- **Shadow settings.** The adapter keeps every radio setting OpenThread last requested, so it can
  replay them after a fault. A setting the radio rejected is not kept.
- **Old or new.** A power cut leaves each setting at its old or new value (the
  [store's guarantee](kv-store.md)).
- **Stored before spent.** With `transmit_security` the radio picks frame counters, and OpenThread
  stores one only after hearing it was used. A cut in between would repeat it on every boot, and a
  weak battery that browns out on the first transmission would do so many times. Three rules close it,
  and in all of them a failed store is `fatal`:
  - **Restore.** `Node.init` calls `Mle::Store` after `otInstanceInit`, before any traffic. It stores the
    restored counter plus OpenThread's margin of 1000, past the radio's first, which is the restored
    counter plus `unreported_counters` (256). It stores nothing on a node that never attached, which has
    a new random address.
  - **Key change.** An ACK can use a new key before OpenThread has stored its sequence, and OpenThread
    resets the counter before it passes the key. So after `init`, `SetMacFrameCounter` never reaches the
    radio: it starts a hold, and `SetMacKey` adds the keys to it and sets `wake`. `process`, once its
    callbacks have returned, stores (`Mle::Store`), then gives the radio keys and counter together. Until
    then the radio keeps the old keys and their counters, `SetMacFrameCounterIfLarger` raises the held
    counter, and a transmit is staged. Storing inside `SetMacKey` would be too early: OpenThread saves a
    new network key only after that call, so a cut would leave the old key with restarted counters.
    The radio can report an old key's counter after that, and a new network key can have the same key
    index, so OpenThread would count it as the new key's. `process` therefore raises the radio to
    OpenThread's counter after each report.
  - **No wrap.** `Mle::Store` adds the margin in 32 bits, so near the end it would store a small counter
    under the same key. Every reservation, at boot or later, reaches `otPlatSettingsSet` as `NetworkInfo`,
    so that call checks both its MAC and its MLE counter. One below the margin has wrapped, since even a
    reset counter is stored as the margin: nothing is written, and it is `fatal`. The margin is therefore
    fixed at build, and an application must not call `otThreadSetStoreFrameCounterAhead`.
- **Entropy is cryptographic.** `otPlatEntropyGet` uses the chip's hardware RNG and calls `fatal`
  when it fails, since OpenThread ignores that error in places. It never falls back to a PRNG: network
  keys come from it.

## Design tables

### 1. Phases

`Adapter` is the state machine. The radio driver below it has its own
([nRF](ieee802154.md#1-phases), [ESP](esp-ieee802154.md#1-phases)).

| Phase | Radio doing | Entered by | Left by | `otPlatRadioGetState` |
| --- | --- | --- | --- | --- |
| `disabled` | off | `init`, `Disable` | `Enable` | Disabled |
| `sleep` | off, or finishing a frame and its ACK or a poll's response window | `Enable`, `Sleep`, a scan terminal if that was the phase before | `Receive`, `Transmit`, `EnergyScan`, `Disable` | Sleep |
| `receive` | listening, or about to (Busy) | `Receive`, every transmit terminal, a scan terminal if that was the phase before | `Sleep`, `Transmit`, `EnergyScan` | Receive |
| `tx_staged` | finishing an ACK, or any idle state while keys are held | `Transmit` the radio answered Busy, or while keys are held | radio accepts; staging deadline | Transmit |
| `tx` | sending or waiting for the ACK | radio accepts | `tx_done` | Transmit |
| `scan_staged` | finishing an ACK | `EnergyScan` the radio answered Busy | radio accepts; staging deadline | Receive, or Sleep if entered from it |
| `scan` | measuring | radio accepts | scan terminal | as `scan_staged` |

**Sleep and receive.** The adapter does not pass on RX-on-when-idle: with it, OpenThread stops calling
`Sleep`, yet still calls `Receive` to wait for polled data, and the interface would listen until some
frame came. Without it OpenThread bounds every listen itself. `Receive` is `receive(channel)` then
`set_rx_on_when_idle(true)`. `Sleep` is `set_rx_on_when_idle(false)`, which lets a frame in progress
and its ACK finish, as `otPlatRadioSleep` requires. The interface's own `sleep` would cut them off.
A response window the radio opened for a poll may outlast `Sleep` by up to its 100 ms, and a frame it
hears is delivered. `Enable` applies `Sleep` too, since a radio's idle policy starts true.

**After a transmit.** A transmit ends in `receive`, as `radio.h` draws it, even when it began from
`sleep`: after a beacon request OpenThread listens for beacons without another call. The radio itself
makes that change. Every request sets `receive_after` (step 1's interface), so the interrupt that ends
the transmission starts RX on the frame's channel, unless no RX could start then
([ieee802154-enhanced.md](ieee802154-enhanced.md#invariants), "No deaf gap"), and a beacon that arrives before `process` runs is
queued behind `tx_done`. Doing it from `process` would lose that beacon. For any frame but a beacon
request, OpenThread calls `Sleep` or `Receive`, or starts its next operation, inside `TxDone`. So the
adapter ignores `mRxChannelAfterTxDone`, as `radio.h` allows. The cost is that after a frame sent off
the PAN channel, the radio misses PAN traffic until `process` runs.

`Transmit` drops an `unapplied` receive or sleep: applied later, it would override `receive_after`.
A transmission the radio never took, or cancelled, has no such interrupt, so its terminal marks the
receive `unapplied`.

All transitions are foreground. Staging exists because the interface returns Busy for as long as an
immediate ACK is on air or a result is unread, while OpenThread treats a refused transmit as a
platform error.

### 2. Ownership

| Field | Written by | Read by | Guard |
| --- | --- | --- | --- |
| `wake` | ISR (`notify`), foreground | foreground | atomic; cleared before the drain it triggers |
| `phase`, `resume` (the phase to return to after a scan) | foreground | foreground | none |
| `rx_channel`, `unapplied` (a Receive or Sleep the radio has not taken yet) | `Receive`, `Sleep`, every transmit terminal, recovery; `unapplied` cleared by `Transmit` and pump | pump | none |
| `tx_frame`, `tx_psdu` | OpenThread before `Transmit`, adapter from then to `TxDone` | adapter, radio (copies at acceptance) | phase |
| `rx_psdu`, `ack_psdu` | drain | OpenThread, during the callback | valid for that callback |
| `shadow` (addresses, PAN, promiscuous, powers, thresholds, source match) | setters | fault recovery | none |
| held keys and their counter | `SetMacFrameCounter`, `SetMacKey`, `SetMacFrameCounterIfLarger` while held; cleared by `process` | `process`, pump | none |
| alarm deadlines | `otPlatAlarm*` | `process` | none |
| `draining` | `process` | pump | none |
| `first_counter` (the next key's first counter) | `SetMacFrameCounter`; `SetMacFrameCounterIfLarger` while held | `SetMacKey` | none |

`pump` is the one function that starts radio work: a staged transmit or scan, or an `unapplied`
receive or sleep. An `otPlat*` call runs it before returning unless `draining`; then `process` runs
it after the drain and after installing held keys. It never re-issues a receive the radio already took,
and starts no transmit while keys are held.

An accepted transmit the radio then refuses for a reason other than Busy ends as `TxDone(ABORT)`
from `process`, as OpenThread asserts that `Transmit` succeeds from a legal state.

**The radio refuses for a reason other than Busy.** It faulted and `process` has not yet recovered
it. OpenThread asserts on most errors, so the call succeeds: `Receive` and `Sleep` stay `unapplied`, a
setter other than power or CCA threshold is kept in `shadow`, `EnergyScan` ends as `EnergyScanDone(RSSI_INVALID)` from `process`.
`Enable` goes to `fatal`.

### 3. Events × phases

| Event | `disabled` | `sleep`, `receive` | `tx_staged`, `scan_staged` | `tx` | `scan` |
| --- | --- | --- | --- | --- | --- |
| `rx` | drop | `ReceiveDone` | `ReceiveDone`, then pump | `ReceiveDone` (frame heard during backoff) | `ReceiveDone` |
| `rx_error` `overrun`, `aborted`, `fcs` | drop | `ReceiveDone(null)` with NO_BUFS, ABORT, FCS | same | same | same |
| `tx_started` | drop | impossible | impossible | set the frame's timestamp, `TxStarted` | impossible |
| `tx_done` | drop (`Disable` refuses in `tx`) | impossible | impossible | to `receive` on the frame's channel, `unapplied` only after `aborted`, then `TxDone` | impossible |
| `energy_scan_done`, `energy_scan_failed` | drop | impossible | impossible | impossible | to `resume`, then `EnergyScanDone` (peak, or RSSI_INVALID) |
| `cca_done` | never requested | | | | |
| `fault` | note; `Enable` decides | recover | recover, then pump | drain its `tx_done` first, then recover | drain its terminal first, then recover |
| staging deadline | n/a | n/a | to `receive` on the frame's channel, `unapplied`, then `TxDone(CHANNEL_ACCESS_FAILURE)`, or `TxDone(ABORT)` if timed; or to `resume`, then `EnergyScanDone(RSSI_INVALID)` | n/a | n/a |

"Impossible" is a logged assertion in a safe build and a drop otherwise.

`tx_done` maps `sent` and `acked` to NONE, `no_ack` to NO_ACK, `channel_access_failure` to
CHANNEL_ACCESS_FAILURE, `aborted`, `failed` and `missed` to ABORT. A null timestamp becomes zero,
never the previous frame's. A `sent_header` is copied over the frame's own header, and
`mIsHeaderUpdated` set, before the callback.

An `rx` with `ack_security` is marked `mAckedWithSecEnhAck` with that counter even if `ack_sent` is
false, because a withheld ACK has spent it and OpenThread takes the counter from nowhere else. A sleepy
child then also counts that frame as a sync with its parent. The next one corrects it, as after an ACK
the parent missed.

A timed frame waiting for its launch is in `tx`, and the radio still receives.

`Disable` polls to null, drops results and counts faults, and `Enable` does so again first, so no result
crosses into the next enabled lifetime.

**Recover.** The radio reports a fault ahead of its queue and is already disabled. Poll to null,
delivering every saved result. Replay `shadow` with the radio disabled, `enable`, mark the
phase's receive or sleep `unapplied`, then pump. OpenThread sees at most an aborted operation. If `enable` fails, the hardware cannot
be trusted: call the application's `fatal` hook, which does not return. Faults are counted by
reason, for the tests and the examples to read.

### 4. Entry points × phases

| Call | `disabled` | `sleep` | `receive` | `tx_staged`, `tx` | `scan_staged`, `scan` |
| --- | --- | --- | --- | --- | --- |
| `Enable` | run | NONE | NONE | NONE | NONE |
| `Disable` | NONE | run | INVALID_STATE | INVALID_STATE | INVALID_STATE |
| `Sleep` | INVALID_STATE | NONE | run | BUSY | BUSY |
| `Receive` | INVALID_STATE | run | run (retune) | INVALID_STATE | INVALID_STATE |
| `Transmit` | INVALID_STATE | run (sleep-to-TX) | run | INVALID_STATE | INVALID_STATE |
| `EnergyScan` | INVALID_STATE | run | run | BUSY | BUSY |
| `ReceiveAt` | INVALID_STATE | run | run | run | run |
| `SetMacKey`, frame counters, CSL and probing | run | run | run | run | run |
| `GetRssi` | RSSI_INVALID | RSSI_INVALID | sample, retrying for up to 1 ms; RSSI_INVALID on failure | RSSI_INVALID | RSSI_INVALID |
| address, PAN and source-match setters | shadow | shadow, apply | shadow, apply | shadow, apply | shadow, apply |
| power and CCA threshold setters | apply, shadow if accepted | same | same | same | same |
| getters | run | run | run | run | run |
| `Node.process` | run; drops results | run | run | run | run |
| `Node.deinit` | run | `Busy` | `Busy` | `Busy` | `Busy` |

`GetRssi` first applies an `unapplied` receive, even while `draining`: received bytes are already copied,
so a retune there is safe. It retries because OpenThread's zero-duration scan retunes and samples at once, before the
receiver has settled.

`Node.process` from inside an OpenThread callback is a programming error and panics.

`EnergyScan` takes milliseconds as u16; the interface takes microseconds as u32. A radio without
the capability reports none, and OpenThread samples `GetRssi` itself.

`ReceiveAt` passes straight to the radio, which ranks its window below every other operation, so it
has no phase here and `GetState` stays Sleep through it. `InvalidArgument` is INVALID_ARGS, any other
refusal FAILED: OpenThread logs it and
schedules the next window. A fault cancels windows, and the adapter does not replay them, since they
would be in the past.

Keys, counters, CSL and probing survive a fault in the radio, so they are not in `shadow`. The
alternate short address is. Those calls work in every state, so an error other than the probing
table's `NoSpace` (NO_BUFS) and `NotFound` (NOT_FOUND) is a defect: installing
keys calls `fatal`, the others return FAILED.

Only the radio knows which powers and CCA thresholds it has, so those setters reach it in every state,
disabled included. `InvalidArgument` is INVALID_ARGS, `Unsupported` NOT_IMPLEMENTED, and any other
refusal, such as a fault, FAILED.

A frame's `OT_RADIO_POWER_INVALID` means the configured power.

A 32-bit radio time `t` is the 64-bit time nearest to `now_us` whose low half is `t`.

`init` requires a radio with ACK timeout, CSMA backoff, sleep-to-TX, RX-on-when-idle and
source match, enhanced ACK, receive-after-transmit, transmit security, and timed transmit and receive,
and every optional call those and Thread need, so that a missing one, such as `clock_accuracy`, is not
found only when a sleepy child starts CSL. The adapter reports
the first three to OpenThread with the last three and per-frame power, and energy scan and the
alternate short address if present. It never asks the radio to retry: OpenThread retries more often,
after random waits that grow, and on a busy channel as well as a missing ACK. FEM, coexistence, region and calibrated power always return
NOT_IMPLEMENTED. Diagnostics are compiled out. The supported and preferred channel masks are 11 to 26 unless the application narrows them.

Source-match `NoSpace` is NO_BUFS and `NotFound` is NO_ADDRESS. OpenThread answers NO_BUFS by marking
every poll pending, and so does a replay that runs out of space.

### 5. Timing budget

| Quantity | Value | Source | Used in |
| --- | --- | --- | --- |
| Sleepy child waits for its data after polling | 100 ms | `OPENTHREAD_CONFIG_MAC_DATA_POLL_TIMEOUT` | longest gap between `process` calls on a parent, erases included |
| nRF52840 page erase, interrupts masked | 85 ms max | PS v1.11, NVMC electrical specification | a `Set` can erase several times (the store compacts up to `sector_count - 1` sectors), so a parent on internal flash can miss a poll. Where the board has QSPI flash, settings go there: its erase does not stop the CPU. The radio driver itself rides out the erase without a fault |
| EC-JPAKE on nRF52840 | seconds in one `process` call | measured | nothing else runs while a joiner or a commissioner computes it, so a commissioner's sleepy children miss polls and retry. The main stack stays under 8 KiB |
| Staging deadline | 10 ms | design choice: an immediate ACK is the only wait it covers, and lasts under a millisecond. It starts after held keys are installed; past it the frame fails and the layer above retries. `next_deadline` includes it, so a sleeping application wakes | `tx_staged`, `scan_staged` |
| Frame counter writes | one per 1000 frames | `OPENTHREAD_CONFIG_STORE_FRAME_COUNTER_AHEAD` | flash wear, erase rate |
| Millisecond and microsecond clocks | u32, wrapping | `alarm-milli.h`, `alarm-micro.h` | `StartAt` places `t0` within half the u32 range of now and stores an absolute 64-bit deadline; an alarm fires once now reaches it, however late it is serviced |
| Radio time | `IEEE802154_Radio.now_us` | [ieee802154.md](ieee802154.md) | `otPlatRadioGetNow`, frame timestamps |

Turnaround (ACKs, frame pending) belongs to the radio driver and has no row here.

### 6. Settings

OpenThread keys are 16-bit. Most hold one value, but child entries hold several under one key,
addressed by a position that may change after any write. Store keys are `{ key: u16, slot: u16 }`:

| Call | Store operation |
| --- | --- |
| `Get(key, i)` | fetch the `i`-th occupied slot |
| `Set(key)` | store slot 0 |
| `Add(key)` | store the lowest free slot; NO_BUFS when no slot or space is free |
| `Delete(key, i)` | remove the `i`-th occupied slot |
| `Delete(key, -1)` | remove every slot |
| `Wipe` | `format`, so old network keys are erased |

Each call but the last two is one store operation, so it is atomic, and nothing moves between slots.
A cut during `Delete(key, -1)` leaves some entries, which OpenThread re-reads as children to check
on. Each value carries a leading format byte, since the store refuses an empty value and OpenThread
does not; `max_value_len` is the largest dataset plus that byte. Occupied slots are cached in RAM, as
a store fetch scans flash. A store error calls `fatal`, in every build and from every call. The one exception is a
full store in `Add`, which returns NO_BUFS: OpenThread handles losing a child entry. `Node`
disables the radio before every `fatal`, because the radio's interrupt would go on sending ACKs. The store must be
sized for every single-value key plus the most children, so that `Add` never takes a `Set`'s space.

No other error may reach OpenThread. It checks the frame counters' `Set` only with an assertion, so in
a build without them it would go on to spend counters that flash never reserved, and a reboot would
repeat them under the same key. A NOT_FOUND from a failed `Get` would restart the counters outright.
`fatal` is passed the cause: store, radio or counters exhausted. If a store failure is permanent, or the
counters are exhausted, every boot ends there until the application formats the store. That erases the network key with the counters, so it is safe,
and whether to rejoin is the application's choice.

`Wipe` erases every sector and may exceed the budget above. OpenThread calls it only for a factory
reset.

### 7. Platform rules

| Source | Rule | Host test |
| --- | --- | --- |
| `radio.h` `otPlatRadioDisable` | only from Sleep; no callback afterwards | disable with a result queued |
| `radio.h` `otPlatRadioSleep` | a frame in progress and its ACK finish | sleep during a reception |
| `radio.h` `otPlatRadioTransmit` | a receiving radio is a busy channel, not an error | transmit answered Busy |
| `radio.h` `otPlatRadioGetRssi` | invalid outside Receive | each phase; consecutive channel hops |
| `radio.h` data poll | radio off again when polled data never comes | poll, pending ACK, silence |
| `radio.h` state diagram | Transmit ends in Receive | a beacon that arrives before `process` drains `tx_done` is delivered, scanning from sleep and from another channel; the radio is off after `Enable` |
| `radio.h` `mIsHeaderUpdated` | a retry the stack resubmits goes out as `keep_counter`, and the header sent comes back even then | a secured frame that gets no ACK, sent again; the radio spends a fresh counter |
| `radio.h` `mTxDelay`; Thread 1.4 §3.2.6.3.4 (quoted in `csl_tx_scheduler.cpp`) | never launched early; launched late by at most the radio's `tx_at_lateness_us`, with the SFD's error in its uncertainty. A nonzero bound departs from the SHALL that the CSL transmitter start the preamble at T_pa; the reported CSL uncertainty includes the bound as a conservative choice, for receivers whose after margin is tuned down or that are not OpenThread, since an OpenThread child's default `kMinReceiveOnAfter` already covers a late launch ([ieee802154-enhanced.md](ieee802154-enhanced.md) decision 6, with its costs); a missed time ends as ABORT | launch in the past, launch across the 32-bit wrap; uncertainty with a nonzero bound, rounded up and saturated; `init` without the slot; a parent whose radio launches late by its declared bound still reaches its CSL child |
| `radio.h` `otPlatRadioGetBusLatency` | the radio's `tx_at_lead_us`, zero without the slot, so that the CSL transmitter hands its frames over in time ([ieee802154-enhanced.md](ieee802154-enhanced.md) decision 7) | the value with and without the slot; a parent whose radio misses every frame handed over later than its lead still reaches its CSL child |
| `radio.h` `otPlatRadioReceiveAt` | Sleep keeps a window, Disable cancels it | the radio calls each makes |
| "Stored before spent" | no counter used twice under one key | power cut after the first secured frame of each of several boots, after the first under a rotated key, and at every write of a network-key change; a secured ACK between `SetMacFrameCounter(0)` and `SetMacKey`, and between `SetMacKey` and `process`, takes the old key's next counter; a withheld ACK's counter is never used again |
| "No wrap" | a wrapped reservation is never stored | the MAC counter, then the MLE counter, at the last value whose reservation fits and one past it, restored at boot and reached at run time: past it `fatal` runs, flash is unchanged, no frame leaves, and the next boot ends the same way |
| Settings errors | no frame leaves after a failed write | fail the counter reservation, assertions on and off: `fatal` runs, and after a reboot no counter repeats |
| `settings.h` | `Set` and `Add` never share a key; order is free | random calls against a model |

### 8. Consumer trace

| Consumer | Uses | Needs from this design |
| --- | --- | --- |
| FTD or MTD application | `Node`, `c` | everything above |
| RCP, #51 ([openthread-rcp.md](openthread-rcp.md)) | `radio.zig`, `alarm.zig`, entropy, reset | no settings, no Mbed TLS DTLS; OpenThread's radio-only sources; a byte stream for Spinel over HDLC |
| Zigbee, #53 | none | shares only `IEEE802154_Radio`, and cannot share a radio with a running node |

The [radio interface trace](ieee802154.md#openthread) lists every `otPlatRadio*` function against the
interface, and the [enhanced trace](ieee802154-enhanced.md#7-consumer-trace) those Thread 1.4 adds.

## Test plan

| Level | What runs | What it proves |
| --- | --- | --- |
| Host unit | `Adapter` over a scripted radio: every cell of tables 3 and 4, re-entrant callbacks, every entry point between a fault and its recovery | the tables |
| Host unit | `settings.zig` over the store's flash model, cut at every write | table 6, old or new |
| Host network | several OpenThread instances over an in-memory radio and virtual time: form, join by dataset and by joiner, ping, sleepy child, CSL child, link-metrics probes, key rotation, leader loss, reboot | the platform layer against the real stack, in CI |
| Build | FTD and MTD for nRF52840 and H2; `image_compare.sh` on everything else | size, opt-in |
| Hardware | nRF52840 as the device under test, ESP-IDF's `ot_cli` on an ESP32-H2 or C6 as the reference | the list below |

The hardware run, each item in both directions where it has two:

1. nRF finds the reference by active scan while its application calls `process` late, then joins a network the reference formed, by dataset, then by joiner passphrase.
2. The reference joins a network the nRF formed and leads.
3. Pings across, small and fragmented, with loss counted against a reference-to-reference control
   taken in the same sitting.
4. The nRF is parent of a sleepy reference child: downlink by poll, and the child survives its
   parent's settings erase.
5. The nRF is a sleepy child of the reference.
6. Reboot and power cut: the node rejoins with its stored dataset and counters.
7. A three-node line in which the nRF routes between two nodes that cannot hear each other (MAC
   filters on both ends).
8. The nRF is the CSL parent of a reference child, then its CSL child, and answers link-metrics probes.
9. A long soak with traffic and zero radio faults.

Then the same list with the H2 as the device under test and the nRF as its peer. A passive sniffer
confirms what was on air when a result is in doubt.

## Implementation steps

Each is one PR that stands on its own.

1. **Thread 1.4 radio.** Its own design first: the `enhanced_ack`, `transmit_security`,
   `transmit_timing` and `receive_timing` contracts of `IEEE802154_Radio`, and the rows they add to
   this doc's tables (timed receive, CSL, link metrics). Then the nRF52840 driver.
2. **Package.** Module, build, libc additions, adapter, settings, host tests with the in-memory
   network. It needs step 1's design, not its driver, so the two can overlap.
3. **nRF52840.** The EUI-64, an `ot_cli`-style example, the hardware run. Meets #50's
   acceptance list.
4. **ESP32-H2** (and C6 from the same source): the radio contracts of step 1, AES, SHA-256 and P-256
   hardware, example, hardware run.
5. **Low-power sleepy end device.** A deadline wake in `hal.time`, so the CPU sleeps between polls.
   Until then a sleepy child turns its radio off but not its CPU.

## Prior art

Versions read: OpenThread v2026.12.0, ESP-IDF v6.1.1, Zephyr main, nrfxlib v3.4.2.

- **OpenThread `examples/platforms/simulation`**: the reference platform. The in-memory host network
  follows its radio.
- **Zephyr `modules/openthread/platform`** (Apache-2.0), which nRF Connect also uses: the split into
  radio, alarm, settings and crypto files is the same here. It marks pending events from the driver
  and handles them in `platformRadioProcess`, as we do with `notify` and `process`. It sends from a
  work queue because its radio call blocks; ours does not. It keeps multi-value settings under
  random sub-keys, which our slots replace.
- **ESP-IDF `components/openthread/src/port`** (Apache-2.0): OpenThread on one task with a lock for
  other tasks. We have one context and no lock. It routes IPv6 to lwIP, which would cost flash and
  gains a node nothing without a second interface.
- **nRF Connect `nrf_802154`** (BSD-3-Clause): secured enhanced ACKs on nRF52840 through the ECB
  block inside the turnaround, so step 1 is feasible. It is the reference for that design.
- **`esp-rs/openthread`** (Apache-2.0 or MIT): the closest relative. A language binding with a radio
  trait and a settings trait over several vendors' chips. It wraps OpenThread too.
- **In this tree**: the [lwIP module](network.md) for a C dependency with a config header;
  [nRF BLE](nrf-ble.md) for context-free C callbacks routed to one owner, and for lazy dependencies.

## Shared patterns

- [IEEE 802.15.4 radio interface](ieee802154.md): the events, Busy and fault contract.
- [Key-value flash store](kv-store.md): settings.
- [Interrupt handling](interrupts.md): the ISR-to-foreground wake.

## Open questions

- `hal.nvmc` erase is refused in a BLE image, so a BLE and Thread image needs QSPI settings until it
  is not.
- Use the CryptoCell library on nRF52840 for SHA-256 and P-256? It would shorten the EC-JPAKE gap in
  table 5.
- Mbed TLS 3.6 LTS ends in 2027. Follow OpenThread when it moves.
