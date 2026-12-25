const mz = @import("microzig");
const hal = @import("../hal.zig");
const arithmetic = @import("time_arithmetic.zig");
const timer = mz.chip.peripherals.TIMER1;
const irq = mz.cpu.interrupt;
const event_fields = &.{ "CC0", "OF" };
const events = hal.field_mask(&timer.IF, event_fields);

var half_periods: u32 = 0;
var running: bool = false;
var boundary_events: u32 = 0;

pub fn init() void {
    timer.CFG.write(hal.register_value(&timer.CFG, .{ .PRESC = hal.clocks.selected.timer_prescale.? }));
    const compare = &timer.CC[0];
    compare.CFG.write(hal.register_value(&compare.CFG, .{ .MODE = .OUTPUTCOMPARE }));
    timer.EN.write(hal.register_value(&timer.EN, .{ .EN = 1 }));
    timer.TOP.write(.{ .TOP = @fromBackingInt(0xffff_ffff) });
    compare.OC.write(.{ .OC = @fromBackingInt(arithmetic.half_period) });
    timer.CNT.write(.{ .CNT = .DEFAULT });
    hal.write_alias(&timer.IF, .clear, events);
    timer.IEN.write(hal.register_value(&timer.IEN, .{ .CC0 = 1, .OF = 1 }));
    irq.clear_pending(.TIMER1);
    // Below the radio library, above the UARTs.
    irq.set_priority(.TIMER1, @fromBackingInt(7));
    irq.enable(.TIMER1);
    timer.CMD.write(hal.register_value(&timer.CMD, .{ .START = 1 }));
    @atomicStore(bool, &running, true, .release);
}

pub fn interrupt() callconv(.c) void {
    const pending = timer.IF.raw & events;
    _ = @atomicRmw(u32, &half_periods, .Add, @popCount(pending), .monotonic);
    _ = @atomicRmw(u32, &boundary_events, .Or, pending, .monotonic);
    hal.write_alias(&timer.IF, .clear, pending);
    asm volatile ("dsb" ::: .{ .memory = true });
}

/// Nominal microseconds. With untrimmed FSRCO, each reported microsecond
/// may take 0.943 to 1.163 us of elapsed time (DS Table 4.28).
pub fn get_time_since_boot() u64 {
    if (!@atomicLoad(bool, &running, .acquire)) return 0;
    const epoch = @atomicLoad(u32, &half_periods, .acquire);
    return arithmetic.ticks(epoch, @backingInt(timer.CNT.read().CNT));
}

pub fn sleep_us(us: u32) void {
    if (!@atomicLoad(bool, &running, .acquire)) @panic("TIMER1 time base is stopped");
    if (us == 0) return;
    const start = get_time_since_boot();
    // Even an ordinary delay must fail if TIMER1 stalls. Split the delay
    // so the independent 32-bit DWT deadline stays inside one wrap.
    var left = us;
    var previous = start;
    while (left != 0) {
        const part = arithmetic.delay_part(left, hal.clocks.timer_tolerance.high_ppm);
        const limit = hal.clocks.cpu_deadline(part.stall_limit_us);
        const end = previous + part.ticks;
        for (0..limit.budget) |_| {
            if (get_time_since_boot() >= end) break;
            if (limit.expired()) @panic("TIMER1 time base stalled");
        } else @panic("TIMER1 time base stalled");
        previous = end;
        left -= part.us;
    }
}

pub fn sleep_ms(ms: u32) void {
    for (0..ms / 1000) |_| sleep_us(1_000_000);
    sleep_us(ms % 1000 * 1000);
}

pub const Boundary = enum {
    half_period,
    full_wrap,

    pub fn event(self: Boundary) u32 {
        return switch (self) {
            .half_period => comptime hal.field_mask(&timer.IF, &.{"CC0"}),
            .full_wrap => comptime hal.field_mask(&timer.IF, &.{"OF"}),
        };
    }
};

pub const BoundarySample = struct { epoch: u32, counter: u32, interrupts: u32 };

pub fn boundary_sample_for_selftest() BoundarySample {
    const cs = mz.interrupt.enter_critical_section();
    defer cs.leave();
    return .{
        .epoch = @atomicLoad(u32, &half_periods, .monotonic),
        .counter = @backingInt(timer.CNT.read().CNT),
        .interrupts = @atomicLoad(u32, &boundary_events, .monotonic),
    };
}

/// Preset both halves of the time state under the same interrupt mask. The
/// selected trial is independent of the previous trial's ISR outcome.
pub fn preset_boundary_for_selftest(boundary: Boundary) BoundarySample {
    const cs = mz.interrupt.enter_critical_section();
    defer cs.leave();
    const epoch: u32 = switch (boundary) {
        .half_period => 0,
        .full_wrap => 1,
    };
    const counter: u32 = switch (boundary) {
        .half_period => 0x7fff_ff80,
        .full_wrap => 0xffff_ff80,
    };
    @atomicStore(u32, &half_periods, epoch, .monotonic);
    @atomicStore(u32, &boundary_events, 0, .monotonic);
    hal.write_alias(&timer.IF, .clear, events);
    irq.clear_pending(.TIMER1);
    timer.CNT.write(.{ .CNT = @fromBackingInt(counter) });
    return .{ .epoch = epoch, .counter = counter, .interrupts = 0 };
}
