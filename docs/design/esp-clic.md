# ESP CLIC trap path and interrupt API

Covers: port/espressif/esp/src/cpus/esp_riscv.zig, port/espressif/esp/src/cpus/esp_riscv/clic.zig, port/espressif/esp/src/hal/usb_serial_jtag.zig

Status: implemented for ESP32-S31. `selftest_s31` passes on a Waveshare ESP32-S31-Zero (chip revision v0.0).

## Purpose

This doc describes the CPU interrupt layer for Espressif RISC-V HP cores that have a CLIC instead of the
C3/C6/H2 interrupt controller. The ESP32-S31 is the first such chip ([bring-up](esp32-s31.md)); the
ESP32-P4 reuses the layer with the deltas in [P4 deltas](#p4-deltas). It covers:
- the `mtvt` vector table
- trap entry and exit, including hardware nesting and the FP save rule
- how `microzig.cpu.interrupt` maps onto CLIC levels and the threshold
- how each consumer of priority, threshold and nesting keeps its meaning

It does not cover the interrupt matrix sources (per chip) or core 1 (S31 phase 3).

Sources:
- **IDF**: ESP-IDF v6.1.1, paths relative to `components/`.
- **CLIC registers**: `soc/esp32s31/include/soc/clic_reg.h`; the CSR helpers are in `riscv/include/riscv/csr_clic.h`
  and `riscv/include/esp_private/interrupt_clic.h`.

## Code map

- `cpus/esp_riscv.zig`: `_start`, CSR helpers, critical sections, `TrapFrame`, `_vector_table` generator. It selects
  `esp_riscv/clic.zig` or the existing controller code by `cpu_config.chip`, so C3/C6/H2 images do not change.
- `cpus/esp_riscv/clic.zig`:
  - `interrupt.*` on the `CLIC_INT_CTRL[n]` byte views and the `mintthresh` CSR
  - `dispatch_masked`
  - `mtvt` table generator, trap entry and exit
  - `init` (`MNLBITS` write and readback)
- `cpus/esp_riscv/esp32_s31.zig`: the `Source` enum, the parked line, the threshold access kind (`csr`).

## Invariants

- **Lines.** CLIC line = MicroZig `interruptN` + 16, N in 1..31. Lines 0-15 are the CLINT and software lines and are
  never mapped. A matrix map field holds the full line number (IDF `hal/include/hal/interrupt_clic_ll.h:35-48`).
- **Parking.**
  - An unmapped source is written to line 22 (`interrupt6`), as IDF's `INT_MUX_DISABLED_INTNO` does
    (`esp_hw_support/port/esp32s31/esp_cpu_intr.c`).
  - `require_peripheral_interrupt` gains an S31 arm: `enable`, `set_priority`, `set_type` and `map` panic for
    `interrupt6`. C6 and H2 keep their current checks in `enable` and `map` (C6 rejects 3, 4 and 7, where
    `interrupt6` is a valid peripheral line; H2 rejects 3, 4, 6 and 7;
    `esp_riscv.zig:require_peripheral_interrupt`).
  - `init_interrupts` writes line 22's `IE` 0 and level 0 directly, not through the public calls.
  - `get_mapped_interrupt` returns null for line 22.
- **Priority.** On CLIC chips `Priority` is `enum(u3) { zero = 0, lowest = 1, highest = 7, _ }`. `NLBITS` is 3
  (`clic_reg.h:13`).
  - Level *p* is written as `CTL = (p << 5) | 0x1F` (`csr_clic.h:59` `NLBITS_TO_BYTE`).
  - Level 0 is never taken, so `zero` masks, as on C3/C6/H2.
  - A literal above 7 is a compile error, never a silent merge.
- **Threshold.** A line is taken when its level is strictly above both `mintstatus.MIL` and the `mintthresh` level
  (inclusive masking: `interrupt_clic.h:198-203`).
  - `set_priority_threshold(t)` writes `NLBITS_TO_BYTE(max(t, 1) - 1)`, so priority ≥ *t* is taken: the C3/C6/H2
    meaning (`esp_riscv.zig:set_priority_threshold`).
  - `get_priority_threshold` decodes level 0 as `.zero` and level *L* ≥ 1 as *L* + 1. Thresholds `zero` and `lowest`
    have the same effect on every controller, so the byte 0x1F reads back as the canonical `.zero`. Values 2..7
    round-trip.
  - The highest threshold, 7, still takes level 7, as threshold 15 still takes priority 15 on C6/H2.
  - S31 uses `mintthresh` CSR 0x347 and `mintstatus` CSR 0xFB1, MIL in bits 31:24 (`INTTHRESH_STANDARD` 1:
    `soc/esp32s31/include/soc/interrupt_reg.h:28`; `csr_clic.h:40-65`).
- **`MNLBITS`.** `clic.zig:init` writes 3 to `CLIC_INT_CONFIG.MNLBITS` before any line is enabled and reads it back;
  any readback other than 3 panics, or on S31 core 1 stops that core through
  `hal/system/multicore_s31.zig:secondary_fault`.
  - The field resets to 0 (`clic_reg.h:27-32`).
  - IDF writes it only in its TEE (`esp_tee/subproject/main/soc/esp32c5/esp_tee_secure_sys_cfg.c:55-56`), so the app
    path's value is not documented.
- **Line from `mcause`.** The line is `mcause & 0xFFF` (IDF `riscv/include/esp_private/vectors_const.h:25`; esp-hal
  uses 0x3F, `esp-metadata/devices/esp32s31/soc.toml:36`; both cover 16..47).
  - On a CLIC `mcause` also carries MINHV (bit 30), MPP (29:28) and MPIL (23:16).
  - The C trap stub saves the raw cause and its masked line in the frame while MIE is clear.
    Dispatch and fatal diagnostics use the saved cause. A C handler uses
    `interrupt.current_line(frame)` throughout its call, including after preemption.
    A nested trap can replace live `mcause` before the outer handler executes its first instruction.
- **Vectoring.**
  - `mtvec` holds the exception entry with mode 3, 64-byte aligned (IDF `riscv/vectors_clic.S:45-50`).
  - `mtvt` is 64-byte aligned (`vectors_clic.S:67`). `mtvt[16 + N]` holds the address of `_interruptN_stub` for a C
    handler, or of the naked handler itself. On core 0, reserved and unassigned slots point directly to [fault.entry](esp-fault.md). Slot 16 has no MicroZig interrupt number.
  - `clic.zig:init` sets `SHV` on lines 16..47.
  - The generator keeps `_vector_table`'s slot injection (USJ logger, LP companion, `expect_handler`). It emits table
    words instead of `j` instructions.
- **Nesting rule.** The interrupt stub saves `mepc`, `mcause`, `mstatus` and `mtval` with `MIE` clear, sets `MIE`, calls the
  handler, clears `MIE`, and writes back `mepc`, `mtval`, `mcause` and then `mstatus` before `mret`.
  - `mret` restores `MIL` from `mcause.MPIL` and `MIE` from `MPIE`, so a nested trap that clobbered `mcause` would
    return at the wrong level (IDF `riscv/vectors.S:546-555`).
  - There is no software threshold raise.
- **C exceptions.** As on C3/C6/H2, a custom C exception handler runs with MIE clear. It
  can write `csr.mepc` to select the resume address, which the exception stub leaves in place
  for `mret`. Without a handler the exception entry jumps to `fault.entry` before touching the interrupted stack.
- **Naked handlers.** The hardware enters a naked handler with `MIE` clear, `MIL` = its level, and `mepc`/`mcause` set
  for its own `mret`.
  - Contract: by its `mret`, `mepc` and `mcause` (MPIL, MPP, MPIE) hold what they held at entry, or what a saved
    context holds for the context it returns to.
  - It sets `MIE` only after saving them.
  - The RTOS naked handler (`rtos.zig:interrupt_handler`) is the only one in the tree; the RTOS is S31 phase 3, so it is "not ported"
    in phase 1.
- **Preemption.** A line preempts only at a level strictly above the running one, so a handler is never re-entered at
  its own level.
- **Critical sections** clear `mstatus.MIE` as on C3/C6/H2 ([interrupts.md](interrupts.md)). They do not use the
  threshold.
- **FP.** The CLIC C stub saves and restores the caller-saved FP registers and `fcsr` when the trapped
  context's `mstatus.FS` is Initial, Clean or Dirty. It skips the FP instructions when FS is Off and restores
  the original FS from the saved `mstatus`. `_start` sets FS to Initial (RISC-V privileged spec, `mstatus.FS`).
- **Trigger type.** Phase 1 takes level lines only: `set_type(.edge)` panics on CLIC chips until the open question on
  edge clearing is settled. Every phase-1 source is a level source (GPIO, SYSTIMER, UART, USJ, FROM_CPU).
- **Byte stores.** Each per-line write is one byte store to that line's `IP`, `IE`, `ATTR` or `CTL` byte
  (`clic_reg.h:69-111`), so `enable`/`disable` need no section.

## Design tables

### Phases

| Phase | Hardware doing | Entered by | Left by | Owner |
| --- | --- | --- | --- | --- |
| `thread` | `MIL` 0, threshold level *T* | reset, final `mret` | a line above max(*T*, 0) with `MIE` set; an exception | hardware |
| `masked` | `MIE` clear | `enter_critical_section` | `leave` | the caller |
| `entry(L)` | `MIE` clear, `MIL` *L*, old level in `mcause.MPIL` | SHV fetch of `mtvt[line]` | stub sets `MIE` after saving | the stub |
| `handler(L)` | `MIE` set, `MIL` *L* | `entry(L)` | handler return | the handler |
| `exit` | `MIE` clear | handler return | `mret` | the stub |
| `exception` | `MIE` clear, at `mtvec` | a synchronous trap | a custom C handler returns, or the fault path takes over | the exception entry |

### Ownership

| State | Written by | Read by | Guard |
| --- | --- | --- | --- |
| `CLIC_INT_CTRL[n]` `IE`, `CTL`, `ATTR` | `enable`, `disable`, `set_priority`, `set_type`, `init` | hardware | none: one byte store |
| `CLIC_INT_CTRL[n].IP` | hardware; `clear_pending` | hardware, `Status` | byte store |
| matrix map word per source | `map` | hardware | none: one word per source |
| `mintthresh` | `set_priority_threshold`, `init_interrupts` | hardware, `get_priority_threshold`, `dispatch_masked` | one `csrw` |
| `mepc`, `mcause`, `mstatus`, `mtval` and masked line in the frame | hardware cause and CSR state saved by the stub | dispatch, the handler and the stub | captured while `MIE` is clear |
| FP registers, `fcsr` | any context | any context | the FP rule |

### Events × phases

| Event | `thread` | `masked` | `handler(L)` | `exit` | Cleared |
| --- | --- | --- | --- | --- | --- |
| level line, level > max(*L*, *T*) | taken | pending | nested `entry` | pending | by the handler clearing its source; `IP` follows the source |
| level line, level ≤ max(*L*, *T*) | pending | pending | pending | pending | as above |
| edge line | not reachable in phase 1: `set_type(.edge)` panics | | | | open question below |
| FROM_CPU pend (level) | taken | pending | taken if higher | pending | handler writes 0 to its `FROM_CPU_n` register |
| exception | `exception` | `exception` | `exception` | `exception` | custom handler handles the cause and can advance MEPC; default reports and restarts or halts |

### Entry points × phases

| Call | `thread` | `masked` | `handler(L)` |
| --- | --- | --- | --- |
| `enable`, `disable`, `set_priority`, `set_type`, `map` | run | run | run; a level change takes effect at once: raising the running line's level while its source is asserted re-enters the handler, so clear the source first |
| `set_priority_threshold` | run | run | run; `MIL` still applies |
| `get_priority_threshold`, `dispatch_masked` | run | run | run |
| `enter_critical_section` | run | nests | run |

### Timing budget

| Quantity | Value | Source | Used in |
| --- | --- | --- | --- |
| entry latency, `mintthresh` write to effect | not published: the TRM HP CPU chapter is "to be added later" | measured by `selftest_s31` | no phase-1 caller depends on it |

### Spec rules

| Clause | Rule | Test |
| --- | --- | --- |
| `csr_clic.h:57-59` | level byte `(L << 5) \| 0x1F`, decode `byte >> 5` | host test of the encoder and the threshold round trip |
| `interrupt_clic.h:198-203` | threshold is inclusive | `selftest_s31` threshold check |
| `vectors.S:546-555` | restore `mcause` before `mret` | `selftest_s31` nesting check |
| `vectors_const.h:25` | line = `mcause & 0xFFF` | host test of `current_line` with MPIL and MPP bits set |
| `interrupt_clic_ll.h:35-48` | map value = line 16..47 | host test of the map encoder |

### Consumer trace

Every user of priority, threshold, nesting or `mcause` in `port/`, `drivers/`, `modules/` and `examples/` that is
not specific to a chip with a CLIC.
`drivers/` and `modules/` have none; `rtos.Priority` and `modules/freertos` `set_priority` are task priorities.

| Consumer | Uses | Meaning on C3/C6/H2 | Under CLIC |
| --- | --- | --- | --- |
| `esp_riscv.zig:init_interrupts` | threshold `.zero`; every line `.lowest`, level type, disabled | clean state | same calls; line 22 written directly |
| `esp_riscv.zig:_handle_interrupt` | `get_priority`, threshold raise to *p* + 1 when *p* < 15 | software nesting | hardware nesting; no threshold write, no literal 15 |
| `esp_riscv/fault.zig:report` | raw `mcause` saved by `entry` | interrupt bit and cause | low 12 bits hold the cause, upper bits include saved state |
| `usb_serial_jtag.zig:caller_masked` | `!MIE or threshold != .zero` | a pend would not be taken now | calls `interrupt.dispatch_masked()` (below) |
| `usb_serial_jtag.zig`, the service handler's setup; `rtos.zig:init` | `set_priority(slot, dispatch_priority)` (`.lowest`) | lowest taken level | level 1, the lowest taken level |
| `rtos.zig:interrupt_handler` (naked), `rtos.zig:interrupt_identity` | entry contract; `mcause.code` | nesting identity | phase 3: the naked handler captures its own line before setting MIE, following the naked context contract above |
| `radio.zig:init_radio`, `radio/timer.zig:reserve`, `radio/ble/controller.zig:intr_alloc`, `radio/bluetooth_coex.zig:publish_irqs`, `radio/ieee802154/portable_mac.zig:acquire` | `.highest` | top priority | level 7 (radios are S31 phase 7) |
| `radio/bluetooth_coex.zig:publish_irqs`, `radio/ieee802154/portable_mac.zig:acquire` | `get_priority == .highest` | check | unchanged; byte decode returns 7 |
| `examples/.../systimer.zig:main` | threshold `.zero`, `.highest` | example setup | unchanged |
| `examples/.../ieee802154_bench.zig:sfd` | `.highest`, `highest - 1` by backing int | C6/H2 bench | not built for the S31 |
| `selftest_shared_regs.zig`, `selftest_timers.zig`, `selftest_gpio_irq.zig`, `selftest_rtos.zig`, `selftest_sleep.zig`, `selftest_usj_hold.zig`, `selftest_h2.zig`, `selftest_h2_i2c.zig` | `.highest`, `.lowest` | C3/C6/H2 self-tests | not built for the S31 |
| `coex_ieee802154.zig:trap_handler`, `openthread_cli.zig`'s panic, `selftest_ieee802154_timed_ack.zig:radio_interrupted_last` | raw `mcause` | C6/H2 diagnostics | not built for the S31 |

`dispatch_masked()` is true when an interrupt at `dispatch_priority` would not be taken in the current context:
- C3/C6/H2: `!MIE or threshold != .zero`, unchanged. Inside `_handle_interrupt` the raised threshold makes it true.
- CLIC: `!MIE or mintstatus.MIL ≥ 1 or threshold level ≥ 1`. A handler fails the `MIL` test, because hardware nesting
  leaves the threshold alone.

Under CLIC the [USB Serial/JTAG logger](usb_serial_jtag_logger.md#service-mode-contexts) handler runs at `MIL` 1;
every higher level preempts it and nothing else runs it.

## Prior art

- `cpus/esp_riscv.zig`: the stub and `trap_common` frame, slot injection, `expect_handler`, `require_peripheral_interrupt`
  and the H2 park on `interrupt6` (`esp_riscv/esp32_h2.zig:sdk_disabled_interrupt`) are reused. The `u4` priority and
  the software threshold raise stay with C3/C6/H2.
- IDF `riscv/vectors_clic.S`, `riscv/vectors.S`: the reference trap path. IDF points every free line at one
  `_interrupt_handler` and decodes the line from `mcause`. MicroZig keeps one stub per line, because the stub already
  loads its handler's address, so dispatch needs no table lookup. IDF saves FP through coprocessor ownership. MicroZig
  uses the FS rule because `SOC_CPU_HAS_FPU_EXT_ILL_BUG` (`soc/esp32s31/include/soc/soc_caps.h:194`) makes lazy
  saving unsound.
- esp-hal: the `cpu_mcause_mask` 0x3F (`soc.toml:36`) agrees with 0xFFF for lines 0..47.

## P4 deltas

The ESP32-P4 has the same `NLBITS` 3 and line offset 16 (`soc/esp32p4/include/soc/clic_reg.h:13-15`). It reuses
this layer except for:
- P4 v3 uses MNLBITS at bits 3:0. P4 v1 and S31 use the legacy field at bits 4:1
  (IDF P4 `clic_reg.h`).
- base 0x20800000 (P4 `clic_reg.h:17-18`) vs 0x10800000 on the S31
- before rev 3 the threshold is the memory-mapped `CLIC_INT_THRESH_REG`, written with `MIE` clear, and `mintstatus`
  is CSR 0x346 (`soc/esp32p4/include/soc/interrupt_reg.h:28-42`). The per-chip module selects
  `threshold_access: enum { csr, mmio }`.

## Shared patterns

- [Interrupt handling](interrupts.md): handler table at compile time, `expect_handler`, critical sections.
- [ESP shared registers](esp-shared-registers.md): the CLIC needs no guard for per-line state, which is one byte per
  line.

## Evidence

Plan: `selftest_s31` on the Waveshare ESP32-S31-Zero ([bring-up evidence](esp32-s31.md#evidence)) and host tests in
`build.zig`.
- encoder, threshold round trip, `current_line`, map encoding: host tests on `clic.zig`
- `MNLBITS` readback 3: `selftest_s31` startup
- inclusive threshold: a pend at level *t* is held with threshold *t* + 1 and taken at *t*
- nesting and the `mcause` restore: a SYSTIMER alarm at a higher level fires inside a GPIO handler, a same-level pend
  waits, the outer frame still identifies the GPIO line after preemption, and both return to `thread` at `MIL` 0
- custom C exception resume: `selftest_s31` advances MEPC past ECALL and resumes
- `dispatch_masked` in `thread`, `masked` and `handler(1)`: `selftest_s31`
- FP rule: the thread keeps its caller-saved FP register, `fcsr` and FS across an FP-using handler, tested with FS Dirty, Initial and Clean
- parking: a source mapped then unmapped reads back line 22, and no trap arrives

## Open questions

- Is an edge line's `IP` cleared by hardware on SHV entry? IDF's `rv_utils_intr_edge_ack` sets the bit
  (`interrupt_clic.h:226-229`). A hardware test settles it before `set_type(.edge)` is allowed.
- Does `MNLBITS` read back 3 after the write? IDF's app never writes it.
