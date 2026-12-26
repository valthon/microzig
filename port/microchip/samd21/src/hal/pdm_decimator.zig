//! Turns a stream of single bits (pulse density modulation) into 16-bit samples: three moving averages
//! of 64 bits in a row, then a high-pass filter. See docs/design/samd21-audio.md.
const std = @import("std");

/// Bits for each sample.
pub const decimation = 64;
pub const words_per_sample = decimation / 32;

const window_words = 6;
const window_bytes = 4 * window_words;
/// What a sample needs of the words before its own.
const history_words = window_words - words_per_sample;
/// Samples that need such words.
const joined_samples = history_words / words_per_sample;

/// What a 1 bit adds, from the oldest bit to the newest. A 0 bit subtracts it. The sum is 64^3 = 2^18,
/// and the last two of the 192 are 0.
const coefficients: [8 * window_bytes]i32 = blk: {
    @setEvalBranchQuota(100_000);
    var response: [8 * window_bytes]i32 = @splat(0);
    response[0] = 1;
    for (0..3) |_| {
        var sums: [response.len]i32 = @splat(0);
        for (&sums, 0..) |*sum, i| {
            for (response[i -| (decimation - 1) .. i + 1]) |term| sum.* += term;
        }
        response = sums;
    }
    break :blk response;
};

/// For each byte of the window in memory, the sums for the 16 values of its high and of its low half.
/// The first received bit is the most significant one of a word, so the bytes of a word are in reverse.
const table: [window_bytes][2][16]i16 = blk: {
    @setEvalBranchQuota(100_000);
    var sums: [window_bytes][2][16]i16 = undefined;
    for (&sums, 0..) |*halves, byte| {
        for (halves, 0..) |*row, half| {
            const first_bit = 8 * (byte ^ 3) + 4 * half;
            for (row, 0..) |*sum, value| {
                sum.* = 0;
                for (coefficients[first_bit..][0..4], 0..) |coefficient, bit| {
                    sum.* += if (value << bit & 0b1000 != 0) coefficient else -coefficient;
                }
            }
        }
    }
    break :blk sums;
};

/// Between -2^18 for zeros and 2^18 for ones.
fn filter(window: *const [window_words]u32) i32 {
    const bytes: *const [window_bytes]u8 = @ptrCast(window);
    var total: i32 = 0;
    for (bytes, &table) |byte, *halves| {
        total += halves[0][byte >> 4];
        total += halves[1][byte & 0xf];
    }
    return total;
}

/// The state between two blocks of one stream.
pub const Decimator = struct {
    /// The end of the block before.
    history: [history_words]u32 = @splat(0),
    /// The average of the filter's output, times 2^`average_shift`.
    average: i32 = 0,

    /// The corner of the high-pass is at rate / (2 pi 2^7), 21 Hz for 17 kHz.
    const average_shift = 7;

    /// Two words for each sample, first received bit most significant. If they do not follow the words of
    /// the last call, the first two samples are wrong.
    pub fn decimate(self: *Decimator, words: []const u32, samples: []i16) void {
        std.debug.assert(words.len == words_per_sample * samples.len and samples.len >= joined_samples);
        const joined = self.history ++ words[0..history_words].*;
        for (samples, 0..) |*sample, i| {
            const first = words_per_sample * i;
            const window = if (i < joined_samples) joined[first..][0..window_words] else words[first - history_words ..][0..window_words];
            // Rounds, and makes a stream of ones full scale.
            sample.* = std.math.lossyCast(i16, (self.remove_offset(filter(window)) + 4) >> 3);
        }
        self.history = words[words.len - history_words ..][0..history_words].*;
    }

    fn remove_offset(self: *Decimator, value: i32) i32 {
        const difference = value - (self.average >> average_shift);
        self.average += difference;
        return difference;
    }
};

const testing = std.testing;

test "each table entry is the sum of its coefficients" {
    // The number of ways to write n as a sum of three numbers from 0 to 63, by inclusion and exclusion.
    const count_ways = struct {
        fn pairs(n: i32) i32 {
            return if (n < 0) 0 else @divExact((n + 1) * (n + 2), 2);
        }
        fn of(n: i32) i32 {
            return pairs(n) - 3 * pairs(n - 64) + 3 * pairs(n - 128) - pairs(n - 192);
        }
    }.of;
    var total: i32 = 0;
    for (0..192) |bit| total += count_ways(@intCast(bit));
    try testing.expectEqual(1 << 18, total);

    for (0..48) |nibble| {
        const first_received = nibble / 8 * 4 + 3 - nibble % 8 / 2;
        for (0..16) |value| {
            var sum: i32 = 0;
            for (0..4) |bit| {
                const way = count_ways(@intCast(4 * nibble + bit));
                sum += if (value >> @intCast(3 - bit) & 1 == 1) way else -way;
            }
            try testing.expectEqual(sum, table[first_received][nibble % 2][value]);
        }
    }
}

test "a stream of equal bits is full scale before the high-pass" {
    try testing.expectEqual(1 << 18, filter(&@splat(0xffff_ffff)));
    try testing.expectEqual(-(1 << 18), filter(&@splat(0)));
    try testing.expectEqual(0, filter(&@splat(0x5555_5555)));
}

test "samples are rounded" {
    var random: std.Random.DefaultPrng = .init(2);
    for (0..100) |_| {
        var window: [window_words]u32 = undefined;
        for (&window) |*word| word.* = random.random().int(u32);
        var decimator: Decimator = .{ .history = window[0..history_words].* };
        var samples: [joined_samples]i16 = undefined;
        decimator.decimate(&(window[history_words..].* ++ window[0..words_per_sample].*), &samples);
        const exact = @as(f64, @floatFromInt(filter(&window))) / 8;
        try testing.expectApproxEqAbs(exact, @as(f64, @floatFromInt(samples[0])), 0.5);
    }
}

test "an offset fades out" {
    for ([_]u32{ 0xffff_ffff, 0, 0xffff_ff00 }) |word| {
        var decimator: Decimator = .{ .history = @splat(word) };
        const words: [512]u32 = @splat(word);
        var samples: [256]i16 = undefined;
        decimator.decimate(&words, &samples);
        const start: i32 = switch (word) {
            0xffff_ffff => 32767,
            0 => -32768,
            else => 16384,
        };
        try testing.expectApproxEqAbs(@as(f64, @floatFromInt(start)), @as(f64, @floatFromInt(samples[0])), 1);
        // One time constant, 128 samples.
        const faded = @as(f64, @floatFromInt(start)) * @exp(-1.0);
        try testing.expectApproxEqAbs(faded, @as(f64, @floatFromInt(samples[128])), @abs(faded) * 0.01);
        for (0..10) |_| decimator.decimate(&words, &samples);
        for (samples) |sample| try testing.expect(@abs(sample) <= 1);
    }
}

test "samples do not depend on where the stream is divided" {
    var random: std.Random.DefaultPrng = .init(1);
    var words: [2 * 64]u32 = undefined;
    for (&words) |*word| word.* = random.random().int(u32);

    var whole: Decimator = .{};
    var expected: [64]i16 = undefined;
    whole.decimate(&words, &expected);
    for (joined_samples..64 - joined_samples + 1) |split| {
        var decimator: Decimator = .{};
        var samples: [64]i16 = undefined;
        decimator.decimate(words[0 .. 2 * split], samples[0..split]);
        decimator.decimate(words[2 * split ..], samples[split..]);
        try testing.expectEqualSlices(i16, &expected, &samples);
    }
}

/// A second-order sigma-delta modulator, as a microphone has one.
const Modulator = struct {
    first: f64 = 0,
    second: f64 = 0,
    bit: u64 = 0,
    /// In cycles for each bit.
    frequency: f64,
    amplitude: f64,

    fn next_word(modulator: *Modulator) u32 {
        var word: u32 = 0;
        for (0..32) |_| {
            const phase = 2 * std.math.pi * modulator.frequency * @as(f64, @floatFromInt(modulator.bit));
            const input = modulator.amplitude * @sin(phase);
            const output: f64 = if (modulator.second >= 0) 1 else -1;
            modulator.first += 0.5 * (input - output);
            modulator.second += 0.5 * (modulator.first - output);
            word = word << 1 | @intFromBool(output > 0);
            modulator.bit += 1;
        }
        return word;
    }
};

const Measured = struct {
    /// Of the tone, in units of full scale.
    amplitude: f64,
    /// Signal to everything else from 0 Hz to half of the rate, in dB.
    ratio: f64,
};

fn measure_tone(cycles: comptime_int, amplitude: f64) Measured {
    const length = 4096;
    var modulator: Modulator = .{
        .frequency = @as(f64, cycles) / (length * decimation),
        .amplitude = amplitude,
    };
    var decimator: Decimator = .{};
    var samples: [256]i16 = undefined;
    var energy: f64 = 0;
    var parts: [2]f64 = @splat(0);
    // The first 8 blocks are for the high-pass.
    for (0..8 + length / samples.len) |block| {
        var words: [2 * samples.len]u32 = undefined;
        for (&words) |*word| word.* = modulator.next_word();
        decimator.decimate(&words, &samples);
        if (block < 8) continue;
        for (samples, block * samples.len..) |sample, i| {
            const value = @as(f64, @floatFromInt(sample)) / 32768;
            // The tone has a whole number of cycles in the measured samples.
            const phase = 2 * std.math.pi * @as(f64, @floatFromInt(i * cycles % length)) / length;
            energy += value * value / length;
            parts[0] += value * @sin(phase) * 2 / length;
            parts[1] += value * @cos(phase) * 2 / length;
        }
    }
    const tone = (parts[0] * parts[0] + parts[1] * parts[1]) / 2;
    return .{ .amplitude = @sqrt(2 * tone), .ratio = 10 * @log10(tone / (energy - tone)) };
}

test "tones of a sigma-delta modulator" {
    // 1 kHz at the rate of 17 kHz. The noise does not depend on the level.
    for ([_]struct { f64, f64 }{ .{ 0.5, 72 }, .{ 0.05, 52 }, .{ 0.005, 30 } }) |case| {
        const amplitude, const least_ratio = case;
        const tone = measure_tone(241, amplitude);
        try testing.expectApproxEqRel(amplitude, tone.amplitude, 0.03);
        try testing.expect(tone.ratio > least_ratio);
    }
    // 6 kHz comes out about 5.5 dB lower.
    try testing.expectApproxEqAbs(0.5 * 0.53, measure_tone(1442, 0.5).amplitude, 0.01);
    // A tone at the rate less 1 kHz must not come back at 1 kHz.
    try testing.expect(measure_tone(4096 - 241, 0.5).amplitude < 0.0002);
}
