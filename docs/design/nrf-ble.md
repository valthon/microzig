# nRF52840 Bluetooth LE over the SoftDevice Controller

Covers: core/src/cpus/cortex_m/memory.zig, core/src/interrupt.zig, port/nordic/nrf5x/build.zig, port/nordic/nrf5x/build.zig.zon, port/nordic/nrf5x/src/hal.zig, port/nordic/nrf5x/src/hal/time.zig, port/nordic/nrf5x/src/hal/clocks.zig, port/nordic/nrf5x/src/hal/timer.zig, port/nordic/nrf5x/src/hal/rtc.zig, port/nordic/nrf5x/src/hal/ppi.zig, port/nordic/nrf5x/src/hal/temp.zig, port/nordic/nrf5x/src/hal/nvmc.zig, port/nordic/nrf5x/src/hal/usbd.zig, port/nordic/nrf5x/src/hal/rng.zig, port/nordic/nrf5x/src/hal/radio/ieee802154.zig, port/nordic/nrf5x/src/hal/radio/ble.zig, port/nordic/nrf5x/src/hal/radio/ble/, drivers/src/base/HCI_Transport.zig, drivers/src/base/SMP_Crypto.zig, drivers/src/ble/, drivers/src/root.zig, port/espressif/esp/src/hal/radio/bluetooth.zig, port/espressif/esp/src/hal/radio/ble/, port/espressif/esp/build.zig, scripts/image_compare.sh, examples/nordic/nrf5x/build.zig, examples/nordic/nrf5x/src/selftest/p256.zig, examples/nordic/nrf5x/src/selftest/ble.zig, examples/nordic/nrf5x/src/selftest/ble_gate.zig, examples/espressif/esp/build.zig, examples/espressif/esp/src/selftest_ble_gate_peer.zig, examples/espressif/esp/src/selftest_ble_smp.zig, examples/espressif/esp/src/selftest_coex_ble_peer.zig, examples/espressif/esp/src/ble_bench.zig

## Purpose

Bluetooth LE on the nRF52840 ([#101](https://github.com/valthon/microzig/issues/101)). Nordic's
SoftDevice Controller (SDC) runs the link layer and Nordic's Multiprotocol Service Layer (MPSL)
schedules the radio; both are prebuilt libraries from `sdk-nrfxlib`. Everything above HCI is ours:
the Zig host that the ESP port runs over Espressif's controller moves out of the ESP port and
becomes the host for both chips. The nRF glue is an HCI transport with a command dispatcher, the
MPSL plumbing (vectors, priorities, clocks, low-priority service) and a static memory pool.

It does not implement a link layer, run the SDC on any chip but the nRF52840, write internal flash
while MPSL runs, use extended advertising, or use timed TX and RX for IEEE 802.15.4. See [coexistence](nrf-ble-ieee802154-coex.md) for
images with both radios.

The SDC and MPSL are `LicenseRef-Nordic-5-Clause`: Nordic ICs only, no reverse engineering. The glue
is written from the public headers and integration notes of `sdk-nrfxlib` v3.4.2 (`mpsl/doc/mpsl.rst`,
`mpsl/doc/timeslot.rst`, `softdevice_controller/doc/softdevice_controller.rst`), never from the
binaries. Libraries and headers are a lazy build dependency, never committed. On 2026-11-28 the
tag lists of the upstream repositories (`git ls-remote --tags`) showed v3.4.2 as the newest stable
`sdk-nrfxlib` tag (only `v3.4.3-rc1` is newer) and v4.7.1 as the newest `nrfx` tag. Headers are
translated against nrfx v4.7.1, not the port's older pin (upgrading the port's nrfx is separate
work). Spec citations are to Bluetooth Core v6.2, checked against its published HTML. Nordic's glue
in `sdk-nrf` has the same licence, so it is read for behavior and cited, never copied.

## Code map

The layout as implemented; a change to a name here changes this doc in the same PR.

| Path | Role |
| --- | --- |
| `drivers/src/base/HCI_Transport.zig` | Port-agnostic HCI transport (pointer + vtable): send command, send ACL, receive one packet with a timeout, clock. Replaces `wire.Transport` in the host. |
| `drivers/src/base/SMP_Crypto.zig` | Port-agnostic SMP crypto provider (pointer + vtable): random bytes, P-256 key-pair and DH jobs that the caller starts, steps and cancels, and one AES-128 block encryption on the chip's AES hardware, `encrypt_fn: *const fn (*anyopaque, key: *const [16]u8, block: *const [16]u8) Error![16]u8`, with key, block and result big-endian (FIPS-197 byte order), which the host's AES-CMAC, f4, f5, f6, g2 and `ah` run on (AES through the provider). Lifted from `smp.Crypto` so ports implement it without depending on the host; its contract is traced below. |
| `drivers/src/ble/` | The host, moved from `port/espressif/esp/src/hal/radio/ble/` (`host.zig`, `protocol.zig`, `gatt.zig`, `smp.zig`, `smp_bond.zig`, `smp_crypto.zig` and their in-file tests), exported as `microzig.drivers.ble`. Imports only `std` and `drivers.base`. Host changes, each specified below: the identity setting; the drain before `CommandFailed` (Reply slot); the Session's `key_pair` and `dhkey` states with their one-PDU hold, and one job step at the top of `Host.poll` (P-256 is sliced); a `ConnectionParameters` argument on `connect_address` and `connect_named` (Connection parameters); `start_security`, the non-blocking first half of `secure` (Gate); and host operation ownership: one outbox per owner with a flush that never waits and a `Host.tx` slot kept for an owed response, the security guard at a frame's first fragment, three kinds of pass (outer, procedure, command), the command slot with its `lost` opcodes, deferred security commands with a link epoch and the `SecurityTimeout` outcome, the cancel of a lost LE Create Connection, the host-owned Disconnect of an untracked link and Set Scan Enable off, deadlines judged after a `receive`, the bond save in outer and procedure passes, the `ControllerReset` report, packet classes, `secure` joining pending work, and the SMP timer bound to submission (Host operation ownership); and every AES block through the provider's `encrypt_fn`: `smp_crypto.zig` builds AES-CMAC on it and its functions take the provider; the bond `Store` vtable's functions take it as an argument (`load_fn(ctx, peer, crypto)`, `save_fn(ctx, bond, crypto)`, `remove_fn(ctx, peer, crypto)`), since all three run `ah`, and `smp_bond.Error` gains `CryptoFailed`; `Host` passes its configured provider to every `Store` call (AES through the provider). Every implementer and direct caller of `Store` changes with it: the host tests' stores (`host.zig:FailingStore`, `smp.zig:TestStore`), `smp_bond_test.zig` and `selftest_ble_smp.zig` (rows below). The host tests' providers (`host.zig:UnusedCrypto`, `smp.zig:TestCrypto`) gain `encrypt_fn`. |
| `port/espressif/esp/src/hal/radio/bluetooth.zig` | Keeps `Controller`; `transport()` returns an `HCI_Transport`. `host` stays as a re-export of `microzig.drivers.ble.host`. `smp_hardware.zig` implements `SMP_Crypto` on the C6 ECC block, finishing each job in its first step. Today's provider is a `const smp.Crypto` with a null context (`bluetooth.zig:security_crypto`), which has nowhere to keep a job between `start_fn` and `step_fn`; it becomes a caller-owned `Provider` struct that holds one job, which `bluetooth.zig` exports as the type `SecurityProvider` in place of the `security_crypto` constant. Its `start_fn(.dh)` checks the peer's point with `ecc.verify` (`hal/ecc.zig`: canonical coordinates, then the hardware's point-verification mode) and refuses an off-curve point there, as the contract requires; today the check happens only inside `ecc.multiply`. The controller ABI hooks `controller_key` and `controller_dh` keep calling the one-shot functions, which need no job. Its `encrypt_fn` runs one ECB block on the C6 AES accelerator through `hal.aes.crypt` (TRM §19.4 block transform), not software AES. |
| `port/espressif/esp/build.zig`, `port/espressif/esp/src/hal/radio/ble/smp_bond_test.zig` | `build.zig` drops its `ble_host_tests` artifact: the host's tests run from `drivers/`. `smp_bond_test.zig` stays in the ESP port: it is an NVS-backed integration test that imports the HAL's `nvs` module, so moving it would break the rule that `drivers/src/ble/` imports only `std` and `drivers.base`. It reaches the moved `smp_bond.zig` and `smp_crypto.zig` through a `drivers` module import, the form `build.zig` already uses for its host tests. Its `load`, `save` and `remove` calls pass the host tests' deterministic provider (`smp.TestCrypto`, whose `encrypt_fn` is `std.crypto`'s AES), so its RPA cases run `ah` through the provider interface; its direct `ah` call passes the same provider, as does every direct caller of `smp_crypto`'s functions (`smp.zig` and this test). |
| `examples/espressif/esp/src/selftest_ble_smp.zig`, `selftest_coex_ble_peer.zig`, `ble_bench.zig` | The ESP examples that call `connect_address` or `connect_named`. They pass `ConnectionParameters.default`, which is today's parameter set, so their behavior does not change. `selftest_ble_smp.zig` also passes `ble.security_crypto` to `configure_security` and calls its `random_fn` with a null context; it gains a `ble.SecurityProvider` variable and passes that provider's interface instead, also to its direct bond store calls (`remove`, and the `load` checks after a pairing and after a removal), which now take the provider. It checks the C6 provider's `encrypt_fn` against FIPS-197 Appendix C.1, the Core's Appendix D `ah` vector and its f5 vector (Evidence). The new gate peer (`selftest_ble_gate_peer.zig`, below) creates its own `ble.SecurityProvider` the same way. |
| `core/src/cpus/cortex_m/memory.zig`, `port/nordic/nrf5x/src/hal.zig` | Cortex-M C ABI memory routines. The nRF HAL exports strong `memcpy`, `memset` and `memmove` only with `hal.ble`. |
| `port/nordic/nrf5x/src/hal/radio/ble.zig` | `Ble`: the caller-owned handle (state, SDC pool, reply slot, entropy ring), `init` (MPSL), `enable` (SDC), `service`, `low_priority_stats`, `transport()`, HFCLK and temperature. One routing pointer `owner: ?*Ble`. |
| `port/nordic/nrf5x/src/hal/radio/ble/hci_command.zig` | Pure: validate an HCI command packet, call the matching `sdc_hci_cmd_*` through a function table, encode Command Complete or Command Status. |
| `port/nordic/nrf5x/src/hal/radio/ble/memory.zig` | Pure: comptime pool bound for the role configuration. |
| `port/nordic/nrf5x/src/hal/radio/ble/entropy.zig` | The entropy pool (Entropy pool): `start`, the RNG interrupt handler that fills the ring, the foreground `take` with its deadline, which serves `rand_poll` and the provider's `random_fn`, and the non-blocking whole-draw take the key-pair job uses. The ring arithmetic is a pure function with host tests. |
| `port/nordic/nrf5x/src/hal/radio/ble/crypto.zig` | `SMP_Crypto` for the nRF: randomness from the pool, with the HAL option `cc310_trng` XORed with CryptoCell TRNG bytes through `hal.cc310.trng.mix` (designed in [nrf-cc310.md](nrf-cc310.md), Entropy, not built yet; `rand_poll` is unchanged); the key-pair job's draw (non-blocking, with its own entropy deadline) and the DH job's point validation; one unit of the P-256 job per `step_fn`, the job being `p256_job.zig`, or `cc310_job.zig` on the CryptoCell with the HAL option `cc310_p256` (designed in [nrf-cc310.md](nrf-cc310.md), not built yet), and `Unit` the chosen job's unit enum; `encrypt_fn` through MPSL's `mpsl_ecb_block_encrypt_extended` on the ECB peripheral, from the provider's own RAM staging (contract below). Holds one job at a time in the caller-owned provider. `last_unit` (port-side, not part of `SMP_Crypto`) names the kind of unit the last `step_fn` ran (`draw` also when the draw found too few bytes), for the gate's wrapper. |
| `port/nordic/nrf5x/src/hal/radio/ble/p256_job.zig` | Pure: the sliced, constant-time P-256 scalar multiplication built on `std.crypto.ecc.P256`'s public declarations, with host tests against `P256.mul` (P-256 is sliced). |
| `port/nordic/nrf5x/src/hal/time.zig:time_ready`, `read_unchecked` | `time_ready` is pure: whether a `hal.time` call may proceed, from the BLE option and whether the RTC has started; the panic below is its false branch. `get_time_since_boot`, through which every public `hal.time` call reads the clock, checks it and then calls `read_unchecked`, the HAL-internal reader without the check, which the SWI5 handler uses (Execution context). |
| `port/nordic/nrf5x/src/hal/rng.zig` | `fill` is a compile error in a BLE image: the RNG belongs to `entropy.zig` (Resource ownership). |
| `port/nordic/nrf5x/src/hal/radio/ieee802154.zig` | Uses one MPSL timeslot session when both radios are selected. Foreground `Ble.service` pumps the session. |
| `port/nordic/nrf5x/build.zig:with_ble` | Build-time opt-in: derives a target whose HAL imports the translated SDC/MPSL headers and links the libraries. |
| `scripts/image_compare.sh` | Builds every non-radio nRF and ESP example at two commits and compares image hashes (Off means unchanged). |
| `examples/nordic/nrf5x/src/selftest/ble.zig` | The nRF BLE self-test for the XIAO nRF52840 Sense advertises and accepts a connection, scans for and connects to a peer, and reports the measurements listed under Evidence. It reports the `provider_aes_vectors` check separately from `provider_draws`. Its link is the undefined-symbol gate. Built from `examples/nordic/nrf5x/build.zig` on a `with_ble` target. |
| `examples/nordic/nrf5x/src/selftest/ble_gate.zig`, `examples/espressif/esp/src/selftest_ble_gate_peer.zig` | The pairing gate's two images (Gate): the nRF side, and the ESP32-C6 peer that drives each run's traffic. The peer builds from `examples/espressif/esp/build.zig`. The nRF side wraps the crypto provider, to time each `step_fn` call with its unit kind and each job's wall time, and forwards `encrypt_fn`, timing each call (report only); it reads `Ble.low_priority_stats()` once when the connection completes and once at the app's own `disconnect` (or at the reported Disconnection Complete, if the link drops first), so the low-priority figures cover the whole connection (Gate). For the control repetition the provider wrapper runs a whole job in one `step_fn` call. |
| `examples/nordic/nrf5x/src/selftest/p256.zig` | `selftest_p256`: the one-shot P-256 times, and the sliced job's result against `std` and the worst time of each unit kind, the key-pair job's draw included (P-256 is sliced). With the CryptoCell backend ([nrf-cc310.md](nrf-cc310.md), BLE P-256 on the PKA, not built yet) it indexes its arrays by `std.EnumArray(Unit, …)` and prints every `std.enums.values(Unit)` of the chosen job's `Unit`, so the same code reports either job's unit kinds. |

## Invariants

### Opt-in

- **Host location.** The host goes to `drivers/src/ble/`, not `modules/`. `ARCHITECTURE.md`
  reserves `modules/` for packages MicroZig does not depend on, and its IEEE 802.15.4 section puts
  protocol stacks that sit on a base interface there: an OpenThread wrapper over
  `IEEE802154_Radio`. The BLE host differs: it is MicroZig's own Zig code, not a wrapped external
  stack, and the ESP HAL depends on it (the `host` re-export in `bluetooth.zig`).
  A `modules/` package would make a port depend on a package MicroZig does not depend on.
  `drivers/` is already imported by every port, and Zig compiles only referenced declarations, so a
  non-BLE image gains nothing.
- **Two switches.** A BLE image uses a target from `with_ble(target)`. It resolves the lazy
  `sdk-nrfxlib` and `nrfx` v4.7.1 dependencies, plus CMSIS_6 v6.4.0 (the core headers the MDK
  includes) and the repo's `modules/foundation-libc` headers (the C headers the SDC and MPSL
  headers include), and translates the SDC/MPSL headers, with a config shim of ours holding only
  the macros `nrfx.h` requires. It adds the result as a HAL import and links
  `libmpsl.a` and `libsoftdevice_controller_multirole.a`, from the soft-float directory the port's
  `eabi` target selects (nrfxlib `mpsl/Kconfig`); the build fails if the file is missing. Multirole
  is the only variant with both advertiser and central; the smaller variants are a later size
  option. The translated module is a HAL import named `nrf_sdc`. The app also sets
  `microzig_options.hal.ble = true`, a new `HAL_Options` field (default false). `hal.zig` imports
  `nrf_sdc` only inside `if (microzig.options.hal.ble)`, so the option without `with_ble` fails to
  compile on the missing module, and the doc comment on the option says to use `with_ble`. The
  reverse (a `with_ble` target without the option) cannot be detected, since Zig has no
  `@hasImport`, and needs no check: the unreferenced module adds nothing, and archive members are
  linked only when referenced.
- **Off means unchanged.** With `hal.ble` false, `default_interrupts`, `hal.init`, `hal.time` and
  every API refused below compile as today, and targets not derived through `with_ble` carry no new
  import. The PR adds `scripts/image_compare.sh`: it builds every non-radio nRF and ESP example at
  the base and head commits and compares the SHA-256 of each image. So that it cannot pass without
  comparing anything, the script fails when the two commits are the same, when an example fails to
  build at either commit, or when it compared no image. The PR reports the result with the list of
  images compared.
- **Undefined symbols.** The libraries' imports (libc and `__aeabi_*` helpers) cannot be read from
  the headers. The BLE example's link is the gate: a missing symbol fails the build, and the
  implementation lists what it provides. Archive members are linked only when referenced, so a link
  that pulled none proves nothing: the gate counts only when the linked image's symbol table holds
  `mpsl_init` and `sdc_enable`, and the PR shows that listing.

### Lifetime and state

- **One handle, one routing pointer.** All state lives in a stationary caller-owned `Ble`. The
  SWI5 handler and the MPSL and SDC callbacks, which have no context argument, reach it through
  `owner: ?*Ble`. `Ble.init` sets `owner` under a critical section as its first step (Init order
  step 0), before it enables any line, and a second owner is rejected. Nothing is torn down (the
  handle is held for the boot, as ESP BLE is), so the pointer never clears. This is the singleton
  routing exception in `ARCHITECTURE.md`, in the form ESP Wi-Fi and ESP-NOW use (`owner`, second
  owner rejected; [interrupts.md](interrupts.md)).
- **Handlers check only `owner`, never `phase`.** `phase` is foreground-only (Ownership), and lines
  are enabled during `Ble.init` while the phase is still `uninitialized` (Init order). So each
  routed handler and callback does the same thing in every phase in which its line or caller can be
  active: SWI5 sets the flag; the RNG handler stores or drops the byte; the SDC and MPSL callbacks
  act as in `enabled`. A handler or callback that finds `owner` null resets (Failures reset): no
  line is enabled before `owner` is set, so null means that order broke, and returning would lose
  MPSL's signal (SWI5) or re-enter forever with `EVENTS_VALRDY` still set (RNG).
- **MPSL starts in `Ble.init`, not `hal.init`.** In a BLE image `hal.init` leaves CLOCK, RTC0 and
  `hal.time` alone. `Ble.init` does the whole bring-up, so it does not matter whether the app
  overrides `init` (`core/src/microzig.zig:microzig_main` runs `root.init` instead of `hal.init`
  when the app has one). In a BLE image, a `hal.time` call before `Ble.init` has started the RTC
  panics with "hal.time before hal.ble init", because `sleep_us` and every deadline spin on a clock
  that would never advance (`time.zig:sleep_us`). The check is the pure predicate
  `time.zig:time_ready`. MPSL is not running yet, so a hang there leaves no radio timing undefined.
  The order is:

  0. Set `owner` under a critical section; with another owner already set, return
     `AlreadyInitialized` and touch nothing.
  1. VTOR (below).
  2. Set all priorities (below).
  3. Clear pending on SWI5.
  4. `mpsl_init(&lfclk, SWI5_EGU5, assert_handler)`. It enables RTC0, TIMER0 and ECB (the reserved
     instances with interrupts), POWER_CLOCK and SWI5 itself (`mpsl.rst`, Interrupt configuration),
     so the glue enables none of them. RADIO is in `mpsl.rst`'s list of reserved instances without
     interrupts, and the RADIO interrupt is the application's to enable only when it uses the
     Timeslot API; when RADIO's line is enabled for the SDC is unpublished (unverified). The glue
     does not enable it either; its priority and vector are set all the same (Interrupts).
  5. `mpsl_clock_hfclk_latency_set`.
  6. `hal.time` on RTC1.
  7. Start the entropy pool (`entropy.zig:start`, Entropy pool): set bias correction
     (`CONFIG.DERCEN`), clear `EVENTS_VALRDY`, clear the RNG line's pending bit, enable the VALRDY
     interrupt and the RNG line, then trigger `TASKS_START`. Zephyr does the same steps, but
     enables the NVIC line after `TASKS_START` and does not clear its pending bit
     (`entropy_nrf5.c:entropy_nrf5_init`).
  8. If `low_priority_pending` is set, store a fresh RTC1 reading in `low_priority_pended_at`: the
     handler's reading may predate step 6, when it means nothing, and the gap of this pend lies
     inside `Ble.init`, outside every window the self-test and the gate measure. The handler writes the field only when it finds the flag clear, so while the flag is
     set the foreground is its only writer. Then `phase = mpsl_only`.

  The phase changes only at step 8, so lines fire while it is still `uninitialized`: from step 4
  MPSL's handlers (RADIO's once its line is enabled), SWI5 and ECB (and an MPSL assert), from step 6
  RTC1, from step 7 RNG. None of
  their handlers reads `phase` (One handle), and Events × phases lists each of them in that window.

  nrf-mpsl sets the low-priority line's priority and unpends it before `mpsl_init`
  (`nrf-mpsl/src/mpsl.rs:new`).
- **Init failure.** `Ble.init` returns `AlreadyInitialized` (another owner; nothing is touched) or
  `MpslInit` (`mpsl_init` returned `-NRF_EINVAL`, invalid parameters, `mpsl.h`). After `MpslInit`
  MPSL is not running. Whether `mpsl_init` enables any line before it returns `-NRF_EINVAL` is
  unpublished (unverified), so the glue assumes it may have: in one critical section it disables
  and unpends the five MPSL lines and SWI5, and only after that section sets
  `phase = init_failed`. Until the section, a line MPSL enabled could fire with the phase still
  `uninitialized`: SWI5 sets the flag, which `init_failed` never reads (`service` is a no-op
  there), and ECB resets. What MPSL's own handlers do when entered with MPSL uninitialized is
  unpublished (unverified); it needs `mpsl_init` to have enabled a line and an event to latch in
  that window. A pend latched before the section is cleared inside it, so no handler runs after
  it. VTOR stays pointing at the image's table (harmless). Steps 6 and 7 were not reached, so
  `hal.time` never started and the RNG line and its interrupt were never enabled; the priority
  step 2 gave the RNG line is left as it is (harmless with the line disabled). `owner` stays set
  so the handle cannot be reused. This is a configuration error (bad LF config), so the handle is
  terminal until reset. `init_failed` is a phase of its own because nothing in it may call MPSL;
  `failed` (an `enable` error) keeps MPSL running.

  A non-zero return from the latency call (step 5) resets (Failures reset) rather than returning
  an error. `mpsl_clock.h` documents only a zero return, so the branch has no documented cause,
  and backing out would mean `mpsl_uninit` with MPSL's handlers live: `mpsl.rst` says only that
  `mpsl_uninit` disables the low-priority line, not what becomes of a reserved-line interrupt
  pending when it returns.

  `mpsl_init` also returns `-NRF_EPERM`, "MPSL is already initialized" (`mpsl.h`). `Ble.init`'s
  owner check guards the only `mpsl_init` call in the image (the `nrf_sdc` import belongs to the
  HAL, and no example imports it), so that return cannot happen. If it does, MPSL is running under someone else, and
  disabling its lines would cut it, so the glue changes no line and resets (Failures reset):
  `unreachable` would be undefined behavior in ReleaseSmall.
- **VTOR.** On boards linked behind a bootloader (XIAO nRF52840 Sense at 0x27000), interrupts reach
  the app through the MBR and the disabled SoftDevice's forwarding. `Ble.init` writes VTOR to the
  table startup uses, chosen by the same comptime switch as `core/src/cpus/cortex_m.zig:_start`:
  `ram_vector_table` when `using_ram_vector_table` (which `_start` has already installed, so the
  write is a no-op assertion), otherwise the flash `_vector_table`. It ends with DSB and ISB, as
  Zephyr does (`arch/arm/core/cortex_m/prep_c.c:relocate_vector_table`).

### Execution context

- **Every MPSL and SDC call runs in the foreground.** `mpsl.rst` (Scheduling) asks that
  `mpsl_low_priority_process` run in thread context, not in the software interrupt handler, and that
  MPSL APIs never run concurrently. `sdc_hci.h` asks that HCI APIs run at the priority of
  `mpsl_low_priority_process`. NCS's SWI handler only submits work to the "MPSL Work" thread
  (`subsys/mpsl/init/mpsl_init.c:mpsl_low_prio_irq_handler`). embassy's handler only wakes the task
  whose `run()` calls the process (`nrf-mpsl/src/mpsl.rs`). Here the SWI5 handler checks `owner`
  (One handle), and when it finds the flag clear it stores the RTC1 time in
  `owner.low_priority_pended_at`. It reads the time through `time.zig:read_unchecked`, which takes
  no lock and skips the `time_ready` check that `get_time_since_boot`, and so every public
  `hal.time` call, makes; so a pend from step 4 of `Ble.init`, before step 6 starts RTC1, cannot
  panic in the handler. That reading is meaningless; Init order step 8 replaces it once RTC1
  runs, so every gap counted below is a real one. The handler then sets
  `owner.low_priority_pending` (atomic, release) and returns. `Ble.service()` clears the flag
  before calling `mpsl_low_priority_process`, so a pend during the call is kept; when the flag was
  set it takes the SWI5-to-`service` gap from `low_priority_pended_at`, keeping the longest and a
  count of the pends it handled; and it makes the RC calibration call when due.
  `Ble.low_priority_stats()` returns the longest gap and the count since its last call and resets
  both (the self-test and the gate read them). A pend still outstanding when it is called (the
  flag set) counts in both, with its age so far (now − `low_priority_pended_at`) as its gap, so a
  read taken between a pend and its `service` does not lose it; `service` later counts that pend
  in the next call's figures as well. Callbacks run "in the same
  execution priority as `mpsl_low_priority_process`" (`mpsl_clock.h`, `sdc.h`, `sdc_soc.h`); with
  one foreground context, that is the foreground. The headers do not say the callbacks run only
  from `mpsl_low_priority_process`, so the design also allows them synchronously inside an MPSL or
  SDC call the foreground makes (`sdc_enable`, an `sdc_hci_cmd_*` inside `send_command`,
  `mpsl_clock_hfclk_src_request`). That includes `rand_poll`, which "must block until length bytes
  of random numbers were written" and "will be executed in the same context as
  mpsl_low_priority_process" (`sdc_soc.h`), so its wait is part of the latency of whichever
  foreground call it runs in (timing table).
- **Who calls `service`.** The nRF transport calls it before every `sdc_hci_get` and on every pass of
  its receive wait. The wait polls (service, `sdc_hci_get`, clock) without `WFE`: `hal.time` arms no
  compare at a caller's deadline (its RTC interrupt fires only at the 23-bit midpoint and overflow,
  `time.zig:init`), so a `WFE` could sleep past the deadline. Low-power waiting needs a deadline wake
  in `hal.time` and is out of scope. A host blocked in `poll`, `connect` or a GATT procedure
  therefore keeps MPSL serviced. An app doing other work calls `hal.ble.service()`. Interrupt
  handlers never call MPSL, the SDC or `service`; with one foreground context, that is the whole
  synchronization rule for the libraries. The glue's own state that an interrupt shares with the
  foreground is the SWI5 flag with its pend time, the entropy pool and `hal.time`'s period count,
  each with the guard in the Ownership table.
- **One context, so a long call stalls every poller.** While a foreground call runs, nothing else
  in the foreground does: not `service`, not the USB stack's `poll`
  ([usb-device.md](usb-device.md): "Poll regularly in foreground"), not the app's own loop. So no
  foreground call the glue or the host makes may be long. P-256, the longest work the host does,
  runs as a sliced job (below); the waits that remain are the entropy waits, which happen only
  when the pool lacks bytes (Entropy pool), and the library calls themselves.
- **Memory operations in each pass.** HCI packets passed by value, buffer wipes, P-256 field
  values and provider staging all contribute to foreground time. With `hal.ble` enabled, the
  nRF HAL overrides Zig's ReleaseSmall byte loops for `memcpy`, `memset` and `memmove` with
  Cortex-M routines that use word accesses on naturally aligned spans and byte accesses
  elsewhere. The exports are selected at compile time.
- **Latency target.** The two sources disagree: "as soon as possible (at least within a couple of
  ms)" (`mpsl.rst`) and "within reasonable time (a at least a few 100 ms)"
  (`mpsl.h:mpsl_low_priority_process`). The design takes 2 ms as the steady-state target and the
  header's few hundred ms as the hard limit.
- **P-256 is sliced.** The `selftest_p256` self-test, on the XIAO nRF52840 Sense in ReleaseSmall,
  measured `std.crypto` P-256 at about 241 ms for a key pair and 248 ms for a DH, the worst over
  all its repeats. Inside the key-pair timing: taking 32 bytes from an entropy pool, the zero,
  debug-key and canonical-scalar checks, the base-point multiplication and the encoding of the
  public key.
  Inside the DH timing: decoding and validating the peer's point, the multiplication and the
  encoding of the shared X. Outside both: filling the pool from the RNG, which is done before each
  timed call. The image does not run MPSL. Times come from `hal.time` (RTC ticks of about 30.5 µs).
  As one call each, both would hold the foreground for over a hundred times the target. Nothing
  published says which link-layer work needs the low-priority context (`softdevice_controller.rst`
  is silent; `sdc.h` and `sdc_soc.h` place only the host callback and `rand_poll` there), so
  showing that such a block cannot lose a link would take a hardware proof of its own. Instead the
  provider never blocks: it runs each scalar multiplication as a job of bounded units, the host
  runs one unit per poll pass, and the transport services MPSL between units. The foreground then
  meets MPSL's stated latency, and the gate only measures that it does.
  - **The job.** `p256_job.zig` (pure, imports only `std`, host-tested) runs the multiplication
    that `std.crypto.ecc.P256.mul` runs (Zig 0.17.1, the pinned version, `lib/std/crypto/pcurves/p256.zig`):
    a table of the multiples 0·P to 15·P, then the scalar's 64 four-bit windows from the top, each
    a constant-time table select and one addition, with four doublings between windows. `std`
    keeps that loop (`pcMul16`), its select (`pcSelect`), its table builder (`precompute`) and its
    base-point table private, so the job rebuilds them from public declarations only: `P256.add`
    and `P256.dbl` (the complete formulas of Renes, Costello and Batina 2015, Algorithms 4 and 6,
    as cited in the source), `P256.B`, `P256.identityElement`, `P256.basePoint`, `P256.rejectIdentity`, the
    public coordinate fields `x`, `y` and `z`, and from `P256.Fe` (declared in
    `lib/std/crypto/pcurves/p256/field.zig` as an instance of `common.zig`'s `Field`) `cMov`,
    `add`, `sub`, `dbl`, `mul`, `sq` and `toBytes`. The base-point table uses `P256.add` and
    `P256.dbl` at compile time, as `std` computes its own. Both runtime addition paths use the same
    complete formula as `P256.add`, with seven field multiplications per half. `Fe.invert` is
    public but one indivisible call, so
    the conversion to affine coordinates uses Fermat's little theorem instead: z^(p−2), left to
    right over the bits of p − 2, which has 128 one bits, so 255 squarings and 127
    multiplications. The units:

    | Unit | Work | Key pair | DH |
    | --- | --- | --- | --- |
    | `draw` | take 32 bytes from the entropy pool and run the scalar checks (Constant time) on one candidate; a step whose take finds too few bytes, or whose candidate is rejected, makes no other progress | 1, or 2 after a rejected candidate, plus any steps that found too few bytes (bounded by the draw deadline) | 0 |
    | `table` | one `dbl` for an even multiple or the first half of an addition for an odd multiple, building 2·P to 15·P | 0 (compile-time table) | 14 |
    | `table_finish` | second half of a table addition, storing the odd multiple | 0 | 7 |
    | `add` | constant-time select of the window's multiple and the first half of the addition | 64 | 64 |
    | `add_finish` | second half of a window addition, storing the new accumulator | 64 | 64 |
    | `dbl` | one `dbl` (10 multiplications, 3 squarings) | 252 | 252 |
    | `invert` | 12 field operations of z^(p−2) (each one `sq` or one `mul`); the last unit has 10 | 32 | 32 |
    | `encode` | x·z^(−1) and y·z^(−1) (two `mul`), `toBytes` | 1 | 1 |
    | total | | 414 (415 after a rejected candidate), plus short draw steps | 434 |

    `last_unit`, the self-test and the gate report the two halves under their separate unit names.

    With the HAL option `cc310_p256` the job is `cc310_job.zig` instead: the same algorithm, slice
    budget and unit order, with the field arithmetic on the CryptoCell's PKA and its own `Unit`
    enum, whose units are whole point operations (no `_finish` halves); its unit table is in
    [nrf-cc310.md](nrf-cc310.md) (BLE P-256 on the PKA). `last_unit`, the self-test and the gate
    name units from the chosen job's `Unit`.

    The key-pair job's draw is its own unit, the job's first, so no arithmetic unit's time includes
    it and the split rule (Slice budget) applies to it like any other kind; the steps of a draw that
    found too few bytes are timed as `draw` too. The DH job decodes and validates the peer's point (`P256.fromSerializedAffineCoordinates`, a
    curve-equation check) when it starts, before its first unit. Before the inversion the job calls
    `rejectIdentity` on the result, as `std`'s `mul` does; that outcome is public.
  - **Constant time.** Once the scalar is drawn, no branch and no memory index depends on it or
    on a secret intermediate; the draw, below, branches only to discard a candidate. Apart from the
    draw steps, whose number depends only on public outcomes (a rejected candidate, discarded, or
    a short pool), the unit sequence depends only on whether the point is the base point, so the
    number of steps and the work in each are the same for every scalar. A window is read at a
    position the unit counter fixes. The select reads all fifteen non-identity entries and keeps
    one with `Fe.cMov` under a mask computed without a branch, the expression `std`'s `pcSelect`
    uses (`(b ^ i) -% 1 >> 8`). The addition and doubling formulas are complete: no branch on
    equal or identity operands. The inversion branches only on the bits of the constant p − 2.
    The `Fe` operations are the fiat-crypto code `std` uses for its own constant-time `mul`. That
    the compiler emits no secret-dependent branch for this source in ReleaseSmall on the Cortex-M4
    is assumed exactly as it is for `std`'s `mul`, and is not checked here (unverified). The
    key-pair job's draw rejects zero, the debug private key and scalars not below the group order
    by drawing again (at most two candidates, as `selftest_p256` draws them). Each test is
    constant-time up to its one-bit outcome: zero and the debug key are compared with
    `std.crypto.timing_safe.eql`, which OR-accumulates the byte differences before one final
    comparison, and the order with `P256.scalar.rejectNonCanonical`, which uses
    `std.crypto.timing_safe.compare` (Zig 0.17.1 `lib/std/crypto/timing_safe.zig`,
    `pcurves/common.zig`). A rejected candidate is discarded, so the branch on the outcome reveals
    nothing about the key that is used.
  - **Same result as `std`.** Host tests compare the job's encoded result with
    `P256.mul(...).toUncompressedSec1()` for random scalars and for the edge scalars 1, 2,
    n − 1, n and 0 (the last two: the identity error on both sides) and all-ones, each on the base
    point and on a point decoded from its affine coordinates; they check that every scalar runs the
    same sequence of unit kinds; and they check the Core v6.2 Vol 3 Part H §2.3.5.6.1 debug key
    pair: the private key times the base point gives the published X and Y. `selftest_p256`
    repeats the comparison and the debug vector on the nRF52840.
  - **Slice budget.** One unit per `step_fn` call, and the target for one call is 1 ms: half the
    2 ms latency target, leaving the other half for the rest of a poll pass (dispatching one
    packet, sending queued PDUs) and `service` itself. Both figures sit well inside the 7.5 ms
    interval, so low-priority work MPSL asks for during one connection event is processed before
    the next; whether the SDC needs that is unpublished (unverified). The units are sized to one
    point operation or less. Before additions were split, `selftest_p256`
    measured the worst time of each unit kind (XIAO nRF52840 Sense,
    ReleaseSmall, MPSL not running, worst over all repeats): in the key-pair job `draw` 61 µs,
    `add` 794 µs, `dbl` 641 µs, `invert` 489 µs, `encode` 152 µs; in the DH job `table` 763 µs,
    `add` 824 µs, `dbl` 641 µs, `invert` 489 µs, `encode` 153 µs. Run back to back, a job took
    about 226 ms (key pair) and 235 ms (DH), averaged for each job kind. The self-test's wall
    time from a job's first unit to its last includes two `hal.time` reads per unit.
    A job's wall time in the host adds the poll passes
    between units. The unit readings come from `hal.time` and can fall short of the true time by
    up to one reading quantum, 32 µs (Timing budget), so the worst unit took at most 856 µs:
    144 µs inside the budget with MPSL off.

    The gate checks the margin with MPSL running. A step's
    `hal.time` wall time includes every interrupt handler that preempts it, MPSL's priority-0
    handlers among them, whose time per connection event is unpublished (unverified). So the
    gate's wrapper reports the worst step of each unit kind (from `crypto.zig:last_unit`) with
    MPSL running and link traffic, and the split rule applies to those figures: a unit kind whose
    worst gate step reads above 1 ms − 32 µs is split, by writing its formula as public `Fe`
    operations over two steps. The addition split applies to both window and table additions.
  - **AES through the provider.** SMP's other functions are AES-128: AES-CMAC (RFC 4493) for f4,
    f5, f6 and g2 (Core v6.2 Vol 3 Part H §2.2.5–§2.2.9) and one block for the RPA check `ah`
    (§2.2.2). A *Session entry call* below is one call of `Session.receive`, `Session.poll_io` or
    `Session.step` (`smp.zig`), the three Session calls that can run AES;
    `receive` runs `poll_io` after its PDU (`smp.zig:process`), and `step` replays a held PDU
    through that same path. AES runs only inside Session entry calls and the bond `Store` calls,
    never inside `step_fn`. In software (`std.crypto`) one block took about 1 ms, f5 about 11 ms
    and f4, f6 and g2 about 5 ms each, all inside one Session entry call (bench diagnostic on the
    XIAO nRF52840 Sense, ReleaseSmall: a `selftest_p256` build with an added timing line, MPSL off;
    a `selftest_ble` build timed one software block at the same figure with MPSL running). One block alone exceeds the slice budget, so slicing the software cannot meet it. The chips have AES hardware,
    so the host uses it: `SMP_Crypto` gains `encrypt_fn` (signature in the Code map), one AES-128
    block, key and block big-endian as in FIPS-197, synchronous. `smp_crypto.zig` builds AES-CMAC
    on it (subkeys from the encryption of the zero block, RFC 4493 §2.3), `f4`, `f5`, `f6`, `g2`
    and `ah` take the provider, and so do the bond `Store`'s `load`, `save` and `remove`, each of
    which runs `ah` (`smp_bond.zig:matches`). On the nRF the block runs on the ECB peripheral,
    which MPSL owns. `sdc_soc.h` says that while the SDC is enabled "the application should only
    use the provided APIs to access NRF_ECB", but the `sdc_soc.h` of the nrfxlib release used here
    provides no ECB function; `sdc_soc.h` opens by saying the interface "provides APIs for block encryption", yet declares
    none. `mpsl.rst` says "Limited access to some of these peripherals is provided through the
    following APIs", listing "``ECB`` through :file:`mpsl_ecb.h`". That `mpsl_ecb.h` is therefore the access the SDC
    permits is an inference from the two documents, not a statement in either. The provider calls
    `mpsl_ecb_block_encrypt_extended` (the non-deprecated form) without the little-endian flags,
    so key, block and result are big-endian, and with `MPSL_ECB_CLEARTEXT_IN_LOCAL_RAM`, since it
    passes its own RAM staging (`mpsl_ecb.h`: unless that flag is set the cleartext is copied to
    RAM). Like every MPSL call it runs in the foreground (`mpsl.rst`: MPSL APIs only from
    non-preemptible threads). Through it one block read at most 31 µs, within one reading quantum,
    and twelve back to back 153 µs (bench diagnostics on the same board and build with MPSL
    running: a `selftest_ble` build with an added ECB timing line, not kept in the tree; the gate's
    `encrypt_fn` report re-measures the single-call figure on every run). The largest function, f5, is
    13 blocks with its three subkey blocks. The most one Session entry call runs is 31 blocks: a
    Numeric Comparison initiator's `receive` of the responder's Pairing Random checks the
    responder's confirm (f4, 6 blocks) and computes the comparison value (g2, 6 blocks), and when
    the IO hook answers at once its `poll_io` in the same call computes f5 (13) and its own DHKey
    Check (f6, 6) (`smp.zig:process`). That is about 0.40 ms by the twelve-block figure, so the
    functions stay whole, one Session entry call each. The slice budget bounds `step_fn` alone;
    the bound that applies to AES is the 2 ms `service` target per poll pass (Timing budget). A
    pass runs `step` or `poll_io` and then one `receive` (`host.zig:pass`): at worst a `step` whose
    final unit (up to the 1 ms slice budget) completes the job and replays a held PDU (up to 25
    blocks), then a `receive` that checks the peer's DHKey Check and sends its own (two f6, 12
    blocks), about 1 ms plus 0.47 ms, under the 2 ms target. The gate's step
    check does not time them (it times `step_fn` alone); its gap check covers them, with the
    same pend-frequency inference as for the units, and its wrapper reports the worst single
    `encrypt_fn` call and the call count per repetition (Gate). On the C6 the provider runs the
    block on the AES accelerator through `hal.aes.crypt` in ECB mode (C6 TRM §19.4, the CPU block
    transform). A bond `Store` call runs `ah` only for a resolvable private address that matched
    no stored peer or identity address directly, on a record holding an IRK: `load` stops at its
    first match and runs at most one block per record, `remove` checks every record once, and
    `save` checks each record against both the bond's peer and its identity, so with eight
    records `load` and `remove` run at most 8 blocks and `save` at most 16. `std.crypto`'s AES
    stays only in the host tests' deterministic provider, through which the host tests check the
    CMAC against RFC 4493's examples and f4, f5, f6, g2 and `ah` against the Core's Appendix D
    vectors (Spec rules).
  - **Driving it from the host.** `SMP_Crypto` gains `start_fn`, `step_fn` and `cancel_fn` in
    place of `key_pair_fn` and `dh_fn` (consumer trace below). The Session gains two states,
    `key_pair` and `dhkey`, in which its job runs, and a one-PDU hold (Design tables, Session
    jobs). `negotiate` starts the key-pair job where it called `key_pair_fn`, and the Session
    enters `key_pair`; a responder still sends its Pairing Response at once, since that PDU carries
    no key. The peer's Pairing Public Key, received in the Session state `.public_key`, starts the
    DH job where `dh_fn` was called, and the Session enters `dhkey`. When a job ends, the Session
    continues exactly where the synchronous call used to return: after the key pair, an initiator
    calls `Session.public_key()`, the function that queues its Pairing Public Key, and enters
    `.public_key`; after the DHKey, the nonce, a responder's `Session.public_key()`, `confirm` and
    the PDUs that follow. While a job runs the peer may already have sent one PDU: the initiator's
    Pairing Public Key reaches a responder still generating its key, and a responder's Pairing
    Confirm (Just Works and Numeric Comparison) reaches an initiator still computing its DHKey.
    The Session holds the first well-formed PDU other than Pairing Failed (and, at the central,
    Security Request, which is ignored as in any active state) and replays it through `receive`
    when the job ends. No exchange sends two, so a second aborts with Unspecified. A PDU that fails
    `receive_pdu`'s length or opcode check is never held: it aborts with Invalid Parameters or
    Command Not Supported, as in any active state (`smp.zig:receive_pdu`). Pairing Failed and every
    other end of the procedure (abort, SMP timeout, disconnection, failed encryption) go through
    `erase_secrets`, which now also wipes the hold and, only while the Session is in `key_pair` or
    `dhkey`, calls `cancel_fn`; `erase_secrets` also runs from the other states (`abort`,
    `disconnected`, `tick`, a Security Request restart), where the Session has no job.

    `Host.poll` begins with `Session.tick` and then one `Session.step` when the Session still
    has a job, before `service_security` and the flush (Host operation ownership, Passes), so PDUs a finished job queues go out in the same pass, and
    it then calls `receive` with a zero timeout while a job remains, as it already shortens the timeout while an
    IO answer is outstanding. On the nRF, `receive` calls `service` before `sdc_hci_get`, so
    between two units MPSL is serviced at least once. The waits of `notify`, `write(…, true)`, an
    ATT exchange, `connect_*` and `disconnect` run procedure passes, which run a unit as an outer
    pass does; only a command pass (inside a command's own credit, slot or reply wait) and the
    drain run none, so a unit never runs between a command's build and its reply (Host operation
    ownership, Passes); `service_security` itself never waits. `secure`'s wait polls back to back,
    so a host blocked in `secure` advances a unit per pass; an app that drives `poll` itself
    advances one unit per call, and an app blocked in `notify` or an ATT exchange one per pass of
    its wait.
  - **The SMP timer.** Core v6.2 Vol 3 Part H §3.4: "The Security Manager Timer shall be reset
    when an L2CAP SMP command is queued for transmission"; on reception it is reset only for a
    Security Request or a Pairing Request, and "should be reset upon reception of a Keypress
    Notification". At 30 s the procedure fails. The timer keeps running while a job runs, so what
    counts is the longest stretch in which a side queues no SMP command, counting both sides'
    jobs. With both sides on this host:
    - a responder queues its Pairing Response, then nothing until its Pairing Public Key, which
      follows its key-pair job (415 units at most, with a rejected candidate) and its DH job (434),
      and the DH job waits for the initiator's Pairing Public Key: at most 849 of its own units,
      plus short draw steps (below) and any wait for a slower initiator's key pair;
    - an initiator queues its Pairing Public Key, then nothing until its next command (Pairing
      Random for Just Works and Numeric Comparison, Pairing Confirm for Passkey Entry), which
      follows the responder's key-pair and DH jobs (the responder's key-pair job can still be
      running when the initiator's Public Key arrives) and then its own DH job: at most
      415 + 434 + 434 = 1283 units, plus short draw steps.

    These counts are of units that make progress. A key-pair job's draw steps that find too few
    bytes in the pool add to them, but those steps end by the draw deadline, 63.5 ms after the
    job's first step, plus one pass (Timing budget, key-pair job draw). At one unit per `poll`
    pass, an app whose passes are at most 13 ms apart during pairing, on both sides, finishes
    1283 units in about 16.7 s; at 20 ms the same units take about 25.7 s. In Passkey Entry a side whose
    passkey is not yet entered owes its first Pairing Confirm until it is (`smp.zig:passkey_confirm`,
    `confirm_owed`), inside the same stretch. At the 13 ms figure, about 13.2 s of the timer remain
    for that entry after the short-draw allowance. Numeric Comparison's confirmation comes after
    the nonce exchange, before DHKey Check, in a stretch with no job. The slice budget is 1 ms,
    so the app's poll interval sets the bound. A host blocked in `secure` polls back to back, and
    then the stretch is the jobs' back-to-back run times plus the passes between units. Before
    the split, those job times summed to about 226 + 235 + 235 ms, under 0.7 s.
    Against a peer on another stack, its own key generation replaces its share of the
    units. The doc comments on `poll` and `configure_security` give the 13 ms figure. A procedure
    that times out cancels its job. The ESP host restarted its timer on every PDU it accepted
    (`smp.zig:receive_pdu`, the deadline update at its end), more often than §3.4 requires on
    reception; the moved host follows §3.4: on reception only Security Request, Pairing Request
    and Keypress Notification reset it, and on sending, the transport's acceptance of each PDU does
    (Host operation ownership, SMP timer). The bound above uses that rule.
  - **Key pair: one per pairing, generated in place.** Core v6.2 Vol 3 Part H §2.3.6: "A device
    shall generate a new public/private key-pair after every pairing (successful or failed)." Every
    `negotiate` starts a new key-pair job, and the key lives in the Session, which lives only for
    one connection. The earlier design kept a prepared-key slot in the `Host`, filled between
    connections, only to move a 241 ms block off a live link. A sliced job does not block, so the
    slot would save only the key pair's wall time from each pairing, at the cost of an API, a
    move-by-value invariant with its tests, and a gate run; it is dropped. trouble generates one
    key pair for the life of its security manager (`host/src/security_manager/mod.rs`,
    `SecurityManager::new`); this design does not, because of §2.3.6.
  - **Gate.** The claim to check on hardware is the slicing's: while pairing, under link stress,
    the foreground services MPSL within the 2 ms target. The SDC's documentation does not say what
    happens to a link when that target is missed, so the gate does not test that; it shows the
    target is met under conditions where a stalled foreground would cost the link. It runs between
    the XIAO nRF52840 Sense (`selftest/ble_gate.zig`) and an ESP32-C6 peer
    (`selftest_ble_gate_peer.zig`), with the shortest baseline (BCV) interval, 7.5 ms (Core v6.2
    Vol 6 Part B §4.5.1; shorter values belong to the Shorter Connection Intervals feature, §4.6.50,
    `SDC_MEM_SHORTER_CONNECTION_INTERVALS` in `sdc.h`, which is not enabled), latency 0, the
    shortest supervision timeout, 100 ms (§4.5.2), so any stall that costs the link shows as a
    disconnection, and ACL traffic from the peer throughout the pairing. Both sides run this host,
    and both set IO capability NoInputNoOutput, so every pairing is Just Works. Run 1 (nRF
    initiator) exercises the responder's Pairing Confirm held at the initiator during its DH job,
    since the responder queues that Confirm right after its Pairing Public Key. In run 2 the
    initiator is the ESP32-C6, whose provider finishes DH in its first step, so that hold does
    not occur there; no peer wrapper stretches it. Either run exercises the initiator's Pairing
    Public Key held at the responder during its key-pair job whenever the initiator's key pair
    finishes first. The report says, per repetition, which holds occurred.
    `Host.start_security()` is the first half of `secure`: the same checks and results, then the
    Session's `start` (for a bonded central, LE Enable Encryption queued as the security command)
    and one non-blocking step, returning at once without waiting for credit, Command Status or
    encryption; later passes finish the work (Host operation ownership; Entry points × phases,
    security work). `secure` becomes `start_security` followed by its wait loop, and joins
    security work already pending instead of refusing it (Host operation ownership, `secure`).
    The peer as central uses it to keep sending while it pairs.

    1. nRF central to the ESP32-C6 peripheral: `connect_address` with interval 7.5 ms (minimum and
       maximum), latency 0, supervision timeout 100 ms. The nRF discovers the peer and subscribes,
       and the peer notifies continuously from the subscription until the link ends; the nRF then
       calls `secure`.
    2. nRF peripheral to the ESP32-C6 central, with the same parameters. The nRF calls
       `advertise`, then loops on `poll(10)`: the connection, the central's Pairing Request and the
       rest of the pairing reach its Session through `poll`, which runs one job unit per pass, and
       10 ms keeps its passes inside the SMP timer's 13 ms (and `poll` waits zero while a job
       runs). The central discovers the nRF, calls `start_security`, and sends Write Commands
       (`write(…, true)`) continuously, looping on `poll(0)` and its write, until the link ends.

    In both runs the peer keeps its traffic up after encryption is on, and the nRF app waits
    200 ms, two supervision timeouts, still polling, before its own `disconnect`, so a link lost
    to a stall in the pairing's last passes shows before the app ends the link. The nRF measures
    gaps between matching peer ATT packets from the first observed SMP fragment to the start of
    the hold, then separately through the end of the hold. Each phase includes the gaps from
    its start to the first packet and from the last packet to its end. Each phase requires
    matching traffic with no gap greater than the supervision timeout (100 ms), less the
    32 µs clock reading allowance: each peer stops sending while its own pairing crypto runs
    in one step, which takes tens of milliseconds, so a bound of a few connection intervals
    would measure the peer, not the link. The report gives the longest observed gap in each phase.
    During the hold an idle poll is normal. Any local error or loss of encryption or of the
    link fails the repetition, including a control.
    The traffic measurements freeze when the app takes its disconnect checkpoint or observes
    the link drop, whichever comes first. The host can still dispatch SMP, crypto and ATT
    work while waiting for Disconnect without changing the recorded traffic.

    Each run has ten repetitions, each from a new connection, then one control repetition (below).
    Core v6.2 Vol 6 Part B §4.5.2 treats an ACL link that fails to establish after six connection
    events as lost. If the link ends with reason 0x3E (Connection Failed to be Established) before
    either side sends an SMP PDU, the gate reports the attempt as `VOID` with its figures and
    retries the same repetition. It detects the start of SMP traffic at the first HCI ACL
    fragment on the LE SMP channel in either direction. This rule applies to both sliced and
    control repetitions. The run allows three replacements in total and fails on a fourth void,
    naming the cause. A 0x3E after SMP starts fails the repetition, and all other failures still
    count. The run reports its void count separately, with every attempt included in `attempted`.
    At boot the nRF image logs `hal.power.reset_reason()` and then clears the flags it read with
    `clear_reset_reason` (`hal/power.zig`). The flags accumulate across resets (port README, POWER
    reset reason), so a flag an earlier reset left set reads again until it is cleared; the logged
    value is therefore informational. What fails a run on a reset is the single-boot rule: a run
    counts only if one boot produced its reset-reason line and the run's final report. The nRF
    image:
    - wraps the provider: it times every `step_fn` call with `hal.time`, records its unit kind
      (`crypto.zig:last_unit`), and records each job's unit count and wall time, from `start_fn`
      to the step that returns the result;
    - forwards `encrypt_fn` to the provider, timing each call with `hal.time`, and records per
      repetition the worst single call and the number of calls. This is reported, not checked:
      AES runs inside Session entry calls, outside `step_fn` (AES through the provider), so the
      step check does not see it, and the gap check is what covers it;
    - reads `Ble.low_priority_stats()` once when the host reports LE Connection Complete,
      which opens the repetition's window (the figures that read returns cover the time before
      the connection and are reported, not checked), and once more just before the app's own
      `disconnect`, which closes it, or, if the link drops first, when the host reports that
      Disconnection Complete. The gate reports the window's figures even if the link drops.
      So one window covers the whole connection: discovery, the pairing with both
      jobs, and the 200 ms hold. A pend still outstanding at the closing read counts in it with
      its age so far (Execution context).

    The step check needs no window: each `step_fn` call is timed on its own. It times `step_fn`
    alone; the rest of a pass, the AES work of Session entry calls included, is covered by the
    gap check only.

    A repetition passes when the pairing completes and the only Disconnection Complete has reason
    0x16, Connection Terminated by Local Host (Core v6.2 Vol 1 Part F §2.22), from the app's own
    `disconnect`, and its window passes: the window counted at least one pend (otherwise its gap
    says nothing, and the gate fails naming the repetition), and its longest gap reads at most
    2 ms − 32 µs. Over the ten repetitions, every `step_fn` call reads at most 1 ms − 32 µs. Both
    are `hal.time` readings, which can fall short of the true time by one reading quantum (Timing
    budget). The gate passes when every one of those repetitions passes, the control passes, and
    no MPSL assert, SDC fault or glue reset occurs. The report gives, per repetition, its window's
    longest gap, pend count and length, which holds occurred, and its worst single `encrypt_fn`
    call and `encrypt_fn` call count; per job, its unit count, worst step per unit kind and wall
    time; and the worst step of each unit kind over the ten repetitions, which the split rule
    (Slice budget) reads.

    The gap check sees a stall only when a pend falls in it, so it relies on pends being frequent,
    and that is an inference, not a documented guarantee. The SDC's host callback "will be
    executed when HCI data or and HCI event is available" and "in the same context as
    `mpsl_low_priority_process`" (`sdc.h:sdc_enable`), and the peer sends ACL data in every
    connection event, so the inference is that each 7.5 ms connection event makes HCI data
    available and MPSL pends SWI5 to deliver it. Neither header says that MPSL pends SWI5 for that
    (unverified). The report's pend count and window length per repetition let the count be
    compared with the connection events the window held; the step check bounds every unit
    whatever the pends do, but not the AES work of a Session entry call, which only the gap
    check sees and so rests on the same inference (its size is in the `encrypt_fn` report); and
    the control (below) shows that a pend falls in, and is measured
    across, a block the size of the one-shot key pair.

    The gap is the difference of two RTC1 readings, the SWI5 handler's `low_priority_pended_at` and
    `service`'s own. It leaves out the SWI5 handler's entry latency,
    which is interrupt-level delay (MPSL's priority-0 handlers, the priority-2 lines, PRIMASK
    sections) that slicing does not change. The PRIMASK report (Critical sections) bounds only the
    glue's instrumented sections, not that latency.

    A check that cannot fail proves nothing, so each run ends with one control repetition, in which
    the wrapper's `step_fn` runs the provider's units back to back until the job ends: the one-shot
    behavior. The control's steps exceed the sliced step budget by design. Its window opens
    at LE Connection Complete and closes at the app's own `disconnect` or at Disconnection
    Complete if the link drops first. To pass, the window must count a pend, its longest gap
    must read at least 100 ms + 32 µs, and the key-pair job must complete inside the window.
    The control must also complete pairing and the hold with matching ATT traffic in both
    phases, then end the link with its own `disconnect`. The control's pairing gap measurement
    excludes the deliberate whole-job steps because the foreground cannot receive during them.
    The pre-SMP 0x3E void rule applies to both sliced and control repetitions. Any other
    control link loss fails the run, including a supervision timeout during the first
    whole key-pair step.

### Interrupts

- **Priorities.** The nRF52840 has 3 priority bits (`nvicPrioBits` in the nRF52840 SVD, which regz
  carries into `interrupt_priority_bits`; the glue asserts the value at compile time). RADIO, RTC0
  and TIMER0 run at 0 (`MPSL_HIGH_IRQ_PRIORITY`, `mpsl.h`), unshared: "Interrupting or delaying these
  handlers leads to undefined behavior" (`mpsl.rst`). `Ble.init` sets every other line to 2. Zephyr
  likewise offsets every application IRQ below its reserved levels
  (`include/zephyr/arch/arm/cortex_m/exception.h`, `_IRQ_PRIO_OFFSET`). POWER_CLOCK and SWI5 go to 6:
  `mpsl.rst` requires both below 0, and neither does real-time work. ECB is in `mpsl.rst`'s list of
  instances MPSL enables interrupts for, at priority 0. MPSL exports no ECB handler (`mpsl.h`), and
  neither NCS (`mpsl_init.c` connects TIMER, RTC and RADIO) nor nrf-mpsl connects one, so the glue
  sets ECB to priority 0 as the list says and binds its vector to the glue's reset path (Vectors).
  An app that sets any line to 0 later breaks the contract; the doc comment on `hal.ble` says so.
- **Vectors.** Only when `hal.ble` is set, `default_interrupts` gains:
  - RADIO, RTC0 and TIMER0 → `MPSL_IRQ_*_Handler`;
  - POWER_CLOCK → `MPSL_IRQ_CLOCK_Handler` (MPSL ignores events it does not own, `mpsl.rst`).
    Ignoring an event does not clear it, so a POWER event whose interrupt is enabled re-enters
    the handler for as long as the line is enabled and starves the foreground. Nothing in a BLE
    image wants a POWER event interrupt (`usbd` polls `USBREGSTATUS`), so `Ble.init` clears
    every POWER interrupt enable (`POWER.INTENCLR`; nRF52840 PS v1.11, POWER registers) before
    `mpsl_init` enables the line. POWER and CLOCK share that register block, so the write sets
    only the POWER event bits and leaves the CLOCK enables, which MPSL owns. Measured on hardware: the XIAO nRF52840 Sense's UF2 bootloader
    leaves USBDETECTED, USBREMOVED and USBPWRRDY enabled, and without the clear the foreground
    stopped at the first USB power event;
  - SWI5_EGU5 → the signal handler;
  - RNG → the entropy handler (`entropy.zig`, priority 2, Entropy pool), which reaches the pool
    through `owner` like the SWI5 handler;
  - ECB → the glue's reset path (Failures reset). No owner of an ECB event is documented, so one is
    unexpected. The HAL's default vector (`core/src/interrupt.zig:unhandled`) panics and hangs,
    which would leave MPSL's timing undefined (Failures reset). The host drives ECB through
    `mpsl_ecb_block_encrypt_extended` (AES through the provider), and whether that call leaves an
    ECB interrupt pending is unpublished (`mpsl_ecb.h` says only that it returns once the
    ciphertext has been generated). The bench diagnostic that timed hardware AES with MPSL running
    (a `selftest_ble` build with an added ECB timing line) ran its blocks with this vector bound
    and no reset, which is evidence that it does not on that build; beyond that it is unverified,
    and the pairing gate, which runs the same call, shows a reset as a failed run.

  `hal.time`'s RTC0 entry moves to RTC1. Every line the glue or `hal.time` enables in a BLE image
  (RTC1, RNG), every line `mpsl_init` enables (Init order step 4) and RADIO, whose enabling is
  unpublished, has an entry here, so none
  reaches the default vector.
- **Entropy pool.** The RNG interrupt and the foreground share the pool, so it is a small state
  machine of its own (Ownership, Events × phases):
  - **Ring.** `entropy.zig` keeps `bytes: [pool_size]u8` and two free-running `u32` counters in
    `Ble`: `head`, written only by the RNG handler, and `tail`, written only by the foreground. The
    fill level is `head -% tail`; no field has two writers.
  - **Handler.** It checks `owner` (null resets, One handle) and never reads `phase`, so it acts
    the same from Init order step 7 onward. It returns at once, storing nothing, if
    `EVENTS_VALRDY` reads 0: an entry with the event clear is a re-entry after a clear the bus had
    not completed when the handler returned. Zephyr reads `VALUE` only with the event set
    (`entropy_nrf5.c:random_byte_get`, called from its `isr`), and nrfx reads an event register
    back after clearing it on devices that "could defer the actual register modification"
    (`templates/nrfx_glue.h:NRFX_EVENT_READBACK_ENABLED`, `hal/nrf_common.h:nrf_event_readback`).
    Otherwise it reads `VALUE`, writes 0 to `EVENTS_VALRDY` and reads the event back, as the
    802.15.4 driver does (`hal/radio/ieee802154.zig:csma_seed`), so the clear lands before the
    handler returns and the next byte latches a new event; a stale duplicate of the last byte never
    reaches key or nonce material. It then loads `tail` (acquire); with room it stores the byte at
    `head % pool_size` and stores `head + 1` (release); at full it drops the byte and triggers
    `TASKS_STOP`.
  - **Take.** One foreground function serves `rand_poll` and the provider's `random_fn`: it loads
    `head` (acquire), copies what is there up to the request, stores the new `tail` (release),
    executes a compiler and hardware barrier (`asm volatile ("dmb" ::: "memory")`), and then
    triggers `TASKS_START`, whether or not the RNG is stopped. The release store orders only the
    accesses before it; without the barrier the compiler or the bus could make the later volatile
    `TASKS_START` store take effect before the `tail` store. The key-pair job's draw is the same
    take with one difference: it copies only when the fill level covers the whole draw (32 bytes),
    and otherwise copies nothing and leaves `tail` as it was. It still ends with the barrier and
    `TASKS_START`, so every take ends the same way.
  - **Stop against restart.** The handler runs above the foreground and the foreground never
    pre-empts it. If it runs before the take's `tail` store, it may stop the RNG, and the take's
    `TASKS_START`, which the barrier keeps after the store, restarts it. If it runs after the store,
    it sees the room. So the start after every take covers every interleaving, and no running flag
    is needed. Zephyr likewise starts the RNG after a take without checking whether it runs
    (`entropy_nrf5.c:rng_pool_get`); that a start on a running RNG is harmless is otherwise
    unverified here, as the product specification is not among the reviewed sources.
  - **Late event.** The RNG has no STOP-complete event (`hal/radio/ieee802154.zig`, citing PS
    v1.11 §6.21), so a VALRDY can latch after `TASKS_STOP`. The handler treats it as any other
    byte: stored if there is room, otherwise dropped with another stop.
  - **Wait.** The take repeats until the request is filled, each pass a whole take (load `head`,
    copy, store `tail`, barrier, `TASKS_START`), so a start lost to any interleaving is issued again
    on the next pass. The loop runs against a `hal.time` deadline: 16 × (128 µs + 120 µs per byte
    still missing at the start of the wait), the same 16× margin over the typical figures that
    `hal/radio/ieee802154.zig` allows for an RNG restart (timing table). A `hal.time` deadline
    can expire up to one reading quantum, 32 µs, early (Timing budget); the shortest deadline, for
    one missing byte, is about 4 ms, so the margin absorbs it. Neither waiter calls
    `service`: `rand_poll` already runs in the foreground (from `service` or an SDC call, Execution
    context), and `random_fn`'s wait is part of the host call that draws. So takes never nest, and
    the ring has one consumer at a time. Past the deadline `rand_poll` resets (it has no error return
    and "must block until length bytes" are written, `sdc_soc.h`), and `random_fn` returns
    `CryptoFailed`. The key-pair job does not wait: a step whose draw finds too few bytes returns
    with no progress, and the next step tries again. Its deadline, by the same formula for 32
    bytes, runs from the job's first step; a step past it ends the job with `CryptoFailed`.
  - **Size.** `pool_size` is a power of two no smaller than both the largest `rand_poll` request the
    self-test logs and the provider's largest back-to-back draw. In `negotiate` the provider draws 4
    bytes per passkey sample, back to back: usually one sample, up to 16 after rejections
    (`smp.zig`), so 4 to 64 bytes. The key-pair job's draw is separate: its first step, in a later
    poll pass with at least one `service` and `receive` between, takes 32 bytes for one candidate,
    and a second candidate, only after a rejected one (as `selftest_p256` draws them), is taken by a
    later step. It also draws 16 bytes per nonce: one nonce per pairing for Just
    Works and Numeric Comparison, and one per round for Passkey Entry's 20 rounds (Core v6.2 Vol 3
    Part H §2.3.5.6.3), each round separated by a Confirm and Random exchange on air. The self-test
    logs every `rand_poll` request size and every provider draw with the fill level it found, and
    the size is fixed from that log. The log counts only if it covers the self-test and every gate
    run and holds at least one `rand_poll` request; a log with none leaves the size open rather than
    sizing the pool from nothing.
- **Critical sections.** MicroZig's critical section sets PRIMASK, which also masks MPSL. Zephyr's
  default (`ZERO_LATENCY_IRQS` off) masks MPSL in `irq_lock` too, so NCS relies on short sections.
  nrf-mpsl leaves RADIO, RTC0 and TIMER0 unmasked instead (`critical_section_impl.rs`) and warns that
  `cpsid` can disrupt timing. Neither Nordic document publishes a bound. This design keeps PRIMASK
  and refuses the one known long section (`hal.nvmc`, which spans a page erase). The self-test
  reports the longest masked interval, measured with the DWT cycle counter, at the instrumented
  sites: the BLE glue's own critical sections in `Ble.init` and `Ble.service`, and the USBD EP0
  actions' (`usbd_ep0`, `docs/design/usb-device.md`, "Nordic EP0 action racing a new SETUP"). Sections elsewhere
  in the HAL or the application are not instrumented, so the report does not bound them. It
  reports each instrumented call site with the
  number of sections it entered and its longest; an instrumented site with none is reported as
  unmeasured, not as short, so a path the runs never reached cannot pass for a short one. The cycle
  counter is enabled at the start of `init`, before the first instrumented section, so no sample
  is timed against a counter that was not yet running. Only sections entered through the timed
  `critical_sections(site)` wrapper are recorded.
  The timing hook is a comptime option in `core/src/interrupt.zig`: off by default, so other
  images compile as before; only the self-test sets it. With it on, `enter_critical_section`
  records its caller's return address and the cycle count, and `leave` reports the site and the
  elapsed cycles to the hook.
  MPSL and the SDC mask interrupts inside their own code, which the hook cannot see and which
  their license forbids disassembling; the report names that class as not instrumented, so a run
  never claims to cover it. Those sections are Nordic's to bound, as in NCS. A BASEPRI section
  that spares priority 0 is the fallback if a measurement fails.
- **Failures reset.** The MPSL assert and SDC fault handlers return at once. Both libraries disable
  interrupts before calling them and reset the chip on return (`mpsl.h`, `sdc.h`). The glue's own
  reset path does the same for a refused resource (below), an unexpected ECB interrupt, an entropy
  deadline inside `rand_poll`, an `mpsl_init` that reports MPSL already initialized, a non-zero
  latency return (Init failure) and a handler or callback that finds `owner` null: it sets PRIMASK,
  so no handler runs in the window before the reset takes effect, then calls `NVIC_SystemReset`.
  The default `@panic` ends in `hang()` (`core/src/microzig.zig`), and a hung image keeps MPSL's
  radio timing undefined.

### Resource ownership

MPSL and the SDC own the resources below on the nRF52 (`mpsl.rst`, `softdevice_controller.rst`, and
`sdc_soc.h` `SDC_PPI_CHANNELS_USED_MASK`). The table says what the HAL does about each in a BLE
image, using two mechanisms:

- **Compile error:** a branch on `options.hal.ble` inside the function body, so it fires only if the
  app references the function.
- **Removed:** `hal.timer.Timer` and `hal.rtc.Rtc` are exhaustive enums; in a BLE image they are
  declared without `.timer0` and `.rtc1`, so naming them is a compile error. Without BLE the enums
  are unchanged.
- **Refused:** `ppi.Channel` is a non-exhaustive `enum(u5)` and group masks are `u32`, so channels
  17–31 can only be rejected at run time; the check resets as above.

This is the Zig form of nrf-mpsl's `Peripherals` ownership struct.

| Resource | Owner | BLE-image HAL behavior |
| --- | --- | --- |
| RTC0 | MPSL | `hal.time` moves to RTC1 and stops configuring LFCLK. |
| RTC1 | `hal.time` | `hal.rtc.Rtc` has no `.rtc1`. |
| TIMER0 | MPSL | `hal.timer.Timer` has no `.timer0`. |
| RADIO | MPSL, or a timeslot owner | MPSL owns the vector. With both options set, it forwards RADIO events to the IEEE 802.15.4 driver during its timeslot. |
| CLOCK, POWER_CLOCK | MPSL | `clocks.hfxo.*` and `clocks.lfclk.*` are compile errors. `usbd` requests the crystal with `hal.ble.hfclk_request()`, which calls `mpsl_clock_hfclk_src_request` (the non-deprecated form, `mpsl_clock.h`), and waits by polling `mpsl_clock_hfclk_src_is_running` with `service` in the loop, as nrf-mpsl does (`hfclk.rs`), for at most 14 ms (ten times the 1400 µs worst-case ramp, `mpsl_clock.h`); a negative return from the request or the deadline is `error.HfclkUnavailable` to `usbd`. The coexistence driver holds its own counted request while enabled. The deadline is checked between `service` calls and a call in flight finishes, so the wait is bounded by 14 ms plus one `service` call (which can include a `rand_poll` wait). [usb-device.md](usb-device.md) gains this rule in the same PR; without BLE its "start HFXO before polling" rule is unchanged. |
| TEMP | MPSL | `hal.temp` is a compile error. `hal.ble.temperature()` calls `mpsl_temperature_get`, which takes about 50 µs (`mpsl_temp.h`). The coexistence driver samples through this function from foreground service. |
| ECB | MPSL | The host's AES blocks run on it through `mpsl_ecb_block_encrypt_extended`, the access `mpsl.rst` lists for ECB (`mpsl_ecb.h`). `sdc_soc.h` restricts NRF_ECB to "the provided APIs" while the SDC is enabled but provides none in this release; that `mpsl_ecb.h` is the permitted one is an inference (AES through the provider). The vector resets; whether the MPSL call leaves an ECB interrupt pending is unpublished, and only the bench runs with MPSL running speak to it (Vectors). |
| CCM, AAR | SDC | Not exposed by the HAL; stays that way. |
| NVMC | SDC | `hal.nvmc` write and erase are compile errors (nrf-mpsl routes flash through timeslots, `flash.rs`). |
| PPI 17–31 | SDC (19, 30 and 31 also MPSL) | `ppi.Channel` operations refuse 17–31. `ppi.Group.set_channels` refuses masks with bits 17–31. A coexistence image also reserves 14–16 for the IEEE 802.15.4 driver. |
| SWI5/EGU5 | MPSL low-priority signal | Not exposed by the HAL; the vector is taken. |
| RNG | `entropy.zig` | `hal.rng` is a compile error. The RNG interrupt (priority 2) fills a pool with bias-corrected bytes and stops the RNG at full; `rand_poll` and the SMP provider take from it, restart it, and wait up to a deadline for bytes the pool lacks (Entropy pool). Zephyr's nRF entropy driver works the same way (`drivers/entropy/entropy_nrf5.c`, ISR-filled pools). |

### Controller and HCI

- **Enable order** (`Ble.enable`), from the per-call notes in `sdc.h` and NCS
  `hci_driver.c:hci_driver_init` and `hci_driver_open`:
  1. `sdc_init(fault_handler)`.
  2. `sdc_support_helper(sdc_support_adv)`, `(sdc_support_peripheral)` and `(sdc_support_central)`,
     each checked. Every `sdc_support_*` must precede `sdc_cfg_set`. Central includes the scanner,
     and `sdc_support_scan` "shall not be called together with" `sdc_support_central` (`sdc.h`).
     NCS calls `sdc_support_scan` only without central. All three are legacy: the host sends only
     legacy advertising and scan commands.
  3. `sdc_cfg_set` for the counts and buffer sizes.
  4. `sdc_cfg_set(SDC_CFG_TYPE_NONE)` for the exact pool size.
  5. `sdc_rand_source_register`.
  6. `sdc_enable(host_callback, pool)`.

  Any error leaves the handle `failed`, with MPSL still running. The headers do not say that the
  sequence may be repeated after a partial run, so `failed` is terminal until reset. The causes are
  configuration errors, which the host tests and the example catch, not field conditions.
- **Memory is static and checked twice.** `memory.zig` computes the bound at comptime from the
  header's own `SDC_MEM_*` macros. Zig's translation of the headers provides them; a host test pins
  a translated copy so the formula is visible in review. It covers every term the configuration
  enables: one central and one peripheral link with their shared terms, one advertising set, the
  scan buffers, the initiator and the filter accept list (`SDC_MEM_FAL`). The header calls these
  "an upper limit" that "may change between minor releases" (`sdc.h`), so the step 4 return above the
  pool is `error.PoolTooSmall`. NCS checks the same way (`hci_driver.c:configure_memory_usage`). The
  pool is a field of `Ble`, 8-byte aligned (`sdc_enable`).
- **The SDC never sees a raw command packet.** This SDC exports one function per command and no
  packet entry point, so `hci_command.zig` handles each packet:
  1. Check the header length against the packet (Core v6.2 Vol 4 Part E §5.4.1).
  2. Check the parameter length against the opcode's fixed size. A mismatch returns status 0x12,
     Invalid HCI Command Parameters (Vol 1 Part F §2.18), without calling the SDC.
  3. Call the function and build the reply:
     - Command Complete (§7.7.14) with `Num_HCI_Command_Packets = 1`.
     - Command Status (§7.7.15) for commands completed by a later event. Of those the host sends,
       these are Disconnect, LE Create Connection and LE Enable Encryption,
       all in NCS `hci_internal.c:command_generates_command_complete_event`.
     - Command Status 0x01 for an unknown opcode, including Read Buffer Size (0x1005, not exported).
       The host uses 0x1005 only when LE Read Buffer Size reports zero buffers, and the example
       checks that it reports more. The host sends no data-length or PHY commands, so the glue
       calls no `sdc_support_dle_*` or `sdc_support_le_2m_phy`.

  One comptime table lists the host's opcodes, so a new host command fails a host test until it is
  added.
- **Connection parameters.** `connect_address(peer, timeout_ms, parameters)` and
  `connect_named(name, timeout_ms, parameters)` take a `ConnectionParameters` (interval minimum and
  maximum in 1.25 ms units, latency in events, supervision timeout in 10 ms units) and put it in LE
  Create Connection. The gate needs the shortest interval and supervision timeout; the ESP
  examples keep today's set. `ConnectionParameters.default` is that set (30–50 ms
  interval, latency 0, 2.56 s supervision, from IDF NimBLE's defaults). The host refuses, with
  `InvalidParameters` and without sending, a set outside the ranges of §7.8.12 (interval 7.5 ms
  to 4 s, latency 0 to 499, timeout 100 ms to 32 s, minimum not above maximum) or whose timeout is
  not larger than (1 + latency) × interval maximum × 2 (Vol 6 Part B §4.5.2). A peripheral does not choose its
  parameters; the host already takes the supervision timeout from LE Connection Complete and LE
  Connection Update Complete.
- **Reply slot and ordering.** `send_command` dispatches synchronously and stores the encoded reply
  in the handle's one reply slot. `receive` returns the slot before calling `sdc_hci_get`, as NCS
  does (`hci_internal.c:hci_internal_msg_get`). So **a command's reply comes ahead of events the
  controller queued before it; all other packets keep controller order**. That makes a class: *a
  command whose failure status is explained by an event already queued*. On ESP the explaining
  event can arrive first; on the nRF the status always does. Members, from the host's commands:
  Disconnect (0x02 after the peer disconnected), Create Connection Cancel (0x0C after the
  connection completed), LE Enable Encryption and LTK Request (Negative) Reply
  (after the link dropped), and Set Advertising Enable (after a connection made advertising stop).
  The rule, in `host.zig:command`: on a non-zero status, the host first drains every packet the
  transport has ready (receive with a zero timeout until `Timeout`), dispatching each as usual (a
  malformed or unexpected packet is skipped, an ignored one changes nothing, and the drain goes on; a fatal or local error ends it
  as itself: Host operation ownership, Packet classes), and only then returns `CommandFailed` to
  the caller, which re-reads connection state. The drain has no time cap: a controller that
  keeps producing packets (advertising reports while scanning) holds it open, which is the
  accepted limit in the Timing budget (Deadlines are judged after a receive); the explaining event
  was queued before the reply, so it is among the first packets drained. With the drain:
  - `disconnect` returns success when the drained events show the link is down (the caller's goal);
  - the connect cancel then sees the queued LE Connection Complete and reports the connection;
  - LE Enable Encryption, the LTK replies and advertising enable see the
    disconnection or the new connection before deciding. The first two are security commands,
    whose drain runs where their outcome is reported (Host operation ownership).

  Each member gets a host test in both arrival orders.

  The single command credit means the slot is free whenever the host may send; a send while it is
  full returns `Busy`.
- **No intermediate buffer.** `receive` pulls one packet from `sdc_hci_get` per call, so packets the
  host has not asked for stay in the controller and the glue drops nothing. NCS has a buffer pool in
  between and drops advertising reports when it is empty (`hci_driver.c:event_packet_process`).
  ACL out goes through `sdc_hci_data_put`, which returns only 0 or `-NRF_EINVAL` (`sdc_hci.h`);
  `-NRF_EINVAL` maps to `InvalidPacket`. `sdc_hci_get` returns `-NRF_EAGAIN` (nothing ready, the
  normal idle result) or `-NRF_EINVAL` (`sdc_hci.h`), which maps to `TransportFailed`. Flow control
  is the host's existing credit accounting (LE Read Buffer Size, Number Of Completed Packets).
- **Identity.** The nRF52840 has no public address. `Read BD_ADDR` returns zeros
  (`sdc_hci_cmd_info_params.h`), and FICR `DEVICEADDR` with `DEVICEADDRTYPE = Random` is meant as a
  static random address (nRF52840 PS v1.11, FICR; unverified here, as the product specification is
  not among the reviewed sources). The host gains an identity setting:
  - **Public** is the ESP default and is unchanged.
  - **Random static** makes `initialize` send LE Set Random Address (0x2005) after Reset. It then
    uses own-address type 1 in Set Advertising Parameters, Set Scan Parameters and Create
    Connection, and type 1 with that address as the local `a1`/`a2` SMP input (Core v6.2 Vol 3
    Part H §2.2).

  The nRF port supplies the FICR address with the two top bits forced to `11` (Core v6.2 Vol 6
  Part B §1.3.2.1). The SDC's vendor command Zephyr Read Static Addresses returns "the static
  addresses programmed by the vendor at manufacturing time" (`sdc_hci_vs.h`); whether that is the
  FICR address is unverified, as the header does not say. Reading FICR directly keeps the host free
  of vendor commands.

### Host operation ownership

The host in `drivers/src/ble/` starts work in one call that ends in a later one: an SMP PDU waits
for an ACL credit, an HCI command waits for a command credit and then for its Command Status or
Command Complete, a connection request waits for LE Connection Complete. Several calls run passes
over the same packets (`poll`, `secure`'s wait, every entry point's own wait, the drain before
`CommandFailed`), so each operation needs one owner across passes. The rule is the one
[ieee802154.md](ieee802154.md) states as "One terminal per operation": **an operation the host has
accepted has exactly one owner in each phase, and exactly one terminal ends it**. The terminals
are: its completion; the end of its SMP procedure (SMP PDUs only); the end of its link; a
deadline; the security guard at a protected frame's first fragment; a security command found
unsendable when it is built; and a controller reset, the Command Complete of a Reset the host
sent (Link end and reset). An entry point that returns before an operation it owns has ended
hands that operation to the host, which ends it at one of these terminals (Early exit). Each
operation's own terminals are in its row of the Design tables (Phases, Host operations). No
other call, wait or cleanup removes an operation, completes it, or receives its result. The Design tables give the fields (Ownership),
the events (Events × phases, Host) and the calls (Entry points × phases, Host).

- **Session and link.** A Session lives exactly as long as its link. It is created when a
  validated LE Connection Complete installs the link, if `configure_security` has run and the
  peer address type is 0 or 1 (Correlation), and it is discarded at the link's end and at a
  controller reset (Link end and reset). An SMP procedure ends by failure (`abort`, a received Pairing Failed, a
  failed encryption) or by SMP timeout; either leaves the Session in `failed` or `timed_out`, and
  neither ends the Session or anything else bound to the link.
- **Operations.**
  - *SMP PDU*: every PDU the Session queues: the initial Pairing Request or Security Request, the
    PDUs of the exchange, key distribution, and Pairing Failed. It waits in `Session.queue`, the
    only SMP outbox.
  - *L2CAP frame*: every other frame the host sends on a link. It waits in `Host.tx`. An *owed
    response* is a frame that answers a PDU the peer sent: an ATT response or Error Response, a
    Handle Value Confirmation, an L2CAP signaling response, and the Pairing Not Supported reply
    sent when no Session exists. The other frames are notifications, Write Commands
    (`write(…, true)`) and ATT requests.
  - *SDU in progress*: the one frame, from either outbox, whose first fragment the transport has
    accepted and whose last it has not (`tx_current`, with its offset).
  - *Security command*: at a central, LE Enable Encryption, for a bonded central's
    `start_security`, for its own pairing once the DHKey check passes, and for a peer Security
    Request answered from a bond; at a peripheral, LTK Request Reply or Negative Reply, also with
    no Session. It is queued (`security_command`) with the link's `connection_epoch`, built and
    submitted later; its result goes to the security outcome (`security_outcome`), never to
    another call.
  - *Untracked-link Disconnect*: a Disconnect with reason 0x13, Remote User Terminated Connection
    (the reason `disconnect` sends), for a well-formed link the host does not track (Correlation).
    It waits in `untracked`, owned by the host itself.
  - *Foreground command*: every other HCI command, sent by an entry point that waits for its reply.
  - *Command slot*: the one command in flight, with its owner (foreground, security or host),
    opcode and reply deadline, and for a security owner the epoch of its link and whether an
    encryption event for that link has been dispatched since its submission; and the `lost`
    opcodes, commands whose reply deadline passed. The host owns an untracked-link Disconnect,
    its own Create Connection Cancel (Initiation), its own Set Scan Enable off (Scan of
    `connect_named`), and any command whose foreground owner returned before its reply (Early
    exit).
  - *Initiation*: LE Create Connection, from its submission to its completion, its cancel, or the
    Disconnect of a completion that came too late (`initiation`). `connect_*` owns it while it
    waits; the host owns it once `connect_*` has returned.
  - *Scan of `connect_named`*: the scanning `connect_named` turns on to find its peer, from its
    Set Scan Enable on to the reply of a Set Scan Enable off (`scan`). `connect_named` owns it
    while it waits; the host owns it once `connect_named` has returned with scanning possibly on.
  - *Advertising change*: Set Advertising Enable on or off, from submission to its reply and, on a
    non-zero status, the drain.
  - *Bond save*: the bond the Session has completed (`Session.save_bond`), from the end of key
    distribution to its save by an outer or procedure pass (Bond save, below).
- **One outbox per owner; a frame leaves it only on acceptance or a terminal.** The Session owns
  its PDUs until the transport accepts them. A PDU leaves `Session.queue` when `send_acl` accepts
  its first fragment, and leaves the host when the last is accepted. Before that only a terminal
  drops it: the end of its SMP procedure (SMP timeout drops the whole queue; `abort` and a failed
  encryption drop all but the Pairing Failed they queue; a received Pairing Failed drops the
  whole queue, `smp.zig`), the link's end, or the security guard. `Host.tx` follows the same rule
  for other frames; their terminals are the link's end, the security guard, and the early exit of
  the call that queued the frame (`notify`, `write(…, true)` and an ATT exchange: Waits and Early
  exit, below). After the controller accepts a frame's first fragment, the host submits every
  continuation before starting another frame on the link, even across bearer timeouts or send
  retries. Only the link ending discards an unfinished frame. Core v6.2 Vol 3 Part A §7.2.1
  requires contiguous fragments on the link. Vol 4 Part E §5.4.2 defines the start and
  continuation flags for these non-flushable PDUs. With no PDU in progress the flush takes the head of `Session.queue` first, then the head
  of `Host.tx`: the channels are independent, and the Session queues a bounded number of PDUs per
  peer step, so ATT cannot starve. Each queue is FIFO, so Identity Address Information (opcode 9)
  is never submitted before the Identity Information (opcode 8) queued ahead of it, and a Pairing
  Request or Security Request queued behind a Pairing Failed waits its turn and is not lost.
- **A `Host.tx` slot is kept for an owed response.** A frame that is not an owed response is
  queued only while at least two slots are free; an owed response takes any free slot. So
  notifications and Write Commands never leave the host unable to answer the peer's next request.
  With no slot free at all, an owed response is the local error `NoBuffer`, as today
  (`host.zig:send_frame`). A notification, Write Command or ATT request that finds no unreserved
  slot: `notify` and `write(…, true)` wait for one (Waits, below), an ATT request returns
  `NoBuffer` unsent, and `tick` skips its notification and leaves `last_notify_ms` as it was, so
  its next call tries again.
- **The security guard.** A protected frame (an ATT PDU that discloses an attribute whose
  permission needs encryption or authentication, or an SMP key-distribution PDU, which the host
  sends only on an encrypted link) is checked against the link's security when its first fragment
  is about to go out, and nowhere else. If the link no longer meets the permission, an owed ATT
  response is rewritten in place into the Error Response its request earns, so the request is
  still answered and the frame keeps its place; any other protected frame is dropped. That is the
  base host's withholding (`host.zig:send_frame`, at the first fragment, counted in
  `withheld_protected`), kept as a terminal. A protected frame fits one fragment (`send_frame`
  refuses a longer one), so none of it has gone out when the guard runs.
- **The flush never waits.** It sends while it holds an ACL credit and stops at none, leaving the
  frame where it was. `send_acl` returning `Busy` or `Timeout` is transient: the credit is restored
  and the frame keeps its place and offset for a later flush. Any other `send_acl` error is a
  transport failure; it propagates, and the frame stays. A flush runs at the start of every pass
  and after every dispatched packet, so credit returned by Number Of Completed Packets is used by
  the pass that receives it.
- **Waits.** No call waits for an ACL credit on its own. `notify` and `write(…, true)` (Write
  Without Response) wait in procedure passes, first for an unreserved `Host.tx` slot and then for
  their own frame's first fragment to be accepted, `procedure_timeout_ms` from the call in all;
  that is the back-pressure the base host gave by waiting for a credit (`host.zig:send_frame`).
  Past the deadline a frame still in `Host.tx` is removed (the deadline is its terminal) and the
  call returns `Timeout`; a frame whose first fragment was accepted is in progress and completes.
  `notify` returns `false` if the link, the subscription or the permission ends first. Every other
  return before acceptance removes the frame the same way (Early exit).
- **Passes.** There are three kinds.
  - *Outer pass*: a call of `Host.poll` by the app, or one pass of `secure`'s wait, in this order:
    `Session.tick`, one job unit when the Session still has a job (P-256 is sliced),
    `service_security`, the flush, one `receive` and its dispatch, the flush again, the deadline
    step (Deadlines, below), the bond save (Bond save, below), and then the report: a pending
    controller reset (Link end and reset), or else an owed security outcome that is not
    unresolved, after its drain when it is a `CommandFailed` not yet drained (Outcome, below).
    The tick comes first so that an expired procedure is recorded, and its job cancelled, before
    a unit runs. A step that fails with a fatal or local error ends the pass there, and the pass
    returns that error: the report is not made, and a controller reset or security outcome owed
    stays owed for the next outer pass. So an error is never hidden behind a report, and a report
    is never lost to an error; fatal and local errors reach the caller as themselves, never as
    another result.
  - *Procedure pass*: a pass inside the wait of an entry point for anything but a command:
    `notify` and `write(…, true)` waiting for their frame, an ATT exchange (`read`, `write`,
    `discover`, `subscribe`) waiting for its response, `connect_named` waiting for the
    advertisement, `connect_*` waiting for LE Connection Complete, `disconnect` waiting for
    Disconnection Complete. It runs the steps of an outer pass, the bond save included, except
    the report, which it leaves owed for an outer pass, with no drain for the report; a fatal or
    local error ends it as it ends an outer pass, except a store error from its bond save, which
    is owed as a final security outcome and ends neither the pass nor the wait (Bond save). So a
    peripheral that loops on `notify`, and a
    central in an ATT exchange, still step the job, save a completed bond and answer LE LTK
    Request, as the base host's waits did
    (`host.zig:poll_once` runs the job unit and `service_security` in those waits). An unanswered LTK Request would stall the
    peer's encryption procedure until "the procedure response timeout timer reaches 40 seconds"
    and "the ACL connection is considered lost" (Core v6.2 Vol 6 Part B §5.2).
  - *Command pass*: a pass inside a command's own credit, slot or reply wait (`Host.command`,
    which every foreground command uses, `initialize` included): `Session.tick`, the flush, one
    `receive` and its dispatch, the flush again, the deadline step. It runs no job unit, submits
    no command and saves no bond (the only pass that never saves), so no job unit runs and no
    other command is submitted between a command's build and its reply.
    Dispatch still delivers SMP PDUs to `Session.receive`, which
    may queue PDUs and a security command, and the flush still calls `Session.sent`. It stalls
    the job and the security command for at most that command's waits (Timing budget, Job stall
    in a command wait). The drain before `CommandFailed` only receives with a zero timeout and
    dispatches until a `receive` returns `Timeout`, runs no unit, and leaves the flush to its
    caller.
  - *Receive timeout.* `Host.poll` receives with the app's timeout. A pass of `secure`'s wait and
    a procedure pass receive with the time left to the earliest deadline their wait watches, at
    most `procedure_timeout_ms`; a command pass with the time left to its command's deadline, at
    most the same. An outer or procedure pass receives with a zero timeout while the Session still
    has a job, and with at most the IO poll interval while an IO answer is outstanding, as the
    base host's passes did (`host.zig:poll_once`, which receives with 0 while a job remains, in
    `poll` and in the waits that call it). Once a deadline the wait watches has passed, every
    receive of that wait is zero. The drain always receives with zero.

  `service_security` is one non-blocking step. When the slot is free and a command credit is in
  hand, it submits at most one command, in this order: the queued security command if it may go
  now (Submission, below), or it ends that command unsent (Built at submission); otherwise the
  host's own work, first a Create Connection Cancel the host owes (Initiation after an early
  exit), then a Set Scan Enable off the host owes (Scan of `connect_named`), then the head of
  `untracked`. Host work never waits on security state: a queued LE Enable Encryption held back
  by an owed outcome leaves the slot to it. Then it returns. `start_security` runs
  `Session.tick`, `service_security` and the flush once, without receiving; its only report is
  an outcome that is already final (Outcome, below). Neither judges a deadline.
- **Deadlines are judged after a receive.** Every deadline in this section except the SMP timer
  is judged only by a pass's deadline step, after that pass's `receive` and dispatch: a command's
  reply deadline, whoever owns the slot (the host's Create Connection Cancel, a host-owned LE
  Create Connection and a host-owned Set Scan Enable off included); the bound on the completion
  after a Cancel's status 0; and the deadline of each entry point's own wait, `secure`'s 30 s
  included. The step finds a deadline passed only when that pass's `receive` began at or after
  the deadline and returned `Timeout`. A reply or event that is ready when its deadline passes is
  therefore always dispatched before the deadline is judged, so a ready reply always wins: a
  security command's reply left ready behind several packets the host ignores, read over passes
  spaced more than `procedure_timeout_ms` apart, is read at those passes, not lost. The accepted
  limit: a transport that never goes idle (advertising reports while scanning, say) delays the
  judgment of every deadline until it does, since no `receive` returns `Timeout` before then; the
  hardware runs (Evidence) cover it. `start_security` and `service_security` run no `receive`
  and judge nothing.
  The SMP timer is the exception: §3.4 counts from the last SMP
  command queued, and reception resets it only for three PDUs, so `Session.tick` judges it at the
  start of every pass and immediately before an SMP PDU's first fragment. During a fragmented
  SMP send it records expiry and applies it when the last fragment succeeds. The transport
  reports success without a handoff timestamp. As an accepted limit, a successful final-fragment
  call can cross the deadline and still renew the timer if expiry was not observed earlier
  (The SMP timer is bound to submission).
- **The command slot.** A command is submitted only with a command credit in hand and the slot
  free, and its submission records owner, opcode and a reply deadline, `procedure_timeout_ms` from
  the submission, and for a security owner the link's epoch. Every Command Complete and Command
  Status of valid length sets the credit count from Num_HCI_Command_Packets first, whatever its
  opcode, including 0x0000, which only updates the count (Core v6.2 Vol 4 Part E §4.4). Then the
  opcode decides:
  - the slot's opcode, foreground owner: the reply is stored for the waiting entry point, which
    frees the slot as it reads it. On a non-zero status it then drains (Reply slot), with the slot
    already free, and returns `CommandFailed` or the member's own result;
  - the slot's opcode, security owner: the slot is freed at once and the result goes to the
    security outcome (below), or is discarded if the recorded epoch is not the current link's.
    Whatever pass dispatched it, a foreground wait included, never returns it. A non-zero Command
    Status means no completion event follows (§4.5);
  - the slot's opcode, host owner (an untracked-link Disconnect, the host's Create Connection
    Cancel, the host's Set Scan Enable off, or a command handed over at an early exit): the slot
    is freed and the reply dropped, whatever its status. The status still moves the operation the
    command serves: LE Create Connection's moves the initiation, the host's Cancel's makes it
    `orphaned` (Initiation after an early exit), and a Set Scan Enable off's ends the scan (Scan
    of `connect_named`). A non-zero status of an untracked-link Disconnect means the link was
    already gone;
  - an opcode in `lost`: the opcode leaves `lost` and the reply is dropped;
  - Reset (0x0C03) as the slot's opcode or in `lost`: besides the above, a controller reset (Link
    end and reset);
  - any other opcode, Reset's included when no Reset is in the slot or in `lost`: unexpected
    (Packet classes).
- **`lost`.** When a pass's deadline step finds the reply deadline passed (Deadlines are judged
  after a receive), the opcode moves to `lost` and the slot is free. A foreground owner gets
  `Timeout`; a security owner's LE Enable Encryption or LTK Request Reply may have run, and its
  outcome is an unresolved `SecurityTimeout`, while its LTK Request Negative Reply owes nothing
  and is discarded (Outcome, below); a host-owned command is dropped, and for LE Create
  Connection or the host's Cancel the initiation moves as Initiation after an early exit says,
  and for the host's Set Scan Enable off the scan waits as Scan of `connect_named` says. A command
  whose opcode is still in `lost` is never sent, since its reply could not be told from the lost
  one's: a foreground command waits in command passes, up to its own deadline, for the opcode to
  leave `lost` and then goes on, or returns `Busy`, unsent, past that deadline; a queued security
  command ends unsent with a final `SecurityTimeout` (an LTK Request Negative Reply ends silently,
  Outcome); an untracked-link Disconnect is dropped; and a host-owned Set Scan Enable off stays
  owed. While a Reset is in `lost`, no command at all is sent, host-owned work included: "The
  Host shall not send additional HCI commands before the HCI_Command_Complete event related to
  the HCI_Reset command has been received" (Core v6.2 Vol 4 Part E §7.3.2), and that Command
  Complete has not come. Every command then meets the lost Reset as it would its own opcode in
  `lost`: a foreground command waits and returns `Busy` at its deadline, a queued security command
  ends unsent as above, an untracked-link Disconnect is dropped, a host-owned Set Scan Enable off
  stays owed, and a host-owned Create Connection Cancel due makes the initiation `orphaned`. With
  only other opcodes in `lost`, a command with a different opcode goes out as soon as a credit
  allows. `lost` ends only on a late reply with that
  opcode or at a controller reset, never on a timer: no wait can hang on it, since a foreground
  command returns by its deadline, the security command ends at once, and a lost LE Create
  Connection is cancelled (Initiation).

  HCI_Reset follows the same rule for its own opcode: with a Reset in `lost`, `initialize` waits
  as any foreground command does and then returns `Busy`, because a stale Command Complete from
  the lost Reset would be taken as the new one's reply. That stale reply, once it comes in
  `initialize`'s wait, is itself a controller reset and empties `lost`; it means the controller
  has already reset, so `initialize` continues its own sequence as after its own Reset's reply,
  with nothing owed, and does not return `ControllerReset`. Other
  lost opcodes do not hold Reset back: their replies cannot be taken for
  Reset's. A Command Complete for Reset is a controller reset whenever a Reset is in the slot or
  in `lost`, whoever owns the slot: `initialize`'s own reply, the reply of a Reset handed to the
  host, and the late reply of a lost Reset, the slot `free` or not, each end every operation and
  empty `lost` (Link end and reset). With no Reset in the slot or in `lost` it is unexpected and
  skipped. That is the host's reading, not a statement of
  the spec: Core v6.2 Vol 4 Part E §7.3.2 says that on Reset "the current operational state will
  be lost" and that "The Host shall not send additional HCI commands before the
  HCI_Command_Complete event related to the HCI_Reset command has been received", and says
  nothing of replies to earlier commands. The reading rests on the transport's order: every
  packet but a command's own reply arrives in controller order (HCI_Transport, Event completeness
  and order), so a reply the controller produced before it ran Reset arrives before Reset's
  Command Complete and is dropped as lost, and the reset controller holds no earlier command to
  answer after it. That ESP's controller sends no reply to an earlier command after Reset's
  Command Complete is unverified. No command, Reset included, is sent without a credit. On the
  nRF the dispatcher answers inside `send_command` (Reply slot), so the reply is ready at the
  first `receive` after the submission and comes ahead of every other packet; since no deadline
  is judged before a `receive` (Deadlines are judged after a receive), that `receive` always
  returns the reply first, and a command is never lost there, however late the next pass runs.
  The rule exists for ESP's controller and any later transport.
- **Security commands are deferred.**
  - *Queueing.* A peripheral's LE LTK Request for the current link queues the reply as the
    security command, whether or not a Session exists: with none, the reply is built as a
    Negative Reply. The base host answers that way (`host.zig:event` keeps the request of an
    unconfigured host, and `run_command` builds the Negative Reply), and so do Zephyr and trouble when they hold no key
    for a known link (`hci_core.c:le_ltk_request`; trouble `connection_manager.rs`, the
    no-key and unknown-peer branches). At a central, LE Enable Encryption is queued in three
    places, each in the step that decides it, so no pass sees the decision without the command:
    - `start_security` on a bonded central;
    - the central's own pairing, when its check of the peer's DHKey Check passes: in that PDU's
      dispatch, in any pass (a command pass included). A DHKey Check cannot legitimately arrive
      during a job, since both jobs end before the nonce exchange that precedes it (Core v6.2
      Vol 3 Part H §2.3.5.6.5); one held during a job is out of sequence when replayed and fails
      the pairing without queueing the command. Base `smp.zig:verify_check` sets
      `start_encryption` there. Core v6.2 Vol 3 Part H §3.5.4 says "The initiating device shall
      encrypt the link using the generated key (STK in LE legacy pairing or LTK in LE Secure
      Connections) if the Confirm value calculated on the initiating device matches the Confirm
      value received from the responding device". In LE Secure Connections, which is all this
      host pairs with, the Confirm match is not the last check: in authentication stage 2 "The
      responding device then transmits its key confirmation value, which is checked by the
      initiating device (step 12). A failure indicates that the responding device has not
      confirmed the pairing and the protocol shall abort" (§2.3.5.6.5). So the central encrypts
      once both have passed, which is when the peer's DHKey Check passes. The pairing gate's first
      run depends on this entry;
    - a peer Security Request at a bonded central in `idle` whose bond meets the request (base
      `smp.zig:receive_pdu`, which then sets `start_encryption`). "When a Central receives a Security
      Request command it may encrypt the link, initiate the pairing procedure, or reject the
      request" (§2.4.6).

    LE Enable Encryption "shall only be used when the local device's role is Central" (Vol 4
    Part E §7.8.24). Each command records the link's `connection_epoch` when it is queued.
  - *At most one queued per link.* The controller raises LE LTK Request when the peer's Link
    Layer starts encryption, and the procedure goes on only once "the Peripheral's Host has
    notified its Link Layer of the Long Term Key" (Core v6.2 Vol 6 Part B §5.1.3.1). A second LTK
    Request for the link while one is queued is merged into it: the queued command takes the
    later request's Rand and EDIV, which the controller is now waiting on, as the base host keeps
    only the latest request (`host.zig:event`, `ltk_request`), and the reply is built at
    submission from the Session's live state, so one reply answers both. A request that arrives
    while the previous reply is submitted is queued as the next. LE LTK Request "shall only be generated
    when the local device's role is Peripheral" (Vol 4 Part E §7.7.65.5), so one on a central
    link is unexpected (Packet classes), and LE Enable Encryption, queued only by a central, never
    meets an LTK reply on one link.
  - *Built at submission.* The command is built when it is submitted, from the Session's live
    state, as the base host builds key-bearing commands only once it holds a credit
    (`host.zig:run_command`). An LTK reply is LTK Request Reply only when the Rand and EDIV it
    answers are all zero and the Session holds this link's key (the procedure's own or a restored
    bond's, today's rule); otherwise it is Negative Reply. The zero check is the base host's
    (`host.zig:event`, `valid`): the host pairs only with LE Secure Connections (`smp.zig`), where
    "the EDIV and Rand are set to zero" (Core v6.2 Vol 3 Part H §2.4.4), so other values name a
    key the host never made. LE
    Enable Encryption needs a central Session with an eligible key (a bond still held, or the
    pairing's own key); without one (`remove_bond` ran, or the procedure failed or timed out) it
    ends unsent with the outcome `SecurityFailed`. A command whose epoch is not the current link's
    is dropped unsent with no outcome. A command whose opcode, as built, is in `lost`, or that is
    built while a Reset is in `lost`, ends unsent with the outcome `SecurityTimeout`, final at
    once, since a command never sent cannot have run; an LTK Request Negative Reply ends unsent
    silently, with no outcome (Outcome, below).
  - *Submission.* An outer or procedure pass, or `start_security`, submits it when the slot is
    free and a credit is in hand. An LTK reply, positive or negative, never waits on a report:
    the peer's encryption start waits for it (Vol 6 Part B §5.1.3.1), so it goes even while a
    failing outcome is owed. LE Enable Encryption also waits until no failing outcome is owed.
    Until then a foreground command may take the slot first; while security owns the slot, a
    foreground command waits in its command passes for the slot.
  - *Outcome.* A status of 0 is consumed at once and nothing is owed: encryption is then reported
    by Encryption Change, as today. A failing outcome is owed with its epoch: `CommandFailed` for
    a non-zero status, `SecurityTimeout` for a reply deadline or a lost opcode at build (neither
    for an LTK Request Negative Reply: below), `SecurityFailed` for an LE Enable Encryption built
    without a key, and the store error of a bond save in a procedure pass (Bond save).
    `SecurityTimeout` is its own error so that `poll`'s idle `Timeout` is never taken for it.
    *A lost or unsent LTK Request Negative Reply owes no outcome*: at its reply deadline its opcode goes to
    `lost`, the slot is freed and the command is discarded, and when it is built with 0x201B in
    `lost` (or a Reset there) it ends unsent; in both cases it ends silently, with nothing owed and
    nothing merged into an outcome already owed. The peripheral holds no key for the link whatever the
    controller did with it, and a refused key is reported only at the other end: "Upon receiving
    an LL_REJECT_IND or LL_REJECT_EXT_IND PDU, the Central's Link Layer shall notify its Host"
    (Core v6.2 Vol 6 Part B §5.1.3.1), so no event would ever resolve it at this host. The "may
    have run" rule below applies only to LE Enable Encryption and LTK Request Reply. An owed
    outcome is in one of three states:
    - *undrained*: a `CommandFailed` until the drain (Reply slot) has run after it, so that the
      disconnection or Encryption Change that explains the status is dispatched before the report;
    - *unresolved*: the `SecurityTimeout` of a submitted LE Enable Encryption or LTK Request Reply
      whose reply deadline passed. Such a command may have run: the controller may have taken it
      and lost only the reply. For LE
      Enable Encryption, "If the connection is not encrypted when this command is issued, an
      HCI_Encryption_Change event shall occur when encryption has been started for the
      connection" (Core v6.2 Vol 4 Part E §7.8.24), and on the peripheral the key an LTK Request
      Reply carried lets the Link Layer start encryption (Vol 6 Part B §5.1.3.1), after which
      Encryption Change "will occur on both devices" (Vol 4 Part E §7.7.8).
      So the host waits for the link to
      say what happened, as it does for a lost LE Create Connection (Initiation). An Encryption
      Change or Encryption Key Refresh Complete for the command's link, of any status, dispatched
      after the command's submission resolves it: the outcome is discarded, because that event has
      already given the result to the Session as it does after a status of 0, success or failure.
      If such an event was dispatched before the deadline passed, nothing is owed at the deadline
      (the slot records it, Command slot). The link's end discards it, as any owed outcome. It
      has no time bound: an encryption event for its link or the link's end are its only ends.
      Neither can be missed, because the Link Layer guarantees that the link either encrypts or
      ends: the connection supervision timeout "defines the maximum time between two received
      Data Channel PDUs ... before the connection is considered lost" (Core v6.2 Vol 6 Part B
      §4.5.2), and "If the procedure response timeout timer reaches 40 seconds, the ACL connection
      is considered lost" (Vol 6 Part B §5.2), after which "The Host shall be notified of the loss
      of connection". A failure merged into it (below) keeps it unresolved;
    - *final*: every other owed outcome.

    Exactly one reporter takes the outcome, whichever runs first:
    - `start_security`, and so `secure`, on entry, only a final outcome. `start_security` runs no
      receive and so never drains or resolves: with an undrained or unresolved outcome owed it
      starts nothing and returns `Busy`, and `secure` joins it (below);
    - the end of an outer pass (a call of `poll`, or a pass of `secure`'s wait): it first runs the
      drain for an undrained `CommandFailed`, then reports. A drain ended by a fatal or local
      error leaves the outcome owed and undrained, and that error is the pass's result. An
      unresolved outcome is not reported; it stays owed until an encryption event for its link
      or the link's end discards it.

    Procedure and command passes never report. For LE Enable Encryption, a failing outcome
    reported on its own link first runs the Session's failed-encryption path
    (`encryption_changed(false)`), as the base host does after a failed enable
    (`host.zig:service_security`). That path runs only from a report, so never for a command
    that may have run, whose unresolved outcome is never reported: a lost LE Enable Encryption
    followed by Encryption Change(1), whether that event comes before or after the reply
    deadline, owes nothing, and so leaves a fresh central's pairing to go on into key
    distribution and its bond. An outcome whose epoch is not the current link's
    is discarded: `secure` gets `Disconnected` and `poll` reports nothing. Only an LTK reply, or a
    bond save in a procedure pass, can fail while an outcome is owed, since LE Enable Encryption
    waits for the report; its failure is on the same link (the link's end discards the owed one)
    and is merged into the owed outcome, which keeps its first error, as one LTK reply answers two
    merged requests: an undrained or final outcome is then final, an unresolved one stays
    unresolved. A Negative Reply, lost or ended unsent, is not a failure here, and merges
    nothing. A status of 0 never
    waits for a reporter and no LTK reply waits for one, so a peripheral that only loops on
    `notify` answers every LTK Request.
  - *Link end.* The link's end drops a queued security command and discards an owed outcome. A
    submitted one keeps the slot until its reply or deadline, as any command does, and its result
    is discarded by the epoch check.
- **`secure`.** `secure` is `start_security` followed by outer passes until its result. When
  security work is already pending (the initial request queued, a pairing in progress, started
  locally or by the peer, a security command queued or submitted, or an undrained `CommandFailed`
  or unresolved `SecurityTimeout` owed), `secure` joins it: it
  starts nothing and waits for that work as for its own. The wait ends at encryption (success),
  the procedure's failure (`SecurityFailed`), the SMP timeout (`Timeout`), an owed outcome's
  error once it is reported, the link's end (`Disconnected`), a controller reset
  (`ControllerReset`, Link end and reset), a fatal or local error of one of its passes (a bond
  store error from the bond save included), or its own deadline. Success is judged after the
  pass's bond save, so a bond completed in that pass has been saved, or its error returned,
  before `secure` returns. While an SMP procedure runs, the SMP timer bounds it; outside one (a
  bonded central's LE Enable Encryption, a finished pairing waiting for Encryption Change, a
  security command waiting for a credit that does not come, or one that may have run) the
  deadline is 30 s from the call, as in the base host (`host.zig:secure`), judged after a
  receive (Deadlines are judged after a receive). Past it `secure` returns `Timeout`, or
  `SecurityTimeout` when an unresolved `SecurityTimeout` is owed, which stays owed until an
  encryption event for its link or the link's end (Outcome); on that and on every other early
  exit (a fatal or local error) it leaves the work with the host and the Session, which end it
  at its own terminal. `secure` owns nothing.
- **Bond save.** The Session marks a bond complete (`Session.save_bond`) once its key
  distribution is done, both identity PDUs submitted (Spec rules, §3.6.1), when both sides set
  the bonding flag (`smp.zig:distribute`). The bond is saved by
  the bond save step of an outer pass (a call of `poll`, or a pass of `secure`'s wait) or of a
  procedure pass (the wait of `notify`, `write(…, true)`, an ATT exchange, `connect_*` or
  `disconnect`), whichever comes first, and by nothing else: command passes and
  `start_security` never save, so they never meet a store error from a save. Procedure passes
  save so that a peripheral that loops only on `notify` and then disconnects does not lose its
  bond: with the save left to an outer pass, the link's end would discard it first. The save is
  attempted once, as in the base host
  (`host.zig:service_security`, which saves in its `save_bond` branch and returns the store's
  error to that poll's caller): it succeeds and marks the Session `bonded`, or it fails with a
  store error (`StorageFailed` too when no store is configured) and the link goes on unbonded.
  In an outer pass the store error is that pass's result, returned by `poll` or `secure`; being a
  local error from the pass's own step, it leaves an owed controller reset or security outcome
  owed for the next outer pass (Passes). In a procedure pass it is not an early exit: it is owed
  as a final security outcome with the link's epoch (merged into one already owed, Outcome) and
  reported by the next outer pass (`poll`) or by `secure`, and the call whose wait it is (`notify`,
  `write(…, true)`, an ATT exchange, `connect_*`, `disconnect`) carries on unaffected. A pending
  save ends unsaved at the link's end or at a
  controller reset, which discard the Session, and at a failed encryption, whose path erases
  the Session's secrets (`smp.zig:erase_secrets` clears `save_bond`). An app that only loops on
  `notify` saves its bond in the first pass of a `notify` wait after it is pending. A bond-store
  error while a packet is dispatched (loading the peer's bond at LE Connection
  Complete) is not a save: it stays a local error of whatever pass dispatched it (Packet
  classes).
- **Packet classes.** Every packet is classified at dispatch, before it changes any state:
  - *Malformed*: a length that differs from its event's (or a whole Number Of Completed Packets
    event that does not add up), or a reserved value in a field the host acts on: a role other than
    0 or 1, a peer address type above 1 (LE Connection Complete) or above 3 (LE Enhanced
    Connection Complete), a handle above 0x0EFF, Encryption_Enabled other than 0x00 or 0x01, a
    completed-packet count above the packets outstanding, ACL flags the reassembler does not
    accept. Each event is validated whole before its first write: every Number Of Completed Packets
    entry is checked before any credit is restored, and an LE Connection Complete's role, address
    type and handle before the handle is installed or any counter moves.
  - *Ignored*: well formed, and nothing the host owns: an event code or LE subevent the host does
    not handle; an event or ACL packet for a handle that is not the current link (one that has
    ended, or one the host does not track), whether a Number Of Completed Packets entry,
    Disconnection Complete, Encryption Change, Encryption Key Refresh Complete, LE LTK Request or
    ACL data; an L2CAP channel the host does not serve. The base host ignores all of these
    (`host.zig:event`, its handle checks and `else` branches; `host.zig:acl`, the channel switch).
    They change nothing, with one exception: a Disconnection Complete with status 0 for a handle
    still waiting in `untracked` removes it. `poll` treats an ignored packet as any dispatched one
    and returns no error.
  - *Unexpected*: well formed, but it claims an operation the host does not have: a Command
    Complete or Command Status for an opcode that is neither 0x0000, the slot's, nor in `lost`;
    a second reply for a slot already `replied`; a failed LE Connection Complete with no
    initiation; status 0x3C (Advertising Timeout) in any state, since that status ends only high
    duty cycle directed advertising (Vol 4 Part E §7.8.9) and the host advertises undirected; an
    LE LTK Request for the current link when its role is central (§7.7.65.5); an ATT response with
    no request pending.
  - *Untracked link*: a well-formed LE Connection Complete or LE Enhanced Connection Complete with
    status 0 that the host does not track: a second link while one is up, a central completion
    that matches no initiation, or the completion of an orphaned initiation (Correlation). The
    host does not install it and queues its handle in `untracked` for a host-owned Disconnect,
    as Zephyr disconnects a completion it has no pending connection for
    (`hci_core.c:bt_hci_le_enh_conn_complete`, with Remote User Terminated Connection). With
    `untracked` full (two entries) the completion is a local error (below): its other state
    changes complete (an initiation it ends; `peripheral_connections` for a peripheral
    completion), only its handle is not queued, and then `NoBuffer` propagates. That link stays
    in the controller until the peer or the supervision timeout ends it, or a controller reset.
  - *Fatal*: a Hardware Error event of valid length (one Hardware_Code octet, Vol 4 Part E
    §7.7.16), and transport failure: a `receive` error other than `Timeout`, a `send_acl` or
    `send_command` error other than `Busy` and `Timeout`.
  - *Local*: a bond-store error, `NoBuffer` (an outbox or `untracked` full), `CryptoFailed` from
    the Session. These arise while a valid packet is handled; the packet's state change completes
    first (the handle installed, the Session updated), and then the error propagates.

  Malformed and unexpected packets are skipped with no state change in every wait inside an entry
  point and in the drain (a valid-length Command Complete or Command Status still sets the
  command credits, Core v6.2 Vol 4 Part E §4.4: flow control, not owner state), which keep going until their own end. `Host.poll` called by the app
  returns `InvalidPacket` for them, after the skip, and the next call carries on. Fatal and local
  errors end every wait and the drain, and reach the caller as themselves, never as
  `CommandFailed`; the entry point hands what it owns to the host as it returns (Early exit). A
  skipped malformed LE Connection Complete may hide a link the controller holds; the host cannot
  name its handle, so that link stays until the peer or the supervision timeout ends it, or a
  controller reset.
- **Hardware Error.** The host changes no state on a Hardware Error and returns `HardwareError`.
  The app's recovery is `initialize`, which needs a command credit like any command. A Hardware
  Error carries only its Hardware_Code (§7.7.16), so a command outstanding when the controller
  failed may never get its reply or return its credit; then `initialize` cannot send Reset and
  returns `Timeout` (from its credit wait) or `Busy` (with Reset in `lost`). The remaining
  recovery is below HCI and belongs to the app and the port: on the nRF a chip reset, since the
  SDC's enable sequence cannot be repeated (Enable order); on ESP a controller restart, which
  this design does not specify.
- **The SMP timer is bound to submission.** Core v6.2 Vol 3 Part H §3.4 resets the timer
  when an L2CAP SMP command is queued for transmission. The host checks expiry immediately
  before the first fragment. After the first fragment is accepted, expiry waits for the
  remaining fragments to finish. When the final fragment succeeds, the host samples the clock
  again. It applies any expiry observed while the PDU was in progress, or renews the timer
  from that sample. A failed submission leaves the deadline unchanged. On reception, Security
  Request, Pairing Request and Keypress Notification renew the timer. Successfully enqueueing
  a local start arms the deadline for waiting on the initial credit. Expiry fails the pairing
  and discards queued SMP PDUs. Other channels can submit once the in-progress PDU is complete.
- **Correlation.** A command's reply is matched by opcode to the slot (above). A connection event
  is matched by role, peer address and handle, after the event is validated:
  - LE Connection Complete or LE Enhanced Connection Complete with role central, status 0, and the
    initiation's peer address type and address completes the initiation, if no link is up. With a
    link up, the completion is an untracked link and the initiation ends with `connect_*`
    returning `Busy`, the error it returns when called with a link up. A failure carries no
    usable role or peer address and goes to the initiator, as the spec says it does: "If the
    connection creation fails this event shall be provided to the Host that had issued the
    HCI_LE_Create_Connection command" (Vol 4 Part E §7.7.65.1). With no initiation it is
    unexpected, and status 0x3C is unexpected in every state (Packet classes).
  - A peripheral completion never satisfies a central request. With no link up it installs its
    own handle and increments `peripheral_connections`, but only after validation; with a link up
    it is an untracked link and still increments the counter (advertising below), `untracked`
    full or not. In LE Enhanced
    Connection Complete, peer address types 2 and 3 are resolved identity addresses
    (§7.7.65.10): the link is accepted, but no Session is created and `start_security` returns
    `Unsupported`.
  - *Initiation.* `connect_*` records `initiation` (the peer's address type and address) when it
    submits LE Create Connection, before its Command Status: the phase `submitted`. Status 0
    moves it to `sent`; a non-zero status ends it, and `connect_*` returns `CommandFailed` after
    the drain. In `submitted`, `sent` and `cancelling`, a matching central completion (status 0,
    no link up) moves it to `connected` in whichever pass dispatches it, a command pass and the
    drain included, and a later reply to LE Create Connection or to its Cancel leaves `connected`
    as it is: a Command Status 0 never moves it back to `sent`. A failure completion ends it in
    any of these phases, in whichever pass dispatches it: in `submitted` and `sent` `connect_*`
    returns `ConnectionFailed`; in `cancelling` it returns `Timeout` for Unknown Connection
    Identifier (0x02), the cancel having taken effect, and `ConnectionFailed` for any other
    status, the initiation having failed on its own. An initiation that has ended, connected or
    failed, keeps that end and its result: a later Command Status of LE Create Connection, 0 or
    not, and a later Cancel reply, 0 or 0x0C, move nothing (`connect_*` still reads a reply to its
    own command, and runs the drain after a non-zero one, before it returns). On ESP the
    completion can come before the Command Status; on the nRF the status always comes first
    (Reply slot). If the
    Command Status does not come by the reply deadline, 0x200D goes to `lost`,
    but the controller may have started initiating, so the initiation enters `cancelling` and
    `connect_*` sends LE Create Connection Cancel; `initiation` stays set, so a late completion
    is matched to it. At `connect_*`'s own deadline in `sent`, it enters `cancelling` the same
    way. In `cancelling`, a Cancel status of 0 is followed by the completion with Unknown
    Connection Identifier (0x02) (§7.8.13), which ends the initiation, and `connect_*` returns
    `Timeout`. A Cancel status of 0x0C (Command Disallowed: "No HCI_LE_Create_Connection ... command
    is pending", §7.8.13) means the completion was already generated. It is success when this
    initiation is `connected` by the end of the drain, whichever pass dispatched the completion:
    the Cancel's own credit, slot or reply wait (completion first, then 0x0C), or the drain (0x0C
    first). The completion must be this initiation's, in the current connection epoch with the
    handle it installed; a peripheral link interleaved in either does not count. A failure
    completion dispatched before the 0x0C, in either of those passes, has already ended the
    initiation with its own result (above), which the 0x0C does not change. Without either the
    initiation ends and `connect_*` returns `Timeout`. If
    the Cancel itself is lost (its own reply deadline), or its completion does not arrive within
    `procedure_timeout_ms` of the Cancel's reply, each judged after a receive (Deadlines are
    judged after a receive), `connect_*` returns `Timeout` and the initiation becomes `orphaned`:
    the controller may still be initiating. An orphaned initiation ends at its completion (status
    0: an untracked link, disconnected by the host; a failure: ended) or at a controller reset.
  - *`connect_*` while the host owns an initiation.* A `connect_*` called while the host owns an
    initiation (host-owned `cancelling`, or `orphaned`) submits nothing and owns nothing: it runs
    procedure passes, which submit the host's Cancel and dispatch the completion that ends the
    held initiation, until that initiation has ended or its own deadline has passed. That
    deadline is the call's `timeout_ms`, measured from the call; the call has one deadline. Once
    the initiation has ended it goes on as a fresh call would, but with only the budget that
    remains of that deadline, carried over; past its deadline it returns `Busy`, unsent. So an
    app that retries `connect_*` without calling `poll` still runs the passes that clear the
    host's initiation, and cannot spin on `Busy`.
  - *Scan of `connect_named`.* `connect_named` turns scanning on with LE Set Scan Enable (`scan`,
    owned by `connect_named`, set at the submission). The Command Complete of that on decides:
    status 0, the scan is `on` and `connect_named` waits in procedure passes for the
    advertisement; a non-zero status does not show that scanning is off, since scanning may
    already have been on (an app's own `scan`, or a scan the host owned and this call took over),
    so `connect_named` returns `CommandFailed` after the drain and the scan passes to the host
    with a Set Scan Enable off owed. An extra off is harmless: "Disabling scanning when it is
    disabled has no effect" (Core v6.2 Vol 4 Part E §7.8.11). It turns
    scanning off with Set Scan Enable off as a foreground command once the advertisement is found,
    before LE Create Connection, and also at its own deadline or a local error in that wait, as
    the base host does on any error of the wait (`host.zig:connect_named`). The scan ends at the
    Command Complete of a Set Scan Enable off, whatever its status: "Disabling scanning when it is
    disabled has no effect", and the clause lists errors only for enabling (Core v6.2 Vol 4 Part
    E §7.8.11); a non-zero status still reaches `connect_named` as `CommandFailed` after the
    drain. When `connect_named` returns with scanning possibly on (a non-zero reply to its on;
    its Set Scan Enable on or off left early: a reply deadline, a fatal or local error in its
    wait; or a fatal error in the
    advertisement wait, after which it sends nothing more), the scan passes to the host with a
    Set Scan Enable off owed. If the command it left is still in the slot, now host-owned, the
    off stays owed until that reply comes (the reply of an on, whatever its status, keeps it
    owed, the reply of an off ends the scan). Otherwise `service_security` submits the owed off as host work, and its reply,
    whatever its status, ends the scan. Its reply deadline puts 0x200C in `lost` and keeps the off
    owed, as does 0x200C already in `lost` when the off is due: the off goes once 0x200C leaves
    `lost`. A controller reset ends the scan: after Reset "the Controller will enter standby
    mode" (§7.3.2), so it no longer scans. An app's
    own `scan` call, or a new `connect_named`, while the host owns the scan takes it over: the owed
    off is dropped, and the scanning state is then that call's; a non-zero reply to that
    `connect_named`'s on leaves the off owed again, as above. Advertising reports that arrive
    while the host owns the scan match no target and change nothing.
  - *Initiation after an early exit.* When `connect_*` returns early (Early exit) with the
    initiation in `submitted` or `sent`, or in `cancelling` before its own Cancel is submitted,
    the initiation stays in, or enters, `cancelling`, now owned by the host, which owes a Create
    Connection Cancel; `service_security` submits it as host work. In `submitted` the LE Create
    Connection reply, now host-owned, still decides: a non-zero status ends the initiation and the
    Cancel is no longer owed; status 0, or its reply deadline (0x200D to `lost`), keeps the Cancel
    owed. The reply to the host's Cancel, whatever its status, or its reply deadline (0x200E to
    `lost`), makes the initiation `orphaned`, and so does 0x200E already in `lost` when the Cancel
    is due. When `connect_*`'s own Cancel was already submitted, or answered and its completion
    awaited, the initiation becomes `orphaned` at once, and a Cancel reply still to come goes to
    the host. While the host owns the initiation, a matching completion ends it as in `orphaned`:
    status 0 is an untracked link, a failure just ends it, and an owed Cancel is dropped.
  - *Advertising.* Set Advertising Enable reads `peripheral_connections` before it is submitted.
    A non-zero status is the advertising-stop race only if the counter moved during the operation:
    a link that also disconnected within the drain still counts, and so does a peripheral link
    the host disconnects as untracked, since a connection created from the advertising disables
    it all the same (§7.8.9). Then enable returns `Busy` and disable returns success; any other
    non-zero status returns `CommandFailed`. The status code is not checked: §7.8.9 names no
    status for the race (its error list has only Invalid HCI Command Parameters, for own-address
    cases), so the counter decides alone.
  - `disconnect` returns success on a non-zero status when the drained events ended the link it
    targeted (its connection epoch changed).
- **Early exit.** An entry point that returns before an operation it owns has ended, on a fatal or
  local error, its own deadline, the link's end, or `notify`'s subscription or permission ending,
  hands that operation to the host, which ends it at one of its terminals. The base host freed
  its reply slot on every return (`host.zig:run_command`, the `defer` on `command_pending`); this
  host keeps the slot until the reply or its deadline instead, since the controller still holds
  the command. Per operation:
  - *Foreground command, `waiting`*: nothing was sent; nothing is handed over.
  - *Foreground command, slot `submitted`*: the slot's owner becomes the host. The reply is
    dropped when it comes, its deadline still runs and puts the opcode in `lost`, and the
    opcode's own effect still applies (Command slot): LE Create Connection's status moves the
    initiation, and Reset's Command Complete is a controller reset.
  - *Foreground command, slot `replied`*: the slot is freed and the reply dropped.
  - *The drain*: it holds no slot, since the reply was read first; the operations it serves are
    handed over as their own items say.
  - *Initiation*: in `submitted`, `sent`, or `cancelling` before its Cancel is submitted, it is
    `cancelling` with the host owing the Cancel; with the Cancel submitted or answered, it is
    `orphaned` (Correlation, Initiation after an early exit). Once `connected`, the link is the
    host's current link and nothing is handed over.
  - *Initiation held by the host*: a `connect_*` waiting for it owns nothing and hands nothing
    over (Correlation, `connect_*` while the host owns an initiation).
  - *Scan of `connect_named`*: on its deadline or a local error, the advertisement wait turns
    scanning off with Set Scan Enable as a foreground command before returning, as the base host
    does on any error of that wait (`host.zig:connect_named`); after a fatal error nothing more is
    sent. Whenever `connect_named` returns with scanning possibly on (that off, or the on before
    it, left early, a non-zero reply to its on, or the fatal error), the scan passes to the host
    with the off owed
    (Correlation, Scan of `connect_named`).
  - *Advertising change*: ends with the call; its command, if still in the slot, is host-owned as
    above, and `peripheral_connections` is not read again.
  - *`disconnect`'s wait for Disconnection Complete*: nothing is owned; the link ends at its own
    event, or stays.
  - *Own frame of `notify`, `write(…, true)` or an ATT exchange*: removed from `Host.tx` if its
    first fragment has not been accepted; once accepted it is in progress and completes (Waits).
  - *ATT request on the link*: an accepted request that leaves without a response marks the
    bearer timed out until the link ends. Later requests return `Timeout` unsent and a late
    response is unexpected (Packet classes). A request removed unsent leaves the bearer usable.
    Once dispatch records a response, the exchange returns it even if the same pass fails to
    flush an unrelated frame. The frame remains queued for a later flush.
    The response validator admits Value Not Allowed for a Write Request, including the CCCD
    write from `subscribe`. It checks common profile and service errors against their defined
    uses in the Core Specification Supplement Part B §1.2 and §2. Characteristic and primary
    service declaration discovery accepts errors from the ATT procedure itself. Profile and
    application errors apply only to operations on profile values.
  - *`start_security`, `secure`, `tick`, `poll`*: they own nothing across passes. Security work
    stays with the host and the Session, an owed outcome stays owed (a drain ended early leaves
    it undrained), a pending bond save stays pending for the next outer or procedure pass, and a
    frame `tick` queued stays in `Host.tx` with its own terminals.

  The Host tables under Entry points × phases give each call's early exit.
- **Link end and reset.** A Disconnection Complete with status 0 for the current handle ends every
  operation bound to the link. It clears the Session with its queue, `Host.tx`, the SDU in
  progress, any queued security command and any owed outcome. It restores the ACL credits to the
  controller's buffer count, since the controller frees an ended link's unacknowledged packets
  (Vol 4 Part E §4.3). It leaves the command slot alone: a submitted command keeps it until its
  reply or deadline. A non-zero status changes nothing, and the link stays (§7.7.5).
  A *controller reset* is the Command Complete of a Reset in the slot or in `lost`, whoever owns
  the slot (`lost`, above). On Reset "the current operational state will be lost" (§7.3.2), so
  the host ends every operation at that dispatch: the link with its Session, `Host.tx`, the SDU
  in progress, the security command and outcome, a pending bond save and an ATT request in
  flight, as at the link's end but with no Disconnection Complete to come; the initiation in any
  phase; the scan of `connect_named`; `untracked`; a command in the slot other than that Reset,
  whose reply cannot come; and `lost`, emptied. ACL credits go back to the buffer count. When
  the Reset is `initialize`'s own, still waited on, its reply is stored as usual and
  `initialize` goes on; so does an `initialize` waiting to send its Reset when a lost Reset's
  late reply is dispatched in its wait, since that reply means the controller has already reset:
  it continues its own sequence as after its own Reset's reply, nothing owed. Otherwise (a Reset
  handed to the host at an early exit, or a lost Reset's late reply dispatched outside such an
  `initialize` wait) `ControllerReset` is owed and reported exactly once, by whichever reporter
  comes first.
  Every entry point that is waiting when the reset is dispatched in one of its own passes
  (a procedure or command pass, the drain, or an outer pass of `secure`) returns
  `ControllerReset` at the end of that pass, since the reset has ended what it waits on, except
  `initialize` meeting the late reply of its own lost Reset while it waits to send its Reset,
  which continues its sequence with nothing owed and does not return `ControllerReset` (above);
  that
  return is the report, so `ControllerReset` is no longer owed and the next outer pass does not
  repeat it. Otherwise the next outer pass reports it, before any security outcome. A call that
  runs no `receive` (`start_security`, `tick`, `remove_bond`) cannot dispatch a reset; called
  while one is owed, it acts on the reset state (no link, no Session, the slot free) and leaves
  the report owed. A fatal or local error in the same pass is returned first and leaves the
  report owed (Passes). The controller then runs with its default configuration, so the app's
  recovery is `initialize`.

Prior art. Zephyr's host (`subsys/bluetooth/host/`, read for behavior):
- `hci_core.c` checks each event's minimum length before its handler runs; this design checks
  exact lengths and reserved values as well.
- `hci_core.c` times out a command after 10 s and then treats the transport as broken, where this
  design keeps the host usable through `lost`.
- `hci_core.c`'s `find_pending_connect` matches a completion by role and peer address, as here,
  and `bt_hci_le_enh_conn_complete` disconnects a completion with no pending connection, as the
  untracked-link Disconnect does.
- `hci_core.c:le_ltk_request` answers a known link's LTK Request with a Negative Reply when SMP
  has no key, as the security command does with no Session; `smp.c:bt_smp_request_ltk` gives a
  Secure Connections key only for zero Rand and EDIV, as the LTK reply's zero check does.
- `smp.c:smp_dhkey_check` starts encryption at the central once the DHKey check passes, and
  `smp_security_request` starts it from stored keys, the two central entries of LE Enable
  Encryption here.
- `hci_core.c` only logs a Hardware Error; the ruling here propagates it.
- `smp.c` resets its timer after a PDU is handed to L2CAP, and sends Identity Information before
  Identity Address Information on one FIFO.
- `conn.c` keeps one buffer's fragments contiguous.

trouble (`host/src/command.rs`, `connection_manager.rs`, `security_manager/mod.rs`):
- one active command at a time;
- an outbound queue drained by a transmit task;
- on SMP timeout, no more SMP is sent while the link stays;
- an LTK Request with no key, or from an unknown peer, gets a Negative Reply
  (`connection_manager.rs`).

Its security manager resets the timer after every handled PDU, which is looser than §3.4 and is
not reused. In-tree: [ieee802154.md](ieee802154.md), "One terminal per operation", the same rule
for radio operations; [esp-wifi-handle.md](esp-wifi-handle.md), whose `deinit` returns `Timeout`
and keeps everything while a connect it admitted is still in flight.

## Design tables

### 1. Phases (`Ble` handle)

| Phase | Libraries | Entered by | Left by | Owner |
| --- | --- | --- | --- | --- |
| `uninitialized` | before `Ble.init`: nothing, `owner` null, every glue line disabled. During `Ble.init` (`owner` set at step 0): MPSL from step 4, `hal.time` from step 6, the entropy pool from step 7; the phase changes only at step 8 | boot | `Ble.init` | foreground |
| `mpsl_only` | MPSL running, SDC not initialized; entropy pool filling | `Ble.init` | `Ble.enable` | foreground |
| `enabled` | SDC scheduling; HCI flows; entropy pool filling | `Ble.enable` success | fault only | foreground |
| `init_failed` | nothing: MPSL refused its parameters; MPSL lines and SWI5 disabled and unpended before the phase is set; `hal.time` not started; RNG line never enabled | `Ble.init` returning `MpslInit` | reset only | foreground |
| `failed` | MPSL running; the SDC refused its sequence; entropy pool filling | `Ble.enable` error | reset only | foreground |
| `faulted` | interrupts off, chip resetting. Not a stored value: nothing writes `phase` (it keeps its last value); this is the state from the moment interrupts are disabled until the reset | the library disabling interrupts before its MPSL assert or SDC fault handler, or the glue's reset path setting PRIMASK (refused resource, unexpected ECB interrupt, entropy deadline in `rand_poll`, `mpsl_init` reporting MPSL already initialized, a non-zero latency return, a handler or callback finding `owner` null) | reset | none (no write to `phase`) |

Host operations (Host operation ownership). Every operation also ends at a controller reset (Link
end and reset); the table lists the other ends. An *early exit* is the owning entry point's return
before the operation has ended (Early exit).

| Operation | Phase | Entered by | Left by | Owner |
| --- | --- | --- | --- | --- |
| SMP PDU | `queued` (`Session.queue`) | the Session queueing it: `start`, `receive`, a job's end, key distribution, `abort`'s Pairing Failed | first fragment accepted: `sending`, or `submitted` for a one-fragment PDU; the security guard failing a key-distribution PDU: dropped; SMP timeout, the procedure's failure (`abort` and a failed encryption keep only their Pairing Failed; a received Pairing Failed drops all) or the link's end: dropped | Session |
| SMP PDU, L2CAP frame | `sending` (`tx_current`, offset) | first fragment accepted for a frame longer than one fragment | last fragment accepted: `submitted`; the link's end: dropped. An SMP timeout or caller's early exit leaves the frame in progress | Host (flush) |
| SMP PDU | `submitted` | last fragment accepted; `Session.sent(opcode, now)` with the clock read immediately after the successful `send_acl` call | terminal | controller |
| L2CAP frame | `queued` (`Host.tx`; an owed response may take the reserved slot, any other frame needs two free) | `send_frame` (owed response; notification from `notify` or `tick`; Write Command; ATT request) | first fragment accepted; the security guard: an owed ATT response rewritten as its Error Response (stays `queued`), any other protected frame dropped; an early exit of the `notify`, `write(…, true)` or ATT exchange that queued it, with the frame still here (its deadline, where it returns `Timeout`; a fatal or local error; for `notify`, the subscription or permission ending): removed; a notification or indication whose CCCD subscription has ended, whatever queued it (`notify`, `tick`), at its first fragment: dropped unsent; the link's end: dropped | Host |
| security command | `queued` (`security_command`, epoch; for an LTK reply, the Rand and EDIV check) | LE LTK Request for the current peripheral link, with or without a Session (a second one while queued merges into it and its Rand and EDIV replace the first's); at a central, LE Enable Encryption: `start_security` on a bonded central, the central's check of the peer's DHKey Check passing (in its dispatch), or a peer Security Request at a bonded central in `idle` whose bond meets it | built and submitted by an outer or procedure pass or `start_security`, with the slot free and a credit in hand (LE Enable Encryption also with no failing outcome owed; an LTK reply regardless): `submitted`; built as LE Enable Encryption without a key: ended, outcome `SecurityFailed`; built with its opcode, or a Reset, in `lost`: ended unsent, outcome `SecurityTimeout` (an LTK Request Negative Reply: ended silently, nothing owed); the link's end: dropped, no outcome | Host, for the link |
| security command | `submitted` (command slot, epoch, and whether an Encryption Change or Key Refresh Complete for its link has been dispatched since) | submission | its Command Status or Complete: slot freed, status 0 consumed, a non-zero status owed as `CommandFailed`, undrained; reply deadline, judged after a receive: opcode to `lost`, and for LE Enable Encryption or LTK Request Reply, since the command may have run, nothing owed if an encryption event for its link was dispatched since its submission, otherwise `SecurityTimeout` owed, unresolved; for LTK Request Negative Reply, discarded with nothing owed and nothing merged (the peripheral holds no key, and only the central's host is notified of the refusal, Vol 6 Part B §5.1.3.1); an LTK reply's failure with an outcome already owed: merged into it, which keeps its first error (an undrained one becomes final, an unresolved one stays unresolved); either discarded if the epoch is not the current link's | command slot |
| security outcome | `owed` (`security_outcome`, epoch, state: undrained, unresolved, or final) | a failing result of the security command with none owed: `CommandFailed` (undrained), `SecurityTimeout` at the reply deadline of an LE Enable Encryption or LTK Request Reply (unresolved), `SecurityTimeout` for its opcode, or a Reset, in `lost` at build or `SecurityFailed` (final), and nothing for an LTK Request Negative Reply, lost or ended unsent; a store error from a procedure pass's bond save (final); with one owed, an LTK reply's failure or such a store error merges into it, which keeps its first error: an undrained one becomes final, an unresolved one stays unresolved | unresolved, only by an Encryption Change or Key Refresh Complete for its link, any status (discarded, the Session having taken the result) or by the link's end; no time bound, since the link either encrypts or ends (Vol 6 Part B §4.5.2, §5.2); never reported, and `secure` returns `SecurityTimeout` at its own 30 s deadline with it still owed. Undrained or final: reported once by the first reporter: `start_security` or `secure` on entry, a final outcome only; the end of an outer pass (`poll`, a pass of `secure`'s wait) whose own steps returned no fatal or local error, after running the drain for an undrained `CommandFailed` (a drain ended by an error leaves it owed and undrained); for LE Enable Encryption the Session's failed-encryption path first. In every state: the link's end or an epoch mismatch at the report: discarded (`secure` gets `Disconnected`, `poll` nothing) | Host |
| untracked-link Disconnect | `queued` (`untracked`, at most two) | a well-formed status-0 LE Connection Complete the host does not track (Packet classes, Untracked link) | submitted by an outer or procedure pass or `start_security` with the slot free, a credit in hand, no security command able to go, and no host Cancel or Set Scan Enable off owed and able to go, whatever the security state (an owed outcome does not hold it): `submitted`; opcode 0x0406, or a Reset, in `lost`: dropped; Disconnection Complete status 0 for its handle: removed | Host |
| untracked-link Disconnect | `submitted` | submission | its Command Status, whatever its status: done, reply dropped; reply deadline, judged after a receive: opcode to `lost`, dropped | command slot (host owner) |
| foreground command | `waiting` | an entry point calling `command` | slot free, a credit in hand and neither its opcode nor a Reset in `lost`: `submitted`; its opcode or a Reset in `lost`: command passes until it leaves `lost` (a late reply, or a controller reset), and still in `lost` at its deadline: `Busy`, unsent; its deadline otherwise: `Timeout`, unsent (deadlines judged after a receive); a controller reset dispatched in its wait: `ControllerReset`, unsent, the report delivered, except `initialize` meeting the late reply of its own lost Reset, which continues its sequence with nothing owed; a fatal or local error in its wait: that error, unsent | the entry point's wait |
| command slot | `free` | start; a reply read, routed or dropped; a reply deadline found passed by a deadline step; the early exit of a `replied` slot's owner; a controller reset (any command but `initialize`'s awaited Reset freed) | a submission | none |
| command slot | `submitted` (owner, opcode, deadline; for security, the epoch and the encryption-event mark) | `send_command` success | reply with its opcode: foreground owner, `replied`; security or host owner, `free`; deadline, judged by a deadline step after a receive: `free`, opcode to `lost`; the foreground owner's early exit: stays `submitted`, owner the host; a controller reset by a lost Reset's reply: `free`, a waiting foreground owner returns `ControllerReset`, which delivers the report | foreground entry point, security, or host (its untracked-link Disconnect, Create Connection Cancel and Set Scan Enable off, and commands handed over at an early exit) |
| command slot | `replied` | the foreground owner's reply | the owner reads it: `free`, before any drain on a non-zero status; the owner's early exit: `free`, reply dropped; a controller reset by a lost Reset's reply: `free`, reply dropped, the owner returns `ControllerReset`, which delivers the report | foreground entry point |
| lost opcode | in `lost` | a reply deadline found passed by a deadline step | a late reply with that opcode (credits updated, reply dropped; a lost Reset's: a controller reset); a controller reset (the host's reading of §7.3.2, Host operation ownership) | none |
| initiation | `submitted` | LE Create Connection submitted, `initiation` recorded | Command Status 0: `sent`; non-zero: ended, `CommandFailed` after the drain; a matching central completion before the status, no link up: `connected` (the later status 0 leaves it there); with a link up: ended, the link untracked, `connect_*` returns `Busy`; a failure completion before the status: ended, `ConnectionFailed`, and the later status, 0 or not, leaves it ended; reply deadline, judged after a receive: opcode to `lost`, `cancelling`; `connect_*`'s early exit: `cancelling`, host-owned, the Cancel owed | `connect_*` |
| initiation | `sent` | LE Create Connection's Command Status 0 | matching central completion, no link up: `connected`; with a link up: ended, the link untracked, `connect_*` returns `Busy`; failure: ended, `ConnectionFailed`; `connect_*` deadline, judged after a receive: `cancelling`; `connect_*`'s other early exits: `cancelling`, host-owned, the Cancel owed | `connect_*` |
| initiation | `cancelling`, `connect_*`'s | Create Connection Cancel due from `connect_*` (its deadline in `sent`, or LE Create Connection's reply deadline) | a matching central completion, no link up, in any pass before the Cancel's outcome is known: `connected`; a failure completion, before or after the Cancel's reply: ended, `Timeout` for 0x02, `ConnectionFailed` for any other status, and a later Cancel reply, 0 or 0x0C, moves nothing; Cancel status 0 and then the completion with 0x02: ended, `Timeout`; Cancel 0x0C with no completion dispatched before it: `connected` if this initiation is `connected` by the end of the drain, whichever pass dispatched its completion (the Cancel's own wait or the drain), ended by a failure completion in the drain with that completion's result, else ended, `Timeout`; Cancel lost, or its completion absent `procedure_timeout_ms` after the Cancel's reply (each judged after a receive): `orphaned`, `Timeout`; 0x200E in `lost`: `orphaned`, `Timeout`; `connect_*`'s early exit: with its Cancel not yet submitted, `cancelling`, host-owned; submitted or answered, `orphaned` | `connect_*` |
| initiation | `cancelling`, host-owned | `connect_*`'s early exit in `submitted` or `sent`, or before its own Cancel was submitted | a host-owned LE Create Connection's non-zero status: ended, the Cancel no longer owed; the host's Cancel replied (any status) or past its reply deadline (judged after a receive), or 0x200E or a Reset in `lost` when it is due: `orphaned`; a matching completion: status 0, the link untracked (host-owned Disconnect), a failure, ended; either way the owed Cancel dropped | Host (`connect_*` has returned; a new `connect_*` runs procedure passes until it ends, then goes on with the rest of its one deadline, `timeout_ms` from the call, or returns `Busy` at that deadline) |
| initiation | `orphaned` | `connect_*`'s `cancelling` without a known end; `connect_*`'s early exit with its Cancel submitted or answered; the host's Cancel replied or lost | its completion: status 0, the link untracked (host-owned Disconnect); a failure: ended | Host (`connect_*` has returned; a new `connect_*` runs procedure passes until it ends, then goes on with the rest of its one deadline, `timeout_ms` from the call, or returns `Busy` at that deadline) |
| scan of `connect_named` | `on` (`scan`, owned by `connect_named`) | `connect_named`'s Set Scan Enable on submitted (status 0 of its Command Complete keeps it `on`) | its own Set Scan Enable on's Command Complete with a non-zero status: `off owed`, host-owned, `CommandFailed` after the drain (scanning may already have been on, and "Disabling scanning when it is disabled has no effect", §7.8.11); its own Set Scan Enable off's Command Complete, any status (Vol 4 Part E §7.8.11): ended, a non-zero status returned as `CommandFailed` after the drain; `connect_named` returning with scanning possibly on (its on or off left early: a reply deadline, a fatal or local error in its credit, slot or reply wait; or a fatal error in the advertisement wait): `off owed`, host-owned | `connect_named` |
| scan of `connect_named` | `off owed` (host-owned) | `connect_named`'s return with scanning possibly on, a non-zero reply to its own on included; the host's off past its reply deadline | the reply of the command `connect_named` left in the slot, now host-owned: an on's, any status, keeps the off owed, an off's ends it; submitted by an outer or procedure pass or `start_security` with the slot free, a credit in hand, no security command able to go, after an owed Cancel and before the head of `untracked`, and only once neither 0x200C nor a Reset is in `lost`: `off submitted`; an app's `scan` call or a new `connect_named`: taken over by that call, the off dropped | Host |
| scan of `connect_named` | `off submitted` (host-owned) | the owed off submitted | its Command Complete, any status: ended, reply dropped; its reply deadline, judged after a receive: 0x200C to `lost`, `off owed` | command slot (host owner) |
| advertising change | `submitted` | Set Advertising Enable submitted, `peripheral_connections` read | reply 0: done; non-zero: drain, then race (counter moved) or `CommandFailed`; the call's early exit: ended, its command host-owned if still in the slot | `resume_advertising`, `stop_advertising`, `advertise*` |
| ATT request | `in flight` (`att_pending`) | an ATT exchange's request frame, first fragment accepted | its response: returned to the exchange; the exchange's early exit: the bearer timed out (`att_timed_out`) and the request abandoned, its late response unexpected; the link's end: ended | the ATT exchange |
| bond save | `pending` (`Session.save_bond`) | the Session's key distribution complete, both identity PDUs submitted (Vol 3 Part H §3.6.1), both sides bonding | the bond save step of an outer pass (`poll`, a pass of `secure`'s wait) or a procedure pass (the wait of `notify`, `write(…, true)`, an ATT exchange, `connect_*`, `disconnect`), whichever runs first, attempted once: saved, the Session `bonded`; or its store error (`StorageFailed` with no store), the link going on unbonded: an outer pass returns it (by `poll` or `secure`), owed reports left owed; a procedure pass owes it as a final security outcome, reported by the next outer pass or `secure`, and its call carries on; the link's end: discarded unsaved with the Session; a failed encryption: cleared unsaved by the Session's failed-encryption path. Command passes and `start_security` never save | Host (outer or procedure pass) |
| controller reset report | `owed` (`controller_reset`) | a controller reset other than one by `initialize`'s own awaited Reset or a lost Reset's late reply dispatched while `initialize` waits to send its Reset | reported once, by the first of: an entry point waiting when the reset is dispatched in one of its passes, which returns `ControllerReset`; the next outer pass whose own steps returned no fatal or local error, before any security outcome. `initialize`'s own Reset, or a lost Reset's reply in its wait (it continues its sequence): cleared | Host |

### 2. Ownership

All fields are in `Ble` except `owner` and `period` (module variables) and the provider's job and
the Session's hold in the last two rows.

| Field | Written by | Read by | Guard |
| --- | --- | --- | --- |
| `owner` (module) | `Ble.init` once, at step 0 | SWI5 and RNG handlers, MPSL and SDC callbacks: the only glue field they check | critical section on write; never cleared; set before any line is enabled |
| `low_priority_pending` | SWI5 handler (set), `service` (clear) | SWI5 handler (was it clear?); `service`; `low_priority_stats` and `Ble.init` step 8 (is a pend outstanding?) | atomic; cleared before the process call |
| `low_priority_pended_at` | SWI5 handler, only when it finds the flag clear, with an RTC1 reading through `time.zig:read_unchecked` (no `time_ready` check); `Ble.init` step 8, only when it finds the flag set, with a fresh reading | `service`, after clearing a set flag; `low_priority_stats`, when it finds the flag set | the flag: the handler writes only while it is clear, the foreground only while it is set; the handler writes before setting it (release), and the foreground reads after loading it (acquire); the handler runs to completion above the foreground |
| `entropy.bytes` (ring) | RNG handler, the slot at `head` only | take (`rand_poll`, `random_fn`, the key-pair job's draw), slots from `tail` to `head` only | the counters below: a slot is written only while outside `tail`..`head`, and read only inside it |
| `entropy.head` | RNG handler | RNG handler; take | single writer; atomic store with release after the byte, load with acquire in the take |
| `entropy.tail` | take | take; RNG handler (room check) | single writer; atomic store with release after the copy, load with acquire in the handler |
| RNG task state (hardware) | RNG handler (`TASKS_STOP` at full); take (`TASKS_START` after every `tail` store) | none: nothing branches on it | ordering: a barrier keeps the start after the `tail` store, so a stop by the handler before the store is undone, and a handler after the store sees the room (Entropy pool) |
| `period` (`hal.time`, module) | RTC1 handler | every `hal.time` call | atomic, as today (`time.zig`); only its RTC moves |
| `phase` | foreground | foreground; no handler or callback reads it | foreground only |
| `calibration_due_us` | `service` | `service` | foreground only |
| `low_priority_longest_gap`, `low_priority_handled` | `service` (update); `low_priority_stats` (reset) | `low_priority_stats` | foreground only |
| `reply` (one encoded event) | `send_command` | `receive` | foreground only |
| `hfclk_requests` (count) | `hfclk_request` and `hfclk_release` | same | foreground only; the first request calls `_src_request`, the last release calls `_src_release` |
| `pool` | SDC after `sdc_enable` | SDC | owned by the SDC for the boot |
| provider job (`crypto.zig`: kind, `p256_job.zig` state (`cc310_job.zig` with `cc310_p256`), scalar, draw deadline, last unit kind; on the C6, `smp_hardware.zig`'s `Provider`: kind, private key, peer point) | `start_fn`, `step_fn`, `cancel_fn` | `step_fn`; `last_unit` (nRF) | foreground only; one job at a time, in the caller-owned provider on both ports; wiped when it ends, fails or is cancelled |
| `Session.held` (host, one PDU) | `receive` while the Session is in `key_pair` or `dhkey` (hold); the job's end (replay and clear); `erase_secrets` (wipe) | the replay | foreground only; at most one PDU |

The host's operation fields (Host operation ownership), all in `Host` or its Session, all
foreground only:

| Field | Written by | Read by | Guard |
| --- | --- | --- | --- |
| `Session.queue` | the Session (queue; `abort`, a received Pairing Failed and a failed encryption drop as listed in Phases); the flush (remove the head once its first fragment is accepted, or drop a key-distribution PDU the security guard fails); `Session.tick` on expiry (clear); the link's end (discarded with the Session) | the flush | FIFO; nothing else removes a PDU |
| `Session.deadline` | `Session.start` (arm); `Session.sent` (reset after successful final-fragment submission); `receive` of Security Request, Pairing Request or Keypress Notification (reset) | `Session.tick` | expiry during a fragmented send is recorded and applied after the last fragment succeeds |
| `Session.fragmented_send` | first fragment accepted (sending); `Session.tick` (record expiry); `Session.sent` or link end (clear) | Session | recorded expiry stops pairing work while the host finishes transmitting the current PDU; `secure` and `start_security` already return `Timeout` (`Session.timed_out`), so a continuation that stays blocked cannot hold the caller |
| `Host.tx` | `send_frame` (append: an owed response into any free slot, any other frame only with two free; `NoBuffer` when an owed response finds none); the flush (remove the head once its first fragment is accepted; the security guard rewrites or drops a protected head); `notify`, `write(…, true)` and an ATT exchange at any early exit (remove their own frame if its first fragment is not yet accepted); Disconnection Complete and a controller reset (clear) | the flush | FIFO; one slot kept for an owed response; an SMP timeout never touches it |
| `tx_current` (frame, offset) | the flush (set at the first fragment, advance per fragment, clear at the last); Disconnection Complete and a controller reset (clear) | the flush | while set, no other frame starts |
| `acl_credits` | the flush (take one per fragment, restore on `Busy` or `Timeout`); Number Of Completed Packets (restore, after the whole event is validated); Disconnection Complete and a controller reset (back to the buffer count); `initialize` | the flush | never above the buffer count |
| `command_credits` | every valid Command Complete or Command Status (set from Num_HCI_Command_Packets); submission (take one) | submission | no command without one, Reset included |
| command slot (owner, opcode, deadline, reply; for a security owner the epoch and the encryption-event mark) | submission (set); its reply (store for a foreground owner, route for security, drop for the host owner); the owner's read (free); the foreground owner's early exit (owner to the host, or free a `replied` slot); the deadline step of a pass, after its `receive` (free, at a deadline found passed); dispatch of an Encryption Change or Key Refresh Complete for a security owner's link (set the mark); a controller reset (free any command but `initialize`'s awaited Reset) | the owning entry point's wait; dispatch (match by opcode); the deadline step (an LTK Request Negative Reply owes nothing; for LE Enable Encryption and LTK Request Reply the mark decides whether anything is owed) | one command in flight; a foreground wait never reads a security or host reply; no entry point owns the slot after it has returned; no deadline judged before a `receive` |
| `lost` (opcodes) | the deadline step of a pass, after its `receive` (add); a late reply with that opcode (remove); a controller reset (clear) | dispatch; submission (a same-opcode command is never sent, Reset included, and no command at all while a Reset is in it); a foreground command's wait (it waits for its opcode, or a Reset, to leave) | at most one entry per opcode |
| `security_command` (kind, epoch; Rand and EDIV check for an LTK reply) | a validated LE LTK Request for the current peripheral link, with or without a Session (set, or merge into one queued, taking the later Rand and EDIV); at a central, `start_security` (bonded), the Session's DHKey check passing (dispatch or job unit), and a peer Security Request answered from a bond (set); `service_security` (clear at submission, or when it ends unsent); Disconnection Complete and a controller reset (clear) | `service_security` | at most one queued per link; built from the Session's live state and the latest request's Rand and EDIV only at submission |
| `security_outcome` (error, epoch, state: undrained, unresolved, or final) | `service_security` (an unsent end: final; nothing for an LTK Request Negative Reply); dispatch of the security command's non-zero reply (set undrained); the deadline step at the reply deadline of an LE Enable Encryption or LTK Request Reply (set unresolved, unless the slot's encryption-event mark is set; an LTK Request Negative Reply's deadline sets nothing and merges nothing); dispatch of an Encryption Change or Key Refresh Complete for its link (discard an unresolved one); an LTK reply's failure while one is owed (merged, the first error kept; an undrained one becomes final, an unresolved one stays unresolved); the bond save step of a procedure pass on a store error (set final, or merged as an LTK reply's failure is); the end of an outer pass with no fatal or local error from its own steps (the drain run: drained; the report: cleared) | the reporters: `start_security` and `secure` on entry (a final outcome only), the end of an outer pass (`poll`, `secure`'s wait; an undrained or final outcome); `service_security` (no LE Enable Encryption submitted while set) | at most one owed; reported and cleared once; an unresolved one never reported, never running the failed-encryption path, and with no time bound; discarded at the link's end, at a controller reset, or on an epoch mismatch |
| `untracked` (handles, at most two) | dispatch of an untracked-link completion (append; when full, not appended and `NoBuffer` after the event's other changes); `service_security` (remove the head at submission, whatever the security state, or when 0x0406 or a Reset is in `lost`); Disconnection Complete status 0 for a queued handle (remove); a controller reset (clear) | `service_security`, after an owed Cancel and an owed Set Scan Enable off able to go | FIFO; a handle is never the current link's |
| `initiation` (peer, phase, owner, Cancel owed, result once ended) | `connect_*` (set when it submits LE Create Connection); LE Create Connection's Command Status, whoever owns the slot; a validated central completion that matches it, success or failure, in any pass; the Cancel path, `connect_*`'s or the host's; the deadline step (LE Create Connection's or the Cancel's reply deadline, the bound on the completion after a Cancel's status 0); `connect_*`'s end (clear; leave it `orphaned`; or, at an early exit, hand it to the host with the Cancel owed); `service_security` (submit the owed Cancel); a controller reset (clear) | dispatch; `service_security` (the owed Cancel); `connect_*` (its own result; procedure passes while the host owns it) | matched by role, peer address type and address; owned by `connect_*` only while it waits; once ended, no later reply moves it |
| `scan` (phase, owner, off owed) | `connect_named` (set at its Set Scan Enable on; clear at its off's Command Complete; at its on's non-zero Command Complete, and at any other return with scanning possibly on, hand it to the host with the off owed); the reply of a host-owned Set Scan Enable (an off ends it); `service_security` (submit the owed off); the deadline step (the off's reply deadline: owed again); an app's `scan` call or a new `connect_named` (take it over, drop the owed off); a controller reset (clear) | `service_security` (the owed off); dispatch (the reply that ends it) | one scan; owned by `connect_named` only while it waits |
| `peripheral_connections` | a validated peripheral LE Connection Complete with status 0, tracked or untracked, `untracked` full or not (increment) | Set Advertising Enable (before submission and after the drain) | moves only after the event is validated |
| `att_pending`, `att_timed_out` | an ATT exchange (set `att_pending` when it queues its request; clear it on return; set `att_timed_out` at an early exit once the request's first fragment was accepted); the response's dispatch (store it); the link's end and a controller reset (clear both) | dispatch (match a response); an ATT exchange (`Busy` while pending, `Timeout` while timed out) | one request in flight per bearer; a late response never satisfies a later request |
| `controller_reset` (owed) | dispatch of a controller reset (set, unless it is `initialize`'s own awaited Reset, or a lost Reset's late reply dispatched while `initialize` waits to send its Reset); an entry point waiting when the reset is dispatched in one of its passes (clear as it returns `ControllerReset`); the end of an outer pass with no fatal or local error from its own steps (clear when reported) | the end of an outer pass; every waiting entry point's pass | reported once, by the first of those, before any security outcome |
| `Session.save_bond` | the Session (set when key distribution completes; cleared by `erase_secrets` on a failed encryption); the bond save step of an outer or procedure pass (clear, saved or failed); the link's end and a controller reset (discarded with the Session) | the bond save step of an outer or procedure pass | attempted once; never read by a command pass or `start_security`; a store error is returned by an outer pass, and owed as a final security outcome by a procedure pass |

The fields an interrupt shares with the foreground are `owner` (read only by handlers),
`low_priority_pending` and `low_priority_pended_at`, the entropy ring with its two counters and the
RNG task state, and `hal.time`'s `period`. Each has its guard above. The MPSL handlers' state is the
library's own.

### 3. Events × phases

The phase is `uninitialized` until `Ble.init`'s step 8, so its column has two parts: before
`Ble.init`, and during it, once the step that enables the line has run. No handler reads the
phase (One handle); each acts as its cell says in every phase where its line is enabled. After a
`MpslInit` error the phase stays `uninitialized` until the lines are disabled, so that window is
in the same column.

| Event | `uninitialized` | `mpsl_only` | `enabled` | `init_failed` | `failed` | `faulted` | Cleared |
| --- | --- | --- | --- | --- | --- | --- | --- |
| SWI5 (low-priority work) | before `Ble.init`: impossible (line disabled). During it, from step 4: set the flag; after a `MpslInit` error, until the lines are disabled, only if `mpsl_init` enabled the line (unpublished): set the flag, which nothing reads | set flag | same | impossible (disabled and unpended before the phase is set) | set flag | impossible (PRIMASK set) | NVIC on entry; the flag by `service` |
| SWI5 during the process call | n/a (`service` is a no-op) | flag set again; the next `service` runs the process again | same | n/a | same as `mpsl_only` | n/a | same |
| SDC host callback | impossible (SDC not initialized) | possible only during `Ble.enable`, inside `sdc_enable` (unpublished either way): no action | in the foreground (from `service` or an SDC call): no action (the transport polls `sdc_hci_get`) | impossible | possible only during the failing `Ble.enable` (unpublished): no action | impossible (PRIMASK set) | n/a |
| SDC `rand_poll` | impossible (not registered) | possible during `Ble.enable` after step 5, inside `sdc_enable` (unpublished either way): as in `enabled` | in the foreground (from `service` or an SDC call such as an `sdc_hci_cmd_*` inside `send_command`): take from the pool, wait for missing bytes up to the deadline without calling `service`, reset past it | impossible | possible only during the failing `Ble.enable`, after step 5 (unpublished): as in `enabled` | impossible (PRIMASK set) | n/a |
| HFCLK callback | impossible (no request: `hfclk_request` refuses here, and `Ble.init` makes none) | in the foreground (from `service` or an MPSL call): no action (the requester polls `_src_is_running`) | same | impossible | same as `mpsl_only` | impossible (PRIMASK set) | n/a |
| RNG VALRDY | before `Ble.init`: impossible (line disabled). During it, from step 7: store the byte, or at full drop it and stop the RNG | store the byte, or at full drop it and stop the RNG | same | impossible (step 7 not reached) | same as `mpsl_only` | impossible (PRIMASK set) | `EVENTS_VALRDY` by the handler after reading `VALUE`, read back before returning; at start, before the interrupt is enabled and `TASKS_START` triggered |
| RNG interrupt with `EVENTS_VALRDY` clear (re-entry after a deferred clear) | before `Ble.init`: impossible. During it, from step 7: return, nothing stored | return, nothing stored | same | impossible | same as `mpsl_only` | impossible (PRIMASK set) | nothing to clear |
| RNG VALRDY while the foreground takes (between its `head` load and its `TASKS_START`) | n/a (no take: no `rand_poll`, and the provider refuses) | the handler sees the `tail` stored so far: before the store it may stop the RNG at full, and the take's `TASKS_START`, kept after the store by the barrier, restarts it; after the store it stores the byte | same | n/a | same as `mpsl_only` | n/a | same |
| RNG VALRDY latched after `TASKS_STOP` | during `Ble.init`, from step 7: as in `mpsl_only` | handled as any byte: stored if there is room, otherwise dropped with another stop | same | n/a | same as `mpsl_only` | impossible (PRIMASK set) | same |
| RTC1 compare and overflow (`hal.time`) | before `Ble.init`: impossible (not started). During it, from step 6: `period` increment, as today | `period` increment, as today | same | impossible (step 6 not reached) | same as `mpsl_only` | impossible (PRIMASK set) | by the handler, as today (`time.zig`) |
| RADIO, RTC0, TIMER0, POWER_CLOCK | before `Ble.init`: impossible (lines disabled). During it, from step 4 (RADIO once its line is enabled, unpublished): MPSL handlers; after a `MpslInit` error, until the lines are disabled, only if `mpsl_init` enabled a line (unpublished): MPSL handlers with MPSL uninitialized (unverified) | MPSL handlers | same | impossible (disabled and unpended) | MPSL handlers | impossible (PRIMASK set) | MPSL |
| ECB | before `Ble.init`: impossible (line disabled). During it, from step 4, and after a `MpslInit` error until the lines are disabled if enabled: reset | reset | reset | impossible (disabled and unpended) | reset | impossible (PRIMASK set) | n/a |
| MPSL assert | before `Ble.init`: impossible. During it, from step 4: reset | reset | reset | impossible (MPSL not running) | reset | n/a (already resetting) | n/a |
| SDC fault | impossible (SDC not initialized) | possible only during `Ble.enable`: reset | reset | impossible | reset | n/a (already resetting) | n/a |
| any routed handler or callback finding `owner` null | impossible by the order (`owner` is set at step 0, before any line is enabled); reset if it happens | same | same | same | same | impossible (PRIMASK set) | n/a |

Host: each packet's class (Host operation ownership, Packet classes). Validation runs before any
write; a skipped or ignored packet changes nothing (an ignored Disconnection Complete, and an
Encryption Change or Key Refresh Complete ignored for want of a Session, excepted, as their rows
say).

| Packet | Malformed (skipped) when | Ignored when | Unexpected (skipped) when | Otherwise |
| --- | --- | --- | --- | --- |
| Command Complete, Command Status (§7.7.14, §7.7.15) | shorter than its fixed part | never | its opcode is neither 0x0000, the slot's, nor in `lost`; a second reply while the slot is `replied` | credits set, then the opcode's cell in the table below |
| Number Of Completed Packets (§7.7.19) | its length disagrees with Num_Handles, or a count exceeds the packets outstanding for the current link | the entries for a handle that is not the current link (the other entries apply) | never | the current link's entry applied, then a flush |
| LE Connection Complete (§7.7.65.1), LE Enhanced Connection Complete (§7.7.65.10) | wrong length; with status 0: handle above 0x0EFF, role not 0 or 1, peer address type above 1 (legacy) or above 3 (enhanced) | never | a failure with no initiation; status 0x3C in any state | status 0, tracked: Correlation, then the handle is installed and, for a peripheral, `peripheral_connections` moves; status 0, untracked (a second link, a central completion matching no initiation, an orphaned initiation's): the handle queued in `untracked` and, for a peripheral, the counter moves; a failure with an initiation: the initiation's cell below |
| Disconnection Complete (§7.7.5) | wrong length | a handle that is not the current link; with status 0 and the handle in `untracked`, that entry is removed | never | status 0: Link end; non-zero: nothing |
| Encryption Change (§7.7.8), Encryption Key Refresh Complete (§7.7.39) | wrong length; Encryption_Enabled other than 0x00 or 0x01 | a handle that is not the current link; no Session, except that an unresolved security outcome for the link is discarded | never | the Session's `encryption_changed`; an unresolved security outcome for the link discarded |
| LE LTK Request (§7.7.65.5) | wrong length | a handle that is not the current link | the current link's role is central | the security command queued, or merged into the one queued; with no Session it is built as a Negative Reply |
| Hardware Error (§7.7.16) | a length other than one octet | never | never | fatal: returned from every wait |
| ACL data | header length disagrees with the packet; a continuation with no start; an SDU longer than the reassembly buffer. A start while reassembling is the one ACL case with a state change: the partial SDU is discarded as malformed and the new start begins the next SDU, so the receiver never sticks | a handle that is not the current link; a channel the host does not serve | an ATT response with no request pending | ATT, SMP or signaling handler |
| any other event or LE subevent | its own length check, for the events the host handles | an event code or LE subevent the host does not handle | never | as today |

Host: events × the command slot. Columns are the slot's phases and `lost`. The host column covers
every command the host owns: its untracked-link Disconnect, its Create Connection Cancel, its Set
Scan Enable off, and any command handed over at an early exit (LE Create Connection, `connect_*`'s
Cancel, a Set Scan Enable of `connect_named`, a Set Advertising Enable, a Reset handed over by
`initialize`, or any other foreground command).

| Event | `free` | `submitted`, foreground | `submitted`, security | `submitted`, host (any host-owned command) | `replied` | opcode in `lost` |
| --- | --- | --- | --- | --- | --- | --- |
| Command Complete or Status with the slot's opcode, Reset's excepted (its own row) | cannot occur: with the slot free there is no slot opcode, so the reply is classed by the rows below (lost, 0x0000, else unexpected) | stored: `replied` | slot `free`; status 0 consumed; non-zero owed as `CommandFailed`, undrained (no later event follows, §4.5), or merged into an owed outcome; discarded if the epoch is not the current link's | slot `free`, reply dropped whatever its status; LE Create Connection's status moves a host-owned initiation (non-zero: ended; 0: the Cancel stays owed; an initiation already ended does not move); the host's Cancel's makes it `orphaned`; a Set Scan Enable off's ends the scan, an on's keeps the off owed | unexpected: credits set, skipped | cannot occur: this column's opcode is not the slot's |
| the slot's reply ready when its deadline passes, with no pass between (the app did not poll), alone or behind other ready packets | cannot occur | the next passes' `receive`s reach it before a deadline step finds the deadline passed (only a `receive` that returns `Timeout` finds it passed): stored, as the row above; never `Timeout` | the next passes' `receive`s reach it first: as the row above; never `SecurityTimeout` | the next passes' `receive`s reach it first: as the row above, so a host-owned LE Create Connection's or Cancel's status still moves the initiation | cannot occur: the reply is already stored | cannot occur |
| Command Complete or Status with a lost opcode, Reset's excepted (its own row) | removed from `lost`, dropped | same | same | same | same | removed from `lost`, dropped |
| Command Complete or Status, opcode 0x0000 | credits set | credits set | credits set | credits set | credits set | credits set |
| reply deadline found passed by a pass's deadline step (Deadlines are judged after a receive) | no deadline runs (nothing submitted) | opcode to `lost`, slot `free`; the entry point returns `Timeout` (`connect_*` on LE Create Connection: `cancelling`) | opcode to `lost`, slot `free`; an LE Enable Encryption or LTK Request Reply may have run (an LTK Request Negative Reply: the row below): nothing owed if the encryption-event mark is set, otherwise `SecurityTimeout` owed, unresolved, or merged into an owed outcome; discarded on an epoch mismatch | opcode to `lost`, slot `free`; the command dropped; a host-owned LE Create Connection keeps the Cancel owed, the host's Cancel makes the initiation `orphaned`, a host-owned Set Scan Enable keeps the off owed | no deadline runs (the owner holds the reply) | the opcode stays in `lost` |
| reply deadline of an LTK Request Negative Reply (0x201B) found passed by a pass's deadline step | cannot occur: nothing submitted | cannot occur: only security submits it | opcode to `lost`, slot `free`; nothing owed, nothing merged into an outcome already owed, the command discarded: the peripheral holds no key whatever the controller did, and a refused key is notified only to the central's host (Vol 6 Part B §5.1.3.1) | cannot occur: only security submits it | cannot occur: only a foreground owner's reply is stored | the opcode stays in `lost` |
| Encryption Change or Encryption Key Refresh Complete, current link, valid (with no Session nothing reaches a Session, and an unresolved outcome is still discarded) | the Session's `encryption_changed`; an unresolved outcome for this link discarded (Outcome) | the Session's `encryption_changed`; slot unchanged | the Session's `encryption_changed`; the slot's encryption-event mark set, so the deadline owes nothing; slot kept until its reply or deadline | the Session's `encryption_changed`; slot unchanged | the Session's `encryption_changed`; slot unchanged | the Session's `encryption_changed`; an unresolved outcome for this link discarded |
| the foreground owner's early exit (Early exit) | nothing owned | owner the host: the reply dropped when it comes, the deadline still running; the opcode's own effect still applies | not the owner: unchanged | unchanged | slot `free`, reply dropped | unchanged |
| Disconnection Complete, status 0, current handle | Link end; slot unchanged | Link end; slot kept until reply or deadline | Link end; slot kept; the result is discarded when it comes (epoch) | Link end; slot kept | Link end; the owner still reads its reply | Link end; `lost` unchanged |
| Hardware Error, valid | returned by the pass, owed reports left owed | returned to the waiting entry point; slot kept | returned by the pass, owed reports left owed; slot kept | returned by the pass, owed reports left owed; slot kept | returned to the owner | returned by the pass, owed reports left owed |
| Command Complete for Reset (0x0C03): a controller reset when a Reset is in the slot or in `lost`; unexpected otherwise | no Reset in `lost`: unexpected, credits set, skipped; a Reset in `lost`: the last column | `initialize`'s own Reset: stored, `replied`, and a controller reset with nothing owed; another opcode in the slot: unexpected, skipped, unless a Reset is in `lost` (the last column) | unexpected, skipped, unless a Reset is in `lost` (the last column) | a Reset handed to the host by `initialize`'s early exit: slot `free`, a controller reset, `ControllerReset` owed, or returned by an entry point waiting in the pass that dispatched it, which delivers it; another opcode: unexpected, skipped, unless a Reset is in `lost` (the last column) | unexpected (a second reply to the slot's Reset, or no Reset sent), skipped, unless a Reset is in `lost` (the last column) | a lost Reset's late reply, whatever the slot's phase: a controller reset; `lost` emptied; the slot freed, its foreground owner, or the owner of a stored reply, returning `ControllerReset`, a security result discarded with the link; `ControllerReset` owed unless an entry point waiting in the pass that dispatched it returns it, which delivers it; dispatched while `initialize` waits to send its Reset, nothing is owed and `initialize` continues its own sequence, the controller having already reset. Reset itself is never sent while its own opcode is in `lost` |
| ignored packet | nothing | nothing, the wait goes on | nothing | nothing | nothing | nothing |
| malformed or unexpected packet | skipped; `poll` returns `InvalidPacket` | skipped, the wait goes on | skipped | skipped | skipped | skipped |

Host: events × link-bound operations. "Current" means the event names the current link's handle.

| Event | SMP PDU `queued` | L2CAP frame `queued` | `sending` | security command `queued` | security outcome `owed` | initiation `submitted`, `sent` or `cancelling` | initiation `orphaned` | untracked-link Disconnect `queued` | advertising change `submitted` | bond save `pending` |
| --- | --- | --- | --- | --- | --- | --- | --- | --- | --- | --- |
| Number Of Completed Packets, valid | sent by the next flush with credit | sent after `Session.queue` is empty | continued | unchanged | unchanged | unchanged | unchanged | unchanged | unchanged | unchanged |
| LE Connection Complete, central, status 0, initiation's peer, no link up | none queued (no link yet) | none queued | none in progress | none queued | none owed (no link yet) | `connect_*`'s, in any phase and whichever pass dispatches it (a command pass or the drain included): `connected`, handle installed, and a later Command Status 0 or Cancel reply leaves it `connected`; host-owned `cancelling`: ended, the link untracked, the owed Cancel dropped | ended; the link untracked | the handle appended if the initiation was host-owned or orphaned (full: not appended, `NoBuffer` after the other changes); otherwise unchanged | unchanged (a central link does not stop advertising) | none pending (no link yet) |
| LE Connection Complete, central, status 0, with a link up or matching no initiation | unchanged | unchanged | unchanged | unchanged | unchanged | with a link up and the initiation's peer: ended, `connect_*` returns `Busy` (host-owned: just ended); otherwise unchanged; the link untracked either way | the initiation's peer: ended; the link untracked | the handle appended (full: not appended, `NoBuffer` after the other changes) | unchanged | unchanged |
| LE Connection Complete, peripheral, status 0 | none queued if no link is up; with a link up: unchanged | same | same | same | same | unchanged; a central request is never satisfied | unchanged | with a link up: the handle appended (full: not appended, `NoBuffer` after the counter moves) | `peripheral_connections` moved: the race, even if the link ends in the drain or is untracked, `untracked` full or not | none pending if no link is up; with a link up: unchanged |
| LE Connection Complete, failure, not 0x3C | unchanged | unchanged | unchanged | unchanged | unchanged | ended, in whichever pass dispatches it: `submitted` or `sent`: `ConnectionFailed`, and a later Command Status, 0 or not, leaves it ended; `connect_*`'s `cancelling`, before or after the Cancel's reply: 0x02, `Timeout`, any other status, `ConnectionFailed`, and a later Cancel reply, 0 or 0x0C, moves nothing; host-owned `cancelling`: ended, the owed Cancel dropped | ended | unchanged | unchanged | unchanged |
| Command Status for LE Create Connection, whoever owns the slot | unchanged | unchanged | unchanged | unchanged | unchanged | `submitted`: 0, `sent`; non-zero, ended (`CommandFailed` after the drain). Host-owned `cancelling`: non-zero, ended and the Cancel no longer owed; 0, the Cancel stays owed. An initiation already ended by an earlier completion, connected or failed, does not move | unchanged | unchanged | unchanged | unchanged |
| reply to Create Connection Cancel | unchanged | unchanged | unchanged | unchanged | unchanged | `connect_*`'s: 0, wait for the 0x02 completion, the wait's bound judged after a receive; 0x0C, `connected` if this initiation is `connected` by the end of the drain, else ended (`Timeout`); an initiation a failure completion already ended keeps its result; the host's: `orphaned` | a Cancel reply that went to the host at `connect_*`'s early exit: dropped | unchanged | unchanged | unchanged |
| `connect_*`'s early exit (Early exit) | not link-bound: unchanged | unchanged | unchanged | unchanged | unchanged | `submitted`, `sent`, or `cancelling` before its Cancel is submitted: host-owned `cancelling`, the Cancel owed (in `submitted`, the host-owned reply still decides); Cancel submitted or answered: `orphaned` | unchanged | unchanged | unchanged | unchanged |
| early exit of `notify`, `write(…, true)` or an ATT exchange (Early exit) | unchanged | the call's own frame removed if its first fragment is not yet accepted; other frames kept. An ATT request already accepted marks the bearer timed out | continued: an accepted frame completes | unchanged | unchanged | unchanged | unchanged | unchanged | unchanged | unchanged: it waits for the next outer or procedure pass; a store error from a bond save in the call's own procedure pass is no early exit: it is owed as a final security outcome and the call carries on |
| early exit of an advertising command (Early exit) | unchanged | unchanged | unchanged | unchanged | unchanged | unchanged | unchanged | unchanged | ended; its command host-owned if still in the slot | unchanged |
| controller reset (Link end and reset) | dropped with the Session | dropped | dropped | dropped | discarded | ended; a waiting `connect_*` returns `ControllerReset`, which delivers the report | ended | cleared | ended; its call returns `ControllerReset`, which delivers the report | discarded unsaved with the Session |
| LE Connection Complete, failure, with no initiation, or status 0x3C | unexpected: unchanged | same | same | same | same | unexpected (0x3C): unchanged | unexpected (0x3C): unchanged | unchanged | unchanged | unchanged |
| Disconnection Complete, status 0, current handle | dropped with the Session | dropped | dropped | dropped | discarded | the initiation is not bound to the link: unchanged | unchanged | unchanged | unchanged | discarded unsaved with the Session |
| Disconnection Complete, status 0, handle in `untracked` | unchanged | unchanged | unchanged | unchanged | unchanged | unchanged | unchanged | that entry removed | unchanged | unchanged |
| Disconnection Complete, non-zero status | unchanged | unchanged | unchanged | unchanged | unchanged | unchanged | unchanged | unchanged | unchanged | unchanged |
| LE LTK Request, current peripheral link, nothing queued | unchanged | unchanged | unchanged | queued with the epoch and its Rand and EDIV check (built as Negative Reply with no Session, or with Rand or EDIV not all zero); submitted when the slot is free and a credit is in hand, an owed failure or not | unchanged: the reply still goes; a failure of it (a non-zero status, or a lost LTK Request Reply) merges into the owed outcome, which keeps its first error (an undrained one becomes final, an unresolved one stays unresolved); a Negative Reply, lost or ended unsent, merges nothing | unchanged | unchanged | unchanged | unchanged | unchanged |
| LE LTK Request, current peripheral link, one already queued | unchanged | unchanged | unchanged | merged: the queued command takes this request's Rand and EDIV check; the one reply, built at submission, answers both | unchanged | unchanged | unchanged | unchanged | unchanged | unchanged |
| LE LTK Request, current peripheral link, the previous reply `submitted` | unchanged | unchanged | unchanged | queued as the next | unchanged | unchanged | unchanged | unchanged | unchanged | unchanged |
| LE LTK Request, current central link | unexpected: unchanged | same | same | same | same | same | same | same | same | same |
| peer's Pairing DHKey Check at a central, check passing (dispatched in any pass, or replayed by the job unit after a job) | unchanged: the central queues no PDU until encryption | unchanged | continued | LE Enable Encryption queued with the epoch; submitted by an outer or procedure pass or `start_security` with the slot free, a credit in hand and no failure owed | unchanged; the new command waits for the report | unchanged | unchanged | unchanged | unchanged | unchanged |
| peer's Security Request at a central, Session `idle`, bonded with a key that meets the request | none queued: the Session moves to `complete` | unchanged | continued | LE Enable Encryption queued with the epoch, as the row above | unchanged; the new command waits for the report | unchanged | unchanged | unchanged | unchanged | unchanged |
| peer's Security Request at a central, Session `idle`, no bond or one that does not meet the request | Pairing Request queued (`Session.start`) | unchanged | continued | unchanged | unchanged | unchanged | unchanged | unchanged | unchanged | unchanged |
| Encryption Change, current, status 0 and Encryption_Enabled 0x01, or Key Refresh Complete status 0 | the Session goes on (key distribution may queue PDUs) | the security guard passes frames that now meet their permission | continued | unchanged | an unresolved outcome for this link: discarded, the event having resolved it; otherwise unchanged | unchanged | unchanged | unchanged | unchanged | unchanged; set later by the Session when key distribution completes with both sides bonding |
| Encryption Change, current, non-zero status or Encryption_Enabled 0x00, or Key Refresh Complete non-zero | the Session's failed-encryption path: all but Pairing Failed dropped | kept; the security guard rewrites or drops a protected frame at its first fragment | continued (a protected frame is one fragment, so none is in progress) | kept; built at submission from the failed Session: an LTK reply becomes Negative Reply, LE Enable Encryption ends with `SecurityFailed` | an unresolved outcome for this link: discarded, the event having resolved it (the Session's own path has run); otherwise unchanged | unchanged | unchanged | unchanged | unchanged | cleared unsaved by the failed-encryption path (`erase_secrets`) |
| SMP timeout (`Session.tick`) | dropped on transition to `timed_out` | kept | completed before the timeout takes effect | kept (it is the link's, not the procedure's); LE Enable Encryption built later ends with `SecurityFailed` | unchanged | no Session involved: unchanged | unchanged | unchanged | unchanged | none pending: a bond is pending only once the Session is `complete`, where no SMP timer runs |
| `send_acl` `Busy` or `Timeout` | head kept, credit restored | same | offset kept, credit restored | no ACL involved: unchanged | unchanged | unchanged | unchanged | unchanged | unchanged | unchanged |
| `send_acl` other error | head kept; transport failure returned | same | offset kept; returned | unchanged; returned by the pass | unchanged | unchanged | unchanged | unchanged | unchanged | unchanged; returned by the pass before its bond save |
| a pass's deadline step finds a bound passed (Deadlines are judged after a receive) | unchanged: the SMP timer is judged by `Session.tick` | unchanged (`notify` and `write(…, true)` past their deadline: their early-exit row) | continued | unchanged | unchanged: an unresolved outcome has no time bound, and only an encryption event for its link or the link's end ends it | `connect_*`'s `cancelling`, no completion within `procedure_timeout_ms` of its Cancel's status 0: `orphaned`, `Timeout` | unchanged | unchanged | unchanged | unchanged |
| Hardware Error, valid | kept; returned | kept; returned | kept; returned | kept; returned | kept, still owed; returned, the report not made | kept; returned | kept; returned | kept; returned | kept; returned | kept; returned by the pass before its bond save |
| ignored packet | unchanged | unchanged | unchanged | unchanged | unchanged | unchanged | unchanged | unchanged | unchanged | unchanged |
| malformed or unexpected packet | unchanged | unchanged | unchanged | unchanged | unchanged | unchanged | unchanged | unchanged | unchanged | unchanged |

Host: events × the scan of `connect_named` (Initiation, Scan of `connect_named`). The scan is not
bound to a link.

| Event | `on` (`connect_named`'s) | `off owed` (host-owned) | `off submitted` (host-owned) |
| --- | --- | --- | --- |
| Command Complete of `connect_named`'s own Set Scan Enable on | status 0: stays `on`, and `connect_named` waits for the advertisement; non-zero: `off owed`, host-owned, since scanning may already have been on (an extra off has no effect, §7.8.11), and `connect_named` returns `CommandFailed` after the drain | cannot occur: `connect_named` has returned; a reply it left in the slot is host-owned (row below) | cannot occur: the slot holds the host's off |
| Command Complete of `connect_named`'s own Set Scan Enable off | any status: ended (§7.8.11); non-zero: `CommandFailed` after the drain | cannot occur: `connect_named` has returned; a reply it left in the slot is host-owned (row below) | cannot occur: the slot holds the host's off |
| Command Complete of a Set Scan Enable that `connect_named` left in the slot (host-owned) | cannot occur: it is `connect_named`'s own while it waits | an on's, any status: the off stays owed; an off's: ended | cannot occur: one command in the slot |
| Command Complete of the host's off | cannot occur | cannot occur | any status: ended, reply dropped |
| `connect_named` returns with scanning possibly on (a non-zero reply to its on; its on or off left early: a reply deadline, a fatal or local error in its credit, slot or reply wait; a fatal error in the advertisement wait) | `off owed`, host-owned; a command left in the slot is host-owned | cannot occur: no scan is `connect_named`'s | cannot occur |
| `connect_named`'s deadline or a local error in the advertisement wait | the off sent as a foreground command before it returns; its reply ends the scan, an early exit of that off leaves `off owed` | cannot occur | cannot occur |
| a pass's deadline step finds the host's off past its reply deadline | cannot occur | cannot occur | 0x200C to `lost`; `off owed` |
| `service_security` with the slot free and a credit in hand, no security command and no owed Cancel able to go | not host work | neither 0x200C nor a Reset in `lost`: the off submitted, `off submitted`; either in `lost`: stays owed | not host work: the slot is taken |
| a late reply with 0x200C in `lost` | not this scan's: removed from `lost`, dropped | removed from `lost`, dropped; the off goes at the next `service_security` | cannot occur: the off is not sent while 0x200C is in `lost` |
| an app's `scan` call, or a new `connect_named` | cannot occur: entry points are not re-entrant | taken over: the owed off dropped, scanning that call's | the call waits for the slot as any foreground command; the off's reply ends the scan first |
| controller reset (Link end and reset) | ended (the controller enters standby, §7.3.2); `connect_named` returns `ControllerReset`, which delivers the report | ended | ended; the off's reply never comes |
| Disconnection Complete, any | unchanged: not link-bound | unchanged | unchanged |
| Hardware Error, valid | kept; returned, and `connect_named` hands the scan over as an early exit | kept; returned by the pass | kept; returned by the pass |
| ignored, malformed or unexpected packet | unchanged; the wait goes on | unchanged | unchanged |

### 4. Entry points × phases

| Call | `uninitialized` | `mpsl_only` | `enabled` | `init_failed` | `failed` | `faulted` |
| --- | --- | --- | --- | --- | --- | --- |
| `Ble.init` | run; `AlreadyInitialized` when another handle is the owner | `AlreadyInitialized` (second owner) | same | same | same | unreachable |
| `Ble.enable` | `NotInitialized` | run | `AlreadyEnabled` | `Failed` | `Failed` | unreachable |
| `transport()` | run: returns the interface; each call below checks the phase | same | same | same | same | unreachable |
| `transport.now` (the clock, `hal.time`) | panic (precondition, as `hal.time`) | run | run | panic (the RTC never started) | run | unreachable |
| `transport.send_command` | `NotEnabled` | `NotEnabled` | run; `Busy` if `reply` is full | `NotEnabled` | `NotEnabled` | unreachable |
| `transport.send_acl` | `NotEnabled` | `NotEnabled` | run | `NotEnabled` | `NotEnabled` | unreachable |
| `transport.receive` | `NotEnabled` | `NotEnabled` | run (services MPSL while waiting) | `NotEnabled` | `NotEnabled` | unreachable |
| `service` | no-op | run | run | no-op | run | unreachable |
| `low_priority_stats` | zeros, without reading the clock | run (counts an outstanding pend with its age so far) | same | zeros, without reading the clock (the RTC never started) | same as `mpsl_only` | unreachable |
| `hfclk_request`, `hfclk_release` | `NotInitialized` | run | run | `NotInitialized` | run | unreachable |
| `hal.time` (any call) | panic (precondition) | run | run | panic (the RTC never started) | run | unreachable |
| `temperature` | `NotInitialized` | run | run | `NotInitialized` | run | unreachable |
| provider `random_fn`, `start_fn(.key_pair)` | `CryptoFailed` (no entropy pool) | run; `random_fn` returns `CryptoFailed` past the entropy deadline | same | `CryptoFailed` (no entropy pool) | same as `mpsl_only` | unreachable |
| provider `step_fn` on a key-pair job | unreachable (its start failed) | run: one unit; `CryptoFailed` past the draw deadline or after a second rejected candidate | same | unreachable | same as `mpsl_only` | unreachable |
| provider `start_fn(.dh)`, `step_fn` on a DH job, `cancel_fn` | run (needs no entropy) | run | run | run | run | unreachable |
| provider `encrypt_fn` | `CryptoFailed` (MPSL not initialized) | run: one ECB block through MPSL | same | `CryptoFailed` (MPSL not initialized) | same as `mpsl_only` | unreachable |
| any of these from an interrupt handler | contract violation; unchecked | same | same | same | same | same |

The `faulted` column is unreachable because `faulted` is not a phase any call can observe: once
interrupts are disabled, only the library or the glue's reset path runs, and neither calls an
entry point before the reset.

The `uninitialized` and `init_failed` columns have host tests that call every entry point in that
phase. The `hal.time` and `transport.now` cells are tested through `time_ready`, whose false result
is the panic; a host test cannot catch a `@panic`, so the panic call itself is not host-tested. A
host created on the nRF transport before `Ble.init` therefore panics on its first timed call; the
app calls `Ble.init` first.

Session jobs: the Session's two job states against everything that can reach them, for both
providers. The C6 provider's jobs end in their first step, so on the C6 a job state lasts one
`poll` pass.

| Input | `key_pair` | `dhkey` |
| --- | --- | --- |
| `Host.poll` step | `step_fn`: one unit; on the result, the state `.public_key` (an initiator first calls `Session.public_key()`, queueing its Pairing Public Key; a responder replays the held Public Key, if any) | `step_fn`: one unit; on the result, the nonce, a responder's `Session.public_key()`, `confirm` and what follows, then the held PDU's replay |
| `step_fn` error | abort: Pairing Failed, Unspecified Reason; the pairing ends with `CryptoFailed`. The provider has already dropped the job, so `abort`'s `erase_secrets` calls `cancel_fn` on no job, a no-op | abort: Pairing Failed, Invalid Parameters (an identity result); `cancel_fn` as in `key_pair` |
| a well-formed SMP PDU other than Pairing Failed and, at the central, Security Request | the first is held; a second aborts with Unspecified Reason | same |
| a PDU that fails `receive_pdu`'s length or opcode check | not held: abort with Invalid Parameters (wrong length) or Command Not Supported (unknown opcode), as in any active state (`smp.zig:receive_pdu`) | same |
| Pairing Failed from the peer | `failed`; `erase_secrets` cancels the job | same |
| Security Request at the central | ignored, as in any state after `start` | same |
| SMP timeout | `timed_out`; `erase_secrets` cancels the job | same |
| disconnection | `erase_secrets` cancels the job | same |
| `start_security` | `Busy` | same |
| `secure` | joins the pairing: outer passes, one unit each, until its result (Entry points, security work) | same |
| `configure_security` | `Busy` (connected, today's rule) | same |

Host entry points × the command slot (Host operation ownership). Entry points are not re-entrant:
the `submitted`, foreground and `replied` columns are reached only from a callback (an
advertisement or ATT diagnostic callback) running inside another entry point's pass.

| Call | `free` | `submitted`, security or host | `submitted`, foreground, or `replied` | its own opcode, or a Reset, in `lost` | a controller reset dispatched in its wait | early exit (fatal or local error, deadline, link end): what it owns goes to the host |
| --- | --- | --- | --- | --- | --- | --- |
| `Host.poll` (outer pass) | run: `Session.tick`, job unit, `service_security` (submits a queued security command that may go, or else host work, with a credit: an owed Cancel, then an owed Set Scan Enable off, then the head of `untracked`), flush, receive (a zero timeout while a job remains), dispatch, flush, the deadline step, the bond save; then returns the first fatal or local error from its own steps, owed reports left owed; else a pending `ControllerReset`; else an undrained or final security outcome (after the drain for an undrained `CommandFailed`); else `InvalidPacket` for a skipped packet, or `Timeout` when idle | same, without submitting | `Busy` from a callback | sends no foreground command: its security command meeting its opcode or a Reset in `lost` ends with a final `SecurityTimeout`, which this pass reports (an LTK Request Negative Reply ends silently); host work meets it as `lost` says: an owed off stays owed, an untracked-link Disconnect is dropped, an owed Cancel makes the initiation `orphaned` | reported by this pass, before any security outcome, unless its own steps returned a fatal or local error (then it stays owed) | owns nothing across passes; an outcome whose drain an error ended stays owed and undrained, and the error is returned |
| procedure pass (inside `notify`, `write(…, true)`, an ATT exchange, `connect_*`'s waits for an advertisement, a completion or a host-owned initiation's end, `disconnect`'s wait for Disconnection Complete) | run: as an outer pass (a zero receive timeout while a job remains), the bond save included, but with no report: an owed outcome or controller reset stays owed, with no drain; a store error from the bond save is owed as a final security outcome and the wait goes on; skipped packets do not end the wait | same, without submitting | it is that entry point's own wait, which holds no command | as `Host.poll`, the outcome left owed | its entry point returns `ControllerReset`, which delivers the report | owns nothing itself; its entry point's row applies (`disconnect`'s wait owns nothing: the link ends at its own event) |
| command pass (inside a command's credit, slot, `lost` or reply wait, `initialize` included) | run: `Session.tick`, flush, receive, dispatch (SMP PDUs still reach the Session), flush, the deadline step; no job unit, no submission, no bond save | same | it is that command's own wait | the wait for its opcode, or a Reset, to leave `lost` is a command pass; `Busy` at its deadline (the foreground command's row) | its command returns `ControllerReset`, which delivers the report; `initialize`'s own awaited Reset is its reply, and a lost Reset's late reply in its wait for Reset to leave `lost` lets it continue its sequence, nothing owed either way | its command's row applies |
| `start_security` | run one step (Entry points, security work, below) | same; a security command it queues waits for the slot | `Busy` from a callback | its LE Enable Encryption ends with a final `SecurityTimeout`, returned at once | cannot occur: it receives nothing | owns nothing: what it queued stays with the Session and the host; a transport failure from its flush is returned |
| `secure` | `start_security`, or join pending work, then outer passes until the result, success judged after the pass's bond save | same | `Busy` from a callback | as `start_security` | `ControllerReset`, which delivers the report | owns nothing: the work stays with the Session and the host (Entry points, security work); a fatal or local error, a bond store error included, is returned as itself |
| a foreground command (`scan`, `advertise*`, `configure_advertising`, `set_advertising_*`, `disconnect`'s Disconnect) | wait for a credit in command passes, then submit and wait for the reply in command passes; `Timeout` at its deadline, judged after a receive, unsent or lost | wait in command passes for the slot; the security or host reply is routed, never returned here; `Timeout` at its deadline, unsent | `Busy` | command passes until its opcode, or the Reset, leaves `lost` (a late reply, or a controller reset), then as `free`; still in `lost` at its deadline: `Busy`, unsent | `ControllerReset`, unsent or its reply dropped with the slot freed, which delivers the report | `waiting`: unsent, nothing owned; slot `submitted`: owner the host, its reply dropped, its deadline still running; slot `replied`: `free`, reply dropped; in the drain: no slot held |
| `initialize` (Reset first) | as a foreground command | same | `Busy` | Reset in `lost`: as a foreground command, `Busy` at its deadline; the lost Reset's late Command Complete in that wait is a controller reset that empties `lost`, and `initialize` continues its sequence (next column); another opcode in `lost` does not hold Reset | before its Reset is sent (a lost Reset's late reply): the controller has already reset, so it continues its own sequence as after its own Reset's reply, nothing owed, never `ControllerReset`; its own awaited Reset's Command Complete: its reply, nothing owed, and it goes on | as a foreground command; a Reset handed to the host is a controller reset when its Command Complete comes, with `ControllerReset` owed |
| `connect_*` (LE Create Connection) | `initiation` set (`submitted`), then as a foreground command; then procedure passes until the completion or its deadline. While the host owns an initiation (host-owned `cancelling` or `orphaned`): first procedure passes until it ends, then as above with the remaining budget (one deadline per call: `timeout_ms` from the call, carried over when the initiation ends); still held at that deadline: `Busy`, nothing sent. `connect_named` takes over a host-owned scan (Scan of `connect_named`) | same | `Busy` | 0x200D or a Reset in `lost`: as a foreground command, no initiation until it is sent; still in `lost` at its deadline: `Busy`, unsent, no initiation | `ControllerReset`, the initiation and any scan ended, which delivers the report | initiation in `submitted` or `sent`: host-owned `cancelling`, the Cancel owed (in `submitted` the host-owned reply still decides); `connected`: nothing to hand over; `connect_named` with scanning possibly on: the scan host-owned, the off owed (a deadline or local error in the advertisement wait sends the off first, as a foreground command) |
| `connect_*` cancel path (reply deadline of LE Create Connection, or `connect_*`'s deadline) | Create Connection Cancel as a foreground command; status 0: procedure passes until the 0x02 completion, then `Timeout`; 0x0C: the drain, then `connected` if this initiation is `connected` by its end, whichever pass dispatched the completion, else `Timeout`; a failure completion first: its result; Cancel lost or no completion (judged after a receive): `orphaned`, `Timeout` | same | `Busy` | 0x200E or a Reset in `lost`: unsent, with no wait, since `connect_*`'s own deadline has already passed; the initiation becomes `orphaned`, `Timeout` | `ControllerReset`, the initiation ended, which delivers the report | Cancel not yet submitted: host-owned `cancelling`, the Cancel owed; submitted or answered (the 0x0C drain included, unless `connected` by then): `orphaned`, a reply still to come dropped by the host |
| `stop_advertising`, `resume_advertising` | snapshot `peripheral_connections`, submit, then Correlation's race rule | same | `Busy` | as a foreground command: command passes until the opcode leaves `lost`, `Busy`, unsent, at its deadline | `ControllerReset`, the advertising change ended, which delivers the report | the advertising change ends; its command, if still in the slot, host-owned |
| `notify` | wait in procedure passes for an unreserved `Host.tx` slot, queue the notification, then procedure passes until its first fragment is accepted (`true`); `false` if the link, subscription or permission ends first; past `procedure_timeout_ms`, judged after a receive, the frame is removed if still queued and `Timeout` is returned | same | `Busy` from a callback | sends no command | `ControllerReset`, the link and its frame dropped, which delivers the report | its frame removed if its first fragment is not yet accepted, on every return but `true`; an accepted frame completes |
| `write(…, true)` (Write Without Response) | as `notify`: wait for an unreserved slot, queue the Write Command, procedure passes until its first fragment is accepted; `Disconnected` if the link ends first; past `procedure_timeout_ms`, judged after a receive, the frame is removed if still queued and `Timeout` is returned | same | `Busy` from a callback | sends no command | `ControllerReset`, the link and its frame dropped, which delivers the report | as `notify` |
| `tick` (peripheral notifications) | queue the notification and flush once; never waits; with no unreserved slot, skip it and leave `last_notify_ms`, so the next call retries | same | same | sends no command | cannot occur: it receives nothing | owns nothing after it returns: a queued notification keeps its own terminals; a transport failure from its flush is returned |
| ATT exchange (`read`, `write`, `discover`, `subscribe`) | queue the request (`NoBuffer`, unsent, with no unreserved slot), procedure passes until the response; Error Responses must match the pending opcode, a permitted error code and the code-specific handle required by Core v6.2 Vol 3 Part F §3.3 and §3.4 | same | `Busy` from a callback | sends no command | `ControllerReset`, the link and the request ended, which delivers the report | request not yet accepted: removed, the bearer usable; accepted and unanswered: the bearer timed out until the link's end, the late response unexpected; response recorded: return it and retain any unrelated frame whose send failed for a later flush |

Host entry points × security work. A Session exists only with a link, `configure_security`, and a
peer that is not a resolved identity (Correlation). "Pending" is the initial request queued, a
pairing in progress, a security command queued or submitted, or an undrained `CommandFailed` or
unresolved `SecurityTimeout` owed. A final failing outcome owed is reported first, before any
column applies: `start_security` and `secure` return it (once). An undrained `CommandFailed` is
reported only at the end of an outer pass, after its drain: by `Host.poll`, or by `secure`'s wait.
An unresolved `SecurityTimeout` is never reported and has no time bound: only an encryption event
for its link or the link's end discards it (Outcome). Only a lost LE Enable Encryption or LTK
Request Reply is unresolved; an LTK Request Negative Reply, lost or ended unsent, owes nothing, so
it never puts a call in the last column.

| Call | no Session | `idle`, nothing pending | initial request `queued` | pairing in progress (request submitted, job, exchange) | security command `queued` or `submitted` | `complete`, not encrypted (bonded central before Encryption Change, or pairing done and Encryption Change not yet in) | `complete`, encrypted | `failed` | `timed_out`, or its expiry recorded while a started PDU drains (`Session.timed_out`) | a failing outcome owed |
| --- | --- | --- | --- | --- | --- | --- | --- | --- | --- | --- |
| `start_security` | `Unsupported` | central bonded: queue LE Enable Encryption; otherwise `Session.start` queues the request; then one non-blocking step (tick, `service_security`, flush); success | `Busy` | `Busy` | `Busy` | `Busy` (its encryption is pending) | success | `Busy` (one pairing per connection, as today) | `Timeout` | final: that outcome's error, cleared; undrained or unresolved (a lost LE Enable Encryption or LTK Request Reply): `Busy`, nothing started, the outcome left for an outer pass or its resolution |
| `secure` | `Unsupported` | as `start_security`, then outer passes until encrypted (success, judged after the pass's bond save), Pairing Failed (`SecurityFailed`), `timed_out` (`Timeout`), an owed outcome's error, the link's end (`Disconnected`), a controller reset (`ControllerReset`), a fatal or local error (that error, a bond store error included), or its 30 s deadline outside a procedure, judged after a receive (`Timeout`, or `SecurityTimeout` with an unresolved outcome owed, left owed) | joins: outer passes as in `idle`, starting nothing | joins | joins | joins: outer passes until Encryption Change or the 30 s deadline | success | `Busy` (nothing pending to join; one pairing per connection, as today) | `Timeout` | final: that outcome's error, cleared; undrained: joins, and its first outer pass drains and returns it; unresolved (a lost LE Enable Encryption or LTK Request Reply): joins, until an encryption event resolves it (the Session's result), the link ends (`Disconnected`), or `secure`'s own 30 s deadline from the call returns `SecurityTimeout` with the outcome left owed, whichever comes first |
| `Host.poll` | an LTK Request's Negative Reply submitted as security work, a failure owed or not | as the slot table; at a bonded central, a peer Security Request queues LE Enable Encryption | flush sends it when a credit is in hand | the job unit, flush and dispatch; at a central, the pass whose dispatch or job unit passes the DHKey check queues LE Enable Encryption | builds and submits a queued command with the slot free and a credit in hand (LE Enable Encryption also with no failure owed) | as the slot table; a bond pending once key distribution completes is saved by this pass's bond save | as the slot table; a pending bond save attempted, its store error returned | as the slot table | as the slot table | undrained or final: returned at the end of the pass, after the drain for an undrained `CommandFailed`, unless the pass returns a fatal or local error or an owed `ControllerReset` first; unresolved: not returned; LTK replies and host work still go out while one is owed |
| `remove_bond` | `Unsupported` without a store; otherwise removes the stored bond | removes it; the Session's `bonded` clears when the store no longer holds the peer, or when the reload after a successful removal fails (AES errors) | same | same; the pairing goes on | removes it; a queued LE Enable Encryption is then built without a key and ends with `SecurityFailed`; a submitted one, or an LTK reply already submitted, completes with the key it carried | removes it; the link's encryption, once on, stays | same | same | same | unchanged: the outcome stays owed |
| `disconnect` | as a foreground command | same | same; the queued request ends with the link | same | same; a queued command ends with the link, a submitted one keeps the slot and its reply is never `disconnect`'s | same | same | same | same | same; the owed outcome is discarded with the link |
| early exit of `start_security` or `secure` (fatal or local error, or `secure`'s deadline; at the link's end, `secure` returns `Disconnected` and all of this ends with the link) | nothing started, nothing owned | what `start_security` queued stays with the Session (the request) or the host (LE Enable Encryption) | stays in `Session.queue` | the pairing goes on in later passes | stays queued or submitted, owned by the host | Encryption Change still reaches the Session; a pending bond save waits for the next outer or procedure pass | cannot occur: success returns at once | cannot occur: `Busy` returns at once | cannot occur: `Timeout` returns at once | stays owed in its state; a drain ended early leaves it undrained |
| a controller reset dispatched in `secure`'s wait (Link end and reset; `start_security` receives nothing, so never meets one) | cannot occur: `Unsupported` returns at once | the Session dropped; `ControllerReset`, which delivers the report | same | same | same; the slot freed, the command's reply never comes | same | cannot occur: success returns at once | cannot occur: `Busy` returns at once | cannot occur: `Timeout` returns at once | discarded; `ControllerReset`, which delivers the report |

### 5. Timing budget

A P-256 unit and both entropy wait rows are blocks of `service` and of every other foreground
poller; a whole P-256 job is not.

| Quantity | Value | Source | Used in |
| --- | --- | --- | --- |
| `service` latency after SWI5 | target 2 ms; hard limit "a few 100 ms" | `mpsl.rst`; `mpsl.h` | slice budget; the pairing gate's longest-gap check |
| Foreground copy and fill overhead | A word-wise bench build brought the longest SWI5-to-service gap below the pairing gate limit in both roles and shortened the worst P-256 step | Bench comparison on the XIAO nRF52840 Sense in ReleaseSmall | Foreground time per host pass |
| `hal.time` reading quantum | 32 µs: one RTC1 tick (1/32768 s, about 30.5 µs) plus the 1 µs floor of the tick-to-µs conversion (`time.zig:get_time_since_boot`). A difference of two readings can fall short of the true interval by up to this much, and a deadline can expire this much early | `time.zig`; [`DRIVER_DESIGN.md`](../../DRIVER_DESIGN.md) §5 | every check below that compares a reading with a limit: an upper limit L is checked as a reading of at most L − 32 µs, a lower limit as at least L + 32 µs; deadlines carry a margin far above it |
| P-256 key pair / DH as one call | about 241 ms / 248 ms, worst over all of the self-test's repeats; key generation and DH as `std` runs them in one call, excluding the entropy wait (the pool is filled before each timed call), with MPSL not running | `selftest_p256`, XIAO nRF52840 Sense, ReleaseSmall, timed with `hal.time` | why P-256 is sliced |
| Slice budget | 1 ms per `step_fn` call (one unit): half the 2 ms target; checked as a reading of at most 1 ms − 32 µs | design choice from the `service` row | unit sizes; the gate's longest-step check |
| AES-128 block | software (`std.crypto`): about 1 ms per block with MPSL off or running, f5 about 11 ms, f4, f6 and g2 about 5 ms each; ECB through `mpsl_ecb_block_encrypt_extended`, MPSL running: one block reads at most 31 µs, twelve back to back 153 µs. The most one Session entry call runs is 31 blocks (a Numeric Comparison initiator's f4 check and g2, then f5 and f6 on an at-once IO answer), about 0.40 ms at the twelve-block rate; a bond `Store` call runs at most 8 (`load`, `remove`) or 16 (`save`) `ah` blocks with eight records | bench diagnostics on the XIAO nRF52840 Sense, ReleaseSmall, timed with `hal.time`: a `selftest_p256` build with an added timing line (software, MPSL off), a `selftest_ble` build with an added ECB timing line (ECB, and one software block for comparison, MPSL running); block counts from `smp.zig:process` and `smp_bond.zig:matches` | why AES runs on the hardware; the slice budget; the gate's `encrypt_fn` report |
| Units per job | key pair 414 (415 after a rejected candidate), plus any draw steps that found too few bytes, which end by the draw deadline; DH 434 (unit table) | `p256_job.zig`; the scalar has 64 four-bit windows | the SMP timer row |
| Worst time per unit kind, MPSL off, before the addition split | key-pair job: `draw` 61 µs, `add` 794, `dbl` 641, `invert` 489, `encode` 152; DH job: `table` 763 µs, `add` 824, `dbl` 641, `invert` 489, `encode` 153. Readings; the worst unit's true time was at most 856 µs, 144 µs inside the budget | `selftest_p256`, same board and build, worst over all repeats | slice budget before the split |
| Worst time per unit kind, in the gate | reported per unit kind by the gate's wrapper; includes MPSL's preempting handlers, whose time per connection event is unpublished (unverified) | gate report | the split rule: a kind whose worst gate step reads above 1 ms − 32 µs is split |
| Job run time back to back, MPSL off, before the addition split | key pair about 226 ms, DH about 235 ms: the self-test's wall time from a job's first unit to its last, two `hal.time` reads per unit included, averaged for each job kind | `selftest_p256` | SMP timer (back-to-back polling before the split) |
| Job wall time | the back-to-back run time plus the poll passes between units; the passes are unmeasured, and the gate reports each job's wall time | gate report | none (no deadline depends on it beyond the SMP timer) |
| SMP timer | 30 s per procedure; reset when a side queues an SMP command (here: when the transport accepts it, SMP submission time row), and on reception only for Security Request and Pairing Request (and, should, Keypress Notification). With both sides on this host, the longest stretch in which a side queues nothing is the initiator's, at most 1283 units (the responder's key pair and DH, then its own DH); the responder's is at most 849 of its own units. Draw steps that found too few bytes add at most the 63.5 ms draw deadline plus one pass per key-pair job. User time (a passkey still being entered) adds to the stretch | Core v6.2 Vol 3 Part H §3.4 | the app's `poll` passes at most 13 ms apart while pairing: 1283 units in about 16.7 s, leaving about 13.2 s for user time after the short-draw allowance |
| Gate thresholds | gap: reading at most 2 ms − 32 µs; step: at most 1 ms − 32 µs; control's gap: at least 100 ms + 32 µs; the gaps are each repetition's longest over its window, LE Connection Complete to the app's own `disconnect` (or to the reported Disconnection Complete, if the link drops first) | the quantum row | pairing gate |
| Gate connection interval | 7.5 ms, the shortest baseline (BCV) value; Shorter Connection Intervals not enabled | Core v6.2 Vol 6 Part B §4.5.1, §4.6.50; `sdc.h` | pairing gate |
| Gate supervision timeout | 100 ms, the minimum; must exceed (1 + latency) × interval × 2 | Core v6.2 Vol 6 Part B §4.5.2 | pairing gate; `ConnectionParameters` check |
| Gate repetitions | ten pairings per run, plus one control repetition (the whole job in one `step_fn`), outside the ten's checks. For either kind, a 0x3E before any SMP traffic is reported as void and replaced, up to three times per run | Core v6.2 Vol 6 Part B §4.5.2 (establishment loss); replacement limit is a design choice | pairing gate |
| Gate hold before `disconnect` | 200 ms after encryption, two supervision timeouts, still polling | design choice from the supervision timeout row | pairing gate: a link lost late in the pairing shows before the app's own Disconnect |
| Drain before `CommandFailed` | until a `receive` returns `Timeout`, so a transport that never goes idle holds it open (the Deadline judgment row); malformed and unexpected packets do not end it, fatal and local errors do | `host.zig` | Reply slot; for a security command, run at the end of an outer pass (`poll` or a pass of `secure`'s wait) before its report, never by `start_security` |
| Command reply deadline | `procedure_timeout_ms` from submission, whoever owns the slot, a command handed to the host at an early exit included; judged only by a pass's deadline step, after its `receive`, so a reply ready when it passes is dispatched first; past it the opcode goes to `lost`, and a lost LE Create Connection is cancelled | design choice: the host's existing procedure bound; Zephyr waits 10 s and then treats the transport as broken (`hci_core.c`) | the command slot; Initiation; Early exit |
| Deadline judgment | a deadline is found passed only after a `receive` that began at or after it and returned `Timeout`; a transport that never goes idle delays the judgment until it does, the accepted limit, which the hardware runs cover; the SMP timer is judged by `Session.tick` | design choice: a ready reply or completion always wins over its deadline, whatever the gap between the app's calls and whatever is queued ahead of it | every host deadline below; Deadlines are judged after a receive |
| Receive timeout of a pass | `Host.poll`: the app's timeout; a procedure pass or a pass of `secure`'s wait: the time left to the earliest deadline the wait watches, a command pass to its command's, at most `procedure_timeout_ms`; zero in an outer or procedure pass while the Session has a job, at most `io_poll_ms` (20 ms) while an IO answer is outstanding; zero once a watched deadline has passed, and always in the drain | `host.zig` (`poll_once`, `io_poll_ms`) | Passes, Receive timeout; Deadlines are judged after a receive; the SMP timer row |
| Host-owned Create Connection Cancel | submitted by the first outer or procedure pass, or `start_security`, with the slot free and a credit in hand; then its reply or reply deadline, judged after a receive, after which the initiation is `orphaned` | design choice | Initiation after an early exit |
| `connect_*` while the host owns an initiation | procedure passes until that initiation ends, then its own work with the budget that remains; one deadline per call, the call's `timeout_ms` measured from the call, carried over when the initiation ends and the call goes on; still held at that deadline: `Busy`, nothing sent | design choice: one initiation at a time, since Vol 4 Part E §7.8.12 lists Command Disallowed when "Another HCI_LE_Create_Connection command is pending in the Controller" | `connect_*` |
| Host-owned Set Scan Enable off | submitted by the first outer or procedure pass, or `start_security`, with the slot free, a credit in hand, no security command or owed Cancel able to go, and neither 0x200C nor a Reset in `lost`; then its reply or reply deadline (owed again) | design choice; Vol 4 Part E §7.8.11 | Scan of `connect_named` |
| Cancel's completion | `procedure_timeout_ms` after Create Connection Cancel's status 0, judged after a receive; past it the initiation is `orphaned` | design choice, as the base host's cancel wait (`host.zig:connect_address`) | `connect_*` cancel path |
| Job stall in a command wait | at most the command's credit or slot wait and its reply wait, `procedure_timeout_ms` each, and on a non-zero status the drain, which ends at the first idle `receive`; a transport that never goes idle extends each (the Deadline judgment row); on the nRF the reply is ready at the next `receive`, so the reply wait is one pass. It counts against the SMP timer's margin like user time | Passes | SMP timer row; why procedure passes run units |
| Foreground wait for the slot and a credit | `procedure_timeout_ms` from the call, judged after a receive; past it `Timeout`, unsent | `host.zig` | foreground commands while security owns the slot or no credit is in hand |
| Foreground wait for its opcode, or a Reset, to leave `lost` | within the same `procedure_timeout_ms` from the call; still in `lost` past it: `Busy`, unsent | design choice | foreground commands, `initialize`'s Reset, `connect_*`'s LE Create Connection |
| Security command submission | the first outer or procedure pass, or `start_security`, with the slot free and a credit in hand; LE Enable Encryption also waits until no failing outcome is owed, an LTK reply never does; no deadline of its own: it ends at submission, at the link's end, or at once, unsent, when its opcode or a Reset is in `lost` (a final `SecurityTimeout`; an LTK Request Negative Reply silently) or LE Enable Encryption has no key | design choice; LTK replies: Vol 6 Part B §5.1.3.1, §5.2 | `service_security` |
| Unresolved `SecurityTimeout` | no time bound: an Encryption Change or Key Refresh Complete for the link of the lost LE Enable Encryption or LTK Request Reply discards it, and so does the link's end; never reported; `secure` returns `SecurityTimeout` at its own 30 s deadline with it still owed. An LTK Request Negative Reply, lost or ended unsent, owes nothing | the Link Layer either encrypts the link or ends it: the connection supervision timeout (Vol 6 Part B §4.5.2), and the procedure response timeout, at whose 40 s "the ACL connection is considered lost" (Vol 6 Part B §5.2). The command "may have run", and its HCI_Encryption_Change "shall occur" once encryption has started (Vol 4 Part E §7.8.24); a Negative Reply's refusal is notified only to the central's host (Vol 6 Part B §5.1.3.1) | Outcome; `secure` |
| `secure` deadline outside an SMP procedure | 30 s from the call while it waits on a security command, an unresolved outcome or Encryption Change with no procedure running, judged after a receive; past it `Timeout`, or `SecurityTimeout` with an unresolved outcome owed, which stays owed; the work left with the host. Inside a procedure the SMP timer bounds the wait | the base host's `secure` (`host.zig`) | `secure` |
| SMP submission time | check expiry before the first fragment; after the last fragment succeeds, apply observed expiry or renew from a fresh clock sample | Core v6.2 Vol 3 Part H §3.4. Accepted limit: a successful final-fragment call can cross the deadline and still renew it when expiry was not observed earlier | `Session.sent` |
| `notify` and `write(…, true)` wait | for an unreserved `Host.tx` slot and then until the frame's first fragment is accepted, at most `procedure_timeout_ms` from the call, judged after a receive; past it a frame still queued is removed and `Timeout` returned | `host.zig` (the base host's credit wait in `send_frame`) | `notify`, Write Without Response |
| Priority of RADIO, RTC0, TIMER0 | 0, unshared | `mpsl.h`, `mpsl.rst` | `Ble.init` |
| Priority of ECB | 0; vector resets | `mpsl.rst` (reserved list) | `Ble.init` |
| Priority of POWER_CLOCK and SWI5 | 6 (must be below 0) | `mpsl.rst` | `Ble.init` |
| Priority of all other lines | 2 | design choice; Zephyr's offset is the prior art | `Ble.init` |
| LFCLK accuracy limit | 500 ppm or better, or `sdc_init` fails | `sdc.h:sdc_init` | config check |
| XIAO LF source and accuracy | crystal; `accuracy_ppm = 250` | Zephyr's `xiao_ble` board files set no LF source (`boards/seeed/xiao_ble/`); that the Zephyr default is then the crystal (`CLOCK_CONTROL_NRF_K32SRC_XTAL`, `drivers/clock_control/Kconfig.nrf`) is unverified, as that file is not among the reviewed sources. 250 is `MPSL_DEFAULT_CLOCK_ACCURACY_PPM` (`mpsl_clock.h`) | board config; the first hardware run reads `LFCLKSTAT` and settles the source |
| RC boards | `rc_ctiv = 16`, `rc_temp_ctiv = 2`, `accuracy_ppm = 500`; `mpsl_calibration_timer_handle` every 4000 ms from `service` | `mpsl_clock.h` (`MPSL_RECOMMENDED_RC_CTIV`, `_TEMP_CTIV`, and its note: a 4 s interval, at least every 8 s for ±500 ppm) | board config |
| LFCLK running when `mpsl_init` returns | `skip_wait_lfclk_started = false` (default) | `mpsl_clock.h` | `hal.time` on RTC1 |
| HFXO ramp-up passed to MPSL | 1400 µs | `MPSL_CLOCK_HF_LATENCY_WORST_CASE` (`mpsl_clock.h`); NCS's `MPSL_HFCLK_LATENCY` default is the same | `mpsl_clock_hfclk_latency_set` |
| RNG rate | typical 120 µs per bias-corrected byte while running (t_RNG,BC), plus 128 µs once per start (t_RNG,START); no maximum published | nRF52840 PS v1.11 §6.21, as cited in `hal/radio/ieee802154.zig`; unverified here, as the product specification is not among the reviewed sources | pool refill rate; both entropy deadlines |
| Largest `rand_poll` request | 255 bytes (`uint8_t length`) | `sdc_soc.h` | sizes the worst case below |
| `rand_poll` wait | none when the pool holds the request; otherwise typical 128 µs + 120 µs per missing byte, about 31 ms for 255 bytes from an empty pool. The deadline is 16 × that typical figure for the missing bytes; past it the glue resets. At the 255-byte maximum that deadline is about 0.49 s, beyond the hard limit, so the pool is sized to cover the largest `rand_poll` request the self-test logs (Entropy pool, Size) | `sdc_soc.h`; the RNG row | entropy pool size; the self-test report |
| Provider draws | 4 bytes per passkey sample from `random_fn`, more only after a rejected sample; 32 per key-pair candidate, taken by the key-pair job's first step (a second candidate only after a rejected one, by a later step); 16 per nonce from `random_fn`, one per pairing, or one per round over Passkey Entry's 20 rounds, each round at least a Confirm and Random exchange on air | `smp.zig`; Core v6.2 Vol 3 Part H §2.3.5.6.3 | entropy pool size |
| Provider `random_fn` wait | none when the pool holds the draw; otherwise as the `rand_poll` row, about 2 ms for 16 bytes from an empty pool, deadline 16 × that typical figure; past it `CryptoFailed`. A block of `service` | the RNG row | `random_fn`; pairing errors |
| Key-pair job draw | no wait: a step that finds too few bytes in the pool returns at once and the job tries again on its next step; the deadline, 16 × (128 µs + 32 × 120 µs), about 63.5 ms, runs from the job's first step; past it `CryptoFailed` | the RNG row | the key-pair job; pairing errors |
| `mpsl_temperature_get` | about 50 µs | `mpsl_temp.h` | `temperature` |
| Longest PRIMASK section | unmeasured | open question | self-test report |

The synthesized LF source is not offered.

### 6. Spec rules

| Clause | Rule | Host test |
| --- | --- | --- |
| Core v6.2 Vol 4 Part E §5.4.1 | Command packet: opcode (2), length (1), parameters; length matches the packet | `hci_command: header length disagrees with the packet` |
| Vol 4 Part E §7 (per-command sections) | Fixed parameter size per command; a mismatch returns 0x12 without calling the SDC | `hci_command: wrong parameter length for every table opcode` |
| Vol 4 Part E §7.7.14 | Command Complete: credits, opcode, then status and return parameters | `hci_command: command complete layout per opcode` |
| Vol 4 Part E §7.7.15 | Commands completed by a later event get Command Status, never Command Complete | `hci_command: disconnect, create connection and enable encryption get command status` |
| Vol 4 Part E §7.7.15 | Unknown opcode: Command Status 0x01 | `hci_command: unknown opcode` |
| Vol 4 Part E §4.1.1 | No ACL data beyond the controller's buffer count | existing host credit tests, moved with the host |
| Vol 4 Part E §7.8.12, §7.8.18; Vol 6 Part B §4.5.2 | Connection parameters in range, minimum not above maximum, timeout larger than (1 + latency) × interval maximum × 2; otherwise refused unsent | `host: connection parameters outside the spec are refused`, `host: default connection parameters are unchanged` |
| Vol 6 Part B §1.3.2.1 | Static random address: top two bits 11; the rest not all 0 or all 1 | `identity: FICR address becomes a valid static address` |
| Vol 3 Part H §2.2 | SMP address inputs carry the address type used on air | `identity: random-static identity changes own-address fields and SMP inputs` |
| Vol 3 Part H §2.3.6 | A key pair serves one pairing attempt, successful or failed; never a second | `smp: each pairing starts its own key-pair job, for success, failure, timeout and disconnect` |
| Vol 3 Part H §2.3.5.6.1 | The debug key pair: the private key times the base point gives the published public key | `p256_job: debug key vector` |
| Vol 3 Part H §2.3.5.6.1 | A device not in debug mode never uses the debug private key | `crypto: the debug private key and zero are drawn again` |
| RFC 4493 §4 | AES-CMAC built on `encrypt_fn` (subkeys from the zero block, §2.3) gives the RFC's example MACs for every example length | `smp_crypto: AES-CMAC through the provider matches RFC 4493's examples` (deterministic provider) |
| Vol 3 Part H §2.2.2, §2.2.5–§2.2.9, Appendix D | f4, f5, f6, g2 and `ah`, each through the provider interface, give the Appendix D vectors | `smp_crypto: f4, f5, f6, g2 and ah through the provider match Appendix D` (deterministic provider) |
| FIPS-197 Appendix C.1; Vol 3 Part H Appendix D | Each port's `encrypt_fn` on its AES hardware gives FIPS-197 C.1's AES-128 ciphertext (big-endian key, block and result), and the provider gives Appendix D's `ah` and f5 vectors | `provider_aes_vectors` in `selftest_ble` (nRF, ECB through MPSL) and `selftest_ble_smp` (C6, `hal.aes.crypt`) |
| Vol 3 Part H §2.3.5.6.1 (the peer's public key) | A public key not on the curve fails the pairing | `crypto: an off-curve peer key fails the DH start`, `smp: an off-curve peer key aborts with Invalid Parameters` |
| Vol 3 Part H §3.4 | The SMP timer keeps running during a job; on expiry the procedure fails, and an outer pass ticks the Session before its job unit | `smp: an SMP timeout during a job cancels it and ends timed_out`, `host: an outer pass ticks the Session before its job unit, so an expired procedure runs no unit` |
| none (the job's correctness) | The sliced multiplication equals `std`'s | `p256_job: equals P256.mul for random and edge scalars`, `p256_job: every scalar runs the same unit sequence` |
| `smp.zig` design (one procedure per connection), not a spec rule; Vol 3 Part H §3.4 requires a new physical link only after an SMP timeout | One pairing per connection | `smp: a second Pairing Request on one connection is refused and starts no job` |
| Vol 3 Part H §3.4 (reset on queueing) | A successful final fragment renews the timer from the post-return clock if expiry has not already been observed | `host: each SMP PDU kind resets the timer at its submission`, `host: successful SMP final fragments renew from the post-return clock` |
| Vol 3 Part H §3.4 (reset on reception) | Only Security Request, Pairing Request and Keypress Notification reset the timer on reception | `smp: received pairing response, public key, confirm, random and DHKey check do not extend the timer` |
| Vol 3 Part H §3.4 (expiry) | Expiry prevents new SMP PDUs. An in-progress PDU completes before expiry takes effect and another frame can start; the caller sees the timeout at once | `host: SMP expiry immediately before the first fragment suppresses submission`, `host: expired SMP and ATT sends finish reassembly before another ACL start`, `host: secure and start_security report an expired SMP continuation that stays blocked` |
| Vol 3 Part H §3.6.1 | Keys go out in the specified order; identity distribution completes, and the bond is pending, only after both identity PDUs are submitted; the bond is saved once, by the bond save of the first outer or procedure pass after it is pending (never by a command pass); its store error is returned by an outer pass, and owed by a procedure pass as a final security outcome for the next outer pass or `secure`, the waiting call carrying on | `host: identity address information is never submitted before identity information`, `host: a failed identity information send keeps it queued and saves no bond`, `host: a bond pending during notify and ATT waits is saved by that wait's procedure pass, once`, `host: a peripheral looping only on notify that then disconnects keeps its bond`, `host: a bond store error is returned by the pass that saves, with an owed outcome left owed`, `host: a bond store error in a procedure pass of notify, write without response, an ATT exchange, connect and disconnect is owed as a final outcome, the call carries on, and the next poll or secure reports it once`, `host: a command pass never saves a pending bond`, `host: a link that ends before any outer or procedure pass discards its pending bond` |
| Vol 4 Part E §4.4 | Every Command Complete and Command Status sets the credit count, opcode 0x0000 included; no command, Reset included, is sent without a credit | `host: every command complete and status sets the credits`, `host: no command is sent without a credit` |
| Vol 4 Part E §4.5 | A non-zero Command Status ends the command: no completion event is awaited | `host: a failed status frees the slot and drains before its outcome` |
| Vol 4 Part E §4.3 | Disconnection Complete frees the link's unacknowledged ACL buffers: credits back to the buffer count, the link's frames dropped | `host: disconnection restores ACL credits and drops only the link's frames` |
| Vol 4 Part E §5.4.2 | One SDU's continuation fragments follow its start with no other frame between, across passes and transient send failures | `host: a frame's fragments stay contiguous across passes, Busy and Timeout` |
| Vol 4 Part E §7.3.2 | "The Host shall not send additional HCI commands before the HCI_Command_Complete event related to the HCI_Reset command has been received." While a Reset is in `lost`, that Command Complete has not come, so the host sends no command at all, host-owned work and Reset included: each command meets it as it would its own opcode in `lost`, and a foreground command, `initialize` included, waits for it to leave, then returns `Busy` at its deadline. A Command Complete for Reset with a Reset in the slot or in `lost` is a controller reset that ends every operation, a host-owned scan included ("the Controller will enter standby mode"), and empties `lost`, reported once as `ControllerReset` unless it is `initialize`'s awaited reply or a lost Reset's late reply in `initialize`'s wait to send Reset (the controller has already reset, so `initialize` continues its own sequence): by an entry point waiting in the pass that dispatches it, which returns it, or else by the next outer pass; with neither it is unexpected. That is the host's reading (Host operation ownership, `lost`), not the clause | `host: reset is sent past other lost opcodes and empties them`, `host: reset with a lost reset waits, then is busy, and a stale reset reply never completes a new one`, `host: while a reset is in lost no command is sent, host work included, and a foreground command returns Busy at its deadline`, `host: initialize meeting its lost reset's late reply continues its sequence and never returns ControllerReset`, `host: a lost reset's late command complete with the slot free, and with each other slot phase, ends every operation and poll reports ControllerReset once`, `host: a controller reset dispatched in a procedure or command wait is returned by that entry point and never again by poll`, `host: a reset handed to the host by initialize's early exit resets the host when its reply comes`, `host: a reset command complete with no reset in the slot or lost is skipped` |
| Vol 4 Part E §7.8.13 | Create Connection Cancel after a lost or overdue Create Connection, and from the host after `connect_*` leaves early; status 0 is followed by the completion with Unknown Connection Identifier (0x02); Command Disallowed (0x0C) means none was pending, and is success when this initiation is `connected` by the end of the drain, in either arrival order; a failure completion ends the initiation in any phase, and a later Command Status or Cancel reply moves nothing | `host: a lost create connection is cancelled and its late status dropped`, `host: connect left early in submitted, sent and cancelling cancels from the host and orphans the initiation`, `host: a host-owned create connection with a non-zero status needs no cancel`, `host: a lost cancel leaves the initiation orphaned and its late completion is disconnected`, `host: connect waits for a host-owned initiation to end, and is busy only at its deadline`, `host: connect that waited for a host-owned initiation keeps one deadline from the call for the rest of its work`, `host: a failure completion before the command status, and before and after the cancel's reply, ends the initiation with its result` |
| Vol 4 Part E §7.8.11 | "Disabling scanning when it is disabled has no effect": a Set Scan Enable off ends the scan whatever its status, and an extra off is harmless; a non-zero reply to any Set Scan Enable on, `connect_named`'s own or a host-owned one, leaves the off owed by the host, since scanning may already be on, and `connect_named` returns `CommandFailed`, while status 0 leaves it `on`; `connect_named` returning with scanning possibly on leaves the off owed by the host, sent once 0x200C is not in `lost`, dropped if an app's `scan` or a new `connect_named` takes the scan over | `host: connect_named left early turns scanning off`, `host: connect_named left early in its scan enable's reply wait leaves the off owed and the host sends it`, `host: a host-owned scan off past its deadline is owed again and sent after its late reply`, `host: scan after connect_named left early takes the scan over`, `host: a non-zero reply to connect_named's own scan enable on returns CommandFailed and leaves the off owed, and the host sends it`, `host: a non-zero reply to a host-owned scan enable on keeps the off owed, and the host sends it` |
| Vol 4 Part E §7.7.65.5, §7.8.25, §7.8.26; Vol 3 Part H §2.4.4 | LE LTK Request is answered on the current peripheral link: LTK Request Reply only when its Rand and EDIV are all zero and the Session holds the link's key, otherwise a Negative Reply; on a central link it is unexpected; a second request while one is queued is merged, and the later request's Rand and EDIV decide | `host: an LTK request with no Session gets a negative reply and its failure reaches poll`, `host: an LTK request with non-zero Rand or EDIV gets a negative reply`, `host: an LTK request on a central link is skipped`, `host: a second LTK request merges with the queued reply and follows a submitted one`, `host: a merged LTK request is answered for the later request's Rand and EDIV` |
| Vol 6 Part B §5.1.3.1, §5.2 | The peripheral's encryption start waits for the Host's key, and an LL procedure ends the link at 40 s: every wait that is not a command's own runs the job and submits the security command; a job's pass receives with a zero timeout | `host: a peripheral looping on notify answers an LTK request and steps its job`, `host: a peripheral looping on notify with a failing outcome owed still answers the next LTK request`, `host: an untracked-link disconnect goes out while a failing outcome is owed`, `host: an ATT exchange during pairing steps the job and submits the security command`, `host: a command wait runs no job unit and submits nothing, and still delivers SMP PDUs to the Session`, `host: a pass with a job receives with a zero timeout, in poll and in procedure waits` |
| Vol 3 Part H §3.5.4, §2.3.5.6.5, §2.4.6; Vol 4 Part E §7.8.24 | A central encrypts the link with its pairing's LTK once the peer's DHKey Check passes, and may answer a peer Security Request from a bond; both queue LE Enable Encryption with the epoch, at a central only | `host: a fresh central pairing queues LE Enable Encryption at the DHKey check and encrypts across a command credit wait and a delayed Command Status`, `host: a DHKey check held during a job fails the pairing on replay and queues no LE Enable Encryption`, `host: a DHKey check dispatched in a command pass queues the command for the next outer or procedure pass`, `host: a peer Security Request at a bonded central queues LE Enable Encryption once`, `host: a peer Security Request at a central without a sufficient bond starts pairing` |
| Vol 4 Part E §7.8.24, §7.7.8; Vol 6 Part B §4.5.2, §5.1.3.1, §5.2 | A lost LE Enable Encryption or LTK Request Reply may have run: "an HCI_Encryption_Change event shall occur when encryption has been started". Its `SecurityTimeout` is owed only if no Encryption Change or Key Refresh Complete for its link came since its submission, and stays unresolved, never reported and with no time bound, until such an event or the link's end discards it; the supervision timeout and the procedure response timeout guarantee that one of the two comes. `secure` returns `SecurityTimeout` at its own 30 s deadline with it still owed. An LTK Request Negative Reply, lost at its reply deadline or ended unsent with 0x201B in `lost`, owes nothing: the peripheral holds no key, and only the central's host is notified of the refusal | `host: a lost LE Enable Encryption followed by Encryption Change(1), before and after its reply deadline, owes nothing and secure succeeds`, `host: a lost LE Enable Encryption followed by a failed Encryption Change runs the failed-encryption path once`, `host: a lost LTK Request Reply followed by Encryption Change owes nothing`, `host: an unresolved SecurityTimeout is never reported and ends only at an encryption event for its link or the link's end`, `host: secure joined on an unresolved SecurityTimeout returns SecurityTimeout at its 30 s deadline and leaves it owed`, `host: an LTK Request Negative Reply lost at its reply deadline, or ended unsent with 0x201B in lost, owes no outcome and merges into none` |
| Vol 4 Part E §7.8.9 | Advertising Timeout (0x3C) ends only high duty cycle directed advertising, which the host never starts: unexpected in every state; a connection created from the advertising disables it, so an untracked peripheral link counts for the race | `host: status 0x3C is skipped with and without an initiation`, `host: an untracked peripheral link counts for the advertising race` |
| Vol 4 Part E §7.7.16 | Hardware Error has exactly one Hardware_Code octet: other lengths are skipped, a valid one returns `HardwareError` from every wait, the drain included | `host: hardware error of the wrong length is skipped`, `host: a valid hardware error ends the drain and every wait as HardwareError` |
| Vol 4 Part E §7.7.19 | Number Of Completed Packets is validated whole (length, handles, counts) before any credit moves | `host: a number of completed packets event with one bad entry changes no credit` |
| Vol 4 Part E §7.7.5 | A non-zero Disconnection Complete status leaves the link | `host: a failed disconnection complete leaves the link and its operations` |
| Vol 4 Part E §7.7.8 | Encryption_Enabled other than 0x00 and 0x01 is not an LE value (0x02 is BR/EDR, the rest reserved): skipped | `host: encryption change with a reserved value is skipped` |
| Vol 4 Part E §7.7.65.1, §7.7.65.10 | Role, peer address type (0–1 legacy, 0–3 enhanced) and handle (at most 0x0EFF) are validated before any state changes; types 2 and 3 get no Session | `host: connection complete with a reserved role, address type or handle changes no state`, for both variants; `host: a resolved identity link has no Session and start_security is Unsupported` |
| Vol 4 Part E §7.7.65.1 | A completion satisfies a request only with the requested role and peer, in whichever pass it is dispatched; a peripheral link never satisfies a central request; a later Command Status 0 never moves a connected initiation back | `host: recovery after a disallowed cancel matches the central completion for the requested peer, with the completion dispatched before the 0x0C (in the Cancel's own wait) and after it (in the drain)`, for `connect_address` and `connect_named` and both variants; `host: a completion before LE Create Connection's command status connects, and the status does not move it back to sent` |
| none (host design: drain classification) | Malformed and unexpected packets never end a wait or the drain; fatal and local errors end both as themselves, and end an outer pass before any report, owed reports left owed | `host: an intervening malformed packet does not end the drain`, for every reply-reorder member in the status-first order; `host: bond-store error, NoBuffer and transport failure end the drain as themselves`; `host: a hardware error in the pass that would report a final outcome, or an owed ControllerReset, is returned first and the report comes on the next pass` |
| none (host design: deadlines) | A deadline is found passed only after a `receive` that began at or after it returned `Timeout`: a reply or completion ready when its deadline passes, a backlog ahead of it included, is dispatched first, whatever the gap between the app's calls; a transport that never goes idle delays the judgment until it does | `host: a security reply queued behind several ignored packets, read over passes spaced more than procedure_timeout_ms apart, is not lost`, `host: a host-owned LE Create Connection's status and Create Connection Cancel's reply read over such passes move the initiation`, `host: a foreground reply read over such passes is returned, not Timeout` |
| none (host design: early exit) | An entry point that returns before an operation it owns has ended (fatal or local error, its deadline, the link's end) hands it to the host: a submitted command becomes host-owned and its reply is dropped, a `replied` slot is freed, an initiation is cancelled by the host or orphaned, a scan's off is owed by the host, its own queued frame is removed, an accepted ATT request times the bearer out; a foreground command whose opcode is in `lost` waits for it to leave, and `connect_*` for a host-owned initiation to end, before `Busy` | `host: a command left by a fatal or local error in its reply wait becomes host-owned, its late reply is dropped and the next command and Reset go out`, for every foreground command; `host: a drain ended by a fatal or local error leaves no slot owned`, for every reply-reorder member; `host: notify and write without response left by a fatal or local error remove their queued frame`; `host: an ATT exchange left early after its request went out times the bearer out and skips the late response`; `host: connect_named left early turns scanning off`; `host: an advertising command left early is host-owned and its reply dropped`; `host: a foreground command retried without a poll after its opcode was lost goes out once the late reply comes`; `host: connect retried without a poll after an early exit goes out once the host's initiation ends` |
| none (host design: advertising race) | A non-zero Set Advertising Enable status is the race only if a peripheral link completed during the operation | `host: advertising enable and disable in both orders, with and without a racing link, and with connect then disconnect in the drain` |
| none (host design: ownership) | Deferred work survives passes that cannot progress and goes out once; the security outcome reaches only a reporter (`start_security`, `secure`, an outer `poll`); a lost reply never blocks another opcode, except a lost Reset, which blocks every command (Vol 4 Part E §7.3.2) | `host: start_security returns without waiting on every path with zero credit`, `host: zero ACL credit then credit on a later poll sends the request once`, `host: bonded central with no command credit, then with Command Status delayed, encrypts once`, `host: a transient send failure re-sends the request`, `host: a peer Security Request's Pairing Request survives a credit wait`, `host: a locally started Pairing Request or Security Request queued behind a Pairing Failed is sent after it, across a credit wait and a transient send failure`, `host: disconnect during a security command gets its own reply`, `host: a lost command reply does not block reset or other opcodes` |
| none (host design: security outcome) | A security command's deadline is `SecurityTimeout`, never `poll`'s idle `Timeout`, unresolved with no time bound until an encryption event or the link's end, except an LTK Request Negative Reply's, which owes nothing; a command whose opcode, or a Reset, is in `lost` ends at once, final, and an LTK Request Negative Reply there silently; a late reply never becomes the next link's outcome; `secure` keeps a deadline outside a procedure, returning `SecurityTimeout` there with an unresolved outcome left owed, and joins pending work; `start_security` reports only a final outcome, and an undrained `CommandFailed` is reported by the end of an outer pass after its drain; an LTK reply failing while an outcome is owed merges into it | `host: start_security returns Busy with an undrained CommandFailed owed, and secure and poll report it after the drain`, `host: a drain ended by a fatal error leaves the outcome owed for the next outer pass`, `host: an LTK reply failing while an outcome is owed merges into it`, `host: a security command deadline with no encryption event leaves SecurityTimeout unresolved, never reported by poll, until the link's end discards it`, `host: a security command with its opcode or a Reset lost ends at once, and an LTK Request Negative Reply ends silently`, `host: a security reply after a reconnect is discarded by its epoch`, `host: secure times out on a command credit that never returns`, `host: secure joins a pending start_security and a peer-started pairing`, `host: remove_bond with LE Enable Encryption queued ends it with SecurityFailed` |
| none (host design: outbox and guard) | Write Without Response waits as `notify` does; one `Host.tx` slot stays for an owed response; the security guard runs at a protected frame's first fragment and rewrites an owed ATT response into its Error Response | `host: write without response waits for its frame and gives back-pressure`, `host: a full run of notifications still leaves room for an ATT response`, `host: a notify or write past its deadline removes its queued frame`, `host: a protected response loses its encryption while queued and is answered with an error response`, `host: a protected notification loses its encryption while queued and is dropped` |
| none (host design: packet classes) | A well-formed packet the host does not handle, or one for a handle that is not the current link, is ignored: no state change and no error from `poll`; a well-formed untracked link is disconnected by the host, a malformed completion skipped | `host: unhandled events and stale-handle packets are ignored by poll`, `host: a second link and an unmatched central completion are disconnected by the host`, `host: a full untracked list completes the event's other changes, counts a peripheral link, and returns NoBuffer`, `host: a malformed connection complete installs nothing and is not disconnected` |

### 7. Interface consumer traces

#### `HCI_Transport`

Consumers: the host in `drivers/src/ble/` on both ports. A later HCI bridge to a PC host would use the
same interface but needs more dispatcher entries (a PC host sends Read Local Supported Commands and
Features, which NCS synthesizes, `hci_internal.c`); that is its own issue.

| Consumer call | Interface call | When |
| --- | --- | --- |
| `Host.command` (every foreground HCI command), `service_security` (the security command, the host's Create Connection Cancel, its Set Scan Enable off and the untracked-link Disconnect) | `send_command` | one at a time, with a command credit and the slot free (Host operation ownership) |
| `Host.poll`, and `Host.wait` through it | `receive(timeout)` | every blocking host call's wait |
| the drain before `CommandFailed` (Reply slot) | `receive(0)` until `Timeout` | after a foreground command's non-zero status, or at the end of an outer pass before an undrained `CommandFailed` security outcome is reported |
| the flush (SMP PDUs from `Session.queue`, other frames from `Host.tx`) | `send_acl` | with an ACL credit in hand, never waiting for one; `Busy` and `Timeout` keep the frame and restore the credit |
| `Host.now` (every deadline) | the clock | before and after each wait; before the first SMP fragment call and after fragment success, for expiry observation and timer renewal |

- **Correlation:** one command in flight; the reply is matched by opcode to the slot. A reply for
  a lost opcode updates the credits and is dropped, and a Command Complete for a Reset in the
  slot or in `lost` is a controller reset; a security command's reply goes to the security
  outcome, never to a foreground wait, and is discarded if its link's epoch has passed; the reply
  of a host-owned command (an untracked-link Disconnect, the host's Create Connection Cancel, its
  Set Scan Enable off, a command handed over at an early exit) is dropped after it moves its
  operation (Host operation ownership). A reply deadline is found passed only after a `receive`
  that began at or after it returned `Timeout`, so a reply the transport holds when its deadline
  passes is dispatched, not lost, even behind other packets. While a Reset is in `lost` no command
  is sent (Vol 4 Part E §7.3.2).
- **Failed sends:** a `send_command` or `send_acl` that returns an error consumes no credit and
  sends nothing; `Busy` and `Timeout` are transient, any other error is a transport failure.
- **Buffer lifetime:** `send_*` copies before returning; `receive` returns the packet by value.
- **Event completeness and order:** every controller event and ACL packet is delivered. A command
  reply comes ahead of earlier-queued controller packets (nRF; see Reply slot); everything else is
  in controller order. ESP's queue latches `ReceiveOverflow` when full; the nRF glue holds nothing.
- **Notification:** none; `receive(timeout)` blocks on the port's clock, servicing MPSL on the nRF.
- **Argument rules:** packets passed to `send_command` and `send_acl` exclude the H4 type byte, as
  do received packets. `receive` with a zero timeout returns a ready packet or `Timeout` without
  waiting, which the drain rule relies on. A command whose length field does not match its size
  returns `InvalidPacket` unsent on both ports: the nRF glue checks it in `hci_command.zig`, ESP
  in `Controller.send_command` (which checks ACL packets the same way in `send_acl`).
- **Unavailable:** on the nRF, `send_command`, `send_acl` and `receive` return `NotEnabled` in
  every phase but `enabled`. The clock is `hal.time`, which runs from `mpsl_only` onward, so in
  `mpsl_only` and `failed` a blocking caller times out rather than spinning. In `uninitialized`
  and `init_failed` the clock panics (Entry points), so a host must not run before `Ble.init`
  succeeds.
- **Same meaning across ports:** packets exclude the H4 type byte; `Packet.kind` carries the type.

#### `SMP_Crypto`

Consumers: `smp.Session` (nonces, the passkey, the key-pair job it starts in `negotiate`, the DH
job, and the AES of f4, f5, f6 and g2), with `Host.poll` stepping its job; and the bond `Store`
(`smp_bond.zig`), whose `load`, `save` and `remove` run `ah` through the provider passed to them:
by `Host` (`load` at LE Connection Complete, `save` from the bond save, `remove` and `load` from
`remove_bond`), and directly by `smp_bond_test.zig` and `selftest_ble_smp.zig`. Providers:
`smp_hardware.zig` on the ESP32-C6 ECC and AES blocks, `crypto.zig` on the nRF, and the host tests'
deterministic provider (`smp.TestCrypto`). Wrappers that sit between a consumer and a provider
forward every vtable function, `encrypt_fn` included: the gate's `measured_crypto`
(`ble_gate.zig`), which also times it, and the host tests' `host.zig:UnusedCrypto`, whose
`encrypt_fn` returns `CryptoFailed` like its other functions.

| Consumer call | Interface call | When |
| --- | --- | --- |
| `Session.negotiate` | `start_fn(.key_pair)` | pairing feature exchange, every pairing |
| `Session.negotiate`, Passkey display | `random_fn` (4 bytes, rejection-sampled) | pairing feature exchange |
| `Session.receive` in the Session state `.public_key`, on the peer's Pairing Public Key (`smp.zig:receive_pdu`, where `dh_fn` is called today) | `start_fn(.dh)` with the Session's private key and the peer's coordinates | phase 2 |
| `Host.poll`, through `Session.step` | `step_fn`: null while the job runs, else the key pair or the shared X | once per `poll` pass while a job runs |
| `Session.erase_secrets` | `cancel_fn` | every end of the procedure while the Session is in `key_pair` or `dhkey`; never from its other states |
| nonce for each confirm round | `random_fn` (16 bytes) | pairing |
| `Session` confirm, DHKey and DHKey Check computations (`smp_crypto.zig` f4, f5, f6, g2, through AES-CMAC) | `encrypt_fn`, one call per AES block, at most 31 in one Session entry call | phase 2, inside the Session entry call (`receive`, `poll_io` or `step`) that needs the value |
| bond `Store.load` (RPA check `ah`, `smp_bond.zig:matches`) | `encrypt_fn`, one block per record holding an IRK, only for a resolvable private address not matched directly; stops at the first match; at most 8 | LE Connection Complete (`Host` loading the peer's bond); `remove_bond` after its `remove`; `selftest_ble_smp.zig` and `smp_bond_test.zig` directly |
| bond `Store.save` | `encrypt_fn`, as `load` but checking each record against the bond's peer and identity; at most 16 | the bond save of an outer or procedure pass; `smp_bond_test.zig` directly |
| bond `Store.remove` | `encrypt_fn`, as `load` but checking every record; at most 8 | `remove_bond`; `selftest_ble_smp.zig` and `smp_bond_test.zig` directly |

- **Correlation:** a provider holds at most one job, and a Session starts a job only in a state
  with none, so `step_fn`'s result always belongs to the job the Session started; the result's
  kind (key pair or shared X) matches the job's, which the Session asserts. `random_fn` and
  `encrypt_fn` are synchronous and hold no job.
- **Buffer lifetime:** `random_fn` writes the caller's buffer before returning; `start_fn(.dh)`
  copies the private key and the peer's coordinates into the provider's job; key pairs and shared
  X return by value from the last `step_fn`. The provider wipes its job when the job ends, fails or
  is cancelled; the consumer zeroes private keys and shared secrets when done. `encrypt_fn`'s key
  and block are secrets (the CMAC keys, f5's T and MacKey path, an IRK) and so may be its result:
  the provider copies key and block into its own RAM staging, runs the block from there, returns
  the result by value and wipes its staging before returning, on success and on error; the
  consumer wipes intermediate keys as it does today. On the nRF the staging is
  passed to `mpsl_ecb_block_encrypt_extended` with `MPSL_ECB_CLEARTEXT_IN_LOCAL_RAM`, so the header's copy of the cleartext to RAM is
  skipped (`mpsl_ecb.h`); any copy MPSL makes on its own, where MPSL places the key for the ECB
  hardware, and what MPSL or the ECB peripheral retain after the call, are unpublished
  (unverified). On the
  C6, `hal.aes.crypt` zeroes the eight key registers and puts the AES block back in reset before
  it returns, on success and on error (its deferred block, `aes.zig:crypt`); it writes no zeros to
  the text registers and does not wipe its own stack copies of the block (`original`, `work`,
  `result` in `aes.zig:crypt`), and whether the reset clears the text registers is unverified.
- **Event completeness:** a started job ends in exactly one of: a result from `step_fn`,
  `CryptoFailed` from `step_fn` (the job is then gone), or `cancel_fn`. `start_fn(.dh)` refuses a
  peer key off the curve at once, on both providers (the nRF's decodes it with
  `P256.fromSerializedAffineCoordinates`, the C6's checks it with `ecc.verify`), and the Session
  aborts with Pairing Failed (Invalid Parameters);
  a DH whose result is the identity fails in `step_fn` the same way. A failed key-pair start or step
  and a failed `random_fn` end the pairing with the error returned to its caller.
- **Notification:** none; the consumer steps the job.
- **AES errors:** `encrypt_fn` returns `CryptoFailed` where the block cannot run (nRF: MPSL not
  initialized; C6: `hal.aes.crypt` timed out). In the Session it ends the pairing as a failed
  `step_fn` does (Pairing Failed, Unspecified Reason; `CryptoFailed` to the caller). In a bond
  `Store` call it fails that call: `smp_bond.Error` gains `CryptoFailed`, and on each path the
  host handles it as it handles `StorageFailed` there: from `load` at LE Connection Complete an
  authenticated bond is then required and the error is returned; from the bond save it is
  returned by an outer pass and owed by a procedure pass as a final security outcome (Spec rules,
  §3.6.1 row), the bond not saved; from `remove_bond`'s `remove` or `load` it is returned to the
  caller. A store error that follows a committed change leaves the fail-safe state: when
  `remove` succeeded and the reload that follows fails (`CryptoFailed` or `StorageFailed`),
  the Session's `bonded` clears as if the store no longer held the peer, so a queued LE Enable
  Encryption or LTK Request Reply cannot use the removed key; no store error leaves a key usable
  that the store may no longer hold.
- **Argument rules:** `start_fn(.dh)` receives the peer's coordinates untrusted. The key-pair job
  never returns the Core v6.2 Vol 3 Part H §2.3.5.6.1 debug private key. Each key pair the consumer
  receives is used for one pairing attempt (§2.3.6). `step_fn` without a job is a contract
  violation (asserted). `cancel_fn` without a job (none started, or the last one ended, failed or
  was cancelled) is a no-op, so a Session that aborts after a failed step need not know whether
  the provider still holds the job; the Session still calls it only from `key_pair` and `dhkey`.
- **Blocking:** no call blocks for a whole multiplication. On the nRF, `start_fn` does no unit,
  `step_fn` runs one unit (P-256 is sliced; time per unit in the timing table), and the key-pair
  job's draw does not wait for entropy; `random_fn` waits only for bytes the entropy pool lacks, up
  to the entropy deadline, and returns `CryptoFailed` past it (Entropy pool). The C6 provider keeps
  its job in the caller-owned `Provider` (Code map) and runs the ECC block's whole operation in
  its first `step_fn`, as its one-shot calls do today; its ECC times are unmeasured.
  `encrypt_fn` holds the foreground for one hardware block: on the nRF at most 31 µs per call as
  read, about 13 µs back to back (timing table). On the C6 `hal.aes.crypt` runs the block inside a
  critical section, unmeasured, and on a stuck block holds that section for up to 100,000 polls
  of the status register before returning `Timeout` (`aes.zig:block`), which the provider
  returns as `CryptoFailed`.
- **C6 exclusivity:** `aes.zig` requires its caller to run in thread context and exclusively
  against DS and other crypto users (`aes.zig`, file comment). The 802.15.4 driver drives the
  AES block from its enhanced-ACK interrupt path (`ieee802154/ack_aes.zig`), but BLE and
  802.15.4 never run together on the ESP: the only multi-radio set `radios.zig` accepts is
  Wi-Fi + BLE (`supported_coex_sets`, `validate`). The port's Wi-Fi code makes no use of the AES
  block (no `hal.aes` call or AES register access in `hal/radio/` outside `ieee802154/`). Other
  `hal.aes` callers are serialised by `crypt`'s critical section, which covers the whole call.
  Whether the closed Wi-Fi and BLE controller libraries touch the AES block is unverified: by
  their symbol tables, the BLE controller libraries import no AES function and the Wi-Fi
  supplicant defines the AES functions it calls itself, but direct register access does not show
  in symbols.
- **Unavailable:** the nRF provider's `random_fn` and `start_fn(.key_pair)` return `CryptoFailed`
  in `uninitialized` and `init_failed`, where the entropy pool was never started (Init order step
  7), rather than waiting on an RNG that is not running; the DH job needs no entropy and runs in
  every phase. Its `encrypt_fn` returns `CryptoFailed` in `uninitialized` and `init_failed`,
  where MPSL is not initialized, and runs in every other phase.
- **Same meaning across ports:** coordinates, scalars and the shared X are big-endian on both
  providers, as are `encrypt_fn`'s key, block and result; `CryptoFailed` means the same refusal.

## Coexistence with the 802.15.4 driver

The [coexistence design](nrf-ble-ieee802154-coex.md) specifies setup, timing, and resource
ownership. Enable both options to share RADIO through one MPSL session. TIMER3 runs at priority
1 and MPSL uses priority 0. Applications in a coexistence image use priorities 2–7.
`hal.ble.random_bytes(out)` draws from the controller entropy pool in thread mode and returns
`NotInitialized` before MPSL starts or `Timeout` when the pool cannot supply the draw.


The driver requests the crystal through the counted BLE clock API while enabled and
samples TEMP from `Ble.service`. Its PPI routes use channels 14–16. The
[IEEE 802.15.4 design](ieee802154.md) describes the portable operations, and the coexistence
design records the slot deadlines, callbacks, and preemption outcomes.

## Prior art

- ESP BLE host, `port/espressif/esp/src/hal/radio/ble/`: the host this design moves. Its transport
  becomes `HCI_Transport` and its crypto provider `SMP_Crypto`, and it gains the identity setting,
  the drain before `CommandFailed`, the Session's job states, connection parameters and
  `start_security` (Code map). Its `smp.zig` already re-asks a step that is not ready: an IO
  callback answering `.pending` leaves the Session waiting and `poll` asks again, the in-tree form
  the job step follows. ESP's controller takes raw HCI packets, so it needs no dispatcher.
- ESP `Controller` and `active`, `port/espressif/esp/src/hal/radio/bluetooth.zig`: one controller per
  boot behind a routing pointer, reused. ESP's callbacks push to an RTOS queue; the SDC is pulled
  from the foreground, so the nRF needs no queue.
- nRF 802.15.4 driver, `port/nordic/nrf5x/src/hal/radio/ieee802154.zig` and `hal.zig`: the comptime
  HAL option that adds vectors to `default_interrupts`, reused.
- nrf5x USB, `port/nordic/nrf5x/src/hal/usbd.zig`: "IRQ only as a wakeup; all work in foreground
  `poll`" ([interrupts.md](interrupts.md)), the same split as SWI5 and `service`.
- NCS v3.4.2 `subsys/mpsl/init/mpsl_init.c`, `subsys/bluetooth/controller/hci_driver.c` and
  `hci_internal.c`: init order, IRQ use, low-priority work in a thread, enable order, memory sizing
  and check, the reply slot, and the command-to-function dispatch. Read for behavior only.
- embassy `nrf-sdc`/`nrf-mpsl` and `trouble` (Apache-2.0/MIT): a non-Nordic host over the SDC
  without a preemptive kernel. Reused ideas: signal-then-run low-priority work, software P-256 in the
  host task, compile-time peripheral ownership, polled HFCLK, and timeslot flash. trouble runs each
  P-256 operation as one call; this design slices it (P-256 is sliced). Its MPSL-preserving
  critical section is kept as our fallback. Not reused: trouble's single key pair for the host's
  lifetime (Key pair).
- Zephyr's nRF entropy driver, `drivers/entropy/entropy_nrf5.c`: an RNG interrupt filling a ring
  that foreground code drains, stopping the RNG at full and starting it after a take. Reused; it
  differs in having two pools and an index pair for nested readers, which one foreground consumer
  does not need (Entropy pool).
- NimBLE: no public integration with the SDC was found; NimBLE ships its own controller for nRF5
  parts. Its host/transport split is the split `HCI_Transport` makes.

## Shared patterns

- [Interrupt handling and ISR routing](interrupts.md): HAL-owned vectors via `default_interrupts`,
  singleton routing, IRQ-as-wakeup with foreground work.
- [ESP radio stack and coexistence](esp-radio.md): BLE held for the boot; radio selection checked at
  compile time.
- [Base driver interfaces](base-interfaces.md): `HCI_Transport` and `SMP_Crypto` follow the pointer +
  vtable form.
- [USB device stack](usb-device.md): HFXO ownership rule.

### Docs the implementation PR updates

`AGENTS.md` rule 8 puts these in the same PR as the code:

- `ARCHITECTURE.md`: `HCI_Transport.zig` and `SMP_Crypto.zig` in the `base/` list, `ble/` (the
  host) in the drivers codemap, and a sentence in the IEEE 802.15.4 section saying why the BLE host
  lives in `drivers/` rather than `modules/` (Host location).
- [interrupts.md](interrupts.md): an nRF BLE row in the singleton routing table (`owner: ?*Ble`,
  `AlreadyInitialized`, none: held for the boot) and in the interrupt-to-foreground table (SWI5 as
  a wakeup flag, work in `service`; RNG filling the entropy ring that the foreground drains).
- [usb-device.md](usb-device.md): the HFCLK rule (Resource ownership).
- [base-interfaces.md](base-interfaces.md): the `HCI_Transport` and `SMP_Crypto` contracts.

## Evidence

Each item names its evidence class: a host unit test (run by `zig build test` in the package
named), a compile or link check, or a run on hardware (board named). Each host test that injects an
interrupt or event at a chosen point asserts that the fake delivered it there (the fake counts its
injections), so a test cannot pass with its interleaving skipped.

- Dispatch, lengths, layouts and the Command Status set: `hci_command` host tests with a fake
  `sdc_hci_cmd_*` table.
- Pool bound: `memory` host test against the translated header macros.
- Cortex-M memory routines: `cd core && zig build test` runs host alignment and
  overlap tests and checks the ReleaseSmall exports for recursive calls across the supported
  Cortex-M cores.
- Phases, enable order, flag handling, reply slot and the `uninitialized` and `init_failed`
  columns: `ble` host tests with a fake MPSL and SDC that records call order and pends SWI5 during
  the process call. The fake also fires SWI5 and the RNG interrupt inside `Ble.init`, after steps
  4 and 7 and before step 8, and the tests check that the handlers act as in `mpsl_only` (flag set,
  byte stored) with the phase still `uninitialized`; and that a handler finding `owner` null
  resets.
- `hal.time` precondition: host test of `time_ready` for every combination of the BLE option and
  RTC state; and `ble: SWI5 before RTC1 starts stores a reading without the time_ready check`, in
  which the fake fires SWI5 after step 4 and before step 6, with `time_ready` false, and the
  handler stores `low_priority_pended_at` and sets the flag (it reads through `read_unchecked`; a
  read through `get_time_since_boot` would take the panic branch), and step 8 replaces that
  reading with one taken after RTC1 started.
- Low-priority statistics: `ble: a pend outstanding at a stats read counts in that read and again
  in the next`, in which the fake pends SWI5 and the test reads `low_priority_stats` before
  `service` runs (the pend counts with its age so far), then after (it counts with its whole
  gap); `low_priority_stats` returns zeros in `uninitialized` and `init_failed` without reading
  the clock; and, for the gate's wrapper, `ble_gate: a pend in the last step before disconnect
  counts in the repetition's window`, in which the fake pends SWI5 during the last `step_fn`
  before the closing read, with no `service` between, and the window shows the pend in its count
  with its age as a gap; the control's whole-job step shows a gap at least the step's length the
  same way. The window logic sits in the gate image, but the test runs on the host against the
  fake MPSL and a fake provider whose step pends SWI5.
- Ownership: host tests that PPI channels 17–31 and group masks touching them are refused, and a
  compile-time test that a BLE image's `Timer` and `Rtc` lack `.timer0` and `.rtc1`.
- Entropy pool: host tests with a fake RNG for refill, drain, a request larger than the pool, both
  deadlines (`rand_poll` resets, `random_fn` returns `CryptoFailed`), the handler stopping at full
  before and after the take's `tail` store (the RNG is running after the take in both), and a byte
  latched after a stop, and the handler entered with `EVENTS_VALRDY` clear (returns, stores
  nothing).
- P-256 job: `p256_job` host tests: equality with `P256.mul` for random and edge scalars on the
  base point and a decoded point, the identity error for 0 and n, the same unit sequence for every
  scalar, and the debug key vector (Spec rules).
- Provider jobs: `crypto` host tests with a fake pool: the key-pair draw returning without a unit
  while bytes are short and failing past its deadline, the debug private key and zero drawn again,
  an off-curve peer key refused at the DH start, the job wiped on its end, failure and cancel,
  `cancel_fn` without a job a no-op, and `last_unit` naming each unit kind in sequence.
- C6 provider: `selftest_ble_smp` on the ESP32-C6 checks that `start_fn(.dh)` refuses an
  off-curve point before any step, and that two pairings in a row each run their jobs in the
  caller-owned `Provider`; and that its `encrypt_fn` on the AES block gives FIPS-197 Appendix
  C.1's AES-128 ciphertext, the Core's Appendix D `ah` vector and its f5 vector through the
  provider (Spec rules).
- AES through the provider: `smp_crypto` host tests through the deterministic provider's
  `encrypt_fn` (`std.crypto`'s AES): AES-CMAC against RFC 4493's examples, and f4, f5, f6, g2 and
  `ah` against the Core v6.2 Vol 3 Part H Appendix D vectors (Spec rules); `smp_bond_test.zig`'s
  RPA cases through the same provider; `host` and `smp` host tests with a provider whose
  `encrypt_fn` fails: the pairing ends with Pairing Failed (Unspecified Reason) and
  `CryptoFailed`, and `CryptoFailed` from a bond `Store`'s `load`, `save` and `remove` takes the
  path `StorageFailed` takes there (AES errors).
- Session jobs: `smp` host tests for every cell of the Session jobs table, with the deterministic
  provider set to finish after a chosen number of steps: one held PDU replayed in order, a second
  aborting, a malformed or unknown PDU aborting without being held, a central's Security Request
  ignored and not held, Pairing Failed, timeout and disconnection cancelling, a failed step
  aborting, `cancel_fn` called only from `key_pair` and `dhkey`, and `secure` refused while a job
  runs; and `host: an outer or procedure pass runs one job step and a command pass none`.
- `start_security`: `host: start_security returns after one SMP pass, and secure equals
  start_security plus its wait` (the same results for every refusal, the Session started, one
  non-blocking step, no receive, no wait for credit, Command Status or encryption, and only a
  final outcome reported).
- Host operation ownership: `host` and `smp` host tests for every cell of the host tables (Phases,
  Host operations; Events × phases, Host; Entry points × phases, Host) and every host row of Spec
  rules. The fake transport withholds ACL and command credits, delays Command Status or never
  sends it, returns `Busy`, `Timeout` or another error from `send_acl`, advances the clock between
  a send's acceptance and its return, and injects malformed, reserved-value, unexpected, ignored
  and untracked-link packets, LE LTK Requests, the peer's DHKey Check and Security Request, and
  a lost Reset's late Command Complete, ahead of the events a wait or drain is waiting for, and
  between a link's end and the next link's completion. It holds a reply or completion ready,
  alone and behind several ignored packets, for passes spaced more than `procedure_timeout_ms`
  apart, holds a Reset in `lost` while other commands are due, delivers Encryption Change and
  Key Refresh Complete before and after a security command's deadline, fails the bond store in an
  outer and a procedure pass, and
  injects a Hardware Error and a controller reset in the pass that would report an owed outcome
  or save a bond. It also ends each entry point early (a fatal error, a local error, its
  deadline, the link's end) in every phase of what it owns, retries it without a `poll` between,
  and each test asserts the fake delivered its injection at the chosen point.
- Init failure: host tests for `AlreadyInitialized` (nothing touched) and `MpslInit` (the five MPSL
  lines and SWI5 disabled and unpended before the phase becomes `init_failed`, the RNG line never
  enabled), and that `-NRF_EPERM` from `mpsl_init` resets without touching a line and a non-zero
  latency return resets.
- Identity, connection parameters, and every member of the reply-reorder class in
  both arrival orders: host tests in `drivers/src/ble/`.
- Pairing gate: `ble_gate_window` host tests cover the ATT packet filter, phase
  boundaries and inter-packet gaps, late SMP and crypto work at the disconnect
  cutoff, establishment voids including the control, rejection of supervision
  loss during the control's first key-pair step, and local hold errors followed
  by a successful cleanup disconnect.
- Moved host: its existing tests run from `drivers/src/ble/`; `smp_bond_test.zig` still runs from
  the ESP port's `zig build test` against the moved `smp_bond.zig`; the ESP BLE examples still
  build, and their behavior is unchanged.
- Off means unchanged: `scripts/image_compare.sh` in the PR.
- Ran on hardware, the XIAO nRF52840 Sense with ESP32-C6 boards as peers:
  - P-256 timing, before the addition split: `selftest_p256` gave the timing table's one-shot
    figures, excluding the entropy wait, which the `rand_poll` and pool rows budget, and its worst
    time per unit kind and job run time, the key-pair job's draw included. Its sliced results
    equalled `std`'s and the debug vector held.
  - `selftest_ble`: advertise and accept a connection from an ESP32-C6 central; scan for and
    connect to an ESP32-C6 running the `ble_peripheral` example (`connect_named`); `connect_named`
    for a name no device advertises, scanning among other advertisers, which ends at its deadline
    judged after a `receive` (the accepted limit of Deadlines are judged after a receive);
    `provider_aes_vectors`: `encrypt_fn`, ECB through MPSL with MPSL running, against FIPS-197
    Appendix C.1 and the Core's Appendix D `ah` and f5 vectors (Spec rules); and the reports of
    the LFCLK source, the longest masked interval per instrumented call site (instrumented sites
    never entered listed as unmeasured), the longest SWI5-to-`service` gap (a lower bound), every `rand_poll` request
    size, and every provider draw with the pool's fill level at the draw.
  - AES timing, as bench diagnostics: software AES in a `selftest_p256` build with an added timing
    line, and ECB through MPSL in a `selftest_ble` build with an added ECB timing line, which also
    ran with the ECB vector bound to the reset path and no reset (timing table; Vectors).
  - The pairing gate, both runs and their control repetitions, with the figures the Gate lists,
    and per repetition the worst single `encrypt_fn` call and the call count (report only).
- Ran on hardware, two ESP32-C6 boards: `selftest_ble_smp` for each pairing method, including the
  C6 provider checks listed above.

## Open questions

- Flash writes while MPSL runs need a timeslot backend (nrf-mpsl `flash.rs` is the model). The KV
  store ([#45](https://github.com/valthon/microzig/issues/45)) depends on it.
- The bound MPSL tolerates on PRIMASK sections is unpublished. The self-test reports the longest
  masked interval only at the instrumented sites it enters; the longest PRIMASK section overall
  stays unmeasured, and a BASEPRI section is the fallback if one proves too long.
- Keeping a fault site across the reset needs a no-init RAM region, which the linker does not have
  yet.
- Low-power waiting needs a deadline wake in `hal.time`; the transport polls until then.
- A Hardware Error that leaves no command credit leaves the host unable to send Reset; the
  recovery below HCI on ESP (a controller restart) is not specified here (Host operation
  ownership, Hardware Error).
