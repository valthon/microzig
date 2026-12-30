const std = @import("std");
const hal = @import("microzig").hal;
const ble = hal.radio.bluetooth;
var controller: ble.Controller = .{};
var host: ble.host.Host = undefined;
var pair_started = false;
var observations: ble.host.Observations = .{
    .on_connection = report_parameters,
    .on_value_write = receive_echo,
};
var timing: qualification.BleTiming = .{};
var advertising_seq: u8 = 0;
var echo: qualification.Echo = .{};
const options = @import("pair_options");
const qualification = @import("coex_qualification.zig");
const root = @import("root");
const connected_pair = @hasDecl(root, "connected_pair") and root.connected_pair;

pub fn start(allocator: std.mem.Allocator) !void {
    errdefer qualification.mark_failure(@src().fn_name);
    try controller.start(allocator);
    host = .init_observing(controller.transport(), &observations);
    if (connected_pair) pair_started = true;
    try host.initialize();
    try host.configure_advertising("MZ-COEX");
    try resume_link();
}

fn report_parameters(observation: ble.host.ConnectionObservation) void {
    const interval_us = @as(u32, observation.interval) * 1250;
    const latency = observation.latency;
    const supervision_ms = @as(u32, observation.supervision_timeout) * 10;
    timing.record(observation.received_us, (qualification.BleConnection{
        .interval_us = interval_us,
        .peripheral_latency = latency,
        .supervision_us = supervision_ms * 1000,
    }).limits());
    std.log.info("COEX BLE connection interval_us={d} latency={d} supervision_ms={d}", .{ interval_us, latency, supervision_ms });
}

fn peer_matches(address: u48) bool {
    const peer = observations.public_peer orelse return false;
    return std.mem.readInt(u48, &peer, .little) == address;
}

fn receive_echo(value: []const u8, received_us: ?u64) void {
    if (options.ble_peer) |address| {
        if (!peer_matches(address)) return;
    }
    if (value.len != 4) return echo.record_failure(value, .ble);
    const tag = std.mem.readInt(u32, value[0..4], .little);
    if (tag > 0xffff or tag >> 8 != options.run) return;
    const seq: u8 = @truncate(tag);
    const new = connected_pair and echo.completion(options.run, seq) == null;
    echo.record(@intCast(tag), received_us);
    if (new and echo.completion(options.run, seq) != null)
        if (received_us) |at| root.partner_reply(at);
}

/// Read on the task that polls the host.
pub fn connection_id() ?u32 {
    return if (host.connection != null and host.server.?.subscribed) host.connection_epoch else null;
}

pub fn service() !void {
    errdefer qualification.mark_failure(@src().fn_name);
    while (true) host.poll(0) catch |err| switch (err) {
        error.Timeout => return,
        else => return err,
    };
}

// The controller archive supplies the query declared in the ESP-IDF
// NimBLE controller/ble_ll_adv.h (with the vendor's r_ prefix).
extern fn r_ble_ll_adv_enabled() u8;

fn advertising_enabled() bool {
    const cs = @import("microzig").interrupt.enter_critical_section();
    defer cs.leave();
    return r_ble_ll_adv_enabled() != 0;
}

pub fn pause() !qualification.AdvertisingPause {
    errdefer qualification.mark_failure(@src().fn_name);
    try host.disconnect();
    try host.resume_advertising();
    const pause_evidence: qualification.AdvertisingPause = .{ .was_enabled = advertising_enabled() };
    try host.stop_advertising();
    try verify_activity_pause(pause_evidence);
    return pause_evidence;
}

pub fn resume_link() !void {
    errdefer qualification.mark_failure(@src().fn_name);
    var name_buf: [20]u8 = undefined;
    const name = try std.fmt.bufPrint(&name_buf, "MZ-COEX-{d}-{d}", .{ options.run, advertising_seq });
    try host.set_advertising_name(name);
    timing = .{};
    observations.subscription_received_us = null;
    const started = now_us();
    try host.resume_advertising();
    const result = wait_for_peer(started + subscription_us);
    const at = observations.subscription_received_us;
    const pass = (if (result) |_| true else |_| false) and qualification.meets_deadline(started, at, subscription_us);
    if (!@hasDecl(options, "fault")) std.log.info("COEX run={d} direction=ble_advertiser seq={d} {s} subscription_us={?d} limit_us={d}", .{
        options.run, advertising_seq, if (pass) "PASS" else "FAIL", if (at) |received| received -| started else null, subscription_us,
    });
    try result;
    if (!pass) return error.SubscriptionTimeout;
    if (options.ble_peer) |address| {
        if (!peer_matches(address)) return error.WrongBlePeer;
    }
    advertising_seq +%= 1;
}

pub fn stop() !void {
    errdefer qualification.mark_failure(@src().fn_name);
    if (connected_pair) {
        if (!pair_started) return;
        try release_pair(&controller, &host);
        pair_started = false;
        return;
    }
    if (host.connection != null) try host.disconnect();
    try controller.stop_for_coex();
}

pub fn release_pair(device: *ble.Controller, link_host: *ble.host.Host) !void {
    const deadline = now_us() + std.time.us_per_s;
    while (true) {
        stop_pair(device, link_host) catch |err| switch (err) {
            error.Busy, error.WouldBlock => {
                if (now_us() >= deadline) return err;
                // A connection event can arrive as advertising stops.
                link_host.poll(0) catch |poll_err| switch (poll_err) {
                    error.Timeout => {},
                    else => return poll_err,
                };
                hal.rtos.sleep(.from_ms(1));
                continue;
            },
            else => return err,
        };
        return;
    }
}

fn stop_pair(device: *ble.Controller, link_host: *ble.host.Host) !void {
    if (advertising_enabled()) try link_host.stop_advertising();
    if (link_host.connection != null) try link_host.disconnect();
    try device.stop_for_coex();
}

pub fn bench_start(allocator: std.mem.Allocator) !void {
    try controller.start(allocator);
}

pub fn bench_stop() !void {
    try controller.stop_for_coex();
}

pub fn bench_stop_observed(boundary: *const fn (bool) void) !void {
    try controller.stop_for_coex_observed(boundary);
}

pub fn bench_start_and_stop(allocator: std.mem.Allocator) !void {
    try bench_start(allocator);
    try bench_stop();
}

pub fn bench_session() ble.Session {
    return controller.session();
}

pub const RetirementTrial = struct {
    session: ble.Session = undefined,
    reader: ?*hal.rtos.Task = null,
    writer: ?*hal.rtos.Task = null,
    staged: std.atomic.Value(bool) = .init(false),
    reader_closed_at: ?u64 = null,
    reader_deadline: u64 = 0,
    writer_closed_at: ?u64 = null,

    pub fn start(self: *RetirementTrial, allocator: std.mem.Allocator) !void {
        self.session = bench_session();
        errdefer self.join(allocator);
        const task_options: hal.rtos.SpawnOptions = .{ .priority = .highest, .stack_size = 2048 };
        self.reader = try hal.rtos.spawn(allocator, receive_until_closed, .{self}, task_options);
        self.writer = try hal.rtos.spawn(allocator, hold_acl_until_closed, .{self}, task_options);
        const cutoff = now_us() + 100_000;
        while (true) {
            // Fail only after a check that started at or after the cutoff.
            const checked_at = now_us();
            const blocked = blocked: {
                const cs = @import("microzig").interrupt.enter_critical_section();
                defer cs.leave();
                break :blocked self.reader.?.wait == .queue;
            };
            if (blocked and self.staged.load(.acquire)) return;
            if (checked_at >= cutoff) return error.HciOverlapNotReached;
            hal.rtos.sleep(.from_ticks(1));
        }
    }

    pub fn join(self: *RetirementTrial, allocator: std.mem.Allocator) void {
        if (self.reader) |task| hal.rtos.wait_and_free(allocator, task);
        self.reader = null;
        if (self.writer) |task| hal.rtos.wait_and_free(allocator, task);
        self.writer = null;
    }

    pub fn retired_by_reset(self: *const RetirementTrial, reset_end: ?u64) bool {
        const cs = @import("microzig").interrupt.enter_critical_section();
        defer cs.leave();
        return qualification.hci_retired_by_reset(self.reader_closed_at, self.reader_deadline, self.writer_closed_at, reset_end);
    }

    fn receive_until_closed(self: *RetirementTrial) void {
        const cutoff = now_us() + 250_000;
        while (now_us() < cutoff) {
            const timeout_ms = 250;
            const deadline = now_us() + timeout_ms * 1000;
            _ = self.session.receive(timeout_ms) catch |err| {
                const cs = @import("microzig").interrupt.enter_critical_section();
                defer cs.leave();
                self.reader_deadline = deadline;
                if (err == error.NotEnabled) self.reader_closed_at = now_us();
                return;
            };
        }
    }

    fn hold_acl_until_closed(self: *RetirementTrial) void {
        // The bench suspends this valid HCI buffer before vendor ownership.
        self.session.bench_stage_acl(&.{ 1, 0, 1, 0, 0 }, &self.staged) catch |err| {
            const cs = @import("microzig").interrupt.enter_critical_section();
            defer cs.leave();
            if (err == error.NotEnabled) self.writer_closed_at = now_us();
        };
    }
};

pub fn bench_verify_restart(retired: ble.Session) !void {
    // Bluetooth Core Vol 4 Part E §7.4.1, HCI Read Local Version Information.
    const request = [_]u8{ 0x01, 0x10, 0 };
    if (retired.send_command(&request)) |_| return error.StaleBleSession else |err| {
        if (err != error.NotEnabled) return err;
    }
    try bench_verify_current();
}

pub fn bench_verify_current() !void {
    const request = [_]u8{ 0x01, 0x10, 0 };
    const session = bench_session();
    try session.send_command(&request);
    const deadline = now_us() + 100_000;
    while (true) {
        // Missing only after a receive that started at or after the deadline
        // returned no response, whether it timed out or returned another packet.
        const waited_from = now_us();
        if (session.receive(10)) |packet| {
            const bytes = packet.data();
            if (packet.kind == .event and bytes.len >= 6 and bytes[0] == 0x0e and std.mem.eql(u8, bytes[3..5], request[0..2])) {
                if (bytes[5] != 0) return error.BleRestartCommandFailed;
                return;
            }
        } else |err| if (err != error.Timeout) return err;
        if (waited_from >= deadline) return error.MissingBleRestartResponse;
    }
}

pub fn verify_activity_pause(evidence: qualification.AdvertisingPause) !void {
    try service();
    if (!evidence.verified(advertising_enabled(), host.connection != null)) return error.BleAdvertisingPauseUnverified;
}

pub fn bench_check_disable_samples(expected: u32) !void {
    const samples = ble.bench_disable_durations();
    std.log.info("COEX run={d} direction=ble_disable count={d} min_ticks={d} max_ticks={d} tick_hz=16000000", .{
        options.run, samples.count, samples.min_ticks, samples.max_ticks,
    });
    if (samples.count != expected) return error.MissingDisableSamples;
}

pub fn send_probe(run: u8, seq: u8) !bool {
    errdefer qualification.mark_failure(@src().fn_name);
    const tag: u32 = (@as(u32, run) << 8) | seq;
    echo.start(run, seq);
    host.server.?.counter = tag -% 1;
    host.server.?.value_len = 0;
    return host.notify() catch |err| switch (err) {
        error.Timeout, error.Disconnected, error.NoBuffer => {
            std.log.info("COEX run={d} direction=ble_echo seq={d} submission={t}", .{ run, seq, err });
            return false;
        },
        else => return err,
    };
}

pub fn probe_completion(run: u8, seq: u8) ?qualification.Receipt {
    return echo.completion(run, seq);
}

pub fn probe_failure(run: u8, seq: u8) ?qualification.NetworkFailure {
    return echo.failure(run, seq);
}

const Host = ble.host.Host;
const discovery_us = qualification.ble_discovery_us(Host.advertising_interval_us, Host.scan_interval_us, Host.scan_window_us);
const initiation_us = qualification.ble_discovery_us(Host.advertising_interval_us, Host.initiating_scan_us, Host.initiating_scan_us);
// Bluetooth Core Vol 6 Part B §§4.4.4, 4.5 and 4.5.2. Allow six events
// to establish the connection, then a supervision interval for ATT discovery
// and CCCD write. The ATT budget is a bench policy, with no delivery guarantee.
const subscription_us = discovery_us + initiation_us + 6 * Host.max_connection_interval_us + Host.initial_supervision_us;

pub fn connection_timing() *const qualification.BleTiming {
    return &timing;
}

fn wait_for_peer(cutoff: u64) !void {
    errdefer qualification.mark_failure(@src().fn_name);
    var drain: usize = ble.receive_queue_capacity;
    while (host.connection == null or !host.server.?.subscribed) {
        const expired = now_us() >= cutoff;
        if (expired) {
            if (drain == 0) return error.SubscriptionTimeout;
            drain -= 1;
        }
        host.poll(if (expired) 0 else 1) catch |err| {
            if (err != error.Timeout) return err;
            if (expired) return error.SubscriptionTimeout;
        };
    }
}

fn now_us() u64 {
    return hal.time.get_time_since_boot().to_us();
}
