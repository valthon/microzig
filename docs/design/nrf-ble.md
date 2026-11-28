# nRF52840 Bluetooth LE over the SoftDevice Controller

Covers: port/nordic/nrf5x/build.zig, port/nordic/nrf5x/build.zig.zon, port/nordic/nrf5x/src/hal.zig, port/nordic/nrf5x/src/hal/time.zig, port/nordic/nrf5x/src/hal/clocks.zig, port/nordic/nrf5x/src/hal/timer.zig, port/nordic/nrf5x/src/hal/rtc.zig, port/nordic/nrf5x/src/hal/ppi.zig, port/nordic/nrf5x/src/hal/temp.zig, port/nordic/nrf5x/src/hal/nvmc.zig, port/nordic/nrf5x/src/hal/usbd.zig, port/nordic/nrf5x/src/hal/rng.zig, port/nordic/nrf5x/src/hal/radio/ieee802154.zig, port/nordic/nrf5x/src/hal/radio/ble.zig, port/nordic/nrf5x/src/hal/radio/ble/, drivers/src/base/HCI_Transport.zig, drivers/src/base/SMP_Crypto.zig, drivers/src/ble/, drivers/src/root.zig, port/espressif/esp/src/hal/radio/bluetooth.zig, port/espressif/esp/src/hal/radio/ble/, port/espressif/esp/build.zig, scripts/image_compare.sh, examples/nordic/nrf5x/build.zig, examples/nordic/nrf5x/src/selftest/p256.zig, examples/nordic/nrf5x/src/selftest/ble.zig, examples/nordic/nrf5x/src/selftest/ble_gate.zig, examples/espressif/esp/build.zig, examples/espressif/esp/src/selftest_ble_gate_peer.zig, examples/espressif/esp/src/selftest_ble_smp.zig, examples/espressif/esp/src/selftest_coex_ble_peer.zig, examples/espressif/esp/src/ble_bench.zig

## Purpose

Bluetooth LE on the nRF52840 ([#101](https://github.com/valthon/microzig/issues/101)). Nordic's
SoftDevice Controller (SDC) runs the link layer and Nordic's Multiprotocol Service Layer (MPSL)
schedules the radio; both are prebuilt libraries from `sdk-nrfxlib`. Everything above HCI is ours:
the Zig host that the ESP port runs over Espressif's controller moves out of the ESP port and
becomes the host for both chips. The nRF glue is an HCI transport with a command dispatcher, the
MPSL plumbing (vectors, priorities, clocks, low-priority service) and a static memory pool.

It does not implement a link layer, run the SDC on any chip but the nRF52840, write internal flash
while MPSL runs, use extended advertising, or (in the first implementation) run BLE and the 802.15.4
driver in one image; the coexistence design is under its own heading below.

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

Planned layout; names bind the implementation unless a review changes this doc.

| Path | Role |
| --- | --- |
| `drivers/src/base/HCI_Transport.zig` | Port-agnostic HCI transport (pointer + vtable): send command, send ACL, receive one packet with a timeout, clock. Replaces `wire.Transport` in the host. |
| `drivers/src/base/SMP_Crypto.zig` | Port-agnostic SMP crypto provider (pointer + vtable): random bytes, and P-256 key-pair and DH jobs that the caller starts, steps and cancels. Lifted from `smp.Crypto` so ports implement it without depending on the host; its contract is traced below. |
| `drivers/src/ble/` | The host, moved from `port/espressif/esp/src/hal/radio/ble/` (`host.zig`, `protocol.zig`, `gatt.zig`, `smp.zig`, `smp_bond.zig`, `smp_crypto.zig` and their in-file tests), exported as `microzig.drivers.ble`. Imports only `std` and `drivers.base`. Host changes, each specified below: the identity setting; the drain before `CommandFailed` (Reply slot); the Session's `key_pair` and `dhkey` states with their one-PDU hold, and one job step at the top of `Host.poll` (P-256 is sliced); a `ConnectionParameters` argument on `connect_address` and `connect_named` (Connection parameters); and `start_security`, the non-blocking first half of `secure` (Gate). |
| `port/espressif/esp/src/hal/radio/bluetooth.zig` | Keeps `Controller`; `transport()` returns an `HCI_Transport`. `host` stays as a re-export of `microzig.drivers.ble.host`. `smp_hardware.zig` implements `SMP_Crypto` on the C6 ECC block, finishing each job in its first step. Today's provider is a `const smp.Crypto` with a null context (`bluetooth.zig:security_crypto`), which has nowhere to keep a job between `start_fn` and `step_fn`; it becomes a caller-owned `Provider` struct that holds one job, which `bluetooth.zig` exports as the type `SecurityProvider` in place of the `security_crypto` constant. Its `start_fn(.dh)` checks the peer's point with `ecc.verify` (`hal/ecc.zig`: canonical coordinates, then the hardware's point-verification mode) and refuses an off-curve point there, as the contract requires; today the check happens only inside `ecc.multiply`. The controller ABI hooks `controller_key` and `controller_dh` keep calling the one-shot functions, which need no job. |
| `port/espressif/esp/build.zig`, `port/espressif/esp/src/hal/radio/ble/smp_bond_test.zig` | `build.zig` drops its `ble_host_tests` artifact: the host's tests run from `drivers/`. `smp_bond_test.zig` stays in the ESP port: it is an NVS-backed integration test that imports the HAL's `nvs` module, so moving it would break the rule that `drivers/src/ble/` imports only `std` and `drivers.base`. It reaches the moved `smp_bond.zig` and `smp_crypto.zig` through a `drivers` module import, the form `build.zig` already uses for its host tests. |
| `examples/espressif/esp/src/selftest_ble_smp.zig`, `selftest_coex_ble_peer.zig`, `ble_bench.zig` | The ESP examples that call `connect_address` or `connect_named`. They pass `ConnectionParameters.default`, which is today's parameter set, so their behavior does not change. `selftest_ble_smp.zig` also passes `ble.security_crypto` to `configure_security` and calls its `random_fn` with a null context; it gains a `ble.SecurityProvider` variable and passes that provider's interface instead. The new gate peer (`selftest_ble_gate_peer.zig`, below) creates its own `ble.SecurityProvider` the same way. |
| `port/nordic/nrf5x/src/hal/radio/ble.zig` | `Ble`: the caller-owned handle (state, SDC pool, reply slot, entropy ring), `init` (MPSL), `enable` (SDC), `service`, `low_priority_stats`, `transport()`, HFCLK and temperature. One routing pointer `owner: ?*Ble`. |
| `port/nordic/nrf5x/src/hal/radio/ble/hci_command.zig` | Pure: validate an HCI command packet, call the matching `sdc_hci_cmd_*` through a function table, encode Command Complete or Command Status. |
| `port/nordic/nrf5x/src/hal/radio/ble/memory.zig` | Pure: comptime pool bound for the role configuration. |
| `port/nordic/nrf5x/src/hal/radio/ble/entropy.zig` | The entropy pool (Entropy pool): `start`, the RNG interrupt handler that fills the ring, the foreground `take` with its deadline, which serves `rand_poll` and the provider's `random_fn`, and the non-blocking whole-draw take the key-pair job uses. The ring arithmetic is a pure function with host tests. |
| `port/nordic/nrf5x/src/hal/radio/ble/crypto.zig` | `SMP_Crypto` for the nRF: randomness from the pool; the key-pair job's draw (non-blocking, with its own entropy deadline) and the DH job's point validation; one `p256_job.zig` unit per `step_fn`. Holds one job at a time in the caller-owned provider. `last_unit` (port-side, not part of `SMP_Crypto`) names the kind of unit the last `step_fn` ran (`draw` also when the draw found too few bytes), for the gate's wrapper. |
| `port/nordic/nrf5x/src/hal/radio/ble/p256_job.zig` | Pure: the sliced, constant-time P-256 scalar multiplication built on `std.crypto.ecc.P256`'s public declarations, with host tests against `P256.mul` (P-256 is sliced). |
| `port/nordic/nrf5x/src/hal/time.zig:time_ready`, `read_unchecked` | `time_ready` is pure: whether a `hal.time` call may proceed, from the BLE option and whether the RTC has started; the panic below is its false branch. `get_time_since_boot`, through which every public `hal.time` call reads the clock, checks it and then calls `read_unchecked`, the HAL-internal reader without the check, which the SWI5 handler uses (Execution context). |
| `port/nordic/nrf5x/src/hal/rng.zig` | `fill` is a compile error in a BLE image: the RNG belongs to `entropy.zig` (Resource ownership). |
| `port/nordic/nrf5x/src/hal/radio/ieee802154.zig` | A compile error when `hal.ble` is also set, until coexistence lands (Resource ownership). |
| `port/nordic/nrf5x/build.zig:with_ble` | Build-time opt-in: derives a target whose HAL imports the translated SDC/MPSL headers and links the libraries. |
| `scripts/image_compare.sh` | Builds every non-radio nRF and ESP example at two commits and compares image hashes (Off means unchanged). |
| `examples/nordic/nrf5x/src/selftest/ble.zig` | The nRF BLE self-test for the XIAO nRF52840 Sense: advertises and accepts a connection, scans for and connects to a peer, and reports the measurements listed under Evidence. Its link is the undefined-symbol gate. Built from `examples/nordic/nrf5x/build.zig` on a `with_ble` target. |
| `examples/nordic/nrf5x/src/selftest/ble_gate.zig`, `examples/espressif/esp/src/selftest_ble_gate_peer.zig` | The pairing gate's two images (Gate): the nRF side, and the ESP32-C6 peer that drives each run's traffic. The peer builds from `examples/espressif/esp/build.zig`. The nRF side wraps the crypto provider, to time each `step_fn` call with its unit kind and each job's wall time; it reads `Ble.low_priority_stats()` once when the connection completes and once at the app's own `disconnect` (or at the reported Disconnection Complete, if the link drops first), so the low-priority figures cover the whole connection (Gate). For the control repetition the provider wrapper runs a whole job in one `step_fn` call. |
| `examples/nordic/nrf5x/src/selftest/p256.zig` | `selftest_p256`: the one-shot P-256 times, and the sliced job's result against `std` and the worst time of each unit kind, the key-pair job's draw included (P-256 is sliced). |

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
  `sdk-nrfxlib` and `nrfx` v4.7.1 dependencies and translates the SDC/MPSL headers, with a config
  shim of ours holding only the macros `nrfx.h` requires. It adds the result as a HAL import and links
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
    as cited in the source), `P256.identityElement`, `P256.basePoint`, `P256.rejectIdentity`, the
    public coordinate fields `x`, `y` and `z`, and from `P256.Fe` (declared in
    `lib/std/crypto/pcurves/p256/field.zig` as an instance of `common.zig`'s `Field`) `cMov`, `mul`, `sq`, `toBytes`, `orderSwap` and `one`. The base-point table is computed at
    compile time, as `std` computes its own. `Fe.invert` is public but one indivisible call, so
    the conversion to affine coordinates uses Fermat's little theorem instead: z^(p−2), left to
    right over the bits of p − 2, which has 128 one bits, so 255 squarings and 127
    multiplications. The units:

    | Unit | Work | Key pair | DH |
    | --- | --- | --- | --- |
    | `draw` | take 32 bytes from the entropy pool and run the scalar checks (Constant time) on one candidate; a step whose take finds too few bytes, or whose candidate is rejected, makes no other progress | 1, or 2 after a rejected candidate, plus any steps that found too few bytes (bounded by the draw deadline) | 0 |
    | `table` | one `dbl` or `add` building one of the multiples 2·P to 15·P | 0 (compile-time table) | 14 |
    | `add` | constant-time select of the window's multiple, one `add` (14 field multiplications) | 64 | 64 |
    | `dbl` | one `dbl` (10 multiplications, 3 squarings) | 252 | 252 |
    | `invert` | 12 field operations of z^(p−2) (each one `sq` or one `mul`); the last unit has 10 | 32 | 32 |
    | `encode` | x·z^(−1) and y·z^(−1) (two `mul`), `toBytes` | 1 | 1 |
    | total | | 350 (351 after a rejected candidate), plus short draw steps | 363 |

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
    point operation or less: no unit makes more than 14 field multiplications. `selftest_p256`
    measured the worst time of each unit kind as the provider runs them (XIAO nRF52840 Sense,
    ReleaseSmall, MPSL not running, worst over all repeats): in the key-pair job `draw` 61 µs,
    `add` 794 µs, `dbl` 641 µs, `invert` 489 µs, `encode` 152 µs; in the DH job `table` 763 µs,
    `add` 824 µs, `dbl` 641 µs, `invert` 489 µs, `encode` 153 µs. Run back to back, a job took
    about 226 ms (key pair) and 235 ms (DH): the
    self-test's wall time from a job's first unit to its last, which also holds two `hal.time`
    reads per unit, averaged over its three jobs of each kind. That is close to the one-shot
    times, so slicing costs little arithmetic; a job's wall time in the host adds the poll passes
    between units. The unit readings come from `hal.time` and can fall short of the true time by
    up to one reading quantum, 32 µs (Timing budget), so the worst unit took at most 856 µs:
    144 µs inside the budget with MPSL off.

    The gate, not the self-test, decides whether that margin holds with MPSL running. A step's
    `hal.time` wall time includes every interrupt handler that preempts it, MPSL's priority-0
    handlers among them, whose time per connection event is unpublished (unverified). So the
    gate's wrapper reports the worst step of each unit kind (from `crypto.zig:last_unit`) with
    MPSL running and link traffic, and the split rule applies to those figures: a unit kind whose
    worst gate step reads above 1 ms − 32 µs is split, by writing its formula as public `Fe`
    operations over two steps; that changes this unit table, not the interface. The self-test's
    figures are a lower bound on the gate's.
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

    `Host.poll` begins with one `Session.step` when the Session has a job, before
    `service_security`, so PDUs a finished job queues go out in the same pass, and it then calls
    `receive` with a zero timeout while a job remains, as it already shortens the timeout while an
    IO answer is outstanding. On the nRF, `receive` calls `service` before `sdc_hci_get`, so
    between two units MPSL is serviced at least once. A `poll` nested inside a command or inside
    `service_security` (a wait for a command credit or an ACL credit) runs no unit, so a unit
    never runs in the middle of a Session or command update. `secure`'s wait polls back to back,
    so a host blocked in `secure` advances a unit per pass; an app that drives `poll` itself
    advances one unit per call.
  - **The SMP timer.** Core v6.2 Vol 3 Part H §3.4: "The Security Manager Timer shall be reset
    when an L2CAP SMP command is queued for transmission"; on reception it is reset only for a
    Security Request or a Pairing Request, and "should be reset upon reception of a Keypress
    Notification". At 30 s the procedure fails. The timer keeps running while a job runs, so what
    counts is the longest stretch in which a side queues no SMP command, counting both sides'
    jobs. With both sides on this host:
    - a responder queues its Pairing Response, then nothing until its Pairing Public Key, which
      follows its key-pair job (351 units at most, with a rejected candidate) and its DH job (363),
      and the DH job waits for the initiator's Pairing Public Key: at most 714 of its own units,
      plus short draw steps (below) and any wait for a slower initiator's key pair;
    - an initiator queues its Pairing Public Key, then nothing until its next command (Pairing
      Random for Just Works and Numeric Comparison, Pairing Confirm for Passkey Entry), which
      follows the responder's key-pair and DH jobs (the responder's key-pair job can still be
      running when the initiator's Public Key arrives) and then its own DH job: at most
      351 + 363 + 363 = 1077 units, plus short draw steps.

    These counts are of units that make progress. A key-pair job's draw steps that find too few
    bytes in the pool add to them, but those steps end by the draw deadline, 63.5 ms after the
    job's first step, plus one pass (Timing budget, key-pair job draw); that is negligible against
    the 16 s margin below, so the bound stands with it added. At one unit per `poll` pass, an app whose passes are at most 13 ms apart during pairing, on
    both sides, finishes 1077 units in about 14 s, under half the timer; at 20 ms the same stretch
    is 21.5 s. The bound leaves out user time, which adds to it: in Passkey Entry a side whose
    passkey is not yet entered owes its first Pairing Confirm until it is (`smp.zig:passkey_confirm`,
    `confirm_owed`), inside the same stretch, and at the 13 ms figure about 16 s of the timer remain
    for that entry. Numeric Comparison's confirmation comes after the nonce exchange, before DHKey
    Check, in a stretch with no job. The worst unit is under 1 ms (Slice budget), so the bound is set by the app's poll
    interval, not by the units. A host blocked in `secure` polls back to back, and then the
    stretch is the jobs' back-to-back run times, about 226 + 235 + 235 ms, under 0.7 s, plus the passes between
    units. Against a peer on another stack, its own key generation replaces its share of the
    units. The doc comments on `poll` and `configure_security` give the 13 ms figure. A procedure
    that times out cancels its job. The moved host also restarts its own timer on every PDU it
    accepts (`smp.zig:receive_pdu`, the deadline update at its end), more often than §3.4 requires
    on reception; the bound above uses §3.4's rule, which is the one a peer follows.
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
    and both set IO capability NoInputNoOutput, so every pairing is Just Works. Each run then
    exercises the responder's Pairing Confirm held at the initiator during its DH job, since the
    responder queues that Confirm right after its Pairing Public Key; and the initiator's Pairing
    Public Key held at the responder during its key-pair job whenever the initiator's key pair
    finishes first. The report says, per repetition, which holds occurred.
    `Host.start_security()` is the first half of `secure`: the same checks and results, then the
    Session's `start` and one pass of the SMP queue, returning at once without waiting for
    encryption. `secure` becomes `start_security` followed by its existing wait loop. The peer as
    central uses it to keep sending while it pairs.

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
    to a stall in the pairing's last passes shows before the app ends the link.

    Each run has ten repetitions, each from a new connection, then one control repetition (below).
    At boot the nRF image logs `hal.power.reset_reason()` and then clears the flags it read with
    `clear_reset_reason` (`hal/power.zig`). The flags accumulate across resets (port README, POWER
    reset reason), so a flag an earlier reset left set reads again until it is cleared; the logged
    value is therefore informational. What fails a run on a reset is the single-boot rule: a run
    counts only if one boot produced its reset-reason line and the run's final report. The nRF
    image:
    - wraps the provider: it times every `step_fn` call with `hal.time`, records its unit kind
      (`crypto.zig:last_unit`), and records each job's unit count and wall time, from `start_fn`
      to the step that returns the result;
    - reads `Ble.low_priority_stats()` once when the host reports LE Connection Complete,
      which opens the repetition's window (the figures that read returns cover the time before
      the connection and are reported, not checked), and once more just before the app's own
      `disconnect`, which closes it, or, if the link drops first, when the host reports that
      Disconnection Complete; a repetition that fails that way reports its window's figures with
      the failure. So one window covers the whole connection: discovery, the pairing with both
      jobs, and the 200 ms hold. A pend still outstanding at the closing read counts in it with
      its age so far (Execution context).

    The step check needs no window: each `step_fn` call is timed on its own.

    A repetition passes when the pairing completes and the only Disconnection Complete has reason
    0x16, Connection Terminated by Local Host (Core v6.2 Vol 1 Part F §2.22), from the app's own
    `disconnect`, and its window passes: the window counted at least one pend (otherwise its gap
    says nothing, and the gate fails naming the repetition), and its longest gap reads at most
    2 ms − 32 µs. Over the ten repetitions, every `step_fn` call reads at most 1 ms − 32 µs. Both
    are `hal.time` readings, which can fall short of the true time by one reading quantum (Timing
    budget). The gate passes when every one of those repetitions passes, the control passes, and
    no MPSL assert, SDC fault or glue reset occurs. The report gives, per repetition, its window's
    longest gap, pend count and length, and which holds occurred; per job, its unit count, worst step per unit kind and wall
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
    whatever the pends do; and the control (below) shows that a pend falls in, and is measured
    across, a block the size of the one-shot key pair.

    The gap is the difference of two RTC1 readings, the SWI5 handler's `low_priority_pended_at` and
    `service`'s own. It leaves out the SWI5 handler's entry latency,
    which is interrupt-level delay (MPSL's priority-0 handlers, the priority-2 lines, PRIMASK
    sections) that slicing does not change; the PRIMASK report (Critical sections) covers the part
    that is the glue's.

    A check that cannot fail proves nothing, so each run ends with one control repetition, in which
    the wrapper's `step_fn` runs the provider's units back to back until the job ends: the one-shot
    behavior. The control is outside the ten repetitions' checks: its steps exceed the budget by
    design, and its key-pair block alone, about 226 ms, is longer than the 100 ms supervision
    timeout, so its link may drop before a DH job starts. Its window opens at LE Connection
    Complete as in the ten, and closes at the app's own `disconnect` or, if the link drops first,
    when the host reports that Disconnection Complete. Its condition: the window counted a pend and
    its longest gap reads at least 100 ms + 32 µs. Every control runs the key-pair block, so with pends
    as frequent as the inference above, a working measurement sees that gap. Whether the link survives and a DH job runs is reported, not
    required. A control without such a gap fails the gate: the measurement would then miss a block
    the size of the one-shot key pair.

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
  - POWER_CLOCK → `MPSL_IRQ_CLOCK_Handler` (MPSL ignores events it does not own, `mpsl.rst`);
  - SWI5_EGU5 → the signal handler;
  - RNG → the entropy handler (`entropy.zig`, priority 2, Entropy pool), which reaches the pool
    through `owner` like the SWI5 handler;
  - ECB → the glue's reset path (Failures reset). No owner of an ECB event is documented, so one is
    unexpected. The HAL's default vector (`core/src/interrupt.zig:unhandled`) panics and hangs,
    which would leave MPSL's timing undefined (Failures reset).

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
  reports the longest masked interval, measured with the DWT cycle counter around every critical
  section in the image, over the self-test and the gate runs. It reports each call site with the
  number of sections it entered and its longest; a site with none is reported as unmeasured, not
  as short, so a path the runs never reached cannot pass for a short one. The cycle counter is
  enabled before the first critical section the image enters, at the start of `init`, so no
  section is timed against a counter that was not yet running. A BASEPRI section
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
| RADIO | MPSL, or a timeslot owner | `hal.ieee802154` together with `hal.ble` is a compile error until coexistence lands. |
| CLOCK, POWER_CLOCK | MPSL | `clocks.hfxo.*` and `clocks.lfclk.*` are compile errors. `usbd` requests the crystal with `hal.ble.hfclk_request()`, which calls `mpsl_clock_hfclk_src_request` (the non-deprecated form, `mpsl_clock.h`), and waits by polling `mpsl_clock_hfclk_src_is_running` with `service` in the loop, as nrf-mpsl does (`hfclk.rs`), for at most 14 ms (ten times the 1400 µs worst-case ramp, `mpsl_clock.h`); a negative return from the request or the deadline is `error.HfclkUnavailable` to `usbd`. [usb-device.md](usb-device.md) gains this rule in the same PR; without BLE its "start HFXO before polling" rule is unchanged. |
| TEMP | MPSL | `hal.temp` is a compile error. `hal.ble.temperature()` calls `mpsl_temperature_get`, which takes about 50 µs (`mpsl_temp.h`). |
| ECB | MPSL | The host uses software AES (`std.crypto`). The vector resets (Vectors). |
| CCM, AAR | SDC | Not exposed by the HAL; stays that way. |
| NVMC | SDC | `hal.nvmc` write and erase are compile errors (nrf-mpsl routes flash through timeslots, `flash.rs`). |
| PPI 17–31 | SDC (19, 30 and 31 also MPSL) | `ppi.Channel` operations refuse 17–31. `ppi.Group.set_channels` refuses masks with bits 17–31. |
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
  transport has ready (receive with a zero timeout until `Timeout`), dispatching each as usual, and
  only then returns `CommandFailed` to the caller, which re-reads connection state. The drain also
  ends at `procedure_timeout_ms` from its start, so a controller that keeps producing packets
  (advertising reports while scanning) cannot hold it; the explaining event was queued before the
  reply, so it is among the first packets drained, and packets left over stay in the controller
  for the next `poll`. With the drain:
  - `disconnect` returns success when the drained events show the link is down (the caller's goal);
  - the connect cancel then sees the queued LE Connection Complete and reports the connection;
  - LE Enable Encryption, the LTK replies and advertising enable see the
    disconnection or the new connection before deciding.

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
| provider job (`crypto.zig`: kind, `p256_job.zig` state, scalar, draw deadline, last unit kind; on the C6, `smp_hardware.zig`'s `Provider`: kind, private key, peer point) | `start_fn`, `step_fn`, `cancel_fn` | `step_fn`; `last_unit` (nRF) | foreground only; one job at a time, in the caller-owned provider on both ports; wiped when it ends, fails or is cancelled |
| `Session.held` (host, one PDU) | `receive` while the Session is in `key_pair` or `dhkey` (hold); the job's end (replay and clear); `erase_secrets` (wipe) | the replay | foreground only; at most one PDU |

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
| `secure`, `start_security` | `Busy` | same |
| `configure_security` | `Busy` (connected, today's rule) | same |

### 5. Timing budget

A P-256 unit and both entropy wait rows are blocks of `service` and of every other foreground
poller; a whole P-256 job is not.

| Quantity | Value | Source | Used in |
| --- | --- | --- | --- |
| `service` latency after SWI5 | target 2 ms; hard limit "a few 100 ms" | `mpsl.rst`; `mpsl.h` | slice budget; the pairing gate's longest-gap check |
| `hal.time` reading quantum | 32 µs: one RTC1 tick (1/32768 s, about 30.5 µs) plus the 1 µs floor of the tick-to-µs conversion (`time.zig:get_time_since_boot`). A difference of two readings can fall short of the true interval by up to this much, and a deadline can expire this much early | `time.zig`; [`DRIVER_DESIGN.md`](../../DRIVER_DESIGN.md) §5 | every check below that compares a reading with a limit: an upper limit L is checked as a reading of at most L − 32 µs, a lower limit as at least L + 32 µs; deadlines carry a margin far above it |
| P-256 key pair / DH as one call | about 241 ms / 248 ms, worst over all of the self-test's repeats; key generation and DH as `std` runs them in one call, excluding the entropy wait (the pool is filled before each timed call), with MPSL not running | `selftest_p256`, XIAO nRF52840 Sense, ReleaseSmall, timed with `hal.time` | why P-256 is sliced |
| Slice budget | 1 ms per `step_fn` call (one unit): half the 2 ms target; checked as a reading of at most 1 ms − 32 µs | design choice from the `service` row | unit sizes; the gate's longest-step check |
| Units per job | key pair 350 (351 after a rejected candidate), plus any draw steps that found too few bytes, which end by the draw deadline; DH 363 (unit table) | `p256_job.zig`; the scalar has 64 four-bit windows | the SMP timer row |
| Worst time per unit kind, MPSL off | key-pair job: `draw` 61 µs, `add` 794, `dbl` 641, `invert` 489, `encode` 152; DH job: `table` 763 µs, `add` 824, `dbl` 641, `invert` 489, `encode` 153. Readings; the worst unit's true time is at most 856 µs, 144 µs inside the budget | `selftest_p256`, same board and build, worst over all repeats | slice budget; a lower bound on the gate's figures |
| Worst time per unit kind, in the gate | reported per unit kind by the gate's wrapper; includes MPSL's preempting handlers, whose time per connection event is unpublished (unverified) | gate report | the split rule: a kind whose worst gate step reads above 1 ms − 32 µs is split |
| Job run time back to back, MPSL off | key pair about 226 ms, DH about 235 ms: the self-test's wall time from a job's first unit to its last, two `hal.time` reads per unit included, averaged over its three jobs of each kind | `selftest_p256` | SMP timer row (back-to-back polling) |
| Job wall time | the back-to-back run time plus the poll passes between units; the passes are unmeasured, and the gate reports each job's wall time | gate report | none (no deadline depends on it beyond the SMP timer) |
| SMP timer | 30 s per procedure; reset when a side queues an SMP command, and on reception only for Security Request and Pairing Request (and, should, Keypress Notification). With both sides on this host, the longest stretch in which a side queues nothing is the initiator's, at most 1077 units (the responder's key pair and DH, then its own DH); the responder's is at most 714 of its own units. Draw steps that found too few bytes add at most the 63.5 ms draw deadline plus one pass per key-pair job. User time (a passkey still being entered) adds to the stretch | Core v6.2 Vol 3 Part H §3.4 | the app's `poll` passes at most 13 ms apart while pairing: 1077 units in about 14 s, under half the timer, leaving about 16 s for user time |
| Gate thresholds | gap: reading at most 2 ms − 32 µs; step: at most 1 ms − 32 µs; control's gap: at least 100 ms + 32 µs; the gaps are each repetition's longest over its window, LE Connection Complete to the app's own `disconnect` (or to the reported Disconnection Complete, if the link drops first) | the quantum row | pairing gate |
| Gate connection interval | 7.5 ms, the shortest baseline (BCV) value; Shorter Connection Intervals not enabled | Core v6.2 Vol 6 Part B §4.5.1, §4.6.50; `sdc.h` | pairing gate |
| Gate supervision timeout | 100 ms, the minimum; must exceed (1 + latency) × interval × 2 | Core v6.2 Vol 6 Part B §4.5.2 | pairing gate; `ConnectionParameters` check |
| Gate repetitions | ten pairings per run, plus one control repetition (the whole job in one `step_fn`), outside the ten's checks | design choice | pairing gate |
| Gate hold before `disconnect` | 200 ms after encryption, two supervision timeouts, still polling | design choice from the supervision timeout row | pairing gate: a link lost late in the pairing shows before the app's own Disconnect |
| Drain before `CommandFailed` | until `Timeout`, at most `procedure_timeout_ms` | `host.zig` | Reply slot |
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
| Vol 3 Part H §2.3.5.6.1 (the peer's public key) | A public key not on the curve fails the pairing | `crypto: an off-curve peer key fails the DH start`, `smp: an off-curve peer key aborts with Invalid Parameters` |
| Vol 3 Part H §3.4 | The SMP timer keeps running during a job; on expiry the procedure fails | `smp: an SMP timeout during a job cancels it and ends timed_out` |
| none (the job's correctness) | The sliced multiplication equals `std`'s | `p256_job: equals P256.mul for random and edge scalars`, `p256_job: every scalar runs the same unit sequence` |
| `smp.zig` design (one procedure per connection), not a spec rule; Vol 3 Part H §3.4 requires a new physical link only after an SMP timeout | One pairing per connection | `smp: a second Pairing Request on one connection is refused and starts no job` |

### 7. Interface consumer traces

#### `HCI_Transport`

Consumers: the host in `drivers/src/ble/` on both ports. A later HCI bridge to a PC host would use the
same interface but needs more dispatcher entries (a PC host sends Read Local Supported Commands and
Features, which NCS synthesizes, `hci_internal.c`); that is its own issue.

| Consumer call | Interface call | When |
| --- | --- | --- |
| `Host.command` (every HCI command) | `send_command` | one at a time, after the previous reply |
| `Host.poll`, and `Host.wait` through it | `receive(timeout)` | every blocking host call's wait |
| the drain before `CommandFailed` (Reply slot) | `receive(0)` until `Timeout` or its deadline | after a non-zero command status |
| `Host.send_frame` (ATT and SMP frames) | `send_acl` | with an ACL credit in hand |
| `Host.now` (every deadline) | the clock | before and after each wait |

- **Correlation:** one command in flight; the reply is matched by opcode.
- **Buffer lifetime:** `send_*` copies before returning; `receive` returns the packet by value.
- **Event completeness and order:** every controller event and ACL packet is delivered. A command
  reply comes ahead of earlier-queued controller packets (nRF; see Reply slot); everything else is
  in controller order. ESP's queue latches `ReceiveOverflow` when full; the nRF glue holds nothing.
- **Notification:** none; `receive(timeout)` blocks on the port's clock, servicing MPSL on the nRF.
- **Argument rules:** packets passed to `send_command` and `send_acl` exclude the H4 type byte, as
  do received packets. `receive` with a zero timeout returns a ready packet or `Timeout` without
  waiting, which the drain rule relies on. The nRF glue validates command lengths itself
  (`hci_command.zig`); ESP passes the packet to its controller unchecked.
- **Unavailable:** on the nRF, `send_command`, `send_acl` and `receive` return `NotEnabled` in
  every phase but `enabled`. The clock is `hal.time`, which runs from `mpsl_only` onward, so in
  `mpsl_only` and `failed` a blocking caller times out rather than spinning. In `uninitialized`
  and `init_failed` the clock panics (Entry points), so a host must not run before `Ble.init`
  succeeds.
- **Same meaning across ports:** packets exclude the H4 type byte; `Packet.kind` carries the type.

#### `SMP_Crypto`

Consumers: `smp.Session` only (nonces, the passkey, the key-pair job it starts in `negotiate`,
the DH job), with `Host.poll` stepping its job. Providers: `smp_hardware.zig` on the ESP32-C6 ECC
block, `crypto.zig` on the nRF, and the host tests' deterministic provider.

| Consumer call | Interface call | When |
| --- | --- | --- |
| `Session.negotiate` | `start_fn(.key_pair)` | pairing feature exchange, every pairing |
| `Session.negotiate`, Passkey display | `random_fn` (4 bytes, rejection-sampled) | pairing feature exchange |
| `Session.receive` in the Session state `.public_key`, on the peer's Pairing Public Key (`smp.zig:receive_pdu`, where `dh_fn` is called today) | `start_fn(.dh)` with the Session's private key and the peer's coordinates | phase 2 |
| `Host.poll`, through `Session.step` | `step_fn`: null while the job runs, else the key pair or the shared X | once per `poll` pass while a job runs |
| `Session.erase_secrets` | `cancel_fn` | every end of the procedure while the Session is in `key_pair` or `dhkey`; never from its other states |
| nonce for each confirm round | `random_fn` (16 bytes) | pairing |

- **Correlation:** a provider holds at most one job, and a Session starts a job only in a state
  with none, so `step_fn`'s result always belongs to the job the Session started; the result's
  kind (key pair or shared X) matches the job's, which the Session asserts. `random_fn` is
  synchronous.
- **Buffer lifetime:** `random_fn` writes the caller's buffer before returning; `start_fn(.dh)`
  copies the private key and the peer's coordinates into the provider's job; key pairs and shared
  X return by value from the last `step_fn`. The provider wipes its job when the job ends, fails or
  is cancelled; the consumer zeroes private keys and shared secrets when done.
- **Event completeness:** a started job ends in exactly one of: a result from `step_fn`,
  `CryptoFailed` from `step_fn` (the job is then gone), or `cancel_fn`. `start_fn(.dh)` refuses a
  peer key off the curve at once, on both providers (the nRF's decodes it with
  `P256.fromSerializedAffineCoordinates`, the C6's checks it with `ecc.verify`), and the Session
  aborts with Pairing Failed (Invalid Parameters);
  a DH whose result is the identity fails in `step_fn` the same way. A failed key-pair start or step
  and a failed `random_fn` end the pairing with the error returned to its caller.
- **Notification:** none; the consumer steps the job.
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
- **Unavailable:** the nRF provider's `random_fn` and `start_fn(.key_pair)` return `CryptoFailed`
  in `uninitialized` and `init_failed`, where the entropy pool was never started (Init order step
  7), rather than waiting on an RNG that is not running; the DH job needs no entropy and runs in
  every phase.
- **Same meaning across ports:** coordinates, scalars and the shared X are big-endian on both
  providers; `CryptoFailed` means the same refusal.

## Coexistence with the 802.15.4 driver

This is not in the first implementation: `hal.ble` with `hal.ieee802154` is a compile error. BLE
plus 802.15.4 is likewise a compile error on the ESP32-C6 without its coex scheduler
([interrupts.md](interrupts.md)). The design that removes the error gets its own review before
code:

- **MPSL arbitrates the radio.** The 802.15.4 driver opens a timeslot session
  (`mpsl_timeslot_session_open`) and touches RADIO only between `MPSL_TIMESLOT_SIGNAL_START` and the
  end of the granted slot. RADIO interrupts reach it as `MPSL_TIMESLOT_SIGNAL_RADIO` through MPSL's
  vector (`timeslot.rst`). It extends slots for continuous receive, and after a block or cancel it
  re-requests *earliest possible*: the pattern `timeslot.rst` gives for an always-on listener.
- **Its conflicts with the reserved list move:**
  - PPI 17–19 move below 17.
  - The direct HFCLK start becomes the slot's crystal guarantee
    (`MPSL_TIMESLOT_HFCLK_CFG_XTAL_GUARANTEED`).
  - TEMP sampling becomes `mpsl_temperature_get`.
  - RTC0 reads move to the `hal.time` RTC.
  - TIMER3 stays the driver's, at a priority below 0. Slot-bound deadlines use MPSL's TIMER0, which
    the slot owner gets for the slot (`timeslot.rst`, "Ending a timeslot in time").
- **The slot end is a new deadline phase** in the driver's tables. RX that cannot finish reports
  `aborted`, and TX starts only if its airtime and ACK wait fit the slot. This changes the phase,
  event and timing tables in [ieee802154.md](ieee802154.md).

Nordic's own multiprotocol 802.15.4 service layer is a closed library under the same licence, so it
is not prior art we can read. The public timeslot API is.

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

Planned, except the P-256 timing, which has run on hardware; each item names the test the
implementation adds. Each host test that injects an
interrupt or event at a chosen point asserts that the fake delivered it there (the fake counts its
injections), so a test cannot pass with its interleaving skipped.

- Dispatch, lengths, layouts and the Command Status set: `hci_command` host tests with a fake
  `sdc_hci_cmd_*` table.
- Pool bound: `memory` host test against the translated header macros.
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
  caller-owned `Provider`.
- Session jobs: `smp` host tests for every cell of the Session jobs table, with the deterministic
  provider set to finish after a chosen number of steps: one held PDU replayed in order, a second
  aborting, a malformed or unknown PDU aborting without being held, a central's Security Request
  ignored and not held, Pairing Failed, timeout and disconnection cancelling, a failed step
  aborting, `cancel_fn` called only from `key_pair` and `dhkey`, and `secure` refused while a job
  runs; and `host: poll runs one job step per pass and none in a nested poll`.
- `start_security`: `host: start_security returns after one SMP pass, and secure equals
  start_security plus its wait` (the same results for every refusal, the Session started, one
  pass of the SMP queue, no wait for encryption).
- Init failure: host tests for `AlreadyInitialized` (nothing touched) and `MpslInit` (the five MPSL
  lines and SWI5 disabled and unpended before the phase becomes `init_failed`, the RNG line never
  enabled), and that `-NRF_EPERM` from `mpsl_init` resets without touching a line and a non-zero
  latency return resets.
- Identity, connection parameters, and every member of the reply-reorder class in
  both arrival orders: host tests in `drivers/src/ble/`.
- Moved host: its existing tests run from `drivers/src/ble/`; `smp_bond_test.zig` still runs from
  the ESP port's `zig build test` against the moved `smp_bond.zig`; the ESP BLE examples still
  build, and their behavior is unchanged.
- Off means unchanged: `scripts/image_compare.sh` in the PR.
- On hardware (XIAO nRF52840 Sense):
  - P-256 timing, ran on hardware (XIAO nRF52840 Sense): `selftest_p256` gave the timing table's
    one-shot figures, excluding the entropy wait, which the `rand_poll` and pool rows budget, and
    its worst time per unit kind, the key-pair job's draw included, and job run time; its sliced
    results equal `std`'s and the debug vector holds. It calls `crypto.zig` once that exists.
  - Advertise and accept a connection from a PC.
  - Scan for and connect to an ESP32-C6 running the existing `ble_peripheral` example.
  - The pairing gate, both runs and their control repetitions, with the figures the Gate lists.
  - Report the LFCLK source, the longest masked interval per call site (sites never entered
    listed as unmeasured), the longest SWI5-to-`service` gap (a lower bound), every `rand_poll` request size, and every provider draw with the pool's fill level at the draw.

## Open questions

- Flash writes while MPSL runs need a timeslot backend (nrf-mpsl `flash.rs` is the model). The KV
  store ([#45](https://github.com/valthon/microzig/issues/45)) depends on it.
- The bound MPSL tolerates on PRIMASK sections is unpublished. Measure first; a BASEPRI section is
  the fallback.
- Keeping a fault site across the reset needs a no-init RAM region, which the linker does not have
  yet.
- Low-power waiting needs a deadline wake in `hal.time`; the transport polls until then.
- The entropy pool size waits on the self-test's log of `rand_poll` requests and provider draws.
- How much of a P-256 step's 1 ms budget MPSL's priority-0 handlers take with a link running is
  unpublished. With MPSL off the worst unit leaves 144 µs; the gate measures each unit kind with
  MPSL running, and a kind over the budget there is split (Slice budget).
- 802.15.4 coexistence, as above, needs its own reviewed table changes.
