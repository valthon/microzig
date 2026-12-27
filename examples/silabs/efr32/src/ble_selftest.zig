//! XIAO MG24. See docs/design/efr32-ble.md, Evidence.
const std = @import("std");
const mz = @import("microzig");
const hal = mz.hal;
const ble = hal.ble;
const api = mz.drivers.ble.host;
const Transport = mz.drivers.base.HCI_Transport;
const plan = @import("ble_selftest_plan.zig");
const console = @import("selftest.zig");

pub const microzig_options: mz.Options = .{ .hal = .{
    .radio = .{ .interrupt_sample = Timing.radio },
    .bluetooth = .{
        .buffer_memory = @import("ble_memory").packets orelse (ble.Options{}).buffer_memory,
        .heap_size = @import("ble_memory").heap orelse (ble.Options{}).heap_size,
        .probe = Fault.observe,
        .fail_packet = Injection.fire,
        .sw0_sample = Timing.sw0,
        .masked_sample = Timing.masked,
    },
    .claims = &.{ hal.se.resources(), hal.radioaes.resources(), hal.flash.resources() },
} };
pub const panic = mz.panic;
pub const ble_observation = .writes;
var observations: api.Observations = .{};
comptime {
    mz.export_startup();
}

const Timing = struct {
    // One writer per maximum (same priority radio lines, SW0, PRIMASK).
    var irq: u32 = 0;
    var software: u32 = 0;
    var critical: u32 = 0;
    fn record(slot: *u32, n: u32) void {
        @atomicStore(u32, slot, @max(n, @atomicLoad(u32, slot, .monotonic)), .monotonic);
    }
    var erase_start: u32 = 0;
    var wait_bound: u32 = 0;
    var pending_since: u32 = 0;
    var longest_wait: u32 = 0;
    var unmasked: u32 = 0;
    var longest_service: u32 = 0;

    fn on_entry() void {
        const pending = @atomicRmw(u32, &pending_since, .Xchg, 0, .acquire);
        if (pending == 0) return;
        record(&longest_wait, hal.clocks.cycles() -% pending);
        record(&longest_service, hal.clocks.cycles() -% @atomicLoad(u32, &unmasked, .monotonic));
    }

    // A separate worst-phase sample on the short link. Observe a real
    // pending radio line before erasing. Hold the mask through verification
    // so the next handler measures the entire wait, including that overhead.
    fn pending_erase(page: *const hal.flash.KvFlash) !void {
        const cs = mz.interrupt.enter_critical_section();
        defer cs.leave();
        const limit = hal.clocks.cpu_deadline(20000);
        // A debugger that detaches stops the cycle counter, so count the looks too.
        for (0..limit.budget) |_| {
            if (hal.radio.interrupt_pending() or limit.expired()) break;
        }
        if (!hal.radio.interrupt_pending()) return error.NoRadioInterrupt;
        const since = hal.clocks.cycles();
        @atomicStore(u32, &pending_since, since, .release);
        defer @atomicStore(u32, &unmasked, hal.clocks.cycles(), .release);
        try page.erase(0);
        if (hal.clocks.cycles() == since) return error.CycleCounterStopped;
    }
    fn before_erase() void {
        @atomicStore(u32, &erase_start, hal.clocks.cycles(), .release);
    }
    fn radio(n: u32) void {
        const start_cycles = @atomicLoad(u32, &erase_start, .acquire);
        if (start_cycles != 0) record(&wait_bound, hal.clocks.cycles() -% n -% start_cycles);
        record(&irq, n);
    }
    fn sw0(n: u32) void {
        record(&software, n);
    }
    fn masked(n: u32) void {
        record(&critical, n);
    }
};

var host: api.Host = undefined;
var memory: ble.Memory = .{};
var until: u64 = 0;
var count: u32 = 0;
var counting_resets = false;
fn now() u64 {
    return ble.transport().now_ms();
}

// Like the nRF self-test, escape even a host procedure that treats Timeout
// as an idle poll. There is just one foreground user of this transport.
const Limited = struct {
    fn link() Transport {
        return .{ .ptr = &until, .vtable = &.{ .send_command_fn = command, .send_acl_fn = acl, .receive_fn = receive, .now_ms_fn = clock } };
    }
    fn command(_: *anyopaque, data: []const u8) Transport.Error!void {
        if (now() >= until) return error.TransportFailed;
        try ble.transport().send_command(data);
    }
    fn acl(_: *anyopaque, data: []const u8) Transport.Error!void {
        if (now() >= until) return error.TransportFailed;
        try ble.transport().send_acl(data);
    }
    fn clock(_: *anyopaque) u64 {
        return now();
    }
    fn receive(_: *anyopaque, ms: u32) Transport.Error!Transport.Packet {
        const wait = plan.receive_limit(now(), until, ms) orelse return error.TransportFailed;
        const end = now() + wait;
        const packet = while (true) {
            break ble.transport().receive(0) catch |err| {
                if (err != error.Timeout or now() >= end) return err;
                continue;
            };
        };
        if (draining and packet.kind == .event) {
            const data = packet.data();
            if (plan.complete(data, 0x1009, 6)) {
                if (answered) return error.InvalidPacket;
                answered = true;
                return error.Timeout;
            }
            if (data.len == 7 and data[0] == 0x13 and data[2] == 1 and
                std.mem.readInt(u16, data[3..5], .little) == host.connection)
                credits += std.mem.readInt(u16, data[5..7], .little);
        }
        if (packet.kind == .event and plan.complete(packet.data(), 0x0c03, 0) and counting_resets) count += 1;
        return packet;
    }
};

fn start() !void {
    const priority = &mz.cpu.peripherals.scb.SHPR[14 - 4];
    const saved = priority.*;
    try hal.se.init();
    try ble.enable(&memory);
    if (priority.* != saved) return error.PendSV;
    const info = mz.chip.peripherals.DEVINFO;
    const expected = plan.address(info.EUI64H.raw, info.EUI64L.raw);
    const link = Limited.link();
    var peak: usize = 0;
    var live: usize = 0;
    counting_resets = true;
    defer counting_resets = false;
    for (1..21) |n| {
        try host.initialize();
        if (count != n) return error.Reset;
        if (!std.mem.eql(u8, &host.local_address, &expected)) return error.Address;
        if (n == 1) {
            peak = ble.memory_used();
            live = ble.live_bytes();
        }
        if (live != ble.live_bytes()) return error.LiveMemory;
        if (peak == 0 or peak != ble.memory_used()) return error.Memory;
        if (priority.* != saved) return error.PendSV;
    }
    try link.send_command(&.{ 2, 16, 0 });
    const event = try link.receive(1000);
    if (event.kind != .event or !plan.supported(event.data())) return error.SupportedCommands;
}

const packets = @import("ble_selftest_ccm.zig");
var times: packets.Times = .{};
fn ccm() !void {
    try packets.run(until, &count, &times);
}

const bench = @import("ble_selftest_link.zig");
var peer_ad: ?api.Advertisement = null;

fn advertisement(_: ?*anyopaque, ad: *const api.Advertisement) void {
    if (peer_ad == null and ad.event_type == 0 and std.mem.eql(u8, ad.name() orelse "", plan.h2_name)) peer_ad = ad.*;
}

fn scan() !void {
    host.on_advertisement = advertisement;
    defer host.on_advertisement = null;
    try host.scan(true);
    const end = now() + 12000;
    while (now() < end and peer_ad == null) try bench.poll(&host);
    try host.scan(false);
    const ad = peer_ad orelse return error.MissingPeer;
    if (ad.address_type != 0) return error.Address;
    count = 1;
    const peer = try connect();
    try host.write(peer.read_write, plan.swap, false);
    try host.disconnect();
    try host.advertise(plan.mg_name);
    for (1..plan.attempts + 1) |attempt| {
        while (host.connection == null) try bench.poll(&host);
        if (host.central) return error.Role;
        const incoming = observations.public_peer orelse return error.PrivatePeer;
        if (!std.mem.eql(u8, &ad.address, &incoming)) return error.WrongPeer;
        while (host.connection != null and bench.value(&host).len == 0) try bench.poll(&host);
        if (host.connection != null) break;
        if (!plan.retry(null, host.disconnect_reason, attempt, until -| now(), &establishment_losses)) return error.Disconnected;
        try host.resume_advertising();
    }
    if (!plan.report_matches(bench.value(&host), host.local_address)) return error.Report;
    count += 1;
}

fn connect() !api.Peer {
    return open(.default);
}

var establishment_losses: u32 = 0;
var connected_at: u64 = 0;
fn open(config: api.ConnectionParameters) !api.Peer {
    for (1..plan.attempts + 1) |attempt| {
        host.connection_status = null;
        host.disconnect_reason = null;
        return attempt_connection(config) catch |err| {
            if (host.connection != null or !plan.retry(host.connection_status, host.disconnect_reason, attempt, until -| now(), &establishment_losses)) return err;
            continue;
        };
    }
    return error.ConnectionFailed;
}

fn attempt_connection(config: api.ConnectionParameters) !api.Peer {
    if (peer_ad) |ad| try host.connect_address(ad, 8000, config) else try host.connect_named(plan.h2_name, 8000, config);
    connected_at = now();
    if (!host.central) return error.Role;
    return host.discover();
}

fn roles() !void {
    while (host.connection != null) {
        try bench.poll(&host);
        if (host.connection != null) {
            try bench.send(&host);
            count = host.server.?.counter;
        }
    }
    if (count != plan.notifications or !std.mem.eql(u8, bench.value(&host), plan.acknowledged)) return error.PeerSequence;
    const peer = try connect();
    try bench.exchange(&host, peer, Limited.link(), until);
    count += plan.notifications;
    try host.disconnect();
}

var security: bench.Security = .{};
fn pairing() !void {
    try security.configure(&host, ble.security_crypto());
    for ([_]bool{ false, true }) |resuming| {
        security.number = null;
        const peer = try connect();
        const session = if (host.security) |*s| s else return error.NoSession;
        if (session.bonded != resuming) return error.Bond;
        try host.secure();
        const proof = try security.proof(&host, resuming);
        // Encryption Change can reach the peripheral after the central.
        var reply: [20]u8 = undefined;
        while (true) {
            const n = try host.read(peer.read_write, &reply);
            if (n == 0) continue;
            if (!std.mem.eql(u8, reply[0..n], &proof)) return error.PeerSecurity;
            break;
        }
        count += 1;
        if (!resuming) try host.disconnect();
    }
}

var stream: plan.Stream = .{};
var jobs: u32 = 0;
var peer_loss: ?u8 = null;

fn on_stream(h: *const api.Host, tx: bool, data: []const u8) void {
    if (tx or data.len == 0 or data[0] != 0x1b) return;
    if (data.len < 3 or std.mem.readInt(u16, data[1..3], .little) != h.peer_notify) {
        stream.wrong = true;
        return;
    }
    stream.observe(data[3..]);
}

fn load() !void {
    const peer = try host.discover();
    try host.write(peer.read_write, plan.load, false);
    host.on_att_packet = on_stream;
    defer host.on_att_packet = null;
    try host.subscribe(peer);
    const crypto = hal.smp_crypto.interface();
    const end = @min(until -| 3000, now() + 12000);
    while (now() < end and stream.losses() == plan.stream_len) {
        try bench.poll(&host);
        if (host.connection == null) return error.Disconnected;
    }
    var overlap = false;
    while (now() < end and stream.losses() != 0) {
        // Only what arrives while the CPU computes may count as overlap.
        while (ble.packet_ready()) try bench.poll(&host);
        const before = stream.losses();
        // No host work for longer than the maximum default interval.
        const resume_at = now() + api.Host.max_connection_interval_us / 1000 + 2;
        while (now() < resume_at) {
            try crypto.start(.key_pair);
            defer crypto.cancel();
            while (true) {
                if (now() >= until) return error.Timeout;
                if (try crypto.step()) |result| {
                    var pair = result;
                    defer std.crypto.secureZero(u8, std.mem.asBytes(&pair));
                    if (pair != .key_pair) return error.Job;
                    jobs += 1;
                    break;
                }
            }
        }
        while (ble.packet_ready()) try bench.poll(&host);
        if (stream.advanced(before)) overlap = true;
        if (host.connection == null or !host.security.?.encrypted) return error.Insecure;
    }
    try host.write(peer.cccd, &.{ 0, 0 }, false);
    count = plan.stream_len - stream.losses();
    try host.write(peer.read_write, &.{ 'A', @intCast(count) }, false);
    var data: [20]u8 = undefined;
    if (try host.read(peer.read_write, &data) != 3 or data[0] != 'L') return error.BadAck;
    peer_loss = data[2];
    if (!overlap or jobs == 0 or stream.wrong or stream.losses() != 0 or data[1] != plan.stream_len or data[2] != 0) return error.Stream;
}

var loss_ms: u64 = 0;
fn end_link() !void {
    const peer = try host.discover();
    const timeout = host.supervision_timeout_ms;
    try host.write(peer.read_write, plan.silence, false);
    const sent = now();
    while (host.connection != null) try bench.poll(&host);
    loss_ms = now() - sent;
    if (!plan.supervision(host.disconnect_reason, loss_ms, timeout)) return error.Supervision;
    count = 1;
    const back = try connect();
    if (connected_at - sent < plan.pause_ms) return error.EarlyReturn;
    try bench.readback(&host, back.read_write, plan.recovered);
    count += 1;
    try host.disconnect();
}

var negotiated: ?api.ConnectionObservation = null;
fn parameters(info: api.ConnectionObservation) void {
    negotiated = info;
}

var response_us: ?u64 = null;
fn mark_response(_: *const api.Host, tx: bool, data: []const u8) void {
    if (!tx and std.mem.eql(u8, data, &.{0x13})) response_us = observations.received_us;
}

fn sweep(result: *plan.Sweep, page: *const hal.flash.KvFlash, profile: plan.FlashCase, offset: u32) !void {
    negotiated = null;
    const peer = try open(.{
        .interval_min = profile.interval,
        .interval_max = profile.interval,
        .latency = profile.latency,
        .supervision_timeout = profile.timeout,
    });
    const token = [_]u8{ 'F', @intCast(count) };
    response_us = null;
    host.on_att_packet = mark_response;
    defer host.on_att_packet = null;
    try host.write(peer.read_write, &token, false);
    // The received ATT response locates a live connection event.
    const anchor = response_us orelse return error.NoAnchor;
    const actual = negotiated orelse return error.NoParameters;
    if (actual.interval != profile.interval or actual.latency != profile.latency or actual.supervision_timeout != profile.timeout) return error.Parameters;
    while (hal.time.get_time_since_boot() < anchor + offset) {
        if (now() >= until) return error.Timeout;
    }
    for (0..profile.pages()) |_| {
        if (now() >= until) return error.Timeout;
        defer @atomicStore(u32, &Timing.erase_start, 0, .release);
        try page.erase(0);
    }
    result.survived = false;
    try bench.readback(&host, peer.read_write, &token);
    if (host.connection == null) return error.Disconnected;
    result.survived = true;
    if (profile.interval == 12) probe_wait(page, peer, &token) catch |err| {
        result.probe = err;
    };
}

fn probe_wait(page: *const hal.flash.KvFlash, peer: api.Peer, token: []const u8) !void {
    try spin(30);
    try bench.readback(&host, peer.read_write, token);
    hal.flash.selftest.before_command = null;
    defer hal.flash.selftest.before_command = Timing.before_erase;
    try Timing.pending_erase(page);
    // Unmasking alone does not make the CPU take the interrupt before the next instruction.
    const limit = hal.clocks.cpu_deadline(1000);
    for (0..limit.budget) |_| {
        if (@atomicLoad(u32, &Timing.pending_since, .acquire) == 0 or limit.expired()) break;
    }
    if (@atomicLoad(u32, &Timing.pending_since, .acquire) != 0) return error.NotServed;
    if (@atomicLoad(u32, &Timing.longest_service, .monotonic) > hal.clocks.rates.cpu / 1000) return error.NotServed;
    try bench.readback(&host, peer.read_write, token);
}

fn flash() !void {
    const storage = @import("storage_selftest.zig");
    var page = try hal.flash.KvFlash.init(storage.scratch, hal.flash.physical_page_size, storage.budgets);
    defer page.deinit();
    observations.on_connection = parameters;
    defer observations.on_connection = null;
    hal.flash.selftest.before_command = Timing.before_erase;
    defer hal.flash.selftest.before_command = null;
    var failed = false;
    for (plan.flash_cases) |profile| {
        const period = @as(u32, profile.interval) * 1250;
        for ([_]u32{ 0, period / 2, period - 5000 }) |offset| {
            @atomicStore(u32, &Timing.wait_bound, 0, .monotonic);
            if (now() >= until or ble.fault() != null) return error.SweepInterrupted;
            var result: plan.Sweep = .{};
            sweep(&result, &page, profile, offset) catch |err| {
                result.failure = err;
            };
            if (host.connection != null) host.disconnect() catch |err| {
                result.cleanup = err;
            };
            console.print("erase interval_us={d} latency={d} offset_us={d} pages={d} irq_wait_bound_cycles={d} survived={?} sweep={?t} probe={?t} cleanup={?t}\r\n", .{
                period, profile.latency, offset, profile.pages(), @atomicLoad(u32, &Timing.wait_bound, .monotonic), result.survived, result.failure, result.probe, result.cleanup,
            });
            if (result.survived == true) count += 1;
            if (!result.passed()) failed = true;
            if (host.connection != null) try host.initialize();
        }
    }
    if (failed) return error.SweepFailed;
}

var queue: plan.Backlog = .{};
var draining = false;
var answered = false;
var credits: u32 = 0;
var held: u32 = 0;

fn queued_report(_: ?*anyopaque, ad: *const api.Advertisement) void {
    if (ad.address_type == 0 and ad.event_type == 3 and ad.len == 31 and
        std.mem.eql(u8, &ad.address, &peer_ad.?.address) and
        std.mem.eql(u8, &ad.bytes, &plan.report(plan.priming))) queue.reports += 1;
}

fn queued_notification(h: *const api.Host, tx: bool, data: []const u8) void {
    if (tx or data.len == 0 or data[0] != 0x1b) return;
    if (data.len < 3 or std.mem.readInt(u16, data[1..3], .little) != h.peer_notify) {
        queue.wrong = true;
        return;
    }
    queue.push(data[3..]);
}

fn spin(ms: u32) !void {
    const end = now() + ms;
    if (end >= until) return error.Timeout;
    while (now() < end) {}
}

fn no_polling() !void {
    try fill(null);
    try fill(held);
}

// Only issue raw commands with the host idle. During error recovery HCI
// Reset supersedes any unread packets from the abandoned fill.
fn scan_command(bytes: []const u8) !void {
    const link = Limited.link();
    try link.send_command(bytes);
    const end = @min(until, now() + 1000);
    while (now() < end) {
        const packet = try link.receive(@intCast(end -| now()));
        if (packet.kind == .event and plan.complete(packet.data(), std.mem.readInt(u16, bytes[0..2], .little), 0)) return;
        if (bytes[0] != 3) return error.ScanCommand;
    }
    return error.Timeout;
}

fn fill(reference: ?u32) !void {
    // Preserve cleanup time even when the foreground operation times out.
    const deadline = until;
    if (now() + 3000 >= deadline) return error.Timeout;
    until -= 3000;
    const result = filtered_fill(reference);
    until = deadline;
    result catch |err| {
        // Reset disables scanning and restores the unfiltered policy.
        scan_command(&.{ 3, 12, 0 }) catch |cleanup| {
            console.print("scan reset failed {t} after {t}\r\n", .{ cleanup, err });
            return cleanup;
        };
        try restore_scan();
        return err;
    };
}

fn restore_scan() !void {
    try scan_command(&plan.scan_parameters(false));
    try scan_command(&.{ 0x10, 0x20, 0 });
}

fn filtered_fill(reference: ?u32) !void {
    queue = .{};
    answered = false;
    credits = 0;
    held = 0;
    count = 0;
    const peer = try open(.{ .interval_min = 12, .interval_max = 12, .latency = 0, .supervision_timeout = 1000 });
    if (host.supervision_timeout_ms != 10000 or host.acl_capacity != 3 or host.acl_packet_size < 251) return error.Capacity;
    host.on_advertisement = queued_report;
    defer host.on_advertisement = null;
    host.on_att_packet = queued_notification;
    defer host.on_att_packet = null;
    while (host.acl_credits != host.acl_capacity or ble.packet_ready()) try bench.poll(&host);
    try scan_command(&.{ 0x10, 0x20, 0 });
    try scan_command(&plan.accept_peer(peer_ad.?.address));
    try scan_command(&plan.scan_parameters(true));
    try scan_command(&.{ 0x0c, 0x20, 2, 1, 0 });
    try host.write(peer.read_write, plan.flood, false);
    try host.subscribe(peer);
    const priming_limit = now() + 3000;
    while (queue.reports == 0 or host.acl_credits != 3) {
        if (now() >= priming_limit or host.connection == null) return error.Priming;
        try bench.poll(&host);
    }
    if (queue.received != plan.priming or queue.wrong or host.acl_credits != 3) return error.Priming;
    queue.reports = 0;
    // H2 fills the queues and resets within eighteen seconds of starting
    // the reports. No receive, even to fetch a credit, across either spin.
    try spin(19000);
    if (!ble.packet_ready()) return error.Empty;
    const link = Limited.link();
    var acl: [255]u8 = @splat(0);
    std.mem.writeInt(u16, acl[0..2], host.connection.?, .little);
    acl[2..8].* = .{ 251, 0, 247, 0, 4, 0 };
    for (0..3) |_| {
        try link.send_acl(&acl);
        host.acl_credits -= 1;
    }
    try link.send_command(&.{ 9, 16, 0 });
    try spin(10500);
    draining = true;
    defer draining = false;
    while (host.connection != null or !answered or ble.packet_ready()) try bench.poll(&host);
    draining = false;
    if (host.disconnect_reason != 8) return error.Reason;
    // Core Vol 4 Part E §4.3: a disconnection frees the outstanding buffers,
    // with or without an event that returns them.
    if (credits > 3) return error.Credits;
    try host.scan(false);
    try restore_scan();
    const back = try connect();
    var data: [20]u8 = undefined;
    if (try host.read(back.read_write, &data) != 9 or data[0] != 'Q') return error.NoReport;
    const submitted = std.mem.readInt(u32, data[1..5], .little);
    const outstanding = std.mem.readInt(u16, data[5..7], .little);
    const stalled = std.mem.readInt(u16, data[7..9], .little);
    held = submitted -| outstanding -| plan.priming;
    console.print("fill submitted={d} outstanding={d} consumed={d} backlog={d} stalled_ms={d} drained={d}\r\n", .{
        submitted, outstanding, plan.priming, held, stalled, queue.received - plan.priming,
    });
    if (outstanding == 0 or !queue.full(held, stalled, reference)) return error.Backlog;
    count = held;
    try host.disconnect();
}

const Injection = struct {
    // PRIMASK serializes foreground arming with the masked CCM hook.
    var armed: ?plan.Direction = null;
    var fired: u32 = 0;
    fn arm(direction: ?plan.Direction) void {
        const cs = mz.interrupt.enter_critical_section();
        defer cs.leave();
        armed = direction;
    }
    fn fire(encrypt: bool, data: []const u8) bool {
        const direction = armed orelse return false;
        if (!plan.target(direction, encrypt, data)) return false;
        armed = null;
        _ = @atomicRmw(u32, &fired, .Add, 1, .monotonic);
        return true;
    }
    fn total() u32 {
        return @atomicLoad(u32, &fired, .monotonic);
    }
};

fn resume_secure(peer: api.Peer) !void {
    security.number = null;
    try host.secure();
    const proof = try security.proof(&host, true);
    var data: [20]u8 = undefined;
    while (true) {
        const n = try host.read(peer.read_write, &data);
        if (std.mem.eql(u8, data[0..n], &proof)) return;
    }
}

fn engine_failure() !void {
    var peer = try connect();
    try resume_secure(peer);
    for ([_]plan.Direction{ .tx, .rx }, 1..) |direction, attempt| {
        try host.write(peer.read_write, &.{ 'E', @backingInt(direction) }, false);
        Injection.arm(direction);
        defer Injection.arm(null);
        if (direction == .tx) {
            try host.write(peer.read_write, plan.plaintext, true);
        } else {
            var data: [20]u8 = undefined;
            if (host.read(peer.read_write, &data)) |_| return error.Plaintext else |err| switch (err) {
                error.Disconnected, error.Timeout => {},
                else => return err,
            }
        }
        while (host.connection != null) try bench.poll(&host);
        const local = host.disconnect_reason;
        if (Injection.total() != attempt or ble.crypto_failures() != Injection.total()) return error.Injection;
        peer = try connect();
        var report: [20]u8 = undefined;
        const n = try host.read(peer.read_write, &report);
        const valid = plan.engine_report(direction, local, report[0..n]);
        console.print("engine {t} local_reason={?x} peer_report={any} valid={}\r\n", .{ direction, local, report[0..n], valid });
        try resume_secure(peer);
        if (valid) count += 1;
    }
    try host.disconnect();
    if (count != 2) return error.EngineReport;
}

const Fault = struct {
    const p = mz.chip.peripherals;
    var progress: plan.Progress = .{};
    var invalid_boot = false;
    var inside_send = false;
    var entered: bool = false;
    const assertion_code = 0x54455354;

    fn begin() void {
        // Same BURAM access and reset source as rail_events.zig.
        hal.write_alias_bits(&p.CMU.CLKEN0, .set, &.{"BURAM"});
        var words: [7]u32 = undefined;
        for (&words, 0..) |*word, i| word.* = @backingInt(p.BURAM.RET[i].REG.read().RETREG);
        p.BURAM.RET[0].REG.write(.{ .RETREG = @fromBackingInt(0) });
        progress = plan.Progress.after_reset(hal.power.reset_cause_bits(hal.power.reset_cause), words) catch {
            invalid_boot = true;
            return;
        };
    }

    fn restart(since: u64) !void {
        if (progress.boots >= plan.Progress.max_boots or now() >= until) return error.BootLimit;
        if (progress.boots == 1) print_timing();
        progress.elapsed += @intCast(now() - since);
        progress.losses = establishment_losses;
        const words = progress.record();
        console.flush();
        // Publish the marker last. A reset during a case cannot replay it.
        for (1..words.len) |i| p.BURAM.RET[i].REG.write(.{ .RETREG = @fromBackingInt(words[i]) });
        p.BURAM.RET[0].REG.write(.{ .RETREG = @fromBackingInt(words[0]) });
        // Without a record the next boot would start the whole test again, for ever.
        for (words, 0..) |word, i| if (@backingInt(p.BURAM.RET[i].REG.read().RETREG) != word) return error.Record;
        hal.power.request_reset();
    }

    fn observe(event: ble.Probe) void {
        if (event == .radio) Timing.on_entry();
        if (event == .accepted and inside_send) {
            inside_send = false;
            ble.test_fault(.{ .hci = -99 });
        } else if (ble.fault() != null) {
            @atomicStore(bool, &entered, true, .monotonic);
        }
    }

    fn trap() callconv(.c) void {
        @atomicStore(bool, &entered, true, .monotonic);
    }

    fn check_calls() !void {
        const link = ble.transport();
        const command = &[_]u8{ 9, 16, 0 };
        while (host.acl_credits != host.acl_capacity or ble.packet_ready()) try bench.poll(&host);
        if (host.connection == null or ble.fault() != null) return error.Link;
        const first = progress.boots == 1;
        inside_send = !first;
        try link.send_command(command);
        if (first) {
            while (!ble.packet_ready()) if (now() >= until) return error.Timeout;
            ble.test_fault(.{ .rail = assertion_code });
        }
        const reason = ble.fault() orelse return error.NoFault;
        if (first) {
            if (reason != .rail or reason.rail != assertion_code) return error.Assertion;
        } else if (inside_send or reason != .hci or reason.hci != -99) return error.Foreground;
        if (!ble.packet_ready() or mz.cpu.interrupt.is_enabled(.SW0) or mz.cpu.interrupt.is_enabled(.PROTIMER)) return error.Lines;
        ble.radio_interrupt(trap);
        ble.sw0();
        if (ble.enable(&memory)) |_| return error.Enabled else |err| if (err != error.ControllerFailed) return err;
        if (link.send_command(command)) |_| return error.Command else |err| if (err != error.TransportFailed) return err;
        if (link.send_acl(&.{ 0, 0, 0, 0 })) |_| return error.Acl else |err| if (err != error.TransportFailed) return err;
        if (link.receive(0)) |packet| {
            if (packet.kind != .event or !plan.complete(packet.data(), 0x1009, 6)) return error.Slot;
        } else |err| if (first or err != error.TransportFailed) return err;
        if (link.receive(0)) |_| return error.Receive else |err| if (err != error.TransportFailed) return err;
        try spin(host.supervision_timeout_ms + 1100);
        if (@atomicLoad(bool, &entered, .monotonic) or ble.crypto_failures() != Injection.total()) return error.LibraryEntry;
    }

    fn run() !void {
        if (invalid_boot) return error.BootLimit;
        const since = now();
        if (progress.boots == 1) {
            try hal.se.random(std.mem.asBytes(&progress.token));
        } else {
            try hal.se.init();
            try ble.enable(&memory);
            try host.initialize();
            const peer = try connect();
            var data: [20]u8 = undefined;
            const n = try host.read(peer.read_write, &data);
            const confirmed = progress.confirm(data[0..n]);
            console.print("fault case={d} peer_timeout={}\r\n", .{ progress.boots - 1, confirmed });
            count = progress.confirmed;
            if (progress.boots == plan.Progress.max_boots) {
                try host.disconnect();
                if (!progress.passed or count != 2) return error.EarlierFailure;
                return;
            }
        }
        const peer = if (progress.boots == 1) try connect() else try host.discover();
        try host.write(peer.read_write, &progress.request(progress.boots), false);
        security.finish(&host);
        check_calls() catch |err| {
            progress.passed = false;
            console.print("fault case={d} error={t}\r\n", .{ progress.boots, err });
        };
        try restart(since);
    }
};

const Verdict = plan.Verdict;
const Part = struct {
    name: []const u8,
    ms: u32,
    run: *const fn () anyerror!void,
    /// Opens a link of its own, so it also runs after a failure of the part before it.
    alone: bool = false,
};
const parts = [_]Part{
    .{ .name = "Start", .ms = 10000, .run = start },
    .{ .name = "CCM", .ms = 15000, .run = ccm },
    .{ .name = "Scan and advertise", .ms = 35000, .run = scan },
    .{ .name = "Peripheral and central", .ms = 30000, .run = roles },
    .{ .name = "Pairing", .ms = 65000, .run = pairing },
    .{ .name = "Load", .ms = 20000, .run = load },
    .{ .name = "End of link", .ms = 20000, .run = end_link },
    .{ .name = "Flash", .ms = 120000, .run = flash },
    .{ .name = "No polling", .ms = 105000, .run = no_polling, .alone = true },
    .{ .name = "Engine failure", .ms = 55000, .run = engine_failure, .alone = true },
    .{ .name = "Fault", .ms = 60000, .run = Fault.run, .alone = true },
};

pub fn main() void {
    console.reopen_console();
    hal.clocks.start_cycle_counter();
    host = .init_observing(Limited.link(), &observations);
    Fault.begin();
    var result: plan.Overall = .PASS;
    var runnable = true;
    for (parts) |part| {
        if ((Fault.invalid_boot or Fault.progress.boots > 1) and part.run != Fault.run) continue;
        const since = now();
        const previous = if (part.run == Fault.run) Fault.progress.elapsed else 0;
        until = since + part.ms - previous;
        count = 0;
        establishment_losses = if (part.run == Fault.run) Fault.progress.losses else 0;
        runnable = result == .PASS or (runnable and part.alone and ble.fault() == null);
        // The verdict has to survive the resets of Fault.
        if (part.run == Fault.run and result != .PASS) Fault.progress.passed = false;
        var verdict: Verdict = if (runnable) .PASS else .SKIP;
        var detail: []const u8 = "";
        if (verdict == .PASS) {
            var failure: ?anyerror = null;
            // An HCI Reset clears what a failed part left behind.
            if (result != .PASS) host.initialize() catch |err| {
                failure = err;
            };
            if (failure == null) part.run() catch |err| {
                failure = err;
            };
            const expired = now() >= until;
            const fault = ble.fault() != null or ble.crypto_failures() != Injection.total();
            verdict = plan.judge(failure, expired, fault);
            if (failure) |err| detail = @errorName(err);
            if (expired) detail = "PartTimeout";
            if (fault) detail = "ControllerFailure";
            if (verdict != .PASS) bench.Security.end_session(&host);
        }
        result = result.include(verdict);
        console.print("{s}: {t} count={d} ms={d} heap={d} live={d} losses_0x3E={d} {s}", .{ part.name, verdict, count, now() - since + previous, ble.memory_used(), ble.live_bytes(), establishment_losses, detail });
        if (part.run == ccm) {
            console.print(" max_cycles encrypt={d} decrypt={d} largest_limit={d}", .{ times.encrypt, times.decrypt, times.limit });
        }
        if (part.run == Fault.run) console.print(" boots={d}", .{Fault.progress.boots});
        if (part.run == flash) console.print(" max_irq_wait_cycles={d} after_unmask={d} cpu_hz={d}", .{ @atomicLoad(u32, &Timing.longest_wait, .monotonic), @atomicLoad(u32, &Timing.longest_service, .monotonic), hal.clocks.rates.cpu });
        if (part.run == engine_failure) console.print(" injected={d} unexpected={d}", .{ Injection.total(), plan.unexpected(ble.crypto_failures(), Injection.total()) });
        if (part.run == no_polling) console.print(" reports={d} credits={d} backlog={d} received={d}", .{ queue.reports, credits, held, queue.received });
        if (part.run == load) console.print(" jobs={d} lost={d} peer_lost={?d}", .{ jobs, stream.losses(), peer_loss });
        if (part.run == end_link) console.print(" supervision_ms={d}", .{loss_ms});
        console.print("\r\n", .{});
    }
    security.finish(&host);
    if (Fault.progress.boots == 1) print_timing();
    // Include interrupts during the verdict and timing lines. Release
    // PRIMASK before any console output.
    const final_fault, const failures = snapshot: {
        const cs = mz.interrupt.enter_critical_section();
        defer cs.leave();
        break :snapshot .{ ble.fault(), plan.unexpected(ble.crypto_failures(), Injection.total()) };
    };
    if (final_fault) |reason| console.print("controller fault {any}\r\n", .{reason});
    if (failures != 0) console.print("crypto_failures={d}\r\n", .{failures});
    console.print("ble_selftest: {t}\r\n", .{result.finish(final_fault != null, failures)});
    console.flush();
}

fn print_timing() void {
    console.print("max cycles radio={d} SW0={d} masked={d} cpu_hz={d}\r\n", .{ @atomicLoad(u32, &Timing.irq, .monotonic), @atomicLoad(u32, &Timing.software, .monotonic), @atomicLoad(u32, &Timing.critical, .monotonic), hal.clocks.rates.cpu });
}
