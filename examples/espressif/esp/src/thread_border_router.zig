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

var heap: [101 * 1024]u8 align(16) = undefined;
pub fn main() void {
    boot(&heap, 12 * 1024, null) catch |err| halt(@errorName(err));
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
pub noinline fn boot(storage: []align(16) u8, stack_len: usize, comptime service: ?fn (bool) void) !void {
    try platform.setup(storage, stack_len, station_priority, wifi_config, service);
    {
        const scope = node.enter();
        defer scope.leave();
        try router.init(node.instance, &platform.netif, .{
            .lock = lock,
            .unlock = unlock,
            .now_ms = now_ms,
            .wake = wake,
        });
    }
    try start();
    rtos.change_priority(rtos.get_current_task(), thread_priority);
}

var next: u64 = 0;
pub noinline fn process() bool {
    const now = now_us();
    if (!(work.swap(false, .acquire) or node.wake() or now >= next)) return false;
    next = now + process_interval_us;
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

pub fn start() !void {
    const scope = node.enter();
    defer scope.leave();
    if (router.phase != .stopped) return error.Busy;
    if (!ot.otDatasetIsCommissioned(node.instance)) try form_network();
    try router.start();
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
