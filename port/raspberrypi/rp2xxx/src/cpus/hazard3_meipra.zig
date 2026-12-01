//! Field addressing for Hazard3's `meipra` external interrupt priority array.
//!
//! RP2350 datasheet, section 3.8.9 (Table 430, MEIPRA): each access selects a 16-bit `window`
//! with `index` (bits 4:0), and the window holds four 4-bit priority values. Section 3.8.6.1.4:
//! one four-bit field per interrupt. IRQ `num` is therefore field `num % 4` of window `num / 4`,
//! as in pico-sdk's `irq_set_priority` (`hardware_irq/irq.c`).

const std = @import("std");

pub const Field = struct {
    /// Value for `meipra.index`.
    index: u5,
    /// Bit offset of this IRQ's priority inside `meipra.window`.
    shift: u4,

    /// Bits of `meipra.window` that hold this IRQ's priority.
    pub fn mask(f: Field) u16 {
        return @as(u16, 0xf) << f.shift;
    }
};

pub fn field(num: u7) Field {
    return .{
        .index = @intCast(num >> 2),
        .shift = @as(u4, @intCast(num & 0x3)) * 4,
    };
}

test "each IRQ owns its own four bits of the window" {
    // Model of the CSR array: `index` selects one of 32 windows of four 4-bit fields.
    var windows: [32]u16 = @splat(0);

    // Write the clear-then-set sequence `set_priority` issues, for every IRQ.
    for (0..128) |n| {
        const num: u7 = @intCast(n);
        const f = field(num);
        const priority: u16 = @intCast(n % 16);
        windows[f.index] &= ~f.mask();
        windows[f.index] |= priority << f.shift;
    }

    // Every IRQ reads back its own value: no two IRQs share a field.
    for (0..128) |n| {
        const num: u7 = @intCast(n);
        const f = field(num);
        try std.testing.expectEqual(@as(u16, @intCast(n % 16)), (windows[f.index] & f.mask()) >> f.shift);
    }
}

test "field matches index num / 4 and shift 4 * (num % 4)" {
    for (0..128) |n| {
        const f = field(@intCast(n));
        try std.testing.expectEqual(n / 4, f.index);
        try std.testing.expectEqual(4 * (n % 4), f.shift);
    }
}
