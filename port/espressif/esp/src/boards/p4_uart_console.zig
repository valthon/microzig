//! Foreground-only UART0 console for Function-EV-Board v1.4.
//! esp-dev-kits user_guide_v1.4.rst, ports table: CP2102N on GPIO37/38.
const std = @import("std");
const microzig = @import("microzig");
const uart = microzig.hal.uart.instance.num(0);

pub fn init() !void {
    try uart.init(.{ .baud_rate = 115200 });
    uart.connect_pins(.{ .tx = microzig.board.uart0_tx, .rx = microzig.board.uart0_rx });
}

pub const logger = struct {
    pub fn write_diagnostic(line: []const u8, timeout: microzig.drivers.time.Duration) error{ Busy, Timeout }!void {
        try uart.write_blocking(line, timeout);
    }

    pub fn log(comptime level: std.log.Level, comptime scope: @TypeOf(.EnumLiteral), comptime format: []const u8, args: anytype) void {
        var buffer: [512]u8 = undefined;
        var writer: std.Io.Writer = .fixed(&buffer);
        writer.print("[{s}] ({s}): " ++ format ++ "\r\n", .{ @tagName(level), @tagName(scope) } ++ args) catch return;
        write_diagnostic(writer.buffered(), .from_ms(500)) catch return;
    }
};
