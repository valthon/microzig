//! Validate the step provider against the private upstream software copy.
const FourAlignedContext = @import("sha_test_context.zig").FourAlignedContext;
const std = @import("std");
const tls = @import("c");

comptime {
    _ = @import("root.zig");
}

test {
    _ = @import("ecp_output_test.zig");
}
const provider = @import("provider.zig");
const fakes = @import("crypto_fakes.zig");
const lease = @import("hash_lease_fake.zig");
const P256 = std.crypto.ecc.P256;
const Fe = P256.Fe;

var diagnostics: provider.Diagnostics = .{};

pub const openthread_crypto: provider.Provider = .{
    .Sha256 = lease.Sha256,
    .p256 = .{ .steps = fakes.steps },
    .diagnostics = &diagnostics,
    .fatal = provider_fatal,
};
const Point = tls.mbedtls_ecp_point;

extern fn mbedtls_platform_set_calloc_free(
    *const fn (usize, usize) callconv(.c) ?*anyopaque,
    *const fn (?*anyopaque) callconv(.c) void,
) c_int;
extern "c" fn calloc(usize, usize) ?*anyopaque;
extern "c" fn free(?*anyopaque) void;

extern fn microzig_test_add_mixed(*const tls.mbedtls_ecp_group, *Point, *const Point, *const Point, c_int) c_int;
extern fn microzig_test_normalize_many(*const tls.mbedtls_ecp_group, [*]const *Point, usize, c_int) c_int;

fn check(rc: c_int) !void {
    try std.testing.expectEqual(@as(c_int, 0), rc);
}

fn create_group(group: *tls.mbedtls_ecp_group) !void {
    try check(mbedtls_platform_set_calloc_free(calloc, free));
    tls.mbedtls_ecp_group_init(group);
    errdefer tls.mbedtls_ecp_group_free(group);
    try check(tls.mbedtls_ecp_group_load(group, tls.MBEDTLS_ECP_DP_SECP256R1));
}

fn create_point(p: *Point, value: P256, projective: bool) !void {
    tls.mbedtls_ecp_point_init(p);
    errdefer tls.mbedtls_ecp_point_free(p);
    if (value.z.isZero()) return check(tls.mbedtls_ecp_set_zero(p));
    const affine = value.affineCoordinates();
    const bytes = if (projective) fakes.to_jac(value) else provider.Jacobian{
        .x = affine.x.toBytes(.big),
        .y = affine.y.toBytes(.big),
        .z = Fe.one.toBytes(.big),
    };
    try check(tls.mbedtls_mpi_read_binary(&p.X, &bytes.x, 32));
    try check(tls.mbedtls_mpi_read_binary(&p.Y, &bytes.y, 32));
    try check(tls.mbedtls_mpi_read_binary(&p.Z, &bytes.z, 32));
}

fn read_point(p: *Point) !P256 {
    if (tls.mbedtls_mpi_cmp_int(&p.Z, 0) == 0) {
        try std.testing.expectEqual(@as(c_int, 0), tls.mbedtls_mpi_cmp_int(&p.X, 1));
        try std.testing.expectEqual(@as(c_int, 0), tls.mbedtls_mpi_cmp_int(&p.Y, 1));
        return P256.identityElement;
    }
    var bytes: provider.Jacobian = undefined;
    try check(tls.mbedtls_mpi_write_binary(&p.X, &bytes.x, 32));
    try check(tls.mbedtls_mpi_write_binary(&p.Y, &bytes.y, 32));
    try check(tls.mbedtls_mpi_write_binary(&p.Z, &bytes.z, 32));
    return fakes.from_jac(&bytes);
}

const Case = enum { normal, p_zero, q_zero, same, opposite, non_affine, missing_z };
const Alias = enum { none, p, q };
const Result = struct { rc: c_int, point: ?P256 = null };

fn mix(group: *const tls.mbedtls_ecp_group, case: Case, alias: Alias, hardware: c_int) !Result {
    var p: Point = undefined;
    var q: Point = undefined;
    var out: Point = undefined;
    tls.mbedtls_ecp_point_init(&out);
    defer tls.mbedtls_ecp_point_free(&out);
    const base = P256.basePoint.dbl();
    try create_point(&p, if (case == .p_zero) P256.identityElement else base, true);
    defer tls.mbedtls_ecp_point_free(&p);
    try create_point(&q, switch (case) {
        .q_zero => P256.identityElement,
        .opposite => base.neg(),
        .same => base,
        else => P256.basePoint,
    }, false);
    defer tls.mbedtls_ecp_point_free(&q);
    if (case == .non_affine) try check(tls.mbedtls_mpi_lset(&q.Z, 2));
    if (case == .missing_z) tls.mbedtls_mpi_free(&q.Z);
    const result = switch (alias) {
        .none => &out,
        .p => &p,
        .q => &q,
    };
    const rc = microzig_test_add_mixed(group, result, &p, &q, hardware);
    return .{ .rc = rc, .point = if (rc == 0) try read_point(result) else null };
}

test "openthread crypto: add_mixed hook matches software" {
    var group: tls.mbedtls_ecp_group = undefined;
    try create_group(&group);
    defer tls.mbedtls_ecp_group_free(&group);
    for (std.enums.values(Case)) |case| for (std.enums.values(Alias)) |alias| {
        const expected = try mix(&group, case, alias, 0);

        const actual = try mix(&group, case, alias, 1);
        try std.testing.expectEqual(expected.rc, actual.rc);
        if (expected.point) |p| try std.testing.expect(p.sub(actual.point.?).z.isZero());
    };
}

test "openthread crypto: normalize_jac_many rejects a zero table entry" {
    var group: tls.mbedtls_ecp_group = undefined;
    try create_group(&group);
    defer tls.mbedtls_ecp_group_free(&group);
    var p: Point = undefined;
    var q: Point = undefined;
    try create_point(&p, P256.basePoint.dbl(), true);
    defer tls.mbedtls_ecp_point_free(&p);
    try create_point(&q, P256.identityElement, false);
    defer tls.mbedtls_ecp_point_free(&q);
    const table = [_]*Point{ &p, &q };

    var before: provider.Jacobian = undefined;
    try check(tls.mbedtls_mpi_write_binary(&p.X, &before.x, 32));
    try check(tls.mbedtls_mpi_write_binary(&p.Y, &before.y, 32));
    try check(tls.mbedtls_mpi_write_binary(&p.Z, &before.z, 32));
    try std.testing.expect(tls.mbedtls_mpi_cmp_int(&p.Z, 1) != 0);

    try std.testing.expectEqual(tls.MBEDTLS_ERR_ECP_BAD_INPUT_DATA, microzig_test_normalize_many(&group, &table, table.len, 1));
    try std.testing.expectEqual(@as(c_int, 0), tls.mbedtls_mpi_cmp_int(&q.Z, 0));

    var after: provider.Jacobian = undefined;
    try check(tls.mbedtls_mpi_write_binary(&p.X, &after.x, 32));
    try check(tls.mbedtls_mpi_write_binary(&p.Y, &after.y, 32));
    try check(tls.mbedtls_mpi_write_binary(&p.Z, &after.z, 32));
    try std.testing.expectEqual(before, after);

    // Mbed TLS 3.6.8's raw GCD/inverse helper returns success for input zero.
    // The software path returns success and leaves the table entry with Z = 1.

    try check(microzig_test_normalize_many(&group, &table, table.len, 0));
    try std.testing.expectEqual(@as(c_int, 0), tls.mbedtls_mpi_cmp_int(&q.Z, 1));
}

fn rng(_: ?*anyopaque, out: [*c]u8, n: usize) callconv(.c) c_int {
    @memset(out[0..n], 0x4d);
    return 0;
}

test "openthread crypto: a faulted ECP multiplication can be followed by a successful call" {
    var group: tls.mbedtls_ecp_group = undefined;
    try create_group(&group);
    defer tls.mbedtls_ecp_group_free(&group);
    var peer: Point = undefined;
    try create_point(&peer, P256.basePoint.dbl(), false);
    defer tls.mbedtls_ecp_point_free(&peer);
    var out: Point = undefined;
    tls.mbedtls_ecp_point_init(&out);
    defer tls.mbedtls_ecp_point_free(&out);
    var scalar: tls.mbedtls_mpi = undefined;
    tls.mbedtls_mpi_init(&scalar);
    defer tls.mbedtls_mpi_free(&scalar);
    try check(tls.mbedtls_mpi_lset(&scalar, 3));

    const counts_before = provider.counts(.p256);
    fakes.step_failure = .hardware_fault;
    defer fakes.step_failure = null;
    try std.testing.expectEqual(tls.MBEDTLS_ERR_PLATFORM_HW_ACCEL_FAILED, tls.mbedtls_ecp_mul(&group, &out, &scalar, &peer, rng, null));
    try std.testing.expectEqual(provider.Counts{ .faults = counts_before.faults + 1, .retries = counts_before.retries }, provider.counts(.p256));
    fakes.step_failure = null;
    try check(tls.mbedtls_ecp_mul(&group, &out, &scalar, &peer, rng, null));
    const p = P256.basePoint.dbl();
    try std.testing.expect((try read_point(&out)).sub(p.dbl().add(p)).z.isZero());

    var invalid: Point = undefined;
    try create_point(&invalid, P256.identityElement, false);
    defer tls.mbedtls_ecp_point_free(&invalid);
    {
        try std.testing.expectEqual(tls.MBEDTLS_ERR_ECP_INVALID_KEY, tls.mbedtls_ecp_mul(&group, &out, &scalar, &invalid, rng, null));
        try check(tls.mbedtls_mpi_lset(&invalid.Z, 1));
        try std.testing.expectEqual(tls.MBEDTLS_ERR_ECP_INVALID_KEY, tls.mbedtls_ecp_mul(&group, &out, &scalar, &invalid, rng, null));
        try check(tls.mbedtls_ecp_set_zero(&invalid));
    }
}

test "a retained SHA lease survives a competing start and a failed clone" {
    var parent_storage: FourAlignedContext = undefined;
    const parent = try parent_storage.ptr();
    var child_storage: FourAlignedContext = undefined;
    const child = try child_storage.ptr();
    tls.mbedtls_sha256_init(parent);
    defer tls.mbedtls_sha256_free(parent);
    tls.mbedtls_sha256_init(child);
    defer tls.mbedtls_sha256_free(child);
    try check(tls.mbedtls_sha256_starts(parent, 0));
    try check(tls.mbedtls_sha256_update(parent, "prefix", 6));
    const before = fakes.sha_calls;
    const counts_before = provider.counts(.sha256);
    try check(tls.mbedtls_sha256_starts(child, 0));
    try check(tls.mbedtls_sha256_update(child, "competing", 9));
    var out: [32]u8 = undefined;
    try check(tls.mbedtls_sha256_finish(child, &out));
    try std.testing.expectEqual(before, fakes.sha_calls);
    try std.testing.expect(lease.leased);
    try std.testing.expectEqual(counts_before, provider.counts(.sha256));

    lease.fail_snapshot = true;
    defer lease.fail_snapshot = false;
    tls.mbedtls_sha256_clone(child, parent);
    try std.testing.expectEqual(tls.MBEDTLS_ERR_PLATFORM_HW_ACCEL_FAILED, tls.mbedtls_sha256_update(child, "!", 1));
    try std.testing.expectEqual(tls.MBEDTLS_ERR_PLATFORM_HW_ACCEL_FAILED, tls.mbedtls_sha256_finish(child, &out));
    try std.testing.expect(lease.leased);

    try std.testing.expectEqual(provider.Counts{ .faults = counts_before.faults + 1, .retries = counts_before.retries }, provider.counts(.sha256));
    lease.fail_snapshot = false;
    tls.mbedtls_sha256_clone(child, parent);
    try check(tls.mbedtls_sha256_update(child, "child", 5));
    tls.mbedtls_sha256_free(parent);
    try std.testing.expect(!lease.leased);
    try check(tls.mbedtls_sha256_finish(child, &out));
    var want: [32]u8 = undefined;
    std.crypto.hash.sha2.Sha256.hash("prefixchild", &want, .{});
    try std.testing.expectEqual(want, out);
}

test "fail policy poisons SHA-256 through finish and clone until starts" {
    var ctx_storage: FourAlignedContext = undefined;
    const ctx = try ctx_storage.ptr();
    var clone_storage: FourAlignedContext = undefined;
    const clone = try clone_storage.ptr();
    tls.mbedtls_sha256_init(ctx);
    defer tls.mbedtls_sha256_free(ctx);
    tls.mbedtls_sha256_init(clone);
    defer tls.mbedtls_sha256_free(clone);
    try check(tls.mbedtls_sha256_starts(ctx, 0));
    const bytes: [130]u8 = @splat(0x42);
    const before = fakes.sha_calls;
    const counts_before = provider.counts(.sha256);
    fakes.sha_fault_at = before + 2;
    defer fakes.sha_fault_at = null;
    try std.testing.expectEqual(tls.MBEDTLS_ERR_PLATFORM_HW_ACCEL_FAILED, tls.mbedtls_sha256_update(ctx, &bytes, bytes.len));
    try std.testing.expect(!lease.leased);
    tls.mbedtls_sha256_clone(clone, ctx);
    var output: [32]u8 = @splat(0xa5);
    try std.testing.expectEqual(tls.MBEDTLS_ERR_PLATFORM_HW_ACCEL_FAILED, tls.mbedtls_sha256_finish(ctx, &output));
    try std.testing.expectEqual(tls.MBEDTLS_ERR_PLATFORM_HW_ACCEL_FAILED, tls.mbedtls_sha256_finish(clone, &output));
    try std.testing.expectEqual(@as([32]u8, @splat(0xa5)), output);
    try std.testing.expectEqual(before + 2, fakes.sha_calls);
    try std.testing.expectEqual(provider.Counts{ .faults = counts_before.faults + 1, .retries = counts_before.retries }, provider.counts(.sha256));
    try check(tls.mbedtls_sha256_starts(ctx, 0));
    try check(tls.mbedtls_sha256_update(ctx, &bytes, bytes.len));
    try check(tls.mbedtls_sha256_finish(ctx, &output));
    var want: [32]u8 = undefined;
    std.crypto.hash.sha2.Sha256.hash(&bytes, &want, .{});
    try std.testing.expectEqual(want, output);
}

extern fn microzig_test_fatal(c_int) noreturn;
extern fn microzig_test_catch_fatal(*const fn (?*anyopaque) callconv(.c) void, ?*anyopaque) c_int;

fn provider_fatal() noreturn {
    microzig_test_fatal(310);
}

fn free_hash(raw: ?*anyopaque) callconv(.c) void {
    const ctx: *tls.mbedtls_sha256_context = @ptrCast(@alignCast(raw.?));
    tls.mbedtls_sha256_free(ctx);
}

test "cleanup failure is fatal before SHA storage can be wiped" {
    var ctx_storage: FourAlignedContext = undefined;
    const ctx = try ctx_storage.ptr();
    tls.mbedtls_sha256_init(ctx);
    defer tls.mbedtls_sha256_free(ctx);
    try check(tls.mbedtls_sha256_starts(ctx, 0));
    lease.fail_cleanup = true;
    defer lease.fail_cleanup = false;
    const counts_before = provider.counts(.sha256);
    try std.testing.expectEqual(310, microzig_test_catch_fatal(free_hash, ctx));
    try std.testing.expect(lease.leased);
    try std.testing.expectEqual(1, ctx.running);
    try std.testing.expectEqual(provider.Counts{ .faults = counts_before.faults + 1, .retries = counts_before.retries }, provider.counts(.sha256));
    // Only the host harness returns from fatal. Permit its deferred cleanup.
    ctx.running = 0;
}

test "P-256 selects software on initial unavailability and fails a later unavailable step" {
    var group: tls.mbedtls_ecp_group = undefined;
    try create_group(&group);
    defer tls.mbedtls_ecp_group_free(&group);
    var scalar: tls.mbedtls_mpi = undefined;
    tls.mbedtls_mpi_init(&scalar);
    defer tls.mbedtls_mpi_free(&scalar);
    try check(tls.mbedtls_mpi_lset(&scalar, 3));
    var output: Point = undefined;
    tls.mbedtls_ecp_point_init(&output);
    defer tls.mbedtls_ecp_point_free(&output);
    fakes.step_failure = .unavailable;
    defer fakes.step_failure = null;
    defer fakes.step_fault_at = null;
    const before = fakes.step_calls;
    try check(tls.mbedtls_ecp_mul(&group, &output, &scalar, &group.G, rng, null));
    try std.testing.expectEqual(before + 1, fakes.step_calls);

    fakes.step_fault_at = fakes.step_calls + 2;
    try std.testing.expectEqual(tls.MBEDTLS_ERR_PLATFORM_HW_ACCEL_FAILED, tls.mbedtls_ecp_mul(&group, &output, &scalar, &group.G, rng, null));
    try std.testing.expectEqual(fakes.step_fault_at.?, fakes.step_calls);
    const want = P256.basePoint.dbl().add(P256.basePoint);
    try std.testing.expect(want.equivalent(try read_point(&output)));
}
