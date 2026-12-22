//! A Zigbee device declared as comptime data: endpoints, the cluster instances
//! on each, and their initial attribute values. `check` holds the build-time
//! rules of zigbee-api.md table 6; `Application` refuses a device that breaks one.
const std = @import("std");
const zcl = @import("zcl.zig");

pub const Role = enum { coordinator, router, end_device };

/// Application profile identifiers (Zigbee PRO R23, application framework).
pub const Profile = enum(u16) { home_automation = 0x0104, _ };

/// Who answers a cluster's commands: the stack's own cluster logic, or the
/// application's handler (zigbee-api.md decision 3).
pub const Handling = enum { core, application };

pub const Value = struct {
    attribute: zcl.Attribute,
    /// Points at a `attribute.Type`.
    value: *const anyopaque,

    pub fn get(comptime self: Value) self.attribute.Type {
        return @as(*const self.attribute.Type, @ptrCast(@alignCast(self.value))).*;
    }
};

pub const ClusterInstance = struct {
    cluster: zcl.Cluster,
    side: zcl.Side,
    handled: Handling = .core,
    /// The Cluster Revision first, then every attribute that has a value.
    values: []const Value,

    pub fn handled_by(comptime self: ClusterInstance, comptime handled: Handling) ClusterInstance {
        var copy = self;
        copy.handled = handled;
        return copy;
    }
};

/// An instance of `cluster` on `side`. Attributes left null take their
/// default when they are mandatory and are absent otherwise.
pub fn instance(comptime cluster: zcl.Cluster, comptime side: zcl.Side, comptime values: zcl.Values(cluster, side)) ClusterInstance {
    return comptime blk: {
        var count = 1;
        for (cluster.attributes) |a| {
            if (a.side == side and value_of(a, values) != null) count += 1;
        }
        var list: [count]Value = undefined;
        const revision = zcl.cluster_revision(cluster, side);
        list[0] = .{ .attribute = revision, .value = revision.default.? };
        var i = 1;
        for (cluster.attributes) |a| {
            if (a.side != side) continue;
            const value = value_of(a, values) orelse continue;
            const stored: a.Type = value;
            list[i] = .{ .attribute = a, .value = &stored };
            i += 1;
        }
        const final = list;
        break :blk .{ .cluster = cluster, .side = side, .values = &final };
    };
}

fn value_of(comptime a: zcl.Attribute, comptime values: anytype) ?a.Type {
    const given = @field(values, a.name);
    if (@typeInfo(@TypeOf(given)) != .optional) return given;
    if (given) |value| return value;
    return if (a.mandatory) a.default_value() else null;
}

pub const Endpoint = struct {
    id: u8,
    profile: Profile = .home_automation,
    device_id: u16,
    device_version: u4 = 0,
    servers: []const ClusterInstance = &.{},
    clients: []const ClusterInstance = &.{},
};

pub const Device = struct {
    role: Role,
    /// An end device that turns its receiver off when idle.
    sleepy: bool = false,
    endpoints: []const Endpoint,
    /// The longest value or command payload the event ring holds; at least the
    /// longest declared attribute value.
    max_payload_len: usize = 64,
    /// Event ring entries.
    event_capacity: usize = 24,
    /// Sends awaiting confirmation (`Application.send`, `report`, `respond`).
    send_capacity: usize = 4,
    /// Failure Default Responses owed for commands that could not be queued.
    owed_capacity: usize = 4,
};

/// An attribute named by its whole key (zigbee-api.md invariants).
pub const AttributeKey = struct {
    endpoint: u8,
    cluster: u16,
    side: zcl.Side,
    attribute: u16,
    manufacturer: ?u16 = null,

    pub fn of(endpoint: u8, comptime attribute: zcl.Attribute) AttributeKey {
        return .{
            .endpoint = endpoint,
            .cluster = attribute.cluster,
            .side = attribute.side,
            .attribute = attribute.id,
            .manufacturer = attribute.manufacturer,
        };
    }

    pub fn eql(a: AttributeKey, b: AttributeKey) bool {
        return a.endpoint == b.endpoint and a.cluster == b.cluster and a.side == b.side and
            a.attribute == b.attribute and a.manufacturer == b.manufacturer;
    }
};

pub const DeclaredAttribute = struct {
    key: AttributeKey,
    value: Value,
};

/// Every attribute the device declares, in declaration order.
pub fn attributes(comptime device: Device) []const DeclaredAttribute {
    return comptime blk: {
        var count = 0;
        for (device.endpoints) |ep| for (instances(ep)) |ci| {
            count += ci.values.len;
        };
        var list: [count]DeclaredAttribute = undefined;
        var i = 0;
        for (device.endpoints) |ep| for (instances(ep)) |ci| for (ci.values) |v| {
            list[i] = .{ .key = AttributeKey.of(ep.id, v.attribute), .value = v };
            i += 1;
        };
        const final = list;
        break :blk &final;
    };
}

/// A command one of the device's cluster instances receives: a command whose
/// receiving side is the instance's side.
pub const DeclaredCommand = struct {
    endpoint: u8,
    handled: Handling,
    command: zcl.Command,
};

pub fn received_commands(comptime device: Device) []const DeclaredCommand {
    return comptime blk: {
        var count = 0;
        for (device.endpoints) |ep| for (instances(ep)) |ci| for (ci.cluster.commands) |cmd| {
            if (cmd.side == ci.side) count += 1;
        };
        var list: [count]DeclaredCommand = undefined;
        var i = 0;
        for (device.endpoints) |ep| for (instances(ep)) |ci| for (ci.cluster.commands) |cmd| {
            if (cmd.side != ci.side) continue;
            list[i] = .{ .endpoint = ep.id, .handled = ci.handled, .command = cmd };
            i += 1;
        };
        const final = list;
        break :blk &final;
    };
}

/// Decision 3: whether the application takes a cluster-specific command,
/// rather than the core: its cluster is declared `.handled = .application` on
/// that endpoint and receiving side, or it is a declared manufacturer-specific
/// command. A function of the declaration alone, which `Application` and a
/// backend both call, so the two cannot disagree.
pub fn takes(comptime device: Device, endpoint: u8, cluster: u16, direction: zcl.codec.Direction, manufacturer: ?u16, command: u8) bool {
    const side: zcl.Side = if (direction == .to_server) .server else .client;
    inline for (device.endpoints) |ep| {
        if (ep.id == endpoint) {
            inline for (comptime instances(ep)) |ci| {
                if (ci.handled == .application and ci.cluster.id == cluster and ci.side == side) return true;
            }
        }
    }
    if (manufacturer == null) return false;
    inline for (comptime received_commands(device)) |declared| {
        if (declared.command.manufacturer != null and declared.endpoint == endpoint and
            declared.command.cluster == cluster and declared.command.side == side and
            declared.command.id == command and declared.command.manufacturer == manufacturer) return true;
    }
    return false;
}

pub fn instances(comptime ep: Endpoint) []const ClusterInstance {
    return comptime ep.servers ++ ep.clients;
}

pub fn find_instance(comptime device: Device, comptime endpoint: u8, comptime cluster: u16, comptime side: zcl.Side) ?ClusterInstance {
    for (device.endpoints) |ep| {
        if (ep.id != endpoint) continue;
        for (instances(ep)) |ci| {
            if (ci.cluster.id == cluster and ci.side == side) return ci;
        }
    }
    return null;
}

pub fn declares_attribute(comptime device: Device, comptime endpoint: u8, comptime attribute: zcl.Attribute) bool {
    const key = AttributeKey.of(endpoint, attribute);
    for (attributes(device)) |declared| {
        if (declared.key.eql(key)) return declared.value.attribute.data_type == attribute.data_type and
            declared.value.attribute.Type == attribute.Type;
    }
    return false;
}

fn fail(comptime format: []const u8, comptime args: anytype) []const u8 {
    return std.fmt.comptimePrint(format, args);
}

/// The first rule of table 6 the device breaks, or null. Each message names
/// the rule; `validate` turns it into a compile error.
pub fn check(comptime device: Device) ?[]const u8 {
    comptime {
        @setEvalBranchQuota(100_000);
        if (device.sleepy and device.role != .end_device) return "only an end device can be sleepy";
        if (device.event_capacity == 0 or device.send_capacity == 0 or device.owed_capacity == 0)
            return "event, send and owed capacities must be at least 1";
        for (device.endpoints, 0..) |ep, i| {
            if (ep.id < 1 or ep.id > 240) return fail("endpoint {d}: endpoint ids are 1-240", .{ep.id});
            for (device.endpoints[0..i]) |other| {
                if (other.id == ep.id) return fail("endpoint {d}: endpoint ids must be unique", .{ep.id});
            }
            for (ep.servers) |ci| if (ci.side != .server) return fail("endpoint {d}: cluster 0x{x:0>4} in servers is a client instance", .{ ep.id, ci.cluster.id });
            for (ep.clients) |ci| if (ci.side != .client) return fail("endpoint {d}: cluster 0x{x:0>4} in clients is a server instance", .{ ep.id, ci.cluster.id });
            const all = instances(ep);
            for (all, 0..) |ci, j| {
                for (all[0..j]) |other| {
                    if (other.cluster.id == ci.cluster.id and other.side == ci.side)
                        return fail("endpoint {d}: cluster 0x{x:0>4} appears twice on the {s} side", .{ ep.id, ci.cluster.id, @tagName(ci.side) });
                }
                if (check_cluster(ci.cluster)) |message| return fail("endpoint {d}: {s}", .{ ep.id, message });
                if (check_instance(device, ci)) |message| return fail("endpoint {d}: {s}", .{ ep.id, message });
            }
        }
        return null;
    }
}

fn check_cluster(comptime cluster: zcl.Cluster) ?[]const u8 {
    for (cluster.attributes, 0..) |a, i| {
        if (a.cluster != cluster.id) return fail("attribute {s} belongs to cluster 0x{x:0>4}, not 0x{x:0>4}", .{ a.name, a.cluster, cluster.id });
        if (a.id == 0xfffd) return fail("cluster 0x{x:0>4} declares the Cluster Revision; it comes from Cluster.revision", .{cluster.id});
        if (@typeInfo(a.Type) == .float and (nan_bound(a.Type, a.min) or nan_bound(a.Type, a.max)))
            return fail("cluster 0x{x:0>4}: attribute {s} declares a NaN bound; a bound is a number", .{ cluster.id, a.name });
        for (cluster.attributes[0..i]) |b| {
            if (a.id == b.id and a.side == b.side and a.manufacturer == b.manufacturer)
                return fail("cluster 0x{x:0>4}: attribute 0x{x:0>4} is declared twice on the same key", .{ cluster.id, a.id });
        }
    }
    for (cluster.commands, 0..) |c, i| {
        if (c.cluster != cluster.id) return fail("command {s} belongs to cluster 0x{x:0>4}, not 0x{x:0>4}", .{ c.name, c.cluster, cluster.id });
        zcl.codec.validate_command(c);
        for (cluster.commands[0..i]) |d| {
            if (c.id == d.id and c.side == d.side and c.manufacturer == d.manufacturer)
                return fail("cluster 0x{x:0>4}: command 0x{x:0>2} is declared twice on the same key", .{ cluster.id, c.id });
        }
    }
    return null;
}

/// A NaN bound would make every ordered comparison with it false, so it
/// would bound nothing.
fn nan_bound(comptime T: type, comptime bound: ?*const anyopaque) bool {
    const ptr = bound orelse return false;
    return std.math.isNan(@as(*const T, @ptrCast(@alignCast(ptr))).*);
}

fn check_instance(comptime device: Device, comptime ci: ClusterInstance) ?[]const u8 {
    for (ci.values, 0..) |v, i| {
        if (v.attribute.side != ci.side or v.attribute.cluster != ci.cluster.id)
            return fail("cluster 0x{x:0>4}: value for {s} is not an attribute of this instance", .{ ci.cluster.id, v.attribute.name });
        for (ci.values[0..i]) |w| {
            if (v.attribute.id == w.attribute.id and v.attribute.manufacturer == w.attribute.manufacturer)
                return fail("cluster 0x{x:0>4}: attribute 0x{x:0>4} has two values", .{ ci.cluster.id, v.attribute.id });
        }
        if (!v.attribute.valid(v.get()))
            return fail("cluster 0x{x:0>4}: value of {s} is outside its declared range", .{ ci.cluster.id, v.attribute.name });
        const size = zcl.codec.max_value_len(v.attribute.data_type, v.attribute.Type);
        if (size > device.max_payload_len)
            return fail("cluster 0x{x:0>4}: {s} needs {d} octets, more than max_payload_len", .{ ci.cluster.id, v.attribute.name, size });
    }
    const revision = for (ci.values) |v| {
        if (v.attribute.id == 0xfffd and v.attribute.manufacturer == null) break v;
    } else return fail("cluster 0x{x:0>4}: the Cluster Revision has no value", .{ci.cluster.id});
    if (revision.get() != ci.cluster.revision)
        return fail("cluster 0x{x:0>4}: the Cluster Revision differs from its definition", .{ci.cluster.id});
    for (ci.cluster.attributes) |a| {
        if (!a.mandatory or a.side != ci.side) continue;
        for (ci.values) |v| {
            if (v.attribute.id == a.id and v.attribute.manufacturer == a.manufacturer) break;
        } else return fail("cluster 0x{x:0>4}: mandatory attribute {s} has no value or default", .{ ci.cluster.id, a.name });
    }
    return null;
}

pub fn validate(comptime device: Device) void {
    if (comptime check(device)) |message| @compileError("Zigbee device: " ++ message);
}

const testing = std.testing;
const clusters = zcl.clusters;

fn expect_rule(comptime device: Device, comptime fragment: []const u8) !void {
    const message = comptime check(device) orelse "";
    if (message.len == 0) return error.TestExpectedError;
    if (std.mem.find(u8, message, fragment) == null) {
        std.debug.print("message: {s}\n", .{message});
        return error.TestUnexpectedError;
    }
}

const custom_id: u16 = 0xfc00;
const custom_level = zcl.attribute(u8, .{ .cluster = custom_id, .id = 0x0000, .name = "level", .data_type = .uint8, .access = .rw, .mandatory = true, .min = 1, .max = 9 });
const custom_label = zcl.attribute(zcl.String(80), .{ .cluster = custom_id, .id = 0x0001, .name = "label", .data_type = .string });
const custom: zcl.Cluster = .{ .id = custom_id, .revision = 1, .name = "custom", .attributes = &.{ custom_level, custom_label } };

test "table 6: endpoint ids are 1-240 and unique" {
    try expect_rule(.{ .role = .router, .endpoints = &.{.{ .id = 0, .device_id = 0 }} }, "endpoint ids are 1-240");
    try expect_rule(.{ .role = .router, .endpoints = &.{.{ .id = 241, .device_id = 0 }} }, "endpoint ids are 1-240");
    try expect_rule(.{ .role = .router, .endpoints = &.{ .{ .id = 3, .device_id = 0 }, .{ .id = 3, .device_id = 0 } } }, "must be unique");
    try testing.expectEqual(@as(?[]const u8, null), comptime check(.{ .role = .router, .endpoints = &.{ .{ .id = 1, .device_id = 0 }, .{ .id = 240, .device_id = 0 } } }));
}

test "table 6: a cluster appears once per endpoint and side" {
    try expect_rule(.{ .role = .router, .endpoints = &.{.{ .id = 1, .device_id = 0, .servers = &.{ clusters.on_off.instance(.{}), clusters.on_off.instance(.{}) } }} }, "appears twice");
    try expect_rule(.{ .role = .router, .endpoints = &.{.{ .id = 1, .device_id = 0, .servers = &.{clusters.on_off.client()} }} }, "is a client instance");
    try testing.expectEqual(@as(?[]const u8, null), comptime check(.{ .role = .router, .endpoints = &.{.{ .id = 1, .device_id = 0, .servers = &.{clusters.on_off.instance(.{})}, .clients = &.{clusters.on_off.client()} }} }));
}

test "table 6: attribute and command keys are unique on the whole key" {
    const again = zcl.attribute(u8, .{ .cluster = custom_id, .id = 0x0000, .name = "again", .data_type = .uint8 });
    const twice: zcl.Cluster = .{ .id = custom_id, .revision = 1, .name = "twice", .attributes = &.{ custom_level, again } };
    try expect_rule(.{ .role = .router, .endpoints = &.{.{ .id = 1, .device_id = 0, .servers = &.{instance(twice, .server, .{ .level = 1 })} }} }, "declared twice");
    const manufacturer = zcl.attribute(u8, .{ .cluster = custom_id, .id = 0x0000, .manufacturer = 0x1234, .name = "vendor_level", .data_type = .uint8 });
    const both: zcl.Cluster = .{ .id = custom_id, .revision = 1, .name = "both", .attributes = &.{ custom_level, manufacturer } };
    try testing.expectEqual(@as(?[]const u8, null), comptime check(.{ .role = .router, .endpoints = &.{.{ .id = 1, .device_id = 0, .servers = &.{instance(both, .server, .{ .level = 1 })} }} }));
    const ping: zcl.Command = .{ .cluster = custom_id, .id = 1, .name = "ping" };
    const pings: zcl.Cluster = .{ .id = custom_id, .revision = 1, .name = "pings", .commands = &.{ ping, ping } };
    try expect_rule(.{ .role = .router, .endpoints = &.{.{ .id = 1, .device_id = 0, .servers = &.{instance(pings, .server, .{})} }} }, "command 0x01 is declared twice");
    const vendor_ping: zcl.Command = .{ .cluster = custom_id, .id = 1, .manufacturer = 0x1234, .name = "vendor_ping" };
    const reply: zcl.Command = .{ .cluster = custom_id, .id = 1, .side = .client, .name = "reply" };
    const distinct: zcl.Cluster = .{ .id = custom_id, .revision = 1, .name = "distinct", .commands = &.{ ping, vendor_ping, reply } };
    try testing.expectEqual(@as(?[]const u8, null), comptime check(.{ .role = .router, .endpoints = &.{.{ .id = 1, .device_id = 0, .servers = &.{instance(distinct, .server, .{})} }} }));
}

test "table 6: Cluster Revision comes from the definition and is not redeclared" {
    const revision = zcl.attribute(u16, .{ .cluster = custom_id, .id = 0xfffd, .name = "rev", .data_type = .uint16 });
    const own: zcl.Cluster = .{ .id = custom_id, .revision = 1, .name = "own", .attributes = &.{revision} };
    try expect_rule(.{ .role = .router, .endpoints = &.{.{ .id = 1, .device_id = 0, .servers = &.{instance(own, .server, .{})} }} }, "declares the Cluster Revision");
    comptime var edited = instance(custom, .server, .{ .level = 1 });
    comptime {
        var values = edited.values[0..edited.values.len].*;
        const other: u16 = 2;
        values[0] = .{ .attribute = values[0].attribute, .value = &other };
        const final = values;
        edited.values = &final;
    }
    try expect_rule(.{ .role = .router, .endpoints = &.{.{ .id = 1, .device_id = 0, .servers = &.{edited} }} }, "Cluster Revision differs");
}

test "table 6: every mandatory attribute has a value or a default" {
    comptime var missing = instance(custom, .server, .{ .level = 1 });
    comptime missing.values = missing.values[0..1];
    try expect_rule(.{ .role = .router, .endpoints = &.{.{ .id = 1, .device_id = 0, .servers = &.{missing} }} }, "mandatory attribute level");
    // A mandatory attribute without a default is a required field of Values.
    try testing.expect(@typeInfo(@FieldType(zcl.Values(custom, .server), "level")) != .optional);
}

test "table 6: a value fits its declared range and the payload bound" {
    try expect_rule(.{ .role = .router, .endpoints = &.{.{ .id = 1, .device_id = 0, .servers = &.{instance(custom, .server, .{ .level = 10 })} }} }, "outside its declared range");
    try expect_rule(.{ .role = .router, .endpoints = &.{.{ .id = 1, .device_id = 0, .servers = &.{instance(custom, .server, .{ .level = 1, .label = .init("x") })} }} }, "more than max_payload_len");
    try testing.expectEqual(@as(?[]const u8, null), comptime check(.{ .role = .router, .max_payload_len = 81, .endpoints = &.{.{ .id = 1, .device_id = 0, .servers = &.{instance(custom, .server, .{ .level = 9, .label = .init("x") })} }} }));
}

test "table 6: a float value or bound is not NaN unless NaN is the default" {
    const nan = std.math.nan(f32);
    const scale = zcl.attribute(f32, .{ .cluster = custom_id, .id = 0x0002, .name = "scale", .data_type = .single, .min = 0, .max = 100 });
    const scaled: zcl.Cluster = .{ .id = custom_id, .revision = 1, .name = "scaled", .attributes = &.{scale} };
    try expect_rule(.{ .role = .router, .endpoints = &.{.{ .id = 1, .device_id = 0, .servers = &.{instance(scaled, .server, .{ .scale = nan })} }} }, "value of scale is outside its declared range");
    const unknown = zcl.attribute(f32, .{ .cluster = custom_id, .id = 0x0002, .name = "unknown", .data_type = .single, .default = nan, .min = 0, .max = 100 });
    const unknowns: zcl.Cluster = .{ .id = custom_id, .revision = 1, .name = "unknowns", .attributes = &.{unknown} };
    try testing.expectEqual(@as(?[]const u8, null), comptime check(.{ .role = .router, .endpoints = &.{.{ .id = 1, .device_id = 0, .servers = &.{instance(unknowns, .server, .{ .unknown = nan })} }} }));
    const low = zcl.attribute(f32, .{ .cluster = custom_id, .id = 0x0002, .name = "low", .data_type = .single, .min = nan });
    const lows: zcl.Cluster = .{ .id = custom_id, .revision = 1, .name = "lows", .attributes = &.{low} };
    try expect_rule(.{ .role = .router, .endpoints = &.{.{ .id = 1, .device_id = 0, .servers = &.{instance(lows, .server, .{})} }} }, "attribute low declares a NaN bound");
    const high = zcl.attribute(f64, .{ .cluster = custom_id, .id = 0x0002, .name = "high", .data_type = .double, .max = std.math.nan(f64) });
    const highs: zcl.Cluster = .{ .id = custom_id, .revision = 1, .name = "highs", .attributes = &.{high} };
    try expect_rule(.{ .role = .router, .endpoints = &.{.{ .id = 1, .device_id = 0, .servers = &.{instance(highs, .server, .{})} }} }, "attribute high declares a NaN bound");
}

test "table 6: only an end device is sleepy; capacities are positive" {
    try expect_rule(.{ .role = .router, .sleepy = true, .endpoints = &.{} }, "only an end device");
    try expect_rule(.{ .role = .end_device, .send_capacity = 0, .endpoints = &.{} }, "capacities");
    try testing.expectEqual(@as(?[]const u8, null), comptime check(.{ .role = .end_device, .sleepy = true, .endpoints = &.{} }));
}

test "attribute and command tables flatten the declaration" {
    const dev: Device = comptime .{ .role = .router, .endpoints = &.{
        .{ .id = 1, .device_id = 0, .servers = &.{ clusters.on_off.instance(.{ .on_time = 5 }), instance(custom, .server, .{ .level = 2 }).handled_by(.application) } },
        .{ .id = 2, .device_id = 0, .clients = &.{clusters.identify.client()} },
    } };
    const attrs = comptime attributes(dev);
    try testing.expectEqual(@as(usize, 2 + 1 + 2 + 1), attrs.len);
    try testing.expect(comptime declares_attribute(dev, 1, clusters.on_off.attributes.on_time));
    try testing.expect(!comptime declares_attribute(dev, 1, clusters.on_off.attributes.off_wait_time));
    try testing.expect(!comptime declares_attribute(dev, 2, clusters.on_off.attributes.on_time));
    const commands = comptime received_commands(dev);
    // On/Off server receives six commands; custom none; the Identify client receives its query response.
    try testing.expectEqual(@as(usize, 7), commands.len);
    try testing.expectEqual(Handling.core, commands[0].handled);
    try testing.expectEqual(@as(u8, 2), commands[6].endpoint);
    try testing.expect((comptime find_instance(dev, 1, custom_id, .server)).?.handled == .application);
    try testing.expect(comptime find_instance(dev, 1, custom_id, .client) == null);
}
