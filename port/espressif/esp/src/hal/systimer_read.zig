const std = @import("std");

// selftest_shared_regs measured at most 3 polls before VALUE_VALID on the C3
// and C6 at 160 MHz (flash and RAM). Three pairs cost at most 582 reads and
// six UPDATE writes. At an assumed 48 CPU cycles per access including loop
// overhead this is 176.4 us at 160 MHz (C3/C6), 352.8 us at their 80 MHz
// default, and 294 us at 96 MHz (H2). Per-access cost is unmeasured.
pub const poll_limit = 32;
pub const reissue_limit = 3;
pub const ticks_per_us: u52 = 16;

/// A backwards sample cannot satisfy a deadline based on an earlier read.
pub inline fn elapsed_at_least(start: u52, now: u52, ticks: u32) bool {
    const distance = now -% start;
    return distance < 1 << 51 and distance >= ticks;
}

/// IO issues UPDATE, polls VALUE_VALID, and supplies the two latched halves.
/// C3 TRM v1.4 §10.5.1, C6 TRM v1.2 §13.5.1 and the ESP32-H2 SVD
/// SYSTIMER.UNIT0_OP UPDATE and VALUE_VALID fields describe the handshake.
/// The hardware IO groups the request and each poll loop into asm blocks (rule 8).
pub inline fn try_read(io: anytype) error{Timeout}!u52 {
    return try_read_bounded(io, reissue_limit, poll_limit, poll_limit);
}

pub inline fn try_read_bounded(io: anytype, comptime pairs: usize, comptime polls: u32, comptime reads: u32) error{Timeout}!u52 {
    for (0..pairs) |_| {
        const first = latch(io, polls, reads) orelse continue;
        const second = latch(io, polls, reads) orelse continue;
        // A dropped UPDATE can leave VALID set but cannot change VALUE.
        // An accepted predecessor clears VALID while pending, so the first
        // stable valid snapshot drains or supersedes it. A different second
        // value requires a later latch, from our second UPDATE or a nested
        // reader. Within the same counter epoch neither can supply an older
        // sample. Compare for change so native counter rollover also works.
        if (second != first) return second;
    }
    return error.Timeout;
}

inline fn latch(io: anytype, comptime polls: u32, comptime reads: u32) ?u52 {
    io.request();
    if (!wait_valid(io, polls)) return null;
    return snapshot(io, reads);
}

/// Polls VALUE_VALID after writing UPDATE.
inline fn wait_valid(io: anytype, comptime polls: u32) bool {
    if (std.meta.hasMethod(@TypeOf(io), "wait_valid")) return io.wait_valid(polls);
    for (0..polls) |_| {
        if (io.valid()) return true;
    }
    return false;
}

/// Reads LO, HI, LO until the two LO reads agree, at most `reads` times.
inline fn snapshot(io: anytype, comptime reads: u32) ?u52 {
    if (std.meta.hasMethod(@TypeOf(io), "snapshot")) return io.snapshot(reads);
    var lo = io.low();
    for (0..reads) |_| {
        const hi = io.high();
        const next_lo = io.low();
        if (lo == next_lo) return (@as(u52, hi) << 32) | lo;
        lo = next_lo;
    }
    return null;
}

pub const MaskedLatchStats = struct {
    attempts: u32 = 0,
    retries: u32 = 0,
    exhausted: u32 = 0,
    max_valid_polls: u32 = 0,
};

// Each latch is bounded by one UPDATE write, six VALID polls and five
// VALUE reads. A masked attempt uses at most two latches. The C3, C6 and
// H2 zero-hold bench observed at most two VALID polls per successful latch.
pub const masked_valid_limit = 6;
const masked_value_limit = 2;

inline fn latch_masked(io: anytype, stats: anytype) ?u52 {
    io.request();
    if (@TypeOf(stats) != @TypeOf(null)) {
        const polls = io.poll_valid(masked_valid_limit, true);
        if (polls == 0) {
            stats.exhausted +|= 1;
            return null;
        }
        stats.max_valid_polls = @max(stats.max_valid_polls, polls);
    } else if (!wait_valid(io, masked_valid_limit)) return null;
    return snapshot(io, masked_value_limit);
}

pub const CriticalSectionSite = enum { clock_synthetic, clock_finish };

pub const State = struct {
    failed: bool = false,
    seeded: bool = false,
    refresh_enabled: bool = false,
    revolution: u12 = 0,
    last: u52 = 0,

    inline fn extended(revolution: u12, value: u52) u64 {
        return (@as(u64, revolution) << 52) | value;
    }

    pub inline fn fold(self: *State, value: u52) u64 {
        if (!self.seeded) {
            self.seeded = true;
        } else if (value -% self.last >= 1 << 51) {
            // A delayed reader and a counter loss both look like older samples.
            return extended(self.revolution, self.last);
        } else {
            self.revolution +|= @intFromBool(value < self.last);
        }
        self.last = value;
        return extended(self.revolution, value);
    }

    inline fn advance(self: *State) u64 {
        const previous = self.last;
        self.last +%= ticks_per_us;
        self.revolution +|= @intFromBool(self.last < previous);
        return extended(self.revolution, self.last);
    }

    fn synthetic(self: *State, comptime interrupt: type) ?u64 {
        const cs = interrupt.enter_critical_section();
        defer cs.leave();
        return if (self.failed) self.advance() else null;
    }

    fn finish(self: *State, comptime interrupt: type, result: error{Timeout}!u52, comptime fallback: bool) ?u64 {
        const cs = interrupt.enter_critical_section();
        defer cs.leave();
        if (self.failed) return self.advance();
        if (result) |value| {
            return self.fold(value);
        } else |_| {
            self.failed = true;
            return if (fallback) self.advance() else null;
        }
    }

    pub fn reset_last(self: *State, comptime interrupt: type, value: u52) void {
        const cs = interrupt.enter_critical_section();
        defer cs.leave();
        self.last = value;
        self.seeded = true;
    }

    pub fn read(self: *State, comptime interrupt: type, io: anytype, unit: anytype) u52 {
        if (self.synthetic(interrupt)) |value| return @truncate(value);
        const value = self.finish(interrupt, try_read(io), false) orelse
            std.debug.panic("SYSTIMER {t} snapshot timed out", .{unit});
        return @truncate(value);
    }

    /// `read` for code in RAM, inlined into the caller. The same steps as `synthetic` and
    /// `finish`, without the optional temporaries the compiler would copy from flash
    /// constants. A failed first snapshot calls `fail`.
    pub inline fn read_resident(self: *State, comptime interrupt: type, io: anytype, comptime fail: fn () noreturn) u52 {
        {
            const cs = interrupt.enter_critical_section();
            defer cs.leave();
            if (self.failed) return @truncate(self.advance());
        }
        var value: u52 = 0;
        const valid = if (try_read(io)) |snapshot_value| valid: {
            value = snapshot_value;
            break :valid true;
        } else |_| false;
        {
            const cs = interrupt.enter_critical_section();
            defer cs.leave();
            if (self.failed) return @truncate(self.advance());
            if (valid) {
                return @truncate(self.fold(value));
            }
            self.failed = true;
        }
        fail();
    }

    fn extended_synthetic(self: *State, comptime interrupt: type, out: *u64) linksection(".ram_text") bool {
        const sections = if (@hasDecl(interrupt, "critical_sections"))
            interrupt.critical_sections(CriticalSectionSite.clock_synthetic)
        else
            interrupt;
        const cs = @call(.always_inline, sections.enter_critical_section, .{});
        defer @call(.always_inline, @TypeOf(cs).leave, .{cs});
        if (!self.failed) return false;
        out.* = self.advance();
        return true;
    }

    fn extended_finish(self: *State, comptime interrupt: type, valid: bool, value: u52, comptime fallback: bool, out: *u64) linksection(".ram_text") bool {
        const sections = if (@hasDecl(interrupt, "critical_sections"))
            interrupt.critical_sections(CriticalSectionSite.clock_finish)
        else
            interrupt;
        const cs = @call(.always_inline, sections.enter_critical_section, .{});
        defer @call(.always_inline, @TypeOf(cs).leave, .{cs});
        if (self.failed) {
            out.* = self.advance();
            return true;
        }
        if (valid) {
            self.refresh_enabled = true;
            out.* = self.fold(value);
            return true;
        }
        self.failed = true;
        if (!fallback) return false;
        out.* = self.advance();
        return true;
    }

    /// The timeline updates enter RAM before masking. The full latch poll runs
    /// at the caller's interrupt level. A caller already in RAM can inline the
    /// whole read to avoid leaving RAM for the poll.
    pub inline fn read_extended(self: *State, comptime interrupt: type, io: anytype, comptime fail: fn () noreturn, comptime fallback: bool, comptime inline_sections: bool) u64 {
        const call = if (inline_sections) .always_inline else .never_inline;
        var result: u64 = 0;
        if (@call(call, extended_synthetic, .{ self, interrupt, &result })) return result;
        var value: u52 = 0;
        const valid = if (try_read(io)) |snapshot_value| valid: {
            value = snapshot_value;
            break :valid true;
        } else |_| false;
        const finished = @call(call, extended_finish, .{ self, interrupt, valid, value, fallback, &result });
        if (fallback or finished) return result;
        fail();
    }

    /// A missed snapshot defers optional work without failing the shared clock.
    pub inline fn try_read_extended(self: *State, comptime interrupt: type, io: anytype) ?u64 {
        var result: u64 = 0;
        if (@call(.always_inline, extended_synthetic, .{ self, interrupt, &result })) return result;
        const value = try_read(io) catch return null;
        _ = @call(.always_inline, extended_finish, .{ self, interrupt, true, value, false, &result });
        return result;
    }

    /// Caller owns the mask. Attempt one latch pair. On failure the caller
    /// must release its mask before using the regular clock read.
    pub inline fn try_read_extended_masked(self: *State, stats: anytype, io: anytype, out: *u64) bool {
        if (self.failed) {
            out.* = self.advance();
            return true;
        }
        const ok = self.try_latch_pair(stats, io, out);
        if (@TypeOf(stats) != @TypeOf(null)) {
            stats.attempts +|= 1;
            stats.retries +|= @intFromBool(!ok);
        }
        return ok;
    }

    inline fn try_latch_pair(self: *State, stats: anytype, io: anytype, out: *u64) bool {
        const first = latch_masked(io, stats) orelse return false;
        const second = latch_masked(io, stats) orelse return false;
        if (second == first) return false;
        self.refresh_enabled = true;
        out.* = self.fold(second);
        return true;
    }

    pub fn read_or_fallback(self: *State, comptime interrupt: type, io: anytype) u52 {
        if (self.synthetic(interrupt)) |value| return @truncate(value);
        return @truncate(self.finish(interrupt, try_read(io), true).?);
    }

    /// The tick ISR holds its scheduler critical section across this refresh.
    pub inline fn refresh(self: *State, io: anytype) void {
        if (!self.refresh_enabled or self.failed) return;
        const value = try_read(io) catch return;
        _ = self.fold(value);
    }
};

test "masked clock attempt leaves the timeline usable after a missed latch" {
    const Counter = struct {
        latched: u52 = 23,
        step: u52 = 0,
        stopped: bool = true,
        requests: usize = 0,

        pub fn request(self: *@This()) void {
            self.requests += 1;
            self.latched +%= self.step;
        }

        pub fn poll_valid(self: *@This(), comptime limit: u32, comptime count: bool) u32 {
            std.debug.assert(count and limit == masked_valid_limit);
            return if (self.stopped) 0 else 3;
        }

        pub fn snapshot(self: *@This(), comptime limit: u32) ?u52 {
            std.debug.assert(limit == masked_value_limit);
            return self.latched;
        }
    };
    var counter: Counter = .{};
    var state: State = .{};
    var stats: MaskedLatchStats = .{};
    var ticks: u64 = 0;
    try std.testing.expect(!state.try_read_extended_masked(&stats, &counter, &ticks));
    try std.testing.expectEqual(MaskedLatchStats{ .attempts = 1, .retries = 1, .exhausted = 1 }, stats);
    try std.testing.expectEqual(1, counter.requests);

    counter.stopped = false;
    try std.testing.expect(!state.try_read_extended_masked(&stats, &counter, &ticks));
    try std.testing.expectEqual(3, counter.requests);

    counter.latched = std.math.maxInt(u52) - 3;
    counter.step = 1;
    try std.testing.expect(state.try_read_extended_masked(&stats, &counter, &ticks));
    try std.testing.expectEqual(@as(u64, std.math.maxInt(u52) - 1), ticks);
    try std.testing.expect(state.try_read_extended_masked(&stats, &counter, &ticks));
    try std.testing.expectEqual(@as(u64, 1 << 52), ticks);
    try std.testing.expectEqual(MaskedLatchStats{ .attempts = 4, .retries = 2, .exhausted = 1, .max_valid_polls = 3 }, stats);
}

test "product masked latch accepts VALID at the cap and never polls past it" {
    const Counter = struct {
        valid_at: u32,
        polls: u32 = 0,

        pub fn request(self: *@This()) void {
            self.polls = 0;
        }

        pub fn valid(self: *@This()) bool {
            self.polls += 1;
            return self.polls == self.valid_at;
        }

        pub fn snapshot(_: *@This(), comptime limit: u32) ?u52 {
            std.debug.assert(limit == masked_value_limit);
            return 23;
        }
    };
    var counter: Counter = .{ .valid_at = masked_valid_limit };
    try std.testing.expectEqual(@as(?u52, 23), latch_masked(&counter, null));
    try std.testing.expectEqual(masked_valid_limit, counter.polls);

    counter.valid_at += 1;
    try std.testing.expectEqual(@as(?u52, null), latch_masked(&counter, null));
    try std.testing.expectEqual(masked_valid_limit, counter.polls);
}
