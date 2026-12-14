const std = @import("std");

pub const Aes = *const fn (*const [16]u8, *const [16]u8, *[16]u8) error{HardwareFailure}!void;
pub const Entropy = *const fn ([]u8) error{EntropyUnavailable}!void;

pub fn encrypt(aes: ?Aes, key: *const [16]u8, input: *const [16]u8, output: *[16]u8) void {
    // Mbed TLS permits in-place ECB. Keep the original input intact if the
    // hardware partially writes the result before returning an error.
    if (aes) |hook| {
        var block: [16]u8 = undefined;
        if (hook(key, input, &block)) |_| {
            output.* = block;
            return;
        } else |_| {}
    }
    std.crypto.core.aes.Aes128.initEnc(key.*).encrypt(output, input);
}
