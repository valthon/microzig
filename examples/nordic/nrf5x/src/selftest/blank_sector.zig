//! Program and erase check for a flash that may hold somebody's data. Only a
//! sector that already reads entirely FFh is ever written.
const std = @import("std");

pub const sector_size = 4096;
const chunk_size = 256;

pub const pattern = [_]u8{ 0x12, 0x34, 0xa5, 0x5a, 0x00, 0xff, 0xfe, 0x81 };

/// Return the offset of the last blank sector, or null if every sector holds
/// data. File systems tend to fill a flash from the start.
pub fn find(flash: anytype, capacity: u32) !?u32 {
    var offset = capacity;
    while (offset >= sector_size) {
        offset -= sector_size;
        if (try is_blank(flash, offset)) return offset;
    }
    return null;
}

fn is_blank(flash: anytype, sector: u32) !bool {
    var chunk: [chunk_size]u8 = undefined;
    var offset: u32 = 0;
    while (offset < sector_size) : (offset += chunk_size) {
        try flash.read(sector + offset, &chunk);
        if (!std.mem.allEqual(u8, &chunk, 0xff)) return false;
    }
    return true;
}

pub fn Result(comptime Flash: type) type {
    return struct {
        /// The bytes read back after programming `pattern`.
        program: @TypeOf(program_pattern(@as(Flash, undefined), 0)),
        /// Success means that the whole sector reads FFh again.
        erase: @TypeOf(erase_sector(@as(Flash, undefined), 0)),
    };
}

/// Program `pattern` into the blank sector at `offset`, read it back, and
/// erase the sector even if programming failed.
pub fn exercise(flash: anytype, offset: u32) Result(@TypeOf(flash)) {
    return .{
        .program = program_pattern(flash, offset),
        .erase = erase_sector(flash, offset),
    };
}

fn erase_sector(flash: anytype, offset: u32) !void {
    try flash.erase(offset);
    if (!try is_blank(flash, offset)) return error.EraseMismatch;
}

fn program_pattern(flash: anytype, offset: u32) ![pattern.len]u8 {
    try flash.write(offset, &pattern);
    var readback: [pattern.len]u8 = undefined;
    try flash.read(offset, &readback);
    return readback;
}

const FakeFlash = struct {
    const sectors = 4;
    bytes: [sectors * sector_size]u8 = @splat(0xff),
    writes: usize = 0,
    erases: usize = 0,
    read_error: bool = false,
    write_error: bool = false,
    erase_does_nothing: bool = false,

    fn read(self: *FakeFlash, offset: u32, dest: []u8) !void {
        if (self.read_error) return error.Timeout;
        @memcpy(dest, self.bytes[offset..][0..dest.len]);
    }

    fn write(self: *FakeFlash, offset: u32, data: []const u8) !void {
        self.writes += 1;
        for (self.bytes[offset..][0..data.len], data) |*cell, byte| cell.* &= byte;
        if (self.write_error) return error.Timeout;
    }

    fn erase(self: *FakeFlash, offset: u32) !void {
        self.erases += 1;
        if (!self.erase_does_nothing) @memset(self.bytes[offset..][0..sector_size], 0xff);
    }
};

test "one programmed bit anywhere keeps a sector from being chosen" {
    var flash: FakeFlash = .{};
    flash.bytes[flash.bytes.len - 1] = 0xfe;
    flash.bytes[2 * sector_size] = 0x7f;
    flash.bytes[0] = 0;
    try std.testing.expectEqual(@as(?u32, sector_size), try find(&flash, flash.bytes.len));
}

test "a flash without a blank sector yields none" {
    var flash: FakeFlash = .{};
    for (0..FakeFlash.sectors) |i| flash.bytes[i * sector_size + 1000] = 0;
    try std.testing.expectEqual(@as(?u32, null), try find(&flash, flash.bytes.len));
}

test "a failed read is not a blank sector" {
    var flash: FakeFlash = .{ .read_error = true };
    try std.testing.expectError(error.Timeout, find(&flash, flash.bytes.len));
}

test "the exercise leaves every other sector alone and erases once afterwards" {
    var flash: FakeFlash = .{};
    @memset(flash.bytes[0..sector_size], 0x5a);
    @memset(flash.bytes[2 * sector_size ..], 0xa5);
    const before = flash.bytes;
    const result = exercise(&flash, sector_size);
    try std.testing.expectEqual(pattern, try result.program);
    try result.erase;
    try std.testing.expectEqual(1, flash.writes);
    try std.testing.expectEqual(1, flash.erases);
    try std.testing.expectEqualSlices(u8, &before, &flash.bytes);
}

test "the erase runs and is reported after a failed program" {
    var flash: FakeFlash = .{ .write_error = true };
    const result = exercise(&flash, 0);
    try std.testing.expectError(error.Timeout, result.program);
    try result.erase;
    try std.testing.expect(std.mem.allEqual(u8, &flash.bytes, 0xff));
}

test "a sector that keeps its data after the erase is a failure" {
    var flash: FakeFlash = .{ .erase_does_nothing = true };
    const result = exercise(&flash, 0);
    try std.testing.expectEqual(pattern, try result.program);
    try std.testing.expectError(error.EraseMismatch, result.erase);
}
