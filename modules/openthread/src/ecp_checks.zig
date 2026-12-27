//! The bridge's curve checks, on points that may be secret: a term `read_point` hands over
//! (EC-JPAKE's `K` among them), a whole product and a step's intermediate. Each verdict is a
//! mask of `p256-ct`'s scrubbed checks, which clear the stack the core used below them, and only
//! the finished verdict is branched on (docs/design/esp-ecc-blinding.md,
//! Pre-existing defect). Gate G1 builds this file as a caller of `p256-ct` (`test/g1_bridge.zig`).
const p256_ct = @import("p256_ct");

const one: [32]u8 = blk: {
    var bytes: [32]u8 = @splat(0);
    bytes[31] = 1;
    break :blk bytes;
};

/// x, y and z are each below p, and either z = 0 or (x, y, z) satisfies P-256's equation in
/// Jacobian coordinates. No projective inversion.
pub fn valid_jacobian(x: *const [32]u8, y: *const [32]u8, z: *const [32]u8) bool {
    return p256_ct.on_curve_scrubbed(x, y, z) == p256_ct.all_ones;
}

/// An affine point: below p and on the curve.
pub fn valid_affine(x: *const [32]u8, y: *const [32]u8) bool {
    return valid_jacobian(x, y, &one);
}

/// A normalized step result: z = 1 and on the curve, one combined verdict.
pub fn valid_normalized(x: *const [32]u8, y: *const [32]u8, z: *const [32]u8) bool {
    return (p256_ct.equal32_scrubbed(z, &one) & p256_ct.on_curve_scrubbed(x, y, z)) == p256_ct.all_ones;
}

test "the checks' verdicts on the generator, scaled and broken copies" {
    const P256 = @import("std").crypto.ecc.P256;
    const expect = @import("std").testing.expect;
    const g = P256.basePoint.affineCoordinates();
    const x = g.x.toBytes(.big);
    const y = g.y.toBytes(.big);
    try expect(valid_affine(&x, &y));
    try expect(valid_jacobian(&x, &y, &one));
    try expect(valid_normalized(&x, &y, &one));

    // (λ²x, λ³y, λ) is the same point: on the curve, not normalized.
    const lambda = P256.Fe.fromInt(7) catch unreachable;
    const l2 = lambda.sq();
    const sx = g.x.mul(l2).toBytes(.big);
    const sy = g.y.mul(l2.mul(lambda)).toBytes(.big);
    const sz = lambda.toBytes(.big);
    try expect(valid_jacobian(&sx, &sy, &sz));
    try expect(!valid_normalized(&sx, &sy, &sz));

    // Off the curve, z = 0 (infinity) and a coordinate at p.
    var bad_y = y;
    bad_y[31] ^= 1;
    try expect(!valid_affine(&x, &bad_y));
    try expect(!valid_normalized(&x, &bad_y, &one));
    const zero: [32]u8 = @splat(0);
    try expect(valid_jacobian(&x, &bad_y, &zero));
    try expect(!valid_normalized(&x, &y, &zero));
    var p_bytes: [32]u8 = undefined;
    @import("std").mem.writeInt(u256, &p_bytes, P256.Fe.field_order, .big);
    try expect(!valid_affine(&p_bytes, &y));
    try expect(!valid_jacobian(&x, &y, &p_bytes));
}

test "every check runs p256-ct's scrubbed entries, once for each mask" {
    const P256 = @import("std").crypto.ecc.P256;
    const expect_equal = @import("std").testing.expectEqual;
    const g = P256.basePoint.affineCoordinates();
    const x = g.x.toBytes(.big);
    const y = g.y.toBytes(.big);
    var before = p256_ct.scrubbed_checks();
    _ = valid_affine(&x, &y);
    try expect_equal(before + 1, p256_ct.scrubbed_checks());
    before = p256_ct.scrubbed_checks();
    _ = valid_jacobian(&x, &y, &one);
    try expect_equal(before + 1, p256_ct.scrubbed_checks());
    before = p256_ct.scrubbed_checks();
    _ = valid_normalized(&x, &y, &one);
    try expect_equal(before + 2, p256_ct.scrubbed_checks());
}
