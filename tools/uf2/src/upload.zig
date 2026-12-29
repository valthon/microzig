//! Loads a UF2 file onto a board whose loader shows a USB drive.

const std = @import("std");
const drives = @import("upload/drives.zig");
const system = @import("upload/system.zig");
const watchdog = @import("upload/watchdog.zig");
const Image = @import("upload/image.zig").Image;
const load = @import("upload/load.zig").load;

const Allocator = std.mem.Allocator;
const Drive = drives.Drive;

/// Errors that std does not know are normal here: from an empty card reader, or a drive that leaves.
pub const std_options: std.Options = .{ .unexpected_error_tracing = false };

const usage =
    \\uf2-upload [--drive <path>] [--port <port>] <file.uf2>
    \\
    \\Loads the file onto the one board in its loader that takes it, and waits for such a board.
    \\
    \\ --drive <path>  The loader's drive, such as E: or /media/me/RPI-RP2
    \\ --port <port>   First bring the running board into its loader: open its serial port at 1200
    \\                 baud and close it. The image must support this. The port is COM7,
    \\                 /dev/ttyACM0 or /dev/cu.usbmodem101, for example.
    \\                 Bring no other board into its loader meanwhile.
    \\ --help          Show this message
    \\
;

/// How long to wait for a drive. Enough to press the buttons of a board.
const arrival_timeout: std.Io.Duration = .fromSeconds(60);
const poll_interval: std.Io.Duration = .fromMilliseconds(50);

const Options = struct {
    file: []const u8,
    drive: ?[]const u8 = null,
    port: ?[]const u8 = null,

    fn parse(args: []const []const u8) !Options {
        var file: ?[]const u8 = null;
        var options: Options = .{ .file = undefined };
        var i: usize = 0;
        while (i < args.len) : (i += 1) {
            const value: *?[]const u8 = if (std.mem.eql(u8, args[i], "--drive"))
                &options.drive
            else if (std.mem.eql(u8, args[i], "--port"))
                &options.port
            else if (std.mem.startsWith(u8, args[i], "--"))
                return error.Usage
            else {
                if (file != null) return error.Usage;
                file = args[i];
                continue;
            };
            i += 1;
            if (i == args.len or value.* != null) return error.Usage;
            value.* = args[i];
        }
        options.file = file orelse return error.Usage;
        // The drive appears only after the touch, so its path would be a guess.
        if (options.drive != null and options.port != null) return error.Usage;
        return options;
    }
};

pub fn main(init: std.process.Init) !void {
    const arena = init.arena.allocator();
    const io = init.io;
    const args = try init.minimal.args.toSlice(arena);

    for (args[1..]) |arg| if (std.mem.eql(u8, arg, "--help")) {
        var writer = std.Io.File.stdout().writer(io, &.{});
        return writer.interface.writeAll(usage);
    };
    const options = Options.parse(args[1..]) catch fatal("{s}", .{usage});

    const bytes = std.Io.Dir.cwd().readFileAlloc(io, options.file, arena, .limited(1 << 30)) catch |err|
        fatal("{s}: {t}\n", .{ options.file, err });
    const image = Image.parse(arena, bytes) catch |err| switch (err) {
        error.NotUf2 => fatal("{s} is not a UF2 file.\n", .{options.file}),
        error.Truncated => fatal("{s} is incomplete.\n", .{options.file}),
        else => return err,
    };

    system.init();
    try watchdog.start(io);
    const drive = if (options.drive) |path|
        drives.at(arena, io, path) catch |err| fatal("{s} is not the drive of a UF2 loader: {t}\n", .{ path, err })
    else
        try find(arena, io, image, options.port);

    print("Loading {s} onto {s} ({s}).\n", .{ options.file, drive.mount.path, drive.board_id() });
    load(arena, io, drive, image, .{}) catch |err| switch (err) {
        error.Truncated => fatal("{s} is incomplete for this board.\n", .{options.file}),
        error.StillThere => fatal("The board stayed in its loader. The file may be for another chip, or too large.\n", .{}),
        error.LeftEarly => fatal("The drive went away before the board had the whole image. Bring the board into its loader and retry.\n", .{}),
        error.CreateRefused => fatal("Windows refuses to create a file on {s}: {s}. Eject the drive or unplug the board, then bring the board into its loader again and retry.\n", .{ drive.mount.path, system.describe(err) }),
        else => fatal("The upload failed: {s}. Bring the board into its loader again and retry.\n", .{system.describe(err)}),
    };
    print("Done. The board took the image and left its loader.\n", .{});
}

/// Waits for the one board that takes the image, after a touch of the port if there is one.
fn find(arena: Allocator, io: std.Io, image: Image, port: ?[]const u8) !Drive {
    var before: []const []const u8 = &.{};
    if (port) |name| {
        before = try drives.taken(arena, io);
        watchdog.expect(io, name, .{});
        defer watchdog.done(io);
        system.touch(io, name) catch |err| fatal("{s}: {s}\n", .{ name, system.describe(err) });
    }

    // Each poll lists the drives anew.
    var poll_arena: std.heap.ArenaAllocator = .init(arena);
    var waiting = false;
    const start: std.Io.Timestamp = .now(io, .awake);
    while (true) : (_ = poll_arena.reset(.retain_capacity)) {
        const wait_is_over = start.untilNow(io, .awake).nanoseconds >= arrival_timeout.nanoseconds;
        const present = try drives.list(poll_arena.allocator(), io);
        switch (choose(present, before, image)) {
            .drive => |drive| return drive,
            .several => fatal_list(present, "Several boards take this file. Choose one with --drive.\n"),
            .none => if (wait_is_over) {
                if (present.len == 0) fatal("No drive of a UF2 loader is mounted.\n", .{});
                fatal_list(present, "No board is known to take this file. If one of these does, choose it with --drive.\n");
            },
        }
        if (!waiting) print("Waiting for a board in its loader that takes this file.\n", .{});
        waiting = true;
        try io.sleep(poll_interval, .awake);
    }
}

const Choice = union(enum) { none, several, drive: Drive };

/// The drive to load. With a port, that is none of the drives at the paths taken `before` the touch.
fn choose(present: []const Drive, before: []const []const u8, image: Image) Choice {
    var choice: Choice = .none;
    next: for (present) |drive| {
        for (before) |path| if (std.mem.eql(u8, path, drive.mount.path)) continue :next;
        if (!image.is_for(drive.chip() orelse continue)) continue;
        if (choice != .none) return .several;
        choice = .{ .drive = drive };
    }
    return choice;
}

const print = std.debug.print;

fn fatal(comptime format: []const u8, args: anytype) noreturn {
    print(format, args);
    std.process.exit(1);
}

fn fatal_list(present: []const Drive, message: []const u8) noreturn {
    for (present) |drive| print("  {s} ({s})\n", .{ drive.mount.path, drive.board_id() });
    fatal("{s}", .{message});
}

test "arguments" {
    const options: Options = try .parse(&.{ "a.uf2", "--port", "COM7" });
    try std.testing.expectEqualStrings("a.uf2", options.file);
    try std.testing.expectEqualStrings("COM7", options.port.?);
    try std.testing.expectEqual(null, options.drive);

    for ([_][]const []const u8{
        &.{},
        &.{ "a.uf2", "b.uf2" },
        &.{ "a.uf2", "--drive" },
        &.{ "a.uf2", "--force" },
        &.{ "a.uf2", "--drive", "E:", "--drive", "F:" },
        &.{ "a.uf2", "--drive", "E:", "--port", "COM7" },
    }) |args| try std.testing.expectError(error.Usage, Options.parse(args));
}

test "only a drive that is certain is chosen" {
    const pico: Drive = .{ .mount = .{ .path = "D:\\" }, .info = "Board-ID: RPI-RP2\r\n" };
    const second_pico: Drive = .{ .mount = .{ .path = "E:\\" }, .info = "Board-ID: RPI-RP2\r\n" };
    const pico2: Drive = .{ .mount = .{ .path = "F:\\" }, .info = "Board-ID: RP2350\r\n" };
    const unknown: Drive = .{ .mount = .{ .path = "G:\\" }, .info = "Board-ID: Mine\r\n" };
    const image: Image = .{ .bytes = "", .parts = &.{.{ .family = .RP2040, .last_block = 0 }} };
    const no_family: Image = .{ .bytes = "", .parts = &.{.{ .family = null, .last_block = 0 }} };

    try std.testing.expectEqual(pico, choose(&.{ pico2, pico, unknown }, &.{}, image).drive);
    try std.testing.expectEqual(.several, choose(&.{ pico, second_pico }, &.{}, image));
    try std.testing.expectEqual(second_pico, choose(&.{ pico, second_pico }, &.{pico.mount.path}, image).drive);
    try std.testing.expectEqual(.none, choose(&.{pico}, &.{pico.mount.path}, image));
    try std.testing.expectEqual(.none, choose(&.{ pico2, unknown }, &.{}, image));
    try std.testing.expectEqual(.none, choose(&.{pico}, &.{}, no_family));
}

test {
    std.testing.refAllDecls(@This());
    _ = @import("upload/chip.zig");
    _ = Image;
}
