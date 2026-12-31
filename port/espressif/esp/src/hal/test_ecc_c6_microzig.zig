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
        pub const EFUSE = .{ .RD_MAC_SPI_SYS_3 = RevisionWord{} };
    };
};

/// EFUSE_RD_MAC_SPI_SYS_3_REG, the fourth word of EFUSE_BLK1: WAFER_VERSION_MINOR at bits 18–21
/// and WAFER_VERSION_MAJOR at bits 22–23 (block bits 114 and 118, ESP-IDF v6.1.1
/// components/efuse/esp32c6/esp_efuse_table.csv), read by `hal.efuse.read`.
const RevisionWord = struct {
    var word: u32 = 0;

    pub fn read(_: RevisionWord) u32 {
        return word;
    }

    pub fn set(_: RevisionWord, major: u2, minor: u3) void {
        word = (@as(u32, major) << 22) | (@as(u32, minor) << 18);
    }
};
