//! GPIO pad transition rules shared by the port and its host model.
const std = @import("std");

pub const Change = enum { input, output, low, high, toggle };

pub fn disables_pull(restricted: bool, change: Change, latch_high: bool) bool {
    if (!restricted) return false;
    return switch (change) {
        .output, .low => true,
        .input => !latch_high,
        .high => false,
        .toggle => latch_high,
    };
}

test "PA24 and PA25 cannot acquire pull-down through direction or latch" {
    try std.testing.expect(disables_pull(true, .output, true));
    try std.testing.expect(disables_pull(true, .input, false));
    try std.testing.expect(!disables_pull(true, .input, true));
    try std.testing.expect(disables_pull(true, .low, true));
    try std.testing.expect(disables_pull(true, .toggle, true));
    try std.testing.expect(!disables_pull(true, .toggle, false));
    try std.testing.expect(!disables_pull(false, .low, true));
    try std.testing.expect(!disables_pull(false, .output, false));
}

pub fn configure_digital(pin: anytype, output: bool) void {
    pin.set_function(null);
    pin.set_direction(if (output) .out else .in);
    pin.set_input_enable(true);
}

test "digital IO keeps the pad readable in both directions" {
    const Fake = struct {
        gpio: bool = false,
        output: bool = false,
        input_enabled: bool = false,

        pub fn set_function(pin: *@This(), function: ?u8) void {
            pin.gpio = function == null;
        }
        pub fn set_direction(pin: *@This(), direction: enum { in, out }) void {
            pin.output = direction == .out;
        }
        pub fn set_input_enable(pin: *@This(), enabled: bool) void {
            pin.input_enabled = enabled;
        }
    };
    var pin: Fake = .{};
    configure_digital(&pin, true);
    try std.testing.expect(pin.gpio and pin.output and pin.input_enabled);
    configure_digital(&pin, false);
    try std.testing.expect(pin.gpio and !pin.output and pin.input_enabled);
}
