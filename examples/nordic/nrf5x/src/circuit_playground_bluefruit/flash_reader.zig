const std = @import("std");
const microzig = @import("microzig");
const board = microzig.board;
const hal = microzig.hal;
const Lines = @import("cdc_console").Lines;
const dispatch = @import("commands.zig").dispatch;
const Console = @import("console.zig").Console;

pub const panic = microzig.panic;
pub const std_options = microzig.std_options(.{});

comptime {
    _ = microzig.export_startup();
}

var flash: hal.qspi.QSPI = .{};

/// Nothing is erased here. The board's timeout, for a chip erase, is longer than the
/// watchdog that an earlier image can have left running.
const flash_config = config: {
    var config = board.flash_qspi_config;
    config.flash_timeout_us = 500_000;
    break :config config;
};

pub fn main() void {
    var console = Console.init();
    var greeted = false;
    // Wait for a terminal command so the operator can see the identification.
    var lines: Lines = .{};
    while (true) {
        console.poll();
        lines.sync_configuration(console.device.get_configuration_generation());
        const serial = console.serial() orelse {
            greeted = false;
            lines.clear();
            continue;
        };
        var rx: [64]u8 = undefined;
        const n = serial.read(&rx);
        // Input without an opened terminal is from a program that never sets DTR.
        const greet = console.terminal_opened() or (n != 0 and !greeted);
        if (greet) greeted = true;
        serve(&console, &lines, rx[0..n], greet) catch |err| switch (err) {
            error.Disconnected => greeted = false,
        };
    }
}

fn serve(console: *Console, lines: *Lines, received: []const u8, greet: bool) error{Disconnected}!void {
    if (greet) try console.print("Send read to identify flash and show its first 16 bytes.", .{});
    try dispatch(lines, received, console, run_command);
}

fn run_command(console: *Console, line: []const u8) error{Disconnected}!void {
    if (!std.mem.eql(u8, line, "read")) return;
    flash.init(flash_config) catch |err|
        return console.print("QSPI init: {s}", .{@errorName(err)});
    const result = read_flash(console);
    const released = flash.deinit();
    result catch |err| switch (err) {
        error.Disconnected => return error.Disconnected,
        else => |e| try console.print("QSPI read: {s}", .{@errorName(e)}),
    };
    released catch |err| try console.print("QSPI deinit: {s}", .{@errorName(err)});
}

fn read_flash(console: *Console) !void {
    const id = try flash.read_jedec_id();
    try console.print("JEDEC {x:0>2}{x:0>2}{x:0>2}", .{ id[0], id[1], id[2] });
    const part = board.flash_part(id) orelse return error.UnexpectedJedecId;
    try board.enable_flash_quad(&flash);
    const storage = try hal.drivers.QspiFlash.init(&flash, 0, board.flash_qspi_config.capacity);
    var bytes: [16]u8 = undefined;
    try storage.read(0, &bytes);
    try console.print("{s} QE set, offset 0x0: {x}", .{ @tagName(part), &bytes });
}
