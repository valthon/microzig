const std = @import("std");
const builtin = @import("builtin");
const microzig = if (builtin.is_test) @This() else @import("microzig");
const cpu = if (builtin.is_test) @import("esp-cpu") else microzig.cpu;

// Stand in for microzig with no HAL. The CPU's interrupt types must not need one.
pub const hal = void;
pub const std_options = if (builtin.is_test) std.Options{} else microzig.std_options(.{});
pub const panic = if (builtin.is_test) std.debug.FullPanic(std.debug.defaultPanic) else microzig.panic;

test "CPU interrupt types can be imported without a HAL" {
    try std.testing.expectEqual(@as(u5, 31), @backingInt(cpu.Interrupt.interrupt31));
    try std.testing.expectEqual(@as(u1, 1), @backingInt(cpu.interrupt.Type.edge));
}

comptime {
    if (!builtin.is_test) {
        if (microzig.config.has_hal and @hasDecl(microzig.hal, "usb_serial_jtag"))
            @compileError("startup fixture must omit USB Serial/JTAG");
        microzig.export_startup();
    }
}

pub fn main() void {}
