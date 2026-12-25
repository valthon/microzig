//! Contiguous main-loop pass accounting for the Thread coexistence bench.
const std = @import("std");

pub const PointCalls = struct {
    hooks: u32 = 0,
    secret: u32 = 0,
    public: u32 = 0,
};

pub const Window = struct {
    p256_passes: u64 = 0,
    p256_max_us: u64 = 0,
    calls: PointCalls = .{},
    reseed_passes: u64 = 0,
    primed_reseed_passes: u64 = 0,
    reseed_max_us: u64 = 0,
    p256_entropy_calls: u64 = 0,
    other_entropy_calls: u64 = 0,

    pub fn record(self: *Window, gap_us: u64, calls: PointCalls, entropy: u32, primed: bool) void {
        if (calls.hooks == 0 and calls.secret == 0 and calls.public == 0) {
            self.other_entropy_calls += entropy;
            return;
        }
        self.p256_passes += 1;
        self.p256_max_us = @max(self.p256_max_us, gap_us);
        self.calls.hooks += calls.hooks;
        self.calls.secret += calls.secret;
        self.calls.public += calls.public;
        if (entropy != 0) {
            self.reseed_passes += 1;
            if (primed) self.primed_reseed_passes += 1;
            self.reseed_max_us = @max(self.reseed_max_us, gap_us);
            self.p256_entropy_calls += entropy;
        }
    }
};

test "window attributes entropy only to the pass that made the draw" {
    var window: Window = .{};
    window.record(90, .{}, 2, true);
    window.record(80, .{}, 0, false);
    window.record(50, .{ .hooks = 3 }, 0, false);
    try std.testing.expectEqual(0, window.reseed_passes);
    window.record(40, .{ .hooks = 2, .secret = 1 }, 1, true);
    window.record(60, .{ .public = 1 }, 0, false);
    try std.testing.expectEqual(Window{
        .p256_passes = 3,
        .p256_max_us = 60,
        .calls = .{ .hooks = 5, .secret = 1, .public = 1 },
        .reseed_passes = 1,
        .primed_reseed_passes = 1,
        .reseed_max_us = 40,
        .p256_entropy_calls = 1,
        .other_entropy_calls = 2,
    }, window);
}

// Mbed TLS 3.6.8 ctr_drbg.h and ctr_drbg.c. The reseeding draw leaves
// the counter at one. Observe all stack draws, including between batches.
pub const Reseed = struct {
    pub const interval = 10_000;
    draws: ?u16 = null,

    pub fn observe(self: *Reseed, succeeded: bool, reseeded: bool) void {
        if (!succeeded) {
            self.draws = null;
        } else if (reseeded) {
            self.draws = 1;
        } else if (self.draws) |count| {
            self.draws = if (count < interval) count + 1 else null;
        }
    }

    pub fn ready(self: Reseed) bool {
        return self.draws == interval;
    }
};

test "intervening stack draws consume priming and failures invalidate it" {
    var reseed: Reseed = .{ .draws = Reseed.interval - 1 };
    reseed.observe(true, false);
    try std.testing.expect(reseed.ready());
    reseed.observe(true, true);
    reseed.observe(true, false);
    try std.testing.expectEqual(@as(?u16, 2), reseed.draws);
    try std.testing.expect(!reseed.ready());
    reseed.draws = Reseed.interval;
    reseed.observe(false, true);
    try std.testing.expect(!reseed.ready());
    try std.testing.expectEqual(null, reseed.draws);
}
