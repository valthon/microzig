//! Socket state is guarded by the lwIP core lock. Only the OpenThread task
//! dispatches the copied datagrams. No incoming pbuf survives its callback.
const std = @import("std");
const openthread = @import("openthread");
const ot = openthread.c;
const MessageInfo = openthread.abi.MessageInfo;
const ot_call = @import("ot_call.zig").call;
const Router = @import("root.zig").BorderRouter;
const lw = @import("lw.zig");
const c = lw.api;
const mtu = @import("packet.zig").mtu;
const Address = @import("routes.zig").Address;

pub const max_payload = mtu - 40 - 8;
// One entry and one full payload more keep room for a second endpoint.
pub const payload_capacity = 4096 + if (openthread.multicast_forwarding) max_payload else 0;
const mdns_port = 5353;
const dns_port = 53;
const dns_header = 12;
pub const reserved_udp_endpoints = if (openthread.multicast_forwarding) 5 else 4; // DNS-SD, DNS client, both Border Agents and optional TMF.
pub const application_udp_endpoints = 4;
const mdns_v6: Address = .{ 0xff, 2, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0xfb };
const mdns_v4 = ip4(.{ 224, 0, 0, 251 });

extern fn igmp_joingroup_netif(netif: *c.netif, address: *const c.ip4_addr_t) c.err_t;
extern fn igmp_leavegroup_netif(netif: *c.netif, address: *const c.ip4_addr_t) c.err_t;

pub const Endpoint = struct {
    kind: enum { udp, mdns, dns, pd } = .udp,
    // Only the OpenThread task resolves this pointer.
    socket: ?*ot.otUdpSocket = null,
    reserved: bool = false,
    pcb: [*c]c.udp_pcb = null,
    owner: *Router = undefined,
    generation: u32 = 0,
};

const Query = @import("upstream.zig").Query;

const Group = struct {
    socket: *ot.otUdpSocket,
    netif: *c.netif,
    address: c.ip6_addr_t,
    joined: bool = false,

    fn ensure(self: *Group, router: *Router) void {
        if (self.joined or (self.netif == router.backbone and !lan_open(router))) return;
        self.joined = lw.mld6_joingroup_netif(self.netif, &self.address) == c.ERR_OK;
    }
};
const Datagram = struct {
    endpoint: *Endpoint,
    generation: u32,
    epoch: u64,
    losses: u64,
    received_ms: u64,
    unicast: bool,
    info: MessageInfo,
    len: u16,
    offset: u16,
};

pub const Counters = struct {
    received: u32 = 0,
    sent: u32 = 0,
    closed: u32 = 0,
    oversized: u32 = 0,
    invalid: u32 = 0,
    off_link: u32 = 0,
    foreign_netif: u32 = 0,
    mesh_copy: u32 = 0,
    full: u32 = 0,
    no_buffer: u32 = 0,
    no_transmit_room: u32 = 0,
    send_failed: u32 = 0,
    port_in_use: u32 = 0,
};

pub const Services = struct {
    udp: [reserved_udp_endpoints + application_udp_endpoints]Endpoint = @splat(.{}),
    mdns: [2]Endpoint = @splat(.{}),
    mdns_wanted: bool = false,
    maintenance_at: u64 = 0,
    queries: [4]Query = @splat(.{}),
    preferred_dns: u8 = 0,
    groups: [reserved_udp_endpoints]?Group = @splat(null),
    multicast: if (openthread.multicast_forwarding) @import("multicast.zig").State else void = undefined,
    entries: [if (openthread.multicast_forwarding) 11 else 10]Datagram = undefined,
    head: usize = 0,
    count: usize = 0,
    remaining: usize = 0,
    claimed: bool = false,
    // A commissioner cannot use the NAT64 port range over IPv4. Only the
    // host fixture supplies mapped addresses to exercise OpenThread's A records.
    test_ipv4: if (@import("builtin").is_test) bool else void = if (@import("builtin").is_test) false else {},
    addresses: [c.LWIP_IPV6_NUM_ADDRESSES + 1]Address = undefined,
    address_count: usize = 0,
    retry_addresses: bool = false,
    // One coalesced retry per owner, never a pointer to a retired entry.
    registration_retry: [2]?RegistrationRetry = @splat(null),
    counts: Counters = .{},

    pub noinline fn init(self: *Services) void {
        // Initialize each field in place so the RAM linker never materializes
        // an aggregate containing both the datagram and listener tables.
        inline for (comptime std.meta.fieldNames(Services)) |name| {
            @field(self, name) = comptime @field(@as(Services, .{}), name);
        }
        self.multicast.init();
    }

    pub const ReserveError = if (openthread.multicast_forwarding) error{ NoBuffers, PortInUse, Port61631InUse } else error{ NoBuffers, PortInUse };
    pub fn reserve(self: *Services, router: *Router) ReserveError!void {
        for (self.udp[0..reserved_udp_endpoints]) |*entry| {
            entry.owner = router;
            entry.reserved = true;
            entry.pcb = c.udp_new_ip_type(c.IPADDR_TYPE_V6) orelse return error.NoBuffers;
        }
        const any = lw.ip6_as_ip(std.mem.zeroes(c.ip6_addr_t));
        if (c.udp_bind(self.udp[0].pcb, &any, dns_port) != c.ERR_OK) return error.PortInUse;
        if (openthread.multicast_forwarding) {
            const pcb = self.udp[4].pcb;
            c.udp_bind_netif(pcb, router.backbone);
            if (c.udp_bind(pcb, &any, 61631) != c.ERR_OK) return error.Port61631InUse;
        }
    }

    fn sync_addresses(self: *Services, router: *Router, retry: bool) void {
        var addresses: [c.LWIP_IPV6_NUM_ADDRESSES + 1]Address = undefined;
        var count: usize = 0;
        router.lock_core();
        const open = lan_open(router) and (self.mdns[0].pcb != null or self.mdns[1].pcb != null);
        if (open) {
            if (@import("builtin").is_test and self.test_ipv4 and router.backbone.ip_addr.u_addr.ip4.addr != 0) {
                addresses[count] = from_ip(&router.backbone.ip_addr).mFields.m8;
                count += 1;
            }
            for (&router.backbone.ip6_addr, router.backbone.ip6_addr_state) |*address, state| {
                if (!lw.valid(state)) continue;
                addresses[count] = lw.bytes(lw.ip6(address));
                count += 1;
            }
        }
        router.unlock_core();
        if (!open) return;
        if (self.retry_addresses and !retry) return;
        self.retry_addresses = false;
        const current = self.addresses[0..self.address_count];
        const desired = addresses[0..count];
        if (std.mem.eql(Address, current, desired)) return;
        // Apply the whole local owner synchronously. The platform calls
        // return after OpenThread has updated its host entry.
        if (!microzig_room(true)) {
            self.retry_addresses = true;
            microzig_service_no_buffer(router.instance);
            return;
        }
        for (current) |address| {
            if (!contains_address(desired, address))
                ot_call(ot.otPlatMdnsHandleHostAddressEvent, .{ router.instance, &ot_address(address), false, router.index });
        }
        for (desired) |address| {
            if (!contains_address(current, address))
                ot_call(ot.otPlatMdnsHandleHostAddressEvent, .{ router.instance, &ot_address(address), true, router.index });
        }
        @memcpy(self.addresses[0..count], desired);
        self.address_count = count;
    }

    fn contains_address(addresses: []const Address, address: Address) bool {
        for (addresses) |entry| if (std.mem.eql(u8, &entry, &address)) return true;
        return false;
    }

    // Keep each payload contiguous. A wrap leaves the unused suffix
    // unavailable until the head crosses it. Even an empty packet owns a byte.
    fn offset_for(self: *Services, length: u16) ?u16 {
        if (self.count == self.entries.len) return null;
        if (self.count == 0) return 0;
        const first = self.entries[self.head].offset;
        const last = self.entries[(self.head + self.count - 1) % self.entries.len];
        const end = last.offset + @max(last.len, 1);
        const need = @max(length, 1);
        if (last.offset < first) return if (end + need <= first) end else null;
        if (end + need <= payload_capacity) return end;
        return if (need <= first) 0 else null;
    }

    fn accepts(self: *Services, endpoint: *Endpoint, dest: Address) bool {
        switch (endpoint.kind) {
            .dns, .pd => return false,
            .mdns => return self.mdns_wanted and (std.mem.eql(u8, &dest, &mdns_v6) or std.mem.eql(u8, &dest, &from_ip(&mdns_v4).mFields.m8)),
            .udp => for (&self.groups) |*slot| {
                const g = slot.* orelse continue;
                if (g.socket == endpoint.socket and g.joined and g.netif == endpoint.owner.backbone and std.mem.eql(u8, &dest, &lw.bytes(&g.address))) return true;
            },
        }
        return false;
    }

    pub fn tmf_ready(self: *Services) bool {
        const e = &self.udp[4];
        const g = self.groups[4] orelse return false;
        return e.socket == g.socket and g.joined and e.pcb != null and e.pcb.*.local_port == 61631;
    }

    // Flooding one socket must not shut out Backbone TMF or mDNS. An endpoint
    // with queued input leaves room for a full datagram to another endpoint.
    fn admit(self: *Services, endpoint: *Endpoint, length: u16) ?u16 {
        const offset = self.offset_for(length) orelse return null;
        if (!openthread.multicast_forwarding) return offset;
        for (0..self.count) |i| {
            if (self.entries[(self.head + i) % self.entries.len].endpoint == endpoint) break;
        } else return offset;
        const next = &self.entries[(self.head + self.count) % self.entries.len];
        next.offset = offset;
        next.len = length;
        self.count += 1;
        defer self.count -= 1;
        return if (self.offset_for(max_payload) == null) null else offset;
    }

    pub fn drain(self: *Services, router: *Router) void {
        router.lock_core();
        defer router.unlock_core();
        if (self.claimed) return;
        self.remaining = self.count;
        while (self.remaining != 0) {
            self.remaining -= 1;
            self.claimed = true;
            self.deliver_locked(router, &self.entries[self.head]);
            self.claimed = false;
            self.head = (self.head + 1) % self.entries.len;
            self.count -= 1;
        }
        if (self.count != 0) router.hooks.wake(router.hooks.context);
    }

    fn deliver_locked(self: *Services, router: *Router, datagram: *const Datagram) void {
        const endpoint = datagram.endpoint;
        const stopping = router.dropping_input or router.inbox.stop_place != null;
        if (stopping or endpoint.pcb == null or endpoint.generation != datagram.generation or
            router.phase != .routing or !lan_open(router) or datagram.epoch != router.backbone_record.epoch or
            datagram.losses != router.backbone_record.losses)
        {
            self.counts.closed +%= 1;
            return;
        }
        if (openthread.multicast_forwarding and !datagram.unicast and !self.accepts(endpoint, datagram.info.mSockAddr.mFields.m8)) {
            self.counts.invalid +%= 1;
            return;
        }
        router.unlock_core();
        defer router.lock_core();
        const bytes = router.service_payload[datagram.offset..][0..datagram.len];
        if (endpoint.kind == .dns) {
            const query: *Query = @alignCast(@fieldParentPtr("endpoint", endpoint));
            query.answer(router, datagram.received_ms, bytes);
            return;
        }
        const message = new_message(router, bytes);
        if (message == null) {
            router.lock_core();
            self.counts.no_buffer +%= 1;
            router.unlock_core();
            return;
        }
        router.lock_core();
        self.counts.received +%= 1;
        router.unlock_core();
        switch (endpoint.kind) {
            .udp => {
                const socket = endpoint.socket.?;
                defer ot_call(ot.otMessageFree, .{message});
                if (socket.mHandler) |handler| handler(socket.mContext, message, @ptrCast(&datagram.info));
            },
            .mdns => {
                const address: ot.otPlatMdnsAddressInfo = .{
                    .mAddress = datagram.info.mPeerAddr,
                    .mPort = datagram.info.mPeerPort,
                    .mInfraIfIndex = router.index,
                };
                ot_call(ot.otPlatMdnsHandleReceive, .{ router.instance, message, datagram.unicast, &address });
            },
            .pd => if (openthread.prefix_delegation) ot_call(ot.otPlatInfraIfDhcp6PdClientHandleReceived, .{ router.instance, message, router.index }) else unreachable,
            .dns => unreachable,
        }
    }

    pub fn retire_queries(self: *Services, router: *Router, mode: Query.Mode) void {
        self.preferred_dns = 0;
        for (&self.queries) |*query| if (query.message != null) query.retire(router, mode, null);
    }

    pub fn restore(self: *Services, router: *Router) void {
        var next = ot_call(ot.otUdpGetSockets, .{router.instance});
        router.lock_core();
        defer router.unlock_core();
        self.maintenance_at = router.hooks.now_ms(router.hooks.context) +| 250;
        while (next != null) : (next = next.*.mNext) {
            const socket: *ot.otUdpSocket = next;
            if (socket.mHandle != null or !needs_lan(socket.mNetifId) or socket.mSockName.mPort == 0) continue;
            const entry = claim(self.udp[reserved_udp_endpoints..], router, socket) orelse {
                self.counts.full +%= 1;
                continue;
            };
            self.ensure_binding(entry);
        }
    }

    fn ensure_binding(self: *Services, entry: *Endpoint) void {
        if (entry.socket == null or entry.pcb != null) return;
        const result = bind_socket(entry);
        if (result == ot.OT_ERROR_NONE) return;
        close(entry);
        if (result == ot.OT_ERROR_ALREADY) self.counts.port_in_use +%= 1 else self.counts.no_buffer +%= 1;
    }

    pub fn reconcile(self: *Services, router: *Router, now: u64) void {
        const due = now >= self.maintenance_at;
        if (due) {
            router.lock_core();
            self.maintenance_at = now +| 250;
            for (self.udp[reserved_udp_endpoints..]) |*entry| self.ensure_binding(entry);
            for (&self.groups) |*slot| if (slot.*) |*group| group.ensure(router);
            self.listen(router);
            if (openthread.prefix_delegation and router.pd.kind == .pd) ensure_pd(router);
            router.unlock_core();
        }
        if (router.phase != .routing) return;
        if (due) {
            for (&self.registration_retry) |*slot| {
                const retry = slot.* orelse continue;
                slot.* = null;
                if (retry(router.instance)) slot.* = retry;
            }
        }
        self.sync_addresses(router, due);
        for (&self.queries) |*query| {
            if (query.message != null and now >= query.next_at) query.transmit(router, now);
        }
    }

    fn listen(self: *Services, router: *Router) void {
        if (!self.mdns_wanted or !lan_open(router) or router.dropping_input) return;
        ensure_mdns(router, &self.mdns[0], c.IPADDR_TYPE_V6);
        ensure_mdns(router, &self.mdns[1], c.IPADDR_TYPE_V4);
    }

    pub fn finish(self: *Services, router: *Router) void {
        if (openthread.prefix_delegation) stop_pd(router);
        close_mdns(router);
        for (self.groups) |entry| if (entry) |group| self.leave_groups(group.socket);
        for (&self.udp) |*endpoint| {
            if (endpoint.socket) |socket| socket.mHandle = null;
            endpoint.socket = null;
            close(endpoint);
        }
        const keep: usize = @intFromBool(self.claimed);
        self.counts.closed +%= @intCast(self.count - keep);
        self.count = keep;
        self.remaining = 0;
    }

    fn leave_groups(self: *Services, socket: *ot.otUdpSocket) void {
        for (&self.groups) |*slot| {
            const group = slot.* orelse continue;
            if (group.socket != socket) continue;
            const result = if (group.joined) lw.mld6_leavegroup_netif(group.netif, &group.address) else c.ERR_OK;
            if (result != c.ERR_OK) std.log.err("UDP multicast leave failed ({d})", .{result});
            slot.* = null;
        }
    }
};

const Binding = struct {
    local: c.ip_addr_t,
    port: u16,
    netif: ?*c.netif,
    peer: ?c.ip_addr_t = null,
    peer_port: u16 = 0,
    mdns: bool = false,
};

// The caller keeps the core lock through publication or retirement.
pub fn bind_pcb(endpoint: *Endpoint, router: *Router, binding: Binding) c.err_t {
    const pcb = endpoint.pcb orelse c.udp_new_ip_type(binding.local.type) orelse return c.ERR_MEM;
    endpoint.owner = router;
    endpoint.pcb = pcb;
    c.udp_disconnect(pcb);
    c.udp_bind_netif(pcb, binding.netif);
    if (pcb.*.local_port == 0) {
        const result = c.udp_bind(pcb, &binding.local, binding.port);
        if (result != c.ERR_OK) return result;
    }
    if (binding.peer) |*peer| {
        const result = c.udp_connect(pcb, peer, binding.peer_port);
        if (result != c.ERR_OK) return result;
    }
    if (binding.mdns) {
        pcb.*.ttl = 255;
        pcb.*.mcast_ttl = 255;
        pcb.*.flags |= c.UDP_FLAGS_MULTICAST_LOOP;
    }
    c.udp_recv(pcb, receive, endpoint);
    return c.ERR_OK;
}

pub fn close(endpoint: *Endpoint) void {
    if (endpoint.pcb == null) return;
    endpoint.generation +%= 1;
    c.udp_remove(endpoint.pcb);
    endpoint.pcb = null;
}

pub fn lan_open(router: *const Router) bool {
    return router.active and router.link_local() != null and router.backbone_record.epoch == router.seen_epoch;
}

fn from_instance(instance: *ot.otInstance) ?*Router {
    return @ptrCast(@alignCast(openthread.border_router_context(instance).*));
}

fn ot_address(address: Address) ot.otIp6Address {
    return .{ .mFields = .{ .m8 = address } };
}

fn ip4(octets: [4]u8) c.ip_addr_t {
    return .{ .type = c.IPADDR_TYPE_V4, .u_addr = .{ .ip4 = .{ .addr = @bitCast(octets) } } };
}

pub fn from_ip(address: *const c.ip_addr_t) ot.otIp6Address {
    if (address.type == c.IPADDR_TYPE_V6) return ot_address(lw.bytes(lw.ip6(address)));
    const octets: [4]u8 = @bitCast(address.u_addr.ip4.addr);
    return ot_address(.{ 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 255, 255 } ++ octets);
}

pub fn to_ip(address: ot.otIp6Address, netif: *const c.netif) c.ip_addr_t {
    const bytes = address.mFields.m8;
    const mapped = [12]u8{ 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 255, 255 };
    if (std.mem.eql(u8, bytes[0..12], &mapped)) return ip4(bytes[12..16].*);
    return lw.ip6_as_ip(lw.address(bytes, netif));
}

fn multicast(address: *const c.ip_addr_t) bool {
    if (address.type == c.IPADDR_TYPE_V6) return lw.bytes(lw.ip6(address))[0] == 0xff;
    const bytes: [4]u8 = @bitCast(address.u_addr.ip4.addr);
    return bytes[0] & 0xf0 == 0xe0;
}

fn on_link(router: *Router, address: *const c.ip_addr_t) bool {
    if (multicast(address)) return false;
    if (address.type == c.IPADDR_TYPE_V4) {
        const source = address.u_addr.ip4.addr;
        const mask = router.backbone.netmask.u_addr.ip4.addr;
        const own = router.backbone.ip_addr.u_addr.ip4.addr;
        return source != 0 and own != 0 and mask != 0 and (source & mask) == (own & mask) and
            (source | mask) != std.math.maxInt(u32);
    }
    const bytes = lw.bytes(lw.ip6(address));
    if (@import("packet.zig").link_local(bytes)) return true;
    for (&lw.prefix_list) |*prefix| {
        if (prefix.netif == router.backbone and prefix.invalidation_timer != 0 and
            std.mem.eql(u8, bytes[0..8], lw.bytes(&prefix.prefix)[0..8])) return true;
    }
    for (&router.backbone.ip6_addr, router.backbone.ip6_addr_state, router.backbone.ip6_addr_valid_life) |*local, state, life| {
        if (lw.valid(state) and life == c.IP6_ADDR_LIFE_STATIC and
            std.mem.eql(u8, bytes[0..8], lw.bytes(lw.ip6(local))[0..8])) return true;
    }
    return false;
}

// The PCB argument identifies the socket even if lwIP demultiplexes a multicast
// datagram to multiple consumers. All accounting is for this callback's copy.
fn receive(context: ?*anyopaque, pcb: [*c]c.udp_pcb, p: [*c]c.pbuf, source: [*c]const c.ip_addr_t, port: u16) callconv(.c) void {
    defer _ = c.pbuf_free(p);
    const endpoint: *Endpoint = @ptrCast(@alignCast(context.?));
    const router = endpoint.owner;
    const services = &router.services;
    const input = c.ip_data.current_input_netif;
    const backbone = input == router.backbone;
    if (!backbone and input != &router.thread) {
        services.counts.foreign_netif +%= 1;
        return;
    }

    if (router.dropping_input or !router.advertise_router.load(.acquire) or !lan_open(router)) {
        services.counts.closed +%= 1;
        return;
    }
    const length = p.*.tot_len;
    if (length > max_payload) {
        services.counts.oversized +%= 1;
        return;
    }
    const ipv6 = source.*.type == c.IPADDR_TYPE_V6;
    const invalid = switch (endpoint.kind) {
        .udp => false,
        .mdns, .dns => length < dns_header,
        .pd => !backbone or !ipv6 or port != 547 or length < 4,
    };
    if (invalid or !valid_udp_header(p, ipv6)) {
        services.counts.invalid +%= 1;
        return;
    }
    if (endpoint.kind == .mdns and !on_link(router, source)) {
        services.counts.off_link +%= 1;
        return;
    }
    const destination = &c.ip_data.current_iphdr_dest;
    const dest = from_ip(destination).mFields.m8;
    if (!backbone and (endpoint.kind != .udp or multicast(destination) or !lw.has_address(router.backbone, dest) or lw.has_address(&router.thread, dest))) {
        // OpenThread owns delivery to its sockets for local mesh destinations.
        // Its larger-scope multicast copy also reaches the lwIP Thread netif.
        services.counts.mesh_copy +%= 1;
        return;
    }
    if (openthread.multicast_forwarding) {
        const group = multicast(destination);
        const tmf = endpoint == &services.udp[4];
        const local = if (ipv6) (lw.has_address(router.backbone, dest) or (endpoint.kind == .udp and lw.has_address(&router.thread, dest))) else destination.*.u_addr.ip4.addr == router.backbone.ip_addr.u_addr.ip4.addr;
        const bound = from_ip(&pcb.*.local_ip).mFields.m8;
        const wildcard = if (ipv6) std.mem.allEqual(u8, &bound, 0) else pcb.*.local_ip.u_addr.ip4.addr == 0;
        if ((!wildcard and !std.mem.eql(u8, &bound, &dest)) or
            (if (group) !services.accepts(endpoint, dest) else !local) or
            (tmf and (!backbone or !@import("packet.zig").link_local(from_ip(source).mFields.m8) or (!group and !@import("packet.zig").link_local(dest)))) or
            (pcb.*.remote_port != 0 and (port != pcb.*.remote_port or !std.mem.eql(u8, &from_ip(source).mFields.m8, &from_ip(&pcb.*.remote_ip).mFields.m8))))
        {
            services.counts.invalid +%= 1;
            return;
        }
    }
    const offset = services.admit(endpoint, length) orelse {
        services.counts.full +%= 1;
        return;
    };
    const header: [*]const u8 = if (ipv6) @ptrCast(c.ip_data.current_ip6_header) else @ptrCast(c.ip_data.current_ip4_header);
    services.entries[(services.head + services.count) % services.entries.len] = .{
        .endpoint = endpoint,
        .generation = endpoint.generation,
        .epoch = router.backbone_record.epoch,
        .losses = router.backbone_record.losses,
        .received_ms = router.hooks.now_ms(router.hooks.context),
        .unicast = !multicast(destination),
        .info = .{
            .mSockAddr = from_ip(destination),
            .mPeerAddr = from_ip(source),
            .mSockPort = pcb.*.local_port,
            .mPeerPort = port,
            .mHopLimit = if (ipv6) header[7] else header[8],
            .flags = .{
                .is_host_interface = backbone,
                .ecn = @truncate(if (ipv6) header[1] >> 4 else header[1]),
            },
        },
        .len = length,
        .offset = offset,
    };
    const bytes = router.service_payload[offset..].ptr;
    if (c.pbuf_copy_partial(p, bytes, length, 0) != length) {
        services.counts.invalid +%= 1;
        return;
    }
    services.count += 1;
    router.hooks.wake(router.hooks.context);
}

fn valid_udp_header(p: [*c]c.pbuf, ipv6: bool) bool {
    const header_len = 8;
    const length = p.*.tot_len;
    // udp_input removes this contiguous header immediately before invoking
    // the callback. Its checksum does not check the UDP length field.
    if (c.pbuf_add_header_force(p, header_len) != 0) return false;
    const bytes: [*]const u8 = @ptrCast(p.*.payload);
    const claimed = std.mem.readInt(u16, bytes[4..6], .big);
    const has_checksum = bytes[6] != 0 or bytes[7] != 0;
    return c.pbuf_remove_header(p, header_len) == 0 and
        @as(u32, claimed) == @as(u32, length) + header_len and (!ipv6 or has_checksum);
}

pub fn new_message(router: *Router, bytes: []const u8) ?*ot.otMessage {
    const message = ot_call(ot.otUdpNewMessage, .{ router.instance, null }) orelse return null;
    if (ot_call(ot.otMessageAppend, .{ message, bytes.ptr, @as(u16, @intCast(bytes.len)) }) == ot.OT_ERROR_NONE)
        return message;
    ot_call(ot.otMessageFree, .{message});
    return null;
}

pub fn read_message(message: *const ot.otMessage, bytes: *[max_payload]u8) ?[]u8 {
    const len = ot_call(ot.otMessageGetLength, .{message});
    if (len > bytes.len or ot_call(ot.otMessageRead, .{ message, 0, bytes, len }) != len) return null;
    return bytes[0..len];
}

/// A goodbye can share its message with other records, so every multicast answer may leave.
fn is_response(bytes: []const u8) bool {
    return bytes.len >= dns_header and bytes[2] & 0x80 != 0;
}

pub fn send(endpoint: *Endpoint, netif: *c.netif, address: *const c.ip_addr_t, source: ?*const c.ip_addr_t, port: u16, bytes: []const u8) ot.otError {
    const router = endpoint.owner;
    const counts = &router.services.counts;
    if (!lan_open(router) or (router.phase != .routing and
        !(router.phase == .stopping and endpoint.kind == .mdns and multicast(address) and
            is_response(bytes) and router.withdrawal_allowed_locked())))
    {
        counts.closed +%= 1;
        return ot.OT_ERROR_DROP;
    }
    if (!multicast(address)) {
        if (router.hooks.transmit_room) |has_room| {
            if (!has_room(router.hooks.context, bytes.len)) {
                counts.no_transmit_room +%= 1;
                return ot.OT_ERROR_NO_BUFS;
            }
        }
    }
    const p = c.pbuf_alloc(c.PBUF_TRANSPORT, @intCast(bytes.len), c.PBUF_RAM);
    if (p == null) {
        counts.no_buffer +%= 1;
        return ot.OT_ERROR_NO_BUFS;
    }
    defer _ = c.pbuf_free(p);
    if (c.pbuf_take(p, bytes.ptr, @intCast(bytes.len)) != c.ERR_OK) {
        counts.no_buffer +%= 1;
        return ot.OT_ERROR_NO_BUFS;
    }
    const previous_output = router.owned_output;
    router.owned_output = p;
    defer router.owned_output = previous_output;

    const result = if (source) |local|
        c.udp_sendto_if_src(endpoint.pcb, p, address, port, netif, local)
    else
        c.udp_sendto_if(endpoint.pcb, p, address, port, netif);
    if (result == c.ERR_OK) {
        counts.sent +%= 1;
        return ot.OT_ERROR_NONE;
    }
    counts.send_failed +%= 1;
    return ot.OT_ERROR_FAILED;
}

fn endpoint_of(socket: *ot.otUdpSocket) ?*Endpoint {
    return @ptrCast(@alignCast(socket.mHandle));
}

fn udp_router() ?*Router {
    return @ptrCast(@alignCast(openthread.current_border_router_context()));
}

fn claim(entries: []Endpoint, router: *Router, socket: *ot.otUdpSocket) ?*Endpoint {
    for (entries) |*entry| {
        if (entry.socket != null) continue;
        entry.owner = router;
        entry.socket = socket;
        socket.mHandle = entry;
        return entry;
    }
    return null;
}

export fn microzig_tmf_starting(starting: bool) void {
    if (openthread.multicast_forwarding) {
        const router = udp_router() orelse return;
        router.services.multicast.tmf_starting = starting;
    }
}

export fn otPlatUdpSocket(socket: *ot.otUdpSocket) ot.otError {
    socket.mHandle = null;
    const router = udp_router() orelse {
        // Mesh-only instances of the same core have no platform network.
        if (socket.mNetifId == ot.OT_NETIF_UNSPECIFIED) socket.mNetifId = ot.OT_NETIF_THREAD_INTERNAL;
        return ot.OT_ERROR_NONE;
    };
    router.lock_core();
    defer router.unlock_core();
    if (router.phase == .stopping) return ot.OT_ERROR_INVALID_STATE;
    if (openthread.multicast_forwarding and socket.mNetifId == ot.OT_NETIF_BACKBONE and router.services.multicast.tmf_starting) {
        const tmf = &router.services.udp[4];
        if (tmf.socket == socket) {
            socket.mHandle = tmf;
            return ot.OT_ERROR_NONE;
        }
        _ = claim(router.services.udp[4..5], router, socket) orelse return ot.OT_ERROR_NO_BUFS;
        return ot.OT_ERROR_NONE;
    }
    if (socket.mNetifId != ot.OT_NETIF_UNSPECIFIED) return ot.OT_ERROR_NONE;
    if (!router.active) return ot.OT_ERROR_INVALID_STATE;
    _ = claim(router.services.udp[0..4], router, socket) orelse return ot.OT_ERROR_NO_BUFS;
    return ot.OT_ERROR_NONE;
}

fn retire(router: *Router, socket: *ot.otUdpSocket) void {
    router.services.leave_groups(socket);
    const entry = endpoint_of(socket) orelse return;
    if (openthread.multicast_forwarding and entry == &router.services.udp[4]) {
        entry.generation +%= 1;
        c.udp_recv(entry.pcb, null, null);
        c.udp_disconnect(entry.pcb);
        c.udp_bind_netif(entry.pcb, router.backbone);
        router.services.multicast.revoke();
        entry.socket = null;
        socket.mHandle = null;
        return;
    }
    close(entry);
    entry.socket = null;
    socket.mHandle = null;
    // This fixed pool entry cannot be taken by another caller under the lock.
    if (entry.reserved) entry.pcb = c.udp_new_ip_type(c.IPADDR_TYPE_V6) orelse unreachable;
}

export fn otPlatUdpClose(socket: *ot.otUdpSocket) ot.otError {
    const router = udp_router() orelse return ot.OT_ERROR_NONE;
    router.lock_core();
    defer router.unlock_core();
    retire(router, socket);
    return ot.OT_ERROR_NONE;
}

fn netif_for(router: *Router, id: ot.otNetifIdentifier) ?*c.netif {
    return switch (id) {
        ot.OT_NETIF_BACKBONE => router.backbone,
        ot.OT_NETIF_THREAD_HOST => &router.thread,
        else => null,
    };
}

fn bind_socket(entry: *Endpoint) ot.otError {
    const socket = entry.socket.?;
    const router = entry.owner;
    if (openthread.multicast_forwarding and entry == &router.services.udp[4] and
        (socket.mNetifId != ot.OT_NETIF_BACKBONE or socket.mSockName.mPort != 61631)) return ot.OT_ERROR_INVALID_ARGS;
    const peer = to_ip(socket.mPeerName.mAddress, router.backbone);
    if (peer.type != c.IPADDR_TYPE_V6) return ot.OT_ERROR_INVALID_ARGS;
    const result = bind_pcb(entry, router, .{
        .local = to_ip(socket.mSockName.mAddress, router.backbone),
        .port = socket.mSockName.mPort,
        .netif = netif_for(router, socket.mNetifId),
        .peer = if (socket.mPeerName.mPort != 0) peer else null,
        .peer_port = socket.mPeerName.mPort,
    });
    return switch (result) {
        c.ERR_OK => ot.OT_ERROR_NONE,
        c.ERR_USE => ot.OT_ERROR_ALREADY,
        c.ERR_MEM => ot.OT_ERROR_NO_BUFS,
        else => ot.OT_ERROR_FAILED,
    };
}

fn needs_lan(id: ot.otNetifIdentifier) bool {
    return id == ot.OT_NETIF_UNSPECIFIED or id == ot.OT_NETIF_BACKBONE;
}

export fn otPlatUdpBindToNetif(socket: *ot.otUdpSocket, id: ot.otNetifIdentifier) ot.otError {
    const router = udp_router() orelse return ot.OT_ERROR_INVALID_STATE;
    router.lock_core();
    defer router.unlock_core();
    if (endpoint_of(socket)) |entry| {
        if (entry.reserved) return ot.OT_ERROR_NONE;
    }
    retire(router, socket);
    if (!needs_lan(id)) return ot.OT_ERROR_NONE;
    if (!router.active or router.phase == .stopping) return ot.OT_ERROR_INVALID_STATE;
    const entry = claim(router.services.udp[reserved_udp_endpoints..], router, socket) orelse return ot.OT_ERROR_NO_BUFS;
    entry.pcb = c.udp_new_ip_type(c.IPADDR_TYPE_V6) orelse return ot.OT_ERROR_NO_BUFS;
    return ot.OT_ERROR_NONE;
}

export fn otPlatUdpBind(socket: *ot.otUdpSocket) ot.otError {
    if (!needs_lan(socket.mNetifId)) return ot.OT_ERROR_NONE;
    const entry = endpoint_of(socket) orelse return ot.OT_ERROR_INVALID_STATE;
    const router = entry.owner;
    router.lock_core();
    defer router.unlock_core();
    // The DNS client can open before DNS-SD. Keep 53 bound throughout.
    if (entry.reserved and entry.pcb.*.local_port == dns_port and socket.mSockName.mPort != dns_port) {
        for (router.services.udp[0..4]) |*other| {
            if (other.socket == null) {
                std.mem.swap([*c]c.udp_pcb, &entry.pcb, &other.pcb);
                break;
            }
        }
    }
    return bind_socket(entry);
}

export fn otPlatUdpConnect(socket: *ot.otUdpSocket) ot.otError {
    if (!needs_lan(socket.mNetifId)) return ot.OT_ERROR_NONE;
    const entry = endpoint_of(socket) orelse return ot.OT_ERROR_INVALID_STATE;
    const router = entry.owner;
    router.lock_core();
    defer router.unlock_core();
    if (router.phase == .stopping) return ot.OT_ERROR_INVALID_STATE;
    entry.generation +%= 1;
    const result = bind_socket(entry);
    if (result != ot.OT_ERROR_NONE) {
        retire(router, socket);
        socket.mSockName.mPort = 0;
    }
    return result;
}

export fn otPlatUdpSend(socket: *ot.otUdpSocket, message: *ot.otMessage, info: *const MessageInfo) ot.otError {
    const router = udp_router() orelse return ot.OT_ERROR_INVALID_STATE;
    var storage: [max_payload]u8 = undefined;
    const bytes = read_message(message, &storage) orelse return count_oversized(router);
    router.lock_core();
    if (router.phase == .stopping) {
        router.unlock_core();
        return ot.OT_ERROR_INVALID_STATE;
    }
    const netif = router.backbone;
    const dest = info.mPeerAddr.mFields.m8;
    const src = info.mSockAddr.mFields.m8;
    const scoped = dest[0] == 0xff or @import("packet.zig").link_local(dest);
    const mesh = if (router.table.lookup(dest)) |route| switch (route.via) {
        .mesh_local, .on_mesh, .external_mesh => true,
        else => false,
    } else false;
    const native = socket.mNetifId == ot.OT_NETIF_THREAD_HOST or
        (socket.mNetifId == ot.OT_NETIF_UNSPECIFIED and !info.flags.is_host_interface and
            (scoped or mesh or lw.has_address(&router.thread, dest)));
    const destination = to_ip(info.mPeerAddr, netif);
    const source = to_ip(info.mSockAddr, netif);
    const select_source = std.mem.allEqual(u8, &src, 0) or multicast(&source);
    if (!select_source and !lw.has_address(if (native) &router.thread else netif, src) and
        (@import("packet.zig").link_local(src) or !lw.has_address(if (native) netif else &router.thread, src)))
    {
        router.services.counts.foreign_netif +%= 1;
        router.unlock_core();
        return ot.OT_ERROR_DROP;
    }
    if (native) {
        router.unlock_core();
        var outgoing = info.*;
        outgoing.flags.is_host_interface = false;
        // SendDatagram prepends a header even when the IP filter rejects it.
        const copy = ot_call(ot.otMessageClone, .{message}) orelse return ot.OT_ERROR_NO_BUFS;
        const result = ot_call(openthread.abi.otUdpSendDatagram, .{ router.instance, copy, &outgoing });
        ot_call(ot.otMessageFree, .{if (result == ot.OT_ERROR_NONE) message else copy});
        return result;
    }
    const endpoint = endpoint_of(socket) orelse {
        router.unlock_core();
        return ot.OT_ERROR_INVALID_STATE;
    };
    if (endpoint.pcb == null) {
        router.unlock_core();
        return ot.OT_ERROR_NO_BUFS;
    }
    endpoint.pcb.*.tos = info.flags.ecn;
    endpoint.pcb.*.ttl = if (info.mHopLimit != 0 or info.flags.allow_zero_hop_limit) info.mHopLimit else c.UDP_TTL;
    endpoint.pcb.*.mcast_ttl = endpoint.pcb.*.ttl;
    endpoint.pcb.*.flags &= ~@as(u8, c.UDP_FLAGS_MULTICAST_LOOP);
    if (info.flags.multicast_loop) endpoint.pcb.*.flags |= c.UDP_FLAGS_MULTICAST_LOOP;
    const result = send(endpoint, netif, &destination, if (select_source) null else &source, info.mPeerPort, bytes);
    router.unlock_core();
    if (result == ot.OT_ERROR_NONE) ot_call(ot.otMessageFree, .{message});
    return result;
}

pub fn count_oversized(router: *Router) ot.otError {
    router.lock_core();
    defer router.unlock_core();
    router.services.counts.oversized +%= 1;
    return ot.OT_ERROR_NO_BUFS;
}

export fn otPlatUdpJoinMulticastGroup(socket: *ot.otUdpSocket, id: ot.otNetifIdentifier, address: *const ot.otIp6Address) ot.otError {
    const router = udp_router() orelse return ot.OT_ERROR_INVALID_STATE;
    const netif = netif_for(router, id) orelse return ot.OT_ERROR_INVALID_ARGS;
    const ip = lw.address(address.mFields.m8, netif);
    router.lock_core();
    defer router.unlock_core();
    if (address.mFields.m8[0] != 0xff) return ot.OT_ERROR_INVALID_ARGS;
    const tmf = openthread.multicast_forwarding and router.services.udp[4].socket == socket;
    const groups = if (tmf) router.services.groups[4..] else router.services.groups[0..4];
    if (openthread.multicast_forwarding) for (groups) |*slot| {
        if (slot.*) |*g| {
            if (g.socket == socket and g.netif == netif and std.mem.eql(u8, &lw.bytes(&g.address), &address.mFields.m8)) {
                g.ensure(router);
                return ot.OT_ERROR_NONE;
            }
            if (tmf) {
                router.services.multicast.revoke();
                router.services.udp[4].generation +%= 1;
                router.services.leave_groups(socket);
            }
        }
    };
    for (groups) |*slot| {
        if (slot.* != null) continue;
        if (!router.active or router.phase == .stopping) return ot.OT_ERROR_INVALID_STATE;
        slot.* = .{ .socket = socket, .netif = netif, .address = ip };
        slot.*.?.ensure(router);
        return ot.OT_ERROR_NONE;
    }
    return ot.OT_ERROR_NO_BUFS;
}

export fn otPlatUdpLeaveMulticastGroup(socket: *ot.otUdpSocket, id: ot.otNetifIdentifier, address: *const ot.otIp6Address) ot.otError {
    const router = udp_router() orelse return ot.OT_ERROR_INVALID_STATE;
    const netif = netif_for(router, id) orelse return ot.OT_ERROR_INVALID_ARGS;
    router.lock_core();
    defer router.unlock_core();
    for (&router.services.groups) |*slot| {
        const group = slot.* orelse continue;
        if (group.socket != socket or group.netif != netif or !std.mem.eql(u8, &lw.bytes(&group.address), &address.mFields.m8)) continue;
        if (openthread.multicast_forwarding and router.services.udp[4].socket == socket) router.services.multicast.revoke();
        if (group.joined and lw.mld6_leavegroup_netif(netif, &group.address) != c.ERR_OK) return ot.OT_ERROR_FAILED;
        if (openthread.multicast_forwarding) if (endpoint_of(socket)) |e| {
            e.generation +%= 1;
        };
        slot.* = null;
        return ot.OT_ERROR_NONE;
    }
    return if (openthread.multicast_forwarding) ot.OT_ERROR_NONE else ot.OT_ERROR_NOT_FOUND;
}

export fn otPlatMdnsSetListeningEnabled(instance: *ot.otInstance, enabled: bool, index: u32) ot.otError {
    const router = from_instance(instance) orelse return ot.OT_ERROR_INVALID_STATE;
    if (enabled and index != router.index) return ot.OT_ERROR_INVALID_ARGS;
    router.lock_core();
    defer router.unlock_core();
    if (enabled and (!router.active or router.phase == .stopping)) return ot.OT_ERROR_INVALID_STATE;
    if (!enabled) close_mdns(router) else {
        router.services.mdns_wanted = true;
        router.services.listen(router);
    }
    return ot.OT_ERROR_NONE;
}

extern fn microzig_room(recovery: bool) bool;

fn close_mdns(router: *Router) void {
    const endpoints = &router.services.mdns;
    const netif = router.backbone;
    if (endpoints[0].pcb != null) {
        const result = lw.mld6_leavegroup_netif(netif, &lw.address(mdns_v6, netif));
        if (result != c.ERR_OK) std.log.err("mDNS MLD leave failed ({d})", .{result});
    }
    if (endpoints[1].pcb != null) {
        const result = igmp_leavegroup_netif(netif, &mdns_v4.u_addr.ip4);
        if (result != c.ERR_OK) std.log.err("mDNS IGMP leave failed ({d})", .{result});
    }
    for (endpoints) |*endpoint| close(endpoint);
    router.services.address_count = 0;
    router.services.retry_addresses = false;
    router.services.mdns_wanted = false;
}

fn ensure_mdns(router: *Router, endpoint: *Endpoint, ip_type: u8) void {
    if (endpoint.pcb != null) return;
    endpoint.kind = .mdns;
    var any = std.mem.zeroes(c.ip_addr_t);
    any.type = ip_type;
    if (bind_pcb(endpoint, router, .{ .local = any, .port = mdns_port, .netif = router.backbone, .mdns = true }) == c.ERR_OK) {
        const netif = router.backbone;
        const result = if (ip_type == c.IPADDR_TYPE_V6)
            lw.mld6_joingroup_netif(netif, &lw.address(mdns_v6, netif))
        else
            igmp_joingroup_netif(netif, &mdns_v4.u_addr.ip4);
        if (result == c.ERR_OK) {
            router.services.retry_addresses = true;
            return;
        }
    }
    close(endpoint);
    router.services.counts.no_buffer +%= 1;
}

export fn otPlatMdnsSendMulticast(instance: *ot.otInstance, message: *ot.otMessage, _: u32) void {
    defer ot_call(ot.otMessageFree, .{message});
    const router = from_instance(instance) orelse return;
    var storage: [max_payload]u8 = undefined;
    const bytes = read_message(message, &storage) orelse {
        _ = count_oversized(router);
        return;
    };
    const v6 = lw.ip6_as_ip(lw.address(mdns_v6, router.backbone));
    router.lock_core();
    defer router.unlock_core();
    mdns_send(router, &v6, mdns_port, bytes);
    if (router.backbone.ip_addr.u_addr.ip4.addr != 0) mdns_send(router, &mdns_v4, mdns_port, bytes);
}

export fn otPlatMdnsSendUnicast(instance: *ot.otInstance, message: *ot.otMessage, address: *const ot.otPlatMdnsAddressInfo) void {
    defer ot_call(ot.otMessageFree, .{message});
    const router = from_instance(instance) orelse return;
    var storage: [max_payload]u8 = undefined;
    const bytes = read_message(message, &storage) orelse {
        _ = count_oversized(router);
        return;
    };
    const ip = to_ip(address.mAddress, router.backbone);
    router.lock_core();
    defer router.unlock_core();
    if (!on_link(router, &ip)) {
        router.services.counts.off_link +%= 1;
        return;
    }
    mdns_send(router, &ip, address.mPort, bytes);
}

fn mdns_send(router: *Router, address: *const c.ip_addr_t, port: u16, bytes: []const u8) void {
    const endpoint = &router.services.mdns[@intFromBool(address.type == c.IPADDR_TYPE_V4)];
    if (endpoint.pcb == null) {
        router.services.counts.closed +%= 1;
        return;
    }
    // The void platform API reports transport failure through the counters.
    _ = send(endpoint, router.backbone, address, null, port, bytes);
}

export fn otPlatDnsIsUpstreamQueryAvailable(instance: *ot.otInstance) bool {
    const router = from_instance(instance) orelse return false;
    router.lock_core();
    defer router.unlock_core();
    return router.phase == .routing and lan_open(router) and !router.dropping_input and Query.available();
}

export fn otPlatDnsStartUpstreamQuery(instance: *ot.otInstance, transaction: *ot.otPlatDnsUpstreamQuery, message: *const ot.otMessage) void {
    if (from_instance(instance)) |router| {
        if (otPlatDnsIsUpstreamQueryAvailable(instance)) {
            for (&router.services.queries) |*query| {
                if (query.message != null) continue;
                if (query.start(router, transaction, message)) return;
                break;
            } else {
                router.lock_core();
                router.services.counts.full +%= 1;
                router.unlock_core();
            }
        }
    }
    ot_call(ot.otPlatDnsUpstreamQueryDone, .{ instance, transaction, null });
}

export fn otPlatDnsCancelUpstreamQuery(instance: *ot.otInstance, transaction: *ot.otPlatDnsUpstreamQuery) void {
    const router = from_instance(instance) orelse return;
    if (router.dropping_input) return;
    for (&router.services.queries) |*query| {
        if (query.message != null and query.transaction == transaction) return query.retire(router, .complete, null);
    }
    // The core also cancels slots it allocated before checking availability.
    ot_call(ot.otPlatDnsUpstreamQueryDone, .{ instance, transaction, null });
}

export fn microzig_service_no_buffer(instance: *ot.otInstance) void {
    const router = from_instance(instance) orelse return;
    router.lock_core();
    defer router.unlock_core();
    router.services.counts.no_buffer +%= 1;
}

// Return true when an in-flight update still owns the advertisement.
const RegistrationRetry = *const fn (*ot.otInstance) callconv(.c) bool;

export fn microzig_retry_registration(instance: *ot.otInstance, owner: c_uint, retry: RegistrationRetry) void {
    if (from_instance(instance)) |router| router.services.registration_retry[owner] = retry;
}

export fn microzig_pending(instance: *ot.otInstance) bool {
    const router = from_instance(instance) orelse return false;
    const services = &router.services;
    return services.retry_addresses or services.registration_retry[0] != null or services.registration_retry[1] != null;
}

export fn microzig_recovering(instance: *ot.otInstance) bool {
    const router = from_instance(instance) orelse return false;
    return router.services.registration_retry[1] != null;
}

pub export fn otPlatInfraIfDhcp6PdClientSetListeningEnabled(instance: ?*ot.otInstance, enable: bool, index: u32) void {
    if (!openthread.prefix_delegation) return;
    const router = @import("infra.zig").lookup_context(instance, index) orelse return;
    router.lock_core();
    defer router.unlock_core();
    if (!enable) return stop_pd(router);
    router.pd.kind = .pd;
    ensure_pd(router);
}

fn stop_pd(router: *Router) void {
    close(&router.pd);
    router.pd.kind = .udp;
}

fn ensure_pd(router: *Router) void {
    const ep = &router.pd;
    if (ep.pcb != null) return;
    const result = bind_pcb(ep, router, .{ .local = lw.ip6_as_ip(.{}), .port = 546, .netif = router.backbone });
    if (result != c.ERR_OK) {
        close(ep);
        if (result == c.ERR_USE) router.services.counts.port_in_use +%= 1 else router.services.counts.no_buffer +%= 1;
    }
}

pub export fn otPlatInfraIfDhcp6PdClientSend(instance: ?*ot.otInstance, message: *ot.otMessage, dest: *const ot.otIp6Address, index: u32) void {
    defer ot_call(ot.otMessageFree, .{message});
    if (!openthread.prefix_delegation) return;
    const router = @import("infra.zig").lookup_context(instance, index) orelse return;
    // The client sends from its timer on the OpenThread task. Do not
    // overwrite a pending withdrawal if shutdown has already started.
    if (router.scratch != .idle) {
        router.lock_core();
        router.services.counts.closed +%= 1;
        router.unlock_core();
        return;
    }
    router.scratch = .{ .outgoing = undefined };
    defer router.scratch = .idle;
    const payload = read_message(message, router.scratch.outgoing[0..max_payload]);
    router.lock_core();
    defer router.unlock_core();
    if (router.pd.pcb == null) {
        router.services.counts.closed +%= 1;
        return;
    }
    const bytes = payload orelse {
        router.services.counts.oversized +%= 1;
        return;
    };
    const address = lw.ip6_as_ip(lw.address(dest.mFields.m8, router.backbone));
    _ = send(&router.pd, router.backbone, &address, null, 547, bytes);
}
