# SAMD21 DMA controller

Covers: port/microchip/samd21/src/hal/dmac.zig, port/microchip/samd21/src/hal/dmac_rules.zig, port/microchip/samd21/src/hal/events.zig, port/microchip/samd21/src/hal/clocks.zig, examples/microchip/samd21/src/dma_self_test.zig, examples/microchip/samd21/src/dma_ring_checks.zig, examples/microchip/samd21/src/trigger_timer.zig

Citations are those of [`samd21.md`](samd21.md): "DS" is the data sheet DS40001882L, "ER" the silicon
errata DS80000760M. The ATSAMD21G18A is device variant A, so where the data sheet has one table per
variant, the table for variant A is cited.

## Purpose

One owner for the 12 DMAC channels, so that drivers such as the serial ones
([`samd21-sercom.md`](samd21-sercom.md)) move data without the CPU. It hands out channels, starts and stops
transfers of one block, and reports each end once. For audio it also runs *rings*: endless transfers
through the two halves of a buffer. [Their section](#rings) holds what differs from a transfer of one block.

It does not offer the number of beats left after a stop, linked descriptors, the CRC engine (ER 1.7.1; no
user), event inputs and outputs other than a ring's, or suspend and resume.

## Code map

In `port/microchip/samd21/src/hal/dmac.zig`:

- `claim() error{ NoChannel, Timeout }!Channel`; `Channel.release`.
- `Channel.start(Transfer) error{ InvalidLength, Timeout }!void`: one block.
- `Channel.trigger()`: requests one beat of a transfer with the software trigger.
- `Channel.poll() ?Result`, with `Result` `done` or `bus_error`.
- `Channel.stop() error{Timeout}!void`: ends a transfer early and discards its result.
- `Transfer`: source, destination, beat size, count, trigger, priority, `on_done`, which is a
  `Callback`: a function and its context.
- `claim_ring() (clocks.Error || error{ NoChannel, Timeout })!Ring`; `Ring.release`.
- `Ring.start(Stream) error{ InvalidLength, Timeout }!void`. `Stream` has the buffer of two equal halves,
  the peripheral register, direction, beat size, trigger, priority and `on_half`, a callback that gets
  `Half`: `ended` with the half and whether the stream paused before its first beat, or `bus_error`.
- `Ring.stop() error{Timeout}!void`: ends the ring and discards what is pending. Not from `on_half`.
- `has_enabled_channel() bool`: whether the DMAC has work. The sleep of [`samd21-low-power.md`](samd21-low-power.md)
  asks it.
- `interrupt`: the DMAC handler.
- `Controller(Io)`: the state machine of channels and rings. `Io` makes the register accesses, so that the
  host tests run it on a model.
- `hal/dmac_rules.zig`: descriptor encoding, end addresses and channel choice. Pure, so it is tested on
  the host.

## Invariants

- **The HAL is the only user of the DMAC.** It is one block with one `CHID` selector, one interrupt line and
  two memory sections. The state is a file-level singleton with a fixed 12 channels.
- **`CHID` is used only with interrupts masked.** Every `CH*` register belongs to the channel that `CHID`
  selects (DS 20.8.17). The write of `CHID` and the accesses that depend on it are one critical section, in
  the foreground and in every ISR, so a preempting ISR can never redirect an access.
- **Channels 0 to 3 are for rings, 4 is the driver's own, 5 to 11 are for transfers of one block.** Only the
  first four have events. The driver needs its own one for [a stop](#a-stop-in-a-descriptor-fetch) and
  [after a bus error](#after-a-bus-error). No descriptor has a link: `DESCADDR` is always zero.
  [The reason](#rings) is a fault of the chip.
- **Descriptors are static.** `BASEADDR` and `WRBADDR` point to two arrays of 12 descriptors in SRAM, 384 bytes,
  aligned to 16. The data sheet asks for 64-bit alignment (DS 20.8.15, 20.8.16, 20.10.5) and 16 meets it.
- **Buffers belong to the DMAC from `start` until a result or `stop`.** Beat-sized alignment is checked.
- **The DMAC reaches SRAM and the peripherals on bridge C, and it reads flash.** An access to a register of
  `PORT`, `PM` or `NVMCTRL`, which are on bridges A and B, is a bus error. The data sheet
  mentions it only in its history of changes (DS 48.12).
  So a transfer can't sample or drive pins; a timer, a SERCOM or a converter has to be between.
- **Each start gives one result, and the result is acted on where it is taken.** Taking the flag, the
  change of phase and the call of `on_done` are one critical section, in the handler and in `poll`. No
  context can therefore see a channel that has ended while its owner does not know it yet.
- **`on_done` runs with interrupts masked**, unlike `on_half`. It is short: it may change its driver's
  state, write a few registers and start the same or another channel. Longer work is left to a flag.
- **Every handler exit clears what it found.** Only `TCMPL` and `TERR` are ever enabled, and only for a
  ring or a transfer with an `on_done`. The handler clears each flag it reads before it acts, and the reset
  of a channel clears the enables.
- **`start` never waits for data.** A caller that waits uses `poll` with its own deadline.
- **`done` means that the data was copied.** After a bus error the DMAC loses a transfer
  ([below](#after-a-bus-error)). The owner of a transfer that can be the lost one gets `bus_error`.

## Design tables

These describe transfers of one block, on channels 5 to 11, and what they share with rings.

### Phases of a channel

| Phase | Hardware | Entered by | Left by | Owner of the transition |
| --- | --- | --- | --- | --- |
| `free` | channel disabled | reset, `release` | `claim` | foreground |
| `idle` | channel disabled, flags clear | `claim`, a result, `stop` | `start`, `release` | foreground or `on_done` |
| `running` | enabled; waits for triggers and moves beats | `start` | block end, error, `stop` | whoever takes the flag first in a critical section |
| `stuck` | unknown | `stop`, the reset in `start` or the driver's own transfer timed out | `stop` succeeds | caller |

### Ownership

| Field | Written by | Read by | Guard |
| --- | --- | --- | --- |
| `phase[12]` | all contexts | all contexts | critical section |
| `on_done[12]`, `context[12]` | `start` | handler, `poll` | critical section |
| `started`: a bit for each channel that can have an error flag | `start` sets it, also that of a ring; a result and `stop` clear it | the search for an unhandled error | critical section |
| `failed`: the channel with the last bus error, until a transfer has been lost to it | whoever finds the error flag; the recovery clears it | every result, `start`, `stop` | critical section |
| `suspect[12]`: transfers that ran while one was lost | the recovery, and whoever finds a second error before it; `start` clears its own | every result | critical section |
| `scratch`: source and destination of the driver's own transfer | that transfer: CPU before it, then DMAC | the recovery | critical section |
| channel 4 and its base descriptor | the driver's own transfer, while the channel is disabled | DMAC | critical section |
| base descriptor `n` | `start`, while `n` is disabled | DMAC | channel phase |
| write-back descriptor `n` | the DMAC, from `start` until a result is taken or `stop` returns | DMAC | channel phase |
| `CTRL`, `BASEADDR`, `WRBADDR`, `QOSCTRL` | first `claim` | hardware | critical section; enable-protected (DS 20.6.2.1) |
| `CHID`, `CH*` | all contexts | all contexts | critical section |

### Events × phases

The flags are cleared by a write of `INTPEND` with the channel number and the flags (DS 20.8.10), or by
the channel's software reset.

| Event | `free`, `idle` | `running` | `stuck` |
| --- | --- | --- | --- |
| Transfer complete (`TCMPL`) | impossible: `start` and `stop` reset the channel | to `idle`, result `done`, or `bus_error` if this can be the lost transfer | discarded by the reset that ends `stop` |
| Transfer error (`TERR`): a bus error, or an invalid descriptor (DS 20.6.2.8, 20.8.22) | impossible | clear `ENABLE`, reset the channel, recover, to `idle`, result `bus_error`. If a step fails, to `stuck`, with the same result | noted in `failed`, so that the next `stop` of this channel, or `start` of an `idle` one, recovers |
| Both flags at once | impossible | `TERR` decides | discarded |
| Trigger with no beat left | ignored, the channel is disabled | one request is kept, more are lost (DS 20.6.2.6) | dropped with the channel |
| Flag set while another context is in a critical section | n/a | the owner of that section decides first. `stop`: discards the result, and recovers if the flag is `TERR`. `poll`: takes it, and the later handler entry finds nothing. `start` of another channel: untouched, since flags are per channel | discarded |
| Interrupt entry with no flag left | returns | returns. `INTPEND` then names channel 0, a ring's, and its flags. Rings always have their interrupt enabled, so such a flag is the handler's to serve | returns |

The driver writes only valid descriptors, so an invalid one means that memory was overwritten. The
hardware suspends such a channel and leaves it enabled, which is why the error path clears `ENABLE`
itself.

### Entry points × phases

| Call | `free` | `idle` | `running` | `stuck` |
| --- | --- | --- | --- | --- |
| `claim` | runs | takes another channel | takes another channel | takes another channel |
| `start` | assertion: not claimed | runs | assertion: the owner has not taken the result | `Timeout` |
| `poll` | assertion | `null` | takes a result, runs `on_done`, returns the result; or `null` | `null` |
| `trigger` | ignored, the channel is disabled | ignored | requests one beat | ignored |
| `stop` | assertion | returns | runs | runs again |
| `release` | assertion | runs | assertion: stop first | assertion |
| `interrupt` | returns | returns | services every pending channel | returns |

All calls work in the foreground, in an ISR and with interrupts masked. `stop` waits, but only for one
beat, and for one more of the driver's own after a bus error or in a descriptor fetch.

`trigger` can be used for one request at a time: the next one follows when the beat has started. A first
request goes to `CHSTATUS.PEND` at once and its bit in `SWTRIGCTRL` stays 0, so a `trigger` of another
channel can't cancel it. A bit of 1 is a request that came while one was pending, and a write of 0 clears
it (DS 20.8.8). `trigger` does not write such bits back. The hardware can take the request between the
read and the write, in a critical section too, and the 1 would then be a request that nobody made.

`has_enabled_channel` reads `ENABLE` of all 12 channels in one critical section, in any phase. It is true while a
transfer waits for triggers or moves beats, for a ring from `start` to `stop`, and for a channel that did not stop. A
channel that is claimed, or whose transfer has ended without anybody taking the result, does not count. Before the
first claim it returns false and reads nothing, since startup leaves the controller off.

`poll` returns the result that this call took. It belongs to the transfer that ended, even if `on_done`
has already started the next one. `null` means that this call took nothing: the transfer still runs, or
the handler was first. A driver with an `on_done` therefore calls `poll` to make progress and decides by
its own state, not by the returned value.

### Sequences

First `claim`: open the APB gate; clear `CTRL.DMAENABLE` and wait until it reads 0; software reset (it
needs both enables clear, DS 20.6.2.2); write the two section addresses, `QOSCTRL`, and `CTRL` with all
four levels; enable the interrupt line if the image has installed the handler. `DBGCTRL` keeps its reset
value. A wait that runs out is `Timeout`.

`start`, in one critical section: the steps of `stop`, since a reset is ignored while `ENABLE` is set and
the data sheet does not say that `ENABLE` is already clear when the completion flag is; write the base
descriptor; `CHCTRLB` with level, trigger and one beat per trigger;
interrupt enables if there is an `on_done`; then the enable. The descriptor's addresses are end addresses
when they increment (DS 20.6.2.7). `BLOCKACT` is `INT`, without which no completion flag is set (DS
20.8.22). A compiler barrier stands before the enable, and another before a buffer goes back to the
caller.

`stop`, in one critical section:

1. Clear `ENABLE` and wait until it reads 0. The current beat ends first (DS 20.6.3.6).
2. Read the flags. `TERR` sets `failed`: nobody else has to have seen this error.
3. If no channel is `failed` and `ACTIVE` names this one with `ABUSY` set, the DMAC still holds its descriptor (DS
   20.8.14). End that [with a transfer of the driver's own](#a-stop-in-a-descriptor-fetch).
4. Reset the channel. That clears a completion that came first.
5. If any channel is `failed`, recover. That transfer has the effect of step 3 too.

`interrupt` reads `INTPEND`, which names the lowest pending channel and its flags. In one critical section
per channel it clears those flags, updates the phase and calls `on_done`; for a ring it calls `on_half` after
the critical section. It repeats until no flag is set, at most 24 times, and then returns; the line stays
active if more work exists. So a fast channel that restarts itself cannot hold the CPU in one entry.

### The driver's own transfer

One word from `scratch[0]` to `scratch[1]` on channel 4, at level 3, with one software trigger. It first disables
and resets the channel, which can still run if an earlier attempt has timed out. Then it waits for `TCMPL` and
until `ACTIVE` does not name channel 4 with `ABUSY` set. All of it is inside the critical section that needs it.
Its software trigger can cancel a second `trigger` of another channel, as any other `trigger` can.

It has two users: a stop in a descriptor fetch, and the recovery from a bus error. Channel 4 belongs to nobody
else, so it is always free, and the DMAC always has to change to it.

### A stop in a descriptor fetch

The DMAC holds the descriptor of one channel, the active one. When it changes to another channel, it writes that
descriptor back if the block has not ended, and fetches the other one's: from the base section for a new block, and
from the write-back section for one that has begun (DS 20.6.2.5).
If a channel is disabled during its fetch, no beat moves, `ENABLE` reads 0 at once, and the channel stays the
active one with `ABUSY` set. A later write of `ENABLE`, the reset of the channel and time do not
change that. The next beat of any other channel does. The data sheet and the errata do not mention it.

By the data sheet `ABUSY` stands until the descriptor is written back (DS 20.8.14). On a board that write does not
come in this state, also not when another channel is served. But the DMAC still has the stopped channel as its active
one, and nothing says what it makes of the descriptor inside it when that channel starts again: a channel that is
granted twice in a row goes on with that one (DS 20.6.2.5). So `stop` does not return in this state. It gives the DMAC
another channel to serve. When that transfer is complete, the DMAC holds nothing of the stopped channel, whatever it
does with it.

This needs no other traffic, so it works for the only channel that is left, which is the case in which `ABUSY`
would stay for good. Other channels keep running and see one more beat at level 3. A DMAC that
hangs does not complete the transfer either, and that is a `Timeout`.

What does not do:

| Instead | Why not |
| --- | --- |
| wait for `ABUSY` | without another active channel it never ends |
| `ENABLE` alone, or no wait | `ENABLE` reads 0 while the DMAC still holds the descriptor. The next start would rest on behavior that no document states, and the state can last until the stop after it |
| the write-back descriptor | is already equal to what the DMAC holds, so it does not show the state |
| a beat on the stopped channel | a channel that is granted twice in a row goes on with the descriptor inside the DMAC (DS 20.6.2.5), which is the one of the old buffer |
| any idle channel | all can be running |
| reset of the DMAC, or `DMAENABLE` | ends or stops all other channels |

### After a bus error

The data sheet does not describe these two effects:

- `ACTIVE.ABUSY` stays set with the number of the failed channel, also after that channel has been disabled
  and reset. A wait for it would never end.
- The next transfer that the DMAC serves, on any channel, sets `TCMPL` without having copied anything. The one
  after it is right, and `ABUSY` is clear again.

So the recovery is [the driver's own transfer](#the-drivers-own-transfer), which nobody needs. This happens in the
critical section that found the error: in the handler, in `poll`, in `stop`, and in `start`, whose reset step
finds a `failed` that an earlier attempt left. A step that does not end leaves the channel `stuck` and `failed`
set. The next `start` of an `idle` channel tries again, and so does the next `stop` of a channel that is
`running` or `stuck`. `start` of a `stuck` channel returns `Timeout`, and `stop` of an `idle` one does nothing.

Between the error and the recovery another channel can be served, and then its transfer is the lost one. Its
flags look like those of a good transfer, so the driver decides by time:

| The other transfer completes | Its result |
| --- | --- |
| and is taken before anybody has handled the error | `bus_error`: a started channel has `TERR` set, or `failed` is set |
| before the recovery, and is taken after it | `bus_error`: the word of `scratch` arrived, so the recovery's transfer was not the lost one, and all running channels became `suspect` |
| after the recovery | `done`: the word did not arrive, so nothing else was lost |

The first two rows can also fail a transfer that is right, because the DMAC does not tell which one it lost.
The recovery finds out only about one error. If another one is found while `failed` is still set, all running
channels become `suspect` at once.
What this means for a ring is [below](#a-ring-and-a-bus-error).

The image installs `hal.dmac.interrupt` as `microzig_options.interrupts.DMAC`. A `Callback` is
built with `Callback.init`, which, like `claim_ring`, does not compile without the handler. Drivers that
only `poll` need no handler.

### Priorities

Level 3 is the highest (DS 20.6.2.4). Arbitration happens after every beat, so a channel waits for at most
the beat in progress plus the channels above it.

| Level | User | Why |
| --- | --- | --- |
| 3 | NeoPixel data | a gap of one byte time corrupts the frame; it runs for about 0.34 ms |
| 3 | the driver's own transfer | one word, and a critical section waits for it |
| 2 | rings: audio, both directions | a lost sample is heard; the deadline is one sample, 62 µs at 16 kHz, or one word of the microphone, 29 µs |
| 1 | SPI receive | bytes are lost when the buffer is full |
| 0 | SPI and UART transmit | a late byte only makes a gap |

Arbitration inside a level is static, lowest channel first. `QOSCTRL` is written as medium (2) for data,
descriptor fetch and write-back: levels 0 and 1 add a wait cycle to each SRAM access (DS 11.4.3). The
value is written because the data sheet gives two different reset values for the register (DS 20.8.7).

### Timing budget

| Quantity | Value | Source | Used in |
| --- | --- | --- | --- |
| Beats per block | 1 to 65535 | DS 20.10.2 | `InvalidLength`; the SPI driver splits longer transfers |
| `stop` | one beat, a few bus cycles | DS 20.6.3.6 | each wait is at most 1,000 reads, then `Timeout` |
| The driver's own transfer, at most one in a `stop` of a channel | the beat in progress and one at level 3 | arbitration after every beat; the lowest number goes first in a level (DS 20.6.2.4), so only rings at level 3 can be before it | four such waits, inside the critical section |
| Channel and controller reset | bus clock only | DS 20.6.2.2 | wait of 1,000 reads |
| Pending requests per channel | 1 | DS 20.6.2.6 | a SERCOM request is a level that stays until `DATA` is accessed, so none is lost (DS 26.6.4.1, 27.6.4.1) |
| Sleep | the DMAC runs in active and Idle 0 | DS 20.6.7 | a deeper sleep mode needs idle channels |
| Triggers of a ring | one in 20 µs, which `dma_self_test` uses, or slower | the DMAC keeps one trigger while a hand-over takes place | audio needs one in 29 µs |
| Interrupt entry delay | set by the longest critical section, 6 ms while flash erases a row | DS Table 37-45 | no driver may depend on a short delay for correctness |

The bound of 1,000 reads is a choice, far above the few cycles that the data sheet describes.

### Errata

| Item | Revisions | Handling |
| --- | --- | --- |
| 1.7.1 consecutive writes to `CRCDATAIN` | A to F | CRC not offered |
| 1.7.2 enabling a channel below an active linked channel | A to F | nothing is linked |
| 1.17.2, 1.16.22 a TC or TCC with a resynchronized event channel | A to J | only the DMAC uses the events of a [ring](#rings) |
| 1.16.4, 1.16.5 a set TCC flag starts a transfer at once | A; A to D | the driver that uses a TCC trigger clears the flag first |

## Rings

The DAC and the microphone need a stream without a gap. One-block transfers alone cannot give it: the next
one starts when a handler runs, up to 6 ms late, and only one request is kept meanwhile. A ring uses two
channels, one for each half of the buffer, and the event system lets the end of one block start the other
channel. So the hardware goes on by itself, and the CPU has the length of one half to work on the other and
to arm its channel again.

    channel 2n     half 0 --- end of block ---> event channel ---> starts channel 2n + 1
    channel 2n + 1 half 1 --- end of block ---> event channel ---> starts channel 2n

Each channel has the event input action `CBLOCK`: an armed channel moves nothing until its event comes, and
then one block (DS 20.6.3.4). Its descriptor gives an event at the end of the block (`EVOSEL` = `BLOCK`, DS
20.6.3.5), and links to nothing, so the channel disables itself. A software event starts the first half.

Linked descriptors would need one channel and no handler to go on. They do not work beside other channels: a
descriptor that the DMAC fetches for another channel sometimes ends up in the linked one, which then writes
to that channel's buffer. A stop can also meet the fetch of the next block, with the same effect as [in any other
fetch](#a-stop-in-a-descriptor-fetch). The errata of the SAMD21 name neither. The errata of Microchip's IEEE
802.15.4 Sub-GHz System-in-Package, whose controller is a SAM L21, have the first one for its DMAC
(reference 15670), with the pair of channels as the workaround. The quality of service (DS 20.8.7), the
arbitration levels and the time of a start do not avoid it. One channel that the CPU starts again at each
end would lose a sample whenever the handler is later than one trigger.

A ring needs the DMAC handler; there is no `poll`.

### Rules

- **Two rings, on channels 0 to 3.** Only these channels have event inputs and outputs (DS 20.8.19). Speaker and
  microphone of the Circuit Playground Express need one each. Channels 5 to 11 are for transfers of one block.
- **Rings are independent.** Nothing is linked, so ER 1.7.2 does not apply, and they start and stop in any
  order.
- **A channel is reset each time before it is armed.** A channel that has moved a block and is only enabled
  again does not always wait for its event: if a trigger comes at about the same time, it moves a beat at
  once, beside the other channel. The data sheet does not mention it. After a reset it waits in every case
  that was tried on the chip. So the handler resets the channel, writes `CHCTRLB` and the interrupt enables
  again, and enables it. The base descriptor stays as it is, since the DMAC clears `VALID` only in the
  write-back copy (DS 20.6.2.5).
- **The event channels run at the CPU clock** (`GCLK0`). With a slow one, the event reaches the other
  channel so late or lasts so long that blocks are doubled.
- **The ring stops before its trigger source does.** If a timer is stopped while a ring runs, the waiting
  channel can take one beat for a trigger that did not come. So an owner calls `Ring.stop` first. It starts
  the source last, so that the first trigger finds the ring ready.
- **`on_half` runs in the handler, outside the critical section.** It has up to a half's time of work, and
  masked interrupts that long would harm every other driver. The handlers of the drivers have one priority,
  and USB's a lower one, so `on_half` still delays them; its users keep it as short as their data allows and
  state the time. No foreground call can come between, since the foreground does not run.
- **A half belongs to its owner while `on_half` runs.** The handler arms the channel again only after
  `on_half` has returned. The DMAC can therefore never use a half that is being filled. An owner that works
  on the half later, as the microphone's `read` does, has until the other half ends, and checks that itself.
- **A late handler makes the stream pause, and the owner hears of it.** If the other half has ended when the
  handler has armed a channel, nothing runs, or this channel has just begun. The data sheet does not say
  whether the event of that end survives the reset of the channel that it is for. So the handler does not
  rely on it: it stops both channels, calls `on_half` for the other half too, and starts the ring again as
  `start` does, with the half that is due. Both halves then belong to their owner until the new start, and
  nothing is left for a later interrupt. The triggers of the time between are lost, and the next end has
  `paused`. A few beats can be lost although the handler came just in time; that is a pause too.
- **No end is missed.** A channel stops at its end and waits for the handler, so each flag stands for one
  end, and at most two are pending. Ends come in turn, so the handler takes the half that has to end next,
  not the lowest channel.
- **An end out of turn stops the ring** as a bus error does. It means that the hand-over does not work as
  described here, and nobody would know which half is whole.
- **An event that nobody took does not reach the next start.** A stop can come after one channel has ended
  and before the other one is armed. The board showed that nothing of it is left if both channels are reset
  before the events are routed and the channels armed, and `start` does that in this order.

### A ring and a bus error

A ring that gets a bus error on either channel stops both, recovers as [above](#after-a-bus-error), and
`on_half` gets `bus_error` once. The ring can start again at once.

An error on another channel can cost the ring one beat, or the rest of a half, and the flags of the ring do not
show it. So at each end the handler decides as it does for a transfer: if the lost transfer can be the ring's,
`on_half` gets `bus_error` in place of that end, and the ring stops. A half that `on_half` hears of is always
complete. The ring does not go on by itself, since nobody knows how many beats are missing, and the
halves of an audio stream would stay shifted against their buffers.

### Phases of a ring

The two channels of a ring always have the same phase.

| Phase | Hardware | Entered by | Left by | Owner of the transition |
| --- | --- | --- | --- | --- |
| `free` | channels disabled | reset, `release` | `claim_ring` | foreground |
| `idle` | channels disabled, flags clear | `claim_ring`, `stop`, an error | `start`, `release` | foreground |
| `running` | one channel moves beats, and the other one is armed; or one has ended and waits for the handler; or both have | `start` | `stop`, an error | foreground for `stop`, handler for an error |
| `stuck` | unknown | a `stop` or reset that timed out | `stop` succeeds | caller |

### Ownership in a ring

| Field | Written by | Read by | Guard |
| --- | --- | --- | --- |
| the two descriptors | `start`, while the ring is `idle` | DMAC, each time that the channel is armed | phase; critical section |
| `next_ends[2]`: the half that ends next | `start`, then the handler | handler | critical section |
| `paused[2]`: the half that ends next began after a pause | `start` clears it, the handler sets it when it starts the ring again, and clears it at the next end | handler | critical section |
| `on_half`, level and trigger of each ring | `start`, while the ring is `idle` | handler, which copies `on_half` before it calls it, and sets level and trigger each time that it arms a channel | phase |
| the ended half | its owner, from `on_half` until it returns | DMAC afterwards | the handler arms the channel after that |
| event channels 1 to 4 and the event users of DMAC channels 0 to 3 | `start`, and the handler after a pause | event system | the event channels are the ring's alone (`hal/events.zig` says who has which, and which one starts which DMAC channel); one write of 16 bits to `USER`, or of 32 bits to `CHANNEL`, selects and sets the register |
| clocks of these event channels | the first `claim_ring` of each ring connects them. They stay connected, since nobody else can use these channels | event system | the owners in [`hal.clocks`](samd21.md) |
| `EVSYS.CTRL` | `claim_ring` sets `GCLKREQ`, and nobody clears it | event system | critical section. Nobody resets the event system, since the infrared receiver uses it too |

### Events × phases of a ring

| Event | `free`, `idle` | `running` | `stuck` |
| --- | --- | --- | --- |
| Block end (`TCMPL`) in turn | impossible | clear the flag, call `on_half`, reset and arm the channel, look at the other one's flag | discarded |
| Both blocks have ended | impossible | the one in turn first, also if `INTPEND` names the other one; then the other one, and a new start, in the same pass | discarded |
| Block end out of turn | impossible | stop, `on_half` gets `bus_error` once | discarded |
| Block end when a beat may be lost to a bus error on another channel | impossible | stop, recover if that error has been seen, `on_half` gets `bus_error` once | discarded |
| Block end while a critical section is held | n/a | stays pending. If the section is `stop`'s, it is discarded | discarded |
| End of the other half before this one is armed, or in the cycles until the handler looks | n/a | the same | discarded |
| Block end during `on_half` | n/a | the same, since this half is not armed yet | n/a |
| Event for a channel that is not armed | nothing: the next `start` resets both channels first | nothing: the ring starts again, see above | nothing |
| `TERR` on either channel | impossible | stop both, recover, to `idle`, `on_half` gets `bus_error` once. If a step fails, to `stuck`, with the same call | noted in `failed`, so that the next `stop` recovers |
| `TERR` and `TCMPL` at once | impossible | `TERR` decides | discarded |

### Entry points × phases of a ring

| Call | `free` | `idle` | `running` | `stuck` |
| --- | --- | --- | --- | --- |
| `claim_ring` | runs | takes the other ring, or `NoChannel` | same | same |
| `start` | assertion | runs | assertion | `Timeout` |
| `stop` | assertion | returns | runs | runs again |
| `release` | assertion | runs | assertion | assertion |

No call comes from `on_half`, or from an ISR that can interrupt the DMAC handler. The handler can then rely
on the ring's phase between its critical sections. The drivers of this port give all handlers one
priority, and USB's a lower one.

### Sequences of a ring

`claim_ring`: the steps of the first `claim`, if it is that; open the gate of the event system; if they are
not connected yet, connect the clocks of the ring's two event channels to `GCLK0`; set `GCLKREQ`, without
which a software event does nothing (DS 24.6.2.9). An error of a clock leaves the ring `free`, and the next
`claim_ring` tries again.

`start`, in one critical section:

1. Stop both channels as `stop` does.
2. Write both descriptors.
3. Route the events, for each channel first the user and then the event channel (DS 24.6.2.3): the block end
   of the one channel, rising edge, resynchronized path. That path is the only one that the inputs of the
   DMAC have (DS Table 24-2).
4. Arm both channels: `CHCTRLB` with level, trigger, one beat per trigger, `CBLOCK`, event input and output;
   the interrupt enables; the enable.
5. Give a software event on the event channel that starts channel 2n: a write of 16 bits, with the channel's
   number and `SWEVT` (DS 24.8.2). A write of all 32 bits would also change the route.

The end of a block, in the handler:

1. In a critical section: read the flags, decide between an end, an end out of turn and an error, and clear the
   flag. Take `paused`, and turn `next_ends`.
2. Call `on_half` with interrupts enabled.
3. In a second critical section: wait until `ENABLE` is clear, reset the channel, wait for the reset, and
   arm it. It needs no wait for the write-back, since this channel's block is over. Then read the flags of
   the other channel. If its block has not ended, or has an error flag, that is all; an error is served in
   its turn.
4. If its block has ended, the stream has paused. In the same section, stop both channels as `stop` does,
   but leave the ring `running`. Then call `on_half` for the other half, with interrupts enabled.
5. In a third critical section, do steps 3 to 5 of `start`, but give the software event to the channel of
   the half that is due, which is the one of step 3. Set `next_ends` to it, set `paused`, and
   clear the `suspect` and set the `started` of both channels. The descriptors are still those of
   `start`. If step 4 had to recover, a beat may be lost, and the ring does not go on.

`on_half` gets `bus_error`, and steps 4 and 5 do not go on, if a wait does not end (the ring is then
`stuck`), or if step 4 finds that a beat may be lost to a [bus error](#a-ring-and-a-bus-error) (the ring is
then `idle`). The other half's end is then discarded.

`stop`, in one critical section: steps 1 to 4 of a channel's `stop` for both channels, the armed one first,
so that the end of the other one starts nothing; then recover from a bus error if there was one. If one
channel does not stop, the other one is still tried.

### Costs

A ring takes two channels and two event channels of the twelve. `claim` has seven channels, since the driver
keeps one; the drivers of the Circuit Playground Express together use fewer. The CPU has to arm a channel in
every half, so a ring does not run while interrupts are masked for longer than a half. The handler's bound of
24 results per entry holds for rings too.

## Prior art

- `port/wch/ch32v/src/hals/dma.zig` and `peripheral_dma.zig`: an owner per channel, a reservation before
  use, and waits with a deadline. Reused. There the hardware fixes the channel of each peripheral; here
  any channel takes any trigger, so claims are dynamic, as `claim_unused_channel` in
  `port/raspberrypi/rp2xxx/src/hal/dma.zig`.
- `port/wch/ch32v/src/hals/dma_bounds.zig`: checks on address, count and size as pure functions.
- [ESP32-S31 peripherals](esp32-s31-peripherals.md): one terminal result per accepted transfer, and no
  register access before ownership is checked.
- Microchip's Harmony library (`plib_dmac`) saves and restores `CHID` in every function without masking
  interrupts. Adafruit's `ZeroDMA` masks interrupts around `CHID` and gives out channels from 0 upward.
  `atsamd-rs` checks buffers and channels at compile time and leaves flag handling to the application
  unless its async mode is used. This design adds bounded stops.
- None of these, nor Microchip's ASF, Zephyr, NuttX and CircuitPython, looks at `ACTIVE.ABUSY` when it stops a
  channel. They clear `ENABLE`, and Harmony and `atsamd-rs` wait until it reads 0. So they start a channel again
  while the DMAC may still hold its old descriptor. This driver does not rely on that being harmless.

## Shared patterns

- [Interrupt handling](interrupts.md): the image installs the handler; the driver checks it at compile time.
- [SAMD21 startup](samd21.md): bus gates, critical sections and rates. An image that starts without a reset
  could inherit running channels that write to its RAM, so startup step 2a clears
  `CTRL.DMAENABLE` and waits, bounded, until it reads 0. RAM is already initialized then, so an image that
  hands over must still stop its own transfers first.

## Evidence

Host tests in `hal/dmac_rules.zig` and `hal/dmac_tests.zig`, over a register model that applies `CHID`
selection, flag clearing, enable protection, both effects of a bus error, and a descriptor that stays in the DMAC
if its channel is disabled in the fetch, and is written back when another channel is served, which is the worst that
the data sheet allows:

- descriptor words and end addresses for each beat size and increment, and lengths 0, 1, 65535 and 65536;
- claims until no channel is left, and after a release;
- `has_enabled_channel` before the first claim, for every channel over a transfer, after a `stop` that failed, and for
  each ring over its halves;
- a completion that arrives before, inside and after `poll`, `stop` and `start` of the same and of another
  channel gives exactly one result and one `on_done`;
- `on_done` that starts its own channel, from the handler and from `poll`;
- an ISR that starts a transfer between any two foreground register accesses;
- `stop` with an enable bit that never clears, then a successful retry; the same for the reset in `start`;
- `stop` of a channel and of a ring in the fetch, after each number of beats and in each half, with no other channel,
  beside one that runs, and with a bus error at the same time; a start right after it, whose descriptor
  and buffer stay its own; a pause of a ring that stops the channel in its fetch; a DMAC that does not serve the driver's
  own transfer, which gives `Timeout`, and a later `stop` that succeeds;
- a bus error found by the handler, by `poll` and by `stop`, with a copy after it on the same and on another
  channel; a transfer on another channel that is lost before, during or after each of these is never `done`;
- a recovery whose transfer does not complete: the channel is stuck, the others' results are doubtful, and a
  later `stop` recovers;
- rings beside bus errors: an error on a channel, found by `poll`, by `stop` or by the handler, while a ring
  loses a beat or a half before, during or after that; an error on either channel of a ring while the other
  ring and an ordinary channel run. No half with a lost beat counts as ended, and everything works after the
  recovery;
- rings, on a model that has event channels, in which a channel that is enabled again without a reset moves
  a beat at the next trigger, and an event for a channel that is not armed is kept or dropped, as the test
  chooses: the descriptors and event routes of each direction; an end between any two register accesses of
  `start`, `stop` and the handler; both blocks ended before the handler; an end during `on_half`; an end out
  of turn; a stop with both kinds of event, and a start after it; an error in either half, also while the
  ring starts again after a pause; a wait that does not end; both rings started and stopped in each order,
  beside ordinary channels; a clock that is taken.

On the board, without wiring (`dma_self_test`). It has passed on a Circuit
Playground Express with silicon revision D:

- memory to memory by software trigger, with guard bytes, for every channel and beat size;
- `stop` before the first beat, between two triggers and in the middle of a block, each followed by a
  complete transfer on the same channel with other buffers and another length. After the stop the
  first destination no longer changes;
- the cycles from a software trigger to the new value in memory, and whether a request that stays active
  is taken again after each beat;
- a trigger that is already active when the channel is enabled (SERCOM data register empty) starts the
  transfer. The data sheet describes the request as a level but does not state this case;
- a ring in each direction, paced by a timer, with a value for each beat, so that a beat that is missing,
  double or in a wrong place shows;
- the number of its beats against the number of triggers, from a second timer that runs with the first one,
  while ordinary channels start, end and stop at random times. None may be missing or too many;
- a stop at a random time and a new start, many times: the first half begins with its first beat;
- stops of a ring and of a channel around the fetch of their descriptor, which follows the last beat of another channel,
  in steps of single cycles and with nothing else running: each ends, the DMAC no longer names the channel as active,
  nothing is written afterwards, and the next start is right;
- interrupts masked for longer than a half, and until just before or after the end of a half: the ring goes
  on, the half that began late has `paused` when it ends, no other one has, and no half is mixed;
- both rings at once, started and stopped in each order;
- last, a transfer to an address without memory gives `bus_error`, by `poll` and by the interrupt. After it a
  copy is right on the same channel and on another one, and so is a transfer of another channel that the error
  interrupts. A transfer that the DMAC serves before anybody handles the error is not `done` unless its data
  is there. A ring that runs beside the error goes on or reports the error, a ring that writes to that address
  reports it, and after both the ring moves its two halves again.

## Open questions

- Board, rings: whether a ring loses one beat or the rest of a half to a bus error. The driver does not depend on it.
- The cost of one beat in bus cycles is not in the data sheet. The self-test bounds it with SysTick, and
  the NeoPixel margin in [`samd21-sercom.md`](samd21-sercom.md) is then checked against it.
