//! Sweep comptime inversion splits through the production SMP provider vtable.
const std = @import("std");
const microzig = @import("microzig");
const harness = @import("harness.zig");

const P256 = std.crypto.ecc.P256;
const Measurement = struct { max: u64 = 0, n: usize = 0 };

noinline fn measure(comptime Provider: type, comptime read_clock: anytype, count: usize) !Measurement {
    const base = P256.basePoint;
    const cases = [_]P256{ base, base.dbl(), base.dbl().add(base), base.dbl().dbl() };
    var stats: Measurement = .{};
    for (cases, 1..) |point, scalar| {
        const peer = point.affineCoordinates();
        var private: [32]u8 = undefined;
        std.mem.writeInt(u256, &private, scalar, .big);
        const expected = (try point.mul(private, .big)).affineCoordinates().x.toBytes(.big);
        var provider: Provider = .{};
        const iface = provider.interface();
        try iface.start(.{ .dh = .{
            .private = private,
            .peer = .{ .x = peer.x.toBytes(.big), .y = peer.y.toBytes(.big) },
        } });
        defer iface.cancel();
        var finished = false;
        const previous = stats.n;
        // DH has 332 other units. Keep the bench bounded even on a faulty job.
        for (0..332 + count) |_| {
            const start = read_clock();
            const result = try iface.step();
            const elapsed = read_clock() -% start;
            if (microzig.chip.peripherals.CRYPTOCELL.ENABLE.raw != 0) return error.StillPowered;
            if (provider.last_unit() == .invert) {
                stats.max = @max(stats.max, elapsed);
                stats.n += 1;
            }
            if (result) |value| {
                if (!std.mem.eql(u8, &value.dh, &expected)) return error.InverseMismatch;
                finished = true;
                break;
            }
        }
        if (!finished or stats.n - previous != count) return error.InvalidSliceCount;
        microzig.board.feed_bootloader_fallback();
    }
    if (stats.max == 0) return error.StoppedTimingClock;
    return stats;
}

pub fn run(
    comptime crypto: type,
    comptime candidate: ?usize,
    comptime read_clock: anytype,
    limit: u32,
    units: []const u8,
    suite: []const u8,
) !void {
    if (candidate) |count| {
        const stats = try measure(crypto.BenchProvider(count), read_clock, count);
        harness.check(suite, "invert_candidate", stats.max <= limit, "SMP step {s} count={d} max={d} limit={d} n={d}", .{
            units, count, stats.max, limit, stats.n,
        });
        return;
    }
    var previous_max: u64 = 0;
    var tested: usize = 0;
    // The production split bounds the default search. An explicit candidate
    // can test any meaningful split through one pair per slice.
    inline for (1..crypto.cc310_job.invert_units + 1) |count| {
        const stats = try measure(crypto.BenchProvider(count), read_clock, count);
        tested += stats.n;
        if (stats.max <= limit) {
            harness.check(suite, "invert_selection", true, "SMP step {s} least_passing={d} max={d} limit={d} n={d} lower_counts_tested={d} previous_max={d} total_units={d}", .{
                units, count, stats.max, limit, stats.n, count - 1, previous_max, tested,
            });
            return;
        }
        previous_max = stats.max;
    }
    harness.check(suite, "invert_selection", false, "SMP step {s} counts=1..{d} n={d} last_max={d} limit={d} no_passing_count", .{
        units, crypto.cc310_job.invert_units, tested, previous_max, limit,
    });
}
