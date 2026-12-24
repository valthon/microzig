const std = @import("std");

/// One configuration of the device and one CDC terminal session within it. Text that belongs to
/// an identity is never sent under another: callers capture it when an operation (a command, a
/// batch, a report copy) starts and carry it through every write of that operation.
pub const Identity = struct {
    configuration: u32,
    session: u32,

    pub fn eql(a: ?Identity, b: ?Identity) bool {
        const x = a orelse return b == null;
        const y = b orelse return false;
        return x.configuration == y.configuration and x.session == y.session;
    }
};

/// The current identity of the controller's `serial` CDC function, or null without a
/// configuration. It changes only while the device is polled.
pub fn identity(controller: anytype) ?Identity {
    const drivers = controller.drivers() orelse return null;
    return .{
        .configuration = controller.get_configuration_generation(),
        .session = drivers.serial.session().generation,
    };
}

/// The CDC runtime, while `owner` is still the current identity.
pub fn serial_for(controller: anytype, owner: Identity) ?@TypeOf(&controller.drivers().?.serial) {
    if (!Identity.eql(identity(controller), owner)) return null;
    return &controller.drivers().?.serial;
}

/// Write and flush under `owner`. A deadline is optional. Returns false, with the rest
/// dropped, once `owner` is no longer current.
pub fn write(device: anytype, controller: anytype, owner: Identity, bytes: []const u8, comptime now_us: ?fn () u64, deadline_us: u64) bool {
    var tx = bytes;
    while (now_us == null or now_us.?() < deadline_us) {
        if (!Identity.eql(identity(controller), owner)) return false;
        const serial = &controller.drivers().?.serial;
        if (tx.len != 0) {
            tx = tx[serial.write(tx)..];
        } else if (serial.flush()) {
            return true;
        }
        device.poll(controller);
    }
    return Identity.eql(identity(controller), owner);
}

test "a CDC write stops if polling reselects or clears the configuration or reopens the terminal" {
    const Fake = struct {
        const Event = enum { complete, reselect, reset, reopen };
        const Serial = struct {
            writes: usize = 0,
            flushes: usize = 0,
            generation: u32 = 0,

            fn session(self: *const @This()) struct { generation: u32 } {
                return .{ .generation = self.generation };
            }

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
                .reopen => self.runtime.serial.generation += 1,
            }
        }
    };
    const initial: Identity = .{ .configuration = 0, .session = 0 };
    var reselect: Fake = .{ .event = .reselect };
    _ = write(&reselect, &reselect, initial, "abc", null, 0);
    try std.testing.expectEqual(1, reselect.polls);
    try std.testing.expectEqual(0, reselect.runtime.serial.writes);
    try std.testing.expectEqual(0, reselect.runtime.serial.flushes);

    // Poll once after buffering the byte, then again when flush reports busy.
    // The replacement occupies the same address.
    var flush_reselect: Fake = .{ .event = .reselect, .event_poll = 2 };
    _ = write(&flush_reselect, &flush_reselect, initial, "a", null, 0);
    try std.testing.expectEqual(0, flush_reselect.runtime.serial.flushes);
    try std.testing.expectEqual(2, flush_reselect.polls);

    var reset: Fake = .{ .event = .reset };
    _ = write(&reset, &reset, initial, "a", null, 0);
    try std.testing.expectEqual(1, reset.runtime.serial.writes);
    try std.testing.expectEqual(0, reset.runtime.serial.flushes);

    // A DTR edge keeps the configuration and starts another terminal session.
    var reopen: Fake = .{ .event = .reopen };
    try std.testing.expect(!write(&reopen, &reopen, initial, "abc", null, 0));
    try std.testing.expect(serial_for(&reopen, initial) == null);
    try std.testing.expect(serial_for(&reopen, identity(&reopen).?) != null);
    try std.testing.expectEqual(1, reopen.runtime.serial.writes);
    try std.testing.expectEqual(0, reopen.runtime.serial.flushes);

    var complete: Fake = .{ .event = .complete };
    try std.testing.expect(write(&complete, &complete, initial, "abc", null, 0));
    try std.testing.expectEqual(3, complete.runtime.serial.writes);
    try std.testing.expectEqual(2, complete.runtime.serial.flushes);
    try std.testing.expectEqual(4, complete.polls);
}
