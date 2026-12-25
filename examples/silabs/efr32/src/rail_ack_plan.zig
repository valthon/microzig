//! Schedule, frame formats and verdicts shared by the MG24 `rail_ack` image
//! and its nRF52840 peer. The sequence number of a probe is its trial id, so
//! both boards know every step without any other coordination.
const std = @import("std");

pub const channel = 25;
pub const pan = 0x4d47;
pub const dut = 0x24;
pub const peer = 3;
pub const dut_extended = [8]u8{ dut, 0x72, 0x61, 0x64, 0x69, 0x6f, 0, 2 };
pub const peer_extended = [8]u8{ peer, 0x72, 0x61, 0x64, 0x69, 0x6f, 0, 2 };
/// Fixed test key, public and for this trial only.
pub const test_key = [16]u8{ 0xc0, 0xc1, 0xc2, 0xc3, 0xc4, 0xc5, 0xc6, 0xc7, 0xc8, 0xc9, 0xca, 0xcb, 0xcc, 0xcd, 0xce, 0xcf };

pub const security_level = 5;
pub const mic_len = 4;
pub const fcs_len = 2;
/// Largest MAC frame without its FCS.
pub const max_frame_len = 125;
pub const byte_us = 32;
const plain_header_len = 9;
const secured_header_len = 15;
/// Offset of the frame counter in a secured MAC frame.
pub const counter_offset = 10;

pub const Group = enum(u8) {
    short_plain,
    long_plain,
    short_software,
    long_software,
    short_radioaes,
    long_radioaes,

    pub fn secured(self: Group) bool {
        return self != .short_plain and self != .long_plain;
    }

    pub fn header_len(self: Group) usize {
        return if (self.secured()) secured_header_len else plain_header_len;
    }

    pub fn frame_len(self: Group) usize {
        return switch (self) {
            .short_plain => 13,
            .short_software, .short_radioaes => 23,
            .long_plain, .long_software, .long_radioaes => max_frame_len,
        };
    }

    /// Air time from the end of the header to the end of the frame.
    pub fn remaining_us(self: Group) u32 {
        return @intCast((self.frame_len() - self.header_len() + fcs_len) * byte_us);
    }
};
pub const groups = std.enums.values(Group);

/// Write times relative to the nominal end of the received frame. The ACK is
/// due 192 us after it. The last one is past the end of any ACK.
const ack_offsets_us = [_]i32{ -64, 0, 32, 64, 96, 112, 128, 144, 160, 176, 192, 224, 288, 384, 1000 };
/// The first step writes as soon as the ACK is ready.
pub const ack_steps = 1 + ack_offsets_us.len;
pub const ack_trials = groups.len * ack_steps;

pub const Mode = enum {
    /// Sealed before the submission: the control that must verify.
    preloaded,
    /// CSMA alone, then a FIFO write and a manual TX in the clear event.
    cca_only,
    /// Seal and rewrite the loaded frame in the clear event.
    live_radioaes,
    live_software,
    /// Sealed before the submission, written over the loaded zeros after a delay.
    live_ready,
};

/// The MAC frame that a launch trial sends. All are version 2, with short
/// addresses, Thread's key identifier mode and a four-octet MIC, and ask for no
/// ACK. The frame counter has the same offset in each.
pub const Frame = enum {
    /// The longest data frame.
    full,
    /// A data request command. Version 2 encrypts its command identifier.
    data_request,
    /// Data without a payload, as OpenThread answers a poll with nothing queued.
    empty,

    pub fn plaintext(self: Frame) []const u8 {
        return switch (self) {
            .full => &full_plaintext,
            .data_request => &.{0x04},
            .empty => &.{},
        };
    }

    /// Without the FCS.
    pub fn len(self: Frame) usize {
        return launch_header_len + self.plaintext().len + mic_len;
    }
};
pub const frames = std.enums.values(Frame);
pub const launch_header_len = secured_header_len;
const full_plaintext: [max_frame_len - launch_header_len - mic_len]u8 = @splat(0xa5);

/// Later than the end of a full frame, which takes 4256 us.
const late_us = 6000;

pub const Launch = struct {
    frame: Frame,
    mode: Mode,
    delay_us: u32 = 0,

    /// The control whose rewrite must not reach the air.
    pub fn is_late(self: Launch) bool {
        return self.delay_us == late_us;
    }
};

const full_delays = [_]u32{ 0, 16, 32, 48, 64, 80, 96, 112, 128, 144, 160, 176, 192, 208, 224, 256, 320, 512, 1024 };
/// One octet apart, then half an octet apart up to the counter's own air time.
const short_delays = blk: {
    var delays: [29]u32 = undefined;
    for (delays[0..13], 0..) |*delay, i| delay.* = i * 32;
    for (delays[13..], 0..) |*delay, i| delay.* = 416 + i * 16;
    break :blk delays;
};
pub const launches = launch_group(.full, &.{ .preloaded, .cca_only, .live_radioaes, .live_software }, &full_delays) ++
    launch_group(.data_request, &.{ .preloaded, .live_radioaes }, &short_delays) ++
    launch_group(.empty, &.{ .preloaded, .live_radioaes }, &short_delays);

/// One trial of each mode, the delay sweep, then the late control.
fn launch_group(comptime frame: Frame, comptime modes: []const Mode, comptime delays: []const u32) [modes.len + delays.len + 1]Launch {
    var steps: [modes.len + delays.len + 1]Launch = undefined;
    for (steps[0..modes.len], modes) |*step, mode| step.* = .{ .frame = frame, .mode = mode };
    for (steps[modes.len..], delays ++ [_]u32{late_us}) |*step, delay| step.* = .{ .frame = frame, .mode = .live_ready, .delay_us = delay };
    return steps;
}
pub const trials = ack_trials + launches.len;

pub const Ack = struct { group: Group, step: u8, delay_us: u32 };
pub const Trial = union(enum) { ack: Ack, launch: Launch };

/// The trial of a sequence number, or null past the end of a sweep.
pub fn trial(id: u8) ?Trial {
    if (id >= trials) return null;
    if (id >= ack_trials) return .{ .launch = launches[id - ack_trials] };
    const group: Group = @fromBackingInt(@intCast(id / ack_steps));
    const step: u8 = @intCast(id % ack_steps);
    const delay = if (step == 0) 0 else @as(i32, @intCast(group.remaining_us())) + ack_offsets_us[step - 1];
    return .{ .ack = .{ .group = group, .step = step, .delay_us = @intCast(delay) } };
}

const request_addresses = [_]u8{ pan & 0xff, pan >> 8, dut, 0, peer, 0 };
const launch_addresses = [_]u8{ pan & 0xff, pan >> 8, peer, 0, dut, 0 };
const secured_control = [_]u8{ security_level | 1 << 3, 0, 0, 0, 0, 1 };

/// Low octet of the frame control field: data, ACK requested, one PAN ID.
fn request_control(group: Group) u8 {
    return if (group.secured()) 0x69 else 0x61;
}

/// Header of a version-2 data frame that asks for an ACK. A secured probe
/// carries the sweep in its counter, a plain one at the start of its payload.
pub fn write_request(out: []u8, id: u8, group: Group, sweep: u16) void {
    out[0..plain_header_len].* = [_]u8{ request_control(group), 0xa8, id } ++ request_addresses;
    if (group.secured()) {
        out[plain_header_len..secured_header_len].* = secured_control;
        std.mem.writeInt(u32, out[counter_offset..][0..4], probe_counter(id, sweep), .little);
    } else std.mem.writeInt(u16, out[plain_header_len..][0..2], sweep, .little);
}

pub fn probe_counter(id: u8, sweep: u16) u32 {
    return @as(u32, sweep) << 8 | id;
}

/// The trial id of a probe, from its first `plain_header_len` octets.
pub fn request_id(bytes: []const u8) ?u8 {
    if (bytes.len < plain_header_len or bytes[1] != 0xa8 or !std.mem.eql(u8, bytes[3..9], &request_addresses)) return null;
    const selected = trial(bytes[2]) orelse return null;
    if (selected != .ack) return null;
    return if (bytes[0] == request_control(selected.ack.group)) bytes[2] else null;
}

pub fn request_sweep(bytes: []const u8, group: Group) ?u16 {
    if (!group.secured()) {
        if (bytes.len < plain_header_len + 2) return null;
        return std.mem.readInt(u16, bytes[plain_header_len..][0..2], .little);
    }
    if (bytes.len < secured_header_len) return null;
    return @truncate(std.mem.readInt(u32, bytes[counter_offset..][0..4], .little) >> 8);
}

const command_magic = "RACK";
pub const command_len = plain_header_len + command_magic.len + 2;

/// Asks the MG24 to send the frame of one launch trial.
pub fn command(id: u8, sweep: u16) [command_len]u8 {
    return .{ 0x41, 0x88, id } ++ request_addresses ++ command_magic.* ++ [_]u8{ @truncate(sweep), @truncate(sweep >> 8) };
}

pub const Command = struct { id: u8, sweep: u16 };
pub fn decode_command(bytes: []const u8) ?Command {
    if (bytes.len != command_len) return null;
    const result: Command = .{ .id = bytes[2], .sweep = std.mem.readInt(u16, bytes[command_len - 2 ..][0..2], .little) };
    const selected = trial(result.id) orelse return null;
    return if (selected == .launch and std.mem.eql(u8, bytes, &command(result.id, result.sweep))) result else null;
}

/// Whether a received frame is the MG24's answer to this trial's command.
pub fn is_launch(bytes: []const u8, id: u8) bool {
    return bytes.len >= plain_header_len and bytes[2] == id and std.mem.eql(u8, bytes[3..9], &launch_addresses);
}

/// The frame as first loaded: a zero counter, and zeros for ciphertext and MIC.
/// Only the first `frame.len()` octets are sent.
pub fn placeholder(id: u8, frame: Frame) [max_frame_len]u8 {
    // Secured, one PAN ID.
    const control: u8 = if (frame == .data_request) 0x4b else 0x49;
    return [_]u8{ control, 0xa8, id } ++ launch_addresses ++ secured_control ++ @as([max_frame_len - launch_header_len]u8, @splat(0));
}

pub const Content = enum {
    /// Counter, ciphertext and MIC agree.
    valid,
    /// Every byte the rewrite should have changed still has its first value.
    zeros,
    /// Part of the rewrite reached the air.
    partial,
};

/// `body` is the received ciphertext and MIC. `expected` is the same for the
/// received counter, computed by the receiver.
pub fn classify(counter: u32, body: []const u8, expected: []const u8) Content {
    if (counter == 0 and std.mem.allEqual(u8, body, 0)) return .zeros;
    return if (counter != 0 and std.mem.eql(u8, body, expected)) .valid else .partial;
}

/// What an intact launch frame with this content means for its trial.
pub fn judge(launch: Launch, content: Content) Outcome {
    return switch (content) {
        .valid => .good,
        .zeros => .bad,
        // The late control must leave the whole placeholder on the air.
        .partial => if (launch.is_late()) .wrong else .bad,
    };
}

/// How many body bytes went out before the rewrite overtook the transmitter.
pub fn leading_zeros(body: []const u8) usize {
    for (body, 0..) |byte, i| if (byte != 0) return i;
    return body.len;
}

pub const Outcome = enum {
    good,
    bad,
    /// An intact frame that no trial may lead to. It breaks the measurement.
    wrong,
    /// Nothing was measured.
    unusable,
};
pub const Side = enum { dut, peer };

/// How often the peer sends a trial in total.
pub const attempts = 3;
/// Whether the peer sends a trial again after `attempt`, which counts from zero.
/// Silence instead of an ACK can also be a lost probe or a lost ACK. A launch
/// frame that arrived with the wrong content is an answer.
pub fn repeats(id: u8, outcome: Outcome, attempt: u8) bool {
    if (attempt + 1 >= attempts) return false;
    return outcome == .unusable or (outcome == .bad and trial(id).? == .ack);
}

pub const Verdict = enum { pass, silent, incomplete, invalid };

/// The outcomes of one sweep on one board, and whether its controls held.
pub const Sweep = struct {
    outcomes: [trials]?Outcome = @splat(null),

    /// A repeated trial keeps what an earlier attempt measured, and above all that a
    /// control has failed.
    pub fn record(self: *Sweep, side: Side, id: u8, outcome: Outcome) void {
        const known = self.outcomes[id] orelse .unusable;
        if (known == .unusable or (outcome != .unusable and holds(side, id, known))) self.outcomes[id] = outcome;
    }

    /// Whether the outcome leaves the measurement valid.
    fn holds(side: Side, id: u8, outcome: Outcome) bool {
        return outcome != .wrong and outcome == required(id, side) orelse outcome;
    }

    /// Trials that measured something.
    pub fn count(self: *const Sweep) usize {
        var total: usize = 0;
        for (self.outcomes) |outcome| total += @intFromBool(outcome != null and outcome != .unusable);
        return total;
    }

    /// What a control must give on `side`, or null if the trial is no control.
    fn required(id: u8, side: Side) ?Outcome {
        return switch (trial(id).?) {
            .ack => |ack| if (ack.step == ack_steps - 1) .bad else if (ack.step == 0 and !ack.group.secured()) .good else null,
            .launch => |launch| if (launch.mode == .preloaded) .good else if (!launch.is_late()) null else switch (side) {
                // The MG24 sends the frame either way. The peer sees the zeros.
                .dut => .good,
                .peer => .bad,
            },
        };
    }

    /// The first control without its required outcome, or trial with a wrong frame.
    pub fn broken_control(self: *const Sweep, side: Side) ?u8 {
        for (self.outcomes, 0..) |outcome, i| {
            const id: u8 = @intCast(i);
            if (!holds(side, id, outcome orelse .unusable)) return id;
        }
        return null;
    }

    pub fn verdict(self: *const Sweep, side: Side) Verdict {
        if (side == .peer) {
            // The peer records a silent trial too: no ACK, and no frame.
            for (self.outcomes, 0..) |outcome, id| {
                if (outcome == .good or outcome == .wrong or (id >= ack_trials and outcome == .bad)) break;
            } else return .silent;
        }
        for (self.outcomes) |outcome| if (outcome == null) return .incomplete;
        if (self.broken_control(side) != null) return .invalid;
        // An edge with a step that nobody measured can be anywhere around it.
        return if (self.count() == trials) .pass else .incomplete;
    }
};

/// The edge of a delay sweep. An overlap shows a sample lost to interference.
pub const Edge = struct {
    last_good: ?u32 = null,
    first_bad: ?u32 = null,

    pub fn observe(self: *Edge, delay: u32, outcome: Outcome) void {
        switch (outcome) {
            .good => self.last_good = @max(self.last_good orelse 0, delay),
            .bad => self.first_bad = @min(self.first_bad orelse delay, delay),
            .wrong, .unusable => {},
        }
    }
};

test "a sweep covers every group from an immediate write to a certainly late one" {
    try std.testing.expect(trials <= std.math.maxInt(u8));
    try std.testing.expectEqual(null, trial(trials));
    for (groups, 0..) |group, i| {
        const first = trial(@intCast(i * ack_steps)).?.ack;
        const last = trial(@intCast(i * ack_steps + ack_steps - 1)).?.ack;
        try std.testing.expectEqual(group, first.group);
        try std.testing.expectEqual(0, first.delay_us);
        try std.testing.expectEqual(group, last.group);
        // An ACK starts 192 us after the frame and lasts at most 22 octets.
        try std.testing.expect(last.delay_us > group.remaining_us() + 192 + 22 * byte_us);
        var previous: ?u32 = null;
        for (0..ack_steps) |step| {
            const delay = trial(@intCast(i * ack_steps + step)).?.ack.delay_us;
            if (previous) |value| try std.testing.expect(delay > value);
            previous = delay;
        }
    }
}

test "a launch group brackets the time when its counter goes on the air" {
    // Measured from the channel clear event. Preamble, SFD and PHR come first.
    const preamble_us = 121;
    const counter_us = preamble_us + (6 + counter_offset) * byte_us;
    var id: usize = ack_trials;
    for (frames) |frame| {
        try std.testing.expectEqual(Launch{ .frame = frame, .mode = .preloaded }, trial(@intCast(id)).?.launch);
        var sealed = false;
        var previous: ?u32 = null;
        while (true) : (id += 1) {
            const launch = trial(@intCast(id)).?.launch;
            try std.testing.expectEqual(frame, launch.frame);
            sealed = sealed or launch.mode == .live_radioaes;
            if (launch.mode != .live_ready) continue;
            if (launch.is_late()) {
                try std.testing.expect(previous.? >= counter_us);
                try std.testing.expect(launch.delay_us > preamble_us + (6 + frame.len() + fcs_len) * byte_us);
                break;
            }
            if (previous) |value| {
                try std.testing.expect(launch.delay_us > value);
                // The radio reads some octets ahead of the air.
                if (frame != .full and value >= counter_us - 6 * byte_us) try std.testing.expectEqual(16, launch.delay_us - value);
            } else try std.testing.expectEqual(0, launch.delay_us);
            previous = launch.delay_us;
        }
        try std.testing.expect(sealed);
        id += 1;
    }
    try std.testing.expectEqual(trials, id);
}

test "probes decode to their trial and sweep" {
    for (0..ack_trials) |i| {
        const id: u8 = @intCast(i);
        const group = trial(id).?.ack.group;
        var bytes: [max_frame_len]u8 = @splat(0);
        write_request(&bytes, id, group, 0xa51c);
        try std.testing.expectEqual(id, request_id(bytes[0..9]).?);
        try std.testing.expectEqual(0xa51c, request_sweep(&bytes, group).?);
        try std.testing.expectEqual(null, request_sweep(bytes[0..10], group));
        bytes[5] ^= 1;
        try std.testing.expectEqual(null, request_id(&bytes));
    }
}

test "commands decode, and other frames do not" {
    var bytes = command(ack_trials, 0x1234);
    try std.testing.expectEqual(Command{ .id = ack_trials, .sweep = 0x1234 }, decode_command(&bytes).?);
    try std.testing.expectEqual(null, decode_command(bytes[0 .. bytes.len - 1]));
    bytes[9] ^= 1;
    try std.testing.expectEqual(null, decode_command(&bytes));
    try std.testing.expectEqual(null, decode_command(&command(0, 0)));
    try std.testing.expectEqual(null, decode_command(&command(trials, 0)));
}

test "a launch frame starts as zeros, and a late rewrite leaves some of them" {
    for (frames, [_]usize{ 125, 20, 19 }) |frame, frame_len| {
        try std.testing.expectEqual(frame_len, frame.len());
        var loaded = placeholder(ack_trials, frame);
        try std.testing.expect(is_launch(&loaded, ack_trials));
        try std.testing.expect(!is_launch(&loaded, ack_trials + 1));
        const sealed: [max_frame_len]u8 = @splat(0x77);
        const expected = sealed[launch_header_len..frame_len];
        const body = loaded[launch_header_len..frame_len];
        try std.testing.expectEqual(Content.zeros, classify(0, body, expected));
        try std.testing.expectEqual(body.len, leading_zeros(body));
        @memset(body[2..], 0x77);
        try std.testing.expectEqual(Content.partial, classify(0, body, expected));
        try std.testing.expectEqual(2, leading_zeros(body));
        try std.testing.expectEqual(Content.valid, classify(7, expected, expected));
        // The rewrite missed only the counter, so the MIC cannot verify.
        try std.testing.expectEqual(Content.partial, classify(0, expected, expected));
    }
}

fn complete_sweep(side: Side) Sweep {
    var sweep: Sweep = .{};
    for (0..trials) |i| {
        const id: u8 = @intCast(i);
        sweep.record(side, id, Sweep.required(id, side) orelse .bad);
    }
    return sweep;
}

test "a sweep passes only with every trial and every control" {
    for ([_]Side{ .dut, .peer }) |side| {
        const complete = complete_sweep(side);
        try std.testing.expectEqual(Verdict.pass, complete.verdict(side));
        for (0..trials) |i| {
            const id: u8 = @intCast(i);
            var changed = complete;
            const control = Sweep.required(id, side);
            for (std.enums.values(Outcome)) |outcome| {
                changed.outcomes[id] = null;
                try std.testing.expectEqual(Verdict.incomplete, changed.verdict(side));
                changed.record(side, id, outcome);
                const held = outcome != .wrong and (control == null or control.? == outcome);
                const verdict: Verdict = if (!held) .invalid else if (outcome == .unusable) .incomplete else .pass;
                try std.testing.expectEqual(verdict, changed.verdict(side));
                try std.testing.expectEqual(if (held) @as(?u8, null) else id, changed.broken_control(side));
            }
        }
    }
}

test "a lost frame is tried again, and an answer stays" {
    // Neither is a control.
    const ack = 1;
    const launch = ack_trials + 1;
    for ([_]u8{ ack, launch }) |id| {
        try std.testing.expect(repeats(id, .unusable, 0));
        try std.testing.expect(repeats(id, .unusable, attempts - 2));
        try std.testing.expect(!repeats(id, .unusable, attempts - 1));
        try std.testing.expect(!repeats(id, .good, 0));
        try std.testing.expect(!repeats(id, .wrong, 0));
    }
    try std.testing.expect(repeats(ack, .bad, 0));
    try std.testing.expect(!repeats(launch, .bad, 0));

    var sweep: Sweep = .{};
    sweep.record(.peer, launch, .unusable);
    try std.testing.expectEqual(0, sweep.count());
    sweep.record(.peer, launch, .bad);
    try std.testing.expectEqual(1, sweep.count());
    sweep.record(.peer, launch, .unusable);
    try std.testing.expectEqual(.bad, sweep.outcomes[launch].?);
}

test "no retry hides a control that failed" {
    for ([_]Side{ .dut, .peer }) |side| for (0..trials) |i| {
        const id: u8 = @intCast(i);
        const control = Sweep.required(id, side) orelse continue;
        for ([_]Outcome{ .good, .bad, .wrong }) |failure| {
            if (failure == control) continue;
            // Before the retry, and in it.
            for ([_][2]Outcome{ .{ failure, control }, .{ control, failure }, .{ .unusable, failure } }) |attempt| {
                var sweep: Sweep = .{};
                for (attempt) |outcome| sweep.record(side, id, outcome);
                try std.testing.expectEqual(failure, sweep.outcomes[id].?);
            }
        }
    };
}

test "a late rewrite that reaches the air in part is a failure of its control" {
    for (launches) |launch| {
        try std.testing.expectEqual(.good, judge(launch, .valid));
        try std.testing.expectEqual(.bad, judge(launch, .zeros));
        try std.testing.expectEqual(if (launch.is_late()) Outcome.wrong else .bad, judge(launch, .partial));
    }
}

test "a peer that heard nothing says so" {
    var sweep: Sweep = .{};
    for (0..trials) |id| sweep.record(.peer, @intCast(id), if (id < ack_trials) .bad else .unusable);
    try std.testing.expectEqual(Verdict.silent, sweep.verdict(.peer));
    sweep.record(.peer, trials - 1, .bad);
    try std.testing.expectEqual(Verdict.invalid, sweep.verdict(.peer));
}

test "an edge keeps the last success and the first failure in any order" {
    var edge: Edge = .{};
    edge.observe(300, .bad);
    edge.observe(100, .good);
    edge.observe(200, .bad);
    edge.observe(50, .good);
    edge.observe(150, .wrong);
    try std.testing.expectEqual(Edge{ .last_good = 100, .first_bad = 200 }, edge);
}
