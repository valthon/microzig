# Cortex-M main stack protection

Covers: core/src/cpus/cortex_m.zig, core/src/cpus/cortex_m/stack_bounds.zig, core/src/cpus/cortex_m/mpu_test.zig, core/src/allocator.zig, tools/generate_linker_script.zig, port/raspberrypi/rp2xxx/src/hal/multicore.zig, port/wch/ch32v/src/linker/flash.ld

## Purpose

The default main stack starts at the end of RAM and grows down toward the heap, `.bss` and `.data`.
Without protection an overflow silently overwrites them and the program fails later, somewhere else.
Core turns the overflow into a fault at the instruction that causes it. It is on by default;
`microzig_options.cpu.stack_protection = false` turns all of it off.

It protects the main stack (MSP) only, and on Armv8-M only that of the current Security state. It
does not protect task stacks on PSP, and it does not report: the application's fault handler decides
what happens next.

## Code map

- `core/src/cpus/cortex_m.zig:CPU_Options.stack_protection`: the option
- `cortex_m.zig:protect_main_stack`: installs the limit or guard for the calling core
- `cortex_m.zig:initialize_stack_protection`: called by `_start` before `main`
- `cortex_m.zig:claim_heap`: raises the limit when `core/src/allocator.zig:heap` hands out memory
- `core/src/cpus/cortex_m/stack_bounds.zig`: the address arithmetic, free of hardware access
- `tools/generate_linker_script.zig`: emits `microzig_stack_free_start_N` and `_end_N`
- `port/raspberrypi/rp2xxx/src/hal/multicore.zig:launch_core1_with_stack`: the second core

## Mechanism by core

| Core | Mechanism | Fault |
| --- | --- | --- |
| Cortex-M33, M55 | MSPLIM, rounded up to 8 bytes (Armv8-M ARM DDI0553B.y D1.2.177, B3.21) | UsageFault with STKOF, or HardFault when UsageFault is not enabled or cannot be taken |
| any other core but the M0 (M0+, M3, M4, M7), if the chip data says it has an MPU | the highest MPU region as a no-access, execute-never guard (Armv6-M ARM DDI0419C B3.5.4 to B3.5.7, Armv7-M ARM DDI0403E.e B3.5.6 to B3.5.9) | HardFault on Armv6-M; MemManage on Armv7-M, which can escalate to HardFault |
| Cortex-M0, or a core of the second row without an MPU | none | |

The smallest region an MPU supports differs between chips, so the code probes it through RBAR
instead of assuming it. The guard is one such region, aligned to its size, and at least 128 bytes
when `microzig_options.cpu.enable_fpu` is set, so that the larger exception frame of code with
floating-point state cannot step over it ([nrf52-fpu.md](nrf52-fpu.md)). Privileged code
keeps the default memory map wherever no enabled region applies (PRIVDEFENA). The whole MPU is off
inside HardFault and NMI, so that a fault handler can still run.

## Invariants

1. **The guard takes stack, never data.** It lies entirely above the start of the free RAM, so
   alignment padding and the region itself come out of the space for the stack.
2. **No protection rather than a wrong one.** The bounds come from the linker symbols of the RAM
   region that holds the stack. The code installs nothing when they are missing or do not contain
   the stack top, when the stack is given by symbol name, when a stack address matches no RAM region
   or more than one, or when the current stack pointer is already at or below the limit.
3. **The heap is outside the stack.** Where protection is installed, `Allocator.heap(reserve)`
   raises the limit to the end of the memory it returns, before it returns it. Claims only raise the
   limit, so a second call cannot expose the first one's memory. If the new limit, after rounding,
   is not below the current stack pointer, it panics. With an MPU, padding and guard come out of
   `reserve`. The caller keeps `reserve` within the size of the linker heap; nothing checks it.
4. **A claim only moves protection that is already there.** `claim_heap` recognizes it by its
   address: an MSPLIM value, or an enabled highest MPU region, inside the default main stack's
   range. It keeps no other record, so an application's own region there would be moved. Claim the
   heap on the startup core before launching another one.
5. **The highest MPU region belongs to this facility** while it is enabled. Code that programs the
   MPU uses the others, and keeps PRIVDEFENA set.
6. `protect_main_stack` runs privileged, with interrupts masked or not yet enabled.

## Linker symbols

The generated script defines the free range of each RAM region N, counting only RAM regions. For
region 0 it starts at the heap start, which is the end of `.bss`; every other region is taken as
free from its origin. A custom linker script gets no protection until it defines the same symbols,
which only its author can do safely. The references are weak, so a missing symbol reads as zero and
invariant 2 applies.

The CH32V port defines the symbols of region 0 in its own script to describe its free RAM. No stack
limit is installed on RISC-V.

## Second core

On the RP2040 and the Arm cores of the RP2350, `launch_core1_with_stack` protects the buffer it was
given, on core 1, before the entry function runs. The guard lies inside the buffer. A buffer that
has room for the launch but not for a guard and the frames in use stays unprotected, without an
error. Nothing checks that the buffer is large enough for the launch itself, or that its end is
8-byte aligned, as the Arm calling convention needs; both are the caller's part. The RP2350's RISC-V
cores have no protection.

## Prior art

- pico-sdk installs an MPU guard at the bottom of each core's stack when `PICO_USE_STACK_GUARDS` is
  set. It is off by default there and does not follow the heap.
- The ESP port has no overflow detection. Its linker scripts instead require a minimum gap between
  static RAM and the top of the boot stack, which catches an image that is too large at build time.

## Evidence

- Address arithmetic, heap claims, region sizes and exhausted space: the tests in
  `stack_bounds.zig`.
- MPU register layouts for the M0+, M3, M4 and M7: `mpu_test.zig`. Both run in core's `zig build
  test`.
- Overflow faults before it reaches `.bss`: on hardware, an RP2040 (MPU) and an RP2350 (MSPLIM).
- An exception frame with floating-point state faults in the guard and writes nothing below it: on
  hardware, an nRF52840 (M4 MPU), by `selftest_fpu`.
- The M3 and M7 paths, the second core, heap claims and the opt-out are untested on hardware.

## Open questions

- An MPU guard catches only an access that lands in it. A function with a large frame can step over
  it. MSPLIM has no such gap.
- Protection that could not be installed is silent. `protect_main_stack` returns false, and neither
  startup nor the second-core launch looks at the result.
