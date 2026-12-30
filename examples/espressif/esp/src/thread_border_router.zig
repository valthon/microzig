//! A Thread border router with a Wi-Fi station as its IPv6 backbone.
const std = @import("std");
const microzig = @import("microzig");
const thread = @import("openthread");
const Router = @import("thread_border_router").BorderRouter;
const ip = @import("thread_border_router").Lwip;
const platform = @import("thread_wifi.zig");
const Report = @import("thread_border_router_control.zig");
const ot = thread.c;
const hal = microzig.hal;
const rtos = hal.rtos;
const node = &platform.node;
const now_us = platform.now_us;

pub const panic = platform.panic;
pub const std_options = platform.std_options;
pub const esp_ieee802154_portable = platform.esp_ieee802154_portable;
pub const ieee802154_enhanced = true;
pub const rng_sar_entropy = true;
pub const microzig_options = platform.microzig_options;
pub const openthread_crypto = platform.openthread_crypto;
pub const init = platform.init;

comptime {
    _ = platform;
}

const border_agent_vendor = "MicroZig";
const border_agent_model = "ESP32-C6";

var heap: [88 * 1024]u8 align(16) = undefined;
pub fn main() void {
    boot(&heap, 12 * 1024, dhcp_poll, 10) catch |err| halt(@errorName(err));
    while (true) {
        _ = process();
        flush_log();
        idle();
    }
}

pub fn radio_fatal(cause: thread.FatalCause) noreturn {
    if (cause == .reset_request) hal.system.restart();
    halt(@tagName(cause));
}

// Wi-Fi credentials come from -Dwifi_ssid, -Dwifi_password and -Dwifi_auth.
const network_name = "MicroZig Thread";
pub const wifi_config: hal.radio.wifi.InitConfig = .{};
pub const station_priority: rtos.Priority = @fromBackingInt(2);
const thread_priority: rtos.Priority = @fromBackingInt(2);
const process_interval_us = 10_000;

pub var router: Router = undefined;
var work = std.atomic.Value(bool).init(true);
var logs: Report.ChangeLog = .{};
var output_buffer: [768]u8 = undefined;
var output_len: usize = 0;

// Keep startup and each processing pass off the permanent main frame.
pub noinline fn boot(storage: []align(16) u8, stack_len: usize, comptime service: ?fn (bool) void, comptime interval_ms: u32) !void {
    try platform.setup(storage, stack_len, station_priority, wifi_config, service, interval_ms);
    {
        const scope = node.enter();
        defer scope.leave();
        try router.init(node.instance, &platform.netif, .{
            .lock = lock,
            .unlock = unlock,
            .now_ms = now_ms,
            .wake = wake,
            .lan_reset = lan_reset,
            .transmit_room = transmit_room,
        });
    }
    try start();
    rtos.change_priority(rtos.get_current_task(), thread_priority);
}

const c = @import("lwip").c;
extern fn dns_getserver(index: u8) *const c.ip_addr_t;
extern fn dns_setserver(index: u8, address: *const c.ip_addr_t) void;

const radio_heap_reserve = 12 * 1024;

fn transmit_room(_: ?*anyopaque, payload_bytes: usize) bool {
    // Include lwIP's pbuf and transport headroom, alignment, and the
    // shared allocator's malloc prefix, block metadata and rounding.
    const allocation = payload_bytes + @as(usize, c.PBUF_TRANSPORT) + @sizeOf(c.pbuf) + 64;
    return platform.shared_heap.heap.free_heap() >= radio_heap_reserve + allocation;
}

var dhcp_restart = false;
var retry_at: u64 = 0;
const Dhcp = @import("thread_router_dhcp.zig");
var dns_slots: [c.DNS_MAX_SERVERS]Dhcp.Server(c.ip_addr_t, same_dns) = @splat(.{});

// Only DHCP's calls are redirected here and lwIP holds the core lock.
export fn microzig_router_dhcp_dns(index: u8, address: *const c.ip_addr_t) void {
    if (index < dns_slots.len and c.ip_data.current_input_netif == &platform.netif)
        dns_slots[index].bound(dns_getserver(index).*, address.*);
    dns_setserver(index, address);
}

fn same_dns(a: *const c.ip_addr_t, b: *const c.ip_addr_t) bool {
    return a.type == b.type and switch (a.type) {
        c.IPADDR_TYPE_V4 => a.u_addr.ip4.addr == b.u_addr.ip4.addr,
        c.IPADDR_TYPE_V6 => std.mem.eql(u32, &a.u_addr.ip6.addr, &b.u_addr.ip6.addr) and a.u_addr.ip6.zone == b.u_addr.ip6.zone,
        else => true,
    };
}

fn dhcp_state() ?u8 {
    const client = c.netif_dhcp_data(&platform.netif);
    return if (client != null) client.*.state else null;
}

export fn microzig_router_dhcp_reset(netif: *c.netif) void {
    if (netif != &platform.netif) return;
    for (&dns_slots, 0..) |*slot, i| {
        if (slot.reset(dns_getserver(@intCast(i)).*)) |address| dns_setserver(@intCast(i), &address);
    }
}

fn lan_reset(_: ?*anyopaque, admin_down: bool) void {
    dhcp_restart = admin_down or Dhcp.running(dhcp_state());
    clear_lease();
}

fn clear_lease() void {
    microzig_router_dhcp_reset(&platform.netif);
    if (!Dhcp.running(dhcp_state())) return;
    // Remove the old LAN's address. The station task owns DHCP stop/start.
    const zero = std.mem.zeroes(c.ip4_addr_t);
    c.netif_set_addr(&platform.netif, &zero, &zero, &zero);
}

pub fn dhcp_poll(link: bool) void {
    c.LOCK_TCPIP_CORE();
    defer c.UNLOCK_TCPIP_CORE();
    const action = Dhcp.action(dhcp_state(), c.netif_is_up(&platform.netif) != 0, link, dhcp_restart);
    dhcp_restart = false;
    switch (action) {
        .stop, .restart => {
            clear_lease();
            retry_at = 0;
            c.dhcp_stop(&platform.netif);
            if (action == .stop) return;
        },
        .wait => return,
        .start => {},
    }
    const now = now_us();
    if (now < retry_at) return;
    retry_at = now + 250_000;
    const result = c.dhcp_start(&platform.netif);
    if (result == c.ERR_MEM) _ = platform.counters.dhcp_refused.fetchAdd(1, .monotonic);
}

pub fn dhcp_ready() bool {
    c.LOCK_TCPIP_CORE();
    defer c.UNLOCK_TCPIP_CORE();
    return Dhcp.running(dhcp_state());
}

var retry_start_ms: ?u64 = null;
var next: u64 = 0;
pub noinline fn process() bool {
    const now = now_us();
    if (!(work.swap(false, .acquire) or node.wake() or now >= next)) return false;
    next = now + process_interval_us;
    if (retry_start_ms) |due| {
        if (now / 1000 >= due) start() catch |err| halt(@errorName(err));
    }
    node.process();
    const scope = node.enter();
    defer scope.leave();
    router.process() catch |err| std.log.err("route process: {s}", .{@errorName(err)});
    log_changes();
    return true;
}

pub fn idle() void {
    const cs = microzig.interrupt.enter_critical_section();
    defer cs.leave();
    if (!work.load(.acquire) and !node.wake() and now_us() < next) asm volatile ("wfi");
}

pub fn stop() void {
    retry_start_ms = null;
    router.stop();
}

pub fn start() !void {
    const scope = node.enter();
    defer scope.leave();
    if (router.phase != .stopped) return error.Busy;
    if (!ot.otDatasetIsCommissioned(node.instance)) try form_network();
    const result = thread.c.otBorderAgentSetMeshCoPServiceBaseName(platform.node.instance, border_agent_vendor ++ " " ++ border_agent_model);
    if (result != thread.c.OT_ERROR_NONE) return error.BorderAgentName;
    const vendor_txt = "vn=" ++ border_agent_vendor;
    const model_txt = "mn=" ++ border_agent_model;
    const txt = [1]u8{vendor_txt.len} ++ vendor_txt ++ [1]u8{model_txt.len} ++ model_txt;
    ot.otBorderAgentSetVendorTxtData(node.instance, txt, txt.len);
    retry_start_ms = null;
    router.start() catch |err| {
        if (err == error.NoBuffers or err == error.PortInUse or (thread.multicast_forwarding and err == error.Port61631InUse)) {
            std.log.warn("router start deferred ({s})", .{@errorName(err)});
            retry_start_ms = now_ms(null) + 250;
        } else return err;
    };
}

fn form_network() !void {
    var dataset: thread.abi.OperationalDataset = undefined;
    try check(thread.abi.otDatasetCreateNewNetwork(node.instance, &dataset));
    dataset.mNetworkName.m8 = @splat(0);
    @memcpy(dataset.mNetworkName.m8[0..network_name.len], network_name);
    try check(thread.abi.otDatasetSetActive(node.instance, &dataset));
}

fn check(result: ot.otError) error{OpenThread}!void {
    if (result == ot.OT_ERROR_NONE) return;
    std.log.err("OpenThread returned {d}", .{result});
    return error.OpenThread;
}

fn log_changes() void {
    var status: Report.Status = .{ .phase = @tagName(router.phase) };
    if (ot.otDatasetIsCommissioned(node.instance)) {
        const name = std.mem.span(ot.otThreadGetNetworkName(node.instance));
        @memcpy(status.name[0..name.len], name);
        status.name_len = @intCast(name.len);
        const mesh = ot.otThreadGetMeshLocalPrefix(node.instance).*;
        status.mesh = .{ .address = mesh.m8 ++ @as([8]u8, @splat(0)), .length = 64 };
    }
    var prefix: ot.otIp6Prefix = undefined;
    var preference: ot.otRoutePreference = undefined;
    if (ot.otBorderRoutingGetFavoredOmrPrefix(node.instance, &prefix, &preference) == ot.OT_ERROR_NONE)
        status.omr = .{ .address = prefix.mPrefix.mFields.m8, .length = prefix.mLength };
    if (ot.otBorderRoutingGetFavoredOnLinkPrefix(node.instance, &prefix) == ot.OT_ERROR_NONE)
        status.lan = .{ .address = prefix.mPrefix.mFields.m8, .length = prefix.mLength };
    logs.update(status, status_print);
}

fn status_print(comptime format: []const u8, args: anytype) void {
    @import("root").log(.info, .routing, format, args);
}

fn lock(_: ?*anyopaque) void {
    ip.LOCK_TCPIP_CORE();
}

fn unlock(_: ?*anyopaque) void {
    ip.UNLOCK_TCPIP_CORE();
}

fn wake(_: ?*anyopaque) void {
    work.store(true, .release);
}

fn now_ms(_: ?*anyopaque) u64 {
    return now_us() / 1000;
}

pub fn log(comptime level: std.log.Level, comptime scope: @EnumLiteral(), comptime format: []const u8, args: anytype) void {
    var text: [256]u8 = undefined;
    const line = std.fmt.bufPrint(&text, "[" ++ @tagName(scope) ++ "] " ++ level.asText() ++ " " ++ format ++ "\r\n", args) catch return;
    const cs = microzig.interrupt.enter_critical_section();
    defer cs.leave();
    if (line.len > output_buffer.len - output_len) return;
    @memcpy(output_buffer[output_len..][0..line.len], line);
    output_len += line.len;
}

fn flush_log() void {
    const cs = microzig.interrupt.enter_critical_section();
    defer cs.leave();
    const written = Serial.write(output_buffer[0..output_len]);
    if (written != 0) {
        std.mem.copyForwards(u8, output_buffer[0 .. output_len - written], output_buffer[written..output_len]);
        output_len -= written;
    }
    Serial.flush();
}

fn halt(reason: []const u8) noreturn {
    std.log.err("border router: {s}", .{reason});
    while (true) {
        flush_log();
        rtos.sleep(.from_ms(10));
    }
}

pub const Serial = struct {
    /// A transfer that ends in a full packet needs an empty one after it.
    var unterminated = false;

    pub fn connection() ?u32 {
        return 0;
    }

    pub const read = hal.usb_serial_jtag.read;

    pub fn write(bytes: []const u8) usize {
        if (bytes.len == 0 or hal.usb_serial_jtag.tx_fifo_full()) return 0;
        const packet = bytes[0..@min(bytes.len, 64)];
        for (packet) |byte| hal.usb_serial_jtag.tx_fifo_write(byte);
        unterminated = true;
        return packet.len;
    }

    pub fn flush() void {
        if (!unterminated or hal.usb_serial_jtag.tx_fifo_full()) return;
        hal.usb_serial_jtag.tx_fifo_flush();
        unterminated = false;
    }

    pub const now_us = platform.now_us;
    pub fn drained() bool {
        return !unterminated and !hal.usb_serial_jtag.tx_fifo_full();
    }
};
