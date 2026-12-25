const std = @import("std");
const mz = @import("microzig");
const rail = @import("rail");
const trial = @import("rail_trial.zig");
const hal = mz.hal;
const p = mz.chip.peripherals;
const time = hal.time;
const clocks = hal.clocks;
const print = trial.print;
const second = trial.second;

pub const microzig_options: mz.Options = .{ .hal = .{ .radio = .{ .interrupt_sample = sample_interrupt } } };

comptime {
    mz.export_startup();
}

const Phase = enum(u8) { hfxo = 1, antenna, loss, timed, cost, lfxo };
const Operation = enum { tx, rx };
const events = trial.base_events | rail.SL_RAIL_EVENT_TX_STARTED | rail.SL_RAIL_EVENT_RX_SYNC_0_DETECT |
    rail.SL_RAIL_EVENT_RX_SCHEDULED_RX_STARTED | (rail.SL_RAIL_EVENT_RX_SCHEDULED_RX_END | rail.SL_RAIL_EVENT_RX_SCHEDULED_RX_MISSED);
const MeasureError = error{ Radio, Timeout, MissingSample, Restore, Empty };

const Observation = struct {
    tx_start: ?u32 = null,
    rx_start: ?u32 = null,
    events: rail.sl_rail_events_t = 0,
};

const Load = struct {
    interrupts: u32 = 0,
    irq_cycles: u32 = 0,
    callback_cycles: u32 = 0,
    rx_activity: u32 = 0,
    received: u32 = 0,
    errors: u32 = 0,

    fn since(end: Load, start: Load) Load {
        return .{
            .interrupts = end.interrupts -% start.interrupts,
            .irq_cycles = end.irq_cycles -% start.irq_cycles,
            .callback_cycles = end.callback_cycles -% start.callback_cycles,
            .rx_activity = end.rx_activity -% start.rx_activity,
            .received = end.received -% start.received,
            .errors = end.errors -% start.errors,
        };
    }
};

const Reception = struct { sequence: u8, rssi: i8 };
const Receptions = struct {
    frames: [32]Reception = undefined,
    length: usize = 0,
    dropped: u32 = 0,
};

// RAIL vectors have one priority. The callback records observations only.
// Foreground owns submissions and phase changes and snapshots with PRIMASK.
var observation: Observation = .{};
var load: Load = .{};
var receptions: Receptions = .{};
var calibration_pending = false;

fn sample_interrupt(cycles: u32) void {
    load.interrupts +%= 1;
    load.irq_cycles +%= cycles;
}

fn on_events(handle: rail.sl_rail_handle_t, flags: rail.sl_rail_events_t) callconv(.c) void {
    const started = clocks.cycles();
    defer load.callback_cycles +%= clocks.cycles() -% started;
    if (flags & rail.SL_RAIL_EVENT_RX_SCHEDULED_RX_STARTED != 0)
        observation.rx_start = rail.sl_rail_get_time(handle);
    if (flags & rail.SL_RAIL_EVENT_TX_STARTED != 0) {
        const start = trial.read_preamble_start();
        if (start.status == rail.SL_RAIL_STATUS_NO_ERROR) {
            observation.tx_start = start.time;
        } else {
            load.errors +%= 1;
        }
    }
    observation.events |= flags;
    if (flags & rail.SL_RAIL_EVENT_CAL_NEEDED != 0) calibration_pending = true;
    if (flags & rail.SL_RAIL_EVENT_RX_FIFO_OVERFLOW != 0) load.errors +%= 1;
    if (flags & (rail.SL_RAIL_EVENT_RX_SYNC_0_DETECT | rail.SL_RAIL_EVENT_RX_PACKET_RECEIVED) != 0) load.rx_activity +%= 1;
    if (flags & rail.SL_RAIL_EVENT_RX_PACKET_RECEIVED != 0) receive(handle);
}

fn receive(handle: rail.sl_rail_handle_t) void {
    var info: rail.sl_rail_rx_packet_info_t = undefined;
    const packet = rail.sl_rail_get_rx_packet_info(handle, rail.SL_RAIL_RX_PACKET_HANDLE_NEWEST, &info);
    if (packet == rail.SL_RAIL_RX_PACKET_HANDLE_INVALID) {
        load.errors +%= 1;
        return;
    }
    load.received +%= 1;
    // The Nordic coex broadcaster's MAC header and payload. RAIL includes PHR.
    const pattern = [_]u8{ 0x41, 0x88, 0, 0x34, 0x12, 0xff, 0xff, 1, 0, 'c', 'o', 'e', 'x' };
    if (info.packet_bytes < 1 + pattern.len) return;
    var prefix: [1 + pattern.len]u8 = undefined;
    const first = @min(info.first_portion_bytes, prefix.len);
    if (first != 0) @memcpy(prefix[0..first], info.p_first_portion_data[0..first]);
    if (first < prefix.len) @memcpy(prefix[first..], info.p_last_portion_data[0 .. prefix.len - first]);
    const mac = prefix[1..];
    if (!std.mem.eql(u8, mac[0..2], pattern[0..2]) or !std.mem.eql(u8, mac[3..], pattern[3..])) return;
    var details = std.mem.zeroes(rail.sl_rail_rx_packet_details_t);
    if (rail.sl_rail_get_rx_packet_details(handle, packet, &details) != rail.SL_RAIL_STATUS_NO_ERROR) {
        load.errors +%= 1;
        return;
    }
    if (!details.crc_passed) return;
    if (receptions.length == receptions.frames.len) {
        receptions.dropped +%= 1;
        return;
    }
    receptions.frames[receptions.length] = .{ .sequence = mac[2], .rssi = details.rssi_dbm };
    receptions.length += 1;
}

fn take_receptions() Receptions {
    const cs = mz.interrupt.enter_critical_section();
    defer cs.leave();
    const result = receptions;
    receptions.length = 0;
    receptions.dropped = 0;
    return result;
}

fn read_load() Load {
    const cs = mz.interrupt.enter_critical_section();
    defer cs.leave();
    return load;
}

fn check(code: rail.sl_rail_status_t) MeasureError!void {
    if (code == rail.SL_RAIL_STATUS_NO_ERROR) return;
    print("RAIL status={d}", .{code});
    return error.Radio;
}

fn idle() MeasureError!void {
    try check(trial.call(rail.sl_rail_idle, .{ trial.handle, rail.SL_RAIL_IDLE_ABORT, true }));
}

fn start_rx() MeasureError!void {
    try check(trial.call(rail.sl_rail_start_rx, .{ trial.handle, trial.channel, null }));
}

fn calibrate() MeasureError!void {
    const pending = blk: {
        const cs = mz.interrupt.enter_critical_section();
        defer cs.leave();
        const pending = calibration_pending;
        calibration_pending = false;
        break :blk pending;
    };
    if (pending) try check(trial.call(rail.sl_rail_calibrate, .{ trial.handle, null, rail.SL_RAIL_CAL_ALL_PENDING }));
}

const Sample = struct {
    requested: u32,
    actual: ?u32 = null,
    status: rail.sl_rail_status_t,
    done: bool = false,
    missed: bool = false,
};

fn operate(kind: Operation, phase: Phase, setting: u8, loop: u32, sequence: u16, lead: u32, at: ?u32) MeasureError!Sample {
    const request: Sample = blk: {
        const cs = hal.radio.mask_interrupts();
        defer cs.leave();
        observation = .{};
        var mac = [_]u8{ 0x01, 0x88, @truncate(sequence), 0xff, 0xff, 0xff, 0xff, 0x47, 0x4d, 0x24, 0, 'R', 'M', '2', '4', @backingInt(phase), setting } ++ @as([6]u8, @splat(0));
        std.mem.writeInt(u32, mac[17..21], loop, .little);
        std.mem.writeInt(u16, mac[21..23], sequence, .little);
        if (kind == .tx) {
            const packet = [_]u8{mac.len + 2} ++ mac;
            if (rail.sl_rail_write_tx_fifo(trial.handle, &packet, packet.len, true) != packet.len) return error.Radio;
        }
        const requested = at orelse (rail.sl_rail_get_time(trial.handle) +% lead);
        const code = switch (kind) {
            .tx => rail.sl_rail_start_scheduled_tx(trial.handle, trial.channel, rail.SL_RAIL_TX_OPTIONS_DEFAULT, &.{
                .when = requested,
                .mode = rail.SL_RAIL_TIME_ABSOLUTE,
                .tx_during_rx = rail.SL_RAIL_SCHEDULED_TX_DURING_RX_ABORT_TX,
            }, null),
            .rx => rail.sl_rail_start_scheduled_rx(trial.handle, trial.channel, &.{
                .start = requested,
                .start_mode = rail.SL_RAIL_TIME_ABSOLUTE,
                .end = requested +% 1500,
                .end_mode = rail.SL_RAIL_TIME_ABSOLUTE,
                .rx_transition_end_schedule = 0,
            }, null),
        };
        break :blk .{ .requested = requested, .status = code };
    };
    if (request.status != rail.SL_RAIL_STATUS_NO_ERROR) return request;
    const completion = switch (kind) {
        .tx => rail.SL_RAIL_EVENTS_TX_COMPLETION,
        .rx => (rail.SL_RAIL_EVENT_RX_SCHEDULED_RX_END | rail.SL_RAIL_EVENT_RX_SCHEDULED_RX_MISSED),
    };
    const deadline = time.get_time_since_boot() + lead + 10_000;
    while (time.get_time_since_boot() < deadline) {
        const recorded = blk: {
            const cs = mz.interrupt.enter_critical_section();
            defer cs.leave();
            break :blk observation;
        };
        if (recorded.events & completion != 0) {
            const done_event = if (kind == .tx) rail.SL_RAIL_EVENT_TX_PACKET_SENT else rail.SL_RAIL_EVENT_RX_SCHEDULED_RX_END;
            const miss_event = if (kind == .tx) rail.SL_RAIL_EVENT_TX_SCHEDULED_TX_MISSED else rail.SL_RAIL_EVENT_RX_SCHEDULED_RX_MISSED;
            return .{
                .requested = request.requested,
                .status = request.status,
                .actual = if (kind == .tx) recorded.tx_start else recorded.rx_start,
                .done = recorded.events & done_event != 0,
                .missed = recorded.events & miss_event != 0,
            };
        }
    }
    try idle();
    return error.Timeout;
}

fn send(phase: Phase, setting: u8, loop: u32, sequence: u16) MeasureError!Sample {
    try calibrate();
    const sample = try operate(.tx, phase, setting, loop, sequence, 3000, null);
    try check(sample.status);
    if (!sample.done or sample.actual == null) return error.MissingSample;
    return sample;
}

fn tx_log(phase: Phase, setting: u8, loop: u32, sequence: u16, sample: Sample) void {
    print("MEASURE TX {s} {d} {d} {d} {d}", .{ @tagName(phase), setting, loop, sequence, sample.actual.? });
}

fn report_result(phase: []const u8, status: MeasureError!void, before: Load) void {
    while (trial.take_assertion()) |entry|
        print("RAIL assert {d}, line {d}", .{ entry.code, entry.line });
    status catch |err| {
        if (err == error.Restore) {
            while (true) {
                print("rail_measure: FAIL ({s}: could not restore startup tuning)", .{phase});
                time.sleep_ms(1000);
            }
        }
        print("rail_measure: FAIL ({s}: {s})", .{ phase, @errorName(err) });
        return;
    };
    const after = read_load().since(before);
    if (trial.has_assertion() or after.errors != 0) {
        print("rail_measure: FAIL ({s}: radio errors={d} assertions={d})", .{
            phase, after.errors, trial.read_assertion_count(),
        });
    } else print("rail_measure: PASS", .{});
}

pub fn main() void {
    trial.init_console();
    clocks.start_cycle_counter();
    const rtc = p.SYSRTC0;
    rtc.LOCK.write(.{ .LOCKKEY = .UNLOCK });
    rtc.EN.write(hal.register_value(&rtc.EN, .{ .EN = 1 }));
    rtc.CMD.write(hal.register_value(&rtc.CMD, .{ .START = 1 }));
    const configured = trial.configure(on_events, events, .idle);
    if (configured) {
        const tx_idle: rail.sl_rail_state_transitions_t = .{ .success = rail.SL_RAIL_RF_STATE_IDLE, .@"error" = rail.SL_RAIL_RF_STATE_IDLE };
        if (!trial.status("sl_rail_set_tx_transitions", trial.call(rail.sl_rail_set_tx_transitions, .{ trial.handle, &tx_idle }))) {
            while (true) {
                print("rail_measure: FAIL (TX transitions)", .{});
                time.sleep_ms(1000);
            }
        }
    }
    var loop: u32 = 0;
    while (true) : (loop +%= 1) {
        if (!configured) {
            print("rail_measure: FAIL (configuration)", .{});
            time.sleep_ms(1000);
            continue;
        }
        print("MEASURE LOOP {d}", .{loop});
        for ([_]Phase{ .hfxo, .lfxo, .antenna, .loss, .timed, .cost }) |phase| {
            print("MEASURE PHASE {s}", .{@tagName(phase)});
            const before = read_load();
            const outcome = switch (phase) {
                .hfxo => hfxo(loop),
                .lfxo => lfxo(loop),
                .antenna, .loss => link_phase(phase, loop),
                .timed => timed(loop),
                .cost => cost(loop),
            };
            report_result(@tagName(phase), outcome, before);
        }
    }
}

const HfxoTrim = struct { xi: u8, xo: u8 };

fn hfxo_trim() HfxoTrim {
    const current = p.HFXO0.XTALCTRL.read();
    return .{ .xi = @backingInt(current.CTUNEXIANA), .xo = @backingInt(current.CTUNEXOANA) };
}

fn one_step(current: u8, target: u8) u8 {
    return if (current < target) current + 1 else if (current > target) current - 1 else current;
}

fn set_hfxo(target: HfxoTrim) MeasureError!void {
    const osc = p.HFXO0;
    const control = osc.CTRL.read();
    // RM §9.2.3.7–8 and SDK em_cmu.c (CMU_HFXOCTuneSet). On xG24
    // there is no FSMLOCK or manual-override field in the register map.
    hal.write_alias_bits(&osc.CTRL, .set, &.{"FORCEEN"});
    hal.write_alias_bits(&osc.CTRL, .set, &.{"DISONDEMAND"});
    defer {
        if (@backingInt(control.DISONDEMAND) == 0) hal.write_alias_bits(&osc.CTRL, .clear, &.{"DISONDEMAND"});
        if (@backingInt(control.FORCEEN) == 0) hal.write_alias_bits(&osc.CTRL, .clear, &.{"FORCEEN"});
    }
    if (!clocks.wait_bits(&osc.STATUS, &.{"SYNCBUSY"}, false, clocks.deadline(5000, 78))) return error.Timeout;
    var xtal = osc.XTALCTRL.read();
    var current = hfxo_trim();
    while (current.xi != target.xi or current.xo != target.xo) {
        // Allow the largest TIMEOUTSTEADY interval including its tolerance
        // (EFR32xG24 RM, HFXO_XTALCFG) after each one-code change.
        if (current.xi != target.xi) {
            current.xi = one_step(current.xi, target.xi);
            xtal.CTUNEXIANA = @fromBackingInt(current.xi);
            osc.XTALCTRL.write(xtal);
            time.sleep_ms(11);
        }
        if (current.xo != target.xo) {
            current.xo = one_step(current.xo, target.xo);
            xtal.CTUNEXOANA = @fromBackingInt(current.xo);
            osc.XTALCTRL.write(xtal);
            time.sleep_ms(11);
        }
        const readback = hfxo_trim();
        if (readback.xi != current.xi or readback.xo != current.xo) return error.Radio;
    }
}

const hfxo_interval = 200_000;
const hfxo_packets = 61;

fn rail_time() u32 {
    const cs = hal.radio.mask_interrupts();
    defer cs.leave();
    return rail.sl_rail_get_time(trial.handle);
}

fn hfxo(loop: u32) MeasureError!void {
    try idle();
    const original = hfxo_trim();
    print("MEASURE HFXO_BASE {d} {d} {d} {d}", .{ loop, original.xi, original.xo, mz.board.options.hfxo_tuning });
    const swept = sweep_hfxo(loop, original);
    idle() catch return error.Restore;
    set_hfxo(original) catch return error.Restore;
    return swept;
}

fn sweep_hfxo(loop: u32, original: HfxoTrim) MeasureError!void {
    for ([_]i16{ -8, -4, 0, 4, 8 }) |delta| {
        const xi = std.math.cast(u8, @as(i16, original.xi) + delta) orelse continue;
        const xo = std.math.cast(u8, @as(i16, original.xo) + delta) orelse continue;
        try set_hfxo(.{ .xi = xi, .xo = xo });
        print("MEASURE HFXO_SWEEP {d} {d} {d}", .{ loop, xi, xo });
        const epoch = rail_time() +% 20_000;
        for (0..hfxo_packets) |index| {
            const at = epoch +% (@as(u32, @intCast(index)) * hfxo_interval);
            try calibrate();
            const deadline = time.get_time_since_boot() + hfxo_interval + 10_000;
            while (@as(i32, @bitCast(at -% rail_time())) > 4000) {
                if (time.get_time_since_boot() >= deadline) return error.Timeout;
                time.sleep_ms(1);
            }
            const sequence: u16 = @intCast(index);
            const sample = try operate(.tx, .hfxo, xi, loop, sequence, 4000, at);
            try check(sample.status);
            if (!sample.done or sample.actual == null) return error.MissingSample;
            tx_log(.hfxo, xi, loop, sequence, sample);
        }
    }
}

fn set_lfxo(target: u8) MeasureError!void {
    const osc = p.LFXO;
    // RM §9.5.3.8. CAL writes are permitted only with CAL synchronization idle.
    while (true) {
        if (!clocks.wait_bits(&osc.SYNCBUSY, &.{"CAL"}, false, clocks.deadline(5000, 78))) return error.Timeout;
        var cal = osc.CAL.read();
        const current: u8 = @backingInt(cal.CAPTUNE);
        if (current == target) return;
        const next = one_step(current, target);
        cal.CAPTUNE = @fromBackingInt(@intCast(next));
        osc.CAL.write(cal);
        if (!clocks.wait_bits(&osc.SYNCBUSY, &.{"CAL"}, false, clocks.deadline(5000, 78))) return error.Timeout;
        if (@backingInt(osc.CAL.read().CAPTUNE) != next) return error.Radio;
    }
}

fn lfxo(loop: u32) MeasureError!void {
    try idle();
    // SYSRTC follows START only once its crystal has started, which takes about
    // a second when startup had to change the oscillator's settings.
    if (!clocks.wait_bits(&p.SYSRTC0.STATUS, &.{"RUNNING"}, true, clocks.deadline(3 * second, 78))) return error.Timeout;
    const original = @backingInt(p.LFXO.CAL.read().CAPTUNE);
    print("MEASURE LFXO_BASE {d} {d}", .{ loop, original });
    const swept = sweep_lfxo(loop, original);
    set_lfxo(original) catch return error.Restore;
    return swept;
}

const ClockEdge = struct { rtc: u32, timer: u64 };

fn rtc_edge() MeasureError!ClockEdge {
    const deadline = clocks.deadline(5000, 78);
    // An interrupt between two reads of the counter would hide when it changed.
    const cs = mz.interrupt.enter_critical_section();
    defer cs.leave();
    const initial = @backingInt(p.SYSRTC0.CNT.read().CNT);
    while (!deadline.expired()) {
        const current = @backingInt(p.SYSRTC0.CNT.read().CNT);
        if (current != initial) return .{ .rtc = current, .timer = time.get_time_since_boot() };
    }
    return error.Timeout;
}

fn sweep_lfxo(loop: u32, original: u8) MeasureError!void {
    // The on-chip capacitors load the crystal with (5.2 pF + 0.27 pF * CAPTUNE) / 2
    // (DS Table 4.26), so a 12.5 pF crystal needs the upper part of the range.
    for ([_]u8{ original, 52, 60, 64, 68, 72, 76, 0x4f }) |trim| {
        try set_lfxo(trim);
        time.sleep_ms(200);
        const start = try rtc_edge();
        time.sleep_ms(2000);
        const end = try rtc_edge();
        const nominal = @as(i64, @intCast(end.timer - start.timer)) * 32768;
        const actual = @as(i64, end.rtc -% start.rtc) * second;
        if (nominal == 0 or actual == 0) return error.MissingSample;
        const ppb = @divTrunc((actual - nominal) * 1_000_000_000, nominal);
        print("MEASURE LFXO {d} {d} {d}", .{ loop, trim, ppb });
    }
}

fn report_rx(phase: Phase, path: u8, loop: u32) MeasureError!void {
    const received = take_receptions();
    for (received.frames[0..received.length]) |frame|
        print("MEASURE RX {s} {d} {d} {d} {d}", .{ @tagName(phase), path, loop, frame.sequence, frame.rssi });
    if (received.dropped != 0) return error.MissingSample;
}

fn link_phase(phase: Phase, loop: u32) MeasureError!void {
    const run = link_blocks(phase, loop);
    try idle();
    mz.board.antenna_select.put(false);
    return run;
}

fn link_blocks(phase: Phase, loop: u32) MeasureError!void {
    const blocks: u16 = if (phase == .antenna) 8 else 6;
    _ = take_receptions();
    for (0..blocks) |block| {
        const path: u8 = if (phase == .antenna) @truncate(block % 2) else 0;
        try idle();
        mz.board.antenna_select.put(path != 0);
        time.sleep_ms(1);
        for (0..10) |index| {
            // Keep the switch and RX state stable for each listening interval.
            try idle();
            const sequence: u16 = @intCast(block * 10 + index);
            const sample = try send(phase, path, loop, sequence);
            try start_rx();
            tx_log(phase, path, loop, sequence, sample);
            time.sleep_ms(195);
            try report_rx(phase, path, loop);
        }
        try idle();
        try report_rx(phase, path, loop);
    }
    print("MEASURE LINK {s} {d} {d}", .{ @tagName(phase), loop, blocks * 10 });
}

fn timed(loop: u32) MeasureError!void {
    try idle();
    var reference_ok = true;
    for ([_]Operation{ .tx, .rx }) |kind| {
        var shortest_clean: ?u32 = null;
        for ([_]u32{ 3000, 1000, 500, 250, 150, 100, 75, 50, 25, 10, 1, 0 }, 0..) |lead, setting| {
            var offsets: [9]i32 = undefined;
            var count: usize = 0;
            var missed: u32 = 0;
            var rejected: u32 = 0;
            var timeouts: u32 = 0;
            var other: u32 = 0;
            var first_rejection: rail.sl_rail_status_t = rail.SL_RAIL_STATUS_NO_ERROR;
            for (0..offsets.len) |index| {
                try idle();
                try calibrate();
                const sample = operate(kind, .timed, @intCast(setting), loop, @intCast(index), lead, null) catch |err| switch (err) {
                    error.Timeout => {
                        timeouts += 1;
                        continue;
                    },
                    else => return err,
                };
                if (sample.status != rail.SL_RAIL_STATUS_NO_ERROR) {
                    if (rejected == 0) first_rejection = sample.status;
                    rejected += 1;
                } else if (sample.missed) {
                    missed += 1;
                } else if (sample.actual != null and sample.done) {
                    offsets[count] = @bitCast(sample.actual.? -% sample.requested);
                    count += 1;
                } else {
                    other += 1;
                }
            }
            print("MEASURE TIMED {s} lead_us={d} starts={d} missed={d} rejected={d} first_status={d} timeout={d} other={d}", .{
                @tagName(kind), lead, count, missed, rejected, first_rejection, timeouts, other,
            });
            if (count != 0) {
                const valid = offsets[0..count];
                std.mem.sort(i32, valid, {}, std.sort.asc(i32));
                const median = @divTrunc(@as(i64, valid[count / 2]) + valid[(count - 1) / 2], 2);
                print("MEASURE OFFSET {s} lead_us={d} min_us={d} median_us={d} max_us={d}", .{
                    @tagName(kind), lead, valid[0], median, valid[count - 1],
                });
            }
            if (count == offsets.len) shortest_clean = lead;
            if (setting == 0 and count != offsets.len) reference_ok = false;
            if (other != 0 or timeouts != 0) reference_ok = false;
        }
        if (shortest_clean) |lead| {
            print("MEASURE SHORTEST {s} lead_us={d}", .{ @tagName(kind), lead });
        } else {
            print("MEASURE SHORTEST {s} none", .{@tagName(kind)});
        }
    }
    try idle();
    if (!reference_ok) return error.MissingSample;
}

fn cost(loop: u32) MeasureError!void {
    const run = measure_cost(loop);
    try idle();
    return run;
}

fn measure_cost(loop: u32) MeasureError!void {
    try idle();
    var irq_cycles: u64 = 0;
    var callback_cycles: u64 = 0;
    const packets = 32;
    for (0..packets) |index| {
        try calibrate();
        const before = read_load();
        const sample = try operate(.tx, .cost, 0, loop, @intCast(index), 3000, null);
        const used = read_load().since(before);
        try check(sample.status);
        if (!sample.done or sample.actual == null) return error.MissingSample;
        irq_cycles += used.irq_cycles;
        callback_cycles += used.callback_cycles;
    }
    print("MEASURE COST tx frames={d} irq_cycles_per_frame={d} callback_cycles_per_frame={d}", .{
        packets, irq_cycles / packets, callback_cycles / packets,
    });

    try calibrate();
    try start_rx();
    time.sleep_ms(10);
    _ = take_receptions();
    const start_cycles = clocks.cycles();
    const before = read_load();
    var quiet_cycles: u32 = 0;
    var quiet_irq: u32 = 0;
    var quiet_callbacks: u32 = 0;
    var quiet_interrupts: u32 = 0;
    var last = before;
    var last_cycles = start_cycles;
    for (0..80) |_| {
        time.sleep_ms(100);
        const now = read_load();
        const cycles = clocks.cycles();
        const interval = now.since(last);
        if (interval.rx_activity == 0 and interval.errors == 0) {
            quiet_cycles += cycles -% last_cycles;
            quiet_irq += interval.irq_cycles;
            quiet_callbacks += interval.callback_cycles;
            quiet_interrupts += interval.interrupts;
        }
        last = now;
        last_cycles = cycles;
        _ = take_receptions();
    }
    const rx = last.since(before);
    const active_cycles = (last_cycles -% start_cycles) - quiet_cycles;
    if (quiet_cycles != 0) print("MEASURE COST idle_rx cycles={d} irq_count={d} irq_cycles={d} callback_cycles={d} irq_load_ppm={d}", .{
        quiet_cycles, quiet_interrupts, quiet_irq, quiet_callbacks, @as(u64, quiet_irq) * second / quiet_cycles,
    }) else print("MEASURE COST idle_rx no quiet windows", .{});
    if (rx.received == 0 or quiet_cycles == 0) return error.Empty;
    const background_irq = @as(u64, quiet_irq) * active_cycles / quiet_cycles;
    const background_callback = @as(u64, quiet_callbacks) * active_cycles / quiet_cycles;
    print("MEASURE COST rx frames={d} irq_cycles_per_frame={d} callback_cycles_per_frame={d} baseline=quiet", .{
        rx.received,                                                                   ((rx.irq_cycles - quiet_irq) -| background_irq) / rx.received,
        ((rx.callback_cycles - quiet_callbacks) -| background_callback) / rx.received,
    });
}
