const std = @import("std");
const routes = @import("routes.zig");

pub const header_length = 40;
pub const mtu = 1280;
pub const Header = struct {
    source: routes.Address,
    destination: routes.Address,
    next_header: u8,
    hop_limit: u8,

    pub fn parse(bytes: []const u8) ?Header {
        if (bytes.len < header_length or bytes[0] >> 4 != 6) return null;
        return .{
            .source = bytes[8..24].*,
            .destination = bytes[24..40].*,
            .next_header = bytes[6],
            .hop_limit = bytes[7],
        };
    }
};

pub fn link_local(address: routes.Address) bool {
    return address[0] == 0xfe and address[1] & 0xc0 == 0x80;
}

pub fn blocked(table: *const routes.Table, header: Header, own_thread_source: bool, own_input_dest: bool) bool {
    return own_thread_source or table.mesh_local(header.source) or table.mesh_local(header.destination) or
        (table.on_mesh(header.source) and !own_input_dest);
}

pub fn set_router_flag(icmp: []u8) void {
    if (icmp.len < 24 or icmp[0] != 136 or icmp[4] & 0x80 != 0) return;
    icmp[4] |= 0x80;
    // Update the one's-complement checksum for the bit we just set (RFC 1624).
    const old = std.mem.readInt(u16, icmp[2..4], .big);
    const sum = @as(u32, ~old) + 0x8000;
    const folded: u16 = @truncate((sum & 0xffff) + (sum >> 16));
    std.mem.writeInt(u16, icmp[2..4], ~folded, .big);
}

test "backbone rejects mesh-local endpoints and allows a routed mesh source only to a backbone address" {
    const mesh: routes.Address = .{ 0xfd, 1 } ++ @as([14]u8, @splat(0));
    const omr: routes.Address = .{ 0xfd, 2 } ++ @as([14]u8, @splat(0));
    const lan: routes.Address = .{ 0xfd, 3 } ++ @as([14]u8, @splat(0));
    var table: routes.Table = .{};
    table.insert(.{ .prefix = .{ .address = mesh, .length = 64 }, .via = .mesh_local });
    table.insert(.{ .prefix = .{ .address = omr, .length = 64 }, .via = .on_mesh });
    var hdr: Header = .{ .source = lan, .destination = mesh, .next_header = 58, .hop_limit = 64 };
    try std.testing.expect(blocked(&table, hdr, false, false));
    hdr.source = mesh;
    hdr.destination = lan;
    try std.testing.expect(blocked(&table, hdr, false, true));
    hdr.source = omr;
    try std.testing.expect(blocked(&table, hdr, false, false));
    try std.testing.expect(!blocked(&table, hdr, false, true));
    try std.testing.expect(blocked(&table, hdr, true, true));
}

test "set Router flag and update checksum for both forms of neighbour advertisement" {
    for ([_]u8{ 0, 0x40 }) |flags| {
        var icmp: [24]u8 = @splat(0);
        icmp[0] = 136;
        icmp[4] = flags;
        std.mem.writeInt(u16, icmp[2..4], ~((@as(u16, 136) << 8) + (@as(u16, flags) << 8)), .big);
        set_router_flag(&icmp);
        try std.testing.expectEqual(flags | 0x80, icmp[4]);
        var sum: u32 = 0;
        var index: usize = 0;
        while (index < icmp.len) : (index += 2) {
            sum += std.mem.readInt(u16, icmp[index..][0..2], .big);
        }
        try std.testing.expectEqual(@as(u32, 0xffff), (sum & 0xffff) + (sum >> 16));
    }
}
