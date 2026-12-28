const peripherals = @import("microzig").chip.peripherals;
const EFUSE = peripherals.EFUSE;

/// True when `EFUSE_ECC_FORCE_CONST_TIME` is burned: the ECC engine then runs every point
/// multiplication in its security mode (ESP32-H2 TRM v1.2 §5.3.1 Table 5.3-1, Register 5.13
/// EFUSE_RD_REPEAT_DATA0_REG; the bit is 29, ESP-IDF v6.1.1 soc/esp32h2/register/soc/efuse_reg.h,
/// `patches/esp32_h2.zon`). Nothing in the HAL burns it.
pub fn ecc_force_const_time() bool {
    return peripherals.EFUSE_REPEAT_DATA0.RD_REPEAT_DATA0.read().ECC_FORCE_CONST_TIME == 1;
}

pub const Revision = struct {
    major: u2,
    minor: u3,
};

// ESP-IDF v6.1.1 components/efuse/esp32h2/esp_efuse_table.csv,
// WAFER_VERSION_MAJOR and WAFER_VERSION_MINOR.
pub fn revision() Revision {
    const data = EFUSE.RD_MAC_SYS_3.read();
    return .{ .major = data.WAFER_VERSION_MAJOR, .minor = data.WAFER_VERSION_MINOR };
}

// ESP-IDF v6.1.1 components/efuse/esp32h2/esp_efuse_table.csv, MAC.
pub fn read_mac() [6]u8 {
    const mac = (@as(u48, EFUSE.RD_MAC_SYS_1.read().MAC_1) << 32) | EFUSE.RD_MAC_SYS_0.read().MAC_0;
    var bytes: [6]u8 = undefined;
    @import("std").mem.writeInt(u48, &bytes, mac, .big);
    return bytes;
}

/// ESP-IDF v6.1.1 esp_hw_support/mac_addr.c, ESP_MAC_IEEE802154.
pub fn read_eui64() [8]u8 {
    const mac = read_mac();
    const ext = EFUSE.RD_MAC_SYS_1.read().MAC_EXT;
    return mac[0..3].* ++ [2]u8{ @truncate(ext >> 8), @truncate(ext) } ++ mac[3..6].*;
}
