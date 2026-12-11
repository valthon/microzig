const std = @import("std");

// selftest_shared_regs measured at most 3 polls before VALUE_VALID on the C3
// and C6 at 160 MHz (flash and RAM). Three pairs cost at most 582 reads and
// six UPDATE writes. At an assumed 48 CPU cycles per access including loop
// overhead this is 176.4 us at 160 MHz (C3/C6), 352.8 us at their 80 MHz
// default, and 294 us at 96 MHz (H2). Per-access cost is unmeasured.
pub const poll_limit = 32;
pub const reissue_limit = 3;
pub const ticks_per_us: u52 = 16;

/// IO issues UPDATE, polls VALUE_VALID, and supplies the two latched halves.
/// C3 TRM v1.4 §10.5.1 and C6 TRM v1.2 §13.5.1 prescribe the handshake.
/// The hardware IO groups the request and each poll loop into asm blocks (rule 8).
pub inline fn try_read(io: anytype) error{Timeout}!u52 {
    return try_read_bounded(io, reissue_limit, poll_limit, poll_limit);
}

pub inline fn try_read_bounded(io: anytype, comptime pairs: usize, comptime polls: usize, comptime reads: usize) error{Timeout}!u52 {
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

inline fn latch(io: anytype, comptime polls: usize, comptime reads: usize) ?u52 {
    io.request();
    if (!wait_valid(io, polls)) return null;
    return snapshot(io, reads);
}

/// Polls VALUE_VALID after writing UPDATE.
inline fn wait_valid(io: anytype, comptime polls: usize) bool {
    if (std.meta.hasMethod(@TypeOf(io), "wait_valid")) return io.wait_valid(polls);
    for (0..polls) |_| {
        if (io.valid()) return true;
    }
    return false;
}

/// Reads LO, HI, LO until the two LO reads agree, at most `reads` times.
inline fn snapshot(io: anytype, comptime reads: usize) ?u52 {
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

pub const State = struct {
    failed: bool = false,
    seeded: bool = false,
    refresh_enabled: bool = false,
    revolution: u12 = 0,
    last: u52 = 0,

    inline fn extended(revolution: u12, value: u52) u64 {
        return (@as(u64, revolution) << 52) | value;
    }

    inline fn fold(self: *State, value: u52) u64 {
        if (!self.seeded) {
            self.seeded = true;
        } else if (value -% self.last >= 1 << 51) {
            // A preempting reader can fold a newer latch first.
            const revolution = self.revolution -| @intFromBool(value > self.last);
            return extended(revolution, value);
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

    fn finish(self: *State, comptime interrupt: type, result: error{Timeout}!u52, comptime fallback: bool, comptime enable_refresh: bool) ?u64 {
        const cs = interrupt.enter_critical_section();
        defer cs.leave();
        if (self.failed) return self.advance();
        if (result) |value| {
            if (enable_refresh) self.refresh_enabled = true;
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
        return @truncate(self.read_clock(interrupt, io, unit, false));
    }

    pub fn read_extended(self: *State, comptime interrupt: type, io: anytype, unit: anytype) u64 {
        return self.read_clock(interrupt, io, unit, true);
    }

    fn read_clock(self: *State, comptime interrupt: type, io: anytype, unit: anytype, comptime enable_refresh: bool) u64 {
        if (self.synthetic(interrupt)) |value| return value;
        return self.finish(interrupt, try_read(io), false, enable_refresh) orelse
            std.debug.panic("SYSTIMER {t} snapshot timed out", .{unit});
    }

    pub inline fn read_resident(self: *State, comptime interrupt: type, io: anytype, comptime fail: fn () noreturn) u52 {
        return self.resident_snapshot(interrupt, io, fail, false);
    }

    pub inline fn read_extended_resident(self: *State, comptime interrupt: type, io: anytype, comptime fail: fn () noreturn) u64 {
        return self.resident_snapshot(interrupt, io, fail, true);
    }

    /// Snapshot for code in RAM, inlined into the caller. The same steps as `synthetic` and
    /// `finish`, without the optional temporaries the compiler would copy from flash
    /// constants. A failed first snapshot calls `fail`.
    inline fn resident_snapshot(self: *State, comptime interrupt: type, io: anytype, comptime fail: fn () noreturn, comptime full: bool) if (full) u64 else u52 {
        {
            const cs = interrupt.enter_critical_section();
            defer cs.leave();
            if (self.failed) return if (full) self.advance() else @truncate(self.advance());
        }
        var value: u52 = 0;
        const valid = if (try_read(io)) |snapshot_value| valid: {
            value = snapshot_value;
            break :valid true;
        } else |_| false;
        {
            const cs = interrupt.enter_critical_section();
            defer cs.leave();
            if (self.failed) return if (full) self.advance() else @truncate(self.advance());
            if (valid) {
                if (full) self.refresh_enabled = true;
                const ticks = self.fold(value);
                return if (full) ticks else value;
            }
            self.failed = true;
        }
        fail();
    }

    pub fn read_or_fallback(self: *State, comptime interrupt: type, io: anytype) u52 {
        if (self.synthetic(interrupt)) |value| return @truncate(value);
        return @truncate(self.finish(interrupt, try_read(io), true, false).?);
    }

    pub fn read_extended_or_fallback(self: *State, comptime interrupt: type, io: anytype) u64 {
        if (self.synthetic(interrupt)) |value| return value;
        return self.finish(interrupt, try_read(io), true, true).?;
    }

    /// The tick ISR holds its scheduler critical section across this refresh.
    pub inline fn refresh(self: *State, io: anytype) void {
        if (!self.refresh_enabled or self.failed) return;
        const value = try_read(io) catch return;
        _ = self.fold(value);
    }
};
