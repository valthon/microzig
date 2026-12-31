//! When a watchdog cut inside a flash operation falls, and what it left there.
const std = @import("std");

/// CPU cycles per watchdog cycle with the clock HCLKDIV1024 (EFR32xG24 RM §8.3.1.17).
pub const tick = 1024;
/// The enable takes up to three watchdog cycles (RM §4.2.4.4.5), and the count starts at any phase of
/// the first one. A cut comes that much later than planned.
pub const latest = 4 * tick;
/// The start of the watchdog and of the operation have to fit in the time before it.
pub const least_lead = 2 * tick;

pub const Period = struct {
    selection: u4,
    cycles: u32,
    /// How long the operation waits after the start of the watchdog.
    lead: u32,
};

/// For a cut `offset` CPU cycles after the start of the operation. RM §26.3.1.
pub fn period(offset: i32) ?Period {
    for (0..16) |selection| {
        const cycles = ((@as(u32, 8) << @as(u4, @intCast(selection))) + 1) * tick;
        const lead = @as(i64, cycles) - offset;
        if (lead >= least_lead) return .{ .selection = @intCast(selection), .cycles = cycles, .lead = @intCast(lead) };
    }
    return null;
}

const erase_steps = 12;
const program_steps = 16;

/// Evenly over the whole erase, away from both ends.
pub fn erase_offset(step: usize, erase_cycles: u32) i32 {
    return @intCast(@as(u64, erase_cycles) * (2 * (step % erase_steps) + 1) / (2 * erase_steps));
}

/// A program is about as long as the uncertainty of the cut, so the sweep starts that much before it.
pub fn program_offset(step: usize, program_cycles: u32) i32 {
    const span = program_cycles + latest;
    return @as(i32, @intCast(span * (2 * (step % program_steps) + 1) / (2 * program_steps))) - latest;
}

pub const State = enum(u32) {
    idle,
    /// The watchdog runs, the operation has not been called.
    waiting,
    /// Between the call and its return.
    running,
    returned,
};

pub const Content = enum { old, new, partial };

pub fn content(before: bool, after: bool, unsteady: u32) Content {
    if (unsteady != 0) return .partial;
    return if (after) .new else if (before) .old else .partial;
}

pub const Tally = extern struct {
    cuts: u16 = 0,
    /// Cuts between the call and its return, of an operation that had bits to change.
    running: u16 = 0,
    old: u16 = 0,
    new: u16 = 0,
    partial: u16 = 0,
    /// Those of `partial` with bits that differed from read to read.
    unsteady: u16 = 0,

    pub fn add(self: *Tally, state: State, changes: bool, left: Content, unsteady: u32) void {
        self.cuts += 1;
        if (state == .running and changes) self.running += 1;
        switch (left) {
            inline else => |tag| @field(self, @tagName(tag)) += 1,
        }
        if (unsteady != 0) self.unsteady += 1;
    }
};

/// Kept over the reset.
pub const Record = extern struct {
    state: State = .idle,
    erase: u32 = 0,
    address: u32 = 0,
    offset: i32 = 0,
    /// The page's CRC-32, or the word.
    before: u32 = 0,
    after: u32 = 0,
    zeros: u32 = 0,
    /// The shortest ones without a cut.
    erase_cycles: u32 = 0,
    program_cycles: u32 = 0,
    erases: Tally = .{},
    programs: Tally = .{},
};

pub fn shortest(known: u32, one: u32) u32 {
    return if (known == 0) one else @min(known, one);
}

/// Collects the bits that differ between reads.
pub const Steady = struct {
    first: []u32,
    changed: []u32,

    pub fn start(self: Steady, words: anytype) void {
        for (self.first, self.changed, 0..) |*first, *changed, i| {
            first.* = words.read(i);
            changed.* = 0;
        }
    }

    pub fn again(self: Steady, words: anytype) void {
        for (self.first, self.changed, 0..) |first, *changed, i| changed.* |= first ^ words.read(i);
    }

    pub fn unsteady(self: Steady) u32 {
        var count: u32 = 0;
        for (self.changed) |word| count += @popCount(word);
        return count;
    }
};

pub fn zeros_of(words: []const u32) u32 {
    var count: u32 = 0;
    for (words) |word| count += @popCount(~word);
    return count;
}

test "a period leaves room before the operation and ends at the offset" {
    for ([_]i32{ -latest, 0, 1, 5000, 7168, 7169, 1_000_000 }) |offset| {
        const chosen = period(offset).?;
        try std.testing.expect(chosen.lead >= least_lead);
        try std.testing.expectEqual(offset, @as(i32, @intCast(chosen.cycles)) - @as(i32, @intCast(chosen.lead)));
    }
    try std.testing.expectEqual(0, period(9 * tick - least_lead).?.selection);
    try std.testing.expectEqual(1, period(9 * tick - least_lead + 1).?.selection);
    try std.testing.expectEqual(null, period(std.math.maxInt(i32)));
}

test "every erase cut falls inside the erase, also the latest" {
    // EFR32MG24 Data Sheet Table 4.11 at the CPU clocks of the port.
    for ([_]u32{ 19_000_000, 39_000_000, 78_000_000 }) |cpu_hz| {
        for ([_]u32{ 11_600, 14_000 }) |us| {
            const cycles: u32 = @intCast(@as(u64, cpu_hz) * us / 1_000_000);
            var previous: i32 = 0;
            for (0..erase_steps) |step| {
                const offset = erase_offset(step, cycles);
                try std.testing.expect(offset > previous);
                try std.testing.expect(offset + latest < cycles);
                previous = offset;
            }
            try std.testing.expectEqual(erase_offset(0, cycles), erase_offset(erase_steps, cycles));
        }
    }
}

test "the program sweep covers the program with a cut that is early or late" {
    const cycles = 3500;
    try std.testing.expect(program_offset(0, cycles) + latest < cycles / 4);
    try std.testing.expect(program_offset(program_steps - 1, cycles) > cycles * 3 / 4);
    for (1..program_steps) |step| try std.testing.expect(program_offset(step, cycles) > program_offset(step - 1, cycles));
}

test "what a cut left" {
    try std.testing.expectEqual(Content.old, content(true, false, 0));
    try std.testing.expectEqual(Content.new, content(false, true, 0));
    try std.testing.expectEqual(Content.partial, content(false, false, 0));
    try std.testing.expectEqual(Content.partial, content(false, true, 1));

    var tally: Tally = .{};
    tally.add(.running, true, .partial, 3);
    tally.add(.running, false, .new, 0);
    tally.add(.waiting, true, .old, 0);
    try std.testing.expectEqual(Tally{ .cuts = 3, .running = 1, .old = 1, .new = 1, .partial = 1, .unsteady = 1 }, tally);
}

test "bits that change once between reads are found" {
    const Words = struct {
        pass: u32,

        pub fn read(self: @This(), index: usize) u32 {
            return if (index == 1 and self.pass == 2) 0xffff_fffc else 0xffff_ffff;
        }
    };
    var first: [3]u32 = undefined;
    var changed: [3]u32 = undefined;
    const steady: Steady = .{ .first = &first, .changed = &changed };
    steady.start(Words{ .pass = 0 });
    try std.testing.expectEqual(0, zeros_of(&first));
    for (1..4) |pass| steady.again(Words{ .pass = @intCast(pass) });
    try std.testing.expectEqual(2, steady.unsteady());
    steady.start(Words{ .pass = 2 });
    try std.testing.expectEqual(2, zeros_of(&first));
}
