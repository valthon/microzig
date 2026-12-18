//! Startup access to the RP2350 flash linker's retained section.

pub fn clear() void {
    const start = @intFromPtr(@extern(*allowzero u8, .{
        .name = "__powman_persistent_start__",
        .linkage = .weak,
    }));
    const end = @intFromPtr(@extern(*allowzero u8, .{
        .name = "__powman_persistent_end__",
        .linkage = .weak,
    }));
    if (start == 0 or end <= start) return;
    const bytes: [*]u8 = @ptrFromInt(start);
    @memset(bytes[0 .. end - start], 0);
}

test "boot can clear persistent storage with a linker script that has no bounds" {
    clear();
}
