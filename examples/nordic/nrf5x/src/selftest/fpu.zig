//! FPU self-test for the XIAO nRF52840 Sense: the state startup leaves, the
//! state of interrupted code, sleep with anomaly 87, and the stack guard.
//! See docs/design/nrf52-fpu.md.
//!
//! Without a report, flash xiao_nrf52840_sense_probe: its CRUMB value is
//! B12D0010 plus the number of the last stage that started (see Stage).
const std = @import("std");
const builtin = @import("builtin");
const microzig = @import("microzig");
const harness = @import("harness.zig");
const fpu_context = @import("fpu_context.zig");
const cpu = microzig.cpu;
const nrf = microzig.hal;
const Context = fpu_context.Context;

pub const panic = microzig.panic;
pub const std_options = microzig.std_options(.{});
pub const microzig_options: microzig.Options = .{ .interrupts = .{
    .TIMER1 = .{ .c = low_interrupt },
    .TIMER2 = .{ .c = high_interrupt },
    .TIMER3 = .{ .c = period_interrupt },
    .EGU4_SWI4 = .{ .naked = guard_interrupt },
    .MemManageFault = .{ .naked = guard_fault },
} };

comptime {
    _ = microzig.export_startup();
}

const suite = "fpu";

const Startup = struct { cpacr: u32, fpccr: u32, fpdscr: u32, control: u32 };
var startup: Startup = undefined;

pub fn init() void {
    startup = .{
        .cpacr = cpu.peripherals.scb.CPACR.raw,
        .fpccr = cpu.peripherals.fpu.FPCCR.raw,
        .fpdscr = cpu.peripherals.fpu.FPDSCR,
        .control = asm volatile ("mrs %[value], control"
            : [value] "=r" (-> u32),
        ),
    };
    harness.init();
}

const Stage = enum(u16) { startup, contexts, anomaly_87, sleep, plain_wfi, guard, guard_handler, after_guard };

/// Kept across the watchdog reset that ends a hang.
fn enter_stage(stage: Stage) void {
    microzig.board.mark(0x10 + @backingInt(stage));
}

pub fn main() void {
    enter_stage(.startup);
    check_startup();
    enter_stage(.contexts);
    check_contexts() catch |err| harness.check(suite, "contexts", false, "{s}", .{@errorName(err)});
    check_sleep() catch |err| harness.check(suite, "sleep", false, "{s}", .{@errorName(err)});
    enter_stage(.guard);
    // Continues in after_guard_fault, which ends the self-test.
    check_guard();
    harness.finish(suite);
}

fn check_startup() void {
    const fpccr: @TypeOf(cpu.peripherals.fpu.FPCCR.read()) = @bitCast(startup.fpccr);
    harness.check(suite, "startup_state", (startup.cpacr >> 20) & 0xf == 0xf and
        fpccr.ASPEN == 1 and fpccr.LSPEN == 1 and fpccr.LSPACT == 0 and startup.fpdscr == 0, "cpacr=0x{x} fpccr=0x{x} fpdscr=0x{x}", .{
        startup.cpacr, startup.fpccr, startup.fpdscr,
    });
    // Other optimization modes may use the FPU between enable_fpu and init.
    if (builtin.optimize == .small)
        harness.check(suite, "startup_no_context", startup.control & 4 == 0, "control=0x{x}", .{startup.control});

    const guard = read_guard();
    harness.check(suite, "guard_size", guard.enabled and guard.size >= 128, "enabled={} bytes={d}", .{ guard.enabled, guard.size });
}

// Three contexts with different values in every register. The low-priority
// handler interrupts the foreground, and the high-priority one interrupts both.
const foreground_context: Context = .init(0xa540_0015);
const low_context: Context = .init(0x5280_008a);
const high_context: Context = .init(0xffff_ffff);

/// What the high-priority handler interrupted.
const Interrupted = enum(u32) {
    foreground,
    /// The low-priority handler, before its first FPU instruction.
    low_before_fpu,
    /// The low-priority handler, while it holds its own context.
    low_with_fpu,
};
var interrupted: Interrupted = .foreground;

const Counts = struct {
    low: u32 = 0,
    low_failures: u32 = 0,
    high: std.EnumArray(Interrupted, u32) = .initFill(0),
    high_failures: u32 = 0,
    /// Entries whose FPSCR control bits did not come from FPDSCR.
    inherited_control: u32 = 0,
    /// Entries over the low-priority handler with the lazy save of the
    /// foreground's context still pending. The first FPU instruction does that
    /// save, so a second entry over the same handler run is not one of them.
    deferred: u32 = 0,
    /// Entries of the high-priority handler, over any code.
    entries: u32 = 0,
};
/// About ten times what the foreground's holds need. Both timers stop then, so
/// that handlers that leave the foreground no time fail instead of hanging.
const max_entries = 10_000;
var counts: Counts = .{};

const low_timer: nrf.timer.Timer = .timer1;
const high_timer: nrf.timer.Timer = .timer2;
const period_timer: nrf.timer.Timer = .timer3;

fn low_interrupt() callconv(.c) void {
    low_timer.clear_compare(0);
    @atomicStore(Interrupted, &interrupted, .low_before_fpu, .seq_cst);
    spin(2_000);
    @atomicStore(Interrupted, &interrupted, .low_with_fpu, .seq_cst);
    const ok = fpu_context.hold(&low_context, 2_000);
    @atomicStore(Interrupted, &interrupted, .foreground, .seq_cst);
    counts.low += 1;
    if (!ok) counts.low_failures += 1;
}

fn high_interrupt() callconv(.c) void {
    const deferred = cpu.peripherals.fpu.FPCCR.read().LSPACT == 1;
    high_timer.clear_compare(0);
    const over = @atomicLoad(Interrupted, &interrupted, .seq_cst);
    if (over == .low_before_fpu and deferred) counts.deferred += 1;
    if (fpu_context.read_fpscr() & fpu_context.fpscr_control_mask != 0) counts.inherited_control += 1;
    if (!fpu_context.hold(&high_context, 1)) counts.high_failures += 1;
    counts.high.getPtr(over).* += 1;
    counts.entries += 1;
    if (counts.entries == max_entries) {
        low_timer.stop();
        high_timer.stop();
    }
}

/// Spins without an FPU instruction, for about four cycles per iteration.
fn spin(iterations: u32) void {
    var remaining = iterations;
    asm volatile (
        \\1:
        \\subs %[remaining], %[remaining], #1
        \\bne 1b
        : [remaining] "+r" (remaining),
        :
        : .{ .cpsr = true });
}

fn start_periodic(comptime timer: nrf.timer.Timer, priority: cpu.interrupt.Priority, period_us: u32) !void {
    timer.stop();
    try timer.apply(.{ .prescaler = 4 }); // 1 tick per microsecond
    timer.set_shortcuts(0, .{ .clear = true });
    timer.set_compare(0, period_us);
    timer.clear();
    timer.clear_compare(0);
    timer.set_compare_interrupt(0, true);
    const irq = comptime timer.interrupt();
    cpu.interrupt.clear_pending(irq);
    cpu.interrupt.set_priority(irq, priority);
    cpu.interrupt.enable(irq);
    timer.start();
}

fn stop_periodic(comptime timer: nrf.timer.Timer) void {
    timer.stop();
    timer.set_compare_interrupt(0, false);
    cpu.interrupt.disable(comptime timer.interrupt());
    timer.clear_compare(0);
    timer.set_shortcuts(0, .{});
}

fn check_contexts() !void {
    var foreground_failures: u32 = 0;
    {
        try start_periodic(low_timer, @fromBackingInt(5), 1_000);
        defer stop_periodic(low_timer);
        try start_periodic(high_timer, @fromBackingInt(2), 97);
        defer stop_periodic(high_timer);
        for (0..200) |_| {
            if (!fpu_context.hold(&foreground_context, 5_000)) foreground_failures += 1;
        }
    }
    const over_foreground = counts.high.get(.foreground);
    const over_low_before = counts.high.get(.low_before_fpu);
    const over_low_with = counts.high.get(.low_with_fpu);
    harness.check(suite, "contexts_in_time", counts.entries < max_entries, "entries={d} limit={d}", .{ counts.entries, max_entries });
    harness.check(suite, "foreground_context", foreground_failures == 0 and counts.low > 20 and over_foreground > 20, "failures={d} low={d} high={d}", .{
        foreground_failures, counts.low, over_foreground,
    });
    harness.check(suite, "low_handler_context", counts.low_failures == 0 and over_low_with > 20, "failures={d} high={d}", .{
        counts.low_failures, over_low_with,
    });
    harness.check(suite, "deferred_context", counts.deferred > 20, "deferred={d} high={d}", .{
        counts.deferred, over_low_before,
    });
    harness.check(suite, "high_handler_context", counts.high_failures == 0 and counts.inherited_control == 0, "failures={d} inherited_control={d}", .{
        counts.high_failures, counts.inherited_control,
    });
}

var periods: u32 = 0;
var numerator: f32 = 1;
var quotient: f32 = 0;

/// One third is inexact, so this sets FPSCR.IXC.
fn divide_inexact() void {
    const value: *volatile f32 = &numerator;
    const result: *volatile f32 = &quotient;
    result.* = value.* / 3;
}

fn period_interrupt() callconv(.c) void {
    period_timer.clear_compare(0);
    divide_inexact();
    _ = @atomicRmw(u32, &periods, .Add, 1, .release);
}

const Sleep = struct { wakes: u32, awake_cycles: u32 };
const sleep_periods = 100;

/// Sleeps through 100 periods of 1 ms. CYCCNT stops while the core clock does
/// (Armv7-M ARM DDI0403E.e C1.8.3), so it counts the cycles spent awake.
fn sleep_through(comptime sleep: fn () void) !Sleep {
    @atomicStore(u32, &periods, 0, .release);
    try start_periodic(period_timer, .lowest, 1_000);
    defer stop_periodic(period_timer);
    const start = cpu.dwt_cycle_counter.read();
    var wakes: u32 = 0;
    while (@atomicLoad(u32, &periods, .acquire) < sleep_periods) {
        divide_inexact();
        sleep();
        wakes +|= 1;
    }
    return .{ .wakes = wakes, .awake_cycles = cpu.dwt_cycle_counter.read() -% start };
}

fn check_sleep() !void {
    try cpu.dwt_cycle_counter.enable();

    enter_stage(.anomaly_87);
    divide_inexact();
    cpu.dsb();
    const flags_before = fpu_context.read_fpscr() & fpu_context.fpscr_exception_mask;
    const pending_before = cpu.interrupt.is_pending(.FPU);
    const flags_after, const pending_after = blk: {
        // Pend an interrupt first, so that the call returns at once and no
        // handler runs before the state is read.
        const cs = microzig.interrupt.enter_critical_section();
        defer cs.leave();
        cpu.interrupt.enable(.EGU4_SWI4);
        cpu.interrupt.set_pending(.EGU4_SWI4);
        nrf.power.wait_for_interrupt();
        break :blk .{
            fpu_context.read_fpscr() & fpu_context.fpscr_exception_mask,
            cpu.interrupt.is_pending(.FPU),
        };
    };
    harness.check(suite, "anomaly_87_clear", flags_before != 0 and pending_before and flags_after == 0 and !pending_after, "flags=0x{x}->0x{x} pending={}->{}", .{
        flags_before, flags_after, pending_before, pending_after,
    });

    enter_stage(.sleep);
    const cleared = try sleep_through(nrf.power.wait_for_interrupt);
    // The timebase interrupt can add a wake or two.
    harness.check(suite, "sleep_wakes", cleared.wakes <= sleep_periods + 3, "periods={d} wakes={d} awake_cycles={d}", .{
        sleep_periods, cleared.wakes, cleared.awake_cycles,
    });
    enter_stage(.plain_wfi);
    const plain = try sleep_through(cpu.wfi);
    harness.append("SELFTEST fpu plain_wfi: INFO periods={d} wakes={d} awake_cycles={d}\r\n", .{
        sleep_periods, plain.wakes, plain.awake_cycles,
    });
}

// The guard moves into this buffer, so that an exception entry that steps over
// it writes to memory the test can compare.
const guard_low = 256;
const guard_pattern = 0xa5;
var guard_area: [1024]u8 align(256) = @splat(guard_pattern);
var guard_base: usize = 0;
var fault_stack: [1024]u8 align(8) = undefined;
var fault_status: u32 = 0;

const Guard = struct { enabled: bool, base: usize, size: usize };

fn read_guard() Guard {
    const mpu = cpu.peripherals.mpu;
    mpu.RNR.modify(.{ .REGION = mpu.TYPE.read().DREGION - 1 });
    const attributes = mpu.RASR.read();
    return .{
        .enabled = attributes.ENABLE == 1 and mpu.CTRL.read().ENABLE == 1,
        .base = @as(usize, mpu.RBAR.read().ADDR) << 5,
        .size = @as(usize, 1) << (attributes.SIZE + 1),
    };
}

fn below_guard_intact() bool {
    const area: *const volatile [guard_area.len]u8 = &guard_area;
    for (area[0 .. guard_base - @intFromPtr(&guard_area)]) |*byte| {
        if (byte.* != guard_pattern) return false;
    }
    return true;
}

/// Takes an interrupt with the stack pointer at the top of the guard and an
/// active FPU context, the lowest a frame can start without touching the guard.
fn check_guard() void {
    const start = @intFromPtr(&guard_area);
    if (!cpu.protect_main_stack(start + guard_low, start + guard_area.len)) {
        harness.check(suite, "guard_fault", false, "the guard did not move", .{});
        return;
    }
    const guard = read_guard();
    guard_base = guard.base;
    cpu.interrupt.set_priority(.EGU4_SWI4, .lowest);
    cpu.interrupt.clear_pending(.EGU4_SWI4);
    cpu.interrupt.enable(.EGU4_SWI4);
    const irq = @backingInt(cpu.Interrupt.EGU4_SWI4);
    asm volatile (
        \\vmov.f32 s0, s0
        \\mov r4, sp
        \\msr msp, %[top]
        \\str %[mask], [%[set_pending]]
        \\dsb
        \\isb
        \\msr msp, r4
        :
        : [top] "r" (guard.base + guard.size),
          [mask] "r" (@as(u32, 1) << (irq % 32)),
          [set_pending] "r" (&cpu.peripherals.nvic.ISPR[irq / 32]),
        : .{ .r4 = true, .memory = true });
    harness.check(suite, "guard_fault", false, "no fault, below_guard_intact={}", .{below_guard_intact()});
}

fn guard_interrupt() callconv(.naked) void {
    asm volatile ("bx lr");
}

/// The entry fault leaves the stack pointer inside the guard and a lazy save
/// aimed at it, so change both before any code that uses the stack or the FPU.
fn guard_fault() callconv(.naked) void {
    asm volatile (
        \\msr msp, %[stack]
        \\ldr r1, [%[fpccr]]
        \\bic r1, r1, #1
        \\str r1, [%[fpccr]]
        \\bx %[handler]
        :
        : [stack] "r" (@intFromPtr(&fault_stack) + fault_stack.len),
          [fpccr] "r" (&cpu.peripherals.fpu.FPCCR),
          [handler] "r" (&handle_guard_fault),
        : .{ .r1 = true, .memory = true });
}

fn handle_guard_fault() callconv(.c) noreturn {
    enter_stage(.guard_handler);
    const cfsr = &cpu.peripherals.scb.CFSR;
    fault_status = cfsr.raw;
    cfsr.write_raw(fault_status); // Write one to clear.
    cpu.interrupt.disable(.EGU4_SWI4);
    cpu.interrupt.clear_pending(.EGU4_SWI4);

    // The interrupted frame was never written. Return to a new one instead.
    const frame: *cpu.debug.ContextStateFrame = @ptrFromInt(@intFromPtr(microzig.utilities.end_of_stack) - @sizeOf(cpu.debug.ContextStateFrame));
    frame.* = std.mem.zeroes(cpu.debug.ContextStateFrame);
    frame.lr = 0xffff_ffff;
    frame.return_address = @intFromPtr(&after_guard_fault) & ~@as(u32, 1);
    frame.xpsr = 1 << 24; // Thumb state
    asm volatile (
        \\msr msp, %[frame]
        \\bx %[exc_return]
        :
        : [frame] "r" (frame),
          // Thread mode, main stack, basic frame.
          [exc_return] "r" (@as(u32, 0xffff_fff9)),
        : .{ .memory = true });
    unreachable;
}

fn after_guard_fault() callconv(.c) noreturn {
    enter_stage(.after_guard);
    const mstkerr = fault_status & 0x10 != 0;
    const intact = below_guard_intact();
    harness.check(suite, "guard_fault", mstkerr and intact, "cfsr=0x{x} below_guard_intact={}", .{ fault_status, intact });
    harness.finish(suite);
}
