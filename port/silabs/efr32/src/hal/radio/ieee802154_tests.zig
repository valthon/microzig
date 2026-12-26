//! The driver against the simulated RAIL.
const std = @import("std");
const drivers = @import("radio_drivers");
const fake = @import("ieee802154_fake_rail.zig");
const scenarios = @import("ieee802154_scenarios.zig");
const Interface = drivers.base.IEEE802154_Radio;

const Driver = @import("ieee802154.zig").Radio(drivers, fake.calls, true, .{});

/// The driver after a chip reset.
const Fresh = struct {
    driver: Driver,

    pub fn init(self: *Fresh) !void {
        Driver.chip = .{};
        try self.driver.init();
    }

    pub fn ieee802154_radio(self: *Fresh) Interface {
        return self.driver.ieee802154_radio();
    }

    pub fn deinit(self: *Fresh) void {
        self.driver.deinit() catch {};
    }
};

test "the driver keeps every scenario" {
    scenarios.run_all(Fresh) catch |failure| {
        std.debug.print("{t}: {s}\n", .{ failure, fake.violation() orelse "no rule of RAIL was broken" });
        return failure;
    };
}

const unicast: []const u8 = &[_]u8{ 0x61, 0x98, 9, 0x34, 0x12, 1, 0, 2, 0 } ++ @as([55]u8, @splat(0x55));
const own: []const u8 = &[_]u8{ 0x61, 0x98, 77, 0x34, 0x12, 2, 0, 1, 0 } ++ @as([20]u8, @splat(0x33));

fn start(fresh: *Fresh) !Interface {
    fake.reset();
    try fresh.init();
    const radio = fresh.ieee802154_radio();
    radio.set_pan_id(0x1234);
    radio.set_short_address(1);
    try radio.enable();
    return radio;
}

test "what a fault ends has no time" {
    var fresh: Fresh = undefined;
    const radio = try start(&fresh);
    try radio.receive(11);
    // The frame is copied, and its ACK has not started.
    const frame: fake.PeerFrame = .{ .bytes = unicast, .channel = 11, .sfd_end = fake.now() + 1_000 };
    fake.hear(frame);
    fake.run_until(frame.end() + 100);
    try std.testing.expectEqual(.acking, fresh.driver.staged.part);
    fake.controls.assert_at = fake.now();
    fake.run_for(10);
    try std.testing.expectEqual(Interface.FaultReason.radio_reset, radio.poll().?.fault.reason);
    try std.testing.expectEqual(null, radio.poll().?.rx.timestamp_us);

    const again = try start(&fresh);
    try again.transmit(&.{ .bytes = own, .channel = 11 });
    while (fresh.driver.phase != .tx or fresh.driver.tx.preamble == null) fake.run_for(10);
    fake.run_for(300);
    fake.controls.assert_at = fake.now();
    fake.run_for(10);
    try std.testing.expectEqual(Interface.FaultReason.radio_reset, again.poll().?.fault.reason);
    try std.testing.expectEqual(null, again.poll().?.tx_started.timestamp_us);
    const done = again.poll().?.tx_done;
    try std.testing.expectEqual(Interface.TxStatus.failed, done.status);
    try std.testing.expectEqual(null, done.timestamp_us);
    try fake.check();
}
