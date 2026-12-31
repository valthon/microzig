const std = @import("std");
const raw_flash = @import("flash.zig");

pub fn Adapter(comptime DataRegion: type) type {
    return struct {
        const Self = @This();
        pub const Error = raw_flash.IO_Error || error{TransferTooLarge};
        pub const write_size = @sizeOf(u32);
        pub const read_size = write_size;
        pub const erase_size = raw_flash.sector_size;

        region: DataRegion,

        pub fn init(region: DataRegion) Self {
            return .{ .region = region };
        }

        pub fn read(flash: Self, offset: u32, dest: []u8) Error!void {
            try flash.check_transfer(offset, dest.len);
            try flash.region.read(offset, dest);
        }

        pub fn write(flash: Self, offset: u32, data: []const u8) Error!void {
            try flash.check_transfer(offset, data.len);
            try flash.region.write(offset, data);
        }

        pub fn erase(flash: Self, offset: u32) Error!void {
            try flash.check_range(offset, erase_size, erase_size);
            try flash.region.erase_sector(offset);
        }

        fn check_transfer(flash: Self, offset: u32, len: usize) Error!void {
            if (len > 256) return error.TransferTooLarge;
            try flash.check_range(offset, len, write_size);
        }

        fn check_range(flash: Self, offset: u32, len: usize, alignment: usize) Error!void {
            if (offset > flash.region.size or len > flash.region.size - offset) return error.OutOfBounds;
            if (offset % alignment != 0 or len % alignment != 0) return error.Unaligned;
        }
    };
}

test "DataRegion adapter validates transfers and propagates device errors" {
    _ = raw_flash;
    const Region = struct {
        size: u32 = 0x2000,

        fn read(_: @This(), _: u32, _: []u8) error{Timeout}!void {
            return error.Timeout;
        }

        fn write(_: @This(), _: u32, _: []const u8) error{RomFailure}!void {
            return error.RomFailure;
        }

        fn erase_sector(_: @This(), offset: u32) error{RunningImage}!void {
            std.debug.assert(offset == 0x1000);
            return error.RunningImage;
        }
    };
    const flash = Adapter(Region).init(.{});
    var word: [4]u8 = @splat(0xff);
    try std.testing.expectError(error.Unaligned, flash.read(1, &word));
    try std.testing.expectError(error.Unaligned, flash.write(0, word[0..3]));
    const too_large: [260]u8 = @splat(0xff);
    try std.testing.expectError(error.TransferTooLarge, flash.write(0, &too_large));
    try std.testing.expectError(error.OutOfBounds, flash.read(flash.region.size, &word));
    try std.testing.expectError(error.OutOfBounds, flash.read(0xfffffffc, &word));
    try std.testing.expectError(error.Unaligned, flash.erase(4));
    try std.testing.expectError(error.OutOfBounds, flash.erase(flash.region.size));
    try std.testing.expectError(error.OutOfBounds, flash.erase(0xfffff000));
    try std.testing.expectError(error.Timeout, flash.read(0, &word));
    try std.testing.expectError(error.RomFailure, flash.write(0, &word));
    try std.testing.expectError(error.RunningImage, flash.erase(0x1000));
}

test "DataRegion adapter programs over words that do not read erased" {
    const Region = struct {
        size: u32 = 0x1000,
        bytes: *[4]u8,

        fn read(_: @This(), _: u32, _: []u8) error{Timeout}!void {
            return error.Timeout;
        }

        // The device driver reads the target, combines and programs the bytes.
        fn write(region: @This(), _: u32, data: []const u8) error{Timeout}!void {
            for (region.bytes, data) |*old, new| old.* &= new;
        }

        fn erase_sector(_: @This(), _: u32) error{Timeout}!void {
            return error.Timeout;
        }
    };
    var bytes: [4]u8 = .{ 0xf0, 0xff, 0, 0x3c };
    try Adapter(Region).init(.{ .bytes = &bytes }).write(0, &.{ 0x33, 0x33, 0x33, 0x33 });
    try std.testing.expectEqualSlices(u8, &.{ 0x30, 0x33, 0, 0x30 }, &bytes);
}
