//! The `microzig` of the ESP32-C6 `hal/ecc.zig` host tests.
const fake = @import("test_ecc_fake.zig");

pub const config = .{ .chip_name = "ESP32-C6" };
pub const interrupt = fake.interrupt;
pub const ecc_test = fake.ecc_test;
pub const chip = struct {
    pub const peripherals = struct {
        pub const ECC = fake.peripherals(.c6).ECC;
        pub const ECC_CPU = fake.peripherals(.c6).ECC_CPU;
        pub const PCR = fake.peripherals(.c6).PCR;
    };
};
