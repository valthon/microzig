//! ESP32-C6 coexistence radio and Wi-Fi station for an OpenThread application.
const std = @import("std");
const microzig = @import("microzig");
const openthread = @import("openthread");
const MainStack = @import("stack_usage.zig").Main;
const lwip = @import("lwip/include.zig");
const lwip_exports = @import("lwip/exports.zig");
const lwip_input = @import("lwip/input.zig");
const wifi_options = @import("wifi_options");

const c = lwip.c;
const hal = microzig.hal;
const portable = hal.radio.ieee802154_portable;
const rtos = hal.rtos;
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
    .logFn = @import("root").log,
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
            .wifi = .{ .on_packet_received = receive, .on_event = on_event },
        },
    },
};
pub const openthread_crypto: openthread.Crypto = .{
    .sha256_block = hal.sha.sha256_block,
    .p256_multiply = multiply_p256,
};

comptime {
    _ = microzig.export_startup();
    _ = lwip_exports;
}

/// The clock of the coexistence self-tests.
pub fn init() void {
    hal.init_sequence(comptime .init_comptime(160_000_000));
}

const sector_count = 5;
const partition_subtype: hal.partition_table.DataSubtype = @fromBackingInt(0x40);
const Store = microzig.drivers.kv_store.Store(
    Flash,
    openthread.settings.Key,
    openthread.settings.store_options(Flash, sector_count, .{}),
);

pub var radio: portable.Radio = .{};
pub var node: openthread.Node(.{ .Settings = Store }) = undefined;
/// The radios, lwIP and the tasks allocate here.
pub var shared_heap: hal.radio.SharedHeap = undefined;

pub fn now_us() u64 {
    return hal.time.get_time_since_boot().to_us();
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

fn multiply_p256(scalar: [32]u8, point: openthread.Crypto.Point) openthread.Crypto.MultiplyError!openthread.Crypto.Point {
    const product = try hal.ecc.multiply_constant_latency(.p256, scalar, .{ .x = point.x, .y = point.y });
    return .{ .x = product.x, .y = product.y };
}

fn on_event(event: hal.radio.wifi.Event) void {
    switch (event) {
        .StaConnected => {
            connected.store(true, .release);
            settled.store(true, .release);
        },
        .StaDisconnected => |info| {
            connected.store(false, .release);
            _ = disconnect_event.fetchAdd(1, .release);
            _ = counters.disconnects.fetchAdd(1, .monotonic);
            counters.last_reason.store(info.reason, .monotonic);
            settled.store(true, .release);
        },
        else => {},
    }
}

fn receive(comptime _: hal.radio.wifi.Interface, bytes: []const u8) void {
    if (!attached.load(.acquire)) {
        if (openthread.multicast_forwarding) lwip_input.Station.refuse(&station_rx.phase, bytes);
        return;
    }
    const result = if (openthread.multicast_forwarding) lwip_input.post(&station_rx, &netif, bytes, submit_frame) else lwip_input.deliver(&netif, bytes);
    if (result != c.ERR_OK) _ = counters.dropped.fetchAdd(1, .monotonic);
}

fn netif_init(ptr: [*c]c.netif) callconv(.c) c.err_t {
    const nif = &ptr[0];
    @memcpy(&nif.name, "w0");
    nif.linkoutput = transmit;
    nif.output = c.etharp_output;
    nif.output_ip6 = c.ethip6_output;
    nif.mtu = 1500;
    nif.flags = c.NETIF_FLAG_BROADCAST | c.NETIF_FLAG_ETHARP | c.NETIF_FLAG_ETHERNET | c.NETIF_FLAG_MLD6;
    if (openthread.border_router_services) nif.flags |= c.NETIF_FLAG_IGMP;
    @memcpy(&nif.hwaddr, &hal.radio.read_mac(.sta));
    nif.hwaddr_len = 6;
    c.netif_set_default(nif);
    nif.ip6_autoconfig_enabled = 1;
    c.netif_create_ip6_linklocal_address(nif, 1);
    c.netif_set_up(nif);
    return c.ERR_OK;
}

fn transmit(_: [*c]c.netif, packet: [*c]c.pbuf) callconv(.c) c.err_t {
    if (c.netif_is_link_up(&netif) == 0 or c.netif_is_up(&netif) == 0) return c.ERR_IF;
    const len = packet[0].tot_len;
    if (len > frame.len or c.pbuf_copy_partial(packet, &frame, len, 0) != len) return c.ERR_BUF;
    wifi.send_packet(.sta, frame[0..len]) catch return c.ERR_IF;
    return c.ERR_OK;
}

const Startup = @import("thread_wifi_startup.zig");
const Search = @import("thread_wifi_search.zig").Search;
extern const microzig_heap_start: u8;
pub var stack: MainStack = undefined;
pub var wifi: hal.radio.wifi.Wifi = .{};
pub var netif: c.netif = undefined;
pub var wanted: std.atomic.Value(bool) = .init(true);
pub var carrier: std.atomic.Value(bool) = .init(false);
pub var connected: std.atomic.Value(bool) = .init(false);
var settled: std.atomic.Value(bool) = .init(false);
var attached: std.atomic.Value(bool) = .init(false);
var disconnect_event: std.atomic.Value(u32) = .init(0);
var initial: std.atomic.Value(Startup.Result) = .init(.pending);
var driver_ready: std.atomic.Value(bool) = .init(false);
pub var failure: std.atomic.Value(u16) = .init(0);
/// A bench image can make the access point seem gone, with every scan still done.
const absent: ?*const std.atomic.Value(bool) = if (@hasDecl(@import("root"), "access_point_absent")) &@import("root").access_point_absent else null;
var frame: [1600]u8 = undefined;
pub var counters: struct {
    disconnects: std.atomic.Value(u32) = .init(0),
    last_reason: std.atomic.Value(u32) = .init(0),
    rejected: std.atomic.Value(u32) = .init(0),
    scan_errors: std.atomic.Value(u32) = .init(0),
    dhcp_refused: std.atomic.Value(u32) = .init(0),
    /// From the last connect request to its result, or to the end of the wait for one.
    connect_us: std.atomic.Value(u32) = .init(0),
    dropped: std.atomic.Value(u32) = .init(0),
} = .{};

// Release the returned heap descriptor before initializing the radios.
noinline fn attach_heap(heap: []align(16) u8) !void {
    // TLSF construction has its own large temporary free lists.
    shared_heap = try @call(.never_inline, hal.radio.SharedHeap.init, .{heap});
    try hal.radio.attach_shared_heap(&shared_heap);
}

pub fn setup(heap: []align(16) u8, stack_len: usize, priority: rtos.Priority, config: hal.radio.wifi.InitConfig, comptime service: ?fn (bool) void, comptime interval_ms: u32) !void {
    const bottom = @intFromPtr(microzig.utilities.end_of_stack) - stack_len;
    if (bottom < @intFromPtr(&microzig_heap_start)) return error.MainStackOverlapsStaticRam;
    stack = .paint(bottom);
    if (microzig.config.has_board and @hasDecl(microzig.board, "antenna")) {
        const antenna = @import("antenna_options").antenna;
        microzig.board.antenna.apply(@field(microzig.board.antenna.Selection, @tagName(antenna)));
    }
    try attach_heap(heap);
    const allocator = shared_heap.heap.allocator();
    try radio.init(allocator);
    try node.init(.{
        .radio = radio.ieee802154_radio(),
        .clock = hal.drivers.clock_device(),
        .flash = try init_flash(),
        .entropy = fill_random,
        .sar_entropy = hal.rng.sar_entropy,
        .eui64 = hal.efuse.read_eui64(),
        .aes = encrypt_block,
        .fatal = @import("root").radio_fatal,
    });
    _ = try rtos.spawn(allocator, struct {
        fn run(wifi_config: hal.radio.wifi.InitConfig) void {
            station(wifi_config, service, interval_ms) catch |err| failure.store(@intFromError(err), .release);
        }
    }.run, .{config}, .{ .name = "station", .priority = priority, .stack_size = 6144 });
    try Startup.wait_for_driver(struct {
        pub fn time_us() u64 {
            return now_us();
        }
        pub fn ready() !bool {
            const err = failure.load(.acquire);
            if (err != 0) return @errorFromInt(err);
            return driver_ready.load(.acquire);
        }
        pub fn serve() void {
            radio.service_coex_lifecycle();
        }
        pub fn sleep_ms(ms: u32) void {
            rtos.sleep(.from_ms(ms));
        }
    });
    const deadline = now_us() + Startup.wait_us;
    while (Startup.wait(initial.load(.acquire), now_us(), deadline)) rtos.sleep(.from_ms(10));
}

fn station(config: hal.radio.wifi.InitConfig, comptime service: ?fn (bool) void, comptime interval_ms: u32) !void {
    const allocator = shared_heap.heap.allocator();
    try wifi.init(allocator, config);
    const credentials: hal.radio.wifi.Config.Station = .{
        .ssid = wifi_options.ssid,
        .password = wifi_options.password,
        .auth_method = comptime std.meta.stringToEnum(hal.radio.wifi.AuthMethod, wifi_options.auth).?,
    };
    try wifi.apply(.{ .sta = credentials });
    lwip_exports.gpa = allocator;
    c.tcpip_init(null, null);
    const any: [*c]const c.ip4_addr_t = @ptrCast(c.IP4_ADDR_ANY);
    try lwip.c_err(c.netifapi_netif_add(&netif, any, any, any, null, netif_init, c.tcpip_input));
    attached.store(true, .release);
    try wifi.start();
    const start_deadline = now_us() + Startup.wait_us;
    while (!wifi.get_sta_state().is_started()) {
        if (now_us() >= start_deadline) return error.WifiStartTimeout;
        rtos.sleep(.from_ms(10));
    }
    driver_ready.store(true, .release);

    var search: Search = switch (config.country_info) {
        .auto => .{ .first_channel = 1, .channel_count = 11 },
        .manual => |country| .{ .first_channel = country.start_channel, .channel_count = country.total_channel_number },
    };
    while (true) {
        if (!wanted.load(.acquire)) {
            disconnect(false);
            search.forget_refusals();
            rtos.sleep(.from_ms(20));
            continue;
        }
        var associated = connected.load(.acquire);
        if (!associated) {
            const channel = search.next();
            if (!heard(channel)) {
                const rest = search.missed();
                if (search.swept()) _ = initial.cmpxchgStrong(.pending, .failed, .release, .monotonic);
                // Thread has not started before the first result.
                if (initial.load(.acquire) != .pending) sleep_while_wanted(rest);
                continue;
            }
            if (!wanted.load(.acquire) or is_absent()) continue; // changed during the scan
            var found = credentials;
            found.channel = channel;
            associated = attempt(found);
            if (associated) search.joined(channel);
        }
        _ = initial.cmpxchgStrong(.pending, if (associated) .success else .failed, .release, .monotonic);
        if (associated and wanted.load(.acquire)) {
            set_link(true);
            while (connected.load(.acquire) and wanted.load(.acquire) and !is_absent()) {
                if (service) |poll| poll(true);
                rtos.sleep(.from_ms(interval_ms));
            }
            set_link(false);
            if (service) |poll| poll(false);
        }
        disconnect(!settled.load(.acquire));
        sleep_while_wanted(if (associated) 500 else search.refused());
    }
}

fn sleep_while_wanted(ms: u32) void {
    const deadline = now_us() + @as(u64, ms) * 1000;
    while (wanted.load(.acquire) and now_us() < deadline) rtos.sleep(.from_ms(10));
}

fn is_absent() bool {
    return if (absent) |flag| flag.load(.acquire) else false;
}

/// Whether the access point answers on this channel. 802.15.4 keeps its share of the radio.
fn heard(channel: u8) bool {
    var results = wifi.scan(.{
        .ssid = if (is_absent()) "no such access point" else wifi_options.ssid ++ "",
        .channel = channel,
        .type = .{ .active = .{ .min = .from_ms(0), .max = .from_ms(120) } },
    }) catch |err| {
        std.log.warn("Wi-Fi scan: {s}", .{@errorName(err)});
        _ = counters.scan_errors.fetchAdd(1, .monotonic);
        return false;
    };
    return @import("thread_wifi_search.zig").heard(&results, &counters.scan_errors);
}

fn attempt(credentials: hal.radio.wifi.Config.Station) bool {
    wifi.apply_station_config(credentials) catch |err| {
        std.log.warn("Wi-Fi station config: {s}", .{@errorName(err)});
        _ = counters.rejected.fetchAdd(1, .monotonic);
        return false;
    };
    settled.store(false, .release);
    const requested = now_us();
    wifi.connect() catch {
        settled.store(true, .release);
        _ = counters.rejected.fetchAdd(1, .monotonic);
        return false;
    };
    const deadline = now_us() + Startup.wait_us;
    while (!settled.load(.acquire) and wanted.load(.acquire) and now_us() < deadline) rtos.sleep(.from_ms(10));
    counters.connect_us.store(@truncate(now_us() - requested), .monotonic);
    return connected.load(.acquire);
}

fn disconnect(cancel_attempt: bool) void {
    const previous = disconnect_event.load(.acquire);
    if (!connected.load(.acquire) and (!cancel_attempt or settled.load(.acquire))) return;
    wifi.disconnect() catch |err| {
        if (err != error.WifiNotConnected and disconnect_event.load(.acquire) == previous)
            std.log.warn("Wi-Fi disconnect: {s}", .{@errorName(err)});
        return;
    };
    const deadline = now_us() + 500_000;
    while (disconnect_event.load(.acquire) == previous and
        (connected.load(.acquire) or (cancel_attempt and !settled.load(.acquire))) and
        now_us() < deadline) rtos.sleep(.from_ms(10));
}

fn set_link(up: bool) void {
    c.LOCK_TCPIP_CORE();
    defer c.UNLOCK_TCPIP_CORE();
    if (up) c.netif_set_link_up(&netif) else c.netif_set_link_down(&netif);
    carrier.store(up, .release);
}

// This station outlives router stop and restart, including posted input.
pub var station_rx: lwip_input.Station = .{};
extern fn ethernet_input(p: [*c]c.pbuf, n: [*c]c.netif) c.err_t;
fn station_input(p: [*c]c.pbuf, n: [*c]c.netif) callconv(.c) c.err_t {
    const cost = lwip_input.charge(@as([*]const u8, @ptrCast(p.*.payload))[0..p.*.len], p.*.tot_len);
    defer _ = station_rx.outstanding.fetchSub(cost, .monotonic);
    const r = @import("thread_border_router").router_for(n) orelse return ethernet_input(p, n);
    const old = r.services.multicast.physical_input;
    r.services.multicast.physical_input = p;
    defer r.services.multicast.physical_input = old;
    return ethernet_input(p, n);
}

fn submit_frame(p: *c.pbuf, n: *c.netif) c.err_t {
    if (c.LWIP_TCPIP_CORE_LOCKING_INPUT != 0 or c.PBUF_POOL_BUFSIZE != 256) @compileError("station input requires queued 256-byte buffers");
    return c.tcpip_inpkt(p, n, station_input);
}
