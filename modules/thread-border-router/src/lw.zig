const std = @import("std");
const packet = @import("packet.zig");
const c = @import("lwip").c;
const routes = @import("routes.zig");

pub const api = c;

// The shared lwIP bindings omit the ND and MLD headers.
pub extern fn nd6_cleanup_netif(netif: *c.netif) void;
pub extern fn nd6_restart_netif(netif: *c.netif) void;
pub const PrefixEntry = extern struct {
    prefix: c.ip6_addr_t,
    netif: ?*c.netif,
    invalidation_timer: u32,
};
pub extern var prefix_list: [c.LWIP_ND6_NUM_PREFIXES]PrefixEntry;
pub extern fn nd6_clear_destination_cache() void;
pub extern fn mld6_joingroup_netif(netif: *c.netif, address: *const c.ip6_addr_t) c.err_t;
pub extern fn mld6_leavegroup_netif(netif: *c.netif, address: *const c.ip6_addr_t) c.err_t;

pub fn bytes(ip: *const c.ip6_addr_t) routes.Address {
    return @bitCast(ip.addr);
}

pub fn address(ip: routes.Address, netif: *const c.netif) c.ip6_addr_t {
    var result: c.ip6_addr_t = .{ .addr = @bitCast(ip) };
    if (@hasField(c.ip6_addr_t, "zone")) {
        const local = packet.link_local(ip);
        const scoped_group = ip[0] == 0xff and (ip[1] & 0xf == 1 or ip[1] & 0xf == 2);
        result.zone = if (local or scoped_group) c.netif_get_index(netif) else 0;
    }
    return result;
}

pub fn ip6(ip: *const c.ip_addr_t) *const c.ip6_addr_t {
    return if (@hasField(c.ip_addr_t, "u_addr")) &ip.u_addr.ip6 else ip;
}

pub fn ip6_as_ip(ip: c.ip6_addr_t) c.ip_addr_t {
    return if (@hasField(c.ip_addr_t, "u_addr")) .{
        .u_addr = .{ .ip6 = ip },
        .type = c.IPADDR_TYPE_V6,
    } else ip;
}

pub fn has_address(netif: *const c.netif, ip: routes.Address) bool {
    for (&netif.ip6_addr, netif.ip6_addr_state) |*candidate, state| {
        if (valid(state) and std.mem.eql(u8, &bytes(ip6(candidate)), &ip)) return true;
    }
    return false;
}

pub fn valid(state: u8) bool {
    return state & c.IP6_ADDR_VALID != 0;
}

pub fn invalidate_address(netif: *c.netif, slot: usize) void {
    set_static_lifetimes(netif, slot);
    c.netif_ip6_addr_set_state(netif, @intCast(slot), c.IP6_ADDR_INVALID);
}

pub fn set_static_lifetimes(netif: *c.netif, slot: usize) void {
    netif.ip6_addr_valid_life[slot] = c.IP6_ADDR_LIFE_STATIC;
    netif.ip6_addr_pref_life[slot] = c.IP6_ADDR_LIFE_STATIC;
}
