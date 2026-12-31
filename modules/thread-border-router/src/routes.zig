const ot_call = @import("ot_call.zig").call;
const std = @import("std");
const ot = @import("openthread").c;
const lw = @import("lw.zig");
const c = lw.api;
const thread_netif = @import("thread_netif.zig");

pub const Address = [16]u8;
pub const Prefix = struct {
    address: Address,
    length: u8,

    pub fn matches(self: Prefix, address: Address) bool {
        const whole = self.length / 8;
        if (!std.mem.eql(u8, self.address[0..whole], address[0..whole])) return false;
        const bits = self.length % 8;
        if (bits == 0) return true;
        const shift: u3 = @intCast(8 - bits);
        return self.address[whole] >> shift == address[whole] >> shift;
    }
};

pub const Entry = struct {
    prefix: Prefix,
    preference: i8 = 0,
    via: union(enum) {
        mesh_local,
        on_mesh,
        external_mesh,
        on_link,
        router: Address,
    },

    fn own(entry: Entry) bool {
        return switch (entry.via) {
            .mesh_local, .on_mesh => true,
            else => false,
        };
    }

    fn before(a: Entry, b: Entry) bool {
        if (a.prefix.length != b.prefix.length) return a.prefix.length > b.prefix.length;
        if (a.own() != b.own()) return a.own();
        return a.preference > b.preference;
    }

    fn retain(a: Entry, b: Entry) bool {
        if (a.own() != b.own()) return a.own();
        return a.before(b);
    }
};

pub const Table = struct {
    // At most 254 bytes of Thread Network Data, even if each Prefix TLV uses
    // no address bytes. A routable on-mesh prefix also needs a Border Router TLV.
    entries: [64]Entry = undefined,
    count: usize = 0,
    dropped: u32 = 0,

    pub fn insert(self: *Table, entry: Entry) void {
        if (self.count == self.entries.len) {
            var worst: usize = 0;
            for (self.entries[1..], 1..) |candidate, i| {
                if (self.entries[worst].retain(candidate)) worst = i;
            }
            self.dropped +|= 1;
            if (entry.retain(self.entries[worst])) self.entries[worst] = entry;
            return;
        }
        self.entries[self.count] = entry;
        self.count += 1;
    }

    pub fn remove_backbone(self: *Table) void {
        var count: usize = 0;
        for (self.entries[0..self.count]) |entry| {
            switch (entry.via) {
                .on_link, .router => continue,
                else => {},
            }
            self.entries[count] = entry;
            count += 1;
        }
        self.count = count;
    }

    pub fn equal(a: *const Table, b: *const Table) bool {
        return a.count == b.count and for (a.entries[0..a.count], b.entries[0..b.count]) |x, y| {
            if (!std.meta.eql(x, y)) break false;
        } else true;
    }

    pub fn lookup(self: *const Table, address: Address) ?*const Entry {
        var best: ?*const Entry = null;
        for (self.entries[0..self.count]) |*entry| {
            if (entry.prefix.matches(address) and (best == null or entry.before(best.?.*))) best = entry;
        }
        return best;
    }

    pub fn mesh_local(self: *const Table, address: Address) bool {
        for (self.entries[0..self.count]) |entry| {
            if (entry.via == .mesh_local and entry.prefix.matches(address)) return true;
        }
        return false;
    }

    pub fn on_mesh(self: *const Table, address: Address) bool {
        for (self.entries[0..self.count]) |entry| {
            if (entry.own() and entry.prefix.matches(address)) return true;
        }
        return false;
    }
};

pub fn collect(table: *Table, inst: *ot.otInstance, running: bool) void {
    table.* = .{};
    const ml = ot_call(ot.otThreadGetMeshLocalPrefix, .{inst}).*.m8;
    table.insert(.{ .prefix = .{ .address = ml ++ @as([8]u8, @splat(0)), .length = 64 }, .via = .mesh_local });
    var iter: ot.otNetworkDataIterator = ot.OT_NETWORK_DATA_ITERATOR_INIT;
    var pfx: ot.otIp6Prefix = undefined;
    var on_mesh: bool = undefined;
    while (ot_call(ot.microzig_ot_next_on_mesh, .{ inst, &iter, &pfx, &on_mesh }) == ot.OT_ERROR_NONE) {
        if (!on_mesh) continue;
        table.insert(.{ .prefix = prefix(pfx), .via = .on_mesh });
    }
    iter = ot.OT_NETWORK_DATA_ITERATOR_INIT;
    var preference: i8 = undefined;
    while (ot_call(ot.microzig_ot_next_external_route, .{ inst, &iter, &pfx, &preference }) == ot.OT_ERROR_NONE) {
        const p = prefix(pfx);
        if (running and (p.length == 0 or (p.length == 7 and p.address[0] & 0xfe == 0xfc))) continue;
        table.insert(.{ .prefix = p, .preference = preference, .via = .external_mesh });
    }
    if (!running) return;
    var iterator: ot.otBorderRoutingPrefixTableIterator = undefined;
    ot_call(ot.otBorderRoutingPrefixTableInitIterator, .{ inst, &iterator });
    var router: ot.otIp6Address = undefined;
    var on_link: bool = undefined;
    var lifetime: u32 = undefined;
    while (ot_call(ot.microzig_ot_next_infra_prefix, .{ inst, &iterator, &pfx, &router, &on_link, &preference, &lifetime }) == ot.OT_ERROR_NONE) {
        if (lifetime == 0) continue;
        table.insert(.{
            .prefix = prefix(pfx),
            .preference = preference,
            .via = if (on_link) .on_link else .{ .router = router.mFields.m8 },
        });
    }
    if (ot_call(ot.otBorderRoutingGetFavoredOnLinkPrefix, .{ inst, &pfx }) == ot.OT_ERROR_NONE and pfx.mLength != 0)
        table.insert(.{ .prefix = prefix(pfx), .via = .on_link });
}

fn prefix(p: ot.otIp6Prefix) Prefix {
    return .{ .address = p.mPrefix.mFields.m8, .length = p.mLength };
}

export fn microzig_thread_ip6_route(_: [*c]const c.ip6_addr_t, dest: [*c]const c.ip6_addr_t) [*c]c.netif {
    const self = thread_netif.router_for(null) orelse return null;
    const address = lw.bytes(dest);
    if (std.mem.eql(u8, &address, &(@as([15]u8, @splat(0)) ++ .{1}))) return null;
    var netif = c.netif_list;
    while (netif != null) : (netif = netif.*.next) {
        if (lw.has_address(netif, address)) return null;
    }
    const route = self.table.lookup(address) orelse return null;
    return switch (route.via) {
        .mesh_local, .on_mesh, .external_mesh => &self.thread,
        .on_link, .router => if (self.backbone_record.open()) self.backbone else null,
    };
}

export fn microzig_thread_nd6_get_gw(netif: [*c]c.netif, dest: [*c]const c.ip6_addr_t) [*c]const c.ip6_addr_t {
    const self = thread_netif.router_for(netif) orelse return null;
    if (!self.backbone_record.open()) return null;
    const route = self.table.lookup(lw.bytes(dest)) orelse return null;
    return switch (route.via) {
        .on_link => dest,
        .router => |router| ip: {
            self.next_hop = lw.address(router, self.backbone);
            break :ip &self.next_hop;
        },
        else => null,
    };
}

test "longest prefix, then preference, with an on-mesh tie taking precedence" {
    var table: Table = .{};
    const address: Address = .{ 0xfd, 1 } ++ @as([14]u8, @splat(0));
    table.insert(.{ .prefix = .{ .address = address, .length = 7 }, .preference = 1, .via = .on_link });
    table.insert(.{ .prefix = .{ .address = address, .length = 64 }, .preference = -1, .via = .{ .router = @splat(0) } });
    try std.testing.expect(table.lookup(address).?.via == .router);
    table.insert(.{ .prefix = .{ .address = address, .length = 64 }, .preference = 0, .via = .on_link });
    try std.testing.expect(table.lookup(address).?.via == .on_link);
    table.insert(.{ .prefix = .{ .address = address, .length = 64 }, .preference = -1, .via = .on_mesh });
    try std.testing.expect(table.lookup(address).?.via == .on_mesh);
}

test "a full table retains mesh-local and on-mesh prefixes" {
    var table: Table = .{};
    const mesh: Address = .{0xfd} ++ @as([15]u8, @splat(0));
    table.insert(.{ .prefix = .{ .address = mesh, .length = 64 }, .via = .mesh_local });
    for (0..table.entries.len + 10) |i| {
        const address: Address = .{ 0x20, @as(u8, @intCast(i)) } ++ @as([14]u8, @splat(0));
        table.insert(.{ .prefix = .{ .address = address, .length = 128 }, .via = .on_link });
    }
    try std.testing.expect(table.mesh_local(mesh));
    try std.testing.expectEqual(@as(u32, 11), table.dropped);
}
