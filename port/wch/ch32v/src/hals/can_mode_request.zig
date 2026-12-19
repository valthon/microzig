//! Deadline admission for the final masked CAN control-register write.

pub fn issue(expiry: ?u64, hclk_per_pclk1: u32, writer: anytype) error{Timeout}!void {
    // The final sequence is fixed assembly. Budget core branches and the
    // SysTick high-word read separately from the slower APB1 write.
    const write_budget = 32 + 8 * @as(u64, hclk_per_pclk1);
    const stop = if (expiry) |tick| tick -| write_budget else null;
    if (!writer.write_before(stop)) return error.Timeout;
}

test "can: expiry between the final sample and the APB write blocks the request" {
    const testing = @import("std").testing;
    const Fake = struct {
        tick: u64,
        written_at: ?u64 = null,

        fn write_before(self: *@This(), stop: ?u64) bool {
            if (stop) |limit| {
                if (self.tick >= limit) return false;
            }
            // Model the time between sampling SysTick and the APB write
            // reaching the controller, including a divided APB1 clock.
            self.tick += 44;
            self.written_at = self.tick;
            return true;
        }
    };

    var near: Fake = .{ .tick = 967 };
    const result = issue(1000, 4, &near);
    try testing.expectEqual(null, near.written_at);
    try testing.expectError(error.Timeout, result);

    var early: Fake = .{ .tick = 900 };
    try issue(1000, 4, &early);
    try testing.expectEqual(@as(?u64, 944), early.written_at);
}
