//! The masked waits of the timed-launch bench (docs/design/esp-openthread.md,
//! GAP-launch). A wait for a time ends on the clock, or on as many CPU cycles
//! as that time has at the fastest clock, which needs no SYSTIMER. A failed
//! clock read is null and ends the wait.
//!
//! `port` gives `cycles() u32`, the CPU cycle counter; `ticks() ?u64`, the raw
//! clock in 1/16 us; and `latched() bool`, the event the wait looks for.
const std = @import("std");

const ticks_per_us = 16;
/// 160 MHz, the fastest CPU clock of both chips.
const cycles_per_us = 160;

/// Raw SYSTIMER unit 0 ticks, 1/16 microsecond.
pub const TickSpan = struct { lower: u64, upper: u64 };

/// CPU cycle counts around the TIMER0 start write and around the
/// appearance of its overflow latch. The image root starts the counter.
pub const Held = struct {
    start: [2]u32,
    overflow: ?[2]u32 = null,
    /// Raw ticks latched between two cycle counts soon after the
    /// overflow, which place it on the clock.
    clock: ?struct { cycles: [2]u32, ticks: u64 } = null,
    /// The clock failed or stood still: the launch was held for less than
    /// asked, and what it did says nothing about the driver.
    cut_short: bool = false,
};

/// Stay until `hold_us` after the overflow of the TIMER0 run that
/// `held.start` brackets.
pub inline fn hold(port: anytype, held: *Held, delay_us: u32, hold_us: u32) void {
    // 100 us past the threshold at the fastest clock, and later at a slower
    // one. The caller reports an overflow that has not come by then.
    const limit = (delay_us + 100) * cycles_per_us;
    const started = held.start[1];
    var lower = started;
    while (held.overflow == null and lower -% started < limit) {
        const sample = port.cycles();
        if (port.latched()) held.overflow = .{ lower, port.cycles() };
        lower = sample;
    }
    if (held.overflow == null) return;
    held.cut_short = true;
    const sampled = port.cycles();
    const ticks = port.ticks() orelse return;
    const begun = port.cycles();
    held.clock = .{ .cycles = .{ sampled, begun }, .ticks = ticks };
    while (true) {
        // Counted before the read: a clock that runs is past its end first.
        const elapsed = port.cycles() -% begun;
        const now = port.ticks() orelse return;
        if (now -% ticks >= @as(u64, hold_us) * ticks_per_us) break;
        if (elapsed >= hold_us * cycles_per_us) return;
    }
    held.cut_short = false;
}

/// The clock reads around the latch's appearance. Null if the latch was
/// already set at entry, did not appear in time, or a read failed.
pub inline fn bracket(port: anytype, timeout_us: u32) ?TickSpan {
    const first = port.ticks() orelse return null;
    const begun = port.cycles();
    var before = first;
    // The clock read before the last event read without the latch.
    var lower: ?u64 = null;
    while (true) {
        const latched = port.latched();
        const after = port.ticks() orelse return null;
        if (latched) return .{ .lower = lower orelse return null, .upper = after };
        if (after -% first > @as(u64, timeout_us) * ticks_per_us) return null;
        if (port.cycles() -% begun > timeout_us * cycles_per_us) return null;
        lower = before;
        before = after;
    }
}

/// A CPU and a clock on one time base. Each access takes a few cycles.
const Bench = struct {
    /// CPU clock in MHz.
    cpu: u32 = cycles_per_us,
    count: u32 = 0,
    reads: u32 = 0,
    latch_at: ?u32 = null,
    /// The first clock read that fails, or that sees the clock stand still.
    fail_at: ?u32 = null,
    stop_at: ?u32 = null,
    stopped: ?u64 = null,

    const longest_us = 2_000;

    fn cycles(self: *Bench) u32 {
        self.advance(1);
        return self.count;
    }

    fn ticks(self: *Bench) ?u64 {
        self.advance(40);
        defer self.reads += 1;
        if (self.fail_at) |at| if (self.reads >= at) return null;
        const now = 0xffff_ffff_0000 + @as(u64, self.count) * ticks_per_us / self.cpu;
        if (self.stop_at) |at| if (self.reads >= at) {
            if (self.stopped == null) self.stopped = now;
            return self.stopped;
        };
        return now;
    }

    fn latched(self: *Bench) bool {
        self.advance(9);
        return if (self.latch_at) |at| self.count >= at else false;
    }

    fn advance(self: *Bench, count: u32) void {
        self.count += count;
        if (self.count > longest_us * cycles_per_us) @panic("a masked wait did not end");
    }
};

const expect = std.testing.expect;
const expectEqual = std.testing.expectEqual;

test "an SFD bracket holds the latch and ends without one at its timeout" {
    for ([_]u32{ 80, 96, 160 }) |cpu| {
        for (200..400) |at| {
            var bench: Bench = .{ .cpu = cpu, .latch_at = @intCast(at) };
            const span = bracket(&bench, 100).?;
            const latch = 0xffff_ffff_0000 + @as(u64, at) * ticks_per_us / cpu;
            try expect(span.lower <= latch and latch <= span.upper);
        }
        var silent: Bench = .{ .cpu = cpu };
        try expectEqual(null, bracket(&silent, 100));
        try expect(silent.count >= 100 * cpu and silent.count < 102 * cpu);
        var set: Bench = .{ .cpu = cpu, .latch_at = 0 };
        try expectEqual(null, bracket(&set, 100));
    }
}

test "an SFD bracket ends when the clock stalls before, at or after its first read" {
    for ([_]u32{ 80, 96, 160 }) |cpu| for (0..6) |at| {
        var failed: Bench = .{ .cpu = cpu, .fail_at = @intCast(at) };
        try expectEqual(null, bracket(&failed, 100));
        try expectEqual(@as(u32, @intCast(at)) + 1, failed.reads);
        // A latch that is there does not make up for the failed read.
        var latched: Bench = .{ .cpu = cpu, .fail_at = @intCast(at), .latch_at = @intCast(at * 50) };
        try expectEqual(null, bracket(&latched, 100));
        var stopped: Bench = .{ .cpu = cpu, .stop_at = @intCast(at) };
        try expectEqual(null, bracket(&stopped, 100));
        try expect(stopped.count >= 100 * cycles_per_us and stopped.count < 101 * cycles_per_us);
    };
}

fn run_hold(bench: *Bench, hold_us: u32) Held {
    var held: Held = .{ .start = .{ bench.cycles(), bench.cycles() } };
    hold(bench, &held, 10, hold_us);
    return held;
}

test "a launch hold lasts as long as asked at every CPU clock and phase" {
    for ([_]u32{ 80, 96, 160 }) |cpu| for ([_]u32{ 0, 1, 230 }) |hold_us| for (0..cpu) |phase| {
        var bench: Bench = .{ .cpu = cpu, .latch_at = 10 * cpu + @as(u32, @intCast(phase)) };
        const held = run_hold(&bench, hold_us);
        try expect(!held.cut_short);
        try expect(held.overflow.?[0] <= bench.latch_at.? and bench.latch_at.? <= held.overflow.?[1]);
        try expect(bench.count - bench.latch_at.? >= hold_us * cpu);
    };
    var none: Bench = .{};
    const held = run_hold(&none, 20);
    try expectEqual(null, held.overflow);
    try expect(!held.cut_short);
}

test "a launch hold ends when any one of its clock reads fails" {
    for ([_]u32{ 80, 96, 160 }) |cpu| {
        var whole: Bench = .{ .cpu = cpu, .latch_at = 10 * cpu };
        try expect(!run_hold(&whole, 20).cut_short);
        for (0..whole.reads) |at| {
            var failed: Bench = .{ .cpu = cpu, .latch_at = 10 * cpu, .fail_at = @intCast(at) };
            const held = run_hold(&failed, 20);
            try expect(held.cut_short);
            try expectEqual(@as(u32, @intCast(at)) + 1, failed.reads);
            try expectEqual(at != 0, held.clock != null);
            if (at + 1 == whole.reads) continue;
            var stopped: Bench = .{ .cpu = cpu, .latch_at = 10 * cpu, .stop_at = @intCast(at) };
            try expect(run_hold(&stopped, 20).cut_short);
            try expect(stopped.count < (10 + 20 + 2) * cycles_per_us);
        }
    }
}
