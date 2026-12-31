const std = @import("std");
const router = @import("root.zig");
const openthread = @import("openthread");
const ot = openthread.c;
const abi = openthread.abi;
const c = router.Lwip;
const sim = @import("sim");
const kv = @import("microzig").drivers.kv_store;
const packet = @import("packet.zig");
const infra = @import("infra.zig");
const Address = @import("routes.zig").Address;

extern fn microzig_thread_ip6_route(source: *const c.ip6_addr_t, dest: *const c.ip6_addr_t) [*c]c.netif;
extern fn thread_fixture_add_off_mesh_prefix(instance: *ot.otInstance, address: *const ot.otIp6Address) ot.otError;
extern fn nd6_find_route(address: *const c.ip6_addr_t) [*c]c.netif;
extern var tcp_active_pcbs: [*c]c.tcp_pcb;

extern fn microzig_thread_nd6_get_gw(netif: *c.netif, dest: *const c.ip6_addr_t) [*c]const c.ip6_addr_t;

const Flash = kv.TestFlash(4, 4, 4096);
const sectors = 5;
const Store = kv.Store(*Flash, openthread.settings.Key, openthread.settings.store_options(*Flash, sectors, .{}));
const Node = openthread.Node(.{ .Settings = Store });
const second = 1_000_000;
var now_ms: u32 = 0;
var random: std.Random.DefaultPrng = .init(12);

var port_seeds: []const u32 = &.{};
export fn lwip_rand() u32 {
    if (port_seeds.len != 0) {
        const seed = port_seeds[0];
        port_seeds = port_seeds[1..];
        return seed;
    }
    return random.random().int(u32);
}

export fn lwip_sys_now() u32 {
    return now_ms;
}

fn entropy(bytes: []u8) error{EntropyUnavailable}!void {
    random.random().bytes(bytes);
}

fn fatal(cause: openthread.FatalCause) noreturn {
    @panic(@tagName(cause));
}

fn ok(result: ot.otError) !void {
    if (result != ot.OT_ERROR_NONE) std.debug.print("OpenThread error {s}\n", .{ot.otThreadErrorToString(result)});
    try std.testing.expectEqual(@as(ot.otError, ot.OT_ERROR_NONE), result);
}

const Device = struct {
    bytes: [sectors * Flash.erase_size]u8 = @splat(0xff),
    flash: Flash = undefined,
    radio: *sim.SimRadio = undefined,
    node: Node = undefined,

    fn init(self: *Device, medium: *sim.Medium, id: u8) !void {
        self.radio = medium.add_radio(.{});
        self.flash = .{ .mem = &self.bytes };
        try self.node.init(.{
            .radio = self.radio.radio(),
            .clock = self.radio.clock_device(),
            .flash = &self.flash,
            .entropy = entropy,
            .eui64 = .{ 2, 0, 0, 0, 0, 0, 0, id },
            .fatal = fatal,
        });
    }

    fn free_buffers(self: *Device) u16 {
        const scope = self.node.enter();
        defer scope.leave();
        var info: ot.otBufferInfo = undefined;
        ot.otMessageGetBufferInfo(self.node.instance, &info);
        // CoAP’s duplicate-response cache is unrelated to IPv6 packet ownership.
        return info.mFreeBuffers + info.mCoapQueue.mNumBuffers;
    }

    fn deinit(self: *Device) void {
        const scope = self.node.enter();
        const instance = self.node.instance;
        if (ot.otThreadSetEnabled(instance, false) != ot.OT_ERROR_NONE) @panic("disable Thread failed");
        if (ot.otIp6SetEnabled(instance, false) != ot.OT_ERROR_NONE) @panic("disable IPv6 failed");
        if (ot.otLinkSetEnabled(instance, false) != ot.OT_ERROR_NONE) @panic("disable Thread link failed");
        scope.leave();
        self.node.deinit() catch @panic("simulated node stayed busy");
    }

    fn mesh_local(self: *Device) Address {
        const scope = self.node.enter();
        defer scope.leave();
        return ot.otThreadGetMeshLocalEid(self.node.instance).*.mFields.m8;
    }

    fn omr(self: *Device) ?Address {
        const scope = self.node.enter();
        defer scope.leave();
        var next = abi.otIp6GetUnicastAddresses(self.node.instance);
        while (next) |addr| : (next = addr.mNext) {
            if (addr.flags.preferred and !addr.flags.mesh_local and !packet.link_local(addr.mAddress.mFields.m8)) return addr.mAddress.mFields.m8;
        }
        return null;
    }
};

const lan_source: Address = .{ 0xfd, 0x70 } ++ @as([13]u8, @splat(0)) ++ .{9};
const lan_link: Address = .{ 0xfe, 0x80 } ++ @as([13]u8, @splat(0)) ++ .{9};

fn clock(_: ?*anyopaque) u64 {
    return lwip_sys_now();
}

const mdns_group: Address = .{ 0xff, 2 } ++ @as([13]u8, @splat(0)) ++ .{0xfb};

const site_group: Address = .{ 0xff, 5 } ++ @as([13]u8, @splat(0)) ++ .{0xed};

const Lan = struct {
    netif: c.netif = undefined,
    adv: [1500]u8 = undefined,
    adv_len: usize = 0,
    advertisements: usize = 0,
    advertised_ms: u32 = 0,
    core_wait_ms: u32 = 0,
    reject_advertisements: usize = 0,
    translated: [64]u8 = @splat(0),
    request: [256]u8 = @splat(0),
    request_len: usize = 0,
    echo_len: u16 = 0,
    echo_data: [packet.mtu - 48]u8 = undefined,
    echo_replies: u32 = 0,
    traffic_class: u8 = 0,
    mesh_echo: bool = false,
    too_big: u32 = 0,
    na_flags: u8 = 0,
    na_checksum: u16 = 0,
    locked: bool = false,
    accepted: [*c]c.tcp_pcb = null,
    syn_ack: ?u32 = null,
    tcp_bytes: usize = 0,
    return_on_unlock: ?u32 = null,
    duplicate_stop_after_pop: bool = false,
    reset_on_lock: usize = 0,
    route_probe: ?c.ip6_addr_t = null,
    stale_probe: bool = false,
    reopened_during_reset: bool = false,
    tx_attempts: usize = 0,
    site_frames: usize = 0,
    site_packet: [56]u8 = @splat(0),
    refuse_output: bool = false,
    reject_dns: bool = false,
    refuse_unicast: bool = false,
    mdns_ipv4: usize = 0,
    legacy_answers: usize = 0,
    mdns_unicast6: usize = 0,
    contract_sends: usize = 0,
    contract_source: Address = undefined,
    admin_resets: usize = 0,
    router_solicitations: usize = 0,
    ns_target: Address = @splat(0),
    dad_solicitations: usize = 0,
    answer_from: ?Address = null,
    answer_prefix: Address = undefined,
    answer_pending: bool = false,
    rejected_ra: [1500]u8 = undefined,
    rejected_ra_len: usize = 0,
    identical_retry: bool = false,
    mdns_replies: usize = 0,
    discovery_questions: usize = 0,
    mdns_meshcop: bool = false,
    // One bit per family that advertised a positive SRV with the bound port.
    agent_ports: [2]u16 = .{ 0, 0 },
    agent_families: [2]u8 = .{ 0, 0 },
    advertised: [256]bool = @splat(false),
    mdns_pan: [8]u8 = @splat(0),
    mdns_service: bool = false,
    matter_seen: [26][6]bool = @splat(@splat(false)),
    mdns_fixture_address: bool = false,
    fixture_key: bool = false,
    mdns_goodbyes: usize = 0,
    agent_goodbyes: usize = 0,
    dns_answers: usize = 0,
    upstream: [1024]u8 = undefined,
    upstream_len: usize = 0,
    upstream_port: u16 = 0,
    upstream_client: Address = undefined,
    upstream_server: Address = undefined,
    udp_hops: u8 = 255,
    udp_ecn: u2 = 0,
    udp_wrong_length: bool = false,
    udp_zero_checksum: bool = false,

    fn init(self: *Lan) !void {
        try std.testing.expect(c.netif_add_noaddr(&self.netif, self, init_netif, c.ip6_input) != null);
        c.netif_set_default(&self.netif);
        c.netif_create_ip6_linklocal_address(&self.netif, 1);
        c.netif_ip6_addr_set_state(&self.netif, 0, c.IP6_ADDR_PREFERRED);
        const local = .{ 0xfd, 0x70 } ++ @as([13]u8, @splat(0)) ++ .{1};
        var slot: i8 = undefined;
        const ip = @import("lw.zig").address(local, &self.netif);
        try std.testing.expectEqual(@as(c.err_t, c.ERR_OK), c.netif_add_ip6_address(&self.netif, &ip, &slot));
        c.netif_ip6_addr_set_state(&self.netif, slot, c.IP6_ADDR_PREFERRED);
        c.netif_set_up(&self.netif);
        c.netif_set_link_up(&self.netif);
    }

    fn accept_tcp(context: ?*anyopaque, pcb: [*c]c.tcp_pcb, status: c.err_t) callconv(.c) c.err_t {
        const lan: *Lan = @ptrCast(@alignCast(context.?));
        if (status == c.ERR_OK) lan.accepted = pcb;
        return status;
    }

    fn tcp_data(context: ?*anyopaque, pcb: [*c]c.tcp_pcb, p: [*c]c.pbuf, _: c.err_t) callconv(.c) c.err_t {
        const lan: *Lan = @ptrCast(@alignCast(context.?));
        if (p != null) {
            lan.tcp_bytes += p.*.tot_len;
            c.tcp_recved(pcb, p.*.tot_len);
            _ = c.pbuf_free(p);
        }
        return c.ERR_OK;
    }

    fn tcp_input(self: *Lan, destination: Address, flags: u8, sequence: u32, ack: u32) !void {
        var bytes: [21]u8 = @splat(0);
        const segment = bytes[0..@as(usize, if (flags & 8 != 0) 21 else 20)];
        std.mem.writeInt(u16, segment[0..2], 42000, .big);
        std.mem.writeInt(u16, segment[2..4], 16501, .big);
        std.mem.writeInt(u32, segment[4..8], sequence, .big);
        std.mem.writeInt(u32, segment[8..12], ack, .big);
        segment[12] = 0x50;
        segment[13] = flags;
        std.mem.writeInt(u16, segment[14..16], 4096, .big);
        std.mem.writeInt(u16, segment[16..18], infra.transport_checksum(lan_source, destination, segment, 6), .big);
        try self.inject(lan_source, destination, 6, 64, segment);
    }

    fn init_netif(netif: [*c]c.netif) callconv(.c) c.err_t {
        netif.*.name = .{ 'l', 'n' };
        netif.*.hwaddr_len = 6;
        netif.*.hwaddr = .{ 2, 0, 0, 0, 0, 1 };
        netif.*.mtu = 1500;
        netif.*.flags = (c.NETIF_FLAG_MLD6 | c.NETIF_FLAG_IGMP) | c.NETIF_FLAG_ETHERNET;
        netif.*.ip6_autoconfig_enabled = 1;
        netif.*.output_ip6 = c.ethip6_output;
        netif.*.output = c.etharp_output;
        netif.*.linkoutput = capture;
        return c.ERR_OK;
    }

    fn capture(netif: [*c]c.netif, p: [*c]c.pbuf) callconv(.c) c.err_t {
        const self: *Lan = @ptrCast(@alignCast(netif.*.state));
        self.tx_attempts += 1;
        for (&allocations) |*entry| if (entry.ptr == @as(?*anyopaque, @ptrCast(p))) {
            entry.handed = true;
        };
        if (self.refuse_output) return c.ERR_IF;
        var bytes: [1500]u8 = undefined;
        const len = c.pbuf_copy_partial(p, &bytes, bytes.len, 14);
        if (len != 0 and bytes[0] >> 4 == 4) {
            if (len >= 28 and len <= 64 and bytes[19] == 9) @memcpy(self.translated[0..len], bytes[0..len]);
            if (len >= 28 and bytes[9] == 17 and std.mem.readInt(u16, bytes[20..22], .big) == 5353) {
                self.mdns_ipv4 += 1;
                self.records(bytes[28..len], 1);
                if (std.mem.readInt(u16, bytes[22..24], .big) == 5454 and std.mem.eql(u8, bytes[16..20], &.{ 192, 0, 2, 9 }) and
                    bytes[30] & 0x80 != 0 and std.mem.readInt(u16, bytes[32..34], .big) == 1 and std.mem.readInt(u16, bytes[34..36], .big) != 0)
                    self.legacy_answers += 1;
            }
            return c.ERR_OK;
        }
        const hdr = packet.Header.parse(bytes[0..len]) orelse return c.ERR_VAL;
        if (hdr.next_header == 17 and len >= 52 and len <= 304 and std.mem.eql(u8, bytes[40..44], "\x02\x22\x02\x23")) {
            self.request_len = len - 48;
            @memcpy(self.request[0..self.request_len], bytes[48..len]);
        }
        if (len == self.site_packet.len and hdr.destination[0] == 255 and std.mem.eql(u8, &hdr.destination, &site_group))
            self.site_packet = bytes[0..56].*;
        if (hdr.next_header == 17 and len == 49 and bytes[48] == 0x5a and hdr.hop_limit == 63 and std.mem.eql(u8, &hdr.destination, &site_group)) self.site_frames += 1;
        if (hdr.next_header == 6 and len >= 60 and bytes[53] & 0x12 == 0x12)
            self.syn_ack = std.mem.readInt(u32, bytes[44..48], .big);
        if (hdr.next_header == 17 and len >= 48 and std.mem.readInt(u16, bytes[42..44], .big) == udp_contract_send_port) {
            self.contract_sends += 1;
            self.contract_source = hdr.source;
        }
        if (hdr.next_header == 17 and len >= 60) {
            const payload = bytes[48..len];
            const port = std.mem.readInt(u16, bytes[42..44], .big);
            if (port == 5353 and payload[2] & 0x80 == 0 and std.mem.indexOf(u8, payload, "\x05_test") != null)
                self.discovery_questions += 1;
            if (port == 5353 and hdr.destination[0] != 0xff) self.mdns_unicast6 += 1;
            if (port == 45999 and payload[2] & 0x80 != 0 and std.mem.eql(u8, payload[0..2], query_wire[0..2])) self.dns_answers += 1;
            if (port == 53 and self.reject_dns) return c.ERR_IF;
            if (port == 53 and payload.len <= self.upstream.len) {
                self.upstream_len = payload.len;
                self.upstream_port = std.mem.readInt(u16, bytes[40..42], .big);
                self.upstream_client = hdr.source;
                self.upstream_server = hdr.destination;
                @memcpy(self.upstream[0..payload.len], payload);
            }
            if (std.mem.readInt(u16, bytes[40..42], .big) == 5353 and payload[2] & 0x80 != 0) {
                self.mdns_replies += 1;
                var offset: usize = 0;
                while (std.mem.indexOfPos(u8, payload, offset, "12345678901234")) |pos| {
                    offset = pos + 14;
                    if (pos < 3 or payload[pos - 3] != 16) continue;
                    const host = payload[pos - 2] -% 'a';
                    const service = payload[pos - 1] -% '0';
                    if (host < 26 and service < 6) self.matter_seen[host][service] = true;
                }
                if (std.mem.indexOf(u8, payload, &lan_source) != null) self.mdns_fixture_address = true;
                self.records(payload, 2);
                if (std.mem.indexOf(u8, payload, "\x08_meshcop") != null) if (std.mem.indexOf(u8, payload, "\x0bxp=")) |txt| {
                    if (txt + 12 <= payload.len) {
                        self.mdns_meshcop = true;
                        self.mdns_pan = payload[txt + 4 ..][0..8].*;
                    }
                };
                if (std.mem.indexOf(u8, payload, "MeshFixture") != null) {
                    self.mdns_service = true;
                }
            }
        }
        if (hdr.next_header != 58 or len < 48) return c.ERR_OK;
        switch (bytes[40]) {
            134 => {
                if (self.reject_advertisements != 0) {
                    self.reject_advertisements -= 1;
                    if (self.rejected_ra_len == 0) {
                        @memcpy(self.rejected_ra[0..len], bytes[0..len]);
                        self.rejected_ra_len = len;
                    }
                    return c.ERR_MEM;
                }
                if (self.rejected_ra_len != 0) {
                    self.identical_retry = std.mem.eql(u8, self.rejected_ra[0..self.rejected_ra_len], bytes[0..len]);
                    self.rejected_ra_len = 0;
                }
                self.advertisements += 1;
                self.advertised_ms = now_ms;
                @memcpy(self.adv[0..len], bytes[0..len]);
                self.adv_len = len;
            },
            129 => if (std.mem.eql(u8, &hdr.destination, &lan_source)) {
                self.echo_len = p.*.tot_len - 14;
                @memcpy(self.echo_data[0 .. len - 48], bytes[48..len]);
                self.echo_replies += 1;
            },
            133 => {
                self.router_solicitations += 1;
                if (self.answer_from != null) self.answer_pending = true;
            },
            135 => if (std.mem.eql(u8, &hdr.source, &(@as(Address, @splat(0))))) {
                self.dad_solicitations += 1;
            } else if (len >= 64 and hdr.destination[0] == 0xff) {
                self.ns_target = bytes[48..64].*;
            },
            136 => if (len >= 64) {
                self.na_flags = bytes[44];
                self.na_checksum = infra.checksum(hdr.source, hdr.destination, bytes[40..len]);
            },
            2 => self.too_big = std.mem.readInt(u32, bytes[44..48], .big),
            else => {},
        }
        return c.ERR_OK;
    }

    fn udp(self: *Lan, source: Address, destination: Address, source_port: u16, destination_port: u16, data: []const u8) !void {
        var bytes: [1500 - 40]u8 = undefined;
        const segment = bytes[0 .. 8 + data.len];
        std.mem.writeInt(u16, segment[0..2], source_port, .big);
        std.mem.writeInt(u16, segment[2..4], destination_port, .big);
        std.mem.writeInt(u16, segment[4..6], @intCast(segment.len + @intFromBool(self.udp_wrong_length)), .big);
        segment[6..8].* = .{ 0, 0 };
        @memcpy(segment[8..], data);
        const checksum = infra.transport_checksum(source, destination, segment, 17);
        if (!self.udp_zero_checksum) std.mem.writeInt(u16, segment[6..8], if (checksum == 0) 0xffff else checksum, .big);
        try self.inject(source, destination, 17, self.udp_hops, segment);
    }

    fn records(self: *Lan, payload: []const u8, family: u8) void {
        if (payload.len < 12 or payload[2] & 0x80 == 0) return;
        var pos: usize = 12;
        for (0..4) |section| {
            const count = std.mem.readInt(u16, payload[4 + 2 * section ..][0..2], .big);
            for (0..count) |_| {
                while (pos < payload.len) {
                    const label = payload[pos];
                    pos += 1;
                    if (label == 0) break;
                    if (label >= 192) {
                        pos += 1;
                        break;
                    }
                    pos += label;
                }
                if (section == 0) {
                    pos += 4;
                    continue;
                }
                if (pos + 10 > payload.len) return;
                const kind = std.mem.readInt(u16, payload[pos..][0..2], .big);
                const ttl = std.mem.readInt(u32, payload[pos + 4 ..][0..4], .big);
                const len = std.mem.readInt(u16, payload[pos + 8 ..][0..2], .big);
                pos += 10;
                if (pos + len > payload.len) return;
                const data = payload[pos..][0..len];
                pos += len;
                if (ttl == 0) {
                    if (section == 1 and std.mem.indexOf(u8, payload, "MeshFixture") != null) self.mdns_goodbyes += 1;
                    if (section == 1 and std.mem.indexOf(u8, payload, "\x08_meshcop") != null) self.agent_goodbyes += 1;
                    continue;
                }
                if (kind == 25 and std.mem.indexOf(u8, payload, "MeshFixture") != null) self.fixture_key = true;
                if (kind == 28 and len == 16 and std.mem.eql(u8, data[0..15], lan_source[0..15])) self.advertised[data[15]] = true;
                if (kind != 33 or len < 6) continue;
                const port = std.mem.readInt(u16, data[4..6], .big);
                for (self.agent_ports, [_][]const u8{ "\x08_meshcop", "\x0a_meshcop-e" }, 0..) |expected, name, i| {
                    if (port == expected and std.mem.indexOf(u8, payload, name) != null) self.agent_families[i] |= family;
                }
            }
        }
    }

    fn input(self: *Lan, source: Address, dest: Address, protocol: u8, hop_limit: u8, payload: []u8) !void {
        if (protocol == 58) {
            payload[2..4].* = .{ 0, 0 };
            std.mem.writeInt(u16, payload[2..4], infra.checksum(source, dest, payload), .big);
        }
        try self.inject(source, dest, protocol, hop_limit, payload);
    }

    fn inject(self: *Lan, source: Address, dest: Address, protocol: u8, hop_limit: u8, payload: []const u8) !void {
        var hdr: [40]u8 = @splat(0);
        hdr[0] = 0x60;
        hdr[1] = self.traffic_class << 4;
        std.mem.writeInt(u16, hdr[4..6], @intCast(payload.len), .big);
        hdr[6] = protocol;
        if (protocol == 17) hdr[1] = @as(u8, self.udp_ecn) << 4;
        hdr[7] = hop_limit;
        hdr[8..24].* = source;
        hdr[24..40].* = dest;
        const p = c.pbuf_alloc(c.PBUF_RAW, @intCast(hdr.len + payload.len), c.PBUF_POOL);
        if (p == null) return error.NoPbuf;
        if (c.pbuf_take_at(p, &hdr, hdr.len, 0) != c.ERR_OK or
            c.pbuf_take_at(p, payload.ptr, @intCast(payload.len), hdr.len) != c.ERR_OK)
        {
            _ = c.pbuf_free(p);
            return error.CopyFailed;
        }
        if (dest[0] == 255) p.*.flags |= c.PBUF_FLAG_LLMCAST;
        _ = c.ip6_input(p, &self.netif);
    }

    fn transmit_room(context: ?*anyopaque, _: usize) bool {
        const self: *Lan = @ptrCast(@alignCast(context.?));
        return !self.refuse_unicast;
    }

    fn ipv4(self: *Lan) void {
        const address: c.ip4_addr_t = .{ .addr = @bitCast([4]u8{ 192, 0, 2, 1 }) };
        const mask: c.ip4_addr_t = .{ .addr = @bitCast([4]u8{ 255, 255, 255, 0 }) };
        c.netif_set_addr(&self.netif, &address, &mask, &std.mem.zeroes(c.ip4_addr_t));
    }

    fn arp_reply(self: *Lan) !void {
        const wire = [28]u8{
            0,   1, 8, 0, 6, 4, 0,   2,
            2,   0, 0, 0, 0, 9, 192, 0,
            2,   9, 2, 0, 0, 0, 0,   1,
            192, 0, 2, 1,
        };
        const p = c.pbuf_alloc(c.PBUF_RAW, wire.len, c.PBUF_POOL) orelse return error.NoPbuf;
        if (c.pbuf_take(p, &wire, wire.len) != c.ERR_OK) {
            _ = c.pbuf_free(p);
            return error.CopyFailed;
        }
        c.etharp_input(p, &self.netif);
    }

    fn mdns_input_v4(self: *Lan, source_port: u16, question: []const u8) !void {
        var wire: [128]u8 = @splat(0);
        const len: u16 = @intCast(28 + question.len);
        wire[0] = 0x45;
        std.mem.writeInt(u16, wire[2..4], len, .big);
        wire[8] = 255;
        wire[9] = 17;
        wire[12..16].* = .{ 192, 0, 2, 9 };
        wire[16..20].* = .{ 224, 0, 0, 251 };
        wire[10..12].* = @bitCast(c.inet_chksum(&wire, 20));
        std.mem.writeInt(u16, wire[20..22], source_port, .big);
        std.mem.writeInt(u16, wire[22..24], 5353, .big);
        std.mem.writeInt(u16, wire[24..26], len - 20, .big);
        @memcpy(wire[28..len], question);
        const p = c.pbuf_alloc(c.PBUF_RAW, len, c.PBUF_POOL) orelse return error.NoPbuf;
        if (c.pbuf_take(p, &wire, len) != c.ERR_OK) {
            _ = c.pbuf_free(p);
            return error.CopyFailed;
        }
        _ = c.ip4_input(p, &self.netif);
    }

    fn lan_reset(context: ?*anyopaque, admin_down: bool) void {
        const self: *Lan = @ptrCast(@alignCast(context.?));
        if (admin_down) self.admin_resets += 1;
    }

    fn lock(context: ?*anyopaque) void {
        const self: *Lan = @ptrCast(@alignCast(context.?));
        std.debug.assert(!self.locked);
        self.locked = true;
        now_ms += self.core_wait_ms;
        if (self.reset_on_lock != 0) {
            self.reset_on_lock -= 1;
            if (self.reset_on_lock == 0) {
                c.netif_set_down(&self.netif);
                self.reopened_during_reset = @import("thread_netif.zig").router_for(&self.netif).?.backbone_record.open();
                c.netif_set_up(&self.netif);
                self.probe_routes();
            }
        }
    }

    fn unlock(context: ?*anyopaque) void {
        const self: *Lan = @ptrCast(@alignCast(context.?));
        std.debug.assert(self.locked);
        self.locked = false;
        if (self.duplicate_stop_after_pop) {
            const border = @import("thread_netif.zig").router_for(&self.netif).?;
            if (border.inbox.stop_place == null) {
                self.duplicate_stop_after_pop = false;
                c.netif_set_link_down(&self.netif);
                c.netif_set_link_up(&self.netif);
                border.stop();
            }
        }
        if (self.return_on_unlock) |at| {
            self.return_on_unlock = null;
            now_ms = at;
            c.netif_set_link_up(&self.netif);
            now_ms += 20;
        }
    }

    fn probe_routes(self: *Lan) void {
        if (self.route_probe) |*dest| {
            const source_ip = @import("lw.zig").address(lan_source, &self.netif);
            self.stale_probe = self.stale_probe or microzig_thread_ip6_route(&source_ip, dest) != null or microzig_thread_nd6_get_gw(&self.netif, dest) != null;
        }
    }

    fn try_output(self: *Lan, thread: ?*c.netif, dest_address: Address) !c.err_t {
        const p = c.pbuf_alloc(c.PBUF_IP, 8, c.PBUF_POOL);
        if (p == null) return error.NoPbuf;
        defer _ = c.pbuf_free(p);
        const bytes: [8]u8 = @splat(0);
        if (c.pbuf_take(p, &bytes, bytes.len) != c.ERR_OK) return error.CopyFailed;
        const source = lw.address(.{ 0xfd, 0x70 } ++ @as([13]u8, @splat(0)) ++ .{1}, &self.netif);
        const dest = lw.address(dest_address, &self.netif);
        c.ip_data.current_input_netif = thread;
        defer c.ip_data.current_input_netif = null;
        return c.ip6_output_if_src(p, &source, &dest, 64, 0, 17, &self.netif);
    }

    fn wake(_: ?*anyopaque) void {}

    fn solicit_neighbor(self: *Lan, source: Address) !Address {
        var ns: [32]u8 = .{135} ++ @as([31]u8, @splat(0));
        ns[24..32].* = .{ 1, 1, 2, 0, 0, 0, 0, 9 };
        const target = @import("lw.zig").bytes(&self.netif.ip6_addr[0].u_addr.ip6);
        ns[8..24].* = target;
        try self.input(source, target, 58, 255, &ns);
        return target;
    }

    fn route(self: *Lan, address: Address, lifetime: u32, hop_limit: u8, corrupt: bool) !void {
        // An unknown option pads the RA near Ethernet's MTU, past the
        // Thread MTU and across multiple lwIP pool buffers.
        var ra: [1456]u8 = @splat(0);
        ra[0] = 134;
        ra[32..34].* = .{ 253, (ra.len - 32) / 8 };
        ra[16..20].* = .{ 24, 2, 64, 0 };
        std.mem.writeInt(u32, ra[20..24], lifetime, .big);
        ra[24..32].* = address[0..8].*;
        const all_nodes: Address = .{ 0xff, 2 } ++ @as([13]u8, @splat(0)) ++ .{1};
        if (corrupt) {
            std.mem.writeInt(u16, ra[2..4], infra.checksum(lan_link, all_nodes, &ra) ^ 1, .big);
            try self.inject(lan_link, all_nodes, 58, hop_limit, &ra);
        } else {
            try self.input(lan_link, all_nodes, 58, hop_limit, &ra);
        }
    }

    fn on_link(self: *Lan, address: Address, sender: Address) !void {
        try self.advertise_lan(address, sender, 1500);
    }

    fn advertise_lan(self: *Lan, address: Address, sender: Address, mtu: u32) !void {
        var ra: [56]u8 = .{134} ++ @as([55]u8, @splat(0));
        ra[48..50].* = .{ 5, 1 };
        std.mem.writeInt(u32, ra[52..56], mtu, .big);
        std.mem.writeInt(u16, ra[6..8], 1800, .big);
        ra[16..20].* = .{ 3, 4, 64, 0xc0 };
        std.mem.writeInt(u32, ra[20..24], 1800, .big);
        std.mem.writeInt(u32, ra[24..28], 1800, .big);
        ra[32..48].* = address;
        const all_nodes: Address = .{ 0xff, 2 } ++ @as([13]u8, @splat(0)) ++ .{1};
        try self.input(sender, all_nodes, 58, 255, &ra);
    }

    fn mesh_reply(_: [*c]const ot.otPingSenderReply, context: ?*anyopaque) callconv(.c) void {
        const self: *Lan = @ptrCast(@alignCast(context.?));
        self.mesh_echo = true;
    }

    fn expect_withdrawal(self: *const Lan) !void {
        const data = self.adv[0..self.adv_len];
        try std.testing.expect(data.len >= 56);
        var rio = false;
        var pio = false;
        var index: usize = 56;
        while (index + 2 <= data.len) {
            const option_len = @as(usize, data[index + 1]) * 8;
            try std.testing.expect(option_len > 0 and index + option_len <= data.len);
            const option = data[index..][0..option_len];
            switch (option[0]) {
                24 => {
                    try std.testing.expectEqual(@as(u32, 0), std.mem.readInt(u32, option[4..8], .big));
                    rio = true;
                },
                3 => {
                    try std.testing.expectEqual(@as(u32, 0), std.mem.readInt(u32, option[8..12], .big));
                    try std.testing.expect(std.mem.readInt(u32, option[4..8], .big) > 0);
                    pio = true;
                },
                else => {},
            }
            index += option_len;
        }
        try std.testing.expect(rio);
        try std.testing.expect(pio);
    }
};

var lwip_initialized = false;

fn init_lwip() void {
    if (lwip_initialized) return;
    c.lwip_init();
    lwip_initialized = true;
}

const Network = struct {
    medium: sim.Medium,
    br: Device = .{},
    peer: Device = .{},
    border: router.BorderRouter = undefined,
    lan: Lan = .{},
    pause_router: bool = false,

    fn expect_buffers(self: *Network, br: u16, peer: u16) !void {
        for (0..100) |_| {
            if (self.br.free_buffers() == br and self.peer.free_buffers() == peer) return;
            try self.run(20_000);
        }
        try std.testing.expectEqual(br, self.br.free_buffers());
        try std.testing.expectEqual(peer, self.peer.free_buffers());
    }

    fn process_at(self: *Network, time: u32) !void {
        now_ms = time;
        const scope = self.br.node.enter();
        defer scope.leave();
        try self.border.process();
    }

    fn run(self: *Network, duration: u64) !void {
        const end = self.medium.now_us + duration;
        const clock_offset = now_ms -| self.medium.now_us / 1000;
        while (true) {
            now_ms = @intCast(clock_offset + self.medium.now_us / 1000);
            c.netif_poll_all();
            c.sys_check_timeouts();
            {
                const scope = self.br.node.enter();
                defer scope.leave();
                if (!self.pause_router) try self.border.process();
            }
            const nodes = [_]*Device{ &self.br, &self.peer };
            var ran = false;
            for (nodes) |device| {
                const scope = device.node.enter();
                defer scope.leave();
                if (device.node.wake()) {
                    device.node.process();
                    ran = true;
                }
            }
            if (self.lan.answer_pending) {
                self.lan.answer_pending = false;
                if (self.lan.answer_from) |sender| try self.lan.on_link(self.lan.answer_prefix, sender);
            }
            if (ran) continue;
            if (self.medium.now_us == end) return;
            var next = @min(end, self.medium.now_us + 10_000, self.medium.next_deadline() orelse end);
            for (nodes) |device| {
                if (device.node.next_deadline()) |deadline| next = @min(next, device.radio.medium_deadline(deadline));
            }
            self.medium.run_until(next);
        }
    }
};

test "scripted LAN routes IPv6 to a simulated Thread peer and sees the stop advertisement" {
    var network: Network = .{ .medium = .init(std.testing.allocator, 3) };
    defer network.medium.deinit();
    try network.br.init(&network.medium, 1);
    defer network.br.deinit();
    try network.peer.init(&network.medium, 2);
    defer network.peer.deinit();
    init_lwip();
    try network.lan.init();
    defer c.netif_remove(&network.lan.netif);
    const br_instance = network.br.node.instance;
    const peer_instance = network.peer.node.instance;
    var dataset: abi.OperationalDataset = undefined;
    {
        const scope = network.br.node.enter();
        defer scope.leave();
        try ok(abi.otDatasetCreateNewNetwork(br_instance, &dataset));
        try ok(abi.otDatasetSetActive(br_instance, &dataset));
        const hooks: router.BorderRouter.Hooks = .{
            .context = &network.lan,
            .lock = Lan.lock,
            .unlock = Lan.unlock,
            .wake = Lan.wake,
            .now_ms = clock,
        };
        try backbone_requires_mld(&network, hooks);
        try network.border.init(br_instance, &network.lan.netif, hooks);
        network.border.stop();
        try network.border.process();
        try std.testing.expectEqual(.stopped, network.border.phase);
        try network.border.start();
        try std.testing.expectError(error.Busy, network.border.start());
        try std.testing.expectError(error.Busy, network.border.deinit());
    }
    try network.run(second);
    try std.testing.expectEqual(.routing, network.border.phase);
    const tentative_at = network.lan.dad_solicitations;
    c.netif_ip6_addr_set_state(&network.lan.netif, 0, c.IP6_ADDR_TENTATIVE);
    try network.run(1100000);
    try std.testing.expect(network.lan.dad_solicitations > tentative_at);
    const local_dad = @import("lw.zig").bytes(&network.lan.netif.ip6_addr[0].u_addr.ip6);
    var conflict: [24]u8 = .{136} ++ @as([23]u8, @splat(0));
    conflict[8..24].* = local_dad;
    try network.lan.input(lan_link, .{ 0xff, 2 } ++ @as([13]u8, @splat(0)) ++ .{1}, 58, 255, &conflict);
    try std.testing.expectEqual(@as(u8, c.IP6_ADDR_DUPLICATED), network.lan.netif.ip6_addr_state[0]);
    c.netif_ip6_addr_set_state(&network.lan.netif, 0, c.IP6_ADDR_PREFERRED);
    network.lan.reject_advertisements = 1;
    try network.run(35 * second);
    try std.testing.expect(network.lan.advertisements > 0);
    const offlink: Address = .{ 0x20, 1, 0x0d, 0xb8, 0xfd } ++ @as([11]u8, @splat(0));
    const offlink_ip = @import("lw.zig").address(offlink, &network.lan.netif);
    const all_nodes: Address = .{ 0xff, 2 } ++ @as([13]u8, @splat(0)) ++ .{1};
    try ok(infra.transmit(&network.border, all_nodes, network.lan.adv[40..network.lan.adv_len]));
    // Check synchronously, before nd6_tmr can expire a zero-lifetime router.
    try std.testing.expect(nd6_find_route(&offlink_ip) == null);
    var learned_address = false;
    for (network.lan.netif.ip6_addr_valid_life[2..]) |lifetime| learned_address = learned_address or lifetime > 0;
    try std.testing.expect(learned_address);
    for (network.border.thread.ip6_addr, network.border.thread.ip6_addr_state) |address, state| {
        if (@import("lw.zig").valid(state))
            try std.testing.expect(@import("lw.zig").bytes(@import("lw.zig").ip6(&address))[0] != 0xff);
    }

    // OpenThread reports a preference change as remove/add. The established
    // connection would be aborted if the intermediate event invalidated the slot.
    const own = network.br.omr() orelse return error.NoOmr;
    const own_ip = @import("lw.zig").address(own, &network.border.thread);
    const own_addr = @import("lw.zig").ip6_as_ip(own_ip);
    const pcb = c.tcp_new_ip_type(c.IPADDR_TYPE_V6);
    try std.testing.expect(pcb != null);
    try std.testing.expectEqual(@as(c.err_t, c.ERR_OK), c.tcp_bind(pcb, &own_addr, 16501));
    const listener = c.tcp_listen_with_backlog(pcb, 1);
    try std.testing.expect(listener != null);
    c.tcp_arg(listener, &network.lan);
    c.tcp_accept(listener, Lan.accept_tcp);
    _ = try network.lan.solicit_neighbor(lan_source);
    try network.lan.tcp_input(own, 0x02, 17, 0);
    const sequence = network.lan.syn_ack orelse return error.MissingSynAck;
    try network.lan.tcp_input(own, 0x10, 18, sequence +% 1);
    const connection = network.lan.accepted;
    try std.testing.expect(connection != null);
    try std.testing.expectEqual(@as(c_uint, c.ESTABLISHED), connection.*.state);
    const ot_addr: ot.otIp6Address = .{ .mFields = .{ .m8 = own } };
    const address_info: abi.Ip6AddressInfo = .{ .mAddress = &ot_addr, .mPrefixLength = 64 };
    @import("thread_netif.zig").address_changed(&address_info, false, &network.border);
    @import("thread_netif.zig").address_changed(&address_info, true, &network.border);
    try std.testing.expect(tcp_active_pcbs == connection);
    const own_slot = c.netif_get_ip6_addr_match(&network.border.thread, &own_ip);
    try std.testing.expectEqual(@as(u8, c.IP6_ADDR_DEPRECATED), network.border.thread.ip6_addr_state[@intCast(own_slot)]);
    c.tcp_arg(connection, &network.lan);
    c.tcp_recv(connection, Lan.tcp_data);
    try network.process_at(now_ms);
    try std.testing.expectEqual(@as(u8, c.IP6_ADDR_DEPRECATED), network.border.thread.ip6_addr_state[@intCast(own_slot)]);
    try network.lan.tcp_input(own, 0x18, 18, sequence +% 1);
    try std.testing.expectEqual(@as(usize, 1), network.lan.tcp_bytes);
    try std.testing.expect(tcp_active_pcbs == connection);
    c.tcp_abort(connection);
    try std.testing.expectEqual(@as(c.err_t, c.ERR_OK), c.tcp_close(listener));

    // Force an allocation failure, then return an MLD slot without changing
    // the subscription again.
    const group: Address = .{ 0xff, 3 } ++ @as([13]u8, @splat(0)) ++ .{0xad};
    var reserved: [c.MEMP_NUM_MLD6_GROUP]?*anyopaque = @splat(null);
    for (&reserved) |*item| item.* = c.memp_malloc(c.MEMP_MLD6_GROUP);
    {
        const scope = network.br.node.enter();
        defer scope.leave();
        try ok(ot.otIp6SubscribeMulticastAddress(br_instance, &.{ .mFields = .{ .m8 = group } }));
    }
    try network.run(100_000);
    try std.testing.expect(network.border.groups_due);
    for (reserved) |item| {
        if (item) |allocation| c.memp_free(c.MEMP_MLD6_GROUP, allocation);
    }
    try network.run(100_000);
    var joined = false;
    for (network.border.groups) |item| {
        if (item) |address| joined = joined or std.mem.eql(u8, &group, &address);
    }
    try std.testing.expect(joined);
    {
        const scope = network.br.node.enter();
        defer scope.leave();
        try ok(thread_fixture_add_off_mesh_prefix(br_instance, &.{ .mFields = .{ .m8 = offlink } }));
    }
    try network.run(second);
    try std.testing.expect(!network.border.table.on_mesh(offlink));
    try std.testing.expectEqual(null, network.border.table.lookup(offlink));
    {
        const scope = network.peer.node.enter();
        defer scope.leave();
        try ok(abi.otDatasetSetActive(peer_instance, &dataset));
        try ok(ot.otIp6SetEnabled(peer_instance, true));
        try ok(ot.otThreadSetEnabled(peer_instance, true));
    }
    try network.run(35 * second);
    const dest = network.peer.omr() orelse return error.NoOmr;
    const multicast_result = site_local_multicast_delivery(&network, dest);
    _ = try network.lan.solicit_neighbor(lan_source);
    const buffers_before = c.lwip_stats.memp[c.MEMP_PBUF_POOL].*.used;
    for ([_]usize{ 12, 1240 }) |len| {
        const br_buffers = network.br.free_buffers();
        const peer_buffers = network.peer.free_buffers();
        var echo: [1240]u8 = @splat(0);
        echo[0] = 128;
        // Check every fragment in both directions, including the last MTU byte.
        for (echo[8..len], 0..) |*byte, i| byte.* = @truncate(i * 31 + i / 256);
        network.lan.echo_len = 0;
        network.lan.echo_replies = 0;
        try network.lan.input(lan_source, dest, 58, 64, echo[0..len]);
        try network.run(3 * second);
        try std.testing.expectEqual(@as(u16, @intCast(len + 40)), network.lan.echo_len);
        try std.testing.expectEqual(@as(u32, 1), network.lan.echo_replies);
        try std.testing.expectEqualSlices(u8, echo[8..len], network.lan.echo_data[0 .. len - 8]);
        try std.testing.expectEqual(buffers_before, c.lwip_stats.memp[c.MEMP_PBUF_POOL].*.used);
        try network.expect_buffers(br_buffers, peer_buffers);
    }
    const delay_result = queued_echo(&network, dest);
    _ = try network.lan.solicit_neighbor(lan_source);
    var udp: [1241]u8 = @splat(0);
    try network.lan.input(lan_source, dest, 17, 64, &udp);
    try std.testing.expectEqual(@as(u32, 1280), network.lan.too_big);

    const oversized_before = network.border.drops.oversized;
    var large: [1241]u8 = @splat(0);
    for ([_]u8{ 128, 129, 1 }) |kind| {
        large[0] = kind;
        network.lan.too_big = 0;
        try network.lan.input(lan_source, dest, 58, 64, &large);
        try std.testing.expectEqual(@as(u32, if (kind >= 128) 1280 else 0), network.lan.too_big);
    }

    try std.testing.expectEqual(oversized_before + 3, network.border.drops.oversized);
    try later_fragments_report_mtu(&network, dest);
    const filtered = network.border.drops.filtered;
    const mesh_local = network.peer.mesh_local();
    var echo: [12]u8 = .{128} ++ @as([11]u8, @splat(0));
    try network.lan.input(lan_source, mesh_local, 58, 64, &echo);
    try network.lan.input(dest, mesh_local, 58, 64, &echo);
    try network.lan.input(dest, dest, 58, 64, &echo);
    try std.testing.expectEqual(filtered + 3, network.border.drops.filtered);
    try other_netifs_keep_the_mesh_boundary(mesh_local, dest, &network);
    try unresolved_neighbor_leaves_buffers(&network, dest);

    const full = network.border.drops.full;
    const br_buffers = network.br.free_buffers();
    const peer_buffers = network.peer.free_buffers();
    for (0..5) |_| try network.lan.input(lan_source, dest, 58, 64, &echo);
    try std.testing.expectEqual(full + 1, network.border.drops.full);
    try std.testing.expectEqual(buffers_before, c.lwip_stats.memp[c.MEMP_PBUF_POOL].*.used);
    try std.testing.expectEqual(br_buffers, network.br.free_buffers());
    try network.run(5 * second);
    try std.testing.expectEqual(buffers_before, c.lwip_stats.memp[c.MEMP_PBUF_POOL].*.used);
    try network.expect_buffers(br_buffers, peer_buffers);

    const target = try network.lan.solicit_neighbor(lan_link);
    try std.testing.expectEqual(@as(u8, 0xc0), network.lan.na_flags & 0xc0);
    try std.testing.expectEqual(@as(u16, 0), network.lan.na_checksum);

    const solicited_group: Address = .{ 0xff, 2 } ++ @as([9]u8, @splat(0)) ++ .{ 1, 0xff } ++ target[13..16].*;
    var dad: [24]u8 = .{135} ++ @as([23]u8, @splat(0));
    dad[8..24].* = target;
    try network.lan.input(@splat(0), solicited_group, 58, 255, &dad);
    try std.testing.expectEqual(@as(u8, 0x80), network.lan.na_flags & 0xc0);
    try std.testing.expectEqual(@as(u16, 0), network.lan.na_checksum);

    const before_rs = network.lan.advertisements;
    var rs: [8]u8 = .{133} ++ @as([7]u8, @splat(0));
    const raw_full = network.border.drops.full;
    const raw_br_buffers = network.br.free_buffers();
    const raw_peer_buffers = network.peer.free_buffers();
    for (0..5) |_| try network.lan.input(lan_link, infra.all_routers, 58, 255, &rs);
    try std.testing.expectEqual(raw_full + 1, network.border.drops.full);
    try std.testing.expectEqual(buffers_before, c.lwip_stats.memp[c.MEMP_PBUF_POOL].*.used);
    try network.run(5 * second);
    try std.testing.expectEqual(buffers_before, c.lwip_stats.memp[c.MEMP_PBUF_POOL].*.used);
    try std.testing.expect(network.lan.advertisements > before_rs);
    try network.expect_buffers(raw_br_buffers, raw_peer_buffers);

    const ip = @import("lw.zig").address(dest, &network.border.thread);
    const source_ip = @import("lw.zig").address(lan_source, &network.lan.netif);
    try std.testing.expectEqual(&network.border.thread, c.ip6_route(&source_ip, &ip));

    {
        const table = network.border.table;
        defer network.border.table = table;
        network.border.table.insert(.{
            .prefix = .{ .address = @splat(0), .length = 0 },
            .via = .{ .router = lan_link },
        });
        const loopback = @import("lw.zig").address(@as([15]u8, @splat(0)) ++ .{1}, &network.lan.netif);
        try std.testing.expect(microzig_thread_ip6_route(&source_ip, &loopback) == null);
        try std.testing.expect(microzig_thread_ip6_route(&source_ip, &network.lan.netif.ip6_addr[1].u_addr.ip6) == null);
    }

    const old_route: Address = .{ 0x20, 1, 0xdb, 0x8, 1 } ++ @as([11]u8, @splat(0));
    const new_route: Address = .{ 0x20, 1, 0xdb, 0x8, 2 } ++ @as([11]u8, @splat(0));
    try network.lan.route(old_route, 1800, 64, false);
    try network.lan.route(old_route, 1800, 255, true);
    try network.run(second);
    try std.testing.expectEqual(null, network.border.table.lookup(old_route));
    try network.lan.route(old_route, 1800, 255, false);
    try network.run(second);
    try std.testing.expectEqual(lan_link, network.border.table.lookup(old_route).?.via.router);
    const old_dest = @import("lw.zig").address(old_route, &network.lan.netif);
    const gateway = microzig_thread_nd6_get_gw(&network.lan.netif, &old_dest);
    try std.testing.expect(gateway != null);
    try std.testing.expectEqual(lan_link, @import("lw.zig").bytes(gateway));
    // The route lifetime is much longer than the reachability timeout. The
    // scripted LAN ignores the router's NS probes until OpenThread removes it.
    try network.run(80 * second);
    try std.testing.expectEqual(null, network.border.table.lookup(old_route));
    try network.lan.route(old_route, 1800, 255, false);
    try network.run(second);

    for ([_]u64{ second, 11 * second }, [_]router.BorderRouter.Phase{ .grace, .thread_only }) |duration, phase| {
        c.netif_set_link_down(&network.lan.netif);
        try network.run(duration);
        try std.testing.expectEqual(phase, network.border.phase);
        {
            const br_address = network.br.mesh_local();
            const scope = network.peer.node.enter();
            defer scope.leave();
            network.lan.mesh_echo = false;
            try ok(ot.otPingSenderPing(peer_instance, &.{
                .mDestination = .{ .mFields = .{ .m8 = br_address } },
                .mReplyCallback = Lan.mesh_reply,
                .mCallbackContext = &network.lan,
                .mSize = 8,
                .mCount = 1,
                .mTimeout = 400,
            }));
        }
        try network.run(second / 2);
        try std.testing.expect(network.lan.mesh_echo);
        c.netif_set_link_up(&network.lan.netif);
        try network.run(second);
        try std.testing.expectEqual(.routing, network.border.phase);
        if (phase == .grace) {
            try std.testing.expectEqual(lan_link, network.border.table.lookup(old_route).?.via.router);
        } else {
            try std.testing.expectEqual(null, network.border.table.lookup(old_route));
            const new_link: Address = .{ 0xfd, 0x71 } ++ @as([14]u8, @splat(0));
            try network.lan.on_link(new_link, lan_link);
            try network.run(second);
            try std.testing.expect(network.border.table.lookup(new_link).?.via == .on_link);
            try network.lan.route(new_route, 1800, 255, false);
            try network.run(second);
            try std.testing.expectEqual(lan_link, network.border.table.lookup(new_route).?.via.router);
            try network.lan.route(new_route, 0, 255, false);
            try network.run(second);
            try std.testing.expectEqual(null, network.border.table.lookup(new_route));
        }
    }

    // Return after the snapshot unlock but before process finishes. The
    // snapshot at 9.98 s preserves the state until it sees the 9.99 s return.
    try network.lan.route(old_route, 1800, 255, false);
    try network.run(second);
    const stamp = now_ms;
    c.netif_set_link_down(&network.lan.netif);
    try network.process_at(stamp);
    for (0..4) |_| network.border.enqueue_bytes(&rs, .{ .nd = .{ .source = lan_link, .epoch = network.border.backbone_record.epoch } });
    try std.testing.expectEqual(@as(usize, 4), network.border.inbox.count);
    const closed_before = network.border.drops.closed;
    const tx_before = network.lan.tx_attempts;
    const pbuf_before = c.lwip_stats.memp[c.MEMP_PBUF_POOL].*.used;
    try std.testing.expectEqual(@as(c.err_t, c.ERR_IF), try network.lan.try_output(&network.border.thread, old_route));
    try std.testing.expectEqual(@as(c.err_t, c.ERR_IF), try network.lan.try_output(null, old_route));
    try std.testing.expectEqual(closed_before + 2, network.border.drops.closed);
    try std.testing.expectEqual(tx_before, network.lan.tx_attempts);
    try std.testing.expectEqual(pbuf_before, c.lwip_stats.memp[c.MEMP_PBUF_POOL].*.used);
    network.lan.return_on_unlock = stamp + 9990;
    try network.process_at(stamp + 9980);
    try std.testing.expectEqual(.grace, network.border.phase);
    try std.testing.expect(network.border.table.lookup(old_route) != null);
    try network.process_at(now_ms);
    try std.testing.expectEqual(.routing, network.border.phase);
    try std.testing.expect(network.border.table.lookup(old_route) != null);

    // Closed input cannot install a new LAN. After the carrier comes up,
    // the callback has already reset the old LAN and both hooks are safe.
    const old_lan: Address = .{ 0xfd, 0x73 } ++ @as([14]u8, @splat(0));
    const new_lan: Address = .{ 0xfd, 0x74 } ++ @as([14]u8, @splat(0));
    const new_router: Address = .{ 0xfe, 0x80 } ++ @as([13]u8, @splat(0)) ++ .{10};
    const link_address = lw.bytes(&network.lan.netif.ip6_addr[0].u_addr.ip6);
    const old_slaac = lw.address(old_lan[0..8].* ++ link_address[8..16].*, &network.lan.netif);
    const new_slaac = lw.address(new_lan[0..8].* ++ link_address[8..16].*, &network.lan.netif);
    try network.lan.advertise_lan(old_lan, lan_link, 1280);
    try network.process_at(now_ms);
    try std.testing.expectEqual(@as(u16, 1280), network.lan.netif.mtu6);
    try std.testing.expect(c.netif_get_ip6_addr_match(&network.lan.netif, &old_slaac) >= 0);

    network.lan.route_probe = lw.address(old_route, &network.lan.netif);
    c.netif_set_link_down(&network.lan.netif);
    now_ms += 10010;
    const closed_input = network.border.drops.closed;
    try network.lan.on_link(new_lan, new_router);
    try std.testing.expectEqual(closed_input + 1, network.border.drops.closed);
    try std.testing.expect(c.netif_get_ip6_addr_match(&network.lan.netif, &new_slaac) < 0);
    c.netif_set_link_up(&network.lan.netif);
    network.lan.probe_routes();
    try std.testing.expect(!network.lan.stale_probe);
    try network.lan.advertise_lan(new_lan, new_router, 1280);
    try network.process_at(now_ms);
    try std.testing.expectEqual(.routing, network.border.phase);
    try std.testing.expectEqual(new_router, network.border.table.lookup(old_route).?.via.router);
    try std.testing.expect(network.border.table.lookup(new_lan).?.via == .on_link);
    try std.testing.expect(c.netif_get_ip6_addr_match(&network.lan.netif, &old_slaac) < 0);
    try std.testing.expect(c.netif_get_ip6_addr_match(&network.lan.netif, &new_slaac) >= 0);
    try std.testing.expect(nd6_find_route(&offlink_ip) != null);

    // Reset during the hold that installs a table collected from the old
    // epoch. Even the already collected RIO must not be reinstalled.
    try network.lan.route(old_route, 1800, 255, false);
    try network.process_at(now_ms);
    network.border.route_due = true;
    const admin_epoch = network.border.backbone_record.epoch;
    const admin_losses = network.border.backbone_record.losses;
    try std.testing.expectEqual(@as(u16, 1280), network.lan.netif.mtu6);
    network.lan.reset_on_lock = 2;
    try network.process_at(now_ms);
    network.lan.probe_routes();
    try std.testing.expect(!network.lan.stale_probe);
    try std.testing.expect(!network.lan.reopened_during_reset);
    try std.testing.expectEqual(admin_epoch + 1, network.border.backbone_record.epoch);
    try std.testing.expectEqual(admin_losses + 1, network.border.backbone_record.losses);
    try std.testing.expectEqual(null, network.border.table.lookup(old_route));
    try std.testing.expectEqual(@as(u16, 1500), network.lan.netif.mtu6);
    try std.testing.expect(c.netif_get_ip6_addr_match(&network.lan.netif, &new_slaac) < 0);
    try std.testing.expect(nd6_find_route(&offlink_ip) == null);
    try lan_reset_reuses_address_slots(&network);
    const solicitations = network.lan.router_solicitations;
    network.lan.answer_from = new_router;
    network.lan.answer_prefix = new_lan;
    try network.run(10 * second);
    try std.testing.expect(network.lan.router_solicitations > solicitations);
    try std.testing.expect(network.border.table.lookup(new_lan).?.via == .on_link);
    network.lan.answer_from = null;

    // Failed forwarding and failed OpenThread probes have separate terminals.
    _ = try network.lan.solicit_neighbor(lan_source);
    const refused = network.border.drops.output;
    const failed_probe = network.border.drops.nd_send;
    network.lan.refuse_output = true;
    try std.testing.expectEqual(@as(c.err_t, c.ERR_IF), try network.lan.try_output(&network.border.thread, lan_source));
    const probe_addr: ot.otIp6Address = .{ .mFields = .{ .m8 = infra.all_routers } };
    try std.testing.expectEqual(@as(ot.otError, ot.OT_ERROR_FAILED), infra.otPlatInfraIfSendIcmp6Nd(br_instance, network.border.index, &probe_addr, &rs, rs.len));
    network.lan.refuse_output = false;
    try std.testing.expectEqual(refused + 1, network.border.drops.output);
    try std.testing.expectEqual(failed_probe + 1, network.border.drops.nd_send);
    network.border.route_due = false;
    try ok(infra.otPlatInfraIfSendIcmp6Nd(br_instance, network.border.index, &probe_addr, &rs, rs.len));
    try std.testing.expect(network.border.route_due);

    c.netif_set_down(&network.lan.netif);
    c.netif_set_up(&network.lan.netif);
    try network.process_at(now_ms);

    // An address notification can predate a complete link flap. The older
    // notification must not leave the router in grace after it is back up.
    c.netif_ip6_addr_set_state(&network.lan.netif, 1, c.IP6_ADDR_DEPRECATED);
    try network.lan.input(lan_link, infra.all_routers, 58, 255, &rs);
    c.netif_set_link_down(&network.lan.netif);
    c.netif_set_link_up(&network.lan.netif);
    try network.run(second);
    try std.testing.expectEqual(.routing, network.border.phase);

    try network.run(30 * second);
    for (0..6) |round| {
        if (round == 4) {
            const scope = network.br.node.enter();
            defer scope.leave();
            try ok(ot.otThreadDetachGracefully(br_instance, null, null));
        }
        if (round < 2) network.lan.reject_advertisements = 2;
        const pool_before = c.lwip_stats.memp[c.MEMP_PBUF_POOL].*.used;
        const ads_before = network.lan.advertisements;
        if (round == 1) {
            try stop_during_delivery(&network, &rs);
        } else network.border.stop();
        if (round == 2) {
            const queued_before = network.border.drops.phase;
            network.border.enqueue_bytes(&rs, .{ .nd = .{ .source = lan_link, .epoch = network.border.backbone_record.epoch } });
            c.netif_set_down(&network.lan.netif);
            c.netif_set_up(&network.lan.netif);
            try network.process_at(now_ms);
            try std.testing.expect(network.border.detach_started);
            try std.testing.expect(network.border.scratch == .idle);
            try std.testing.expectEqual(ads_before, network.lan.advertisements);
            try std.testing.expectEqual(queued_before + 1, network.border.drops.phase);
        }
        if (round == 0) {
            var pool: [c.PBUF_POOL_SIZE][*c]c.pbuf = @splat(null);
            {
                for (&pool) |*entry| entry.* = c.pbuf_alloc(c.PBUF_RAW, 1, c.PBUF_POOL);
                defer for (pool) |entry| {
                    if (entry != null) _ = c.pbuf_free(entry);
                };
                try network.process_at(now_ms);
                try std.testing.expect(network.border.scratch == .withdrawal);
                try std.testing.expect(network.lan.reject_advertisements < 2);
            }
            try network.process_at(now_ms);
            try network.process_at(now_ms + 1);
            try network.process_at(now_ms);
            try std.testing.expectEqual(@as(usize, 0), network.lan.reject_advertisements);
            try std.testing.expect(nd6_find_route(&offlink_ip) == null);
            // The first copy may be lost on the LAN. Two more follow, 3 s apart.
            try std.testing.expectEqual(ads_before + 1, network.lan.advertisements);
            // A wait for the lwIP core that delays the second must not shorten the gap to the third.
            const first = network.lan.advertised_ms;
            try network.process_at(first + 2999);
            try std.testing.expectEqual(ads_before + 1, network.lan.advertisements);
            network.lan.core_wait_ms = 50;
            try network.process_at(first + 3000);
            network.lan.core_wait_ms = 0;
            try std.testing.expectEqual(ads_before + 2, network.lan.advertisements);
            const second_copy = network.lan.advertised_ms;
            try std.testing.expect(second_copy >= first + 3050);
            try network.process_at(second_copy + 2999);
            try std.testing.expectEqual(ads_before + 2, network.lan.advertisements);
            try network.lan.expect_withdrawal();
            try std.testing.expectEqual(.stopping, network.border.phase);
        }
        if (round == 1) {
            try std.testing.expect(network.border.scratch == .withdrawal);
            const failures = network.lan.reject_advertisements;
            c.netif_set_link_down(&network.lan.netif);
            c.netif_set_link_up(&network.lan.netif);
            try network.process_at(now_ms);
            try std.testing.expect(network.border.detach_started);
            try std.testing.expectEqual(failures, network.lan.reject_advertisements);
            try std.testing.expectEqual(ads_before, network.lan.advertisements);
            network.lan.reject_advertisements = 0;
        }
        if (round == 3) {
            network.lan.duplicate_stop_after_pop = true;
            try network.process_at(now_ms);
            try std.testing.expectEqual(ads_before, network.lan.advertisements);
            try std.testing.expect(network.border.scratch == .idle);
        }
        if (round == 5) {
            // A link lost between two copies ends them.
            try network.run(second);
            try std.testing.expectEqual(ads_before + 1, network.lan.advertisements);
            c.netif_set_link_down(&network.lan.netif);
            c.netif_set_link_up(&network.lan.netif);
            try network.run(2 * second);
            try std.testing.expectEqual(ads_before + 1, network.lan.advertisements);
        } else try network.run(if (round == 0) 4 * second else 3 * second);
        try std.testing.expectEqual(pool_before, c.lwip_stats.memp[c.MEMP_PBUF_POOL].*.used);
        try std.testing.expect(nd6_find_route(&offlink_ip) == null);
        if (round == 0) {
            try std.testing.expectEqual(@as(usize, 0), network.lan.reject_advertisements);
            try std.testing.expectEqual(ads_before + 3, network.lan.advertisements);
        }
        try std.testing.expectEqual(.stopped, network.border.phase);
        _ = try network.lan.solicit_neighbor(lan_link);
        try std.testing.expectEqual(@as(u8, 0x40), network.lan.na_flags & 0xc0);
        try std.testing.expectEqual(@as(u16, 0), network.lan.na_checksum);
        if (round == 0) {
            try network.lan.expect_withdrawal();
            try std.testing.expect(network.lan.identical_retry);
        }
        if (round < 5) {
            if (round == 2) {
                const epoch = network.border.backbone_record.epoch;
                c.netif_set_link_down(&network.lan.netif);
                now_ms += 10010;
                c.netif_set_link_up(&network.lan.netif);
                try network.lan.on_link(new_lan, new_router);
                try std.testing.expectEqual(epoch, network.border.backbone_record.epoch);
            }
            {
                const scope = network.br.node.enter();
                defer scope.leave();
                try network.border.start();
            }
            if (round == 2) {
                try network.process_at(now_ms);
                try std.testing.expect(c.netif_get_ip6_addr_match(&network.lan.netif, &new_slaac) >= 0);
                // The current LAN remains lwIP's; OpenThread solicits it anew.
                c.netif_set_down(&network.lan.netif);
                c.netif_set_up(&network.lan.netif);
            }
            try network.run(35 * second);
        }
    }
    const scope = network.br.node.enter();
    defer scope.leave();
    try network.border.deinit();
    try multicast_result;
    try delay_result;
}

export fn thread_fixture_assert(message: [*:0]const u8) noreturn {
    @panic(std.mem.span(message));
}

fn backbone_requires_mld(network: *Network, hooks: router.BorderRouter.Hooks) !void {
    const flags = network.lan.netif.flags;
    defer network.lan.netif.flags = flags;
    network.lan.netif.flags &= ~@as(u8, c.NETIF_FLAG_MLD6);
    try std.testing.expectError(error.InvalidBackbone, network.border.init(network.br.node.instance, &network.lan.netif, hooks));
}

/// The routes are lwIP's as a whole, so a netif beside the backbone has to pass the same filter.
fn other_netifs_keep_the_mesh_boundary(mesh_local: Address, dest: Address, network: *Network) !void {
    var management: Lan = .{};
    try std.testing.expect(c.netif_add_noaddr(&management.netif, &management, Lan.init_netif, c.ip6_input) != null);
    defer c.netif_remove(&management.netif);
    management.netif.ip6_addr[0] = lw.ip6_as_ip(lw.address(.{ 0xfd, 0x71 } ++ @as([13]u8, @splat(0)) ++ .{1}, &management.netif));
    c.netif_ip6_addr_set_state(&management.netif, 0, c.IP6_ADDR_PREFERRED);
    c.netif_set_up(&management.netif);
    c.netif_set_link_up(&management.netif);
    const source: Address = .{ 0xfd, 0x71 } ++ @as([13]u8, @splat(0)) ++ .{2};
    var echo: [12]u8 = .{128} ++ @as([11]u8, @splat(0));
    const filtered = network.border.drops.filtered;
    try management.input(source, mesh_local, 58, 64, &echo);
    try management.input(source, network.br.mesh_local(), 58, 64, &echo);
    try management.input(dest, dest, 58, 64, &echo);
    try std.testing.expectEqual(filtered + 3, network.border.drops.filtered);
    try management.input(source, dest, 58, 64, &echo);
    // As lwIP loops back a packet from the host's own mesh address to this netif's address.
    const local = lw.bytes(lw.ip6(&management.netif.ip6_addr[0]));
    try management.input(network.br.omr() orelse return error.NoOmr, local, 58, 64, &echo);
    try std.testing.expectEqual(filtered + 3, network.border.drops.filtered);
    try network.run(second);
}

fn queued_echo(network: *Network, dest: Address) !void {
    // ECT(0) is 2 (RFC 3168 section 5). Past the first limit it is marked and delivered, not dropped.
    defer network.lan.traffic_class = 0;
    for ([_]u8{ 0, 0, 2, 2 }, [_]u64{ 750_000, 1_250_000, 1_250_000, 2_250_000 }, [_]u32{ 2, 1, 2, 1 }) |ecn, delay, replies| {
        _ = try network.lan.solicit_neighbor(lan_source);
        network.lan.echo_replies = 0;
        network.lan.traffic_class = ecn;
        var echo = [_]u8{ 128, 0, 0, 0, 0, 1, 0, 1, 1 };
        try network.lan.input(lan_source, dest, 58, 64, &echo);
        echo[8] = 2;
        try network.lan.input(lan_source, dest, 58, 64, &echo);
        try network.run(0);
        // Hold the first echo at the radio so the second waits in the forwarder.
        if (network.br.radio.tx == null) return error.NoTransmission;
        network.br.radio.tx.?.due += delay;
        try network.run(delay);
        try std.testing.expectEqual(0, network.lan.echo_replies);
        // The test LAN answers no probes, so lwIP may have forgotten the neighbour by now.
        _ = try network.lan.solicit_neighbor(lan_source);
        try network.run(200_000);
        try std.testing.expectEqual(replies, network.lan.echo_replies);
        try std.testing.expectEqual(@as(u8, @intCast(replies)), network.lan.echo_data[0]);
    }
}

/// A Thread node that keeps sending to a LAN host that is gone leaves buffers for the backbone.
fn unresolved_neighbor_leaves_buffers(network: *Network, source: Address) !void {
    const used = &c.lwip_stats.memp[c.MEMP_PBUF_POOL].*.used;
    const before = used.*;
    var gone = lan_source;
    gone[15] ^= 0x5a;
    for (0..c.PBUF_POOL_SIZE) |i| {
        const p = c.pbuf_alloc(c.PBUF_LINK, packet.mtu, c.PBUF_POOL);
        if (p == null) return error.NoPbuf;
        var bytes: [packet.mtu]u8 = @splat(0);
        bytes[0] = 0x60;
        std.mem.writeInt(u16, bytes[4..6], packet.mtu - packet.header_length, .big);
        bytes[6..8].* = .{ 17, 64 };
        bytes[8..24].* = source;
        bytes[24..40].* = gone;
        try std.testing.expectEqual(@as(c.err_t, c.ERR_OK), c.pbuf_take(p, &bytes, bytes.len));
        _ = c.ip6_input(p, &network.border.thread);
        if (i == 0) try std.testing.expectEqual(gone, network.lan.ns_target);
    }
    try std.testing.expect(used.* > before);
    try std.testing.expect(used.* - before <= c.PBUF_POOL_SIZE / 2);
    try network.run(10 * second);
    try std.testing.expectEqual(before, used.*);
}

fn later_fragments_report_mtu(network: *Network, dest: Address) !void {
    var fragment: [1241]u8 = @splat(0);
    std.mem.writeInt(u16, fragment[2..4], 8, .big);
    const before = network.border.drops.oversized;
    for ([_]u8{ 17, 58, 60, 50 }, [_]u32{ 1280, 0, 0, 0 }) |protocol, mtu| {
        fragment[0] = protocol;
        network.lan.too_big = 0;
        try network.lan.input(lan_source, dest, 44, 64, &fragment);
        try std.testing.expectEqual(mtu, network.lan.too_big);
    }
    try std.testing.expectEqual(before + 4, network.border.drops.oversized);
}

fn lan_reset_reuses_address_slots(network: *Network) !void {
    const lan = &network.lan.netif;
    try network.process_at(now_ms);
    const slot = std.mem.indexOfScalar(u8, &lan.ip6_addr_state, c.IP6_ADDR_INVALID) orelse return error.NoAddressSlot;
    try std.testing.expectEqual(@as(u32, 0), lan.ip6_addr_valid_life[slot]);
    try std.testing.expectEqual(@as(u32, 0), lan.ip6_addr_pref_life[slot]);

    // lwIP can leave lifetimes in an invalid slot, for example after DAD.
    // A new PIO must install its own lifetimes without applying the two-hour
    // rule to the previous occupant.
    lan.ip6_addr_valid_life[slot] = 12000;
    lan.ip6_addr_pref_life[slot] = 10000;
    var ra: [48]u8 = @splat(0);
    ra[0] = 134;
    ra[16..20].* = .{ 3, 4, 64, 0xc0 };
    std.mem.writeInt(u32, ra[20..24], 300, .big);
    std.mem.writeInt(u32, ra[24..28], 200, .big);
    ra[32..48].* = .{ 0xfd, 0x91 } ++ @as([14]u8, @splat(0));
    const all_nodes: Address = .{ 0xff, 2 } ++ @as([13]u8, @splat(0)) ++ .{1};
    try ok(infra.transmit(&network.border, all_nodes, &ra));
    try std.testing.expectEqual(@as(u32, 300), lan.ip6_addr_valid_life[slot]);
    try std.testing.expectEqual(@as(u32, 200), lan.ip6_addr_pref_life[slot]);

    c.netif_set_down(lan);
    c.netif_set_up(lan);
    const static_address = lw.address(.{ 0xfd, 0x92 } ++ @as([14]u8, @splat(0)), lan);
    var reused: i8 = -1;
    try std.testing.expectEqual(@as(c.err_t, c.ERR_OK), c.netif_add_ip6_address(lan, &static_address, &reused));
    try std.testing.expectEqual(slot, @as(usize, @intCast(reused)));
    try std.testing.expectEqual(@as(u32, c.IP6_ADDR_LIFE_STATIC), lan.ip6_addr_valid_life[slot]);
    try std.testing.expectEqual(@as(u32, c.IP6_ADDR_LIFE_STATIC), lan.ip6_addr_pref_life[slot]);
    lw.invalidate_address(lan, slot);
    try network.process_at(now_ms);
}

fn udp_received(context: ?*anyopaque, _: [*c]c.udp_pcb, p: [*c]c.pbuf, _: [*c]const c.ip_addr_t, _: u16) callconv(.c) void {
    const received: *usize = @ptrCast(@alignCast(context.?));
    received.* += @intFromBool(c.pbuf_try_get_at(p, 0) == 0x5a);
    _ = c.pbuf_free(p);
}

fn site_local_multicast_delivery(network: *Network, source: Address) !void {
    {
        const scope = network.br.node.enter();
        defer scope.leave();
        try ok(ot.otIp6SubscribeMulticastAddress(network.br.node.instance, &.{ .mFields = .{ .m8 = site_group } }));
    }
    try network.run(100_000);
    const listener = c.udp_new_ip_type(c.IPADDR_TYPE_V6);
    if (listener == null) return error.NoUdpPcb;
    defer c.udp_remove(listener);
    c.udp_bind_netif(listener, &network.border.thread);
    const any = @import("lw.zig").ip6_as_ip(@import("lw.zig").address(@splat(0), &network.border.thread));
    try std.testing.expectEqual(@as(c.err_t, c.ERR_OK), c.udp_bind(listener, &any, 16509));
    var received: usize = 0;
    c.udp_recv(listener, udp_received, &received);
    const before = network.lan.site_frames;

    var bytes: [49]u8 = @splat(0);
    bytes[0] = 0x60;
    std.mem.writeInt(u16, bytes[4..6], 9, .big);
    bytes[6..8].* = .{ 17, 64 };
    bytes[8..24].* = source;
    bytes[24..40].* = site_group;
    std.mem.writeInt(u16, bytes[40..42], 16508, .big);
    std.mem.writeInt(u16, bytes[42..44], 16509, .big);
    std.mem.writeInt(u16, bytes[44..46], 9, .big);
    bytes[48] = 0x5a;
    std.mem.writeInt(u16, bytes[46..48], infra.transport_checksum(source, site_group, bytes[40..], 17), .big);
    {
        const scope = network.peer.node.enter();
        defer scope.leave();
        const instance = network.peer.node.instance;
        const message = ot.otIp6NewMessageFromBuffer(instance, &bytes, bytes.len, null) orelse return error.NoMessage;
        try ok(ot.otIp6Send(instance, message));
    }
    try network.run(3 * second);
    try std.testing.expectEqual(@as(usize, 1), received);
    try std.testing.expectEqual(before + @as(usize, @intFromBool(openthread.multicast_forwarding)), network.lan.site_frames);
}

fn stop_during_delivery(network: *Network, rs: []const u8) !void {
    const boundary = @import("ot_call.zig");
    const Probe = struct {
        var target: *router.BorderRouter = undefined;

        fn fill() void {
            @import("ot_call.zig").test_before_call = null;
            for (0..4) |i| {
                if (i == 1) target.stop();
                target.lock_core();
                defer target.unlock_core();
                target.enqueue_bytes(&.{ 136, @intCast(i) }, .{ .nd = .{
                    .source = lan_link,
                    .epoch = target.backbone_record.epoch,
                } });
            }
        }
    };
    const border = &network.border;
    try std.testing.expectEqual(0, border.inbox.count);
    const head = border.inbox.head;
    const full = border.drops.full;
    border.enqueue_bytes(rs, .{ .nd = .{ .source = lan_link, .epoch = border.backbone_record.epoch } });
    Probe.target = border;
    boundary.test_before_call = Probe.fill;
    defer boundary.test_before_call = null;
    try network.process_at(now_ms);

    // Only three arrivals fit while the original slot is borrowed.
    try std.testing.expectEqual(full + 1, border.drops.full);
    try std.testing.expectEqualSlices(u8, rs, border.inbox.packets[head].bytes[0..rs.len]);
    try std.testing.expectEqual(3, border.inbox.count);
    // One arrival precedes stop. A duplicate request cannot move it.
    border.stop();
    try std.testing.expectEqual(@as(?usize, 1), border.inbox.stop_place);
    const dropped = border.drops.phase;
    try network.process_at(now_ms);
    try std.testing.expectEqual(dropped + 2, border.drops.phase);
}

const startup_probe = struct {
    var lan: ?*Lan = null;
    var calls: usize = 0;
    var flap_at: usize = 0;

    fn before_call() void {
        calls += 1;
        if (calls != flap_at) return;
        c.netif_set_down(&lan.?.netif);
        c.netif_set_up(&lan.?.netif);
    }
};

test "startup LAN moves reset old addresses and MTU at every OpenThread checkpoint" {
    var network: Network = .{ .medium = .init(std.testing.allocator, 4) };
    defer network.medium.deinit();
    try network.br.init(&network.medium, 1);
    defer network.br.deinit();
    try network.peer.init(&network.medium, 2);
    defer network.peer.deinit();
    init_lwip();
    try network.lan.init();
    defer c.netif_remove(&network.lan.netif);
    {
        const scope = network.br.node.enter();
        defer scope.leave();
        const instance = network.br.node.instance;
        var dataset: abi.OperationalDataset = undefined;
        try ok(abi.otDatasetCreateNewNetwork(instance, &dataset));
        try ok(abi.otDatasetSetActive(instance, &dataset));
        try network.border.init(instance, &network.lan.netif, .{
            .context = &network.lan,
            .lock = Lan.lock,
            .unlock = Lan.unlock,
            .wake = Lan.wake,
            .now_ms = clock,
        });
    }
    startup_probe.lan = &network.lan;
    defer startup_probe.lan = null;
    const old_lan: Address = .{ 0xfd, 0x93 } ++ @as([14]u8, @splat(0));
    const link_address = @import("lw.zig").bytes(&network.lan.netif.ip6_addr[0].u_addr.ip6);
    const old_address = @import("lw.zig").address(old_lan[0..8].* ++ link_address[8..16].*, &network.lan.netif);

    // The first two calls only check whether start is allowed. Begin flapping
    // at the first OpenThread call after the startup lock is released.
    var last_checkpoint: usize = 0;
    var checkpoint: usize = 0;
    while (checkpoint == 0 or checkpoint <= last_checkpoint) : (checkpoint = if (checkpoint == 0) 3 else checkpoint + 1) {
        try network.lan.advertise_lan(old_lan, lan_link, 1280);
        try std.testing.expect(c.netif_get_ip6_addr_match(&network.lan.netif, &old_address) >= 0);
        try std.testing.expectEqual(@as(u16, 1280), network.lan.netif.mtu6);
        startup_probe.calls = 0;
        startup_probe.flap_at = checkpoint;
        {
            const scope = network.br.node.enter();
            defer scope.leave();
            @import("ot_call.zig").test_before_call = startup_probe.before_call;
            defer @import("ot_call.zig").test_before_call = null;
            try network.border.start();
        }
        if (checkpoint == 0) {
            last_checkpoint = startup_probe.calls;
            try std.testing.expect(last_checkpoint > 3);
        } else {
            try std.testing.expect(startup_probe.calls >= checkpoint);
            try std.testing.expect(c.netif_get_ip6_addr_match(&network.lan.netif, &old_address) < 0);
            try std.testing.expectEqual(@as(u16, 1500), network.lan.netif.mtu6);
        }
        try network.run(100_000);
        network.border.stop();
        try network.run(7 * second);
        try std.testing.expectEqual(.stopped, network.border.phase);
    }
    const scope = network.br.node.enter();
    defer scope.leave();
    try network.border.deinit();
}

const service_question = "\x00\x00\x00\x00\x00\x01\x00\x00\x00\x00\x00\x00" ++
    "\x08_fixture\x04_udp\x05local\x00\x00\x0c\x00\x01";

test "services discovery across outages" {
    var network: Network = .{ .medium = .init(std.testing.allocator, 3) };
    defer network.medium.deinit();
    try network.br.init(&network.medium, 1);
    defer network.br.deinit();
    try network.peer.init(&network.medium, 2);
    defer network.peer.deinit();
    init_lwip();
    try network.lan.init();
    defer c.netif_remove(&network.lan.netif);
    const br = network.br.node.instance;
    const peer = network.peer.node.instance;
    var dataset: abi.OperationalDataset = undefined;
    {
        const scope = network.br.node.enter();
        defer scope.leave();
        try ok(abi.otDatasetCreateNewNetwork(br, &dataset));
        try ok(abi.otDatasetSetActive(br, &dataset));
        try network.border.init(br, &network.lan.netif, .{
            .context = &network.lan,
            .lock = Lan.lock,
            .unlock = Lan.unlock,
            .now_ms = clock,
            .wake = Lan.wake,
            .lan_reset = Lan.lan_reset,
            .transmit_room = Lan.transmit_room,
        });
        try network.border.start();
    }
    const pool_start = pool_used();
    defer trace(&network, "discovery across outages", pool_start);
    const blocker = c.udp_new_ip_type(c.IPADDR_TYPE_V4);
    try std.testing.expect(blocker != null);
    var any = std.mem.zeroes(c.ip_addr_t);
    any.type = c.IPADDR_TYPE_V4;
    try std.testing.expectEqual(@as(c.err_t, c.ERR_OK), c.udp_bind(blocker, &any, 5353));
    try network.run(second);
    try std.testing.expect(network.border.services.udp[0].pcb != null);
    try std.testing.expect(network.border.services.mdns[0].pcb != null);
    try std.testing.expect(network.border.services.mdns[1].pcb == null);
    c.udp_remove(blocker);
    try network.run(second);
    try std.testing.expect(network.border.services.mdns[1].pcb != null);
    {
        const scope = network.br.node.enter();
        defer scope.leave();
        try ok(ot.otMdnsSetEnabled(br, false, 0));
        try std.testing.expect(network.border.services.mdns[0].pcb == null);
        try ok(ot.otMdnsSetEnabled(br, true, network.border.index));
        try std.testing.expect(network.border.services.mdns[0].pcb != null);
        const sent = network.border.services.counts.sent;
        const message = ot.otUdpNewMessage(br, null) orelse return error.NoMessage;
        try ok(ot.otMessageAppend(message, service_question, service_question.len));
        ot.otPlatMdnsSendMulticast(br, message, network.border.index);
        try std.testing.expect(network.border.services.counts.sent > sent);
        ot.otMdnsSetAutoEnableMode(br, true);
    }
    try network.run(33 * second);
    {
        const scope = network.br.node.enter();
        defer scope.leave();
        try std.testing.expect(ot.otBorderAgentGetUdpPort(br) != 0);
    }

    var service: ot.otSrpClientService = std.mem.zeroes(ot.otSrpClientService);
    service.mName = "_fixture._udp";
    service.mInstanceName = "MeshFixture";
    service.mPort = 4321;
    {
        const scope = network.peer.node.enter();
        defer scope.leave();
        try ok(abi.otDatasetSetActive(peer, &dataset));
        try ok(ot.otIp6SetEnabled(peer, true));
        try ok(ot.otThreadSetEnabled(peer, true));
        try ok(ot.otSrpClientSetHostName(peer, "fixture-host"));
        try ok(ot.otSrpClientEnableAutoHostAddress(peer));
        ot.otSrpClientEnableAutoStartMode(peer, null, null);
        try ok(ot.otSrpClientAddService(peer, &service));
    }
    try network.run(45 * second);
    try std.testing.expectEqual(@as(ot.otSrpClientItemState, ot.OT_SRP_CLIENT_ITEM_STATE_REGISTERED), service.mState);
    try std.testing.expect(network.lan.mdns_meshcop);
    try std.testing.expectEqual(dataset.mExtendedPanId.m8, network.lan.mdns_pan);
    network.lan.mdns_service = false;
    try network.lan.udp(lan_link, mdns_group, 5353, 5353, service_question);
    try network.run(second);
    try std.testing.expect(network.lan.mdns_service);

    {
        const scope = network.br.node.enter();
        defer scope.leave();
        var unresolved = lan_link;
        unresolved[15] += 77;
        const before = c.lwip_stats.memp[c.MEMP_PBUF_POOL].*.used;
        const sent = network.border.services.counts.sent;
        const message = ot.otUdpNewMessage(br, null) orelse return error.NoMessage;
        try ok(ot.otMessageAppend(message, service_question, service_question.len));
        ot.otPlatMdnsSendUnicast(br, message, &.{
            .mAddress = .{ .mFields = .{ .m8 = unresolved } },
            .mInfraIfIndex = network.border.index,
            .mPort = 5353,
        });
        try std.testing.expectEqual(sent + 1, network.border.services.counts.sent);
        try std.testing.expectEqual(before, c.lwip_stats.memp[c.MEMP_PBUF_POOL].*.used);
    }

    const counts = network.border.services.counts;
    const pool = c.lwip_stats.memp[c.MEMP_PBUF_POOL].*.used;
    const routing_count = network.border.inbox.count;
    network.lan.udp_zero_checksum = true;
    try network.lan.udp(lan_link, mdns_group, 5353, 5353, service_question);
    network.lan.udp_zero_checksum = false;
    try std.testing.expect(network.border.services.count == 0);
    const off_link: Address = .{ 0x20, 1, 0x0d, 0xb8, 0xaa } ++ @as([11]u8, @splat(0));
    try network.lan.udp(off_link, mdns_group, 5353, 5353, service_question);
    try network.lan.udp(lan_link, mdns_group, 5353, 5353, service_question[0..11]);
    network.lan.udp_wrong_length = true;
    try network.lan.udp(lan_link, mdns_group, 5353, 5353, service_question);
    network.lan.udp_wrong_length = false;
    try network.lan.udp(lan_link, mdns_group, 5353, 5353, &(@as([1250]u8, @splat(0))));
    for (0..32) |_| try network.lan.udp(lan_link, mdns_group, 5353, 5353, service_question);
    try std.testing.expectEqual(counts.off_link + 1, network.border.services.counts.off_link);
    try std.testing.expectEqual(counts.invalid + 3, network.border.services.counts.invalid);
    try std.testing.expectEqual(counts.oversized + 1, network.border.services.counts.oversized);
    try std.testing.expectEqual(counts.full + 22, network.border.services.counts.full);
    try std.testing.expect(network.border.services.count != 0);
    try std.testing.expectEqual(pool, c.lwip_stats.memp[c.MEMP_PBUF_POOL].*.used);
    try std.testing.expectEqual(routing_count, network.border.inbox.count);
    try network.run(second);

    const generation = network.border.services.mdns[0].generation;
    c.netif_set_link_down(&network.lan.netif);
    try network.run(9_999_000);
    try std.testing.expectEqual(.grace, network.border.phase);
    c.netif_set_link_up(&network.lan.netif);
    try network.run(second);
    try std.testing.expectEqual(generation, network.border.services.mdns[0].generation);
    try std.testing.expectEqual(.routing, network.border.phase);
    try check_discovery_returns(&network);

    c.netif_set_link_down(&network.lan.netif);
    try network.run(10 * second);
    try std.testing.expectEqual(.thread_only, network.border.phase);
    try std.testing.expect(network.border.services.mdns[0].pcb == null);
    c.netif_set_link_up(&network.lan.netif);
    try network.run(15 * second);
    try std.testing.expectEqual(.routing, network.border.phase);
    try std.testing.expect(network.border.services.mdns[0].generation != generation);
    try network.run(35 * second);
    try check_discovery_returns(&network);
    {
        var other: Lan = .{};
        try std.testing.expect(c.netif_add_noaddr(&other.netif, &other, Lan.init_netif, c.ip6_input) != null);
        defer c.netif_remove(&other.netif);
        c.netif_set_up(&other.netif);
        c.netif_set_link_up(&other.netif);
        const destination = @import("lw.zig").address(lan_source, &other.netif);
        var slot: i8 = 0;
        try std.testing.expectEqual(@as(c.err_t, c.ERR_OK), c.netif_add_ip6_address(&other.netif, &destination, &slot));
        c.netif_ip6_addr_set_state(&other.netif, slot, c.IP6_ADDR_PREFERRED);
        const foreign = network.border.services.counts.foreign_netif;
        try other.udp(lan_link, lan_source, 12345, 53, service_question);
        try std.testing.expectEqual(foreign + 1, network.border.services.counts.foreign_netif);
        const scope = network.br.node.enter();
        defer scope.leave();
        var socket: ot.otUdpSocket = std.mem.zeroes(ot.otUdpSocket);
        try ok(ot.otUdpOpen(br, &socket, null, null));
        defer ok(ot.otUdpClose(br, &socket)) catch @panic("close fixture socket");
        try ok(ot.otUdpBind(br, &socket, &std.mem.zeroes(ot.otSockAddr), ot.OT_NETIF_UNSPECIFIED));
        const message = ot.otUdpNewMessage(br, null) orelse return error.NoMessage;
        const info: abi.MessageInfo = .{
            .mSockAddr = .{ .mFields = .{ .m8 = lan_source } },
            .mPeerAddr = .{ .mFields = .{ .m8 = network.peer.mesh_local() } },
            .mSockPort = 0,
            .mPeerPort = 12345,
            .mHopLimit = 0,
        };
        const result = abi.otUdpSend(br, &socket, message, &info);
        if (result != ot.OT_ERROR_NONE) ot.otMessageFree(message);
        try std.testing.expectEqual(@as(ot.otError, ot.OT_ERROR_DROP), result);
        try std.testing.expectEqual(foreign + 2, network.border.services.counts.foreign_netif);
    }

    var surviving_count: usize = 0;
    var surviving_socket = std.mem.zeroes(ot.otUdpSocket);
    defer {
        const scope = network.br.node.enter();
        defer scope.leave();
        ok(ot.otUdpClose(br, &surviving_socket)) catch unreachable;
    }
    {
        const scope = network.br.node.enter();
        defer scope.leave();
        ot.otBorderAgentSetEnabled(br, false);
        ot.otBorderAgentSetEnabled(br, true);
        const previous_port = ot.otBorderAgentGetUdpPort(br);
        try std.testing.expect(previous_port >= 49152 and previous_port < 65535);
        ot.otBorderAgentSetEnabled(br, false);
        const occupied_port = previous_port + 1;
        const occupied = c.udp_new_ip_type(c.IPADDR_TYPE_V6);
        try std.testing.expect(occupied != null);
        defer c.udp_remove(occupied);
        var any_v6 = std.mem.zeroes(c.ip_addr_t);
        any_v6.type = c.IPADDR_TYPE_V6;
        try std.testing.expectEqual(@as(c.err_t, c.ERR_OK), c.udp_bind(occupied, &any_v6, occupied_port));
        ot.otBorderAgentSetEnabled(br, true);
        try std.testing.expectEqual(occupied_port + 1, ot.otBorderAgentGetUdpPort(br));
        var address = std.mem.zeroes(ot.otSockAddr);
        address.mPort = 16510;
        try ok(ot.otUdpOpen(br, &surviving_socket, count_udp, &surviving_count));
        try ok(ot.otUdpBind(br, &surviving_socket, &address, ot.OT_NETIF_BACKBONE));
        const remote: ot.otSockAddr = .{ .mAddress = .{ .mFields = .{ .m8 = lan_link } }, .mPort = 16511 };
        try ok(ot.otUdpConnect(br, &surviving_socket, &remote));
    }

    const config: ot.otDnsQueryConfig = .{
        .mServerSockAddr = .{ .mAddress = .{ .mFields = .{ .m8 = network.br.mesh_local() } }, .mPort = 53 },
        .mResponseTimeout = 8000,
        .mMaxTxAttempts = 1,
        .mRecursionFlag = ot.OT_DNS_FLAG_RECURSION_DESIRED,
        .mServiceMode = ot.OT_DNS_SERVICE_MODE_SRV,
        .mNat64Mode = 0,
        .mTransportProto = 0,
    };
    {
        const scope = network.br.node.enter();
        defer scope.leave();
        try ok(ot.otMdnsSetEnabled(br, false, 0));
        const wrong_index = @as(u32, network.border.index) + 100;
        try std.testing.expectEqual(@as(ot.otError, ot.OT_ERROR_INVALID_ARGS), ot.otMdnsSetEnabled(br, true, wrong_index));
        try std.testing.expect(!ot.otMdnsIsEnabled(br));
        try std.testing.expect(!network.border.services.mdns_wanted);
        try ok(ot.otMdnsSetEnabled(br, true, network.border.index));
    }
    try network.run(3 * second);
    try discover_lan(&network, &config);
    const prior = network.border.backbone_record.epoch;
    c.netif_set_down(&network.lan.netif);
    c.netif_set_up(&network.lan.netif);
    try network.run(35 * second);
    try std.testing.expect(network.border.backbone_record.epoch != prior);
    try check_discovery_returns(&network);
    const questions = network.lan.discovery_questions;
    try discover_lan(&network, &config);
    try std.testing.expect(network.lan.discovery_questions > questions);
    var dns: DnsAnswer = .{};
    try dns.start(&network.peer, &config);
    try network.run(second);
    try std.testing.expectEqual(@as(usize, 0), network.lan.upstream_len);
    try network.run(8 * second);
    try std.testing.expect(dns.status != null and dns.status != ot.OT_ERROR_NONE);
    const server = @import("lw.zig").ip6_as_ip(@import("lw.zig").address(lan_link, &network.lan.netif));
    network.lan.ipv4();
    try network.run(second);
    {
        const scope = network.br.node.enter();
        defer scope.leave();
        network.lan.refuse_unicast = true;
        const refused = network.border.services.counts.no_transmit_room;
        const sent = network.border.services.counts.sent;
        const message = ot.otUdpNewMessage(br, null) orelse return error.NoMessage;
        try ok(ot.otMessageAppend(message, service_question, service_question.len));
        ot.otPlatMdnsSendUnicast(br, message, &.{
            .mAddress = .{ .mFields = .{ .m8 = .{ 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 255, 255, 192, 0, 2, 9 } } },
            .mInfraIfIndex = network.border.index,
            .mPort = 5353,
        });
        try std.testing.expectEqual(refused + 1, network.border.services.counts.no_transmit_room);
        try std.testing.expectEqual(sent, network.border.services.counts.sent);
        const v4 = network.lan.mdns_ipv4;
        const multicast = ot.otUdpNewMessage(br, null) orelse return error.NoMessage;
        try ok(ot.otMessageAppend(multicast, service_question, service_question.len));
        ot.otPlatMdnsSendMulticast(br, multicast, network.border.index);
        try std.testing.expectEqual(v4 + 1, network.lan.mdns_ipv4);
        const nd = network.lan.advertisements;
        var advertisement: [16]u8 = @splat(0);
        advertisement[0] = 134;
        try ok(infra.transmit(&network.border, mdns_group, &advertisement));
        try std.testing.expectEqual(nd + 1, network.lan.advertisements);
        try std.testing.expectEqual(refused + 1, network.border.services.counts.no_transmit_room);
        network.lan.refuse_unicast = false;

        const unicast = ot.otUdpNewMessage(br, null) orelse return error.NoMessage;
        try ok(ot.otMessageAppend(unicast, service_question, service_question.len));
        const unicast_before = network.lan.mdns_ipv4;
        ot.otPlatMdnsSendUnicast(br, unicast, &.{
            .mAddress = .{ .mFields = .{ .m8 = .{ 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 255, 255, 192, 0, 2, 9 } } },
            .mInfraIfIndex = network.border.index,
            .mPort = 5353,
        });
        try std.testing.expectEqual(unicast_before, network.lan.mdns_ipv4);
        try network.lan.arp_reply();
        try std.testing.expectEqual(unicast_before + 1, network.lan.mdns_ipv4);
    }
    try network.run(second);
    const inbound = network.border.services.counts.received;
    try network.lan.mdns_input_v4(5353, service_question);
    try network.process_at(now_ms);
    try std.testing.expectEqual(inbound + 1, network.border.services.counts.received);

    // Off-subnet IPv4 with no gateway gives lwIP's real ERR_RTE every time.
    const first: c.ip_addr_t = .{ .type = c.IPADDR_TYPE_V4, .u_addr = .{ .ip4 = .{ .addr = @bitCast([4]u8{ 198, 51, 100, 2 }) } } };
    dns_setserver(0, &first);
    dns_setserver(1, &server);
    defer dns_setserver(0, &std.mem.zeroes(c.ip_addr_t));
    defer dns_setserver(1, &std.mem.zeroes(c.ip_addr_t));
    _ = try network.lan.solicit_neighbor(lan_link);
    const failures = network.border.services.counts.send_failed;
    try dns.start(&network.peer, &config);
    try network.run(second);
    try std.testing.expectEqual(@as(usize, 0), network.lan.upstream_len);
    try std.testing.expect(network.border.services.counts.send_failed >= failures + 2);
    try network.run(second);
    try std.testing.expectEqual(lan_link, network.lan.upstream_server);
    try reply_upstream(&network.lan);
    try network.run(second);
    try std.testing.expectEqual(@as(?ot.otError, ot.OT_ERROR_NONE), dns.status);
    try std.testing.expectEqual(lan_source, dns.address);

    {
        // With only one resolver, a local send error must leave it eligible.
        dns_setserver(0, &std.mem.zeroes(c.ip_addr_t));
        network.lan.upstream_len = 0;
        network.lan.reject_dns = true;
        const failed = network.border.services.counts.send_failed;
        try dns.start(&network.peer, &config);
        try network.run(300_000);
        try std.testing.expect(network.border.services.counts.send_failed > failed);
        try std.testing.expectEqual(@as(usize, 0), network.lan.upstream_len);
        network.lan.reject_dns = false;
        try network.run(3 * second);
        try std.testing.expectEqual(lan_link, network.lan.upstream_server);
        try std.testing.expect(network.lan.upstream_len > 12);
        try reply_upstream(&network.lan);
        try network.run(second);
        try std.testing.expectEqual(@as(?ot.otError, ot.OT_ERROR_NONE), dns.status);
        dns_setserver(0, &first);
    }

    {
        try dns.start(&network.peer, &config);
        try network.run(second);
        try std.testing.expectEqual(@as(usize, 1), open_queries(&network));

        const scope = network.br.node.enter();
        defer scope.leave();
        const no_buffer = network.border.services.counts.no_buffer;
        const failures_before = ot.otDnssdGetCounters(br).*.mUpstreamDnsCounters.mFailures;
        var held: [256]?*ot.otMessage = @splat(null);
        defer for (held) |entry| {
            if (entry) |message| ot.otMessageFree(message);
        };
        for (&held) |*entry| {
            entry.* = ot.otUdpNewMessage(br, null);
            if (entry.* == null) break;
        }
        var reply: [1100]u8 = @splat(0);
        @memcpy(reply[0..network.lan.upstream_len], network.lan.upstream[0..network.lan.upstream_len]);
        reply[2] = 0x80;
        try network.lan.udp(lan_link, network.lan.upstream_client, 53, network.lan.upstream_port, &reply);
        try network.process_at(now_ms);
        try std.testing.expectEqual(@as(usize, 0), open_queries(&network));
        try std.testing.expectEqual(no_buffer + 1, network.border.services.counts.no_buffer);
        try std.testing.expectEqual(failures_before + 1, ot.otDnssdGetCounters(br).*.mUpstreamDnsCounters.mFailures);
    }
    try network.run(8 * second);
    try std.testing.expect(dns.status != null and dns.status != ot.OT_ERROR_NONE);

    network.lan.upstream_len = 0;
    _ = try network.lan.solicit_neighbor(lan_link);
    try dns.start(&network.peer, &config);
    try network.run(second);
    try std.testing.expect(network.lan.upstream_len > 12);
    try std.testing.expectEqual(lan_link, network.lan.upstream_server);
    try std.testing.expectEqual(@as(usize, 1), open_queries(&network));
    try network.run(8 * second);
    try std.testing.expectEqual(@as(usize, 0), open_queries(&network));
    try std.testing.expect(dns.status != null and dns.status != ot.OT_ERROR_NONE);
    try dns.start(&network.peer, &config);
    try network.run(second);
    try std.testing.expectEqual(@as(usize, 1), open_queries(&network));
    {
        const scope = network.br.node.enter();
        defer scope.leave();
        for (&network.border.services.queries) |*query| {
            if (query.message == null) continue;
            ot.otPlatDnsCancelUpstreamQuery(br, query.transaction);
            break;
        }
    }
    try std.testing.expectEqual(@as(usize, 0), open_queries(&network));
    try reply_upstream(&network.lan);
    try network.run(8 * second);
    try std.testing.expect(dns.status != null and dns.status != ot.OT_ERROR_NONE);
    network.lan.upstream_len = 0;
    _ = try network.lan.solicit_neighbor(lan_link);
    try dns.start(&network.peer, &config);
    try network.run(second);
    try std.testing.expectEqual(@as(usize, 1), open_queries(&network));
    try std.testing.expect(network.lan.upstream_len > 12);
    {
        const scope = network.br.node.enter();
        defer scope.leave();
        ot.otSrpServerSetEnabled(br, true);
        try std.testing.expect(!ot.otSrpServerIsAutoEnableMode(br));
        // The CLI can select manual listening without changing the listening index.
        try ok(ot.otMdnsSetEnabled(br, true, network.border.index));
    }
    const goodbyes = network.lan.mdns_goodbyes;
    network.border.stop();
    try network.run(1400 * 1000);
    try std.testing.expectEqual(.stopping, network.border.phase);
    try std.testing.expect(network.border.services.mdns[0].pcb != null);
    try std.testing.expect(network.lan.mdns_goodbyes > goodbyes);
    try std.testing.expectEqual(@as(usize, 1), open_queries(&network));
    const received = network.border.services.counts.received;
    try reply_upstream(&network.lan);
    try network.run(50_000);
    try std.testing.expectEqual(received, network.border.services.counts.received);
    try std.testing.expectEqual(@as(?ot.otError, null), dns.status);
    try network.run(6 * second);
    try std.testing.expectEqual(.stopped, network.border.phase);
    try std.testing.expect(network.border.services.mdns[0].pcb == null);
    try std.testing.expectEqual(@as(usize, 0), open_queries(&network));
    {
        const scope = network.br.node.enter();
        defer scope.leave();
        try network.border.start();
        try std.testing.expect(ot.otSrpServerIsAutoEnableMode(br));
    }
    try network.run(75 * second);
    var other_peer = lan_link;
    other_peer[15] +%= 1;
    try network.lan.udp(other_peer, network.border.link_local().?, 16511, 16510, "x");
    try network.run(100_000);
    try std.testing.expectEqual(@as(usize, 0), surviving_count);
    try network.lan.udp(lan_link, network.border.link_local().?, 16511, 16510, "x");
    try network.run(100_000);
    try std.testing.expectEqual(@as(usize, 1), surviving_count);
    {
        const scope = network.br.node.enter();
        defer scope.leave();
        try ok(ot.otUdpClose(br, &surviving_socket));
    }

    try check_discovery_returns(&network);
    network.border.stop();
    try network.run(7 * second);
    const scope = network.br.node.enter();
    defer scope.leave();
    const resets = network.lan.admin_resets;
    c.netif_set_down(&network.lan.netif);
    c.netif_set_up(&network.lan.netif);
    try std.testing.expectEqual(resets + 1, network.lan.admin_resets);
    try network.border.deinit();
}

const udp_contract_port = 16520;
const udp_contract_send_port = 16521;

fn count_udp(context: ?*anyopaque, _: ?*ot.otMessage, _: ?*const ot.otMessageInfo) callconv(.c) void {
    const count: *usize = @ptrCast(@alignCast(context.?));
    count.* += 1;
}

fn send_mesh_udp(peer: *Device, destination: Address, source_port: u16, port: u16) !void {
    var bytes: [49]u8 = @splat(0);
    const source = peer.mesh_local();
    bytes[0] = 0x60;
    bytes[4..8].* = .{ 0, 9, 17, 64 };
    bytes[8..24].* = source;
    bytes[24..40].* = destination;
    std.mem.writeInt(u16, bytes[40..42], source_port, .big);
    std.mem.writeInt(u16, bytes[42..44], port, .big);
    bytes[44..46].* = .{ 0, 9 };
    bytes[48] = 'x';
    std.mem.writeInt(u16, bytes[46..48], infra.transport_checksum(source, destination, bytes[40..], 17), .big);
    const scope = peer.node.enter();
    defer scope.leave();
    const instance = peer.node.instance;
    const message = ot.otIp6NewMessageFromBuffer(instance, &bytes, bytes.len, null) orelse return error.NoMessage;
    try ok(ot.otIp6Send(instance, message));
}

fn platform_udp_contract(network: *Network) !void {
    const br = network.br.node.instance;
    const peer = network.peer.node.instance;
    var peer_socket: ot.otUdpSocket = undefined;
    var peer_count: usize = 0;
    {
        const scope = network.peer.node.enter();
        defer scope.leave();
        try ok(ot.otUdpOpen(peer, &peer_socket, count_udp, &peer_count));
        var local = std.mem.zeroes(ot.otSockAddr);
        local.mPort = udp_contract_send_port;
        try ok(ot.otUdpBind(peer, &peer_socket, &local, ot.OT_NETIF_THREAD_INTERNAL));
    }
    defer {
        const scope = network.peer.node.enter();
        defer scope.leave();
        ok(ot.otUdpClose(peer, &peer_socket)) catch unreachable;
    }
    {
        const scope = network.br.node.enter();
        defer scope.leave();
        try ok(ot.otIp6SubscribeMulticastAddress(br, &.{ .mFields = .{ .m8 = site_group } }));
    }
    defer {
        const scope = network.br.node.enter();
        defer scope.leave();
        ok(ot.otIp6UnsubscribeMulticastAddress(br, &.{ .mFields = .{ .m8 = site_group } })) catch unreachable;
    }
    const cases = [_]struct { netif: ot.otNetifIdentifier, mesh: usize, lan: usize }{
        .{ .netif = ot.OT_NETIF_THREAD_INTERNAL, .mesh = 1, .lan = 0 },
        .{ .netif = ot.OT_NETIF_THREAD_HOST, .mesh = 1, .lan = 0 },
        .{ .netif = ot.OT_NETIF_UNSPECIFIED, .mesh = 1, .lan = 1 },
        .{ .netif = ot.OT_NETIF_BACKBONE, .mesh = 0, .lan = 1 },
    };
    for (cases) |case| {
        var socket: ot.otUdpSocket = undefined;
        var received: usize = 0;
        var local = std.mem.zeroes(ot.otSockAddr);
        local.mPort = udp_contract_port;
        {
            const scope = network.br.node.enter();
            defer scope.leave();
            try ok(ot.otUdpOpen(br, &socket, count_udp, &received));
            try std.testing.expect(socket.mHandle == null);
            try ok(ot.otUdpBind(br, &socket, &local, case.netif));
        }
        defer {
            const scope = network.br.node.enter();
            defer scope.leave();
            ok(ot.otUdpClose(br, &socket)) catch unreachable;
        }
        if (case.mesh != 0) {
            for ([_]bool{ false, true }) |multicast| {
                for ([_]bool{ false, true }) |loop| {
                    var info = std.mem.zeroes(abi.MessageInfo);
                    info.mPeerAddr.mFields.m8 = if (multicast) site_group else network.br.mesh_local();
                    info.mPeerPort = udp_contract_port;
                    info.flags.multicast_loop = loop;
                    try udp_send(&network.br, &socket, info);
                    try expect_callbacks(0, received);
                    try network.run(second);
                    try expect_callbacks(@as(usize, @intFromBool(!multicast or loop)), received);
                    received = 0;
                }
            }
        }
        try send_mesh_udp(&network.peer, network.br.mesh_local(), 16511, udp_contract_port);
        try network.run(second);
        try expect_callbacks(case.mesh, received);
        received = 0;
        try send_mesh_udp(&network.peer, site_group, 16511, udp_contract_port);
        try network.run(second);
        try expect_callbacks(case.mesh, received);
        received = 0;
        try network.lan.udp(lan_link, network.border.link_local().?, 16511, udp_contract_port, "x");
        try network.run(second);
        try expect_callbacks(case.lan, received);
        for ([_]bool{ false, true }) |host| {
            const goes_to_lan = case.netif == ot.OT_NETIF_BACKBONE or (case.netif == ot.OT_NETIF_UNSPECIFIED and host);
            const peer_before = peer_count;
            const lan_before = network.lan.contract_sends;
            {
                const scope = network.br.node.enter();
                defer scope.leave();
                const message = ot.otUdpNewMessage(br, null) orelse return error.NoMessage;
                try ok(ot.otMessageAppend(message, "x", 1));
                var info = std.mem.zeroes(abi.MessageInfo);
                info.mPeerAddr.mFields.m8 = if (goes_to_lan) mdns_group else network.peer.mesh_local();
                info.mPeerPort = udp_contract_send_port;
                info.flags.is_host_interface = host;
                const result = abi.otUdpSend(br, &socket, message, &info);
                if (result != ot.OT_ERROR_NONE) ot.otMessageFree(message);
                try ok(result);
            }
            try network.run(second);
            try expect_callbacks(peer_before + @intFromBool(!goes_to_lan), peer_count);
            try std.testing.expectEqual(lan_before + @intFromBool(goes_to_lan), network.lan.contract_sends);
        }
        {
            const scope = network.br.node.enter();
            defer scope.leave();
            try ok(ot.otUdpBind(br, &socket, &local, ot.OT_NETIF_THREAD_INTERNAL));
            try std.testing.expect(socket.mHandle == null);
            try ok(ot.otUdpBind(br, &socket, &local, case.netif));
            try ok(ot.otUdpClose(br, &socket));
            try std.testing.expect(socket.mHandle == null);
        }
    }
}

fn check_discovery_returns(network: *Network) !void {
    network.lan.mdns_service = false;
    network.lan.mdns_meshcop = false;
    try network.lan.udp(lan_link, mdns_group, 5353, 5353, service_question);
    try network.run(second);
    try std.testing.expect(network.lan.mdns_service);
    try network.lan.udp(lan_link, mdns_group, 5353, 5353, service_question[0..12] ++ "\x08_meshcop\x04_udp\x05local\x00\x00\x0c\x00\x01");
    try network.run(second);
    try std.testing.expect(network.lan.mdns_meshcop);
}

extern fn dns_setserver(index: u8, address: *const c.ip_addr_t) void;

const DnsAnswer = struct {
    status: ?ot.otError = null,
    address: Address = undefined,

    fn start(self: *DnsAnswer, peer: *Device, config: *const ot.otDnsQueryConfig) !void {
        self.status = null;
        const scope = peer.node.enter();
        defer scope.leave();
        try ok(ot.otDnsClientResolveAddress(peer.node.instance, "host.example.net.", received, self, config));
    }

    fn received(status: ot.otError, response: ?*const ot.otDnsAddressResponse, context: ?*anyopaque) callconv(.c) void {
        const self: *DnsAnswer = @ptrCast(@alignCast(context.?));
        self.status = status;
        if (status != ot.OT_ERROR_NONE) return;
        var address: ot.otIp6Address = undefined;
        self.status = ot.otDnsAddressResponseGetAddress(response, 0, &address, null);
        if (self.status == ot.OT_ERROR_NONE) self.address = address.mFields.m8;
    }
};

fn dns_reply(wire: *[128]u8, query: []const u8) ![]const u8 {
    // The fixture sends a single AAAA question with no additional records.
    try std.testing.expect(query.len >= 12 and query.len + 28 <= wire.len);
    @memcpy(wire[0..query.len], query);
    wire[2..4].* = .{ 0x81, 0x80 };
    wire[6..8].* = .{ 0, 1 };
    const answer = "\xc0\x0c\x00\x1c\x00\x01\x00\x00\x00\x3c\x00\x10" ++ lan_source;
    @memcpy(wire[query.len..][0..answer.len], answer);
    return wire[0 .. query.len + answer.len];
}

fn reply_upstream(lan: *Lan) !void {
    var wire: [128]u8 = undefined;
    try lan.udp(lan.upstream_server, lan.upstream_client, 53, lan.upstream_port, try dns_reply(&wire, lan.upstream[0..lan.upstream_len]));
}

fn open_queries(network: *Network) usize {
    var count: usize = 0;
    for (&network.border.services.queries) |*query| count += @intFromBool(query.message != null);
    return count;
}

const DiscoveryAnswer = struct {
    found: bool = false,
    port: u16 = 0,
    status: ?ot.otError = null,

    fn browse(status: ot.otError, response: ?*const ot.otDnsBrowseResponse, context: ?*anyopaque) callconv(.c) void {
        const self: *DiscoveryAnswer = @ptrCast(@alignCast(context.?));
        self.status = status;
        if (status != ot.OT_ERROR_NONE) return;
        var label: [64]u8 = undefined;
        if (ot.otDnsBrowseResponseGetServiceInstance(response, 0, &label, label.len) == ot.OT_ERROR_NONE)
            self.found = std.mem.eql(u8, std.mem.sliceTo(&label, 0), "LanFixture");
    }

    fn resolve(status: ot.otError, response: ?*const ot.otDnsServiceResponse, context: ?*anyopaque) callconv(.c) void {
        if (status != ot.OT_ERROR_NONE) return;
        const self: *DiscoveryAnswer = @ptrCast(@alignCast(context.?));
        var info: ot.otDnsServiceInfo = std.mem.zeroes(ot.otDnsServiceInfo);
        if (ot.otDnsServiceResponseGetServiceInfo(response, &info) == ot.OT_ERROR_NONE)
            self.port = info.mPort;
    }
};

fn discover_lan(network: *Network, config: *const ot.otDnsQueryConfig) !void {
    const local_type = "\x05_test\x04_udp\x05local\x00";
    const local_instance = "\x0aLanFixture" ++ local_type;
    const announcement = "\x00\x00\x84\x00\x00\x00\x00\x04\x00\x00\x00\x00" ++
        local_type ++ "\x00\x0c\x00\x01\x00\x00\x00\x78\x00" ++ [1]u8{local_instance.len} ++ local_instance ++
        local_instance ++ "\x00\x21\x80\x01\x00\x00\x00\x78\x00\x11\x00\x00\x00\x00\x10\x92\x03lan\x05local\x00" ++
        local_instance ++ "\x00\x10\x80\x01\x00\x00\x00\x78\x00\x04\x03x=y" ++
        "\x03lan\x05local\x00\x00\x1c\x80\x01\x00\x00\x00\x78\x00\x10" ++ lan_source;
    const name = "_test._udp.default.service.arpa.";
    var answer: DiscoveryAnswer = .{};
    const peer = network.peer.node.instance;
    {
        const scope = network.peer.node.enter();
        defer scope.leave();
        try ok(ot.otDnsClientBrowse(peer, name, DiscoveryAnswer.browse, &answer, config));
    }
    try network.run(second);
    try network.lan.udp(lan_link, mdns_group, 5353, 5353, announcement);
    try network.run(7 * second);
    if (!answer.found) {
        const scope = network.br.node.enter();
        defer scope.leave();
        std.debug.print("browse status={any} outbound questions={d} DNS-SD={any} socket counters={any} mesh drops={d}\n", .{
            answer.status,
            network.lan.discovery_questions,
            ot.otDnssdGetCounters(network.br.node.instance).*,
            network.border.services.counts,
            network.border.drops.mesh,
        });
    }
    try std.testing.expect(answer.found);
    {
        const scope = network.peer.node.enter();
        defer scope.leave();
        try ok(ot.otDnsClientResolveService(peer, "LanFixture", name, DiscoveryAnswer.resolve, &answer, config));
    }
    try network.run(second);
    try network.lan.udp(lan_link, mdns_group, 5353, 5353, announcement);
    try network.run(7 * second);
    try std.testing.expectEqual(@as(u16, 4242), answer.port);
}

const Allocation = struct { ptr: ?*anyopaque = null, size: usize = 0, handed: bool = false };
var allocations: [128]Allocation = @splat(.{});
var allocated: usize = 0;
var released: usize = 0;
var refuse_allocation = false;

export fn fixture_allocate(size: usize) ?*anyopaque {
    if (refuse_allocation) return null;
    for (&allocations) |*entry| {
        if (entry.ptr != null) continue;
        const ptr = std.c.malloc(size) orelse return null;
        entry.* = .{ .ptr = ptr, .size = size };
        allocated += 1;
        return ptr;
    }
    return null;
}

export fn fixture_calloc(count: usize, size: usize) ?*anyopaque {
    const ptr = fixture_allocate(count * size) orelse return null;
    @memset(@as([*]u8, @ptrCast(ptr))[0 .. count * size], 0);
    return ptr;
}

export fn fixture_free(ptr: ?*anyopaque) void {
    if (ptr == null) return;
    for (&allocations) |*entry| {
        if (entry.ptr != ptr) continue;
        entry.* = .{};
        released += 1;
        std.c.free(ptr);
        return;
    }
    @panic("unknown lwIP allocation");
}

fn held_packets() !struct { count: usize = 0, bytes: usize = 0, max: usize = 0 } {
    var count: usize = 0;
    var bytes: usize = 0;
    var max: usize = 0;
    for (allocations) |entry| {
        if (entry.size < 1200) continue;
        const p: *c.pbuf = @ptrCast(@alignCast(entry.ptr.?));
        try std.testing.expectEqual(1, p.ref);
        try std.testing.expect(!entry.handed);
        count += 1;
        bytes += entry.size;
        max = @max(max, entry.size);
    }
    return .{ .count = count, .bytes = bytes, .max = max };
}

fn pool_used() usize {
    return c.lwip_stats.memp[c.MEMP_PBUF_POOL].*.used;
}

fn trace(n: *Network, name: []const u8, initial: usize) void {
    var generations: [n.border.services.udp.len]u32 = undefined;
    for (&generations, n.border.services.udp) |*value, endpoint| value.* = endpoint.generation;
    std.debug.print("{s} ms={d} generations={any} pcbs={d} groups={d} pool={d}->{d}\n", .{
        name,                                                                                      now_ms,  generations, c.lwip_stats.memp[c.MEMP_UDP_PCB].*.used,
        c.lwip_stats.memp[c.MEMP_MLD6_GROUP].*.used + c.lwip_stats.memp[c.MEMP_IGMP_GROUP].*.used, initial, pool_used(),
    });
}

fn expect_callbacks(expected: usize, actual: usize) !void {
    std.debug.print("ms={d} callbacks expected={d} actual={d}\n", .{ now_ms, expected, actual });
    try std.testing.expectEqual(expected, actual);
}

fn setup(n: *Network) !void {
    n.* = .{ .medium = .init(std.testing.allocator, 3) };
    try n.br.init(&n.medium, 1);
    try n.peer.init(&n.medium, 2);
    init_lwip();
    try n.lan.init();
    n.lan.ipv4();
    const scope = n.br.node.enter();
    defer scope.leave();
    var dataset: abi.OperationalDataset = undefined;
    const br = n.br.node.instance;
    try ok(abi.otDatasetCreateNewNetwork(br, &dataset));
    try ok(abi.otDatasetSetActive(br, &dataset));
    try n.border.init(br, &n.lan.netif, .{ .context = &n.lan, .lock = Lan.lock, .unlock = Lan.unlock, .now_ms = clock, .wake = Lan.wake, .lan_reset = Lan.lan_reset, .transmit_room = Lan.transmit_room });
}

fn start_network(n: *Network) !void {
    {
        const scope = n.br.node.enter();
        defer scope.leave();
        try n.border.start();
    }
    try n.run(second);
}

fn teardown(n: *Network) void {
    n.border.stop();
    n.run(7 * second) catch @panic("stop");
    {
        const scope = n.br.node.enter();
        defer scope.leave();
        n.border.deinit() catch @panic("deinit");
    }
    c.etharp_cleanup_netif(&n.lan.netif);
    c.netif_remove(&n.lan.netif);
    n.peer.deinit();
    n.br.deinit();
    n.medium.deinit();
}

fn send_unicast(n: *Network, address: Address) !void {
    const scope = n.br.node.enter();
    defer scope.leave();
    const br = n.br.node.instance;
    const message = ot.otUdpNewMessage(br, null) orelse return error.NoMessage;
    try ok(ot.otMessageAppend(message, &@as([1232]u8, @splat(0)), 1232));
    ot.otPlatMdnsSendUnicast(br, message, &.{ .mAddress = .{ .mFields = .{ .m8 = address } }, .mPort = 5353, .mInfraIfIndex = n.border.index });
}

fn neighbour(v4: bool, id: u8) Address {
    var address: Address = if (v4) .{ 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 255, 255, 192, 0, 2, 0 } else lan_link;
    address[15] = id;
    return address;
}

extern fn etharp_tmr() void;
extern fn nd6_tmr() void;

test "services neighbour retention and release" {
    var n: Network = undefined;
    try setup(&n);
    const pool_start = pool_used();
    defer trace(&n, "neighbour retention and release", pool_start);
    defer teardown(&n);
    try start_network(&n);
    const pool = &c.lwip_stats.memp[c.MEMP_PBUF_POOL].*.used;
    const before = pool.*;
    const baseline = allocated - released;
    for (10..20) |i| try send_unicast(&n, neighbour(true, @intCast(i)));
    const arp = try held_packets();
    try std.testing.expectEqual(10, arp.count);
    try send_unicast(&n, neighbour(true, 10));
    for (10..14) |i| try send_unicast(&n, neighbour(false, @intCast(i)));
    const both = try held_packets();
    try std.testing.expectEqual(14, both.count);
    try std.testing.expectEqual(4, c.lwip_stats.memp[c.MEMP_ND6_QUEUE].*.used);
    const failed = n.border.services.counts.send_failed;
    try send_unicast(&n, neighbour(false, 15));
    try std.testing.expectEqual(failed + 1, n.border.services.counts.send_failed);
    try std.testing.expectEqual(before, pool.*);
    // blob_osi malloc prefix, TLSF size word, rounding and unsplittable tail.
    const overhead = both.max - 1232 - c.PBUF_TRANSPORT - @sizeOf(c.pbuf) + 8 + 4 + 7 + 15;
    try std.testing.expect(overhead <= 64);
    var nd: [infra.max_payload]u8 = @splat(0);
    nd[0] = 134;
    try ok(infra.transmit(&n.border, infra.all_routers, &nd));
    nd[0] = 136;
    try ok(infra.transmit(&n.border, neighbour(false, 10), &nd));
    try std.testing.expectEqual(14, (try held_packets()).count);
    try std.testing.expectEqual(before, pool.*);
    const target = neighbour(false, 11);
    var na: [32]u8 = .{ 136, 0, 0, 0, 0x60, 0, 0, 0 } ++ target ++ .{ 2, 1, 2, 0, 0, 0, 0, 11 };
    try n.lan.input(target, n.border.link_local().?, 58, 255, &na);
    const remaining = (try held_packets()).count;
    try std.testing.expectEqual(13, remaining);
    try send_unicast(&n, target);
    try std.testing.expectEqual(remaining, (try held_packets()).count);
    for (0..10) |_| {
        etharp_tmr();
        nd6_tmr();
    }
    try std.testing.expectEqual(0, (try held_packets()).count);
    try std.testing.expectEqual(baseline, allocated - released);
    std.debug.print("arp_capacity=10 arp_peak={d} arp_retained_bytes={d} nd6_capacity=4 nd6_peak={d} nd6_retained_bytes={d} service_payload_max=1232 actual_allocation_max={d} rx_pool_retained_by_services=0 retained_after_resolution={d} retained_after_expiry=0 allocation_overhead_max={d} admission_allowance=64\n", .{ arp.count, arp.bytes, both.count - arp.count, both.bytes - arp.bytes, both.max, remaining, overhead });
}

const lw = @import("lw.zig");
const query_wire = "\x12\x34\x01\x00\x00\x01\x00\x00\x00\x00\x00\x00\x04host\x07example\x03net\x00\x00\x1c\x00\x01";

fn answer_neighbor(n: *Network, target: Address) !void {
    var na: [32]u8 = .{ 136, 0, 0, 0, 0x60, 0, 0, 0 } ++ target ++ .{ 2, 1, 2, 0, 0, 0, 0, 11 };
    try n.lan.input(target, lw.bytes(lw.ip6(&n.lan.netif.ip6_addr[0])), 58, 255, &na);
}

test "services late neighbour resolution" {
    for ([_]enum { stopped, restart, reset }{ .stopped, .restart, .reset }) |mode| {
        var n: Network = undefined;
        try setup(&n);
        const pool_start = pool_used();
        defer trace(&n, "late neighbour resolution", pool_start);
        defer teardown(&n);
        try start_network(&n);
        const server = neighbour(false, 19);
        dns_setserver(0, &lw.ip6_as_ip(lw.address(server, &n.lan.netif)));
        defer dns_setserver(0, &std.mem.zeroes(c.ip_addr_t));
        _ = try n.lan.solicit_neighbor(lan_link);
        try n.lan.udp(lan_link, n.border.link_local().?, 45999, 53, query_wire);
        try n.run(100_000);
        try std.testing.expectEqual(1, open_queries(&n));
        try send_unicast(&n, neighbour(true, 9));
        try send_unicast(&n, neighbour(false, 10));
        try std.testing.expectEqual(2, (try held_packets()).count);
        try std.testing.expectEqual(2, c.lwip_stats.memp[c.MEMP_ND6_QUEUE].*.used);
        if (mode == .reset) {
            c.netif_set_down(&n.lan.netif);
            c.netif_set_up(&n.lan.netif);
            try n.process_at(now_ms);
        } else {
            n.border.stop();
            for (0..70) |_| {
                try n.run(100_000);
                if (n.border.phase == .stopped) break;
            }
            try std.testing.expectEqual(.stopped, n.border.phase);
            try std.testing.expectEqual(0, c.lwip_stats.memp[c.MEMP_UDP_PCB].*.used);
            if (mode == .restart) {
                const scope = n.br.node.enter();
                defer scope.leave();
                try n.border.start();
                try n.border.process();
            }
        }
        try std.testing.expectEqual(0, open_queries(&n));
        const v4 = n.lan.mdns_ipv4;
        const v6 = n.lan.mdns_unicast6;
        try n.lan.arp_reply();
        try answer_neighbor(&n, neighbour(false, 10));
        try answer_neighbor(&n, server);
        try std.testing.expectEqual(v4 + @as(usize, @intFromBool(mode != .reset)), n.lan.mdns_ipv4);
        try std.testing.expectEqual(v6 + @as(usize, @intFromBool(mode != .reset)), n.lan.mdns_unicast6);
        try std.testing.expectEqual(mode != .reset, n.lan.upstream_len != 0);
        if (n.lan.upstream_len != 0) {
            try reply_upstream(&n.lan);
            try std.testing.expect(n.border.services.count == 0);
        }
        try std.testing.expectEqual(0, (try held_packets()).count);
        if (mode == .restart) {
            const old_port = n.lan.upstream_port;
            var stale = n.lan.upstream;
            stale[2] |= 0x80;
            try issue_query(&n);
            try n.lan.udp(server, n.lan.upstream_client, 53, old_port, stale[0..n.lan.upstream_len]);
            try n.process_at(now_ms);
            try std.testing.expectEqual(1, open_queries(&n));
            try expect_callbacks(0, n.lan.dns_answers);
            try reply_upstream(&n.lan);
            try n.process_at(now_ms);
            try expect_callbacks(1, n.lan.dns_answers);
        }
        std.debug.print("late {t} queued_at_stop=3 late_v4={d} late_dns={any} live_queries={d}\n", .{ mode, n.lan.mdns_ipv4 - v4, n.lan.upstream_len != 0, open_queries(&n) });
    }
}

extern fn ethernet_input(p: *c.pbuf, netif: *c.netif) c.err_t;
const Station = struct {
    queue: [6]*c.pbuf = undefined,
    count: usize = 0,
    refused: usize = 0,
    consumed: usize = 0,

    fn submit(self: *Station, frame: []const u8) !void {
        if (self.count == self.queue.len) {
            self.refused += 1;
            return;
        }
        const p = c.pbuf_alloc(c.PBUF_RAW, @intCast(frame.len), c.PBUF_POOL) orelse return error.NoPbuf;
        errdefer _ = c.pbuf_free(p);
        try std.testing.expectEqual(c.ERR_OK, c.pbuf_take(p, frame.ptr, @intCast(frame.len)));
        self.queue[self.count] = p;
        self.count += 1;
    }

    fn drain(self: *Station, netif: *c.netif) !void {
        for (self.queue[0..self.count]) |p| {
            try std.testing.expectEqual(c.ERR_OK, ethernet_input(p, netif));
            self.consumed += 1;
        }
        self.count = 0;
    }
};

fn ethernet_udp(v6: bool, dest: Address, port: u16, payload: []const u8, frame: []u8) []u8 {
    @memset(frame, 0);
    frame[0..12].* = .{ 2, 0, 0, 0, 0, 1, 2, 0, 0, 0, 0, 9 };
    const ip = frame[14..];
    const offset: usize = if (v6) 40 else 20;
    const segment = ip[offset..][0 .. payload.len + 8];
    std.mem.writeInt(u16, segment[0..2], 5353, .big);
    std.mem.writeInt(u16, segment[2..4], port, .big);
    std.mem.writeInt(u16, segment[4..6], @intCast(segment.len), .big);
    @memcpy(segment[8..], payload);
    if (v6) {
        frame[12..14].* = .{ 0x86, 0xdd };
        ip[0] = 0x60;
        ip[4..6].* = segment[4..6].*;
        ip[6..8].* = .{ 17, 255 };
        ip[8..24].* = lan_link;
        ip[24..40].* = dest;
        std.mem.writeInt(u16, segment[6..8], infra.transport_checksum(lan_link, dest, segment, 17), .big);
    } else {
        frame[12] = 8;
        ip[0] = 0x45;
        std.mem.writeInt(u16, ip[2..4], @intCast(offset + segment.len), .big);
        ip[8..10].* = .{ 255, 17 };
        ip[12..16].* = .{ 192, 0, 2, 9 };
        ip[16..20].* = dest[12..16].*;
        ip[10..12].* = @bitCast(c.inet_chksum(ip.ptr, 20));
    }
    return frame[0..@max(60, 14 + offset + segment.len)];
}

fn learned_station(netif: *c.netif) bool {
    var mac: [*c]c.eth_addr = null;
    var found: [*c]const c.ip4_addr_t = null;
    const ip: c.ip4_addr_t = .{ .addr = @bitCast([4]u8{ 192, 0, 2, 9 }) };
    _ = c.etharp_find_addr(netif, &ip, &mac, &found);
    return found != null and found.*.addr == ip.addr;
}

test "services queued station input" {
    var n: Network = undefined;
    try setup(&n);
    const pool_start = pool_used();
    defer trace(&n, "queued station input", pool_start);
    defer teardown(&n);
    n.lan.netif.flags |= c.NETIF_FLAG_ETHARP;
    try start_network(&n);
    const pool = &c.lwip_stats.memp[c.MEMP_PBUF_POOL].*.used;
    const before = pool.*;
    var station: Station = .{};
    for ([_]bool{ false, true }) |admin| {
        var frame: [1514]u8 = undefined;
        const full: [1232]u8 = @splat(0);
        try station.submit(&.{ 2, 0, 0, 0, 0, 1, 2, 0, 0, 0, 0, 9, 8, 6, 0, 1, 8, 0, 6, 4, 0, 2, 2, 0, 0, 0, 0, 9, 192, 0, 2, 9, 2, 0, 0, 0, 0, 1, 192, 0, 2, 1 });
        try station.submit(ethernet_udp(true, n.border.link_local().?, 53, query_wire, &frame));
        for (0..5) |i| try station.submit(ethernet_udp(i % 2 == 0, if (i % 2 == 0) mdns_group else neighbour(true, 1), 5353, &full, &frame));
        const peak = pool.*;
        try std.testing.expect(peak > before + 6);
        const received = n.border.services.counts.received;
        try station.drain(&n.lan.netif);
        try std.testing.expect(n.border.services.count != 0);
        try std.testing.expectEqual(before, pool.*);
        try std.testing.expectEqual(0, n.border.inbox.count);
        try std.testing.expect(learned_station(&n.lan.netif));
        if (admin) {
            c.netif_set_down(&n.lan.netif);
            c.netif_set_up(&n.lan.netif);
        } else {
            c.netif_set_link_down(&n.lan.netif);
            c.netif_set_link_up(&n.lan.netif);
        }
        try n.process_at(now_ms);
        try std.testing.expectEqual(received, n.border.services.counts.received);
        try std.testing.expectEqual(0, open_queries(&n));
        try std.testing.expectEqual(!admin, learned_station(&n.lan.netif));
        std.debug.print("station submitted={d} consumed={d} refused={d} peak_pool_used={d} pool_after_drain={d} routing_service_entries={d}\n", .{ station.consumed + station.refused, station.consumed, station.refused, peak, pool.*, n.border.inbox.count });
    }
}

fn attach_peer(n: *Network) !void {
    try start_network(n);
    try join_peer(n);
}

fn join_peer(n: *Network) !void {
    try n.run(33 * second);
    var dataset: abi.OperationalDataset = undefined;
    {
        const scope = n.br.node.enter();
        defer scope.leave();
        try ok(abi.otDatasetGetActive(n.br.node.instance, &dataset));
    }
    {
        const scope = n.peer.node.enter();
        defer scope.leave();
        const peer = n.peer.node.instance;
        try ok(abi.otDatasetSetActive(peer, &dataset));
        try ok(ot.otIp6SetEnabled(peer, true));
        try ok(ot.otThreadSetEnabled(peer, true));
    }
    try n.run(45 * second);
    try std.testing.expect(n.peer.omr() != null);
}

fn udp_send(device: *Device, socket: *ot.otUdpSocket, info: abi.MessageInfo) !void {
    const scope = device.node.enter();
    defer scope.leave();
    const instance = device.node.instance;
    const message = ot.otUdpNewMessage(instance, null) orelse return error.NoMessage;
    errdefer ot.otMessageFree(message);
    try ok(ot.otMessageAppend(message, "x", 1));
    try ok(abi.otUdpSend(instance, socket, message, &info));
}

test "services native UDP delivery" {
    var n: Network = undefined;
    try setup(&n);
    const pool_start = pool_used();
    defer trace(&n, "native UDP delivery", pool_start);
    defer teardown(&n);
    try attach_peer(&n);
    try platform_udp_contract(&n);
}

const Reply = struct {
    info: abi.MessageInfo = undefined,
    calls: usize = 0,
    fn receive(ctx: ?*anyopaque, _: ?*ot.otMessage, info: ?*const ot.otMessageInfo) callconv(.c) void {
        const self: *Reply = @ptrCast(@alignCast(ctx.?));
        self.info = @as(*align(1) const abi.MessageInfo, @ptrCast(info.?)).*;
        self.calls += 1;
    }
};

test "services cross interface address" {
    var n: Network = undefined;
    try setup(&n);
    const pool_start = pool_used();
    defer trace(&n, "cross interface address", pool_start);
    defer teardown(&n);
    try attach_peer(&n);
    var sockets: [2]ot.otUdpSocket = undefined;
    var replies: [2]Reply = @splat(.{});
    const devices = [_]*Device{ &n.br, &n.peer };
    for (devices, &sockets, &replies, 0..) |d, *s, *r, i| {
        const scope = d.node.enter();
        defer scope.leave();
        try ok(ot.otUdpOpen(d.node.instance, s, Reply.receive, r));
        var local = std.mem.zeroes(ot.otSockAddr);
        local.mPort = if (i == 0) udp_contract_port else udp_contract_send_port;
        try ok(ot.otUdpBind(d.node.instance, s, &local, if (i == 0) ot.OT_NETIF_UNSPECIFIED else ot.OT_NETIF_THREAD_INTERNAL));
    }
    defer for (devices, &sockets) |d, *s| {
        const scope = d.node.enter();
        defer scope.leave();
        ok(ot.otUdpClose(d.node.instance, s)) catch unreachable;
    };
    const lan = lw.bytes(lw.ip6(&n.lan.netif.ip6_addr[1]));
    var info = std.mem.zeroes(abi.MessageInfo);
    info.mPeerAddr.mFields.m8 = lan;
    info.mSockAddr.mFields.m8 = n.peer.omr().?;
    info.mPeerPort = udp_contract_port;
    try udp_send(&n.peer, &sockets[1], info);
    try n.run(second);
    try expect_callbacks(1, replies[0].calls);
    try udp_send(&n.br, &sockets[0], replies[0].info);
    try n.run(second);
    try expect_callbacks(1, replies[1].calls);
    try std.testing.expectEqual(lan, replies[1].info.mPeerAddr.mFields.m8);
    _ = try n.lan.solicit_neighbor(lan_source);
    for ([_]u8{ 64, 255 }, 2..) |hops, count| {
        n.lan.udp_hops = hops;
        n.lan.udp_ecn = 2;
        try n.lan.udp(lan_source, n.br.omr().?, udp_contract_send_port, udp_contract_port, "x");
        try n.run(second);
        try expect_callbacks(count, replies[0].calls);
        const received = replies[0].info;
        try std.testing.expectEqual(hops, received.mHopLimit);
        try std.testing.expectEqual(2, received.flags.ecn);
        try std.testing.expect(received.flags.is_host_interface and !received.flags.multicast_loop);
        try std.testing.expectEqual(lan_source, received.mPeerAddr.mFields.m8);
        try std.testing.expectEqual(n.br.omr().?, received.mSockAddr.mFields.m8);
    }
    const sent = n.lan.contract_sends;
    try udp_send(&n.br, &sockets[0], replies[0].info);
    try n.run(second);
    try std.testing.expectEqual(sent + 1, n.lan.contract_sends);
    try std.testing.expectEqual(n.br.omr().?, n.lan.contract_source);
    var other: Lan = .{};
    try other.init();
    defer c.netif_remove(&other.netif);
    try other.udp(lan_source, lan, udp_contract_send_port, udp_contract_port, "foreign");
    try n.process_at(now_ms);
    try expect_callbacks(3, replies[0].calls);
    const scope = n.br.node.enter();
    defer scope.leave();
    var loop = std.mem.zeroes(abi.MessageInfo);
    loop.mPeerAddr.mFields.m8 = site_group;
    loop.mPeerPort = udp_contract_port;
    loop.mHopLimit = 42;
    loop.flags = .{ .ecn = 3, .is_host_interface = true, .multicast_loop = true };
    try ok(ot.otPlatUdpJoinMulticastGroup(&sockets[0], ot.OT_NETIF_BACKBONE, &loop.mPeerAddr));
    try udp_send(&n.br, &sockets[0], loop);
    try n.run(second);
    try expect_callbacks(4, replies[0].calls);
    const echoed = replies[0].info;
    try std.testing.expectEqual(loop.mHopLimit, echoed.mHopLimit);
    try std.testing.expectEqual(loop.flags.ecn, echoed.flags.ecn);
    try std.testing.expect(echoed.flags.is_host_interface and !echoed.flags.multicast_loop);
    try std.testing.expectEqual(site_group, echoed.mSockAddr.mFields.m8);
    try std.testing.expectEqual(lan, echoed.mPeerAddr.mFields.m8);
}

fn block_port(port: u16) !*c.udp_pcb {
    const pcb = c.udp_new_ip_type(c.IPADDR_TYPE_V6) orelse return error.NoPcb;
    errdefer c.udp_remove(pcb);
    var any = std.mem.zeroes(c.ip_addr_t);
    any.type = c.IPADDR_TYPE_V6;
    try std.testing.expectEqual(c.ERR_OK, c.udp_bind(pcb, &any, port));
    return pcb;
}

fn expect_listener(n: *Network, port: u16) !void {
    try std.testing.expect(port != 0);
    for (&n.border.services.udp) |*entry| {
        if (entry.pcb != null and entry.pcb.*.local_port == port and entry.pcb.*.recv != null) return;
    }
    std.debug.print("missing listener port={d}\n", .{port});
    return error.MissingListener;
}

test "services built-in reservations" {
    var n: Network = undefined;
    try setup(&n);
    const pool_start = pool_used();
    defer trace(&n, "built-in reservations", pool_start);
    defer teardown(&n);
    const scope = n.br.node.enter();
    defer scope.leave();
    const br = n.br.node.instance;
    const used = &c.lwip_stats.memp[c.MEMP_UDP_PCB].*.used;
    const baseline = used.*;
    var held: [c.MEMP_NUM_UDP_PCB][*c]c.udp_pcb = @splat(null);
    for (0..@import("services.zig").reserved_udp_endpoints) |available| {
        const taken = held[0 .. held.len - baseline - available];
        for (taken) |*p| p.* = c.udp_new_ip_type(c.IPADDR_TYPE_V6);
        defer for (taken) |p| c.udp_remove(p);
        try std.testing.expectError(error.NoBuffers, n.border.start());
        try std.testing.expectEqual(.stopped, n.border.phase);
        try std.testing.expectEqual(held.len - available, used.*);
    }
    const conflict = try block_port(53);
    const result = n.border.start();
    c.udp_remove(conflict);
    try std.testing.expectError(error.PortInUse, result);
    try std.testing.expectEqual(baseline, used.*);
    try n.run(250_000);
    for (held[0..3], 49153..) |*p, port| p.* = try block_port(@intCast(port));
    defer for (held) |p| if (p != null) {
        c.udp_remove(p);
    };
    try n.border.start();
    try expect_listener(&n, 53);
    var apps: [4]ot.otUdpSocket = undefined;
    for (&apps, 0..) |*s, i| {
        try ok(ot.otUdpOpen(br, s, null, null));
        var local = std.mem.zeroes(ot.otSockAddr);
        local.mPort = @intCast(18000 + i);
        try ok(ot.otUdpBind(br, s, &local, ot.OT_NETIF_BACKBONE));
    }
    defer for (&apps) |*s| ok(ot.otUdpClose(br, s)) catch unreachable;
    var extra: ot.otUdpSocket = undefined;
    try ok(ot.otUdpOpen(br, &extra, null, null));
    defer ok(ot.otUdpClose(br, &extra)) catch unreachable;
    var local = std.mem.zeroes(ot.otSockAddr);
    local.mPort = 19000;
    try std.testing.expectEqual(@as(ot.otError, ot.OT_ERROR_NO_BUFS), ot.otUdpBind(br, &extra, &local, ot.OT_NETIF_BACKBONE));
    try n.border.process();
    for (held[3..]) |*p| p.* = c.udp_new_ip_type(c.IPADDR_TYPE_V6);
    try std.testing.expectEqual(held.len, used.*);
    try std.testing.expect(ot.otBorderAgentEphemeralKeyStart(br, "fixture123", 60000, 18000) != ot.OT_ERROR_NONE);
    try std.testing.expectEqual(0, ot.otBorderAgentEphemeralKeyGetUdpPort(br));
    try std.testing.expectEqual(held.len, used.*);
    for (0..100) |i| {
        if (i == 1) try n.run(35 * second);
        try ok(ot.otBorderAgentEphemeralKeyStart(br, "fixture123", 60000, 0));
        try expect_listener(&n, ot.otBorderAgentEphemeralKeyGetUdpPort(br));
        if (i > 0) try expect_listener(&n, ot.otBorderAgentGetUdpPort(br));
        if (i == 99) {
            try n.run(5 * second);
            try check_agents(&n);
        }
        ot.otBorderAgentEphemeralKeyStop(br);
        try std.testing.expectEqual(held.len, used.*);
    }
    try ok(ot.otThreadSetEnabled(br, false));
    try n.run(second);
    try ok(ot.otThreadSetEnabled(br, true));
    try n.run(35 * second);
    try expect_listener(&n, ot.otBorderAgentGetUdpPort(br));
    try join_peer(&n);
    try client_routes(&n);
    std.debug.print("reservation cycles=100 public_available={d} agent={d} dns_sd=53\n", .{ held.len - used.*, ot.otBorderAgentGetUdpPort(br) });
}

test "services failed binding transitions" {
    var n: Network = undefined;
    try setup(&n);
    const pool_start = pool_used();
    defer trace(&n, "failed binding transitions", pool_start);
    defer teardown(&n);
    try start_network(&n);
    const scope = n.br.node.enter();
    defer scope.leave();
    const br = n.br.node.instance;
    var s: ot.otUdpSocket = undefined;
    var calls: usize = 0;
    const local: ot.otSockAddr = .{ .mAddress = std.mem.zeroes(ot.otIp6Address), .mPort = 16001 };
    const peer: ot.otSockAddr = .{ .mAddress = .{ .mFields = .{ .m8 = lan_link } }, .mPort = 16002 };
    const pcbs = &c.lwip_stats.memp[c.MEMP_UDP_PCB].*.used;
    const baseline = pcbs.*;
    const groups = &c.lwip_stats.memp[c.MEMP_MLD6_GROUP].*.used;
    const initial = groups.*;
    for (0..5) |i| {
        try ok(ot.otUdpOpen(br, &s, count_udp, &calls));
        defer ok(ot.otUdpClose(br, &s)) catch unreachable;
        try ok(ot.otUdpBind(br, &s, &local, if (i == 1) ot.OT_NETIF_UNSPECIFIED else ot.OT_NETIF_BACKBONE));
        try ok(ot.otUdpConnect(br, &s, &peer));
        try n.lan.udp(lan_link, n.border.link_local().?, 16002, 16001, "old");
        try std.testing.expect(n.border.services.count != 0);
        switch (i) {
            0 => try std.testing.expect(ot.otUdpBind(br, &s, &peer, ot.OT_NETIF_THREAD_HOST) != ot.OT_ERROR_NONE),
            1 => {
                var occupied = local;
                occupied.mPort = 53;
                try std.testing.expect(ot.otUdpBind(br, &s, &occupied, ot.OT_NETIF_UNSPECIFIED) != ot.OT_ERROR_NONE);
            },
            2 => {
                var bad = peer;
                bad.mAddress.mFields.m8 = neighbour(true, 9);
                try std.testing.expect(ot.otUdpConnect(br, &s, &bad) != ot.OT_ERROR_NONE);
            },
            3 => {
                try ok(ot.otPlatUdpJoinMulticastGroup(&s, ot.OT_NETIF_BACKBONE, &.{ .mFields = .{ .m8 = site_group } }));
                try ok(ot.otUdpBind(br, &s, &local, ot.OT_NETIF_THREAD_INTERNAL));
            },
            else => {
                try ok(ot.otUdpClose(br, &s));
                try ok(ot.otUdpOpen(br, &s, count_udp, &calls));
                try ok(ot.otUdpBind(br, &s, &local, ot.OT_NETIF_BACKBONE));
                try n.border.process();
                try expect_callbacks(i, calls);
                try ok(ot.otUdpClose(br, &s));
                try ok(ot.otUdpOpen(br, &s, count_udp, &calls));
            },
        }
        try n.border.process();
        try expect_callbacks(i, calls);
        try std.testing.expectEqual(baseline, pcbs.*);
        try std.testing.expectEqual(initial, groups.*);
        try n.lan.udp(lan_link, n.border.link_local().?, 16002, 16001, "stale");
        try n.border.process();
        try expect_callbacks(i, calls);
        if (i == 1) {
            n.border.stop();
            try n.run(7 * second);
            try start_network(&n);
            try std.testing.expect(s.mHandle == null);
        }
        try ok(ot.otUdpConnect(br, &s, &peer));
        try ok(ot.otUdpBind(br, &s, &local, ot.OT_NETIF_BACKBONE));
        try n.lan.udp(lan_link, n.border.link_local().?, 16002, 16001, "valid");
        try n.border.process();
        try expect_callbacks(i + 1, calls);
    }
}

test "services native send ownership" {
    var n: Network = undefined;
    try setup(&n);
    const pool_start = pool_used();
    defer trace(&n, "native send ownership", pool_start);
    defer teardown(&n);
    try start_network(&n);
    const scope = n.br.node.enter();
    defer scope.leave();
    const br = n.br.node.instance;
    var s: ot.otUdpSocket = undefined;
    try ok(ot.otUdpOpen(br, &s, null, null));
    defer ok(ot.otUdpClose(br, &s)) catch unreachable;
    try ok(ot.otUdpBind(br, &s, &std.mem.zeroes(ot.otSockAddr), ot.OT_NETIF_THREAD_HOST));
    const free = n.br.free_buffers();
    for (0..4) |i| {
        const msg = ot.otUdpNewMessage(br, null) orelse return error.NoMessage;
        defer ot.otMessageFree(msg);
        const data: [1233]u8 = @splat(123);
        const len: u16 = if (i == 0) 1233 else 20;
        try ok(ot.otMessageAppend(msg, &data, len));
        var info = std.mem.zeroes(abi.MessageInfo);
        info.mPeerAddr.mFields.m8 = n.br.mesh_local();
        info.mPeerPort = if (i == 1) 5353 else 18005;
        if (i == 2) info.mSockAddr.mFields.m8 = lan_source;
        var held: [256]?*ot.otMessage = @splat(null);
        defer for (held) |item| if (item) |m| ot.otMessageFree(m);
        if (i == 3) for (&held) |*item| {
            item.* = ot.otUdpNewMessage(br, null);
            if (item.* == null) break;
        };
        try std.testing.expect(abi.otUdpSend(br, &s, msg, &info) != ot.OT_ERROR_NONE);
        try std.testing.expectEqual(len, ot.otMessageGetLength(msg));
        var bytes: [1233]u8 = undefined;
        try std.testing.expectEqual(len, ot.otMessageRead(msg, 0, &bytes, len));
        try std.testing.expectEqualSlices(u8, data[0..len], bytes[0..len]);
    }
    var info = std.mem.zeroes(abi.MessageInfo);
    info.mPeerAddr.mFields.m8 = n.br.mesh_local();
    info.mPeerPort = 18005;
    try udp_send(&n.br, &s, info);
    try n.run(100_000);
    try std.testing.expectEqual(free, n.br.free_buffers());
}

test "services malformed datagrams" {
    var n: Network = undefined;
    try setup(&n);
    const pool_start = pool_used();
    defer trace(&n, "malformed datagrams", pool_start);
    defer teardown(&n);
    try start_network(&n);
    n.lan.netif.flags |= c.NETIF_FLAG_ETHARP;
    var frame: [1514]u8 = undefined;
    const pool = &c.lwip_stats.memp[c.MEMP_PBUF_POOL].*.used;
    const initial = pool.*;
    for ([_]bool{ false, true }) |v6| {
        var station: Station = .{};
        const dest = if (v6) n.border.link_local().? else neighbour(true, 1);
        const data: [1232]u8 = @splat(0);
        for (0..5) |i| {
            const wire = ethernet_udp(v6, dest, 5353, data[0..if (i == 0) @as(usize, 12) else data.len], &frame);
            const udp = wire[if (v6) @as(usize, 54) else 34..];
            if (i == 1 or i == 2) udp[5] +%= if (i == 1) @as(u8, 1) else 255;
            if (i == 3) udp[6..8].* = .{ 0, 0 };
            if (i == 4) udp[6] ^= 0x20;
            if (v6 and (i == 1 or i == 2)) {
                udp[6..8].* = .{ 0, 0 };
                std.mem.writeInt(u16, udp[6..8], infra.transport_checksum(lan_link, dest, udp, 17), .big);
            }
            try station.submit(wire);
            try station.drain(&n.lan.netif);
            try std.testing.expectEqual(initial, pool.*);
            try std.testing.expectEqual(i == 0 or (!v6 and i == 3), n.border.services.count != 0);
            try n.process_at(now_ms);
        }
    }
    const scope = n.br.node.enter();
    defer scope.leave();
    const br = n.br.node.instance;
    var s: ot.otUdpSocket = undefined;
    var count: usize = 0;
    try ok(ot.otUdpOpen(br, &s, count_udp, &count));
    defer ok(ot.otUdpClose(br, &s)) catch unreachable;
    try ok(ot.otUdpBind(br, &s, &std.mem.zeroes(ot.otSockAddr), ot.OT_NETIF_BACKBONE));
    try n.lan.udp(lan_link, n.border.link_local().?, 18100, s.mSockName.mPort, "");
    try n.border.process();
    try std.testing.expectEqual(1, count);
}

fn resolver(address: Address) ot.otDnsQueryConfig {
    return .{ .mServerSockAddr = .{ .mAddress = .{ .mFields = .{ .m8 = address } }, .mPort = 53 }, .mResponseTimeout = 6000, .mMaxTxAttempts = 1, .mRecursionFlag = ot.OT_DNS_FLAG_RECURSION_DESIRED, .mServiceMode = ot.OT_DNS_SERVICE_MODE_SRV, .mNat64Mode = 0, .mTransportProto = 0 };
}

test "services scoped peers" {
    var n: Network = undefined;
    try setup(&n);
    const pool_start = pool_used();
    defer trace(&n, "scoped peers", pool_start);
    defer teardown(&n);
    try start_network(&n);
    const scope = n.br.node.enter();
    defer scope.leave();
    const br = n.br.node.instance;
    var s: ot.otUdpSocket = undefined;
    var count: usize = 0;
    try ok(ot.otUdpOpen(br, &s, count_udp, &count));
    defer ok(ot.otUdpClose(br, &s)) catch unreachable;
    try ok(ot.otUdpBind(br, &s, &std.mem.zeroes(ot.otSockAddr), ot.OT_NETIF_UNSPECIFIED));
    try ok(ot.otUdpConnect(br, &s, &resolver(lan_link).mServerSockAddr));
    const dest = try n.lan.solicit_neighbor(lan_link);
    try n.lan.udp(lan_link, dest, 53, s.mSockName.mPort, "ok");
    try n.border.process();
    try std.testing.expectEqual(1, count);
    var other: Lan = .{};
    try other.init();
    try other.udp(lan_link, dest, 53, s.mSockName.mPort, "wrong zone");
    c.netif_remove(&other.netif);
    c.netif_set_default(&n.lan.netif);
    try n.border.process();
    try expect_callbacks(1, count);
    var unzoned = lw.ip6_as_ip(lw.address(lan_link, &n.lan.netif));
    unzoned.u_addr.ip6.zone = 0;
    dns_setserver(0, &unzoned);
    defer dns_setserver(0, &std.mem.zeroes(c.ip_addr_t));
    try n.lan.udp(lan_link, dest, 45999, 53, query_wire);
    try n.run(100_000);
    try reply_upstream(&n.lan);
    try n.run(100_000);
    try std.testing.expectEqual(0, open_queries(&n));
}

test "services DNS client routes" {
    var n: Network = undefined;
    try setup(&n);
    const pool_start = pool_used();
    defer trace(&n, "DNS client routes", pool_start);
    defer teardown(&n);
    try attach_peer(&n);
    try client_routes(&n);
}

const MeshResolver = struct {
    query: [128]u8 = undefined,
    length: usize = 0,
    info: abi.MessageInfo = undefined,

    fn receive(ctx: ?*anyopaque, msg: ?*ot.otMessage, info: ?*const ot.otMessageInfo) callconv(.c) void {
        const self: *MeshResolver = @ptrCast(@alignCast(ctx.?));
        self.info = @as(*align(1) const abi.MessageInfo, @ptrCast(info.?)).*;
        self.length = @intCast(ot.otMessageRead(msg, ot.otMessageGetOffset(msg), &self.query, self.query.len));
    }
};

fn client_routes(n: *Network) !void {
    var dns: DnsAnswer = .{};
    var server: MeshResolver = .{};
    var socket: ot.otUdpSocket = undefined;
    const scope = n.peer.node.enter();
    defer scope.leave();
    const peer = n.peer.node.instance;
    try ok(ot.otUdpOpen(peer, &socket, MeshResolver.receive, &server));
    defer ok(ot.otUdpClose(peer, &socket)) catch unreachable;
    var config = resolver(n.peer.omr().?);
    config.mServerSockAddr.mPort = 16553;
    try ok(ot.otUdpBind(peer, &socket, &config.mServerSockAddr, ot.OT_NETIF_THREAD_INTERNAL));
    n.lan.upstream_len = 0;
    try dns.start(&n.br, &config);
    try n.run(second);
    try std.testing.expectEqual(0, n.lan.upstream_len);
    var wire: [128]u8 = undefined;
    const answer = try dns_reply(&wire, server.query[0..server.length]);
    const message = ot.otUdpNewMessage(peer, null) orelse return error.NoMessage;
    try ok(ot.otMessageAppend(message, answer.ptr, @intCast(answer.len)));
    try ok(abi.otUdpSend(peer, &socket, message, &server.info));
    try n.run(second);
    try std.testing.expectEqual(@as(?ot.otError, ot.OT_ERROR_NONE), dns.status);
    try std.testing.expectEqual(lan_source, dns.address);

    const routed: Address = .{ 0x20, 1, 0xdb, 0x8, 1 } ++ @as([10]u8, @splat(0)) ++ .{1};
    try n.lan.route(routed, 1800, 255, false);
    try n.run(second);
    for ([_]Address{ lan_link, lan_source, routed }) |addr| {
        if (!std.mem.eql(u8, &addr, &routed)) _ = try n.lan.solicit_neighbor(addr);
        n.lan.upstream_len = 0;
        try dns.start(&n.br, &resolver(addr));
        try n.run(100_000);
        try std.testing.expect(n.lan.upstream_len > 0);
        try std.testing.expectEqual(addr, n.lan.upstream_server);
        try reply_upstream(&n.lan);
        try n.run(100_000);
        try std.testing.expectEqual(@as(?ot.otError, ot.OT_ERROR_NONE), dns.status);
    }
}

const agent_question = service_question[0..12] ++ "\x08_meshcop\x04_udp\x05local\x00\x00\x0c\x00\x01";

const key_question = service_question[0..12] ++ "\x0a_meshcop-e\x04_udp\x05local\x00\x00\x0c\x00\x01";

fn check_agents(n: *Network) !void {
    const br = n.br.node.instance;
    n.lan.agent_ports = .{ ot.otBorderAgentGetUdpPort(br), ot.otBorderAgentEphemeralKeyGetUdpPort(br) };
    for (n.lan.agent_ports) |port| try expect_listener(n, port);
    n.lan.agent_families = .{ 0, 0 };
    for ([_][]const u8{ agent_question, key_question }) |question| {
        try n.lan.udp(lan_link, mdns_group, 5353, 5353, question);
        try n.run(second);
        try n.lan.mdns_input_v4(5353, question);
        try n.run(second);
    }
    try std.testing.expectEqual([2]u8{ 3, 3 }, n.lan.agent_families);
}

test "a plain DNS client gets each of its mDNS questions answered" {
    var n: Network = undefined;
    try setup(&n);
    defer teardown(&n);
    try start_network(&n);
    n.lan.ipv4();
    try n.run(5 * second);
    // Source port 5454: RFC 6762 section 6.7, one unicast answer each, without the multicast rate limit.
    for (1..11) |count| {
        try n.lan.mdns_input_v4(5454, agent_question);
        try n.run(100_000);
        if (count == 1) try n.lan.arp_reply();
        try std.testing.expectEqual(count, n.lan.legacy_answers);
    }
}

test "services mDNS recovery" {
    var n: Network = undefined;
    try setup(&n);
    const pool_start = pool_used();
    defer trace(&n, "mDNS recovery", pool_start);
    defer teardown(&n);
    try start_network(&n);
    try join_peer(&n);
    const scope = n.br.node.enter();
    defer scope.leave();
    const br = n.br.node.instance;
    try ok(ot.otBorderAgentEphemeralKeyStart(br, "fixture123", 120000, 0));
    for (0..4) |i| {
        try ok(ot.otMdnsSetEnabled(br, false, 0));
        try std.testing.expectEqual(@as(ot.otError, ot.OT_ERROR_INVALID_ARGS), ot.otMdnsSetEnabled(br, true, n.border.index + 1));
        const v6 = i % 2 == 0;
        const pool: c_uint = if (v6) c.MEMP_MLD6_GROUP else c.MEMP_IGMP_GROUP;
        var held: [c.MEMP_NUM_MLD6_GROUP]?*anyopaque = @splat(null);
        var pcb: [*c]c.udp_pcb = null;
        if (i < 2) {
            var any = std.mem.zeroes(c.ip_addr_t);
            any.type = if (v6) c.IPADDR_TYPE_V6 else c.IPADDR_TYPE_V4;
            pcb = c.udp_new_ip_type(any.type);
            try std.testing.expectEqual(c.ERR_OK, c.udp_bind(pcb, &any, 5353));
        } else for (&held) |*item| {
            item.* = c.memp_malloc(pool);
        }
        try ok(ot.otMdnsSetEnabled(br, true, n.border.index));
        const missing = n.border.services.mdns[i % 2].pcb == null;
        if (pcb != null) c.udp_remove(pcb);
        for (held) |item| if (item) |ptr| c.memp_free(pool, ptr);
        try std.testing.expect(missing);
        try n.run(6 * second);
        try std.testing.expect(n.border.services.mdns[i % 2].pcb != null);
        try check_agents(&n);
        try discover_lan(&n, &resolver(n.br.mesh_local()));
    }
}

extern fn otHeapCAlloc(count: usize, size: usize) ?*anyopaque;
var heap_low: c_uint = 0xffffffff; // 0 after a refused allocation
var heap_largest: c_uint = 0;
comptime {
    if (@import("test_options").sample_heap) @export(&microzig_heap_sample, .{ .name = "microzig_heap_sample" });
}

fn microzig_heap_sample(free: c_uint, size: c_uint) callconv(.c) void {
    heap_low = @min(heap_low, free);
    heap_largest = @max(heap_largest, size);
}

extern fn otHeapFree(ptr: ?*anyopaque) void;

test "services mDNS address pressure" {
    var n: Network = undefined;
    try setup(&n);
    const pool_start = pool_used();
    defer trace(&n, "mDNS address pressure", pool_start);
    defer teardown(&n);
    try start_network(&n);
    try n.run(35 * second);
    const scope = n.br.node.enter();
    defer scope.leave();
    n.lan.advertised = @splat(false);
    var held: [4096]?*anyopaque = @splat(null);
    for (&held) |*entry| {
        entry.* = otHeapCAlloc(1, 16);
        if (entry.* == null) break;
    }
    try std.testing.expect(held[held.len - 1] == null);
    const netif = &n.lan.netif;
    for (1..c.LWIP_IPV6_NUM_ADDRESSES) |i| {
        var addr = lan_source;
        addr[15] = @intCast(40 + i);
        c.netif_ip6_addr_set(netif, @intCast(i), &lw.address(addr, netif));
        c.netif_ip6_addr_set_state(netif, @intCast(i), c.IP6_ADDR_PREFERRED);
    }
    try n.border.process();
    const retry = n.border.services.retry_addresses;
    for (held) |entry| if (entry) |ptr| otHeapFree(ptr);
    try std.testing.expect(retry);
    try n.run(5 * second);
    try std.testing.expect(!n.border.services.retry_addresses);
    try std.testing.expectEqual(c.LWIP_IPV6_NUM_ADDRESSES, n.border.services.address_count);
    n.lan.mdns_meshcop = false;
    try n.lan.udp(lan_link, mdns_group, 5353, 5353, agent_question);
    try n.run(second);
    try std.testing.expect(n.lan.mdns_meshcop);
    for (1..c.LWIP_IPV6_NUM_ADDRESSES) |i| try std.testing.expect(n.lan.advertised[40 + i]);
}

test "services stop and restart" {
    var n: Network = undefined;
    try setup(&n);
    const pool_start = pool_used();
    defer trace(&n, "stop and restart", pool_start);
    defer teardown(&n);
    try start_network(&n);
    try n.run(35 * second);
    const scope = n.br.node.enter();
    defer scope.leave();
    const br = n.br.node.instance;
    var s: ot.otUdpSocket = undefined;
    var calls: usize = 0;
    try ok(ot.otUdpOpen(br, &s, count_udp, &calls));
    defer ok(ot.otUdpClose(br, &s)) catch unreachable;
    try ok(ot.otUdpBind(br, &s, &std.mem.zeroes(ot.otSockAddr), ot.OT_NETIF_BACKBONE));
    var peer = resolver(lan_link).mServerSockAddr;
    peer.mPort = udp_contract_send_port;
    try ok(ot.otUdpConnect(br, &s, &peer));
    ot.otSrpServerSetEnabled(br, true);
    try ok(ot.otMdnsSetEnabled(br, true, n.border.index));
    try ok(ot.otBorderAgentEphemeralKeyStart(br, "fixture123", 60000, 0));
    try n.run(5 * second);
    try expect_listener(&n, ot.otBorderAgentGetUdpPort(br));
    try expect_listener(&n, ot.otBorderAgentEphemeralKeyGetUdpPort(br));
    _ = try n.lan.solicit_neighbor(lan_link);
    const goodbyes = n.lan.agent_goodbyes;
    n.border.stop();
    try n.process_at(now_ms);
    try std.testing.expectEqual(.stopping, n.border.phase);
    const sent = n.lan.contract_sends;
    {
        const msg = ot.otUdpNewMessage(br, null) orelse return error.NoMessage;
        try ok(ot.otMessageAppend(msg, "x", 1));
        var info = std.mem.zeroes(abi.MessageInfo);
        info.mPeerAddr = peer.mAddress;
        info.mPeerPort = peer.mPort;
        try std.testing.expect(abi.otUdpSend(br, &s, msg, &info) != ot.OT_ERROR_NONE);
        defer ot.otMessageFree(msg);
        try std.testing.expectEqual(1, ot.otMessageGetLength(msg));
        try std.testing.expectEqual(sent, n.lan.contract_sends);
    }
    const before_query = n.border.services.counts.sent;
    const query = ot.otUdpNewMessage(br, null) orelse return error.NoMessage;
    try ok(ot.otMessageAppend(query, service_question, service_question.len));
    ot.otPlatMdnsSendMulticast(br, query, n.border.index);
    try std.testing.expectEqual(before_query, n.border.services.counts.sent);
    try std.testing.expect(infra.transmit(&n.border, infra.all_routers, &.{ 133, 0, 0, 0, 0, 0, 0, 0 }) != ot.OT_ERROR_NONE);
    try n.run(7 * second);
    try std.testing.expectEqual(.stopped, n.border.phase);
    try std.testing.expectEqual(0, c.lwip_stats.memp[c.MEMP_UDP_PCB].*.used);
    try std.testing.expect(n.lan.agent_goodbyes > goodbyes);
    const conflict = try block_port(s.mSockName.mPort);
    try start_network(&n);
    try std.testing.expect(n.border.services.counts.port_in_use != 0);
    c.udp_remove(conflict);
    try n.run(250_000);
    try n.lan.udp(lan_link, n.border.link_local().?, peer.mPort, s.mSockName.mPort, "ok");
    try n.run(100_000);
    try expect_callbacks(1, calls);
    try std.testing.expectEqual(0, ot.otBorderAgentEphemeralKeyGetUdpPort(br));
    n.lan.refuse_output = true;
    const failures = n.border.services.counts.send_failed;
    n.border.stop();
    try n.run(7 * second);
    try std.testing.expectEqual(.stopped, n.border.phase);
    try std.testing.expect(n.border.services.counts.send_failed > failures);
}

fn issue_query(n: *Network) !void {
    _ = try n.lan.solicit_neighbor(lan_link);
    try n.lan.udp(lan_link, n.border.link_local().?, 45999, 53, query_wire);
    try n.process_at(now_ms);
}

test "services DNS absolute turns" {
    var n: Network = undefined;
    try setup(&n);
    const pool_start = pool_used();
    defer trace(&n, "DNS absolute turns", pool_start);
    defer teardown(&n);
    try start_network(&n);
    const other = neighbour(false, 10);
    _ = try n.lan.solicit_neighbor(other);
    dns_setserver(0, &lw.ip6_as_ip(lw.address(other, &n.lan.netif)));
    dns_setserver(1, &lw.ip6_as_ip(lw.address(lan_link, &n.lan.netif)));
    defer dns_setserver(0, &std.mem.zeroes(c.ip_addr_t));
    defer dns_setserver(1, &std.mem.zeroes(c.ip_addr_t));
    try issue_query(&n);
    const start = now_ms;
    try std.testing.expectEqual(other, n.lan.upstream_server);
    now_ms = start + 2300;
    try reply_upstream(&n.lan);
    refuse_allocation = true;
    defer refuse_allocation = false;
    const before = n.border.services.counts.no_buffer;
    try n.process_at(start + 2368);
    refuse_allocation = false;
    try std.testing.expectEqual(before + 1, n.border.services.counts.no_buffer);
    try std.testing.expectEqual(1, open_queries(&n));
    n.lan.reject_dns = true;
    try std.testing.expect(n.border.services.queries[0].turn_until <= start + 3000);
    try n.process_at(start + 3100);
    n.lan.reject_dns = false;
    try n.process_at(start + 3300);
    try std.testing.expectEqual(lan_link, n.lan.upstream_server);
    try reply_upstream(&n.lan);
    try n.process_at(now_ms);
    try std.testing.expectEqual(0, open_queries(&n));
    try expect_callbacks(1, n.lan.dns_answers);
    dns_setserver(0, &std.mem.zeroes(c.ip_addr_t));
    try issue_query(&n);
    const full = n.border.services.counts.full;
    for (0..10) |_| try n.lan.udp(lan_link, mdns_group, 5353, 5353, service_question);
    // An unrelated reply takes the room kept for a second endpoint.
    try n.lan.udp(lan_link, n.lan.upstream_client, 53, n.lan.upstream_port, &@as([12]u8, @splat(0)));
    try reply_upstream(&n.lan);
    try std.testing.expectEqual(full + 1, n.border.services.counts.full);
    n.lan.upstream_len = 0;
    try n.run(1900_000);
    try std.testing.expectEqual(0, n.lan.upstream_len);
    try n.run(200_000);
    try std.testing.expect(n.lan.upstream_len > 12);
    try reply_upstream(&n.lan);
    try n.run(100_000);
    try reply_upstream(&n.lan);
    try n.run(100_000);
    try std.testing.expectEqual(0, open_queries(&n));
    try expect_callbacks(2, n.lan.dns_answers);
}

test "services DNS retirement" {
    var n: Network = undefined;
    try setup(&n);
    const pool_start = pool_used();
    defer trace(&n, "DNS retirement", pool_start);
    defer teardown(&n);
    try start_network(&n);
    const scope = n.br.node.enter();
    defer scope.leave();
    const br = n.br.node.instance;
    dns_setserver(0, &lw.ip6_as_ip(lw.address(lan_link, &n.lan.netif)));
    defer dns_setserver(0, &std.mem.zeroes(c.ip_addr_t));
    _ = try n.lan.solicit_neighbor(lan_link);
    const name = "\x03box\x05_test\x04_udp\x07example\x03net\x00";
    const header = "\x12\x34\x01\x00\x00\x02\x00\x00\x00\x00\x00\x00";
    const pair = header ++ name ++ "\x00\x21\x00\x01" ++ name ++ "\x00\x10\x00\x01";
    try n.lan.udp(lan_link, n.border.link_local().?, 45999, 53, pair);
    try n.process_at(now_ms);
    try std.testing.expectEqual(1, open_queries(&n));
    var response = n.lan.upstream;
    response[2] |= 0x80;
    response[pair.len - 3] = 1; // Replace only the second type (TXT) with A.
    try n.lan.udp(lan_link, n.lan.upstream_client, 53, n.lan.upstream_port, response[0..pair.len]);
    try n.process_at(now_ms);
    try std.testing.expectEqual(1, open_queries(&n));
    const invalid = n.border.services.counts.invalid;
    response[pair.len - 3] = pair[pair.len - 3];
    try n.lan.udp(lan_link, n.lan.upstream_client, 53, n.lan.upstream_port, response[0..pair.len]);
    try n.process_at(now_ms);
    try expect_callbacks(1, n.lan.dns_answers);
    try std.testing.expectEqual(0, open_queries(&n));
    try std.testing.expectEqual(invalid, n.border.services.counts.invalid);
    for (0..4) |i| {
        try issue_query(&n);
        try std.testing.expectEqual(1, open_queries(&n));
        var wrong = n.lan.upstream;
        wrong[2] |= 0x80;
        for (0..3) |bad| {
            if (bad == 1) wrong[0] ^= 1;
            if (bad == 2) {
                wrong[0] ^= 1;
                wrong[13] ^= 1;
            }
            try n.lan.udp(if (bad == 0) neighbour(false, 20) else lan_link, n.lan.upstream_client, 53, n.lan.upstream_port, wrong[0..n.lan.upstream_len]);
            try n.border.process();
            try std.testing.expectEqual(1, open_queries(&n));
        }
        if (i % 2 != 0) try reply_upstream(&n.lan);
        if (i < 2) {
            ot.otPlatDnsCancelUpstreamQuery(br, n.border.services.queries[0].transaction);
        } else {
            n.border.stop();
            try n.run(7 * second);
            try start_network(&n);
        }
        try reply_upstream(&n.lan);
        try n.border.process();
        try std.testing.expectEqual(0, open_queries(&n));
        for (n.border.services.queries) |query| try std.testing.expect(query.message == null);
    }
}

const dhcp = @import("dhcp");
extern fn dns_getserver(index: u8) *const c.ip_addr_t;
fn same_server(a: *const c.ip_addr_t, b: *const c.ip_addr_t) bool {
    return a.type == b.type and a.u_addr.ip4.addr == b.u_addr.ip4.addr;
}
var dns_slots: [c.DNS_MAX_SERVERS]dhcp.Server(c.ip_addr_t, same_server) = @splat(.{});
export fn microzig_router_dhcp_reset(_: *c.netif) void {
    for (&dns_slots, 0..) |*slot, i| {
        if (slot.reset(dns_getserver(@intCast(i)).*)) |address| dns_setserver(@intCast(i), &address);
    }
}
export fn microzig_router_dhcp_dns(index: u8, address: *const c.ip_addr_t) void {
    dns_slots[index].bound(dns_getserver(index).*, address.*);
    dns_setserver(index, address);
}

fn lease_packet(lan: *Lan, kind: u8, servers: usize) !void {
    var msg: [300]u8 = @splat(0);
    msg[0..3].* = .{ 2, 1, 6 };
    std.mem.writeInt(u32, msg[4..8], c.netif_dhcp_data(&lan.netif).*.xid, .big);
    msg[16..20].* = .{ 192, 0, 2, 1 };
    msg[28..34].* = lan.netif.hwaddr[0..6].*;
    msg[236..255].* = .{ 99, 130, 83, 99, 53, 1, kind, 54, 4, 192, 0, 2, 9, 51, 4, 0, 0, 2, 88 };
    var end: usize = 255;
    if (servers != 0) {
        msg[255..265].* = .{ 6, @intCast(4 * servers), 192, 0, 2, 10, 192, 0, 2, 11 };
        end += 2 + 4 * servers;
    }
    msg[end] = 255;
    var frame: [512]u8 = undefined;
    const wire = ethernet_udp(false, @splat(255), 68, &msg, &frame);
    wire[34..36].* = .{ 0, 67 };
    var station: Station = .{};
    try station.submit(wire);
    try station.drain(&lan.netif);
}

test "services live DHCP" {
    var n: Network = undefined;
    try setup(&n);
    const pool_start = pool_used();
    defer trace(&n, "live DHCP", pool_start);
    defer teardown(&n);
    try start_network(&n);
    const netif = &n.lan.netif;
    netif.flags |= c.NETIF_FLAG_ETHARP | c.NETIF_FLAG_BROADCAST;
    const manual: c.ip_addr_t = .{ .type = c.IPADDR_TYPE_V4, .u_addr = .{ .ip4 = .{ .addr = @bitCast([4]u8{ 192, 0, 2, 44 }) } } };
    dns_setserver(1, &manual);
    defer for (0..2) |i| dns_setserver(@intCast(i), &std.mem.zeroes(c.ip_addr_t));
    try std.testing.expectEqual(c.ERR_OK, c.dhcp_start(netif));
    defer {
        c.dhcp_stop(netif);
        c.dhcp_cleanup(netif);
    }
    try lease_packet(&n.lan, 2, 0);
    try lease_packet(&n.lan, 5, 2);
    try std.testing.expectEqual(@as(u32, @bitCast([4]u8{ 192, 0, 2, 11 })), dns_getserver(1).u_addr.ip4.addr);
    try n.run(12 * second);
    try std.testing.expect(c.dhcp_supplied_address(netif) != 0);
    try std.testing.expectEqual(c.ERR_OK, c.dhcp_renew(netif));
    try lease_packet(&n.lan, 5, 1);
    try std.testing.expectEqual(manual.u_addr.ip4.addr, dns_getserver(1).u_addr.ip4.addr);
    try std.testing.expectEqual(c.ERR_OK, c.dhcp_renew(netif));
    try lease_packet(&n.lan, 5, 0);
    try std.testing.expectEqual(0, dns_getserver(0).u_addr.ip4.addr);
    try std.testing.expectEqual(c.ERR_OK, c.dhcp_renew(netif));
    try lease_packet(&n.lan, 5, 2);
    dns_setserver(0, &manual);
    // The first coarse tick can fall anywhere in the shared lwIP minute.
    for (0..10) |_| c.dhcp_coarse_tmr();
    try std.testing.expectEqual(manual.u_addr.ip4.addr, dns_getserver(0).u_addr.ip4.addr);
    try std.testing.expectEqual(manual.u_addr.ip4.addr, dns_getserver(1).u_addr.ip4.addr);
    c.netif_set_down(netif);
    c.netif_set_up(netif);
    try std.testing.expectEqual(.restart, dhcp.action(c.netif_dhcp_data(netif).*.state, true, true, n.lan.admin_resets != 0));
    c.dhcp_stop(netif);
    var held: [c.MEMP_NUM_UDP_PCB][*c]c.udp_pcb = undefined;
    for (&held) |*p| p.* = c.udp_new_ip_type(c.IPADDR_TYPE_V6);
    const result = c.dhcp_start(netif);
    for (held) |p| if (p != null) {
        c.udp_remove(p);
    };
    try std.testing.expectEqual(c.ERR_MEM, result);
    try n.run(250_000);
    try std.testing.expectEqual(.start, dhcp.action(c.netif_dhcp_data(netif).*.state, true, true, false));
    try std.testing.expectEqual(c.ERR_OK, c.dhcp_start(netif));
}

test "SRP rejects an oversized removal and continues answering" {
    var n: Network = undefined;
    try setup(&n);
    defer teardown(&n);
    try attach_peer(&n);
    try signed_update(&n, .generate(std.testing.io), .large, 1);
    const br = n.br.node.instance;
    try n.run(5 * second);
    const server_scope = n.br.node.enter();
    defer server_scope.leave();
    const counts = ot.otSrpServerGetResponseCounters(br)[0];
    try std.testing.expect(n.border.services.counts.no_buffer > 0);
    try std.testing.expectEqual(1, counts.mServerFailure);
    n.lan.mdns_meshcop = false;
    try n.lan.udp(lan_link, mdns_group, 5353, 5353, agent_question);
    try n.run(second);
    try std.testing.expect(n.lan.mdns_meshcop);
}

test "mDNS responds while traffic to an attached peer fills the forwarding queue" {
    var n: Network = undefined;
    try setup(&n);
    defer teardown(&n);
    try attach_peer(&n);
    const destination = n.peer.omr().?;
    const bytes: [1232]u8 = @splat(0);
    for ([_]usize{ 40, 100, 150, 1232 }) |length| {
        n.lan.mdns_meshcop = false;
        for (0..200) |tick| {
            for (0..2) |_| try n.lan.udp(lan_source, destination, 45123, 45124, bytes[0..length]);
            if (tick % 20 == 0) try n.lan.udp(lan_link, mdns_group, 5353, 5353, agent_question);
            try n.run(10_000);
            try std.testing.expect(n.br.free_buffers() >= 60);
        }
        try n.run(second);
        try std.testing.expect(n.lan.mdns_meshcop);
    }
    try std.testing.expect(n.border.drops.mesh != 0);
}

test "mDNS registrations refuse at capacity and resume after removal and pool recovery" {
    var n: Network = undefined;
    try setup(&n);
    defer teardown(&n);
    try attach_peer(&n);
    const scope = n.br.node.enter();
    defer scope.leave();
    const br = n.br.node.instance;
    var service = std.mem.zeroes(ot.otMdnsService);
    service.mServiceType = "_fixture._udp";
    service.mPort = 1234;
    service.mInfraIfIndex = n.border.index;
    var names: [256][32]u8 = undefined;
    var count: usize = 0;
    for (&names, 0..) |*name, i| {
        service.mServiceInstance = (try std.fmt.bufPrintSentinel(name, "MeshFixture{d}", .{i}, 0)).ptr;
        const result = ot.otMdnsRegisterService(br, &service, 0, null);
        if (result == ot.OT_ERROR_NO_BUFS) break;
        try ok(result);
        count += 1;
    }
    try std.testing.expect(count > 0 and count < names.len);
    n.lan.mdns_service = false;
    {
        var held: [101]?*ot.otMessage = @splat(null);
        defer for (held) |item| if (item) |msg| ot.otMessageFree(msg);
        for (&held) |*item| {
            item.* = ot.otUdpNewMessage(br, null);
            if (item.* == null) break;
        }
        try n.run(second);
        try std.testing.expect(!n.lan.mdns_service);
    }
    {
        // Other users of the heap can allocate between the probes and
        // the first announcement. No service type may still be owed.
        var held: [4096]?*anyopaque = @splat(null);
        defer for (held) |item| if (item) |ptr| otHeapFree(ptr);
        for (&held) |*item| {
            item.* = otHeapCAlloc(1, 16);
            if (item.* == null) break;
        }
        try std.testing.expect(held[held.len - 1] == null);
        try n.run(5 * second);
        try std.testing.expect(n.lan.mdns_service);
    }
    for (names[0..count]) |*name| {
        service.mServiceInstance = name;
        try ok(ot.otMdnsUnregisterService(br, &service));
    }
    try n.run(15 * second);
    service.mServiceInstance = "MeshFixtureNew";
    try ok(ot.otMdnsRegisterService(br, &service, 0, null));
}

fn lookup_services(n: *Network, count: usize, comptime txt: []const u8, wait: u64) !void {
    const local = "\x05_test\x04_udp\x05local\x00";
    const zone = "\x05_test\x04_udp\x07default\x07service\x04arpa\x00";
    for (0..count) |i| {
        const name = [3]u8{ 2, @intCast('a' + i / 10), @intCast('0' + i % 10) };
        const question = query_wire[0..12] ++ name ++ zone ++ "\x00\x21\x00\x01";
        const answer = "\x00\x00\x84\x00\x00\x00\x00\x02\x00\x00\x00\x00" ++
            name ++ local ++ "\x00\x21\x80\x01\x00\x00\x00\x78\x00\x10\x00\x00\x00\x00\x10\x92" ++ name ++ "\x05local\x00" ++
            name ++ local ++ "\x00\x10\x80\x01\x00\x00\x00\x78\x00" ++ [1]u8{txt.len} ++ txt;
        try n.lan.udp(lan_link, n.border.link_local().?, 45999, 53, question);
        try n.run(200_000);
        try n.lan.udp(lan_link, mdns_group, 5353, 5353, answer);
        try n.run(wait);
    }
}

test "DNS-SD discovery recycles idle results under pressure and keeps answering" {
    var n: Network = undefined;
    try setup(&n);
    defer teardown(&n);
    try attach_peer(&n);
    const scope = n.br.node.enter();
    defer scope.leave();
    // Use the largest TXT RDATA the fixture's one-byte length can encode.
    // Before the 120 s TTL expires, offer more TXT bytes than fit above
    // the growth floor, even ignoring names and cache entry overhead.
    const txt = "\xfe" ++ @as([254]u8, @splat('x'));
    // The part of the default 48 KiB heap that growth leaves free: recovery,
    // one maximum pass and local records (thread-border-router.md, heap admission).
    const growth = 12 * 1024 + 10152 + 2272 + 96;
    const count = (48 * 1024 - growth) / txt.len + 1;
    // Match the 200 ms query window with one response window per lookup.
    try lookup_services(&n, count, txt, 200_000);
    try std.testing.expect(n.lan.discovery_questions >= count);

    // Allow the last DNS-SD query to time out (6 s), then expire its
    // mDNS loopback history (10 s) before measuring registration capacity.
    try n.run((6 + 10) * second);

    // Raw ballast can split the recovery reserve even after growth stops.
    // Use fill_registrations' name storage and stop at the first NO_BUFS.
    var names: [256][16]u8 = undefined;
    _ = try fill_registrations(&n, &names);
    try std.testing.expect(microzig_room(true));
    try std.testing.expect(!microzig_room(false));
    n.lan.mdns_meshcop = false;
    try n.lan.udp(lan_link, mdns_group, 5353, 5353, agent_question);
    try n.run(second);
    try std.testing.expect(n.lan.mdns_meshcop);
}

test "SRP refuses the whole update and the same client retries after memory returns" {
    var n: Network = undefined;
    try setup(&n);
    defer teardown(&n);
    try attach_peer(&n);
    const br = n.br.node.instance;
    const peer = n.peer.node.instance;
    var first = std.mem.zeroes(ot.otSrpClientService);
    first.mName = "_fixture._udp";
    first.mInstanceName = "MeshFixture";
    first.mPort = 4321;
    var next = first;
    next.mInstanceName = "Another";
    {
        const scope = n.peer.node.enter();
        defer scope.leave();
        try ok(ot.otSrpClientSetHostName(peer, "fixture-host"));
        try ok(ot.otSrpClientEnableAutoHostAddress(peer));
        ot.otSrpClientEnableAutoStartMode(peer, null, null);
        try ok(ot.otSrpClientAddService(peer, &first));
    }
    try n.run(30 * second);
    try std.testing.expectEqual(@as(ot.otSrpClientItemState, ot.OT_SRP_CLIENT_ITEM_STATE_REGISTERED), first.mState);
    const scope = n.br.node.enter();
    defer scope.leave();
    var names: [256][16]u8 = undefined;
    const count = try fill_registrations(&n, &names);
    const counters = ot.otSrpServerGetResponseCounters(br);
    const failures = counters[0].mServerFailure;
    {
        const client = n.peer.node.enter();
        defer client.leave();
        try ok(ot.otSrpClientRemoveService(peer, &first));
        try ok(ot.otSrpClientAddService(peer, &next));
    }
    try n.run(10 * second);
    try std.testing.expect(counters[0].mServerFailure > failures);
    try check_discovery_returns(&n);
    var service = std.mem.zeroes(ot.otMdnsService);
    service.mServiceType = "_load._udp";
    service.mInfraIfIndex = n.border.index;
    for (names[0..count]) |*name| {
        service.mServiceInstance = name;
        try ok(ot.otMdnsUnregisterService(br, &service));
    }
    try n.run(90 * second);
    try std.testing.expectEqual(@as(ot.otSrpClientItemState, ot.OT_SRP_CLIENT_ITEM_STATE_REGISTERED), next.mState);
}

test "five Matter fabrics and commissionable service with three host addresses" {
    var n: Network = undefined;
    try setup(&n);
    defer teardown(&n);
    try attach_peer(&n);
    const peer = n.peer.node.instance;
    var addresses: [3]ot.otIp6Address = undefined;
    for (&addresses, 0..) |*addr, i| {
        addr.mFields.m8 = n.peer.omr().?;
        addr.mFields.m8[15] = @intCast(i + 1);
    }
    var services = std.mem.zeroes([6]ot.otSrpClientService);
    const fabrics = [_][*:0]const u8{
        "0000000000000001-1234567890ABCDEF", "0000000000000002-1234567890ABCDEF",
        "0000000000000003-1234567890ABCDEF", "0000000000000004-1234567890ABCDEF",
        "0000000000000005-1234567890ABCDEF", "0123456789ABCDEF",
    };
    const labels = [_][2]?[*:0]const u8{
        .{ "_I0000000000000001", null }, .{ "_I0000000000000002", null },
        .{ "_I0000000000000003", null }, .{ "_I0000000000000004", null },
        .{ "_I0000000000000005", null },
    };
    const discovery = [_]?[*:0]const u8{ "_S15", "_L3840", "_V1234", "_T256", "_CM", null };
    const txt = [_]ot.otDnsTxtEntry{
        .{ .mKey = "SII", .mValue = "5000", .mValueLength = 4 },
        .{ .mKey = "SAI", .mValue = "300", .mValueLength = 3 },
        .{ .mKey = "T", .mValue = "0", .mValueLength = 1 },
        .{ .mKey = "VP", .mValue = "1234+1", .mValueLength = 6 },
        .{ .mKey = "D", .mValue = "3840", .mValueLength = 4 },
        .{ .mKey = "CM", .mValue = "1", .mValueLength = 1 },
    };
    {
        const scope = n.peer.node.enter();
        defer scope.leave();
        try ok(ot.otSrpClientSetHostName(peer, "1234567890ABCDEF"));
        try ok(ot.otSrpClientSetHostAddresses(peer, &addresses, addresses.len));
        ot.otSrpClientEnableAutoStartMode(peer, null, null);
        for (&services, 0..) |*service, i| {
            service.mName = if (i == 5) "_matterc._udp" else "_matter._tcp";
            service.mInstanceName = fabrics[i];
            service.mPort = 5540;
            service.mSubTypeLabels = if (i == 5) @ptrCast(&discovery) else @ptrCast(&labels[i]);
            service.mTxtEntries = &txt;
            service.mNumTxtEntries = if (i == 5) txt.len else 3;
            try ok(ot.otSrpClientAddService(peer, service));
        }
    }
    try n.run(90 * second);
    for (services) |service| try std.testing.expectEqual(@as(ot.otSrpClientItemState, ot.OT_SRP_CLIENT_ITEM_STATE_REGISTERED), service.mState);
    {
        const guard = n.br.node.enter();
        defer guard.leave();
        var names: [256][16]u8 = undefined;
        _ = try fill_registrations(&n, &names);
    }
    {
        const scope = n.peer.node.enter();
        defer scope.leave();
        try ok(ot.otSrpClientRemoveHostAndServices(peer, true, true));
    }
    try n.run(30 * second);
    for (services) |service| try std.testing.expectEqual(@as(ot.otSrpClientItemState, ot.OT_SRP_CLIENT_ITEM_STATE_REMOVED), service.mState);
}

fn fill_registrations(n: *Network, names: *[256][16]u8) !usize {
    const br = n.br.node.instance;
    var service = std.mem.zeroes(ot.otMdnsService);
    service.mServiceType = "_load._udp";
    service.mInfraIfIndex = n.border.index;
    service.mPort = 1111;
    var count: usize = 0;
    for (names, 0..) |*name, i| {
        service.mServiceInstance = (try std.fmt.bufPrintSentinel(name, "Load{d}", .{i}, 0)).ptr;
        const result = ot.otMdnsRegisterService(br, &service, 0, null);
        if (result == ot.OT_ERROR_NO_BUFS) break;
        try ok(result);
        count += 1;
    }
    try std.testing.expect(count > 0 and count < names.len);
    try n.run(5 * second);
    return count;
}

test "a pending mDNS reply waits for buffers and counts a refused receive" {
    var n: Network = undefined;
    try setup(&n);
    defer teardown(&n);
    try attach_peer(&n);
    const scope = n.br.node.enter();
    defer scope.leave();
    const br = n.br.node.instance;
    n.lan.mdns_meshcop = false;
    try n.lan.udp(lan_link, mdns_group, 5353, 5353, agent_question);
    try n.process_at(now_ms);
    {
        var held: [101]?*ot.otMessage = @splat(null);
        defer for (held) |item| if (item) |msg| ot.otMessageFree(msg);
        for (&held, 0..) |*item, i| {
            if (i == 40) {
                const before = n.border.services.counts.no_buffer;
                try n.lan.udp(lan_link, mdns_group, 5353, 5353, agent_question);
                try n.process_at(now_ms);
                try std.testing.expectEqual(before + 1, n.border.services.counts.no_buffer);
            }
            item.* = ot.otUdpNewMessage(br, null);
            if (item.* == null) break;
        }
        try n.run(300_000);
        try std.testing.expect(!n.lan.mdns_meshcop);
    }
    try n.run(second);
    try std.testing.expect(n.lan.mdns_meshcop);
}

const SigningKey = std.crypto.sign.ecdsa.EcdsaP256Sha256.KeyPair;

fn signed_update(n: *Network, key: SigningKey, kind: enum { large, add, replace, purge, retain, remove, matter, renumber, longer, extra_address, extra_subtype, other_subtype, new_service, full, change, drop }, id: u8) !void {
    const count: usize = switch (kind) {
        .large => 26,
        .add, .replace, .change, .drop => 1,
        .retain => 3,
        .remove, .purge => 0,
        .matter, .renumber, .longer, .extra_address, .extra_subtype, .other_subtype, .new_service => 5,
        .full => 6,
    };
    const zone = "\x07default\x07service\x04arpa\x00";
    const device = count == 5 or kind == .full;
    const deleting_service = kind == .change or kind == .drop;
    const live = device or kind == .replace or kind == .add or deleting_service;
    const host = [2]u8{ 1, if (device) 'a' + id else 'h' } ++ zone;
    const label = "\x3f" ++ @as([63]u8, @splat('a'));
    const prefix = label ++ label ++ label ++ "\x20" ++ @as([32]u8, @splat('b'));
    const sig_data = "\x00\x00\x0d" ++ @as([15]u8, @splat(0)) ++ host;
    var wire: [1232]u8 = undefined;
    var w = std.Io.Writer.fixed(&wire);
    try w.writeAll("\x12\x34\x28\x00\x00\x01\x00\x00\x00\x36\x00\x01" ++ zone ++ "\x00\x06\x00\x01");
    wire[1] = id;
    wire[9] = if (deleting_service) 5 else if (device and kind != .full) 28 else if (kind == .full) 37 else if (kind == .add or kind == .replace) 7 else @intCast(2 + 2 * count);
    if (kind == .extra_address or kind == .extra_subtype) wire[9] += 1;
    const service = w.end;
    const delete_all = "\x00\xff\x00\xff" ++ @as([6]u8, @splat(0));
    var shared_subtype: u16 = undefined;
    for (0..count) |i| {
        if (device) {
            const ptr: u16 = @intCast(0xc000 + service);
            if (i == 0) {
                if (kind == .full) try w.writeAll("\x34" ++ @as([52]u8, @splat('x')) ++ "\x04_tcp\xc0\x0c") else try w.writeAll("\x07_matter\x04_tcp\xc0\x0c");
            } else try w.writeInt(u16, ptr, .big);
            try w.writeAll("\x00\x0c\x00\x01\x00\x00\x00\x78\x00\x13");
            const target: u16 = @intCast(0xc000 + w.end);
            try w.writeAll(&.{ 16, host[1], if (kind == .new_service and i == 0) '9' else @intCast('0' + i) });
            try w.writeAll("12345678901234");
            try w.writeInt(u16, ptr, .big);
            const subtypes: usize = if (kind == .full and i == 0) 5 else if (kind == .extra_subtype and i == 0) 2 else 1;
            for (0..subtypes) |j| {
                if (kind == .full and i != 0) {
                    try w.writeInt(u16, shared_subtype, .big);
                } else {
                    if (kind == .full and j == 0) {
                        shared_subtype = @intCast(0xc000 + w.end);
                        try w.writeAll("\x3f" ++ @as([63]u8, @splat('y')));
                    } else try w.writeAll(&.{ 2, '_', if (kind == .other_subtype and i == 0) 'z' else @intCast('a' + j) });
                    try w.writeAll("\x04_sub");
                    try w.writeInt(u16, ptr, .big);
                }
                try w.writeAll("\x00\x0c\x00\x01\x00\x00\x00\x78\x00\x02");
                try w.writeInt(u16, target, .big);
            }
            try w.writeInt(u16, target, .big);
            try w.writeAll(delete_all);
            try w.writeInt(u16, target, .big);
            try w.writeAll("\x00\x21\x00\x01\x00\x00\x00\x78\x00\x0a\x00\x00\x00\x00\x10\x92");
            try w.writeAll(host[0..2]);
            try w.writeAll("\xc0\x0c");
            try w.writeInt(u16, target, .big);
            try w.writeAll("\x00\x10\x00\x01\x00\x00\x00\x78\x00");
            const size: u8 = if (kind == .full) 24 else if (kind == .longer) 81 else if (kind == .extra_address or kind == .extra_subtype) 72 else 80;
            try w.writeAll(&.{ size, size - 1 });
            try w.splatByteAll('x', size - 1);
            continue;
        }
        if (kind == .add or kind == .replace) {
            try w.writeAll("\x08_fixture\x04_udp\xc0\x0c\x00\x0c\x00\x01\x00\x00\x00\x78\x00\x0e");
            const target: u16 = @intCast(0xc000 + w.end);
            try w.writeAll(if (id == 1 or kind == .replace) "\x0bMeshFixture" else "\x0bNextFixture");
            try w.writeInt(u16, @intCast(0xc000 + service), .big);
            try w.writeInt(u16, target, .big);
            try w.writeAll(delete_all);
            try w.writeInt(u16, target, .big);
            try w.writeAll("\x00\x21\x00\x01\x00\x00\x00\x78\x00\x0a\x00\x00\x00\x00\x10\x92\x01h\xc0\x0c");
            if (kind == .replace) wire[w.end - 5] ^= 1;
            try w.writeInt(u16, target, .big);
            try w.writeAll("\x00\x10\x00\x01\x00\x00\x00\x78\x00\x01\x00");
            continue;
        }
        if (i == 0) {
            try w.writeAll(if (kind == .retain or deleting_service) "\x08_fixture\x04_udp\xc0\x0c" else prefix ++ "\xc0\x0c");
        } else {
            try w.writeInt(u16, @intCast(0xc000 + service), .big);
        }
        try w.writeAll("\x00\x0c\x00\xfe\x00\x00\x00\x00\x00");
        try w.writeByte(if (deleting_service) 14 else 4);
        const instance = w.end;
        if (deleting_service) try w.writeAll("\x0bMeshFixture") else try w.writeAll(&.{ 1, @intCast('a' + i) });
        try w.writeInt(u16, @intCast(0xc000 + service), .big);
        try w.writeInt(u16, @intCast(0xc000 + instance), .big);
        try w.writeAll(delete_all);
    }
    const owner = w.end;
    try w.writeAll(host[0..2]);
    try w.writeAll("\xc0\x0c" ++ delete_all);
    try w.writeInt(u16, @intCast(0xc000 + owner), .big);
    try w.writeAll("\x00\x19\x00\x01\x00\x00\x00\x78\x00\x44\x02\x00\x03\x0d");
    try w.writeAll(key.public_key.toUncompressedSec1()[1..]);
    if (live) {
        try w.writeInt(u16, @intCast(0xc000 + owner), .big);
        try w.writeAll("\x00\x1c\x00\x01\x00\x00\x00\x78\x00\x10" ++ lan_source);
        if (kind == .extra_address) {
            try w.writeInt(u16, @intCast(0xc000 + owner), .big);
            try w.writeAll("\x00\x1c\x00\x01\x00\x00\x00\x78\x00\x10" ++ lan_source);
            wire[w.end - 1] ^= 1;
        }
        if (kind == .renumber) wire[w.end - 10] ^= 1;
        if (kind == .change or kind == .replace) wire[w.end - 1] ^= 1;
    }
    try w.writeAll("\x00\x00\x29\x04\xd0\x00\x00\x00\x00\x00\x0c\x00\x02\x00\x08" ++ @as([8]u8, @splat(0)));
    // The final eight bytes of the lease option are host and key leases.
    if (kind != .large and kind != .purge) std.mem.writeInt(u32, wire[w.end - 4 ..][0..4], 5120, .big);
    if (live) std.mem.writeInt(u32, wire[w.end - 8 ..][0..4], 2560, .big);
    var signed: [1300]u8 = undefined;
    @memcpy(signed[0..sig_data.len], sig_data);
    @memcpy(signed[sig_data.len..][0..w.end], wire[0..w.end]);
    const signature = try key.sign(signed[0 .. sig_data.len + w.end], null);
    wire[11] = 2;
    try w.writeAll("\x00\x00\x18\x00\xff\x00\x00\x00\x00\x00");
    try w.writeByte(sig_data.len + 64);
    try w.writeAll(sig_data);
    try w.writeAll(&signature.toBytes());

    const br = n.br.node.instance;
    const port = blk: {
        const scope = n.br.node.enter();
        defer scope.leave();
        break :blk ot.otSrpServerGetPort(br);
    };
    try std.testing.expect(port != 0);
    {
        const scope = n.peer.node.enter();
        defer scope.leave();
        const peer = n.peer.node.instance;
        var socket = std.mem.zeroes(ot.otUdpSocket);
        try ok(ot.otUdpOpen(peer, &socket, null, null));
        defer ok(ot.otUdpClose(peer, &socket)) catch @panic("close");
        try ok(ot.otUdpBind(peer, &socket, &std.mem.zeroes(ot.otSockAddr), ot.OT_NETIF_THREAD_INTERNAL));
        var info = std.mem.zeroes(abi.MessageInfo);
        info.mPeerAddr.mFields.m8 = n.br.mesh_local();
        info.mPeerPort = port;
        const msg = ot.otUdpNewMessage(peer, null) orelse return error.NoMessage;
        try ok(ot.otMessageAppend(msg, &wire, @intCast(w.end)));
        try ok(abi.otUdpSend(peer, &socket, msg, &info));
    }
}

test "SRP serializes another update during probing" {
    var n: Network = undefined;
    try setup(&n);
    defer teardown(&n);
    try attach_peer(&n);
    const key = SigningKey.generate(std.testing.io);
    try signed_update(&n, key, .add, 1);
    try n.run(250_000);
    try signed_update(&n, key, .add, 2);
    try n.run(5 * second);
    const scope = n.br.node.enter();
    defer scope.leave();
    const counts = ot.otSrpServerGetResponseCounters(n.br.node.instance)[0];
    try std.testing.expectEqual(1, counts.mSuccess);
    try std.testing.expectEqual(1, counts.mServerFailure);
    try signed_update(&n, key, .add, 3);
    try n.run(5 * second);
    try std.testing.expectEqual(2, ot.otSrpServerGetResponseCounters(n.br.node.instance)[0].mSuccess);
    try check_discovery_returns(&n);
}

test "SRP unknown retained keys cannot withdraw an earlier advertisement" {
    var n: Network = undefined;
    try setup(&n);
    defer teardown(&n);
    try attach_peer(&n);
    const key = SigningKey.generate(std.testing.io);
    try signed_update(&n, key, .add, 1);
    try n.run(5 * second);
    const scope = n.br.node.enter();
    defer scope.leave();
    const counts = ot.otSrpServerGetResponseCounters(n.br.node.instance);
    try std.testing.expectEqual(1, counts[0].mSuccess);
    var names: [256][16]u8 = undefined;
    _ = try fill_registrations(&n, &names);
    try signed_update(&n, key, .retain, 2);
    try n.run(5 * second);
    try std.testing.expectEqual(1, counts[0].mServerFailure);
    try check_discovery_returns(&n);
}

test "KEY registration after conflict acquires the type before probing" {
    var n: Network = undefined;
    try setup(&n);
    defer teardown(&n);
    try attach_peer(&n);
    const scope = n.br.node.enter();
    defer scope.leave();
    const br = n.br.node.instance;
    var service = std.mem.zeroes(ot.otMdnsService);
    service.mServiceType = "_fixture._udp";
    service.mServiceInstance = "MeshFixture";
    service.mPort = 1234;
    service.mInfraIfIndex = n.border.index;
    try ok(ot.otMdnsRegisterService(br, &service, 0, null));
    const conflict = "\x00\x00\x84\x00\x00\x00\x00\x01\x00\x00\x00\x00\x0bMeshFixture\x08_fixture\x04_udp\x05local\x00\x00\x10\x80\x01\x00\x00\x00\x78\x00\x02\x01z";
    try n.lan.udp(lan_link, mdns_group, 5353, 5353, conflict);
    try n.run(300_000);
    var key = std.mem.zeroes(ot.otMdnsKey);
    key.mName = service.mServiceInstance;
    key.mServiceType = service.mServiceType;
    key.mKeyData = "abcd";
    key.mKeyDataLength = 4;
    key.mInfraIfIndex = n.border.index;
    try ok(ot.otMdnsRegisterKey(br, &key, 0, null));
    var held: [4096]?*anyopaque = @splat(null);
    defer for (held) |item| if (item) |ptr| otHeapFree(ptr);
    for (&held) |*item| {
        item.* = otHeapCAlloc(1, 16);
        if (item.* == null) break;
    }
    n.lan.mdns_service = false;
    try n.run(5 * second);
    try std.testing.expect(n.lan.mdns_service);
}

var address_count: usize = 0;
fn resolved_addresses(_: ?*ot.otInstance, result: [*c]const ot.otMdnsAddressResult) callconv(.c) void {
    address_count = result[0].mAddressesLength;
}

fn address_set(n: *Network, v4: bool, start: u8, count: u8, flush: bool) !void {
    var wire: [1232]u8 = undefined;
    var w = std.Io.Writer.fixed(&wire);
    try w.writeAll("\x00\x00\x84\x00\x00\x00\x00\x00\x00\x00\x00\x00");
    wire[7] = count;
    for (0..count) |i| {
        try w.writeAll("\x03lan\x05local\x00\x00");
        try w.writeByte(if (v4) 1 else 28);
        try w.writeByte(if (flush) 128 else 0);
        try w.writeAll("\x01\x00\x00\x00\x78\x00");
        if (v4) try w.writeAll("\x04\xc0\x00\x02") else try w.writeAll("\x10" ++ lan_source[0..15]);
        try w.writeByte(start + @as(u8, @intCast(i)));
    }
    try n.lan.udp(lan_link, mdns_group, 5353, 5353, wire[0..w.end]);
    try n.run(200_000);
}

test "address cache bounds the union and accepts a flush at capacity" {
    var n: Network = undefined;
    try setup(&n);
    defer teardown(&n);
    try attach_peer(&n);
    const scope = n.br.node.enter();
    defer scope.leave();
    const br = n.br.node.instance;
    inline for (.{ false, true }) |v4| {
        const start = if (v4) ot.otMdnsStartIp4AddressResolver else ot.otMdnsStartIp6AddressResolver;
        const stop = if (v4) ot.otMdnsStopIp4AddressResolver else ot.otMdnsStopIp6AddressResolver;
        address_count = 0;
        const resolver_info = ot.otMdnsAddressResolver{ .mHostName = "lan", .mInfraIfIndex = n.border.index, .mCallback = resolved_addresses };
        try ok(start(br, &resolver_info));
        defer ok(stop(br, &resolver_info)) catch @panic("stop resolver");
        try address_set(&n, v4, 1, 12, true);
        try std.testing.expectEqual(12, address_count);
        try address_set(&n, v4, 16, 12, false);
        try std.testing.expectEqual(16, address_count);
        try address_set(&n, v4, 40, 2, true);
        try std.testing.expectEqual(2, address_count);
    }
}

test "disabled mDNS takes precedence over host and KEY capacity" {
    var n: Network = undefined;
    try setup(&n);
    defer teardown(&n);
    try attach_peer(&n);
    const scope = n.br.node.enter();
    defer scope.leave();
    const br = n.br.node.instance;
    try ok(ot.otMdnsSetEnabled(br, false, 0));
    var host = std.mem.zeroes(ot.otMdnsHost);
    host.mHostName = "disabled";
    var addresses = std.mem.zeroes([9]ot.otIp6Address);
    host.mAddresses = &addresses;
    host.mAddressesLength = addresses.len;
    const disabled: ot.otError = ot.OT_ERROR_INVALID_STATE;
    try std.testing.expectEqual(disabled, ot.otMdnsRegisterHost(br, &host, 0, null));
    var key = std.mem.zeroes(ot.otMdnsKey);
    key.mName = "disabled";
    const bytes: [129]u8 = @splat(1);
    key.mKeyData = &bytes;
    key.mKeyDataLength = 129;
    try std.testing.expectEqual(disabled, ot.otMdnsRegisterKey(br, &key, 0, null));
}

test "count mDNS question capacity separately from parse errors" {
    var n: Network = undefined;
    try setup(&n);
    defer teardown(&n);
    try attach_peer(&n);
    const before = n.border.services.counts.no_buffer;
    try n.lan.udp(lan_link, mdns_group, 5353, 5353, agent_question[0..13]);
    try n.run(100_000);
    try std.testing.expectEqual(before, n.border.services.counts.no_buffer);
    const comptime_questions = comptime build: {
        var wire: [17 * (agent_question.len - 12)]u8 = undefined;
        for (0..17) |i| @memcpy(wire[i * (agent_question.len - 12) ..][0 .. agent_question.len - 12], agent_question[12..]);
        break :build wire;
    };
    const many = "\x00\x00\x00\x00\x00\x11" ++ agent_question[6..12] ++ comptime_questions;
    try n.lan.udp(lan_link, mdns_group, 5353, 5353, many);
    try n.run(100_000);
    try std.testing.expectEqual(before + 1, n.border.services.counts.no_buffer);
}

fn hold_space(floor: usize) [256]?*anyopaque {
    var held: [256]?*anyopaque = @splat(null);
    for (&held) |*item| {
        const room = otHeapCAlloc(1, floor) orelse break;
        otHeapFree(room);
        item.* = otHeapCAlloc(1, 256);
        if (item.* == null) break;
    }
    return held;
}

test "known SRP removal retains names with proxy stopped" {
    var n: Network = undefined;
    try setup(&n);
    defer teardown(&n);
    try attach_peer(&n);
    const key = SigningKey.generate(std.testing.io);
    try signed_update(&n, key, .add, 1);
    try n.run(5 * second);
    const scope = n.br.node.enter();
    defer scope.leave();
    const br = n.br.node.instance;
    try ok(ot.otMdnsSetEnabled(br, false, 0));
    const held = hold_space(24576);
    defer for (held) |item| if (item) |ptr| otHeapFree(ptr);
    try std.testing.expect(otHeapCAlloc(1, 24576) == null);
    const reserve = otHeapCAlloc(1, 12288) orelse return error.NoReserve;
    otHeapFree(reserve);
    const start = try begin_pass();
    try signed_update(&n, key, .remove, 2);
    try n.run(5 * second);
    try std.testing.expectEqual(2, ot.otSrpServerGetResponseCounters(br)[0].mSuccess);
    try check_pass(start, 12288);
    const host = ot.otSrpServerGetNextHost(br, null) orelse return error.MissingHost;
    try std.testing.expect(ot.otSrpServerHostIsDeleted(host));
    const service = ot.otSrpServerHostGetNextService(host, null) orelse return error.MissingService;
    try std.testing.expect(ot.otSrpServerServiceIsDeleted(service));
}

test "address array exhaustion retries committed SRP advertisements after heap recovery" {
    var n: Network = undefined;
    try setup(&n);
    defer teardown(&n);
    try attach_peer(&n);
    try signed_update(&n, SigningKey.generate(std.testing.io), .add, 1);
    try n.run(5 * second);
    const scope = n.br.node.enter();
    defer scope.leave();
    const br = n.br.node.instance;
    try ok(ot.otMdnsSetEnabled(br, false, 0));
    var held: [4096]?*anyopaque = @splat(null);
    for (&held) |*item| item.* = otHeapCAlloc(1, 16) orelse break;
    const result = ot.otMdnsSetEnabled(br, true, n.border.index);
    for (held) |item| if (item) |ptr| otHeapFree(ptr);
    try ok(result);
    try std.testing.expect(n.border.services.registration_retry[1] != null);
    try n.run(10 * second);
    try std.testing.expect(n.border.services.registration_retry[1] == null);
    n.lan.mdns_fixture_address = false;
    try check_discovery_returns(&n);
    try std.testing.expect(n.lan.mdns_fixture_address);
}

test "re-enable retries committed SRP advertisements after heap recovery" {
    var n: Network = undefined;
    try setup(&n);
    defer teardown(&n);
    try attach_peer(&n);
    try signed_update(&n, SigningKey.generate(std.testing.io), .add, 1);
    try n.run(5 * second);
    const scope = n.br.node.enter();
    defer scope.leave();
    const br = n.br.node.instance;
    try ok(ot.otMdnsSetEnabled(br, false, 0));
    const held = hold_space(24576);
    const result = ot.otMdnsSetEnabled(br, true, n.border.index);
    for (held) |item| if (item) |ptr| otHeapFree(ptr);
    try ok(result);
    try std.testing.expect(n.border.services.registration_retry[1] != null);
    try n.run(10 * second);
    try std.testing.expect(n.border.services.registration_retry[1] == null);
    try check_discovery_returns(&n);
}

test "border agent remains advertised when a conflict response is refused" {
    var n: Network = undefined;
    try setup(&n);
    defer teardown(&n);
    try attach_peer(&n);
    const scope = n.br.node.enter();
    defer scope.leave();
    const br = n.br.node.instance;
    try ok(ot.otBorderAgentSetMeshCoPServiceBaseName(br, "Recovered"));
    // Conflict with the probing instance, whose suffix is the last two
    // bytes of the extended address in upper-case hex.
    const ext = ot.otLinkGetExtendedAddress(br)[0].m8;
    var wire: [128]u8 = undefined;
    const conflict = try std.fmt.bufPrint(&wire, "\x00\x00\x84\x00\x00\x00\x00\x01\x00\x00\x00\x00\x0fRecovered #{X:0>2}{X:0>2}\x08_meshcop\x04_udp\x05local\x00\x00\x10\x80\x01\x00\x00\x00\x78\x00\x02\x01z", .{ ext[6], ext[7] });
    {
        const held = hold_space(24576);
        defer for (held) |item| if (item) |ptr| otHeapFree(ptr);
        try n.lan.udp(lan_link, mdns_group, 5353, 5353, conflict);
        try n.run(300_000);
    }
    try std.testing.expect(n.border.services.registration_retry[0] == null);
    try n.run(10 * second);
    try std.testing.expect(n.border.services.registration_retry[0] == null);
    n.lan.mdns_meshcop = false;
    try n.lan.udp(lan_link, mdns_group, 5353, 5353, agent_question);
    try n.run(second);
    try std.testing.expect(n.lan.mdns_meshcop);
}

fn begin_pass() !c_uint {
    heap_low = 0xffffffff;
    heap_largest = 0;
    const sample = otHeapCAlloc(1, 1) orelse return error.NoRoom;
    otHeapFree(sample);
    return heap_low + 8; // A one-byte allocation uses eight bytes on both ABIs.
}

fn check_pass(start: c_uint, limit: usize) !void {
    std.debug.print("measured start={d} low={d} used={d} largest={d}\n", .{ start, heap_low, start - heap_low, heap_largest });
    try std.testing.expect(start - heap_low <= limit);
}

test "measure SRP pass and five-fabric capacity" {
    inline for (.{ true, false }) |full| {
        var n: Network = undefined;
        try setup(&n);
        defer teardown(&n);
        try attach_peer(&n);
        const scope = n.br.node.enter();
        defer scope.leave();
        const counts = ot.otSrpServerGetResponseCounters(n.br.node.instance);
        for (1..20) |id| {
            const start = try begin_pass();
            try signed_update(&n, SigningKey.generate(std.testing.io), if (full) .full else .matter, @intCast(id));
            try n.run(5 * second);
            try check_pass(start, 10152);
            if (counts[0].mServerFailure > 0 or n.border.services.registration_retry[1] != null) {
                std.debug.print("measured devices={d}\n", .{id - 1});
                try std.testing.expect(id > 1);
                break;
            }
            try std.testing.expectEqual(id, counts[0].mSuccess);
            if (full) break;
        } else return error.NoRefusal;
    }
}

var browse_results: usize = 0;
fn count_result(_: ?*ot.otInstance, _: [*c]const ot.otMdnsBrowseResult) callconv(.c) void {
    browse_results += 1;
}

test "measure compressed mDNS response with twelve passive cache pairs" {
    var n: Network = undefined;
    try setup(&n);
    defer teardown(&n);
    try attach_peer(&n);
    const scope = n.br.node.enter();
    defer scope.leave();
    var browser = std.mem.zeroes(ot.otMdnsBrowser);
    const label = @as([60]u8, @splat('x'));
    browser.mServiceType = label ++ "." ++ label ++ "." ++ label;
    browser.mInfraIfIndex = n.border.index;
    browser.mCallback = count_result;
    try ok(ot.otMdnsStartBrowser(n.br.node.instance, &browser));
    defer ok(ot.otMdnsStopBrowser(n.br.node.instance, &browser)) catch @panic("stop");
    var wire: [1232]u8 = undefined;
    var w = std.Io.Writer.fixed(&wire);
    try w.writeAll("\x00\x00\x84\x00\x00\x00\x00\x0c\x00\x00\x00\x00");
    for (0..12) |i| {
        try w.writeAll(if (i == 0) "\x3c" ++ label ++ "\x3c" ++ label ++ "\x3c" ++ label ++ "\x05local\x00" else "\xc0\x0c");
        try w.writeAll("\x00\x0c\x00\x01\x00\x00\x00\x78\x00\x30");
        try w.writeAll(&.{ 45, @intCast('a' + i) });
        try w.splatByteAll('x', 44);
        try w.writeAll("\xc0\x0c");
    }
    browse_results = 0;
    const start = try begin_pass();
    try n.lan.udp(lan_link, mdns_group, 5353, 5353, wire[0..w.end]);
    try n.run(200_000);
    try check_pass(start, 10152);
    try std.testing.expectEqual(12, browse_results);
}

var generic_results: usize = 0;
fn count_generic(_: ?*ot.otInstance, _: [*c]const ot.otMdnsRecordResult) callconv(.c) void {
    generic_results += 1;
}

test "measure compressed SOA records cached by both ANY and SOA queries" {
    var n: Network = undefined;
    try setup(&n);
    defer teardown(&n);
    try attach_peer(&n);
    const scope = n.br.node.enter();
    defer scope.leave();
    const br = n.br.node.instance;
    var queries = std.mem.zeroes([2]ot.otMdnsRecordQuerier);
    for (&queries, [_]u16{ 6, 255 }) |*q, kind| {
        q.mFirstLabel = "zone";
        q.mRecordType = kind;
        q.mInfraIfIndex = n.border.index;
        q.mCallback = count_generic;
        try ok(ot.otMdnsStartRecordQuerier(br, q));
    }
    defer for (&queries) |*q| ok(ot.otMdnsStopRecordQuerier(br, q)) catch @panic("stop");
    var wire: [1232]u8 = undefined;
    var w = std.Io.Writer.fixed(&wire);
    try w.writeAll("\x00\x00\x84\x00\x00\x00\x00\x08\x00\x00\x00\x00");
    const label = "\x3e" ++ @as([62]u8, @splat('x'));
    const name = label ++ label ++ label ++ label ++ "\x00";
    var ptr: u16 = undefined;
    for (0..8) |i| {
        try w.writeAll(if (i == 0) "\x04zone\x05local\x00" else "\xc0\x0c");
        try w.writeAll("\x00\x06\x00\x01\x00\x00\x00\x78");
        try w.writeInt(u16, if (i == 0) name.len + 22 else 24, .big);
        if (i == 0) {
            ptr = @intCast(0xc000 + w.end);
            try w.writeAll(name);
        } else try w.writeInt(u16, ptr, .big);
        try w.writeInt(u16, ptr, .big);
        try w.writeInt(u32, @intCast(i), .big);
        try w.splatByteAll(0, 16);
    }
    generic_results = 0;
    const start = try begin_pass();
    try n.lan.udp(lan_link, mdns_group, 5353, 5353, wire[0..w.end]);
    try n.run(200_000);
    try check_pass(start, 10152);
    try std.testing.expectEqual(16, generic_results);
}

test "SRP service deletion may renumber but cannot reactivate below the growth floor" {
    const Case = enum { unchanged, changed, reactivate };
    for ([_]Case{ .unchanged, .changed, .reactivate }) |scenario| {
        var n: Network = undefined;
        try setup(&n);
        defer teardown(&n);
        try attach_peer(&n);
        const scope = n.br.node.enter();
        defer scope.leave();
        const key = SigningKey.generate(std.testing.io);
        const counts = ot.otSrpServerGetResponseCounters(n.br.node.instance);
        try signed_update(&n, key, .add, 1);
        try n.run(5 * second);
        if (scenario == .reactivate) {
            try signed_update(&n, key, .remove, 2);
            try n.run(5 * second);
        }
        const before: u32 = if (scenario == .reactivate) 2 else 1;
        try std.testing.expectEqual(before, counts[0].mSuccess);
        for ([_]usize{ 12288, 24576 }, 0..) |floor, i| {
            const held = hold_space(floor);
            defer for (held) |item| if (item) |ptr| otHeapFree(ptr);
            try std.testing.expect(otHeapCAlloc(1, floor) == null);
            if (floor == 24576) {
                const reserve = otHeapCAlloc(1, 12288) orelse return error.NoReserve;
                otHeapFree(reserve);
            }
            try signed_update(&n, key, if (scenario == .changed) .change else .drop, @intCast(i + 3));
            try n.run(5 * second);
            const allowed = scenario != .reactivate and floor == 24576;
            try std.testing.expectEqual(i + @as(usize, @intFromBool(!allowed)), counts[0].mServerFailure);
            try std.testing.expectEqual(before + @as(u32, @intFromBool(allowed)), counts[0].mSuccess);
        }
        if (scenario != .reactivate) continue;
        const room = otHeapCAlloc(1, 24576) orelse return error.NoGrowthRoom;
        otHeapFree(room);
        try signed_update(&n, key, .drop, 5);
        try n.run(5 * second);
        try std.testing.expectEqual(before + 1, counts[0].mSuccess);
    }
}

test "LAN address removal keeps the other address between floors and admits local additions" {
    var n: Network = undefined;
    try setup(&n);
    defer teardown(&n);
    try attach_peer(&n);
    const scope = n.br.node.enter();
    defer scope.leave();
    const netif = &n.lan.netif;
    for (1..3) |i| {
        var addr = lan_source;
        addr[15] = @intCast(40 + i);
        c.netif_ip6_addr_set(netif, @intCast(i), &lw.address(addr, netif));
        c.netif_ip6_addr_set_state(netif, @intCast(i), c.IP6_ADDR_PREFERRED);
    }
    try n.run(5 * second);
    const initial = n.border.services.address_count;
    {
        const held = hold_space(12288);
        defer for (held) |item| if (item) |ptr| otHeapFree(ptr);
        c.netif_ip6_addr_set_state(netif, 1, c.IP6_ADDR_INVALID);
        try n.run(second);
        try std.testing.expectEqual(initial, n.border.services.address_count);
    }
    {
        const held = hold_space(24576);
        defer for (held) |item| if (item) |ptr| otHeapFree(ptr);
        try n.run(2 * second);
        try std.testing.expectEqual(initial - 1, n.border.services.address_count);
        try std.testing.expect(!n.border.services.retry_addresses);
        n.lan.advertised = @splat(false);
        try n.lan.udp(lan_link, mdns_group, 5353, 5353, agent_question);
        try n.run(second);
        try std.testing.expect(!n.lan.advertised[41] and n.lan.advertised[42]);
        c.netif_ip6_addr_set_state(netif, 1, c.IP6_ADDR_PREFERRED);
        try n.run(second);
        try std.testing.expect(!n.border.services.retry_addresses);
        try std.testing.expectEqual(initial, n.border.services.address_count);
    }
    try n.run(2 * second);
    try std.testing.expectEqual(initial, n.border.services.address_count);
    try std.testing.expect(!n.border.services.retry_addresses);

    // An admitted replacement finishes before pressure returns.
    var replacement = lan_source;
    replacement[15] = 43;
    c.netif_ip6_addr_set(netif, 1, &lw.address(replacement, netif));
    try n.border.process();
    {
        const held = hold_space(24576);
        defer for (held) |item| if (item) |ptr| otHeapFree(ptr);
        try n.run(2 * second);
        n.lan.advertised = @splat(false);
        try n.lan.udp(lan_link, mdns_group, 5353, 5353, agent_question);
        try n.run(second);
        try std.testing.expect(!n.lan.advertised[41] and n.lan.advertised[42] and n.lan.advertised[43]);
    }
    try n.run(2 * second);
    try n.lan.udp(lan_link, mdns_group, 5353, 5353, agent_question);
    try n.run(second);
    try std.testing.expect(n.lan.advertised[43]);
}

test "known removal leaves missing proxy registrations deferred until recovery" {
    for ([_]bool{ false, true }) |remove_host| {
        var n: Network = undefined;
        try setup(&n);
        defer teardown(&n);
        try attach_peer(&n);
        const scope = n.br.node.enter();
        defer scope.leave();
        const br = n.br.node.instance;
        const key = SigningKey.generate(std.testing.io);
        try signed_update(&n, key, .add, 1);
        try n.run(5 * second);
        try ok(ot.otMdnsSetEnabled(br, false, 0));
        {
            const held = otHeapCAlloc(1, 28 * 1024) orelse return error.NoRoom;
            defer otHeapFree(held);
            try ok(ot.otMdnsSetEnabled(br, true, n.border.index));
            n.lan.fixture_key = false;
            n.lan.mdns_fixture_address = false;
            try std.testing.expect(n.border.services.registration_retry[1] != null);
            const before = try begin_pass();
            try signed_update(&n, key, if (remove_host) .remove else .drop, 2);
            try n.run(5 * second);
            try std.testing.expectEqual(2, ot.otSrpServerGetResponseCounters(br)[0].mSuccess);
            try check_pass(before, 12288);
        }
        const room = otHeapCAlloc(1, 24576) orelse return error.NoGrowthRoom;
        otHeapFree(room);
        try n.run(10 * second);
        try std.testing.expect(n.border.services.registration_retry[1] == null);
        try std.testing.expect(n.lan.fixture_key);
        try std.testing.expectEqual(!remove_host, n.lan.mdns_fixture_address);
    }
}

fn srv_result(_: ?*ot.otInstance, _: [*c]const ot.otMdnsSrvResult) callconv(.c) void {}
fn txt_result(_: ?*ot.otInstance, _: [*c]const ot.otMdnsTxtResult) callconv(.c) void {}

test "duplicate discovery starts below the floor preserve ALREADY without a refusal" {
    var n: Network = undefined;
    try setup(&n);
    defer teardown(&n);
    try attach_peer(&n);
    const scope = n.br.node.enter();
    defer scope.leave();
    const br = n.br.node.instance;
    const index = n.border.index;
    const browser = ot.otMdnsBrowser{ .mServiceType = "_test._udp", .mInfraIfIndex = index, .mCallback = count_result };
    const srv = ot.otMdnsSrvResolver{ .mServiceType = "_test._udp", .mServiceInstance = "one", .mInfraIfIndex = index, .mCallback = srv_result };
    const txt = ot.otMdnsTxtResolver{ .mServiceType = "_test._udp", .mServiceInstance = "one", .mInfraIfIndex = index, .mCallback = txt_result };
    const addr = ot.otMdnsAddressResolver{ .mHostName = "one", .mInfraIfIndex = index, .mCallback = resolved_addresses };
    const query = ot.otMdnsRecordQuerier{ .mFirstLabel = "one", .mRecordType = 6, .mInfraIfIndex = index, .mCallback = count_generic };
    const starts = .{ ot.otMdnsStartBrowser, ot.otMdnsStartSrvResolver, ot.otMdnsStartTxtResolver, ot.otMdnsStartIp4AddressResolver, ot.otMdnsStartIp6AddressResolver, ot.otMdnsStartRecordQuerier };
    const requests = .{ &browser, &srv, &txt, &addr, &addr, &query };
    inline for (starts, requests) |start, request| try ok(start(br, request));
    const held = hold_space(24576);
    defer for (held) |item| if (item) |ptr| otHeapFree(ptr);
    const before = n.border.services.counts.no_buffer;
    inline for (starts, requests) |start, request| try std.testing.expectEqual(@as(ot.otError, ot.OT_ERROR_ALREADY), start(br, request));
    try std.testing.expectEqual(before, n.border.services.counts.no_buffer);
    // A different callback on an existing cache and a new cache both need room.
    var extra = browser;
    extra.mCallback = struct {
        fn result(_: ?*ot.otInstance, _: [*c]const ot.otMdnsBrowseResult) callconv(.c) void {}
    }.result;
    try std.testing.expectEqual(@as(ot.otError, ot.OT_ERROR_NO_BUFS), ot.otMdnsStartBrowser(br, &extra));
    extra.mServiceType = "_other._udp";
    try std.testing.expectEqual(@as(ot.otError, ot.OT_ERROR_NO_BUFS), ot.otMdnsStartBrowser(br, &extra));
    try std.testing.expectEqual(before + 2, n.border.services.counts.no_buffer);
}

test "proxy restart advertises every service committed before stop" {
    try check_proxy_restart(1);
    try check_proxy_restart(4);
}

fn check_proxy_restart(host_count: usize) !void {
    var n: Network = undefined;
    try setup(&n);
    defer teardown(&n);
    // A router upgrade changes the sender's RLOC16 mid-datagram and
    // splits a fragmented SRP update across two reassembly sources.
    {
        const peer = n.peer.node.enter();
        defer peer.leave();
        try ok(ot.otThreadSetRouterEligible(n.peer.node.instance, false));
    }
    try attach_peer(&n);
    const scope = n.br.node.enter();
    defer scope.leave();
    const br = n.br.node.instance;
    const counts = ot.otSrpServerGetResponseCounters(br);
    try signed_update(&n, SigningKey.generate(std.testing.io), .add, 1);
    try n.run(5 * second);
    for (1..host_count + 1) |id| {
        const start = try begin_pass();
        try signed_update(&n, SigningKey.generate(std.testing.io), if (id == 4) .full else .matter, @intCast(id));
        try n.run(5 * second);
        try check_pass(start, 12288);
        try std.testing.expectEqual(id + 1, counts[0].mSuccess);
    }
    try ok(ot.otMdnsSetEnabled(br, false, 0));
    try std.testing.expect(n.lan.mdns_service);
    n.lan.mdns_service = false;
    n.lan.matter_seen = @splat(@splat(false));
    n.lan.mdns_fixture_address = false;
    for (10..20) |id| {
        try signed_update(&n, SigningKey.generate(std.testing.io), .matter, @intCast(id));
        try n.run(second);
    }
    try std.testing.expectEqual(10, counts[0].mServerFailure);
    try std.testing.expectEqual(host_count + 1, counts[0].mSuccess);
    try ok(ot.otMdnsSetEnabled(br, true, n.border.index));
    const browser = ot.otMdnsBrowser{ .mServiceType = "_test._udp", .mInfraIfIndex = n.border.index, .mCallback = count_result };
    try std.testing.expect(ot.otMdnsStartBrowser(br, &browser) == ot.OT_ERROR_NO_BUFS);
    try address_set(&n, false, 1, 1, true);
    try n.run(30 * second);
    try std.testing.expect(n.lan.mdns_service);
    try std.testing.expect(n.lan.mdns_fixture_address);
    try std.testing.expect(n.border.services.registration_retry[1] == null);
    for (n.lan.matter_seen[1 .. host_count + 1], 1..) |services, id| for (services[0..if (id == 4) @as(usize, 6) else 5]) |seen| try std.testing.expect(seen);
}

test "router registrations and largest datagram fit the growth gap" {
    var n: Network = undefined;
    try setup(&n);
    defer teardown(&n);
    n.border.services.test_ipv4 = true;
    try attach_peer(&n);
    const scope = n.br.node.enter();
    defer scope.leave();
    const br = n.br.node.instance;
    try ok(ot.otMdnsSetEnabled(br, false, 0));
    for (1..c.LWIP_IPV6_NUM_ADDRESSES) |i| {
        var addr = lan_source;
        addr[15] = @intCast(40 + i);
        c.netif_ip6_addr_set(&n.lan.netif, @intCast(i), &lw.address(addr, &n.lan.netif));
        c.netif_ip6_addr_set_state(&n.lan.netif, @intCast(i), c.IP6_ADDR_PREFERRED);
    }
    const start = try begin_pass();
    try ok(ot.otMdnsSetEnabled(br, true, n.border.index));
    try ok(ot.otBorderAgentEphemeralKeyStart(br, "fixture123", 60000, 0));
    try n.run(10 * second);
    try check_pass(start, 24808 - 12288 - 10152);
}

extern fn microzig_free_heap() c_uint;

const Layout = enum {
    /// One free block.
    whole,
    /// Small gaps beside it, too small to count.
    holes,
    /// Three free blocks with a small live one after each.
    split,
};

const Ballast = struct {
    held: [512]*anyopaque = undefined,
    count: usize = 0,

    fn fill(self: *Ballast, target: usize, layout: Layout) void {
        var holes: [96]*anyopaque = undefined;
        var n: usize = 0;
        if (layout == .split and target >= 3 * 128) {
            // Take all other space first. The heap would otherwise put a live block into a gap elsewhere.
            const region = otHeapCAlloc(1, target + 3 * 96) orelse return self.fill(target, .whole);
            self.fill(0, .whole);
            otHeapFree(region);
            for (0..3) |_| {
                holes[n] = otHeapCAlloc(1, target / 3).?;
                n += 1;
                self.held[self.count] = otHeapCAlloc(1, 80).?;
                self.count += 1;
            }
        }
        if (layout == .holes) {
            while (n < holes.len and microzig_free_heap() > target + 512 and (n + 1) * 128 <= target) {
                const gap = otHeapCAlloc(1, 120) orelse break;
                holes[n] = gap;
                n += 1;
                self.held[self.count] = otHeapCAlloc(1, 376) orelse break;
                self.count += 1;
            }
        }
        for (holes[0..n]) |gap| otHeapFree(gap);
        if (layout == .split) return;
        while (microzig_free_heap() > target + 4) {
            var size: usize = microzig_free_heap() - target - 4;
            while (size > 0) : (size /= 2) {
                self.held[self.count] = otHeapCAlloc(1, size) orelse continue;
                self.count += 1;
                break;
            } else break;
        }
    }
    fn release(self: *Ballast) void {
        for (self.held[0..self.count]) |ptr| otHeapFree(ptr);
    }
};

const Operation = enum {
    add,
    replace,
    drop,
    remove,
    purge,
    expire,
    response,
    flush,
    goodbye,
    query,
    browse,
    srv,
    txt,
    ip4,
    ip6,
    record,
    stop_browse,
    stop_srv,
    stop_txt,
    stop_ip4,
    stop_ip6,
    stop_record,
    add4,
    remove4,
    add6,
    remove6,
    first4,
    first6,
    stop_proxy,
    start_proxy,
    backbone,
    agent,
    ephemeral,
    renew,
};

fn exercise_discovery(n: *Network, index: usize, stop: bool) !void {
    const br = n.br.node.instance;
    const interface = n.border.index;
    const browser = ot.otMdnsBrowser{ .mServiceType = "_test._udp", .mInfraIfIndex = interface, .mCallback = count_result };
    const srv = ot.otMdnsSrvResolver{ .mServiceType = "_test._udp", .mServiceInstance = "one", .mInfraIfIndex = interface, .mCallback = srv_result };
    const txt = ot.otMdnsTxtResolver{ .mServiceType = "_test._udp", .mServiceInstance = "one", .mInfraIfIndex = interface, .mCallback = txt_result };
    const addr = ot.otMdnsAddressResolver{ .mHostName = "lan", .mInfraIfIndex = interface, .mCallback = resolved_addresses };
    const query = ot.otMdnsRecordQuerier{ .mFirstLabel = "one", .mRecordType = 6, .mInfraIfIndex = interface, .mCallback = count_generic };
    const starts = .{ ot.otMdnsStartBrowser, ot.otMdnsStartSrvResolver, ot.otMdnsStartTxtResolver, ot.otMdnsStartIp4AddressResolver, ot.otMdnsStartIp6AddressResolver, ot.otMdnsStartRecordQuerier };
    const stops = .{ ot.otMdnsStopBrowser, ot.otMdnsStopSrvResolver, ot.otMdnsStopTxtResolver, ot.otMdnsStopIp4AddressResolver, ot.otMdnsStopIp6AddressResolver, ot.otMdnsStopRecordQuerier };
    inline for (starts, stops, .{ &browser, &srv, &txt, &addr, &addr, &query }, 0..) |start, end, request, i| {
        if (i == index) {
            const result = if (stop) end(br, request) else start(br, request);
            if (result != ot.OT_ERROR_ALREADY and result != ot.OT_ERROR_NO_BUFS and result != ot.OT_ERROR_NOT_FOUND and result != ot.OT_ERROR_INVALID_STATE) try ok(result);
        }
    }
}

fn local_address(n: *Network, v4: bool, add: bool) void {
    const netif = &n.lan.netif;
    if (v4) {
        if (add) n.lan.ipv4() else c.netif_set_addr(netif, null, null, null);
    } else {
        var addr = lan_source;
        addr[15] = 41;
        c.netif_ip6_addr_set(netif, 1, &lw.address(addr, netif));
        c.netif_ip6_addr_set_state(netif, 1, if (add) c.IP6_ADDR_PREFERRED else c.IP6_ADDR_INVALID);
    }
}

fn verify_owners(n: *Network) !void {
    const br = n.br.node.instance;
    const host = ot.otSrpServerGetNextHost(br, null);
    const live = host != null and !ot.otSrpServerHostIsDeleted(host);
    const service = if (host != null) ot.otSrpServerHostGetNextService(host, null) else null;
    const active = live and service != null and !ot.otSrpServerServiceIsDeleted(service);
    var state: ot.otMdnsEntryState = undefined;
    var count: usize = 0;
    {
        const iterator = ot.otMdnsAllocateIterator(br) orelse return error.NoIterator;
        defer ot.otMdnsFreeIterator(br, iterator);
        var agents: usize = 0;
        var ephemeral: usize = 0;
        var entry: ot.otMdnsService = undefined;
        while (ot.otMdnsGetNextService(br, iterator, &entry, &state) == ot.OT_ERROR_NONE) {
            if (entry.mTtl == 0) continue; // A goodbye is retained while it is retransmitted.
            try std.testing.expect(state == ot.OT_MDNS_ENTRY_STATE_REGISTERED);
            const name = std.mem.span(entry.mServiceType);
            if (std.mem.eql(u8, name, "_meshcop._udp")) {
                agents += 1;
                continue;
            }
            if (std.mem.eql(u8, name, "_meshcop-e._udp")) {
                ephemeral += 1;
                continue;
            }
            try std.testing.expectEqualStrings("_fixture._udp", name);
            if (!active) std.debug.print("extra {s} live {} ttl {d}\n", .{ std.mem.span(entry.mServiceInstance), live, entry.mTtl });
            try std.testing.expect(active);
            try std.testing.expectEqualStrings("MeshFixture", std.mem.span(entry.mServiceInstance));
            try std.testing.expectEqual(ot.otSrpServerServiceGetPort(service), entry.mPort);
            count += 1;
        }
        try std.testing.expectEqual(1, agents);
        try std.testing.expectEqual(@as(usize, @intFromBool(ot.otBorderAgentEphemeralKeyGetState(br) >= ot.OT_BORDER_AGENT_STATE_STARTED)), ephemeral);
        try std.testing.expectEqual(@as(usize, @intFromBool(active)), count);
    }
    {
        const iterator = ot.otMdnsAllocateIterator(br) orelse return error.NoIterator;
        defer ot.otMdnsFreeIterator(br, iterator);
        var entry: ot.otMdnsHost = undefined;
        var found = false;
        var local = false;
        while (ot.otMdnsGetNextHost(br, iterator, &entry, &state) == ot.OT_ERROR_NONE) {
            if (entry.mTtl == 0) continue; // A goodbye is retained while it is retransmitted.
            try std.testing.expect(state == ot.OT_MDNS_ENTRY_STATE_REGISTERED);
            if (std.mem.eql(u8, std.mem.span(entry.mHostName), std.mem.span(ot.otMdnsGetLocalHostName(br)))) {
                try std.testing.expect(!local);
                local = true;
                var addresses: usize = 0;
                for (&n.lan.netif.ip6_addr, n.lan.netif.ip6_addr_state) |*ip, status| {
                    if (!lw.valid(status)) continue;
                    const address = lw.bytes(lw.ip6(ip));
                    for (entry.mAddresses[0..entry.mAddressesLength]) |registered| {
                        if (std.mem.eql(u8, &address, &registered.mFields.m8)) break;
                    } else return error.MissingLocalAddress;
                    addresses += 1;
                }
                try std.testing.expectEqual(addresses, entry.mAddressesLength);
                continue;
            }
            try std.testing.expectEqualStrings("h", std.mem.span(entry.mHostName));
            try std.testing.expect(live and !found);
            var len: u8 = 0;
            const expected = ot.otSrpServerHostGetAddresses(host, &len);
            try std.testing.expectEqual(len, entry.mAddressesLength);
            try std.testing.expectEqual(expected[0].mFields.m8, entry.mAddresses[0].mFields.m8);
            found = true;
        }
        try std.testing.expect(local);
        try std.testing.expectEqual(live, found);
    }
    {
        const iterator = ot.otMdnsAllocateIterator(br) orelse return error.NoIterator;
        defer ot.otMdnsFreeIterator(br, iterator);
        var entry: ot.otMdnsKey = undefined;
        var keys: usize = 0;
        while (ot.otMdnsGetNextKey(br, iterator, &entry, &state) == ot.OT_ERROR_NONE) {
            if (entry.mTtl == 0) continue; // A goodbye is retained while it is retransmitted.
            try std.testing.expect(state == ot.OT_MDNS_ENTRY_STATE_REGISTERED);
            try std.testing.expectEqualStrings(if (entry.mServiceType == null) "h" else "MeshFixture", std.mem.span(entry.mName));
            keys += 1;
        }
        try std.testing.expectEqual(@as(usize, @intFromBool(host != null)) + @intFromBool(service != null), keys);
    }
    {
        const iterator = ot.otMdnsAllocateIterator(br) orelse return error.NoIterator;
        defer ot.otMdnsFreeIterator(br, iterator);
        var entry: ot.otMdnsLocalHostAddress = undefined;
        var remaining: usize = @intFromBool(n.lan.netif.ip_addr.u_addr.ip4.addr != 0);
        for (n.lan.netif.ip6_addr_state) |status| remaining += @intFromBool(lw.valid(status));
        try std.testing.expectEqual(remaining, n.border.services.address_count);
        while (ot.otMdnsGetNextLocalHostAddress(br, iterator, &entry) == ot.OT_ERROR_NONE) {
            const addr = if (entry.mIsIp6) entry.mAddress.mIp6.mFields.m8 else @as([12]u8, .{ 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 255, 255 }) ++ entry.mAddress.mIp4.mFields.m8;
            for (n.border.services.addresses[0..n.border.services.address_count]) |item| {
                if (std.mem.eql(u8, &addr, &item)) break;
            } else return error.StaleAddress;
            remaining -= 1;
        }
        try std.testing.expectEqual(0, remaining);
        try std.testing.expect(!n.border.services.retry_addresses);
    }
}

fn heap_case(single: ?Operation, level: usize, start_layout: Layout, seed: usize) !void {
    var n: Network = undefined;
    try setup(&n);
    defer teardown(&n);
    defer {
        const peer_scope = n.peer.node.enter();
        ok(ot.otThreadSetEnabled(n.peer.node.instance, false)) catch @panic("disable peer");
        peer_scope.leave();
        n.run(100_000) catch @panic("drain peer");
    }
    n.border.services.test_ipv4 = true;
    try attach_peer(&n);
    const scope = n.br.node.enter();
    defer scope.leave();
    const br = n.br.node.instance;
    try ok(ot.otMdnsSetEnabled(br, false, 0));
    const baseline = microzig_free_heap();
    try ok(ot.otMdnsSetEnabled(br, true, n.border.index));
    try n.run(3 * second);
    var prng: std.Random.DefaultPrng = .init(seed);
    const rng = prng.random();
    const key = try SigningKey.generateDeterministic(@splat(42));
    var step: usize = 0;
    var target = level;
    var layout = start_layout;
    var op: Operation = .add;
    errdefer std.debug.print("seed={d} step={d} op={s} level={d} free={s}\n", .{ seed, step, @tagName(op), target, @tagName(layout) });
    if (single == .replace) local_address(&n, true, false);
    if (single == null) try ok(ot.otSrpServerSetLeaseConfig(br, &.{ .mMinLease = 8, .mMaxLease = 8, .mMinKeyLease = 16, .mMaxKeyLease = 16 }));
    if (single) |one| {
        op = one;
        switch (one) {
            .expire, .renew, .replace, .drop, .remove, .purge, .stop_proxy, .start_proxy => {
                if (one == .expire) try ok(ot.otSrpServerSetLeaseConfig(br, &.{ .mMinLease = 8, .mMaxLease = 8, .mMinKeyLease = 16, .mMaxKeyLease = 16 }));
                try signed_update(&n, key, .add, 1);
                try n.run(5 * second);
                if (one == .start_proxy) try ok(ot.otMdnsSetEnabled(br, false, 0));
            },
            .response, .flush, .goodbye => {
                try exercise_discovery(&n, 4, false);
                if (one != .response) try address_set(&n, false, 1, 1, true);
            },
            .stop_browse, .stop_srv, .stop_txt, .stop_ip4, .stop_ip6, .stop_record => try exercise_discovery(&n, @backingInt(one) - @backingInt(Operation.stop_browse), false),
            .add4 => local_address(&n, true, false),
            .remove6 => local_address(&n, false, true),
            .first4, .first6 => {
                try ok(ot.otMdnsSetEnabled(br, false, 0));
                local_address(&n, true, false);
            },
            else => {},
        }
        try n.run(second);
    }
    const steps: usize = if (single == null) 30 else 1;
    while (step < steps) : (step += 1) {
        op = single orelse rng.enumValue(Operation);
        var ballast: Ballast = .{};
        if (single == null) {
            target = rng.uintLessThan(usize, 97) * 512;
            layout = rng.enumValue(Layout);
        }
        ballast.fill(target, layout);
        defer ballast.release();
        const start = microzig_free_heap();
        const roomy = microzig_room(true);
        heap_low = start;
        heap_largest = 0;
        switch (op) {
            .add, .renew, .replace, .drop, .remove, .purge => if (ot.otSrpServerGetPort(br) != 0) {
                try signed_update(&n, key, switch (op) {
                    .add, .renew => .add,
                    .replace => .replace,
                    .drop => .drop,
                    .remove => .remove,
                    else => .purge,
                }, if (op == .add or op == .renew) 1 else @intCast(step + 2));
                try n.run(2 * second);
            },
            .expire => try n.run(10 * second),
            .response, .flush => try address_set(&n, false, if (op == .flush) 2 else 1, 1, true),
            .goodbye => try n.lan.udp(lan_link, mdns_group, 5353, 5353, "\x00\x00\x84\x00\x00\x01\x00\x01\x00\x00\x00\x00\x03lan\x05local\x00\x00\x1c\x00\x01\xc0\x0c\x00\x1c\x80\x01\x00\x00\x00\x00\x00\x10" ++ lan_source[0..15] ++ "\x01"),
            .query => try n.lan.udp(lan_link, mdns_group, 5353, 5353, agent_question),
            .browse, .srv, .txt, .ip4, .ip6, .record, .stop_browse, .stop_srv, .stop_txt, .stop_ip4, .stop_ip6, .stop_record => {
                const i = @backingInt(op) - @backingInt(Operation.browse);
                try exercise_discovery(&n, i % 6, i >= 6);
            },
            .first4, .first6, .add4, .add6, .remove4, .remove6 => {
                local_address(&n, op == .first4 or op == .add4 or op == .remove4, op != .remove4 and op != .remove6);
                if (op == .first4 or op == .first6) try ok(ot.otMdnsSetEnabled(br, true, n.border.index));
            },
            .stop_proxy => try ok(ot.otMdnsSetEnabled(br, false, 0)),
            .start_proxy => try ok(ot.otMdnsSetEnabled(br, true, n.border.index)),
            .backbone => {
                c.netif_set_down(&n.lan.netif);
                c.netif_set_up(&n.lan.netif);
                try n.run(35 * second);
            },
            .agent => try ok(ot.otBorderAgentSetMeshCoPServiceBaseName(br, "HeapAgent")),
            .ephemeral => {
                ot.otBorderAgentEphemeralKeyStop(br);
                _ = ot.otBorderAgentEphemeralKeyStart(br, "fixture123", 60000, 0);
            },
        }
        try n.run(300_000);
        // Every allocation of an admitted pass succeeds, whatever the shape of the free space.
        if (roomy) try std.testing.expect(heap_low != 0 and heap_largest <= 640);
        if (heap_low != 0) try std.testing.expect(start - heap_low <= 10152);
    }
    if (!ot.otMdnsIsEnabled(br)) try ok(ot.otMdnsSetEnabled(br, true, n.border.index));
    try n.run(8 * second);
    try verify_owners(&n);
    if (single == .expire) try std.testing.expect(ot.otSrpServerGetNextHost(br, null) == null);
    if (single == .drop or single == .remove or single == .purge or single == .expire) {
        if (ot.otSrpServerGetResponseCounters(br)[0].mSuccess == 2 or single == .expire)
            try std.testing.expect(n.lan.mdns_goodbyes > 0);
    }
    ot.otBorderAgentEphemeralKeyStop(br);
    ot.otSrpServerSetEnabled(br, false);
    try ok(ot.otMdnsSetEnabled(br, false, 0));
    try n.run(2 * second);
    try std.testing.expectEqual(baseline, microzig_free_heap());
}

test "heap admission levels and sequences" {
    const full = @import("test_options").full_heap;
    var level: usize = 0;
    while (level <= 96) : (level += if (full) @as(usize, 1) else 8) {
        for (std.enums.values(Layout)) |layout| {
            for (std.enums.values(Operation)) |op| try heap_case(op, level * 512, layout, 0);
        }
    }
    for (0..if (full) @as(usize, 300) else 40) |seed| try heap_case(null, 0, .whole, seed);
}

test "entrance boundary replacement" {
    try heap_case(.replace, 24736, .whole, 0);
}

test "entrance boundary first local host" {
    try heap_case(.first6, 24608, .whole, 0);
}

extern fn microzig_ot_preferred_nat64(instance: *ot.otInstance, prefix: *ot.otIp6Prefix) bool;

fn peer_nat64(n: *Network) ?Address {
    const scope = n.peer.node.enter();
    defer scope.leave();
    var prefix: ot.otIp6Prefix = undefined;
    return if (microzig_ot_preferred_nat64(n.peer.node.instance, &prefix)) prefix.mPrefix.mFields.m8 else null;
}

test "NAT64 publication follows IPv4 with a grace period" {
    var n: Network = undefined;
    try setup(&n);
    defer teardown(&n);
    c.netif_set_ipaddr(&n.lan.netif, &.{ .addr = 0 });
    try attach_peer(&n);
    try std.testing.expect(peer_nat64(&n) == null);
    n.lan.ipv4();
    try n.run(45 * second);
    const prefix = peer_nat64(&n) orelse return error.NoPrefix;
    c.netif_set_ipaddr(&n.lan.netif, &.{ .addr = 0 });
    try n.run(8 * second);
    try std.testing.expectEqual(prefix, peer_nat64(&n).?);
    n.lan.ipv4();
    try n.run(12 * second);
    try std.testing.expectEqual(prefix, peer_nat64(&n).?);
    c.netif_set_ipaddr(&n.lan.netif, &.{ .addr = 0 });
    try n.run(45 * second);
    try std.testing.expect(peer_nat64(&n) == null);
}

test "NAT64 PREF64 requires an infrastructure-derived OMR" {
    var n: Network = undefined;
    try setup(&n);
    defer teardown(&n);
    try attach_peer(&n);
    const local = peer_nat64(&n) orelse return error.NoPrefix;
    var ra: [32]u8 = @splat(0);
    ra[0] = 134;
    ra[6..8].* = .{ 7, 8 };
    ra[16..24].* = .{ 38, 2, 7, 8, 0, 0x64, 0xff, 0x9b };
    const all_nodes: Address = .{ 0xff, 2 } ++ @as([13]u8, @splat(0)) ++ .{1};
    try n.lan.input(lan_link, all_nodes, 58, 255, &ra);
    try n.run(15 * second);
    try std.testing.expectEqual(local, peer_nat64(&n).?);
    try delegate(&n, 1800);
    try delegate(&n, 1800);
    try n.run(30 * second);
    try std.testing.expectEqualSlices(u8, ra[20..32], peer_nat64(&n).?[0..12]);
}

test "NAT64 upstream prefix survives a short outage without IPv4" {
    var n: Network = undefined;
    try setup(&n);
    defer teardown(&n);
    c.netif_set_ipaddr(&n.lan.netif, &.{ .addr = 0 });
    try attach_peer(&n);
    try delegate(&n, 1800);
    try delegate(&n, 1800);
    var ra: [32]u8 = @splat(0);
    ra[0] = 134;
    ra[6..8].* = .{ 7, 8 };
    ra[16..24].* = .{ 38, 2, 7, 8, 0, 0x64, 0xff, 0x9b };
    const all_nodes: Address = .{ 0xff, 2 } ++ @as([13]u8, @splat(0)) ++ .{1};
    try n.lan.input(lan_link, all_nodes, 58, 255, &ra);
    try n.run(30 * second);
    try std.testing.expectEqualSlices(u8, ra[20..32], (peer_nat64(&n) orelse return error.NoPrefix)[0..12]);
    c.netif_set_link_down(&n.lan.netif);
    for (0..5) |_| {
        try n.run(second);
        try std.testing.expectEqualSlices(u8, ra[20..32], (peer_nat64(&n) orelse return error.NoPrefix)[0..12]);
    }
    c.netif_set_link_up(&n.lan.netif);
    for (0..15) |_| {
        try n.run(second);
        try n.lan.input(lan_link, all_nodes, 58, 255, &ra);
        try std.testing.expectEqualSlices(u8, ra[20..32], (peer_nat64(&n) orelse return error.NoPrefix)[0..12]);
    }
    c.netif_set_link_down(&n.lan.netif);
    try n.run(45 * second);
    try std.testing.expect(peer_nat64(&n) == null);
}

test "NAT64 upstream prefix needs no IPv4 address here" {
    // Start without IPv4, lose it, and lose the upstream translator right after it.
    for ([_]struct { bool, usize }{ .{ false, 3 }, .{ true, 3 }, .{ true, 0 } }) |row| {
        const lose, const quarters = row;
        var n: Network = undefined;
        try setup(&n);
        defer teardown(&n);
        if (!lose) c.netif_set_ipaddr(&n.lan.netif, &.{ .addr = 0 });
        try attach_peer(&n);
        try delegate(&n, 1800);
        try delegate(&n, 1800);
        var ra: [32]u8 = @splat(0);
        ra[0] = 134;
        ra[6..8].* = .{ 7, 8 };
        ra[16..24].* = .{ 38, 2, 7, 8, 0, 0x64, 0xff, 0x9b };
        const all_nodes: Address = .{ 0xff, 2 } ++ @as([13]u8, @splat(0)) ++ .{1};
        try n.lan.input(lan_link, all_nodes, 58, 255, &ra);
        try n.run(30 * second);
        try std.testing.expectEqualSlices(u8, ra[20..32], (peer_nat64(&n) orelse return error.NoPrefix)[0..12]);
        if (lose) c.netif_set_ipaddr(&n.lan.netif, &.{ .addr = 0 });
        // OpenThread gives up on a router that stays silent for a minute.
        for (0..quarters) |_| {
            try n.lan.input(lan_link, all_nodes, 58, 255, &ra);
            try n.run(15 * second);
        }
        try std.testing.expectEqualSlices(u8, ra[20..32], (peer_nat64(&n) orelse return error.NoPrefix)[0..12]);
        // The upstream translator goes away. This router has no IPv4 to take over with.
        ra[18..20].* = .{ 0, 0 };
        try n.lan.input(lan_link, all_nodes, 58, 255, &ra);
        for (0..45) |_| {
            try n.run(second);
            const seen = peer_nat64(&n) orelse continue;
            try std.testing.expectEqualSlices(u8, ra[20..32], seen[0..12]);
        }
        try std.testing.expect(peer_nat64(&n) == null);
    }
}

fn reply4(lan: *Lan, wire: *[64]u8) !void {
    const p = c.pbuf_alloc(c.PBUF_RAW, 46, c.PBUF_POOL) orelse return error.NoPbuf;
    try std.testing.expectEqual(c.ERR_OK, c.pbuf_take(p, wire, 46));
    _ = c.ip4_input(p, &lan.netif);
}

fn reverse4(wire: *[64]u8) void {
    std.mem.swap([4]u8, wire[12..16], wire[16..20]);
    if (wire[9] == 17) {
        std.mem.swap([2]u8, wire[20..22], wire[22..24]);
    } else {
        wire[20] = 0;
        wire[22..24].* = .{ 0, 0 };
        wire[22..24].* = @bitCast(c.inet_chksum(&wire[20], std.mem.readInt(u16, wire[2..4], .big) - 20));
    }
}

test "NAT64 forwards echo and UDP through one IPv4 address and isolates a padded reply flood" {
    var n: Network = undefined;
    try setup(&n);
    defer teardown(&n);
    try attach_peer(&n);
    var address: ot.otIp6Address = undefined;
    {
        const scope = n.br.node.enter();
        defer scope.leave();
        var prefix: ot.otIp6Prefix = undefined;
        try ok(ot.otNat64GetIp6Prefix(n.br.node.instance, &prefix));
        address = prefix.mPrefix;
        address.mFields.m8[12..16].* = .{ 192, 0, 2, 9 };
    }
    // The proxy returns NODATA for AAAA and relays the A record unchanged.
    // The peer synthesizes the destination using Thread Network Data.
    const server = lw.ip6_as_ip(lw.address(lan_link, &n.lan.netif));
    dns_setserver(0, &server);
    defer dns_setserver(0, &std.mem.zeroes(c.ip_addr_t));
    _ = try n.lan.solicit_neighbor(lan_link);
    var config = resolver(n.br.mesh_local());
    config.mNat64Mode = ot.OT_DNS_NAT64_ALLOW;
    var dns: DnsAnswer = .{};
    try dns.start(&n.peer, &config);
    for ([_]u8{ 28, 1 }) |kind| {
        try n.run(second);
        const len = n.lan.upstream_len;
        try std.testing.expect(len >= 12);
        var answer: [128]u8 = undefined;
        @memcpy(answer[0..len], n.lan.upstream[0..len]);
        try std.testing.expectEqual(kind, answer[len - 3]);
        answer[2..4].* = .{ 0x81, 0x80 };
        const record = "\xc0\x0c\x00\x01\x00\x01\x00\x00\x00\x3c\x00\x04\xc0\x00\x02\x09";
        @memcpy(answer[len..][0..record.len], record);
        answer[7] = @intFromBool(kind == 1);
        n.lan.upstream_len = 0;
        try n.lan.udp(lan_link, n.lan.upstream_client, 53, n.lan.upstream_port, answer[0 .. len + answer[7] * record.len]);
    }
    try n.run(second);
    try std.testing.expect(dns.status == ot.OT_ERROR_NONE);
    try std.testing.expectEqual(address.mFields.m8, dns.address);
    var socket: ot.otUdpSocket = undefined;
    var count: usize = 0;
    const peer = n.peer.node.instance;
    {
        const scope = n.peer.node.enter();
        defer scope.leave();
        try ok(ot.otUdpOpen(peer, &socket, count_udp, &count));
        var local = std.mem.zeroes(ot.otSockAddr);
        local.mPort = 41234;
        try ok(ot.otUdpBind(peer, &socket, &local, ot.OT_NETIF_THREAD_INTERNAL));
        try ok(ot.otPingSenderPing(peer, &.{ .mDestination = address, .mReplyCallback = Lan.mesh_reply, .mCallbackContext = &n.lan, .mSize = 8, .mCount = 1, .mTimeout = 3000 }));
    }
    defer {
        const scope = n.peer.node.enter();
        defer scope.leave();
        ok(ot.otUdpClose(peer, &socket)) catch unreachable;
    }
    try n.run(second);
    try n.lan.arp_reply();
    try n.run(second / 4);
    var wire = n.lan.translated;
    try std.testing.expectEqual(1, wire[9]);
    try std.testing.expect(wire[24] >= 192);
    reverse4(&wire);
    try reply4(&n.lan, &wire);
    try n.run(second);
    try std.testing.expect(n.lan.mesh_echo);
    var info = std.mem.zeroes(abi.MessageInfo);
    info.mPeerAddr = .{ .mFields = .{ .m8 = dns.address } };
    info.mPeerPort = 7777;
    try udp_send(&n.peer, &socket, info);
    try n.run(second);
    wire = n.lan.translated;
    try std.testing.expectEqual(17, wire[9]);
    try std.testing.expect(wire[20] >= 192);
    try std.testing.expect(!std.mem.allEqual(u8, wire[26..28], 0));
    reverse4(&wire);
    wire[28] ^= 1;
    try reply4(&n.lan, &wire);
    try n.run(second);
    try std.testing.expectEqual(0, count);
    try std.testing.expectEqual(1, n.border.translator.drops.checksum);
    wire[28] ^= 1;
    const pool = pool_used();
    for (0..64) |_| try reply4(&n.lan, &wire);
    try std.testing.expectEqual(pool, pool_used());
    try std.testing.expectEqual(63, n.border.translator.drops.full);
    try std.testing.expectEqual(0, n.border.inbox.count);
    try n.run(second);
    try std.testing.expectEqual(1, count);
    c.netif_set_link_down(&n.lan.netif);
    try n.run(2 * second);
    c.netif_set_link_up(&n.lan.netif);
    try n.run(second);
    try reply4(&n.lan, &wire);
    try n.run(second);
    try std.testing.expectEqual(2, count);
    c.netif_set_ipaddr(&n.lan.netif, &.{ .addr = @bitCast([4]u8{ 192, 0, 2, 3 }) });
    try n.run(second);
    try std.testing.expectEqual(0, mappings(&n));
    try udp_send(&n.peer, &socket, info);
    try n.run(second);
    try n.lan.arp_reply();
    try std.testing.expectEqualSlices(u8, &.{ 192, 0, 2, 3 }, n.lan.translated[12..16]);
    var changed = n.lan.translated;
    reverse4(&changed);
    try reply4(&n.lan, &changed);
    try n.run(second);
    try std.testing.expectEqual(3, count);
    n.lan.ipv4();
    try n.run(second);
    try reply4(&n.lan, &wire);
    try n.run(second);
    try std.testing.expectEqual(3, count);
    c.netif_set_ipaddr(&n.lan.netif, &.{ .addr = 0 });
    try n.run(second);
    try std.testing.expectEqual(0, n.border.translator.address);
    n.lan.ipv4();
    try n.run(second);
    for (0..33) |i| {
        var sender: ot.otUdpSocket = undefined;
        {
            const scope = n.peer.node.enter();
            defer scope.leave();
            try ok(ot.otUdpOpen(peer, &sender, count_udp, &count));
            var local = std.mem.zeroes(ot.otSockAddr);
            local.mPort = @intCast(43000 + i);
            try ok(ot.otUdpBind(peer, &sender, &local, ot.OT_NETIF_THREAD_INTERNAL));
        }
        defer {
            const scope = n.peer.node.enter();
            defer scope.leave();
            ok(ot.otUdpClose(peer, &sender)) catch unreachable;
        }
        try udp_send(&n.peer, &sender, info);
        try n.run(second / 4);
    }
    try std.testing.expectEqual(32, mappings(&n));
    {
        const scope = n.br.node.enter();
        defer scope.leave();
        var errors: ot.otNat64ErrorCounters = undefined;
        ot.otNat64GetErrorCounters(n.br.node.instance, &errors);
        try std.testing.expect(errors.mCount6To4[ot.OT_NAT64_DROP_REASON_NO_MAPPING] > 0);
    }
    c.netif_set_link_down(&n.lan.netif);
    try n.run(11 * second);
    try std.testing.expectEqual(0, mappings(&n));
    c.netif_set_link_up(&n.lan.netif);
    try n.run(45 * second);
    try udp_send(&n.peer, &socket, info);
    try n.run(second);
    try std.testing.expectEqual(1, mappings(&n));
    n.border.stop();
    try n.run(7 * second);
    try std.testing.expectEqual(0, mappings(&n));
    try start_network(&n);
    try n.run(45 * second);
    try std.testing.expectEqual(n.lan.netif.ip_addr.u_addr.ip4.addr, n.border.translator.address);
}

extern fn microzig_ot_pd_prefix(instance: *ot.otInstance, prefix: *ot.otIp6Prefix) ot.otError;

fn delegate(n: *Network, preferred: u32) !void {
    const req = n.lan.request[0..n.lan.request_len];
    try std.testing.expect(req.len >= 4);
    var buf: [256]u8 = @splat(0);
    buf[0..4].* = req[0..4].*;
    buf[0] = if (req[0] == 1) 2 else 7;
    var pos: usize = 4;
    var id: [4]u8 = undefined;
    var i: usize = 4;
    while (i < req.len) {
        const end = i + 4 + std.mem.readInt(u16, req[i + 2 ..][0..2], .big);
        if (req[i + 1] == 1) {
            @memcpy(buf[pos..][0 .. end - i], req[i..end]);
            pos += end - i;
        }
        if (req[i + 1] == 25) id = req[i + 4 ..][0..4].*;
        i = end;
    }
    const server = "\x00\x02\x00\x0a\x00\x03\x00\x01\x02\x00\x00\x00\x00\x09\x00\x07\x00\x01\xff";
    @memcpy(buf[pos..][0..server.len], server);
    pos += server.len;
    const pd = buf[pos..][0..45];
    pd[0..4].* = .{ 0, 25, 0, 41 };
    pd[4..8].* = id;
    pd[11] = 30;
    pd[15] = 120;
    pd[16..20].* = .{ 0, 26, 0, 25 };
    std.mem.writeInt(u32, pd[20..24], preferred, .big);
    std.mem.writeInt(u32, pd[24..28], 3600, .big);
    pd[28] = 64;
    pd[29..33].* = .{ 0x20, 1, 0xd, 0xb8 };
    n.lan.request_len = 0;
    try n.lan.udp(lan_link, n.border.link_local().?, 547, 546, buf[0 .. pos + 45]);
    try n.run(3 * second);
}

test "DHCPv6 PD accepts a server on the backbone, renews and retires its prefix" {
    var n: Network = undefined;
    try setup(&n);
    defer teardown(&n);
    try attach_peer(&n);
    const local = n.border.link_local().?;
    const before = n.border.services.counts;
    try n.lan.udp(lan_link, local, 547, 546, "abc");
    try n.lan.udp(lan_link, local, 548, 546, "abcd");
    n.lan.udp_wrong_length = true;
    try n.lan.udp(lan_link, local, 547, 546, "abcd");
    n.lan.udp_wrong_length = false;
    try n.lan.udp(lan_link, local, 547, 546, &@as([1233]u8, @splat(0)));
    try std.testing.expectEqual(before.invalid + 3, n.border.services.counts.invalid);
    try std.testing.expectEqual(before.oversized + 1, n.border.services.counts.oversized);
    try std.testing.expectEqual(1, n.lan.request[0]);
    try delegate(&n, 1800);
    try std.testing.expectEqual(3, n.lan.request[0]);
    try delegate(&n, 1800);
    const scope = n.br.node.enter();
    defer scope.leave();
    var prefix: ot.otIp6Prefix = undefined;
    try ok(microzig_ot_pd_prefix(n.br.node.instance, &prefix));
    try n.run(10 * second);
    try std.testing.expectEqualSlices(u8, prefix.mPrefix.mFields.m8[0..8], (n.peer.omr() orelse return error.NoOmr)[0..8]);
    try std.testing.expect(router.delegated_omr(&n.border) != null);
    try n.run(61 * second);
    try std.testing.expectEqual(5, n.lan.request[0]);
    try delegate(&n, 1800);
    try n.run(61 * second);
    try delegate(&n, 0);
    try n.run(20 * second);
    try std.testing.expect(microzig_ot_pd_prefix(n.br.node.instance, &prefix) != ot.OT_ERROR_NONE);
    try std.testing.expect(router.delegated_omr(&n.border) == null);
    const fallback = n.peer.omr() orelse return error.NoOmr;
    try std.testing.expect(!std.mem.eql(u8, fallback[0..4], "\x20\x01\x0d\xb8"));
    try std.testing.expectEqual(1, n.lan.request[0]);
    try delegate(&n, 1800);
    try delegate(&n, 1800);
    try ok(microzig_ot_pd_prefix(n.br.node.instance, &prefix));
    try n.run(1810 * second);
    try std.testing.expect(microzig_ot_pd_prefix(n.br.node.instance, &prefix) != ot.OT_ERROR_NONE);
}

fn mappings(n: *Network) usize {
    const scope = n.br.node.enter();
    defer scope.leave();
    var it: ot.otNat64AddressMappingIterator = undefined;
    var mapping: ot.otNat64AddressMapping = undefined;
    const br = n.br.node.instance;
    ot.otNat64InitAddressMappingIterator(br, &it);
    var count: usize = 0;
    while (ot.otNat64GetNextAddressMapping(br, &it, &mapping) == ot.OT_ERROR_NONE) count += 1;
    return count;
}

test "NAT64 RFC 791 input leaves fragments, bad headers and local ports to lwIP" {
    var n: Network = undefined;
    try setup(&n);
    defer teardown(&n);
    try attach_peer(&n);
    const pcb = c.udp_new_ip_type(c.IPADDR_TYPE_V4) orelse return error.NoPcb;
    defer c.udp_remove(pcb);
    var received: usize = 0;
    c.udp_recv(pcb, udp_received, &received);
    try std.testing.expectEqual(c.ERR_OK, c.udp_bind(pcb, &std.mem.zeroes(c.ip_addr_t), 49151));
    var wire: [64]u8 = @splat(0);
    wire[0] = 0x45;
    wire[3] = 29;
    wire[8] = 64;
    wire[9] = 17;
    wire[12..20].* = .{ 192, 0, 2, 9, 192, 0, 2, 1 };
    wire[20..29].* = .{ 0, 42, 0xbf, 0xff, 0, 9, 0, 0, 0x5a };
    wire[10..12].* = @bitCast(c.inet_chksum(&wire, 20));
    try reply4(&n.lan, &wire);
    try std.testing.expectEqual(1, received);
    wire[22..24].* = .{ 0xc0, 0 };
    for (0..6) |i| {
        var bad = wire;
        switch (i) {
            0 => bad[6] = 0x20,
            1 => bad[7] = 1,
            2 => bad[19] = 255,
            3 => bad[3] = 47,
            4 => bad[0] = 0x44,
            else => bad[8] = 63,
        }
        if (i != 5) {
            bad[10..12].* = .{ 0, 0 };
            bad[10..12].* = @bitCast(c.inet_chksum(&bad, 20));
        }
        try reply4(&n.lan, &bad);
        try std.testing.expectEqual(0, n.border.translator.len);
    }
    try reply4(&n.lan, &wire);
    try std.testing.expectEqual(29, n.border.translator.len);
    try n.run(second);
    var echo = wire;
    echo[9] = 1;
    echo[10..12].* = .{ 0, 0 };
    echo[10..12].* = @bitCast(c.inet_chksum(&echo, 20));
    echo[20..28].* = .{ 0, 0, 0, 0, 0xbf, 0xff, 0, 1 };
    echo[22..24].* = @bitCast(c.inet_chksum(&echo[20], 9));
    try reply4(&n.lan, &echo);
    try std.testing.expectEqual(0, n.border.translator.len);
    echo[24] = 0xc0;
    try reply4(&n.lan, &echo);
    try std.testing.expectEqual(0, n.border.translator.len);
    wire[9] = 6;
    wire[3] = 40;
    wire[10..12].* = .{ 0, 0 };
    wire[10..12].* = @bitCast(c.inet_chksum(&wire, 20));
    wire[32..34].* = .{ 0x50, 0x10 };
    try reply4(&n.lan, &wire);
    try std.testing.expectEqual(0, n.border.translator.len);
    const first = c.pbuf_alloc(c.PBUF_RAW, 17, c.PBUF_RAM) orelse return error.NoPbuf;
    const rest = c.pbuf_alloc(c.PBUF_RAW, 29, c.PBUF_RAM) orelse return error.NoPbuf;
    const src: c.ip4_addr_t = .{ .addr = @bitCast(wire[12..16].*) };
    const dst: c.ip4_addr_t = .{ .addr = @bitCast(wire[16..20].*) };
    var tcp: c.pbuf = .{ .payload = &wire[20], .len = 20, .tot_len = 20 };
    wire[36..38].* = @bitCast(c.inet_chksum_pseudo(&tcp, 6, 20, &src, &dst));
    c.pbuf_cat(first, rest);
    try std.testing.expectEqual(c.ERR_OK, c.pbuf_take(first, &wire, 46));
    _ = c.ip4_input(first, &n.lan.netif);
    try std.testing.expectEqual(40, n.border.translator.len);
}

extern fn tcp_init() void;
extern fn udp_init() void;
extern fn dns_gethostbyname(name: [*:0]const u8, addr: *c.ip_addr_t, found: ?*const fn ([*c]const u8, [*c]const c.ip_addr_t, ?*anyopaque) callconv(.c) void, context: ?*anyopaque) c.err_t;
extern fn dns_tmr() void;

test "port ownership at TCP and UDP seed boundaries" {
    init_lwip();
    defer port_seeds = &.{};
    const any = std.mem.zeroes(c.ip_addr_t);
    for ([_]u32{ 0, 0x3ffe, 0x3fff, 0x7fff, 0x8000, 0xbffe, 0xbfff, 0xc000, 0xffff, 0xffffffff }) |seed| {
        port_seeds = &.{ seed, seed };
        tcp_init();
        udp_init();
        try std.testing.expectEqual(0, port_seeds.len);
        for (1..4) |step| {
            const tcp = c.tcp_new_ip_type(c.IPADDR_TYPE_V4) orelse return error.NoPcb;
            defer _ = c.tcp_close(tcp);
            try std.testing.expectEqual(c.ERR_OK, c.tcp_bind(tcp, &any, 0));
            try std.testing.expectEqual(32768 + (seed % 16383 + step) % 16383, tcp.*.local_port);
            const udp = c.udp_new_ip_type(c.IPADDR_TYPE_V4) orelse return error.NoPcb;
            defer c.udp_remove(udp);
            try std.testing.expectEqual(c.ERR_OK, c.udp_bind(udp, &any, 0));
            try std.testing.expectEqual(32768 + (seed % 16384 + step) % 16384, udp.*.local_port);
        }
    }
}

test "port ownership for randomized DNS queries" {
    var n: Network = undefined;
    try setup(&n);
    defer teardown(&n);
    const server: c.ip_addr_t = .{ .type = c.IPADDR_TYPE_V4, .u_addr = .{ .ip4 = .{ .addr = @bitCast([4]u8{ 192, 0, 2, 9 }) } } };
    dns_setserver(0, &server);
    defer dns_setserver(0, &std.mem.zeroes(c.ip_addr_t));
    defer port_seeds = &.{};
    var addr: c.ip_addr_t = undefined;
    port_seeds = &.{ 1023, 49152, 65535, 49151 };
    try std.testing.expectEqual(c.ERR_INPROGRESS, dns_gethostbyname("ports.example.net", &addr, null, null));
    defer for (0..32) |_| dns_tmr();
    try std.testing.expectEqual(49151, c.udp_pcbs.*.local_port);
}

extern fn thread_fixture_publish_nat64(instance: *ot.otInstance) ot.otError;

test "prefix status follows the winning Thread route" {
    var n: Network = undefined;
    try setup(&n);
    defer teardown(&n);
    try attach_peer(&n);
    const scope = n.br.node.enter();
    defer scope.leave();
    try std.testing.expect(router.nat64_status(&n.border).?.local);
    {
        const peer = n.peer.node.enter();
        defer peer.leave();
        try ok(thread_fixture_publish_nat64(n.peer.node.instance));
    }
    try n.run(60 * second);
    const winner = router.nat64_status(&n.border) orelse return error.NoPrefix;
    try std.testing.expectEqual(0x20, winner.prefix.mPrefix.mFields.m8[0]);
    try std.testing.expect(!winner.local);
}

test "prefix status has no active prefix after stop" {
    var n: Network = undefined;
    try setup(&n);
    defer teardown(&n);
    try attach_peer(&n);
    const scope = n.br.node.enter();
    defer scope.leave();
    try delegate(&n, 1800);
    try delegate(&n, 1800);
    try n.run(10 * second);
    try std.testing.expect(router.delegated_omr(&n.border) != null);
    n.border.stop();
    try n.run(7 * second);
    try std.testing.expectEqual(.stopped, n.border.phase);
    try std.testing.expect(router.nat64_status(&n.border) == null);
    try std.testing.expect(router.delegated_omr(&n.border) == null);
}

var forced_draw: ?u16 = null;

export fn thread_fixture_nat64_draw(draw: u16) u16 {
    const forced = forced_draw orelse return draw;
    forced_draw = null;
    return forced;
}

fn translation_edges(protocol: u8) !void {
    var n: Network = undefined;
    try setup(&n);
    defer teardown(&n);
    try attach_peer(&n);
    defer forced_draw = null;
    const source = n.peer.omr().?;
    var prefix: ot.otIp6Prefix = undefined;
    {
        const scope = n.br.node.enter();
        defer scope.leave();
        try ok(ot.otNat64GetIp6Prefix(n.br.node.instance, &prefix));
    }
    var bytes: [60]u8 = @splat(0);
    const len: u8 = if (protocol == 6) 20 else 8;
    bytes[0] = 0x60;
    bytes[4..8].* = .{ 0, len, protocol, 64 };
    bytes[8..24].* = source;
    bytes[24..36].* = prefix.mPrefix.mFields.m8[0..12].*;
    bytes[36..40].* = .{ 192, 0, 2, 9 };
    const body = bytes[40..][0..len];
    const checksum: usize = switch (protocol) {
        6 => blk: {
            body[12..14].* = .{ 0x50, 2 };
            break :blk 16;
        },
        17 => blk: {
            body[5] = 8;
            break :blk 6;
        },
        58 => blk: {
            body[0] = 128;
            break :blk 2;
        },
        else => unreachable,
    };
    if (protocol != 58) body[2..4].* = .{ 0x12, 0x34 };
    const offset: usize = if (protocol == 58) 4 else 0;
    for ([_]u16{ 49152, 65535 }) |draw| {
        for ([_]u16{ 0, 1 }) |original| {
            // Retire the previous mapping so each packet exercises allocation.
            c.netif_set_ipaddr(&n.lan.netif, &.{ .addr = 0 });
            try n.run(second / 10);
            n.lan.ipv4();
            try n.run(second / 10);
            std.mem.writeInt(u16, body[offset..][0..2], original, .big);
            body[checksum..][0..2].* = .{ 0, 0 };
            std.mem.writeInt(u16, body[checksum..][0..2], infra.transport_checksum(source, bytes[24..40].*, body, protocol), .big);
            n.lan.translated = @splat(0);
            forced_draw = draw;
            {
                const scope = n.peer.node.enter();
                defer scope.leave();
                const peer = n.peer.node.instance;
                const msg = ot.otIp6NewMessageFromBuffer(peer, &bytes, 40 + len, null) orelse return error.NoMessage;
                try ok(ot.otIp6Send(peer, msg));
            }
            try n.run(second);
            try n.lan.arp_reply();
            try std.testing.expectEqual(null, forced_draw);
            try std.testing.expectEqual(if (protocol == 58) @as(u8, 1) else protocol, n.lan.translated[9]);
            const translated = std.mem.readInt(u16, n.lan.translated[20 + offset ..][0..2], .big);
            try std.testing.expectEqual((draw & 0xfffe) | original, translated);
        }
    }
}

test "NAT64 allocation edges UDP" {
    try translation_edges(17);
}
test "NAT64 allocation edges TCP" {
    try translation_edges(6);
}
test "NAT64 allocation edges ICMP" {
    try translation_edges(58);
}

const forwarding = @import("multicast.zig");

test "multicast_budget holds a single slot and ignores a padded reflection through 3000 ms" {
    var n: Network = undefined;
    try setup(&n);
    defer teardown(&n);
    try start_network(&n);
    const r = &n.border;
    const s = &r.services.multicast;
    r.lock_core();
    defer r.unlock_core();
    s.open = true;
    s.held[0] = site_group;
    defer s.held[0] = @splat(0);
    const p = c.pbuf_alloc(c.PBUF_RAW, 64, c.PBUF_POOL) orelse return error.NoPbuf;
    defer _ = c.pbuf_free(p);
    var wire: [64]u8 = @splat(0);
    wire[0] = 96;
    wire[5] = 8;
    wire[6] = 253;
    wire[7] = 8;
    wire[8..24].* = lan_source;
    wire[24..40].* = site_group;
    try std.testing.expectEqual(c.ERR_OK, c.pbuf_take(p, &wire, 64));
    for (0..10) |_| forwarding.forward(r, p, true);
    try std.testing.expectEqual(1, r.inbox.count);
    try std.testing.expectEqual(9, s.inbound.counts.queue);
    const copy = r.inbox.next().?.packet;
    try std.testing.expectEqual(48, copy.len);
    try std.testing.expectEqual(7, copy.bytes[7]);
    try std.testing.expectEqual(8, c.pbuf_get_at(p, 7));
    r.inbox.release();
    s.pending = false;
    wire[7] = 6;
    wire[60] = 42;
    try std.testing.expectEqual(c.ERR_OK, c.pbuf_take(p, &wire, 64));
    now_ms += 3000;
    forwarding.forward(r, p, false);
    try std.testing.expectEqual(1, s.outbound.counts.duplicate);
    now_ms += 1;
    forwarding.forward(r, p, true);
    try std.testing.expect(s.pending);
    r.inbox.release();
    s.pending = false;
}

test "wide_local_input stalls both netifs through control, fragments and option actions" {
    var n: Network = undefined;
    try setup(&n);
    defer teardown(&n);
    const r = &n.border;
    r.lock_core();
    defer r.unlock_core();
    const p = c.pbuf_alloc(c.PBUF_RAW, 72, c.PBUF_POOL) orelse return error.NoPbuf;
    defer _ = c.pbuf_free(p);
    for ([_]*c.netif{ r.backbone, &r.thread }) |netif| {
        const group = lw.address(site_group, netif);
        try std.testing.expectEqual(c.ERR_OK, lw.mld6_joingroup_netif(netif, &group));
        defer std.debug.assert(lw.mld6_leavegroup_netif(netif, &group) == c.ERR_OK);
        var wire: [72]u8 = @splat(0);
        wire[0] = 96;
        wire[5] = 32;
        wire[7] = 255;
        wire[8..24].* = lan_link;
        wire[24..40].* = site_group;
        for ([_]u8{ 2, 132, 133, 134, 135, 136, 137, 143, 129 }) |kind| {
            wire[6] = 60;
            wire[40] = 58;
            wire[48] = kind;
            try std.testing.expectEqual(c.ERR_OK, c.pbuf_take(p, &wire, 72));
            try std.testing.expectEqual(kind == 129, forwarding.local(r, p, netif, packet.Header.parse(&wire).?));
        }
        wire[6] = 44;
        wire[40] = 253;
        for (0..2) |flag| {
            wire[43] = @intCast(flag);
            try std.testing.expectEqual(c.ERR_OK, c.pbuf_take(p, &wire, 72));
            try std.testing.expectEqual(flag == 0, forwarding.local(r, p, netif, packet.Header.parse(&wire).?));
        }
        wire[6] = 60;
        wire[43] = 0;
        for ([_]u8{ 0x80, 0xc0 }) |action| {
            wire[42] = action;
            try std.testing.expectEqual(c.ERR_OK, c.pbuf_take(p, &wire, 72));
            try std.testing.expectEqual(action == 0x80, forwarding.local(r, p, netif, packet.Header.parse(&wire).?));
        }
        n.lan.refuse_unicast = true;
        wire[6] = 58;
        wire[40] = 128;
        try std.testing.expectEqual(c.ERR_OK, c.pbuf_take(p, &wire, 72));
        try std.testing.expect(!forwarding.local(r, p, netif, packet.Header.parse(&wire).?));
        n.lan.refuse_unicast = false;
    }
}

fn primary_network(n: *Network) !void {
    try start_network(n);
    // A child waits up to 120 s before it becomes a router and may register.
    for (0..130) |_| {
        if (n.border.services.multicast.open) break;
        try n.run(second);
    }
    try n.run(5 * second);
    try std.testing.expect(n.border.services.multicast.open);
}

test "multicast_membership fills, refreshes and expires with an independent application join" {
    var n: Network = undefined;
    try setup(&n);
    defer teardown(&n);
    try primary_network(&n);
    const br = n.br.node.instance;
    const addr = lw.address(site_group, &n.lan.netif);
    try std.testing.expectEqual(c.ERR_OK, lw.mld6_joingroup_netif(&n.lan.netif, &addr));
    {
        const scope = n.br.node.enter();
        defer scope.leave();
        var g: ot.otIp6Address = .{ .mFields = .{ .m8 = site_group } };
        for (0..75) |i| {
            g.mFields.m8[14] = @intCast(i);
            try ok(ot.otBackboneRouterMulticastListenerAdd(br, &g, 300));
        }
        g.mFields.m8[14] = 75;
        try std.testing.expectEqual(@as(ot.otError, ot.OT_ERROR_NO_BUFS), ot.otBackboneRouterMulticastListenerAdd(br, &g, 300));
        g.mFields.m8[14] = 0;
        try ok(ot.otBackboneRouterMulticastListenerAdd(br, &g, 2));
        try n.border.process();
    }
    try std.testing.expectEqual(75, n.border.services.multicast.listeners);
    try n.run(4 * second);
    try std.testing.expectEqual(74, n.border.services.multicast.listeners);
    var second_group = site_group;
    second_group[14] = 1;
    const other = lw.address(second_group, &n.lan.netif);
    try std.testing.expectEqual(c.ERR_OK, lw.mld6_joingroup_netif(&n.lan.netif, &other));
    try std.testing.expectEqual(c.ERR_OK, lw.mld6_leavegroup_netif(&n.lan.netif, &other));
    try std.testing.expect(mld6_lookfor_group(&n.lan.netif, &other) != null);
    {
        const scope = n.br.node.enter();
        defer scope.leave();
        ot.otBackboneRouterMulticastListenerClear(br);
        try n.border.process();
    }
    try std.testing.expect(mld6_lookfor_group(&n.lan.netif, &other) == null);
    try std.testing.expectEqual(c.ERR_OK, lw.mld6_leavegroup_netif(&n.lan.netif, &addr));
    try std.testing.expect(c.ERR_OK != lw.mld6_leavegroup_netif(&n.lan.netif, &addr));
}

test "multicast_handoff rejects expiry and re-add, then accepts a fresh packet" {
    var n: Network = undefined;
    try setup(&n);
    defer teardown(&n);
    try primary_network(&n);
    const r = &n.border;
    const scope = n.br.node.enter();
    defer scope.leave();
    const g: ot.otIp6Address = .{ .mFields = .{ .m8 = site_group } };
    try ok(ot.otBackboneRouterMulticastListenerAdd(r.instance, &g, 300));
    try r.process();
    try n.lan.udp(lan_source, site_group, 1234, 4321, "first");
    try std.testing.expect(r.services.multicast.pending);
    ot.otBackboneRouterMulticastListenerClear(r.instance);
    try ok(ot.otBackboneRouterMulticastListenerAdd(r.instance, &g, 300));
    try r.process();
    try std.testing.expectEqual(1, r.services.multicast.inbound.counts.phase);
    try n.lan.udp(lan_source, site_group, 1234, 4321, "second");
    try r.process();
    try std.testing.expectEqual(1, r.services.multicast.inbound.counts.forwarded);
}

test "multicast service_destination and service_fairness with a stalled owner" {
    var n: Network = undefined;
    try setup(&n);
    defer teardown(&n);
    try primary_network(&n);
    const scope = n.br.node.enter();
    defer scope.leave();
    const r = &n.border;
    const br = r.instance;
    var sockets: [2]ot.otUdpSocket = undefined;
    var calls: [2]usize = @splat(0);
    for (&sockets, 0..) |*sock, i| {
        try ok(ot.otUdpOpen(br, sock, count_udp, &calls[i]));
        var local = std.mem.zeroes(ot.otSockAddr);
        local.mPort = @intCast(18800 + i);
        try ok(ot.otUdpBind(br, sock, &local, ot.OT_NETIF_BACKBONE));
    }
    defer for (&sockets) |*sock| ok(ot.otUdpClose(br, sock)) catch unreachable;
    const g: ot.otIp6Address = .{ .mFields = .{ .m8 = site_group } };
    try ok(ot.otBackboneRouterMulticastListenerAdd(br, &g, 300));
    try r.process();
    const services = &r.services;
    const initial = pool_used();
    for ([_]u16{ 18800, 18801, 61631, 5353, 53, 546, 9999 }) |port| try n.lan.udp(lan_link, site_group, 547, port, "not subscribed");
    try std.testing.expect(services.count == 0);
    try std.testing.expectEqual(initial, pool_used());
    for (0..2) |_| try ok(ot.otPlatUdpJoinMulticastGroup(&sockets[0], ot.OT_NETIF_BACKBONE, &g));
    try n.lan.udp(lan_link, site_group, 1234, 18800, "joined");
    try std.testing.expectEqual(255, services.entries[services.head].info.mHopLimit);
    for (0..2) |_| try ok(ot.otPlatUdpLeaveMulticastGroup(&sockets[0], ot.OT_NETIF_BACKBONE, &g));
    services.drain(r);
    try std.testing.expectEqual(0, calls[0]);
    try ok(ot.otPlatUdpJoinMulticastGroup(&sockets[0], ot.OT_NETIF_BACKBONE, &g));
    for ([_]usize{ 5, 300, 1232 }, [_]usize{ 10, 10, 3 }) |len, admitted| {
        const bytes: [1232]u8 = @splat(0);
        for (0..4) |_| {
            calls = @splat(0);
            for (0..12) |i| try n.lan.udp(lan_link, if (i % 2 == 0) site_group else r.link_local().?, 1234, 18800, bytes[0..len]);
            try n.lan.udp(lan_link, r.link_local().?, 1234, 18801, &bytes);
            try n.lan.udp(lan_link, site_group, 1234, 18800, bytes[0..len]);
            services.drain(r);
            try std.testing.expectEqual([2]usize{ admitted, 1 }, calls);
        }
    }
}

test "multicast wide_nd_admission rejects valid checksums behind options and wrong groups" {
    var n: Network = undefined;
    try setup(&n);
    defer teardown(&n);
    try primary_network(&n);
    const r = &n.border;
    const g: ot.otIp6Address = .{ .mFields = .{ .m8 = site_group } };
    const scope = n.br.node.enter();
    defer scope.leave();
    try ok(ot.otBackboneRouterMulticastListenerAdd(r.instance, &g, 300));
    try r.process();
    const initial = pool_used();
    const nodes: Address = .{ 255, 2 } ++ @as([13]u8, @splat(0)) ++ .{1};
    for ([_]u8{ 133, 134, 136 }) |kind| {
        const correct = if (kind == 133) infra.all_routers else nodes;
        const wrong = if (kind == 133) nodes else infra.all_routers;
        for ([_]Address{ site_group, wrong, correct, r.link_local().? }, 0..) |dest, index| {
            var payload: [32]u8 = @splat(0);
            payload[0] = 58;
            payload[8] = kind;
            std.mem.writeInt(u16, payload[10..12], infra.checksum(lan_link, dest, payload[8..]), .big);
            for (0..4) |_| {
                try n.lan.inject(lan_link, dest, 58, 255, payload[8..]);
                try n.lan.inject(lan_link, dest, 60, 255, &payload);
            }
            try std.testing.expectEqual(if (index < 2) @as(usize, 0) else 4, r.inbox.count);
            while (r.inbox.count != 0) r.inbox.release();
        }
    }
    try std.testing.expectEqual(initial, pool_used());
}

test "multicast_scope multicast_chain posix_multicast filters visible control and preserves opaque data" {
    var n: Network = undefined;
    try setup(&n);
    defer teardown(&n);
    try primary_network(&n);
    const r = &n.border;
    const scope = n.br.node.enter();
    defer scope.leave();
    const g: ot.otIp6Address = .{ .mFields = .{ .m8 = site_group } };
    try ok(ot.otBackboneRouterMulticastListenerAdd(r.instance, &g, 300));
    try r.process();
    var segment: [16]u8 = @splat(0);
    segment[0] = 17;
    for ([_]usize{ 8, 10 }) |off| {
        std.mem.writeInt(u16, segment[off..][0..2], 5353, .big);
        try n.lan.inject(lan_source, site_group, 60, 64, &segment);
        @memset(segment[off..][0..2], 0);
    }
    segment[0] = 58;
    segment[8] = 135;
    try n.lan.inject(lan_source, site_group, 60, 64, &segment);
    segment[0] = 253;
    segment[1] = 2;
    try n.lan.inject(lan_source, site_group, 60, 64, &segment);
    segment[1] = 0;
    try n.lan.inject(lan_source, site_group, 60, 1, &segment);
    try n.lan.inject(lan_link, site_group, 60, 64, &segment);
    try std.testing.expect(!r.services.multicast.pending);
    try n.lan.inject(lan_source, site_group, 60, 2, &segment);
    const copy = r.inbox.next().?.packet;
    try std.testing.expectEqual(1, copy.bytes[7]);
    try std.testing.expectEqualSlices(u8, &segment, copy.bytes[40..copy.len]);
}

test "multicast tmf_repeat reserves one binding and one join with all application slots occupied" {
    var n: Network = undefined;
    try setup(&n);
    defer teardown(&n);
    try primary_network(&n);
    const r = &n.border;
    const scope = n.br.node.enter();
    defer scope.leave();
    const services = &r.services;
    var apps: [4]ot.otUdpSocket = undefined;
    var g: ot.otIp6Address = .{ .mFields = .{ .m8 = site_group } };
    for (&apps, 0..) |*sock, i| {
        try ok(ot.otUdpOpen(r.instance, sock, null, null));
        var local = std.mem.zeroes(ot.otSockAddr);
        local.mPort = @intCast(17400 + i);
        try ok(ot.otUdpBind(r.instance, sock, &local, ot.OT_NETIF_BACKBONE));
        g.mFields.m8[14] = @intCast(i);
        try ok(ot.otPlatUdpJoinMulticastGroup(sock, ot.OT_NETIF_BACKBONE, &g));
    }
    defer for (&apps) |*sock| ok(ot.otUdpClose(r.instance, sock)) catch unreachable;
    const sock = services.udp[4].socket.?;
    const ip = services.groups[4].?.address;
    g.mFields.m8 = lw.bytes(&ip);
    const used = &c.lwip_stats.memp[c.MEMP_MLD6_GROUP].*.used;
    const initial = used.*;
    const reports = c.lwip_stats.mld6.tx_report;
    for (0..3) |_| try ok(ot.otPlatUdpJoinMulticastGroup(sock, ot.OT_NETIF_BACKBONE, &g));
    try std.testing.expectEqual(reports, c.lwip_stats.mld6.tx_report);
    try std.testing.expectEqual(initial, used.*);
    for (0..2) |_| try ok(ot.otPlatUdpLeaveMulticastGroup(sock, ot.OT_NETIF_BACKBONE, &g));
    try std.testing.expectEqual(initial - 1, used.*);
    try ok(ot.otPlatUdpJoinMulticastGroup(sock, ot.OT_NETIF_BACKBONE, &g));
    try std.testing.expect(services.tmf_ready());
}

test "multicast short link loss and stop revoke queued packets" {
    var n: Network = undefined;
    try setup(&n);
    defer teardown(&n);
    try attach_peer(&n);
    const r = &n.border;
    const scope = n.br.node.enter();
    defer scope.leave();
    try std.testing.expect(r.services.multicast.open);
    try n.lan.udp(lan_source, site_group, 1234, 4321, "unknown");
    try std.testing.expect(!r.services.multicast.pending);
    try ok(ot.otBackboneRouterMulticastListenerAdd(r.instance, &.{ .mFields = .{ .m8 = site_group } }, 300));
    try r.process();
    try n.lan.udp(lan_source, site_group, 1234, 4321, "pending");
    try std.testing.expect(r.services.multicast.pending);
    c.netif_set_link_down(r.backbone);
    c.netif_set_link_up(r.backbone);
    try r.process();
    try std.testing.expect(!r.services.multicast.pending);
    try std.testing.expectEqual(0, r.services.multicast.inbound.counts.forwarded);
    try n.lan.udp(lan_source, site_group, 1234, 4321, "pending");
    try std.testing.expectEqual(1, r.services.multicast.inbound.counts.duplicate);
    try n.lan.udp(lan_source, site_group, 1234, 4321, "current");
    try std.testing.expect(r.services.multicast.pending);
    r.stop();
    try std.testing.expect(!r.services.multicast.open);
    try r.process();
    try std.testing.expectEqual(0, r.services.multicast.inbound.counts.forwarded);
}

test "multicast MLR delivers LAN UDP to a subscribing Thread peer" {
    var n: Network = undefined;
    try setup(&n);
    defer teardown(&n);
    try attach_peer(&n);
    const peer = n.peer.node.instance;
    var socket: ot.otUdpSocket = undefined;
    var calls: usize = 0;
    {
        const scope = n.peer.node.enter();
        defer scope.leave();
        try ok(ot.otUdpOpen(peer, &socket, count_udp, &calls));
        var local = std.mem.zeroes(ot.otSockAddr);
        local.mPort = 15400;
        try ok(ot.otUdpBind(peer, &socket, &local, ot.OT_NETIF_THREAD_INTERNAL));
        try ok(ot.otIp6SubscribeMulticastAddress(peer, &.{ .mFields = .{ .m8 = site_group } }));
    }
    defer {
        const scope = n.peer.node.enter();
        defer scope.leave();
        ok(ot.otUdpClose(peer, &socket)) catch unreachable;
    }
    try n.run(60 * second);
    if (!@import("test_options").registration) {
        try std.testing.expectEqual(0, n.border.services.multicast.listeners);
        return;
    }
    try std.testing.expect(n.border.services.multicast.listeners > 0);
    try n.lan.udp(lan_source, site_group, 15100, 15400, "one");
    try n.run(second);
    try std.testing.expectEqual(1, calls);
    try n.lan.udp(lan_source, site_group, 15100, 15400, "one");
    try n.run(second);
    try std.testing.expectEqual(1, calls);
}

test "multicast MLD exhausted pool retries" {
    var n: Network = undefined;
    try setup(&n);
    defer teardown(&n);
    try primary_network(&n);
    const scope = n.br.node.enter();
    defer scope.leave();
    const r = &n.border;
    const m = &r.services.multicast;
    const faults = m.faults;
    try ok(ot.otBackboneRouterMulticastListenerAdd(r.instance, &.{ .mFields = .{ .m8 = site_group } }, 300));
    {
        var held: [c.MEMP_NUM_MLD6_GROUP]?*anyopaque = @splat(null);
        for (&held) |*slot| slot.* = c.memp_malloc(c.MEMP_MLD6_GROUP);
        defer for (held) |slot| if (slot) |p| {
            c.memp_free(c.MEMP_MLD6_GROUP, p);
        };
        try r.process();
        try std.testing.expectEqual(faults + 1, m.faults);
        now_ms += 249;
        for (0..10) |_| try r.process();
        try std.testing.expectEqual(faults + 1, m.faults);
        try n.lan.udp(lan_source, site_group, 4000, 4001, "missing");
        try std.testing.expect(!m.pending);
    }
    try r.process();
    try std.testing.expect(mld6_lookfor_group(r.backbone, &lw.address(site_group, r.backbone)) == null);
    now_ms += 1;
    try r.process();
    try n.lan.udp(lan_source, site_group, 4000, 4001, "joined");
    try std.testing.expect(m.pending);
}

test "multicast shared rate and MTU with split extension headers and stalled consumer" {
    var n: Network = undefined;
    try setup(&n);
    defer teardown(&n);
    try primary_network(&n);
    const scope = n.br.node.enter();
    defer scope.leave();
    const r = &n.border;
    var other = site_group;
    other[1] = 4;
    for ([_]Address{ site_group, other }) |g| try ok(ot.otBackboneRouterMulticastListenerAdd(r.instance, &.{ .mFields = .{ .m8 = g } }, 300));
    try r.process();
    var payload: [1241]u8 = @splat(0);
    payload[0] = 253;
    payload[1] = 32;
    try n.lan.inject(lan_source, site_group, 60, 8, &payload);
    try std.testing.expect(!r.services.multicast.pending);
    try n.lan.inject(lan_source, site_group, 60, 8, payload[0..1240]);
    try std.testing.expectEqual(1280, r.inbox.next().?.packet.len);
    try r.process();
    try n.lan.inject(lan_source, other, 253, 8, "x");
    try std.testing.expect(!r.services.multicast.pending);
    now_ms += 499;
    try n.lan.inject(lan_source, other, 253, 8, "x");
    try std.testing.expect(!r.services.multicast.pending);
    now_ms += 1;
    try n.lan.inject(lan_source, other, 253, 8, "x");
    try std.testing.expect(r.services.multicast.pending);
    try std.testing.expectEqual(2, r.services.multicast.inbound.counts.rate);
}

test "multicast_two_routers competing backbone router demotes and restores the local primary" {
    var n: Network = undefined;
    try setup(&n);
    defer teardown(&n);
    // The leader wins a BBR tie. Form the partition on the competitor.
    var dataset: abi.OperationalDataset = undefined;
    {
        const scope = n.br.node.enter();
        defer scope.leave();
        try ok(abi.otDatasetGetActive(n.br.node.instance, &dataset));
    }
    {
        const scope = n.peer.node.enter();
        defer scope.leave();
        const peer = n.peer.node.instance;
        try ok(abi.otDatasetSetActive(peer, &dataset));
        try ok(ot.otIp6SetEnabled(peer, true));
        try ok(ot.otThreadSetEnabled(peer, true));
    }
    try n.run(35 * second);
    try primary_network(&n);
    const r = &n.border;
    try std.testing.expect(r.services.multicast.open);
    {
        const scope = n.br.node.enter();
        defer scope.leave();
        try ok(ot.otBackboneRouterMulticastListenerAdd(r.instance, &.{ .mFields = .{ .m8 = site_group } }, 300));
        try r.process();
        const reports = c.lwip_stats.mld6.tx_report;
        try r.process();
        try std.testing.expectEqual(reports, c.lwip_stats.mld6.tx_report);
    }
    {
        const scope = n.peer.node.enter();
        defer scope.leave();
        ot.otBackboneRouterSetEnabled(n.peer.node.instance, true);
        try ok(ot.otBackboneRouterRegister(n.peer.node.instance));
    }
    try n.lan.udp(lan_source, site_group, 5000, 5001, "before demotion");
    try std.testing.expect(r.services.multicast.pending);
    n.pause_router = true;
    defer n.pause_router = false;
    try n.run(30 * second);
    n.pause_router = false;
    try n.process_at(now_ms);
    try std.testing.expectEqual(0, r.services.multicast.inbound.counts.forwarded);
    try std.testing.expect(!r.services.multicast.open);
    try n.lan.udp(lan_source, site_group, 5000, 5001, "secondary");
    try std.testing.expect(!r.services.multicast.pending);
    {
        const scope = n.peer.node.enter();
        defer scope.leave();
        ot.otBackboneRouterSetEnabled(n.peer.node.instance, false);
    }
    try n.run(60 * second);
    try std.testing.expect(r.services.multicast.open);
    try n.lan.udp(lan_source, site_group, 5000, 5001, "primary");
    try std.testing.expect(r.services.multicast.pending);
}

test "multicast stalled echo and option replies share credits across both inputs" {
    var n: Network = undefined;
    try setup(&n);
    defer teardown(&n);
    const r = &n.border;
    r.lock_core();
    defer r.unlock_core();
    const p = c.pbuf_alloc(c.PBUF_RAW, 56, c.PBUF_POOL) orelse return error.NoPbuf;
    defer _ = c.pbuf_free(p);
    var wire: [56]u8 = @splat(0);
    wire[0] = 96;
    wire[5..8].* = .{ 16, 58, 8 };
    wire[8..24].* = lan_source;
    wire[24..40].* = site_group;
    wire[40] = 128;
    try std.testing.expectEqual(c.ERR_OK, c.pbuf_take(p, &wire, 56));
    const inputs = [_]*c.netif{ r.backbone, &r.thread };
    for (inputs) |netif| {
        try std.testing.expect(!forwarding.local(r, p, netif, packet.Header.parse(&wire).?));
        try std.testing.expectEqual(c.ERR_OK, lw.mld6_joingroup_netif(netif, &lw.address(site_group, netif)));
    }
    defer for (inputs) |netif| {
        std.debug.assert(lw.mld6_leavegroup_netif(netif, &lw.address(site_group, netif)) == c.ERR_OK);
    };
    r.inbox.commit();
    try std.testing.expect(!forwarding.local(r, p, &r.thread, packet.Header.parse(&wire).?));
    r.inbox.release();
    for (0..6) |i| {
        if (i == 2) {
            wire[6] = 60;
            wire[40] = 253;
            wire[42] = 0x80;
            try std.testing.expectEqual(c.ERR_OK, c.pbuf_take(p, &wire, 56));
        }
        try std.testing.expectEqual(i < 4, forwarding.local(r, p, inputs[i % 2], packet.Header.parse(&wire).?));
    }
    now_ms += 250;
    try std.testing.expect(forwarding.local(r, p, r.backbone, packet.Header.parse(&wire).?));
}

test "multicast stalled TCP and unknown protocols leave the pool and routing inbox free" {
    var n: Network = undefined;
    try setup(&n);
    defer teardown(&n);
    try primary_network(&n);
    const r = &n.border;
    const group = lw.address(site_group, r.backbone);
    try std.testing.expectEqual(c.ERR_OK, lw.mld6_joingroup_netif(r.backbone, &group));
    defer std.debug.assert(lw.mld6_leavegroup_netif(r.backbone, &group) == c.ERR_OK);
    const initial = pool_used();
    const filtered = r.services.multicast.inbound.counts.filter;
    const before = n.lan.syn_ack;
    for (0..16) |_| {
        try n.lan.inject(lan_source, site_group, 6, 64, &@as([20]u8, @splat(0)));
        try n.lan.inject(lan_source, site_group, 253, 64, "opaque");
        try n.lan.udp(lan_source, site_group, 18800, 18801, "unmatched");
    }
    try std.testing.expectEqual(before, n.lan.syn_ack);
    try std.testing.expectEqual(0, r.inbox.count);
    try std.testing.expectEqual(initial, pool_used());
    try std.testing.expectEqual(filtered + 48, r.services.multicast.inbound.counts.filter);
}

test "multicast TMF collision rolls back startup and restart discards listeners" {
    var n: Network = undefined;
    try setup(&n);
    defer teardown(&n);
    const r = &n.border;
    {
        const blocker = c.udp_new_ip_type(c.IPADDR_TYPE_V6);
        if (blocker == null) return error.NoUdpPcb;
        defer c.udp_remove(blocker);
        const any = lw.ip6_as_ip(lw.address(@splat(0), r.backbone));
        try std.testing.expectEqual(c.ERR_OK, c.udp_bind(blocker, &any, 61631));
        const used = c.lwip_stats.memp[c.MEMP_UDP_PCB].*.used;
        try std.testing.expectError(error.Port61631InUse, start_network(&n));
        try std.testing.expectEqual(used, c.lwip_stats.memp[c.MEMP_UDP_PCB].*.used);
    }
    try start_network(&n);
    try n.run(2 * second);
    try std.testing.expect(r.services.tmf_ready());
    try n.run(58 * second);
    try std.testing.expect(r.services.multicast.open);
    {
        const scope = n.br.node.enter();
        defer scope.leave();
        try ok(ot.otBackboneRouterMulticastListenerAdd(r.instance, &.{ .mFields = .{ .m8 = site_group } }, 300));
        try r.process();
    }
    try std.testing.expectEqual(1, r.services.multicast.listeners);
    r.stop();
    try n.run(7 * second);
    try std.testing.expectEqual(0, r.services.multicast.listeners);
    try primary_network(&n);
    try n.lan.udp(lan_source, site_group, 1234, 4321, "old");
    try std.testing.expect(!r.services.multicast.pending);
}

test "multicast queued detach and exact ten-second reset invalidate the handoff" {
    for ([_]bool{ false, true }) |detach| {
        var n: Network = undefined;
        try setup(&n);
        defer teardown(&n);
        try primary_network(&n);
        const r = &n.border;
        const scope = n.br.node.enter();
        defer scope.leave();
        try ok(ot.otBackboneRouterMulticastListenerAdd(r.instance, &.{ .mFields = .{ .m8 = site_group } }, 300));
        try r.process();
        const m = &r.services.multicast;
        const phase = m.inbound.counts.phase;
        try n.lan.udp(lan_source, site_group, 1234, 4321, "stale");
        try std.testing.expect(m.pending);
        if (detach) {
            try ok(ot.otThreadSetEnabled(r.instance, false));
        } else {
            const epoch = r.backbone_record.epoch;
            c.netif_set_link_down(r.backbone);
            now_ms += 10000;
            c.netif_set_link_up(r.backbone);
            try std.testing.expectEqual(epoch + 1, r.backbone_record.epoch);
        }
        try r.process();
        try std.testing.expect(!m.pending);
        try std.testing.expectEqual(phase + 1, m.inbound.counts.phase);
        try std.testing.expectEqual(0, m.inbound.counts.forwarded);
        if (detach) try ok(ot.otThreadSetEnabled(r.instance, true));
    }
}

test "multicast early drops charge only their direction and cause" {
    var n: Network = undefined;
    try setup(&n);
    defer teardown(&n);
    try primary_network(&n);
    const r = &n.border;
    const m = &r.services.multicast;
    var expected = m.inbound.counts;
    const outbound = m.outbound.counts;
    const initial = pool_used();
    try n.lan.udp(n.br.mesh_local(), site_group, 1234, 4321, "spoof");
    expected.filter +%= 1;
    try std.testing.expectEqualDeep(expected, m.inbound.counts);
    c.netif_set_link_down(r.backbone);
    try n.lan.udp(lan_source, site_group, 1234, 4321, "closed");
    expected.phase +%= 1;
    try std.testing.expectEqualDeep(expected, m.inbound.counts);
    try std.testing.expectEqualDeep(outbound, m.outbound.counts);
    try std.testing.expectEqual(initial, pool_used());
    c.netif_set_link_up(r.backbone);
}

test "multicast TMF retries a failed physical join without stale references" {
    var n: Network = undefined;
    try setup(&n);
    defer teardown(&n);
    try primary_network(&n);
    const r = &n.border;
    const scope = n.br.node.enter();
    defer scope.leave();
    const svc = &r.services;
    const old = svc.groups[4].?.address;
    // Keep the original MLD slot occupied while OT replaces its own join.
    try std.testing.expectEqual(c.ERR_OK, lw.mld6_joingroup_netif(r.backbone, &old));
    defer std.debug.assert(lw.mld6_leavegroup_netif(r.backbone, &old) == c.ERR_OK);
    const original = ot.otThreadGetMeshLocalPrefix(r.instance).*;
    var prefix = original;
    prefix.m8[6] ^= 1;
    try ok(ot.otThreadSetEnabled(r.instance, false));
    {
        var held: [c.MEMP_NUM_MLD6_GROUP]?*anyopaque = @splat(null);
        for (&held) |*slot| slot.* = c.memp_malloc(c.MEMP_MLD6_GROUP);
        defer for (held) |slot| if (slot) |p| {
            c.memp_free(c.MEMP_MLD6_GROUP, p);
        };
        try ok(ot.otThreadSetMeshLocalPrefix(r.instance, &prefix));
        try r.process();
        try std.testing.expect(!svc.tmf_ready() and !svc.multicast.open);
    }
    now_ms += 250;
    try r.process();
    try r.process();
    try std.testing.expect(svc.tmf_ready());
    try std.testing.expectEqualSlices(u8, &prefix.m8, lw.bytes(&svc.groups[4].?.address)[4..12]);
    try ok(ot.otThreadSetMeshLocalPrefix(r.instance, &original));
    try ok(ot.otThreadSetEnabled(r.instance, true));
}

extern fn netif_loop_output(netif: *c.netif, p: *c.pbuf) c.err_t;

test "multicast Ethernet and netif loopback reflect one LAN packet over MPL without recrossing" {
    var n: Network = undefined;
    try setup(&n);
    defer teardown(&n);
    try attach_peer(&n);
    const r = &n.border;
    {
        const scope = n.br.node.enter();
        defer scope.leave();
        try ok(ot.otIp6SubscribeMulticastAddress(r.instance, &.{ .mFields = .{ .m8 = site_group } }));
        try ok(ot.otBackboneRouterMulticastListenerAdd(r.instance, &.{ .mFields = .{ .m8 = site_group } }, 300));
    }
    try n.run(second);
    const m = &r.services.multicast;
    const pool = pool_used();
    var bytes: [80]u8 = undefined;
    const frame = ethernet_udp(true, site_group, 16509, "Z", &bytes);
    frame[0..6].* = .{ 0x33, 0x33, 0, 0, 0, 0xed };
    const ip = frame[14..];
    ip[8..24].* = lan_source;
    ip[40..42].* = .{ 0x40, 0x7c };
    ip[46..48].* = .{ 0, 0 };
    std.mem.writeInt(u16, ip[46..48], infra.transport_checksum(lan_source, site_group, ip[40..], 17), .big);
    var station: Station = .{};
    try station.submit(frame);
    try station.drain(r.backbone);
    try std.testing.expect(m.pending);
    try n.run(200_000);
    try std.testing.expectEqual(1, m.inbound.counts.forwarded);
    ip[7] = 63;
    const duplicates = m.inbound.counts.duplicate;
    try station.submit(frame);
    try station.drain(r.backbone);
    try std.testing.expectEqual(duplicates + 1, m.inbound.counts.duplicate);
    const filters = m.inbound.counts.filter;
    {
        const p = c.pbuf_alloc(c.PBUF_RAW, @intCast(ip.len), c.PBUF_POOL) orelse return error.NoPbuf;
        defer _ = c.pbuf_free(p);
        try std.testing.expectEqual(c.ERR_OK, c.pbuf_take(p, ip.ptr, @intCast(ip.len)));
        try std.testing.expectEqual(c.ERR_OK, netif_loop_output(r.backbone, p));
        c.netif_poll_all();
    }
    try std.testing.expectEqual(filters + 1, m.inbound.counts.filter);
    const reflected = m.outbound.counts.duplicate;
    {
        const scope = n.peer.node.enter();
        defer scope.leave();
        const peer = n.peer.node.instance;
        const msg = ot.otIp6NewMessageFromBuffer(peer, ip.ptr, @intCast(ip.len), null) orelse return error.NoMessage;
        try ok(ot.otIp6Send(peer, msg));
    }
    try n.run(second);
    try std.testing.expectEqual(reflected + 1, m.outbound.counts.duplicate);
    try std.testing.expectEqual(0, n.lan.site_frames);
    try std.testing.expect(!m.pending);
    try std.testing.expectEqual(pool, pool_used());
}

test "multicast Thread receive pool exhaustion counts each outbound buffer refusal once" {
    var n: Network = undefined;
    try setup(&n);
    defer teardown(&n);
    try attach_peer(&n);
    {
        const scope = n.br.node.enter();
        defer scope.leave();
        try ok(ot.otIp6SubscribeMulticastAddress(n.border.instance, &.{ .mFields = .{ .m8 = site_group } }));
    }
    try n.run(second);
    const before = pool_used();
    const counts = &n.border.services.multicast.outbound.counts;
    var expected = counts.*;
    const start = expected.buffer;
    {
        var held: [c.PBUF_POOL_SIZE][*c]c.pbuf = @splat(null);
        for (&held) |*slot| slot.* = c.pbuf_alloc(c.PBUF_RAW, 1, c.PBUF_POOL);
        defer for (held) |p| {
            if (p != null) _ = c.pbuf_free(p);
        };
        var bytes: [49]u8 = @splat(0);
        bytes[0] = 96;
        bytes[5..8].* = .{ 9, 17, 64 };
        bytes[8..24].* = n.peer.omr().?;
        bytes[24..40].* = site_group;
        bytes[40..46].* = .{ 64, 124, 64, 125, 0, 9 };
        std.mem.writeInt(u16, bytes[46..48], infra.transport_checksum(bytes[8..24].*, site_group, bytes[40..], 17), .big);
        {
            const scope = n.peer.node.enter();
            defer scope.leave();
            const peer = n.peer.node.instance;
            const msg = ot.otIp6NewMessageFromBuffer(peer, &bytes, bytes.len, null) orelse return error.NoMessage;
            try ok(ot.otIp6Send(peer, msg));
        }
        const refused = n.border.drops.no_buffer;
        try n.run(300_000);
        // OpenThread may send a multicast of its own meanwhile. Count each once.
        expected.buffer = counts.buffer;
        try std.testing.expectEqualDeep(expected, counts.*);
        try std.testing.expect(counts.buffer != start and counts.buffer - start <= n.border.drops.no_buffer - refused);
    }
    try std.testing.expectEqual(before, pool_used());
}

// Drive the same hook as ethernet_input and the private Thread receive chain.
// Keep the owner stalled, and check the pool after every transfer of ownership.
fn local_wire(netif: *c.netif, proto: u8, hop: u8, payload: []const u8) !void {
    try local_wire_to(netif, site_group, proto, hop, payload);
}

fn local_wire_to(netif: *c.netif, destination: Address, proto: u8, hop: u8, payload: []const u8) !void {
    const before = pool_used();
    var wire: [80]u8 = @splat(0);
    wire[0] = 96;
    wire[5..8].* = .{ @intCast(payload.len), proto, hop };
    wire[8..24].* = lan_link;
    wire[24..40].* = destination;
    @memcpy(wire[40..][0..payload.len], payload);
    const len: u16 = @intCast(40 + payload.len);
    const p = c.pbuf_alloc(c.PBUF_RAW, len, c.PBUF_POOL) orelse return error.NoPbuf;
    p.*.flags |= c.PBUF_FLAG_LLMCAST;
    try std.testing.expectEqual(c.ERR_OK, c.pbuf_take(p, &wire, len));
    try std.testing.expectEqual(c.ERR_OK, c.ip6_input(p, netif));
    try std.testing.expectEqual(before, pool_used());
}

test "multicast local input hook owns discarded chains and gates synchronous replies on both netifs" {
    var n: Network = undefined;
    try setup(&n);
    defer teardown(&n);
    try primary_network(&n);
    const r = &n.border;
    for ([_]*c.netif{ r.backbone, &r.thread }) |netif| {
        const group = lw.address(site_group, netif);
        try std.testing.expectEqual(c.ERR_OK, lw.mld6_joingroup_netif(netif, &group));
        defer std.debug.assert(lw.mld6_leavegroup_netif(netif, &group) == c.ERR_OK);
        var echo: [16]u8 = @splat(0);
        echo[0] = 58;
        echo[8] = 128;
        std.mem.writeInt(u16, echo[10..12], infra.checksum(lan_link, site_group, echo[8..]), .big);
        const rx = c.lwip_stats.icmp6.recv;
        const tx = c.lwip_stats.icmp6.xmit;
        n.lan.refuse_unicast = true;
        for (0..6) |_| try local_wire(netif, 58, 8, echo[8..]);
        now_ms += 1000;
        try local_wire(netif, 60, 8, &.{ 253, 0, 0x80, 0, 0, 0, 0, 0 });
        try local_wire(netif, 60, 8, &.{ 253, 0, 0xc0, 0, 0, 0, 0, 0 });
        try local_wire(netif, 60, 8, &.{ 253, 1, 0, 0, 0, 0, 0, 0 });
        try local_wire(netif, 43, 8, &.{ 253, 0, 0, 1, 0, 0, 0, 0 });
        n.lan.refuse_unicast = false;
        echo[3] = 1;
        try local_wire(netif, 44, 8, &echo);
        try std.testing.expectEqual(rx, c.lwip_stats.icmp6.recv);
        try std.testing.expectEqual(tx, c.lwip_stats.icmp6.xmit);
        try std.testing.expectEqual(0, r.inbox.count);
        echo[3] = 0;
        now_ms += 1000;
        try local_wire(netif, 44, 8, &echo);
        try std.testing.expectEqual(rx + 1, c.lwip_stats.icmp6.recv);
        try std.testing.expect(c.lwip_stats.icmp6.xmit > tx);
        if (netif == &r.thread) {
            try std.testing.expectEqual(1, r.inbox.count);
            try local_wire(netif, 58, 8, echo[8..]);
            try std.testing.expectEqual(1, r.inbox.count);
            r.inbox.release();
        }
    }
}

// lwIP 2.2.1 lwip/mld6.h, through the report timer.
const MldTimer = extern struct { next: ?*anyopaque, address: c.ip6_addr_t, last: u8, state: u8, timer: u16 };
extern fn mld6_lookfor_group(n: *c.netif, g: *const c.ip6_addr_t) ?*MldTimer;

test "multicast stalled local admission matrix through both input hooks" {
    var n: Network = undefined;
    try setup(&n);
    defer teardown(&n);
    try primary_network(&n);
    const r = &n.border;
    const scope = n.br.node.enter();
    defer scope.leave();
    var sock: ot.otUdpSocket = undefined;
    var calls: usize = 0;
    try ok(ot.otUdpOpen(r.instance, &sock, count_udp, &calls));
    defer ok(ot.otUdpClose(r.instance, &sock)) catch unreachable;
    var local = std.mem.zeroes(ot.otSockAddr);
    local.mPort = 18800;
    try ok(ot.otUdpBind(r.instance, &sock, &local, ot.OT_NETIF_BACKBONE));
    try ok(ot.otPlatUdpJoinMulticastGroup(&sock, ot.OT_NETIF_BACKBONE, &.{ .mFields = .{ .m8 = site_group } }));
    const nodes: Address = .{ 255, 2 } ++ @as([13]u8, @splat(0)) ++ .{1};
    const Row = enum { rs, ra, ns, na, redirect, too_big, error_reply, echo_reply, unknown_icmp, done, report_v2, general, specific, echo, action10, action11, short, misplaced, routing, fragment, atomic, tcp, unknown, unmatched, matched };
    n.lan.refuse_unicast = true;
    defer n.lan.refuse_unicast = false;
    for ([_]*c.netif{ &r.thread, r.backbone }) |netif| {
        const backbone = netif == r.backbone;
        const group = lw.address(site_group, netif);
        try std.testing.expectEqual(c.ERR_OK, lw.mld6_joingroup_netif(netif, &group));
        defer std.debug.assert(lw.mld6_leavegroup_netif(netif, &group) == c.ERR_OK);
        const entry = mld6_lookfor_group(netif, &group).?;
        for (std.enums.values(Row)) |row| {
            errdefer std.debug.print("local admission {s} backbone={}\n", .{ @tagName(row), backbone });
            now_ms += 1000;
            const query = row == .general or row == .specific;
            const destination = if (row == .general) nodes else site_group;
            const proto: u8 = switch (row) {
                .action10, .action11, .short, .misplaced => 60,
                .routing => 43,
                .fragment, .atomic => 44,
                .tcp => 6,
                .unknown => 253,
                .matched, .unmatched => 17,
                else => 58,
            };
            var body: [40]u8 = @splat(0);
            const len: usize = switch (row) {
                .short => 8,
                .matched, .unmatched => 9,
                .redirect => 40,
                else => 24,
            };
            const bytes = body[0..len];
            switch (proto) {
                58 => {
                    body[0] = switch (row) {
                        .rs => 133,
                        .ra => 134,
                        .ns => 135,
                        .na => 136,
                        .redirect => 137,
                        .too_big => 2,
                        .error_reply => 1,
                        .echo_reply => 129,
                        .unknown_icmp => 200,
                        .done => 132,
                        .report_v2 => 143,
                        .general, .specific => 130,
                        .echo => 128,
                        else => unreachable,
                    };
                    if (query) body[4..6].* = .{ 3, 232 };
                    if (row == .specific or row == .done) body[8..24].* = site_group;
                    std.mem.writeInt(u16, body[2..4], infra.checksum(lan_link, destination, bytes), .big);
                },
                17 => {
                    body[0..6].* = .{ 4, 5, 73, if (row == .matched) 112 else 113, 0, 9 };
                    std.mem.writeInt(u16, body[6..8], infra.transport_checksum(lan_link, destination, bytes, 17), .big);
                },
                60, 43, 44 => {
                    body[0] = if (row == .misplaced) 0 else 253;
                    body[1] = @intFromBool(row == .short);
                    body[2] = if (row == .action10) 128 else if (row == .action11) 192 else 0;
                    body[3] = @intFromBool(row == .routing or row == .fragment);
                    body[8] = 253;
                },
                else => {},
            }
            const tx = c.lwip_stats.icmp6.xmit;
            const debt = r.services.multicast.replies.full_at;
            const full = r.services.counts.full;
            for (0..6) |i| {
                if (query) {
                    var report: [24]u8 = @splat(0);
                    report[0] = 131;
                    report[8..].* = site_group;
                    std.mem.writeInt(u16, report[2..4], infra.checksum(lan_link, site_group, &report), .big);
                    const reports = c.lwip_stats.mld6.recv;
                    try local_wire(netif, 58, 1, &report);
                    try std.testing.expectEqual(reports + @as(u16, @intFromBool(backbone)), c.lwip_stats.mld6.recv);
                    if (backbone) try std.testing.expectEqual(0, entry.timer);
                }
                const admitted = switch (row) {
                    .general => backbone and i < 2,
                    .specific => backbone and i < 4,
                    .echo_reply, .unknown_icmp, .tcp, .unknown, .atomic, .matched, .unmatched => true,
                    else => false,
                };
                const refusals = infra.test_local_refusals;
                const rx = c.lwip_stats.mld6.recv;
                const filter = r.services.multicast.inbound.counts.filter;
                try local_wire_to(netif, destination, proto, if (query) 1 else 255, bytes);
                try std.testing.expectEqual(refusals + @intFromBool(!admitted), infra.test_local_refusals);
                try std.testing.expectEqual(filter + @as(u32, @intFromBool(backbone)), r.services.multicast.inbound.counts.filter);
                if (query) {
                    try std.testing.expectEqual(rx + @as(u16, @intFromBool(admitted)), c.lwip_stats.mld6.recv);
                    if (backbone) try std.testing.expectEqual(admitted, entry.timer != 0);
                }
                try std.testing.expectEqual(tx, c.lwip_stats.icmp6.xmit);
                try std.testing.expectEqual(0, r.inbox.count);
                try std.testing.expectEqual(backbone and row == .matched, r.services.count != 0);
            }
            if (row == .action10 or row == .echo) {
                try std.testing.expectEqual(now_ms + 1000, r.services.multicast.replies.full_at);
            } else try std.testing.expectEqual(debt, r.services.multicast.replies.full_at);
            try std.testing.expectEqual(full, r.services.counts.full);
            if (backbone and row == .matched) try std.testing.expectEqual(6, r.services.count);
        }
    }
}

test "multicast TMF follows a real OpenThread mesh prefix replacement" {
    var n: Network = undefined;
    try setup(&n);
    defer teardown(&n);
    try primary_network(&n);
    const r = &n.border;
    const scope = n.br.node.enter();
    defer scope.leave();
    const svc = &r.services;
    const old = svc.groups[4].?.address;
    const original = ot.otThreadGetMeshLocalPrefix(r.instance).*;
    var prefix = original;
    prefix.m8[6] ^= 1;
    // Thread requires the MLE role disabled for this setter. The backbone
    // manager and TMF socket stay enabled across the change.
    try ok(ot.otThreadSetEnabled(r.instance, false));
    try ok(ot.otThreadSetMeshLocalPrefix(r.instance, &prefix));
    try std.testing.expect(svc.tmf_ready());
    const current = svc.groups[4].?.address;
    try std.testing.expectEqualSlices(u8, &prefix.m8, lw.bytes(&current)[4..12]);
    try std.testing.expect(mld6_lookfor_group(r.backbone, &old) == null);
    try std.testing.expect(mld6_lookfor_group(r.backbone, &current) != null);
    try ok(ot.otThreadSetMeshLocalPrefix(r.instance, &original));
    try ok(ot.otThreadSetEnabled(r.instance, true));
}

test "multicast reserved TMF survives disable and excludes unrelated backbone sockets" {
    var n: Network = undefined;
    try setup(&n);
    defer teardown(&n);
    try primary_network(&n);
    const scope = n.br.node.enter();
    defer scope.leave();
    const r = &n.border;
    const entry = &r.services.udp[4];
    const pcb = entry.pcb;
    const sock = entry.socket.?;
    try std.testing.expect(!r.services.multicast.tmf_starting);
    const generation = entry.generation;
    sock.mSockName.mPort = 61630;
    const result = ot.otPlatUdpBind(sock);
    sock.mSockName.mPort = 61631;
    try std.testing.expectEqual(@as(ot.otError, ot.OT_ERROR_INVALID_ARGS), result);
    ot.otBackboneRouterSetEnabled(r.instance, false);
    n.br.node.process();
    try std.testing.expect(entry.socket == null and entry.generation != generation);
    try std.testing.expect(r.services.groups[4] == null);
    try std.testing.expect(entry.pcb == pcb);
    try std.testing.expectEqual(61631, pcb.*.local_port);
    try std.testing.expect(pcb.*.recv == null);
    try std.testing.expectEqual(c.netif_get_index(r.backbone), pcb.*.netif_idx);
    var other = std.mem.zeroes(ot.otUdpSocket);
    other.mNetifId = ot.OT_NETIF_BACKBONE;
    try ok(ot.otPlatUdpSocket(&other));
    try std.testing.expect(other.mHandle == null);
    try ok(ot.otPlatUdpBindToNetif(&other, other.mNetifId));
    other.mSockName.mPort = 61631;
    try std.testing.expectEqual(@as(ot.otError, ot.OT_ERROR_ALREADY), ot.otPlatUdpBind(&other));
    try ok(ot.otPlatUdpClose(&other));
    ot.otBackboneRouterSetEnabled(r.instance, true);
    n.br.node.process();
    try std.testing.expect(entry.pcb == pcb and r.services.tmf_ready());
}

test "multicast backbone b/bmr reaches TMF without learning a listener" {
    var n: Network = undefined;
    try setup(&n);
    defer teardown(&n);
    try primary_network(&n);
    const svc = &n.border.services;
    const before = svc.counts.received;
    // NON POST b/bmr with an IPv6 Addresses TLV and a 300 second Timeout TLV.
    const post = [_]u8{ 0x50, 2, 0, 1, 0xb1, 'b', 3, 'b', 'm', 'r', 255, 14, 16 } ++ site_group ++ [_]u8{ 11, 4, 0, 0, 1, 44 };
    try n.lan.udp(lan_link, lw.bytes(&svc.groups[4].?.address), 61631, 61631, &post);
    try std.testing.expect(svc.count == 1 and svc.entries[svc.head].endpoint == &svc.udp[4]);
    try n.run(10_000); // The count covers every socket, so leave no time for other packets.
    try std.testing.expectEqual(before + 1, svc.counts.received);
    try n.run(second);
    try std.testing.expectEqual(0, svc.multicast.listeners);
    try std.testing.expect(mld6_lookfor_group(n.border.backbone, &lw.address(site_group, n.border.backbone)) == null);
}

test "multicast outbound preserves opaque bytes and destination options" {
    var n: Network = undefined;
    try setup(&n);
    defer teardown(&n);
    try attach_peer(&n);
    {
        const scope = n.br.node.enter();
        defer scope.leave();
        try ok(ot.otIp6SubscribeMulticastAddress(n.border.instance, &.{ .mFields = .{ .m8 = site_group } }));
    }
    try n.run(second);
    for ([_]u8{ 253, 60 }) |proto| {
        var ip: [56]u8 = @splat(0);
        ip[0..8].* = .{ 0x60, 0, 1, 2, 0, 16, proto, 64 };
        ip[8..24].* = .{ 0x20, 1, 0x0d, 0xb8 } ++ @as([11]u8, @splat(0)) ++ .{9};
        try std.testing.expect(!n.border.table.on_mesh(ip[8..24].*));
        try std.testing.expect(!n.border.table.on_mesh(site_group));
        ip[24..40].* = site_group;
        ip[40..48].* = .{ 253, 0, 0x1e, 4, 9, 8, 7, 6 };
        ip[48..].* = "opaque!?".*;
        {
            const scope = n.peer.node.enter();
            defer scope.leave();
            const peer = n.peer.node.instance;
            const msg = ot.otIp6NewMessageFromBuffer(peer, &ip, ip.len, null) orelse return error.NoMessage;
            try ok(ot.otIp6Send(peer, msg));
        }
        try n.run(second);
        ip[7] -= 1;
        try std.testing.expectEqualSlices(u8, &ip, &n.lan.site_packet);
    }
}

test "multicast callback replay discovers existing listeners" {
    var n: Network = undefined;
    try setup(&n);
    defer teardown(&n);
    try primary_network(&n);
    const scope = n.br.node.enter();
    defer scope.leave();
    const r = &n.border;
    ot.otBackboneRouterSetMulticastListenerCallback(r.instance, null, null);
    try ok(ot.otBackboneRouterMulticastListenerAdd(r.instance, &.{ .mFields = .{ .m8 = site_group } }, 300));
    try r.process();
    try std.testing.expectEqual(0, r.services.multicast.listeners);
    forwarding.install_listener_callback(r);
    try std.testing.expect(!r.services.multicast.open);
    try r.process();
    try std.testing.expectEqual(1, r.services.multicast.listeners);
    try std.testing.expect(mld6_lookfor_group(r.backbone, &lw.address(site_group, r.backbone)) != null);
}

test "multicast committed handoff finishes once across link loss" {
    var n: Network = undefined;
    try setup(&n);
    defer teardown(&n);
    try primary_network(&n);
    const scope = n.br.node.enter();
    defer scope.leave();
    const r = &n.border;
    try ok(ot.otBackboneRouterMulticastListenerAdd(r.instance, &.{ .mFields = .{ .m8 = site_group } }, 300));
    try r.process();
    try n.lan.udp(lan_source, site_group, 1234, 4321, "commit");
    const m = &r.services.multicast;
    try std.testing.expect(m.pending);
    forwarding.test_after_commit = struct {
        fn pause(br: *router.BorderRouter) void {
            std.debug.assert(br.services.multicast.pending and br.services.multicast.open);
            c.netif_set_link_down(br.backbone);
        }
    }.pause;
    defer forwarding.test_after_commit = null;
    try r.process();
    try std.testing.expect(!m.open and !m.pending);
    c.netif_set_link_up(r.backbone);
    for (0..3) |_| try r.process();
    try std.testing.expectEqual(1, m.inbound.counts.forwarded);
    try std.testing.expectEqual(0, r.inbox.count);
}

test "multicast duplicate scans exhaust independently of traffic" {
    var n: Network = undefined;
    try setup(&n);
    defer teardown(&n);
    try primary_network(&n);
    const scope = n.br.node.enter();
    defer scope.leave();
    const r = &n.border;
    try ok(ot.otBackboneRouterMulticastListenerAdd(r.instance, &.{ .mFields = .{ .m8 = site_group } }, 300));
    try r.process();
    const d = &r.services.multicast.inbound;
    try n.lan.udp(lan_source, site_group, 1234, 4321, "scan");
    try r.process();
    const debt = d.traffic.full_at;
    for (0..16) |_| try n.lan.udp(lan_source, site_group, 1234, 4321, "scan");
    try std.testing.expectEqual(15, d.counts.duplicate);
    try std.testing.expectEqual(1, d.counts.rate);
    try std.testing.expectEqual(debt, d.traffic.full_at);
    now_ms += 32;
    try n.lan.udp(lan_source, site_group, 1234, 4321, "fresh");
    try std.testing.expect(r.services.multicast.pending);
}

extern fn microzig_room(recovery: bool) bool;

const watched_ptr = "\x00\x00\x84\x00\x00\x00\x00\x01\x00\x00\x00\x00" ++
    "\x06_watch\x04_udp\x05local\x00\x00\x0c\x00\x01\x00\x00\x00\x78\x00\x06\x03one\xc0\x0c";

fn replay_result(_: ?*ot.otInstance, result: [*c]const ot.otMdnsBrowseResult) callconv(.c) void {
    if (std.mem.eql(u8, std.mem.span(result[0].mServiceInstance), "one")) browse_results += 1;
}

test "devices register around small blocks in the middle of the heap" {
    var n: Network = undefined;
    try setup(&n);
    defer teardown(&n);
    try attach_peer(&n);
    const scope = n.br.node.enter();
    defer scope.leave();
    var ballast: Ballast = .{};
    ballast.fill(44 * 1024, .split);
    defer ballast.release();
    {
        const whole = otHeapCAlloc(1, 24808);
        defer otHeapFree(whole);
        try std.testing.expectEqual(null, whole);
    }
    try std.testing.expect(microzig_free_heap() > 40 * 1024);
    const counts = ot.otSrpServerGetResponseCounters(n.br.node.instance);
    for (1..4) |id| {
        try signed_update(&n, .generate(std.testing.io), .matter, @intCast(id));
        try n.run(5 * second);
        try std.testing.expectEqual(id, counts[0].mSuccess);
    }
}

test "a received goodbye with a large record needs blocks that hold it" {
    var n: Network = undefined;
    try setup(&n);
    defer teardown(&n);
    try attach_peer(&n);
    const scope = n.br.node.enter();
    defer scope.leave();
    const br = n.br.node.instance;
    const querier = ot.otMdnsRecordQuerier{ .mFirstLabel = "one", .mRecordType = 255, .mInfraIfIndex = n.border.index, .mCallback = count_generic };
    try ok(ot.otMdnsStartRecordQuerier(br, &querier));
    defer ok(ot.otMdnsStopRecordQuerier(br, &querier)) catch @panic("stop");
    try n.run(second);
    var ballast: Ballast = .{};
    defer ballast.release();
    var gaps: [40]?*anyopaque = @splat(null);
    for (&gaps) |*gap| {
        gap.* = otHeapCAlloc(1, 1036) orelse break;
        ballast.held[ballast.count] = otHeapCAlloc(1, 80) orelse break;
        ballast.count += 1;
    }
    ballast.fill(0, .whole);
    for (gaps) |gap| otHeapFree(gap);
    try std.testing.expect(microzig_room(true) and !microzig_room(false));
    const refused = n.border.services.counts.no_buffer;
    const text = "\xff" ++ @as([255]u8, @splat('x'));
    const goodbye = "\x00\x00\x84\x00\x00\x00\x00\x01\x00\x00\x00\x00\x03one\x05local\x00\x00\x10\x80\x01\x00\x00\x00\x00\x04\x80" ++ text ++ text ++ text ++ text ++ "\x7f" ++ @as([127]u8, @splat('x'));
    heap_low = 0xffffffff;
    try n.lan.udp(lan_link, mdns_group, 5353, 5353, goodbye);
    try n.process_at(now_ms);
    try std.testing.expect(heap_low != 0);
    try std.testing.expect(n.border.services.counts.no_buffer > refused);
}

test "passive discovery after sixty lookups yields to five-fabric registrations and preserves a live browser" {
    for ([_]bool{ false, true }) |watch| {
        var n: Network = undefined;
        try setup(&n);
        defer teardown(&n);
        try attach_peer(&n);
        const scope = n.br.node.enter();
        defer scope.leave();
        const br = n.br.node.instance;
        var browser = ot.otMdnsBrowser{ .mServiceType = "_watch._udp", .mInfraIfIndex = n.border.index, .mCallback = count_result };
        if (watch) {
            try ok(ot.otMdnsStartBrowser(br, &browser));
            try n.lan.udp(lan_link, mdns_group, 5353, 5353, watched_ptr);
            try n.run(second);
        }
        try lookup_services(&n, 60, "\x03a=b", second);
        try n.run(20 * second);
        try std.testing.expect(n.lan.discovery_questions > 0);
        const counts = ot.otSrpServerGetResponseCounters(br);
        for (1..4) |id| {
            try signed_update(&n, .generate(std.testing.io), .matter, @intCast(id));
            try n.run(5 * second);
            try std.testing.expectEqual(id, counts[0].mSuccess);
        }
        if (watch) {
            browse_results = 0;
            browser.mCallback = replay_result;
            try ok(ot.otMdnsStartBrowser(br, &browser));
            try std.testing.expectEqual(1, browse_results);
        }
        try signed_update(&n, .generate(std.testing.io), .matter, 4);
        try n.run(5 * second);
        try std.testing.expectEqual(4, counts[0].mSuccess);
    }
}

test "renewal preserves passive discovery while growth can evict it" {
    for ([_]enum { renew, grow, register, restart, receive }{ .renew, .grow, .register, .restart, .receive }) |operation| {
        var n: Network = undefined;
        try setup(&n);
        defer teardown(&n);
        try attach_peer(&n);
        const scope = n.br.node.enter();
        defer scope.leave();
        const br = n.br.node.instance;
        const key = SigningKey.generate(std.testing.io);
        const browser = ot.otMdnsBrowser{ .mServiceType = "_watch._udp", .mInfraIfIndex = n.border.index, .mCallback = count_result };
        if (operation == .renew or operation == .grow) {
            try signed_update(&n, key, .add, 1);
            try n.run(5 * second);
        }
        if (operation == .receive) try ok(ot.otMdnsStartBrowser(br, &browser));

        var label = "_000._udp".*;
        var idle = browser;
        try fill_idle_browsers(br, &idle, &label);
        const before = microzig_free_heap();
        try std.testing.expect(before < 26 * 1024);
        try std.testing.expect(!microzig_room(false));
        switch (operation) {
            .renew, .grow => {
                try signed_update(&n, key, .add, if (operation == .renew) 1 else 2);
                try n.run(5 * second);
                try std.testing.expectEqual(2, ot.otSrpServerGetResponseCounters(br)[0].mSuccess);
            },
            .register => {
                var addresses = std.mem.zeroes([1]ot.otIp6Address);
                const host = ot.otMdnsHost{ .mHostName = "fresh", .mAddresses = &addresses, .mAddressesLength = 1 };
                try ok(ot.otMdnsRegisterHost(br, &host, 0, null));
            },
            .restart => try ok(ot.otMdnsStartBrowser(br, &idle)),
            .receive => {
                browse_results = 0;
                try n.lan.udp(lan_link, mdns_group, 5353, 5353, watched_ptr);
                try n.run(second);
                try std.testing.expectEqual(1, browse_results);
            },
        }
        if (operation == .renew) try std.testing.expect(microzig_free_heap() < 26 * 1024) else try std.testing.expect(microzig_free_heap() > before);
    }
}

test "passive discovery cleanup waits for a result callback to return" {
    const Nested = struct {
        var held: [256]?*anyopaque = @splat(null);
        var status: ot.otError = ot.OT_ERROR_NONE;

        fn receive(instance: ?*ot.otInstance, result: [*c]const ot.otMdnsBrowseResult) callconv(.c) void {
            held = hold_space(24808);

            const browser = ot.otMdnsBrowser{ .mServiceType = "_idle._udp", .mInfraIfIndex = result[0].mInfraIfIndex, .mCallback = count_result };
            status = ot.otMdnsStartBrowser(instance, &browser);
        }
    };
    var n: Network = undefined;
    try setup(&n);
    defer teardown(&n);
    try attach_peer(&n);
    const scope = n.br.node.enter();
    defer scope.leave();
    const br = n.br.node.instance;
    const watch = ot.otMdnsBrowser{ .mServiceType = "_watch._udp", .mInfraIfIndex = n.border.index, .mCallback = Nested.receive };
    const idle = ot.otMdnsBrowser{ .mServiceType = "_idle._udp", .mInfraIfIndex = n.border.index, .mCallback = count_result };
    try ok(ot.otMdnsStartBrowser(br, &watch));
    try ok(ot.otMdnsStartBrowser(br, &idle));
    try ok(ot.otMdnsStopBrowser(br, &idle));
    try n.run(second);
    defer for (Nested.held) |item| if (item) |ptr| otHeapFree(ptr);
    try n.lan.udp(lan_link, mdns_group, 5353, 5353, watched_ptr);
    try n.run(second);
    try std.testing.expectEqual(@as(ot.otError, ot.OT_ERROR_NO_BUFS), Nested.status);
    const iterator = ot.otMdnsAllocateIterator(br) orelse return error.NoIterator;
    defer ot.otMdnsFreeIterator(br, iterator);
    var entry: ot.otMdnsBrowser = undefined;
    var info: ot.otMdnsCacheInfo = undefined;
    try ok(ot.otMdnsGetNextBrowser(br, iterator, &entry, &info));
    try std.testing.expect(info.mIsActive);
    try std.testing.expectEqualStrings("_watch._udp", std.mem.span(entry.mServiceType));
    try std.testing.expectEqual(@as(ot.otError, ot.OT_ERROR_NOT_FOUND), ot.otMdnsGetNextBrowser(br, iterator, &entry, &info));
}

fn fill_idle_browsers(br: ?*ot.otInstance, idle: *ot.otMdnsBrowser, label: *[9:0]u8) !void {
    // Stop each subscription and let the callback cleanup task run.
    for (1..1000) |i| {
        if (!microzig_room(false)) break;
        _ = try std.fmt.bufPrint(label[1..4], "{d:0>3}", .{i});
        idle.mServiceType = label;
        try ok(ot.otMdnsStartBrowser(br, idle));
        try ok(ot.otMdnsStopBrowser(br, idle));
        ot.otTaskletsProcess(br);
    }
}

test "public iterator pins passive browser names and remaining entries across registration" {
    var n: Network = undefined;
    try setup(&n);
    defer teardown(&n);
    try attach_peer(&n);
    const scope = n.br.node.enter();
    defer scope.leave();
    const br = n.br.node.instance;
    var idle = ot.otMdnsBrowser{ .mInfraIfIndex = n.border.index, .mCallback = count_result };
    for ([_][*:0]const u8{ "_first._udp", "_second._udp", "_third._udp" }) |name| {
        idle.mServiceType = name;
        try ok(ot.otMdnsStartBrowser(br, &idle));
        try ok(ot.otMdnsStopBrowser(br, &idle));
        ot.otTaskletsProcess(br);
    }
    var addresses = std.mem.zeroes([1]ot.otIp6Address);
    const host = ot.otMdnsHost{ .mHostName = "fresh", .mAddresses = &addresses, .mAddressesLength = 1 };
    {
        const iterator = ot.otMdnsAllocateIterator(br) orelse return error.NoIterator;
        defer ot.otMdnsFreeIterator(br, iterator);
        var entry: ot.otMdnsBrowser = undefined;
        var info: ot.otMdnsCacheInfo = undefined;
        try ok(ot.otMdnsGetNextBrowser(br, iterator, &entry, &info));
        var label = "_000._udp".*;
        {
            const other = ot.otMdnsAllocateIterator(br) orelse return error.NoIterator;
            defer ot.otMdnsFreeIterator(br, other);
            try fill_idle_browsers(br, &idle, &label);
            try std.testing.expectEqual(@as(ot.otError, ot.OT_ERROR_NO_BUFS), ot.otMdnsRegisterHost(br, &host, 0, null));
        }
        try n.run(second);
        try std.testing.expectEqualStrings("_third._udp", std.mem.span(entry.mServiceType));
        for ([_][]const u8{ "_second._udp", "_first._udp" }) |name| {
            try ok(ot.otMdnsGetNextBrowser(br, iterator, &entry, &info));
            try std.testing.expect(!info.mIsActive);
            try std.testing.expectEqualStrings(name, std.mem.span(entry.mServiceType));
        }
        try std.testing.expectEqual(@as(ot.otError, ot.OT_ERROR_NOT_FOUND), ot.otMdnsGetNextBrowser(br, iterator, &entry, &info));
    }
    try n.run(second);
    try std.testing.expect(microzig_room(false));
    try ok(ot.otMdnsRegisterHost(br, &host, 0, null));
}

test "service datagram bursts retain FIFO order" {
    const Batch = struct {
        ports: [10]u16 = undefined,
        inject: ?*Lan = null,
        count: usize = 0,
        fn receive(ctx: ?*anyopaque, msg: ?*ot.otMessage, info: ?*const ot.otMessageInfo) callconv(.c) void {
            const self: *@This() = @ptrCast(@alignCast(ctx.?));
            var bytes: [1232]u8 = undefined;
            const len = ot.otMessageRead(msg, 0, &bytes, bytes.len);
            const peer = @as(*align(1) const abi.MessageInfo, @ptrCast(info.?)).mPeerPort;
            if (self.inject) |lan| {
                const dest = lw.bytes(lw.ip6(&lan.netif.ip6_addr[1]));
                lan.udp(lan_source, dest, 4097, udp_contract_port, &.{1}) catch unreachable;
            }
            self.ports[self.count] = if (len > 0 and std.mem.allEqual(u8, bytes[0..@intCast(len)], @truncate(peer))) peer else 0;
            self.count += 1;
        }
    };
    var n: Network = undefined;
    try setup(&n);
    defer teardown(&n);
    try start_network(&n);
    const scope = n.br.node.enter();
    defer scope.leave();
    var socket: ot.otUdpSocket = undefined;
    var batch: Batch = .{};
    const br = n.br.node.instance;
    try ok(ot.otUdpOpen(br, &socket, Batch.receive, &batch));
    defer ok(ot.otUdpClose(br, &socket)) catch unreachable;
    var local = std.mem.zeroes(ot.otSockAddr);
    local.mPort = udp_contract_port;
    try ok(ot.otUdpBind(br, &socket, &local, ot.OT_NETIF_BACKBONE));
    const lan = lw.bytes(lw.ip6(&n.lan.netif.ip6_addr[1]));
    for ([_]usize{ 300, 1232 }, [_]usize{ 10, 3 }) |len, count| {
        batch.count = 0;
        const full = n.border.services.counts.full;
        for (0..count + 1) |i| {
            const bytes: [1232]u8 = @splat(@intCast(i));
            try n.lan.udp(lan_source, lan, @intCast(4096 + i), local.mPort, bytes[0..len]);
        }
        try n.process_at(now_ms);
        try std.testing.expectEqual(count, batch.count);
        for (batch.ports[0..count], 0..) |port, i| try std.testing.expectEqual(4096 + i, port);
        try std.testing.expectEqual(full + 1, n.border.services.counts.full);
    }

    // A handler that feeds more input cannot extend its own batch.
    batch = .{ .inject = &n.lan };
    try n.lan.udp(lan_source, lan, 4096, local.mPort, &.{0});
    try n.process_at(now_ms);
    try std.testing.expectEqual(1, batch.count);
    try std.testing.expectEqual(1, n.border.services.count);
    batch.inject = null;
    try n.process_at(now_ms);
    try std.testing.expectEqual(2, batch.count);
    try std.testing.expectEqual(4097, batch.ports[1]);
}

test "a handler that stops the router ends its service batch" {
    const Stopper = struct {
        border: *router.BorderRouter,
        count: usize = 0,
        fn receive(ctx: ?*anyopaque, _: ?*ot.otMessage, _: ?*const ot.otMessageInfo) callconv(.c) void {
            const self: *@This() = @ptrCast(@alignCast(ctx.?));
            self.count += 1;
            self.border.stop();
        }
    };
    var n: Network = undefined;
    try setup(&n);
    defer teardown(&n);
    try start_network(&n);
    var stopper: Stopper = .{ .border = &n.border };
    const br = n.br.node.instance;
    var socket: ot.otUdpSocket = undefined;
    {
        const scope = n.br.node.enter();
        defer scope.leave();
        try ok(ot.otUdpOpen(br, &socket, Stopper.receive, &stopper));
        var local = std.mem.zeroes(ot.otSockAddr);
        local.mPort = udp_contract_port;
        try ok(ot.otUdpBind(br, &socket, &local, ot.OT_NETIF_BACKBONE));
    }
    defer {
        const scope = n.br.node.enter();
        defer scope.leave();
        ok(ot.otUdpClose(br, &socket)) catch unreachable;
    }
    const lan = lw.bytes(lw.ip6(&n.lan.netif.ip6_addr[1]));
    for (0..3) |_| try n.lan.udp(lan_source, lan, 4096, udp_contract_port, &.{0});
    const closed = n.border.services.counts.closed;
    try n.process_at(now_ms);
    try std.testing.expectEqual(1, stopper.count);
    try std.testing.expectEqual(closed + 2, n.border.services.counts.closed);
    try std.testing.expectEqual(0, n.border.services.count);
}

test "service inbox preserves a claim across stop and restart" {
    var n: Network = undefined;
    try setup(&n);
    defer teardown(&n);
    try start_network(&n);
    const q = &n.border.services;
    for (0..3) |_| try n.lan.udp(lan_link, mdns_group, 5353, 5353, &@as([1232]u8, @splat(1)));
    try std.testing.expectEqual(3, q.count);
    // Model the unlocked interval in a handler on the second entry.
    n.border.lock_core();
    q.head = (q.head + 1) % q.entries.len;
    q.count -= 1;
    q.claimed = true;
    q.remaining = 1;
    const entry = &q.entries[q.head];
    const bytes = n.border.service_payload[entry.offset..][0..entry.len];
    n.border.unlock_core();
    n.border.stop();
    try n.run(7 * second);
    try std.testing.expectEqual(1, q.count);
    try std.testing.expectEqual(0, q.remaining);
    {
        const scope = n.br.node.enter();
        defer scope.leave();
        try n.border.start();
        try n.border.process();
    }
    for (0..2) |_| try n.lan.udp(lan_link, mdns_group, 5353, 5353, &@as([1232]u8, @splat(2)));
    // Only another endpoint may take the last full payload, which wraps.
    try n.lan.udp(lan_link, n.border.link_local().?, 45999, 53, &@as([1232]u8, @splat(2)));
    try std.testing.expectEqual(4, q.count);
    try std.testing.expectEqual(0, q.entries[(q.head + 3) % q.entries.len].offset);
    try std.testing.expect(std.mem.allEqual(u8, bytes, 1));
    n.border.lock_core();
    q.claimed = false;
    n.border.unlock_core();
    try n.process_at(now_ms);
    try std.testing.expectEqual(0, q.count);
}

test "full router renews all devices without growing" {
    var n: Network = undefined;
    try setup(&n);
    defer teardown(&n);
    try attach_peer(&n);
    const scope = n.br.node.enter();
    defer scope.leave();
    const br = n.br.node.instance;
    try ok(ot.otMdnsSetEnabled(br, false, 0));
    const baseline = microzig_free_heap();
    try ok(ot.otMdnsSetEnabled(br, true, n.border.index));
    try n.run(3 * second);
    const counts = ot.otSrpServerGetResponseCounters(br);
    var keys: [19]SigningKey = undefined;
    for (&keys, 1..) |*key, id| {
        key.* = try SigningKey.generateDeterministic(@splat(@intCast(id)));
        try signed_update(&n, key.*, .matter, @intCast(id));
        try n.run(5 * second);
        if (counts[0].mServerFailure != 0) break;
    } else return error.NoRefusal;
    const devices = counts[0].mSuccess;
    try std.testing.expect(devices >= 2);

    for ([_]bool{ false, true, true, false }, 0..) |renumbered, round| {
        try n.run(10 * second);
        var ballast: Ballast = .{};
        if (round >= 2) ballast.fill(23040, .holes);
        defer ballast.release();
        const start = try begin_pass();
        for (keys[0..devices], 1..) |key, id| try signed_update(&n, key, if (renumbered) .renumber else .matter, @intCast(id));
        try n.run(5 * second);
        try check_pass(start, 12288);
        try std.testing.expectEqual(devices * (round + 2), counts[0].mSuccess);
        var host = ot.otSrpServerGetNextHost(br, null);
        var seen: usize = 0;
        while (host != null) : (host = ot.otSrpServerGetNextHost(br, host)) {
            var lease: ot.otSrpServerLeaseInfo = undefined;
            ot.otSrpServerHostGetLeaseInfo(host, &lease);
            try std.testing.expect(lease.mRemainingLease + 6000 >= lease.mLease);
            seen += 1;
        }
        try std.testing.expectEqual(devices, seen);
        var expected = lan_source;
        if (renumbered) expected[6] ^= 1;
        const it = ot.otMdnsAllocateIterator(br) orelse return error.NoIterator;
        defer ot.otMdnsFreeIterator(br, it);
        var state: ot.otMdnsEntryState = undefined;
        var entry: ot.otMdnsHost = undefined;
        seen = 0;
        while (ot.otMdnsGetNextHost(br, it, &entry, &state) == ot.OT_ERROR_NONE) {
            if (std.mem.span(entry.mHostName).len != 1) continue;
            try std.testing.expect(state == ot.OT_MDNS_ENTRY_STATE_REGISTERED);
            try std.testing.expectEqual(1, entry.mAddressesLength);
            try std.testing.expectEqual(expected, entry.mAddresses[0].mFields.m8);
            seen += 1;
        }
        try std.testing.expectEqual(devices, seen);
        const srv_it = ot.otMdnsAllocateIterator(br) orelse return error.NoIterator;
        defer ot.otMdnsFreeIterator(br, srv_it);
        var service: ot.otMdnsService = undefined;
        seen = 0;
        while (ot.otMdnsGetNextService(br, srv_it, &service, &state) == ot.OT_ERROR_NONE) {
            if (!std.mem.eql(u8, std.mem.span(service.mServiceType), "_matter._tcp")) continue;
            try std.testing.expect(state == ot.OT_MDNS_ENTRY_STATE_REGISTERED);
            try std.testing.expectEqual(4242, service.mPort);
            try std.testing.expectEqual(80, service.mTxtDataLength);
            try std.testing.expectEqual(79, service.mTxtData[0]);
            try std.testing.expect(std.mem.allEqual(u8, service.mTxtData[1..80], 'x'));
            try std.testing.expectEqual(1, service.mSubTypeLabelsLength);
            seen += 1;
        }
        try std.testing.expectEqual(devices * 5, seen);
    }
    inline for (.{ .longer, .extra_address, .extra_subtype, .other_subtype, .new_service }, 2..) |kind, failures| {
        try signed_update(&n, keys[0], kind, 1);
        try n.run(5 * second);
        try std.testing.expectEqual(failures, counts[0].mServerFailure);
    }
    ot.otSrpServerSetEnabled(br, false);
    try ok(ot.otMdnsSetEnabled(br, false, 0));
    try n.run(2 * second);
    try std.testing.expectEqual(baseline, microzig_free_heap());
}

test "multicast unrelated child notification preserves a queued packet" {
    var n: Network = undefined;
    try setup(&n);
    defer teardown(&n);
    try primary_network(&n);
    const scope = n.br.node.enter();
    defer scope.leave();
    const r = &n.border;
    try ok(ot.otBackboneRouterMulticastListenerAdd(r.instance, &.{ .mFields = .{ .m8 = site_group } }, 300));
    try r.process();
    try n.lan.udp(lan_source, site_group, 1234, 4321, "child");
    try std.testing.expect(r.services.multicast.pending);
    router.BorderRouter.test_state_changed(ot.OT_CHANGED_THREAD_CHILD_ADDED, r);
    try std.testing.expect(r.services.multicast.open);
    var other = site_group;
    other[15] +%= 1;
    try ok(ot.otBackboneRouterMulticastListenerAdd(r.instance, &.{ .mFields = .{ .m8 = other } }, 300));
    try std.testing.expect(r.services.multicast.open);
    try r.process();
    try std.testing.expectEqual(1, r.services.multicast.inbound.counts.forwarded);
}

test "multicast local registration is independent of primary forwarding" {
    var n: Network = undefined;
    try setup(&n);
    defer teardown(&n);
    try primary_network(&n);
    const r = &n.border;
    const scope = n.br.node.enter();
    defer scope.leave();
    const g: ot.otIp6Address = .{ .mFields = .{ .m8 = site_group } };
    try ok(ot.otIp6SubscribeMulticastAddress(r.instance, &g));
    try n.run(60 * second);
    try std.testing.expect(r.services.multicast.open);
    try std.testing.expectEqual(@import("test_options").registration, r.services.multicast.listeners != 0);
    if (!@import("test_options").registration) {
        try ok(ot.otBackboneRouterMulticastListenerAdd(r.instance, &g, 300));
        try r.process();
        try n.lan.udp(lan_source, site_group, 1234, 4321, "registered");
        try r.process();
        try std.testing.expectEqual(1, r.services.multicast.inbound.counts.forwarded);
    }
}

test "multicast_scope sweeps permanent and transient groups in both directions" {
    var n: Network = undefined;
    try setup(&n);
    defer teardown(&n);
    try start_network(&n);
    const r = &n.border;
    const s = &r.services.multicast;
    r.lock_core();
    defer r.unlock_core();
    defer s.held[0] = @splat(0);
    const p = c.pbuf_alloc(c.PBUF_RAW, 48, c.PBUF_POOL) orelse return error.NoPbuf;
    defer _ = c.pbuf_free(p);
    var wire: [48]u8 = @splat(0);
    wire[0..8].* = .{ 96, 0, 0, 0, 0, 8, 253, 8 };
    wire[8..24].* = lan_source;
    wire[24] = 255;
    for ([_]bool{ true, false }) |inbound| {
        for (0..32) |flags_scope| {
            for ([_]u8{ 1, 2, 42 }) |id| {
                wire[25] = @intCast(flags_scope);
                wire[39] = id;
                try std.testing.expectEqual(c.ERR_OK, c.pbuf_take(p, &wire, 48));
                s.init();
                s.open = true;
                s.held[0] = wire[24..40].*;
                forwarding.forward(r, p, inbound);
                const allowed = flags_scope & 15 >= 4 and (flags_scope >= 16 or id > 2);
                try std.testing.expectEqual(allowed, if (inbound) s.pending else s.outbound.counts.forwarded == 1);
                if (s.pending) r.inbox.release();
            }
        }
    }
    s.pending = false;
}
