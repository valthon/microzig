//! CAN clock gates shared by the two controllers.
const microzig = @import("microzig");
const rcc_gate = @import("rcc_gate.zig");
const Controller = @import("can_resources.zig").Controller;

// RM §24.7.19: CAN2 uses the filter banks in the CAN1 register block, so
// CAN1EN stays on while either controller is attached.
var attached: struct { can1: bool = false, can2: bool = false } = .{};

/// Enable the gates a controller needs (RM §3.4.8).
pub fn acquire(comptime controller: Controller) void {
    const cs = microzig.interrupt.enter_critical_section();
    defer cs.leave();
    @field(attached, @tagName(controller)) = true;
    if (controller == .can2) {
        rcc_gate.modify(.APB1PCENR, .{ .CAN1EN = 1, .CAN2EN = 1 });
    } else {
        rcc_gate.modify(.APB1PCENR, .{ .CAN1EN = 1 });
    }
}

/// Disable the gates no attached controller still needs.
pub fn release(comptime controller: Controller) void {
    const cs = microzig.interrupt.enter_critical_section();
    defer cs.leave();
    @field(attached, @tagName(controller)) = false;
    if (controller == .can2) rcc_gate.modify(.APB1PCENR, .{ .CAN2EN = 0 });
    if (!attached.can1 and !attached.can2) rcc_gate.modify(.APB1PCENR, .{ .CAN1EN = 0 });
}

test "CAN gates stay on until the last controller that needs them detaches" {
    const testing = @import("std").testing;
    const apb1 = &microzig.chip.peripherals.RCC.APB1PCENR;
    const can1: u32 = 1 << 25;
    const can2: u32 = 1 << 26;
    apb1.raw = 0;
    defer apb1.* = .{};

    acquire(.can1);
    acquire(.can2);
    try testing.expectEqual(can1 | can2, apb1.raw);
    release(.can1);
    try testing.expectEqual(can1 | can2, apb1.raw);
    release(.can2);
    try testing.expectEqual(0, apb1.raw);

    acquire(.can2);
    acquire(.can1);
    release(.can2);
    try testing.expectEqual(can1, apb1.raw);
    release(.can1);
    try testing.expectEqual(0, apb1.raw);
    try testing.expectEqual(0, apb1.unmasked_writes);
}
