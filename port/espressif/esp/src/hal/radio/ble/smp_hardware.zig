//! C6 AES and P-256 adapter. Hardware verifies curve membership before multiplication.
//! Scalars/points are big endian in hal.ecc; SMP encoding is handled separately.
const std = @import("std");
const aes = @import("../../aes.zig");
const ecc = @import("../../ecc.zig");
const osi = @import("../osi.zig");
const SMP_Crypto = @import("microzig").drivers.base.SMP_Crypto;

pub const Provider = struct {
    job: ?SMP_Crypto.Job = null,

    pub fn interface(self: *Provider) SMP_Crypto {
        return .{ .ptr = self, .vtable = &.{
            .random_fn = fill_random,
            .encrypt_fn = encrypt,
            .start_fn = start,
            .step_fn = step,
            .cancel_fn = cancel,
        } };
    }
    fn fill_random(_: *anyopaque, out: []u8) SMP_Crypto.Error!void {
        random(out);
    }
    fn encrypt(_: *anyopaque, key: *const [16]u8, block: *const [16]u8) SMP_Crypto.Error![16]u8 {
        var staging = struct { key: [16]u8, block: [16]u8, result: [16]u8 }{
            .key = key.*,
            .block = block.*,
            .result = undefined,
        };
        defer std.crypto.secureZero(u8, std.mem.asBytes(&staging));
        var iv: [16]u8 = @splat(0);
        aes.crypt(&staging.key, .ecb, .encrypt, &iv, &staging.block, &staging.result) catch return error.CryptoFailed;
        return staging.result;
    }
    fn start(ctx: *anyopaque, job: SMP_Crypto.Job) SMP_Crypto.Error!void {
        const self: *Provider = @ptrCast(@alignCast(ctx));
        std.debug.assert(self.job == null);
        if (job == .dh) {
            const peer = job.dh.peer;
            const valid = ecc.verify(.p256, .{ .x = peer.x, .y = peer.y }) catch return error.CryptoFailed;
            if (!valid) return error.CryptoFailed;
        }
        self.job = job;
    }
    fn step(ctx: *anyopaque) SMP_Crypto.Error!?SMP_Crypto.Result {
        const self: *Provider = @ptrCast(@alignCast(ctx));
        const job = if (self.job) |*job| job else unreachable;
        defer self.clear_job();
        return switch (job.*) {
            .key_pair => .{ .key_pair = try key_pair() },
            .dh => |*args| .{ .dh = try dh(args.private, args.peer) },
        };
    }
    fn cancel(ctx: *anyopaque) void {
        const self: *Provider = @ptrCast(@alignCast(ctx));
        self.clear_job();
    }
    fn clear_job(self: *Provider) void {
        if (self.job) |*job| {
            if (job.* == .dh) std.crypto.secureZero(u8, std.mem.asBytes(&job.dh));
        }
        self.job = null;
    }
};

fn random(out: []u8) void {
    var i: usize = 0;
    while (i < out.len) {
        var bytes: [4]u8 = undefined;
        std.mem.writeInt(u32, &bytes, osi.rand(), .little);
        const len = @min(4, out.len - i);
        @memcpy(out[i..][0..len], bytes[0..len]);
        i += len;
    }
}
fn key_pair() SMP_Crypto.Error!SMP_Crypto.KeyPair {
    const generator: ecc.Point(.p256) = .{
        .x = hex("6b17d1f2e12c4247f8bce6e563a440f277037d812deb33a0f4a13945d898c296"),
        .y = hex("4fe342e2fe1a7f9b8ee7eb4a7c0f9e162bce33576b315ececbb6406837bf51f5"),
    };
    var private: [32]u8 = undefined;
    defer std.crypto.secureZero(u8, &private);
    for (0..16) |_| {
        random(&private);
        if (std.mem.eql(u8, &private, &hex("3f49f6d4a3c55f3874c9b3e3d2103f504aff607beb40b7995899b8a6cd3c1abd"))) continue;
        const point = ecc.multiply(.p256, private, generator) catch |err| switch (err) {
            error.InvalidScalar => continue,
            else => return error.CryptoFailed,
        };
        return .{ .public = .{ .x = point.x, .y = point.y }, .private = private };
    }
    return error.CryptoFailed;
}
fn dh(private: [32]u8, peer: SMP_Crypto.Point) SMP_Crypto.Error![32]u8 {
    const point = ecc.multiply(.p256, private, .{ .x = peer.x, .y = peer.y }) catch return error.CryptoFailed;
    return point.x;
}
fn hex(comptime literal: []const u8) [32]u8 {
    return comptime blk: {
        var bytes: [32]u8 = undefined;
        _ = std.fmt.hexToBytes(&bytes, literal) catch unreachable;
        break :blk bytes;
    };
}
/// IDF v5.5.1 bt.c ble_sm_alg_gen_key_pair/gen_dhkey use little-endian
/// coordinates, private scalar and shared X at the controller ABI boundary.
pub fn controller_key(public: [*]u8, private: [*]u8) callconv(.c) c_int {
    var pair = key_pair() catch return -1;
    defer std.crypto.secureZero(u8, &pair.private);
    public[0..32].* = pair.public.x;
    public[32..64].* = pair.public.y;
    private[0..32].* = pair.private;
    std.mem.reverse(u8, public[0..32]);
    std.mem.reverse(u8, public[32..64]);
    std.mem.reverse(u8, private[0..32]);
    return 0;
}
pub fn controller_dh(x: [*]const u8, y: [*]const u8, private: [*]const u8, out: [*]u8) callconv(.c) c_int {
    var secret = private[0..32].*;
    defer std.crypto.secureZero(u8, &secret);
    std.mem.reverse(u8, &secret);
    var peer: SMP_Crypto.Point = .{ .x = x[0..32].*, .y = y[0..32].* };
    std.mem.reverse(u8, &peer.x);
    std.mem.reverse(u8, &peer.y);
    var shared = dh(secret, peer) catch return -1;
    defer std.crypto.secureZero(u8, &shared);
    out[0..32].* = shared;
    std.mem.reverse(u8, out[0..32]);
    return 0;
}
