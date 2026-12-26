//! The independent watchdog (IWDG). It runs from its own oscillator and nothing but a reset
//! stops it.

const std = @import("std");
const microzig = @import("microzig");
const IWDG = microzig.chip.peripherals.IWDG;
const RCC = microzig.chip.peripherals.RCC;
const PR = microzig.chip.types.peripherals.iwdg_v2.PR;

/// DS Table 64: the oscillator behind the watchdog runs between 29.5 and 34 kHz.
const fastest_hz = 34_000;

pub const Error = error{
    /// More than about 30 seconds.
    TimeoutTooLong,
};

/// Starts the watchdog. It resets the chip when `feed` stays away for at least `timeout_ms`. The
/// oscillator's spread adds up to about 15 %, and rounding a tick or two.
pub fn enable(timeout_ms: u32) Error!void {
    // The HAL leaves the oscillator's prescaler off, unless a bootloader had it on and a watchdog or RTC
    // already runs from it.
    const period = try plan(timeout_ms, if (RCC.CSR.read().LSIPRE == 1) 128 else 1);
    // RM 28.3.2 gives this order. Starting it also starts the oscillator, which the update
    // of the other registers waits for.
    IWDG.KR.write(.{ .KEY = .Start });
    // RM 28.4.4: a register ignores a write while its last one, by a bootloader here, is under way.
    while (IWDG.SR.raw != 0) {}
    IWDG.KR.write(.{ .KEY = .Enable });
    IWDG.PR.write(.{ .PR = period.prescaler });
    IWDG.RLR.write(.{ .RL = period.reload });
    while (IWDG.SR.raw != 0) {}
    // No window, which a bootloader may have set. This write feeds the watchdog as well.
    IWDG.WINR.write(.{ .WIN = 0xFFF });
    while (IWDG.SR.raw != 0) {}
    feed();
}

pub fn feed() void {
    IWDG.KR.write(.{ .KEY = .Reset });
}

const Period = struct { prescaler: PR, reload: u12 };

fn plan(timeout_ms: u32, lsi_divider: u32) Error!Period {
    const cycles = std.math.divCeil(u64, @as(u64, timeout_ms) * fastest_hz, 1000 * lsi_divider) catch unreachable;
    for ([_]PR{ .DivideBy4, .DivideBy8, .DivideBy16, .DivideBy32, .DivideBy64, .DivideBy128, .DivideBy256 }, 2..) |prescaler, shift| {
        const divider = @as(u64, 1) << @intCast(shift);
        const ticks = std.math.divCeil(u64, cycles, divider) catch unreachable;
        if (ticks <= 0xFFF) return .{ .prescaler = prescaler, .reload = @intCast(ticks) };
    }
    return error.TimeoutTooLong;
}

test "the watchdog never fires before the requested time" {
    const expectEqual = std.testing.expectEqual;
    try expectEqual(Period{ .prescaler = .DivideBy4, .reload = 9 }, try plan(1, 1));
    try expectEqual(Period{ .prescaler = .DivideBy16, .reload = 2125 }, try plan(1000, 1));
    try expectEqual(Period{ .prescaler = .DivideBy256, .reload = 3985 }, try plan(30_000, 1));
    try expectEqual(Period{ .prescaler = .DivideBy4, .reload = 67 }, try plan(1000, 128));
    try std.testing.expectError(error.TimeoutTooLong, plan(31_000, 1));
}
