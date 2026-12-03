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
    for (0..reissue_limit) |_| {
        const first = latch(io) orelse continue;
        const second = latch(io) orelse continue;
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

inline fn latch(io: anytype) ?u52 {
    io.request();
    if (!wait_valid(io)) return null;
    return snapshot(io);
}

/// Polls VALUE_VALID after writing UPDATE.
inline fn wait_valid(io: anytype) bool {
    if (std.meta.hasMethod(@TypeOf(io), "wait_valid")) return io.wait_valid(poll_limit);
    for (0..poll_limit) |_| {
        if (io.valid()) return true;
    }
    return false;
}

/// Reads LO, HI, LO until the two LO reads agree, at most `poll_limit` times.
inline fn snapshot(io: anytype) ?u52 {
    if (std.meta.hasMethod(@TypeOf(io), "snapshot")) return io.snapshot(poll_limit);
    var lo = io.low();
    for (0..poll_limit) |_| {
        const hi = io.high();
        const next_lo = io.low();
        if (lo == next_lo) return (@as(u52, hi) << 32) | lo;
        lo = next_lo;
    }
    return null;
}

pub const State = struct {
    failed: bool = false,
    last: u52 = 0,

    fn advance(self: *State) u52 {
        self.last +%= ticks_per_us;
        return self.last;
    }

    fn synthetic(self: *State, comptime interrupt: type) ?u52 {
        const cs = interrupt.enter_critical_section();
        defer cs.leave();
        return if (self.failed) self.advance() else null;
    }

    fn finish(self: *State, comptime interrupt: type, result: error{Timeout}!u52, fallback: bool) ?u52 {
        const cs = interrupt.enter_critical_section();
        defer cs.leave();
        if (self.failed) return self.advance();
        if (result) |value| {
            self.last = @max(self.last, value);
            return value;
        } else |_| {
            self.failed = true;
            return if (fallback) self.advance() else null;
        }
    }

    pub fn reset_last(self: *State, comptime interrupt: type, value: u52) void {
        const cs = interrupt.enter_critical_section();
        defer cs.leave();
        self.last = value;
    }

    pub fn read(self: *State, comptime interrupt: type, io: anytype, unit: anytype) u52 {
        if (self.synthetic(interrupt)) |value| return value;
        return self.finish(interrupt, try_read(io), false) orelse
            std.debug.panic("SYSTIMER {t} snapshot timed out", .{unit});
    }

    /// `read` for code in RAM, inlined into the caller. The same steps as `synthetic` and
    /// `finish`, without the optional temporaries the compiler would copy from flash
    /// constants. A failed first snapshot calls `fail`.
    pub inline fn read_resident(self: *State, comptime interrupt: type, io: anytype, comptime fail: fn () noreturn) u52 {
        {
            const cs = interrupt.enter_critical_section();
            defer cs.leave();
            if (self.failed) return @call(.always_inline, advance, .{self});
        }
        var value: u52 = 0;
        const valid = if (try_read(io)) |snapshot_value| valid: {
            value = snapshot_value;
            break :valid true;
        } else |_| false;
        {
            const cs = interrupt.enter_critical_section();
            defer cs.leave();
            if (self.failed) return @call(.always_inline, advance, .{self});
            if (valid) {
                self.last = @max(self.last, value);
                return value;
            }
            self.failed = true;
        }
        fail();
    }

    pub fn read_or_fallback(self: *State, comptime interrupt: type, io: anytype) u52 {
        if (self.synthetic(interrupt)) |value| return value;
        return self.finish(interrupt, try_read(io), true).?;
    }
};
