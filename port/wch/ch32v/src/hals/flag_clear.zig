//! Build the flag portion of a whole-register write from named masks.
//! The caller supplies any RW control bits required by the register.

/// Write zero to the target flags and one to the other RW0 flags.
pub fn rw0(flags: u32, clear: u32) u32 {
    return flags & ~clear;
}

/// Write one only to the target RW1 or RW1Z flags. The flags mask excludes
/// action bits, such as CAN's abort request and FIFO release.
pub fn rw1(flags: u32, clear: u32) u32 {
    return flags & clear;
}

test "RW0 keeps untargeted flags and leaves RTC configuration mode off" {
    // RM §6.3.2: RTC_CTLRL RSF, OWF, ALRF, SECF; CNF is bit 4.
    const flags = 0b1111;
    try @import("std").testing.expectEqual(0b0111, rw0(flags, 0b1000));
    try @import("std").testing.expectEqual(0, rw0(flags, flags));
}

test "RW1Z writes only selected CAN flags and leaves action bits zero" {
    const testing = @import("std").testing;
    // RM §24.7.3–4: TSTATR mailbox 1 completion flags and ABRQ1,
    // RFIFO FULL/FOVR and RFOM.
    try testing.expectEqual(0x0f00, rw1(0x000f_0f0f, 0xff00));
    try testing.expectEqual(0b10000, rw1(0b11000, 0b110000));
}
