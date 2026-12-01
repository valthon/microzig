//! Measure comparator disable and raw-latch propagation around a target edge
//! with one owner, before using the same drain interval in sleep.
const std = @import("std");
const microzig = @import("microzig");
const hal = microzig.hal;
const lp = hal.lp_timer;
const p = microzig.chip.peripherals;
const t = p.LP_TIMER;

pub const panic = microzig.panic;
pub const std_options = microzig.std_options(.{
    .logFn = hal.usb_serial_jtag.logger.log,
    .log_level = .info,
});

comptime {
    _ = microzig.export_startup();
}

const Error = lp.Error || error{ ClockStopped, AlarmMissing, LateMatch, NotDisabled };

fn wait_until(target: u48) Error!void {
    for (0..32_768) |_| {
        if (lp.snapshot() -% target < lp.half_range) return;
    }
    return error.ClockStopped;
}

fn pending() bool {
    return t.INT_RAW.read().SOC_WAKEUP_INT_RAW != 0;
}

fn check_controls() Error!void {
    const target = lp.snapshot() +% 12;
    lp.program(target);
    try wait_until(target +% lp.drain_ticks);
    if (!pending()) return error.AlarmMissing;

    lp.park();
    try wait_until(lp.snapshot() +% 8);
    t.INT_CLR.write(.{ .SOC_WAKEUP_INT_CLR = 1 });
    try wait_until(lp.snapshot() +% 8);
    const future = lp.snapshot() +% 12;
    lp.program(future);
    try wait_until(future -% 8);
    lp.park();
    try wait_until(future +% lp.drain_ticks);
    if (pending()) return error.NotDisabled;
}

fn sweep() Error!struct { matches: u32, max_age: u48 } {
    const cs = microzig.interrupt.enter_critical_section();
    defer cs.leave();
    try check_controls();

    var matches: u32 = 0;
    var max_age: u48 = 0;
    // Approach the edge from both sides and slide the disable within a tick.
    for (0..96) |offset| {
        for (0..5) |tick_offset| {
            const target = lp.snapshot() +% 12;
            lp.program(target);
            try wait_until(target -% 2 +% @as(u48, tick_offset));
            for (0..offset * 3) |_| asm volatile ("nop");
            lp.park();

            const start = lp.snapshot();
            var observed = false;
            var drained = false;
            for (0..32_768) |_| {
                const age = lp.snapshot() -% start;
                if (!observed and pending()) {
                    if (drained) return error.LateMatch;
                    matches += 1;
                    max_age = @max(max_age, age);
                    observed = true;
                }
                if (age >= lp.drain_ticks and !drained) {
                    t.INT_CLR.write(.{ .SOC_WAKEUP_INT_CLR = 1 });
                    drained = true;
                }
                if (age >= 12) break;
            } else return error.ClockStopped;
            if (pending()) return error.LateMatch;
        }
    }
    if (matches == 0) return error.AlarmMissing;
    return .{ .matches = matches, .max_age = max_age };
}

fn check_token() !void {
    const cs = microzig.interrupt.enter_critical_section();
    defer cs.leave();
    var token: lp.Token = .{};
    var other: lp.Token = .{};
    try lp.arm_after(&token, 512);
    if (try lp.pending(&token)) return error.EarlyAlarm;
    if (lp.arm_after(&other, 512) != error.Busy) return error.OtherArm;
    if (lp.pending(&other) != error.NotOwner) return error.OtherPending;
    if (lp.arm_after(&token, 512) != error.AlreadyArmed) return error.CurrentArm;

    for (0..120) |_| {
        if (try lp.pending(&token)) break;
        hal.rom.delay_us(100);
    } else return error.AlarmMissing;
    if (lp.arm_after(&token, 512) != error.AlarmPending) return error.RearmPending;
    try lp.acknowledge(&token);
    if (try lp.pending(&token)) return error.LateMatch;
    if (lp.acknowledge(&token) != error.NoPending) return error.IdleAck;
    try lp.arm_after(&token, 512);
    try lp.disable(&token);
    if (lp.pending(&token) != error.NotOwner) return error.ReleasedOwner;
}

fn let_expire(target: u48) void {
    // Inspect the driver result and pending bit in the caller.
    wait_until(target +% lp.drain_ticks) catch @panic("LP counter stalled during bench checkpoint");
}

fn park_before_expiry(target: u48) void {
    lp.park();
    let_expire(target);
}

fn check_expiry() !void {
    var token: lp.Token = .{};
    var other: lp.Token = .{};

    if (lp.bench.arm_with_checkpoint(&token, 128, &park_before_expiry) != error.TimerExpired)
        return error.FreshEmptyDrain;
    if (lp.pending(&token) != error.NotOwner) return error.FreshEmptyOwner;

    try lp.bench.arm_with_checkpoint(&token, 128, &let_expire);
    if (!try lp.pending(&token)) return error.FreshLateMatch;
    try lp.acknowledge(&token);
    if (lp.bench.arm_with_checkpoint(&token, 128, &park_before_expiry) != error.TimerExpired)
        return error.IdleEmptyDrain;
    if (lp.arm_after(&other, 512) != error.Busy) return error.IdleEmptyOwner;
    if (try lp.pending(&token)) return error.LateMatch;

    try lp.bench.arm_with_checkpoint(&token, 128, &let_expire);
    if (!try lp.pending(&token)) return error.IdleLateMatch;
    try lp.acknowledge(&token);
    try lp.disable(&token);
}

fn run() !void {
    std.log.info("SELFTEST sleep_h2_timer clocks=0x{x} irq_map={d}", .{
        p.LP_CLKRST.LP_CLK_CONF.raw,
        p.INTERRUPT_CORE0.LP_RTC_TIMER_INTR_MAP.read().LP_RTC_TIMER_INTR_MAP,
    });
    const periods = hal.clocks.calibrate_lp() catch |err| blk: {
        std.log.err("SELFTEST sleep_h2_timer calibration={s}", .{@errorName(err)});
        break :blk null;
    };
    if (periods) |value| std.log.info("SELFTEST sleep_h2_timer slow_q19={d} fast_q19={d}", .{
        value.slow, value.fast,
    });
    for ([_]u32{ 8_000_000, 16_000_000, 64_000_000, 96_000_000 }) |hz| {
        (try hal.clocks.Config.init(hz)).apply();
        const result = try sweep();
        std.log.info("SELFTEST sleep_h2_timer hz={d} trials=480 matches={d} last_match_tick={d} drain={d}", .{
            hz, result.matches, result.max_age, lp.drain_ticks,
        });
    }
    try check_expiry();
    std.log.info("SELFTEST sleep_h2_timer expiry rollback passed for fresh and idle tokens", .{});
    try check_token();
    if (periods == null) return error.CalibrationFailed;
}

pub fn main() void {
    hal.rom.delay_us(1_500_000);
    const passed = blk: {
        run() catch |err| {
            std.log.err("SELFTEST sleep_h2_timer {s}", .{@errorName(err)});
            break :blk false;
        };
        break :blk true;
    };
    while (true) {
        std.log.info("SELFTEST sleep_h2_timer DONE pass={d} fail={d}", .{
            @intFromBool(passed), @intFromBool(!passed),
        });
        hal.rom.delay_us(3_000_000);
    }
}
