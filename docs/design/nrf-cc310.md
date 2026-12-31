# nRF52840 CryptoCell CC310 (design)

Covers: port/nordic/nrf5x/build.zig, port/nordic/nrf5x/build.zig.zon, port/nordic/nrf5x/src/hal.zig, port/nordic/nrf5x/src/hal/cc310/, port/nordic/nrf5x/src/hal/radio/ble/crypto.zig, port/nordic/nrf5x/src/hal/radio/ble/p256_job.zig, port/nordic/nrf5x/src/hal/radio/ble/cc310_job.zig, examples/nordic/nrf5x/src/selftest/p256.zig, examples/nordic/nrf5x/src/selftest/cc310_trng.zig, examples/nordic/nrf5x/src/selftest/cc310_timing.zig, examples/nordic/nrf5x/src/selftest/cc310_kat.zig, examples/nordic/nrf5x/src/cc310_settings_foreign.zig, modules/openthread/build.zig, examples/nordic/nrf5x/src/cc310_provider.zig, examples/nordic/nrf5x/src/join_gate.zig, examples/nordic/nrf5x/src/openthread_cli.zig, examples/nordic/nrf5x/build.zig, modules/openthread/src/provider.zig, modules/openthread/src/sha256_bridge.zig, modules/openthread/src/ecp_provider.c, modules/openthread/src/ecp_steps.c, modules/openthread/src/owner.zig, modules/openthread/src/root.zig, modules/openthread/include/mbedtls-microzig-config.h, docs/design/openthread.md, docs/design/nrf-ble.md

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

- `port/nordic/nrf5x/src/hal/cc310/core.zig`: `call`, the one power bracket every entry
  point runs in (power, `IMR`, bounded waits, fault reset, exit sequence); the `in_call` flag;
  `Driver(.{ .wait_bound = …, .opcode_wait_bound = … })`, which returns the entry points with other
  wait bounds for test images (`opcode_wait_bound` defaults to `wait_bound`), `hal.cc310` exposing the entry points of `Driver(.{})` (Timing budget);
  with `cc310_trng`, also `trng_wait_bound`, `trng_start_turns`, `trng_max_discards`,
  `trng_step_costs` and `top_up_budget` (Entropy, Timing model). A comptime assert in `Driver`
  rejects a `top_up_budget` below the opening reservation q + m + C_up + C_start + R, through the
  predicate `top_up_budget_fits`, which a host test checks at its boundary (Spec rules).
- `port/nordic/nrf5x/src/hal/cc310/pka.zig`: PKA register map, opcodes, SRAM load and
  read-back, over a comptime `Backend` (the CC_PKA registers on the target, a recording emulator
  on the host).
- `port/nordic/nrf5x/src/hal/cc310/p256.zig`: P-256 field constants (p, the Barrett tag,
  the N-mask, b) and the point formulas below as fixed PKA opcode sequences.
- `port/nordic/nrf5x/src/hal/cc310/hash.zig`: one SHA-256 compression per call over a
  RAM staging block.
- `port/nordic/nrf5x/src/hal/cc310/trng.zig`: the TRNG under the HAL option `cc310_trng`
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
- `port/nordic/nrf5x/src/hal/radio/ble/cc310_job.zig`: `Job` and its own `Unit` enum, the
  CC310 counterpart of `p256_job.zig`, and the comptime `invert_units` (Inversion). The OpenThread
  whole multiplication runs the same job to completion in one call (Whole multiplication for
  OpenThread).
- `port/nordic/nrf5x/src/hal/radio/ble/crypto.zig:ProviderWith`: SMP provider; picks `p256_job` or
  `cc310_job` at comptime from the HAL option `cc310_p256`, and exports `Unit` as the chosen
  backend's `Unit`. With `cc310_trng` other than `.off`, its draws (the key-pair `draw` and
  `random_fn`) pass the bytes taken from the entropy pool through `hal.cc310.trng.mix` (Entropy).
- `examples/nordic/nrf5x/src/selftest/cc310_trng.zig`: the TRNG bench (Test plan):
  collection time and throughput, the TRNG step constants of Timing model, `top_up` beside BLE,
  health counters, raw samples for offline entropy assessment.
- `examples/nordic/nrf5x/src/selftest/cc310_timing.zig`: opcode t-tests, per-kind
  bracket times, the harvest cost per bracket kind and the hardware-against-software comparison
  (Test plan).
- `examples/nordic/nrf5x/src/selftest/cc310_kat.zig`: known answers through Mbed TLS at each
  route setting, the counting wrappers of the adapter's counted state, the point-hook and
  whole-multiplication counts, and the harvest yield over the OpenThread workload (Test plan).
  `selftest/cc310_qualification.zig` is the three-route timing and the whole-call t-tests that
  qualify a whole-multiplication mode; `selftest/whole_qualification_rules.zig` holds the rules
  of it that need no board (routes, expected counts, harvest and reseed judgements, the
  verdict's comparison, the `secret` class rule), with host tests; `selftest/welch.zig` is the
  Welch accumulator it and `cc310_timing` share.
- `examples/nordic/nrf5x/src/selftest/p256.zig:UnitTimes`: indexes by `std.EnumArray(Unit, …)` and
  prints every `std.enums.values(Unit)`, as `ble_gate.zig` already does, instead of naming the
  software job's unit kinds.
- `modules/openthread/src/provider.zig` defines the common image provider descriptor.
  `examples/nordic/nrf5x/src/cc310_provider.zig` binds the CC310 steps, the whole multiplication
  and the streaming hash for the descriptor in `openthread_cli.zig`;
  `examples/nordic/nrf5x/src/cc310_multiply.zig` is the multiplication's draw, start, job and
  wipe, generic over the engine and job so its host tests run it on a fake engine.
- `examples/nordic/nrf5x/build.zig`: the selector `point_steps`, the whole-multiplication
  qualification record beside it, and the per-image binding derived from both and the image's
  build key by `src/whole_multiply_binding.zig` (Whole multiplication for OpenThread).
- `examples/nordic/nrf5x/src/join_gate.zig` and the redirected start functions in
  `openthread_cli.zig`: BLE admission for the joiner, commissioner and SRP
  client (Whole multiplication for OpenThread, BLE
  admission).
- `modules/openthread/src/owner.zig`, `root.zig`: remove the former per-node crypto fields and
  duplicate Init declarations during migration.
- `modules/openthread/src/ecp_provider.c` dispatches ECP operations. `ecp_steps.c` and
  `ecp_bridge.zig` connect the Mbed TLS point ALT hooks to the image provider.
- `modules/openthread/src/sha256_stream.c` implements the Mbed TLS streaming API.
  `sha256_bridge.zig` dispatches its calls to the image provider.
- `modules/openthread/include/mbedtls-microzig-config.h`: provider-derived internal ECP ALT and
  full SHA-256 ALT definitions; no alternate hook-family switches.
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
- No secret-dependent branch, memory index or PKA register index in the BLE job, the point
  hooks or the OpenThread whole multiplication, and no read of `PKA_STATUS` ALU flags and no
  `MODINV` or `DIV` opcode in any of them (Constant time).
- A peer's public key is checked on the curve before any multiplication with it.
- An image without an opt-in is byte-identical to one built from the commit before the driver.

## Design tables

### Route (decision 1)

| Route | What it gives | Why not, or why |
| --- | --- | --- |
| `nrf_cc310_mbedcrypto` (PSA driver) | hash, MAC, AEAD, cipher, ECDH-secret | built against Oberon PSA Crypto (its changelog); needs `psa_driver_wrapper_hash_*` as external symbols, which Mbed TLS 3.6 has as static inline; OpenThread's Mbed TLS has no PSA core; the key-generation, sign and agreement entry points its headers declare are not in the archive; functions that take `psa_key_attributes_t` read a struct layout that cannot be checked, because the licence forbids disassembly |
| `nrf_cc310_mbedcrypto` legacy ALT | none | removed from the distribution with its ALT headers (changelog, 0.9.22) |
| `nrf_cc310_platform` alone | TRNG, CTR/HMAC-DRBG, one-shot SHA-256 | nothing for P-256; one-shot SHA-256 does not fit Mbed TLS's streaming hash; blocking calls |
| `nrf_cc310_bl` | streaming SHA-256, ECDSA verify | no sign and no point multiply, so neither consumer's P-256 work. The pinned nrfxlib has a hard-float build (`lib/cortex-m4/hard-float/`), which matches the port's float ABI (below), so the ABI does not decide this route |
| **Register-level Zig driver** | everything the PKA, HASH and TRNG engines do | chosen: the PKA runs one opcode per register write, so a multiplication splits into units that fit the BLE slice budget, which a blocking library call cannot; no blob, no ABI or licence coupling |

Float ABI: the driver is Zig compiled for the image's own target, so it needs no library
variant. Were a Nordic library linked (decision 1 alternatives), its variant would have to match
the port's float ABI, which is hard float (`nrf52_target`), as the MPSL and SDC archives that
`with_ble` links do (`port/nordic/nrf5x/build.zig`, `ble_archive_paths`); the linker does not
check it.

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
| SHA-256 | OT key derivation, DTLS, ECDSA hashing, the CTR_DRBG entropy accumulator | Mbed TLS software | CC310 HASH, one compression per call | `MBEDTLS_SHA256_ALT` → common streaming adapter → `hash.block` | every SHA-256 user in Mbed TLS goes through it; enable after measuring full-stream and per-block gains (decision 3) |
| HMAC-SHA256, HKDF | OT key derivation | Mbed TLS | follows SHA-256 | — | CC310 HMAC only saves the pad XOR, done in software on CC310 anyway (TF-M driver) |
| P-256 point arithmetic | OT EC-JPAKE, ECDSA sign and verify (SRP) | Mbed TLS software (`ECP_NIST_OPTIM`) | CC310 PKA | `MBEDTLS_ECP_INTERNAL_ALT` with `DOUBLE_JAC`, `ADD_MIXED`, `NORMALIZE_JAC`, `NORMALIZE_JAC_MANY`; no `RANDOMIZE_JAC`, no `ECP_NO_FALLBACK` | the EC-JPAKE gap in [openthread.md](openthread.md) table 5; `grp_capable` returns false when the image provider has no steps or the curve is not secp256r1, so software stays the fallback |
| P-256 scalar multiplication by a point other than the generator | OT EC-JPAKE and ECDH-style multiplications; the public-key term of ECDSA verification | the row above | one synchronous run of the BLE job's units, in the modes the image binds | `p256.multiply` in the image provider, beside the point steps | the PKA multiplies an arbitrary point faster than Mbed TLS's software does; the generator stays on the row above, where the fixed comb table wins (Whole multiplication for OpenThread) |
| P-256 key pair and DH | BLE SMP LESC | `p256_job.zig` software units | `cc310_job.zig`, PKA units of its own `Unit` enum | `ble/crypto.zig` P-256 backend | the same algorithm and slice budget as [nrf-ble.md](nrf-ble.md), with the field arithmetic on the PKA |
| Random | BLE SMP provider draws, OT `Owner.entropy` (CTR_DRBG seed and reseed; OpenThread's non-crypto PRNG is seeded from the CTR_DRBG) | RNG peripheral (BLE entropy pool; `hal.rng` without BLE) | with `cc310_trng`: the RNG peripheral's bytes XOR TRNG bytes (`.harvest`: from collections inside brackets already open; `.collect`: also from collections the TRNG powers the block for). SDC `rand_poll` unchanged | `crypto.zig` draws → `trng.mix`; the application's `Owner.entropy` → `trng.mix` or `trng.xor_fill` | the RNG peripheral stays the source of record; the TRNG adds an independent source where the block is on anyway, or wherever the application accepts the power (decision 4, Entropy) |

ECDSA keeps `MBEDTLS_ECDSA_DETERMINISTIC`; no `ECDSA_*_ALT`, since the point hooks already carry
the cost, and Mbed TLS's config documentation warns that `ECDSA_SIGN_ALT` with the deterministic
option uses the HMAC-DRBG as its RNG. `ECP_INTERNAL_ALT` rules out `MBEDTLS_ECP_RESTARTABLE`
(`check_config.h`); OpenThread does not use restartable ECP, and its EC-JPAKE has no restartable
API, so an OpenThread multiplication stays one blocking call made of many bounded hook calls,
or of the whole multiplication's unit brackets (Timing budget).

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
and EM side channels are out of scope; neither BLE backend blinds the scalar or randomizes Z.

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

OpenThread whole multiplication, spec rule: the call runs the DH job's unit sequence, so the BLE
job's rule holds for it: the units, opcode words, `MEMORY_MAP` writes and PKA SRAM addresses
depend on no bit of the scalar and on no bit of the point. In `secret` mode one more bracket comes
first and is the same for every input: it multiplies the point's coordinates by a fresh factor
(Whole multiplication for OpenThread, Secret mode), so every table entry and the accumulator are
in a representation the caller's RNG chose.

The point of a `secret` request is treated as secret, like its scalar: EC-JPAKE's last
multiplication takes a point derived from the shared secret (Mbed TLS `ecjpake.c:749-750`), and
the dispatcher cannot tell that call from one with a public point. So no route decision reads a
coordinate. What selects the route is the entry the caller used (the mode), which modes the
image binds, and whether the caller passed the address of the group's own generator, a fact
about the caller's code and not about a value (Whole multiplication for OpenThread, Routes). The
number of rejected factor draws depends on the RNG only, and a rejected draw is discarded.
Validation is not a route decision: `check_term` validates the point and the scalar on every
route (`ecp_provider.c:161-172`), as upstream's own multiplication does (`ecp.c:2632-2633`). Both
checks are this tree's constant-time functions, `read_point` for the point and `read_scalar` for
the scalar, described below; `public` mode shares them, so one path serves both modes.

The spec rule above is the adapter's. The call a consumer makes is `mbedtls_ecp_mul`, and in
this tree that symbol is the dispatcher's own (`ecp_provider.c:374-379`): the build deletes
upstream's definition from `ecp.c` (`modules/openthread/build.zig:444-471`) and renames
upstream's `mbedtls_ecp_mul_restartable` in that file to `microzig_step_mul`
(`include/ecp-microzig-renames.h:3`), so the call enters this tree's code at once. Around the
adapter's `run` the dispatcher and the bridge handle the same values:

- The scalar's check and its conversion to bytes are one function, `read_scalar`
  (`ecp_provider.c:34-103`), which `check_term` (`:161-172`) calls at `:169`. It gives the verdicts
  and the error code of upstream's `mbedtls_ecp_check_privkey`: 1 ≤ d ≤ n − 1, otherwise
  `MBEDTLS_ERR_ECP_INVALID_KEY` (`ecp.c:3043-3050`). For a multiply-add term it also accepts the
  0 and −1 that `mbedtls_ecp_mul_shortcuts` takes (`ecp.c:2746-2752`). Upstream's check is not
  constant time: `mbedtls_mpi_cmp_int` and `mbedtls_mpi_cmp_mpi` first scan each operand for its
  top nonzero limb (`bignum.c:944-948`), so the scalar 1 scans every limb above the lowest and a
  random scalar none. `read_scalar` reads every limb once, into a fixed width of 32 bytes, and
  ORs together the limbs above that width. It reads the sign as a mask, compares with n by
  `mbedtls_mpi_core_lt_ct` (`bignum_core.c:133-167`) and branches only on the final verdict.
  The adapter's 32 big-endian bytes are written from the same fixed-width limbs, so
  `mbedtls_mpi_write_binary` no longer runs on the scalar; its loop stops at the first nonzero
  byte above 32 bytes when an MPI is wider (`bignum_core.c:312-322`). The time of `read_scalar`
  follows the scalar's limb count and no limb's value.
- The limb count is the size of the allocation that the consumer's code made. Mbed TLS's own
  constant-time code treats sizes as public (`bignum.c:108`). For ECDH, ECDSA and EC-JPAKE's
  generated keys, the count is n's, from `mbedtls_mpi_random` (`bignum.c:1913-1916`), or that of
  a 32-byte import (`bignum.c:825-843`), which is how the KAT and the t-tests make their scalars.
  EC-JPAKE's masked scalar of round two (`ecjpake.c:678-680`) takes its count from
  `mbedtls_mpi_mul_mpi`, which sizes the product by its operands' top nonzero limbs
  (`bignum.c:1215-1233`). That scan runs in the consumer before the call, and `read_scalar`
  adds no dependence on a value to it.
- The point's check and its conversion to bytes are one function too, `read_point`
  (`ecp_provider.c:105-159`), which `check_term` calls first (`:168`). In `secret` mode the
  point is treated as secret: in EC-JPAKE's last multiplication it is derived from the shared
  secret (`ecjpake.c:749-750`). It gives the verdicts and the error code of upstream's
  `mbedtls_ecp_check_pubkey` for P-256: Z = 1 (`ecp.c:3001-3004`), 0 ≤ X, Y < p
  (`ecp.c:2701-2707`) and the curve equation (`ecp.c:2709-2720`), otherwise
  `MBEDTLS_ERR_ECP_INVALID_KEY`. A negative zero compares equal to 0 upstream and is accepted
  here too. Upstream's check scans each coordinate for its top nonzero limb with
  `mbedtls_mpi_cmp_int` and `mbedtls_mpi_cmp_mpi` and reduces with the MPI arithmetic, and
  `mbedtls_mpi_write_binary` stops at the first nonzero byte above 32 bytes; none of them runs
  on the point now. `read_point` reads X, Y and Z at the fixed width of `read_scalar`, ORs the
  limbs above it, reads each sign as a mask and compares each coordinate with p by
  `mbedtls_mpi_core_lt_ct` (`ecp_provider.c:105-118`). A coordinate out of range is replaced
  by zero with `mbedtls_ct_mpi_uint_if_else_0`, so the bytes handed on are always canonical. The curve
  equation is `p256-ct`'s constant-time arithmetic in the bridge (`microzig_ecp_on_curve`,
  through `ecp_checks.zig`'s `valid_affine`), which the result and step checks use too; it
  compares each coordinate with p by a mask and, on canonical bytes, never rejects. Each check
  is `p256-ct`'s `on_curve_scrubbed` (with `equal32_scrubbed` for the normalize step's z = 1), which
  scrubs the stack below it after the check, so the limb products of a secret term (EC-JPAKE's
  `K`), product or step intermediate do not stay there. Only the final verdict is branched on. The adapter's affine bytes are the ones `read_point` wrote, so the time of the
  point's check and conversion follows the three limb counts and no limb's value. Upstream's
  one other outcome, an allocation failure inside its arithmetic, has no counterpart, since
  `read_point` allocates nothing. A rejected point leaves no bytes behind
  (`ecp_provider.c:157`, `:170`).
- Past the check, the whole route reads the point only as those bytes. The route decision
  compares one address (`ecp_provider.c:221-228`). The adapter's `blind` bracket loads the
  bytes and multiplies them by the factor in a fixed opcode sequence, and the `public` start decodes
  them into words with no branch
  (`port/nordic/nrf5x/src/hal/cc310/p256.zig:51-54`, `:125-142`). The step route and the software
  fallback, taken when no whole call ran or a recoverable fault came back, are upstream's own
  multiplication on the caller's MPI point, which runs upstream's `mbedtls_ecp_check_pubkey`
  again (`ecp.c:2633`); that is the step route's existing behavior, not the whole route's.
- The result is checked on the curve in the bridge, by `p256-ct`'s constant-time arithmetic
  (`ecp_checks.zig`'s `valid_affine`, `ecp_bridge.zig:83-86`), and a point off the curve is the
  same fault as before.
  The dispatcher then reads it back from 32 bytes per coordinate
  (`ecp_provider.c:183`, `:16-22`). `mbedtls_mpi_read_binary` sizes the MPI by the buffer length, not by the value
  (`bignum.c:825-843`). The commit is a swap of two structures
  (`ecp_provider.c:272`, `:9-14`). In EC-JPAKE's last multiplication the result is the shared point.
- The adapter draws the factor and checks its range in constant time, independently of the
  scalar (`cc310_multiply.zig:27-50`). It copies the 32 scalar bytes into the job
  (`cc310_multiply.zig:76-77`), whose trace is fixed (the spec rule above).

So a `secret` mode is
judged over all of that, by one board rule:

- Provider t, the verdict: the provider interval runs from the entry of `mbedtls_ecp_mul` to its
  return and holds everything this tree's code does for the call: the validation, the
  conversions, the factor draws, the adapter's `run`, the result check and the commit. It shows
  no difference between a fixed and a random class, |t| < 4.5 in every class. The sign of the
  difference is compared with nothing, so a difference either way fails the class.
- Inner t, printed only: the `run` interval, which the KAT's wrapper stamps in the counted
  passes (Adapter states). It tells a difference inside the hardware call from one in the
  dispatcher's software around it, as failure detail, and decides nothing.

What runs outside the provider interval on the whole route is Mbed TLS code only, the
consumer's own code around its call: in ECDH the output point's setup before the call and the
zero test and copy of its X after it (`ecdh.c:103-113`); in EC-JPAKE the masked scalar of
round two's multiplication (`ecjpake.c:678-680`), and the multiply-add that derives the last
multiplication's point from −x2·s, both computed before their calls (`ecjpake.c:744-748`). The consumer runs that code
whichever route the dispatcher takes, the software route included, so it is no difference the
route makes, and no statistic of the qualification holds it: the whole-call t-tests call
`mbedtls_ecp_mul` itself (Test plan), so their timed interval is the provider interval, with no
outer part. Upstream's own validation of a multiplication (`ecp.c:2632-2633`, in
`ecp_mul_restartable_internal`) is not on the whole route: it runs only where the dispatcher
takes the step path or the software copy, through upstream's `mbedtls_ecp_mul_restartable`
under the names `microzig_step_mul` and `microzig_sw_ecp_mul_restartable`. No code of this tree
runs outside the provider interval on the whole route.

The whole-call t of the recorded runs is this statistic. The first of them were measured before the
scalar's check was made constant time, on the soft-float build that preceded the nRF52840's move
to hard float. In the scalar 1 class it reached 4.556 with the TRNG off
(Evidence): under this rule that run's `secret` would not qualify. Its inner |t| stayed under
2.15, so the difference lay inside the provider interval, in the dispatcher's own software
around `run`, not in the consumer's code or in the hardware call. It was traced to the
dispatcher's validation of the scalar by upstream's `mbedtls_ecp_check_privkey`, whose limb
scan above differs between the scalar 1 and a random scalar. `read_scalar` replaces that
validation. The result's check, which also ran in Mbed TLS software on a point that the scalar 1
class holds fixed, moved to the bridge's constant-time check in the same change; whether it
added to the difference was not measured. On the changed code, on the hard-float build, every
class passed under each TRNG mode, with a largest provider |t| of 2.737 (Evidence).

Enforced by the host test `cc310_job: every scalar runs the same unit and opcode trace`, extended
to a job started from a projective point with the randomizing bracket in front and to different
points under one scalar, by the host route tests (Test plan), by the host tests of the class
rule (`selftest/whole_qualification_rules.zig`, `selftest/welch.zig`), and on the board by the
whole-call t-tests in the KAT image, which time the provider interval, stamp the inner interval,
and have a scalar class and a point class (Test plan, Whole multiplication qualification).

### Interfaces (OpenThread hooks)

The common contract is [OpenThread §5](openthread.md#5-one-hardware-crypto-provider).
The nRF image supplies one image-root `openthread_crypto` descriptor with CC310 point
steps, the whole multiplication in the modes of its image binding (next section), the
opt-in streaming SHA adapter, and `{ sha256 = fail, p256 = fail }` policy. The SHA
opt-in defaults off pending the board comparison. The KAT image enables both accelerators and
both whole-multiplication modes.
Other Mbed TLS users in the image share the provider, and tests bind it without a live `Node`.

The port retains `hal.cc310.p256.double_jac`, `.add_mixed`, `.normalize_jac` and
`hal.cc310.hash.block`. An image adapter binds those functions to the common provider's
structural types (arrays and tagged failures); portable module code never imports the HAL.
For every request the whole multiplication does not take, Mbed TLS retains scalar
multiplication, randomization and comb tables, and calls the point-step capability through
`ECP_INTERNAL_ALT`. The descriptor lives at the image root and the RCP build has no Mbed TLS
provider.

| Mbed TLS entry | Common adapter → CC310 | Contract |
| --- | --- | --- |
| `mbedtls_ecp_mul[_restartable]`, `mbedtls_ecp_muladd[_restartable]` | common dispatcher → `p256.multiply` for a term the provider takes in a bound mode, otherwise Mbed TLS scalar path → point hooks | Routes in Whole multiplication for OpenThread. Step counts and software between hooks count toward the whole foreground hold. Restartable ECP remains disabled. |
| `mbedtls_internal_ecp_grp_capable` | descriptor has steps and group is secp256r1 | No hardware claim here; unsupported groups use software. |
| `mbedtls_internal_ecp_init`, `_free` | no-op | No retained PKA state, including after a fault. |
| `_double_jac` | serialize → `double_jac` → candidate MPI result | Infinity allowed; commit only on success; result infinity canonicalized to (1,1,0). |
| `_add_mixed` | preserve upstream input checks/copy shortcuts, then `add_mixed` | P/Q identity handled by glue, Q.Z must be 0/1; complete equal/opposite operands. |
| `_normalize_jac`, `_normalize_jac_many` | `normalize_jac` per nonzero-Z point | Validate every Z before modifying the table; a zero entry returns `BAD_INPUT_DATA`, matching the documented Mbed TLS contract even where its software implementation differs. |
| Full `MBEDTLS_SHA256_ALT` context API | common buffered stream → `hash.block` per whole or padded block | RAM chaining state, count and tail between calls. Each compression retains its existing power bracket and staging buffer. Clone copies RAM state; HMAC/HKDF/DTLS use the same context implementation. |

`SHA256_PROCESS_ALT` is no longer a module boundary: its old non-optional callback could not serve
RP2350, which cannot load a chaining state (RP2350 Datasheet §12.13.5, SUM register access).
The streaming adapter adds buffering/padding above `hash.block`; it does not keep CC310 powered
between updates. SHA gains must be compared through this full adapter as well as per block.

Correlation and notification: all calls are synchronous, with no queued completion. Inputs and
staging storage live through return and all fault cleanup; no pointer escapes. The glue copies
input coordinates before writing output, preserving Mbed TLS aliasing. Jacobian means x = X/Z²,
y = Y/Z³ on every port. Mixed-add conversion to complete homogeneous formulas stays as in
Constant time. No optional callback is dereferenced when a capability is absent.

Faults after acceptance return `MBEDTLS_ERR_PLATFORM_HW_ACCEL_FAILED`; SHA then has a sticky
error through finish. There is no software retry under this image's policy (decision 5).
Unavailable hardware or Busy *before* acceptance selects software without changing the policy.
BLE's separate SMP provider continues mapping hardware faults/Busy to `CryptoFailed`; it retains
its sliced job rather than calling this synchronous interface. Before HAL init or after deinit,
the adapter selects software without MMIO. HAL teardown requires no live operation or hash lease.

`RANDOMIZE_JAC` stays in Mbed TLS, so its RNG/reseed (which can hash) runs outside all power
brackets. Secret step traces and blinding requirements remain those of Constant time. The
whole multiplication is not one power bracket: it is the job's units, each in its own bracket
with the existing inversion split and opcode bounds.

The common interface's tables and consumer trace cover the module-level lifecycle, policy,
validation and software retry. This document's phase/event/ownership tables still govern each
CC310 bracket. Bounded brackets are not foreground yields: admission of a join, of the
commissioner and of other long operations follows the common Timing table, decision 7 below and
BLE admission in the next section.

### Whole multiplication for OpenThread

The image binds the P-256 scalar
multiplication the BLE SMP job already runs on the PKA as the optional `p256.multiply` capability
of the common provider ([OpenThread §5](openthread.md#5-one-hardware-crypto-provider)), beside the
point steps, which stay. The reason is the board's timing (Timing budget, OT whole multiplication
rows): the PKA job multiplies an arbitrary point faster than Mbed TLS's software does, while for
the generator Mbed TLS's comb over its fixed table is faster than the PKA job. So the whole
multiplication takes every term except the ones a caller multiplies by the group's own generator
object, and those keep the route they have without the capability. The generator is recognised
by the address the caller passed, never by the point's value, because the point of a `secret`
request may itself be secret (Constant time).

Why beside the steps and not in place of them: every image that can bind the CC310 to OpenThread
already selects the steps (`point_steps`, `examples/nordic/nrf5x/build.zig:355`), the dispatcher
stages its output and tracks the RNG status only while a P-256 capability is compiled in
(`ecp_provider.c:24-32`, `:234-235`, `:280-281`), and the TRNG harvest set and its failure check
are built on the point-hook brackets (`trng.zig:259-265`, `selftest/cc310_trng.zig:281-289`).
With the steps kept, an image whose binding holds no mode behaves as it does today in each of
those respects. That is a statement about its P-256 routes, not about its bytes (Same bytes).

Binding:

| Item | Rule |
| --- | --- |
| Selector | `point_steps` (`build.zig:355`: the BLE and Thread images, the KAT image, or `-Dcc310-ot-p256`), unchanged. The whole multiplication has no option of its own |
| Build key | The build inputs a whole multiplication's time, and the times it is compared with, depend on: the image's optimize mode after the Thread rule (`fw_optimize`, `build.zig:321`), which is also the module's (`build.zig:383`) and decides how Mbed TLS's arithmetic is compiled (`modules/openthread/build.zig:406-407`, `:415-416`), and `-Dcc310-trng` (`build.zig:30`, `:361`, `:370`), which decides what a step-path bracket collects and what the image's entropy function adds. Not in the key, because they do not reach these measurements: `-Dcc310-ot-sha256` (no SHA-256 inside a multiplication or a verification of a given hash; the stack's CTR_DRBG, which the qualification draws from, hashes only when it reseeds, Mbed TLS `entropy.c:270`, `:331`, and a timed call that a reseed fell in is not a sample, Test plan), and `-Dcc310-invert-units`, which reaches no Thread image (`build.zig:459-462`). The board is the one board of this design |
| Qualification record | A constant beside the selector in `examples/nordic/nrf5x/build.zig`: a list of entries, `{ optimize, cc310_trng, secret_max_us: ?u32, public_max_us: ?u32 }`, at most one per build key, and empty until the bench fills it (Qualification, below). An entry holds what one run of the KAT image measured under exactly its key; a recorded cost is a measured maximum, so never zero. Only the image binding reads the record |
| Image binding | One value per Thread image, `{ secret_max_us: ?u32, public_max_us: ?u32 }`, computed in one place beside `point_steps` (`build.zig:355-362`): empty (both null) in an image without `point_steps`; both modes in the KAT image, each at the largest `u32`, a cost no admission could accept; in every other image the two costs of the record's entry for the image's own build key, and empty when the record has no such entry. So a build in a mode nobody measured, whatever another mode's entry holds, binds no whole multiplication and is the steps image. Whatever binds the whole multiplication reads this value and nothing else: the module feature `crypto_multiply` (`modules/openthread/build.zig:19`, `:346`), passed beside `crypto_steps` (`build.zig:387-388`), is true exactly when the binding holds a mode, and the binding's two costs reach the image through `thread_crypto_options` as `point_steps` does (`build.zig:368-373`) |
| Descriptor | `.p256 = .{ .steps = …, .multiply = … }` in `openthread_cli.zig:32-41`: `multiply` is null when the binding is empty; otherwise `run`, the binding's two costs and `generator = false`. `ecp_bridge.zig:7-18` rejects a descriptor that disagrees with the build's capability flags, a multiply with no mode, and a zero public cost. The secret cost is read at run time through a pointer (`provider.Multiply.secret_max_us`), which the CC310 descriptor points at a constant fixed at build, since its cost does not depend on the board; its zero check is where the entry is made, the record check in `whole_multiply_binding.zig`. The feature and the descriptor come from the one binding, so they agree in every image, and a binding with one mode passes the mode and cost checks as the host fake with only a public cost does (`modules/openthread/src/crypto_fakes.zig:32`) |
| Empty binding with `point_steps` | `MICROZIG_ECP_STEPS` is defined and `MICROZIG_ECP_MULTIPLY` is not, as at every `point_steps` image today. `supports_p256` stays true (`ecp_provider.c:24-32`), so a multiplication still computes into a candidate, tracks the RNG status and commits on success only (`:239-272`), and a multiply-add does the same (`:286-359`). The binding never removes the steps |
| Image without `point_steps` | Not a consumer of this design, whatever the record holds: its binding is empty, so it has neither capability and runs upstream Mbed TLS with the caller's output (`ecp_provider.c:234-235`, `:280-281`), as today. The rule that a failed call leaves the caller's output unchanged is a rule of images with a P-256 capability |
| `generator` | A new member of `provider.Multiply` (`provider.zig:29-37`): `generator: bool = true`, a constant of the image. True means the provider also takes multiplications by the group's generator, which is what the ESP whole multiplication needs and what a descriptor that does not name the member gets (`modules/openthread/src/crypto_fakes.zig:32`). The CC310 descriptor sets it false. The provider has no callback that sees a point before `run`: nothing outside the dispatcher's validation and `run` itself is handed a coordinate |
| Generator recognition | In the dispatcher, for either mode: a term is a generator term exactly when its point argument is the address of the generator inside the group argument (`point == &group->G`). Upstream passes that address wherever it multiplies by the generator: key generation (`ecp.c:3154`), the public key from a private key (`ecp.c:3399`, `pk_ecc.c:140`), ECDSA signing (`ecdsa.c:426`), the generator term of a verification (`ecdsa.c:658`) and EC-JPAKE's first round (`ecjpake.c:521`, `:535`, down to `ecp.c:3140`). A point at any other address is not compared with the generator by this design, whatever its value. `mbedtls_ecp_check_pub_priv` multiplies a copied group by the original's generator (`ecp.c:3375-3379`), so with `secret` bound it gets a correct whole multiplication without the comb's advantage; nothing in the OpenThread sources calls it or `mbedtls_pk_check_pair`, and in Mbed TLS only the pk layer does |

The binding of each Thread image (`build.zig:266`, `:281-283`), for every state of the record:

| Image | `point_steps` | Binding, no entry for the image's build key | Binding, an entry for its build key with one mode or both |
| --- | --- | --- | --- |
| `openthread_cli` without `-Dcc310-ot-p256` | false | empty: neither capability | empty: neither capability |
| `openthread_cli` with `-Dcc310-ot-p256`, `cc310_thread_ble`, `cc310_thread_coex_qualification` | true | empty: steps only | the entry: steps and its modes |
| `cc310_kat` | true | both modes, test cost | both modes, test cost |

The first binding column covers an empty record and a record whose entries are all for other
build keys. A bound mode implies `point_steps` in every row, so the diagnostics storage the
bridge requires of a hardware provider (`ecp_bridge.zig:17-18`) is there
(`openthread_cli.zig:39`). The KAT image does not depend on the record, so it measures a mode
the same way under every build key, before and after the record holds an entry for it
(Qualification, below).

Routes. After `check_term` and before any hardware, the dispatcher decides whether the provider
takes a term: the term's mode is bound (`microzig_ecp_has_multiply`, `ecp_bridge.zig:53-59`),
and the term is not a generator term or the descriptor's `generator` is true. The bridge hands
the dispatcher that constant with the mode. The inputs of the decision are the entry the caller
used, the image's constants and one pointer comparison; in `secret` mode the dispatcher reads
neither the scalar nor a coordinate for it, and in `public` mode it reads only what it reads
today, the two scalars against one (`ecp_provider.c:298-300`).

| Request | Route with the mode bound | Route otherwise |
| --- | --- | --- |
| `mbedtls_ecp_mul` whose point argument is the group's generator object (key generation, public key from private, ECDSA signing, EC-JPAKE's first-round terms) | step path, unchanged (`ecp_provider.c:249-259`) | same |
| `mbedtls_ecp_mul` with any other point argument: an ECDH-style shared secret, EC-JPAKE's second-round multiplications by a sum of public keys (`ecjpake.c:340`, `:680`) and its last one by a point derived from the shared secret (`ecjpake.c:749-750`); classified `secret` (`ecp_provider.c:245-246`) | one `secret` whole multiplication, chosen without reading the point | step path. Upstream's comb then compares the point's coordinates with the generator's to pick its table (`ecp.c:2288-2289`), as it does in every image today; this design neither adds nor removes that comparison on the step path |
| ECDSA verification, u1·G + u2·Q through the public entry (`ecp_provider.c:369-372`), both scalars above one (`:298-300`) | one `public` whole multiplication for u2·Q; then the hardware-free private copy computes u1·G and the sum in one multiply-add with the whole result as a term of scalar one, on a freshly loaded group as the retry path uses (`:260-266`, `:315-332`), so the step-enabled group's cache is not touched. A fresh group has the generator's comb table from flash (`ecp_curves.c:748`, with `MBEDTLS_ECP_FIXED_POINT_OPTIM`, `mbedtls-microzig-config.h:64`) | step path (`ecp_provider.c:341-346`) |
| ECDSA verification with a scalar of zero or ±1 | step path: the upstream shortcuts apply | same |
| ECDSA verification whose key equals the generator by value | the row for u1·G + u2·Q: the key is a point of the caller's (`ecdsa.c:658`), not the group's generator object, so it is one `public` whole multiplication, correct and without the comb's advantage | same |
| Multiply-add through the default entry (EC-JPAKE's proof checks and key derivation; `mbedtls_ecp_muladd_restartable` in `ecp_provider.c`), classified `secret` | each term the provider takes whose own scalar is above one is one `secret` whole multiplication, blinded with the image RNG ([OpenThread §5](openthread.md#5-one-hardware-crypto-provider)); the other term and the sum run in the hardware-free private copy on a freshly loaded group, as for a verification. With `generator` false a term by the group's generator object is not taken. With no such term, the step path | step path |
| BLE SMP key pair and DH | the SMP provider's sliced job (BLE P-256 on the PKA), not this interface | same |

With both terms taken, which needs `generator` true or a caller that passes no generator object,
the dispatcher keeps its two whole multiplications and software addition
(`ecp_provider.c:307-314`); that is the ESP route and its host test
(`modules/openthread/test/crypto.c:67-71`). With neither taken it is the step path.

Route setting in the KAT image. The KAT image binds both modes and has to time the step route
too, as the dispatcher of an image with no mode bound runs it. Under the module's
`crypto_reference` feature, which only the KAT image sets (`build.zig:393`;
`modules/openthread/build.zig:21`, `:398`), the bridge's answer to the mode query
(`ecp_bridge.zig:53-59`) also depends on a route setting, `whole` or `steps`, which only the
test writes, between calls. At `steps` the answer is that neither mode is bound, and the
dispatcher runs the lines it runs in an image whose binding is empty
(`ecp_provider.c:245`, `:249-259`; `:298`, `:341-346`): it does not enter `whole` and reaches no adapter `run`. The
point's and the scalar's checks and conversions, `read_point` and `read_scalar`, run at both
settings, before the route is chosen (`:239`, `:286-287`). The setting is one load and one test inside the query.
The query is made once per `mbedtls_ecp_mul` and once per verification at either setting, so
the setting adds the same instructions to both hardware routes; it is the only test work
inside a timed call of the qualification (Test plan, Deployed work).

The call (`run`, in `cc310_provider.zig`):

1. Before any hardware: return `unavailable` when the adapter is not initialized
   (`cc310_provider.zig:83`), as the step adapters do (`:55`, `:62`, `:69`); the dispatcher
   then takes the step path (`ecp_provider.c:249-252`, `:341-343`), with no draw and no
   hardware from this call. In `secret` mode, draw the factor (Secret mode).
2. Start a job of its own, of the type `cc310_timing` already builds outside the SMP provider
   (`selftest/cc310_timing.zig:22-23`), from the scalar and the point, through its start from a
   projective point (`start_projective`, `cc310_job.zig:59-64`); `start_dh` (`:52-55`) is that
   start with Z = 1.
3. Step the job to its end with no entropy source (`cc310_job.zig:66`): the table, window,
   doubling, inversion and encoding units of BLE P-256 on the PKA, each in its own power bracket
   with the production wait bounds. Nothing but the job's units runs between them.
4. Wipe the job, the scalar copy and the factor on every exit, as `clear_job` does for the SMP
   job (`ble/crypto.zig:167-170`), and return the affine result.

The PKA keeps nothing across brackets (Invariants), and the call's table and accumulator are its
own, so an SMP job that is between two slices is neither read nor disturbed; it resumes when the
call returns. The time it waits is the foreground hold of BLE admission, below.

Adapter states in the KAT image. A figure that qualifies a mode is timed over the work a
deployed call does and nothing else (Test plan, Deployed work), and the same image must also
count what each call ran. Every adapter function starts by testing one flag and returns
`unavailable` when it is clear (`cc310_provider.zig:55`, `:62`, `:69`, `:77`, `:83`). That
branch is the only place the comptime `kat` option changes the adapter: where every other
image returns, the KAT image calls the KAT's function for that adapter, the counting wrapper
(`selftest/cc310_kat.zig:136-205`, `whole_run` for `run`). Past the guard every image calls the
driver directly (`cc310_provider.zig:56`, `:63`, `:70`, `:78`, `:84`).

| State | The flag | What a step hook, `block` or `run` executes |
| --- | --- | --- |
| Deployed | set, as `init` leaves it (`cc310_provider.zig:16`, `:18-20`) | the flag test, not taken, then the lines of a deployed adapter: the driver call, or steps 1 to 4 of `run`. No KAT code runs |
| Counted | clear. Only the KAT clears it, between calls, and it sets it again before it returns to the image | the flag test, taken, then the wrapper: its counters, its cycle stamps and health snapshots, the `ENABLE` read-back (`selftest/cc310_kat.zig:102-114`), all around the same driver call or around steps 1 to 4, and in the wrappers of `run` and `normalize_jac` a service of the fallback watchdog (Test plan, Watchdog) |

The KAT makes its known-answer calls, its byte comparisons and its counted passes in the
counted state, and its timed passes in the deployed state. A wrapper returns `unavailable`
itself unless the KAT has put the adapter in the counted state, so a call before `init`
(`openthread_cli.zig:295`) is refused in the KAT image as in every other; that test is in the
counted state only. Outside the KAT image only `init` writes the flag, and the branch returns
`unavailable` as it does today.

Secret mode. The common contract requires a whole provider to use the caller's RNG for an
established blinding ([OpenThread §5](openthread.md#5-one-hardware-crypto-provider), Faults,
validation and side channels). The call randomizes the projective representation of the point
(Coron 1999, randomized projective coordinates), the countermeasure Mbed TLS applies to its comb
accumulator (`ecp.c:1679-1720`, called at `:2078`):

- Factor: 32 bytes from the caller's RNG, accepted when 2 ≤ λ < p, Mbed TLS's range
  (`ecp.c:1193`), compared in constant time. A draw outside the range is discarded and drawn
  again, four draws at most; a draw is rejected with probability below 2⁻³¹. All draws happen
  before the first bracket, so no RNG callback runs while the CC310 is on (Invariants).
- An RNG callback error returns `rng_failed` with the callback's own status, which the dispatcher
  hands back unchanged (`ecp_provider.c:269-270`). Four rejected draws return `rng_failed` with
  `MBEDTLS_ERR_ECP_RANDOM_FAILED`, the status Mbed TLS gives for the same case (`ecp.c:1715-1717`).
  Neither starts hardware; neither falls back to another route.
- One bracket of a new `core.Kind`, `blind`, computes (λx, λy, λ) with two `MODMUL` and `AND`
  pairs, in `cc310/p256.zig`. The complete formulas take homogeneous coordinates (x = X/Z), so
  this is the point the job starts from, and every table entry and the accumulator carry the
  factor until the encoding divides it out.
- `public` mode draws nothing, runs no `blind` bracket and ignores the RNG, which the dispatcher
  passes as null (`ecp_provider.c:308-310`, `:322`).

Failures:

| Situation | Result |
| --- | --- |
| Not initialized; mode not bound, which in the KAT image includes its route setting at `steps` (Routes); a generator term | Before hardware. The dispatcher takes the route of the last column above; not a fault, and allowed under `fail` |
| `error.Busy` from the first bracket | `unavailable`: `call` returns it before it writes `ENABLE` (`core.zig:119`, `:129`), so nothing was accepted. Acceptance is that first `ENABLE = 1` write |
| `error.Busy` from a later bracket, `error.HardwareFault` from any, or a zero Z before the inversion | `hardware_fault`. The dispatcher returns `MBEDTLS_ERR_PLATFORM_HW_ACCEL_FAILED` (`ecp_provider.c:267-268`) with no software retry, under the image's `fail` policy (decision 5) |
| Result not canonical or not on the curve | the bridge's constant-time curve check of every whole result, followed by the stack scrub (`p256-ct`'s `on_curve_scrubbed`), turns it into the same fault (`ecp_bridge.zig:83-86`) |
| The software part of a verification fails (allocation, group load) | its own Mbed TLS error |
| Any failure | The caller's output is unchanged: the result is committed from the candidate on success only (`ecp_provider.c:272`, `:359`) |

Qualification. A mode enters the record only on board evidence from one run of the KAT image,
which binds both modes whatever the record holds and times every operation on three routes
(whole, steps, software), each timed call holding the work of a deployed call and each route's
counts taken in a pass of their own (Test plan, Deployed work; Whole multiplication
qualification). Every run of the image makes the same checks with the same samples, so there
is one kind of run and any of them can fill an entry. The run prints the build key it was built
with, and its verdicts fill the entry of that key and no other: a ReleaseSmall run says nothing
about a ReleaseSafe image, whose software and step routes are compiled differently, so that
image keeps the empty binding until a run under its own key exists. The entry names the board
and self-test in a comment:

- `public`: complete ECDSA verification, called as `mbedtls_ecdsa_verify`, is faster on the
  whole route than the same call on the step route, in each harvest state the build gives that
  route, and on the software reference, with the expected counts on every measured call.
  `public_max_us` is the largest `public` call of the adapter's `run` in the counted passes of
  those verifications.
- `secret`: the same comparison for `mbedtls_ecp_mul` by a peer point, every class of the
  whole-call t-tests of the same run, the scalar classes and the point class, passing the rule
  of Constant time (the provider t under 4.5; the inner t is printed and does not decide), and
  the host trace test of Constant time pass with the `blind` bracket.
  `secret_max_us` is the largest `secret` call of `run` in the counted passes of the run's
  entry calls, factor draws included.
- Neither cost counts the KAT's own known-answer cases, which run in the same image through
  the same wrapper of `run`: their calls draw the factor through the KAT's `rng`, which reads
  the RNG peripheral directly (`selftest/cc310_kat.zig:237-246`), where the qualification's
  entry calls draw through the stack's `otPlatCryptoRandomGet`
  (`selftest/cc310_qualification.zig:32-34`), the RNG a deployed image has. The wrapper's
  maximum over every call it counted, known-answer cases included, is printed after the
  qualification and recorded beside the costs (Timing and size budget); it is not an entry.
- A mode that is not faster stays null, and its requests keep the step path.
- The two modes are judged separately from the one run: the run's checks are the same whichever
  mode is entered, and a mode already in the record is measured again by the same run, against
  the same step route.
- Every verdict is taken through the call a consumer makes, on the driver and with the RNG a
  deployed image has (Test plan, Whole multiplication qualification, Configuration). The two
  costs are the time of the adapter's `run`, the interval the descriptor's cost members
  describe (`provider.zig:29-37`). The KAT's wrapper of `run` stamps it in the counted passes,
  around steps 1 to 4 and with its own counting outside the stamps, so no stamp is inside a
  timed entry call (Adapter states). A cost is rounded up to a whole microsecond. The
  stamped interval leaves out the adapter's flag test, a load and a branch, and nothing in
  this design admits or refuses work on a cost (BLE admission, last paragraph). The KAT
  image has no radio stack: what a whole multiplication holds beside BLE is measured in the
  coexistence image (BLE admission, below), not read from the record.
- An entry stands for the tree it was measured on. A change that can move its figures (the
  pinned Zig, Mbed TLS or OpenThread version, the adapter, the job's units, the dispatcher)
  reruns the qualification under each key the record holds, in the same PR, and corrects or
  removes the entry.

BLE admission. A whole multiplication is synchronous. The largest `run` interval of the
qualification's counted entry calls, across secrecy and TRNG modes, was 129.7–132.5 ms on the
hard-float build (Timing budget). That range is the record's costs. It is not the longest call
the board ran: over every call the KAT counted, its known-answer cases included, the longest
was a `secret` call of 8 996 965 cycles, 140.6 ms, with TRNG collect (Evidence). BLE admission depends on the complete
foreground workload. In the connected join windows on the whole route, on the hard-float build
with the TRNG-off entry of the qualification run before the record's, the commissioner's longest hold was 1 505 036 µs and the joiner's
was 2 239 746 µs, both at 30 ms BLE (Evidence). Both exceeded the hold threshold, so the gates
stay on both sides of the handshake under decisions 7 and 8.
One `JoinGate` covers the CLI's joiner and commissioner starts and the first SRP host-name
set. It refuses if a connection is open,
stops advertising and checks the connection again. Advertising resumes when the joiner is
idle, the commissioner is disabled and the SRP host name is null, with no connection.
The commissioner receives relayed frames inside `node.process` (`commissioner.cpp:804-834`
in the pinned OpenThread), and the SRP client signs on a timer inside `node.process`
(`srp_client.cpp:2299-2309`). The first SRP registration exceeded the hold threshold in
Connected SRP (Evidence), so the same gate covers SRP.

Every way the BLE and Thread image (`cc310_thread_ble`, `build.zig:282`) can reach P-256 through
OpenThread, and what covers it:

| Holder | Where the P-256 work runs | Coverage |
| --- | --- | --- |
| Joiner (`otJoinerStart`, called only by the CLI's `joiner start`, `cli_joiner.cpp:159`) | the DTLS client handshake, inside `node.process`, from the start until the joiner is idle | the redirected start calls `JoinGate.begin`; the gate refuses a join while any holder has it |
| Commissioner (`otCommissionerStart`, called only by the CLI's `commissioner start`, `cli_commissioner.cpp:552`) | the DTLS server handshake of each joiner, inside `node.process`. Handshake frames are accepted only in the active state (`commissioner.cpp:813`), and the secure agent is open only from the start to the stop (`:268`, `:299`) | the commissioner's enabled period holds the same gate as a join (below) |
| ECDSA verification | no caller in the image: OpenThread verifies signatures only in the SRP server (`srp_server.cpp:1507`), which the configuration leaves off (upstream default, `config/srp_server.h:52`; not set in `openthread-core-microzig-config.h`), and DTLS has no certificate to verify, since the one key exchange is EC-JPAKE (`mbedtls-microzig-config.h:50`) | nothing to cover; the `public` mode has no consumer in this image |
| SRP client (`OPENTHREAD_CONFIG_SRP_CLIENT_ENABLE`, `openthread-core-microzig-config.h:9`) | every update message, in one pass of `node.process`: the pass reads the key and parses it, or generates and stores it when there is none (`srp_client.cpp:1199`, `:1295`, `:1301`), parses it again for the key record (`:1690`) and signs (`:1837`). So a first registration generates a key and signs in the same pass, and every later update (a refresh, a retry, a removal) signs. All are generator terms: the step path, which this design does not change. The first registration with a reseed exceeded the hold threshold beside a connection (Evidence) | the client holds the gate while it has a host name (below) |
| Border agent, secure CoAP API, TCAT | not compiled: upstream defaults off (`config/border_agent.h:52`, `config/coap.h:99`, `config/misc.h:587`), not set in the module's configuration | nothing to cover |
| BLE SMP | the sliced job, not this interface | BLE P-256 on the PKA |

The table is about P-256. Other long foreground work the same CLI can start, the PSKc derivation
for one (`cli_dataset.cpp:486`, `cli.cpp:4100`; PBKDF2 over AES-CMAC, Operations and consumers), is not
CC310 work, is not gated by this design and is unmeasured beside a connection.

The commissioner gate reuses the join gate; it is not a second gate model:

- Start. `cli_commissioner.cpp` is compiled with `otCommissionerStart` renamed to an image
  function, as `cli_joiner.cpp` is for `otJoinerStart` (`modules/openthread/build.zig:380-381`),
  under the same `cli_join_gate` feature. The image function calls the same `JoinGate.begin` on
  the same gate object, returns `OT_ERROR_BUSY` when it refuses, and otherwise calls
  `otCommissionerStart`, as `start_joiner` does (`openthread_cli.zig:451-465`).
- One holder. The gate has one `paused` flag (`join_gate.zig:3`, `:6`), so a join start while
  the commissioner is enabled is refused, and the reverse. Both open the stack's one secure
  agent for their handshakes (`joiner.cpp:129-130`, `commissioner.cpp:268`); whether upstream
  would run the two together was not examined, and the gate does not need it to.
- Resume. `resume_if_done` (`join_gate.zig:32-46`) takes the commissioner's state beside the
  joiner's and the SRP host-name fact. Its commissioner term requires
  `otCommissionerGetState` to return `OT_COMMISSIONER_STATE_DISABLED`. `poll_ble` already asks on every
  pass while the gate is paused (`openthread_cli.zig:429-435`). Polling the state, not wrapping
  the stop command, covers every way the commissioner ends: the CLI's stop, a start that fails
  after the gate was taken (`commissioner.cpp:265-266`, `:281-287`), a rejected petition
  (`:726`) and a failed or rejected keep-alive (`:752`, `:791`, `:796`).
- Why the whole enabled period, and not each joiner's session: the session starts with a frame
  from the radio, and by then a BLE connection could already be open. Refusing the joiner there
  would fail a join the commissioner had announced it accepts, and the only other exit is to
  drop the BLE connection.

One condition for every holder. A holder has two parts: the redirect of the call that starts
it, and its term in the resume predicate. Both parts of every holder are compiled under the one
value `cli_join_gate` (`build.zig:356`), which reaches the module's rename as a feature
(`build.zig:390`, `modules/openthread/build.zig:380-381`) and the image's export and poll as an
option (`build.zig:366`, `openthread_cli.zig:429-435`, `:444-448`). No holder has a condition of
its own, and nothing else selects either part:

| Holder | Redirect | Term in the resume predicate | Condition of both |
| --- | --- | --- | --- |
| Joiner | `otJoinerStart` renamed in `cli_joiner.cpp` (`modules/openthread/build.zig:380-381`) to the function the image exports (`openthread_cli.zig:444-448`) | the joiner is idle (`join_gate.zig:41-43`, asked at `openthread_cli.zig:429-435`) | `cli_join_gate` |
| Commissioner | `otCommissionerStart` renamed in `cli_commissioner.cpp` to a function the image exports | the commissioner is disabled | `cli_join_gate` |
| SRP client | `otSrpClientSetHostName` renamed in `cli_srp_client.cpp` to a function the image exports | the client has no host name | `cli_join_gate` |

So an image has both parts of every holder it gates, or no gate at all (the coexistence
image). A term without its redirect would hold advertising off for a state no gated call set;
a redirect without its term would resume advertising under a running holder. A rename with no
image function fails at link time. A term without its rename, and a redirect without its term,
are caught by the board's admission test of each holder, which requires the refusal beside a
connection, advertising off while the holder runs, and the resumption (Test plan).

The SRP client. Connected SRP reached the Gate outcome (Test plan and Evidence). The gate
is part of every build of `cc310_thread_ble`. A change that can move an update pass's hold
(the pinned Zig, Mbed TLS or OpenThread version, the step adapters, the SHA-256 provider, the
dispatcher or the image's entropy function) repeats Connected SRP in the same PR and updates
Evidence. The shared gate uses the client's host name as its holder state:

- What can be refused. The client is not started by a call the image sees: auto-start is on by
  default (`config/srp_client.h:79-80`, `:90-91`; the module's configuration does not set it),
  so the client starts itself when the network data shows a server (`srp_client.cpp:2520`) and
  resumes by itself when the node attaches again (`:542-562`, `:487-491`). But it sends nothing
  without a host name: `UpdateState` returns before it schedules an update while the name is
  null (`:2140`, `:2228`), an update is sent only from the timer, in the states that function,
  an earlier send or its timeout set (`:2299-2309`, `:1152`, `:1947`, `:2320`), and key generation and
  signing happen only inside a send (`:1199`, `:1837`). The name is set in one place
  (`SetHostName`, `:578-593`), which only `otSrpClientSetHostName` reaches, and in this image
  only the CLI's `srp client host name` calls that (`cli_srp_client.cpp:346`, `:349`).
- Start. `cli_srp_client.cpp` is compiled with `otSrpClientSetHostName` renamed to an image
  function beside the joiner and commissioner redirects. With no host name set
  (`otSrpClientGetHostInfo`, `mName` null), the function calls `JoinGate.begin` on the same
  gate object, returns `OT_ERROR_BUSY` when it refuses, and otherwise calls
  `otSrpClientSetHostName`. With a name already set the client holds the gate, and the function
  only passes the call on: the CLI sets the name a second time from its own buffer and ignores
  that result (`:349`), and a rename before the first registration is allowed upstream
  (`srp_client.cpp:584`).
- The activity periods, all inside the time a name is set, so all inside the hold: the client's
  start, by a command or by auto-start, before or after the name; the first registration with
  its key generation; every refresh the client's lease timer schedules; every retry; the
  re-registration after a detach and attach or a change of server; and the removal's own signed
  update. A client that is stopped or paused with a name set still holds the gate, since
  nothing the image sees would start it again.
- Resume. `resume_if_done` takes a third fact, whether the client has a host name, and resumes
  advertising only when the joiner is idle, the commissioner is disabled and the name is null.
  The fact is added with the redirect, under the same `cli_join_gate` (One condition for every
  holder, above): no build has one without the other.
  The name becomes null when the host is cleared (`srp client host clear`,
  `cli_srp_client.cpp:528`, `srp_client.cpp:900`) and when a removal completes
  (`srp_client.cpp:2063-2070`), which is at once for a host that was never registered
  (`:854-860`). Polling the name covers both, and a `SetHostName` that fails after the gate
  was taken.
- One holder, as above: the one flag refuses `srp client host name` while a join or the
  commissioner holds the gate, and refuses `joiner start` and `commissioner start` while the
  client has a name. A node that has registered clears its host before it commissions.
- Taking a built gate out again is a source change like putting it in, on a new measurement
  and with this document updated. No build option does it.

The image keeps advertising off and holds no BLE connection while the commissioner is
enabled or the SRP host name is set. An open link causes `commissioner start` and the first
`srp client host name` set to return Busy. The bench-only coexistence image has no redirect and no gate
(`cli_join_gate` is false there, `build.zig:356`), so it can measure each holder beside a
connection. The other Thread images have no BLE (`build.zig:266`, `:281`).

The declared costs stay admission facts for a later decision: nothing in this design admits a
whole multiplication beside an open connection.

Harvest. The call's brackets are the job's unit kinds and `blind`. The production predicate
selects none of them and is not changed (`trng.zig:259-265`): the harvesting kinds stay the
point-hook kinds the bench chose. A multiplication that moves from the step path to the whole
multiplication no longer runs point hooks, so it harvests nothing; yield is reported per kind as
before (Test plan).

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
| OT `Owner.entropy` via `otPlatEntropyGet`: the CTR_DRBG seed (entropy, then nonce: two `mbedtls_entropy_func` calls, `ctr_drbg.c:469-476`), each reseed after `MBEDTLS_CTR_DRBG_RESEED_INTERVAL` requests (`ctr_drbg.c:632`), each call gathering `MBEDTLS_ENTROPY_MAX_GATHER` bytes from the one source (`entropy.c:203-220`, `crypto_platform_mbedtls.cpp:536-566`). OpenThread's non-crypto PRNG seed does not reach it directly: in FTD and MTD builds, the only ones in which this tree builds the stack's crypto (`modules/openthread/build.zig:66-73`, `:350-351`), it comes from `Random::Crypto::Fill`, the CTR_DRBG (`random.cpp:57-59`); `otPlatEntropyGet` seeds it only in builds that are neither (`:61`) | the application's function fills from `hal.rng` or `hal.ble.random_bytes` | the same function then calls `trng.mix(buffer)` | the same function then calls `trng.xor_fill(buffer, deadline)` | `.harvest`: as the draw. `.collect`: `xor_fill` collects until the buffer is covered; at the deadline `error.Timeout`, a block that never signs on `error.HardwareFault`, and `error.Busy` (unreachable: `f_rng` runs outside every hook), each mapped to `EntropyUnavailable` | `.harvest`: nothing mixed; `.collect`: `error.TrngFailed`, mapped to `EntropyUnavailable`, which OpenThread treats as fatal (`modules/openthread/src/platform.zig:8`, `radio.fail(.entropy)`), as an RNG timeout is today |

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
call. Reaching the turn cap returns `Timeout` from `xor_fill` and the calibration buffer fill
after shutdown. Each of those loops also charges one opening reservation per bracket against
the time remaining at entry, using that quotient as a retry cap even if the clock stops. A wait that ends without a ready or error bit leaves the collection not ready: dropped,
counted as not ready, never a discard and never a Fault, since the TRNG's pace is not a hung
engine. The wait has no re-read: a re-read is one more turn, and the start check decides it like
any other.

- `top_up()`: returns `error.TrngFailed` at once when a failure is latched, and returns at once when
  the buffer is full. Otherwise one bracket with D = the entry reading + `top_up_budget`.
  Success requires new bytes in the buffer. A startup-only or pending sample returns
  `error.NotReady`; a hardware discard also returns `error.NotReady`,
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
from a `CYCCNT` read just before the `hal.time` admission reading to the next such reading
or the caller-observed return. The opening and terminal poll windows use shared handoff
timestamps to partition power-up, start, read-out and shutdown into the named costs. Retry
bookkeeping and the return from power-down are included in the adjacent spans. Measurements
round up to whole µs. `trng.step_costs` holds them (Code map), and the calibration pass fails if a measurement
exceeds the value held.

| Symbol | Interval it spans |
| --- | --- |
| C_up | from the `CYCCNT` read before the opening check's `hal.time` reading, through the compare, `call` entry, `in_call`, the counter enable and `ENABLE = 1` (the measured opening path), then the bound of 7: the `HOST_SIGNATURE` wait at its bound, timed from `ENABLE = 1`, its re-read and the `IMR` write; the bound is set from the bench's slowest span from `ENABLE = 1` to the `HOST_SIGNATURE` read that matches |
| C_start | `RNG_CLK = 1` through `NOISE_SOURCE = 1`, with the start read-back taken at `trng_start_turns` turns. The calibration image requires separate full-turn samples for a matching final read-back, a final miss, and a final miss that latches and clears the buffer. The deployed cost uses the slowest measured start. Miss and latch samples also cover shutdown through the return |
| C_turn | one sample-wait turn: the admission reading, compare, `RNG_ISR` read and transition to the next turn or read-out |
| C_harvest | after a ready turn: six `EHR_DATA` reads, the health tests over 192 bits, and the append (`top_up`) or the XOR of up to 24 bytes into `out` and the append of the rest (`xor_fill`) |
| C_off | `NOISE_SOURCE = 0`, the `AUTOCORR_ERR` check and, when set, its RNG reset and clock restore, `RNG_ICR`, `RNG_CLK = 0` |
| C_exit | from `ICR` through `ENABLE = 0` and bracket retry bookkeeping to the next admission or API return |
| C_mix | `xor_fill`'s first admission, XOR of up to 32 harvested bytes, and retry setup through the next admission or API return |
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
| DWT `CYCCNT` | read by `hal.cc310` for wait bounds (the power-up bound C_up in a `top_up` or `xor_fill` bracket included), and by the bench self-tests for the step constants (Timing model), through core's `cpu.dwt_cycle_counter` (`core/src/cpus/cortex_m.zig`): `enable()` on entry to `call` (sets `TRCENA` and `CYCCNTENA` if off, leaves them on), then `read()` | debuggers, profilers and `hal.usbd` use the same free-running counter | never written or reset; `enable()` returning `error.CycleCounterUnavailable` (`NOCYCCNT`) makes the waits end by loop turns alone (Timing budget), as `hal.usbd` does (`usbd.zig:283-285`); the TRNG power-up bound then holds only for a power-up within C_up (Timing model, 7) |
| RAM staging block (64 bytes) | `hal.cc310.hash`, inside one `call` | — | foreground only |
| ECB | MPSL in BLE images, `hal.ecb` otherwise | unchanged | — |
| RNG peripheral | BLE entropy pool (`entropy.zig`), or `hal.rng` | unchanged: the SDC reaches it only through `rand_poll`; MPSL does not reserve it (`mpsl.rst`) | — |
| `CC_RNG` registers, noise source, EHR | `hal.cc310.trng`, inside one `call`, with `cc310_trng` other than `.off` | nobody; MPSL does not reserve the CRYPTOCELL | one foreground context; noise source off and `RNG_ICR` cleared while clocked, then the RNG clock gated, before `ICR` and `ENABLE = 0` on every exit |
| Harvest buffer (32 bytes), health-test counters, latch | `hal.cc310.trng`: written in `call` (harvest) and by `mix` (consumes and zeroes) | read by `health()` | foreground only; `mix` runs outside any `call` |
| BLE job table, accumulator and scalar | the BLE provider, in RAM | the PKA holds a copy only inside one unit, so an OpenThread call between two BLE units cannot corrupt the job | foreground only |
| Mbed TLS points (`mbedtls_mpi`) | Mbed TLS | the glue copies them in and out within one hook call | foreground only |
| OpenThread whole-multiplication job: table, accumulator, scalar copy, blinding factor | the `p256.multiply` adapter, for one call | the PKA holds a copy only inside one unit; the SMP provider's job is a separate instance and is not stepped during the call | foreground only; wiped on every exit |
| Whole-multiplication qualification record and each image's binding | `examples/nordic/nrf5x/build.zig`: a build constant with one entry per measured build key, and one value per image derived from the entry of the image's key | the record is read by the binding only; the binding by the image options and the module feature | immutable in an image |
| BLE admission gate (`JoinGate.paused`), BLE and Thread image only | the redirected `joiner start`, `commissioner start` and `srp client host name` functions (set) and `poll_ble` (clear), in `openthread_cli.zig` | the same functions; one holder at a time: the joiner, the commissioner or the SRP client while it has a host name | foreground only: the CLI and `poll_ble` run from the one main loop |
| KAT route setting (`whole`, `steps`) | the KAT self-test, between calls; KAT image only | read by the bridge's mode query, before the dispatcher converts an operand or reaches the adapter | foreground only; compiled under the module's `crypto_reference` feature, so into no other image |
| Adapter flag (`initialized`, `cc310_provider.zig:16`) | `init`; in the KAT image also the KAT self-test, between calls, to pick the counted or the deployed state | read by every adapter function as its first test | foreground only; the KAT restores it before it returns |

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
| `trng_wait_bound` turns pass in a sample wait | — | — | — | — | — | not ready, then shutdown; `top_up` returns `NotReady`, `xor_fill` and the calibration buffer fill return `Timeout` | — |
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
| `p256.multiply` adapter: in `secret` mode the `blind` bracket, then the job's `table`, `add`, `dbl`, `invert` and `encode` units, one `call` each | the common dispatcher, from Mbed TLS inside `process` or an `ot*` call | each bracket runs (as the BLE units); no deadline, no clock read | `Busy`: `unavailable` from the first bracket, a fault from a later one (Whole multiplication for OpenThread, Failures) | same | same | same | same |
| `hash.block` | `mbedtls_internal_sha256_process` | run (same) | `Busy` | `Busy` | `Busy` | `Busy` | `Busy` |
| `trng.top_up` (`.collect`) | the application's loop | run: one bracket with D = entry + `top_up_budget`, start-checked steps, own work ending before D (Timing model); returns success with a harvest, or at once when the buffer is full; `NotReady` (not ready, or a hardware discard), `TrngFailed` when a failure is latched or this collection latched one, `HardwareFault` when power-up passes C_up (Entropy, `.collect` entry points) | `Busy` | `Busy` | `Busy` | `Busy` | `Busy` |
| `trng.xor_fill` (`.collect`) | the application's `Owner.entropy`, from `otPlatEntropyGet` (the Mbed TLS entropy poll for the CTR_DRBG) | run: the first XOR if it fits, then one bracket per collection while `out` is not covered and the opening check passes; success once covered, `Timeout` when a check fails first, `TrngFailed` when latched, `HardwareFault` when power-up passes C_up | `Busy` | `Busy` | `Busy` | `Busy` | `Busy` |
| `trng.mix` | `crypto.zig` draws; the application's `Owner.entropy` | run (RAM only, no `call`) | run | run | run | run | run |
| `trng.health` | the application, the self-test | run (RAM only) | run | run | run | run | run |
| `grp_capable`, `ecp_init`, `ecp_free` (glue) | Mbed TLS | run (no hardware) | run | run | run | run | run |

BLE admission entry points run outside CC310 brackets. The three CLI redirects acquire
through `JoinGate.begin` and return Busy if a link is open or a holder already has the gate.
An SRP set with a name already present calls OpenThread directly. `poll_ble` releases the
gate when the joiner is idle, the commissioner is disabled, the SRP name is null and no link
is open.

### Timing and size budget

| Item | Value | Source | Used in |
| --- | --- | --- | --- |
| CPU clock | 64 MHz | nRF52840 PS, CPU, Electrical specification (CPU performance) | wait bounds in DWT cycles |
| BLE unit, every kind | target 1 ms | [nrf-ble.md](nrf-ble.md), Slice budget | unit sizes; `selftest_p256` and the BLE gate report each kind's worst |
| Any single wait (`HOST_SIGNATURE`, `PKA_DONE`, `PKA_PIPE`, `MEM_TO_DIN_INT`, `HASH_BUSY`, the PKA reset) | `Driver(.{}).wait_bound` = 64 000, except the `HOST_SIGNATURE` wait of a `top_up` or `xor_fill` bracket, whose bound is C_up (Timing model, 7): the wait gives up when 64 000 `CYCCNT` cycles (1 ms) have passed or after 64 000 loop turns, whichever comes first, then re-reads its status once (Invariants). A turn is a volatile load, a compare and a branch, so no fewer than three cycles (`usbd.zig:84-92` reasons the same way), and the turn bound alone, used when `CYCCNT` is unavailable, is never under 1 ms | derived: no wait may outlast the unit it is part of; the measured worst opcode and power-up times are recorded beside it. `CYCCNT` also counts time spent in preempting handlers (MPSL, USB; nrf-ble.md's gate figures include it), so the bound is a hang detector, not a timing check; the re-read keeps a preempted wait whose operation finished from becoming a Fault. The TRNG sample wait is not one of these waits (Timing model) | Fault |
| Wait bound in test images | `cc310_timing`: `Driver(.{ .wait_bound = 64_000_000 })`, 1 s, so an operation over 1 ms (the `MODEXP` inversion the design first planned, a `normalize_jac` call) is measured, not faulted; the forced-fault test: `.opcode_wait_bound = 0`, which applies to the opcode waits (`PKA_DONE`, `PKA_PIPE`, `MEM_TO_DIN_INT`, `HASH_BUSY`) only, while the power-up and reset waits keep `wait_bound`, so the fault the test sees is the opcode wait's | design choice | `cc310_timing`; the fault test in the test plan |
| OT hook call (`double_jac`, `add_mixed`, `normalize_jac`, `hash.block`) | target 1 ms each, measured; `normalize_jac` longer, since it runs the whole inversion chain (BLE P-256 on the PKA, Inversion). No ceiling is enforced at run time on any of them (Timing model) | same derivation | per-call time in the `cc310_timing` self-test; the OT multiplication hold |
| Inversion method | the `MODMUL` and `AND` square-and-multiply chain over p − 2, for the BLE `invert` units and the `normalize_jac` hook; `MODEXP` not used. Decided by `cc310_timing` on the XIAO nRF52840: the whole `MODEXP` `invert` unit exceeded the BLE gate's step threshold of 1 ms − 32 µs | `cc310_timing` self-test, the deciding measurement; the threshold from [nrf-ble.md](nrf-ble.md), Gate thresholds | BLE P-256 on the PKA (Inversion); `invert_units` |
| OT multiplication hold (one `mbedtls_ecp_mul` or `_muladd`) | the per-operation double, add and normalize hook counts reported by `cc310_kat` times the measured per-hook time, plus Mbed TLS's software between hooks | derivation; measured on the board | the coexistence pass criterion below |
| OT whole multiplication (one `p256.multiply` call) | largest `run` interval of the qualification's counted entry calls, TRNG off / harvest / collect: public 132 085 / 129 734 / 131 606 µs; secret 132 526 / 130 078 / 131 955 µs. The KAT's known-answer cases are excluded, since they draw through the KAT's own RNG rather than the deployed one (Whole multiplication for OpenThread, Qualification) | XIAO nRF52840 Sense, ReleaseSmall `cc310_kat` on the hard-float build, with the scalar and point checks constant time, 5 classes × 256 pairs per run (Evidence) | the record's `public_max_us` and `secret_max_us` for the three ReleaseSmall keys; these are individual call measurements, and the complete join windows below settle BLE admission |
| OpenThread route comparison | the whole route's largest call against the other routes' smallest, public ECDSA verify, whole / software / steps: 20 373 048 / 34 137 365 / 34 440 817 cycles; secret peer multiplication: 8 551 528 / 22 345 967 / 24 503 894 cycles | same KAT build, TRNG off; harvest and collect in Evidence | the whole route improves both measured workloads |
| Software generator multiplication | about 104 ms (comb over the fixed table) | earlier board measurement | why the CC310 descriptor leaves generator terms on their existing routes |
| Longest foreground hold in an EC-JPAKE join coexistence window | threshold 200 ms − q (Hold reading, below); whole route: commissioner 1 505 036 µs, joiner 2 239 746 µs, both at 30 ms BLE | XIAO nRF52840 Sense, ReleaseSmall, TRNG off, coexistence image with the TRNG-off entry of the qualification run before the record's, hard-float build (Evidence, which also gives the earlier soft-float figures) | both Over limit; decision 7 and the commissioner gate stay |
| Foreground hold in a Connected SRP update pass | threshold 200 ms − q; first registration with no key and a primed reseed 317 688 µs on the hard-float build. The other kinds were measured only on the earlier soft-float build, on the point-step route: removal 131 867 µs, stored-key registration 131 623 µs, lease refresh 132 202 µs, retry 132 111 µs | same coexistence image and board, 30 ms BLE (Evidence) | first registration Over limit; SRP holds the gate while a host name is set |
| Hold reading | a measured hold passes only below the hold threshold, 200 ms − q = 199 968 µs; a reading at or past it is over the limit, since it cannot show the hold under 200 ms | derivation from the code: `read_unchecked` (`port/nordic/nrf5x/src/hal/time.zig:169-173`) takes the whole RTC ticks counted at 32 768 Hz and floors their microseconds, so a reading falls short of the true instant by under 10⁶/32 768 + 1 ≈ 31.52 µs and never exceeds it. A hold is the difference of two readings, so it is within 31.52 µs of the true hold either way, and q = 32 µs (the reading quantum of the Timing model, and of [nrf-ble.md](nrf-ble.md), Gate thresholds) bounds it: a reading below 199 968 µs means a true hold under 200 ms, and a reading at the threshold may come from a true hold as short as 200 ms − 2q. The bound takes the RTC's tick rate as exact: the image starts MPSL on the crystal (`openthread_cli.zig:281`), and the frequency tolerance of the board's crystal is not in q (unverified) | every comparison of a measured hold with 200 ms in this document; `stats`' "Thread hold below 200 ms" (`openthread_cli.zig:85`, `:489-491`) |
| `ENABLE` power-up to the first register access | measured (`HOST_SIGNATURE` poll count, and the span in `CYCCNT` cycles) | the PS CRYPTOCELL chapter gives no figure | the first wait's bound; C_up, the opening path plus twice the slowest span plus the re-read and the `IMR` write (Timing model, 7) |
| SHA-256 block | faster than software including power-up and the staging copy, or decision 3 leaves it off | to be measured | decision 3 |
| TRNG start read-back | at most `trng_start_turns` = 8 turns (two register writes and a read each); the turns taken are measured. Not a wait past a bound: a miss drops the collection, never the operation. One step: never cut short by a time check, so a miss is the hardware's | design choice over the 4-cycle `RNG_SW_RESET` (SVD); `cc310_trng` self-test | Harvest cost inside a bracket; hardware discards |
| TRNG collection (192 bits) | to be measured per `ROSC_LEN` and `SAMPLE_CNT` over the bench sweep; at least 192 × `SAMPLE_CNT` CPU cycles if each sample gives one raw bit (unverified) | `cc310_trng` self-test; SVD `SAMPLE_CNT`; the PS gives no figure | the choice of `ROSC_LEN` and `SAMPLE_CNT`; the harvesting kinds; `trng_wait_bound` |
| TRNG hardware-discard rate | to be measured per parameter set over the sweep: the share of collections discarded by CRNGT, the other hardware bits or a start miss, and whether `WATCHDOG_INT` ever sets with `RNG_WATCHDOG_VAL` at 0 | `cc310_trng` self-test | `trng_max_discards` (Health tests) |
| TRNG throughput | measured on a XIAO nRF52840 Sense with the chosen parameters: `xor_fill` gives about 15 kB/s when the call includes the startup test and about 50 kB/s after it. The share of each bracket kind's brackets that harvest under `.harvest` is printed per kind by the `cc310_timing` self-test | `cc310_trng` self-test | `.collect`'s powered time per byte; whether every unpreempted `top_up` yields (T_col ≤ W_top − C_turn, Timing model), and the share of `top_up` calls that yield; the OT entropy deadline the application passes |
| Harvest cost inside a bracket | per bracket kind, three figures with their sample counts: C_start, the exit read-out when ready (`RNG_ISR` read and C_harvest), the exit when not ready (`RNG_ISR` read); plus C_off. A kind whose brackets are all shorter than a collection has no ready read-out and is excluded from the set; a kind whose brackets all outlast the slowest collection has no not-ready exit, which is the `RNG_ISR` read the ready exit starts with, so its ready figure bounds it. Every BLE unit kind in the harvesting set stays under the step threshold of 1 ms − 32 µs | `cc310_timing` with `.harvest` (Test plan) | the harvesting set, chosen at comptime (Entropy) |
| TRNG step constants | C_up, C_start, C_turn, C_harvest, C_off, C_exit, C_mix (Timing model): each the worst over the calibration pass with no radio stack running, in DWT `CYCCNT` cycles at 64 MHz from a `CYCCNT` read just before the `hal.time` read that made the start check, rounded up to whole µs; C_up is the measured opening path up to `ENABLE = 1` plus twice the slowest power-up span plus its re-read and `IMR` write. Margin m = 8 µs, a design choice for the paths the bench cannot sample (Timing model); that it covers them is unverified. The XIAO calibration gives C_up = 14 µs (opening 6 µs, doubled power-up span 6 µs, tail 2 µs), C_start = 13 µs, C_turn = 3 µs, C_harvest = 71 µs, C_off = 5 µs, C_exit = 4 µs and C_mix = 16 µs. C_start and C_off are the maxima over two flash placements of the same machine code, since the two placements measured differed by under a microsecond in each. The miss and latch paths through return took at most 14 and 17 µs rounded up, within C_start + R. Held in `trng.step_costs` | `cc310_trng` self-test, XIAO nRF52840 bench runs 4 and 6; m: design choice | the start checks; W_top; `Driver`'s comptime assert `top_up_budget` ≥ q + m + C_up + C_start + R |
| Preemption P | outside the driver's budget and not bounded by it: MPSL's handler time per connection event is unpublished (unverified, [nrf-ble.md](nrf-ble.md)). A call returns before D + P, P being the handler time after its last passing start check | Timing model | stated; the gate's readings include it |
| `trng_wait_bound` | turns per sample wait: covers the sweep's slowest valid collection at the chosen parameters, so it only ends a wait whose clock has stopped | `cc310_trng` sweep | the sample wait |
| `top_up` call | own work under `top_up_budget`, default 500 µs, half the slice. The opening reservation is 76 µs and W_top is 318 µs. The measured 422 µs collection exceeds W_top − C_turn = 315 µs, so this setting gives no guaranteed sample. The call returns before D + P; every unpreempted call that opens a bracket yields when T_col ≤ W_top − C_turn (Timing model). A gate reading can exceed the true time by q, so the reading stays at most the step threshold of 1 ms − 32 µs while own work plus P stays within 1 ms − 2q: the default leaves a preemption allowance A_P = 1 ms − 2q − `top_up_budget` = 436 µs | derivation from the slice budget and gate thresholds ([nrf-ble.md](nrf-ble.md)) and the constants row; A_P is a design choice, since MPSL's handler time per connection event is unpublished (unverified) | BLE slice budget: its gate reading, P included, is checked as a unit's is, in the beside-BLE run. A reading over the threshold fails that run and goes to David with the reading and the call's path; `top_up_budget` changes only by a decision recorded here, never by subtracting one run's excess |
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
| P + 0 = P, 0 + Q = Q, P + P = 2P, P + (−P) = 0 in Mbed TLS's encoding (zero is X = 1, Y = 1, Z = 0) | `ecp.c:641-646`, `:1607-1640` | `add_mixed` glue and hook | host: `openthread crypto: add_mixed hook matches software` (private upstream software copy against provider steps over `std.crypto`) for each case, with R aliasing P and Q |
| Q.Z ∉ {0, 1}, or Q.Z with no limbs → `BAD_INPUT_DATA` | `ecp.c:1607-1627` | `add_mixed` glue | host: same test |
| `normalize_jac` never sees Z = 0; `normalize_jac_many` never sees T_size < 2 and rejects a zero point | `ecp.c:1313`, `:1361-1362`; `ecp_internal_alt.h` contract | glue | host: a zero point after other entries is rejected with `BAD_INPUT_DATA`, and every entry, the earlier ones given with Z ∉ {0, 1} so that a normalization would change them, is byte-identical to its input; the Mbed TLS software result is checked separately |
| `free` after a faulted hook is safe | `ecp.c:2650-2653`, `:2858-2861`; the ALT contract (`ecp.c:34-58`) | `ecp_free` touches no hardware | host: fault injected in a hook, then `mbedtls_ecp_mul` returns `HW_ACCEL_FAILED` and the next call succeeds |
| Constant time: fixed unit and opcode trace, no flag reads, no `MODINV`/`DIV` | this design (Constant time) | `cc310_job`, `cc310/p256.zig` | host: `cc310_job: every scalar runs the same unit and opcode trace`, `cc310 p256: hook traces are input-independent`; board: `cc310_timing` |
| Whole multiplication: 1 ≤ k < n and a valid finite point, checked before dispatch; the result checked on the curve before it is committed | SEC 1 v2 §3.2.2; the common contract ([OpenThread §5](openthread.md#5-one-hardware-crypto-provider)) | `read_scalar`, `read_point`, `check_term` and `whole` in `ecp_provider.c` (`:34-186`, with their helpers), both constant time in the scalar and the point; the point's curve equation and the result check in `ecp_bridge.zig` (`:83-109`) | host: the boundary scalars 0, 1, n − 1, n, n + 1, 2^256 − 1, 2^256, negative and wide ones get upstream's verdict and error code in a multiplication and in both multiply-add entries, with the software result when accepted and the output unchanged when rejected (`test/ecp_routes.c`, `microzig_test_ecp_scalar_bounds`); the boundary points (the generator's value, a peer point, wide limbs, X = 0 and a negative zero, an empty X, X = p, Y = p, X + p, X + 2^256, Y + 2^256, off the curve, Z = 0, 2, −1 and a Z with a limb past the width, negative X and Y) get `mbedtls_ecp_check_pubkey`'s verdict and error code in a `secret` multiplication and a `public` multiply-add term, one whole call of that mode with the software result when accepted, none and the output unchanged when rejected (`microzig_test_ecp_point_bounds`); a fake result off the curve returns `HW_ACCEL_FAILED` with the output unchanged; board: the KAT's `scalar_bounds` and `point_bounds` cases on 32-bit limbs |
| Secret whole multiplication uses the caller's RNG for projective randomization, drawn before the first bracket; an RNG error keeps its status | the common contract; Coron 1999; Mbed TLS `ecp.c:1679-1720` | `cc310_provider.zig` `run`, `cc310/p256.zig` `blind` | host: two calls with one scalar and point and different factors give the same result over different PKA operands; a failing RNG returns its status with no register write; four rejected draws return `MBEDTLS_ERR_ECP_RANDOM_FAILED` |
| No route decision reads a coordinate of the point, or the scalar of a `secret` request; a generator term is one whose point argument is the group's generator object | this design (Constant time; Whole multiplication for OpenThread, Routes) | the dispatcher in `ecp_provider.c`; `generator = false` in the descriptor | host: the route tests of the Test plan, the generator's value at another address among them |
| In the BLE and Thread image, P-256 work of a join runs only with no BLE connection open and advertising off, on the joiner's side and on the commissioner's | decision 7; this design (Whole multiplication for OpenThread, BLE admission) | `join_gate.zig`, the redirected image functions and `poll_ble` in `openthread_cli.zig` | host: the `join_gate.zig` tests, extended to the commissioner's state; board: the admission tests of the Test plan |
| A gate holder's redirect and its term in the resume predicate are compiled under one condition, `cli_join_gate`, for every holder | this design (BLE admission, One condition for every holder) | the module's renames in `modules/openthread/build.zig`, the exports and `poll_ble` in `openthread_cli.zig` | link: a rename without its image function; board: each holder's admission test requires the refusal, advertising off while the holder runs, and the resumption |
| The SRP client holds BLE admission while it has a host name, covering key generation and every signed update | Connected SRP reached Gate (Evidence); [OpenThread §5](openthread.md#5-one-hardware-crypto-provider), Timing | the redirected `srp client host name` function and the host-name term | host: `join_gate.zig`; board: the SRP admission procedure (Test plan) |
| A whole-multiplication mode is bound only under the build key of the run that measured it | this design (Whole multiplication for OpenThread, Binding, Qualification) | the record and the image binding in `examples/nordic/nrf5x/build.zig` | host: the binding function's tests (Test plan): with an entry under one key, an image under another key gets the empty binding |
| Public key validation before use | SEC 1 v2 §3.2.2; Bluetooth Core Vol 3 Part H §2.3.5.6.1 | BLE `start_dh` (`P256.fromSerializedAffineCoordinates`); Mbed TLS `ecp_check_pubkey`, and on the OpenThread dispatcher its constant-time counterpart `read_point` (`ecp_provider.c:105-159`) | host: off-curve and zero peer keys rejected on both backends |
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
- OpenThread: absent a CC310 binding in the one image descriptor, no adapter references
  `hal.cc310`, so the register driver remains unreferenced. `Node.Init` has no P-256/SHA fields.
  The common software implementation still serves Mbed TLS. Removing old fields and changing
  the SHA ABI can change Thread images; byte identity is required for non-Thread images,
  not asserted for migrated Thread images. Compare their flash/RAM explicitly.
- OpenThread whole multiplication: no byte identity is promised for a Thread image, with the
  record empty or not. The guarantee of an empty binding is about routes: the descriptor's
  `multiply` is null at comptime, `microzig_ecp_has_multiply` answers no for both modes
  (`ecp_bridge.zig:53-59`), nothing references the adapter's `run`, the `blind` bracket or the
  job's projective start, and every request takes the route it takes today (Routes, last
  column), which the host build with steps and no whole multiplication tests (Test plan). The
  bytes can still move, for three reasons that do not depend on the record. The dispatcher is
  compiled into every Thread image and asks for the mode at run time
  (`ecp_provider.c:245-246`, `:298-300`), so its new route code is in the image whether or not
  a mode is bound. `cc310_thread_ble` has admission redirects for the commissioner and SRP
  client regardless of the record.
  The KAT image binds both modes and gains the qualification. Their flash and RAM are compared
  with the `crypto-size` step (`build.zig:301`).
- Entropy: the HAL option `cc310_trng` (default `.off`). Off, nothing references
  `hal.cc310.trng`, `crypto.zig`'s draws call no `mix` (the call sits under a comptime check), the
  `call` bracket has no collection steps, and `modules/openthread` has no TRNG option at all: the
  application's `Owner.entropy` function decides.

`scripts/image_compare.sh BASE HEAD` checks the non-Thread part, as it did for the BLE work. It
builds each examples directory once, with default options at ReleaseSmall (`:103`), so the
opt-ins are off, and compares every `examples/nordic/nrf5x` image except the ones it sets
aside: the radio images in its table, `openthread_cli` among them (`:27`), are compared only
with `IMAGE_COMPARE_RADIO=1` (`:116-121`), and every `cc310_` bench image is
skipped (`:114-115`), `cc310_thread_ble`, the coexistence image and the KAT image included. The script
therefore neither proves nor contradicts anything about the Thread images of this design.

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
  `cc310_kat` results printed before the host opened the port were lost. The KAT image also
  sends every line to the port as it prints it, and prints a `BEGIN` line naming each case
  before the case runs (`openthread_cli.zig:377-381`, `selftest/cc310_kat.zig:1009-1013`), so the last line the host has names the
  case a reset or a hang interrupted. After the run, and again on each reopen, it replays the
  whole report after a `SELFTEST cc310_kat REPORT bytes=<n> crc32=<hex>` line, written in one
  piece (`openthread_cli.zig:130-142`), and the run counts as reported once that replay is
  delivered. A terminal open when the run ends gets that replay too, the one that answered the
  QSPI erase prompt included: that terminal is first sent the `Done` answer to `erase`, ahead of
  the run's lines (`:311-318`), and once the report exists, the image clears the terminal it
  recorded when it showed the prompt (`:324`). A host keeps the replay whose length and CRC-32 match: one
  that reopened the port during the run has only the tail of the live lines, then the replay.
  Input is read only from an open terminal: a line sent while DTR is clear, `uf2` and the answer
  to the QSPI erase prompt included, is not read then; it stays queued in the CDC driver and is
  read once a terminal sets DTR. The bench image `cc310_settings_foreign`
  (`cc310_settings_foreign.zig`) writes other data at the start of the Thread settings region
  when that region holds the settings tag or is blank, so that a run can show the prompt. A
  region that already holds other data shows the prompt anyway, and the image leaves it alone.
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
- Hardware against software. In the KAT image the software baseline calls explicitly named
  private software reference bridges, including its software SHA context, so HMAC-DRBG inside
  deterministic ECDSA is software too. The hardware run uses the image's immutable common
  provider. There is no production module-global bypass flag or runtime provider switch; the
  route setting of the whole-multiplication qualification below exists only in the KAT image,
  under the module's `crypto_reference` feature, and the adapter's counted state only under the
  image's comptime `kat` option. Both
  run on the same inputs, and the timed interval spans the same calls on both sides: input
  generation and the measurement loop stay outside it, and a step one side needs (decoding and
  validating a peer point, say) is inside it on both sides or on neither.
- Deployed work. A timed interval holds the work the deployed image does in it and no work the
  test adds: no counter, no cycle stamp, no health snapshot, no `ENABLE` read-back, no watchdog
  service, and no call or conversion the deployed dispatcher would not make. This binds every
  figure that is compared with another route's or another implementation's figure, on every
  side of the comparison: test work on one side moves the verdict. The KAT's counting wrappers
  read the cycle counter twice and `ENABLE` once per hook, and with the TRNG on take two health
  snapshots and update the harvest counters (`selftest/cc310_kat.zig:70-114`); a step-route
  multiplication calls a hook for every doubling and addition, so a step figure taken through
  the wrappers is longer than the deployed step route, and a whole route that is slower than
  the deployed steps could come out ahead. So the KAT makes every call it measures in two
  passes (`selftest/cc310_qualification.zig:207-323`, and for SHA-256 `selftest/cc310_kat.zig:607-648`):
  - a counted pass, never timed, with the adapter in its counted state (Whole multiplication
    for OpenThread, Adapter states): it gives the whole-multiplication and hook counts, the
    per-kind harvest counts, the `run` interval and the `ENABLE` check;
  - a timed pass, with the adapter in its deployed state: the test reads the cycle counter
    just before and just after the call and does nothing else in between.

  What is checked for a timed call itself is read before and after its interval, from state
  the deployed code keeps: its result, the provider's fault counts (`provider.zig:59-66`), and
  with the TRNG on the driver's harvest counters, as `hold_sample` reads them (`selftest/cc310_kat.zig:814-829`).
  The plan has two places where a compared interval is not the deployed one, and each is named
  with its direction, which is never in favour of what the figure qualifies: the route setting
  of the qualification, which adds the same load and test to both hardware routes and nothing
  to the software reference (Whole multiplication for OpenThread, Routes); and the software
  reference, which enters the private software copy directly and so leaves out the entry test
  an image with neither capability makes first (`ecp_provider.c:232-235`), which shortens the
  software figure.
  A figure that is only compared with a limit from below (a hold with the hold threshold, a unit or a
  `top_up` reading with the step threshold, a step constant with its reservation) may hold
  test work, because that can only lengthen it: a figure under the limit then holds for the
  deployed image, a figure over the limit stands as measured, and nothing is subtracted from
  either. Its row says what the test work is. The two classes of a t-test run the same code,
  so test work in both is no difference between them; the whole-call t-tests are still taken
  in the deployed state, because their verdict is about the deployed call.
- Route. Every timed P-256 figure names the route it measured (`steps`, `whole` or `software`)
  and prints, beside its sample count, the counts of its counted pass: the whole
  multiplications the adapter accepted and the point-hook calls of that one call, from counters
  the KAT's wrappers keep as they keep the hook counters (`selftest/cc310_kat.zig:70-205`).
  Each route has an expected count (Whole multiplication qualification, below); a figure whose
  counted pass differs fails the test and is not a timing result, so a software or step-path
  time is never reported as a whole-multiplication time. The timed pass takes the route of its
  counted pass because nothing a route depends on changes between them: the route is decided by
  the entry called, the image's constants, the route setting and one pointer comparison (Whole
  multiplication for OpenThread, Routes), and after that only by an adapter that refuses, which
  takes a clear flag, written by the test alone and checked by it before and after the timed
  call, or `error.Busy` from the first bracket, which the driver returns only to a bracket
  opened inside another (`core.zig:119`) and the KAT image has one foreground context and
  no BLE (`build.zig:281`). With the TRNG on, a timed call also tells the step route from the
  other two by itself, from the driver's harvest counters (Whole multiplication qualification,
  Configuration).
- Evidence where it is used. A figure that qualifies something (a mode for the record, a hold
  for BLE admission) is taken through the call the deployed image makes, on the driver, with
  the RNG and under the build options the deployed image has, over the work the deployed image
  does (Deployed work). Every count it rests on is read for one call or one main-loop pass,
  never for a window that holds several: in the KAT image for the counted pass of the same
  call on the same inputs, in the coexistence image for the pass itself. The rows below say
  how each measurement meets this.
- Pass. In the coexistence image a hold is one pass of the main loop. The service gap the loop
  takes at its top (`openthread_cli.zig:332-338`) spans exactly the pass that just ended: its
  BLE service, its `node.process` and its command handling (`:345-358`). The window's longest
  gap (`:335`) says how long the longest pass was, not what ran in it. So the coexistence
  image, and no other, keeps a record per pass: where it takes a pass's gap it reads and clears
  that pass's counters (Counters per interval), which are the calls of the image's entropy
  function (`:583-597`) and the P-256 calls its OpenThread adapter completed on the CC310,
  point hooks (`cc310_provider.zig:54-73`) and whole multiplications per mode. `stats` reports,
  for its window: the longest gap; the passes with P-256 calls, with their number, the longest
  gap among them and their hook and whole-multiplication totals; of those, the passes that also
  had an entropy call, with their number and the longest gap among them; and the entropy calls
  in passes with no P-256 call. A statement about a P-256 hold rests on a pass the record shows
  P-256 calls in, and a statement about a reseed inside such a hold on a pass that shows both.
  A request that ran in software completes no adapter call and shows as no P-256 pass, so it is
  never taken for a measured hardware hold.
  The record is test work inside every pass, and it cannot be moved out of one: the gaps are
  contiguous, each from one loop top to the next, so whatever the loop does belongs to some
  pass. It is a few counter increments where the adapter and the entropy function are called
  and one read-and-clear at the top; the only deployed work the image leaves out of a pass is
  the gate's test of `paused` (`openthread_cli.zig:429-430`), which is less. A pass of this image is therefore no
  shorter than the same pass of the gated image, and its holds are compared with a limit only
  (Deployed work).
- Outcome. Every bench run, and every read inside one, ends in exactly one of the outcomes
  below. A read is repeated only where the table says so, and a read that was over limit,
  reset or faulted is not made good by a repeat that passes. The KAT image and the
  coexistence image keep the reset cause. The value the board's fallback returns cannot carry
  it: on a watchdog or lockup reset the fallback clears RESETREAS and enters UF2 before it
  returns (`port/nordic/nrf5x/src/boards/adafruit_uf2.zig:57-62`). So the image
  snapshots RESETREAS before it arms the fallback and keeps the cause in the retained word
  beside the breadcrumb across the UF2 round trip, with a breadcrumb stage that says whether
  the previous run reached its summary. The thread and radio coexistence images acknowledge
  the summary only after the USB CDC IN endpoint finishes sending it (`tx_idle` in
  `openthread_cli.zig`, `cdc_console.zig` and `selftest/coex.zig`). The image's console board and its panic
  sender check the configuration generation and the KAT's terminal generation at delivery.
  A replacement endpoint's idle state cannot acknowledge bytes queued on a previous session.
  A KAT boot waiting for the
  terminal preserves reset causes with a waiting breadcrumb. It marks the run started
  immediately before entering the KAT. The snapshot and fallback follow the pattern
  in `selftest/coex.zig`. The KAT image does this
  (`openthread_cli.zig:255-276`, `:321`) and the KAT prints the cause at its start and in its summary. In the coexistence
  image `stats` prints it beside the connection epoch, the delivered reply number since
  boot, the timing window number and the provider's fault counts (`provider.zig:59-66`) and the TRNG failure latch when enabled.
  A gap in the window numbers makes the read inconclusive even if the delivered reply
  numbers are consecutive. An undelivered report can close a timing window without
  advancing the delivered reply count.

  | Outcome | What makes it | What it is worth | What the implementer does |
  | --- | --- | --- | --- |
  | Pass | every figure of the read has samples, is attributed as its row requires and is inside its limit; no fault count moved; and, beside BLE, the connection epoch is the same in the first and the last `stats` of the read, with no reset between them | the row's claim, for the build measured | records it in Evidence with the build |
  | Over limit | an attributed figure at or past its limit (for a hold, a reading at or past the hold threshold of 200 ms − q, Timing budget, Hold reading), whatever else the read shows, a lost link included: the figure is read over USB and does not need the link | the row's over-limit consequence. It stands even if a repeat passes | what the row names (the gate stays, or the gate is built, or the mode does not qualify); where a row names none, the change does not ship and the figures go to David |
  | Link lost | every attributed figure inside its limit, and the epoch changed or the connection is gone at the last `stats`, with no reset | not a pass and not an over-limit result: the work under test may have cost the link in a way the gap does not show, or the link may have dropped for a reason of the bench | repeats the read, and after each repeat runs a control read: the same central, placement and window length with the work under test left out. A control that also loses the link is a bench fault: the placement is fixed and the row starts again. Three reads in a row that lose the link while their controls keep it end the row: what it would have qualified stays unqualified and unsupported, nothing is built on it, and the records go to David |
  | Reset | the reset reason or the reply count shows a restart inside the read (watchdog, fatal error, panic) | a failed run. No figure of it is a result, those printed before the reset included | finds the cause from the reset reason and the panic text, fixes it, and runs the row again from its start |
  | Fault | a provider fault count moved, a call returned `HW_ACCEL_FAILED`, or the TRNG latch set, outside the tests that force one | a failed run, as a reset is | the same |
  | Inconclusive | the read cannot be attributed: no figure has samples, the record shows no pass of the required kind or more than one, the reseed fell in another pass, the join or update did not complete, or the host lost the serial port | no figure | repeats the read. Three in a row mean the procedure or a premise of this document is wrong: the implementer stops, finds which, and corrects the test or the document before the row continues |

  Three is this design's choice, as the pairing gate replaces a void repetition at most three
  times (`nrf-ble.md`, Timing budget, Gate repetitions); that gate keeps its own rule. A
  self-test image with no host procedure (the KAT, `cc310_timing`, the TRNG images) has the
  same outcomes with no link: a check that fails is over limit or a fault by what it printed
  (Failure detail), a run that restarts before its summary is a reset, and a figure with no
  samples fails the run (Interval). The `_ble` TRNG image has a link and decides link loss
  itself (`selftest/cc310_trng.zig:60`); its row says what follows. A host test, a known
  answer and a gate check measure nothing: each holds or fails, and a failure is a defect to
  fix before the change ships.
- Yield. Harvest yield is measured during the workload as its consumers leave the buffer: only the
  workload's own draws take bytes, and no test code drains the buffer between steps. Per bracket
  kind it reports brackets run, collections started, harvested, not ready, and skipped because the
  buffer was full.

The tests:

- Host: the emulator-based tests named in Spec rules and Constant time; the Barrett-tag check;
  the common provider glue tests (special cases, aliasing, absent capability, pre-accept Busy,
  accepted fault with zero retries, zero point in `normalize_jac_many` with earlier entries
  unchanged) against a private hardware-free Mbed TLS path in the same build. Include full SHA
  init/update/clone/finish/free, sticky error and clone of a failed context, and CC310+whole fake
  capabilities in one image to prove there are no duplicate symbols or hook-family exclusions.
- Host, whole-multiplication routes, with a fake provider that counts whole and step calls as
  `modules/openthread/test/crypto.c:18-19` does: with `generator` false and both modes bound, a
  multiplication by the group's generator object makes no whole call, a peer-point
  multiplication makes one `secret` call and no step call, a multiplication by a copy of the
  generator at another address makes one `secret` call (the route does not follow the point's
  value), a verification makes one `public` call and no step call and equals the software
  reference, a verification whose key is a copy of the generator makes one, and the default
  multiply-add entry makes one `secret` call per taken term above one and no step call, none
  for terms of 0 or ±1, and returns `MBEDTLS_ERR_ECP_RANDOM_FAILED` with no other route when the
  image RNG fails; with `generator` left at its default the verification still
  makes two whole calls (`crypto.c:67-71`). A complete EC-JPAKE exchange between two contexts
  agrees on its secret with every multiplication by a point other than the generator object,
  and every multiply-add term above one by such a point, counted as a `secret` whole call, the
  key derivation's among them.
  `unavailable` from the one whole call of a verification takes the step path; an accepted
  fault returns `HW_ACCEL_FAILED` with no step and no software call.
- Host, qualification failures: `whole_qualification_rules.zig` checks that failed RNG
  draws propagate and that provider faults and nonzero call status preempt a sample retake.
  The KAT uses the same DRBG as OpenThread, but its `stack_rng` propagates failure because
  the pinned `MbedTls::CryptoSecurePrng` ignores it (`mbedtls.cpp:198-203`).
- Host, BLE admission (`examples/nordic/nrf5x/src/join_gate.zig`, beside its tests of the
  joiner): a commissioner start is refused with a connection open and while a join holds the
  gate, and a join while the commissioner holds it; advertising resumes only with the joiner
  idle, the commissioner disabled and no connection, for a commissioner in the petition and
  active states and after it returns to disabled by itself. The resume tests also require
  a null SRP host name. Setting a host name is refused with a connection open, with a connection that wins
  the race against the advertising stop, and while a join or the commissioner holds the gate;
  with a name set, a join start and a commissioner start are refused, a second set passes
  through without a second `begin`, and advertising stays off whatever the client's own state
  is; advertising resumes once the name is null, after a clear, a completed removal and immediate removal of a never-registered host; a set that
  the stack rejects after the gate was taken releases it on the next poll.
- Host, the binding function. The function that computes an image's whole-multiplication
  binding from the record and the image's build key is in a file `build.zig` imports and the
  `test` step runs (`build.zig:4`, `:92-104`, as it runs `join_gate.zig` at `build.zig:85-90`): with the record empty
  every image but the KAT image gets the empty binding; an entry binds its modes only under its
  own optimize mode and TRNG mode, and a build under any other key gets the empty binding; the
  KAT image gets both modes at the test cost under every key; an image without `point_steps`
  gets the empty binding whatever the record holds.
- Host, the build with steps and no whole multiplication, the configuration of a `point_steps`
  image whose binding is empty (`modules/openthread/build.zig:152`): a multiplication whose RNG
  callback fails returns the callback's status, `MBEDTLS_ERR_MPI_NOT_ACCEPTABLE` included, never
  `MBEDTLS_ERR_ECP_RANDOM_FAILED` in its place, and leaves the output unchanged when the output
  is also the input point; a multiply-add that fails after its first step leaves the output
  unchanged, through both entries. The same assertions run in the build with both capabilities
  (`modules/openthread/build.zig:103`).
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
  compression, complete streaming SHA with clone/interleaved contexts, HMAC and HKDF, ECDH,
  point multiplication, muladd, and ECDSA signing and verification; this decides decision 3 and
  fills the timing rows above. An injected accepted HASH/PKA fault must reach Mbed TLS as
  `HW_ACCEL_FAILED` with no software retry; invalid input and RNG failure retain their own
  errors. Off-curve and zero inputs are rejected on both paths. The KAT image also counts the point hooks inside one `ecp_mul` and
  one `ecp_muladd` (the OT multiplication hold row), in counted passes. Every cycle count of
  this test is a timed pass in the adapter's deployed state (Deployed work), SHA-256 through
  the fourth adapter included (`cc310_provider.zig:76-80`), with its hook counts from a counted
  pass on the same inputs; the P-256 figures are the route figures of the qualification below.
  The `comparing` path, whose wrappers send the hooks to `NoHarvest`
  (`selftest/cc310_kat.zig:6-7`, `:136-165`), is left to the byte comparisons, which are not
  timed. Outcomes: a byte mismatch or a count that differs fails the run; a hardware figure
  slower than software is a result that decides decision 3 for that operation, not a failure;
  a reset or a fault is a failed run (Outcome).
- Whole multiplication qualification, in the KAT image. A mode is measured before the record
  holds it, so the measurement cannot depend on the record: the KAT image binds both modes in
  every build (Whole multiplication for OpenThread, Binding), whatever its options, and one run
  measures the three routes. The image has no option for this: every run makes the same checks
  with the same samples, and the verdicts of any run may fill a record entry. The run prints
  its pairs per class and its build key (optimize mode and TRNG mode) before its first
  verdict. The step route is an explicit control, not whatever the record gives, and it is the
  step route of an image with no mode bound: the route setting, `whole` or `steps`, which only
  the test writes, between calls, is read by the bridge's mode query (Whole multiplication for
  OpenThread, Routes). At `steps` the query answers as it does with no mode bound, so the
  dispatcher takes the step path at once (`ecp_provider.c:245-259`, `:298`, `:341-346`): it
  does not enter `whole()` and reaches no adapter `run`, and the step
  adapters it calls are in their deployed state during a timed pass (Deployed work). What a
  timed step call holds beyond the deployed step call is the load and test of the setting in
  each query, once per `mbedtls_ecp_mul` and once per verification; a timed whole call holds
  the same. The software route is the reference bridges of the Hardware against software
  rule.
  - Configuration (Evidence where it is used). Every qualification call is the call a consumer
    makes, `mbedtls_ecp_mul` or `mbedtls_ecdsa_verify` on the image's provider
    (`selftest/cc310_qualification.zig:110-120`), made twice on the same inputs: a counted pass,
    then a timed pass around the whole call (Deployed work). In the timed pass the hardware
    routes run the adapter's deployed lines on the driver the production adapter binds,
    `cc310.p256` (`cc310_provider.zig:56`, `:63`, `:70`), in the build's own TRNG mode, and the
    KAT's wrappers are not entered. For the qualification this replaces the
    comparison path of the image's hardware-against-software rounds. Those set `comparing`,
    which sends every hook to `NoHarvest` (`selftest/cc310_kat.zig:6-7`, `:136-165`), a driver
    with the harvest compiled out (`trng.zig:259-260`); a step figure taken there in a
    `-Dcc310-trng=harvest` build would enter the record under a key whose step route it did
    not run. The qualification never sets `comparing`, in either pass.
    In a build whose TRNG mode is not `.off`, a step bracket of a harvesting kind starts a
    collection unless the buffer is full (`core.zig:164`, `trng.zig:367-372`), so the step
    route has two states and is timed in both: after the test drains the buffer as
    `hold_sample` does (`selftest/cc310_kat.zig:815-820`), where the call must show a
    harvest (`:824-827`), and with
    the buffer full, checked before the call, where it must show none harvested and at least
    one bracket skipped for a full buffer (`trng.zig:370`). A call in the drained state that
    shows no harvest is not a sample of that state and is taken again; a state that ends with
    no sample fails the run (Interval). The counted pass of a call is made
    in the harvest state of its timed pass, set up the same way, and the state is set up again
    between the two. All of this is read from the driver's own counters through `health()`
    before and after the timed interval, never inside it. The whole route is
    compared with each. Its own brackets are of no harvesting kind (Harvest), and a call
    whose row below expects no point hook, on the whole route or the software reference,
    counted or timed, fails the run if any harvest counter moved in it: in
    these builds that is the timed call's own evidence that no step bracket of a harvesting
    kind ran in it. In an `.off` build a timed call has no such evidence of its own, and its
    route rests on its counted pass (Route rule).
    The RNG of every qualification call, on all three routes, is the stack's CTR_DRBG through
    `otPlatCryptoRandomGet` (`crypto_platform_mbedtls.cpp:576-580`), which a handshake's
    multiplications draw from (`secure_transport.cpp:205`, `mbedtls.cpp:198-203`,
    `random.hpp:83`) and which is seeded when the node is initialized, before the KAT runs
    (`random.cpp:58`, from the instance `modules/openthread/src/root.zig:97-99` creates;
    `openthread_cli.zig:296-304`, `:322`). The KAT image counts the calls of its
    entropy function (`openthread_cli.zig:581-584`) and the test reads the count before and
    after each timed call. The increment runs only inside a reseed, so a timed call that is
    kept as a sample did not execute it. A call that a reseed fell in is not a sample: it is
    taken again, and the run prints how many there were. A call that reseeds again when it is
    taken again fails the run with both counts printed, since a freshly reseeded DRBG serves
    its whole reseed interval before the next one (Connected SRP, below).
    What a reseed adds to a hold is measured beside BLE (Connected SRP, below).
  - Timing. Each operation below runs on the same inputs on all three routes, the routes
    interleaved round by round, each round on new inputs
    (`selftest/cc310_qualification.zig:339-368`, `:480-489`), and prints one figure per route, and per harvest state
    of the step route, with the counts of its counted passes (Route rule).
  - Expected counts, in the counted pass of each measured call, the same in every build since
    the binding of the KAT image is fixed. A whole multiplication is counted by the wrapper of
    `run` when `run` gets past step 1, per mode:

    | Measured call | Setting `whole` | Setting `steps` | Software reference |
    | --- | --- | --- | --- |
    | `ecp_mul` on the generator; ECDSA signing | no whole multiplication, at least one point hook | same | none of either |
    | `ecp_mul` on a peer point; `ecdh_shared` | one `secret`, no `public`, no point hook | no whole multiplication, at least one point hook | none of either |
    | complete ECDSA verification (`mbedtls_ecdsa_verify`) | one `public`, no `secret`, no point hook | no whole multiplication, at least one point hook | none of either |
    | `ecp_muladd` through the default entry, d·G + d·P | one `secret` (the term by P), no `public`, no point hook | no whole multiplication, at least one point hook | none of either |

  - Whole-call t-tests, the `secret` check of Constant time, in the same run at setting `whole`:
    calls of `mbedtls_ecp_mul`, the entry a consumer calls (`ecp_provider.c:374-379`), with a
    peer point, in DWT cycles around the whole entry call, in timed passes (Deployed work).
    The timed interval therefore holds what the deployed call holds and nothing of the test's
    but the route setting's load and test: the dispatcher's validation of the term, its
    conversions, the adapter's `run` with its factor draws, the check of the result and the
    commit (`ecp_provider.c:239-272`, `:178-186`). This interval is the provider interval of
    Constant time: `mbedtls_ecp_mul` is the dispatcher's own entry, so the two counter reads
    are its edges, and it is read in the timed pass, which holds the deployed work only. It
    needs no pass of its own and no stamp inside the dispatcher: a stamp there is a call the
    deployed dispatcher does not make (Deployed work). The test does not call the descriptor's
    `run` itself: a statistic taken there would pass a call whose time still follows its inputs
    in the software around the adapter (Constant time).
    The samples are compared with Welch's t-test
    at the threshold of the opcode t-tests (`selftest/welch.zig:6`, `selftest/cc310_timing.zig:88`). Each class below
    is its own test against its own random class, as each fixed operand pair is in the opcode
    t-tests (`selftest/cc310_timing.zig:72-91`):

    | Class | Fixed side | Random side |
    | --- | --- | --- |
    | Scalar 1 | the scalar 1, one peer point | uniformly random scalars in [1, n − 1], the same point |
    | Scalar n − 1 | n − 1, the same point | as above |
    | Scalar of low weight | one set bit above bit 0, the same point | as above |
    | Scalar of high weight | every bit set but one, reduced below n, the same point | as above |
    | Point | one peer point | a fresh valid point per call: a random scalar times the generator, computed on the software reference outside the timed interval. Both sides take a fresh uniformly random scalar per call |

    Samples: 256 pairs per class in every run (David's decision, Open question 10), the two
    sides interleaved pair by pair; a class with fewer is a figure with no verdict and fails
    the run. That is a quarter of the opcode t-tests' pairs (`selftest/cc310_timing.zig:74`).
    At the largest secret `run` interval of the qualification's counted entry calls, the calls
    these t-tests make, 132 526 µs (Timing budget), the adapter
    work for five classes × 256 pairs × two sides is estimated at about 5.7 minutes
    per pass, or 11.3 minutes for the counted and timed passes together. This estimate
    excludes input preparation, surrounding library work and the other qualification
    cases. The same sample count lets any run supply qualification evidence. Inputs are
    prepared before the timed interval: every scalar and point, on both sides of a class, is imported from its
    fixed-length big-endian bytes, so the two sides have the same limb counts
    (`bignum.c:825-831`) and differ in value only, and the output point is initialized before
    the interval and freed after it. Every sampled call is made as a counted pass and a timed
    pass on the same scalar and point, the output point freed and initialized again between
    them, so the class's route does not rest on another input's: both passes must return success with the same result, and the counted pass must
    count one `secret` whole multiplication and no point hook. A pair with a wrong count or
    result fails the run; it is not dropped from the class. The counted passes double the
    number of adapter calls and stay outside the timed intervals. The point class
    is there because the point of a `secret` request may be secret (Constant time). The
    wrapper of `run` stamps the entry and the return of `run` in the counted passes, and each
    class takes the t statistic of that inner interval over its counted passes, as failure
    detail. Per class the run judges the provider t and prints the inner t beside it
    (Constant time, `selftest/whole_qualification_rules.zig:182-189`), one line per class:

    ```
    CC310 whole_ttest_provider <class> n=<pairs> t=<provider t> inner_t=<t> fixed_max_cycles=<c> random_max_cycles=<c> passes=<provider |t| < 4.5>
    ```

    `passes` is the class's verdict, and the `secret` qualify line's `t_under_threshold` is true
    when every class passes. The test runs the
    adapter the images bind, with the production wait bounds; the KAT image has no BLE, so no
    MPSL handler runs (`build.zig:281`), and the KAT runs before the main loop's first
    `node.process`, which `cli.step` runs (`openthread_cli.zig:306-325`, `:357`). The Welch accumulator is one file both self-tests
    import (`selftest/welch.zig`).
  - Watchdog. The image arms the fallback watchdog at 20 s before the KAT
    (`openthread_cli.zig:274`), the KAT ends before the main loop's first
    feed (`:306-325`, `:356`), and a watchdog that is running keeps its period
    (`port/nordic/nrf5x/src/boards/adafruit_uf2.zig:64-65`), so the qualification
    services it itself. The largest secret `run` interval of the qualification's counted entry
    calls is about 132.5 ms (Timing budget), and of every call the KAT counted about 140.6 ms
    (Evidence).
    At the entry calls' cost, since only entry calls make up the qualification's pairs, the opcode test's interval
    of 32 pairs (`selftest/cc310_timing.zig:85`) would represent about 17.0 s of adapter work with both passes and both sides, before
    input preparation and library overhead. The test feeds after every counted and every
    timed call, outside the timed interval, in the t-tests and in the route timing
    rounds on all three routes, and before each known-answer case. Each timed entry call runs
    between feeds. For comparison, KAT software verification took at least 34 137 365 cycles
    with TRNG off (Timing budget). A library call that multiplies many times
    with no return to the test in between (the Mbed TLS self-tests, a complete EC-JPAKE
    exchange) runs in the counted state and is covered by the feeds in the wrappers of `run`
    and `normalize_jac` (Adapter states): every hardware multiplication reaches one of them,
    the whole route through `run` and the step route, generator terms included, through the
    normalization that ends it. The software reference reaches neither, and its cases stay as
    short as they are today. A watchdog reset during the qualification is a reset in the sense
    of the Outcome rule: a failed run with no verdicts, never a result, and the reset reason
    the next run prints says that it was the watchdog (`watchdog=true`, `unfinished_run=true`).
    The implementer finds the call that outlasted the period from the last line the host
    received, which the live lines and `BEGIN` markers make the case that was running,
    corrects the feed or the case, and runs the image again.
  - Known answers and the Mbed TLS self-tests run once at each setting, in the counted state:
    none of them is timed. The hook counts and harvest yield of that workload are reported
    per setting. Yield is counted only on calls
    through the image's own driver (`selftest/cc310_kat.zig:85-90`), so each setting's yield
    is that of its own routes: at `whole`, of an image that binds both modes; at `steps`, of
    one that binds none. The timed calls of the qualification, before some of which the test
    drains the buffer, are not part of that workload (Yield rule).
  - Verdicts (Outcome rule). The run fails, and none of its figures fills a record entry, on a
    wrong result, a counted pass that differs from the table, a timed pass whose result
    differs from its counted pass's, a figure with no samples, a harvest counter that moved
    where the Configuration allows none, a call that reseeds twice, an adapter flag found in
    the wrong state around a timed call, or a moved fault count of a hook or a whole
    multiplication; each prints the call and what was observed (Failure detail). A run that
    resets is a failed run. In each case the implementer finds the cause and runs the image
    again from its start: a figure of a failed run is not kept and joined with a later run's.
    A run that completes prints, per
    mode, whether the mode qualifies (Whole multiplication for OpenThread, Qualification): the
    whole route's figure against the step route's in each harvest state and the software
    reference's, the largest `run` interval of the mode's counted entry calls, and for
    `secret` each class's statistics and verdict (above). The whole route is faster than a route it is compared with when its largest
    timed call is below that route's smallest (`selftest/whole_qualification_rules.zig:131-133`),
    so the verdict does not rest on a mean that one slow call could hide in. A mode that does not
    qualify (slower than a route it is compared with, or for `secret` a class whose provider t
    is at or over the threshold) is the over-limit outcome of this test: a result, not
    a failure of the run, so the run's checks are the same whether the record is empty, holds
    one mode or both. The mode stays out of the record, and a repeat that passes does not put
    it in: a provider t over the threshold in one complete run stands until its cause is
    found and changed, as any over-limit result does. An inner t over the threshold is not
    an over-limit result.
    When a run reports that a mode the record holds under that build key does not qualify, the
    change it was run for corrects or removes the entry (Whole multiplication for OpenThread,
    Qualification).
- `cc310_timing` (built with the 1 s test bound, Timing budget): the opcode t-tests and per-unit
  timing of Constant time, every `invert` unit of the `MODMUL` chain among them. Its measurement of
  the whole `MODEXP` `invert` unit (load z, `MODEXP` z^(p−2), read-back) decided the inversion
  method on the XIAO nRF52840 (Timing budget, Inversion method), and the test no longer runs it.
  It has no Mbed TLS and no image provider, so the whole-call t-test of the OpenThread
  multiplication is the KAT image's, above, and this image does not depend on the record. It
  passes when every opcode used on secret data stays under the threshold, every BLE unit kind
  stays under the BLE gate's step threshold of 1 ms − 32 µs, and every hook call stays under
  1 ms, except `normalize_jac`, which runs the whole chain and whose time goes into the OT
  multiplication hold. Its unit and hook figures are compared with a limit only (Deployed
  work): the driver is built with `timing_bench`, whose stamps and poll counts are inside the
  bracket (`core.zig:126-127`, `:147-148`, `:179`), so a figure is no shorter than the deployed
  unit's. The two classes of an opcode t-test run the same code. Outcomes: an opcode at or
  over the t threshold, or a unit or hook at or over its limit, is over limit: the change
  that caused it does not ship as it is, and the figures go to David unless the Timing budget
  row that owns the limit says what follows. A wrong output, `ENABLE` left set or a call error is a fault and a restart a
  reset: failed runs, run again after the cause is fixed (Outcome).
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
  and every unit kind's worst time stays inside the slice. The gate's figures are `hal.time`
  readings around the whole call with preemption included, compared with the slice only. Its
  outcomes are the gate's own (`nrf-ble.md`, Timing budget, Gate repetitions): a repetition
  that loses the link before any SMP traffic is void and replaced, within that row's limit; a
  unit over the slice or a pairing that fails fails the run.
- An OpenThread joiner with the common provider joins a commissioner (EC-JPAKE over DTLS), and
  SRP registers (ECDSA). Measure complete foreground calls including RNG/reseed, hashing,
  validation and cleanup, not just bracket times. A bench-only coexistence qualification run
  measures the whole join beside a 30 ms BLE central in one window, from the `stats` before the join start to
  the `stats` after the CLI's join result. Use 30 ms for the joiner and commissioner procedures
  and for Connected SRP. At 7.5 ms the nRF did not attach or join at all, consistent with
  reduced 802.15.4 delivery at that interval
  ([coexistence Second bench run](nrf-ble-ieee802154-coex.md#second-bench-run)). Every hold of the join is a pass of the main loop,
  so the window's longest gap bounds them all. What ran in the window is read from the record
  (Pass rule), not inferred from the join's success: the run counts only if the record shows
  passes with P-256 calls whose totals are those of the image's binding, `secret` whole
  multiplications when the binding holds `secret` and none when it does not, and point hooks
  for the generator terms either way. The run covers a reseed only if one of those passes also
  had an entropy call: the DRBG is primed before the join (Connected SRP, below), and a run
  whose reseed fell in a pass with no P-256 call is repeated. The run permits production
  concurrent joining only if every hold reads below the hold threshold (200 ms − q, Timing budget) in a run with such a pass, and only in
  the build that was measured (optimize mode, TRNG mode,
  SHA-256 selection and the binding). The window's passes hold the per-pass record and leave
  out only the gate's test (Pass rule), so a gap of this image is no shorter than the gated
  image's. Outcomes (Outcome rule): a pass is every gap of the window below the hold threshold, the
  record as above with a reseed pass, a completed join, and the same connection epoch and no
  reset from the first `stats` to the last. Over limit is any gap of the window at or past the hold
  threshold, whether or not the link or the join survived; it needs no attribution, since the
  claim is about every hold of the window, and one such run settles it for that build. Link
  lost with every gap below the hold threshold is not a pass: the run is repeated with control windows as
  the Outcome rule says, and if it ends that row the build is not qualified. A join that
  fails or times out, a record without the binding's totals or without a reseed pass, or a
  lost serial port is inconclusive. A reset or a moved fault count is a failed run. Until a
  pass, and on every other outcome, decision 7 gates
  the join: an open BLE connection defers it before OpenThread is entered, and new BLE
  connections are prevented until the joining interval ends. So the implementer builds the
  gate first and lifts nothing without a pass in Evidence. Test both refusal and deferred
  completion, including failure/cancel exits restoring BLE admission. Advertising resumes after
  every disconnection and after a gated join, however the host learns of the disconnection.
- The commissioner's side of the same gate, in `cc310_thread_ble` (Whole multiplication for
  OpenThread, BLE admission): `commissioner start` with a BLE connection open is refused with
  the commissioner left disabled; started with no connection, the image stops advertising, a
  central that tries to connect finds nothing to connect to, and a joiner completes its join
  through this commissioner; advertising resumes after `commissioner stop`, after a start that
  fails (the node not attached), and after the commissioner stops by itself; a join start while
  the commissioner is enabled is refused. In the bench-only coexistence image, which has no
  gate, measure the commissioner's side of a join beside a connection as the joiner's side is
  measured (above): one window on this node around a join made through it, the window's
  longest service gap, and the same conditions on this node's own record. Its outcomes are
  those of the joiner's run, read on this node: the gate on the commissioner stays until a
  pass is in Evidence for the build, and on every other outcome (David's decision, Open
  question 8). In `cc310_thread_ble` each gate check above either holds or fails; a check
  that fails is a defect of the gate and is fixed before the image ships, and a central that
  connects while advertising should be off is such a failure, not a lost read.
- Connected SRP, the measurement that decides whether the SRP gate is built (BLE admission, the
  SRP client), in the bench-only coexistence image, which has no redirect, on a network with an
  SRP server and with a 30 ms BLE central connected throughout. Each update below is measured in a
  window of its own: reset the window with `stats`, let the client send the one update, and
  read `stats` again. The figure is the gap of the pass that built and signed the update, taken
  from the record (Pass rule), not the window's longest gap, which may be another pass's:
  - a first registration with no key stored, which generates the key and signs;
  - a registration with the key already stored;
  - a refresh, sent when the lease comes up for renewal;
  - a retry: with the server made unreachable, the update times out and the client sends it
    again from its timer (`srp_client.cpp:2312-2320`, then `:2307-2309`), signing again;
  - a removal;
  - a pass in which the CTR_DRBG reseeds, forced on a first registration with no key stored,
    the pass that already generates and signs. Key generation and signing draw from the
    stack's one CTR_DRBG (`crypto_platform_mbedtls.cpp:594`, `:696` and `:576-580`, by way of
    `MbedTls::CryptoSecurePrng`, `mbedtls.cpp:198-203`, and `random.hpp:83`), which reseeds
    inside a draw once it has served its reseed interval of
    requests (Mbed TLS `ctr_drbg.c:632-637`; the default interval, `ctr_drbg.h:126-127`, which
    the module's configuration does not set). A reseed calls the image's entropy function
    (`crypto_platform_mbedtls.cpp:565`, `:541`, `modules/openthread/src/platform.zig:6-10`,
    `openthread_cli.zig:300`, `:583-597`), so the pass then also holds for that function, with
    whatever `-Dcc310-trng` adds to it. A seeded DRBG would otherwise reseed only after
    thousands of draws, and a bench run would never see it. The coexistence image gets a
    bench-only command, `prime-reseed`, that draws single bytes through
    `otPlatCryptoRandomGet`, at most 16 draws per main-loop pass. The bench redirect in
    `modules/openthread/build.zig` routes every stack draw through `bench_random_get`
    in `openthread_cli.zig`. It counts successful draws from the latest observed reseed
    (`ctr_drbg.c:497`, `:689`), including Thread draws between priming batches and after
    the command replies. After `Reseed primed`, read `stats` and require `DRBG ready: true`
    for the baseline. The closing `stats` must also show a primed P-256 reseed pass.
    This records readiness at the start of the pass itself, since draws after the baseline
    can consume the primed reseed. Use the same two checks for the forced-reseed joiner
    and commissioner windows. Repeat the priming if either check is missing.

  A read counts only if its window holds exactly one pass with P-256 calls. That pass is the
  update pass: on an attached node with no join and no commissioner running, the client is the
  only consumer that reaches the OpenThread adapter (BLE admission, the holder table), and one
  update does its key work and its signing in one pass. A window with no such pass, or with
  more than one, gives no figure, and the update is measured again. The update pass's own
  entropy-call count says which kind it is: the reseed pass counts only with a nonzero count in
  that pass, and each other pass only with zero. An entropy call elsewhere in the window does
  not make a reseed pass. When a draw in another pass took the primed reseed, the record shows
  the call in a pass with no P-256 call and the update pass with none, which is an ordinary
  first registration, and the reseed pass is primed and run again. So a build cannot qualify on
  an update and a reseed that were timed in separate passes. The window's
  longest gap is printed beside the update pass's; where it is another pass's and over the
  limit, it is a hold this measurement does not attribute to the client, and it goes to David
  with the record before the image claims anything.

  Each read ends in one outcome (Outcome rule), and the measurement in one of three results:

  | Read | What makes it | What follows |
  | --- | --- | --- |
  | Pass | one update pass of the right kind, its gap below the hold threshold (200 ms − q, Timing budget), the update completed (for the retry, sent again), and the same connection epoch with no reset from the `stats` before the update to the `stats` after it | the update kind is done for this build |
  | Over limit | one update pass of the right kind with a gap at or past the hold threshold. The link's state does not enter: the record is read over USB, and an update pass that held for that long and also dropped the link is the hold the gate exists for, not a void read | the SRP gate is built. The measurement is decided and the remaining kinds need not be read. A repeat that comes in under the limit does not undo it |
  | Link lost | one update pass of the right kind, its gap below the hold threshold, and the epoch changed or the connection gone at the second `stats`, with no reset | not a pass, and not the measured pass at or past the hold threshold the gate is built on. The read is repeated, each repeat followed by a control window of the same length, on the same central and placement, in which the client sends nothing. A control that also loses the link is a bench fault: the placement is fixed and the kind is read again |
  | Reset, fault | as the Outcome rule defines them | failed run: the cause is found and fixed, and every kind is read again from the first |
  | Inconclusive | no P-256 pass in the window or more than one, the wrong entropy count for the kind, an update that did not complete, or a lost serial port | no figure; the update is measured again, the reseed pass primed again |

  | Result of the measurement | When | What the implementer does |
  | --- | --- | --- |
  | No gate | every kind has a pass, no read was over limit, and no window showed another pass over the limit | this outcome would permit SRP beside BLE in the measured build |
  | Gate | any read was over limit | builds the SRP gate (BLE admission, the SRP client) and its tests |
  | Not decided | a kind lost the link in three reads in a row while its controls kept it, or was inconclusive three times in a row and the procedure could not be corrected, or a window showed a pass other than the update pass over the limit | the records, the controls and the build go to David for a decision |

  Record the outcome and build inputs (optimize mode, TRNG mode, SHA-256 selection) in
  Evidence. The runs recorded here reached Gate.
- The SRP client's side of the same gate, in
  `cc310_thread_ble` (Whole multiplication for
  OpenThread, BLE admission), on a network with an SRP server: `srp client host name` with a
  BLE connection open is refused and `srp client host name` then prints `(null)`; set with no
  connection, the image stops advertising before the client can send, a central that tries to
  connect finds nothing to connect to, and the host registers, with the key generated when
  none is stored. Registration from the CLI also exercises the second set from its persistent
  buffer. While a joiner or commissioner holds the gate, a first host-name set is refused
  and the name stays null. Advertising stays off across a refresh, across
  `srp client stop` and a start, and across a detach and attach; `joiner start` and
  `commissioner start` are refused while the name is set; advertising resumes after
  `srp client host clear` and after a completed `srp client host remove`. Confirm that
  advertising stays off while the removal is in flight. Also remove a never-registered
  host without requesting an unregistration from the server, and check that advertising
  resumes when the name clears immediately. Each check holds or
  fails, and a failed check is a defect of the gate, fixed before the image ships; a
  registration that does not complete for a reason of the network is inconclusive and read
  again (Outcome).
- TRNG sweep, `cc310_trng` (built with `.collect`, no radio stack): for each `ROSC_LEN` over a sweep
  of `SAMPLE_CNT`, the collection time T_col from the `NOISE_SOURCE = 1` write to the turn that
  reads `EHR_VALID_INT` with no error bit, over valid collections only; as separate counts, waits
  that ended without a ready bit (timeouts), hardware discards by bit, and start misses; the start
  read-back's turns; whether `WATCHDOG_INT` ever sets with `RNG_WATCHDOG_VAL` at 0; and the
  software health-test outcomes. The sweep's waits run under the same Timing model, so a timeout is
  never counted as a discard or a start miss. The discard rate sets `trng_max_discards`, and the
  slowest valid T_col sets `trng_wait_bound`. Raw collections (no health test, no XOR) are written
  over USB serial as `RAW <index> <48 hex digits>`. Save each complete, valid record in
  index order and send `ack <index>` followed by a newline. The image replays the pending
  record on reopen and while waiting for acknowledgment. Deduplicate by index and acknowledge
  replays of saved records. Success requires 5,209 acknowledgments, covering 1,000,128 bits.
  Run the capture through NIST's SP 800-90B entropy assessment tool (non-IID track). The
  test passes if its min-entropy estimate is at least the H the cutoffs assume. The sweep's
  intervals are taken in a `trng_bench` build, whose stamps are inside them, and each sets a
  bound from above (`trng_wait_bound`, the step costs), so the test work makes the bound
  longer, never too short (Deployed work). Outcomes: an estimate below H is the over-limit
  result, and the parameters are not used: another `ROSC_LEN` and `SAMPLE_CNT` of the sweep
  are captured and assessed, and if none reaches H the TRNG modes stay unsupported and the
  figures go to David. A capture that ends short of its acknowledgments, or whose board
  restarts, is inconclusive and is taken again whole.
- TRNG calibration, same image, chosen parameters, no radio stack: the constants C_start, C_turn,
  C_harvest, C_off, C_exit and C_mix of Timing model, and the opening path and the power-up span
  C_up is set from, each
  over its named interval, in `CYCCNT` cycles from the deciding `hal.time` read (rules above), from
  `xor_fill` calls whose deadline is long enough for every bracket to reach a ready read-out. It
  fails if any constant has no sample or exceeds the value `trng.step_costs` holds, and prints the
  values to put there; the comptime assert then checks `top_up_budget` ≥ q + m + C_up + C_start + R
  in every build. It then reports W_top and whether T_col ≤ W_top − C_turn, the startup test's
  time, and the throughput of `xor_fill` (bytes per second, with and without the startup test).
  Every constant is a reservation the deployed driver must not exceed, and the image's bench
  stamps are inside the intervals, so a constant is no shorter than the deployed step; the
  throughput, taken in the same build, is for the same reason a lower bound on the deployed
  one, and is recorded as that (Deployed work). Outcomes: a constant over the held value is
  over limit, and the implementer puts the printed values into `trng.step_costs` and runs
  the calibration again, until a run passes on the values the tree holds; if the comptime
  assert then rejects the default `top_up_budget`, `.collect` is not offered with that budget
  and the figures go to David. A constant with no sample is inconclusive: the deadline or the
  workload of the calibration is corrected and it runs again. A latch, a call error or a
  reset is a failed run (Outcome).
- TRNG beside BLE, image `_ble`: a central connected to `CC310 TRNG` sends nonempty writes
  to FFF1 at least once per second throughout the pass. The image counts the writes and
  measures gaps including the start and end of the timed window, then drains pending events
  and checks that the same connection survived the final call. MPSL activity is counted over
  the same window. Every `top_up` call's `hal.time` reading, P included, is at most
  1 ms − 32 µs: with the default `top_up_budget` this tests the preemption allowance A_P (Timing
  budget, `top_up` call), and a reading over it fails the run, printing the reading, the call's
  path (harvest, not ready, discard) and its result. When the calibration says
  T_col ≤ W_top − C_turn, the pass also fails unless some `top_up` returned a harvest, since then
  the long path was not exercised. It reports the share of `top_up` calls that harvested. `ENABLE` reads 0 after
  every `top_up` and `xor_fill`, and `health()` shows no latch over the run. The readings
  are compared with a limit only: the reads of `hal.time` are around each call, and bench
  work inside a call can only lengthen its reading (Deployed work). Outcomes (Outcome rule): a reading over the limit is over limit whether or not the link
  survived, and `.collect` beside BLE does not ship with that `top_up_budget`; the figures go
  to David. A link lost with every reading inside the limit (`selftest/cc310_trng.zig:60`) is
  link lost: the run is repeated, each repeat followed by a control run of the same image
  with its `top_up` calls left out, and three losses in a row with surviving controls leave
  `.collect` beside BLE unsupported and go to David. A run with too few writes from the
  central, or with no harvest where the calibration requires one, is inconclusive and
  repeated. `ENABLE` left set, a latch or a reset is a failed run.
- Harvest cost and yield under `.harvest`, in two runs. The selection run builds with every
  candidate kind and reports, per kind, C_kind with and without the harvest and the harvest's three
  parts with their sample counts (Timing budget, Harvest cost); it fails on no missing figure, and
  a kind with no ready read-out is excluded from the set. The final set's run is held to the
  Interval rule for C_start and the ready read-out of every kind in the set, and fails when one
  has no sample; a kind's not-ready exit is reported with its count, which may be none, as the
  Harvest cost row explains; `selftest_p256`, the BLE gate and the
  OpenThread KAT report yield per kind (rules above), the KAT per route setting (Whole
  multiplication qualification). The results choose the harvesting set and fill
  the TRNG rows of Timing budget, and Evidence records them, as David asked. A kind's harvest
  cost is the difference of two figures of one bench build. Bench stamps both sides execute
  cancel, and those only the harvest path executes raise the cost, so it is no smaller than
  the deployed one; it is used as a reservation and against the step threshold only
  (Deployed work).
  Yield is a count, read outside any timed interval. Outcomes: a kind whose figure with the
  harvest is at or over its threshold leaves the set, which is the result for that kind; a
  set left empty means `.harvest` collects nothing, and that goes to David before the mode
  is offered. A missing figure in the final set's run is inconclusive and the run is
  repeated; a wrong output, a latch or a reset is a failed run (Outcome).
- TRNG failure handling on the board, two images, since one image has one `cc310_trng` value: each
  forces a repetition-count failure (cutoff set to 2 through a test-only `Driver` parameter) and
  checks that the latch sets and the harvest buffer is zero. The `.harvest` image then checks that
  its consumers get the RNG peripheral's bytes unchanged; the `.collect` image, that `xor_fill`
  and `top_up` return `TrngFailed`. The `.harvest` image's workload is the `normalize_jac`
  point hook called on the HAL directly (`selftest/cc310_trng.zig:281-289`), a kind the
  production predicate selects (`trng.zig:259-265`). It goes through no OpenThread provider, so
  it needs no whole-multiplication mode and no new harvest kind, and it is the same check with
  an empty record and a full one. The
  consecutive-discard latch is tested on the host only (Spec rules): the board cannot make its
  hardware tests fail on demand. Nothing here is timed. Each check holds or fails; a failed
  check is a defect of the failure handling and is fixed before either mode ships, and a
  forced failure that does not set the latch fails the run, since nothing after it was
  tested.
- `cc310_timing` and the BLE gate rerun with `.harvest`: every unit kind under its threshold, and
  the opcode t-tests unchanged. The timing image checks the outputs of both timed jobs and
  the bracket sampling workload against software references outside the measured intervals.
  Outcomes are those of each image's own row above; a unit kind over its threshold with
  `.harvest` leaves the harvesting set, as in the harvest cost row.

The XIAO example build installs `cc310_timing`, `cc310_fault`, `cc310_kat`, and
`cc310_trng` with the board prefix. Use `-Dcc310-p256=true` for the existing P-256
and BLE gates and `-Dcc310-trng=harvest` for their harvest runs. The TRNG images ending in `_raw` and `_fail_harvest` run their fixed test
configurations. After the no-radio calibration supplies the step costs, build
with `-Dcc310-trng=collect` to include the production-cost `_ble` and
`_fail_collect` images. A filter that selects only these images fails the install step
without collect mode so a successful build never implies that one of them was emitted.
The calibration image is available before those costs are known.

To repeat the harvest selection, build `cc310_timing` with
`-Dcc310-trng=harvest -Dcc310-harvest-selection=true`. To sweep inversion splits, build
`cc310_timing` and `selftest_p256` with `-Dcc310-invert-selection=true -Dcc310-p256=true`.
The sweep tries balanced counts in ascending order through the SMP provider and checks the
encoded result. It reports the least passing count in each image and the preceding failing
count's timing. The harvest and inversion selection flags require separate builds. Use
`-Dcc310-invert-units=N` to test a single comptime split in either selection image and to
run that split through the BLE gate before changing the production default.

`-Dexample=cc310_kat` builds the one image that measures both whole-multiplication modes on all
three routes. Every run is under the build key of the `-Doptimize` and `-Dcc310-trng` it was
built with. An entry for another key needs another build and run.

`cc310_thread_ble` exposes the Thread CLI over USB and advertises as
`CC310 Thread`. This image tests decision 7 by deferring a join while a BLE link is open
and holding advertising off until the joiner returns to IDLE after completion or cancel.
OpenThread enters JOINED when it queues the Entrust response, before its transmit callback
finishes the join. It also refuses `commissioner start` while a link is open and holds
advertising off until the commissioner is disabled. The first SRP host-name set also
requires a closed link and holds advertising off until the name is cleared.

Build `xiao_nrf52840_sense_cc310_thread_coex_qualification` with `-Doptimize=ReleaseSmall`
for the bench-only concurrent run. It advertises as `CC310 Coex Bench`, uses the same
crypto options as `cc310_thread_ble`. It routes joiner, commissioner and SRP commands directly
to OpenThread for runs beside a BLE link. It provides `prime-reseed` and the per-pass record
that `stats` reports (Test plan, Pass rule and Connected SRP). A result of
this image stands for the build it was built with. Connect a 30 ms BLE central, read `stats` to record the
connection epoch and reset the timing window, start a join with a commissioner, and wait
for the CLI's successful join result before reading `stats` again. A pass requires BLE to
remain connected at the same epoch, no reset between the two replies, the longest service gap
to read below the hold threshold (200 ms − q, Timing budget), and the record to show the join's P-256 passes; what every other outcome
is worth, a lost link under the limit and a reset among them, is in the Outcome rule and the
run's own row (Test plan). `stats` also prints the reset reason of the last boot, the replies
it has sent since boot and the provider's fault counts. The gap
includes Thread processing, the per-pass record and the USB command handler. The stats reply is sent after the
interval containing its request closes.

The migrated KAT image uses explicitly named test bridges to the common software SHA context
and private ECP software namespace for its reference calls. The `MBEDTLS_SHA256_SMALLER`
compression benchmark measures the cost of a single block. The streaming benchmark pairs
single-block and multi-block messages, HMAC and HKDF against the software context.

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
| Mbed TLS ALT and PSA driver wrappers | Apache-2.0 | the hook points | full `SHA256_ALT`, `ECP_INTERNAL_ALT` capability selection; its a = −3 Jacobian doubling | the common image provider supersedes the old process-only hash hook; PSA wrappers need a PSA core |
| OpenThread PR #2628 (nRF52840 CryptoCell) | BSD-3 glue over a closed SDK library | AES, whole-module `ECP_ALT` and SHA-256 ALT | the choice of SHA-256 and ECP as the worthwhile targets (unverified) | the library it used is gone; whole-module `ECP_ALT` drops the software fallback |
| Adafruit_nRFCrypto | MIT wrapper over a hard-float blob | Arduino hash, HMAC, random, ECC | nothing | its one archive, `src/cortex-m4/fpv4-sp-d16-hard/libnrf_cc310_0.9.13-no-interrupts.a`, matches the port's float ABI, so the ABI does not decide it; it is a closed library call, which cannot split a multiplication into units that fit the BLE slice budget (route table) |
| `ble/p256_job.zig`, `ble/crypto.zig` | this tree | sliced P-256 under MPSL timing | the algorithm, the select, the complete formulas, the draw, the slice budget, the constant-time test's shape, the provider interface | the field arithmetic moves to the PKA; units are whole point operations |
| `hal/rng.zig`, `ble/entropy.zig` | this tree | the entropy owner | kept as the source of record in every mode; RNG-peripheral ownership unchanged | the TRNG's bytes are XORed into what consumers take from it, under the opt-in |
| core `cpu.dwt_cycle_counter` (`core/src/cpus/cortex_m.zig`), `hal/usbd.zig` waits | this tree | enabling and reading `CYCCNT` without resetting it; bounded peripheral waits that still end, by loop turns, when the counter is unavailable | the counter API as is; the cycles-or-turns bound and its turn-length argument (`usbd.zig:84-92`, `:283-285`) | adds the one re-read after the bound, because a CC310 wait sits inside a call that MPSL or USB handlers may preempt for longer than the bound |

## Shared patterns

- [nrf-ble.md](nrf-ble.md): the single foreground context, the slice budget, the constant-time
  rule, MPSL's resources and latency limit.
- [openthread.md](openthread.md): `Owner` hooks and the hardware-crypto table.
- [interrupts.md](interrupts.md): vector tables and default handlers; this driver installs none.

## Evidence

- Inversion method: `cc310_timing` on the XIAO nRF52840 read the whole `MODEXP` `invert` unit over
  the BLE gate's step threshold, which selected the `MODMUL` chain (Timing budget, Inversion
  method).
- XIAO nRF52840 bench run 2 passed the TRNG calibration, KAT, forced-fault recovery,
  timing and sliced provider self-tests. The calibrated step costs and the harvesting kinds
  selected by `cc310_timing` are recorded in `trng.zig`. The peripheral BLE gate passed.
  The central BLE gate reached its void limit after connection establishment failures before
  pairing traffic. An interleaved comparison with the opt-out image is pending.

- OpenThread whole multiplication, XIAO nRF52840 Sense, ReleaseSmall `cc310_kat`, on the
  soft-float build that preceded the nRF52840's move to hard float, measured before the
  dispatcher's scalar and point checks were made constant time (Constant time). The
  qualification ran 5 classes × 256 pairs; these runs fill no record entry. Scalar 1 class, t
  of the whole entry call, which is the provider interval (Constant time), against inner t of
  the `run` interval: TRNG off 4.556 against −0.477, harvest 3.099 against −1.171, collect
  4.195 against 2.148. Inner |t| was at most 2.15 in every class of these runs. These figures
  were measured on upstream's `mbedtls_ecp_check_privkey` and `mbedtls_ecp_check_pubkey`.
- OpenThread whole multiplication after the scalar and point checks were made constant time,
  XIAO nRF52840 Sense, ReleaseSmall `cc310_kat` on the hard-float build, under each TRNG mode,
  5 classes × 256 pairs.
  Every run completed with no failed case and printed its build key, and in every run both
  modes qualify, which fills the record's entries for the three ReleaseSmall keys (Whole
  multiplication for OpenThread, Qualification). Their costs are the largest `run` intervals
  of the qualification's counted entry calls in Timing and size budget, which also says why
  the known-answer cases are not entries. Each figure below is the whole route's largest call against the
  smallest call of the other routes; with harvest and collect the step route was timed with
  the buffer drained and full, and the smaller of the two is given. With TRNG off, public
  ECDSA verify took 20 373 048 cycles on the whole route, 34 137 365 in software and
  34 440 817 on steps; secret peer multiplication took 8 551 528, 22 345 967 and 24 503 894.
  With harvest, public 19 617 108, 32 447 286 and 33 636 103; secret 8 391 481, 21 317 334
  and 23 983 134. With collect, public 20 319 166, 34 096 235 and 34 583 328; secret
  8 517 139, 22 365 042 and 24 623 869. Over every whole multiplication each run counted, its
  known-answer cases included, the longest `secret` call took 8 974 937, 8 828 347 and
  8 996 965 cycles with TRNG off, harvest and collect, and the longest `public` call 8 458 091,
  8 303 158 and 8 422 855.
- The same runs, the provider t of every class against its inner t. TRNG off: scalar 1
  −1.113 against 1.709, scalar n − 1 −0.439 against 0.901, low weight −0.227 against −2.972,
  high weight −0.262 against −0.185, point −0.087 against −0.159. Harvest: −0.716 against
  −0.001, −2.737 against 1.064, 0.913 against −0.049, −0.839 against 1.459, 1.255 against
  −0.395. Collect: −1.174 against 0.666, −1.004 against −2.934, −1.036 against −1.426, 0.531
  against 0.620, −0.536 against −1.524. Every class passes: the largest provider |t| is 2.737,
  and the largest inner |t| is 2.972.
- Join coexistence and Connected SRP on the current build: XIAO nRF52840 Sense, ReleaseSmall,
  TRNG off, on the hard-float build, `cc310_thread_coex_qualification` with the TRNG-off entry
  of the hard-float qualification run before the one above, so on the whole route, the central
  at 30 ms. The record's costs changed since; nothing admits or refuses work on a cost
  (Whole multiplication for OpenThread, BLE admission), so the route is the one an image
  with the record's entry takes. This image
  runs without a gate. Every `stats`
  printed `Provider faults: p256=0 sha256=0` and the build key `optimize=small trng=off
  hardware_sha=false secret_max_us=129944 public_max_us=129542`, and the link stayed in one
  connection epoch through every window.
  - Commissioner. The ESP32-C6 joiner's first attempt returned `Join failed [NotFound]` after
    5.3 s. In that window the nRF's record counted no P-256 pass, its commissioner printed no
    joiner start, and its longest gap was 1 068 µs. That the joiner's discovery got no answer
    is an inference, not measured; a failed join is inconclusive (Test plan). The second
    attempt joined, and the commissioner's longest gap was 1 505 036 µs: Over limit.
  - Joiner. The nRF joined an ESP32-H2 commissioner on the first attempt, with a longest gap
    of 2 239 746 µs: Over limit. Neither join window had a primed reseed pass; their gaps are
    past the threshold, so they are Over limit without attribution (Pass rule).
  - SRP. The first registration with no stored key and the DRBG primed for the reseed window
    took 317 688 µs, printed `Thread hold below 200 ms: false` and reached Over limit; its key
    generation and signing multiply the generator, which stays on the existing route.
  Decisions 7 and 8 and the SRP gate stay.
- Earlier measurements, on the soft-float build that preceded the nRF52840's move to hard
  float, with the same coexistence image and board. With the record empty, on the point-step route:
  the commissioner's longest gap was 1 926 727 µs at 30 ms BLE and the joiner's 2 857 421 µs
  at 100 ms BLE, both Over limit. Connected SRP reached Gate at 30 ms, the link in one
  connection epoch through every window: the first registration with a primed reseed took
  317 077 µs and its repeat after `factoryreset` 308 563 µs, both Over limit; removal took
  131 867 µs, registration with the stored key 131 623 µs, lease refresh 132 202 µs, and
  retry after making the server unreachable and reachable again 132 111 µs. The ESP32-C6 SRP
  server (ESP-IDF v6.1.1 `ot_cli`) listed the host after each registration and refresh, and
  reported `deleted: true` after removal. With the soft-float qualification's entries, on the
  whole route at 30 ms: commissioner 1 511 902 µs, joiner 2 250 549 µs, first SRP
  registration 318 512 µs, all Over limit. The whole route's holds moved by under 1% between
  the two builds.
- `cc310_thread_ble` on the hard-float build, with the entries of the same earlier
  qualification run, on the same board, under each TRNG mode:
  formed a network and commissioned an ESP32-C6 joiner, joined an ESP32-H2 commissioner's
  network and attached as a child. With TRNG off it also ran the SRP admission procedure:
  with a central connected, `srp client host name` returned `Error 5: Busy`; with the central
  held off, the host registered with no BLE connection opened during registration, and the
  central connected again after `srp client host clear`.

## Open questions

Decisions for David. Each records his answer (2026-12-14 unless it carries another date), or
stays open, or is marked a working assumption: a choice the design was written to while he had not been asked, which he
has not made and can change.

1. **Route.** David: yes. Recommended: the register-level Zig driver. Alternatives: compile TF-M's BSD C
   driver as a dependency (less new code, but blocking calls, no slicing, and the CPU-visible
   branches in Constant time), or link `nrf_cc310_platform` for TRNG and DRBG only (does not reach
   P-256).
2. **Mbed TLS hook for P-256.** David: yes. Recommended: `ECP_INTERNAL_ALT` (point hooks, software fallback
   kept). Alternative: whole-module `ECP_ALT` as in OpenThread PR #2628. The whole
   multiplication is added beside the point hooks through the common provider's dispatcher, not
   through another Mbed TLS ALT option: the hooks and the software fallback stay, and they serve
   every request the whole multiplication does not take (Whole multiplication for OpenThread).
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
5. **Hardware fault policy.** David: yes (2026-12-14): fail the operation (Mbed TLS
   `HW_ACCEL_FAILED`, SMP `CryptoFailed`) rather than fall back to software mid-operation.
   Under the unified interface the CC310 image explicitly selects `fail` for SHA-256 and P-256;
   it remains the common default. An accepted hardware fault is never retried in software.
   An absent capability, a term the provider does not take or Busy before acceptance can select software, as the old
   null-hook path did; this does not weaken the fault rule. Invalid input/RNG errors propagate
   distinctly. SHA faults remain sticky through finish; recovery/free ends the hardware borrow.
   This decision applies to CC310 images; ESP's explicit image policy is documented in
   [OpenThread §5](openthread.md#5-one-hardware-crypto-provider).
6. **nrfxlib v3.4.3.** David: yes. Its `crypto/` change is documentation only (binaries identical to v3.4.2);
   the rest is MPSL front-end-module libraries. This design links no nrfxlib crypto, so it does not
   need the bump. Recommended: move the port's pin in a separate port-maintenance PR.
7. **EC-JPAKE in the BLE and Thread image, if the hold stays over the limit.** David chose (a).
   If the coexistence bench measures a hold at or past the hold threshold (200 ms − q, Timing budget),
   the application starts a Thread join only
   when no BLE connection is open, and prevents new connections through the join. Apply the
   restriction while the complete join's foreground hold is unverified too. The measured
   joiner window on the hard-float build reached 2 239 746 µs on the whole route (Evidence),
   so decision 7 stays. The point hooks shorten a
   multiplication but do not yield foreground service; `ECP_INTERNAL_ALT` excludes
   `ECP_RESTARTABLE`. Concurrent joining requires a complete coexistence run that meets
   the foreground hold limit with the intended provider binding.
8. **Commissioner in the BLE and Thread image.** David (2026-12-23): "reuse join gate". The
   join gate covers the commissioner's whole enabled period (Whole multiplication for
   OpenThread, BLE admission). The measured commissioner window on the hard-float build
   reached 1 505 036 µs on the whole route (Evidence), so the gate stays.
   The answer to 7 names the join the application starts.
   The commissioner handles a join initiated by the joiner's frames while the commissioner
   is enabled. The alternatives were to build that image without the
   commissioner, or to keep BLE up and drop the connection when a joiner's session starts.
9. **SRP client beside a BLE connection.** David (2026-12-23): "per recommendation, measure
   first". Resolved by Connected SRP (Evidence). A first registration with a primed reseed
   exceeded the hold threshold on the hard-float build, and on the earlier soft-float build
   also on a repeat after `factoryreset`. The SRP client
   now holds the shared gate while its host name is set. This is a source decision, with no
   qualification record or separate build option for SRP admission.
10. **Samples of the whole-call constant-time test.** David (2026-12-23): "yeah, 256 is fine".
    256 pairs per class in every run of the KAT image, with no separate qualification run and
    no build option for one (Test plan).
11. **Which builds a measurement enables.** Working assumption, not David's answer: an entry
    of the qualification record stands for the build inputs it was measured under (optimize
    mode, TRNG mode), and a build with other inputs binds no whole multiplication. The
    alternative is to restrict the images to the measured modes at build time, which would
    refuse builds that work today. The SRP measurement of 9 has no such record: its result
    selected the gate in the source and identifies the measured build in Evidence.
12. **Bytes of the Thread images.** Working assumption, not David's answer: the byte-identity
    rule covers the images that do not bind the CC310 to OpenThread. For a Thread image the
    design promises routes, not bytes, and `cc310_thread_ble` changes on purpose with the
    commissioner and SRP gates (Same bytes).
    The alternative, identical bytes for every Thread image while the record is empty, would
    put the dispatcher's new routes and the gates behind build conditions, and would leave
    the gates out until a mode qualifies.
13. **Statistic of the `secret` qualification.** David (2026-12-24): "Recommendation accepted."
    The recommendation was to gate a `secret` class on the hardware call's own t-test, the
    inner t of the `run` interval, and on a check that the whole entry call varies no more
    than the software route on the same inputs. Refined after review, as a ruling that David
    has yet to confirm: the gating interval widens to all of this tree's code for the call, the
    provider interval, and the software comparison is replaced by the statement in Constant
    time of what runs outside that interval. The
    comparison compared magnitudes only, so a leak of opposite sign to a shift both routes
    share passed, and it charged the whole route with the software route's own
    scalar-dependent work. This is a tightening: a class passes on the provider t under 4.5,
    and the inner t is printed and does not decide. In this test the provider interval is the
    whole entry call, so the rule gates on the statistic the rule before the decision gated
    on, and the recorded scalar 1 class at 4.556 with the TRNG off, on the soft-float build,
    does not pass it (Evidence).
    A further ruling, also for David to confirm: the scalar 1 difference was traced to the
    dispatcher's own validation of the scalar, upstream's `mbedtls_ecp_check_privkey`, which is
    not constant time. That is a defect of this tree's code, so it is fixed (`read_scalar`,
    Constant time) instead of the rule being relaxed. The whole-call t-test, the provider t,
    gates as before. After the fix the whole-call t-test passed in every class under each of
    the three TRNG modes, on the hard-float build, with a largest provider |t| of 2.737
    (Evidence).
