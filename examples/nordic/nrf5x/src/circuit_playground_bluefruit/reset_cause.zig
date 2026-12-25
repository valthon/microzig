//! Why the chip started, in words.
const std = @import("std");

const Cause = struct { flag: []const u8, word: []const u8 };

const causes = [_]Cause{
    .{ .flag = "RESETPIN", .word = "reset pin" },
    .{ .flag = "DOG", .word = "watchdog" },
    .{ .flag = "SREQ", .word = "soft reset" },
    .{ .flag = "LOCKUP", .word = "CPU lockup" },
    .{ .flag = "OFF", .word = "GPIO wake-up" },
    .{ .flag = "LPCOMP", .word = "LPCOMP wake-up" },
    .{ .flag = "DIF", .word = "debugger wake-up" },
    .{ .flag = "NFC", .word = "NFC wake-up" },
    .{ .flag = "VBUS", .word = "VBUS wake-up" },
};

/// Enough for all of them.
pub const max_len = 128;

/// The flags of RESETREAS that are set. They add up over resets until software
/// clears them, and none is set after power-on or a brownout (nRF52840 PS v1.11,
/// POWER, RESETREAS).
pub fn describe(reason: anytype, buffer: *[max_len]u8) []const u8 {
    var writer: std.Io.Writer = .fixed(buffer);
    inline for (causes) |cause| {
        if (@field(reason, cause.flag) == .Detected) {
            if (writer.end != 0) writer.writeAll(", ") catch unreachable; // The buffer holds all of them.
            writer.writeAll(cause.word) catch unreachable;
        }
    }
    return if (writer.end == 0) "power-on or brownout" else writer.buffered();
}

const Flag = enum(u1) { NotDetected, Detected };
const Flags = struct {
    RESETPIN: Flag = .NotDetected,
    DOG: Flag = .NotDetected,
    SREQ: Flag = .NotDetected,
    LOCKUP: Flag = .NotDetected,
    OFF: Flag = .NotDetected,
    LPCOMP: Flag = .NotDetected,
    DIF: Flag = .NotDetected,
    NFC: Flag = .NotDetected,
    VBUS: Flag = .NotDetected,
};

fn expect(expected: []const u8, flags: Flags) !void {
    var buffer: [max_len]u8 = undefined;
    try std.testing.expectEqualStrings(expected, describe(flags, &buffer));
}

test "no flag is a start from power-on" {
    try expect("power-on or brownout", .{});
}

test "every flag that is set has a word" {
    try expect("watchdog", .{ .DOG = .Detected });
    try expect("watchdog, soft reset", .{ .DOG = .Detected, .SREQ = .Detected });
    try expect(
        "reset pin, watchdog, soft reset, CPU lockup, GPIO wake-up, LPCOMP wake-up, debugger wake-up, NFC wake-up, VBUS wake-up",
        .{
            .RESETPIN = .Detected,
            .DOG = .Detected,
            .SREQ = .Detected,
            .LOCKUP = .Detected,
            .OFF = .Detected,
            .LPCOMP = .Detected,
            .DIF = .Detected,
            .NFC = .Detected,
            .VBUS = .Detected,
        },
    );
}
