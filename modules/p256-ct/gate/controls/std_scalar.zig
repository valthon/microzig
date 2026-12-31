//! G1 positive control: std's P-256 scalar multiplication and inversion. On RV32 they must fail
//! with conditional branches.
const Scalar = @import("std").crypto.ecc.P256.scalar.Scalar;

export fn std_scalar_mul(a: *const Scalar, b: *const Scalar, out: *Scalar) void {
    out.* = a.mul(b.*);
}

export fn std_scalar_invert(a: *const Scalar, out: *Scalar) void {
    out.* = a.invert();
}

/// s = k·r⁻¹ mod n with std's scalars, the preparation p256-ct replaces.
export fn std_blind_prepare(k: *const [32]u8, r: *const [32]u8, out: *[32]u8) u8 {
    const rs = Scalar.fromBytes(r.*, .big) catch return 1;
    const ks = Scalar.fromBytes(k.*, .big) catch return 2;
    out.* = ks.mul(rs.invert()).toBytes(.big);
    return 0;
}
