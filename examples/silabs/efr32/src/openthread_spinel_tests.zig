//! Run the module's session model against the enhanced MG24 radio.
const drivers = @import("drivers");
const simulated = @import("simulated_radio");
const fake = simulated.fake;
const Interface = drivers.base.IEEE802154_Radio;
pub const Radio = simulated.ieee802154.Radio(drivers, fake.calls, true, .{});

test "EFR32 Spinel fault and session traces" {
    try @import("traces").session_traces(.EFR32, @This());
}

pub const SpinelFixture = struct {
    pub const coexistence = false;
    pub const receive = Radio.receive_after_exchange;
    pub const recover = Radio.recover_fault_receive;
    radio: Radio,
    var admission = false;
    var probes: u8 = 0;

    pub fn init(self: *SpinelFixture) !void {
        fake.reset();
        Radio.chip = .{};
        admission = false;
        probes = 0;
        try self.radio.init();
    }

    pub fn release(_: *SpinelFixture) void {
        fake.check() catch @panic(fake.violation().?);
        Radio.chip = .{};
    }

    pub fn fault(_: *SpinelFixture) void {
        quarantine();
    }

    fn quarantine() void {
        fake.controls.assert_at = fake.now() + 1;
        fake.run_for(2);
    }

    pub fn fault_on_next_admission(_: *SpinelFixture) void {
        admission = true;
    }

    pub fn fault_on_third_probe(_: *SpinelFixture) void {
        probes = 3;
    }

    pub fn is_quarantined(ptr: *anyopaque) bool {
        if (probes != 0) {
            probes -= 1;
            if (probes == 0) quarantine();
        }
        return Radio.is_quarantined(ptr);
    }

    fn admit() Interface.Error!void {
        if (!admission) return;
        admission = false;
        quarantine();
        return error.Aborted;
    }

    pub fn scan(ptr: *anyopaque, channel: u8, duration: u32) Interface.Error!void {
        try admit();
        const radio: *Radio = @ptrCast(@alignCast(ptr));
        try radio.ieee802154_radio().energy_scan(channel, duration);
    }

    pub fn transmit(ptr: *anyopaque, tx: *const Interface.TxRequest, poll: bool) Interface.Error!void {
        try admit();
        try Radio.transmit_with_poll_response(ptr, tx, poll);
    }

    pub fn physical_channel(self: *SpinelFixture) ?u8 {
        return switch (self.radio.phase) {
            // The receiver serves the operation.
            .csma, .tx_cca, .armed, .tx, .ack_wait, .ed, .cca => null,
            // RAIL has asserted, and nothing can stop the radio before a reset.
            .quarantined => null,
            else => fake.receiving_channel(),
        };
    }

    pub fn tx_starts(_: *SpinelFixture) usize {
        return fake.air().len;
    }

    pub fn busy_cca(_: *SpinelFixture) !void {
        fake.deliver(.{ .tx_channel_busy = true }, null);
        try fake.check();
    }

    pub fn finish_scan(_: *SpinelFixture) !void {
        fake.run_for(2000);
        try fake.check();
    }

    // The MG24 has no timeslot arbiter in this image.
    pub fn requests(self: *SpinelFixture) usize {
        return @intFromBool(self.physical_channel() != null);
    }
    pub fn grant(_: *SpinelFixture) void {}
    pub fn lose_grant(_: *SpinelFixture) void {}
    pub const grant_for_tx = grant;
    pub fn abort_tx_at_margin(_: *SpinelFixture) !void {
        return error.NoTimeslots;
    }
};
