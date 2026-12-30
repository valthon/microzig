const std = @import("std");

pub const grace_ms = 10_000;

pub const Record = struct {
    admin_up: bool = false,
    carrier_up: bool = false,
    lost_at: u64 = 0,
    losses: u64 = 0,
    epoch: u64 = 0,
    reset_loss: u64 = 0,

    pub fn open(self: Record) bool {
        return self.admin_up and self.carrier_up;
    }

    pub fn expired(self: Record, now: u64) bool {
        return self.losses != self.reset_loss and now -| self.lost_at >= grace_ms;
    }

    // Record the new state before the caller resets lwIP. Address events
    // from that reset can be delivered recursively.
    pub fn update(self: *Record, admin: ?bool, carrier: ?bool, now: u64) bool {
        const was_open = self.open();
        if (admin) |up| self.admin_up = up;
        if (carrier) |up| self.carrier_up = up;
        if (was_open and !self.open()) {
            self.lost_at = now;
            self.losses += 1;
        }
        return admin == false or (!was_open and self.open() and self.expired(now));
    }

    pub fn reset(self: *Record) void {
        self.epoch += 1;
        self.reset_loss = self.losses;
    }
};

test "backbone record agrees with replay of administrative and carrier events" {
    var random = std.Random.DefaultPrng.init(0x6ce6);
    const rng = random.random();
    for (0..200) |_| {
        var record: Record = .{};
        var now: u64 = 0;
        var admin = false;
        var carrier = false;
        var active = false;
        var loss: ?u64 = null;
        var resets: u64 = 0;
        var losses: u64 = 0;
        var remembered_frame: ?u64 = null;
        var expected_frame: ?u64 = null;
        for (0..128) |_| {
            now += rng.uintLessThan(u16, 20_000);
            const before = admin and carrier;
            const event = rng.uintLessThan(u8, 8);
            const a: ?bool = if (event < 2) event == 1 else null;
            const c: ?bool = if (event >= 2 and event < 4) event == 3 else null;
            if (a) |up| admin = up;
            if (c) |up| carrier = up;
            const after = admin and carrier;
            if (before and !after) {
                loss = now;
                losses += 1;
            }
            const overdue = if (loss) |at| now >= at + 10_000 else false;
            if (event == 4) active = true;
            if (event == 5) active = false;
            const reset = if (event < 4) record.update(a, c, now) else event == 6 and !record.open() and record.expired(now);
            const expected = if (event < 4) a == false or (!before and after and overdue) else event == 6 and !after and overdue;
            try std.testing.expectEqual(expected, reset);
            if (active and reset) {
                record.reset();
                loss = null;
                resets += 1;
                remembered_frame = null;
            }
            // A frame (event 7) can arrive before link up or between link
            // up and process. Only the latter reaches lwIP discovery.
            if (active and expected) expected_frame = null;
            if (event == 7) {
                if (after) expected_frame = now;
                if (record.open()) remembered_frame = now;
            }
            if (event == 6) try std.testing.expectEqual(expected_frame, remembered_frame);
            try std.testing.expectEqual(after, record.open());
            try std.testing.expectEqual(resets, record.epoch);
            try std.testing.expectEqual(losses, record.losses);
        }
    }
}
