const std = @import("std");
const peripherals = @import("microzig").chip.peripherals;

pub const Revision = struct { major: u2, minor: u4 };
pub const BlockVersion = struct { major: u2, minor: u3 };

/// ESP-IDF v6.1.1 hal/esp32s31/include/hal/efuse_ll.h and
/// hal/esp32s31/efuse_hal.c, esp32s31 wafer revision.
pub fn revision() Revision {
    const value = peripherals.EFUSE_REV.RD_MAC_SYS3.read();
    return .{
        .major = value.WAFER_VERSION_MAJOR,
        .minor = value.WAFER_VERSION_MINOR,
    };
}

pub fn block_version() BlockVersion {
    const value = peripherals.EFUSE_REV.RD_MAC_SYS3.read();
    return .{
        .major = value.BLK_VERSION_MAJOR,
        .minor = value.BLK_VERSION_MINOR,
    };
}

pub fn read_mac() [6]u8 {
    const efuse = peripherals.EFUSE;
    const mac = (@as(u48, efuse.RD_MAC_SYS1.read().MAC_1) << 32) | efuse.RD_MAC_SYS0.read().MAC_0;
    var bytes: [6]u8 = undefined;
    std.mem.writeInt(u48, &bytes, mac, .big);
    return bytes;
}
