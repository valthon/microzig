const std = @import("std");
const dma = @import("../gdma/s31.zig");

pub const Fraction = struct {
    numerator: u9,
    denominator: u9,
};

pub const Coefficients = struct { x: u9 = 0, y: u9 = 1, z: u9 = 0, yn1: u1 = 0 };

pub fn coefficients(fraction: ?Fraction) error{InvalidConfig}!Coefficients {
    const f = fraction orelse return .{};
    const a = f.denominator;
    const b = f.numerator;
    if (b == 0 or b >= a or std.math.gcd(a, b) != 1) return error.InvalidConfig;
    const complement = b > a - b;
    const z = if (complement) a - b else b;
    return .{ .x = a / z - 1, .y = a % z, .z = z, .yn1 = @intFromBool(complement) };
}

pub fn frame_count(bits: u6, tx: ?usize, rx: ?usize) error{ InvalidLength, InvalidConfig }!usize {
    const bytes = tx orelse rx orelse return error.InvalidConfig;
    const frame_bytes = @as(usize, bits) / 4;
    if (bytes == 0 or bytes > dma.max_descriptor_bytes or bytes % frame_bytes != 0 or
        (rx != null and rx.? != bytes)) return error.InvalidLength;
    return bytes / frame_bytes;
}

pub fn minimum_timeout(bits: u6, frames: usize, tx: bool, n: u8, bck: u7, fraction: ?Fraction, hz: u32) error{InvalidDeadline}!u32 {
    const f = fraction orelse Fraction{ .numerator = 0, .denominator = 1 };
    const clocks = std.math.mul(u64, 2 * @as(u64, bits), frames) catch return error.InvalidDeadline;
    const total = std.math.add(u64, clocks, if (tx) 1 else 2) catch return error.InvalidDeadline;
    const scale = @as(u64, bck) * (@as(u64, n) * f.denominator + f.numerator) * 1_000_000;
    const numerator = std.math.mul(u64, total, scale) catch return error.InvalidDeadline;
    const denominator = @as(u64, f.denominator) * hz;
    const wire_us = std.math.divCeil(u64, numerator, denominator) catch return error.InvalidDeadline;
    if (wire_us > std.math.maxInt(u32) - 200) return error.InvalidDeadline;
    return @as(u32, @intCast(wire_us)) + 200;
}

pub fn validate_regions(regions: []const dma.Region) dma.Error!void {
    for (regions) |region| try dma.validate_region(region, @alignOf(dma.AhbDescriptor));
    try dma.validate_disjoint(regions);
}

pub fn tx_wire_complete(bits: u6, frames: usize, samples: u31, clocks: u31) bool {
    return samples == 2 * frames and clocks == 2 * @as(usize, bits) * frames + 1;
}

pub fn rx_length(control: u32, expected: usize) error{DmaFault}!bool {
    if (control & dma.owner_bit != 0) return false;
    if ((control >> 12) & 0xfff != expected) return error.DmaFault;
    return true;
}

test "Philips frame boundaries and duplex symmetry" {
    const t = std.testing;
    try t.expectEqual(@as(usize, 1), try frame_count(16, null, 4));
    try t.expectEqual(@as(usize, 1023), try frame_count(16, 4092, 4092));
    try t.expectEqual(@as(usize, 511), try frame_count(32, 4088, null));
    try t.expectError(error.InvalidLength, frame_count(32, 4092, null));
    try t.expectError(error.InvalidLength, frame_count(16, 4, 8));
    try t.expectError(error.InvalidLength, frame_count(16, null, 0));
    try t.expectError(error.InvalidConfig, frame_count(16, null, null));
}

test "fractional coefficients and bounded deadline arithmetic" {
    const t = std.testing;
    try t.expectEqual(Coefficients{}, try coefficients(null));
    try t.expectEqual(Coefficients{ .x = 510, .y = 0, .z = 1 }, try coefficients(.{ .numerator = 1, .denominator = 511 }));
    try t.expectEqual(Coefficients{ .x = 1, .y = 1, .z = 2, .yn1 = 1 }, try coefficients(.{ .numerator = 3, .denominator = 5 }));
    try t.expectError(error.InvalidConfig, coefficients(.{ .numerator = 2, .denominator = 4 }));
    try t.expectError(error.InvalidConfig, coefficients(.{ .numerator = 1, .denominator = 0 }));
    try t.expectError(error.InvalidConfig, coefficients(.{ .numerator = 0, .denominator = 7 }));
    try t.expectEqual(@as(u32, 233), try minimum_timeout(16, 1, true, 5, 8, null, 40_000_000));
    try t.expectEqual(@as(u32, 234), try minimum_timeout(16, 1, false, 5, 8, null, 40_000_000));
    try t.expectEqual(@as(u32, 13396476), try minimum_timeout(32, 511, false, 255, 64, .{ .numerator = 510, .denominator = 511 }, 40_000_000));
    try t.expectError(error.InvalidDeadline, minimum_timeout(32, std.math.maxInt(usize), true, 255, 64, null, 40_000_000));
    try t.expectError(error.InvalidDeadline, minimum_timeout(32, 511, false, 255, 64, null, 1));
}

test "independent wire and descriptor evidence" {
    const t = std.testing;
    try t.expect(tx_wire_complete(32, 511, 1022, 32705));
    try t.expect(!tx_wire_complete(32, 511, 1021, 32705));
    try t.expect(!tx_wire_complete(32, 511, 1022, 32704));
    try t.expect(!try rx_length(dma.owner_bit, 8));
    try t.expect(try rx_length(8 << 12, 8));
    try t.expectError(error.DmaFault, rx_length(4 << 12, 8));
}

test "all DMA regions must be aligned SRAM and mutually disjoint" {
    const t = std.testing;
    var regions = [_]dma.Region{
        .{ .address = 0x2f000000, .bytes = 4092 },
        .{ .address = 0x2f001000, .bytes = 12 },
        .{ .address = 0x2f002000, .bytes = 4092 },
        .{ .address = 0x2f07fff4, .bytes = 12 },
    };
    try validate_regions(&regions);
    regions[3].address += 4;
    try t.expectError(error.InvalidMemory, validate_regions(&regions));
    regions[3].address = 0x2f001000;
    try t.expectError(error.OverlappingMemory, validate_regions(&regions));
    regions[3].address = 0x2f001001;
    try t.expectError(error.InvalidMemory, validate_regions(&regions));
    regions[3].address = 0x40000000;
    try t.expectError(error.InvalidMemory, validate_regions(&regions));
}
