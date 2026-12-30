const std = @import("std");

pub fn Inbox(comptime Packet: type, comptime capacity: usize) type {
    return struct {
        const Self = @This();

        pub const Work = union(enum) { packet: *const Packet, stop };

        packets: [capacity]Packet = undefined,
        head: usize = 0,
        count: usize = 0,
        stop_place: ?usize = null,

        // Callers serialize all access, including setting flags and queuing packets.
        pub fn tail(self: *Self) ?*Packet {
            if (self.count == capacity) return null;
            return &self.packets[(self.head + self.count) % capacity];
        }

        pub fn commit(self: *Self) void {
            self.count += 1;
        }

        pub fn stop(self: *Self) void {
            if (self.stop_place != null) return;
            self.stop_place = self.count;
        }

        // The sole consumer keeps the head counted across unlocked delivery.
        pub fn next(self: *Self) ?Work {
            if (self.stop_place == 0) {
                self.stop_place = null;
                return .stop;
            }
            if (self.count == 0) return null;
            return .{ .packet = &self.packets[self.head] };
        }

        pub fn release(self: *Self) void {
            self.head = (self.head + 1) % capacity;
            self.count -= 1;
            if (self.stop_place) |*place| place.* -= 1;
        }
    };
}

test "full inbox preserves ownership and the original flag position" {
    var inbox: Inbox(u8, 2) = .{};
    inbox.tail().?.* = 1;
    inbox.commit();
    inbox.tail().?.* = 2;
    inbox.commit();
    inbox.stop();
    try std.testing.expect(inbox.tail() == null);
    try std.testing.expectEqual(@as(u8, 1), inbox.next().?.packet.*);
    inbox.release();
    inbox.tail().?.* = 4;
    inbox.commit();
    inbox.stop();
    try std.testing.expectEqual(@as(u8, 2), inbox.next().?.packet.*);
    inbox.release();
    try std.testing.expectEqualDeep(@as(Inbox(u8, 2).Work, .stop), inbox.next().?);
    try std.testing.expectEqual(@as(u8, 4), inbox.next().?.packet.*);
    inbox.release();
    try std.testing.expectEqual(null, inbox.next());
}

test "stop requested during delivery precedes every later arrival" {
    var inbox: Inbox(u8, 2) = .{};
    inbox.tail().?.* = 1;
    inbox.commit();
    const borrowed = inbox.next().?.packet;
    inbox.stop();
    inbox.tail().?.* = 2;
    inbox.commit();
    inbox.stop();
    try std.testing.expect(inbox.tail() == null);
    try std.testing.expectEqual(1, borrowed.*);
    inbox.release();
    try std.testing.expect(inbox.next().? == .stop);
    try std.testing.expectEqual(2, inbox.next().?.packet.*);
    inbox.release();
    try std.testing.expect(inbox.next() == null);
}
