//! The NEC infrared remote-control protocol, without any hardware access. The timings come from
//! docs/design/samd21-infrared.md.
//!
//! A frame is a header, 32 bits with the lowest first, and a stop mark. The bits are an address, a command, and
//! their complements. Repeat frames are not supported.
const std = @import("std");

pub const Frame = struct {
    /// An address below 256 is sent with its complement. A larger one takes the place of both.
    address: u16,
    command: u8,
};

/// The time that all others are multiples of.
pub const unit_ns = 562_500;
const header_mark_units = 16;
const header_space_units = 8;
/// A mark of one unit, and a space.
const zero_units = 2;
const one_units = 4;
const stop_units = 1;
/// The command and its complement have eight ones together. The address can have ones only.
pub const max_units = header_mark_units + header_space_units + (16 + 8) * one_units + 8 * zero_units + stop_units;

/// Writes one entry for each unit, true for carrier, and returns their number. The last one is a mark, so
/// the sender must turn the carrier off after it. Frames begin at least 108 ms apart.
pub fn encode(frame: Frame, units: *[max_units]bool) usize {
    var used: usize = 0;
    append(units, &used, header_mark_units, header_space_units);
    const bits = to_bits(frame);
    for (0..32) |i| {
        const one = bits >> @intCast(i) & 1 != 0;
        append(units, &used, 1, if (one) one_units - 1 else zero_units - 1);
    }
    append(units, &used, stop_units, 0);
    return used;
}

fn append(units: *[max_units]bool, used: *usize, mark: usize, space: usize) void {
    @memset(units[used.*..][0..mark], true);
    @memset(units[used.* + mark ..][0..space], false);
    used.* += mark + space;
}

fn to_bits(frame: Frame) u32 {
    const low: u8 = @truncate(frame.address);
    const high: u8 = if (frame.address < 256) ~low else @intCast(frame.address >> 8);
    return std.mem.readInt(u32, &.{ low, high, frame.command, ~frame.command }, .little);
}

/// Takes the times from a receiver, one mark after another.
pub const Decoder = struct {
    /// Null while it waits for a header.
    received: ?u5 = null,
    bits: u32 = 0,

    pub const init: Decoder = .{};
    pub const Result = Frame;

    /// `period_us` runs from the start of a mark, which lasted `mark_us`, to the start of the next one.
    /// Returns a frame with its last bit, which is at the start of the stop mark. An address whose high byte
    /// is the complement of the low one comes back as the low byte alone.
    pub fn feed(decoder: *Decoder, mark_us: u32, period_us: u32) ?Frame {
        if (is_header(mark_us, period_us)) {
            decoder.* = .{ .received = 0 };
            return null;
        }
        const received = decoder.received orelse return null;
        // Receiver modules stretch a mark at the cost of the space after it, so only the period counts.
        const bit: u32 = if (is_near(period_us, zero_units)) 0 else if (is_near(period_us, one_units)) 1 else {
            decoder.reset();
            return null;
        };
        decoder.bits |= bit << received;
        if (received < 31) {
            decoder.received = received + 1;
            return null;
        }
        defer decoder.reset();
        return from_bits(decoder.bits);
    }

    /// For a time that could not be measured.
    pub fn reset(decoder: *Decoder) void {
        decoder.* = .init;
    }

    /// A header has come, and not yet all bits.
    pub fn is_receiving(decoder: Decoder) bool {
        return decoder.received != null;
    }
};

fn from_bits(bits: u32) ?Frame {
    var bytes: [4]u8 = undefined;
    std.mem.writeInt(u32, &bytes, bits, .little);
    const low, const high, const command, const check = bytes;
    if (check != ~command) return null;
    return .{
        .address = if (high == ~low) low else @as(u16, high) << 8 | low,
        .command = command,
    };
}

/// A repeat frame has half the space, so it is no header.
fn is_header(mark_us: u32, period_us: u32) bool {
    return is_near(period_us, header_mark_units + header_space_units) and
        is_near(mark_us, header_mark_units) and is_near(period_us -| mark_us, header_space_units);
}

/// Within 20 %, for the clocks of both sides.
fn is_near(us: u32, comptime units: u32) bool {
    const nominal_us = units * unit_ns / 1_000;
    return us >= nominal_us * 4 / 5 and us <= nominal_us * 6 / 5;
}

const testing = std.testing;

const Interval = struct { mark_us: u32, period_us: u32 };

/// What a receiver measures of the units. `stretch_us` is added to each mark.
fn intervals_of(units: []const bool, stretch_us: u32, intervals: *[33]Interval) []Interval {
    var count: usize = 0;
    var start: usize = 0;
    while (true) {
        const mark = std.mem.findScalarPos(bool, units, start, false) orelse return intervals[0..count];
        const next = std.mem.findScalarPos(bool, units, mark, true).?;
        intervals[count] = .{
            .mark_us = @intCast((mark - start) * unit_ns / 1_000 + stretch_us),
            .period_us = @intCast((next - start) * unit_ns / 1_000),
        };
        count += 1;
        start = next;
    }
}

fn feed_all(decoder: *Decoder, intervals: []const Interval) !?Frame {
    for (intervals, 1..) |interval, i| {
        const frame = decoder.feed(interval.mark_us, interval.period_us) orelse continue;
        try testing.expectEqual(intervals.len, i);
        return frame;
    }
    return null;
}

fn expect_round_trip(frame: Frame, expected: Frame) !void {
    var units: [max_units]bool = undefined;
    var storage: [33]Interval = undefined;
    const intervals = intervals_of(units[0..encode(frame, &units)], 0, &storage);
    try testing.expectEqual(33, intervals.len);
    var decoder: Decoder = .init;
    try testing.expectEqual(expected, try feed_all(&decoder, intervals));
    try testing.expect(!decoder.is_receiving());
}

const example: Frame = .{ .address = 0x04, .command = 0x1a };

/// The intervals of `example`.
fn example_intervals(storage: *[33]Interval) []Interval {
    var units: [max_units]bool = undefined;
    return intervals_of(units[0..encode(example, &units)], 0, storage);
}

test "units of a frame" {
    var units: [max_units]bool = undefined;
    // Address 0x01, its complement 0xfe, command 0x00 and its complement 0xff.
    const used = encode(.{ .address = 0x01, .command = 0x00 }, &units);
    var expected: [max_units]bool = undefined;
    var length: usize = 0;
    for ([_][]const u8{
        "################--------",
        "#---#-#-#-#-#-#-#-",
        "#-#---#---#---#---#---#---#---",
        "#-#-#-#-#-#-#-#-",
        "#---#---#---#---#---#---#---#---",
        "#",
    }) |part| {
        for (part) |character| {
            expected[length] = character == '#';
            length += 1;
        }
    }
    try testing.expectEqualSlices(bool, expected[0..length], units[0..used]);
}

test "the longest frame fills the buffer" {
    var units: [max_units]bool = undefined;
    try testing.expectEqual(137, max_units);
    try testing.expectEqual(max_units, encode(.{ .address = 0xffff, .command = 0x55 }, &units));
}

test "every address" {
    for (0..0x1_0000) |i| {
        const address: u16 = @intCast(i);
        const low: u8 = @truncate(address);
        const ambiguous = address >> 8 == ~low;
        try expect_round_trip(
            .{ .address = address, .command = 0xa5 },
            .{ .address = if (ambiguous) low else address, .command = 0xa5 },
        );
    }
}

test "every command" {
    for (0..256) |command| {
        const frame: Frame = .{ .address = 0x1234, .command = @intCast(command) };
        try expect_round_trip(frame, frame);
    }
}

test "edges of the windows" {
    const Case = struct { mark: u32, period: u32, accepted: bool };
    for ([_]Case{
        .{ .mark = 7_200, .period = 10_800, .accepted = true },
        .{ .mark = 7_199, .period = 10_800, .accepted = false },
        .{ .mark = 7_200, .period = 10_799, .accepted = false },
        .{ .mark = 10_800, .period = 16_200, .accepted = true },
        .{ .mark = 10_801, .period = 16_200, .accepted = false },
        .{ .mark = 10_800, .period = 16_201, .accepted = false },
        // The space alone is wrong.
        .{ .mark = 9_000, .period = 12_600, .accepted = true },
        .{ .mark = 9_000, .period = 12_599, .accepted = false },
        .{ .mark = 9_000, .period = 14_400, .accepted = true },
        .{ .mark = 9_000, .period = 14_401, .accepted = false },
        .{ .mark = 0xffff_ffff, .period = 0, .accepted = false },
    }) |case| {
        var decoder: Decoder = .init;
        _ = decoder.feed(case.mark, case.period);
        try testing.expectEqual(case.accepted, decoder.is_receiving());
    }
    const Bit = struct { period: u32, bit: ?u32 };
    for ([_]Bit{
        .{ .period = 899, .bit = null },
        .{ .period = 900, .bit = 0 },
        .{ .period = 1_350, .bit = 0 },
        .{ .period = 1_351, .bit = null },
        .{ .period = 1_799, .bit = null },
        .{ .period = 1_800, .bit = 1 },
        .{ .period = 2_700, .bit = 1 },
        .{ .period = 2_701, .bit = null },
    }) |case| {
        var decoder: Decoder = .init;
        _ = decoder.feed(9_000, 13_500);
        try testing.expectEqual(null, decoder.feed(560, case.period));
        try testing.expectEqual(case.bit != null, decoder.is_receiving());
        if (case.bit) |bit| try testing.expectEqual(bit, decoder.bits);
    }
}

test "other clocks and stretched marks" {
    const Case = struct { percent: u32, stretch_us: u32 };
    var units: [max_units]bool = undefined;
    const used = encode(example, &units);
    for ([_]Case{
        .{ .percent = 80, .stretch_us = 0 },
        .{ .percent = 120, .stretch_us = 0 },
        .{ .percent = 90, .stretch_us = 200 },
        .{ .percent = 100, .stretch_us = 500 },
        .{ .percent = 110, .stretch_us = 200 },
    }) |case| {
        var storage: [33]Interval = undefined;
        const intervals = intervals_of(units[0..used], case.stretch_us, &storage);
        for (intervals) |*interval| {
            interval.mark_us = interval.mark_us * case.percent / 100;
            interval.period_us = interval.period_us * case.percent / 100;
        }
        var decoder: Decoder = .init;
        try testing.expectEqual(example, try feed_all(&decoder, intervals));
    }
}

test "a wrong check byte" {
    var storage: [33]Interval = undefined;
    const intervals = example_intervals(&storage);
    for (17..33) |i| {
        const good = intervals[i].period_us;
        defer intervals[i].period_us = good;
        intervals[i].period_us = if (good < 1_500) 2_250 else 1_125;
        var decoder: Decoder = .init;
        try testing.expectEqual(null, try feed_all(&decoder, intervals));
        try testing.expect(!decoder.is_receiving());
    }
}

test "a repeat frame is ignored" {
    var decoder: Decoder = .init;
    try testing.expectEqual(null, decoder.feed(9_000, 11_250));
    try testing.expect(!decoder.is_receiving());
}

test "a frame after one that breaks off" {
    var storage: [33]Interval = undefined;
    const intervals = example_intervals(&storage);
    // It has ones where the example has zeros.
    var units: [max_units]bool = undefined;
    var broken_storage: [33]Interval = undefined;
    const broken = intervals_of(units[0..encode(.{ .address = 0xffff, .command = 0xe5 }, &units)], 0, &broken_storage);
    for (0..33) |count| {
        // The next header follows the last mark at once, after a time that is no bit, or after one that
        // could not be measured.
        for (0..3) |ending| {
            var decoder: Decoder = .init;
            try testing.expectEqual(null, try feed_all(&decoder, broken[0..count]));
            try testing.expectEqual(count > 0, decoder.is_receiving());
            switch (ending) {
                0 => {},
                1 => {
                    try testing.expectEqual(null, decoder.feed(560, 20_000));
                    try testing.expect(!decoder.is_receiving());
                },
                else => decoder.reset(),
            }
            try testing.expectEqual(example, try feed_all(&decoder, intervals));
        }
    }
}

test "noise before a header" {
    var storage: [33]Interval = undefined;
    const intervals = example_intervals(&storage);
    var random: std.Random.DefaultPrng = .init(1);
    var decoder: Decoder = .init;
    for (0..1_000) |_| {
        // Below the shortest header.
        const period = random.random().uintLessThan(u32, 10_800);
        try testing.expectEqual(null, decoder.feed(random.random().uintAtMost(u32, period), period));
        try testing.expect(!decoder.is_receiving());
    }
    try testing.expectEqual(example, try feed_all(&decoder, intervals));
}
