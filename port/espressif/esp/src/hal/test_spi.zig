const std = @import("std");
const microzig = @import("microzig");
const spi = @import("spi.zig");

const fake = microzig.spi_test;

test "full-duplex transfers of any length arrive whole in FIFO-sized chunks" {
    var tx: [200]u8 = undefined;
    for (&tx, 0..) |*byte, i| byte.* = @truncate(i *% 113 +% 17);

    const cases = [_]struct { len: usize, bits: []const u32 }{
        .{ .len = 0, .bits = &.{} },
        .{ .len = 1, .bits = &.{8} },
        .{ .len = 15, .bits = &.{120} },
        .{ .len = 16, .bits = &.{128} },
        .{ .len = 64, .bits = &.{512} },
        .{ .len = 65, .bits = &.{ 512, 8 } },
        .{ .len = 200, .bits = &.{ 512, 512, 512, 64 } },
    };
    for (cases) |case| {
        fake.reset();
        var rx: [tx.len]u8 = @splat(0xa5);
        spi.instance.SPI2.transceive_blocking(tx[0..case.len], rx[0..case.len]);
        try std.testing.expectEqualSlices(u32, case.bits, fake.transfers());
        for (tx[0..case.len], rx[0..case.len]) |sent, received| try std.testing.expectEqual(~sent, received);
        try std.testing.expect(std.mem.allEqual(u8, rx[case.len..], 0xa5));
    }
}
