# nRF52840 CryptoCell CC310 (design)

Covers: port/nordic/nrf5x/build.zig, port/nordic/nrf5x/build.zig.zon, port/nordic/nrf5x/src/hal.zig, port/nordic/nrf5x/src/hal/cc310/, port/nordic/nrf5x/src/hal/radio/ble/crypto.zig, port/nordic/nrf5x/src/hal/radio/ble/p256_job.zig, port/nordic/nrf5x/src/hal/radio/ble/cc310_job.zig, examples/nordic/nrf5x/src/selftest/p256.zig, examples/nordic/nrf5x/src/selftest/cc310_trng.zig, examples/nordic/nrf5x/src/selftest/cc310_timing.zig, examples/nordic/nrf5x/src/selftest/cc310_kat.zig, modules/openthread/build.zig, modules/openthread/src/crypto.zig, modules/openthread/src/owner.zig, modules/openthread/src/root.zig, modules/openthread/include/mbedtls-microzig-config.h, docs/design/openthread.md, docs/design/nrf-ble.md

## Purpose

A register-level driver for the Arm CryptoCell 310 on the nRF52840, written in Zig, used for
P-256 point arithmetic and SHA-256. Its two consumers are the BLE SMP crypto provider (LESC key
pair and DH key) and OpenThread's Mbed TLS (EC-JPAKE, ECDSA, SHA-256 under HMAC and HKDF).
It is a comptime opt-in per consumer: an image that does not ask for it builds to the same bytes as
before. It does not link Nordic's `nrf_cc310_*` libraries and does not take over AES (ECB already
does it). The RNG peripheral stays the entropy source by default; an application may opt in to the
CC310 TRNG as a second source whose bytes are combined with the RNG peripheral's (Entropy). Issue
#187.

## Code map

Planned files are marked (planned).

- `port/nordic/nrf5x/src/hal/cc310/core.zig` (planned): `call`, the one power bracket every entry
  point runs in (power, `IMR`, bounded waits, fault reset, exit sequence); the `in_call` flag;
  `Driver(.{ .wait_bound = …, .opcode_wait_bound = … })`, which returns the entry points with other
  wait bounds for test images (`opcode_wait_bound` defaults to `wait_bound`), `hal.cc310` exposing the entry points of `Driver(.{})` (Timing budget);
  with `cc310_trng`, also `trng_wait_bound`, `trng_start_turns`, `trng_max_discards`,
  `trng_step_costs` and `top_up_budget` (Entropy, Timing model). A comptime assert in `Driver`
  rejects a `top_up_budget` below the opening reservation q + m + C_up + C_start + R, through the
  predicate `top_up_budget_fits`, which a host test checks at its boundary (Spec rules).
- `port/nordic/nrf5x/src/hal/cc310/pka.zig` (planned): PKA register map, opcodes, SRAM load and
  read-back, over a comptime `Backend` (the CC_PKA registers on the target, a recording emulator
  on the host).
- `port/nordic/nrf5x/src/hal/cc310/p256.zig` (planned): P-256 field constants (p, the Barrett tag,
  the N-mask, b) and the point formulas below as fixed PKA opcode sequences.
- `port/nordic/nrf5x/src/hal/cc310/hash.zig` (planned): one SHA-256 compression per call over a
  RAM staging block.
- `port/nordic/nrf5x/src/hal/cc310/trng.zig` (planned): the TRNG under the HAL option `cc310_trng`
  (Entropy): the collection start and harvest that `call` runs, the SP 800-90B health tests, the
  32-byte harvest buffer, `mix`, `health`, and with `.collect` the entry points `top_up` and
  `xor_fill`. Also `StepCosts`, the step constants C_up, C_start, C_turn, C_harvest, C_off, C_exit,
  C_mix and the margin m of Timing model in whole µs, and its default `step_costs`, which
  `Driver`'s `trng_step_costs` overrides: provisional values, marked as such, until the calibration
  pass (Test plan) replaces them with its results. `StepCosts` carries a `provisional` flag, true in
  the default until calibration replaces it; `Driver` with `.collect` and provisional costs is a
  compile error unless its `calibrating` parameter is true, which only the calibration bench image
  sets, so no application builds `.collect` on provisional costs. Not referenced, so not analysed,
  with `.off`.
- `port/nordic/nrf5x/src/hal.zig`: the HAL option `cc310_trng` (`.off`, `.harvest`, `.collect`;
  default `.off`), beside `cc310_p256`.
- `port/nordic/nrf5x/src/hal/radio/ble/cc310_job.zig` (planned): `Job` and its own `Unit` enum, the
  CC310 counterpart of `p256_job.zig`, and the comptime `invert_units` (Inversion).
- `port/nordic/nrf5x/src/hal/radio/ble/crypto.zig:ProviderWith`: SMP provider; picks `p256_job` or
  `cc310_job` at comptime from the HAL option `cc310_p256`, and exports `Unit` as the chosen
  backend's `Unit`. With `cc310_trng` other than `.off`, its draws (the key-pair `draw` and
  `random_fn`) pass the bytes taken from the entropy pool through `hal.cc310.trng.mix` (Entropy).
- `examples/nordic/nrf5x/src/selftest/cc310_trng.zig` (planned): the TRNG bench (Test plan):
  collection time and throughput, the TRNG step constants of Timing model, `top_up` beside BLE,
  health counters, raw samples for offline entropy assessment.
- `examples/nordic/nrf5x/src/selftest/cc310_timing.zig` (planned): opcode t-tests, per-kind
  bracket times, the harvest cost per bracket kind and the hardware-against-software comparison
  (Test plan).
- `examples/nordic/nrf5x/src/selftest/cc310_kat.zig` (planned): known answers through Mbed TLS,
  the point-hook counts per multiplication and the harvest yield over the OpenThread workload
  (Test plan).
- `examples/nordic/nrf5x/src/selftest/p256.zig:UnitTimes`: indexes by `std.EnumArray(Unit, …)` and
  prints every `std.enums.values(Unit)`, as `ble_gate.zig` already does, instead of naming the
  software job's unit kinds.
- `modules/openthread/src/owner.zig:Owner`: gains `p256` and `sha256_block` fields whose types are
  `void` unless the module's build options turn them on (Interfaces).
- `modules/openthread/src/root.zig:Node.Init`: gains `p256`; with `sha256_hook` it is a second
  declaration that adds a required `sha256_block` (Interfaces).
- `modules/openthread/src/crypto.zig`: under the options, exports the Mbed TLS ALT entry points
  that convert between `mbedtls_mpi` and bytes and call the `Owner` hooks.
- `modules/openthread/include/mbedtls-microzig-config.h`: the ALT defines, each behind a `-D` the
  module's build adds only when its option is on.
- `docs/design/nrf-ble.md`: its code map rows for `crypto.zig` and `selftest/p256.zig`, its
  provider-job resource row and a note under its unit table say that the P-256 job and its `Unit`
  come from the backend `cc310_p256` chooses, and its `crypto.zig` row says that `cc310_trng` mixes
  TRNG bytes into the provider's draws. Updated with this design; the implementation PR removes its
  "not built yet" marks.

## Invariants

- One power bracket per driver call. Every entry point runs inside `cc310.call`: it writes
  `ENABLE = 1`, does its work, and leaves through the exit sequence (clear `RNG_ICR`, then `ICR`,
  then `ENABLE = 0`) on success and on every error. A call that turned the RNG clock on writes
  `RNG_ICR` while that clock is still on, after `NOISE_SOURCE = 0` and before `RNG_CLK = 0` (Entropy).
  No CC310 state, PKA SRAM included, is relied on across two calls: each call loads every register
  and operand it uses.
- No driver call calls out of the driver: no callback, no entropy callback (the TRNG harvest is the
  driver's own register work), no Mbed TLS function, no `f_rng` runs while the CC310 is on. So no
  path re-enters the driver. `call` checks this anyway: it returns `error.Busy` when `in_call` is
  set.
- The TRNG never waits, and never fails an operation, inside a bracket it did not open: a
  collection that a P-256 or hash bracket started is harvested at that bracket's exit if it is
  ready, and dropped if not; its start's read-back is a few loop turns, and a miss drops the
  collection, not the operation (Entropy). The harvest code has no error path into the
  operation, and the operation's output is written before the harvest starts.
- A deadline is a start-by rule, not a finish-by guarantee (Timing model). Only the TRNG entry
  points `top_up` and `xor_fill` have one; P-256 units, the OpenThread hooks and `hash.block` have
  none and read no clock. Before each step a TRNG entry point checks that the step and the
  shutdown it leaves pending fit before the deadline, and starts no step that does not. A started
  step runs to its end and to that shutdown; no time check sits between the register accesses of
  one step (a sample-wait turn is a step of its own: one check, then its one `RNG_ISR` read).
  Time spent in preempting handlers is outside the driver's budget.
- Only the hardware discards a collection: an `RNG_ISR` error bit, or `SAMPLE_CNT` not read back
  within `trng_start_turns` turns. A deadline or a wait cap that ends a sample wait makes the
  collection not ready, which never counts toward the discard latch.
- TRNG bytes are combined with RNG-peripheral bytes by XOR, never used alone, used once, and used
  only after the startup health test has passed and while no health test has failed (Entropy).
- The CC310 is touched only from the foreground context that runs BLE `service` and OpenThread
  `process`; no ISR enters the driver (debug assert on IPSR).
- `CC_HOST_RGF.IMR` masks every source; the `CRYPTOCELL` vector (IRQ 42) keeps the default
  handler. Completion is polled. Every wait is bounded (Timing budget; in a `top_up` or `xor_fill`
  bracket the power-up wait by C_up, Timing model) and, once past its bound,
  reads its status once more before it gives up, so time spent in a preempting handler cannot turn
  a finished operation into a fault. A wait still not done after that re-read, or a DMA bus error,
  resets the engine in use (and, for HASH, the DIN DMA and its FIFO), runs the exit sequence and
  returns `error.HardwareFault`. The TRNG's sample wait is not such a wait: it ends by the start
  checks or `trng_wait_bound` turns, the collection is then not ready, and it is never a fault.
- DMA sources and destinations are in SRAM; data from flash goes through a RAM staging buffer.
- No secret-dependent branch, memory index or PKA register index in the BLE job or the point
  hooks, and no read of `PKA_STATUS` ALU flags and no `MODINV` or `DIV` opcode in either
  (Constant time).
- A peer's public key is checked on the curve before any multiplication with it.
- An image without an opt-in is byte-identical to one built from the commit before the driver.

## Design tables

### Route (decision 1)

| Route | What it gives | Why not, or why |
| --- | --- | --- |
| `nrf_cc310_mbedcrypto` (PSA driver) | hash, MAC, AEAD, cipher, ECDH-secret | built against Oberon PSA Crypto (its changelog); needs `psa_driver_wrapper_hash_*` as external symbols, which Mbed TLS 3.6 has as static inline; OpenThread's Mbed TLS has no PSA core; the key-generation, sign and agreement entry points its headers declare are not in the archive; functions that take `psa_key_attributes_t` read a struct layout that cannot be checked, because the licence forbids disassembly |
| `nrf_cc310_mbedcrypto` legacy ALT | none | removed from the distribution with its ALT headers (changelog, 0.9.22) |
| `nrf_cc310_platform` alone | TRNG, CTR/HMAC-DRBG, one-shot SHA-256 | nothing for P-256; one-shot SHA-256 does not fit Mbed TLS's streaming hash; blocking calls |
| `nrf_cc310_bl` | streaming SHA-256, ECDSA verify | no sign and no point multiply, so neither consumer's P-256 work. A soft-float build exists (`lib/cortex-m4/soft-float/`); its Kconfig `select FPU` ("uses floating point registers", `crypto/Kconfig`) means the image must enable the FPU, not use the hard-float ABI |
| **Register-level Zig driver** | everything the PKA, HASH and TRNG engines do | chosen: the PKA runs one opcode per register write, so a multiplication splits into units that fit the BLE slice budget, which a blocking library call cannot; no blob, no ABI or licence coupling |

Float ABI: the driver is Zig compiled for the image's own target. Were a Nordic library linked
(decision 1 alternatives), the matching variant is `cortex-m4/soft-float/no-interrupts`, not
`short-wchar`: its attributes (`Tag_ABI_enum_size: small`, 4-byte `wchar_t`, no VFP arguments)
match the soft-float MPSL and SDC archives the port links in `with_ble`.

Registers: the nRF52840 SVD the port generates from (nrfx v4.7.1, MDK 9.2.2 by its `nrf.h`) describes `CRYPTOCELL`, `CC_PKA`, `CC_HASH`, `CC_HOST_RGF`,
`CC_CTL`, `CC_MISC`, `CC_DIN` and `CC_RNG`, so the driver uses the generated register code and
needs no SVD patch. The SVD gives fields and short descriptions (the engine resets below), not
the PKA's semantics: opcode numbers, the `PKA_L` and
`MEMORY_MAP` use and the Barrett tag come from TF-M's BSD driver (Prior art), cited where used.

### Operations and consumers

| Operation | Consumer | Today | With the opt-in | Hook point | Why |
| --- | --- | --- | --- | --- | --- |
| AES-128 block | OT frame and MLE security; BLE `e`, `ah`, `c1`, CMAC for `f4`–`f6` | ECB (`Owner.aes`; `mpsl_ecb` with BLE) | unchanged | — | ECB is already hardware and owned by MPSL in BLE images; CC310 AES needs DMA and power-up for one block |
| AES-CCM, AES-CMAC | OT frames, DTLS, PSKc (PBKDF2 with AES-CMAC-PRF-128) | Mbed TLS over the AES block (frames) or `AES_C` (DTLS) | unchanged | — | short messages; the block cipher is the cost and it is already hardware for frames |
| SHA-256 | OT key derivation, DTLS, ECDSA hashing, the CTR_DRBG entropy accumulator | Mbed TLS software | CC310 HASH, one compression per call | `MBEDTLS_SHA256_PROCESS_ALT` → `Owner.sha256_block` | every SHA-256 user in Mbed TLS goes through it; enabled only if measured faster (decision 3) |
| HMAC-SHA256, HKDF | OT key derivation | Mbed TLS | follows SHA-256 | — | CC310 HMAC only saves the pad XOR, done in software on CC310 anyway (TF-M driver) |
| P-256 point arithmetic | OT EC-JPAKE, ECDSA sign and verify (SRP) | Mbed TLS software (`ECP_NIST_OPTIM`) | CC310 PKA | `MBEDTLS_ECP_INTERNAL_ALT` with `DOUBLE_JAC`, `ADD_MIXED`, `NORMALIZE_JAC`, `NORMALIZE_JAC_MANY`; no `RANDOMIZE_JAC`, no `ECP_NO_FALLBACK` | the EC-JPAKE gap in [openthread.md](openthread.md) table 5; `grp_capable` returns false when the hook is null or the curve is not secp256r1, so software stays the fallback |
| P-256 key pair and DH | BLE SMP LESC | `p256_job.zig` software units | `cc310_job.zig`, PKA units of its own `Unit` enum | `ble/crypto.zig` P-256 backend | the same algorithm and slice budget as [nrf-ble.md](nrf-ble.md), with the field arithmetic on the PKA |
| Random | BLE SMP provider draws, OT `Owner.entropy` (CTR_DRBG seed and reseed; OpenThread's non-crypto PRNG is seeded from the CTR_DRBG) | RNG peripheral (BLE entropy pool; `hal.rng` without BLE) | with `cc310_trng`: the RNG peripheral's bytes XOR TRNG bytes (`.harvest`: from collections inside brackets already open; `.collect`: also from collections the TRNG powers the block for). SDC `rand_poll` unchanged | `crypto.zig` draws → `trng.mix`; the application's `Owner.entropy` → `trng.mix` or `trng.xor_fill` | the RNG peripheral stays the source of record; the TRNG adds an independent source where the block is on anyway, or wherever the application accepts the power (decision 4, Entropy) |

ECDSA keeps `MBEDTLS_ECDSA_DETERMINISTIC`; no `ECDSA_*_ALT`, since the point hooks already carry
the cost, and Mbed TLS's config documentation warns that `ECDSA_SIGN_ALT` with the deterministic
option uses the HMAC-DRBG as its RNG. `ECP_INTERNAL_ALT` rules out `MBEDTLS_ECP_RESTARTABLE`
(`check_config.h`); OpenThread does not use restartable ECP, and its EC-JPAKE has no restartable
API, so an OpenThread multiplication stays one blocking call made of many bounded hook calls
(Timing budget).

`RANDOMIZE_JAC` stays in software: it is the one replaceable function that takes `f_rng`, and
OpenThread's `f_rng` reaches the CTR_DRBG, whose reseed runs the entropy accumulator's SHA-256,
that is the SHA-256 hook. Kept in Mbed TLS, `f_rng` runs between hook calls, never inside one, and
no hook takes an `f_rng`. Its cost is a few field multiplications per scalar multiplication.

### BLE P-256 on the PKA

`cc310_job.zig` runs the algorithm `p256_job.zig` runs ([nrf-ble.md](nrf-ble.md), P-256 is
sliced): a table of the multiples 0·P to 15·P, the scalar's 64 four-bit windows from the top, each
a constant-time table select and one addition, four doublings between windows, then a conversion
to affine coordinates. The additions and doublings use the same complete formulas (Renes,
Costello and Batina 2015, Algorithm 4 for addition and Algorithm 6 for doubling, a = −3), issued
as PKA opcodes: `MODMUL` followed by `AND` with the N-mask (TF-M `cc3xx_pka.c:1315-1334`),
`MODADD`, `MODSUB`. The conversion uses z⁻¹ = z^(p−2) by the fixed square-and-multiply chain of
`MODMUL` and `AND` over the public exponent p − 2 (Inversion, below), not TF-M's single `MODEXP`
(`cc3xx_pka.c:1421-1433`). Coordinates are kept in normal
(not Montgomery) form, as 32-bit little-endian words, the PKA's SRAM order.

The table and the accumulator live in RAM in the job, as today. Each unit loads what it needs into
the PKA, runs a fixed opcode sequence, reads the result back and leaves the bracket. The window's
multiple is selected on the CPU, from the RAM table, by `select_window`'s method (read all fifteen
non-identity entries, keep one under a branch-free mask), so the PKA never sees a secret index.

PKA layout: the modulus p in register 0, its Barrett tag in 1 and the N-mask in 2 (TF-M's
`CC3XX_PKA_REG_N`, `_NP`, `_N_MASK`), the temporaries T0 and T1 in 30 and 31, operands and
intermediates in 3 to 29. With TF-M's register size for a 256-bit modulus (32 bytes plus 9 of
overflow, padded to the 8-byte PKA word: 48 bytes) the 32 registers use 1.5 kB of the 4 kB PKA
SRAM, so the driver writes the initial `MEMORY_MAP` table once per call. The PKA
swaps a result mapping with a temporary mapping during an opcode, so each SRAM
transfer uses the current map entry (TF-M `cc3xx_pka.c:401-406`, `:660-664`). The Barrett tag for p is TF-M's `secp_256_r1.barrett_tag`
(`cc3xx_ec_curve_data.c:79-89`); a host test checks its leading words against TF-M's `calc_Np`
formula (⌊2^(n+71) / p⌋ for an n-bit p, `cc3xx_pka.c:511-545`). `PKA_L[0]` holds the modulus
bits, `PKA_L[1]` the register bits (`cc3xx_pka.c:172-200`, `:551-570`).

The units (`cc310_job.Unit`):

| Unit | Work | Key pair | DH |
| --- | --- | --- | --- |
| `draw` | as in `p256_job`: take 32 bytes from the entropy pool and run the scalar checks; CPU only, the CC310 stays off | 1, or 2 after a rejected candidate, plus any steps that found too few bytes | 0 |
| `table` | one Algorithm 6 doubling (even multiple) or one Algorithm 4 addition (odd multiple), building 2·P to 15·P | 0 (comptime table in flash) | 14 |
| `add` | CPU select of the window's multiple from the RAM table, then one Algorithm 4 addition | 64 | 64 |
| `dbl` | one Algorithm 6 doubling | 252 | 252 |
| `invert` | one fixed part of the z^(p−2) `MODMUL` and `AND` chain (Inversion, below) | `invert_units`, a comptime count | same |
| `encode` | x·z⁻¹ and y·z⁻¹ (two `MODMUL`), read back, big-endian bytes | 1 | 1 |
| total | | 318 + `invert_units` (one more after a rejected candidate), plus short draw steps | 331 + `invert_units`, plus the same |

Per-unit bound: the 1 ms target of nrf-ble.md's slice budget, for every kind, as for the software
job. `selftest_p256` and the BLE gate measure each kind's worst time.

Inversion: the one inversion in `cc310/p256.zig`, which both the BLE `invert` unit and the
OpenThread `normalize_jac` hook (so also `normalize_jac_many`) call, is the square-and-multiply
chain over p − 2 that `p256_job` runs (255 squarings and 127 multiplications, each a `MODMUL` and
`AND`). This is the build's only inversion, not a switch. The design first planned one `MODEXP`,
whose time no source gives, with this chain as the fallback if the whole `MODEXP` `invert` unit
(loading z, the `MODEXP` and the read-back) read over the BLE gate's step threshold of
1 ms − 32 µs ([nrf-ble.md](nrf-ble.md), Gate thresholds). `cc310_timing` on the XIAO nRF52840,
built with the test wait bound so it could measure the unit (Timing budget), read it over that
threshold, which selected the chain for both consumers (Timing budget, Inversion row). The BLE job
splits the chain over `invert_units` units, a comptime count in `cc310_job.zig` that keeps each
under the step threshold: the least count, splitting the 382 `MODMUL` and `AND` pairs as evenly as
whole pairs allow, whose largest `invert` unit reads at most 1 ms − 32 µs in `selftest_p256` and
the BLE gate; the count is recorded with the self-test and board that chose it, so the sequence stays the same for every scalar; the OpenThread hook runs the whole
chain in one call, since Mbed TLS cannot split a hook, and each of its waits is one `MODMUL` or
`AND`, which every BLE unit already needs well inside the bound. The hook's call time is the
chain's, which the OT multiplication hold row counts. `MODEXP` is not used.

Before `invert` the job checks the accumulator's z (read back into RAM) for zero with
`std.crypto.timing_safe.eql`, as `p256_job` calls `rejectIdentity`: the outcome is public (only a
zero scalar modulo n gives the identity with a validated point).

What changes for the existing consumers: `crypto.zig` exports `Unit` from the chosen backend, so
`last_unit()` returns `cc310_job.Unit` in a CC310 image. `ble_gate.zig` already takes `Unit` from
`last_unit()`'s type and prints `std.enums.values(Unit)` (lines 15, 78, 267, 663): unchanged.
`selftest/p256.zig` sizes its arrays by `@backingInt(Unit.encode) + 1` and prints the software
kinds by name (lines 52-70); the CC310 build uses `std.EnumArray(Unit, …)` and a loop over the enum's values. The opt-out
build keeps the prior layout and output code so its firmware bytes match the base. `crypto.zig`'s host test "last_unit names each unit kind
in sequence" stays with the software backend; `cc310_job` has its own.

### Constant time

Scope: execution time as seen from the CPU, as in [nrf-ble.md](nrf-ble.md) (Constant time). Power
and EM side channels are out of scope; neither backend blinds the scalar or randomizes Z.

BLE job, spec rule: once the scalar is drawn, the sequence of units, and within each unit the
sequence of PKA opcode words (register numbers included), `MEMORY_MAP` writes, PKA SRAM addresses
written and read, and which PKA registers are polled (not how often), is the same for every
scalar; it depends only on whether the point is the base point. The window is read at a position
the unit counter fixes; the select reads every entry. Enforced by the host test `cc310_job: every scalar runs the same unit
and opcode trace`, the counterpart of `p256_job.zig:328`: the job runs over the recording PKA
emulator for the software test's scalar set and its edge scalars, on the base point and on a peer
point, and the test asserts that the traces are equal within each job kind, that no trace reads
`PKA_STATUS` and that none contains `MODINV` or `DIV`. The emulator computes each opcode's result
in software, so the same test checks the result against `P256.mul`.

What the trace cannot show is the PKA's own opcode timing:

- `MODINV` (0x15) is not used. TF-M marks it undocumented in the TRM (`cc3xx_pka.c:93`), and
  nothing published gives its timing; the design assumes (unverified) that its length depends on
  the operand, as an extended-GCD inversion's does. Inversion is the fixed `MODMUL` and `AND`
  chain over the public p − 2 (BLE P-256 on the PKA, Inversion); `MODEXP` is not used either.
- `PKA_STATUS` ALU flags (`ALU_OUT_ZERO`, `ALU_SIGN_OUT`, `ALU_CARRY`, …) are never read, so no
  branch takes a flag. TF-M's addition branches on `ALU_OUT_ZERO` (`cc3xx_ec_weierstrass.c:561`)
  and on Z = 0; the complete formulas need neither.
- What remains is whether `MODMUL`, `MODADD`, `MODSUB` and `AND` take the same time for
  every operand value (a modular add may or may not subtract p; a Barrett reduction may or may not
  correct). Neither the PS nor TF-M says. The CPU sees this through the number of `PKA_DONE`
  polls. Settled on the bench by the `cc310_timing` self-test (no radio stack running, so no MPSL
handler preempts it; it reports a failure if `CYCCNT` is unavailable): for each opcode, DWT cycle counts
  over two operand classes, fixed (0, 1, p − 1, operands whose sum is just below and just above p)
  against uniformly random, interleaved, compared with Welch's t-test at dudect's threshold
  |t| < 4.5 (Reparaz, Balasch and Verbauwhede 2017), plus each unit kind timed over random
  scalars. An opcode that fails is not used on secret data; if that leaves no formula, the BLE
  backend is not built and the result goes to David.

OpenThread hooks, spec rule: `double_jac`, `add_mixed`, `normalize_jac` and `normalize_jac_many`
each run one fixed opcode sequence for every input that reaches it, with no `PKA_STATUS` read and
no `MODINV` or `DIV`, so Mbed TLS's comb keeps the regularity it relies on: every step is one
doubling and one mixed addition (`ecp.c:2076-2088`), with the secret-dependent select
(`ecp_select_comb`) and conditional negation (`ecp_safe_invert_jac`) left in Mbed TLS. The hooks'
branches are the ones Mbed TLS's software takes in the same function, on the same values, with the
same functions: P.Z = 0 and Q.Z ∈ {0, 1} (`ecp.c:1607-1627`), and a zero result. Mbed TLS argues
these cannot occur inside the comb (`ecp.c` comment above `ecp_add_mixed`); in `ecp_muladd` they
are reached with public points, except EC-JPAKE's K = Xp + (−x2·s)·Xp2 (`ecjpake.c:746`), where a
zero or equal operand needs the peer to know the secret. Software's other special-case branch, on
H = 0 for P = ±Q (`ecp.c:1637`), is a secret-dependent branch in principle; the hook removes it by
using the complete mixed addition. Conversion between `mbedtls_mpi` and 32 bytes takes time that
depends on the MPI's limb count, not its value (`bignum_core.c:292-329`). Enforced by the host
test `cc310 p256: hook traces are input-independent` (hook sequences over the emulator, for
random and edge inputs) and by the `cc310_timing` self-test above.

### Interfaces (OpenThread hooks)

`modules/openthread` cannot import port code, so the hooks use structural types only (arrays,
error sets), as `Owner.aes` does, and the application passes the port's functions in
`Node.Init`.

```zig
// modules/openthread/src/owner.zig
pub const HookError = error{HardwareFault};
/// Jacobian (X, Y, Z), big-endian, each coordinate below p.
pub const Jacobian = [3][32]u8;
/// Affine (x, y), big-endian, each below p.
pub const Affine = [2][32]u8;
pub const P256 = struct {
    /// r = 2p. Any p, the point at infinity (Z = 0) included.
    double_jac: *const fn (r: *Jacobian, p: *const Jacobian) HookError!void,
    /// r = p + q for p not at infinity. Complete: p = q and p = −q (r gets Z = 0).
    add_mixed: *const fn (r: *Jacobian, p: *const Jacobian, q: *const Affine) HookError!void,
    /// p with Z ≠ 0 becomes (x, y, 1).
    normalize_jac: *const fn (p: *Jacobian) HookError!void,
};
/// One SHA-256 compression of `block` into `state` (FIPS 180-4 §6.2.2, no padding).
pub const Sha256Block = *const fn (state: *[8]u32, block: *const [64]u8) HookError!void;

pub const Owner = struct {
    // ... existing fields ...
    p256: if (options.p256_hooks) ?P256 else void,
    sha256_block: if (options.sha256_hook) Sha256Block else void,
};
```

`Node.Init` gains `p256: if (options.p256_hooks) ?P256 else void = if (options.p256_hooks) null
else {}`, which has a default either way. `sha256_block` needs a default when its option is off
(existing initializers omit it) and none when it is on (an image that turns the option on and
passes no hook must not compile); one field declaration cannot do both, and a `void` field with no
default makes every initializer that omits it fail (`missing struct field`). So `Init` is chosen at
comptime between two declarations:

```zig
// modules/openthread/src/root.zig, inside Node(...)
const InitBase = struct {
    // ... today's fields ...
    p256: if (options.p256_hooks) ?routing.P256 else void = if (options.p256_hooks) null else {},
};
const InitSha256 = struct {
    // ... the same fields, in the same order ...
    p256: if (options.p256_hooks) ?routing.P256 else void = if (options.p256_hooks) null else {},
    sha256_block: routing.Sha256Block,
};
pub const Init = if (options.sha256_hook) InitSha256 else InitBase;
```

A `comptime` block beside them checks, from `@typeInfo`, that `InitSha256` is `InitBase`'s fields
(names, types, whether each has a default, and the default values) followed by `sha256_block` with no default, so the
two cannot drift. `Owner`'s two fields keep no default in either branch: `Node.init` is the only
place that builds an `Owner`, and it sets `.p256 = args.p256` and `.sha256_block = if
(options.sha256_hook) args.sha256_block else {}`; the branch not taken is not analysed, so
`InitBase` needs no `sha256_block`. Probed under Zig 0.17.1 with both option values: an
initializer without the hook fields compiles with `sha256_hook` off; with it on, one that passes
`sha256_block` compiles and one that omits it fails with `missing struct field: sha256_block`;
`p256` may be omitted, and `Owner` builds from either `Init`, in all four combinations.

The port's side is `hal.cc310.p256.double_jac`, `.add_mixed`, `.normalize_jac` and
`hal.cc310.hash.block`, declared with the same parameter and error types, which the application
puts in `Node.Init`. The CC310 is one peripheral and its handle a singleton, so the hooks take no
context pointer.

Consumer trace (Mbed TLS → hooks), `modules/openthread/src/crypto.zig`:

| Mbed TLS call (`ecp.c`) | Glue does | Hook | Returns |
| --- | --- | --- | --- |
| `mbedtls_internal_ecp_grp_capable(grp)` | `grp->id == MBEDTLS_ECP_DP_SECP256R1` and `owner.current().p256 != null` | none | 1 or 0; 0 sends every call below to software |
| `mbedtls_internal_ecp_init(grp)` | nothing; touches no hardware | none | 0 |
| `mbedtls_internal_ecp_free(grp)` | nothing; touches no hardware, so it is correct after a hook faulted and the block is already off | none | — |
| `_double_jac(grp, R, P)` | write P's coordinates to bytes, call, read R; a result with Z = 0 becomes `mbedtls_ecp_set_zero(R)`, as below | `double_jac` | 0, or `HW_ACCEL_FAILED` |
| `_add_mixed(grp, R, P, Q)` | the checks software does first, with the same functions (`ecp.c:1607-1627`): `MPI_ECP_VALID(Q->Z)` else `BAD_INPUT_DATA`; P.Z = 0 → `mbedtls_ecp_copy(R, Q)`; Q.Z = 0 → copy P; Q.Z ≠ 1 → `BAD_INPUT_DATA`; then convert, call, read R; a result with Z = 0 becomes `mbedtls_ecp_set_zero(R)` (X = 1, Y = 1, Z = 0, `ecp.c:641-646`), the bytes software leaves for the point at infinity | `add_mixed` | 0, `BAD_INPUT_DATA`, or `HW_ACCEL_FAILED` |
| `_normalize_jac(grp, pt)` | reached only with Z ≠ 0 (`ecp.c:1313`) | `normalize_jac` | 0, or `HW_ACCEL_FAILED` |
| `_normalize_jac_many(grp, T, T_size)` | reached only with T_size ≥ 2 (`ecp.c:1361-1362`); a point with Z = 0 is not filtered, so the glue checks every Z first and returns `BAD_INPUT_DATA` for a zero entry (see below); then `normalize_jac` per point (one bracket each: T_size inversions instead of one, with `MBEDTLS_ECP_WINDOW_SIZE` 2 keeping T_size small) | `normalize_jac` × T_size | 0, `BAD_INPUT_DATA`, or `HW_ACCEL_FAILED` |
| `mbedtls_internal_sha256_process(ctx, data)` | `ctx->state` in, `data` in, `ctx->state` out | `sha256_block` | 0, or `HW_ACCEL_FAILED` |

Mbed TLS 3.6.8 documents a zero entry in `normalize_jac_many` as an error. Its software
implementation passes the zero product to `mbedtls_mpi_gcd_modinv_odd` without checking the
returned GCD, so the call can return success and leave the entry with Z = 1. The hook follows
the documented error contract and checks the entire table before modifying any point.

- Correlation: every hook is synchronous; there is nothing to correlate.
- Buffer lifetime: the glue reads every input coordinate into its own bytes before it writes any
  output, so R may alias P or Q, as Mbed TLS allows (`ecp.c`, comment above `ecp_add_mixed`). The
  hooks keep no pointer after they return.
- Unavailable: a null `p256` makes `grp_capable` return 0 and Mbed TLS runs its software path,
  which stays compiled (no `ECP_NO_FALLBACK`). There is no null `sha256_block`: with
  `SHA256_PROCESS_ALT` Mbed TLS compiles no software compression (`sha256.c:301`, `:459`, `:632`),
  so the field is non-optional under its option.
- Faults: `HardwareFault` maps to `MBEDTLS_ERR_PLATFORM_HW_ACCEL_FAILED` (`error.h:103`); the
  operation fails, with no software retry (decision 5). In BLE, `HardwareFault` and `Busy` map to
  `SMP_Crypto` `CryptoFailed`.
- Same meaning: `Jacobian` is Mbed TLS's (x = X/Z², y = Y/Z³); `add_mixed` converts P to
  homogeneous (XZ, Y, Z³), runs the complete mixed addition (Renes, Costello and Batina 2015,
  Algorithm 5, a = −3) with q as (x, y, 1), and converts back (X'Z', Y'Z'², Z'). `double_jac` runs
  the a = −3 Jacobian doubling software runs (`ecp.c:1503-1545`); it has no exception on P-256
  (Z = 0 gives Z3 = 0; a prime-order curve has no point with Y = 0).

### Entropy (decision 4)

David's decision: a middle path, using the TRNG where it is most valuable and where the CC310 is
already powered for other reasons; the application chooses, with today's RNG as the default and the
TRNG as an opt-in for images that are not low-power or battery-powered; the TRNG's throughput is
measured and documented as part of the feature.

The HAL option `cc310_trng`:

| Value | What runs | Extra CC310 power | Consumers that get TRNG bytes | For |
| --- | --- | --- | --- | --- |
| `.off` (default) | nothing: `trng.zig` is not referenced | none | none; every byte as today | every image that does not opt in; byte-identical (Same bytes) |
| `.harvest` | each bracket of a harvesting kind starts a collection at its entry and harvests it at its exit if it is ready | none: no bracket is opened for the TRNG; a bracket already open gains the start writes, one status read and, when a collection is ready, its read-out and health tests | BLE provider draws and OT `Owner.entropy`, through `trng.mix` | battery images that already use `cc310_p256` or the OT hooks |
| `.collect` | `.harvest`, plus the entry points `top_up` (one collection in a bracket of its own) and `xor_fill` (collections until a request is covered) | the block is on for each of those collections, and the device does not enter System ON IDLE until CRYPTOCELL is disabled (PS, CRYPTOCELL, Usage) | as `.harvest`, and OT `Owner.entropy` through `xor_fill`, so the CTR_DRBG seed and every reseed carry TRNG bytes | images that are not low-power or battery-powered |

Combining, not replacing: the RNG peripheral stays the source of record in every mode, and TRNG
bytes are XORed into bytes already taken from it. The PS lists the TRNG as compliant with NIST
SP 800-90B, BSI AIS-31 and FIPS 140-2 (CRYPTOCELL, Standards) but gives no min-entropy figure. The
XOR of two independent sources has at least the min-entropy of the stronger one, so opting in cannot
weaken today's output, and a TRNG that stops contributing leaves today's bytes. That the two
peripherals' noise is independent is a design assumption (unverified). Each harvested byte is used
once: `mix` zeroes what it consumes. A collection's bytes are released once its own bits pass, before
the adaptive proportion test's window (1024 bits, more than five collections) has closed over them:
a window that fails later latches, but cannot recall bytes already mixed. TF-M releases a sample on
the same terms. Under XOR, such bytes still carry at least the RNG peripheral's entropy.

Consumers (OpenThread v2026.12.0, Mbed TLS 3.6.8):

| Consumer | Today | `.harvest` | `.collect` | TRNG not ready or buffer empty | After a latched health failure |
| --- | --- | --- | --- | --- | --- |
| BLE key-pair `draw` (the 32-byte scalar candidate) | pool `take_whole` | pool bytes, then `trng.mix`: up to 32 harvested bytes XORed in, before the scalar checks | same; the application's `top_up` calls refill the buffer between draws | fewer or no bytes mixed; the draw goes on with pool bytes, as today | `.harvest`: nothing mixed; `.collect`: `CryptoFailed` |
| BLE `random_fn` (pairing nonces, passkey samples) | pool `take` | same as the draw | same | same | same |
| SDC `rand_poll` | pool | unchanged | unchanged | — | — |
| OT `Owner.entropy` via `otPlatEntropyGet`: the CTR_DRBG seed (entropy, then nonce: two `mbedtls_entropy_func` calls, `ctr_drbg.c:469-476`), each reseed after `MBEDTLS_CTR_DRBG_RESEED_INTERVAL` requests (`ctr_drbg.c:632`), each call gathering `MBEDTLS_ENTROPY_MAX_GATHER` bytes from the one source (`entropy.c:203-220`, `crypto_platform_mbedtls.cpp:536-566`). OpenThread's non-crypto PRNG seed does not reach it directly: in FTD and MTD builds, the only ones this tree makes (`modules/openthread/build.zig:195-196`), it comes from `Random::Crypto::Fill`, the CTR_DRBG (`random.cpp:57-59`); `otPlatEntropyGet` seeds it only in builds that are neither (`:61`) | the application's function fills from `hal.rng` or `hal.ble.random_bytes` | the same function then calls `trng.mix(buffer)` | the same function then calls `trng.xor_fill(buffer, deadline)` | `.harvest`: as the draw. `.collect`: `xor_fill` collects until the buffer is covered; at the deadline `error.Timeout`, a block that never signs on `error.HardwareFault`, and `error.Busy` (unreachable: `f_rng` runs outside every hook), each mapped to `EntropyUnavailable` | `.harvest`: nothing mixed; `.collect`: `error.TrngFailed`, mapped to `EntropyUnavailable`, which OpenThread treats as fatal (`platform.zig:8`, `radio.fail(.entropy)`), as an RNG timeout is today |

`modules/openthread` is unchanged: `Owner.entropy` keeps its type, and the application composes the
RNG fill with `mix` or `xor_fill`. Where the TRNG is most valuable is the long-lived secret, the
LESC private key, so the harvest buffer holds one scalar's worth (32 bytes) and `rand_poll` does not
mix: it stays under the SDC's fill-or-reset contract as [nrf-ble.md](nrf-ble.md) designs it, and
would otherwise drain the buffer before the provider's draws. A key pair's own units run after its
draw, so what they harvest serves that pairing's nonces and the next key pair.

Harvesting kinds: the BLE units, the OT point hooks and `hash.block` are candidates; the bench
(Test plan) decides which kinds harvest, a comptime set in `trng.zig`. A kind whose bracket is
shorter than a collection would gain only the start writes, so it is left out once measured. A
kind stays in the set only if its limit still holds with the harvest added: a BLE unit kind's
worst gate step with `.harvest` reads at most 1 ms − 32 µs, and the OT multiplication hold with
`.harvest` stays under its limit (Timing budget). This is the only place the harvest's cost is
fitted: at run time a P-256 or HASH bracket reads no clock, and whether it starts a collection
depends only on its kind, the buffer's fill and the latch (Timing model). The selection run starts
with all candidate kinds and provisional collection parameters, and reports each kind's harvest
figures with their sample counts; a kind with no ready read-out over the run is excluded, not
failed. Only the run of the final set is held to the sample rule, and only for the figures its
kinds can produce (Test plan).

Collection inside a bracket, after `HOST_SIGNATURE`, when the harvest buffer is not full and no
failure is latched (both public):

1. `RNG_CLK = 1`; `RNG_SW_RESET` (4 CPU clock cycles, SVD); `RNG_CLK = 1` again and `SAMPLE_CNT`
   written until it reads back the value, which is how TF-M learns the reset is over
   (`cc3xx_noise_source.c:99-116`). TF-M's loop is unbounded; here it runs at most
   `Driver(.{ .trng_start_turns = … })` turns (default 8: each turn is two register writes and a
   read, no fewer than three cycles, so 8 turns are at least six times the 4-cycle reset; the bench
   records the turns taken). The read-back is one step of the Timing model: it runs all its turns
   whatever the clock reads, so a handler that preempts it only delays it, and a miss is the
   hardware's. `SAMPLE_CNT` is checked at comptime against its 0xFFFF reset value so a read-back
   from a still-reset block cannot satisfy the start test.
   A miss is not a wait past its bound and not a Fault, in any bracket: the collection is dropped,
   counted as a hardware discard (Health tests), and the bracket goes on to step 4's TRNG-off
   writes at its exit. The operation that opened the bracket never sees it.
2. `NOISE_SOURCE = 0`; `RNG_ICR` all ones; `RNG_IMR` left at its reset value, every source masked
   (SVD); `TRNG_CONFIG.ROSC_LEN`; `TRNG_DEBUG` with the von Neumann and autocorrelation tests
   bypassed and CRNGT active, TF-M's SP 800-90B mode (`cc3xx_noise_source.c:416-420`, `:441-447`);
   `NOISE_SOURCE = 1`. TF-M also writes a `SOP_SEL` bit 2 into `TRNG_CONFIG` ("mandatory",
   `:127-128`); the nRF52840 SVD's `TRNG_CONFIG` has `ROSC_LEN` (bits 0–1) only, so the driver does
   not write it (unverified that CC310 needs none; the bench's collections settle it).
3. At the bracket's exit, on its success path only (a fault path drops the collection), one read of
   `RNG_ISR`: `EHR_VALID_INT` with no error bit → read `EHR_DATA[0..5]` (192 bits, SVD), run the
   health tests over all 192 bits, and if the startup test has passed append to the buffer as many
   of the 24 bytes as it has room for; the rest are zeroed and dropped, never kept for a later
   draw, so the buffer fills to its 32 bytes and each byte is still used once. An error bit →
   discard and count as a hardware discard; neither → not ready: discard and count, no wait.
4. On every path of a call that ran step 1, fault exits included: `NOISE_SOURCE = 0`; `RNG_ICR`
   all ones while the RNG clock is still on; `RNG_CLK = 0`; then `ICR`, `ENABLE = 0`. TF-M clears
   `RNG_ICR` with the clock on at the end of each sample (`cc3xx_noise_source.c:286-289`) before
   `trng_finish` gates it (`:142-149`). Whether an `RNG_ICR` write lands with the RNG clock off is
   unverified, so no path depends on it: the PS's power-gating order (`RNG_ICR`, then `ICR`, then
   `ENABLE = 0`) holds, and the `RNG_ICR` write a call without a collection makes is the exit
   sequence's as before, with no `RNG_ISR` bit to clear: they reset to 0 (SVD) and every call that
   clocked the RNG cleared them while clocked. After stopping the oscillator and before
   clearing `RNG_ICR`, the driver checks `AUTOCORR_ERR` and, if set, resets the RNG and
   restores its clock before the clear. The SVD says the W1C write cannot clear that bit,
   so a discarded or faulted bracket clears it even if no later bracket starts another
   collection. These writes are the TRNG-off part of the shutdown every start check reserves
   (C_off, Timing model).

`ROSC_LEN` and `SAMPLE_CNT` are comptime parameters chosen from the bench sweep: TF-M's defaults
live in each platform's `cc3xx_config.h`, not in the driver tree. The SVD says `SAMPLE_CNT` is the
number of CPU clock cycles between two noise-source samples (reset value 0xFFFF); if each sample
gives one raw bit (unverified), a collection takes at least 192 × `SAMPLE_CNT` cycles, which is why
the reset value is not kept and the throughput is measured rather than derived.

Constant time: the start writes and the harvest are the same for every scalar and every hook input.
Their branches are on the buffer's fill, the latch, and the TRNG's ready and error bits; none
depends on a secret the bracket handles, since the TRNG runs from its own oscillators. The health
tests run branch-free over the collected bits (population count for the proportion test, run
lengths by masks for the repetition test; TF-M's repetition test branches per bit,
`cc3xx_entropy.c:172-185`), since those bits become key material; only a window's pass or fail is
branched on. The trace tests in Constant time run the emulator's TRNG ready on a fixed pattern and
assert equal PKA opcode traces, and equal RNG register traces for equal patterns. A unit grows by
the start writes and the harvest; `cc310_timing` measures every unit kind with `.harvest`.

Health tests:

| Test | What fails it | Source | Cutoff | On failure |
| --- | --- | --- | --- | --- |
| CRNGT (hardware) | two consecutive 16-bit blocks equal (SVD `RNG_ISR.CRNGT_ERR_INT`) | kept active, as TF-M does | hardware | that collection discarded and counted as a hardware discard; the `trng_max_discards`-th in a row latches (below) |
| Von Neumann, autocorrelation, watchdog (hardware) | bypassed (von Neumann, autocorrelation); `RNG_WATCHDOG_VAL` left at its reset value 0 (SVD), which the SVD gives no meaning for and TF-M never writes, so whether `WATCHDOG_INT` can set at 0 is unverified: the bench sweep records it | TF-M's SP 800-90B mode; SVD `TRNG_DEBUG`, `RNG_WATCHDOG_VAL`. `AUTOCORR_ERR` "cannot be cleared by software", only an RNG reset clears it (SVD `RNG_ICR`), and every collection starts with `RNG_SW_RESET` | — | a bit set anyway: as CRNGT |
| Start read-back (step 1) | `SAMPLE_CNT` not read back within `trng_start_turns` | this design | `trng_start_turns` | as CRNGT |
| Consecutive hardware discards | `trng_max_discards` collections in a row discarded by a row above; a collection that passes resets the count, one not ready neither counts nor resets it | TF-M bounds the same discards: it restarts the collection with the next ring-oscillator length or a doubled `SAMPLE_CNT` (`cc3xx_noise_source.c:203-261`), counts attempts, and fails fatally at `CC3XX_CONFIG_RNG_MAX_ATTEMPTS` (`:263-281`), a platform `cc3xx_config.h` value | `trng_max_discards`, a comptime `Driver` parameter set from the bench: with p the per-collection discard rate the sweep measures at the chosen parameters (its upper 95% confidence bound when it sees none), the least N with p^N ≤ α = 2⁻⁴⁰, so a healthy source latches no more often than the software tests' false alarm | latched |
| Startup | the repetition and proportion tests over the first collections after reset, none of whose bits are used | NIST SP 800-90B §4.3 (start-up tests over at least 1024 consecutive samples); TF-M runs them over 22 collections (`cc3xx_entropy.c:252-276`), and so does this driver | as below | latched |
| Repetition count | a run of identical bits reaching C | SP 800-90B §4.4.1; TF-M `cc3xx_entropy.c:164-189` | C = 1 + ⌈−log₂ α / H⌉ with α = 2⁻⁴⁰ and H = 0.5 bit per raw bit (TF-M's comment, `:76-85`): 81 | latched |
| Adaptive proportion | in a window of W = 1024 bits, a zero count at or above C, or at or below W − C | SP 800-90B §4.4.2; TF-M `:191-228`, W ≥ 1024 asserted at `:40-41` | C = 1 + CRITBINOM(W, 2^−H, 1 − α) (TF-M's comment, `:62-70`): 824 | latched |

H = 0.5 is TF-M's assumption; neither the PS nor the SVD gives a min-entropy figure, so the bench
dumps raw samples for NIST's SP 800-90B entropy assessment tool (Test plan), and an estimate below
0.5 changes H and the cutoffs before either opt-in value is offered. The cutoffs are computed at
comptime from the formulas, and a host test recomputes them. The tests' counters (current run,
window position and zero count, startup progress) and the latch live in RAM in `trng.zig` across
brackets, as TF-M keeps its context across calls (`cc3xx_entropy.h:36-44`); no CC310 register state
is carried (Invariants).

Failure policy: a startup, repetition or proportion failure, or `trng_max_discards` consecutive
hardware discards, latches until reset, zeroes the harvest buffer and stops new collections. A
source that is dead in a way the hardware tests catch (a stuck oscillator trips CRNGT on every
collection) therefore latches, though its discarded bits never reach the software tests. TF-M
instead retries a failed software test with the next ring-oscillator length and then a doubled
`SAMPLE_CNT` (`cc3xx_noise_source.c:184-201`, `cc3xx_entropy.c:333-338`); here the parameters stay
the bench's, because retrying until a test passes would hide a failing source. After the latch,
`.harvest` mixes nothing and consumers get today's bytes, while `.collect` fails the consumers it
routes (table above), since the application opted in to the TRNG. One collection that is not
ready, or that a hardware test discarded, is not a failure. A collection not ready is never
counted toward the latch: under `.harvest` a bracket shorter than a collection is the normal case.
A source that never becomes ready is still reported, not silent: `top_up` returns `error.NotReady`
and `xor_fill` `error.Timeout` on every call, and `health()` shows collections started but none
harvested. `trng.health()` returns the latch, the test that set it, the parameters, and counters
(collections started, harvested, not ready, discarded by hardware tests, start read-back misses,
the current run of consecutive discards); the self-test prints them.

`.collect` entry points, a compile error with any other value:

Both run one collection bracket, the same code with a deadline D (a `hal.time` absolute), under
the start checks of Timing model: the bracket opens only if power-up, the start and the shutdown
fit; then each turn of the sample wait reads `hal.time` and `RNG_ISR` only if the turn, the
read-out with the health tests, and the shutdown fit; a turn that reads `EHR_VALID_INT` or an
error bit commits to its read-out or discard and the shutdown with no further check. The wait
also ends after `trng_wait_bound` turns, so a `hal.time` that stops advancing cannot hold the
call. A wait that ends without a ready or error bit leaves the collection not ready: dropped,
counted as not ready, never a discard and never a Fault, since the TRNG's pace is not a hung
engine. The wait has no re-read: a re-read is one more turn, and the start check decides it like
any other.

- `top_up()`: returns `error.TrngFailed` at once when a failure is latched, and returns at once when
  the buffer is full. Otherwise one bracket with D = the entry reading + `top_up_budget`. A
  collection not ready returns `error.NotReady`; a hardware discard also returns `error.NotReady`,
  or `error.TrngFailed` if it set the latch; a block that never signs on within C_up returns
  `error.HardwareFault` (Timing model, 7); `error.Busy` is unreachable from the loop, since no
  call is open there. The application calls it from its loop, beside `service`, while it wants
  the buffer full: on `NotReady` it calls again later, on `TrngFailed` it stops (the latch holds
  until reset, and the BLE draws then fail as in the consumer table), on `HardwareFault` it may
  call again, and the next call starts with a fresh power-up. A whole `top_up` call is held to the
  BLE slice like a unit: a gate reading of a call can exceed its true time by one quantum q, so
  own work plus the preemption P in the call must stay within 1 ms − 2q for the reading to stay at
  most the step threshold of 1 ms − 32 µs ([nrf-ble.md](nrf-ble.md), Gate thresholds). The default
  `top_up_budget` is 500 µs, half the slice, as the slice is half the `service` target; it leaves
  an allowance A_P = 1 ms − 2q − `top_up_budget` = 436 µs for P. A_P is a design choice: MPSL's
  handler time per connection event is unpublished (unverified), and the beside-BLE run (Test
  plan) is what tests it. A comptime assert keeps `top_up_budget` at or above the opening
  reservation (Timing model), so the opening check cannot fail. Its sample window is what the
  budget leaves after the fixed steps (W_top, Timing model): when a collection's time T_col is at
  most W_top − C_turn, every call that opens a bracket and is not preempted yields, unless the
  hardware discards the collection; preemption shortens the window by its length; above that
  T_col, a call may or may not yield, and the throughput row reports the share that do.
- `xor_fill(out, deadline)`: returns `error.TrngFailed` when a failure is latched, before or during
  the fill. Its first step is the XOR of harvested bytes into `out`, started only if it fits before
  `deadline`; otherwise it returns `error.Timeout` with `out` unchanged. Then it runs one bracket
  per collection with D = `deadline` while `out` is not covered, and XORs 24 bytes per collection
  as part of that collection's read-out step; a hardware discard goes on to the next bracket. The
  last collection's bytes beyond the request go to the harvest buffer as far as it has room, the
  rest zeroed and dropped, as in step 3. It returns success once `out` is covered, whatever
  `hal.time` reads by then: the work was started before the deadline (Timing model). When a start
  check fails with `out` not covered it returns `error.Timeout` with a prefix XORed, as
  `hal.rng.fill` returns a prefix; a block that never signs on within C_up returns
  `error.HardwareFault`, also with the prefix so far. It blocks the foreground, so in the BLE and Thread image it
  counts toward the hold limit (Timing budget). OpenThread reaches it from `f_rng`, which runs
  between hooks, never inside one, so `in_call` is clear; were it not, `Busy` maps to
  `EntropyUnavailable`.

Power: `.off` and `.harvest` add no powered time. `.harvest` runs the noise source only inside a
bracket already open and turns it off, clears `RNG_ICR` with the RNG clock still on, gates that
clock, then clears `ICR` and writes `ENABLE = 0` (step 4; PS, CRYPTOCELL, Power gating, Interrupt
handling), so the block powers down
when it did before, later only by the harvest's own register work. `.collect` holds `ENABLE = 1` for
each collection, and System ON IDLE waits for it (PS, CRYPTOCELL, Usage); that time per byte is what
the throughput row records.

Ownership: MPSL reserves neither the RNG peripheral nor the CRYPTOCELL on the nRF52 (`mpsl.rst`,
the reserved-peripheral list). In BLE images the RNG peripheral belongs to `entropy.zig`, and the
SDC reaches it only through `rand_poll` ([nrf-ble.md](nrf-ble.md), resource table); without BLE it
is `hal.rng`'s. The TRNG is `CC_RNG` inside the CRYPTOCELL, owned by `hal.cc310` within a `call`.
The two sources share no register, and the option changes nothing MPSL or the SDC use.

### Timing model

A deadline is a start-by rule, not a finish-by guarantee. Software decides only when to start
work: a handler that preempts the foreground after the last decision delays the end by its own
length, and no check the foreground makes can prevent that. A check placed before a register
access leaves the same window after it, so checking more often moves the overrun, never removes
it; failing a call whose deadline passed during its last step turns finished work into an error.
The driver therefore splits its work into steps with bounded costs and decides only whether to
start each one.

1. Steps. Each step's cost is the bench's worst with nothing preempting it, in whole µs (constants
   below), except C_up, which is a bound the call enforces (7). A started step runs to its end,
   and so does the shutdown it leaves pending; nothing inside a step reads the clock, and no time
   check sits between the register accesses of one step. A sample-wait turn is one step: its check,
   then its one `RNG_ISR` read.
2. Start check. Only `top_up` and `xor_fill` have a deadline D, a `hal.time` absolute. Before a step
   S they read `hal.time` once (reading r) and start S only if r + q + m + c(S) + c(pending) ≤ D,
   where q = 32 µs is the reading quantum (a reading can fall short of the true time by up to q,
   [nrf-ble.md](nrf-ble.md), Timing budget), m is the margin below, and c(pending) is the shutdown
   that must still run after S. A step that does not fit is not started, and the call goes to the
   shutdown already reserved.
3. What the bound says. With P the time spent in preempting handlers after the last start check
   that passed, the call's own work ends before D and the call returns before D + P. Preemption
   before that check does not extend the call: the readings include it, so it shortens the sample
   wait. P is outside the driver's budget and is not bounded by it; `hal.time` and `CYCCNT` both
   count it, so the BLE gate's step readings include it, as they do for every P-256 unit
   ([nrf-ble.md](nrf-ble.md), Slice budget). The bound holds as far as the constants hold: each is
   a bench worst (Test plan), and m covers only the paths named below.
4. No deadline elsewhere. P-256 units, the OpenThread hooks (`normalize_jac` with its whole
   inversion chain included) and `hash.block` have no deadline and no time check. Their cost is
   their fixed opcode or DMA sequence: a BLE unit kind is held to the slice by its size, checked on
   the gate (nrf-ble.md's split rule), and the hooks' time goes into the OT multiplication hold.
   Their waits keep the hang detector (`wait_bound` and one re-read, Timing budget), which tells a
   hung engine from a slow one and is never a time budget.
5. Supplemental harvest. In a P-256 or HASH bracket the harvest's cost was fitted at comptime, when
   the bench chose the harvesting kinds (Entropy). At run time the collection starts when the kind
   harvests, the buffer has room and no failure is latched; at the exit, after the operation has
   written its output, one `RNG_ISR` read decides between the read-out and the drop. Neither can
   fail or alter the operation.
6. Discards. A start check or `trng_wait_bound` that ends a sample wait leaves the collection not
   ready. Only an `RNG_ISR` error bit or a start read-back miss (counted in turns, step 1 of
   Entropy) is a hardware discard and counts toward `trng_max_discards`.
7. Power-up and faults. In a `top_up` or `xor_fill` bracket the `HOST_SIGNATURE` wait's bound is
   derived from C_up, not `wait_bound`: it gives up when C_up less the opening path, its re-read and
   the `IMR` write (that is, twice the bench's slowest power-up span) has passed in `CYCCNT` cycles
   since `ENABLE = 1`, re-reads once, and a block still not signed on is a
   fault. The fault exit (the exit sequence; no engine and no collection was started) fits inside
   R, which the opening check reserved, so a power-up that is slow, hung or preempted keeps the
   bound in 3, and the call returns `error.HardwareFault`. C_up is the measured opening path (from
   the `CYCCNT` read before the opening check's reading through `ENABLE = 1`), plus twice the
   bench's slowest power-up span, plus the re-read and the `IMR` write (design choice), so a healthy power-up
   slower than every sample still fits, and only one past twice the slowest faults. The power-up
   is the only wait in these brackets: the start read-back is a fixed number of turns and the
   sample wait is start-checked. Without `CYCCNT` the power-up wait ends by loop turns, which
   bound no time from above, so there the bound in 3 holds only for a power-up within C_up; the
   board has the counter (`cc310_timing` reads it on the XIAO nRF52840 and fails without it).

One clock for decisions: start checks read `hal.time`, the clock of the caller's deadline and of
the BLE gate. `CYCCNT` is the hang detector's counter in the waits it bounds, including the
power-up bound in 7, and the bench's instrument for the constants below; no start check reads it.

Constants: each is the worst over the bench's calibration pass with no radio stack running (Test
plan), measured in DWT `CYCCNT` cycles at 64 MHz, since `hal.time`, at q, cannot resolve them,
from a `CYCCNT` read taken just before the `hal.time` read that made the start check (so the
reading and its compare are inside the constant) to the next step's first access (so the code
between two steps belongs to the earlier one), and rounded up to
whole µs. `trng.step_costs` holds them (Code map), and the calibration pass fails if a measurement
exceeds the value held.

| Symbol | Interval it spans |
| --- | --- |
| C_up | from the `CYCCNT` read before the opening check's `hal.time` reading, through the compare, `call` entry, `in_call`, the counter enable and `ENABLE = 1` (the measured opening path), then the bound of 7: the `HOST_SIGNATURE` wait at its bound, timed from `ENABLE = 1`, its re-read and the `IMR` write; the bound is set from the bench's slowest span from `ENABLE = 1` to the `HOST_SIGNATURE` read that matches |
| C_start | `RNG_CLK = 1` through `NOISE_SOURCE = 1`, with the start read-back taken at `trng_start_turns` turns: the measured writes plus `trng_start_turns` times the measured cost of one read-back turn, since the board cannot force a miss |
| C_turn | one sample-wait turn: a `hal.time` reading, the compare and one `RNG_ISR` read |
| C_harvest | after a ready turn: six `EHR_DATA` reads, the health tests over 192 bits, and the append (`top_up`) or the XOR of up to 24 bytes into `out` and the append of the rest (`xor_fill`) |
| C_off | `NOISE_SOURCE = 0`, the `AUTOCORR_ERR` check and, when set, its RNG reset and clock restore, `RNG_ICR`, `RNG_CLK = 0` |
| C_exit | `ICR`, `ENABLE = 0` |
| C_mix | `xor_fill`'s first step: the XOR of up to 32 harvested bytes into `out` |
| m | margin, added once to every start check: 8 µs (512 cycles), a design choice, for what the calibration pass cannot sample: C_off's `AUTOCORR_ERR` reset and clock restore (the autocorrelation test is bypassed, so no bench collection sets the bit), C_harvest's latch path, which zeroes the buffer, and instruction-cache refills after a preempting handler has evicted a step's code, which land in the step, not in P. These paths are not measured; that m covers them is unverified |
| C_kind | a P-256 or HASH bracket of one kind, `call` entry to return, with and without the harvest; no start check uses it |

With R = C_off + C_exit, the shutdown every TRNG step leaves pending:

| Step | Start check: r + q + m + … ≤ D | If the check fails |
| --- | --- | --- |
| `xor_fill`'s first XOR | C_mix | `error.Timeout`, `out` unchanged |
| open a bracket: power-up and the TRNG start | C_up + C_start + R | `xor_fill`: `error.Timeout` with the prefix so far; `top_up`: cannot fail (below) |
| one sample-wait turn | C_turn + C_harvest + R | no more turns: not ready, then R |
| read-out after a ready turn, or discard after an error bit | none: the turn's check reserved it | — |
| shutdown R, or the power-up fault exit | none: every check reserved R | — |

`top_up`'s opening check uses the entry reading r₀ that set D = r₀ + `top_up_budget`, so it passes
exactly when `top_up_budget` ≥ q + m + C_up + C_start + R. Both sides are comptime, so `Driver`
asserts it through `top_up_budget_fits`, and a budget below the sum, or constants that outgrow
it, do not compile (Code map, Spec rules).

`top_up`'s sample window. The entry reading r₀ can fall short of the true entry time by up to q,
so `NOISE_SOURCE = 1` happens by true time r₀ + q + C_up + C_start. A turn whose reading is taken
at true time t passes for sure when t ≤ D − q − m − C_turn − C_harvest − R. With no preemption,
the window from `NOISE_SOURCE = 1` to the latest turn sure to pass is therefore at least

W_top = `top_up_budget` − 2q − m − C_up − C_start − C_turn − C_harvest − R,

and the call reads a ready bit when a collection's time T_col ≤ W_top − C_turn (the bit can set
just after a turn read it). A call with a T_col above that may still yield, when its readings lag
less than q; nothing is promised for it. Preemption during the window shortens it by its length.

Worst case per entry point:

| Entry point | Deadline | Own work, no preemption | Return, with preemption P | `HardwareFault` path |
| --- | --- | --- | --- | --- |
| `top_up` | entry reading + `top_up_budget` (default 500 µs) | under `top_up_budget`; a call that opens a bracket yields when T_col ≤ W_top − C_turn, unless the hardware discards the collection (above) | before D + P | as every other path (7): before D + P |
| `xor_fill` | the caller's | ends before the deadline; one collection per bracket, each bracket's sample window as long as the deadline leaves | before the deadline + P | same |
| BLE unit | none | C_kind, with the harvest when the kind harvests; read on the gate at most 1 ms − 32 µs | C_kind + P; the gate's step reading includes P | `wait_bound` per wait that faults, plus the fault reset |
| OT hook, `hash.block` | none | C_kind; `normalize_jac` runs the whole inversion chain, with no ceiling | C_kind + P | same |

### Phases

| Phase | Hardware doing | Entered by | Left by | Owner of the transition |
| --- | --- | --- | --- | --- |
| Off | `ENABLE = 0`; System ON IDLE allowed | reset; the exit sequence | `call` writes `ENABLE = 1` | foreground |
| Powered | block on, `IMR` all masked, the engine's clock on (`CC_MISC.PKA_CLK` or `HASH_CLK` and `DMA_CLK`), engine idle | `HOST_SIGNATURE` reads its reset value 0x20E00000 (SVD) after `ENABLE = 1` | an opcode or DMA start; the exit sequence | foreground |
| Busy (PKA) | PKA running; PKA SRAM blocked to the CPU (PS, CRYPTOCELL, Internal memories) | an opcode write | `PKA_DONE` reads 1 | foreground (polls) |
| Busy (HASH) | DMA feeding the block, HASH compressing | the `CC_DIN` length write | `MEM_TO_DIN_INT` and `HASH_BUSY = 0` | foreground (polls) |
| Collecting (TRNG), with `cc310_trng` only; alongside Powered, Busy (PKA) and Busy (HASH) | RNG clock and noise source on, the EHR filling | `NOISE_SOURCE = 1` after the start writes, once `SAMPLE_CNT` read back within `trng_start_turns` (a miss: no collection, a hardware discard, the RNG clock still turned off as below) (Entropy) | the harvest read at the bracket's exit, the end of a sample wait in `top_up` and `xor_fill` (a ready or error bit, a start check that fails, or `trng_wait_bound` turns), or the drop of a collection not ready or discarded; then `NOISE_SOURCE = 0`, `RNG_ICR` with the RNG clock on, `RNG_CLK = 0`, then `ICR` and `ENABLE = 0`; on a fault path, the same writes in the fault exit | foreground (one status read at a P-256 or HASH bracket's exit, or start-checked turns in `top_up` and `xor_fill`, Timing model) |
| Fault | engine state unknown | a wait passes its bound and its re-read still shows not done; `AHB_ERR_INT` | PKA: `PKA_SW_RESET`, waiting for `PKA_DONE` (as TF-M does, `cc3xx_pka.c:177-181`). HASH: `HASH_SW_RESET` (resets the HASH engine), `DIN_SW_RESET` (resets the DIN DMA engine), `DIN_FIFO_RESET` (clears the DIN FIFO), SVD descriptions; the first two take 4 CPU clock cycles (SVD), so they are not polled. Then the exit sequence. The next call still reloads everything (below) | foreground |

### Ownership

| Resource | Owner | Others | Guard |
| --- | --- | --- | --- |
| CRYPTOCELL `ENABLE`, `CC_*` registers, PKA SRAM | `hal.cc310`, inside one `call` | nobody; MPSL's reserved peripherals do not include the CryptoCell (`mpsl.rst`) | one foreground context |
| `in_call` | `hal.cc310` | — | foreground only |
| CRYPTOCELL interrupt | none (masked) | — | — |
| `hal.time` | read by `top_up` and `xor_fill` for their start checks (Timing model), never by a P-256 or HASH bracket | every other reader; the driver never writes it | read only |
| DWT `CYCCNT` | read by `hal.cc310` for wait bounds (the power-up bound C_up in a `top_up` or `xor_fill` bracket included), and by the bench self-tests for the step constants (Timing model), through core's `cpu.dwt_cycle_counter` (`core/src/cpus/cortex_m.zig`): `enable()` on entry to `call` (sets `TRCENA` and `CYCCNTENA` if off, leaves them on), then `read()` | debuggers, profilers and `hal.usbd` use the same free-running counter | never written or reset; `enable()` returning `error.CycleCounterUnavailable` (`NOCYCCNT`) makes the waits end by loop turns alone (Timing budget), as `hal.usbd` does (`usbd.zig:280-282`); the TRNG power-up bound then holds only for a power-up within C_up (Timing model, 7) |
| RAM staging block (64 bytes) | `hal.cc310.hash`, inside one `call` | — | foreground only |
| ECB | MPSL in BLE images, `hal.ecb` otherwise | unchanged | — |
| RNG peripheral | BLE entropy pool (`entropy.zig`), or `hal.rng` | unchanged: the SDC reaches it only through `rand_poll`; MPSL does not reserve it (`mpsl.rst`) | — |
| `CC_RNG` registers, noise source, EHR | `hal.cc310.trng`, inside one `call`, with `cc310_trng` other than `.off` | nobody; MPSL does not reserve the CRYPTOCELL | one foreground context; noise source off and `RNG_ICR` cleared while clocked, then the RNG clock gated, before `ICR` and `ENABLE = 0` on every exit |
| Harvest buffer (32 bytes), health-test counters, latch | `hal.cc310.trng`: written in `call` (harvest) and by `mix` (consumes and zeroes) | read by `health()` | foreground only; `mix` runs outside any `call` |
| BLE job table, accumulator and scalar | the BLE provider, in RAM | the PKA holds a copy only inside one unit, so an OpenThread call between two BLE units cannot corrupt the job | foreground only |
| Mbed TLS points (`mbedtls_mpi`) | Mbed TLS | the glue copies them in and out within one hook call | foreground only |

### Events × phases

Collecting (TRNG) runs alongside the other phases; its column says what the event means for a
collection in progress.

| Event | Off | Powered | Busy (PKA) | Busy (HASH) | Fault | Collecting (TRNG) | Cleared |
| --- | --- | --- | --- | --- | --- | --- | --- |
| `PKA_DONE` = 1 (status, not latched) | — | — | to Powered; next opcode or SRAM access | — | after `PKA_SW_RESET`: reset done | no effect | not latched |
| `PKA_PIPE` ready (status) | — | — | next opcode may be written | — | — | no effect | not latched |
| `IRR.PKA_INT` | cannot latch (off) | latches on PKA completion; masked, never read | same | — | same | no effect | `ICR` in the exit sequence; a stale bit is harmless because nothing waits on it |
| `IRR.MEM_TO_DIN_INT` | — | — | — | DMA input done: wait for `HASH_BUSY = 0` | — | no effect | written to `ICR` before the DMA length write that starts the block (TF-M clears before each trigger, `cc3xx_dma.c:177-178`), and again in the exit sequence |
| `IRR.AHB_ERR_INT` (DMA bus error) | — | — | — | to Fault at once | already in Fault | the collection is dropped with the fault exit | before the DMA length write, with `MEM_TO_DIN`; in the exit sequence |
| `HASH_BUSY` = 0 (status) | — | — | — | after `MEM_TO_DIN_INT`: read `HASH_H`, to Powered | — | no effect | not latched |
| `IRR` DMA bits not used (`SRAM_TO_DIN`, `DOUT_TO_SRAM`, `DOUT_TO_MEM`) | — | masked, ignored | ignored | ignored | ignored | ignored | `ICR` in the exit sequence |
| `IRR.RNG_INT` | cannot latch | without a collection the RNG is not clocked, so it cannot latch; with one, it may latch from an `RNG_ISR` bit; masked, never read | same | same | same | latched or not, never read: the TRNG is read through `RNG_ISR` | `RNG_ICR`, then `ICR`, in the exit sequence (PS power gating). A call that clocked the RNG writes `RNG_ICR` before `RNG_CLK = 0` (Entropy, step 4), so that clear never depends on an unclocked write; in a call that did not, no `RNG_ISR` bit can be set (reset value 0, SVD, and every clocked call cleared them), so whether its unclocked `RNG_ICR` write lands (unverified) does not matter |
| `RNG_ISR.EHR_VALID_INT` (192 bits ready) | — | — | — | — | — | at the exit: read `EHR_DATA`, health tests, append what fits; in `top_up` and `xor_fill`: ends the wait | `RNG_ICR` before `NOISE_SOURCE = 1`, and at the exit with the RNG clock still on |
| `RNG_ISR.CRNGT_ERR_INT` | — | — | — | — | — | collection discarded and counted as a hardware discard; the `trng_max_discards`-th in a row latches (Entropy, Health tests) | same |
| `RNG_ISR.VNC_ERR_INT`, `AUTOCORR_ERR_INT`, `WATCHDOG_INT` | — | — | — | — | — | von Neumann and autocorrelation bypassed, so not expected; `WATCHDOG_INT` with `RNG_WATCHDOG_VAL` at its reset value 0 is unverified (the bench sweep records whether it sets); each handled as CRNGT | `RNG_ICR`; `AUTOCORR_ERR` by `RNG_SW_RESET` before exit (SVD) |
| `SAMPLE_CNT` not read back within `trng_start_turns` | — | — | — | — | — | no collection: a hardware discard, as CRNGT; the bracket's own operation goes on; not a wait past its bound, never a Fault | — |
| `RNG_ISR.DMA_DONE_INT` | — | — | — | — | — | cannot set: the RNG DMA is not used | `RNG_ICR` |
| no `EHR_VALID_INT` at a P-256 or HASH bracket's exit | — | — | — | — | — | not ready: dropped and counted, no wait | — |
| a wait passes its bound (cycles, or loop turns) | — | (`HOST_SIGNATURE`; in a `top_up` or `xor_fill` bracket its bound is C_up, Timing model) re-read once: done → go on; not done → Fault | re-read `PKA_DONE` or `PKA_PIPE` once: done → go on; not done → Fault | re-read `MEM_TO_DIN_INT`, `AHB_ERR_INT` and `HASH_BUSY` once: done → go on; `AHB_ERR` or not done → Fault | `PKA_DONE` after `PKA_SW_RESET`, re-read once: not done → skip to the exit sequence | not this row: the sample wait in `top_up` and `xor_fill` has no hang bound and no re-read (next rows). The start read-back is not a bounded wait (its own row) | — |
| a start check fails (`top_up`, `xor_fill` only; Timing model) | the opening check: no bracket is opened; `xor_fill` returns `error.Timeout` (`top_up`'s cannot fail: `Driver`'s comptime assert, Timing model) | — (P-256 and HASH brackets make no start check) | — | — | — | the sample wait ends: not ready, counted as not ready, never a discard, never a Fault; then the shutdown; `top_up` returns `error.NotReady`, `xor_fill` goes on to its next opening check | — |
| `trng_wait_bound` turns pass in a sample wait | — | — | — | — | — | as a failed start check: not ready, then the shutdown; `xor_fill` goes on to the next bracket while a start check passes | — |
| a preempting handler runs | — | the current step is delayed and runs to its end; no check is made; a wait's re-read keeps a finished operation from becoming a Fault | same | same | same | the current step (the start read-back included) is delayed and runs to its end; the next start check sees the time and may end the sample wait: not ready, never a discard | — |
| CRYPTOCELL interrupt | masked | masked | masked | masked | masked | masked (`RNG_IMR` all masked as well) | — |
| an ISR | does not enter the driver (IPSR assert) | same | same | same | same | same | — |
| system reset | Off | Off (`ENABLE` resets to 0) | Off | Off | Off | Off; the health tests' RAM state and the latch reset, so the startup test runs again | — |

Correctness after a fault never depends on what `ENABLE = 0` resets (the PS does not say; it says
session keys are retained until CRYPTOCELL is disabled): every call starts the PKA with
`PKA_SW_RESET` and loads every register it uses, and every hash call loads `HASH_H`, the mode and
the DMA source and length before its block. The HASH fault exit's `DIN_SW_RESET` and
`DIN_FIFO_RESET` matter because reloading does not stop a DIN DMA left busy by a timeout or a bus
error, nor empty a FIFO holding part of the failed block.

### Entry points × phases

`call` is the only way in; every row below is one `call`. "Busy" means `call` returns
`error.Busy` because `in_call` is set; by the invariants no path does this, and the host test
`cc310: nested call returns Busy and leaves the block on` checks the guard itself.

| Entry point | Caller | Off | Powered | Busy (PKA) | Busy (HASH) | Fault | Collecting (TRNG) |
| --- | --- | --- | --- | --- | --- | --- | --- |
| `cc310_job` unit `table`, `add`, `dbl`, `invert`, `encode` | `ble/crypto.zig` step, from `service` | run (with `.harvest`, also a collection if this kind harvests) | `Busy` | `Busy` | `Busy` | `Busy` | `Busy` |
| `cc310_job` unit `draw` | same | run (CPU only, no `call`; with `cc310_trng`, then `trng.mix`) | run | run | run | run | run |
| `double_jac` | Mbed TLS, inside `process` or an `ot*` call | run (as the BLE units) | `Busy` | `Busy` | `Busy` | `Busy` | `Busy` |
| `add_mixed` | same | run (same) | `Busy` | `Busy` | `Busy` | `Busy` | `Busy` |
| `normalize_jac` (also once per point for `normalize_jac_many`) | same | run (same) | `Busy` | `Busy` | `Busy` | `Busy` | `Busy` |
| `hash.block` | `mbedtls_internal_sha256_process` | run (same) | `Busy` | `Busy` | `Busy` | `Busy` | `Busy` |
| `trng.top_up` (`.collect`) | the application's loop | run: one bracket with D = entry + `top_up_budget`, start-checked steps, own work ending before D (Timing model); returns success with a harvest, or at once when the buffer is full; `NotReady` (not ready, or a hardware discard), `TrngFailed` when a failure is latched or this collection latched one, `HardwareFault` when power-up passes C_up (Entropy, `.collect` entry points) | `Busy` | `Busy` | `Busy` | `Busy` | `Busy` |
| `trng.xor_fill` (`.collect`) | the application's `Owner.entropy`, from `otPlatEntropyGet` (the Mbed TLS entropy poll for the CTR_DRBG) | run: the first XOR if it fits, then one bracket per collection while `out` is not covered and the opening check passes; success once covered, `Timeout` when a check fails first, `TrngFailed` when latched, `HardwareFault` when power-up passes C_up | `Busy` | `Busy` | `Busy` | `Busy` | `Busy` |
| `trng.mix` | `crypto.zig` draws; the application's `Owner.entropy` | run (RAM only, no `call`) | run | run | run | run | run |
| `trng.health` | the application, the self-test | run (RAM only) | run | run | run | run | run |
| `grp_capable`, `ecp_init`, `ecp_free` (glue) | Mbed TLS | run (no hardware) | run | run | run | run | run |

### Timing and size budget

| Item | Value | Source | Used in |
| --- | --- | --- | --- |
| CPU clock | 64 MHz | nRF52840 PS, CPU, Electrical specification (CPU performance) | wait bounds in DWT cycles |
| BLE unit, every kind | target 1 ms | [nrf-ble.md](nrf-ble.md), Slice budget | unit sizes; `selftest_p256` and the BLE gate report each kind's worst |
| Any single wait (`HOST_SIGNATURE`, `PKA_DONE`, `PKA_PIPE`, `MEM_TO_DIN_INT`, `HASH_BUSY`, the PKA reset) | `Driver(.{}).wait_bound` = 64 000, except the `HOST_SIGNATURE` wait of a `top_up` or `xor_fill` bracket, whose bound is C_up (Timing model, 7): the wait gives up when 64 000 `CYCCNT` cycles (1 ms) have passed or after 64 000 loop turns, whichever comes first, then re-reads its status once (Invariants). A turn is a volatile load, a compare and a branch, so no fewer than three cycles (`usbd.zig:84-92` reasons the same way), and the turn bound alone, used when `CYCCNT` is unavailable, is never under 1 ms | derived: no wait may outlast the unit it is part of; the measured worst opcode and power-up times are recorded beside it. `CYCCNT` also counts time spent in preempting handlers (MPSL, USB; nrf-ble.md's gate figures include it), so the bound is a hang detector, not a timing check; the re-read keeps a preempted wait whose operation finished from becoming a Fault. The TRNG sample wait is not one of these waits (Timing model) | Fault |
| Wait bound in test images | `cc310_timing`: `Driver(.{ .wait_bound = 64_000_000 })`, 1 s, so an operation over 1 ms (the `MODEXP` inversion the design first planned, a `normalize_jac` call) is measured, not faulted; the forced-fault test: `.opcode_wait_bound = 0`, which applies to the opcode waits (`PKA_DONE`, `PKA_PIPE`, `MEM_TO_DIN_INT`, `HASH_BUSY`) only, while the power-up and reset waits keep `wait_bound`, so the fault the test sees is the opcode wait's | design choice | `cc310_timing`; the fault test in the test plan |
| OT hook call (`double_jac`, `add_mixed`, `normalize_jac`, `hash.block`) | target 1 ms each, measured; `normalize_jac` longer, since it runs the whole inversion chain (BLE P-256 on the PKA, Inversion). No ceiling is enforced at run time on any of them (Timing model) | same derivation | per-call time in the `cc310_timing` self-test; the OT multiplication hold |
| Inversion method | the `MODMUL` and `AND` square-and-multiply chain over p − 2, for the BLE `invert` units and the `normalize_jac` hook; `MODEXP` not used. Decided by `cc310_timing` on the XIAO nRF52840: the whole `MODEXP` `invert` unit read over the BLE gate's step threshold of 1 ms − 32 µs | `cc310_timing` self-test, the deciding measurement; the threshold from [nrf-ble.md](nrf-ble.md), Gate thresholds | BLE P-256 on the PKA (Inversion); `invert_units` |
| OT multiplication hold (one `mbedtls_ecp_mul` or `_muladd`) | the per-operation double, add and normalize hook counts reported by `cc310_kat` times the measured per-hook time, plus Mbed TLS's software between hooks | derivation; measured on the board | the coexistence pass criterion below |
| Longest foreground hold in the BLE and Thread image during an EC-JPAKE join | below 200 ms | design reading of `mpsl.h`'s "a few hundred ms", the hard limit [nrf-ble.md](nrf-ble.md) takes (Latency target); software today holds seconds ([openthread.md](openthread.md) timing row) | test plan; over the limit → decision 7 |
| `ENABLE` power-up to the first register access | measured (`HOST_SIGNATURE` poll count, and the span in `CYCCNT` cycles) | the PS CRYPTOCELL chapter gives no figure | the first wait's bound; C_up, the opening path plus twice the slowest span plus the re-read and the `IMR` write (Timing model, 7) |
| SHA-256 block | faster than software including power-up and the staging copy, or decision 3 leaves it off | to be measured | decision 3 |
| TRNG start read-back | at most `trng_start_turns` = 8 turns (two register writes and a read each); the turns taken are measured. Not a wait past a bound: a miss drops the collection, never the operation. One step: never cut short by a time check, so a miss is the hardware's | design choice over the 4-cycle `RNG_SW_RESET` (SVD); `cc310_trng` self-test | Harvest cost inside a bracket; hardware discards |
| TRNG collection (192 bits) | to be measured per `ROSC_LEN` and `SAMPLE_CNT` over the bench sweep; at least 192 × `SAMPLE_CNT` CPU cycles if each sample gives one raw bit (unverified) | `cc310_trng` self-test; SVD `SAMPLE_CNT`; the PS gives no figure | the choice of `ROSC_LEN` and `SAMPLE_CNT`; the harvesting kinds; `trng_wait_bound` |
| TRNG hardware-discard rate | to be measured per parameter set over the sweep: the share of collections discarded by CRNGT, the other hardware bits or a start miss, and whether `WATCHDOG_INT` ever sets with `RNG_WATCHDOG_VAL` at 0 | `cc310_trng` self-test | `trng_max_discards` (Health tests) |
| TRNG throughput | to be filled from the bench: bytes per second of `xor_fill` with the chosen parameters, with and without the startup test, and the share of each bracket kind's brackets that harvest under `.harvest` | `cc310_trng` self-test | `.collect`'s powered time per byte; whether every unpreempted `top_up` yields (T_col ≤ W_top − C_turn, Timing model), and the share of `top_up` calls that yield; the OT entropy deadline the application passes |
| Harvest cost inside a bracket | per bracket kind, three figures with their sample counts: C_start, the exit read-out when ready (`RNG_ISR` read and C_harvest), the exit when not ready (`RNG_ISR` read); plus C_off. A kind whose brackets are all shorter than a collection has no ready read-out and is excluded from the set; a kind whose brackets all outlast the slowest collection has no not-ready exit, which is the `RNG_ISR` read the ready exit starts with, so its ready figure bounds it. Every BLE unit kind in the harvesting set stays under the step threshold of 1 ms − 32 µs | `cc310_timing` with `.harvest` (Test plan) | the harvesting set, chosen at comptime (Entropy) |
| TRNG step constants | C_up, C_start, C_turn, C_harvest, C_off, C_exit, C_mix (Timing model): each the worst over the calibration pass with no radio stack running, in DWT `CYCCNT` cycles at 64 MHz from a `CYCCNT` read just before the `hal.time` read that made the start check, rounded up to whole µs; C_up is the measured opening path up to `ENABLE = 1` plus twice the slowest power-up span plus its re-read and `IMR` write. Margin m = 8 µs, a design choice for the paths the bench cannot sample (Timing model); that it covers them is unverified. Held in `trng.step_costs`, provisional until the calibration pass | `cc310_trng` self-test, calibration pass; m: design choice | the start checks; W_top; `Driver`'s comptime assert `top_up_budget` ≥ q + m + C_up + C_start + R |
| Preemption P | outside the driver's budget and not bounded by it: MPSL's handler time per connection event is unpublished (unverified, [nrf-ble.md](nrf-ble.md)). A call returns before D + P, P being the handler time after its last passing start check | Timing model | stated; the gate's readings include it |
| `trng_wait_bound` | turns per sample wait: covers the sweep's slowest valid collection at the chosen parameters, so it only ends a wait whose clock has stopped | `cc310_trng` sweep | the sample wait |
| `top_up` call | own work under `top_up_budget`, default 500 µs, half the slice; returns before D + P; every unpreempted call that opens a bracket yields when T_col ≤ W_top − C_turn (Timing model). A gate reading can exceed the true time by q, so the reading stays at most the step threshold of 1 ms − 32 µs while own work plus P stays within 1 ms − 2q: the default leaves a preemption allowance A_P = 1 ms − 2q − `top_up_budget` = 436 µs | derivation from the slice budget and gate thresholds ([nrf-ble.md](nrf-ble.md)) and the constants row; A_P is a design choice, since MPSL's handler time per connection event is unpublished (unverified) | BLE slice budget: its gate reading, P included, is checked as a unit's is, in the beside-BLE run. A reading over the threshold fails that run and goes to David with the reading and the call's path; `top_up_budget` changes only by a decision recorded here, never by subtracting one run's excess |
| `xor_fill` call | own work ends before the caller's deadline; returns before the deadline + P (Timing model); the throughput row gives the time a request takes | derivation from the throughput row | the hold limit of the BLE and Thread image (above) |
| Opcode timing, per opcode used on secret data | |t| < 4.5 between fixed and random operands | dudect (Reparaz, Balasch, Verbauwhede 2017) | Constant time |
| Flash | the driver's own code; with the BLE backend, the software P-256 tables become dead and drop out | measured by size diff against the opt-out image | — |
| RAM | the 64-byte staging block, the BLE job's table and accumulator (as today); with `cc310_trng`, the 32-byte harvest buffer and the health tests' counters; the PKA's 4 kB SRAM and the RNG engine's 2 kB SRAM (unused: no RNG DMA) are inside the peripheral | nRF52840 PS, CRYPTOCELL, Internal memories | — |

### Spec rules

| Rule | Source | Where | Test |
| --- | --- | --- | --- |
| DMA reaches SRAM only, not flash or QSPI | nRF52840 PS, CRYPTOCELL, Direct memory access (DMA) | `hash.block` copies every block into the staging buffer | host: `cc310 hash: DMA source is the staging block`; board: KAT from a flash constant |
| Power gating: no pending task, clear `RNG_ICR` and `ICR`, then `ENABLE = 0`; `RNG_ICR` before `ICR`; System ON IDLE waits for CRYPTOCELL to be disabled | nRF52840 PS, CRYPTOCELL, Usage, Power gating, Interrupt handling | exit sequence, on every path | host: `cc310: every exit path writes RNG_ICR, ICR, ENABLE = 0 in order`; board: `ENABLE` reads 0 after each operation |
| PKA SRAM is blocked while the PKA runs | nRF52840 PS, CRYPTOCELL, Internal memories | wait for `PKA_DONE` before every SRAM read or write | host: emulator rejects an SRAM access while busy |
| Clear a latched event before the action that sets it | DRIVER_DESIGN §3 | `MEM_TO_DIN` and `AHB_ERR` in `ICR` before the DMA start | host: register-trace order |
| A DMA bus error fails the call | SVD `CC_HOST_RGF.IRR.AHB_ERR_INT` (bit 8) | poll `MEM_TO_DIN_INT` or `AHB_ERR_INT` | host: emulator raises `AHB_ERR`; `HardwareFault`, block off |
| A HASH fault resets the HASH engine, the DIN DMA engine and the DIN FIFO; each engine reset takes 4 CPU clock cycles | SVD `CC_HASH.HASH_SW_RESET`, `CC_DIN.DIN_SW_RESET`, `CC_DIN.DIN_FIFO_RESET` descriptions | HASH fault exit | host: register trace of the fault exit after an `AHB_ERR` and after a missed bound |
| A wait that passes its bound re-reads its status once and succeeds if the operation finished; without `CYCCNT` it ends by loop turns | this design (Timing budget) | the one wait helper in `cc310.zig` | host: `cc310: a wait finished at its bound is not a fault` (the emulator finishes the operation between the bound and the re-read), and the same wait with a counter that never advances ends by turns |
| SHA-256 compression only; padding and length are Mbed TLS's | FIPS 180-4 §5.1, §6.2.2 | `hash.block` | board: CAVP SHA-256 byte vectors through Mbed TLS |
| Complete addition and doubling, a = −3 | Renes, Costello, Batina 2015, Algorithms 4, 5, 6 | `cc310/p256.zig` | host: emulator results against `P256.add`, `P256.dbl` for random, equal, opposite and identity operands |
| P + 0 = P, 0 + Q = Q, P + P = 2P, P + (−P) = 0 in Mbed TLS's encoding (zero is X = 1, Y = 1, Z = 0) | `ecp.c:641-646`, `:1607-1640` | `add_mixed` glue and hook | host: `openthread crypto: add_mixed hook matches software` (same Mbed TLS build, null hook against a fake hook over `std.crypto`) for each case, with R aliasing P and Q |
| Q.Z ∉ {0, 1}, or Q.Z with no limbs → `BAD_INPUT_DATA` | `ecp.c:1607-1627` | `add_mixed` glue | host: same test |
| `normalize_jac` never sees Z = 0; `normalize_jac_many` never sees T_size < 2 and rejects a zero point | `ecp.c:1313`, `:1361-1362`; `ecp_internal_alt.h` contract | glue | host: a zero point after other entries is rejected with `BAD_INPUT_DATA`, and every entry, the earlier ones given with Z ∉ {0, 1} so that a normalization would change them, is byte-identical to its input; the Mbed TLS software result is checked separately |
| `free` after a faulted hook is safe | `ecp.c:2650-2653`, `:2858-2861`; the ALT contract (`ecp.c:34-58`) | `ecp_free` touches no hardware | host: fault injected in a hook, then `mbedtls_ecp_mul` returns `HW_ACCEL_FAILED` and the next call succeeds |
| Constant time: fixed unit and opcode trace, no flag reads, no `MODINV`/`DIV` | this design (Constant time) | `cc310_job`, `cc310/p256.zig` | host: `cc310_job: every scalar runs the same unit and opcode trace`, `cc310 p256: hook traces are input-independent`; board: `cc310_timing` |
| Public key validation before use | SEC 1 v2 §3.2.2; Bluetooth Core Vol 3 Part H §2.3.5.6.1 | BLE `start_dh` (`P256.fromSerializedAffineCoordinates`); Mbed TLS `ecp_check_pubkey` | host: off-curve and zero peer keys rejected on both backends |
| Deterministic ECDSA | RFC 6979 | unchanged, Mbed TLS | board: RFC 6979 A.2.5 |
| HMAC, HKDF | RFC 2104, RFC 5869 | unchanged, over SHA-256 | board: through Mbed TLS self-tests |
| CCM, CMAC | NIST SP 800-38C, SP 800-38B | unchanged | — |
| Entropy source: the RNG peripheral stays the source of record; TRNG bytes only XORed in, once each | NIST SP 800-90B (the PS lists the TRNG as compliant with it, BSI AIS-31 and FIPS 140-2: CRYPTOCELL, Standards); this design (Entropy) | `trng.mix`, `trng.xor_fill`, the harvest's append | host: `cc310 trng: mix consumes each harvested byte once and zeroes it`; `cc310 trng: a collection appends only what fits and zeroes the rest` (buffer at 0, 8, 31 and 32 bytes, and `xor_fill`'s last collection); `.off` image byte-identical (Same bytes) |
| TRNG start: clock, `RNG_SW_RESET` (4 CPU clock cycles), `SAMPLE_CNT` read back before use, noise source off while configuring | SVD `CC_RNG.RNG_SW_RESET`, `SAMPLE_CNT`; TF-M `cc3xx_noise_source.c:94-140` | collection start | host: register trace; `cc310 trng: a start read-back miss drops the collection, not the operation` (the emulator never reads back: the read-back ends after `trng_start_turns` turns, a P-256 unit, a hook and `hash.block` still return their results, a hardware discard is counted, and `top_up` returns `NotReady`) |
| TRNG off before power-down, `RNG_ICR` cleared while clocked: `NOISE_SOURCE = 0`, `RNG_ICR`, `RNG_CLK = 0`, then `ICR`, `ENABLE = 0` | TF-M `cc3xx_noise_source.c:286-289` (clear with the clock on), `trng_finish` (`:142-149`); PS, CRYPTOCELL, Power gating, Interrupt handling | every exit of a call that turned the RNG clock on: success, fault exits, a start miss | host: `cc310 trng: an exit after RNG_CLK = 1 writes NOISE_SOURCE = 0, RNG_ICR, RNG_CLK = 0, ICR, ENABLE = 0 in order`, on each of those paths; `cc310: every exit path writes RNG_ICR, ICR, ENABLE = 0 in order` for calls without a collection |
| Hardware-test discards are bounded: `trng_max_discards` in a row latch | TF-M's attempt bound (`cc3xx_noise_source.c:263-281`); this design (Health tests) | `trng.zig` | host: `cc310 trng: consecutive hardware discards latch at trng_max_discards` (one short does not latch; a passing collection resets the run; not-ready collections neither count nor reset; each hardware bit and a start miss counts); `cc310 trng: a deadline is never a discard` (preemption injected at every point of the start read-back and the sample wait, over more calls than `trng_max_discards`: no discard is counted and nothing latches; the raw sweep reports those waits as timeouts) |
| `EHR_DATA` read only after `EHR_VALID_INT`, with no error bit | SVD `RNG_ISR`, `TRNG_VALID` | harvest | host: emulator with ready, not ready and each error bit |
| CRNGT active; von Neumann and autocorrelation bypassed; `AUTOCORR_ERR` cleared only by an RNG reset | TF-M SP 800-90B mode (`cc3xx_noise_source.c:416-420`); SVD `TRNG_DEBUG`, `RNG_ICR` | collection start | host: register trace |
| Startup test before first use; repetition count and adaptive proportion tests on every collected bit, cutoffs from α = 2⁻⁴⁰ and H = 0.5 | NIST SP 800-90B §4.3, §4.4.1, §4.4.2; TF-M `cc3xx_entropy.c` | `trng.zig` | host: `cc310 trng: health tests fire at their cutoffs` (runs one bit short of and at each cutoff, windows at both thresholds, the cutoffs recomputed from the formulas), and `cc310 trng: no byte is used before startup or after a failure`; board: raw samples through the SP 800-90B assessment tool estimate at least H |
| A deadline is start-by: a step starts only if r + q + m + c(step) + c(pending shutdown) ≤ D; a started step and its shutdown run to their end; only `top_up` and `xor_fill` check | this design (Timing model); DRIVER_DESIGN §5 | `top_up`, `xor_fill`, the bracket they share | host: `cc310 trng: start checks bound own work`, over an emulator whose clock advances by a per-access cost and by preemption injected at each access in turn: with none injected, the last register write of every call comes before D; with preemption injected after the last passing check, the call's result is the same as without it (success stays success) and it returns by D + P; after a failed check the only accesses are the reserved shutdown |
| `top_up` is rejected at comptime when `top_up_budget` < q + m + C_up + C_start + R, so its opening check cannot fail | DRIVER_DESIGN §5 (reject arguments the budget cannot serve); this design (Timing model) | `Driver`'s comptime assert through `top_up_budget_fits` | host: `cc310 trng: top_up_budget_fits at its boundary` (the predicate holds at the sum and fails one µs below it, for the default `step_costs` and for a test set), and a `top_up` built at the sum passes its opening check with the entry reading at its worst lag |
| In a `top_up` or `xor_fill` bracket the power-up wait ends within C_up; a block that does not sign on is a fault that keeps the bound | this design (Timing model, 7) | `call`'s power-up wait in TRNG brackets | host: `cc310 trng: power-up is bounded by C_up`: the emulator charges a cost for the opening path and matches `HOST_SIGNATURE` just before the bound and between the bound and the re-read (both succeed), or never (`HardwareFault`, the exit sequence written, the last access before D); with `CYCCNT` unavailable the wait ends by turns |
| `xor_fill` succeeds once `out` is covered, whatever the clock reads by then; with the first XOR not fitting it returns `Timeout` and leaves `out` unchanged | this design (Timing model, Entropy) | `xor_fill` | host: a request covered by the buffer with the clock past D − q − m − C_mix returns `Timeout`, `out` unchanged and the buffer kept; preemption injected during the last read-out still returns success |
| P-256 and HASH brackets read no clock and fail on no deadline; the harvest cannot fail or alter their operation | this design (Timing model, Invariants) | `call`, `trng.zig` harvest | host: the emulator's `hal.time` jumps by more than 1 ms at every access (its `CYCCNT` advances by the per-access cost only, so the hang detector sees no hang) of a BLE unit, each hook (`normalize_jac` with its whole inversion chain included) and `hash.block`, with `.off` and with `.harvest` and the TRNG ready, not ready and raising each error bit: every result is correct, no `HardwareFault`, and `hash.block`'s state equals the software compression's |
| No secret-dependent branch in the harvest or the health tests | this design (Entropy, Constant time) | `trng.zig` | host: the trace tests run with the emulator's TRNG on fixed ready patterns; board: `cc310_timing` with `.harvest` |

## Same bytes

The opt-ins are comptime and separate per consumer, the `with_ble` pattern in
`port/nordic/nrf5x/build.zig`:

- BLE: the HAL option `cc310_p256` (default off) makes `crypto.zig` import `cc310_job.zig`;
  otherwise it imports `p256_job.zig` as today, and nothing references `hal.cc310`, so lazy
  analysis leaves the driver out.
- OpenThread: the module options `p256_hooks` and `sha256_hook` (default off). Off, `Owner.p256`,
  `Owner.sha256_block` and `Node.Init.p256` are `void` (zero-size, no code, `{}` by default),
  `Node.Init` is `InitBase`, which has no `sha256_block`, so every existing `Node.init(.{…})`
  compiles unchanged (Interfaces), the ALT
  `-D` flags are not passed to the Mbed TLS compile, and `crypto.zig` exports no
  `mbedtls_internal_*` symbol (the exports sit in a `comptime` block under the options). So
  `Owner` (embedded in `Node`, built in `Node.init`) has the layout it has today.
- Entropy: the HAL option `cc310_trng` (default `.off`). Off, nothing references
  `hal.cc310.trng`, `crypto.zig`'s draws call no `mix` (the call sits under a comptime check), the
  `call` bracket has no collection steps, and `modules/openthread` has no TRNG option at all: the
  application's `Owner.entropy` function decides.

`scripts/image_compare.sh BASE HEAD` over every `examples/nordic/nrf5x` image proves it, as it did
for the BLE work.

## Test plan (Seeed XIAO nRF52840)

Rules every bench self-test below follows, so that a figure means what its row says:

- Interval. Every reported figure names the first and last event it spans and the workload it ran
  under, and prints its sample count beside it. A figure with no samples fails the test, never
  passes it: a check that measured nothing is not a pass. The rule holds for the figures the run's
  configuration can produce; a figure it cannot produce (a ready read-out for a kind whose brackets
  are all shorter than a collection, a not-ready exit for one whose brackets all outlast the
  slowest collection) is printed as such with its sample count and the reason, and the test's row
  says which figures a run is held to.
- Results reach the host. Every self-test image waits for the host to open its USB serial port
  (DTR set) before it runs or prints, so no result is printed into a closed port; a run whose host
  side closes and reopens the port gets the summary printed again. On the first bench run,
  `cc310_kat` results printed before the host opened the port were lost.
- Failure detail. A check that fails prints what it observed, the limit or expected value it
  compared with, and which comparison failed (for a call, the error it returned and the step it
  was in); a bare FAIL is a defect of the test. The first bench run's `cc310_fault` follow-up
  check failed with no detail.
- Own cost against wall time. A constant of Timing model is measured with no radio stack running,
  so no handler preempts it, in DWT `CYCCNT` cycles at 64 MHz from a `CYCCNT` read just before the
  `hal.time` read that made its start check (Timing model, Constants): `hal.time`, with its 32 µs
  quantum, cannot resolve them. A check that includes preemption (the BLE gate, `top_up` beside
  BLE) reads `hal.time` around the whole call, as the gate does, and says so.
- Counters per interval. A counter reported for an interval (BLE activity, harvest counts) is read
  and cleared once at the interval's start and read once at its end, by the one reader; a figure is
  never the difference of two clearing reads, nor of reads taken over other intervals.
- Hardware against software. The software baseline runs with every CC310 path off: the P-256 hooks
  null and SHA-256 through the software compression the KAT image links, so HMAC-DRBG inside
  deterministic ECDSA is software too. The hardware run turns on every path the image enables. Both
  run on the same inputs, and the timed interval spans the same calls on both sides: input
  generation and the measurement loop stay outside it, and a step one side needs (decoding and
  validating a peer point, say) is inside it on both sides or on neither.
- Yield. Harvest yield is measured during the workload as its consumers leave the buffer: only the
  workload's own draws take bytes, and no test code drains the buffer between steps. Per bracket
  kind it reports brackets run, collections started, harvested, not ready, and skipped because the
  buffer was full.

The tests:

- Host: the emulator-based tests named in Spec rules and Constant time; the Barrett-tag check;
  the OpenThread glue tests (special cases, aliasing, null hook, fault, zero point in
  `normalize_jac_many` with the earlier entries checked unchanged) against Mbed TLS's software path
  in the same build.
- Known answers on the board, per operation: SHA-256 (NIST CAVP SHA byte vectors, short and long,
  from flash and from RAM); P-256 point multiply and ECDH (NIST CAVP ECC CDH, P-256); ECDSA sign and
  verify (RFC 6979 A.2.5, CAVP SigVer); the Bluetooth Core Vol 3 Part H P-256 sample data through
  the SMP provider; `mbedtls_ecp_self_test` and `mbedtls_ecjpake_self_test` with the hooks on.
  On the first bench run, with the `MODEXP` inversion, the point-arithmetic checks failed while
  the SHA-256 consumers passed, and the image reported no `normalize_jac` call. Hypothesis
  (unverified): the `MODEXP` wait outlasts the production `wait_bound`, so every normalization
  faulted and Mbed TLS got `HW_ACCEL_FAILED`. The rerun under the `MODMUL` chain must confirm it:
  it prints each hook's call and fault counts, passes only with `normalize_jac` calls counted and
  no hook fault, and, if a point-arithmetic check still fails, prints the first failing hook call
  and its error, and the cause stays open.
- Hardware against software (rules above): one image runs each operation both ways on random
  inputs from the entropy pool, compares the bytes, and reports DWT cycle counts for SHA-256
  compression, HMAC and HKDF, ECDH, point multiplication, muladd, and ECDSA signing and
  verification; this decides decision 3 and fills the timing rows above. Off-curve and zero inputs
  are rejected on both paths. The KAT image also counts the point hooks inside one `ecp_mul` and
  one `ecp_muladd` (the OT multiplication hold row).
- `cc310_timing` (built with the 1 s test bound, Timing budget): the opcode t-tests and per-unit
  timing of Constant time, every `invert` unit of the `MODMUL` chain among them. Its measurement of
  the whole `MODEXP` `invert` unit (load z, `MODEXP` z^(p−2), read-back) decided the inversion
  method on the XIAO nRF52840 (Timing budget, Inversion method), and the test no longer runs it.
  It passes when every opcode used on secret data stays under the threshold, every BLE unit kind
  stays under the BLE gate's step threshold of 1 ms − 32 µs, and every hook call stays under
  1 ms, except `normalize_jac`, which runs the whole chain and whose time goes into the OT
  multiplication hold.
- `ENABLE` reads 0 after every operation; a forced wait-bound failure (`.opcode_wait_bound = 0`, on
  a `MODMUL`, the longest opcode the build uses; the test fails if the call does not fault, since
  the re-read could find the opcode done: an interrupt between the opcode's start and the re-read
  can let it finish, which gives a spurious failure, never a false pass) leaves the block off, and
  the next operation, run through `hal.cc310` with the production bounds, is correct; that check
  prints the operation, its error or the bytes it got against the expected ones. On the first bench
  run that follow-up failed while the fault itself was seen. Hypothesis (unverified): the forced
  fault hit a `MODEXP` that outlasts the bound of the `PKA_SW_RESET` wait. The `MODMUL` chain removes that case; the rerun, with the failure detail
  above, settles it. The `AHB_ERR` path is
  tested on the host emulator (Spec rules) only: neither the SVD nor TF-M says whether a DMA read
  from outside SRAM (flash, say) raises `AHB_ERR_INT`, so a board test built on that premise would
  rest on an unverified assumption.
- `selftest_p256` and the BLE gate with the CC310 backend: LESC pairing with the ESP peer completes
  and every unit kind's worst time stays inside the slice.
- An OpenThread joiner with the hooks joins a commissioner (EC-JPAKE over DTLS), and SRP registers
  (ECDSA). Then the BLE and Thread coexistence image joins while a BLE connection is open; pass:
  the join completes, the BLE connection stays up, and the longest foreground hold during the join
  is below 200 ms (Timing budget). The image advertises again after every disconnection, however
  the host learns of it (an error from `poll` or a Disconnection Complete event), so one boot can
  run repeated join trials.
- TRNG sweep, `cc310_trng` (built with `.collect`, no radio stack): for each `ROSC_LEN` over a sweep
  of `SAMPLE_CNT`, the collection time T_col from the `NOISE_SOURCE = 1` write to the turn that
  reads `EHR_VALID_INT` with no error bit, over valid collections only; as separate counts, waits
  that ended without a ready bit (timeouts), hardware discards by bit, and start misses; the start
  read-back's turns; whether `WATCHDOG_INT` ever sets with `RNG_WATCHDOG_VAL` at 0; and the
  software health-test outcomes. The sweep's waits run under the same Timing model, so a timeout is
  never counted as a discard or a start miss. The discard rate sets `trng_max_discards`, and the
  slowest valid T_col sets `trng_wait_bound`. Raw collections (no health test, no XOR) are written
  out over USB serial and run through NIST's SP 800-90B entropy assessment tool (non-IID track);
  pass: its min-entropy estimate is at least the H the cutoffs assume.
- TRNG calibration, same image, chosen parameters, no radio stack: the constants C_start, C_turn,
  C_harvest, C_off, C_exit and C_mix of Timing model, and the opening path and the power-up span
  C_up is set from, each
  over its named interval, in `CYCCNT` cycles from the deciding `hal.time` read (rules above), from
  `xor_fill` calls whose deadline is long enough for every bracket to reach a ready read-out. It
  fails if any constant has no sample or exceeds the value `trng.step_costs` holds, and prints the
  values to put there; the comptime assert then checks `top_up_budget` ≥ q + m + C_up + C_start + R
  in every build. It then reports W_top and whether T_col ≤ W_top − C_turn, the startup test's
  time, and the throughput of `xor_fill` (bytes per second, with and without the startup test).
- TRNG beside BLE, image `_ble`: a central connected to `CC310 TRNG` with link traffic through the
  whole pass; BLE activity counted over exactly the pass (counter rule above), and the pass fails
  if it counted none. Every `top_up` call's `hal.time` reading, P included, is at most
  1 ms − 32 µs: with the default `top_up_budget` this tests the preemption allowance A_P (Timing
  budget, `top_up` call), and a reading over it fails the run, printing the reading, the call's
  path (harvest, not ready, discard) and its result. When the calibration says
  T_col ≤ W_top − C_turn, the pass also fails unless some `top_up` returned a harvest, since then
  the long path was not exercised. It reports the share of `top_up` calls that harvested. `ENABLE` reads 0 after
  every `top_up` and `xor_fill`, and `health()` shows no latch over the run.
- Harvest cost and yield under `.harvest`, in two runs. The selection run builds with every
  candidate kind and reports, per kind, C_kind with and without the harvest and the harvest's three
  parts with their sample counts (Timing budget, Harvest cost); it fails on no missing figure, and
  a kind with no ready read-out is excluded from the set. The final set's run is held to the
  Interval rule for C_start and the ready read-out of every kind in the set, and fails when one
  has no sample; a kind's not-ready exit is reported with its count, which may be none, as the
  Harvest cost row explains; `selftest_p256`, the BLE gate and the
  OpenThread KAT report yield per kind (rules above). The results choose the harvesting set and fill
  the TRNG rows of Timing budget, and Evidence records them, as David asked.
- TRNG failure handling on the board, two images, since one image has one `cc310_trng` value: each
  forces a repetition-count failure (cutoff set to 2 through a test-only `Driver` parameter) and
  checks that the latch sets and the harvest buffer is zero. The `.harvest` image then checks that
  its consumers get the RNG peripheral's bytes unchanged; the `.collect` image, that `xor_fill`
  and `top_up` return `TrngFailed`. The
  consecutive-discard latch is tested on the host only (Spec rules): the board cannot make its
  hardware tests fail on demand.
- `cc310_timing` and the BLE gate rerun with `.harvest`: every unit kind under its threshold, and
  the opcode t-tests unchanged.

The XIAO example build installs `cc310_timing`, `cc310_fault`, `cc310_kat`, and
`cc310_trng` with the board prefix. Use `-Dcc310-p256=true` for the existing P-256
and BLE gates and `-Dcc310-trng=harvest` for their harvest runs. The TRNG images
ending in `_ble`, `_raw`, `_fail_collect`, and `_fail_harvest` run the
respective measurements with their fixed test configurations.

`cc310_thread_ble` exposes the Thread CLI over USB and advertises as
`CC310 Thread`. Read `stats` with the BLE link open before starting the join,
then again after it completes. The BLE service gap includes Thread processing and the USB
command handler. The stats reply is sent after the interval containing its request closes. The BLE connection epoch distinguishes a surviving link from a reconnect.

The KAT image compiles a second copy of Mbed TLS's `MBEDTLS_SHA256_SMALLER` compression
function for the software comparison, and routes the software baseline's SHA-256 through it.

The SHA-256 and ECC CDH vectors come from NIST's CAVP test collections. The
SigVer vector is the first passing P-256/SHA-256 case in the published
FIPS 186-3 collection, as carried in Go's ECDSA tests.
[SHA byte vectors](https://csrc.nist.gov/Projects/cryptographic-algorithm-validation-program/Secure-Hashing)
[ECC CDH vectors](https://csrc.nist.gov/Projects/cryptographic-algorithm-validation-program/Component-Testing)
[Go SigVer fixture](https://github.com/golang/go/blob/master/src/crypto/ecdsa/testdata/SigVer.rsp.bz2)

## Prior art

| Source | Licence | What it solves | Reused | Why this differs |
| --- | --- | --- | --- | --- |
| nrfxlib `crypto/` (`nrf_cc310_platform`, `_mbedcrypto`, `_bl`) | Nordic 5-Clause; clause 5 forbids disassembly | the vendor driver | ABI facts from `nm` and build attributes only | see the route table |
| Zephyr `entropy_cc3xx` and `nrf_security` (sdk-nrf) | Nordic 5-Clause glue | CTR-DRBG entropy; PSA driver selection | the single-priority rule (`CC3XX_ATOMIC_LOCK` Kconfig, unverified) as one-context reasoning | Zephyr links the PSA library through an Oberon core this tree does not have |
| TF-M `tf-psa-crypto-drivers`, `vendor/arm/cc3xx/low_level_driver` | BSD-3-Clause | register-level AES, hash, PKA, EC, ECDSA, ECDH, TRNG, with `CC3XX_CONFIG_HW_VERSION_CC310` branches (PKA SRAM size, no HMAC XOR, DMA masks) | opcode numbers and encoding (`cc3xx_pka.c:76-100`, `:645-754`), `MODMUL` then `AND` N-mask, `PKA_L` setup, the P-256 Barrett tag, clear-before-trigger for DMA; for the TRNG, the start and finish sequences, the SP 800-90B mode (CRNGT on, von Neumann and autocorrelation bypassed), the startup test's length, the repetition and proportion tests with their cutoff formulas, the clear of `RNG_ICR` while the RNG clock is on, and a bound on hardware-test retries, here as a consecutive-discard latch (`cc3xx_noise_source.c`, `cc3xx_entropy.c`) | its scalar multiplication (`cc3xx_ec_weierstrass.c:708-857`, a signed two-bit window over ±P, ±2P, ±4P) is not constant time on the CPU: the loop length follows the padded scalar's bit size (`:768`), the window picks a PKA register by the secret index (`:794`), and its addition branches on `ALU_OUT_ZERO` (`:561`) and on Z = 0 (`:502`); its DPA options add scalar blinding, splitting and a random Z. It inverts by one `MODEXP` with p − 2 (`cc3xx_pka.c:1421-1433`), which on the board reads over the BLE step threshold, so this driver uses a `MODMUL` chain (BLE P-256 on the PKA, Inversion). It is blocking and remaps registers; it never checks `AHB_ERR`. Its CC310 EC path's test coverage is unverified. Its TRNG waits without a time bound (the `SAMPLE_CNT` read-back, the sample wait up to a retry count), retries a failed health test with other oscillator parameters, branches per bit in the repetition test, and writes a `SOP_SEL` bit the nRF52840 SVD does not have |
| Mbed TLS ALT and PSA driver wrappers | Apache-2.0 | the hook points | `SHA256_PROCESS_ALT`, `ECP_INTERNAL_ALT` with run-time `grp_capable` fallback; its a = −3 Jacobian doubling | PSA wrappers need a PSA core |
| OpenThread PR #2628 (nRF52840 CryptoCell) | BSD-3 glue over a closed SDK library | AES, whole-module `ECP_ALT` and SHA-256 ALT | the choice of SHA-256 and ECP as the worthwhile targets (unverified) | the library it used is gone; whole-module `ECP_ALT` drops the software fallback |
| Adafruit_nRFCrypto | MIT wrapper over a hard-float blob | Arduino hash, HMAC, random, ECC | nothing | hard-float only (unverified) |
| `ble/p256_job.zig`, `ble/crypto.zig` | this tree | sliced P-256 under MPSL timing | the algorithm, the select, the complete formulas, the draw, the slice budget, the constant-time test's shape, the provider interface | the field arithmetic moves to the PKA; units are whole point operations |
| `hal/rng.zig`, `ble/entropy.zig` | this tree | the entropy owner | kept as the source of record in every mode; RNG-peripheral ownership unchanged | the TRNG's bytes are XORed into what consumers take from it, under the opt-in |
| core `cpu.dwt_cycle_counter` (`core/src/cpus/cortex_m.zig`), `hal/usbd.zig` waits | this tree | enabling and reading `CYCCNT` without resetting it; bounded peripheral waits that still end, by loop turns, when the counter is unavailable | the counter API as is; the cycles-or-turns bound and its turn-length argument (`usbd.zig:84-92`, `:280-282`) | adds the one re-read after the bound, because a CC310 wait sits inside a call that MPSL or USB handlers may preempt for longer than the bound |

## Shared patterns

- [nrf-ble.md](nrf-ble.md): the single foreground context, the slice budget, the constant-time
  rule, MPSL's resources and latency limit.
- [openthread.md](openthread.md): `Owner` hooks and the hardware-crypto table.
- [interrupts.md](interrupts.md): vector tables and default handlers; this driver installs none.

## Evidence

- Inversion method: `cc310_timing` on the XIAO nRF52840 read the whole `MODEXP` `invert` unit over
  the BLE gate's step threshold, which selected the `MODMUL` chain (Timing budget, Inversion
  method).
- The other tests in the plan above become this section's entries when the driver lands.

## Open questions

Decisions for David. Each records his answer (2026-12-14) or stays open.

1. **Route.** David: yes. Recommended: the register-level Zig driver. Alternatives: compile TF-M's BSD C
   driver as a dependency (less new code, but blocking calls, no slicing, and the CPU-visible
   branches in Constant time), or link `nrf_cc310_platform` for TRNG and DRBG only (does not reach
   P-256).
2. **Mbed TLS hook for P-256.** David: yes. Recommended: `ECP_INTERNAL_ALT` (point hooks, software fallback
   kept). Alternative: whole-module `ECP_ALT` as in OpenThread PR #2628.
3. **SHA-256 on CC310.** David: yes. Recommended: build the hook, enable it only if the hardware-against-software
   comparison shows a gain per block.
4. **Entropy.** David: "maybe we go with a middle path, using TRNG where it's most valuable and
   where we know the CC310 is already powered on for other reasons. I'd also like the end-user
   application to have the choice, maybe default to our current RNG but allow to opt in to the
   TRNG when desired. (eg, when not on a low-power or battery application). We should measure and
   document throughput of the TRNG as part of the feature implementation." Designed in Entropy: the
   HAL option `cc310_trng`, `.off` by default, `.harvest` for brackets already open, `.collect`
   for images that accept the power; the throughput row and the TRNG self-test. The recommendation
   it replaced was to leave the TRNG unused.
5. **Hardware fault policy.** David: yes. Recommended: fail the operation (Mbed TLS `HW_ACCEL_FAILED`, SMP
   `CryptoFailed`) rather than fall back to software mid-operation.
6. **nrfxlib v3.4.3.** David: yes. Its `crypto/` change is documentation only (binaries identical to v3.4.2);
   the rest is MPSL front-end-module libraries. This design links no nrfxlib crypto, so it does not
   need the bump. Recommended: move the port's pin in a separate port-maintenance PR.
7. **EC-JPAKE in the BLE and Thread image, if the hold stays over the limit.** David chose (a).
   If the coexistence bench measures a hold over 200 ms, the application starts a Thread join only
   when no BLE connection is open. The point hooks shorten a multiplication, and
   `ECP_INTERNAL_ALT` excludes `ECP_RESTARTABLE`.
