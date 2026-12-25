//! Host tests of the WS2812 driver. The tests play the part of the PWM hardware.
const std = @import("std");
const microzig = @import("microzig");
const ws2812 = @import("ws2812.zig");
const gpio = @import("gpio.zig");

const testing = std.testing;
const fixture = microzig.fixture;
const Color = microzig.drivers.led.Color;
const ClockDevice = microzig.drivers.base.ClockDevice;
const Absolute = microzig.drivers.time.Absolute;

const tick_ns = 62.5;

/// A clock that shows its steps only, and a sequence that ends after a while. A read takes 1 µs.
const CoarseClock = struct {
    now_us: u64 = 0,
    resolution_us: u64,
    /// When the clock shows its first step.
    first_step_us: u64,
    stopped_at_us: u64,

    const vtable: ClockDevice.VTable = .{ .get_time_since_boot = read };

    fn read(ctx: *anyopaque) Absolute {
        const clock: *CoarseClock = @ptrCast(@alignCast(ctx));
        clock.now_us += 1;
        if (clock.now_us == clock.stopped_at_us) finish();
        if (clock.now_us < clock.first_step_us) return .from_us(0);
        const steps = (clock.now_us - clock.first_step_us) / clock.resolution_us + 1;
        return .from_us(steps * clock.resolution_us);
    }
};

/// A clock that moves on by its resolution at every read.
const Clock = struct {
    now_us: u64 = 0,
    step_us: u64 = 10,

    const vtable: ClockDevice.VTable = .{ .get_time_since_boot = read };

    fn device(clock: *Clock) ClockDevice {
        return .{ .ptr = clock, .vtable = &vtable };
    }

    fn read(ctx: *anyopaque) Absolute {
        const clock: *Clock = @ptrCast(@alignCast(ctx));
        clock.now_us += clock.step_us;
        return @fromBackingInt(clock.now_us);
    }
};

fn Fixture(comptime part: ws2812.Part) type {
    return struct {
        const Chain = ws2812.Ws2812(.{ .instance = .pwm1, .part = part, .max_leds = 3 });
        const timing = part.timing();

        /// The words the hardware was told to play.
        fn started_words(chain: *Chain) ![]const u16 {
            const r = &fixture.pwm[1];
            try testing.expectEqual(1, r.TASKS_SEQSTART[0].raw);
            try testing.expectEqual(@as(u32, @truncate(@intFromPtr(&chain.words))), r.SEQ[0].PTR.raw);
            try testing.expectEqual(0, r.EVENTS_STOPPED.raw);
            r.TASKS_SEQSTART[0].raw = 0;
            return chain.words[0..r.SEQ[0].CNT.raw];
        }

        fn expect_color(expected: Color, words: *const [24]u16) !void {
            var bits: u24 = 0;
            for (words) |word| {
                try testing.expect(word == timing.one or word == timing.zero);
                bits = bits << 1 | @intFromBool(word == timing.one);
            }
            try testing.expectEqual(@as(u24, expected.g) << 16 | @as(u24, expected.r) << 8 | expected.b, bits);
        }

        fn expect_latch(words: []const u16) !void {
            for (words) |word| try testing.expectEqual(0x8000, word);
            const us = @as(f64, @floatFromInt(words.len * timing.countertop)) * tick_ns / 1000;
            try testing.expect(us >= 300);
        }
    };
}

fn finish() void {
    fixture.pwm[1].EVENTS_STOPPED.raw = 1;
}

/// T0H, T0L, T1H and T1L in ns.
const Limits = [4][2]f64;

/// How far the bit times stay from the nearest limit, in ns. Negative outside of them.
fn margin(limits: Limits, countertop: u16, zero: u16, one: u16) f64 {
    var smallest = std.math.inf(f64);
    for ([_]u16{ zero, countertop - zero, one, countertop - one }, limits) |ticks, limit| {
        const ns = @as(f64, @floatFromInt(ticks)) * tick_ns;
        smallest = @min(smallest, ns - limit[0], limit[1] - ns);
    }
    return smallest;
}

test "ws2812: the bit times of each part are as far from its limits as whole ticks allow" {
    for ([_]struct { ws2812.Part, Limits }{
        // Worldsemi WS2812B, "Data transfer time".
        .{ .ws2812b, .{ .{ 250, 550 }, .{ 700, 1000 }, .{ 650, 950 }, .{ 300, 600 } } },
        // Worldsemi WS2812B, Ver. No. V5, "Data Transfer Time".
        .{ .ws2812b_v5, .{ .{ 220, 380 }, .{ 580, 1000 }, .{ 580, 1000 }, .{ 580, 1000 } } },
        // Opsco SK6812MINI, Rev. 01, section 10.
        .{ .sk6812, .{ .{ 150, 450 }, .{ 750, 1050 }, .{ 450, 750 }, .{ 450, 750 } } },
    }) |case| {
        const part, const limits = case;
        errdefer std.debug.print("{t}\n", .{part});
        const timing = part.timing();
        try testing.expect(timing.zero & 0x8000 != 0 and timing.one & 0x8000 != 0);
        const chosen = margin(limits, timing.countertop, timing.zero & 0x7fff, timing.one & 0x7fff);

        var best = -std.math.inf(f64);
        for (3..40) |countertop| for (1..countertop) |zero| for (1..countertop) |one| {
            best = @max(best, margin(limits, @intCast(countertop), @intCast(zero), @intCast(one)));
        };
        try testing.expectEqual(best, chosen);
        // The longest time is 1 µs, so this allows for a clock that is 3 % off.
        try testing.expect(chosen >= 30);
    }
}

test "ws2812: colors go out green first and end with the latch" {
    inline for (comptime std.enums.values(ws2812.Part)) |part| {
        const F = Fixture(part);
        fixture.reset();
        var clock: Clock = .{};
        var chain: F.Chain = undefined;
        try chain.init(gpio.num(1, 3), clock.device());
        const r = &fixture.pwm[1];
        try testing.expectEqual(F.timing.countertop, r.COUNTERTOP.raw);
        try testing.expectEqual(0, r.LOOP.raw);
        try testing.expectEqual(1 << 3, fixture.port[1].OUTCLR.raw);
        try testing.expectEqual(.Enabled, @as(@TypeOf(r.SHORTS).underlying_type, @bitCast(r.SHORTS.raw)).SEQEND0_STOP);

        const colors = [_]Color{ .{ .r = 0x01, .g = 0x80, .b = 0xff }, .{ .r = 0xaa, .g = 0, .b = 0x55 }, .{ .r = 3, .g = 2, .b = 1 } };
        for ([_]usize{ 3, 1, 0, 2 }) |count| {
            try chain.write(colors[0..count]);
            const words = try F.started_words(&chain);
            for (colors[0..count], 0..) |color, i|
                try F.expect_color(color, words[24 * i ..][0..24]);
            try F.expect_latch(words[24 * count ..]);
            finish();
        }
        try chain.flush();
    }
}

test "ws2812: the buffer is left alone until the sequence has stopped" {
    const F = Fixture(.ws2812b);
    for ([_]u64{ 1, 10, 5000 }) |resolution_us| {
        fixture.reset();
        var clock: Clock = .{ .step_us = resolution_us };
        var chain: F.Chain = undefined;
        try chain.init(gpio.num(0, 3), clock.device());
        try chain.write(&.{.{ .r = 1, .g = 2, .b = 3 }});
        const sent = chain.words;
        _ = try F.started_words(&chain);

        const start_us = clock.now_us;
        try testing.expectError(error.Timeout, chain.flush());
        // Three LEDs, the most this chain holds, and the latch: 72 + 240 bits of 1.25 us.
        try testing.expect(clock.now_us - start_us >= 2 * 390 + 1000);
        try testing.expect(clock.now_us - start_us <= 2 * 390 + 1000 + 3 * resolution_us);
        try testing.expectError(error.Timeout, chain.write(&.{.{ .r = 9, .g = 9, .b = 9 }}));
        try testing.expectError(error.Timeout, chain.deinit());
        try testing.expectEqualSlices(u16, &sent, &chain.words);
        try testing.expectEqual(0, fixture.pwm[1].TASKS_SEQSTART[0].raw);
        try testing.expectEqual(1, fixture.pwm[1].ENABLE.raw);

        finish();
        try chain.write(&.{.{ .r = 9, .g = 9, .b = 9 }});
        try F.expect_color(.{ .r = 9, .g = 9, .b = 9 }, (try F.started_words(&chain))[0..24]);
        finish();
        try chain.deinit();
        try testing.expectEqual(0, fixture.pwm[1].ENABLE.raw);
    }
}

test "ws2812: a clock that steps while a sequence is sent does not end the wait early" {
    const F = Fixture(.ws2812b);
    for ([_]u64{ 1, 1000, 10_000 }) |resolution_us| for (1..340) |first_step_us| {
        errdefer std.debug.print("a step of {d} us after {d} us\n", .{ resolution_us, first_step_us });
        fixture.reset();
        var clock: CoarseClock = .{ .resolution_us = resolution_us, .first_step_us = first_step_us, .stopped_at_us = 330 };
        var chain: F.Chain = undefined;
        try chain.init(gpio.num(0, 3), .{ .ptr = &clock, .vtable = &CoarseClock.vtable });
        try chain.write(&.{.{ .r = 1, .g = 2, .b = 3 }});
        try chain.flush();
        try testing.expect(clock.now_us >= clock.stopped_at_us);
    };
}

test "ws2812: a write that cannot run touches nothing" {
    const F = Fixture(.sk6812);
    fixture.reset();
    var clock: Clock = .{};
    var chain: F.Chain = undefined;
    try chain.init(gpio.num(0, 3), clock.device());
    const colors: [4]Color = @splat(.{ .r = 1, .g = 1, .b = 1 });
    try testing.expectError(error.TooManyLeds, chain.write(&colors));
    fixture.set_crystal_running(false);
    try testing.expectError(error.ClockNotRunning, chain.write(colors[0..1]));
    try testing.expectEqual(0, fixture.pwm[1].TASKS_SEQSTART[0].raw);
    fixture.set_crystal_running(true);
    try chain.write(colors[0..1]);

    var other: F.Chain = undefined;
    try testing.expectError(error.Busy, other.init(gpio.num(0, 4), clock.device()));
}
