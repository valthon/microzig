//! IP101GRI parallel-detection speed, using the sequence in ESP-IDF v5.5.1
//! esp_eth_phy_ip101.c:26–35, 60–73, 94–145.
const Speed = @import("phy_c22.zig").Speed;

pub fn resolved_speed(mdio: anytype, addr: u5) !?Speed {
    try mdio.write(addr, 20, 16);
    const status = try mdio.read(addr, 30);
    return switch (status & 7) {
        1, 5 => .mbps_10,
        2, 6 => .mbps_100,
        else => null,
    };
}
