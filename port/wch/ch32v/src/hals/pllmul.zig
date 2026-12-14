// RM V2.5 §3.4, RCC_CFGR0. Twice the multiplier represents the D8C x6.5 exactly.
pub const Table = enum {
    standard,
    d8c,

    pub fn decode(self: Table, code: u4) u6 {
        return switch (self) {
            .standard => switch (code) {
                15 => 36,
                else => 2 * (@as(u6, code) + 2),
            },
            .d8c => switch (code) {
                0 => 36,
                13 => 13,
                14 => 30,
                15 => 32,
                else => 2 * (@as(u6, code) + 2),
            },
        };
    }

    pub fn encode(self: Table, twice_multiplier: u6) ?u4 {
        for (0..16) |i| {
            const code: u4 = @intCast(i);
            if (self.decode(code) == twice_multiplier) return code;
        }
        return null;
    }

    pub fn scale(self: Table, hz: u32, code: u4) u32 {
        return @intCast(@as(u64, hz) * self.decode(code) / 2);
    }
};

/// RM V2.5 §3.4, RCC_CFGR2: twice the PLL2MUL and PLL3MUL multiplier for each code.
pub const pll23_twice = [16]u32{ 5, 25, 8, 10, 12, 14, 16, 18, 20, 22, 24, 26, 28, 30, 32, 40 };

test "PLLMUL encodes and decodes every standard and D8C setting" {
    const expect_equal = @import("std").testing.expectEqual;
    for ([_]Table{ .standard, .d8c }, [_][16]u6{
        .{ 4, 6, 8, 10, 12, 14, 16, 18, 20, 22, 24, 26, 28, 30, 32, 36 },
        .{ 36, 6, 8, 10, 12, 14, 16, 18, 20, 22, 24, 26, 28, 13, 30, 32 },
    }) |table, expected| {
        for (0..64) |i| {
            const multiplier: u6 = @intCast(i);
            const index = @import("std").mem.indexOfScalar(u6, &expected, multiplier);
            try expect_equal(if (index) |code| @as(?u4, @intCast(code)) else null, table.encode(multiplier));
        }
        for (expected, 0..) |multiplier, code| {
            try expect_equal(multiplier, table.decode(@intCast(code)));
        }
    }
    try expect_equal(52_000_000, Table.d8c.scale(8_000_000, 13));
    try expect_equal(96_000_000, Table.d8c.scale(8_000_000, 10));
    try expect_equal(144_000_000, Table.d8c.scale(8_000_000, 0));
}
