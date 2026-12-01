const std = @import("std");
const timing = @import("bench_timing_verdict.zig");
const Interval = timing.Interval;

pub const programmed_us = 128;
// IEEE 802.15.4-2020 §§6.3, 6.4.1, 6.5.3.2: the preamble and SFD
// occupy five octets. The PHR and 127-octet PSDU follow at 32 µs/octet.
const preamble_to_sfd_us = 5 * 32;
pub const sfd_to_fcs_us = (1 + 125 + 2) * 32;

pub const Overlap = enum { none, possible, proven };
const Verdict = enum { PASS, FAIL, UNQUALIFIED };

pub const Airtime = struct {
    possible: Interval,
    guaranteed: Interval,

    pub fn from_sfd(sfd: Interval) Airtime {
        return .{
            .possible = .{ .lower = sfd.lower -| preamble_to_sfd_us, .upper = sfd.upper + sfd_to_fcs_us },
            .guaranteed = .{ .lower = sfd.upper -| preamble_to_sfd_us, .upper = sfd.lower + sfd_to_fcs_us },
        };
    }

    pub fn overlap(self: Airtime, process: Interval) Overlap {
        // ED_PROC includes ramp. The programmed assessment can be anywhere
        // inside the outer process bounds. Overlap with a fixed interval is
        // smallest at the earliest or latest placement, so a sample is proven
        // only if both extremes share at least `min_proven_us` of guaranteed
        // airtime. A sliver of overlap cannot be expected to read busy.
        if (process.upper -| process.lower >= programmed_us) {
            const earliest = Interval{ .lower = process.lower, .upper = process.lower + programmed_us };
            const latest = Interval{ .lower = process.upper - programmed_us, .upper = process.upper };
            if (shared(earliest, self.guaranteed) >= min_proven_us and shared(latest, self.guaranteed) >= min_proven_us)
                return .proven;
        }
        return if (shared(process, self.possible) > 0) .possible else .none;
    }
};

/// Half the 8-symbol assessment window.
const min_proven_us = programmed_us / 2;

fn shared(a: Interval, b: Interval) u64 {
    return @min(a.upper, b.upper) -| @max(a.lower, b.lower);
}

pub const Summary = struct {
    pub const required_overlaps = 3;

    passed: usize = 0,
    failed: usize = 0,
    unqualified: usize = 0,
    timing_failures: usize = 0,

    pub fn record(self: *Summary, idle: bool, timing_ok: bool, overlap: Overlap) Verdict {
        if (!timing_ok) self.timing_failures += 1;
        const result: Verdict = if (!timing_ok or (overlap == .proven and idle))
            .FAIL
        else if (overlap == .proven)
            .PASS
        else
            .UNQUALIFIED;
        switch (result) {
            .PASS => self.passed += 1,
            .FAIL => self.failed += 1,
            .UNQUALIFIED => self.unqualified += 1,
        }
        return result;
    }

    pub fn verdict(self: Summary) Verdict {
        if (self.failed != 0) return .FAIL;
        return if (self.passed >= required_overlaps) .PASS else .UNQUALIFIED;
    }
};

test "assessment overlap at either frame edge uses the guaranteed interval" {
    const air = Airtime.from_sfd(.{ .lower = 1160, .upper = 1170 });
    try std.testing.expectEqual(.proven, air.overlap(.{ .lower = 1009, .upper = 1239 }));
    try std.testing.expectEqual(.proven, air.overlap(.{ .lower = 5027, .upper = 5257 }));
    // Some placements touch the guaranteed edge with no common airtime.
    try std.testing.expectEqual(.possible, air.overlap(.{ .lower = 882, .upper = 1112 }));
    try std.testing.expectEqual(.possible, air.overlap(.{ .lower = 5154, .upper = 5384 }));
    try std.testing.expectEqual(.none, air.overlap(.{ .lower = 770, .upper = 1000 }));
    try std.testing.expectEqual(.none, air.overlap(.{ .lower = 5266, .upper = 5496 }));
    try std.testing.expectEqual(.possible, air.overlap(.{ .lower = 1200, .upper = 1300 }));
    // Every placement of a wide bracket shares at least half the window.
    try std.testing.expectEqual(.proven, air.overlap(.{ .lower = 950, .upper = 1300 }));
    // The earliest placement shares only a sliver of guaranteed airtime.
    try std.testing.expectEqual(.possible, air.overlap(.{ .lower = 900, .upper = 1080 }));
    // Half-window threshold at the leading edge (guaranteed airtime from 1010).
    try std.testing.expectEqual(.proven, air.overlap(.{ .lower = 946, .upper = 1100 }));
    try std.testing.expectEqual(.possible, air.overlap(.{ .lower = 945, .upper = 1100 }));
}

test "occupied CCA verdict counts track sample verdicts" {
    const expect = std.testing.expectEqual;
    var summary: Summary = .{};
    try expect(.UNQUALIFIED, summary.record(true, true, .possible));
    try expect(.UNQUALIFIED, summary.record(false, true, .none));
    try expect(.PASS, summary.record(false, true, .proven));
    try expect(.PASS, summary.record(false, true, .proven));
    try expect(.UNQUALIFIED, summary.verdict());
    try expect(.PASS, summary.record(false, true, .proven));
    try expect(.PASS, summary.verdict());
    try expect(.FAIL, summary.record(true, true, .proven));
    try expect(.FAIL, summary.verdict());
    try expect(.FAIL, summary.record(true, false, .none));
    try expect(Summary{ .passed = 3, .failed = 2, .unqualified = 2, .timing_failures = 1 }, summary);

    var timing_failure: Summary = .{};
    try expect(.FAIL, timing_failure.record(false, false, .proven));
    try expect(.FAIL, timing_failure.verdict());
}
