//! The ESP backend's translations (esp_backend/map.zig) on the host: the
//! descriptor records `configure` registers, the signal and status mapping of
//! zigbee-api.md tables 3 and 7, and the receive path of decision 3 over a
//! fake group table, into `Application` over `FakeBackend`.
//! The calls into the core itself are only built (examples/espressif/esp).
const std = @import("std");
const testing = std.testing;
const c = @import("c");
const zcl = @import("zcl.zig");
const codec = zcl.codec;
const clusters = zcl.clusters;
const dev = @import("device.zig");
const app = @import("application.zig");
const map = @import("esp_backend/map.zig");

const custom_id: u16 = 0xfc00;

const custom = struct {
    const level = zcl.attribute(u8, .{ .cluster = custom_id, .id = 0x0000, .name = "level", .data_type = .uint8, .access = .{ .write = true, .report = true }, .mandatory = true, .default = 3 });
    const label = zcl.attribute(zcl.String(8), .{ .cluster = custom_id, .id = 0x0001, .name = "label", .data_type = .string, .access = .{ .write = true } });
    const set: zcl.Command = .{ .cluster = custom_id, .id = 0x00, .name = "set" };
    const ping: zcl.Command = .{ .cluster = custom_id, .id = 0x01, .name = "ping" };
    const vendor: zcl.Command = .{ .cluster = custom_id, .id = 0x40, .manufacturer = 0x1234, .name = "vendor" };
    const answer: zcl.Command = .{ .cluster = custom_id, .id = 0x01, .side = .client, .name = "answer" };
    const cluster: zcl.Cluster = .{
        .id = custom_id,
        .revision = 1,
        .name = "custom",
        .attributes = &.{ level, label },
        .commands = &.{ set, ping, vendor, answer },
    };
};

const device: dev.Device = .{ .role = .router, .endpoints = &.{.{
    .id = 1,
    .device_id = 0x0100,
    .servers = &.{
        clusters.basic.instance(.{ .power_source = .mains_single_phase, .model_identifier = .init("light") }),
        dev.instance(custom.cluster, .server, .{ .label = .init("ab") }),
    },
}} };

fn find(comptime list: []const map.Record, cluster: u16, attribute: u16) map.Record {
    for (list) |record| {
        if (record.key.cluster == cluster and record.key.attribute == attribute) return record;
    }
    @panic("record not declared");
}

test "records: every declared attribute in wire form, strings at capacity" {
    const list = comptime map.records(device);
    try testing.expectEqual(dev.attributes(device).len, list.len);

    const level = find(list, custom_id, 0x0000);
    try testing.expectEqual(@as(u8, 0x20), level.data_type);
    try testing.expectEqualSlices(u8, &.{3}, level.initial);
    try testing.expectEqual(@as(?[]const u8, null), level.placeholder);
    try testing.expectEqual(@as(u8, @intCast(c.EZB_ZCL_ATTR_ACCESS_READ | c.EZB_ZCL_ATTR_ACCESS_WRITE | c.EZB_ZCL_ATTR_ACCESS_REPORTING)), level.access);
    try testing.expectEqual(@as(usize, 8), level.len);

    const label = find(list, custom_id, 0x0001);
    try testing.expectEqualSlices(u8, &.{ 2, 'a', 'b' }, label.initial);
    try testing.expectEqualSlices(u8, &.{ 8, 0, 0, 0, 0, 0, 0, 0, 0 }, label.placeholder.?);
    try testing.expectEqual(@as(usize, 16), label.len);
    try testing.expectEqual(dev.AttributeKey{ .endpoint = 1, .cluster = custom_id, .side = .server, .attribute = 1 }, label.key);

    const model = find(list, 0x0000, 0x0005);
    try testing.expectEqualSlices(u8, "\x05light", model.initial);
    try testing.expectEqual(@as(usize, codec.max_value_len(.string, model.attribute.Type)), model.placeholder.?.len);
    try testing.expectEqual(@as(u8, @intCast(model.placeholder.?.len - 1)), model.placeholder.?[0]);
}

test "records: a 16-bit string placeholder carries a two-octet length" {
    const long = zcl.attribute(zcl.Bytes(300), .{ .cluster = custom_id, .id = 0x0002, .name = "long", .data_type = .octstr16, .mandatory = true });
    const cluster: zcl.Cluster = .{ .id = custom_id, .revision = 1, .name = "long", .attributes = &.{long} };
    const list = comptime map.records(.{ .role = .router, .endpoints = &.{.{ .id = 3, .device_id = 0, .servers = &.{dev.instance(cluster, .server, .{ .long = .init("") })} }} });
    const record = find(list, custom_id, 0x0002);
    try testing.expectEqualSlices(u8, &.{ 0, 0 }, record.initial);
    try testing.expectEqual(@as(usize, 302), record.placeholder.?.len);
    try testing.expectEqual(@as(u16, 300), std.mem.readInt(u16, record.placeholder.?[0..2], .little));
    try testing.expectEqual(@as(usize, 304), record.len);
}

test "access, roles and custom ids" {
    try testing.expectEqual(@as(u8, @intCast(c.EZB_ZCL_ATTR_ACCESS_READ)), map.access_mask(.{}));
    try testing.expectEqual(@as(u8, @intCast(c.EZB_ZCL_ATTR_ACCESS_READ | c.EZB_ZCL_ATTR_ACCESS_SCENE)), map.access_mask(.{ .scene = true }));
    try testing.expectEqual(@as(u8, 0), map.access_mask(.{ .read = false }));
    try testing.expectEqual(zcl.Side.server, map.side_of(map.role_mask(.server)).?);
    try testing.expectEqual(zcl.Side.client, map.side_of(map.role_mask(.client)).?);
    try testing.expectEqual(@as(?zcl.Side, null), map.side_of(0));
    try testing.expect(map.custom_cluster(0xfc00));
    try testing.expect(!map.custom_cluster(0x0006));
}

// ---------------------------------------------------------------- attribute identity

const vendor_level = zcl.attribute(u8, .{ .cluster = custom_id, .id = 0x0000, .manufacturer = 0x1234, .name = "vendor_level", .data_type = .uint8, .access = .{ .write = true }, .min = 10, .max = 20 });
const vendor_on_time = zcl.attribute(u16, .{ .cluster = 0x0006, .id = 0x4001, .manufacturer = 0x1234, .name = "vendor_on_time", .data_type = .uint16, .access = .{ .write = true } });
const code_zero = zcl.attribute(u8, .{ .cluster = custom_id, .id = 0x0010, .manufacturer = 0x0000, .name = "code_zero", .data_type = .uint8 });

fn with_attributes(comptime cluster: zcl.Cluster, comptime extra: []const zcl.Attribute) zcl.Cluster {
    var copy = cluster;
    copy.attributes = cluster.attributes ++ extra;
    return copy;
}

fn one_endpoint(comptime servers: []const dev.ClusterInstance) dev.Device {
    return .{ .role = .router, .endpoints = &.{.{ .id = 1, .device_id = 0x0100, .servers = servers }} };
}

fn expect_identity_rule(comptime declared: dev.Device, comptime fragment: []const u8) !void {
    const message = comptime map.check_identity(declared) orelse "";
    if (std.mem.find(u8, message, fragment) == null) {
        std.debug.print("message: \"{s}\"\n", .{message});
        return error.TestUnexpectedResult;
    }
}

test "attribute identity: an id declared under two manufacturer codes, or under code 0x0000, is refused" {
    // The core names a custom cluster's attribute to `check_value_cb` by id
    // alone, and a standard cluster's to SET_ATTR_VALUE by id alone.
    const shared_custom = comptime with_attributes(custom.cluster, &.{vendor_level});
    try expect_identity_rule(one_endpoint(&.{dev.instance(shared_custom, .server, .{ .vendor_level = 15 })}), "endpoint 1: cluster 0xfc00 server attribute 0x0000 is declared under two manufacturer codes");
    const shared_standard = comptime with_attributes(clusters.on_off.cluster, &.{vendor_on_time});
    try expect_identity_rule(one_endpoint(&.{dev.instance(shared_standard, .server, .{ .on_time = 1, .vendor_on_time = 2 })}), "endpoint 1: cluster 0x0006 server attribute 0x4001 is declared under two manufacturer codes");
    const zero = comptime with_attributes(custom.cluster, &.{code_zero});
    try expect_identity_rule(one_endpoint(&.{dev.instance(zero, .server, .{ .code_zero = 1 })}), "endpoint 1: cluster 0xfc00 server attribute 0x0010 has manufacturer code 0x0000");
    // An id shared only with an attribute the device gives no value is not declared twice.
    try testing.expectEqual(@as(?[]const u8, null), comptime map.check_identity(one_endpoint(&.{dev.instance(shared_custom, .server, .{})})));
    // The same id on another side, cluster or endpoint is another attribute.
    try testing.expectEqual(@as(?[]const u8, null), comptime map.check_identity(.{ .role = .router, .endpoints = &.{
        .{ .id = 1, .device_id = 0x0100, .servers = &.{dev.instance(custom.cluster, .server, .{})}, .clients = &.{dev.instance(with_attributes(custom.cluster, &.{vendor_level}), .client, .{})} },
        .{ .id = 2, .device_id = 0x0100, .servers = &.{dev.instance(shared_custom, .server, .{})} },
    } }));
    try testing.expectEqual(@as(?[]const u8, null), comptime map.check_identity(device));
}

test "attribute identity: a callback's (endpoint, cluster, side, id) names one declared key, vendor or standard" {
    const vendor_only = comptime with_attributes(clusters.on_off.cluster, &.{vendor_level_on_off});
    const declared = comptime one_endpoint(&.{
        dev.instance(vendor_only, .server, .{ .vendor_level = 12 }),
        dev.instance(custom.cluster, .server, .{}),
    });
    const keys = comptime map.keys(declared);
    try testing.expectEqual(dev.attributes(declared).len, keys.len);
    try testing.expectEqual(@as(?u16, 0x1234), map.callback_key(keys, 1, 0x0006, .server, 0x8000).?.manufacturer);
    try testing.expectEqual(@as(?u16, null), map.callback_key(keys, 1, custom_id, .server, 0x0000).?.manufacturer);
    try testing.expectEqual(@as(?dev.AttributeKey, null), map.callback_key(keys, 1, custom_id, .client, 0x0000));
    try testing.expectEqual(@as(?dev.AttributeKey, null), map.callback_key(keys, 2, custom_id, .server, 0x0000));
}

const vendor_level_on_off = zcl.attribute(u8, .{ .cluster = 0x0006, .id = 0x8000, .manufacturer = 0x1234, .name = "vendor_level", .data_type = .uint8, .access = .{ .write = true } });

// ---------------------------------------------------------------- peer writes

const vendor_dial = zcl.attribute(u8, .{ .cluster = 0x0006, .id = 0x5000, .manufacturer = 0x1234, .name = "vendor_dial", .data_type = .uint8, .access = .{ .write = true }, .min = 1, .max = 9 });
const vendor_gauge = zcl.attribute(u8, .{ .cluster = 0x0006, .id = 0x5001, .manufacturer = 0x1234, .name = "vendor_gauge", .data_type = .uint8, .access = .rp, .min = 1, .max = 9 });
const vendor_flag = zcl.attribute(bool, .{ .cluster = 0x0006, .id = 0x5002, .manufacturer = 0x1234, .name = "vendor_flag", .data_type = .boolean, .access = .rw });
const vendor_note = zcl.attribute(zcl.String(254), .{ .cluster = 0x0006, .id = 0x5003, .manufacturer = 0x1234, .name = "vendor_note", .data_type = .string, .access = .rw });
const vendor_blob = zcl.attribute(zcl.Bytes(300), .{ .cluster = 0x0006, .id = 0x5004, .manufacturer = 0x1234, .name = "vendor_blob", .data_type = .octstr16, .access = .rw });
const vendor_scale = zcl.attribute(f32, .{ .cluster = 0x0006, .id = 0x5005, .manufacturer = 0x1234, .name = "vendor_scale", .data_type = .single, .access = .rw, .max = 2.0 });
const custom_dial = zcl.attribute(u8, .{ .cluster = custom_id, .id = 0x0020, .name = "dial", .data_type = .uint8, .access = .rw, .min = 1, .max = 9 });
const custom_flag = zcl.attribute(bool, .{ .cluster = custom_id, .id = 0x0021, .name = "flag", .data_type = .boolean, .access = .rw });

fn expect_peer_write_rule(comptime declared: dev.Device, comptime fragment: []const u8) !void {
    const message = comptime map.check_peer_writes(declared) orelse "";
    if (std.mem.find(u8, message, fragment) == null) {
        std.debug.print("message: \"{s}\"\n", .{message});
        return error.TestUnexpectedResult;
    }
}

test "peer writes: below 0x8000 a writable range, boolean or string is refused" {
    // The core checks a peer's write to a cluster below 0x8000 against the
    // descriptor's type and access, then calls the core's own check handler,
    // which knows only the core's attributes: no declaration reaches it.
    const on_off = clusters.on_off.cluster;
    try expect_peer_write_rule(one_endpoint(&.{dev.instance(comptime with_attributes(on_off, &.{vendor_dial}), .server, .{ .vendor_dial = 5 })}), "endpoint 1: cluster 0x0006 server attribute 0x5000 is writable by peers and declares a range");
    try expect_peer_write_rule(one_endpoint(&.{dev.instance(comptime with_attributes(on_off, &.{vendor_scale}), .server, .{ .vendor_scale = 1.0 })}), "cluster 0x0006 server attribute 0x5005 is writable by peers and declares a range");
    try expect_peer_write_rule(one_endpoint(&.{clusters.level_control.instance(.{ .default_move_rate = 5 })}), "cluster 0x0008 server attribute 0x0014 is writable by peers and declares a range");
    try expect_peer_write_rule(one_endpoint(&.{dev.instance(comptime with_attributes(on_off, &.{vendor_flag}), .server, .{ .vendor_flag = true })}), "cluster 0x0006 server attribute 0x5002 is a boolean writable by peers");
    try expect_peer_write_rule(one_endpoint(&.{clusters.basic.instance(.{ .location_description = .init("hall") })}), "cluster 0x0000 server attribute 0x0010 is a string writable by peers");
    try expect_peer_write_rule(one_endpoint(&.{dev.instance(comptime with_attributes(on_off, &.{vendor_blob}), .server, .{ .vendor_blob = .init("") })}), "cluster 0x0006 server attribute 0x5004 is a string writable by peers");
    // At the wire's largest capacity too: a peer can still write the invalid-length marker.
    try expect_peer_write_rule(one_endpoint(&.{dev.instance(comptime with_attributes(on_off, &.{vendor_note}), .server, .{ .vendor_note = .init("") })}), "cluster 0x0006 server attribute 0x5003 is a string writable by peers");
    // A client instance is checked too.
    try expect_peer_write_rule(.{ .role = .router, .endpoints = &.{.{ .id = 2, .device_id = 0, .clients = &.{dev.instance(comptime with_attributes(on_off, &.{client_dial}), .client, .{ .client_dial = 5 })} }} }, "endpoint 2: cluster 0x0006 client attribute 0x5000 is writable by peers and declares a range");
}

const client_dial = zcl.attribute(u8, .{ .cluster = 0x0006, .side = .client, .id = 0x5000, .manufacturer = 0x1234, .name = "client_dial", .data_type = .uint8, .access = .{ .write = true }, .min = 1, .max = 9 });

test "peer writes: what the core or check_value_cb enforces is allowed" {
    const on_off = clusters.on_off.cluster;
    // Not writable by peers: a range, a boolean.
    try testing.expectEqual(@as(?[]const u8, null), comptime map.check_peer_writes(one_endpoint(&.{dev.instance(with_attributes(on_off, &.{vendor_gauge}), .server, .{ .vendor_gauge = 5 })})));
    try testing.expectEqual(@as(?[]const u8, null), comptime map.check_peer_writes(one_endpoint(&.{clusters.on_off.instance(.{})})));
    // A writable value without a range.
    try testing.expectEqual(@as(?[]const u8, null), comptime map.check_peer_writes(one_endpoint(&.{clusters.identify.instance(.{})})));
    // A custom cluster: `check_value_cb` checks the declaration.
    try testing.expectEqual(@as(?[]const u8, null), comptime map.check_peer_writes(one_endpoint(&.{dev.instance(with_attributes(custom.cluster, &.{ custom_dial, custom_flag }), .server, .{ .dial = 5, .flag = true })})));
    // An undeclared optional attribute is not checked.
    try testing.expectEqual(@as(?[]const u8, null), comptime map.check_peer_writes(one_endpoint(&.{clusters.level_control.instance(.{})})));
    try testing.expectEqual(@as(?[]const u8, null), comptime map.check_peer_writes(device));
}

test "peer writes: check_value_cb refuses a custom cluster's value outside the declaration" {
    const scale = zcl.attribute(f32, .{ .cluster = custom_id, .id = 0x0022, .name = "scale", .data_type = .single, .access = .rw, .min = 0, .max = 100 });
    try testing.expect(map.peer_value_valid(scale, &.{ 0x00, 0x00, 0x48, 0x42 })); // 50.0
    try testing.expect(!map.peer_value_valid(scale, &.{ 0x00, 0x00, 0xca, 0x42 })); // 101.0
    try testing.expect(!map.peer_value_valid(scale, &.{ 0x00, 0x00, 0xc0, 0x7f })); // NaN
    try testing.expect(!map.peer_value_valid(scale, &.{ 0x01, 0x00, 0x80, 0xff })); // a negative signalling NaN
    try testing.expect(!map.peer_value_valid(scale, &.{ 0x00, 0x00, 0x80, 0x7f })); // +infinity
    const unknown = zcl.attribute(f32, .{ .cluster = custom_id, .id = 0x0023, .name = "unknown", .data_type = .single, .access = .rw, .default = std.math.nan(f32), .min = 0, .max = 100 });
    try testing.expect(map.peer_value_valid(unknown, &.{ 0x00, 0x00, 0xc0, 0x7f }));
    try testing.expect(!map.peer_value_valid(custom_dial, &.{10}));
    try testing.expect(!map.peer_value_valid(custom_flag, &.{2}));
}

test "peer writes: an attribute the core created takes the declared access, keeping the core's own bits" {
    const read: u8 = @intCast(c.EZB_ZCL_ATTR_ACCESS_READ);
    const write: u8 = @intCast(c.EZB_ZCL_ATTR_ACCESS_WRITE);
    const report: u8 = @intCast(c.EZB_ZCL_ATTR_ACCESS_REPORTING);
    const scene: u8 = @intCast(c.EZB_ZCL_ATTR_ACCESS_SCENE);
    const persistent: u8 = @intCast(c.EZB_ZCL_ATTR_ACCESS_PERSISTENT);
    // Writable and reportable in the core, read-only in the declaration.
    try testing.expectEqual(read | persistent, map.core_access(read | write | report | persistent, map.access_mask(.r)));
    try testing.expectEqual(read | write | report | scene | 0x40 | 0x20 | 0x08, map.core_access(0x40 | 0x20 | 0x08, map.access_mask(.{ .write = true, .report = true, .scene = true })));
}

test "discovered commands: standard commands by direction" {
    try testing.expectEqualSlices(u8, &.{ 0x00, 0x01 }, map.discovered_commands(custom.cluster, .server, true));
    try testing.expectEqualSlices(u8, &.{0x01}, map.discovered_commands(custom.cluster, .server, false));
    try testing.expectEqualSlices(u8, &.{0x01}, map.discovered_commands(custom.cluster, .client, true));
}

fn with_commands(comptime cluster: zcl.Cluster, comptime commands: []const zcl.Command) zcl.Cluster {
    var copy = cluster;
    copy.commands = commands;
    return copy;
}

fn two_endpoints(comptime first: zcl.Cluster, comptime first_side: zcl.Side, comptime second: zcl.Cluster, comptime second_side: zcl.Side) dev.Device {
    const a = dev.instance(first, first_side, .{});
    const b = dev.instance(second, second_side, .{});
    return .{ .role = .router, .endpoints = &.{
        if (first_side == .server) .{ .id = 1, .device_id = 0x0100, .servers = &.{a} } else .{ .id = 1, .device_id = 0x0100, .clients = &.{a} },
        if (second_side == .server) .{ .id = 2, .device_id = 0x0100, .servers = &.{b} } else .{ .id = 2, .device_id = 0x0100, .clients = &.{b} },
    } };
}

fn expect_command_rule(comptime declared: dev.Device, comptime fragment: []const u8) !void {
    const message = comptime map.check_custom_commands(declared) orelse "";
    if (std.mem.find(u8, message, fragment) == null) {
        std.debug.print("message: \"{s}\"\n", .{message});
        return error.TestUnexpectedResult;
    }
}

const answer_more: zcl.Command = .{ .cluster = custom_id, .id = 0x02, .side = .client, .name = "answer_more" };
const vendor_more: zcl.Command = .{ .cluster = custom_id, .id = 0x41, .manufacturer = 0x1234, .name = "vendor_more" };

test "custom commands: one command list per custom cluster id and side, on every endpoint" {
    // The core keeps one template per cluster id and role (R6), and its
    // `cmd_disc_cb` has no endpoint: endpoint 2 would list endpoint 1's commands.
    const fewer_received = comptime with_commands(custom.cluster, &.{ custom.set, custom.vendor, custom.answer });
    try expect_command_rule(two_endpoints(custom.cluster, .server, fewer_received, .server), "cluster 0xfc00 server lists other standard commands on endpoint 2 than on endpoint 1");
    const more_generated = comptime with_commands(custom.cluster, &.{ custom.set, custom.ping, custom.vendor, custom.answer, answer_more });
    try expect_command_rule(two_endpoints(custom.cluster, .server, more_generated, .server), "cluster 0xfc00 server lists other standard commands on endpoint 2 than on endpoint 1");
    try expect_command_rule(two_endpoints(custom.cluster, .client, fewer_received, .client), "cluster 0xfc00 client lists other standard commands on endpoint 2 than on endpoint 1");
    // Discovery lists the standard commands only, as a set.
    const reordered = comptime with_commands(custom.cluster, &.{ custom.answer, custom.vendor, custom.ping, custom.set });
    try testing.expectEqual(@as(?[]const u8, null), comptime map.check_custom_commands(two_endpoints(custom.cluster, .server, reordered, .server)));
    const other_vendor = comptime with_commands(custom.cluster, &.{ custom.set, custom.ping, vendor_more, custom.answer });
    try testing.expectEqual(@as(?[]const u8, null), comptime map.check_custom_commands(two_endpoints(custom.cluster, .server, other_vendor, .server)));
    // Another side is another template.
    try testing.expectEqual(@as(?[]const u8, null), comptime map.check_custom_commands(two_endpoints(custom.cluster, .server, fewer_received, .client)));
    // Below 0x8000 the core's own template lists the commands.
    const on_off_fewer = comptime with_commands(clusters.on_off.cluster, clusters.on_off.cluster.commands[0..1]);
    try testing.expectEqual(@as(?[]const u8, null), comptime map.check_custom_commands(two_endpoints(clusters.on_off.cluster, .server, on_off_fewer, .server)));
    try testing.expectEqual(@as(?[]const u8, null), comptime map.check_custom_commands(two_endpoints(custom.cluster, .server, custom.cluster, .server)));
    try testing.expectEqual(@as(?[]const u8, null), comptime map.check_custom_commands(device));
}

// ---------------------------------------------------------------- signals and statuses

test "signals: table 3 from the core's application signals" {
    const ok: c.ezb_bdb_signal_simple_params_t = .{ .status = 0 };
    const no_network: c.ezb_bdb_signal_simple_params_t = .{ .status = 3 };
    const cancelled: c.ezb_bdb_signal_simple_params_t = .{ .status = 13 };

    const start = map.signal(c.EZB_ZDO_SIGNAL_SKIP_STARTUP, null, false).?;
    try testing.expect(start.signal == .start and start.consumed);

    const first = map.signal(c.EZB_BDB_SIGNAL_DEVICE_FIRST_START, &ok, true).?;
    try testing.expect(first.consumed);
    try testing.expectEqual(app.BdbStatus.success, first.signal.initialized.result.status);
    try testing.expect(first.signal.initialized.factory_new);
    const reboot = map.signal(c.EZB_BDB_SIGNAL_DEVICE_REBOOT, &no_network, false).?;
    try testing.expectEqual(app.BdbStatus.no_network, reboot.signal.initialized.result.status);
    try testing.expect(!reboot.signal.initialized.factory_new);
    try testing.expect(map.wants_factory_new(c.EZB_BDB_SIGNAL_DEVICE_REBOOT));
    try testing.expect(!map.wants_factory_new(c.EZB_BDB_SIGNAL_STEERING));

    const formed = map.signal(c.EZB_BDB_SIGNAL_FORMATION, &cancelled, false).?;
    try testing.expectEqual(app.BdbStatus.failure, formed.signal.formed.status);
    try testing.expectEqual(@as(u32, 13), formed.signal.formed.code);
    const steered = map.signal(c.EZB_BDB_SIGNAL_STEERING, &ok, false).?;
    try testing.expect(steered.consumed and steered.signal.steered.status == .success);

    const permit: c.ezb_nwk_signal_permit_join_status_params_t = .{ .duration = 180 };
    const opened = map.signal(c.EZB_NWK_SIGNAL_PERMIT_JOIN_STATUS, &permit, false).?;
    try testing.expect(!opened.consumed);
    try testing.expectEqual(@as(u8, 180), opened.signal.permit_join.seconds);

    try testing.expect(map.signal(c.EZB_ZDO_SIGNAL_LEAVE, null, false).?.signal == .left);
    try testing.expect(map.signal(c.EZB_ZDO_SIGNAL_PARENT_LOST, null, false).?.signal == .parent_lost);

    const annce: c.ezb_zdo_signal_device_annce_params_t = .{ .short_addr = 0x1234, .device_addr = map.ieee_to_c(0x0011223344556677) };
    const announced = map.signal(c.EZB_ZDO_SIGNAL_DEVICE_ANNCE, &annce, false).?;
    try testing.expect(!announced.consumed);
    try testing.expectEqual(@as(u16, 0x1234), announced.signal.device_announced.short_address);
    try testing.expectEqual(@as(u64, 0x0011223344556677), announced.signal.device_announced.ieee);

    const leave: c.ezb_zdo_signal_leave_indication_params_t = .{ .short_addr = 0x4444, .device_addr = map.ieee_to_c(0xaabb) };
    try testing.expectEqual(@as(u64, 0xaabb), map.signal(c.EZB_ZDO_SIGNAL_LEAVE_INDICATION, &leave, false).?.signal.child_left.ieee);

    // Signals this layer has no use for, and parameter signals without parameters.
    try testing.expect(map.signal(0x7777, null, false) == null);
    try testing.expect(map.signal(c.EZB_BDB_SIGNAL_STEERING, null, false) == null);
}

test "statuses: BDB codes past 12 and unknown APS codes are failure with the code" {
    try testing.expectEqual(app.BdbStatus.on_a_network, map.bdb_result(12).status);
    try testing.expectEqual(app.Result{ .status = .failure, .code = 14 }, map.bdb_result(14));
    try testing.expectEqual(app.ApsStatus.success, map.aps_outcome(0).status.status);
    try testing.expectEqual(app.ApsStatus.no_ack, map.aps_outcome(0xa7).status.status);
    try testing.expectEqual(@as(u32, 0xff), map.aps_outcome(0xff).status.code);
    try testing.expectEqual(app.ApsStatus.failure, map.aps_outcome(0x55).status.status);
}

test "statuses: our leave fails with the core's code, a refusing ZDP status in its ZDP category" {
    try testing.expectEqual(@as(?app.Result, null), map.leave_failure(c.EZB_ERR_NONE, c.EZB_ZDP_STATUS_SUCCESS));
    try testing.expectEqual(@as(?app.Result, null), map.leave_failure(c.EZB_ERR_NONE, null));
    try testing.expectEqual(@as(?app.Result, .{ .status = .failure, .code = 0x048b }), map.leave_failure(c.EZB_ERR_NONE, c.EZB_ZDP_STATUS_NOT_PERMITTED));
    // The request's own error wins, `EZB_ERR_FAIL` (-1) included.
    try testing.expectEqual(@as(?app.Result, .{ .status = .failure, .code = 0x01e9 }), map.leave_failure(0x01e9, null));
    try testing.expectEqual(@as(?app.Result, .{ .status = .failure, .code = 0xffff_ffff }), map.leave_failure(c.EZB_ERR_FAIL, c.EZB_ZDP_STATUS_SUCCESS));
}

// ---------------------------------------------------------------- addresses

test "ieee addresses round-trip in the core's little-endian form" {
    const address = map.ieee_to_c(0x0102030405060708);
    try testing.expectEqualSlices(u8, &.{ 8, 7, 6, 5, 4, 3, 2, 1 }, std.mem.asBytes(&address));
    try testing.expectEqual(@as(u64, 0x0102030405060708), map.ieee_from_c(address));
}

test "end device timeouts: each requested timeout is the core's code for it" {
    try testing.expectEqual(@as(c.ezb_nwk_ed_timeout_t, c.EZB_NWK_ED_TIMEOUT_10SEC), map.ed_timeout(.seconds_10));
    try testing.expectEqual(@as(c.ezb_nwk_ed_timeout_t, c.EZB_NWK_ED_TIMEOUT_64MIN), map.ed_timeout(.minutes_64));
    try testing.expectEqual(@as(c.ezb_nwk_ed_timeout_t, c.EZB_NWK_ED_TIMEOUT_16384MIN), map.ed_timeout(.minutes_16384));
    // The core's codes run 0-14, shortest first, as the enum declares them.
    for (std.enums.values(app.EndDeviceTimeout)) |timeout| {
        try testing.expectEqual(@backingInt(timeout), map.ed_timeout(timeout));
    }
}

test "targets: APS acknowledgement on unicast only, no endpoint for a group" {
    const ack: u8 = @intCast(c.EZB_APSDE_TX_OPT_ACK_TX);
    const short = map.target(.{ .short = .{ .short = 0x1234, .endpoint = 5 } }).?;
    try testing.expectEqual(@as(u8, @intCast(c.EZB_ADDR_MODE_SHORT)), short.address.addr_mode);
    try testing.expectEqual(@as(u16, 0x1234), short.address.u.short_addr);
    try testing.expectEqual(@as(u8, 5), short.endpoint);
    try testing.expectEqual(ack, short.tx_options);
    try testing.expectEqual(@as(u8, 0), map.target(.{ .short = .{ .short = 0xfffd, .endpoint = 5 } }).?.tx_options);

    const ieee = map.target(.{ .ieee = .{ .address = 0xabcdef, .endpoint = 9 } }).?;
    try testing.expectEqual(@as(u8, @intCast(c.EZB_ADDR_MODE_EXT)), ieee.address.addr_mode);
    try testing.expectEqual(@as(u64, 0xabcdef), map.ieee_from_c(ieee.address.u.extended_addr));
    try testing.expectEqual(ack, ieee.tx_options);

    const group = map.target(.{ .group = 0x0042 }).?;
    try testing.expectEqual(@as(u8, @intCast(c.EZB_ADDR_MODE_GROUP)), group.address.addr_mode);
    try testing.expectEqual(@as(u16, 0x0042), group.address.u.group_addr.group);
    try testing.expectEqual(@as(u8, 0), group.endpoint);
    try testing.expectEqual(@as(u8, 0), group.tx_options);

    const broadcast = map.target(.{ .broadcast = .{} }).?;
    try testing.expectEqual(@as(u16, 0xffff), broadcast.address.u.short_addr);
    try testing.expectEqual(@as(u8, 0xff), broadcast.endpoint);
    try testing.expectEqual(@as(u8, 0), broadcast.tx_options);

    try testing.expect(map.target(.bound) == null);
}

test "binding entries name a group or a device" {
    const group: c.ezb_aps_bind_info_t = .{ .dst_addr = map.group_address(7), .cluster_id = 6, .src_ep = 1 };
    try testing.expect(map.binding_destination(group).?.eql(.{ .group = 7 }));
    const device_entry: c.ezb_aps_bind_info_t = .{ .dst_addr = map.ieee_address(0x55), .dst_ep = 3 };
    try testing.expect(map.binding_destination(device_entry).?.eql(.{ .ieee = .{ .address = 0x55, .endpoint = 3 } }));
    const none: c.ezb_aps_bind_info_t = .{};
    try testing.expect(map.binding_destination(none) == null);
}

const Table = struct {
    fn ieee_of(_: ?*anyopaque, short: u16) ?u64 {
        return if (short == 0x1234) 0xaa55 else null;
    }
    fn short_of(_: ?*anyopaque, ieee: u64) ?u16 {
        return if (ieee == 0xaa55) 0x1234 else null;
    }
    const lookup: map.Lookup = .{ .ieee_of = ieee_of, .short_of = short_of };
};

test "confirmations offer every name of the peer" {
    var out: [3]app.Destination = undefined;
    const by_short = map.confirmed_destinations(map.short_address(0x1234), 4, Table.lookup, &out);
    try testing.expectEqual(@as(usize, 2), by_short.len);
    try testing.expect(by_short[0].eql(.{ .short = .{ .short = 0x1234, .endpoint = 4 } }));
    try testing.expect(by_short[1].eql(.{ .ieee = .{ .address = 0xaa55, .endpoint = 4 } }));

    const by_ieee = map.confirmed_destinations(map.ieee_address(0xaa55), 4, Table.lookup, &out);
    try testing.expectEqual(@as(usize, 2), by_ieee.len);
    try testing.expect(by_ieee[0].eql(.{ .ieee = .{ .address = 0xaa55, .endpoint = 4 } }));
    try testing.expect(by_ieee[1].eql(.{ .short = .{ .short = 0x1234, .endpoint = 4 } }));

    const unknown = map.confirmed_destinations(map.short_address(0x0bad), 4, Table.lookup, &out);
    try testing.expectEqual(@as(usize, 1), unknown.len);

    const broadcast = map.confirmed_destinations(map.short_address(0xfffd), 0xff, Table.lookup, &out);
    try testing.expectEqual(@as(usize, 2), broadcast.len);
    try testing.expect(broadcast[0].eql(.{ .broadcast = .{ .address = 0xfffd, .endpoint = 0xff } }));

    const group = map.confirmed_destinations(map.group_address(9), 0, Table.lookup, &out);
    try testing.expectEqual(@as(usize, 1), group.len);
    try testing.expect(group[0].eql(.{ .group = 9 }));

    try testing.expectEqual(@as(usize, 0), map.confirmed_destinations(.{}, 0, Table.lookup, &out).len);
}

test "default responses: no two copies in flight that one confirmation could name" {
    const frame = [_]u8{ 0x18, 0x21, 0x0b, 0x01, 0x00 };
    const by_short: app.Destination = .{ .short = .{ .short = 0x1234, .endpoint = 4 } };
    const by_ieee: app.Destination = .{ .ieee = .{ .address = 0xaa55, .endpoint = 4 } };
    var pool: map.DefaultResponses = .{};
    const first = pool.take(1, custom_id, by_short, &frame).?;
    // The core can name the peer of either by both addresses; equal destinations alike.
    try testing.expectEqual(@as(?*map.DefaultResponses.Copy, null), pool.take(1, custom_id, by_ieee, &frame));
    try testing.expectEqual(@as(?*map.DefaultResponses.Copy, null), pool.take(1, custom_id, .{ .ieee = .{ .address = 0x77, .endpoint = 4 } }, &frame));
    try testing.expectEqual(@as(?*map.DefaultResponses.Copy, null), pool.take(1, custom_id, by_short, &frame));
    // Another frame, endpoint, cluster or peer endpoint, or another short address, is apart.
    const apart = [_]struct { endpoint: u8, cluster: u16, destination: app.Destination, frame: []const u8 }{
        .{ .endpoint = 1, .cluster = custom_id, .destination = by_ieee, .frame = &.{ 0x18, 0x22, 0x0b, 0x01, 0x00 } },
        .{ .endpoint = 2, .cluster = custom_id, .destination = by_ieee, .frame = &frame },
        .{ .endpoint = 1, .cluster = 6, .destination = by_ieee, .frame = &frame },
        .{ .endpoint = 1, .cluster = custom_id, .destination = .{ .ieee = .{ .address = 0xaa55, .endpoint = 5 } }, .frame = &frame },
        .{ .endpoint = 1, .cluster = custom_id, .destination = .{ .short = .{ .short = 0x2222, .endpoint = 4, .ieee = 0xaa55 } }, .frame = &frame },
    };
    for (apart) |case| try testing.expect(pool.take(case.endpoint, case.cluster, case.destination, case.frame) != null);
    // The confirmation, under the other name, releases the one copy it names.
    var out: [3]app.Destination = undefined;
    try testing.expect(pool.release(1, custom_id, &frame, map.confirmed_destinations(map.ieee_address(0xaa55), 4, Table.lookup, &out)));
    try testing.expect(!first.used);
    try testing.expect(pool.take(1, custom_id, by_short, &frame) != null);
}

test "default responses: a frame over the copy length or a full pool is refused" {
    var pool: map.DefaultResponses = .{};
    const long: [map.DefaultResponses.frame_len + 1]u8 = @splat(0x18);
    try testing.expectEqual(@as(?*map.DefaultResponses.Copy, null), pool.take(1, 6, .{ .ieee = .{ .address = 1, .endpoint = 1 } }, &long));
    for (0..map.DefaultResponses.capacity) |i| try testing.expect(pool.take(1, 6, .{ .ieee = .{ .address = @intCast(i), .endpoint = 1 } }, &.{0x18}) != null);
    try testing.expectEqual(@as(?*map.DefaultResponses.Copy, null), pool.take(1, 6, .{ .ieee = .{ .address = 99, .endpoint = 1 } }, &.{0x18}));
}

/// A sink that takes a confirmation for one destination only, counting what
/// it is offered.
const Accepts = struct {
    destination: app.Destination,
    offered: usize = 0,
    taken: ?app.Confirmation = null,

    fn confirm(context: *anyopaque, confirmation: app.Confirmation) bool {
        const self: *Accepts = @ptrCast(@alignCast(context));
        self.offered += 1;
        if (!self.destination.eql(confirmation.destination)) return false;
        self.taken = confirmation;
        return true;
    }
    fn signal(_: *anyopaque, _: app.Signal) void {}
    fn attribute_changed(_: *anyopaque, _: dev.AttributeKey) void {}
    fn frame(_: *anyopaque, _: app.Indication) bool {
        return false;
    }
    const vtable: app.Sink.VTable = .{ .signal = signal, .attribute_changed = attribute_changed, .frame = frame, .confirm = confirm };

    fn sink(self: *Accepts) app.Sink {
        return .{ .context = self, .vtable = &vtable };
    }
};

test "confirmations: reports and sends offer every form until the sink takes one" {
    const by_ieee: app.Destination = .{ .ieee = .{ .address = 0xaa55, .endpoint = 4 } };
    const report: app.Match = .{ .send_id = @fromBackingInt(7) };
    const send = map.confirmed_match(&.{ 0x18, 0x21, 0x0b, 0x01, 0x00 }, 6, 1).?;

    // The core names by its short address a peer the request named by IEEE.
    for ([_]app.Match{ report, send }) |match| {
        var accepts: Accepts = .{ .destination = by_ieee };
        try testing.expect(map.offer_confirmation(accepts.sink(), match, map.short_address(0x1234), 4, Table.lookup, .refused));
        try testing.expectEqual(@as(usize, 2), accepts.offered);
        try testing.expect(accepts.taken.?.destination.eql(by_ieee));
        try testing.expect(accepts.taken.?.outcome == .refused);
    }

    // The first form taken: no further offers.
    var first: Accepts = .{ .destination = by_ieee };
    try testing.expect(map.offer_confirmation(first.sink(), report, map.ieee_address(0xaa55), 4, Table.lookup, .refused));
    try testing.expectEqual(@as(usize, 1), first.offered);

    // No form taken: every form offered, then false.
    var none: Accepts = .{ .destination = by_ieee };
    try testing.expect(!map.offer_confirmation(none.sink(), report, map.short_address(0x0bad), 4, Table.lookup, .refused));
    try testing.expectEqual(@as(usize, 1), none.offered);

    // An address of no form: nothing offered, false.
    var empty: Accepts = .{ .destination = by_ieee };
    try testing.expect(!map.offer_confirmation(empty.sink(), report, .{}, 4, Table.lookup, .refused));
    try testing.expectEqual(@as(usize, 0), empty.offered);
}

// ---------------------------------------------------------------- received frames

// ---------------------------------------------------------------- the receive path (decision 3)

const reply_id: u16 = 0xfc01;
const rx = struct {
    const ping: zcl.Command = .{ .cluster = reply_id, .id = 0x00, .name = "ping" };
    const query: zcl.Command = .{ .cluster = reply_id, .id = 0x01, .name = "query" };
    const answer: zcl.Command = .{ .cluster = reply_id, .id = 0x01, .side = .client, .name = "answer", .response_to = 0x01 };
    const vendor: zcl.Command = .{ .cluster = 0x0006, .id = 0x80, .manufacturer = 0x1234, .name = "vendor" };
    const cluster: zcl.Cluster = .{ .id = reply_id, .revision = 1, .name = "reply", .commands = &.{ ping, query, answer } };
    const on_off: zcl.Cluster = blk: {
        var copy = clusters.on_off.cluster;
        copy.commands = copy.commands ++ &[_]zcl.Command{vendor};
        break :blk copy;
    };
    const other_profile: dev.Profile = @fromBackingInt(0xc05e);
};

/// Endpoints declared out of numeric order: 3 and 1 on Home Automation, 5 on
/// another profile. Each takes the `reply` cluster on both sides; On/Off is
/// the core's, but for one manufacturer-specific command.
fn receiver_device(comptime event_capacity: usize) dev.Device {
    const servers = &.{ dev.instance(rx.on_off, .server, .{}), dev.instance(rx.cluster, .server, .{}).handled_by(.application) };
    const clients = &.{dev.instance(rx.cluster, .client, .{}).handled_by(.application)};
    return .{ .role = .router, .event_capacity = event_capacity, .endpoints = &.{
        .{ .id = 3, .device_id = 0, .servers = servers, .clients = clients },
        .{ .id = 1, .device_id = 0, .servers = servers, .clients = clients },
        .{ .id = 5, .profile = rx.other_profile, .device_id = 0, .servers = servers },
    } };
}
const receiver_dev = receiver_device(24);

/// A group table: group 0x10 holds endpoints 1 and 3, group 0x20 endpoint 3,
/// group 0x30 endpoint 5.
const Groups = struct {
    fn in_group(_: ?*anyopaque, endpoint: u8, group: u16) bool {
        return switch (group) {
            0x10 => endpoint == 1 or endpoint == 3,
            0x20 => endpoint == 3,
            0x30 => endpoint == 5,
            else => false,
        };
    }
    const membership: map.Membership = .{ .in_group = in_group };
};

fn receiver(comptime declared: dev.Device) map.Receiver {
    return .{ .endpoints = comptime map.endpoints(declared), .takes = map.taker(declared), .membership = Groups.membership, .lookup = Table.lookup };
}

const ha: u16 = 0x0104;

fn aps(dst: c.ezb_address_t, dst_endpoint: u8, profile: u16, cluster: u16, asdu: []const u8) c.ezb_apsde_data_ind_t {
    return .{
        .dst_address = dst,
        .src_address = map.short_address(0x1234),
        .dst_endpoint = dst_endpoint,
        .src_endpoint = 7,
        .cluster_id = cluster,
        .profile_id = profile,
        .asdu_length = @intCast(asdu.len),
        .asdu = @constCast(asdu.ptr),
    };
}

/// Captures what `map.indicate` hands the sink, frames copied.
const Capture = struct {
    indications: [8]app.Indication = undefined,
    frames: [8][app.max_frame_len]u8 = undefined,
    count: usize = 0,

    fn frame(context: *anyopaque, indication: app.Indication) bool {
        const self: *Capture = @ptrCast(@alignCast(context));
        self.indications[self.count] = indication;
        @memcpy(self.frames[self.count][0..indication.frame.len], indication.frame);
        self.indications[self.count].frame = self.frames[self.count][0..indication.frame.len];
        self.count += 1;
        return true;
    }
    fn signal(_: *anyopaque, _: app.Signal) void {}
    fn attribute_changed(_: *anyopaque, _: dev.AttributeKey) void {}
    fn confirm(_: *anyopaque, _: app.Confirmation) bool {
        return false;
    }
    const vtable: app.Sink.VTable = .{ .signal = signal, .attribute_changed = attribute_changed, .frame = frame, .confirm = confirm };

    fn sink(self: *Capture) app.Sink {
        return .{ .context = self, .vtable = &vtable };
    }

    fn endpoints(self: *const Capture, out: []u8) []const u8 {
        for (self.indications[0..self.count], 0..) |indication, i| out[i] = indication.endpoint;
        return out[0..self.count];
    }
};

fn frame_bytes(header: codec.Header, payload: []const u8, out: []u8) []const u8 {
    const head = codec.encode_header(header, out) catch unreachable;
    @memcpy(out[head..][0..payload.len], payload);
    return out[0 .. head + payload.len];
}

test "receive: the declared endpoints in ascending id with their profiles" {
    const list = comptime map.endpoints(receiver_dev);
    try testing.expectEqual(@as(usize, 3), list.len);
    try testing.expectEqual(map.Endpoint{ .id = 1, .profile = ha }, list[0]);
    try testing.expectEqual(map.Endpoint{ .id = 3, .profile = ha }, list[1]);
    try testing.expectEqual(map.Endpoint{ .id = 5, .profile = 0xc05e }, list[2]);
}

test "receive: the endpoint set for unicast, broadcast-endpoint and group destinations, by profile" {
    const r = receiver(receiver_dev);
    var out: [8]u8 = undefined;
    const Case = struct { dst: c.ezb_address_t, endpoint: u8, profile: u16, expected: []const u8 };
    const cases = [_]Case{
        // A unicast reaches its endpoint when the profile matches or is the wildcard.
        .{ .dst = map.short_address(0x0001), .endpoint = 3, .profile = ha, .expected = &.{3} },
        .{ .dst = map.short_address(0x0001), .endpoint = 3, .profile = 0xc05e, .expected = &.{} },
        .{ .dst = map.short_address(0x0001), .endpoint = 3, .profile = 0xffff, .expected = &.{3} },
        .{ .dst = map.short_address(0x0001), .endpoint = 5, .profile = 0xc05e, .expected = &.{5} },
        // Undeclared, ZDO and reserved endpoints reach nothing.
        .{ .dst = map.short_address(0x0001), .endpoint = 2, .profile = ha, .expected = &.{} },
        .{ .dst = map.short_address(0x0001), .endpoint = 0, .profile = 0x0000, .expected = &.{} },
        .{ .dst = map.short_address(0x0001), .endpoint = 0, .profile = 0xffff, .expected = &.{} },
        .{ .dst = map.short_address(0x0001), .endpoint = 241, .profile = 0xffff, .expected = &.{} },
        // The broadcast endpoint: every declared endpoint of the profile, ascending.
        .{ .dst = map.short_address(0x0001), .endpoint = 0xff, .profile = ha, .expected = &.{ 1, 3 } },
        .{ .dst = map.short_address(0x0001), .endpoint = 0xff, .profile = 0xc05e, .expected = &.{5} },
        .{ .dst = map.short_address(0x0001), .endpoint = 0xff, .profile = 0xffff, .expected = &.{ 1, 3, 5 } },
        .{ .dst = map.short_address(0xffff), .endpoint = 0xff, .profile = ha, .expected = &.{ 1, 3 } },
        .{ .dst = map.short_address(0xfffd), .endpoint = 1, .profile = ha, .expected = &.{1} },
        // A group: its members of the profile; the frame's endpoint is ignored.
        .{ .dst = map.group_address(0x10), .endpoint = 0, .profile = ha, .expected = &.{ 1, 3 } },
        .{ .dst = map.group_address(0x10), .endpoint = 0xff, .profile = ha, .expected = &.{ 1, 3 } },
        .{ .dst = map.group_address(0x20), .endpoint = 0, .profile = ha, .expected = &.{3} },
        .{ .dst = map.group_address(0x30), .endpoint = 0, .profile = ha, .expected = &.{} },
        .{ .dst = map.group_address(0x30), .endpoint = 0, .profile = 0xffff, .expected = &.{5} },
        .{ .dst = map.group_address(0x40), .endpoint = 0, .profile = 0xffff, .expected = &.{} },
    };
    for (cases) |case| {
        const got = map.recipients(r, aps(case.dst, case.endpoint, case.profile, reply_id, &.{}), &out);
        testing.expectEqualSlices(u8, case.expected, got) catch |err| {
            std.debug.print("destination mode {d} endpoint {d} profile 0x{x:0>4}\n", .{ case.dst.addr_mode, case.endpoint, case.profile });
            return err;
        };
    }
}

test "receive: origin from each kind of APS destination" {
    const Case = struct { dst: c.ezb_address_t, endpoint: u8, expected: app.Origin };
    const cases = [_]Case{
        .{ .dst = map.short_address(0x0001), .endpoint = 1, .expected = .{ .unicast = .{} } },
        .{ .dst = map.short_address(0x0001), .endpoint = 0xff, .expected = .{ .unicast = .{ .broadcast_endpoint = true } } },
        .{ .dst = map.short_address(0xfff7), .endpoint = 1, .expected = .{ .unicast = .{} } },
        .{ .dst = map.ieee_address(0xbeef), .endpoint = 0xff, .expected = .{ .unicast = .{ .broadcast_endpoint = true } } },
        .{ .dst = map.short_address(0xfff8), .endpoint = 1, .expected = .{ .broadcast = .{ .address = 0xfff8 } } },
        .{ .dst = map.short_address(0xfffd), .endpoint = 0xff, .expected = .{ .broadcast = .{ .address = 0xfffd, .broadcast_endpoint = true } } },
        .{ .dst = map.short_address(0xffff), .endpoint = 2, .expected = .{ .broadcast = .{ .address = 0xffff } } },
        .{ .dst = map.group_address(0x42), .endpoint = 0, .expected = .{ .group = 0x42 } },
        .{ .dst = map.group_address(0x42), .endpoint = 0xff, .expected = .{ .group = 0x42 } },
    };
    for (cases) |case| try testing.expectEqual(case.expected, map.origin(aps(case.dst, case.endpoint, ha, reply_id, &.{})));
}

test "receive: the source names the sender by every address the core knows" {
    // A short source, with the IEEE address the core knows or none.
    try testing.expectEqual(app.Address{ .short = 0x1234, .endpoint = 7, .ieee = 0xaa55 }, map.source_of(map.short_address(0x1234), 7, Table.lookup));
    try testing.expectEqual(app.Address{ .short = 0x0bad, .endpoint = 2, .ieee = null }, map.source_of(map.short_address(0x0bad), 2, Table.lookup));
    // An IEEE source, with the short address the core knows, or
    // `unknown_short` when it knows none.
    try testing.expectEqual(app.Address{ .short = 0x1234, .endpoint = 3, .ieee = 0xaa55 }, map.source_of(map.ieee_address(0xaa55), 3, Table.lookup));
    try testing.expectEqual(app.Address{ .short = map.unknown_short, .endpoint = 3, .ieee = 0xbeef }, map.source_of(map.ieee_address(0xbeef), 3, Table.lookup));
}

test "receive: the raw hook's filter equals takes for every declared command" {
    const r = receiver(receiver_dev);
    const commands = comptime dev.received_commands(receiver_dev);
    var checked: usize = 0;
    inline for (commands) |declared| {
        const command = declared.command;
        const direction: codec.Direction = if (command.side == .server) .to_server else .to_client;
        const manufactured = command.manufacturer != null;
        const fc: u8 = 1 | (if (manufactured) @as(u8, 4) else 0) | (@as(u8, @backingInt(direction)) << 3);
        const header: c.ezb_zcl_cmd_hdr_t = .{ .fc = fc, .manuf_code = command.manufacturer orelse 0, .dst_ep = declared.endpoint, .cluster_id = command.cluster, .cmd_id = command.id };
        const expected = dev.takes(receiver_dev, declared.endpoint, command.cluster, direction, command.manufacturer, command.id);
        try testing.expectEqual(expected, map.filter(r, header));
        try testing.expectEqual(declared.handled == .application or manufactured, expected);
        checked += 1;
    }
    try testing.expect(checked > 0);
    // Not taken: a global frame, an undeclared endpoint, the wrong manufacturer,
    // the core's own command.
    try testing.expect(!map.filter(r, .{ .fc = 0x00, .dst_ep = 1, .cluster_id = reply_id, .cmd_id = 0x00 }));
    try testing.expect(!map.filter(r, .{ .fc = 0x01, .dst_ep = 2, .cluster_id = reply_id, .cmd_id = 0x00 }));
    try testing.expect(!map.filter(r, .{ .fc = 0x05, .manuf_code = 0x1235, .dst_ep = 1, .cluster_id = 0x0006, .cmd_id = 0x80 }));
    try testing.expect(!map.filter(r, .{ .fc = 0x01, .dst_ep = 1, .cluster_id = 0x0006, .cmd_id = 0x02 }));
    // A command the cluster does not declare is still taken on an application cluster.
    try testing.expect(map.filter(r, .{ .fc = 0x01, .dst_ep = 1, .cluster_id = reply_id, .cmd_id = 0x7f }));
}

test "receive: the handler delivers taken commands and the second rule's globals, with the source and origin" {
    const r = receiver(receiver_dev);
    var buffer: [16]u8 = undefined;
    var capture: Capture = .{};
    var endpoints: [8]u8 = undefined;

    // A taken command to the broadcast endpoint: one indication per endpoint, ascending.
    const ping = frame_bytes(.{ .frame_type = .cluster, .tsn = 5, .command = rx.ping.id }, &.{0xaa}, &buffer);
    try testing.expect(!map.indicate(r, &aps(map.short_address(0x0001), 0xff, ha, reply_id, ping), null, capture.sink()));
    try testing.expectEqualSlices(u8, &.{ 1, 3 }, capture.endpoints(&endpoints));
    for (capture.indications[0..2]) |indication| {
        try testing.expectEqual(app.Address{ .short = 0x1234, .endpoint = 7, .ieee = 0xaa55 }, indication.source);
        try testing.expectEqual(reply_id, indication.cluster);
        try testing.expectEqual(app.Origin{ .unicast = .{ .broadcast_endpoint = true } }, indication.origin);
        try testing.expectEqualSlices(u8, ping, indication.frame);
    }

    // To a group: its members only, with the group.
    capture = .{};
    _ = map.indicate(r, &aps(map.group_address(0x20), 0, ha, reply_id, ping), null, capture.sink());
    try testing.expectEqualSlices(u8, &.{3}, capture.endpoints(&endpoints));
    try testing.expectEqual(app.Origin{ .group = 0x20 }, capture.indications[0].origin);

    // Report Attributes and a Default Response: delivered; a Read Attributes request: not.
    for ([_]u8{ 0x0a, 0x0b }) |command| {
        capture = .{};
        const global = frame_bytes(.{ .frame_type = .global, .direction = .to_client, .tsn = 1, .command = command }, &.{ 0, 0 }, &buffer);
        _ = map.indicate(r, &aps(map.short_address(0xffff), 0xff, 0xffff, 0x0402, global), null, capture.sink());
        try testing.expectEqualSlices(u8, &.{ 1, 3, 5 }, capture.endpoints(&endpoints));
        try testing.expectEqual(app.Origin{ .broadcast = .{ .address = 0xffff, .broadcast_endpoint = true } }, capture.indications[0].origin);
    }
    capture = .{};
    const read = frame_bytes(.{ .frame_type = .global, .tsn = 1, .command = 0x00 }, &.{ 0, 0 }, &buffer);
    _ = map.indicate(r, &aps(map.short_address(0x0001), 1, ha, reply_id, read), null, capture.sink());
    try testing.expectEqual(@as(usize, 0), capture.count);

    // The core's On/Off command: not delivered; its manufacturer-specific one: delivered.
    const toggle = frame_bytes(.{ .frame_type = .cluster, .tsn = 2, .command = 0x02 }, &.{}, &buffer);
    _ = map.indicate(r, &aps(map.short_address(0x0001), 0xff, ha, 0x0006, toggle), null, capture.sink());
    try testing.expectEqual(@as(usize, 0), capture.count);
    const vendor = frame_bytes(.{ .frame_type = .cluster, .manufacturer = 0x1234, .tsn = 3, .command = 0x80 }, &.{}, &buffer);
    _ = map.indicate(r, &aps(map.short_address(0x0001), 1, ha, 0x0006, vendor), null, capture.sink());
    try testing.expectEqualSlices(u8, &.{1}, capture.endpoints(&endpoints));
}

test "receive: an empty ASDU is one empty indication when the frame is for us; a non-ZCL ASDU is none" {
    const r = receiver(receiver_dev);
    var capture: Capture = .{};
    var empty = aps(map.short_address(0x0001), 0xff, ha, reply_id, &.{});
    empty.asdu = null;
    try testing.expect(!map.indicate(r, &empty, null, capture.sink()));
    try testing.expectEqual(@as(usize, 1), capture.count);
    try testing.expectEqual(@as(usize, 0), capture.indications[0].frame.len);

    // ZDO: never ours, so not counted.
    capture = .{};
    _ = map.indicate(r, &aps(map.short_address(0x0001), 0, 0x0000, 0x0013, &.{}), null, capture.sink());
    try testing.expectEqual(@as(usize, 0), capture.count);

    // Too short for a ZCL header.
    _ = map.indicate(r, &aps(map.short_address(0x0001), 1, ha, reply_id, &.{ 0x01, 0x02 }), null, capture.sink());
    _ = map.indicate(r, &aps(map.short_address(0x0001), 1, ha, reply_id, &.{ 0x03, 0x02, 0x00 }), null, capture.sink());
    try testing.expectEqual(@as(usize, 0), capture.count);
}

const Hook = struct {
    var calls: usize = 0;
    var consume = false;
    fn hook(_: [*c]const c.ezb_apsde_data_ind_t) callconv(.c) bool {
        calls += 1;
        return consume;
    }
};

test "receive: indication_hook sees every frame first; true consumes it" {
    const r = receiver(receiver_dev);
    var buffer: [16]u8 = undefined;
    const ping = frame_bytes(.{ .frame_type = .cluster, .tsn = 5, .command = rx.ping.id }, &.{}, &buffer);
    var capture: Capture = .{};
    Hook.calls = 0;
    Hook.consume = true;
    try testing.expect(map.indicate(r, &aps(map.short_address(0x0001), 1, ha, reply_id, ping), Hook.hook, capture.sink()));
    try testing.expectEqual(@as(usize, 1), Hook.calls);
    try testing.expectEqual(@as(usize, 0), capture.count);

    Hook.consume = false;
    try testing.expect(!map.indicate(r, &aps(map.short_address(0x0001), 1, ha, reply_id, ping), Hook.hook, capture.sink()));
    try testing.expectEqual(@as(usize, 2), Hook.calls);
    try testing.expectEqual(@as(usize, 1), capture.count);

    // A ZDO frame is offered to the hook too.
    _ = map.indicate(r, &aps(map.short_address(0x0001), 0, 0x0000, 0x0013, &.{ 0, 1 }), Hook.hook, capture.sink());
    try testing.expectEqual(@as(usize, 3), Hook.calls);
}

const FakeBackend = @import("testing.zig").FakeBackend;

const Answering = struct {
    endpoints: [8]u8 = undefined,
    count: usize = 0,
    responses: usize = 0,

    pub fn command(self: *Answering, _: anytype, request: app.CommandRequest) zcl.CommandResult {
        self.endpoints[self.count] = request.endpoint;
        self.count += 1;
        return .{ .status = .success };
    }
    pub fn zcl_response(self: *Answering, _: anytype, _: app.Response) void {
        self.responses += 1;
    }
};

fn started(a: anytype, backend: *FakeBackend, handler: *Answering, comptime options: app.Options(FakeBackend)) !void {
    try a.init(backend, handler, options);
    backend.inject_signal(.{ .initialized = .{ .result = .{ .status = .success }, .factory_new = false } });
    try a.process();
    backend.network = .{ .role = .router, .short_address = 0x0001, .pan_id = 1, .extended_pan_id = 1, .channel = 11 };
}

fn expect_success_default_response(logged: *const @import("testing.zig").LoggedSend, endpoint: u8, command: u8, status: zcl.Status) !void {
    try testing.expectEqual(endpoint, logged.source_endpoint);
    const frame = logged.decoded();
    try testing.expectEqual(codec.FrameType.global, frame.header.frame_type);
    try testing.expectEqual(@as(u8, 0x0b), frame.header.command);
    try testing.expectEqualSlices(u8, &.{ command, @backingInt(status) }, frame.payload);
    try testing.expect(logged.destination.eql(.{ .short = .{ .short = 0x1234, .endpoint = 7 } }));
}

test "receive: a cluster response unicast to the broadcast endpoint draws one SUCCESS Default Response per endpoint" {
    const App = app.Application(FakeBackend, Answering, receiver_dev);
    var backend: FakeBackend = .{};
    var handler: Answering = .{};
    var a: App = .{};
    try started(&a, &backend, &handler, .{ .commissioning = .manual });

    var buffer: [16]u8 = undefined;
    const answer = frame_bytes(.{ .frame_type = .cluster, .direction = .to_client, .tsn = 9, .command = rx.answer.id }, &.{}, &buffer);
    try testing.expect(!map.indicate(receiver(receiver_dev), &aps(map.short_address(0x0001), 0xff, ha, reply_id, answer), null, backend.sink.?));
    try a.process();
    try testing.expectEqual(@as(usize, 2), handler.responses);
    try testing.expectEqual(@as(usize, 2), backend.send_count);
    try expect_success_default_response(&backend.sends[0], 1, rx.answer.id, .success);
    try expect_success_default_response(&backend.sends[1], 3, rx.answer.id, .success);

    // The same to a group, or to a broadcast address: no Default Response.
    _ = map.indicate(receiver(receiver_dev), &aps(map.group_address(0x10), 0, ha, reply_id, answer), null, backend.sink.?);
    _ = map.indicate(receiver(receiver_dev), &aps(map.short_address(0xfffd), 0xff, ha, reply_id, answer), null, backend.sink.?);
    try a.process();
    try testing.expectEqual(@as(usize, 6), handler.responses);
    try testing.expectEqual(@as(usize, 2), backend.send_count);
}

test "receive: a sender the core names only by an IEEE address is answered at it, acknowledged" {
    const App = app.Application(FakeBackend, Answering, receiver_dev);
    var backend: FakeBackend = .{};
    var handler: Answering = .{};
    var a: App = .{};
    try started(&a, &backend, &handler, .{ .commissioning = .manual });

    var buffer: [16]u8 = undefined;
    const ping = frame_bytes(.{ .frame_type = .cluster, .tsn = 4, .command = rx.ping.id }, &.{}, &buffer);
    var ind = aps(map.short_address(0x0001), 1, ha, reply_id, ping);
    ind.src_address = map.ieee_address(0xbeef);
    _ = map.indicate(receiver(receiver_dev), &ind, null, backend.sink.?);
    try a.process();
    try testing.expectEqual(@as(usize, 1), backend.send_count);
    const destination = backend.sends[0].destination;
    try testing.expect(destination.eql(.{ .ieee = .{ .address = 0xbeef, .endpoint = 7 } }));
    const target = map.target(destination).?;
    try testing.expectEqual(@as(c_int, c.EZB_ADDR_MODE_EXT), @as(c_int, target.address.addr_mode));
    try testing.expectEqual(@as(u64, 0xbeef), map.ieee_from_c(target.address.u.extended_addr));
    try testing.expectEqual(@as(u8, @intCast(c.EZB_APSDE_TX_OPT_ACK_TX)), target.tx_options);
}

test "receive: with ring room for one indication, the lower endpoint id is queued and the other owed" {
    const small = comptime receiver_device(2);
    const App = app.Application(FakeBackend, Answering, small);
    var backend: FakeBackend = .{};
    var handler: Answering = .{};
    var a: App = .{};
    try started(&a, &backend, &handler, .{ .commissioning = .manual, .stack = .{ .binding_table_size = 1 } });

    // One ring entry taken, one left.
    backend.sink.?.signal(.{ .device_announced = .{ .short_address = 0x0bad, .ieee = 1 } });
    var buffer: [16]u8 = undefined;
    const ping = frame_bytes(.{ .frame_type = .cluster, .tsn = 4, .command = rx.ping.id }, &.{}, &buffer);
    _ = map.indicate(receiver(small), &aps(map.short_address(0x0001), 0xff, ha, reply_id, ping), null, backend.sink.?);
    try a.process();
    try testing.expectEqualSlices(u8, &.{1}, handler.endpoints[0..handler.count]);
    try testing.expectEqual(@as(usize, 2), backend.send_count);
    try expect_success_default_response(&backend.sends[0], 1, rx.ping.id, .success);
    try expect_success_default_response(&backend.sends[1], 3, rx.ping.id, .insufficient_space);
    try testing.expectEqual(@as(u32, 1), a.status().dropped_commands);
}

test "receive: an empty ASDU for our endpoints is counted in dropped_frames" {
    const App = app.Application(FakeBackend, Answering, receiver_dev);
    var backend: FakeBackend = .{};
    var handler: Answering = .{};
    var a: App = .{};
    try started(&a, &backend, &handler, .{ .commissioning = .manual });
    var empty = aps(map.short_address(0x0001), 0xff, ha, reply_id, &.{});
    empty.asdu = null;
    try testing.expect(!map.indicate(receiver(receiver_dev), &empty, null, backend.sink.?));
    try a.process();
    try testing.expectEqual(@as(u32, 1), a.status().dropped_frames);
    try testing.expectEqual(@as(usize, 0), handler.count);
}

test "confirmed ASDUs match by TSN, direction, manufacturer code and command" {
    const match = map.confirmed_match(&.{ 0x18, 0x21, 0x0b, 0x01, 0x00 }, 6, 1).?;
    try testing.expectEqual(@as(u8, 0x21), match.frame.tsn);
    try testing.expectEqual(@as(u16, 6), match.frame.cluster);
    try testing.expectEqual(@as(u8, 1), match.frame.source_endpoint);
    try testing.expectEqual(codec.FrameType.global, match.frame.frame_type);
    try testing.expectEqual(codec.Direction.to_client, match.frame.direction);
    try testing.expectEqual(@as(?u16, null), match.frame.manufacturer);
    try testing.expectEqual(@as(u8, 0x0b), match.frame.command);
    try testing.expect(map.confirmed_match(&.{0x18}, 6, 1) == null);
    // A manufacturer-specific cluster command: the code follows the frame control.
    const vendor = map.confirmed_match(&.{ 0x05, 0x34, 0x12, 0x22, 0x80 }, 6, 1).?;
    try testing.expectEqual(codec.FrameType.cluster, vendor.frame.frame_type);
    try testing.expectEqual(codec.Direction.to_server, vendor.frame.direction);
    try testing.expectEqual(@as(?u16, 0x1234), vendor.frame.manufacturer);
    try testing.expectEqual(@as(u8, 0x22), vendor.frame.tsn);
    try testing.expectEqual(@as(u8, 0x80), vendor.frame.command);
}
