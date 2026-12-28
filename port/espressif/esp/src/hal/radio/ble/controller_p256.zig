//! The BLE controller's P-256 hooks, `abi.ExtFuncs.ecc_key` and `.ecc_dh`, through which the C6
//! and H2 controllers answer an external host's HCI LE Read Local P-256 Public Key and LE Generate
//! DHKey commands. The Zig host's SMP never sends either: it runs P-256 through the
//! `SecurityProvider`. An image installs the HAL's hooks, `smp_hardware.zig:controller_key` and
//! `controller_dh`, only when it sets `hal.radio.ble_controller_p256`, and `Declined` otherwise.
const std = @import("std");
const microzig = @import("microzig");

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
