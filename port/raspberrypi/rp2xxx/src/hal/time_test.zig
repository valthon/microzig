//! Host test of `time.zig`. This file is also the `microzig` module that `time.zig` imports: its
//! system timer advances with every read, so a sleep of any length ends.
const std = @import("std");
const time = @import("time.zig");

pub const drivers = @import("drivers");
pub const config = .{ .chip_name = "RP2040", .cpu_name = "cortex_m0plus" };

pub const chip = struct {
    pub const types = struct {
        pub const peripherals = struct {
            pub const TIMER = struct {
                TIMERAWH: struct {
                    pub fn read(_: @This()) struct { TIMERAWH: u32 } {
                        // The timer reads the high word on both sides of the low word. The first
                        // of the two reads is a new sample.
                        if (!low_word_read) now_ns += step_ns;
                        low_word_read = false;
                        return .{ .TIMERAWH = @truncate(now_ns / 1_000 >> 32) };
                    }
                },
                TIMERAWL: struct {
                    pub fn read(_: @This()) struct { TIMERAWL: u32 } {
                        low_word_read = true;
                        return .{ .TIMERAWL = @truncate(now_ns / 1_000) };
                    }
                },
            };
        };
    };
};

var now_ns: u64 = 0;
var step_ns: u64 = 1;
var low_word_read = false;

test "sleep_ms sleeps for the requested time for every length" {
    // The product with 1000 passes the range of a u32 from 4_294_968 ms.
    for ([_]u32{ 0, 1, 1_000, 4_294_967, 4_294_968, std.math.maxInt(u32) }) |ms| {
        const ns = @as(u64, ms) * 1_000_000;
        step_ns = ns / 8 + 1_000;
        const start = now_ns;
        time.sleep_ms(ms);
        const elapsed = now_ns - start;
        try std.testing.expect(elapsed >= ns);
        try std.testing.expect(elapsed <= ns + 2 * step_ns);
    }
}

test "sleep_us never ends early, wherever in a timer tick it starts" {
    step_ns = 100;
    for ([_]u64{ 1, 2, 10, 1_000 }) |us| {
        for (0..10) |phase| {
            now_ns = 5_000 + phase * 100;
            const start = now_ns + step_ns; // The first reading.
            time.sleep_us(us);
            const elapsed = now_ns - start;
            try std.testing.expect(elapsed >= us * 1_000);
            try std.testing.expect(elapsed <= (us + 2) * 1_000);
        }
    }
}
