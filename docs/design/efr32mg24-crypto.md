# EFR32MG24 crypto hardware

Covers: port/silabs/efr32/src/hal/se.zig, port/silabs/efr32/src/hal/se_sequence.zig, port/silabs/efr32/src/hal/sha256.zig, port/silabs/efr32/src/hal/radioaes.zig, port/silabs/efr32/src/hal/radioaes_sequence.zig, port/silabs/efr32/src/hal/smp_crypto.zig, port/silabs/efr32/src/hal/atomic.zig, examples/silabs/efr32/src/crypto_selftest.zig, examples/silabs/efr32/src/rail_engines_selftest.zig

Status: the drivers and the `SMP_Crypto` provider are implemented and pass their self-tests on a board. The OpenThread
and Zigbee adapters and the hooks of the power driver are designs.

## Purpose

[Phase 4](efr32mg24.md) gives the consumers in this repository random numbers, SHA-256, P-256, AES-128 blocks
and the CCM of Bluetooth LE packets from hardware. The chip has two engines for this:

| Engine | Reached through | Used for |
| --- | --- | --- |
| Secure Engine (SE), a second processor | SEMAILBOX, one command at a time | random numbers, SHA-256, P-256 |
| RADIOAES | its own registers and DMA | AES-128 blocks, CCM of Bluetooth LE packets |

**The HAL sends every AES block to RADIOAES.** It takes about 6 µs there. The shortest mailbox command takes
about 0.2 ms (see [Timing](#timing-budget)), and the mailbox cannot be used from a radio callback. Consumers
with their own software AES, such as OpenThread's glue, may still use that after an error.

RM is the *EFR32xG24 Reference Manual* rev. 1.1, DS the *EFR32MG24 Wireless SoC Data Sheet* rev. 1.2, ER the
*EFR32MG24 Errata* rev. 0.9. SDK file names refer to the Simplicity SDK 2026.12.0 and are Zlib sources:
`sli_se_manager_mailbox.c`, `sl_se_manager_*.c` and their headers under `se_manager`, and `sl_protocol_crypto`
for RADIOAES. RM describes the mailbox FIFO but not the commands, and only lists the RADIOAES registers. For
both, the SDK is the source. "Measured" means measured on the XIAO MG24 at 78 MHz.

### Scope

| Left out | Why | Would change it |
| --- | --- | --- |
| Mailbox AES: ECB, CCM, GCM, CMAC | Consumers ask for single blocks. SMP builds CMAC from blocks and 802.15.4 builds CCM\* | a consumer with payloads of kilobytes |
| Mailbox ECDSA sign and verify | OpenThread signs and verifies through Mbed TLS, which reaches the hardware as a point multiplication. Nothing else signs | a direct ECDSA consumer |
| Mailbox EC-JPAKE, HMAC, HKDF, PBKDF2 | Mbed TLS and std compute these from hashes and multiplications | a provider interface that takes them whole |
| SHA-1, SHA-384, SHA-512, other curves, ChaCha20 | no consumer | a consumer |
| Key storage and wrapping, attestation, secure debug, OTP, tamper configuration, SE firmware update | outside this phase. Several cannot be undone | a separate design |

## Code map

- `port/silabs/efr32/src/hal/se.zig`: the only owner of SEMAILBOX. `init`, `random`, `std_random`,
  `sha256_blocks`, `p256_multiply`, the job calls `start_key_pair`, `start_multiply`, `poll`, `cancel`, and
  `settle` and `settle_until` for the flash and power drivers.
- `hal/se_sequence.zig`: the command enum, message layout, response classes, phases, retry and limits, over a
  register model on the host.
- `hal/sha256.zig`: `compress`, which picks the SE or software, and the std-shaped `Sha256`.
- `hal/radioaes.zig`, `radioaes_sequence.zig`: the only owner of RADIOAES. `init(seed)`, `encrypt_block`,
  `ccm_ble` for the [Bluetooth driver](efr32-ble.md) with its limit `packet_budget`, `quiet` for the power driver,
  and `Cipher` for `drivers/src/ieee802154/ccm.zig`.
- `hal/smp_crypto.zig`: the `SMP_Crypto` provider over both.
- `hal/atomic.zig`: the masked section `mask_interrupts` and its fixed level, moved out of
  `hal/radio/platform.zig` so that an image without the radio has it too. `hal.radio.mask_interrupts` stays as
  an alias.
- `hal/ownership.zig`, `hal/clocks.zig`: the claims `SEMAILBOX` and `RADIOAES`, the gates `semailbox` and
  `radioaes`.
- `hal/flash.zig`: calls `se.settle` or `se.settle_until` before an erase or a program, in images that claim the
  mailbox.
- `examples/silabs/efr32/src/crypto_selftest.zig`: the board image. Its vectors and the order of its resets are in
  `crypto_selftest_plan.zig`, which has host tests.
- `examples/silabs/efr32/src/rail_engines_selftest.zig`: the [check of RAIL](#rail-and-the-engines). Its watch over
  register ranges is `address_watch.zig`, which has host tests.

## Invariants

- **Unused means untouched.** An image that does not claim an engine contains none of its code and never opens
  its clock.
- **A closed list of commands.** `se_sequence.zig` has an enum with the commands of [the table
  below](#commands), and `se.zig` has no entry point that takes a command word. The same mailbox writes OTP, locks
  the debug port and erases the device (SDK `sli_se_manager_mailbox.h`), and some of that is permanent. A host
  test checks the whole enum.
- **One command outstanding.** The next one is sent only after the response of the last one has been read,
  also after a time limit. A response carries no name, so this order is what ties it to its command.
- **The engines read and write only static memory of their driver.** Messages, keys, points, hash input and
  results are staged there. No address of a caller reaches hardware, so nothing is borrowed after a return, on
  any path.
- **Every wait has a time limit.** An iteration limit backs each one that spins, also `settle`, in case its clock
  stands still. A debugger that detaches stops the cycle counter. A response that is already visible wins over the
  limit.
- **A late engine is waited out, not declared dead.** Neither engine has a documented cancel. After a missed
  limit the driver sends nothing new and does not reuse the memory of that command until the engine has
  finished. Then it works again.
- **An engine that may still write keeps its RAM.** No sleep that loses the static memory begins before that
  ([Sleep and flash](#sleep-and-flash)).
- **These drivers are the only users of both engines.** [RAIL](#rail-and-the-engines) is held to that too.
- **No weak answer.** A failed random request gives an error and zeroes, never software randomness. A failed
  multiplication gives no point. A hash has one right value, so software may compute it instead.
- **The mailbox is for foreground code with interrupts enabled.** RADIOAES is for radio callbacks and
  foreground code.
- **Secrets are wiped** from staging before the call that ends their use returns, on success and on error. The
  one exception is the output of a [late command](#late-commands), which does not exist yet at that point.

## Bus security

SEMAILBOX stays on its Secure alias and RADIOAES moves to its Non-secure alias, as startup already arranges
([efr32mg24.md](efr32mg24.md), startup step 3). This phase adds no SMU write.

Both engines also read and write RAM as bus managers. All flash and RAM that an image uses is Secure with the
reset region boundaries (RM §10.3.7, §10.5.18–21), and a Non-secure manager that touches a Secure address has
its write dropped, reads zero and raises an SMU fault (RM §10.3.3, §10.3.9). RADIOAES resets to Secure (RM
§10.5.13). So does the SE's manager `SMU_BMPUSATD0.SEEXTDMA` (measured), although RM §10.5.13 prints a reset
value of 0 for it. The SDK's TrustZone startup leaves the bit alone too (`sli_tz_secure_main.c`). With the bit
clear, a command raises an SMU fault and gets no answer, and the mailbox stays dead until a chip reset
(measured). An SMU fault panics, as for every other driver. The self-test checks the bit.

## RAIL and the engines

**An image may combine RAIL with these drivers only if RAIL uses neither engine itself.** The drivers have no
arbitration with it. The [masked section](#operation) keeps RAIL's code away from a running block, but would not
help against an operation that RAIL left running, or against a radio sequencer that uses the engine.

The SDK's sources do not settle this. The library calls no function of the SE Manager or of
`sl_protocol_crypto`: neither is among its undefined symbols. Its public headers name AES only for Bluetooth
Classic (`sl_rail_btc.h`). None of this excludes a direct register access.

So a board test in a RAIL image has to pass before the 802.15.4 driver uses RADIOAES:

- **No access by the CPU.** Run RAIL through init, calibration, receive, transmit, automatic ACK, CCA, energy scan
  and idle, while nothing else uses the engines. No instruction, in the library or in its handlers, reads or
  writes a register of RADIOAES or SEMAILBOX, in either Security alias.
- **Right answers.** In the same states AES known answers are right in the foreground and in RAIL's callback, P-256
  jobs give right results, and no response appears that the driver did not cause.

`rail_engines_selftest` does this for every state that needs no other radio. Automatic ACKs and the reception of
a peer's frames belong to the tests of the 802.15.4 driver.

**The watch** uses the comparators of the CPU's DWT unit. The numbers are those of the *Armv8-M Architecture
Reference Manual*, DDI 0553B.z.

| Rule | Source |
| --- | --- |
| Comparator n with `MATCH` = 0b0100 (Data Address, reads and writes) and n + 1 with 0b0111 (Data Address Limit) match every access with a byte in the range, both ends included | §B14.2.3 RLDGR, §D1.2.64 |
| `ACTION` = 0b00 for both: a match only sets `MATCHED`, without a debug event or trace packet | §B14.2.3 RPSBJ |
| `MATCHED` stays set until `DWT_FUNCTIONn` is read, so an access that is undone later still shows. It is defined for comparator n, not for the limit, and unknown after a cold reset: read it once after the setup | §D1.2.64 |
| `ID` bit 3 of comparator n and bit 4 of n + 1 say that the pair supports this. `DWT_CTRL.NUMCOMP` is the number of comparators | §D1.2.64, §D1.2.58 |
| Nothing matches while `DEMCR.TRCENA` is clear, or if noninvasive debug of the Secure state is not allowed | §B14.2.2, §D1.2.37 |
| A match is visible to a read of `MATCHED` after a DSB | §B14.2.6 RTHHR |
| Accesses of a debug probe do not match | §B14.2.6 RVJTK |

The ranges reach from the first register to the next peripheral, 0x4400_0000 to 0x4400_7fff and 0x4c00_0000 to
0x4cff_ffff (RM §4.2.4.1), so they include the SET, CLR and TGL aliases. Bit 28 selects the Security alias. Four
comparators watch two ranges, and a Cortex-M33 may have no more. So each state runs once with the aliases that the
drivers use and once with the others. RAIL initializes once per boot, so the image watches `init` in two boots.

A probe that detaches clears `TRCENA`. The image sets it for each watch, and afterwards checks it and all four
comparators. Then it reads one status register in each range, and each read must show in its own range alone. So
a watch that could not have seen an access fails the test.

**The watch covers the CPU only.** The radio's own sequencer is another bus manager, and the DWT does not see its
accesses. For those the known answers are the only evidence: they show that it does not disturb a running
operation, not that it never uses an engine.

RAIL's own mailbox, HOSTMAILBOX, is a different block (RM §4.2.4.1). If the test fails, phase 5 starts with a
design for sharing the engine.

## Secure Engine mailbox

### Message

| Step | Action | Source |
| --- | --- | --- |
| 1 | Open `CMU_CLKEN1.SEMAILBOXHOST`, then DSB and ISB. Done once in `init`. Reading a gated register is a bus fault | RM §4.2.1.2, §8.5.11 |
| 2 | Read and drop responses while `RX_STATUS.RXINT` is set, at most 64 times, the depth of the FIFO. No command is outstanding here, so there should be none; the self-test counts them | RM §11.3 |
| 3 | Fill the staging block and the descriptors | |
| 4 | Look once at `TX_STATUS.TXINT`: room for 16 words. If it is clear, send nothing | RM §11.3.1; a write to a full FIFO stalls the CPU |
| 5 | Mark the mailbox `busy`, then DSB, so that the SE sees the block and a handler sees the mark. Write `TX_HEADER` = 4 × (4 + parameters), counting the header itself. Then write to `FIFO` the command word, the address of the first input descriptor, the address of the first output descriptor and the parameters | the SE reads RAM by itself; `sli_se_mailbox_execute_command` |
| 6 | Poll `RXINT`. Never read the FIFO before it: a read during processing stalls the CPU | RM §11.3.2 |
| 7 | Read `RX_HEADER` once. Bits 16 to 19 are the response code. This also clears `RXINT` (measured) | `sli_se_mailbox_read_response` |
| 8 | DSB, then check and copy the result and wipe the staging | the SE writes RAM by itself |

No step waits for room. The FIFO has 64 words, a message of this driver at most nine, and only one is
outstanding.

The register offsets come from the generated definitions, which agree with the SDK's `efr32mg24_semailbox.h`.
The register map in RM §11.3.3 describes the block differently and is not used.

A transfer descriptor is three words: data address, address of the next descriptor or 1 for the last, and
length with flags. The driver sets only the realign flag, as the SDK does by default. Descriptors and staged
data are word-aligned. A command that uses a key takes a zero-length authorization input first.

### Commands

| Command | Parameters | Inputs | Output | Used by |
| --- | --- | --- | --- | --- |
| `TRNG_GET_RANDOM` | byte count, a multiple of 4 | none | random bytes | random numbers |
| `HASHUPDATE`, SHA-256 | byte count, a multiple of 64 | chaining value (32 bytes), blocks | chaining value | SHA-256, `init` |
| `CREATE_KEY` | key specification | authorization | private key, 32 bytes | key pair |
| `READPUB_KEY` | key specification | authorization, private key | x and y, 64 bytes | key pair |
| `DH` | specifications of private key and result | authorization, private key, peer x and y | x and y, 64 bytes | multiplication |

Keys are plaintext P-256 keys in RAM. The driver uses no key slot and no wrapped key.

**Response codes.** `OK` means that the output is there. `INTERNAL_ERROR` and `CRYPTO_ERROR` from the two
multiplications (`READPUB_KEY`, `DH`) can be a random failure of the accelerator, mostly with very small or
very large scalars, and the SDK tries up to three times (`sl_se_manager_key_derivation.c`,
`SLI_SE_MAX_POINT_MULT_RETRIES`). So does the driver, each attempt with its own limit. Every other code, and
the third failure, is `CommandRejected`. The mailbox is in step then and the next call may run. A failed
attempt never returns what it left in the output.

### Errors

| Error | Meaning |
| --- | --- |
| `WrongContext` | called from an interrupt handler or a masked section. Nothing was touched |
| `Unavailable` | nothing of this call was sent: no successful `init`, a [late command](#late-commands) still outstanding, no room in the FIFO, or a job's command that `sha256_blocks` and `p256_multiply` do not wait for |
| `Timeout` | a command of this call or job was sent and missed its limit |
| `CommandRejected` | the SE answered with a failure |
| `HardwareFault` | the SE answered `OK` with an impossible result, `init` got anything but its known answer, or a call or job that had already sent a command could not send its next one |
| `InvalidScalar`, `InvalidPoint` | refused by the software check, before any command |
| `Busy` | `start_*` with a job outstanding |
| `NoJob` | `poll` without a job |

| Call | Error set |
| --- | --- |
| `init` | `WrongContext`, `Unavailable`, `Timeout`, `HardwareFault` |
| `random`, `sha256_blocks` | `Error` = `WrongContext`, `Unavailable`, `Timeout`, `CommandRejected`, `HardwareFault` |
| `p256_multiply` | `Error`, `InvalidScalar`, `InvalidPoint` |
| `start_multiply` | `WrongContext`, `Unavailable`, `Busy`, `InvalidScalar`, `InvalidPoint` |
| `start_key_pair` | `WrongContext`, `Unavailable`, `Busy` |
| `poll` | `WrongContext`, `NoJob`, `Timeout`, `CommandRejected`, `HardwareFault` |
| `cancel` | none. In the wrong context it does nothing |
| `settle` | returns a `bool`: no command is outstanding. In the wrong context it does nothing and returns false |
| `settle_until` | `Timeout`, otherwise the same `bool` |
| `command_running` | returns a `bool`: a command is outstanding that no look has found late. For any context |

### Memory

Two static blocks, word-aligned: the call block for synchronous calls and the job block. Each has the
descriptors, the inputs and the output of one command. The call block also has a hash buffer of 1 KiB, which
is linked only into images that use `sha256_blocks`.

**Why hash input is copied.** The SE can also read it in place, from RAM or flash and at any alignment
(measured). For 32 KiB that takes 0.7 ms, against about 9 ms in steps of 1 KiB and 23 ms in software. But after
a timeout the SE could still read the caller's slice. A caller could not wipe or free it. std's hash interface
has no way to say so, and OpenThread's descriptor would have to end the image through its fatal callback. The
consumers here hash short data: keys, HMAC blocks and protocol messages. So the copy costs little and removes
the case for all of them. A consumer that hashes whole firmware images would change this choice.

### Start and reset

`init` runs after `hal.init`, in the foreground:

1. Open the clock and drop what the FIFO holds. Send the hash of the padded one-block message "abc" into a
   zeroed output (`HASHUPDATE`).
2. Wait for one response. `OK` with the right digest makes the mailbox `idle`. Any other response is
   `HardwareFault`, and the mailbox stays `off`.
3. If the limit passes first, `init` returns `Timeout` and the mailbox is `late`. A second `init` sends nothing
   and leaves the call block alone until it has seen that response.

The known answer shows that clock, bus security and message format work before a consumer depends on them. It
costs one short hash command.

**Prerequisite: every reset that restarts the image also stops the SE's command.** Then no response and no write
of the previous image can reach the new one. This holds for a software reset: resets at several points of a
running `DH` and of a long hash left no response and an unchanged output block, and the next commands were right
(measured). RM §12.3.11 calls pin and power-on resets hard resets of the entire chip, and puts watchdog, lockup
and EM4 wakeup in the same class of soft resets as the software reset. The self-test checks all three sources with
an output block in RAM that startup does not clear, so it also sees a write before `main`. The driver is not
finished before that passes. Before EM4 the power driver makes sure that no command is outstanding.

### Context

- A call from an interrupt handler, or with PRIMASK, FAULTMASK or BASEPRI set, is `WrongContext` before it
  touches a register. A command is far longer than any masked section may be.
- The wait polls in EM0. The mailbox interrupts are not used: the only long commands belong to a job, and its
  owner polls.
- RAIL callbacks may preempt a wait. They use only RADIOAES, so nothing is shared.

### Sleep and flash

SEMAILBOX and RADIOAES are EM1 peripherals in the memory map (RM §4.2.4.1). Both read and write RAM as bus
managers, and EM2 may be entered only when DMA is done with all its requests (RM §12.3.2.2). No source says
whether a mailbox command survives EM2 or a flash erase. So in an image that claims an engine, the power driver
looks at both before EM2 or deeper, and does not wait: it calls `se.settle_until` with a deadline that has passed,
then `radioaes.quiet()`. If either engine is busy, the chip sleeps in EM1. `flash.zig` waits for the mailbox before
an erase or a program. The mailbox comes before interrupts are masked, and only foreground code could send another
command after it. `quiet` comes after, so that no radio callback can start a block behind its answer.

`settle` waits for the running command of a job and keeps its outcome. It returns true if no command is
outstanding then, and false if one is late. `quiet` is one look at RADIOAES with the same answer.

`settle_until` takes the deadline of a caller. If that passes first, it returns `Timeout`, and the command runs on
with its own limit as if nobody had called. The flash calls with a deadline (`erase_until`, `write_until`) use
it, so waiting for a job counts against their deadline. After a timeout they return their own `Timeout` before
any flash command, and nothing has changed. The flash calls without a deadline use `settle`. A write that has
nothing to program does not wait.

With interrupts masked, or in a handler, a running command cannot be waited for. `command_running` tells that
state from a late command, and works in any context. The flash calls then return `Busy` before any flash command.

| Action | Both true | One false |
| --- | --- | --- |
| EM2 | go | the chip stays in EM1 |
| EM4, which keeps no RAM but BURAM (RM §12.3.1.6) | go | refused with an error, the chip stays awake |
| flash erase or program | go | go if the command is late; `Busy` if it still runs |

The port does not use EM3 yet.

**EM2 keeps the RAM banks with static memory.** RM §6.6.1 lets software power down single banks. The power driver
never does that to a bank that holds static data or the stack, because an image that resumes needs them all: here
a finished job, the RADIOAES descriptors, its mask and both phases. An EM4 wakeup is a reset, so nothing is
resumed there, and an uncollected job ends with the image.

**A late engine costs EM2 only while it is late.** The power driver asks again before each sleep, and goes to EM2
once the late answer has come. If it never comes, the chip stays in EM1 and EM4 stays refused until a chip reset.
Flash does not depend on a late engine, which has only RAM addresses of its driver and nobody waiting for its
result.

### Phases

The mailbox and the job have separate phases, because a job can wait for its owner while the mailbox serves
other calls.

| Mailbox | Hardware | Entered by | Left by |
| --- | --- | --- | --- |
| `off` | clock closed, or no known answer yet | reset; `init` without the right digest | `init` |
| `idle` | no command | `init`; the response of a command | a command is sent |
| `busy` | runs one command | a command is sent, by a synchronous call or for the job | response: `idle`; limit: `late` |
| `late` | may still run a command that nobody waits for, and write its output | the limit passed | its response is seen: back to `off` if `init` sent it, otherwise `idle` |

| Job | Meaning | Entered by | Left by |
| --- | --- | --- | --- |
| `none` | no job | reset, end of a job | `start_*` |
| `running` | the mailbox is `busy` with the job's command | `start_*`, or `poll` that sends the next command or attempt | `poll`, `settle`, `cancel`, a synchronous call that sees the response |
| `done` | the outcome of the job's command is stored: a response code, or that it missed its limit | `settle`, a synchronous call that sees the response | `poll`, `cancel` |

There is no interrupt handler, so the only race is between the foreground and the SE. `busy` for a synchronous
call exists only inside that call.

### Ownership

| Field | Written by | Read by | Guard |
| --- | --- | --- | --- |
| both phases, the job's stored outcome, attempt count and deadline | foreground | foreground | foreground only |
| the mark that the mailbox is `busy` | foreground | any context | one atomic flag, set before the first word of a command |
| call block | foreground; SE while its command is outstanding | foreground after the response | `busy` or `late` with a command of a call |
| job block | the same | the same | `busy` or `late` with a command of the job |
| which block a late command uses | the call that hits the limit | the look that sees the response | mailbox `late` |
| `CMU_CLKEN1.SEMAILBOXHOST` | `init` | hardware | SET alias, never closed |

### Events × phases

"Look" means one read of `RXINT`. The time is read before the look and judged after it, so a response that came
before the limit counts, also if the wait was interrupted between the two.

| Event | `off` | `idle` | `busy`, call | `busy`, job | `late` |
| --- | --- | --- | --- | --- | --- |
| response `OK` | dropped by `init` before it sends | dropped before the next command | check, copy, wipe, return | `poll`: next command or result. `settle`: store | read, wipe that block, leave `late` |
| response, retryable code | the same | the same | next attempt, up to three | `poll`: next attempt, up to three. `settle`: store | the same |
| response, other code | the same | the same | wipe, `CommandRejected`; in `init`: `HardwareFault`, `off` | `poll`: wipe, end the job, `CommandRejected`. `settle`: store | the same |
| limit passed, no response | n/a | n/a | wipe all but the descriptors, `late`, `Timeout` | wipe all but the descriptors, `late`. `poll`: end the job, `Timeout`. `settle`: store | n/a, no limit runs |
| no room for a command | `Unavailable` | first command: `Unavailable`; later one: `HardwareFault` | n/a | n/a | nothing is sent |
| SMU fault | panic | panic | panic | panic | panic |

A retry or a second command starts from `idle`, in the same call that read the response. The no-room row covers
it there. Where `settle` stores a response, so does a synchronous call that sees it.

### Entry points × phases

The context is checked first, then the phase, then the arguments. A synchronous call inside another one can
only come from a handler, and gets `WrongContext`.

| Call | `off`, no job | `idle`, no job | `late`, no job | job `running` | job `done` |
| --- | --- | --- | --- | --- | --- |
| `init` | run | nothing | look; response: act on the new phase; none: `Unavailable` | nothing | mailbox `idle`: nothing; `late`: as in that column |
| `random` | `Unavailable` | run | look; response: act on the new phase; none: `Unavailable` | `settle`, then as `done` | mailbox `idle`: run; `late`: as in that column |
| `sha256_blocks`, `p256_multiply` | `Unavailable` | run | the same as above | look; response: store it, job `done`, run; none: `Unavailable`, also after the limit | the same as above |
| `start_key_pair`, `start_multiply` | `Unavailable` | run | the same as above | `Busy` | `Busy` |
| `poll` | `NoJob` | `NoJob` | look, `NoJob` | look; null if there is neither a response nor a passed limit | use the stored outcome |
| `cancel` | nothing | nothing | look | `settle`, then as `done` | mailbox `late`: look. Then always wipe the job block; its descriptors stay only while the job's own command is outstanding. Job `none` |
| `settle` | true | true | look; response: true; none: false | wait for the response or the limit, job `done`; response: true; limit: false | mailbox `idle`: true; `late`: as in that column |
| `settle_until` | true | true | as `settle` | as `settle`; the caller's deadline: `Timeout`, job `running` | as `settle` |

The look of `cancel` can see the response of another call, whose block it wipes. The job block is wiped in any
case.

`poll` that needs one more command while a late command of another call is outstanding ends the job with
`HardwareFault`. A result that is already in the job block is not touched by that.

### Limits

A limit is counted per command, from the moment it is sent.

- **In a synchronous call** the limit is an absolute time of `hal.time`. The cycle counter would not do: a
  debugger that detaches stops it, and the wait would hold the foreground longer than a consumer allows for. In
  an image with the time base `.none` the limit is a budget of the cycle counter.
- **For a job** nobody spins, so the limit is an absolute time of `hal.time`, stored with the job. `settle`
  waits against that same time. It changes neither the deadline nor the attempt count. `hal.time` stands still
  in EM2, which is no problem, since `settle` ran before. Jobs do not compile with the time base `.none`.
- **An iteration limit** also ends each of these waits, for a clock that stands still. It is as many looks as the
  limit has CPU cycles. A look takes more than one cycle, so this never ends a wait before its limit. A `settle`
  counts its own looks from its start.
- **`random` during a job** waits for the job's command first. If that command misses its limit, `random` is
  `Unavailable`, since nothing of it was sent, and the next `poll` returns `Timeout` and ends the job.
- **`sha256_blocks` and `p256_multiply` never wait for a job.** Their callers have software for that case, and
  leave the job's limit to `poll`.

### Late commands

The SDK has no abort command, and its own wait has no limit. When the limit passes, the driver:

1. wipes the inputs and the output in the block. The SE may read the inputs half wiped, which spoils only a
   result that nobody uses.
2. leaves the descriptors alone. The SE may still follow them, and a zeroed one would send its write to
   address 0.
3. sets `late` and returns.

Every later call looks once for the response. When it comes, the driver wipes the block and works again. If it
never comes, calls stay `Unavailable` until a chip reset. The driver does not reset the chip, unlike the [LDMA
rule](efr32mg24-peripherals.md#ldma), because no memory of a caller is at stake. An application that cannot go
on without crypto resets the chip itself.

**A late secret.** The late command of a `DH`, `CREATE_KEY` or `TRNG_GET_RANDOM` can still write its result
after the call or job has ended, also after a `cancel`. The result lands in static memory that only the driver
can name. It is never returned, and the next look that sees the response wipes it, before the block is used again.
Without a further call it stays there. The contract of `SMP_Crypto` allows this one case, for `encrypt`, `step`
and `cancel`: the provider wipes what the call or job holds when it ends, and wipes what arrives later before it
uses the storage again.

## Random numbers

`se.random(out)` fills any slice with commands of up to 64 bytes and wipes the staging after each. On any
error the whole slice is zeroed and the error returned. There is no pool, no software generator behind it and
no retry of a failed request.

The SE runs the health tests: repetition count and adaptive proportion on the noise source, and the AIS-31
online test (RM §11.2.5, DS §3.8.3). A failure shows up as a response code. DS calls the generator suitable to
seed an approved generator. The driver hands out its output directly and claims no certification.

`se.std_random()` is a `std.Random`. It panics on an error, because that interface cannot report one.

## SHA-256

`HASHUPDATE` takes a chaining value and whole blocks and returns the next chaining value. So the state of a
hash is always in the caller's RAM, any number of hashes can be open, and a clone is a copy. The chaining value
is eight big-endian words. After the blocks with the standard padding it is the digest, for every length around
a block boundary (measured). So the driver pads the message itself and needs no other hash command.

`se.sha256_blocks(state, blocks)` is one command: whole blocks, at most 1 KiB. It copies them into the hash
buffer, converts the state between native and big-endian words, and changes `state` only on success.

**`sha256.compress(state, blocks)`** takes any number of blocks and cuts them into runs of up to 1 KiB. A run
of at least `min_run` = 512 bytes goes to the SE, a shorter one to software, on the same chaining value. A
message may change between the two at any block (measured).

| Whole blocks | SE | Software |
| --- | --- | --- |
| 64 bytes | 0.26 ms | 0.05 ms |
| 256 bytes | 0.26 ms | 0.18 ms |
| 512 bytes | 0.27 ms | 0.36 ms |
| 1 KiB | 0.28 ms | 0.72 ms |

The SE column is measured without the copy. The software column is derived from about 45 µs per block, the
measured difference between long and short messages. The lines cross near 6 blocks. 512 bytes leaves room for
the copy, which is made in words where the input is aligned.

**`compress` never waits for a job.** If `sha256_blocks` is `Unavailable` or `WrongContext`, software computes that
run: at most 0.7 ms, against up to 5.6 ms for the multiplication in the way. The next run tries the SE again. Only
after a run of this call has used the SE is `Unavailable` a `HardwareFault`, because then nothing explains it.

`compress` works on a copy of the state and commits it at the end, so an error leaves the state as it was. Its
errors are `Timeout`, `CommandRejected` and `HardwareFault`.

Software blocks go through std's public interface: a `Sha256` from `init`, with its field `s` set to the state,
`update` with whole blocks, and `s` read back. With an empty buffer `update` only compresses. std's compression
function itself is private.

**`Sha256`** has the declarations of `std.crypto.hash.sha2.Sha256` that std's HMAC and HKDF use:
`block_length`, `digest_length`, `Options`, `init`, `update`, `final`, `hash`, and `deinit`, which wipes. On
any error of `compress` it computes the same blocks in software from the unchanged state. So it cannot fail,
and it works in any context. The [RP2350](rp2350-sha256.md) has to panic there, because its engine holds the
state.

## P-256

`p256_multiply(scalar, point)` returns the whole point k·P through `DH`. Checks around the command:

| Check | Where | Failure |
| --- | --- | --- |
| 1 ≤ k < n, constant time | software, before the command | `InvalidScalar` |
| x, y < p and the point is on the curve | software, `std.crypto.ecc.P256.fromSerializedAffineCoordinates` | `InvalidPoint` |
| the result is canonical and on the curve | software, before it is returned | `HardwareFault` |

P-256 has cofactor 1, so a point on the curve is in the right group and the result is never the identity.

The SE has checks of its own (measured): it answers `INVALID_PARAMETER` to a bad peer point and `CRYPTO_ERROR`
to a scalar of 0 or n. They do not replace the software checks. It reduces a scalar above n instead of refusing
it, its code for 0 and n is a retryable one, and `SMP_Crypto.start` has to judge the point before it returns.

All numbers are big-endian, as in `SMP_Crypto.Point`.

DS §3.8.5 states power-analysis countermeasures for the ECC accelerator. ER §2.9 takes them back for
Curve25519 and Curve448 only. Neither gives a figure or promises constant time for P-256. The driver adds none
of its own, and claims no protection against fault injection beyond the result check.

### Jobs

`start_multiply` makes the first two checks, stages, sends `DH` and returns. `start_key_pair` sends
`CREATE_KEY` and returns. `poll` returns null while the command runs. For a key pair, the first response makes
it send `READPUB_KEY` with the new private key. The last response gives the result, after the check that the
point is on the curve, and ends the job.

`poll` never waits for the SE. Its longest work is one software point check, about 0.2 ms.

### `SMP_Crypto`

| Call | Work |
| --- | --- |
| `random` | `se.random` |
| `encrypt` | `radioaes.encrypt_block`; independent of the job |
| `start(.dh)` | `start_multiply` |
| `start(.key_pair)` | `start_key_pair` |
| `step` | `poll`. DH: the shared secret is x of the result, and y is wiped. Key pair: the pair, or an error if the private key is the Core's debug key |
| `cancel` | `se.cancel` |

A step is what a BLE host needs, short and without splitting the multiplication. `cancel` can wait for the rest
of a running command, about 5.5 ms and at most one limit. If the limit passes, the job is over all the same, and
the [late result](#late-commands) is wiped by a later call. `random` can wait for a job as well, but the SMP state
machine draws no random numbers then.

The debug key (Core v6.2 Vol 3 Part H §2.3.5.6.1) is excluded by an error, not by a new draw. A working
generator never draws it, so a second attempt would only hide a broken one.

## RADIOAES

`encrypt_block` encrypts one AES-128 block in ECB. CCM\*, CMAC and the rest are built from it in shared code.
`ccm_ble` encrypts or decrypts one Bluetooth LE packet with the engine's own CCM mode, as one operation. Both run the
same steps under the same phases.

### Operation

`encrypt_block(key, input, output)`:

1. Enter the masked section of `hal/atomic.zig` and take the start time. In `off` leave with `Unavailable`, in
   `running` with `WrongContext`. Otherwise keep the phase found and set `running`.
2. Set `CMU_CLKEN0.RADIOAES` and `CMU_RADIOCLKCTRL.EN` through the SET aliases, on every call and before any
   RADIOAES register, then DSB and ISB. The radio clock is off after a reset (measured), RAIL also controls it,
   and the SDK does the same (`sli_radioaes_acquire`). The driver never clears either.
3. If the phase was `late`, look at `STATUS` once. Busy: set `late` again and leave with `Unavailable`. Idle: the
   old operation is over. DMB, then wipe its memory, which may belong to the other kind of call.
4. Wait until `STATUS` shows fetcher, pusher and soft reset idle. At the limit set `idle` and leave with
   `Timeout`. Nothing is staged yet.
5. Advance the mask, copy key and input to static memory, clear the error flags, enable scatter-gather in
   `CTRL`, write `FETCHADDR` and `PUSHADDR`, DMB. Check the limit again. If it has passed, send nothing and go to
   step 7 with `Timeout`. Otherwise start both with one write to `CMD`.
6. Poll `STATUS` until both are idle, then DMB, so that no write of the engine comes after the wipe. Check the error
   flags in `IF` and copy the output. An output that is still zero from the last wipe is an `EngineFault`: as a piece of
   CCM\* keystream it would leave the plaintext as it is. One right block in 2^128 is refused with it. At the limit wipe
   key, input and output, set `late`, restore BASEPRI and return `Timeout`.
7. Wipe key, input and output, set `idle`, restore BASEPRI.

`ccm_ble(key, nonce, header, payload, mic)` takes 0 to 251 bytes of payload, without the MIC, and changes them in
place. `mic` is a union: `write` encrypts and takes the MIC, `check` decrypts and holds the received one. The payload
length is checked first. Then the steps above run with these differences:

- Step 5 stages the key, the [first blocks](#descriptors), the payload and a received MIC, sets the mode, and links
  the descriptors for this length and direction. The payload is copied in words, since the copy is masked time.
- In step 6 an encryption copies MIC and payload to the caller. For a decryption the engine writes the difference
  between the MIC that it computed and the received one. Only if that is zero does the plaintext leave static memory.
  Otherwise the call returns `AuthenticationFailed`.
- Step 5 sets the word for the MIC or the difference to ones, so an engine that writes nothing confirms no MIC. For an
  encryption, ones beside an unchanged payload are an `EngineFault`. For an empty payload this refuses one right MIC in
  2^32.
- Every error wipes the caller's payload, and the MIC of an encryption, after the masked section. So no error leaves
  a plaintext that could go on the air, or a ciphertext that could pass for a decrypted packet.

`header` is the additional data of the CCM: the first byte of the PDU with NESN, SN and MD cleared (Core Vol 6
Part E §2.2). The caller clears them, and builds the nonce.

**The masked section** raises BASEPRI to level 3 with `basepri_max` and restores the old value. This is the
level of RAIL's own atomic sections (SDK `sl_core.h`), and it is a constant. `radio.Options.priority` cannot be
set below 3, by a compile error, so the section always holds off every RAIL handler, whatever priority the image
gives them. That makes the call safe from a radio callback, from lower interrupts and from the foreground, and
no RAIL code runs between steps 1 and 7. `init` and `quiet` use the same section, and in `late` take steps 2 and
3. Handlers above level 3 must not call it. One that interrupts a block or a packet gets `WrongContext`.

**One limit covers both waits.** For a block it has passed 30 µs after the start of the masked section, or when the
call has looked at `STATUS` a fixed number of times. The rest of the call, copies and wiping, is part of the 6 µs
that a whole block takes. So the section stays below the 50 µs that the 802.15.4 driver allows its own sections, on the
failure path too. A CCM\* is many blocks, and radio callbacks can run between any two of them. A handler above
level 3 can lengthen a section, so an image that adds one has to count it. If it delays the last look and the engine
is idle by then, the call succeeds: the limit ends the wait for an engine that does not answer, and a complete result
is right at any time.

**The number of looks** bounds the time when the cycle counter stands still. `clocks.wait` does not: its iteration
limit is the budget in CPU cycles, and each iteration takes several cycles, so with a stopped counter it ends far
too late. The driver has its own loop and divides 40 µs by the longest cost of a look, the mean of a wait, so a running
counter ends the wait first. The shortest cost times that number must still be at least twice the longest normal
wait. The number holds for the CPU clock at which the cost was measured, and another clock does not compile without
its own measurement. The self-test checks both ends, and times the whole masked failure path against `hal.time`,
with the cycle counter stopped.

**The limit of a packet grows with its length.** A CCM needs three AES operations, for the two first blocks and the
MIC, and two for each started block of 16 bytes of payload. The limit is that of a block and 180 cycles for each of
these operations, twice what an operation costs with its share of the copies. So a packet has twice its normal time, as
a block has, and the limit of a full packet is below the 150 µs between two packets of a connection event. The
number of looks grows for each operation by the same time divided by the shortest cost of a look. So a stopped counter
never ends a packet earlier than a running one could finish it, but it makes a failed call longer than the limit in
time.

A packet's section can be longer than the 50 µs of the 802.15.4 driver. That rule does not hold for `ccm_ble`: only
an image with the Bluetooth driver calls it, and that driver counts it among its own masked sections.

**After a limit in step 6** the phase is `late`. The descriptors stay as they are, for the same reason as in the
[mailbox](#late-commands). Until the engine has finished, a call takes one look, and `init` changes neither mask nor
descriptors. A late output, which can be a piece of CCM\* keystream or the plaintext of a packet, stays unread in
static memory until the next look that finds the engine idle wipes it. The driver keeps which words those are, so a
block finishes a late packet and a packet a late block.

`CTRL` has stop and soft-reset bits, but no source gives a sequence for them, so the driver does not use them.

### Descriptors

Each descriptor has a data address, the next address or 1, a length and a tag (`sli_protocol_crypto_radioaes.c`).
A block uses four fetch descriptors and one push descriptor, all static and constant after `init`:

| Order | Data | Note |
| --- | --- | --- |
| 1 | mask, 4 bytes | must come before the key on this chip |
| 2 | key, 16 bytes | configuration, key offset |
| 3 | mode word: ECB, encrypt, AES-128 | configuration |
| 4 | input, 16 bytes | last |
| push | output, 16 bytes | last |

Key, input and output are byte strings in FIPS 197 order, without any swap.

A packet has up to six fetch and five push descriptors, static and linked for each call. Lengths and tags are those
of `aes_ccm_radio`, which `aes_ccm_ble` calls:

| Order | Data | Note |
| --- | --- | --- |
| 1 | mask, 4 bytes | the same word as for a block |
| 2 | mode word: CCM, AES-128, encrypt or decrypt | configuration |
| 3 | key, 16 bytes | configuration, key offset |
| 4 | B0 of the CCM and the additional data, 19 bytes: 0x49, nonce, length; 0, 1, `header` | tagged as header, 13 bytes of padding |
| 5 | payload | left out if empty; padded to 16 bytes |
| 6 | received MIC, 4 bytes | only to decrypt; 12 bytes of padding |
| push 1 | the first blocks again, 32 bytes | discarded, address 0 |
| push 2 | payload | left out if empty |
| push 3 | padding of the payload | discarded; left out if there is none |
| push 4 | MIC, or the difference to the received one, 4 bytes | |
| push 5 | the rest of that block, 12 bytes | discarded, last |

The engine adds the padding by itself, from a count in the tag. The last fetch descriptor, whichever it is, has the
final tag. Length and additional data are below 256 bytes, so the high bytes of their big-endian lengths are 0. The
payload is encrypted in place in static memory, as the vendor's driver does it in the caller's. The descriptors, the
mode and the data are apart from those of a block, and linked only into images that call `ccm_ble`.

**Mask.** The engine hides its key schedule and data with a 32-bit mask, whose top bit must be set. The SDK
starts from a random value and takes `(mask + 1) | 0x8000_0000` for each operation
(`sli_radioaes_management.c`). The driver does the same with a wrapping addition, since the mask can reach
0xffff_ffff. DS §3.8.5 does not say whether its power-analysis statement covers RADIOAES, so the driver claims
nothing beyond the mask.

**Seed.** `init(seed: u32)` takes 32 random bits from the caller, in the foreground and before the first block.
So `radioaes.zig` depends on no other engine, and a callback never has to draw one. There are two sources:

| Source | Condition |
| --- | --- |
| `se.random`, four bytes | after `se.init` |
| `sl_rail_get_radio_entropy`, in an image without the mailbox | after a radio configuration is loaded and the receive FIFO is set up. It returns 0 before that, and may return fewer bytes than asked (`sl_rail.h`) |

A failed or short read is no seed. The image may try again, but does not call `init`, and `encrypt_block`
stays `Unavailable`. No block ever runs with a fixed mask.

### Phases, events and entry points

| Phase | Hardware | Entered by | Left by |
| --- | --- | --- | --- |
| `off` | idle: a reset of the core also resets the EM0 and EM1 peripherals (RM Figure 12.6) | reset | `init(seed)` |
| `idle` | no operation of this driver | `init`, end of a call, a look that finds a late operation finished | `encrypt_block`, `ccm_ble` |
| `running` | fetches and pushes | step 1 | the end of the same masked section |
| `late` | may still run an operation that nobody waits for | the limit in step 6 | the next `encrypt_block`, `ccm_ble`, `init` or `quiet` that finds the engine idle |

| Event or call | `off` | `idle` | `running` | `late` |
| --- | --- | --- | --- | --- |
| engine idle, no error flag | n/a | the normal state | return the block; for a packet judge the MIC, then return the payload | seen by the next look: wipe, `idle` |
| engine idle, nothing written | n/a | n/a | `EngineFault`; for a decryption `AuthenticationFailed` | the same as without an error flag |
| engine idle, error flag | n/a | old flag, cleared in step 5 | wipe, `EngineFault` | the same |
| limit passed, engine idle | n/a | n/a | before `CMD`: wipe, `idle`, `Timeout`; after it: the result counts | n/a, no limit runs |
| limit passed, engine busy | n/a | n/a | before `CMD`: `idle`, `Timeout`; after it: wipe all but the descriptors, `late`, `Timeout` | n/a, no limit runs |
| `init` | run | new seed | `WrongContext` | look; idle: wipe, new seed, `idle`; busy: `Unavailable`, nothing changes |
| `encrypt_block` | `Unavailable` | run | `WrongContext` | look; idle: wipe, run; busy: `Unavailable` |
| `ccm_ble` | wipe the caller's data, `Unavailable` | run | wipe the caller's data, `WrongContext` | look; idle: wipe, run; busy: wipe the caller's data, `Unavailable` |
| `quiet` | true | true | false | look; idle: wipe, `idle`, true; busy: false |

| Field | Written by | Read by | Guard |
| --- | --- | --- | --- |
| descriptors and mode word of a block | `init`, always the same values, never in `late` with a busy engine | engine | constant |
| descriptors and mode word of a packet | `ccm_ble` | engine | masked section; written only while the engine is idle |
| phase, mask, which words a late operation uses | `init`, the caller of an operation | the same; engine reads the mask | masked section |
| key, input, first blocks, received MIC | the caller of an operation | engine | masked section; written only while the engine is idle, except to wipe |
| output, payload, MIC or difference | engine; `ccm_ble` stages the payload | the caller of an operation | masked section, after the engine is idle |

`init` returns `error{ WrongContext, Unavailable }!void`. `encrypt_block` returns `radioaes.Error!void` with `Error` =
`Unavailable`, `WrongContext`, `Timeout`, `EngineFault`. `ccm_ble` returns `radioaes.PacketError!void`, which adds
`InvalidLength` for more than 251 bytes and `AuthenticationFailed` for a wrong MIC.

No interrupt is used, and no state remains between calls. A radio callback may therefore run a whole CCM\*
between two blocks of a foreground CCM\*. What an error means is the consumer's decision: `ccm.zig` stops at the
first failed block, so a secured frame loses one limit and not one per block.

## Consumers

| Consumer | Signature it asks for | Adapter |
| --- | --- | --- |
| `drivers/src/base/SMP_Crypto.zig` `random`, `start`, `step` | `error{CryptoFailed}` | `hal/smp_crypto.zig`; every error becomes `CryptoFailed` |
| the same, `encrypt` | returns the block, `error{CryptoFailed}![16]u8` | the same; copies the output to the return value |
| the same, `cancel` | `void` | `se.cancel` has no error either |
| `drivers/src/ieee802154/ccm.zig` | `encrypt(output, input) !void` with the key inside | `radioaes.Cipher{ .key }`, returns `radioaes.Error!void` |
| the Bluetooth driver's link encryption | one packet in place, with a wrong MIC apart from other errors | `radioaes.ccm_ble` as it is |
| OpenThread and Zigbee `Entropy` | `fn ([]u8) error{EntropyUnavailable}!void` | `se.random`; every error becomes `EntropyUnavailable` |
| OpenThread `Aes` | `fn (key, input, output) anyerror!void` | `encrypt_block` as it is. OpenThread's glue uses software after an error |
| Zigbee `Aes` | `fn (key, input, output) error{HardwareFailure}!void` | `encrypt_block`; every error becomes `HardwareFailure`. The glue uses software then |
| `std.Random`; std's HMAC and HKDF | no errors | `se.std_random`; `sha256.Sha256` |
| OpenThread provider descriptor | `?Failure` | [below](#openthread-provider-descriptor) |

The OpenThread and Zigbee adapters are a few lines in the image that builds the node, as on the other chips.
OpenThread needs the 802.15.4 driver of phase 5, SMP the Bluetooth phase. Zigbee needs a stack for this chip,
and today's is an Espressif library ([zigbee.md](zigbee.md)).

### OpenThread provider descriptor

Only this section depends on the descriptor, which is not merged yet
([PR #253](https://github.com/valthon/microzig/pull/253)). Without it the image uses Mbed TLS in software for
hashes and P-256.

| Member | Binding |
| --- | --- |
| `Sha256` | a context over `sha256.compress`, see below |
| `p256.multiply` | public mode only, `generator` true: G is passed as an ordinary point |
| `p256.steps` | not offered, the SE has no single point operations |
| `fault_policy` | `fail` for both |
| `diagnostics`, `fatal` | supplied, since the descriptor asks every hardware provider for them. No adapter here returns `cleanup_failed`, so `fatal` is never called for this chip |

| Driver error | `Failure` |
| --- | --- |
| `Unavailable`, `WrongContext` | `unavailable`, only from the multiplication. Both mean that nothing of the call was sent |
| `InvalidScalar`, `InvalidPoint` | `invalid_input` |
| `Timeout`, `CommandRejected`, `HardwareFault` | `hardware_fault`. The call is over and nothing of the caller is borrowed |

**The hash context** holds the chaining value, the partial block and the byte count. The contract stores it inline
in the Mbed TLS context, with a size and an alignment that assertions compare in Zig and in C. It is not
`sha256.Sha256`: a hardware fault has to reach the descriptor's policy and counters, so this adapter reports errors
instead of hiding them in software.

- `starts`, `clone_into` and `free` touch only RAM. A clone is a copy, `free` a wipe.
- `update` never returns `unavailable`, because `compress` uses software when the mailbox is taken. So the context
  needs no `checkpoint`.
- `finish` compresses at most two blocks, which is always software work and cannot fail.

**The multiplication** blocks the foreground for the whole call. Radio callbacks still run. While a command of an
SMP job runs or a command is late, it returns `unavailable`, and Mbed TLS computes in software. Waiting for the
job would be faster, but the contract forbids it: an engine that is busy before acceptance selects software, and a
contender never spins.

**Its cost** `public_max_us` is measured in the image's own build: one whole public multiply-add, as signature
verification uses it, with two multiplications, all checks, the software addition, and three attempts forced for
each multiplication. From the times of the single commands this is about 35 ms before the work of Mbed TLS. A
slow SE that answers just inside every limit could stretch the six attempts to 0.15 s. Each image that binds the
multiplication compares `public_max_us`, and the same call with such an SE, with its foreground budget at
compile time. A build without its own measurement, or with the time base `.none`, binds nothing. The software route is not part of this check.
It is the hold that the image has without the binding too, and the application admits it in the same way.

**Secret multiplications are not bound**: `secret_max_us` stays null, and the dispatcher never sends one here.
The contract asks for blinding with the random source that Mbed TLS passes in and for constant-time control
flow, and calls a provider that ignores the source unfit for secrets. The SE takes no randomness from the host,
and no document promises constant time. So ECDH, EC-JPAKE and signing stay in software, and only signature
verification gains. A change needs a contract that accepts a vendor's internal blinding, and a source that
covers both points.

## Timing budget

| Quantity | Typical | Maximum | Source | Used in |
| --- | --- | --- | --- | --- |
| Random, 4 to 64 bytes | 0.21 ms | 0.22 ms | measured | consumers |
| `HASHUPDATE`, 64 bytes, 1 KiB, 32 KiB | 259, 275, 698 µs | 265, 281, 714 µs | measured | `min_run`, buffer size |
| SHA-256 in software, 1 KiB, 32 KiB | 0.79, 23.2 ms | the same | measured, with the padding block | `min_run` |
| `CREATE_KEY` | 351 µs | 356 µs | measured | key pair |
| `READPUB_KEY` | 5.4 ms | 5.5 ms | measured | key pair |
| `DH` | 5.4 ms | 5.6 ms | measured; DS Table 4.53 gives 5.6 ms for ECDH through the SDK | multiplication |
| P-256 multiplication in software | 158 ms | the same | measured, std | the gain of `DH` |
| Software point check | 0.20 ms | 0.21 ms | measured | longest `poll` |
| AES through the mailbox, 1 kB CTR | 474 µs | none given | DS Table 4.53 | the choice of RADIOAES |
| One RADIOAES block, the whole call | 6.8 µs | 8.4 µs; 15 µs with none of its code in the flash cache | measured, without radio traffic | ACK and CCM\* budgets |
| Limit, P-256 command | 25 ms per attempt | | chosen | `se.zig` |
| Limit, other commands and `init` | 10 ms | | chosen | `se.zig` |
| Limit, RADIOAES block | 30 µs | | chosen, see [Operation](#operation) | `radioaes.zig` |
| `ccm_ble`, 0, 27 and 251 bytes | 11.6, 15.7 and 46.9 µs | 15.5, 16.2 and 47.9 µs | measured, without radio traffic | masked time of the Bluetooth driver |
| Limit, `ccm_ble`, 0, 27 and 251 bytes | 37, 46 and 111 µs | | chosen, see [Operation](#operation) | `packet_budget` |
| The same with the cycle counter stopped | | 62, 91 and 296 µs | derived: all looks at their longest cost | `packet_budget` |
| Cost of one look at RADIOAES `STATUS`, mean of a wait | 12 cycles, the shortest loop | 32 cycles; a single look 42 | measured | the number of looks |
| Longest masked section without `ccm_ble`, failure path included | | 50 µs | required by the 802.15.4 driver; 35 µs measured | `radioaes.zig` |
| Longest `p256_multiply` | | 75 ms and the checks | derived: three attempts, each answered just inside its limit | the budget check, with a slow SE |

The limits only detect an engine that does not answer. The self-test fails if a measured maximum reaches half of
its limit, or two thirds for the first RADIOAES block, which also waits for the flash.

These numbers do not prove the deadline of a secured ACK. That path has many blocks, setup and RAIL calls, and
is measured as a whole in the 802.15.4 driver.

## Spec rules

| Source | Rule | Host test |
| --- | --- | --- |
| FIPS 180-4 §5.1.1 | padding for every length around a block boundary, across any split of the input | against std's SHA-256 |
| FIPS 180-4 §6.2.2 | the chaining value is eight big-endian words | same value from software and from the model |
| Core v6.2 Vol 3 Part H §2.3.5.6.1 | a peer's public point has canonical coordinates and is on the curve | off curve, (0, 0), x = p, y = p |
| `p256_multiply` contract | 1 ≤ k < n | 0, 1, n − 1, n |
| Core v6.2 Vol 3 Part H §2.3.5.6.1 | the debug key pair is never used | the model returns it: `CryptoFailed` |
| `SMP_Crypto.start` | a failed start leaves no job | each check fails in turn |
| FIPS 197 §3 | byte order of key, input and output | descriptor addresses and tags, bytes unchanged |
| Core Vol 6 Part E §2.1, §2.2 | B0 and B1: nonce of 13 bytes, one byte of additional data, MIC of 4 bytes, length field of 2 bytes | the sample data of Core Vol 6 Part C §1, and every length against the standard library |
| Core Vol 6 Part B §2.4 | at most 251 bytes of payload beside the MIC | 251 runs, 252 is `InvalidLength` |

## Verification

**Host.** `se_sequence.zig` and `radioaes_sequence.zig` run against scripted register models, as the port's
other `*_sequence.zig` files do:

- the exact words of every message and descriptor chain, all addresses inside the driver's blocks, and the
  command enum against the permitted list;
- no register access between the opening of a clock and the barrier after it, for both engines;
- no FIFO read before `RXINT`, no command while one is outstanding;
- every response code; one, two and three failed attempts; response and limit in the same look;
- every cell of both entry-point tables, with the exact error;
- a job whose command misses its limit in `poll`, in `settle` and in `cancel`, then the late output and the late
  response, seen by each kind of call; the block is wiped again before it is reused;
- `init` with a response already in the FIFO, a wrong digest, a failure code, and a missed limit followed by a
  second `init` before and after the response;
- wiped staging after success, error, cancel and timeout, and descriptors intact while a command is late;
- a `DH` response stored by a hash call that then misses its own limit, and a `cancel` before and after the hash
  response: both blocks are wiped;
- a job that goes on correctly after a `step` without a result and an `encrypt`;
- the answer of `settle` and `quiet` in every phase;
- a stopped cycle counter: with a time base every mailbox wait still ends at its limit, also in the second of two
  multiplications, and without one it ends. A time base that stands still too: the looks end a call and `settle`,
  not before the limit;
- a response just before the job's own deadline, after `settle` began, still counts;
- `settle_until` with a deadline before and after the response, and a flash erase and program whose deadline
  passes during a job: no flash command, and the job ends right;
- a flash erase and program during a job with interrupts masked: `Busy` and no flash command;
- random numbers of every length, byte for byte as the model sent them;
- hashes over every split, with an error at each command: `compress` leaves the state, `Sha256` gives the right
  digest, the OpenThread context reports the right `Failure`;
- `compress` and `p256_multiply` while a job runs: software and `Unavailable`, no wait, and the job unchanged;
- the mask across 0xffff_ffff;
- a RADIOAES that is busy at entry, one that becomes idle only after the limit (no `CMD`), and one that finishes a
  late block before and after a second `init` and a second `encrypt_block`;
- packets on a model that follows the descriptors and computes the CCM out of single AES blocks. It refuses any length,
  tag, order or address that differs from [the tables](#descriptors), and shows its writes only after a barrier;
- the Core's sample data, and every payload length in both directions, with the alignment changing between them, against
  CBC-MAC and CTR of the standard library. Its own CCM has no public variant with a MIC of 4 bytes, so the same
  construction is compared with it for 8 and 16 bytes;
- a change in each byte of the MIC, payload and nonce, and in the header: `AuthenticationFailed` and no plaintext;
- every failure of a packet, in both directions, for several lengths, with the counter running and stopped: before
  `init`, too long, busy at entry, the limit before and after `CMD`, an error flag, and an engine that writes nothing.
  The caller's data is wiped, the bytes behind it are not, and no key or payload stays in static memory;
- a block from an engine that writes nothing: `EngineFault`, and the caller's output is unchanged;
- a late packet seen by each kind of call, and a late block seen by a packet: the late output is wiped, and the next
  results are right;
- the limit of a packet for several lengths, in time and in looks: a result at the limit counts, one look later does
  not.

**Board.** `crypto_selftest` needs only the board.

| Part | Vectors and checks |
| --- | --- |
| Bus security | `SEEXTDMA` is set after reset |
| AES | FIPS 197 Appendix C.1, SP 800-38A F.1.1, RFC 4493 through `smp_crypto.zig`, Core Vol 3 Part H Appendix D |
| CCM\* | IEEE 802.15.4-2006 Annex C through `ccm.zig`; RFC 3610 vectors through a small CCM in the test, since `ccm.zig` fixes the nonce layout of 802.15.4 |
| CCM of packets | through `ccm_ble`: the sample data of Core Vol 6 Part C §1; random packets of every length in both directions, against the test's CCM on the standard library's AES, which the host tests compare with the library; each byte of the MIC wrong. After each call the static memory is clear |
| SHA-256 | FIPS 180-4 "abc", empty, 448-bit and one million "a" (NIST examples); input in flash and RAM, unaligned; both sides of `min_run`, with the number of mailbox commands that each length needs; a copy that continues apart from its source |
| P-256 | the Core's debug key pair; NIST CAVP ECC CDH vectors; k = 1 and n − 1; a key pair whose two sides agree with software |
| Random | two requests differ, every length from 1 to 65 bytes, bytes after the slice untouched. This checks the driver, not the quality of the source |
| Negative | point off the curve, (0, 0), coordinate ≥ p, k = 0 and n, a call from a handler and from a masked section |
| Jobs | `random` and `sha256_blocks` during a job, `cancel` in each step, `start` while busy, `encrypt` during a job |
| Late command | a limit of zero for the mailbox: `Timeout`, then `Unavailable`, then right answers again without a reset. The same with a `cancel` in between, which clears the job's data and keeps descriptors in use. For RADIOAES a limit that has passed before `CMD`, and one that passes right after it: `Timeout`, then right answers. The same for a packet, with a block after a late packet and a packet after a late block |
| Interrupted | software, watchdog and lockup reset during `DH`, several of each: no response, a marked output block unchanged, then the known answers. Startup does not clear that block, and a tight loop records `RXINT` beside it up to the reset. A reset counts only if the last look shows the command unanswered, and each source needs one that counts. A flash erase and program beside a job: the driver has taken the response before the first flash command. With a deadline before that response: `Timeout`, no flash command, and the job goes on. With interrupts masked: `Busy`, the same way |
| Timing | every row of the budget through the driver, with the copy of the hash input, and the whole `p256_multiply`. In an image with a time base, a mailbox wait that never succeeds, with the cycle counter stopped before the second of two multiplications: it ends at its limit, and the whole hold is measured. The cost of one look at `STATUS`, and the masked failure path, with a wait that never succeeds and the cycle counter stopped, at most 50 µs. A packet of 0, 27 and 251 bytes in both directions, below half of its limit. Its failure path, before and after `CMD`, with the counter running and stopped, against the derived limits and an allowance for copies and wiping |
| Sleep, with the low-power phase | a `DH` that has finished, `settle`, EM2, wakeup, then `poll` gives the right result and `encrypt_block` works without a new `init` |
| Radio | in the RAIL image `rail_engines_selftest`, [exclusive use of both engines](#rail-and-the-engines), and with a peer the ACK count unchanged by the P-256 jobs |

No part writes OTP, a lock or SE settings.

## Prior art

- [RP2350 SHA-256](rp2350-sha256.md): the std-shaped hash type and its software path. Its engine keeps the
  chaining value and needs a lease. Here the value is in RAM, so neither the lease nor the export is needed.
- [nRF Bluetooth LE](nrf-ble.md): the `SMP_Crypto` provider with jobs cut into units. The SE runs beside the
  CPU, so one unit is one look at the mailbox.
- The ESP `smp_hardware.zig`: refuses calls from handlers. Its multiplication is one blocking step.
- [Peripheral drivers](efr32mg24-peripherals.md): claims, `Deadline`, bounded waits, first failure wins, host
  models.
- SDK SE Manager: message, descriptors, retries. It waits without a limit, closes the clock after each command
  and supports an RTOS, none of which is copied. `sl_protocol_crypto` also saves the RADIOAES addresses in
  interrupts. Here the masked section makes that unnecessary.

## Open questions

| Question | Why it matters | Board test |
| --- | --- | --- |
| Do watchdog and lockup resets also stop the SE's command, and does no reset leave a write before startup clears RAM? | the [prerequisite](#start-and-reset) of `init`: an SE that kept writing could spoil RAM of the new image | "Interrupted" |
| Does a command survive a flash erase without `settle`? | if it does, the hook in `flash.zig` can go. The one in the power driver stays, because EM2 asks for finished DMA | the known answers beside an erase |
| Can a scalar fail all three attempts? k = 11 on the base point gave `CRYPTO_ERROR` on its only attempt, while 300 random scalars all passed (measured) | such a scalar would always be `CommandRejected`. Random keys do not meet it | repeat small scalars and those next to n |
| What do the driver's own calls cost with the copy, the checks and radio traffic? | `min_run`, `public_max_us`, the masked section | "Timing" and "Radio" |
| Does RAIL use RADIOAES or the mailbox itself? The watch answers it for the CPU, the known answers only in part for the radio's sequencer | the prerequisite of [images that combine them](#rail-and-the-engines) | "Radio" |
