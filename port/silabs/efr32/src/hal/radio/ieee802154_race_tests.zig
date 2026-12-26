//! The driver under everything at once: a stop after every step of each launch,
//! and random calls, frames and delays. A judge that knows no rule of the driver
//! compares what the consumer was told with what was on the air.
const std = @import("std");
const drivers = @import("radio_drivers");
const fake = @import("ieee802154_fake_rail.zig");
const Events = @import("rail_calls.zig").Events;
const mac = drivers.ieee802154;
const Interface = drivers.base.IEEE802154_Radio;
const Driver = @import("ieee802154.zig").Radio(drivers, fake.calls, true, .{});

const pan = 0x1234;
const key: [16]u8 = @splat(2);
const extended: [8]u8 = @splat(7);
const key_index = 1;
const first_counter = 100;
const secret = 0xa7;
const mic_len = 4;
const shr_us = 160;

const auxiliary: []const u8 = &.{ 0x0d, 0, 0, 0, 0, key_index };
const own_plain: []const u8 = &[_]u8{ 0x41, 0x98, 77, 0x34, 0x12, 2, 0, 1, 0 } ++ @as([30]u8, @splat(0x33));
const own_acked: []const u8 = [_]u8{0x61} ++ own_plain[1..];
const own_secured: []const u8 = [_]u8{ 0x69, 0x98 } ++ own_plain[2..9] ++ auxiliary ++ @as([20]u8, @splat(secret)) ++ @as([mic_len]u8, @splat(0));
const own_longest: []const u8 = own_secured[0..15] ++ @as([106]u8, @splat(secret)) ++ @as([mic_len]u8, @splat(0));

const legacy: []const u8 = &[_]u8{ 0x61, 0x98, 9, 0x34, 0x12, 1, 0, 2, 0 } ++ @as([40]u8, @splat(0x55));
const enhanced: []const u8 = [_]u8{ 0x69, 0xa8 } ++ legacy[2..9] ++ [_]u8{ 0x0d, 7, 0, 0, 0, key_index } ++ @as([24]u8, @splat(0x55));
const broadcast: []const u8 = [_]u8{0x41} ++ legacy[1..5] ++ [_]u8{ 0xff, 0xff } ++ legacy[7..];
const elsewhere: []const u8 = legacy[0..5] ++ [_]u8{ 9, 0 } ++ legacy[7..];
const poll_command: []const u8 = [_]u8{0x63} ++ legacy[1..9] ++ [_]u8{4};

const Cipher = struct {
    pub fn encrypt(_: Cipher, output: *[16]u8, input: *const [16]u8) !void {
        std.crypto.core.aes.Aes128.initEnc(key).encrypt(output, input);
    }
};

/// Whether the octets are what we would send with their own counter.
fn is_authentic(bytes: []const u8, header: *const mac.frame.Header) !bool {
    const plain: [Interface.max_frame_len]u8 = @splat(secret);
    var wanted: [Interface.max_frame_len]u8 = undefined;
    // An ACK has no payload, and its header reaches to the MIC.
    const mic = bytes.len - mic_len;
    const payload = if (header.frame_type == .ack) mic else header.payload_offset;
    try mac.ccm.seal(Cipher{}, .{ .extended = extended, .counter = counter_of(bytes, header), .level = 5 }, bytes[0..payload], plain[payload..mic], wanted[payload..mic], wanted[mic..bytes.len]);
    return std.mem.eql(u8, wanted[payload..bytes.len], bytes[payload..]);
}

fn counter_of(bytes: []const u8, header: *const mac.frame.Header) u32 {
    return std.mem.readInt(u32, bytes[header.auxiliary_offset + 1 ..][0..4], .little);
}

const Judge = struct {
    driver: Driver,
    radio: Interface,
    live: enum { none, transmit, energy_scan, cca },
    wants_ack: bool,
    secured: bool,
    /// Of this transmit: reported, and on the air for certain and possibly.
    starts: usize,
    certain: usize,
    possible: usize,
    last_whole: enum { none, good, bad },
    /// Cut ACKs are the caller's own doing.
    stopped: bool,
    /// Events are lost, so faults are right.
    faulty: bool,
    faults: usize,
    acks_heard: usize,
    acks_reported: usize,
    /// A frame that ends right after one is acknowledged and not delivered.
    pan_changes: usize,
    frames: usize,
    spent: ?u32,
    /// The last whole secured frame of ours, which a retry repeats.
    sealed: [127]u8,
    sealed_len: usize,
    reported: ?u32,
    inspected: u64,
    time: u64,
    peer: Peer,

    const Peer = struct {
        /// Acknowledges our frames.
        answers: bool = true,
        /// The end of what it last sent.
        until: u64 = 0,
    };

    fn start(self: *Judge) !void {
        fake.reset();
        Driver.chip = .{};
        const fresh: Judge = .{
            .driver = undefined,
            .radio = undefined,
            .live = .none,
            .wants_ack = false,
            .secured = false,
            .starts = 0,
            .certain = 0,
            .possible = 0,
            .last_whole = .none,
            .stopped = false,
            .faulty = false,
            .faults = 0,
            .acks_heard = 0,
            .acks_reported = 0,
            .pan_changes = 0,
            .frames = 0,
            .spent = null,
            .sealed = undefined,
            .sealed_len = 0,
            .reported = null,
            .inspected = 0,
            .time = 0,
            .peer = .{},
        };
        self.* = fresh;
        try self.driver.init();
        self.radio = self.driver.ieee802154_radio();
        self.radio.set_pan_id(pan);
        self.radio.set_short_address(1);
        self.radio.set_extended_address(extended);
        try self.radio.set_mac_keys(&.{ .index = key_index, .previous = @splat(1), .current = key, .next = @splat(3), .frame_counter = first_counter });
        try self.radio.set_src_match_enabled(true);
        try self.radio.add_src_match(.{ .short = 2 });
        try self.radio.enable();
    }

    fn transmit(self: *Judge, request: *const Interface.TxRequest) !void {
        try self.radio.transmit(request);
        self.live = .transmit;
        self.wants_ack = request.bytes[0] & 0x20 != 0;
        self.secured = request.security != .none;
        self.starts = 0;
        self.certain = 0;
        self.possible = 0;
        self.last_whole = .none;
    }

    fn hear(self: *Judge, bytes: []const u8, delay: u64, fcs_ok: bool) void {
        const frame: fake.PeerFrame = .{ .bytes = bytes, .channel = 11, .sfd_end = fake.now() + delay, .fcs_ok = fcs_ok };
        fake.hear(frame);
        self.peer.until = frame.end();
    }

    /// Time passes, the peer answers, and the judge looks at the air.
    fn run(self: *Judge, us: u64) !void {
        const until = fake.now() + us;
        while (fake.now() < until) {
            fake.run_for(@min(15, until - fake.now()));
            try self.inspect();
        }
    }

    fn inspect(self: *Judge) !void {
        if (std.mem.find(u8, fake.fifo(), &@as([8]u8, @splat(secret))) != null) return error.PlaintextInFifo;
        for (fake.air()) |*sent| {
            const end = sent.end orelse continue;
            if (sent.start <= self.inspected) continue;
            self.inspected = sent.start;
            if (sent.kind == .frame) {
                // The driver knows when its stop has returned, not when that
                // took effect, and must not leave out a start.
                self.possible += @intFromBool((sent.cut_known_at orelse end) >= sent.start + shr_us);
                self.certain += @intFromBool(end - sent.start >= shr_us);
                self.last_whole = if (sent.whole()) .good else .none;
                if (sent.whole() and self.wants_ack and self.peer.answers and self.peer.until < fake.now() and
                    fake.now() <= end + 192)
                    self.hear(&.{ 0x02, 0, 77 }, end + 192 + shr_us - fake.now(), true);
            } else if (sent.whole()) {
                self.acks_heard += 1;
            } else if (!self.stopped and !self.faulty) return error.AckCut;
            try self.inspect_counter(sent);
        }
    }

    fn inspect_counter(self: *Judge, sent: *const fake.Transmission) !void {
        const bytes = sent.bytes();
        // The count of octets that a cut frame got out is not known.
        if (!sent.whole()) return;
        const header = try mac.frame.parse(bytes);
        if (!header.security_enabled) return;
        const good = try is_authentic(bytes, &header);
        if (sent.kind == .frame and !good) {
            self.last_whole = .bad;
            // The place of the counter that was written too late.
            if (counter_of(bytes, &header) == 0) return;
        } else if (!good) return error.WrongAck;
        const counter = counter_of(bytes, &header);
        if (sent.kind == .frame) {
            if (std.mem.eql(u8, self.sealed[0..self.sealed_len], bytes)) return;
            @memcpy(self.sealed[0..bytes.len], bytes);
            self.sealed_len = bytes.len;
        }
        if (self.spent) |before| if (counter <= before) return error.CounterNotRising;
        self.spent = counter;
    }

    fn collect(self: *Judge) !void {
        while (self.radio.poll()) |event| try self.judge(&event);
    }

    fn judge(self: *Judge, event: *const Interface.Event) !void {
        switch (event.*) {
            .rx => |*frame| {
                self.frames += 1;
                self.acks_reported += @intFromBool(frame.ack_sent);
                if (frame.ack_security) |used| self.report(used.frame_counter);
                const known = [_][]const u8{ legacy, enhanced, broadcast, poll_command, &.{ 0x02, 0, 77 }, elsewhere };
                for (known) |bytes| {
                    if (std.mem.eql(u8, bytes, frame.bytes)) break;
                } else return error.UnknownFrame;
            },
            .rx_error => {},
            .tx_started => {
                if (self.live != .transmit) return error.StartWithoutTransmit;
                self.starts += 1;
            },
            .tx_done => |*done| {
                if (self.live != .transmit) return error.SecondTerminal;
                self.live = .none;
                if (done.sent_header) |header| self.report(std.mem.readInt(u32, header[10..14], .little));
                try self.inspect();
                if (self.starts < self.certain and !self.faulty) return error.StartNotReported;
                if (self.starts > self.possible) return error.StartInvented;
                switch (done.status) {
                    .sent, .acked, .no_ack => if (self.last_whole != .good) return error.BadFrameNotFailed,
                    else => {},
                }
                if (done.status == .acked and !self.wants_ack) return error.WrongTerminal;
            },
            .energy_scan_done, .energy_scan_failed => {
                if (self.live != .energy_scan) return error.SecondTerminal;
                self.live = .none;
            },
            .cca_done => {
                if (self.live != .cca) return error.SecondTerminal;
                self.live = .none;
            },
            .fault => |fault| {
                self.faults += 1;
                if (!self.faulty or fault.reason != .radio_timeout) return error.UnexpectedFault;
            },
        }
    }

    fn report(self: *Judge, counter: u32) void {
        self.reported = if (self.reported) |before| @max(before, counter) else counter;
    }

    /// Everything is over and read.
    fn finish(self: *Judge) !void {
        self.stopped = true;
        self.radio.disable() catch return error.DisableFailed;
        try self.inspect();
        try self.collect();
        if (self.live != .none) return error.NoTerminal;
        if (self.acks_heard > self.acks_reported + self.pan_changes and !self.faulty) return error.AckNotReported;
        if (self.acks_reported > self.acks_heard) return error.AckInvented;
        if (self.spent) |counter| if (!self.faulty and (self.reported == null or self.reported.? < counter)) return error.CounterNotReported;
        try fake.check();
        // It works again, also after a frame that nobody received.
        fake.run_for(6_000);
        try self.radio.enable();
        try self.collect();
        const before = self.frames;
        self.peer.until = 0;
        fake.controls = .{};
        self.radio.set_pan_id(pan);
        try self.radio.receive(11);
        self.hear(legacy, 1_000, true);
        fake.run_for(6_000);
        try self.inspect();
        try self.collect();
        if (self.frames != before + 1) return error.NotWorking;
        try self.radio.disable();
        try self.collect();
        try self.driver.deinit();
        try fake.check();
    }
};

const Launch = enum {
    csma,
    csma_secured,
    csma_longest,
    unanswered,
    direct,
    direct_secured,
    timed,
    timed_secured,
    timed_cca,
    timed_cca_secured,
    cca,
    energy_scan,

    fn run(self: Launch, judge: *Judge) !void {
        const secured = switch (self) {
            .csma_secured, .csma_longest, .direct_secured, .timed_secured, .timed_cca_secured, .unanswered => true,
            else => false,
        };
        const at = judge.radio.now_us() + 1_500;
        judge.peer.answers = self != .unanswered;
        switch (self) {
            .cca => {
                try judge.radio.cca();
                judge.live = .cca;
            },
            .energy_scan => {
                try judge.radio.energy_scan(11, 1_000);
                judge.live = .energy_scan;
            },
            else => try judge.transmit(&.{
                .bytes = if (self == .csma_longest) own_longest else if (secured) own_secured else own_acked,
                .channel = 11,
                .csma_ca = switch (self) {
                    .direct, .direct_secured, .timed, .timed_secured => false,
                    else => true,
                },
                .max_frame_retries = if (self == .unanswered) 2 else 0,
                .tx_at_us = switch (self) {
                    .timed, .timed_secured, .timed_cca, .timed_cca_secured => at,
                    else => null,
                },
                .security = if (secured) .assign_counter else .none,
            }),
        }
    }
};

/// Of the peer's frame after the launch, if there is one.
const arrivals = [_]?u64{ null, 200, 700, 1_300 };

test "a stop after every step of each launch" {
    for (std.enums.values(Launch)) |launch| for ([_]bool{ false, true }) |listening| for (arrivals) |arrival| {
        if (!listening and arrival != null) continue;
        for ([_]bool{ false, true }) |disable| {
            var after: u64 = 0;
            while (true) : (after += 23) {
                errdefer std.debug.print("{t}, listening {}, a frame at {?}, disable {}, after {}: {s}\n", .{ launch, listening, arrival, disable, after, fake.violation() orelse "" });
                var judge: Judge = undefined;
                try judge.start();
                if (listening) {
                    try judge.radio.receive(11);
                    try judge.radio.set_rx_on_when_idle(true);
                    try judge.run(300);
                }
                try launch.run(&judge);
                if (arrival) |delay| judge.hear(enhanced, delay, true);
                try judge.run(after);
                const over = judge.driver.op == .none;
                judge.stopped = true;
                if (disable) try judge.radio.disable() else try judge.radio.sleep();
                const state = judge.radio.state();
                try std.testing.expectEqual(if (disable) Interface.State.disabled else .sleep, state);
                try judge.collect();
                try std.testing.expect(judge.live == .none);
                // Nothing goes on after it.
                const on_air = fake.air().len;
                try judge.run(3_000);
                try std.testing.expectEqual(on_air, fake.air().len);
                if (disable) try judge.radio.enable();
                try judge.finish();
                if (over) break;
            }
        }
    };
}

/// The only frame that the driver delivers of what it has.
fn only_frame(judge: *Judge) !Interface.RxFrame {
    const frame = (judge.radio.poll() orelse return error.NothingReceived).rx;
    if (judge.radio.poll() != null) return error.ReceivedMore;
    return frame;
}

fn listen(judge: *Judge) !void {
    try judge.start();
    try judge.radio.receive(11);
    fake.run_for(300);
}

test "a cancel that comes after the ACK takes nothing back" {
    var judge: Judge = undefined;
    try listen(&judge);
    judge.hear(poll_command, 1_000, true);
    const end = judge.peer.until;
    // Pending cannot be set any more, so the driver cancels the ACK, and is
    // interrupted before that until the ACK is over.
    fake.controls.hold = .{ .from = end - 300, .until = end + 300 };
    fake.controls.preemption = .{ .at = .cancel, .us = 300 };
    fake.run_until(end + 2_000);
    try std.testing.expect(fake.last(.ack, 0).?.whole());
    try std.testing.expect((try only_frame(&judge)).ack_sent);
    try fake.check();
}

test "a launch that is due when the ACK is over does not deny the ACK" {
    for (0..60) |step| {
        errdefer std.debug.print("step {}\n", .{step});
        var judge: Judge = undefined;
        try listen(&judge);
        judge.hear(legacy, 1_000, true);
        const end = judge.peer.until;
        // The timer's callback comes before that of the ACK's completion.
        fake.controls.timer_first = true;
        fake.controls.hold = .{ .from = end + 100, .until = end + 700 };
        try judge.transmit(&.{ .bytes = own_plain, .channel = 11, .csma_ca = false, .tx_at_us = judge.radio.now_us() + (end + 1_300 + 2 * step - fake.now()), .max_frame_retries = 0 });
        try judge.run(6_000);
        try judge.finish();
    }
}

test "a frame that is read with its FCS is the one that arrives" {
    for ([_][]const u8{ legacy, poll_command, enhanced }) |bytes| {
        var judge: Judge = undefined;
        try listen(&judge);
        judge.hear(bytes, 1_000, true);
        const end = judge.peer.until;
        fake.controls.hold = .{ .from = end - 32 * 14, .until = end + 60 };
        fake.run_until(end + 3_000);
        const frame = try only_frame(&judge);
        try std.testing.expectEqualSlices(u8, bytes, frame.bytes);
        try std.testing.expectEqual(fake.last(.ack, 0) != null, frame.ack_sent);
        try std.testing.expectEqual(.none, judge.driver.staged.part);
        try fake.check();
    }
}

test "a frame that begins and is refused with the end of an ACK" {
    var judge: Judge = undefined;
    try listen(&judge);
    judge.hear(legacy, 1_000, true);
    const end = judge.peer.until;
    judge.hear(elsewhere, end + 750 - fake.now(), true);
    fake.controls.hold = .{ .from = end + 400, .until = end + 1_100 };
    fake.run_until(end + 10_000);
    try std.testing.expect((try only_frame(&judge)).ack_sent);
    try fake.check();
}

test "a counter without a completion is not used again" {
    var judge: Judge = undefined;
    try listen(&judge);
    try judge.radio.set_rx_on_when_idle(true);
    judge.hear(enhanced, 1_000, true);
    fake.controls.drop = .{ .rx_packet_received = true, .txack_packet_sent = true };
    fake.run_until(judge.peer.until + 1_000);
    const first = fake.last(.ack, 0).?.*;
    fake.controls = .{};
    judge.hear(enhanced, 1_000, true);
    fake.run_until(judge.peer.until + 1_000);
    const second = fake.last(.ack, first.start + 1).?;
    const header = try mac.frame.parse(first.bytes());
    try std.testing.expectEqual(counter_of(first.bytes(), &header) + 1, counter_of(second.bytes(), &header));
    // The packet comes in with the next one, and brings the counter along.
    for ([_]*const fake.Transmission{ &first, second }) |sent| {
        const frame = judge.radio.poll().?.rx;
        try std.testing.expectEqual(counter_of(sent.bytes(), &header), frame.ack_security.?.frame_counter);
        try std.testing.expectEqual(key_index, frame.ack_security.?.key_index);
    }
}

test "a frame that is cut off gives the counter of its ACK back" {
    const long = enhanced ++ &@as([80]u8, @splat(0x33));
    for ([_]enum { sleep, launch }{ .sleep, .launch }) |how| {
        errdefer std.debug.print("{t}\n", .{how});
        var judge: Judge = undefined;
        try listen(&judge);
        try judge.radio.set_rx_on_when_idle(true);
        judge.hear(long, 1_000, true);
        const end = judge.peer.until;
        fake.run_until(end - 1_500);
        try std.testing.expectEqual(first_counter, judge.driver.staged.reply.counter.?.counter);
        switch (how) {
            .sleep => {
                try judge.radio.sleep();
                try judge.radio.receive(11);
            },
            .launch => try judge.transmit(&.{ .bytes = own_plain, .channel = 11, .tx_at_us = judge.radio.now_us() + 1_000, .csma_ca = false, .max_frame_retries = 0 }),
        }
        fake.run_until(end + 5_000);
        while (judge.radio.poll()) |event| if (event == .rx) return error.Received;
        judge.hear(enhanced, 1_000, true);
        fake.run_until(judge.peer.until + 3_000);
        const frame = try only_frame(&judge);
        try std.testing.expectEqual(first_counter, frame.ack_security.?.frame_counter);
        try fake.check();
    }
}

test "the late error of one frame leaves the counter of the next alone" {
    for ([_]Events{ .{}, .{ .rx_packet_received = true } }) |lost| for (0..200) |step| {
        errdefer std.debug.print("packet event lost {}, step {}\n", .{ lost.rx_packet_received, step });
        var judge: Judge = undefined;
        try listen(&judge);
        try judge.radio.set_rx_on_when_idle(true);
        judge.hear(enhanced, 300, false);
        fake.controls.late = .{ .rx_frame_error = true };
        fake.controls.late_us = 20 * @as(u32, @intCast(step));
        fake.run_until(judge.peer.until);
        fake.controls.drop = lost;
        for (0..2) |_| {
            judge.hear(enhanced, 400, true);
            fake.run_until(judge.peer.until + 1_500);
        }
        try counters_rise();
        var acks: u32 = 0;
        var errors: u32 = 0;
        while (judge.radio.poll()) |event| switch (event) {
            .rx => |frame| acks += @intFromBool(frame.ack_sent),
            .rx_error => errors += 1,
            else => return error.OtherEvent,
        };
        try std.testing.expectEqual(2, fake.air().len);
        try std.testing.expect(errors != 0);
        try std.testing.expect(acks == 2 or lost.rx_packet_received);
        try fake.check();
    };
}

test "a packet that RAIL kept does not outlive a restart" {
    var judge: Judge = undefined;
    try listen(&judge);
    judge.hear(broadcast, 1_000, true);
    fake.controls.drop = .{ .rx_packet_received = true };
    fake.run_until(judge.peer.until + 1_000);
    fake.controls = .{};
    try judge.radio.disable();
    // It is delivered with the stop.
    try std.testing.expectEqualSlices(u8, broadcast, (try only_frame(&judge)).bytes);
    try judge.radio.enable();
    try judge.radio.receive(11);
    judge.hear(legacy, 1_000, true);
    fake.run_until(judge.peer.until + 1_000);
    try std.testing.expectEqualSlices(u8, legacy, (try only_frame(&judge)).bytes);
}

test "a frame that begins in the set of events of the one before" {
    const First = struct { bytes: []const u8, good: bool = true };
    const firsts = [_]First{ .{ .bytes = broadcast }, .{ .bytes = enhanced, .good = false }, .{ .bytes = elsewhere }, .{ .bytes = legacy }, .{ .bytes = enhanced } };
    // The peer's own numbers tell the frames apart.
    var seconds: [2][legacy.len]u8 = undefined;
    @memcpy(seconds[0][0..], legacy);
    @memcpy(seconds[1][0..enhanced.len], enhanced);
    for (&seconds) |*bytes| bytes[2] = 10;
    for (firsts, 0..) |first, index| for ([_][]const u8{ &seconds[0], seconds[1][0..enhanced.len] }) |second| for ([_]bool{ false, true }) |stops| for (0..100) |step| {
        errdefer std.debug.print("first {}, {} octets, stops {}, step {}: {s}\n", .{ index, second.len, stops, step, fake.violation() orelse "" });
        var judge: Judge = undefined;
        try listen(&judge);
        try judge.radio.set_rx_on_when_idle(true);
        judge.hear(first.bytes, 300, first.good);
        fake.calls.mask();
        const acked = first.good and first.bytes[0] & 0x20 != 0 and first.bytes.ptr != elsewhere.ptr;
        judge.hear(second, judge.peer.until + @as(u64, if (acked) 1_800 else 400) - fake.now(), true);
        const until = judge.peer.until;
        fake.run_until(until + 32 * step - 1_600);
        fake.calls.unmask();
        if (stops) try judge.radio.disable();
        fake.run_for(4_000);
        const heard = fake.heard();
        var results: usize = 0;
        while (judge.radio.poll()) |event| switch (event) {
            .fault => return error.Fault,
            .rx => |frame| {
                const of_second = frame.bytes[2] == 10;
                results += @intFromBool(of_second);
                if (frame.ack_sent and heard[@intFromBool(of_second)].ack_start == null) return error.AckInvented;
            },
            else => {},
        };
        const arrived = heard.len == 2 and heard[1].outcome == .packet;
        if (!stops or (arrived and heard[1].ack_start != null)) try std.testing.expectEqual(1, results);
        if (stops) {
            try judge.radio.enable();
            try judge.radio.receive(11);
            fake.run_for(300);
        }
        judge.hear(enhanced, 300, true);
        fake.run_for(4_000);
        try std.testing.expect((try only_frame(&judge)).ack_sent);
        try counters_rise();
        try fake.check();
    };
}

test "the same frame again is another frame" {
    // Refusing the second one, or pausing ACKs for the first one alone.
    const Change = enum { none, refuses, resumes };
    for (std.enums.values(Change)) |change| for (0..8) |bits| for (0..125) |step| {
        const good = [_]bool{ bits & 1 != 0, bits & 2 != 0 };
        const answers_first = bits & 4 != 0;
        errdefer std.debug.print("good {any}, answers first {}, {t}, step {}: {s}\n", .{ good, answers_first, change, step, fake.violation() orelse "" });
        var judge: Judge = undefined;
        try listen(&judge);
        try judge.radio.set_rx_on_when_idle(true);
        if (change == .resumes) judge.radio.set_promiscuous(true);
        judge.hear(enhanced, 300, good[0]);
        const first_end = judge.peer.until;
        if (change == .refuses) {
            // After the address. RAIL stays promiscuous until the frame ends.
            fake.run_until(first_end - 32 * (enhanced.len + 3) + 290);
            judge.radio.set_promiscuous(true);
            judge.radio.set_promiscuous(false);
        }
        if (answers_first) fake.run_until(first_end - 200);
        fake.calls.mask();
        fake.run_until(first_end + 10);
        if (change == .refuses) judge.radio.set_short_address(5);
        judge.radio.set_promiscuous(false);
        judge.hear(enhanced, first_end + @as(u64, if (answers_first and good[0]) 1_800 else 400) - fake.now(), good[1]);
        fake.run_until(judge.peer.until + 10 * step - 1_100);
        fake.calls.unmask();
        fake.run_for(5_000);

        const heard = fake.heard();
        var frames: [2]u32 = @splat(0);
        var errors: u32 = 0;
        while (judge.radio.poll()) |event| switch (event) {
            .rx => |frame| {
                const second = heard.len == 2 and frame.timestamp_us.? == heard[1].frame.sfd_end + fake.clock_offset;
                frames[@intFromBool(second)] += 1;
                if (frame.ack_sent and heard[@intFromBool(second)].ack_start == null) return error.AckInvented;
            },
            .rx_error => errors += 1,
            else => return error.OtherEvent,
        };
        try std.testing.expectEqual(@intFromBool(good[0]), frames[0]);
        const arrived = heard.len == 2 and heard[1].outcome == .packet;
        try std.testing.expectEqual(@intFromBool(arrived and change != .refuses), frames[1]);
        const failed = !good[0] or (heard.len == 2 and heard[1].outcome == .bad_fcs);
        try std.testing.expectEqual(failed, errors != 0);

        judge.radio.set_short_address(1);
        fake.run_for(1_000);
        judge.hear(enhanced, 300, true);
        fake.run_for(4_000);
        try std.testing.expect((try only_frame(&judge)).ack_sent);
        try counters_rise();
        try fake.check();
    };
}

test "a packet event that comes with the next frame leaves its counter alone" {
    var judge: Judge = undefined;
    try listen(&judge);
    try judge.radio.set_rx_on_when_idle(true);
    judge.hear(enhanced, 300, true);
    fake.controls.late = .{ .rx_packet_received = true };
    fake.controls.late_us = 2_600;
    fake.controls.drop = .{ .txack_packet_sent = true };
    judge.radio.set_short_address(1);
    fake.run_until(judge.peer.until - 100);
    judge.radio.set_short_address(5);
    judge.radio.set_short_address(1);
    fake.run_until(judge.peer.until + 400);
    judge.hear(enhanced, 1_300, true);
    fake.run_until(judge.peer.until + 100);
    fake.controls = .{};
    fake.run_for(5_000);
    judge.hear(enhanced, 300, true);
    fake.run_for(4_000);
    try counters_rise();
    try fake.check();
}

/// A frame of the peer, after what it sent last.
fn hear_after(judge: *Judge, bytes: []const u8, gap: u64) void {
    judge.hear(bytes, judge.peer.until + gap - fake.now(), true);
}

/// From the end of a frame to the SFD of one after its ACK.
const after_ack_us = 1_200;

test "an ACK belongs to the frame that asked for it" {
    var judge: Judge = undefined;
    try listen(&judge);
    try judge.radio.set_rx_on_when_idle(true);
    judge.hear(broadcast, 300, true);
    fake.run_for(400);
    // The broadcast, the frame with its ACK and the start of a third one come
    // in one set.
    fake.calls.mask();
    hear_after(&judge, legacy, 400);
    hear_after(&judge, enhanced, after_ack_us);
    fake.run_until(judge.peer.until - 200);
    fake.calls.unmask();
    fake.run_for(3_000);
    for ([_][]const u8{ broadcast, legacy, enhanced }) |bytes| {
        const frame = judge.radio.poll().?.rx;
        try std.testing.expectEqualSlices(u8, bytes, frame.bytes);
        try std.testing.expectEqual(bytes.ptr != broadcast.ptr, frame.ack_sent);
    }
    try fake.check();
}

test "of two ACKs in one set nothing says which one failed" {
    for ([_]bool{ false, true }) |failed| {
        errdefer std.debug.print("failed {}\n", .{failed});
        var judge: Judge = undefined;
        try listen(&judge);
        try judge.radio.set_rx_on_when_idle(true);
        fake.controls.drop = .{ .rx_sync_detect = true, .data_request_command = true, .rx_packet_received = true, .txack_packet_sent = true };
        judge.hear(legacy, 300, true);
        hear_after(&judge, legacy, after_ack_us);
        fake.run_until(judge.peer.until + 1_000);
        fake.controls = .{};
        fake.deliver(.{ .rx_packet_received = true, .txack_packet_sent = true, .txack_aborted = failed }, null);
        fake.run_for(3_000);
        for (0..2) |_| {
            const event = judge.radio.poll() orelse return error.NothingReceived;
            try std.testing.expectEqual(!failed, event.rx.ack_sent);
        }
        try std.testing.expectEqual(null, judge.radio.poll());
    }
}

test "the Pending bit of an ACK is not that of the next one" {
    var judge: Judge = undefined;
    try listen(&judge);
    try judge.radio.set_rx_on_when_idle(true);
    judge.hear(legacy, 300, true);
    fake.run_for(400);
    fake.calls.mask();
    // This one is from a child that has data waiting.
    hear_after(&judge, enhanced, after_ack_us);
    fake.run_until(judge.peer.until - 200);
    fake.calls.unmask();
    fake.run_for(3_000);
    for ([_]bool{ false, true }) |pending| {
        const frame = judge.radio.poll().?.rx;
        try std.testing.expect(frame.ack_sent);
        try std.testing.expectEqual(pending, frame.acked_with_frame_pending);
    }
    for (fake.air(), [_]bool{ false, true }) |*sent, pending|
        try std.testing.expectEqual(pending, sent.bytes()[0] & 0x10 != 0);
}

test "a start is reported when its event is lost" {
    const Lost = struct { events: Events, faults: bool = false };
    for ([_]Lost{
        .{ .events = .{ .tx_started = true } },
        .{ .events = .{ .tx_packet_sent = true } },
        .{ .events = .{ .tx_started = true, .tx_packet_sent = true } },
        .{ .events = .{ .tx_started = true, .tx_packet_sent = true, .rx_ack_timeout = true }, .faults = true },
    }, 0..) |lost, case| for ([_]bool{ false, true }) |csma_ca| {
        errdefer std.debug.print("case {}, CSMA {}\n", .{ case, csma_ca });
        var judge: Judge = undefined;
        try listen(&judge);
        fake.controls.drop = lost.events;
        try judge.transmit(&.{ .bytes = own_acked, .channel = 11, .csma_ca = csma_ca, .max_frame_retries = 0 });
        fake.run_for(200_000);
        var starts: u32 = 0;
        var is_done = false;
        while (judge.radio.poll()) |event| switch (event) {
            .fault => try std.testing.expect(lost.faults),
            .tx_started => |started| {
                starts += 1;
                const wanted: ?u64 = if (lost.faults) null else fake.last(.frame, 0).?.start + shr_us + fake.clock_offset;
                try std.testing.expectEqual(wanted, started.timestamp_us);
            },
            .tx_done => |done| {
                is_done = true;
                try std.testing.expectEqual(if (lost.faults) Interface.TxStatus.failed else .no_ack, done.status);
            },
            else => return error.OtherEvent,
        };
        try std.testing.expectEqual(1, starts);
        try std.testing.expect(is_done);
    };
}

test "after an assertion every frame that RAIL was given counts as started" {
    var starts: [3]u32 = @splat(0);
    for ([_]struct { csma_ca: bool = false, at: ?u64 = null, until: u64 }{
        .{ .until = 400 },
        .{ .csma_ca = true, .until = 400 },
        // The launch comes from a timer, and so does the retry.
        .{ .at = 3_000, .until = 3_200 },
        .{ .until = 9_000 },
    }, 0..) |case, number| {
        for (0..case.until) |step| {
            errdefer std.debug.print("case {}, step {}\n", .{ number, step });
            var judge: Judge = undefined;
            try listen(&judge);
            fake.controls.assert_at = fake.now() + step;
            judge.transmit(&.{
                .bytes = own_acked,
                .channel = 11,
                .csma_ca = case.csma_ca,
                .tx_at_us = if (case.at) |at| judge.radio.now_us() + at else null,
                .max_frame_retries = @intFromBool(case.at == null),
            }) catch continue;
            fake.run_for(20_000);
            var count: u32 = 0;
            while (judge.radio.poll()) |event| if (event == .tx_started) {
                count += 1;
            };
            try std.testing.expectEqual(fake.air().len, count);
            starts[count] += 1;
        }
    }
    for (starts) |count| try std.testing.expect(count != 0);
}

test "a stop reports a start whose events are unread" {
    for ([_]bool{ false, true }) |csma_ca| for (0..200) |step| {
        errdefer std.debug.print("CSMA {}, step {}\n", .{ csma_ca, step });
        var judge: Judge = undefined;
        try listen(&judge);
        try judge.transmit(&.{ .bytes = own_plain, .channel = 11, .csma_ca = csma_ca, .max_frame_retries = 0 });
        while (judge.driver.tx.waiting) fake.run_for(5);
        fake.controls.late = .{ .tx_channel_clear = true, .tx_started = true };
        fake.controls.late_us = 1_000;
        fake.run_for(10 * step);
        // The frame can begin between the driver's look at it and its stop.
        fake.controls.preemption = .{ .at = .abort, .us = 250 };
        try judge.radio.sleep();
        const started = switch (judge.radio.poll().?) {
            .tx_started => |started| started.timestamp_us.?,
            .tx_done => null,
            else => return error.OtherEvent,
        };
        if (started != null) try std.testing.expect(judge.radio.poll().? == .tx_done);
        const sent = fake.last(.frame, 0) orelse {
            try std.testing.expectEqual(null, started);
            continue;
        };
        if (started) |at| try std.testing.expectEqual(sent.start + shr_us + fake.clock_offset, at);
        // The time of the cut is known to that of the call. In doubt it is told.
        const on_air = sent.end.? - sent.start;
        if (on_air >= shr_us) try std.testing.expect(started != null);
        if (on_air + 20 < shr_us) try std.testing.expectEqual(null, started);
    };
}

test "a stop does not cut a frame between its preamble and its SFD" {
    for ([_]bool{ false, true }) |csma_ca| {
        for (0..300) |step| {
            errdefer std.debug.print("CSMA {}, step {}\n", .{ csma_ca, step });
            var judge: Judge = undefined;
            try listen(&judge);
            try judge.transmit(&.{ .bytes = own_plain, .channel = 11, .csma_ca = csma_ca, .max_frame_retries = 0 });
            fake.controls.late = .{ .tx_channel_clear = true, .tx_started = true };
            fake.controls.late_us = 1_000;
            while (fake.air().len == 0) fake.run_for(1);
            fake.run_for(step);
            try judge.radio.sleep();
            const sent = fake.last(.frame, 0).?;
            try std.testing.expect(sent.end.? - sent.start >= shr_us);
        }
    }
}

test "a stop after the whole frame does not deny it" {
    for ([_]struct { bytes: []const u8, security: Interface.TxSecurity, status: Interface.TxStatus }{
        .{ .bytes = own_plain, .security = .none, .status = .sent },
        // It went out without its seal.
        .{ .bytes = own_secured, .security = .assign_counter, .status = .aborted },
    }) |case| {
        var judge: Judge = undefined;
        try listen(&judge);
        try judge.radio.transmit(&.{ .bytes = case.bytes, .channel = 11, .security = case.security, .max_frame_retries = 0 });
        fake.controls.hold = .{ .from = fake.now(), .until = fake.now() + 20_000 };
        fake.run_for(15_000);
        try std.testing.expect(fake.last(.frame, 0).?.whole());
        try judge.radio.sleep();
        try std.testing.expect(judge.radio.poll().? == .tx_started);
        try std.testing.expectEqual(case.status, judge.radio.poll().?.tx_done.status);
        try fake.check();
    }
}

test "a late event of one attempt is not a start of the next" {
    const wants_ack = [1]u8{own_plain[0] | 0x20} ++ own_plain[1..].*;
    for ([_]Events{ .{ .tx_started = true }, .{ .tx_packet_sent = true } }) |event| for (0..40) |late| for (0..40) |step| {
        errdefer std.debug.print("start {}, late {}, step {}\n", .{ event.tx_started, late, step });
        var judge: Judge = undefined;
        try listen(&judge);
        try judge.transmit(&.{ .bytes = &wants_ack, .channel = 11, .csma_ca = false, .max_frame_retries = 1 });
        fake.controls.late = event;
        fake.controls.late_us = 500 + 70 * @as(u32, @intCast(late));
        while (fake.air().len == 0) fake.run_for(1);
        fake.run_for(2_400 + 25 * step);
        try judge.radio.sleep();
        var starts: usize = 0;
        while (judge.radio.poll()) |told| starts += @intFromBool(told == .tx_started);
        var on_air: usize = 0;
        // The time of the cut is known to that of the call.
        for (fake.air()) |*sent| on_air += @intFromBool(sent.end.? + 20 >= sent.start + shr_us);
        try std.testing.expect(starts <= on_air);
    };
}

test "a late completion beside a clear event is not that of the frame to come" {
    const wants_ack = [1]u8{own_plain[0] | 0x20} ++ own_plain[1..].*;
    for (0..60) |step| {
        errdefer std.debug.print("step {}\n", .{step});
        var judge: Judge = undefined;
        try listen(&judge);
        try judge.transmit(&.{ .bytes = &wants_ack, .channel = 11, .csma_ca = false, .max_frame_retries = 0 });
        fake.controls.late = .{ .tx_packet_sent = true };
        fake.controls.late_us = 3_000;
        try judge.run(3_500);
        while (judge.radio.poll()) |_| {}
        const told_at = fake.last(.frame, 0).?.end.? + fake.controls.late_us;
        fake.controls.late = .{};
        // It is told while the next launch masks the interrupts.
        fake.controls.hold = .{ .from = told_at + 25, .until = told_at + 400 };
        fake.run_until(told_at - step);
        try judge.radio.transmit(&.{ .bytes = own_plain, .channel = 11, .max_frame_retries = 0 });
        fake.run_for(20_000);
        const at = switch (judge.radio.poll().?) {
            .tx_started => |started| started.timestamp_us,
            else => return error.OtherEvent,
        };
        try std.testing.expectEqual(fake.last(.frame, 0).?.start + shr_us + fake.clock_offset, at);
        const done = judge.radio.poll().?.tx_done;
        try std.testing.expectEqual(.sent, done.status);
    }
}

test "a lost ACK completion beside a frame of ours is no fault" {
    for ([_][]const u8{ legacy, enhanced }) |bytes| for ([_]bool{ false, true }) |csma_ca| for (0..200) |step| {
        errdefer std.debug.print("CSMA {}, step {}\n", .{ csma_ca, step });
        var judge: Judge = undefined;
        try listen(&judge);
        try judge.radio.set_rx_on_when_idle(true);
        fake.controls.drop = .{ .txack_packet_sent = true };
        judge.hear(bytes, 300, true);
        fake.run_for(25 * step);
        const long = own_plain ++ &@as([80]u8, @splat(0x33));
        judge.transmit(&.{ .bytes = long, .channel = 11, .csma_ca = csma_ca }) catch |failure| {
            try std.testing.expectEqual(error.Busy, failure);
            continue;
        };
        fake.run_for(30_000);
        var frames: u32 = 0;
        while (judge.radio.poll()) |event| switch (event) {
            .rx => frames += 1,
            .tx_started => {},
            // The peer can keep the channel busy.
            .tx_done => |done| if (done.status != .sent and done.status != .channel_access_failure) return error.WrongTerminal,
            else => return error.OtherEvent,
        };
        try std.testing.expect(frames <= 1);
    };
}

test "an ACK that nobody has decided is not sent" {
    var judge: Judge = undefined;
    try listen(&judge);
    try judge.radio.set_rx_on_when_idle(true);
    judge.hear(legacy, 300, true);
    // The request of the first frame is handled. Its end comes with the poll.
    fake.run_until(judge.peer.until - 300);
    fake.calls.mask();
    hear_after(&judge, poll_command, after_ack_us);
    fake.run_until(judge.peer.until - 10);
    fake.calls.unmask();
    fake.run_for(3_000);
    while (judge.radio.poll()) |event| if (event != .rx) return error.OtherEvent;
    try std.testing.expectEqual(1, fake.air().len);
    try fake.check();
}

test "a timed launch denies only the ACK that it would cut" {
    var acked: u32 = 0;
    for (0..150) |step| {
        errdefer std.debug.print("step {}\n", .{step});
        var judge: Judge = undefined;
        try listen(&judge);
        try judge.radio.set_rx_on_when_idle(true);
        judge.hear(legacy, 2_000, true);
        const end = judge.peer.until;
        const at = judge.radio.now_us() + end - fake.now() + 20 * step;
        try judge.transmit(&.{ .bytes = own_plain, .channel = 11, .csma_ca = false, .tx_at_us = at, .max_frame_retries = 0 });
        fake.run_until(end + 8_000);
        for (fake.air()) |*sent| try std.testing.expect(!sent.cut);
        const is_acked = fake.last(.ack, 0) != null;
        // Nothing stands in its way any more.
        if (step >= 78) try std.testing.expect(is_acked);
        acked += @intFromBool(is_acked);
        while (judge.radio.poll()) |event| switch (event) {
            .rx => |frame| try std.testing.expectEqual(is_acked, frame.ack_sent),
            .tx_done => |done| try std.testing.expectEqual(.sent, done.status),
            .tx_started => {},
            // The launch took the radio from the frame.
            .rx_error => try std.testing.expect(!is_acked),
            else => return error.OtherEvent,
        };
    }
    try std.testing.expect(acked < 150);
}

test "an enhanced ACK that is written too late is no surprise" {
    var judge: Judge = undefined;
    try listen(&judge);
    judge.hear(enhanced, 1_000, true);
    const end = judge.peer.until;
    fake.controls.hold = .{ .from = fake.now(), .until = end + 250 };
    fake.run_until(end + 3_000);
    try std.testing.expectEqual(.underflow, fake.heard()[0].ack_end);
    try std.testing.expect(!(try only_frame(&judge)).ack_sent);
    try std.testing.expectEqual(0, judge.driver.impossible_events);
}

test "the counter of an ACK is reported without its completion" {
    for ([_]enum { lost, asserted }{ .lost, .asserted }) |how| {
        errdefer std.debug.print("{t}\n", .{how});
        var judge: Judge = undefined;
        try listen(&judge);
        judge.hear(enhanced, 1_000, true);
        const end = judge.peer.until;
        switch (how) {
            .lost => fake.controls.drop = .{ .txack_packet_sent = true },
            .asserted => fake.controls.assert_at = end + 500,
        }
        fake.run_until(end + 10_000);
        const frame = while (judge.radio.poll()) |event| switch (event) {
            .rx => |frame| break frame,
            .fault => try std.testing.expectEqual(.asserted, how),
            else => return error.OtherEvent,
        } else return error.NothingReceived;
        try std.testing.expect(!frame.ack_sent);
        const spent = frame.ack_security.?;
        try std.testing.expectEqual(first_counter, spent.frame_counter);
        try std.testing.expectEqual(key_index, spent.key_index);
    }
}

test "the late start of a frame that is over begins nothing" {
    for ([_]Events{ .{ .rx_sync_detect = true }, .{ .data_request_command = true } }) |late| {
        errdefer std.debug.print("{}\n", .{late.rx_sync_detect});
        var judge: Judge = undefined;
        try listen(&judge);
        try judge.radio.set_rx_on_when_idle(true);
        judge.hear(broadcast, 300, true);
        fake.controls.late = late;
        fake.controls.late_us = 2_500;
        fake.run_until(judge.peer.until + 3_000);
        try std.testing.expectEqualSlices(u8, broadcast, (try only_frame(&judge)).bytes);
        try std.testing.expectEqual(.none, judge.driver.staged.part);
        fake.run_for(20_000);
        try std.testing.expectEqual(null, judge.radio.poll());
    }
}

test "a request that is told during the ACK is not the next frame's" {
    for ([_][]const u8{ legacy, enhanced }) |bytes| for (0..60) |step| {
        errdefer std.debug.print("version {}, step {}\n", .{ bytes[1] >> 4 & 3, step });
        var judge: Judge = undefined;
        try listen(&judge);
        try judge.radio.set_rx_on_when_idle(true);
        judge.hear(bytes, 300, true);
        fake.controls.late = .{ .data_request_command = true };
        fake.controls.late_us = 25 * @as(u32, @intCast(step)) + 1_000;
        fake.run_until(judge.peer.until + 3_000);
        const sent = fake.last(.ack, 0);
        const frame = try only_frame(&judge);
        try std.testing.expectEqual(sent != null, frame.ack_sent);
        try std.testing.expectEqual(.none, judge.driver.staged.part);
        try std.testing.expectEqual(0, judge.driver.impossible_events);
    };
}

fn counters_rise() !void {
    var last: u32 = 0;
    for (fake.air()) |*sent| if (sent.len > 5) {
        const header = try mac.frame.parse(sent.bytes());
        const counter = counter_of(sent.bytes(), &header);
        if (counter <= last) return error.CounterUsedAgain;
        last = counter;
    };
}

test "an answer that comes after the frame has ended does not decide" {
    var judge: Judge = undefined;
    try listen(&judge);
    judge.hear(legacy, 1_000, true);
    const end = judge.peer.until;
    fake.calls.mask();
    fake.run_until(end - 100);
    judge.radio.set_short_address(5);
    fake.run_until(end + 100);
    judge.radio.set_short_address(1);
    fake.calls.unmask();
    fake.run_for(3_000);
    try std.testing.expectEqual(null, judge.radio.poll());
    try fake.check();
}

test {
    _ = @import("ieee802154_model_tests.zig");
}

const steps_of_a_run = 400;

/// One of them.
fn pick(random: std.Random, comptime T: type, items: []const T) T {
    return items[random.uintLessThan(usize, items.len)];
}

fn act(judge: *Judge, random: std.Random) !void {
    const radio = judge.radio;
    const refused = error.Busy;
    switch (random.uintLessThan(u8, 24)) {
        0...6 => {
            const bytes = pick(random, []const u8, &.{ own_plain, own_acked, own_secured, own_longest });
            const timed = random.uintLessThan(u8, 3) == 0;
            const secured = bytes.ptr == own_secured.ptr or bytes.ptr == own_longest.ptr;
            judge.transmit(&.{
                .bytes = bytes,
                .channel = 11,
                .csma_ca = random.boolean(),
                .max_frame_retries = if (timed) 0 else random.uintLessThan(u8, 3),
                .tx_at_us = if (timed) radio.now_us() + random.uintLessThan(u64, 4_000) else null,
                .tx_power = pick(random, ?i8, &.{ null, 5, -10 }),
                .receive_after = random.boolean(),
                .security = if (secured) .assign_counter else .none,
            }) catch |failure| if (failure != refused) return failure;
        },
        7 => if (radio.cca()) {
            judge.live = .cca;
        } else |failure| if (failure != refused) return failure,
        8 => if (radio.energy_scan(11, 1 + random.uintLessThan(u32, 1_500))) {
            judge.live = .energy_scan;
        } else |failure| if (failure != refused) return failure,
        9, 10 => radio.receive(11) catch |failure| if (failure != refused) return failure,
        11 => radio.receive(12) catch |failure| if (failure != refused) return failure,
        12, 13 => try radio.receive_at(pick(random, u8, &.{ 11, 12 }), radio.now_us() + random.uintLessThan(u64, 3_000), random.uintLessThan(u32, 3_000)),
        14 => try radio.set_rx_on_when_idle(random.uintLessThan(u8, 3) != 0),
        15 => {
            judge.stopped = true;
            try radio.sleep();
        },
        16 => {
            judge.stopped = true;
            try radio.disable();
            try radio.enable();
        },
        17 => {
            const masked = hold_back(random);
            defer if (masked) fake.calls.unmask();
            radio.set_promiscuous(random.uintLessThan(u8, 4) == 0);
        },
        18 => try radio.set_deliver_bad_fcs(random.boolean()),
        19 => try radio.set_tx_power(pick(random, i8, &.{ 0, 10, -20 })),
        20 => {
            const masked = hold_back(random);
            defer if (masked) fake.calls.unmask();
            radio.set_pan_id(if (random.uintLessThan(u8, 4) == 0) 0x4321 else pan);
            judge.pan_changes += 1;
        },
        21 => {
            const masked = hold_back(random);
            defer if (masked) fake.calls.unmask();
            try radio.set_src_match_enabled(random.boolean());
        },
        22 => try radio.set_csl(if (random.boolean()) .{ .period = 100, .peer = .{ .short = 2, .extended = @splat(1) } } else null),
        else => _ = radio.rssi() catch |failure| switch (failure) {
            error.Busy, error.InvalidState => {},
            else => return failure,
        },
    }
}

/// Whether the caller of a setter has a mask of its own. The radio goes on for a
/// while behind it.
fn hold_back(random: std.Random) bool {
    if (random.uintLessThan(u8, 3) != 0) return false;
    fake.calls.mask();
    fake.run_for(random.uintLessThan(u64, 60));
    return true;
}

fn disturb(random: std.Random, faulty: bool) void {
    const controls = &fake.controls;
    controls.timer_first = random.boolean();
    controls.cancel_in_turnaround = random.boolean();
    controls.hold = if (random.uintLessThan(u8, 3) == 0) hold: {
        const from = fake.now() + random.uintLessThan(u64, 2_000);
        break :hold .{ .from = from, .until = from + random.uintLessThan(u64, 600) };
    } else null;
    controls.preemption = if (random.uintLessThan(u8, 3) == 0) .{
        .at = random.enumValue(@FieldType(fake.Preemption, "at")),
        .us = random.uintLessThan(u32, 150),
    } else null;
    controls.failing_block = if (random.uintLessThan(u8, 8) == 0) random.uintLessThan(u32, 6) else null;
    if (!faulty) return;
    controls.drop = if (random.uintLessThan(u8, 4) == 0) @bitCast(@as(u64, 1) << random.uintLessThan(u6, 37)) else .{};
    controls.late = if (random.uintLessThan(u8, 4) == 0) @bitCast(@as(u64, 1) << random.uintLessThan(u6, 37)) else .{};
    controls.late_us = random.uintLessThan(u32, 3_000);
}

fn run_randomly(seed: u64, faulty: bool) !void {
    var generator: std.Random.DefaultPrng = .init(seed);
    const random = generator.random();
    var judge: Judge = undefined;
    try judge.start();
    judge.faulty = faulty;
    for (0..steps_of_a_run) |_| {
        errdefer std.debug.print("at {}\n", .{fake.now()});
        switch (random.uintLessThan(u8, 8)) {
            0, 1 => act(&judge, random) catch |failure| {
                // A fault disables the radio until the next `enable`.
                if (!faulty or failure != error.InvalidState) return failure;
                try radio_again(&judge);
            },
            2 => disturb(random, faulty),
            3, 4 => if (judge.peer.until < fake.now()) {
                judge.peer.answers = random.uintLessThan(u8, 4) != 0;
                const bytes = pick(random, []const u8, &.{ legacy, enhanced, broadcast, elsewhere, poll_command });
                judge.hear(bytes, shr_us + 1 + random.uintLessThan(u64, 800), random.uintLessThan(u8, 6) != 0);
            },
            5 => try judge.collect(),
            else => {},
        }
        try judge.run(random.uintLessThan(u64, 700));
        const masked = hold_back(random);
        const now = judge.radio.now_us();
        if (masked) fake.calls.unmask();
        if (now < judge.time) return error.TimeWentBack;
        judge.time = now;
        try fake.check();
    }
    try judge.finish();
}

fn radio_again(judge: *Judge) !void {
    try judge.collect();
    try judge.radio.enable();
}

test "random interleavings" {
    for (0..400) |seed| {
        errdefer std.debug.print("seed {}: {s}\n", .{ seed, fake.violation() orelse "" });
        try run_randomly(seed, false);
    }
}

test "lost and late events at random" {
    for (0..400) |seed| {
        errdefer std.debug.print("seed {}: {s}\n", .{ seed, fake.violation() orelse "" });
        try run_randomly(seed, true);
    }
}
