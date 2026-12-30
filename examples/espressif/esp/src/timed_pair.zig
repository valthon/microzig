//! The other protocol of the timed 802.15.4 self-tests that share the radio
//! with Wi-Fi or BLE: started and idle, or active. BLE advertises,
//! Wi-Fi scans all channels again and again. With -Dtimed_pair_connected=true
//! the last load keeps one connection open and sends echo probes throughout.
const std = @import("std");
const bench = @import("ieee802154_bench.zig");
const timed = @import("selftest_ieee802154_timed.zig");
const stack_usage = @import("stack_usage.zig");
const options = @import("pair_options");
const verdict = @import("timed_pair_verdict.zig");
const microzig = bench.microzig;
const hal = bench.hal;
const radio = hal.radio;
const Load = timed.Load;
pub const is_h2 = hal.compatibility.chip == .esp32_h2;

/// Ends the names of a pair image and its suite.
pub const suffix = if (options.wifi) "_wifi" else "_ble";
pub const connected = options.timed_pair_connected;
// Keep room for the main stack and the connected workload's heap. The
// console still prints each line live.
pub const connected_report_len = 8 * 1024;
const connected_wifi = connected and options.wifi;
const WifiLink = @import("coex_ieee802154_wifi.zig");
pub const ble_observation: microzig.drivers.base.HCI_Transport.Observation =
    if (connected and options.ble) .writes else .none;

comptime {
    if (connected_wifi) _ = WifiLink.exports;
}

pub const microzig_options: microzig.Options = .{
    .cpu = .{ .interrupt_stack = .{ .enable = true, .size = if (is_h2) 6144 else 8192 } },
    .interrupts = .{
        .interrupt26 = if (options.wifi) radio.wifi_connect_154_interrupt_handler else null,
        .interrupt28 = if (options.ble) radio.bluetooth.interrupt_handler else null,
        .interrupt29 = radio.ieee802154_portable.interrupt_handler,
        .interrupt30 = if (is_h2) null else radio.interrupt_handler,
        .interrupt31 = hal.rtos.interrupt_handler,
    },
    .hal = .{
        .usb_serial_jtag_log_hold_size = 0,
        .rtos = .{ .enable = true, .priority_bits = 5, .preempt_same_priority_tasks_on_tick = true, .paint_stack_byte = if (options.wifi or connected) 0xa5 else null },
        .radio = .{
            .radios = .{ .wifi = options.wifi, .ble = options.ble, .ieee802154 = true },
            .wifi = if (connected_wifi) .{ .on_packet_received = WifiLink.receive, .on_event = WifiLink.on_event } else .{},
        },
    },
};
const clock_config: hal.clocks.Config = .init_comptime(cpu_clk_hz);
pub const cpu_clk_hz = options.cpu_clk_hz;

pub fn init() void {
    hal.init_sequence(clock_config);
}

var static_storage: [if (is_h2) 48 * 1024 else 112 * 1024]u8 align(16) = undefined;
var shared_heap: radio.SharedHeap = undefined;

pub fn prepare_radio() !void {
    shared_heap = try .init(&static_storage);
    try radio.attach_shared_heap(&shared_heap);
}

pub const partner = if (options.wifi) Wifi else Ble;

pub const Connection = struct {
    const link = if (options.wifi) WifiLink else @import("coex_ieee802154_ble.zig");
    const period_us = 20_000;

    var initial: ?u32 = null;
    var stopping: std.atomic.Value(bool) = .init(false);
    // The receive callback publishes under the interrupt mask.
    var traffic: verdict.Traffic = .{};
    // Read by the suite task only after join. The traffic task owns the BLE
    // host from spawn through join, and the suite task owns it outside that.
    var failure: ?anyerror = null;

    pub fn start(s: *timed.Session) !?*hal.rtos.Task {
        const task = try start_task(s);
        const deadline = now() + std.time.us_per_s;
        while (now() < deadline) {
            if (snapshot().count != 0) return task;
            hal.rtos.sleep(.from_ms(1));
        }
        if (snapshot().count != 0) return task;
        finish_load(s, task, false);
        return null;
    }

    fn start_task(s: *timed.Session) !*hal.rtos.Task {
        if (options.wifi and (!options.wifi_ssid_configured or options.wifi_peer == null)) return error.MissingWifiPeerConfig;
        errdefer link.stop() catch |err| s.abandoned("partner_stop", err);
        try link.start(timed.heap.allocator());
        initial = link.connection_id() orelse return error.WrongLoad;
        return hal.rtos.spawn(shared_heap.heap.allocator(), run, .{}, .{ .name = "traffic", .priority = @fromBackingInt(2), .stack_size = 8192 });
    }

    pub fn finish(s: *timed.Session, task: *hal.rtos.Task) void {
        finish_load(s, task, true);
    }

    fn finish_load(s: *timed.Session, task: *hal.rtos.Task, started: bool) void {
        defer link.stop() catch |err| s.abandoned("partner_stop", err);
        {
            const cs = microzig.interrupt.enter_critical_section();
            defer cs.leave();
            stopping.store(true, .release);
            traffic.end = now();
        }
        hal.rtos.join(task);
        s.judge_stack("stack_traffic", .{ .size = task.stack.len, .free = stack_usage.task_untouched(task) });
        hal.rtos.free_exited_task(shared_heap.heap.allocator(), task);
        service() catch |err| {
            if (failure == null) failure = err;
        };
        if (failure) |err| timed.print("RESULT {s} partner_traffic error={t}", .{ timed.label(), err });
        // The answers that still wait in a queue count too.
        hal.rtos.sleep(.from_ms(20));
        const record = snapshot();
        const final = link.connection_id();
        const timing: ?*const @import("coex_qualification.zig").BleTiming = if (options.wifi) null else link.connection_timing();
        const limit: ?u32 = if (timing) |ble| blk: {
            const limits = ble.at(record.end) orelse break :blk null;
            break :blk limits.gap_us;
        } else verdict.Traffic.wifi_limit_us;
        timed.print("RESULT {s} partner_connected answers={d} longest_gap_us={d} limit_us={?d} initial={?d} final={?d}", .{
            timed.label(), record.count, record.longest_gap(), limit, initial, final,
        });
        if (started and failure == null and record.passes(initial, final, timing)) {
            s.check("partner_connected", true, "", .{});
        } else {
            s.abandoned("partner_connected", error.WrongLoad);
        }
    }

    fn now() u64 {
        return hal.time.get_time_since_boot().to_us();
    }

    pub fn record_reply(at: u64) void {
        const cs = microzig.interrupt.enter_critical_section();
        defer cs.leave();
        if (options.wifi) traffic.record(at) else traffic.record_ble(at, link.connection_timing());
    }

    fn snapshot() verdict.Traffic {
        const cs = microzig.interrupt.enter_critical_section();
        defer cs.leave();
        return traffic;
    }

    fn service() !void {
        if (options.wifi) link.service() else try link.service();
    }

    fn run() void {
        exchange() catch |err| {
            failure = err;
        };
    }

    fn exchange() !void {
        var seq: u8 = 0;
        while (!stopping.load(.acquire)) : (seq +%= 1) {
            try service();
            if (!verdict.same_connection(initial, link.connection_id())) return error.WrongLoad;
            const offered = now();
            if (options.wifi) {
                _ = link.send_probe(options.run, seq, offered);
            } else {
                _ = try link.send_probe(options.run, seq);
            }
            while (!stopping.load(.acquire) and now() - offered < period_us) {
                try service();
                hal.rtos.sleep(.from_ms(1));
            }
        }
    }
};

const Ble = struct {
    const bluetooth = radio.bluetooth;
    var controller: bluetooth.Controller = .{};
    var host: bluetooth.host.Host = undefined;

    pub fn enter(load: Load) !void {
        switch (load) {
            .none => {},
            .idle => {
                try controller.start(timed.heap.allocator());
                current = .idle;
                host = .init(controller.transport());
                try host.initialize();
            },
            .active => {
                try host.configure_advertising("MZ-TIMED");
                try host.resume_advertising();
            },
        }
        current = load;
    }

    var current: Load = .none;

    /// A central that connects ends the advertising.
    pub fn report() !void {
        if (current == .none) return;
        while (true) host.poll(0) catch |err| switch (err) {
            error.Timeout => break,
            else => return err,
        };
        const advertising = blk: {
            const cs = microzig.interrupt.enter_critical_section();
            defer cs.leave();
            break :blk r_ble_ll_adv_enabled() != 0;
        };
        timed.print("RESULT {s} partner=ble advertising={}", .{ timed.label(), advertising });
        if (advertising != (current == .active)) return error.WrongLoad;
    }

    pub fn leave() !void {
        if (current == .none) return;
        if (connected) {
            try @import("coex_ieee802154_ble.zig").release_pair(&controller, &host);
            current = .none;
        } else {
            if (current == .active) try host.stop_advertising();
            current = .none;
            try controller.stop_for_coex();
        }
    }

    // The controller archive supplies the query declared in the ESP-IDF
    // NimBLE controller/ble_ll_adv.h (with the vendor's r_ prefix).
    extern fn r_ble_ll_adv_enabled() u8;
};

const Wifi = struct {
    var wifi: radio.wifi.Wifi = .{};
    var current: Load = .none;
    var scanner: ?*hal.rtos.Task = null;
    var stopping: std.atomic.Value(bool) = .init(false);
    var scans: std.atomic.Value(u32) = .init(0);
    var failed: std.atomic.Value(u32) = .init(0);
    var scans_before: u32 = 0;

    pub fn enter(load: Load) !void {
        switch (load) {
            .none => {},
            .idle => {
                try wifi.init(timed.heap.allocator(), .{ .power_save_mode = .none });
                current = .idle;
                // Never joined.
                try wifi.apply(.{ .sta = .{ .ssid = "MZ-TIMED" } });
                try wifi.start();
            },
            .active => scanner = try hal.rtos.spawn(shared_heap.heap.allocator(), scan, .{}, .{ .name = "scan", .priority = @fromBackingInt(2), .stack_size = 8192 }),
        }
        current = load;
        scans_before = scans.load(.monotonic);
    }

    fn scan() void {
        while (!stopping.load(.acquire)) {
            if (scan_once()) {
                _ = scans.fetchAdd(1, .monotonic);
            } else |_| _ = failed.fetchAdd(1, .monotonic);
            hal.rtos.sleep(.from_ms(20));
        }
    }

    fn scan_once() !void {
        const found = try wifi.scan(.{ .type = .{ .active = .{ .min = .from_ms(20), .max = .from_ms(40) } } });
        try found.deinit();
    }

    pub fn report() !void {
        if (current == .none) return;
        const made = scans.load(.monotonic) - scans_before;
        timed.print("RESULT {s} partner=wifi scans={d} failed_scans={d}", .{ timed.label(), made, failed.load(.monotonic) });
        if ((made != 0) != (current == .active)) return error.WrongLoad;
    }

    pub fn leave() !void {
        if (current == .none) return;
        if (scanner) |task| {
            stopping.store(true, .release);
            hal.rtos.join(task);
            timed.session.judge_stack("stack_scan", .{ .size = task.stack.len, .free = stack_usage.task_untouched(task) });
            hal.rtos.free_exited_task(shared_heap.heap.allocator(), task);
            scanner = null;
        }
        current = .none;
        if (connected) try WifiLink.deinit_pair(&wifi) else try wifi.deinit();
    }
};
