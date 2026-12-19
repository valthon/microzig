const std = @import("std");
const efuse = @import("microzig").chip.peripherals.EFUSE;
const rev = @import("p4_revision.zig");

pub const Revision = rev.Revision;
pub const family = rev.family;

pub fn revision() Revision {
    return .decode(efuse.RD_MAC_SYS2.raw);
}

// ESP-IDF v6.1.1 efuse/esp32p4/esp_efuse_table.csv, BLOCK1.
pub fn block_version() u16 {
    const word = efuse.RD_MAC_SYS2.raw;
    const major: u2 = @truncate(word >> 11);
    const minor: u3 = @truncate(word >> 8);
    return @as(u16, major) * 100 + minor;
}

pub fn dbias_gap() u5 {
    return @truncate(efuse.RD_MAC_SYS5.raw >> 5);
}

pub fn read_mac() [6]u8 {
    const mac = (@as(u48, efuse.RD_MAC_SYS1.read().MAC_1) << 32) | efuse.RD_MAC_SYS0.read().MAC_0;
    var bytes: [6]u8 = undefined;
    std.mem.writeInt(u48, &bytes, mac, .big);
    return bytes;
}
