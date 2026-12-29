//! Where the time of a timed launch and of a receive window's close goes.
//! Setup and peer are those of `selftest_ieee802154_timed`, whose cases this
//! image runs again. It is a measurement, not a qualification: every line names
//! the override in force, and a check that would pass prints NO VERDICT.
//!
//! The END line comes once a second when the run is over.
//!
//! LAUNCH lines give one launch: CPU cycles per step, and times in
//! microseconds. STEPS lines give their minimum, median and maximum. CLOSE
//! lines give one window's close, in microseconds after the window's end.
//! BUDGET lines give the slowest reading of a quantity that the design has a
//! limit for, taken without an override and rounded against the driver, and what
//! the limit has to allow for it by the margin rule (esp-openthread.md table 5).
//! STAGING lines give the preparation of frames of maximum length, and
//! how many of them the CPU sent with a wrong MIC.
//!
//! The images at 160 MHz and with a coexistence partner are this one with
//! another root.
//! A register write is posted: the bus time that its own step does not wait
//! for appears in the next step that reads a register or runs a fence.
const std = @import("std");
const bench = @import("ieee802154_bench.zig");
const cycle_counter = @import("cycle_counter.zig");
const protocol = @import("ieee802154_timed_peer");
const timed = @import("selftest_ieee802154_timed.zig");
const verdict = @import("timed_launch_verdict.zig");
const longest_frame = @import("ieee802154_longest_frame.zig");
const Us = verdict.Us;
const Session = timed.Session;
const Driver = bench.hal.radio.ieee802154_portable;
const Record = Driver.LaunchBench.Record;
const Mark = Driver.LaunchMark;

pub const panic = timed.panic;
pub const std_options = timed.std_options;
pub const microzig_options = timed.microzig_options;
pub const esp_ieee802154_portable = timed.esp_ieee802154_portable;
pub const ieee802154_enhanced = timed.ieee802154_enhanced;
pub const esp_ieee802154_launch_bench = timed.esp_ieee802154_launch_bench;
pub const esp_ieee802154_launch_probe = true;
pub const main = timed.main;
/// Room for the lines that are printed again at the end.
pub const report_len = 40 * 1024;
comptime {
    bench.export_startup();
}

const root = @import("root");
const connected = @hasDecl(root, "connected_pair") and root.connected_pair;
const Connection = if (connected) @import("timed_pair.zig").Connection else void;
const cycles_per_us = timed.cycles_per_us;
const ticks_per_us = verdict.ticks_per_us;
const stage_lead_us = Driver.timed_stage_lead_us;

var override: verdict.Override = .none;

/// The suite's name in every line of this image.
pub const suite = "ieee802154_timed_measure";

pub fn label() []const u8 {
    if (connected and connected_load) return switch (override) {
        inline else => |value| comptime root.suite ++ " override=" ++ value.text() ++ " load=connected",
    };
    return switch (load) {
        inline else => |sharing| switch (override) {
            inline else => |value| comptime root.suite ++ " override=" ++ value.text() ++
                (if (@hasDecl(root, "partner")) " load=" ++ @tagName(sharing) else ""),
        },
    };
}

var load: timed.Load = .none;
var connected_load = false;

fn set_override(value: verdict.Override) void {
    override = value;
    timed.device.bench_override_launch(value.skew_limit_us(), value.extra_lead_us());
}

/// A coexistence image declares `partner`: `enter` takes the other protocol to
/// a load, one after another, and `leave` stops it.
pub fn measure(s: *Session, limits: verdict.Limits) void {
    timed.print("MEASUREMENT ONLY: no line of this image qualifies the driver. cpu_mhz={d} stage_lead_us={d}", .{ cycles_per_us, stage_lead_us });
    if (@hasDecl(root, "partner")) return measure_loads(s, limits);
    measure_driver(s, limits);
    section(s, "window_closes", window_closes(s));
    report_budgets(s);
    for ([_]verdict.Override{ .skew, .skew_lead }) |value| measure_launches(s, limits, value);
    section(s, "rampstop_frames", timed.ramp_stop_frames(s, limits));
    section(s, "rampstop_energy", timed.ramp_stop_energy(s));
    // An earlier stage would change what these two cross.
    set_override(.skew);
    section(s, "queue_receiving", timed.queue_receiving(s));
    for (std.enums.values(verdict.AckCase)) |case| section(s, @tagName(case), timed.ack_case(s, case));
    set_override(.none);
}

fn measure_loads(s: *Session, limits: verdict.Limits) void {
    var ready = true;
    for (std.enums.values(timed.Load)) |value| {
        root.partner.enter(value) catch |err| {
            s.abandoned("partner_start", err);
            ready = false;
            break;
        };
        load = value;
        measure_driver(s, limits);
        report_budgets(s);
        measure_launches(s, limits, .skew_lead);
        set_override(.none);
        section(s, "partner", root.partner.report());
    }
    root.partner.leave() catch |err| {
        s.abandoned("partner_stop", err);
        return;
    };
    if (connected and ready) {
        connected_load = true;
        const task = Connection.start(s) catch |err| {
            s.abandoned("partner_start", err);
            return;
        } orelse return;
        defer Connection.finish(s, task);
        measure_driver(s, limits);
        report_budgets(s);
        measure_launches(s, limits, .skew_lead);
        set_override(.none);
    }
}

/// The driver as it is.
noinline fn measure_driver(s: *Session, limits: verdict.Limits) void {
    budgets = no_budgets;
    report_costs(s);
    measure_launches(s, limits, .none);
    section(s, "staging", staging(s));
    section(s, "window_times", window_times(s));
    section(s, "untimed", untimed(s));
    section(s, "terminal_service", terminal_service(s));
    // Also after an error in the middle.
    s.radio.set_csl(null) catch |err| s.abandoned("csl_off", err);
}

noinline fn measure_launches(s: *Session, limits: verdict.Limits, value: verdict.Override) void {
    set_override(value);
    for (&quantities) |*samples| for (samples) |*stats| {
        stats.* = .{};
    };
    section(s, "launches", timed.launches(s, limits));
    report_steps();
}

/// What the design allows a time for (esp-openthread.md table 5).
const Item = enum {
    /// From the radio deadline to the interrupt handler's entry.
    service_latency,
    /// The steps of one launch from the deadline or the interrupt's entry,
    /// whichever is later, without the frame's preparation.
    stage_work,
    preparation,
    /// What the skew check compares.
    skew,
    /// From TIMER0's start write to the skew path's stop write, with the count
    /// that the prescaler can cut.
    margin,
    /// From the clock latch behind `now1` to TIMER0's start write, without the
    /// probe. The overflow is not before its tick if this is 1 us or more.
    start_after_now1,
    /// From the interrupt handler's entry to a window's RX_START.
    window_service,
    /// From the radio deadline to a window's RX_START.
    window_start,
    /// From the interrupt handler's entry to the sample that closes a window.
    close_service,
    /// From a window's end to that sample.
    close_latency,
    /// The clock sample that releases an untimed command, after its time.
    untimed_command,
    untimed_preparation,
    /// From the clock sample that the watchdog of an untimed CCA->TX counts from
    /// to the one that plans the first preparation pass.
    untimed_steps,
    /// What that watchdog has left after a second pass and the longest frame.
    untimed_watchdog,
};

/// Command to SFD, and the longest frame after it (table 7).
const longest_tx_us = 485 + 4_096;
/// A second preparation pass, which a command issued on the first has saved.
const second_pass_us = Driver.tx_preparation_lead_us + Driver.tx_command_late_tolerance_us;

const no_budgets: std.EnumArray(Item, verdict.Budget) = .init(.{
    .service_latency = .{ .limit = Driver.irq_entry_allowance_us * ticks_per_us },
    .stage_work = .{ .limit = Driver.timed_stage_work_us * ticks_per_us },
    .preparation = .{ .limit = Driver.tx_preparation_lead_us * ticks_per_us },
    .skew = .{ .limit = Driver.timed_launch_skew_us * ticks_per_us },
    .margin = .{ .limit = Driver.timed_launch_margin_us * ticks_per_us },
    .start_after_now1 = .{ .limit = ticks_per_us, .least = true },
    .window_service = .{ .limit = (Driver.window_service_guard_us - Driver.irq_entry_allowance_us) * ticks_per_us },
    .window_start = .{ .limit = Driver.window_service_guard_us * ticks_per_us },
    .close_service = .{ .limit = (Driver.window_close_latency_us - Driver.irq_entry_allowance_us) * ticks_per_us },
    .close_latency = .{ .limit = Driver.window_close_latency_us * ticks_per_us },
    .untimed_command = .{ .limit = Driver.tx_command_late_tolerance_us * ticks_per_us },
    .untimed_preparation = .{ .limit = Driver.tx_preparation_lead_us * ticks_per_us },
    .untimed_steps = .{ .limit = Driver.tx_launch_steps_us * ticks_per_us },
    .untimed_watchdog = .{ .limit = 0, .least = true },
});
var budgets = no_budgets;

/// From `report_costs`: the slowest probe steps between the latch behind `now1`
/// and TIMER0's start, and a register write with its fence.
var probe_cycles: u32 = 0;
var write_cycles: u32 = 0;

fn budget(item: Item, ticks: i32) void {
    if (override == .none) budgets.getPtr(item).add(ticks);
}

/// As `budget`, for a time of which only `own` is the driver's own.
fn budget_part(item: Item, ticks: i32, own: i32) void {
    if (override == .none) budgets.getPtr(item).add_reading(.{ .measured = ticks, .judged = ticks + verdict.margin_of(own) });
}

/// A duration in CPU cycles, rounded up.
fn duration(from: u32, to: u32) i32 {
    return verdict.cycles_to_ticks_up(from, to, cycles_per_us);
}

noinline fn report_budgets(s: *Session) void {
    set_override(.none);
    for (std.enums.values(Item)) |item| {
        const value = budgets.getPtr(item);
        const measured: ?i32 = if (value.worst) |worst| worst.measured else null;
        const judged: ?i32 = if (value.worst) |worst| worst.judged else null;
        timed.print("BUDGET {s} item={s} n={d} {s}_us={f} measured_us={f} with_margin_us={f} left_us={f} within={s}", .{
            label(),                    @tagName(item),
            value.count,                if (value.least) "at_least" else "at_most",
            Us{ .ticks = value.limit }, MaybeUs{ .ticks = measured },
            MaybeUs{ .ticks = judged }, MaybeUs{ .ticks = value.left() },
            value.within(),
        });
        const criterion: verdict.Verdict = if (value.left()) |left| .of(left < 0, true) else .no_verdict;
        if (@hasDecl(root, "partner")) {
            s.judge("budget", criterion, "item={t}", .{item});
        } else {
            s.note("budget", criterion, "item={t}", .{item});
        }
    }
}

const staging_repeats = 16;

fn enable_csl(s: *Session) !void {
    // Any schedule will do. The phase counts from the sample time.
    try s.radio.set_csl(.{ .period = 3_000, .peer = .{ .short = 3, .extended = .{ 3, 0, 0, 0, 0, 0, 0, 2 } } });
    try s.radio.set_csl_sample_time(s.radio.now_us() + 100_000);
}

/// The preparation of a frame of maximum length in the launch stage.
noinline fn staging(s: *Session) !void {
    try s.listen();
    // The longest frame has to go out at every level.
    var armed: verdict.Armed = .{ .strict = true, .coexistence = @hasDecl(root, "partner") and (load != .none or connected_load) };
    for ([_]bool{ false, true }) |csl| {
        if (csl) try enable_csl(s);
        for (longest_frame.levels) |level| {
            var stats: verdict.Samples(staging_repeats) = .{};
            var sent: u32 = 0;
            var wrong_mics: u32 = 0;
            var level_armed: verdict.Armed = .{ .strict = true, .coexistence = @hasDecl(root, "partner") and (load != .none or connected_load) };
            const launches = if (connected and connected_load) &level_armed else &armed;
            for (0..staging_repeats) |_| {
                s.sequence +%= 1;
                const bytes = longest_frame.build(bench.pan, level, csl, s.sequence);
                const watch: timed.Watch = .begin();
                const tx_at = s.radio.now_us() + 5_000;
                try s.submit(&.{
                    .bytes = &bytes,
                    .channel = timed.channel,
                    .csma_ca = false,
                    .max_frame_retries = 0,
                    .tx_at_us = tx_at,
                    .security = if (level == 0) .none else .assign_counter,
                });
                const launched = watch.end(try s.await_tx(tx_at + 20_000));
                launches.add(launched.is_armed(), launched.status());
                launched.report_unsent("staging");
                if (launched.tx.status == .sent) {
                    sent += 1;
                    wrong_mics += @intFromBool(sent_wrong_mic(level));
                }
                const record = launched.record orelse continue;
                if (record.outcome == null) continue;
                const cycles = record.marks.at(.prepared) -% record.marks.at(.configured);
                stats.add(@bitCast(cycles));
                budget(.preparation, duration(0, cycles));
            }
            report_staging(s, "timed", level, csl, &stats, sent, wrong_mics);
            if (connected and connected_load)
                judge_level_armed(s, "timed", level, csl, &level_armed);
        }
    }
    if (!connected or !connected_load) judge_longest(s, "staging_sent", &armed);
    try s.radio.set_csl(null);
}

fn judge_level_armed(s: *Session, command: []const u8, level: u3, csl: bool, armed: *const verdict.Armed) void {
    var buffer: [32]u8 = undefined;
    const name = std.fmt.bufPrint(&buffer, "{s}_l{d}_csl_{d}", .{ command, level, @intFromBool(csl) }) catch unreachable;
    judge_longest(s, name, armed);
}

fn judge_longest(s: *Session, name: []const u8, armed: *const verdict.Armed) void {
    s.judge(name, armed.verdict(), "submitted={d} lost={d} sent={d} busy={d} coex_break={d} wrong={d}", .{ armed.submitted, armed.lost, armed.sent, armed.busy, armed.coex_break, armed.wrong });
}

/// The MAC writes the MIC of the levels with encryption, the CPU that of the
/// levels without.
fn sent_wrong_mic(level: u3) bool {
    if (level < 1 or level > 3) return false;
    const frame = timed.device.bench_copy_tx();
    return !longest_frame.has_right_mic(bench.microzig.drivers.ieee802154.ccm, frame[1..][0..longest_frame.len], timed.current_key, timed.extended);
}

fn report_staging(s: *Session, command: []const u8, level: u3, csl: bool, stats: *verdict.Samples(staging_repeats), sent: u32, wrong_mics: u32) void {
    const n = stats.len;
    const summary = stats.summary();
    const max = if (summary) |read| duration(0, @intCast(read.max)) else null;
    const judged = verdict.staging_criterion(wrong_mics, if (max) |ticks| ticks + verdict.margin_of(ticks) else null, Driver.tx_preparation_lead_us * ticks_per_us);
    s.note("staging", judged, "command={s} level={d} csl_ie={d}", .{ command, level, @intFromBool(csl) });
    if (summary) |read| {
        timed.print("STAGING {s} command={s} level={d} csl_ie={d} bytes={d} n={d} sent={d} wrong_mics={d} cycles_min={d} cycles_median={d} cycles_max={d} us_max={f} budget_us={d} criterion={s}", .{
            label(), command, level, @intFromBool(csl), longest_frame.len, n, sent, wrong_mics, read.min, read.median, read.max, Us{ .ticks = max.? }, Driver.tx_preparation_lead_us, judged.demoted().text(),
        });
    } else {
        timed.print("STAGING {s} command={s} level={d} csl_ie={d} n=0 sent={d} wrong_mics={d} criterion={s}", .{ label(), command, level, @intFromBool(csl), sent, wrong_mics, judged.demoted().text() });
    }
}

/// Wait without a call to the radio, so that only the interrupt can serve it.
fn leave_alone(us: u64) void {
    const until = bench.hal.time.get_time_since_boot().to_us() + us;
    while (bench.hal.time.get_time_since_boot().to_us() < until) {}
}

/// Windows that open and close with nothing on air. In every other trial a
/// poll can serve the deadlines before the interrupt does.
noinline fn window_times(s: *Session) !void {
    const trials = 64;
    var windows: verdict.Windows = .{};
    try s.radio.set_rx_on_when_idle(false);
    try s.radio.sleep();
    for (0..trials) |trial| {
        const before = timed.coex_losses();
        const start = s.radio.now_us() + 3_000;
        const end = start + verdict.window_us;
        _ = timed.device.bench_take_open();
        _ = timed.device.bench_take_close();
        try s.radio.receive_at(timed.channel, start, verdict.window_us);
        if (trial % 2 == 0) leave_alone(end + 1_000 -| s.now());
        try s.wait_until(end + 1_000);
        const losses = timed.coex_losses().since(before);
        const maybe = timed.device.bench_take_open();
        if (maybe) |open| {
            const latch: verdict.Latch = .{ .cycles = open.latch, .ticks = open.ticks };
            const deadline = start - Driver.window_open_lead_us;
            const started = verdict.latest_after(open.start, latch, deadline, cycles_per_us);
            const service = duration(open.entry, open.start);
            budget_part(.window_start, started, if (open.interrupt) service else started);
            if (open.interrupt) {
                budget_part(.service_latency, verdict.latest_after(open.entry, latch, deadline, cycles_per_us), 0);
                budget(.window_service, service);
            }
        }
        const closed = if (timed.device.bench_take_close()) |close| budget_close(&close, end) else false;
        windows.add(maybe != null, closed, losses);
        // A trial that left the radio alone may not have polled at all.
        try s.poll();
        if (maybe == null or !closed) std.log.info("WINDOW {s} opened={} closed={} coex_losses={f}", .{ label(), maybe != null, closed, losses });
    }
    s.check("window_times", windows.unexplained == 0, "opened={d}/{d} closed={d}/{d} unexplained={d}", .{ windows.opened, trials, windows.closed, trials, windows.unexplained });
}

/// Whether `close` is the close of the window that ended at `end_us`.
fn budget_close(close: *const Driver.LaunchProbe.Close, end_us: u64) bool {
    if (close.deadline_us != end_us) return false;
    const guard = close.guard orelse return false;
    // The guard reads the clock after the MAC, and its tick lasts one more.
    const latency = verdict.ticks_after(guard.ticks, end_us) + 1;
    const service = duration(close.entry, guard.cycles);
    budget_part(.close_latency, latency, if (close.interrupt) service else latency);
    if (close.interrupt) budget(.close_service, service);
    return true;
}

/// An untimed CCA->TX with a CSL IE waits for the time that the IE counts from.
noinline fn untimed(s: *Session) !void {
    try s.listen();
    try enable_csl(s);
    var passes: [3]u32 = @splat(0);
    var armed: verdict.Armed = .{ .strict = true, .coexistence = @hasDecl(root, "partner") and (load != .none or connected_load) };
    for (longest_frame.levels) |level| {
        var stats: verdict.Samples(staging_repeats) = .{};
        var sent: u32 = 0;
        var wrong_mics: u32 = 0;
        var level_armed: verdict.Armed = .{ .strict = true, .coexistence = @hasDecl(root, "partner") and (load != .none or connected_load) };
        const launches = if (connected and connected_load) &level_armed else &armed;
        for (0..staging_repeats) |_| {
            s.sequence +%= 1;
            const bytes = longest_frame.build(bench.pan, level, true, s.sequence);
            _ = timed.device.bench_take_untimed();
            const watch: timed.Watch = .begin();
            try s.submit(&.{
                .bytes = &bytes,
                .channel = timed.channel,
                .csma_ca = true,
                .max_csma_backoffs = 0,
                .max_frame_retries = 0,
                .security = if (level == 0) .none else .assign_counter,
            });
            const launched = watch.end(try s.await_tx(s.radio.now_us() + 50_000));
            const maybe = timed.device.bench_take_untimed();
            launches.add(if (maybe) |record| record.result == .issued else false, launched.status());
            launched.report_unsent("untimed");
            if (launched.tx.status == .sent) {
                sent += 1;
                wrong_mics += @intFromBool(sent_wrong_mic(level));
            }
            const record = maybe orelse continue;
            const cycles = record.waiting -% record.planned;
            stats.add(@bitCast(cycles));
            budget(.untimed_preparation, duration(0, cycles));
            passes[if (record.result == .issued) @min(record.passes, 2) else 0] += 1;
            const before = verdict.ticks_after(record.first_ticks, record.terminal_from_us);
            budget(.untimed_steps, before);
            if (record.result == .fault) continue;
            budget(.untimed_command, verdict.whole_us(verdict.ticks_after(record.ticks, record.command_us)));
            if (record.result != .issued) continue;
            const latch: verdict.Latch = .{ .cycles = record.latch, .ticks = record.ticks };
            const saved_us: i32 = if (record.passes == 1) second_pass_us else 0;
            const left = -verdict.latest_after(record.issued, latch, record.terminal_us, cycles_per_us) - (longest_tx_us + saved_us) * ticks_per_us;
            if (override == .none) budgets.getPtr(.untimed_watchdog).add_reading(verdict.watchdog_left(left, before));
        }
        report_staging(s, "untimed", level, true, &stats, sent, wrong_mics);
        if (connected and connected_load)
            judge_level_armed(s, "untimed", level, true, &level_armed);
    }
    timed.print("RESULT {s} untimed issued_on_pass_1={d} issued_on_pass_2={d} not_issued={d}", .{ label(), passes[1], passes[2], passes[0] });
    if (!connected or !connected_load) judge_longest(s, "untimed_sent", &armed);
    try s.radio.set_csl(null);
}

/// From the entry of a TX terminal's interrupt to RX_START: with idle RX on
/// before the TX, and with the TX's own `receive_after`.
noinline fn terminal_service(s: *Session) !void {
    for ([_]bool{ false, true }) |wants_ack| for ([_]bool{ false, true }) |receive_after| {
        var stats: verdict.Samples(staging_repeats) = .{};
        // Why a frame gave no time.
        var unlike: u32 = 0;
        var unstarted: u32 = 0;
        var polled: u32 = 0;
        const shared_load = @hasDecl(root, "partner") and (load != .none or connected_load);
        var samples: verdict.Replacement = .{ .wanted = staging_repeats };
        for (0..staging_repeats * verdict.Replacement.attempt_factor) |attempt| {
            if (shared_load) {
                if (!samples.more()) break;
            } else if (attempt == staging_repeats) break;
            const watch = if (@hasDecl(root, "partner")) timed.Watch.begin() else {};
            var contradiction = false;
            try s.radio.set_rx_on_when_idle(!receive_after);
            if (receive_after) try s.radio.sleep() else try s.listen();
            var bytes: [protocol.max_frame_len]u8 = undefined;
            s.sequence +%= 1;
            _ = timed.device.bench_take_receive();
            try s.submit(&.{
                // Nobody has this address.
                .bytes = protocol.encode_probe(&bytes, s.sequence, 9, protocol.header_len, wants_ack),
                .channel = timed.channel,
                .csma_ca = false,
                .max_frame_retries = 0,
                .receive_after = receive_after,
            });
            // The frame is still on air: what comes next is its terminal.
            // Unless the partner's tasks held this one past it: then the record
            // that goes here can be the terminal's.
            const discarded = timed.device.bench_take_receive() != null;
            // A poll serves a terminal too, if it finds it before the interrupt
            // does. Without a call only the interrupt can.
            leave_alone(3_000);
            const tx = try s.await_tx(s.radio.now_us() + 10_000);
            var evidence: verdict.FrameEvidence = .{ .state = .missing };
            if (tx.status != @as(@TypeOf(tx.status), if (wants_ack) .no_ack else .sent)) {
                unlike += 1;
                if (shared_load) evidence.arbiter_loss = watch.end(tx).status() == .coex_break;
                contradiction = !evidence.arbiter_loss;
            } else if (timed.device.bench_take_receive()) |record| {
                if (record.interrupt) {
                    stats.add(duration(record.entry, record.start));
                    evidence.state = .present;
                } else {
                    polled += 1;
                    evidence.state = .unmeasured;
                }
            } else {
                unstarted += 1;
                if (discarded) evidence.state = .unmeasured else contradiction = true;
            }
            if (shared_load) samples.record(verdict.sample_verdict(contradiction, true, &.{evidence}));
        }
        const times = stats.summary() orelse verdict.Samples(staging_repeats).Summary{ .min = 0, .median = 0, .max = 0 };
        timed.print("RESULT {s} terminal_service status={s} by={s} n={d} min_us={f} median_us={f} max_us={f} max_with_margin_us={f}", .{
            label(),                                           if (wants_ack) "no_ack" else "sent",
            if (receive_after) "receive_after" else "idle_rx", stats.len,
            Us{ .ticks = times.min },                          Us{ .ticks = times.median },
            Us{ .ticks = times.max },                          Us{ .ticks = times.max + verdict.margin_of(times.max) },
        });
        const limit_us: i32 = if (wants_ack) 159 else 93; // esp-openthread.md table 5
        if (shared_load) {
            const with_margin = times.max + verdict.margin_of(times.max);
            const late = receive_after and with_margin > limit_us * ticks_per_us;
            s.judge("terminal_service", samples.result(.of(late, true)), "case={s}_{s} limit_us={?d} with_margin_us={f} measured={d}/{d} attempts={d} taken={d} contradictions={d} other_status={d} no_rx_start={d} served_by_call={d}", .{
                if (receive_after) "receive_after" else "idle_rx", if (wants_ack) "no_ack" else "sent",
                if (receive_after) limit_us else null,             Us{ .ticks = with_margin },
                stats.len,                                         staging_repeats,
                samples.attempts,                                  samples.taken,
                samples.contradictions,                            unlike,
                unstarted,                                         polled,
            });
        } else {
            const complete = stats.len == staging_repeats;
            s.check("terminal_service", complete, "case={s}_{s} measured={d}/{d} other_status={d} no_rx_start={d} served_by_call={d}", .{ if (receive_after) "receive_after" else "idle_rx", if (wants_ack) "no_ack" else "sent", stats.len, staging_repeats, unlike, unstarted, polled });
            if (complete and receive_after and times.max + verdict.margin_of(times.max) > limit_us * ticks_per_us)
                s.note("terminal_service", .fail, "case=receive_after_{s} limit_us={d}", .{ if (wants_ack) "no_ack" else "sent", limit_us });
        }
    };
    try s.radio.set_rx_on_when_idle(true);
    try s.listen();
}

/// One lost peer costs its own section only.
fn section(s: *Session, name: []const u8, result: anyerror!void) void {
    result catch |err| s.abandoned(name, err);
}

/// A step of the launch, from the mark before it.
const Step = struct {
    name: []const u8,
    from: Mark,
    to: Mark,
    /// The step is part of the stage work.
    stage: bool = false,
};
const steps = [_]Step{
    .{ .name = "service", .from = .entry, .to = .service, .stage = true },
    .{ .name = "retire", .from = .service, .to = .retired, .stage = true },
    .{ .name = "configure", .from = .retired, .to = .configured, .stage = true },
    .{ .name = "prepare", .from = .configured, .to = .prepared },
    .{ .name = "route", .from = .prepared, .to = .routed, .stage = true },
    .{ .name = "clock1", .from = .routed, .to = .now1, .stage = true },
    .{ .name = "timer1", .from = .now1, .to = .timer1 },
    .{ .name = "timer0", .from = .timer1, .to = .timer0 },
    .{ .name = "clock2", .from = .timer0, .to = .now2 },
    // Sums that the driver's limits apply to.
    .{ .name = "now1_to_start", .from = .now1, .to = .timer0 },
    .{ .name = "now1_to_now2", .from = .now1, .to = .now2 },
    .{ .name = "entry_to_now1", .from = .entry, .to = .now1 },
};

/// Quantities in ticks, after the steps in cycles.
const Time = enum {
    /// From the radio deadline to the interrupt handler's entry.
    latency,
    /// From `now1` to the launch tick. Under the launch margin, it is refused.
    ahead,
    /// Between the samples behind `now1` and `now2`.
    span,
};

const Samples = verdict.StepSamples(verdict.step_median_capacity(timed.repeats * 8, @hasDecl(root, "partner")));
var quantities: [2][steps.len + std.enums.values(Time).len]Samples = undefined;

pub const Launch = struct {
    batch: usize,
    slot: usize,
    launched: *const timed.Launched,
    record: *const Record,
    overflow: ?verdict.Span,
    heard: bool,
};

pub noinline fn report_launch(launch: Launch) void {
    const record = launch.record;
    const mode = launch.slot % 2;
    const outcome = record.outcome orelse {
        std.log.info("LAUNCH {s} mode={s} batch={d} slot={d} status={s} outcome=not_prepared", .{ label(), timed.mode_names[mode], launch.batch, launch.slot, @tagName(launch.launched.tx.status) });
        return;
    };
    const marks = &record.marks;
    const started = outcome != .refused and outcome != .refused_fault;
    const samples = &quantities[mode];
    var cycles: [steps.len]?i32 = @splat(null);
    for (steps, &cycles, samples[0..steps.len]) |step, *value, *stats| {
        if (step.from == .entry and !marks.interrupt) continue;
        if (@backingInt(step.to) > @backingInt(Mark.now1) and !started) continue;
        value.* = @bitCast(marks.at(step.to) -% marks.at(step.from));
        stats.add(value.*.?);
    }
    const ahead = -verdict.ticks_after(marks.now1_ticks, record.tick);
    const deadline = record.tick -% stage_lead_us -% override.extra_lead_us();
    // The entry's tick comes from the latch behind `now1` and the cycles
    // between them.
    const latch: verdict.Latch = .{ .cycles = marks.now1_latch, .ticks = marks.now1_ticks };
    const latency: ?i32 = if (marks.interrupt) verdict.latest_after(marks.at(.entry), latch, deadline, cycles_per_us) else null;
    const span: ?i32 = if (started) @bitCast(marks.now2_ticks -% marks.now1_ticks) else null;
    const start: ?i32 = if (started) verdict.shortest_since(marks.starting, latch, probe_cycles, cycles_per_us) else null;
    budget_launch(marks, &cycles, latency, span, start);
    for ([_]?i32{ latency, ahead, span }, samples[steps.len..]) |value, *stats| if (value) |ticks| stats.add(ticks);

    std.log.info("LAUNCH {s} mode={s} batch={d} slot={d} status={s} outcome={s} abort={?d} coex_losses={f} heard={d} served_by={s} phase_us={d} latency={f} ahead={f} span={f} start_after_now1={f} overflow={f}..{f} cycles service={?d} retire={?d} configure={?d} prepare={?d} route={?d} clock1={?d} timer1={?d} timer0={?d} clock2={?d}", .{
        label(),                                                            timed.mode_names[mode],
        launch.batch,                                                       launch.slot,
        @tagName(launch.launched.tx.status),                                @tagName(outcome),
        launch.launched.abort,                                              launch.launched.losses,
        @intFromBool(launch.heard),                                         if (marks.interrupt) "interrupt" else "call",
        record.tick % 1_000,                                                MaybeUs{ .ticks = latency },
        MaybeUs{ .ticks = ahead },                                          MaybeUs{ .ticks = span },
        MaybeUs{ .ticks = start },                                          MaybeUs{ .ticks = overflow_after(record, launch.overflow, true) },
        MaybeUs{ .ticks = overflow_after(record, launch.overflow, false) }, cycles[0],
        cycles[1],                                                          cycles[2],
        cycles[3],                                                          cycles[4],
        cycles[5],                                                          cycles[6],
        cycles[7],                                                          cycles[8],
    });
}

fn budget_launch(marks: *const Driver.LaunchProbe.Marks, cycles: *const [steps.len]?i32, latency: ?i32, span: ?i32, start: ?i32) void {
    if (override != .none) return;
    if (latency) |ticks| {
        budget_part(.service_latency, ticks, 0);
        var stage: [steps.len]u32 = @splat(0);
        for (steps, cycles, &stage) |step, value, *own| if (step.stage) {
            own.* = @bitCast(value.?);
        };
        budget(.stage_work, verdict.stage_work(&stage, ticks, cycles_per_us));
    }
    budget(.preparation, duration(0, @bitCast(cycles[3].?)));
    // `now1` is a whole microsecond in the skew check.
    if (span) |ticks| budget(.skew, @as(i32, @intCast(marks.now1_ticks % ticks_per_us)) + ticks);
    if (start) |ticks| {
        budget(.start_after_now1, ticks);
        budget(.margin, duration(marks.starting, marks.at(.now2) +% write_cycles) + ticks_per_us);
    }
}

/// TIMER0's overflow after the launch tick, from its counts.
fn overflow_after(record: *const Record, overflow: ?verdict.Span, lower: bool) ?i32 {
    const span = overflow orelse return null;
    const tick = @as(i64, @intCast(record.tick)) * verdict.ticks_per_us;
    return std.math.lossyCast(i32, (if (lower) span.lower else span.upper) - tick);
}

const MaybeUs = struct {
    ticks: ?i32,

    pub fn format(self: MaybeUs, writer: *std.Io.Writer) std.Io.Writer.Error!void {
        const ticks = self.ticks orelse return writer.writeAll("none");
        return (Us{ .ticks = ticks }).format(writer);
    }
};

noinline fn report_steps() void {
    for (&quantities, timed.mode_names) |*samples, mode| {
        for (steps, samples[0..steps.len]) |step, *stats| {
            const median_n = stats.median_sample.len;
            const n = median_n + stats.median_sample.dropped;
            const summary = stats.summary() orelse continue;
            timed.print("STEPS {s} mode={s} item={s} n={d} median_n={d} cycles_min={d} cycles_median={d} cycles_max={d} us_median={f}", .{
                label(), mode, step.name, n, median_n, summary.min, summary.median, summary.max, Us{ .ticks = verdict.cycles_to_ticks(0, @intCast(summary.median), cycles_per_us) },
            });
        }
        for (std.enums.values(Time), samples[steps.len..]) |time, *stats| {
            const median_n = stats.median_sample.len;
            const n = median_n + stats.median_sample.dropped;
            const summary = stats.summary() orelse continue;
            timed.print("STEPS {s} mode={s} item={s} n={d} median_n={d} us_min={f} us_median={f} us_max={f}", .{
                label(), mode, @tagName(time), n, median_n, Us{ .ticks = summary.min }, Us{ .ticks = summary.median }, Us{ .ticks = summary.max },
            });
        }
    }
}

/// What the measurement itself costs, and the cost of the accesses and calls
/// that a launch is made of. The first of each kind can include a cache miss.
noinline fn report_costs(s: *Session) void {
    const costs = timed.device.bench_launch_costs();
    for (std.enums.values(Driver.LaunchProbe.Costs.Item), costs.cycles) |item, cycles| {
        report_cost(@tagName(item), &cycles);
        const slowest = std.mem.max(u32, &cycles);
        switch (item) {
            // Between the latch behind `now1` and TIMER0's start, the probe
            // marks `now1` and `timer1`, and stores the latch's count and the
            // bench's delay, which take no longer than a mark each.
            .mark => probe_cycles = 3 * slowest,
            .mark_now1 => probe_cycles += slowest,
            .mac_write_fence => write_cycles = slowest,
            else => {},
        }
    }
    timed.print("COST {s} item=probe_after_now1 cycles={d}", .{ label(), probe_cycles });

    var cycles: [16]u32 = undefined;
    for (&cycles) |*cost| {
        const before = cycle_counter.read();
        _ = s.radio.now_us();
        cost.* = cycle_counter.read() -% before;
    }
    report_cost("call_now_us", &cycles);
    for (&cycles) |*cost| {
        const before = cycle_counter.read();
        // Nothing sends before the next plan.
        _ = bench.poll_with_fault_log(s.radio);
        cost.* = cycle_counter.read() -% before;
    }
    report_cost("call_poll", &cycles);

    // What interrupts this task: gaps in a loop that only reads the counter.
    const quiet_cycles = 2 * cycles_per_us;
    var gaps: verdict.Samples(64) = .{};
    const start = cycle_counter.read();
    var last = start;
    while (last -% start < 40_000 * cycles_per_us) {
        const now = cycle_counter.read();
        if (now -% last > quiet_cycles) gaps.add(@intCast(now -% last));
        last = now;
    }
    const n = gaps.len;
    if (gaps.summary()) |summary| {
        timed.print("COST {s} item=interrupted_40ms n={d} dropped={d} cycles_min={d} cycles_median={d} cycles_max={d}", .{ label(), n, gaps.dropped, summary.min, summary.median, summary.max });
    } else timed.print("COST {s} item=interrupted_40ms n=0", .{label()});
}

fn report_cost(name: []const u8, cycles: *const [16]u32) void {
    var stats: verdict.Samples(16) = .{};
    for (cycles) |value| stats.add(@intCast(value));
    const summary = stats.summary().?;
    timed.print("COST {s} item={s} n=16 first={d} cycles_min={d} cycles_median={d} cycles_max={d}", .{ label(), name, cycles[0], summary.min, summary.median, summary.max });
}

/// SFD places after the window's end, in microseconds.
const close_points = [17]i32{ 0, 10, 20, 25, 30, 35, 40, 45, 50, 55, 60, 65, 70, 80, 90, 100, 120 };

const ClosePoint = struct {
    trials: u32 = 0,
    heard: u32 = 0,
    /// The guard found a reception and let it finish.
    kept: u32 = 0,
    /// The frame arrived although the close issued STOP.
    heard_after_stop: u32 = 0,
    /// Longest masked wait for the MAC to stop.
    wait_max: i32 = 0,
};

const WindowClose = struct { end_us: u64, close: ?Driver.LaunchProbe.Close };
/// The records of `window_closes`, which are too large for the main stack.
var close_records: struct { results: [close_points.len]ClosePoint, trials: [close_points.len]?WindowClose } = undefined;

/// The end of a receive window against a frame's SFD. The points move through
/// the places of the plan, so that a place's own timing does not follow a point.
noinline fn window_closes(s: *Session) !void {
    const rounds = 2 * timed.repeats;
    const results = &close_records.results;
    const trials = &close_records.trials;
    for (results) |*result| result.* = .{};
    for (0..rounds) |round| {
        _ = try s.start(&.{.{ .sequence = 0, .count = 2 * close_points.len, .delay_us = timed.first_us, .spacing_us = timed.step_us }}, 5_000_000);
        try s.radio.set_rx_on_when_idle(false);
        for (trials) |*trial| trial.* = null;
        var expected = s.epoch + timed.first_us;
        for (trials, 0..) |*trial, i| {
            const after_end_us = close_points[point_of(round, i)];
            try s.listen();
            const anchor = try s.anchor(@intCast(2 * i), expected);
            try s.radio.sleep();
            const sfd = timed.middle_us(anchor orelse {
                expected += 2 * timed.step_us;
                continue;
            });
            expected = sfd + 2 * timed.step_us;
            const end_us = sfd + timed.step_us - @as(u64, @intCast(after_end_us));
            try s.radio.receive_at(timed.channel, end_us - verdict.window_us, verdict.window_us);
            _ = timed.device.bench_take_close();
            try s.wait_until(sfd + timed.step_us + 4_000);
            trial.* = .{ .end_us = end_us, .close = timed.device.bench_take_close() };
        }
        try s.fetch_log();
        for (trials, 0..) |*maybe, i| {
            const trial = &(maybe.* orelse continue);
            const first = s.find(.sent, @intCast(2 * i)) orelse continue;
            const second = s.find(.sent, @intCast(2 * i + 1)) orelse continue;
            if (@abs(@as(i64, second.at_us) - first.at_us - timed.step_us) > 2) continue;
            const point = point_of(round, i);
            report_close(&results[point], .{
                .round = round,
                .place = i,
                .after_end_us = close_points[point],
                .end_us = trial.end_us,
                .heard = s.reference(@intCast(2 * i + 1)) != null,
            }, trial.close);
        }
    }
    for (results, close_points) |result, after_end_us| {
        timed.print("RESULT {s} close sfd_after_end_us={d} heard={d}/{d} kept_by_guard={d} heard_after_stop={d} stop_wait_max={f}", .{
            label(), after_end_us, result.heard, result.trials, result.kept, result.heard_after_stop, Us{ .ticks = result.wait_max },
        });
    }
}

fn point_of(round: usize, place: usize) usize {
    return (place + 5 * round) % close_points.len;
}

const CloseTrial = struct { round: usize, place: usize, after_end_us: i32, end_us: u64, heard: bool };

fn report_close(result: *ClosePoint, trial: CloseTrial, maybe: ?Driver.LaunchProbe.Close) void {
    result.trials += 1;
    result.heard += @intFromBool(trial.heard);
    const close = maybe orelse return report_no_close(trial, "no_close");
    _ = budget_close(&close, trial.end_us);
    if (close.deadline_us != trial.end_us) return report_no_close(trial, "other_deadline");
    const guard = close.guard orelse return report_no_close(trial, "no_guard");
    const Clock = struct {
        guard: Driver.LaunchProbe.Close.Sample,
        end_us: u64,

        /// A cycle count's time after the window's end.
        fn after_end(self: @This(), cycles: u32) i32 {
            return verdict.ticks_after(self.guard.ticks, self.end_us) + verdict.cycles_to_ticks(self.guard.cycles, cycles, cycles_per_us);
        }
    };
    const clock: Clock = .{ .guard = guard, .end_us = trial.end_us };
    const stop: ?i32 = if (close.stop) |cycles| clock.after_end(cycles) else null;
    const final: ?i32 = if (close.final) |sample| clock.after_end(sample.cycles) else null;
    result.kept += @intFromBool(stop == null);
    result.heard_after_stop += @intFromBool(stop != null and trial.heard);
    const wait: ?i32 = if (stop != null and final != null) final.? - stop.? else null;
    if (wait) |ticks| result.wait_max = @max(result.wait_max, ticks);
    std.log.info("CLOSE {s} round={d} place={d} sfd_after_end_us={d} heard={d} served_by={s} phase_us={d} entry={f} begun={f} guard={f} guard_rx_state={d} guard_txrx=0x{x} guard_events=0x{x} stop={f} stopped={f} stop_wait={f} final_txrx=0x{x} final_events=0x{x}", .{
        label(),                                          trial.round,
        trial.place,                                      trial.after_end_us,
        @intFromBool(trial.heard),                        if (close.interrupt) "interrupt" else "call",
        trial.end_us % 1_000,                             MaybeUs{ .ticks = if (close.interrupt) clock.after_end(close.entry) else null },
        MaybeUs{ .ticks = clock.after_end(close.begun) }, MaybeUs{ .ticks = verdict.ticks_after(guard.ticks, trial.end_us) },
        guard.rx_state,                                   guard.process,
        guard.events,                                     MaybeUs{ .ticks = stop },
        MaybeUs{ .ticks = final },                        MaybeUs{ .ticks = wait },
        if (close.final) |sample| sample.process else 0,  if (close.final) |sample| sample.events else 0,
    });
}

fn report_no_close(trial: CloseTrial, reason: []const u8) void {
    std.log.info("CLOSE {s} round={d} place={d} sfd_after_end_us={d} heard={d} record={s}", .{
        label(), trial.round, trial.place, trial.after_end_us, @intFromBool(trial.heard), reason,
    });
}
