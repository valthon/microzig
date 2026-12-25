//! Measure how much of one frequency a recording holds, and decide whether a
//! tone was heard.
const std = @import("std");
const tones = @import("tones.zig");

/// Goertzel's algorithm over a Hann window. The window keeps loud sounds at other
/// frequencies, and an offset, out of the result.
pub const Tone = struct {
    coefficient: f32,
    /// 2^32 is the whole window.
    window_step: u32,
    length: u32,
    count: u32 = 0,
    s1: f32 = 0,
    s2: f32 = 0,

    /// `length` samples will be added.
    pub fn init(hz: f32, rate_hz: f32, length: u32) Tone {
        return .{
            .coefficient = 2 * @cos(2 * std.math.pi * hz / rate_hz),
            .window_step = @intCast((1 << 32) / @as(u64, length)),
            .length = length,
        };
    }

    pub fn add(tone: *Tone, sample: i16) void {
        std.debug.assert(tone.count < tone.length);
        // The cosine is a quarter of a period ahead of the sine.
        const cosine = tones.sine(tone.window_step *% tone.count +% (1 << 30));
        const windowed = (32768 - cosine) * sample;
        const s0 = @as(f32, @floatFromInt(windowed)) * (1.0 / 65536.0) + tone.coefficient * tone.s1 - tone.s2;
        tone.s2 = tone.s1;
        tone.s1 = s0;
        tone.count += 1;
    }

    /// The amplitude of a sine at the frequency, in units of the samples.
    pub fn amplitude(tone: Tone) f32 {
        std.debug.assert(tone.count == tone.length);
        const power = tone.s1 * tone.s1 + tone.s2 * tone.s2 - tone.coefficient * tone.s1 * tone.s2;
        // The window halves the sum, and a sine puts half of its amplitude here.
        return 4 * @sqrt(@max(power, 0)) / @as(f32, @floatFromInt(tone.length));
    }
};

/// How far a tone stands out from silence and from the frequency not played.
const heard_ratio = 4;
/// Below this many counts there is nothing to compare, as with a dead microphone.
const lowest_amplitude = 8;

/// Whether a recording holds the tone played and not the other one.
/// `silence` is the amplitude at the tone's frequency while nothing plays.
pub fn is_heard(played: f32, other: f32, silence: f32) bool {
    return played >= lowest_amplitude and played >= heard_ratio * other and played >= heard_ratio * silence;
}

const testing = std.testing;
const rate = 32e6 / 31.0 / 64.0;

fn measure(hz: f32, comptime length: u32, samples: *const [length]i16) f32 {
    var tone: Tone = .init(hz, rate, length);
    for (samples) |sample| tone.add(sample);
    return tone.amplitude();
}

fn record(buffer: []i16, hz: f64, amplitude: f64, offset: f64, noise: f64) void {
    var prng: std.Random.DefaultPrng = .init(1);
    for (buffer, 0..) |*sample, i| {
        const random = noise * (2 * prng.random().float(f64) - 1);
        sample.* = @round(offset + random + amplitude * @sin(2 * std.math.pi * hz * @as(f64, @floatFromInt(i)) / rate));
    }
}

test "a tone in noise with an offset has its amplitude at its own frequency only" {
    var samples: [2048]i16 = undefined;
    record(&samples, 1800, 300, 1200, 100);
    try testing.expectApproxEqAbs(300, measure(1800, 2048, &samples), 10);
    try testing.expect(measure(2600, 2048, &samples) < 15);
    try testing.expect(is_heard(measure(1800, 2048, &samples), measure(2600, 2048, &samples), 10));
    try testing.expect(!is_heard(measure(2600, 2048, &samples), measure(1800, 2048, &samples), 10));
}

test "noise alone is not a tone" {
    var samples: [2048]i16 = undefined;
    record(&samples, 0, 0, 0, 100);
    const noise = measure(1800, 2048, &samples);
    try testing.expect(noise < 15);
    try testing.expect(!is_heard(noise, measure(2600, 2048, &samples), noise));
}

// The window does not hide a jump inside the recording. A microphone that starts
// up from one end of the range to the other makes one, so record it only after
// it has settled.
test "a jump across the range drowns a tone when it is taken for silence" {
    var samples: [2048]i16 = undefined;
    @memset(samples[0..800], -29149);
    @memset(samples[800..], 32767);
    const first = measure(1800, 2048, &samples);
    const second = measure(2600, 2048, &samples);
    // A step holds the less of a frequency the higher it is.
    try testing.expectApproxEqAbs(2600.0 / 1800.0, first / second, 0.1);

    record(&samples, 1800, 300, 0, 20);
    const played = measure(1800, 2048, &samples);
    const other = measure(2600, 2048, &samples);
    try testing.expect(!is_heard(played, other, first));
    record(&samples, 0, 0, 0, 20);
    try testing.expect(is_heard(played, other, measure(1800, 2048, &samples)));
}

test "a dead microphone hears nothing, and a tone that was there before does not count" {
    try testing.expect(!is_heard(0, 0, 0));
    try testing.expect(!is_heard(300, 5, 300));
    try testing.expect(is_heard(300, 5, 5));
}
