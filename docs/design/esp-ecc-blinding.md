# ESP32-C6/H2 ECC: blinded secret scalar multiplication (design)

Covers: modules/p256-ct/, modules/openthread/src/ecp_bridge.zig, modules/openthread/src/ecp_checks.zig, modules/openthread/test/g1_bridge.zig, modules/openthread/src/ecp_provider.c, port/espressif/esp/src/hal/ecc.zig, port/espressif/esp/patches/esp32_h2.zon, port/espressif/esp/patches/esp32_c6.zon, port/espressif/esp/src/hal/radio/ble/smp_hardware.zig, port/espressif/esp/src/hal/radio/ble/smp_p256.zig, port/espressif/esp/src/hal/radio/ble/controller_p256.zig, port/espressif/esp/src/hal/test_ecc.zig, examples/espressif/esp/src/ecc_multiply.zig, examples/espressif/esp/src/ecc_provider.zig, examples/espressif/esp/src/ecc_binding.zig, examples/espressif/esp/src/ecc_kat.zig, examples/espressif/esp/src/ecc_kat_rules.zig, examples/espressif/esp/src/ecc_feasibility.zig, examples/espressif/esp/src/ecc_feasibility_rules.zig, examples/espressif/esp/scripts/ecc_feasibility_power.py, examples/espressif/esp/scripts/check_engine_scrub.py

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
private key before this design: it runs on the blinded path on every build (BLE SMP adapter).

The software around the engine is part of the claim: the scalar arithmetic, the range checks and
the curve checks of secret values run in one constant-time P-256 primitive whose object code has no
conditional branch, predicated instruction or data-indexed memory access in any optimize mode an
image binds, and whose entry points no caller can inline (Constant-time primitive). The same
primitive has replaced std's P-256 field arithmetic in the OpenThread bridge's curve checks, which
branched on secret points on RV32 (Pre-existing defect). The primitive and the two-call request
sequence are shared code, so a later provider (the EFR32MG24 Secure Engine of the XIAO MG24)
supplies only an engine adapter (Shared code).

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
2. **H2 at revision 1.2 or later: open until measured (David asked for real numbers).** The H2
   qualification runs blinding with `SECURITY_MODE = 1` and blinding alone side by side, same
   classes, timings, t-tests and counter gate; the choice is David's from those numbers. Until then
   no H2 secret entry is recorded. Alternatives recorded: the security mode alone (ineligible under
   §5, which requires blinding), blinding alone, both.
3. **ESP BLE SMP on the blinded path in this stack (David).** `smp_hardware.zig` `key_pair` and
   `dh` call `multiply_blinded` with the SMP's own RNG and get their own qualification (Evidence).
   Alternative recorded: a separate issue after the Thread work.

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
  not the KAT image (`serves_secret`). In an image built with `ecc_security_mode` (the H2
  qualification image only; any other image refuses the option at compile time) `security_mode`
  sends `blinded_run` to `multiply_blinded_security_mode` while it is set; no other image has the
  setting.
- `examples/espressif/esp/src/ecc_binding.zig:Entry`, done: gains `secret_max_us`, refused at zero
  and under Debug.
- `examples/espressif/esp/src/ecc_feasibility.zig`, `ecc_feasibility_rules.zig`, done: the gates
  and the feasibility modes on the C6, and the `qualify` mode, the secret qualification of a key on
  the C6 and the H2, built as `openthread_ecc_qualify` (both chips) and
  `openthread_ecc_qualify_secure` (H2, with `ecc_security_mode`) (Evidence, Qualification, per
  key). `ecc_kat.zig` keeps the public qualification and declines `secret` requests.

## Invariants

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
  entry never reaches the accelerator: the record holds no secret entry and the request runs in
  software as today, by capability selection before acceptance.
- A BLE SMP request reaches the accelerator only through `multiply_blinded`, on every build: the
  private key never passes through `hal.ecc.multiply` (BLE SMP adapter).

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
| H2 security mode alone | Ineligible under §5 (a whole provider must blind with an RNG), absent on the C6 (`SECURITY_MODE` reserved, C6 TRM v1.2 §20.9 Register 20.5) and on H2 before 1.2 (ESP32-H2 Errata v1.4 §3.12, ECC-11400). |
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
`modules/p256-ct`, so the EFR32MG24 Secure Engine provider (XIAO MG24, Cortex-M33; prospective)
reuses it with only an engine adapter.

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
itself. The BLE SMP qualification (Evidence) measures that path; it does not gate it.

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
| `hal/ecc.zig` `multiply_mode`: `std.mem.order` and `allEqual` on the scalar, `canonical` on the point | SMP's private key and peer point today; EC-JPAKE's `P` if reused | secret callers use `multiply_blinded`, whose checks are `p256-ct` masks; `multiply_mode` stays for public callers |
| `smp_hardware.zig` `key_pair`: `std.mem.eql` of the private key with the debug key | the private key | constant-time equality mask, verdict branched on |
| `smp_hardware.zig` `key_pair`, `dh`: `ecc.multiply` with the private key | the private key | `multiply_blinded` (decision 3) |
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
| Revision differs from the bound one | `unavailable` before Draw (`Whole.run`) | | | | | | n/a |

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
| EFR32MG24 Secure Engine provider (prospective, Thread on the XIAO MG24) | not designed | `p256_ct.Blinded` over its own engine adapter; the core for its checks; G1 on Cortex-M33; its own qualification per key, the point class included | the engine contract above; its design names where `Q` lives and its on-chip counters |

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
  because §5 does not accept an engine mode in place of blinding, and the C6 has no such mode.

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
for the XIAO ESP32-C6 and the ESP32-H2, `openthread_ecc_qualify_secure` for the ESP32-H2), and has
not run on a board. The BLE SMP qualification and the host tests below still marked planned are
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
  before the first timed pass, so that each timed pass follows a pass of its own call whichever
  side is timed first. The samples are kept, streamed into the moments and added to F3's Prepare
  figure only after the second (`rules.run_pairs`; its host tests log a fake series' calls and
  fail unless each pair runs its prepare, one warm-up, its two passes and its record, in that
  order, and unless a failed warm-up ends the series before the pair's passes). The base series,
  the control steps and the A/A steps all take this order, as do F1, F2 and the F2 control (F,
  below). The rules above, the threshold, the 16-cycle bound, the crop and the pair count are
  unchanged: only where the series' bookkeeping runs has moved.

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
  - F2 control: needs a rerun in the new order, recommended before the C6's qualification is
    carried to it. In bench #20's order each timed pass followed a `Stream.add` and a term load;
    in the new order each follows a timed pass. That changes the noise both sides' samples carry,
    in a direction bench #20 cannot tell. The control met its target only at the target: 2,048
    cycles gave t1 2.87, 4,096 cycles 6.90.

  On the ESP32-H2, its G3 control failure was measured in the first order, which bench #23 shows
  leaves the H2's second passes cold; the H2's gates and its F2 controls need a run in the new
  order. The next qualification on either chip runs in the new order.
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
  `openthread_ecc_qualify_secure` (ESP32-H2 only, with the `ecc_security_mode` build option: a
  build option of this image, not a shipped default), on each chip, revision and optimize mode to
  bind. Its one input is the abort line; it stops at its time limit (210 minutes per configuration)
  and rests as the feasibility images do. In order:
  - G2 and G3 with their controls and A/A steps, as in `main`: they time the software core, which no
    configuration changes, so they run once.
  - F2 over the five classes at F2's pair count (`f2_pairs`, which F2's control needs, in place of
    the CC310's 256) in each configuration. The `_secure` image takes each pair's inputs in both
    configurations, blinding alone and blinding with `SECURITY_MODE = 1` in both calls (decision
    2), in a random order, each with its two sides in a random order: the two are interleaved in
    one sitting on the same inputs.
  - F2's control in each configuration, one sweep after the other.
  - F3 in each configuration: each sample's inputs in software and in every configuration, in a
    random order.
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

  A configuration qualifies when the gates pass (F0 on the chip), every compared result matches,
  the provider saw no fault but the injected ones, every part ran to its end, every F2 class
  passes both orders (the point class among them), its control detects within the target, and
  blinding is faster than software in every F3 operation. A t at or over 4.5 stands until its cause
  is found. The point class (the CC310's, with the second order) decides whether the key may take
  secret points; a key whose point class fails binds no secret entry and goes to David with its
  numbers, and no masking is added before he has them (Secret point). Per class the image prints:

  ```
  ESPECC whole_ttest_provider <class> config=<blinded|blinded_secure> n=<pairs> t1=<t> t2=<t> inner_t=<t> fixed_max_cycles=<c> random_max_cycles=<c> software_checked=<n> passes=<bool>
  ```

  and per configuration `ESPECC qualify secret config=<…> qualifies=<bool> gates=<bool>
  t_under_threshold=<bool> point_class=<bool> control_detected=<bool> faster=<bool> complete=<bool>
  max_run_us=<us> max_retry_hold_us=<us> secret_max_us=<us> revision=<rev>`, with its own
  `secret_qualifies_<config>` check. A passing key's entry is
  `{ chip, optimize, revision, public_max_us, secret_max_us }` with a comment naming the board and
  self-test; the binding checks the revision at run time (`ecc_binding.zig`). On the H2 no secret
  entry is recorded until David has chosen between the configurations from these numbers
  (decision 2). A change that can move the figures (Zig, Mbed TLS, OpenThread, the HAL, `p256-ct`,
  the adapter, the dispatcher) reruns it in the same PR.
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

## Open questions

- B1 fallback: if G1 or G2 cannot be met for some optimize mode, that mode binds no secret entry;
  whether to ship such a mode at all is David's.
- H2 revisions before 1.2 and a second revision of one key: the record serves one revision per
  (chip, optimize); serving more needs the key to include the revision and `Whole` to serve a set.
- OpenThread's DTLS RNG discards DRBG errors (`CryptoSecurePrng`); the draw's checks catch a DRBG
  that writes nothing or stops between blocks. Drawing `mbedtls_ecp_mul`'s blinding from the image
  RNG instead (same generator, errors visible) would need a further §5 amendment; David's call.
- The H2 configuration (decision 2) after its numbers.
- If a key fails with blinding: software, fixed-time padding, or no secret service on that key.
- Where the shared Welch accumulator lives, so the nRF and ESP self-tests import one copy
  (`examples/nordic/nrf5x/src/selftest/welch.zig` today).
