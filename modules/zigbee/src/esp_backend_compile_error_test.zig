//! Each build case compiles this file for the firmware target with one `case`
//! selected; build.zig expects the compile error that case names. The ESP
//! backend's attribute-identity and peer-write rules are unit-tested through
//! `map.check_identity` and `map.check_peer_writes`; these cases prove they
//! fail the build.
const std = @import("std");
const zcl = @import("zcl.zig");
const clusters = zcl.clusters;
const dev = @import("device.zig");
const app = @import("application.zig");
const Backend = @import("esp_backend.zig").Backend;
const case = @import("case").name;

const custom_id: u16 = 0xfc00;
const level = zcl.attribute(u8, .{ .cluster = custom_id, .id = 0x0000, .name = "level", .data_type = .uint8, .access = .{ .write = true }, .mandatory = true, .default = 1, .min = 1, .max = 9 });
const vendor_level = zcl.attribute(u8, .{ .cluster = custom_id, .id = 0x0000, .manufacturer = 0x1234, .name = "vendor_level", .data_type = .uint8, .access = .{ .write = true }, .min = 10, .max = 20 });
const code_zero = zcl.attribute(u8, .{ .cluster = custom_id, .id = 0x0001, .manufacturer = 0x0000, .name = "code_zero", .data_type = .uint8 });
const custom: zcl.Cluster = .{ .id = custom_id, .revision = 1, .name = "custom", .attributes = &.{ level, vendor_level, code_zero } };

// The core keeps one command list per custom cluster id and side.
const set: zcl.Command = .{ .cluster = custom_id, .id = 0x00, .name = "set" };
const ping: zcl.Command = .{ .cluster = custom_id, .id = 0x01, .name = "ping" };
const commands_both: zcl.Cluster = blk: {
    var cluster = custom;
    cluster.commands = &.{ set, ping };
    break :blk cluster;
};
const commands_one: zcl.Cluster = blk: {
    var cluster = custom;
    cluster.commands = &.{set};
    break :blk cluster;
};

const vendor_on_time = zcl.attribute(u16, .{ .cluster = 0x0006, .id = 0x4001, .manufacturer = 0x1234, .name = "vendor_on_time", .data_type = .uint16, .access = .{ .write = true } });
const on_off: zcl.Cluster = blk: {
    var cluster = clusters.on_off.cluster;
    cluster.attributes = cluster.attributes ++ &[_]zcl.Attribute{vendor_on_time};
    break :blk cluster;
};

// A peer's write to a cluster below 0x8000 is checked by the core against the
// descriptor's type and access only.
const vendor_dial = zcl.attribute(u8, .{ .cluster = 0x0006, .id = 0x5000, .manufacturer = 0x1234, .name = "vendor_dial", .data_type = .uint8, .access = .{ .write = true }, .min = 1, .max = 9 });
const on_off_dial: zcl.Cluster = blk: {
    var cluster = clusters.on_off.cluster;
    cluster.attributes = cluster.attributes ++ &[_]zcl.Attribute{vendor_dial};
    break :blk cluster;
};

fn is(comptime name: []const u8) bool {
    return comptime std.mem.eql(u8, case, name);
}

const servers: []const dev.ClusterInstance = if (is("esp_shared_custom_id"))
    &.{dev.instance(custom, .server, .{ .vendor_level = 15 })}
else if (is("esp_shared_standard_id"))
    &.{dev.instance(on_off, .server, .{ .on_time = 1, .vendor_on_time = 2 })}
else if (is("esp_manufacturer_zero"))
    &.{dev.instance(custom, .server, .{ .code_zero = 1 })}
else if (is("esp_peer_range_added"))
    &.{dev.instance(on_off_dial, .server, .{ .vendor_dial = 5 })}
else if (is("esp_peer_range_core"))
    &.{clusters.level_control.instance(.{ .on_transition_time = 5 })}
else if (is("esp_peer_boolean"))
    &.{clusters.basic.instance(.{ .device_enabled = true })}
else if (is("esp_peer_string"))
    &.{clusters.basic.instance(.{ .location_description = .init("hall") })}
else if (is("esp_custom_commands_differ"))
    &.{dev.instance(commands_both, .server, .{})}
else
    @compileError("unknown case " ++ case);

const second: []const dev.Endpoint = if (is("esp_custom_commands_differ"))
    &.{.{ .id = 2, .device_id = 0x0100, .servers = &.{dev.instance(commands_one, .server, .{})} }}
else
    &.{};

const device: dev.Device = .{ .role = .router, .endpoints = &[_]dev.Endpoint{.{ .id = 1, .device_id = 0x0100, .servers = servers }} ++ second };

const Handler = struct {};
const App = app.Application(Backend, Handler, device);

pub const std_options: std.Options = .{ .logFn = discard };
pub const panic = std.debug.no_panic;

fn discard(comptime _: std.log.Level, comptime _: @EnumLiteral(), comptime _: []const u8, _: anytype) void {}

var application: App = .{};
var handler: Handler = .{};

export fn microzig_zigbee_backend_compile_error(backend: *Backend) void {
    application.init(backend, &handler, .{ .stack = .{ .binding_table_size = 8 } }) catch return;
}
