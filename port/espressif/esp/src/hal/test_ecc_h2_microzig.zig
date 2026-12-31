//! The `microzig` of the ESP32-H2 `hal/ecc.zig` host tests.
const fake = @import("test_ecc_fake.zig");

pub const config = .{ .chip_name = "ESP32-H2" };
pub const interrupt = fake.interrupt;
pub const ecc_test = fake.ecc_test;
pub const chip = struct {
    pub const peripherals = struct {
        pub const ECC = fake.peripherals(.h2).ECC;
        pub const ECC_CPU = fake.peripherals(.h2).ECC_CPU;
        pub const PCR = fake.peripherals(.h2).PCR;
        pub const EFUSE = .{ .RD_MAC_SYS_3 = RevisionRegister{} };
        pub const EFUSE_REPEAT_DATA0 = .{ .RD_REPEAT_DATA0 = ForceConstTimeRegister{} };
    };
};

/// `EFUSE_RD_REPEAT_DATA0_REG`'s `ECC_FORCE_CONST_TIME` (`patches/esp32_h2.zon`).
const ForceConstTimeRegister = struct {
    const Fields = struct { ECC_FORCE_CONST_TIME: u1 };

    var fields: Fields = .{ .ECC_FORCE_CONST_TIME = 0 };
    var read_outside_critical_section = false;

    pub fn read(_: ForceConstTimeRegister) Fields {
        if (fake.interrupt.depth == 0) read_outside_critical_section = true;
        return fields;
    }

    pub fn set(_: ForceConstTimeRegister, burned: bool) void {
        fields = .{ .ECC_FORCE_CONST_TIME = @intFromBool(burned) };
        read_outside_critical_section = false;
    }

    /// Whether a read since the last `set` came outside a critical section.
    pub fn read_unguarded(_: ForceConstTimeRegister) bool {
        return read_outside_critical_section;
    }
};

const RevisionRegister = struct {
    const Fields = struct {
        WAFER_VERSION_MAJOR: u2,
        WAFER_VERSION_MINOR: u3,
    };

    var fields: Fields = .{ .WAFER_VERSION_MAJOR = 0, .WAFER_VERSION_MINOR = 0 };

    pub fn read(_: RevisionRegister) Fields {
        return fields;
    }

    pub fn set(_: RevisionRegister, major: u2, minor: u3) void {
        fields = .{ .WAFER_VERSION_MAJOR = major, .WAFER_VERSION_MINOR = minor };
    }
};
