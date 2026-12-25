//! Host checks for the timing brackets in the freestanding KAT.
const std = @import("std");
const kat = @embedFile("cc310_kat.zig");

fn between(source: []const u8, first: []const u8, last: []const u8) ![]const u8 {
    const start = std.mem.indexOf(u8, source, first) orelse return error.MissingStart;
    const end = std.mem.indexOfPos(u8, source, start + first.len, last) orelse return error.MissingEnd;
    return source[start..end];
}

fn contains(source: []const u8, needle: []const u8) bool {
    return std.mem.indexOf(u8, source, needle) != null;
}

test "ECDH shared secret rejects infinity and copies X before returning" {
    const Fake = struct {
        pub const MBEDTLS_ERR_ECP_BAD_INPUT_DATA = -1;
        pub const mbedtls_ecp_point = struct { X: u32 = 0 };
        const Point = mbedtls_ecp_point;
        const Group = struct { infinity: bool = false, frees: u32 = 0 };
        var owner: *Group = undefined;

        pub fn mbedtls_ecp_point_init(output: *Point) void {
            output.* = .{};
        }

        pub fn mbedtls_ecp_point_free(_: *Point) void {
            owner.frees += 1;
        }

        pub fn mbedtls_ecp_mul(group: *Group, output: anytype, scalar: u32, peer: u32, _: anytype, _: anytype) c_int {
            owner = group;
            if (@TypeOf(output) == *Point) output.X = if (group.infinity) 0 else scalar * peer;
            return 0;
        }

        pub fn mbedtls_ecp_is_zero(output: *Point) c_int {
            return @intFromBool(output.X == 0);
        }

        pub fn mbedtls_mpi_copy(output: *u32, x: *const u32) c_int {
            output.* = x.*;
            return 0;
        }
    };
    const shared = @import("cc310_kat.zig").ecdh_shared;
    var group: Fake.Group = .{};
    var random = std.Random.DefaultPrng.init(1);
    var output: u32 = 0;
    try std.testing.expectEqual(0, shared(Fake, &group, &output, @as(u32, 2), @as(u32, 3), &random));
    try std.testing.expectEqual(6, output);
    group.infinity = true;
    try std.testing.expectEqual(Fake.MBEDTLS_ERR_ECP_BAD_INPUT_DATA, shared(Fake, &group, &output, @as(u32, 2), @as(u32, 3), &random));
    try std.testing.expectEqual(6, output);
    try std.testing.expectEqual(2, group.frees);
}

test "harvest hold drains stale samples and rejects a call that collects nothing" {
    const Fake = struct {
        buffered: u8 = 32,
        harvested: u32 = 2,

        pub fn health(self: *@This()) @This() {
            return self.*;
        }

        pub fn mix(self: *@This(), output: []u8) usize {
            const count = @min(self.buffered, output.len);
            self.buffered -= @intCast(count);
            return count;
        }

        pub fn read(_: *@This()) u32 {
            return 0;
        }

        fn sample(self: *@This(), collect: bool) c_int {
            if (collect and self.buffered == 0) self.harvested += 1;
            return 0;
        }
    };
    const hold_sample = @import("cc310_kat.zig").hold_sample;
    var fake: Fake = .{};
    const accepted = hold_sample(true, &fake, &fake, Fake.sample, .{ &fake, false })[2];
    try std.testing.expect(!accepted);
    try std.testing.expectEqual(0, fake.buffered);
    fake.buffered = 32;
    const collected = hold_sample(true, &fake, &fake, Fake.sample, .{ &fake, true })[2];
    try std.testing.expect(collected);
}

test "compared ECC outputs are scoped to one call per mode" {
    const sign = try between(kat, "fn compare_signatures(", "fn point_matches(");
    const mul = try between(kat, "fn measure_multiplications(", "pub fn run(");
    const ecdh = try between(kat, "fn compare_ecdh(", "fn ecdsa_kat(");
    try std.testing.expect(contains(sign, "sign_sample("));
    try std.testing.expect(contains(mul, "point_compare("));
    try std.testing.expect(contains(ecdh, "point_compare("));
    const sign_sample = try between(kat, "fn sign_sample(", "fn compare_signatures(");
    try std.testing.expect(contains(sign_sample, "defer c.mbedtls_mpi_free(&r);"));
    try std.testing.expect(contains(sign_sample, "defer c.mbedtls_mpi_free(&s);"));
    const point_compare = try between(kat, "fn point_compare(", "fn print_usage(");
    try std.testing.expect(contains(point_compare, "defer if (shared) c.mbedtls_mpi_free(&output) else c.mbedtls_ecp_point_free(&output);"));
}

test {
    _ = @import("ecdh_inputs.zig");
}

test "paired ECDH timings draw a new scalar and peer point every round" {
    // nRF CC310 design, Hardware against software: random inputs, the same on both sides.
    const ecdh = try between(kat, "fn compare_ecdh(", "fn ecdsa_kat(");
    try std.testing.expect(!contains(ecdh, "cdh_secret"));
    try std.testing.expect(!contains(ecdh, "cdh_peer"));
    const loop = try between(ecdh, "for (0..rounds) |round|", "print(\"CC310 ecdh_shared");
    try std.testing.expect(contains(loop, "ecdh_inputs.round("));

    const timing = @embedFile("cc310_timing.zig");
    const jobs = try between(timing, "fn compare_jobs(", "fn hook_timing(");
    // No peer point is fixed ahead of the sample loop.
    try std.testing.expect(!contains(try between(jobs, "fn compare_jobs(", "for (0..9) |sample|"), "remote"));
    const sample = try between(jobs, "for (0..9) |sample|", "harness.check(");
    try std.testing.expect(contains(sample, "ecdh_inputs.peer("));
}

test "closing the workload snapshots its counts and starts a clean hold interval" {
    const Counts = std.EnumArray(enum { bracket }, u32);
    const finish_usage = @import("cc310_kat.zig").finish_usage;
    var active: Counts = .initFill(7);
    const workload = finish_usage(&active, @as(u32, 0));
    active.getPtr(.bracket).* += 1;
    const hold = finish_usage(&active, @as(u32, 0));
    try std.testing.expectEqual(7, workload.get(.bracket));
    try std.testing.expectEqual(1, hold.get(.bracket));
    try std.testing.expectEqual(0, active.get(.bracket));
}

test "comparison failures never increment production hook faults" {
    const bench = @import("cc310_kat.zig");
    var counts: std.EnumArray(bench.Kind, bench.Usage) = .initFill(.{});
    var first: ?bench.Kind = null;
    for (std.enums.values(bench.Kind)) |kind| {
        try bench.finish_hook(kind, &counts, &first, .{ .comparing = false, .cycles = 2, .enabled = false }, {}, {}, {});
        try std.testing.expectError(error.HardwareFault, bench.finish_hook(kind, &counts, &first, .{ .comparing = true, .cycles = 3, .enabled = false }, {}, {}, error.HardwareFault));
        try std.testing.expectEqual(0, counts.get(kind).faults);
        try std.testing.expectEqual(1, counts.get(kind).comparison_faults);
        try std.testing.expectError(error.HardwareFault, bench.finish_hook(kind, &counts, &first, .{ .comparing = false, .cycles = 4, .enabled = true }, {}, {}, {}));
        try std.testing.expectEqual(1, counts.get(kind).faults);
        try std.testing.expectEqual(1, counts.get(kind).comparison_faults);
    }
    try std.testing.expectEqual(.double_jac, first.?);
}
