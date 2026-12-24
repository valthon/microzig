# nRF52 hard float

Covers: port/nordic/nrf5x/build.zig, port/nordic/nrf5x/src/hal/power.zig, core/src/cpus/cortex_m.zig, core/src/cpus/cortex_m/stack_bounds.zig, port/raspberrypi/rp2xxx/src/hal/multicore.zig, examples/nordic/nrf5x/build.zig

Status: implemented; validated on the XIAO nRF52840 Sense and, for the core changes, on the Pico 2 W.

## Purpose

The nRF52832, nRF52833 and nRF52840 have a Cortex-M4 with a single-precision FPU (FPv4-SP). Their
images use it: `f32` arithmetic compiles to FPU instructions, floating-point arguments travel in FPU
registers, and the prebuilt Nordic libraries match.

`f64` stays in software, because the FPU has no double-precision arithmetic. The nRF51 has no FPU
and stays soft-float. There is no soft-float option for the nRF52.

Two parts belong to core and serve every Cortex-M port with an FPU: the state `enable_fpu` sets up,
and the smallest stack guard.

## Code map

- `port/nordic/nrf5x/build.zig:init`: the ABI and CPU features of each chip
- `port/nordic/nrf5x/build.zig:ble_bindings`: the SoftDevice Controller, MPSL and FEM archives
- `core/src/cpus/cortex_m.zig:enable_fpu`: FPU access and the floating-point context mode
- `core/src/cpus/cortex_m.zig:startup_logic._start`: when the FPU is enabled
- `core/src/cpus/cortex_m/stack_bounds.zig`: the smallest MPU guard
- `port/nordic/nrf5x/src/hal/power.zig:wait_for_interrupt`: sleep, with the workaround for
  anomaly 87

## Decisions

### Target

The three nRF52 chips build for `.eabihf` with `cortex_m4` plus `vfp4d16sp`, the pair the STM32F4
and SAMD51 targets use. Boards inherit it. `add_ble_bindings_test` uses the same query.

One ABI per chip keeps one build of each image to test. An image without floating point pays only
the startup code, and larger exception frames once it calls `wait_for_interrupt`, which reads `FPSCR`.

### Prebuilt libraries

| Library | How it matches |
| --- | --- |
| `libsoftdevice_controller_multirole.a`, `libmpsl.a`, `libmpsl_fem_common.a` | the `hard-float` directory beside the `soft-float` one, in the same `sdk-nrfxlib` release |
| OpenThread, Mbed TLS, foundation-libc | built from source for the image's target |
| CryptoCell 310 | none linked; the port has no driver for it ([#187](https://github.com/valthon/microzig/issues/187)) |

`with_ble` accepts only an `.eabihf` target. The linker does not catch a wrong archive: the
soft-float and `softfp-float` archives carry no `Tag_ABI_VFP_args` attribute, and LLD accepts an
object without one. So the check is ours. `test-ble-link` reads the build attributes of the three
archives and fails unless each records the AAPCS VFP variant. Build attributes are linking metadata;
nothing disassembles the libraries, which their licence forbids.

### FPU state at startup

`_start` calls `enable_fpu` first, before it initializes memory, so that no code generated for
`_start` or for the copy and clear routines can meet a disabled FPU. `microzig_main` stays a separate
function that is never inlined, for the same reason.

An image cannot rely on reset values. The UF2 bootloader of the XIAO and the nice!nano starts the
application with a jump, not a reset (Adafruit_nRF52_Bootloader, `bootloader_util.c`), so the FPU
registers hold whatever the bootloader left. On the Cortex-M4, M7 and M33 `enable_fpu` sets the state:

1. `CPACR.CP10` and `CP11`: full access.
2. `FPCCR.ASPEN` and `LSPEN` set, `LSPACT` clear, the other bits unchanged. A stale `LSPACT` would
   make the first FPU instruction write to the address left in `FPCAR`.
3. `FPDSCR` zero: IEEE 754 behavior, round to nearest.
4. `CONTROL.FPCA` clear, then `DSB` and `ISB`.

`enable_fpu` executes no FPU instruction. With `FPCA` clear, the first one the application executes
starts a new context and loads the control bits of `FPSCR` from `FPDSCR` (B1.6.3). On the Cortex-M33
that holds in Secure state too, whatever `CONTROL.SFPA` is (Armv8-M ARM DDI0553B.y E2.1.127).
Writing `FPSCR` here would start that context in every image and make every exception frame larger.
Old exception flags may remain in `FPSCR`; only the sleep call depends on them, and it clears them.

The Cortex-M55 gets step 1 only: its `FPDSCR` has a field that must not be zero, and no port uses it.

| Caller of `enable_fpu` | Runs | What the new steps mean there |
| --- | --- | --- |
| `_start`, any FPU port | once, before memory is initialized and before interrupts are enabled | the reset state, stated explicitly |
| `_start`, RP2350 Non-secure image | same, on the Non-secure copies of the registers; `FPCCR.LSPEN` has no copy, and `FPCCR.LSPENS` lets the Secure stage lock it | still no FPU instruction, so a Secure stage that denies the FPU is met at the application's first use, as [rp2350-non-secure.md](rp2350-non-secure.md) N3 expects |
| `launch_core1_with_stack`, RP2350 | once on core 1, before the entry function | the registers are per core; no FPU context is live |

### FPU state in interrupts

**Automatic state preservation with lazy stacking, `ASPEN = LSPEN = 1`.** Any handler may use the
FPU, at any priority.

| Mode | Handler may use the FPU | Cost |
| --- | --- | --- |
| automatic and lazy (chosen) | yes | stack space on every entry over an FPU context; the registers are written only if the handler uses the FPU |
| automatic, not lazy (`LSPEN = 0`) | yes | the registers are written on every entry over an FPU context, also before MPSL's priority-0 handlers and the 802.15.4 handlers |
| off (`ASPEN = 0`) | no | none, but one FPU instruction in a handler corrupts the interrupted code |

Off is not safe here. A compiler may emit FPU instructions for code without floating point (Zephyr
[#104198](https://github.com/zephyrproject-rtos/zephyr/issues/104198) is such a case, in a Nordic
UART handler), and whether Nordic's libraries use the FPU in their handlers is not documented.

Lazy stacking adds no register writes to an entry. A handler that does use the FPU pays for them at
its first FPU instruction, so the RADIO and TIMER3 handlers of the 802.15.4 driver do no
floating-point arithmetic. The compiler could still add FPU instructions there, which costs time but
not correctness; a late ACK shows up as a missing one at the peer in the two-board 802.15.4 self-test.

### Stack

An exception that interrupts code with an FPU context takes a 0x68-byte frame instead of 0x20 (Armv7-M
ARM DDI0403E.e, B1.5.7), 72 bytes more. That applies once per nesting level whose code has used the FPU.

**The MPU guard is at least 128 bytes when the FPU is on.** The hardware writes the 32 bytes of core
registers at the low end of the frame and leaves the 72 bytes above them unwritten under lazy
stacking. With the 32-byte guard the Cortex-M4 MPU allows, an entry just above the guard would reserve
the guard and write the core registers below it, into the heap or `.bss`, without a fault. The frame
reaches at most 104 bytes below a stack pointer at the top of the guard, so a 128-byte guard contains
it. The MSPLIM of Armv8-M has no such gap.

### Sleep

Anomaly 87, "CPU: Unexpected wake from System ON Idle when using FPU", applies to all three chips
([nRF52840 Rev 3](https://docs.nordicsemi.com/r/bundle/errata_nrf52840_rev3/page/err/nrf52840/rev3/latest/anomaly_840_87.html),
[nRF52833 Rev 2](https://docs.nordicsemi.com/r/bundle/errata_nrf52833_rev2/page/err/nrf52833/rev2/latest/anomaly_833_87.html),
[nRF52832 Rev 3](https://docs.nordicsemi.com/r/bundle/errata_nrf52832_rev3/page/err/nrf52832/rev3/latest/anomaly_832_87.html)).
The exception flags in `FPSCR` drive the `FPU` interrupt line, and the FPU has no register to mask
it. An inexact result is enough, so nearly every `f32` operation leaves the line pending.

`hal.power.wait_for_interrupt()` is the port's sleep call. On an nRF52 it enters a critical section
(PRIMASK), clears the flags (`FPSCR & ~0x9F`), reads `FPSCR` back, clears the pending `FPU` interrupt,
executes `WFI` and leaves the critical section. On the nRF51, and in an image that turns
`microzig_options.cpu.enable_fpu` off, it is `WFI` alone, because reading `FPSCR` would fault.

- The section closes the gap in which a handler could set the flags between the clear and the `WFI`.
  A pending interrupt wakes the core under PRIMASK (B1.5.19) and runs when the section ends, so the
  section adds a few instructions to its latency. The call works the same inside a caller's section.
- It returns after any wake, so callers loop. A caller that sleeps on a condition masks interrupts,
  checks the condition and then calls, as for `cpu.wfi`; `imu_common.zig:wait` and `selftest/coex.zig`
  do. The pacing sleep in the main loop of `imu_common.zig` checks nothing and needs no section.
- Flags a handler leaves behind reach the foreground when it had no FPU context: a new context loads
  only the control bits of `FPSCR` from `FPDSCR`, not the flags (B1.6.3). The clear covers both.
- The `FPU` interrupt stays disabled in the NVIC. Nothing in the tree handles it.
- nRF52 code sleeps through this call, not through `cpu.wfi` or `cpu.wfe`. The one exception is the
  self-test, which measures a plain `WFI` for comparison.

## Design tables

### Ownership

| State | Written by | Read by | Guard |
| --- | --- | --- | --- |
| `CPACR`, `FPDSCR` | `enable_fpu` | hardware | written before interrupts are enabled |
| `CONTROL.FPCA` | `enable_fpu`, then hardware | hardware | same |
| `FPCCR`, `FPCAR` | `enable_fpu`, then hardware | hardware | same |
| `S0`–`S15`, `FPSCR` | any code | its own context | hardware saves and restores them |
| `S16`–`S31` | any code | its own context | the callee saves them (AAPCS) |
| `FPSCR` exception flags | any FPU instruction | `wait_for_interrupt` | PRIMASK |
| `FPU` pending bit in the NVIC | hardware | hardware | cleared by `wait_for_interrupt` under PRIMASK |

### Events by context state

`none`: `CONTROL.FPCA = 0`. `active`: `FPCA = 1`. `deferred`: running in a handler whose entry
reserved space for an interrupted FPU context that is not saved yet (`FPCCR.LSPACT = 1`).

| Event | `none` | `active` | `deferred` |
| --- | --- | --- | --- |
| FPU instruction | becomes `active`; control bits from `FPDSCR` | runs | saves the interrupted context, then becomes `active` |
| exception entry | 0x20 frame, handler starts in `none` | 0x68 frame, handler starts in `deferred` | 0x20 frame, handler starts in `deferred` |
| exception return | restores the interrupted state | same, reloading `S0`–`S15` and `FPSCR` if they were saved; an interrupted handler that was `deferred` resumes in `none`, because the save is done | same; the registers were never touched |
| tail-chain to the next handler, no stacking | that handler starts in `none` | that handler starts in `none`: the save, if one was pending, is done | that handler starts in `deferred` |
| `wait_for_interrupt` | reads `FPSCR`, so becomes `active` | clears flags and pending bit, sleeps | not called: foreground only |

### Timing budget

| Quantity | Value | Source | Used in |
| --- | --- | --- | --- |
| registers a handler's first FPU instruction saves over an FPU context | 17 words | DDI0403E.e, B1.6.3 | handlers that use the FPU |
| extra writes on exception entry with lazy stacking | none | DDI0403E.e, B1.5.7 | MPSL and 802.15.4 handler latency |
| SWI5 pend to `Ble.service` | the bound in [nrf-ble.md](nrf-ble.md) | that doc, Timing budget | unchanged |
| 802.15.4 ACK turnaround | the bound in [ieee802154.md](ieee802154.md) | that doc | unchanged |

## Prior art

- **STM32F4, SAMD51 and RP2350 ports**: the same target query and `enable_fpu`. This design adds
  the inherited-state and guard rules, which reach them through core.
- **ESP32-S31** ([esp32-s31-multicore.md](esp32-s31-multicore.md)): RISC-V has no hardware
  stacking, so the RTOS saves the FPU state of each task. On the Cortex-M4 the hardware does it.
- **Zephyr** (`arch/arm/core/cortex_m/prep_c.c`): enables the FPU before it initializes memory, for
  firmware that may have run before it; with a hard-float ABI it always selects automatic and lazy
  preservation, because the compiler may use the FPU anywhere (`arch/arm/core/Kconfig`).
- **nrfx** (`system_nrf52.c`): enables the FPU in `SystemInit` and leaves `FPCCR` at reset values. It
  leaves anomaly 87 to the application.
- **sdk-nrfxlib** (`mpsl/Kconfig`, `common.cmake`): picks the archive directory from the FPU ABI.
- **nrf-sdc for Rust** (`nrf-sdc-sys/build.rs`): links the `hard-float` archives for
  `thumbv7em-none-eabihf`.

## Shared patterns

- [nRF52840 Bluetooth LE](nrf-ble.md): interrupt priorities, archives and the pairing gate
- [Interrupt handling](interrupts.md): the critical section `wait_for_interrupt` uses

## Evidence

- Archive attributes: `test-ble-link` in `examples/nordic/nrf5x`.
- Smallest guard with and without the FPU: host test in `stack_bounds.zig`.
- The `selftest_fpu` image for the XIAO nRF52840 Sense, reached through the bootloader's jump, checks:
  - `CPACR`, `FPCCR` and `FPDSCR` before the HAL starts, and in the `ReleaseSmall` build, whose startup
    code uses no FPU instruction, `CONTROL.FPCA` too;
  - `S0`–`S31` and `FPSCR` of the foreground, and of a lower-priority handler, across nested timer
    handlers that use the FPU;
  - that an inexact result sets the `FPU` pending bit and `wait_for_interrupt` clears it;
  - wakes and awake cycles over a fixed period of `wait_for_interrupt`, and the same for a plain `WFI`
    with the flags set, which it reports without a verdict;
  - the size of the default guard, and a MemManage fault when an interrupt of lower priority than
    MemManage arrives with the stack pointer at the top of a guard. The test moves the guard into a
    buffer first, so that it can check a pattern in the memory below. The handler moves to its own stack
    and clears `LSPACT`, because the failed entry leaves both aimed at the guard.
- FPU state across Nordic's handlers: `selftest_ble` and `selftest_coex` repeatedly hold known values
  in `S0`–`S31` and `FPSCR` in the foreground while the radio runs, and compare them.
- Existing BLE, coexistence, 802.15.4 and Thread self-tests and the pairing gate pass again on the
  XIAO nRF52840 Sense. On a Pico 2 W, `non_secure_selftest` passes, including its `no_fpu` case and
  its `core1_fpu` check of the state and a division on a launched core 1.
- The gain: the cycles per update that the [attitude](attitude.md) example reports, against a
  soft-float build.

## Open questions

- The Armv8-M behavior of the Non-secure `FPCCR`, `FPDSCR` and `CONTROL.FPCA` writes when the Secure
  stage denies the FPU is not checked against the Armv8-M ARM. The `no_fpu` case on the Pico 2 W does.
- On the nRF52840, a pending but disabled `FPU` interrupt does not end a plain `WFI`: the self-test
  counts the same wakes with and without the clear. Whether it raises the idle current, as Nordic's
  text says for `WFE`, is not measured. The clear stays either way.
- The nRF52832 and nRF52833 are built only; the bench has an nRF52840. The CPU and the anomaly are
  the same. The STM32 and SAMD51 images get the core changes built only, too.
