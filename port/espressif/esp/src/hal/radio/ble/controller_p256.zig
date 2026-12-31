//! The BLE controller's P-256 hooks, `abi.ExtFuncs.ecc_key` and `.ecc_dh`, through which the C6
//! and H2 controllers answer an external host's HCI LE Read Local P-256 Public Key and LE Generate
//! DHKey commands. The Zig host's SMP never sends either: it runs P-256 through the
//! `SecurityProvider`. An image installs the HAL's hooks, `smp_hardware.zig:controller_key` and
//! `controller_dh`, only when it sets `hal.radio.ble_controller_p256`, and `Declined` otherwise.
//! The HAL's hooks are `Hooks`, the SMP's P-256 on `hal.ecc.multiply_secret` (`smp_p256.zig`;
//! docs/design/esp-ecc-blinding.md, BLE SMP adapter and Secret policy): they run the image's
//! secret policy, and every failure, `UnsupportedRevision` included, is `sm_key_err`.
const std = @import("std");
const builtin = @import("builtin");
const microzig = @import("microzig");
const ecc = @import("../../ecc.zig");
const smp_p256 = @import("smp_p256.zig");

const log = std.log.scoped(.esp_ble);

/// `hal.radio.ble_controller_p256`. A host-test root whose options leave the field out builds the
/// default.
pub const enabled = blk: {
    const radio = microzig.options.hal.radio;
    break :blk @hasField(@TypeOf(radio), "ble_controller_p256") and radio.ble_controller_p256;
};

/// IDF v6.1.1 `esp_ecc_gen_key_pair`/`esp_ecc_gen_dh_key` return -1 when P-256 is unavailable. The
/// C6 and H2 controllers (`ble_ll_hci.c`, libble_app.a in the pinned esp-wifi-sys) then answer the
/// command with an HCI Command Status event of status Unknown HCI Command (0x01), the answer
/// Bluetooth Core v6.2 Vol 4 Part E §4.5.1 requires for a command the controller does not support.
pub const unavailable: c_int = -1;
/// IDF v6.1.1 `ble_sm_alg_gen_key_pair`/`ble_sm_alg_gen_dhkey` return BLE_SM_KEY_ERR on a crypto
/// failure. The controllers answer it as they answer `unavailable`.
pub const sm_key_err: c_int = 0x17;
/// Invalid HCI Command Parameters (Core v6.2 Vol 1 Part F §2.18), for a peer key off the curve.
/// The controllers report it as LE Generate DHKey's status and set every DH_Key octet to 0xFF, as
/// Vol 4 Part E §7.7.65.9 requires for an invalid remote key.
pub const invalid_parameters: c_int = 0x12;

/// The hooks of an image without `hal.radio.ble_controller_p256`. Each declines without reading or
/// writing its arguments and logs one warning that names the option.
pub const Declined = struct {
    pub fn key(_: [*]u8, _: [*]u8) callconv(.c) c_int {
        log.warn("HCI LE Read Local P-256 Public Key declined: set hal.radio.ble_controller_p256 to answer it", .{});
        return unavailable;
    }

    pub fn dh(_: [*]const u8, _: [*]const u8, _: [*]const u8, _: [*]u8) callconv(.c) c_int {
        log.warn("HCI LE Generate DHKey declined: set hal.radio.ble_controller_p256 to answer it", .{});
        return unavailable;
    }
};

/// The hooks of an image with `hal.radio.ble_controller_p256`: the SMP's P-256 over `random` (as
/// `smp_p256.Operations` takes it). While `available()` is false both return `unavailable` and
/// touch nothing. IDF v6.1.1 bt.c passes coordinates, the private scalar and the shared X
/// little-endian; `smp_p256` and `hal.ecc` take them big-endian.
pub fn Hooks(comptime random: anytype, comptime available: fn () bool) type {
    return struct {
        const p256 = smp_p256.Operations(random);

        /// A fresh key pair (`smp_p256` key_pair), written only on success.
        pub fn key(public: [*]u8, private: [*]u8) callconv(.c) c_int {
            if (!available()) return unavailable;
            var secret: [32]u8 = undefined;
            defer std.crypto.secureZero(u8, &secret);
            var point: [64]u8 = undefined;
            p256.key_pair(&secret, &point) catch return sm_key_err;
            reversed(public[0..32], point[0..32]);
            reversed(public[32..64], point[32..64]);
            reversed(private[0..32], &secret);
            return 0;
        }

        /// The x of private·(x, y), after `hal.ecc.verify` has checked the peer's key; `out` is
        /// written only on success.
        pub fn dh(x: [*]const u8, y: [*]const u8, private: [*]const u8, out: [*]u8) callconv(.c) c_int {
            if (!available()) return unavailable;
            var peer: [64]u8 = undefined;
            reversed(peer[0..32], x[0..32]);
            reversed(peer[32..64], y[0..32]);
            const valid = ecc.verify(.p256, .{ .x = peer[0..32].*, .y = peer[32..64].* }) catch return sm_key_err;
            if (!valid) return invalid_parameters;
            var secret: [32]u8 = undefined;
            defer std.crypto.secureZero(u8, &secret);
            reversed(&secret, private[0..32]);
            var shared: [32]u8 = undefined;
            defer std.crypto.secureZero(u8, &shared);
            p256.shared_x(&secret, &peer, &shared) catch return sm_key_err;
            reversed(out[0..32], &shared);
            return 0;
        }
    };
}

fn reversed(out: *[32]u8, in: *const [32]u8) void {
    for (out, 0..) |*byte, i| byte.* = in[31 - i];
}

/// `table`, the ext-funcs table of an image built without the option, declines both commands
/// without touching their buffers.
pub fn test_declined(table: anytype) !void {
    comptime std.debug.assert(!enabled);
    var public: [64]u8 = @splat(0xaa);
    var private: [32]u8 = @splat(0xbb);
    var out: [32]u8 = @splat(0xcc);
    try std.testing.expectEqual(unavailable, table.ecc_key(&public, &private));
    try std.testing.expectEqual(unavailable, table.ecc_dh(&public, public[32..], &private, &out));
    try std.testing.expect(std.mem.allEqual(u8, &public, 0xaa));
    try std.testing.expect(std.mem.allEqual(u8, &private, 0xbb));
    try std.testing.expect(std.mem.allEqual(u8, &out, 0xcc));
}

// Host tests of `Hooks` on the register model of each chip (`test_ecc.zig`).

const testing = std.testing;
const fake = if (builtin.is_test) @import("microzig").ecc_test else struct {};
const owner = @import("../../ecc/owner.zig");
const Std = std.crypto.ecc.P256;

const TestSource = struct {
    var on = true;
    var fail = false;
    var next: u8 = 0x21;

    fn reset() void {
        on = true;
        fail = false;
        next = 0x21;
    }

    fn fill(buf: []u8) error{Failed}!void {
        if (fail) return error.Failed;
        for (buf) |*b| {
            b.* = next;
            next +%= 0x4d;
        }
    }

    fn available() bool {
        return on;
    }
};

const test_hooks = Hooks(TestSource.fill, TestSource.available);

fn reset_all() void {
    fake.reset();
    TestSource.reset();
    ecc.test_support.reset();
    ecc.test_support.board(0, 0, false);
}

fn little(big: *const [32]u8) [32]u8 {
    var out: [32]u8 = undefined;
    reversed(&out, big);
    return out;
}

/// No START was given `private`, and the engine was released zeroed.
fn expect_blinded(private: *const [32]u8, starts: u32) !void {
    try testing.expectEqual(starts, fake.model.starts);
    for (fake.model.start_scalars[0..starts]) |k| try testing.expect(!std.mem.eql(u8, &k, private));
    try testing.expect(fake.model.zero_at_power_down);
    try testing.expect(fake.model.powered_down);
    try testing.expect(!owner.is_owned());
}

test "the opt-in key hook returns private·G little-endian from blinded engine calls" {
    reset_all();
    var public: [64]u8 = undefined;
    var private: [32]u8 = undefined;
    try testing.expectEqual(0, test_hooks.key(&public, &private));
    const secret = little(&private);
    const expected = (try Std.basePoint.mul(secret, .big)).affineCoordinates();
    try testing.expectEqualSlices(u8, &little(&expected.x.toBytes(.big)), public[0..32]);
    try testing.expectEqualSlices(u8, &little(&expected.y.toBytes(.big)), public[32..64]);
    try expect_blinded(&secret, 2);
}

test "the opt-in DH hook verifies the peer, then returns the shared x little-endian from blinded calls" {
    reset_all();
    const peer_scalar: [32]u8 = @as([31]u8, @splat(0x37)) ++ .{0x05};
    const peer = (try Std.basePoint.mul(peer_scalar, .big)).affineCoordinates();
    const secret: [32]u8 = @as([31]u8, @splat(0x5a)) ++ .{0x01};
    const x = little(&peer.x.toBytes(.big));
    const y = little(&peer.y.toBytes(.big));
    const private = little(&secret);
    var out: [32]u8 = undefined;
    try testing.expectEqual(0, test_hooks.dh(&x, &y, &private, &out));
    const shared = (try (try Std.basePoint.mul(peer_scalar, .big)).mul(secret, .big)).affineCoordinates();
    try testing.expectEqualSlices(u8, &little(&shared.x.toBytes(.big)), &out);
    // One verification, then the two blinded calls.
    try expect_blinded(&secret, 3);
}

test "the opt-in DH hook answers an off-curve peer with Invalid HCI Command Parameters" {
    reset_all();
    var x: [32]u8 = @splat(0);
    x[0] = 1;
    const y: [32]u8 = @splat(0);
    const private = little(&(@as([31]u8, @splat(0x5a)) ++ .{0x01}));
    var out: [32]u8 = @splat(0xcc);
    try testing.expectEqual(invalid_parameters, test_hooks.dh(&x, &y, &private, &out));
    try testing.expect(std.mem.allEqual(u8, &out, 0xcc));
    // The verification only.
    try testing.expectEqual(1, fake.model.starts);
}

test "the opt-in hooks return -1 while unavailable and sm_key_err on a failure, writing nothing" {
    const peer_scalar: [32]u8 = @as([31]u8, @splat(0x37)) ++ .{0x05};
    const peer = (try Std.basePoint.mul(peer_scalar, .big)).affineCoordinates();
    const x = little(&peer.x.toBytes(.big));
    const y = little(&peer.y.toBytes(.big));
    const private = little(&(@as([31]u8, @splat(0x5a)) ++ .{0x01}));
    for ([_]bool{ false, true }, [_]c_int{ unavailable, sm_key_err }) |on, rc| {
        reset_all();
        TestSource.on = on;
        TestSource.fail = true;
        var public: [64]u8 = @splat(0xaa);
        var secret: [32]u8 = @splat(0xbb);
        var out: [32]u8 = @splat(0xcc);
        try testing.expectEqual(rc, test_hooks.key(&public, &secret));
        try testing.expectEqual(rc, test_hooks.dh(&x, &y, &private, &out));
        try testing.expect(std.mem.allEqual(u8, &public, 0xaa));
        try testing.expect(std.mem.allEqual(u8, &secret, 0xbb));
        try testing.expect(std.mem.allEqual(u8, &out, 0xcc));
        try testing.expect(!owner.is_owned());
    }
}

test "the opt-in hooks run the image's policy: the H2 default from 1.2 gives the engine the key" {
    reset_all();
    ecc.test_support.board(1, 2, false);
    defer ecc.test_support.board(0, 0, false);
    var public: [64]u8 = undefined;
    var private: [32]u8 = undefined;
    try testing.expectEqual(0, test_hooks.key(&public, &private));
    const secret = little(&private);
    const expected = (try Std.basePoint.mul(secret, .big)).affineCoordinates();
    try testing.expectEqualSlices(u8, &little(&expected.x.toBytes(.big)), public[0..32]);
    if (comptime @import("../../compatibility.zig").chip == .esp32_h2) {
        try testing.expectEqual(1, fake.model.starts);
        try testing.expectEqualSlices(u8, &secret, &fake.model.start_scalars[0]);
    } else try expect_blinded(&secret, 2);
}
