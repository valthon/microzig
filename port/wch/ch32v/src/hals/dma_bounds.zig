const boundary = 64 * 1024;

/// Check the memory side of a DMA1 transfer before arming the channel.
/// Apply the strictest 64 KiB restriction on every channel (RM §11.2.3 note 1).
pub fn check(address: usize, count: usize, element_size: usize) error{DmaBoundary}!void {
    if (count == 0 or element_size == 0) return;

    const bytes_left = boundary - address % boundary;
    // Checked this way, even an oversized count or element size cannot overflow.
    if (count > bytes_left / element_size) return error.DmaBoundary;
}

test "DMA1 allows an exclusive end on the boundary" {
    try check(0x2000_fff8, 4, 2);
    try check(0x2001_0000, 16_384, 4);
    try check(0x2000_ffff, 0, 4);
    try check(0x2000_ffff, 1, 0);
    try check(@import("std").math.maxInt(usize), 1, 1);
}

test "DMA1 rejects ranges that cross the boundary or overflow address arithmetic" {
    const std = @import("std");
    try std.testing.expectError(error.DmaBoundary, check(0x0800_fffe, 2, 2));
    try std.testing.expectError(error.DmaBoundary, check(0x2000_ffff, 1, 2));
    try std.testing.expectError(error.DmaBoundary, check(0x2001_0000, 16_385, 4));
    try std.testing.expectError(error.DmaBoundary, check(std.math.maxInt(usize), 2, 1));
    try std.testing.expectError(error.DmaBoundary, check(0, std.math.maxInt(usize), 4));
}
