//! Pure SDHOST arithmetic and IDMAC layout (P4 TRM v1.0 §§59.7–59.8).
const std = @import("std");

pub const Clock = struct {
    host: u5,
    card: u8,

    pub fn divisor(self: Clock) u32 {
        return @as(u32, self.host) * (if (self.card == 0) @as(u32, 1) else @as(u32, self.card) * 2);
    }

    pub fn hz(self: Clock) u32 {
        return 160_000_000 / self.divisor();
    }
};

/// Compare rational rates without rounding a rate above the requested ceiling down.
pub fn choose_clock(max_hz: u32) error{UnsupportedClock}!Clock {
    var best: ?Clock = null;
    for (1..17) |h| {
        for (0..256) |c| {
            const candidate: Clock = .{ .host = @intCast(h), .card = @intCast(c) };
            const divisor = candidate.divisor();
            if (@as(u64, max_hz) * divisor < 160_000_000) continue;
            if (best) |old| {
                if (divisor > old.divisor()) continue;
                if (divisor == old.divisor()) {
                    if (old.card == 0 and candidate.card != 0) continue;
                    if ((old.card == 0) == (candidate.card == 0) and candidate.host <= old.host) continue;
                }
            }
            best = candidate;
        }
    }
    return best orelse error.UnsupportedClock;
}

/// The extra microsecond covers truncation of the initial timer sample.
pub fn idle_duration(delay_us: u32, clocks: u16, hz: u32) u64 {
    return @as(u64, delay_us) + (@as(u64, clocks) * 1_000_000 + hz - 1) / hz + 1;
}

pub const Descriptor = extern struct {
    control: u32,
    size: u32,
    buffer: u32,
    next: u32,
};
pub const descriptor_count = 20;
pub const chunk_bytes = 4096;
pub const Chain = [descriptor_count]Descriptor;

/// Addresses are the DMA-visible cached addresses, even when CPU writes use the alias.
/// Validate before writing: a rejected chain leaves all descriptors untouched.
pub fn build_chain(chain: *volatile Chain, base: u32, buffer: u32, bytes: usize) error{InvalidChain}!usize {
    if (base % 64 != 0 or buffer % 64 != 0 or bytes == 0 or bytes > descriptor_count * chunk_bytes)
        return error.InvalidChain;
    _ = std.math.add(u32, base, @sizeOf(Chain)) catch return error.InvalidChain;
    _ = std.math.add(u32, buffer, @intCast(bytes)) catch return error.InvalidChain;
    const count = (bytes + chunk_bytes - 1) / chunk_bytes;
    for (0..count) |i| {
        const first = i == 0;
        const last = i + 1 == count;
        chain[i] = .{
            .control = (1 << 31) | (1 << 4) | (if (first) @as(u32, 1 << 3) else 0) |
                (if (last) @as(u32, 1 << 2) else 1 << 1),
            .size = @intCast(@min(chunk_bytes, bytes - i * chunk_bytes)),
            .buffer = buffer + @as(u32, @intCast(i * chunk_bytes)),
            .next = if (last) 0 else base + @as(u32, @intCast((i + 1) * @sizeOf(Descriptor))),
        };
    }
    return count;
}

pub fn response(words: [4]u32, long: bool) u128 {
    if (!long) return words[0];
    return @as(u128, words[3]) << 96 | @as(u128, words[2]) << 64 |
        @as(u128, words[1]) << 32 | words[0];
}

test "driver clock requests and divider tie breaks" {
    const cases = .{
        .{ @as(u32, 400_000), Clock{ .host = 10, .card = 20 } },
        .{ @as(u32, 25_000_000), Clock{ .host = 7, .card = 0 } },
        .{ @as(u32, 50_000_000), Clock{ .host = 4, .card = 0 } },
    };
    inline for (cases) |case| {
        const chosen = try choose_clock(case[0]);
        try std.testing.expectEqual(case[1], chosen);
        for (1..17) |h| for (0..256) |c| {
            const other: Clock = .{ .host = @intCast(h), .card = @intCast(c) };
            if (@as(u64, case[0]) * other.divisor() >= 160_000_000)
                try std.testing.expect(other.divisor() >= chosen.divisor());
        };
    }
    try std.testing.expectError(error.UnsupportedClock, choose_clock(0));
    try std.testing.expectEqual(@as(u64, 1186), idle_duration(1000, 74, 400_000));
}

test "IDMAC full chain, short final descriptor and alignment rejection" {
    var chain: Chain align(64) = undefined;
    try std.testing.expectEqual(@as(usize, 16), @sizeOf(Descriptor));
    try std.testing.expectEqual(@as(usize, 20), try build_chain(&chain, 0x4ff20000, 0x4ff40000, 80 * 1024));
    for (chain, 0..) |desc, i| {
        try std.testing.expectEqual(@as(u32, 4096), desc.size);
        try std.testing.expectEqual(@as(u32, 0x4ff40000) + @as(u32, @intCast(i * 4096)), desc.buffer);
        try std.testing.expectEqual(i == 0, desc.control & (1 << 3) != 0);
        try std.testing.expectEqual(i == 19, desc.control & (1 << 2) != 0);
        try std.testing.expectEqual(i != 19, desc.control & (1 << 1) != 0);
        try std.testing.expectEqual(if (i == 19) @as(u32, 0) else 0x4ff20000 + @as(u32, @intCast((i + 1) * 16)), desc.next);
    }
    try std.testing.expectEqual(@as(usize, 2), try build_chain(&chain, 0x4ff20000, 0x4ff40000, 4104));
    try std.testing.expectEqual(@as(u32, 8), chain[1].size);
    try std.testing.expectError(error.InvalidChain, build_chain(&chain, 0x4ff20004, 0x4ff40000, 512));
    try std.testing.expectError(error.InvalidChain, build_chain(&chain, 0x4ff20000, 0x4ff40004, 512));
    try std.testing.expectError(error.InvalidChain, build_chain(&chain, 0x4ff20000, 0x4ff40000, 81921));
}

test "short and long response ordering" {
    const words = [4]u32{ 0x01234567, 0x89abcdef, 0x10203040, 0x50607080 };
    try std.testing.expectEqual(@as(u128, 0x01234567), response(words, false));
    try std.testing.expectEqual(@as(u128, 0x506070801020304089abcdef01234567), response(words, true));
}
