# RP2350 Non-secure images

Covers: port/raspberrypi/rp2xxx/src/hal.zig, examples/raspberrypi/rp2xxx/src/rp2350_only/non_secure_selftest.zig, examples/raspberrypi/rp2xxx/src/rp2350_only/non_secure_selftest_payload.zig, examples/raspberrypi/rp2xxx/src/rp2350_only/non_secure_shared.zig, examples/raspberrypi/rp2xxx/src/rp2350_only/non_secure_launcher.ld, examples/raspberrypi/rp2xxx/build.zig, port/raspberrypi/rp2xxx/tools/pio-hwtest/

## Purpose

An Arm image built with `hal.bootmeta.image_def_exe_security = .non_secure` runs after a Secure
stage that owns the system: ACCESSCTRL, the SAU, NSACR, clocks, resets and the watchdog. The
`NSP` bits of WATCHDOG, RESETS and CLOCKS reset to 0 (RP2350 Datasheet, §10.6.2.1), so a Non-secure
write to them is a bus error (§10.6.2). `hal.init` in a Non-secure image therefore does only the work
that belongs to the Non-secure domain and leaves the system setup to the Secure stage, under a
written contract. It does not add a Secure-side API (SAU, ACCESSCTRL or NSACR helpers,
Secure gateways, image launch, clock queries over a Secure call); the self-test fixture configures
those registers itself. RISC-V has no Non-secure state. Issue
[#194](https://github.com/valthon/microzig/issues/194).

## Code map

- `hal.zig:init_sequence(clock_cfg)`: one body for both security states; each step below says
  which state runs it. The choice is comptime, from a file-local
  `const non_secure = compatibility.chip == .RP2350 and compatibility.arch == .arm and
  microzig.options.hal.bootmeta.image_def_exe_security == .non_secure`. The existing predicates in
  `sha256.zig` and `low_power_irq.zig` are left as they are.
- `examples/.../rp2350_only/non_secure_selftest.zig`: the Secure launcher (core 0, USB CDC report).
- `examples/.../rp2350_only/non_secure_selftest_payload.zig`: the Non-secure payload, an Arm RAM
  image embedded in the launcher.
- `examples/raspberrypi/rp2xxx/build.zig`: derived targets for both, with their own
  `memory_regions` (fixture section), and the payload's emitted binary
  (`get_emitted_bin(.binary)`) imported into the launcher with `addAnonymousImport`.
- `tools/pio-hwtest/pio_hwtest.py`: a `non_secure` suite that runs the launcher's cases.

## Invariants

- In a Non-secure RP2350 Arm image, `init_sequence` emits no load or store to WATCHDOG, RESETS,
  CLOCKS, XOSC, ROSC, PLL_SYS, PLL_USB, TICKS, POWMAN or boot RAM, whatever ACCESSCTRL grants (N1).
- A Secure image runs every step of `init_sequence`; only a Non-secure image skips any (N4).

## Contract

What `hal.init` does in each image. "Secure stage" is whatever ran before the Non-secure image and
launched it (a MicroZig Secure image, a pico-sdk one, or the fixture below).

| `init_sequence` step | Secure image | Non-secure image | Secure stage must, for the Non-secure image |
| --- | --- | --- | --- |
| `low_power.capture_boot_evidence` | runs | skipped (`low_power` is a `@compileError` there) | nothing |
| `enable_dcp` (when `use_dcp`) | sets `CPACR.CP4` | sets `CPACR_NS.CP4` (N3) | set `NSACR.CP4`, or the image sets `hal.use_dcp = false` |
| FPU (core `_start`, when `cpu.enable_fpu`) | sets `CPACR.CP10/CP11` and the [context mode](nrf52-fpu.md#fpu-state-at-startup) | the same on the Non-secure copies (N3), and `FPCCR.LSPEN`, which both states share (Armv8-M ARM DDI0553B.y D1.2, FPCCR) | set `NSACR.CP10` and `NSACR.CP11`, or build soft-float; set `FPCCR.LSPENS` if it needs `LSPEN` to stay clear |
| `watchdog.disable` | runs | skipped (N1) | own the watchdog: disable it or service it |
| SIO spinlock clear | Secure bank | Non-secure bank (SIO is banked, §3.1.1) | nothing |
| `sha256.init_lease` | runs | skipped (`rp2350-sha256.md`) | nothing |
| `resets.reset_block(init)`, `unreset_block_wait(clocked_by_sys_and_ref)` | runs | skipped (N1) | release from reset every block it grants |
| `clocks.default_startup_procedure(clock_cfg)` | runs (XOSC, PLLs, generators, ticks; sets `clocks/common.zig:clock_record`) | skipped (N1, N2) | set up the tree the image's drivers assume (N2), and start the tick generators of the blocks it grants (TIMER0/1, WATCHDOG) |
| `low_power_clocks.capture_boot_clocks` (reads CLOCKS `WAKE_EN0/1`, ROSC) | runs | skipped (N1) | nothing |
| `unreset_block_wait(all)` | runs | skipped (N1) | as above |
| `sync_arm_sleep_after_flash_update` | runs | returns at once (`use_eppb`) | nothing |

### Rules

- **N1. No system writes.** A Non-secure image's `hal.init` makes no access to the blocks listed
  in the invariant, whatever ACCESSCTRL grants. Granting is not delegation: a Secure stage may
  grant WATCHDOG to let the Non-secure side read its scratch registers while running the watchdog
  itself, and a Non-secure `reset_block(init)` would reset IO_BANK0 and the pads under
  Secure-owned GPIOs too. The steps are removed at comptime, so the image holds no code for them.
  ACCESSCTRL needs no rule: it is world-readable, ignores Non-secure writes except to `NSU` bits
  (§10.6), and `init_sequence` does not touch it.
- **N2. The clock tree is the Secure stage's.** The HAL takes clock frequencies from comptime
  values, not from the hardware: UART, SPI and I2C from their own `config.clock_config`
  (`uart.zig`, `spi.zig`, `i2c.zig`), and the clock helpers from `hal.clock_config`
  (`clocks/common.zig`). `time` reads TIMER0 and needs only its tick running. In a Non-secure image
  those values are the image's statement of the tree the Secure stage set up; nothing checks them,
  because CLOCKS is not readable without `NSP`, and a check that ran only when granted would give
  one image two behaviours. The `clock_cfg` argument of `init_sequence` is not applied in a
  Non-secure image (the doc comment says so), and `clocks/common.zig:clock_record` stays unset; the
  `low_power` code that reads it does not exist in such an image.
- **N3. Coprocessor grants are the Secure stage's, and cannot be checked from Non-secure state.**
  A coprocessor that `NSACR` does not grant cannot be used from Non-secure state (§3.6); its first
  instruction takes a NOCP UsageFault (§3.7.4.8.1) taken to Secure state (a Secure UsageFault, or
  the Secure HardFault where the Secure stage leaves UsageFault disabled). Non-secure code cannot
  see the denial first: on the Cortex-M33 in RP2350 the `CPACR_NS` bits keep the value written even
  when `NSACR` denies them (cases `no_dcp` and `no_fpu` record them before the fault), and `NSACR`
  reads as zero from Non-secure state (case `init_default`, where it is not zero). QEMU's Armv8-M
  model (`hw/intc/armv7m_nvic.c`, `NSACR`) does the same: zero to Non-secure reads, and no
  `CPACR` gating, which it applies to A-profile only. So the HAL adds no check: the
  contract table states the grants, and a pico-sdk Secure stage gives them by deriving `NSACR` from
  its own `CPACR` (prior art).
- **N4. A Secure image runs the whole `init_sequence`.**

Non-goals: a Non-secure image cannot launch core 1 (`multicore.launch_core1` writes
`PSM.FRCE_OFF`, Secure-only per §10.6.2.1), and the HAL's `low_power`, `sha256` engine and
`watchdog` drivers stay Secure-only.

## Self-test fixture

Non-secure images are not bootable by the bootrom (§5.5.3, Table 469, `rp2350_arm_ns`), so the
test needs a Secure stage.

- **Images.** One UF2: the Secure launcher, a MicroZig Secure flash image with USB CDC on core 0,
  embedding the payload's binary. The payload is an Arm RAM image built for a derived target whose
  only RAM region is `0x20040000`–`0x2007efff`, so its vector table, image and initial stack all sit
  in the Non-secure window. Its mailbox is at `0x2007f000`, outside the image, so the payload's
  `.bss` clear does not touch it. The launcher's derived target ends its RAM below `0x20040000`.
- **Core.** Each case runs the payload on core 1; core 0 stays Secure, serves USB and judges. The
  SAU, NSACR, `VTOR_NS`, `MSP_NS`, `CPACR_NS` and `AIRCR` are per-core PPB registers, so core 1
  sets its own from a Secure trampoline started with `launch_core1_with_stack`: every SAU region
  (region 0 `0x20040000`–`0x2007ffff` Non-secure, the others disabled), `SAU_CTRL.ENABLE = 1`,
  `ALLNS = 0`, NSACR for the case, `CPACR_NS = 0`, `AIRCR.BFHFNMINS = 0`, and Secure `SHCSR`
  with BusFault and UsageFault disabled (so both escalate to the Secure HardFault), then `bxns` to
  the image base `0x20040000`. A MicroZig RAM image starts with code, not a vector table: its entry
  `ram_image_start` sets MSP and `_start` sets VTOR (`core/src/cpus/cortex_m.zig`), both banked to
  `MSP_NS` and `VTOR_NS` in Non-secure state. The trampoline writes every register it relies on; it
  assumes nothing about core 1's state at launch. Between cases core 0 stops core 1
  (`PSM.FRCE_OFF.PROC1`, as `launch_core1_with_stack` does) and copies the payload in again;
  after each case it releases `FRCE_OFF.PROC1`, so core 1 is back in the bootrom's wait for a
  launch. The
  payload calls no ROM code, so no SAU region covers the bootrom.
- **Build.** The payload's derived target keeps a flash region only because the linker-script
  generator requires one in RAM-image mode; every section and its only RAM region sit in the
  Non-secure window. The launcher's linker script (`non_secure_launcher.ld`) replaces the usual
  POWMAN placement assertion, which needs SRAM1, with one that keeps its data below `0x20040000`;
  the fixture never enters POWMAN. The mailbox layout is in `non_secure_shared.zig`.
- **Results.** The payload's `main` first writes its `CPACR_NS` and `NSACR` reads to the mailbox,
  then calls a separate function for the DCP and FPU arithmetic, so the reads are recorded before
  any coprocessor instruction. It ends by writing `{ status, detail[64] }`: `pass`, or `panic` with
  the message, from its own `panic` handler (which uses no FP instruction). A bus
  error, or a NOCP fault that `NSACR` causes, is taken by core 1's Secure HardFault
  (`AIRCR.BFHFNMINS = 0`, BusFault Secure-only); its handler copies `CFSR`, `BFAR`, the stacked PC
  (read through `MSP_NS`) and `EXC_RETURN` to a Secure result record and parks the core. A
  Non-secure UsageFault or MemManage fault that `SHCSR_NS` routes to the payload's own handlers
  arrives as a `panic`. Core 0 waits for either with a deadline and prints one
  `TEST <name> PASS|FAIL <detail>` line per case.

| Case | Secure setup on core 1 | Expected result | Checks |
| --- | --- | --- | --- |
| `init_default` | `NSACR = CP4 \| CP10 \| CP11`; ACCESSCTRL as at reset (the launcher asserts WATCHDOG, RESETS, CLOCKS `NSP = 0`) | payload `pass`, `NSACR` read as 0 | the payload's `main` ran after the default `hal.init`; a DCP double multiply and an FPU float divide give their exact results; a Non-secure spinlock locks and unlocks |
| `init_granted` | as `init_default`, and ACCESSCTRL grants `NSP` to WATCHDOG, RESETS, CLOCKS and SPI1 (so SPI1's reset control is Non-secure-accessible, §10.6.2.2). Start state that a Secure `init_sequence` would change: the watchdog runs with a long timeout, one granted-but-unused block (SPI1) is held in reset, and one generator that `clock_config` programs has a different divider | payload `pass`; core 0 sees `WATCHDOG.CTRL.ENABLE` still 1, SPI1 still in reset, the divider unchanged | N1 holds when granted |
| `no_dcp` | `NSACR = CP10 \| CP11` | Secure HardFault, `CFSR.NOCP`, stacked PC in the payload; recorded `CPACR_NS.CP4` set | N3 for the DCP, and the fixture's fault capture |
| `no_fpu` | `NSACR = CP4` | Secure HardFault, `CFSR.NOCP`, stacked PC in the payload; recorded `CPACR_NS.CP10/CP11` set | N3 for the FPU |

Before these cases, `core1_fpu` launches a Secure function on core 1 that checks the FPU state
`launch_core1_with_stack` sets up ([nrf52-fpu.md](nrf52-fpu.md)) and one division. It is separate
because an FPU context live in the launcher would change what the cases test.

After `init_granted` the launcher restores ACCESSCTRL (`CFGRESET`, §10.6.3), stops the watchdog,
releases SPI1 and restores the divider.

## Prior art

- pico-sdk 2.3.1 (latest release) `src/rp2_common/pico_runtime_init/runtime_init.c`: no
  Non-secure runtime; an image has to define the `PICO_RUNTIME_SKIP_INIT_*` options by hand, and
  `runtime_init_per_core_enable_coprocessors` writes `CPACR` without a check.
- pico-sdk branch `ns-alpha` (unreleased): `pico/runtime.h` compiles `PICO_RUNTIME_INIT_FUNC_HW`
  out under `PICO_NONSECURE` ("hw init cannot be done by non-secure"), the same rule as N1, keyed
  on one option as here. Its `runtime_init_nonsecure_clocks` asks the Secure side for each clock
  frequency through `rom_secure_call`; N2 differs because MicroZig's drivers take frequencies at
  comptime and there is no Secure service to ask. `pico_secure/secure.c` derives `NSACR` from the
  Secure `CPACR` (so a pico-sdk Secure stage grants CP4/CP10/CP11 when it uses them itself) and
  launches with `VTOR_NS`, `msr msp_ns`, `bxns`, the sequence the fixture uses. pico-examples branch `ns-alpha`
  `trustzone/hello_trustzone/` pairs a Secure and a Non-secure image the same way.
- `rp2350-sha256.md`: the existing Non-secure rule for boot RAM and the SHA-256 block, keyed on the
  same option.
- `rp2xxx-low-power.md`: `low_power` is a `@compileError` in a Non-secure image (compile
  test `non-secure-rejects-low-power`); the EPPB sleep sync returns at once there.
- `hal/multicore.zig`: `launch_core1_with_stack` and its `PSM.FRCE_OFF` stop, reused for one clean
  core 1 per case.

## Evidence

- N1 when not granted: `init_default` of the `non_secure` suite, on a Pico 2 W. An access to any N1
  block would fault it: `NSP` is 0 for WATCHDOG, RESETS and CLOCKS, and the others are SP-only
  (§10.6.2.1).
- N1 when granted: `init_granted`.
- N3: `init_default` (the `NSACR` read), `no_dcp` and `no_fpu` (the `CPACR_NS` reads and the fault).
- N4: `zig build -Doptimize=ReleaseSmall` of every RP2350 example, and the existing RP2350 Arm
  self-tests.

## Open questions

- A Secure-side API (SAU regions, ACCESSCTRL grants, NSACR, launching a Non-secure image, Secure
  gateways, a clock query service like `ns-alpha`'s) does not exist.
