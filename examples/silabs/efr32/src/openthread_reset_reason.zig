//! What the radio co-processor tells its host about a chip reset.
const std = @import("std");

/// EFR32xG24 RM §12.5.16, `EMU_RSTCAUSE`. One boot can carry several causes; the order is the
/// one of Silicon Labs' OpenThread platform (`otPlatGetResetReason` in ot-efr32).
pub fn decode(Reason: type, cause: u32) Reason {
    const por = 1 << 0;
    const pin = 1 << 1;
    const em4 = 1 << 2;
    const watchdogs = 1 << 3 | 1 << 4;
    const lockup = 1 << 5;
    const sysreq = 1 << 6;
    if (cause & por != 0) return .power_on;
    if (cause & sysreq != 0) return .software;
    if (cause & watchdogs != 0) return .watchdog;
    if (cause & pin != 0) return .external;
    if (cause & lockup != 0) return .fault;
    const others = em4 | 0x2f80; // EM4, the brown-out detectors and SETAMPER.
    return if (cause & others != 0) .other else .unknown;
}

test "each reset cause and the order between them" {
    const Reason = enum { power_on, external, software, fault, other, unknown, watchdog };
    const cases = [_]struct { u32, Reason }{
        .{ 0, .unknown },       .{ 1 << 0, .power_on }, .{ 1 << 1, .external }, .{ 1 << 2, .other },
        .{ 1 << 3, .watchdog }, .{ 1 << 4, .watchdog }, .{ 1 << 5, .fault },    .{ 1 << 6, .software },
        .{ 1 << 7, .other },    .{ 1 << 11, .other },   .{ 1 << 13, .other },
        // VREGIN is a comparator reading, not a cause.
          .{ 1 << 31, .unknown },
        .{ 0x7f, .power_on },   .{ 0x7e, .software },   .{ 0x3e, .watchdog },   .{ 0x26, .external },
        .{ 0x24, .fault },
    };
    for (cases) |case| try std.testing.expectEqual(case[1], decode(Reason, case[0]));
}
