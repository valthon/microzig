//! Energy scans of the portable IEEE 802.15.4 driver on air: a strong frame after
//! a faint one (docs/design/esp-ieee802154.md, GAP-scan), and the longest scan
//! (docs/design/esp-openthread.md, GAP-rxafter). Setup and peer are those of
//! `selftest_ieee802154_timed`: an nRF52840 with
//! `selftest_ieee802154_timed_peer`.
//!
//! The driver measures a scan in short detections, the pieces. In one long
//! detection a faint first frame makes the MAC read a strong later one far too
//! low. Every run of an arm therefore scans twice with the same frames: as the
//! driver does (`pieces`), and as one detection of the whole time (`whole`), the
//! control. `pieces` has to show the strong frame every time. In `faint` the
//! control has to read it low: otherwise the run did not meet the problem and
//! decides nothing. The other arms:
//! - `close`: short frames, close together.
//! - `long`: two strong frames late in a long scan.
//!
//! `scan_load` gives what a scan costs: the time between the pieces, the service
//! of a piece's end, and the CPU time that a loop beside the scan loses.
//!
//! Each of the longest scans takes over a minute. The peer sends one frame near
//! the start of the first and one near the end of the second. Their lines are
//! those of `selftest_ieee802154_timed_rxafter`. So long a scan nearly always
//! hears another sender, and `judge_busy_scan` says why it still decides, and
//! why it needs no control.
const std = @import("std");
const bench = @import("ieee802154_bench.zig");
const cycle_counter = @import("cycle_counter.zig");
const energy_scan = @import("energy_scan_verdict.zig");
const protocol = @import("ieee802154_timed_peer");
const image = @import("selftest_ieee802154_timed_rxafter.zig");
const timed = @import("selftest_ieee802154_timed.zig");
const launch = @import("timed_launch_verdict.zig");
const verdict = @import("timed_rxafter_verdict.zig");
const Session = timed.Session;
const Reading = energy_scan.Reading;

pub const panic = image.panic;
pub const std_options = image.std_options;
pub const microzig_options = image.microzig_options;
pub const esp_ieee802154_portable = image.esp_ieee802154_portable;
pub const ieee802154_enhanced = image.ieee802154_enhanced;
pub const esp_ieee802154_launch_bench = image.esp_ieee802154_launch_bench;
pub const main = image.main;
comptime {
    bench.export_startup();
}

pub const suite = "ieee802154_timed_scan";
pub const report_len = 32 * 1024;
pub const receive_frame = image.receive_frame;

/// The longest scan that the driver accepts.
const longest_us = std.math.maxInt(u16) * std.time.us_per_ms;

const Case = struct { arm: energy_scan.Arm, duration_us: u32, frames: []const image.Frame };
const cases = [_]Case{
    .{ .arm = .faint, .duration_us = 100_000, .frames = &.{
        .{ .at_us = 30_000, .faint = true },
        .{ .at_us = 70_000 },
    } },
    .{ .arm = .close, .duration_us = 50_000, .frames = &.{
        .{ .at_us = 32_000, .faint = true, .len = protocol.reference_len },
        .{ .at_us = 37_500, .len = protocol.reference_len },
    } },
    .{ .arm = .long, .duration_us = 2_000_000, .frames = &.{
        .{ .at_us = 1_500_000 },
        .{ .at_us = 1_800_000 },
    } },
};

pub fn run_cases(s: *Session, _: launch.Limits) !void {
    try load_case(s);
    const reference = try image.burst_reference(s) orelse return;
    if (try faint_usable(s, reference)) for (cases) |case| try arm_case(s, case, reference);
    // Its middle tells nothing that its end does not.
    for ([_]verdict.Burst{ .early, .late }) |burst|
        try image.scan_case(s, verdict.judge_busy_scan, burst, longest_us, reference, .{ .wanted = 1, .limit = 4 });
}

/// The peer's faint frames have to be far enough below its strong ones. A peer
/// image that cannot send faint frames sends strong ones.
noinline fn faint_usable(s: *Session, reference_dbm: i8) !bool {
    var levels = try image.frame_levels(s, true);
    const faint = levels.median();
    const usable = faint != null and verdict.reference_usable(reference_dbm, faint.?);
    s.judge("scan_reference_faint", .of(false, usable), "peak_dbm={?d} strong_dbm={d} idle_dbm={d} scans={d}/{d}", .{
        faint, reference_dbm, s.idle.?.median, levels.taken, levels.peaks.len,
    });
    try s.tally.end_case();
    return usable;
}

noinline fn arm_case(s: *Session, case: Case, reference_dbm: i8) !void {
    var runs: energy_scan.Runs = .{ .arm = case.arm, .wanted = timed.repeats, .limit = 2 * timed.repeats };
    var restart_max_us: u32 = 0;
    while (runs.more()) {
        // Each kind of scan comes first in every other run.
        const whole_first = runs.made % 2 == 1;
        var readings: [2]Reading = undefined;
        for ([_]bool{ whole_first, !whole_first }) |whole| {
            const taken = try scan_once(s, case, whole) orelse break;
            const reading: Reading = .of(.{
                .done = taken.scan.terminal == .done,
                .peak_dbm = taken.scan.peak_dbm,
                .after_end_us = taken.scan.after_end_us,
                .before_dbm = taken.scan.before.highest,
                .sent = taken.sent,
            }, reference_dbm);
            readings[@intFromBool(whole)] = reading;
            const record = taken.record;
            if (!whole) restart_max_us = @max(restart_max_us, if (record) |times| times.restart_max_us else 0);
            timed.print("SCAN {s}_{s} run={d} reading={s} terminal={s} peak_dbm={d} after_end_us={?d} pieces={?d} burst_us={?d} before_dbm={?d}", .{
                @tagName(case.arm),  kind(whole),             runs.made,                                  @tagName(reading),   @tagName(taken.scan.terminal),
                taken.scan.peak_dbm, taken.scan.after_end_us, if (record) |times| times.pieces else null, taken.scan.burst_us, taken.scan.before.highest,
            });
        } else {
            runs.add(readings[0], readings[1]);
            continue;
        }
        break;
    }
    const Counts = verdict.Counts(Reading);
    s.judge(image.case_name("scan_{s}", .{@tagName(case.arm)}), runs.verdict(), "decided={d}/{d} reference_dbm={d} restart_max_us={d} {s}: {f} {s}: {f}", .{
        runs.decided, runs.made, reference_dbm, restart_max_us, kind(false), Counts{ .of = &runs.driver }, kind(true), Counts{ .of = &runs.control },
    });
    try s.tally.end_case();
}

fn kind(whole: bool) []const u8 {
    return if (whole) "whole" else "pieces";
}

fn scan_once(s: *Session, case: Case, whole: bool) !?image.Taken {
    timed.device.bench_scan_whole(whole);
    defer timed.device.bench_scan_whole(false);
    return image.scan_frames(s, case.duration_us, case.frames);
}

/// A scan on a quiet radio, beside a loop that needs the whole CPU.
noinline fn load_case(s: *Session) !void {
    const duration_us = 1_000_000;
    const window_us = 900_000;
    try bench.silence(s.radio);
    // Let the console finish its lines first.
    bench.pause_ms(200);
    const idle = turns_in(window_us);
    _ = timed.device.bench_take_scan();
    const called = try image.begin_scan(s, duration_us);
    const loaded = turns_in(window_us);
    var done = false;
    while (!done and s.now() < called + 2 * duration_us) {
        while (bench.poll_with_fault_log(s.radio)) |event| switch (event) {
            .energy_scan_done => done = true,
            .fault => return error.HardwareFault,
            else => {},
        };
    }
    const Record = @typeInfo(@TypeOf(timed.device.bench_take_scan())).optional.child;
    const scan: Record = timed.device.bench_take_scan() orelse .{ .end_us = 0, .started_us = 0, .last_started_us = 0 };
    const pace_us = energy_scan.mean_pace_us(scan.started_us, scan.last_started_us, scan.pieces);
    const taken = energy_scan.permille_taken(idle, loaded);
    s.judge("scan_load", if (done) energy_scan.judge_load(pace_us, taken) else .fail, "cpu_mhz={d} pieces={d} start_to_start_us={?d} restart_max_us={d} service_mean_us={d} service_max_us={d} cpu_permille={d}", .{
        timed.cycles_per_us,                                              scan.pieces,                                   pace_us, scan.restart_max_us,
        scan.service_cycles / @max(scan.pieces, 1) / timed.cycles_per_us, scan.service_max_cycles / timed.cycles_per_us, taken,
    });
    try s.tally.end_case();
}

/// How often a loop turns in `window_us`.
noinline fn turns_in(window_us: u32) u32 {
    const begin = cycle_counter.read();
    var turns: u32 = 0;
    while (cycle_counter.read() -% begin < window_us * timed.cycles_per_us) turns += 1;
    return turns;
}
