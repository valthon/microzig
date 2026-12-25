//! Judge what the audio output played after its interrupt handed over a buffer
//! late. The levels of the buffers are such that the one that should follow and
//! the one the hardware would repeat differ.
const std = @import("std");

pub const Outcome = enum {
    /// The new buffer was played.
    new,
    /// The driver saw that it was late and started again.
    resync,
    /// The old buffer was played again and the driver did not notice.
    stale,
    unclear,
};

/// The level of buffer number `index`. The two PWM sequences take turns, so the
/// buffer before this one in the same sequence is `index - 2`.
pub fn is_high(index: u32) bool {
    return index / 2 % 2 == 1;
}

/// `high_percent` is the share of time the pin was high.
pub fn judge(resynced: bool, expected_high: bool, high_percent: u32) Outcome {
    if (resynced) return .resync;
    const high = if (high_percent >= 60) true else if (high_percent <= 40) false else return .unclear;
    return if (high == expected_high) .new else .stale;
}

/// The PWM period in ticks of 16 MHz.
pub const pwm_period = 250;
/// Each sample of the pin is this much further into the PWM period than the one
/// before, so that together they see all of it.
const sample_step = 7;

/// When to sample the pin after the sample planned for `previous`. A loop that has
/// missed some of these times skips them: sampling as fast as it can could fall in
/// step with the PWM and see only one part of its period.
pub fn next_sample(previous: u32, now: u32) u32 {
    const interval = pwm_period + sample_step;
    return previous +% ((now -% previous) / interval + 1) * interval;
}

const testing = std.testing;

test "each buffer differs from the one before it in the same sequence" {
    for (2..20) |index| try testing.expect(is_high(@intCast(index)) != is_high(@intCast(index - 2)));
}

test "the level tells a new buffer from an old one" {
    try testing.expectEqual(.new, judge(false, true, 74));
    try testing.expectEqual(.new, judge(false, false, 26));
    try testing.expectEqual(.stale, judge(false, true, 26));
    try testing.expectEqual(.stale, judge(false, false, 74));
    try testing.expectEqual(.unclear, judge(false, false, 50));
}

/// The high share in percent that samples of the pin show during 3 ms, if one takes
/// `read_ticks` and the wait for its time looks at the clock every `poll_ticks`.
fn sampled_percent(read_ticks: u32, poll_ticks: u32, duty_percent: u32) u32 {
    var now: u32 = 0;
    var planned: u32 = 0;
    var high: u32 = 0;
    var reads: u32 = 0;
    while (now < 48_000) : (reads += 1) {
        planned = next_sample(planned, now);
        while (now < planned) now += poll_ticks;
        high += @intFromBool(now % pwm_period < pwm_period * duty_percent / 100);
        now += read_ticks;
    }
    return high * 100 / reads;
}

test "samples of the pin give its level at any speed of the loop" {
    for (1..1000) |read_ticks| {
        for (1..20) |poll_ticks| {
            const low = sampled_percent(@intCast(read_ticks), @intCast(poll_ticks), 26);
            const high = sampled_percent(@intCast(read_ticks), @intCast(poll_ticks), 74);
            try testing.expectEqual(.new, judge(false, false, low));
            try testing.expectEqual(.new, judge(false, true, high));
        }
    }
}

test "after a resynchronization the level says nothing" {
    for ([_]u32{ 0, 26, 74 }) |percent| try testing.expectEqual(.resync, judge(true, true, percent));
}
