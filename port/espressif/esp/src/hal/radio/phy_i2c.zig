const std = @import("std");
const interrupt = @import("microzig").interrupt;

pub const Counts = struct { entered: u32 = 0, exited: u32 = 0 };

// The blob ABI carries no token. On this single hart, masking interrupts
// protects the entire span, including the depth and outer interrupt state.
var depth: usize = 0;
var outer: @TypeOf(interrupt.enter_critical_section()) = undefined;
var counts: Counts = .{};

pub fn read_counts() Counts {
    const cs = interrupt.enter_critical_section();
    defer cs.leave();
    return counts;
}

// ESP-IDF v6.1.1 components/esp_phy/src/phy_override.c forwards these
// two hooks to the same regi2c critical section used by other bus clients.
pub fn export_symbols() void {
    @export(&phy_i2c_enter_critical, .{ .name = "phy_i2c_enter_critical" });
    @export(&phy_i2c_exit_critical, .{ .name = "phy_i2c_exit_critical" });
}

fn phy_i2c_enter_critical() linksection(".ram_text") callconv(.c) void {
    const cs = interrupt.enter_critical_section();
    if (depth == 0) outer = cs;
    depth += 1;
    counts.entered +%= 1;
}

fn phy_i2c_exit_critical() linksection(".ram_text") callconv(.c) void {
    std.debug.assert(depth != 0);
    counts.exited +%= 1;
    depth -= 1;
    if (depth == 0) outer.leave();
}

test "PHY regi2c hooks mask interrupts and restore the caller's state when nested" {
    const before = read_counts();
    try std.testing.expect(interrupt.globally_enabled());
    phy_i2c_enter_critical();
    try std.testing.expect(!interrupt.globally_enabled());
    phy_i2c_enter_critical();
    phy_i2c_exit_critical();
    try std.testing.expect(!interrupt.globally_enabled());
    phy_i2c_exit_critical();
    try std.testing.expect(interrupt.globally_enabled());

    {
        const wrapper = interrupt.enter_critical_section();
        defer wrapper.leave();
        phy_i2c_enter_critical();
        phy_i2c_enter_critical();
        phy_i2c_exit_critical();
        phy_i2c_exit_critical();
        try std.testing.expect(!interrupt.globally_enabled());
    }
    try std.testing.expect(interrupt.globally_enabled());
    const after = read_counts();
    try std.testing.expectEqual(4, after.entered -% before.entered);
    try std.testing.expectEqual(4, after.exited -% before.exited);
}
