//! Bench-only ledger. The host sees only the IDs covered by confirmed reports.
pub const sequence_count = 160;
pub const Bitmap = [sequence_count / 8]u8;
const empty: Bitmap = @splat(0);

pub const Ledger = struct {
    pending: Bitmap = empty,
    reported: Bitmap = empty,
    confirmed: Bitmap = empty,

    pub fn drop(self: *Ledger, sequence: u8) void {
        if (sequence == 0) return;
        const index = sequence - 1;
        self.pending[index / 8] |= @as(u8, 1) << @as(u3, @truncate(index));
    }

    pub fn begin_report(self: *Ledger) void {
        self.reported = self.pending;
    }

    pub fn confirm_report(self: *Ledger) void {
        for (&self.confirmed, &self.pending, self.reported) |*confirmed, *pending, reported| {
            confirmed.* |= reported;
            pending.* &= ~reported;
        }
        self.reported = empty;
    }
};

test "retry covers the same identities and confirmation preserves later drops" {
    const testing = @import("std").testing;
    var ledger: Ledger = .{};
    ledger.drop(1);
    ledger.drop(160);
    ledger.begin_report();
    // First report was consumed but a reset prevented device confirmation.
    try testing.expectEqual(empty, ledger.confirmed);
    ledger.begin_report();
    ledger.drop(3);
    ledger.confirm_report();
    try testing.expectEqual(@as(u8, 1), ledger.confirmed[0]);
    try testing.expectEqual(@as(u8, 0x80), ledger.confirmed[19]);
    try testing.expectEqual(@as(u8, 4), ledger.pending[0]);
    ledger.begin_report();
    ledger.confirm_report();
    try testing.expectEqual(@as(u8, 5), ledger.confirmed[0]);
    try testing.expectEqual(empty, ledger.pending);
}
