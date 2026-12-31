//! Wi-Fi station under a steady load: a 1400-byte echo request to the gateway every 10 ms.
//!
//! The station joins the access point of `-Dwifi_ssid`, then measures in rounds of 30 s and prints
//! one ROUND line for each, forever. `sent` counts the requests that the driver took. `no_memory`
//! and `refused` count the others: no packet buffer, or an error of the driver (`error` is the last
//! one). `mean_tx_us` is the time from the request to the driver's report that the access point has
//! it, and `mean_trip_us` the time to the answer. An ALIVE line comes every 5 s.
//!
//! `bench_wifi_echo_coex` is the same station in an image that also has the 802.15.4 radio, which it
//! turns on for some of the rounds (`i154=`).
const std = @import("std");
const root = @import("root");
const microzig = @import("microzig");
const wifi_options = @import("wifi_options");
const lwip = @import("lwip/include.zig");
const lwip_exports = @import("lwip/exports.zig");
const TxGate = @import("lwip/tx_gate.zig");

const c = lwip.c;
const hal = microzig.hal;
const rtos = hal.rtos;
const coex = @hasDecl(root, "wifi_echo_coex");

pub const panic = microzig.panic;
pub const std_options = microzig.std_options(.{
    .log_level = .info,
    .log_scope_levels = &.{
        .{ .scope = .esp_radio, .level = .err },
        .{ .scope = .esp_radio_timer, .level = .err },
        .{ .scope = .esp_radio_wifi, .level = .err },
        .{ .scope = .esp_radio_osi, .level = .err },
    },
    .logFn = hal.usb_serial_jtag.logger.log,
});
pub const microzig_options: microzig.Options = .{
    .cpu = .{ .interrupt_stack = .{ .enable = true, .size = 8192 } },
    .interrupts = .{
        .interrupt30 = hal.radio.interrupt_handler,
        .interrupt31 = rtos.interrupt_handler,
    },
    .hal = .{
        .rtos = .{ .enable = true, .priority_bits = 5 },
        .radio = .{ .wifi = wifi_callbacks },
    },
};
pub const wifi_callbacks: hal.radio.wifi.Options = .{
    .on_packet_received = receive,
    .on_packet_transmitted = transmitted,
    .on_event = on_event,
};

comptime {
    if (!coex) _ = microzig.export_startup();
    _ = lwip_exports;
}

/// As fast as ESP-IDF's default for the chip's Wi-Fi examples.
pub fn init() void {
    hal.init_sequence(comptime .init_comptime(160_000_000));
}

const image = if (coex) root.image_name else "microzig-wifi";
const request_len = 1400;
const period_us = 10_000;
const round_us = 30_000_000;
const settle_ms = 3000;
const alive_us = 5_000_000;
const window = 4096;
const marker = "MZECHO01".*;

const Echo = extern struct {
    type: u8,
    code: u8 = 0,
    checksum: u16 align(1) = 0,
    id: u16 align(1),
    sequence: u16 align(1),
    marker: [marker.len]u8 = marker,
    /// The low half of the time of sending, which the answer brings back.
    sent_us: u32 align(1),
};

/// Under the TCP/IP core lock.
const Echoes = struct {
    sent: u32 = 0,
    no_memory: u32 = 0,
    refused: u32 = 0,
    last_error: ?anyerror = null,
    answered: u32 = 0,
    trip_sum_us: u64 = 0,
    trip_max_us: u32 = 0,
    /// Requests without an answer, by the low bits of their sequence number.
    pending: std.StaticBitSet(window) = .empty,
};

/// Written by the driver's callbacks, reset between rounds.
const Driver = struct {
    tx_done: std.atomic.Value(u32) = .init(0),
    tx_failed: std.atomic.Value(u32) = .init(0),
    tx_sum_us: std.atomic.Value(u32) = .init(0),
    tx_max_us: std.atomic.Value(u32) = .init(0),
    rx_dropped: std.atomic.Value(u32) = .init(0),
    disconnects: std.atomic.Value(u32) = .init(0),
    last_reason: std.atomic.Value(u32) = .init(0),
};

var wifi: hal.radio.wifi.Wifi = .{};
var netif: c.netif = undefined;
var attached: std.atomic.Value(bool) = .init(false);
var connected: std.atomic.Value(bool) = .init(false);
var gate: TxGate = .{};
var echo_pcb: *c.raw_pcb = undefined;
var frame: [1600]u8 = undefined;
var echoes: Echoes = .{};
var driver: Driver = .{};
var send_error: ?anyerror = null;
var sequence: u16 = 0;
var next_alive_us: u64 = 0;
/// A new one for each round, so that a late answer does not count.
var echo_id: u16 = 0x4d00;

fn now_us() u64 {
    return hal.time.get_time_since_boot().to_us();
}

pub fn main() !void {
    var heap = try microzig.Allocator.init_with_heap(16384);
    counted.child = heap.allocator();
    pool = &heap;
    try run(counted.allocator(), &.{.off});
}

/// The heap when the round's traffic is over: a leak shows in `live`, fragmentation in `largest`.
pub const HeapState = struct { live: usize, free: usize, largest: usize, lowest_free: usize };

var pool: *microzig.Allocator = undefined;
var counted: Counted = .{};

/// Counts what is allocated through it.
const Counted = struct {
    child: std.mem.Allocator = undefined,
    live: std.atomic.Value(usize) = .init(0),
    bytes: std.atomic.Value(usize) = .init(0),
    peak: std.atomic.Value(usize) = .init(0),

    fn allocator(self: *Counted) std.mem.Allocator {
        return .{ .ptr = self, .vtable = &.{ .alloc = alloc, .resize = resize, .remap = std.mem.Allocator.noRemap, .free = free } };
    }

    fn alloc(ptr: *anyopaque, len: usize, alignment: std.mem.Alignment, ret_addr: usize) ?[*]u8 {
        const self: *Counted = @ptrCast(@alignCast(ptr));
        const result = self.child.rawAlloc(len, alignment, ret_addr) orelse return null;
        _ = self.live.fetchAdd(1, .monotonic);
        self.grow(len);
        return result;
    }

    fn resize(ptr: *anyopaque, memory: []u8, alignment: std.mem.Alignment, new_len: usize, ret_addr: usize) bool {
        const self: *Counted = @ptrCast(@alignCast(ptr));
        if (!self.child.rawResize(memory, alignment, new_len, ret_addr)) return false;
        _ = self.bytes.fetchSub(memory.len, .monotonic);
        self.grow(new_len);
        return true;
    }

    fn free(ptr: *anyopaque, memory: []u8, alignment: std.mem.Alignment, ret_addr: usize) void {
        const self: *Counted = @ptrCast(@alignCast(ptr));
        self.child.rawFree(memory, alignment, ret_addr);
        _ = self.live.fetchSub(1, .monotonic);
        _ = self.bytes.fetchSub(memory.len, .monotonic);
    }

    fn grow(self: *Counted, len: usize) void {
        _ = self.peak.fetchMax(self.bytes.fetchAdd(len, .monotonic) + len, .monotonic);
    }

    fn state(self: *Counted) HeapState {
        const free_bytes = pool.free_heap();
        const bytes = self.bytes.load(.monotonic);
        // The largest block that can be had, to 64 bytes.
        var low: usize = 0;
        var high: usize = free_bytes;
        while (high - low > 64) {
            const middle = low + (high - low) / 2;
            if (self.child.alloc(u8, middle)) |block| {
                self.child.free(block);
                low = middle;
            } else |_| high = middle;
        }
        return .{
            .live = self.live.load(.monotonic),
            .free = free_bytes,
            .largest = low,
            // Without the allocator's headers, so a little too high.
            .lowest_free = free_bytes + bytes -| self.peak.load(.monotonic),
        };
    }
};

/// Measure forever, a round in each of `states` in turn.
pub fn run(gpa: std.mem.Allocator, states: []const State) !void {
    alive();
    @import("wifi_antenna.zig").apply();
    try wifi.init(gpa, .{});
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
    try wifi.start();
    while (!wifi.get_sta_state().is_started()) rtos.sleep(.from_ms(10));

    var round: u32 = 0;
    while (true) : (round += 1) {
        while (!connected.load(.acquire) or !has_address()) {
            alive();
            if (!connected.load(.acquire)) try join();
            rest(100);
        }
        const state = states[round % states.len];
        if (coex) try root.enter(state);
        measure();
        if (coex) root.report(round);
        const heap = if (coex) root.heap_state() else counted.state();
        std.log.info("HEAP round={d} live={d} free={d} largest={d} lowest_free={d}", .{ round, heap.live, heap.free, heap.largest, heap.lowest_free });
        report(round, state);
        if (coex) if ((round + 1) % states.len == 0) try root.trials(round);
    }
}

/// What the other radio does during a round.
const State = if (coex) root.State else enum { off };

const station: hal.radio.wifi.Config.Station = .{
    .ssid = wifi_options.ssid,
    .password = wifi_options.password,
    .auth_method = std.meta.stringToEnum(hal.radio.wifi.AuthMethod, wifi_options.auth).?,
};

/// Sleep while the other radio's events are still served.
fn rest(ms: u32) void {
    for (0..ms) |_| {
        if (coex) root.poll();
        rtos.sleep(.from_ms(1));
    }
}

const Scan = struct {
    done: std.atomic.Value(bool) = .init(false),
    found: anyerror!u16 = 0,

    fn run(scan: *Scan) void {
        scan.found = scan.count();
        scan.done.store(true, .release);
    }

    fn count(_: *Scan) !u16 {
        const results = try wifi.scan(.{});
        try results.deinit();
        return results.remaining;
    }
};

/// A scan of all channels. It blocks its task, so it gets its own.
pub fn scan_trial(name: []const u8) !void {
    const start = now_us();
    var scan: Scan = .{};
    const task = try rtos.spawn(lwip_exports.gpa, Scan.run, .{&scan}, .{ .stack_size = 8192 });
    while (!scan.done.load(.acquire)) rest(1);
    const took = now_us() - start;
    rtos.wait_and_free(lwip_exports.gpa, task);
    if (scan.found) |found| {
        std.log.info("SCAN i154={s} ms={d} found={d}", .{ name, took / 1000, found });
    } else |err| std.log.info("SCAN i154={s} ms={d} error={t}", .{ name, took / 1000, err });
    rest(500);
}

/// Leave the access point and join it again.
pub fn join_trial(name: []const u8) !void {
    try wifi.disconnect();
    for (0..5000) |_| {
        if (!connected.load(.acquire)) break;
        rest(1);
    }
    driver.disconnects.store(0, .monotonic);
    const start = now_us();
    var attempts: u32 = 0;
    while (!connected.load(.acquire) and attempts < 5) : (attempts += 1) try join();
    std.log.info("JOIN i154={s} ms={d} connected={} attempts={d} failures={d}", .{
        name, (now_us() - start) / 1000, connected.load(.acquire), attempts, driver.disconnects.load(.monotonic),
    });
    for (0..10_000) |_| {
        if (has_address()) break;
        rest(1);
    }
    rest(500);
}

fn join() !void {
    gate.set_enabled(false);
    const failures = driver.disconnects.load(.monotonic);
    // The driver keeps an access point that refused it on a list until this.
    wifi.apply_station_config(station) catch |err| if (err != error.WifiState) return err;
    wifi.connect() catch |err| std.log.warn("connect: {t}", .{err});
    for (0..10_000) |_| {
        if (connected.load(.acquire)) break;
        // A failed attempt is over: the caller starts the next one.
        if (driver.disconnects.load(.monotonic) != failures) return;
        rest(1);
    } else return;
    gate.set_enabled(true);
    try lwip.c_err(c.netifapi_netif_common(&netif, c.netif_set_link_up, null));
    try lwip.c_err(c.netifapi_netif_common(&netif, null, c.dhcp_start));
}

fn alive() void {
    const now = now_us();
    if (now < next_alive_us) return;
    next_alive_us = now + alive_us;
    std.log.info("ALIVE image={s} ms={d} ready={}", .{ image, now / 1000, connected.load(.acquire) });
}

fn has_address() bool {
    c.LOCK_TCPIP_CORE();
    defer c.UNLOCK_TCPIP_CORE();
    return c.ip_2_ip4(&netif.ip_addr).addr != 0;
}

fn measure() void {
    {
        c.LOCK_TCPIP_CORE();
        defer c.UNLOCK_TCPIP_CORE();
        echoes = .{};
        echo_id +%= 1;
    }
    counted.peak.store(counted.bytes.load(.monotonic), .monotonic);
    inline for (comptime std.meta.fieldNames(Driver)) |name| @field(driver, name).store(0, .monotonic);
    var next = now_us();
    const end = next + round_us;
    while (true) {
        const now = now_us();
        if (now >= end) break;
        if (now >= next) {
            // A late request is not made up for, so that the load has no bursts.
            next = if (now - next < period_us) next + period_us else now + period_us;
            send_echo();
        }
        if (coex) root.poll();
        alive();
        rtos.sleep(.from_ms(1));
    }
    rtos.sleep(.from_ms(settle_ms));
}

fn report(round: u32, state: State) void {
    const echo = blk: {
        c.LOCK_TCPIP_CORE();
        defer c.UNLOCK_TCPIP_CORE();
        break :blk echoes;
    };
    const tx_done = driver.tx_done.load(.monotonic);
    std.log.info("ROUND image={s} round={d} i154={t} connected={} rssi={d} disconnects={d} reason={d} sent={d} no_memory={d} refused={d} error={t} " ++
        "answered={d} mean_trip_us={d} longest_us={d} tx_done={d} tx_failed={d} mean_tx_us={d} longest_tx_us={d} rx_dropped={d}", .{
        image,
        round,
        state,
        connected.load(.acquire),
        wifi.get_sta_rssi() catch 0,
        driver.disconnects.load(.monotonic),
        driver.last_reason.load(.monotonic),
        echo.sent,
        echo.no_memory,
        echo.refused,
        echo.last_error orelse error.None,
        echo.answered,
        echo.trip_sum_us / @max(echo.answered, 1),
        echo.trip_max_us,
        tx_done,
        driver.tx_failed.load(.monotonic),
        driver.tx_sum_us.load(.monotonic) / @max(tx_done, 1),
        driver.tx_max_us.load(.monotonic),
        driver.rx_dropped.load(.monotonic),
    });
}

fn send_echo() void {
    c.LOCK_TCPIP_CORE();
    defer c.UNLOCK_TCPIP_CORE();
    const slot = sequence % window;
    defer sequence +%= 1;
    echoes.pending.unset(slot);
    const packet = c.pbuf_alloc(c.PBUF_IP, request_len, c.PBUF_RAM) orelse {
        echoes.no_memory += 1;
        return;
    };
    defer _ = c.pbuf_free(packet);
    const bytes = @as([*]u8, @ptrCast(packet.*.payload.?))[0..request_len];
    @memset(bytes, 0x5a);
    const request: Echo = .{
        .type = c.ICMP_ECHO,
        .id = std.mem.nativeToBig(u16, echo_id),
        .sequence = std.mem.nativeToBig(u16, sequence),
        .sent_us = @truncate(now_us()),
    };
    @memcpy(bytes[0..@sizeOf(Echo)], std.mem.asBytes(&request));
    const sum = c.inet_chksum(bytes.ptr, request_len);
    @memcpy(bytes[2..4], std.mem.asBytes(&sum));
    var gateway: c.ip_addr_t = std.mem.zeroes(c.ip_addr_t);
    c.ip_2_ip4(&gateway).addr = c.ip_2_ip4(&netif.gw).addr;
    gateway.type = c.IPADDR_TYPE_V4;
    send_error = null;
    if (c.raw_sendto(echo_pcb, packet, &gateway) == c.ERR_OK) {
        // The answer is handled under the lock too, so it cannot come before this is noted.
        echoes.sent += 1;
        echoes.pending.set(slot);
    } else if (send_error) |err| {
        echoes.refused += 1;
        echoes.last_error = err;
    } else echoes.no_memory += 1;
}

fn receive_echo(_: ?*anyopaque, _: [*c]c.raw_pcb, packet: [*c]c.pbuf, _: [*c]const c.ip_addr_t) callconv(.c) u8 {
    const ip_header_len = 20;
    var reply: Echo = undefined;
    if (c.pbuf_copy_partial(packet, &reply, @sizeOf(Echo), ip_header_len) != @sizeOf(Echo)) return 0;
    if (reply.type != c.ICMP_ER) return 0;
    const slot = std.mem.bigToNative(u16, reply.sequence) % window;
    if (reply.id == std.mem.nativeToBig(u16, echo_id) and echoes.pending.isSet(slot)) {
        echoes.pending.unset(slot);
        const trip = @as(u32, @truncate(now_us())) -% reply.sent_us;
        echoes.answered += 1;
        echoes.trip_sum_us += trip;
        echoes.trip_max_us = @max(echoes.trip_max_us, trip);
    }
    _ = c.pbuf_free(packet);
    return 1;
}

fn on_event(event: hal.radio.wifi.Event) void {
    switch (event) {
        .StaConnected => connected.store(true, .release),
        .StaDisconnected => |info| {
            connected.store(false, .release);
            _ = driver.disconnects.fetchAdd(1, .monotonic);
            driver.last_reason.store(info.reason, .monotonic);
        },
        else => {},
    }
}

fn receive(comptime _: hal.radio.wifi.Interface, bytes: []const u8) void {
    if (!attached.load(.acquire)) return;
    const packet = c.pbuf_alloc(c.PBUF_RAW, @intCast(bytes.len), c.PBUF_POOL) orelse {
        _ = driver.rx_dropped.fetchAdd(1, .monotonic);
        return;
    };
    if (c.pbuf_take(packet, bytes.ptr, @intCast(bytes.len)) == c.ERR_OK and
        netif.input.?(packet, &netif) == c.ERR_OK) return;
    _ = c.pbuf_free(packet);
    _ = driver.rx_dropped.fetchAdd(1, .monotonic);
}

/// The driver hands back the 802.11 frame, so look for the request in it.
fn transmitted(_: hal.radio.wifi.Interface, bytes: []const u8, success: bool) void {
    const search_len = 128;
    // `std.mem.find` would put a 1 KiB table on the stack of the Wi-Fi task.
    const at = std.mem.findPosLinear(u8, bytes[0..@min(bytes.len, search_len)], 0, &marker) orelse return;
    const time_at = at + marker.len;
    if (time_at + 4 > bytes.len) return;
    if (!success) _ = driver.tx_failed.fetchAdd(1, .monotonic);
    const took = @as(u32, @truncate(now_us())) -% std.mem.readInt(u32, bytes[time_at..][0..4], .little);
    _ = driver.tx_done.fetchAdd(1, .monotonic);
    _ = driver.tx_sum_us.fetchAdd(took, .monotonic);
    _ = driver.tx_max_us.fetchMax(took, .monotonic);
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
    wifi.send_packet(.sta, frame[0..len]) catch |err| {
        send_error = err;
        return c.ERR_IF;
    };
    return c.ERR_OK;
}
