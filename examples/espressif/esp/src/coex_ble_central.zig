//! Connects to the interval advertised by the nRF coexistence self-test.
//! Returns cumulative application delivery counts via the writable GATT value.
const std = @import("std");
const microzig = @import("microzig");
const hal = microzig.hal;
const rtos = hal.rtos;
const ble = hal.radio.bluetooth;
const Host = ble.host.Host;
const Transport = microzig.drivers.base.HCI_Transport;
const antenna = @import("antenna_options").antenna;

pub const panic = microzig.panic;
pub const std_options = microzig.std_options(.{
    .log_level = .info,
    .logFn = hal.usb_serial_jtag.logger.log,
    .log_scope_levels = &.{ .{ .scope = .esp_radio_osi, .level = .err }, .{ .scope = .esp_radio_timer, .level = .err } },
});
pub const microzig_options: microzig.Options = .{
    .interrupts = .{ .interrupt29 = ble.interrupt_handler, .interrupt30 = hal.radio.interrupt_handler, .interrupt31 = rtos.interrupt_handler },
    .cpu = .{ .interrupt_stack = .{ .enable = true, .size = 8192 } },
    .hal = .{
        .rtos = .{ .enable = true, .priority_bits = 5, .preempt_same_priority_tasks_on_tick = true },
        .radio = .{ .radios = .{ .wifi = false, .ble = true } },
    },
};

comptime {
    _ = microzig.export_startup();
}

const clock_config: hal.clocks.Config = .init_comptime(160_000_000);

pub fn init() void {
    hal.init_sequence(clock_config);
}

const modes = [_]struct { name: []const u8, interval: u16 }{
    .{ .name = "MZ-NRF-6", .interval = 6 },
    .{ .name = "MZ-NRF-24", .interval = 24 },
    .{ .name = "MZ-NRF-80", .interval = 80 },
};
var controller: ble.Controller = .{};
var transport: Transport = undefined;
var host: Host = undefined;
var interval: ?struct { handle: u16, units: u16 } = null;
var interval_changes: u32 = 0;

fn link_interval() ?u16 {
    const sample = interval orelse return null;
    return if (sample.handle == host.connection) sample.units else null;
}
var links: u32 = 0;
var disconnects: u32 = 0;
var received: u32 = 0;
var missing: u32 = 0;
var last_counter: u32 = 0;

// Bluetooth Core v6.2 Vol 4 Part E §7.7.65 (LE Meta Event).
fn receive(_: *anyopaque, timeout_ms: u32) Transport.Error!Transport.Packet {
    const packet = try transport.receive(timeout_ms);
    const bytes = packet.data();
    if (packet.kind != .event or bytes.len < 3 or bytes[0] != 0x3e) return packet;
    const offset: usize = switch (bytes[2]) {
        0x01 => 14, // LE Connection Complete
        0x0a => 26, // LE Enhanced Connection Complete
        0x03 => 6, // LE Connection Update Complete
        else => return packet,
    };
    if (bytes.len >= offset + 2 and bytes[3] == 0) {
        const handle = std.mem.readInt(u16, bytes[4..6], .little);
        if ((bytes[2] == 0x03 and host.connection == handle) or
            (bytes[2] != 0x03 and host.connection == null and bytes[6] == 0))
        {
            const units = std.mem.readInt(u16, bytes[offset..][0..2], .little);
            if (bytes[2] == 0x03) {
                if (link_interval()) |previous| {
                    if (previous != units) {
                        interval_changes += 1;
                        std.log.info("COEX_BLE_CENTRAL links={d} interval_changes={d} interval_us={d}", .{
                            links, interval_changes, @as(u32, units) * 1250,
                        });
                    }
                }
            }
            interval = .{ .handle = handle, .units = units };
        }
    }
    return packet;
}

fn att(link: *const Host, outgoing: bool, pdu: []const u8) void {
    if (outgoing or pdu.len != 7 or pdu[0] != 0x1b or link.peer_notify == 0 or
        std.mem.readInt(u16, pdu[1..3], .little) != link.peer_notify) return;
    const counter = std.mem.readInt(u32, pdu[3..7], .little);
    const advance = counter -% last_counter;
    if (advance == 0 or advance > std.math.maxInt(i32)) return;
    missing +%= advance - 1;
    received +%= 1;
    last_counter = counter;
}

const observed = Transport.VTable{
    .send_command_fn = send_command,
    .send_acl_fn = send_acl,
    .receive_fn = receive,
    .now_ms_fn = now_ms,
};

fn send_command(_: *anyopaque, bytes: []const u8) Transport.Error!void {
    return transport.send_command(bytes);
}

fn send_acl(_: *anyopaque, bytes: []const u8) Transport.Error!void {
    return transport.send_acl(bytes);
}

fn now_ms(_: *anyopaque) u64 {
    return transport.now_ms();
}

pub fn main() void {
    run() catch |err| while (true) {
        std.log.err("COEX_BLE_CENTRAL FAIL error={t}", .{err});
        rtos.sleep(.from_ms(2000));
    };
}

fn run() !void {
    microzig.board.antenna.apply(@field(microzig.board.antenna.Selection, @tagName(antenna)));
    var heap = try microzig.Allocator.init_with_heap(160 * 1024);
    try controller.start(heap.allocator());
    transport = controller.transport();
    host = .init(.{ .ptr = &controller, .vtable = &observed });
    host.on_att_packet = att;
    try host.initialize();
    std.log.info("COEX_BLE_CENTRAL ready", .{});

    while (true) {
        for (modes) |mode| {
            interval = null;
            interval_changes = 0;
            received = 0;
            missing = 0;
            last_counter = 0;
            host.connect_named(mode.name, 1000, .{
                .interval_min = mode.interval,
                .interval_max = mode.interval,
                .latency = 0,
                .supervision_timeout = 256,
            }) catch |err| {
                if (err != error.Timeout and err != error.Busy)
                    std.log.warn("COEX_BLE_CENTRAL connect error={t}", .{err});
                if (host.connection == null) continue;
            };
            links += 1;
            std.log.info("COEX_BLE_CENTRAL link={d} requested_us={d} interval_us={?d}", .{
                links, @as(u32, mode.interval) * 1250, if (link_interval()) |units| @as(?u32, @as(u32, units) * 1250) else null,
            });
            serve_link() catch |err| {
                std.log.warn("COEX_BLE_CENTRAL link_error={t}", .{err});
                try retire_link();
            };
            disconnects += 1;
            std.log.info("COEX_BLE_CENTRAL disconnects={d} reason={?x} links={d} received={d} gaps={d} interval_changes={d} interval_us={?d}", .{
                disconnects,                                                               host.disconnect_reason, links, received, missing, interval_changes,
                if (interval) |sample| @as(?u32, @as(u32, sample.units) * 1250) else null,
            });
        }
    }
}

fn serve_link() ble.host.Error!void {
    const peer = try host.discover();
    try host.subscribe(peer);
    var next_write = transport.now_ms();
    var next_report = next_write;
    while (host.connection != null) {
        host.poll(20) catch |err| switch (err) {
            error.Timeout, error.Disconnected => {},
            else => return err,
        };
        if (host.connection == null) break;
        const now = transport.now_ms();
        if (now >= next_write) {
            next_write = now + 200;
            var report: [14]u8 = undefined;
            report[0..4].* = "C6RX".*;
            std.mem.writeInt(u16, report[4..6], link_interval() orelse continue, .little);
            std.mem.writeInt(u32, report[6..10], received, .little);
            std.mem.writeInt(u32, report[10..14], last_counter, .little);
            host.write(peer.read_write, &report, true) catch |err| switch (err) {
                // A cumulative report can be retried on the next tick.
                error.Busy, error.Timeout => continue,
                error.Disconnected, error.NoConnection => break,
                else => return err,
            };
        }
        if (now >= next_report) {
            next_report = now + 5000;
            std.log.info("COEX_BLE_CENTRAL interval_us={?d} interval_changes={d} links={d} received={d} gaps={d} last={d}", .{
                if (link_interval()) |units| @as(?u32, @as(u32, units) * 1250) else null, interval_changes, links, received, missing, last_counter,
            });
        }
    }
}

/// Finish cleanup before selecting the next name, even when the controller
/// still owns a command or the link ended inside the disconnect call.
fn retire_link() !void {
    const limit = transport.now_ms() + 3000;
    while (host.connection != null) {
        // Give up only after a poll that started at or after the limit.
        const polled_at = transport.now_ms();
        host.disconnect() catch |err| switch (err) {
            error.Busy, error.NoConnection, error.Disconnected => {},
            else => return err,
        };
        host.poll(0) catch |err| switch (err) {
            error.Timeout, error.Disconnected => {},
            else => return err,
        };
        if (polled_at >= limit) break;
    }
    if (host.connection != null) return error.LinkCleanupTimeout;
}
