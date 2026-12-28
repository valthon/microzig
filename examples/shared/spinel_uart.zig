//! HDLC framing for always-open Spinel UARTs.
const std = @import("std");

pub const Framing = struct {
    flags_due: u2 = 0,

    pub fn reset(self: *Framing) void {
        self.flags_due = 2;
    }

    pub fn receive(self: *Framing, buffer: []u8, ring: []const u8, head: *usize, len: *usize) usize {
        const marker = @min(@as(usize, self.flags_due), buffer.len);
        @memset(buffer[0..marker], 0x7e);
        self.flags_due -= @intCast(marker);
        var count: usize = 0;
        // Bound a foreground pass to one complete Spinel command. A literal
        // flag cannot occur in a frame body without HDLC escaping.
        for (buffer[marker..][0..@min(buffer.len - marker, len.*)]) |*byte| {
            byte.* = ring[head.*];
            head.* = (head.* + 1) % ring.len;
            count += 1;
            if (byte.* == 0x7e) break;
        }
        len.* -= count;
        return marker + count;
    }
};

test "resync spans short reads and stops at the first wire flag across wrap" {
    var framing: Framing = .{};
    framing.reset();
    var head: usize = 3;
    var len: usize = 4;
    const ring = "~b~a";
    var bytes: [8]u8 = undefined;
    try std.testing.expectEqual(1, framing.receive(bytes[0..1], ring, &head, &len));
    try std.testing.expectEqual('~', bytes[0]);
    try std.testing.expectEqualStrings("~a~", bytes[0..framing.receive(&bytes, ring, &head, &len)]);
    try std.testing.expectEqualStrings("b~", bytes[0..framing.receive(&bytes, ring, &head, &len)]);
}
