//! Gate G1's root for the scrubbed checks of secrets, built at the image's optimize mode beside
//! p256-ct at ReleaseFast, as images build them: the curve check of a secret product and the
//! comparison of a secret with a constant, as the ESP BLE SMP adapter makes them. G1 checks the
//! scrub's depth under each entry against the check's deepest chain plus the trap-entry margin.
const p256_ct = @import("p256_ct");

/// The curve check of a secret product, z = 1.
export fn g1_secret_point(x: *const [32]u8, y: *const [32]u8) bool {
    var one: [32]u8 = @splat(0);
    one[31] = 1;
    return p256_ct.on_curve_scrubbed(x, y, &one) == p256_ct.all_ones;
}

/// A comparison of a secret with a constant.
export fn g1_secret_equal(k: *const [32]u8, debug: *const [32]u8) bool {
    return p256_ct.equal32_scrubbed(k, debug) == p256_ct.all_ones;
}
