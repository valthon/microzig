//! Why the chip last reset, and how to reset it. "DS" is DS40001882L.
const microzig = @import("microzig");

pub const Cause = enum {
    power_on,
    /// The supply of the core was too low.
    brown_out_core,
    /// VDDANA was below the level of its brown-out detector.
    brown_out_supply,
    /// The reset pin.
    external,
    watchdog,
    /// `request`, a debugger, or `hal.watchdog.reset` while the watchdog is off.
    system_request,
};

/// Of the latest reset. It stays until the next one, also through a bootloader that jumps to the image.
/// Null if the chip gives no cause that the data sheet names.
pub fn cause() ?Cause {
    return decode(microzig.chip.peripherals.PM.RCAUSE.raw);
}

/// Resets everything but the RTC, the 32 kHz oscillators, an always-on watchdog and locked generic clocks (DS Table 16-2).
pub fn request() noreturn {
    // ARM DDI 0419E B3.2.6. The barrier completes the memory writes before the reset.
    microzig.cpu.dsb();
    microzig.cpu.peripherals.scb.AIRCR.write(.{
        .VECTCLRACTIVE = 0,
        .SYSRESETREQ = 1,
        .ENDIANNESS = 0,
        .VECTKEY = 0x05fa,
    });
    microzig.cpu.dsb();
    while (true) {}
}

/// `RCAUSE`, DS 16.8.14. A power-on can also set the flag of a brown-out detector, so the lowest bit counts.
fn decode(raw: u8) ?Cause {
    const named = raw & 0b0111_0111;
    if (named == 0) return null;
    return switch (@ctz(named)) {
        0 => .power_on,
        1 => .brown_out_core,
        2 => .brown_out_supply,
        4 => .external,
        5 => .watchdog,
        6 => .system_request,
        else => unreachable,
    };
}

test "each flag of the register is one cause" {
    const expect = @import("std").testing.expectEqual;
    try expect(Cause.power_on, decode(0x01));
    try expect(Cause.brown_out_core, decode(0x02));
    try expect(Cause.brown_out_supply, decode(0x04));
    try expect(Cause.external, decode(0x10));
    try expect(Cause.watchdog, decode(0x20));
    try expect(Cause.system_request, decode(0x40));
    try expect(Cause.power_on, decode(0x05));
    try expect(null, decode(0));
    try expect(null, decode(0x88));
}
