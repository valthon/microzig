const std = @import("std");
const microzig = @import("microzig");
const zigbee = @import("zigbee");
const logged_radio = @import("zigbee_fault_log.zig").logged_radio;

const hal = microzig.hal;
const portable = hal.radio.ieee802154_portable;
const ClockDevice = microzig.drivers.base.ClockDevice;
const is_h2 = hal.compatibility.chip == .esp32_h2;

var heap: microzig.Allocator = undefined;
var radio_device: portable.Radio = .{};

pub const std_options = microzig.std_options(.{ .log_level = .info, .logFn = hal.usb_serial_jtag.logger.log });
pub const panic = microzig.panic;

pub const esp_ieee802154_portable: hal.radio.Portable802154 = .{ .wake = .cpu_interrupt_1 };
/// Opt in to the driver's first-fault record, which `zigbee_fault_log.zig`
/// logs beside each Zigbee radio fault.
pub const esp_ieee802154_fault_record = {};
pub const microzig_options: microzig.Options = .{
    .cpu = .{ .interrupt_stack = .{ .enable = true, .size = 8192 } },
    .interrupts = .{
        .interrupt29 = portable.interrupt_handler,
        .interrupt30 = if (is_h2) null else hal.radio.interrupt_handler,
        .interrupt31 = if (is_h2) null else hal.rtos.interrupt_handler,
    },
    .hal = .{
        .usb_serial_jtag_log_hold_size = 0,
        .rtos = .{ .enable = !is_h2 },
        .radio = .{ .radios = .{ .wifi = false, .ieee802154 = true } },
    },
};

/// What an image is on the network. The end device is sleepy.
pub const Kind = enum { coordinator, router, end_device };

fn dataset_sector_count(comptime kind: Kind) u32 {
    return if (kind == .end_device) 3 else 5;
}

/// The core's datasets for this role, plus the ZCL ones a device with
/// clusters writes: reporting configuration (10) and attribute values (14).
fn dataset_limits(comptime kind: Kind) zigbee.datasets.Limits {
    var limits = if (kind == .end_device) zigbee.datasets.end_device_limits else zigbee.datasets.coordinator_limits;
    limits[10] = .{ .count = 8, .bytes = 27 };
    limits[14] = .{ .count = 8, .bytes = 64 };
    return limits;
}

fn node_type(comptime kind: Kind) type {
    const Store = zigbee.datasets.Store(Flash, dataset_sector_count(kind), dataset_limits(kind));
    return zigbee.Node(.{ .Datasets = Store });
}

const clusters = zigbee.zcl.clusters;

fn basic(comptime kind: Kind) zigbee.ClusterInstance {
    return clusters.basic.instance(.{
        .manufacturer_name = .init("MicroZig"),
        .model_identifier = .init("zigbee_" ++ @tagName(kind)),
        .power_source = if (kind == .end_device) .battery else .mains_single_phase,
    });
}

/// The coordinator is an On/Off switch, the router and the end device On/Off lights.
fn device(comptime kind: Kind) zigbee.Device {
    const endpoint: zigbee.Endpoint = switch (kind) {
        .coordinator => .{
            .id = 1,
            .device_id = 0x0000,
            .servers = &.{ basic(kind), clusters.identify.instance(.{}) },
            .clients = &.{clusters.on_off.client()},
        },
        .router, .end_device => .{
            .id = 1,
            .device_id = 0x0100,
            .servers = &.{ basic(kind), clusters.identify.instance(.{}), clusters.on_off.instance(.{}) },
        },
    };
    return .{
        .role = @field(zigbee.Role, @tagName(kind)),
        .sleepy = kind == .end_device,
        .endpoints = &.{endpoint},
    };
}

const Handler = struct {
    pub fn network(_: *Handler, application: anytype, event: zigbee.NetworkEvent) void {
        switch (event) {
            .started => |started| if (!started.factory_new) log_network(application, "restored"),
            .formed => log_network(application, "formed"),
            .joined => log_network(application, "joined"),
            .commissioning_failed => |failed| switch (failed.reason) {
                .status => |result| std.log.warn("Zigbee {s} failed with status {s} ({d}); retrying", .{ @tagName(failed.step), @tagName(result.status), result.code }),
                .refused => std.log.warn("Zigbee {s} request refused; retrying", .{@tagName(failed.step)}),
            },
            .permit_join => |permit| std.log.info("Zigbee permit join seconds={d}", .{permit.seconds}),
            .device_announced => |peer| std.log.info("Zigbee peer announced short=0x{x:0>4} ieee=0x{x:0>16}", .{ peer.short_address, peer.ieee }),
            .child_left => |child| std.log.info("Zigbee child left ieee=0x{x:0>16}", .{child.ieee}),
            .ready, .left, .parent_lost => std.log.info("Zigbee {s}", .{@tagName(event)}),
        }
    }

    pub fn attribute_changed(_: *Handler, _: anytype, change: zigbee.AttributeChange) void {
        if (change.as(1, clusters.on_off.attributes.on_off)) |on| std.log.info("Zigbee light {s}", .{if (on) "on" else "off"});
    }

    fn log_network(application: anytype, event: []const u8) void {
        const info = application.network_info() orelse return;
        std.log.info("Zigbee {s} channel={d} pan=0x{x:0>4} short=0x{x:0>4}", .{ event, info.channel, info.pan_id, info.short_address });
    }
};

pub fn run(comptime kind: Kind) void {
    const Node = node_type(kind);
    comptime {
        if (@FieldType(Node.Options, "radio") != microzig.drivers.base.IEEE802154_Radio or
            @FieldType(Node.Options, "clock") != microzig.drivers.base.ClockDevice)
            @compileError("Zigbee and MicroZig must share the drivers module");
    }
    const App = zigbee.Application(zigbee.esp.Backend, Handler, device(kind));
    const static = struct {
        var node: Node = undefined;
        var application: App = .{};
        var handler: Handler = .{};
    };

    const options = zigbee_board_setup(kind) catch |err|
        std.debug.panic("Zigbee board setup: {s} {f}", .{ @errorName(err), zigbee.FaultKinds{} });
    const node = &static.node;
    node.init(options) catch |err| {
        // CoreInit has already drained the initialized adapter during cleanup.
        const faults: zigbee.FaultKinds = if (err == error.CoreInit) .{ .counts = node.radio_fault_counts() } else .{};
        std.debug.panic("Zigbee init: {s} {f}", .{ @errorName(err), faults });
    };
    // The core's default minimum join quality accepts only parents heard at
    // -49 dBm or better; 20 accepts -67 dBm (docs/design/zigbee-esp.md).
    // Application.Options has no field for it: Node.init's ezb_core_init sets
    // the default, and nothing after it resets the value.
    zigbee.c.ezb_nwk_set_min_join_lqi(20);
    // `.auto` forms (coordinator) or joins (router, end device), restores a saved
    // network, opens the coordinator's join window, and retries each refused or failed step.
    static.application.init(&node.backend, &static.handler, .{
        .stack = .{
            .binding_table_size = 16,
            // How often the end device asks its parent for waiting frames. A
            // light command waits for the next poll, longer if one is lost.
            .end_device_keep_alive_ms = if (kind == .end_device) 4000 else null,
        },
        .commissioning = .{ .auto = .{} },
        .backend = .{ .tables = .{
            .neighbor = if (kind == .end_device) 1 else 64,
            .key_pairs = if (kind == .end_device) 4 else 64,
            .groups = 16,
        } },
    }) catch |err| node.panic("Zigbee application init: {s}", .{@errorName(err)});

    var last_report = options.clock.get_time_since_boot().to_us();
    while (true) {
        // Not re-entered from a handler, so never Busy.
        static.application.process() catch unreachable;
        const now = options.clock.get_time_since_boot().to_us();
        if (now - last_report >= 10 * std.time.us_per_s) {
            last_report = now;
            std.log.info("{f}", .{node.status()});
        }
    }
}

const dataset_partition_subtype: hal.partition_table.DataSubtype = @fromBackingInt(0x40);

fn zigbee_board_setup(comptime kind: Kind) !node_type(kind).Options {
    const flash = try hal.flash.Flash.init(.{});
    const partition = try hal.partition_table.find_data(flash, dataset_partition_subtype, "zigbee") orelse
        return error.MissingDatasetPartition;
    const size = dataset_sector_count(kind) * Flash.erase_size;
    if (partition.flags != 0 or partition.size < size) return error.InvalidDatasetPartition;
    const region = try flash.data_region(partition.offset, size);

    heap = try microzig.Allocator.init_with_heap(16_384);
    const allocator = heap.allocator();
    try radio_device.init(allocator);
    var eui64 = hal.efuse.read_eui64();
    std.mem.reverse(u8, &eui64);
    return .{
        .allocator = allocator,
        .radio = logged_radio(portable.Radio, &radio_device),
        .clock = .{ .ptr = undefined, .vtable = &clock_vtable },
        .flash = .{ .region = region },
        .entropy = entropy_fill,
        .eui64 = eui64,
        .aes = aes_encrypt,
        .fatal = fatal,
    };
}

fn entropy_fill(output: []u8) error{EntropyUnavailable}!void {
    try radio_device.entropy_fill(output);
}

fn aes_encrypt(key: *const [16]u8, input: *const [16]u8, output: *[16]u8) error{HardwareFailure}!void {
    var iv: [16]u8 = @splat(0);
    hal.aes.crypt(key, .ecb, .encrypt, &iv, input, output) catch return error.HardwareFailure;
}

fn fatal(reason: zigbee.FatalReason, faults: zigbee.FaultKinds) noreturn {
    std.debug.panic("Zigbee fatal: {s} {f}", .{ @tagName(reason), faults });
}

// The same clock as hal.drivers.clock_device().
const clock_vtable: ClockDevice.VTable = .{ .get_time_since_boot = clock_now };

fn clock_now(_: *anyopaque) microzig.drivers.time.Absolute {
    return hal.time.get_time_since_boot();
}

const Flash = struct {
    region: hal.flash.DataRegion,

    pub const read_size = 4;
    pub const write_size = 4;
    pub const erase_size = hal.flash.sector_size;
    pub const Error = hal.flash.IO_Error;

    pub fn read(self: Flash, offset: u32, bytes: []u8) Error!void {
        try self.region.read(offset, bytes);
    }

    pub fn write(self: Flash, offset: u32, bytes: []const u8) Error!void {
        try self.region.write(offset, bytes);
    }

    pub fn erase(self: Flash, offset: u32) Error!void {
        try self.region.erase_sector(offset);
    }
};
