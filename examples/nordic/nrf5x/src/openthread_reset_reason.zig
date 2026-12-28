//! What the radio co-processor tells its host about a chip reset.
const std = @import("std");

/// nRF52840 PS v1.11 §5.3.7.1, `RESETREAS`. No flag means a power-on or brown-out reset. The
/// order is the one of Nordic's OpenThread platform (`otPlatGetResetReason` in ot-nrf528xx).
pub fn decode(Reason: type, flags: anytype) Reason {
    if (flags.RESETPIN == .Detected) return .external;
    if (flags.DOG == .Detected) return .watchdog;
    if (flags.SREQ == .Detected) return .software;
    if (flags.LOCKUP == .Detected) return .fault;
    const wakes = .{ flags.OFF, flags.LPCOMP, flags.DIF, flags.NFC, flags.VBUS };
    inline for (wakes) |wake| if (wake == .Detected) return .other;
    return .power_on;
}

test "each reset flag and the order between them" {
    const Reason = enum { power_on, external, software, fault, other, watchdog };
    const Flag = enum { NotDetected, Detected };
    const Flags = struct {
        RESETPIN: Flag = .NotDetected,
        DOG: Flag = .NotDetected,
        SREQ: Flag = .NotDetected,
        LOCKUP: Flag = .NotDetected,
        OFF: Flag = .NotDetected,
        LPCOMP: Flag = .NotDetected,
        DIF: Flag = .NotDetected,
        NFC: Flag = .NotDetected,
        VBUS: Flag = .NotDetected,
    };
    const cases = [_]struct { Flags, Reason }{
        .{ .{}, .power_on },
        .{ .{ .RESETPIN = .Detected, .DOG = .Detected, .SREQ = .Detected }, .external },
        .{ .{ .DOG = .Detected, .SREQ = .Detected }, .watchdog },
        .{ .{ .SREQ = .Detected, .LOCKUP = .Detected }, .software },
        .{ .{ .LOCKUP = .Detected, .OFF = .Detected }, .fault },
        .{ .{ .OFF = .Detected }, .other },
        .{ .{ .LPCOMP = .Detected }, .other },
        .{ .{ .DIF = .Detected }, .other },
        .{ .{ .NFC = .Detected }, .other },
        .{ .{ .VBUS = .Detected }, .other },
    };
    for (cases) |case| try std.testing.expectEqual(case[1], decode(Reason, case[0]));
}
