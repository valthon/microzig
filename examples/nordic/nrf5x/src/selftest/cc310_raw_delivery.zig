const std = @import("std");

/// Count only records the host has acknowledged after saving them.
pub const Delivery = struct {
    count: usize = 0,

    pub fn ack(self: *Delivery, command: []const u8, accepted: bool) bool {
        if (!accepted or !std.mem.startsWith(u8, command, "ack ")) return false;
        const record = std.fmt.parseInt(usize, command["ack ".len..], 10) catch return false;
        if (record != self.count) return false;
        self.count += 1;
        return true;
    }
};

test "raw capture advances only on acknowledgment of the complete current record" {
    var delivery: Delivery = .{};
    try std.testing.expect(!delivery.ack("ack 0", false));
    try std.testing.expect(!delivery.ack("ack 1", true));
    // CDC accepted every byte and then DTR dropped. The same record is replayed.
    try std.testing.expectEqual(@as(usize, 0), delivery.count);
    try std.testing.expect(delivery.ack("ack 0", true));
    try std.testing.expect(!delivery.ack("ack 0", true));
    try std.testing.expectEqual(@as(usize, 1), delivery.count);
}

test {
    _ = @import("cc310_kat_checks.zig");
}
