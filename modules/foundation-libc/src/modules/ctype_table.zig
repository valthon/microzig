const std = @import("std");
const ascii = std.ascii;

// Newlib indexes `_ctype_ + 1` with EOF or an unsigned character. Its
// blank bit identifies space, while tab is white space and a control byte.
export const _ctype_: [257]u8 = table: {
    @setEvalBranchQuota(5000);
    var bytes: [257]u8 = @splat(0);
    for (0..128) |index| {
        const char: u8 = @intCast(index);
        var flags: u8 = 0;
        if (ascii.isUpper(char)) flags |= 0x01;
        if (ascii.isLower(char)) flags |= 0x02;
        if (ascii.isDigit(char)) flags |= 0x04;
        if (ascii.isWhitespace(char) or char == '\x0b' or char == '\x0c') flags |= 0x08;
        if (ascii.isPunctuation(char)) flags |= 0x10;
        if (ascii.isControl(char)) flags |= 0x20;
        if (char == ' ') flags |= 0x80;
        if (ascii.isHex(char) and !ascii.isDigit(char)) flags |= 0x40;
        bytes[index + 1] = flags;
    }
    break :table bytes;
};

test "newlib masks and unsigned input indexing" {
    try std.testing.expectEqual(@as(u8, 0), _ctype_[0]);
    try std.testing.expectEqual(@as(u8, 0x20), _ctype_[1]);
    try std.testing.expectEqual(@as(u8, 0x28), _ctype_['\t' + 1]);
    try std.testing.expectEqual(@as(u8, 0x28), _ctype_['\x0b' + 1]);
    try std.testing.expectEqual(@as(u8, 0x88), _ctype_[' ' + 1]);
    try std.testing.expectEqual(@as(u8, 0x10), _ctype_['!' + 1]);
    try std.testing.expectEqual(@as(u8, 0x04), _ctype_['9' + 1]);
    try std.testing.expectEqual(@as(u8, 0x41), _ctype_['A' + 1]);
    try std.testing.expectEqual(@as(u8, 0x42), _ctype_['f' + 1]);
    try std.testing.expectEqual(@as(u8, 0x02), _ctype_['g' + 1]);
    try std.testing.expectEqual(@as(u8, 0x20), _ctype_[128]);
    try std.testing.expectEqualSlices(u8, &@as([128]u8, @splat(0)), _ctype_[129..]);
}
