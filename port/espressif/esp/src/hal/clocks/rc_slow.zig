//! Select RC_SLOW for the radio and measure it against the crystal with the calibration counter
//! of TIMG0.
//! ESP32-C3 TRM v1.4 §11.3.4 and ESP32-C6 TRM v1.2 §14.3.6; the sequence and the timeout
//! are those of ESP-IDF v6.1.1 esp_hw_support/port/<chip>/rtc_time.c.
const std = @import("std");

pub const Error = error{SlowClockCalibrationTimeout};

const cycles = 1024;
/// What the cycles take at the nominal 136 kHz.
const expected_us = cycles * 1_000_000 / 136_000;
const period_bits = 19;
/// The Wi-Fi library takes the period with fewer fractional bits (ESP-IDF
/// SOC_WIFI_LIGHT_SLEEP_CLK_WIDTH).
const wifi_period_bits = 12;

/// The period of RC_SLOW in microseconds with 19 fractional bits. `registers` is TIMG0, with its
/// clock on. The caller is the only user of the calibration counter. `timer.expired()` bounds
/// the wait for a counter that never answers, and `timer.wait_us()` sleeps or spins.
pub fn measure(registers: anytype, xtal_hz: u32, timer: anytype) Error!u32 {
    // The counter runs in cycles after a reset. A short timeout ends that run.
    if (registers.RTCCALICFG.read().RTC_CALI_START_CYCLING != 0) {
        registers.RTCCALICFG2.modify(.{ .RTC_CALI_TIMEOUT_THRES = 1 });
        while (registers.RTCCALICFG.read().RTC_CALI_RDY == 0 and registers.RTCCALICFG2.read().RTC_CALI_TIMEOUT == 0) {
            if (timer.expired()) return error.SlowClockCalibrationTimeout;
        }
    }
    registers.RTCCALICFG.modify(.{
        .RTC_CALI_START_CYCLING = 0,
        .RTC_CALI_START = 0,
        .RTC_CALI_CLK_SEL = 0, // RC_SLOW, whatever drives the RTC slow clock
        .RTC_CALI_MAX = cycles,
    });
    registers.RTCCALICFG2.modify(.{ .RTC_CALI_TIMEOUT_THRES = cycles << 10 });
    registers.RTCCALICFG.modify(.{ .RTC_CALI_START = 1 });
    defer registers.RTCCALICFG.modify(.{ .RTC_CALI_START = 0 });
    // Until then the ready bit can still be that of the continuous run.
    timer.wait_us(expected_us);
    while (registers.RTCCALICFG.read().RTC_CALI_RDY == 0) {
        if (registers.RTCCALICFG2.read().RTC_CALI_TIMEOUT != 0 or timer.expired())
            return error.SlowClockCalibrationTimeout;
    }
    const xtal_cycles: u64 = registers.RTCCALICFG1.read().RTC_CALI_VALUE;
    if (xtal_cycles == 0) return error.SlowClockCalibrationTimeout;
    const divider: u64 = (xtal_hz / 1_000_000) * cycles;
    return @intCast(((xtal_cycles << period_bits) + divider / 2 - 1) / divider);
}

/// Clock the ESP32-C3 radio's low-power timer from the RTC slow clock, undivided. The port leaves
/// that clock on RC_SLOW, its reset source, which `measure` counts. Reset leaves it
/// on RC_FAST divided by 256, whose period is not the one the Wi-Fi library is told
/// (ESP-IDF v6.1.1 esp_system/port/soc/esp32c3/clk.c:esp_perip_clk_init). `registers` is SYSTEM.
/// The caller holds a critical section.
pub fn select_for_c3_radio(registers: anytype) void {
    registers.BT_LPCK_DIV_INT.modify(.{ .BT_LPCK_DIV_NUM = 0 });
    registers.BT_LPCK_DIV_FRAC.modify(.{
        .LPCLK_SEL_XTAL32K = 0,
        .LPCLK_SEL_XTAL = 0,
        .LPCLK_SEL_8M = 0,
        .LPCLK_SEL_RTC_SLOW = 1,
    });
}

/// A period from `measure` as the Wi-Fi library takes it.
pub fn wifi_period(period: u32) u32 {
    return period >> (period_bits - wifi_period_bits);
}

const Fake = struct {
    const Config = struct {
        RTC_CALI_START_CYCLING: u1 = 1,
        RTC_CALI_CLK_SEL: u2 = 1,
        RTC_CALI_RDY: u1 = 0,
        RTC_CALI_MAX: u15 = 1,
        RTC_CALI_START: u1 = 0,
    };
    const Config1 = struct { RTC_CALI_VALUE: u25 = 0 };
    const Config2 = struct { RTC_CALI_TIMEOUT: u1 = 0, RTC_CALI_TIMEOUT_THRES: u25 = 0 };

    const LowPowerDivider = struct { BT_LPCK_DIV_NUM: u12 = 255 };
    const LowPowerSource = struct {
        BT_LPCK_DIV_B: u12 = 1,
        BT_LPCK_DIV_A: u12 = 1,
        LPCLK_SEL_RTC_SLOW: u1 = 0,
        LPCLK_SEL_8M: u1 = 1,
        LPCLK_SEL_XTAL: u1 = 0,
        LPCLK_SEL_XTAL32K: u1 = 0,
        LPCLK_RTC_EN: u1 = 0,
    };

    fn Register(comptime Value: type) type {
        return struct {
            value: Value = .{},

            fn read(self: *@This()) Value {
                return self.value;
            }

            fn modify(self: *@This(), fields: anytype) void {
                inline for (@typeInfo(@TypeOf(fields)).@"struct".field_names) |name|
                    @field(self.value, name) = @field(fields, name);
            }
        };
    }

    RTCCALICFG: Register(Config) = .{},
    RTCCALICFG1: Register(Config1) = .{},
    RTCCALICFG2: Register(Config2) = .{},

    /// What the counter has after the time that a started measurement takes.
    const Answer = union(enum) { count: u25, timeout, nothing };

    const Timer = struct {
        fake: *Fake,
        answer: Answer,
        polls_left: u32 = 4,
        selected: ?Config = null,
        /// The threshold that ends the continuous run.
        cycling_timeout: ?u25 = null,

        fn wait_us(self: *Timer, us: u32) void {
            const config = &self.fake.RTCCALICFG.value;
            std.testing.expect(config.RTC_CALI_START != 0 and us >= 7529) catch @panic("wait");
            self.selected = config.*;
            config.RTC_CALI_RDY = 0;
            self.fake.RTCCALICFG2.value.RTC_CALI_TIMEOUT = 0;
            switch (self.answer) {
                .count => |count| {
                    self.fake.RTCCALICFG1.value.RTC_CALI_VALUE = count;
                    config.RTC_CALI_RDY = 1;
                },
                .timeout => self.fake.RTCCALICFG2.value.RTC_CALI_TIMEOUT = 1,
                .nothing => {},
            }
        }

        fn expired(self: *Timer) bool {
            const config = &self.fake.RTCCALICFG.value;
            if (config.RTC_CALI_START == 0) {
                self.cycling_timeout = self.fake.RTCCALICFG2.value.RTC_CALI_TIMEOUT_THRES;
                if (self.answer != .nothing) config.RTC_CALI_RDY = 1;
            }
            if (self.polls_left == 0) return true;
            self.polls_left -= 1;
            return false;
        }
    };
};

test "the measured period follows the crystal cycles that 1024 slow cycles take" {
    const t = std.testing;
    // 136 kHz against 40 MHz: 1024 slow cycles are 301,176 crystal cycles.
    for ([_]struct { count: u25, hz: u32 }{ .{ .count = 301_176, .hz = 136_000 }, .{ .count = 273_066, .hz = 150_000 } }) |case| {
        var fake: Fake = .{};
        // No continuous run: its ready bit would hide the measurement's own.
        fake.RTCCALICFG.value.RTC_CALI_START_CYCLING = 0;
        var timer: Fake.Timer = .{ .fake = &fake, .answer = .{ .count = case.count } };
        const period = try measure(&fake, 40_000_000, &timer);
        const hz = (@as(u64, 1_000_000) << period_bits) / period;
        try t.expectApproxEqAbs(@as(f64, @floatFromInt(case.hz)), @as(f64, @floatFromInt(hz)), 2);
        try t.expectEqual(0, timer.selected.?.RTC_CALI_CLK_SEL);
        try t.expectEqual(cycles, timer.selected.?.RTC_CALI_MAX);
        try t.expectEqual(1024 << 10, fake.RTCCALICFG2.value.RTC_CALI_TIMEOUT_THRES);
        try t.expectEqual(0, fake.RTCCALICFG.value.RTC_CALI_START);
        const wifi_hz = 1_000_000 * 4096 / @as(u64, wifi_period(period));
        try t.expectApproxEqAbs(@as(f64, @floatFromInt(case.hz)), @as(f64, @floatFromInt(wifi_hz)), 10);
    }
}

test "the period has 19 fractional bits and is rounded" {
    var fake: Fake = .{};
    fake.RTCCALICFG.value.RTC_CALI_START_CYCLING = 0;
    var timer: Fake.Timer = .{ .fake = &fake, .answer = .{ .count = 301_177 } };
    // 301177 * 2^19 / 40960 = 3855065.6
    try std.testing.expectEqual(3_855_066, try measure(&fake, 40_000_000, &timer));
}

test "a measurement first ends the counter's continuous run and does not take its answer" {
    var fake: Fake = .{};
    var timer: Fake.Timer = .{ .fake = &fake, .answer = .{ .count = 301_176 } };
    fake.RTCCALICFG1.value.RTC_CALI_VALUE = 5;
    try std.testing.expectEqual(3_855_053, try measure(&fake, 40_000_000, &timer));
    try std.testing.expectEqual(0, timer.selected.?.RTC_CALI_START_CYCLING);
    try std.testing.expectEqual(1, timer.cycling_timeout.?);
}

test "the C3 radio's low-power clock is the undivided slow clock and nothing else" {
    var system: struct {
        BT_LPCK_DIV_INT: Fake.Register(Fake.LowPowerDivider) = .{},
        BT_LPCK_DIV_FRAC: Fake.Register(Fake.LowPowerSource) = .{},
    } = .{};
    system.BT_LPCK_DIV_FRAC.value.LPCLK_SEL_XTAL = 1;
    system.BT_LPCK_DIV_FRAC.value.LPCLK_SEL_XTAL32K = 1;
    select_for_c3_radio(&system);
    try std.testing.expectEqual(0, system.BT_LPCK_DIV_INT.value.BT_LPCK_DIV_NUM);
    try std.testing.expectEqual(
        Fake.LowPowerSource{ .LPCLK_SEL_RTC_SLOW = 1, .LPCLK_SEL_8M = 0 },
        system.BT_LPCK_DIV_FRAC.value,
    );
}

test "a counter without an answer ends the measurement" {
    const t = std.testing;
    for ([_]Fake.Answer{ .timeout, .nothing, .{ .count = 0 } }) |answer| {
        for ([_]u1{ 0, 1 }) |cycling| {
            var fake: Fake = .{};
            fake.RTCCALICFG.value.RTC_CALI_START_CYCLING = cycling;
            var timer: Fake.Timer = .{ .fake = &fake, .answer = answer };
            try t.expectError(error.SlowClockCalibrationTimeout, measure(&fake, 40_000_000, &timer));
            try t.expectEqual(0, fake.RTCCALICFG.value.RTC_CALI_START);
        }
    }
}
