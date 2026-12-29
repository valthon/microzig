//! The enhanced ACK step of the portable 802.15.4 driver on air: its octets
//! from an odd and from a word-aligned DMA address, its time from the service
//! sample to the notify, the places where a frame's END can fall in a service,
//! the time limit itself, and the driver's own sample gaps and masked tails.
//! Setup, peer and result lines are those of `selftest_ieee802154_timed`, and so
//! is the END line.
//!
//! No case forces an ACK out that the driver would withhold. The holds of the
//! ACK bench (`esp_ieee802154_ack_bench`) wait with the interrupt masked ahead
//! of one latch sample until a frame's END is in it, or on either side of the
//! last look, or ahead of the driver's own check of its time limit.
//! docs/design/esp-openthread.md, GAP-enhack and GAP-mask, has the rules.
const std = @import("std");
const bench = @import("ieee802154_bench.zig");
const ack = @import("timed_ack_verdict.zig");
const cycle_counter = @import("cycle_counter.zig");
const protocol = @import("ieee802154_timed_peer");
const timed = @import("selftest_ieee802154_timed.zig");
const verdict = @import("timed_launch_verdict.zig");
const microzig = bench.microzig;
const codec = microzig.drivers.ieee802154;
const portable = bench.hal.radio.ieee802154_portable;
const AckBench = portable.AckBench;
const Radio = bench.Interface;
const Session = timed.Session;
const Us = verdict.Us;

pub const panic = timed.panic;
pub const std_options = timed.std_options;
pub const microzig_options = timed.microzig_options;
pub const esp_ieee802154_portable = timed.esp_ieee802154_portable;
pub const ieee802154_enhanced = timed.ieee802154_enhanced;
pub const esp_ieee802154_launch_bench = timed.esp_ieee802154_launch_bench;
pub const esp_ieee802154_ack_bench = true;
pub const main = timed.main;
pub const suite = "ieee802154_timed_ack";
/// The driver's own memory comes from what the image leaves free.
pub const report_len = if (shared) 36 * 1024 else 48 * 1024;
/// The entropy read's checks are among the masked sections. The pair images
/// keep the SAR for their partner.
pub const rng_sar_entropy = true;
/// The masked sections of the HAL's engines, from inside.
pub const critical_section_timing = struct {
    pub inline fn cycles() u32 {
        return cycle_counter.read();
    }

    pub inline fn record_site(comptime site: anytype, elapsed: u32, restores: bool) void {
        const slowest = switch (@TypeOf(site)) {
            bench.hal.aes.CriticalSectionSite => &engines.aes,
            bench.hal.sha.CriticalSectionSite => &engines.sha,
            else => return,
        };
        // Within another section it is part of that one.
        if (restores) slowest.add(elapsed);
    }
};
var engines: struct { aes: AckBench.SlowestCycles = .{}, sha: AckBench.SlowestCycles = .{} } = .{};
comptime {
    bench.export_startup();
}

const root = @import("root");
/// What another protocol does meanwhile, in an image that shares the radio.
const Partner = if (@hasDecl(root, "partner")) root.partner else void;
const connected = @hasDecl(root, "connected_pair") and root.connected_pair;
const Connection = if (connected) @import("timed_pair.zig").Connection else void;
const shared = Partner != void;

const first_us = timed.first_us;
const ticks_per_us = verdict.ticks_per_us;
const key: ack.Key = .{ .bytes = timed.current_key, .extended = timed.extended };
/// The oldest sample that a notify may follow: the first sample of a service
/// is taken for as old as `irq_entry_allowance_us` allows.
const step_limit_us = portable.ack_budget_us - portable.irq_entry_allowance_us;
const lead = ack.lead;
comptime {
    std.debug.assert(lead.rx_ramp == portable.rx_ramp_us);
}

pub fn run_cases(s: *Session, _: verdict.Limits) !void {
    // The octets need no quiet channel, and the places no partner that is active.
    if (shared) try Partner.enter(.idle);
    // Nothing else is worth reading if the DMA cannot start at an odd address.
    var odd_right = true;
    try contain(s, "ack_dma", dma_odd(s, &odd_right));
    if (!odd_right) return;
    try places(s);
    try contain(s, "late_ack", late_ack(s));
    try contain(s, "fill_tables", fill_tables(s));
    if (!shared) try stop_sample_gaps(s);
    try step_times(s, if (shared) "idle" else "");
    try masked_tails(s);
    if (shared) {
        try Partner.report();
        try Partner.enter(.active);
        try step_times(s, "active");
        try Partner.report();
        try Partner.leave();
    }
    if (connected) {
        const task = Connection.start(s) catch |err| {
            s.abandoned("partner_start", err);
            return;
        } orelse return;
        defer Connection.finish(s, task);
        try step_times(s, "connected");
    }
}

/// Peers that were lost in a row. Another case would only wait for it again.
var lost_peers: u32 = 0;
const lost_peer_limit = 3;

/// The run goes on after a case that ended with an error, which has a line of
/// its own. It ends if the radio does not start again or the peer stays away.
fn contain(s: *Session, name: []const u8, case: anyerror!void) !void {
    const err = if (case) |_| {
        lost_peers = 0;
        return;
    } else |err| err;
    var buffer: [80]u8 = undefined;
    s.tally.lost = null;
    s.abandoned(std.fmt.bufPrint(&buffer, "{s}_ended", .{name}) catch name, err);
    lost_peers = if (err == error.NoPeer or err == error.NoPeerLog) lost_peers + 1 else 0;
    if (lost_peers == lost_peer_limit) return err;
    timed.device.bench_place_end(null);
    timed.device.bench_hold_ack(null);
    timed.device.bench_align_ack(false);
    sending = false;
    if (s.radio.state() != .disabled) try disable(s);
    // What the case left in the queue is not the next one's.
    while (bench.poll_with_fault_log(s.radio)) |_| {}
    try s.radio.enable();
    try s.radio.set_rx_on_when_idle(true);
    try s.listen();
}

// Frames that the peer sends for this image.

/// Sequence numbers from 16 on belong to the templates, 16 to each. Those below
/// are the peer's own reference frames.
const per_slot = 16;

/// What the driver reported of one request.
const Exchange = struct {
    deliveries: u8 = 0,
    ack_sent: bool = false,
    /// The frame counter of its ACK.
    counter: ?u32 = null,
    record: ?AckBench.Record = null,

    /// `legacy`: the MAC sent the ACK, and no step made a record.
    fn notified(self: *const Exchange, legacy: bool) bool {
        if (legacy) return self.ack_sent;
        return if (self.record) |record| record.notified() else false;
    }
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
    const slot, const sequence = for (templates[0..loaded], 0..) |*template, slot| {
        if (rx.bytes.len != template.len) continue;
        const sequence = rx.bytes[ack.sequence_at(template)];
        if (sequence / per_slot != slot + 1) continue;
        var buffer: [protocol.max_frame_len]u8 = undefined;
        if (std.mem.eql(u8, template.write(&buffer, sequence), rx.bytes)) break .{ slot, sequence };
    } else return;
    const exchange = &exchanges[slot][sequence % per_slot];
    exchange.deliveries +|= 1;
    if (exchange.deliveries != 1) return;
    exchange.* = .{
        .deliveries = 1,
        .ack_sent = rx.ack_sent,
        .counter = if (rx.ack_security) |security| security.frame_counter else null,
        // The peer sends nothing else that gets an ACK during a plan, and a
        // step apart. So the last record is this frame's.
        .record = timed.device.bench_take_ack(),
    };
}

/// From the end of the SFD to the end of a frame: its PHR, `len` octets and FCS.
fn air_us(len: usize) u32 {
    return timed.air_after_sfd_us(len);
}

/// Preamble and SFD.
const shr_us = timed.shr_us;

/// Give the peer the frames of the next plans. False if the peer is lost.
fn load(s: *Session, requests: []const ack.Request) !bool {
    loaded = requests.len;
    for (requests, templates[0..loaded], 0..) |request, *template, slot| template.* = request.template(codec, @intCast(slot));
    return send_templates(s);
}

fn load_one(s: *Session, template: protocol.Template) !bool {
    loaded = 1;
    templates[0] = template;
    return send_templates(s);
}

fn send_templates(s: *Session) !bool {
    try s.radio.set_rx_on_when_idle(true);
    try s.listen();
    for (templates[0..loaded]) |*template| {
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

/// Start `plan`, whose first frame is reference 0 at `first_us`. Returns the
/// end of its SFD on this clock, or null if the peer is lost.
fn begin(s: *Session, plan: []const protocol.Step) !?u64 {
    exchanges = @splat(@splat(.{}));
    if (!try s.start_attempt(plan)) return null;
    _ = timed.device.bench_take_ack();
    const expected = s.epoch + first_us;
    return if (try s.anchor(0, expected)) |span| timed.middle_us(span) else expected;
}

const StreamLosses = [protocol.template_slots][per_slot]struct { data: bool, ack: bool };

fn run_stream(s: *Session, count: u8) !bool {
    return read_stream(s, count, null, null);
}

/// Every template `count` times, a step apart, and the peer's log. The peer
/// logs every ACK on air. False if it is lost.
fn read_stream(s: *Session, count: u8, losses: ?*StreamLosses, started: ?*bool) !bool {
    var plan: [1 + protocol.template_slots]protocol.Step = undefined;
    plan[0] = .{ .sequence = 0, .delay_us = first_us };
    for (plan[1..][0..loaded], 0..) |*step, slot| step.* = .{
        .sequence = sequence_of(slot, 0),
        .count = count,
        .delay_us = @intCast(first_us + (slot + 1) * timed.step_us),
        .spacing_us = @intCast(loaded * timed.step_us),
        .template = @intCast(slot),
        .ack = true,
    };
    const reference = try begin(s, plan[0 .. 1 + loaded]) orelse return false;
    if (started) |flag| flag.* = true;
    if (losses) |record| {
        const slack = timed.frame_slack_us;
        for (0..count) |index| for (0..loaded) |slot| {
            const frame = index * loaded + slot + 1;
            const sfd = reference + frame * timed.step_us;
            const end = sfd + air_us(templates[slot].len);
            try s.wait_until(sfd - timed.break_lead_us);
            const before_rx = timed.coex_losses();
            try s.wait_until(end - slack);
            const before_ack = timed.coex_losses();
            try s.wait_until(end + slack);
            var rx = timed.coex_losses().since(before_rx);
            try s.wait_until(end + @as(u32, @intCast(ack.Band.standard.most)) + shr_us + air_us(ack.max_ack_len) + slack);
            var own_ack = timed.coex_losses().since(before_ack);
            record[slot][index] = .{
                .data = rx.claim(@backingInt(portable.CoexLoss.data)),
                .ack = own_ack.claim(@backingInt(portable.CoexLoss.own_ack)),
            };
        };
    }
    try s.fetch_attempt();
    // Also of a log whose end is lost: what was read of it can be out of the band.
    if (connected) if (step_airtime) |reading| {
        for (exchanges[0..loaded], 0..) |*slot_exchanges, slot| {
            for (slot_exchanges[0..count], 0..) |*exchange, index| {
                const reply = seen(s, slot, index, true);
                // An ACK that is not in a partial log may be on the lost page.
                if (s.tally.lost == null or reply.turnaround_us != null) reading.add(reply);
                var first = exchange.ack_sent;
                for (s.log[0..s.logged]) |entry| {
                    if (entry.kind != .overheard or entry.sequence != sequence_of(slot, index)) continue;
                    if (!first) if (turnaround_of(s, slot, entry)) |us| reading.time(us);
                    first = false;
                }
            }
        }
    };
    return s.tally.lost == null;
}

/// What the driver reported of a request, and what the peer heard of its ACK.
fn seen(s: *const Session, slot: usize, index: usize, reached: bool) ack.Seen {
    const exchange = &exchanges[slot][index];
    const sequence = sequence_of(slot, index);
    const legacy = ack.is_legacy(&templates[slot]);
    const turnaround: ?i32 = if (s.find(.overheard, sequence)) |heard| turnaround_of(s, slot, heard) else null;
    return .{
        .deliveries = exchange.deliveries,
        .ack_sent = exchange.ack_sent,
        .notified = exchange.notified(legacy),
        .turnaround_us = turnaround,
        .acked = legacy and s.find(.acked, sequence) != null,
        .reached = reached,
    };
}

/// From the end of a request to the start of an ACK that the peer heard of it.
fn turnaround_of(s: *const Session, slot: usize, heard: protocol.Entry) ?i32 {
    const sent = s.find(.sent, heard.sequence) orelse
        (if (connected) s.find(.no_ack, heard.sequence) orelse s.find(.acked, heard.sequence) else null) orelse return null;
    return @intCast(@as(i64, heard.at_us) - sent.at_us - air_us(templates[slot].len) - shr_us);
}

var capture_buffer: [protocol.max_frame_len]u8 = undefined;

/// The ACK that the peer heard of a request, until the next call. Null if it
/// heard none or is lost. An ACK fits in one part.
fn fetch_ack(s: *Session, sequence: u8) !?[]const u8 {
    comptime std.debug.assert(ack.max_ack_len <= protocol.Capture.chunk);
    const index: u8 = for (s.log[0..s.logged], 0..) |entry, i| {
        if (entry.kind == .overheard and entry.sequence == sequence) break @intCast(i);
    } else return null;
    var commands: verdict.Unanswered = .{};
    for (0..60) |_| {
        s.part = null;
        if (try s.command(&.{ .fetch = .{ .token = s.plan.token, .index = index, .offset = 0 } }, &commands) == null) {
            bench.pause_ms(5);
            continue;
        }
        const deadline = s.now() + 50_000;
        while (s.now() < deadline) {
            try s.poll();
            const part = &(s.part orelse continue);
            if (part.token != s.plan.token or part.index != index or part.offset != 0) continue;
            @memcpy(capture_buffer[0..part.len], part.bytes[0..part.len]);
            return capture_buffer[0..part.len];
        }
    }
    try s.tally.lose(switch (commands.reason()) {
        error.NoPeer => error.NoPeerLog,
        error.NotSent => |err| err,
    });
    return null;
}

fn microseconds(ticks: ?i32) Us {
    return .{ .ticks = ticks orelse 0 };
}

fn raw_microseconds(ticks: u64) Us {
    return .{ .ticks = @intCast(ticks) };
}

// The octets.

/// Whether the MAC sends an ACK right from the odd address of the driver's PHR.
/// The same ACKs from a word-aligned address say whether a wrong one is the
/// address's fault.
noinline fn dma_odd(s: *Session, right: *bool) !void {
    const count = 8;
    const rounds = 2;
    const dma_levels = [_]u3{ 0, 5, 3 };
    var requests: [dma_levels.len]ack.Request = undefined;
    for (&requests, dma_levels) |*request, level| request.* = .{ .kind = .short, .level = level };
    var odd_failed = false;
    if (!try load(s, &requests)) {
        return s.tally.end_case();
    }
    defer timed.device.bench_align_ack(false);
    for ([_]bool{ false, true }) |aligned| {
        timed.device.bench_align_ack(aligned);
        var copies: [dma_levels.len]ack.Copies = @splat(.{ .planned = count * rounds });
        var deliveries: [dma_levels.len]ack.Deliveries = @splat(.{});
        for (0..rounds) |_| {
            const complete = try run_stream(s, count);
            if (!shared and !complete) break;
            for (&copies, &deliveries, 0..) |*copy, *delivered, slot| for (exchanges[slot][0..count], 0..) |*exchange, i| {
                const sequence = sequence_of(slot, i);
                delivered.add(exchange.deliveries, s.find(.overheard, sequence) != null or
                    (shared and s.find(.acked, sequence) != null));
                if (exchange.deliveries == 0) continue;
                if (!exchange.ack_sent) {
                    copy.unsent += 1;
                    continue;
                }
                // An incomplete page list can still prove a delivery fault.
                // Captured bytes require another exchange with the peer.
                if (shared and s.tally.lost != null) continue;
                const heard = try fetch_ack(s, sequence) orelse continue;
                var request: [protocol.max_frame_len]u8 = undefined;
                var expected: [ack.max_ack_len]u8 = undefined;
                const same = if (ack.expected_ack(codec, &expected, templates[slot].write(&request, sequence_of(slot, i)), &.{ .counter = exchange.counter }, &key)) |bytes|
                    std.mem.eql(u8, bytes, heard)
                else
                    false;
                if (same) {
                    copy.right += 1;
                    continue;
                }
                copy.wrong += 1;
                timed.print("RESULT {s} ack_dma level={d} aligned={} heard={x}", .{ root.suite, dma_levels[slot], aligned, heard });
            };
            if (s.tally.lost != null) break;
        }
        for (copies, deliveries, dma_levels) |copy, delivered, level| {
            var name: [32]u8 = undefined;
            const judged = delivered.limit(copy.verdict_of());
            s.judge(level_name(&name, if (aligned) "ack_dma_aligned" else "ack_dma_odd", level), judged, "right={d}/{d} wrong={d} unsent={d} undelivered={d} repeated={d}", .{
                copy.right, copy.planned, copy.wrong, copy.unsent, delivered.undelivered, delivered.repeated,
            });
            if (!aligned and judged == .fail) odd_failed = true;
        }
        if (s.tally.lost != null) break;
    }
    right.* = !odd_failed;
    try s.tally.end_case();
    if (odd_failed) timed.print("RESULT {s} ack_dma_odd failed, nothing else was read: right from an aligned address means that the driver needs its fallback layout", .{root.suite});
}

fn level_name(buffer: *[32]u8, group: []const u8, level: u3) []const u8 {
    return std.fmt.bufPrint(buffer, "{s}_l{d}", .{ group, level }) catch unreachable;
}

// The time of the step.

const table_peer: Radio.Peer = .{ .short = 0x100 + table_len - 1, .extended = ack.table_peer };

/// Fill the tables that the driver searches for the sender of a request, with
/// `ack.table_peer` last.
fn fill_tables(s: *Session) !void {
    try s.radio.set_src_match_enabled(true);
    for (0..table_len) |i| {
        var address = ack.table_peer;
        if (i != table_len - 1) address[7] = @intCast(0x10 + i);
        const peer: Radio.Peer = .{ .short = @intCast(0x100 + i), .extended = address };
        try s.radio.add_src_match(.{ .extended = address });
        try s.radio.set_ack_probing(peer, .{ .lqi = true, .link_margin = true, .rssi = false });
    }
    try s.radio.set_csl(csl);
    try s.radio.set_csl_sample_time(s.now() + 1_000_000);
    matched = true;
}

const csl: Radio.Csl = .{ .period = 3_000, .peer = table_peer };

/// Whether the source-match table is full, with `ack.table_peer` last.
var matched = false;

/// Take that entry out, or put it back in its place.
fn change_match(s: *Session) !void {
    const address: Radio.Address = .{ .extended = ack.table_peer };
    if (matched) try s.radio.remove_src_match(address) else try s.radio.add_src_match(address);
    matched = !matched;
}

fn restore_match(s: *Session) !void {
    while (!matched) {
        try s.poll();
        try may_be_busy(change_match(s));
    }
}

/// Of the driver's source-match and probing tables.
const table_len = 16;

fn step_times(s: *Session, load_name: []const u8) !void {
    for (ack.levels) |level| {
        var name: [32]u8 = undefined;
        const case = level_name(&name, "ack_time", level);
        if (connected and std.mem.eql(u8, load_name, "connected")) {
            try contain(s, case, step_time_with_airtime(s, level));
        } else {
            try contain(s, case, step_time(s, level, load_name));
        }
    }
}

/// From the service sample to the notify at one security level. `load_name`:
/// what the partner does.
noinline fn step_time(s: *Session, level: u3, load_name: []const u8) !void {
    const Mark = @typeInfo(@TypeOf(AckBench.Record.at)).@"fn".param_types[1].?;
    const marks = comptime std.enums.values(Mark);
    const count = 8;
    const rounds = 3;
    const kinds = comptime std.enums.values(ack.Request.Kind);
    var requests: [kinds.len]ack.Request = undefined;
    for (&requests, kinds) |*request, kind| request.* = .{ .kind = kind, .level = level };
    const planned = rounds * count * kinds.len;
    var times: [kinds.len]verdict.Budget = @splat(.{ .limit = step_limit_us * ticks_per_us });
    var all: verdict.Budget = times[0];
    var stages: [marks.len]i32 = @splat(0);
    var withheld: u32 = 0;
    var oldest: ?AckBench.Record = null;
    var unsent: u32 = 0;
    var samples: [kinds.len]verdict.Replacement = @splat(.{ .wanted = rounds * count });
    var wrong: u32 = 0;
    if (try load(s, &requests)) for (0..rounds * (if (shared) verdict.Replacement.attempt_factor else 1)) |_| {
        var losses: StreamLosses = undefined;
        if (shared and !more_ack_readings(&samples)) break;
        var started = false;
        const complete = try read_stream(s, count, if (shared) &losses else null, &started);
        if (!started or (!shared and !complete)) break;
        for (&times, 0..) |*time, slot| for (exchanges[slot][0..count], 0..) |*exchange, index| {
            if (shared) {
                const seq = sequence_of(slot, index);
                const reading: verdict.AckSample = .{
                    .deliveries = exchange.deliveries,
                    .peer_sent = s.find(.sent, seq) != null or s.find(.no_ack, seq) != null,
                    .peer_failed = s.find(.send_failed, seq) != null,
                    .peer_heard_ack = s.find(.acked, seq) != null or s.find(.overheard, seq) != null,
                    .dut_sent_ack = exchange.ack_sent,
                    .notified = if (exchange.record) |record| record.notified() else null,
                    .data_break = losses[slot][index].data,
                    .ack_break = losses[slot][index].ack,
                };
                const sample = reading.classify(complete);
                samples[slot].record(sample);
                if (sample == .unexplained or sample == .contradiction)
                    std.log.info("LOST {s} level={d} partner={s} slot={d} index={d} sample={t} deliveries={d} sent={} peer_heard={} dut_sent={} notified={?} data_break={} ack_break={}", .{
                        root.suite, level, load_name, slot, index, sample, reading.deliveries, reading.peer_sent, reading.peer_heard_ack, reading.dut_sent_ack, reading.notified, reading.data_break, reading.ack_break,
                    });
                wrong += @intFromBool(exchange.deliveries > 1);
            }
            if (exchange.deliveries == 0) continue;
            const record = &(exchange.record orelse continue);
            unsent += @intFromBool(!exchange.ack_sent);
            for (&stages, marks) |*slowest, mark| if (record.stage(mark)) |cycles| {
                slowest.* = @max(slowest.*, verdict.cycles_to_ticks_up(0, cycles, timed.cycles_per_us));
            };
            const notified = record.at(.notified) orelse {
                withheld += 1;
                if (oldest == null or oldest.?.age < record.age) oldest = record.*;
                continue;
            };
            const total = verdict.cycles_to_ticks_up(record.sample, notified, timed.cycles_per_us);
            time.add(total);
            all.add(total);
        };
        if (!complete) {
            if (shared and more_ack_readings(&samples)) s.tally.replace_incomplete_log();
            if (s.tally.lost != null) break;
        }
    };
    timed.print("RESULT {s} ack_step level={d} partner={s} short_max={f} costly_max={f} admitted_max={f} parsed_max={f} built_max={f} sealed_max={f} notified_max={f}", .{
        root.suite,                    level,                         load_name,
        microseconds(worst(times[0])), microseconds(worst(times[1])), microseconds(stages[0]),
        microseconds(stages[1]),       microseconds(stages[2]),       microseconds(stages[3]),
        microseconds(stages[4]),
    });
    if (oldest) |record| timed.print("RESULT {s} withheld level={d} partner={s} point={t} carried={} dated={f} age={f} limit_us={d}", .{ root.suite, level, load_name, record.point, record.carried, raw_microseconds(record.dated), raw_microseconds(record.age), portable.ack_budget_us });
    var name: [32]u8 = undefined;
    const judged = if (withheld != 0 or wrong != 0 or (!shared and unsent != 0))
        .fail
    else if (shared)
        s.tally.finish_ack_samples(&samples, ack.within(&all, all.count))
    else
        ack.within(&all, planned);
    const group = if (connected and std.mem.eql(u8, load_name, "connected"))
        "ack_time_connected"
    else if (std.mem.eql(u8, load_name, "active"))
        "ack_time_active"
    else
        "ack_time";
    s.judge(level_name(&name, group, level), judged, "measured={d}/{d} withheld={d} unsent={d} notify_max={f} with_margin={f} limit_us={d}" ++
        (if (shared) " attempts={d} short_readings={d}/{d} costly_readings={d}/{d} taken={d} unexplained={d}+{d} contradictions={d} wrong={d}" else ""), .{
        all.count, planned, withheld, unsent, microseconds(worst(all)), microseconds(if (all.worst) |reading| reading.judged else null), step_limit_us,
    } ++ (if (shared) .{ samples[0].attempts + samples[1].attempts, samples[0].readings, samples[0].wanted, samples[1].readings, samples[1].wanted, samples[0].taken + samples[1].taken, samples[0].unexplained, samples[1].unexplained, samples[0].contradictions + samples[1].contradictions, wrong } else .{}));
    try s.tally.end_case();
}

fn more_ack_readings(samples: []const verdict.Replacement) bool {
    for (samples) |kind| if (kind.more()) return true;
    return false;
}

// The suite task owns the accumulator while the connected level runs.
var step_airtime: ?*ack.Airtime = null;

fn step_time_with_airtime(s: *Session, level: u3) !void {
    var airtime: ack.Airtime = .{ .band = band };
    step_airtime = &airtime;
    defer step_airtime = null;
    const result = step_time(s, level, "connected");
    // A level that ended early has not heard all of its ACKs.
    const judged = if (result) |_| airtime.result() else |_| airtime.result().demoted();
    s.judge("ack_airtime_connected", judged, "level={d} sent={d} heard={d} required={d} unheard={d}/{d} outside={d} turnaround_min={f} turnaround_max={f} limit_min_us={d} limit_max_us={d}", .{
        level,                                   airtime.sent,                            airtime.heard,      ack.Airtime.least, airtime.sent - airtime.heard, airtime.sent, airtime.outside,
        Us{ .ticks = airtime.turnaround.min() }, Us{ .ticks = airtime.turnaround.max() }, airtime.band.least, airtime.band.most,
    });
    return result;
}

fn worst(budget: verdict.Budget) ?i32 {
    return if (budget.worst) |reading| reading.measured else null;
}

// The places of the END.

/// The request of the places and of the gaps: the seal of level 3 takes the
/// CPU the longest.
const place_request: ack.Request = .{ .kind = .short, .level = 3 };

/// One request of a place, on this clock.
const Arrival = struct {
    /// Of all requests of the place.
    index: usize,
    /// End of the SFD.
    sfd: u64,
    /// End of the frame.
    end: u64,

    /// Start of the preamble.
    fn start(self: Arrival) u64 {
        return self.sfd - shr_us;
    }
};

const Place = struct {
    name: []const u8,
    expected: ack.Answers.Expected,
    /// Hold ahead of the first later sample here until the END is in it. Empty
    /// where the END needs no help.
    points: AckBench.Points = .empty,
    /// How long before the END, or before the preamble for `whole_frame`, the
    /// hold may begin.
    lead_us: u32 = lead.hold,
    whole_frame: bool = true,
    /// What the hold gives a time ahead of that.
    first: ?*const fn (at: Arrival) AckBench.Hold.First = null,
    second: ?*const fn (at: Arrival) AckBench.Hold.First = null,
    third: ?*const fn (at: Arrival) AckBench.Hold.First = null,
    /// Requests of one plan and their distance, `rounds` plans, and how many of
    /// all have to be reached for a verdict. Up to `extra_rounds` times as many
    /// plans more follow while too few are.
    count: u8 = 5,
    spacing_us: u32 = 20_000,
    rounds: u8 = 2,
    least: u32 = 8,
    /// Reference frames of the peer before the only request.
    before: ?protocol.Step = null,
    /// `lead.foreign` before each request the peer sends a frame to another
    /// station.
    foreign: bool = false,
    /// Idle RX is off, and the driver sleeps between the requests.
    asleep: bool = false,
    run: *const fn (s: *Session, at: Arrival) anyerror!bool,
    /// Whether a step without a hold ran where the place wants it.
    reached: ?*const fn (record: *const AckBench.Record) bool = null,
    /// From the sample before the hold to the END, in us, where it matters.
    gap_us: [2]u32 = .{ 0, std.math.maxInt(u32) },
    /// From there to the sample that found the END, at most, where it matters.
    carried_us: ?u32 = null,
    /// The driver is Busy before it takes a sample, so there is no such place.
    not_with: ?Recorded = null,

    const extra_rounds = 2;
};

const guards = AckBench.guards;

const common_places = [_]Place{
    .{ .name = "idle", .expected = .sent, .run = wait_only },
    .{ .name = "window", .expected = .sent, .asleep = true, .run = open_window },
    .{ .name = "backoff", .expected = .sent, .least = 3, .run = back_off, .reached = in_backoff },
    .{ .name = "queued_outside", .expected = .sent, .run = queue_outside },
    .{ .name = "queued_inside", .expected = .withheld, .run = queue_inside },
    // From here on the END falls between two samples of one service. A guard
    // that asks for a quiet receiver leaves a frame that has begun alone, so
    // the hold lasts for the whole frame.
    // The guard of the TX's own call would use the hold up.
    .{ .name = "slot_guard", .expected = .either, .points = .initOne(.slot), .lead_us = lead.slot_submit, .least = 3, .run = slot_before },
    .{ .name = "exhausted_guard", .expected = .either, .points = .initOne(.exhausted), .lead_us = lead.exhausted_submit, .least = 3, .foreign = true, .run = exhaust, .first = foreign_heard, .second = next_foreign_heard, .third = foreign_over },
    .{ .name = "response_guard", .expected = .either, .points = guards, .lead_us = 600, .count = 1, .spacing_us = 130_000, .rounds = 8, .least = 4, .asleep = true, .run = expire_response },
    .{ .name = "settings_guard", .expected = .either, .points = guards, .run = renew_settings },
    .{ .name = "window_close", .expected = .either, .points = guards, .lead_us = 600, .asleep = true, .run = close_window },
    .{ .name = "window_successor", .expected = .either, .points = guards, .lead_us = 600, .asleep = true, .run = succeed_window },
    .{ .name = "window_overdue", .expected = .either, .points = guards, .lead_us = 600, .asleep = true, .run = overdue_window },
    .{ .name = "sleep_guard", .expected = .either, .points = guards, .run = sleep_early },
    .{ .name = "sleep_guard_late", .expected = .either, .points = guards, .whole_frame = false, .run = sleep_late },
    .{ .name = "disable_guard", .expected = .either, .points = guards, .run = disable_early },
    .{ .name = "disable_guard_late", .expected = .either, .points = guards, .whole_frame = false, .run = disable_late },
    .{ .name = "channel_guard", .expected = .either, .points = guards, .run = change_channel_early },
    .{ .name = "channel_guard_late", .expected = .either, .points = guards, .whole_frame = false, .least = 0, .run = change_channel_late },
    .{ .name = "tx_guard", .expected = .either, .points = guards, .run = send_early },
    .{ .name = "decision", .expected = .either, .points = .initOne(.decision), .lead_us = lead.quiet_hold, .whole_frame = false, .run = decide, .first = answered },
    .{ .name = "rx_rearmed", .expected = .either, .points = .initOne(.again), .count = 1, .spacing_us = 120_000, .rounds = 6, .least = 4, .before = .{ .sequence = 2, .count = fillers, .delay_us = 10_000, .spacing_us = 4_500 }, .run = rearm },
};

const park_places = [_]Place{
    .{ .name = "park_turn", .expected = .either, .points = .initOne(.park_turn), .whole_frame = false, .least = 3, .run = park_early },
    .{ .name = "park_guard", .expected = .either, .points = .initOne(.park_guard), .run = park_before },
    .{ .name = "park_wait", .expected = .sent, .run = park_waiting, .reached = in_park },
};

/// More than the driver has RX buffers.
const fillers = 22;

var band: ack.Band = .standard;

fn places(s: *Session) !void {
    band = .standard;
    if (!try load_places(s)) return;
    for (&common_places) |*place| try run_place(s, place, "");
    if (shared) for (&park_places) |*place| try run_place(s, place, "");
}

/// Of the frame that the exhausted backoff hears.
const foreign_slot = 1;

/// Give the peer the frames of the places. False if they have to be left out.
fn load_places(s: *Session) !bool {
    templates[0] = place_request.template(codec, 0);
    templates[foreign_slot] = ack.foreign_frame(foreign_slot);
    loaded = 2;
    return load_case(s, "ack_place", send_templates(s));
}

/// `case`: whether the peer has the frames.
fn load_case(s: *Session, name: []const u8, case: anyerror!bool) !bool {
    const there = case catch |err| {
        try contain(s, name, err);
        return false;
    };
    if (!there) try contain(s, name, s.tally.end_case());
    return there;
}

/// The driver's times in the plans of the last place.
var readings: AckBench.Readings = .{};

/// What the driver has recorded of windows and timed TX when a request arrives.
const Recorded = enum {
    nothing,
    pending_window,
    open_window,
    queued_tx,
    /// A window whose deadline falls due just after the END.
    due_window,

    /// Of the place's name.
    fn prefix(comptime self: Recorded) []const u8 {
        return switch (self) {
            .nothing => "",
            .pending_window => "pending_",
            .open_window => "open_",
            .queued_tx => "queued_",
            .due_window => "due_",
        };
    }

    /// Before the request, and to end after its ACK.
    fn prepare(self: Recorded, s: *Session, at: Arrival) !void {
        if (self == .nothing) return;
        try s.wait_until(at.start() - 2_500);
        switch (self) {
            .nothing => unreachable,
            .pending_window => try s.radio.receive_at(timed.channel, at.end + 4_000, 500),
            .open_window => {
                const start = at.start() - 1_500;
                try s.radio.receive_at(timed.channel, start, @intCast(at.end + 2_000 - start));
            },
            .queued_tx => if (!try send_once(s, &launch(null, behind(at)))) return error.TxNotQueued,
            .due_window => try s.radio.receive_at(timed.channel, at.end + 30 + portable.window_open_lead_us, 500),
        }
    }
};
var recorded: Recorded = .nothing;

/// From an END to the SFD of a TX behind its ACK.
const launch_least_us = portable.own_ack_air_us + portable.timed_stage_lead_us + portable.timed_launch_offset_us(false);

/// The SFD of a timed TX that lets the request have its ACK.
fn behind(at: Arrival) u64 {
    return lead.launch(at.end, launch_least_us);
}

fn run_place(s: *Session, place: *const Place, prefix: []const u8) !void {
    if (place.not_with == recorded) return;
    readings = .{};
    var name: [64]u8 = undefined;
    try contain(s, std.fmt.bufPrint(&name, "ack_place_{s}{s}", .{ prefix, place.name }) catch unreachable, requests_at(s, place, prefix));
}

noinline fn requests_at(s: *Session, place: *const Place, prefix: []const u8) !void {
    var answers: ack.Answers = .{ .expected = place.expected, .band = band, .shared = shared };
    // A window only opens where nothing else listens.
    const asleep = place.asleep or recorded == .open_window;
    var slowest_hold: u64 = 0;
    var round: usize = 0;
    // A random backoff, for one, decides whether a request meets its place.
    while (round < place.rounds or (answers.reached < place.least and round < (1 + Place.extra_rounds) * @as(usize, place.rounds))) : (round += 1) {
        var reached: [per_slot]bool = @splat(false);
        var plan: [2 + lead.foreign.len]protocol.Step = undefined;
        var steps: usize = 2;
        plan[0] = .{ .sequence = 0, .delay_us = first_us };
        plan[1] = .{ .sequence = sequence_of(0, 0), .count = place.count, .delay_us = first_us + place.spacing_us, .spacing_us = place.spacing_us, .template = 0, .ack = !ack.is_legacy(&templates[0]) };
        if (place.before) |step| {
            plan[steps] = step;
            plan[steps].delay_us += first_us;
            steps += 1;
        }
        if (place.foreign) for (lead.foreign, 0..) |ahead_us, i| {
            plan[steps] = .{ .sequence = sequence_of(foreign_slot, i * place.count), .count = place.count, .delay_us = first_us + place.spacing_us - ahead_us - shr_us, .spacing_us = place.spacing_us, .template = foreign_slot };
            steps += 1;
        };
        const start = try begin(s, plan[0..steps]) orelse break;
        _ = timed.device.bench_take_ack_readings();
        if (asleep) {
            try s.radio.set_rx_on_when_idle(false);
            try s.radio.sleep();
        }
        for (0..place.count) |i| {
            const sfd = start + (i + 1) * place.spacing_us;
            const at: Arrival = .{ .index = round * place.count + i, .sfd = sfd, .end = sfd + air_us(templates[0].len) };
            timed.device.bench_place_end(if (place.points.count() == 0) null else .{
                .points = place.points,
                .from_us = (if (place.whole_frame) at.start() else at.end) - place.lead_us,
                .until_us = at.end + 30,
                .first = if (place.first) |first| first(at) else null,
                .second = if (place.second) |second| second(at) else null,
                .third = if (place.third) |third| third(at) else null,
            });
            try recorded.prepare(s, at);
            const provoked = try place.run(s, at);
            // The ACK of a short frame ends within 2 ms.
            try s.wait_until(at.end + 2_500);
            const placed = timed.device.bench_take_placed();
            timed.device.bench_place_end(null);
            reached[i] = provoked and if (placed) |hold| hold.found and hold.gap >= @as(u64, place.gap_us[0]) * ticks_per_us and hold.gap <= @as(u64, place.gap_us[1]) * ticks_per_us else place.points.count() == 0;
            if (placed) |hold| if (hold.found) {
                slowest_hold = @max(slowest_hold, hold.gap);
            };
            try settle(s, asleep);
        }
        readings.merge(&timed.device.bench_take_ack_readings());
        try s.fetch_attempt();
        if (!shared and s.tally.lost != null) break;
        for (exchanges[0][0..place.count], reached[0..place.count], 0..) |*exchange, there, i| {
            var right = true;
            if (place.reached) |in_place| right = if (exchange.record) |*record| in_place(record) else false;
            if (place.carried_us) |limit_us| right = right and if (exchange.record) |*record| record.carried_within(limit_us) else false;
            answers.add(seen(s, 0, i, there and right));
        }
        if (s.tally.lost != null) break;
    }
    var points = place.points.iterator();
    while (points.next()) |point| {
        const stretch = readings.stretch(point);
        if (stretch.count != 0) timed.print("RESULT {s} ack_place {s}{s} point={s} samples={d} own_gap_max={f}", .{ root.suite, prefix, place.name, @tagName(point), stretch.count, raw_microseconds(stretch.time) });
    }
    var name: [64]u8 = undefined;
    s.judge(std.fmt.bufPrint(&name, "ack_place_{s}{s}", .{ prefix, place.name }) catch unreachable, answers.verdict_of(place.least), "reached={d}/{d} sent={d} heard={d} withheld={d} dropped={d} cut={d} unexpected={d} stray={d} misdelivered={d} held_gap_max={f} turnaround_min={f} turnaround_max={f}", .{
        answers.reached,                         place.count * @max(round, place.rounds),
        answers.sent,                            answers.heard,
        answers.withheld,                        answers.dropped,
        answers.cut,                             answers.unexpected,
        answers.stray,                           answers.misdelivered,
        raw_microseconds(slowest_hold),          Us{ .ticks = answers.turnaround.min() },
        Us{ .ticks = answers.turnaround.max() },
    });
    // The ACKs in idle RX show how closely the peer reads a turnaround.
    if (place == &common_places[0] and answers.heard != 0 and answers.stray == 0) band = .around(answers.turnaround);
    try s.tally.end_case();
}

/// Leave the radio as the next request of the place expects it.
fn settle(s: *Session, asleep: bool) !void {
    if (s.radio.state() == .disabled) try s.radio.enable();
    if (sending) {
        const deadline = s.now() + 12_000;
        while (s.tx == null and s.now() < deadline) try s.poll();
        if (s.tx == null) return error.NoTxDone;
        sending = false;
    }
    if (asleep) return s.radio.sleep();
    try s.radio.set_rx_on_when_idle(true);
    try s.listen();
}

/// A TX of the place has not ended.
var sending = false;

/// Submit once. False if the driver is busy.
fn send_once(s: *Session, request: *const Radio.TxRequest) !bool {
    s.tx = null;
    s.radio.transmit(request) catch |err| return if (err == error.Busy) false else err;
    sending = true;
    return true;
}

/// A broadcast frame of this board, which nobody answers.
fn launch(csma_backoffs: ?u8, tx_at_us: ?u64) Radio.TxRequest {
    const bytes = comptime protocol.encode_launch(timed.launch_base);
    return .{ .bytes = &bytes, .channel = timed.channel, .csma_ca = csma_backoffs != null, .max_csma_backoffs = csma_backoffs orelse 0, .max_frame_retries = 0, .tx_at_us = tx_at_us };
}

/// A frame of the greatest length at security level 3, whose MIC the CPU makes.
const sealed_frame = frame: {
    var bytes: [protocol.max_frame_len]u8 = @splat(0xda);
    bytes[0..15].* = .{ 0x49, 0xa8, timed.launch_base, @truncate(protocol.pan), protocol.pan >> 8, 0xff, 0xff, protocol.dut, 0, 0x0b, 0, 0, 0, 0, 1 };
    break :frame bytes;
};

/// A TX of `sealed_frame`. The search for the counter of an earlier one makes
/// it the slowest to admit.
fn launch_sealed(csma_backoffs: ?u8, tx_at_us: ?u64) Radio.TxRequest {
    var request = launch(csma_backoffs, tx_at_us);
    request.bytes = &sealed_frame;
    request.security = .keep_counter;
    return request;
}

/// Wait without a call to the driver.
fn spin_until(s: *Session, at_us: u64) void {
    while (s.now() < at_us) {}
}

/// Whether a call that may refuse work during a frame was accepted or Busy.
fn may_be_busy(result: Radio.Error!void) !void {
    result catch |err| if (err != error.Busy) return err;
}

fn wait_only(_: *Session, _: Arrival) !bool {
    return true;
}

fn open_window(s: *Session, at: Arrival) !bool {
    try s.wait_until(at.start() - 4_000);
    try s.radio.receive_at(timed.channel, at.start() - 2_000, 6_000);
    return true;
}

fn in_backoff(record: *const AckBench.Record) bool {
    return record.backoff;
}

fn back_off(s: *Session, at: Arrival) !bool {
    try s.wait_until(at.start() - lead.submit);
    return send_once(s, &launch(4, null));
}

/// The SFD of a timed TX whose far stage leaves the ACK `spare_us`.
fn queue(s: *Session, at: Arrival, spare_us: i32) !bool {
    try s.wait_until(at.start() - 1_500);
    return send_once(s, &launch(null, @intCast(@as(i64, @intCast(at.end + launch_least_us)) + spare_us)));
}

fn queue_outside(s: *Session, at: Arrival) !bool {
    return queue(s, at, 200);
}

fn queue_inside(s: *Session, at: Arrival) !bool {
    return queue(s, at, -100);
}

fn slot_before(s: *Session, at: Arrival) !bool {
    try s.wait_until(at.start() - lead.slot_submit);
    return send_once(s, &launch(4, null));
}

/// Both slots of a TX that may back off once more fall into a frame to another
/// station. (Without a backoff the MAC would assess the channel at once, and the
/// driver would have no slot.) The filter's reject of the second frame gives the
/// receiver back. Its sample waits for the end of that frame, and the guard of
/// the exhausted backoff follows with the request still ahead.
fn exhaust(s: *Session, at: Arrival) !bool {
    try s.wait_until(at.start() - lead.exhausted_submit);
    return send_once(s, &launch(1, null));
}

fn foreign_heard(at: Arrival) AckBench.Hold.First {
    return .{ .point = .slot, .until_us = at.start() - lead.foreign[0] + lead.foreign_seen };
}

fn next_foreign_heard(at: Arrival) AckBench.Hold.First {
    return .{ .point = .slot, .until_us = at.start() - lead.foreign[1] + lead.foreign_seen };
}

fn foreign_over(at: Arrival) AckBench.Hold.First {
    return .{ .point = .service, .until_us = at.start() - lead.foreign_over };
}

/// A data request whose ACK says that a frame is pending opens a response
/// window. It expires just before the preamble.
fn expire_response(s: *Session, at: Arrival) !bool {
    const poll_frame = [_]u8{ 0x63, 0x88, @intCast(at.index), @truncate(protocol.pan), protocol.pan >> 8, protocol.peer, 0, protocol.dut, 0, 4 };
    // The frame, a turnaround, the ACK and its service.
    const exchange_us = comptime air_us(poll_frame.len) + 192 + shr_us + air_us(3) + 30;
    const expiry = at.start() - 100;
    try s.wait_until(expiry - response_window_us - exchange_us - 4_000);
    if (!try send_once(s, &.{ .bytes = &poll_frame, .channel = timed.channel, .csma_ca = false, .max_frame_retries = 0, .tx_at_us = expiry - response_window_us - exchange_us })) return false;
    const deadline = expiry - 50_000;
    while (s.tx == null and s.now() < deadline) try s.poll();
    const tx = s.tx orelse return error.NoTxDone;
    sending = false;
    return tx.status == .acked;
}

/// Of the driver, from the service of the ACK.
const response_window_us = 100_000;

fn renew_settings(s: *Session, at: Arrival) !bool {
    spin_until(s, at.start() - 150);
    s.radio.set_short_address(protocol.dut);
    return true;
}

/// A window that ends shortly before the preamble.
fn close_window(s: *Session, at: Arrival) !bool {
    try s.wait_until(at.start() - lead.window_call);
    try s.radio.receive_at(timed.channel, at.start() - lead.window_start, lead.window_start - lead.window_end);
    return true;
}

fn succeed_window(s: *Session, at: Arrival) !bool {
    _ = try close_window(s, at);
    try s.wait_until(at.start() - lead.successor_call);
    try s.radio.receive_at(protocol.second_channel, at.start() - lead.window_end, 2_000);
    return true;
}

/// The window's end and the next one's start pass while the interrupt is
/// masked. The call for the next one finds both.
fn overdue_window(s: *Session, at: Arrival) !bool {
    _ = try close_window(s, at);
    const end = at.start() - lead.window_end;
    try s.wait_until(end - 60);
    const cs = microzig.interrupt.enter_critical_section();
    defer cs.leave();
    spin_until(s, end + 20);
    try s.radio.receive_at(protocol.second_channel, end + 5, 2_000);
    return true;
}

fn sleep_early(s: *Session, at: Arrival) !bool {
    spin_until(s, at.start() - 150);
    try s.radio.sleep();
    return true;
}

fn sleep_late(s: *Session, at: Arrival) !bool {
    spin_until(s, at.end - lead.late_call);
    try s.radio.sleep();
    return true;
}

fn disable_early(s: *Session, at: Arrival) !bool {
    spin_until(s, at.start() - 150);
    try may_be_busy(s.radio.disable());
    return true;
}

fn disable_late(s: *Session, at: Arrival) !bool {
    spin_until(s, at.end - lead.late_call);
    try may_be_busy(s.radio.disable());
    return true;
}

fn change_channel_early(s: *Session, at: Arrival) !bool {
    return change_channel(s, at.start() - 150);
}

fn change_channel_late(s: *Session, at: Arrival) !bool {
    return change_channel(s, at.end - lead.late_call);
}

fn decide(s: *Session, at: Arrival) !bool {
    return change_channel(s, at.end - lead.quiet_call);
}

/// Soon enough before the END for an ACK on time.
fn answered(at: Arrival) AckBench.Hold.First {
    return .{ .point = .service, .until_us = at.end - lead.answered_sample(at.index) };
}

fn change_channel(s: *Session, at_us: u64) !bool {
    spin_until(s, at_us);
    try may_be_busy(s.radio.receive(protocol.second_channel));
    return true;
}

fn send_early(s: *Session, at: Arrival) !bool {
    spin_until(s, at.start() - 150);
    _ = try send_once(s, &launch(null, null));
    return true;
}

/// Reference frames fill every RX buffer, so RX stops. The first `poll` after
/// them frees one and arms RX again.
fn rearm(s: *Session, at: Arrival) !bool {
    spin_until(s, at.start() - 200);
    try s.poll();
    return true;
}

fn park(s: *Session, at_us: u64) !bool {
    spin_until(s, at_us);
    timed.device.bench_park() catch return false;
    return true;
}

fn park_early(s: *Session, at: Arrival) !bool {
    return park(s, at.end - 120);
}

fn park_before(s: *Session, at: Arrival) !bool {
    return park(s, at.start() - 150);
}

/// The park waits for the frame, whose END comes late in the wait.
fn park_waiting(s: *Session, at: Arrival) !bool {
    return park(s, at.end - 600);
}

fn in_park(record: *const AckBench.Record) bool {
    return record.point == .park_turn;
}

// The limit.

/// An ACK that is ready just inside the limit is sent, and is on time. One that
/// is ready just past it stays off the air: its frame is delivered without an
/// ACK, with the counter that it spent. Then the next requests get theirs.
noinline fn late_ack(s: *Session) !void {
    const count = 8;
    // An ACK that the CPU seals and one that the engine does.
    const seal_levels = [_]u3{ 1, 5 };
    const Case = struct { name: []const u8, age_us: ?u16, expected: ack.Answers.Expected };
    const cases = [_]Case{
        .{ .name = "late_ack_inside", .age_us = portable.ack_budget_us - 4, .expected = .sent },
        .{ .name = "late_ack_withheld", .age_us = portable.ack_budget_us + 1, .expected = .withheld },
        .{ .name = "late_ack_after", .age_us = null, .expected = .sent },
    };
    var requests: [seal_levels.len]ack.Request = undefined;
    for (&requests, seal_levels) |*request, level| request.* = .{ .kind = .short, .level = level };
    if (!try load(s, &requests)) return s.tally.end_case();
    defer timed.device.bench_hold_ack(null);
    for (cases) |case| {
        var answers: [seal_levels.len]ack.Answers = @splat(.{ .expected = case.expected, .band = band, .shared = shared });
        var uncounted: [seal_levels.len]u32 = @splat(0);
        timed.device.bench_hold_ack(case.age_us);
        const complete = try run_stream(s, count);
        if (complete or shared) for (&answers, &uncounted, 0..) |*answer, *missing, slot| for (exchanges[slot][0..count], 0..) |*exchange, i| {
            answer.add(seen(s, slot, i, true));
            missing.* += @intFromBool(exchange.deliveries != 0 and exchange.counter == null);
        };
        timed.device.bench_hold_ack(null);
        for (answers, uncounted, seal_levels) |answer, missing, level| {
            var name: [32]u8 = undefined;
            const judged: verdict.Verdict = if (missing != 0) .fail else answer.verdict_of(count - 1);
            s.judge(level_name(&name, case.name, level), judged, "reached={d}/{d} sent={d} heard={d} withheld={d} cut={d} unexpected={d} stray={d} misdelivered={d} without_counter={d} age_us={?d}", .{
                answer.reached, count, answer.sent, answer.heard, answer.withheld, answer.cut, answer.unexpected, answer.stray, answer.misdelivered, missing, case.age_us,
            });
        }
        if (s.tally.lost != null) break;
    }
    try s.tally.end_case();
}

// The driver's own times between samples, and after the last.

/// proposal 17, "The STOP after an ACK".
const sample_limit_us = 64;
const sample_allowance_us = 8;
const tail_limit_us = 96;

const Call = enum { poll, receive, short_address, source_match, receive_at, transmit_at, sleep, disable };

/// Call the driver once. A `poll` returns its event. What the call records
/// comes after the longest ACK of the request `at`.
fn make(s: *Session, call: Call, at: Arrival) !?Radio.Event {
    switch (call) {
        .poll => return bench.poll_with_fault_log(s.radio),
        .receive => try may_be_busy(s.radio.receive(protocol.second_channel)),
        .short_address => s.radio.set_short_address(protocol.dut),
        .source_match => try may_be_busy(change_match(s)),
        .receive_at => try may_be_busy(s.radio.receive_at(timed.channel, at.end + lead.later_window, 1_000)),
        .transmit_at => _ = try send_once(s, &launch_sealed(null, behind(at))),
        .sleep => try s.radio.sleep(),
        .disable => try may_be_busy(s.radio.disable()),
    }
    return null;
}

/// A call whose first sample finds the END, or whose decision sample does. In
/// the first case the call's own work follows the decision sample. In the second
/// one it follows the ACK step, with the settlement of the frame. The hold places
/// the samples: the work ahead of the driver's mask stays without one.
fn stopping(comptime call: Call, comptime found: enum { service, decision }) Place {
    const run = struct {
        fn once(s: *Session, at: Arrival) !bool {
            spin_until(s, at.end - lead.placed_call);
            if (try make(s, call, at)) |event| try s.handle(event);
            return true;
        }
    };
    var place: Place = .{
        .name = @tagName(call) ++ "_" ++ @tagName(found),
        .expected = .sent,
        .points = .initOne(.service),
        .lead_us = lead.placed_hold,
        .whole_frame = false,
        .run = run.once,
        .not_with = if (call == .transmit_at) .queued_tx else null,
    };
    if (found == .decision) {
        place.expected = .either;
        place.points = .initOne(.decision);
        place.first = answered;
    }
    return place;
}

const gap_places = [_]Place{
    .{ .name = "interrupt", .expected = .sent, .run = call_in_a },
    stopping(.poll, .service),
    stopping(.poll, .decision),
    stopping(.receive, .service),
    stopping(.receive, .decision),
    stopping(.short_address, .service),
    stopping(.short_address, .decision),
    stopping(.source_match, .service),
    stopping(.source_match, .decision),
    stopping(.receive_at, .service),
    stopping(.receive_at, .decision),
    stopping(.transmit_at, .service),
    stopping(.transmit_at, .decision),
    // These two wait for the ACK, so they leave no tail with it on air.
    stopping(.sleep, .service),
    stopping(.sleep, .decision),
    stopping(.disable, .service),
    stopping(.disable, .decision),
};
/// With a window or a timed TX recorded: each way to end in A, and the slowest
/// calls.
const window_places = [_]Place{
    .{ .name = "interrupt", .expected = .sent, .run = call_in_a },
    stopping(.poll, .service),
    stopping(.poll, .decision),
    stopping(.source_match, .service),
    stopping(.source_match, .decision),
    stopping(.receive_at, .service),
    stopping(.receive_at, .decision),
    stopping(.transmit_at, .service),
    stopping(.transmit_at, .decision),
    stopping(.sleep, .service),
    stopping(.disable, .decision),
};

/// The interrupt sends the ACK. Then each call finds it on air.
fn call_in_a(s: *Session, at: Arrival) !bool {
    // The shortest ACK ends 544 us after the END.
    spin_until(s, at.end + 200);
    for ([_]Call{ .poll, .short_address, .source_match, .receive_at, .receive, .transmit_at }) |call|
        if (try make(s, call, at)) |event| try s.handle(event);
    return true;
}

var gathered: AckBench.Readings = .{};

noinline fn stop_sample_gaps(s: *Session) !void {
    gathered = .{};
    const longest = (ack.Request{ .kind = .short, .level = 3 }).longest();
    for ([_]protocol.Template{ longest, ack.longest_legacy() }, [_][]const u8{ "l3_", "legacy_" }) |template, prefix| {
        if (!try load_case(s, "stop_sample_gap", load_one(s, template))) return;
        for (&gap_places) |*place| {
            try run_place(s, place, prefix);
            gathered.merge(&readings);
        }
    }
    judge_gaps(s, "", true);
    if (!try load_case(s, "stop_sample_gap", load_one(s, longest))) return;
    defer recorded = .nothing;
    inline for (comptime std.enums.values(Recorded)[1..]) |now| {
        recorded = now;
        gathered = .{};
        for (&window_places) |*place| {
            try run_place(s, place, now.prefix());
            gathered.merge(&readings);
        }
        judge_gaps(s, now.prefix(), false);
    }
    recorded = .nothing;
    try contain(s, "restore_match", restore_match(s));
}

/// `every`: the readings are from both requests and all of `gap_places`.
fn judge_gaps(s: *Session, prefix: []const u8, every: bool) void {
    const Gap = struct { name: []const u8, slowest: AckBench.Slowest, allowance_us: i32 = 0, least: u32 };
    var name: [64]u8 = undefined;
    for ([_]Gap{
        .{ .name = "decision", .slowest = gathered.decision, .least = if (every) 40 else 20 },
        .{ .name = "wait_check", .slowest = gathered.wait_check, .least = if (every) 16 else 8 },
        .{ .name = "wait_sample", .slowest = gathered.wait_sample, .allowance_us = sample_allowance_us, .least = if (every) 20 else 8 },
    }) |gap| judge_slowest(s, std.fmt.bufPrint(&name, "{s}stop_sample_gap_{s}", .{ prefix, gap.name }) catch unreachable, gap.slowest, gap.allowance_us, gap.least, sample_limit_us);
    // The two kinds of tail have the same limit, each for its own reason: after
    // a sample ACK_TX_DONE can come, after the check only an abort.
    for (std.enums.values(AckBench.Exit)) |exit| for (std.enums.values(AckBench.Found)) |found| for ([_]bool{ false, true }) |sampled| {
        const tail = gathered.tail_in_a(exit, found, sampled);
        // An interrupt takes no decision sample, and what else it finds in A is
        // up to the MAC.
        const planned = (every or found != .legacy) and if (exit == .interrupt) found != .nothing and !sampled else found != .nothing or !sampled;
        if (tail.count == 0 and !planned) continue;
        judge_slowest(s, std.fmt.bufPrint(&name, "{s}tail_in_a_{s}_{s}{s}", .{ prefix, @tagName(exit), @tagName(found), if (sampled) "_sampled" else "" }) catch unreachable, tail, 0, if (planned) 8 else 1, tail_limit_us);
    };
}

fn judge_slowest(s: *Session, name: []const u8, slowest: AckBench.Slowest, allowance_us: i32, least: u32, limit_us: i32) void {
    const time = std.math.lossyCast(i32, slowest.time);
    s.judge(name, ack.within_limit(time, allowance_us * ticks_per_us, limit_us * ticks_per_us, slowest.count >= least), "samples={d} slowest={f} allowance_us={d} limit_us={d}", .{ slowest.count, microseconds(time), allowance_us, limit_us });
}

fn print_slowest(name: []const u8, slowest: AckBench.Slowest) void {
    timed.print("RESULT {s} {s} samples={d} slowest={f}", .{ root.suite, name, slowest.count, raw_microseconds(slowest.time) });
}

/// A limit of the masked sections. An image that shares the radio has none: its
/// line only gives the time.
fn judge_mask(s: *Session, name: []const u8, slowest: AckBench.Slowest, least: u32, limit_us: i32) void {
    if (!shared) return judge_slowest(s, name, slowest, 0, least, limit_us);
    print_slowest(name, slowest);
}

fn judge_mask_cycles(s: *Session, name: []const u8, slowest: AckBench.SlowestCycles, least: u32, limit_us: i32) void {
    judge_mask(s, name, .{ .time = @intCast(in_ticks(slowest.time)), .count = slowest.count }, least, limit_us);
}

fn print_cycles(name: []const u8, slowest: AckBench.SlowestCycles) void {
    print_slowest(name, .{ .time = @intCast(in_ticks(slowest.time)), .count = slowest.count });
}

fn judge_cycles(s: *Session, name: []const u8, slowest: AckBench.SlowestCycles, least: u32, limit_us: i32) void {
    judge_slowest(s, name, .{ .time = @intCast(in_ticks(slowest.time)), .count = slowest.count }, 0, least, limit_us);
}

fn in_ticks(cycles: u32) i32 {
    return verdict.cycles_to_ticks_up(0, cycles, timed.cycles_per_us);
}

/// The longest masked section that `bench_sfd_service_latency` qualifies.
const qualified_mask_us = 32;
/// The look, the state's write and the mask's restore: the driver's own part.
const way_out_limit_us = 4;

/// Calls while frames arrive, besides `poll`.
const busy_calls = [_]*const fn (s: *Session) anyerror!void{ relisten, readdress, rematch, read_rssi, renew_csl, renew_sample_time, renew_probing, renew_window, cancel_window };

fn relisten(s: *Session) !void {
    try may_be_busy(s.radio.receive(timed.channel));
}

fn readdress(s: *Session) !void {
    s.radio.set_short_address(protocol.dut);
}

fn rematch(s: *Session) !void {
    try may_be_busy(change_match(s));
}

/// The interface has no sample either while the receiver is off or settles, as
/// after a window (InvalidState).
fn read_rssi(s: *Session) !void {
    _ = s.radio.rssi() catch |err| if (err != error.Busy and err != error.InvalidState) return err;
}

fn renew_csl(s: *Session) !void {
    try may_be_busy(s.radio.set_csl(csl));
}

fn renew_sample_time(s: *Session) !void {
    try may_be_busy(s.radio.set_csl_sample_time(s.now() + 1_000_000));
}

fn renew_probing(s: *Session) !void {
    try may_be_busy(s.radio.set_ack_probing(table_peer, .{ .lqi = true, .link_margin = true, .rssi = false }));
}

/// The deadline of the last one can be due in any of the calls.
fn renew_window(s: *Session) !void {
    try may_be_busy(s.radio.receive_at(timed.channel, s.now() + 3_000, 1_000));
}

fn cancel_window(s: *Session) !void {
    try may_be_busy(s.radio.receive_at(timed.channel, 0, 0));
}

var trampoline: ack.InterruptExits = .{};

fn watch_interrupts(s: *Session, until_us: u64) void {
    const left = timed.device.bench_left();
    while (s.now() < until_us) {
        // The end of an interrupt in that call would be seen late.
        trampoline.count = left.count;
        for (0..64) |_| {
            if (left.count == trampoline.count) continue;
            const now = cycle_counter.read();
            // One that comes in between shows in what is read here.
            const at = left.at;
            const count = left.count;
            trampoline.add(.{ .now = now, .left = at, .count = count, .radio_last = radio_interrupted_last() });
        }
    }
}

/// The CPU keeps the cause of its last trap.
inline fn radio_interrupted_last() bool {
    const cause = microzig.cpu.csr.mcause.read_raw();
    return cause == @as(u32, 1) << 31 | @backingInt(microzig.cpu.Interrupt.interrupt29);
}

/// The driver's masked sections by kind, while the longest frames arrive, first
/// with windows alone and then with a timed TX in the queue too. A `poll`
/// delivers the frames.
noinline fn busy_sections(s: *Session) !void {
    const count = busy_count;
    trampoline = .{};
    // Whether an interrupt or a `poll` serves an event is up to chance, so more
    // rounds follow while the interrupts give too few times.
    if (try load_one(s, (ack.Request{ .kind = .short, .level = 3 }).longest())) for (0..6) |round| {
        const queued = round % 2 != 0;
        if (round >= 2 and trampoline.samples >= count and gathered.way_out(.interrupt).count >= 2 * count) break;
        const start = try begin(s, &.{
            .{ .sequence = 0, .delay_us = first_us },
            .{ .sequence = 1, .count = count, .delay_us = first_us + 15_000, .spacing_us = 20_000, .len = protocol.max_frame_len },
            .{ .sequence = sequence_of(0, 0), .count = count, .delay_us = first_us + 25_000, .spacing_us = 20_000, .template = 0 },
        }) orelse break;
        _ = timed.device.bench_take_ack_readings();
        const end = start + 15_000 + count * 20_000;
        if (queued and !try send_once(s, &launch(null, end + 500_000))) return error.TxNotQueued;
        var pass: usize = 0;
        while (s.now() < end) : (pass += 1) {
            if (pass % 2 == 0) try s.wait_until(s.now() + 700) else watch_interrupts(s, s.now() + 700);
            try busy_calls[pass % busy_calls.len](s);
        }
        gathered.merge(&timed.device.bench_take_ack_readings());
        // It ends the queued TX.
        try s.radio.sleep();
        try settle(s, false);
        try s.fetch_attempt();
        if (s.tally.lost != null) break;
    };
    try restore_match(s);
    const looks = gathered.looks;
    timed.print("RESULT {s} last_look made={d} found={d} ready={d} withheld={d}", .{ root.suite, looks.made, looks.found, looks.ready, looks.ready -| looks.sent });
    for (std.enums.values(AckBench.Exit)) |way| {
        // An open tail has no limit.
        const tail = gathered.open_tail(way);
        timed.print("RESULT {s} open_tail_{s} samples={d} slowest={f}", .{ root.suite, @tagName(way), tail.count, raw_microseconds(tail.time) });
        var name: [32]u8 = undefined;
        judge_mask(s, std.fmt.bufPrint(&name, "mask_section_{s}", .{@tagName(way)}) catch unreachable, gathered.section(way), 2 * count, portable.section_us);
        judge_mask_cycles(s, std.fmt.bufPrint(&name, "mask_way_out_{s}", .{@tagName(way)}) catch unreachable, gathered.way_out(way), 2 * count, way_out_limit_us);
    }
    // The vector table is other code, which goes on with the mask where the
    // driver's part ends. An END that comes there waits for both.
    var exit = gathered.way_out(.interrupt);
    exit.time += trampoline.slowest;
    exit.count = @min(exit.count, trampoline.samples);
    judge_mask_cycles(s, "mask_interrupt_exit", exit, count, qualified_mask_us);
    timed.print("RESULT {s} mask_unsampled at=0x{x} trampoline_exit={f} left_out={d}", .{ root.suite, gathered.unsampled_at, microseconds(if (trampoline.samples == 0) null else in_ticks(trampoline.slowest)), trampoline.shared });
    judge_mask_cycles(s, "mask_unsampled", gathered.unsampled, 2 * count, qualified_mask_us);
    try s.tally.end_case();
}

const busy_count = 10;

fn masked_tails(s: *Session) !void {
    gathered = .{};
    try contain(s, "mask_sections", busy_sections(s));
    // The first launches in the call, the second mostly in the interrupt of its
    // backoff slot.
    for (std.enums.values(Receiver)) |receiver| for ([_]?u8{ null, 1 }) |csma_backoffs|
        try contain(s, "mask_section_transmit", judge_transmits(s, receiver, csma_backoffs));
    if (!shared) try contain(s, "mask_foreground", foreground_sections(s));
    if (!try load_places(s)) return;
    for (&tail_places) |*place| try run_place(s, place, "");
}

noinline fn judge_transmits(s: *Session, receiver: Receiver, csma_backoffs: ?u8) !void {
    const sections = try transmit_sections(s, receiver, csma_backoffs);
    var name: [48]u8 = undefined;
    judge_mask(s, std.fmt.bufPrint(&name, "mask_section_transmit_{s}_{t}", .{ if (csma_backoffs == null) "direct" else "csma", receiver }) catch unreachable, sections.call, transmit_least, portable.tx_section_us);
    if (csma_backoffs != null) judge_mask(s, std.fmt.bufPrint(&name, "mask_section_transmit_slot_{t}", .{receiver}) catch unreachable, sections.interrupt, transmit_least, portable.tx_section_us);
}

/// Times that a verdict on the sections of a TX needs.
const transmit_least = 20;

/// What an untimed TX retires.
const Receiver = enum {
    idle,
    /// The open window's, which has ended, and that of the next one, which is
    /// due on another channel: the most that can fall due in one section.
    windows,

    fn prepare(receiver: Receiver, s: *Session) !u64 {
        switch (receiver) {
            .idle => {
                try s.wait_until(s.now() + 1_000);
                return 0;
            },
            .windows => {
                // Without an idle receiver the windows have their own.
                try s.radio.sleep();
                const start = s.now();
                try s.radio.receive_at(timed.channel, start, 1_500);
                try s.radio.receive_at(protocol.second_channel, start + 1_900, 1_000);
                return start;
            },
        }
    }
};

/// Untimed TX that retire a receiver: the calls, and the interrupts up to the
/// end of each TX. A `poll` that waits for that end can serve the slot or the end
/// itself, and then the interrupt has no time to give. So more TX follow while
/// there are too few times.
fn transmit_sections(s: *Session, receiver: Receiver, csma_backoffs: ?u8) !struct { call: AckBench.Slowest, interrupt: AckBench.Slowest } {
    var call: AckBench.Slowest = .{};
    var interrupt: AckBench.Slowest = .{};
    for (0..100) |attempt| {
        const enough = call.count >= transmit_least and (csma_backoffs == null or interrupt.count >= transmit_least);
        if (attempt >= 25 and enough) break;
        try settle(s, false);
        const start = try receiver.prepare(s);
        // The first window is open, and nothing else is due before its end.
        if (receiver == .windows) try s.wait_until(start + 1_300);
        _ = timed.device.bench_take_ack_readings();
        const sent = sent: {
            const cs = microzig.interrupt.enter_critical_section();
            defer cs.leave();
            if (receiver == .windows) spin_until(s, start + 2_000);
            break :sent try send_once(s, &launch_sealed(csma_backoffs, null));
        };
        if (!sent) continue;
        call.merge(timed.device.bench_take_ack_readings().section(.call));
        try settle(s, false);
        interrupt.merge(timed.device.bench_take_ack_readings().section(.interrupt));
    }
    return .{ .call = call, .interrupt = interrupt };
}

/// Quiet calls to `poll` whose hold is behind their last sample: ahead of the
/// last look, with the END soon after that sample and late, and after a look
/// that found none. The age of the last sample decides whether the next service
/// is in time for an END that the look found: always if that service samples
/// within `lead.answered_gap`, never if the sample is older than the budget. One
/// behind the look is as young as the look.
const tail_places = [_]Place{
    answered_tail: {
        var place = behind_samples("tail", .sent, .tail, .{ 0, lead.answered_gap }, early_in_tail);
        place.carried_us = lead.answered_gap;
        break :answered_tail place;
    },
    behind_samples("tail_long", .either, .tail, .{ 0, portable.ack_budget_us }, in_tail),
    behind_samples("tail_late", .withheld, .tail, .{ portable.ack_budget_us + 1, 400 }, late_in_tail),
    behind_samples("unmask", .sent, .unmask, .{ 0, std.math.maxInt(u32) }, looked),
    behind_samples("unmask_late", .sent, .unmask, .{ portable.ack_budget_us + 1, 400 }, late_in_tail),
};

fn behind_samples(name: []const u8, expected: ack.Answers.Expected, point: AckBench.Point, gap_us: [2]u32, first: *const fn (at: Arrival) AckBench.Hold.First) Place {
    return .{ .name = name, .expected = expected, .points = .initOne(point), .lead_us = lead.quiet_hold, .whole_frame = false, .gap_us = gap_us, .run = poll_quietly, .first = first };
}

fn early_in_tail(at: Arrival) AckBench.Hold.First {
    return .{ .point = .service, .until_us = at.end - lead.answered_tail(at.index) };
}

fn in_tail(at: Arrival) AckBench.Hold.First {
    return .{ .point = .service, .until_us = at.end - lead.open_tail(at.index) };
}

fn late_in_tail(at: Arrival) AckBench.Hold.First {
    return .{ .point = .service, .until_us = at.end - lead.late_open_tail };
}

fn looked(at: Arrival) AckBench.Hold.First {
    return .{ .point = .service, .until_us = at.end - lead.looked };
}

fn poll_quietly(s: *Session, at: Arrival) !bool {
    spin_until(s, at.end - lead.quiet_call);
    try s.poll();
    return true;
}

// The masked sections of other code that the design adds.

/// The engines' times come from their own sections. The entropy read waits for
/// its spacing without the mask, and its time goes from its first check to the
/// end of its second. No limit applies to it.
noinline fn foreground_sections(s: *Session) !void {
    const count = 20;
    const hal = bench.hal;
    var input: [64]u8 = undefined;
    for (&input, 0..) |*byte, i| byte.* = @intCast(i);
    var digest: [8]u32 = @splat(0);
    try disable(s);
    engines = .{};
    for (0..count) |_| {
        var iv: [16]u8 = @splat(0);
        var output: [16]u8 = undefined;
        try hal.aes.crypt(&timed.current_key, .ecb, .encrypt, &iv, input[0..16], &output);
        try hal.sha.sha256_block(&digest, &input);
    }
    judge_cycles(s, "mask_aes_block", engines.aes, count, qualified_mask_us);
    judge_cycles(s, "mask_sha_block", engines.sha, count, qualified_mask_us);

    const Sar = TimedCheck(hal.rng.sar_entropy_ready);
    if (hal.rng.sar_entropy(true)) {
        defer _ = hal.rng.sar_entropy(false);
        // Its settle time.
        bench.pause_ms(1);
        // Only a word that counts gives a time.
        for (0..4 * count) |_| {
            if (Sar.slowest.count == count) break;
            Sar.read();
        }
    }
    print_cycles("mask_entropy_sar", Sar.slowest);

    try s.radio.enable();
    try s.radio.set_rx_on_when_idle(true);
    try s.listen();
    const Arm = TimedCheck(portable.Radio.bench_arm_word_ready);
    const deadline = s.now() + 200_000;
    var active = false;
    while (active or (Arm.slowest.count < count and s.now() < deadline)) {
        if (active) Arm.read();
        const end = timed.device.arm_status(!active) catch |err| {
            if (err != error.Busy or s.now() >= deadline) return err;
            continue;
        };
        active = end == null;
    }
    print_cycles("mask_entropy_arm", Arm.slowest);
    try settle(s, false);
}

fn disable(s: *Session) !void {
    const deadline = s.now() + 20_000;
    while (true) {
        return s.radio.disable() catch |err| {
            if (err != error.Busy or s.now() >= deadline) return err;
            try s.poll();
            continue;
        };
    }
}

/// The two checks of an entropy read, and the time that they span.
fn TimedCheck(comptime real: *const fn () bool) type {
    return struct {
        var calls: u32 = 0;
        var start: u32 = 0;
        var end: u32 = 0;
        var slowest: AckBench.SlowestCycles = .{};

        /// Read one word. Only a word that counts gives a time.
        fn read() void {
            calls = 0;
            if (bench.hal.rng.random_u32_checked(check) != null and calls == 2) slowest.add(end -% start);
        }

        fn check() bool {
            if (calls == 0) start = cycle_counter.read();
            const ready = real();
            end = cycle_counter.read();
            calls += 1;
            return ready;
        }
    };
}
