//! OpenThread's command line on an ESP32-C6 that is also a Wi-Fi station, to measure what the shared
//! radio costs both networks (docs/design/thread-border-router.md, "Loss while Wi-Fi is active").
//!
//! The Thread side is `openthread_cli.zig`'s. Wi-Fi joins the access point of `-Dwifi_ssid`, gets an
//! address over DHCP and sends echo requests to its gateway. Besides OpenThread's commands:
//!
//! - `wifi on`, `wifi off`: start the station, or stop it. It is off after a reset.
//! - `load <ms> <bytes>`: one echo request of that many bytes every so many ms. `load 0 0` ends it.
//! - `counters wifi`: what happened since the last `counters wifi reset`.
//! - `stats`, `memory`: as in `openthread_cli.zig`; `memory` includes the radio heap.
//! - `crypto`: as in `openthread_cli.zig`.
const std = @import("std");
const microzig = @import("microzig");
const openthread = @import("openthread");
const crypto = openthread.crypto_provider;
const cli = @import("openthread_console").CommandLine(openthread, Board);
const MainStack = @import("stack_usage.zig").Main;
const crypto_options = @import("thread_crypto_options");
const ecc_provider = @import("ecc_provider.zig");
const ecc_binding = @import("ecc_binding.zig");
const lwip = @import("lwip/include.zig");
const lwip_exports = @import("lwip/exports.zig");
const TxGate = @import("lwip/tx_gate.zig");
const wifi_options = @import("wifi_options");

const c = lwip.c;
const hal = microzig.hal;
const portable = hal.radio.ieee802154_portable;
const rtos = hal.rtos;
const usj = hal.usb_serial_jtag;
const Flash = hal.drivers.Flash;

// No panic path may run from flash while the cache is off.
pub const panic = std.debug.no_panic;
pub const std_options = microzig.std_options(.{
    .log_level = .info,
    .log_scope_levels = &.{
        .{ .scope = .esp_radio, .level = .err },
        .{ .scope = .esp_radio_timer, .level = .err },
        .{ .scope = .esp_radio_wifi, .level = .err },
        .{ .scope = .esp_radio_osi, .level = .err },
    },
    .logFn = log,
});
pub const esp_ieee802154_portable: hal.radio.Portable802154 = .{ .wake = .cpu_interrupt_1 };
pub const ieee802154_enhanced = true;
pub const rng_sar_entropy = true;
pub const microzig_options: microzig.Options = .{
    .cpu = .{ .interrupt_stack = .{ .enable = true, .size = 8192 } },
    .interrupts = .{
        .interrupt26 = hal.radio.wifi_connect_154_interrupt_handler,
        .interrupt29 = portable.interrupt_handler,
        .interrupt30 = hal.radio.interrupt_handler,
        .interrupt31 = rtos.interrupt_handler,
    },
    .hal = .{
        .usb_serial_jtag_log_hold_size = 0,
        .rtos = .{ .enable = true, .priority_bits = 5, .preempt_same_priority_tasks_on_tick = true, .paint_stack_byte = 0xa5 },
        .radio = .{
            .radios = .{ .wifi = true, .ieee802154 = true },
            .wifi = .{ .on_packet_received = Station.receive, .on_event = Station.on_event },
        },
    },
};
/// The crypto of `openthread_cli.zig`: SHA-256 on the SHA accelerator, with a block the
/// accelerator does not finish repeated in software, and P-256 on the ECC accelerator by the
/// image's binding and secret policy (`ecc_provider.zig`), with Mbed TLS software for what that
/// path refuses or faults on.
pub const openthread_crypto: crypto.Provider = .{
    .Sha256 = crypto.BlockSha256(sha256_block),
    .p256 = .{ .multiply = ecc_provider.multiply },
    .fault_policy = .{ .sha256 = .retry_software, .p256 = .retry_software },
    .diagnostics = &crypto_diagnostics,
    .fatal = crypto_fatal,
};
var crypto_diagnostics: crypto.Diagnostics = .{};

comptime {
    _ = microzig.export_startup();
    _ = lwip_exports;
}

/// The clock of the coexistence self-tests.
pub fn init() void {
    hal.init_sequence(comptime .init_comptime(160_000_000));
}

const main_stack_len = 32 * 1024;
const sector_count = 5;
const partition_subtype: hal.partition_table.DataSubtype = @fromBackingInt(0x40);
const Store = microzig.drivers.kv_store.Store(
    Flash,
    openthread.settings.Key,
    openthread.settings.store_options(Flash, sector_count, .{}),
);

var main_stack: MainStack = undefined;
var radio: portable.Radio = .{};
var node: openthread.Node(.{ .Settings = Store }) = undefined;
/// The radios, lwIP and the tasks allocate here.
var shared_storage: [104 * 1024]u8 align(16) = undefined;
var shared_heap: hal.radio.SharedHeap = undefined;

fn now_us() u64 {
    return hal.time.get_time_since_boot().to_us();
}

/// The Wi-Fi station, its lwIP interface and the echo requests.
const Station = struct {
    /// Far longer than an attempt takes: the driver has lost track of one that still runs.
    const attempt_ms = 30_000;
    const reconnect_after_ms = 500;
    const poll_ms = 1;
    const max_echo_len = 1400;

    var wifi: hal.radio.wifi.Wifi = .{};
    var netif: c.netif = undefined;
    var attached: std.atomic.Value(bool) = .init(false);
    var gate: TxGate = .{};
    /// Under the TCP/IP core lock, as are `echo_pcb` and `echoes`.
    var frame: [1600]u8 = undefined;
    var echo_pcb: *c.raw_pcb = undefined;

    var wanted: std.atomic.Value(bool) = .init(false);
    var connected: std.atomic.Value(bool) = .init(false);
    /// The attempt to connect has ended, either way. The callback writes it after `connected`.
    var settled: std.atomic.Value(bool) = .init(false);
    /// The echo requests: their period in ms in the upper half, their size in the lower one.
    var load: std.atomic.Value(u32) = .init(0);

    /// Why the station task ended, for the task that owns the console. Zero while it runs.
    var failure: std.atomic.Value(u16) = .init(0);

    /// Written by the station task and event callbacks; read by the command line.
    const Counters = struct {
        disconnects: std.atomic.Value(u32) = .init(0),
        last_reason: std.atomic.Value(u32) = .init(0),
        /// Attempts to connect that the driver did not take.
        rejected: std.atomic.Value(u32) = .init(0),
        /// Times there was no memory to start DHCP.
        dhcp_refused: std.atomic.Value(u32) = .init(0),
        dropped: std.atomic.Value(u32) = .init(0),
    };
    var counters: Counters = .{};

    const Echoes = struct {
        sent: u32 = 0,
        refused: u32 = 0,
        answered: u32 = 0,
        trip_sum_us: u64 = 0,
        trip_max_us: u32 = 0,
        /// In every request, and a new one for each measurement: an answer to an earlier one does not count.
        id: u16 = 0x4d5a,
        /// Requests without an answer, by the low bits of their sequence number. A second answer to
        /// one does not count.
        pending: std.StaticBitSet(window) = .empty,

        const window = 4096;
    };
    var echoes: Echoes = .{};
    /// Goes on over a reconnection.
    var sequence: u16 = 0;
    var radio_base: [5]u32 = @splat(0);
    var since_us: u64 = 0;

    fn run() void {
        operate() catch |err| {
            // Leave the radio to Thread. This fails if Wi-Fi could not be initialized.
            wifi.stop() catch {};
            failure.store(@intFromError(err), .release);
        };
    }

    fn operate() !void {
        const gpa = shared_heap.heap.allocator();
        try wifi.init(gpa, .{});
        const station: hal.radio.wifi.Config.Station = .{
            .ssid = wifi_options.ssid,
            .password = wifi_options.password,
            .auth_method = comptime std.meta.stringToEnum(hal.radio.wifi.AuthMethod, wifi_options.auth).?,
        };
        try wifi.apply(.{ .sta = station });
        lwip_exports.gpa = gpa;
        c.tcpip_init(null, null);
        const any: [*c]const c.ip4_addr_t = @ptrCast(c.IP4_ADDR_ANY);
        try lwip.c_err(c.netifapi_netif_add(&netif, any, any, any, null, netif_init, c.tcpip_input));
        {
            c.LOCK_TCPIP_CORE();
            defer c.UNLOCK_TCPIP_CORE();
            echo_pcb = c.raw_new(c.IP_PROTO_ICMP) orelse return error.OutOfMemory;
            c.raw_recv(echo_pcb, receive_echo, null);
            _ = c.raw_bind(echo_pcb, c.IP4_ADDR_ANY);
        }
        attached.store(true, .release);

        while (true) {
            while (!wanted.load(.acquire)) rtos.sleep(.from_ms(20));
            try wifi.start();
            while (!wifi.get_sta_state().is_started()) rtos.sleep(.from_ms(10));
            while (wanted.load(.acquire)) {
                if (!connected.load(.acquire)) {
                    if (try attempt(station)) continue;
                    break;
                }
                gate.set_enabled(true);
                try lwip.c_err(c.netifapi_netif_common(&netif, c.netif_set_up, null));
                try lwip.c_err(c.netifapi_netif_common(&netif, c.netif_set_link_up, null));
                const turned_off = if (lwip.c_err(c.netifapi_netif_common(&netif, null, c.dhcp_start))) |_|
                    send_echoes()
                else |err| switch (err) {
                    // Traffic can hold the memory for a while. Try again with the next pass.
                    error.OutOfMemory => blk: {
                        _ = counters.dhcp_refused.fetchAdd(1, .monotonic);
                        rtos.sleep(.from_ms(reconnect_after_ms));
                        break :blk false;
                    },
                    else => return err,
                };
                try lwip.c_err(c.netifapi_netif_common(&netif, c.dhcp_release_and_stop, null));
                // Drops what still waits for ARP. A release that left after the next connection would
                // end its lease.
                try lwip.c_err(c.netifapi_netif_common(&netif, c.netif_set_down, null));
                gate.set_enabled(false);
                try lwip.c_err(c.netifapi_netif_common(&netif, c.netif_set_link_down, null));
                // Even if `wifi on` has come since.
                if (turned_off) break;
            }
            try wifi.stop();
            // An attempt can have succeeded just before the stop.
            connected.store(false, .release);
        }
    }

    /// Ask for the access point once, and wait until the driver reports how the attempt ended. False if
    /// it still runs, after `wifi off` or because the driver reports nothing: only a stop ends it then.
    fn attempt(station: hal.radio.wifi.Config.Station) !bool {
        // The driver keeps an access point that refused it on a list until this.
        wifi.apply_station_config(station) catch |err| switch (err) {
            // It has not yet left the attempt whose end it reported.
            error.WifiState => _ = counters.rejected.fetchAdd(1, .monotonic),
            else => return err,
        };
        settled.store(false, .release);
        if (wifi.connect()) |_| {
            var waited: u32 = 0;
            while (!settled.load(.acquire)) : (waited += 20) {
                if (waited >= attempt_ms or !wanted.load(.acquire)) return false;
                rtos.sleep(.from_ms(20));
            }
        } else |_| _ = counters.rejected.fetchAdd(1, .monotonic);
        if (!connected.load(.acquire)) rtos.sleep(.from_ms(reconnect_after_ms));
        return true;
    }

    /// Until the link is lost, or until `wifi off`, which returns true.
    fn send_echoes() bool {
        var current: u32 = 0;
        var next_us: u64 = 0;
        while (connected.load(.acquire)) {
            if (!wanted.load(.acquire)) return true;
            const setting = load.load(.acquire);
            const period_us = @as(u64, setting >> 16) * 1000;
            const now = now_us();
            if (setting != current) next_us = now;
            current = setting;
            if (period_us != 0 and now >= next_us and has_address()) {
                // A late request is not made up for, so that the load has no bursts.
                next_us = if (now - next_us < period_us) next_us + period_us else now + period_us;
                send_echo(@truncate(setting));
            }
            rtos.sleep(.from_ms(poll_ms));
        }
        return false;
    }

    fn has_address() bool {
        c.LOCK_TCPIP_CORE();
        defer c.UNLOCK_TCPIP_CORE();
        return c.ip_2_ip4(&netif.ip_addr).addr != 0;
    }

    const Echo = extern struct {
        type: u8,
        code: u8 = 0,
        checksum: u16 align(1) = 0,
        id: u16 align(1),
        sequence: u16 align(1),
        /// The low half of the time of sending, which the answer brings back.
        sent_us: u32 align(1),
    };

    fn send_echo(len: u16) void {
        c.LOCK_TCPIP_CORE();
        defer c.UNLOCK_TCPIP_CORE();
        const slot = sequence % Echoes.window;
        // The answer is handled under the lock too, so it cannot come before this is noted.
        if (transmit_echo(len)) {
            echoes.sent +%= 1;
            echoes.pending.set(slot);
        } else {
            echoes.refused +%= 1;
            echoes.pending.unset(slot);
        }
        sequence +%= 1;
    }

    /// Under the TCP/IP core lock.
    fn transmit_echo(len: u16) bool {
        const total: u16 = @max(len, @sizeOf(Echo));
        const packet = c.pbuf_alloc(c.PBUF_IP, total, c.PBUF_RAM) orelse return false;
        defer _ = c.pbuf_free(packet);
        const bytes = @as([*]u8, @ptrCast(packet.*.payload.?))[0..total];
        @memset(bytes, 0x5a);
        const request: Echo = .{
            .type = c.ICMP_ECHO,
            .id = std.mem.nativeToBig(u16, echoes.id),
            .sequence = std.mem.nativeToBig(u16, sequence),
            .sent_us = @truncate(now_us()),
        };
        @memcpy(bytes[0..@sizeOf(Echo)], std.mem.asBytes(&request));
        const sum = c.inet_chksum(bytes.ptr, total);
        @memcpy(bytes[2..4], std.mem.asBytes(&sum));
        var gateway: c.ip_addr_t = std.mem.zeroes(c.ip_addr_t);
        c.ip_2_ip4(&gateway).addr = c.ip_2_ip4(&netif.gw).addr;
        gateway.type = c.IPADDR_TYPE_V4;
        return c.raw_sendto(echo_pcb, packet, &gateway) == c.ERR_OK;
    }

    fn receive_echo(_: ?*anyopaque, _: [*c]c.raw_pcb, packet: [*c]c.pbuf, _: [*c]const c.ip_addr_t) callconv(.c) u8 {
        const ip_header_len = 20;
        var reply: Echo = undefined;
        if (c.pbuf_copy_partial(packet, &reply, @sizeOf(Echo), ip_header_len) != @sizeOf(Echo)) return 0;
        if (reply.type != c.ICMP_ER) return 0;
        const answered = std.mem.bigToNative(u16, reply.sequence);
        const slot = answered % Echoes.window;
        // An older request shares its slot with a later one.
        const recent = sequence -% 1 -% answered < Echoes.window;
        if (reply.id == std.mem.nativeToBig(u16, echoes.id) and recent and echoes.pending.isSet(slot)) {
            echoes.pending.unset(slot);
            const trip = @as(u32, @truncate(now_us())) -% reply.sent_us;
            echoes.answered +%= 1;
            echoes.trip_sum_us += trip;
            echoes.trip_max_us = @max(echoes.trip_max_us, trip);
        }
        _ = c.pbuf_free(packet);
        return 1;
    }

    fn on_event(event: hal.radio.wifi.Event) void {
        switch (event) {
            .StaConnected => {
                connected.store(true, .release);
                settled.store(true, .release);
            },
            .StaDisconnected => |info| {
                connected.store(false, .release);
                _ = counters.disconnects.fetchAdd(1, .monotonic);
                counters.last_reason.store(info.reason, .monotonic);
                settled.store(true, .release);
            },
            else => {},
        }
    }

    fn receive(comptime _: hal.radio.wifi.Interface, bytes: []const u8) void {
        if (!attached.load(.acquire)) return;
        const packet = c.pbuf_alloc(c.PBUF_RAW, @intCast(bytes.len), c.PBUF_POOL) orelse {
            _ = counters.dropped.fetchAdd(1, .monotonic);
            return;
        };
        if (c.pbuf_take(packet, bytes.ptr, @intCast(bytes.len)) == c.ERR_OK and
            netif.input.?(packet, &netif) == c.ERR_OK) return;
        _ = c.pbuf_free(packet);
        _ = counters.dropped.fetchAdd(1, .monotonic);
    }

    fn netif_init(ptr: [*c]c.netif) callconv(.c) c.err_t {
        const nif = &ptr[0];
        @memcpy(&nif.name, "w0");
        nif.linkoutput = output;
        nif.output = c.etharp_output;
        nif.output_ip6 = c.ethip6_output;
        nif.mtu = 1500;
        nif.flags = c.NETIF_FLAG_BROADCAST | c.NETIF_FLAG_ETHARP | c.NETIF_FLAG_ETHERNET;
        @memcpy(&nif.hwaddr, &hal.radio.read_mac(.sta));
        nif.hwaddr_len = 6;
        c.netif_set_default(nif);
        c.netif_set_up(nif);
        return c.ERR_OK;
    }

    fn output(_: [*c]c.netif, packet: [*c]c.pbuf) callconv(.c) c.err_t {
        if (!gate.enabled) return c.ERR_IF;
        const len = packet[0].tot_len;
        if (len > frame.len or c.pbuf_copy_partial(packet, &frame, len, 0) != len) return c.ERR_BUF;
        wifi.send_packet(.sta, frame[0..len]) catch return c.ERR_IF;
        return c.ERR_OK;
    }

    fn reset_counters() void {
        inline for (comptime std.meta.fieldNames(Counters)) |name| @field(counters, name).store(0, .monotonic);
        {
            c.LOCK_TCPIP_CORE();
            defer c.UNLOCK_TCPIP_CORE();
            echoes = .{ .id = echoes.id +% 1 };
        }
        radio_base = radio.coex_grant_counts().latches;
        since_us = now_us();
    }

    fn print_counters() void {
        const address: [4]u8, const echo = blk: {
            c.LOCK_TCPIP_CORE();
            defer c.UNLOCK_TCPIP_CORE();
            break :blk .{ @bitCast(c.ip_2_ip4(&netif.ip_addr).addr), echoes };
        };
        const linked = connected.load(.acquire);
        cli.out.print("connected: {}\r\naddress: {d}.{d}.{d}.{d}\r\nrssi: {d}\r\ndisconnects: {d}\r\nlast reason: {d}\r\nrejected attempts: {d}\r\nno memory for DHCP: {d}\r\n", .{
            linked,
            address[0],
            address[1],
            address[2],
            address[3],
            if (linked) wifi.get_sta_rssi() catch 0 else 0,
            counters.disconnects.load(.monotonic),
            counters.last_reason.load(.monotonic),
            counters.rejected.load(.monotonic),
            counters.dhcp_refused.load(.monotonic),
        });
        cli.out.print("sent: {d}\r\nrefused: {d}\r\nanswered: {d}\r\nmean trip: {d} us\r\nlongest trip: {d} us\r\nreceived and dropped: {d}\r\n", .{
            echo.sent,
            echo.refused,
            echo.answered,
            echo.trip_sum_us / @max(echo.answered, 1),
            echo.trip_max_us,
            counters.dropped.load(.monotonic),
        });
        // What the arbiter took from the 802.15.4 radio.
        const latches = radio.coex_grant_counts().latches;
        for (losses, latches, radio_base) |loss, latch, base|
            cli.out.print("taken from {s}: {d}\r\n", .{ loss, latch -% base });
        cli.out.print("over: {d} ms\r\nDone\r\n> ", .{(now_us() - since_us) / 1000});
    }

    /// The order of the driver's `Loss` (`hal/radio/ieee802154_coex.zig`).
    const losses = [_][]const u8{ "reception", "sent ACK", "awaited ACK", "transmission", "scan" };
};

/// USB Serial/JTAG, as the shared command line uses it. The port does not say when a host opens it.
const Board = struct {
    /// A transfer that ends in a full packet needs an empty one after it.
    var unterminated = false;

    pub fn connection() ?u32 {
        return 0;
    }

    pub const read = usj.read;

    pub fn write(bytes: []const u8) usize {
        if (bytes.len == 0 or usj.tx_fifo_full()) return 0;
        const packet = bytes[0..@min(bytes.len, 64)];
        for (packet) |byte| usj.tx_fifo_write(byte);
        unterminated = true;
        return packet.len;
    }

    pub fn flush() void {
        if (!unterminated or usj.tx_fifo_full()) return;
        usj.tx_fifo_flush();
        unterminated = false;
    }

    pub fn run_command(command: []const u8) bool {
        if (std.mem.eql(u8, command, "crypto")) {
            print_crypto();
            return true;
        }
        var words = std.mem.tokenizeScalar(u8, command, ' ');
        const first = words.next() orelse return false;
        if (std.mem.eql(u8, first, "memory")) {
            cli.out.print("main stack: {d} of {d} bytes never used\r\nradio heap: {d} of {d} bytes free\r\n", .{
                main_stack.untouched(),
                main_stack.len(),
                shared_heap.heap.free_heap(),
                shared_storage.len,
            });
        } else if (std.mem.eql(u8, first, "wifi")) {
            const word = words.next() orelse return false;
            const on = std.mem.eql(u8, word, "on");
            if (!on and !std.mem.eql(u8, word, "off")) return false;
            // Nothing is left that would do it.
            if (Station.failure.load(.acquire) != 0) {
                cli.out.write("Error 1: Failed\r\n> ");
                return true;
            }
            Station.wanted.store(on, .release);
        } else if (std.mem.eql(u8, first, "load")) {
            const period = std.fmt.parseInt(u16, words.next() orelse return false, 10) catch return false;
            const len = std.fmt.parseInt(u16, words.next() orelse return false, 10) catch return false;
            if (len > Station.max_echo_len) return false;
            Station.load.store(@as(u32, period) << 16 | len, .release);
        } else if (std.mem.eql(u8, command, "counters wifi reset") or std.mem.eql(u8, command, "counters wifi")) {
            // lwIP makes its core lock when the station task starts it.
            if (!Station.attached.load(.acquire)) {
                cli.out.write("Error 13: InvalidState\r\n> ");
                return true;
            }
            if (!std.mem.endsWith(u8, command, "reset")) {
                Station.print_counters();
                return true;
            }
            Station.reset_counters();
        } else return false;
        cli.out.write("Done\r\n> ");
        return true;
    }

    /// As `openthread_cli.zig` prints it.
    fn print_crypto() void {
        var buffer: [ecc_provider.whole.Tally.report_max]u8 = undefined;
        cli.out.write(ecc_provider.tally.report(&buffer));
        const p256 = crypto.counts(.p256);
        const sha256 = crypto.counts(.sha256);
        cli.out.print("P-256 provider: faults={d} retries={d}\r\nSHA-256 provider: faults={d} retries={d}\r\n", .{
            p256.faults, p256.retries, sha256.faults, sha256.retries,
        });
        var cost: [10]u8 = undefined;
        const secret_cost: []const u8 = if (!crypto_options.secret)
            "null"
        else if (ecc_provider.secret_max_us == ecc_binding.test_cost)
            "unmeasured"
        else
            std.fmt.bufPrint(&cost, "{d}", .{ecc_provider.secret_max_us}) catch unreachable;
        cli.out.print("P-256 binding: public_max_us={?d} secret_max_us={s} secret_qualified={} revision={?d} chip_revision={d}\r\nDone\r\n> ", .{
            crypto_options.public_max_us, secret_cost, ecc_provider.secret_qualified, crypto_options.revision, ecc_provider.chip_revision(),
        });
    }

    pub fn now_us() u64 {
        return hal.time.get_time_since_boot().to_us();
    }
};

pub fn main() void {
    run() catch |err| stop("start", @errorName(err));
}

fn run() !void {
    main_stack = .paint(@intFromPtr(microzig.utilities.end_of_stack) - main_stack_len);
    if (microzig.config.has_board and @hasDecl(microzig.board, "antenna")) {
        const antenna = @import("antenna_options").antenna;
        microzig.board.antenna.apply(@field(microzig.board.antenna.Selection, @tagName(antenna)));
    }

    shared_heap = try .init(&shared_storage);
    try hal.radio.attach_shared_heap(&shared_heap);
    try radio.init(shared_heap.heap.allocator());
    // Before `node.init` initialises the OpenThread instance, so before its first request.
    ecc_provider.start();
    try node.init(.{
        .radio = radio.ieee802154_radio(),
        .clock = hal.drivers.clock_device(),
        .flash = try init_flash(),
        .entropy = fill_random,
        .sar_entropy = hal.rng.sar_entropy,
        .eui64 = hal.efuse.read_eui64(),
        .aes = encrypt_block,
        .fatal = fatal,
    });
    openthread.cli.init(node.instance, cli.out.reply);
    _ = try rtos.spawn(shared_heap.heap.allocator(), Station.run, .{}, .{
        .name = "station",
        .priority = @fromBackingInt(2),
        .stack_size = 6144,
    });

    var report_us: u64 = 0;
    while (true) {
        cli.step(&node);
        // Thread goes on without Wi-Fi.
        const failure = Station.failure.load(.acquire);
        if (failure != 0 and now_us() >= report_us) {
            report_us = now_us() + 2_000_000;
            cli.out.print("\r\npanic: Wi-Fi station stopped: {s}\r\n", .{@errorName(@errorFromInt(failure))});
        }
    }
}

fn init_flash() !Flash {
    const flash = try hal.flash.Flash.init(.{});
    const partition = try hal.partition_table.find_data(flash, partition_subtype, "openthread") orelse
        return error.MissingSettingsPartition;
    const size = sector_count * Flash.erase_size;
    if (partition.flags != 0 or partition.size < size) return error.InvalidSettingsPartition;
    return .init(try flash.data_region(partition.offset, size));
}

fn fill_random(buffer: []u8) error{EntropyUnavailable}!void {
    try radio.entropy_fill(buffer);
}

fn encrypt_block(key: *const [16]u8, input: *const [16]u8, output: *[16]u8) !void {
    var iv: [16]u8 = @splat(0); // ECB does not use it.
    try hal.aes.crypt(key, .ecb, .encrypt, &iv, input, output);
}

fn sha256_block(state: *[8]u32, block: *const [64]u8) ?crypto.Failure {
    hal.sha.sha256_block(state, block) catch |err| switch (err) {
        error.Timeout => return .hardware_fault,
    };
    return null;
}

/// `hal.sha` has no cleanup that can fail, so nothing calls this.
fn crypto_fatal() noreturn {
    stop("OpenThread crypto", "cleanup failed");
}

/// OpenThread logs beside a live radio, so its text must not wait for the host as the USB logger does.
fn log(comptime level: std.log.Level, comptime scope: @EnumLiteral(), comptime format: []const u8, args: anytype) void {
    if (scope != .openthread) return usj.logger.log(level, scope, format, args);
    cli.out.print("[openthread] " ++ comptime level.asText() ++ ": " ++ format ++ "\r\n", args);
}

/// Say what stopped the image until the host loads another. The radios stay as they are.
fn stop(what: []const u8, reason: []const u8) noreturn {
    while (true) {
        cli.out.print("\r\npanic: {s} stopped: {s}\r\n", .{ what, reason });
        const start = now_us();
        while (now_us() -% start < 2_000_000) cli.out.send();
    }
}

fn fatal(cause: openthread.FatalCause) noreturn {
    if (cause == .reset_request) hal.system.restart(); // `reset` and `factoryreset`
    if (cause == .radio) cli.log_faults(&node.adapter);
    stop("Thread node", @tagName(cause));
}
