//! Field positions in Hazard3's windowed external-interrupt CSR arrays on the RP2350.
//!
//! Hazard3 keeps per-IRQ enable, pending, force and priority state in arrays that software reaches
//! through a 16-bit `window` in the upper half of a CSR, selected by the write-only `index` field
//! of the same CSR access (RP2350 datasheet, 3.8.6.1.1 "Array CSRs").
//!
//! - `MEIEA`, `MEIPA` and `MEIFA` hold one bit per IRQ, so a window covers 16 IRQs; `index` is
//!   bits 4:0 (RP2350 datasheet, 3.8.6.1.2 and the RVCSR register tables).
//! - `MEIPRA` holds a 4-bit priority per IRQ, four to a window; `index` is bits 4:0 (RP2350
//!   datasheet, Table 430), so priorities are addressable for IRQs 0 to 127.
//!
//! The RP2350 has 52 IRQ lines (RP2350 datasheet, 3.8.6.1.2). The pico-sdk computes the same
//! positions in `irq_set_priority` and `irq_get_priority` (src/rp2_common/hardware_irq/irq.c,
//! 2.3.1): window `num / 4`, shift `4 * (num % 4)`.

const std = @import("std");

/// The location of one IRQ's bit in `MEIEA`, `MEIPA` or `MEIFA`.
pub const Bit = struct {
    index: u5,
    mask: u16,
};

/// The location of one IRQ's 4-bit field in `MEIPRA`.
pub const PriorityField = struct {
    index: u5,
    shift: u4,

    pub fn mask(field: PriorityField) u16 {
        return @as(u16, 0xf) << field.shift;
    }
};

pub fn bit(num: u9) Bit {
    return .{
        .index = @intCast(num / 16),
        .mask = @as(u16, 1) << @as(u4, @intCast(num % 16)),
    };
}

pub fn priority_field(num: u7) PriorityField {
    return .{
        .index = @intCast(num / 4),
        .shift = @intCast(4 * (num % 4)),
    };
}

test "bit selects the 16-IRQ window and the bit within it" {
    try std.testing.expectEqual(Bit{ .index = 0, .mask = 0x0001 }, bit(0));
    try std.testing.expectEqual(Bit{ .index = 0, .mask = 0x8000 }, bit(15));
    try std.testing.expectEqual(Bit{ .index = 1, .mask = 0x0001 }, bit(16));
    try std.testing.expectEqual(Bit{ .index = 3, .mask = 0x0008 }, bit(51));
    try std.testing.expectEqual(Bit{ .index = 31, .mask = 0x8000 }, bit(511));
}

test "priority_field selects the 4-IRQ window and the nibble within it" {
    for (0..128) |n| {
        const field = priority_field(@intCast(n));
        try std.testing.expectEqual(n / 4, field.index);
        try std.testing.expectEqual(4 * (n % 4), field.shift);
    }
    try std.testing.expectEqual(PriorityField{ .index = 12, .shift = 12 }, priority_field(51));
    try std.testing.expectEqual(@as(u16, 0xf000), priority_field(51).mask());
}

test "clear-then-set gives every IRQ its own priority field" {
    // A model of MEIPRA: 32 windows of four 4-bit fields, driven with the clear and set
    // accesses `set_priority` issues.
    var windows: [32]u16 = @splat(0);
    for (0..128) |n| {
        const field = priority_field(@intCast(n));
        windows[field.index] &= ~field.mask();
        windows[field.index] |= @as(u16, @intCast(n % 16)) << field.shift;
    }
    for (0..128) |n| {
        const field = priority_field(@intCast(n));
        try std.testing.expectEqual(@as(u16, @intCast(n % 16)), (windows[field.index] & field.mask()) >> field.shift);
    }
}
