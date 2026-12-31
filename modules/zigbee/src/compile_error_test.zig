//! Each build case compiles this file with one `case` selected; build.zig
//! expects the compile error that case names. Table 6's rules are unit-tested
//! through `device.check`; these cases prove the rules fail the build.
const std = @import("std");
const zcl = @import("zcl.zig");
const dev = @import("device.zig");
const app = @import("application.zig");
const FakeBackend = @import("testing.zig").FakeBackend;
const case = @import("case").name;

const clusters = zcl.clusters;

const blob: zcl.Command = .{ .cluster = 0xfc00, .id = 0x00, .name = "blob", .Payload = struct { data: zcl.Bytes(64) }, .fields = &.{.octstr} };
const big_blob: zcl.Command = .{ .cluster = 0xfc00, .id = 0x01, .name = "big_blob", .Payload = struct { data: zcl.Bytes(254) }, .fields = &.{.octstr} };
const custom: zcl.Cluster = .{ .id = 0xfc00, .revision = 1, .name = "custom", .commands = &.{ blob, big_blob } };

fn light(comptime role: dev.Role, comptime id: u8) dev.Device {
    return .{ .role = role, .max_payload_len = 40, .endpoints = &.{.{
        .id = id,
        .device_id = 0x0100,
        .servers = &.{
            clusters.basic.instance(.{ .manufacturer_name = .init("MicroZig"), .power_source = .mains_single_phase }),
            clusters.on_off.instance(.{}),
            dev.instance(custom, .server, .{}).handled_by(.application),
        },
        .clients = &.{dev.instance(custom, .client, .{}).handled_by(.application)},
    }} };
}

const Handler = struct {};

fn App(comptime device: dev.Device) type {
    return app.Application(FakeBackend, Handler, device);
}

fn is(comptime name: []const u8) bool {
    return comptime std.mem.eql(u8, case, name);
}

test {
    var backend: FakeBackend = .{};
    var handler: Handler = .{};
    if (comptime is("endpoint_id")) dev.validate(light(.router, 0));
    if (comptime is("endpoint_unique")) dev.validate(.{ .role = .router, .endpoints = &.{
        .{ .id = 3, .device_id = 0 },
        .{ .id = 3, .device_id = 0 },
    } });
    if (comptime is("sleepy_router")) dev.validate(.{ .role = .router, .sleepy = true, .endpoints = &.{} });
    if (comptime is("server_side")) dev.validate(.{ .role = .router, .endpoints = &.{
        .{ .id = 1, .device_id = 0, .servers = &.{clusters.on_off.client()} },
    } });
    if (comptime is("cluster_twice")) dev.validate(.{ .role = .router, .endpoints = &.{
        .{ .id = 1, .device_id = 0, .servers = &.{ clusters.identify.instance(.{}), clusters.identify.instance(.{}) } },
    } });
    if (comptime is("value_range")) dev.validate(.{ .role = .router, .endpoints = &.{
        .{ .id = 1, .device_id = 0, .servers = &.{clusters.relative_humidity_measurement.instance(.{ .min_measured_value = 0x2710 })} },
    } });
    if (comptime is("binding_zero")) {
        var a: App(light(.router, 1)) = .{};
        try a.init(&backend, &handler, .{ .stack = .{ .binding_table_size = 0 } });
    }
    if (comptime is("frame_len")) {
        const d = comptime blk: {
            var d = light(.router, 1);
            d.max_payload_len = 255;
            break :blk d;
        };
        var a: App(d) = .{};
        _ = try a.send(1, big_blob, .{ .data = .init("") }, .bound);
    }
    if (comptime is("binding_table")) {
        var a: App(light(.router, 1)) = .{};
        try a.init(&backend, &handler, .{ .stack = .{ .binding_table_size = 24 } });
    }
    if (comptime is("router_permit_join")) {
        var a: App(light(.end_device, 1)) = .{};
        try a.init(&backend, &handler, .{ .commissioning = .{ .auto = .{ .router_permit_join = true } } });
    }
    if (comptime is("keep_alive_role")) {
        var a: App(light(.router, 1)) = .{};
        try a.init(&backend, &handler, .{ .stack = .{ .end_device_keep_alive_ms = 1000 } });
    }
    if (comptime is("keep_alive_timeout")) {
        var a: App(light(.end_device, 1)) = .{};
        try a.init(&backend, &handler, .{ .stack = .{ .end_device_timeout = .seconds_10, .end_device_keep_alive_ms = 10_000 } });
    }
    if (comptime is("keep_alive_sleepy")) {
        const d = comptime blk: {
            var d = light(.end_device, 1);
            d.sleepy = true;
            break :blk d;
        };
        var a: App(d) = .{};
        try a.init(&backend, &handler, .{});
    }
    if (comptime is("keep_alive_unset")) {
        var a: App(light(.end_device, 1)) = .{};
        try a.init(&backend, &handler, .{ .stack = .{ .end_device_timeout = .seconds_10 } });
    }
    if (comptime is("undeclared_attribute")) {
        var a: App(light(.router, 1)) = .{};
        _ = try a.get(1, clusters.temperature_measurement.attributes.measured_value);
    }
    if (comptime is("send_side")) {
        var a: App(light(.router, 1)) = .{};
        _ = try a.send(1, clusters.on_off.commands.toggle, .{}, .bound);
    }
    if (comptime is("not_reportable")) {
        var a: App(light(.router, 1)) = .{};
        _ = try a.report(1, clusters.basic.attributes.manufacturer_name, .bound);
    }
    if (comptime is("payload_len")) {
        var a: App(light(.router, 1)) = .{};
        _ = try a.send(1, blob, .{ .data = .init("") }, .bound);
    }
}
