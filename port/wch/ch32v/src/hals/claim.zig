const microzig = @import("microzig");

/// Keep one claim per physical peripheral. Release only after teardown or
/// after unwinding a failed init, once the peripheral can be claimed again.
pub const Claim = struct {
    claimed: bool = false,

    pub fn acquire(self: *Claim) error{Busy}!void {
        const cs = microzig.interrupt.enter_critical_section();
        defer cs.leave();

        if (self.claimed) return error.Busy;
        self.claimed = true;
    }

    pub fn release(self: *Claim) void {
        const cs = microzig.interrupt.enter_critical_section();
        defer cs.leave();

        self.claimed = false;
    }
};

test "second claim is busy until release and preserves interrupt state" {
    const testing = @import("std").testing;
    var claim: Claim = .{};
    var other: Claim = .{};

    try claim.acquire();
    try testing.expect(microzig.interrupt.enabled);
    try other.acquire();

    {
        const cs = microzig.interrupt.enter_critical_section();
        defer cs.leave();

        try testing.expectError(error.Busy, claim.acquire());
        claim.release();
        try claim.acquire();
        try testing.expect(!microzig.interrupt.enabled);
    }

    try testing.expectError(error.Busy, other.acquire());
    try testing.expect(microzig.interrupt.enabled);
}
