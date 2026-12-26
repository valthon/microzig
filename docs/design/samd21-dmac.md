# SAMD21 DMA controller

Covers: port/microchip/samd21/src/hal/dmac.zig, port/microchip/samd21/src/hal/dmac_rules.zig, port/microchip/samd21/src/hal/clocks.zig, examples/microchip/samd21/src/dma_self_test.zig

Citations are those of [`samd21.md`](samd21.md): "DS" is the data sheet DS40001882L, "ER" the silicon
errata DS80000760M. The ATSAMD21G18A is device variant A, so where the data sheet has one table per
variant, the table for variant A is cited.

## Purpose

One owner for the 12 DMAC channels, so that drivers such as the serial ones
([`samd21-sercom.md`](samd21-sercom.md)) move data without the CPU. It hands out channels, starts and stops
transfers of one block, and reports each end once.

It does not offer the number of beats left after a stop, linked descriptors, the CRC engine (ER 1.7.1; no user), event inputs and outputs, or
suspend and resume. The first audio driver needs linked descriptors and adds them to this design,
together with the channel order that ER 1.7.2 then requires.

## Code map

In `port/microchip/samd21/src/hal/dmac.zig`:

- `claim() error{ NoChannel, Timeout }!Channel`; `Channel.release`.
- `Channel.start(Transfer) error{ InvalidLength, Timeout }!void`: one block.
- `Channel.trigger()`: requests one beat of a transfer with the software trigger.
- `Channel.poll() ?Result`, with `Result` `done` or `bus_error`.
- `Channel.stop() error{Timeout}!void`: ends a transfer early and discards its result.
- `Transfer`: source, destination, beat size, count, trigger, priority, `on_done`, which is a
  `Callback`: a function and its context.
- `interrupt`: the DMAC handler.
- `Controller(Io)`: the channel state machine. `Io` makes the register accesses, so that the host tests
  run it on a model.
- `hal/dmac_rules.zig`: descriptor encoding, end addresses and channel choice. Pure, so it is tested on
  the host.

## Invariants

- **The HAL is the only user of the DMAC.** It is one block with one `CHID` selector, one interrupt line and
  two memory sections. The state is a file-level singleton with a fixed 12 channels.
- **`CHID` is used only with interrupts masked.** Every `CH*` register belongs to the channel that `CHID`
  selects (DS 20.8.17). The write of `CHID` and the accesses that depend on it are one critical section, in
  the foreground and in every ISR, so a preempting ISR can never redirect an access.
- **No transfer uses links.** `DESCADDR` is always zero, so ER 1.7.2, an error of channels with linked
  descriptors, cannot occur. `claim` gives out the highest free channel. This keeps the low numbers free for
  linked channels, which that erratum wants below all others.
- **Descriptors are static.** `BASEADDR` and `WRBADDR` point to two arrays of 12 descriptors in SRAM,
  384 bytes, aligned to 16. The data sheet asks for 64-bit alignment (DS 20.8.15, 20.8.16, 20.10.5) and
  16 meets it.
- **Buffers belong to the DMAC from `start` until a result or `stop`.** Beat-sized alignment is checked.
- **The DMAC reaches SRAM and the peripherals on bridge C, and it reads flash.** An access to a register of
  `PORT`, `PM` or `NVMCTRL`, which are on bridges A and B, is a bus error. The data sheet
  mentions it only in its history of changes (DS 48.12).
  So a transfer can't sample or drive pins; a timer, a SERCOM or a converter has to be between.
- **Each start gives one result, and the result is acted on where it is taken.** Taking the flag, the
  change of phase and the call of `on_done` are one critical section, in the handler and in `poll`. No
  context can therefore see a channel that has ended while its owner does not know it yet.
- **`on_done` runs with interrupts masked.** It is short: it may change its driver's state, write a few
  registers and start the same or another channel. Longer work is left to a flag.
- **Every handler exit clears what it found.** Only `TCMPL` and `TERR` are ever enabled, and only for a
  transfer with an `on_done`. The handler clears each flag it reads before it acts, and the reset of a
  channel clears the enables.
- **`start` never waits for data.** A caller that waits uses `poll` with its own deadline.
- **`done` means that the data was copied.** After a bus error the DMAC loses a transfer
  ([below](#after-a-bus-error)). The owner of a transfer that can be the lost one gets `bus_error`.

## Design tables

### Phases of a channel

| Phase | Hardware | Entered by | Left by | Owner of the transition |
| --- | --- | --- | --- | --- |
| `free` | channel disabled | reset, `release` | `claim` | foreground |
| `idle` | channel disabled, flags clear | `claim`, a result, `stop` | `start`, `release` | foreground or `on_done` |
| `running` | enabled; waits for triggers and moves beats | `start` | block end, error, `stop` | whoever takes the flag first in a critical section |
| `stuck` | unknown | `stop`, the reset in `start` or the recovery from a bus error timed out | `stop` succeeds | caller |

### Ownership

| Field | Written by | Read by | Guard |
| --- | --- | --- | --- |
| `phase[12]` | all contexts | all contexts | critical section |
| `on_done[12]`, `context[12]` | `start` | handler, `poll` | critical section |
| `started`: a bit for each channel that can have an error flag | `start` sets it; a result and `stop` clear it | the search for an unhandled error | critical section |
| `failed`: the channel with the last bus error, until a transfer has been lost to it | whoever finds the error flag; the recovery clears it | every result, `start`, `stop` | critical section |
| `suspect[12]`: transfers that ran while one was lost | the recovery; `start` clears its own | every result | critical section |
| `scratch`: source and destination of the recovery's transfer | the recovery, the DMAC | the recovery | critical section |
| base descriptor `n` | `start` and the recovery, while `n` is disabled | DMAC | channel phase |
| write-back descriptor `n` | the DMAC while `n` runs | DMAC | channel phase |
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
| Interrupt entry with no flag left | returns | returns. `INTPEND` then names channel 0; if that channel runs without an `on_done`, its flags are left for its owner's `poll` | returns |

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
beat, and after a bus error for one more.

`trigger` can be used for one request at a time: the next one follows when the beat has started. A first
request goes to `CHSTATUS.PEND` at once and its bit in `SWTRIGCTRL` stays 0, so a `trigger` of another
channel can't cancel it. A bit of 1 is a request that came while one was pending, and a write of 0 clears
it (DS 20.8.8). `trigger` does not write such bits back. The hardware can take the request between the
read and the write, in a critical section too, and the 1 would then be a request that nobody made.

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
3. Unless this channel is `failed`, wait until `ACTIVE` does not name it with `ABUSY` set, so that the
   hardware has written its descriptor back (DS 20.8.14).
4. Reset the channel. That clears a completion that came first.
5. If any channel is `failed`, recover.

`interrupt` reads `INTPEND`, which names the lowest pending channel and its flags. In one critical section
per channel it clears those flags, updates the phase and calls `on_done`. It repeats until no flag is set,
at most 24 times, and then returns; the line stays active if more work exists. So a fast channel that
restarts itself cannot hold the CPU in one entry.

### After a bus error

The data sheet does not describe these two effects:

- `ACTIVE.ABUSY` stays set with the number of the failed channel, also after that channel has been disabled
  and reset. A wait for it would never end.
- The next transfer that the DMAC serves, on any channel, sets `TCMPL` without having copied anything. The one
  after it is right, and `ABUSY` is clear again.

So the recovery runs a transfer that nobody needs. It is one word from `scratch[0]` to `scratch[1]` on the
channel that is being stopped, which is disabled and has no owner's transfer at that time, at level 3, with one
software trigger. It waits for `TCMPL` and for the write-back, and resets the channel. This happens in the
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
The recovery's software trigger can cancel a second `trigger` of another channel, as any other `trigger` can.

The image installs `hal.dmac.interrupt` as `microzig_options.interrupts.DMAC`. A `Callback` is
built with `Callback.init`, which does not compile without the handler. Drivers that only `poll` need no
handler.

### Priorities

Level 3 is the highest (DS 20.6.2.4). Arbitration happens after every beat, so a channel waits for at most
the beat in progress plus the channels above it.

| Level | User | Why |
| --- | --- | --- |
| 3 | NeoPixel data | a gap of one byte time corrupts the frame; it runs for about 0.34 ms |
| 2 | kept for audio, both directions | a lost sample is heard; the deadline is one sample, 62 µs at 16 kHz |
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
| Recovery from a bus error | one beat at level 3 | arbitration after every beat | the same; inside the critical section |
| Channel and controller reset | bus clock only | DS 20.6.2.2 | wait of 1,000 reads |
| Pending requests per channel | 1 | DS 20.6.2.6 | a SERCOM request is a level that stays until `DATA` is accessed, so none is lost (DS 26.6.4.1, 27.6.4.1) |
| Sleep | the DMAC runs in active and Idle 0 | DS 20.6.7 | a deeper sleep mode needs idle channels |
| Interrupt entry delay | set by the longest critical section, 6 ms while flash erases a row | DS Table 37-45 | no driver may depend on a short delay for correctness |

The bound of 1,000 reads is a choice, far above the few cycles that the data sheet describes.

### Errata

| Item | Revisions | Handling |
| --- | --- | --- |
| 1.7.1 consecutive writes to `CRCDATAIN` | A to F | CRC not offered |
| 1.7.2 enabling a channel below an active linked channel | A to F | no linked channels. The design that adds them brings the order rule |
| 1.16.4, 1.16.5 a set TCC flag starts a transfer at once | A; A to D | the driver that uses a TCC trigger clears the flag first; none here does |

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

## Shared patterns

- [Interrupt handling](interrupts.md): the image installs the handler; the driver checks it at compile time.
- [SAMD21 startup](samd21.md): bus gates, critical sections and rates. An image that starts without a reset
  could inherit running channels that write to its RAM, so startup step 2a clears
  `CTRL.DMAENABLE` and waits, bounded, until it reads 0. RAM is already initialized then, so an image that
  hands over must still stop its own transfers first.

## Evidence

Host tests in `hal/dmac_rules.zig` and `hal/dmac_tests.zig`, over a register model that applies `CHID`
selection, flag clearing, enable protection and both effects of a bus error:

- descriptor words and end addresses for each beat size and increment, and lengths 0, 1, 65535 and 65536;
- claims until no channel is left, and after a release;
- a completion that arrives before, inside and after `poll`, `stop` and `start` of the same and of another
  channel gives exactly one result and one `on_done`;
- `on_done` that starts its own channel, from the handler and from `poll`;
- an ISR that starts a transfer between any two foreground register accesses;
- `stop` with an enable bit that never clears, then a successful retry; the same for the reset in `start`;
- a bus error found by the handler, by `poll` and by `stop`, with a copy after it on the same and on another
  channel; a transfer on another channel that is lost before, during or after each of these is never `done`;
- a recovery whose transfer does not complete: the channel is stuck, the others' results are doubtful, and a
  later `stop` recovers.

On the board, without wiring (`dma_self_test`). The section with the bus errors has not run on hardware in
this form:

- memory to memory by software trigger, with guard bytes, for every channel and beat size;
- `stop` before the first beat, between two triggers and in the middle of a block, each followed by a
  complete transfer on the same channel with other buffers and another length. After the stop the
  first destination no longer changes;
- the cycles from a software trigger to the new value in memory, and whether a request that stays active
  is taken again after each beat;
- a trigger that is already active when the channel is enabled (SERCOM data register empty) starts the
  transfer. The data sheet describes the request as a level but does not state this case;
- last, a transfer to an address without memory gives `bus_error`, by `poll` and by the interrupt. After it a
  copy is right on the same channel and on another one, and so is a transfer of another channel that the error
  interrupts. A transfer that the DMAC serves before anybody handles the error is not `done` unless its data
  is there.

## Open questions

- The cost of one beat in bus cycles is not in the data sheet. The self-test bounds it with SysTick, and
  the NeoPixel margin in [`samd21-sercom.md`](samd21-sercom.md) is then checked against it.
