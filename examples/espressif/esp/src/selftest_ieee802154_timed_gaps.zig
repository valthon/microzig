//! What the timed 802.15.4 self-test leaves open of the portable driver:
//! the content of enhanced ACKs, late ACKs, frame security and CSL phases on air,
//! frames without a destination, masked sections and a flash erase. Setup, peer
//! and result lines are those of `selftest_ieee802154_timed`, and so is the END
//! line. The time of the ACK step is `selftest_ieee802154_timed_ack`'s.
//!
//! The nRF52840 sends frames that this image wrote and returns the bytes and the
//! hardware SFD capture of every ACK and frame that it heard. This image checks
//! them with a software AES, which neither radio uses.
//! The erase needs the partition table of `selftest_flash` at its offset;
//! without it that check has no verdict and nothing is erased.
//! docs/design/esp-openthread.md, GAP-enhack to GAP-erase, has the rules.
const std = @import("std");
const bench = @import("ieee802154_bench.zig");
const cycle_counter = @import("cycle_counter.zig");
const ack = @import("timed_ack_verdict.zig");
const gaps = @import("timed_gaps_verdict.zig");
const longest_frame = @import("ieee802154_longest_frame.zig");
const protocol = @import("ieee802154_timed_peer");
const reservation = @import("flash_test_reservation.zig");
const timed = @import("selftest_ieee802154_timed.zig");
const verdict = @import("timed_launch_verdict.zig");
const microzig = bench.microzig;
const hal = bench.hal;
const codec = microzig.drivers.ieee802154;
const portable = hal.radio.ieee802154_portable;
const AckBench = portable.AckBench;
const Radio = bench.Interface;
const Session = timed.Session;
const Span = verdict.Span;
const Us = verdict.Us;
const Verdict = verdict.Verdict;

pub const panic = timed.panic;
pub const std_options = timed.std_options;
pub const microzig_options = timed.microzig_options;
pub const esp_ieee802154_portable = timed.esp_ieee802154_portable;
pub const ieee802154_enhanced = timed.ieee802154_enhanced;
pub const esp_ieee802154_launch_bench = timed.esp_ieee802154_launch_bench;
pub const esp_ieee802154_ack_bench = true;
/// The masked read of a SAR word is one of the sections measured.
pub const rng_sar_entropy = true;
pub const main = timed.main;
pub const suite = "ieee802154_timed_gaps";
/// Room for the lines that are printed again at the end.
pub const report_len = 24 * 1024;
comptime {
    bench.export_startup();
}

const step_us = timed.step_us;
const first_us = timed.first_us;
const ticks_per_us = verdict.ticks_per_us;
const key: gaps.Key = .{ .bytes = timed.current_key, .extended = timed.extended };
/// Read only: the driver owns it.
const mac = if (@hasDecl(microzig.chip.peripherals, "IEEE802154_MAC")) microzig.chip.peripherals.IEEE802154_MAC else microzig.chip.peripherals.IEEE802154;
const peer: Radio.Peer = .{ .short = protocol.peer, .extended = gaps.csl_peer };
const csl: Radio.Csl = .{ .period = 3_000, .peer = peer };
const probing: Radio.LinkMetrics = .{ .lqi = true, .link_margin = true, .rssi = false };

/// The harness calls it with the radio still off, when the SAR source may run.
pub fn prepare_radio() !void {
    budgets = @splat(.{ .limit = qualified_mask_us * ticks_per_us });
    measure_sar_word();
}

pub fn run_cases(s: *Session, limits: verdict.Limits) !void {
    try masked_sections(s);
    try unaddressed(s);
    try ack_matched(s);

    try s.radio.set_csl(csl);
    try s.radio.set_ack_probing(peer, probing);
    ack_phases = .init(limits.uncertainty_us);
    for (&tx_phases) |*phases| phases.* = .init(limits.uncertainty_us);
    for (gaps.levels) |level| try ack_level(s, level);
    judge_phases(s, "csl_ack_phase", &ack_phases);
    for (gaps.levels) |level| try tx_level(s, level);
    for (&tx_phases, timed.mode_names) |*phases, mode| {
        var name: [32]u8 = undefined;
        judge_phases(s, std.fmt.bufPrint(&name, "csl_tx_phase_{s}", .{mode}) catch unreachable, phases);
    }

    try erase(s);
    // A forced late ACK can end in a driver fault, so nothing follows.
    try late_ack_forced(s);
}

// Frames that the peer sends for this image.

/// Sequence numbers from 16 on belong to the templates, 16 to each. Those below
/// are the peer's own reference frames.
const per_slot = 16;

/// What the driver reported of one template frame.
const Exchange = struct {
    deliveries: u8 = 0,
    ack_sent: bool = false,
    /// The frame counter of its ACK.
    counter: ?u32 = null,
    lqi: u8 = 0,
    rssi_dbm: i8 = 0,
    record: ?AckBench.Record = null,
};

var templates: [protocol.template_slots]protocol.Template = undefined;
var loaded: usize = 0;
/// Static, like every record here that is large for the main stack.
var exchanges: [protocol.template_slots][per_slot]Exchange = undefined;

fn sequence_of(slot: usize, index: usize) u8 {
    return @intCast((slot + 1) * per_slot + index);
}

/// The harness calls it for every frame that is not the peer's own.
pub fn receive_frame(rx: Radio.RxFrame) void {
    if (rx.bytes.len < 3) return;
    const suppressed = rx.bytes[1] & 0x31 == 0x21;
    const sequence = if (suppressed) rx.bytes[rx.bytes.len - 1] else rx.bytes[2];
    const slot = (sequence / per_slot) -% 1;
    if (slot >= loaded) return;
    var buffer: [protocol.max_frame_len]u8 = undefined;
    if (!std.mem.eql(u8, templates[slot].write(&buffer, sequence), rx.bytes)) return;
    const exchange = &exchanges[slot][sequence % per_slot];
    exchange.deliveries +|= 1;
    if (exchange.deliveries != 1) return;
    exchange.ack_sent = rx.ack_sent;
    exchange.counter = if (rx.ack_security) |security| security.frame_counter else null;
    exchange.lqi = rx.lqi;
    exchange.rssi_dbm = rx.rssi;
    // The peer sends nothing else that gets an ACK during a plan, and a step
    // apart. So the last record is this frame's.
    exchange.record = timed.device.bench_take_ack();
}

/// From the service sample to the notify of an exchange, in ticks.
fn notify_time(exchange: *const Exchange) ?i32 {
    const record = &(exchange.record orelse return null);
    return verdict.cycles_to_ticks_up(record.sample, record.at(.notified) orelse return null, timed.cycles_per_us);
}

/// From the end of the SFD to the end of a frame: its PHR, `len` octets and FCS.
fn air_us(len: usize) u32 {
    return @intCast((1 + len + protocol.fcs_len) * 32);
}

/// Every template `count` times, a step apart, between two reference frames.
const Stream = struct {
    count: u8,
    /// The peer logs every ACK on air, although its driver waits for none.
    overhear: bool = false,
    /// What the MAC filters out between the two reference frames.
    drops: ?*gaps.Drops = null,

    fn span_us(self: Stream) u32 {
        return @intCast((loaded * self.count + 1) * step_us);
    }

    fn write(self: Stream, out: *[protocol.max_steps]protocol.Step) []const protocol.Step {
        out[0] = .{ .sequence = 0, .count = 2, .delay_us = first_us, .spacing_us = self.span_us() };
        for (out[1..][0..loaded], 0..) |*step, slot| step.* = .{
            .sequence = sequence_of(slot, 0),
            .count = self.count,
            .delay_us = @intCast(first_us + (slot + 1) * step_us),
            .spacing_us = @intCast(loaded * step_us),
            .template = @intCast(slot),
            .ack = self.overhear,
        };
        return out[0 .. 1 + loaded];
    }
};

/// The two reference frames of a plan on this clock.
const Anchors = struct {
    spans: [2]?Span,

    /// A frame that the peer captured at `at_us` of its log.
    fn map(self: Anchors, s: *const Session, at_us: u32) ?Span {
        var ends: [2]verdict.Anchor = undefined;
        for (&ends, self.spans, 0..) |*end, span, i|
            end.* = .{ .peer_us = (s.find(.sent, @intCast(i)) orelse return null).at_us, .local = span orelse return null };
        if (!verdict.same_rate(ends[0], ends[1])) return null;
        return verdict.map_peer(ends[0], ends[1], at_us);
    }
};

/// Give the peer the frames of the next plans. False if the peer is lost.
fn load(s: *Session, list: []const protocol.Template) !bool {
    @memcpy(templates[0..list.len], list);
    loaded = list.len;
    try s.radio.set_rx_on_when_idle(true);
    try s.listen();
    for (list) |*template| {
        var commands: verdict.Unanswered = .{};
        for (0..50) |_| {
            if (try s.command(&.{ .template = template.* }, &commands) != null) break;
            bench.pause_ms(20);
        } else {
            try s.tally.lose(commands.reason());
            return false;
        }
    }
    return true;
}

/// Run `stream` and read the peer's log. Null if the peer is lost.
fn run_stream(s: *Session, stream: Stream) !?Anchors {
    exchanges = @splat(@splat(.{}));
    var steps: [protocol.max_steps]protocol.Step = undefined;
    if (!try s.start_attempt(stream.write(&steps))) return null;
    _ = timed.device.bench_take_ack();
    const first = try s.anchor(0, s.epoch + first_us);
    const start = if (first) |span| timed.middle_us(span) else s.epoch + first_us;
    if (stream.drops) |drops| {
        drops.* = .{ .counter = mac.RX_FILTER_FAIL_CNT.read().RX_FILTER_FAIL_CNT };
        while (s.now() < start + stream.span_us() - 1_000) {
            drops.sample(mac.RX_FILTER_FAIL_CNT.read().RX_FILTER_FAIL_CNT, @intCast(mac.RX_STATUS.read().FILTER_FAIL_STATUS));
            try s.poll();
        }
    }
    const last = try s.anchor(1, start + stream.span_us());
    try s.fetch_attempt();
    return if (s.tally.lost == null) .{ .spans = .{ first, last } } else null;
}

fn log_index(s: *const Session, kind: protocol.Kind, sequence: u8) ?u8 {
    for (s.log[0..s.logged], 0..) |entry, i| if (entry.kind == kind and entry.sequence == sequence) return @intCast(i);
    return null;
}

const Captured = struct { bytes: []const u8, at_us: u32 };
var capture_buffer: [protocol.max_frame_len]u8 = undefined;

/// The frame that belongs to a log entry, until the next call. Null if the log
/// has none or the peer is lost.
fn fetch(s: *Session, kind: protocol.Kind, sequence: u8) !?Captured {
    const index = log_index(s, kind, sequence) orelse return null;
    var filled: u8 = 0;
    var commands: verdict.Unanswered = .{};
    var tries: usize = 0;
    while (tries < 60) : (tries += 1) {
        s.part = null;
        if (try s.command(&.{ .fetch = .{ .token = s.plan.token, .index = index, .offset = filled } }, &commands) == null) {
            bench.pause_ms(5);
            continue;
        }
        const deadline = s.now() + 50_000;
        while (s.now() < deadline) {
            try s.poll();
            const part = &(s.part orelse continue);
            if (part.token != s.plan.token or part.index != index or part.offset != filled) continue;
            @memcpy(capture_buffer[filled..][0..part.len], part.bytes[0..part.len]);
            filled += part.len;
            if (part.total == 0) return null;
            if (filled == part.total) return .{ .bytes = capture_buffer[0..filled], .at_us = part.at_us };
            break;
        }
    }
    try s.tally.lose(switch (commands.reason()) {
        error.NoPeer => error.NoPeerLog,
        error.NotSent => |err| err,
    });
    return null;
}

fn request_template(slot: usize, request: gaps.Request) protocol.Template {
    var buffer: [gaps.Request.max_header]u8 = undefined;
    return .init(@intCast(slot), request.len(codec), request.header(&buffer));
}

fn microseconds(ticks: ?i32) Us {
    return .{ .ticks = ticks orelse 0 };
}

// Enhanced ACKs.

var ack_phases: gaps.Phases = undefined;

/// What the peer heard of the ACKs at one security level.
noinline fn ack_level(s: *Session, level: u3) !void {
    const rounds = 3;
    const stream: Stream = .{ .count = 4, .overhear = true };
    var requests: [4]gaps.Request = undefined;
    var list: [4]protocol.Template = undefined;
    for (&requests, &list, 0..) |*request, *template, slot| {
        request.* = .{ .level = level, .longest = slot & 1 != 0, .with_ies = slot & 2 != 0 };
        template.* = request_template(slot, request.*);
    }
    const planned = rounds * stream.count * list.len;
    // Half of the requests get a CSL IE.
    ack_phases.planned += planned / 2;
    var turnaround: verdict.Range = .{};
    var copies: ack.Copies = .{ .planned = planned };
    var deliveries: ack.Deliveries = .{};
    if (try load(s, &list)) for (0..rounds) |_| {
        const sample_us = s.now() + 1_000_000;
        try s.radio.set_csl_sample_time(sample_us);
        const anchors = try run_stream(s, stream) orelse break;
        for (requests, 0..) |request, slot| for (0..stream.count) |i| {
            const sequence = sequence_of(slot, i);
            const exchange = &exchanges[slot][i];
            deliveries.add(exchange.deliveries, s.find(.overheard, sequence) != null);
            if (exchange.deliveries == 0) continue;
            copies.unsent += @intFromBool(!exchange.ack_sent);
            const heard = try fetch(s, .overheard, sequence) orelse continue;
            // A wrong ACK can have a wrong phase too.
            if (gaps.csl_ie(codec, heard.bytes)) |ie| if (request.with_ies) ack_phases.add(anchors.map(s, heard.at_us), ie, sample_us);
            var buffer: [protocol.max_frame_len]u8 = undefined;
            if (!gaps.is_right_ack(codec, heard.bytes, templates[slot].write(&buffer, sequence), &.{
                .counter = exchange.counter,
                .csl = &csl,
                .probing = .{ .peer = &peer, .metrics = probing, .lqi = exchange.lqi, .rssi_dbm = exchange.rssi_dbm, .sensitivity_dbm = s.radio.receive_sensitivity() },
            }, &key)) {
                // One of them is enough to see what is wrong.
                if (copies.wrong == 0) timed.print("RESULT {s} ack_frame level={d} counter={?d} lqi={d} rssi={d} heard={x}", .{ suite, level, exchange.counter, exchange.lqi, exchange.rssi_dbm, heard.bytes });
                copies.wrong += 1;
                continue;
            }
            copies.right += 1;
            if (s.find(.sent, sequence)) |sent| turnaround.add(.at((@as(i64, heard.at_us) - sent.at_us - air_us(list[slot].len) - shr_us) * ticks_per_us));
        };
        if (s.tally.lost != null) break;
    };
    var name: [24]u8 = undefined;
    s.judge(level_name(&name, "ack_frame", level), deliveries.limit(copies.verdict_of()), "right={d}/{d} wrong={d} unacked={d} undelivered={d} repeated={d} turnaround_min={f} turnaround_max={f}", .{
        copies.right, planned, copies.wrong, copies.unsent, deliveries.undelivered, deliveries.repeated, Us{ .ticks = turnaround.min() }, Us{ .ticks = turnaround.max() },
    });
    try s.tally.end_case();
}

/// Preamble and SFD.
const shr_us = 160;

fn worst(budget: verdict.Budget) ?i32 {
    return if (budget.worst) |reading| reading.measured else null;
}

fn level_name(buffer: *[24]u8, group: []const u8, level: u3) []const u8 {
    return std.fmt.bufPrint(buffer, "{s}_l{d}", .{ group, level }) catch unreachable;
}

fn judge_phases(s: *Session, name: []const u8, phases: *const gaps.Phases) void {
    s.judge(name, phases.verdict_of(), "measured={d}/{d} outside={d} crossing={d} invalid={d} error_min={f} error_max={f} limit={f}", .{
        phases.measured,                   phases.planned,                    phases.outside,              phases.crossing, phases.invalid,
        Us{ .ticks = phases.range.min() }, Us{ .ticks = phases.range.max() }, Us{ .ticks = phases.limit },
    });
}

/// The ACK of an ordinary version 2 frame, with a sequence number and a source
/// address, ends the wait of another driver.
noinline fn ack_matched(s: *Session) !void {
    const stream: Stream = .{ .count = 10 };
    const bytes = [_]u8{ 0x61, 0xa8, 0, protocol.pan & 0xff, protocol.pan >> 8, protocol.dut, 0, protocol.peer, 0, 0 };
    var matches: gaps.Matches = .{};
    if (try load(s, &.{.init(0, bytes.len, &bytes)})) if (try ride_stream(s, stream, &matches.driver_faults)) {
        for (exchanges[0][0..stream.count], 0..) |*exchange, i| matches.add(
            exchange.deliveries,
            exchange.ack_sent,
            if (s.find(.acked, sequence_of(0, i)) != null) .taken else if (s.find(.no_ack, sequence_of(0, i)) != null) .none else null,
        );
    };
    s.judge("ack_match", matches.verdict_of(stream.count), "matched={d}/{d} unmatched={d} unacked={d} undelivered={d} repeated={d} driver_faults={d}", .{
        matches.matched, stream.count, matches.unmatched, matches.unacked, matches.deliveries.undelivered, matches.deliveries.repeated, matches.driver_faults,
    });
    try s.tally.end_case();
}

/// Notify after the driver's limit, later and later, and report what the MAC
/// does. The design relies on neither answer. Then the driver has to serve the
/// next requests.
noinline fn late_ack_forced(s: *Session) !void {
    const stream: Stream = .{ .count = 8, .overhear = true };
    if (!try load(s, &.{request_template(0, .{ .level = 5, .longest = false, .with_ies = true })})) return s.tally.end_case();
    defer {
        timed.device.bench_force_ack(false);
        timed.device.bench_hold_ack(null);
    }
    timed.device.bench_force_ack(true);
    // The age that the driver's check would see, null for its own.
    for ([_]?u16{ null, 144, 160, 176, 184, 192, 200, 208, 216, 224, 240, 256, 288, 320 }) |age_us| {
        timed.device.bench_hold_ack(age_us);
        var result: Forced = .{};
        if (!try forced_stream(s, stream, &result)) break;
        const served = &result.served;
        timed.print("RESULT {s} late_ack age_us={?d} sent={d} delivered={d} ack_sent={d} on_air={d} notify_min={f} notify_max={f} turnaround_min={f} turnaround_max={f} driver_faults={d}", .{
            suite,                                  age_us,
            served.sent,                            served.delivered,
            served.ack_sent,                        served.on_air,
            Us{ .ticks = result.notify.min() },     Us{ .ticks = result.notify.max() },
            Us{ .ticks = result.turnaround.min() }, Us{ .ticks = result.turnaround.max() },
            served.driver_faults,
        });
    }
    if (s.tally.lost == null) {
        timed.device.bench_force_ack(false);
        timed.device.bench_hold_ack(null);
        var result: Forced = .{};
        _ = try forced_stream(s, stream, &result);
        const after = &result.served;
        s.judge("late_ack_recovery", after.verdict_of(stream.count), "sent={d}/{d} delivered={d} ack_sent={d} on_air={d} undelivered={d} repeated={d} driver_faults={d}", .{
            after.sent, stream.count, after.delivered, after.ack_sent, after.on_air, after.deliveries.undelivered, after.deliveries.repeated, after.driver_faults,
        });
    }
    try s.tally.end_case();
}

const Forced = struct {
    served: gaps.Recovery = .{},
    notify: verdict.Range = .{},
    turnaround: verdict.Range = .{},
};

/// Run `stream` through driver faults, which are counted, and read the peer's
/// log. False if the peer is lost.
fn ride_stream(s: *Session, stream: Stream, faults: *u32) !bool {
    exchanges = @splat(@splat(.{}));
    var steps: [protocol.max_steps]protocol.Step = undefined;
    if (!try s.start_attempt(stream.write(&steps))) return false;
    _ = timed.device.bench_take_ack();
    faults.* += try ride(s, s.epoch + s.plan.duration_us() + step_us);
    try s.fetch_attempt();
    return s.tally.lost == null;
}

fn forced_stream(s: *Session, stream: Stream, result: *Forced) !bool {
    if (!try ride_stream(s, stream, &result.served.driver_faults)) return false;
    for (exchanges[0][0..stream.count], 0..) |*exchange, i| {
        const sent = s.find(.sent, sequence_of(0, i)) orelse continue;
        const overheard = s.find(.overheard, sequence_of(0, i));
        result.served.add(exchange.deliveries, exchange.ack_sent, overheard != null);
        if (notify_time(exchange)) |time| result.notify.add(.at(time));
        const heard = overheard orelse continue;
        result.turnaround.add(.at((@as(i64, heard.at_us) - sent.at_us - air_us(templates[0].len) - shr_us) * ticks_per_us));
    }
    return true;
}

/// Poll until `until_us`. A driver fault is counted, and the radio enabled again.
fn ride(s: *Session, until_us: u64) !u32 {
    var faults: u32 = 0;
    while (s.now() < until_us) s.poll() catch |err| {
        if (err != error.HardwareFault) return err;
        faults += 1;
        try s.radio.disable();
        while (bench.poll_with_fault_log(s.radio)) |_| {}
        try s.radio.enable();
        try s.listen();
    };
    return faults;
}

// Frames of this image at every security level.

var tx_phases: [timed.mode_names.len]gaps.Phases = undefined;

/// The shortest and the longest frame with a CSL IE, sent directly and after a
/// CCA, as the peer heard them.
noinline fn tx_level(s: *Session, level: u3) !void {
    const planned = 12;
    const span_us = (planned + 1) * step_us;
    const header_len = 9 + 8 + @as(usize, if (level != 0) 6 else 0);
    const lengths = [2]usize{ header_len + 1 + codec.ccm.mic_len(level), longest_frame.len };
    var sent: [planned]?Session.Tx = @splat(null);
    for (&tx_phases) |*phases| phases.planned += planned / 2;
    var right: u32 = 0;
    var wrong: u32 = 0;
    var failed: u32 = 0;
    const sample_us = s.now() + 1_000_000;
    try s.radio.set_csl_sample_time(sample_us);
    if (try s.start_attempt(&.{.{ .sequence = 0, .count = 2, .delay_us = first_us, .spacing_us = span_us }})) {
        const first = try s.anchor(0, s.epoch + first_us);
        const start = if (first) |span| timed.middle_us(span) else s.epoch + first_us;
        for (&sent, 0..) |*slot, i| {
            const bytes = longest_frame.build(bench.pan, level, true, timed.launch_base + @as(u8, @intCast(i)));
            try s.wait_until(start + (i + 1) * step_us);
            try s.submit(&.{
                .bytes = bytes[0..lengths[i / 2 % 2]],
                .channel = timed.channel,
                .csma_ca = i % 2 == 1,
                .max_csma_backoffs = 0,
                .max_frame_retries = 0,
                .security = if (level == 0) .none else .assign_counter,
            });
            slot.* = try s.await_tx(s.now() + 9_000);
            // A busy channel says nothing about the frame.
            failed += @intFromBool(slot.*.?.status != .sent and slot.*.?.status != .channel_access_failure);
        }
        const anchors: Anchors = .{ .spans = .{ first, try s.anchor(1, start + span_us) } };
        try s.fetch_attempt();
        for (&sent, 0..) |*slot, i| {
            const phases = &tx_phases[i % 2];
            if (s.tally.lost != null) break;
            const tx = &(slot.* orelse continue);
            if (tx.status != .sent) continue;
            const heard = try fetch(s, .heard, timed.launch_base + @as(u8, @intCast(i))) orelse continue;
            const intended = longest_frame.build(bench.pan, level, true, timed.launch_base + @as(u8, @intCast(i)));
            if (gaps.is_right_frame(codec, heard.bytes, intended[0..lengths[i / 2 % 2]], if (level != 0) tx.counter else null, csl.period, &key)) right += 1 else wrong += 1;
            if (gaps.csl_ie(codec, heard.bytes)) |ie| phases.add(anchors.map(s, heard.at_us), ie, sample_us);
        }
    }
    var name: [24]u8 = undefined;
    s.judge(level_name(&name, "tx_frame", level), .of(wrong + failed != 0, verdict.is_enough(right, planned)), "right={d}/{d} wrong={d} failed={d} lengths={any}", .{ right, planned, wrong, failed, lengths });
    try s.tally.end_case();
}

// Frames without a destination.

/// `pan`: the source PAN, which the driver does not check while it admits them.
const pans = [_]struct { name: []const u8, pan: u16 }{
    .{ .name = "own", .pan = protocol.pan },
    .{ .name = "foreign", .pan = 0x5678 },
};
/// The frame control field and the payload. The legacy forms cannot ask for an
/// ACK here: the peer's driver refuses to send one that does.
const unaddressed_forms = [_]struct { name: []const u8, version: u2, control: [2]u8, payload: u8 }{
    .{ .name = "data", .version = 0, .control = .{ 0x01, 0x80 }, .payload = 0xda },
    .{ .name = "command", .version = 0, .control = .{ 0x03, 0x80 }, .payload = 4 },
    .{ .name = "v2_data", .version = 2, .control = .{ 0x21, 0xa0 }, .payload = 0xda },
    .{ .name = "v2_command", .version = 2, .control = .{ 0x23, 0xa0 }, .payload = 4 },
};

/// They arrive only while the driver accepts them, and never get an ACK. Some
/// of those from another PAN never arrive: that is a stated limit of the chips.
fn unaddressed(s: *Session) !void {
    for (unaddressed_forms) |form| for (pans) |source| {
        const bytes = form.control ++ .{ 0, @as(u8, @truncate(source.pan)), @as(u8, @intCast(source.pan >> 8)), 2, 0, form.payload };
        var name: [32]u8 = undefined;
        try unaddressed_frame(s, std.fmt.bufPrint(&name, "{s}_{s}", .{ form.name, source.name }) catch unreachable, &bytes, .{ .version = form.version, .foreign = source.pan != protocol.pan });
    };
}

/// One form at a time, so that every frame that the MAC drops is of this form
/// or not of this test.
noinline fn unaddressed_frame(s: *Session, name: []const u8, bytes: []const u8, form: gaps.Unaddressed) !void {
    const count = 10;
    const dropped = form.is_dropped();
    var closed: gaps.Row = .{};
    var open: gaps.Row = .{};
    if (try load(s, &.{.init(0, @intCast(bytes.len), bytes)})) for ([_]*gaps.Row{ &closed, &open }, [_]bool{ false, true }) |row, accept| {
        try s.radio.set_accept_unaddressed(accept);
        _ = try run_stream(s, .{ .count = count, .drops = &row.drops }) orelse break;
        // The two reference frames show it even if the time of an SFD was missed.
        row.receiving = s.reference(0) != null and s.reference(1) != null;
        for (exchanges[0][0..count], 0..) |*exchange, i| {
            const sequence = sequence_of(0, i);
            row.add(gaps.is_sent(s.log[0..s.logged], sequence), exchange.deliveries, s.find(.acked, sequence) != null or exchange.ack_sent);
        }
    };
    try s.radio.set_accept_unaddressed(false);
    for ([_]*const gaps.Row{ &open, &closed }, [_][]const u8{ "open", "closed" }, [_]Verdict{
        open.accepting(count, dropped), closed.refusing(count, dropped, &open),
    }) |row, state, judged| {
        var buffer: [40]u8 = undefined;
        s.judge(std.fmt.bufPrint(&buffer, "filter_{s}_{s}", .{ state, name }) catch unreachable, judged, "delivered={d} repeated={d} sent={d}/{d} acked={d} receiving={} mac_drops={d} mac_reasons=0x{x} chip_drops={}", .{
            row.delivered, row.repeated, row.sent, count, row.acked, row.receiving, row.drops.count, row.drops.reasons, dropped,
        });
    }
    try s.tally.end_case();
}

// Masked sections of the foreground.

/// docs/design/esp-ieee802154.md, table 5.
const qualified_mask_us = 32;
const mask_repeats = 64;
const Section = enum {
    /// `hal.aes.crypt` of one block, the unit in which OpenThread calls it.
    aes_block,
    sha_block,
    /// One entropy word with the SAR source, and one in the entropy arm.
    sar_word,
    arm_word,

    /// No receiver is armed and no launch is near while a word that counts is
    /// read. RX can be armed only during a rejected read, which masks for less
    /// time. The limit does not apply to either.
    fn is_limited(section: Section) bool {
        return switch (section) {
            .aes_block, .sha_block => true,
            .sar_word, .arm_word => false,
        };
    }
};
const sections = @typeInfo(Section).@"enum".field_names.len;
/// The longest masked section of each call.
var budgets: [sections]verdict.Budget = undefined;
/// From the call to its return. A part of it can run unmasked.
var calls: [sections]verdict.Range = @splat(.{});
/// The longest masked section of the call that is being measured.
var masked_cycles: ?u32 = null;

/// Every timed section of the HAL calls it, still masked.
pub const critical_section_timing = struct {
    pub inline fn cycles() u32 {
        return cycle_counter.read();
    }

    pub inline fn record_site(comptime site: anytype, elapsed: u32, _: bool) void {
        switch (@TypeOf(site)) {
            hal.aes.CriticalSectionSite, hal.sha.CriticalSectionSite, hal.rng.CriticalSectionSite => masked_cycles = @max(masked_cycles orelse 0, elapsed),
            else => {},
        }
    }
};

/// Time `call`, which returns false if it did nothing, with the cache empty.
/// Nothing interrupts it.
fn measure_section(section: Section, call: *const fn () bool) void {
    const cs = microzig.interrupt.enter_critical_section();
    defer cs.leave();
    empty_cache();
    masked_cycles = null;
    const begin = cycle_counter.read();
    const done = call();
    const end = cycle_counter.read();
    if (!done) return;
    calls[@backingInt(section)].add(.at(verdict.cycles_to_ticks_up(begin, end, timed.cycles_per_us)));
    budgets[@backingInt(section)].add(verdict.cycles_to_ticks_up(0, masked_cycles orelse return, timed.cycles_per_us));
}

/// As `hal.flash` does after a write.
noinline fn empty_cache() linksection(".ram_text") void {
    const autoload = hal.rom.functions.Cache_Suspend_ICache();
    hal.rom.functions.Cache_Invalidate_ICache_All();
    hal.rom.functions.Cache_Resume_ICache(autoload);
}

fn aes_block() bool {
    var iv: [16]u8 = @splat(0);
    var block: [16]u8 = @splat(0x5a);
    const input = block;
    hal.aes.crypt(&timed.current_key, .ecb, .encrypt, &iv, &input, &block) catch return false;
    return true;
}

fn sha_block() bool {
    var state: [8]u32 = @splat(0x6a09e667);
    const block: [64]u8 = @splat(0x5a);
    hal.sha.sha256_block(&state, &block) catch return false;
    return true;
}

fn sar_word() bool {
    return hal.rng.random_u32_checked(hal.rng.sar_entropy_ready) != null;
}

fn arm_word() bool {
    return timed.device.read_arm_word() != null;
}

/// Longer than the RNG's own spacing, so that a word is read without a wait.
const word_spacing_us = 200;

noinline fn measure_sar_word() void {
    if (!hal.rng.sar_entropy(true)) return;
    defer _ = hal.rng.sar_entropy(false);
    for (0..mask_repeats) |_| {
        hal.time.sleep_us(word_spacing_us + 1);
        measure_section(.sar_word, sar_word);
    }
}

noinline fn masked_sections(s: *Session) !void {
    for (0..mask_repeats) |_| {
        measure_section(.aes_block, aes_block);
        measure_section(.sha_block, sha_block);
    }
    try s.radio.sleep();
    const budget = &budgets[@backingInt(Section.arm_word)];
    const deadline = s.now() + 2_000_000;
    var running = false;
    while (budget.count < mask_repeats and s.now() < deadline) {
        const start = !running;
        running = (timed.device.arm_status(start) catch |err| {
            if (err != error.Busy) return err;
            try s.poll();
            continue;
        }) == null;
        if (!running) continue;
        hal.time.sleep_us(word_spacing_us);
        measure_section(.arm_word, arm_word);
    }
    while (running and s.now() < deadline + 100_000) running = try timed.device.arm_status(false) == null;
    try s.listen();
    for (std.enums.values(Section), &budgets, calls) |section, *measured, call| {
        if (!section.is_limited()) {
            timed.print("RESULT {s} mask_{s} measured={d}/{d} max={f} call_max={f}", .{
                suite, @tagName(section), measured.count, mask_repeats, microseconds(worst(measured.*)), Us{ .ticks = call.max() },
            });
            continue;
        }
        var name: [24]u8 = undefined;
        s.judge(std.fmt.bufPrint(&name, "mask_{s}", .{@tagName(section)}) catch unreachable, ack.within(measured, mask_repeats), "measured={d}/{d} max={f} with_margin={f} call_max={f} limit_us={d}", .{
            measured.count,                  mask_repeats,
            microseconds(worst(measured.*)), microseconds(if (measured.worst) |reading| reading.judged else null),
            Us{ .ticks = call.max() },       qualified_mask_us,
        });
    }
}

// A sector erase, as a settings write makes it.

const stream_len = 44;
const stream_step_us = 12_000;
var streamed: [stream_len]gaps.Streamed = undefined;
var sector: [hal.flash.sector_size]u8 = undefined;

/// The reserved sector of the bench's partition table. Not inlined: a decoded
/// table is too large for the stack that the radio calls of `erase` need.
noinline fn scratch_sector(device: hal.flash.Flash) !u32 {
    const configured = @import("flash_test_options").table_offset;
    const table_offset = configured orelse hal.partition_table.default_offset;
    const raw = sector[0..hal.partition_table.table_size];
    try device.read(table_offset, raw);
    const selected = try reservation.select(raw, device.size, configured);
    if (selected.scratch < device.protected_end) return error.ScratchUnreserved;
    return selected.scratch;
}

/// Erase a sector while the peer sends frames that ask for an ACK. The erase
/// masks every interrupt for its whole time; the numbers are what that costs.
/// Judged is only that the driver goes on afterwards.
noinline fn erase(s: *Session) !void {
    var erases: gaps.Erases = .{};
    const device = hal.flash.Flash.init(.{}) catch |err| return end_erase(s, &erases, err);
    const scratch = scratch_sector(device) catch |err| return end_erase(s, &erases, err);
    for (&erases.resumed, 0..) |*after, run| {
        // An erase of a sector that is already empty can be quicker.
        @memset(&sector, 0);
        device.erase_sector(scratch) catch |err| return end_erase(s, &erases, err);
        device.write(scratch, &sector) catch |err| return end_erase(s, &erases, err);
        if (!try s.start_attempt(&.{.{ .sequence = 1, .count = stream_len, .delay_us = first_us, .spacing_us = stream_step_us, .ack = true }})) break;
        erases.driver_faults += try ride(s, s.epoch + first_us + 6 * stream_step_us - stream_step_us / 2);
        const begin = s.now();
        const cycles = cycle_counter.read();
        const erased = device.erase_sector(scratch);
        const spent: u32 = (cycle_counter.read() -% cycles) / timed.cycles_per_us;
        const end = s.now();
        erased catch |err| return end_erase(s, &erases, err);
        erases.driver_faults += try ride(s, s.epoch + s.plan.duration_us() + step_us);
        try s.fetch_attempt();
        if (s.tally.lost != null) break;
        for (&streamed, 1..) |*frame, i| {
            const sequence: u8 = @intCast(i);
            const acked = s.find(.acked, sequence);
            const entry = acked orelse s.find(.no_ack, sequence);
            frame.* = .{
                .sent_us = if (entry) |value| value.at_us else null,
                .acked = acked != null,
                .deliveries = s.deliveries(sequence),
            };
        }
        const outage: gaps.Outage = .of(&streamed);
        // Two frames for whatever the driver still held.
        after.* = gaps.resumed(&streamed, @intCast(begin - s.epoch), @intCast(end - s.epoch + 2 * stream_step_us), 5);
        timed.print("RESULT {s} erase run={d} call_us={d} clock_us={d} sent={d} unacked={d} acked_undelivered={d} outage_us={d} good_before={d} good_after={d}", .{
            suite, run, spent, end - begin, outage.sent, outage.unacked, outage.acked_undelivered, outage.span_us, outage.before, outage.after,
        });
    }
    end_erase(s, &erases, null);
    try s.tally.end_case();
}

/// `stopped`: why the remaining runs could not be made.
fn end_erase(s: *Session, erases: *const gaps.Erases, stopped: ?anyerror) void {
    s.judge("erase_service_resumes", erases.verdict_of(), "runs={any} driver_faults={d} stopped={s}", .{
        erases.resumed, erases.driver_faults, if (stopped) |err| @errorName(err) else "no",
    });
}
