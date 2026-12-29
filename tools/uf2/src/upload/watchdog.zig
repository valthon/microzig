//! Ends the program with a message if a device does not answer. The system can block a call to a
//! drive for as long as it likes, and offers no way to give up on it.

const std = @import("std");

/// The first read of a drive can take some loaders more than 20 s.
const patience: std.Io.Duration = .fromSeconds(30);

/// The slowest copy that is not taken for a hang, in bytes per second.
const slowest_copy = 32 * 1024;

const Wait = struct {
    device: []const u8,
    advice: []const u8,
    /// In nanoseconds of the clock `awake`.
    deadline: i96,
};

var mutex: std.Io.Mutex = .init;
/// What the program waits for.
var current: ?Wait = null;

pub fn start(io: std.Io) !void {
    const thread: std.Thread = try .spawn(.{}, watch, .{io});
    thread.detach();
}

fn watch(io: std.Io) void {
    while (true) {
        io.sleep(.fromMilliseconds(100), .awake) catch return;
        // Held to the end, so that the wait cannot be over when the message appears.
        mutex.lockUncancelable(io);
        if (overdue(io)) |wait| {
            std.debug.print("{s} does not answer. {s}\n", .{ wait.device, wait.advice });
            std.process.exit(1);
        }
        mutex.unlock(io);
    }
}

fn overdue(io: std.Io) ?Wait {
    const wait = current orelse return null;
    return if (now(io) > wait.deadline) wait else null;
}

pub const Options = struct {
    /// How much is written meanwhile.
    bytes: usize = 0,
    advice: []const u8 = "Unplug it and plug it in again, or choose another drive with --drive.",
};

/// Call before anything that can block on `device`, and `done` after it. Another call starts the wait
/// anew.
pub fn expect(io: std.Io, device: []const u8, options: Options) void {
    set(io, .{
        .device = device,
        .advice = options.advice,
        .deadline = now(io) + patience.nanoseconds + @as(i96, options.bytes / slowest_copy) * std.time.ns_per_s,
    });
}

pub fn done(io: std.Io) void {
    set(io, null);
}

fn set(io: std.Io, wait: ?Wait) void {
    mutex.lockUncancelable(io);
    defer mutex.unlock(io);
    current = wait;
}

fn now(io: std.Io) i96 {
    return std.Io.Timestamp.now(io, .awake).nanoseconds;
}

test "a device is overdue only while it is expected to answer" {
    const io = std.testing.io;
    defer done(io);
    expect(io, "E:", .{});
    try std.testing.expectEqual(null, overdue(io));
    current.?.deadline = now(io) - 1;
    try std.testing.expectEqualStrings("E:", overdue(io).?.device);
    // The time that another device took does not count.
    expect(io, "F:", .{});
    try std.testing.expectEqual(null, overdue(io));
    done(io);
    try std.testing.expectEqual(null, overdue(io));
}

test "only a write gets more time for its size" {
    const io = std.testing.io;
    defer done(io);
    expect(io, "E:", .{});
    const plain = current.?.deadline;
    expect(io, "E:", .{ .bytes = 100 * slowest_copy });
    try std.testing.expect(current.?.deadline >= plain + 100 * std.time.ns_per_s);
}
