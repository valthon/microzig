//! Portable ZCL revision 8 data types (07-5123-08, Data Types).
const std = @import("std");
pub const codec = @import("zcl/codec.zig");
pub const foundation = @import("zcl/foundation.zig");
pub const clusters = @import("zcl/clusters.zig");
pub const Side = enum { server, client };
pub const Utc = enum(u32) { _ };
pub const DataType = enum(u8) {
    boolean = 0x10,
    map8 = 0x18,
    map16 = 0x19,
    map24 = 0x1a,
    map32 = 0x1b,
    map40 = 0x1c,
    map48 = 0x1d,
    map56 = 0x1e,
    map64 = 0x1f,
    uint8 = 0x20,
    uint16 = 0x21,
    uint24 = 0x22,
    uint32 = 0x23,
    uint40 = 0x24,
    uint48 = 0x25,
    uint56 = 0x26,
    uint64 = 0x27,
    int8 = 0x28,
    int16 = 0x29,
    int24 = 0x2a,
    int32 = 0x2b,
    int40 = 0x2c,
    int48 = 0x2d,
    int56 = 0x2e,
    int64 = 0x2f,
    enum8 = 0x30,
    enum16 = 0x31,
    semi = 0x38,
    single = 0x39,
    double = 0x3a,
    octstr = 0x41,
    string = 0x42,
    octstr16 = 0x43,
    string16 = 0x44,
    utc = 0xe2,
    cluster_id = 0xe8,
    attribute_id = 0xe9,
    eui64 = 0xf0,
    key128 = 0xf1,
    _,
};
pub const Status = enum(u8) {
    success = 0x00,
    failure = 0x01,
    not_authorized = 0x7e,
    malformed_command = 0x80,
    unsupported_cluster_command = 0x81,
    unsupported_general_command = 0x82,
    unsupported_manufacturer_cluster_command = 0x83,
    unsupported_manufacturer_general_command = 0x84,
    invalid_field = 0x85,
    unsupported_attribute = 0x86,
    invalid_value = 0x87,
    read_only = 0x88,
    insufficient_space = 0x89,
    duplicate_exists = 0x8a,
    not_found = 0x8b,
    unreportable_attribute = 0x8c,
    invalid_data_type = 0x8d,
    invalid_selector = 0x8e,
    write_only = 0x8f,
    inconsistent_startup_state = 0x90,
    defined_out_of_band = 0x91,
    inconsistent = 0x92,
    action_denied = 0x93,
    timeout = 0x94,
    abort = 0x95,
    invalid_image = 0x96,
    wait_for_data = 0x97,
    no_image_available = 0x98,
    require_more_image = 0x99,
    notification_pending = 0x9a,
    hardware_failure = 0xc0,
    software_failure = 0xc1,
    calibration_error = 0xc2,
    unsupported_cluster = 0xc3,
    _,
};
pub const CommandResult = union(enum) { status: Status, responded: void };

/// ZCL 8 attribute access: readable, writable by peers, reportable, scene member.
pub const Access = struct {
    read: bool = true,
    write: bool = false,
    report: bool = false,
    scene: bool = false,

    pub const r: Access = .{};
    pub const rw: Access = .{ .write = true };
    pub const rp: Access = .{ .report = true };
    pub const rwp: Access = .{ .write = true, .report = true };
    pub const rps: Access = .{ .report = true, .scene = true };
};

/// An attribute definition. The default, minimum and maximum point at values of
/// `Type`; build one with `attribute` so they are checked.
pub const Attribute = struct {
    cluster: u16,
    side: Side = .server,
    id: u16,
    manufacturer: ?u16 = null,
    name: [:0]const u8,
    data_type: DataType,
    Type: type,
    access: Access = .{},
    mandatory: bool = false,
    default: ?*const anyopaque = null,
    min: ?*const anyopaque = null,
    max: ?*const anyopaque = null,

    pub fn default_value(comptime self: Attribute) ?self.Type {
        const ptr = self.default orelse return null;
        return @as(*const self.Type, @ptrCast(@alignCast(ptr))).*;
    }

    /// A value is valid when it lies within the declared range, or equals the
    /// declared default: ZCL ranges exclude the sentinels ("unknown",
    /// "use another attribute") that several defaults are. NaN, the
    /// floating-point non-value, lies inside no range: it is valid only where
    /// no range is declared or the default is NaN. Infinities meet the bounds
    /// by order.
    pub fn valid(comptime self: Attribute, value: self.Type) bool {
        const info = @typeInfo(self.Type);
        if (info != .int and info != .float) return true;
        if (info == .float and std.math.isNan(value)) {
            if (self.default_value()) |default| if (std.math.isNan(default)) return true;
            return self.min == null and self.max == null;
        }
        if (self.default_value()) |default| if (value == default) return true;
        if (self.min) |ptr| if (value < @as(*const self.Type, @ptrCast(@alignCast(ptr))).*) return false;
        if (self.max) |ptr| if (value > @as(*const self.Type, @ptrCast(@alignCast(ptr))).*) return false;
        return true;
    }
};

pub fn AttributeSpec(comptime T: type) type {
    return struct {
        cluster: u16,
        side: Side = .server,
        id: u16,
        manufacturer: ?u16 = null,
        name: [:0]const u8,
        data_type: DataType,
        access: Access = .{},
        mandatory: bool = false,
        default: ?T = null,
        min: ?T = null,
        max: ?T = null,
    };
}

pub fn attribute(comptime T: type, comptime spec: AttributeSpec(T)) Attribute {
    comptime codec.validate_type(spec.data_type, T);
    const holder = struct {
        const default: ?T = spec.default;
        const min: ?T = spec.min;
        const max: ?T = spec.max;
    };
    return .{
        .cluster = spec.cluster,
        .side = spec.side,
        .id = spec.id,
        .manufacturer = spec.manufacturer,
        .name = spec.name,
        .data_type = spec.data_type,
        .Type = T,
        .access = spec.access,
        .mandatory = spec.mandatory,
        .default = if (holder.default != null) &holder.default.? else null,
        .min = if (holder.min != null) &holder.min.? else null,
        .max = if (holder.max != null) &holder.max.? else null,
    };
}

/// The Cluster Revision global attribute (0xfffd) every cluster instance carries.
pub fn cluster_revision(comptime cluster: Cluster, comptime side: Side) Attribute {
    return attribute(u16, .{
        .cluster = cluster.id,
        .side = side,
        .id = 0xfffd,
        .name = "cluster_revision",
        .data_type = .uint16,
        .mandatory = true,
        .default = cluster.revision,
    });
}

/// A cluster-specific command. `side` is the side that receives it: `.server`
/// for client-to-server commands. `Payload` is a struct whose fields are
/// encoded in order with the data types in `fields`; a trailing run of
/// optional fields may be absent on the wire. `response_to` names the
/// request a cluster response answers.
pub const Command = struct {
    cluster: u16,
    id: u8,
    side: Side = .server,
    manufacturer: ?u16 = null,
    name: [:0]const u8,
    Payload: type = struct {},
    fields: []const DataType = &.{},
    response_to: ?u8 = null,

    pub fn direction(comptime self: Command) codec.Direction {
        return if (self.side == .server) .to_server else .to_client;
    }
};

/// A cluster definition. `revision` has no default: every cluster carries its
/// Cluster Revision (ZCL 8, global attributes).
pub const Cluster = struct {
    id: u16,
    revision: u16,
    name: [:0]const u8,
    attributes: []const Attribute = &.{},
    commands: []const Command = &.{},
};

/// The initial values of a cluster instance's attributes on one side: a field
/// per attribute. A mandatory attribute without a default must be given.
pub fn Values(comptime cluster: Cluster, comptime side: Side) type {
    comptime {
        var count = 0;
        for (cluster.attributes) |a| {
            if (a.side == side) count += 1;
        }
        var names: [count][:0]const u8 = undefined;
        var types: [count]type = undefined;
        var attrs: [count]std.lang.Type.Struct.FieldAttributes = undefined;
        var i = 0;
        for (cluster.attributes) |a| {
            if (a.side != side) continue;
            names[i] = a.name;
            if (a.mandatory and a.default == null) {
                types[i] = a.Type;
                attrs[i] = .{};
            } else {
                types[i] = ?a.Type;
                const none: ?a.Type = null;
                attrs[i] = .{ .default_value_ptr = &none };
            }
            i += 1;
        }
        return @Struct(.auto, null, &names, &types, &attrs);
    }
}

/// Length is explicit; unused capacity is never put on the wire.
pub fn Bytes(comptime capacity: usize) type {
    if (capacity > 65534) @compileError("ZCL string capacity exceeds valid 16-bit length");
    return struct {
        const Self = @This();
        pub const max_len = capacity;
        data: [capacity]u8 = @splat(0),
        len: usize = 0,

        pub fn init(comptime value: []const u8) Self {
            if (value.len > capacity) @compileError("ZCL string exceeds declared capacity");
            var result: Self = .{ .len = value.len };
            @memcpy(result.data[0..value.len], value);
            return result;
        }

        pub fn from_slice(value: []const u8) error{InvalidValue}!Self {
            if (value.len > capacity) return error.InvalidValue;
            var result: Self = .{ .len = value.len };
            @memcpy(result.data[0..value.len], value);
            return result;
        }
    };
}

pub fn String(comptime capacity: usize) type {
    return Bytes(capacity);
}

test "bounded strings reject oversized runtime input" {
    const Value = String(2);
    const value = Value.init("ab");
    try std.testing.expectEqualSlices(u8, "ab", value.data[0..value.len]);
    try std.testing.expectError(error.InvalidValue, Value.from_slice("abc"));
}

test "attribute declarations keep typed defaults and ranges; sentinels stay valid" {
    const level = attribute(u16, .{
        .cluster = 0x0008,
        .id = 0x0012,
        .name = "on_transition_time",
        .data_type = .uint16,
        .default = 0xffff,
        .min = 0x0000,
        .max = 0xfffe,
    });
    try std.testing.expectEqual(@as(?u16, 0xffff), comptime level.default_value());
    try std.testing.expect(level.valid(0xfffe));
    try std.testing.expect(level.valid(0xffff));
    const bounded = attribute(i16, .{ .cluster = 1, .id = 1, .name = "x", .data_type = .int16, .min = -5, .max = 5 });
    try std.testing.expect(!bounded.valid(-6));
    try std.testing.expect(!bounded.valid(6));
    try std.testing.expect(bounded.valid(0));
    try std.testing.expectEqual(@as(?i16, null), comptime bounded.default_value());
}

test "NaN lies inside no declared range unless it is the default; infinities meet bounds by order" {
    const nan = std.math.nan(f32);
    const bounded = attribute(f32, .{ .cluster = 1, .id = 1, .name = "x", .data_type = .single, .min = 0, .max = 100 });
    try std.testing.expect(!bounded.valid(nan));
    try std.testing.expect(!bounded.valid(-nan));
    try std.testing.expect(!bounded.valid(std.math.snan(f32)));
    try std.testing.expect(!bounded.valid(std.math.inf(f32)));
    try std.testing.expect(!bounded.valid(-std.math.inf(f32)));
    try std.testing.expect(bounded.valid(0));
    try std.testing.expect(bounded.valid(100));
    const upper = attribute(f64, .{ .cluster = 1, .id = 2, .name = "y", .data_type = .double, .max = 2 });
    try std.testing.expect(!upper.valid(std.math.nan(f64)));
    try std.testing.expect(upper.valid(-std.math.inf(f64)));
    // The declared non-value: any NaN matches a NaN default.
    const unknown = attribute(f16, .{ .cluster = 1, .id = 3, .name = "z", .data_type = .semi, .default = std.math.nan(f16), .min = 0, .max = 1000 });
    try std.testing.expect(unknown.valid(std.math.nan(f16)));
    try std.testing.expect(unknown.valid(-std.math.snan(f16)));
    try std.testing.expect(!unknown.valid(1001));
    // Without a range, every value is valid, as for an integer.
    const free = attribute(f32, .{ .cluster = 1, .id = 4, .name = "w", .data_type = .single });
    try std.testing.expect(free.valid(nan));
    try std.testing.expect(free.valid(std.math.inf(f32)));
}

test "Values makes mandatory attributes without a default required" {
    const cluster: Cluster = .{ .id = 0xfc00, .revision = 1, .name = "test", .attributes = &.{
        attribute(u8, .{ .cluster = 0xfc00, .id = 0, .name = "required", .data_type = .uint8, .mandatory = true }),
        attribute(u8, .{ .cluster = 0xfc00, .id = 1, .name = "defaulted", .data_type = .uint8, .mandatory = true, .default = 3 }),
        attribute(bool, .{ .cluster = 0xfc00, .id = 2, .name = "optional", .data_type = .boolean }),
        attribute(u8, .{ .cluster = 0xfc00, .side = .client, .id = 0, .name = "client_only", .data_type = .uint8 }),
    } };
    const V = Values(cluster, .server);
    const value: V = .{ .required = 7 };
    try std.testing.expectEqual(@as(u8, 7), value.required);
    try std.testing.expectEqual(@as(?u8, null), value.defaulted);
    try std.testing.expect(!@hasField(V, "client_only"));
    try std.testing.expect(@hasField(Values(cluster, .client), "client_only"));
    const revision = cluster_revision(cluster, .server);
    try std.testing.expectEqual(@as(u16, 0xfffd), revision.id);
    try std.testing.expectEqual(@as(?u16, 1), comptime revision.default_value());
}
