//! Make a voice recording easy to understand on a small speaker: take out the rumble
//! and bring quiet and loud speech to the same level.
const std = @import("std");

const rate_hz = 16_000;
/// The level is measured over 20 ms, about two periods of a low voice.
const block_len = rate_hz / 50;
/// Breath on the microphone and the hum of a room are strongest below this. They
/// would take up the range that speech needs, and the speaker is too small to play them.
const corner_hz = 300;
/// The RMS that every block is raised or lowered to.
const target_rms = 8_000;
/// 44 dB. Speech at arm's length reaches the target, and the noise of a quiet room
/// stays far below it.
const max_gain = 160;
/// The most that the gain rises from one block to the next, about 1 dB, so that the
/// noise does not jump up in every pause.
const max_rise = 1.12;
/// The amplifier clips close to full scale, so nothing gets louder than three quarters.
const limit = 24_000;
/// Samples above this are bent toward `limit`, which sounds better than cutting them off.
const knee = 12_000;

/// The lowest and the highest gain in use.
pub const Gain = struct { low: f32, high: f32 };

/// The number of gains that `level` needs for a recording.
pub fn blocks(samples: usize) usize {
    return samples / block_len + @intFromBool(samples % block_len != 0);
}

/// Filter and level a recording at 16 kHz in place. `gains` is work space.
pub fn level(samples: []i16, gains: []f32) Gain {
    if (samples.len == 0) return .{ .low = 1, .high = 1 };
    var sum: i64 = 0;
    for (samples) |sample| sum += sample;
    const mean: f32 = @floatFromInt(@divTrunc(sum, @as(i64, @intCast(samples.len))));

    const used = gains[0..blocks(samples.len)];
    set_gains(samples, mean, used);

    // Filter again instead of storing the first result, which would round it to 16 bits
    // before the gain.
    var filter: HighPass = .{};
    for (samples, 0..) |*sample, i|
        sample.* = @trunc(soften(gain_at(used, i) * filter.next(@as(f32, @floatFromInt(sample.*)) - mean)));
    return .{ .low = std.mem.min(f32, used), .high = std.mem.max(f32, used) };
}

fn set_gains(samples: []const i16, mean: f32, gains: []f32) void {
    var filter: HighPass = .{};
    for (gains, 0..) |*gain, i| {
        const block = samples[i * block_len .. @min((i + 1) * block_len, samples.len)];
        var energy: f32 = 0;
        for (block) |sample| {
            const x = filter.next(@as(f32, @floatFromInt(sample)) - mean);
            energy += x * x;
        }
        const rms = @sqrt(energy / @as(f32, @floatFromInt(block.len)));
        gain.* = if (rms * max_gain <= target_rms) max_gain else target_rms / rms;
    }
    // `gain_at` slides from block to block, so lower the gain one block before a loud
    // one and keep it low one block longer.
    var before = gains[0];
    for (gains, 0..) |*gain, i| {
        const own = gain.*;
        const next = if (i + 1 < gains.len) gains[i + 1] else own;
        const lowest = @min(before, own, next);
        gain.* = if (i == 0) lowest else @min(lowest, gains[i - 1] * max_rise);
        before = own;
    }
}

/// The gain of a block applies to its middle. Between two middles it changes evenly.
fn gain_at(gains: []const f32, sample: usize) f32 {
    if (sample < block_len / 2) return gains[0];
    const from_first = sample - block_len / 2;
    const block = from_first / block_len;
    if (block + 1 >= gains.len) return gains[gains.len - 1];
    const part = @as(f32, @floatFromInt(from_first % block_len)) / block_len;
    return gains[block] + (gains[block + 1] - gains[block]) * part;
}

fn soften(x: f32) f32 {
    const size = @abs(x);
    if (size <= knee) return x;
    const room = limit - knee;
    return std.math.copysign(limit - room * room / (size - knee + room), x);
}

/// Second-order Butterworth, from the bilinear transform.
const HighPass = struct {
    x: [2]f32 = @splat(0),
    y: [2]f32 = @splat(0),

    const w = 2.0 * std.math.pi * corner_hz / @as(comptime_float, rate_hz);
    const alpha = @sin(w) / @sqrt(2.0);
    const b: f32 = (1.0 + @cos(w)) / 2.0 / (1.0 + alpha);
    const a1: f32 = -2.0 * @cos(w) / (1.0 + alpha);
    const a2: f32 = (1.0 - alpha) / (1.0 + alpha);

    fn next(self: *HighPass, x: f32) f32 {
        const y = b * (x - 2 * self.x[0] + self.x[1]) - a1 * self.y[0] - a2 * self.y[1];
        self.x = .{ x, self.x[0] };
        self.y = .{ y, self.y[0] };
        return y;
    }
};

const testing = std.testing;
const second = rate_hz;

fn add_tone(samples: []i16, hz: f32, amplitude: f32) void {
    for (samples, 0..) |*sample, i| {
        const phase = 2 * std.math.pi * hz * @as(f32, @floatFromInt(i % second)) / rate_hz;
        sample.* += @trunc(amplitude * @sin(phase));
    }
}

fn rms_of(samples: []const i16) f32 {
    var energy: f32 = 0;
    for (samples) |sample| energy += @as(f32, @floatFromInt(sample)) * @as(f32, @floatFromInt(sample));
    return @sqrt(energy / @as(f32, @floatFromInt(samples.len)));
}

test "quiet and loud speech come out at the target" {
    var samples: [2 * second]i16 = @splat(500);
    add_tone(samples[0..second], 1000, 100);
    add_tone(samples[second..], 1000, 5000);
    var gains: [blocks(samples.len)]f32 = undefined;
    const gain = level(&samples, &gains);
    try testing.expect(gain.high > 40 * gain.low);
    // The softening takes a little off the crests.
    for ([_][]const i16{ samples[second / 2 .. second - 1000], samples[second + 1000 ..] }) |part|
        try testing.expectApproxEqRel(@as(f32, target_rms), rms_of(part), 0.05);
}

test "a rumble does not turn the speech down" {
    var clean: [second]i16 = @splat(0);
    add_tone(&clean, 1000, 200);
    var samples = clean;
    add_tone(&samples, 40, 2000);
    var gains: [blocks(samples.len)]f32 = undefined;
    _ = level(&clean, &gains);
    _ = level(&samples, &gains);
    try testing.expect(rms_of(samples[1000..]) > 0.8 * rms_of(clean[1000..]));
}

test "the gain is bounded, so that a quiet room stays quiet" {
    var samples: [second]i16 = @splat(0);
    add_tone(&samples, 1000, 6);
    var gains: [blocks(samples.len)]f32 = undefined;
    const gain = level(&samples, &gains);
    try testing.expectEqual(max_gain, gain.low);
    try testing.expectEqual(max_gain, gain.high);
    try testing.expect(rms_of(&samples) < target_rms / 10);
}

test "nothing passes the limit, even at a sudden start" {
    var samples: [second + 7]i16 = @splat(0);
    for (samples[second / 2 ..], 0..) |*sample, i| sample.* = if (i / 8 % 2 == 0) 32767 else -32768;
    var gains: [blocks(samples.len)]f32 = undefined;
    _ = level(&samples, &gains);
    for (samples) |sample| try testing.expect(@abs(sample) <= limit);
}

test "silence stays silent, and any length works" {
    var silence: [block_len + 1]i16 = @splat(-1234);
    var gains: [2]f32 = undefined;
    _ = level(&silence, &gains);
    try testing.expectEqualSlices(i16, &@as([silence.len]i16, @splat(0)), &silence);
    _ = level(silence[0..1], &gains);
    _ = level(&.{}, &.{});
}
