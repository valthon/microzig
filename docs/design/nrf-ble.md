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
| `drivers/src/base/SMP_Crypto.zig` | Port-agnostic SMP crypto provider (pointer + vtable): random bytes, P-256 key pair, DH. Lifted from `smp.Crypto` so ports implement it without depending on the host; its contract is traced below. |
| `drivers/src/ble/` | The host, moved from `port/espressif/esp/src/hal/radio/ble/` (`host.zig`, `protocol.zig`, `gatt.zig`, `smp.zig`, `smp_bond.zig`, `smp_crypto.zig` and their in-file tests), exported as `microzig.drivers.ble`. Imports only `std` and `drivers.base`. Host changes, each specified below: the identity setting; the drain before `CommandFailed` (Reply slot); the key slot `Host.next_keys` with `Host.prepare_keys` and the matching `smp.Session.init` argument (Key pair); a `ConnectionParameters` argument on `connect_address` and `connect_named`; `update_connection` (LE Connection Update, 0x2013) for a central (Connection parameters); and `start_security`, the non-blocking first half of `secure` (Gate). |
| `port/espressif/esp/src/hal/radio/bluetooth.zig` | Keeps `Controller`; `transport()` returns an `HCI_Transport`. `host` stays as a re-export of `microzig.drivers.ble.host`. `smp_hardware.zig` implements `SMP_Crypto` on the C6 ECC block. |
| `port/espressif/esp/build.zig`, `port/espressif/esp/src/hal/radio/ble/smp_bond_test.zig` | `build.zig` drops its `ble_host_tests` artifact: the host's tests run from `drivers/`. `smp_bond_test.zig` stays in the ESP port: it is an NVS-backed integration test that imports the HAL's `nvs` module, so moving it would break the rule that `drivers/src/ble/` imports only `std` and `drivers.base`. It reaches the moved `smp_bond.zig` and `smp_crypto.zig` through a `drivers` module import, the form `build.zig` already uses for its host tests. |
| `examples/espressif/esp/src/selftest_ble_smp.zig`, `selftest_coex_ble_peer.zig`, `ble_bench.zig` | The ESP examples that call `connect_address` or `connect_named`. They pass `ConnectionParameters.default`, which is today's parameter set, so their behavior does not change. |
| `port/nordic/nrf5x/src/hal/radio/ble.zig` | `Ble`: the caller-owned handle (state, SDC pool, reply slot, entropy ring), `init` (MPSL), `enable` (SDC), `service`, `transport()`, HFCLK and temperature. One routing pointer `owner: ?*Ble`. |
| `port/nordic/nrf5x/src/hal/radio/ble/hci_command.zig` | Pure: validate an HCI command packet, call the matching `sdc_hci_cmd_*` through a function table, encode Command Complete or Command Status. |
| `port/nordic/nrf5x/src/hal/radio/ble/memory.zig` | Pure: comptime pool bound for the role configuration. |
| `port/nordic/nrf5x/src/hal/radio/ble/entropy.zig` | The entropy pool (Entropy pool): `start`, the RNG interrupt handler that fills the ring, and the foreground `take` with its deadline, which serves `rand_poll` and the SMP provider. The ring arithmetic is a pure function with host tests. |
| `port/nordic/nrf5x/src/hal/radio/ble/crypto.zig` | `SMP_Crypto` for the nRF: randomness from the pool, `std.crypto` P-256 in software. |
| `port/nordic/nrf5x/src/hal/time.zig:time_ready`, `read_unchecked` | `time_ready` is pure: whether a `hal.time` call may proceed, from the BLE option and whether the RTC has started; the panic below is its false branch. `get_time_since_boot`, through which every public `hal.time` call reads the clock, checks it and then calls `read_unchecked`, the HAL-internal reader without the check, which the SWI5 handler uses (Execution context). |
| `port/nordic/nrf5x/src/hal/rng.zig` | `fill` is a compile error in a BLE image: the RNG belongs to `entropy.zig` (Resource ownership). |
| `port/nordic/nrf5x/src/hal/radio/ieee802154.zig` | A compile error when `hal.ble` is also set, until coexistence lands (Resource ownership). |
| `port/nordic/nrf5x/build.zig:with_ble` | Build-time opt-in: derives a target whose HAL imports the translated SDC/MPSL headers and links the libraries. |
| `scripts/image_compare.sh` | Builds every non-radio nRF and ESP example at two commits and compares image hashes (Off means unchanged). |
| `examples/nordic/nrf5x/src/selftest/ble.zig` | The nRF BLE self-test for the XIAO nRF52840 Sense: advertises and accepts a connection, scans for and connects to a peer, and reports the measurements listed under Evidence. Its link is the undefined-symbol gate. Built from `examples/nordic/nrf5x/build.zig` on a `with_ble` target. |
| `examples/nordic/nrf5x/src/selftest/ble_gate.zig`, `examples/espressif/esp/src/selftest_ble_gate_peer.zig` | The pairing gate's two images (Gate): the nRF side, and the ESP32-C6 peer that drives each run's traffic and connection update. The peer builds from `examples/espressif/esp/build.zig`. The nRF side wraps the transport and the crypto provider to timestamp them, imports `nrf_sdc` for one vendor command (Set Event Start Task), and owns TIMER1, EGU0 and one PPI channel below 17 for its event-start log (Exercise checks). |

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
  8. `phase = mpsl_only`.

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
  HAL; the one example that also imports it, the gate's nRF side, calls only Set Event Start
  Task), so that return cannot happen. If it does, MPSL is running under someone else, and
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
  panic in the handler. That reading is meaningless,
  so `service` does not count the gap of the first pend it handles. The handler then sets
  `owner.low_priority_pending` (atomic, release) and returns. `Ble.service()` clears the flag
  before calling `mpsl_low_priority_process`, so a pend during the call is kept; when the flag was
  set it takes the SWI5-to-`service` gap from `low_priority_pended_at`, keeping the longest for
  the self-test's report; and it makes the RC calibration call when due. Callbacks run "in the same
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
  ([usb-device.md](usb-device.md): "Poll regularly in foreground"), not the app's own loop. Every
  P-256 operation below is such a call, for its whole duration. [usb-device.md](usb-device.md)
  gains a timing row saying so in the same PR, next to the HFCLK rule.
- **Latency target and P-256.** The two sources disagree: "as soon as possible (at least within a
  couple of ms)" (`mpsl.rst`) and "within reasonable time (a at least a few 100 ms)"
  (`mpsl.h:mpsl_low_priority_process`). The design takes 2 ms as the steady-state target and the
  header's few hundred ms as the hard limit. The `selftest_p256` self-test, on the XIAO nRF52840
  Sense in ReleaseSmall, measured `std.crypto` P-256 at about 242 ms for a key pair and 250 ms for a
  DH, the worst of its rounds. Inside the key-pair timing: taking 32 bytes from an entropy pool,
  the debug-key and canonical-scalar checks, the base-point multiplication and the encoding of the
  public key. Inside the DH timing: decoding and validating the peer's point, the multiplication
  and the encoding of the shared X. Outside both: filling the pool from the RNG, which is done
  before each timed call, so the figures exclude the entropy wait that the `rand_poll` and pool
  rows budget. The image does not run MPSL. Times come from `hal.time` (RTC ticks of about 30.5 µs).
  Under BLE MPSL's priority-0 handlers pre-empt the arithmetic, so the blocks on a live link are
  longer than these figures. Neither fits the target, and every generation and every DH is a block
  of `service`, listed in the timing table with the gate that covers it:
  - **Key pair: prepared by the app, held by the `Host`.** Core v6.2 Vol 3 Part H §2.3.6: "A device
    shall generate a new public/private key-pair after every pairing (successful or failed)." The
    host keeps one slot, `Host.next_keys: ?KeyPair`. Only `Host.prepare_keys()` fills it, and only
    the app calls that, between connections: it returns `Busy` while a connection exists,
    `Unsupported` before `configure_security`, returns at once when the slot is full, and otherwise
    calls the provider's `key_pair_fn`, blocking for one key generation, and returns its result:
    success fills the slot, `CryptoFailed` (including the entropy deadline) leaves it empty. It
    sends nothing and waits on no event, so those are all its ends. The app calls it after
    `configure_security` and after each disconnection; the host never generates a key outside a
    pairing on its own.
    `smp.Session` lives only for one connection (created at LE Connection Complete,
    `host.zig`), and `Host` is returned by value, so a Session cannot point at the slot. The key
    moves by value instead, and only when a Session is created: at LE Connection Complete the host
    passes the slot's contents to `smp.Session.init` (a new `prepared: ?KeyPair` argument) and
    zeroes the slot; at Disconnection Complete a key the Session did not take moves back. When LE
    Connection Complete creates no Session (the host refuses a resolvable peer address, types 2 and
    3, with `Unsupported` before `Session.init`, `host.zig`), the key stays in the slot. Exactly one
    copy exists at any time. `negotiate` takes the Session's key as its first step, before any
    check, and zeroes the field; when there is none it calls `key_pair_fn` in place, as every
    pairing does today. A taken key serves that one pairing attempt and is never returned, whether
    the attempt succeeds, fails, times out or loses its link. The host runs at most one pairing per
    connection, by `smp.zig`'s design ("One procedure per connection": a Pairing Request is
    accepted only before the feature exchange, and nothing returns a Session to `idle`), so a
    taken key is never needed twice in one Session. Core v6.2 Vol 3 Part H §3.4 requires a new
    physical link only after an SMP timeout; the one-pairing rule is the host's, not the spec's.
    trouble, embassy's BLE host, generates one key pair when its security manager is created and
    keeps it (`host/src/security_manager/mod.rs`, `SecurityManager::new`); this design does not
    follow it there, because of §2.3.6.
  - **DH: accepted inside pairing, gated on hardware.** The DH needs the peer's key, so it runs
    during pairing and blocks `service` for the whole DH. trouble does the same over the SDC: its
    `security` feature runs software P-256 (`embassy-crypto` with the RustCrypto backend,
    `examples/nrf52/Cargo.toml`) in the host task, on the same thread-mode executor as `mpsl_task`
    (`examples/nrf52/src/bin/ble_bas_central_sec.rs`).
  - **The SMP timer is not at risk.** The Security Manager Timer fails a procedure after 30 s
    (Core v6.2 Vol 3 Part H §3.4). A pairing contains at most one in-place key generation and one
    DH, well under a second together.
  - **Why a gate, not an argument.** The SDC's public documentation does not say which link-layer
    work needs the low-priority context: `softdevice_controller.rst` is silent, and `sdc.h` and
    `sdc_soc.h` place only the host callback and `rand_poll` there. Nothing published guarantees
    that connection upkeep runs entirely in MPSL's priority-0 handlers, so the gate sets up the
    conditions under which a stalled low-priority context would break a link, and each run proves
    it met them (Exercise checks):
    - the shortest supervision timeout, 100 ms (Core v6.2 Vol 6 Part B §4.5.2), far below a block;
    - a procedure with an instant landing inside the block. The central "should allow a minimum of
      6 connection events" before the instant (§5.5), about 53 ms at the 8.75 ms the runs with an
      update start from, and a peripheral that
      sees an LL_CONNECTION_UPDATE_IND instant in the past "shall consider the connection to be
      lost" (§5.5.1). The central's controller need not send that PDU straight after its host's
      LE Connection Update: when both controllers support the Connection Parameters Request
      procedure, "either device should use that procedure" (§5.1.1), and the central then picks
      the instant only after the nRF's controller answers its LL_CONNECTION_PARAM_REQ. The nRF host
      masks LE Remote Connection Parameter Request (the LE event mask in `host.zig:initialize`), so
      the nRF's link layer answers on its own: it either proceeds as if its host accepted, or
      rejects with Unsupported Remote Feature (0x1A) (§5.1.7.2), after which the central "may" use
      the Connection Update procedure (§5.1.1). Which of these the SDC does, and from which
      context, is unpublished (unverified); if the answer waits for the low-priority context, the
      instant falls after the block. So when the instant lands is not known in advance, and each
      run measures it;
    - ACL traffic from the peer through the block, so receive buffers fill and on-air flow control
      engages.

    The interval is 7.5 ms, the shortest baseline (BCV) value (Core v6.2 Vol 6 Part B §4.5.1),
    except before the update in the runs that make one (below); shorter values belong to the
    Shorter Connection Intervals feature (§4.6.50, `SDC_MEM_SHORTER_CONNECTION_INTERVALS` in
    `sdc.h`), which is not enabled.
  - **Gate.** On hardware, between the XIAO nRF52840 Sense (`selftest/ble_gate.zig`) and an
    ESP32-C6 peer (`selftest_ble_gate_peer.zig`). Every repetition starts from a new connection.
    Each run needs ten exercised repetitions (Exercise checks) within 30 attempts. A disconnect,
    MPSL assert or SDC fault in any attempt fails the gate. An attempt that fails an exercise check
    without one of those is "not exercised": it is reported and the run goes on. A run that does
    not reach ten exercised repetitions within its attempts fails the gate, and the report says
    which check was never met.

    Each run also records the longest SWI5-to-`service` gap, the difference of two RTC1 readings
    (the handler's `low_priority_pended_at` and `service`'s own). It leaves out the handler's entry
    latency, so it is a lower bound. Whether a pend waited out a block needs no comparison of
    times: after each provider call returns, before anything calls `service`, the gate reads
    `low_priority_pending`. Set means MPSL asked for low-priority work after the last `service`
    before the block cleared the flag, and was still waiting at the block's end; the report gives, per block, whether it was
    set and that pend's gap, so a short longest gap from a run whose blocks saw no pend is not read
    as a short wait.

    Both sides run this host, so the peer's traffic and its update are driven through the host
    API:
    - `Host.start_security()` is the first half of `secure`: the same checks and results, then the
      Session's `start` and one pass of the SMP queue, returning at once without waiting for
      encryption. `secure` becomes `start_security` followed by its existing wait loop. The peer
      then loops on `poll(0)` and its traffic call, reads its own Session's state
      (`host.security.?.state`), and calls `update_connection` at the run's trigger state.
    - A run with an update connects at 8.75 ms and the update moves the link to 7.5 ms (minimum
      equal to maximum). The interval must change, or no event-start gap marks the instant; it
      must shrink, so that the gap into the instant, at least the old interval (Exercise checks),
      cannot be taken for the new one. The 100 ms timeout exceeds (1 + 0) × interval × 2 at both
      values (§4.5.2).
    - `update_connection` blocks the peer until LE Connection Update Complete, so the peer's
      traffic pauses from the update until the instant.

    1. nRF central to the ESP32-C6 peripheral: `connect_address` with interval 7.5 ms (minimum and
       maximum), latency 0, supervision timeout 100 ms. The nRF discovers the peer and subscribes,
       and the peer notifies continuously from the subscription until encryption is on; the nRF
       then calls `secure`.
    2. nRF peripheral to the ESP32-C6 central: interval 8.75 ms (minimum and maximum), latency 0,
       supervision timeout 100 ms. The central discovers the nRF, calls `start_security`, and sends
       Write Commands (`write(…, true)`) continuously. When its Session reaches `public_key` (its
       Pairing Public Key is then queued to the controller) it calls `update_connection` to 7.5 ms,
       aiming the instant at the nRF's DH, which the nRF runs on receiving that key.
    3. Runs 1 and 2 with no prepared key. In run 2's form the central calls `update_connection`
       right after `start_security` returns (its Pairing Request is then queued), aiming the
       instant at the nRF's in-place key generation, which runs on receiving the request.
    4. nRF advertising connectably while `prepare_keys` runs; the ESP32-C6 central, initiating
       before the nRF starts advertising, connects with run 1's parameters.

  - **Exercise checks.** A repetition is exercised only if it shows that it met its conditions.
    Every time a check compares is on one clock, the nRF gate image's TIMER1 counting microseconds
    from the crystal (the image holds `hal.ble.hfclk_request()` for the whole run). Each time is
    either captured by hardware at its event or bounds its event from the side the check needs.
    No check uses the order in which a poll notices two events (`DRIVER_DESIGN.md` §5).
    - **Block start and end.** The gate wraps the nRF provider: its `key_pair_fn` and `dh_fn`
      trigger a TIMER1 capture just before calling `crypto.zig` and just after it returns. Between
      the two captures the foreground runs nothing else, so `service` does not run there. In run 3
      a repetition has two blocks, the in-place key generation and the DH.
    - **Event-start log.** Once the host reports LE Connection Complete (in run 4, once advertising
      has started and before `prepare_keys`) the gate image calls Set Event Start Task
      (`sdc_hci_cmd_vs_set_event_start_task`, `sdc_hci_vs.h`) for the connection (in run 4, the
      advertiser). The SDC then triggers the given task "right before the first radio activity of
      a timing-event". The task is EGU0's `TASKS_TRIGGER[0]`; a PPI channel below 17 connects
      `EVENTS_TRIGGERED[0]` to TIMER1's `TASKS_CAPTURE[0]`, and the EGU0 interrupt (priority 2)
      clears the event and copies the capture into the gate's log before the next event starts. A
      capture the interrupt misses is overwritten, which merges two gaps into one at least twice
      the interval: it can fail a check below, never pass one. TIMER1, EGU0 and PPI channels 0–16
      are outside the resources MPSL and the SDC reserve (`mpsl.rst`, `softdevice_controller.rst`,
      `SDC_PPI_CHANNELS_USED_MASK` in `sdc_soc.h`). Unpublished (unverified): from which context
      the SDC triggers the task, and how long before the radio activity. Were it the low-priority
      context, no event would be logged inside a block and the checks that use the log would fail,
      not pass; the trigger's jitter is held to the gap tolerance below, and the report gives every
      gap. The vendor Connection Anchor Point Update and QoS Connection Event reports carry
      per-event data too, but "if the application does not pull a report in time, it will be
      overwritten" (`sdc_hci_vs.h`), and nothing pulls during a block.
    - **Packet times.** The gate also wraps the transport: after each `receive` that returns an
      ACL packet it triggers a TIMER1 capture. The packet was in the controller before that capture.

    In the table, S and E are a block's start and end captures, and e_n is the start of logged
    event n. The report gives each repetition's margin for each check.

    | Condition | Runs | Check | Why it is sound |
    | --- | --- | --- | --- |
    | Block longer than the supervision timeout, on a live link | 1, 2, 3 (every block) | E − S above 100 000 µs; the host connected at S; no Disconnection Complete before the app's own Disconnect ends the repetition | the block holds the foreground, so `service` does not run for its length; a link lost before or during the block reports Disconnection Complete afterwards |
    | Instant inside the block | 2; 3 in run 2's form, either block (the update aims at the key generation; the report names the block) | in the log since the connection, the first gap of 7 500 ± 500 µs starts at event k, and every earlier gap is at least 8 250 µs; e_(k−1) is after S and e_(k+1) before E | before the instant the gap is connInterval_OLD (8.75 ms); the gap into the instant is at least connInterval_OLD + transmitWindowOffset, where the transmit window starts, with the offset at least 0, less the change in the nRF's window widening (§4.2.4), which like the trigger's jitter must stay inside the tolerance; after it, connInterval_NEW (Core v6.2 Vol 6 Part B §5.1.1). Only an instant changes the interval and the update shortens it, so no gap before the instant falls within 500 µs of 7.5 ms. The instant is event k, or event k − 1 when the nRF first received the update PDU at the instant and so started that event on the old schedule (§5.1.1 note); either way it starts between e_(k−1) and e_k. All three times are TIMER1 captures, so the instant lies inside the block, and so does the first gap at the new interval after it |
    | Receive buffers full when the block ends, with the peer still sending | 1; 3 in run 1's form, every block | the ACL packets whose capture comes before the first logged event start after E number at least the link's `rx_packet_count` (`SDC_CFG_TYPE_BUFFER_CFG`, `sdc.h`) | nothing drains during the block, so those packets were all in the controller when its first event after E began, which means they arrived in events that started by E (some may predate S). A full set of buffers means further packets met on-air flow control, and the peer was still offering them: it stops only once encryption is on, which needs the nRF's DHKey check after the block. Unverified (`sdc.h` says only "Link Layer RX packet count per link"): that the SDC holds no ACL data beyond those buffers, and that all of them take data; if it keeps one back, correct runs return one fewer and this check fails until this row changes. In runs 2 and 3 in run 2's form the peer pauses its traffic from its update to the instant, so the count is reported, not required |
    | A connection live through more than a supervision timeout of the block | 4 | t_a, the last advertising event start in the log; E − max(S, t_a + 21 000 µs) above 100 000 µs; LE Connection Complete follows; no Disconnection Complete before the app's own Disconnect | advertising ends at a CONNECT_IND (§4.4.2.3); nothing else stops it here, since the host is blocked and legacy advertising has no duration, so the connection came from the last advertising event. Its CONNECT_IND answers one of that event's ADV_INDs, which start at most 10 ms apart (§4.4.2.3), and the last ADV_IND, T_IFS (§4.1.1) and the CONNECT_IND take under 1 ms together on the LE 1M PHY, the only one those PDUs use (§2.3, at most 47 octets each on air, §2.1). So the connection exists from t_a + 21 ms at the latest, and the block held the foreground for more than 100 ms of its life |

    If any run fails, the fallback is a resumable scalar multiplication that calls `service`
    between steps, which gets its own review.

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
    `TASKS_START` store take effect before the `tail` store.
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
    `hal/radio/ieee802154.zig` allows for an RNG restart (timing table). Neither waiter calls
    `service`: `rand_poll` already runs in the foreground (from `service` or an SDC call, Execution
    context), and the provider's wait is part of the provider's block. So takes never nest, and the
    ring has one consumer at a time. Past the deadline `rand_poll` resets (it has no error return
    and "must block until length bytes" are written, `sdc_soc.h`), and `random_fn` returns
    `CryptoFailed`.
  - **Size.** `pool_size` is a power of two no smaller than both the largest `rand_poll` request the
    self-test logs and the provider's largest back-to-back draw. In `negotiate` the provider draws 4
    bytes per passkey sample, then 32 per key-pair attempt: usually 36 bytes back to back, more only
    after a rejected sample (up to 16 passkey samples, `smp.zig`; up to 2 key-pair attempts, as
    `selftest_p256` draws them). It also draws 16 bytes per nonce: one nonce per pairing for Just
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
  as short, so a path the runs never reached cannot pass for a short one. A BASEPRI section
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
       these are Disconnect, LE Create Connection, LE Connection Update and LE Enable Encryption,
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
  Create Connection; `update_connection(parameters)`, central only, sends it in LE Connection Update
  (Core v6.2 Vol 4 Part E §7.8.18) and blocks until one of these ends:
  - no connection: `NoConnection`, unsent; the local role is peripheral (the host records the
    role from LE Connection Complete): `Unsupported`, unsent;
  - a non-zero Command Status: `CommandFailed` after the drain (Reply slot), `last_hci_status`
    holding the status;
  - LE Connection Update Complete (§7.7.65.3) for the connection with status 0: success, and the
    host takes the new supervision timeout from it as today;
  - the same event with a non-zero status: `CommandFailed`, `last_hci_status` holding the status;
  - Disconnection Complete for the connection: `Disconnected`. A peripheral that sees the instant
    in the past drops the link and reports Instant Passed (0x28, Vol 6 Part B §5.5.1), so on the
    central that failure arrives as a disconnection, not as an update status;
  - none of these by the deadline: `Timeout`. The Connection Update procedure has no Link Layer
    timeout (Vol 6 Part B §5.2), and the central's controller chooses how far ahead the instant is
    (§5.5 asks only for at least 6 events), so a deadline of the supervision timeout plus
    `procedure_timeout_ms`, as `disconnect` uses, could expire before a valid instant at long
    intervals. When both controllers support the Connection Parameters Request procedure, "either
    device should use that procedure" (§5.1.1), and its 40 s procedure response timeout ends in a
    lost link (§5.2). The deadline is therefore 40 s plus the larger of the old and new supervision
    timeouts plus `procedure_timeout_ms`: a backstop, since a working controller ends the call with
    one of the events above. After a `Timeout` a late LE Connection Update Complete is handled by
    the event path as today.

  Each end has a host test. `ConnectionParameters.default` is today's hard-coded set (30–50 ms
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
  connection completed), LE Connection Update, LE Enable Encryption and LTK Request (Negative) Reply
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
  - LE Connection Update, LE Enable Encryption, the LTK replies and advertising enable see the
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

All fields are in `Ble` except `owner` and `period` (module variables) and the host's key slot in
the last row.

| Field | Written by | Read by | Guard |
| --- | --- | --- | --- |
| `owner` (module) | `Ble.init` once, at step 0 | SWI5 and RNG handlers, MPSL and SDC callbacks: the only glue field they check | critical section on write; never cleared; set before any line is enabled |
| `low_priority_pending` | SWI5 handler (set), `service` (clear) | SWI5 handler (was it clear?); `service` | atomic; cleared before the process call |
| `low_priority_pended_at` | SWI5 handler, only when it finds the flag clear, with an RTC1 reading through `time.zig:read_unchecked` (no `time_ready` check) | `service`, after clearing a set flag | written before the flag is set (release) and read after it is cleared (acquire); the handler runs to completion above the foreground |
| `entropy.bytes` (ring) | RNG handler, the slot at `head` only | take (`rand_poll`, `random_fn`), slots from `tail` to `head` only | the counters below: a slot is written only while outside `tail`..`head`, and read only inside it |
| `entropy.head` | RNG handler | RNG handler; take | single writer; atomic store with release after the byte, load with acquire in the take |
| `entropy.tail` | take | take; RNG handler (room check) | single writer; atomic store with release after the copy, load with acquire in the handler |
| RNG task state (hardware) | RNG handler (`TASKS_STOP` at full); take (`TASKS_START` after every `tail` store) | none: nothing branches on it | ordering: a barrier keeps the start after the `tail` store, so a stop by the handler before the store is undone, and a handler after the store sees the room (Entropy pool) |
| `period` (`hal.time`, module) | RTC1 handler | every `hal.time` call | atomic, as today (`time.zig`); only its RTC moves |
| `phase` | foreground | foreground; no handler or callback reads it | foreground only |
| `calibration_due_us` | `service` | `service` | foreground only |
| `reply` (one encoded event) | `send_command` | `receive` | foreground only |
| `hfclk_requests` (count) | `hfclk_request` and `hfclk_release` | same | foreground only; the first request calls `_src_request`, the last release calls `_src_release` |
| `pool` | SDC after `sdc_enable` | SDC | owned by the SDC for the boot |
| `Host.next_keys`, then `Session.prepared` (host) | `prepare_keys` (fill, no connection); LE Connection Complete that creates a Session (move into it; with no Session the key stays); Disconnection Complete (move an untaken key back); `negotiate` (take) | `negotiate` | foreground only; one copy, zeroed at its source on every move |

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
| `hfclk_request`, `hfclk_release` | `NotInitialized` | run | run | `NotInitialized` | run | unreachable |
| `hal.time` (any call) | panic (precondition) | run | run | panic (the RTC never started) | run | unreachable |
| `temperature` | `NotInitialized` | run | run | `NotInitialized` | run | unreachable |
| provider `random_fn`, `key_pair_fn` | `CryptoFailed` (no entropy pool) | run; `CryptoFailed` past the entropy deadline | same | `CryptoFailed` (no entropy pool) | same as `mpsl_only` | unreachable |
| provider `dh_fn` | run (needs no entropy) | run | run | run | run | unreachable |
| any of these from an interrupt handler | contract violation; unchecked | same | same | same | same | same |

The `faulted` column is unreachable because `faulted` is not a phase any call can observe: once
interrupts are disabled, only the library or the glue's reset path runs, and neither calls an
entry point before the reset.

The `uninitialized` and `init_failed` columns have host tests that call every entry point in that
phase. The `hal.time` and `transport.now` cells are tested through `time_ready`, whose false result
is the panic; a host test cannot catch a `@panic`, so the panic call itself is not host-tested. A
host created on the nRF transport before `Ble.init` therefore panics on its first timed call; the
app calls `Ble.init` first.

The host's key-slot entry points, by connection state:

| Call | no connection, slot empty | no connection, slot full | connected |
| --- | --- | --- | --- |
| `prepare_keys` | run: one key generation (blocks) | return at once | `Busy` |
| `configure_security` | run | run (the slot is kept) | `Busy` (today's rule) |
| pairing (`negotiate`) | n/a | n/a | take the Session's key, or generate in place (blocks) |

`prepare_keys` before `configure_security` returns `Unsupported` in every column.

### 5. Timing budget

Every P-256 row and both entropy wait rows are blocks of `service` and of every other foreground
poller.

| Quantity | Value | Source | Used in |
| --- | --- | --- | --- |
| `service` latency after SWI5 | target 2 ms; hard limit "a few 100 ms" | `mpsl.rst`; `mpsl.h` | the transport loop; measured by the self-test and the pairing gate |
| P-256 key pair / DH | about 242 ms / 250 ms, worst of the self-test's rounds; key generation and DH as the provider runs them, excluding the entropy wait (the pool is filled before each timed call), with MPSL not running | `selftest_p256`, XIAO nRF52840 Sense, ReleaseSmall, timed with `hal.time` | the three rows below |
| Key generation in `prepare_keys` | one key pair; no connection exists, but a connectable advertiser can accept one during it | key pair figure above | gate run 4 |
| Key generation in place, inside pairing | one key pair on a live link; only when no key was prepared | key pair figure above | gate run 3 |
| DH inside pairing | one DH on a live link, every pairing | DH figure above | gate runs 1–3 |
| SMP timer | 30 s per procedure | Core v6.2 Vol 3 Part H §3.4 | holds at most one in-place key pair and one DH |
| Gate connection interval | 7.5 ms, the shortest baseline (BCV) value; runs with an update start at 8.75 ms and move to 7.5 ms; Shorter Connection Intervals not enabled | Core v6.2 Vol 6 Part B §4.5.1, §4.6.50; `sdc.h` | pairing gate |
| Gate supervision timeout | 100 ms, the minimum; must exceed (1 + latency) × interval × 2 | Core v6.2 Vol 6 Part B §4.5.2 | pairing gate; `ConnectionParameters` check |
| Events before an instant | at least 6 (about 53 ms at 8.75 ms), a "should"; no upper bound. With the Connection Parameters Request procedure the instant also waits for the nRF controller's answer, from a context the SDC does not document | Core v6.2 Vol 6 Part B §5.5, §5.1.1, §5.1.7.2 | why gate runs 2 and 3 measure the instant instead of predicting it |
| Event-start gaps around an instant | before it 8.75 ms (connInterval_OLD); into it at least 8.75 ms + transmitWindowOffset (offset 0 to connInterval_NEW); after it 7.5 ms. The check takes 7 500 ± 500 µs as the new interval and at least 8 250 µs before it; the trigger's offset from the radio activity is unpublished, and the report gives every gap | Core v6.2 Vol 6 Part B §5.1.1; `sdc_hci_vs.h` (Set Event Start Task) | instant exercise check, gate runs 2 and 3 |
| ACL receive buffers per link | `rx_packet_count`, set in enable step 3; whether all of them take data is unverified | `sdc.h` (`SDC_CFG_TYPE_BUFFER_CFG`) | traffic exercise check, gate runs 1 and 3 |
| Advertising event start to the connection | at most 21 ms: two ADV_IND spacings of at most 10 ms, then the last ADV_IND, T_IFS (150 µs) and the CONNECT_IND, under 1 ms together on LE 1M | Core v6.2 Vol 6 Part B §4.4.2.3, §4.1.1, §2.1, §2.3 | gate run 4's exercise check |
| Gate attempts per run | ten exercised repetitions within 30 attempts | design choice: the instant and the run-4 connection land where the peer's controller and the SDC put them | pairing gate |
| `update_connection` backstop | 40 s + the larger supervision timeout + `procedure_timeout_ms` (2 s); a working controller ends the call earlier with an event | Core v6.2 Vol 6 Part B §5.2 (40 s procedure response timeout; none for Connection Update); `host.zig` | `update_connection` |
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
| Provider draws | 4 bytes per passkey sample and 32 per key-pair attempt, back to back in `negotiate` (36 bytes, more only after a rejected sample); 16 per nonce, one per pairing, or one per round over Passkey Entry's 20 rounds, each round at least a Confirm and Random exchange on air | `smp.zig`; Core v6.2 Vol 3 Part H §2.3.5.6.3 | entropy pool size |
| Provider `random_fn` wait | none when the pool holds the draw; otherwise as the `rand_poll` row, about 4 ms for 32 bytes from an empty pool, deadline 16 × that typical figure; past it `CryptoFailed`. Part of the provider's block of `service` | the RNG row | `random_fn`; `prepare_keys` and pairing errors |
| `mpsl_temperature_get` | about 50 µs | `mpsl_temp.h` | `temperature` |
| Longest PRIMASK section | unmeasured | open question | self-test report |

The synthesized LF source is not offered.

### 6. Spec rules

| Clause | Rule | Host test |
| --- | --- | --- |
| Core v6.2 Vol 4 Part E §5.4.1 | Command packet: opcode (2), length (1), parameters; length matches the packet | `hci_command: header length disagrees with the packet` |
| Vol 4 Part E §7 (per-command sections) | Fixed parameter size per command; a mismatch returns 0x12 without calling the SDC | `hci_command: wrong parameter length for every table opcode` |
| Vol 4 Part E §7.7.14 | Command Complete: credits, opcode, then status and return parameters | `hci_command: command complete layout per opcode` |
| Vol 4 Part E §7.7.15 | Commands completed by a later event get Command Status, never Command Complete | `hci_command: disconnect, create connection, connection update and enable encryption get command status` |
| Vol 4 Part E §7.7.15 | Unknown opcode: Command Status 0x01 | `hci_command: unknown opcode` |
| Vol 4 Part E §4.1.1 | No ACL data beyond the controller's buffer count | existing host credit tests, moved with the host |
| Vol 4 Part E §7.8.12, §7.8.18; Vol 6 Part B §4.5.2 | Connection parameters in range, minimum not above maximum, timeout larger than (1 + latency) × interval maximum × 2; otherwise refused unsent | `host: connection parameters outside the spec are refused`, `host: default connection parameters are unchanged` |
| Vol 4 Part E §7.8.18, §7.7.65.3; Vol 6 Part B §5.2, §5.5.1 | A central's connection update ends on LE Connection Update Complete (status 0 or not), a failed Command Status, Disconnection Complete, or the backstop deadline | `host: update_connection succeeds on complete`, `host: update_connection fails on a non-zero command status`, `host: update_connection fails on a non-zero complete status`, `host: update_connection reports a disconnection`, `host: update_connection times out at the backstop`, `host: update_connection is refused unsent without a connection or as peripheral` |
| Vol 6 Part B §1.3.2.1 | Static random address: top two bits 11; the rest not all 0 or all 1 | `identity: FICR address becomes a valid static address` |
| Vol 3 Part H §2.2 | SMP address inputs carry the address type used on air | `identity: random-static identity changes own-address fields and SMP inputs` |
| Vol 3 Part H §2.3.6 | A key pair serves one pairing attempt, successful or failed; never a second | `smp: a prepared key is taken by one pairing and never reused, for success, failure, timeout and disconnect`, `host: an untaken key survives disconnection`, `host: a type-2 peer leaves the key slot full` |
| `smp.zig` design (one procedure per connection), not a spec rule; Vol 3 Part H §3.4 requires a new physical link only after an SMP timeout | One pairing per connection | `smp: a second Pairing Request on one connection is refused and generates no key` |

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

Consumers: `smp.Session` (nonces, the passkey, the key pair in `negotiate`, the DH) and
`Host.prepare_keys`. Providers: `smp_hardware.zig` on the ESP32-C6 ECC block, `crypto.zig` on the
nRF, and the host tests' deterministic provider.

| Consumer call | Interface call | When |
| --- | --- | --- |
| `Host.prepare_keys` | `key_pair_fn` | app's choice, no connection |
| `Session.negotiate`, no prepared key | `key_pair_fn` | pairing feature exchange |
| `Session.negotiate`, Passkey display | `random_fn` (4 bytes, rejection-sampled) | pairing feature exchange |
| nonce for each confirm round | `random_fn` (16 bytes) | pairing |
| DHKey | `dh_fn(private, peer_public)` | after the peer's Pairing Public Key |

- **Correlation:** none needed; every call is synchronous and returns its result.
- **Buffer lifetime:** `random_fn` writes the caller's buffer before returning; key pairs and DH
  results return by value, and the consumer zeroes private keys and shared secrets when done.
- **Event completeness:** each call returns its result or `CryptoFailed`. The Session aborts the
  pairing with Pairing Failed (Invalid Parameters) when `dh_fn` refuses the peer's key, and returns
  the error to its caller when `random_fn` or `key_pair_fn` fails.
- **Notification:** none.
- **Argument rules:** `dh_fn` receives the peer's coordinates untrusted and must refuse a point off
  the curve; `key_pair_fn` never returns the Core v6.2 Vol 3 Part H §2.3.5.6.1 debug private key.
  Each key pair the consumer receives is used for one pairing attempt (§2.3.6); the provider holds
  no key state.
- **Blocking:** every call blocks its caller until done. The nRF provider's `key_pair_fn` and
  `dh_fn` take the P-256 times in the timing table, plus, for `key_pair_fn`, any entropy wait;
  `random_fn` waits only for bytes the entropy pool lacks, up to the entropy deadline, and returns
  `CryptoFailed` past it (Entropy pool). The C6 provider's ECC times are unmeasured.
- **Unavailable:** the nRF provider's `random_fn` and `key_pair_fn` return `CryptoFailed` in
  `uninitialized` and `init_failed`, where the entropy pool was never started (Init order step 7),
  rather than waiting on an RNG that is not running; `dh_fn` needs no entropy and runs in every
  phase.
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
  the drain before `CommandFailed`, the key slot, connection parameters, `update_connection` and
  `start_security` (Code map). ESP's controller takes raw HCI packets, so it needs no dispatcher.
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
  host task, compile-time peripheral ownership, polled HFCLK, and timeslot flash. Its MPSL-preserving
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
- [USB device stack](usb-device.md): HFXO ownership rule and the foreground-block rule for BLE
  images.

### Docs the implementation PR updates

`AGENTS.md` rule 8 puts these in the same PR as the code:

- `ARCHITECTURE.md`: `HCI_Transport.zig` and `SMP_Crypto.zig` in the `base/` list, `ble/` (the
  host) in the drivers codemap, and a sentence in the IEEE 802.15.4 section saying why the BLE host
  lives in `drivers/` rather than `modules/` (Host location).
- [interrupts.md](interrupts.md): an nRF BLE row in the singleton routing table (`owner: ?*Ble`,
  `AlreadyInitialized`, none: held for the boot) and in the interrupt-to-foreground table (SWI5 as
  a wakeup flag, work in `service`; RNG filling the entropy ring that the foreground drains).
- [usb-device.md](usb-device.md): the HFCLK rule (Resource ownership) and the rule that a P-256
  operation stops USB polling for its duration (Execution context).
- [base-interfaces.md](base-interfaces.md): the `HCI_Transport` and `SMP_Crypto` contracts.

## Evidence

Planned; each item names the test the implementation adds. Each host test that injects an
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
  read through `get_time_since_boot` would take the panic branch).
- Ownership: host tests that PPI channels 17–31 and group masks touching them are refused, and a
  compile-time test that a BLE image's `Timer` and `Rtc` lack `.timer0` and `.rtc1`.
- Entropy pool: host tests with a fake RNG for refill, drain, a request larger than the pool, both
  deadlines (`rand_poll` resets, `random_fn` returns `CryptoFailed`), the handler stopping at full
  before and after the take's `tail` store (the RNG is running after the take in both), and a byte
  latched after a stop, and the handler entered with `EVENTS_VALRDY` clear (returns, stores
  nothing).
- `update_connection`: a host test for each end (Connection parameters).
- `start_security`: `host: start_security returns after one SMP pass, and secure equals
  start_security plus its wait` (the same results for every refusal, the Session started, one
  pass of the SMP queue, no wait for encryption).
- Init failure: host tests for `AlreadyInitialized` (nothing touched) and `MpslInit` (the five MPSL
  lines and SWI5 disabled and unpended before the phase becomes `init_failed`, the RNG line never
  enabled), and that `-NRF_EPERM` from `mpsl_init` resets without touching a line and a non-zero
  latency return resets.
- Identity, connection parameters, the key slot, and every member of the reply-reorder class in
  both arrival orders: host tests in `drivers/src/ble/`.
- Moved host: its existing tests run from `drivers/src/ble/`; `smp_bond_test.zig` still runs from
  the ESP port's `zig build test` against the moved `smp_bond.zig`; the ESP BLE examples still
  build, and their behavior is unchanged.
- Off means unchanged: `scripts/image_compare.sh` in the PR.
- On hardware (XIAO nRF52840 Sense):
  - P-256 timing: `selftest_p256` gave the timing table's figures. It times key generation and DH
    as the provider runs them, excluding the entropy wait, which the `rand_poll` and pool rows
    budget. It calls `crypto.zig` once that exists.
  - Advertise and accept a connection from a PC.
  - Scan for and connect to an ESP32-C6 running the existing `ble_peripheral` example.
  - The pairing gate, all four runs, every attempt with its exercise checks and their margins and
    every event-start gap (Latency target and P-256).
  - Report the LFCLK source, the longest masked interval per call site (sites never entered
    listed as unmeasured), the longest SWI5-to-`service` gap (a lower bound) with, per block,
    whether a pend was still waiting at its end,
    every `rand_poll` request size, and every provider draw with the pool's fill level at the draw.

## Open questions

- Flash writes while MPSL runs need a timeslot backend (nrf-mpsl `flash.rs` is the model). The KV
  store ([#45](https://github.com/valthon/microzig/issues/45)) depends on it.
- The bound MPSL tolerates on PRIMASK sections is unpublished. Measure first; a BASEPRI section is
  the fallback.
- Keeping a fault site across the reset needs a no-init RAM region, which the linker does not have
  yet.
- Low-power waiting needs a deadline wake in `hal.time`; the transport polls until then.
- The entropy pool size waits on the self-test's log of `rand_poll` requests and provider draws.
- 802.15.4 coexistence, as above, needs its own reviewed table changes.
