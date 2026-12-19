//! Primary reset entry cannot borrow a secondary's execution context.
const std = @import("std");

// Reset has no incoming register-preservation ABI. GP is established before
// this guard; an erroneously routed secondary still has its own current SP.
// No primary stack selection or BSS access is allowed before the hart branch.
pub const reset_guard =
    \\csrr t0, mhartid
    \\andi t0, t0, 1
    \\beqz t0, 9f
    \\csrci mstatus, 8
    \\tail %[wrong_core_primary]
    \\9:
;

test "primary reset guard rejects secondary before primary stack or BSS access" {
    for (0..2) |hart| {
        var rejected = false;
        var primary_access = false;
        var temporary: usize = 0;
        var lines = std.mem.tokenizeScalar(u8, reset_guard, '\n');
        while (lines.next()) |line| {
            if (std.mem.eql(u8, line, "csrr t0, mhartid")) {
                temporary = hart;
            } else if (std.mem.eql(u8, line, "andi t0, t0, 1")) {
                temporary &= 1;
            } else if (std.mem.eql(u8, line, "beqz t0, 9f")) {
                if (temporary == 0) break;
            } else if (std.mem.eql(u8, line, "tail %[wrong_core_primary]")) {
                rejected = true;
                break;
            } else {
                try std.testing.expect(std.mem.eql(u8, line, "csrci mstatus, 8"));
            }
        }
        if (!rejected) primary_access = true;
        try std.testing.expectEqual(hart == 1, rejected);
        try std.testing.expectEqual(hart == 0, primary_access);
    }

    const source = @embedFile("esp_riscv.zig");
    const reset = source[std.mem.indexOf(u8, source, "fn _start() ").?..];
    const guard = std.mem.indexOf(u8, reset, "asm volatile (primary_entry.reset_guard").?;
    try std.testing.expect(guard < std.mem.indexOf(u8, reset, "mv sp, %[eos]").?);
    for ([_][]const u8{ "fn _start_c() callconv(.c) noreturn {", "fn init_interrupts() void {" }) |marker| {
        const body = source[std.mem.indexOf(u8, source, marker).? + marker.len ..];
        try std.testing.expect(std.mem.startsWith(u8, std.mem.trimStart(u8, body, " \r\n"), "if (comptime multicore_enabled) require_primary_entry();"));
    }
}
