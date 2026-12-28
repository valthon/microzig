//! The root of the HAL's ECC tests on each chip's register model (`test_ecc_fake.zig`): the driver,
//! the BLE SMP's P-256 operations over it and the controller's opt-in P-256 hooks over those, which
//! a root here can import together.
test {
    _ = @import("ecc.zig");
    _ = @import("ecc/policy.zig");
    _ = @import("radio/ble/smp_p256.zig");
    _ = @import("radio/ble/controller_p256.zig");
}
