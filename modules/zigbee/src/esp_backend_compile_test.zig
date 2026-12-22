//! A compile-only check of the ESP backend for the firmware target
//! (`zig build test` builds it as an object; nothing runs it). The examples
//! reach only the paths their device uses; this device and these calls reach
//! the rest: a custom cluster on both sides, `report`, `send` to every
//! destination kind, attribute access and every commissioning request.
const std = @import("std");
const zcl = @import("zcl.zig");
const clusters = zcl.clusters;
const dev = @import("device.zig");
const app = @import("application.zig");
const Backend = @import("esp_backend.zig").Backend;

const custom_id: u16 = 0xfc00;

const custom = struct {
    const level = zcl.attribute(u8, .{ .cluster = custom_id, .id = 0x0000, .name = "level", .data_type = .uint8, .access = .{ .write = true, .report = true }, .mandatory = true, .default = 1, .min = 1, .max = 9 });
    const label = zcl.attribute(zcl.String(8), .{ .cluster = custom_id, .id = 0x0001, .name = "label", .data_type = .string, .access = .{ .write = true } });
    const vendor = zcl.attribute(u16, .{ .cluster = custom_id, .id = 0x0002, .manufacturer = 0x1234, .name = "vendor", .data_type = .uint16, .access = .{ .write = true } });
    const ping: zcl.Command = .{ .cluster = custom_id, .id = 0x00, .name = "ping" };
    const answer: zcl.Command = .{ .cluster = custom_id, .id = 0x00, .side = .client, .name = "answer", .response_to = 0x00 };
    const cluster: zcl.Cluster = .{
        .id = custom_id,
        .revision = 1,
        .name = "custom",
        .attributes = &.{ level, label, vendor },
        .commands = &.{ ping, answer },
    };
};

const device: dev.Device = .{ .role = .router, .endpoints = &.{.{
    .id = 1,
    .device_id = 0x0100,
    .servers = &.{
        clusters.basic.instance(.{ .model_identifier = .init("check") }),
        clusters.identify.instance(.{}),
        clusters.on_off.instance(.{}),
        dev.instance(custom.cluster, .server, .{ .label = .init(""), .vendor = 7 }).handled_by(.application),
    },
    .clients = &.{
        clusters.on_off.client(),
        dev.instance(custom.cluster, .client, .{}).handled_by(.application),
    },
}} };

const Handler = struct {
    pub fn network(_: *Handler, _: anytype, _: app.NetworkEvent) void {}
    pub fn attribute_changed(_: *Handler, _: anytype, _: app.AttributeChange) void {}
    pub fn command(_: *Handler, running: anytype, _: app.CommandRequest) zcl.CommandResult {
        _ = running.respond(custom.answer, .{}) catch return .{ .status = .failure };
        return .responded;
    }
};

const App = app.Application(Backend, Handler, device);

// A freestanding root supplies its own log and panic, as firmware does.
pub const std_options: std.Options = .{ .logFn = discard };
pub const panic = std.debug.no_panic;

fn discard(comptime _: std.log.Level, comptime _: @EnumLiteral(), comptime _: []const u8, _: anytype) void {}

var application: App = .{};
var handler: Handler = .{};

export fn microzig_zigbee_backend_check(backend: *Backend) void {
    application.init(backend, &handler, .{ .stack = .{ .binding_table_size = 8 } }) catch return;
    application.process() catch {};
    _ = application.next_deadline();
    _ = application.network_info();
    _ = application.get(1, custom.level) catch {};
    application.set(1, custom.label, .init("x")) catch {};
    application.set(1, custom.vendor, 3) catch {};
    _ = application.report(1, custom.level, .bound) catch {};
    _ = application.report(1, custom.level, .{ .short = .{ .short = 0, .endpoint = 1 } }) catch {};
    for ([_]app.Destination{ .bound, .{ .group = 1 }, .{ .broadcast = .{} }, .{ .ieee = .{ .address = 1, .endpoint = 1 } } }) |destination| {
        _ = application.send(1, custom.ping, .{}, destination) catch {};
    }
    for ([_]app.CommissionRequest{ .initialize, .form, .steer, .{ .permit_join = .{ .seconds = 60 } }, .close_network, .{ .leave = .{} }, .factory_reset }) |request| {
        application.commission(request) catch {};
    }
    application.deinit() catch {};
}
