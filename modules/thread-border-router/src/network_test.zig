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
var random: std.Random.DefaultPrng = .init(0xca6);

export fn lwip_rand() u32 {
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
            if (!addr.flags.mesh_local and !packet.link_local(addr.mAddress.mFields.m8)) return addr.mAddress.mFields.m8;
        }
        return null;
    }
};

const lan_source: Address = .{ 0xfd, 0x70 } ++ @as([13]u8, @splat(0)) ++ .{9};
const lan_link: Address = .{ 0xfe, 0x80 } ++ @as([13]u8, @splat(0)) ++ .{9};

fn clock(_: ?*anyopaque) u64 {
    return lwip_sys_now();
}

const site_group: Address = .{ 0xff, 5 } ++ @as([13]u8, @splat(0)) ++ .{0xed};

const Lan = struct {
    netif: c.netif = undefined,
    adv: [packet.mtu]u8 = undefined,
    adv_len: usize = 0,
    advertisements: usize = 0,
    advertised_ms: u32 = 0,
    core_wait_ms: u32 = 0,
    reject_advertisements: usize = 0,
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
    refuse_output: bool = false,
    router_solicitations: usize = 0,
    ns_target: Address = @splat(0),
    dad_solicitations: usize = 0,
    answer_from: ?Address = null,
    answer_prefix: Address = undefined,
    answer_pending: bool = false,
    rejected_ra: [packet.mtu]u8 = undefined,
    rejected_ra_len: usize = 0,
    identical_retry: bool = false,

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
        netif.*.flags = c.NETIF_FLAG_MLD6 | c.NETIF_FLAG_ETHERNET;
        netif.*.ip6_autoconfig_enabled = 1;
        netif.*.output_ip6 = c.ethip6_output;
        netif.*.linkoutput = capture;
        return c.ERR_OK;
    }

    fn capture(netif: [*c]c.netif, p: [*c]c.pbuf) callconv(.c) c.err_t {
        const self: *Lan = @ptrCast(@alignCast(netif.*.state));
        self.tx_attempts += 1;
        if (self.refuse_output) return c.ERR_IF;
        var bytes: [packet.mtu]u8 = undefined;
        const len = c.pbuf_copy_partial(p, &bytes, bytes.len, 14);
        const hdr = packet.Header.parse(bytes[0..len]) orelse return c.ERR_VAL;
        if (std.mem.eql(u8, &hdr.destination, &site_group)) self.site_frames += 1;
        if (hdr.next_header == 6 and len >= 60 and bytes[53] & 0x12 == 0x12)
            self.syn_ack = std.mem.readInt(u32, bytes[44..48], .big);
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
        _ = c.ip6_input(p, &self.netif);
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
        const lw = @import("lw.zig");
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

const Network = struct {
    medium: sim.Medium,
    br: Device = .{},
    peer: Device = .{},
    border: router.BorderRouter = undefined,
    lan: Lan = .{},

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
            c.sys_check_timeouts();
            {
                const scope = self.br.node.enter();
                defer scope.leave();
                try self.border.process();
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
    c.lwip_init();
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
    const multicast_result = site_local_multicast_stays_on_thread(&network, dest);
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
    const lw = @import("lw.zig");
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
            for (&pool) |*entry| entry.* = c.pbuf_alloc(c.PBUF_RAW, 1, c.PBUF_POOL);
            try network.process_at(now_ms);
            try std.testing.expect(network.border.scratch == .withdrawal);
            for (pool) |entry| {
                if (entry != null) _ = c.pbuf_free(entry);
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
        } else try network.run(if (round == 0) 4 * second else 2 * second);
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
    const lw = @import("lw.zig");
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
    const lw = @import("lw.zig");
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

fn site_local_multicast_stays_on_thread(network: *Network, source: Address) !void {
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
    try std.testing.expectEqual(before, network.lan.site_frames);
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
    c.lwip_init();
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
        try network.run(2 * second);
        try std.testing.expectEqual(.stopped, network.border.phase);
    }
    const scope = network.br.node.enter();
    defer scope.leave();
    try network.border.deinit();
}
