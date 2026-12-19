//! Serialized updates of the RCC clock-gate and peripheral-reset registers.
//! Drivers and interrupt handlers share these registers, so every
//! read-modify-write runs inside a critical section and an update from an
//! interrupt cannot be lost between the read and the write.
const std = @import("std");
const microzig = @import("microzig");

const RCC = microzig.chip.peripherals.RCC;

/// The RCC gate and reset registers (CH32F/V20x_V30x_V31x RM §3.4).
pub const Register = enum { AHBPCENR, APB2PCENR, APB1PCENR, AHBRSTR, APB2PRSTR, APB1PRSTR };

/// Set each `.Field = value` of `fields` in one register.
pub fn modify(comptime register: Register, fields: anytype) void {
    const cs = microzig.interrupt.enter_critical_section();
    defer cs.leave();
    @field(RCC, @tagName(register)).modify(fields);
}

/// Set the bits of `mask`, leaving the other bits as they are.
pub fn set_bits(comptime register: Register, mask: u32) void {
    const cs = microzig.interrupt.enter_critical_section();
    defer cs.leave();
    const reg = &@field(RCC, @tagName(register));
    reg.write_raw(reg.raw | mask);
}

/// Assert and release one peripheral reset bit.
pub fn pulse_reset(comptime register: Register, comptime field: []const u8) void {
    const cs = microzig.interrupt.enter_critical_section();
    defer cs.leave();
    const reg = &@field(RCC, @tagName(register));
    reg.modify_one(field, 1);
    reg.modify_one(field, 0);
}

const testing = std.testing;

test "AHB RMW excludes an ISR enabling another AHB gate" {
    const ahb = &RCC.AHBPCENR;
    ahb.raw = 0;
    ahb.pending_isr = 1 << 0; // DMA1EN
    defer ahb.* = .{};

    modify(.AHBPCENR, .{ .SDIOEN = 1 });
    try testing.expectEqual(1 << 10, ahb.raw);
    ahb.service_pending_isr();
    try testing.expectEqual(1 << 0 | 1 << 10, ahb.raw);
}

test "APB2 RMW excludes an ISR enabling another APB2 gate" {
    const apb2 = &RCC.APB2PCENR;
    apb2.raw = 0;
    apb2.pending_isr = 1 << 0 | 1 << 2; // AFIOEN, IOPAEN
    defer apb2.* = .{};

    modify(.APB2PCENR, .{ .USART1EN = 1 });
    set_bits(.APB2PCENR, 1 << 4); // IOPCEN
    apb2.service_pending_isr();
    try testing.expectEqual(1 << 0 | 1 << 2 | 1 << 4 | 1 << 14, apb2.raw);
}

test "reset pulse runs in one critical section" {
    const reset = &RCC.APB2PRSTR;
    reset.* = .{};
    defer reset.* = .{};
    pulse_reset(.APB2PRSTR, "SPI1RST");
    try testing.expectEqual(0, reset.raw);
    try testing.expectEqual(1, reset.pulses);
    try testing.expectEqual(0, reset.unmasked_writes);
    try testing.expect(microzig.interrupt.enabled);
}
