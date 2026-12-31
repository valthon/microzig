# Thread over OpenThread

Covers: modules/openthread/, drivers/src/base/IEEE802154_Radio.zig, drivers/src/kv_store.zig, modules/foundation-libc/

## Purpose

`modules/openthread` runs a Thread node on any chip whose HAL implements
[`IEEE802154_Radio`](ieee802154.md)
([#50](https://github.com/valthon/microzig/issues/50)). An application picks a role at build time:
an FTD (router, leader, parent of sleepy children) or an MTD (end device, sleepy or not). The same
package later builds the RCP role ([#51](https://github.com/valthon/microzig/issues/51)), so the
files that role needs depend on nothing else in the package.

A node does not go through lwIP: OpenThread carries its own IPv6, UDP, CoAP, DNS and SRP.
[Thread border router](thread-border-router.md) joins the package to lwIP and a second network.
nRF52840 comes first, then ESP32-H2. Nothing in the package names a chip.

The radio-only `rcp` role shares the adapter and alarms. Its host owns the Thread stack and
settings, and the radio adapter remembers spent counters across Spinel resets. See
[OpenThread radio co-processor](openthread-rcp.md).

## Decisions

### 1. Wrap OpenThread

| | Wrap OpenThread | Write a Thread stack in Zig |
| --- | --- | --- |
| Scope | a platform layer: radio, alarms, settings, entropy, crypto hooks, logging | MLE, 6LoWPAN, mesh routing, network data, DTLS with EC-JPAKE, CoAP, SRP, and the same platform layer |
| Interoperability | the stack the other vendors ship, so a defect found here is in our platform layer | every defect is ours to find against their stack |
| Right to build it | BSD-3-Clause, plus Mbed TLS under Apache-2.0 | needs the Thread specification, whose download agreement grants no right to implement it |
| RCP (#51) | upstream source, same platform layer | Spinel as well |
| Cost | C++ in the build; a node takes a large share of a small chip's flash | years |

The trial build behind this choice compiled OpenThread's core and Mbed TLS with Zig's own C and C++
compilers for Cortex-M4 and RV32, with no C++ standard library and no static constructors. It fits
an nRF52840 and an ESP32-H2 with most of the flash left.

**Licences.** Both are build dependencies, never vendored. Mbed TLS is dual-licensed and we take
Apache-2.0. The module's README carries what a firmware author owes: the BSD and Apache notices in
the product's documentation. It also says what neither licence covers. The Thread Group states that
membership is necessary to ship Thread technology, and OpenThread's `NOTICE` reserves members'
patents. That falls on whoever ships a product, whichever stack it runs, and is why we neither
claim certification nor use the Thread mark for our own code.

### 2. Versions

OpenThread's newest monthly release, pinned by tag (v2026.12.0 at design time), with the Mbed TLS
that release pins (3.6 LTS). Mbed TLS 4 is newer, but OpenThread selects 3.6, and its DTLS and
EC-JPAKE code is tested against that. GitHub's archive omits submodules, so each is its own
`build.zig.zon` entry. Both are lazy: an image without Thread fetches neither.

### 3. Thread 1.4 from the start

Every build reports Thread 1.4, the version OpenThread implements. A node that reports 1.2 or later
invites IEEE 802.15.4-2015 frames: its CSL children, and neighbours probing link metrics, send them
(`message_framer.cpp:PrepareMacHeaders`, gated by `mle.cpp:IsCslSupported` on the parent's version).

So a chip ships Thread only once its driver has enhanced ACK with security, timed transmit and
receive, and `receive_after_transmit`, which leaves the receiver on after a transmission with no call
from the node ("After a transmit"). `Node.init` refuses a radio without them. The nRF52840, ESP32-C6 and
ESP32-H2 drivers have them when built with `ieee802154_enhanced`. That driver work has its own design,
[ieee802154-enhanced.md](ieee802154-enhanced.md), and [esp-openthread.md](esp-openthread.md) for the
ESP chips. The consumer trace in the first says how each 1.4 platform call maps to the radio; the
tables below say when. Reporting 1.1 would let a node ship without them, but also without CSL and
link metrics.

**Without timed operations.** Only CSL uses timed transmit and receive (`sub_mac_csl_receiver.cpp`,
`csl_tx_scheduler.cpp`). A radio shared with another protocol may be unable to promise them, as on the
ESP32-H2 with Bluetooth LE ([esp-openthread.md](esp-openthread.md#12-coexistence-on-the-c6)).
For such a radio the build option `csl` turns off both the CSL transmitter and the CSL receiver.
`Node.init` then does not ask for the timed operations, and `otPlatRadioGetCaps` does not report them.
Everything else stays required, and the node still reports 1.4. Its parent responses omit the CSL
accuracy, and it ignores the CSL elements in a child's frames, so a child that listens only on a CSL
schedule needs another parent. Children that poll are served as before. The option is on by default, so
that a radio without timed operations is refused unless the image has given CSL up. The RCP has no such
option: its host holds the CSL schedule.

### 4. One context, no RTOS

Every `ot*` call, and every `otPlat*` call back, runs in one foreground context. The radio's
`notify` hook sets a flag and nothing else. An RTOS application gives the node one task.

### 5. One hardware-crypto provider

Hardware references used below are the ESP32-C6/H2 Technical Reference Manuals v1.2, cited by
section in the consumer trace; the RP2350 Datasheet, build 2026-11-19, §§12.13.2 and 12.13.5;
and the nRF52840 Product Specification v1.11,
[CRYPTOCELL](https://docs.nordicsemi.com/r/bundle/ps_nrf52840/page/cryptocell.html), Usage, Power
gating, HASH engine, PKA engine and Direct memory access (DMA). Register-level implementation
sources beyond those manuals remain cited in the individual port designs.

The image supplies one `openthread_crypto` descriptor in its root, defaulting to the
module's software provider when absent. The descriptor is immutable for the image's lifetime
except the secret whole-multiplication cost, which a provider whose cost depends on the board sets
once at its start, before OpenThread's first request, and never after (`provider.Multiply`). It binds an associated streaming `Sha256` type, optional
P-256 capabilities, and a fault policy. Every Mbed TLS context in the image uses this provider.
There is no per-node crypto hook, alternate root hook family, or build-time choice between
them. The build derives the ALT definitions from this one configuration. Its
provider metadata (capabilities and hash storage layout) is checked against the image descriptor
at compile time; mismatches fail compilation rather than selecting a second route. Multiple
capabilities may coexist; they do not define competing C symbols. The module imports no HAL:
the image wires port functions into adapters with the structural contracts below.

AES remains the existing per-node `aes` block callback behind `otPlatCryptoAes*`; radio security
and entropy remain their existing interfaces. They have different ownership and are not a third
route for SHA or ECP. In particular the provider does not replace `otPlatEntropyGet` or acquire
entropy from inside a powered CC310 bracket.

#### Operation levels and Mbed TLS boundary

Keep OpenThread v2026.12.0's Mbed TLS 3.6.8 dependency for this design, rather than migrating to
Mbed TLS 4/PSA at the same time: the configured DTLS EC-JPAKE and legacy ECP call graph are the
consumers being served. Sources of the following software contracts are Mbed TLS 3.6.8
[`ecp.c`](https://github.com/Mbed-TLS/mbedtls/blob/v3.6.8/library/ecp.c),
[`ecp_internal_alt.h`](https://github.com/Mbed-TLS/mbedtls/blob/v3.6.8/library/ecp_internal_alt.h),
[`sha256.h`](https://github.com/Mbed-TLS/mbedtls/blob/v3.6.8/include/mbedtls/sha256.h),
[`check_config.h`](https://github.com/Mbed-TLS/mbedtls/blob/v3.6.8/include/mbedtls/check_config.h)
and this tree's `include/mbedtls-microzig-config.h`. The implementation rechecks the dependency
pin and these boundaries before changing code; no dependency bump is part of this round.

| Boundary | Decision and reason |
| --- | --- |
| `MBEDTLS_SHA256_ALT` | Use a full streaming context replacement, including init, starts, update, finish, clone and free. Mbed TLS retains HMAC/HKDF/DRBG/DTLS composition. ESP and CC310 can implement it over their block functions. RP2350 cannot load a chaining state: `SUM0`–`SUM7` are read-only (RP2350 Datasheet §12.13.5, register list), so a mandatory compression hook would exclude it. |
| `SHA256_PROCESS_ALT` | Delete this module-level route. It is adequate for ESP and CC310, but cannot represent a hash that leases a non-restorable engine between updates. A block helper remains an adapter implementation detail. |
| `mbedtls_ecp_mul[_restartable]` overrides | Keep one module dispatcher at all four public multiply/muladd names, using the ESP force-include/rename technique. A validated whole multiply is preferred when the provider supports the request's secrecy mode and takes the term: every term, or every term but those by the group's generator object, as the descriptor says. The dispatcher reads no coordinate to decide, since the point of a secret request may be secret. This uses ESP's scalar engine and the CC310 job without constructing a new scalar algorithm in the module. |
| `MBEDTLS_ECP_INTERNAL_ALT` | Use double, add-mixed, normalize and normalize-many behind the same dispatcher when steps exist. This preserves Mbed TLS's comb, scalar handling and randomization for CC310. No hardware `RANDOMIZE_JAC`; RNG runs outside brackets. No `ECP_NO_FALLBACK`: missing capabilities are ordinary software work. |
| Multiply-add | A module composition, not a required hardware method. Validate both terms first. Through the public verification entry, with both scalars above one: two terms the provider takes use two whole multiplies and the software addition; one such term uses one whole multiply, then the private software copy computes the other term and the sum on a freshly loaded group, with the whole result as a term of scalar one; no such term uses Mbed TLS's point-step path. Through the default entry (secret), a term is taken when the provider binds `secret`, takes the term and the term's own scalar is above one, decided from `check_term`'s constant-time magnitude; its whole multiply gets the image RNG (below), and the other term and the sum run in the private software copy as above; with no such term the request uses the point-step path. ECDSA verification and EC-JPAKE both reach it; a multiply-only hook alone is insufficient. Do not add a native muladd slot before there is a consumer that benefits. |
| `MBEDTLS_ECP_ALT` | Reject whole-module replacement: it would duplicate group/MPI/key management and software support merely to change arithmetic. |
| PSA drivers | Reuse capability and multipart-context concepts, not the PSA ABI. This configuration has no PSA core; moving to it would also require tracing the configured legacy EC-JPAKE path. A future PSA migration must prove that coverage, not assume that an ECDH/sign driver accelerates EC-JPAKE point operations. |

Both ECP adapter levels are implemented once in the module. The public dispatch overrides and
`ECP_INTERNAL_ALT` may be enabled together. The `sha256_block` and
`p256_multiply` build options, and the separate routes they selected, are deleted. Mbed TLS 3.6.8
`check_config.h` forbids `ECP_INTERNAL_ALT` with `ECP_RESTARTABLE`; this module keeps restartable
ECP disabled for the combined provider. A non-null restart context never silently loses its
semantics: reject it as unsupported in this configuration. This is not a cooperative ECP API.

A software retry must be hardware-free. Compile a private, fully namespaced software copy of
upstream `ecp.c` with internal ALT disabled for the fallback and reference tests; namespace every
external ECP symbol, not just the four dispatch names. The normal ECP copy retains internal ALT.
Reuse the existing forced-include mechanism without editing the cached dependency. Link-time
binding tests must prove key generation and internal callers reach the public dispatcher and
that private software retries cannot re-enter point hooks. The normal scalar bodies are renamed
separately from the private software namespace, so the dispatcher can call the step-enabled
scalar path without recursing. Four public names still have exactly one strong definition.
Dead-code elimination drops unused
private functions; measure the flash cost rather than claim it is free. This avoids a mutable
module-global "disable acceleration" flag, which would misroute nested calls and host instances.

#### Provider contract

This is a structural contract, not a new general-purpose crypto framework in `drivers/base`.
`Scalar` is 32-byte unsigned big-endian; `Affine` is two such coordinates; `Jacobian` is three,
with x = X/Z², y = Y/Z³. Coordinates are canonical field elements below p. Infinity is explicit
at the module boundary (Z = 0 for Jacobian), never an all-zero affine sentinel. Outputs are
staged before assignment, so Mbed TLS output/input aliasing works. Staging, the commit on
success only and the tracking of the caller's RNG status belong to an image with either P-256
capability, and do not depend on which requests the whole multiply takes: an image whose whole
multiply serves no mode keeps them through its steps. An image with neither capability runs
upstream Mbed TLS on the caller's output.

| Member | Arguments and result | Obligation |
| --- | --- | --- |
| `Sha256` (associated context type) | `init`, `starts`, `update(bytes)`, `finish(out[32])`, `clone_into(dst)`, `free` | Starts at the SHA-256 IV; owns count, partial block and any lease. No allocation. Clone is an independent continuation, not a copied lease. Free is idempotent and wipes state. The adapter implements the complete Mbed TLS SHA API, including one-shot calls; SHA-224 is rejected since this image does not enable it. |
| `p256.multiply` (optional) | `run(scalar, affine, secrecy, rng) -> Affine`; `generator: bool`, true unless the descriptor says otherwise | Scalar 1 ≤ k < n, finite valid point. `secrecy` is `secret` or `public`; secret service requires constant-time control flow and blinding, or the documented constant-latency engine of the exception below, and treats the point as secret like the scalar: EC-JPAKE multiplies by a point derived from its shared secret (Mbed TLS `ecjpake.c:749-750`). The RNG is the exact Mbed TLS callback/context, with its errors preserved; for a secret muladd term, which carries no caller RNG, it is the image RNG. `generator` false leaves terms by the group's generator to steps/software. The dispatcher recognises such a term by the address the caller passed (`point == &group->G`), never by comparing coordinates, and the provider gets no callback that sees a point before `run`, so no route decision reads a value that may be secret. Absence, an unbound mode or a term not taken routes to steps/software before hardware starts. |
| `p256.steps` (optional complete set) | `double_jac(out, in)`, `add_mixed(out, jac, affine)`, `normalize_jac(inout)` | Same meanings as the existing CC310 steps. Double accepts infinity; mixed add handles equal/opposite operands. Glue handles input infinity by copying, rejects mixed Q.Z other than 0/1, and canonicalizes result infinity to Mbed TLS (1,1,0). Normalize requires nonzero Z. `normalize_jac_many` validates the entire table before calling normalize per entry. |
| `fault_policy` | `{ sha256, p256 }`, each `fail` or `retry_software`; both default `fail` | Immutable per image, selected by the image author, not by a node or an untrusted request. Applies to all methods of that operation family. No caller-by-caller weakening during DTLS or signing. |

All fallible adapter methods report one common tagged failure: `unavailable` (before
acceptance only), `invalid_input`, `rng_failed` carrying the original C RNG status, `hardware_fault`
(including bounded timeout), or `cleanup_failed`. MPI allocation errors remain in the C glue;
providers allocate nothing. HAL-specific errors map once in the image adapter, without discarding
the acceptance distinction. A late Busy is a hardware failure, never a reason to resume halfway
through an operation in software. The descriptor supplies an image `fatal` callback for cleanup
failure; hardware bindings must provide it even if no Node is active. Software-only defaults do
not need hardware cleanup. There is no module-global error slot for RNG failures.

The descriptor also declares which whole-multiply secrecy modes meet the contract and, for each
of those modes, either its measured maximum foreground cost or, where no qualification has
measured one, a cost no admission limit accepts; a provider may set the cost once at start,
before the first request, from facts of the board. These are admission facts, not runtime
promises that interrupts cannot delay a call. A provider cannot declare secret support from a
HAL function's name: only blinding with the passed RNG, or a vendor document of constant-latency
point multiplication under the exception below, grounds it. An absent SHA accelerator uses the module software `Sha256`;
an absent P-256 capability uses upstream software. No nullable required hash callback.

Acceptance is the first hardware mutation after a successful engine claim. Buffering input in
RAM does not accept hardware work; a later claim can still select software. Unsupported mode or
revision is checked before that point. Once a hash owns a lease, losing that ownership or finding
its clock gated is a fault, not initial unavailability. Policy handling lives in the common
adapters/dispatcher; the HAL reports facts and completes cleanup, without choosing recovery.

The Mbed TLS `sha256_alt.h` context contains inline storage for the selected associated type,
with no heap allocation or hidden singleton hash state. Build metadata supplies storage size and
alignment to the C header; Zig compile-time size/alignment assertions and C static assertions
check the same values for the target, including cross builds. The wrapper handles the C API's
void clone/free: cloning first releases any destination lease (self-clone is a no-op), then a
healthy snapshot produces an independent continuation, while snapshot failure or cloning a
failed context records a sticky error in the destination. A cleanup failure that cannot end
hardware access invokes the application's fatal handler before freeing storage. It must not
return a dangling hardware borrow.

SHA clone never steals a lease. RP2350 takes a stable `to_software` snapshot for the destination,
leaving the original owner unchanged (RP2350 Datasheet §12.13.2, intermediate digest after each
block; §12.13.5, `SUM` registers; [RP2350 design](rp2350-sha256.md), ownership and snapshot tests).
A context that cannot acquire hardware starts in software. If exporting a healthy snapshot can
itself fault, record the error in the destination, so later update/finish fails even though
Mbed TLS clone returns void. Do not copy a peripheral owner token with a C structure assignment.

#### Faults, validation and side channels

| Situation | Required result |
| --- | --- |
| No capability, unsupported revision/secrecy, a generator term the provider does not take, or engine busy before acceptance | Select steps/software. This is capability selection, not recovery after a hardware fault; it is permitted under `fail`. Never wait for another hash context's lease. |
| Invalid scalar, noncanonical/off-curve public point, forbidden infinity, malformed mixed point | Return the Mbed TLS input/key error before dispatch. Do not retry invalid input or reduce a scalar/coordinate to make it valid. Preserve muladd's upstream special scalar rules (0 and ±1), identity results and aliasing through software shortcuts. |
| RNG failure, allocation failure in Mbed TLS conversion | Propagate the corresponding error, never retry as a hardware fault, never select software as if the provider were unavailable, and never start hardware with a scalar that is not fully blinded. An image-RNG failure is `MBEDTLS_ERR_ECP_RANDOM_FAILED`. A private software retry obtains any new blinding randomness through the original RNG; it does not reuse a failed draw. |
| Accepted hardware operation times out, faults, or reports an impossible result | Clean up; default `fail` maps to `MBEDTLS_ERR_PLATFORM_HW_ACCEL_FAILED`. Under explicit `retry_software`, recompute from intact original inputs only after cleanup. A bad hardware output is a fault, not a bad peer key. |
| Cleanup cannot prove DMA/access ended | Fatal before releasing borrowed storage. Software retry cannot make continuing hardware access safe. |

CC310 images select `fail` for both families, preserving [CC310 decision 5](nrf-cc310.md#open-questions).
ESP images explicitly select `retry_software` for both, preserving their valid-operation recovery
behaviour while ceasing to hide input/RNG errors. Policy lives in the image descriptor, not in
port glue. The hardware image supplies diagnostics storage in its descriptor. The common
adapters count hardware faults (including rejected hardware output and fatal cleanup failures)
and attempted software recovery separately for SHA-256 and P-256. Initial unavailability,
input errors and RNG errors are outside these counts. The counters contain no secrets and
can be sampled independently, including by the CC310 KAT.

ECP retry also isolates Mbed TLS's mutable group precomputation. Preserve original operands
before dispatch, compute into temporary output, and discard any group cache produced by a failed
accelerated call. Retry with a fresh software group loaded for the same supported curve, not
with a possibly partial precomputation table. Reinitialize the affected cache before later use.
Allocation or group-load failure still returns its own error; it is not success with stale output.

SHA retry needs more than a software digest of the last block. A retry-enabled context retains
a valid pre-call checkpoint (chaining words, total bytes, tail) before any hardware mutation;
update retries that checkpoint with the same complete input slice. Finish retries from its
pre-padding checkpoint, exactly once. No partially advanced digest is committed. RP2350's
non-restorable engine can export such a checkpoint while healthy; after a fault, reconstructing
the *lost* prefix from `SUM` is forbidden. If no safe pre-call checkpoint exists, fail, regardless
of policy. In `fail` mode an error poisons that hash through finish; only free/starts can reset
it. Free/starts first end any lease. Mbed TLS owns protocol-level retry or handshake failure.

Secret scalar multiplication must retain constant-time software control flow, memory access
and register selection, and Mbed TLS's blinding guarantee, which for the requests of the
exception below the vendor's latency claim replaces. For RNG-bearing scalar calls, step
providers receive randomized projective points from Mbed TLS, without `f_rng` inside a bracket. Whole providers must use the
passed RNG for an established blinding implementation of their own; ignoring it is ineligible
for secret service, even on a constant-latency engine. One exception: a whole provider may serve
secret requests without the passed RNG on an engine whose vendor documents constant-latency point
multiplication for the mode it uses, on the chip and revision the request runs on. A record entry
for that policy is made only once its qualification has passed F1 on the path, with the plain
engine's F1 detecting, the Q-window wipe on the path, and every part that path needs, the point
class included. Without such an entry the provider serves the request at the cost it declares for
a mode no qualification has measured and logs that the mode has no record. A provider that
ignores the RNG on any other engine stays ineligible. On that path the RNG is passed and never
called, and the RNG rules apply to the blinded values only. The former ESP whole hook dropped this
RNG; the ESP binding now serves secret requests on `hal.ecc`'s secret path by the image's secret
policy ([ESP ECC blinding](esp-ecc-blinding.md), Secret policy).
C6's mode is variable latency; H2 revision ≥1.2 has a security mode (C6 TRM v1.2 §20.9 Register 20.5; H2 TRM
v1.2 §20.4.3). Those are hardware features, not a proof of the provider's side-channel safety.
The ESP contract is the blinded multiplication of
[esp-ecc-blinding.md](esp-ecc-blinding.md), and on the H2 from 1.2 the security mode alone
(`secure_only`) under the exception; a secret entry is recorded only once its policy passes its
gates and qualification, and a policy without one is served at the cost no admission accepts,
logged as `no record`. Software that handles secret
values around a provider (scalar arithmetic, range and curve checks, including the bridge's
`valid_jacobian`) must be branch-free and free of memory accesses indexed by data in the object
code of every target and optimize mode the image binds, must scrub the stack below a check of a
secret once it has run (`p256-ct`'s `on_curve_scrubbed` and `equal32_scrubbed`), and must not be inlined into a caller
built at another mode, shown by a disassembly gate built from its callers; source-level masks are
not enough on RV32, where the compiler turns selects into branches. A whole provider that passes
the request's point to its engine unmasked gets a record entry for secret service only on a key
whose whole-call point class passes, first and second order
([ESP ECC blinding](esp-ecc-blinding.md#secret-point)); without one an ESP key is served at the
no-entry cost and logged as `no record`. CC310 does not pass the point unmasked: it
starts from a projective point behind its randomizing bracket ([CC310](nrf-cc310.md)).

The image RNG is OpenThread's crypto generator, `otPlatCryptoRandomGet`: a CTR_DRBG seeded by
`otPlatCryptoRandomInit` from `otPlatEntropyGet` (the TRNG, per port), reseeded from the same
source at Mbed TLS's reseed interval. A seed that fails is not caught downstream: the
`OT_ASSERT` in `otPlatCryptoRandomInit` compiles to nothing in release images (assertions default
off under `NDEBUG`, which Zig defines for C in ReleaseSmall and ReleaseFast), and the unseeded
generator then emits a fixed stream without an error until its first reseed. So every `otPlatEntropyGet` an image links
fills the whole buffer or does not return; this package's implementations call the adapter's
`noreturn` `fail(.entropy)` on any entropy error
([ESP ECC blinding](esp-ecc-blinding.md#rng-contract)). The dispatcher adapts it to the `f_rng`
shape, mapping any OpenThread error to `MBEDTLS_ERR_ECP_RANDOM_FAILED`.
It is used only for secret muladd terms, which Mbed TLS's muladd API gives no RNG. Public ECDSA verify can use
the whole engine. Treat every EC-JPAKE multiplication and muladd as secret-capable data,
including calls lacking `f_rng`; API shape does not prove secrecy. The default public ECP
symbols classify every request as secret. To retain public verification acceleration without
misclassifying EC-JPAKE, a force-included header on `ecdsa.c` alone redirects its
`mbedtls_ecp_muladd_restartable` call in `ecdsa_verify_restartable` to a module-private public
verification entry. That entry calls the same dispatcher with `public` classification. Binding
tests prove signing and `ecjpake.c` never use this entry; dependency updates recheck the call
sites. No global current-operation flag or guess based on RNG presence is used.

Mbed TLS retains its upstream software/step composition for unclassified muladd terms the
provider does not take, and for the addition of a muladd's two products. Its muladd API does not
offer the constant-time guarantee of RNG-bearing `ecp_mul`; blinding the taken terms with the
image RNG, and retaining the legacy addition, is not a new claim that the whole protocol is
constant-time. The provider must
not add secret-dependent branches or remove existing randomization. No new scalar algorithm
is designed here.

Validate external points with the upstream P-256 public-key checks (SEC 1 v2 §3.2.2), and
scalars with the matching upstream operation contract. Check successful hardware outputs for
canonical coordinates and curve membership before committing them; infinity from muladd is a
legal group result where the upstream caller permits it. Wipe temporary scalar, point and hash
buffers on every path. Functional vectors and timing measurements are implementation evidence,
not claims of physical side-channel or fault-injection resistance.

#### Scope, lifetime and timing tables

Image scope follows Mbed TLS's context-free C entry points and singleton engines, rather than
`owner.current()`. Hash contexts own their state; Mbed TLS callers need not be inside a node
callback. A host test root supplies the same descriptor explicitly; no `builtin.is_test` import
of a particular test file. Multiple host nodes share it and have separate hash contexts. Before
HAL init and after HAL deinit, adapters report unavailable before touching registers. HAL
teardown is allowed only after all contexts have freed their leases. Calls are synchronous and
foreground-only: inputs are borrowed through return, no pointers escape, there are no completion
queues, notifications or ambiguous completions. ISRs never call the provider. Port singleton
lease/lock state stays in the HAL under ARCHITECTURE.md's hardware-owner exception.

| Phase | Enter / exit | Owner |
| --- | --- | --- |
| Unavailable | boot or HAL deinit / HAL init | application; calls select software without MMIO |
| Ready | init, successful terminal or cleanup / accepted call | foreground |
| Running | validated call / success or fault cleanup | foreground holds buffers; HAL arbitrates engine |
| Hash retained | starts, clone or successful update / next update, clone, finish, free | hash context; RP2350 may retain engine; ESP/CC310 retain only RAM state |
| Failed hash | accepted hash fault under fail policy / starts or free after cleanup | context, with sticky error |

| Mutable resource | Writer / reader | Guard and lifetime |
| --- | --- | --- |
| Descriptor and policy | image configuration / all calls | immutable for image lifetime, except the value `p256.multiply.secret_max_us` points at, which the provider writes once at its start, before OpenThread's first request (ESP: also its record status and path, [ESP ECC blinding](esp-ecc-blinding.md), Secret policy), and which is immutable after |
| Hash state, checkpoint, sticky error | caller / same context's calls | one foreground caller per context; from init to free |
| Result candidate and scalar bytes | dispatcher / conversion | stack, wiped before return; commit on success only |
| Engine state and hash lease | HAL / adapter | HAL lock/generation rules; no module-global routing flags |

| Event | Ready | Running | Hash retained | Failed hash |
| --- | --- | --- | --- | --- |
| Engine done | no pending request | observe status, validate, commit | observed before retaining snapshot | ignored after cleanup |
| Error or timeout | no pending request | bounded cleanup then policy | snapshot failure poisons clone destination; also source if its state is lost | sticky error, cleanup still required |
| Completion latched during critical section/preemption | no pending request | reconcile error and completion before timeout result or reuse | no unread DMA permitted across return | cleanup drains/clears before reuse |
| Concurrent engine claim | HAL may grant | Busy to contender, never spin | Busy to contender, software selection | grant only after cleanup |

Each HAL retains its clear-before-start and completion-before-release rules; the common module
does not invent a new interrupt handler. Detailed event/reset sequences remain in the port designs.
Availability is an HAL condition overlaid on the hash lifecycle: Ready is initialized but not
started; Hash retained includes a started hash with no bytes and no engine lease yet. Finish
returns to Ready; update/finish require starts first even when hardware is unavailable.

| Entry | Unavailable | Ready | Running on same context | Hash retained | Failed hash |
| --- | --- | --- | --- | --- | --- |
| init on fresh storage | initialize without MMIO | initialize → Ready | forbidden reentry | forbidden double-init; use starts | forbidden double-init; use starts/free |
| starts | software → Hash retained | IV → Hash retained | forbidden reentry | release old lease, reset | cleanup then reset → Hash retained |
| hash update/finish | software | starts required | forbidden reentry | run; finish releases | sticky error |
| hash clone | software snapshot | copy initialized state | forbidden reentry | independent snapshot | copy sticky error |
| hash free | wipe | wipe | forbidden reentry | release and wipe | cleanup and wipe |
| ECP mul/muladd/steps | software | run | forbidden reentry | independent hash may coexist; HAL Busy selects software before acceptance | independent ECP may run after cleanup |
| HAL deinit | no-op | run with no live leases | Busy | Busy while lease held | Busy until cleanup complete |

Forbidden reentry is a caller-contract error detected in debug builds, never a second user of
the buffers. HAL contention between independent clients remains a normal Busy result.

| Timing quantity | Requirement / source | Consequence |
| --- | --- | --- |
| CC310 power bracket | Bounded opcode waits; hook target 1 ms except whole inversion, whose measured cost is included in the outer call ([CC310 Timing model and budget](nrf-cc310.md#timing-model)). nRF52840 PS v1.11, CRYPTOCELL Usage/Power gating/Interrupt handling governs entry/exit; it gives no operation latency guarantee. | Keep current point brackets, with no entropy callback or foreground service inside them. |
| Whole multiplication and muladd | One synchronous foreground hold, including validation, RNG/reseed, all point calls, the software term and addition of a muladd, conversion, cleanup and any software retry. Measure on each supported chip/revision and optimize mode. | A short hardware poll or CC310 bracket does not bound this enclosing hold. A measurement enables only the build it was taken in: a build whose inputs (optimize mode and whatever else the timing depends on) were not measured admits nothing on that measurement. The CC310 binds no whole multiplication there ([CC310 Binding](nrf-cc310.md#whole-multiplication-for-openthread)); an ESP build binds secret service all the same, at the cost no admission accepts ([ESP ECC blinding](esp-ecc-blinding.md), Cost without an entry). |
| BLE coexistence | Below 200 ms for any admitted foreground hold: project limit from `mpsl.h` "a few hundred ms" ([CC310 Timing budget](nrf-cc310.md#timing-and-size-budget)). | In the CC310 coexistence image, the completed EC-JPAKE join windows reached 1 926 727 µs on the commissioner and 2 857 421 µs on the joiner. The first SRP registration with a reseed also exceeded the hold threshold. The BLE and Thread image shares one gate across a join, the whole period its commissioner is enabled, and the whole period its SRP client has a host name ([CC310 BLE admission](nrf-cc310.md#whole-multiplication-for-openthread)). |
| BLE SMP work | Existing 1 ms slices and gate thresholds ([CC310 BLE P-256](nrf-cc310.md#ble-p-256-on-the-pka)). | SMP retains its sliced job; this synchronous provider does not replace that API. |
| Long hash update | Cost grows with supplied bytes. RP2350 CPU path: at least 64 cycles feeding + 57 digest cycles per block, RP2350 Datasheet §12.13.2. | Measure whole DTLS/HMAC calls and input bounds, not only compression. The OpenThread adapter uses no asynchronous DMA borrow. |

For whole-multiply providers, admission must include the worst allowed retry path: a fast ESP
hardware call followed by slow software is still one hold. Denied admission is deferred at the
application operation boundary, before entering OpenThread, rather than reported halfway through
EC-JPAKE as Busy. Do not add yields that re-enter `Node.process`, Mbed TLS or BLE service inside
an active crypto operation. Connected SRP/ECDSA and other admitted workloads must independently
meet the hold limit; gating joins alone does not excuse a slow software secret multiplication.
Support beside an open BLE connection requires measured evidence.
The [CC310 bench-only qualification image](nrf-cc310.md#test-plan-seeed-xiao-nrf52840) allows the CLI join
and SRP updates with BLE connected so the foreground holds can be measured.

#### Consumer trace and required verification

| Consumer | Implements through this provider | Changes and proof obligation |
| --- | --- | --- |
| ESP32-C6 SHA | Streaming `Sha256` adapter over `hal.sha` compression, RAM state between blocks; SHA state restore: C6 TRM v1.2 §23.4.2.1, interleaved hashing | Delete root compression slot, keep block HAL; test clone/interleaved contexts, every padding boundary, HMAC RFC 4231 and HKDF RFC 5869, transactional retry on each failing block; the KAT image ran them on a XIAO ESP32-C6. |
| ESP32-H2 SHA | Same adapter; H2 TRM v1.2 §23.4.2.1 | Same tests on H2, which the KAT image ran on an ESP32-H2-Zero; explicit SHA retry policy. HMAC's eFuse-only keys (both TRMs ch.21, functional description) do not serve dynamic DTLS keys, so keep Mbed TLS HMAC over SHA. |
| ESP32-C6 ECC | Optional whole public multiply over `hal.ecc`, bound from the qualification record; software addition for muladd. C6 TRM v1.2 §20.4.2 lists operations without standalone add | Keep hardware verify/multiply; `secret` requests run on `hal.ecc`'s secret path by the image's policy (`blinded` by default; `none` runs `blinded`), at a secret entry's cost or the no-entry cost. Host tests cover every HAL error's answer, the binding rule and the secret entry's selection; the KAT image tests the ECDSA verify route, software secret ECDSA/keygen/EC-JPAKE and the `public` qualification, which ran on a XIAO ESP32-C6 (v0.1). |
| ESP32-H2 ECC | Same whole capability; H2 can add (§20.4.2.5) but this adapter does not need another slot; revision security mode §20.4.3 | `public` requests through `hal.ecc.multiply` on every revision. `secret` requests by the image's policy: the default is `secure_only` from revision 1.2 (the security mode, §20.4.3, under the exception) and `blinded` below it, where the timing erratum of revisions v0.0 and v0.1 (ESP32-H2 Series SoC Errata, ECC-11400) applies; an explicit `secure_only` or `blinded_secure` runs `blinded` before 1.2. A public entry names the chip revision it was measured on, and a `public` request on another revision runs in software; a secret entry whose revision or eFuse state is not the board's counts as none, and the request runs at the no-entry cost, logged as `no record`. Both ESP images explicitly choose P-256 retry. The KAT image ran on an ESP32-H2-Zero (v1.2), and the record binds that revision. |
| RP2350 SHA-256 | Streaming CPU adapter over lease-bearing `Context`, with independent software clone; SUM read-only, RP2350 Datasheet §12.13.5 | Replace the deferred private OT hash proposal with this provider. Busy at initial claim selects software. Default fail on engine fault, not std-shaped panic. Test DTLS transcript cloned while HMAC/DRBG hash another message, original/clone lifetime, lease generations, failed cleanup, no state load. No RP2350 OT image exists yet: integration is planned, not hardware evidence. |
| nRF52840 CC310 | `steps`, streaming SHA over `hash.block`, and `multiply` over the BLE job's units in the modes the image binds (the bench-qualified ones; both in the known-answer image), with `generator` false ([CC310 whole multiplication](nrf-cc310.md#whole-multiplication-for-openthread)). PS v1.11 CRYPTOCELL, PKA engine, HASH engine and Direct memory access (DMA); register sequencing sources are in [CC310 Spec rules](nrf-cc310.md#spec-rules) | Move bindings out of Node into image descriptor. The whole multiply is bound only with the steps, and the module feature and the descriptor come from one per-image binding; an image with no mode bound, which includes every build whose optimize mode or TRNG mode has no qualification entry, takes the routes of the steps image, with staged output and RNG status unchanged; its bytes are not promised. SHA only enabled after comparison shows gain. Both policies fail: injected hardware faults reach Mbed TLS with zero software retries. Preserve power-off, aliasing, complete-point and trace tests, RNG outside bracket, join admission tests; cover the commissioner's enabled period and the SRP client's named period with the shared admission gate. |
| Software-only image | Module software hash and ECP; no port imports | Descriptor can be omitted. Same known answers, no HAL symbols, no ALT hook-family options. Software is a complete implementation, not an error callback. |
| OpenThread RCP | No Mbed TLS provider consumption | Role build never instantiates/validates the descriptor or compiles these shims; no fake Owner fields. MAC security remains the radio's API, not this provider. Check RCP link/map for absence of ECP/SHA TLS symbols. |
| Host tests | Explicit fake or software descriptor per test image; multiple capabilities in one image | Merge hook suites; test whole+steps enabled simultaneously, whole routing per term (none, one, both taken; the generator by address, never by value) and step routing, steps without whole, true hardware-free retry, fail policy, invalid input and RNG error, independent hashes, aliasing, public key derivation inside ecp.c, EC-JPAKE self-test, ECDSA sign/verify, SRP key generation. No import of `crypto_test.zig` in library selection. |

OpenThread's current ECDH-like secret multiplication/key generation and SRP ECDSA keys use the
scalar path; this build does not enable `MBEDTLS_ECDH_C`. If that module is enabled later, its
calls must pass the same dispatch tests. EC-JPAKE joining exercises mul and muladd through the
legacy API. HMAC, HKDF, deterministic ECDSA's HMAC-DRBG, entropy accumulation and DTLS transcripts
all use the one SHA context implementation; no parallel `otPlatCryptoSha256*`/HMAC implementation
is added. Their existing Mbed TLS platform functions remain the entry points.

| Contract / source | Verification required in implementation |
| --- | --- |
| FIPS 180-4 §§5.1.1, 5.3.3, 6.2.2 | Hash IV, length bound (<2⁶⁴ bits), padding, endian conversion, multi-update and clone match software; reject length overflow before hardware mutation. |
| SEC 1 v2 §3.2.2 and Mbed TLS 3.6.8 ECP contracts | Off-curve/noncanonical/identity input, scalar boundaries, muladd 0/±1, equal/opposite points, normalize-many zero entry with earlier entries unchanged; compare documented contracts as well as results. |
| CC310 decisions 5 and 7 | No fault retry under fail; bracket exit on every path; measured whole-call hold; join rejected/deferred with open BLE, BLE admission blocked throughout a gated join, while the commissioner is enabled, and while the SRP host name is set. |
| Mbed TLS `sha256_clone`, `free`, internal public-key derivation | Healthy clone independence and sticky errors, cleanup before storage dies, all public ECP callers reach dispatcher; software fallback never invokes any hardware fake. |

#### Prior art

| Source | Reuse | Difference and reason |
| --- | --- | --- |
| Former ESP image hooks, superseded by `provider.zig`, `ecp_provider.c` and `sha256_stream.c`; [ESP design](esp-openthread.md#9-crypto-on-the-accelerators) | Image-wide selection, whole-multiply dispatch, candidate results before commit, explicit software path | Replace compression-only hash, pass RNG, validate before dispatch, classify errors. Error recovery becomes image policy rather than an unconditional catch. |
| Former CC310 node hooks, superseded by `provider.zig`, `ecp_steps.c` and `ecp_bridge.zig`; [CC310 design](nrf-cc310.md#interfaces-openthread-hooks) | Point marshalling, bounded HAL brackets, fail on hardware fault | Remove per-node hook fields; retain point steps as a capability in the same provider, not a mutually exclusive interface. |
| Mbed TLS [ALT guidelines](https://mbed-tls.readthedocs.io/en/latest/kb/development/hw_acc_guidelines/), sections on function/module replacement; 3.6.8 headers cited above | Full hash ALT and internal ECP ALT | Scalar override is a narrow version-bound integration, with binding tests, because upstream 3.6.8 has no `ECP_MUL_ALT`. |
| Mbed TLS [PSA driver interface](https://github.com/Mbed-TLS/mbedtls/blob/v3.6.8/docs/proposed/psa-driver-interface.md), transparent drivers / multipart operations | Capability selection, explicit state ownership | Do not introduce key handles, a PSA core, or assume PSA agreement/sign operations cover the legacy EC-JPAKE point path. |
| Nordic [nRF Security drivers](https://nrfconnectdocs.nordicsemi.com/ncs/latest/nrf/security/crypto/drivers.html), nrf_cc3xx driver; [configuration](https://nrfconnectdocs.nordicsemi.com/ncs/latest/nrf/security/crypto/driver_config.html), CC3XX initialization | Platform initialization separated from cryptographic operations; hardware selected alongside software | Current nRF Connect SDK routes `nrf_cc3xx_platform`/`nrf_cc3xx_mbedcrypto` through its supported PSA core and nRF Security configuration. This module uses upstream legacy Mbed TLS; the archive ABI is not a portable point hook. Keep the register-level CC310 implementation and its slicing, per CC310 route decision 1. |
| Zephyr [crypto API](https://docs.zephyrproject.org/latest/doxygen/html/group__crypto.html), capabilities; [hash API](https://docs.zephyrproject.org/latest/doxygen/html/group__crypto__hash.html), sessions | Explicit capabilities and caller-owned operation state | No device model, dynamic session allocation, asynchronous completion or generic cipher API: this boundary serves the actual OpenThread SHA/P-256 consumers and requires cloning. |
| ESP-IDF v6.1.1 `components/mbedtls/port/ecc/{esp_ecc.c,ecc_alt.c}`, `sha/esp_sha.c`, `psa_driver/esp_sha/` | Scalar engine, revision checks and per-engine ownership; hash state handling in the SHA driver | IDF's fork has custom ECP hooks and its v6.1.1 `esp_sha` entry uses PSA. Reuse HAL knowledge, not its configuration macros or ABI in upstream 3.6.8. |

#### Implementation

The Zig provider and SHA context bridge are in `modules/openthread/src/provider.zig` and
`sha256_bridge.zig`. The C ECP dispatcher and point glue are in `ecp_provider.c` and
`ecp_steps.c`. The builds supply capability and storage metadata alongside the root
descriptor and check the values for the target. The private ECP copy is compiled from the
same upstream source and is used to retry from intact operands after cleanup. A streaming
adapter that can export a software continuation exposes `checkpoint`. A provider that can
return `unavailable` from update or finish must expose it so the bridge can continue in
software under either policy. The bridge captures it before update or padding begins because
the call can change the RAM tail or count before trying to claim hardware. This selection
leaves the fault and retry counters alone.

The implemented hardware binding is Nordic CC310: point steps, SHA and the whole
multiplication ([CC310 whole multiplication](nrf-cc310.md#whole-multiplication-for-openthread)),
which leaves generator terms to the steps (`generator` false) and is bound in an image only
for a mode its build key has board evidence for; the KAT image binds both modes to measure
them. The image enables its SHA provider with
`-Dcc310-ot-sha256`, off by default, and the CC310 KAT always enables it for paired comparisons
against the software stream. The Nordic examples' `crypto-size` build step prints linked
flash and RAM sizes and the retained private ECP symbols. The ESP OpenThread image binds the
streaming SHA adapter over `hal.sha` with both policies `retry_software`, and a whole multiply
over `hal.ecc` (`generator` true): `public` requests on the plain engine call, bound by the
nRF image's qualification-record rule keyed on the chip and optimize mode, and `secret` requests
on `hal.ecc`'s secret path by the image's policy on every key but Debug, at the cost of the
policy's secret entry for the board, which its secret qualification gives
([ESP ECC blinding](esp-ecc-blinding.md#evidence)), or at the no-entry cost without one. An image
whose key has no public entry binds no `public` requests; the ESP KAT image binds both modes to
measure them, and the public record holds the ReleaseSmall entries of its runs on an
ESP32-H2-Zero (v1.2) and a XIAO ESP32-C6 (v0.1)
([ESP crypto](esp-openthread.md#9-crypto-on-the-accelerators)).
The RP2350 adapter is planned with its OpenThread image. Board timing and coexistence qualification require the hardware runs below.

## Code map

Files in `modules/openthread/`:

- `build.zig`: the role option; compiles the C++ core and Mbed TLS.
- `src/radio.zig:Adapter`: `otPlatRadio*` over `IEEE802154_Radio`. Shared with the RCP.
- `src/alarm.zig`: millisecond and microsecond alarms over `ClockDevice`. Shared with the RCP.
- `src/settings.zig`: `otPlatSettings*` over a key-value store.
- `src/provider.zig`, `src/aes.zig`, `src/platform.zig`: image SHA and ECP provider, node AES, entropy, logging and reset.
- `src/cli.zig`, `src/cli.cpp`: OpenThread's command line, behind the `cli` build option.
  `examples/nordic/nrf5x/src/openthread_cli.zig` and `examples/espressif/esp/src/openthread_cli.zig`
  are nodes that use it, over the serial side in `examples/shared/openthread_console.zig`.
- `src/shim.cpp`: the calls into OpenThread's core that its C API lacks ("Stored before spent").
- `src/root.zig:Node`: lifecycle, `process`, and the translated OpenThread C API as `c`.
- `include/openthread-core-microzig-config.h`: every OpenThread option we set.

`modules/foundation-libc` gains C++-safe headers, `snprintf`, `vsnprintf` and the few string
functions OpenThread and Mbed TLS call.

```zig
var node: openthread.Node(.{ .Settings = MyStore }) = undefined;
try node.init(.{
    .radio = radio, .clock = clock, .flash = flash,
    .entropy = fill_random, .eui64 = eui64, .aes = encrypt_block, .fatal = reset,
});
// openthread.c.otDatasetSetActiveTlvs(node.instance, ...), otIp6SetEnabled, otThreadSetEnabled
while (true) node.process(); // or sleep until `wake` or `next_deadline`
```

## Invariants

- **Opt-in.** An image that does not import the module gains no code, symbol, vector or fetch.
  `scripts/image_compare.sh` shows non-Thread images unchanged.
- **Singleton.** The C functions have no context argument in places, so one `Node` is routed through
  an `owner` pointer set by `init`. A second `init` returns `Busy`. The node is stationary. Host tests
  build OpenThread with multiple instances and look the node up by `otInstance` in that one place.
- **Callbacks only from `process`.** An `otPlat*` call never calls back into OpenThread. It records
  what was asked and may start hardware. `process` polls events and makes the callbacks.
- **Commit before callback.** The adapter moves to its next phase before it calls OpenThread, which
  may call straight back in.
- **One terminal.** Each accepted transmit or scan gets exactly one `TxDone` or `EnergyScanDone`. A
  refused one gets none.
- **Own the bytes.** The adapter copies each received frame before the callback: OpenThread decrypts
  in place and wants the FCS appended, and the interface's slice dies at the next `poll`. Transmit
  storage is the adapter's and stays valid through `TxDone`.
- **Shadow settings.** The adapter keeps every radio setting OpenThread last requested, so it can
  replay them after a fault. A setting the radio rejected is not kept.
- **Old or new.** A power cut leaves each setting at its old or new value (the
  [store's guarantee](kv-store.md)).
- **Stored before spent.** With `transmit_security` the radio picks frame counters, and OpenThread
  stores one only after hearing it was used. A cut in between would repeat it on every boot, and a
  weak battery that browns out on the first transmission would do so many times. Three rules close it,
  and in all of them a failed store is `fatal`:
  - **Restore.** `Node.init` calls `Mle::Store` after `otInstanceInit`, before any traffic. It stores the
    restored counter plus OpenThread's margin of 1000, past the radio's first, which is the restored
    counter plus `unreported_counters` (256). It stores nothing on a node that never attached, which has
    a new random address.
  - **Key change.** An ACK can use a new key before OpenThread has stored its sequence, and OpenThread
    resets the counter before it passes the key. So after `init`, `SetMacFrameCounter` never reaches the
    radio: it starts a hold, and `SetMacKey` adds the keys to it and sets `wake`. `process`, once its
    callbacks have returned, stores (`Mle::Store`), then gives the radio keys and counter together. Until
    then the radio keeps the old keys and their counters, `SetMacFrameCounterIfLarger` raises the held
    counter, and a transmit is staged. Storing inside `SetMacKey` would be too early: OpenThread saves a
    new network key only after that call, so a cut would leave the old key with restarted counters.
    The radio can report an old key's counter after that, and a new network key can have the same key
    index, so OpenThread would count it as the new key's. `process` therefore raises the radio to
    OpenThread's counter after each report.
  - **No wrap.** `Mle::Store` adds the margin in 32 bits, so near the end it would store a small counter
    under the same key. Every reservation, at boot or later, reaches `otPlatSettingsSet` as `NetworkInfo`,
    so that call checks both its MAC and its MLE counter. One below the margin has wrapped, since even a
    reset counter is stored as the margin: nothing is written, and it is `fatal`. The margin is therefore
    fixed at build, and an application must not call `otThreadSetStoreFrameCounterAhead`.
- **Entropy is cryptographic.** `otPlatEntropyGet` uses the chip's hardware RNG and calls `fatal`
  when it fails, since OpenThread ignores that error in places. It never falls back to a PRNG: network
  keys come from it.

## Design tables

### 1. Phases

`Adapter` is the state machine. The radio driver below it has its own
([nRF](ieee802154.md#1-phases), [ESP](esp-ieee802154.md#1-phases)).

| Phase | Radio doing | Entered by | Left by | `otPlatRadioGetState` |
| --- | --- | --- | --- | --- |
| `disabled` | off | `init`, `Disable` | `Enable` | Disabled |
| `sleep` | off, or finishing a frame and its ACK or a poll's response window | `Enable`, `Sleep`, a scan terminal if that was the phase before | `Receive`, `Transmit`, `EnergyScan`, `Disable` | Sleep |
| `receive` | listening, or about to (Busy) | `Receive`, every transmit terminal, a scan terminal if that was the phase before | `Sleep`, `Transmit`, `EnergyScan` | Receive |
| `tx_staged` | finishing an ACK, or any idle state while keys are held | `Transmit` the radio answered Busy, or while keys are held | radio accepts; staging deadline | Transmit |
| `tx` | sending or waiting for the ACK | radio accepts | `tx_done` | Transmit |
| `scan_staged` | finishing an ACK | `EnergyScan` the radio answered Busy | radio accepts; staging deadline | Receive, or Sleep if entered from it |
| `scan` | measuring | radio accepts | scan terminal | as `scan_staged` |

**Sleep and receive.** The adapter does not pass on RX-on-when-idle: with it, OpenThread stops calling
`Sleep`, yet still calls `Receive` to wait for polled data, and the interface would listen until some
frame came. Without it OpenThread bounds every listen itself. `Receive` is `receive(channel)` then
`set_rx_on_when_idle(true)`. `Sleep` is `set_rx_on_when_idle(false)`, which lets a frame in progress
and its ACK finish, as `otPlatRadioSleep` requires. The interface's own `sleep` would cut them off.
A response window the radio opened for a poll may outlast `Sleep` by up to its 100 ms, and a frame it
hears is delivered. `Enable` applies `Sleep` too, since a radio's idle policy starts true.

**After a transmit.** A transmit ends in `receive`, as `radio.h` draws it, even when it began from
`sleep`: after a beacon request OpenThread listens for beacons without another call. The radio itself
makes that change. Every request sets `receive_after` (step 1's interface), so the interrupt that ends
the transmission starts RX on the frame's channel, unless no RX could start then
([ieee802154-enhanced.md](ieee802154-enhanced.md#invariants), "No deaf gap"), and a beacon that arrives before `process` runs is
queued behind `tx_done`. Doing it from `process` would lose that beacon. For any frame but a beacon
request, OpenThread calls `Sleep` or `Receive`, or starts its next operation, inside `TxDone`. So the
adapter ignores `mRxChannelAfterTxDone`, as `radio.h` allows. The cost is that after a frame sent off
the PAN channel, the radio misses PAN traffic until `process` runs.

`Transmit` drops an `unapplied` receive or sleep: applied later, it would override `receive_after`.
A transmission the radio never took, or cancelled, has no such interrupt, so its terminal marks the
receive `unapplied`.

All transitions are foreground. Staging exists because the interface returns Busy for as long as an
immediate ACK is on air or a result is unread, while OpenThread treats a refused transmit as a
platform error.

### 2. Ownership

| Field | Written by | Read by | Guard |
| --- | --- | --- | --- |
| `wake` | ISR (`notify`), foreground | foreground | atomic; cleared before the drain it triggers |
| `phase`, `resume` (the phase to return to after a scan) | foreground | foreground | none |
| `rx_channel`, `unapplied` (a Receive or Sleep the radio has not taken yet) | `Receive`, `Sleep`, every transmit terminal, recovery; `unapplied` cleared by `Transmit` and pump | pump | none |
| `tx_frame`, `tx_psdu` | OpenThread before `Transmit`, adapter from then to `TxDone` | adapter, radio (copies at acceptance) | phase |
| `rx_psdu`, `ack_psdu` | drain | OpenThread, during the callback | valid for that callback |
| `shadow` (addresses, PAN, promiscuous, powers, thresholds, source match) | setters | fault recovery | none |
| held keys and their counter | `SetMacFrameCounter`, `SetMacKey`, `SetMacFrameCounterIfLarger` while held; cleared by `process` | `process`, pump | none |
| alarm deadlines | `otPlatAlarm*` | `process` | none |
| `draining` | `process` | pump | none |
| `first_counter` (the next key's first counter) | `SetMacFrameCounter`; `SetMacFrameCounterIfLarger` while held | `SetMacKey` | none |

`pump` is the one function that starts radio work: a staged transmit or scan, or an `unapplied`
receive or sleep. An `otPlat*` call runs it before returning unless `draining`; then `process` runs
it after the drain and after installing held keys. It never re-issues a receive the radio already took,
and starts no transmit while keys are held.

An accepted transmit the radio then refuses for a reason other than Busy ends as `TxDone(ABORT)`
from `process`, as OpenThread asserts that `Transmit` succeeds from a legal state.

**The radio refuses for a reason other than Busy.** It faulted and `process` has not yet recovered
it. OpenThread asserts on most errors, so the call succeeds: `Receive` and `Sleep` stay `unapplied`, a
setter other than power or CCA threshold is kept in `shadow`, `EnergyScan` ends as `EnergyScanDone(RSSI_INVALID)` from `process`.
`Enable` goes to `fatal`.

### 3. Events × phases

| Event | `disabled` | `sleep`, `receive` | `tx_staged`, `scan_staged` | `tx` | `scan` |
| --- | --- | --- | --- | --- | --- |
| `rx` | drop | `ReceiveDone` | `ReceiveDone`, then pump | `ReceiveDone` (frame heard during backoff) | `ReceiveDone` |
| `rx_error` `overrun`, `aborted`, `fcs` | drop | `ReceiveDone(null)` with NO_BUFS, ABORT, FCS | same | same | same |
| `tx_started` | drop | impossible | impossible | set the frame's timestamp, `TxStarted` | impossible |
| `tx_done` | drop (`Disable` refuses in `tx`) | impossible | impossible | to `receive` on the frame's channel, `unapplied` only after `aborted`, then `TxDone` | impossible |
| `energy_scan_done`, `energy_scan_failed` | drop | impossible | impossible | impossible | to `resume`, then `EnergyScanDone` (peak, or RSSI_INVALID) |
| `cca_done` | never requested | | | | |
| `fault` | note; `Enable` decides | recover | recover, then pump | drain its `tx_done` first, then recover | drain its terminal first, then recover |
| staging deadline | n/a | n/a | to `receive` on the frame's channel, `unapplied`, then `TxDone(CHANNEL_ACCESS_FAILURE)`, or `TxDone(ABORT)` if timed; or to `resume`, then `EnergyScanDone(RSSI_INVALID)` | n/a | n/a |

"Impossible" is a logged assertion in a safe build and a drop otherwise.

`tx_done` maps `sent` and `acked` to NONE, `no_ack` to NO_ACK, `channel_access_failure` to
CHANNEL_ACCESS_FAILURE, `aborted`, `failed` and `missed` to ABORT. A null timestamp becomes zero,
never the previous frame's. A `sent_header` is copied over the frame's own header, and
`mIsHeaderUpdated` set, before the callback.

An `rx` with `ack_security` is marked `mAckedWithSecEnhAck` with that counter even if `ack_sent` is
false, because a withheld ACK has spent it and OpenThread takes the counter from nowhere else. A sleepy
child then also counts that frame as a sync with its parent. The next one corrects it, as after an ACK
the parent missed.

A timed frame waiting for its launch is in `tx`, and the radio still receives.

`Disable` polls to null, drops results and counts faults, and `Enable` does so again first, so no result
crosses into the next enabled lifetime.

**Recover.** The radio reports a fault ahead of its queue and is already disabled. Poll to null,
delivering every saved result. Replay `shadow` with the radio disabled, `enable`, mark the
phase's receive or sleep `unapplied`, then pump. OpenThread sees at most an aborted operation. If `enable` fails, the hardware cannot
be trusted: call the application's `fatal` hook, which does not return. Faults are counted by
reason, for the tests and the examples to read.

### 4. Entry points × phases

| Call | `disabled` | `sleep` | `receive` | `tx_staged`, `tx` | `scan_staged`, `scan` |
| --- | --- | --- | --- | --- | --- |
| `Enable` | run | NONE | NONE | NONE | NONE |
| `Disable` | NONE | run | INVALID_STATE | INVALID_STATE | INVALID_STATE |
| `Sleep` | INVALID_STATE | NONE | run | BUSY | BUSY |
| `Receive` | INVALID_STATE | run | run (retune) | INVALID_STATE | INVALID_STATE |
| `Transmit` | INVALID_STATE | run (sleep-to-TX) | run | INVALID_STATE | INVALID_STATE |
| `EnergyScan` | INVALID_STATE | run | run | BUSY | BUSY |
| `ReceiveAt` | INVALID_STATE | run | run | run | run |
| `SetMacKey`, frame counters, CSL and probing | run | run | run | run | run |
| `GetRssi` | RSSI_INVALID | RSSI_INVALID | sample, retrying for up to 1 ms; RSSI_INVALID on failure | RSSI_INVALID | RSSI_INVALID |
| address, PAN and source-match setters | shadow | shadow, apply | shadow, apply | shadow, apply | shadow, apply |
| power and CCA threshold setters | apply, shadow if accepted | same | same | same | same |
| getters | run | run | run | run | run |
| `Node.process` | run; drops results | run | run | run | run |
| `Node.deinit` | run | `Busy` | `Busy` | `Busy` | `Busy` |

`GetRssi` first applies an `unapplied` receive, even while `draining`: received bytes are already copied,
so a retune there is safe. It retries because OpenThread's zero-duration scan retunes and samples at once, before the
receiver has settled.

`Node.process` from inside an OpenThread callback is a programming error and panics.

`EnergyScan` takes milliseconds as u16; the interface takes microseconds as u32. A radio without
the capability reports none, and OpenThread samples `GetRssi` itself.

`ReceiveAt` passes straight to the radio, which ranks its window below every other operation, so it
has no phase here and `GetState` stays Sleep through it. `InvalidArgument` is INVALID_ARGS, any other
refusal FAILED: OpenThread logs it and
schedules the next window. A fault cancels windows, and the adapter does not replay them, since they
would be in the past.

Keys, counters, CSL and probing survive a fault in the radio, so they are not in `shadow`. The
alternate short address is. Those calls work in every state, so an error other than the probing
table's `NoSpace` (NO_BUFS) and `NotFound` (NOT_FOUND) is a defect: installing
keys calls `fatal`, the others return FAILED.

Only the radio knows which powers and CCA thresholds it has, so those setters reach it in every state,
disabled included. `InvalidArgument` is INVALID_ARGS, `Unsupported` NOT_IMPLEMENTED, and any other
refusal, such as a fault, FAILED.

A frame's `OT_RADIO_POWER_INVALID` means the configured power.

A 32-bit radio time `t` is the 64-bit time nearest to `now_us` whose low half is `t`.

`init` requires a radio with ACK timeout, CSMA backoff, sleep-to-TX, RX-on-when-idle and
source match, enhanced ACK, receive-after-transmit, transmit security, and timed transmit and receive,
and every optional call those and Thread need, so that a missing one, such as `clock_accuracy`, is not
found only when a sleepy child starts CSL. The adapter reports
the first three to OpenThread with the last three and per-frame power, and energy scan and the
alternate short address if present. It never asks the radio to retry: OpenThread retries more often,
after random waits that grow, and on a busy channel as well as a missing ACK. FEM, coexistence, region and calibrated power always return
NOT_IMPLEMENTED. Diagnostics are compiled out. The supported and preferred channel masks are 11 to 26 unless the application narrows them.

Source-match `NoSpace` is NO_BUFS and `NotFound` is NO_ADDRESS. OpenThread answers NO_BUFS by marking
every poll pending, and so does a replay that runs out of space.

### 5. Timing budget

| Quantity | Value | Source | Used in |
| --- | --- | --- | --- |
| Sleepy child waits for its data after polling | 100 ms | `OPENTHREAD_CONFIG_MAC_DATA_POLL_TIMEOUT` | longest gap between `process` calls on a parent, erases included |
| nRF52840 page erase, interrupts masked | 85 ms max | PS v1.11, NVMC electrical specification | a `Set` can erase several times (the store compacts up to `sector_count - 1` sectors), so a parent on internal flash can miss a poll. Where the board has QSPI flash, settings go there: its erase does not stop the CPU. The radio driver itself rides out the erase without a fault |
| EC-JPAKE on nRF52840 | seconds in one `process` call | measured | nothing else runs while a joiner or a commissioner computes it, so a commissioner's sleepy children miss polls and retry. The main stack stays under 8 KiB |
| Staging deadline | 10 ms | design choice: an immediate ACK is the only wait it covers, and lasts under a millisecond. It starts after held keys are installed; past it the frame fails and the layer above retries. `next_deadline` includes it, so a sleeping application wakes | `tx_staged`, `scan_staged` |
| Frame counter writes | one per 1000 frames | `OPENTHREAD_CONFIG_STORE_FRAME_COUNTER_AHEAD` | flash wear, erase rate |
| Millisecond and microsecond clocks | u32, wrapping | `alarm-milli.h`, `alarm-micro.h` | `StartAt` places `t0` within half the u32 range of now and stores an absolute 64-bit deadline; an alarm fires once now reaches it, however late it is serviced |
| Radio time | `IEEE802154_Radio.now_us` | [ieee802154.md](ieee802154.md) | `otPlatRadioGetNow`, frame timestamps |

Turnaround (ACKs, frame pending) belongs to the radio driver and has no row here.

### 6. Settings

OpenThread keys are 16-bit. Most hold one value, but child entries hold several under one key,
addressed by a position that may change after any write. Store keys are `{ key: u16, slot: u16 }`:

| Call | Store operation |
| --- | --- |
| `Get(key, i)` | fetch the `i`-th occupied slot |
| `Set(key)` | store slot 0 |
| `Add(key)` | store the lowest free slot; NO_BUFS when no slot or space is free |
| `Delete(key, i)` | remove the `i`-th occupied slot |
| `Delete(key, -1)` | remove every slot |
| `Wipe` | `format`, so old network keys are erased |

Each call but the last two is one store operation, so it is atomic, and nothing moves between slots.
A cut during `Delete(key, -1)` leaves some entries, which OpenThread re-reads as children to check
on. Each value carries a leading format byte, since the store refuses an empty value and OpenThread
does not; `max_value_len` is the largest dataset plus that byte. Occupied slots are cached in RAM, as
a store fetch scans flash. A store error calls `fatal`, in every build and from every call. The one exception is a
full store in `Add`, which returns NO_BUFS: OpenThread handles losing a child entry. `Node`
disables the radio before every `fatal`, because the radio's interrupt would go on sending ACKs. The store must be
sized for every single-value key plus the most children, so that `Add` never takes a `Set`'s space.

No other error may reach OpenThread. It checks the frame counters' `Set` only with an assertion, so in
a build without them it would go on to spend counters that flash never reserved, and a reboot would
repeat them under the same key. A NOT_FOUND from a failed `Get` would restart the counters outright.
`fatal` is passed the cause: store, radio or counters exhausted. If a store failure is permanent, or the
counters are exhausted, every boot ends there until the application formats the store. That erases the network key with the counters, so it is safe,
and whether to rejoin is the application's choice.

`Wipe` erases every sector and may exceed the budget above. OpenThread calls it only for a factory
reset.

### 7. Platform rules

| Source | Rule | Host test |
| --- | --- | --- |
| `radio.h` `otPlatRadioDisable` | only from Sleep; no callback afterwards | disable with a result queued |
| `radio.h` `otPlatRadioSleep` | a frame in progress and its ACK finish | sleep during a reception |
| `radio.h` `otPlatRadioTransmit` | a receiving radio is a busy channel, not an error | transmit answered Busy |
| `radio.h` `otPlatRadioGetRssi` | invalid outside Receive | each phase; consecutive channel hops |
| `radio.h` data poll | radio off again when polled data never comes | poll, pending ACK, silence |
| `radio.h` state diagram | Transmit ends in Receive | a beacon that arrives before `process` drains `tx_done` is delivered, scanning from sleep and from another channel; the radio is off after `Enable` |
| `radio.h` `mIsHeaderUpdated` | a retry the stack resubmits goes out as `keep_counter`, and the header sent comes back even then | a secured frame that gets no ACK, sent again; the radio spends a fresh counter |
| `radio.h` `mTxDelay`; Thread 1.4 §3.2.6.3.4 (quoted in `csl_tx_scheduler.cpp`) | never launched early; launched late by at most the radio's `tx_at_lateness_us`, with the SFD's error in its uncertainty. A nonzero bound departs from the SHALL that the CSL transmitter start the preamble at T_pa; the reported CSL uncertainty includes the bound as a conservative choice, for receivers whose after margin is tuned down or that are not OpenThread, since an OpenThread child's default `kMinReceiveOnAfter` already covers a late launch ([ieee802154-enhanced.md](ieee802154-enhanced.md) decision 6, with its costs); a missed time ends as ABORT | launch in the past, launch across the 32-bit wrap; uncertainty with a nonzero bound, rounded up and saturated; `init` without the slot; a parent whose radio launches late by its declared bound still reaches its CSL child |
| `radio.h` `otPlatRadioGetBusLatency` | the radio's `tx_at_lead_us`, zero without the slot, so that the CSL transmitter hands its frames over in time ([ieee802154-enhanced.md](ieee802154-enhanced.md) decision 7) | the value with and without the slot; a parent whose radio misses every frame handed over later than its lead still reaches its CSL child |
| `radio.h` `otPlatRadioReceiveAt` | Sleep keeps a window, Disable cancels it | the radio calls each makes |
| "Stored before spent" | no counter used twice under one key | power cut after the first secured frame of each of several boots, after the first under a rotated key, and at every write of a network-key change; a secured ACK between `SetMacFrameCounter(0)` and `SetMacKey`, and between `SetMacKey` and `process`, takes the old key's next counter; a withheld ACK's counter is never used again |
| "No wrap" | a wrapped reservation is never stored | the MAC counter, then the MLE counter, at the last value whose reservation fits and one past it, restored at boot and reached at run time: past it `fatal` runs, flash is unchanged, no frame leaves, and the next boot ends the same way |
| Settings errors | no frame leaves after a failed write | fail the counter reservation, assertions on and off: `fatal` runs, and after a reboot no counter repeats |
| `settings.h` | `Set` and `Add` never share a key; order is free | random calls against a model |

### 8. Consumer trace

| Consumer | Uses | Needs from this design |
| --- | --- | --- |
| FTD or MTD application | `Node`, `c` | everything above |
| RCP, #51 ([openthread-rcp.md](openthread-rcp.md)) | `radio.zig`, `alarm.zig`, entropy, reset | no settings, no Mbed TLS DTLS; OpenThread's radio-only sources; a byte stream for Spinel over HDLC |
| Zigbee, #53 | none | shares only `IEEE802154_Radio`, and cannot share a radio with a running node |

The [radio interface trace](ieee802154.md#openthread) lists every `otPlatRadio*` function against the
interface, and the [enhanced trace](ieee802154-enhanced.md#7-consumer-trace) those Thread 1.4 adds.

## Test plan

| Level | What runs | What it proves |
| --- | --- | --- |
| Host unit | `Adapter` over a scripted radio: every cell of tables 3 and 4, re-entrant callbacks, every entry point between a fault and its recovery | the tables |
| Host unit | `settings.zig` over the store's flash model, cut at every write | table 6, old or new |
| Host network | several OpenThread instances over an in-memory radio and virtual time: form, join by dataset and by joiner, ping, sleepy child, CSL child, link-metrics probes, key rotation, leader loss, reboot | the platform layer against the real stack, in CI |
| Build | FTD and MTD for nRF52840 and H2; `image_compare.sh` on everything else | size, opt-in |
| Hardware | nRF52840 as the device under test, ESP-IDF's `ot_cli` on an ESP32-H2 or C6 as the reference | the list below |

The hardware run, each item in both directions where it has two:

1. nRF finds the reference by active scan while its application calls `process` late, then joins a network the reference formed, by dataset, then by joiner passphrase.
2. The reference joins a network the nRF formed and leads.
3. Pings across, small and fragmented, with loss counted against a reference-to-reference control
   taken in the same sitting.
4. The nRF is parent of a sleepy reference child: downlink by poll, and the child survives its
   parent's settings erase.
5. The nRF is a sleepy child of the reference.
6. Reboot and power cut: the node rejoins with its stored dataset and counters.
7. A three-node line in which the nRF routes between two nodes that cannot hear each other (MAC
   filters on both ends).
8. The nRF is the CSL parent of a reference child, then its CSL child, and answers link-metrics probes.
9. A long soak with traffic and zero radio faults.

Then the same list with the H2 as the device under test and the nRF as its peer. A passive sniffer
confirms what was on air when a result is in doubt.

## Implementation steps

Each is one PR that stands on its own.

1. **Thread 1.4 radio.** Its own design first: the `enhanced_ack`, `transmit_security`,
   `transmit_timing` and `receive_timing` contracts of `IEEE802154_Radio`, and the rows they add to
   this doc's tables (timed receive, CSL, link metrics). Then the nRF52840 driver.
2. **Package.** Module, build, libc additions, adapter, settings, host tests with the in-memory
   network. It needs step 1's design, not its driver, so the two can overlap.
3. **nRF52840.** The EUI-64, an `ot_cli`-style example, the hardware run. Meets #50's
   acceptance list.
4. **ESP32-H2** (and C6 from the same source): the radio contracts of step 1, AES, SHA-256 and P-256
   hardware, example, hardware run.
5. **Low-power sleepy end device.** A deadline wake in `hal.time`, so the CPU sleeps between polls.
   Until then a sleepy child turns its radio off but not its CPU.

## Prior art

Versions read: OpenThread v2026.12.0, ESP-IDF v6.1.1, Zephyr main, nrfxlib v3.4.2.

- **OpenThread `examples/platforms/simulation`**: the reference platform. The in-memory host network
  follows its radio.
- **Zephyr `modules/openthread/platform`** (Apache-2.0), which nRF Connect also uses: the split into
  radio, alarm, settings and crypto files is the same here. It marks pending events from the driver
  and handles them in `platformRadioProcess`, as we do with `notify` and `process`. It sends from a
  work queue because its radio call blocks; ours does not. It keeps multi-value settings under
  random sub-keys, which our slots replace.
- **ESP-IDF `components/openthread/src/port`** (Apache-2.0): OpenThread on one task with a lock for
  other tasks. We have one context and no lock. It routes IPv6 to lwIP, which would cost flash and
  gains a node nothing without a second interface.
- **nRF Connect `nrf_802154`** (BSD-3-Clause): secured enhanced ACKs on nRF52840 through the ECB
  block inside the turnaround, so step 1 is feasible. It is the reference for that design.
- **`esp-rs/openthread`** (Apache-2.0 or MIT): the closest relative. A language binding with a radio
  trait and a settings trait over several vendors' chips. It wraps OpenThread too.
- **In this tree**: the [lwIP module](network.md) for a C dependency with a config header;
  [nRF BLE](nrf-ble.md) for context-free C callbacks routed to one owner, and for lazy dependencies.

## Shared patterns

- [IEEE 802.15.4 radio interface](ieee802154.md): the events, Busy and fault contract.
- [Key-value flash store](kv-store.md): settings.
- [Interrupt handling](interrupts.md): the ISR-to-foreground wake.

## Open questions

- `hal.nvmc` erase is refused in a BLE image, so a BLE and Thread image needs QSPI settings until it
  is not.
- Mbed TLS 3.6 LTS ends in 2027. Follow OpenThread when it moves.
