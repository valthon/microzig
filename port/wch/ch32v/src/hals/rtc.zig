const std = @import("std");
const microzig = @import("microzig");
const peripherals = microzig.chip.peripherals;
const RCC = peripherals.RCC;
const RTC = peripherals.RTC;
const Claim = @import("claim.zig").Claim;
const flag_clear = @import("flag_clear.zig");
const lsi = @import("lsi.zig");
const part = @import("variant");
const power = @import("power.zig");
const clock = @import("time.zig");
const wait_until_ready = @import("time.zig").wait_until_ready;
const time = microzig.drivers.time;

pub const Source = union(enum) {
    lse,
    lsi,
    hse: struct { divider: ?enum { div128, div512 } = null },
};
pub const Config = struct {
    source: Source,
    prescaler: ?u20 = null,
    hse_frequency: ?u32 = null,
};
pub const Error = error{ Timeout, SourceLocked, ClockUnconfigured, OutOfRange, LotDependent, Busy };
pub const Flags = packed struct(u3) { second: bool, alarm: bool, overflow: bool };

const alarm_flag = 1 << 1;
const sync_flag: u32 = 1 << 3;
const flag_mask = 0xf;
const event_mask = flag_mask & ~sync_flag;
const config_bit = 1 << 4;
const lse_hz = 32_768;
var claim: Claim = .{};
// While a replacement is committing, ALRF does not identify which
// compare fired. Access under the same critical section as RTC_CTLRL.
const AlarmState = enum { armed, replacing, settling };
var alarm_state: AlarmState = .armed;
var config_pending = false;

const Timing = struct {
    prescaler: u20,
    sync_us: u32,
};

fn derive_timing(source_hz: u32, divider: u32, slow_hz: u32, slow_divider: u32, margin: u32, prescaler: ?u20) error{OutOfRange}!Timing {
    const divisor = source_hz / divider;
    if (divisor == 0 or slow_hz == 0) return error.OutOfRange;
    const value = prescaler orelse std.math.cast(u20, divisor - 1) orelse return error.OutOfRange;
    return .{
        .prescaler = value,
        .sync_us = @intCast((3 * 1_000_000 * @as(u64, slow_divider) * margin + slow_hz - 1) / slow_hz),
    };
}

fn timing_for(comptime cfg: Config) Error!Timing {
    return switch (cfg.source) {
        .lsi => derive_timing(lsi.typical_hz, 1, lsi.minimum_hz, 1, 1, cfg.prescaler),
        .lse => derive_timing(lse_hz, 1, lse_hz, 1, 4, cfg.prescaler),
        .hse => |hse| blk: {
            const hz = comptime (cfg.hse_frequency orelse (microzig.hal.clocks.preset_hse_frequency() orelse
                @compileError("RTC on HSE requires hse_frequency at compile time")));
            if (hz < 3_000_000 or hz > 25_000_000) return error.OutOfRange;
            const divider: u32 = switch (part.chip) {
                .v203_d6, .v203_d8 => switch (hse.divider orelse return error.LotDependent) {
                    .div128 => 128,
                    .div512 => 512,
                },
                .v208 => 512,
                .v30x, .v30x_d8c, .v307 => 128,
                else => unreachable,
            };
            break :blk derive_timing(hz, divider, hz, 512, 4, cfg.prescaler);
        },
    };
}

fn source_code(source: Source) u2 {
    return switch (source) {
        .lse => 1,
        .lsi => 2,
        .hse => 3,
    };
}

fn enable_source(comptime source: Source, deadline: time.Deadline) error{Timeout}!void {
    const cs = microzig.interrupt.enter_critical_section();
    defer cs.leave();

    switch (source) {
        .lsi => {
            try deadline.check(clock.get_time_since_boot());
            RCC.RSTSCKR.write(.{ .RMVF = 0, .LSION = 1 });
        },
        .lse => {
            try deadline.check(clock.get_time_since_boot());
            RCC.BDCTLR.modify(.{ .LSEON = 1 });
        },
        .hse => {
            try deadline.check(clock.get_time_since_boot());
            RCC.CTLR.modify(.{ .HSEON = 1 });
        },
    }
}

fn source_ready(source: Source) error{}!bool {
    return switch (source) {
        .lsi => RCC.RSTSCKR.read().LSIRDY != 0,
        .lse => RCC.BDCTLR.read().LSERDY != 0,
        .hse => RCC.CTLR.read().HSERDY != 0,
    };
}

fn sync_ready(_: void) error{}!bool {
    return RTC.CTLRL.read().RSF != 0;
}

fn write_ready(_: void) error{}!bool {
    return RTC.CTLRL.read().RTOFF != 0;
}

fn write_control(cnf: bool, clear: u32) void {
    RTC.CTLRL.write_raw(flag_clear.rw0(flag_mask, clear) | (if (cnf) @as(u32, config_bit) else 0));
}

/// Keep the handle in foreground code. ISR use is limited to take_flags.
pub const Rtc = struct {
    sync_us: u32,

    pub fn init(comptime cfg: Config, timeout: time.Duration) Error!Rtc {
        try require_clock();
        try claim.acquire();
        errdefer claim.release();

        const timing = try timing_for(cfg);
        const deadline = clock.deadline_after_admitted(timeout);
        try power.open_backup_domain(deadline);

        const bd = RCC.BDCTLR.read();
        try deadline.check(clock.get_time_since_boot());
        const selection = source_code(cfg.source);
        // RTCSEL is fixed once RTCEN is set (RM §3.4.9) and clears only on a
        // backup-domain reset (RM §3.3.5.3). The RM does not say whether a set
        // RTCSEL with RTCEN clear, left by an interrupted init, accepts another
        // source, so any set RTCSEL counts as locked.
        if (bd.RTCSEL != 0 and bd.RTCSEL != selection) return error.SourceLocked;

        try enable_source(cfg.source, deadline);
        try wait_until_ready(cfg.source, source_ready, deadline, clock.get_time_since_boot, null);
        if (bd.RTCEN == 0) {
            const cs = microzig.interrupt.enter_critical_section();
            defer cs.leave();

            try deadline.check(clock.get_time_since_boot());
            RCC.BDCTLR.modify(.{ .RTCSEL = selection });
            try deadline.check(clock.get_time_since_boot());
            RCC.BDCTLR.modify(.{ .RTCEN = 1 });
        }

        const rtc: Rtc = .{ .sync_us = timing.sync_us };
        _ = try rtc.resync_before(deadline);
        // PSCR is write-only and RTCEN survives system reset, so nothing shows
        // which prescaler a running RTC uses. Commit the requested one on every
        // init: the divider reloads it at its next overflow and the counter
        // keeps counting (RM §6.2.1, §6.3.6).
        try rtc.configure(.prescaler, timing.prescaler, deadline);
        try deadline.check(clock.get_time_since_boot());
        return rtc;
    }

    /// Required after stop-mode wake or re-enabling APB1, before counter or set_*.
    /// Returns whether the software observed RSF low before it rose again.
    /// Hardware can synchronize before software takes the first sample.
    pub fn resync(self: Rtc) Error!bool {
        try require_clock();
        return self.resync_before(clock.deadline_after_admitted(.from_us(self.sync_us)));
    }

    fn resync_before(_: Rtc, deadline: time.Deadline) Error!bool {
        try recover_config(deadline);
        const saw_clear = sync: {
            const cs = microzig.interrupt.enter_critical_section();
            defer cs.leave();

            try deadline.check(clock.get_time_since_boot());
            write_control(false, sync_flag);
            break :sync RTC.CTLRL.read().RSF == 0;
        };
        try wait_until_ready({}, sync_ready, deadline, clock.get_time_since_boot, null);
        return saw_clear;
    }

    pub fn counter(self: Rtc) Error!u32 {
        try require_clock();
        const deadline = clock.deadline_after_admitted(.from_us(self.sync_us));
        try recover_config(deadline);
        try wait_until_ready({}, sync_ready, deadline, clock.get_time_since_boot, null);
        const first_high = RTC.CNTH.read().CNT;
        var low = RTC.CNTL.read().CNT;
        const high = RTC.CNTH.read().CNT;
        if (first_high != high) low = RTC.CNTL.read().CNT;
        try deadline.check(clock.get_time_since_boot());
        return (@as(u32, high) << 16) | low;
    }

    fn configure(_: Rtc, comptime target: enum { prescaler, counter, alarm }, value: u32, deadline: time.Deadline) Error!void {
        try recover_config(deadline);
        try wait_until_ready({}, sync_ready, deadline, clock.get_time_since_boot, null);
        try wait_until_ready({}, write_ready, deadline, clock.get_time_since_boot, null);
        var replace_started = false;
        errdefer if (replace_started) {
            const cs = microzig.interrupt.enter_critical_section();
            defer cs.leave();
            alarm_state = .settling;
        };
        {
            const cs = microzig.interrupt.enter_critical_section();
            defer cs.leave();
            try deadline.check(clock.get_time_since_boot());
            write_control(true, 0);
            config_pending = true;
            try deadline.check(clock.get_time_since_boot());
            switch (target) {
                .prescaler => {
                    RTC.PSCRH.write(.{ .PRL = @truncate(value >> 16) });
                    RTC.PSCRL.write(.{ .PRL = @truncate(value) });
                },
                .counter => {
                    RTC.CNTH.write(.{ .CNT = @truncate(value >> 16) });
                    RTC.CNTL.write(.{ .CNT = @truncate(value) });
                },
                .alarm => {
                    RTC.ALRMH.write(.{ .ALR = @truncate(value >> 16) });
                    RTC.ALRML.write(.{ .ALR = @truncate(value) });
                    alarm_state = .replacing;
                    replace_started = true;
                },
            }
            try release_config(deadline);
        }
        try wait_until_ready({}, write_ready, deadline, clock.get_time_since_boot, null);
        if (target == .alarm) {
            const cs = microzig.interrupt.enter_critical_section();
            defer cs.leave();
            const latched = RTC.CTLRL.read().ALRF != 0;
            try deadline.check(clock.get_time_since_boot());
            if (latched) write_control(false, alarm_flag);
            alarm_state = .armed;
        }
    }

    pub fn set_counter(self: Rtc, value: u32, timeout: time.Duration) Error!void {
        try require_clock();
        try self.configure(.counter, value, clock.deadline_after_admitted(timeout));
    }

    pub fn set_alarm(self: Rtc, value: u32, timeout: time.Duration) Error!void {
        try require_clock();
        try self.configure(.alarm, value, clock.deadline_after_admitted(timeout));
    }

    pub fn take_flags(_: Rtc) Flags {
        const cs = microzig.interrupt.enter_critical_section();
        defer cs.leave();

        const status = RTC.CTLRL.read();
        const observed: u3 = @intCast(@as(u32, @bitCast(status)) & event_mask);
        const events = consume_events(alarm_state, observed, !config_pending and status.RTOFF != 0);
        if (observed != 0) write_control(config_pending, observed);
        alarm_state = events.state;
        return @bitCast(events.report);
    }

    pub fn deinit(_: Rtc) void {
        claim.release();
    }
};

fn consume_events(state: AlarmState, observed: u3, write_finished: bool) struct { state: AlarmState, report: u3 } {
    return .{
        .state = if (state == .settling and write_finished) .armed else state,
        .report = if (state == .armed) observed else observed & ~@as(u3, alarm_flag),
    };
}

test "a settling RTC drops the old alarm and preserves other events" {
    const observed = alarm_flag | 1;
    const replacing = consume_events(.replacing, observed, true);
    try std.testing.expectEqual(AlarmState.replacing, replacing.state);
    try std.testing.expectEqual(@as(u3, 1), replacing.report);
    try std.testing.expectEqual(AlarmState.settling, consume_events(.settling, observed, false).state);
    const settled = consume_events(.settling, observed, true);
    try std.testing.expectEqual(AlarmState.armed, settled.state);
    try std.testing.expectEqual(@as(u3, 1), settled.report);
    try std.testing.expectEqual(@as(u3, observed), consume_events(settled.state, observed, true).report);
}

// Caller holds the interrupt mask. Leaving CNF is the commit action.
fn release_config(deadline: time.Deadline) error{Timeout}!void {
    try deadline.check(clock.get_time_since_boot());
    write_control(false, 0);
    config_pending = false;
}

fn recover_config(deadline: time.Deadline) error{Timeout}!void {
    {
        const cs = microzig.interrupt.enter_critical_section();
        defer cs.leave();
        if (!config_pending) return;
        try release_config(deadline);
    }
    try wait_until_ready({}, write_ready, deadline, clock.get_time_since_boot, null);
}

fn require_clock() error{ClockUnconfigured}!void {
    if (!microzig.hal.clocks.is_configured() or !clock.is_usable()) return error.ClockUnconfigured;
}

test "RTC nominal prescaler and worst-case sync deadlines" {
    const testing = std.testing;
    try testing.expectEqual(Timing{ .prescaler = 38_999, .sync_us = 120 }, try derive_timing(39_000, 1, 25_000, 1, 1, null));
    try testing.expectEqual(Timing{ .prescaler = 32_767, .sync_us = 367 }, try derive_timing(32_768, 1, 32_768, 1, 4, null));
    try testing.expectEqual(Timing{ .prescaler = 62_499, .sync_us = 768 }, try derive_timing(8_000_000, 128, 8_000_000, 512, 4, null));
    try testing.expectEqual(Timing{ .prescaler = 7, .sync_us = 2048 }, try derive_timing(3_000_000, 512, 3_000_000, 512, 4, 7));
    try testing.expectError(error.OutOfRange, derive_timing(1 << 21, 1, 1, 1, 1, null));
}

test "RTC reports an existing alarm when the replacement deadline expires at CNF entry" {
    const testing = std.testing;
    const cs = microzig.interrupt.enter_critical_section();
    defer cs.leave();
    clock.start(.{ .hclk = 8_000_000, .pclk1 = 8_000_000 });

    RTC.CTLRL = .{};
    RTC.CTLRL.status.ALRF = 1;
    RTC.CTLRL.ticks_on_config = 1;
    defer RTC.CTLRL = .{};
    defer config_pending = false;
    defer alarm_state = .armed;

    const rtc: Rtc = .{ .sync_us = 120 };
    try testing.expectError(error.Timeout, rtc.configure(.alarm, 42, .init_absolute(.from_us(1))));
    try testing.expectEqual(@as(u32, 0), RTC.ALRML.raw);
    try testing.expect(rtc.take_flags().alarm);
    try testing.expect(!rtc.take_flags().alarm);
}
