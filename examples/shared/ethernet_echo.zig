const std = @import("std");
const microzig = @import("microzig");
const net = @import("net");

pub fn App(comptime Platform: type) type {
    return struct {
        const Queue = Platform.Queue;
        const usb_console = Platform.usb_console;
        const lwip = net.lwip;

        const log = std.log.scoped(.ethernet);

        pub const panic = microzig.panic;
        pub const std_options = microzig.std_options(.{ .log_level = .info, .logFn = uart_log, .log_scope_levels = &.{
            .{ .scope = .usb_dev, .level = .err },
            .{ .scope = .usb_ctrl, .level = .err },
            .{ .scope = .usb_cdc, .level = .err },
        } });

        var clock: Platform.Clock = undefined;
        var ethernet: Platform.Ethernet = .{};
        var nic: net.Interface = undefined;
        var rng: u32 = 0;
        var uart_ready = false;
        var uart_logs: Queue = .{};
        var poll_errors: u32 = 0;
        var active: ?*lwip.tcp_pcb = null;
        var peer_closed = false;
        // Received bytes not yet queued for sending. The receive window is only
        // reopened as bytes leave this ring, so it never holds more than TCP_WND.
        var ring: [lwip.TCP_WND]u8 = undefined;
        var ring_start: usize = 0;
        var ring_len: usize = 0;

        // The root delegates clock and board setup to the platform adapter.
        pub fn init() void {
            clock = Platform.init_clock();
        }

        pub fn main() noreturn {
            main_with(void);
        }

        pub fn main_with(comptime Work: type) noreturn {
            comptime {
                // Leave room for receive, a synchronous output copy, and TCP backpressure
                // even when both IP reassembly queues are full.
                const reass_buffers = (lwip.IP_REASSEMBLY + lwip.LWIP_IPV6_REASS) * lwip.IP_REASS_MAX_PBUFS;
                if (reass_buffers + 4 > lwip.PBUF_POOL_SIZE or lwip.TCP_QUEUE_OOSEQ != 0)
                    @compileError("The TCP echo example requires spare pbufs for Ethernet RX and TX");
            }
            Platform.setup_console();
            uart_ready = true;
            run(Work) catch |err| {
                log.err("Startup failed: {}", .{err});
                while (true) drain_logs();
            };
        }

        fn run(comptime Work: type) !noreturn {
            const chip = Platform.chip_id();
            const factory = Platform.factory_mac();
            log.info("CHIPID {x:0>8}, revision {x:0>2}", .{ chip, @as(u8, @truncate(chip)) });
            log.info("Factory MAC {x:0>2}:{x:0>2}:{x:0>2}:{x:0>2}:{x:0>2}:{x:0>2}", .{
                factory[0], factory[1], factory[2], factory[3], factory[4], factory[5],
            });
            rng = chip ^ std.mem.readInt(u32, factory[2..6], .little) ^ @as(u32, @truncate(clock.now_ms()));

            try Platform.init_ethernet(&ethernet, clock, factory);
            errdefer ethernet.deinit();
            nic = .{ .link = ethernet.link() };
            try nic.init(factory, .{ .checksum_offload = .{ .generate_ipv4 = Platform.checksum_offload.generate_ipv4, .generate_tcp = Platform.checksum_offload.generate_tcp, .check_ipv4 = true, .check_tcp = true } });
            try listen();
            log.info("TCP echo on port 7, waiting for DHCP", .{});

            var link_up = false;
            var ip: u32 = 0;
            var frames: u32 = 0;
            var activity_until: u64 = 0;
            var next_report = clock.now_ms() + 5000;
            if (Work != void) Work.start(clock, .{ .context = &nic, .function = poll_network });
            while (true) {
                poll_network(&nic);
                if (Work != void) Work.step();

                const now = clock.now_ms();
                const current_link = nic.netif.flags & lwip.NETIF_FLAG_LINK_UP != 0;
                if (current_link != link_up) {
                    link_up = current_link;
                    Platform.set_link_led(!link_up);
                    if (link_up)
                        log.info("Link up, {s} duplex", .{if (ethernet.full_duplex) "full" else "half"})
                    else
                        log.info("Link down", .{});
                }
                const current_ip = nic.netif.ip_addr.u_addr.ip4.addr;
                if (current_ip != ip) {
                    ip = current_ip;
                    log.info("IPv4 {s}", .{lwip.ipaddr_ntoa(&nic.netif.ip_addr)});
                }

                const stats = ethernet.stats();
                const new_frames = stats.rx_frames +% stats.tx_frames;
                if (new_frames != frames) {
                    frames = new_frames;
                    activity_until = now + 50;
                }
                Platform.set_activity_led(!link_up or now >= activity_until);
                if (now >= next_report) {
                    next_report = now + 5000;
                    // Repeated because a USB host may open the port at any time.
                    log.info("CHIPID {x:0>8}, link {s}, IPv4 {s}", .{ chip, if (link_up) "up" else "down", lwip.ipaddr_ntoa(&nic.netif.ip_addr) });
                    log.info("RX {} dropped {} missed {} FIFO {} swTCP {} | TX {} errors {} swTCP {} | faults {} SMI {} reset {} stop {} | poll errors {} | logs dropped {}", .{
                        stats.rx_frames,      stats.rx_dropped,    stats.rx_missed,       stats.rx_fifo_overflow, stats.rx_software_tcp,
                        stats.tx_frames,      stats.tx_errors,     stats.tx_software_tcp, stats.faults,           stats.mdio_timeouts,
                        stats.reset_timeouts, stats.stop_timeouts, poll_errors,           uart_logs.dropped,
                    });
                }
                if (usb_console == void) drain_logs();
            }
        }

        fn poll_network(context: *anyopaque) void {
            const interface: *net.Interface = @ptrCast(@alignCast(context));
            interface.poll() catch {
                // Timers and buffer allocation are retried on the next pass.
                poll_errors +%= 1;
            };
            // The same hook runs during SD command, data and card-busy waits.
            if (usb_console != void) drain_logs();
        }

        fn drain_logs() void {
            Platform.drain(&uart_logs, clock);
        }

        fn uart_log(
            comptime level: std.log.Level,
            comptime scope: @TypeOf(.enum_literal),
            comptime format: []const u8,
            args: anytype,
        ) void {
            if (!uart_ready) return;
            var buffer: [384]u8 = undefined;
            const line = std.mem.print(&buffer, "[{} ms] {s} ({s}) " ++ format ++ "\r\n", .{ clock.now_ms(), level.asText(), @tagName(scope) } ++ args) catch {
                uart_logs.dropped +%= 1;
                return;
            };
            uart_logs.enqueue(line);
        }

        fn listen() !void {
            const pcb = lwip.tcp_new_ip_type(lwip.IPADDR_TYPE_ANY) orelse return error.OutOfMemory;
            errdefer _ = lwip.tcp_close(pcb);
            if (lwip.tcp_bind(pcb, lwip.IP_ANY_TYPE, 7) != lwip.ERR_OK) return error.BindFailed;
            const listener = lwip.tcp_listen(pcb) orelse return error.OutOfMemory;
            lwip.tcp_accept(listener, accept);
        }

        fn accept(_: ?*anyopaque, pcb_c: [*c]lwip.tcp_pcb, result: lwip.err_t) callconv(.c) lwip.err_t {
            if (result != lwip.ERR_OK or pcb_c == null) return result;
            const pcb: *lwip.tcp_pcb = pcb_c;
            // A new client replaces the current one. A peer that vanished while idle
            // sends no FIN or RST, so refusing newcomers could block port 7 for good.
            if (active) |old| lwip.tcp_abort(old);
            active = pcb;
            peer_closed = false;
            ring_start = 0;
            ring_len = 0;
            lwip.tcp_arg(pcb, pcb);
            set_callbacks(pcb, true);
            return lwip.ERR_OK;
        }

        fn on_error(arg: ?*anyopaque, _: lwip.err_t) callconv(.c) void {
            if (arg == @as(?*anyopaque, active)) active = null;
        }

        fn on_receive(_: ?*anyopaque, pcb: [*c]lwip.tcp_pcb, p: [*c]lwip.pbuf, result: lwip.err_t) callconv(.c) lwip.err_t {
            if (result != lwip.ERR_OK) return result;
            if (p == null) {
                peer_closed = true;
                return send_pending(pcb);
            }
            // Refusing data would leave its retry to lwIP's 250 ms timer, so copy
            // it out and release the pbuf. The window bound makes it fit.
            const size: usize = p[0].tot_len;
            if (size > ring.len - ring_len) return lwip.ERR_MEM;
            const end = (ring_start + ring_len) % ring.len;
            const first = @min(size, ring.len - end);
            if (lwip.pbuf_copy_partial(p, &ring[end], @intCast(first), 0) != first) return lwip.ERR_BUF;
            if (lwip.pbuf_copy_partial(p, &ring[0], @intCast(size - first), @intCast(first)) != size - first) return lwip.ERR_BUF;
            ring_len += size;
            _ = lwip.pbuf_free(p);
            return send_pending(pcb);
        }

        fn on_sent(_: ?*anyopaque, pcb: [*c]lwip.tcp_pcb, _: u16) callconv(.c) lwip.err_t {
            return send_pending(pcb);
        }

        fn on_poll(_: ?*anyopaque, pcb: [*c]lwip.tcp_pcb) callconv(.c) lwip.err_t {
            return send_pending(pcb);
        }

        /// Queue as much of the ring as lwIP accepts, reopen the window by that
        /// amount, and close once the peer has closed and everything is queued.
        fn send_pending(pcb: [*c]lwip.tcp_pcb) lwip.err_t {
            var queued: usize = 0;
            while (ring_len > 0) {
                const size = @min(ring_len, ring.len - ring_start, pcb[0].snd_buf);
                if (size == 0) break;
                // ERR_MEM leaves the bytes in the ring for the next sent or poll callback.
                if (lwip.tcp_write(pcb, &ring[ring_start], @intCast(size), lwip.TCP_WRITE_FLAG_COPY) != lwip.ERR_OK) break;
                ring_start = (ring_start + size) % ring.len;
                ring_len -= size;
                queued += size;
            }
            if (queued != 0) {
                lwip.tcp_recved(pcb, @intCast(queued));
                _ = lwip.tcp_output(pcb);
            }
            if (!peer_closed or ring_len != 0) return lwip.ERR_OK;
            set_callbacks(pcb, false);
            const closed = lwip.tcp_close(pcb);
            if (closed == lwip.ERR_OK) {
                active = null;
            } else {
                // Keep the callbacks so that the poll callback retries the close.
                set_callbacks(pcb, true);
            }
            return closed;
        }

        fn set_callbacks(pcb: [*c]lwip.tcp_pcb, on: bool) void {
            lwip.tcp_err(pcb, if (on) on_error else null);
            lwip.tcp_recv(pcb, if (on) on_receive else null);
            lwip.tcp_sent(pcb, if (on) on_sent else null);
            // Retry a send that failed for lack of memory with nothing in flight.
            lwip.tcp_poll(pcb, if (on) on_poll else null, 2);
        }

        pub fn lwip_sys_now() u32 {
            return @truncate(clock.now_ms());
        }

        pub fn lwip_rand() u32 {
            rng = rng *% 1664525 +% 1013904223;
            return rng;
        }
    };
}
