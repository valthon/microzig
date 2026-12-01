//! ESP32-C6 and ESP32-H2 AES and P-256 adapter. Hardware verifies curve membership before multiplication.
//! Scalars/points are big endian in hal.ecc; SMP encoding is handled separately.
const std = @import("std");
const aes = @import("../../aes.zig");
const ecc = @import("../../ecc.zig");
const rng = @import("../../rng.zig");
const chip = @import("../../compatibility.zig").chip;
const callbacks = @import("../callback_context.zig");
const controller = @import("controller.zig");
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
        try random(out);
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
        if (!can_use_keys()) return error.CryptoFailed;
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

fn can_use_keys() bool {
    return !callbacks.in_isr() and controller.key_material_enabled();
}

fn random(out: []u8) SMP_Crypto.Error!void {
    if (!can_use_keys()) return error.CryptoFailed;
    const sample = if (chip == .esp32_h2) rng.ble_random_u32 else rng.c6_ble_random_u32;
    var i: usize = 0;
    while (i < out.len) {
        var bytes: [4]u8 = undefined;
        std.mem.writeInt(u32, &bytes, sample() catch return error.CryptoFailed, .little);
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
        try random(&private);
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
    if (!can_use_keys()) return error.CryptoFailed;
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
// IDF v6.1.1 bt.c uses little-endian coordinates, private scalar and shared X
// at the controller ABI boundary. esp_ecc_gen_* returns -1 when unavailable,
// and ble_sm_alg_gen_* returns BLE_SM_KEY_ERR on crypto failure.
const sm_key_err = 0x17;
pub fn controller_key(public: [*]u8, private: [*]u8) callconv(.c) c_int {
    return write_key(public, private, can_use_keys(), key_pair);
}
fn write_key(public: [*]u8, private: [*]u8, available: bool, comptime generate: fn () SMP_Crypto.Error!SMP_Crypto.KeyPair) c_int {
    if (!available) return -1;
    var pair = generate() catch return sm_key_err;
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
    return write_dh(x, y, private, out, can_use_keys(), dh);
}
fn write_dh(x: [*]const u8, y: [*]const u8, private: [*]const u8, out: [*]u8, available: bool, comptime derive: fn ([32]u8, SMP_Crypto.Point) SMP_Crypto.Error![32]u8) c_int {
    if (!available) return -1;
    var secret = private[0..32].*;
    defer std.crypto.secureZero(u8, &secret);
    std.mem.reverse(u8, &secret);
    var peer: SMP_Crypto.Point = .{ .x = x[0..32].*, .y = y[0..32].* };
    std.mem.reverse(u8, &peer.x);
    std.mem.reverse(u8, &peer.y);
    var shared = derive(secret, peer) catch return sm_key_err;
    defer std.crypto.secureZero(u8, &shared);
    out[0..32].* = shared;
    std.mem.reverse(u8, out[0..32]);
    return 0;
}

pub fn test_failures() !void {
    const Failure = struct {
        fn key() SMP_Crypto.Error!SMP_Crypto.KeyPair {
            return error.CryptoFailed;
        }
        fn shared(_: [32]u8, _: SMP_Crypto.Point) SMP_Crypto.Error![32]u8 {
            return error.CryptoFailed;
        }
    };
    var pub_key: [64]u8 = @splat(0);
    var priv_key: [32]u8 = @splat(0);
    var out: [32]u8 = @splat(0);
    const expect = std.testing.expectEqual;
    for ([_]bool{ false, true }, [_]c_int{ -1, sm_key_err }) |available, rc| {
        try expect(rc, write_key(&pub_key, &priv_key, available, Failure.key));
        try expect(rc, write_dh(&priv_key, &priv_key, &priv_key, &out, available, Failure.shared));
    }
}
