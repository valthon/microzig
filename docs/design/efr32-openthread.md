# Thread on the EFR32MG24

Covers: port/silabs/efr32/src/hal/uart_dma.zig, port/silabs/efr32/src/hal/ldma.zig, examples/silabs/efr32/src/openthread_cli.zig, examples/silabs/efr32/src/openthread_rcp.zig

Status: implemented. Both images interoperate on the board with the ESP32-C6 and ESP32-H2 nodes, the co-processor under
`ot-br-posix`.

RM is the *EFR32xG24 Reference Manual* rev. 1.1, DS the *EFR32MG24 Wireless SoC Data Sheet* rev. 1.2, SDK the
Simplicity SDK 2026.12.0. "Measured" values are those of [the radio driver's timing table](efr32-ieee802154.md#5-timing-budget).

## Purpose

Two images for the XIAO MG24 from [the OpenThread module](openthread.md): a Thread node with OpenThread's command line
(FTD and MTD), and [a radio co-processor](openthread-rcp.md) for a Thread host on Linux. The module's adapter, settings,
Spinel layer and command line are used as they are. This doc covers what the chip has to supply:

1. the receive rules that a co-processor needs from [the radio driver](efr32-ieee802154.md),
2. a serial port that loses nothing while the radio's interrupt runs, because the chip has no USB device,
3. the bindings: clock, entropy, AES, EUI-64, settings.

Not covered: Bluetooth beside Thread (RAIL serves one of them per image today), a sleeping CPU between polls
([openthread.md](openthread.md#implementation-steps) step 5), hardware P-256 and SHA-256 for a node
([decision 5](#5-p-256-and-sha-256-stay-in-software-for-now)).

## Decisions

### 1. The RCP hooks change one policy record

`Rcp.Init` takes six functions beside the radio interface. All of them read or change `want`, the driver's record of
what the consumer asked for, and then run the driver's normal end of a section, `conclude()`. None of them stops the
radio: `close_rx()` and `hold()` already let a frame and its ACK finish before a retune or an end of reception. So the
hooks need no new phase, no new RAIL call and no new interrupt.

`want` gains three fields:

| Field | Meaning |
| --- | --- |
| `promise`: `none`, `behind_window`, `owed` | An explicit Receive that came during a poll's response window. When the window ends it is `owed`: ordinary reception on that channel, which a later transmit must not move, until a good frame outside a window arrives, or a call from the [entry point table](#receive-entry-points) withdraws it |
| `after_fault`: `?struct { channel, owed }` | What was wanted when a fault ended reception |
| `counts_from`: `u64` | The SFD time from which on a frame can satisfy a request, whichever request that is ([below](#which-frame-satisfies-a-request)) |

Five receive rules and one transmit result change for every consumer, because they are where this driver differs from
[the contract](openthread-rcp.md#radio-platform-contract) that the nRF52840 driver and the shared model already follow:

| Rule | Before | Now |
| --- | --- | --- |
| Response window that opens beside an explicit request on another channel | the request wins, and the polled data is missed | the window goes first, the request counts again when it ends |
| `receive` during a window | same channel: a renewed request, no more. Other channel: it wins, and the window comes back after it | same channel: the request also becomes a promise. Other channel: it ends the window and is tuned at once, as before |
| Timed transmit admitted during a window | ends the window at once | the window stays until RAIL has accepted the start of the frame or of its CCA. One that is `missed` before that, without `receive_after`, leaves it open |
| Energy scan and CCA during a window | the window goes on behind them | they end the window, as an untimed transmit does |
| `receive_after` with an `owed` request | moves reception to the transmit channel | reception stays on the owed channel |
| A fault during the wait for an ACK, after the end of our frame | the transmit ends as `failed` | it ends as `no_ack`: the frame went out whole and no ACK came, so OpenThread may retry. Not if the attempt already had another verdict. A fault before the end of the frame stays `failed` or `aborted` |

### 2. EUSART0 with DMA in both directions carries the console and Spinel

The board's USB connector leads to a second chip that forwards a UART on PA8 and PA9. On the radio side of that UART:

| Fact | Consequence |
| --- | --- |
| A radio callback takes up to 653 µs, a masked start another 330 µs | an interrupt-driven receiver below RAIL's priority can wait about 1 ms |
| USART0 holds 2 octets (RM §20.3.2.9), EUSART0 16 (RM §21.3.2.6.1) | at 460800 baud 16 octets last 347 µs, so either overruns with an interrupt per octet |
| An interrupt above RAIL's priority would take its time from every deadline of the radio | not an option at one octet per 22 µs |
| LDMA moves octets without the CPU, and a descriptor can link to itself (RM §25.4) | reception needs neither an interrupt nor a lap handler |

So `hal/uart_dma.zig` receives into a ring with a self-linked descriptor and sends each chunk with one transfer.
Everything is polled from the foreground loop that already serves OpenThread. There is no ISR and no lock. EUSART0 can
use PA8 and PA9 (DS Table 6.7: ports A and B). The same driver serves the node's command line, so pasted commands
survive radio traffic. They do not survive a long computation: software EC-JPAKE keeps `process` for seconds
([openthread.md](openthread.md#5-timing-budget)), and what a user types meanwhile beyond the ring is dropped and reported.

### 3. The baud rate is a build option, and the default is what the board's bridge carries

`-Drcp-baud` sets the rate of the co-processor. A frame of 127 octets takes 4.26 ms on
the air. With Spinel's fields, HDLC and start and stop bits it is about 1550 bits, so a channel without any gap needs
about 365 kbit/s before escapes: 460800 carries it, 115200 a third of it. ESP-IDF's
RCP uses 460800 and `ot-br-posix` lets the radio URL choose. The default is 460800. The board's bridge carries it, and
921600 too, in both directions at once. The command line stays at 115200, like every other image of the board.

### 4. Bindings

| `Node.init`, `Rcp.init` | Binding |
| --- | --- |
| `radio` | `hal.ieee802154.Radio(.{})` with `ieee802154_enhanced`, which has every capability that the adapter requires |
| RCP hooks | the functions of decision 1, `is_quarantined` included. No `bootloader`: the chip has none, and a debug probe flashes the board |
| `clock` | `hal.drivers.clock_device()` over `hal.time`, new. The adapter takes frame times from the radio's own clock |
| `entropy` | `se.random`; any error is `EntropyUnavailable`, never software randomness |
| `aes` | `radioaes.encrypt_block`, callable beside the radio's own use ([crypto](efr32mg24-crypto.md)) |
| `eui64` | `hal.ieee802154.eui64()`, new: `DEVINFO.EUI64H`, then `EUI64L`, most significant octet first, as the SDK's `otPlatRadioGetIeeeEui64` |
| `flash` | `hal.flash.KvFlash` over the last four pages of the main flash, as the storage self-tests reserve them |
| `reset_reason` | the co-processor's, from the `EMU_RSTCAUSE` that startup saved, in the order of the SDK's `otPlatGetResetReason` |
| `fatal` | `reset_request` resets the chip. Others panic: the node prints the message over the serial port, the co-processor resets |

A page erase takes at most 14 ms at 25 °C (DS, t_PERASE) and interrupts run between two of them. A compaction erases at
most three sectors for one `Set`, 42 ms, which is below the 100 ms that a sleepy child waits
([openthread.md](openthread.md#5-timing-budget)). Meanwhile the radio's 16 slots and RAIL's queue hold what arrives,
and the UART's ring holds 2 KiB. A dense burst can still fill the slots: the radio then loses a frame that it has
acknowledged and reports an overrun ([ACKs](efr32-ieee802154.md)).

The ring runs through those erases. Until now the port asked for an idle LDMA during every flash mutation. The manual
forbids less: DMA "to or from any other address in flash" (RM §6.3.12, note). Peripheral to RAM and RAM to peripheral
are allowed. So the rule becomes "no DMA reads or writes flash during a mutation", in `flash.zig` and in
[the peripherals doc](efr32mg24-peripherals.md), in the same change. The serial driver keeps to it by construction: its
ring and descriptor are in the handle, and `init` and `send` check, in every build mode, that the handle and the chunk lie in
RAM. The SPI host
finishes its transfers in the foreground before a store call can begin, as before. The same doc's rule that SPI has LDMA
to itself becomes one about channels, [below](#design-tables-serial-port).

### 5. P-256 and SHA-256 stay in software for now

On main the module has one hook for every P-256 multiplication, secret or not, and one for single SHA-256 blocks. A
Secure Engine command costs 0.26 ms, more than software for one block. A secret multiplication there would run without
the blinding that Mbed TLS asks for. So the node binds neither, and Mbed TLS computes both. The
[provider interface](efr32mg24-crypto.md#openthread-provider-descriptor) that separates public from secret work and
takes whole hash updates is in review. This chip joins it through an adapter of two functions, in its own change: a
Secure Engine multiplication and the wiping of its buffers. The blinding around it (a random factor from the caller,
two multiplications) is shared code of that change, and the secret mode is on only for a chip whose timing test passed.
The co-processor needs none of this: a radio-only build has no public-key code.

### 6. Opt-in

Both images need `-Drail-msla=true`, as every radio image here. `openthread` is a lazy dependency of the examples, so
a build that selects neither image fetches no OpenThread and no Mbed TLS. The hooks are plain functions that no other
image references. The new fields of `want` are part of the driver, so images with the driver can change by those rules.

## Design tables: receive rules

The phases, events and ownership are [the driver's](efr32-ieee802154.md#design-tables). These rows are added to its
tables when the code lands.

**Ownership.** `promise` and `after_fault` belong to `want`: foreground and callbacks, under RAIL's mask.
`Tx.keep_receive` and `Tx.may_open_window` are written at admission and by `sleep_after_receive`, and read by the callback, under
the same mask.

**Which reception is wanted** (`wanted_channel`), first match: a response window; an explicit or owed request; idle
policy; a timed window. The *intent* is the second or the third, whether or not a window hides it. It is what
`receive_intent_channel` returns.

#### Which frame satisfies a request

A frame satisfies the request, and with it the promise, if all of this holds when it is delivered:

1. its FCS is good and it came on the request's channel,
2. no response window is open, and no transmit is between the start of its first attempt and its terminal, backoff
   between retries included,
3. its SFD is at or after both the request's own start and `counts_from`. Idle policy without a request has start zero.

`counts_from` only grows. Two things raise it: the end of a response window, to that end, and the terminal of a transmit
that made an attempt, to the clock sample of the terminal. So a frame that began in a window or during a transmit never
satisfies a request, however late its ACK ends, and also if there was only idle policy. No other place keeps such a bound.

A request that was withdrawn is gone. A Receive after it starts afresh, also on the same channel and while a frame is still
in progress, so that frame does not satisfy it and reception goes on for one more. The nRF52840 driver gives the frame to
the new request there. Both are right for a host: OpenThread's Receive means to listen until it is told otherwise. Here the
driver cannot always tell which frame is in progress, because RAIL reports the start of a frame late and not always, and
a reception that ends although it was asked for would be a defect, while one that goes on is not.

A window ends at its expiry, or, if a call ends it, at the clock sample that the call took when it began. If RAIL refuses
the start that would have ended it, it has not ended. A frame whose SFD comes between that sample and the rest of the
call is an ordinary one: the consumer had already ended the window. Every call that reads or changes `want` first ends a
window whose time has passed.

A retune or an end of reception that waits for the frame in progress (`held`) does not delay a timed transmit: its
commitment time stays armed, and it takes the radio from the frame as without the wait. Only an untimed launch waits.

#### Receive events

| Event | `promise` | Request |
| --- | --- | --- |
| frame that satisfies the request | `none`, also with idle policy on | consumed, unless idle policy is on. A frame during our own transmit changes neither this nor `promise` |
| frame with a bad FCS, or one that the filter rejects | unchanged | unchanged |
| frame inside the response window | unchanged | unchanged |
| window ends: expiry, a start that RAIL accepted for a transmit, scan, CCA, terminal with `receive_after` | `behind_window` becomes `owed` | counts from the end of the window |
| transmit ends with `receive_after`, and it was an `owed` request, or one with `keep_receive` that never reached the air, and there is an intent at the terminal | unchanged | idle policy on, channel unchanged |
| transmit ends with `receive_after`, otherwise | `none` | idle policy on, transmit channel |
| transmit ends without `receive_after` | unchanged | unchanged |
| fault | the intent is saved as `after_fault`, then `none`. A promise is saved as owed, also behind a window. Without an intent an older `after_fault` stays, and an older one that was owed on the same channel stays owed | dropped |
| quarantine | `none`, nothing saved | dropped |

The fault saves the intent in `recover()`, after the frames that RAIL already had are delivered, so a one-shot that one
of them satisfied is not saved, and before `drop_wants()`.

"Reached the air" is `tx.reached_air`: a missed time, a busy channel, a refused start or an abort before the SFD have not.

#### Receive entry points

The hooks. Each is masked and checks the owner, finishes a pending fault and requires an enabled radio, like
`receive`. "Any" means every phase in which the radio is enabled, with or without a frame in progress.

| Call | `disabled`, fault pending | `off`, `rx` | Frame in progress, or its ACK | Transmit waiting, on the air or in its ACK wait | Scan, CCA | `quarantined` |
| --- | --- | --- | --- | --- | --- | --- |
| `sleep_after_receive(close_poll)` | InvalidState | withdraw the request, the promise and the idle policy (`want.idle` becomes false; `idle_suspended` would come back with the next transmit). `close_poll` also ends the window without a promise. Timed windows stay | the same; the frame and its ACK finish first and the frame is delivered. | the same, and clear `receive_after`. `close_poll` also forbids this transmit to open a window. The transmit goes on | withdraw as in `off`; the operation goes on | InvalidState |
| `transmit_with_poll_response(request, allow)` | InvalidState | as `transmit`, with `keep_receive`, and `allow` as the permission to open a window | as `transmit` | Busy | Busy | InvalidState |
| `receive_after_exchange(channel)` | InvalidState | [below](#receive-after-the-exchange) | the same, and the retune waits for the frame's end. Never Busy for a frame | Busy | Busy | InvalidState |
| `receive_intent_channel()` | null | the channel of the request, promise or idle policy. A window or a timed window alone: null | same | same | same | null |
| `recover_fault_receive(restore)` | `restore` false: drop `after_fault` and the idle policy. True: InvalidState, `after_fault` kept | false: the same, and end what they had started. True: take `after_fault`; null if there is none; else `receive_after_exchange` on its channel, with its promise set before the receiver starts, and return the channel | same | false: the same. True: Busy, `after_fault` kept | as for a transmit | false: the same. True: InvalidState |
| `is_quarantined()` | false | false | false | false | false | true |

- A channel outside 11 to 26 is `InvalidArgument` before anything changes.
- A caller that holds RAIL's interrupts back gets `Busy`, as from `receive`. `receive_intent_channel` and
  `is_quarantined` answer it from memory. For any other caller they first finish a pending fault and an expired window,
  like every query; for this one both wait for the next call that may touch RAIL.
- `enable` still resumes the idle policy by itself, for a node. After a fault the adapter calls `enable`, replays its
  settings and calls `recover_fault_receive` in one foreground pass. With `restore` false reception ends there. Without
  a fault its reset path calls it while the radio is disabled, so the next `enable` stays silent.
- If RAIL refuses that first start, `enable` returns `HardwareFault`, as today, and the adapter gives up the radio. That
  is right for a refusal just after the protocol was restarted; retrying could go on forever.
- Interrupt mask ([classes](efr32-ieee802154.md#execution)): `receive_intent_channel` and `is_quarantined` are "beside
  something pending", and `transmit_with_poll_response` is in the class of the `transmit` with the same start.
  `receive_after_exchange`, `recover_fault_receive` and `sleep_after_receive` are "beside something pending" when they
  leave the receiver alone or only close it, and "start of an operation at once" when they start it or change its
  channel. The last one does so when it uncovers a timed window. A start happens only with no operation and no frame in
  progress, so the reasoning for `receive` holds.

What the functions that exist do to the new state. Errors and everything else stay as they are, and a call that fails
changes none of it.

| Call | Window | `promise` | `after_fault` | `keep_receive`, `may_open_window` |
| --- | --- | --- | --- | --- |
| `receive(channel)`, same channel as an open window | stays | `behind_window` | cleared | n/a: Busy during an operation |
| `receive(channel)`, otherwise | ends, not promoted | `none` if it ended a window or changes the intent's channel, else unchanged | cleared | n/a |
| `sleep` | ends, not promoted | `none` | cleared | gone with the transmit |
| `disable` | ends, not promoted | `none` | cleared, also when a fault has already disabled the radio | gone with the transmit |
| `enable` | none is open | is `none` | unchanged | n/a |
| `set_rx_on_when_idle(true)` | stays | unchanged | unchanged | unchanged |
| `set_rx_on_when_idle(false)`, idle policy was on | stays | `none`, with the request | unchanged | unchanged; `receive_after` is cleared, as today |
| `set_rx_on_when_idle(false)`, was off | stays | unchanged | unchanged | the same |
| `receive_at` | stays | unchanged | unchanged | unchanged |
| `transmit`, at once | ends when RAIL accepts the start | promoted with it | unchanged | false, true |
| `transmit`, timed | the same, at its launch | the same | unchanged | false, true |
| `energy_scan`, `cca` | ends when accepted | promoted | unchanged | n/a |
| settings, `poll`, queries | unchanged | unchanged, except by a frame's own event above | unchanged | unchanged |

#### Receive after the exchange

First match:

| State of `want` | Effect |
| --- | --- |
| window open, same channel | `promise` becomes `behind_window`, the request starts now, the window stays |
| window open, other channel | the window ends without a promise, then as "anything else" |
| request or idle policy already on this channel | nothing: a one-shot is not renewed, a promise stays |
| anything else | `promise` is `none`; the request starts now on this channel. The end of `conclude()` starts the receiver, or holds until the frame's end |

The latest accepted call wins, also while a retune waits. `receive` of the interface differs in two ways, as today: it
renews the request, and it is `Busy` for another channel during a frame.

## Design tables: serial port

`DmaUart(instance, tx, rx, channels)`; the handle, its ring and its descriptor are stationary from `init` to `deinit`.

**Phases**

| Phase | Hardware | Entered by | Left by | Owner |
| --- | --- | --- | --- | --- |
| `closed` | block off, channels detached | start, `deinit` | `init` | foreground |
| `open`, TX idle | RX channel runs in its ring | `init`, end of a transfer seen by `sent` or `write`, `abort` | `send`, `write`, `deinit` | foreground |
| `open`, TX busy | RX as above, TX channel reads the caller's chunk | `send`, `write` | the channel's DONE, looked at by `sent` or `write`; `abort`; `deinit` | hardware ends it, foreground notices |

**Ownership**

| Item | Written by | Read by | Guard |
| --- | --- | --- | --- |
| RX ring | LDMA at DST | foreground, behind DST | foreground reads only octets that a DST sample has passed, after a DMB |
| RX descriptor in RAM | `init`, every restart | LDMA at every lap | never changed while the channel is enabled |
| `position`, `unread`, `sampled_at`, `lost`, `tx_until`, the owner flag | foreground | foreground | none: one context |
| TX chunk | the caller before `send` | LDMA | in RAM (checked), borrowed until `sent` is true, or `abort` or `deinit` returns |
| `IF.ERROR`, `EN`, `CTRL` of LDMA | shared with the SPI host | both | below |

**Events** (none has an interrupt; each is looked at by `poll`, `receive` or `sent`)

| Event | Effect | Cleared |
| --- | --- | --- |
| DST moved, last sample at most 1536 octet times ago | `at = (DST - start) mod 2048`, `new = (at - position) mod 2048`. No flag is needed: less than one lap can have passed, also from a host whose clock is fast. DST at the end of the ring, before the link has loaded, is position 0, like the start after it | DONE, if this sample wrapped (`at < position`) |
| DST moved, last sample longer ago | read DST, then DONE. DONE clear: no lap has ended since the last wrap, so `new = (DST - start) - position` without the modulo, and a quiet line loses nothing. A whole lap whose DONE is not set yet shows as 2048 and falls under the next row; a negative `new` is loss. DONE set: laps cannot be counted, loss | the same; with the loss |
| `unread` above ring length less 64 octets, before a copy or in the sample right after it | loss, and the copied octets are not returned: LDMA can have overtaken the copy. The octets of the copy count as unread until that second sample, so no interrupt in between, however long, can hide an overwritten one | by the loss |
| RXOF, FERR, PERR | loss. FERR also comes from a break or a host that opens the port | by the restart |
| DONE of the TX channel | the chunk is out of the caller's memory; at most 16 octets are still in the FIFO | by the look that ends the transfer |
| TX transfer not DONE at `tx_until` | only a lost ERROR leads here. The transfer is stopped [as below](#design-tables-serial-port); unread input stays. The chunk counts as sent, and the frame fails its CRC at the host. `tx_until` is set after the channel is enabled: twice the transfer's time on the line, plus 10 ms for a full FIFO, a radio callback and a masked start. A look reads the clock first and DONE after it, and DONE wins, so an interrupt between the two cannot end a good transfer | n/a |
| LDMA `ERROR`, seen by any call | loss in RX, TX as in the row above, which also ends "TX busy" | by the driver that sees it first |

A DONE of a lap can be set just after the sample that saw its wrap has cleared it. It then stays until the next wrap, and
can only turn a long gap into a loss that was none, never hide one.

**One sample** reads, in this order: the clock; DST; DONE and ERROR; the EUSART's error flags; the clock again. The
interval since the last sample is the second clock value less `sampled_at`, and `sampled_at` becomes the first. The errors
are judged before any octet of the sample counts: a flag that is read after DST covers every octet below that DST.
A sample that clears DONE reads the clock once more after the clear. If more than half of `2048 - at` octet times have
passed since its first clock value, the next lap can have ended before the clear, which has then hidden it: loss. At least
65 octets are left there, or the reserve rule had made it a loss already, so the half has room for a partly received
octet, octets in the FIFO and the error of any clock plan on either side.

**Restart of reception.** Every loss, `abort` and `ERROR` uses one sequence. It never works on a running channel, because an
empty FIFO does not show that LDMA has stored what it took out:

1. stop and detach the RX channel, and wait until it is not busy,
2. clear RXOF, FERR, PERR and the channel's DONE (step 1 has cleared an `ERROR` that it saw), then read STATUS once,
3. read RXDATA until RXFL is clear, at most 64 times, then clear RXUF,
4. `position` and `unread` are 0; take `sampled_at`; arm the channel at the start of the ring.

The receiver stays on, so it keeps its bit timing. The FIFO holds what comes meanwhile, 347 µs at 460800; if that is not
enough, RXOF is set after step 2 and the next sample restarts again. An octet whose flag step 2 cleared came before it, so
step 3 drops it. One that comes later keeps its flag. A loss is reported once, before any octet that came after it; an
`abort` reports none.

**Start and stop**

| Sequence | Order |
| --- | --- |
| `init` | decide the baud rate, or `InvalidBaud`, before anything is touched; take the instance, or `Busy`; LDMA's clock, `EN` and `NUMFIXED`; both channels stopped and detached; clocks and routes; `eusart_sequence.reset`, which empties both FIFOs and clears the flags with the block off; steps 2 and 4 of the restart; `eusart_sequence.enable`, whose last command turns transmitter and receiver on. Nothing arrives before there is a place for it, and no error of ours is cleared unseen |
| `init` that fails after it took the instance, `deinit` | `eusart_sequence.disable`; stop and detach both channels; routes and clock off; give the instance back last. Up to 16 octets that `sent` has reported are cut off, unless `flush` came first |
| `ERROR`, a TX transfer past `tx_until`, `abort` of a transfer | stop and detach the TX channel; transmitter off, CLEARTX, transmitter on, with the block enabled (RM §21.3.2.5.1); `ERROR` and `abort` also restart reception |

- TX is routed to the pin only while the transmitter is on. A pin routed to a block that is off is low, and the other side
  receives an octet that nobody sent. Outside that time the pin drives the idle level itself. `deinit` leaves it as an input
  with a pull-up, because a line that floats falls within a few bit times, and the next start bit is then missed.
- `init`, `deinit` and `abort` leave no transfer: `tx_until` and the rest of the chunk are cleared. `init` and `abort` also
  clear `lost`. After `ERROR` or `tx_until` only the running part counts as sent, and `sent` goes on with the next.
- `abort` with no transfer running leaves the transmitter alone: up to 16 octets that `sent` has reported still go out,
  ahead of whatever is sent next, unless stopping reception finds an `ERROR`. At a co-processor's reset they can hold
  whole frames or a part of one, like the USB packet that a CDC co-processor has already submitted, and the two opening
  flags of the new instance restore the framing ([the pseudo reset](openthread-rcp.md)).
- After a transmitter was switched off, the next transfer starts two octet times later at the earliest, so that the host
  has finished the octet that was cut. `deinit` waits for it at its own baud rate before it gives the instance back.
- A transfer is marked as busy before its channel is enabled, and gets its final `tx_until` after. So a panic handler that
  comes between them does not set up a running channel again.
- An `ERROR` that a stop sees is treated like one from a sample: for both channels.
- An EUSART wait that expires is `Timeout` from `init`, and resets the chip in `deinit` and when a transfer is stopped.
- The owner of an instance is one static flag per EUSART, outside the generic type, so another pin set of the same instance is
  refused too. It is taken and given back in the foreground.
- A stop waits about 10 ms (nominal clock; the exact value does not matter), more than several radio callbacks in a row, and looks at the state once more after its time
  is over. If the channel is busy even then, the chip is reset, as in the SPI host: LDMA could still write to a ring that is
  not ours any more. The waits for the EUSART's commands have the same limit.
- A check of an address or a phase is a comparison that panics in every build mode, not `std.debug.assert`, which is no
  check in ReleaseSmall.
- `ERROR` is cleared only by the driver whose sample or stop has seen it set.

**LDMA beside the SPI host.** `hal/ldma.zig` takes the channel registers and the stop sequence out of `spi_ldma.zig`,
for any set of channels. The SPI host keeps channels 0 and 1, the UART uses 2 and 3, all with fixed priority, so `CTRL.NUMFIXED` becomes 4. Setting
up one driver touches only its own channels. ERROR is one flag for all channels. If the SPI host clears one that was
ours, reception overruns its FIFO and the loss sets the channel up again, and a transmission ends at `tx_until`. If we
clear one of the SPI host's, its deadline ends the transfer. Neither delivers wrong data silently.

**Entry points**

| Call | `closed` | TX idle | TX busy |
| --- | --- | --- | --- |
| `init` | run; `InvalidBaud` (also above 921600), `Timeout`; `Busy` while another handle of this instance is open | Busy | Busy |
| `receive(buffer) error{Lost}!usize` | 0 | copy what is there, never wait for more; sample again; then consume, or `Lost` | same |
| `send(bytes)` | panics | start one transfer of at most 2048 octets, the rest from `sent` | panics |
| `sent() bool` | true | true | true once the last transfer is done or its time is over; starts the next part |
| `write(bytes) usize` | 0 | copy up to the driver's TX buffer, start, return the count | 0 |
| `abort` | nothing | restart reception, without a report | stop the transfer, restart reception, without a report |
| `flush(deadline)` | true | wait for the shifter (TXC) | wait for the transfers, then the shifter |
| `deinit` | nothing | the sequence above | same |

A panic handler masks interrupts and can still print with `write` and `flush`, because nothing here needs one.

**Spinel transport** ([contract](openthread-rcp.md)): `always_open`, `dtr` true, `terminal` and `session` zero. `poll`
samples the ring. `receive` gives at most one HDLC frame per pass, up to the next `0x7e`. After a loss, an `abort` and at
start it gives two `0x7e` first, so that no old fragment joins a new frame. It is the shape of the nRF52840's UART link,
which shares its flag handling in `examples/shared/spinel_uart.zig`.

**Timing**

| Quantity | Value | Source | Used in |
| --- | --- | --- | --- |
| Octet at 460800, 115200 baud | 21.7, 86.8 µs | 10 bits | ring time |
| Ring of 2048 octets | 44, 178 ms | the longest descriptor (RM, CHx_CTRL.XFERCNT), derived | a node at 115200 may leave 133 ms (1536 octets) between two samples, against 42 ms of erases. A co-processor at 460800 may leave 33 ms, and erases nothing |
| Reserve, 64 octets | 1.4 ms at 460800 | chosen: the octets that LDMA can write between the last read of the ring and the read of DST after it, which are two instructions of one context, or one radio callback of 0.65 ms (30 octets) apart; at 921600 the callback brings 60 | loss rule |
| Divider error at 460800 from 39 MHz | below 0.2 % | `uart_baud.select`, RM §21.3.2.3 | `InvalidBaud` |
| Spinel host waits for a response | 2 s | [openthread-rcp.md](openthread-rcp.md#5-timing-budget) | foreground passes |

## Consumer trace

| Consumer | Uses | Result |
| --- | --- | --- |
| Adapter, node role | the interface, not the hooks | sees the changed rules of decision 1. A node polls with idle policy off and one channel, so those about another channel do not occur; the others match the nRF52840 |
| Adapter, `rcp` role | every hook, from the foreground | each call site in `radio.zig`: a refusal by a pending fault goes through `fault_refusal`; `Busy` from a staged transmit or scan is retried until its deadline |
| `Rcp` | the transport | chunks up to 2049 octets go out in two transfers |
| Shared command line | `connection` (always the same number), `read`, `write`, `flush` (nothing to do), `now_us` | output that does not fit waits in its own 16 KiB |
| Sniffer, self-tests of the driver | `receive`, `transmit`, scan | a `receive` on another channel still takes effect at once. The self-test's cases for response windows are repeated on a board, since its rules changed |

## Test plan

| Level | What runs |
| --- | --- |
| Host, driver | `modules/openthread/test/receive_contract.zig`, the model that the nRF52840 driver follows, against this driver on the simulated RAIL. Beside it, each row of the event and entry tables, with the frame's end before, at and after the call, and a fault at every step |
| Host, co-processor | the module's Spinel session and fault traces over this driver on the simulated RAIL, as the nRF port runs them |
| Host, serial | `uart_dma` on a model of LDMA and EUSART, with the FIFO between line and LDMA, a transfer that is read but not stored yet, and a fault for a command written while one is pending: a sample at every position of a lap and of the link load, with DONE early and late against DST, short and long gaps with 0, 1 and 2 laps, a full ring, overrun, error, abort at every step of a transfer, an octet, an overrun and a pause at every step of `init`, loss and stop, a second handle, a pause of a radio callback between any two register reads, a lost ERROR; `deinit` in the middle of a chunk with several parts, then `init` and `sent`; random traffic compares every octet |
| Build | node FTD and MTD, co-processor, ReleaseSmall. Images without OpenThread and without the driver are unchanged; a build without them fetches nothing |
| Hardware, serial | an echo image and a host script: both directions at 115200, 230400, 460800 and 921600, with masked pauses as long as the longest radio callback; the image returns to 115200 when it hears nothing valid. No octet lost at the chosen rate. The same echo with page erases and programs in between: the flash and the octets are both right |
| Hardware, co-processor | `ot-br-posix` v2026.12.0 on a Linux host with the XIAO MG24 as radio: the list of [openthread-rcp.md](openthread-rcp.md#test-plan) with our own nodes as peers |
| Hardware, node | the list of [openthread.md](openthread.md#test-plan) with the XIAO MG24 as the device under test and an ESP32-H2 or ESP32-C6 with ESP-IDF's `ot_cli` as the reference; settings across a reset during a write |
| Hardware, driver | the driver's own self-test again |

## Prior art

| Source | Reused | Different, and why |
| --- | --- | --- |
| [nRF52840 driver](ieee802154.md) and its RCP hooks | names, results and the meaning of every hook; the shared model as judge | it carries request tokens per hardware arm. Here a frame's SFD time against the request's start decides, as this driver already does |
| SDK, `thread/platform-abstraction/efr32/radio.cpp` | `FLAG_SLEEP_PENDING`: Sleep waits for the exchange in progress | it returns Busy or defers with flags per event; here the policy record and `conclude()` do it |
| SDK, `uartdrv_uart.c` | DMA reception for Spinel, 128 octet ping-pong buffers | it needs an interrupt to find a partly filled buffer, and one per buffer. A self-linked ring needs none |
| [nRF52840 UART link](openthread-rcp.md) | flags after a loss, one command per pass, polled DMA | its DMA cannot be read while it runs, so it stops after an idle gap. LDMA's DST can |
| ESP-IDF v6.1.1 `ot_rcp` | 460800 baud | |
| [SPI host](efr32mg24-peripherals.md#ldma) | the prepare and stop sequences of LDMA | |

## Shared patterns

- [Thread over OpenThread](openthread.md), [co-processor](openthread-rcp.md): everything above the radio.
- [EFR32MG24 802.15.4 driver](efr32-ieee802154.md): phases, execution, faults.
- [EFR32MG24 crypto](efr32mg24-crypto.md): entropy, AES blocks.
- [Key-value flash store](kv-store.md): settings.

## Open questions

- Does DST ever show a value before the octet is visible in RAM? The echo test at the highest rate looks for it; RM §25
  says only that the address advances after a transfer.
- Can an octet's FERR be cleared before the octet shows in RXFL? The restart assumes that it cannot (RM §21.3.2.6.4 gives no
  order). The echo test with a wrong baud rate at the host in between looks for a bad octet after a reported loss.
