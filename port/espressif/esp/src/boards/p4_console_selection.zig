const std = @import("std");
pub const Revision = enum { v1_4, v1_5 };
pub const Console = enum { uart0, usj };
pub fn console(revision: Revision) Console {
    return switch (revision) {
        .v1_4 => .uart0,
        .v1_5 => .usj,
    };
}
test "board revisions select their physical debug connector" {
    try std.testing.expectEqual(Console.uart0, console(.v1_4));
    try std.testing.expectEqual(Console.usj, console(.v1_5));
}
