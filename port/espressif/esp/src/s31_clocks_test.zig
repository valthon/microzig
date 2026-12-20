test {
    _ = @import("hal/clocks/esp32_s31.zig");
}

test "S31 matrix identities keep input and output namespaces distinct" {
    const std = @import("std");
    const signals = @import("hal/gpio/s31_signals.zig").Signals(enum(u8) { _ }, enum(u9) { _ });
    try std.testing.expectEqual(68, @backingInt(signals.input.i2c0_scl_pad_in));
    try std.testing.expectEqual(68, @backingInt(signals.output.i2c0_scl_pad_out));
    try std.testing.expectEqual(81, @backingInt(signals.input.twai1_rx));
    try std.testing.expectEqual(83, @backingInt(signals.output.twai1_tx));
}
