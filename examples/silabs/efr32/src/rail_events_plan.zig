//! The trials of `rail_events` and what both boards need to agree on: which
//! frame the nRF52840 sends, when, what it reports, and how a trace is written.
//! Times are in microseconds, and in a trial they count from the end of the
//! probe's SFD on the air, or from where it would be when the MG24 transmits.
const std = @import("std");

pub const pan = 0x4d47;
pub const dut = 0x24;
pub const peer = 3;
/// Belongs to nobody on this PAN.
pub const stranger = 0x42;
pub const channel = 25;
pub const other_channel = 26;

pub const octet_us = 32;
/// Preamble and SFD.
pub const sync_us = 5 * octet_us;
pub const fcs_len = 2;
pub const max_frame_len = 64;

/// Slot times from the end of the SFD of the MG24's task frame.
pub const probe_us = 6_000;
pub const second_us = 12_000;
pub const close_us = 15_000;
pub const report_us = 15_600;
pub const give_up_us = 26_000;

pub const repetitions = 3;
/// A trial that measured nothing is tried again this often in total.
pub const attempts = 3;
/// How long the `held` trials keep RAIL's interrupts masked before their call.
pub const held_us = 800;
/// From the start of a CCA alone to the probe behind it, in the stop trials.
pub const quiet_us = 3_000;
/// The MG24's own frame in the stop trials waits this long before its CCA.
pub const backoff_us = 1_000;
pub const cca_us = 128;
const turnaround_us = 192;
/// From its SFD to its end, for a frame of `max_frame_len` octets.
const frame_us = (1 + max_frame_len + fcs_len) * octet_us;
/// From the end of a frame to the end of its immediate ACK.
const ack_us = turnaround_us + sync_us + 6 * octet_us;
/// The preamble of the MG24's own frame, from the start of its CSMA operation.
const own_start_us = backoff_us + cca_us + turnaround_us;
const own_end_us = own_start_us + sync_us + frame_us;
/// From RAIL's callback for a clear channel to that preamble, as measured.
const clear_to_start_us = 124;

pub const Class = enum {
    data0,
    data1,
    poll0,
    poll0_ext,
    poll1,
    poll1_ext,
    poll0_sec,
    poll0_ext_sec,
    poll1_sec,
    poll1_ext_sec,
    data2,
    poll2,
    data2_sec,
    poll2_sec,
    data2_ie,
    poll2_ie,
    data2_sec_ie,
    poll2_sec_ie,
    beacon,
    multipurpose,
    no_destination,
    broadcast_pan,
    other_pan,
    other_node,
    bad_fcs,

    const Shape = struct {
        version: u2 = 0,
        poll: bool = false,
        extended: bool = false,
        secured: bool = false,
        ie: bool = false,
    };

    fn shape(self: Class) Shape {
        return switch (self) {
            .data0, .beacon, .multipurpose, .no_destination, .broadcast_pan, .other_pan, .other_node, .bad_fcs => .{},
            .data1 => .{ .version = 1 },
            .poll0 => .{ .poll = true },
            .poll0_ext => .{ .poll = true, .extended = true },
            .poll1 => .{ .version = 1, .poll = true },
            .poll1_ext => .{ .version = 1, .poll = true, .extended = true },
            .poll0_sec => .{ .poll = true, .secured = true },
            .poll0_ext_sec => .{ .poll = true, .extended = true, .secured = true },
            .poll1_sec => .{ .version = 1, .poll = true, .secured = true },
            .poll1_ext_sec => .{ .version = 1, .poll = true, .extended = true, .secured = true },
            .data2 => .{ .version = 2 },
            .poll2 => .{ .version = 2, .poll = true },
            .data2_sec => .{ .version = 2, .secured = true },
            .poll2_sec => .{ .version = 2, .poll = true, .secured = true },
            .data2_ie => .{ .version = 2, .ie = true },
            .poll2_ie => .{ .version = 2, .poll = true, .ie = true },
            .data2_sec_ie => .{ .version = 2, .secured = true, .ie = true },
            .poll2_sec_ie => .{ .version = 2, .poll = true, .secured = true, .ie = true },
        };
    }

    /// The MG24 has to supply the ACK of these.
    pub fn enhanced(self: Class) bool {
        return self == .multipurpose or self.shape().version == 2;
    }
};
pub const classes = std.enums.values(Class);

pub const Phase = enum(u8) { classes = 1, take_back, in_flight, cca_alone, stop, underflow, calibration, lag, power };
pub const phases = std.enums.values(Phase);

/// What the MG24 does in a trial. `rail_events.zig` maps these to RAIL calls.
pub const Op = enum {
    none,
    // In the callback, in the event that the name gives.
    cancel_filter,
    cancel_filter_write,
    cancel_request,
    power_filter,
    lag_events,
    lag_frame,
    // At a time that the case gives.
    pause,
    power,
    receive,
    receive_other,
    csma,
    csma_other,
    idle,
    idle_abort,
    address,
    no_detection,
    accept_none,
    accept_commands,
    cca,
    cca_launch,
    stop_none,
    stop_active,
    stop_pending,
    stop_all,
    stop_idle,
    stop_abort,
    stop_clear,
    held,
    held_abort,
    held_clear,
    underflow,
    cal_vco,
    cal_hfxo,
    cal_compensate,
    cal_pending,

    pub fn in_callback(self: Op) bool {
        return switch (self) {
            .none, .cancel_filter, .cancel_filter_write, .cancel_request, .power_filter, .lag_events, .lag_frame => true,
            else => false,
        };
    }

    pub fn is_hold(self: Op) bool {
        return self == .held or self == .held_abort or self == .held_clear;
    }
};

/// Who transmits. In `peer_sends` the MG24 receives a probe.
pub const Scene = enum { peer_sends, dut_sends };

pub const Case = struct {
    phase: Phase,
    op: Op = .none,
    scene: Scene = .peer_sends,
    class: Class = .data0,
    ack: bool = true,
    /// When the call is due. Counts from the start of the CSMA operation when the
    /// MG24 sends, and from the start of the CCA in the stop trials of that phase.
    /// For an underflow: octets in the FIFO.
    at: i16 = 0,

    /// Nothing disturbs the frame, so its outcome is known beforehand.
    pub fn is_control(self: Case) bool {
        return self.class == .data0 and self.op == .none;
    }

    /// The peer sends another frame once the first exchange is over.
    pub fn second(self: Case) bool {
        return self.phase == .in_flight or self.phase == .calibration;
    }

    /// Sent without the nRF52840 driver. It refuses frames that its MAC would not
    /// send, and after a version 2 frame it drops an ACK of the wrong kind unseen.
    /// Timed calls need its exact start time, so their probes stay with it.
    pub fn is_raw(self: Case) bool {
        return switch (self.class) {
            // The nRF driver has no parser for multipurpose frames.
            .bad_fcs, .multipurpose => true,
            .beacon, .no_destination => self.ack,
            else => self.ack and self.class.enhanced() and self.op.in_callback(),
        };
    }

    /// The call stops a CCA that starts `quiet_us` before the probe.
    pub fn stops_cca(self: Case) bool {
        return self.phase == .cca_alone and self.op != .none and self.op != .cca and self.op != .cca_launch;
    }

    /// The first call starts the MG24's own operation. The rest of the trial needs it.
    pub fn starts_operation(self: Case) bool {
        return self.scene == .dut_sends or self.stops_cca();
    }

    /// Calls that the foreground makes in a complete trial.
    pub fn calls(self: Case) usize {
        const own: usize = @intFromBool(self.starts_operation() and self.op != .underflow);
        return own + @as(usize, switch (self.op) {
            .stop_idle, .stop_abort, .stop_clear, .cca_launch => 2,
            else => @intFromBool(!self.op.in_callback()),
        });
    }

    /// Of a `held` trial: the events that must wait when its call comes.
    fn held_events(self: Case) u64 {
        if (!self.op.is_hold()) return 0;
        if (self.scene == .peer_sends) return Event.any(&.{ .rx, .ack });
        return if (self.at < own_end_us + ack_us) Event.tx.mask() else Event.rx.mask();
    }
};

fn sweep(comptime base: Case, comptime ops: []const Op, comptime times: []const i16) [ops.len * times.len]Case {
    var result: [ops.len * times.len]Case = undefined;
    for (ops, 0..) |op, i| for (times, 0..) |at, j| {
        result[i * times.len + j] = base;
        result[i * times.len + j].op = op;
        result[i * times.len + j].at = at;
    };
    return result;
}

fn each_class(comptime op: Op, comptime phase: Phase, comptime list: []const Class, comptime ack: bool) [list.len]Case {
    var result: [list.len]Case = undefined;
    for (&result, list) |*case, class| case.* = .{ .phase = phase, .op = op, .class = class, .ack = ack };
    return result;
}

/// Before the preamble, in it, then the PHR, the header, the payload, the
/// turnaround and the ACK. A probe of 64 octets ends at 2144, its ACK at 2688.
const frame_times = [_]i16{ -400, -150, -80, -20, 16, 48, 144, 300, 330, 1024, 2000, 2120, 2160, 2240, 2320, 2400, 2560, 2660, 2760 };
/// Starts of a CCA: long before the frame, then until its CCA is over.
const cca_times = [_]i16{ -1500, -700, -500, -400, -350, -300, -250, -200, -150, -100, -50, 0, 100, 1000, 2200 };
/// The CCA ends about 250 after its start. Its submission takes most of the first
/// 200, and no call can come before that returns.
const cca_stop_times = [_]i16{ 200, 250, 300, 400 };
/// A fixed backoff puts the CCA near 1000, the frame between about 1250 and 3650
/// and its ACK before 4300. The first step follows the submission.
const send_times = [_]i16{
    80,   500,  900,  950,  1000, 1050, 1100, 1150, 1200, 1250, 1300, 1350, 1400, 1450, 1500, 1800,
    2600, 3350, 3425, 3500, 3575, 3650, 3725, 3800, 3875, 3950, 4025, 4100, 4175, 4250, 4600,
};
/// `stop_clear` just after the CCA would delete its result as well, and a busy
/// channel would look like a stopped frame.
const send_clear_times = blk: {
    var times: [send_times.len - 2]i16 = undefined;
    var len: usize = 0;
    for (send_times) |at| if (at != 1200 and at != 1250) {
        times[len] = at;
        len += 1;
    };
    break :blk times;
};
const auto_ack_times = [_]i16{ 2100, 2150, 2200, 2250, 2300, 2340, 2400, 2480, 2520, 2600, 2680, 2720, 2800 };
const stops = [_]Op{ .stop_active, .stop_pending, .stop_all, .stop_idle, .stop_abort };
const holds = [_]Op{ .held, .held_abort, .held_clear };
const enhanced = [_]Class{ .data2, .poll2, .data2_ie, .poll2_ie };

pub const cases = blk: {
    @setEvalBranchQuota(50_000);
    const pauses = sweep(.{ .phase = .take_back }, &.{.pause}, &.{ -500, 16, 330, 1000, 2100, 2200, 2300 }) ++
        sweep(.{ .phase = .take_back, .class = .data2 }, &.{.pause}, &.{ -500, 16, 330, 1000, 2100, 2200, 2300 }) ++
        sweep(.{ .phase = .take_back, .class = .poll0 }, &.{.pause}, &.{ -500, 16, 330, 400, 500, 600 }) ++
        sweep(.{ .phase = .take_back, .class = .poll2 }, &.{.pause}, &.{ -500, 16, 330, 400, 500, 600 }) ++
        sweep(.{ .phase = .take_back, .ack = false }, &.{.pause}, &.{ -500, 1000 });
    const power = [_]Case{
        .{ .phase = .power }, .{ .phase = .power, .op = .power, .at = -500 }, .{ .phase = .power, .op = .power_filter },
    };
    break :blk each_class(.none, .classes, classes, true) ++
        each_class(.none, .classes, classes, false) ++
        [_]Case{.{ .phase = .take_back }} ++
        each_class(.cancel_filter, .take_back, classes, true) ++
        each_class(.cancel_filter, .take_back, &.{ .data0, .poll0, .data2 }, false) ++
        each_class(.cancel_filter_write, .take_back, &enhanced, true) ++
        each_class(.cancel_request, .take_back, classes, true) ++
        pauses ++
        [_]Case{.{ .phase = .take_back }} ++
        [_]Case{.{ .phase = .in_flight }} ++
        sweep(.{ .phase = .in_flight }, &.{ .receive, .receive_other, .csma, .csma_other, .idle, .idle_abort, .address, .no_detection, .accept_none, .accept_commands }, &frame_times) ++
        [_]Case{.{ .phase = .in_flight }} ++
        [_]Case{.{ .phase = .cca_alone }} ++
        sweep(.{ .phase = .cca_alone }, &.{ .cca, .cca_launch }, &cca_times) ++
        sweep(.{ .phase = .cca_alone }, &.{ .stop_none, .stop_active, .stop_pending, .stop_all }, &cca_stop_times) ++
        [_]Case{ .{ .phase = .stop, .scene = .dut_sends }, .{ .phase = .stop } } ++
        sweep(.{ .phase = .stop, .scene = .dut_sends }, &stops, &send_times) ++
        sweep(.{ .phase = .stop, .scene = .dut_sends }, &.{.stop_clear}, &send_clear_times) ++
        sweep(.{ .phase = .stop }, &stops ++ .{.stop_clear}, &auto_ack_times) ++
        sweep(.{ .phase = .stop, .scene = .dut_sends }, &holds, &.{ 3900, 4700 }) ++
        sweep(.{ .phase = .stop }, &holds, &.{2800}) ++
        [_]Case{ .{ .phase = .stop, .scene = .dut_sends }, .{ .phase = .stop } } ++
        [_]Case{.{ .phase = .underflow, .scene = .dut_sends }} ++
        sweep(.{ .phase = .underflow, .scene = .dut_sends }, &.{.underflow}, &.{ 1, 11, 40 }) ++
        [_]Case{.{ .phase = .calibration }} ++
        sweep(.{ .phase = .calibration }, &.{ .cal_vco, .cal_hfxo, .cal_compensate, .cal_pending }, &.{-3500}) ++
        each_class(.lag_events, .lag, &.{ .data0, .poll0, .data2, .poll2 }, true) ++
        each_class(.lag_frame, .lag, &.{ .data0, .poll0 }, false) ++

        // Interleaved, so that a drift of the link does not look like an effect.
        power ++ power ++ power ++ power;
};

/// Kept apart from the numbered trials: finds out whether the peer is there.
pub const link_id = std.math.maxInt(u32);
/// Numbers count on from loop to loop. The peer keeps no other state.
pub const Task = struct {
    id: u32,
    attempt: u8 = 0,

    pub const per_loop = cases.len * repetitions;

    pub fn index(self: Task) usize {
        return self.id / repetitions % cases.len;
    }

    pub fn case(self: Task) Case {
        return if (self.id == link_id) .{ .phase = .classes } else cases[self.index()];
    }

    /// For the probe. The second frame has the next one.
    pub fn sequence(self: Task) u8 {
        return @truncate(self.id *% 2);
    }
};

/// Differs between images whose schedules differ, which must not run together.
pub const fingerprint: u16 = blk: {
    @setEvalBranchQuota(200_000);
    var hash: u32 = 0x811c9dc5;
    for (cases) |case| for ([_]u16{
        @backingInt(case.phase), @backingInt(case.op),   @backingInt(case.scene),
        @backingInt(case.class), @intFromBool(case.ack), @bitCast(case.at),
    }) |value| {
        hash = (hash ^ value) *% 0x01000193;
    };
    break :blk @truncate(hash ^ hash >> 16);
};

pub const Frame = struct {
    bytes: [max_frame_len]u8 = @splat(0x5a),
    len: usize = 0,

    pub fn slice(self: *const Frame) []const u8 {
        return self.bytes[0..self.len];
    }

    fn put(self: *Frame, bytes: []const u8) void {
        @memcpy(self.bytes[self.len..][0..bytes.len], bytes);
        self.len += bytes.len;
    }

    fn put_u16(self: *Frame, value: u16) void {
        self.put(&.{ @truncate(value), @truncate(value >> 8) });
    }
};

const mic = [4]u8{ 0xa5, 0xa5, 0xa5, 0xa5 };
const data_request = 0x04;

/// The probe of a case without its FCS. Data frames fill up to `max_frame_len`.
/// No frame is encrypted: a "secured" one has the bit, an auxiliary header
/// (level 1, key index 1) and four octets where the MIC would be.
pub fn probe(case: Case, seq: u8) Frame {
    var frame: Frame = .{};
    if (case.class == .multipurpose) {
        // Long frame control: short addresses, destination PAN ID present.
        frame.put_u16(0x01ad | if (case.ack) @as(u16, 0x4000) else 0);
        frame.put(&.{seq});
        frame.put_u16(pan);
        frame.put_u16(dut);
        frame.put_u16(peer);
        frame.len = max_frame_len;
        return frame;
    }
    const shape = case.class.shape();
    const has_destination = case.class != .beacon and case.class != .no_destination;
    const elided = has_destination and case.class != .other_pan;
    const kind: u16 = if (case.class == .beacon) 0 else if (shape.poll) 3 else 1;
    frame.put_u16(kind | @as(u16, @intFromBool(shape.secured)) << 3 | @as(u16, @intFromBool(case.ack)) << 5 |
        @as(u16, @intFromBool(elided)) << 6 | @as(u16, @intFromBool(shape.ie)) << 9 |
        (if (has_destination) @as(u16, 2) << 10 else 0) | @as(u16, shape.version) << 12 |
        @as(u16, if (shape.extended) 3 else 2) << 14);
    frame.put(&.{seq});
    if (has_destination) {
        frame.put_u16(if (case.class == .broadcast_pan) 0xffff else pan);
        frame.put_u16(if (case.class == .other_node) stranger else dut);
    }
    if (!elided) frame.put_u16(if (case.class == .other_pan) 0x9999 else pan);
    if (shape.extended) frame.put(&.{ peer, 'r', 'a', 'd', 'i', 'o', 0, 1 }) else frame.put_u16(peer);
    if (shape.secured) frame.put(&.{ 0x09, seq, 0, 0, 0, 1 });
    if (shape.ie) frame.put_u16(0x3f80); // Header Termination 2
    if (case.class == .beacon) {
        frame.put(&.{ 0xff, 0xcf, 0, 0 });
    } else if (shape.poll) {
        frame.put(&.{data_request});
        if (shape.secured) frame.put(&mic);
    } else frame.len = max_frame_len;
    return frame;
}

pub const Kind = enum(u8) {
    /// Starts a trial.
    task = 1,
    /// The MG24's own frame under test.
    trial,
    report,
};

/// Everything but the probes and their ACKs.
pub const Message = struct {
    kind: Kind,
    task: Task,
    report: Report = .{},

    const header_len = 9;
    const body_len = 8 + Report.len;
    pub const len = header_len + body_len;

    pub fn encode(self: *const Message, request_ack: bool) Frame {
        var frame: Frame = .{};
        const to_dut = self.kind == .report;
        frame.put_u16(0x8841 | if (request_ack) @as(u16, 0x20) else 0);
        frame.put(&.{self.task.sequence()});
        frame.put_u16(pan);
        frame.put_u16(if (to_dut) dut else peer);
        frame.put_u16(if (to_dut) peer else dut);
        frame.put_u16(fingerprint);
        frame.put(&.{ @backingInt(self.kind), self.task.attempt });
        frame.put_u16(@truncate(self.task.id));
        frame.put_u16(@truncate(self.task.id >> 16));
        frame.put(&self.report.encode());
        return frame;
    }

    pub fn decode(bytes: []const u8) ?Message {
        if (bytes.len < len or bytes[0] & 0xdf != 0x41 or bytes[1] != 0x88) return null;
        const body = bytes[header_len..];
        if (std.mem.readInt(u16, body[0..2], .little) != fingerprint) return null;
        return .{
            .kind = std.enums.fromInt(Kind, body[2]) orelse return null,
            .task = .{ .id = std.mem.readInt(u32, body[4..8], .little), .attempt = body[3] },
            .report = Report.decode(body[8..][0..Report.len]) orelse return null,
        };
    }
};

/// What the peer saw of one trial.
pub const Report = struct {
    probes: [2]Probe = @splat(.{}),
    /// Frames of the MG24 with this trial's number.
    good: u8 = 0,
    /// Frames with a bad FCS, from anyone.
    bad: u8 = 0,
    /// SFD of the first of either.
    first_us: i16 = 0,

    pub const Sent = enum(u8) {
        none,
        sent,
        missed,
        /// Sent, but another frame hid whether an ACK came.
        disturbed,
    };
    pub const AckKind = enum(u8) { none, imm, enh };
    pub const Probe = struct {
        sent: Sent = .none,
        /// The SFD against its place in the slot.
        offset_us: i16 = 0,
        ack: AckKind = .none,
        rssi: i8 = 0,
        /// From the SFD of the probe to that of the ACK.
        ack_us: i16 = 0,

        const len = 7;
    };

    const len = 2 * Probe.len + 4;

    fn encode(self: *const Report) [len]u8 {
        var out: [len]u8 = undefined;
        for (self.probes, 0..) |sent, i| {
            const part = out[i * Probe.len ..][0..Probe.len];
            part[0] = @backingInt(sent.sent);
            std.mem.writeInt(i16, part[1..3], sent.offset_us, .little);
            part[3] = @backingInt(sent.ack);
            part[4] = @bitCast(sent.rssi);
            std.mem.writeInt(i16, part[5..7], sent.ack_us, .little);
        }
        const rest = out[2 * Probe.len ..];
        rest[0] = self.good;
        rest[1] = self.bad;
        std.mem.writeInt(i16, rest[2..4], self.first_us, .little);
        return out;
    }

    fn decode(bytes: *const [len]u8) ?Report {
        var self: Report = undefined;
        for (&self.probes, 0..) |*sent, i| {
            const part = bytes[i * Probe.len ..][0..Probe.len];
            sent.* = .{
                .sent = std.enums.fromInt(Sent, part[0]) orelse return null,
                .offset_us = std.mem.readInt(i16, part[1..3], .little),
                .ack = std.enums.fromInt(AckKind, part[3]) orelse return null,
                .rssi = @bitCast(part[4]),
                .ack_us = std.mem.readInt(i16, part[5..7], .little),
            };
        }
        const rest = bytes[2 * Probe.len ..];
        self.good = rest[0];
        self.bad = rest[1];
        self.first_us = std.mem.readInt(i16, rest[2..4], .little);
        return self;
    }
};

pub fn delta(now: u32, then: u32) i32 {
    return @bitCast(now -% then);
}

/// RAIL's event bits. `rail_events.zig` checks them against the SDK.
pub const Event = enum(u6) {
    ack_timeout = 1,
    rx = 3,
    sync = 6,
    sync1 = 7,
    rx_error = 8,
    rx_overflow = 10,
    rx_filtered = 11,
    scheduled = 13,
    rx_aborted = 16,
    filter = 17,
    request = 21,
    tx = 24,
    ack = 25,
    tx_aborted = 26,
    ack_aborted = 27,
    tx_blocked = 28,
    ack_blocked = 29,
    tx_underflow = 30,
    ack_underflow = 31,
    clear = 32,
    busy = 33,
    cca_retry = 34,
    cca = 35,
    tx_started = 36,
    tx_missed = 37,
    cal_needed = 41,

    pub fn mask(self: Event) u64 {
        return @as(u64, 1) << @backingInt(self);
    }

    pub fn any(comptime list: []const Event) u64 {
        comptime var result: u64 = 0;
        inline for (list) |event| result |= comptime event.mask();
        return result;
    }
};
pub const rx_completions = Event.any(&.{ .rx, .rx_error, .rx_overflow, .rx_filtered, .rx_aborted });
pub const ack_completions = Event.any(&.{ .ack, .ack_aborted, .ack_blocked, .ack_underflow });
const tx_completions = Event.any(&.{ .tx, .tx_aborted, .tx_blocked, .tx_underflow });
pub const all_events = blk: {
    var result: u64 = 0;
    for (std.enums.values(Event)) |event| result |= event.mask();
    break :blk result;
};

/// How far RAIL's octet count runs behind the air. An octet n of the PHR and
/// what follows ends n * 32 us after the SFD.
pub const Lag = struct {
    first: u16,
    last: u16,
    min_us: i32,
    max_us: i32,

    /// Call right after the count has gone up to `octets`.
    pub fn add(lag: *?Lag, octets: u16, since_sfd: i32) void {
        const behind = since_sfd - @as(i32, octets) * octet_us;
        if (lag.*) |*known| {
            known.last = octets;
            known.min_us = @min(known.min_us, behind);
            known.max_us = @max(known.max_us, behind);
        } else lag.* = .{ .first = octets, .last = octets, .min_us = behind, .max_us = behind };
    }
};

/// One RAIL callback.
pub const Sample = struct {
    flags: u64,
    time: u32,
    /// Octets of the arriving frame that RAIL has, with the PHR.
    octets: ?u16 = null,
    /// `sl_rail_radio_state_detail_t`
    state: u8 = 0,
    acts: [2]?Act = @splat(null),
    lag: ?Lag = null,

    /// A RAIL call that the callback made.
    pub const Act = struct { name: enum { cancel, write, power }, status: u32 };

    /// Coalesced events are joined by "+": their order is not known.
    pub fn write(self: *const Sample, w: *std.Io.Writer, origin: u32, lag_shift: i32) std.Io.Writer.Error!void {
        try write_names(w, self.flags);
        try w.print("@{d}", .{delta(self.time, origin)});
        if (self.octets) |octets| try w.print(":{d}", .{octets});
        try w.print("/{x}", .{self.state});
        for (self.acts) |act| if (act) |done| try w.print("={t}:{d}", .{ done.name, done.status });
        if (self.lag) |lag| try w.print("~{d}-{d}:{d}..{d}", .{ lag.first, lag.last, lag.min_us + lag_shift, lag.max_us + lag_shift });
    }
};

fn write_names(w: *std.Io.Writer, flags: u64) std.Io.Writer.Error!void {
    var first = true;
    for (std.enums.values(Event)) |event| if (flags & event.mask() != 0) {
        if (!first) try w.writeByte('+');
        first = false;
        try w.writeAll(@tagName(event));
    };
    const rest = flags & ~all_events;
    if (rest != 0 or first) try w.print("{s}0x{x}", .{ if (first) "" else "+", rest });
}

/// The callback pushes. The foreground resets and copies with RAIL masked.
pub const Ring = struct {
    samples: [capacity]Sample = undefined,
    count: usize = 0,
    dropped: u32 = 0,

    pub const capacity = 24;

    pub fn push(self: *Ring, sample: Sample) void {
        if (self.count == capacity) {
            self.dropped +|= 1;
            return;
        }
        self.samples[self.count] = sample;
        self.count += 1;
    }

    pub fn items(self: *const Ring) []const Sample {
        return self.samples[0..self.count];
    }

    pub fn callbacks_with(self: *const Ring, flags: u64) u32 {
        var count: u32 = 0;
        for (self.items()) |sample| count += @intFromBool(sample.flags & flags != 0);
        return count;
    }
};

/// What the radio did while RAIL's interrupts were masked, from its state in
/// quick succession.
pub const Activity = struct {
    last: u8 = 0,
    /// A reception ended. The state does not tell whether its FCS was right.
    received: bool = false,
    sent: bool = false,

    /// Of `sl_rail_radio_state_detail_t`. `rail_events.zig` checks them against the SDK.
    pub const receiving = 0x12;
    pub const sending = 0x14;
    /// Idle, receive, transmit, transition and active.
    pub const state_mask = 0x1f;

    pub fn note(self: *Activity, detail: u8) void {
        const state = detail & state_mask;
        if (state == self.last) return;
        if (self.last == receiving) self.received = true;
        if (self.last == sending) self.sent = true;
        self.last = state;
    }
};

pub const Verdict = enum {
    ok,
    /// RAIL asserted, so its state is unknown from here on.
    assertion,
    trace_overflow,
    task_not_sent,
    /// The FIFO did not take the octets that the case asks for.
    not_loaded,
    no_report,
    probe_not_sent,
    second_not_sent,
    /// The boards disagree on when the probe was on the air.
    probe_time,
    /// RAIL refused the operation that the call under test was to meet.
    refused,
    /// A call is missing.
    no_call,
    /// The call did not come at its place in the sweep.
    late_call,
    /// The MG24's own frame was not where the sweep expects it.
    own_time,
    /// The event under test did not wait when the call of a `held` trial came.
    not_pending,
    /// A frame, its ACK or what the trial reads from it was missed, on either board.
    unheard,
    /// An undisturbed exchange went wrong. This stays: a retry must not hide it.
    control,

    pub fn retry(self: Verdict) bool {
        return switch (self) {
            .ok, .assertion, .trace_overflow, .control => false,
            else => true,
        };
    }
};

const tolerance_us = 30;
/// Less than half the distance between two steps, so that no call counts for the
/// step beside its own.
const call_tolerance_us = 14;
/// The clocks of both radios have fixed offsets to the air. `rail_events.zig`
/// learns their sum. More than this is another frame.
const skew_tolerance_us = 200;

/// Whether a trial measured what its line says. The answer does not matter here.
pub const Evidence = struct {
    case: Case,
    report: ?Report,
    ring: *const Ring,
    task_sent: bool = true,
    /// The FIFO took exactly the octets of the case.
    loaded: bool = true,
    assertions: u32 = 0,
    calls: usize = 0,
    /// The status of the call that starts the MG24's own operation was an error.
    refused: bool = false,
    /// Start of the timed call that was furthest from when it was due.
    late_us: i32 = 0,
    /// RAIL's time at the start of the last call.
    called: u32 = 0,
    /// Between the start of a hold and its call.
    held: Activity = .{},
    /// RAIL's time at the start of the MG24's own operation.
    began: u32 = 0,
    /// Preamble of the MG24's own frame, from its TX_STARTED event and since `began`.
    own_start: ?i32 = null,
    /// RAIL's time of the probe's SFD against the expected one, if it received it.
    skew_us: ?i32 = null,
    /// The same for a probe that the peer sent at its exact place, from earlier ones.
    bias_us: i32 = 0,

    pub fn judge(self: *const Evidence) Verdict {
        const case = self.case;
        if (self.assertions != 0) return .assertion;
        if (self.ring.dropped != 0) return .trace_overflow;
        if (!self.task_sent) return .task_not_sent;
        if (!self.loaded) return .not_loaded;
        const report = self.report orelse return .no_report;
        const first, const second = report.probes;
        if (case.scene == .peer_sends) {
            if (first.sent != .sent) return .probe_not_sent;
            if (case.second() and second.sent != .sent) return .second_not_sent;
            // A raw probe carries no sweep, and its line counts from its own SFD.
            if (!case.is_raw() and @abs(first.offset_us) > tolerance_us) return .probe_time;
            if (self.skew_us) |skew| if (@abs(skew - first.offset_us) > skew_tolerance_us) return .probe_time;
        }
        if (self.refused) return .refused;
        if (self.calls < case.calls()) return .no_call;
        if (!case.op.in_callback()) {
            // The sweep counts from the same zero as the line: the probe on the air.
            const shift = if (case.starts_operation()) 0 else self.skew_us orelse first.offset_us + self.bias_us;
            if (@abs(self.late_us - shift) > call_tolerance_us) return .late_call;
        }
        if (!self.own_frame_in_place()) return .own_time;
        if (case.is_control()) {
            const result = self.judge_control(report);
            if (result != .ok) return result;
        }
        if (case.scene == .peer_sends and case.op.in_callback() and
            self.ring.callbacks_with(rx_completions | Event.any(&.{ .sync, .sync1, .filter })) == 0) return .unheard;
        if (case.op == .power_filter and !self.has_power_call()) return .no_call;
        if (case.phase == .power and (first.ack == .none or self.skew_us == null)) return .unheard;
        // A Data Request can be complete before RAIL reports anything of it.
        if (case.phase == .lag and !case.class.shape().poll and !self.has_lag()) return .unheard;
        return if (self.is_pending(report)) .ok else .not_pending;
    }

    /// RAIL puts off the frame when the channel is busy, and the steps after the CCA
    /// then meet another part of it.
    fn own_frame_in_place(self: *const Evidence) bool {
        const case = self.case;
        if (case.scene != .dut_sends or case.op.in_callback() or case.op == .underflow) return true;
        if (self.own_start orelse self.start_after_clear()) |start| return @abs(start - own_start_us) <= call_tolerance_us;
        // A stop before the frame leaves no start.
        return case.at < own_start_us and self.ring.callbacks_with(Event.busy.mask()) == 0;
    }

    /// Where the MG24's own frame follows a clear channel. A call can delete the
    /// TX_STARTED event that waits for it. Behind the call the callback is late.
    fn start_after_clear(self: *const Evidence) ?i32 {
        for (self.ring.items()) |sample| {
            const time = delta(sample.time, self.began);
            if (sample.flags & Event.clear.mask() != 0 and time < self.case.at) return time + clear_to_start_us;
        }
        return null;
    }

    /// Whether the events of a `held` trial came during its hold, and all of them.
    fn is_pending(self: *const Evidence, report: Report) bool {
        const wanted = self.case.held_events();
        if (wanted == 0) return true;
        if (wanted & Event.rx.mask() != 0 and !self.held.received) return false;
        if (wanted & Event.any(&.{ .tx, .ack }) != 0 and !self.held.sent) return false;
        var missing = wanted;
        for (self.ring.items()) |sample| {
            if (delta(sample.time, self.called) < 0) {
                if (sample.flags & wanted != 0) return false;
            } else if (sample.flags & (rx_completions | ack_completions | tx_completions) != 0) {
                // Another completion in their place is that of a damaged frame.
                if (sample.flags & missing == 0) return false;
                missing &= ~sample.flags;
                if (missing == 0) return true;
            }
        }
        if (missing != wanted) return false;
        // The call can have deleted them. The `held` trial of the same step shows that
        // they wait there, and the peer that this exchange went the same way.
        return self.case.op != .held and switch (self.case.scene) {
            .peer_sends => report.probes[0].ack == .imm,
            .dut_sends => report.good == 1 and report.bad == 0,
        };
    }

    fn has_power_call(self: *const Evidence) bool {
        for (self.ring.items()) |sample| for (sample.acts) |act| {
            if (act) |made| if (made.name == .power) return true;
        };
        return false;
    }

    fn has_lag(self: *const Evidence) bool {
        for (self.ring.items()) |sample| if (sample.lag != null) return self.skew_us != null;
        return false;
    }

    /// Tells an exchange that went wrong from one of which a part was not heard.
    fn judge_control(self: *const Evidence, report: Report) Verdict {
        const received = self.ring.callbacks_with(Event.rx.mask());
        if (self.case.scene == .dut_sends) {
            const sent = self.ring.callbacks_with(Event.tx.mask());
            if (received > 1 or sent > 1 or report.good > sent or
                self.ring.callbacks_with(Event.any(&.{ .tx_aborted, .tx_underflow })) != 0) return .control;
            return if (received == 1 and report.good == 1) .ok else .unheard;
        }
        const frames: usize = if (self.case.second()) 2 else 1;
        var answers: u32 = 0;
        for (report.probes[0..frames]) |sent| {
            if (sent.ack == .enh) return .control;
            answers += @intFromBool(sent.ack == .imm);
        }
        const acked = self.ring.callbacks_with(Event.ack.mask());
        const wanted = if (self.case.ack) received else 0;
        const attempted = self.ring.callbacks_with(ack_completions);
        if (acked != wanted or attempted != wanted or answers > acked) return .control;
        return if (received >= frames and (!self.case.ack or answers == frames)) .ok else .unheard;
    }
};

/// The probe that an ACK answers, by its distance from the first one, and the
/// format of the ACK. Null if the frame answers none of a trial.
pub fn answer(bytes: []const u8, first_sequence: u8) ?struct { index: u8, kind: Report.AckKind } {
    // Frame type ACK with a sequence number.
    if (bytes.len < 3 or bytes[0] & 7 != 2 or bytes[1] & 1 != 0) return null;
    const index = bytes[2] -% first_sequence;
    return if (index > 1) null else .{ .index = index, .kind = if (bytes[1] >> 4 & 3 == 2) .enh else .imm };
}

/// What the MG24 keeps across a reset, so that a trial that hangs or breaks RAIL
/// costs only its case.
pub const Progress = struct {
    state: State = .idle,
    /// The trial that runs or ran last.
    id: u32 = 0,
    /// Trials that the current phase has lost.
    lost: u32 = 0,
    /// The loop's first trial.
    first_id: u32 = 0,
    /// Failed phases of the loop.
    broken: u32 = 0,

    pub const State = enum(u32) {
        idle = 0x1dfe,
        running = 0x2edb,
        assertion = 0x3cd5,
        /// Between two trials, or on the way to the first one after a reset.
        finished = 0x4b7a,
        _,
    };

    pub fn next_id(self: Progress) u32 {
        return self.id +% 1;
    }

    /// Progress to go on from and to keep at once, so that another reset before the
    /// next trial finds it. Null if the reset interrupted nothing.
    pub fn after_reset(self: Progress, watchdog: bool, software: bool) ?Progress {
        const last = switch (self.state) {
            // A hang costs the rest of its case: it would come again.
            .running => if (watchdog) (self.id / repetitions + 1) *% repetitions -% 1 else return null,
            .finished => if (watchdog) self.id else return null,
            .assertion => if (software) self.id else return null,
            .idle, _ => return null,
        };
        var next = self;
        next.state = .finished;
        next.id = last;
        next.lost +|= 1;
        return next;
    }
};

/// The distinct event sequences of a case, each with how often and when.
pub const Summary = struct {
    sequences: [repetitions]Sequence = undefined,
    count: usize = 0,

    pub const Sequence = struct {
        flags: [Ring.capacity]u64 = undefined,
        min: [Ring.capacity]i32 = undefined,
        max: [Ring.capacity]i32 = undefined,
        len: usize,
        count: u32 = 1,
        acked: u32 = 0,
        second_acked: u32 = 0,
        heard: u32 = 0,
        /// Of the last call.
        shortest: u32 = std.math.maxInt(u32),
        longest: u32 = 0,

        pub fn write(self: *const Sequence, w: *std.Io.Writer) std.Io.Writer.Error!void {
            try w.print("n={d} acked={d} acked2={d} heard={d}", .{ self.count, self.acked, self.second_acked, self.heard });
            if (self.longest >= self.shortest) try w.print(" took={d}..{d}", .{ self.shortest, self.longest });
            try w.writeAll(" ev=");
            for (0..self.len) |i| {
                if (i != 0) try w.writeByte(',');
                try write_names(w, self.flags[i]);
                try w.print("@{d}..{d}", .{ self.min[i], self.max[i] });
            }
        }
    };

    pub fn add(self: *Summary, samples: []const Sample, origin: u32, report: Report, took: ?u32) void {
        const entry = for (self.sequences[0..self.count]) |*known| {
            if (known.len != samples.len) continue;
            for (known.flags[0..known.len], samples) |flags, sample| {
                if (flags != sample.flags) break;
            } else {
                known.count += 1;
                break known;
            }
        } else blk: {
            const new = &self.sequences[self.count];
            self.count += 1;
            new.* = .{ .len = samples.len };
            for (samples, 0..) |sample, i| {
                new.flags[i] = sample.flags;
                new.min[i] = std.math.maxInt(i32);
                new.max[i] = std.math.minInt(i32);
            }
            break :blk new;
        };
        for (samples, 0..) |sample, i| {
            const time = delta(sample.time, origin);
            entry.min[i] = @min(entry.min[i], time);
            entry.max[i] = @max(entry.max[i], time);
        }
        entry.acked += @intFromBool(report.probes[0].ack != .none);
        entry.second_acked += @intFromBool(report.probes[1].ack != .none);
        entry.heard += @intFromBool(report.good != 0);
        if (took) |us| {
            entry.shortest = @min(entry.shortest, us);
            entry.longest = @max(entry.longest, us);
        }
    }
};

/// Of the calls made while a frame arrived, for one operation: how often did that
/// frame still get its ACK, and how often did the next frame get none?
pub const Admission = struct {
    calls: u32 = 0,
    kept: u32 = 0,
    closed: u32 = 0,

    pub fn add(self: *Admission, case: Case, report: Report) void {
        // From the end of the SFD to the last sweep step inside the ACK.
        if (case.at < 0 or case.at > 2688) return;
        self.calls += 1;
        self.kept += @intFromBool(report.probes[0].ack != .none);
        self.closed += @intFromBool(report.probes[1].ack == .none);
    }
};

/// Strength of the ACKs at the peer, for one operation.
pub const Strength = struct {
    min: i8 = std.math.maxInt(i8),
    max: i8 = std.math.minInt(i8),

    pub fn add(self: *Strength, rssi: i8) void {
        self.min = @min(self.min, rssi);
        self.max = @max(self.max, rssi);
    }
};

const testing = std.testing;

test "the phases are in order, and each one has a control or its own check" {
    var last: u8 = 1;
    for (cases) |case| {
        const phase = @backingInt(case.phase);
        try testing.expect(phase == last or phase == last + 1);
        last = phase;
        // Only the driver's exact start time lets a call sweep across a frame.
        if (case.is_raw()) try testing.expect(case.op.in_callback() and !case.second());
    }
    try testing.expectEqual(phases.len, last);
    for (phases) |phase| {
        for (cases) |case| {
            if (case.phase == phase and (case.is_control() or phase == .lag)) break;
        } else return error.PhaseWithoutControl;
    }
    // The longest call and the frames after it end before the trace does.
    for (cases) |case| if (case.scene == .dut_sends) try testing.expect(probe_us + @as(u32, @intCast(case.at)) + 1000 < close_us);
}

test "a loop fits in three minutes" {
    // One trace line and a share of the summary for each trial, at 115200 baud.
    const line_us = (400 + 260 / repetitions) * 10_000_000 / 115_200;
    // The task's backoff comes before the slot. The report comes within a backoff
    // and a retry of its time in most slots.
    const slot_us = 2_500 + report_us + 4_000;
    try testing.expect(Task.per_loop * (line_us + slot_us) < 170_000_000);
}

test "probes have the layout of their class" {
    const plain = probe(.{ .phase = .classes }, 7);
    try testing.expectEqualSlices(u8, &.{ 0x61, 0x88, 7, 0x47, 0x4d, dut, 0, peer, 0, 0x5a }, plain.slice()[0..10]);
    try testing.expectEqual(max_frame_len, plain.len);
    const secured = probe(.{ .phase = .classes, .class = .poll2_sec_ie }, 99);
    try testing.expectEqualSlices(u8, &.{ 0x6b, 0xaa, 99, 0x47, 0x4d, dut, 0, peer, 0, 9, 99, 0, 0, 0, 1, 0x80, 0x3f, 4, 0xa5, 0xa5, 0xa5, 0xa5 }, secured.slice());
    const extended = probe(.{ .phase = .classes, .class = .poll1_ext, .ack = false }, 1);
    try testing.expectEqualSlices(u8, &.{ 0x43, 0xd8, 1, 0x47, 0x4d, dut, 0, peer, 'r', 'a', 'd', 'i', 'o', 0, 1, 4 }, extended.slice());
    const beacon = probe(.{ .phase = .classes, .class = .beacon, .ack = false }, 2);
    try testing.expectEqualSlices(u8, &.{ 0x00, 0x80, 2, 0x47, 0x4d, peer, 0, 0xff, 0xcf, 0, 0 }, beacon.slice());
    const unaddressed = probe(.{ .phase = .classes, .class = .no_destination }, 3);
    try testing.expectEqualSlices(u8, &.{ 0x21, 0x80, 3, 0x47, 0x4d, peer, 0, 0x5a }, unaddressed.slice()[0..8]);
    const foreign = probe(.{ .phase = .classes, .class = .other_pan }, 4);
    try testing.expectEqualSlices(u8, &.{ 0x21, 0x88, 4, 0x47, 0x4d, dut, 0, 0x99, 0x99, peer, 0 }, foreign.slice()[0..11]);
    const multipurpose = probe(.{ .phase = .classes, .class = .multipurpose }, 5);
    try testing.expectEqualSlices(u8, &.{ 0xad, 0x41, 5, 0x47, 0x4d, dut, 0, peer, 0, 0x5a }, multipurpose.slice()[0..10]);
}

test "messages survive the air and reject another schedule" {
    const sent: Message = .{ .kind = .report, .task = .{ .id = 0xdeadbeef, .attempt = 2 }, .report = .{
        .probes = .{ .{ .sent = .sent, .offset_us = -3, .ack = .enh, .rssi = -40, .ack_us = 2496 }, .{ .sent = .missed } },
        .good = 1,
        .bad = 2,
        .first_us = -300,
    } };
    var frame = sent.encode(true);
    try testing.expectEqual(Message.len, frame.len);
    try testing.expectEqualDeep(sent, Message.decode(frame.slice()).?);
    frame.bytes[9] ^= 1;
    try testing.expectEqual(null, Message.decode(frame.slice()));
    try testing.expectEqual(null, Message.decode(probe(.{ .phase = .classes }, 0).slice()));
}

test "a full ring counts what it drops" {
    var ring: Ring = .{};
    for (0..Ring.capacity + 2) |i| ring.push(.{ .flags = Event.sync.mask(), .time = @intCast(i) });
    try testing.expectEqual(Ring.capacity, ring.items().len);
    try testing.expectEqual(2, ring.dropped);
    try testing.expectEqual(0, ring.items()[0].time);
}

test "a trace line shows coalesced events, calls and lag" {
    var buffer: [128]u8 = undefined;
    var w: std.Io.Writer = .fixed(&buffer);
    var lag: ?Lag = null;
    Lag.add(&lag, 8, 270);
    Lag.add(&lag, 9, 300);
    const sample: Sample = .{
        .flags = Event.any(&.{ .filter, .request }) | 1 << 50,
        .time = 5,
        .octets = 11,
        .state = 0x12,
        .acts = .{ .{ .name = .cancel, .status = 0 }, null },
        .lag = lag,
    };
    try sample.write(&w, 0xffff_fffb, 1);
    try testing.expectEqualStrings("filter+request+0x4000000000000@10:11/12=cancel:0~8-9:13..15", w.buffered());
}

test "summaries keep each order apart and the extremes across a clock wrap" {
    const filter: Sample = .{ .flags = Event.filter.mask(), .time = 4 };
    const request: Sample = .{ .flags = Event.request.mask(), .time = 10 };
    const acked: Report = .{ .probes = .{ .{ .ack = .imm }, .{} }, .good = 1 };
    var summary: Summary = .{};
    summary.add(&.{ filter, request }, 0xffff_fffe, acked, 7);
    summary.add(&.{ filter, request }, 0, .{}, 3);
    summary.add(&.{ request, filter }, 0, .{}, null);
    try testing.expectEqual(2, summary.count);
    var buffer: [128]u8 = undefined;
    var w: std.Io.Writer = .fixed(&buffer);
    try summary.sequences[0].write(&w);
    try testing.expectEqualStrings("n=2 acked=1 acked2=0 heard=1 took=3..7 ev=filter@4..6,request@10..12", w.buffered());
    w = .fixed(&buffer);
    try summary.sequences[1].write(&w);
    try testing.expectEqualStrings("n=1 acked=0 acked2=0 heard=0 ev=request@10..10,filter@4..4", w.buffered());
}

test "a trial counts only with its evidence" {
    var ring: Ring = .{};
    ring.push(.{ .flags = Event.any(&.{ .rx, .ack }), .time = 0 });
    const good: Report = .{ .probes = .{ .{ .sent = .sent, .ack = .imm }, .{} } };
    var evidence: Evidence = .{ .case = .{ .phase = .classes }, .report = good, .ring = &ring, .skew_us = 2 };
    try testing.expectEqual(.ok, evidence.judge());
    // A control needs the ACK that the peer did not hear, a real trial does not.
    evidence.report.?.probes[0].ack = .none;
    try testing.expectEqual(.unheard, evidence.judge());
    try testing.expect(evidence.judge().retry());
    evidence.case.op = .cancel_filter;
    try testing.expectEqual(.ok, evidence.judge());
    evidence.case.op = .idle;
    try testing.expectEqual(.no_call, evidence.judge());
    evidence.calls = 1;
    try testing.expectEqual(.ok, evidence.judge());
    evidence.late_us = 15;
    try testing.expectEqual(.ok, evidence.judge());
    evidence.late_us = 17;
    try testing.expectEqual(.late_call, evidence.judge());
    evidence.skew_us = -201;
    try testing.expectEqual(.probe_time, evidence.judge());
    evidence.report.?.probes[0].sent = .missed;
    try testing.expectEqual(.probe_not_sent, evidence.judge());
    evidence.report.?.probes[0].sent = .disturbed;
    try testing.expectEqual(.probe_not_sent, evidence.judge());
    evidence.report = null;
    try testing.expectEqual(.no_report, evidence.judge());
    evidence.loaded = false;
    try testing.expectEqual(.not_loaded, evidence.judge());
    try testing.expect(evidence.judge().retry());
    ring.dropped = 1;
    try testing.expectEqual(.trace_overflow, evidence.judge());
    evidence.assertions = 1;
    try testing.expectEqual(.assertion, evidence.judge());
}

test "a call counts for the step at which it met the probe" {
    const ring: Ring = .{};
    var evidence: Evidence = .{
        .case = .{ .phase = .in_flight, .op = .idle, .at = 330 },
        .report = .{ .probes = .{ .{ .sent = .sent }, .{ .sent = .sent } } },
        .ring = &ring,
        .calls = 1,
        .skew_us = 30,
    };
    // On its schedule, but at the step of 300 by the frame that RAIL received.
    try testing.expectEqual(.late_call, evidence.judge());
    evidence.late_us = 30;
    try testing.expectEqual(.ok, evidence.judge());
    // RAIL stamped no frame, so its place comes from the peer.
    evidence.skew_us = null;
    try testing.expectEqual(.late_call, evidence.judge());
    evidence.bias_us = 12;
    evidence.report.?.probes[0].offset_us = 10;
    try testing.expectEqual(.ok, evidence.judge());
    evidence.late_us = 7;
    try testing.expectEqual(.late_call, evidence.judge());
}

test "a control that went wrong stays, and a frame that got lost is tried again" {
    var ring: Ring = .{};
    ring.push(.{ .flags = Event.any(&.{ .rx, .ack }), .time = 0 });
    var evidence: Evidence = .{
        .case = .{ .phase = .classes, .ack = false },
        .report = .{ .probes = .{ .{ .sent = .sent }, .{} } },
        .ring = &ring,
        .skew_us = 0,
    };
    // An ACK that nobody asked for, by RAIL's account and by the peer's.
    try testing.expectEqual(.control, evidence.judge());
    try testing.expect(!evidence.judge().retry());
    ring.samples[0].flags = Event.rx.mask();
    try testing.expectEqual(.ok, evidence.judge());
    evidence.report.?.probes[0].ack = .imm;
    try testing.expectEqual(.control, evidence.judge());
    evidence.report.?.probes[0].ack = .none;
    ring.samples[0].flags = Event.any(&.{ .rx, .ack_underflow });
    try testing.expectEqual(.control, evidence.judge());
    ring.samples[0].flags = Event.rx.mask();
    // The frame arrived, and RAIL sent no ACK.
    evidence.case.ack = true;
    evidence.report.?.probes[0].ack = .none;
    try testing.expectEqual(.control, evidence.judge());
    ring.samples[0].flags = Event.rx_error.mask();
    try testing.expectEqual(.unheard, evidence.judge());
    ring.samples[0].flags = Event.any(&.{ .rx, .ack });
    evidence.report.?.probes[0].ack = .enh;
    try testing.expectEqual(.control, evidence.judge());

    evidence.case = .{ .phase = .stop, .scene = .dut_sends };
    evidence.calls = 1;
    evidence.report = .{ .good = 1 };
    ring.samples[0].flags = Event.any(&.{ .tx, .rx });
    try testing.expectEqual(.ok, evidence.judge());
    ring.samples[0].flags = Event.tx.mask();
    try testing.expectEqual(.unheard, evidence.judge());
    evidence.report.?.good = 0;
    try testing.expectEqual(.unheard, evidence.judge());
    ring.samples[0].flags = Event.tx_aborted.mask();
    try testing.expectEqual(.control, evidence.judge());
}

test "no call can count for the step beside its own" {
    for (cases, 0..) |case, i| {
        if (case.op.in_callback() or case.op == .underflow) continue;
        for (cases[0..i]) |other| {
            if (case.phase != other.phase or case.op != other.op or case.scene != other.scene or
                case.class != other.class or case.ack != other.ack or case.at == other.at) continue;
            try testing.expect(@abs(case.at - other.at) > 2 * call_tolerance_us);
        }
    }
}

test "a trial needs every call and the operation that they meet" {
    var ring: Ring = .{};
    ring.push(.{ .flags = Event.rx.mask(), .time = 0 });
    var evidence: Evidence = .{
        .case = .{ .phase = .cca_alone, .op = .cca_launch },
        .report = .{ .probes = .{ .{ .sent = .sent }, .{} } },
        .ring = &ring,
        .calls = 1,
    };
    // The CCA never ended, so nothing was scheduled.
    try testing.expectEqual(.no_call, evidence.judge());
    evidence.calls = 2;
    try testing.expectEqual(.ok, evidence.judge());
    evidence.case.op = .stop_all;
    evidence.calls = 1;
    try testing.expectEqual(.no_call, evidence.judge());
    evidence.calls = 2;
    try testing.expectEqual(.ok, evidence.judge());
    evidence.refused = true;
    try testing.expectEqual(.refused, evidence.judge());

    try testing.expectEqual(0, (Case{ .phase = .classes }).calls());
    try testing.expectEqual(1, (Case{ .phase = .underflow, .scene = .dut_sends }).calls());
    try testing.expectEqual(1, (Case{ .phase = .underflow, .scene = .dut_sends, .op = .underflow }).calls());
    try testing.expectEqual(3, (Case{ .phase = .stop, .scene = .dut_sends, .op = .stop_idle }).calls());
    try testing.expectEqual(2, (Case{ .phase = .stop, .op = .stop_idle }).calls());
    try testing.expectEqual(2, (Case{ .phase = .stop, .scene = .dut_sends, .op = .held }).calls());
}

test "a power set in the filter event needs that event" {
    var ring: Ring = .{};
    ring.push(.{ .flags = Event.rx.mask(), .time = 0 });
    const evidence: Evidence = .{
        .case = .{ .phase = .power, .op = .power_filter },
        .report = .{ .probes = .{ .{ .sent = .sent, .ack = .imm }, .{} } },
        .ring = &ring,
        .skew_us = 0,
    };
    try testing.expectEqual(.no_call, evidence.judge());
    ring.samples[0].acts[0] = .{ .name = .power, .status = 0 };
    try testing.expectEqual(.ok, evidence.judge());
}

test "a stop counts only if the MG24's own frame is in its place" {
    var ring: Ring = .{};
    var evidence: Evidence = .{
        .case = .{ .phase = .stop, .scene = .dut_sends, .op = .stop_all, .at = 1250 },
        .report = .{},
        .ring = &ring,
        .calls = 2,
        .began = 500,
    };
    try testing.expectEqual(.ok, evidence.judge());
    evidence.case.at = 1350;
    try testing.expectEqual(.own_time, evidence.judge());
    evidence.own_start = 1323;
    try testing.expectEqual(.ok, evidence.judge());
    // One more backoff.
    evidence.own_start = 2323;
    try testing.expectEqual(.own_time, evidence.judge());
    // The call deleted the event of the frame, but not that of the channel.
    evidence.own_start = null;
    ring.push(.{ .flags = Event.clear.mask(), .time = 1700 });
    try testing.expectEqual(.ok, evidence.judge());
    ring.samples[0].time = 2700;
    try testing.expectEqual(.own_time, evidence.judge());
    evidence.case.at = 2600;
    evidence.case.op = .stop_clear;
    evidence.calls = 3;
    try testing.expectEqual(.own_time, evidence.judge());
    // The mask kept this callback until after the call.
    evidence.case.at = 1200;
    evidence.case.op = .stop_idle;
    ring.samples[0].time = 1725;
    try testing.expectEqual(.ok, evidence.judge());
    ring.samples[0].flags = Event.busy.mask();
    try testing.expectEqual(.own_time, evidence.judge());
}

test "every hold spans the end of what its events report, and has a trial without a call" {
    for (cases) |case| {
        const wanted = case.held_events();
        if (wanted == 0) continue;
        for (cases) |other| {
            if (other.op == .held and other.scene == case.scene and other.at == case.at) break;
        } else return error.HoldWithoutControl;
        const start: i32 = if (case.scene == .dut_sends) own_end_us else frame_us;
        const ends = [_]struct { u64, i32 }{
            .{ if (case.scene == .dut_sends) Event.tx.mask() else Event.rx.mask(), start },
            .{ if (case.scene == .dut_sends) Event.rx.mask() else Event.ack.mask(), start + ack_us },
        };
        for (ends) |end| if (wanted & end[0] != 0) {
            try testing.expect(case.at - held_us + 100 < end[1] and end[1] + 100 < case.at);
        };
    }
}

test "a held trial counts only if its events waited for the call" {
    var ring: Ring = .{};
    ring.push(.{ .flags = Event.sync.mask(), .time = 90 });
    ring.push(.{ .flags = Event.rx.mask(), .time = 110 });
    var evidence: Evidence = .{
        .case = .{ .phase = .stop, .op = .held, .at = 2800 },
        .report = .{ .probes = .{ .{ .sent = .sent, .ack = .imm }, .{} } },
        .ring = &ring,
        .calls = 1,
        .called = 100,
        .held = .{ .received = true, .sent = true },
    };
    // The reception alone does not stand for the ACK.
    try testing.expectEqual(.not_pending, evidence.judge());
    // It can come in a callback of its own.
    ring.push(.{ .flags = Event.ack.mask(), .time = 112 });
    try testing.expectEqual(.ok, evidence.judge());
    ring.samples[2].flags = Event.ack_aborted.mask();
    try testing.expectEqual(.not_pending, evidence.judge());
    ring.count = 2;
    ring.samples[1].flags = Event.any(&.{ .rx, .ack });
    try testing.expectEqual(.ok, evidence.judge());
    ring.count = 1;
    try testing.expectEqual(.not_pending, evidence.judge());

    // Here the call can have deleted them. The peer heard the ACK, so both came.
    evidence.case.op = .held_clear;
    try testing.expectEqual(.ok, evidence.judge());
    evidence.report.?.probes[0].ack = .none;
    try testing.expectEqual(.not_pending, evidence.judge());
    evidence.report.?.probes[0].ack = .imm;
    evidence.held.sent = false;
    try testing.expectEqual(.not_pending, evidence.judge());
    evidence.held = .{ .received = false, .sent = true };
    try testing.expectEqual(.not_pending, evidence.judge());

    // An event from before the hold.
    evidence.case = .{ .phase = .stop, .scene = .dut_sends, .op = .held_clear, .at = 3900 };
    evidence.calls = 2;
    evidence.own_start = 1323;
    evidence.held = .{ .received = true, .sent = true };
    evidence.report = .{ .good = 1 };
    try testing.expectEqual(.ok, evidence.judge());
    ring.samples[0].flags = Event.tx.mask();
    try testing.expectEqual(.not_pending, evidence.judge());

    // The MG24's own frame arrived damaged, so no ACK came back.
    ring.samples[0].flags = Event.sync.mask();
    evidence.case.at = 4700;
    try testing.expectEqual(.ok, evidence.judge());
    evidence.report = .{ .bad = 1 };
    try testing.expectEqual(.not_pending, evidence.judge());
    // The ACK came damaged, and this call left its event alone.
    evidence.report = .{ .good = 1 };
    evidence.case.op = .held_abort;
    ring.push(.{ .flags = Event.rx_error.mask(), .time = 110 });
    try testing.expectEqual(.not_pending, evidence.judge());
    ring.samples[1].flags = Event.rx.mask();
    try testing.expectEqual(.ok, evidence.judge());
}

test "the radio's state shows what ended during a hold" {
    var activity: Activity = .{};
    for ([_]u8{ 0x02, 0x12, 0x32 }) |state| activity.note(state);
    try testing.expect(!activity.received and !activity.sent);
    for ([_]u8{ 0x0c, 0x14 }) |state| activity.note(state);
    try testing.expect(activity.received and !activity.sent);
    activity.note(0x0a);
    try testing.expect(activity.received and activity.sent);
}

test "an answer is an ACK with the number of a probe" {
    try testing.expectEqual(0, answer(&.{ 0x02, 0x00, 7 }, 7).?.index);
    try testing.expectEqual(.imm, answer(&.{ 0x02, 0x00, 7 }, 7).?.kind);
    const enhanced_ack = answer(&.{ 0x02, 0xa8, 0, 0x47 }, 0xff).?;
    try testing.expectEqual(1, enhanced_ack.index);
    try testing.expectEqual(.enh, enhanced_ack.kind);
    try testing.expectEqual(null, answer(&.{ 0x02, 0x00, 9 }, 7));
    try testing.expectEqual(null, answer(&.{ 0x02, 0x01, 7 }, 7));
    try testing.expectEqual(null, answer(&.{ 0x41, 0x88, 7 }, 7));
    try testing.expectEqual(null, answer(&.{ 0x02, 0x00 }, 7));
}

test "a reset costs its case, and one more on the way costs no progress" {
    const running: Progress = .{ .state = .running, .id = 4 * repetitions + 1, .lost = 1, .first_id = 3, .broken = 2 };
    const resumed = running.after_reset(true, false).?;
    try testing.expectEqual(5 * repetitions, resumed.next_id());
    try testing.expectEqual(2, resumed.lost);
    try testing.expectEqual(3, resumed.first_id);
    try testing.expectEqual(2, resumed.broken);
    try testing.expectEqual(resumed.next_id(), resumed.after_reset(true, false).?.next_id());
    // Another reset than the state explains starts over.
    try testing.expectEqual(null, running.after_reset(false, true));
    try testing.expectEqual(null, resumed.after_reset(false, false));

    const asserted: Progress = .{ .state = .assertion, .id = 7 };
    try testing.expectEqual(8, asserted.after_reset(false, true).?.next_id());
    try testing.expectEqual(null, asserted.after_reset(true, false));
    // While the summary of trial 8 was printed.
    const between: Progress = .{ .state = .finished, .id = 8 };
    try testing.expectEqual(9, between.after_reset(true, false).?.next_id());
    try testing.expectEqual(null, (Progress{}).after_reset(true, true));
    try testing.expectEqual(null, (Progress{ .state = @fromBackingInt(5) }).after_reset(true, true));
}
