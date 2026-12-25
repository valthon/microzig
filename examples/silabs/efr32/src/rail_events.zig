//! Records which RAIL events a frame causes, when they come, and what a RAIL
//! call in between does. The nRF52840 peer (`ieee802154_events_peer.zig`) sends
//! the probes and reports what it heard. `rail_events_plan.zig` has the trials,
//! and `docs/design/efr32-radio.md` describes them and the output.
const std = @import("std");
const mz = @import("microzig");
const rail = @import("rail");
const trial = @import("rail_trial.zig");
const plan = @import("rail_events_plan.zig");
const codec = mz.drivers.ieee802154;
const hal = mz.hal;
const p = mz.chip.peripherals;
const serial = mz.board.usb_serial;
const Event = plan.Event;
const Watchdog = trial.Watchdog;
const delta = plan.delta;
const print = trial.print;

pub const microzig_options: mz.Options = .{ .hal = .{ .radio = .{} } };
comptime {
    mz.export_startup();
    for (.{
        .{ Event.ack_timeout, rail.SL_RAIL_EVENT_RX_ACK_TIMEOUT },
        .{ Event.rx, rail.SL_RAIL_EVENT_RX_PACKET_RECEIVED },
        .{ Event.sync, rail.SL_RAIL_EVENT_RX_SYNC_0_DETECT },
        .{ Event.sync1, rail.SL_RAIL_EVENT_RX_SYNC_1_DETECT },
        .{ Event.rx_error, rail.SL_RAIL_EVENT_RX_FRAME_ERROR },
        .{ Event.rx_overflow, rail.SL_RAIL_EVENT_RX_FIFO_OVERFLOW },
        .{ Event.rx_filtered, rail.SL_RAIL_EVENT_RX_ADDRESS_FILTERED },
        .{ Event.scheduled, rail.SL_RAIL_EVENT_TX_SCHEDULED_TX_STARTED },
        .{ Event.rx_aborted, rail.SL_RAIL_EVENT_RX_PACKET_ABORTED },
        .{ Event.filter, rail.SL_RAIL_EVENT_RX_FILTER_PASSED },
        .{ Event.request, rail.SL_RAIL_EVENT_IEEE802154_DATA_REQUEST_COMMAND },
        .{ Event.tx, rail.SL_RAIL_EVENT_TX_PACKET_SENT },
        .{ Event.ack, rail.SL_RAIL_EVENT_TXACK_PACKET_SENT },
        .{ Event.tx_aborted, rail.SL_RAIL_EVENT_TX_ABORTED },
        .{ Event.ack_aborted, rail.SL_RAIL_EVENT_TXACK_ABORTED },
        .{ Event.tx_blocked, rail.SL_RAIL_EVENT_TX_BLOCKED },
        .{ Event.ack_blocked, rail.SL_RAIL_EVENT_TXACK_BLOCKED },
        .{ Event.tx_underflow, rail.SL_RAIL_EVENT_TX_UNDERFLOW },
        .{ Event.ack_underflow, rail.SL_RAIL_EVENT_TXACK_UNDERFLOW },
        .{ Event.clear, rail.SL_RAIL_EVENT_TX_CHANNEL_CLEAR },
        .{ Event.busy, rail.SL_RAIL_EVENT_TX_CHANNEL_BUSY },
        .{ Event.cca_retry, rail.SL_RAIL_EVENT_TX_CCA_RETRY },
        .{ Event.cca, rail.SL_RAIL_EVENT_TX_START_CCA },
        .{ Event.tx_started, rail.SL_RAIL_EVENT_TX_STARTED },
        .{ Event.tx_missed, rail.SL_RAIL_EVENT_TX_SCHEDULED_TX_MISSED },
        .{ Event.cal_needed, rail.SL_RAIL_EVENT_CAL_NEEDED },
    }) |pair| std.debug.assert(pair[0].mask() == pair[1]);
    std.debug.assert(plan.Activity.receiving == rail.SL_RAIL_RF_STATE_DETAIL_RX_STATE | rail.SL_RAIL_RF_STATE_DETAIL_ACTIVE);
    std.debug.assert(plan.Activity.sending == rail.SL_RAIL_RF_STATE_DETAIL_TX_STATE | rail.SL_RAIL_RF_STATE_DETAIL_ACTIVE);
    std.debug.assert(plan.Activity.state_mask == rail.SL_RAIL_RF_STATE_DETAIL_CORE_STATE_MASK |
        rail.SL_RAIL_RF_STATE_DETAIL_TRANSITION | rail.SL_RAIL_RF_STATE_DETAIL_ACTIVE);
}

/// A task goes out within this time: the longest CSMA backoff and the frame.
const task_limit_us = 45_000;
/// RAIL's interrupts are held back this long before a call, so that none of
/// them makes it late.
const hold_us = 60;
/// Octets come every 32 us. RAIL can deliver several at once.
const lag_wait_us = 100;
/// From the clear event of a CCA alone to the preamble that follows it.
const launch_lead_us = 400;
const launch_wait_us = 5_000;
const underflow_read_us = 4_000;
/// The turnaround and an ACK, and as much again.
const report_ack_us = 1_000;
const low_power_ddbm = -150;
/// The ACK power trials say something only if a lower power shows at the peer.
const power_step_db = 6;
const accept_frames = rail.SL_RAIL_IEEE802154_ACCEPT_STANDARD_FRAMES | rail.SL_RAIL_IEEE802154_ACCEPT_MULTIPURPOSE_FRAMES;

/// One trial, shared with the callback while `live`.
const Capture = struct {
    live: bool = false,
    task: plan.Task = .{ .id = 0 },
    op: plan.Op = .none,
    /// RAIL's time for the end of the probe's SFD, by the schedule.
    expected: u32 = 0,
    /// The same as RAIL measured it.
    sfd: ?u32 = null,
    /// PHR and MAC octets of the probe. The FCS follows.
    probe: plan.Frame = .{},
    /// PHR and frame. Empty if the class needs no enhanced ACK.
    reply: [1 + codec.frame.max_ack_frame_len]u8 = undefined,
    reply_len: u16 = 0,
    ring: plan.Ring = .{},
    /// The preamble of the MG24's own first frame, from its TX_STARTED event.
    air: ?u32 = null,
    cca_done: bool = false,
};

// The callback owns these. Foreground code uses them with the radio lines masked.
var capture: Capture = .{};
var task_started: ?u32 = null;
var task_done: rail.sl_rail_events_t = 0;
var received_report: ?plan.Message = null;
var calibration_pending = false;

const Call = struct {
    const Name = enum { hold, pause, power, start_rx, csma, start_tx, cca, launch, stop, idle, address, rx_options, accept, calibrate };

    name: Name,
    status: rail.sl_rail_status_t,
    begin: u32,
    us: u32,
    /// `sl_rail_radio_state_detail_t` right after the call.
    state: u8,
};

pub fn main() void {
    trial.init_console();
    if (!Watchdog.start(.SEL14)) halt("watchdog configuration");
    const interrupted = Record.take();
    if (interrupted) |before| {
        const case = (plan.Task{ .id = before.id }).case();
        switch (before.state) {
            .running => print("rail_events: FAIL (trial hung: id={d} phase={t} op={t} class={t} at={d})", .{ before.id, case.phase, case.op, case.class, case.at }),
            .finished => print("rail_events: FAIL (watchdog reset after trial id={d})", .{before.id}),
            // The assertion was printed before the reset.
            else => {},
        }
    }
    for (plan.classes) |class| if (class.enhanced()) {
        _ = write_reply(&capture.reply, .{ .phase = .classes, .class = class }, 0) catch halt("enhanced ACK");
    };
    if (!configure()) halt("configuration");
    if (!Watchdog.start(.SEL12)) halt("watchdog configuration");
    run_forever(interrupted);
}

fn halt(reason: []const u8) noreturn {
    while (true) {
        Watchdog.feed();
        while (trial.take_assertion()) |entry| print("RAIL assert {d}, line {d}", .{ entry.code, entry.line });
        print("rail_events: FAIL ({s})", .{reason});
        hal.time.sleep_ms(1000);
    }
}

fn configure() bool {
    if (!trial.configure(on_events, plan.all_events, .acknowledge)) return false;
    const handle = trial.handle;
    const call = trial.call;
    const options = rail.SL_RAIL_IEEE802154_E_OPTION_GB868 | rail.SL_RAIL_IEEE802154_E_OPTION_ENH_ACK |
        rail.SL_RAIL_IEEE802154_E_OPTION_IMPLICIT_BROADCAST;
    return trial.status("sl_rail_ieee802154_set_pan_id", call(rail.sl_rail_ieee802154_set_pan_id, .{ handle, plan.pan, 0 })) and
        trial.status("sl_rail_ieee802154_set_short_address", call(rail.sl_rail_ieee802154_set_short_address, .{ handle, plan.dut, 0 })) and
        trial.status("sl_rail_ieee802154_set_pan_coordinator", call(rail.sl_rail_ieee802154_set_pan_coordinator, .{ handle, true })) and
        trial.status("sl_rail_ieee802154_config_e_options", call(rail.sl_rail_ieee802154_config_e_options, .{ handle, options, options })) and
        trial.status("sl_rail_ieee802154_enable_early_frame_pending", call(rail.sl_rail_ieee802154_enable_early_frame_pending, .{ handle, false })) and
        trial.status("sl_rail_ieee802154_enable_data_frame_pending", call(rail.sl_rail_ieee802154_enable_data_frame_pending, .{ handle, true })) and
        trial.status("sl_rail_ieee802154_accept_frames", call(rail.sl_rail_ieee802154_accept_frames, .{ handle, accept_frames })) and
        trial.status("sl_rail_start_rx", call(rail.sl_rail_start_rx, .{ handle, plan.channel, null }));
}

/// Progress across a reset, in the backup RAM, which a watchdog or software reset
/// leaves alone.
const Record = struct {
    const magic = 0x7261_0000 | @as(u32, plan.fingerprint);
    const State = plan.Progress.State;
    const Slot = enum { magic, state, id, lost, first_id, broken };

    /// Where to go on, and the trials that the current phase has lost.
    var start: u32 = 0;
    var lost: u32 = 0;
    /// The loop's first trial.
    var first_id: u32 = 0;
    /// Failed phases of the loop.
    var broken: u32 = 0;

    /// What this reset interrupted, if anything.
    fn take() ?plan.Progress {
        hal.write_alias_bits(&p.CMU.CLKEN0, .set, &.{"BURAM"});
        const software = hal.power.reset_cause & hal.field_mask(&p.EMU.RSTCAUSE, &.{"SYSREQ"}) != 0;
        const before: plan.Progress = .{
            .state = @fromBackingInt(read(.state)),
            .id = read(.id),
            .lost = read(.lost),
            .first_id = read(.first_id),
            .broken = read(.broken),
        };
        const next = if (read(.magic) == magic) before.after_reset(Watchdog.caused_reset(), software) else null;
        if (next) |progress| {
            start = progress.next_id();
            lost = progress.lost;
            first_id = progress.first_id;
            broken = progress.broken;
            save(progress);
            return before;
        }
        write(.state, @backingInt(State.idle));
        write(.magic, magic);
        return null;
    }

    fn begin(id: u32) void {
        save(.{ .state = .running, .id = id, .lost = lost, .first_id = first_id, .broken = broken });
    }

    fn save(progress: plan.Progress) void {
        write(.id, progress.id);
        write(.lost, progress.lost);
        write(.first_id, progress.first_id);
        write(.broken, progress.broken);
        write(.state, @backingInt(progress.state));
    }

    /// The counts stay as the trial found them. A reset from here on adds the loss.
    fn end() void {
        write(.state, @backingInt(State.finished));
    }

    /// RAIL's state is unknown after an assertion, so start-up runs again.
    fn restart() noreturn {
        write(.state, @backingInt(State.assertion));
        hal.power.request_reset();
    }

    fn read(slot: Slot) u32 {
        return @backingInt(p.BURAM.RET[@backingInt(slot)].REG.read().RETREG);
    }

    fn write(slot: Slot, value: u32) void {
        p.BURAM.RET[@backingInt(slot)].REG.write(.{ .RETREG = @fromBackingInt(value) });
    }
};

fn run_forever(interrupted: ?plan.Progress) noreturn {
    wait_for_peer();
    var id = Record.start;
    // A loop that starts here is whole. Otherwise some of its results are gone.
    var tally: Tally = .{ .partial = id != Record.first_id };
    var summary: plan.Summary = .{};
    var loop_start = hal.time.get_time_since_boot();
    if (id == Record.first_id) begin_loop();
    if (interrupted) |before| {
        // The reset can have taken the end of a phase.
        const phase = (plan.Task{ .id = before.id }).case().phase;
        if (phase != (plan.Task{ .id = id }).case().phase) {
            tally.finish(phase);
            Record.lost = 0;
        }
    }
    while (true) : (id +%= 1) {
        const task: plan.Task = .{ .id = id };
        const case = task.case();
        if (id != Record.first_id and id % plan.Task.per_loop == 0) {
            const seconds = (hal.time.get_time_since_boot() - loop_start) / trial.second;
            if (Record.broken == 0 and !tally.partial)
                print("rail_events: PASS loop_s={d}", .{seconds})
            else
                print("rail_events: FAIL ({d} of {d} phases failed{s}) loop_s={d}", .{ Record.broken, plan.phases.len, if (tally.partial) ", after a restart" else "", seconds });
            loop_start = hal.time.get_time_since_boot();
            Record.first_id = id;
            Record.broken = 0;
            tally = .{};
            begin_loop();
        }

        Record.begin(id);
        const result = measure(task);
        if (result.ok) {
            if (result.evidence.report) |report| {
                const last = if (result.count == 0) null else result.calls[result.count - 1].us;
                summary.add(result.evidence.ring.items(), result.origin, report, last);
                tally.add(case, &result.evidence, report);
            }
        } else Record.lost +|= 1;
        Record.end();
        if (result.evidence.assertions != 0) Record.restart();
        if (!result.ok and result.evidence.report == null) wait_for_peer();

        if (id % plan.repetitions != plan.repetitions - 1) continue;
        for (summary.sequences[0..summary.count]) |*sequence| print_summary(case, sequence);
        summary = .{};
        const next = (plan.Task{ .id = id +% 1 }).case();
        if (next.phase == case.phase) continue;
        tally.finish(case.phase);
        Record.lost = 0;
    }
}

fn begin_loop() void {
    print("rail_events: loop of {d} trials, {d} of each case", .{ plan.Task.per_loop, plan.repetitions });
}

/// Repeats a control trial until the peer takes part in it.
fn wait_for_peer() void {
    var tries: u32 = 0;
    while (true) : (tries +%= 1) {
        const link: plan.Task = .{ .id = plan.link_id, .attempt = @truncate(tries) };
        const result = run(link);
        if (result.evidence.assertions != 0) halt("RAIL assertion without a trial");
        const verdict = result.evidence.judge();
        if (verdict == .ok) return;
        // About once per second.
        if (tries % 32 == 31) switch (verdict) {
            .no_report => print("rail_events: FAIL (peer not heard, retrying)", .{}),
            else => {
                print("rail_events: FAIL (link control {t}, retrying)", .{verdict});
                _ = print_trial(link, &result, verdict);
            },
        };
    }
}

const Result = struct {
    ok: bool = false,
    evidence: plan.Evidence,
    /// Time zero of the line.
    origin: u32 = 0,
    reference: enum { rail, peer, call } = .peer,
    calls: [max_calls]Call = undefined,
    count: usize = 0,
    air: ?u32 = null,
    /// Status and time of the last preamble as the foreground read it after its calls.
    read: ?trial.PreambleStart = null,
    /// Calibrations that were pending before the call.
    pending: ?rail.sl_rail_cal_mask_t = null,

    const max_calls = 4;
};

/// RAIL's fixed offset between a frame it sends and one that it receives, as the
/// peer's clock sees it. Learned from every probe that RAIL stamped.
var bias_us: i32 = 0;
/// The last trial. Its ring would be a large copy for each caller.
var ring: plan.Ring = .{};

/// Runs a trial until it measured something, and prints a line for each attempt.
fn measure(first: plan.Task) Result {
    var task = first;
    while (true) : (task.attempt += 1) {
        var result = run(task);
        const verdict = result.evidence.judge();
        result.ok = verdict == .ok;
        if (!print_trial(task, &result, verdict)) result.ok = false;
        if (!verdict.retry() or task.attempt == plan.attempts - 1) return result;
    }
}

fn run(task: plan.Task) Result {
    Watchdog.feed();
    const case = task.case();
    const assertions = trial.read_assertion_count();
    const handle = trial.handle;
    var result: Result = .{ .evidence = .{ .case = case, .report = null, .ring = &ring } };
    ring = .{};
    {
        const cs = hal.radio.mask_interrupts();
        defer cs.leave();
        if (calibration_pending and case.op != .cal_pending) {
            calibration_pending = false;
            note_failure("sl_rail_calibrate", rail.sl_rail_calibrate(handle, null, rail.SL_RAIL_CAL_ALL_PENDING));
        }
        capture = .{ .task = task, .op = case.op, .probe = plan.probe(case, task.sequence()) };
        // `main` has built one for every class.
        if (case.ack and case.class.enhanced())
            capture.reply_len = write_reply(&capture.reply, case, task.sequence()) catch unreachable;
        received_report = null;
    }
    const anchor = send_task(task) orelse {
        restore();
        result.evidence.task_sent = false;
        result.evidence.assertions = trial.read_assertion_count() - assertions;
        return result;
    };
    const expected = anchor +% plan.probe_us;
    const loaded = blk: {
        const cs = hal.radio.mask_interrupts();
        defer cs.leave();
        const complete = load(case, task);
        capture.expected = expected;
        capture.live = true;
        break :blk complete;
    };
    var runner: Runner = .{ .result = &result };
    const start = if (loaded) runner.perform(case, expected) else null;
    wait_until(anchor +% plan.close_us);
    {
        const cs = hal.radio.mask_interrupts();
        defer cs.leave();
        capture.live = false;
        ring = capture.ring;
    }
    restore();
    const message = wait_for_report(task, anchor +% plan.give_up_us);

    const evidence = &result.evidence;
    evidence.assertions = trial.read_assertion_count() - assertions;
    evidence.loaded = loaded;
    evidence.calls = result.count;
    evidence.late_us = runner.late_us;
    evidence.held = runner.held;
    evidence.bias_us = bias_us;
    if (result.count != 0) {
        evidence.called = result.calls[result.count - 1].begin;
        evidence.refused = case.starts_operation() and result.calls[0].status != rail.SL_RAIL_STATUS_NO_ERROR;
    }
    if (message) |found| evidence.report = found.report;
    result.air = capture.air;
    const offset: i32 = if (evidence.report) |report| report.probes[0].offset_us else 0;
    if (start) |time| {
        result.origin = time;
        result.reference = .call;
        evidence.began = time;
        if (result.air) |sent| evidence.own_start = delta(sent, time);
    } else if (capture.sfd) |time| {
        result.origin = time;
        result.reference = .rail;
        evidence.skew_us = delta(time, expected);
        if (evidence.judge() == .ok) bias_us = evidence.skew_us.? - offset;
    } else result.origin = expected +% @as(u32, @bitCast(offset + bias_us));
    return result;
}

/// What the callback writes as the enhanced ACK of the probe: PHR and frame.
/// Returns the number of octets.
fn write_reply(reply: *[1 + codec.frame.max_ack_frame_len]u8, case: plan.Case, sequence: u8) !u16 {
    var model = case;
    // The codec does not know multipurpose frames. The ACK of a data frame from
    // the same sender serves.
    if (case.class == .multipurpose) model.class = .data2;
    const frame = plan.probe(model, sequence);
    const header = try codec.frame.parse(frame.slice());
    // The peer does not check the MIC, which stays zero.
    const built = try codec.ack.build(reply[1..], &header, &.{ .counter = 1 });
    reply[0] = @intCast(built.len + plan.fcs_len);
    return @intCast(1 + built.len);
}

/// The end of the SFD of the task frame. Null if it did not go out.
fn send_task(task: plan.Task) ?u32 {
    const message: plan.Message = .{ .kind = .task, .task = task };
    const frame = message.encode(false);
    {
        const cs = hal.radio.mask_interrupts();
        defer cs.leave();
        task_started = null;
        task_done = 0;
        if (!write_fifo(&frame, 1 + frame.len)) return null;
        const csma: rail.sl_rail_csma_config_t = .{
            .csma_min_bo_exp = 3,
            .csma_max_bo_exp = 5,
            .csma_tries = 5,
            .cca_threshold_dbm = -75,
            .cca_backoff_us = 320,
            .cca_duration_us = 128,
            .csma_timeout_us = 0,
        };
        if (rail.sl_rail_start_cca_csma_tx(trial.handle, plan.channel, rail.SL_RAIL_TX_OPTIONS_DEFAULT, &csma, null) != rail.SL_RAIL_STATUS_NO_ERROR)
            return null;
    }
    const begin = now();
    while (delta(now(), begin) < task_limit_us) {
        const cs = hal.radio.mask_interrupts();
        defer cs.leave();
        if (task_done == 0) continue;
        if (task_done & rail.SL_RAIL_EVENT_TX_PACKET_SENT == 0) return null;
        return (task_started orelse return null) +% plan.sync_us;
    }
    return null;
}

/// Puts the PHR and the first octets of the frame into the empty FIFO.
fn write_fifo(frame: *const plan.Frame, octets: usize) bool {
    var bytes: [1 + plan.max_frame_len]u8 = undefined;
    bytes[0] = @intCast(frame.len + plan.fcs_len);
    @memcpy(bytes[1..][0..frame.len], frame.slice());
    return rail.sl_rail_write_tx_fifo(trial.handle, &bytes, @intCast(octets), true) == octets;
}

/// The MG24's own frame of this trial. Called masked. False if the FIFO did not
/// take all of it.
fn load(case: plan.Case, task: plan.Task) bool {
    const message: plan.Message = .{ .kind = .trial, .task = task };
    // The peer listens to everything and acknowledges nothing while it sends probes.
    var frame = message.encode(case.scene == .dut_sends);
    if (case.scene == .dut_sends) frame.len = plan.max_frame_len;
    const octets = if (case.op == .underflow) @as(usize, @intCast(case.at)) else 1 + frame.len;
    return write_fifo(&frame, octets);
}

/// Makes the calls of a trial, each at its time with RAIL's interrupts masked.
const Runner = struct {
    result: *Result,
    late_us: i32 = 0,
    held: plan.Activity = .{},

    /// The start of the operation that times count from, when it is not the probe.
    fn perform(self: *Runner, case: plan.Case, expected: u32) ?u32 {
        const handle = trial.handle;
        const at: u32 = @bitCast(@as(i32, case.at));
        const op = case.op;
        if (case.phase == .underflow and op == .underflow) {
            {
                const cs = enter_at(expected, hold_us);
                defer cs.leave();
                self.call(.start_tx, expected, rail.sl_rail_start_tx, .{ handle, plan.channel, rail.SL_RAIL_TX_OPTIONS_DEFAULT, null });
            }
            const start = self.result.calls[0].begin;
            // Long after the FIFO has run dry.
            wait_until(start +% underflow_read_us);
            const cs = hal.radio.mask_interrupts();
            defer cs.leave();
            self.result.read = trial.read_preamble_start();
            return start;
        }
        if (case.scene == .dut_sends or case.stops_cca()) {
            const sends = case.scene == .dut_sends;
            const begin = if (sends) expected else expected -% plan.quiet_us;
            var cs = enter_at(begin, hold_us);
            defer cs.leave();
            const options: rail.sl_rail_tx_options_t = if (sends) rail.SL_RAIL_TX_OPTION_WAIT_FOR_ACK else rail.SL_RAIL_TX_OPTION_CCA_ONLY;
            self.csma(if (sends) .csma else .cca, begin, plan.channel, options, if (sends) plan.backoff_us else 0);
            const start = self.result.calls[0].begin;
            if (op == .none) return start;
            const due = start +% at;
            const lead: i32 = if (op.is_hold()) plan.held_us else hold_us;
            if (delta(due, rail.sl_rail_get_time(handle)) > lead) {
                cs.leave();
                cs = self.enter(op, due);
            }
            spin_until(due);
            self.stop(op, due);
            if (sends) self.result.read = trial.read_preamble_start();
            return start;
        }
        if (op.in_callback()) return null;

        const due = expected +% at;
        const cs = self.enter(op, due);
        defer cs.leave();
        switch (op) {
            .pause => self.call(.pause, due, rail.sl_rail_pause_rx_auto_ack, .{ handle, true }),
            .power => self.call(.power, due, rail.sl_rail_set_tx_power_dbm, .{ handle, low_power_ddbm }),
            .receive => self.call(.start_rx, due, rail.sl_rail_start_rx, .{ handle, plan.channel, null }),
            .receive_other => self.call(.start_rx, due, rail.sl_rail_start_rx, .{ handle, plan.other_channel, null }),
            .csma => self.csma(.csma, due, plan.channel, rail.SL_RAIL_TX_OPTIONS_DEFAULT, 0),
            .csma_other => self.csma(.csma, due, plan.other_channel, rail.SL_RAIL_TX_OPTIONS_DEFAULT, 0),
            .idle => self.call(.idle, due, rail.sl_rail_idle, .{ handle, rail.SL_RAIL_IDLE, false }),
            .idle_abort => self.call(.idle, due, rail.sl_rail_idle, .{ handle, rail.SL_RAIL_IDLE_ABORT, true }),
            .address => self.call(.address, due, rail.sl_rail_ieee802154_set_short_address, .{ handle, plan.stranger, 0 }),
            .no_detection => self.call(.rx_options, due, rail.sl_rail_config_rx_options, .{
                handle, rail.SL_RAIL_RX_OPTION_DISABLE_FRAME_DETECTION, rail.SL_RAIL_RX_OPTION_DISABLE_FRAME_DETECTION,
            }),
            .accept_none => self.call(.accept, due, rail.sl_rail_ieee802154_accept_frames, .{ handle, 0 }),
            .accept_commands => self.call(.accept, due, rail.sl_rail_ieee802154_accept_frames, .{ handle, rail.SL_RAIL_IEEE802154_ACCEPT_COMMAND_FRAMES }),
            .cca => self.csma(.cca, due, plan.channel, rail.SL_RAIL_TX_OPTION_CCA_ONLY, 0),
            .cca_launch => {
                self.csma(.cca, due, plan.channel, rail.SL_RAIL_TX_OPTION_CCA_ONLY, 0);
                self.launch(cs);
            },
            .cal_vco => self.calibrate(due, rail.SL_RAIL_CAL_TEMP_VCO),
            .cal_hfxo => self.calibrate(due, rail.SL_RAIL_CAL_TEMP_HFXO),
            .cal_compensate => self.calibrate(due, rail.SL_RAIL_CAL_COMPENSATE_HFXO),
            .cal_pending => self.calibrate(due, rail.SL_RAIL_CAL_ALL_PENDING),
            .stop_none, .stop_active, .stop_pending, .stop_all, .stop_idle, .stop_abort, .stop_clear, .held, .held_abort, .held_clear => {
                self.stop(op, due);
            },
            .none, .cancel_filter, .cancel_filter_write, .cancel_request, .power_filter, .lag_events, .lag_frame, .underflow => unreachable, // Handled above.
        }
        return null;
    }

    /// Returns masked at the time of the call. A hold also watches the radio.
    fn enter(self: *Runner, op: plan.Op, due: u32) hal.radio.AtomicSection {
        if (!op.is_hold()) return enter_at(due, hold_us);
        const cs = enter_at(due -% plan.held_us, hold_us);
        while (delta(due, rail.sl_rail_get_time(trial.handle)) > 0) self.held.note(radio_state());
        return cs;
    }

    fn call(self: *Runner, name: Call.Name, due: ?u32, comptime function: anytype, args: anytype) void {
        const handle = trial.handle;
        const begin = rail.sl_rail_get_time(handle);
        const status = @call(.auto, function, args);
        const end = rail.sl_rail_get_time(handle);
        self.record(due, .{ .name = name, .status = status, .begin = begin, .us = end -% begin, .state = radio_state() });
    }

    fn record(self: *Runner, due: ?u32, made: Call) void {
        if (due) |time| {
            const late = delta(made.begin, time);
            if (@abs(late) > @abs(self.late_us)) self.late_us = late;
        }
        self.result.calls[self.result.count] = made;
        self.result.count += 1;
    }

    fn csma(self: *Runner, name: Call.Name, due: u32, channel: u16, options: rail.sl_rail_tx_options_t, backoff: u16) void {
        const config: rail.sl_rail_csma_config_t = .{
            .csma_min_bo_exp = 0,
            .csma_max_bo_exp = 0,
            .csma_tries = 1,
            .cca_threshold_dbm = -75,
            .cca_backoff_us = backoff,
            .cca_duration_us = 128,
            .csma_timeout_us = 0,
        };
        self.call(name, due, rail.sl_rail_start_cca_csma_tx, .{ trial.handle, channel, options, &config, null });
    }

    fn stop(self: *Runner, op: plan.Op, due: u32) void {
        const handle = trial.handle;
        switch (op) {
            .stop_none => self.call(.stop, due, rail.sl_rail_stop_tx, .{ handle, rail.SL_RAIL_STOP_MODES_NONE }),
            .stop_active => self.call(.stop, due, rail.sl_rail_stop_tx, .{ handle, rail.SL_RAIL_STOP_MODE_ACTIVE }),
            .stop_pending => self.call(.stop, due, rail.sl_rail_stop_tx, .{ handle, rail.SL_RAIL_STOP_MODE_PENDING }),
            .stop_all, .stop_idle, .stop_abort, .stop_clear => self.call(.stop, due, rail.sl_rail_stop_tx, .{ handle, rail.SL_RAIL_STOP_MODES_ALL }),
            // No call at all, only the masked time. It shows which events pend.
            .held => self.record(due, .{ .name = .hold, .status = rail.SL_RAIL_STATUS_NO_ERROR, .begin = rail.sl_rail_get_time(handle), .us = 0, .state = radio_state() }),
            else => {},
        }
        switch (op) {
            .stop_idle => self.call(.idle, null, rail.sl_rail_idle, .{ handle, rail.SL_RAIL_IDLE, false }),
            .stop_abort => self.call(.idle, null, rail.sl_rail_idle, .{ handle, rail.SL_RAIL_IDLE_ABORT, true }),
            .stop_clear => self.call(.idle, null, rail.sl_rail_idle, .{ handle, rail.SL_RAIL_IDLE_FORCE_SHUTDOWN_CLEAR_FLAGS, true }),
            .held_abort => self.call(.idle, due, rail.sl_rail_idle, .{ handle, rail.SL_RAIL_IDLE_ABORT, true }),
            .held_clear => self.call(.idle, due, rail.sl_rail_idle, .{ handle, rail.SL_RAIL_IDLE_FORCE_SHUTDOWN_CLEAR_FLAGS, true }),
            else => {},
        }
    }

    fn calibrate(self: *Runner, due: u32, mask: rail.sl_rail_cal_mask_t) void {
        self.result.pending = rail.sl_rail_get_pending_cal(trial.handle);
        self.call(.calibrate, due, rail.sl_rail_calibrate, .{ trial.handle, null, mask });
        if (mask == rail.SL_RAIL_CAL_ALL_PENDING) calibration_pending = false;
    }

    /// Schedules the loaded frame once the CCA has any result. The caller holds the
    /// mask, which has to open for that.
    fn launch(self: *Runner, held: hal.radio.AtomicSection) void {
        const handle = trial.handle;
        const begin = rail.sl_rail_get_time(handle);
        while (true) {
            held.leave();
            _ = hal.radio.mask_interrupts();
            if (capture.cca_done) break;
            if (delta(rail.sl_rail_get_time(handle), begin) > launch_wait_us) return;
        }
        const config: rail.sl_rail_scheduled_tx_config_t = .{
            .when = rail.sl_rail_get_time(handle) +% launch_lead_us,
            .mode = rail.SL_RAIL_TIME_ABSOLUTE,
            .tx_during_rx = rail.SL_RAIL_SCHEDULED_TX_DURING_RX_POSTPONE_TX,
        };
        self.call(.launch, null, rail.sl_rail_start_scheduled_tx, .{ handle, plan.channel, rail.SL_RAIL_TX_OPTIONS_DEFAULT, &config, null });
    }
};

fn radio_state() u8 {
    return @truncate(rail.sl_rail_get_radio_state_detail(trial.handle));
}

fn now() u32 {
    const cs = hal.radio.mask_interrupts();
    defer cs.leave();
    return rail.sl_rail_get_time(trial.handle);
}

fn wait_until(time: u32) void {
    while (delta(time, now()) > 0) {}
}

/// Called masked, shortly ahead.
fn spin_until(time: u32) void {
    while (delta(time, rail.sl_rail_get_time(trial.handle)) > 0) {}
}

/// Masks RAIL's interrupts `lead` ahead of the time and returns at the time.
fn enter_at(time: u32, lead: i32) hal.radio.AtomicSection {
    wait_until(time -% @as(u32, @bitCast(lead)));
    const cs = hal.radio.mask_interrupts();
    spin_until(time);
    return cs;
}

/// Normal reception again, whatever the trial has done.
fn restore() void {
    const handle = trial.handle;
    const cs = hal.radio.mask_interrupts();
    defer cs.leave();
    // Fails if there is nothing to stop.
    _ = rail.sl_rail_stop_tx(handle, rail.SL_RAIL_STOP_MODES_ALL);
    note_failure("sl_rail_idle", rail.sl_rail_idle(handle, rail.SL_RAIL_IDLE_ABORT, true));
    // A forced shutdown can leave the FIFOs in disorder.
    note_failure("sl_rail_reset_fifo", rail.sl_rail_reset_fifo(handle, true, true));
    note_failure("sl_rail_config_rx_options", rail.sl_rail_config_rx_options(handle, rail.SL_RAIL_RX_OPTION_DISABLE_FRAME_DETECTION, 0));
    note_failure("sl_rail_ieee802154_accept_frames", rail.sl_rail_ieee802154_accept_frames(handle, accept_frames));
    note_failure("sl_rail_ieee802154_set_short_address", rail.sl_rail_ieee802154_set_short_address(handle, plan.dut, 0));
    note_failure("sl_rail_pause_rx_auto_ack", rail.sl_rail_pause_rx_auto_ack(handle, false));
    note_failure("sl_rail_set_tx_power_dbm", rail.sl_rail_set_tx_power_dbm(handle, 0));
    note_failure("sl_rail_start_rx", rail.sl_rail_start_rx(handle, plan.channel, null));
}

/// Of a call around the trials. Printed with the trial.
var failure: ?struct { name: []const u8, status: rail.sl_rail_status_t } = null;
/// Such failures in this phase. They can make a trial look like an answer.
var failures: u32 = 0;

fn note_failure(name: []const u8, status: rail.sl_rail_status_t) void {
    if (status == rail.SL_RAIL_STATUS_NO_ERROR) return;
    failures +|= 1;
    if (failure == null) failure = .{ .name = name, .status = status };
}

fn wait_for_report(task: plan.Task, limit: u32) ?plan.Message {
    const message = take_report(task, limit);
    // The next trial must not cut off the ACK of this report.
    if (message != null) wait_until(now() +% report_ack_us);
    return message;
}

fn take_report(task: plan.Task, limit: u32) ?plan.Message {
    while (delta(limit, now()) > 0) {
        const cs = hal.radio.mask_interrupts();
        defer cs.leave();
        const message = received_report orelse continue;
        received_report = null;
        if (message.task.id == task.id and message.task.attempt == task.attempt) return message;
    }
    return null;
}

fn on_events(handle: rail.sl_rail_handle_t, flags: rail.sl_rail_events_t) callconv(.c) void {
    const entered = rail.sl_rail_get_time(handle);
    if (flags & rail.SL_RAIL_EVENT_CAL_NEEDED != 0) calibration_pending = true;
    if (!capture.live) return on_control(handle, flags);

    var sample: plan.Sample = .{ .flags = flags, .time = entered, .state = radio_state() };
    sample.octets = incoming_octets(handle);
    if (flags & Event.filter.mask() != 0) switch (capture.op) {
        .cancel_filter, .cancel_filter_write => act(&sample, .cancel, rail.sl_rail_cancel_auto_ack(handle)),
        .power_filter => act(&sample, .power, rail.sl_rail_set_tx_power_dbm(handle, low_power_ddbm)),
        else => {},
    };
    if (flags & Event.request.mask() != 0) {
        if (capture.op == .cancel_request)
            act(&sample, .cancel, rail.sl_rail_cancel_auto_ack(handle))
        else if (capture.reply_len != 0 and capture.op != .cancel_filter)
            act(&sample, .write, rail.sl_rail_ieee802154_write_enh_ack(handle, &capture.reply, capture.reply_len));
    }
    if (flags & Event.any(&.{ .filter, .request }) != 0) switch (capture.op) {
        .lag_events => follow_octets(handle, &sample, 1, entered +% lag_wait_us),
        .lag_frame => follow_octets(handle, &sample, plan.max_frame_len, capture.expected +% @as(u32, @intCast(frame_octets() * plan.octet_us + lag_wait_us))),
        else => {},
    };
    if (flags & Event.tx_started.mask() != 0 and capture.air == null) capture.air = preamble_start();
    if (flags & Event.rx.mask() != 0) stamp_probe(handle);
    // The transmit events that end a CCA alone, with or without a result.
    if (flags & Event.any(&.{ .clear, .busy, .tx, .tx_aborted, .tx_blocked, .tx_underflow }) != 0) capture.cca_done = true;
    capture.ring.push(sample);
}

/// The task frame and the peer's report.
fn on_control(handle: rail.sl_rail_handle_t, flags: rail.sl_rail_events_t) void {
    if (flags & rail.SL_RAIL_EVENT_TX_STARTED != 0) task_started = preamble_start();
    task_done |= flags & rail.SL_RAIL_EVENTS_TX_COMPLETION;
    if (flags & rail.SL_RAIL_EVENT_RX_PACKET_RECEIVED == 0) return;
    var info: rail.sl_rail_rx_packet_info_t = undefined;
    if (rail.sl_rail_get_rx_packet_info(handle, rail.SL_RAIL_RX_PACKET_HANDLE_NEWEST, &info) == rail.SL_RAIL_RX_PACKET_HANDLE_INVALID) return;
    var bytes: [plan.Message.len]u8 = undefined;
    const message = plan.Message.decode(bytes[0..trial.copy_prefix(&info, &bytes)]) orelse return;
    if (message.kind == .report) received_report = message;
}

fn act(sample: *plan.Sample, name: @FieldType(plan.Sample.Act, "name"), status: rail.sl_rail_status_t) void {
    const slot: usize = if (sample.acts[0] == null) 0 else 1;
    sample.acts[slot] = .{ .name = name, .status = status };
}

fn incoming_octets(handle: rail.sl_rail_handle_t) ?u16 {
    var info: rail.sl_rail_rx_packet_info_t = undefined;
    if (rail.sl_rail_get_rx_incoming_packet_info(handle, &info) != rail.SL_RAIL_STATUS_NO_ERROR) return null;
    return info.packet_bytes;
}

/// PHR, MAC frame and FCS of the probe.
fn frame_octets() usize {
    return 1 + capture.probe.len + plan.fcs_len;
}

/// Polls the count of octets, and notes its distance to the air at each step.
fn follow_octets(handle: rail.sl_rail_handle_t, sample: *plan.Sample, steps: usize, limit: u32) void {
    var last = sample.octets orelse return;
    var left = steps;
    while (left != 0) {
        const octets = incoming_octets(handle) orelse return;
        const time = rail.sl_rail_get_time(handle);
        if (delta(time, limit) >= 0) return;
        if (octets == last) continue;
        // Behind the frame RAIL appends octets of its own.
        if (octets > frame_octets()) return;
        last = octets;
        left -= 1;
        plan.Lag.add(&sample.lag, octets, delta(time, capture.expected));
    }
}

fn preamble_start() ?u32 {
    const start = trial.read_preamble_start();
    return if (start.status == rail.SL_RAIL_STATUS_NO_ERROR) start.time else null;
}

fn stamp_probe(handle: rail.sl_rail_handle_t) void {
    if (capture.sfd != null) return;
    var info: rail.sl_rail_rx_packet_info_t = undefined;
    const packet = rail.sl_rail_get_rx_packet_info(handle, rail.SL_RAIL_RX_PACKET_HANDLE_NEWEST, &info);
    if (packet == rail.SL_RAIL_RX_PACKET_HANDLE_INVALID) return;
    // Frame control and sequence number: enough to tell it from the second frame.
    var head: [3]u8 = undefined;
    const len = trial.copy_prefix(&info, &head);
    if (len != head.len or !std.mem.eql(u8, &head, capture.probe.bytes[0..head.len])) return;
    var details = std.mem.zeroes(rail.sl_rail_rx_packet_details_t);
    if (rail.sl_rail_get_rx_packet_details(handle, packet, &details) != rail.SL_RAIL_STATUS_NO_ERROR) return;
    details.time_received.total_packet_bytes = info.packet_bytes + plan.fcs_len;
    if (rail.sl_rail_get_rx_time_sync_word_end(handle, &details) != rail.SL_RAIL_STATUS_NO_ERROR) return;
    capture.sfd = details.time_received.packet_time;
}

/// What a phase needs beyond the event sequences.
const Tally = struct {
    /// The loop was interrupted by a reset, so counts across cases lack a part.
    partial: bool = false,
    trials: u32 = 0,
    unasked: struct { trials: u32 = 0, events: u32 = 0, acks: u32 = 0 } = .{},
    admission: std.EnumArray(plan.Op, plan.Admission) = .initFill(.{}),
    strength: std.EnumArray(plan.Op, plan.Strength) = .initFill(.{}),

    fn add(self: *Tally, case: plan.Case, evidence: *const plan.Evidence, report: plan.Report) void {
        self.trials += 1;
        if (!case.ack) {
            self.unasked.trials += 1;
            self.unasked.events += evidence.ring.callbacks_with(plan.ack_completions);
            self.unasked.acks += @intFromBool(report.probes[0].ack != .none);
        }
        if (case.phase == .in_flight) self.admission.getPtr(case.op).add(case, report);
        if (case.phase == .power) self.strength.getPtr(case.op).add(report.probes[0].rssi);
    }

    fn finish(self: *Tally, phase: plan.Phase) void {
        var problem: ?[]const u8 = if (Record.lost != 0) "lost trials" else if (failures != 0) "a setup call failed" else null;
        failures = 0;
        switch (phase) {
            .classes, .take_back => print("unasked phase={t} trials={d} rail_ack_events={d} peer_acks={d}", .{
                phase, self.unasked.trials, self.unasked.events, self.unasked.acks,
            }),
            .in_flight => for (std.enums.values(plan.Op)) |op| {
                const admission = self.admission.get(op);
                if (op == .none or admission.calls == 0) continue;
                print("admission op={t} calls={d} frame_acked={d} next_refused={d}", .{ op, admission.calls, admission.kept, admission.closed });
            },
            .power => {
                for ([_]plan.Op{ .none, .power, .power_filter }) |op| {
                    const strength = self.strength.get(op);
                    print("strength op={t} ack_rssi={d}..{d}", .{ op, strength.min, strength.max });
                }
                const normal: i16 = self.strength.get(.none).min;
                if (problem == null and normal - self.strength.get(.power).max < power_step_db)
                    problem = "a power set before the frame does not show";
            },
            else => {},
        }
        if (problem) |reason| {
            Record.broken += 1;
            print("phase={t} FAIL ({s}) trials={d} lost={d}", .{ phase, reason, self.trials, Record.lost });
        } else print("phase={t} PASS trials={d}", .{ phase, self.trials });
        self.* = .{ .partial = self.partial };
    }
};

var line_buffer: [2048]u8 = undefined;

/// False if the line did not fit.
fn emit(w: *std.Io.Writer, written: std.Io.Writer.Error!void) bool {
    const complete = if (written) true else |_| false;
    const text = w.buffered();
    serial.write(text, serial.deadline_for(text.len)) catch @panic("RAIL serial write failed");
    const end = if (complete) "\r\n" else " (cut)\r\n";
    serial.write(end, serial.deadline_for(end.len)) catch @panic("RAIL serial write failed");
    return complete;
}

fn print_trial(task: plan.Task, result: *const Result, verdict: plan.Verdict) bool {
    while (trial.take_assertion()) |entry| print("RAIL assert {d}, line {d}", .{ entry.code, entry.line });
    if (failure) |failed| print("setup id={d} {s}={d}", .{ task.id, failed.name, failed.status });
    failure = null;
    var w: std.Io.Writer = .fixed(&line_buffer);
    return emit(&w, write_trial(&w, task, result, verdict));
}

fn write_case(w: *std.Io.Writer, case: plan.Case) std.Io.Writer.Error!void {
    try w.print(" phase={t} op={t} class={t} ar={d} at={d}", .{ case.phase, case.op, case.class, @intFromBool(case.ack), case.at });
    if (case.scene == .dut_sends) try w.writeAll(" own_tx");
}

fn write_trial(w: *std.Io.Writer, task: plan.Task, result: *const Result, verdict: plan.Verdict) std.Io.Writer.Error!void {
    const evidence = &result.evidence;
    try w.print("t id={d}.{d}", .{ task.id, task.attempt });
    try write_case(w, evidence.case);
    try w.print(" v={t} ref={t}", .{ verdict, result.reference });
    if (evidence.skew_us) |skew| try w.print(" skew={d}", .{skew});
    if (result.pending) |mask| try w.print(" pending=0x{x}", .{mask});
    for (result.calls[0..result.count], 0..) |made, i|
        try w.print("{s}{t}:{d}@{d}+{d}/{x}", .{ if (i == 0) " call=" else ",", made.name, made.status, delta(made.begin, result.origin), made.us, made.state });
    if (evidence.case.op.is_hold()) try w.print(" held_rx={d} held_tx={d}", .{ @intFromBool(evidence.held.received), @intFromBool(evidence.held.sent) });
    if (result.air) |time| try w.print(" air={d}", .{delta(time, result.origin)});
    if (result.read) |read| {
        try w.print(" read={d}", .{read.status});
        if (read.status == rail.SL_RAIL_STATUS_NO_ERROR) try w.print("@{d}", .{delta(read.time, result.origin)});
    }
    if (evidence.report) |report| {
        for (report.probes, 1..) |sent, number| {
            if (sent.sent == .none) continue;
            try w.print(" peer{d}={t}{s}{d}", .{ number, sent.sent, if (sent.offset_us < 0) "" else "+", sent.offset_us });
            if (sent.ack == .none) try w.writeAll(",no_ack") else try w.print(",{t}@{d}/{d}dBm", .{ sent.ack, sent.ack_us, sent.rssi });
        }
        if (report.good != 0 or report.bad != 0 or evidence.case.scene == .dut_sends)
            try w.print(" heard={d} broken={d}", .{ report.good, report.bad });
        if (report.good != 0 or report.bad != 0) try w.print("@{d}", .{report.first_us});
    }
    try w.writeAll(" ev=");
    const shift = delta(capture.expected, result.origin);
    for (evidence.ring.items(), 0..) |*sample, i| {
        if (i != 0) try w.writeByte(',');
        try sample.write(w, result.origin, shift);
    }
    if (evidence.ring.dropped != 0) try w.print(" dropped={d}", .{evidence.ring.dropped});
}

fn print_summary(case: plan.Case, sequence: *const plan.Summary.Sequence) void {
    var w: std.Io.Writer = .fixed(&line_buffer);
    _ = emit(&w, write_summary(&w, case, sequence));
}

fn write_summary(w: *std.Io.Writer, case: plan.Case, sequence: *const plan.Summary.Sequence) std.Io.Writer.Error!void {
    try w.writeByte('s');
    try write_case(w, case);
    try w.writeByte(' ');
    try sequence.write(w);
}
