const std = @import("std");
const microzig = @import("microzig");

const VectorTable = microzig.chip.VectorTable;
const Handler = fn () callconv(.c) void;

/// Puts `handler` in the RAM vector table, which a RAM image always has. Without one, the image has to list the handler in its
/// interrupt options, which is asserted here.
pub fn set_handler(comptime name: []const u8, comptime handler: Handler) void {
    if (microzig.cpu.using_ram_vector_table or microzig.config.ram_image) {
        @field(microzig.cpu.ram_vector_table, name) = .{ .c = handler };
    } else {
        const table: *allowzero const VectorTable = @ptrFromInt(active_table(microzig.cpu.peripherals.scb));
        std.debug.assert(has_handler(table, name, handler));
    }
}

/// A Cortex-M0 has no VTOR: its table is always at address zero, where the chip maps the memory it starts from.
fn active_table(scb: anytype) usize {
    return if (@hasField(@typeInfo(@TypeOf(scb)).pointer.child, "VTOR")) scb.VTOR else 0;
}

fn has_handler(table: *allowzero const VectorTable, comptime name: []const u8, handler: *const Handler) bool {
    return @field(table, name).c == handler;
}

fn wanted() callconv(.c) void {
    std.mem.doNotOptimizeAway(@as(u8, 1));
}

fn other() callconv(.c) void {
    std.mem.doNotOptimizeAway(@as(u8, 2));
}

test "the active table is where VTOR points, or at zero without a VTOR" {
    const with: struct { VTOR: u32 } = .{ .VTOR = 0x0800_2000 };
    const without: struct { ICSR: u32 } = .{ .ICSR = 1 };
    try std.testing.expectEqual(0x0800_2000, active_table(&with));
    try std.testing.expectEqual(0, active_table(&without));
}

test "a RAM image takes the handler into its table" {
    if (!microzig.config.ram_image) return error.SkipZigTest;
    microzig.cpu.ram_vector_table.SysTick = .{ .c = other };
    set_handler("SysTick", wanted);
    try std.testing.expect(microzig.cpu.ram_vector_table.SysTick.c == &wanted);
}

test "only the wanted handler is accepted" {
    var table: VectorTable = undefined;
    table.SysTick = .{ .c = wanted };
    try std.testing.expect(has_handler(&table, "SysTick", wanted));
    table.SysTick = .{ .c = other };
    try std.testing.expect(!has_handler(&table, "SysTick", wanted));
}
