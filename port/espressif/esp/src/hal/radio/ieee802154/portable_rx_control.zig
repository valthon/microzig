//! The receive bits of the MAC's CTRL_CFG, apart from the register access so
//! that host tests can check them.
const std = @import("std");
const wire = @import("wire/frame.zig");

pub const Control = struct {
    HW_AUTO_ACK_TX_EN: u1,
    HW_ENHANCE_ACK_TX_EN: u1,
    HW_AUTO_ACK_RX_EN: u1 = 0,
    PAN_COORDINATOR: u1,
    PROMISCUOUS_MODE: u1,
    AUTOPEND_ENHANCE: u1 = 0,
    /// Set with `PAN_COORDINATOR` on the H2. That bit admits frames without a
    /// destination address, but alone it makes the H2's MAC drop every version 2
    /// frame that names no source PAN, also those addressed to us. With this bit
    /// the MAC admits them all, and version 2 frames without a destination from
    /// other PANs too: `wire.receive` refuses what is not ours. Measured on the
    /// ESP32-H2.
    /// Espressif does not document the bit: ESP-IDF v6.1.1 never writes it and
    /// calls it `FILTER_ENHANCE` (soc/esp32h2/register/soc/ieee802154_reg.h)
    /// and `filter_enhance_dis` (ieee802154_struct.h).
    FILTER_ENHANCE: u1,
    MAC_INF0_ENABLE: u1 = 1,
    MAC_INF1_ENABLE: u1 = 0,
    MAC_INF2_ENABLE: u1 = 0,
    MAC_INF3_ENABLE: u1 = 0,

    pub inline fn init(comptime is_h2: bool, auto_ack: bool, filter: wire.Filter) Control {
        return .{
            .HW_AUTO_ACK_TX_EN = @intFromBool(auto_ack),
            .HW_ENHANCE_ACK_TX_EN = @intFromBool(auto_ack),
            .PAN_COORDINATOR = @intFromBool(filter.coordinator),
            .PROMISCUOUS_MODE = @intFromBool(filter.promiscuous),
            .FILTER_ENHANCE = @intFromBool(is_h2 and filter.coordinator),
        };
    }

    /// The control register after a write to a register that held `before`.
    fn over(self: Control, before: u32) u32 {
        // ESP-IDF v6.1.1 soc/esp32{c6,h2}/register/soc/ieee802154_reg.h.
        const offsets = .{
            .HW_AUTO_ACK_TX_EN = 0,
            .HW_ENHANCE_ACK_TX_EN = 1,
            .HW_AUTO_ACK_RX_EN = 3,
            .PAN_COORDINATOR = 6,
            .PROMISCUOUS_MODE = 7,
            .AUTOPEND_ENHANCE = 12,
            .FILTER_ENHANCE = 14,
            .MAC_INF0_ENABLE = 28,
            .MAC_INF1_ENABLE = 29,
            .MAC_INF2_ENABLE = 30,
            .MAC_INF3_ENABLE = 31,
        };
        var value = before;
        inline for (@typeInfo(Control).@"struct".field_names) |name| {
            const bit = @as(u32, 1) << @field(offsets, name);
            value = if (@field(self, name) == 1) value | bit else value & ~bit;
        }
        return value;
    }
};

test "the coordinator filter of the H2 also sets the bit that admits version 2 frames without a source PAN" {
    const Case = struct { filter: wire.Filter, auto_ack: bool = true, bits: u32 };
    const cases = [_]Case{
        .{ .filter = .{}, .bits = 0x1000_0003 },
        .{ .filter = .{ .coordinator = true }, .bits = 0x1000_0043 },
        .{ .filter = .{ .promiscuous = true }, .auto_ack = false, .bits = 0x1000_0080 },
    };
    inline for (.{ false, true }) |is_h2| for (cases) |case| {
        const extra: u32 = if (is_h2 and case.filter.coordinator) 1 << 14 else 0;
        const control: Control = .init(is_h2, case.auto_ack, case.filter);
        // Leaving the setting clears what it set, and other bits stay.
        const other = 0x0208_8000;
        const before: Control = .init(is_h2, true, .{ .coordinator = true });
        try std.testing.expectEqual(other | case.bits | extra, control.over(before.over(other)));
    };
}
