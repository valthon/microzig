const std = @import("std");

/// Write and flush within one configuration lifetime. A deadline is optional.
pub fn write(device: anytype, controller: anytype, bytes: []const u8, comptime now_us: ?fn () u64, deadline_us: u64) void {
    const generation = device.get_configuration_generation();
    var tx = bytes;
    while (now_us == null or now_us.?() < deadline_us) {
        const drivers = controller.drivers() orelse return;
        const serial = &drivers.serial;
        if (tx.len != 0) {
            tx = tx[serial.write(tx)..];
        } else if (serial.flush()) {
            return;
        }
        device.poll(controller);
        if (device.get_configuration_generation() != generation) return;
    }
}

test "a CDC write stops if polling reselects or clears the configuration" {
    const Fake = struct {
        const Event = enum { complete, reselect, reset };
        const Serial = struct {
            writes: usize = 0,
            flushes: usize = 0,

            fn write(self: *@This(), data: []const u8) usize {
                self.writes += 1;
                return @min(1, data.len);
            }

            fn flush(self: *@This()) bool {
                self.flushes += 1;
                return self.flushes > 1;
            }
        };
        const Drivers = struct { serial: Serial = .{} };

        runtime: Drivers = .{},
        configured: bool = true,
        generation: u32 = 0,
        event: Event,
        event_poll: usize = 1,
        polls: usize = 0,

        fn drivers(self: *@This()) ?*Drivers {
            return if (self.configured) &self.runtime else null;
        }

        fn get_configuration_generation(self: *@This()) u32 {
            return self.generation;
        }

        fn poll(self: *@This(), _: *@This()) void {
            self.polls += 1;
            if (self.polls != self.event_poll) return;
            switch (self.event) {
                .complete => {},
                .reselect => {
                    self.generation += 1;
                    self.runtime = .{};
                },
                .reset => {
                    self.generation += 1;
                    self.configured = false;
                },
            }
        }
    };
    var reselect: Fake = .{ .event = .reselect };
    write(&reselect, &reselect, "abc", null, 0);
    try std.testing.expectEqual(1, reselect.polls);
    try std.testing.expectEqual(0, reselect.runtime.serial.writes);
    try std.testing.expectEqual(0, reselect.runtime.serial.flushes);

    // Poll once after buffering the byte, then again when flush reports busy.
    // The replacement occupies the same address.
    var flush_reselect: Fake = .{ .event = .reselect, .event_poll = 2 };
    write(&flush_reselect, &flush_reselect, "a", null, 0);
    try std.testing.expectEqual(0, flush_reselect.runtime.serial.flushes);
    try std.testing.expectEqual(2, flush_reselect.polls);

    var reset: Fake = .{ .event = .reset };
    write(&reset, &reset, "a", null, 0);
    try std.testing.expectEqual(1, reset.runtime.serial.writes);
    try std.testing.expectEqual(0, reset.runtime.serial.flushes);

    var complete: Fake = .{ .event = .complete };
    write(&complete, &complete, "abc", null, 0);
    try std.testing.expectEqual(3, complete.runtime.serial.writes);
    try std.testing.expectEqual(2, complete.runtime.serial.flushes);
    try std.testing.expectEqual(4, complete.polls);
}
