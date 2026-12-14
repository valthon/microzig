const std = @import("std");

comptime {
    _ = @import("ctype_table.zig");
}

const Compare = *const fn (*const anyopaque, *const anyopaque) callconv(.c) c_int;

export fn qsort(base: ?[*]u8, count: usize, size: usize, compare: Compare) void {
    if (count < 2 or size == 0) return;
    std.sort.heapContext(0, count, SortContext{ .base = base.?, .size = size, .compare = compare });
}

const SortContext = struct {
    base: [*]u8,
    size: usize,
    compare: Compare,

    pub fn lessThan(self: SortContext, a: usize, b: usize) bool {
        return self.compare(self.base + a * self.size, self.base + b * self.size) < 0;
    }

    pub fn swap(self: SortContext, a: usize, b: usize) void {
        const left = self.base[a * self.size ..][0..self.size];
        const right = self.base[b * self.size ..][0..self.size];
        for (left, right) |*x, *y| std.mem.swap(u8, x, y);
    }
};

test "qsort preserves odd-width records, including equal keys" {
    const Record = [3]u8;
    const compare = struct {
        fn call(a: *const anyopaque, b: *const anyopaque) callconv(.c) c_int {
            const left: *const Record = @ptrCast(a);
            const right: *const Record = @ptrCast(b);
            return @as(c_int, left[0]) - @as(c_int, right[0]);
        }
    }.call;
    var records = [_]Record{ "c12".*, "b34".*, "a56".*, "b78".* };
    qsort(null, 0, @sizeOf(Record), compare);
    qsort(@ptrCast(&records), records.len, @sizeOf(Record), compare);
    try std.testing.expectEqualStrings("a56", &records[0]);
    try std.testing.expectEqualStrings("c12", &records[3]);
    if (records[1][1] == '3') {
        try std.testing.expectEqualStrings("b34b78", std.mem.sliceAsBytes(records[1..3]));
    } else {
        try std.testing.expectEqualStrings("b78b34", std.mem.sliceAsBytes(records[1..3]));
    }
}
