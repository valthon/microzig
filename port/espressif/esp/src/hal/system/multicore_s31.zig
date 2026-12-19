//! One-shot S31 secondary ownership and FROM_CPU mailboxes.
const std = @import("std");
const microzig = @import("microzig");
const system = @import("esp32_s31.zig");
const shared = @import("shared-registers");
const p = microzig.chip.peripherals;
pub const Options = system.MulticoreOptions;
const options = microzig.options.hal.multicore;
const root = @import("root");
const logic = @import("s31_launch.zig");
pub const Phase = logic.Phase;
pub const FaultReason = enum(u32) { rtos_wrong_core, startup_timeout, protection, exception, unhandled_trap, route_failed, primary_handler_wrong_core };
pub const FaultRecord = struct { reason: FaultReason, cause: u32, pc: u32 };
pub const Descriptor = struct {
    entry: *const fn (?*anyopaque) noreturn,
    argument: ?*anyopaque = null,
    stack: []align(16) u8,
    interrupt_stack: []align(16) u8,
    timeout_us: u64,
};
pub const Error = error{ WrongCore, Masked, InvalidDescriptor, Busy, AlreadyLaunched, Failed, Timeout, NotReady, InvalidReason, TimeUninitialized, RouteFailed };
pub export var s31_launch_state: u32 = 0;
pub export var s31_core1_sp: u32 = 0;
pub export var s31_core1_irq_sp: u32 = 0;
var ready_ack: u32 = 0;
var fault_flag: u32 = 0;
var fault: FaultRecord = undefined;
var descriptor: Descriptor = undefined;
var pending = [_]u32{ 0, 0 };
var acceptance_budget: u64 = 0;
extern const _iram_text_end: u8;
extern const microzig_heap_start: u8;

fn read_cycle() u64 {
    while (true) {
        const high = microzig.cpu.csr.Csr(0xb80, u32).read_raw();
        const low = microzig.cpu.csr.Csr(0xb00, u32).read_raw();
        if (microzig.cpu.csr.Csr(0xb80, u32).read_raw() == high)
            return (@as(u64, high) << 32) | low;
    }
}
pub const doorbell_interrupt: microzig.cpu.Interrupt = @fromBackingInt(30);
pub const reason_mask: u32 = options.reason_mask;
extern fn ets_set_appcpu_boot_addr(address: u32) callconv(.c) void;

pub inline fn io_fence() void {
    asm volatile ("fence iorw, iorw" ::: .{ .memory = true });
}
pub fn state() Phase {
    const cs = microzig.interrupt.enter_critical_section();
    defer cs.leave();
    const phase: Phase = @fromBackingInt(@intCast(@atomicLoad(u32, &s31_launch_state, .acquire)));
    if (system.core_id() == 0 and phase != .failed and @atomicLoad(u32, &fault_flag, .acquire) != 0) {
        @atomicStore(u32, &s31_launch_state, @backingInt(Phase.failed), .release);
        return .failed;
    }
    return phase;
}
pub fn fault_record() ?FaultRecord {
    if (@atomicLoad(u32, &fault_flag, .acquire) == 0) return null;
    return fault;
}
pub fn secondary_fault(reason: FaultReason) noreturn {
    microzig.cpu.interrupt.disable_interrupts();
    if (@atomicLoad(u32, &fault_flag, .acquire) == 0) {
        fault = .{ .reason = reason, .cause = microzig.cpu.csr.mcause.read_raw(), .pc = microzig.cpu.csr.mepc.read_raw() };
        @atomicStore(u32, &fault_flag, 1, .release);
    }
    park();
}
fn park() noreturn {
    microzig.cpu.interrupt.disable_interrupts();
    while (true) asm volatile ("wfi");
}
fn range_valid(bytes: []align(16) u8) bool {
    const start = @intFromPtr(bytes.ptr);
    // Only stationary application RAM, excluding executable bytes, heap/boot
    // stack and the core-0 trap stack. Reclaimed ROM RAM is not a stack pool.
    const low = @intFromPtr(&_iram_text_end);
    const high = @intFromPtr(&microzig_heap_start);
    if (!logic.valid_stack(start, bytes.len, low, high)) return false;
    const irq_start = @intFromPtr(&microzig.cpu.interrupt_stack);
    if (logic.overlap(start, bytes.len, irq_start, @sizeOf(@TypeOf(microzig.cpu.interrupt_stack)))) return false;
    inline for (.{ &s31_launch_state, &s31_core1_sp, &s31_core1_irq_sp, &ready_ack, &fault_flag, &fault, &descriptor, &pending, &acceptance_budget }) |object| {
        if (logic.overlap(start, bytes.len, @intFromPtr(object), @sizeOf(@TypeOf(object.*)))) return false;
    }
    return true;
}
fn route_local() error{RouteFailed}!void {
    const irq = microzig.cpu.interrupt;
    const cs = microzig.interrupt.enter_critical_section();
    defer cs.leave();
    const source: system.CPU_Interrupt = if (system.core_id() == 0) .cpu_interrupt_0 else .cpu_interrupt_1;
    irq.disable(doorbell_interrupt);
    set_doorbell(source, false);
    irq.map(source.source(), doorbell_interrupt);
    irq.set_type(doorbell_interrupt, .level);
    irq.set_priority(doorbell_interrupt, .lowest);
    irq.enable(doorbell_interrupt);
    io_fence();
    if (irq.get_mapped_interrupt(source.source()) != doorbell_interrupt or
        !irq.is_enabled(doorbell_interrupt) or
        irq.get_type(doorbell_interrupt) != .level or
        irq.get_priority(doorbell_interrupt) != .lowest)
    {
        irq.disable(doorbell_interrupt);
        return error.RouteFailed;
    }
}
pub fn launch_core1(config: Descriptor) Error!void {
    const core = system.core_id();
    // Preserve wrong-core rejection before consulting any local mask or state.
    try logic.preflight(core, if (core == 0) microzig.cpu.interrupt.dispatch_masked() else false);
    try logic.launch_gate(state());
    if (!range_valid(config.stack) or !range_valid(config.interrupt_stack) or config.timeout_us == 0) return error.InvalidDescriptor;
    const a = @intFromPtr(config.stack.ptr);
    const b = @intFromPtr(config.interrupt_stack.ptr);
    if (logic.overlap(a, config.stack.len, b, config.interrupt_stack.len)) return error.InvalidDescriptor;
    const entry = @intFromPtr(config.entry);
    if (entry < 0x2f000000 or entry >= @intFromPtr(&_iram_text_end) or entry % 2 != 0) return error.InvalidDescriptor;
    if (!options.enable) return error.InvalidDescriptor;
    if (!microzig.hal.time.is_initialized()) return error.TimeUninitialized;
    const now = microzig.hal.time.get_time_since_boot().to_us();
    const end = std.math.add(u64, now, config.timeout_us) catch return error.InvalidDescriptor;
    const frequencies = @import("../clocks/esp32_s31.zig").read_frequencies() catch return error.InvalidDescriptor;
    const cycles = (@as(u128, config.timeout_us) * frequencies.cpu + 999_999) / 1_000_000;
    if (cycles > std.math.maxInt(u64)) return error.InvalidDescriptor;
    const budget: u64 = @intCast(cycles);
    const foreground_top: u32 = @intCast(a + config.stack.len);
    const interrupt_top: u32 = @intCast(b + config.interrupt_stack.len);
    if (comptime @hasDecl(root, "s31_startup_probe")) root.s31_startup_probe.before_reserve();
    {
        const cs = microzig.interrupt.enter_critical_section();
        defer cs.leave();
        // Validation can be preempted by another core-0 foreground caller.
        // Recheck and publish the complete reservation without a task switch
        // between the admission sample and immutable metadata publication.
        try logic.launch_gate(state());
        descriptor = config;
        acceptance_budget = budget;
        s31_core1_sp = foreground_top;
        s31_core1_irq_sp = interrupt_top;
        route_local() catch {
            @atomicStore(u32, &s31_launch_state, @backingInt(Phase.failed), .release);
            return error.RouteFailed;
        };
        @atomicStore(u32, &s31_launch_state, @backingInt(Phase.starting), .release);
        io_fence();
    }
    // IDF v6.1.1 cpu_utility_ll.h:41-49,70-83.
    shared.modify(&p.PMU.CPU_STALL_SW, .{ .HPCORE1_SW_STALL_CODE = 0xff });
    while (p.HP_SYS.HP_CPU_CORESTALLED_ST.read().HP_REG_CORE1_CORESTALLED_ST != 0) {
        if (microzig.hal.time.get_time_since_boot().to_us() >= end) return fail_timeout();
    }
    shared.modify(&p.HP_SYS_CLKRST.HPCORE1_CTRL0, .{ .REG_CORE1_CPU_CLK_EN = 1 });
    shared.modify(&p.HP_SYS_CLKRST.HPCORE1_CTRL0, .{ .REG_CORE1_CLIC_CLK_EN = 1 });
    shared.modify(&p.HP_SYS_CLKRST.HPCORE1_CTRL0, .{ .REG_CORE1_GLOBAL_RST_EN = 0 });
    ets_set_appcpu_boot_addr(@intCast(@intFromPtr(&microzig.cpu.core1_entry)));
    while (true) {
        const expired = microzig.hal.time.get_time_since_boot().to_us() >= end;
        const cs = microzig.interrupt.enter_critical_section();
        defer cs.leave();
        // Final acknowledgement and fault samples arbitrate the deadline.
        const ack = @atomicLoad(u32, &ready_ack, .acquire) != 0;
        if (ack) if (comptime @hasDecl(root, "s31_startup_probe")) root.s31_startup_probe.before_accept();
        const failed = @atomicLoad(u32, &fault_flag, .acquire) != 0;
        const result = logic.arbitrate(state(), ack, failed, expired);
        if (result == .ready) {
            @atomicStore(u32, &s31_launch_state, @backingInt(result), .release);
            return;
        }
        if (result == .failed) {
            @atomicStore(u32, &s31_launch_state, @backingInt(result), .release);
            return if (failed) error.Failed else error.Timeout;
        }
    }
}
fn fail_timeout() Error {
    @atomicStore(u32, &s31_launch_state, @backingInt(Phase.failed), .release);
    return error.Timeout;
}
pub export fn s31_secondary_main() linksection(".ram_text") noreturn {
    const started = read_cycle();
    microzig.cpu.init_secondary_interrupts();
    ets_set_appcpu_boot_addr(0);
    route_local() catch secondary_fault(.route_failed);
    io_fence();
    if (comptime @hasDecl(root, "s31_startup_probe")) root.s31_startup_probe.before_ready();
    @atomicStore(u32, &ready_ack, 1, .release);
    if (comptime @hasDecl(root, "s31_startup_probe")) root.s31_startup_probe.after_ack();
    // Local mcycle remains available if core 0 stops advancing acceptance.
    while (state() != .ready) {
        if (state() == .failed) park();
        if (read_cycle() -% started >= acceptance_budget) secondary_fault(.startup_timeout);
    }
    if (@atomicLoad(u32, &fault_flag, .acquire) != 0) park();
    microzig.cpu.interrupt.enable_interrupts();
    descriptor.entry(descriptor.argument);
}
pub fn notify_peer(bits: u32) Error!void {
    if (bits == 0 or bits & ~reason_mask != 0) return error.InvalidReason;
    try admit();
    const destination = system.core_id() ^ 1;
    _ = @atomicRmw(u32, &pending[destination], .Or, bits, .release);
    io_fence();
    const source: system.CPU_Interrupt = if (destination == 0) .cpu_interrupt_0 else .cpu_interrupt_1;
    set_doorbell(source, true);
}
fn admit() Error!void {
    const phase = state();
    const failed = @atomicLoad(u32, &fault_flag, .acquire) != 0;
    if (logic.admitted(phase, failed)) return;
    if (phase == .failed or failed) return error.Failed;
    return error.NotReady;
}
/// Clear before taking a single bounded snapshot; an empty late IRQ is harmless.
pub fn receive() u32 {
    const destination = system.core_id();
    const source: system.CPU_Interrupt = if (destination == 0) .cpu_interrupt_0 else .cpu_interrupt_1;
    if (comptime @hasDecl(root, "s31_doorbell_probe")) root.s31_doorbell_probe.before_clear();
    set_doorbell(source, false);
    io_fence();
    if (comptime @hasDecl(root, "s31_doorbell_probe")) root.s31_doorbell_probe.before_exchange();
    const bits = @atomicRmw(u32, &pending[destination], .Xchg, 0, .acquire);
    if (comptime @hasDecl(root, "s31_doorbell_probe")) root.s31_doorbell_probe.after_exchange(bits);
    admit() catch return 0;
    return bits;
}

// Reserved FROM_CPU lines are owned by the explicit mailbox protocol, not
// ordinary HAL peripheral callers. Each endpoint clears only its own line.
fn set_doorbell(source: system.CPU_Interrupt, asserted: bool) void {
    const hp = microzig.chip.peripherals.HP_SYS;
    switch (source) {
        .cpu_interrupt_0 => hp.HP_CPU_INT_FROM_CPU_0.write(.{ .HP_CPU_INT_FROM_CPU_0 = @intFromBool(asserted) }),
        .cpu_interrupt_1 => hp.HP_CPU_INT_FROM_CPU_1.write(.{ .HP_CPU_INT_FROM_CPU_1 = @intFromBool(asserted) }),
        else => unreachable,
    }
}
