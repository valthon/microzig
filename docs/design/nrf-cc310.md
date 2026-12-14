# nRF52840 CryptoCell CC310 (design)

Covers: port/nordic/nrf5x/build.zig, port/nordic/nrf5x/build.zig.zon, port/nordic/nrf5x/src/hal/radio/ble/crypto.zig, port/nordic/nrf5x/src/hal/radio/ble/p256_job.zig, modules/openthread/src/crypto.zig, modules/openthread/src/owner.zig, modules/openthread/include/mbedtls-microzig-config.h, docs/design/openthread.md

## Purpose

A register-level driver for the Arm CryptoCell 310 on the nRF52840, written in Zig, used for
P-256 point arithmetic and SHA-256. Its two consumers are the BLE SMP crypto provider (LESC key
pair and DH key) and OpenThread's Mbed TLS (EC-JPAKE, ECDSA, SHA-256 under HMAC and HKDF).
It is a comptime opt-in: an image that does not ask for it builds to the same bytes as before.
It does not link Nordic's `nrf_cc310_*` libraries, does not take over AES (ECB already does it),
and does not replace the RNG peripheral as the entropy source. Issue #187.

## Code map

Planned files are marked (planned).

- `port/nordic/nrf5x/src/hal/cc310.zig` (planned): the handle, power (`ENABLE`), polled waits,
  fault reset.
- `port/nordic/nrf5x/src/hal/cc310/pka.zig` (planned): PKA SRAM layout, opcodes, modular
  arithmetic, P-256 point add, double, normalize and on-curve check.
- `port/nordic/nrf5x/src/hal/cc310/hash.zig` (planned): one SHA-256 compression per call over a
  RAM staging block.
- `port/nordic/nrf5x/src/hal/radio/ble/crypto.zig:ProviderWith`: SMP provider; gains a P-256
  backend chosen at comptime.
- `port/nordic/nrf5x/src/hal/radio/ble/p256_job.zig:Job`: the sliced software P-256 job; the
  CC310 job keeps its `Unit` shape so the slice budget and `last_unit` stay as they are.
- `modules/openthread/src/owner.zig:Owner`: gains optional `p256` and `sha256_block` hooks next
  to `aes` and `entropy`.
- `modules/openthread/include/mbedtls-microzig-config.h`: the ALT defines, behind the module's
  build option.

## Invariants

- No CC310 state survives a return to the main loop: every entry point enables the CC310, does
  its work, clears `RNG_ICR` then `ICR`, writes `ENABLE = 0`, and returns. The PKA SRAM is
  scratch for one call (one BLE unit, or one Mbed TLS multiplication between
  `mbedtls_internal_ecp_init` and `_free`).
- The CC310 is touched only from the foreground context that runs BLE `service` and OpenThread
  `process`; no ISR enters the driver (debug assert on IPSR).
- `CC_HOST_RGF.IMR` masks every source; the `CRYPTOCELL` vector (IRQ 42) keeps the default
  handler. Completion is polled, and every poll has a bound; a missed bound resets the engine,
  disables the block and returns an error.
- DMA sources and destinations are in SRAM; data from flash goes through a RAM staging buffer.
- A peer's public key is checked on the curve before any multiplication with it.
- An image without the opt-in is byte-identical to one built from the commit before the driver.

## Design tables

### Route (decision 1)

| Route | What it gives | Why not, or why |
| --- | --- | --- |
| `nrf_cc310_mbedcrypto` (PSA driver) | hash, MAC, AEAD, cipher, ECDH-secret | built against Oberon PSA Crypto (its changelog); needs `psa_driver_wrapper_hash_*` as external symbols, which Mbed TLS 3.6 has as static inline; OpenThread's Mbed TLS has no PSA core; the key-generation, sign and agreement entry points its headers declare are not in the archive; functions that take `psa_key_attributes_t` read a struct layout that cannot be checked, because the licence forbids disassembly |
| `nrf_cc310_mbedcrypto` legacy ALT | none | removed from the distribution with its ALT headers (changelog, 0.9.22) |
| `nrf_cc310_platform` alone | TRNG, CTR/HMAC-DRBG, one-shot SHA-256 | nothing for P-256; one-shot SHA-256 does not fit Mbed TLS's streaming hash; blocking calls |
| `nrf_cc310_bl` | streaming SHA-256, ECDSA verify | no sign, no point multiply; its Kconfig says it uses FPU registers, so it needs a hard-float image |
| **Register-level Zig driver** | everything the PKA, HASH and TRNG engines do | chosen: the PKA runs one opcode per register write, so a multiplication splits into units that fit the BLE slice budget, which a blocking library call cannot; no blob, no ABI or licence coupling |

Float ABI: the driver is Zig compiled for the image's own target. Were a Nordic library linked
(decision 1 alternatives), the matching variant is `cortex-m4/soft-float/no-interrupts`, not
`short-wchar`: its attributes (`Tag_ABI_enum_size: small`, 4-byte `wchar_t`, no VFP arguments)
match the soft-float MPSL and SDC archives the port links in `with_ble`.

### Operations and consumers

| Operation | Consumer | Today | With the opt-in | Hook point | Why |
| --- | --- | --- | --- | --- | --- |
| AES-128 block | OT frame and MLE security; BLE `e`, `ah`, `c1`, CMAC for `f4`–`f6` | ECB (`Owner.aes`; `mpsl_ecb` with BLE) | unchanged | — | ECB is already hardware and owned by MPSL in BLE images; CC310 AES needs DMA and power-up for one block |
| AES-CCM, AES-CMAC | OT frames, DTLS, PSKc | Mbed TLS over the AES block (frames) or `AES_C` (DTLS) | unchanged | — | short messages; the block cipher is the cost and it is already hardware for frames |
| SHA-256 | OT key derivation, DTLS, ECDSA hashing | Mbed TLS software | CC310 HASH, one compression per call | `MBEDTLS_SHA256_PROCESS_ALT` → `Owner.sha256_block` | every SHA-256 user in Mbed TLS (HMAC, HKDF, HMAC_DRBG, DTLS) goes through it; enabled only if measured faster (decision 3) |
| HMAC-SHA256, HKDF | OT key derivation, PBKDF2 | Mbed TLS | follows SHA-256 | — | CC310 HMAC only saves the pad XOR, done in software on CC310 anyway (TF-M driver) |
| P-256 point arithmetic | OT EC-JPAKE, ECDSA sign and verify (SRP) | Mbed TLS software (`ECP_NIST_OPTIM`) | CC310 PKA | `MBEDTLS_ECP_INTERNAL_ALT` with `DOUBLE_JAC`, `ADD_MIXED`, `NORMALIZE_JAC(_MANY)`, `RANDOMIZE_JAC`; no `ECP_NO_FALLBACK` | the EC-JPAKE gap in [openthread.md](openthread.md) table 5; `grp_capable` returns false when the hook is null or the curve is not secp256r1, so software stays the fallback |
| P-256 key pair and DH | BLE SMP LESC | `p256_job.zig` software units | CC310 PKA units of the same `Unit` shape | `ble/crypto.zig` P-256 backend | keeps the slice budget of [nrf-ble.md](nrf-ble.md) with fewer, shorter units |
| Random | BLE SMP, OT `Owner.entropy`, CTR_DRBG seed | RNG peripheral (BLE entropy pool; `hal.rng` without BLE) | unchanged | — | one entropy owner already exists; the CC310 TRNG would hold `ENABLE` on and block System ON IDLE while it samples (decision 4) |

ECDSA keeps `MBEDTLS_ECDSA_DETERMINISTIC`; no `ECDSA_*_ALT`, since the point hooks already carry
the cost, and Mbed TLS's config documentation warns that `ECDSA_SIGN_ALT` with the deterministic
option uses the HMAC-DRBG as its RNG. `ECP_INTERNAL_ALT` rules out `MBEDTLS_ECP_RESTARTABLE`
(`check_config.h`); OpenThread does not use restartable ECP, and its EC-JPAKE has no restartable
API, so the OpenThread multiplication stays one blocking call, made shorter, not bounded.

### Phases

| Phase | Entered by | Left by | Hardware state |
| --- | --- | --- | --- |
| Off | reset; every entry point's return | an entry point | `ENABLE = 0`; System ON IDLE allowed |
| Powered | entry point writes `ENABLE = 1`, masks `IMR` | an engine start; the exit sequence | clocks on, engines idle |
| Busy | an AES, HASH or PKA start | completion bit polled (`IRR` source or PKA status) | engine running; PKA SRAM blocked to the CPU while the PKA runs |
| Fault | a poll bound passes | `PKA_SW_RESET`, then the exit sequence | engine state unknown |

### Ownership

| Resource | Owner | Others |
| --- | --- | --- |
| CRYPTOCELL `ENABLE`, `CC_*` registers, PKA SRAM | the `hal.cc310` handle, during one entry-point call | nobody; MPSL does not reserve the CryptoCell (`mpsl.rst`, reserved resources) |
| CRYPTOCELL interrupt | none (masked) | — |
| ECB | MPSL in BLE images, `hal.ecb` otherwise | unchanged |
| RNG peripheral | BLE entropy pool, or `hal.rng` | unchanged |
| BLE job coordinates between units | the BLE provider, in RAM | the PKA is reloaded each unit, so an OpenThread multiplication between two BLE units cannot corrupt the job |

### Events × phases

| Event | Off | Powered | Busy | Fault |
| --- | --- | --- | --- | --- |
| entry point | power up | impossible (one context, no nesting) | impossible | impossible |
| completion bit | — | — | to Powered | — |
| poll bound passes | — | — | to Fault | — |
| CRYPTOCELL interrupt | masked | masked | masked | masked |
| BLE `service` or OT `process` wants the CC310 | starts its own call | cannot happen: the call has not returned | cannot happen | cannot happen |
| system reset | Off | Off (`ENABLE` resets to 0) | Off | Off |

### Entry points

| Entry point | Caller | Bound |
| --- | --- | --- |
| `pka.unit(job)` (BLE) | `ble/crypto.zig` step, from `service` | one unit inside the [nrf-ble.md](nrf-ble.md) slice budget; to be measured |
| `ecp_init` / point hooks / `ecp_free` (OT) | Mbed TLS inside `process` | one multiplication; to be measured |
| `hash.block(state, block)` | `mbedtls_internal_sha256_process` | one 64-byte block |

### Timing and size budget

| Item | Budget | Source |
| --- | --- | --- |
| BLE P-256 unit | inside the slice of [nrf-ble.md](nrf-ble.md) (one unit per `service` turn) | nrf-ble.md; per-unit time to be measured |
| BLE key pair and DH end to end | shorter than the software job | to be measured |
| OT EC-JPAKE round | shorter than software | to be measured; no Nordic table for CC310 P-256 was found, and a forum figure for CC312 is not used |
| SHA-256 block | faster than software including power-up and staging copy, or decision 3 leaves it off | to be measured |
| `ENABLE` power-up to first register write | to be measured | PS, CRYPTOCELL, Power and clock |
| Flash | the driver's own code; with the BLE backend, the software P-256 tables become dead and drop out | measured by size diff against the opt-out image; the Nordic archives it replaces are tens of KB each |
| RAM | one staging block and the BLE job coordinates; the PKA's 4 kB SRAM is inside the peripheral | PS, CRYPTOCELL, Internal memories |

### Spec rules

| Rule | Source | Where |
| --- | --- | --- |
| DMA reaches SRAM only, not flash or QSPI | nRF52840 PS, CRYPTOCELL, DMA | staging buffer |
| Clear `RNG_ICR` before `ICR`, then `ENABLE = 0`; System ON IDLE waits for `ENABLE = 0` | nRF52840 PS, CRYPTOCELL, Power and clock and Interrupt handling | exit sequence |
| PKA SRAM is not accessible while the PKA runs | nRF52840 PS, CRYPTOCELL, Internal memories | poll before every SRAM read |
| SHA-256 padding and length are the caller's (Mbed TLS) | FIPS 180-4 §5.1 | `hash.block` only compresses |
| Public key validation before use | SEC 1 v2 §3.2.2; Bluetooth Core Vol 3 Part H §2.3.5.6.1 | BLE DH and `ecp_check_pubkey` |
| Deterministic ECDSA | RFC 6979 | unchanged, Mbed TLS |
| HMAC, HKDF | RFC 2104, RFC 5869 | unchanged, over SHA-256 |
| CCM, CMAC | NIST SP 800-38C, SP 800-38B | unchanged |
| Entropy source | NIST SP 800-90B (CC310 TRNG claims it, PS feature list) | only if decision 4 changes |

## Same bytes

The opt-in is comptime and separate per consumer, the `with_ble` pattern in
`port/nordic/nrf5x/build.zig`: the BLE provider picks the CC310 backend from a HAL option, and the
OpenThread module adds the ALT defines and their C entry points only under its build option.
Without either, no CC310 symbol is referenced, so lazy analysis leaves the driver out.
`scripts/image_compare.sh BASE HEAD` over every `examples/nordic/nrf5x` image proves it, as it did
for the BLE work.

## Test plan (Seeed XIAO nRF52840)

- Known answers on the board, per operation: SHA-256 (NIST CAVP SHA byte vectors, short and long);
  P-256 point multiply and ECDH (NIST CAVP ECC CDH, P-256); ECDSA sign and verify (RFC 6979 A.2.5,
  CAVP SigVer); the Bluetooth Core Vol 3 Part H P-256 sample data through the SMP provider;
  `mbedtls_ecp_self_test` and `mbedtls_ecjpake_self_test` with the hooks on.
- Hardware against software: one image runs each operation both ways on random inputs from the
  entropy pool, compares the bytes, and reports DWT cycle counts; this decides decision 3 and
  fills the timing rows above. Off-curve and zero inputs are rejected on both paths.
- `ENABLE` reads 0 after every operation; a forced poll-bound failure leaves the block off and
  the next operation correct.
- The existing `selftest/p256.zig` and BLE gate run with the CC310 backend: LESC pairing with
  the ESP peer completes and the per-unit time stays inside the slice.
- An OpenThread joiner with the hooks joins a commissioner (EC-JPAKE over DTLS), and SRP
  registers (ECDSA); then the BLE and Thread coexistence image pairs and joins in one run.

## Prior art

| Source | Licence | What it solves | Reused | Why this differs |
| --- | --- | --- | --- | --- |
| nrfxlib `crypto/` (`nrf_cc310_platform`, `_mbedcrypto`, `_bl`) | Nordic 5-Clause; clause 5 forbids disassembly | the vendor driver | ABI facts from `nm` and build attributes only | see the route table |
| Zephyr `entropy_cc3xx` and `nrf_security` (sdk-nrf) | Nordic 5-Clause glue | CTR-DRBG entropy; PSA driver selection | the single-priority rule (`CC3XX_ATOMIC_LOCK` Kconfig) as one-context reasoning | Zephyr links the PSA library through an Oberon core this tree does not have |
| TF-M `tf-psa-crypto-drivers`, `vendor/arm/cc3xx/low_level_driver` | BSD-3-Clause | register-level AES, hash, PKA, EC, ECDSA, ECDH, TRNG, with `CC3XX_CONFIG_HW_VERSION_CC310` branches (PKA SRAM size, no HMAC XOR, DMA masks) | the reference for register sequences and opcode use | blocking C calls; this driver splits the PKA work into units; its CC310 EC path's test coverage is unverified |
| Mbed TLS ALT and PSA driver wrappers | Apache-2.0 | the hook points | `SHA256_PROCESS_ALT`, `ECP_INTERNAL_ALT` with run-time `grp_capable` fallback | PSA wrappers need a PSA core |
| OpenThread PR #2628 (nRF52840 CryptoCell) | BSD-3 glue over a closed SDK library | AES, whole-module `ECP_ALT` and SHA-256 ALT | the choice of SHA-256 and ECP as the worthwhile targets | the library it used is gone; whole-module `ECP_ALT` drops the software fallback |
| Adafruit_nRFCrypto | MIT wrapper over a hard-float blob | Arduino hash, HMAC, random, ECC | nothing | hard-float only |
| `ble/p256_job.zig`, `ble/crypto.zig` | this tree | sliced P-256 under MPSL timing | the `Unit` shape, the slice budget and the provider interface | the arithmetic moves to the PKA |
| `hal/rng.zig`, `ble/entropy.zig` | this tree | the entropy owner | kept as the only entropy source | — |

## Shared patterns

- [nrf-ble.md](nrf-ble.md): the single foreground context, the slice budget, MPSL's resources.
- [openthread.md](openthread.md): `Owner` hooks and the hardware-crypto table.
- [interrupts.md](interrupts.md): vector tables and default handlers; this driver installs none.

## Evidence

- Design only; the tests in the plan above become this section's entries when the driver lands.

## Open questions

Decisions for David, each with a recommendation:

1. **Route.** Recommended: the register-level Zig driver. Alternatives: compile TF-M's BSD C
   driver as a dependency (less new code, but blocking calls and no slicing), or link
   `nrf_cc310_platform` for TRNG and DRBG only (does not reach P-256).
2. **Mbed TLS hook for P-256.** Recommended: `ECP_INTERNAL_ALT` (point hooks, software fallback
   kept). Alternative: whole-module `ECP_ALT` as in OpenThread PR #2628.
3. **SHA-256 on CC310.** Recommended: build the hook, enable it only if the hardware-against-software
   comparison shows a gain per block.
4. **Entropy.** Recommended: keep the RNG peripheral as the single source; leave the CC310 TRNG
   unused.
5. **Hardware fault policy.** Recommended: fail the operation (Mbed TLS `HW_ACCEL_FAILED`, SMP
   `CryptoFailed`) rather than fall back to software mid-operation.
6. **nrfxlib v3.4.3.** Its `crypto/` change is documentation only (binaries identical to v3.4.2);
   the rest is MPSL front-end-module libraries. This design links no nrfxlib crypto, so it does not
   need the bump. Recommended: move the port's pin in a separate port-maintenance PR.
