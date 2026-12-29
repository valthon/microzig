//! How often the IEEE 802.15.4 interrupt runs and how long it takes, for an
//! image that opts in with `pub const esp_ieee802154_irq_load = true;` in its
//! root module. Other images hold no counters and read none.
const std = @import("std");
const builtin = @import("builtin");
const root = @import("root");

pub const enabled = !builtin.is_test and @hasDecl(root, "esp_ieee802154_irq_load") and root.esp_ieee802154_irq_load;

/// What one interrupt served.
pub const Class = enum(u8) {
    /// The arbiter took the RF from a receiver.
    rx_break,
    /// The compare of an RX break hold, which starts RX again.
    hold_end,
    other,
};

/// The driver state that tells the classes apart, read before and after the service.
pub const Mark = struct {
    /// RX coexistence breaks latched so far.
    breaks: u32,
    /// The generation of a running RX break hold.
    hold: ?u32,
};

/// A break that arrives with the end of a hold starts the next hold, so it is a break.
pub fn classify(before: Mark, after: Mark) Class {
    if (after.breaks != before.breaks) return .rx_break;
    if (before.hold != null and after.hold == null) return .hold_end;
    return .other;
}

pub const Span = struct {
    count: u32 = 0,
    max_cycles: u32 = 0,
    total_cycles: u64 = 0,

    pub fn add(self: *Span, cycles: u32) linksection(".iram1.esp154") void {
        self.count +%= 1;
        self.max_cycles = @max(self.max_cycles, cycles);
        self.total_cycles +%= cycles;
    }
};

/// CPU cycles from the driver's interrupt entry to its exit. The trap entry
/// and exit around it are not in them.
pub const Load = struct {
    spans: [@typeInfo(Class).@"enum".field_names.len]Span = @splat(.{}),

    pub fn span(self: *const Load, class: Class) Span {
        return self.spans[@backingInt(class)];
    }

    pub fn total_cycles(self: *const Load) u64 {
        var sum: u64 = 0;
        for (self.spans) |entry| sum += entry.total_cycles;
        return sum;
    }
};

test "irq_load/classify" {
    const expect = std.testing.expectEqual;
    const idle: Mark = .{ .breaks = 4, .hold = null };
    try expect(Class.other, classify(idle, idle));
    // With and without a hold after the break.
    try expect(Class.rx_break, classify(idle, .{ .breaks = 5, .hold = 1 }));
    try expect(Class.rx_break, classify(idle, .{ .breaks = 5, .hold = null }));
    try expect(Class.hold_end, classify(.{ .breaks = 5, .hold = 1 }, .{ .breaks = 5, .hold = null }));
    // RX broke again in the service that ended the hold.
    try expect(Class.rx_break, classify(.{ .breaks = 5, .hold = 1 }, .{ .breaks = 6, .hold = 2 }));
    // Another interrupt during a hold.
    try expect(Class.other, classify(.{ .breaks = 5, .hold = 1 }, .{ .breaks = 5, .hold = 1 }));
}

test "irq_load/spans" {
    var load: Load = .{};
    load.spans[@backingInt(Class.rx_break)].add(300);
    load.spans[@backingInt(Class.rx_break)].add(500);
    load.spans[@backingInt(Class.other)].add(100);
    try std.testing.expectEqual(Span{ .count = 2, .max_cycles = 500, .total_cycles = 800 }, load.span(.rx_break));
    try std.testing.expectEqual(@as(u64, 900), load.total_cycles());
}
