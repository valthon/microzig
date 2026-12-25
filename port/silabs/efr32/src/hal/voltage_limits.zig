const std = @import("std");

/// Unknown clock rates cannot be used to establish that VSCALE1 is safe.
pub fn allows_low(sysclk: ?u32, em01a: ?u32, em01c: ?u32, flash_has_wait_state: bool) bool {
    // EFR32MG24 datasheet Table 4.2 limits SYSCLK itself, even with HCLK divided.
    const sysclk_limit: u32 = if (flash_has_wait_state) 40_000_000 else 20_000_000;
    return (sysclk orelse return false) <= sysclk_limit and
        (em01a orelse return false) <= 40_000_000 and
        (em01c orelse return false) <= 40_000_000;
}

test "VSCALE1 checks SYSCLK, flash wait states and both EM01 groups" {
    const expect = std.testing.expect;
    try expect(allows_low(20_000_000, 40_000_000, 40_000_000, false));
    try expect(!allows_low(20_000_001, 20_000_000, 20_000_000, false));
    try expect(!allows_low(21_200_000, 21_200_000, 21_200_000, false));
    try expect(allows_low(21_200_000, 21_200_000, 21_200_000, true));
    try expect(!allows_low(39_000_000, 39_000_000, 39_000_000, false));
    try expect(allows_low(40_000_000, 40_000_000, 40_000_000, true));
    try expect(!allows_low(40_000_001, 40_000_000, 40_000_000, true));
    try expect(!allows_low(78_000_000, 39_000_000, 39_000_000, true));
    try expect(!allows_low(21_200_000, 40_000_001, 39_000_000, true));
    try expect(!allows_low(21_200_000, 39_000_000, 40_000_001, true));
    try expect(!allows_low(null, 39_000_000, 39_000_000, true));
    try expect(!allows_low(39_000_000, null, 39_000_000, true));
    try expect(!allows_low(39_000_000, 39_000_000, null, true));
}
