//! The ESP backend's descriptor registration (esp_backend/descriptors.zig)
//! over a recording fake of the core's descriptor calls: a failure at each
//! call frees exactly the descriptors still the backend's, and nothing a
//! parent descriptor or the stack owns (`af.h`, `zcl_desc.h`).
const std = @import("std");
const testing = std.testing;
const c = @import("c");
const zcl = @import("zcl.zig");
const clusters = zcl.clusters;
const dev = @import("device.zig");
const descriptors = @import("esp_backend/descriptors.zig");

const custom_id: u16 = 0xfc00;
const level = zcl.attribute(u8, .{ .cluster = custom_id, .id = 0x0000, .name = "level", .data_type = .uint8, .access = .rw, .mandatory = true, .default = 3 });
const label = zcl.attribute(zcl.String(8), .{ .cluster = custom_id, .id = 0x0001, .name = "label", .data_type = .string, .access = .rw });
const vendor = zcl.attribute(u8, .{ .cluster = custom_id, .id = 0x0030, .manufacturer = 0x1234, .name = "vendor", .data_type = .uint8, .access = .rw });
const custom: zcl.Cluster = .{ .id = custom_id, .revision = 1, .name = "custom", .attributes = &.{ level, label, vendor } };

/// Every path of `add_value`: attributes the core created (each standard
/// cluster's revision, Basic's ZCL version), a string the core created
/// (replaced), attributes added to standard and custom clusters, standard and
/// manufacturer-specific, on two endpoints.
const device: dev.Device = .{ .role = .router, .endpoints = &.{
    .{ .id = 1, .device_id = 0x0100, .servers = &.{
        clusters.basic.instance(.{ .power_source = .mains_single_phase, .model_identifier = .init("light") }),
        dev.instance(custom, .server, .{ .label = .init("ab"), .vendor = 7 }),
    } },
    .{ .id = 2, .device_id = 0x0100, .servers = &.{clusters.on_off.instance(.{})}, .clients = &.{dev.instance(custom, .client, .{})} },
} };

const Kind = enum { device, endpoint, cluster, attribute };

const Object = struct {
    kind: Kind,
    /// The descriptor this one was added to; null while it is the caller's.
    parent: ?usize = null,
    freed: bool = false,
    registered: bool = false,
    id: u16 = 0,
    manufacturer: u16 = 0,
    data_type: u8 = 0,
    access: u8 = 0,
};

/// The core's descriptor calls, as `af.h` and `zcl_desc.h` give their
/// ownership: an add moves a descriptor to its parent, a free frees the
/// descriptor and every one added to it, and freeing one that a parent or
/// the stack owns is a fault. `fail_at` fails the nth fallible call.
const Fake = struct {
    var objects: [128]Object = undefined;
    var count: usize = 0;
    var calls: usize = 0;
    var fail_at: ?usize = null;
    /// Ownership faults: a double free, a free of an owned descriptor, an add of an owned one.
    var faults: usize = 0;
    var wrong_type = false;
    /// The core creates a standard attribute with the vendor record's id.
    var collide = false;

    fn reset(fail: ?usize) void {
        count = 0;
        calls = 0;
        fail_at = fail;
        faults = 0;
        wrong_type = false;
        collide = false;
    }

    fn fails() bool {
        defer calls += 1;
        return fail_at == calls;
    }

    fn handle(index: usize) ?*anyopaque {
        return @ptrFromInt((index + 1) * 16);
    }

    fn index_of(desc: ?*anyopaque) usize {
        return @intFromPtr(desc.?) / 16 - 1;
    }

    fn new(object: Object) ?*anyopaque {
        objects[count] = object;
        count += 1;
        return handle(count - 1);
    }

    fn free(desc: ?*anyopaque, kind: Kind) void {
        const index = index_of(desc);
        const object = &objects[index];
        if (object.kind != kind or object.freed or object.parent != null or object.registered) {
            faults += 1;
            return;
        }
        free_tree(index);
    }

    fn free_tree(index: usize) void {
        objects[index].freed = true;
        for (objects[0..count], 0..) |*child, i| {
            if (child.parent == index and !child.freed) free_tree(i);
        }
    }

    fn add(parent: ?*anyopaque, child: ?*anyopaque) c.ezb_err_t {
        if (fails()) return c.EZB_ERR_FAIL;
        const object = &objects[index_of(child)];
        if (object.freed or object.parent != null) faults += 1;
        object.parent = index_of(parent);
        return c.EZB_ERR_NONE;
    }

    fn status() c.ezb_err_t {
        return if (fails()) c.EZB_ERR_FAIL else c.EZB_ERR_NONE;
    }

    pub fn create_device_desc() c.ezb_af_device_desc_t {
        if (fails()) return null;
        return new(.{ .kind = .device });
    }

    pub fn free_device_desc(desc: c.ezb_af_device_desc_t) void {
        free(desc, .device);
    }

    pub fn device_add_endpoint_desc(desc: c.ezb_af_device_desc_t, endpoint: c.ezb_af_ep_desc_t) c.ezb_err_t {
        return add(desc, endpoint);
    }

    pub fn device_desc_register(desc: c.ezb_af_device_desc_t) c.ezb_err_t {
        if (fails()) return c.EZB_ERR_FAIL;
        objects[index_of(desc)].registered = true;
        return c.EZB_ERR_NONE;
    }

    pub fn create_endpoint_desc(_: u8, _: u16, _: u16, _: u8) c.ezb_af_ep_desc_t {
        if (fails()) return null;
        return new(.{ .kind = .endpoint });
    }

    pub fn free_endpoint_desc(desc: c.ezb_af_ep_desc_t) void {
        free(desc, .endpoint);
    }

    pub fn endpoint_add_cluster_desc(endpoint: c.ezb_af_ep_desc_t, cluster: c.ezb_zcl_cluster_desc_t) c.ezb_err_t {
        return add(endpoint, cluster);
    }

    /// A standard cluster comes with its revision, and Basic with its ZCL
    /// version and model identifier, as the core's constructors add them.
    pub fn create_cluster_desc(comptime id: u16, comptime _: zcl.Side) c.ezb_zcl_cluster_desc_t {
        if (fails()) return null;
        const cluster = new(.{ .kind = .cluster });
        const parent = index_of(cluster);
        if (id < 0x8000) _ = new(.{ .kind = .attribute, .parent = parent, .id = 0xfffd, .data_type = @backingInt(zcl.DataType.uint16), .access = 1 });
        if (id == 0x0000) {
            _ = new(.{ .kind = .attribute, .parent = parent, .id = 0x0000, .data_type = @backingInt(zcl.DataType.uint8), .access = 1 });
            _ = new(.{ .kind = .attribute, .parent = parent, .id = 0x0005, .data_type = @backingInt(zcl.DataType.string), .access = 1 });
        }
        if (id == custom_id and collide) _ = new(.{ .kind = .attribute, .parent = parent, .id = vendor.id, .data_type = @backingInt(zcl.DataType.uint8), .access = 1 });
        return cluster;
    }

    pub fn free_cluster_desc(desc: c.ezb_zcl_cluster_desc_t) void {
        free(desc, .cluster);
    }

    pub fn cluster_get_attr_desc(cluster: c.ezb_zcl_cluster_desc_t, id: u16, manufacturer: u16) c.ezb_zcl_attr_desc_t {
        const parent = index_of(cluster);
        for (objects[0..count], 0..) |object, i| {
            if (object.kind == .attribute and !object.freed and object.parent == parent and object.id == id and object.manufacturer == manufacturer) return handle(i);
        }
        return null;
    }

    pub fn cluster_remove_attr_desc(cluster: c.ezb_zcl_cluster_desc_t, id: u16, manufacturer: u16) c.ezb_zcl_attr_desc_t {
        const attr = cluster_get_attr_desc(cluster, id, manufacturer) orelse return null;
        objects[index_of(attr)].parent = null;
        return attr;
    }

    pub fn create_attr_desc(id: u16, data_type: u8, access: u8, manufacturer: u16, _: ?*const anyopaque) c.ezb_zcl_attr_desc_t {
        if (fails()) return null;
        return new(.{ .kind = .attribute, .id = id, .manufacturer = manufacturer, .data_type = data_type, .access = access });
    }

    pub fn free_attr_desc(desc: c.ezb_zcl_attr_desc_t) void {
        free(desc, .attribute);
    }

    pub fn cluster_add_attr_desc(cluster: c.ezb_zcl_cluster_desc_t, attr: c.ezb_zcl_attr_desc_t) c.ezb_err_t {
        return add(cluster, attr);
    }

    pub fn attr_desc_get_type(attr: c.ezb_zcl_attr_desc_t) u8 {
        const kind = objects[index_of(attr)].data_type;
        return if (wrong_type) kind +% 1 else kind;
    }

    pub fn attr_desc_get_access(attr: c.ezb_zcl_attr_desc_t) u8 {
        return objects[index_of(attr)].access;
    }

    pub fn attr_desc_set_access(attr: c.ezb_zcl_attr_desc_t, access: u8) c.ezb_err_t {
        if (fails()) return c.EZB_ERR_FAIL;
        objects[index_of(attr)].access = access;
        return c.EZB_ERR_NONE;
    }

    pub fn attr_desc_set_value(_: c.ezb_zcl_attr_desc_t, _: ?*const anyopaque) c.ezb_err_t {
        return status();
    }

    pub fn read_attr_value(_: ?*anyopaque, _: [*c]const u8, _: u8) bool {
        return !fails();
    }

    pub fn log_failure(comptime _: []const u8, _: anytype) void {}

    /// Descriptors created and neither freed nor owned by a registered device.
    fn leaked() usize {
        var total: usize = 0;
        for (objects[0..count], 0..) |_, i| {
            if (!reachable(i)) total += 1;
        }
        return total;
    }

    fn reachable(index: usize) bool {
        const object = objects[index];
        if (object.freed) return true;
        if (object.registered) return true;
        return if (object.parent) |parent| reachable(parent) else false;
    }

    fn registered() bool {
        for (objects[0..count]) |object| {
            if (object.registered) return true;
        }
        return false;
    }
};

const Registration = descriptors.Registration(Fake, device);

test "registration: a successful run adds every descriptor to its parent and registers the device" {
    Fake.reset(null);
    try Registration.register();
    try testing.expect(Fake.registered());
    try testing.expectEqual(@as(usize, 0), Fake.faults);
    try testing.expectEqual(@as(usize, 0), Fake.leaked());
}

test "registration: a failure at each core call frees exactly the descriptors still the backend's" {
    Fake.reset(null);
    try Registration.register();
    const total = Fake.calls;
    try testing.expect(total > 20);
    var leaking: usize = 0;
    for (0..total) |at| {
        Fake.reset(at);
        try testing.expectError(error.Failure, Registration.register());
        try testing.expect(!Fake.registered());
        if (Fake.faults != 0 or Fake.leaked() != 0) {
            std.debug.print("failure at call {d}: {d} ownership faults, {d} descriptors leaked\n", .{ at, Fake.faults, Fake.leaked() });
            leaking += 1;
        }
    }
    try testing.expectEqual(@as(usize, 0), leaking);
}

test "registration: an attribute the core created with another type frees the descriptors" {
    Fake.reset(null);
    Fake.wrong_type = true;
    try testing.expectError(error.Failure, Registration.register());
    try testing.expectEqual(@as(usize, 0), Fake.faults);
    try testing.expectEqual(@as(usize, 0), Fake.leaked());
}

test "registration: a standard attribute the core created with a vendor record's id frees the descriptors" {
    Fake.reset(null);
    Fake.collide = true;
    try testing.expectError(error.Failure, Registration.register());
    try testing.expectEqual(@as(usize, 0), Fake.faults);
    try testing.expectEqual(@as(usize, 0), Fake.leaked());
}
