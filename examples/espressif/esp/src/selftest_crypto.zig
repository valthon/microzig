//! Report the crypto known-answer checks over USB Serial/JTAG.
const std = @import("std");
const microzig = @import("microzig");
const hal = microzig.hal;

pub const std_options = microzig.std_options(.{ .log_level = .info, .logFn = hal.usb_serial_jtag.logger.log });

/// A result can match only if every destination element was overwritten.
pub fn inverted(expected: anytype) @TypeOf(expected) {
    var output = expected;
    for (&output) |*value| value.* = ~value.*;
    return output;
}

pub fn Report(comptime name: []const u8) type {
    return struct {
        output: *std.Io.Writer,
        pass: usize = 0,
        fail: usize = 0,

        pub fn record(self: *@This(), comptime format: []const u8, args: anytype, ok: bool) std.Io.Writer.Error!void {
            if (ok) self.pass += 1 else self.fail += 1;
            try self.output.print("SELFTEST " ++ name ++ " " ++ format ++ ": {s}\r\n", args ++ .{if (ok) @as([]const u8, "PASS") else "FAIL"});
        }

        pub fn run(comptime collect: fn (*@This()) std.Io.Writer.Error!void) noreturn {
            var buffer: [2048]u8 = undefined;
            var output = std.Io.Writer.fixed(&buffer);
            var report: @This() = .{ .output = &output };
            const lines = if (report.collect_lines(collect)) |_|
                output.buffered()
            else |_|
                "SELFTEST " ++ name ++ " report: FAIL\r\nSELFTEST " ++ name ++ " DONE pass=0 fail=1\r\n";
            repeat(lines);
        }

        fn collect_lines(self: *@This(), comptime collect: fn (*@This()) std.Io.Writer.Error!void) std.Io.Writer.Error!void {
            try collect(self);
            try self.output.print("SELFTEST " ++ name ++ " DONE pass={d} fail={d}\r\n", .{ self.pass, self.fail });
        }
    };
}

fn repeat(lines: []const u8) noreturn {
    while (true) {
        var report = std.mem.tokenizeSequence(u8, lines, "\r\n");
        while (report.next()) |line| std.log.info("{s}", .{line});
        hal.time.sleep_ms(1000);
    }
}
