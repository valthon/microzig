//! Host test of `time.zig` in an image without BLE. This file is also the `microzig` module that
//! `time.zig` imports: its RTC advances with every reading of the clock, so a sleep of any length
//! ends.
const std = @import("std");
const time = @import("time.zig");

pub const drivers = @import("drivers");
pub const options = .{ .hal = .{ .ble = false } };

pub const hal = struct {
    pub const clocks = struct {};
    pub const compatibility = struct {
        pub const chip = .nrf52840;
    };
};

pub const cpu = struct {
    pub const Interrupt = enum { RTC0 };
    pub const atomic = struct {
        /// `time.zig` loads only its count of half ranges, before it reads the counter.
        pub fn load(comptime T: type, _: *T, comptime _: std.lang.AtomicOrder) T {
            now += step;
            return @intCast(now / 1_000 >> 23);
        }
    };
};

pub const chip = struct {
    pub const peripherals = struct {
        pub const RTC0 = struct {
            pub const COUNTER = struct {
                pub fn read() struct { COUNTER: u24 } {
                    return .{ .COUNTER = @truncate(now / 1_000) };
                }
            };
        };
    };
};

/// Thousandths of a tick of 32768 Hz.
var now: u64 = 0;
var step: u64 = 1;

fn to_ns(thousandths: u64) u64 {
    return @intCast(@as(u128, thousandths) * 1_000_000 / 32_768);
}

test "sleep_ms sleeps for the requested time for every length" {
    // The product with 1000 passes the range of a u32 from 4_294_968 ms.
    for ([_]u32{ 0, 1, 1_000, 4_294_967, 4_294_968, std.math.maxInt(u32) }) |ms| {
        const ns = @as(u64, ms) * 1_000_000;
        step = @as(u64, ms) * 32_768 / 8 + 1_000;
        const start = now;
        time.sleep_ms(ms);
        const elapsed = to_ns(now - start);
        try std.testing.expect(elapsed >= ns);
        try std.testing.expect(elapsed <= ns + 3 * to_ns(step));
    }
}

test "sleep_us never ends early, wherever in an RTC tick it starts" {
    step = 10;
    for ([_]u64{ 1, 10, 31, 1_000 }) |us| {
        for (0..200) |phase| {
            now = 5_000 + phase * 17;
            const start = now + step; // The first reading.
            time.sleep_us(us);
            const elapsed = to_ns(now - start);
            try std.testing.expect(elapsed >= us * 1_000);
            // Up to three ticks: the first and the last one, and the rounding to microseconds.
            try std.testing.expect(elapsed <= us * 1_000 + to_ns(3_000));
        }
    }
}
