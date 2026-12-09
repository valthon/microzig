//! Claims a region of flash for an example, so that it never erases another application's data
//! unasked. The region's first sector holds a tag, and the rest is the example's.
const std = @import("std");

const tag = "MicroZig Thread settings";

/// True if the region is the example's: it was already, or it was erased and now has the tag.
/// False if it holds anything else, which is left alone.
pub fn claim(flash: anytype, size: u32) !bool {
    var buffer: [256]u8 = undefined;
    var found: [tag.len]u8 = undefined;
    try flash.read(0, &found);
    if (std.mem.eql(u8, &found, tag)) return true;

    var offset: u32 = 0;
    while (offset < size) : (offset += buffer.len) {
        try flash.read(offset, &buffer);
        if (!std.mem.allEqual(u8, &buffer, 0xff)) return false;
    }
    try flash.write(0, tag);
    return true;
}

/// Erase whatever the region holds. The tag goes first, so that after a power cut partway the region
/// counts as unclaimed.
pub fn erase(flash: anytype, size: u32) !void {
    var offset: u32 = 0;
    while (offset < size) : (offset += @TypeOf(flash).erase_size) try flash.erase(offset);
}

const TestFlash = struct {
    pub const erase_size = 4096;
    const size = 3 * erase_size;

    memory: *[size]u8,

    fn read(flash: TestFlash, offset: u32, dest: []u8) error{}!void {
        std.debug.assert(offset % 4 == 0 and dest.len % 4 == 0 and dest.len <= 256);
        @memcpy(dest, flash.memory[offset..][0..dest.len]);
    }

    fn write(flash: TestFlash, offset: u32, data: []const u8) error{}!void {
        std.debug.assert(offset % 4 == 0 and data.len % 4 == 0);
        for (flash.memory[offset..][0..data.len], data) |*byte, new| byte.* &= new;
    }

    fn erase(flash: TestFlash, offset: u32) error{}!void {
        std.debug.assert(offset % erase_size == 0);
        @memset(flash.memory[offset..][0..erase_size], 0xff);
    }
};

test "an erased region is claimed, and stays claimed once it has data" {
    var memory: [TestFlash.size]u8 = @splat(0xff);
    const flash: TestFlash = .{ .memory = &memory };
    try std.testing.expect(try claim(flash, TestFlash.size));
    try std.testing.expect(std.mem.allEqual(u8, memory[TestFlash.erase_size..], 0xff));

    @memset(memory[TestFlash.erase_size..], 0x5a);
    const before = memory;
    try std.testing.expect(try claim(flash, TestFlash.size));
    try std.testing.expectEqualSlices(u8, &before, &memory);
}

test "other data anywhere in the region is left alone until it is erased" {
    for ([_]usize{ 0, tag.len, TestFlash.erase_size - 1, TestFlash.erase_size, TestFlash.size - 1 }) |at| {
        var memory: [TestFlash.size]u8 = @splat(0xff);
        memory[at] = 0xfe;
        const before = memory;
        const flash: TestFlash = .{ .memory = &memory };
        try std.testing.expect(!try claim(flash, TestFlash.size));
        try std.testing.expectEqualSlices(u8, &before, &memory);

        try erase(flash, TestFlash.size);
        try std.testing.expect(try claim(flash, TestFlash.size));
    }
}

test "a power cut while erasing or claiming leaves the region unclaimed" {
    var memory: [TestFlash.size]u8 = @splat(0x5a);
    const flash: TestFlash = .{ .memory = &memory };
    @memcpy(memory[0..tag.len], tag);
    try flash.erase(0);
    try std.testing.expect(!try claim(flash, TestFlash.size));

    try erase(flash, TestFlash.size);
    try flash.write(0, tag[0..8]);
    try std.testing.expect(!try claim(flash, TestFlash.size));
}
