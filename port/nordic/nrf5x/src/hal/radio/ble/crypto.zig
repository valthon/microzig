//! Foreground SMP crypto for the nRF52840.
const std = @import("std");
const microzig = @import("microzig");
const SMP_Crypto = microzig.drivers.base.SMP_Crypto;
const entropy = @import("entropy.zig");
const software_p256 = @import("p256_job.zig");
pub const cc310_job = @import("cc310_job.zig");
const p256 = if (!@import("builtin").is_test and microzig.options.hal.cc310_p256)
    cc310_job.BackendWithInvertCount(microzig.hal.cc310.p256, microzig.options.hal.cc310_invert_units orelse cc310_job.invert_units)
else
    software_p256;

const trng_mode = if (@import("builtin").is_test) .off else microzig.options.hal.cc310_trng;

pub const Unit = p256.Unit;
pub fn BenchProvider(comptime count: usize) type {
    return ProviderFor(entropy.Pool, null, cc310_job.BackendWithInvertCount(microzig.hal.cc310.p256, count));
}
/// The standalone P-256 self-test runs with MPSL off.
pub const P256_Provider = ProviderWith(entropy.Pool, null);

const Block = [16]u8;
const EncryptBlock = fn (*const Block, *const Block, *Block) void;

pub fn MpslProvider(comptime bindings: type) type {
    return ProviderWith(entropy.Pool, struct {
        fn encrypt(key: *const Block, cleartext: *const Block, ciphertext: *Block) void {
            // nrfxlib mpsl_ecb.h: use local RAM and retain the default big-endian order.
            bindings.mpsl_ecb_block_encrypt_extended(key, cleartext, ciphertext, bindings.MPSL_ECB_CLEARTEXT_IN_LOCAL_RAM);
        }
    }.encrypt);
}

fn ProviderWith(comptime Pool: type, comptime encrypt_block: ?*const EncryptBlock) type {
    return ProviderFor(Pool, encrypt_block, p256);
}

fn ProviderFor(comptime Pool: type, comptime encrypt_block: ?*const EncryptBlock, comptime Backend: type) type {
    return struct {
        const JobUnit = Backend.Unit;
        const Self = @This();
        const Job = struct {
            kind: std.meta.Tag(SMP_Crypto.Job),
            work: Backend.Job,
            draw_deadline: ?u64 = null,
        };

        /// The BLE owner makes the pool available after successful init (step 8).
        /// A null pool marks MPSL unavailable. DH can still run without the pool.
        pool: ?*Pool = null,
        job: Job = undefined,
        active: bool = false,
        unit: ?JobUnit = null,

        pub fn interface(self: *Self) SMP_Crypto {
            return .{ .ptr = self, .vtable = &.{
                .random_fn = random,
                .encrypt_fn = encrypt,
                .start_fn = start,
                .step_fn = step,
                .cancel_fn = cancel,
            } };
        }

        /// Reports the last step, including a draw that was short or timed out.
        pub fn last_unit(self: *const Self) ?JobUnit {
            return self.unit;
        }

        fn random(ctx: *anyopaque, out: []u8) SMP_Crypto.Error!void {
            const self: *Self = @ptrCast(@alignCast(ctx));
            const pool = self.pool orelse return error.CryptoFailed;
            if (comptime trng_mode == .collect) try check_trng();
            pool.take(out) catch return error.CryptoFailed;
            if (comptime trng_mode != .off) _ = microzig.hal.cc310.trng.mix(out);
        }

        fn encrypt(ctx: *anyopaque, key: *const Block, block: *const Block) SMP_Crypto.Error!Block {
            const run = encrypt_block orelse return error.CryptoFailed;
            const self: *Self = @ptrCast(@alignCast(ctx));
            if (self.pool == null) return error.CryptoFailed;
            var staging = struct { key: Block, block: Block, result: Block }{
                .key = key.*,
                .block = block.*,
                .result = undefined,
            };
            defer std.crypto.secureZero(u8, std.mem.asBytes(&staging));
            run(&staging.key, &staging.block, &staging.result);
            return staging.result;
        }

        fn start(ctx: *anyopaque, request: SMP_Crypto.Job) SMP_Crypto.Error!void {
            const self: *Self = @ptrCast(@alignCast(ctx));
            std.debug.assert(!self.active);
            switch (request) {
                .key_pair => {
                    if (self.pool == null) return error.CryptoFailed;
                    self.job = .{ .kind = .key_pair, .work = Backend.Job.start_key_pair() };
                },
                .dh => |args| {
                    const peer: Backend.Coordinates = .{ .x = args.peer.x, .y = args.peer.y };
                    self.job = .{
                        .kind = .dh,
                        .work = Backend.Job.start_dh(args.private, peer) catch return error.CryptoFailed,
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
            const point = (if (unit == .draw) draw: {
                const pool = self.pool orelse return error.CryptoFailed;
                if (comptime trng_mode == .collect) try check_trng();
                var candidate: Backend.Scalar = undefined;
                const ready = pool.take_whole(&candidate, &self.job.draw_deadline) catch return error.CryptoFailed;
                if (!ready) return null;
                defer std.crypto.secureZero(u8, &candidate);
                if (comptime trng_mode != .off) _ = microzig.hal.cc310.trng.mix(&candidate);
                break :draw self.job.work.step(.{ .context = &candidate, .take = read_candidate });
            } else self.job.work.step(null)) catch return error.CryptoFailed;
            const coordinates = point orelse return null;
            const result: SMP_Crypto.Result = switch (self.job.kind) {
                .key_pair => .{ .key_pair = .{
                    .public = .{ .x = coordinates.x, .y = coordinates.y },
                    .private = self.job.work.scalar,
                } },
                .dh => .{ .dh = coordinates.x },
            };
            self.clear_job();
            return result;
        }

        /// Use a preselected scalar for the benchmark draw. Every later unit
        /// runs through the production provider step.
        pub fn bench_step_with_candidate(self: *Self, candidate: *const Backend.Scalar) SMP_Crypto.Error!?SMP_Crypto.Result {
            std.debug.assert(self.active);
            if (self.job.work.next_unit != .draw) return step(self);
            errdefer self.clear_job();
            self.unit = .draw;
            const point = self.job.work.step(.{ .context = @constCast(candidate), .take = read_candidate }) catch
                return error.CryptoFailed;
            std.debug.assert(point == null);
            return null;
        }

        fn check_trng() SMP_Crypto.Error!void {
            if (microzig.hal.cc310.trng.health().failure != null) return error.CryptoFailed;
        }

        fn read_candidate(ctx: ?*anyopaque) ?Backend.Scalar {
            const candidate: *const Backend.Scalar = @ptrCast(@alignCast(ctx.?));
            return candidate.*;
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

pub const TestProvider = ProviderWith(entropy.TestPool, test_encrypt);

fn test_encrypt(key: *const Block, block: *const Block, out: *Block) void {
    for (out, key, block) |*byte, k, b| byte.* = k ^ b;
}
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

test "entropy: random_fn fails when the final byte arrives after the deadline" {
    var pool: entropy.TestPool = .{};
    pool.start();
    entropy.feed_byte(&pool, 7);
    const one_byte_deadline_us = 3968;
    pool.regs.tick_us = one_byte_deadline_us - 1;
    pool.regs.late_byte = .{ .before_us = one_byte_deadline_us - 1, .value = 8 };
    var provider: TestProvider = .{ .pool = &pool };
    var out: [2]u8 = @splat(0xff);
    const resets = entropy.reset_count_for_test();

    try std.testing.expectError(error.CryptoFailed, provider.interface().random(&out));

    try std.testing.expectEqual(@as(usize, 1), pool.regs.late_injections);
    try std.testing.expectEqual(@as(usize, 2), pool.regs.clock_reads);
    try std.testing.expectEqual(resets, entropy.reset_count_for_test());
    try std.testing.expectEqual(@as(u32, 2), pool.head);
    try std.testing.expectEqual(@as(u32, 1), pool.tail);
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

test "crypto: the draw fails when the final candidate byte arrives after the deadline" {
    var pool: entropy.TestPool = .{};
    pool.start();
    for (0..31) |_| entropy.feed_byte(&pool, 0);
    var provider: TestProvider = .{ .pool = &pool };
    const crypto = provider.interface();
    try crypto.start(.key_pair);
    try std.testing.expectEqual(null, try crypto.step());
    const draw_deadline_us = 63_488;
    pool.regs.clock_us = draw_deadline_us - 1;
    pool.regs.late_byte = .{ .before_us = draw_deadline_us - 1, .value = 1 };

    try std.testing.expectError(error.CryptoFailed, crypto.step());

    try std.testing.expectEqual(@as(usize, 1), pool.regs.late_injections);
    try std.testing.expectEqual(@as(usize, 2), pool.regs.clock_reads);
    try std.testing.expectEqual(.draw, provider.last_unit());
    try std.testing.expectEqual(@as(u32, 32), pool.head);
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
            .dh => for (0..7) |_| {
                try expect_unit(&provider, .table);
                try expect_unit(&provider, .table);
                try expect_unit(&provider, .table_finish);
            },
        }
        for (0..64) |window| {
            if (window != 0) for (0..4) |_| try expect_unit(&provider, .dbl);
            try expect_unit(&provider, .add);
            try expect_unit(&provider, .add_finish);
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

test "crypto: benchmark draw uses the supplied scalar with an empty entropy pool" {
    var pool: entropy.TestPool = .{};
    pool.start();
    var provider: TestProvider = .{ .pool = &pool };
    const iface = provider.interface();
    try iface.start(.key_pair);
    var candidate: p256.Scalar = @splat(0);
    candidate[31] = 1;
    try std.testing.expectEqual(null, try provider.bench_step_with_candidate(&candidate));
    try std.testing.expectEqual(.draw, provider.last_unit());
    try std.testing.expectEqual(.add, provider.job.work.next_unit);
    try std.testing.expectEqual(candidate, provider.job.work.scalar);
    try std.testing.expectEqual(@as(u32, 0), pool.tail);
}
