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

fn dataset_sector_count(comptime sleepy: bool) u32 {
    return if (sleepy) 3 else 5;
}

/// The ZCL dataset records a device's clusters can need, counted from its
/// declaration.
pub const Records = struct {
    attributes: u16 = 0,
    reporting: u16 = 0,
    /// The longest declared attribute value in ZCL wire form.
    value_bytes: usize = 0,
};

/// The core's datasets for this role, plus the ZCL ones a device with
/// clusters writes: reporting configuration (10) and attribute values (14),
/// at least eight of each, and more where the device declares more. An
/// attribute record is 8 bytes plus the value (zigbee-esp.md table 6).
fn dataset_limits(comptime sleepy: bool, comptime records: Records) zigbee.datasets.Limits {
    var limits = if (sleepy) zigbee.datasets.end_device_limits else zigbee.datasets.coordinator_limits;
    const attribute_bytes = 64;
    if (8 + records.value_bytes > attribute_bytes) @compileError("an attribute record exceeds the dataset limit");
    limits[10] = .{ .count = @max(8, records.reporting), .bytes = 27 };
    limits[14] = .{ .count = @max(8, records.attributes), .bytes = attribute_bytes };
    return limits;
}

pub fn node_type(comptime sleepy: bool, comptime records: Records) type {
    const Store = zigbee.datasets.Store(Flash, dataset_sector_count(sleepy), dataset_limits(sleepy, records));
    return zigbee.Node(.{ .Datasets = Store });
}

const dataset_partition_subtype: hal.partition_table.DataSubtype = @fromBackingInt(0x40);

pub fn setup(comptime sleepy: bool, comptime records: Records) !node_type(sleepy, records).Options {
    const flash = try hal.flash.Flash.init(.{});
    const partition = try hal.partition_table.find_data(flash, dataset_partition_subtype, "zigbee") orelse
        return error.MissingDatasetPartition;
    const size = dataset_sector_count(sleepy) * Flash.erase_size;
    if (partition.flags != 0 or partition.size < size) return error.InvalidDatasetPartition;
    const region = try flash.data_region(partition.offset, size);

    // Test images always start fresh; outage restarts retain these Options.
    var offset: u32 = 0;
    while (offset < size) : (offset += Flash.erase_size) try region.erase_sector(offset);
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

// The H2 has the SYSTIMER and flash HALs without the hal.drivers facade.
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
