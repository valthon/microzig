//! RX after a transmission (`TxRequest.receive_after`) and long energy scans of
//! the portable IEEE 802.15.4 driver on air (docs/design/esp-openthread.md,
//! GAP-rxafter). Setup and peer are those of `selftest_ieee802154_timed`: an
//! nRF52840 with `selftest_ieee802154_timed_peer`.
//!
//! In each exchange the DUT sends from Sleep with the idle policy off and
//! another persistent channel, and then only polls. The peer answers as soon as
//! the standard and its own driver let it. After an unanswered frame or a
//! refused launch the standard sets no time, and it answers when the DUT's
//! driver has to be listening. The answer asks for an ACK. A case's name ends
//! with what the DUT's request had:
//! - `on`: `receive_after`. The DUT has to receive the answer and stay in RX.
//! - `off`: no `receive_after`. The DUT has to hear nothing and stay in Sleep.
//! `withdrawn` has the flag, and turns the idle policy off during the frame.
//!
//! In each scan the peer sends one frame, near the scan's start, past its middle
//! or near its end, and the peak has to show it. In a control the frame comes
//! after the scan. A SCAN line gives one scan. Its `before_dbm` is the highest
//! level that the MAC's register showed before the frame, `during_dbm` around it,
//! `quiet_dbm` just before that, and `after_dbm` from there to the scan's end.
//! `after_end_us` is the scan's end after its end time. The longest scan that the
//! driver accepts, and a strong frame after a faint one, are in
//! `selftest_ieee802154_timed_scan`.
const std = @import("std");
const bench = @import("ieee802154_bench.zig");
const protocol = @import("ieee802154_timed_peer");
const timed = @import("selftest_ieee802154_timed.zig");
const launch = @import("timed_launch_verdict.zig");
const verdict = @import("timed_rxafter_verdict.zig");
const exchanges = @import("timed_rxafter_exchange.zig");
const energy_scan = @import("energy_scan_verdict.zig");
const Radio = bench.Interface;
const Session = timed.Session;
const Driver = bench.hal.radio.ieee802154_portable;
const Exchange = verdict.Exchange;

pub const panic = timed.panic;
pub const std_options = timed.std_options;
pub const microzig_options = timed.microzig_options;
pub const esp_ieee802154_portable = timed.esp_ieee802154_portable;
pub const ieee802154_enhanced = timed.ieee802154_enhanced;
pub const esp_ieee802154_launch_bench = timed.esp_ieee802154_launch_bench;
pub const main = timed.main;
comptime {
    bench.export_startup();
}

/// The suite's name in every line of this image.
pub const suite = "ieee802154_timed_rxafter";
/// Room for the lines that are printed again at the end.
pub const report_len = 32 * 1024;

/// Frames of other senders on the channel, which can break an exchange.
var foreign: u32 = 0;

pub fn receive_frame(_: Radio.RxFrame) void {
    foreign +%= 1;
}

pub fn run_cases(s: *Session, _: launch.Limits) !void {
    for (std.enums.values(Exchange)) |exchange| for ([_]bool{ true, false }) |at_time| {
        if (!at_time and exchange.timed_only()) continue;
        try exchange_case(s, .{ .exchange = exchange, .timed = at_time, .receive_after = true });
        if (exchange != .withdrawn)
            try exchange_case(s, .{ .exchange = exchange, .timed = at_time, .receive_after = false });
    };
    timed.print("RESULT {s} untimed_lead_us={d} foreign_frames={d}", .{ suite, exchanges.untimed_lead_us, foreign });
    const reference = try burst_reference(s) orelse return;
    for (scan_lengths) |duration_us| for (std.enums.values(verdict.Burst)) |burst|
        try scan_case(s, verdict.judge_scan, burst, duration_us, reference, .{ .wanted = 4, .limit = 6 });
}

const Bench = struct {
    pub const Session = timed.Session;
    pub const Radio = bench.Interface;

    pub fn now_us() u64 {
        return bench.hal.time.get_time_since_boot().to_us();
    }

    pub fn hold_next_launch(hold_us: ?u32) void {
        timed.device.bench_hold_next_launch(hold_us);
    }

    pub fn anchor_us(s: *timed.Session, sequence: u8, expected_us: u64) !?u64 {
        return timed.middle_us(try s.anchor(sequence, expected_us) orelse return null);
    }
};

noinline fn exchange_case(s: *Session, case: exchanges.Case) !void {
    var tries: verdict.Tries = .{ .wanted = timed.repeats, .limit = 2 * timed.repeats };
    var last: verdict.Seen = .unanchored;
    var outcome: ?verdict.Outcome = null;
    var nearest_us: ?i64 = null;
    while (s.tally.lost == null and tries.more()) {
        last = try exchanges.attempt(Bench, s, case) orelse break;
        outcome = verdict.judge(case.exchange, case.listening(), last);
        tries.add(outcome.?);
        if (outcome.? == .right) nearest_us = @min(nearest_us orelse std.math.maxInt(i64), last.response_after_us.?);
    }
    const name = case_name("{s}_{s}_{s}", .{
        @tagName(case.exchange), if (case.timed) "timed" else "untimed", if (case.receive_after) "on" else "off",
    });
    s.judge(name, tries.verdict(), "right={d}/{d} attempts={d} unusable: {f} nearest_response_after_sfd_us={?d} last={s} last_status={s} last_response_after_sfd_us={?d} last_deliveries={d} last_ack_sent={} last_peer_acked={} last_receiving={} last_proofs={}", .{
        tries.right,     tries.usable,                                  tries.made,            verdict.Counts(verdict.Unusable){ .of = &tries.unusable },
        nearest_us,      if (outcome) |value| value.text() else "none", @tagName(last.status), last.response_after_us,
        last.deliveries, last.ack_sent,                                 last.peer_acked,       last.receiving,
        last.proofs,
    });
    try s.tally.end_case();
}

var name_buffer: [48]u8 = undefined;

pub fn case_name(comptime fmt: []const u8, args: anytype) []const u8 {
    return std.fmt.bufPrint(&name_buffer, fmt, args) catch unreachable;
}

/// The largest duration of ESP-IDF's 16-bit field, and one well above it.
const scan_lengths = [_]u32{ 65_535 * 16, 2_000_000 };

/// The nRF52840's lowest TX power.
const faint_dbm = -40;

/// A frame of the peer in a scan.
pub const Frame = struct {
    /// Its SFD after the call.
    at_us: u32,
    faint: bool = false,
    /// Without its FCS.
    len: u8 = verdict.longest_len,
};

pub const Taken = struct {
    scan: verdict.Scan,
    record: ?Driver.LaunchBench.Scan,
    /// The peer sent every frame during the scan.
    sent: bool,
};

/// Scan for `duration_us` while the peer sends `frames`. The scan's burst is the
/// first strong one, or the first if none is. Null if the peer is lost.
pub fn scan_frames(s: *Session, duration_us: u32, frames: []const Frame) !?Taken {
    var steps: [protocol.max_steps]protocol.Step = undefined;
    var burst: usize = 0;
    for (frames, steps[0..frames.len], 0..) |frame, *step, i| {
        step.* = .{
            .sequence = @intCast(i + 1),
            .delay_us = timed.first_us + frame.at_us,
            .len = frame.len,
            .power_dbm = if (frame.faint) faint_dbm else null,
        };
        if (frames[burst].faint and !frame.faint) burst = i;
    }
    if (!try s.start_attempt(steps[0..frames.len])) return null;
    try s.wait_until(s.epoch + timed.first_us);
    _ = timed.device.bench_take_scan();
    const called = try begin_scan(s, duration_us);
    var scan: verdict.Scan = .{ .terminal = .none };
    const give_up = called + duration_us + 1_000_000;
    const burst_due = called + frames[burst].at_us;
    while (scan.terminal == .none) {
        const now = Bench.now_us();
        if (now >= give_up) break;
        if (timed.device.bench_energy_level()) |level| {
            if (now + verdict.guard_us < burst_due) scan.before.add(level);
            scan.around.add(@as(i64, @intCast(now)) - @as(i64, @intCast(burst_due)), level);
        }
        while (bench.poll_with_fault_log(s.radio)) |event| {
            switch (event) {
                .energy_scan_done => |peak| {
                    scan.terminal = .done;
                    scan.peak_dbm = peak;
                },
                .energy_scan_failed => scan.terminal = .failed,
                .fault => return error.HardwareFault,
                else => continue,
            }
            scan.since_call_us = Bench.now_us() - called;
        }
    }
    const record = timed.device.bench_take_scan();
    if (record) |times| if (times.ended_us) |ended| {
        scan.after_end_us = @as(i64, @intCast(ended)) - @as(i64, @intCast(times.end_us));
    };
    try s.fetch_attempt();
    if (s.tally.lost != null) return null;
    var sent = true;
    for (frames, 1..) |frame, sequence| {
        const entry = s.find(.sent, @intCast(sequence)) orelse {
            sent = false;
            continue;
        };
        const at_us = @as(i64, @intCast(s.epoch + entry.at_us)) - @as(i64, @intCast(called));
        if (sequence == burst + 1) scan.burst_us = at_us;
        sent = sent and verdict.lies_within(at_us, frame.len, duration_us);
    }
    return .{ .scan = scan, .record = record, .sent = sent };
}

/// Returns the time just before the call that the driver took.
pub fn begin_scan(s: *Session, duration_us: u32) !u64 {
    const begin = Bench.now_us();
    while (true) {
        const called = Bench.now_us();
        s.radio.energy_scan(protocol.channel, duration_us) catch |err| {
            if (err != error.Busy or called - begin >= 25_000) return err;
            try s.poll();
            continue;
        };
        return called;
    }
}

/// The levels, in ascending order, that short scans give one frame of the peer.
pub const Levels = struct {
    peaks: [5]i8 = undefined,
    taken: usize = 0,

    /// Null: too few scans had the frame.
    pub fn median(self: *Levels) ?i8 {
        return if (self.taken == self.peaks.len) launch.median(&self.peaks) else null;
    }
};

pub fn frame_levels(s: *Session, faint: bool) !Levels {
    var levels: Levels = .{};
    for (0..2 * levels.peaks.len) |_| {
        const taken = try scan_frames(s, 10_000, &.{.{ .at_us = 3_000, .faint = faint }}) orelse break;
        if (taken.scan.terminal != .done or !taken.sent) continue;
        levels.peaks[levels.taken] = taken.scan.peak_dbm;
        levels.taken += 1;
        if (levels.taken == levels.peaks.len) break;
    }
    return levels;
}

/// The level of the peer's frames, if it stands clear of the idle channel.
pub noinline fn burst_reference(s: *Session) !?i8 {
    var levels = try frame_levels(s, false);
    const idle = s.idle.?.median;
    const reference = levels.median();
    const usable = reference != null and verdict.reference_usable(reference.?, idle);
    s.judge("scan_reference", .of(false, usable), "peak_dbm={?d} min_dbm={?d} max_dbm={?d} idle_dbm={d} scans={d}/{d}", .{
        reference,    if (reference != null) levels.peaks[0] else null, if (reference != null) levels.peaks[levels.peaks.len - 1] else null, idle,
        levels.taken, levels.peaks.len,
    });
    try s.tally.end_case();
    return if (usable) reference else null;
}

pub noinline fn scan_case(
    s: *Session,
    judge_scan: *const @TypeOf(verdict.judge_scan),
    burst: verdict.Burst,
    duration_us: u32,
    reference_dbm: i8,
    wanted: verdict.Scans,
) !void {
    var scans = wanted;
    while (scans.more()) {
        const taken = try scan_frames(s, duration_us, &.{.{ .at_us = burst.at_us(duration_us) }}) orelse break;
        const scan = taken.scan;
        const outcome = judge_scan(burst, scan, duration_us, reference_dbm);
        scans.add(outcome);
        const record: Driver.LaunchBench.Scan = taken.record orelse .{ .end_us = 0, .started_us = 0, .last_started_us = 0 };
        timed.print("SCAN duration_us={d} burst={s} outcome={s} terminal={s} peak_dbm={d} since_call_us={d} after_end_us={?d} at_least_us=-{d} at_most_us={d} pieces={d} burst_us={?d} before_dbm={?d} quiet_dbm={?d} during_dbm={?d} after_dbm={?d} abort_reason={?d}", .{
            duration_us,         @tagName(burst),    @tagName(outcome), @tagName(scan.terminal),
            scan.peak_dbm,       scan.since_call_us, scan.after_end_us, energy_scan.early_us,
            energy_scan.late_us, record.pieces,      scan.burst_us,     scan.before.highest,
            scan.around.quiet,   scan.around.during, scan.around.after, if (record.abort) |abort| abort.reason else null,
        });
    }
    s.judge(case_name("scan_{d}_{s}", .{ duration_us, @tagName(burst) }), scans.verdict(), "scans={d} reference_dbm={d} outcomes: {f}", .{
        scans.made(), reference_dbm, verdict.Counts(verdict.ScanOutcome){ .of = &scans.outcomes },
    });
    try s.tally.end_case();
}
