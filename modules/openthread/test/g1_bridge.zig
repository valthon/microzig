//! Gate G1's root for the bridge's curve checks (`src/ecp_checks.zig`), built at the image's
//! optimize mode beside p256-ct at ReleaseFast, as images build them. One export for each check
//! `ecp_bridge.zig` calls: `valid_affine` from `microzig_ecp_on_curve` and the result check of
//! `microzig_ecp_multiply`, `valid_jacobian` from the double and add step checks, and
//! `valid_normalized` from the normalize step check.
const checks = @import("ecp_checks");

export fn g1_valid_affine(x: *const [32]u8, y: *const [32]u8) bool {
    return checks.valid_affine(x, y);
}

export fn g1_valid_jacobian(x: *const [32]u8, y: *const [32]u8, z: *const [32]u8) bool {
    return checks.valid_jacobian(x, y, z);
}

export fn g1_valid_normalized(x: *const [32]u8, y: *const [32]u8, z: *const [32]u8) bool {
    return checks.valid_normalized(x, y, z);
}
