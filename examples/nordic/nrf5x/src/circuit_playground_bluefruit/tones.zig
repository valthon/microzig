//! Turn notes into 16-bit samples of a sine.
const std = @import("std");

pub const Note = struct {
    /// Zero is a rest.
    hz: u16,
    ms: u16,
};

/// Every note rises from zero and falls back to it, so that none of them starts
/// or ends with a click.
pub fn Player(comptime rate_hz: u32) type {
    return struct {
        const Self = @This();
        const ramp = rate_hz / 200;

        notes: []const Note,
        amplitude: i16,
        /// Samples of the first note already given out.
        position: u32 = 0,
        /// 2^32 is one period.
        phase: u32 = 0,

        /// Fill `out` and return how much of it is used. Less than all of it means
        /// the notes are over.
        pub fn fill(player: *Self, out: []i16) usize {
            for (out, 0..) |*sample, i| sample.* = player.next() orelse return i;
            return out.len;
        }

        fn next(player: *Self) ?i16 {
            while (player.notes.len != 0 and player.position == length(player.notes[0])) {
                player.notes = player.notes[1..];
                player.position = 0;
                player.phase = 0;
            }
            if (player.notes.len == 0) return null;
            const note = player.notes[0];
            const envelope = @min(player.position, length(note) - 1 - player.position, ramp);
            const loud = @divTrunc(@as(i32, player.amplitude) * @as(i32, @intCast(envelope)), ramp);
            const sample: i16 = @intCast((loud * sine(player.phase)) >> 15);
            player.position += 1;
            player.phase +%= @intCast((@as(u64, note.hz) << 32) / rate_hz);
            return sample;
        }

        fn length(note: Note) u32 {
            return @as(u32, note.ms) * rate_hz / 1000;
        }
    };
}

const table_bits = 8;
/// One more than a period, so that interpolation needs no wrap.
const table: [(1 << table_bits) + 1]i16 = blk: {
    @setEvalBranchQuota(10_000);
    var values: [(1 << table_bits) + 1]i16 = undefined;
    for (&values, 0..) |*value, i|
        value.* = @round(32767.0 * @sin(2.0 * std.math.pi * @as(f64, i) / (1 << table_bits)));
    break :blk values;
};

/// The sine of `phase`, where 2^32 is one period, times 32767. It interpolates a
/// table, which costs little without an FPU.
pub fn sine(phase: u32) i32 {
    const index = phase >> (32 - table_bits);
    const fraction: i32 = @intCast(phase >> (32 - table_bits - 15) & 0x7fff);
    const from: i32 = table[index];
    const to: i32 = table[index + 1];
    return from + (((to - from) * fraction) >> 15);
}

const testing = std.testing;
const tone_detector = @import("tone_detector.zig");

test "the notes have their length, start and end at zero and stay within the amplitude" {
    const notes = [_]Note{ .{ .hz = 440, .ms = 100 }, .{ .hz = 0, .ms = 50 }, .{ .hz = 880, .ms = 100 } };
    var player: Player(16_000) = .{ .notes = &notes, .amplitude = 8000 };
    var samples: [5000]i16 = undefined;
    // An odd chunk must not matter.
    var count: usize = 0;
    while (true) {
        const taken = player.fill(samples[count..][0..77]);
        count += taken;
        if (taken < 77) break;
    }
    try testing.expectEqual(4000, count);
    for ([_]usize{ 0, 1599, 1600, 2000, 2399, 2400, 3999 }) |i| try testing.expectEqual(0, samples[i]);
    const loudest = std.mem.max(i16, samples[0..count]);
    try testing.expect(loudest > 7900 and loudest <= 8000);
    for (samples[1..count], samples[0 .. count - 1]) |b, a|
        try testing.expect(@abs(@as(i32, b) - a) < 8000 * 7 * 880 / 16_000);
}

test "a note has its frequency and amplitude, without a trace of the other tone" {
    var player: Player(16_000) = .{ .notes = &.{.{ .hz = 1800, .ms = 200 }}, .amplitude = 8000 };
    var samples: [3200]i16 = undefined;
    try testing.expectEqual(samples.len, player.fill(&samples));
    var right: tone_detector.Tone = .init(1800, 16_000, 2048);
    var wrong: tone_detector.Tone = .init(2600, 16_000, 2048);
    for (samples[500..][0..2048]) |sample| {
        right.add(sample);
        wrong.add(sample);
    }
    try testing.expectApproxEqRel(8000, right.amplitude(), 0.01);
    try testing.expect(wrong.amplitude() < 8);
}

test "no notes give no samples" {
    var player: Player(16_000) = .{ .notes = &.{}, .amplitude = 8000 };
    var samples: [4]i16 = undefined;
    try testing.expectEqual(0, player.fill(&samples));
}
