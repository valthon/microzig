//! How deep one call goes on the stack: fill the free stack below the caller, make the call, and look
//! for the deepest word that changed.
const std = @import("std");

/// The probe writes this much free stack below its caller.
pub const span = 6 * 1024;
/// Room for the frame of `fill` and what lies above it.
const margin = 256;
const pattern: u32 = 0x5aa5_c33c;

/// Bytes from the frame of the caller to the deepest word that the call wrote, or null if it is more
/// than `span`. Interrupts that ran on the same stack count, and so does the frame that makes the call.
/// It is not an upper bound: a frame can reach deeper with words that this run did not write, and
/// another path or an interrupt at another moment can go deeper.
pub noinline fn measure(context: anytype, comptime operation: anytype, depth: *?usize) !void {
    const top = std.mem.alignBackward(usize, @frameAddress(), @sizeOf(u32));
    fill(top);
    const result = @call(.never_inline, operation, .{context});
    depth.* = used(top);
    return result;
}

/// From the top down, so that a host system can grow the stack page by page. An interrupt here
/// leaves its words behind, and they count as used.
noinline fn fill(top: usize) void {
    var address = top - margin;
    while (address > top - span) {
        address -= @sizeOf(u32);
        @as(*volatile u32, @ptrFromInt(address)).* = pattern;
    }
}

fn used(top: usize) ?usize {
    var address = top - span;
    while (address < top - margin) : (address += @sizeOf(u32)) {
        if (@as(*const volatile u32, @ptrFromInt(address)).* != pattern)
            return if (address == top - span) null else top - address;
    }
    return margin;
}

/// Positive control: the probe has to find an array of a known size and must not report much more.
pub fn check() error{StackProbeFailed}!usize {
    const size = 1024;
    const Array = struct {
        fn touch(seen: *u8) error{}!void {
            var bytes: [size]u8 = undefined;
            const all: *volatile [size]u8 = &bytes;
            for (all, 0..) |*byte, i| byte.* = @truncate(i);
            for (all) |*byte| seen.* ^= byte.*;
        }

        fn nothing(_: *u8) error{}!void {}
    };
    var seen: u8 = 0;
    var empty: ?usize = null;
    var depth: ?usize = null;
    measure(&seen, Array.nothing, &empty) catch |err| switch (err) {};
    measure(&seen, Array.touch, &depth) catch |err| switch (err) {};
    const found = depth orelse return error.StackProbeFailed;
    if (found < size or found > size + 2 * margin or (empty orelse span) >= size) return error.StackProbeFailed;
    return found;
}

test "the depth of a known frame, and one beyond the span" {
    _ = try check();
    const Deep = struct {
        fn touch(_: void) error{}!void {
            var bytes: [span + 1024]u8 = undefined;
            const all: *volatile [bytes.len]u8 = &bytes;
            for (all) |*byte| byte.* = 0;
        }

        fn fail(_: void) error{Expected}!void {
            return error.Expected;
        }
    };
    var depth: ?usize = 0;
    try measure({}, Deep.touch, &depth);
    try std.testing.expectEqual(null, depth);
    try std.testing.expectError(error.Expected, measure({}, Deep.fail, &depth));
    try std.testing.expect(depth != null);
}
