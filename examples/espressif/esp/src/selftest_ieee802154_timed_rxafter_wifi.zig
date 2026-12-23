//! Energy scans of the portable IEEE 802.15.4 driver beside a connected Wi-Fi
//! station with traffic (docs/design/esp-openthread.md, GAP-rxafter), at
//! 160 MHz. The peer is an nRF52840 with `selftest_ieee802154_timed_peer`; the
//! access point's network has a UDP echo server at `-Dcoex_wifi_peer`.
//!
//! Scans shorter and longer than Wi-Fi's slot run again and again, each with one
//! frame of the peer at another place in it. A SCAN line gives one scan: its
//! terminal and the MAC's abort reason, both with their times from the call, how
//! long the driver's record says it ran, and whether the peak shows the frame. A
//! scan that ends early or misses the frame is a finding and no failure.
const std = @import("std");
const bench = @import("ieee802154_bench.zig");
const image = @import("selftest_ieee802154_timed_rxafter.zig");
const timed = @import("selftest_ieee802154_timed.zig");
const launch = @import("timed_launch_verdict.zig");
const verdict = @import("timed_rxafter_verdict.zig");
const stack_usage = @import("stack_usage.zig");
const Wifi = @import("coex_ieee802154_wifi.zig");
const microzig = bench.microzig;
const hal = bench.hal;
const radio = hal.radio;

pub const suite = "ieee802154_timed_rxafter_wifi";
pub const report_len = 32 * 1024;
pub const receive_frame = image.receive_frame;

// No panic path may run from flash while the cache is off.
pub const panic = std.debug.no_panic;
pub const std_options = image.std_options;
pub const esp_ieee802154_portable = image.esp_ieee802154_portable;
pub const ieee802154_enhanced = image.ieee802154_enhanced;
pub const esp_ieee802154_launch_bench = image.esp_ieee802154_launch_bench;
/// The Wi-Fi link of the coexistence self-tests needs their diagnostics.
pub const esp_ieee802154_coex_bench = {};
pub const main = image.main;
pub const microzig_options: microzig.Options = .{
    .cpu = .{ .interrupt_stack = .{ .enable = true, .size = 8192 } },
    .interrupts = .{
        .interrupt26 = radio.wifi_connect_154_interrupt_handler,
        .interrupt29 = radio.ieee802154_portable.interrupt_handler,
        .interrupt30 = radio.interrupt_handler,
        .interrupt31 = hal.rtos.interrupt_handler,
    },
    .hal = .{
        .usb_serial_jtag_log_hold_size = 0,
        .rtos = .{ .enable = true, .priority_bits = 5, .preempt_same_priority_tasks_on_tick = true, .paint_stack_byte = 0xa5 },
        .radio = .{
            .radios = .{ .wifi = true, .ieee802154 = true },
            .wifi = .{ .on_packet_received = Wifi.receive, .on_event = Wifi.on_event },
        },
    },
};
comptime {
    bench.export_startup();
    _ = Wifi.exports;
}

const clock_config: hal.clocks.Config = .init_comptime(cpu_clk_hz);
pub const cpu_clk_hz = 160_000_000;

pub fn init() void {
    hal.init_sequence(clock_config);
}

var shared_storage: [112 * 1024]u8 align(16) = undefined;
var shared_heap: radio.SharedHeap = undefined;

pub fn prepare_radio() !void {
    shared_heap = try .init(&shared_storage);
    try radio.attach_shared_heap(&shared_heap);
}

pub fn run_cases(s: *timed.Session, _: launch.Limits) !void {
    const reference = try image.burst_reference(s) orelse return;
    try Wifi.start(timed.heap.allocator());
    defer Wifi.stop() catch |err| s.abandoned("wifi_stop", err);
    const sender = try hal.rtos.spawn(timed.heap.allocator(), Traffic.run, .{}, .{ .name = "traffic", .priority = @fromBackingInt(2), .stack_size = 8192 });
    defer {
        Traffic.stopping.store(true, .release);
        hal.rtos.join(sender);
        s.judge_stack("stack_traffic", .{ .size = sender.stack.len, .free = stack_usage.task_untouched(sender) });
        hal.rtos.free_exited_task(timed.heap.allocator(), sender);
    }
    for (scans) |scan| try scan_case(s, scan, reference);
}

/// Echo requests while the scans run.
const Traffic = struct {
    var stopping: std.atomic.Value(bool) = .init(false);
    var sent: std.atomic.Value(u32) = .init(0);
    var answered: std.atomic.Value(u32) = .init(0);

    fn run() void {
        const tag = @import("pair_options").run;
        var sequence: u8 = 0;
        while (!stopping.load(.acquire)) : (sequence +%= 1) {
            const offered = Wifi.send_probe(tag, sequence, hal.time.get_time_since_boot().to_us());
            hal.rtos.sleep(.from_ms(Wifi.offer_period_us / std.time.us_per_ms));
            if (!offered) continue;
            _ = sent.fetchAdd(1, .monotonic);
            const receipt = Wifi.probe_completion(tag, sequence) orelse continue;
            if (receipt.at != null) _ = answered.fetchAdd(1, .monotonic);
        }
    }
};

/// Wi-Fi's slot recurs in the coexistence period of 102.4 ms.
const Scans = struct { duration_us: u32, count: u32 };
const scans = [_]Scans{
    .{ .duration_us = 20_000, .count = 40 },
    .{ .duration_us = 200_000, .count = 40 },
    .{ .duration_us = 2_000_000, .count = 20 },
};

noinline fn scan_case(s: *timed.Session, case: Scans, reference_dbm: i8) !void {
    const sent_before = Traffic.sent.load(.monotonic);
    const answered_before = Traffic.answered.load(.monotonic);
    var made: u32 = 0;
    var done: u32 = 0;
    var failed: u32 = 0;
    var early: u32 = 0;
    var unshown: u32 = 0;
    var unusable: u32 = 0;
    // Clear of both ends by more than the frame and the plan's own error.
    const margin_us = 5_000;
    for (0..case.count) |i| {
        const burst_us: u32 = @intCast(margin_us + i * (case.duration_us - 2 * margin_us) / case.count);
        const scan = try image.scan_burst(s, case.duration_us, burst_us) orelse break;
        const abort = timed.device.bench_take_scan_abort();
        made += 1;
        const shown = verdict.shows_burst(scan, reference_dbm);
        const sent = scan.has_burst(case.duration_us);
        switch (scan.terminal) {
            .none => {},
            .failed => failed += 1,
            .done => {
                done += 1;
                early += @intFromBool(scan.ended_early(case.duration_us));
                if (sent and shown != null) {
                    unshown += @intFromBool(!shown.?);
                } else unusable += 1;
            },
        }
        timed.print("SCAN duration_us={d} terminal={s} since_call_us={d} served_us={?d} abort_reason={?d} abort_after_us={?d} burst_us={d} burst_sent={} burst_shown={?} peak_dbm={d}", .{
            case.duration_us,                            @tagName(scan.terminal),                                      scan.since_call_us, scan.served_us,
            if (abort) |record| record.reason else null, if (abort) |record| record.at_us -| scan.called_us else null, burst_us,           sent,
            shown,                                       scan.peak_dbm,
        });
    }
    const sent = Traffic.sent.load(.monotonic) - sent_before;
    const answered = Traffic.answered.load(.monotonic) - answered_before;
    var name: [24]u8 = undefined;
    // Without answers there was no traffic, and the scans say nothing of it.
    const judged: launch.Verdict = .of(done + failed != made, made == case.count and answered != 0);
    s.judge(std.fmt.bufPrint(&name, "scan_wifi_{d}", .{case.duration_us}) catch unreachable, judged, "scans={d}/{d} done={d} failed={d} done_early={d} done_without_burst={d} burst_unusable={d} echo_sent={d} echo_answered={d}", .{
        made, case.count, done, failed, early, unshown, unusable, sent, answered,
    });
    try s.tally.end_case();
}
