pub const config = .{ .chip_name = "ESP32-H2" };
pub const chip = .{ .peripherals = .{ .EFUSE = .{ .RD_MAC_SYS_3 = RevisionRegister{} } } };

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
