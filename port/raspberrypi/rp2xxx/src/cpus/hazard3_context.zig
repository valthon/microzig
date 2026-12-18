const std = @import("std");

pub fn external_interrupt_active(context: u32) bool {
    return context & (0x1f << 16) != 0;
}

test "external trap context covers custom Hazard3 dispatch" {
    try std.testing.expect(external_interrupt_active(1 << 16));
    try std.testing.expect(external_interrupt_active(16 << 16));
    try std.testing.expect(!external_interrupt_active(0x100));
}
