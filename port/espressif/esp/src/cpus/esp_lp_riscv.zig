//! ESP32-C6 TRM v1.2 §§3.2, 3.3: LP has a single interrupt entry (30),
//! not the HP interrupt matrix. No nested interrupts. Clear sources in handler.
const microzig = @import("microzig");
const std = @import("std");
const companion = microzig.hal.lp_companion;
const root = @import("root");
const companion_enabled = @hasDecl(root, "lp_deep_companion") and root.lp_deep_companion;
const bench_trace = if (@hasDecl(root, "lp_companion_bench_trace")) root.lp_companion_bench_trace else struct {};

pub const InterruptOptions = struct {
    /// Receives `LPPERI.INTERRUPT_SOURCE`. Bit 4 (modem) can be asserted by
    /// HP radio activity whether or not the LP image uses it, and stays
    /// asserted until HP services the radio, so the handler can be re-entered
    /// until then. Check the bits the image owns rather than treating any
    /// call as its own event.
    handler: ?*const fn (sources: u8) callconv(.c) void = null,
    exception: ?*const fn (cause: u32, pc: u32) callconv(.c) noreturn = null,
};

pub const interrupt = struct {
    pub fn globally_enabled() bool {
        return asm volatile ("csrr %[v], mstatus"
            : [v] "=r" (-> u32),
        ) & 8 != 0;
    }
    pub fn enable_interrupts() void {
        asm volatile ("csrsi mstatus, 8" ::: .{ .memory = true });
    }
    pub fn disable_interrupts() void {
        asm volatile ("csrci mstatus, 8" ::: .{ .memory = true });
    }
    pub fn enable(_: enum { peripheral }) void {
        if (comptime companion_enabled) @compileError("ESP32-C6 LP companion service owns local IRQ delivery");
        asm volatile ("csrs mie, %[v]"
            :
            : [v] "r" (@as(u32, 1 << 30)),
            : .{ .memory = true });
    }
    pub fn disable(_: enum { peripheral }) void {
        if (comptime companion_enabled) @compileError("ESP32-C6 LP companion service owns local IRQ delivery");
        asm volatile ("csrc mie, %[v]"
            :
            : [v] "r" (@as(u32, 1 << 30)),
            : .{ .memory = true });
    }
};

pub fn export_startup_logic() void {
    if (comptime !companion_enabled) {
        @export(&start, .{ .name = "_start" });
        @export(&start_c, .{ .name = "lp_start_c" });
        @export(&trap, .{ .name = "lp_trap" });
        @export(&dispatch, .{ .name = "lp_dispatch" });
    } else {
        @export(&companion_start, .{ .name = "_start" });
        @export(&companion_entry, .{ .name = "lp_companion_entry" });
        @export(&companion_trap, .{ .name = "lp_trap" });
        @export(&companion_irq, .{ .name = "lp_companion_irq" });
        @export(&raise_trap, .{ .name = "lp_companion_raise_trap" });
        @export(&companion_start_c, .{ .name = "lp_start_c" });
    }
}

fn companion_start() linksection(".lp_start") callconv(.naked) noreturn {
    // Evaluate descriptor operands before emitting the naked entry. The
    // descriptor must start at image offset 0x84 in every optimization mode.
    const bytes = companion.descriptor_bytes;
    const read = std.mem.readInt;
    asm volatile (
        \\.option push
        \\.option norvc
        \\.option norelax
        \\j lp_companion_entry
        \\.word %[a], %[b], %[c], %[d]
        \\.word microzig_bss_end
        \\.option pop
        :
        : [a] "i" (comptime read(u32, bytes[0..4], .little)),
          [b] "i" (comptime read(u32, bytes[4..8], .little)),
          [c] "i" (comptime read(u32, bytes[8..12], .little)),
          [d] "i" (comptime read(u32, bytes[12..16], .little)),
    );
}

fn companion_entry() callconv(.naked) noreturn {
    if (comptime @hasDecl(bench_trace, "reset_entries_address")) asm volatile (
        \\li t0, %[address]
        \\lw t1, 0(t0)
        \\addi t1, t1, 1
        \\sw t1, 0(t0)
        \\fence iorw, iorw
        :
        : [address] "i" (bench_trace.reset_entries_address),
    );
    asm volatile (
        \\csrci mstatus, 8
        \\csrw mie, zero
        \\.option push
        \\.option norelax
        \\la gp, __global_pointer$
        \\.option pop
        \\la t0, __lp_fault_stack_top
        \\csrw mscratch, t0
        \\la sp, __lp_stack_top
        \\li t0, 0x50000001
        \\csrw mtvec, t0
        \\fence.i
        \\tail lp_start_c
    );
}

fn raise_trap() callconv(.naked) noreturn {
    asm volatile (".word 0");
}

fn companion_trap() callconv(.naked) noreturn {
    const bench_context = comptime @hasDecl(bench_trace, "trap_context_address");
    asm volatile (
        \\csrci mstatus, 8
        \\csrw mie, zero
    ++ (if (bench_context) "\nmv a3, sp\n" else "\n") ++
        \\la sp, __lp_fault_stack_top
        \\csrw mscratch, sp
        \\li t0, 0x50003f28
        \\lw t1, 0(t0)
        \\bnez t1, 2f
        \\li t1, 1
        \\sw t1, 0(t0)
        \\fence iorw, iorw
    ++ "\n" ++ (if (bench_context) std.fmt.comptimePrint(
        \\li t0, {d}
        \\sw ra, 0(t0)
        \\sw a3, 4(t0)
        \\csrr t1, mcycle
        \\sw t1, 8(t0)
    , .{bench_trace.trap_context_address}) else "") ++ "\n" ++
        \\csrr a0, mepc
        \\csrr a1, mcause
        \\csrr a2, mtval
        \\tail lp_companion_sync_fault
        \\
        \\2: li t2, 2
        \\bne t1, t2, 3f
        \\csrr t0, mepc
        \\la t1, lp_companion_raise_trap
        \\bne t0, t1, 3f
        \\tail lp_companion_terminal
        \\
        \\3: wfi
        \\j 3b
    );
}

comptime {
    asm (
        \\.section .lp_vectors,"ax"
        \\.balign 256
        \\.option push
        \\.option norvc
        \\.rept 30
        \\j lp_trap
        \\.endr
    ++ (if (companion_enabled) "\nj lp_companion_irq\n" else "\nj lp_trap\n") ++
        \\j lp_trap
        \\.option pop
    );
}

fn start() linksection(".lp_start") callconv(.naked) noreturn {
    asm volatile (
        \\csrci mstatus, 8
        \\csrw mie, zero
        \\.option push
        \\.option norelax
        \\la gp, __global_pointer$
        \\.option pop
        \\la sp, __lp_stack_top
        \\li t0, 0x50000000
        \\csrw mtvec, t0
        \\fence.i
        \\tail lp_start_c
    );
}

fn start_c() callconv(.c) noreturn {
    // Each wake resets the CPU. Mailbox lies outside .bss and survives.
    microzig.utilities.initialize_system_memories(.bss_only);
    const entry = @extern(*const fn () callconv(.c) noreturn, .{ .name = "microzig_main" });
    entry();
}

fn companion_start_c() callconv(.c) noreturn {
    microzig.utilities.initialize_system_memories(.bss_only);
    lp_companion_restart();
    const entry = @extern(*const fn () callconv(.c) noreturn, .{ .name = "microzig_main" });
    entry();
}

// Preserve every caller-saved register before calling the C ABI dispatcher.
// Callee-saved registers are preserved by dispatch; interrupts stay masked.
const save_irq_registers =
    \\addi sp, sp, -64
    \\sw ra, 0(sp)
    \\sw t0, 4(sp)
    \\
++ save_irq_registers_after_t0;
const save_irq_registers_after_t0 =
    \\sw t1, 8(sp)
    \\sw t2, 12(sp)
    \\sw a0, 16(sp)
    \\sw a1, 20(sp)
    \\sw a2, 24(sp)
    \\sw a3, 28(sp)
    \\sw a4, 32(sp)
    \\sw a5, 36(sp)
    \\sw a6, 40(sp)
    \\sw a7, 44(sp)
    \\sw t3, 48(sp)
    \\sw t4, 52(sp)
    \\sw t5, 56(sp)
    \\sw t6, 60(sp)
;
const restore_irq_registers =
    \\lw ra, 0(sp)
    \\lw t0, 4(sp)
    \\lw t1, 8(sp)
    \\lw t2, 12(sp)
    \\lw a0, 16(sp)
    \\lw a1, 20(sp)
    \\lw a2, 24(sp)
    \\lw a3, 28(sp)
    \\lw a4, 32(sp)
    \\lw a5, 36(sp)
    \\lw a6, 40(sp)
    \\lw a7, 44(sp)
    \\lw t3, 48(sp)
    \\lw t4, 52(sp)
    \\lw t5, 56(sp)
    \\lw t6, 60(sp)
;

fn trap() callconv(.naked) noreturn {
    asm volatile (save_irq_registers ++ "\ncall lp_dispatch\n" ++ restore_irq_registers ++ "\naddi sp, sp, 64\nmret");
}

fn companion_irq() callconv(.naked) noreturn {
    // Trap entry masks MIE. Spill t0 on the dedicated stack and restore
    // mscratch before calling the dispatcher or taking a fault handoff.
    asm volatile (
        \\.option push
        \\.option norvc
        \\csrrw sp, mscratch, sp
        \\sw t0, -76(sp)
        \\csrrw t0, mscratch, sp
        \\addi sp, sp, -80
        \\sw t0, 64(sp)
        \\.option pop
        \\sw ra, 0(sp)
        \\
    ++ save_irq_registers_after_t0 ++
        \\
        \\csrr a0, mepc
        \\csrr a1, mcause
        \\csrr a2, mtval
        \\call lp_dispatch_companion
        \\
    ++ restore_irq_registers ++
        \\
        \\.option push
        \\.option norvc
        \\lw sp, 64(sp)
        \\mret
        \\.option pop
    );
}

fn dispatch() callconv(.c) void {
    const cause = asm volatile ("csrr %[v], mcause"
        : [v] "=r" (-> u32),
    );
    if (cause == 0x8000001e) {
        if (microzig.options.interrupts.handler) |handler| {
            handler(microzig.chip.peripherals.LP_PERI.INTERRUPT_SOURCE.read().LP_INTERRUPT_SOURCE);
            return;
        }
    }
    const pc = asm volatile ("csrr %[v], mepc"
        : [v] "=r" (-> u32),
    );
    if (microzig.options.interrupts.exception) |handler| handler(cause, pc);
    // Fail closed for unhandled traps; no HP ROM/logger is available.
    interrupt.disable_interrupts();
    while (true) asm volatile ("wfi");
}

extern fn lp_companion_restart() void;
