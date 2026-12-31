//! ESP32-C6 and ESP32-H2 AES and P-256 adapter. The private key reaches the ECC engine only
//! through `smp_p256.zig`, on `hal.ecc.multiply_secret` by the image's secret policy
//! (docs/design/esp-ecc-blinding.md, BLE SMP adapter and Secret policy);
//! the peer's public key is checked with `hal.ecc.verify` first. Scalars/points are big endian in
//! hal.ecc; SMP encoding is handled separately.
const std = @import("std");
const aes = @import("../../aes.zig");
const ecc = @import("../../ecc.zig");
const rng = @import("../../rng.zig");
const chip = @import("../../compatibility.zig").chip;
const callbacks = @import("../callback_context.zig");
const controller = @import("controller.zig");
const SMP_Crypto = @import("microzig").drivers.base.SMP_Crypto;
const p256 = @import("smp_p256.zig").Operations(random);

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
        if (job == .dh) try verify_peer(&job.dh.peer);
        self.job = job;
    }
    fn step(ctx: *anyopaque) SMP_Crypto.Error!?SMP_Crypto.Result {
        const self: *Provider = @ptrCast(@alignCast(ctx));
        const job = if (self.job) |*job| job else unreachable;
        defer self.clear_job();
        return switch (job.*) {
            .key_pair => .{ .key_pair = try key_pair() },
            .dh => |*args| .{ .dh = try dh(&args.private, &args.peer) },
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
    var private: [32]u8 = undefined;
    defer std.crypto.secureZero(u8, &private);
    var public: [64]u8 = undefined;
    try p256.key_pair(&private, &public);
    return .{ .public = .{ .x = public[0..32].*, .y = public[32..64].* }, .private = private };
}
/// The peer's key is public; `hal.ecc.verify` is the check `multiply_secret` requires.
fn verify_peer(peer: *const SMP_Crypto.Point) SMP_Crypto.Error!void {
    const valid = ecc.verify(.p256, .{ .x = peer.x, .y = peer.y }) catch return error.CryptoFailed;
    if (!valid) return error.CryptoFailed;
}
/// `peer` has passed `verify_peer`.
fn dh(private: *const [32]u8, peer: *const SMP_Crypto.Point) SMP_Crypto.Error![32]u8 {
    if (!can_use_keys()) return error.CryptoFailed;
    const point = peer.x ++ peer.y;
    var shared: [32]u8 = undefined;
    defer std.crypto.secureZero(u8, &shared);
    try p256.shared_x(private, &point, &shared);
    return shared;
}
/// The controller's P-256 hooks, which an image installs only with `hal.radio.ble_controller_p256`.
pub const controller_key = controller_hooks.key;
pub const controller_dh = controller_hooks.dh;
const controller_hooks = @import("controller_p256.zig").Hooks(random, can_use_keys);
