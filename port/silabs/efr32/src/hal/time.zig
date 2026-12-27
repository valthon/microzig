const Bus = @import("power_bus.zig").Bus;
const mz = @import("microzig");
const hal = @import("../hal.zig");
const arithmetic = @import("time_arithmetic.zig");
const timer = mz.chip.peripherals.TIMER1;
const event_fields = &.{ "CC0", "OF" };
const events = hal.field_mask(&timer.IF, event_fields);

var half_periods: u32 = 0;
var running: bool = false;
var boundary_events: u32 = 0;

pub fn init() void {
    Bus.write(&timer.CFG, hal.register_value(&timer.CFG, .{ .PRESC = hal.clocks.selected.timer_prescale.? }));
    const compare = &timer.CC[0];
    Bus.write(&compare.CFG, hal.register_value(&compare.CFG, .{ .MODE = .OUTPUTCOMPARE }));
    if (hal.options.low_power != null) configure_alarm();
    Bus.write(&timer.EN, hal.register_value(&timer.EN, .{ .EN = 1 }));
    Bus.write(&timer.TOP, .{ .TOP = @fromBackingInt(0xffff_ffff) });
    Bus.write(&compare.OC, .{ .OC = @fromBackingInt(arithmetic.half_period) });
    Bus.write(&timer.CNT, .{ .CNT = .DEFAULT });
    Bus.alias(&timer.IF, .clear, events);
    Bus.write(&timer.IEN, hal.register_value(&timer.IEN, .{ .CC0 = 1, .OF = 1 }));
    Bus.clear_pending(.TIMER1);
    // Below the radio library, above the UARTs.
    Bus.write(&mz.cpu.peripherals.nvic.IPR[@backingInt(mz.cpu.Interrupt.TIMER1)], @as(u8, 7) << (8 - mz.chip.properties.interrupt_priority_bits.?));
    Bus.enable(.TIMER1);
    Bus.write(&timer.CMD, hal.register_value(&timer.CMD, .{ .START = 1 }));
    @atomicStore(bool, &running, true, .release);
}

pub fn interrupt() callconv(.c) void {
    const pending = Bus.read_raw(&timer.IF) & events;
    _ = @atomicRmw(u32, &half_periods, .Add, @popCount(pending), .monotonic);
    _ = @atomicRmw(u32, &boundary_events, .Or, pending, .monotonic);
    Bus.alias(&timer.IF, .clear, pending);
    Bus.dsb();
}

/// Nominal microseconds. With untrimmed FSRCO, each reported microsecond
/// may take 0.943 to 1.163 us of elapsed time (DS Table 4.28).
pub fn get_time_since_boot() u64 {
    if (!@atomicLoad(bool, &running, .acquire)) return 0;
    const epoch = @atomicLoad(u32, &half_periods, .acquire);
    return arithmetic.ticks(epoch, @backingInt(Bus.read(&timer.CNT).CNT));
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
    const cs = Bus.mask();
    defer cs.leave();
    return .{
        .epoch = @atomicLoad(u32, &half_periods, .monotonic),
        .counter = @backingInt(Bus.read(&timer.CNT).CNT),
        .interrupts = @atomicLoad(u32, &boundary_events, .monotonic),
    };
}

/// Preset both halves of the time state under the same interrupt mask. The
/// selected trial is independent of the previous trial's ISR outcome.
pub fn preset_boundary_for_selftest(boundary: Boundary) BoundarySample {
    const cs = Bus.mask();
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
    Bus.alias(&timer.IF, .clear, events);
    Bus.clear_pending(.TIMER1);
    Bus.write(&timer.CNT, .{ .CNT = @fromBackingInt(counter) });
    return .{ .epoch = epoch, .counter = counter, .interrupts = 0 };
}

const alarm_flag = hal.field_mask(&timer.IF, &.{"CC1"});

fn configure_alarm() void {
    const alarm = &timer.CC[1];
    Bus.write(&alarm.CFG, hal.register_value(&alarm.CFG, .{ .MODE = .OUTPUTCOMPARE }));
}

var alarm_configured = false;

/// EM1-only images initialize channel 1 on demand. RM §19.3.1 requires
/// TIMER1 disabled when changing CFG. Account for the short pause in CPU
/// cycles while the selected clocks remain unchanged.
pub fn ensure_alarm() void {
    if (hal.options.low_power != null or alarm_configured or Bus.read_raw(&timer.IEN) & alarm_flag != 0) return;
    const cs = Bus.mask();
    defer cs.leave();
    const before = hal.clocks.cycles();
    const stamp = stop();
    Bus.write_raw(&timer.EN, 0);
    const limit = hal.clocks.cpu_deadline(1000);
    if (!hal.clocks.wait_bits(&timer.EN, &.{"DISABLING"}, false, limit))
        @panic("TIMER1 alarm setup timed out");
    configure_alarm();
    Bus.write(&timer.EN, hal.register_value(&timer.EN, .{ .EN = 1 }));
    Bus.write(&timer.TOP, .{ .TOP = @fromBackingInt(0xffff_ffff) });
    Bus.write(&timer.CC[0].OC, .{ .OC = @fromBackingInt(arithmetic.half_period) });
    const elapsed_cycles = hal.clocks.cycles() -% before;
    const elapsed_us = @as(u64, elapsed_cycles) * 1_000_000 / hal.clocks.rates.cpu;
    prepare_restore(stamp + elapsed_us);
    restore();
    alarm_configured = true;
}

/// TIMER1 stays enabled while the power driver borrows channel 1.
const AlarmRegisters = struct {
    pub fn set_compare(_: AlarmRegisters, value: u32) void {
        Bus.write(&timer.CC[1].OC, .{ .OC = @fromBackingInt(value) });
    }

    pub fn clear_alarm(_: AlarmRegisters) void {
        Bus.alias(&timer.IF, .clear, alarm_flag);
    }

    pub fn enable_alarm(_: AlarmRegisters) void {
        Bus.alias_bits(&timer.IEN, .set, &.{"CC1"});
    }

    pub fn disable_alarm(_: AlarmRegisters) void {
        Bus.alias_bits(&timer.IEN, .clear, &.{"CC1"});
    }

    pub fn dsb(_: AlarmRegisters) void {
        Bus.dsb();
    }

    pub fn other_pending(_: AlarmRegisters) bool {
        return application_interrupt_pending();
    }

    pub fn clear_pending(_: AlarmRegisters) void {
        Bus.clear_pending(.TIMER1);
    }
};

const power_sequence = @import("power_sequence.zig");

pub fn arm_alarm(until: u64) bool {
    if (hal.options.low_power == null and Bus.read_raw(&timer.IEN) & alarm_flag != 0) return false;
    power_sequence.arm_timer_alarm(AlarmRegisters{}, @truncate(until));
    return true;
}

pub fn disarm_alarm() void {
    power_sequence.disarm_timer_alarm(AlarmRegisters{});
}

/// Channel 0 and overflow share the same NVIC line as channel 1.
pub fn application_interrupt_pending() bool {
    return Bus.read_raw(&timer.IF) & Bus.read_raw(&timer.IEN) & (if (hal.options.low_power != null) events else events | alarm_flag) != 0;
}

pub fn alarm_pending() bool {
    return Bus.read_raw(&timer.IF) & alarm_flag != 0;
}

/// Called masked, immediately after the slow clock has advanced.
pub fn stop() u64 {
    Bus.write(&timer.CMD, hal.register_value(&timer.CMD, .{ .STOP = 1 }));
    const stamp = get_time_since_boot();
    @atomicStore(bool, &running, false, .release);
    return stamp;
}

/// Program the stopped counter before the slow-clock edge that starts it.
pub fn prepare_restore(stamp: u64) void {
    const state = arithmetic.split_restart(stamp);
    Bus.write(&timer.CNT, .{ .CNT = @fromBackingInt(state.counter) });
    @atomicStore(u32, &half_periods, state.half_periods, .monotonic);
    Bus.alias(&timer.IF, .clear, events);
}

pub fn restore() void {
    Bus.write(&timer.CMD, hal.register_value(&timer.CMD, .{ .START = 1 }));
    @atomicStore(bool, &running, true, .release);
}

pub fn reset_model_state() void {
    comptime @import("std").debug.assert(@hasDecl(mz, "power_bus"));
    half_periods = 0;
    running = false;
    boundary_events = 0;
    alarm_configured = false;
}
