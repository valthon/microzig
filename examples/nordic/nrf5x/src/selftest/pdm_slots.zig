//! Find which slot of an interleaved stereo PDM capture carries a microphone,
//! without a loudness threshold.
//!
//! The microphone's own noise is enough. SPK0415HM4H-B rev E §2 gives a typical
//! sensitivity of -26 dBFS at 94 dB SPL and an SNR of 61 dB(A), so its noise is
//! near -87 dBFS(A). In 16 bits that is about 1 count RMS, or 1.5 counts after
//! the PDM's typical default gain of 3.2 dB (nRF52840 PS v1.11 §6.15,
//! electrical specification).
//!
//! The empty slot reads a data line held at one level. The decimation filter
//! can still be settling towards that level, which looks like a large swing.
//! Noise goes both up and down, so count reversals of direction instead of
//! comparing the swing with a limit. A settled slot may still move by its last
//! bit, and a reversal has to exceed that.
//!
//! The capture must be settled. The output removes DC with one pole of about
//! 4096 samples, 254 ms at 16.1 kHz, and until it has, a microphone can sit at
//! full scale without any noise. The pole is a measurement; nRF52840 PS v1.11
//! §6.15 does not give it.
const std = @import("std");

pub const Slot = enum { left, right };

pub const Activity = struct {
    lowest: i16,
    highest: i16,
    /// How often the signal turned round by more than `last_bit_swing`.
    reversals: u32,
    /// Buffers without a reversal.
    steady_buffers: u32,

    pub fn swing(self: Activity) u32 {
        return @intCast(@as(i32, self.highest) - self.lowest);
    }
};

/// A slot that moves by one count to either side of its level swings this far.
const last_bit_swing = 2;

/// Buffers must be consecutive, and each must start with a left sample.
pub fn measure(comptime len: usize, buffers: []const [len]i16, slot: Slot) Activity {
    comptime std.debug.assert(len != 0 and len % 2 == 0);
    const first: usize = @backingInt(slot);
    // The lowest and the highest sample since the last reversal.
    var low: i32 = buffers[0][first];
    var high = low;
    var direction: enum { unknown, up, down } = .unknown;
    var result: Activity = .{
        .lowest = buffers[0][first],
        .highest = buffers[0][first],
        .reversals = 0,
        .steady_buffers = 0,
    };
    for (buffers) |*buffer| {
        const reversals_before = result.reversals;
        var i = first;
        while (i < len) : (i += 2) {
            const sample = buffer[i];
            low = @min(low, sample);
            high = @max(high, sample);
            if (direction != .down and high - sample > last_bit_swing) {
                if (direction == .up) result.reversals += 1;
                direction = .down;
                low = sample;
            } else if (direction != .up and sample - low > last_bit_swing) {
                if (direction == .down) result.reversals += 1;
                direction = .up;
                high = sample;
            }
            result.lowest = @min(result.lowest, sample);
            result.highest = @max(result.highest, sample);
        }
        if (result.reversals == reversals_before) result.steady_buffers += 1;
    }
    return result;
}

/// The microphone's slot varies in every buffer, and the other slot never does.
/// Null means that the capture does not identify one microphone.
pub fn microphone(left: Activity, right: Activity) ?Slot {
    if (left.steady_buffers == 0 and right.reversals == 0) return .left;
    if (right.steady_buffers == 0 and left.reversals == 0) return .right;
    return null;
}

/// Far below a tone or the noise of a room, and reached from full scale within
/// seven time constants of the output's pole.
const settled_mean = 32;

/// Whether both slots have lost their DC offset in every buffer.
pub fn is_settled(comptime len: usize, buffers: []const [len]i16) bool {
    comptime std.debug.assert(len != 0 and len % 2 == 0);
    for (buffers) |*buffer| {
        var sums: [2]i32 = @splat(0);
        for (buffer, 0..) |sample, i| sums[i % 2] += sample;
        for (sums) |sum| {
            if (@abs(sum) > settled_mean * len / 2) return false;
        }
    }
    return true;
}

const Capture = struct {
    const len = 1024;
    const frames = buffer_count * len / 2;
    const buffer_count = 4;

    buffers: [buffer_count][len]i16 = @splat(@splat(-32768)),

    fn sample(self: *Capture, slot: Slot, frame: usize) *i16 {
        const i = 2 * frame + @backingInt(slot);
        return &self.buffers[i / len][i % len];
    }

    fn add_noise(self: *Capture, slot: Slot, offset: f32, rms: f32) void {
        var prng: std.Random.DefaultPrng = .init(1);
        const random = prng.random();
        for (0..frames) |frame|
            self.sample(slot, frame).* = @intFromFloat(@round(offset + rms * random.floatNorm(f32)));
    }

    /// The output's step response: `level`, `elapsed` frames before the capture.
    fn add_decay(self: *Capture, slot: Slot, level: f32, elapsed: f32) void {
        for (0..frames) |frame|
            self.sample(slot, frame).* = @intFromFloat(@round(level * @exp(-(elapsed + @as(f32, @floatFromInt(frame))) / 4096)));
    }

    fn find(self: *const Capture) ?Slot {
        return microphone(measure(len, &self.buffers, .left), measure(len, &self.buffers, .right));
    }
};

test "a microphone in a silent room is found by its own noise" {
    for ([_]Slot{ .left, .right }) |slot| {
        var capture: Capture = .{};
        // -4% of full scale is the microphone's typical DC output.
        capture.add_noise(slot, -1310, 1.5);
        try std.testing.expect(measure(Capture.len, &capture.buffers, slot).swing() < 20);
        try std.testing.expectEqual(slot, capture.find());
    }
}

test "a filter still settling in the empty slot does not hide the microphone" {
    var capture: Capture = .{};
    capture.add_noise(.left, -1310, 1.5);
    for (0..Capture.frames) |frame| {
        const decay = @exp(-@as(f32, @floatFromInt(frame)) / 300);
        capture.sample(.right, frame).* = @intFromFloat(@round(-32768 + 3600 * decay));
    }
    try std.testing.expectEqual(.left, capture.find());
}

test "a settled empty slot that toggles by one count does not hide the microphone" {
    for ([_]Slot{ .left, .right }) |slot| {
        const empty: Slot = if (slot == .left) .right else .left;
        for ([_]i16{ 0, 1 }) |toggle| {
            var capture: Capture = .{};
            capture.add_noise(slot, 0, 1.5);
            // The last bit can go either way from the level that the filter reached.
            for (0..Capture.frames) |frame|
                capture.sample(empty, frame).* = toggle * ([_]i16{ 0, 1, 0, -1 })[frame % 4];
            try std.testing.expectEqual(slot, capture.find());
        }
    }
}

// The empty slot decays from the level of the held line. The microphone does the
// same until it wakes up, and then overshoots to full scale.
test "a capture of the startup is not settled and shows no microphone" {
    var capture: Capture = .{};
    capture.add_decay(.left, -29149, 0);
    capture.add_decay(.right, -29149, 0);
    try std.testing.expectEqual(null, capture.find());
    for (10..Capture.frames) |frame| capture.sample(.left, frame).* = 32767;
    try std.testing.expectEqual(null, capture.find());
    try std.testing.expect(!is_settled(Capture.len, &capture.buffers));
}

test "a capture is settled once the offsets of both slots are gone" {
    var capture: Capture = .{};
    capture.add_noise(.left, 0, 20);
    capture.add_decay(.right, -29149, 4 * 4096);
    try std.testing.expect(!is_settled(Capture.len, &capture.buffers));
    capture.add_decay(.right, -29149, 7 * 4096);
    try std.testing.expect(is_settled(Capture.len, &capture.buffers));
    try std.testing.expectEqual(.left, capture.find());
    capture.add_noise(.left, 200, 20);
    try std.testing.expect(!is_settled(Capture.len, &capture.buffers));
}

test "two empty slots that toggle by one count hold no microphone" {
    var capture: Capture = .{};
    for (0..Capture.frames) |frame| {
        capture.sample(.left, frame).* = @intCast(frame % 2);
        capture.sample(.right, frame).* = -@as(i16, @intCast(frame / 3 % 2));
    }
    try std.testing.expectEqual(null, capture.find());
}

test "two constant slots hold no microphone" {
    var capture: Capture = .{};
    try std.testing.expectEqual(null, capture.find());

    // A line that changes level once is not a microphone either.
    for (100..Capture.frames) |frame| capture.sample(.left, frame).* = 1000;
    try std.testing.expectEqual(null, capture.find());
}

test "a microphone that falls silent during the capture is not accepted" {
    var capture: Capture = .{};
    capture.add_noise(.left, 0, 200);
    @memset(&capture.buffers[Capture.buffer_count - 1], -32768);
    try std.testing.expectEqual(null, capture.find());
}

test "two varying slots do not identify the microphone" {
    var capture: Capture = .{};
    capture.add_noise(.left, 0, 200);
    capture.add_noise(.right, 0, 1.5);
    try std.testing.expectEqual(null, capture.find());
}
