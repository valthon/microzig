//! What docs/design/efr32-ieee802154.md promises where RAIL and the foreground
//! race, as scenarios on the simulated RAIL. They use the driver only through
//! `IEEE802154_Radio`, and look at the air and at the simulated clock.
//!
//! `Driver` is an adapter in the driver's tests, with
//! - `init(*Driver) !void`, which starts from the state after a chip reset,
//!   statics included, with `ieee802154_enhanced` on and `fake.calls`;
//! - `ieee802154_radio(*Driver) Radio`;
//! - `deinit(*Driver) void`.
const std = @import("std");
const fake = @import("ieee802154_fake_rail.zig");
const Radio = @import("radio_drivers").base.IEEE802154_Radio;

/// Every scenario with every parameter.
pub fn run_all(comptime Driver: type) !void {
    for (std.enums.values(Command)) |command| for ([_]bool{ false, true }) |matched|
        try legacy_pending(Driver, command, matched);
    for ([_]bool{ false, true }) |in_turnaround| {
        for (std.enums.values(PanChange)) |change| try pan_change(Driver, change, in_turnaround);
        for (late_margins) |left| try missed_launch_retunes(Driver, left, in_turnaround);
        for (launch_margins) |left| try launch_meets_frame(Driver, left, in_turnaround);
        for (std.enums.values(Gap)) |gap| try interrupted_commitment(Driver, gap, in_turnaround);
    }
    for (std.enums.values(Assertion)) |moment| try assertion(Driver, moment);
    for (std.enums.values(Stage)) |stage| for (std.enums.values(Evidence)) |evidence|
        try watchdog(Driver, stage, evidence);
    try disable_without_clock(Driver);
    for (std.enums.values(ClockReader)) |reader| {
        try clock_fault_during_transmit(Driver, reader);
        for ([_]u8{ 1, always }) |times| try interrupted_clock_reading(Driver, reader, times);
    }
    for (std.enums.values(Admission)) |admission| try clock_fault_at_admission(Driver, admission);
    try clock_recovers(Driver);
    try time_never_steps_back(Driver);
    for ([_]u8{ 2, always }) |times| try interrupted_start(Driver, times);
    for ([_]u8{ 1, always }) |times| try interrupted_estimate(Driver, times);
    for (std.enums.values(BlockUser)) |user| for ([_]u8{ 0, 2 }) |after| try failed_block(Driver, user, after);
}

// `in_turnaround`: RAIL still cancels an ACK between the end of the frame and
// the start of the ACK. The driver has to be right with either answer.

const pan = 0x1234;
const new_pan = 0x4321;
const child = 2;
const key_index = 1;
const first_counter = 100;

const unicast: []const u8 = &.{ 0x61, 0x98, 9, 0x34, 0x12, 1, 0, child, 0 };
/// Long enough that the request event is far from the end.
const long_unicast: []const u8 = unicast ++ @as([55]u8, @splat(0x55));
const longest_quiet: []const u8 = [_]u8{0x41} ++ unicast[1..] ++ @as([116]u8, @splat(0x55));
const broadcast: []const u8 = &[_]u8{ 0x41, 0x98, 9, 0x34, 0x12, 0xff, 0xff, child, 0 } ++ @as([55]u8, @splat(0x55));
const broadcast_new_pan: []const u8 = [_]u8{ 0x41, 0x98, 9, 0x21, 0x43 } ++ broadcast[5..];
/// Authenticated and encrypted with a MIC of four octets, key index 1.
const auxiliary: []const u8 = &.{ 0x0d, 7, 0, 0, 0, key_index };
const secured_enhanced: []const u8 = [_]u8{ 0x69, 0xa8 } ++ unicast[2..] ++ auxiliary ++ @as([20]u8, @splat(0x55));
/// What we send: to the child, without an ACK request.
const own: []const u8 = &[_]u8{ 0x41, 0x98, 77, 0x34, 0x12, child, 0, 1, 0 } ++ @as([55]u8, @splat(0x33));
const own_longest: []const u8 = own ++ @as([61]u8, @splat(0x33));
const own_secured: []const u8 = [_]u8{ 0x49, 0xa8 } ++ own[2..9] ++ [_]u8{ 0x0d, 0, 0, 0, 0, key_index } ++ @as([20]u8, @splat(0));
/// The same with a payload that shows.
const own_secret: []const u8 = own_secured[0..15] ++ @as([16]u8, @splat(0x33)) ++ @as([4]u8, @splat(0));

const Seen = struct {
    event: Radio.Event,
    at: u64,
    bytes: [Radio.max_frame_len]u8,

    fn keep(self: *Seen, bytes: []const u8) []const u8 {
        @memcpy(self.bytes[0..bytes.len], bytes);
        return self.bytes[0..bytes.len];
    }
};

fn Bench(comptime Driver: type) type {
    return struct {
        const Self = @This();

        driver: Driver,
        radio: Radio,
        seen: [16]Seen,
        len: usize,

        /// Receives on channel 11, now and whenever idle.
        fn start(self: *Self) !void {
            fake.reset();
            self.len = 0;
            try self.driver.init();
            self.radio = self.driver.ieee802154_radio();
            const radio = self.radio;
            radio.set_pan_id(pan);
            radio.set_short_address(1);
            radio.set_extended_address(@splat(7));
            try radio.set_mac_keys(&.{
                .index = key_index,
                .previous = @splat(1),
                .current = @splat(2),
                .next = @splat(3),
                .frame_counter = first_counter,
            });
            try radio.enable();
            try radio.set_rx_on_when_idle(true);
            try radio.receive(11);
        }

        /// The driver is done, and broke no rule on the way.
        fn finish(self: *Self) !void {
            self.radio.disable() catch return error.DisableFailed;
            self.collect();
            self.driver.deinit();
            try fake.check();
        }

        fn poll(self: *Self) ?*Seen {
            const event = self.radio.poll() orelse return null;
            const seen = &self.seen[self.len];
            self.len += 1;
            seen.event = event;
            seen.at = fake.now();
            switch (seen.event) {
                .rx => |*frame| frame.bytes = seen.keep(frame.bytes),
                .tx_done => |*done| if (done.sent_header) |header| {
                    done.sent_header = seen.keep(header);
                },
                else => {},
            }
            return seen;
        }

        fn collect(self: *Self) void {
            while (self.poll()) |_| {}
        }

        /// Runs until there is an event, as a woken consumer sees it.
        fn wait(self: *Self, limit: u64) ?*Seen {
            while (fake.now() < limit) {
                if (self.poll()) |seen| return seen;
                fake.run_for(10);
            }
            return null;
        }

        fn wait_all(self: *Self, until: u64) void {
            while (self.wait(until)) |_| {}
        }

        const Tag = std.meta.Tag(Radio.Event);

        fn index(self: *const Self, tag: Tag) ?usize {
            for (self.seen[0..self.len], 0..) |*seen, place| if (seen.event == tag) return place;
            return null;
        }

        fn count(self: *const Self, tag: Tag) usize {
            var total: usize = 0;
            for (self.seen[0..self.len]) |*seen| total += @intFromBool(seen.event == tag);
            return total;
        }

        /// The one frame that was delivered.
        fn delivered(self: *const Self, bytes: []const u8) !*const Radio.RxFrame {
            const place = self.index(.rx) orelse return error.NotDelivered;
            const frame = &self.seen[place].event.rx;
            if (self.count(.rx) != 1 or !std.mem.eql(u8, frame.bytes, bytes)) return error.WrongDelivery;
            return frame;
        }

        fn only_error(self: *const Self, reason: Radio.RxError) !void {
            if (self.index(.rx) != null) return error.WrongDelivery;
            const place = self.index(.rx_error) orelse return error.NoRxError;
            if (self.count(.rx_error) != 1 or self.seen[place].event.rx_error != reason) return error.WrongRxError;
        }

        /// The one terminal, after any start.
        fn terminal(self: *const Self, status: Radio.TxStatus, started: bool) !*const Radio.TxDone {
            const place = self.index(.tx_done) orelse return error.NoTerminal;
            const done = &self.seen[place].event.tx_done;
            if (self.count(.tx_done) != 1 or done.status != status) return error.WrongTerminal;
            if (self.count(.tx_started) != @intFromBool(started)) return error.WrongStart;
            if (self.index(.tx_started)) |first| if (first > place) return error.WrongStart;
            return done;
        }

        fn fault(self: *const Self, reason: Radio.FaultReason) !void {
            const place = self.index(.fault) orelse return error.NoFault;
            if (self.count(.fault) != 1 or self.seen[place].event.fault.reason != reason) return error.WrongFault;
        }

        fn no_fault(self: *const Self) !void {
            if (self.index(.fault) != null) return error.FalseFault;
        }

        /// The radio's clock at a time of the simulation.
        fn radio_time(self: *const Self, at: u64) u64 {
            const near = self.radio.now_us();
            const ahead: i32 = @bitCast(fake.rail_time(at) -% @as(u32, @truncate(near)));
            return @intCast(@as(i64, @intCast(near)) + ahead);
        }

        fn hear(_: *const Self, bytes: []const u8, channel: u8, delay: u64) fake.PeerFrame {
            const frame: fake.PeerFrame = .{ .bytes = bytes, .channel = channel, .sfd_end = fake.now() + delay };
            fake.hear(frame);
            return frame;
        }

        /// `now_us` goes on although RAIL's clock stopped at `stop`, when it returned `then`.
        fn clock_goes_on(self: *const Self, stop: u64, then: u64) !void {
            for (0..2) |_| {
                const before = then + (fake.now() - stop);
                const found = self.radio.now_us();
                const after = then + (fake.now() - stop);
                if (found + 20 < before or found > after + 20) return error.WrongClock;
                fake.run_for(1_000);
            }
        }

        /// The start of our own frame's preamble, seen within a step of `run_for`.
        fn wait_for_preamble(_: *const Self) !u64 {
            const limit = fake.now() + 5_000;
            while (fake.now() < limit) : (fake.run_for(5)) {
                if (fake.last(.frame, 0)) |frame| return frame.start;
            }
            return error.NotSent;
        }
    };
}

const Command = enum {
    poll,
    association_request,
    /// Its command is not visible to the shared rule, which counts it as a possible poll.
    secured,

    fn bytes(self: Command) []const u8 {
        return switch (self) {
            .poll => [_]u8{0x63} ++ unicast[1..] ++ [_]u8{4},
            .association_request => [_]u8{0x63} ++ unicast[1..] ++ [_]u8{ 1, 0x80 },
            .secured => [_]u8{0x6b} ++ unicast[1..] ++ auxiliary ++ [_]u8{ 1, 0x80, 0, 0, 0, 0 },
        };
    }
};

/// Pending in the immediate ACK of a command follows the shared rule.
fn legacy_pending(comptime Driver: type, command: Command, matched: bool) !void {
    var bench: Bench(Driver) = undefined;
    try bench.start();
    try bench.radio.set_src_match_enabled(true);
    try bench.radio.add_src_match(.{ .short = if (matched) child else child + 1 });
    const frame = bench.hear(command.bytes(), 11, 1_000);
    bench.wait_all(frame.end() + 2_000);
    const pending = matched and command != .association_request;
    const ack = fake.last(.ack, 0) orelse return error.NoAck;
    if ((ack.bytes()[0] & 0x10 != 0) != pending) return error.WrongPending;
    const received = try bench.delivered(frame.bytes);
    if (!received.ack_sent) return error.AckNotReported;
    if (received.acked_with_frame_pending != pending) return error.WrongPendingReport;
    try bench.finish();
}

const PanChange = enum {
    /// Broadcast to the new PAN, changed before its destination has passed.
    before_destination,
    /// The same, changed after it. RAIL has ended the reception by then.
    after_destination,
    /// Broadcast to the old PAN, changed before the end.
    broadcast_to_old,
    /// To us in the old PAN, changed when the ACK is decided.
    ack_decided,
    /// The same with the value that is set already.
    unchanged,
    /// To us in the old PAN, changed when the frame has ended and its event is
    /// still latched. The old value counts.
    ended,
    /// Broadcast to the old PAN, changed at the same moment.
    broadcast_ended,
    /// The same, changed before RAIL has raised the event.
    broadcast_just_ended,

    fn after_end(self: PanChange) bool {
        return switch (self) {
            .ended, .broadcast_ended, .broadcast_just_ended => true,
            else => false,
        };
    }
};

/// A new PAN ID counts for a frame that ends after the setter's return, for the
/// ACK and the delivery alike.
fn pan_change(comptime Driver: type, change: PanChange, in_turnaround: bool) !void {
    var bench: Bench(Driver) = undefined;
    try bench.start();
    fake.controls.cancel_in_turnaround = in_turnaround;
    const frame = bench.hear(switch (change) {
        .before_destination, .after_destination => broadcast_new_pan,
        .broadcast_to_old, .broadcast_ended, .broadcast_just_ended => broadcast,
        .ack_decided, .unchanged, .ended => long_unicast,
    }, 11, 1_000);
    fake.run_until(switch (change) {
        .before_destination => frame.sfd_end + 100,
        .after_destination => frame.sfd_end + 600,
        .broadcast_to_old, .ack_decided, .unchanged => frame.sfd_end + 1_000,
        .ended, .broadcast_ended => frame.end() + 20,
        .broadcast_just_ended => frame.end() + 5,
    });
    bench.radio.set_pan_id(if (change == .unchanged) pan else new_pan);
    if (!change.after_end() and fake.now() >= frame.end()) return error.SetterWaited;
    bench.wait_all(frame.end() + 2_000);
    const acked = change == .unchanged or change == .ended;
    if (acked or change == .before_destination or change.after_end()) {
        const received = try bench.delivered(frame.bytes);
        if (received.ack_sent != acked) return error.AckNotReported;
    } else if (bench.len != 0) return error.WrongDelivery;
    if ((fake.last(.ack, 0) != null) != acked) return error.WrongAck;
    // The next frame meets the new value.
    bench.len = 0;
    const next = bench.hear(if (change == .unchanged) broadcast else broadcast_new_pan, 11, 1_000);
    bench.wait_all(next.end() + 2_000);
    _ = try bench.delivered(next.bytes);
    try bench.finish();
}

/// Aborted; about where RAIL no longer aborts the frame; about at its end; and
/// with the ACK on the air.
const late_margins = [_]i32{ 400, 90, 30, -250 };

/// A launch in the past on another channel, `left` microseconds before a frame
/// ends here. The frame is aborted, or finished without its ACK. Only an ACK
/// that RAIL no longer cancels is sent, in full. The receiver is on the other
/// channel before the terminal is visible.
fn missed_launch_retunes(comptime Driver: type, left: i32, in_turnaround: bool) !void {
    var bench: Bench(Driver) = undefined;
    try bench.start();
    fake.controls.cancel_in_turnaround = in_turnaround;
    const frame = bench.hear(long_unicast, 11, 1_000);
    fake.run_until(before_end(frame, left));
    try bench.radio.transmit(&.{
        .bytes = own,
        .channel = 12,
        .csma_ca = false,
        .max_frame_retries = 0,
        .tx_at_us = bench.radio_time(fake.now()) - 1_000,
        .receive_after = true,
    });
    const limit = fake.now() + 5_000;
    while (bench.wait(limit)) |seen| if (seen.event == .tx_done) break;
    // The first frame that a receiver which was turned on by now can hear:
    // 100 us of warm-up and 160 us of preamble and SFD.
    const next = bench.hear(broadcast, 12, 260);
    // The launch does not wait for the completion of the frame that it ended.
    bench.wait_all(fake.now() + 100);
    _ = try bench.terminal(.missed, false);
    if (fake.last(.frame, 0) != null) return error.Sent;
    const ack = fake.last(.ack, 0);
    if (ack) |sent| if (!sent.whole()) return error.AckCut;
    if (aborted(left, bench.index(.rx_error) != null)) {
        try bench.only_error(.aborted);
    } else {
        const received = try bench.delivered(frame.bytes);
        if (received.ack_sent != (ack != null)) return error.WrongAck;
    }
    if (ack != null and left >= @as(i32, if (in_turnaround) 0 else 90)) return error.AckNotCancelled;
    bench.len = 0;
    bench.wait_all(next.end() + 1_000);
    const received = try bench.delivered(next.bytes);
    if (received.channel != 12) return error.WrongChannel;
    try bench.finish();
}

const Assertion = enum {
    /// A secured ACK is on the air, and the end of its frame is still latched.
    reception_latched,
    /// The end of the frame was handled, its ACK is on the air.
    acking,
    /// A secured frame is committed and has not started.
    before_start,
    /// Our frame has started. Its SFD has not ended.
    before_sfd,
    after_sfd,
    /// The end of the frame was handled. Its secured ACK is over, and still latched.
    ack_latched,
    /// A secured frame of ours is on the air, and its start is still latched.
    start_latched,
};

/// After an assertion RAIL is not called again, and what the driver holds is
/// settled as far as it knows. The radio's time goes on.
fn assertion(comptime Driver: type, moment: Assertion) !void {
    var bench: Bench(Driver) = undefined;
    try bench.start();
    const stop = fake.now();
    const then = bench.radio.now_us();
    switch (moment) {
        .ack_latched => {
            const frame = bench.hear(secured_enhanced, 11, 1_000);
            fake.controls.hold = .{ .from = frame.end() + 100, .until = frame.end() + 2_000 };
            fake.controls.assert_at = frame.end() + 1_900;
        },
        .start_latched => {
            try bench.radio.transmit(&.{ .bytes = own_secured, .channel = 11, .csma_ca = false, .security = .assign_counter });
            // After the commitment.
            fake.controls.hold = .{ .from = fake.now() + 300, .until = fake.now() + 2_000 };
            fake.controls.assert_at = fake.now() + 1_900;
        },
        .reception_latched, .acking => {
            const frame = bench.hear(secured_enhanced, 11, 1_000);
            if (moment == .acking) {
                fake.controls.assert_at = frame.end() + 100;
            } else {
                fake.controls.hold = .{ .from = frame.end() - 50, .until = frame.end() + 2_000 };
                fake.controls.assert_at = frame.end() + 1_900;
            }
        },
        .before_start => {
            try bench.radio.transmit(&.{ .bytes = own_secured, .channel = 11, .csma_ca = false, .security = .assign_counter });
            fake.controls.assert_at = fake.now() + 300;
        },
        .before_sfd, .after_sfd => {
            try bench.radio.transmit(&.{ .bytes = own, .channel = 11, .csma_ca = false });
            fake.controls.assert_at = try bench.wait_for_preamble() + @as(u64, if (moment == .before_sfd) 100 else 400);
        },
    }
    // The foreground comes when all of it is over.
    fake.run_for(8_000);
    bench.collect();
    try bench.fault(.radio_reset);
    if (bench.seen[0].event != .fault) return error.FaultNotFirst;
    switch (moment) {
        // The two known limits. The frame is in RAIL's memory, so the counter of its ACK is not reported.
        .reception_latched => {
            const ack = fake.last(.ack, 0) orelse return error.NoAck;
            if (!ack.whole()) return error.NoAck;
            try bench.only_error(.aborted);
        },
        // Nor is a sent ACK whose completion is latched, but its counter is.
        .acking, .ack_latched => {
            if (moment == .ack_latched) {
                const ack = fake.last(.ack, 0) orelse return error.NoAck;
                if (!ack.whole()) return error.NoAck;
            }
            const received = try bench.delivered(secured_enhanced);
            if (received.ack_sent) return error.WrongAck;
            const spent = received.ack_security orelse return error.CounterLost;
            if (spent.frame_counter != first_counter or spent.key_index != key_index) return error.CounterLost;
        },
        // The launch goes on without RAIL, and its start is told in any case.
        .before_start, .start_latched => {
            if (moment == .start_latched and fake.last(.frame, 0) == null) return error.NotSent;
            const done = try bench.terminal(.failed, true);
            const header = done.sent_header orelse return error.CounterLost;
            if (std.mem.readInt(u32, header[10..14], .little) != first_counter) return error.CounterLost;
        },
        .before_sfd, .after_sfd => _ = try bench.terminal(.failed, true),
    }
    if (bench.radio.state() != .disabled) return error.StillEnabled;
    if (bench.radio.enable()) |_| return error.StillEnabled else |err| if (err != error.HardwareFault) return err;
    // None of these calls RAIL either.
    try bench.clock_goes_on(stop, then);
    bench.radio.set_pan_id(new_pan);
    if (bench.radio.transmit(&.{ .bytes = own, .channel = 11 })) |_| return error.StillEnabled else |_| {}
    bench.collect();
    try bench.finish();
}

const Stage = enum { arriving, acking };

/// From the SFD until every hold and every wait of the watchdog has ended.
const watchdog_over_us = 20_000;

/// The event that ends the stage.
const Evidence = enum {
    /// Latched, and held back over the first two expiries of the watchdog.
    held,
    /// Over a third one too, for less than `timer_overdue_us` in all.
    held_twice,
    /// For longer than `timer_overdue_us`.
    held_too_long,
    /// It never comes.
    lost,
};

/// Another interrupt holds the CPU over the first expiry of the watchdog and
/// again after it, so that the timer comes before an event that is latched.
/// The watchdog waits for it, but not without end. Then there is a fault, and
/// what is latched still counts: an ACK that was sent is reported as sent. A
/// packet counts without its event too.
fn watchdog(comptime Driver: type, stage: Stage, evidence: Evidence) !void {
    const lost = evidence == .lost;
    var bench: Bench(Driver) = undefined;
    try bench.start();
    const frame = bench.hear(switch (stage) {
        .arriving => longest_quiet,
        .acking => long_unicast,
    }, 11, 1_000);
    fake.controls.timer_first = true;
    var hold: fake.Hold = switch (stage) {
        .arriving => .{ .from = frame.sfd_end + 2_000, .until = frame.sfd_end + 5_200 },
        .acking => .{ .from = frame.end() + 150, .until = frame.end() + 3_500 },
    };
    hold.again, hold.again_us = switch (evidence) {
        .held, .lost => .{ 1, 300 },
        .held_twice => .{ 2, 4_000 },
        .held_too_long => .{ 13, 1_000 },
    };
    fake.controls.hold = hold;
    if (lost) fake.controls.drop = switch (stage) {
        .arriving => .{ .rx_packet_received = true },
        .acking => .{ .txack_packet_sent = true },
    };
    fake.run_until(frame.sfd_end + watchdog_over_us);
    bench.collect();
    if (evidence == .held_too_long or (stage == .arriving and lost)) {
        try bench.fault(.radio_timeout);
        // A fault loses nothing that is latched, and no packet without its event.
        const received = try bench.delivered(frame.bytes);
        if (received.ack_sent != (stage == .acking)) return error.WrongAck;
        fake.controls = .{};
        try bench.radio.enable();
    } else {
        try bench.no_fault();
        const received = try bench.delivered(frame.bytes);
        if (received.ack_sent != (stage == .acking and !lost)) return error.WrongAck;
    }
    try bench.finish();
}

/// How long before its time on the air a transmit without a CCA commits.
const commit_us = 750 + 160;

/// How long before the end of a frame the launch commits.
const launch_margins = [_]i32{ -250, -190, -170, -100, -20, 0, 20, 43, 44, 63, 64, 65, 80, 95, 110, 125, 140, 160, 200, 400, 1_000 };

fn before_end(frame: fake.PeerFrame, left: i32) u64 {
    return @intCast(@as(i64, @intCast(frame.end())) - left);
}

/// Whether the frame has to end as aborted. RAIL lets one finish that is within
/// 44 us of its end, and the driver has some time to get to the abort: between
/// the two bounds either is right.
fn aborted(left: i32, reported: bool) bool {
    return left >= 160 or (left > 44 and reported);
}

/// The least margin with which the ACK can still be cancelled. The driver has
/// some time to get there.
fn least_cancellable(in_turnaround: bool) i32 {
    return if (in_turnaround) -100 else 63;
}

/// A timed launch commits while a frame that asks for an ACK arrives. The
/// frame is aborted, or loses its ACK and is delivered, and the launch is on
/// time. Only an ACK that RAIL no longer cancels is sent, and then the launch
/// is missed. An ACK is never cut.
fn launch_meets_frame(comptime Driver: type, left: i32, in_turnaround: bool) !void {
    var bench: Bench(Driver) = undefined;
    try bench.start();
    fake.controls.cancel_in_turnaround = in_turnaround;
    const frame = bench.hear(long_unicast, 11, 1_000);
    // After the request event.
    fake.run_until(frame.sfd_end + 500);
    const wanted = before_end(frame, left) + commit_us;
    try bench.radio.transmit(&.{
        .bytes = own,
        .channel = 11,
        .csma_ca = false,
        .max_frame_retries = 0,
        .tx_at_us = bench.radio_time(wanted),
    });
    bench.wait_all(wanted + 4_000);
    try bench.no_fault();
    const ack = fake.last(.ack, 0);
    if (ack) |sent| if (!sent.whole()) return error.AckCut;
    if (fake.last(.frame, 0)) |sent| {
        _ = try bench.terminal(.sent, true);
        try launched_at(sent, wanted);
        if (ack != null) return error.WrongAck;
        if (aborted(left, bench.index(.rx_error) != null)) {
            try bench.only_error(.aborted);
        } else {
            const received = try bench.delivered(frame.bytes);
            if (received.ack_sent) return error.WrongAck;
        }
    } else {
        if (left >= least_cancellable(in_turnaround)) return error.LaunchLost;
        _ = try bench.terminal(.missed, false);
        const received = try bench.delivered(frame.bytes);
        if (ack == null or !received.ack_sent) return error.WrongAck;
    }
    try bench.finish();
}

fn launched_at(sent: *const fake.Transmission, wanted: u64) !void {
    if (!sent.whole() or sent.start + 160 < wanted or sent.start + 160 > wanted + 4) return error.LaunchOffTime;
}

/// Where another interrupt takes the CPU during a commitment.
const Gap = enum { before_cancel, before_abort };

/// A launch commits well before the end of a frame, but another interrupt
/// sits in front of one of its calls until the ACK is due. Before the cancel,
/// the ACK goes out whole and the launch is missed. After it there is no ACK
/// that the abort could cut.
fn interrupted_commitment(comptime Driver: type, gap: Gap, in_turnaround: bool) !void {
    var bench: Bench(Driver) = undefined;
    try bench.start();
    fake.controls.cancel_in_turnaround = in_turnaround;
    const frame = bench.hear(long_unicast, 11, 1_000);
    fake.run_until(frame.sfd_end + 500);
    const wanted = before_end(frame, 200) + commit_us;
    try bench.radio.transmit(&.{
        .bytes = own,
        .channel = 11,
        .csma_ca = false,
        .max_frame_retries = 0,
        .tx_at_us = bench.radio_time(wanted),
    });
    fake.controls.preemption = .{ .at = if (gap == .before_cancel) .cancel else .abort, .us = 420 };
    bench.wait_all(wanted + 4_000);
    try bench.no_fault();
    const ack = fake.last(.ack, 0);
    if (ack) |sent| if (!sent.whole()) return error.AckCut;
    if ((ack != null) != (gap == .before_cancel)) return error.WrongAck;
    const received = try bench.delivered(frame.bytes);
    if (received.ack_sent != (ack != null)) return error.WrongAck;
    if (fake.last(.frame, 0)) |sent| {
        if (ack != null) return error.LaunchOffTime;
        _ = try bench.terminal(.sent, true);
        try launched_at(sent, wanted);
    } else _ = try bench.terminal(.missed, false);
    try bench.finish();
}

/// `disable` with RAIL's clock dead between the preamble and the SFD.
fn disable_without_clock(comptime Driver: type) !void {
    var bench: Bench(Driver) = undefined;
    try bench.start();
    try bench.radio.transmit(&.{ .bytes = own, .channel = 11, .csma_ca = false });
    const preamble = try bench.wait_for_preamble();
    fake.run_until(preamble + 40);
    fake.controls.clock_stopped = true;
    const before = fake.now();
    try bench.radio.disable();
    // The bound on Stop, and the calls around it.
    if (fake.now() - before > 700) return error.DisableTooSlow;
    bench.collect();
    _ = try bench.terminal(.aborted, true);
    try cut_after_sfd(preamble);
    try bench.finish();
}

const ClockReader = enum { now_us, poll };

/// Either call alone finds that RAIL's clock is dead while our frame is on the
/// air, and stops the frame. The radio's time goes on.
fn clock_fault_during_transmit(comptime Driver: type, reader: ClockReader) !void {
    var bench: Bench(Driver) = undefined;
    try bench.start();
    try bench.radio.transmit(&.{ .bytes = own_longest, .channel = 11, .csma_ca = false });
    const preamble = try bench.wait_for_preamble();
    fake.run_until(preamble + 40);
    const stop = fake.now();
    const then = bench.radio.now_us();
    fake.controls.clock_stopped = true;
    while (fake.now() < preamble + 4_000) : (fake.run_for(100)) {
        switch (reader) {
            .now_us => _ = bench.radio.now_us(),
            .poll => bench.collect(),
        }
        if (fake.last(.frame, 0).?.end) |end| if (end <= fake.now()) break;
    }
    try cut_after_sfd(preamble);
    try bench.clock_goes_on(stop, then);
    bench.collect();
    try bench.fault(.clock_stalled);
    _ = try bench.terminal(.failed, true);
    try bench.finish();
}

/// Every sample of the clocks is interrupted.
const always = 255;

/// Another interrupt, longer than the drift bound, comes between the readings
/// of the two clocks. That is no drift, and our frame goes on.
fn interrupted_clock_reading(comptime Driver: type, reader: ClockReader, times: u8) !void {
    var bench: Bench(Driver) = undefined;
    try bench.start();
    try bench.radio.transmit(&.{ .bytes = own_longest, .channel = 11, .csma_ca = false });
    const preamble = try bench.wait_for_preamble();
    fake.run_until(preamble + 40);
    fake.controls.preemption = .{ .at = .clock, .us = 1_100, .times = times };
    switch (reader) {
        .now_us => _ = bench.radio.now_us(),
        .poll => bench.collect(),
    }
    fake.controls.preemption = null;
    bench.wait_all(fake.now() + 8_000);
    try bench.no_fault();
    _ = try bench.terminal(.sent, true);
    const sent = fake.last(.frame, 0) orelse return error.NotSent;
    if (!sent.whole()) return error.FrameCut;
    try bench.finish();
}

const Admission = enum { transmit, receive, energy_scan, cca };

/// The same with the radio receiving: the call is refused, and has no result of its own.
fn clock_fault_at_admission(comptime Driver: type, admission: Admission) !void {
    var bench: Bench(Driver) = undefined;
    try bench.start();
    fake.run_for(500);
    const stop = fake.now();
    const then = bench.radio.now_us();
    fake.controls.clock_stopped = true;
    fake.run_for(2_000);
    const radio = bench.radio;
    if (switch (admission) {
        .transmit => radio.transmit(&.{ .bytes = own, .channel = 11 }),
        .receive => radio.receive(11),
        .energy_scan => radio.energy_scan(11, 1_000),
        .cca => radio.cca(),
    }) |_| return error.Admitted else |_| {}
    try bench.clock_goes_on(stop, then);
    bench.collect();
    try bench.fault(.clock_stalled);
    if (bench.len != 1) return error.WrongResult;
    if (fake.last(.frame, 0) != null) return error.Sent;
    try bench.finish();
}

/// A debugger halts the CPU and `hal.time`, and not RAIL's clock. That is a
/// fault, once. After it everything works, on a time that never goes back.
fn clock_recovers(comptime Driver: type) !void {
    var bench: Bench(Driver) = undefined;
    try bench.start();
    fake.run_for(500);
    const before = bench.radio.now_us();
    fake.halt(1_000_000);
    const found = bench.radio.now_us();
    if (found < before) return error.TimeWentBack;
    bench.collect();
    try bench.fault(.clock_stalled);
    if (bench.len != 1) return error.WrongResult;
    bench.len = 0;
    bench.radio.enable() catch return error.NotRecovered;
    bench.radio.receive(11) catch return error.NotRecovered;
    if (bench.radio.now_us() < found) return error.TimeWentBack;

    const frame = bench.hear(long_unicast, 11, 1_000);
    bench.wait_all(frame.end() + 2_000);
    const received = try bench.delivered(frame.bytes);
    if (!received.ack_sent) return error.AckNotReported;
    if (received.timestamp_us != bench.radio_time(frame.sfd_end)) return error.WrongTimestamp;
    bench.len = 0;
    const wanted = fake.now() + 3_000;
    try bench.radio.transmit(&.{
        .bytes = own,
        .channel = 11,
        .csma_ca = false,
        .max_frame_retries = 0,
        .tx_at_us = bench.radio_time(wanted),
    });
    bench.wait_all(wanted + 4_000);
    try bench.no_fault();
    _ = try bench.terminal(.sent, true);
    try launched_at(fake.last(.frame, 0) orelse return error.NotSent, wanted);
    try bench.finish();
}

/// RAIL's clock loses less than the drift bound. A call whose samples are all
/// interrupted continues on `hal.time`, ahead of RAIL's clock. The next one
/// waits for that clock and does not go back to it.
fn time_never_steps_back(comptime Driver: type) !void {
    const lost_us = 800;
    var bench: Bench(Driver) = undefined;
    try bench.start();
    const stop = fake.now();
    const then = bench.radio.now_us();
    fake.controls.clock_stopped = true;
    fake.run_for(lost_us);
    fake.controls.clock_stopped = false;
    fake.controls.preemption = .{ .at = .clock, .us = 100, .times = always };
    const ahead = bench.radio.now_us();
    fake.controls.preemption = null;
    if (ahead + 20 < then + fake.now() - stop) return error.WrongClock;
    fake.run_for(50);
    const held = bench.radio.now_us();
    if (held < ahead) return error.TimeWentBack;
    fake.run_for(2_000);
    const now = bench.radio.now_us();
    if (now < held) return error.TimeWentBack;
    const wanted = then + fake.now() - stop - lost_us;
    if (now + 20 < wanted or now > wanted + 20) return error.WrongClock;
    bench.collect();
    try bench.no_fault();
    try bench.finish();
}

/// Other interrupts lengthen the first samples of the two clocks. Without a
/// short one the driver has no time, and does not start.
fn interrupted_start(comptime Driver: type, times: u8) !void {
    fake.reset();
    fake.controls.preemption = .{ .at = .clock, .us = 100, .times = times };
    var driver: Driver = undefined;
    const started = if (driver.init()) |_| true else |err| if (err == error.HardwareFault) false else return err;
    if (started != (times != always)) return error.WrongStart;
    if (driver.ieee802154_radio().enable()) |_| {
        if (!started) return error.StillEnabled;
        try driver.ieee802154_radio().disable();
    } else |err| if (started or err != error.HardwareFault) return err;
    driver.deinit();
    try fake.check();
}

/// Another interrupt sits beside the reading that dates an arriving frame. The
/// ACK has the right CSL phase from a later reading, or is not sent.
fn interrupted_estimate(comptime Driver: type, times: u8) !void {
    const period = 1_000;
    var bench: Bench(Driver) = undefined;
    try bench.start();
    const sample = fake.now() + 50_000;
    try bench.radio.set_csl(.{ .period = period, .peer = .{ .short = child, .extended = @splat(9) } });
    try bench.radio.set_csl_sample_time(bench.radio_time(sample));
    fake.controls.preemption = .{ .at = .incoming, .us = if (times == always) 60 else 300, .times = times };
    const frame = bench.hear(secured_enhanced, 11, 1_000);
    bench.wait_all(frame.end() + 3_000);
    const received = try bench.delivered(frame.bytes);
    const ack = fake.last(.ack, 0);
    if (received.ack_sent != (ack != null)) return error.AckNotReported;
    if (ack) |sent| {
        if (times == always) return error.WrongAck;
        if (!sent.whole()) return error.AckCut;
        const place = std.mem.find(u8, sent.bytes(), &.{ 0x04, 0x0d }) orelse return error.NoCsl;
        const phase = std.mem.readInt(u16, sent.bytes()[place + 2 ..][0..2], .little);
        if (std.mem.readInt(u16, sent.bytes()[place + 4 ..][0..2], .little) != period) return error.WrongPhase;
        // From the first symbol of the ACK's MAC header.
        const wanted = (sample - (sent.start + 160 + 32)) % (period * 160);
        const found = @as(u64, phase) * 160;
        if (found + 110 < wanted or found > wanted + 110) return error.WrongPhase;
    } else {
        if (times != always) return error.NoAck;
        if (received.ack_security != null) return error.CounterLost;
    }
    try bench.finish();
}

const BlockUser = enum { live_rewrite, commitment, ack };

/// RADIOAES fails one block of a frame. Nothing unprotected goes out, there is
/// no ACK without a MIC, and only a counter that may have been on the air is
/// gone. The next frame is right.
fn failed_block(comptime Driver: type, user: BlockUser, after: u8) !void {
    var bench: Bench(Driver) = undefined;
    try bench.start();
    fake.controls.failing_block = after;
    if (user == .ack) {
        const frame = bench.hear(secured_enhanced, 11, 1_000);
        bench.wait_all(frame.end() + 2_000);
        const received = try bench.delivered(frame.bytes);
        if (received.ack_sent or fake.last(.ack, 0) != null) return error.WrongAck;
        if (received.ack_security != null) return error.CounterLost;
        bench.len = 0;
        const next = bench.hear(secured_enhanced, 11, 1_000);
        bench.wait_all(next.end() + 2_000);
        const answered = try bench.delivered(next.bytes);
        if (!answered.ack_sent) return error.NoAck;
        const spent = answered.ack_security orelse return error.CounterLost;
        if (spent.frame_counter != first_counter) return error.CounterLost;
        return bench.finish();
    }
    const live = user == .live_rewrite;
    var request: Radio.TxRequest = .{ .bytes = own_secret, .channel = 11, .csma_ca = live, .max_csma_backoffs = 0, .security = .assign_counter };
    try bench.radio.transmit(&request);
    bench.wait_all(fake.now() + 6_000);
    const failed = try bench.terminal(.failed, live);
    if (fake.last(.frame, 0)) |sent| {
        if (!live) return error.Sent;
        try cut_after_sfd(sent.start);
        if (std.mem.findScalar(u8, sent.bytes(), 0x33) != null) return error.PlaintextOnAir;
        if (try sent_counter(failed) != first_counter) return error.CounterLost;
    } else if (live) return error.NotSent else if (failed.sent_header != null) return error.CounterLost;
    bench.len = 0;
    try bench.radio.transmit(&request);
    bench.wait_all(fake.now() + 6_000);
    const sent = try bench.terminal(.sent, true);
    if (try sent_counter(sent) != @as(u32, first_counter) + @intFromBool(live)) return error.CounterLost;
    try bench.no_fault();
    try bench.finish();
}

fn sent_counter(done: *const Radio.TxDone) !u32 {
    const header = done.sent_header orelse return error.CounterLost;
    return std.mem.readInt(u32, header[10..14], .little);
}

fn cut_after_sfd(preamble: u64) !void {
    const sent = fake.last(.frame, 0) orelse return error.NotSent;
    const end = sent.end orelse return error.StillSending;
    if (!sent.cut or end > fake.now()) return error.StillSending;
    if (end < preamble + 160) return error.CutTooEarly;
}

// Each scenario against a script with the right outcome, and against scripts
// with the defect that it is there to find.

const Entry = struct { at: u64, event: Radio.Event };

const Script = struct {
    events: []const Entry = &.{},
    air: []const fake.Transmission = &.{},
    /// `disable` takes this long.
    disable_us: u64 = 0,
    /// The state is disabled and every call that can fail does so from here.
    dead_at: u64 = std.math.maxInt(u64),
    /// `now_us` stands still from here.
    clock_ends: u64 = std.math.maxInt(u64),
    /// The radio's time at a time of the simulation, instead of RAIL's clock.
    clock: ?*const fn (u64) u64 = null,
    /// `init` fails.
    no_start: bool = false,
    /// Calls RAIL at this time without the mask.
    break_rule: bool = false,
};

/// Plays a script. It has no radio and decides nothing.
const StandIn = struct {
    var script: Script = .{};

    next: usize,

    pub fn init(self: *StandIn) !void {
        self.next = 0;
        for (script.air) |sent| fake.note_transmission(sent);
        if (script.break_rule) _ = fake.calls.tx_fifo_space();
        if (script.no_start) return error.HardwareFault;
    }

    pub fn deinit(_: *StandIn) void {}

    pub fn ieee802154_radio(self: *StandIn) Radio {
        return .{ .ptr = self, .vtable = &vtable };
    }

    fn poll(context: *anyopaque, _: Radio.PollMode) ?Radio.Event {
        const self: *StandIn = @ptrCast(@alignCast(context));
        if (self.next == script.events.len or script.events[self.next].at > fake.now()) return null;
        defer self.next += 1;
        return script.events[self.next].event;
    }

    fn now_us(_: *anyopaque) u64 {
        if (script.clock) |clock| return clock(fake.now());
        return fake.rail_time(@min(fake.now(), script.clock_ends));
    }

    fn state(_: *anyopaque) Radio.State {
        return if (fake.now() >= script.dead_at) .disabled else .receive;
    }

    fn run() Radio.Error!void {
        if (fake.now() >= script.dead_at) return error.HardwareFault;
    }

    fn enable(_: *anyopaque) Radio.Error!void {
        return run();
    }

    fn disable(_: *anyopaque) Radio.Error!void {
        fake.run_for(script.disable_us);
    }

    fn capabilities(_: *anyopaque) Radio.Capabilities {
        return .{ .receive_after_transmit = true, .transmit_security = true };
    }

    fn transmit(_: *anyopaque, _: *const Radio.TxRequest) Radio.Error!void {
        return run();
    }

    fn receive(_: *anyopaque, _: u8) Radio.Error!void {
        return run();
    }

    fn energy_scan(_: *anyopaque, _: u8, _: u32) Radio.Error!void {
        return run();
    }

    fn cca(_: *anyopaque) Radio.Error!void {
        return run();
    }

    fn set_number(_: *anyopaque, _: u16) void {}
    fn set_extended_address(_: *anyopaque, _: [8]u8) void {}
    fn set_mac_keys(_: *anyopaque, _: *const Radio.MacKeys) Radio.Error!void {}
    fn set_rx_on_when_idle(_: *anyopaque, _: bool) Radio.Error!void {}
    fn set_src_match_enabled(_: *anyopaque, _: bool) void {}
    fn add_src_match(_: *anyopaque, _: Radio.Address) Radio.Error!void {}
    fn set_csl(_: *anyopaque, _: ?Radio.Csl) Radio.Error!void {}
    fn set_csl_sample_time(_: *anyopaque, _: u64) void {}

    /// The scenarios use nothing else.
    const vtable: Radio.VTable = .{
        .capabilities = capabilities,
        .now_us = now_us,
        .state = state,
        .receive_sensitivity = undefined,
        .enable = enable,
        .disable = disable,
        .sleep = undefined,
        .receive = receive,
        .transmit = transmit,
        .energy_scan = energy_scan,
        .cca = cca,
        .rssi = undefined,
        .poll = poll,
        .fault_pending = undefined,
        .set_notify = undefined,
        .set_pan_id = set_number,
        .set_short_address = set_number,
        .set_extended_address = set_extended_address,
        .set_pan_coordinator = undefined,
        .set_promiscuous = undefined,
        .get_promiscuous = undefined,
        .set_rx_on_when_idle = set_rx_on_when_idle,
        .set_tx_power = undefined,
        .get_tx_power = undefined,
        .set_cca_threshold = undefined,
        .get_cca_threshold = undefined,
        .set_src_match_enabled = set_src_match_enabled,
        .add_src_match = add_src_match,
        .set_mac_keys = set_mac_keys,
        .set_csl = set_csl,
        .set_csl_sample_time = set_csl_sample_time,
    };
};

/// The first SFD of every scenario, as the stand-in's calls take no time.
const first_sfd = fake.start_us + 1_000;
/// The end of `long_unicast` there.
const long_end = first_sfd + 32 * (3 + long_unicast.len);

fn good(scenario: anytype, args: anytype, script: Script) !void {
    StandIn.script = script;
    try @call(.auto, scenario, .{StandIn} ++ args);
}

fn bad(wanted: anyerror, scenario: anytype, args: anytype, script: Script) !void {
    try std.testing.expectError(wanted, good(scenario, args, script));
}

fn rx(bytes: []const u8, channel: u8, ack: enum { none, sent, pending }) Radio.Event {
    return .{ .rx = .{
        .bytes = bytes,
        .fcs = @splat(0),
        .channel = channel,
        .rssi = -40,
        .lqi = 200,
        .timestamp_us = null,
        .ack_sent = ack != .none,
        .acked_with_frame_pending = ack == .pending,
    } };
}

fn tx_done(status: Radio.TxStatus) Radio.Event {
    return .{ .tx_done = .{ .status = status, .timestamp_us = null } };
}

const tx_started: Radio.Event = .{ .tx_started = .{ .timestamp_us = null, .attempt = 1 } };
const rx_aborted: Radio.Event = .{ .rx_error = .aborted };

fn on_air(kind: @FieldType(fake.Transmission, "kind"), start: u64, end: ?u64, cut: bool) fake.Transmission {
    return .{ .kind = kind, .channel = 11, .start = start, .end = end, .cut = cut, .len = 3 };
}

test "Pending on commands" {
    var ack = on_air(.ack, 0, 1, false);
    for (std.enums.values(Command)) |command| for ([_]bool{ false, true }) |matched| {
        const pending = matched and command != .association_request;
        const event = rx(command.bytes(), 11, if (pending) .pending else .sent);
        ack.buffer[0] = if (pending) 0x12 else 2;
        try good(legacy_pending, .{ command, matched }, .{ .air = &.{ack}, .events = &.{.{ .at = 7_000, .event = event }} });
        // Pending only for a visible poll, or for every command of the child.
        ack.buffer[0] ^= 0x10;
        const other = rx(command.bytes(), 11, if (pending) .sent else .pending);
        try bad(error.WrongPending, legacy_pending, .{ command, matched }, .{ .air = &.{ack}, .events = &.{.{ .at = 7_000, .event = other }} });
        ack.buffer[0] ^= 0x10;
        try bad(error.WrongPendingReport, legacy_pending, .{ command, matched }, .{ .air = &.{ack}, .events = &.{.{ .at = 7_000, .event = other }} });
    };
}

test "a PAN ID changes during a frame" {
    for ([_]bool{ false, true }) |in_turnaround| {
        // The frame ends about here, and the next one is over by `later`.
        const early = long_end + 500;
        const later = long_end + 2_000 + 1_000 + 2_144 + 100;
        const ack = on_air(.ack, long_end + 190, long_end + 542, false);
        const next: Entry = .{ .at = later, .event = rx(broadcast_new_pan, 11, .none) };

        try good(pan_change, .{ .before_destination, in_turnaround }, .{ .events = &.{ .{ .at = early, .event = rx(broadcast_new_pan, 11, .none) }, next } });
        try bad(error.NotDelivered, pan_change, .{ .before_destination, in_turnaround }, .{ .events = &.{next} });

        for ([_]PanChange{ .after_destination, .broadcast_to_old, .ack_decided }) |change|
            try good(pan_change, .{ change, in_turnaround }, .{ .events = &.{next} });
        try bad(error.WrongDelivery, pan_change, .{ .after_destination, in_turnaround }, .{ .events = &.{ .{ .at = early, .event = rx_aborted }, next } });
        try bad(error.WrongDelivery, pan_change, .{ .broadcast_to_old, in_turnaround }, .{ .events = &.{ .{ .at = early, .event = rx(broadcast, 11, .none) }, next } });
        // Acknowledged by the old settings and dropped by the new ones.
        try bad(error.WrongAck, pan_change, .{ .ack_decided, in_turnaround }, .{ .air = &.{ack}, .events = &.{next} });
        try bad(error.NotDelivered, pan_change, .{ .after_destination, in_turnaround }, .{});

        const same = rx(broadcast, 11, .none);
        const first = rx(long_unicast, 11, .sent);
        try good(pan_change, .{ .unchanged, in_turnaround }, .{ .air = &.{ack}, .events = &.{ .{ .at = early, .event = first }, .{ .at = later, .event = same } } });
        // The ACK was withdrawn for nothing.
        try bad(error.AckNotReported, pan_change, .{ .unchanged, in_turnaround }, .{ .events = &.{ .{ .at = early, .event = rx(long_unicast, 11, .none) }, .{ .at = later, .event = same } } });
        try good(pan_change, .{ .ended, in_turnaround }, .{ .air = &.{ack}, .events = &.{ .{ .at = early, .event = first }, next } });
        try bad(error.NotDelivered, pan_change, .{ .ended, in_turnaround }, .{ .air = &.{ack}, .events = &.{next} });
        for ([_]PanChange{ .broadcast_ended, .broadcast_just_ended }) |change| {
            try good(pan_change, .{ change, in_turnaround }, .{ .events = &.{ .{ .at = early, .event = same }, next } });
            // A frame that is over is judged by the new value.
            try bad(error.NotDelivered, pan_change, .{ change, in_turnaround }, .{ .events = &.{next} });
        }
    }
}

test "a missed launch on another channel" {
    const ack = on_air(.ack, long_end + 190, long_end + 542, false);
    const next: Entry = .{ .at = long_end + 3_000, .event = rx(broadcast, 12, .none) };
    const missed = tx_done(.missed);
    const aborts: Script = .{ .events = &.{ .{ .at = long_end - 300, .event = rx_aborted }, .{ .at = long_end - 300, .event = missed }, next } };
    const cancelled: Script = .{ .events = &.{ .{ .at = long_end + 30, .event = rx(long_unicast, 11, .none) }, .{ .at = long_end + 30, .event = missed }, next } };
    const acked_at = long_end + 560;
    const acked: Script = .{ .air = &.{ack}, .events = &.{ .{ .at = acked_at, .event = rx(long_unicast, 11, .sent) }, .{ .at = acked_at, .event = missed }, next } };
    var cut = acked;
    cut.air = &.{on_air(.ack, long_end + 190, long_end + 200, true)};
    var hidden = acked;
    hidden.events = &.{ .{ .at = acked_at, .event = rx(long_unicast, 11, .none) }, .{ .at = acked_at, .event = missed }, next };
    for ([_]bool{ false, true }) |in_turnaround| {
        try good(missed_launch_retunes, .{ 400, in_turnaround }, aborts);
        try good(missed_launch_retunes, .{ 90, in_turnaround }, aborts);
        try good(missed_launch_retunes, .{ 90, in_turnaround }, cancelled);
        try good(missed_launch_retunes, .{ 30, in_turnaround }, cancelled);
        try good(missed_launch_retunes, .{ -250, in_turnaround }, acked);
        // The driver waits for an ACK that it could have cancelled.
        try bad(error.AckNotCancelled, missed_launch_retunes, .{ 90, in_turnaround }, acked);
        try bad(error.AckCut, missed_launch_retunes, .{ -250, in_turnaround }, cut);
        try bad(error.WrongAck, missed_launch_retunes, .{ -250, in_turnaround }, hidden);
        // RAIL does not abort a frame so close to its end.
        try bad(error.NotDelivered, missed_launch_retunes, .{ 30, in_turnaround }, aborts);
        // The terminal is out, and the receiver still waits for the frame on the old channel.
        try bad(error.NoRxError, missed_launch_retunes, .{ 400, in_turnaround }, .{ .events = &.{
            .{ .at = long_end - 390, .event = missed },
            .{ .at = acked_at, .event = rx(long_unicast, 11, .sent) },
        } });
        // Not on the new channel in time.
        try bad(error.NotDelivered, missed_launch_retunes, .{ 400, in_turnaround }, .{ .events = aborts.events[0..2] });
    }
    // At the end of the frame it depends on RAIL.
    try good(missed_launch_retunes, .{ 30, false }, acked);
    try bad(error.AckNotCancelled, missed_launch_retunes, .{ 30, true }, acked);
}

test "what an assertion leaves" {
    const fault: Radio.Event = .{ .fault = .{ .reason = .radio_reset } };
    const at = 13_000;
    const dead = 6_000;
    const ack = on_air(.ack, 8_000, 8_500, false);
    const frame = on_air(.frame, 5_700, 8_000, false);
    var secured = rx(secured_enhanced, 11, .none);
    try good(assertion, .{.reception_latched}, .{ .dead_at = dead, .air = &.{ack}, .events = &.{ .{ .at = at, .event = fault }, .{ .at = at, .event = rx_aborted } } });
    // The frame disappears without a trace.
    try bad(error.NoRxError, assertion, .{.reception_latched}, .{ .dead_at = dead, .air = &.{ack}, .events = &.{.{ .at = at, .event = fault }} });
    // A late order, and a handle that works on.
    try bad(error.FaultNotFirst, assertion, .{.reception_latched}, .{ .dead_at = dead, .air = &.{ack}, .events = &.{ .{ .at = at, .event = rx_aborted }, .{ .at = at, .event = fault } } });
    try bad(error.StillEnabled, assertion, .{.reception_latched}, .{ .air = &.{ack}, .events = &.{ .{ .at = at, .event = fault }, .{ .at = at, .event = rx_aborted } } });

    try bad(error.CounterLost, assertion, .{.acking}, .{ .dead_at = dead, .events = &.{ .{ .at = at, .event = fault }, .{ .at = at, .event = secured } } });
    secured.rx.ack_security = .{ .frame_counter = first_counter, .key_index = key_index };
    try good(assertion, .{.acking}, .{ .dead_at = dead, .events = &.{ .{ .at = at, .event = fault }, .{ .at = at, .event = secured } } });

    var failed = tx_done(.failed);
    try bad(error.CounterLost, assertion, .{.before_start}, .{ .dead_at = dead, .events = &.{ .{ .at = at, .event = fault }, .{ .at = at, .event = tx_started }, .{ .at = at, .event = failed } } });
    failed.tx_done.sent_header = own_secured[0..10] ++ [_]u8{ first_counter, 0, 0, 0, key_index };
    try good(assertion, .{.before_start}, .{ .dead_at = dead, .events = &.{ .{ .at = at, .event = fault }, .{ .at = at, .event = tx_started }, .{ .at = at, .event = failed } } });

    for ([_]Assertion{ .before_sfd, .after_sfd }) |moment| {
        const with: Script = .{ .dead_at = dead, .air = &.{frame}, .events = &.{ .{ .at = at, .event = fault }, .{ .at = at, .event = tx_started }, .{ .at = at, .event = tx_done(.failed) } } };
        const without: Script = .{ .dead_at = dead, .air = &.{frame}, .events = &.{ .{ .at = at, .event = fault }, .{ .at = at, .event = tx_done(.failed) } } };
        try good(assertion, .{moment}, with);
        // A start that is forgotten.
        try bad(error.WrongStart, assertion, .{moment}, without);
    }

    // What was still latched is not known. Its counter is.
    var latched: Script = .{ .dead_at = dead, .air = &.{ack}, .events = &.{ .{ .at = at, .event = fault }, .{ .at = at, .event = secured } } };
    try good(assertion, .{.ack_latched}, latched);
    // The time stands still, or RAIL is called for it.
    var broken = latched;
    broken.clock_ends = dead;
    try bad(error.WrongClock, assertion, .{.ack_latched}, broken);
    broken = latched;
    broken.break_rule = true;
    try bad(error.RuleBroken, assertion, .{.ack_latched}, broken);
    secured.rx.ack_sent = true;
    latched.events = &.{ .{ .at = at, .event = fault }, .{ .at = at, .event = secured } };
    try bad(error.WrongAck, assertion, .{.ack_latched}, latched);
    secured.rx.ack_sent = false;
    secured.rx.ack_security = null;
    latched.events = &.{ .{ .at = at, .event = fault }, .{ .at = at, .event = secured } };
    try bad(error.CounterLost, assertion, .{.ack_latched}, latched);

    var started: Script = .{ .dead_at = dead, .air = &.{frame}, .events = &.{ .{ .at = at, .event = fault }, .{ .at = at, .event = tx_started }, .{ .at = at, .event = failed } } };
    try good(assertion, .{.start_latched}, started);
    started.events = &.{ .{ .at = at, .event = fault }, .{ .at = at, .event = failed } };
    try bad(error.WrongStart, assertion, .{.start_latched}, started);
    started.events = &.{ .{ .at = at, .event = fault }, .{ .at = at, .event = tx_started }, .{ .at = at, .event = tx_done(.failed) } };
    try bad(error.CounterLost, assertion, .{.start_latched}, started);
}

test "a watchdog beside a latched event" {
    const at = first_sfd + watchdog_over_us;
    const fault: Entry = .{ .at = at, .event = .{ .fault = .{ .reason = .radio_timeout } } };
    const cut_off: Entry = .{ .at = at, .event = rx_aborted };
    const arrived: Entry = .{ .at = at, .event = rx(longest_quiet, 11, .none) };
    const sent: Entry = .{ .at = at, .event = rx(long_unicast, 11, .sent) };
    const unsent: Entry = .{ .at = at, .event = rx(long_unicast, 11, .none) };
    for ([_]Evidence{ .held, .held_twice }) |evidence| {
        try good(watchdog, .{ .arriving, evidence }, .{ .events = &.{arrived} });
        // The watchdog gives up while the event is still held back.
        try bad(error.FalseFault, watchdog, .{ .arriving, evidence }, .{ .events = &.{ fault, arrived } });
        try good(watchdog, .{ .acking, evidence }, .{ .events = &.{sent} });
        // A sent ACK is reported as unsent.
        try bad(error.WrongAck, watchdog, .{ .acking, evidence }, .{ .events = &.{unsent} });
    }
    try good(watchdog, .{ .arriving, .held_too_long }, .{ .events = &.{ fault, arrived } });
    // The watchdog waits without end, or the fault drops a frame that is latched.
    try bad(error.NoFault, watchdog, .{ .arriving, .held_too_long }, .{ .events = &.{arrived} });
    try bad(error.NotDelivered, watchdog, .{ .arriving, .held_too_long }, .{ .events = &.{ fault, cut_off } });
    try good(watchdog, .{ .acking, .held_too_long }, .{ .events = &.{ fault, sent } });
    // The watchdog settles the ACK although its completion is still latched.
    try bad(error.NoFault, watchdog, .{ .acking, .held_too_long }, .{ .events = &.{unsent} });
    try bad(error.WrongAck, watchdog, .{ .acking, .held_too_long }, .{ .events = &.{ fault, unsent } });
    try good(watchdog, .{ .arriving, .lost }, .{ .events = &.{ fault, arrived } });
    try bad(error.NotDelivered, watchdog, .{ .arriving, .lost }, .{ .events = &.{ fault, cut_off } });
    try bad(error.NoFault, watchdog, .{ .arriving, .lost }, .{});
    try good(watchdog, .{ .acking, .lost }, .{ .events = &.{unsent} });
    try bad(error.WrongAck, watchdog, .{ .acking, .lost }, .{ .events = &.{sent} });
}

test "a timed launch commits around the end of a frame" {
    for ([_]bool{ false, true }) |in_turnaround| for (launch_margins) |left| {
        const wanted: u64 = @intCast(@as(i64, long_end) - left + commit_us);
        const ack = on_air(.ack, long_end + 190, long_end + 542, false);
        const launch = on_air(.frame, wanted - 160 + 2, wanted + 2_200, false);
        const missed: Entry = .{ .at = long_end + 560, .event = tx_done(.missed) };
        const started: Entry = .{ .at = wanted + 2_200, .event = tx_started };
        const sent: Entry = .{ .at = wanted + 2_200, .event = tx_done(.sent) };
        const acked = rx(long_unicast, 11, .sent);
        const unacked = rx(long_unicast, 11, .none);
        const args = .{ left, in_turnaround };

        const waits: Script = .{ .air = &.{ack}, .events = &.{ .{ .at = long_end + 560, .event = acked }, missed } };
        const cancels: Script = .{ .air = &.{launch}, .events = &.{ .{ .at = long_end + 30, .event = unacked }, started, sent } };
        const aborts: Script = .{ .air = &.{launch}, .events = &.{ .{ .at = long_end, .event = rx_aborted }, started, sent } };
        if (left > 44) try good(launch_meets_frame, args, aborts) else try bad(error.NotDelivered, launch_meets_frame, args, aborts);
        if (left < 160) try good(launch_meets_frame, args, cancels) else try bad(error.WrongDelivery, launch_meets_frame, args, cancels);
        // The driver waits for an ACK that it could have cancelled.
        const cancellable = left >= least_cancellable(in_turnaround);
        if (cancellable) try bad(error.LaunchLost, launch_meets_frame, args, waits) else try good(launch_meets_frame, args, waits);
        // The ACK is cancelled, and the launch is missed all the same.
        try bad(if (cancellable) error.LaunchLost else error.WrongAck, launch_meets_frame, args, .{ .events = &.{ .{ .at = long_end + 30, .event = unacked }, missed } });
        // The abort comes when the ACK is on the air.
        try bad(error.AckCut, launch_meets_frame, args, .{ .air = &.{on_air(.ack, long_end + 190, long_end + 210, true)}, .events = &.{ .{ .at = long_end + 220, .event = unacked }, missed } });
        var late = aborts;
        late.air = &.{on_air(.frame, wanted - 160 + 5, wanted + 2_200, false)};
        try bad(error.LaunchOffTime, launch_meets_frame, args, late);
        // A cancelled ACK is reported as sent.
        var wrong = cancels;
        wrong.events = &.{ .{ .at = long_end + 30, .event = acked }, started, sent };
        if (left < 160) try bad(error.WrongAck, launch_meets_frame, args, wrong);
    };
}

test "another interrupt during a commitment" {
    const wanted = long_end - 200 + commit_us;
    const ack = on_air(.ack, long_end + 190, long_end + 542, false);
    const cut = on_air(.ack, long_end + 190, long_end + 230, true);
    const launch = on_air(.frame, wanted - 160 + 2, wanted + 2_200, false);
    const missed: Entry = .{ .at = long_end + 560, .event = tx_done(.missed) };
    const acked: Entry = .{ .at = long_end + 560, .event = rx(long_unicast, 11, .sent) };
    const unacked: Entry = .{ .at = long_end + 300, .event = rx(long_unicast, 11, .none) };
    const started: Entry = .{ .at = wanted + 2_200, .event = tx_started };
    const sent: Entry = .{ .at = wanted + 2_200, .event = tx_done(.sent) };
    for ([_]bool{ false, true }) |in_turnaround| {
        try good(interrupted_commitment, .{ .before_cancel, in_turnaround }, .{ .air = &.{ack}, .events = &.{ acked, missed } });
        try good(interrupted_commitment, .{ .before_abort, in_turnaround }, .{ .events = &.{ unacked, missed } });
        try good(interrupted_commitment, .{ .before_abort, in_turnaround }, .{ .air = &.{launch}, .events = &.{ unacked, started, sent } });
        // The margin to the end of the frame was checked, and then the abort came too late.
        for (std.enums.values(Gap)) |gap|
            try bad(error.AckCut, interrupted_commitment, .{ gap, in_turnaround }, .{ .air = &.{cut}, .events = &.{ unacked, missed } });
        // The ACK that the cancel did not stop is not reported.
        try bad(error.WrongAck, interrupted_commitment, .{ .before_cancel, in_turnaround }, .{ .air = &.{ack}, .events = &.{ unacked, missed } });
        // The launch disappears with the refused cancel.
        try bad(error.NoTerminal, interrupted_commitment, .{ .before_cancel, in_turnaround }, .{ .air = &.{ack}, .events = &.{acked} });
    }
}

test "another interrupt between the readings of the two clocks" {
    const preamble = 5_700;
    const end = preamble + 4_256;
    const events: []const Entry = &.{
        .{ .at = preamble + 100, .event = .{ .fault = .{ .reason = .clock_stalled } } },
        .{ .at = end, .event = tx_started },
        .{ .at = end, .event = tx_done(.sent) },
    };
    const right: Script = .{ .air = &.{on_air(.frame, preamble, end, false)}, .events = events[1..] };
    for (std.enums.values(ClockReader)) |reader| for ([_]u8{ 1, always }) |times| {
        const args = .{ reader, times };
        try good(interrupted_clock_reading, args, right);
        // The skew of one sample is taken for drift.
        var false_alarm = right;
        false_alarm.events = events;
        try bad(error.FalseFault, interrupted_clock_reading, args, false_alarm);
        var stops = right;
        stops.air = &.{on_air(.frame, preamble, preamble + 200, true)};
        try bad(error.FrameCut, interrupted_clock_reading, args, stops);
    };
}

test "RAIL's clock stops during our frame" {
    const preamble = 5_700;
    const cut = on_air(.frame, preamble, preamble + 200, true);
    const at = preamble + 200;
    const events: []const Entry = &.{ .{ .at = at, .event = tx_started }, .{ .at = at, .event = tx_done(.aborted) } };
    try good(disable_without_clock, .{}, .{ .disable_us = 400, .air = &.{cut}, .events = events });
    // The wait has no end of its own, or there is none.
    try bad(error.DisableTooSlow, disable_without_clock, .{}, .{ .disable_us = 5_000, .air = &.{cut}, .events = events });
    try bad(error.CutTooEarly, disable_without_clock, .{}, .{ .disable_us = 400, .air = &.{on_air(.frame, preamble, preamble + 100, true)}, .events = events });

    const found = preamble + 1_300;
    const settled: []const Entry = &.{
        .{ .at = found, .event = .{ .fault = .{ .reason = .clock_stalled } } },
        .{ .at = found, .event = tx_started },
        .{ .at = found, .event = tx_done(.failed) },
    };
    const right: Script = .{ .air = &.{on_air(.frame, preamble, found, true)}, .events = settled };
    for (std.enums.values(ClockReader)) |reader| {
        try good(clock_fault_during_transmit, .{reader}, right);
        // The time stands still with RAIL's clock.
        var stands = right;
        stands.clock_ends = preamble + 40;
        try bad(error.WrongClock, clock_fault_during_transmit, .{reader}, stands);
        var silent = right;
        silent.events = settled[1..];
        try bad(error.NoFault, clock_fault_during_transmit, .{reader}, silent);
        // The call does not look at the clock, and the frame goes on.
        var blind = right;
        blind.air = &.{on_air(.frame, preamble, preamble + 4_256, false)};
        try bad(error.StillSending, clock_fault_during_transmit, .{reader}, blind);
    }
}

test "RAIL's clock has stopped before an admission" {
    const at = fake.start_us + 2_500;
    const right: Script = .{ .dead_at = at, .events = &.{.{ .at = at, .event = .{ .fault = .{ .reason = .clock_stalled } } }} };
    for (std.enums.values(Admission)) |admission| {
        try good(clock_fault_at_admission, .{admission}, right);
        // The call does not look at the clock, and leaves the fault to `poll`.
        var blind = right;
        blind.dead_at = std.math.maxInt(u64);
        try bad(error.Admitted, clock_fault_at_admission, .{admission}, blind);
        var stands = right;
        stands.clock_ends = at - 2_000;
        try bad(error.WrongClock, clock_fault_at_admission, .{admission}, stands);
        var silent = right;
        silent.events = &.{};
        try bad(error.NoFault, clock_fault_at_admission, .{admission}, silent);
        var both = right;
        both.events = &.{ right.events[0], .{ .at = at, .event = tx_done(.failed) } };
        try bad(error.WrongResult, clock_fault_at_admission, .{admission}, both);
    }
}

test "hal.time stands still" {
    const at = fake.start_us + 500 + 1_000_000;
    const sfd = at + 1_000;
    const end = sfd + 32 * (3 + long_unicast.len);
    // The scenario looks every 10 us.
    const wanted = at + (end + 2_000 - at + 9) / 10 * 10 + 3_000;
    const fault: Entry = .{ .at = at, .event = .{ .fault = .{ .reason = .clock_stalled } } };
    var received: Entry = .{ .at = end + 600, .event = rx(long_unicast, 11, .sent) };
    received.event.rx.timestamp_us = fake.rail_time(sfd);
    const started: Entry = .{ .at = wanted + 2_200, .event = tx_started };
    const sent: Entry = .{ .at = wanted + 2_200, .event = tx_done(.sent) };
    const right: Script = .{ .air = &.{on_air(.frame, wanted - 160 + 2, wanted + 2_200, false)}, .events = &.{ fault, received, started, sent } };
    try good(clock_recovers, .{}, right);
    // The fault comes again with every call.
    var again = right;
    again.events = &.{ fault, received, started, .{ .at = wanted + 2_200, .event = fault.event }, sent };
    try bad(error.FalseFault, clock_recovers, .{}, again);
    var dead = right;
    dead.dead_at = at;
    try bad(error.NotRecovered, clock_recovers, .{}, dead);
    var back = right;
    back.clock = struct {
        fn clock(now: u64) u64 {
            return if (now < at) now else now - 1_000_100;
        }
    }.clock;
    try bad(error.TimeWentBack, clock_recovers, .{}, back);
    // The timestamps are on the time from before.
    var stale = right;
    var old = received;
    old.event.rx.timestamp_us.? -= 1_000_000;
    stale.events = &.{ fault, old, started, sent };
    try bad(error.WrongTimestamp, clock_recovers, .{}, stale);
}

test "the time waits for RAIL's clock" {
    const Clock = struct {
        fn time(now: u64, lost: u64) u64 {
            return fake.rail_time(now) - lost;
        }
        fn right(now: u64) u64 {
            const at = fake.start_us + 800;
            return if (now <= at) time(now, 0) else @max(time(at, 0), time(now, 800));
        }
        fn steps(now: u64) u64 {
            return time(now, if (now <= fake.start_us + 800) 0 else 800);
        }
        fn ahead(now: u64) u64 {
            return time(now, 0);
        }
        fn behind(now: u64) u64 {
            return time(now, if (now < fake.start_us + 800) 0 else 800);
        }
    };
    try good(time_never_steps_back, .{}, .{ .clock = Clock.right });
    try bad(error.TimeWentBack, time_never_steps_back, .{}, .{ .clock = Clock.steps });
    try bad(error.WrongClock, time_never_steps_back, .{}, .{ .clock = Clock.ahead });
    try bad(error.WrongClock, time_never_steps_back, .{}, .{ .clock = Clock.behind });
}

test "the first sample of the clocks is interrupted" {
    try good(interrupted_start, .{2}, .{});
    try good(interrupted_start, .{always}, .{ .no_start = true, .dead_at = 0 });
    try bad(error.WrongStart, interrupted_start, .{2}, .{ .no_start = true, .dead_at = 0 });
    // The skew of a long sample becomes the driver's time.
    try bad(error.WrongStart, interrupted_start, .{always}, .{});
    try bad(error.StillEnabled, interrupted_start, .{always}, .{ .no_start = true });
}

test "an interrupted estimate of an arriving frame" {
    const start = first_sfd + 32 * (3 + secured_enhanced.len) + 190;
    const phase = (fake.start_us + 50_000 - (start + 192)) / 160;
    var ack = on_air(.ack, start, start + 600, false);
    ack.buffer[3..9].* = .{ 0x04, 0x0d, phase & 0xff, phase >> 8, 1_000 & 0xff, 1_000 >> 8 };
    ack.len = 9;
    const acked: Script = .{ .air = &.{ack}, .events = &.{.{ .at = start + 620, .event = rx(secured_enhanced, 11, .sent) }} };
    const unacked: Script = .{ .events = &.{.{ .at = start, .event = rx(secured_enhanced, 11, .none) }} };
    try good(interrupted_estimate, .{1}, acked);
    try good(interrupted_estimate, .{always}, unacked);
    try bad(error.NoAck, interrupted_estimate, .{1}, unacked);
    // The estimate is wrong by the length of the other interrupt.
    try bad(error.WrongAck, interrupted_estimate, .{always}, acked);
    var wrong = ack;
    wrong.buffer[5] -= 2;
    var skewed = acked;
    skewed.air = &.{wrong};
    try bad(error.WrongPhase, interrupted_estimate, .{1}, skewed);
}

test "RADIOAES fails a block" {
    const first = fake.start_us + 4_000;
    const second = fake.start_us + 6_000 + 4_000;
    const start = fake.start_us + 700;
    const header = own_secured[0..10] ++ [_]u8{ first_counter, 0, 0, 0, key_index };
    var failed = tx_done(.failed);
    var sent = tx_done(.sent);
    sent.tx_done.sent_header = header;
    const committed: []const Entry = &.{ .{ .at = first, .event = failed }, .{ .at = second, .event = tx_started }, .{ .at = second, .event = sent } };
    failed.tx_done.sent_header = header;
    var next = sent;
    next.tx_done.sent_header = own_secured[0..10] ++ [_]u8{ first_counter + 1, 0, 0, 0, key_index };
    const rewritten: []const Entry = &.{
        .{ .at = first, .event = tx_started },
        .{ .at = first, .event = failed },
        .{ .at = second, .event = tx_started },
        .{ .at = second, .event = next },
    };
    const cut = on_air(.frame, start, start + 250, true);
    var shows = cut;
    shows.buffer[0] = 0x33;
    for ([_]u8{ 0, 2 }) |after| {
        try good(failed_block, .{ .live_rewrite, after }, .{ .air = &.{cut}, .events = rewritten });
        try bad(error.PlaintextOnAir, failed_block, .{ .live_rewrite, after }, .{ .air = &.{shows}, .events = rewritten });
        try bad(error.StillSending, failed_block, .{ .live_rewrite, after }, .{ .air = &.{on_air(.frame, start, first, false)}, .events = rewritten });
        // The counter is used twice.
        try bad(error.CounterLost, failed_block, .{ .live_rewrite, after }, .{ .air = &.{cut}, .events = rewritten[0..3] ++ [_]Entry{.{ .at = second, .event = sent }} });
        try good(failed_block, .{ .commitment, after }, .{ .events = committed });
        try bad(error.Sent, failed_block, .{ .commitment, after }, .{ .air = &.{cut}, .events = committed });
        // A counter that was not on the air is gone.
        try bad(error.CounterLost, failed_block, .{ .commitment, after }, .{ .events = committed[0..2] ++ [_]Entry{.{ .at = second, .event = next }} });
        var secured = rx(secured_enhanced, 11, .none);
        const unacked: Entry = .{ .at = first, .event = secured };
        secured = rx(secured_enhanced, 11, .sent);
        secured.rx.ack_security = .{ .frame_counter = first_counter, .key_index = key_index };
        const third = first + 3_500;
        const acked: Entry = .{ .at = third, .event = secured };
        try good(failed_block, .{ .ack, after }, .{ .events = &.{ unacked, acked } });
        // An ACK without a MIC.
        try bad(error.WrongAck, failed_block, .{ .ack, after }, .{ .air = &.{on_air(.ack, start, start + 600, false)}, .events = &.{ unacked, acked } });
        secured.rx.ack_security.?.frame_counter += 1;
        try bad(error.CounterLost, failed_block, .{ .ack, after }, .{ .events = &.{ unacked, .{ .at = third, .event = secured } } });
    }
}

test "a broken rule fails a scenario with the right outcome" {
    const script: Script = .{ .events = &.{.{ .at = first_sfd + watchdog_over_us, .event = rx(longest_quiet, 11, .none) }} };
    try good(watchdog, .{ .arriving, .held }, script);
    var broken = script;
    broken.break_rule = true;
    try bad(error.RuleBroken, watchdog, .{ .arriving, .held }, broken);
}

test "every scenario compiles for a driver" {
    _ = &struct {
        fn run() !void {
            return run_all(StandIn);
        }
    }.run;
}
