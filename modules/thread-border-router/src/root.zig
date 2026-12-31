//! IPv6 border routing between an OpenThread node and an Ethernet-like lwIP netif.
const boundary = @import("ot_call.zig");
const ot_call = boundary.call;
const std = @import("std");
const mc = @import("multicast.zig");
const forwarding = openthread.multicast_forwarding;
const openthread = @import("openthread");
const ot = openthread.c;
const lw = @import("lw.zig");
const c = lw.api;
const backbone_state = @import("backbone.zig");
const infra = @import("infra.zig");
const packet = @import("packet.zig");
const routes = @import("routes.zig");
const thread_netif = @import("thread_netif.zig");
const services = @import("services.zig");
const nat = @import("nat64.zig");

comptime {
    _ = nat;

    if (!openthread.border_router_services)
        @compileError("build OpenThread with border_router_services enabled for Thread border routing");
    if (!enabled(c.LWIP_UDP) or !enabled(c.LWIP_IPV4) or !enabled(c.LWIP_IGMP) or !enabled(c.LWIP_DNS) or
        !enabled(c.LWIP_NETIF_LOOPBACK) or !enabled(c.LWIP_MULTICAST_TX_OPTIONS) or
        (@hasDecl(c, "LWIP_MDNS_RESPONDER") and enabled(c.LWIP_MDNS_RESPONDER)) or enabled(c.ARP_QUEUEING) or
        !enabled(c.CHECKSUM_CHECK_UDP) or !enabled(c.CHECKSUM_GEN_UDP) or
        c.MEMP_NUM_UDP_PCB < services.reserved_udp_endpoints + services.application_udp_endpoints + 2 + 4 + @as(usize, @intFromBool(openthread.prefix_delegation)) + c.LWIP_DHCP + c.DNS_MAX_SOURCE_PORTS or
        c.MEMP_NUM_MLD6_GROUP < 2 * c.LWIP_IPV6_NUM_ADDRESSES + 24 + 2 + 4 + (if (openthread.multicast_forwarding) 76 else 0) or c.MEMP_NUM_IGMP_GROUP < 2 or
        enabled(c.IP_REASSEMBLY) or enabled(c.LWIP_IPV6_REASS) or c.LWIP_LOOPBACK_MAX_PBUFS == 0 or enabled(c.SO_REUSE_RXTOALL))
        @compileError("lwIP service options must match the Thread border router README");
    if (!@hasDecl(c, "MICROZIG_THREAD_BORDER_ROUTER_HOOKS"))
        @compileError("include LWIP_HOOK_FILENAME from lwipopts.h and include thread_border_router_hooks.h in that hook header");
    if (openthread.nat64) {
        if (!enabled(c.MICROZIG_NAT64) or
            c.UDP_LOCAL_PORT_RANGE_START != 32768 or c.UDP_LOCAL_PORT_RANGE_END != 49151 or
            c.TCP_LOCAL_PORT_RANGE_START != 32768 or c.TCP_LOCAL_PORT_RANGE_END != 49151)
            @compileError("reserve ports 49152..65535 for NAT64");
        for ([_]u16{ 0, 1023, 1024, 16383, 32767, 32768, 49150, 49151, 49152, 65535 }) |port| {
            const expected = (port & 0x3fff) + 32768;
            if (c.UDP_ENSURE_LOCAL_PORT_RANGE(port) != expected or c.TCP_ENSURE_LOCAL_PORT_RANGE(port) != 32768 + port % 16383)
                @compileError("seed UDP in 32768..49151 and TCP in 32768..49150");
            if (enabled(c.DNS_PORT_ALLOWED(port)) != (port >= 1024 and port < 49152))
                @compileError("limit randomized DNS ports to 1024..49151");
        }
    }
    if (!enabled(c.LWIP_IPV6) or !enabled(c.LWIP_IPV6_SCOPES) or !enabled(c.LWIP_IPV6_FORWARD) or
        c.LWIP_IPV6_NUM_ADDRESSES < 12 or !enabled(c.LWIP_MULTICAST_PING) or !enabled(c.LWIP_ICMP6) or
        !enabled(c.LWIP_RAW) or !enabled(c.LWIP_IPV6_MLD) or !enabled(c.LWIP_IPV6_AUTOCONFIG) or
        !enabled(c.LWIP_NETIF_EXT_STATUS_CALLBACK) or (!enabled(c.NO_SYS) and !enabled(c.LWIP_TCPIP_CORE_LOCKING)) or
        enabled(c.MEMP_MEM_MALLOC) or enabled(c.LWIP_SINGLE_NETIF) or !enabled(c.LWIP_IPV6_ADDRESS_LIFETIMES) or
        !enabled(c.LWIP_IPV6_SEND_ROUTER_SOLICIT) or !enabled(c.LWIP_ND6_ALLOW_RA_UPDATES))
        @compileError("Thread border routing requires multiple lwIP netifs and the options in its README");
    // Packets that wait for a neighbour's address hold pool buffers, and the backbone receives the
    // answer into the same pool.
    const buffers = std.math.divCeil(comptime_int, packet.mtu + c.PBUF_LINK, c.PBUF_POOL_BUFSIZE) catch unreachable;
    if (!enabled(c.LWIP_ND6_QUEUEING) or c.MEMP_NUM_ND6_QUEUE * buffers > c.PBUF_POOL_SIZE / 2)
        @compileError("MEMP_NUM_ND6_QUEUE packets of 1280 bytes may take half of PBUF_POOL_SIZE at most");
}

fn enabled(comptime option: anytype) bool {
    return if (@TypeOf(option) == bool) option else option != 0;
}

pub const Lwip = c;
pub const router_for = thread_netif.router_for;

const Packet = struct {
    const Nd = struct { source: routes.Address, epoch: u64 };
    const Kind = if (forwarding) union(enum) { mesh, nd: Nd, multicast: u64 } else union(enum) { mesh, nd: Nd };
    kind: Kind,
    len: u16,
    bytes: [@max(packet.mtu, infra.max_payload)]u8,
};

const WorkInbox = @import("inbox.zig").Inbox(Packet, 4);

pub const BorderRouter = struct {
    pub const Phase = enum { stopped, thread_only, routing, grace, stopping };
    pub const Hooks = struct {
        context: ?*anyopaque = null,
        lock: *const fn (?*anyopaque) void,
        unlock: *const fn (?*anyopaque) void,
        now_ms: *const fn (?*anyopaque) u64,
        wake: *const fn (?*anyopaque) void,
        // Called with the lwIP core locked, before allocating a backbone unicast.
        transmit_room: ?*const fn (?*anyopaque, usize) bool = null,
        lan_reset: ?*const fn (?*anyopaque, bool) void = null,
    };

    instance: *ot.otInstance,
    backbone: *c.netif,
    hooks: Hooks,
    phase: Phase = .stopped,
    thread: c.netif = undefined,
    services: services.Services = if (forwarding) undefined else .{},
    // Keep uninitialized packet storage out of the Services initializer.
    // The C6 linker places its constant copy in RAM.
    service_payload: [services.payload_capacity]u8 = undefined,
    pd: if (openthread.prefix_delegation) services.Endpoint else void = if (openthread.prefix_delegation) .{} else {},
    translator: if (openthread.nat64) nat.State else void = if (openthread.nat64) .{} else {},
    index: u8,
    raw: [*c]c.raw_pcb = null,
    owned_output: [*c]c.pbuf = null,
    original_output: c.netif_output_ip6_fn = null,
    status: c.netif_ext_callback_t = std.mem.zeroes(c.netif_ext_callback_t),
    inbox: WorkInbox = .{},
    dropping_input: bool = true,
    active: bool = false,
    // Only the OpenThread task uses this storage. Route collection ends
    // before stopping retains the withdrawal to repeat it.
    scratch: union(enum) {
        idle,
        collecting: routes.Table,
        outgoing: [packet.mtu]u8,
        withdrawal: infra.Advertisement,
    } = .idle,
    detach_started: bool = false,
    goodbye_deadline_ms: u64 = 0,
    advertise_router: std.atomic.Value(bool) = .init(false),
    detach: enum { pending, existing, complete } = .complete,
    backbone_record: backbone_state.Record = .{},
    seen_epoch: u64 = 0,
    stop_epoch: u64 = 0,
    stop_losses: u64 = 0,
    backbone_joined: bool = false,
    notified: bool = false,
    notify_at: u64 = 0,
    addresses_due: bool = false,
    groups_due: bool = true,
    groups: [24]?routes.Address = @splat(null),
    route_due: bool = true,
    route_deadline_ms: u64 = 0,
    table: routes.Table = .{},
    next_hop: c.ip6_addr_t = undefined,
    drops: struct { closed: u32 = 0, output: u32 = 0, nd_send: u32 = 0, oversized: u32 = 0, full: u32 = 0, invalid: u32 = 0, no_buffer: u32 = 0, address: u32 = 0, phase: u32 = 0, mesh: u32 = 0, filtered: u32 = 0 } = .{},

    /// Call on the OpenThread task, with the node's scope entered.
    /// The caller keeps this handle and both netifs stationary until deinit.
    pub fn init(self: *BorderRouter, instance: *ot.otInstance, backbone: *c.netif, hooks: Hooks) error{ Busy, NoBuffers, InvalidBackbone }!void {
        const owner = ot_call(openthread.border_router_context, .{instance});
        if (owner.* != null) return error.Busy;
        hooks.lock(hooks.context);
        boundary.locked();
        defer {
            boundary.unlocked();
            hooks.unlock(hooks.context);
        }
        if (thread_netif.router_for(null) != null) return error.Busy;
        if (backbone.output_ip6 == null or backbone.hwaddr_len != 6 or
            backbone.flags & (c.NETIF_FLAG_MLD6 | c.NETIF_FLAG_IGMP) != (c.NETIF_FLAG_MLD6 | c.NETIF_FLAG_IGMP)) return error.InvalidBackbone;
        self.* = .{ .instance = instance, .backbone = backbone, .hooks = hooks, .index = c.netif_get_index(backbone) };
        if (forwarding) self.services.init();
        if (c.netif_add_noaddr(&self.thread, self, thread_netif.init, c.ip6_input) == null) return error.NoBuffers;
        self.original_output = backbone.output_ip6;
        backbone.output_ip6 = infra.output;
        c.netif_add_ext_callback(&self.status, status_changed);
        self.backbone_record.admin_up = c.netif_is_up(backbone) != 0;
        self.backbone_record.carrier_up = c.netif_is_link_up(backbone) != 0;
        owner.* = self;
    }

    pub fn deinit(self: *BorderRouter) error{Busy}!void {
        if (self.phase != .stopped) return error.Busy;
        try_disable_mdns(self);
        ot_call(openthread.border_router_context, .{self.instance}).* = null;
        self.lock_core();
        defer self.unlock_core();
        self.services.finish(self);
        c.netif_remove_ext_callback(&self.status);
        self.backbone.output_ip6 = self.original_output;
        c.netif_remove(&self.thread);
    }

    pub fn start(self: *BorderRouter) (error{ Busy, OpenThread } || services.Services.ReserveError)!void {
        if (self.phase != .stopped or ot_call(ot.otIp6IsEnabled, .{self.instance}) or
            ot_call(ot.otThreadGetDeviceRole, .{self.instance}) != ot.OT_DEVICE_ROLE_DISABLED)
            return error.Busy;
        self.lock_core();
        if (!infra.setup(self)) {
            self.unlock_core();
            return error.NoBuffers;
        }
        self.services.reserve(self) catch |err| {
            self.services.finish(self);
            self.release_backbone_locked();
            self.unlock_core();
            return err;
        };
        self.seen_epoch = self.backbone_record.epoch;
        self.active = true;
        self.unlock_core();
        errdefer {
            self.lock_core();
            self.services.finish(self);
            self.release_backbone_locked();
            self.unlock_core();
        }
        try check(ot_call(ot.otBorderRoutingInit, .{ self.instance, self.index, false }));
        ot_call(ot.otIp6SetReceiveFilterEnabled, .{ self.instance, true });
        ot_call(ot.otIcmp6SetEchoMode, .{ self.instance, ot.OT_ICMP6_ECHO_HANDLER_RLOC_ALOC_ONLY });
        ot_call(ot.otIp6SetReceiveCallback, .{ self.instance, thread_netif.receive, self });
        ot_call(openthread.abi.otIp6SetAddressCallback, .{ self.instance, thread_netif.address_changed, self });
        errdefer self.remove_callbacks();
        try check(ot_call(ot.otSetStateChangedCallback, .{ self.instance, state_changed, self }));
        ot_call(ot.otSrpServerSetAutoEnableMode, .{ self.instance, true });
        errdefer ot_call(ot.otSrpServerSetEnabled, .{ self.instance, false });
        ot_call(ot.otMdnsSetAutoEnableMode, .{ self.instance, true });
        ot_call(ot.otDnssdUpstreamQuerySetEnabled, .{ self.instance, true });
        ot_call(ot.otBorderAgentSetEnabled, .{ self.instance, true });
        errdefer ot_call(ot.otBorderAgentSetEnabled, .{ self.instance, false });
        if (openthread.nat64) nat.enable(self, true);
        if (openthread.prefix_delegation) ot_call(ot.otBorderRoutingDhcp6PdSetEnabled, .{ self.instance, true });
        errdefer self.disable_extensions();
        try check(ot_call(ot.otBorderRoutingSetEnabled, .{ self.instance, true }));
        errdefer rollback(ot_call(ot.otBorderRoutingSetEnabled, .{ self.instance, false }));
        try check(ot_call(ot.otIp6SetEnabled, .{ self.instance, true }));
        errdefer {
            ot_call(openthread.abi.otIp6SetAddressCallback, .{ self.instance, null, null });
            rollback(ot_call(ot.otIp6SetEnabled, .{ self.instance, false }));
            self.clear_addresses();
        }
        try check(ot_call(ot.otThreadSetEnabled, .{ self.instance, true }));
        self.refresh_routes();
        self.services.restore(self);
        self.notify_at = 0;
        self.route_deadline_ms = 0;
        self.lock_core();
        self.set_phase(.thread_only);
        self.dropping_input = false;
        c.netif_set_up(&self.thread);
        c.netif_set_link_up(&self.thread);
        self.unlock_core();
        self.groups_due = true;
    }

    /// May be called from any task. The wake callback must never block.
    pub fn stop(self: *BorderRouter) void {
        self.lock_core();
        if (!self.dropping_input and self.inbox.stop_place == null) {
            self.stop_losses = self.backbone_record.losses;
            self.stop_epoch = self.backbone_record.epoch;
            if (forwarding) self.services.multicast.revoke();
            self.inbox.stop();
        }
        self.unlock_core();
        self.hooks.wake(self.hooks.context);
    }

    /// Drain work in queue order. Call with the node's scope entered, alongside Node.process.
    pub fn process(self: *BorderRouter) error{OpenThread}!void {
        self.lock_core();
        const now_ms = self.hooks.now_ms(self.hooks.context);
        if (self.phase != .stopped and !self.backbone_record.open() and self.backbone_record.expired(now_ms))
            self.clear_lan_locked(false);
        const record = self.backbone_record;
        const ready = self.link_local() != null;
        const stop_pending = self.inbox.stop_place != null;
        const work_count = self.inbox.count + @intFromBool(stop_pending);
        const stop_valid = self.withdrawal_allowed_locked();
        self.unlock_core();

        // A pending stop on a changed LAN must not start discovery there.
        if (self.phase != .stopped and self.phase != .stopping and !(stop_pending and !stop_valid)) {
            if (record.epoch != self.seen_epoch or (record.open() and !ready)) {
                try self.close_backbone();
                self.services.retire_queries(self, .complete);
                self.lock_core();
                self.seen_epoch = record.epoch;
                self.unlock_core();
                if (forwarding) mc.disable(self);
                self.set_phase(.thread_only);
                self.route_due = true;
            }
            if (ready) {
                if (now_ms >= self.notify_at) self.open_backbone(now_ms);
            } else if (self.notified) {
                self.set_phase(.grace);
            }
        }
        if (self.addresses_due and self.phase != .stopped and self.phase != .stopping) thread_netif.sync_addresses(self);
        if (self.groups_due and self.phase != .stopped and self.phase != .stopping) {
            self.groups_due = false;
            thread_netif.sync_groups(self);
        }
        if (forwarding) {
            if (self.route_due and self.phase == .routing) self.refresh_routes();
            mc.reconcile(self, record.losses);
        }
        // Leave work that arrived after the snapshot for the next decision.
        for (0..work_count) |_| {
            self.lock_core();
            const next = self.inbox.next();
            // Keep the original request's epoch and loss count through
            // the handoff from the inbox to the task-owned stopping phase.
            if (next) |work| {
                if (work == .stop) self.dropping_input = true;
            }
            self.unlock_core();
            const work = next orelse break;
            switch (work) {
                .packet => |p| {
                    self.deliver(p);
                    self.lock_core();
                    if (forwarding and p.kind == .multicast) self.services.multicast.pending = false;
                    self.inbox.release();
                    self.unlock_core();
                },
                .stop => try self.begin_stop(now_ms),
            }
        }
        if (openthread.nat64) nat.process(self, now_ms);
        self.services.drain(self);
        if (self.phase != .stopped and self.phase != .stopping) self.services.reconcile(self, now_ms);
        if (self.phase == .stopping) {
            self.repeat_withdrawal(now_ms);
            if (!self.detach_started) {
                if (self.scratch == .withdrawal and !self.scratch.withdrawal.started()) return;
                self.lock_core();
                const wait_for_goodbye = self.withdrawal_allowed_locked() and now_ms < self.goodbye_deadline_ms;
                self.unlock_core();
                if (wait_for_goodbye) return;
                try self.start_detach();
            }
            const complete = switch (self.detach) {
                .pending => false,
                .existing => ot_call(ot.otThreadGetDeviceRole, .{self.instance}) == ot.OT_DEVICE_ROLE_DISABLED,
                .complete => true,
            };
            if (complete and self.scratch != .withdrawal and (!forwarding or !self.services.multicast.disabling)) try self.finish_stop();
        }
        switch (self.phase) {
            .thread_only, .routing, .grace => if (self.route_due or now_ms >= self.route_deadline_ms) {
                self.refresh_routes();
                self.route_deadline_ms = now_ms +| 5000;
            },
            else => {},
        }
    }

    pub fn lock_core(self: *const BorderRouter) void {
        self.hooks.lock(self.hooks.context);
        boundary.locked();
    }

    pub fn unlock_core(self: *const BorderRouter) void {
        boundary.unlocked();
        self.hooks.unlock(self.hooks.context);
    }

    pub fn link_local(self: *const BorderRouter) ?routes.Address {
        if (!self.backbone_record.open()) return null;
        const address = lw.bytes(lw.ip6(&self.backbone.ip6_addr[0]));
        return if (packet.link_local(address) and lw.valid(self.backbone.ip6_addr_state[0])) address else null;
    }

    // The core lock covers choosing the tail, filling it and publishing it.
    pub fn enqueue(self: *BorderRouter, p: [*c]c.pbuf, kind: Packet.Kind) bool {
        const limit: u16 = if (kind == .mesh) packet.mtu else infra.max_payload;
        if (p.*.tot_len > limit) {
            self.drops.invalid +%= 1;
            return false;
        }
        const slot = self.tail() orelse return false;
        if (c.pbuf_copy_partial(p, &slot.bytes, p.*.tot_len, 0) != p.*.tot_len) {
            self.drops.invalid +%= 1;
            return false;
        }
        self.publish(slot, kind, p.*.tot_len);
        return true;
    }

    pub fn enqueue_bytes(self: *BorderRouter, bytes: []const u8, kind: Packet.Kind) void {
        const slot = self.tail() orelse return;
        @memcpy(slot.bytes[0..bytes.len], bytes);
        self.publish(slot, kind, @intCast(bytes.len));
    }

    fn tail(self: *BorderRouter) ?*Packet {
        if (self.dropping_input) {
            self.drops.phase +%= 1;
            return null;
        }
        return self.inbox.tail() orelse {
            self.drops.full +%= 1;
            return null;
        };
    }

    fn publish(self: *BorderRouter, slot: *Packet, kind: Packet.Kind, len: u16) void {
        slot.kind = kind;
        slot.len = len;
        self.inbox.commit();
        self.hooks.wake(self.hooks.context);
    }

    fn deliver(self: *BorderRouter, p: *const Packet) void {
        const bytes = p.bytes[0..p.len];
        switch (p.kind) {
            .mesh => if (self.phase != .stopped and self.phase != .stopping) {
                if (!thread_netif.send_to_mesh(self, bytes)) {
                    self.lock_core();
                    self.drops.mesh +%= 1;
                    self.unlock_core();
                }
                return;
            },
            inline else => |nd, kind| if (comptime forwarding and kind == .multicast) {
                return mc.deliver(self, nd, bytes);
            } else if (self.phase == .routing or self.phase == .grace) {
                self.lock_core();
                const current = nd.epoch == self.seen_epoch and nd.epoch == self.backbone_record.epoch;
                if (!current) self.drops.phase +%= 1;
                self.unlock_core();
                if (!current) return;
                const address: ot.otIp6Address = .{ .mFields = .{ .m8 = nd.source } };
                ot_call(ot.otPlatInfraIfRecvIcmp6Nd, .{ self.instance, self.index, &address, bytes.ptr, p.len });
                self.refresh_routes();
                return;
            },
        }
        self.lock_core();
        self.drops.phase +%= 1;
        self.unlock_core();
    }

    fn open_backbone(self: *BorderRouter, now: u64) void {
        self.notify_at = now +| 250;
        if (!self.backbone_joined) {
            self.lock_core();
            const group = lw.address(infra.all_routers, self.backbone);
            const result = lw.mld6_joingroup_netif(self.backbone, &group);
            self.unlock_core();
            if (result != c.ERR_OK) return;
            self.backbone_joined = true;
        }
        if (!self.notified) {
            if (ot_call(ot.otPlatInfraIfStateChanged, .{ self.instance, self.index, true }) != ot.OT_ERROR_NONE) return;
            self.notified = true;
        }
        self.notify_at = 0;
        if (self.phase != .routing) self.route_due = true;
        self.set_phase(.routing);
    }

    fn clear_lan_locked(self: *BorderRouter, admin_down: bool) void {
        if (forwarding) self.services.multicast.revoke();
        self.backbone_record.reset();
        if (self.hooks.lan_reset) |callback| callback(self.hooks.context, admin_down);
        self.table.remove_backbone();
        lw.nd6_cleanup_netif(self.backbone);
        if (enabled(c.LWIP_ARP)) c.etharp_cleanup_netif(self.backbone);
        for (self.backbone.ip6_addr_valid_life[1..], self.backbone.ip6_addr_state[1..], 1..) |lifetime, state, index| {
            if (lifetime != c.IP6_ADDR_LIFE_STATIC or state == c.IP6_ADDR_INVALID)
                lw.invalidate_address(self.backbone, index);
        }
        if (@hasField(c.netif, "mtu6")) self.backbone.mtu6 = self.backbone.mtu;
        lw.nd6_restart_netif(self.backbone);
    }

    fn close_backbone(self: *BorderRouter) !void {
        if (openthread.nat64) nat.clear(self);
        self.notify_at = 0;
        if (self.notified) try check(ot_call(ot.otPlatInfraIfStateChanged, .{ self.instance, self.index, false }));
        self.notified = false;
        // A manually enabled listener does not follow infra state in the core.
        if (ot_call(ot.otMdnsIsEnabled, .{self.instance})) {
            try_disable_mdns(self);
            ot_call(ot.otMdnsSetAutoEnableMode, .{ self.instance, true });
        }
        if (!self.backbone_joined) return;
        self.lock_core();
        defer self.unlock_core();
        const group = lw.address(infra.all_routers, self.backbone);
        const result = lw.mld6_leavegroup_netif(self.backbone, &group);
        self.backbone_joined = false;
        if (result != c.ERR_OK) std.log.err("leave ff02::2 failed ({d})", .{result});
    }

    fn set_phase(self: *BorderRouter, phase: Phase) void {
        self.phase = phase;
        self.advertise_router.store(phase == .routing or phase == .grace, .release);
    }

    pub fn withdrawal_allowed_locked(self: *const BorderRouter) bool {
        const record = self.backbone_record;
        return record.open() and record.epoch == self.seen_epoch and
            record.epoch == self.stop_epoch and record.losses == self.stop_losses;
    }

    fn disable_extensions(self: *BorderRouter) void {
        if (openthread.nat64) nat.enable(self, false);
        if (openthread.prefix_delegation) ot_call(ot.otBorderRoutingDhcp6PdSetEnabled, .{ self.instance, false });
    }
    fn begin_stop(self: *BorderRouter, now_ms: u64) !void {
        if (self.phase == .stopped or self.phase == .stopping) return;
        if (forwarding) mc.disable(self);
        self.set_phase(.stopping);
        self.disable_extensions();
        self.goodbye_deadline_ms = if (self.backbone_joined) now_ms +| 1500 else now_ms;
        self.detach_started = false;
        try check(ot_call(ot.otBorderRoutingSetEnabled, .{ self.instance, false }));
        ot_call(ot.otSrpServerSetEnabled, .{ self.instance, false });
        ot_call(ot.otBorderAgentEphemeralKeyStop, .{self.instance});
        ot_call(ot.otBorderAgentSetEnabled, .{ self.instance, false });
    }

    fn repeat_withdrawal(self: *BorderRouter, now_ms: u64) void {
        if (self.scratch != .withdrawal) return;
        const ad = &self.scratch.withdrawal;
        self.lock_core();
        defer self.unlock_core();
        if (!self.withdrawal_allowed_locked() or now_ms >= ad.due_ms +| 1000) {
            self.drops.phase +%= 1;
            self.scratch = .idle;
        } else if (now_ms >= ad.due_ms and
            infra.transmit_locked(self, ad.destination, ad.bytes[0..ad.length]) == ot.OT_ERROR_NONE)
        {
            ad.left -= 1;
            ad.due_ms = self.hooks.now_ms(self.hooks.context) +| infra.Advertisement.interval_ms;
            if (ad.left == 0) self.scratch = .idle;
        }
    }

    fn start_detach(self: *BorderRouter) !void {
        self.detach = .pending;
        errdefer self.detach = .complete;
        switch (ot_call(ot.otThreadDetachGracefully, .{ self.instance, detached_callback, self })) {
            ot.OT_ERROR_NONE => {},
            // OpenThread or the application may already have started detaching.
            ot.OT_ERROR_BUSY => self.detach = .existing,
            else => |result| try check(result),
        }
        self.detach_started = true;
    }

    fn detached_callback(context: ?*anyopaque) callconv(.c) void {
        const self: *BorderRouter = @ptrCast(@alignCast(context.?));
        self.detach = .complete;
    }

    fn finish_stop(self: *BorderRouter) !void {
        try self.close_backbone();
        try_disable_mdns(self);
        self.remove_callbacks();
        try check(ot_call(ot.otThreadSetEnabled, .{ self.instance, false }));
        try check(ot_call(ot.otIp6SetEnabled, .{ self.instance, false }));
        self.services.retire_queries(self, .stop);
        self.clear_addresses();
        thread_netif.clear_groups(self);
        self.lock_core();
        defer self.unlock_core();
        self.table = .{};
        lw.nd6_clear_destination_cache();
        c.netif_set_link_down(&self.thread);
        c.netif_set_down(&self.thread);
        while (self.inbox.next()) |work| {
            if (work == .packet) {
                self.inbox.release();
                self.drops.phase +%= 1;
            }
        }
        self.services.finish(self);
        self.release_backbone_locked();
        self.set_phase(.stopped);
    }

    fn clear_addresses(self: *BorderRouter) void {
        self.lock_core();
        defer self.unlock_core();
        for (0..c.LWIP_IPV6_NUM_ADDRESSES) |i| lw.invalidate_address(&self.thread, i);
    }

    fn release_backbone_locked(self: *BorderRouter) void {
        c.raw_remove(self.raw);
        self.raw = null;
        self.active = false;
    }

    fn remove_callbacks(self: *BorderRouter) void {
        ot_call(ot.otRemoveStateChangeCallback, .{ self.instance, state_changed, self });
        ot_call(ot.otIp6SetReceiveCallback, .{ self.instance, null, null });
        ot_call(openthread.abi.otIp6SetAddressCallback, .{ self.instance, null, null });
    }

    pub const test_state_changed = if (@import("builtin").is_test) state_changed else {};

    fn state_changed(flags: ot.otChangedFlags, context: ?*anyopaque) callconv(.c) void {
        const self: *BorderRouter = @ptrCast(@alignCast(context.?));
        const network = ot.OT_CHANGED_THREAD_ROLE | ot.OT_CHANGED_THREAD_PARTITION_ID |
            ot.OT_CHANGED_THREAD_ML_ADDR | ot.OT_CHANGED_THREAD_NETIF_STATE |
            ot.OT_CHANGED_THREAD_EXT_PANID | ot.OT_CHANGED_NETWORK_KEY |
            ot.OT_CHANGED_THREAD_BACKBONE_ROUTER_STATE;
        // Pause for a source-policy refresh without retiring a queued
        // packet. Delivery checks its source against the refreshed table.
        const routes_changed = ot.OT_CHANGED_THREAD_NETDATA | ot.OT_CHANGED_IP6_ADDRESS_ADDED | ot.OT_CHANGED_IP6_ADDRESS_REMOVED;
        if (forwarding and flags & (network | routes_changed) != 0) {
            self.lock_core();
            const s = &self.services.multicast;
            if (flags & network != 0) s.revoke() else s.open = false;
            self.unlock_core();
            self.hooks.wake(self.hooks.context);
        }
        self.route_due = true;
        if (flags & (ot.OT_CHANGED_IP6_MULTICAST_SUBSCRIBED | ot.OT_CHANGED_IP6_MULTICAST_UNSUBSCRIBED) != 0) self.groups_due = true;
    }

    fn refresh_routes(self: *BorderRouter) void {
        self.route_due = false;
        std.debug.assert(self.scratch == .idle);
        self.scratch = .{ .collecting = undefined };
        defer self.scratch = .idle;
        const table = &self.scratch.collecting;
        routes.collect(table, self.instance, self.phase == .routing or self.phase == .grace);
        self.lock_core();
        defer self.unlock_core();
        if (self.seen_epoch != self.backbone_record.epoch) table.remove_backbone();
        if (!self.table.equal(table)) {
            self.table = table.*;
            lw.nd6_clear_destination_cache();
        } else {
            self.table.dropped = table.dropped;
        }
    }
};

fn try_disable_mdns(self: *BorderRouter) void {
    rollback(ot_call(ot.otMdnsSetEnabled, .{ self.instance, false, 0 }));
}

fn check(result: ot.otError) error{OpenThread}!void {
    if (result != ot.OT_ERROR_NONE) {
        std.log.err("OpenThread returned {d}", .{result});
        return error.OpenThread;
    }
}

fn rollback(result: ot.otError) void {
    if (result != ot.OT_ERROR_NONE) std.log.err("OpenThread rollback failed ({d})", .{result});
}

fn status_changed(netif: [*c]c.netif, reason: c.netif_nsc_reason_t, args: [*c]const c.netif_ext_callback_args_t) callconv(.c) void {
    const self = thread_netif.router_for(netif) orelse return;
    const changed = c.LWIP_NSC_IPV4_ADDRESS_CHANGED | c.LWIP_NSC_LINK_CHANGED | c.LWIP_NSC_STATUS_CHANGED | c.LWIP_NSC_IPV6_SET | c.LWIP_NSC_IPV6_ADDR_STATE_CHANGED | c.LWIP_NSC_IPV4_SETTINGS_CHANGED;
    if (openthread.nat64 and reason & c.LWIP_NSC_IPV4_ADDRESS_CHANGED != 0) self.translator.generation +%= 1;
    if (reason & changed == 0) return;
    if (forwarding and (reason & (c.LWIP_NSC_LINK_CHANGED | c.LWIP_NSC_STATUS_CHANGED) != 0 or self.link_local() == null)) {
        self.services.multicast.revoke();
        self.services.multicast.reports_due = true;
    }
    const admin = if (reason & c.LWIP_NSC_STATUS_CHANGED != 0) args.*.status_changed.state != 0 else null;
    const carrier = if (reason & c.LWIP_NSC_LINK_CHANGED != 0) args.*.link_changed.state != 0 else null;
    if (self.backbone_record.update(admin, carrier, self.hooks.now_ms(self.hooks.context))) {
        if (self.active) {
            self.clear_lan_locked(admin == false);
        } else if (self.hooks.lan_reset) |callback| callback(self.hooks.context, admin == false);
    }
    self.hooks.wake(self.hooks.context);
}

test {
    _ = @import("inbox.zig");
    _ = backbone_state;
    _ = @import("routes.zig");
    _ = @import("packet.zig");
    _ = infra;
    std.testing.refAllDecls(BorderRouter);
    _ = @import("network_test.zig");
}

pub const Nat64Status = struct { prefix: ot.otIp6Prefix, local: bool };

pub fn nat64_status(r: *BorderRouter) ?Nat64Status {
    if (!openthread.nat64 or r.phase == .stopped or r.phase == .stopping) return null;
    var prefix: ot.otIp6Prefix = undefined;
    if (!ot_call(microzig_ot_preferred_nat64, .{ r.instance, &prefix })) return null;
    var local: ot.otIp6Prefix = undefined;
    const serving = ot_call(ot.otNat64GetTranslatorState, .{r.instance}) == ot.OT_NAT64_STATE_ACTIVE and
        ot_call(ot.otNat64GetIp6Prefix, .{ r.instance, &local }) == ot.OT_ERROR_NONE and same_prefix(prefix, local);
    return .{ .prefix = prefix, .local = serving };
}

extern fn microzig_ot_preferred_nat64(instance: *ot.otInstance, prefix: *ot.otIp6Prefix) bool;
extern fn microzig_ot_pd_prefix(instance: *ot.otInstance, prefix: *ot.otIp6Prefix) ot.otError;

fn same_prefix(a: ot.otIp6Prefix, b: ot.otIp6Prefix) bool {
    // NAT64 and OMR prefix lengths are byte aligned.
    const len = a.mLength / 8;
    return a.mLength == b.mLength and std.mem.eql(u8, a.mPrefix.mFields.m8[0..len], b.mPrefix.mFields.m8[0..len]);
}

pub fn delegated_omr(r: *BorderRouter) ?ot.otIp6Prefix {
    if (!openthread.prefix_delegation or r.phase == .stopped or r.phase == .stopping) return null;
    var pd: ot.otIp6Prefix = undefined;
    var favored: ot.otIp6Prefix = undefined;
    var preference: ot.otRoutePreference = undefined;
    if (ot_call(microzig_ot_pd_prefix, .{ r.instance, &pd }) != ot.OT_ERROR_NONE or
        ot_call(ot.otBorderRoutingGetFavoredOmrPrefix, .{ r.instance, &favored, &preference }) != ot.OT_ERROR_NONE or
        !same_prefix(pd, favored) or !ot_call(ot.otNetDataContainsOmrPrefix, .{ r.instance, &pd })) return null;
    return pd;
}
