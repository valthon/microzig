const std = @import("std");

pub const Result = enum(u8) { pending, success, failed };
pub const wait_us = 10_000_000;

pub fn wait(result: Result, now: u64, deadline: u64) bool {
    return result == .pending and now < deadline;
}

/// Waits until the station task has started the Wi-Fi driver. That task hands `Wifi.init` to the
/// task that owns the 802.15.4 radio, which has 10 ms to take it: the owner has to serve the radio here.
pub fn wait_for_driver(io: anytype) !void {
    const deadline = io.time_us() + wait_us;
    while (!try io.ready()) {
        if (io.time_us() >= deadline) return error.WifiStartTimeout;
        io.serve();
        io.sleep_ms(1);
    }
}

test "the radio's owner takes Wi-Fi init in time while it waits for the driver" {
    const Station = struct {
        now: u64 = 0,
        asks: bool = true,
        taken: bool = false,

        // Just after the radio was served.
        const asks_at = 1;

        fn time_us(self: *const @This()) u64 {
            return self.now;
        }
        fn ready(self: *const @This()) error{Timeout}!bool {
            if (self.asks and !self.taken and self.now >= asks_at + 10_000) return error.Timeout;
            return self.taken;
        }
        fn serve(self: *@This()) void {
            if (self.asks and self.now >= asks_at) self.taken = true;
        }
        fn sleep_ms(self: *@This(), ms: u32) void {
            self.now += (ms + 1) * 1000; // up to one tick more
        }
    };
    var station: Station = .{};
    try wait_for_driver(&station);
    var silent: Station = .{ .asks = false };
    try std.testing.expectError(error.WifiStartTimeout, wait_for_driver(&silent));
}

test "start Thread after success, failure, or ten seconds without an answer" {
    try std.testing.expect(!wait(.success, 1, wait_us));
    try std.testing.expect(!wait(.failed, 1, wait_us));
    try std.testing.expect(wait(.pending, wait_us - 1, wait_us));
    try std.testing.expect(!wait(.pending, wait_us, wait_us));
}
