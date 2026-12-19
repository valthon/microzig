const std = @import("std");
const microzig = @import("microzig");
const time = microzig.drivers.time;
const pfic = microzig.chip.peripherals.PFIC;

// Deadline reserves maxInt(u64) for a disabled timeout.
const latest_us = std.math.maxInt(u64) - 1;

var hz: u32 = 0;

/// Start the HCLK counter at Ready. Startup already froze the inherited counter.
pub fn start_counter(hclk: u32) void {
    pfic.STK_CNTL.write_raw(0);
    pfic.STK_CNTH.write_raw(0);
    hz = hclk;
    pfic.STK_CTLR.write(.{ .STE = 1, .STCLK = 1, .STIE = 0, .STRE = 0, .MODE = 0 });
}

pub fn frequency() u32 {
    return if (hz != 0) hz else @panic("CH32V time is unavailable");
}

/// RM §9.5.5.1. Check the free-running HCLK mode.
pub fn is_running() bool {
    const control = pfic.STK_CTLR.read();
    return control.STE != 0 and control.STIE == 0 and control.STCLK != 0 and control.STRE == 0 and control.MODE == 0;
}

/// A relative deadline in HCLK ticks for waits too short to scale every
/// sample to microseconds. Keep HCLK and SysTick stable throughout the wait.
pub const TickDeadline = struct {
    start: u64,
    budget: u64,

    pub fn from_us(start: u64, duration: time.Duration, hclk: u32) TickDeadline {
        const us = duration.to_us();
        return .{ .start = start, .budget = us_to_tick_limit(us, hclk) orelse std.math.maxInt(u64) };
    }

    pub fn limit_from(self: TickDeadline, start: u64, budget: u64) TickDeadline {
        return .{ .start = start, .budget = @min(budget, self.budget -| (start -% self.start)) };
    }

    pub fn check(self: TickDeadline, current: u64) error{Timeout}!void {
        if (current -% self.start >= self.budget) return error.Timeout;
    }
};

pub const BootDeadline = struct {
    const boot = @import("time.zig");

    limit: ?u64,

    pub fn init(deadline: time.Deadline) BootDeadline {
        return .{ .limit = boot.boot_tick_limit(deadline) };
    }

    pub fn check(self: BootDeadline) error{Timeout}!void {
        const limit = self.limit orelse return;
        if (boot.get_ticks() >= limit) return error.Timeout;
    }
};

/// Snapshot the 64-bit HCLK counter without scaling it.
pub inline fn read_ticks() u64 {
    // RM §9.5.5.3–4: the two words form one 64-bit counter.
    // Retry a torn snapshot if the low word rolled over during the read.
    while (true) {
        const high = pfic.STK_CNTH.raw;
        const low = pfic.STK_CNTL.raw;
        if (high == pfic.STK_CNTH.raw)
            return (@as(u64, high) << 32) | low;
    }
}

fn us_to_tick_limit(us: u64, hclk: u32) ?u64 {
    const us_per_second = 1_000_000;
    const whole = std.math.mul(u64, us / us_per_second, hclk) catch return null;
    const fraction = (us % us_per_second * hclk + us_per_second - 1) / us_per_second;
    return std.math.add(u64, whole, fraction) catch null;
}

test "SysTick expiry converts to the first expired tick" {
    try std.testing.expectEqual(@as(?u64, 0), us_to_tick_limit(0, 1_500_000));
    try std.testing.expectEqual(@as(?u64, 2), us_to_tick_limit(1, 1_500_000));
    try std.testing.expectEqual(@as(?u64, 3), us_to_tick_limit(2, 1_500_000));
    try std.testing.expectEqual(@as(?u64, 48_000_048), us_to_tick_limit(1_000_001, 48_000_000));
    try std.testing.expectEqual(null, us_to_tick_limit(latest_us, 48_000_000));
}

pub inline fn ticks_to_us(ticks: u64, hclk: u32) u64 {
    const us_per_second = 1_000_000;
    const whole = (ticks / hclk) *| us_per_second;
    const fraction = (ticks % hclk) * us_per_second / hclk;
    return @min(whole +| fraction, latest_us);
}

test "SysTick tick conversion keeps fractional MHz precision and handles large counts" {
    try std.testing.expectEqual(1, ticks_to_us(2, 1_500_000));
    try std.testing.expectEqual(2, ticks_to_us(3, 1_250_000));
    try std.testing.expectEqual(89_478_485, ticks_to_us(@as(u64, 1) << 32, 48_000_000));
    try std.testing.expectEqual(std.math.maxInt(u64) / 48, ticks_to_us(std.math.maxInt(u64), 48_000_000));
    try std.testing.expectEqual(latest_us, ticks_to_us(std.math.maxInt(u64), 500_000));
}

test "tick deadlines cap short hardware waits and cross counter wrap" {
    const start = std.math.maxInt(u64) - 23;
    const caller = TickDeadline.from_us(start, .from_us(2), 48_000_000);
    try std.testing.expectEqual(96, caller.budget);
    const limited = caller.limit_from(24, 60);
    try std.testing.expectEqual(48, limited.budget);
    try limited.check(71);
    try std.testing.expectError(error.Timeout, limited.check(72));

    const short = TickDeadline.from_us(120_000_000, .from_ms(10), 48_000_000).limit_from(120_000_050, 201);
    try short.check(120_000_250);
    try std.testing.expectError(error.Timeout, short.check(120_000_251));
    try std.testing.expectError(error.Timeout, TickDeadline.from_us(7, .from_us(0), 48_000_000).check(7));
}

test "tick wait rejects readiness first observed after the hardware deadline" {
    const Fake = struct {
        var tick: u64 = 100;
        fn now_ticks() u64 {
            return tick;
        }
        fn ready(_: void) error{}!bool {
            tick = 106;
            return true;
        }
    };
    try std.testing.expectError(error.Timeout, @import("time.zig").wait_until_ready(
        {},
        Fake.ready,
        TickDeadline{ .start = 100, .budget = 6 },
        Fake.now_ticks,
        null,
    ));
    try std.testing.expectEqual(480, TickDeadline.from_us(0, .from_us(10), 48_000_000).budget);
}

test "a fresh release sample detects expiry after an earlier scaled sample" {
    const hclk = 48_000_000;
    const expiry = 2_500_001;
    const before = 120_000_047;
    const at_release = before + 1;
    // A scaled timestamp sampled before the release still admits the action.
    try time.Deadline.init_absolute(.from_us(expiry)).check(.from_us(ticks_to_us(before, hclk)));
    const raw = TickDeadline.from_us(0, .from_us(expiry), hclk);
    try raw.check(before);
    try std.testing.expectError(error.Timeout, raw.check(at_release));
}

test "SysTick deadline requires an enabled free-running HCLK counter" {
    const old = pfic.STK_CTLR.raw;
    defer pfic.STK_CTLR.write_raw(old);
    pfic.STK_CTLR.write_raw(0);
    try std.testing.expect(!is_running());
    pfic.STK_CTLR.modify(.{ .STE = 1 });
    try std.testing.expect(!is_running());
    pfic.STK_CTLR.modify(.{ .STCLK = 1 });
    try std.testing.expect(is_running());
    pfic.STK_CTLR.modify(.{ .STRE = 1 });
    try std.testing.expect(!is_running());
    pfic.STK_CTLR.modify(.{ .STRE = 0, .MODE = 1 });
    try std.testing.expect(!is_running());
}
