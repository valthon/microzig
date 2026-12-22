//! Interrupt priority fields for ARMv6-M, whose NVIC_IPRn registers accept only word accesses
//! (ARM DDI 0419 B3.4). Each word holds the priority bytes of four interrupts.

/// NVIC_IPR0 to NVIC_IPR7, for the 32 external interrupts of ARMv6-M.
pub const Registers = [8]u32;

/// Replace one interrupt's priority byte. The caller prevents other writers of the same word.
pub fn set(registers: *volatile Registers, num: u5, priority: u8) void {
    const word = &registers[num / 4];
    word.* = (word.* & ~(@as(u32, 0xff) << shift(num))) | (@as(u32, priority) << shift(num));
}

pub fn get(registers: *const volatile Registers, num: u5) u8 {
    return @truncate(registers[num / 4] >> shift(num));
}

fn shift(num: u5) u5 {
    return (num % 4) * 8;
}

test "each interrupt owns one byte of the little-endian priority words" {
    const std = @import("std");
    for (0..32) |num| {
        var registers: Registers = @splat(0xc0c0_c0c0);
        set(&registers, @intCast(num), 0x40);

        var expected: [32]u8 = @splat(0xc0);
        expected[num] = 0x40;
        for (registers, 0..) |word, i|
            try std.testing.expectEqual(std.mem.readInt(u32, expected[i * 4 ..][0..4], .little), word);
        for (expected, 0..) |priority, i|
            try std.testing.expectEqual(priority, get(&registers, @intCast(i)));
    }
}
