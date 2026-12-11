/// An absolute lifecycle instant on SYSTIMER UNIT0. RTOS waits take only
/// relative durations from this domain and enroll on their own counter.
pub const Cutoff = enum(u52) {
    zero,
    _,

    pub inline fn add(self: Cutoff, ticks: u52) Cutoff {
        return @fromBackingInt(@as(u52, @backingInt(self) +% ticks));
    }

    pub inline fn before(self: Cutoff, other: Cutoff) bool {
        return @as(i52, @bitCast(@as(u52, @backingInt(self) -% @backingInt(other)))) < 0;
    }
};
