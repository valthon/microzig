//! Additional clock owners in the C6 IEEE 802.15.4 pair.
const std = @import("std");
const microzig = @import("microzig");
const trace = @import("ieee802154_coex_trace.zig");
const shared = @import("shared-registers");
const Users = @import("shared_clocks.zig").Users;
const p = microzig.chip.peripherals;

// Use the same mask as the protocol clock votes and private gate updates.
var arbiter_owned = false;
var temporary_zb_owned = false;
var temporary_reset_owned = false;

pub fn set_arbiter(users: *const Users, enabled: bool) bool {
    const cs = microzig.interrupt.enter_critical_section();
    defer cs.leave();
    arbiter_owned = enabled;
    const wanted = arbiter_gate(users.*);
    const before = if (trace.enabled) p.MODEM_LPCON.CLK_CONF.raw else 0;
    shared.modify(&p.MODEM_LPCON.CLK_CONF, .{ .CLK_COEX_EN = wanted });
    trace.record(.arbiter_gate, &p.MODEM_LPCON.CLK_CONF, 2, before);
    return p.MODEM_LPCON.CLK_CONF.read().CLK_COEX_EN == wanted;
}

pub inline fn arbiter_gate(users: Users) u1 {
    return users.coex() | @as(u1, @intFromBool(arbiter_owned or temporary_reset_owned));
}

pub const ZbGateProof = struct { expected: u2, actual: u2 };

pub fn set_temporary_zb(users: *const Users, enabled: bool) linksection(".iram1.esp154") ?ZbGateProof {
    const cs = microzig.interrupt.enter_critical_section();
    defer cs.leave();
    temporary_zb_owned = enabled;
    apply_zb(users);
    asm volatile ("fence iorw, iorw" ::: .{ .memory = true });
    const expected = zb_expected(users.*);
    const actual = zb_actual();
    return if (actual == expected) null else .{ .expected = expected, .actual = actual };
}

inline fn zb_expected(users: Users) u2 {
    const gate: u2 = zb_gate(users);
    return gate << 1 | gate;
}

inline fn zb_actual() u2 {
    const clocks = p.MODEM_SYSCON.CLK_CONF.read();
    return @as(u2, clocks.CLK_ZB_APB_EN) << 1 | clocks.CLK_ZB_MAC_EN;
}

inline fn apply_zb(users: *const Users) void {
    const on = zb_gate(users.*);
    const before = if (trace.enabled) p.MODEM_SYSCON.CLK_CONF.raw else 0;
    shared.modify(&p.MODEM_SYSCON.CLK_CONF, .{ .CLK_ZB_APB_EN = on, .CLK_ZB_MAC_EN = on });
    const mask = @as(u32, 1) << @bitOffsetOf(@TypeOf(p.MODEM_SYSCON.CLK_CONF.read()), "CLK_ZB_APB_EN") |
        @as(u32, 1) << @bitOffsetOf(@TypeOf(p.MODEM_SYSCON.CLK_CONF.read()), "CLK_ZB_MAC_EN");
    trace.record(.temporary_zb, &p.MODEM_SYSCON.CLK_CONF, mask, before);
}

pub inline fn zb_gate(users: Users) u1 {
    return @intFromBool(users.ieee802154 != 0 or temporary_zb_owned or temporary_reset_owned);
}

pub inline fn bt_gate(users: Users) u1 {
    return users.bt() | @as(u1, @intFromBool(temporary_reset_owned));
}

pub fn set_temporary_reset(users: *const Users, enabled: bool) bool {
    const cs = microzig.interrupt.enter_critical_section();
    defer cs.leave();
    temporary_reset_owned = enabled;
    const bt = bt_gate(users.*);
    const bt_register = &p.MODEM_SYSCON.CLK_CONF1;
    const bt_before = if (trace.enabled) bt_register.raw else 0;
    shared.modify(bt_register, .{ .CLK_BT_EN = bt, .CLK_BT_APB_EN = bt });
    const ClockFields = @TypeOf(bt_register.read());
    const bt_mask = @as(u32, 1) << @bitOffsetOf(ClockFields, "CLK_BT_EN") |
        @as(u32, 1) << @bitOffsetOf(ClockFields, "CLK_BT_APB_EN");
    trace.record(.temporary_bt, bt_register, bt_mask, bt_before);
    const arbiter = arbiter_gate(users.*);
    const arbiter_before = if (trace.enabled) p.MODEM_LPCON.CLK_CONF.raw else 0;
    shared.modify(&p.MODEM_LPCON.CLK_CONF, .{ .CLK_COEX_EN = arbiter });
    trace.record(.arbiter_gate, &p.MODEM_LPCON.CLK_CONF, 2, arbiter_before);
    apply_zb(users);
    asm volatile ("fence iorw, iorw" ::: .{ .memory = true });
    const bt_readback = p.MODEM_SYSCON.CLK_CONF1.read();
    return verify("MODEM_SYSCON.CLK_CONF1.CLK_BT_EN", bt, bt_readback.CLK_BT_EN) and
        verify("MODEM_SYSCON.CLK_CONF1.CLK_BT_APB_EN", bt, bt_readback.CLK_BT_APB_EN) and
        verify("MODEM_LPCON.CLK_CONF.CLK_COEX_EN", arbiter, p.MODEM_LPCON.CLK_CONF.read().CLK_COEX_EN) and
        verify("MODEM_SYSCON.CLK_CONF.ZB", zb_expected(users.*), zb_actual());
}

noinline fn verify(register: []const u8, expected: u32, actual: u32) bool {
    if (expected == actual) return true;
    std.log.err("COEX clock check={s} expected=0x{x} actual=0x{x}", .{ register, expected, actual });
    return false;
}
