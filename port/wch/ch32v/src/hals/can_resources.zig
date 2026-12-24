//! Image-wide selection of the CAN controllers sharing USBD packet memory.
const root = @import("root");
const microzig = @import("microzig");

pub const Use = enum {
    none,
    can1,
    can2,

    pub fn enables_can1(self: Use) bool {
        return self != .none;
    }

    pub fn enables_can2(self: Use) bool {
        return self == .can2;
    }
};

test "USB-only firmware keeps application ownership of shared CAN vectors" {
    const testing = @import("std").testing;
    try testing.expect(!Use.none.enables_can1());
    try testing.expect(!Use.none.enables_can2());
    try testing.expect(Use.can1.enables_can1());
    try testing.expect(!Use.can1.enables_can2());
    try testing.expect(Use.can2.enables_can1());
    try testing.expect(Use.can2.enables_can2());
}
pub const Controller = enum { can1, can2 };

/// A test build has the test runner as its root, so its `microzig` module declares it instead.
pub const use: Use = if (@hasDecl(root, "ch32v_can"))
    root.ch32v_can
else if (@import("builtin").is_test and @hasDecl(microzig, "test_ch32v_can"))
    microzig.test_ch32v_can
else
    .none;

/// The image runs USBD: its root declares `pub const ch32v_usbd = true` ("Merged-stage gate
/// installation" in docs/design/usb-device.md).
pub const usbd: bool = if (@hasDecl(root, "ch32v_usbd")) root.ch32v_usbd else false;

pub fn pma_limit() u16 {
    return switch (use) {
        .none => 512,
        .can1 => switch (@import("variant").chip) {
            .v203_d6, .v203_d8 => 256,
            else => 384,
        },
        .can2 => if (@hasDecl(microzig.chip.peripherals, "CAN2") and (@import("variant").chip == .v30x_d8c or @import("variant").chip == .v307))
            256
        else
            @compileError("This CH32V target has no CAN2"),
    };
}
