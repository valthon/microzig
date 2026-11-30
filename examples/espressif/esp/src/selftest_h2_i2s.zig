const std = @import("std");
const microzig = @import("microzig");
const hal = microzig.hal;
const selftest = @import("h2_bus_selftest.zig");

pub const panic = microzig.panic;
pub const std_options = microzig.std_options(.{ .logFn = hal.usb_serial_jtag.logger.log, .log_level = .info });
comptime {
    microzig.export_startup();
}

fn check(bits: hal.i2s.SampleBits, len: usize, timing: *?selftest.Timing) !void {
    var tx: [512]u8 align(4) = undefined;
    var rx: [512]u8 align(4) = @splat(0xa5);
    var tx_descriptor: [1]hal.gdma.Descriptor = undefined;
    var rx_descriptor: [1]hal.gdma.Descriptor = undefined;
    for (&tx, 0..) |*byte, i| byte.* = @truncate(i *% 113 +% (i >> 3));
    // I2S_LL_MCLK_* and i2s_ll_share_bck_ws in ESP-IDF v6.1.1
    // esp_hal_i2s/esp32h2/include/hal/i2s_ll.h. Data returns via the pad.
    const used = selftest.pads[0..3];
    defer for (used) |pin| pin.apply(.{});
    selftest.Capture.start(used[0]);
    defer selftest.Capture.stop();
    const size = try hal.i2s.Port(1).transfer(.{
        .bits = bits,
        .bck = used[0],
        .ws = used[1],
        .tx_data = used[2],
        .rx_data = used[2],
    }, .{
        .tx = tx[0..len],
        .rx = rx[0..len],
        .tx_descriptors = &tx_descriptor,
        .rx_descriptors = &rx_descriptor,
    }, 100_000);
    if (size != len or !std.mem.eql(u8, tx[0..len], rx[0..len])) return error.DataMismatch;
    if (!std.mem.allEqual(u8, rx[len..], 0xa5)) return error.GuardCorrupted;
    // 32 MHz XTAL / 4 / 8 = 1 MHz BCK at both sample widths.
    const captured = try selftest.Capture.read();
    try captured.expect_period(1, 16, "bck", timing);
}

pub fn main() void {
    hal.gdma.init();
    selftest.report("i2s", &.{
        selftest.run_timed("stereo16", check, .{ .bits16, 68 }),
        selftest.run_timed("stereo32", check, .{ .bits32, 504 }),
    });
}
