//! G1 positive control: std's P-256 field arithmetic, as the OpenThread bridge's curve check used
//! it before p256-ct. On RV32 it must fail with conditional branches.
const std = @import("std");
const P256 = std.crypto.ecc.P256;
const Fe = P256.Fe;

/// The bridge's former `valid_jacobian`.
export fn std_valid_jacobian(xb: *const [32]u8, yb: *const [32]u8, zb: *const [32]u8) bool {
    const x = Fe.fromBytes(xb.*, .big) catch return false;
    const y = Fe.fromBytes(yb.*, .big) catch return false;
    const z = Fe.fromBytes(zb.*, .big) catch return false;
    const z2 = z.sq();
    const z4 = z2.sq();
    const xz4 = x.mul(z4);
    const three_xz4 = xz4.add(xz4).add(xz4);
    const on_curve = y.sq().equivalent(x.sq().mul(x).sub(three_xz4).add(P256.B.mul(z4).mul(z2)));
    return (@intFromBool(on_curve) | @intFromBool(z.isZero())) != 0;
}

export fn std_fe_mul(a: *const Fe, b: *const Fe, out: *Fe) void {
    out.* = a.mul(b.*);
}

export fn std_fe_add(a: *const Fe, b: *const Fe, out: *Fe) void {
    out.* = a.add(b.*);
}

export fn std_fe_sub(a: *const Fe, b: *const Fe, out: *Fe) void {
    out.* = a.sub(b.*);
}
