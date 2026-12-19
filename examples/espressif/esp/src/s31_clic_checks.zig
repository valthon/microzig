//! Board-only secondary CLIC isolation and nested delivery probes.
//! ESP-IDF v6.1.1 interrupt_reg.h:15-23 describes the local CLIC view.
const std = @import("std");
const microzig = @import("microzig");
const irq = microzig.cpu.interrupt;
const csr = microzig.cpu.csr;
const system = microzig.hal.system;
const AtomicWord = std.atomic.Value(u32);
const low_source: system.CPU_Interrupt = .cpu_interrupt_2;
const high_source: system.CPU_Interrupt = .cpu_interrupt_3;
const low_slot: microzig.cpu.Interrupt = .interrupt8;
const high_slot: microzig.cpu.Interrupt = .interrupt9;
const wait_cycles = 3_200_000;
var flags: AtomicWord = .init(0);
var low_level: AtomicWord = .init(0);
var high_level: AtomicWord = .init(0);
var resumed_level: AtomicWord = .init(0);
var irq_stack_pointer: AtomicWord = .init(0);
var nested_stack_pointer: AtomicWord = .init(0);
// One-shot rendezvous: configured 1 holds the distinct secondary settings;
// configured 2 means the secondary abandoned the bounded wait.
var configured: AtomicWord = .init(0);
var primary_result: AtomicWord = .init(0);
const handshake_cycles = 320_000_000;

pub const Snapshot = struct {
    signature: u32 = 0,
    core: u32 = 0,
    priority8: u32 = 0,
    priority9: u32 = 0,
    threshold: u32 = 0,
    low_level: u32 = 0,
    high_level: u32 = 0,
    resumed_level: u32 = 0,
    return_level: u32 = 0,
    irq_sp: u32 = 0,
    nested_sp: u32 = 0,
    isolation: bool = false,
    parked_silent: bool = false,
    threshold_deferred: bool = false,
    nested: bool = false,

    pub fn passed(self: Snapshot) bool {
        return self.signature == 0xC11C_0001 and self.core == 1 and
            self.priority8 == 2 and self.priority9 == 3 and self.threshold == 4 and
            self.low_level == 2 and self.high_level == 3 and self.resumed_level == 2 and
            self.return_level == 0 and self.isolation and self.parked_silent and self.threshold_deferred and self.nested;
    }
};

fn wait_for(mask: u32) bool {
    const start = csr.cycle.read_raw();
    while (flags.load(.acquire) & mask != mask) {
        if (csr.cycle.read_raw() -% start >= wait_cycles) return false;
    }
    return true;
}

/// Sample the primary's local view while core 1 still holds its distinct
/// configuration. Publishing the result lets core 1 resume its nesting probe.
pub fn primary_isolation(priority8: irq.Priority, priority9: irq.Priority, threshold: irq.Priority) bool {
    if (system.core_id() != 0) return false;
    const start = csr.cycle.read_raw();
    while (configured.load(.acquire) == 0) {
        if (csr.cycle.read_raw() -% start >= handshake_cycles) {
            primary_result.store(2, .release);
            return false;
        }
    }
    microzig.hal.system.multicore.io_fence();
    const isolated = configured.load(.acquire) == 1 and
        irq.get_priority(low_slot) == priority8 and irq.get_priority(high_slot) == priority9 and
        irq.get_priority_threshold() == threshold and configured.load(.acquire) == 1;
    microzig.hal.system.multicore.io_fence();
    primary_result.store(if (isolated) 1 else 2, .release);
    return isolated;
}

fn await_primary() bool {
    microzig.hal.system.multicore.io_fence();
    configured.store(1, .release);
    const start = csr.cycle.read_raw();
    while (primary_result.load(.acquire) == 0) {
        if (csr.cycle.read_raw() -% start >= handshake_cycles) {
            configured.store(2, .release);
            return false;
        }
    }
    return primary_result.load(.acquire) == 1;
}

fn settle() void {
    const start = csr.cycle.read_raw();
    while (csr.cycle.read_raw() -% start < 32_000) {}
}

pub fn low_handler(frame: *microzig.cpu.TrapFrame) callconv(.c) void {
    irq_stack_pointer.store(asm volatile ("mv %[value], sp"
        : [value] "=r" (-> u32),
    ), .monotonic);
    low_source.set_pending(false);
    low_level.store(irq.current_level(), .monotonic);
    if (system.core_id() == 1 and irq.current_line(frame) == 24 and irq.current_level() == 2)
        _ = flags.fetchOr(1, .release);
    high_source.set_pending(true);
    if (wait_for(2)) {
        resumed_level.store(irq.current_level(), .monotonic);
        if (irq.current_level() == 2) _ = flags.fetchOr(4, .release);
    }
}

pub fn high_handler(frame: *microzig.cpu.TrapFrame) callconv(.c) void {
    nested_stack_pointer.store(asm volatile ("mv %[value], sp"
        : [value] "=r" (-> u32),
    ), .monotonic);
    high_source.set_pending(false);
    high_level.store(irq.current_level(), .monotonic);
    if (system.core_id() == 1 and irq.current_line(frame) == 25 and irq.current_level() == 3)
        _ = flags.fetchOr(2, .release);
}

/// Caller publishes the returned immutable snapshot to core 0. These sources
/// are available only before core-0 RTOS startup; no peripheral is borrowed.
pub fn run() Snapshot {
    var result: Snapshot = .{ .core = system.core_id() };
    if (result.core != 1 or !irq.globally_enabled() or irq.current_level() != 0) return result;
    const previous_threshold = irq.get_priority_threshold();
    const previous_low = irq.get_priority(low_slot);
    const previous_high = irq.get_priority(high_slot);
    defer {
        low_source.set_pending(false);
        high_source.set_pending(false);
        irq.disable(low_slot);
        irq.disable(high_slot);
        irq.map(low_source.source(), null);
        irq.map(high_source.source(), null);
        irq.set_priority(low_slot, previous_low);
        irq.set_priority(high_slot, previous_high);
        irq.set_priority_threshold(previous_threshold);
    }
    flags.store(0, .release);
    low_source.set_pending(false);
    high_source.set_pending(false);
    irq.map(low_source.source(), null);
    irq.map(high_source.source(), null);
    irq.set_type(low_slot, .level);
    irq.set_type(high_slot, .level);
    irq.set_priority(low_slot, @fromBackingInt(2));
    irq.set_priority(high_slot, @fromBackingInt(3));
    irq.enable(low_slot);
    irq.enable(high_slot);
    irq.set_priority_threshold(.zero);
    low_source.set_pending(true);
    settle();
    result.parked_silent = flags.load(.acquire) == 0;
    low_source.set_pending(false);
    irq.map(low_source.source(), low_slot);
    irq.map(high_source.source(), high_slot);
    irq.set_priority_threshold(@fromBackingInt(4));
    low_source.set_pending(true);
    settle();
    result.threshold_deferred = flags.load(.acquire) == 0;
    result.priority8 = @backingInt(irq.get_priority(low_slot));
    result.priority9 = @backingInt(irq.get_priority(high_slot));
    result.threshold = @backingInt(irq.get_priority_threshold());
    result.isolation = await_primary();
    irq.set_priority_threshold(.zero);
    result.nested = wait_for(7);
    result.low_level = low_level.load(.acquire);
    result.high_level = high_level.load(.acquire);
    result.resumed_level = resumed_level.load(.acquire);
    result.irq_sp = irq_stack_pointer.load(.acquire);
    result.nested_sp = nested_stack_pointer.load(.acquire);
    result.return_level = irq.current_level();
    result.signature = 0xC11C_0001;
    return result;
}

/// Foreground-only, before scheduler startup. The known interrupt return
/// restores thread level after each experiment, including the exception case.
pub fn return_level_probe(comptime interrupt: bool) struct { raised: u32, returned: u32 } {
    var raised: u32 = undefined;
    var returned: u32 = undefined;
    const cs = microzig.interrupt.enter_critical_section();
    defer cs.leave();
    asm volatile (
        \\csrr t3, mstatus
        \\csrr t4, mcause
        \\csrr t5, mepc
        // Raise MIL to the observed dispatch level using the working return.
        \\li t0, 0x803f0000
        \\csrw mcause, t0
        \\li t0, 0x1888
        \\csrc mstatus, t0
        \\li t0, 0x1800
        \\csrs mstatus, t0
        \\la t0, 1f
        \\csrw mepc, t0
        \\mret
        \\1:
        \\csrr %[raised], 0xfb1
        \\li t0, %[cause]
        \\csrw mcause, t0
        \\li t0, 0x1888
        \\csrc mstatus, t0
        \\li t0, 0x1880
        \\csrs mstatus, t0
        \\la t0, 2f
        \\csrw mepc, t0
        \\mret
        \\2:
        \\csrci mstatus, 8
        \\csrr %[mil], 0xfb1
        // Return at MIL zero before restoring historical trap state.
        \\li t0, 0x80000000
        \\csrw mcause, t0
        \\li t0, 0x1888
        \\csrc mstatus, t0
        \\li t0, 0x1800
        \\csrs mstatus, t0
        \\la t0, 3f
        \\csrw mepc, t0
        \\mret
        \\3:
        \\csrw mepc, t5
        \\csrw mcause, t4
        \\csrw mstatus, t3
        : [mil] "=&r" (returned),
          [raised] "=&r" (raised),
        : [cause] "i" (if (interrupt) @as(u32, 0x80000000) else @as(u32, 0)),
        : .{ .x5 = true, .x28 = true, .x29 = true, .x30 = true, .memory = true });
    return .{ .raised = raised, .returned = returned };
}
