const std = @import("std");

pub const Mismatch = struct { offset: u32, word: u32 };

pub fn first_mismatch(region: anytype, comptime page_size: usize, size: u32, erased_word: u32) !?Mismatch {
    var page: [page_size]u8 = undefined;
    var first: ?Mismatch = null;
    var offset: u32 = 0;
    while (offset < size) : (offset += page_size) {
        try region.read(offset, &page);
        for (0..page_size / 4) |index| {
            const word = std.mem.readInt(u32, page[index * 4 ..][0..4], .little);
            if (word != erased_word and first == null)
                first = .{ .offset = offset + @as(u32, @intCast(index * 4)), .word = word };
        }
    }
    return first;
}

test "successful block erase still fails the bench if the final word is programmed" {
    var region: FakeRegion = .{};
    try region.erase_block();
    try std.testing.expectEqual(@as(?Mismatch, .{ .offset = 28, .word = 0 }), try first_mismatch(&region, 8, 32, 0xE339E339));
    try std.testing.expectEqual(@as(u32, 32), region.bytes_read);
}

const FakeRegion = struct {
    bytes_read: u32 = 0,

    fn erase_block(_: *FakeRegion) !void {}

    fn read(self: *FakeRegion, offset: u32, out: []u8) !void {
        for (0..out.len / 4) |index| {
            const word: u32 = if (offset + index * 4 == 28) 0 else 0xE339E339;
            std.mem.writeInt(u32, out[index * 4 ..][0..4], word, .little);
        }
        self.bytes_read += @intCast(out.len);
    }
};
