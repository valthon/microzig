//! Backup data registers that the watchdog and RTC self-tests keep across
//! resets. The CH32V203x6 has ten (RM V2.5 Chapter 4 and the BKP_DATAR1..10 register table; backup.count).
//! The two images share a progress register.
//! Each image invalidates the other's pending report when it boots, so the
//! shared register only ever belongs to one report.

const std = @import("std");

pub const wdg_marker: u6 = 1;
pub const rtc_marker: u6 = 5;
pub const shared_progress: u6 = 9;

pub const Owner = enum { wdg, rtc };

/// Drop the other image's pending report. `store` provides
/// `write(index: u6, value: u16) !void`.
pub fn claim(owner: Owner, store: anytype) !void {
    try store.write(switch (owner) {
        .wdg => rtc_marker,
        .rtc => wdg_marker,
    }, 0);
}

const Fake = struct {
    regs: [11]u16 = @splat(0),

    fn write(self: *Fake, index: u6, value: u16) !void {
        self.regs[index] = value;
    }
};

test "each self-test image invalidates the other's pending report" {
    // A watchdog report was interrupted after its first line, then the RTC
    // image booted and retained its own snapshot flags in the shared register.
    var store: Fake = .{};
    store.regs[wdg_marker] = 0x5744;
    store.regs[shared_progress] = 1;
    try claim(.rtc, &store);
    try std.testing.expectEqual(@as(u16, 0), store.regs[wdg_marker]);

    // The reverse: an RTC report was pending when the watchdog image booted.
    store = .{};
    store.regs[rtc_marker] = 0x5255;
    store.regs[shared_progress] = 3;
    try claim(.wdg, &store);
    try std.testing.expectEqual(@as(u16, 0), store.regs[rtc_marker]);
}
