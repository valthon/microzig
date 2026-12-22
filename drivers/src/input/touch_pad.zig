//! Turns the readings of a bare capacitive touch pad into presses and releases. A reading is a
//! number that a touch raises, on any scale: the ticks a pad needs to discharge, for example.
//!
//! The pad is compared with a baseline that follows slow changes, such as temperature and
//! humidity. Design: docs/design/nrf52840-pwm-audio-touch.md.
const std = @import("std");
const Event = @import("debounced_button.zig").Event;

pub const Config = struct {
    /// How far above the baseline a reading has to be to count as a touch.
    press_threshold: u32,
    /// A held pad is released below this, which is less than `press_threshold`.
    release_threshold: u32,
    /// Readings in a row that it takes to press, to release, or to lower the baseline.
    consecutive: u8 = 3,
    /// The first readings, whose average is the first baseline.
    learn: u16 = 16,
    /// While the pad is released, a reading above the baseline raises it by the difference
    /// divided by 2 to this power.
    drift_shift: u4 = 6,
};

pub const TouchPad = struct {
    config: Config,
    /// With `fraction_bits` more bits than a reading. While learning, the sum of the readings.
    baseline: u64,
    learned: u16,
    pressed: bool,
    /// Readings in a row that would press a released pad or release a pressed one.
    changes: u8,
    /// Readings in a row below the baseline, and the highest of them.
    lows: u8,
    highest_low: u64,

    /// Enough for the smallest step of the slowest drift.
    const fraction_bits = 16;

    pub fn init(config: Config) error{InvalidConfig}!TouchPad {
        if (config.release_threshold == 0 or config.release_threshold >= config.press_threshold)
            return error.InvalidConfig;
        if (config.consecutive == 0 or config.learn == 0) return error.InvalidConfig;
        return .{
            .config = config,
            .baseline = 0,
            .learned = 0,
            .pressed = false,
            .changes = 0,
            .lows = 0,
            .highest_low = 0,
        };
    }

    /// Take the next reading. `pressed` and `released` are returned once for each change. Call it
    /// at a steady rate, which sets how long a touch must last and how fast the baseline moves.
    pub fn update(pad: *TouchPad, reading: u32) Event {
        const level = @as(u64, reading) << fraction_bits;
        if (pad.learned < pad.config.learn) {
            pad.baseline += level;
            pad.learned += 1;
            if (pad.learned == pad.config.learn) pad.baseline /= pad.config.learn;
            return .idle;
        }

        const threshold = @as(u64, if (pad.pressed) pad.config.release_threshold else pad.config.press_threshold) << fraction_bits;
        const touched = level >= pad.baseline + threshold;
        defer pad.follow(level, touched);

        if (touched == pad.pressed) {
            pad.changes = 0;
            return .idle;
        }
        pad.changes += 1;
        if (pad.changes < pad.config.consecutive) return .idle;
        pad.changes = 0;
        pad.pressed = touched;
        return if (touched) .pressed else .released;
    }

    /// Whether the pad is held, as of the last `update`.
    pub fn is_pressed(pad: *const TouchPad) bool {
        return pad.pressed;
    }

    /// Move the baseline: up slowly, and only while nothing touches the pad; down as soon as
    /// several readings in a row agree. One low reading alone would leave the pad pressed for good.
    fn follow(pad: *TouchPad, level: u64, touched: bool) void {
        if (level < pad.baseline) {
            pad.highest_low = if (pad.lows == 0) level else @max(level, pad.highest_low);
            pad.lows += 1;
            if (pad.lows < pad.config.consecutive) return;
            pad.baseline = pad.highest_low;
        } else if (!pad.pressed and !touched) {
            pad.baseline += (level - pad.baseline) >> pad.config.drift_shift;
        }
        pad.lows = 0;
    }
};

const testing = std.testing;

/// A pad on one scale: where it rests, how much it is disturbed and what a touch adds.
const Scale = struct {
    rest: u32,
    noise: u32,
    touch: u32,
    config: Config,
};

/// The discharge time of a pad in 62.5 ns ticks, several measurements added up.
const discharge: Scale = .{
    .rest = 7200,
    .noise = 150,
    .touch = 4000,
    .config = .{ .press_threshold = 1500, .release_threshold = 750 },
};
/// An analog reading of about ten bits, of which a touch changes tens of counts.
const analog: Scale = .{
    .rest = 480,
    .noise = 4,
    .touch = 35,
    .config = .{ .press_threshold = 18, .release_threshold = 9 },
};

const Finger = struct {
    pad: TouchPad,
    scale: Scale,
    prng: std.Random.DefaultPrng,
    presses: usize = 0,
    releases: usize = 0,

    fn init(scale: Scale) !Finger {
        return .{ .pad = try .init(scale.config), .scale = scale, .prng = .init(0x746f_7563_6800) };
    }

    /// Feed `count` noisy readings around `level`.
    fn feed(finger: *Finger, level: u32, count: usize) void {
        const noise = finger.scale.noise;
        for (0..count) |_| finger.feed_exactly(level - noise + finger.prng.random().uintAtMost(u32, 2 * noise));
    }

    fn feed_exactly(finger: *Finger, reading: u32) void {
        switch (finger.pad.update(reading)) {
            .idle => {},
            .pressed => finger.presses += 1,
            .released => finger.releases += 1,
        }
    }

    fn expect_events(finger: *Finger, presses: usize, releases: usize) !void {
        try testing.expectEqual(presses, finger.presses);
        try testing.expectEqual(releases, finger.releases);
        try testing.expectEqual(presses != releases, finger.pad.is_pressed());
    }
};

test "touches are reported once each, and noise is not" {
    for ([_]Scale{ discharge, analog }) |scale| {
        var finger: Finger = try .init(scale);
        finger.feed(scale.rest, 20_000);
        try finger.expect_events(0, 0);
        for (1..50) |n| {
            finger.feed(scale.rest + scale.touch, 200);
            try finger.expect_events(n, n - 1);
            finger.feed(scale.rest, 200);
            try finger.expect_events(n, n);
        }
    }
}

test "a press and a release take the set number of consecutive readings" {
    for ([_]Scale{ discharge, analog }) |scale| {
        const touched = scale.rest + scale.config.press_threshold;
        const held = scale.rest + scale.config.release_threshold;
        var finger: Finger = try .init(scale);
        for (0..scale.config.learn) |_| finger.feed_exactly(scale.rest);

        for ([_]u32{ touched, touched, touched - 1, scale.rest, touched, touched }) |reading| finger.feed_exactly(reading);
        try finger.expect_events(0, 0);
        // Forget the reading that raised the baseline.
        for (0..3) |_| finger.feed_exactly(scale.rest);
        for (0..3) |_| finger.feed_exactly(touched);
        try finger.expect_events(1, 0);

        for ([_]u32{ held, held - 1, held - 1, held, held - 1, held - 1 }) |reading| finger.feed_exactly(reading);
        try finger.expect_events(1, 0);
        finger.feed_exactly(held - 1);
        try finger.expect_events(1, 1);
    }
}

test "the baseline follows drift in both directions without a touch" {
    for ([_]Scale{ discharge, analog }) |scale| {
        var finger: Finger = try .init(scale);
        finger.feed(scale.rest, 100);
        // Drift by several touches, one tenth of the noise or one count at a time.
        const step = @max(1, scale.noise / 10);
        const end = scale.rest + 4 * scale.touch;
        var level = scale.rest;
        while (level < end) : (level += step) finger.feed(level, 100);
        try finger.expect_events(0, 0);
        finger.feed(level + scale.touch, 10);
        try finger.expect_events(1, 0);
        finger.feed(level, 10);
        try finger.expect_events(1, 1);
        while (level > scale.rest) : (level -= step) finger.feed(level, 20);
        try finger.expect_events(1, 1);
        finger.feed(scale.rest + scale.touch, 10);
        try finger.expect_events(2, 1);
    }
}

test "a held pad stays pressed however long it is held" {
    for ([_]Scale{ discharge, analog }) |scale| {
        var finger: Finger = try .init(scale);
        finger.feed(scale.rest, 100);
        finger.feed(scale.rest + scale.touch, 100_000);
        try finger.expect_events(1, 0);
        finger.feed(scale.rest, 10);
        try finger.expect_events(1, 1);
    }
}

test "a pad touched during start-up recovers when the finger leaves" {
    for ([_]Scale{ discharge, analog }) |scale| {
        var finger: Finger = try .init(scale);
        finger.feed(scale.rest + scale.touch, 1000);
        try finger.expect_events(0, 0);
        finger.feed(scale.rest, 10);
        finger.feed(scale.rest + scale.touch, 10);
        try finger.expect_events(1, 0);
        finger.feed(scale.rest, 10);
        try finger.expect_events(1, 1);
    }
}

test "a single low reading does not move the baseline" {
    for ([_]Scale{ discharge, analog }) |scale| {
        var finger: Finger = try .init(scale);
        finger.feed(scale.rest, 100);
        for (0..10) |_| {
            finger.feed_exactly(0);
            finger.feed(scale.rest, 50);
        }
        try finger.expect_events(0, 0);
    }
}

test "readings at the end of the scale press and release" {
    var finger: Finger = try .init(discharge);
    finger.feed(discharge.rest, 100);
    for (0..10) |_| finger.feed_exactly(std.math.maxInt(u32));
    try finger.expect_events(1, 0);
    finger.feed(discharge.rest, 10);
    try finger.expect_events(1, 1);

    // Saturated from the start, and the longest learning.
    var config = discharge.config;
    config.learn = std.math.maxInt(u16);
    var pad: TouchPad = try .init(config);
    for (0..std.math.maxInt(u16) + 10) |_| try testing.expectEqual(.idle, pad.update(std.math.maxInt(u32)));
    for (0..3) |_| try testing.expectEqual(.idle, pad.update(0));
    for (0..2) |_| _ = pad.update(5000);
    try testing.expectEqual(.pressed, pad.update(5000));
}

test "thresholds and counts that cannot work are rejected" {
    for ([_]Config{
        .{ .press_threshold = 10, .release_threshold = 0 },
        .{ .press_threshold = 10, .release_threshold = 10 },
        .{ .press_threshold = 10, .release_threshold = 5, .consecutive = 0 },
        .{ .press_threshold = 10, .release_threshold = 5, .learn = 0 },
    }) |config| try testing.expectError(error.InvalidConfig, TouchPad.init(config));
}
