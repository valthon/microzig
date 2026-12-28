//! Self-test of the ways into and out of the UF2 loader (port/wch/ch32v/uf2_loader).
//! Each command is a line on the CDC port:
//!
//! status    report the reset cause, the start count, the uptime and the flash content
//! uf2       return to the loader, handled by `Guard`
//! hang      stop polling. The watchdog returns to the loader
//! panic     the same through a panic
//! fault     the same through an illegal instruction
//! reset     software reset. The image starts again
//! watchdog  announce a watchdog reset and let it happen. The image starts again
//! loop      reset at every start until the loader takes over. After an eject the image
//!           uses up the remaining resets and runs
//!
//! A minute without a byte from the host also returns to the loader.
const std = @import("std");
const microzig = @import("microzig");
const console = @import("selftest_console.zig");
const backup = microzig.hal.backup;
const uf2_loader = microzig.board.uf2_loader;

pub const ch32v_usbd = console.ch32v_usbd;
pub const std_options = microzig.std_options(.{});

pub const microzig_options: microzig.Options = .{ .hal = .{ .timebase = .systick } };

comptime {
    _ = microzig.export_startup();
}

/// Resets left to `loop`. More than the loader allows in a row, fewer than twice that.
const loop_register = 1;
const loop_resets = 6;

/// Takes the image past the zero-wait part of flash.
const filler: [10 * 1024]u32 = blk: {
    @setEvalBranchQuota(100_000);
    var words: [10 * 1024]u32 = undefined;
    for (&words, 0..) |*word, i| word.* = filler_word(i);
    break :blk words;
};

fn filler_word(i: u32) u32 {
    return (i + 1) *% 0x9e37_79b1;
}

pub fn main() void {
    var guard: uf2_loader.Guard(.{ .host_limit = .from_ms(60_000) }) = .init();
    // The self-test runs on the start count the loader left. `Guard` clears it later.
    const starts = backup.read(9);
    const resets_left = backup.read(loop_register);
    if (resets_left != 0 and resets_left <= loop_resets) {
        backup.write(loop_register, resets_left - 1) catch {};
        console.software_reset();
    }

    console.init();
    var line: [16]u8 = undefined;
    var len: usize = 0;
    while (true) {
        console.poll();
        var buffer: [64]u8 = undefined;
        const received = console.read(&buffer);
        guard.poll(.{ .received = received.bytes, .port = console.port() });
        // A line begun in a session that has ended is not this one's command.
        if (received.new_session) len = 0;
        for (received.bytes) |byte| {
            if (byte == '\r' or byte == '\n') {
                if (len != 0) run(line[0..len], guard.cause, starts) catch {};
                len = 0;
            } else if (len < line.len) {
                line[len] = byte;
                len += 1;
            }
        }
    }
}

const Command = enum { status, hang, panic, fault, reset, watchdog, loop };

fn run(line: []const u8, cause: microzig.hal.watchdog.ResetCause, starts: u16) !void {
    const command = std.meta.stringToEnum(Command, line) orelse
        return console.print("unknown command", .{});
    switch (command) {
        .status => {
            try console.print("cause por={} pin={} software={}", .{ cause.por, cause.pin, cause.software });
            try console.print("cause iwdg={} wwdg={} lockup={}", .{ cause.iwdg, cause.wwdg, cause.lockup });
            try console.print("starts={} uptime_ms={}", .{ starts, microzig.hal.time.get_time_since_boot().to_us() / 1000 });
            return console.check(filler_matches(), "flash content", "image end=0x{x}", .{image_end()});
        },
        else => try console.print("{t}", .{command}),
    }
    switch (command) {
        .status => unreachable,
        .hang => hang(),
        .panic => @panic("requested"),
        .fault => {
            asm volatile ("unimp");
            hang();
        },
        .reset => console.software_reset(),
        .watchdog => {
            try uf2_loader.continue_after_reset();
            hang();
        },
        .loop => {
            try backup.write(loop_register, loop_resets);
            console.software_reset();
        },
    }
}

fn hang() noreturn {
    while (true) asm volatile ("nop");
}

fn filler_matches() bool {
    const words: *const volatile [filler.len]u32 = &filler;
    for (words, 0..) |*word, i| if (word.* != filler_word(@intCast(i))) return false;
    return true;
}

fn image_end() usize {
    return @intFromPtr(@extern(*const u8, .{ .name = "microzig_flash_end" }));
}
