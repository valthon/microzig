const std = @import("std");
const pt = if (@import("builtin").is_test) @import("partition_table") else @import("microzig").hal.partition_table;

pub const Error = pt.Error || error{ScratchUnreserved};
const bench_table = @embedFile("flash_test_partition_table");
const sector_size = 0x1000;

pub fn select(raw: *const [pt.table_size]u8, flash_size: u32, configured_offset: ?u32) Error!struct {
    table: pt.Table,
    scratch: u32,
} {
    // The default image only trusts the exact table installed for the bench.
    if (configured_offset == null and !std.mem.eql(u8, raw, bench_table))
        return error.ScratchUnreserved;
    const table = try pt.Table.decode(raw, flash_size);
    const table_end = @as(u64, configured_offset orelse pt.default_offset) + sector_size;
    for (table.entries[0..table.count]) |entry| {
        if (entry.offset < table_end) return error.ScratchUnreserved;
    }
    const slot = table.find_data(@fromBackingInt(0x40), "mz_flash_test") orelse return error.ScratchUnreserved;
    if (slot.size != sector_size or slot.flags != 0) return error.ScratchUnreserved;
    return .{ .table = table, .scratch = slot.offset };
}

test "a filesystem at either former scratch offset does not authorize an erase" {
    const size = 0x200000;
    try std.testing.expectEqual(0x110000, (try select(bench_table, size, null)).scratch);

    var raw: [pt.table_size]u8 = bench_table[0..pt.table_size].*;
    const row = raw[3 * 32 ..][0..32];
    row[3] = @backingInt(pt.DataSubtype.littlefs);
    @memset(row[12..28], 0);
    @memcpy(row[12..][0.."storage".len], "storage");
    for ([_]u32{ size - 0x10000, size - sector_size }) |offset| {
        std.mem.writeInt(u32, row[4..8], offset, .little);
        std.crypto.hash.Md5.hash(raw[0 .. 4 * 32], raw[4 * 32 + 16 ..][0..16], .{});
        const table = try pt.Table.decode(&raw, size);
        try std.testing.expectEqual(offset, table.find_data(.littlefs, "storage").?.offset);
        try std.testing.expectError(error.ScratchUnreserved, select(&raw, size, null));
        try std.testing.expectError(error.ScratchUnreserved, select(&raw, size, pt.default_offset));
    }
}
