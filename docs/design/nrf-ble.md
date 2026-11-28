# nRF52840 Bluetooth LE over the SoftDevice Controller

Covers: port/nordic/nrf5x/build.zig, port/nordic/nrf5x/build.zig.zon, port/nordic/nrf5x/src/hal.zig, port/nordic/nrf5x/src/hal/time.zig, port/nordic/nrf5x/src/hal/clocks.zig, port/nordic/nrf5x/src/hal/timer.zig, port/nordic/nrf5x/src/hal/rtc.zig, port/nordic/nrf5x/src/hal/ppi.zig, port/nordic/nrf5x/src/hal/temp.zig, port/nordic/nrf5x/src/hal/nvmc.zig, port/nordic/nrf5x/src/hal/usbd.zig, port/nordic/nrf5x/src/hal/radio/ble/, drivers/src/base/HCI_Transport.zig, drivers/src/base/SMP_Crypto.zig, drivers/src/ble/, drivers/src/root.zig, port/espressif/esp/src/hal/radio/bluetooth.zig, port/espressif/esp/src/hal/radio/ble/, examples/nordic/nrf5x/src/selftest/p256.zig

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
| `drivers/src/ble/` | The host, moved from `port/espressif/esp/src/hal/radio/ble/` (`host.zig`, `protocol.zig`, `gatt.zig`, `smp.zig`, `smp_bond.zig`, `smp_crypto.zig`, tests), exported as `microzig.drivers.ble`. Imports only `std` and `drivers.base`. Host changes, each specified below: the identity setting; the drain before `CommandFailed` (Reply slot); the key slot `Host.next_keys` with `Host.prepare_keys` and the matching `smp.Session.init` argument (Key pair); a `ConnectionParameters` argument on `connect_address` and `connect_named`; and `update_connection` (LE Connection Update, 0x2013) for a central. |
| `port/espressif/esp/src/hal/radio/bluetooth.zig` | Keeps `Controller`; `transport()` returns an `HCI_Transport`. `host` stays as a re-export of `microzig.drivers.ble.host`, so ESP build files do not change. The ESP examples that call `connect_address` or `connect_named` pass `ConnectionParameters.default`, which is today's parameter set, so their behavior does not change. `smp_hardware.zig` implements `SMP_Crypto` on the C6 ECC block. |
| `port/nordic/nrf5x/src/hal/radio/ble.zig` | `Ble`: the caller-owned handle (state, SDC pool, reply slot), `init` (MPSL), `enable` (SDC), `service`, `transport()`, HFCLK and temperature. One routing pointer `owner: ?*Ble`. |
| `port/nordic/nrf5x/src/hal/radio/ble/hci_command.zig` | Pure: validate an HCI command packet, call the matching `sdc_hci_cmd_*` through a function table, encode Command Complete or Command Status. |
| `port/nordic/nrf5x/src/hal/radio/ble/memory.zig` | Pure: comptime pool bound for the role configuration. |
| `port/nordic/nrf5x/src/hal/radio/ble/entropy.zig` | RNG pool filled by the RNG interrupt; serves `rand_poll` and the SMP provider. |
| `port/nordic/nrf5x/src/hal/radio/ble/crypto.zig` | `SMP_Crypto` for the nRF: randomness from the pool, `std.crypto` P-256 in software. |
| `port/nordic/nrf5x/src/hal/time.zig:time_ready` | Pure: whether a `hal.time` call may proceed, from the BLE option and whether the RTC has started; the panic below is its false branch. |
| `port/nordic/nrf5x/build.zig:with_ble` | Build-time opt-in: derives a target whose HAL imports the translated SDC/MPSL headers and links the libraries. |

## Invariants

### Opt-in

- **Host location.** The host goes to `drivers/src/ble/`, not `modules/`. `ARCHITECTURE.md`
  reserves `modules/` for packages MicroZig does not depend on, and its IEEE 802.15.4 section puts
  protocol stacks that sit on a base interface there: an OpenThread wrapper over
  `IEEE802154_Radio`. The BLE host differs: it is MicroZig's own Zig code, not a wrapped external
  stack, and the ESP HAL depends on it (the `host` re-export that keeps ESP build files unchanged).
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
  the base and head commits and compares the SHA-256 of each image. The PR reports the result.
- **Undefined symbols.** The libraries' imports (libc and `__aeabi_*` helpers) cannot be read from
  the headers. The BLE example's link is the gate: a missing symbol fails the build, and the
  implementation lists what it provides.

### Lifetime and state

- **One handle, one routing pointer.** All state lives in a stationary caller-owned `Ble`. The
  SWI5 handler and the MPSL and SDC callbacks, which have no context argument, reach it through
  `owner: ?*Ble`. `Ble.init` sets `owner` under a critical section, and a second owner is rejected.
  Nothing is torn down (the handle is held for the boot, as ESP BLE is), so the pointer never
  clears. This is the singleton routing exception in `ARCHITECTURE.md`, in the form ESP Wi-Fi and
  ESP-NOW use (`owner`, second owner rejected; [interrupts.md](interrupts.md)). Every routed
  handler checks `owner` and `phase` before touching the handle.
- **MPSL starts in `Ble.init`, not `hal.init`.** In a BLE image `hal.init` leaves CLOCK, RTC0 and
  `hal.time` alone. `Ble.init` does the whole bring-up, so it does not matter whether the app
  overrides `init` (`core/src/microzig.zig:microzig_main` runs `root.init` instead of `hal.init`
  when the app has one). In a BLE image, a `hal.time` call before `Ble.init` has started the RTC
  panics with "hal.time before hal.ble init", because `sleep_us` and every deadline spin on a clock
  that would never advance (`time.zig:sleep_us`). The check is the pure predicate
  `time.zig:time_ready`. MPSL is not running yet, so a hang there leaves no radio timing undefined.
  The order is:
  1. VTOR (below).
  2. Set all priorities (below).
  3. Clear pending on SWI5.
  4. `mpsl_init(&lfclk, SWI5_EGU5, assert_handler)`. It enables the reserved lines, POWER_CLOCK and
     SWI5 itself (`mpsl.rst`, Interrupt configuration), so the glue enables none of them.
  5. `mpsl_clock_hfclk_latency_set`.
  6. `hal.time` on RTC1.

  nrf-mpsl sets the low-priority line's priority and unpends it before `mpsl_init`
  (`nrf-mpsl/src/mpsl.rs:new`).
- **Init failure.** `Ble.init` returns `AlreadyInitialized` (another owner), `MpslInit` (`mpsl_init`
  returned `-NRF_EPERM` or `-NRF_EINVAL`, `mpsl.h`) or `ClockConfig` (the latency call failed; the
  glue then calls `mpsl_uninit`). On either MPSL error MPSL is not running: the glue disables and
  unpends the five MPSL lines and SWI5, leaves VTOR pointing at the image's table (harmless), and
  sets `phase = init_failed`. `hal.time` never started (step 6 was not reached). `owner` stays set
  so the handle cannot be reused. These are configuration errors (bad LF config), so the handle is
  terminal until reset. `init_failed` is a phase of its own because nothing in it may call MPSL;
  `failed` (an `enable` error) keeps MPSL running.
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
  whose `run()` calls the process (`nrf-mpsl/src/mpsl.rs`). Here the SWI5 handler sets
  `owner.low_priority_pending` (atomic, release) and returns. `Ble.service()` clears the flag
  before calling `mpsl_low_priority_process`, so a pend during the call is kept, and it makes the RC
  calibration call when due. Callbacks run "in the same execution priority as
  `mpsl_low_priority_process`" (`mpsl_clock.h`, `sdc.h`, `sdc_soc.h`); with one foreground context,
  that is the foreground, inside `service`. That includes `rand_poll`, which "must block until
  length bytes of random numbers were written" (`sdc_soc.h`), so its wait is part of `service`'s
  latency (timing table).
- **Who calls `service`.** The nRF transport calls it before every `sdc_hci_get` and on every pass of
  its receive wait. The wait polls (service, `sdc_hci_get`, clock) without `WFE`: `hal.time` arms no
  compare at a caller's deadline (its RTC interrupt fires only at the 23-bit midpoint and overflow,
  `time.zig:init`), so a `WFE` could sleep past the deadline. Low-power waiting needs a deadline wake
  in `hal.time` and is out of scope. A host blocked in `poll`, `connect` or a GATT procedure
  therefore keeps MPSL serviced. An app doing other work calls `hal.ble.service()`. Interrupt
  handlers never call MPSL, the SDC or `service`; with one foreground context, that is the whole
  synchronization rule.
- **One context, so a long call stalls every poller.** While a foreground call runs, nothing else
  in the foreground does: not `service`, not the USB stack's `poll`
  ([usb-device.md](usb-device.md): "Poll regularly in foreground"), not the app's own loop. Every
  P-256 operation below is such a call, for its whole duration. [usb-device.md](usb-device.md)
  gains a timing row saying so in the same PR, next to the HFCLK rule.
- **Latency target and P-256.** The two sources disagree: "as soon as possible (at least within a
  couple of ms)" (`mpsl.rst`) and "within reasonable time (a at least a few 100 ms)"
  (`mpsl.h:mpsl_low_priority_process`). The design takes 2 ms as the steady-state target and the
  header's few hundred ms as the hard limit. Measured on the XIAO nRF52840 Sense in ReleaseSmall by
  the first version of the `selftest_p256` self-test, `std.crypto` P-256 took about 233 ms for a key
  pair and 241 ms for a DH. That run timed the multiplications alone, with MPSL not running; the
  provider also decodes, validates and encodes points, and under BLE MPSL's priority-0 handlers
  pre-empt the arithmetic, so the blocks on a live link are longer than these figures. Neither fits
  the target, and every generation and every DH is a block of `service`, listed in the timing table
  with the gate that covers it:
  - **Key pair: prepared by the app, held by the `Host`.** Core v6.2 Vol 3 Part H §2.3.6: "A device
    shall generate a new public/private key-pair after every pairing (successful or failed)." The
    host keeps one slot, `Host.next_keys: ?KeyPair`. Only `Host.prepare_keys()` fills it, and only
    the app calls that, between connections: it returns `Busy` while a connection exists,
    `Unsupported` before `configure_security`, returns at once when the slot is full, and otherwise
    calls the provider's `key_pair_fn`, blocking for one key generation. The app calls it after
    `configure_security` and after each disconnection; the host never generates a key outside a
    pairing on its own.
    `smp.Session` lives only for one connection (created at LE Connection Complete,
    `host.zig`), and `Host` is returned by value, so a Session cannot point at the slot. The key
    moves by value instead: at LE Connection Complete the host passes the slot's contents to
    `smp.Session.init` (a new `prepared: ?KeyPair` argument) and zeroes the slot; at Disconnection
    Complete a key the Session did not take moves back. Exactly one copy exists at any time.
    `negotiate` takes the Session's key as its first step, before any check, and zeroes the field;
    when there is none it calls `key_pair_fn` in place, as every pairing does today. A taken key
    serves that one pairing attempt and is never returned, whether the attempt succeeds, fails,
    times out or loses its link. A second pairing on the same connection therefore always generates
    in place.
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
    that connection upkeep runs entirely in MPSL's priority-0 handlers, so the gate creates the
    conditions under which a stalled low-priority context would break a link:
    - the shortest supervision timeout, 100 ms (Core v6.2 Vol 6 Part B §4.5.2), far below a block;
    - a procedure with an instant landing inside the block. The central "should allow a minimum of
      6 connection events" before the instant (§5.5), about 45 ms at 7.5 ms, and a peripheral that
      sees an LL_CONNECTION_UPDATE_IND instant in the past "shall consider the connection to be
      lost" (§5.5.1);
    - ACL traffic from the peer through the whole block, so receive buffers fill and on-air flow
      control engages.

    The interval is 7.5 ms, the shortest baseline (BCV) value (Core v6.2 Vol 6 Part B §4.5.1);
    shorter values belong to the Shorter Connection Intervals feature (§4.6.50,
    `SDC_MEM_SHORTER_CONNECTION_INTERVALS` in `sdc.h`), which is not enabled.
  - **Gate.** On hardware, each run ten times; any disconnect, MPSL assert or SDC fault fails it, and
    each run records the longest SWI5-to-`service` gap:
    1. nRF central to an ESP32 peer: `connect_address` with interval 7.5 ms (minimum and maximum),
       latency 0, supervision timeout 100 ms; the peer notifies continuously from connection until
       encryption is on.
    2. nRF peripheral to an ESP32 central with the same parameters; the central sends Write
       Commands continuously, and sends LE Connection Update (`update_connection`, same interval)
       right after its Pairing Public Key, so the instant lands inside the nRF's DH.
    3. Runs 1 and 2 with no prepared key. In run 2's form the central sends the update right after
       its Pairing Request, so the instant lands inside the nRF's in-place key generation.
    4. nRF advertising connectably while `prepare_keys` runs; the ESP32 central connects during the
       generation with the parameters above and sends Write Commands.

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
  - ECB → `NVIC_SystemReset`. No owner of an ECB event is documented, so one is unexpected. The
    HAL's default vector (`core/src/interrupt.zig:unhandled`) panics and hangs, which would leave
    MPSL's timing undefined (Failures reset).

  `hal.time`'s RTC0 entry moves to RTC1.
- **Critical sections.** MicroZig's critical section sets PRIMASK, which also masks MPSL. Zephyr's
  default (`ZERO_LATENCY_IRQS` off) masks MPSL in `irq_lock` too, so NCS relies on short sections.
  nrf-mpsl leaves RADIO, RTC0 and TIMER0 unmasked instead (`critical_section_impl.rs`) and warns that
  `cpsid` can disrupt timing. Neither Nordic document publishes a bound. This design keeps PRIMASK
  and refuses the one known long section (`hal.nvmc`, which spans a page erase). The self-test
  reports the longest masked interval, measured with the DWT cycle counter. A BASEPRI section that
  spares priority 0 is the fallback if a measurement fails.
- **Failures reset.** The MPSL assert and SDC fault handlers return at once. Both libraries disable
  interrupts before calling them and reset the chip on return (`mpsl.h`, `sdc.h`). A refused
  resource (below), an unexpected ECB interrupt and an RNG timeout inside `rand_poll` call
  `NVIC_SystemReset` for the same reason. The default `@panic` ends in `hang()`
  (`core/src/microzig.zig`), and a hung image keeps MPSL's radio timing undefined.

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
| RNG | `entropy.zig` | `hal.rng` is a compile error. The RNG interrupt (priority 2) keeps the RNG running and fills a pool with bias-corrected bytes, stopping at full; `rand_poll` and the SMP provider take from it and wait only for bytes the pool lacks. The pool is sized to the largest request the self-test observes (timing table). Zephyr's nRF entropy driver works the same way (`drivers/entropy/entropy_nrf5.c`, ISR-filled pools). |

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
  (Core v6.2 Vol 4 Part E §7.8.18) and returns when LE Connection Update Complete (§7.7.65.3)
  arrives. `ConnectionParameters.default` is today's hard-coded set (30–50 ms interval, latency 0,
  2.56 s supervision, from IDF NimBLE's defaults). The host refuses, with `InvalidParameters` and
  without sending, a set outside the ranges of §7.8.12 (interval 7.5 ms to 4 s, latency 0 to 499,
  timeout 100 ms to 32 s, minimum not above maximum) or whose timeout is not larger than
  (1 + latency) × interval maximum × 2 (Vol 6 Part B §4.5.2). A peripheral does not choose its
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
  only then returns `CommandFailed` to the caller, which re-reads connection state. With the drain:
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
  Part B §1.3.2.1). The SDC's vendor command Zephyr Read Static Addresses (`sdc_hci_vs.h`) returns
  the same FICR-derived address for Zephyr hosts; reading FICR directly keeps the host free of
  vendor commands.

## Design tables

### 1. Phases (`Ble` handle)

| Phase | Libraries | Entered by | Left by | Owner |
| --- | --- | --- | --- | --- |
| `uninitialized` | nothing; `owner` null | boot | `Ble.init` | foreground |
| `mpsl_only` | MPSL running, SDC not initialized | `Ble.init` | `Ble.enable` | foreground |
| `enabled` | SDC scheduling; HCI flows | `Ble.enable` success | fault only | foreground |
| `init_failed` | nothing: MPSL refused or was uninitialized; MPSL lines and SWI5 disabled; `hal.time` not started | `Ble.init` error after `owner` is set | reset only | foreground |
| `failed` | MPSL running; the SDC refused its sequence | `Ble.enable` error | reset only | foreground |
| `faulted` | interrupts off, chip resetting | MPSL assert, SDC fault, refused resource, unexpected ECB interrupt, RNG timeout | reset | library or glue |

### 2. Ownership

All fields are in `Ble` except `owner`, and except the host's key slot in the last row.

| Field | Written by | Read by | Guard |
| --- | --- | --- | --- |
| `owner` (module) | `Ble.init` once | SWI5 handler, callbacks | critical section on write; never cleared |
| `low_priority_pending` | SWI5 handler (set), `service` (clear) | `service` | atomic; cleared before the process call |
| `phase` | foreground | foreground | foreground only |
| `calibration_due_us` | `service` | `service` | foreground only |
| `reply` (one encoded event) | `send_command` | `receive` | foreground only |
| `hfclk_requests` (count) | `hfclk_request` and `hfclk_release` | same | foreground only; the first request calls `_src_request`, the last release calls `_src_release` |
| `pool` | SDC after `sdc_enable` | SDC | owned by the SDC for the boot |
| `Host.next_keys`, then `Session.prepared` (host) | `prepare_keys` (fill, no connection); LE Connection Complete (move into the Session); Disconnection Complete (move an untaken key back); `negotiate` (take) | `negotiate` | foreground only; one copy, zeroed at its source on every move |

`low_priority_pending` is the only field the foreground shares with an interrupt.

### 3. Events × phases

| Event | `uninitialized` | `mpsl_only` | `enabled` | `init_failed` | `failed` | `faulted` | Cleared |
| --- | --- | --- | --- | --- | --- | --- | --- |
| SWI5 (low-priority work) | impossible (line disabled and unpended until `mpsl_init`) | set flag | same | impossible (line disabled and unpended) | set flag | impossible | NVIC on entry; the flag by `service` |
| SWI5 during the process call | n/a | flag set again; the next `service` runs the process again | same | n/a | same as `mpsl_only` | n/a | same |
| SDC host callback | impossible | impossible | inside `service`: no action (the transport polls `sdc_hci_get`) | impossible | impossible | n/a | n/a |
| SDC `rand_poll` | impossible | impossible | inside `service`: copy from the pool, wait for missing bytes up to the deadline, reset past it | impossible | impossible | n/a | n/a |
| HFCLK callback | impossible | inside `service`: no action (the requester polls `_src_is_running`) | same | impossible | same as `mpsl_only` | n/a | n/a |
| RADIO, RTC0, TIMER0, POWER_CLOCK | impossible (lines disabled) | MPSL handlers | same | impossible (lines disabled) | MPSL handlers | n/a | MPSL |
| ECB | impossible (line disabled) | reset | reset | impossible (line disabled) | reset | n/a | n/a |
| MPSL assert, SDC fault | impossible | reset | reset | impossible (MPSL not running) | reset | n/a | n/a |

### 4. Entry points × phases

| Call | `uninitialized` | `mpsl_only` | `enabled` | `init_failed` | `failed` | `faulted` |
| --- | --- | --- | --- | --- | --- | --- |
| `Ble.init` | run | `AlreadyInitialized` (second owner) | same | same | same | unreachable |
| `Ble.enable` | `NotInitialized` | run | `AlreadyEnabled` | `Failed` | `Failed` | unreachable |
| `transport.send_command` | `NotEnabled` | `NotEnabled` | run; `Busy` if `reply` is full | `NotEnabled` | `NotEnabled` | unreachable |
| `transport.send_acl` | `NotEnabled` | `NotEnabled` | run | `NotEnabled` | `NotEnabled` | unreachable |
| `transport.receive` | `NotEnabled` | `NotEnabled` | run (services MPSL while waiting) | `NotEnabled` | `NotEnabled` | unreachable |
| `service` | no-op | run | run | no-op | run | unreachable |
| `hfclk_request`, `hfclk_release` | `NotInitialized` | run | run | `NotInitialized` | run | unreachable |
| `hal.time` (any call) | panic (precondition) | run | run | panic (the RTC never started) | run | unreachable |
| `temperature` | `NotInitialized` | run | run | `NotInitialized` | run | unreachable |
| any of these from an interrupt handler | contract violation; unchecked | same | same | same | same | same |

The `uninitialized` and `init_failed` columns have host tests that call every entry point in that
phase. The `hal.time` cells are tested through `time_ready`, whose false result is the panic; a
host test cannot catch a `@panic`, so the panic call itself is not host-tested.

The host's key-slot entry points, by connection state:

| Call | no connection, slot empty | no connection, slot full | connected |
| --- | --- | --- | --- |
| `prepare_keys` | run: one key generation (blocks) | return at once | `Busy` |
| `configure_security` | run | run (the slot is kept) | `Busy` (today's rule) |
| pairing (`negotiate`) | n/a | n/a | take the Session's key, or generate in place (blocks) |

`prepare_keys` before `configure_security` returns `Unsupported` in every column.

### 5. Timing budget

Every P-256 row and the `rand_poll` row are blocks of `service` and of every other foreground
poller.

| Quantity | Value | Source | Used in |
| --- | --- | --- | --- |
| `service` latency after SWI5 | target 2 ms; hard limit "a few 100 ms" | `mpsl.rst`; `mpsl.h` | the transport loop; measured by the self-test and the pairing gate |
| P-256 multiplication, key pair / DH | 233 ms / 241 ms worst of three, multiplication alone, MPSL not running | first version of `selftest_p256`, XIAO nRF52840 Sense, ReleaseSmall | the three rows below; the current self-test times the provider's whole functions |
| Key generation in `prepare_keys` | one key pair; no connection exists, but a connectable advertiser can accept one during it | key pair figure above | gate run 4 |
| Key generation in place, inside pairing | one key pair on a live link; only when no key was prepared, or on a second pairing in one connection | key pair figure above | gate run 3 |
| DH inside pairing | one DH on a live link, every pairing | DH figure above | gate runs 1–3 |
| SMP timer | 30 s per procedure | Core v6.2 Vol 3 Part H §3.4 | holds at most one in-place key pair and one DH |
| Gate connection interval | 7.5 ms, the shortest baseline (BCV) value; Shorter Connection Intervals not enabled | Core v6.2 Vol 6 Part B §4.5.1, §4.6.50; `sdc.h` | pairing gate |
| Gate supervision timeout | 100 ms, the minimum; must exceed (1 + latency) × interval × 2 | Core v6.2 Vol 6 Part B §4.5.2 | pairing gate; `ConnectionParameters` check |
| Events before an instant | at least 6 (about 45 ms at 7.5 ms) | Core v6.2 Vol 6 Part B §5.5 | gate runs 2 and 3 |
| Priority of RADIO, RTC0, TIMER0 | 0, unshared | `mpsl.h`, `mpsl.rst` | `Ble.init` |
| Priority of ECB | 0; vector resets | `mpsl.rst` (reserved list) | `Ble.init` |
| Priority of POWER_CLOCK and SWI5 | 6 (must be below 0) | `mpsl.rst` | `Ble.init` |
| Priority of all other lines | 2 | design choice; Zephyr's offset is the prior art | `Ble.init` |
| LFCLK accuracy limit | 500 ppm or better, or `sdc_init` fails | `sdc.h:sdc_init` | config check |
| XIAO LF source and accuracy | crystal; `accuracy_ppm = 250` | Zephyr's `xiao_ble` board files set no LF source (`boards/seeed/xiao_ble/`); that the Zephyr default is then the crystal (`CLOCK_CONTROL_NRF_K32SRC_XTAL`, `drivers/clock_control/Kconfig.nrf`) is unverified, as that file is not among the reviewed sources. 250 is `MPSL_DEFAULT_CLOCK_ACCURACY_PPM` (`mpsl_clock.h`) | board config; the first hardware run reads `LFCLKSTAT` and settles the source |
| RC boards | `rc_ctiv = 16`, `rc_temp_ctiv = 2`, `accuracy_ppm = 500`; `mpsl_calibration_timer_handle` every 4000 ms from `service` | `mpsl_clock.h` (`MPSL_RECOMMENDED_RC_CTIV`, `_TEMP_CTIV`, and its note: a 4 s interval, at least every 8 s for ±500 ppm) | board config |
| LFCLK running when `mpsl_init` returns | `skip_wait_lfclk_started = false` (default) | `mpsl_clock.h` | `hal.time` on RTC1 |
| HFXO ramp-up passed to MPSL | 1400 µs | `MPSL_CLOCK_HF_LATENCY_WORST_CASE` (`mpsl_clock.h`); NCS's `MPSL_HFCLK_LATENCY` default is the same | `mpsl_clock_hfclk_latency_set` |
| RNG rate | typical 120 µs per bias-corrected byte while running (t_RNG,BC), plus 128 µs once per start (t_RNG,START); no maximum published | nRF52840 PS v1.11 §6.21, as cited in `hal/radio/ieee802154.zig`; unverified here, as the product specification is not among the reviewed sources | pool refill rate |
| Largest `rand_poll` request | 255 bytes (`uint8_t length`) | `sdc_soc.h` | sizes the worst case below |
| `rand_poll` wait | none when the pool holds the request; otherwise typical 128 µs + 120 µs per missing byte, about 31 ms for 255 bytes from an empty pool. The deadline is 16 × that typical figure for the missing bytes; past it the glue resets. At the 255-byte maximum that deadline is about 0.49 s, beyond the hard limit, so the pool is sized to the largest request the SDC makes in practice: the self-test logs every request size, and the pool size is fixed from that log | `sdc_soc.h`; the RNG row | entropy pool size; the self-test report |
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
| Vol 6 Part B §1.3.2.1 | Static random address: top two bits 11; the rest not all 0 or all 1 | `identity: FICR address becomes a valid static address` |
| Vol 3 Part H §2.2 | SMP address inputs carry the address type used on air | `identity: random-static identity changes own-address fields and SMP inputs` |
| Vol 3 Part H §2.3.6 | A key pair serves one pairing attempt, successful or failed; never a second | `smp: a prepared key is taken by one pairing and never reused, for success, failure, timeout and disconnect`, `host: an untaken key survives disconnection`, `host: second pairing on one connection generates in place` |

### 7. Interface consumer traces

#### `HCI_Transport`

Consumers: the host in `drivers/src/ble/` on both ports. A later HCI bridge to a PC host would use the
same interface but needs more dispatcher entries (a PC host sends Read Local Supported Commands and
Features, which NCS synthesizes, `hci_internal.c`); that is its own issue.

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
- **Unavailable:** before enable, `NotEnabled`; the clock still advances, so a blocking caller times
  out rather than spinning.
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
  `dh_fn` take the P-256 times in the timing table; `random_fn` waits only for bytes the entropy
  pool lacks. The C6 provider's ECC times are unmeasured.
- **Unavailable:** the nRF provider before `Ble.init` has started the entropy pool returns
  `CryptoFailed` rather than waiting on an RNG that is not running.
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
  the drain before `CommandFailed`, the key slot, connection parameters and `update_connection`
  (Code map). ESP's controller takes raw HCI packets, so it needs no dispatcher.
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
  a wakeup flag, work in `service`).
- [usb-device.md](usb-device.md): the HFCLK rule (Resource ownership) and the rule that a P-256
  operation stops USB polling for its duration (Execution context).
- [base-interfaces.md](base-interfaces.md): the `HCI_Transport` and `SMP_Crypto` contracts.

## Evidence

Planned; each item names the test the implementation adds.

- Dispatch, lengths, layouts and the Command Status set: `hci_command` host tests with a fake
  `sdc_hci_cmd_*` table.
- Pool bound: `memory` host test against the translated header macros.
- Phases, enable order, flag handling, reply slot and the `uninitialized` and `init_failed`
  columns: `ble` host tests with a fake MPSL and SDC that records call order and pends SWI5 during
  the process call.
- `hal.time` precondition: host test of `time_ready` for every combination of the BLE option and
  RTC state.
- Ownership: host tests that PPI channels 17–31 and group masks touching them are refused, and a
  compile-time test that a BLE image's `Timer` and `Rtc` lack `.timer0` and `.rtc1`.
- Entropy pool: host test with a fake RNG for refill, drain, a request larger than the pool, and
  the deadline.
- Init failure: host tests for each `Ble.init` error and the line state it leaves.
- Identity, connection parameters, the key slot, and every member of the reply-reorder class in
  both arrival orders: host tests in `drivers/src/ble/`.
- Moved host: its existing tests run from `drivers/src/ble/`; the ESP BLE examples still build, and
  their behavior is unchanged.
- Off means unchanged: `scripts/image_compare.sh` in the PR.
- On hardware (XIAO nRF52840 Sense):
  - P-256 timing: `selftest_p256`. Its first version gave the multiplication figures in the timing
    table. The current version times the provider's whole key pair and DH; its figures replace the
    table's once it has run, and it calls `crypto.zig` once that exists.
  - Advertise and accept a connection from a PC.
  - Scan for and connect to an ESP32 peer running the existing ESP BLE self-test.
  - The pairing gate, all four runs (Latency target and P-256).
  - Report the LFCLK source, longest masked interval, longest SWI5-to-`service` gap, and every
    `rand_poll` request size.

## Open questions

- Flash writes while MPSL runs need a timeslot backend (nrf-mpsl `flash.rs` is the model). The KV
  store ([#45](https://github.com/valthon/microzig/issues/45)) depends on it.
- The bound MPSL tolerates on PRIMASK sections is unpublished. Measure first; a BASEPRI section is
  the fallback.
- Keeping a fault site across the reset needs a no-init RAM region, which the linker does not have
  yet.
- Low-power waiting needs a deadline wake in `hal.time`; the transport polls until then.
- The entropy pool size waits on the self-test's log of `rand_poll` request sizes.
- 802.15.4 coexistence, as above, needs its own reviewed table changes.
