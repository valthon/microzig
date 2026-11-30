//! Foreground SMP crypto jobs for the nRF52840.
const std = @import("std");
const SMP_Crypto = @import("microzig").drivers.base.SMP_Crypto;
const entropy = @import("entropy.zig");
const p256 = @import("p256_job.zig");

pub const Unit = p256.Unit;
pub const Provider = ProviderWith(entropy.Pool);

fn ProviderWith(comptime Pool: type) type {
    return struct {
        const Self = @This();
        const Job = struct {
            kind: std.meta.Tag(SMP_Crypto.Job),
            work: p256.Job,
            draw_deadline: ?u64 = null,
        };

        /// The BLE owner makes the pool available after successful init (step 8).
        /// A null pool refuses randomness and key-pair starts. DH needs no pool.
        pool: ?*Pool = null,
        job: Job = undefined,
        active: bool = false,
        unit: ?Unit = null,

        pub fn interface(self: *Self) SMP_Crypto {
            return .{ .ptr = self, .vtable = &.{
                .random_fn = random,
                .start_fn = start,
                .step_fn = step,
                .cancel_fn = cancel,
            } };
        }

        /// Reports the last step, including a draw that was short or timed out.
        pub fn last_unit(self: *const Self) ?Unit {
            return self.unit;
        }

        fn random(ctx: *anyopaque, out: []u8) SMP_Crypto.Error!void {
            const self: *Self = @ptrCast(@alignCast(ctx));
            const pool = self.pool orelse return error.CryptoFailed;
            pool.take(out) catch return error.CryptoFailed;
        }

        fn start(ctx: *anyopaque, request: SMP_Crypto.Job) SMP_Crypto.Error!void {
            const self: *Self = @ptrCast(@alignCast(ctx));
            std.debug.assert(!self.active);
            switch (request) {
                .key_pair => {
                    if (self.pool == null) return error.CryptoFailed;
                    self.job = .{ .kind = .key_pair, .work = p256.Job.start_key_pair() };
                },
                .dh => |args| {
                    const peer: p256.Coordinates = .{ .x = args.peer.x, .y = args.peer.y };
                    self.job = .{
                        .kind = .dh,
                        .work = p256.Job.start_dh(args.private, peer) catch return error.CryptoFailed,
                    };
                },
            }
            self.active = true;
        }

        fn step(ctx: *anyopaque) SMP_Crypto.Error!?SMP_Crypto.Result {
            const self: *Self = @ptrCast(@alignCast(ctx));
            std.debug.assert(self.active);
            errdefer self.clear_job();

            const unit = self.job.work.next_unit.?;
            self.unit = unit;
            var source: ?p256.Entropy = null;
            if (unit == .draw) {
                const pool = self.pool orelse return error.CryptoFailed;
                const now = pool.now_us();
                if (self.job.draw_deadline) |deadline| {
                    if (now >= deadline) return error.CryptoFailed;
                } else {
                    self.job.draw_deadline = now +| entropy.wait_budget_us(@sizeOf(p256.Scalar));
                }
                source = .{ .context = pool, .take = take_candidate };
            }

            const point = (self.job.work.step(source) catch return error.CryptoFailed) orelse return null;
            const result: SMP_Crypto.Result = switch (self.job.kind) {
                .key_pair => .{ .key_pair = .{
                    .public = .{ .x = point.x, .y = point.y },
                    .private = self.job.work.scalar,
                } },
                .dh => .{ .dh = point.x },
            };
            self.clear_job();
            return result;
        }

        fn take_candidate(ctx: ?*anyopaque) ?p256.Scalar {
            const pool: *Pool = @ptrCast(@alignCast(ctx.?));
            var candidate: p256.Scalar = undefined;
            defer std.crypto.secureZero(u8, &candidate);
            return if (pool.take_whole(&candidate)) candidate else null;
        }

        fn cancel(ctx: *anyopaque) void {
            const self: *Self = @ptrCast(@alignCast(ctx));
            if (self.active) self.clear_job();
        }

        fn clear_job(self: *Self) void {
            std.crypto.secureZero(u8, std.mem.asBytes(&self.job));
            self.active = false;
        }
    };
}

const TestProvider = ProviderWith(entropy.TestPool);
const P256 = std.crypto.ecc.P256;
const base_point: SMP_Crypto.Point = .{
    .x = P256.basePoint.x.toBytes(.big),
    .y = P256.basePoint.y.toBytes(.big),
};

fn scalar(value: u256) p256.Scalar {
    var bytes: p256.Scalar = undefined;
    std.mem.writeInt(u256, &bytes, value, .big);
    return bytes;
}

fn feed_scalar(pool: *entropy.TestPool, bytes: p256.Scalar) void {
    for (bytes) |byte| entropy.feed_byte(pool, byte);
}

test "entropy: random_fn past its deadline returns CryptoFailed" {
    var pool: entropy.TestPool = .{};
    pool.start();
    entropy.feed_byte(&pool, 7);
    pool.regs.tick_us = 1;
    var provider: TestProvider = .{ .pool = &pool };
    var out: [2]u8 = @splat(0xff);
    const resets = entropy.reset_count_for_test();
    try std.testing.expectError(error.CryptoFailed, provider.interface().random(&out));
    try std.testing.expectEqual(@as(u64, 3969), pool.regs.clock_us);
    try std.testing.expectEqual(resets, entropy.reset_count_for_test());
    try std.testing.expectEqualSlices(u8, &.{ 7, 0xff }, &out);
}

test "crypto: the debug private key and zero are drawn again" {
    // Bluetooth Core v6.2, Vol 3, Part H, §2.3.5.6.1.
    const debug = scalar(0x3f49f6d4a3c55f3874c9b3e3d2103f504aff607beb40b7995899b8a6cd3c1abd);
    for ([_]p256.Scalar{ debug, scalar(0), scalar(P256.scalar.field_order) }) |invalid| {
        var pool: entropy.TestPool = .{};
        pool.start();
        feed_scalar(&pool, invalid);
        feed_scalar(&pool, scalar(1));
        var provider: TestProvider = .{ .pool = &pool };
        const crypto = provider.interface();

        try crypto.start(.key_pair);
        try std.testing.expectEqual(null, provider.last_unit());
        try std.testing.expectEqual(null, try crypto.step());
        try std.testing.expectEqual(@as(u32, 32), pool.tail);
        try std.testing.expectEqual(.draw, provider.last_unit());
        try std.testing.expectEqual(null, try crypto.step());
        try std.testing.expectEqual(@as(u32, 64), pool.tail);
        try std.testing.expectEqual(.draw, provider.last_unit());
        try std.testing.expectEqual(.add, provider.job.work.next_unit);
        try std.testing.expectEqual(scalar(1), provider.job.work.scalar);
        crypto.cancel();
    }
}

test "crypto: an off-curve peer key fails the DH start" {
    var provider: TestProvider = .{};
    const crypto = provider.interface();
    try std.testing.expectError(error.CryptoFailed, crypto.start(.{ .dh = .{
        .private = scalar(1),
        .peer = .{ .x = @splat(0), .y = @splat(0) },
    } }));
    try std.testing.expect(!provider.active);
    try std.testing.expectEqual(null, provider.last_unit());
}

test "crypto: random and key-pair starts require an initialized entropy pool" {
    var provider: TestProvider = .{};
    const crypto = provider.interface();
    var out: [1]u8 = .{0xff};
    try std.testing.expectError(error.CryptoFailed, crypto.random(&out));
    try std.testing.expectError(error.CryptoFailed, crypto.start(.key_pair));
    try std.testing.expectEqual(@as(u8, 0xff), out[0]);
    try std.testing.expect(!provider.active);
}

test "crypto: short pool makes the draw step return without a unit, and the deadline fails it" {
    var pool: entropy.TestPool = .{};
    pool.start();
    entropy.feed_byte(&pool, 5);
    var provider: TestProvider = .{ .pool = &pool };
    const crypto = provider.interface();
    try crypto.start(.key_pair);
    pool.regs.clock_us = 100_000;
    pool.regs.tick_us = 1;
    try std.testing.expectEqual(null, try crypto.step());
    try std.testing.expectEqual(.draw, provider.last_unit());
    try std.testing.expectEqual(.draw, provider.job.work.next_unit);
    try std.testing.expect(!provider.job.work.rejected_candidate);
    try std.testing.expectEqual(@as(u32, 0), pool.tail);
    try std.testing.expectEqual(@as(usize, 2), pool.regs.starts);

    pool.regs.clock_us = 163_487;
    try std.testing.expectEqual(null, try crypto.step());
    for (1..32) |_| entropy.feed_byte(&pool, 1);
    pool.regs.clock_us = 163_488;
    try std.testing.expectError(error.CryptoFailed, crypto.step());
    try std.testing.expectEqual(.draw, provider.last_unit());
    try std.testing.expectEqual(@as(u32, 0), pool.tail);
    try expect_wiped(&provider);
}

fn expect_wiped(provider: *const TestProvider) !void {
    try std.testing.expect(!provider.active);
    for (std.mem.asBytes(&provider.job)) |byte| try std.testing.expectEqual(@as(u8, 0), byte);
}

test "crypto: job wiped on end, failure and cancel" {
    var pool: entropy.TestPool = .{};
    pool.start();
    var provider: TestProvider = .{ .pool = &pool };
    const crypto = provider.interface();

    try crypto.start(.{ .dh = .{ .private = scalar(1), .peer = base_point } });
    const shared = while (true) {
        if (try crypto.step()) |result| break result.dh;
    };
    try std.testing.expectEqual(base_point.x, shared);
    try expect_wiped(&provider);

    try crypto.start(.{ .dh = .{ .private = scalar(0), .peer = base_point } });
    while (crypto.step()) |result| {
        try std.testing.expectEqual(null, result);
    } else |err| try std.testing.expectEqual(error.CryptoFailed, err);
    try expect_wiped(&provider);

    feed_scalar(&pool, scalar(0));
    feed_scalar(&pool, scalar(0));
    try crypto.start(.key_pair);
    try std.testing.expectEqual(null, try crypto.step());
    try std.testing.expectError(error.CryptoFailed, crypto.step());
    try expect_wiped(&provider);

    feed_scalar(&pool, scalar(1));
    try crypto.start(.key_pair);
    try std.testing.expectEqual(null, try crypto.step());
    try std.testing.expectEqual(scalar(1), provider.job.work.scalar);
    crypto.cancel();
    try expect_wiped(&provider);
}

test "crypto: cancel_fn without a job is a no-op" {
    var provider: TestProvider = .{};
    // Seed inactive storage so a stray wipe would be observable.
    @memset(std.mem.asBytes(&provider.job), 0xa5);
    provider.interface().cancel();
    try std.testing.expect(!provider.active);
    try std.testing.expectEqual(null, provider.last_unit());
    for (std.mem.asBytes(&provider.job)) |byte| try std.testing.expectEqual(@as(u8, 0xa5), byte);
}

fn expect_unit(provider: *TestProvider, unit: Unit) !void {
    try std.testing.expectEqual(null, try provider.interface().step());
    try std.testing.expectEqual(unit, provider.last_unit());
}

test "crypto: last_unit names each unit kind in sequence" {
    var pool: entropy.TestPool = .{};
    pool.start();
    feed_scalar(&pool, scalar(1));
    var provider: TestProvider = .{ .pool = &pool };
    const crypto = provider.interface();
    for ([_]SMP_Crypto.Job{ .key_pair, .{ .dh = .{ .private = scalar(1), .peer = base_point } } }) |request| {
        try crypto.start(request);
        switch (request) {
            .key_pair => try expect_unit(&provider, .draw),
            .dh => for (0..14) |_| try expect_unit(&provider, .table),
        }
        for (0..64) |window| {
            if (window != 0) for (0..4) |_| try expect_unit(&provider, .dbl);
            try expect_unit(&provider, .add);
        }
        for (0..32) |_| try expect_unit(&provider, .invert);
        const result = (try crypto.step()).?;
        try std.testing.expectEqual(.encode, provider.last_unit());
        switch (request) {
            .key_pair => try std.testing.expectEqual(SMP_Crypto.KeyPair{
                .public = base_point,
                .private = scalar(1),
            }, result.key_pair),
            .dh => try std.testing.expectEqual(base_point.x, result.dh),
        }
        try expect_wiped(&provider);
    }
}
