//! Every trial of the self-test, as data: what the peer does, what the
//! EFR32MG24 does, what goes wrong on purpose, and what has to come out. The
//! same index always gives the same case, so a failure can be run again.
//! docs/design/efr32-ieee802154.md has the table that these parts follow.
const std = @import("std");
const protocol = @import("protocol.zig");
const judge = @import("judge.zig");
const TxStatus = @import("microzig").drivers.base.IEEE802154_Radio.TxStatus;

const Frame = protocol.Frame;
const Send = protocol.Send;
const Script = protocol.Script;

pub const Part = enum {
    link,
    secured_tx,
    late_rewrite,
    ack_destination,
    aes,
    enhanced_ack,
    ack_owed,
    order,
    timed_tx,
    timed_under_traffic,
    close_rx,
    scan_after_ack,
    window,
    receive_after,
    csl,
    filter,
    settings_sweep,
    slow_consumer,
    ack_power,
    scan_cca,
    stop,
    fault,
    mask_time,
};

// All times are in microseconds after the end of the task frame's SFD, on both
// boards. Both count the same intervals, so no clock has to be aligned.

pub const Window = struct { start: u32, duration: u32 };

pub const Setup = struct {
    listen: enum { channel, other_channel, off } = .channel,
    /// Receive windows on the test channel. The second is registered once the
    /// first is open.
    windows: [2]?Window = .{ null, null },
    accept_unaddressed: bool = false,
    coordinator: bool = false,
    promiscuous: bool = false,
    deliver_bad_fcs: bool = false,
    source_match: bool = true,
    csl: ?struct { period: u16, sample: u32 } = null,
    /// dBm.
    power: i8 = default_power,
    /// The events wait in the driver until then.
    deaf_until: u32 = 0,
};

pub const default_power = -10;
const low_power = -15;

pub const Transmit = struct {
    frame: Frame,
    /// Of the call, or of the end of the SFD if timed.
    at: u32 = first_us,
    /// A timed frame is submitted so long before.
    lead: ?u32 = null,
    csma: bool = true,
    backoffs: u8 = 4,
    retries: u8 = 0,
    power: ?i8 = null,
    receive_after: bool = false,
    /// Frames one after the other, each after the end of the one before.
    count: u8 = 1,

    pub fn called_at(self: *const Transmit) u32 {
        return self.at - (self.lead orelse 0);
    }

    /// Without a number there is nothing that an immediate ACK could match.
    pub fn wants_ack(self: *const Transmit) bool {
        return self.frame.ack_request and !self.frame.no_sequence;
    }

    /// The frame of request `index`.
    pub fn frame_of(self: *const Transmit, index: usize) Frame {
        var frame = self.frame;
        frame.sequence = protocol.dut_sequence + @as(u8, @intCast(index));
        return frame;
    }
};

pub const Call = struct {
    at: u32,
    what: What,

    pub const What = enum {
        /// To the other channel, until the driver takes it.
        hop,
        scan,
        /// An energy scan of 1 us.
        glance,
        cca,
        sleep,
        disable,
        move_short,
        move_extended,
        promiscuous_on,
        accept_unaddressed_on,
        coordinator_on,
        /// The source match table loses the child, or gets the other one.
        forget_child,
        add_other_child,
        deliver_bad_fcs_on,
        /// Known answers of the AES engine.
        aes,

        pub fn is_stop(self: What) bool {
            return self == .sleep or self == .disable;
        }
    };
};

pub const scan_us = 2_000;

/// What the self-test does to the driver's calls into RAIL.
pub const Injection = struct {
    kind: Kind = .none,
    /// Microseconds, or an index, as the kind says.
    value: u32 = 0,

    pub const Kind = enum {
        none,
        /// So long before the first AES block after a clear channel.
        delay_rewrite,
        /// This AES block of the frame or of the ACK.
        fail_launch_block,
        fail_ack_block,
        delay_ack_write,
        /// Scheduled transmits start so much later.
        late_schedule,
        delay_cancel,
        delay_abort,
        /// Each event comes with a request to calibrate.
        calibrate,
        /// The radio changes the channel at once where the driver closes reception.
        skip_close,
        /// From this time on: no completion, no event at all, no timer.
        lose_completions,
        lose_events,
        lose_timer,
        /// RAIL takes a CSMA transmit, and never begins it.
        lose_csma,
        /// A masked section that is over, beside something pending or at the start of
        /// an operation, goes on for so long.
        hold_mask,
        hold_start,
    };

    pub fn loses(self: Injection) bool {
        return switch (self.kind) {
            .lose_completions, .lose_events, .lose_timer, .lose_csma => true,
            else => false,
        };
    }

    /// It finds its place only if a frame is on the air at the commitment.
    pub fn is_optional(self: Injection) bool {
        return self.kind == .delay_cancel or self.kind == .delay_abort;
    }

    /// How long it can hold RAIL's events back.
    pub fn delay_us(self: Injection) i32 {
        return switch (self.kind) {
            .delay_rewrite, .delay_ack_write, .delay_cancel, .delay_abort, .hold_mask, .hold_start => @intCast(self.value),
            else => 0,
        };
    }
};

/// What becomes of a frame of the peer.
pub const Reception = enum {
    /// Delivered and acknowledged, with Pending clear or set.
    acked,
    acked_pending,
    /// Delivered without an ACK.
    taken,
    /// Neither, though the radio has met it.
    absent,
    /// Neither, whatever the radio was doing.
    ignored,
    /// The receiver is off, or on another channel.
    unheard,
    /// Acknowledged if its SFD ended before the driver closed reception.
    closing,
    /// Delivered with a wrong FCS.
    bad,
    /// Only what holds for every frame.
    free,
};

/// What becomes of a frame of the EFR32MG24.
pub const Result = enum {
    /// Sent or acknowledged as the frame asks.
    good,
    no_ack,
    /// Good, or failed with a frame that the peer finds wrong.
    good_or_failed,
    /// Failed, and nothing the peer could take for the frame.
    failed,
    missed,
    busy,
    /// Launched in time, or busy, or missed for an ACK that was under way.
    under_traffic,
    /// Stopped somewhere, with matching reports.
    stopped,

    /// Whether a driver can say so in this case. The peer's report decides the
    /// rest: an ACK can get lost, and another network can take the channel.
    pub fn allows(self: Result, status: TxStatus, faulty: bool) bool {
        return switch (self) {
            .good, .busy => switch (status) {
                .sent, .acked, .no_ack, .channel_access_failure => true,
                else => false,
            },
            .no_ack => status == .no_ack or status == .channel_access_failure,
            .good_or_failed => status != .missed and status != .aborted,
            .failed => status == .failed or status == .channel_access_failure,
            .missed => status == .missed,
            .under_traffic => status == .sent or status == .channel_access_failure or status == .missed,
            // A stop that is to blame says `aborted`.
            .stopped => status != .failed or faulty,
        };
    }
};

pub const Expect = struct {
    sends: [protocol.max_sends]Reception = @splat(.free),
    /// Of the first frame, if it ended before the first call, or if the call was
    /// over before it came. What `sends` says is then for a call during the frame.
    unchanged: ?Reception = null,
    changed_before: ?Reception = null,
    results: [2]Result = .{ .good, .good },
    fault: bool = false,
    overrun: bool = false,
    /// The driver can cut a frame, which ends as `rx_error.aborted`.
    aborts: bool = false,
    /// What has to happen during the backoff, or the trial says nothing.
    overlap: enum { none, ack, call } = .none,
    /// A frame has to be on the air when the trial stops it.
    started: bool = false,
    /// The ACK is weaker than the frame.
    quiet_ack: bool = false,
    level: ?enum { quiet, loud } = null,
    clear: ?bool = null,
    /// A control: the driver has to break this rule.
    provoke: ?judge.Reason = null,
    /// The mask of this section is held for too long, and the measurement has to show it.
    long_mask: ?Section = null,
};

pub const Case = struct {
    script: Script = .{},
    setup: Setup = .{},
    transmit: ?Transmit = null,
    calls: [2]?Call = .{ null, null },
    injection: Injection = .{},
    /// Coordinate of a sweep.
    value: ?i32 = null,
    expect: Expect = .{},

    fn send(self: *Case, at: u32, frame: Frame, reception: Reception) void {
        self.send_as(.{ .frame = frame, .at = @intCast(at) }, reception);
    }

    fn send_as(self: *Case, what: Send, reception: Reception) void {
        self.expect.sends[self.script.count] = reception;
        self.script.add(what);
    }

    /// Collisions belong to the case, so a lost frame says little about the link.
    pub fn is_busy(self: *const Case) bool {
        return self.transmit != null and self.script.count != 0;
    }

    pub fn has_call(self: *const Case, what: Call.What) bool {
        for (self.calls) |maybe| if (maybe) |call| if (call.what == what) return true;
        return false;
    }

    /// Time on the bench, with the control frames. Calculated.
    pub fn duration_us(self: *const Case) u32 {
        const watchdog: u32 = if (!self.expect.fault) 0 else if (self.transmit != null) 100_000 else 10_000;
        return control_us + self.script.window + watchdog;
    }
};

/// The first event of a trial. Before it the peer reads the task and seals.
pub const first_us = 5_000;
/// Task, fetch and report with their backoffs, and the settings.
const control_us = 12_000;

/// Reads an index as digits, the fastest first.
const Digits = struct {
    rest: u32,

    fn take(self: *Digits, base: u32) u32 {
        defer self.rest /= base;
        return self.rest % base;
    }

    fn of(self: *Digits, comptime T: type, comptime values: []const T) T {
        return values[self.take(values.len)];
    }

    fn sweep(self: *Digits, from: i32, to: i32, step: i32) i32 {
        const points: u32 = @intCast(@divFloor(to - from, step) + 1);
        return from + step * @as(i32, @intCast(self.take(points)));
    }
};

const Entry = struct { count: u32, make: *const fn (*Digits) Case };

fn entry(part: Part) Entry {
    return switch (part) {
        .link => .{ .count = 2 * 20, .make = link },
        .secured_tx => .{ .count = 26 * 6 * 5 * 3, .make = secured_tx },
        .late_rewrite => .{ .count = 3 * 331 * 2 + 3 * 60, .make = late_rewrite },
        .ack_destination => .{ .count = 4 * 3 * 20, .make = ack_destination },
        .aes => .{ .count = 200 + 9 * 20, .make = aes },
        .enhanced_ack => .{ .count = 6 * 2 * 2 * 2 * 2 * 10 + 121 + 20, .make = enhanced_ack },
        .ack_owed => .{ .count = ack_owed_cases * 15, .make = ack_owed },
        .order => .{ .count = 400, .make = order },
        .timed_tx => .{ .count = 3 * 3 * 2 * 40 + 4 * 20, .make = timed_tx },
        .timed_under_traffic => .{ .count = 249 * 2 * 3 * 4, .make = timed_under_traffic },
        .close_rx => .{ .count = 301 * 3 * 2 + 100, .make = close_rx },
        .scan_after_ack => .{ .count = 28 * 150, .make = scan_after_ack },
        .window => .{ .count = 100 + 60, .make = window },
        .receive_after => .{ .count = 60, .make = receive_after },
        .csl => .{ .count = 2 * 2 * 40, .make = csl },
        .filter => .{ .count = filter_cases * 15 + 60, .make = filter },
        .settings_sweep => .{ .count = 8 * 361, .make = settings_sweep },
        .slow_consumer => .{ .count = 2 * 30, .make = slow_consumer },
        .ack_power => .{ .count = 60 + 60 + 181, .make = ack_power },
        .scan_cca => .{ .count = 6 * 30, .make = scan_cca },
        .stop => .{ .count = 201 * 2 * 2 + 20, .make = stop },
        .fault => .{ .count = fault_cases * 10 * 3, .make = fault },
        .mask_time => .{ .count = 2 * 10, .make = mask_time },
    };
}

pub fn count(part: Part) u32 {
    return entry(part).count;
}

pub fn case(part: Part, index: u32) Case {
    std.debug.assert(index < count(part));
    var digits: Digits = .{ .rest = index };
    return entry(part).make(&digits);
}

const to_peer: Frame = .{ .to = .peer, .from = .dut, .len = 20 };
/// Sealed, with an encrypted payload and a MIC of 4 octets.
const sealed_to_peer: Frame = .{ .version = 2, .level = 5, .to = .peer, .from = .dut, .len = 20 };
const sealed_to_dut: Frame = .{ .version = 2, .level = 5, .from = .peer_extended, .len = 20, .counter = 1 };
const legacy_to_dut: Frame = .{ .len = 20 };

fn link(digits: *Digits) Case {
    var result: Case = .{ .script = .{ .window = 14_000 } };
    if (digits.take(2) == 0)
        result.transmit = .{ .frame = to_peer }
    else
        result.send(first_us, legacy_to_dut, .acked);
    return result;
}

fn secured_tx(digits: *Digits) Case {
    const level = digits.of(u3, &.{ 1, 2, 3, 5, 6, 7 });
    const len = digits.take(5);
    const launch = digits.take(3);
    const shape = digits.take(26);
    var frame: Frame = .{ .level = level, .version = 2, .to = .none, .from = .dut_extended, .ack_request = false };
    if (shape < 24) {
        frame.version = if (shape & 1 == 0) 1 else 2;
        frame.kind = if (shape & 2 == 0) .data else .command;
        frame.from = if (shape & 4 == 0) .dut else .dut_extended;
        frame.to = ([_]protocol.Party{ .peer, .peer_extended, .broadcast })[shape / 8];
        frame.ack_request = frame.to != .broadcast;
    } else if (shape == 24) {
        frame.to = .peer;
        frame.no_sequence = true;
    }
    frame = switch (len) {
        // Both sides of an AES block, and the ends.
        0 => frame,
        1 => with_len(frame, 1),
        2 => with_len(frame, 15),
        3 => with_len(frame, 33),
        else => frame.longest(),
    };
    return .{
        .script = .{ .window = 14_500 },
        .transmit = switch (launch) {
            0 => .{ .frame = frame, .at = 4_000 },
            1 => .{ .frame = frame, .at = 4_000, .csma = false },
            else => .{ .frame = frame, .at = 8_000, .lead = 3_000, .csma = false },
        },
    };
}

fn with_len(frame: Frame, len: u7) Frame {
    var result = frame;
    result.len = len;
    return result;
}

/// The frame with the least time before its counter, one with the most, and a
/// long one that waits for no ACK.
fn rewrite_shape(index: u32) Frame {
    return switch (index) {
        0 => .{ .version = 1, .level = 5, .to = .peer, .from = .dut, .len = 20 },
        1 => .{ .version = 2, .level = 7, .to = .peer_extended, .from = .dut_extended, .len = 20 },
        else => (Frame{ .version = 2, .level = 5, .to = .broadcast, .from = .dut, .ack_request = false }).longest(),
    };
}

/// Any delay up to here leaves time for the seal, and any from there on comes
/// after the counter has been sent, whatever the shape.
pub const rewrite_surely_good_us = 40;
pub const rewrite_surely_late_us = 1_250;

fn late_rewrite(digits: *Digits) Case {
    const sweep = 331 * 3 * 2;
    const whole = digits.rest >= sweep;
    if (whole) digits.rest -= sweep;
    const frame = rewrite_shape(digits.take(3));
    const delay = if (whole)
        // Past the end of the frame, and past its ACK.
        1_600 + 100 * digits.take(60)
    else
        4 * digits.take(331);
    return .{
        .script = .{ .window = 16_000 },
        .transmit = .{ .frame = frame, .at = 4_000 },
        .injection = .{ .kind = .delay_rewrite, .value = delay },
        .value = @intCast(delay),
        .expect = .{ .results = .{
            if (delay <= rewrite_surely_good_us) .good else if (delay >= rewrite_surely_late_us) .failed else .good_or_failed,
            .good,
        } },
    };
}

fn ack_destination(digits: *Digits) Case {
    const how = digits.take(3);
    const frame: Frame = switch (digits.take(4)) {
        0 => sealed_to_peer,
        1 => .{ .version = 2, .to = .peer, .from = .dut_extended, .len = 20 },
        2 => .{ .version = 1, .level = 5, .to = .peer, .from = .dut, .len = 20 },
        else => to_peer,
    };
    return .{
        .script = .{ .window = 12_000, .acknowledge = .{ .how = switch (how) {
            0 => .normal,
            1 => .wrong_destination,
            else => .never,
        } } },
        .transmit = .{ .frame = frame },
        .expect = .{ .results = .{ if (how == 0) .good else .no_ack, .good } },
    };
}

fn aes(digits: *Digits) Case {
    if (digits.rest < 200) {
        // Known answers all along a CSMA run, a secured frame and a secured ACK.
        const at = first_us - 200 + 50 * digits.take(200);
        var result: Case = .{
            .script = .{ .window = 18_000 },
            .transmit = .{ .frame = sealed_to_peer },
            .calls = .{ .{ .at = at, .what = .aes }, null },
            .value = @intCast(at),
        };
        result.send(13_000, sealed_to_dut, .acked);
        return result;
    }
    digits.rest -= 200;
    const block = digits.take(9);
    if (block < 6) return .{
        .script = .{ .window = 20_000 },
        .transmit = .{ .frame = sealed_to_peer, .count = 2 },
        .injection = .{ .kind = .fail_launch_block, .value = block },
        .value = @intCast(block),
        .expect = .{ .results = .{ .failed, .good } },
    };
    var result: Case = .{
        .script = .{ .window = 14_000 },
        .injection = .{ .kind = .fail_ack_block, .value = block - 6 },
        .value = @intCast(block),
    };
    result.send(first_us, sealed_to_dut, .taken);
    result.send(first_us + 4_000, sealed_to_dut, .acked);
    return result;
}

/// Shorter than the last moment to write an ACK leaves.
const short_command: Frame = .{ .kind = .command, .version = 2, .level = 5, .from = .peer, .counter = 1 };
const late_ack_write_us = 1_000;

fn enhanced_ack(digits: *Digits) Case {
    var result: Case = .{ .script = .{ .window = 13_000 } };
    const shapes = 6 * 2 * 2 * 2 * 2 * 10;
    if (digits.rest < shapes) {
        const level = digits.of(u3, &.{ 0, 1, 2, 5, 6, 7 });
        var frame: Frame = .{ .version = 2, .level = level, .counter = 1 };
        if (digits.take(2) != 0) frame.kind = .command;
        if (digits.take(2) != 0) frame.from = .peer_extended;
        if (digits.take(2) != 0) frame.to = .dut_extended;
        if (digits.take(2) != 0) frame = frame.longest();
        result.send(first_us, frame, .acked);
        return result;
    }
    digits.rest -= shapes;
    const swept = digits.rest < 121;
    const delay = if (swept) 5 * digits.rest else late_ack_write_us;
    result.injection = .{ .kind = .delay_ack_write, .value = delay };
    result.value = @intCast(delay);
    result.send(first_us, short_command, if (swept) .free else .taken);
    return result;
}

const ack_owed_cases = 27;

fn ack_owed(digits: *Digits) Case {
    var result: Case = .{ .script = .{ .window = 11_000 } };
    var send: Send = .{ .frame = .{ .len = 12, .counter = 1 }, .at = first_us };
    const frame = &send.frame;
    const poll: Frame = .{ .kind = .command, .from = .child };
    var reception: Reception = .acked;
    switch (digits.take(ack_owed_cases)) {
        0 => {},
        1 => frame.ack_request = false,
        2 => frame.version = 1,
        3 => {
            frame.version = 2;
            frame.ack_request = false;
        },
        4 => {
            frame.version = 1;
            frame.level = 5;
        },
        5 => frame.version = 2,
        6 => frame.to = .dut_extended,
        // The driver has no MIC to answer with.
        7 => {
            frame.version = 2;
            frame.level = 4;
            reception = .taken;
        },
        8 => {
            frame.version = 2;
            frame.no_sequence = true;
            reception = .taken;
        },
        9 => {
            frame.to = .broadcast;
            reception = .taken;
        },
        10 => {
            result.setup.promiscuous = true;
            reception = .taken;
        },
        11 => {
            result.setup.promiscuous = true;
            frame.version = 2;
            reception = .taken;
        },
        12 => {
            send.spoil_fcs = true;
            reception = .absent;
        },
        13 => {
            send.spoil_fcs = true;
            frame.version = 2;
            frame.level = 5;
            reception = .absent;
        },
        14 => {
            frame.to = .none;
            result.setup.accept_unaddressed = true;
            reception = .taken;
        },
        // The first child has a frame waiting.
        15 => {
            frame.* = poll;
            reception = .acked_pending;
        },
        16 => {
            frame.* = poll;
            frame.from = .child_extended;
            reception = .acked_pending;
        },
        17 => {
            frame.* = poll;
            frame.version = 1;
            frame.level = 5;
            frame.counter = 1;
            reception = .acked_pending;
        },
        18 => {
            frame.* = poll;
            frame.version = 2;
            reception = .acked_pending;
        },
        19 => {
            frame.* = poll;
            frame.version = 2;
            frame.level = 5;
            frame.counter = 1;
            reception = .acked_pending;
        },
        20 => {
            frame.version = 2;
            frame.from = .child;
            reception = .acked_pending;
        },
        21 => {
            frame.* = poll;
            frame.from = .other_child;
        },
        22 => {
            frame.* = poll;
            frame.version = 2;
            frame.from = .other_child;
        },
        23 => frame.from = .child,
        24 => {
            frame.* = poll;
            frame.association = true;
        },
        // Without the table every poll could be for a waiting frame.
        25 => {
            frame.* = poll;
            frame.from = .other_child;
            result.setup.source_match = false;
            reception = .acked_pending;
        },
        else => {
            frame.* = poll;
            frame.ack_request = false;
        },
    }
    if (!frame.ack_request) reception = .taken;
    result.send_as(send, reception);
    return result;
}

/// A request at this time comes before the driver knows of the frame that ends its
/// SFD at `first_us`, also if the call is late: the preamble is 160 us long, and the
/// self-test takes up to 90 us to build the request. A driver can refuse a transmit
/// from there to the end of the ACK. Unless the backoff is the shortest one, the frame
/// then keeps the channel busy, and its ACK goes out before the transmit.
const before_frame_us = first_us - 160 - 90;

fn order(digits: *Digits) Case {
    const shift = 15 * digits.take(8);
    const level = digits.of(u3, &.{ 5, 1 });
    const unanswered = digits.take(2);
    var result: Case = .{
        .script = .{ .window = 32_000, .acknowledge = .{ .skip = @intCast(unanswered) } },
        .transmit = .{ .frame = sealed_to_peer, .at = before_frame_us - shift, .retries = 3 },
        .expect = .{ .overlap = .ack },
    };
    var frame = sealed_to_dut;
    frame.level = level;
    for (0..3) |index| result.send(first_us + 3_200 * @as(u32, @intCast(index)), frame, .free);
    return result;
}

const timed_us = 12_000;
/// From the end of the wanted SFD back to the commitment, without and with a CCA.
pub const commit_us = [2]u32{ 750 + 160, 1_200 + 160 };

fn timed_tx(digits: *Digits) Case {
    const main = 3 * 3 * 2 * 40;
    var result: Case = .{ .script = .{ .window = 18_000 }, .transmit = .{ .frame = sealed_to_peer, .at = timed_us } };
    const transmit = &result.transmit.?;
    if (digits.rest < main) {
        // The first leaves some 300 us from the call to the commitment.
        transmit.lead = digits.of(u32, &.{ 1_700, 2_500, 6_000 });
        transmit.frame = switch (digits.take(3)) {
            0 => to_peer,
            1 => sealed_to_peer,
            else => sealed_to_peer.longest(),
        };
        transmit.csma = digits.take(2) != 0;
        return result;
    }
    digits.rest -= main;
    transmit.lead = 3_000;
    transmit.csma = false;
    switch (digits.take(4)) {
        0 => {
            transmit.lead = 100;
            result.expect.results[0] = .missed;
        },
        1 => {
            transmit.lead = 100;
            transmit.csma = true;
            result.expect.results[0] = .missed;
        },
        2 => {
            transmit.csma = true;
            result.expect.results[0] = .busy;
            result.send(timed_us - 2_500, (Frame{ .to = .nobody, .ack_request = false }).longest(), .ignored);
        },
        else => {
            result.injection = .{ .kind = .late_schedule, .value = 20 };
            result.expect.results[0] = .failed;
        },
    }
    return result;
}

fn timed_under_traffic(digits: *Digits) Case {
    const offset = digits.sweep(-6_000, 200, 25);
    const frame: Frame = switch (digits.take(3)) {
        0 => sealed_to_dut,
        1 => sealed_to_dut.longest(),
        else => legacy_to_dut,
    };
    var result: Case = .{
        .script = .{ .window = 18_000 },
        .transmit = .{
            // Without an ACK the end of the frame is all there is to see.
            .frame = .{ .version = 2, .level = 5, .to = .peer, .from = .dut, .len = 20, .ack_request = false },
            .at = timed_us,
            .lead = 7_000,
            .csma = digits.take(2) != 0,
        },
        .value = offset,
        .injection = switch (digits.take(4)) {
            0 => .{},
            1 => .{ .kind = .calibrate },
            // Longer than the launch can wait after its commitment.
            2 => .{ .kind = .delay_cancel, .value = 450 },
            else => .{ .kind = .delay_abort, .value = 450 },
        },
        .expect = .{ .results = .{ .under_traffic, .good }, .aborts = true },
    };
    result.send(@intCast(timed_us + offset), frame, .free);
    return result;
}

const close_us = 8_000;

fn close_rx(digits: *Digits) Case {
    const main = 301 * 3 * 2;
    const provoke = digits.rest >= main;
    if (provoke) digits.rest -= main;
    const offset = if (provoke) digits.sweep(-436, -40, 4) else digits.sweep(-400, 200, 2);
    var result: Case = .{ .script = .{ .window = 17_000 }, .value = offset };
    // Longer than the sweep, so that every frame is on the air at the call.
    result.send(@intCast(close_us + offset), .{ .len = 40 }, .closing);
    const how = if (provoke) 0 else digits.take(3);
    switch (how) {
        0 => {
            result.calls[0] = .{ .at = close_us, .what = .hop };
            // The next frame is on the new channel.
            result.send_as(.{ .frame = legacy_to_dut, .at = close_us + 5_000, .on_other_channel = true }, .acked);
        },
        1 => result.calls[0] = .{ .at = close_us, .what = .scan },
        else => {
            result.setup.listen = .off;
            result.setup.windows[0] = .{ .start = 4_000, .duration = close_us - 4_000 };
        },
    }
    if (provoke) {
        result.injection = .{ .kind = .skip_close };
        result.expect.provoke = .aborted;
    }
    return result;
}

/// RAIL can send an empty frame when a scan starts 160 to 215 us after our ACK.
/// The scan's receiver starts some 30 us after the call. Without the abort, about
/// 1 scan in 240 sends one, so the part needs thousands of trials.
fn scan_after_ack(digits: *Digits) Case {
    const after = digits.sweep(130, 184, 2);
    var result: Case = .{ .script = .{ .window = 10_000 }, .value = after };
    result.send(first_us, legacy_to_dut, .acked);
    // The turnaround, the ACK's preamble and SFD, and its 6 octets.
    const ack_end = first_us + legacy_to_dut.air_us() + 192 + 160 + 6 * protocol.octet_us;
    result.calls[0] = .{ .at = ack_end + @as(u32, @intCast(after)), .what = .scan };
    return result;
}

fn window(digits: *Digits) Case {
    var result: Case = .{ .setup = .{ .listen = .off } };
    if (digits.rest < 100) {
        const near = digits.of(u32, &.{ 180, 200, 250, 400 });
        const before_end = digits.of(u32, &.{ 40, 100, 300, 900 });
        result.script.window = 24_000;
        result.setup.windows[0] = .{ .start = 8_000, .duration = 7_000 };
        result.send(5_500, legacy_to_dut, .unheard);
        result.send(8_000 + near, legacy_to_dut, .acked);
        result.send(15_000 - before_end, sealed_to_dut, .acked);
        result.send(18_500, legacy_to_dut, .unheard);
        return result;
    }
    // It falls due while a timed frame has the radio.
    result.script.window = 21_000;
    result.transmit = .{ .frame = to_peer, .at = 10_000, .lead = 3_000, .csma = false };
    result.setup.windows[0] = .{ .start = 9_700, .duration = 7_000 };
    result.send(14_000, legacy_to_dut, .acked);
    result.send(18_500, legacy_to_dut, .unheard);
    return result;
}

fn receive_after(digits: *Digits) Case {
    var result: Case = .{
        .script = .{ .window = 20_000 },
        .setup = .{ .listen = .other_channel },
        .transmit = .{ .frame = to_peer, .receive_after = true },
    };
    result.send_as(.{ .frame = legacy_to_dut, .at = @intCast(500 + 50 * digits.take(6)), .anchor = .ack }, .acked);
    result.send_as(.{ .frame = legacy_to_dut, .at = 5_000, .anchor = .ack, .on_other_channel = true }, .ignored);
    return result;
}

pub const csl_window_us = 600;

fn csl(digits: *Digits) Case {
    const sample = 16_000;
    var result: Case = .{
        .script = .{ .window = 32_000 },
        .setup = .{
            .listen = .off,
            .csl = .{ .period = 100, .sample = sample },
            .windows = .{
                .{ .start = 4_300, .duration = 2_500 },
                .{ .start = sample - csl_window_us / 2, .duration = csl_window_us },
            },
        },
    };
    const missed = digits.take(2) != 0;
    var frame = sealed_to_dut;
    if (digits.take(2) != 0) frame = .{ .version = 2, .from = .peer, .len = 20 };
    result.send(first_us + 60 * digits.take(8), frame, .acked);
    result.send_as(.{ .frame = frame, .at = 0, .anchor = if (missed) .csl_missed else .csl }, if (missed) .unheard else .acked);
    return result;
}

const filter_cases = 21;

fn filter(digits: *Digits) Case {
    var result: Case = .{ .script = .{ .window = 11_000 } };
    if (digits.rest >= filter_cases * 15) {
        // The address changes during a backoff, in different places. A frame to
        // another node keeps the channel busy until after the call.
        result.script.window = 24_000;
        result.expect.overlap = .call;
        result.send(first_us, .{ .to = .nobody, .ack_request = false, .len = 34 }, .absent);
        const long = digits.take(2) != 0;
        // The peer opens it with the extended address from before.
        result.transmit = .{ .frame = sealed_to_peer, .at = before_frame_us };
        result.calls[0] = .{ .at = first_us + 200 + 80 * digits.take(10), .what = if (long) .move_extended else .move_short };
        var frame: Frame = .{ .len = 20, .to = if (long) .dut_moved_extended else .dut_moved };
        result.send(17_000, frame, .acked);
        frame.to = if (long) .dut_extended else .dut;
        result.send(20_000, frame, .absent);
        return result;
    }
    var frame: Frame = .{ .len = 12 };
    var reception: Reception = .absent;
    const beacon: Frame = .{ .kind = .beacon, .to = .none, .from = .peer, .len = 12, .ack_request = false };
    const setup = &result.setup;
    var spoil = false;
    switch (digits.take(filter_cases)) {
        0 => reception = .acked,
        1 => {
            frame.to = .dut_extended;
            reception = .acked;
        },
        2 => frame.to = .nobody,
        3 => frame.to = .dut_moved,
        4 => frame.other_destination_pan = true,
        5 => {
            frame.to = .broadcast;
            reception = .taken;
        },
        6 => frame.to = .none,
        7 => {
            frame.to = .none;
            setup.accept_unaddressed = true;
            reception = .taken;
        },
        8 => {
            frame.to = .none;
            setup.coordinator = true;
            reception = .taken;
        },
        // Only the coordinator of its own PAN takes a frame without a destination.
        9 => {
            frame.to = .none;
            frame.other_source_pan = true;
            setup.coordinator = true;
        },
        // RAIL checks the source PAN of a frame before version 2, a limit of the driver.
        10 => {
            frame.to = .none;
            frame.other_source_pan = true;
            setup.accept_unaddressed = true;
        },
        11 => {
            frame = beacon;
            reception = .taken;
        },
        12 => {
            frame = beacon;
            frame.other_source_pan = true;
        },
        13 => {
            frame = beacon;
            frame.other_source_pan = true;
            setup.accept_unaddressed = true;
            reception = .taken;
        },
        14 => {
            frame.other_source_pan = true;
            reception = .acked;
        },
        15 => spoil = true,
        // RAIL never answers a beacon, and refuses one that asks for an ACK.
        16 => {
            frame = beacon;
            frame.ack_request = true;
        },
        17 => {
            frame.version = 2;
            frame.other_destination_pan = true;
        },
        // Everything, and no ACK for any of it.
        18 => {
            frame.to = .nobody;
            setup.promiscuous = true;
            reception = .taken;
        },
        19 => {
            frame.other_destination_pan = true;
            setup.promiscuous = true;
            reception = .taken;
        },
        else => {
            frame.version = 2;
            frame.to = .none;
            frame.other_source_pan = true;
            setup.accept_unaddressed = true;
            reception = .taken;
        },
    }
    result.send_as(.{ .frame = frame, .at = first_us, .spoil_fcs = spoil }, reception);
    return result;
}

const swept_us = 8_000;

fn settings_sweep(digits: *Digits) Case {
    const offset = digits.sweep(-300, 1_500, 5);
    var result: Case = .{ .script = .{ .window = 16_000 }, .value = offset };
    var frame: Frame = .{ .len = 12 };
    var next: Frame = .{ .len = 12 };
    var before: Reception = .acked;
    var after: Reception = .absent;
    var then: Reception = .acked;
    // RAIL can have dropped a frame in progress that the new setting would take.
    var widens = false;
    const poll: Frame = .{ .kind = .command, .version = 2, .from = .child, .len = 9 };
    const what: Call.What = switch (digits.take(8)) {
        0 => what: {
            next.to = .dut_moved;
            break :what .move_short;
        },
        1 => what: {
            frame.to = .dut_extended;
            next.to = .dut_moved_extended;
            break :what .move_extended;
        },
        2 => what: {
            after = .taken;
            then = .taken;
            break :what .promiscuous_on;
        },
        3 => what: {
            frame.to = .none;
            next.to = .none;
            before = .absent;
            after = .taken;
            then = .taken;
            widens = true;
            break :what .accept_unaddressed_on;
        },
        4 => what: {
            frame.to = .none;
            next.to = .none;
            before = .absent;
            after = .taken;
            then = .taken;
            widens = true;
            break :what .coordinator_on;
        },
        5 => what: {
            frame = poll;
            next = poll;
            before = .acked_pending;
            after = .acked;
            break :what .forget_child;
        },
        6 => what: {
            frame = poll;
            frame.from = .other_child;
            next = frame;
            after = .acked_pending;
            then = .acked_pending;
            break :what .add_other_child;
        },
        else => what: {
            // The same with the answer that a secured ACK needs.
            frame = sealed_to_dut;
            frame.len = 0;
            frame.from = .peer;
            next = frame;
            next.to = .dut_moved;
            break :what .move_short;
        },
    };
    result.calls[0] = .{ .at = @intCast(swept_us + offset), .what = what };
    result.send(swept_us, frame, if (widens) .free else after);
    result.expect.unchanged = before;
    result.expect.changed_before = after;
    result.send(swept_us + 4_500, next, then);
    return result;
}

/// Receive slots of the driver in this test.
pub const rx_slots = 4;

fn slow_consumer(digits: *Digits) Case {
    if (digits.take(2) == 0) {
        var result: Case = .{ .script = .{ .window = 29_000 }, .expect = .{ .overrun = true } };
        for (0..8) |index| {
            const reception: Reception = if (index < rx_slots or index == 7) .acked else .absent;
            result.send(first_us + 3_000 * @as(u32, @intCast(index)), .{ .len = 12 }, reception);
        }
        result.setup.deaf_until = first_us + 3_000 * 6 + 2_000;
        return result;
    }
    return .{
        .script = .{ .window = 60_000, .acknowledge = .{ .how = .never } },
        .setup = .{ .deaf_until = 60_000 },
        .transmit = .{ .frame = sealed_to_peer, .retries = 7 },
        .expect = .{ .results = .{ .no_ack, .good } },
    };
}

fn ack_power(digits: *Digits) Case {
    var result: Case = .{ .script = .{ .window = 24_000 } };
    if (digits.rest < 60) {
        result.setup.power = low_power;
        result.transmit = .{ .frame = sealed_to_peer, .at = before_frame_us, .power = 0 };
        result.expect.overlap = .ack;
        result.expect.quiet_ack = true;
        for (0..2) |index| result.send(first_us + 3_200 * @as(u32, @intCast(index)), sealed_to_dut, .free);
        return result;
    }
    digits.rest -= 60;
    result.setup.promiscuous = true;
    if (digits.rest < 60) {
        // A bad frame inside the wait for the good ACK, and one after it.
        result.script.acknowledge.disturb = true;
        result.setup.deliver_bad_fcs = true;
        result.transmit = .{ .frame = to_peer };
        result.send_as(.{ .frame = legacy_to_dut, .at = 16_000, .spoil_fcs = true }, .bad);
        return result;
    }
    digits.rest -= 60;
    const offset = digits.sweep(-300, 1_500, 10);
    result.script.window = 16_000;
    result.value = offset;
    result.calls[0] = .{ .at = @intCast(swept_us + offset), .what = .deliver_bad_fcs_on };
    result.expect.unchanged = .absent;
    result.expect.changed_before = .bad;
    result.send_as(.{ .frame = .{ .len = 12 }, .at = swept_us, .spoil_fcs = true }, .free);
    result.send_as(.{ .frame = .{ .len = 12 }, .at = swept_us + 4_500, .spoil_fcs = true }, .bad);
    return result;
}

/// In the middle between an empty channel, near -105 dBm, and the peer, which
/// is at -60 to -75 dBm on the same table, by how the antennas stand.
pub const busy_dbm = -88;

fn scan_cca(digits: *Digits) Case {
    const how = digits.take(3);
    const loud = digits.take(2) == 0;
    var result: Case = .{ .script = .{ .window = 14_000 }, .setup = .{ .listen = .off } };
    const at = 7_000;
    result.calls[0] = .{ .at = at, .what = switch (how) {
        0 => .scan,
        1 => .glance,
        else => .cca,
    } };
    if (loud) result.send(if (how == 0) at + 800 else at - 1_500, (Frame{ .to = .nobody, .ack_request = false }).longest(), .ignored);
    if (how == 2) result.expect.clear = !loud else result.expect.level = if (loud) .loud else .quiet;
    return result;
}

/// A stop returns within this time.
pub const stop_limit_us = 600;

fn stop(digits: *Digits) Case {
    const main = 201 * 2 * 2;
    var result: Case = .{ .script = .{ .window = 22_000 } };
    var frame = sealed_to_peer;
    // The peer's ACK is an immediate one, so its end is known.
    frame.version = 1;
    if (digits.rest < main) {
        const at = @as(u32, @intCast(digits.sweep(4_000, 16_000, 60)));
        result.value = @intCast(at);
        result.calls[0] = .{ .at = at, .what = if (digits.take(2) == 0) .sleep else .disable };
        result.transmit = if (digits.take(2) == 0)
            .{ .frame = frame, .at = 9_000 }
        else
            .{ .frame = frame, .at = timed_us, .lead = 4_000, .csma = false };
        result.expect.results[0] = .stopped;
        result.expect.aborts = true;
        result.send(first_us + 200, sealed_to_dut, .free);
        return result;
    }
    // A completion that never comes: the stop has to find that out.
    result.transmit = .{ .frame = frame.longest(), .csma = false };
    result.injection = .{ .kind = .lose_completions, .value = first_us };
    result.calls[0] = .{ .at = first_us + 2_000, .what = .sleep };
    result.expect.results[0] = .stopped;
    result.expect.fault = true;
    result.expect.started = true;
    return result;
}

const fault_cases = 8;

fn fault(digits: *Digits) Case {
    const phase = digits.take(fault_cases);
    // Without the event of its start, a driver cannot know that a frame was on
    // the air. So no phase takes that one away from a frame that is sent.
    const jitter = 90 * digits.take(10);
    var result: Case = .{ .script = .{ .window = 20_000 }, .value = @intCast(phase), .expect = .{ .fault = true, .aborts = true } };
    result.expect.results[0] = .stopped;
    result.injection = .{ .kind = .lose_completions, .value = first_us + jitter };
    switch (phase) {
        // Nothing comes of the CSMA at all.
        0 => {
            result.transmit = .{ .frame = sealed_to_peer, .at = first_us + jitter };
            result.injection = .{ .kind = .lose_csma, .value = first_us };
        },
        // The frame is past its SFD, and nobody hears of its end.
        1 => {
            result.transmit = .{ .frame = sealed_to_peer.longest(), .csma = false };
            result.expect.started = true;
        },
        2 => {
            result.transmit = .{ .frame = sealed_to_peer.longest() };
            result.expect.started = true;
        },
        // No ACK, and no ACK timeout.
        3 => {
            result.transmit = .{ .frame = sealed_to_peer };
            result.script.acknowledge.how = .never;
            result.expect.started = true;
        },
        // An ACK goes out in the backoff, and its end is lost as well.
        4 => {
            result.transmit = .{ .frame = sealed_to_peer, .at = before_frame_us - jitter / 4 };
            result.send(first_us, sealed_to_dut, .free);
            result.expect.overlap = .ack;
            result.injection.value = first_us;
        },
        5 => {
            result.setup.listen = .off;
            result.calls[0] = .{ .at = first_us, .what = .cca };
            result.injection.kind = .lose_events;
            result.injection.value = first_us - 500;
        },
        // The timer ends a scan.
        6 => {
            result.setup.listen = .off;
            result.calls[0] = .{ .at = first_us, .what = .scan };
            result.injection.kind = .lose_timer;
            result.injection.value = first_us - 500;
        },
        // A frame that never ends.
        else => {
            result.injection.value = first_us - 500;
            var frame: Frame = .{ .len = 20, .ack_request = false };
            frame.version = 1;
            result.send(first_us + jitter, frame, .free);
        },
    }
    return result;
}

/// The driver's design has two limits for how long foreground code masks the interrupts:
/// `beside` where something can be pending, and `start` where a call begins an operation
/// at once.
pub const Section = enum { beside, start };
pub const Times = std.EnumArray(Section, u32);
pub const mask_limits_us: Times = .init(.{ .beside = 60, .start = 330 });
/// The longest callback of the design, 653 us, and a margin.
pub const callback_limit_us = 750;

fn mask_time(digits: *Digits) Case {
    if (digits.take(2) == 0) return .{
        .script = .{ .window = 12_000 },
        .transmit = .{ .frame = to_peer },
        .injection = .{ .kind = .hold_mask, .value = 2 * mask_limits_us.get(.beside) },
        .expect = .{ .long_mask = .beside },
    };
    // Nothing is on the air at the call.
    var result: Case = .{
        .script = .{ .window = 12_000 },
        .injection = .{ .kind = .hold_start, .value = 2 * mask_limits_us.get(.start) },
        .expect = .{ .long_mask = .start },
    };
    result.calls[0] = .{ .at = first_us, .what = .hop };
    result.send_as(.{ .frame = legacy_to_dut, .at = first_us + 3_000, .on_other_channel = true }, .acked);
    return result;
}

/// Calculated time of a part, if no trial is repeated.
pub fn part_us(part: Part) u64 {
    var total: u64 = 0;
    for (0..count(part)) |index| {
        const one = case(part, @intCast(index));
        total += one.duration_us();
    }
    return total;
}

const expect = std.testing.expect;

test "every case is in order, and all of them take less than 20 minutes" {
    var total: u64 = 0;
    for (std.enums.values(Part)) |part| {
        total += part_us(part);
        for (0..count(part)) |index| {
            const one = case(part, @intCast(index));
            errdefer std.debug.print("{t} {d}\n", .{ part, index });
            var bytes: [Script.max_len]u8 = undefined;
            const decoded = Script.decode(bytes[0..one.script.encode(&bytes)]).?;
            try std.testing.expectEqualSlices(Send, one.script.slice(), decoded.slice());

            // The peer has time to seal, and one frame and its ACK end before the next starts.
            var free: u32 = 3_500;
            for (one.script.slice()) |*send| {
                try expect(send.frame.total() <= protocol.max_frame_len);
                if (send.anchor != .origin) continue;
                try expect(send.at >= free + 160);
                free = send.at + send.frame.air_us() + 1_100;
                try expect(send.at + send.frame.air_us() + 1_000 <= one.script.window);
            }
            if (one.transmit) |*transmit| {
                try expect(transmit.called_at() >= 3_500);
                try expect(transmit.frame.total() <= protocol.max_frame_len);
                try expect(transmit.at + transmit.frame.air_us() + 1_500 <= one.script.window);
                if (transmit.lead != null) try expect(transmit.retries == 0);
            }
            var last: u32 = 3_500;
            for (one.calls) |maybe| if (maybe) |call| {
                try expect(call.at >= last and call.at < one.script.window);
                last = call.at;
            };
            for (one.setup.windows) |maybe| if (maybe) |open| try expect(open.start >= 4_000);
        }
    }
    try expect(total < 20 * std.time.us_per_min);
}

test "a part that needs its control has one" {
    for ([_]Part{ .late_rewrite, .ack_destination, .aes, .timed_tx, .window, .receive_after, .csl, .filter, .ack_owed }) |part| {
        var good = false;
        var opposite = false;
        for (0..count(part)) |index| {
            const one = case(part, @intCast(index));
            for (one.expect.sends[0..one.script.count]) |reception| {
                if (reception == .acked) good = true;
                if (reception == .absent or reception == .unheard or reception == .ignored or reception == .taken) opposite = true;
            }
            if (one.transmit) |*transmit| for (one.expect.results[0..transmit.count]) |result| {
                if (result == .good) good = true;
                if (result == .failed or result == .no_ack or result == .missed) opposite = true;
            };
        }
        try expect(good and opposite);
    }
}
