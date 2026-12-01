const std = @import("std");
const shared = @import("shared-registers");

/// Call with interrupts masked. IDF v6.1.1 bt/controller/{esp32h2,esp32c6}/bt.c
/// esp_reset_modem pulses BT MAC (bit 16) and BT baseband (bit 18).
pub inline fn pulse(register: anytype) void {
    const Fields = @TypeOf(register.read());
    comptime {
        std.debug.assert(@bitOffsetOf(Fields, "RST_BTMAC") == 16);
        std.debug.assert(@bitOffsetOf(Fields, "RST_BTBB") == 18);
    }
    shared.modify(register, .{ .RST_BTMAC = 1, .RST_BTBB = 1 });
    shared.modify(register, .{ .RST_BTMAC = 0, .RST_BTBB = 0 });
}

test "modem reset pulses MAC and baseband together and preserves other bits" {
    const Register = struct {
        const Fields = packed struct(u32) {
            low: u16,
            RST_BTMAC: u1,
            RST_BTBB_APB: u1,
            RST_BTBB: u1,
            high: u13,
        };
        value: u32 = 0x8002_8000,
        writes: [2]u32 = undefined,
        count: usize = 0,

        pub fn read(self: *@This()) Fields {
            return @bitCast(self.value);
        }

        pub fn write_raw(self: *@This(), value: u32) void {
            self.writes[self.count] = value;
            self.count += 1;
            self.value = value;
        }
    };
    var reg: Register = .{};
    pulse(&reg);
    try std.testing.expectEqual(2, reg.count);
    try std.testing.expectEqual([2]u32{ 0x8007_8000, 0x8002_8000 }, reg.writes);
}
