# EFR32MG24 Bluetooth LE controller

Covers: port/silabs/efr32/src/hal/radio/

Status: implemented. The self-test runs on a XIAO MG24 with an ESP32-H2 as its peer.

Sources: "LL" is the public headers and the Zlib sources of the Bluetooth controller in Simplicity SDK 2026.12.0,
`bluetooth_le_controller/`, cited by file or symbol. "RAIL" is `sl_rail.h` of the same SDK. "Core" is the Bluetooth Core
Specification v6.2, "RM" the EFR32xG24 reference manual Rev 1.1, "DS" the EFR32MG24 data sheet Rev 1.2.

## Purpose

Bluetooth LE on the EFR32MG24 for the shared [host](ble-host.md): `HCI_Transport` over Silicon Labs' link layer, and the
[`SMP_Crypto`](efr32mg24-crypto.md) of the Secure Engine for pairing. It configures advertising, scanning and one
connection in either role. Neither the host nor the two interfaces change.

It leaves out what the host cannot use: extended and periodic advertising, controller privacy, isochronous channels,
direction finding and channel sounding. The CPU stays in EM0 or EM1. The controller and the
[IEEE 802.15.4 driver](efr32-ieee802154.md) in one image are a compile error; using both at once gets its own design.
Licence, download and linking of the closed libraries are in [efr32-radio.md](efr32-radio.md).

## Code map

| File in `port/silabs/efr32/` | Holds |
| --- | --- |
| `src/hal.zig` | options, resource checks and SW0 ownership |
| `src/hal/radio/ble.zig` | controller startup, transport and security interfaces, interrupt handlers and library callbacks |
| `src/hal/radio/ble_state.zig` | phases, fault handling, pending events, H4 framing and the packet slot |
| `src/hal/radio/ble_calls.zig` | the call table between state machine and library, port-free, so that host tests can put a fake controller behind it |
| `src/hal/radio/ble_memory.zig` | the library's heap and block pools |
| `src/hal/radio/ble_random.zig` | the random numbers that the library asks for |
| `src/hal/radio/ble_crypto.zig` | Series 2 key descriptors, CCM status and block callbacks |
| `src/hal/radioaes.zig` | `ccm_ble`, one packet in one operation of the engine |
| `src/hal/radio/platform.zig` | RAIL vectors, priority and interrupt control, factory address |
| `src/hal/radio/rail.zig` | antenna switch, power amplifier and assertion routing |
| `build.zig`, `tools/sdk_manifest.zon` | `RailOptions.bluetooth` fetches and links the Bluetooth set |

```zig
pub const microzig_options: microzig.Options = .{ .hal = .{
    .radio = .{},
    .bluetooth = .{},
    .claims = &.{ hal.se.resources(), hal.radioaes.resources() },
} };

var bluetooth_memory: hal.ble.Memory = .{}; // static

try hal.se.init();
try hal.ble.enable(&bluetooth_memory);
var host = Host.init(hal.ble.transport());
```

`HAL_Options.bluetooth` is null by default. Set, it needs `radio`, `time_base = .timer1` and claims on RADIOAES and the
Secure Engine; a compile error names what is missing. The radio's priority has to leave a lower one for SW0, so 15 is an
error too. The controller needs a crystal-derived TIMER1 clock. SW0 belongs to the controller. `buffer_memory` defaults
to 8192 bytes (`sl_btctrl_config.h`) and comes out of `heap_size`, 10240 bytes by default
([limits](#memory-under-load)). `max_power_dbm` defaults to 8 and accepts -20 to 10 dBm. The default is that of the
vendor's host (`SL_BT_CONFIG_MAX_TX_POWER` in `bluetooth_le_host/config/sl_bluetooth_config.h`). Without a maximum the
library transmits below 0 dBm, and more new connections fail for want of an answer. The controller has one connection,
one advertising set, three ACL credits and one accept list entry. The [packet memory test](#memory-under-load) targets
these counts. Above 10 dBm the library needs adaptive hopping (`sl_btctrl_init_highpower`, `sl_btctrl_init_afh`), which
this design leaves out.

## Decisions

### 1. The link layer runs in its own interrupt

The library does its work in two places: in RAIL's callbacks, and in `sl_btctrl_process_events`, which has to run soon
after `sl_btctrl_raise_events`. A connection event can depend on it, so it cannot wait for the application's loop, which
a P-256 job or a print holds for milliseconds.

`process_events` therefore runs in an interrupt of its own, one priority below the radio. The library requires that
order (`sl_btctrl_init.c`). The vendor's version without an RTOS uses PendSV. This one uses the software line SW0,
because PendSV belongs to a scheduler, and an image may have one. `raise_events` sets the bits and then pends the line;
the handler takes all bits at once and then processes them. A bit that is raised while the handler runs pends the line
again, so none is lost.

Everything at a lower priority, and the foreground, waits for this interrupt. A run can take more than a millisecond
([timing](#5-timing-budget)).

### 2. One packet, no queue

The library hands over one HCI packet at a time and keeps it unchanged until `sl_btctrl_hci_transmit_complete`. Until
then it holds back the next one, in its own packet memory. So the driver keeps only a pointer and a length. `receive`
copies the packet into its result, clears the slot, and completes it, in that order: the next packet can arrive inside
the completion call.

A slow application costs no event as long as the [packet memory](#memory-under-load) lasts: the library stores them, and
drops only advertising reports, beyond a configured number (`sl_btctrl_configure_max_queued_adv_reports`). A second
queue here would add a copy and a place to overflow.

### 3. Encryption uses the engine's own CCM mode

A packet has to be encrypted or decrypted within the time that the link layer has for it, and the shared `ccm.zig` needs
two blocks for each 16 octets, about 6 µs each. RADIOAES computes a whole CCM in one operation, and the vendor's driver
uses it for Bluetooth (`sli_protocol_crypto_radioaes.c`). `radioaes.ccm_ble` does the same under the rules of the
[block driver](efr32mg24-crypto.md#radioaes): one masked section, static buffers, a limit, and the phase `late` for an
operation that missed it.

- It copies up to 251 octets into and out of static memory. The engine never gets an address of the caller, so a late
  operation cannot write into a buffer that the library uses again.
- The limit grows with the length. The limit of a full packet is below the time between two packets of a connection
  event ([timing](efr32mg24-crypto.md#timing-budget)).
- Decryption gives data back only if the MIC is right. Else the buffer is wiped, and the library gets
  `SL_STATUS_INVALID_SIGNATURE` and ends the link (Core Vol 6 Part B §5.1.3.1).
- An engine failure costs the link, not the controller. On receive it is reported like a wrong MIC. On transmit, data
  and MIC are wiped before the library gets the error, so whatever it then sends holds no plaintext, and the peer ends
  the link for its MIC. `ble.crypto_failures()` counts both, so that they can be told from an attack.

The Series 2 callbacks take the plaintext key by pointer (`sli_crypto_s2.h`). The controller uses
AES-128 encryption for ECB and the keystream in CTR. CTR accepts in-place input and returns the
next big-endian counter if requested. Unsupported block modes return `SL_STATUS_NOT_SUPPORTED`.
A failed block clears the output. The engine failure counter excludes an ordinary MIC mismatch.

### 4. Random numbers come from a generator, not from the mailbox

The library asks for random numbers from contexts that the driver does not choose. The Secure Engine answers in the
foreground only, one command at a time, and may be busy with a P-256 job. So `enable` draws 32 octets from it: a key and
a counter. Each later request takes counter values in a masked section and encrypts them on RADIOAES. That works in
every context and takes one block for 16 octets. The 128-bit counter advances once per block, including a partial last
block. Each failed hardware block increments `ble.crypto_failures()` before the generator computes the block in software
because this caller cannot use an error.

The driver wipes the temporary seed, software key schedule and partial block. The generator keeps its
key for the life of the controller. The H4 staging buffer can hold a long-term key and is wiped on every exit from send.

Pairing does not use it. `SMP_Crypto.random` draws from the Secure Engine.

### 5. The library's memory is an array of the application

The library allocates its state and packet memory at its start, through `sl_malloc` and the `sl_memory_pool` functions.
They get a heap of fixed size, `ble.Memory`, which the application owns and gives to `enable`. It is apart from any heap
of the application's own: running out of memory there cannot stop the link, and the size is known at link time. The C
functions have no context argument, so the HAL keeps one pointer to it. The library allocates only while it starts, but
the heap can take memory back and works from interrupts, because the interface allows both. `ble.memory_used()` reports
the highest use, including allocation headers. `ble.live_bytes()` reports current use under the same mask.

### 6. A Zig start sequence

`sl_btctrl_init.c` chooses features with macros of the vendor's project generator. The driver makes the same public
calls in the same order from Zig, from one options struct. An SDK update compares the vendor's file with the last one.

The RCP path configures three LE buffers before `init_mem`. It uses the scheduler priorities of
`sl_btctrl_scheduler_priority_config.h`, a minimum event length of three 625 µs units and a minimum
power set by the radio. The maximum is passed in tenths of a dBm. The tasklet hook installs the
advertiser and connection tasklets (`sl_btctrl_init_tasklets.c`). The controller reports completions
after four packets or three connection events and queues up to ten advertising reports
(`sl_btctrl_config.h`). The HCI upper layer and vendor commands precede the default, connection,
advertiser and PHY parsers.

The library also calls `sl_btctrl_init` itself, so that function is exported. Like the vendor's, it does nothing once
the controller is initialized. `enable` runs the whole sequence through it. In any phase but `starting` a call that
finds the controller not initialized is a fault.

`sl_btctrl_hci_reset` is a hook that the library calls while it handles the HCI Reset command. The vendor's version
resets the chip, for a controller on a chip of its own. The hook here does nothing, as in Zephyr's
`sl_btctrl_hci_reset_shim.c`. The library resets its own state and answers Command Complete.

### 7. The single-protocol RAIL library

Bluetooth alone links the same RAIL library as the 802.15.4 driver. The multiprotocol library adds a scheduler that
only an image with both radios needs.

### 8. What the library asks of the port

A linked image needs these functions beyond the ones of [RAIL](efr32-radio.md#linking-rail). The linker rejects any
other that an update of the SDK asks for, with one exception, the last row.

| Function | Answer |
| --- | --- |
| `sl_malloc`, `sl_calloc`, `sl_free`, `sl_memory_create_pool_advanced`, `sl_memory_delete_pool`, `sl_memory_pool_alloc`, `sl_memory_pool_free`, `sl_memory_pool_handle_get_size` | [decision 5](#5-the-librarys-memory-is-an-array-of-the-application) |
| `psa_crypto_init`, `psa_generate_random` | [decision 4](#4-random-numbers-come-from-a-generator-not-from-the-mailbox) |
| `sli_crypto_ccm_encrypt_and_tag_ble`, `sli_crypto_ccm_auth_decrypt_ble` | [decision 3](#3-encryption-uses-the-engines-own-ccm-mode) |
| `sli_crypto_aes_ecb_radio`, `sli_crypto_aes_ctr_radio` | blocks of `radioaes.zig` |
| `sl_btctrl_raise_events`, `sl_btctrl_init`, `sl_btctrl_init_tasklets`, `sl_btctrl_hci_reset` | decisions 1 and 6 |
| `sl_btctrl_reset_set_custom_reason`, `sl_btctrl_reset_get_custom_reason`, `sl_btctrl_reset_clear_custom_reason` | nothing, and zero: they carry a reason over a chip reset that does not happen here, as in Zephyr |
| `sli_bluetooth_common_default_config` | a constant with the size of the packet memory |
| `SYSTEM_GetUnique` | the EUI-64 in DEVINFO |
| `CMU_ClockFreqGet` | the rate of the clock that RAIL names, for its synchronization with the sleep clock. A clock that the HAL does not know is a fault |
| `hci_common_transport_transmit` | [decision 2](#2-one-packet-no-queue). The library has a weak version of its own, so a missing one is no link error: a compile-time reference in `ble.zig` and the first packet of the self-test cover it |

## Start sequence

`enable`, in the foreground:

| # | Step | On failure |
| --- | --- | --- |
| 1 | `off` → `starting`; otherwise `AlreadyEnabled` | nothing changed |
| 2 | 36 octets from `se.random`: 4 for `radioaes.init`, 32 for the generator | the error of `se` or `radioaes`, back to `off` |
| 3 | the heap of the application, antenna power and path from the board, as in the 802.15.4 driver | cannot fail |
| 4 | `sl_rail_util_pa_init`, priorities of radio lines and SW0, SW0 enabled | cannot fail |
| 5 | `sl_btctrl_init`: `init_config`, LE buffer count, `init_mem`, `init_ll`, scheduler priorities, advertiser, scanner, connections, PHY, `init_basic`, `config_adv`, reporting, HCI parsers. Check every status including `init_basic` and `config_adv` | `ControllerFailed`, `failed` |
| 6 | priorities of radio lines and SW0 again, because the library sets them in step 5; the priority of PendSV as it was before step 5. Also if step 5 fails, at whatever call | cannot fail |
| 7 | `starting` → `enabled` | if a fault came meanwhile: `ControllerFailed` |

The library gets the priorities that the HAL uses. It writes the link layer's to PendSV, which it expects to be its
interrupt. PendSV belongs to the application, so step 6 gives it back. During step 5 a context switch could preempt
handlers that it must not preempt. An application therefore calls `enable` before it starts a scheduler.

The sleep clock accuracy that the controller reports is 50 ppm, the limit for an active clock (Core Vol 6 Part B
§4.2.1): in EM1 the HFXO times the link. The linked controller needs no crystal tuning callbacks.

## Invariants

- **Opt-in.** Without `HAL_Options.bluetooth` an image has no Bluetooth download, symbol, vector or RAM, and does not
  change by a byte.
- **Priorities.** Radio lines at `radio.Options.priority`, SW0 one below. RAIL's atomic sections mask both.
- **One owner for each side of the slot.** The library's interrupt fills an empty slot. The foreground empties a full
  one.
- **The type octet stays in the port.** `HCI_Transport` packets have none; the driver adds and removes it.
- **`Success copied`.** `send_command` and `send_acl` return after the library has taken the packet into its own memory.
- **No plaintext after a failure.** Every path on which encryption fails wipes the buffer first.
- **One start for each boot.** There is no `disable`. The host's `initialize` sends an HCI reset, which gives a clean
  controller.

## Design tables

### 1. Phases

| Phase | Hardware and library | Entered by | Left by | Owner |
| --- | --- | --- | --- | --- |
| `off` | nothing started | reset | `enable` | foreground |
| `starting` | the library starts; its interrupts can run | `enable` step 1 | `enable`, or a fault | foreground; a fault wins |
| `enabled` | the link layer runs in RAIL's callbacks and SW0 | `enable` step 7 | a fault | any context that sees the fault |
| `failed` | radio lines and SW0 are disabled in the NVIC, and their handlers do nothing. No new call into the library | a fault, or `enable` step 5 | reset of the chip | none |

A fault is a RAIL assertion, a packet handed over while the slot is full, a start of the library by itself, or an
unknown return value. The first one is kept with its code for `ble.fault()`. The driver does not reset the chip, because
the application may have to save something. It resets the chip as soon as it has done that.

**The radio after a fault.** The driver does not call RAIL to stop the radio. After an assertion RAIL says nothing about
its state, and any other fault can come while a call into the library is under way, which could start the radio again
after a stop. So all faults end alike. RAIL enables its lines itself, also in a call that goes on after the fault, so
the phase guards the handlers too: in `failed` a radio handler or SW0 only disables its line again. Without them no new
connection event or advertisement is scheduled. What the radio has been given before can still run, and the receiver can
stay on; the driver gives no bound for that, which is one more reason for the reset. The self-test records what a peer
still hears, for an assertion and for a fault in the middle of a call.

The slot has two states of its own, `empty` and `full`.

### 2. Ownership

| Field | Written by | Read by | Guard |
| --- | --- | --- | --- |
| `phase` | foreground; to `failed`: any context | all | written in a masked section, `failed` is final |
| `fault` | the first fault | foreground | written before `phase`, in the same section |
| `events` | `raise_events` in any context, SW0 | SW0 | masked section |
| slot pointer, length, receipt time | library, in SW0, while `empty` | foreground, while `full` | the slot's state, stored with release and loaded with acquire |
| slot state | SW0: to `full`; foreground: to `empty` | both | one writer for each direction |
| PendSV's priority | library during `enable`, then `enable` | the core | written back in step 6 |
| packet that the slot points to | library | foreground | unchanged until `sl_btctrl_hci_transmit_complete` |
| heap and pools | library, any context | the same | masked section |
| crypto failure count | library callbacks | foreground | atomic increment and load |
| generator's counter | any context | the same | masked section; the key is constant after `enable` |
| CCM buffers | `ccm_ble` | engine | masked section, as for a block |

### 3. Events × phases

| Event | `off` | `starting` | `enabled` | `failed` |
| --- | --- | --- | --- | --- |
| RAIL interrupt | impossible, lines disabled | library | library | from a call that was running at the fault: disable the line, return |
| `raise_events` | impossible | set bits, pend SW0 | the same | ignored: it can only come from a call that was running at the fault |
| SW0 | impossible | take the bits, `process_events` | the same | a latched one: returns at once |
| packet from the library, slot `empty` | impossible | keep it, `full` | keep it, `full` | drop it |
| packet from the library, slot `full` | impossible | fault | fault | drop it |
| fault | impossible | `failed` | `failed` | the first one stays |

SW0's pending bit clears when the handler starts, before the bits are taken, so a bit raised after that pends it again.
A packet that arrives while `receive` copies cannot exist: the library waits for the completion.

**A fault during a call.** The phase is checked once, right before each call into the library, in the foreground, in SW0
and in a radio handler. That check admits the call. A fault can come after it or in the middle of the call, from an
interrupt of higher priority. The call then runs to its end: its interrupts are off, and it only changes the
library's memory or gives the radio one more operation, which the paragraph above covers. No other call is admitted
after it. The result of a foreground call is decided so:

- `send_*` returns the library's answer, whatever the phase is by then. A packet that it accepted is a success, as the
  interface demands, and the next `receive` reports `TransportFailed`.
- `receive` returns the packet that it has copied. If the phase is `failed` before the completion, it leaves the
  completion out: the library will not hand over another packet.
- Interrupts of the library that come inside `sl_btctrl_hci_receive` or the completion are no special case. They can
  fill the slot, which `receive` has emptied before.

### 4. Entry points × phases

All of them are for the foreground, as the host demands. Calls from an interrupt are misuse.

| Call | `off` | `starting` | `enabled` | `failed` |
| --- | --- | --- | --- | --- |
| `enable` | run | cannot happen: `enable` holds the foreground | `AlreadyEnabled` | `ControllerFailed` |
| `transport`, `security_crypto` | run, touches nothing | n/a | run | run |
| `send_command`, `send_acl` | `NotEnabled` | n/a | run: library's answer 0 success, -1 `NoBuffer`, -2 `InvalidPacket` | `TransportFailed` |
| `receive` | `NotEnabled` | n/a | slot `full`: the packet. `empty`: wait up to the timeout, zero does not wait | a packet in the slot first, then `TransportFailed` |
| `now_ms` | `hal.time` | n/a | the same | the same |
| `packet_ready` | false | n/a | slot `full` | true, so that a sleeping application wakes and sees the failure |
| `fault`, `memory_used`, `live_bytes`, `crypto_failures` | null, zero, zero, zero | n/a | run | run |

`send_*` checks the length that the packet's own header gives against the slice, before the library sees it. `receive`
answers `InvalidPacket` for a packet with a type other than event or ACL, or one longer than 260 octets, and completes
it like any other. In `failed` it copies the waiting packet without completing it.

`packet_ready` is for a guard of [`hal.power.sleep`](efr32mg24-low-power.md), which stays in EM1 while RAIL is
initialized. SW0 wakes the CPU.

### 5. Timing budget

| Quantity | Value | Source | Used in |
| --- | --- | --- | --- |
| time between two packets of a connection event | 150 µs | Core Vol 6 Part B §4.1.1 | the radio's turnaround is in hardware; what the callback prepares has to be ready before it |
| one AES block | 6 µs | [efr32mg24-crypto.md](efr32mg24-crypto.md#radioaes) | random numbers |
| CCM of 0, 27, 251 octets | 15.5, 16.2 and 47.9 µs at most, without radio traffic; limits 37, 46 and 111 µs while the cycle counter runs | [efr32mg24-crypto.md](efr32mg24-crypto.md#timing-budget) | masked time |
| longest masked section of the driver | 60 µs, a CCM with the overhead of its measurement | self-test | delay of RAIL's interrupts |
| longest RAIL interrupt, longest SW0 run | 210 µs, 1.4 ms | measured in the self-test, `interrupt_sample` and the same for SW0 | what the application's own interrupts have to stand |
| page erase of the internal flash, with interrupts masked | 14.0 ms at most, at 25 °C; DS gives no value for other temperatures | DS table of flash characteristics, t_PERASE | [flash writes](#flash-writes-during-a-link) |
| `now_ms`, deadlines of `receive` | `hal.time`, 64 bits | [efr32mg24.md](efr32mg24.md) | no wrap |

#### Flash writes during a link

`hal.flash` masks interrupts for one page erase, and the radio cannot run its schedule in that time. An interrupt
between two erases lets the library catch up, but two erases in a row can still hit two connection events.

- A lost connection event is part of the protocol: the link lives until no packet has come for the supervision timeout.
- With `I` for the connection interval times one more than the peripheral latency, and `T` for the supervision timeout,
  an application erases at most `(T/2 - I) / E` pages in a row, where `E` is 14 ms at 25 °C. The data sheet has no value
  for other temperatures, so the rule takes 28 ms for `E`, which is a chosen margin and not a limit of the chip. The gap
  between two packets is then at most the erases and two times `I`, below `T/2 + I`. `T` is more than twice `I` (Core
  Vol 4 Part E §7.8.12), so that is less than `T`.
- This is about a link that carried a packet in its last event. On a channel so bad that most of `T` has passed without
  one, an erase can be what ends the link, as any other lost event can. The application then connects again.
- With the host's default parameters, 50 ms and 2.56 s, the rule allows 43 pages. More erases need a pause of `2 I` in
  between.
- The key-value store erases one sector at a time.
- During the first six connection intervals of a new link the timeout is six intervals (Core Vol 6 Part B §4.5.2), as
  little as 45 ms. An application does not write flash until the link has carried a packet, or accepts that it can fail
  and be made again.
- The driver does not enforce this, because it does not know who writes flash.

The self-test erases as many pages in a row as the rule allows, at swept offsets from a connection event, for a short
interval with a short timeout, a 400 ms interval with a timeout of 2 s, and an interval with latency. The link and the
driver have to survive each. Every timeout spans several connection events, because interference takes a packet now and
then, and with room for only two events that alone ends a link.

#### Memory under load

While the application does not poll, the library holds everything it wants to say in its packet memory: advertising
reports, received ACL data, events, returned credits. Its header promises `count` ACL packets of full size
(`sl_btctrl_configure_le_buffer_size`), and it limits only the reports. How it shares the rest is not documented. So the
size of the packet memory is found by a test and not by a calculation: `buffer_memory` has to hold, at the same time,

- the three ACL credits, all in use by packets of 251 octets that the peer does not acknowledge,
- the most advertising reports, 10 of 31 octets each with their event headers,
- received ACL data until the library stops acknowledging the peer,
- Disconnection Complete, Number Of Completed Packets and one Command Complete.

The shared host never sends packets of that size, so this part of the self-test speaks HCI itself. The peer first fills
the receive side with notifications while it also advertises, and then resets itself without ending the link. With a
supervision timeout of 10 s nothing is acknowledged for that long, and three packets of 251 octets use up the credits. A
fourth would break the rules of HCI, and the library does not promise to refuse it, so the test sends none. It does not
poll until the timeout is over. Then the stored data and the reports come out in order, with the disconnection and the
answer to a command.

The smallest `buffer_memory` is 4096 bytes. With it the controller passes this test and holds a few received packets.
With 3072 bytes it refuses a command. The heap needs room for `buffer_memory`, for the rest of the library's state and
for the bookkeeping of the pools, which varies with the size. So `heap_size` has to be at least 1024 bytes larger. Both
limits are compile errors. The default is the vendor's size, which leaves more room before the peer has to wait, and
`-Dble-buffer-memory=<bytes> -Dble-heap-size=<bytes>` builds the self-test with others.

If memory runs out all the same, `send_*` answers `NoBuffer`, and the host sees a lost event as the timeout of its
command or of its own procedure.

### 6. Spec rules

The controller implements the link layer. The driver is responsible for these:

| Clause | Rule | Test |
| --- | --- | --- |
| Core Vol 6 Part E §2.1, §2.2 | CCM with a nonce of 13 octets, one octet of additional data, a MIC of 4 octets | host: sample data of Core Vol 6 Part C §1 on a model of the engine. Board: the same data, and random packets of every length against `std.crypto` |
| Core Vol 4 Part E §5.4.1, §5.4.2, §5.4.4 | length fields of command, ACL and event packets | host: short, long and inconsistent packets in both directions |
| Core Vol 4 Part E §4.1 | a packet is delivered once and in order | host: interleavings of library and foreground around the completion |
| Core Vol 2 Part H §2 | random numbers without a repeat | host: requests nested at every step get different blocks |

### 7. Consumer trace

| `ble/host.zig` | Here |
| --- | --- |
| `command` waits for Command Complete or Status and serializes commands | the library answers through the slot; its credits stay at one |
| ACL credits from LE Read Buffer Size | the library's own count; `NoBuffer` cannot happen while the host keeps to it |
| ACL buffers of at least 27 octets | the library reports 251 |
| `receive(0)` in `poll` | returns at once, `Timeout` if the slot is empty |
| `initialize` sends HCI Reset | the library resets itself; memory use has to stay the same, which the self-test checks |
| `received_us`, for observations | `hal.time`, taken in SW0 when the library hands the packet over |
| static random or public address | HCI, or the public address that the library takes from `SYSTEM_GetUnique`, the EUI-64 in DEVINFO |
| `SMP_Crypto` start and step | Secure Engine and RADIOAES, both also used by the library's side only through the masked sections above |

## Prior art

| | Reused | Different |
| --- | --- | --- |
| [nRF52840 over the SoftDevice Controller](nrf-ble.md) | shape of transport and options, one start for each boot, fixed memory, the ESP32 peers of its self-test | its controller calls are functions for each HCI command and need a dispatcher, and its low-priority work runs in `service()` in the foreground. Here HCI bytes go in directly, and that work has its own interrupt |
| [ESP32-H2 and C6](esp32-h2-ble.md) | the split between transport and controller, `NoBuffer` | that controller runs in an RTOS task |
| [802.15.4 driver](efr32-ieee802154.md) | RAIL start, vectors, masks, the call table with a fake behind it, the sticky fault | it decides the protocol; here the library does |
| Vendor, `sl_btctrl_baremetal.c` | events in an interrupt below the radio | PendSV |
| Zephyr, `hci_silabs_efr32.c` | one packet slot, completion after the copy | two threads |

## Shared patterns

- [Interrupt handling](interrupts.md): vectors from HAL options, and a compile error for an application handler on SW0.
- [Bluetooth host](ble-host.md): everything above HCI.

## Evidence

[`ble_observer`](../../examples/silabs/efr32/src/ble_observer.zig) runs active scanning through
the shared host.

Host tests run the state machine with a fake controller behind `ble_calls.zig`, which can raise events, hand over
packets and fail at every step of a call, also between the check of the phase in SW0 and its call into the library,
before and after it has accepted a packet. Heap, pools, generator
and the descriptors of the CCM have tests of their own.

[`ble_selftest`](../../examples/silabs/efr32/src/ble_selftest.zig) runs on a XIAO MG24 with the shared host. Its peer is
an ESP32-H2 with [`ble_mg24_peer`](../../examples/espressif/esp/src/ble_mg24_peer.zig). The
[README](../../examples/silabs/efr32/README.md#bluetooth-le-self-test) has how to build and read it.

- **Verdict.** `PASS` needs every part, no controller fault and no engine failure that the test did not inject, judged
  after the last line of a part. Only a first scan that does not find the peer is `NO_PEER`, and then the run is
  `INCOMPLETE`.
- **After a failure** the parts that build on it are skipped. No polling, Engine failure and Fault open their own links,
  so they still run after a failure in Flash or in one of themselves, from an HCI reset and with the bond kept. The
  verdict stays `FAIL`.
- **Lost connections.** A new connection can end with 0x3E, Connection Failed to be Established, if the first packets
  are lost (Core Vol 6 Part B §4.5.2). Both centrals try up to three times for that reason only, and count it in the
  line of the part.
- **Resets.** Fault resets the chip, since a fault is final. Backup RAM carries the number of boots, the time, the
  verdict and a random token over a reset. A record is used up when it is read, and is read back before the reset, so
  the image cannot restart for ever. Any other reset starts a new run.
- **Measurements** are maxima in CPU cycles. The time in SW0 includes interrupts above it. In this image a further mask
  surrounds each call of the AES engine, so the longest masked section is an upper bound. The library's own sections are
  not measured.

| Part | Shows |
| --- | --- |
| Start | the address is that of DEVINFO, and the supported commands arrive. Twenty HCI resets are each answered, without a restart of the chip and with the same memory use. PendSV keeps its priority |
| CCM | the Core's sample data, and random packets of every length against software AES, through the functions that the library calls: encryption, decryption, and a wrong MIC with a wiped payload, each within its limit |
| Scan and advertise | the MG24 finds the peer, and the peer finds the MG24 by name and public address and connects |
| Peripheral and central | in each role, values written and read back, and numbered notifications acknowledged in order |
| Pairing | Numeric Comparison with the same number on both sides, then a new link encrypted from the stored bond. The test accepts the number by itself, so it shows the protocol and not a human check |
| Load | 64 numbered notifications on an encrypted link while the MG24 computes P-256 key pairs, in bursts longer than 50 ms without a poll. None is lost or out of order |
| Flash | [page erases](#flash-writes-during-a-link) at three offsets from a packet, for each set of connection parameters, in the scratch page of the linker script. The link has to carry data afterwards. A trial with the short interval waits under the mask until a radio line is pending, erases a page, and measures how long the interrupt waited. It has to run within 1 ms after the mask is released |
| No polling | [full packet memory](#memory-under-load), twice. The scan accepts only the peer's address. The peer sends notifications until its own controller returns no credit for 11 s, longer than the supervision timeout, resets, and reports on the next link how many it had handed over. All that it no longer held have to come out in order, the same number in both fills, with ten reports, the disconnection and the answer to a command that was sent meanwhile. Then a new link works |
| Engine failure | one failed encryption and one failed decryption, injected at the packet engine. Each ends the link at the receiver with a MIC failure, and encrypted data flows again on the next link. The peer looks for the plaintext in the data that it receives; what its controller refused is not visible to it |
| End of link | the peer resets without a disconnection. The link ends with Connection Timeout after the negotiated time, and a new one works |
| Fault | an assertion with a packet waiting, and a fault inside `send_command`. Each entry point answers as in [table 4](#4-entry-points--phases), latched interrupts do not enter the library, and the peer sees the link time out |
