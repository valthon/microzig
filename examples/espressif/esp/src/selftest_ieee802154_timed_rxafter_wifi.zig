//! Energy scans of the portable IEEE 802.15.4 driver beside a connected Wi-Fi
//! station with traffic (docs/design/esp-openthread.md, GAP-rxafter, and
//! docs/design/esp-ieee802154-coex.md, "Refused scan pieces"), at 160 MHz. The
//! peer is an nRF52840 with `selftest_ieee802154_timed_peer`; the access point's
//! network has a UDP echo server at `-Dcoex_wifi_peer`.
//!
//! Scans shorter and longer than Wi-Fi's slot run again and again, each with one
//! frame of the peer at another place in it. A SCAN line gives one scan, with
//! times in microseconds: its length and terminal, its end after its end time,
//! the pieces that started and those that the arbiter refused, how long the
//! others measured, the last abort's reason and its time after the piece's start,
//! the longest such time of a refusal, and the frame's place in the scan. The
//! lines are short because the report repeats them all.
//!
//! A scan fails its case if it ends before the bound for a scan with a refusal,
//! unless ED_ABORT ended it. One without a completed piece, or one that misses the
//! frame, is a finding and no failure. `scan_wifi_cost` compares the traffic with
//! the scans to the same traffic without.
const std = @import("std");
const bench = @import("ieee802154_bench.zig");
const image = @import("selftest_ieee802154_timed_rxafter.zig");
const timed = @import("selftest_ieee802154_timed.zig");
const energy_scan = @import("energy_scan_verdict.zig");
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
    const sender = try hal.rtos.spawn(shared_heap.heap.allocator(), Traffic.run, .{}, .{ .name = "traffic", .priority = @fromBackingInt(2), .stack_size = 8192 });
    defer {
        Traffic.stopping.store(true, .release);
        hal.rtos.join(sender);
        s.judge_stack("stack_traffic", .{ .size = sender.stack.len, .free = stack_usage.task_untouched(sender) });
        hal.rtos.free_exited_task(shared_heap.heap.allocator(), sender);
    }
    for (scans) |scan| try scan_case(s, scan, reference);
    try cost_case(s);
}

/// Echo requests while the scans run.
const Traffic = struct {
    var stopping: std.atomic.Value(bool) = .init(false);
    var sent: std.atomic.Value(u32) = .init(0);
    var answered: std.atomic.Value(u32) = .init(0);
    /// The round trips of the answered ones, summed up.
    var trips_us: std.atomic.Value(u32) = .init(0);

    fn run() void {
        const tag = @import("pair_options").run;
        var sequence: u8 = 0;
        while (!stopping.load(.acquire)) : (sequence +%= 1) {
            const offered_us = hal.time.get_time_since_boot().to_us();
            const offered = Wifi.send_probe(tag, sequence, offered_us);
            hal.rtos.sleep(.from_ms(Wifi.offer_period_us / std.time.us_per_ms));
            if (!offered) continue;
            _ = sent.fetchAdd(1, .monotonic);
            const receipt = Wifi.probe_completion(tag, sequence) orelse continue;
            const at = receipt.at orelse continue;
            _ = trips_us.fetchAdd(@intCast(at -| offered_us), .monotonic);
            _ = answered.fetchAdd(1, .monotonic);
        }
    }

    /// What went on since `begin`.
    const Count = struct {
        sent: u32 = 0,
        answered: u32 = 0,
        trips_us: u32 = 0,

        fn begin() Count {
            return .{ .sent = sent.load(.monotonic), .answered = answered.load(.monotonic), .trips_us = trips_us.load(.monotonic) };
        }

        fn add_since(self: *Count, before: Count) void {
            const now: Count = .begin();
            self.sent += now.sent - before.sent;
            self.answered += now.answered - before.answered;
            self.trips_us += now.trips_us -% before.trips_us;
        }

        fn mean_trip_us(self: Count) u32 {
            return self.trips_us / @max(self.answered, 1);
        }
    };
};

/// Wi-Fi's slot takes 51.2 ms of the coexistence period of 102.4 ms.
const Scans = struct { duration_us: u32, count: u32 };
const scans = [_]Scans{
    .{ .duration_us = 7_000, .count = 40 },
    .{ .duration_us = 20_000, .count = 40 },
    .{ .duration_us = 65_000, .count = 40 },
    .{ .duration_us = 300_000, .count = 40 },
    .{ .duration_us = 2_000_000, .count = 20 },
};

/// What the driver's records say of a case's scans.
const Pieces = struct {
    started: u32 = 0,
    refused: u32 = 0,
    measured_us: u64 = 0,
    /// Scans without a completed piece.
    none: u32 = 0,
    /// Scans that ED_ABORT ended.
    ed_aborts: u32 = 0,
    /// The longest time from a piece's start to its refusal. More than a piece's
    /// first microseconds means that the arbiter ends running ones too.
    refusal_max_us: u32 = 0,
    latest_end_us: i64 = std.math.minInt(i64),
    service_cycles: u64 = 0,
    service_max_cycles: u32 = 0,

    fn add(self: *Pieces, record: Record) void {
        self.started += record.pieces;
        self.refused += record.refused;
        self.measured_us += record.measured_us;
        self.none += @intFromBool(record.measured_us == 0);
        self.refusal_max_us = @max(self.refusal_max_us, record.refusal_max_us);
        self.service_cycles += record.service_cycles;
        self.service_max_cycles = @max(self.service_max_cycles, record.service_max_cycles);
    }
};
const Record = radio.ieee802154_portable.LaunchBench.Scan;
/// RX_ABORT_STATUS of ED_ABORT, which ends a scan at any time.
const ed_abort = 24;

noinline fn scan_case(s: *timed.Session, case: Scans, reference_dbm: i8) !void {
    var traffic: Traffic.Count = .{};
    const before: Traffic.Count = .begin();
    var pieces: Pieces = .{};
    var made: u32 = 0;
    var done: u32 = 0;
    var failed: u32 = 0;
    var early: u32 = 0;
    var unshown: u32 = 0;
    var unshown_unrefused: u32 = 0;
    var unusable: u32 = 0;
    // Clear of both ends by the frame and the plan's own error.
    const first_us = 1_500;
    const last_us = case.duration_us - 5_500;
    for (0..case.count) |i| {
        const burst_us: u32 = @intCast(first_us + i * (last_us - first_us) / case.count);
        const taken = try image.scan_frames(s, case.duration_us, &.{.{ .at_us = burst_us }}) orelse break;
        const scan = taken.scan;
        const record: Record = taken.record orelse .{ .end_us = 0, .started_us = 0, .last_started_us = 0 };
        made += 1;
        pieces.add(record);
        const shown = verdict.shows_burst(scan, reference_dbm);
        switch (scan.terminal) {
            .none => {},
            .failed => failed += 1,
            .done => {
                done += 1;
                if (taken.sent and shown != null) {
                    unshown += @intFromBool(!shown.?);
                    unshown_unrefused += @intFromBool(!shown.? and record.refused == 0);
                } else unusable += 1;
            },
        }
        const aborted = scan.terminal == .failed and record.abort != null and record.abort.?.reason == ed_abort;
        pieces.ed_aborts += @intFromBool(aborted);
        const is_early = !aborted and scan.ended_early(case.duration_us, record.refused != 0);
        early += @intFromBool(is_early);
        if (scan.after_end_us) |after| pieces.latest_end_us = @max(pieces.latest_end_us, after);
        timed.print("SCAN {d} {s} early={} end={?d} pieces={d}/{d} measured={d} abort={?d}@{?d} max={d} burst={d} sent={} shown={?} peak={d}", .{
            case.duration_us,   @tagName(scan.terminal),                          is_early,                                           scan.after_end_us,     record.pieces, record.refused,
            record.measured_us, if (record.abort) |abort| abort.reason else null, if (record.abort) |abort| abort.after_us else null, record.refusal_max_us, burst_us,      taken.sent,
            shown,              scan.peak_dbm,
        });
    }
    traffic.add_since(before);
    // Without answers there was no traffic, and the scans say nothing of it.
    const judged: launch.Verdict = .of(early != 0 or done + failed != made, made == case.count and traffic.answered != 0);
    s.judge(image.case_name("scan_wifi_{d}", .{case.duration_us}), judged, "scans={d}/{d} done={d} failed={d} early={d} record_allowed_us=-{d} latest_end_us={d} none_measured={d} ed_aborts={d} pieces={d} refused={d} measured_permille={d} refusal_max_us={d}", .{
        made,                  case.count,  done,             failed,         early,          energy_scan.refused_record_early_us,
        pieces.latest_end_us,  pieces.none, pieces.ed_aborts, pieces.started, pieces.refused, pieces.measured_us * 1000 / (@as(u64, @max(made, 1)) * case.duration_us),
        pieces.refusal_max_us,
    });
    timed.print("RESULT {s} scan_wifi_{d} done_without_burst={d} unrefused_without_burst={d} burst_unusable={d} service_mean_us={d} service_max_us={d} echo_sent={d} echo_answered={d} echo_trip_us={d}", .{
        suite,                                                                 case.duration_us,                                unshown,      unshown_unrefused, unusable,
        pieces.service_cycles / @max(pieces.started, 1) / timed.cycles_per_us, pieces.service_max_cycles / timed.cycles_per_us, traffic.sent, traffic.answered,  traffic.mean_trip_us(),
    });
    try s.tally.end_case();
}

/// The same traffic with the 802.15.4 radio asleep and with it scanning, in turn.
noinline fn cost_case(s: *timed.Session) !void {
    const scan_us = 2_000_000;
    const rounds = 5;
    var quiet: Traffic.Count = .{};
    var scanning: Traffic.Count = .{};
    var failed: u32 = 0;
    try bench.silence(s.radio);
    for (0..rounds) |_| {
        var before: Traffic.Count = .begin();
        bench.pause_ms(2 * scan_us / std.time.us_per_ms);
        quiet.add_since(before);
        before = .begin();
        for (0..2) |_| {
            const called = try image.begin_scan(s, scan_us);
            var ended = false;
            while (!ended and s.now() < called + 2 * scan_us) {
                while (bench.poll_with_fault_log(s.radio)) |event| switch (event) {
                    .energy_scan_done => ended = true,
                    .energy_scan_failed => {
                        ended = true;
                        failed += 1;
                    },
                    .fault => return error.HardwareFault,
                    else => {},
                };
            }
            if (!ended) return error.NoScanTerminal;
        }
        scanning.add_since(before);
    }
    s.judge("scan_wifi_cost", .of(false, quiet.answered != 0 and scanning.answered != 0), "quiet: sent={d} answered={d} trip_us={d} scanning: sent={d} answered={d} trip_us={d} scans_failed={d}", .{
        quiet.sent,    quiet.answered,    quiet.mean_trip_us(),
        scanning.sent, scanning.answered, scanning.mean_trip_us(),
        failed,
    });
    try s.tally.end_case();
}
