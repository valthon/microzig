const std = @import("std");

pub const Action = enum { wait, start, stop, restart };

// DHCP_STATE_OFF in lwIP's lwip/prot/dhcp.h.
const state_off = 0;

pub fn running(state: ?u8) bool {
    return (state orelse state_off) != state_off;
}

pub fn action(state: ?u8, admin_up: bool, carrier: bool, restart: bool) Action {
    const active = running(state);
    if (!admin_up) return if (active) .stop else .wait;
    if (active and restart) return if (carrier) .restart else .stop;
    if (carrier and !active) return .start;
    return .wait;
}

pub fn Server(comptime Address: type, comptime equal: fn (*const Address, *const Address) bool) type {
    return struct {
        const Self = @This();
        manual: Address = undefined,
        leased: ?Address = null,

        pub fn bound(self: *Self, previous: Address, offered: Address) void {
            const was_leased = if (self.leased) |leased| equal(&previous, &leased) else false;
            if (!was_leased) self.manual = previous;
            self.leased = if (equal(&offered, &self.manual)) null else offered;
        }

        pub fn reset(self: *Self, current: Address) ?Address {
            const leased = self.leased orelse return null;
            self.leased = null;
            return if (equal(&current, &leased)) self.manual else null;
        }
    };
}

test "carrier loss keeps the DHCP client running" {
    try std.testing.expectEqual(.start, action(null, true, true, false));
    try std.testing.expectEqual(.wait, action(1, true, false, false));
    try std.testing.expectEqual(.wait, action(1, true, true, false));
    try std.testing.expectEqual(.stop, action(1, false, true, false));
}

test "an administrative down and up between polls restarts DHCP" {
    try std.testing.expectEqual(.restart, action(1, true, true, true));
    try std.testing.expectEqual(.stop, action(1, true, false, true));
}

fn same(a: *const u32, b: *const u32) bool {
    return a.* == b.*;
}

test "a LAN reset restores manually configured DNS and removes lease DNS" {
    var manual: Server(u32, same) = .{ .manual = 1 };
    var empty: Server(u32, same) = .{ .manual = 0 };
    manual.bound(1, 2);
    empty.bound(0, 3);
    try std.testing.expectEqual(@as(?u32, 1), manual.reset(2));
    try std.testing.expectEqual(@as(?u32, 0), empty.reset(3));
    try std.testing.expectEqual(@as(?u32, null), empty.reset(0));
    manual.bound(1, 2);
    try std.testing.expectEqual(@as(?u32, null), manual.reset(4));
    manual.bound(4, 5);
    manual.bound(6, 7);
    try std.testing.expectEqual(@as(?u32, 6), manual.reset(7));
}

test "an internally stopped DHCP client is restarted when carrier allows it" {
    var state: u8 = 1;
    try std.testing.expectEqual(.wait, action(state, true, true, false));
    state = state_off;
    try std.testing.expectEqual(.wait, action(state, true, false, false));
    try std.testing.expectEqual(.start, action(state, true, true, false));
}
