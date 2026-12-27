//! Autonomous ESP32-H2 peer for the XIAO MG24 functional test.
//! H2 clock, interrupts and heap reservation follow selftest_ble_hci.zig.
const std = @import("std");
const mz = @import("microzig");
const hal = mz.hal;
const ble = hal.radio.bluetooth;
const bench = @import("bench");
const plan = bench.plan;
pub const panic = mz.panic;
pub const std_options = mz.std_options(.{ .logFn = hal.usb_serial_jtag.logger.log, .log_level = .info });
pub const microzig_options: mz.Options = .{
    .interrupts = .{ .interrupt29 = hal.radio.ble_interrupt_handler, .interrupt31 = hal.rtos.interrupt_handler },
    .cpu = .{ .interrupt_stack = .{ .enable = true, .size = 8192 } },
    .hal = .{ .rtos = .{ .enable = true, .priority_bits = 5, .preempt_same_priority_tasks_on_tick = true }, .radio = .{ .radios = .{ .wifi = false, .ble = true } } },
};
comptime {
    mz.export_startup();
}
pub fn init() void {
    hal.init_sequence(comptime hal.clocks.Config.init_comptime(96_000_000));
}

var security: bench.Security = .{};
var provider: ble.SecurityProvider = .{};
var controller: ble.Controller = .{};
var host: ble.host.Host = undefined;

pub fn main() !void {
    var heap = try mz.Allocator.init_with_heap(48 * 1024);
    try controller.start(heap.allocator());
    while (true) {
        serve() catch |err| {
            std.log.err("MG24 peer {t}", .{err});
            hal.rtos.sleep(.from_ms_at_least(250));
        };
    }
}

fn publish(data: []const u8) void {
    const server = &host.server.?;
    @memcpy(server.value[0..data.len], data);
    server.value_len = @intCast(data.len);
}

// The host deliberately excludes simultaneous peripheral advertising.
// Take the command channel only after the last ATT credit is back.
fn raw_command(bytes: []const u8) !void {
    const link = controller.transport();
    try link.send_command(bytes);
    const reply = try receive(link.ptr, 1000);
    if (reply.kind != .event or !plan.complete(reply.data(), std.mem.readInt(u16, bytes[0..2], .little), 0)) return error.Advertising;
}

fn flood() ![9]u8 {
    const link = controller.transport();
    for (0..plan.priming) |_| if (!try host.notify()) return error.NotSent;
    const limit = link.now_ms() + 2000;
    while (host.acl_credits != host.acl_capacity) {
        if (link.now_ms() >= limit) return error.Timeout;
        try bench.poll(&host);
    }
    try host.set_advertising_data(&plan.report(host.server.?.counter));
    // LE Set Advertising Parameters, ADV_NONCONN_IND at 100 ms, then enable.
    try raw_command(&.{ 6, 32, 15, 160, 0, 160, 0, 3, 0, 0, 0, 0, 0, 0, 0, 0, 7, 0 });
    try raw_command(&.{ 10, 32, 1, 1 });
    const start = link.now_ms();
    while (link.now_ms() < start + 3500) try bench.poll(&host);
    var last = link.now_ms();
    while (link.now_ms() < start + 18000) {
        if (host.connection == null) return error.Disconnected;
        if (host.acl_credits != 0) {
            if (!try host.notify()) return error.NotSent;
            last = link.now_ms();
        } else if (link.now_ms() - last >= plan.stall_ms) {
            // An outage this long would have ended the link. Consume any
            // pending disconnect or credit before sampling the live plateau.
            try bench.poll(&host);
            if (host.connection == null or host.supervision_timeout_ms != 10000) return error.Disconnected;
            if (host.acl_credits != 0) continue;
            var result: [9]u8 = undefined;
            result[0] = 'Q';
            std.mem.writeInt(u32, result[1..5], host.server.?.counter, .little);
            std.mem.writeInt(u16, result[5..7], host.acl_capacity, .little);
            std.mem.writeInt(u16, result[7..9], @intCast(link.now_ms() - last), .little);
            try host.initialize();
            return result;
        } else try bench.poll(&host);
    }
    return error.NoBackpressure;
}

var armed: ?plan.Direction = null;
var leaked = false;
var requested = false;
var received_att = false;

fn inspect(_: *const ble.host.Host, tx: bool, data: []const u8) void {
    if (tx) return;
    received_att = true;
    if (armed == null) return;
    if (plan.contains_marker(data)) leaked = true;
    if (data.len == 3 and data[0] == 0x0a) requested = true;
}

const Transport = mz.drivers.base.HCI_Transport;
var opening_until: ?u64 = null;
var ready = false;
var linked = false;

// Bound discovery too, including its nonblocking drain passes.
fn receive(_: *anyopaque, ms: u32) Transport.Error!Transport.Packet {
    const link = controller.transport();
    const wait = if (opening_until) |deadline|
        plan.receive_limit(link.now_ms(), deadline, ms) orelse return error.TransportFailed
    else
        ms;
    const packet = try link.receive(wait);
    if (packet.kind == .event) log_event(packet.data());
    return packet;
}

// Core Vol 4 Part E §§7.7.5, 7.7.65.1 and 7.7.65.10.
fn log_event(data: []const u8) void {
    if (data.len >= 7 and data[0] == 0x3e and (data[2] == 1 or data[2] == 10) and data[3] == 0) {
        linked = true;
        std.log.info("H2 link open {s}", .{if (data[6] == 0) "central" else "peripheral"});
    } else if (data.len == 6 and data[0] == 5 and data[2] == 0) {
        linked = false;
        std.log.info("H2 link end reason=0x{X:0>2}", .{data[5]});
    } else if (linked and plan.complete(data, 0x0c03, 0)) {
        linked = false;
        std.log.info("H2 link end reason=HCI Reset", .{});
    }
}

fn serve() !void {
    var link = controller.transport();
    var hooks = link.vtable.*;
    hooks.receive_fn = receive;
    link.vtable = &hooks;
    host = .init(link);
    // The MG24 goes on after a failed part and resumes with this bond.
    defer bench.Security.end_session(&host);
    armed = null;
    var timeout_report: ?[6]u8 = null;
    var engine_report: ?[4]u8 = null;
    try host.initialize();
    if (security.bond != null) try security.attach(&host, provider.interface());
    var recovered = false;
    var backlog: ?[9]u8 = null;
    while (true) {
        // An initiating central may lose the link before reading the report.
        const pending = .{ timeout_report, engine_report, backlog, recovered };
        try host.configure_advertising(plan.h2_name);
        if (timeout_report) |data| {
            publish(&data);
            timeout_report = null;
        }
        if (engine_report) |data| {
            publish(&data);
            engine_report = null;
        }
        if (backlog) |data| {
            publish(&data);
            backlog = null;
        }
        if (recovered) {
            const server = &host.server.?;
            server.value[0..plan.recovered.len].* = plan.recovered.*;
            server.value_len = plan.recovered.len;
            recovered = false;
        }
        // The central role exchange temporarily owns the ATT callback.
        received_att = false;
        host.on_att_packet = inspect;
        try host.resume_advertising();
        if (!ready) {
            std.log.info("H2 ready", .{});
            ready = true;
        }
        while (host.connection == null) try bench.poll(&host);
        security.number = null;
        const resuming = if (host.security) |*session| session.bonded else false;
        var published = false;
        var fault_at: ?u64 = null;
        const timeout_ms = host.supervision_timeout_ms;
        const deadline = controller.transport().now_ms() + 60000;
        while (host.connection != null) {
            if (controller.transport().now_ms() >= deadline) return error.Timeout;
            try bench.poll(&host);
            if (host.connection == null) break;
            const value = bench.value(&host);
            if (value.len == 6 and value[0] == 'X' and fault_at == null) {
                fault_at = controller.transport().now_ms();
                timeout_report = value[0..6].*;
            }
            if (value.len == 2 and value[0] == 'E' and armed == null) {
                if (!published or !host.security.?.encrypted) return error.Insecure;
                armed = switch (value[1]) {
                    'T' => .tx,
                    'R' => .rx,
                    else => return error.Direction,
                };
                leaked = false;
                requested = false;
                if (armed == .rx) publish(plan.plaintext);
            } else if (std.mem.eql(u8, value, plan.flood)) {
                if (host.server.?.subscribed) {
                    backlog = try flood();
                    break;
                }
            } else if (std.mem.eql(u8, value, plan.load)) {
                if (host.security == null or !host.security.?.encrypted) return error.Insecure;
                if (host.server.?.subscribed and host.server.?.counter < plan.stream_len) {
                    if (!try host.notify()) return error.NotSent;
                }
            } else if (value.len == 2 and value[0] == 'A') {
                const sent = host.server.?.counter;
                if (sent > plan.stream_len or value[1] > sent) return error.BadAck;
                publish(&.{ 'L', @intCast(sent), @intCast(sent - value[1]) });
            } else try bench.send(&host);
            if (host.security) |*session| {
                if (published and resuming and session.encrypted and std.mem.eql(u8, bench.value(&host), plan.silence)) {
                    // Allow the controller to deliver the ATT Write Response.
                    // HCI Reset drops the active link without HCI Disconnect.
                    hal.rtos.sleep(.from_ms_at_least(plan.reply_grace_ms));
                    try host.initialize();
                    hal.rtos.sleep(.from_ms_at_least(plan.pause_ms));
                    recovered = true;
                    break;
                }
                if (!published and session.encrypted and session.bonded) {
                    const proof = try security.proof(&host, resuming);
                    const server = &host.server.?;
                    server.value[0..proof.len].* = proof;
                    server.value_len = proof.len;
                    published = true;
                }
            }
        }
        if (!received_att or host.disconnect_reason == 0x3e) {
            timeout_report, engine_report, backlog, recovered = pending;
            armed = null;
            continue;
        }
        if (fault_at) |start| {
            const elapsed = controller.transport().now_ms() - start;
            // Account for one default interval of foreground dispatch delay.
            timeout_report.?[0] = if (plan.fault_timeout(host.disconnect_reason, elapsed, timeout_ms)) 'Y' else 'N';
        }
        if (armed) |direction| {
            const bad = leaked or (direction == .rx and !requested);
            engine_report = .{ 'V', @backingInt(direction), @intFromBool(bad), host.disconnect_reason orelse 0 };
            armed = null;
        }
        if (std.mem.eql(u8, bench.value(&host), plan.swap)) {
            try central();
            try security.configure(&host, provider.interface());
        }
    }
}

fn central() !void {
    var losses: u32 = 0;
    defer std.log.info("Scan and advertise losses_0x3E={d}", .{losses});
    const link = controller.transport();
    const deadline = link.now_ms() + 10000;
    for (1..plan.attempts + 1) |attempt| {
        host.connection_status = null;
        host.disconnect_reason = null;
        const remaining = deadline -| link.now_ms();
        if (remaining == 0) return error.Timeout;
        const peer = open(@intCast(remaining), deadline) catch |err| {
            if (host.connection != null or !plan.retry(host.connection_status, host.disconnect_reason, attempt, deadline -| link.now_ms(), &losses)) return err;
            continue;
        };
        if (link.now_ms() >= deadline) return error.Timeout;
        return exchange(peer);
    }
    return error.ConnectionFailed;
}

fn open(ms: u32, deadline: u64) !ble.host.Peer {
    opening_until = deadline;
    defer opening_until = null;
    try host.connect_named(plan.mg_name, ms, .default);
    return host.discover();
}

fn exchange(peer: ble.host.Peer) !void {
    const ad = host.found orelse return error.MissingReport;
    if (ad.address_type != 0) return error.Address;
    const name = ad.name() orelse return error.Name;
    var report: [20]u8 = undefined;
    report[0..6].* = ad.address;
    @memcpy(report[6..][0..name.len], name);
    try host.write(peer.read_write, report[0 .. 6 + name.len], false);
    try bench.readback(&host, peer.read_write, report[0 .. 6 + name.len]);
    try bench.exchange(&host, peer, controller.transport(), controller.transport().now_ms() + 10000);
    try host.disconnect();
}
