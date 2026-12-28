# ESP RSA accelerator

Covers: port/espressif/esp/src/hal/rsa.zig, port/espressif/esp/src/hal/rsa/, port/espressif/esp/src/hal/engine_owner.zig

## Purpose

Raw large-integer arithmetic on the RSA engine of the ESP32-C3, ESP32-C6 and ESP32-H2: modular
exponentiation and multiplication up to 3072 bits, and multiplication of two numbers up to 1536
bits. It does not pad, sign or verify. The driver does not support the RSA_DS (digital signature)
peripheral, which uses the same engine.

An exponentiation takes long: 752.81 ms for 3072 bits on the C3 and the C6 (TRM Table 20.3-1 of the
C3, Table 22.3-1 of the C6), and about 1.8 s on the H2 at 96 MHz. Table 22.3-1 of the H2 gives
451.69 ms, but the chip needs four times that: about 176 million engine clocks, at each of its three
clock sources. It is one operation of the engine, so software cannot cut it into parts. The driver
therefore keeps interrupts enabled while the engine runs, so that radios and other tasks continue.

## Code map

- `rsa.zig:mod_exp`, `mod_multiply`, `multiply`: check the arguments, claim the engine, run it
- `rsa.zig:begin`, `finish`: clock, reset and operand memory of the engine
- `rsa/owner.zig`: the claim. The clock and sleep code reads it without the driver
- `engine_owner.zig:Owner`: a claim that a second caller gets as `error.Busy`

## Invariants

- One caller owns the engine from before its first register write until after its last. A second
  caller gets `error.Busy` at once. It does not wait: a caller of higher priority that waited in a
  loop would keep the owner from finishing. Arguments are checked before the claim, so a wrong
  argument is reported also while another task owns the engine.
- Tasks call the driver, interrupt handlers do not. A task is not detached during a call: the claim
  would stay.
- The driver never masks interrupts while the engine runs, while it loads operands or while it reads
  the result. It masks them only for one update of clock or reset registers that other drivers also
  write. A caller that has masked interrupts itself is served, and its mask lasts for the whole
  operation. The driver does not enable interrupts that the caller masked.
- Only `rsa.zig` writes the engine's registers, its operand memory, and its clock, reset and
  power-down bits. The restart of the C6 is the exception, and does not return. An application does
  not pass `crypto_rsa` to the functions of `hal.system` that stop a clock or set a reset, nor
  `crypto_ds` or, on the H2, the ECDSA reset: these hold the RSA engine in reset too.
- A call assumes nothing about the state in which startup or an earlier call left the engine: it
  enables the clock, clears `RSA_MEM_PD` and `RSA_MEM_FORCE_PD`, which overrides the other power
  bits, pulses the reset, and releases the reset of RSA_DS, and on the H2 of ECDSA, which would hold
  the engine in reset. A `fence io, io` ends these writes before the first access to the engine, as
  in `aes.zig`. Only then does it wait for clean memory (C6 TRM v1.2 §22.3, ESP-IDF v6.1.1
  `mpi_ll.h:mpi_ll_reset_register` of each chip). At the end it sets `RSA_MEM_PD` and clears
  `RSA_MEM_FORCE_PU`, which would override it (C3 TRM v1.4 §16.3.1.3; the C6 and the H2 have the
  same bits).
- The engine's clock does not stop or change while the engine is owned. Every way into light and
  deep sleep returns `error.Busy`, which the sleep error sets of the C3 and the C6 gain and the H2's
  has. The clock follows the source of the CPU clock on the C3 and the C6 (C3 TRM v1.4 Table 6.2-5,
  C6 TRM v1.2 §8.2.4), so `Config.apply` panics there. On the H2 it panics only if it would change
  the crypto clock.
- The engine's completion interrupt stays disabled. The driver reads `QUERY_IDLE`.
- The time of an exponentiation depends only on the operand length: `CONSTANT_TIME` is 1 and
  `SEARCH_ENABLE` is 0, which turns both accelerations off (C6 TRM v1.2 §22.3.4).
- A call that claimed the engine always ends the same way, also after a timeout: it puts the engine
  in reset, sets the power-down bit of its operand memory, stops its clock and then releases the
  claim. The next call works after a timeout. A call that returns `Busy` or an argument error
  touches no register.

## Design tables

### Phases

| Phase | Engine doing | Entered by | Left by | Owner of the transition |
| --- | --- | --- | --- | --- |
| free | nothing | startup, `finish` | a call that claims it | the claim, under a mask |
| preparing | clearing its operand memory, then loaded with operands | the claim | start bit, or `finish` after a timeout | the claiming task |
| running | calculating | start bit | `QUERY_IDLE` read as 1, or the timeout | the hardware ends it, the claiming task sees it |
| reading | idle, result in the Z memory | `QUERY_IDLE` | the last word read | the claiming task |
| ending | stopped by `finish`: reset, power-down bit, clock | result read, or a timeout in either wait | release of the claim, after the last register write | the claiming task |

### Ownership

| State | Written by | Read by | Guard |
| --- | --- | --- | --- |
| `owner` | any task that calls the driver | the same, sleep, `Config.apply` | critical section. Sleep and `Config.apply` read it in the section in which they change the clocks |
| engine registers and operand memory | the owner | the owner | the claim |
| engine clock, reset and power-down bits | the owner | the owner | the claim. The C3 keeps the clock and reset bits of all peripherals in shared words, so there one critical section covers each update of them |
| `DS_RST_EN`, and `ECDSA_RST_EN` on the H2 | AES, SHA, the 802.15.4 ACK interrupt, ECC, this driver | hardware | critical section per write. No driver sets them, so none stops the engine of another |

### Events

| Event | free | preparing | running | reading, ending |
| --- | --- | --- | --- | --- |
| engine idle | not read | not read: the engine is idle here too, so the driver does not look before the start bit is written | the result is ready | no effect |
| operand memory clean | not read | operands may be loaded | no effect | no effect |
| a new `QUERY_CLEAN` | | the reset pulse of this call clears it, before the first read | | |
| a new `QUERY_IDLE` | | | the write of the start bit clears it. A `fence io, io` between the write and the first read keeps their order, as in `aes.zig`. `selftest_rsa` checks that the first read finds the engine busy | |
| any interrupt, or a task of higher priority | runs | runs; the owner continues later | runs; the engine continues meanwhile | runs; the result stays in the Z memory, and the claim holds until the end |

### Entry points

| Call | free | preparing, running, reading, ending |
| --- | --- | --- |
| `mod_exp`, `mod_multiply`, `multiply`, from a task | run | `Busy`, or the error of a wrong argument |
| the same, from an interrupt handler | not allowed | not allowed |
| light and deep sleep, with every variant for tests and the LP companion | run | `Busy`, before any change |
| C3 and C6 `Config.apply`; H2 `Config.apply` that changes the crypto clock | run | panic, before any write |
| H2 `Config.apply`, crypto clock stays | run | run |
| AES, SHA, ECC | run | run |

### Timing

| Quantity | Value | Source | Used in |
| --- | --- | --- | --- |
| longest operation, 3072 bits | 752.81 ms (C3, C6), about 1.8 s (H2 at 96 MHz), about 5.5 s (H2 on the crystal) | TRM acceleration performance table for the C3 and the C6, `selftest_rsa` for the H2 | the caller's choice of task and priority. The random divider against power analysis can make it up to four times as long, see below |
| wait for the engine | 200,000,000 reads of `QUERY_IDLE` | port policy, see below | `wait_idle` |
| wait for clean operand memory | 1,000,000 reads of `QUERY_CLEAN` | port policy. The manuals give no time | `begin` |
| longest mask | a few register accesses. The longest is the reset pulse on the C3, which writes two words twice | `system/esp32_c3.zig` | radio interrupt latency |

The wait counts reads and not time, so it cannot expire early when other code runs in between. The
bound in CPU cycles:

- The time of an operation depends only on the operand length, so the 3072-bit example in the
  manuals is the longest operation. The tables give no clock. At the highest one, 160 MHz on the C3
  and the C6, 752.81 ms are 120.4 million engine clocks. A lower clock in that measurement would
  mean fewer. The H2 needs about 176 million, see Purpose.
- Without the random divider against power analysis, the engine is at least as fast as the CPU: with
  the PLL it has 160 MHz on the C3 and the C6 and 96 MHz on the H2, and with the crystal the CPU
  runs from the same clock, or a divided one (C3 TRM v1.4 Table 6.2-5, C6 TRM v1.2 Table 17.3-1,
  `clocks/esp32_h2.zig:crypto_clock_for`).
- An eFuse or `HP_SYS.SEC_DPA_CONF` can turn the random divider on in the C6 and the H2. At its
  highest level the C6 engine has more than a quarter of its clock without the divider, so the
  operation lasts less than 482 million CPU cycles (C6 TRM v1.2 Table 17.3-1). The H2 engine has at
  least 10.6 of 32 MHz, so the operation lasts less than 532 million (H2 TRM v1.2 Table 16.2-1). A
  slow clock does not change this: the crystal clocks the engine only while it also clocks the CPU.
- `hal.clocks.switch_clocks` of the H2 changes the CPU clock and leaves the crypto clock. It is for
  startup and sleep. An application uses `Config.apply`, which keeps the ratio above.
- One turn of the loop has at least four instructions: load, test, count, branch. 200 million turns
  take at least 800 million CPU cycles. The loop in a release image is checked for this.

`selftest_rsa` reports the time and the reads of the longest operation and of the wait for clean
memory, and fails if either needs more than a quarter of its limit. On the C6 and the H2 it does so
without the random divider and at its highest level. It runs with the fastest CPU clock, which polls
most often. The counting and the timer interrupts of the test leave time for fewer reads than an
application makes, so the test only shows that the limits are far away. The bound above is what
guarantees them.

### The wait

The owner polls. The developer chooses with the priority of the calling task what the wait may hold
up: tasks of higher priority and interrupts always run, tasks of lower priority wait until the call
returns. An image with 802.15.4 and another radio stops the chip if the reset that the radios share
is held up for 1.5 s ([backstop](esp-ieee802154-coex.md)). In such an image a long operation runs at
a priority below the task that starts and stops the radios.

| Option | Why not |
| --- | --- |
| Mask interrupts for the operation | Delays every radio interrupt by the whole operation |
| Block on the completion interrupt, as ESP-IDF does | Needs the RTOS and an interrupt line, and the driver also serves images without them. It would let tasks of lower priority run during the wait, which no user of the driver needs |
| A function of the caller between polls | The same benefit, but a slow function would need a second kind of timeout. Can be added without a change to the rules above |
| Wait for the engine instead of `Busy` | Needs a lock with priority inheritance. A caller that wants to wait puts the calls behind its own lock |

## Prior art

- `ecc.zig` and `ecc/owner.zig`: a claim, `error.Busy`, and a poll with interrupts enabled. This
  driver uses the same rules, and its operations are longer. `engine_owner.zig` is the same claim as
  a type.
- `aes.zig`, `sha.zig`: mask one block at a time and set the engine up again for each. The RSA
  engine has no such unit: one start bit covers the exponentiation.
- ESP-IDF v6.1.1 `mbedtls/port/bignum/bignum_alt.c`, `esp_bignum.c`: a lock, interrupts enabled, and
  by default the completion interrupt with a semaphore for the exponentiation
  (`MBEDTLS_MPI_USE_INTERRUPT`).

## Shared patterns

- [ESP shared registers](esp-shared-registers.md): reset bits with several writers
- [ESP32-H2 sleep](esp32h2-sleep.md): the crypto clock and who may change it

## Evidence

Tests of the driver that this document asks for:

- interrupts enabled while the engine runs, `Busy` for a second caller, a call that works after each
  of the two timeouts: host tests in `examples/espressif/esp/tools/rsa_test.zig`, on the generated
  registers of each chip
- `Busy` from sleep, and the panic of `Config.apply`: the host tests of the sleep and clock code
- results at the largest operand lengths, busy after the start, the margin of both limits, and
  interrupts during an operation: `selftest_rsa`, on a board

## Open questions

- The RSA_DS peripheral uses the RSA engine (C6 TRM v1.2 §22.2). A driver for it has to take the
  same claim.
