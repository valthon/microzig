/// Platform independent network library. Connects lwip with underlying network
/// link interface.
const std = @import("std");
const config = @import("config");
const Link = @import("link");

const assert = std.debug.assert;
fn assert_panic(ok: bool, msg: []const u8) void {
    if (!ok) @panic(msg);
}

pub const lwip = @import("lwip").c;

const log = std.log.scoped(.lwip);

/// Link drivers may transfer the TX buffer as words, as
/// `drivers/src/wireless/cyw43439/wifi.zig:as_words` does.
const tx_alignment = @alignOf(u32);

pub const Interface = struct {
    const Self = @This();

    netif: lwip.netif = .{},
    dhcp: lwip.dhcp = .{},
    link: Link,
    status_flags: u16 = 0,

    stat: struct {
        poll_count: usize = 0,
        tick_count: usize = 0,
        recv_packets: usize = 0,
        recv_bytes: usize = 0,
        send_packets: usize = 0,
        send_bytes: usize = 0,
    } = .{},

    pub const Options = struct {
        fixed: ?Fixed = null,
        checksum_offload: ChecksumOffload = .{},

        /// Each enabled field entrusts that checksum to this netif's Link.
        /// TCP flags apply to both IP versions.
        pub const ChecksumOffload = struct {
            generate_ipv4: bool = false,
            generate_tcp: bool = false,
            check_ipv4: bool = false,
            check_tcp: bool = false,

            fn software_flags(self: ChecksumOffload) u16 {
                var flags: u16 = lwip.NETIF_CHECKSUM_ENABLE_ALL;
                if (self.generate_ipv4) flags &= ~@as(u16, lwip.NETIF_CHECKSUM_GEN_IP);
                if (self.generate_tcp) flags &= ~@as(u16, lwip.NETIF_CHECKSUM_GEN_TCP);
                if (self.check_ipv4) flags &= ~@as(u16, lwip.NETIF_CHECKSUM_CHECK_IP);
                if (self.check_tcp) flags &= ~@as(u16, lwip.NETIF_CHECKSUM_CHECK_TCP);
                return flags;
            }
        };

        pub const Fixed = struct {
            ip: lwip.ip4_addr,
            netmask: lwip.ip4_addr,
            gw: lwip.ip4_addr,

            pub fn init(ip: []const u8, netmask: []const u8, gw: []const u8) !Fixed {
                return .{
                    .ip = try parse_ipv4(ip),
                    .netmask = try parse_ipv4(netmask),
                    .gw = try parse_ipv4(gw),
                };
            }
        };
    };

    pub fn init(self: *Self, mac: [6]u8, opt: Options) !void {
        // memp_init installs the statistics pointers for the global pools.
        // They remain installed even if the first netif fails to register.
        if (lwip.lwip_stats.memp[lwip.MEMP_PBUF_POOL] == null) lwip.lwip_init();
        const netif: *lwip.netif = &self.netif;

        var registered = lwip.netif_list;
        while (registered != null) : (registered = registered[0].next) {
            if (registered == netif) return error.AlreadyInitialized;
        }

        if (opt.fixed) |fixed| {
            _ = lwip.netif_add(
                netif,
                &fixed.ip,
                &fixed.netmask,
                &fixed.gw,
                null,
                c_netif_init,
                lwip.netif_input,
            ) orelse return error.OutOfMemory;
        } else {
            _ = lwip.netif_add_noaddr(
                netif,
                null,
                c_netif_init,
                lwip.netif_input,
            ) orelse return error.OutOfMemory;
        }

        errdefer lwip.netif_remove(netif);

        netif.chksum_flags = opt.checksum_offload.software_flags();
        std.mem.copyForwards(u8, &netif.hwaddr, &mac);
        lwip.netif_create_ip6_linklocal_address(netif, 1);
        netif.ip6_autoconfig_enabled = 1;
        lwip.netif_set_up(netif);
        if (opt.fixed == null) {
            lwip.dhcp_set_struct(netif, &self.dhcp);
            errdefer netif.client_data[lwip.LWIP_NETIF_CLIENT_DATA_INDEX_DHCP] = null;
            try c_err(lwip.dhcp_start(netif));
        }
        lwip.netif_set_default(netif);
        lwip.netif_set_status_callback(netif, c_on_netif_status);
        lwip.netif_set_link_callback(netif, c_on_netif_status);
    }

    // synchronously called from init (during netif_add)
    fn c_netif_init(netif_c: [*c]lwip.netif) callconv(.c) lwip.err_t {
        const netif: *lwip.netif = netif_c;
        netif.linkoutput = c_netif_linkoutput;
        netif.output = lwip.etharp_output;
        netif.output_ip6 = lwip.ethip6_output;
        netif.mtu = config.mtu;
        netif.flags = lwip.NETIF_FLAG_BROADCAST | lwip.NETIF_FLAG_ETHARP |
            lwip.NETIF_FLAG_ETHERNET | lwip.NETIF_FLAG_IGMP | lwip.NETIF_FLAG_MLD6;
        netif.hwaddr_len = lwip.ETH_HWADDR_LEN;
        return lwip.ERR_OK;
    }

    fn c_on_netif_status(netif_c: [*c]lwip.netif) callconv(.c) void {
        const netif: *lwip.netif = netif_c;
        const self: *Self = @fieldParentPtr("netif", netif);

        const new_flags: u16 = (if (self.ready()) @as(u16, 1) else 0) << 8 | netif.flags;
        if (self.status_flags == new_flags) return;
        self.status_flags = new_flags;
        log.debug("netif status callback is_link_up: {:<5} is_up: {:<5} ready: {:<5} ip: {s}", .{
            netif.flags & lwip.NETIF_FLAG_LINK_UP > 0,
            netif.flags & lwip.NETIF_FLAG_UP > 0,
            self.ready(),
            lwip.ipaddr_ntoa(&netif.ip_addr),
        });
    }

    /// Called by lwip when there is a packet to send.
    /// pbuf chain total_len is <= netif.mtu + ethernet header
    ///
    /// lwIP sends the pbuf as-is, so the caller gets it back unchanged. A
    /// single pbuf whose headroom starts word-aligned exposes it only while
    /// `send` runs. A chain, a pbuf without headroom or a misaligned one is
    /// copied after the headroom of a pool pbuf, whose payload starts aligned.
    fn c_netif_linkoutput(netif_c: [*c]lwip.netif, pbuf_c: [*c]lwip.pbuf) callconv(.c) lwip.err_t {
        const netif: *lwip.netif = netif_c;
        const frame: *lwip.pbuf = pbuf_c;
        const self: *Self = @fieldParentPtr("netif", netif);
        const headroom = config.pbuf_header_length;

        if (frame.next == null and lwip.pbuf_add_header(frame, headroom) == 0) {
            // lwIP aligns the payload offset it allocates, not that offset
            // minus the headroom, so check the exposed start.
            if (std.mem.isAligned(@intFromPtr(frame.payload), tx_alignment)) {
                defer _ = lwip.pbuf_remove_header(frame, headroom);
                return self.send_frame(frame);
            }
            _ = lwip.pbuf_remove_header(frame, headroom);
        }

        const copy: *lwip.pbuf = lwip.pbuf_alloc(
            lwip.PBUF_RAW,
            frame.tot_len + headroom,
            lwip.PBUF_POOL,
        ) orelse return lwip.ERR_MEM;
        defer _ = lwip.pbuf_free(copy);
        if (copy.next != null) {
            log.err("frame does not fit a pool pbuf tot_len: {}", .{frame.tot_len});
            return lwip.ERR_ARG;
        }
        const bytes = payload_bytes(copy);
        _ = lwip.pbuf_copy_partial(frame, bytes[headroom..].ptr, frame.tot_len, 0);
        return self.send_frame(copy);
    }

    fn send_frame(self: *Self, pbuf: *lwip.pbuf) lwip.err_t {
        self.link.vtable.send(self.link.ptr, payload_bytes(pbuf)) catch |err| {
            return switch (err) {
                error.OutOfMemory => lwip.ERR_MEM,
                error.LinkDown => lwip.ERR_IF,
                else => lwip.ERR_ARG,
            };
        };
        self.stat.send_packets +%= 1;
        self.stat.send_bytes +%= pbuf.len;
        return lwip.ERR_OK;
    }

    /// True when the interface is up, the link is up and it has an IPv4
    /// address or a valid IPv6 address beyond link-local scope.
    pub fn ready(self: *Self) bool {
        const netif = &self.netif;
        if (netif.flags & lwip.NETIF_FLAG_UP == 0 or netif.flags & lwip.NETIF_FLAG_LINK_UP == 0) {
            return false;
        }
        // lwIP keeps the IPv4 address in ip_addr and IPv6 addresses in ip6_addr.
        if (netif.ip_addr.u_addr.ip4.addr != 0) return true;
        for (netif.ip6_addr, netif.ip6_addr_state) |addr, state| {
            const first_word = std.mem.bigToNative(u32, addr.u_addr.ip6.addr[0]);
            const link_local = first_word & 0xffc0_0000 == 0xfe80_0000;
            if (state & lwip.IP6_ADDR_VALID != 0 and !link_local) return true;
        }
        return false;
    }

    /// Must be called periodically if poll is not called (e.g when using rx
    /// interrupt). Good rule of thumb seems to be every 10-50 ms.
    pub fn tick(self: *Self) void {
        self.stat.tick_count +%= 1;
        lwip.sys_check_timeouts();
    }

    /// Poll underlying link layer for data packet.
    pub fn poll(self: *Self) !void {
        self.stat.poll_count +%= 1;
        lwip.sys_check_timeouts();
        const netif = &self.netif;
        while (true) {
            // get packet buffer of the max size
            const pbuf: *lwip.pbuf = lwip.pbuf_alloc(
                lwip.PBUF_RAW,
                config.pbuf_length,
                lwip.PBUF_POOL,
            ) orelse return error.OutOfMemory;
            errdefer _ = lwip.pbuf_free(pbuf);
            assert_panic(
                pbuf.next == null and pbuf.len == pbuf.tot_len and pbuf.len == config.pbuf_length,
                "net.Interface.pool invalid pbuf allocation",
            );
            // receive into that buffer
            const rsp = try self.link.vtable.recv(self.link.ptr, payload_bytes(pbuf));
            // sync link state
            const link_state: Link.RecvResponse.LinkState =
                if (netif.flags & lwip.NETIF_FLAG_LINK_UP > 0) .up else .down;
            if (rsp.link_state != link_state) {
                switch (rsp.link_state) {
                    .up => lwip.netif_set_link_up(netif),
                    .down => lwip.netif_set_link_down(netif),
                }
            }

            if (rsp.len == 0) { // no data release packet buffer and exit loop
                _ = lwip.pbuf_free(pbuf);
                break;
            }

            if (rsp.head > pbuf.len) return error.InvalidPbufHead;
            if (rsp.len > pbuf.len - rsp.head) return error.InvalidPbufLength;
            if (lwip.pbuf_remove_header(pbuf, rsp.head) != 0) return error.InvalidPbufHead;
            pbuf.len = @intCast(rsp.len);
            pbuf.tot_len = @intCast(rsp.len);
            // Successful input takes ownership.
            try c_err(netif.input.?(pbuf, netif));
            self.stat.recv_packets +%= 1;
            self.stat.recv_bytes +%= rsp.len;

            if (rsp.next_packet_available) |next_packet_available| if (!next_packet_available) break;
        }
    }

    pub fn log_mem_stats(self: *Self) void {
        _ = self;
        const stats = lwip.lwip_stats;
        log.debug("stats mem: {}", .{stats.mem});
        log.debug("pbuf pool: {}", .{stats.memp[lwip.MEMP_PBUF_POOL].*});
        log.debug("memp upd pcb:        {}", .{stats.memp[lwip.MEMP_UDP_PCB].*});
        log.debug("memp tcp pcb:        {}", .{stats.memp[lwip.MEMP_TCP_PCB].*});
        log.debug("memp tcp listen pcb: {}", .{stats.memp[lwip.MEMP_TCP_PCB_LISTEN].*});
        log.debug("memp tcp seg:        {}", .{stats.memp[lwip.MEMP_TCP_SEG].*});
        log.debug("memp reassdata:      {}", .{stats.memp[lwip.MEMP_REASSDATA].*});
        log.debug("memp frag buf:       {}", .{stats.memp[lwip.MEMP_FRAG_PBUF].*});
        log.debug("memp igmp group:     {}", .{stats.memp[lwip.MEMP_IGMP_GROUP].*});
        log.debug("memp sys timeout:    {}", .{stats.memp[lwip.MEMP_SYS_TIMEOUT].*});
        log.debug("memp nd6 queue:      {}", .{stats.memp[lwip.MEMP_ND6_QUEUE].*});
        log.debug("memp ip6 reassdata:  {}", .{stats.memp[lwip.MEMP_IP6_REASSDATA].*});
        log.debug("memp mld6 group:     {}", .{stats.memp[lwip.MEMP_MLD6_GROUP].*});
        log.debug("memp pbuf:           {}", .{stats.memp[lwip.MEMP_PBUF].*});
    }
};

fn payload_bytes(pbuf: *lwip.pbuf) []u8 {
    return @as([*]u8, @ptrCast(pbuf.payload.?))[0..pbuf.len];
}

pub const Udp = struct {
    const Self = @This();

    pub const RecvOptions = struct {
        src: Endpoint,
        /// If udp packet is fragmented into multiple lwip packet buffers (pbuf)
        /// this will be false for all except the last fragment.
        last_fragment: bool,
    };
    const OnRecv = *const fn (*Self, []u8, RecvOptions) void;

    pcb: *lwip.udp_pcb,
    on_recv: ?OnRecv = null,

    pub fn init(nic: *Interface) !Self {
        const pcb: *lwip.udp_pcb = lwip.udp_new() orelse return error.OutOfMemory;
        lwip.udp_bind_netif(pcb, &nic.netif);
        pcb.ttl = 64;
        return .{
            .pcb = pcb,
        };
    }

    pub fn send(self: *Self, data: []const u8, target: Endpoint) !void {
        const pbuf: *lwip.pbuf = lwip.pbuf_alloc(
            lwip.PBUF_TRANSPORT,
            @intCast(data.len),
            lwip.PBUF_POOL,
        ) orelse return error.OutOfMemory;
        defer _ = lwip.pbuf_free(pbuf);
        try c_err(lwip.pbuf_take(pbuf, data.ptr, @intCast(data.len)));
        try c_err(lwip.udp_sendto(self.pcb, pbuf, &target.addr, target.port));
    }

    pub fn bind(self: *Self, port: u16, on_recv: OnRecv) !void {
        assert_panic(
            self.on_recv == null,
            "net.Udp.bind already bound",
        );
        try c_err(lwip.udp_bind(self.pcb, lwip.IP_ADDR_ANY, port));
        self.on_recv = on_recv;
        lwip.udp_recv(self.pcb, Self.c_on_recv, self);
    }

    fn c_on_recv(
        ptr: ?*anyopaque,
        _: [*c]lwip.udp_pcb,
        pbuf_c: [*c]lwip.pbuf,
        addr_c: [*c]const lwip.ip_addr,
        port: u16,
    ) callconv(.c) void {
        var pbuf: *lwip.pbuf = pbuf_c;
        const addr: lwip.ip_addr = addr_c[0];
        const self: *Self = @ptrCast(@alignCast(ptr.?));
        defer _ = lwip.pbuf_free(pbuf_c);

        while (true) {
            const last_fragment = pbuf.next == null;
            self.on_recv.?(self, payload_bytes(pbuf), .{
                .last_fragment = last_fragment,
                .src = .{ .addr = addr, .port = port },
            });
            if (last_fragment) break;
            pbuf = pbuf.next;
        }
    }
};

pub const tcp = struct {
    pub fn connect(nic: *Interface, conn: *Connection, target: *Endpoint) !void {
        if (conn.pcb != null or conn.state == .open) return Error.AlreadyConnected;
        if (conn.state != .closed) return Error.AlreadyConnecting;
        conn.nic = nic;

        const pcb: *lwip.tcp_pcb = lwip.tcp_new() orelse return Error.OutOfMemory;
        lwip.tcp_arg(pcb, conn);
        lwip.tcp_err(pcb, Connection.c_on_err);

        errdefer _ = lwip.tcp_close(pcb);
        try c_err(lwip.tcp_connect(pcb, &target.addr, target.port, Connection.c_on_connect));
        conn.state = .connecting;
    }

    pub const Connection = struct {
        const Self = @This();

        const State = enum {
            closed,
            connecting,
            open,
        };

        const OnClose = *const fn (*Self, Error) void;
        const OnRecv = *const fn (*Self, []u8) void;
        const OnSent = *const fn (*Self, u16) void;
        const OnConnect = *const fn (*Self) void;

        nic: ?*Interface = null,
        pcb: ?*lwip.tcp_pcb = null,
        state: State = .closed,
        on_close: ?OnClose = null,
        on_recv: ?OnRecv = null,
        on_sent: ?OnSent = null,
        on_connect: ?OnConnect = null,
        /// Set while `on_recv` runs: `close` marks the receive loop's
        /// stack flag, so the loop stops without touching the wrapper again.
        /// `close` also uses it to tell whether lwIP has yet to credit a FIN.
        receive_closed: ?*bool = null,

        fn open(self: *Self, pcb: *lwip.tcp_pcb) void {
            assert(self.nic != null);
            lwip.tcp_bind_netif(pcb, &self.nic.?.netif);
            lwip.tcp_arg(pcb, self);
            lwip.tcp_recv(pcb, c_on_recv);
            lwip.tcp_sent(pcb, c_on_sent);
            lwip.tcp_err(pcb, c_on_err);
            self.pcb = pcb;
            self.state = .open;
            if (self.on_connect) |cb| cb(self);
        }

        fn c_on_err(ptr: ?*anyopaque, ce: lwip.err_t) callconv(.c) void {
            const self: *Self = @ptrCast(@alignCast(ptr.?));
            // The corresponding pcb is already freed when this callback is called!
            // https://www.nongnu.org/lwip/2_1_x/group__tcp__raw.html#gae1346c4e34d3bc7c01e1b47142ab3121
            self.pcb = null;
            if (self.state != .closed) {
                self.state = .closed;
                if (self.on_close) |cb| cb(self, to_error(ce) orelse return);
            }
        }

        fn c_on_connect(
            ptr: ?*anyopaque,
            c_pcb: [*c]lwip.tcp_pcb,
            ce: lwip.err_t,
        ) callconv(.c) lwip.err_t {
            if (ce != lwip.ERR_OK) return ce; // it is always 0
            const self: *Self = @ptrCast(@alignCast(ptr.?));
            if (self.pcb != null) {
                lwip.tcp_abort(c_pcb);
                return lwip.ERR_ABRT;
            }
            assert_panic(
                self.pcb == null and self.state == .connecting,
                "net.tcp.Connection.c_on_connect invalid state",
            );
            self.open(c_pcb);
            return lwip.ERR_OK;
        }

        fn c_on_recv(
            ptr: ?*anyopaque,
            _: [*c]lwip.tcp_pcb,
            c_pbuf: [*c]lwip.pbuf,
            ce: lwip.err_t,
        ) callconv(.c) lwip.err_t {
            const self: *Self = @ptrCast(@alignCast(ptr.?));
            if (c_pbuf == null) {
                // peer clean close received
                var ret: lwip.err_t = lwip.ERR_OK;
                if (self.pcb != null) {
                    self.close() catch |err| {
                        log.warn("c_on_recv close unexpected {}", .{err});
                        ret = lwip.ERR_ABRT;
                    };
                    if (self.on_close) |cb| cb(self, Error.EndOfStream);
                }
                return ret;
            }
            defer _ = lwip.pbuf_free(c_pbuf);

            if (to_error(ce)) |err| {
                if (self.on_close) |cb| cb(self, err);
                return lwip.ERR_OK;
            }

            // Credit the window before on_recv runs: tcp_close resets the
            // connection and drops queued output if received data is still
            // uncredited, and on_recv may close.
            const pcb = self.pcb orelse return lwip.ERR_OK;
            lwip.tcp_recved(pcb, c_pbuf.*.tot_len);
            var closed = false;
            self.receive_closed = &closed;
            var pbuf: *lwip.pbuf = c_pbuf;
            while (true) {
                if (self.on_recv) |cb| cb(self, payload_bytes(pbuf));
                // Once on_recv has closed this connection the wrapper may
                // already be freed or reused, so it is not touched again.
                if (closed) return lwip.ERR_OK;
                if (pbuf.next == null) break;
                pbuf = pbuf.next;
            }
            self.receive_closed = null;
            return lwip.ERR_OK;
        }

        /// Receive callback of a PCB that `close` detached while lwIP had
        /// yet to credit a FIN: closes the PCB once the FIN arrives.
        fn c_close_on_fin(
            _: ?*anyopaque,
            c_pcb: [*c]lwip.tcp_pcb,
            c_pbuf: [*c]lwip.pbuf,
            _: lwip.err_t,
        ) callconv(.c) lwip.err_t {
            const pcb: *lwip.tcp_pcb = c_pcb;
            if (c_pbuf != null) {
                // No data follows a FIN, but credit and drop any like lwIP's
                // default receive callback does.
                lwip.tcp_recved(pcb, c_pbuf.*.tot_len);
                _ = lwip.pbuf_free(c_pbuf);
                return lwip.ERR_OK;
            }
            lwip.tcp_recv(pcb, null);
            if (to_error(lwip.tcp_close(pcb))) |err| {
                log.err("deferred tcp close failed {}", .{err});
                lwip.tcp_abort(pcb);
                return lwip.ERR_ABRT;
            }
            return lwip.ERR_OK;
        }

        fn c_on_sent(ptr: ?*anyopaque, _: [*c]lwip.tcp_pcb, n: u16) callconv(.c) lwip.err_t {
            const self: *Self = @ptrCast(@alignCast(ptr.?));
            if (self.on_sent) |cb| cb(self, n);
            return lwip.ERR_OK;
        }

        /// Copies `bytes` into the send queue. An error means nothing was
        /// queued, so the same bytes can be sent again.
        pub fn send(self: *Self, bytes: []const u8) !void {
            const pcb = self.pcb orelse return Error.NotConnected;
            // tcp_write takes a u16 length.
            const len = std.math.cast(u16, bytes.len) orelse return Error.BufferError;
            try c_err(lwip.tcp_write(pcb, bytes.ptr, len, lwip.TCP_WRITE_FLAG_COPY));
            // The bytes stay queued if output fails; lwIP's slow timer and
            // incoming segments call tcp_output again.
            if (to_error(lwip.tcp_output(pcb))) |err| log.debug("tcp output deferred {}", .{err});
        }

        /// The wrapper gets no further callbacks for this connection and can
        /// be reused once `close` returns, although lwIP keeps the PCB until
        /// the FIN exchange ends.
        pub fn close(self: *Self) !void {
            const pcb = self.pcb orelse return Error.NotConnected;
            // A closing PCB can still report acknowledged data or a reset.
            lwip.tcp_arg(pcb, null);
            lwip.tcp_recv(pcb, null);
            lwip.tcp_sent(pcb, null);
            lwip.tcp_err(pcb, null);
            self.pcb = null;
            self.state = .closed;
            const receiving = self.receive_closed;
            self.receive_closed = null;
            if (receiving) |flag| flag.* = true;
            if (receiving != null and pcb.state == lwip.CLOSE_WAIT) {
                // lwIP enters CLOSE_WAIT before handing over data that came
                // with a FIN, and credits the FIN to the window only after
                // on_recv returns (src/core/tcp_in.c:529-541), so tcp_close
                // would still reset the connection. lwIP reports the FIN to
                // the receive callback right after crediting it.
                lwip.tcp_recv(pcb, c_close_on_fin);
                return;
            }
            c_err(lwip.tcp_close(pcb)) catch |err| {
                lwip.tcp_abort(pcb);
                return err;
            };
        }

        /// Number of bytes currently available in the TCP send buffer for a
        /// given TCP connection.
        pub fn send_buffer(self: *Self) u16 {
            const pcb = self.pcb orelse return lwip.TCP_SND_BUF;
            return lwip.tcp_sndbuf(pcb);
        }

        pub fn limits(self: *Self) void {
            log.debug(
                "tcp limits current snd_buf: {}, max snd_buf: {}, mss: {}, wnd: {}, snd_queuelen: {}",
                .{
                    self.send_buffer(),
                    lwip.TCP_SND_BUF,
                    lwip.TCP_MSS,
                    lwip.TCP_WND,
                    lwip.TCP_SND_QUEUELEN,
                },
            );
        }
    };

    pub const Server = struct {
        const Self = @This();

        const OnAccept = *const fn () ?*Connection;

        nic: *Interface,
        on_accept: OnAccept,
        pcb: ?*lwip.tcp_pcb = null,

        pub fn bind(self: *Self, port: u16) !void {
            const pcb: *lwip.tcp_pcb = lwip.tcp_new() orelse return Error.OutOfMemory;

            errdefer _ = lwip.tcp_close(pcb);
            try c_err(lwip.tcp_bind(pcb, lwip.IP_ADDR_ANY, port));
            const listener = lwip.tcp_listen(pcb) orelse return Error.OutOfMemory;
            lwip.tcp_arg(listener, self);
            lwip.tcp_accept(listener, c_on_accept);
            self.pcb = listener;
        }

        fn c_on_accept(
            ptr: ?*anyopaque,
            pcb: [*c]lwip.tcp_pcb,
            ce: lwip.err_t,
        ) callconv(.c) lwip.err_t {
            const self: *Self = @ptrCast(@alignCast(ptr.?));
            if (to_error(ce)) |err| {
                log.warn("c_on_accept {}", .{err});
                return lwip.ERR_OK;
            }
            var conn = self.on_accept() orelse {
                lwip.tcp_abort(pcb);
                return lwip.ERR_ABRT;
            };
            conn.nic = self.nic;
            conn.open(pcb);
            return lwip.ERR_OK;
        }
    };
};

pub const Endpoint = struct {
    addr: lwip.ip_addr = .{},
    port: u16 = 0,

    pub fn format(self: Endpoint, writer: anytype) !void {
        var buf: [lwip.IPADDR_STRLEN_MAX]u8 = undefined;
        const text = lwip.ipaddr_ntoa_r(&self.addr, &buf, buf.len) orelse unreachable;
        const address = std.mem.sliceTo(text, 0);
        if (self.addr.type == lwip.IPADDR_TYPE_V6) {
            try writer.print("[{s}]:{d}", .{ address, self.port });
        } else {
            try writer.print("{s}:{d}", .{ address, self.port });
        }
    }

    pub fn parse(ip: []const u8, port: u16) !Endpoint {
        var target: Endpoint = .{ .port = port };
        var buf: [lwip.IPADDR_STRLEN_MAX]u8 = undefined;
        const text = try terminate_ip_text(ip, &buf);
        if (lwip.ipaddr_aton(text.ptr, &target.addr) != 1) return error.IpAddrParse;
        return target;
    }
};

fn parse_ipv4(ip: []const u8) error{IpAddrParse}!lwip.ip4_addr {
    var buf: [lwip.IPADDR_STRLEN_MAX]u8 = undefined;
    var addr: lwip.ip4_addr = undefined;
    const text = try terminate_ip_text(ip, &buf);
    if (lwip.ip4addr_aton(text.ptr, &addr) != 1) return error.IpAddrParse;
    return addr;
}

fn terminate_ip_text(ip: []const u8, buf: *[lwip.IPADDR_STRLEN_MAX]u8) error{IpAddrParse}![:0]const u8 {
    if (ip.len >= buf.len or std.mem.findScalar(u8, ip, 0) != null) return error.IpAddrParse;
    @memcpy(buf[0..ip.len], ip);
    buf[ip.len] = 0;
    return buf[0..ip.len :0];
}

pub const Error = error{
    /// Out of memory error.
    OutOfMemory,
    /// Buffer error.
    BufferError,
    /// Timeout.
    Timeout,
    /// Routing problem.
    Routing,
    /// Operation in progress
    InProgress,
    /// Illegal value.
    IllegalValue,
    /// Operation would block.
    WouldBlock,
    /// Address in use.
    AddressInUse,
    /// Already connecting.
    AlreadyConnecting,
    /// Conn already established.
    AlreadyConnected,
    /// Not connected.
    NotConnected,
    /// Low-level netif error
    LowlevelInterfaceError,
    /// Connection aborted.
    ConnectionAborted,
    /// Connection reset.
    ConnectionReset,
    /// Connection closed.
    ConnectionClosed,
    /// Illegal argument.
    IllegalArgument,
    /// All other errors.
    Unknown,
    /// Clean tcp close.
    EndOfStream,
};

fn to_error(e: lwip.err_t) ?Error {
    return switch (e) {
        lwip.ERR_OK => null,
        lwip.ERR_MEM => Error.OutOfMemory,
        lwip.ERR_BUF => Error.BufferError,
        lwip.ERR_TIMEOUT => Error.Timeout,
        lwip.ERR_RTE => Error.Routing,
        lwip.ERR_INPROGRESS => Error.InProgress,
        lwip.ERR_VAL => Error.IllegalValue,
        lwip.ERR_WOULDBLOCK => Error.WouldBlock,
        lwip.ERR_USE => Error.AddressInUse,
        lwip.ERR_ALREADY => Error.AlreadyConnecting,
        lwip.ERR_ISCONN => Error.AlreadyConnected,
        lwip.ERR_CONN => Error.NotConnected,
        lwip.ERR_IF => Error.LowlevelInterfaceError,
        lwip.ERR_ABRT => Error.ConnectionAborted,
        lwip.ERR_RST => Error.ConnectionReset,
        lwip.ERR_CLSD => Error.ConnectionClosed,
        lwip.ERR_ARG => Error.IllegalArgument,
        else => Error.Unknown,
    };
}

fn c_err(res: anytype) Error!void {
    switch (@TypeOf(res)) {
        lwip.err_t => return to_error(res) orelse return,
        lwip.u8_t => if (res != 0) {
            return Error.Unknown;
        },
        else => @compileError("unknown type"),
    }
}

export fn lwip_lock_interrupts(were_enabled: *bool) void {
    _ = were_enabled;
}

export fn lwip_unlock_interrupts(enable: bool) void {
    _ = enable;
}

export fn lwip_assert(msg: [*c]const u8, file: [*c]const u8, line: c_int) void {
    log.err("assert: {s} in file: {s}, line: {}", .{ msg, file, line });
    @panic("lwip assert");
}

export fn lwip_diag(msg: [*c]const u8, file: [*c]const u8, line: c_int) void {
    log.debug("{s} in file: {s}, line: {}", .{ msg, file, line });
}
