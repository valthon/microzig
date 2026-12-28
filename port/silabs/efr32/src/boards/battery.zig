/// XIAO MG24 SCH sheet 4, EFR32MG24 DS Table 4.32. Undo the 10k/10k
/// divider and 0.5x gain, rounding the 12-bit result to the nearest mV.
pub fn millivolts(code: u12) u16 {
    return @intCast((@as(u32, code) * (1210 * 2 * 2) + 2048) / 4096);
}

test "battery voltage from zero through a charged cell to full scale" {
    const expect = @import("std").testing.expectEqual;
    try expect(0, millivolts(0));
    try expect(4, millivolts(3));
    try expect(2420, millivolts(2048));
    try expect(4200, millivolts(3554));
    try expect(4839, millivolts(4095));
}
