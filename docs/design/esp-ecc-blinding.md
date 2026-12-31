# ESP32-C6/H2 ECC: blinded secret scalar multiplication (design)

Covers: modules/p256-ct/, modules/openthread/src/ecp_bridge.zig, modules/openthread/src/ecp_checks.zig, modules/openthread/test/g1_bridge.zig, modules/openthread/src/ecp_provider.c, port/espressif/esp/src/hal/ecc.zig, port/espressif/esp/patches/esp32_h2.zon, port/espressif/esp/patches/esp32_c6.zon, port/espressif/esp/src/hal/radio/ble/smp_hardware.zig, port/espressif/esp/src/hal/radio/ble/smp_p256.zig, port/espressif/esp/src/hal/radio/ble/controller_p256.zig, port/espressif/esp/src/hal/test_ecc.zig, examples/espressif/esp/src/ecc_multiply.zig, examples/espressif/esp/src/ecc_provider.zig, examples/espressif/esp/src/ecc_binding.zig, examples/espressif/esp/src/ecc_secret_record.zig, examples/espressif/esp/src/ecc_kat.zig, examples/espressif/esp/src/ecc_kat_rules.zig, examples/espressif/esp/src/ecc_feasibility.zig, examples/espressif/esp/src/ecc_feasibility_rules.zig, examples/espressif/esp/scripts/ecc_feasibility_power.py, examples/espressif/esp/scripts/check_engine_scrub.py

## Purpose

Run P-256 multiplications by a secret scalar on the ECC accelerator of the ESP32-C6 and ESP32-H2
without letting the accelerator's timing follow the scalar: each secret request becomes two
accelerator calls whose scalars are fresh random values independent of the secret. The consumers
are OpenThread's Mbed TLS (key generation, ECDSA signing, ECDH, every EC-JPAKE multiplication and
the secret muladd terms, [OpenThread §5](openthread.md#5-one-hardware-crypto-provider)) and the ESP
BLE SMP adapter (`key_pair`, `dh`). For OpenThread, which has a software path, a build binds the
blinded path for one chip, chip revision and optimize mode only after the gates and the on-board
qualification of that key pass; a key that does not pass binds no secret service, and the decision
goes to David with the measured numbers. The BLE SMP has no software path and gave the engine its
private key before this design: it runs on the blinded path on every build (BLE SMP adapter). The
Secret policy (amendment) lets an application select another path for both consumers and makes the
default `secure_only`, the engine's constant-time mode alone, on every chip and revision whose
Espressif documentation specifies that mode, and `blinded` on every other (Default). David decided
it on 2026-12-28, OpenThread's use of `secure_only` included (question 4). His answers to questions
3 and 3a change the binding rule above: under the policy, OpenThread runs on hardware whether or not
its triple has a record, logging which, and only a passing qualification is recorded, which is the
parent session's reading of his answer to 3a, not his words (Secret policy, Per consumer). The
policy is done (Secret policy), and the sections below say where it changes the blinded path.

The software around the engine is part of the claim: the scalar arithmetic, the range checks and
the curve checks of secret values run in one constant-time P-256 primitive whose object code has no
conditional branch, predicated instruction or data-indexed memory access in any optimize mode an
image binds, and whose entry points no caller can inline (Constant-time primitive). The same
primitive has replaced std's P-256 field arithmetic in the OpenThread bridge's curve checks, which
branched on secret points on RV32 (Pre-existing defect). The primitive and the two-call request
sequence are shared code, so a later provider supplies only an engine adapter (Shared code). The
EFR32MG24 Secure Engine of the XIAO MG24, the candidate ruling (b) names, binds no secret
multiplication today ([EFR32MG24 crypto](efr32mg24-crypto.md), Secret multiplications are not
bound), and its BLE SMP gives the engine the private key (Secret policy, Other providers).

It does not claim resistance to power, electromagnetic or fault-injection attacks; its claim is
CPU-observable timing and control flow, as the CC310 design's
([CC310 Constant time](nrf-cc310.md#constant-time)). It does not change public verification,
results, or the Mbed TLS software path, and it adds no new scalar-multiplication algorithm.

This is its own document rather than a section of `esp-openthread.md`: that document is already far
beyond the length the [index](README.md) asks of one subsystem, the blinded function belongs to the
HAL and serves BLE SMP as well, and the CC310 counterpart is a document of its own.

## Decisions

David's decisions, 2026-12-27, quoted: "1) as recommended. 2) test and give me real numbers. 3) yeah,
include it". What each one means here:

1. **Secret muladd and EC-JPAKE on blinded hardware (David).** OpenThread §5 is amended: secret
   muladd terms, which carry no caller RNG, are blinded with the image RNG (RNG contract), and every
   EC-JPAKE multiplication runs on the blinded path once its key qualifies. Alternatives recorded:
   leave secret muladd in Mbed TLS software (the previous contract), or bind only `mbedtls_ecp_mul`.
2. **H2 at revision 1.2 or later: open until measured (David: "test and give me real numbers").**
   The H2 qualification runs blinding with `SECURITY_MODE = 1` and blinding alone side by side,
   same classes, timings, t-tests and counter gate, and `secure_only` beside them (Qualification per
   value). The Secret policy has since decided the H2's default: `secure_only` from revision 1.2,
   where the TRM specifies the mode, and `blinded` below it (David, 2026-12-28, Default). Entries
   are per policy: each configuration's passing H2 run in the new pass order is recorded as its
   policy's entry (Record and lookup). A missing entry no longer keeps OpenThread in software
   (question 3), and a run that does not pass records nothing (the parent session's reading of
   question 3a), so a triple without a passing run has no record and runs on hardware (Values). Alternatives recorded: the security mode alone (ineligible under §5 as
   it stood, which required blinding; the §5 amendment, now decided, admits it), blinding alone,
   both.
3. **ESP BLE SMP on the blinded path in this stack (David).** `smp_hardware.zig` `key_pair` and
   `dh` call `multiply_blinded` with the SMP's own RNG and get their own qualification (Evidence).
   Alternative recorded: a separate issue after the Thread work. The Secret policy (amendment)
   routes the SMP through the HAL's `multiply_secret`, which runs the image's policy: the default,
   `secure_only` where the chip's documentation specifies the mode and `blinded` elsewhere, or the
   value the application selects (Secret policy, Default, Per consumer).

Two rulings from coordination with the XIAO MG24 (EFR32MG24) Thread work, which reuses this
design's shared code. They are not David's decisions; the case each one sends to David is named.

- **(a) Secret point.** `P` enters call A unmasked, with the random scalar `r`. That is accepted
  only on a key whose whole-call qualification passes the point class; a key that fails it does not
  qualify for secret points, with no silent fallback, and goes to David with the numbers
  (Secret point).
- **(b) Shared code.** `modules/p256-ct` holds the draw of `r` and its rejection rules,
  `k·r⁻¹ mod n`, the curve check, the stack scrub and the two-call driver generic over an engine;
  a provider supplies only its engine adapter. G1 and G2 run per target (Shared code).

## Code map

Each entry says whether it is done (it exists as described) or planned (a change still to make,
to a new file or to an existing one).

- `modules/p256-ct/`, the shared code (Shared code), done:
  - `src/ct.zig`, the constant-time core: `Field(modulus)` with 32-bit limbs, Montgomery
    multiplication, add, sub, `from_bytes` returning an in-range mask, `to_bytes`, zero and
    equality masks and `invert` by Fermat, all private. Its public entry points are
    `pub noinline` (Constant-time primitive), each taking big-endian 32-byte strings by pointer
    and returning a `u32` mask: `blind_prepare(k, r, s) -> mask`, which writes
    `s = k·r⁻¹ mod n` to `s` and returns the AND of the draw's masks, `scalar_check(k) -> mask`,
    `on_curve(x, y, z) -> mask` and `equal32(a, b) -> mask`.
  - `src/blinded.zig`: `Blinded(Engine)`, the request sequence of the Phases table over a
    two-call engine interface (`begin`, `multiply(k, point or keep)`, `read`, `end`), with the
    draw, its rejection rules and the stack scrub. It is hardware-free, so host tests see both
    calls' scalars; it branches only on combined verdicts and reaches the core only through its
    entry points.
  - `gate/` and `build.zig`: Gate G1 (`g1.py`, `analyze.py`, the positive controls) and
    `add_g1`, which adds G1 over a package's own callers to that package's tests (Evidence).

  Imported today by `modules/openthread` (the bridge's curve checks) and the ESP port (HAL and
  BLE SMP); prospective: the EFR32MG24 port. Always as its own module at ReleaseFast
  (Constant-time primitive). It is a module, not `drivers/`, because it is arithmetic with no
  device; ports already depend on modules (`riscv32-common`, `rtt`).
- `modules/openthread/src/ecp_checks.zig`, done: the bridge's curve checks on `p256-ct` in place
  of `std.crypto.ecc.P256.Fe` (Pre-existing defect): `valid_affine` for `microzig_ecp_on_curve`
  and the result check of `microzig_ecp_multiply`, `valid_jacobian` for the double and add step
  checks, and `valid_normalized` (`z = 1` and on the curve, one combined verdict) for the
  normalize step check. `ecp_bridge.zig` calls them and branches only on the finished verdict;
  `test/g1_bridge.zig` is Gate G1's root over them in `modules/openthread`'s tests.
- `modules/openthread/src/ecp_provider.c:dispatch_muladd`, done: a secret term is taken when the
  provider binds `secret`, takes the term and the term's scalar is above one (`above_one`, a mask
  over `check_term`'s magnitude bytes), with `microzig_image_rng` as its RNG (Generator, peer and
  muladd terms); public requests keep the both-above-one rule. `test/ecp_routes.c` replaces
  OpenThread's weak `otPlatCryptoRandomGet` with a stream it can make fail.
- `port/espressif/esp/src/hal/ecc.zig`, done: `calculate` split into `power_up`, a
  non-acquiring `run_mode3`, `zero_operands` and `power_down`, which `calculate` keeps calling under
  its own owner hold; `multiply_blinded(scalar, point, rng, out) BlindedError!void` running
  `p256_ct.Blinded` over the ESP engine adapter (`begin`: acquire and `power_up`; `multiply`:
  `run_mode3`; `read`; `end`: `zero_operands`, `power_down`, release) under one hold, then, on
  every return, a scrub of the stack below its frame (`scrub_engine_stack`, Ownership). `multiply`,
  `verify` and `multiply_constant_latency` keep their behaviour for public callers.
  `multiply_blinded_security_mode`, H2 only, is the same request with `SECURITY_MODE = 1` in both
  calls, refused with `UnsupportedRevision` before 1.2; only the H2 qualification image calls it
  (decision 2).
- `port/espressif/esp/patches/esp32_h2.zon`, done: `ECC_CPU` has `QX0`–`QZ7` (H2 TRM
  v1.2 §20.3.3 Table 20.3-1, offsets 0x160–0x1BF), so release can zero them.
- `port/espressif/esp/patches/esp32_c6.zon`, done: the same 24 words at the same offsets, which
  the C6 TRM v1.2 does not list (Table 20.3-1 ends at `PY`) but the C6 has (Evidence, F, Q-window
  wipe); release zeroes them as on the H2, and `q_residue_words` counts what a release left there.
- `port/espressif/esp/src/hal/radio/ble/smp_p256.zig`, done: the SMP's P-256 operations over
  a `random` the adapter supplies, `key_pair(private, public)` and `shared_x(private, peer, out)`,
  each through `multiply_blinded` with a constant-time debug-key comparison and result check (BLE
  SMP adapter). It imports only `hal.ecc` and `p256-ct`, so the HAL's register-model tests cover it.
- `port/espressif/esp/src/hal/radio/ble/smp_hardware.zig` (existing), done: `key_pair` and `dh`
  call `smp_p256` with `random` and take the private key by pointer; `controller_key` and
  `controller_dh` are `controller_p256.Hooks` over the same `random` and `can_use_keys`.
- `port/espressif/esp/src/hal/radio/ble/controller_p256.zig` (existing), done: the controller's
  P-256 hooks. `Hooks(random, available)` runs `smp_p256` at the little-endian ABI of IDF v6.1.1
  `bt.c` and checks the peer key with `hal.ecc.verify` before the derivation, as `Provider.start`
  does; an image installs it only with `hal.radio.ble_controller_p256`, and `Declined` otherwise
  (BLE SMP adapter). Besides the option it imports only `hal.ecc` and `smp_p256.zig`, so the
  register-model tests cover `Hooks`.
- `port/espressif/esp/src/hal/test_ecc.zig`, done: the root of the HAL's register-model tests,
  `ecc.zig`, `smp_p256.zig` and `controller_p256.zig` (a root at `src/hal` can import them all).
- `examples/espressif/esp/src/ecc_multiply.zig:Whole`, done: `run_blinded` beside `run`, the
  engine's blinded call with the request's RNG; `BlindedOutcome.rng_failed` carries the status; the
  tally counts the blinded path's outcomes, `rng_failed` among them. `UnsupportedRevision`, which
  only the security-mode variant returns, is `unavailable`.
- `examples/espressif/esp/src/ecc_provider.zig`, done: `run`, `deployed_run` and `kat_run` take
  the `provider.Rng`; the adapter's RNG context keeps the C status (RNG contract); `deployed_run`
  sends a `secret` request to `blinded_run` where the binding holds a secret cost and the image is
  not the KAT image (`serves_secret`). In an image whose `ecc_configs` is anything but `blinded`
  alone (the H2 qualification images only; any other image refuses the option at compile time) `config`
  sends `blinded_run` to `multiply_blinded_security_mode` for `blinded_secure` and to
  `multiply_secure_only` for `secure_only`; no other image has the setting.
- `examples/espressif/esp/src/ecc_binding.zig:Entry`, done: gains `secret_max_us`, refused at zero
  and under Debug. The Secret policy keys secret entries by policy, and an entry gives the cost and
  the record status the start log prints instead of gating the hardware path; only a passing run
  is recorded (the parent session's reading of question 3a) (Record and lookup); done.
- `examples/espressif/esp/src/ecc_feasibility.zig`, `ecc_feasibility_rules.zig`, done: the gates
  and the feasibility modes on the C6, and the `qualify` mode, the secret qualification of a key on
  the C6 and the H2, built as `openthread_ecc_qualify` (both chips) and
  `openthread_ecc_qualify_secure` and `openthread_ecc_qualify_secure_only` (H2, by `ecc_configs`)
  (Evidence, Qualification, per key). `ecc_kat.zig` keeps the public qualification and declines `secret` requests.

## Invariants

These hold for the blinded path. The Secret policy keeps each of them
under `blinded`, the default where the chip's documentation does not specify the security mode,
except the OpenThread record rule below, and lists, per value, the ones another value changes, the
default `secure_only` included (Secret policy, Invariants this amendment changes).

- The accelerator never receives the secret scalar `k`. It receives `r` and `s = k·r⁻¹ mod n`,
  with `r` drawn for this request and never reused, `r ∉ {0, 1, k}`.
- Every value derived from `k`, `r`, a secret point or a secret result is handled only by
  `p256-ct` (or written to the engine): no other code branches on it, compares it with an
  early-exit function, or indexes memory with it. Only combined verdicts (accept, reject) are
  branched on.
- The object code of `p256-ct`'s core has no conditional branch, no predicated instruction (Thumb
  `it`), no jump or call through a register other than a return, no compiler-rt or `mem*` call, no
  load or store whose address derives from data and no reference to code outside the core; and no
  caller's object code holds a copy of a core function's body: each entry point is called, not
  inlined. Both hold for each target and optimize mode an image binds (Gate G1). The driver
  (`blinded.zig`) branches only on combined verdicts. A Debug build binds no secret entry.
- Every RNG draw happens before the owner is acquired; no RNG callback runs while the accelerator
  is owned.
- An RNG failure fails the request: it is never `unavailable`, never retried in software, and the
  accelerator is never started with an unblinded or partly drawn scalar (RNG contract, Failure).
- One owner hold covers both calls. `error.Busy` can only arrive at acquisition, before any write.
  Acceptance is the first operand write after the owner is acquired.
- The intermediate point `Q = r·P` never leaves the engine: call B multiplies the `PX`, `PY`
  contents that call A left.
- Operand memory (`K`, `PX`, `PY`, `QX`, `QY`, `QZ`, on both chips) is zeroed while powered and
  clocked, before reset and power-down, on every path that wrote it (Release).
- An OpenThread secret request on a chip, revision or optimize mode without a qualified secret
  entry reaches the accelerator all the same, by David's answers to questions 3 and 3a (Secret
  policy): a missing entry, or one for another revision or eFuse state, does not keep the request
  off the accelerator, and only a passing run is recorded (the parent session's reading of 3a);
  the start log says that the (chip, revision, policy) has no record, and the cost is the no-entry cost, which the provider sets at start
  (Record and lookup; recommended `test_cost`, open for David, Cost without an entry). A target
  and optimize mode that fail Gate G1, and Debug, still bind no secret service (Per consumer).
- A BLE SMP request reaches the accelerator only through `multiply_blinded`, on every build: the
  private key never passes through `hal.ecc.multiply` (BLE SMP adapter). Under the Secret policy the
  SMP reaches it only through `multiply_secret`, which runs the image's policy
  (`multiply_secure_only` under the default where the chip's documentation specifies the mode,
  `multiply_blinded` elsewhere); the private key still never passes through `hal.ecc.multiply`.

## Design tables

### Scheme

**Choice: multiplicative scalar splitting.** For a request `k·P` with `1 ≤ k < n`:

1. Draw `r` uniformly in `[2, n − 1] \ {k}` (RNG contract).
2. Prepare: `s = k·r⁻¹ mod n` with `p256-ct`.
3. Call A: `Q = r·P` on the accelerator, mode 3 (verify, then multiply).
4. Call B: mode 3 again with `K = s` and `PX`, `PY` left as call A wrote them. `R = s·Q = k·P`.
5. Read `R`, zero operand memory, power down, release, wipe.

Why this one. The accelerator constrains the choice:

| Alternative | Why not |
| --- | --- |
| Additive scalar blinding `k + t·n` | The scalar memory is 32 bytes and the engine operates on 256-bit data (C6 TRM v1.2 §20.3.2.1 Table 20.3-1, §20.3.2.2; H2 TRM v1.2 §20.3.3 Table 20.3-1, §20.3.4). A longer scalar cannot be loaded. |
| Randomized projective coordinates of the input (Coron 1999; the CC310's secret mode, Mbed TLS `ecp_randomize_jac`, `ecp.c:1679-1720`) | Every multiplication mode takes an affine point; the Jacobian modes complete `Z = 1` in hardware (C6 TRM v1.2 §20.4.2.4; H2 TRM v1.2 §20.4.2.4). |
| Additive splitting `k = k₁ + k₂`, two calls on `P`, software addition | Both calls see `P`, which is secret in EC-JPAKE's last multiplication (`ecjpake.c:749-750`), and it needs a constant-time point addition and affine conversion in software. |
| H2 point addition or modular division (H2 TRM v1.2 §20.4.2 Table 20.4-2 modes 5, 11) | §20.4.3 promises constant latency only for modes 0, 3, 4 and 7; the C6 has neither mode. |
| H2 security mode alone | Not a scheme of the blinded path: absent on the C6 (`SECURITY_MODE` reserved, C6 TRM v1.2 §20.9 Register 20.5) and on H2 before 1.2 (ESP32-H2 Errata v1.4 §3.12, ECC-11400), and ineligible under §5 as it stood (a whole provider must blind with an RNG). The Secret policy makes it a value of its own, `secure_only`, and the default where the chip's documentation specifies the mode, the H2 from 1.2 among them, for the BLE SMP and for OpenThread under the §5 amendment (David, 2026-12-28; Secret policy, Default). |
| Padding to a fixed time or dummy operations (ESP-IDF `CONFIG_MBEDTLS_HARDWARE_ECDSA_SIGN_MASKING_CM`, `..._CONSTANT_TIME_CM`, v6.1.1 `components/mbedtls/Kconfig`) | Hides the duration, not the dependence; kept as an option if a key fails with blinding (Open questions). |

**What each call sees, and what a timing test can see.** Write the request's time as
`T = T_prep(k, r) + T_A(r, P) + T_B(s, Q) + T_rest`. For fixed `k` and `P`, as `r` runs over its
range, `r` is uniform and independent of `k`, and so is `s` (over the nonzero residues other than
`1` and `k`) and `Q` (over the points other than `O`, `P`, `k·P`). So `E[T_A]` cannot depend on `k`,
nor can `E[T_B]` when the engine's latency depends on its scalar alone or its point alone. The mean
of `T` can still depend on `k` through `T_prep`, through `T_rest` (the result check and the software
around the calls), through `P`, or through an engine latency that depends on `s` and `Q` jointly or
on the result `R = s·Q`, which the fixed-scalar classes fix. A first-order test (means) sees those.
It cannot see the dependence blinding leaves by construction: `(r, k·r⁻¹)` is a bijection of `r`
whose joint law depends on `k`, so `Var(T)` contains `2·Cov(T_A(r), T_B(k·r⁻¹))`, which a scalar-
dependent engine (the C6) makes depend on `k` while the mean does not. The qualification therefore
adds a second-order test (Evidence); this design claims first- and second-order independence at the
qualification's sample size and nothing above it. Blinding also turns the engine's own variation
into noise, which raises the size of a software leak the whole-call test can detect; the software
interval is therefore checked separately, without that noise (Gates G2 and G3).

### Secret point

Blinding splits the scalar, not the point: call A receives `P` unmasked, with the random scalar
`r`. In EC-JPAKE's last multiplication `P` is derived from the shared secret
(`ecjpake.c:749-750`), and the provider cannot tell such a point from a public one: §5 treats the
point of every secret request as secret, and the dispatcher classifies without reading it (ruling
(a)).

| Rule | How |
| --- | --- |
| When unmasked `P` is accepted | Only on a key whose whole-call qualification passes the point class: a fixed `P` against a fresh valid `P` per call, a fresh uniformly random scalar on both sides, F2's interleaved pairs (`f2_pairs`, the count F2's control needs, in place of the CC310's 256), first-order Welch \|t\| < 4.5 and second-order (dudect's centred squares) \|t\| < 4.5 (Evidence) |
| A key that fails it | Binds no secret entry: the key does not qualify for secret points (EC-JPAKE), and since the dispatcher cannot tell a secret point from a public one, there is no scalar-only service to fall back to silently. The numbers go to David |
| Masking the point | Designed only after such a failure: an affine re-randomisation such as `r·(P + T) − r·T` with a random point `T`, which needs a constant-time point addition in `p256-ct` and a third accelerator call |
| Checks on `P` | `p256-ct` only: the dispatcher's curve check through the bridge's `ecp_checks.valid_affine`; never `hal.ecc`'s `canonical` or another variable-time check. The SMP's peer key is not a secret point: it arrives over the air, and `hal.ecc.verify` checks it (BLE SMP adapter) |

### Constant-time primitive (`p256-ct`)

Why std's P-256 cannot serve on these chips: the fiat backend is 64-bit on every target, and on
RV32IMAC (C6 and H2 TRM v1.2, chapter 1 Features) the compiler lowers its `u64` carries and its mask
selects (`cmovznzU64`) into conditional branches, since the base ISA has no conditional move.
Disassembly of Zig 0.17.1 builds for the port's target (`esp_rv32imac_target`,
`port/espressif/esp/build.zig`) shows conditional branches in `Scalar.invert`, `mul`, `fromBytes`,
`toBytes` and in `Fe.mul`, `add`, `sub`, in ReleaseSmall, ReleaseFast and ReleaseSafe, some of them
on secret-derived values (the divstep swap condition, the final conditional subtraction). The
Cortex-M4 build of the same `Fe` operations has none, so the nRF's evidence does not transfer.
`Scalar.pow` does not compile in 0.17.1 (`scalar.zig` calls `fe.pow` with one argument). Mbed TLS's
constant-time core (`bignum_core.c`, `mbedtls_ct_*`) is not linked by the BLE images and its header
is library-internal.

What makes `p256-ct` hold:

| Rule | How |
| --- | --- |
| No 64-bit carries in the source | 32-bit limbs; each product and carry is a `u64` of `u32` operands (`mul`/`mulhu`, `add`/`sltu`), so no `u64` overflow check is lowered |
| No selects the compiler can see | The barrier is an empty `asm volatile` with a `"+r"` operand (Mbed TLS does the same: `mbedtls_ct_compiler_opaque`, `MBEDTLS_CT_ASM`, `library/constant_time_impl.h`). It goes on the value each mask's bit is derived from, before the bit is computed: the OR of the limbs for a zero or equality mask, the borrow and carry for a range or reduction mask; the finished mask `0 -% bit` passes through it again. A barrier on the finished mask alone is not enough: the optimizer still sees where the bit came from (`acc == 0`) and emits a compare and a predicated select ahead of the barrier, as Thumb `it eq; moveq.w` in all three release modes showed in the review probe. Selects are `(a & m) | (b & ~m)` |
| No code-size transforms | `p256-ct` is its own module, built with `optimize = .ReleaseFast` in every image whatever the image's mode (`std.Build.Module.CreateOptions.optimize`; on the command line, a per-module `-O` before `-M`). In a ReleaseSmall build for Thumb, LLVM moves repeated sequences into `OUTLINED_FUNCTION_n` and calls functions through registers loaded from literal pools (`blx r6`), whose targets objdump does not resolve. Zig 0.17.1 has no switch for the outliner on Zig code: `zig build-obj --help` lists none, `CreateOptions` (`lib/std/Build/Module.zig`) has no such field, and there is no per-function optimize mode. With the module at ReleaseFast, Gate G1 finds neither on any of its targets under ReleaseSmall, ReleaseFast and ReleaseSafe images; at the image's own mode the Thumb ReleaseSmall builds (Cortex-M4 and Cortex-M33) fail G1 |
| No inlining into a caller | The module's optimize mode governs only code that stays in the module's functions: a body inlined into a caller is compiled as the caller's code. With `on_curve` a plain `pub fn`, a ReleaseSmall Thumb caller inlined its body and called its Montgomery steps through `blx r6` and `blx r11` with literal-pool targets (review 3's probe). So every public entry point is `pub noinline`, every other function of the core is private, and the inline helpers (`barrier`, `mask_of`, `zero_mask_u32`, the limb loops) are inlined only into the core's own functions. The rule covers the driver too, which is in the same module but outside the core's gate. In the probe, with the entry points as plain `pub fn`, entry bodies were inlined into their callers on every target under every release image mode, `blind_prepare` into the driver among them; with `pub noinline`, none. Gate G1 builds its root from the callers to see it |
| No loops whose count the code could shorten | Limb loops are `inline for`; byte conversion is explicit shifts (ReleaseSmall rolls `std.mem.readInt` into a byte loop); copies are limb by limb (ReleaseSmall turns a 32-byte copy into a `memcpy` call); wipes are unrolled volatile word stores |
| Inversion without data-dependent steps | Fermat, `x^(m − 2)`: a square-and-multiply chain over the public exponent, unrolled at compile time, so the sequence of Montgomery multiplications is the same for every input |
| Range checks without early exit | `from_bytes` returns the borrow of `x − m` as a mask; `r ≥ 2` is the borrow of `r − 2`; `r ≠ k` is the complement of the equality mask (zero mask of the limbwise XOR); each 16-byte half of the draw buffer being nonzero is the complement of a zero mask over its four limbs; `z = 0` is a zero mask; the mask `blind_prepare` returns is the AND of the draw's masks and only that AND is branched on, by the caller |
| No secret-dependent memory index | No tables; every load and store address is the stack pointer, a pointer argument or a constant, plus a fixed offset. Gate G1 checks it on the core's code (indexed memory). The check rests on two facts it does not see, both of the core's source: every core function takes pointers and returns a mask, and each pointer parameter is `*L`, `*const L`, `*[32]u8` or `*const [32]u8`, so a callee writes at most 32 bytes through a pointer into its caller's frame. The first can be undone by the optimizer, which may promote a private function's pointer argument to the value it points at (the probe's switch control under ReleaseFast and ReleaseSafe images), so G1 also fails a core function that uses an argument register as data. Memory indexed by a secret outside the core (the driver, the dispatcher, the adapters) is excluded by the invariant that they handle secrets only by copying at fixed addresses, which rests on review |
| Temporaries | The primitive's functions take pointers and wipe their own named locals. Registers and spill slots the compiler creates cannot be wiped from Zig; the driver scrubs a fixed region below its frame once the core has run, on every return before Acquire (a failed draw included), from a `noinline` function called from the same frame as the check and the draw, whose frame is that region. Frames nest, so the region is sized from the deepest call chain below the scrub's caller, the sum of the frame sizes along it (the draw, `blind_prepare`, `invert`, Montgomery multiplication), not from the largest single frame. The scrub size is a constant in the code, and Gate G1 fails, per target, when that chain plus the trap-entry margin (128 bytes, the ESP scheduler's preemption entry, BLE SMP adapter; `TRAP_MARGIN` in `gate/g1.py`) needs more than the scrub writes without a gap below its entry `sp`. A caller's check of a secret value leaves the same spills (for `y·y`, the limbs of `y`), so it calls the scrubbed entries, `on_curve_scrubbed` and `equal32_scrubbed`, which call the same scrub from their own frame after the check; G1 checks them as further callers of the scrub |

The probe that established these rules has the module's structure: a core file (Montgomery
multiplication, Fermat inversion, `blind_prepare` with every draw mask, `scalar_check`, `on_curve`,
`equal32`) and the driver over a fake two-call engine. It is checked on the host against an integer
reference and std's scalar arithmetic over the whole 256-bit range of `k` and `r` (top bits set,
the values around `n` and `2²⁵⁶ − 1`, `r = k`, either half zero), and the driver against std's point
multiplication (two calls, neither scalar `k`, the product `k·G`, the RNG failures before `begin`),
in all four optimize modes; and through Gate G1, from a root of its callers, on the three targets
under the three release image modes, with its positive controls. The implementation is that probe
grown into the module, under the same gate.

### Shared code (`p256-ct`)

Ruling (b): everything a provider's secret path needs that is not its engine lives in
`modules/p256-ct`, so a later provider reuses it with only an engine adapter. The candidate is the
EFR32MG24 Secure Engine (XIAO MG24, Cortex-M33), and it is prospective for secret service only:
its public multiplication, `DH` and `CREATE_KEY` are implemented and board-tested without
`p256-ct`, it binds no secret multiplication, and its `DH` returns the product to the host, so an
adapter would also need its own answer to where `Q` lives (the engine contract below;
[EFR32MG24 crypto](efr32mg24-crypto.md), Secret multiplications are not bound).

| Piece | Where |
| --- | --- |
| The draw of `r`: at most four attempts, the zero-fill, the half checks, `2 ≤ r < n`, `r ≠ k` (RNG contract) | `Blinded`, with the masks in the core's `blind_prepare` |
| `s = k·r⁻¹ mod n`, the range check of `k` | the core's `blind_prepare`, `scalar_check` |
| The curve check | the core's `on_curve` |
| The checks of a secret value by a caller (a product, a term, a step intermediate, a fresh private key): the check, then the stack scrub below its frame, on every return | `on_curve_scrubbed`, `equal32_scrubbed` in `blinded.zig`, over the core's `on_curve` and `equal32` and `Blinded`'s scrub |
| The stack scrub, sized per target by G1 | `Blinded`, once the core has run: after the check of `k` and the last Prepare, on every return before Acquire |
| The two-call sequence, its phases, errors and wipes | `Blinded(Engine)` |
| The engine adapter | the provider: ESP `hal.ecc` (C6, H2); the EFR32MG24 port (prospective) |

The engine contract, one hold for both calls: `begin` acquires and powers up, and writes nothing
when it returns `Busy`; `multiply(k, point)` runs one verified multiplication, and with no point it
takes the engine's last result as its input, so `Q` stays inside the engine; `read` returns the
last result; `end` zeroes operand memory, powers down and releases, and runs on every path after a
successful `begin`. An engine that cannot keep `Q` inside between calls needs its own design of
where `Q` lives; the MG24 adapter's design says which, and qualifies its own keys.

G1 runs for every target a provider of `p256-ct` binds: the ESP RV32IMAC target, the nRF52
Cortex-M4 (the bridge's step checks) and the EFR32MG24 Cortex-M33
(`-mcpu=cortex_m33+fp_armv8d16sp`, `port/silabs/efr32/build.zig`). G2 and G3 are on-chip and per
target; their ESP form below uses the RISC-V performance counters, and another target's provider
design names the counters it uses.

### RNG contract

**Sources.**

| Request | RNG |
| --- | --- |
| `mbedtls_ecp_mul` (key generation, signing, ECDH, EC-JPAKE `ecjpake.c:680`, `:749-750`, `:1010-1012`) | the caller's `f_rng`/`p_rng`, passed as today (`ecp_provider.c:whole`) |
| Secret muladd terms (no caller RNG) | the image RNG, `microzig_image_rng` |
| BLE SMP `key_pair`, `dh` | the SMP adapter's `random` (`smp_hardware.zig`), TRNG words through `hal.rng.ble_random_u32` / `c6_ble_random_u32` |

**The image RNG** (decision 1). `microzig_image_rng(ctx, out, len)` in `ecp_provider.c` calls
`otPlatCryptoRandomGet` and returns 0 on `OT_ERROR_NONE`, otherwise `MBEDTLS_ERR_ECP_RANDOM_FAILED`.
In OpenThread v2026.12.0 that is a CTR_DRBG (`src/core/crypto/crypto_platform_mbedtls.cpp`,
`otPlatCryptoRandomGet`), the same generator DTLS gives EC-JPAKE as `f_rng`
(`MbedTls::CryptoSecurePrng`, `src/core/crypto/mbedtls.cpp`). Seeding: `otPlatCryptoRandomInit`
seeds it from `otPlatEntropyGet` as its one strong source, which on ESP is the TRNG read only while
a noise source is known to run ([ESP design §10](esp-openthread.md#10-entropy)). Reseed: from the
same source every `MBEDTLS_CTR_DRBG_RESEED_INTERVAL` requests (Mbed TLS 3.6.8 `ctr_drbg.h`, default
kept; `ctr_drbg.c` reseeds before generating). Failure: a failed reseed returns before any output
(`ctr_drbg.c`, `mbedtls_ctr_drbg_random_with_add`). A failed seed at init is not caught after the
fact. `otPlatCryptoRandomInit` ignores the seed's status in release images: its `OT_ASSERT(rval ==
0)` (`crypto_platform_mbedtls.cpp:565-566`) is empty because `OPENTHREAD_CONFIG_ASSERT_ENABLE`
defaults to 0 under `NDEBUG` (`src/core/config/misc.h:352-357`), `modules/openthread/build.zig`
sets it only for RCP fixture builds and host tests, and Zig defines `NDEBUG` for C in ReleaseSmall
and ReleaseFast, not in ReleaseSafe. A CTR_DRBG whose seed failed has the all-zero key the seed
loads before it asks for entropy (`ctr_drbg.c:576`, `:583`) and `reseed_counter = -1` from init
(`:84`; only a successful seed sets 0, `:497`). It generates without error, and asks for a reseed
only once the counter has climbed from −1 past the reseed interval (`:632`, `:689`): every draw
until then comes from a fixed stream that returns success and passes every Draw check below.

The guard is the entropy source. **Requirement: every `otPlatEntropyGet` an image links fills the
whole buffer and returns `OT_ERROR_NONE`, or does not return.** Then the seed cannot fail on
entropy (`handleMbedtlsEntropyPoll`, `crypto_platform_mbedtls.cpp:537-550`, is the only source
added), nor can a reseed. The implementations in the tree, both meeting it by calling the radio
adapter's `fail(.entropy)`, which is `noreturn` (`modules/openthread/src/radio.zig:270`):

| Implementation | Linked by |
| --- | --- |
| `modules/openthread/src/platform.zig:6-9` | FTD and MTD images (`root.zig` imports it when the role is not RCP), the ones that link Mbed TLS and this DRBG |
| `modules/openthread/src/rcp.zig:279-283` | RCP images, which link no Mbed TLS (`build.zig` returns before adding it) |

A port, test image or later package that supplies its own `otPlatEntropyGet` must meet the same
requirement; a design that adds one names it here. A node with no entropy source is fatal (ESP
design §9 table). The image RNG is not used outside the dispatcher's secret muladd terms.

**Draw.** For each of at most four attempts: zero the 32-byte buffer, call the RNG, then accept
when the RNG returned success, neither 16-byte half of the buffer is all zero, `2 ≤ r < n` and
`r ≠ k`, all computed as masks in `p256-ct` with only the verdict branched on. The zero-fill and
the half check exist because OpenThread's DTLS RNG discards the DRBG's error and reports success
(`CryptoSecurePrng` ignores `FillBuffer`'s result): a DRBG that writes nothing, or stops between
its 16-byte output blocks (`ctr_drbg.c` writes block by block), leaves a zero half, which is
rejected. With `n` within `2²²⁴` of `2²⁵⁶`, an honest draw is rejected with probability below
`2⁻³¹` (the half check adds below `2⁻¹²⁶`), so four rejections in a row are below `2⁻¹²⁴`.

**Failure.** Every RNG failure fails closed: the request does not reach the engine, does not
become `unavailable`, and is not retried in software.

| Cause | HAL (`multiply_blinded`) | OpenThread consumer sees | BLE SMP sees |
| --- | --- | --- | --- |
| RNG callback returns nonzero status `c` | `error.RngFailed`; the adapter's RNG context holds `c` | `Failure.rng_failed(c)`, bridge status 3, `mbedtls_ecp_mul` returns `c` (the dispatcher maps `MICROZIG_ECP_RNG` to `rng_error`, never to software) | `CryptoFailed` |
| Four rejected draws (includes a silent no-fill) | `error.RngFailed`, context status 0 | `rng_failed(MBEDTLS_ERR_ECP_RANDOM_FAILED)`, the status Mbed TLS uses for the same case (`ecp.c:1715-1717`) | `CryptoFailed` |
| Image RNG failure (secret muladd) | as the callback case, `c = MBEDTLS_ERR_ECP_RANDOM_FAILED` | `mbedtls_ecp_muladd` returns it; EC-JPAKE and the DTLS handshake fail | — |
| TRNG word timeout in SMP `random` | `error.RngFailed` | — | `CryptoFailed`; the controller's opt-in hooks return `sm_key_err` |

The HAL's RNG type is `Rng = struct { context: *anyopaque, fill: *const fn (*anyopaque, []u8)
error{RngFailed}!void }`. The HAL knows no Mbed TLS status: `ecc_provider.zig` wraps the
`provider.Rng` in a context `{ rng, status: c_int }` whose `fill` stores the C status and returns
`RngFailed` when it is nonzero, and `deployed_run` maps `error.RngFailed` to `rng_failed(status)`,
or to `rng_failed(MBEDTLS_ERR_ECP_RANDOM_FAILED)` when the stored status is 0. A software retry
after a hardware fault draws again through the original RNG (§5, Faults).

**Degenerate cases.**

| Case | Handling |
| --- | --- |
| `r ∈ {0, 1}` | Rejected by the draw. `r = 1` would give call B the secret scalar. |
| `r = k` | Rejected by the draw, so `s ≠ 1` and call B never meets the C6's scalar-one behaviour (`hal.ecc` `multiply_mode`). The rejection reveals only `r = k`. |
| `s = 0` | Impossible: `k`, `r⁻¹` nonzero modulo prime `n`. |
| `Q = O`, `R = O` | Impossible for a valid `P` of prime order and `r`, `k` in `[1, n − 1]`; the dispatcher validates `P` first. |
| Call A's or call B's verification fails | `error.InvalidPoint`, a fault: the input was validated and a correct call A cannot produce an invalid `Q`. |
| Result off the curve or not canonical | The bridge's constant-time curve check (`ecp_checks.valid_affine`, on `p256-ct`) makes it a fault. |

### Generator, peer and muladd terms

| Request | Entry | Route |
| --- | --- | --- |
| Key generation `d·G` (`ecp.c:3136-3140`), ECDSA nonce `k·G` (`ecdsa.c:426-429`) | `mbedtls_ecp_mul` with the caller's RNG | blinded |
| ECDH, EC-JPAKE `ecjpake.c:680`, `:749-750`, `:1010-1012` | same | blinded; the point may be secret (Secret point) |
| Secret muladd term with scalar above one: ZKP check `h·X + r·G` (`ecjpake.c:293`, both terms), `derive_k`'s `m_xm2_s·Xp2` (`ecjpake.c:746-748`, the other term has scalar 1) | `mbedtls_ecp_muladd` through the default entry | taken term blinded with the image RNG; the other term and the sum in the hardware-free software copy, as the one-term composition does today |
| Muladd with scalars 0 or ±1 only (`ecjpake_ecp_add3`, `ecjpake.c:554-555`) | same | unchanged: Mbed TLS software |
| Public ECDSA verification | `microzig_ecp_verify_muladd` | unchanged: public calls of `multiply` |

For secret terms the dispatcher decides "scalar above one" from `check_term`'s constant-time
magnitude bytes, never with `mbedtls_mpi_cmp_int` (which scans limbs); the verdict it branches on is
the one upstream's `mbedtls_ecp_mul_shortcuts` also branches on. The software addition of the two
products stays Mbed TLS's, as §5 says of the legacy muladd path: no new constant-time claim for it.

### BLE SMP adapter

Decision 3. Two entries reach the adapter: the BLE host's `Provider` (`SMP_Crypto` `key_pair` and
`dh` jobs through `start` and `step`) and, in an image that sets `hal.radio.ble_controller_p256`,
the controller's P-256 hooks `controller_p256.Hooks` `key` and `dh` (the ext-funcs `ecc_key` and
`ecc_dh`, at the little-endian ABI of IDF v6.1.1 `bt.c`). Both run `smp_p256.zig`'s operations
with the adapter's `random` (RNG contract), so an image links the blinded core only when it
pairs through the `Provider` or sets the option.

The controller calls its hooks only to answer an external host's HCI LE Read Local P-256 Public
Key and LE Generate DHKey (Bluetooth Core v6.2 Vol 4 Part E §7.8.36, §7.8.37). The Zig host never
sends them: its SMP runs P-256 through the `Provider`. No image in this tree bridges HCI to
another host, so none sets the option. Without it the image installs `controller_p256.Declined`:
both hooks return `-1`, IDF's result when ECC is unavailable, without reading their arguments,
and log one `esp_ble` warning that names the option. The C6 and H2 controllers (`ble_ll_hci.c`
in the pinned libble_app.a) answer a `-1` with an HCI Command Status of Unknown HCI Command
(0x01), the status Vol 4 Part E §4.5.1 requires for a command the controller does not support.
With or without the option, both controllers leave the bits of all three commands (P-256 key,
DHKey v1 and v2) clear in the Supported_Commands they report (§7.4.2, §6.27), so a host that
reads that list first does not send them. An image that serves such a host sets
`.radio = .{ .ble_controller_p256 = true, ... }`; the port README says so where it documents the
controller.

| Step | `key_pair` | `dh` |
| --- | --- | --- |
| Peer key | — | Public, received over the air: `hal.ecc.verify` (the canonical check, then the engine's verification), unchanged, in `Provider.start` and in the hook's `dh` before the derivation. `multiply_blinded` requires a checked point; it is not a secret check, so it is not `p256-ct`'s. A key the check refuses is `CryptoFailed` in the `Provider`; the hook returns Invalid HCI Command Parameters (0x12, Core v6.2 Vol 1 Part F §2.18), which the controllers report as the command's status with every DH_Key octet 0xFF, as Vol 4 Part E §7.7.65.9 requires for an invalid remote key |
| Private key | Drawn by `random` into the caller's buffer, at most 16 draws: a draw equal to the debug key (`equal32_scrubbed`, verdict branched on) or refused by `multiply_blinded` with `InvalidScalar` (0 or not below `n`, its `scalar_check`) is drawn again; a sixteenth refusal is `CryptoFailed` | The caller's, by pointer; `multiply_blinded`'s `scalar_check` is its range check, and `InvalidScalar` is `CryptoFailed` |
| Multiply | `multiply_blinded(private, G, rng, product)` | `multiply_blinded(private, peer, rng, product)` |
| Blinding draw | `random` as a `hal.ecc.Rng`, any failure `RngFailed` | same |
| Result check | `p256_ct.on_curve_scrubbed(x, y, 1)`, verdict branched on; a miss is `CryptoFailed` (a fault) | same: the product is the shared secret |
| Output | the product as the public key; the private key stays in the caller's buffer | the product's `x` |
| Wipe | `product` on every return; the private key on every failure; the stack below the debug-key comparison and the result check, scrubbed by `p256-ct` after each | `product` on every return; the adapter's copies of the private key and of the shared `x` once handed on; the stack below the result check, scrubbed after it |

Errors: every `multiply_blinded` error, a fault in `hal.ecc.verify` and a failed result check are
`CryptoFailed`, which the opt-in hooks return as `sm_key_err` (IDF's `BLE_SM_KEY_ERR`, which the
controllers answer as they answer `-1`); they return `-1` when key material is unavailable
(`can_use_keys`), as before. There is no software path and no binding: the SMP runs blinded on
every chip, revision and optimize mode, since the path it replaces gave the engine the private key
itself. The BLE SMP qualification (Evidence) measures that path; it does not gate it. This holds
under `blinded`; under the Secret policy the SMP runs the image's policy, whose default is
`secure_only` where the chip's documentation specifies the mode, and how it runs and logs each value
is that section's (Default, Per consumer).

The blinded request writes `p256-ct`'s `scrub_bytes` (1536) and `engine_scrub_bytes` (512) of
stack below its frame in the tasks that run SMP: the controller task, for the opt-in hooks, and the
task that drives the host's `Provider`. `Declined` runs no request. The scheduler has no stack
overflow detection, so a task that drives the host sizes its stack by the deepest chain: on the C6
and the H2 alike, `Provider.step`, which runs the key pair and the derivation, and everything it
calls use at most 2032 bytes below the frame that calls the provider's `step_fn`, where
`hal.ecc.multiply` used at most 1616 on the C6 and 1408 on the H2; `Provider.start` uses at most
464. The deepest chain is `Provider.step`, `smp_p256`'s `multiply` and `blinded.scrub_stack`, whose
frame is the `scrub_bytes` scrub. The host's own frames down to that call come on top, and so does
interrupt entry, which the walk does not see: an interrupt taken while the task runs pushes its
entry frame onto the task's stack before the handler moves to the interrupt stack, 64 bytes for the
trap entry (`esp_riscv.zig`, `trap_common`) or 128 for the scheduler's preemption entry
(`hal.rtos.interrupt_handler`), so the task keeps at least 128 bytes beyond the chain. The port's
build-time checker, `port/espressif/esp/tools/check_stack_depth.zig`, keeps a 256-byte reserve for
the same reason. That checker also leaves calls through pointers and into ROM to its reserve, and
`Provider.step` makes both (`Rng.fill`, ROM `memset` and `memcpy`), so these figures come from a
second walk, `scripts/stack_depth.py`, which follows a pointer call into the targets it is given and
reads the ROM ELFs. Measured with it on the ReleaseSmall `selftest_ble_smp` listings and each chip's
ROM ELF (esp-rom-elfs 20260528, for ROM `memset` and `memcpy`), before and after this adapter: the
sum of each function's stack adjustments along the deepest static call chain, `Rng.fill` followed
into the adapter's `random`, `hal.rtos.sleep`'s context switch counted as its own frame, and the
panic handler not followed. It is an upper bound of that chain, not a run-time measurement, and it
covers the `Provider`; no image in this tree builds the opt-in hooks.

### Pre-existing defect: std field arithmetic on secret points

Before this design's first commit, the bridge's `ecp_bridge.zig:valid_jacobian` computed the curve
equation with `std.crypto.ecc.P256.Fe`. On RV32 that code has conditional branches (Constant-time
primitive), and three callers gave it secret data:

- `read_point` (`ecp_provider.c`), through `microzig_ecp_on_curve`, on every P-256 term of every
  `mbedtls_ecp_mul` and muladd, including EC-JPAKE's secret point `K` (`ecjpake.c:749-750`). This
  ran on ESP images even though secret multiplication itself runs in software.
- `microzig_ecp_multiply`'s check of the whole result, which this design makes a secret product on
  ESP (an ECDH shared secret, EC-JPAKE's `K`).
- The step checks (`microzig_steps_double`, `_add`, `_normalize`) on CC310 intermediates; Cortex-M4
  builds had no branch there, but nothing gated it.

Fix, done in that commit: the checks moved to `modules/openthread/src/ecp_checks.zig` on
`p256-ct.on_curve` (Jacobian form, no inversion, same verdicts): `valid_affine` for the term and
result checks, `valid_jacobian` for the double and add step checks, and `valid_normalized`, which
combines `equal32(z, 1)` with `on_curve` into one verdict, for the normalize step check (Code map).
Each calls the scrubbed entries, `on_curve_scrubbed` and `equal32_scrubbed`, so the stack below a
check of a secret point is scrubbed once the check has run (Constant-time primitive, Temporaries).
Gate G1 runs on them from `test/g1_bridge.zig` in `modules/openthread`'s tests for every target a
`p256-ct` provider binds (ESP RV32, nRF52 Cortex-M4 and EFR32MG24 Cortex-M33; Shared code), with
`p256-ct` built as its own ReleaseFast module as every image builds it (Constant-time primitive).
It is the first commit of this design's implementation stack, ahead of `multiply_blinded`, and a
fix of the PR 253 series' bridge in its own right: no ESP secret entry may be recorded before it
lands.

Other ESP code that touches secrets through std P-256 or variable-time code, found by reading
`modules/openthread/src`, `examples/espressif/esp/src`, `port/espressif/esp/src/hal/ecc.zig` and
`smp_hardware.zig`:

| Site | Secret | Fix in this stack |
| --- | --- | --- |
| `hal/ecc.zig` `multiply_mode`: `std.mem.order` and `allEqual` on the scalar, `canonical` on the point | SMP's private key and peer point today; EC-JPAKE's `P` if reused | secret callers use `multiply_blinded`, whose checks are `p256-ct` masks; `multiply_mode` stays for public callers. Under the Secret policy they use `multiply_secret`, whose one-call values also check the scalar with `p256-ct`'s `scalar_check` and never call `multiply_mode` |
| `smp_hardware.zig` `key_pair`: `std.mem.eql` of the private key with the debug key | the private key | constant-time equality mask, verdict branched on |
| `smp_hardware.zig` `key_pair`, `dh`: `ecc.multiply` with the private key | the private key | `multiply_blinded` (decision 3); under the Secret policy `multiply_secret`, which by default runs `multiply_secure_only` where the chip's documentation specifies the mode and `multiply_blinded` elsewhere (Default) |
| `selftest_ecc.zig`, `ecc_kat_rules.zig` (std P-256) | none: fixed test vectors in test images | none |
| `drivers/src/ble/smp.zig` `TestCrypto` (std P-256) | none: host-test fake | none |

### Phases

| Phase | Who acts | Holds | Ends when |
| --- | --- | --- | --- |
| Validate | dispatcher (`check_term`); SMP: `hal.ecc.verify` on the public peer key (`dh`) | nothing | term accepted or rejected on a combined verdict; the SMP's private key is range-checked by `scalar_check` before Draw |
| Draw | `p256_ct.Blinded` inside `multiply_blinded`, task | RNG buffer | `r` accepted, or `RngFailed` |
| Prepare | same, the `p256-ct` core | `k`, `r`, `r⁻¹`, `s` limbs | `s` computed; Montgomery forms of `k`, `r` and `r⁻¹` wiped; stack scrubbed |
| Acquire | `owner.acquire` | owner flag | owned, or `Busy` (nothing written) |
| Power up | `power_up` | engine | clock on, memory powered, reset pulsed (as `calculate` does today) |
| Call A | engine; task polls `CALC_DONE_INT_RAW` | `K = r`, `PX`, `PY = P` | done and valid, or `InvalidPoint`, or `Timeout` |
| Call B | same | `K = s`, `PX`, `PY = Q` in place | done and valid, or `InvalidPoint`, or `Timeout` |
| Release | `multiply_blinded` | engine | (on `Timeout`: reset pulse first, engine stopped) all operand windows zeroed, reset asserted, memory powered down, clock off, owner released; then the stack below `multiply_blinded`'s frame scrubbed, on every return |
| Check and commit | bridge, dispatcher; SMP adapter | candidate | curve check (`on_curve_scrubbed`, the stack below it scrubbed) passes and the result is copied, or a fault |
| Wipe | every layer | nothing | `s`, the draw buffer, the HAL's result copy and the adapter's `product` cleared |

There is one power-up and one power-down per blinded request, not one per call: the engine stays
powered between call A and call B so that `Q` stays in `PX`, `PY`. Zeroing happens while the memory
is powered and clocked; after a `Timeout` the reset pulse stops the engine before the writes
(neither TRM documents operand writes while a calculation runs).

### Ownership

| Resource | Owner | Rule |
| --- | --- | --- |
| ECC engine and operand memory | `hal.ecc` through `owner.zig` | One hold for both calls; `multiply_blinded` acquires once and calls the non-acquiring `run_mode3` twice. `calculate` keeps acquiring for itself and is never called inside a held owner. |
| H2 crypto clock | `hal/clocks/esp32_h2.zig` | Changing it while the engine is owned panics (`esp32_h2.zig`); the hold is longer, the rule is unchanged. |
| `k`, `r`, `r⁻¹`, `s`, draw buffer | the blinded call's frame | wiped on every return path |
| Engine-side copies of `r`, `s` and `R` | the stack below `multiply_blinded`'s frame | on RV32 under ReleaseSmall `run` builds each operand word in a stack temporary before its register store, and `read_operand` may do the same with each result word, so `r` (call A), `s` (call B) and `R` are left in the frames of the engine calls. Both are `noinline`, so those frames lie below `multiply_blinded`'s, which scrubs a fixed region below its frame once `Blinded.run` has returned, on every return path (`engine_scrub_bytes`). The region must exceed the engine call chain's depth, `Blinded.run`'s frame included when the compiler does not inline it: `p256-ct`'s own scrub runs before `begin`, so it never covers the engine calls' frames. No host gate measures it: `scripts/check_engine_scrub.py` checks it in the listing of each image a bench package carries (the scrub a leaf with a frame of exactly `engine_scrub_bytes`; at least one `hal.ecc` call reached from its caller; and no engine chain deeper, counting the calls the caller makes itself and those it reaches through `blinded.*` functions with every frame on the way; an indirect or unnamed call under an engine call, and an unnamed call or a recursion on a `blinded.*` path, fails), and any other image, a change to the engine adapter, `run` or `read_operand`, or a new optimize mode bound runs it on its own listing |
| Result `R` | caller's `out`; `ecc_provider.zig` `product`; dispatcher `output` | each layer wipes its copy after handing it on (`whole` already zeroizes `output`) |
| Limb products and spills of a check of a secret value (the product's curve check in the bridge and the SMP adapter, a term's in `read_point`, the nRF step checks, the SMP's debug-key comparison) | the stack below the scrubbed entry's frame | `on_curve_scrubbed` and `equal32_scrubbed` scrub `scrub_bytes` below their frame after the check, on every return; G1 fails when the check's deepest chain plus the trap-entry margin exceeds it |
| Caller's RNG, image RNG | the caller, OpenThread | called only in Draw |

### Events × phases

| Event | Draw | Prepare | Acquire | Call A | Call B | Release | Cleared |
| --- | --- | --- | --- | --- | --- | --- | --- |
| RNG error or fourth rejection | `RngFailed` | — | — | — | — | — | n/a |
| `Busy` | — | — | `Busy`: OpenThread `unavailable` (software, capability selection); SMP `CryptoFailed` | impossible (held) | impossible | — | n/a |
| `CALC_DONE` (`MULT_INT_RAW`) | — | — | — | completion of A: read `VERIFICATION_RESULT`, then clear, then start B | completion of B: read result | latch from an earlier call: impossible, cleared before each start | `MULT_INT_CLR` before each `START` (A and B) and after each completion; interrupt enable stays 0 |
| Verification false | — | — | — | `InvalidPoint`: fault | `InvalidPoint`: fault | — | with `CALC_DONE` |
| Poll bound reached | — | — | — | `Timeout`: fault | `Timeout`: fault | reset pulse before zeroing | n/a |
| Result fails curve check | — | — | — | — | — | fault (bridge; SMP `CryptoFailed`) | n/a |
| Revision differs from the bound one | the request runs (Secret policy), and one log line per boot names the entry's revision and the chip's and says the board's revision has no record (Secret policy, Failures name the revision) | — | — | — | — | — | n/a |

A fault follows the image's policy, `retry_software` on both ESP Thread images
([OpenThread §5](openthread.md#5-one-hardware-crypto-provider), Faults): the dispatcher reruns the
request in Mbed TLS software with the caller's RNG and counts it. That is the documented fault
policy, not a fallback for an unqualified or failing RNG. SMP has no software path: every failure is
`CryptoFailed`.

### Entry points × phases

| Entry point | Draw–Prepare | Acquire–Release |
| --- | --- | --- |
| OpenThread `run` via `mbedtls_ecp_mul` or secret muladd (task) | runs | runs |
| BLE SMP `key_pair`, `dh` (task; refuses in an ISR, `can_use_keys`) | runs; another request's Draw does not block it | `Busy` while another request holds the engine: `CryptoFailed` |
| BLE controller `ecc_key`, `ecc_dh` without `hal.radio.ble_controller_p256` (`Declined`) | — | — : returns `-1` |
| `hal.ecc.multiply`, `verify` (public callers, self-tests) | — | `Busy` while held |
| H2 crypto clock change | — | panics while owned |
| Interrupts | unaffected | unaffected: the HAL polls with interrupts enabled |

### Timing budget

| Quantity | Bound | Source |
| --- | --- | --- |
| One accelerator call | not documented; measured | No TRM states a latency (C6 TRM v1.2 §20.4, H2 TRM v1.2 §20.4). H2 §20.4.3: constant latency per operation in the security mode, at the maximum runtime; ESP-IDF v6.1.1 `esp_ecc.c` says it "increases the time taken (by almost 50%)". |
| Poll bound | the HAL's iteration bound per call, then `Timeout` | `ecc.zig:calculate`; two waits per request |
| Prepare | not documented: the multiply instruction's latency is in neither TRM | measured by Gate G3 |
| `secret_max_us` | the largest of the qualification's secret `mbedtls_ecp_mul` runs and holds with an injected fault and its software retry, rounded up to a microsecond. Not the largest hold of every secret request: a secret muladd term's fault retry is the whole muladd in Mbed TLS software (`ecp_provider.c` `dispatch_muladd`), slower than a software multiplication (on the ESP32-H2, bench #15's software `zkp_muladd` against its software `peer_mul`), and no qualification measures that hold | the same meaning as ESP's `public_max_us` (`ecc_kat.zig`, the `qualify public` line) for `mbedtls_ecp_mul`; a maximum over the sample on a randomized-latency engine, not a bound, as `public_max_us` is. The secret muladd hold is unmeasured; the bridge reads the cost only as present or absent (`microzig_ecp_has_multiply`) |

### Spec rules

| Rule | Source | Where it holds | Host test |
| --- | --- | --- | --- |
| Operands 256-bit; `K`, `PX`, `PY` 32 bytes | C6 TRM v1.2 §20.3.2.1 Table 20.3-1, §20.3.2.2; H2 TRM v1.2 §20.3.3 Table 20.3-1, §20.3.4 | multiplicative splitting | — (design choice) |
| Inputs affine; Jacobian modes complete `Z = 1` | C6 and H2 TRM v1.2 §20.4.2.4 | no projective blinding | — |
| Mode 3 verifies, then multiplies; outputs in `PX`, `PY` | C6 TRM v1.2 §20.4.2.3; H2 TRM v1.2 §20.4.2.3 | both calls mode 3; call B reuses `PX`, `PY` | `blinded.zig`: call B writes `K` only |
| H2 mode 3 also writes `Jx`, `Jy`, `Jz` to `QX`, `QY`, `QZ` | H2 TRM v1.2 §20.4.2.3, Table 20.3-1 | Release zeroes the Q windows (patch) | `ecc.zig` test with the fake microzig: every window zero after release, before reset |
| C6 mode 3 writes the same 24 words, which neither reset nor memory power-down clears | not in the C6 TRM v1.2 (Table 20.3-1 ends at `PY`); measured on XIAO ESP32-C6, bench #17 (Evidence, F) | Release zeroes them as on the H2 (patch) | the same `ecc.zig` tests on the C6 model; on the board, the Q-window wipe check |
| Jacobian modes leave `Qz` in `K` on the C6 | C6 TRM v1.2 §20.4.2.4 | `K` zeroed on release | same test, C6 windows |
| `SECURITY_MODE = 1`: constant latency, modes 0, 3, 4, 7 | H2 TRM v1.2 §20.4.3, `ECC_MULT_SECURITY_MODE` | H2 ≥ 1.2, per decision 2 | `require_h2_security_mode` test (existing) |
| ESP-IDF sets the security mode from revision 1.2 | ESP-IDF v6.1.1 `esp32h2/include/hal/ecc_ll.h` (`>= 102`) | `require_h2_security_mode` (existing) | same |
| `SECURITY_MODE` reserved on the C6 | C6 TRM v1.2 §20.9 Register 20.5 | C6: field 0 | — |
| H2 v0.0, v0.1 multiplication not constant time | ESP32-H2 Errata v1.4 §3.12, ECC-11400 | early H2 revisions unbound | `ecc_binding.zig` revision tests (existing) |
| No ECC erratum for the C6 | ESP32-C6 Errata v1.3 | none; latency measured | — |
| H2 clock and reset sequence | H2 TRM v1.2 §20.5; ESP-IDF v6.1.1 `esp_crypto_periph_clk.c`, `ecc_ll.h` | `power_up`, `power_down`, once per request | existing H2 clock tests |
| An unsupported HCI command gets Unknown HCI Command (0x01) in Command Complete or Command Status | Bluetooth Core v6.2 Vol 4 Part E §4.5.1 | `Declined` returns `-1`, which the C6 and H2 controllers answer with Command Status 0x01 (`ble_ll_hci.c`, pinned libble_app.a) | BLE host test: the default ext-funcs table returns `-1` and leaves the buffers alone |
| An invalid remote public key gives a DH_Key of all 0xFF | Vol 4 Part E §7.7.65.9 | `Hooks.dh` returns 0x12 for a key `hal.ecc.verify` refuses; the controllers then fill DH_Key with 0xFF (`ble_ll_hci.c`) | `controller_p256.zig` on the register models: an off-curve key returns 0x12, output untouched |
| Performance counter: one counter, event mask in `mpcer`, enable in `mpcmr`, value in `mpccr`; several events selected count as one | C6 TRM v1.2 §1.5.2 Registers 1.22–1.24; H2 TRM v1.2 §1.5.2 Registers 1.22–1.24 | Gates G2, G3 select one event per pass | — (on-chip) |

### Consumer trace

DRIVER_DESIGN.md §7 for the changed contracts (`multiply_blinded`, `p256_ct.Blinded`, `Whole.run`,
the bridge's curve checks, `dispatch_muladd`). "Before" is the tree this design started from; every
row is done but `selftest_ecc.zig`'s, which is planned, and the EFR32MG24 row, which is prospective:

| Consumer | Before | With this design | Errors and lifetime |
| --- | --- | --- | --- |
| `ecp_provider.c` `mbedtls_ecp_mul_restartable` | secret, caller RNG, ESP answer `unavailable` | blinded result on a qualified key | RNG status reaches Mbed TLS unchanged; output written only on `done` |
| `ecp_provider.c` `dispatch_muladd` | secret terms never asked | secret term with scalar above one taken, image RNG | image RNG failure returns `MBEDTLS_ERR_ECP_RANDOM_FAILED` |
| `ecp_provider.c` `read_point` | `microzig_ecp_on_curve` on std `Fe` | on `p256-ct` (`ecp_checks.valid_affine`), done | same verdicts |
| `ecp_bridge.zig` `microzig_ecp_multiply`, `microzig_ecp_has_multiply` | std curve check; mode query | `p256-ct` check (`ecp_checks.valid_affine`), done; `has_multiply(0)` bound once a secret entry exists, done | — |
| `ecp_bridge.zig` `microzig_steps_double`, `_add`, `_normalize` | std curve check | `ecp_checks.valid_jacobian`, `valid_normalized` on `p256-ct`, done | same verdicts |
| `provider.zig` `Multiply` | `secret_max_us` null on ESP | from the record | meaning as ESP's `public_max_us` |
| `ecc_provider.zig` `run`, `deployed_run`, `kat_run`, `blinded_run` | `Rng` discarded; secret declined | `Rng` passed to `kat_run`; `blinded_run` serves a secret request on the blinded path with the request's `Rng`, wrapped with its status, done; `deployed_run` serves secret requests on the blinded path where the key's entry holds a secret cost and the image is not the KAT image, done | `rng_failed(status)` |
| `ecc_multiply.zig` `Whole.run`, `outcome_of` | `!public` → `unavailable` | `Whole.run_blinded` beside `run`: the bound revision checked before any draw, then the engine's blinded call; `BlindedOutcome.rng_failed` carries the status; both switches exhaustive; `run`'s `Outcome`, which the tally counts, unchanged, done | `Busy` only before acceptance |
| `ecc_binding.zig` `Entry`, `bind`, `record_error` | `{ chip, optimize, revision, public_max_us }`, one entry per key | adds `secret_max_us`; `record_error` refuses a zero secret cost and a secret cost under `.Debug`, done | one entry per key, one revision per entry, as today |
| `ecc_kat.zig` | `adapter_secret_declined`; `secret qualifies=false reason=no_blinding` | keeps `adapter_secret_declined`: the KAT image's own path stays the public one it qualifies, and its binding holds a test cost; the line reads `reason=qualify_image`. The gates, the feasibility modes and the secret qualification are `ecc_feasibility.zig`'s, done | Evidence |
| `selftest_ecc.zig` | known answers through `multiply` | adds `multiply_blinded` with a fixed test RNG and a failing RNG | — |
| BLE SMP `smp_hardware.zig`, `controller_p256.zig` | `ecc.multiply`, unblinded, `std.mem.eql`; the controller's hooks in every BLE image, their peer checked only inside `ecc.multiply` | `smp_p256.zig` over `multiply_blinded` with `random`; constant-time debug-key test and result check; the peer key checked by `hal.ecc.verify` on both entries; the hooks only with `hal.radio.ble_controller_p256`, `Declined` otherwise, done | all errors `CryptoFailed`; the opt-in hooks return `sm_key_err`, 0x12 for a peer key off the curve, or `-1` without key material; `Declined` returns `-1` |
| H2 clocks | panics on change while owned | unchanged rule | — |
| `hal.ecc` `multiply_blinded` | — | `p256_ct.Blinded` over the ESP engine adapter | engine errors after `begin` are faults and still run `end` |
| EFR32MG24 Secure Engine provider (Thread on the XIAO MG24) | public multiplication, `DH` and `CREATE_KEY` implemented and board-tested without `p256-ct`; secret multiplications not bound ([EFR32MG24 crypto](efr32mg24-crypto.md), Secret multiplications are not bound); `SMP_Crypto` gives the SE the private key | prospective, for secret service only: `p256_ct.Blinded` over its own engine adapter; the core for its checks; G1 on Cortex-M33; its own qualification per key, the point class included. Needs first a contract that admits the SE (that document's condition) and an answer to where `Q` lives, since `DH` returns its product | the engine contract above; its design names where `Q` lives and its on-chip counters |

## Prior art

- [nRF52840 CryptoCell CC310](nrf-cc310.md): the whole-multiply qualification this design copies
  (the five classes, 256 interleaved pairs per class, Welch's t at 4.5 after dudect, the provider t
  deciding, counted and timed passes, record entries per build key, the factor draw and its
  statuses). It differs in the blinding (the CC310 randomizes the projective point, which the ESP's
  affine input forbids) and in the software primitive: the CC310 path relies on std's `Fe` on
  Cortex-M4, which does not carry over to RV32. Its record shows why the whole call decides: a class
  failed on variable-time scalar import in Mbed TLS, fixed by constant-time `read_scalar`.
- `modules/openthread/src/ecp_provider.c`: constant-time `read_scalar` and `read_point`, the
  address-only generator test, candidate-then-commit, the one-term muladd composition; reused.
- Mbed TLS 3.6.8 (pinned): `mbedtls_ct_compiler_opaque` and `MBEDTLS_CT_ASM`
  (`library/constant_time_impl.h`), the model for `p256-ct`'s barrier; randomized Jacobian
  coordinates in the comb (`ecp.c:1679-1720`, only with `f_rng`, `:2076-2079`); muladd without an
  RNG (`mbedtls_ecp_muladd_restartable`, `ecp.c:2771`; its shortcuts `mbedtls_ecp_mul_shortcuts`,
  `ecp.c:2736-2760`); the constant-time inverse of the ECDSA nonce (`ecdsa.c:305`,
  `bignum_core.c`).
- `port/espressif/esp/src/cpus/esp_riscv.zig`: `mpcer`, `mpcmr`, `mpccr` CSR definitions, read
  today by `hal/sleep_h2.zig` and the 802.15.4 driver; the gates use them.
- [ESP design §9](esp-openthread.md#9-crypto-on-the-accelerators) and `ecc_kat.zig`: known answers,
  counted runs, the public qualification and its record entry. The secret work extends that image.
- ESP-IDF v6.1.1 (latest stable): `components/mbedtls/port/ecc/ecc_alt.c` replaces Mbed TLS's
  multiplication and ignores `f_rng`; `esp_ecc.c` enables the H2 security mode and sends the scalar
  as is. v6.2-beta1's `ecc_alt.c` is the same file; its `esp_ecc.c` adds `curve_from_len`. Only the
  default branch adds range checks of the scalar (`esp_ecc.c`), and its coordinate checks in
  `ecc_alt.c` use `mbedtls_mpi_cmp_*`, which is not constant time. None blinds. This design differs
  because §5 does not accept an engine mode in place of blinding, and the C6 has no such mode. The
  Secret policy's §5 amendment, which David decided on 2026-12-28, changes the first for
  `secure_only` only, on a chip and revision whose documentation specifies the mode (OpenThread §5
  and the one-call values).

## Shared patterns

- [OpenThread §5](openthread.md#5-one-hardware-crypto-provider): provider descriptor, failure
  classes, fault policy, record per build key, the amended muladd and RNG rules.
- [ESP design §10](esp-openthread.md#10-entropy): the TRNG behind the image RNG.
- [ESP32-H2 BLE controller](esp32-h2-ble.md): the ECC block's single owner shared with BLE SMP.

## Evidence

Gate G1 and the host tests of `p256-ct` and of the bridge's checks exist. The on-chip gates and the
feasibility image exist as the KAT image's two feasibility modes (`ecc_feasibility.zig`, with its
board-free rules in `ecc_feasibility_rules.zig`, built as `openthread_ecc_feasibility` and
`openthread_ecc_feasibility_f2` for the XIAO ESP32-C6). Their first run on a board, with 256 pairs
everywhere and F2 in the one image, is bench #17 (XIAO ESP32-C6): its noise sets the pair counts
below, and its Q-window probe found the C6 residue that release now zeroes. Bench #18 ran F2 at
those counts and bench #19 the `main` mode under G3's A/A rules, both on XIAO ESP32-C6. The
secret qualification exists as the KAT image's third mode, `qualify` (`openthread_ecc_qualify`
for the XIAO ESP32-C6 and the ESP32-H2, `openthread_ecc_qualify_secure` and
`openthread_ecc_qualify_secure_only` for the ESP32-H2). Bench #20 ran `openthread_ecc_qualify` on
a XIAO ESP32-C6 and `openthread_ecc_qualify_secure` on an ESP32-H2-Zero: the C6 qualified `blinded`,
and the H2 qualified neither of its configurations, because G3's control did not detect there
(Qualification, measured). Bench #24 ran `openthread_ecc_qualify_secure_only` on an ESP32-H2-Zero at
v1.2: every part `secure_only`'s verdict needs under Gates per path passed; the run's own verdict
line, printed under the earlier rule that required G3, failed on G3, whose Prepare t was at or over
the threshold, a result that bears on the H2's blinded configurations, whose path runs Prepare
(Secret policy, Values). The BLE SMP qualification and the host tests below still marked planned are
the plan the rest of the implementation's evidence follows.

- **Gate G1, disassembly (host, per commit).** Build an object with `-ffunction-sections` (each
  function in its own section, so every call is a relocation) from a root module at the image's
  optimize mode made of the core's callers, each calling the entry point it calls in the tree,
  which imports `p256-ct` as its own module at ReleaseFast, as images build it. Two roots exist:
  `p256-ct`'s `gate/callers.zig` (`Blinded` over an engine adapter whose registers are extern
  functions, and the curve and debug-key checks the SMP adapter makes) and
  `modules/openthread`'s `test/g1_bridge.zig` over the bridge's checks in `src/ecp_checks.zig`.
  The HAL's `multiply_blinded` and the SMP's checks join through their own packages' roots when
  they exist (planned). Targets: the
  ESP target (`-target riscv32-freestanding-eabi -mcpu=generic_rv32+m+a+c+zicsr+zifencei`,
  `esp_rv32imac_target`), the nRF52 target (`-target thumb-freestanding-eabihf
  -mcpu=cortex_m4+vfp4d16sp`, `nrf52_target` in `port/nordic/nrf5x/build.zig`) and the EFR32MG24
  target (`-target thumb-freestanding-eabihf -mcpu=cortex_m33+fp_armv8d16sp`,
  `port/silabs/efr32/build.zig`), each under ReleaseSmall, ReleaseFast and ReleaseSafe images.
  Disassemble with relocations (`llvm-objdump -d -r`, with the build's floating-point features
  as `--mattr`, without which it prints the Cortex-M33 target's VFP instructions as
  `<unknown>`), from an LLVM major version G1's parsing is tested against (18 and 21; any other
  fails the gate). With `-ffunction-sections` every function starts its own section, so G1
  attributes code by section: a symbol inside a section that is not an assembler label, or code
  outside a function, fails the gate. A function is the core's when its section is one of
  `ct.zig`'s (`.text.ct.` or `.text..Lct.` and the function's qualified name, after any LLVM
  hotness prefix), whatever its symbol is called, or when its symbol carries the `ct.` prefix: a
  core function exported under a name of its own is gated like any other.

  Threat model: G1 checks compiler output. It is there to catch the compiler introducing a
  secret-dependent branch, table, jump or call into code whose source has none. Hand-written asm
  is out of the object check's scope and is refused at the source. Before any build, G1 reads
  every file below the package's `src/`, subdirectories included, and fails when one is not Zig
  source (an assembly or C file), imports anything but `std`, `builtin` and Zig files inside
  `src/`, uses `@cImport`, places code with `linksection` or exports it to a named section (code
  outside the sections G1 gates by: any `section` or `linksection` field, spelled `.section`, as
  a quoted identifier such as `.@"section"`, or as `@field`'s name; a quoted name it cannot decode
  and an `@field` whose name is not one string literal are refused too), or holds `asm` anywhere
  but the mask barrier (`barrier` in `ct.zig`), top-level `comptime` asm included; when the
  barrier holds more than one, or one that is not exactly `asm volatile ("" : [y] "+r" (y), );`,
  whitespace aside (an empty template emits no instruction, and no other operand or constraint
  is allowed); and when the package's
  `build.zig` adds an assembly, C, object or library input to a module (`addAssemblyFile`,
  `addCSourceFile`, `addObjectFile`, `linkLibrary` and the like). Comments and string literals
  are not code to this check. Rules that rest on the compiler following the ABI are named as
  such below; they do not hold for asm.

  G1 reads instructions through an allowlist, one table per ISA (RV32IMAC; Thumb-2 for
  Cortex-M4 and Cortex-M33, VFP included). Each entry gives every register the instruction reads
  and writes, implicit ones and every destination included (the second destination of
  `umull`, `smull`, `umlal`, `smlal` and its halfword forms, `umaal`, `smlald`, `smlsld`; both
  core registers of `vmov Rt, Rt2, Sm, Sm1`), each memory access and how its address is formed,
  and its effect on `sp` and `pc`. A `d` register is the pair of `s` registers it aliases. The
  condition flags are registers: flag-setting forms write N, Z, C and V, and `adc`, `sbc`, `rrx`,
  `sel` (GE), `mrs apsr`, every conditional form and `it` read them. The compiler saves and
  restores the carry in the core with `mrs Rd, apsr` and `msr apsr_nzcvq, Rn`, so those two are in
  the table, with flag semantics. An instruction or operand form the table does not have is
  unparsed and fails the gate in a core function and in every function on the scrub's chain;
  there is no generic fallback. That covers `msr` to anything but the APSR flags (`control`,
  `basepri`, `psp`, ...), `mrs` of anything but the APSR, RISC-V division, CSR and atomic
  instructions, and any write to `sp` outside the counted forms. In the core's functions, fail
  on:
  - a conditional branch (RISC-V `beq`…`bgeu` and their pseudo and compressed forms; Thumb
    `b<cond>` with or without `.w`/`.n`, `cbz`, `cbnz`), a local jump (`b` or `j` without a
    relocation), a call without a relocation;
  - a Thumb `it` block of any shape;
  - a jump or call through a register that is not a return or a relocated call (RISC-V `jr`/`jalr`
    other than the one of a relocated `auipc` pair; Thumb `blx` to any register, `bx` to a
    register other than `lr`, data processing that writes `pc`, a load into `pc` other than a
    pop, `tbb`, `tbh`). G1 resolves no register target: a call through a literal-pool address or
    into an outlined function fails, which is why the module is built at ReleaseFast
    (Constant-time primitive). A return (RISC-V `ret`, `jr ra`; Thumb `bx lr`, `mov pc, lr`,
    `pop` or `ldm sp!` with `pc`, `ldr pc, [sp], #4`) and a tail call (a jump relocation: Thumb
    `b` or `b.w`, RISC-V `j`, or the `jr` of a relocated `auipc` pair) count as such a jump unless they
    provably go to the return address the function was entered with, with `sp` back at its entry
    value (the taint pass below);
  - a call relocation to a double-underscore symbol or to `memcpy`, `memset`, `memmove`;
  - a reference to a function outside the core (an outlined sequence, a caller's code), or a
    call to a symbol the object does not define;
  - indexed memory: a load or store whose address register, or Thumb index register, holds a value
    derived from data. A taint pass over the function's code in order, exact because a function
    that passes the branch and local-jump rules is one basic block. Clean at entry: `sp`, `pc`,
    the RISC-V `zero`, `gp` and `tp`, and the argument registers (every core function takes
    pointers and returns a mask); everything else, the flags included, is data. Constants (`lui`,
    `auipc`, `li`, `movw`, `mov #imm`, literal-pool loads) are clean, a register copied or offset
    by an immediate from a clean one is clean, a load is clean only when it reloads a
    4-byte-aligned stack slot of the function's own frame that a clean register was stored to
    (slots tracked through every register holding `sp + c`), and any other result, a flag
    included, is dirty when any register or flag it reads is; a conditional write keeps a dirty
    destination dirty. So a borrow that reaches a table index through the carry flag (`subs`,
    `sbcs`) is data. A spilled pointer the pass cannot follow fails the gate. A call or tail call
    counts too when an argument register the callee reads is not clean: the callee takes it as a
    pointer (every core function takes pointers), so it is an address formed from data. The
    registers checked are those the callee's code reads before writing them, through its own
    calls and tail calls, and every argument register when the callee is not in the listing or is
    on a recursive chain;
  - an argument register read as data rather than used as an address: by an instruction
    computing a new value from it, by a copy or immediate offset of it that writes or may write a
    condition flag (`movs`, `adds`, `subs`: the flags are then a function of the value it holds),
    as an index register, or stored anywhere but a slot of the frame. That is a pointer argument
    the optimizer promoted to the value it points at; a plain copy or offset of it, and a store of
    it to the frame, keep it a pointer.

  Calls rest on compiler ABI: a call dirties the caller-saved registers and the flags, and writes
  the caller's frame only through the frame pointers that reached it, each by at most 32 bytes
  (the Constant-time primitive's pointer rule), so it dirties the 32 bytes behind each escaped
  frame pointer and unmarks nothing else. G1 does not check that a callee keeps to this, and asm
  need not; that is the source check's reason. A callee writing its caller's saved return
  address through a pointer it was not given is the case this leaves out.

  The same pass follows the return address. `lr` or `ra` holds it at entry; a register copy keeps
  it; a 4-byte-aligned word store of it into the frame marks the slot, and a load from a marked
  slot restores it. A slot is unmarked once `sp` has been above it (an exception may overwrite
  it), by a store into it, and by a call that may write it through an escaped frame pointer; a
  call clobbers `lr` and `ra`. A store the pass cannot place inside the function's own frame at
  a known 4-byte-aligned slot unmarks every slot: a misaligned word store, a narrower store
  crossing a slot boundary, a store at or above the entry `sp`, a store through a register that is neither `sp`-based nor an argument pointer, and
  a store through an argument pointer with a register offset. A store through an argument
  pointer at an immediate offset writes the caller's memory and unmarks nothing (compiler ABI, as
  for calls).

  Over the whole object, fail on a function outside the core that refers by any relocation, a call
  or an address, to a core function other than an entry point (an inlined body), on an entry point
  with no symbol, on a listed caller with no relocation to the entry point it must call, and on
  the scrub: the deepest call chain below the scrub's caller, over its other callees, plus the
  trap-entry margin, needing more than the scrub function writes without a gap below its entry `sp`, a recursive chain, or a write to `sp` that G1 cannot prove
  to be a constant adjustment of `sp` itself, in a core function or in any function on the
  scrub's chain (its caller, the scrub function and every function the caller reaches). `sp`
  copied from or computed in another register, or loaded, is such a write, a frame-pointer
  restore included. The deepest chain is the largest sum of frame sizes along a path of the call
  graph, a frame being every `sp` decrement in the function (RISC-V `addi sp, sp, −N`; Thumb
  `push`, `vpush`, `sub sp`, `add sp` of a negative immediate, `stmdb`/`vstmdb`/`ldmdb` with `sp!`, a load
  or store with a negative writeback on `sp`), the edges being relocations to functions, address
  references included. G1 prints it with its chain, per target and image mode. The written
  bytes come from running the scrub function's code over its listing: it takes no input, so every
  value it computes is a constant or `sp` plus a constant and every branch it takes is decided; a
  scrub whose code G1 cannot follow this way fails. Its frame can be larger than what it writes
  (a frame pointer's slot, a buffer it fills only in part), so the frame does not count.
  `p256-ct`'s `build.zig` declares the module without frame pointers, and G1 builds it so: on
  RV32 with a frame pointer, the compiler leaves a word between the scrub's saved registers and
  its buffer that the scrub does not write. G1 takes the module's root and options from that
  declaration (`add_g1` passes them), and fails when it leaves `omit_frame_pointer` out (the
  module then inherits the image's setting, which G1 does not see) or sets an option G1 has no
  flag for.

  What G1 cannot see: a timing difference inside an instruction (a multiply whose latency depends
  on its operands), code outside the core handling a secret (review, Invariants), the pointer
  rule its indexed-memory pass and its call rule assume (review of the core's signatures), and a
  callee that breaks the ABI (out of scope with asm, above).

  Positive controls in the same run, each of which must fail for its named reason or the check is
  broken. Module options: the declaration without `omit_frame_pointer`, with an option G1 has no
  flag for, and with a root outside `src/` (each refused before any build). Source: the core with
  an added asm block, the barrier's template set to `nop`, the barrier with an extra `"{sp}"`
  input (not the barrier's exact statement), and the module copies the asm controls below are
  built from (asm outside the barrier); asm in a file in a subdirectory of `src/` that the core
  imports, and top-level `comptime` asm (asm outside the barrier); an import of a file outside the package; a C import; an assembly file beside the
  source (not Zig source); a function with a `linksection`; an export to a named section with
  the field spelled `.section`, `.@"section"`, `.@"sec\x74ion"` and set through `@field`; and a
  `build.zig` adding an assembly file and one adding a C source (an input G1 does not see).
  Compiled Zig: the design with `p256-ct` built with frame pointers, on RV32 (scrub short);
  std's `Scalar.invert`/`mul` and `Fe` operations on RV32 (conditional branches); the core at the
  image's mode in the Thumb ReleaseSmall builds (register-indirect calls, outlined code); the core
  with the barrier on the finished mask only, on Thumb (`it` blocks); the core with its entry
  points as plain `pub fn` on every target and image mode (an inlined entry body, missing entry
  symbols); a call through a function-pointer table added to the core, on every target
  (register-indirect jump: RV32 `jalr`, Thumb `blx`); a `switch` on a data byte added to the core
  (a table load, or the promoted argument); a stack array indexed by a data byte (indexed memory);
  the borrow of a 64-bit subtraction indexing a two-entry volatile stack table, which on Thumb
  reaches the index through the carry flag (indexed memory); a pointer argument the optimizer
  promotes to the limb it points at, whose borrow less 5 indexes such a table (on Thumb through
  the carry flag of a `subs` of the argument register: the promoted argument; on RV32 and in
  ReleaseSmall images, where the code differs, the promoted argument or indexed memory); a core
  function passing a pointer chosen by a data bit, an element of a stack table, to another core
  function, by a call and by a tail call into a global table (indexed memory); a function of
  `ct.zig` exported under its own name, with a loop on data (conditional branches); the driver's
  scrub cut to 256 bytes, its buffer kept at full size with its loop writing only 256 bytes, and
  its loop skipping one word near the top of its buffer (scrub short); a call from the core to a
  symbol the object does not define (foreign reference). Asm in a copy of the core, each
  breaking one rule G1 claims for compiler output, built without frame pointers as the module
  is, so that no compiler frame around the asm makes its return fail on `sp` alone in
  ReleaseFast and ReleaseSafe images: on
  Thumb, jumps written as `add pc`, `mov pc` and `ldr pc` (register-indirect jump); returns
  through `lr` or `ra` loaded from data, through the saved return-address slot after a store of
  data over it, after a store of data at or above the entry `sp`, after a misaligned word store
  over the slot, after a halfword store crossing into it, and after a store the pass cannot place (register-indirect jump); a tail call to
  another core function with `lr` or `ra` loaded from data (register-indirect jump; its target is
  exported under a fixed name so that the control resolves in ReleaseSmall images, which name the
  core's other symbols `.Lct.*`); on Thumb, a long multiply-accumulate writing data into its
  second destination, used as `lr` for a return (register-indirect jump) and as an index
  (indexed memory), and `vmov r2, lr, s0, s1` before a return (register-indirect jump); on Thumb,
  `msr control` with its value set by a `mov`, and `mrs` of `control` on its own (unparsed, each
  by that one instruction); on Thumb, `movs` of an argument register, its flags read into an index
  by `mrs apsr` where the target has DSP (the promoted argument); `sp` moved by a register in the core and in the driver's draw, `sp`
  lowered through a register copy in the core, and on RV32 `sp` set from another register plus a
  constant in the core (unparsed stack adjustment). Listings: the design listing with a function
  header inserted inside a core function (unparsed listing); the inlinable listings with every
  relocation from outside the core to a core internal rewritten as an address relocation (an
  inlined body found by an address reference), and a caller and the core cut from the
  ReleaseSmall inlinable listing, its calls to core internals removed on Thumb (leaving the
  compiler's literal-pool address words) and rewritten as addresses on RV32 (the same). Every
  control runs on each target it names under all three image modes. The gate
  is a script in `p256-ct`'s tests, run by its `zig build test` with the controls and by
  `modules/openthread`'s over the bridge's checks; the ports' tests will run it over their callers
  (planned).
- **Gate G2, on-chip control flow (C6 and H2).** In the KAT image, with interrupts masked, read
  `mpccr` around Prepare and around the curve check, counting one event per pass: `BRANCH_TAKEN`,
  then `INST`, then `LOAD`, then `STORE` (`mpcer`, C6/H2 TRM v1.2 Register 1.22; one counter,
  Register 1.24). Fixed `k` against random `k`, and fixed against random `r`, 256 interleaved pairs
  each: every count must be identical across all samples (the interval is noise-free), in each
  optimize mode the record would bind. Around the curve check the series is a fixed point against
  random points. Positive control: one branch on a bit of `k` inside the counted interval, right
  after Prepare, must fail. This replaces the first design's control, a test build with the branch
  added to Prepare itself: Prepare is in `p256-ct`, whose one copy in the image is the code G1
  gates and G2 counts, so a branch added there would need a second image or a second copy of the
  core, neither of which is the code measured. The counter counts every event between the two
  reads of `mpccr`, so a branch right after Prepare inside the interval changes the counts as one
  inside Prepare would: the control still shows that one secret-dependent branch in the interval
  fails the gate.
- **Gate G3, low-noise Prepare timing.** The same interval timed in `CYCLE` events with interrupts
  masked, fixed against random `k`, Welch's t (first and second order), over `g3_pairs` interleaved
  pairs, each side's order drawn at random per pair and each pair after one untimed warm-up pass
  of Prepare on fresh inputs, so that neither side pays for fetching the core again after the
  console's read between pairs. The moments stream (Pébay's one-pass update of the central moments
  up to the fourth), so the second order needs no stored samples. Positive control: a
  `k`-dependent delay of a few cycles after Prepare must reach |t| ≥ 4.5; the run sweeps the delay,
  doubling it, and prints the smallest delay detected and the cycles it added; it passes when that
  delay added 16 cycles or fewer. Two changes from the first design, which asked for a build with
  a delay of a few cycles and printed the smallest delay detected without a bound. The delay is
  added after Prepare in the same image, for the reason G2's control gives. And "a few cycles"
  becomes a bound the control is judged by: without one, a control detected only at a large delay
  would still pass, while G3 then cannot see a difference of a few cycles, which is what it is for.
  16 cycles is this design's reading of "a few"; the bound applies to the cycles the step added as
  measured on the chip, since the delay's own call and loop add cycles beyond the requested
  count (bench #17 measured 4, 9, 9, 13, 21, 37 and 69 cycles for requests of 1 to 64, 3 to 7
  over each request; that the call and the loop's counter reads make that excess is a reading of
  those figures, not measured apart).

  Pair count. Bench #17 ran 256 pairs and detected only at 69 cycles, so the bound failed while
  G3 itself passed. A control adds `δ` when bit 0 of `k` is set: always on the fixed side (`k` has
  bit 0 set), on about half of the random side, so the means differ by `δ/2`. The first design
  chose the pair count from a fit that took each control step's t to vary by 1 about its
  expectation. G3's noise does not behave that way. Bench #17's base was flat, by inference: the
  fixed side's 256 samples all 667,458 cycles, and the random side's too but one at 668,582. The
  run printed no count or spread for the base, only `t1=-1.00 t2=-1.00 fixed_max_cycles=667458
  random_max_cycles=668582` and, over the same 512 samples, `cost prepare n=512
  mean_cycles=667460`. Against a flat side, `j` long samples of 1,124 cycles among 256 give
  |t1| = `sqrt(j·255/(256 − j))`: exactly 1 for `j = 1`, 1.417 for `j = 2`. One long sample in
  512 gives a mean of 667,458 + 1,124/512 ≈ 667,460.2, which the image's integer mean floors to
  667,460; two would give 667,462. So the base's spread came, as far as its figures show, from
  rare long samples, and a t over such samples varies by far more than 1.
  `scripts/ecc_feasibility_power.py` simulates that model, flat samples plus 1,124 cycles with
  probability `q` per sample, and prints three findings.
  - At bench #17's inferred rate (`q` = 1/512) and 256 pairs, each step's raw t1 has a simulated
    standard deviation of 4.9 to 7.6, so the unit-variance fit does not hold.
  - The outlier rates under which bench #17's runs are likely span `q` = 1/108 to 1/512. The fit
    joins the seven control steps (only 69 cycles detected) and the base series' count as
    inferred above, one long sample in 512, as a binomial term.
  - Over that span, at 16,640 pairs, the raw t detects 9 cycles with probability 0.24 to 1.000.

  The script also prints that the cropped t detects 4 cycles and more in every simulated series.
  That follows from the model's construction, not from bench #17: the model's crop drops exactly
  its long samples, so its cropped sides are flat but for the delay's coin.

  So bench #17 supports no power figure for the raw statistic at 9 cycles, and the design claims
  none. `g3_pairs` stays at 16,640, the count the first fit gave. Bench #18 run A detected its
  first step (4 cycles) in both statistics at that count. The target (16 cycles) and the threshold
  (4.5) are unchanged.

  Cropped statistic (dudect: Reparaz, Balasch and Verbauwhede, "Dude, is my code constant time?",
  DATE 2017: the post-processing step, cropping at a percentile). Beside the raw t, the image
  computes the same t over only the samples at or below the 90th percentile of the series' first 256
  pairs, both sides pooled. A sample equal to the threshold is kept, so a side whose samples are all
  equal keeps them all. The crop drops the rare long samples that an event outside Prepare adds,
  such as bench #17's one outlier (inferred, Pair count), which set most of its noise. There is one
  percentile, set before the run. The base line prints each side's kept count (`cropped_fixed_n`,
  `cropped_random_n`, each out of `g3_pairs`) and the threshold (`crop_cycles`).

  Degenerate orders. When both sides of an order have no spread, Welch's t is 0/0. The rules then
  compare the means exactly: equal means pass and unequal means detect. The line prints
  `<name>_degenerate=true <name>_means_equal=<bool>` in place of a t. The second order (the
  centred squares) is handled the same way. A side without spread against a side with spread is
  not degenerate: its t is finite, and large when the means differ.

  A/A steps. A control step adds its delay when bit 0 of the pass's `k` is set: on every fixed
  pass, and on about half of the random ones. A control step that detects in a statistic for the
  first time, within the bound, is followed by an A/A step at the same delay over `g3_pairs`
  pairs. The A/A step runs the control's whole path: Prepare on the side's own `k`, then the same
  delay function, which loads its key, branches on bit 0 and spins `delay` cycles when the bit is
  set. Only the key differs. It is a copy of `k` whose bit 0 is a coin drawn for each pass, built
  before the timed interval, as the control step's copy of `k` is. Both sides then spin on about
  half their passes. So the A/A step's sides differ in `k`, as a control step's do, but not in how
  often they spin. Each A/A step prints its own line (`ESPECC g3_aa`), and the sweep's summary line
  prints how many ran (`aa_steps`), the delay of one that detected (`aa_failed_delay_cycles`) and
  the verdict (`aa_passes`).

  Why a coin, and not two sides of one class. With both sides drawn from one class, the sides
  differ only in their label. Every cost of the control path, `k`-dependent or not, then falls on
  both sides alike, and the step passes whether or not the path costs one class more than the
  other. Keyed to a coin, the sides keep the control's classes (the fixed `k` against random ones)
  and every instruction of the control's interval, the spin included. They lose only the delay's
  dependence on the class. A detection then means that the control path costs a class something
  besides the delay it was asked to add, which is hypothesis 2 below. A pass means that the control
  step's difference comes from the class-keyed delay.

  What no A/A step sees. The delay's branch is part of what the control injects. On the fixed side
  it always goes one way, on the random side either way, so the pattern of its directions differs
  between the sides only in a control step. An A/A step that kept the branch keyed to the class
  would no longer be a null. `injected_cycles` does not cover that pattern either. Outside the
  series it counts eight passes of Prepare and the delay on `gate_k` with bit 0 set, alternating
  with eight with it cleared, and keeps the least difference (Rules below): the cost of a pass that
  takes the branch and spins against one that does not, under a strict alternation. It does not
  measure what the branch costs when one side always takes it and the other takes it at random.
  The C6 TRM v1.2 §1.2 (Features) lists a "Branch target buffer (BTB) with static branch
  prediction" in the HP CPU and gives no cycle cost for a taken, not-taken or mispredicted branch
  or a BTB miss, so whether that cost depends on the pattern is not documented. That residual is
  not measured.

  Stats lines. The image prints an `ESPECC g3_stats` line for the base series, each control step
  and each A/A step, raw and cropped. Each line gives each side's count, minimum, maximum, mean
  and variance, so that a t can be read against the spread that made it.

  Rules, set before bench #19:
  - The base series passes only when the raw and the cropped t are under 4.5 in both orders. A
    degenerate order passes only when its means are equal.
  - A control step that detects in a statistic for the first time, having added at most 16 cycles,
    is followed by an A/A step at its delay. The A/A step passes on the base's terms, raw and
    cropped. The detection counts only when it passed.
  - An A/A step that detects voids the sweep: the sweep ends and neither statistic passes. The A/A
    verdict needs at least one A/A step, and none that detected.
  - What a step added (`injected_cycles`) is the least `with − without` over eight tries, leaving
    out tries that measured less with the delay than without. When every try did, the line prints
    0 with `injected_saturated=true`, and the step's detection is not kept.
  - The control passes for a statistic when it first detects at a step that added at most 16
    cycles, and that step's A/A step passed.
  - The sweep doubles the delay from 1. It ends once both statistics have detected, or after the
    first step that added more than 16 cycles (no later detection could pass), or at 64.

  Bench #18 run A. The first control step (4 cycles injected, 16,640 pairs) gave t1 = 112.34,
  cropped t1 = 129.84 and cropped t2 = −9,844.91. The first fit expected t ≈ 2.7 to 3.6. Two
  hypotheses could explain the gap, and the run's own figures bear on each differently.

  Hypothesis 1: the noise collapsed after the warm-up pass. The control step had no long samples,
  and the cropped series had a flat base.
  - Measured: the t values above. In the base series, the cropped t1 and t2 both printed 0.00, which
    is what the image's 0/0 guard printed when both sides were flat. The base kept
    `cropped_n=16357/16368` (fixed/random) of 16,640 samples a side at or below the crop threshold
    of 667,028 cycles, so 283 fixed and 272 random samples lay above it, about 1.7% of the base's
    samples, with a maximum of 668,385 on both sides. The base's mean was 667,039 cycles (F3's
    Prepare figure, which takes the base series' samples), 11 above the threshold.
  - Inferred: run A printed no variances, so the following rests on the t values alone.
    - With means differing by `δ/2`, the two sides' variances sum to `n·(δ/2)²/t²`. That is 5.27
      cycles² raw and 3.95 cropped, where the delay's own coin accounts for 4 (`δ²/4` on the
      random side). So the cropped series had no base spread beyond the delay.
    - The raw series had 1.27 cycles² beyond the delay. One long sample of bench #17's size would
      add about 1,124²/16,640 ≈ 76, so the step had none.
    - A flat base whose random side is delayed on a share `p` gives cropped t1 =
      `sqrt(n(1−p)/p)` and t2 = `−sqrt(n·p(1−p))/|1−2p|`, neither of which depends on `δ`.
      Cropped t1 gives p = 0.4967, and cropped t2 gives 0.4967 or 0.5033. One p fits both
      figures, as a flat base predicts.
  - Derived, by arithmetic on the printed figures above: the base's bulk sat at the crop threshold.
    The kept samples are at most 667,028 cycles and those above it at most 668,385, so a mean of
    667,039 puts the kept samples' mean between 667,016 and 667,028, and the excursions' mean at
    least about 660 cycles above the threshold. Run A printed no minimum.

  Hypothesis 1 explains the size of t without any difference between the control and the base.

  Hypothesis 2: the control differs from the measured interval by more than the injected delay.
  Run A cannot settle this, because it had no A/A step. Bench #19's A/A steps test it: an A/A step
  that detects at a detecting step's delay means that the control path costs a class more than
  the delay, and the sweep's verdict is void. One that passes leaves the delay's own branch under
  the control step's patterns, which is not measured (What no A/A step sees, above).

  Why cropped t2 is −9,844.91. Under a flat base, the random side's samples take two values, base
  and base + `δ`. Their centred squares are `((1−p)δ)²` and `(pδ)²`, which are nearly equal when p
  is near 1/2, so the random side's second-order variance almost vanishes and t2 grows as
  `1/|1−2p|`. The fixed side is flat, so its centred squares are all 0. The figure measures how
  close p came to 1/2, not the size of a leak. Its sign says that the random side's mean square is
  the larger. This reading is inferred, from the formula and the p that cropped t1 gives.

  G3, measured on XIAO ESP32-C6, bench #19: passed, under the rules above, in one complete run of
  the `main` mode with every part passing.
  - Base series, 16,640 pairs: t1 = −0.01 and t2 = −0.02 raw. The cropped series was degenerate
    with equal means, so it passed as the rules allow.
  - Delay 1 (4 cycles injected): raw t1 = 3.62, t2 = 1.11, so raw did not detect; cropped t1 =
    128.69 detected. Its A/A step did not detect, raw or cropped: t1 = −0.04, t2 = −0.02, cropped
    0.01 and −0.01.
  - Delay 2 (9 cycles injected): raw t1 = 5.16 detected, and cropped (127.23) detected too. Its
    A/A step did not detect, raw or cropped: t1 = 1.43, t2 = 1.31, cropped 1.72 and 0.01.
  - The control therefore detected 9 cycles raw and 4 cropped ("9 raw, 4 cropped"), both within
    the 16-cycle bound, and both A/A steps passed. At those delays the A/A steps saw no cost on the
    control path beyond the injected delay, so Hypothesis 2 does not hold there. The delay's own
    branch under the control step's patterns stays unmeasured (What no A/A step sees, above).

  Pass order. A pair's two timed passes run back to back. Both sides' inputs and delay keys come
  first, then the warm-up pass, an untimed pass of the same call on fresh inputs, as the last thing
  before the first timed pass, so that each timed pass follows a pass of its own call whichever side
  is timed first. The samples are kept, streamed into the moments and added to F3's Prepare figure
  only after the second (`rules.run_pairs`; its host tests log a fake series' calls and fail unless
  each pair runs its prepare, one warm-up, its two passes and its record, in that order, and unless
  a failed warm-up ends the series before the pair's passes). The base series, the control steps and
  the A/A steps all take this order, as do F1, F2 and the F2 control (F, below), and the one-call
  configurations' F1, each path of a pair as its own timed pair (`rules.TwoPaths`; Secret policy,
  Qualification per value). The rules above, the threshold, the 16-cycle bound, the crop and the
  pair count are unchanged: only where the series' bookkeeping runs has moved.

  Why the first order was wrong. It streamed each sample as it was taken, so the moment update of
  the first sample, soft-float `Sides.add`, ran between the pair's two passes. Bench #23 ran, on the
  ESP32-H2-Zero (v1.2) of bench #20, a diagnostic image that times G3's base and control series in
  several orders and cache settings, 1,024 pairs a series, two rounds each, and reads the cache's
  miss counters on every pass. Its figures for the later samples (those after the 256 stored
  pairs), with q16 the share within 16 cycles of the series' least count:
  - G3's order (`as_is`, base): first passes q16 0.991 and 0.992, second passes 0.000 in both
    rounds; a mean of 12,748 and 12,907 cycles above the least count, 516.7 and 516.5 misses per
    pass.
  - Streaming after the pair's second pass (`after_pair`, the order above): q16 0.988 in both
    rounds, second passes 0.984; a mean of 91 cycles above the least count, 12.7 misses per pass.
  - No streaming at all (`stored`): q16 0.663 and 0.656. Autoload off (`no_autoload`): q16 0.496
    in both rounds, as `as_is`. Prepare's lines locked in the cache (`locked`): worse, a mean of
    15,275 and 15,004 cycles above the least count.

  The reading, inferred from those figures and not measured apart: the moment update between the
  passes evicts Prepare from the H2's cache, so the second pass fetches it again. The spread was a
  flaw of the measurement, not of the engine or of Prepare. Bench #23's own rules do not establish
  that cause. They judge each series' later samples against its stored ones, and need the stored
  samples at q16 0.90 or more (bench #20's H2 level) to have a reference. In G3's order the stored
  samples reached only 0.676 and 0.695 (of the base series, only `cold`'s, every pass a miss,
  reached 0.90), so the rules called `as_is` "no reference" in both rounds rather than spread.
  Bench #20's spread was therefore not reproduced on the rules' terms; the rules that would
  attribute a cause (R1 to R4) were not applied, and the figures above are their descriptive
  output (R6). Two figures stay unexplained by this run: the base series' stored samples sit
  between q16 0.26 and 0.79 in every warm order, and streaming after the pair gives a higher q16
  (0.988) than no streaming at all (0.66).

  The first of those bears on the crop. In `after_pair`, the order G3 now takes, the base series'
  stored samples had q16 0.766 and 0.623 in its two rounds against 0.988 for its later samples.
  G3's crop threshold is the 90th percentile of the first 256 pairs, which are those stored
  samples, so with fewer than 90% of them within 16 cycles of the least count the threshold may
  land in the spread region, above the samples it is meant to keep alone. Bench #23 did not print
  a crop threshold, so whether it does on the H2 in the new order is open: a bench question for
  the H2's run in the new order, which prints its `crop_cycles` beside the series' least sample.

  F2 and its control take the same order (F, below), each pair after a warm-up pass:
  - F2: each side has a counted pass and then its timed pass. The warm-up, one timed pass of a
    fresh scalar in the pair's configuration, comes last before the first side's counted pass, so
    that both sides' counted passes follow a timed pass, and each side's timed pass follows its
    own counted pass. Without it the first side's counted pass followed the previous pair's
    record and the pair's draws, and the second side's the first side's timed pass, so the inner
    figure's cache state depended on the side order.
  - F2 control: both sides' terms and a warm-up term of a fresh scalar are loaded before the pair,
    and the warm-up term's timed pass, untimed, runs last before the first timed pass, so that
    both timed passes follow a timed pass. Without it the first timed pass followed the previous
    pair's record (two soft-float `Stream.add`s, the code bench #23 shows evicting Prepare on the
    H2) and the second the first, a cold-or-warm term in the first timed side that F2's base
    series did not have.

  What this means for bench #20. Its runs measured G3 in the first order, and F2 and its control
  in the order before these warm-ups. Each part's verdict on the XIAO ESP32-C6 `blinded`, inferred
  from bench #20's figures and the orders' code, not measured in the new order:
  - G3: stands, no rerun. The flaw shows as second passes above the least count. The C6's base
    series had 16,639 of 16,640 samples on each side at its least count, 667,028 cycles
    (`cropped_fixed_n=16639 cropped_random_n=16639`, the cropped sides' minimum and maximum both
    667,028), and its control detected the first step, 4 cycles injected, in both statistics with
    its A/A step passing. With at most one sample a side above the least count, the first order
    cost the C6 no measurable sensitivity. The new order takes code out from between the passes
    and adds none, so it cannot add noise there either.
  - F2: stands, no rerun. Its gate is the provider t of the timed passes. In bench #20's order each
    side's timed pass followed its own counted pass, as in the new order; what changed is what
    precedes the counted passes, which feed only the printed inner t. Every class passed, with
    |t1| at most 1.56 and |t2| at most 1.62.
  - F2 control: rerun in the new order in bench #25 and again in bench #26 (Qualification,
    measured, bench #26). In bench #20's order each timed pass followed a `Stream.add` and a term
    load; in the new order each follows a timed pass. That changes the noise both sides' samples carry,
    in a direction bench #20 cannot tell. The control met its target only at the target: 2,048
    cycles gave t1 2.87, 4,096 cycles 6.90.

  On the ESP32-H2, its G3 control failure was measured in the first order, which bench #23 shows
  leaves the H2's second passes cold. Bench #26 ran the H2's gates and its F2 controls in the new
  order (Qualification, measured, bench #26).
- **F, C6 feasibility image, first.** Modes of the ESP ECC KAT image for the ESP32-C6, before any
  binding work, in ReleaseSmall. Two images, because F2 at the pair count below takes longer than
  everything else together: `openthread_ecc_feasibility` (mode `main`: G2, G3, F1, F3 and the
  Q-window wipe check) and `openthread_ecc_feasibility_f2` (mode `f2`: F2 and its control). Both
  run on one board; feasibility needs both to pass.
  - F0: G1, G2 and G3 pass, with their positive controls failing as they must.
  - F1, the unblinded engine: `hal.ecc.multiply` timed in cycles, the CC310 classes against random
    scalars on one point (scalar 2 in place of scalar 1), and the point class, 256 pairs each,
    each pair after an untimed warm-up multiplication of a fresh scalar (G3, Pass order).
    Expected to fail; if every class passes, the harness cannot see a known variable latency and
    F2 proves nothing.
  - F2, the blinded prototype through the whole `mbedtls_ecp_mul` call with the image's deployed
    RNG: the five classes, `f2_pairs` interleaved pairs each, first-order and second-order
    (dudect's centred squares) provider t, inner t of the HAL call beside it. Each sample has a
    counted pass (the wrapper counts the requests and times the inner call) and a timed pass, and
    their products must be equal; both products of one pair in `f2_software_every` (16) are also
    compared with Mbed TLS software, which takes several times as long as both passes, so the timed
    pass's correctness is checked on every sample and against software on a sixteenth of them.
    The moments stream, as G3's, and in G3's pass order: a warm-up pass before the pair's first
    side, and the software check and the streaming after its second side (G3, Pass order).
  - F2 positive control: on the `scalar_one` class, whose fixed side always has the delay's bit
    set, a known `k`-dependent delay after the blinded call in the timed pass, swept by doubling,
    `f2_pairs` pairs per step. Both sides' terms and a warm-up term of a fresh scalar are loaded
    before the pair, the warm-up term's timed pass runs untimed just before the pair's two timed
    passes, which run back to back, and the samples are streamed after them (G3, Pass order). It
    runs on one class because the delay is keyed on bit 0 of `k`: on
    `scalar_one` the fixed side (`k = 1`) always takes it and the random side about half the time,
    the same known difference at every step, while the fixed side of `scalar_n_minus_one` and
    `low_weight` never takes it. Target, set before bench #18 from bench #17's noise and the run
    time, not from F1's leaks: the control passes when its smallest detected delay is at most
    `f2_control_target_cycles = 4,096` cycles. Derivation: with `V` the sum of the two sides'
    base variances, the first-order t after `n` pairs is expected at
    `E[t] = (δ/2) / sqrt((V + δ²/4) / n)`. The derivation assumes each step's t varies by 1 about
    `E[t]`; bench #17 did not test that assumption for F2. G3's flat base with rare long samples
    breaks it, while F2's samples spread over the whole series. Bench #17's nine control steps
    (64 to 16,384 cycles, 256 pairs) then fit `V ≈ 2.94·10⁸` cycles², with a 95% interval of
    1.76·10⁸ to 5.4·10⁸. At the upper end and `δ = 4,096`,
    `n = (4.5 + 1.645)² · (5.4·10⁸ + 4.19·10⁶) / 4.19·10⁶ ≈ 4,899`, which rounds up to a multiple
    of 256 as `f2_pairs = 5,120`. At that count the control is
    expected at t ≈ 6.3 for 4,096 cycles and 3.2 to 4.3 for 2,048. The target is where 95% power
    fits the time a bench sitting allows for F2's own image: halving it would need four times the
    pairs. The sweep runs 2,048 (the largest step with less than even chances at the design
    noise), 4,096 and 8,192 cycles, ending at the first that detects; 8,192 shows a late detection
    and fails the target.
  - F2, measured on XIAO ESP32-C6, bench #18: passed. Every class passed at 5,120 pairs: the largest
    |t1| was 1.38 (`scalar_one`), the largest |t2| 1.23 (`point`) and the largest inner |t| 1.15
    (`high_weight`). The control did not detect 2,048 cycles (t1 = 1.69) and detected 4,096 (t1 =
    6.46), so it met the target at the target itself. The whole-call test therefore does not rule
    out a leak below about 4,096 cycles, about 0.2% of a call: the run printed no mean, and each
    class's largest sample on either side was 2.12 to 2.13 million cycles. Below that, the guarantee
    rests on G2's exact counts, on G3 and on the blinding argument, not on F2.
  - Samples: a counted or timed pass counts only when its one secret request finished on the
    blinded path; a request the provider declined or failed runs in Mbed TLS software and fails
    the sample.
  - F3, cost: mean and maximum of blinded key generation, peer multiplication and signing against
    software, and Prepare alone (G3's base samples).
  - Q-window wipe (C6). The C6 TRM lists no Q windows, but bench #17's probe, measured on XIAO
    ESP32-C6, found the H2's 24 Q words at the same offsets: they hold memory, mode 3 writes them
    (all 24 nonzero, not the product), and neither the engine's reset nor its memory power-down
    clears them, so a request's release left words derived from `r` and `s` there for the next owner
    (inferred: the probe multiplied by 2, not by a request's `r` or `s`). Release now zeroes them on
    the C6 as on the H2. The check counts the nonzero Q words the driver's own power-up finds
    (`hal.ecc.q_residue_words`, reset pulse included, the words never leaving the driver): after the
    run's earlier parts; after its control, one mode-3 multiplication of G by 2 released as the
    driver released it before the fix (`K`, `PX`, `PY` zeroed, Q left); and after one `multiply` and
    one `multiply_blinded` of G by 2. Pass: the control computes 2G and leaves words the count sees,
    and every count after a driver release is zero.
  - Stop: an `abort` line on the console, or the mode's wall-clock limit (well above its expected
    run, which the bench request states), ends the run where it is, counted as a failure, and the
    image rests as after a complete run: it repeats the report and a ready line. The console is
    read only between pairs and samples, never inside a timed or counted call; the run prints the
    longest time between two such reads and the parts it began and ended in.
  - End: the mode's verdict line, or in its place a `STOPPED` line if the run stopped (the parts
    before the stop keep their lines), then the `abort_poll` line, then the `DONE` line; the
    repeats carry the whole report.
  - Pass: in `main`, F0, F1 showing at least one class at or over 4.5, F3's blinded means below
    software's, the Q-window wipe, every compared result matching and no provider fault or retry;
    in `f2`, every F2 class under 4.5 in both orders, its control within the target, every
    compared product matching and no provider fault or retry; each in one complete run of its
    image. A part that ended early, by a failed call or a stop, passes nothing, whatever it had
    set. Otherwise the work stops and goes to David with the t values and costs.
- **Qualification, per key.** The `qualify` mode of the KAT image, built as
  `openthread_ecc_qualify` (XIAO ESP32-C6 and ESP32-H2, blinding alone) and
  `openthread_ecc_qualify_secure` (ESP32-H2 only, `blinded` and `blinded_secure`) and
  `openthread_ecc_qualify_secure_only` (ESP32-H2 only, `secure_only`), the configurations named by
  each image's `ecc_configs` build option (a build option of these images, not a shipped default), on each chip, revision and optimize mode to
  bind. Its one input is the abort line; it stops at its time limit (210 minutes per configuration)
  and rests as the feasibility images do. In order:
  - G2 and G3 with their controls and A/A steps, as in `main`: they time the software core, which no
    configuration changes, so they run once. Each configuration's verdict needs only the gates of
    the core entries its path calls (Secret policy, Qualification per value, Gates per path).
  - F2 over the five classes at F2's pair count (`f2_pairs`, which F2's control needs, in place of
    the CC310's 256) in each configuration. The `_secure` image takes each pair's inputs in both
    configurations, blinding alone and blinding with `SECURITY_MODE = 1` in both calls (decision
    2), in a random order, each with its two sides in a random order: the two are interleaved in
    one sitting on the same inputs.
  - F2's control in each configuration, one sweep after the other.
  - F3 in each configuration: each sample's inputs in software and in every configuration, in a
    random order. Per operation and configuration the image prints `ESPECC cost <operation>
    config=<config> n=<samples> path_mean_us=<us> path_max_us=<us> software_mean_us=<us>
    software_max_us=<us> cheaper=<bool>`, where `path_` is the configuration's own path, the
    one-call request under `secure_only`, and an `f3_path_cheaper_<config>` check; `main` prints
    the same line with `config=blinded`.
  - The secret holds: per configuration, random scalars on the fixed point through
    `mbedtls_ecp_mul`, each blinded request reporting a fault once computed so that the dispatcher
    recomputes it in software with the caller's RNG, timed as one hold, as the public
    qualification's retry hold; the provider must count exactly the injected faults and retries,
    and the product must equal software's.
  - Per configuration, `secret_max_us` is computed as `public_max_us` is: the larger of the longest
    secret `run` on the blinded path (every counted pass of F2, F3 and the holds) and the longest
    hold, plus one microsecond. Every run and hold it measures is an `mbedtls_ecp_mul`: it does
    not cover a secret muladd term's hold, whose software retry is the whole muladd, which is not
    measured (Timing budget).

  A configuration qualifies when the gates of its path pass (Gates per path; all of F0 on the chip
  for the blinded values), every compared result matches, the provider saw no fault but the injected
  ones, every part ran to its end, every F2 class passes both orders (the point class among them),
  its control detects within the target, and blinding is faster than software in every F3 operation.
  A t at or over 4.5 stands until its cause is found. The point class (the CC310's, with the second
  order) decides whether the key may take secret points; a key whose point class fails binds no
  secret entry and goes to David with its numbers, and no masking is added before he has them
  (Secret point). Per class the image prints:

  ```
  ESPECC whole_ttest_provider <class> config=<blinded|blinded_secure|secure_only> n=<pairs> t1=<t> t2=<t> inner_t=<t> fixed_max_cycles=<c> random_max_cycles=<c> software_checked=<n> passes=<bool>
  ```

  where `config` is one of the image's `ecc_configs`, and per configuration, with `gates` the
  verdict of that configuration's gates (Gates per path), `ESPECC qualify secret config=<…>
  qualifies=<bool> gates=<bool> t_under_threshold=<bool> point_class=<bool> control_detected=<bool>
  faster=<bool> complete=<bool> max_run_us=<us> max_retry_hold_us=<us> secret_max_us=<us>
  revision=<rev>`, with its own `secret_qualifies_<config>` check. A one-call configuration
  (`secure_only`) adds the parts of Secret policy, Qualification per value, and their lines:

  ```
  ESPECC f1 <class> n=<pairs> t1=<t> t2=<t> fixed_max_cycles=<c> random_max_cycles=<c> detects=<bool>
  ESPECC f1 <class> config=<one-call config> n=<pairs> t1=<t> t2=<t> fixed_max_cycles=<c> random_max_cycles=<c> passes=<bool>
  ESPECC q_wipe config=<one-call config> before=<n> control_nonzero=<n> after_multiply=<n> after_path=<n> of=24 control_done=<bool> product_ok=<bool> kept=<bool> wiped=<bool>
  ESPECC qualify secret config=<one-call config> f1_under_threshold=<bool> f1_control_detected=<bool> q_control_kept=<bool> q_wiped=<bool>
  ```

  The first `f1` line of each class is the plain engine, F1's control (`detects`), and the second
  the configuration's path (`passes`), interleaved pair by pair; `after_path` counts the Q words
  after one request on the path. A configuration the chip's revision cannot run prints `ESPECC
  qualify config=<…> unavailable revision=<rev> (the security mode needs 102 or later)` and fails
  the run before any of its parts (`configs_available`). A t that is degenerate prints as in G3.
  A passing key's entry is
  `{ chip, optimize, revision, public_max_us, secret_max_us }` with a comment naming the board and
  self-test; the binding checks the revision at run time (`ecc_binding.zig`). On the H2 a
  configuration's passing run in the new pass order is recorded as its policy's entry (Secret
  policy, Record and lookup), `blinded`'s included; the H2's default is decided (Secret policy,
  Default). A run that does not pass records nothing (Secret policy; the parent session's reading of
  question 3a). A change that can move the figures (Zig, Mbed TLS, OpenThread, the HAL, `p256-ct`,
  the adapter, the dispatcher) reruns it in the same PR.
- **Qualification, measured, bench #20.** One complete run of each image, ReleaseSmall, ending in
  its `DONE` line, with no abort and no stop.
  - XIAO ESP32-C6, revision v0.1, `openthread_ecc_qualify` (`blinded`): qualifies. G2 and its
    control passed. G3's base passed raw (t1 = −0.02, t2 = −0.03; the cropped series degenerate
    with equal means), and its control detected the first step, 4 cycles injected, in both
    statistics, its A/A step passing. Every F2 class passed both orders at 5,120 pairs: largest
    |t1| 1.56 (`high_weight`), |t2| 1.62 (`scalar_n_minus_one`), inner |t| 1.64 (`scalar_one`).
    F2's control did not detect 2,048 cycles (t1 = 2.87) and detected 4,096 (t1 = 6.90). F3,
    blinded against software, means: key generation 26.6 ms against 65.3, peer multiplication
    26.5 against 205.6, signing 46.2 against 84.6. Longest blinded run 28,988 µs, longest hold
    with the injected fault and its software retry 232,689 µs: `secret_max_us = 232,690`.
  - ESP32-H2-Zero, revision v1.2, `openthread_ecc_qualify_secure` (`blinded`, `blinded_secure`):
    neither qualifies, and the cause is the same in both: `gates=false`, because G3's control did
    not detect in the raw statistic within the 16-cycle bound. Its steps injected 4, 9, 9, 13 and
    21 cycles; the raw |t1| stayed at or below 2.99 while the cropped t1 detected at 4 cycles
    (66.09) and its A/A step passed. The H2's raw Prepare samples spread far more than the C6's:
    each side's variance was 0.8·10⁸ to 1.8·10⁸ cycles² in the control steps, at most 4 on the C6,
    and the crop kept about 4,800 of 16,640 samples a side in the base series. G3's base series
    itself passed, as did G2, every F2 class of both configurations at 5,120 pairs (largest |t1|
    1.37, |t2| 1.39 and inner |t| 1.84 for `blinded`; 1.17, 1.11 and 1.48 for `blinded_secure`),
    both F2 controls (`blinded` detected 4,096 cycles, t1 = 4.97, not 2,048; `blinded_secure`
    detected 2,048, t1 = 9.49), F3 and the holds. F3 means, against software: key generation
    34.3 ms (`blinded`) and 47.7 ms (`blinded_secure`) against 55.6, peer multiplication 34.2 and
    47.2 against 172.6, signing 51.2 and 64.5 against 72.4. `secret_max_us` would have been
    205,869 µs (`blinded`) and 218,670 µs (`blinded_secure`). This run recorded no H2 secret
    entry.
    This run measured G3 in the first order. Bench #23's figures show that order leaving the H2's
    second passes cold: the moment update between a pair's two passes evicts Prepare from the
    cache, an inference from those figures, not measured apart (G3, Pass order; Why the first
    order was wrong). G3's rules are unchanged; bench #26 ran the H2's gates in the new order
    (Qualification, measured, bench #26).
- **Qualification, measured, bench #26.** One complete run of each image, built from the code
  this design describes, ReleaseSmall, ending in its `DONE` line, with no abort and no stop; G3
  and the F2 controls in the new order. `ECC_FORCE_CONST_TIME` read not burned on the H2 (the
  C6 has no such eFuse).
  - XIAO ESP32-C6, revision v0.1, `blinded`: qualifies. G3's base passed raw (t1 = −0.92) and
    its control detected 4 cycles injected, its A/A step passing. Every F2 class passed at 5,120
    pairs, largest |t1| 1.57, |t2| 2.33, inner |t| 3.03. F2's control detected 4,096 cycles
    (t1 = 8.00), not 2,048 (3.94). `secret_max_us = 232,415`. Superseded by bench #27: the
    C6's engine reset (`hal.ecc.pulse_reset`) compiled differently once a later change gave its
    peripheral-reset helper a second caller, so the C6 was measured again.
  - ESP32-H2-Zero, revision v1.2, `blinded` and `blinded_secure`: G3's control detected 8 cycles
    injected raw (t1 = 5.35), within its 16-cycle bound, both A/A steps passing, and G3's base
    passed (t1 = 1.19). Every F2 class of both configurations passed: largest |t1| 1.60, |t2|
    1.44, inner |t| 1.84 for `blinded`; 0.53, 0.63 and 1.70 for `blinded_secure`.
    `blinded_secure` qualifies: its F2 control detected 2,048 cycles (t1 = 27.60),
    `secret_max_us = 219,208`. `blinded` does not qualify, on its F2 control alone: 2,048 cycles
    gave t1 = 1.84, 4,096 gave 3.99 and 8,192 gave 7.04, so the smallest detected delay was twice
    the target (Values).
  - ESP32-H2-Zero, revision v1.2, `secure_only`: qualifies. F1's plain-engine control detected
    every scalar class, and every `secure_only` F1 class passed (largest |t1| 1.51). The Q-window
    wipe check passed. Every F2 class passed (largest |t1| 1.44, |t2| 1.85, inner |t| 2.06), and
    F2's control detected 2,048 cycles (t1 = 16.59). `secret_max_us = 192,396`.
  - The public qualifications of the KAT images on the same boards: ESP32-H2 v1.2 280,402 µs,
    ESP32-C6 v0.1 319,282 µs (the C6's superseded by bench #27).
- **Qualification, measured, bench #27.** The ESP32-C6 again, on the code this design describes,
  ReleaseSmall, ending in its `DONE` line with no abort and no stop. The H2's timed functions are
  the same code as bench #26's apart from the qualification harness's `gates`, where one addition
  moved inside the masked section before the first counter read; the instructions between the
  counter reads are unchanged, so bench #26's H2 entries stand (the reading of a function-by-function
  comparison of the images, not a board result).
  - XIAO ESP32-C6, revision v0.1, `blinded`: qualifies. G3's base passed raw (t1 = −0.04) and its
    control detected 4 cycles injected, its A/A step passing. Every F2 class passed at 5,120
    pairs, largest |t1| 1.36, |t2| 1.34, inner |t| 1.07. F2's control detected 4,096 cycles
    (t1 = 6.24), not 2,048 (4.20). Longest blinded run 29,174 µs, longest hold with the injected
    fault and its software retry 234,128 µs: `secret_max_us = 234,129`.
  - The public qualification of the C6's KAT image: 325,374 µs.
- **BLE SMP qualification (decision 3).** `dh` through `Provider.start`/`step` timed in cycles: the
  five classes on the private key against random keys, and the point class on the peer key;
  `key_pair` through a KAT-only hook that supplies the private-key draw, same classes. Gates G1 and
  G2 cover the SMP's Prepare and checks.
- **Host tests.** Done: `p256-ct`'s `blinded.zig` with a fake two-call engine (the module's
  `zig build test`): two calls, neither scalar equal to `k`,
  call B writes `K` only, product `k·P`; RNG error, four rejections, a silent no-fill and a zero
  half return `RngFailed` before `begin`; the stack is scrubbed once on every return, after the
  check of `k`, the last fill and the last Prepare and before `begin`, an order the test hook
  records as one sequence; `Busy` at `begin` writes nothing; every engine error after
  `begin` is a fault and still runs `end`; `r = k` is rejected; `k = 0` and `k ≥ n` are refused
  before the draw. `p256-ct`'s `ct.zig`: agreement with an integer reference and std over the full
  256-bit range of `k` and `r` (top bits set, values around `n` and `2²⁵⁶ − 1`), and each draw
  mask failing alone (`k = 0`, `k ≥ n`, `r < 2`, `r ≥ n`, `r = k`, either half zero); `on_curve`
  and `equal32` likewise. `modules/openthread`'s `ecp_checks.zig`:
  the three checks' verdicts on the generator, a scaled Jacobian copy, a point off the curve,
  `z = 0` and a coordinate at `p`. `ecc.zig` on a register model of each chip
  (`src/hal/test_ecc_fake.zig`, with `test_ecc_h2_microzig.zig` and `test_ecc_c6_microzig.zig`):
  `multiply_blinded` returns `k·P` from two calls, neither given `k`, call B writing no point and
  one power-up per request; release zeroes every window (`K`, `PX`, `PY`, `QX`–`QZ`, on both
  chips) before reset and power-down, on the blinded and the public paths, and `q_residue_words`
  counts the Q words left at power-on and none after a release; after a `Timeout` in either call
  reset is pulsed first and no operand is written while the engine runs; an RNG failure and
  `Busy` write no register; the engine scrub runs once on every return, after the release.
  `ecc_multiply.zig`: the blinded product, `rng_failed` with the RNG's status, rejected draws as
  `MBEDTLS_ERR_ECP_RANDOM_FAILED`, every engine error's answer with the output untouched, and a
  revision other than the bound one never drawing. `ecc_feasibility_rules.zig`: the classes' fixed
  scalars, Welch's t of both orders and its degenerate case (sides without spread compared exactly,
  and printed so), streamed moments against the two-pass ones, the crop, the G2 verdict, G3's A/A
  rules, the A/A step's delay path against a control step's (a counting clock counts branches, taken
  branches and clock reads: one branch per pass and the same reads per spin in both, the A/A step's
  spins independent of the side; it does not model the load or what a branch costs on the chip), the
  saturating `injected_cycles`, the controls' sweeps and bounds, F2's pair count against the power
  formula, and each mode's pass needing every part it runs. `scripts/test_check_engine_scrub.py`:
  the scrub check on made-up listings (a passing chain, a chain too deep, a scrub of another size or
  not a leaf, an indirect, unnamed or recursive call; engine calls made under an out-of-line
  `Blinded.run`, with its frame and any function between it and the engine counted; a caller
  reaching no engine call). `scripts/test_stack_depth.py`: the stack-depth walk on made-up listings
  (frames summed over every adjustment, an `auipc` + `jalr` pair resolved only when adjacent and
  only to a function's start, an indirect call followed only into the named targets, an excluded
  function, a load of sp refused unless it is a named context switch, a recursion).
  `smp_p256.zig` on the same register models, through `test_ecc.zig`: `key_pair` and
  `shared_x` agree with std's P-256, each from two engine calls neither given the private key; a
  debug-key draw and a draw not below `n` are drawn again, and a run of refused draws fails without
  a register write; an RNG failure at the private draw or at the blinding draw, and `Busy`, write
  no register, wipe the private key and leave the output untouched; a verification failure in
  either call releases the engine; a private key of zero or above `n` is refused before any draw;
  a product off the curve (the model's `corrupt_on_start`) fails the result check with the output
  untouched; `multiply`'s product is zero after every return. `controller_p256.zig`'s `Hooks` on
  the same models: `key` returns private·G and `dh` the shared `x`, both little-endian, from engine
  calls none of which is given the private key (`dh` after one verification); a peer key off the
  curve returns 0x12 with the output untouched; while unavailable both return `-1`, and on an RNG
  failure `sm_key_err`, writing nothing. The BLE host test: the default ext-funcs table's
  `ecc_key` and `ecc_dh` return `-1` and leave their buffers alone.
  `ecc_binding.zig`: a secret cost binds both modes on its key, and is refused under `.Debug` and
  at zero. `modules/openthread`'s `test/ecp_routes.c`: secret muladd routing (one term above one,
  both, neither, a term by the generator object not taken) and the image RNG's failure, which
  returns `MBEDTLS_ERR_ECP_RANDOM_FAILED` with no step and the output unchanged; the EC-JPAKE
  exchange's secret counts with its proof checks and key derivation taken.

## Secret policy (amendment)

Status: David's four questions and the follow-up question 3a decided on 2026-12-28, and the default
with them: later the same day David replaced question 1's answer, `blinded` on every chip, with
`secure_only` wherever the chip's documentation specifies the security mode, and answered question 4
for OpenThread in the same message (Default, OpenThread §5 and the one-call values). The binding
changes: OpenThread's secret requests no longer stay in Mbed TLS software for want of a passing
record, but run on hardware the value OpenThread runs (Per consumer) and log the record status. The
policy below is done. Decided: the default is `secure_only` on
every chip and revision whose Espressif documentation specifies constant-time point multiplication,
and `blinded` on every other and on a board the documented row does not cover (Default); one
acknowledgement admits an explicit value (How an application picks a value); a value with no passing
record runs on hardware and is logged `no record`, with no software fall-back (Per consumer);
OpenThread runs `secure_only` where the image runs it, under the §5 amendment (OpenThread §5 and the
one-call values). That a run that does not pass is never recorded is the parent session's reading of
David's answer to question 3a, which asked whether the chosen setting always runs on hardware; it is
not his words (Record and lookup). `none` stays ineligible for OpenThread under §5 with the
amendment, so OpenThread runs `blinded` under it. Open for David: the cost a triple without an entry
carries; this section recommends `test_cost` (Cost without an entry), and where it writes
`test_cost` for the no-entry cost it means that recommendation. Also for David: the literal reading
of question 3a against OpenThread running `blinded` in place of the chosen value, under `none` and
under an explicit one-call or security-mode value on an H2 before 1.2 (Open questions, Secret
policy). Choices this section makes beyond those are recommendations, listed in Open questions.

David, on who makes the choice: "since microzig is a low level framework, that we'd want to give
developers the choice of using one, both, or neither of the security approaches. It's important to
have good defaults, but also important to allow the actual application developer to make their own
decisions about performance and security tradeoffs." The two approaches are this design's blinding
and the engine's constant-latency mode (`ECC_MULT_SECURITY_MODE`); the policy names which of them a
secret request uses.

### Values

| Policy | Engine calls per request | Engine sees `k` | RNG draw per request | What protects the scalar's timing | OpenThread qualification runs (chip, revision): result, recorded |
| --- | --- | --- | --- | --- | --- |
| `blinded` (default where the documentation does not specify the mode) | 2, `SECURITY_MODE = 0` | no (`r`, then `s = k·r⁻¹`) | yes, the request's RNG | blinding (Scheme), on any engine; first- and second-order whole-call tests (Evidence) | ESP32-C6 v0.1: passed on this code (bench #27), recorded. ESP32-H2 v1.2: inconclusive on this code (bench #26), not recorded: every gate passed, G3 in the new order among them, and the whole-call t stayed under the threshold for every class, but F2's control did not detect the target delay, only twice that, so the run cannot say that a leak of the target size would have shown. At the same delay and pair count the control's t was about half that of bench #26's C6 run, from which we infer that the H2 `blinded` path's whole-call latency spreads about twice as wide as the C6's, and far wider than `blinded_secure`'s (an inference from the control t values; no run prints that spread). A run with more F2 pairs for this triple would settle it |
| `blinded_secure` | 2, `SECURITY_MODE = 1` in both | no | yes | blinding, and the engine's constant latency under it | ESP32-H2 v1.2, `ECC_FORCE_CONST_TIME` not burned: passed on this code (bench #26), recorded |
| `secure_only` (default where the documentation specifies the mode) | 1, `SECURITY_MODE = 1` | yes | no | the engine's constant latency alone (Residual risk) | ESP32-H2 v1.2, `ECC_FORCE_CONST_TIME` not burned: passed on this code (bench #26), recorded |
| `none` | 1, `SECURITY_MODE = 0` | yes | no | nothing documented: the engine's latency follows `k` on the C6 (F1) and on the H2 v1.2 (bench #24's F1 control, `none`) | never qualified (`none`) |

The last column lists measured results, not the status a start log prints, and says which of them
the record holds; it changes only with a qualification run. The start log's status has one
source, the record entry the consumer's lookup selects (Record and lookup): `qualified` where it
selects an entry whose revision and eFuse state match the board, which is always a passing one,
since only a passing run is recorded (the parent session's reading of question 3a), and `no
record` where it selects none, a result listed here but not recorded included. The status is per
consumer: the record holds OpenThread's entries only, and the BLE SMP has none (Per consumer), so
the SMP's status is `no record` on every board, whatever OpenThread's entry for the same triple
says. A triple with no record runs on hardware all the same (questions 3 and 3a).

What a run that finds a real leak means for users: the triple is not recorded (the parent session's
reading of question 3a, not David's words), and this table lists the measured result (for example
the t at or over the threshold). An application that selects it still runs it on hardware, and the
start log says `no record`. The published results are how users learn which triples leaked, so they
can choose another value. A run that is inconclusive is not a leak finding, and this table lists it
as inconclusive: a control that did not detect, or a method since superseded, such as G3 under the
old pass order, which every ESP32-H2 qualification image so far ran.

`secure_only` is the one-call request: scalar check in `p256-ct`, the same owner hold, power-up,
mode 3 with `K = k` and the caller's point, read, the same release and the same engine-stack scrub
(Invariants per value). It costs about the security mode's one call against blinding's two calls
and Prepare. An estimate from bench #20's ESP32-H2 figures: `blinded_secure` key generation took
47.7 ms on average, of which Prepare is about 7.1 ms (681,675 cycles, the run's `cost prepare`
mean, at the H2's 96 MHz), which leaves about 20 ms per secure-mode call, so a `secure_only` key
generation would take about 21 ms against 34.3 ms `blinded` and 55.6 ms in software. That is
arithmetic on other configurations' figures, not a measurement; the qualification below measures
it.

### How an application picks a value

| Option | Where | Prior art | Covers | Verdict |
| --- | --- | --- | --- | --- |
| `microzig_options.hal.ecc.secret_policy` | a field of the HAL options, read at comptime by `hal.ecc` | `hal.radio.ble_controller_p256` (`radio.zig`): an application's opt-in to a P-256 service, read where the HAL builds it | every `hal.ecc` secret consumer: the OpenThread provider and the BLE SMP adapter | recommended |
| A build option of each image | `build.zig` | `ecc_configs` and the qualify images | one image; each consumer would need its own | no: the application, not the build script, owns the choice, and two consumers could disagree |
| A provider parameter | the OpenThread provider descriptor | `fault_policy` (OpenThread §5) | OpenThread only | no: BLE SMP calls `hal.ecc` directly and would keep the default whatever the provider said |

The options, both in `microzig_options.hal.ecc`: `secret_policy: ?SecretPolicy = null` and
`secret_policy_not_default: bool = false`. `null` is the default, which is not one value: `hal.ecc`
resolves it per chip at comptime and, on a chip whose documentation specifies the mode only from
some revision, per board once at start (Default). Decided (David, 2026-12-28, question 2): one
explicit acknowledgement admits every value other than the default, `none` included, and there is no
second opt-in for `none`. Since the default is no single value, this design reads every explicit
value as leaving it, `blinded` and `secure_only` included: `hal.ecc` refuses at compile time an
explicit `secret_policy` without `secret_policy_not_default = true`. It also refuses
`secret_policy_not_default = true` with no value, so the option is never left set by a copied line
that no longer opts out; that refusal, and the reading that an explicit `blinded` or `secure_only`
needs the acknowledgement, are this design's choices, which David was not asked about (Open
questions). The name states what the application acknowledges, that it leaves the default; it claims
nothing about qualification, which is a fact of a (chip, revision, policy) triple the HAL cannot see
at compile time and each consumer logs at start (Per consumer). The earlier name,
`secret_policy_unqualified`, asserted something false of a value that has qualified on the board it
runs on, and something true of the default where it has not (Values). The warnings of `none` stay,
in this document and in the start log (`none`).

The HAL exports one secret entry, `multiply_secret(scalar, point, rng, out)`, which dispatches on
the policy; `multiply_blinded`, `multiply_blinded_security_mode`, `multiply_secure_only` and a
`none` path are the four it calls. An explicit value is chosen at comptime. The default is chosen at
comptime on a chip with one row in Default per chip, and on the H2 once at start, from the board's
revision and eFuse state, between `multiply_secure_only` and `multiply_blinded`, so an H2 image
links both. An image with an explicit value links the selected path, plus `multiply_blinded` when
OpenThread is built in and the selected value is one OpenThread does not run on every board: `none`,
and on the H2 `secure_only` and `blinded_secure`, which it does not run before revision 1.2. The
OpenThread provider does not call `multiply_secret` where its value differs from the image's: there
it calls `multiply_blinded` directly (Per consumer, Consumer trace). Under the one-call values `rng`
is never called; the caller still passes it, so the signature is the same for every value. The
qualify image is the exception: it selects several paths at once to compare them in one sitting,
through its own build option (Qualification per value).

### Default

David asked, on 2026-12-28 at 16:18Z: "it sounds like, when available, we should prefer security
mode to blinding?" Asked then whether OpenThread on the H2 should run the security mode alone too,
he answered at 16:27Z: "yes, thread too.  one default and faster joins are both wins.  I'm not sure
we need to physically measure all those chips if they have appropriately spec'd hardware.  Maybe we
assume it's find if the spec-sheet says it is, but it won't hurt to verify the ones currently
available to the bench and keep around a longer-term task to verify and potentially revert to
blinding for chips who we've seen don't actually meet our security bar."

So the default is decided as follows (David, 2026-12-28, 16:27Z, replacing question 1's answer of
the same day, `blinded` on every chip and revision):

- `secure_only` on every chip and revision whose Espressif documentation, a TRM section or ESP-IDF's
  enabling code at the latest release, specifies constant-time point multiplication for the mode
  `secure_only` uses; the rows are in Default per chip, below. Every consumer runs it, OpenThread
  included ("yes, thread too"), under the §5 amendment (OpenThread §5 and the one-call values).
- `blinded` where the documentation does not specify the mode or its wording is unclear, on every
  chip a later port adds until its row is filled from such a citation, and on a board the row does
  not cover. The fall-back is always `blinded`, never a value with less protection and never
  software.
- A row is "measured" when a qualification of `secure_only` on that chip and revision has passed on
  a board, and "documented only" when it rests on the documentation alone. A documented-only row is
  the default without a measurement: that is David's "Maybe we assume it's find if the spec-sheet
  says it is". The chips on the bench are measured ("it won't hurt to verify the ones currently
  available to the bench"). A follow-up issue (#334) tracks measuring each documented-only row once
  a board is at hand, and reverting to `blinded` the default of any chip whose run fails
  ("potentially revert to blinding for chips who we've seen don't actually meet our security bar").

The default must run on every revision of its chip: one H2 image runs on every H2 revision
(`ecc_binding.zig`, the revision the build cannot fix), and the H2's documentation specifies the
mode only from revision 1.2. So on the H2 the default is a run-time choice (done): `hal.ecc`
makes it on first use, inside the first `multiply_secret` call or `resolved_default()` read of any
consumer and before that call's engine request, so it needs no caller, no init and no value before
it. It stores the value under a once-guard (a critical section around the reads and the store;
the use that stored the value writes its log line after leaving it, so the line never runs with
interrupts masked), so two first uses racing in two tasks store one value and log it once. It reads
the chip revision and `EFUSE_ECC_FORCE_CONST_TIME`, and resolves the default to `secure_only` where
the revision is 1.2 or later and the eFuse state
does not differ from the one the measured row records, and to `blinded` on every other board, with
one log line naming the revision, the eFuse state and the value chosen (Failures name the revision).
The eFuse half of that rule is this design's reading. The eFuse does not change what `secure_only`
runs, since that path sets the mode itself; it changes what `blinded` runs (as `blinded_secure`,
Residual risk), so a fall-back on a burned board loses no protection. Bench #24's run did not read
the eFuse (the `build_key` line that prints it came later, Qualification per value), so the row
records no state yet, and until it does the eFuse takes no part in the choice. Every consumer reads
the resolved value; none resolves it on its own. On the C6 the default is `blinded` at comptime,
with no run-time choice.

| Option | Default on the H2 | Runs on every revision | What it costs | Verdict |
| --- | --- | --- | --- | --- |
| The documented mode where it is specified, `blinded` elsewhere, chosen on first use on a chip whose documentation names a revision | `secure_only` from 1.2 with the measured eFuse state, `blinded` below or otherwise | yes, by linking two paths | both paths in every H2 image (the flash this costs was measured in the implementing PR); two H2 boards running one image run different values by default, which the first-use log names; `secure_only`'s one protection (Residual risk); record entries for both values before OpenThread logs `qualified` on every board | decided (David, 2026-12-28, 16:27Z) |
| A revision-safe default | `blinded` on every chip and revision; any other value only by the application's own choice | yes | the H2 at 1.2 or later does not get the security mode unless the application asks for it; slower joins | decided earlier the same day (question 1) and replaced by the row above |
| A policy value "X if available, else Y" | not a default; for example `blinded_secure_else_blinded`, which the application selects | yes | the same two linked paths and entries as the default's first-use choice, but only where an application asked; the fallback is always `blinded`, never a value with less protection | possible later value, not proposed now |

Whatever the default, every mismatch between a selected value and the chip fails clearly with a log
line that names the revision, and the default's first-use choice logs what it chose (Failures name
the revision).

#### Default per chip

Each row cites the document and section that specify the mode for that chip and revision, or says
that none does. ESP-IDF is cited at v6.1.1, its latest stable release: `soc_caps.h` is
`components/soc/esp32<chip>/include/soc/soc_caps.h` and its `SOC_ECC_CONSTANT_TIME_POINT_MUL`;
`ecc_ll.h` is `components/esp_hal_security/esp32<chip>/include/hal/ecc_ll.h` and its
`ecc_ll_enable_constant_time_point_mul`; `ecc_mult_reg.h` is
`components/soc/esp32<chip>/register/soc/ecc_mult_reg.h` and its `ECC_MULT_SECURITY_MODE`. Each TRM
is the latest Espressif publishes. The TRMs state no revision condition for the mode; a row's
revision condition comes from the chip's errata or ESP-IDF, as cited. The latest errata of the C5,
C61, P4 and S31 list no ECC timing erratum. Only the C6 and the H2 are in this HAL; the other rows
take effect when a port adds the chip, and that port's PR reads the chip's TRM and errata again
before it takes the row.

| Chip | Revision | Document and section that specify the mode | Status | Default |
| --- | --- | --- | --- | --- |
| ESP32-H2 | v1.2 and later | H2 TRM v1.2 §20.4.3, Register 20.5, with no revision condition; the revision from ESP32-H2 Errata v1.4 §3.12, ECC-11400 ("Fixed in chip revision v1.2"), and ESP-IDF v6.1.1 `ecc_ll.h`, which sets the mode only at `ESP_CHIP_REV_ABOVE(efuse_hal_chip_revision(), 102)`; `soc_caps.h`. IDF's `ecc_mult_reg.h` (bit 8) calls the bit "Reserved" (Residual risk) | measured; the run did not read `EFUSE_ECC_FORCE_CONST_TIME` | `secure_only`; `blinded` on a board whose eFuse state differs from the one the row records, once it records one (this design's reading, above) |
| ESP32-H2 | v0.0, v0.1 | none: not constant time (ESP32-H2 Errata v1.4 §3.12, ECC-11400) | not documented | `blinded` |
| ESP32-C6 | every | none: `SECURITY_MODE` reserved (C6 TRM v1.2 §20.9 Register 20.5); IDF v6.1.1 `ecc_ll.h` is a no-op ("Not supported for ESP32-C6"), and `soc_caps.h` has no `SOC_ECC_CONSTANT_TIME_POINT_MUL` | not documented | `blinded` |
| ESP32-C5 | every | C5 TRM v1.1 §23.4.3, Register 23.5; IDF v6.1.1 `ecc_ll.h` sets the mode with no revision check, `soc_caps.h`, and `ecc_mult_reg.h` bit 9, "enable constant-time calculation in all point multiplication modes" | documented only | `secure_only`, once ported |
| ESP32-C61 | every | C61 TRM v1.0 §21.4.3, Register 21.5; IDF v6.1.1 `ecc_ll.h` with no revision check, `soc_caps.h`, and `ecc_mult_reg.h` bit 8, described as on the C5 | documented only | `secure_only`, once ported |
| ESP32-S31 | every | S31 TRM pre-release v0.2 §14.4.3, Register 14.5; IDF v6.1.1 `ecc_ll.h` with no revision check, `soc_caps.h`, and `ecc_mult_reg.h` bit 9, described as on the C5 | documented only, on a pre-release TRM | `secure_only`, once ported |
| ESP32-P4 | v3.0 and later | P4 TRM v1.0 §29.4.3, Register 29.5, with no revision condition; its Register 29.5 has the bit layout of IDF's v3.0 header (the work mode at bits 5 to 8, the security mode at 9), this design's reading of the register figure; IDF v6.1.1 `ecc_ll.h` with no revision check, `soc_caps.h`, and `components/soc/esp32p4/register/hw_ver3/soc/ecc_mult_reg.h` bit 9, described as on the C5 | documented only | `secure_only`, once ported, chosen on first use as on the H2 |
| ESP32-P4 | before v3.0 | none: the TRM v1.0 gives the v3.0 register layout and says nothing of earlier revisions, and IDF v6.1.1's header for them (`register/hw_ver1/soc/ecc_mult_reg.h`, chosen by `CONFIG_ESP32P4_SELECTS_REV_LESS_V3`) calls bit 8 "Reserved" | not documented | `blinded` |

### Platform support

Which chips have the mode, from each chip's latest TRM and errata and ESP-IDF v6.1.1 (latest stable)
`components/esp_hal_security/esp32<chip>/include/hal/ecc_ll.h`,
`ecc_ll_enable_constant_time_point_mul`. Every TRM that documents it says the same of
point-multiplication modes 0, 3, 4 and 7: "The execution latency is constant for a given operation."
and "Power consumption variations are minimized." Only the C6 and the H2 are in this HAL; the others
are listed for later ports.

| Chip | ECC | Security mode | Source | Evidence |
| --- | --- | --- | --- | --- |
| ESP32-C3 | none | — | C3 TRM v1.4: Part IV, Cryptography/Security Component, has chapters 18 to 22 (AES, HMAC, RSA, SHA, RSA_DS) and no ECC accelerator, and Chapter 3's peripheral address map (Table 3.3-3) lists none; `ecc.zig` refuses the C3 at compile time | evidenced |
| ESP32-C6 | yes | none: `SECURITY_MODE` reserved | C6 TRM v1.2 §20.9 Register 20.5; IDF's function is a no-op ("Not supported for ESP32-C6"); no `SOC_ECC_CONSTANT_TIME_POINT_MUL` | evidenced |
| ESP32-H2 | yes | from wafer revision 1.2 | H2 TRM v1.2 §20.4.3, Register 20.5; IDF sets it only at `ESP_CHIP_REV_ABOVE(…, 102)`; v0.0 and v0.1 not constant time (ESP32-H2 Errata v1.4 §3.12, ECC-11400). IDF's register header (`soc/esp32h2/register/soc/ecc_mult_reg.h`, bit 8) still calls the bit "Reserved". The eFuse `EFUSE_ECC_FORCE_CONST_TIME` turns the mode on permanently (H2 TRM v1.2 §5.3.1 Table 5.3-1, Register 5.13) | evidenced |
| ESP32-C5 | yes | yes | C5 TRM v1.1 §23.4.3, Register 23.5; IDF sets it unconditionally; ESP32-C5 Errata v1.3 lists no ECC timing erratum (its ECC item, ECC-833, is the ECDSA_DS power-down bypass) | the mode evidenced; every revision from the TRM's lack of a revision condition, IDF and the errata |
| ESP32-C61 | yes | yes | C61 TRM v1.0 §21.4.3, Register 21.5; IDF sets it unconditionally; ESP32-C61 Errata v1.0 lists no ECC erratum | as the C5 |
| ESP32-P4 | yes | yes from revision 3; below 3 not documented | P4 TRM v1.0 §29.4.3, Register 29.5, whose bit layout is IDF's `hw_ver3` (this design's reading of the register figure); IDF sets it unconditionally, but its register header for revisions below 3 (`hw_ver1`, chosen by `CONFIG_ESP32P4_SELECTS_REV_LESS_V3` in `components/soc/CMakeLists.txt`) calls the bit "Reserved", and the bit moves from 8 to 9 at `hw_ver3`; ESP32-P4 Errata v1.7 lists no ECC timing erratum (its ECC item, ECC-893, is P-384) | revision 3 from the TRM's layout and IDF; below 3 not documented |
| ESP32-S31 | yes | yes | S31 TRM pre-release v0.2 §14.4.3, Register 14.5; IDF sets it unconditionally; ESP32-S31 Errata v0.5 lists no ECC timing erratum (ECC-893, P-384) | the mode evidenced on a pre-release TRM; revisions from IDF and the errata |

The C6 TRM v1.2 names no eFuse that forces the mode (a search of its text for
`ECC_FORCE_CONST_TIME` finds none).

### Failures name the revision

A value the chip cannot run, and a record entry the board does not match, fail at the first point
that can see the mismatch, and every run-time case logs one line per boot that names the revision
(or the eFuse) and what runs instead. The log lines are done: `hal.ecc`'s under the `ecc` scope,
the OpenThread provider's start and mismatch lines under `esp_openthread_ecc`, and the BLE start
line under `esp_ble`; the Log column names each line's scope.

| Case | Where it fails | Result | Log (done, once per boot) |
| --- | --- | --- | --- |
| `secure_only` or `blinded_secure` selected on the C6 | build | `@compileError` naming C6 TRM v1.2 §20.9 Register 20.5 | — |
| an explicit value without `secret_policy_not_default`, or that option with no value | build | `@compileError` (How an application picks a value) | — |
| any policy on a chip without ECC | build | `ecc.zig`'s existing `@compileError` | — |
| the default on an H2 before 1.2, or whose eFuse state differs from the one the measured row records (Default) | nothing fails: the default's choice on first use (done) | the default resolves to `blinded` for every consumer, OpenThread included | `ecc`, info: the default, the chip's revision as `v<major>.<minor>`, the eFuse state, and `blinded` chosen |
| the default on an H2 at 1.2 or later | nothing fails: the same choice on first use (done) | the default resolves to `secure_only` for every consumer | `ecc`, info: the default, the revision, the eFuse state, and `secure_only` chosen |
| an explicit `secure_only` or `blinded_secure` on an H2 before 1.2 | BLE SMP and hooks: `multiply_secret`, before any draw or register write (`require_h2_security_mode`, done). OpenThread: the provider at start, from the revision it reads there (done) | `UnsupportedRevision`: the BLE SMP fails with `CryptoFailed`. The OpenThread provider never calls the value on that revision: it calls `multiply_blinded` directly there, a second path linked beside `multiply_secret` and chosen from the revision read at start (done, Per consumer): the value cannot run there, and software would leave the secret muladd terms unblinded. Its cost is then `blinded`'s entry's, or the no-entry cost (Record and lookup) | `ecc`, error: the policy, "needs ESP32-H2 v1.2 or later", the chip's revision as `v<major>.<minor>`, and what the consumer that logs it does, once per boot for each: `multiply_secret`'s requests fail (the BLE SMP and the hooks), or OpenThread runs `blinded` (the provider at start). `esp_ble`, warning: the BLE start line says the policy fails on this revision |
| OpenThread: the entry's revision is not the chip's | the provider at start, where it sets its secret cost (done, Record and lookup) | the request runs on the path OpenThread runs at the no-entry cost the provider set at start (recommended `test_cost`, Cost without an entry), question 3; the entry counts as none, since it covers only its recorded revision | `esp_openthread_ecc`, warning: the policy, the entry's revision, the chip's, "`no record` on this revision" |
| OpenThread: the entry's eFuse state is not the board's (H2) | the same check at start (done, Record and lookup) | as the revision row | `esp_openthread_ecc`, warning: the policy, `ECC_FORCE_CONST_TIME` as recorded and as read, "`no record` with this eFuse state" |
| `EFUSE_ECC_FORCE_CONST_TIME` burned on an H2 | nothing fails: the engine runs every call in the security mode | `blinded` runs as `blinded_secure`, `none` as `secure_only` | `ecc`, info on the first secret request: the eFuse is burned and which value the selected one runs as; nothing for a value the board cannot run, whose revision line says what happens |

### Record and lookup

The OpenThread provider's secret cost has to be the one qualified for the policy the image runs,
and its start log has to give that triple's record status (Values). Under question 3 a missing
entry no longer keeps the request off the accelerator; an entry gives the cost and the record
status, and only a passing run makes one (the parent session's reading of question 3a).
Today `examples/espressif/esp/build.zig` binds the record through `ecc_binding.bind` on the key
`{chip, optimize}` (`ecc_binding.zig` `Key`), one entry per key (`record_error`), and passes the
entry's `secret_max_us`, `public_max_us` and `revision` to the image as build options. The policy is
in the application's root (`microzig_options.hal.ecc`), which `build.zig` cannot see, and the
revision is known only at run time. If `build.zig` kept binding by `{chip, optimize}` alone, an
application that sets `blinded_secure` would get the `blinded` entry's `secret_max_us`, which
understates its hold (Residual risk, eFuse), and the start log would call an unqualified policy
qualified. So the lookup by policy has to happen where the policy is known.

| Option | Where the lookup by policy happens | What `build.zig` passes | Costs | Verdict |
| --- | --- | --- | --- | --- |
| The build passes every policy's entry; the provider selects by policy at comptime and by board at start | `ecc_provider.zig`: at comptime the entry of each policy OpenThread can run in the image, through a function of `ecc_binding.zig` that the image imports as well, so the build's and the image's rules are one tested file; at start the one whose revision and eFuse state match the board, which sets the secret cost (below) | the key's public entry and every secret entry of `{chip, optimize}`, each with its policy, revision and eFuse state | a few words of comptime data per entry; `ecc_binding.zig` must stay plain Zig that builds for the host and the firmware target (it imports only `std` today) | recommended |
| The policy is a build option, mirrored into the root and compared | `build.zig`, which binds the one entry of the build option's policy; the root sets `.hal.ecc.secret_policy` from the same option, and the provider refuses a mismatch at compile time | the one entry, as today, and the policy | the application's choice lives in the build script, against How an application picks a value; every root must mirror the option, and an image without OpenThread still needs the HAL option | no |
| The secret record moves into the firmware's source | the provider, at comptime, from a record file it imports, keyed by the HAL's chip, `builtin.mode` and the policy | the public entry only | two record files; `build.zig` decides whether OpenThread links the multiply capability (`crypto_multiply`) without seeing the secret entries; the record's own checks run in every image instead of once at configure time | no |

With the recommended option:

- A secret entry is `{ chip, optimize, policy, revision, force_const_time, secret_max_us }`, beside
  the public entries, which keep `{ chip, optimize, revision, public_max_us }`. The lookup key is
  `(chip, optimize, policy)`, at most one entry per lookup key (`record_error`). The revision and
  `force_const_time` are not part of the lookup: they are facts of the board the entry was measured
  on, which the image checks at run time (once at start, below), so one entry serves one revision and one eFuse state, as Open
  questions record.
- Only a passing run is recorded. That is the parent session's reading of David's answer to question
  3a ("yes to your "always hardware" question"), which asked whether the chosen setting always runs
  on hardware; the answer does not speak of recording. A run that does not pass, whether it found a
  leak or was inconclusive, adds no entry and is listed in Values only, so a triple has a passing
  entry or none. A passing entry covers only the revision and eFuse state it records; a board of
  another revision has no record for that triple until a run on that revision passes.
- `record_error` refuses an entry whose policy is `none` (no entry, ever: `none`), and a C6 entry
  for `blinded_secure` or `secure_only`, values the C6 cannot run (Failures name the revision), and
  admits an H2 one whose policy is `secure_only`, since question 4 is decided for OpenThread's use of it (OpenThread
  §5 and the one-call values). A `secure_only` run is listed in Values whether or not it is
  recorded.
- The policy OpenThread runs is the image's: the explicit `secret_policy`, or the value the default
  resolves to on the board (Default), except under `none`, under which it runs `blinded`, and under
  an explicit `secure_only` or `blinded_secure` on an H2 before 1.2, where it runs `blinded` too
  (Per consumer, Failures name the revision). Its secret cost is that of the candidate entry of the
  policy OpenThread runs on this board; with no entry, the no-entry cost (recommended
  `test_cost`, open for David, Cost without an entry), and the start log says the triple has no
  record. A missing entry no longer leaves a secret request in software.
- An entry whose revision or eFuse state is not the board's counts as no entry at run time: the
  request runs at the no-entry cost, logged once per boot as `no record` on that board (Failures
  name the revision).
- The secret cost is a run-time value (done). Before the policy `ecc_provider.zig` filled
  OpenThread's descriptor at comptime (`multiply`, `.secret_max_us = options.secret_max_us`), and
  `provider.Multiply.secret_max_us` (`modules/openthread/src/provider.zig`) was a plain field of
  that comptime descriptor, so a cost chosen from the board could not go there. Now the
  descriptor keeps at comptime only that a secret mode is bound, which does not depend on the
  board; the cost becomes a value the provider sets once in `ecc_provider.start()` (done).
  The `main` of each ESP OpenThread image, `openthread_cli.zig`, `bench_openthread_wifi.zig` and
  `thread_ble_commissioning.zig`, the image's OpenThread platform init, calls it after its
  802.15.4 radio's init (`radio.init`, `ieee802154.init`) and before `node.init`, whose `Node.init` (`modules/openthread/src/root.zig`)
  initialises the OpenThread instance (`otInstanceInitSingle`), so it runs before OpenThread's
  first request. There it reads the chip revision and, on the H2, `EFUSE_ECC_FORCE_CONST_TIME`,
  and sets the cost: the `secret_max_us` of the candidate entry of the policy OpenThread runs on
  this board where both match that entry, the no-entry cost otherwise. `secret_qualified` is set at
  the same point, from the same comparison, after the default's choice of value on the H2
  (Default), and so is the path on an H2 before 1.2 under an explicit `secure_only` or
  `blinded_secure`. Before `start()` the three values are the safe ones: the path `blinded`, the
  no-entry cost and `secret_qualified = false`, so a request that arrives first runs `blinded` at
  that cost (Events × phases). Every reader of the cost's value reads it after start, never at
  comptime: any admission rule `ecp_bridge.zig` gains, the start log, and the CLI's
  `P-256 binding:` line. `ecp_bridge.zig`'s comptime checks keep only the test that a mode
  is bound, and `microzig_ecp_has_multiply` reads only whether a cost is present, which start does
  not change; the bridge's comptime refusal of a zero secret cost moves to where the entry is made
  (`ecc_binding.zig` already refuses a zero `secret_max_us`).
- `build.zig` decides `crypto_multiply` from whether the key has a public entry or binds secret
  service. Secret service is bound on every key whose target and optimize mode pass Gate G1, which
  runs per commit on the host, entry or not; never under Debug. G2, G3 and the F parts run on a
  board, as parts of a qualification: a triple without a passing qualification has no record and
  is served (questions 3 and 3a; that it has no record is the parent session's reading of 3a),
  not refused.
- Host tests in `ecc_binding.zig` (done), with the board's revision and eFuse state as the
  selection's arguments, as the provider passes them at start: a record with only a `blinded`
  entry selects no entry for `blinded_secure`, which then carries the no-entry cost and
  `secret_qualified = false`; each policy selects its own entry, with `secret_qualified = true`;
  `none`, and an explicit `secure_only` or `blinded_secure` on a revision before 1.2, select the
  `blinded` entry; the default selects `secure_only`'s entry on an H2 at 1.2 or later and
  `blinded`'s below it, and `blinded`'s on the C6; two entries for one lookup key are refused, two
  policies of one `{chip, optimize}` are not; a `none` entry and a C6 security-mode entry are
  refused and an H2 `secure_only` entry admitted; an entry whose revision or eFuse state differs from the board's is treated as no entry;
  Debug binds no secret service.

### Per consumer

Three consumers reach `hal.ecc`'s secret path: the BLE ones through `multiply_secret`, OpenThread
through it or, where it runs `blinded` in place of the image's value, through `multiply_blinded`
(How an application picks a value). They differ in whether they have a software path and a
record. Decided for a missing record (David, 2026-12-28, question 3: "no, be optimistic"): a
consumer runs the selected value on hardware where that (chip, revision, policy) has no
qualification record, with no fall-back to software for want of one, and logs at start what it
runs and the triple's record status (Values says where the status comes from). For a run that
does not pass, David answered question 3a (2026-12-28) "yes to your "always hardware" question":
its triple runs on hardware the same way. That such a run is never recorded, so that its triple
has no record, is the parent session's reading of that answer, not David's words. A build gate is
not a record: a target and optimize mode that fail Gate G1, and Debug, bind no secret service, as
today (Record and lookup).

| Consumer | Software path | Record | What it runs |
| --- | --- | --- | --- |
| OpenThread provider (`ecc_provider.zig` `deployed_run`, `blinded_run`) | Mbed TLS, for the fault policy's retry and an `unavailable` answer such as `Busy` (`ecp_provider.c` `recoverable`), never for want of a record | yes (Record and lookup): the cost and the record status; not a gate | the image's policy, the default's resolved value and `secure_only` included ("yes, thread too", Default), except `blinded` under `none` always, and under an explicit `secure_only` or `blinded_secure` on an H2 before 1.2 (below) |
| BLE host `Provider` (`smp_hardware.zig` over `smp_p256.zig`) | none (decision 3) | none: the BLE SMP qualification measures, it does not gate (BLE SMP adapter) | the image's policy, the default's resolved value and `secure_only` included (David, question 4: "I'm fine w/ bluetooth pairing using it sooner"; Default) |
| BLE controller hooks (`controller_p256.Hooks`, only with `hal.radio.ble_controller_p256`) | none | none | the same: the image's policy, as for every consumer (Default) |

OpenThread's `Busy` and fault retries keep today's §5 software retry: `recoverable` in
`ecp_provider.c` sends `unavailable`, and a fault the fault policy retries, to Mbed TLS software,
which for a muladd is `microzig_sw_ecp_muladd_restartable`, the unblinded software multiply-add.
That is existing behaviour, which this amendment does not change, and the reason below for keeping
OpenThread off software applies to these retries as well.

| Option | Behaviour | Costs | Verdict |
| --- | --- | --- | --- |
| Run on hardware where there is no record, log the record status; record only passing runs | every consumer runs the value it runs (table above) on every board whose chip can run it, with or without a record; OpenThread's cost comes from its entry or, without one, is the no-entry cost (recommended `test_cost`, open for David, Cost without an entry); each consumer logs at start (table below) | a board can run a triple no qualification has passed, including one whose run found a leak; the log and the published results (Values) are what make that visible | decided (David, 2026-12-28, questions 3 and 3a) for running on hardware; recording only passing runs is the parent session's reading of 3a |
| OpenThread in Mbed TLS software without an entry | the request stays in software when the record has no entry for the triple | slower than either hardware path, and weaker for the secret muladd terms, which Mbed TLS does not blind (below) | rejected by David's questions 3 and 3a |
| Give the SMP a record | the BLE SMP qualification becomes a gate with entries per `(chip, optimize, policy)` | the SMP qualification has not run on a board and would become a gate, which decision 3 did not ask for; a second record to keep | no, for now; possible once the SMP qualification has run |
| Silent fallback to another value or to software | — | — | rejected: an application would run a path it did not select, without knowing |

What each consumer runs and logs at start (done). Every line names the policy selected, the
path run, the chip and its revision as `v<major>.<minor>`, and the record status of the triple
run, taken from the selected record entry only (Values): `qualified` or `no record`, which
`secret_qualified` carries, set by the provider at start with the cost (Record and lookup).
OpenThread's adds its cost, or `cost unmeasured`. The
BLE consumers have no record, so their status is always `no record`.

| Value | OpenThread provider | BLE `Provider` and controller hooks |
| --- | --- | --- |
| `blinded` (the default where the documentation does not specify the mode, Default per chip) | `qualified`: runs it on its entry's cost; info. `no record`: runs it on the no-entry cost (recommended `test_cost`); info | runs it; info, `no record` |
| `blinded_secure` | runs it, as `blinded`, with the same two statuses, and a warning unless `qualified`; on an H2 before 1.2 runs `blinded` through `multiply_blinded`, with `blinded`'s status and the revision line (Failures name the revision) | runs it; warning: `no record` for the SMP; before 1.2 `CryptoFailed`, with the revision line and a start line that says the policy fails there |
| `secure_only` (the default where the documentation specifies the mode) | runs it, as `blinded`, with the same two statuses, and "the engine receives the key; constant latency is its only timing protection" (Residual risk): info as the default, a warning as an explicit value unless `qualified`; an explicit value on an H2 before 1.2 runs `blinded` through `multiply_blinded`, with `blinded`'s status and the revision line | runs it; the same text, info as the default and a warning as an explicit value, with `no record` for the SMP; an explicit value before 1.2 `CryptoFailed`, with the revision line and a start line that says the policy fails there |
| `none` | runs `blinded` (below), with `blinded`'s status; warning: "`none` selected; OpenThread secret P-256 runs `blinded`" | runs it; warning: secret P-256 runs with no timing protection, in the chip's text (`none`) |

Why OpenThread runs `blinded` under `none`, and under an explicit one-call or security-mode value on
an H2 before 1.2, calling `multiply_blinded` directly rather than `multiply_secret`, which would run
the image's value. Software would be the wrong place for them, as the earlier recommendation already
found: `mbedtls_ecp_mul` blinds with the caller's RNG, but Mbed TLS's multiply-add takes no RNG
(`mbedtls_ecp_muladd_restartable`, see Prior art; OpenThread §5: it "does not offer the
constant-time guarantee of RNG-bearing `ecp_mul`"), so EC-JPAKE's secret multiply-add terms (the ZKP
check and `derive_k`) would move from the hardware path to unblinded software: weaker than either
hardware value, not only slower. David's answers to questions 3 and 3a remove that fall-back for
every triple. `none` stays ineligible for OpenThread for good: the §5 amendment needs a vendor
document of constant latency, which `none` has not, so question 4 does not reach it. `secure_only`
is eligible under the amendment, which David decided with the default (16:27Z: "yes, thread too"),
so OpenThread runs it wherever the image runs it, the default's resolved value included. On an H2
before 1.2 an explicit `secure_only` or `blinded_secure` cannot run, so OpenThread runs `blinded`
there, where the BLE SMP fails (Failures name the revision). These are the cases where a consumer
runs a value other than the selected one; none is silent. The default's own choice of `blinded` on
such a board is not one of them: the default selects no single value, and every consumer runs the
value it resolves to. Read literally, question 3a, which asked whether the application's chosen
setting always runs on hardware and which David answered yes, asks more: in these cases OpenThread
runs on hardware, but not the chosen setting. That tension is listed for David (Open questions,
Secret policy). An image that selects `none` builds: `secret_policy_not_default` is the one
acknowledgement David's answer to question 2 asks for, and OpenThread runs `blinded` there (this
design's reading of questions 2 and 4, not David's words).

### Cost without an entry

OpenThread's descriptor carries a secret cost (`provider.Multiply.secret_max_us`,
`modules/openthread/src/provider.zig`; a value the provider sets at start, Record and lookup), and §5 makes it an admission fact: any admitted foreground
hold stays below 200 ms beside BLE, and admission counts the worst retry path ([OpenThread
§5](openthread.md#5-one-hardware-crypto-provider), timing table). Under question 3 a triple without
an entry is served, and by the parent session's reading of question 3a that includes every triple
whose run did not pass, so it needs a cost no run measured. §5 says the descriptor declares
"measured maximum foreground costs for those modes"; a cost no run measured is not one, so that
sentence of §5 changes with this section (§5 amendment, Code map for this amendment). What uses the
cost today: `ecp_bridge.zig` refuses at compile time a zero cost and a descriptor with neither cost,
and `microzig_ecp_has_multiply` reads it only as present or absent; no ESP image compares it with a
limit yet. The recorded blinded ESP secret costs are above 200 ms, because the hold with its
software retry dominates: 234,129 µs for the ESP32-C6's `blinded` (longest run 29,174 µs,
bench #27) and 219,208 µs for the ESP32-H2's `blinded_secure`. The ESP32-H2's `secure_only`,
192,396 µs, is under it (Evidence, Qualification, measured, benches #26 and #27).

| Option | Cost a triple without an entry carries | Costs | Verdict |
| --- | --- | --- | --- |
| A bound from the HAL's poll limits | the engine's worst case: `ecc.zig` `run` polls at most 10,000,000 times per call, one or two calls per request | the limit is a count of register reads whose cycles are not measured, so it gives no microseconds without a measurement; it bounds the engine calls only, not Prepare, the checks or the software retry that §5 counts in the hold and that dominates it (29,174 µs run against a 234,128 µs hold on the C6, bench #27) | no: not a bound of the hold |
| The nearest measured entry | the same chip's entry for another policy, revision or eFuse state | can understate: `blinded_secure`'s cost exceeds `blinded`'s by 12,801 µs on the H2 v1.2 (bench #20); it is the borrowing the Timing budget forbids; the start log would print a figure no run of this triple measured | no |
| No admission limit, with a log | a cost every admission accepts | the same today, since nothing on ESP compares the cost; once an ESP image gets §5's BLE coexistence admission, a hold no run measured is admitted beside an open BLE connection | no |
| Unmeasured, refused by every admission limit | `ecc_binding.test_cost` (`maxInt(u32)`), the cost the KAT image binds so that "no admission accepts" it ([ESP OpenThread](esp-openthread.md) §9), with `secret_qualified = false` beside it for the log, both set by the provider at start | the request is served (the cost is present), and a future admission rule refuses it beside BLE, as it would refuse the recorded blinded ESP secret costs, while admitting the H2's `secure_only` entry; the CLI's `P-256 binding:` line must print `unmeasured` rather than the number | recommended |

Recommendation, for David: unmeasured, refused by every admission limit. It keeps question 3 for
serving and §5's hold rule for admission, and it costs nothing today, since no ESP image compares
the cost with a limit yet. Whether question 3's optimism also covers admission beside an open
BLE connection (the third row) is David's call.

### OpenThread §5 and the one-call values

[OpenThread §5](openthread.md#5-one-hardware-crypto-provider) says that whole providers "must use
the passed RNG for an established blinding implementation of their own; ignoring it is ineligible
for secret service, even on a constant-latency engine." `secure_only` and `none` ignore the passed
RNG, so under §5 as it stands neither may serve OpenThread's secret requests, whatever its record.
The §5 amendment below admits `secure_only`, and only `secure_only`.

| Option | OpenThread under `secure_only` | Costs | Verdict |
| --- | --- | --- | --- |
| Adopt the §5 amendment below | served on the hardware path with or without an entry, logged (Per consumer); `record_error` admits a `secure_only` entry | the contract rests on the vendor's document where no run has measured the chip; one protection (Residual risk) | decided (David, 2026-12-28, 16:27Z: "yes, thread too", answering whether OpenThread on the H2 should run the security mode alone too; Default) |
| Ineligible until measured | `blinded`, with the start log (Per consumer); `record_error` refuses a `secure_only` entry; the BLE SMP and the hooks run `secure_only` | an H2 OpenThread image gets the security mode only as `blinded_secure`; two defaults, one per consumer | no: was this design's reading of David's earlier question 4 answer ("how long until we get the real numbers?"), replaced by his 16:27Z answer. For the BLE SMP, decided earlier the same day (David: "I'm fine w/ bluetooth pairing using it sooner"); the controller hooks with it, by this design's reading that they are bluetooth pairing too |

Bench #24 is the H2 `secure_only` qualification: F1 on the path with its control, F2, F3 and the
Q-window wipe on the ESP32-H2-Zero. G3 times Prepare, which the `secure_only` path never calls, so
its result does not reach that configuration's verdict (Qualification per value, Gates per path).
Its results are in Values; it makes the H2 v1.2 row of Default per chip a measured one.

#### §5 amendment (decided)

Decided with the default (David, 2026-12-28, 16:27Z, Default). Text to follow the sentence quoted
above in §5, which changes in the PR that implements the policy (Documents, below):

> One exception: a whole provider may serve secret requests without the passed RNG on an engine
> whose vendor documents constant-latency point multiplication for the mode it uses, on the chip
> and revision the request runs on. A record entry for that policy is made only once its
> qualification has passed F1 on the path, with the plain engine's F1 detecting, the Q-window wipe
> on the path, and every part that path needs, the point class included. Without such an entry the
> provider serves the request at the cost it declares for a mode no qualification has measured and
> logs that the mode has no record. A provider that ignores the RNG on any other engine stays
> ineligible.

The earlier draft of this text served the exception only on a passing record entry. Serving it
without one, on the vendor's document, follows David's "Maybe we assume it's find if the spec-sheet
says it is" (16:27Z); that the sentence covers the record as well as the default is this design's
reading of it.

Its consequences:

- Provider contract. On that path `f_rng` is passed and never called: an RNG failure no longer
  fails such a request, though Mbed TLS's own draw of a private key still does. §5's requirement to
  retain Mbed TLS's blinding guarantee no longer holds for those requests: the vendor's latency
  claim replaces it, which leaves one protection (Residual risk of `secure_only`). The RNG
  contract's Draw and Failure rules apply to the blinded values only.
- Qualification. F1 on the path becomes the test of the engine itself, since the engine sees `k`;
  F2 still runs, but the blinding argument (Scheme) no longer stands behind it, so its control's
  detected delay (about 4,096 cycles) is the whole-call test's bound and F1 at 256 pairs is the
  engine's.
- Record. `record_error` admits `secure_only` entries; `none` stays refused. As every value under
  question 3, `secure_only` is served without an entry, logged as `no record`, at the no-entry cost
  (recommended `test_cost`, open for David, Cost without an entry); a passing run gives it an entry,
  its measured cost and the status `qualified`.
- Declared costs. §5 says "The descriptor also declares which whole-multiply secrecy modes meet
  the contract and measured maximum foreground costs for those modes." A triple served without
  an entry declares the no-entry cost, which no run measured (Cost without an entry), and the
  provider sets its secret cost at start rather than at comptime (Record and lookup), so this
  sentence changes with question 3's code as well as with the exception.
  Proposed text, if David takes the recommended `test_cost`: "…and, for each of those modes, either
  its measured maximum foreground cost or, where no qualification has measured one, a cost no
  admission limit accepts; a provider may set the cost once at start, before the first request,
  from facts of the board." Under another no-entry cost, the second clause names that cost
  instead. It changes with the code of question 3, in the same PR (Code map for this amendment).
- Which providers it reaches. The ESP32-H2 at revision 1.2 or later (H2 TRM v1.2 §20.4.3), and each
  documented row of Default per chip once a port adds the chip. Not the C6, which has no such mode.
  Not the EFR32MG24 SE: "no document promises constant time" ([EFR32MG24
  crypto](efr32mg24-crypto.md), Secret multiplications are not bound), and the exception needs a
  vendor document. Not the CC310, whose secret path blinds (Other providers).
- Documents. The PR that implements the policy changes openthread.md §5 and esp-openthread.md §9
  with this document (AGENTS.md rule 8), and two contracts outside §5 that the run-time cost
  reaches, all done:
  - openthread.md:81, "one immutable `openthread_crypto` descriptor", and :306, the Descriptor and
    policy row, "immutable for image lifetime": the descriptor is no longer wholly immutable; the
    secret cost, `secret_qualified` and the path are set once at start and immutable after.
  - nrf-cc310.md:537, the Descriptor row, where `ecp_bridge.zig` rejects a zero cost: the
    zero-cost check moves to where the entry is made, and the CC310 descriptor sets its values at
    build time through the same shape.

  The sentences of openthread.md §5 that change, by what changes them, all done:
  - With question 3's code: :165-166, the declared costs (above); :243-246, a whole provider that
    passes the point unmasked "qualifies for secret service only on a key whose whole-call point
    class passes", where an ESP key is now served without a passing point class, which decides its
    record status instead; :340, the timing table's whole-multiplication row, "a build whose inputs
    … were not measured binds no whole multiplication", where an ESP build binds secret service
    without a measurement, at the no-entry cost; :361 and :362, the ESP32-C6 and ESP32-H2 ECC rows,
    where the adapter declines `secret` requests and, on the H2, "a request on another revision runs
    in software"; and :417-421, the implementation paragraph, `secret` requests on the blinded path
    "only where the entry also carries a secret cost" and "An image whose key has no entry binds
    nothing".
  - With the exception: :230-232, the RNG rule the exception follows; :228-229, "Mbed TLS's blinding
    guarantee", which the vendor's latency claim replaces for those requests (Provider contract,
    above); :152, the `p256.multiply` row's "secret service requires constant-time control flow and
    blinding"; and :167-168, "A provider cannot declare secret support solely because its HAL
    function is named constant latency", since without an entry the vendor's document is the ground,
    which the new text names in place of a function's name.

### Qualification per value

A secret entry's lookup key becomes `(chip, optimize, policy)` (Record and lookup): an entry
qualified for one policy says nothing about another, because each policy is a different request
with its own timing. The provider uses the candidate entry of the policy OpenThread runs on this
board; a policy with no entry runs on hardware all the same, at the no-entry cost (recommended
`test_cost`) and logged as `no record` (Per consumer); a policy whose run did not pass has no entry
either (the parent session's reading of question 3a).

The qualify image runs each value but `none` through the same Evidence rules: G2, G3 with its A/A
steps (each value's verdict taking the gates its path runs, Gates per path), F2 with its control,
F3, the holds with the injected fault, the same 4.5 threshold, the same pair counts and the same
abort, time-limit and resting rules. Its configurations are a build-option list (`ecc_configs`), so
one image can carry any subset of the values a chip can run, interleaved in one sitting. `none` is
not qualified: F1's plain-engine control is its measurement, on the C6 and on the H2 v1.2 (`none`).
The
one-call values add two parts:

- **F1 on the policy's path.** F1's classes, 256 pairs each, timed on the one-call path with
  `SECURITY_MODE = 1`, interleaved with F1 on the plain engine as its control: each pair's inputs
  are drawn once and taken by both paths in a random order, each with its two sides in a random
  order, and each path's two sides are one timed pair in G3's pass order (G3, Pass order), after a
  warm-up, one untimed call of that path (the one-call request, or the plain `hal.ecc.multiply`) on
  a fresh scalar and the fixed point, so that each timed pass follows a call of its own path
  whichever path and side is first. Pass: every class of the secure path under 4.5 in both orders,
  and the plain engine showing at least one class at or over 4.5 (else the harness cannot see a
  known leak). This is the test that blinding made unnecessary for the blinded values and that
  `secure_only` rests on. The control assumes that the H2's plain engine leaks. The H2 TRM v1.2
  §20.4.3 promises constant latency only with the security mode and says nothing of the plain
  engine's latency; on the ESP32-H2 v1.2 the control detected (bench #24), and each new chip or
  revision measures it again. If the H2's plain engine shows no class at or over 4.5 at 256 pairs,
  or the board has `EFUSE_ECC_FORCE_CONST_TIME` burned (then the "plain" engine runs in the security
  mode too), the control fails and `secure_only` cannot qualify on that board: the rule fails safe.
  What to do then (more pairs, or a control that injects a known delay as F2's does) is David's.
- **Q-window wipe after the policy's path.** The wipe check run after one `secure_only` request, on
  the H2: the count of nonzero Q words after the release must be zero. The H2's mode 3 writes the
  Jacobian result there (H2 TRM v1.2 §20.4.2.3); under `secure_only` that is `k·P` itself, not a
  blinded intermediate.

A `secure_only` configuration qualifies when everything a blinded configuration needs passes, but
for the gates of Prepare (Gates per path), and both added parts pass. The image refuses to run a
configuration the chip or revision cannot run: it prints the configuration as unavailable and fails,
before any of its parts (Evidence, Qualification, per key, for the lines). Done: the image's
`build_key` line also prints the board's `force_const_time` (Register 5.13), and an entry records it
(Record and lookup).

#### Gates per path

A configuration's verdict needs the gates of the core entries its path calls, and no others. What
each path calls is read from the code, not from a run: `multiply_blinded` and
`multiply_blinded_security_mode` run `p256_ct.Blinded.run`, which calls `scalar_check` and, in its
draw, `blind_prepare`; `multiply_secure_only` runs `p256_ct.Direct.run`, which calls `scalar_check`
and the stack scrub and, on an engine that doubles one (the C6's, under `none`), `copy_if_one`, and
no other entry of the core (`modules/p256-ct/src/blinded.zig`). Every
path's product, and every peer point, goes through the bridge's curve check, `on_curve`
(`modules/openthread/src/ecp_checks.zig`; the BLE SMP adapter makes the same check).

| Gate | Interval or object | Paths that call it | Required for |
| --- | --- | --- | --- |
| G1 (host) | every entry of the core, from its callers' root: `blind_prepare` under the draw, `scalar_check` under `g1_multiply_blinded`, `g1_multiply_direct` and `g1_multiply_direct_one`, `copy_if_one` under `g1_multiply_direct_one`, `on_curve` and `equal32` under the checks (the callers list in `modules/p256-ct/build.zig`) | every path | every value; per commit on the host, never part of the on-chip verdict |
| G2, curve-check series, and G2's control | `on_curve`, fixed against random points; the control shows the counter sees one branch on `k` in a counted interval, which the curve-check series relies on as the Prepare series do | every path | every value |
| G2, Prepare series | `blind_prepare`, fixed against random `k` and fixed against random `r` | `blinded`, `blinded_secure` | the values whose path draws: `blinded`, `blinded_secure` |
| G3 with its control and A/A steps | `blind_prepare` timed in cycles | `blinded`, `blinded_secure` | the same; not `secure_only`, whose path never calls it |

`scalar_check` has no on-chip gate on any path: G1 is its gate, as it is on the blinded values.
The qualify image still runs G3 on a `secure_only`-only image, since it measures the same software
core whichever configurations follow, but there its checks print as `ESPECC gate_not_required
<check>=<bool>` lines and count toward no verdict; in an image with a value that draws they are
checks (`ecc_feasibility_rules.zig`, `Config.prepares` and `Verdict.gates_needs`). A host test
fails if `secure_only`'s verdict depends on G3 or if a blinded value's stops depending on it.

An image that runs `secure_only` and links `multiply_blinded` for OpenThread (How an application
picks a value) runs the blinded path too, so that path's own entry, a `blinded` record entry,
still needs G2's Prepare series and G3 on that chip, revision and optimize mode, as any `blinded`
entry does. The `secure_only` entry's verdict covers the `Direct` path alone.

### `none`

A plain hardware multiply by the secret scalar. On the C6, F1 shows what it leaks: on XIAO
ESP32-C6, bench #17, the unblinded engine's `scalar_two` class gave t1 = −964.12 at 256 pairs
(threshold 4.5), and three other scalar classes −124 to −663: the engine's time follows the scalar,
so a peer that can time requests can learn about the key. On the H2 the plain engine's latency is
not documented (H2 TRM v1.2 §20.4.3 describes only the security mode), and on the ESP32-H2 v1.2 F1's
control on the plain engine showed its time following the scalar too (bench #24, Qualification per
value). It is for applications whose threat model has no timing observer, and it is never a default.

| Rule | Why |
| --- | --- |
| Selecting it needs `secret_policy = .none` and `secret_policy_not_default = true`, the one acknowledgement every explicit value needs, and no second one (David, 2026-12-28, question 2: "explicit, but not twice") | an explicit opt-in that no one sets by accident, without a second option that would add nothing the warnings do not say |
| The warning stays, in this document (above) and in the start log: secret P-256 runs with no timing protection. Its text depends on the chip: on the C6 it quotes bench #17's F1 figure above; on the H2 it says that the plain engine's latency is not documented and that F1's control found it following the scalar on v1.2, and quotes no C6 figure | the choice is visible in every log, in text true of the chip being built |
| No record entry, ever; no qualification; OpenThread runs `blinded` under it, and the BLE SMP and the hooks run `none` (Per consumer) | there is nothing to qualify, and §5 makes it ineligible for OpenThread, under the amendment too |
| The scalar check, the release with its Q-window wipe and the engine-stack scrub still hold | they protect the key after the request, not its timing |
| On the C6, `k = 1` returns the engine's 2P (`multiply_mode`); a constant-time select of the point when `k = 1`, in `p256-ct` under G1, comes with the `none` implementation | correctness, not timing |

### Invariants per value

| Rule | `blinded` | `blinded_secure` | `secure_only` | `none` |
| --- | --- | --- | --- | --- |
| Scalar check `1 ≤ k < n` in `p256-ct`, before the engine | yes | yes | yes | yes |
| The engine never receives `k` | yes | yes | no | no |
| RNG draw, rejection rules, fail closed before the engine (RNG contract) | yes | yes | no draw | no draw |
| RNG fail closed at key generation (Mbed TLS or the SMP's `random` draws the private key) | yes | yes | yes | yes |
| One owner hold per request; `Busy` before acceptance only | yes | yes | yes | yes |
| Poll bound, `Timeout`, reset pulsed before the zeroing | yes | yes | yes | yes |
| Release zeroes `K`, `PX`, `PY`, `QX`–`QZ` before reset and power-down | yes | yes | yes, and on the H2 `QX`–`QZ` held `k·P` | yes |
| Engine-stack scrub after the release, on every return | yes | yes | yes | yes |
| `p256-ct`'s stack scrub after the check and the draw | yes | yes | yes, after the check | yes, after the check |
| OpenThread provider: entry's revision and eFuse state compared with the board's once at start, before its first request; a mismatch sets the no-entry cost (recommended `test_cost`), logged as `no record` | yes | yes; below 1.2 the provider calls `multiply_blinded` directly, chosen from the revision read at start | yes; for an explicit value below 1.2 the provider calls `multiply_blinded` directly, as under `blinded_secure` | OpenThread runs `blinded`, always |
| BLE SMP and controller hooks: revision check | none: runs on every revision | the HAL's ≥ 1.2, `UnsupportedRevision` logged | the same for an explicit value; as the default, chosen only where the revision is 1.2 or later (Default) | none |
| Record entry before OpenThread serves secret requests | no: an entry gives the cost and the record status (questions 3 and 3a) | no, the same | no, the same; an explicit value on an H2 before 1.2 runs as `blinded` | `none` itself never runs for OpenThread; requests run as `blinded` |

### Invariants this amendment changes

Each of these holds as written above (Invariants, BLE SMP adapter, Purpose) under `blinded`, the
default where the chip's documentation does not specify the mode. Another value, the default
`secure_only` where it does, changes it so:

- "The accelerator never receives the secret scalar `k`": `blinded` and `blinded_secure` only.
  `secure_only` and `none` give the engine `k`.
- "Every RNG draw happens before the owner is acquired" and "An RNG failure fails the request": the
  blinded values only. The one-call values draw nothing; the private key's own draw (Mbed TLS, the
  SMP's `random`) still fails closed.
- "The intermediate point `Q = r·P` never leaves the engine": there is no `Q` in a one-call
  request. Its product sits in `PX`, `PY` and, on the H2, in `QX`–`QZ` as Jacobian `k·P`, and
  Release zeroes all of them, as for the blinded values.
- "An OpenThread secret request on a chip, revision or optimize mode without a qualified secret
  entry never reaches the accelerator": gone under every value, `blinded` included (David,
  2026-12-28, question 3: "no, be optimistic"; question 3a: "yes to your "always hardware"
  question"). A request reaches it on every key whose target and optimize mode pass Gate G1,
  whether its triple has no record because no run passed (a run that does not pass is not
  recorded, the parent session's reading of 3a) or because none ran; the entry, for the policy
  OpenThread runs, gives the cost and the record status, and its revision and eFuse state are
  compared with the board's once at start for the log and the cost only.
- "A BLE SMP request reaches the accelerator only through `multiply_blinded`, on every build": only
  through `multiply_secret`, which runs the image's policy; `multiply_blinded` under the default
  where the chip's documentation does not specify the mode, `multiply_secure_only` where it does.
  Decision 3's blinded SMP becomes the default on those chips only.
- Purpose and §5: an OpenThread secret request is blinded under `blinded` and `blinded_secure`, and
  under `none`, where OpenThread runs `blinded`. Under `secure_only`, the default where the chip's
  documentation specifies the mode, it is not blinded: the engine receives `k`, and the vendor's
  constant latency is its timing protection, under the §5 amendment (Residual risk of
  `secure_only`).

### Residual risk of `secure_only`

- One protection only. Blinding makes the engine's inputs independent of `k`; `secure_only` gives
  the engine `k` and relies on the hardware's constant latency. A flaw in that mode, on some
  revision, voltage or clock, leaks directly, with no defence behind it. `blinded_secure` keeps
  both.
- Documented only. Where `secure_only` is the default on a row of Default per chip that no run has
  measured, the vendor's document is the only evidence for that chip, as David chose ("Maybe we
  assume it's find if the spec-sheet says it is"); the follow-up issue (#334) measures those rows
  and reverts any that fails to `blinded`.
- The TRM's claim is qualitative: constant latency "for a given operation" and power consumption
  variations "minimized", with no figure and no statement on electromagnetic emission or fault
  injection. This design tests only the timing a CPU can observe, as before; it does not test the
  power claim.
- The vendor's own register header for the H2 still names the bit "Reserved" (Platform support);
  the TRM and ESP-IDF's enabling code are the evidence that it acts.
- The H2's result for `k = 1` in mode 3 is not documented; the C6 returns 2P. F2's `scalar_one`
  class compares both products of every sixteenth pair with software, so a wrong `1·P` fails the
  qualification. If it does, the fix is the constant-time select listed for `none`.
- The whole-call test does not rule out a leak below its control's detected delay (about 4,096
  cycles, F2), as for the blinded values; F1 on the secure path adds the engine alone at 256 pairs.
- `EFUSE_ECC_FORCE_CONST_TIME` (H2 TRM v1.2 §5.3.1 Table 5.3-1, Register 5.13
  `EFUSE_RD_REPEAT_DATA0_REG`) permanently sets the mode on a board that has it burned. There every
  call runs in the security mode: `blinded` runs as `blinded_secure` and `none` as `secure_only`.
  That changes the hold, not only the protection: on bench #20's H2, whose eFuse was not burned
  (inferred, not read: its `blinded` key generation ran 13.3 ms faster than `blinded_secure`'s,
  which a forced mode would not allow), `blinded`'s `secret_max_us` came to 205,869 µs and
  `blinded_secure`'s to 218,670 µs, so a `blinded` entry taken on an unforced board understates a
  forced board's hold by 12,801 µs, and an entry taken on a forced board labels `blinded_secure`
  figures as `blinded`. So the eFuse is read twice (done): at qualification, where the
  `build_key` line prints it and the entry records it, and at run time, where the provider compares
  it with the entry as it compares the revision, once at start, and on a mismatch sets the no-entry
  cost (recommended `test_cost`) and logs the triple as `no record` (Failures name the revision,
  Record and lookup, Cost without an entry). The HAL never burns it. The field's bit position is to
  be read from Register 5.13 and the H2 SVD the port generates from, which does not name the field
  today, so the port's `patches/esp32_h2.zon` adds it.

### Design tables for the amendment

DRIVER_DESIGN.md's tables for `multiply_secret`, the `secret_policy` options, `p256_ct.Direct` and
the one-call request. The blinded values keep the tables above (Phases to Consumer trace); these
add what the policy and the one-call request change.

#### Phases

| Phase | Who acts | Holds | Ends when |
| --- | --- | --- | --- |
| Select | `multiply_secret`, at comptime; in the qualify image `ecc_provider.config`, between requests | nothing | an explicit value's path is linked, plus `multiply_blinded` when OpenThread is built in and the value is one it does not run on every board (`none`, and `secure_only` and `blinded_secure` on the H2); under the default, the chip's row's path, and on the H2 both `multiply_secure_only` and `multiply_blinded` (Default); a refused option set is a `@compileError` (Failures name the revision) |
| Resolve the default on first use (H2, done) | `hal.ecc`, inside the first `multiply_secret` call or `resolved_default()` read of any consumer, before that call's engine request; under a once-guard, so racing first uses store one value | nothing | the chip revision and `EFUSE_ECC_FORCE_CONST_TIME` read; the default resolved to `secure_only` or `blinded` (Default) and logged once; never changed after |
| Bind at start (OpenThread provider, done) | `ecc_provider.start()`, once, before OpenThread's first request, reading the default through `hal.ecc.resolved_default()` (which resolves it if no call has yet): the `main` of `openthread_cli.zig`, of `bench_openthread_wifi.zig` and of `thread_ble_commissioning.zig` calls it before `node.init`, which initialises the OpenThread instance (Record and lookup); until it returns, the path is `blinded`, the cost the no-entry cost and `secret_qualified = false` | nothing | the chip revision and, on the H2, `EFUSE_ECC_FORCE_CONST_TIME` read; the secret cost, `secret_qualified` and, under an explicit `secure_only` or `blinded_secure` on the H2, the path (`multiply_secret`, or `multiply_blinded` before 1.2) set (Record and lookup) |
| Revision check | `require_h2_security_mode`, for `blinded_secure` and `secure_only` (done); none for `blinded` and `none` | nothing | revision ≥ 1.2, or `UnsupportedRevision` with no draw and no register write, logged once per boot (done); the default never reaches it before 1.2, where it resolves to `blinded` |
| Validate | as the blinded path: the dispatcher's `check_term`, the SMP's `hal.ecc.verify` on a peer key | nothing | as the blinded path |
| Check (one-call) | `p256_ct.Direct.run`: `scalar_check`, then the stack scrub (done) | `k` | verdict computed and the stack below scrubbed; `InvalidScalar` before `begin` on a miss |
| Draw, Prepare (blinded values) | as the blinded path | as the blinded path | as the blinded path |
| Acquire | `owner.acquire` | owner flag | owned, or `Busy` (nothing written) |
| Power up | `power_up` | engine | as the blinded path |
| Call (one-call) | engine, mode 3, `SECURITY_MODE = 1` (`secure_only`) or 0 (`none`); the task polls `CALC_DONE_INT_RAW` | `K = k`, `PX`, `PY = P` | done and valid, or `InvalidPoint`, or `Timeout` |
| Release | the HAL entry | engine | as the blinded path; on the H2 the zeroed `QX`–`QZ` held `k·P` |
| Check and commit, Wipe | as the blinded path | | as the blinded path |

#### Ownership

| Resource | Owner | Rule |
| --- | --- | --- |
| `secret_policy`, `secret_policy_not_default` | the application's root (`microzig_options.hal.ecc`) | read at comptime by `hal.ecc` and by `ecc_provider.zig`; nothing writes them at run time |
| The default's resolved value (H2) | `hal.ecc`, written once on first use under its once-guard, by whichever consumer's call comes first (done) | never written after; read by `multiply_secret` and by `ecc_provider.zig` at its start through `resolved_default()`; no consumer resolves it on its own |
| The qualify image's `config` | `ecc_provider.zig`, set by `ecc_feasibility.zig` between requests | never changed while a request runs; no other image has it (done) |
| Candidate secret entries | `ecc_provider.zig`, at comptime from the build's entries: the entry of each policy OpenThread can run in the image | read-only; compared with the board once at start (done) |
| OpenThread's secret cost, `secret_qualified`, and the path under an explicit `secure_only` or `blinded_secure` | `ecc_provider.zig`, set once by `ecc_provider.start()` (done); before it, the path `blinded`, the no-entry cost and `secret_qualified = false` | never written after start; read after start, never at comptime, by `ecp_bridge.zig` (and any admission rule it gains), the start log and the CLI's `P-256 binding:` line; `ecp_bridge.zig`'s comptime checks read only that a secret mode is bound |
| `k` in the one-call request | the caller's buffer; `Direct.run` reads it by pointer | the engine's copies are zeroed at Release; the stack below is scrubbed after the check and after the release |
| Engine, operand memory, H2 clock | as the blinded path | unchanged |

#### Events × phases

| Event | Select | Revision check | Check | Acquire | Call | Release | Cleared |
| --- | --- | --- | --- | --- | --- | --- | --- |
| Policy the chip cannot build (`blinded_secure` or `secure_only` on the C6), option set refused | `@compileError` | — | — | — | — | — | n/a |
| `UnsupportedRevision` (explicit value, H2 before 1.2) | — | returned to the BLE SMP and hooks, `CryptoFailed`; impossible for OpenThread, whose provider calls `multiply_blinded` on that revision (path set at start), and under the default, which resolves to `blinded` there; logged once | — | — | — | — | n/a |
| First `multiply_secret` call or `resolved_default()` read (H2, under the default) | the default resolved there, then that call runs the resolved value; no state precedes it | the resolved value's (none before 1.2, where it is `blinded`) | as the resolved value | as the resolved value | as the resolved value | as the resolved value | n/a |
| Request or cost read before `ecc_provider.start()` (OpenThread) | the path's value before start, `blinded`, through `multiply_blinded`; never `multiply_secret` | never reached: `multiply_blinded` has no revision check, so no `UnsupportedRevision`; the cost read is the no-entry cost, with `secret_qualified = false`; nothing logged beyond `blinded`'s own lines | as `blinded` | as `blinded` | as `blinded` | as `blinded` | n/a |
| Entry's revision or eFuse state not the board's (OpenThread) | — | none per request: found at start, which set the no-entry cost (recommended `test_cost`, Cost without an entry); logged once as `no record` | — | — | — | — | n/a |
| `InvalidScalar` | — | — | before `begin`, after the scrub; OpenThread `invalid_input`, SMP redraw or `CryptoFailed` (BLE SMP adapter) | — | — | — | n/a |
| RNG error or fourth rejection | — | — | impossible on the one-call values (no draw); the blinded values as above | — | — | — | n/a |
| `Busy` | — | — | — | `Busy`: OpenThread `unavailable`, SMP `CryptoFailed` | impossible (held) | — | n/a |
| `CALC_DONE` (`MULT_INT_RAW`) | — | — | — | — | completion: read `VERIFICATION_RESULT`, then the result | latch from an earlier call: impossible, cleared before the start | `MULT_INT_CLR` before `START` and after completion |
| Verification false | — | — | — | — | `InvalidPoint`: fault | — | with `CALC_DONE` |
| Poll bound reached | — | — | — | — | `Timeout`: fault | reset pulse before zeroing | n/a |
| Result fails curve check | — | — | — | — | — | fault (bridge; SMP `CryptoFailed`) | n/a |

A fault follows the image's fault policy as on the blinded path; on the one-call values the
software retry is OpenThread's only (the SMP has none).

#### Entry points × phases

| Entry point | Select | Revision check | Check–Prepare | Acquire–Release |
| --- | --- | --- | --- | --- |
| `hal.ecc.multiply_secret` under `blinded` (done) | comptime: `multiply_blinded` | none | runs | runs; `Busy` while held |
| under `blinded_secure` (done; H2 only) | comptime: `multiply_blinded_security_mode` (done) | runs | runs | runs; `Busy` while held |
| under `secure_only` (done; H2 only) | comptime: `multiply_secure_only` (done, qualify image only) | runs | the check only | runs; `Busy` while held |
| under the default (done) | the C6: comptime, `multiply_blinded`; the H2: the value resolved on first use, `multiply_secure_only` or `multiply_blinded` | none: the choice on first use read the revision | as the resolved value | runs; `Busy` while held |
| under `none` (done) | comptime: the `none` path | none | the check only | runs; `Busy` while held |
| `hal.ecc.resolved_default()` (done; H2; any context that may call `multiply_secret`) | resolves the default on first use, then returns it; never changes after | reads the chip revision and `EFUSE_ECC_FORCE_CONST_TIME` | — | — : writes no engine register |
| OpenThread provider `ecc_provider.start()` (done; foreground, once, from the `main` of `openthread_cli.zig`, `bench_openthread_wifi.zig` or `thread_ble_commissioning.zig` before `node.init`) | reads the default's resolved value and the candidate entries; sets the path, the cost and `secret_qualified` | reads the chip revision and, on the H2, `EFUSE_ECC_FORCE_CONST_TIME`; returns no `UnsupportedRevision` | — | — : writes no engine register |
| OpenThread provider `deployed_run` (task) | `multiply_secret` where it runs the image's value, `multiply_blinded` where it runs `blinded` in its place; candidate entries at comptime, the entry, cost and (under an explicit `secure_only` or `blinded_secure`) path set at start | none per request for the entry (start compared it); the HAL's for `blinded_secure` at 1.2 or later | runs | runs |
| BLE `Provider` `key_pair`, `dh` (task; refuses in an ISR) | the HAL's | the HAL's | runs | runs; `Busy`: `CryptoFailed` |
| BLE controller hooks with `hal.radio.ble_controller_p256` (controller task) | the HAL's | the HAL's | runs | runs; `Busy`: `sm_key_err` |
| `Declined` hooks | — | — | — | — : returns `-1` |
| `hal.ecc.multiply`, `verify` (public callers) | — | — | — | `Busy` while held |
| H2 crypto clock change | — | — | — | panics while owned |
| Interrupts | unaffected | unaffected | unaffected | unaffected: the HAL polls with interrupts enabled |

#### Timing budget

| Quantity | Bound | Source |
| --- | --- | --- |
| One security-mode call (H2) | not documented: constant latency "for a given operation", at the maximum runtime; not yet measured alone | H2 TRM v1.2 §20.4.3; ESP-IDF v6.1.1 `esp_ecc.c`, "increases the time taken (by almost 50%)" |
| Poll bound | the HAL's iteration bound per call; one wait for the one-call values, two for the blinded values | `ecc.zig:calculate` |
| `secret_max_us` | per `(chip, optimize, policy)` entry, from that policy's own qualification, as defined above (Timing budget); never borrowed from another policy's entry. Recorded: ESP32-C6 v0.1 `blinded` 234,129 µs (bench #27); ESP32-H2 v1.2 `blinded_secure` 219,208 µs (bench #26). ESP32-H2 v1.2 `blinded` has no entry (Values) | Evidence, Qualification, measured |
| `secure_only` | recorded for the ESP32-H2 v1.2 from bench #26's qualification, 192,396 µs; on a documented-only row, unmeasured; without an entry the no-entry cost applies | Values, Default per chip |
| A triple without an entry | the no-entry cost, set by the provider at start; recommended, open for David: `ecc_binding.test_cost`, refused by every admission limit, logged `cost unmeasured` | Cost without an entry |
| `none` | no entry, so no cost; OpenThread runs `blinded` under it | — |
| A board with `EFUSE_ECC_FORCE_CONST_TIME` burned | a `blinded` request runs as `blinded_secure`: an unforced `blinded` entry understates its hold by 12,801 µs on bench #20's figures; the eFuse check at start treats the entry as absent there, so the no-entry cost (recommended `test_cost`) applies | Residual risk |

#### Spec rules

| Rule | Source | Where it holds | Host test |
| --- | --- | --- | --- |
| `SECURITY_MODE = 1`: constant latency, modes 0, 3, 4, 7 | H2 TRM v1.2 §20.4.3, Register 20.5 | `blinded_secure`, `secure_only`, and the default on the H2 from 1.2 | `ecc.zig` "multiply_secure_only: one call in the security mode, given k, then the blinded release" (done): one start with the mode set, given `k` |
| The mode needs H2 revision 1.2 or later | ESP-IDF v6.1.1 `esp32h2/include/hal/ecc_ll.h` (`>= 102`); ESP32-H2 Errata v1.4 §3.12, ECC-11400 | `require_h2_security_mode`; the default's choice on first use | the same test, before 1.2: `UnsupportedRevision` with no register write (done); the default resolves to `blinded` before 1.2 and to `secure_only` from 1.2 (done) |
| `SECURITY_MODE` reserved on the C6 | C6 TRM v1.2 §20.9 Register 20.5 | `@compileError` | — (build) |
| H2 mode 3 writes the Jacobian result to `QX`–`QZ` | H2 TRM v1.2 §20.4.2.3, Table 20.3-1 | Release zeroes them; under `secure_only` they held `k·P` | the same test: `q_residue_words` is 0 after the request (done); on the board, the Q-window wipe after the path |
| Mode 3 verifies, then multiplies | C6 and H2 TRM v1.2 §20.4.2.3 | the one call | `blinded.zig` "Direct: one call, given k and the point, product k·P, no draw" (done) |
| `EFUSE_ECC_FORCE_CONST_TIME` turns the mode on permanently | H2 TRM v1.2 §5.3.1 Table 5.3-1, Register 5.13 | read at qualification and at run time (done) | `ecc_binding.zig`: an entry whose eFuse state differs is treated as no entry at run time (done) |
| No ECC on the C3 | C3 TRM v1.4 Part IV, Table 3.3-3 | `ecc.zig`'s `@compileError` (existing) | — (build) |

#### Consumer trace

DRIVER_DESIGN.md §7 for `multiply_secret` and the policy options. Every call is synchronous, so
there is no correlation to keep and no notification: a request's result is its return. Buffers:
`scalar`, `point` and `rng` are read only during the call, `out` is written only on success, as
for `multiply_blinded`. Errors: one set for every value, `BlindedError` and `UnsupportedRevision`;
`RngFailed` cannot come from a one-call value's engine request. Argument rules: under the one-call
values `rng` is ignored, never called. Unavailable: the HAL needs no init for the engine (the owner
flag starts free) or for the default, which it resolves on first use; but the OpenThread provider
does: `ecc_provider.start()`, called once from the `main` of `openthread_cli.zig`,
`bench_openthread_wifi.zig` or `thread_ble_commissioning.zig` before `node.init` initialises the
OpenThread instance, sets its path,
cost and `secret_qualified`, and a request before it runs `blinded` at the no-entry cost with
`secret_qualified = false` (Events × phases); a revision or eFuse mismatch is the logged answer
above. Same meaning across ports: the policy is an option of the ESP HAL only and builds nothing
elsewhere, but the run-time secret cost changes the shared descriptor shape (`provider.Multiply`)
for every provider, each of which sets its values through that shape (Other providers).

| Consumer | Before | With the policy | Errors and lifetime |
| --- | --- | --- | --- |
| `smp_p256.zig` `key_pair`, `shared_x` | `multiply_blinded` with the adapter's `random` | `multiply_secret` with the same `random`, which the one-call values do not call for blinding; the private-key draw, the debug-key test and the result check unchanged | every error `CryptoFailed`, `UnsupportedRevision` included, logged once; `product` wiped on every return |
| `controller_p256.zig` `Hooks` `key`, `dh` | the same through `smp_p256` | the same | `sm_key_err` for every error, `UnsupportedRevision` included; `-1` without key material, as before |
| `ecc_provider.zig` `deployed_run`, `blinded_run` | `multiply_blinded` where the build's one entry holds a secret cost | the policy OpenThread runs (the image's, the default's resolved value included; `blinded` under `none`, and under an explicit `secure_only` or `blinded_secure` on an H2 before 1.2); `engine.multiply_blinded` becomes `multiply_secret` where OpenThread runs the image's value, and stays `multiply_blinded`, called directly, where it runs `blinded` in its place; candidate entries at comptime, and in `start()` the cost (that of the candidate entry of the policy OpenThread runs on this board where its revision and eFuse state match, or the no-entry cost, recommended `test_cost`), `secret_qualified` and the path; the start log (Per consumer) | as `blinded_run` today: `rng_failed(status)` on the blinded values only; a revision or eFuse mismatch, found at start, runs at the no-entry cost, logged once as `no record` |
| `ecc_multiply.zig` `Whole.run_blinded` | checks the bound revision; `unavailable` before any draw on a mismatch | no per-request comparison: the provider compares the entry's revision and eFuse state with the board's once at start, for the log and the cost; `Whole.run`, the public path, keeps its check and still declines on a mismatch | no `unavailable` from the comparison on the secret path |
| `ecc_binding.zig` `Entry`, `bind`, `record_error` | one entry per `{chip, optimize}` | public entries as today; secret entries keyed `(chip, optimize, policy)` with revision and eFuse state, passing runs only (the parent session's reading of question 3a; Record and lookup); a selection function both the build and the image use, which takes the board's revision and eFuse state and answers an entry or the no-entry cost (recommended `test_cost`) with `secret_qualified = false` | `record_error` refuses a repeated lookup key and a `none` entry, and admits a `secure_only` entry |
| `ecc_feasibility.zig` qualify image | `ecc_configs`, `config` (done) | unchanged; prints the eFuse state (done) | — |

### Other providers

How each provider in this tree handles a secret P-256 multiplication, for OpenThread and for the
BLE SMP. The policy is an option of the ESP HAL (`port/espressif/esp`) only: no other port has
`hal.ecc.secret_policy`, so the policy builds or refuses nothing there. The run-time secret cost
does reach them: it changes the shared descriptor shape (`provider.Multiply`,
`modules/openthread/src/provider.zig`) for every provider, so `cc310_provider.zig` and
`crypto_fakes.zig` move to it and set their values at build time (Code map for this amendment).

| Provider | OpenThread secret multiplication | BLE SMP P-256 | In this design's terms |
| --- | --- | --- | --- |
| ESP32-C6 and ESP32-H2 `hal.ecc` (this design) | blinded, on a qualified entry; otherwise Mbed TLS software. Under the policy: the policy OpenThread runs, on hardware with or without an entry | blinded (decision 3); under the policy, the image's policy | the policy; the default `secure_only` where the chip's documentation specifies the mode, `blinded` elsewhere (Default per chip) |
| nRF52840 CC310 ([CC310 design](nrf-cc310.md)) | its `secret` mode randomizes the projective point with the caller's RNG (CC310 design, Spec rules: "Secret whole multiplication uses the caller's RNG for projective randomization") | a job of PKA units the CPU sequences, unblinded: "neither BLE backend blinds the scalar or randomizes Z", and its timing rule is that the sequence of units and PKA opcode words is the same for every scalar (CC310 design, Constant time) | OpenThread: the counterpart of `blinded`. BLE: none of the four values, since its protection is the job's fixed trace, not an engine mode, and no ESP-style option exists there. Whether the PKA's operations have constant latency is not stated by any document this tree cites, so this design claims nothing about it |
| EFR32MG24 Secure Engine ([EFR32MG24 crypto](efr32mg24-crypto.md)) | not bound: "The SE takes no randomness from the host, and no document promises constant time", so ECDH, EC-JPAKE and signing stay in software (Secret multiplications are not bound) | `SMP_Crypto`, implemented and tested on a board without `p256-ct`: `CREATE_KEY` makes the private key and `DH` takes it, so the SE sees the key | BLE: the engine sees `k` with no documented timing protection, the `none` case as far as documents go, or `secure_only` if a vendor document ever promised constant time. Prior art for the one-call values: a provider that already gives its engine the key |
| Mbed TLS software | `mbedtls_ecp_mul` blinds with the caller's RNG itself (`ecp_randomize_jac`); its multiply-add takes no RNG and is not blinded (`mbedtls_ecp_muladd_restartable`, Prior art) | — | not affected: the policy chooses an accelerator path only. A fall-back to software therefore leaves secret multiply-add terms unblinded (Per consumer) |

### Prior art

- This document's blinded path: the engine adapter, the release, the scrubs and the qualification
  are reused unchanged; `secure_only` is its request with call B removed and `k` in call A.
- ESP-IDF v6.1.1 `components/mbedtls/port/ecc/esp_ecc.c` `esp_ecc_point_multiply` calls
  `ecc_ll_enable_constant_time_point_mul` before every multiplication on chips with
  `SOC_ECC_CONSTANT_TIME_POINT_MUL` and sends the scalar as is: IDF's only protection is the mode,
  that is `secure_only`, with its "almost 50%" cost note. It checks no revision outside the H2's
  `ecc_ll.h` and runs no timing test. `bt/common/tinycrypt/port/esp_tinycrypt_port.c` does the same
  for BLE.
- [EFR32MG24 crypto](efr32mg24-crypto.md): `SMP_Crypto` gives the Secure Engine the BLE private
  key, and the OpenThread secret multiplications stay unbound because no document promises the
  SE constant time. Here the §5 amendment admits `secure_only` on the strength of a vendor document,
  and `none` has no document, which is the SE's case.
- `hal.radio.ble_controller_p256`: the HAL option pattern this policy follows.
- OpenThread §5 requires blinding for secret service; the §5 amendment above, decided, admits
  `secure_only` on a documented engine, and `none` stays ineligible, so OpenThread runs `blinded`
  under it.
- `ecc_binding.test_cost`: the KAT image's cost that no admission accepts, reused as the no-entry
  cost if David takes the recommendation (Cost without an entry).

### Code map for this amendment

- `modules/p256-ct` `Direct`: the one-call request's order (scalar check, scrub, verdict, one
  `multiply`), beside `Blinded`, under Gate G1; done.
- `port/espressif/esp/src/hal/ecc.zig` `multiply_secure_only`: the one-call request on `Direct`,
  H2 only, done for the qualify image. Done: `multiply_secret`, the `Options` fields
  `secret_policy` and `secret_policy_not_default` and their compile-time checks, the `none` path,
  the once-per-boot `UnsupportedRevision` log, and the read of `EFUSE_ECC_FORCE_CONST_TIME` with its
  start log; the default (`secret_policy = null`) resolved per chip from the rows of Default per
  chip, at comptime on the C6 and once at start on the H2, with its log line; and the flash cost of
  linking both paths in an H2 image, measured in that PR.
- `port/espressif/esp/patches/esp32_h2.zon`: the `ECC_FORCE_CONST_TIME` field of
  `EFUSE_RD_REPEAT_DATA0`; done.
- `port/espressif/esp/src/hal/radio/ble/smp_p256.zig`: `multiply_secret` in place of
  `multiply_blinded`, and the start log of Per consumer (the value run, or that it fails on this
  revision, from `hal.ecc.can_run`; the chip and revision; not qualified for the SMP); done.
- `examples/espressif/esp/src/ecc_feasibility_rules.zig` `Config.secure_only` and the qualify
  verdict's F1 and Q-window parts; `ecc_feasibility.zig`; `ecc_provider.zig`'s dispatch on the
  configuration; `build.zig`'s `ecc_configs` option and the `openthread_ecc_qualify_secure_only`
  image (ESP32-H2): done, the eFuse state in the `build_key` line included.
- `examples/espressif/esp/src/ecc_binding.zig`: secret entries keyed by policy, with revision and
  eFuse state, passing runs only (the parent session's reading of question 3a), and the selection
  function, which takes the board's revision and eFuse state and answers an entry (with
  `secret_qualified = true`) or the no-entry cost with `secret_qualified = false`; the no-entry
  cost is `test_cost` if David takes the recommendation (Cost without an entry), and these entries
  follow his choice. `build.zig` passing every secret entry of the key and binding secret service
  on every key that passes Gate G1. `ecc_provider.zig` selecting candidate entries at comptime;
  `ecc_provider.start()`, which reads the revision and eFuse and then sets the secret cost,
  `secret_qualified` and, under an explicit `secure_only` or `blinded_secure` on the H2, the path,
  with the path `blinded`, the no-entry cost and `secret_qualified = false` until it runs;
  calling `multiply_secret` where it runs the image's value and `multiply_blinded` directly where
  it runs `blinded` in its place; and logging at start. `ecc_multiply.zig` `Whole.run_blinded`'s
  per-request revision comparison, which moves to the provider's start and no longer declines, with
  its once-per-boot mismatch log; `Whole.run`, the public path, keeps declining on a revision
  mismatch. `ecc_secret_record.zig`: the secret entries, which only `build.zig` imports, with host
  tests that look entries up as the build and the provider do, on test-local entries; it holds
  the passing runs on this code (Values). `openthread_cli.zig`, `bench_openthread_wifi.zig` and
  `thread_ble_commissioning.zig`: `main` calls `ecc_provider.start()` after the 802.15.4 radio's
  init and before `node.init`, which initialises the OpenThread instance; the `P-256 binding:` line
  of their `crypto` command prints `unmeasured` for the no-entry cost if it is `test_cost`, and
  reads the cost after start. Done.
- `modules/openthread/src/provider.zig` `Multiply` and `ecp_bridge.zig`: the secret cost read at
  run time, after the provider's start, in place of the comptime field `secret_max_us`, which
  `ecc_provider.zig` fills from the build option today; the bridge's comptime checks keep the
  test that a secret mode is bound, and a zero cost is refused where the entry is made. Every
  provider that fills the descriptor (`cc310_provider.zig`, `crypto_fakes.zig`) moves to the same
  shape, with a value fixed at build where its cost does not depend on the board. The policy
  builds nothing outside the ESP HAL, but this shape is shared, so it changes for every provider.
  Done.
- `docs/design/openthread.md` :81 ("one immutable `openthread_crypto` descriptor") and :306 (the
  Descriptor and policy row, "immutable for image lifetime"): the descriptor is no longer wholly
  immutable; the secret cost, `secret_qualified` and the path are set once at start and immutable
  after. Changed in the same PR as the code; done.
- `docs/design/nrf-cc310.md` :537 (the Descriptor row, where `ecp_bridge.zig` rejects a zero
  cost): the zero-cost check moves to where the entry is made, and the CC310 descriptor sets its
  values at build time through the same shape. Changed in the same PR as the code; done.
- `docs/design/esp-openthread.md` §9, its binding table ("no entry binds nothing" for secret
  service, and the adapter declining a request on another revision): changed in the PR that
  implements question 3, with the code (AGENTS.md rule 8); done.
- `docs/design/openthread.md` §5: the sentences §5 amendment, Documents lists as changing with
  question 3's code, among them the declared costs ("measured maximum foreground costs for those
  modes"), which a triple served without an entry no longer meets and whose replacement text depends
  on David's choice of the no-entry cost (Declared costs), change in the same PR as question 3's
  code, and so do the ones that change with the exception, decided with the default. Done.

## Open questions

- B1 fallback: if G1 or G2 cannot be met for some optimize mode, that mode binds no secret entry;
  whether to ship such a mode at all is David's.
- H2 revisions before 1.2 and a second revision of one key: an entry serves one revision, checked
  at run time; the lookup key is `(chip, optimize, policy)`, the revision staying a fact of the entry rather than part of the
  lookup. Serving more revisions needs `Whole` to serve a set. For David.
- OpenThread's DTLS RNG discards DRBG errors (`CryptoSecurePrng`); the draw's checks catch a DRBG
  that writes nothing or stops between blocks. Drawing `mbedtls_ecp_mul`'s blinding from the image
  RNG instead (same generator, errors visible) would need a further §5 amendment; David's call.
- The H2's blinded configurations (decision 2) after their numbers. The H2's default is decided
  (Secret policy, Default): `secure_only` from revision 1.2, `blinded` below it and on a board the
  measured row does not cover, so `blinded` stays the H2's fall-back and an explicit choice. Bench
  #20 qualified neither blinded H2 configuration because G3's raw statistic did not detect its
  control within the bound, while the cropped one did at 4 cycles (Evidence, Qualification,
  measured). That run measured G3 in the first order, which bench #23's figures show leaving the
  H2's second passes cold, an inference from those figures and not measured apart (G3, Pass order;
  Why the first order was wrong). Bench #24's `secure_only` image on the ESP32-H2 v1.2 was built
  before the pass-order fix, so it too ran G3 in the first order: its control detected and its A/A
  steps passed, and Prepare's t was at or over the threshold (Values). Bench #26 ran G3 on the H2
  in the new order and it passed (Qualification, measured, bench #26). The code changed between the
  two runs as well as the order, so that this t was the first order's cold second passes is an
  inference, not measured apart. `blinded_secure` is recorded. `blinded` is inconclusive on F2's
  control alone and is not recorded; what is open is only a run with more F2 pairs for it.
- If a key fails with blinding: software, fixed-time padding, or no secret service on that key.
  Under the Secret policy such a key is not recorded (the parent session's reading of question 3a,
  below) and its OpenThread requests run on hardware, logged `no record`, so this question is about
  what the published result should lead to, not about a fall-back.
- Where the shared Welch accumulator lives, so the nRF and ESP self-tests import one copy
  (`examples/nordic/nrf5x/src/selftest/welch.zig` today).
- Secret policy. David's four questions, the follow-up 3a, his answers of 2026-12-28, and his
  message of 16:27Z the same day, which replaced the answer to question 1 and answered question 4
  for OpenThread; his words are quoted as he wrote them, and the parent session's reading of each is
  a separate line, not his words:
  1. Is the default blinded on every chip and revision (Default)?
     - David (12-28): "1) ok"
     - David (12-28, 16:18Z, a question): "it sounds like, when available, we should prefer security
       mode to blinding?"
     - David (12-28, 16:27Z, asked whether OpenThread on the H2 should run the security mode alone
       too): "yes, thread too.  one default and faster joins are both wins.  I'm not sure we need to
       physically measure all those chips if they have appropriately spec'd hardware.  Maybe we
       assume it's find if the spec-sheet says it is, but it won't hurt to verify the ones currently
       available to the bench and keep around a longer-term task to verify and potentially revert to
       blinding for chips who we've seen don't actually meet our security bar."
     - Parent's reading: decided, replacing "1) ok"; the default is `secure_only` on every chip and
       revision whose Espressif documentation specifies the mode, and `blinded` elsewhere (Default
       per chip). A documented-only row is the default without a measurement; the bench's chips are
       measured; a follow-up issue (#334) measures the rest and reverts any that fails.
  2. Does opting out need an explicit acknowledgement, plus a second one for `none` (How an
     application picks a value, `none`)?
     - David (12-28): "2) explicit, but not twice."
     - Parent's reading: decided; one explicit acknowledgement for any value other than the
       default, `none` included, and no second opt-in for `none`. The warning text stays in the
       docs and in the start log. This design names the acknowledgement
       `secret_policy_not_default` (How an application picks a value says why).
  3. If a setting has no qualification record on that chip, does OpenThread fall back to software
     and log it (Per consumer)?
     - David (12-28): "3) no, be optimistic."
     - Parent's reading: decided for a missing record; no software fall-back. A consumer runs the
       selected value on hardware even when that chip has no qualification record for it, and
       logs at start what it runs and the triple's record status, taken from the record entry
       only; the docs list the measured results and say which are recorded (Values).
     - Open from it, for David: the cost a triple without an entry carries (Cost without an
       entry); recommended, `test_cost`, refused by every admission limit.
     - 3a. Should the application's chosen setting always run on hardware, even where it has not
       passed our leak test on that chip, with a line in the log saying so?
       - David (12-28): "yes to your "always hardware" question"
       - Parent's reading: decided; a triple with no passing record runs on hardware and logs `no
         record`. The parent session also reads it as: only a passing run is recorded, and a run
         that finds a leak or is inconclusive is listed in Values (Record and lookup, Per
         consumer). The question asked about running on hardware, not about recording, so that
         part is the parent's reading, not David's answer.
       - Open from it, for David: read literally, the chosen setting always runs on hardware. That
         pulls against OpenThread running `blinded` in place of the chosen value under `none`
         (always, since §5 makes it ineligible) and under an explicit `secure_only` or
         `blinded_secure` on an H2 before 1.2 (Per consumer). OpenThread does run on hardware in
         each case, logged, but not the setting chosen. Whether that meets his answer is David's.
  4. Does OpenThread stay off `secure_only` until the H2 run has numbers, with BLE pairing allowed
     to use it sooner (OpenThread §5 and the one-call values)?
     - David (12-28): "4) how long until we get the real numbers? I'm fine w/ bluetooth pairing
       using it sooner."
     - David (12-28, 16:27Z): "yes, thread too.", quoted in full under question 1.
     - Parent's reading: decided; OpenThread runs `secure_only` wherever the image runs it, under
       the §5 amendment, which serves it with or without a record entry (§5 amendment). The question
       does not reach `none`, which stays ineligible for OpenThread under §5 with the amendment;
       OpenThread runs `blinded` under it.
  - Recommendations of this design that David has not been asked about: where the lookup by policy
    happens (Record and lookup), recommended, the build passes every policy's entry of the key and
    the provider selects candidate entries at comptime and the board's entry and cost at start;
    OpenThread under an explicit `secure_only` or `blinded_secure` on an H2 before 1.2 runs
    `blinded` (Failures name the revision), at the cost of linking `multiply_blinded` beside the
    security-mode path in every H2 image that selects one of them with OpenThread, and of a run-time
    revision rule in the provider that picks the path at start; the eFuse half of the default's
    choice on first use (Default); every explicit value, `blinded` and `secure_only` included,
    needing
    `secret_policy_not_default`, and `hal.ecc` refusing that option with no value (How an
    application picks a value); the §5 amendment serving `secure_only` without an entry, read from
    David's "assume it's find if the spec-sheet says it is" (§5 amendment); and an image that
    selects `none` building, with OpenThread on `blinded` (Per consumer).
  - If a chip's plain engine shows no F1 leak, so that `secure_only` cannot qualify (Qualification
    per value): more pairs, or a delay-injection control in place of the plain engine. On the H2
    v1.2 the plain engine's control detected, so this stays open for other chips and revisions.
- `EFUSE_ECC_FORCE_CONST_TIME`: its bit position (Register 5.13 and the H2 SVD, which does not
  name the field today), and reading it at qualification and at run time (Residual risk); whether
  the ESP32-P4 below revision 3 has the security mode.
