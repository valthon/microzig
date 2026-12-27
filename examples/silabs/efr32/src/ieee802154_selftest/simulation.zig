//! A trial on the host: the driver on the simulated radio of the port, behind the
//! same injections and with the same runner as on the board, and a model of the
//! peer's image. The simulated radio has one state, so one trial runs at a time.
//! Its clock is the one of the EFR32MG24.
const std = @import("std");
const simulated = @import("simulated_radio");
const drivers = @import("microzig").drivers;
const protocol = @import("protocol.zig");
const cases = @import("cases.zig");
const judge = @import("judge.zig");
const wrapping = @import("injection.zig");
const running = @import("runner.zig");

const fake = simulated.fake;
const mac = drivers.ieee802154;
const Cipher = protocol.HostCipher;
pub const Calls = simulated.rail_calls.Calls;
pub const Events = simulated.rail_calls.Events;
pub const Status = simulated.rail_calls.Status;
pub const Handlers = simulated.rail_calls.Handlers;
pub const Packet = simulated.rail_calls.Packet;
pub const Preamble = simulated.rail_calls.Preamble;
pub const TxOptions = simulated.rail_calls.TxOptions;
pub const RxOptions = simulated.rail_calls.RxOptions;
pub const DuringRx = simulated.rail_calls.DuringRx;
pub const IdleMode = simulated.rail_calls.IdleMode;
pub const max_psdu_len = simulated.rail_calls.max_psdu_len;

/// What the trial leaves for the judgement.
pub const Outcome = struct {
    local: judge.Local = .{},
    report: protocol.Report = .{},

    pub fn judged(self: *const Outcome, case: *const cases.Case) judge.Judgement {
        var session: judge.Session = .{};
        return judge.judge(case, &self.local, &self.report, &session);
    }
};

/// How the two boards differ from what the script says. The host tests set it.
pub const Boards = struct {
    /// Every time stamp of the peer is off by this.
    stamp_error_us: i32 = 0,
    /// The clock of the peer runs faster by this.
    skew_ppm: i32 = 0,
    /// Its frames come so much later than planned, which its time stamps show.
    ramp_us: i32 = 0,
    /// The runner makes its calls so late.
    late_us: u32 = 0,
};
pub var boards: Boards = .{};

/// `change` is applied to the calls into RAIL that the driver gets, so it can make
/// a wrong driver of a right one.
pub fn Bench(comptime change: fn (comptime Calls) Calls) type {
    return struct {
        const injection = wrapping.Wrapper(simulated.rail_calls, peer_calls, struct {
            pub const cycles_per_us = 1;

            pub fn cycles() u32 {
                return @truncate(fake.now());
            }
        });
        const Driver = simulated.ieee802154.Radio(drivers, change(injection.calls), true, .{ .rx_slots = cases.rx_slots });
        const host = struct {
            pub const Cipher = protocol.HostCipher;

            pub fn now() u64 {
                return peer_calls.time_us() +% clock_offset();
            }

            pub fn clock_offset() u64 {
                return Driver.chip.clock.offset;
            }
        };
        const Runner = running.Runner(injection, host);

        var driver: Driver = undefined;
        var runner: Runner = undefined;

        /// One trial after a reset of both boards.
        pub fn run(case: *const cases.Case, seed: u64, outcome: *Outcome) !void {
            try start(seed);
            try trial(case, outcome);
            driver.deinit() catch {};
        }

        /// Resets the boards. The backoffs follow from `seed`.
        pub fn start(seed: u64) !void {
            fake.reset();
            peer = .{};
            channel_access = .{ .random = .init(seed) };
            Driver.chip = .{};
            try driver.init();
            try running.set_up(driver.ieee802154_radio());
            try rest();
        }

        /// The next trial, as the image does it: settings, task, trial, and back to
        /// rest. Fails if the driver refuses any of that, or says something that
        /// belongs to no trial.
        pub fn trial(case: *const cases.Case, outcome: *Outcome) !void {
            const radio = driver.ieee802154_radio();
            try running.set_all(radio, &case.setup);
            const asked_at = fake.now();
            const origin = try send_task(&case.script);
            try peer.start(&case.script, fake.last(.frame, asked_at).?.start + Peer.shr_us);
            const impossible = driver.impossible_events;
            const late = later(case);
            runner.run(radio, &late, origin, &outcome.local);
            outcome.local.impossible_events = driver.impossible_events - impossible;
            outcome.report = peer.finish();
            try rest();
            const began = host.now();
            while (host.now() - began < 1_500) idler.wait();
            if (idler.stray) return error.StrayEvent;
        }

        /// The end of the SFD of the task as the driver gives it.
        fn send_task(script: *const protocol.Script) !u64 {
            var bytes: [protocol.max_frame_len]u8 = undefined;
            const message: protocol.Message = .{ .task = .{ .session = 1, .trial = 1, .script = script.* } };
            const len = message.encode(.dut, .peer, &bytes);
            const radio = driver.ieee802154_radio();
            try radio.transmit(&.{ .bytes = bytes[0..len], .channel = protocol.channel, .max_frame_retries = 0 });
            const began = host.now();
            while (host.now() - began < running.terminal_limit_us) switch (radio.poll() orelse continue) {
                .tx_done => |done| return if (done.status == .sent) done.timestamp_us orelse error.NoTime else error.TaskNotSent,
                .fault => return error.Fault,
                else => {},
            };
            return error.NoTerminal;
        }

        fn rest() !void {
            idler = .{};
            try running.rest(driver.ieee802154_radio(), &idler, host.now);
        }

        /// Between trials only a frame can come.
        const Idler = struct {
            stray: bool = false,

            pub fn wait(self: *Idler) void {
                switch (driver.ieee802154_radio().poll() orelse return) {
                    .tx_done, .fault => self.stray = true,
                    else => {},
                }
            }
        };
        var idler: Idler = .{};

        fn later(case: *const cases.Case) cases.Case {
            var result = case.*;
            for (&result.calls) |*maybe| if (maybe.*) |*call| {
                call.at += boards.late_us;
            };
            if (result.transmit) |*transmit| if (transmit.lead) |*lead| {
                lead.* -|= boards.late_us;
            } else {
                transmit.at += boards.late_us;
            };
            return result;
        }

        pub fn violation() ?[]const u8 {
            fake.check() catch return fake.violation();
            return null;
        }
    };
}

pub fn unchanged(comptime calls: Calls) Calls {
    return calls;
}

/// The peer goes on whenever somebody reads the time, and everybody who waits does.
const peer_calls: Calls = calls: {
    var table = fake.calls;
    table.time_us = time_us;
    table.rssi = rssi;
    table.start_csma_tx = ChannelAccess.start;
    // What the driver does to a transmit is done to the one of the simulated radio.
    for (.{ "calibrate", "idle", "start_rx", "set_tx_fifo", "start_scheduled_tx", "stop_tx" }) |name|
        @field(table, name) = ChannelAccess.after(name);
    break :calls table;
};

fn time_us() u64 {
    peer.step();
    channel_access.step();
    return fake.calls.time_us();
}

/// The simulated radio forgets a frame that it does not receive.
fn rssi() ?i8 {
    const level = fake.calls.rssi() orelse return null;
    const channel = fake.receiving_channel() orelse return level;
    return if (peer.is_on_air(channel, fake.now(), fake.now())) loud_dbm else level;
}

const loud_dbm = -45;

/// Backoffs in front of the assessments of the simulated radio, which has none and
/// does not see a frame that it has not received.
const ChannelAccess = struct {
    /// IEEE 802.15.4-2006 7.5.1.4.
    const unit_us = 320;
    /// An assessment of the simulated radio.
    const assessment_us = 330;

    const Waiting = struct {
        channel: u8,
        options: simulated.rail_calls.TxOptions,
        csma: simulated.rail_calls.Csma,
        exponent: u8,
        at: u64,
    };

    waiting: ?Waiting = null,
    random: std.Random.DefaultPrng = .init(0),

    fn start(channel: u8, options: simulated.rail_calls.TxOptions, csma: simulated.rail_calls.Csma) simulated.rail_calls.Status {
        const self = &channel_access;
        self.waiting = null;
        const now = fake.now();
        const clear = !peer.is_on_air(channel, now, now + assessment_us);
        if (csma.min_exponent == 0 and clear) return fake.calls.start_csma_tx(channel, options, csma);
        if (fake.receiving_channel() != channel) {
            const status = fake.calls.start_rx(channel);
            if (status != .ok) return status;
        }
        self.waiting = .{ .channel = channel, .options = options, .csma = csma, .exponent = csma.min_exponent, .at = now };
        self.back_off();
        return .ok;
    }

    fn back_off(self: *ChannelAccess) void {
        const waiting = &self.waiting.?;
        const slots = self.random.random().uintLessThan(u32, @as(u32, 1) << @intCast(waiting.exponent));
        waiting.at = fake.now() + unit_us * slots;
        waiting.exponent = @min(waiting.exponent + 1, waiting.csma.max_exponent);
    }

    fn step(self: *ChannelAccess) void {
        const waiting = if (self.waiting) |*waiting| waiting else return;
        const now = fake.now();
        if (now < waiting.at or fake.calls.is_masked()) return;
        // An assessment waits for an ACK of our own.
        if (self.is_answering()) return;
        const busy = peer.is_on_air(waiting.channel, now, now + assessment_us);
        if (busy and waiting.csma.tries > 1) {
            waiting.csma.tries -= 1;
            return self.back_off();
        }
        fake.calls.mask();
        self.hand_over();
        fake.calls.unmask();
        if (busy) fake.deliver(.{ .tx_channel_busy = true }, null);
    }

    fn is_answering(_: *const ChannelAccess) bool {
        fake.calls.mask();
        defer fake.calls.unmask();
        return fake.calls.radio_state().transmit;
    }

    fn hand_over(self: *ChannelAccess) void {
        const waiting = self.waiting orelse return;
        self.waiting = null;
        _ = fake.calls.start_csma_tx(waiting.channel, waiting.options, .{ .min_exponent = 0, .max_exponent = 0, .tries = 1 });
    }

    /// The call `name` on the simulated radio, once that has the transmit.
    fn after(comptime name: []const u8) @FieldType(Calls, name) {
        const call = @field(fake.calls, name);
        const signature = @typeInfo(@typeInfo(@TypeOf(call)).pointer.child).@"fn";
        const parameters = signature.param_types;
        const Answer = signature.return_type.?;
        return switch (parameters.len) {
            0 => struct {
                fn relay() Answer {
                    channel_access.hand_over();
                    return call();
                }
            }.relay,
            1 => struct {
                fn relay(a: parameters[0].?) Answer {
                    channel_access.hand_over();
                    return call(a);
                }
            }.relay,
            2 => struct {
                fn relay(a: parameters[0].?, b: parameters[1].?) Answer {
                    channel_access.hand_over();
                    return call(a, b);
                }
            }.relay,
            else => struct {
                fn relay(a: parameters[0].?, b: parameters[1].?, c: parameters[2].?, d: parameters[3].?) Answer {
                    channel_access.hand_over();
                    return call(a, b, c, d);
                }
            }.relay,
        };
    }
};

var channel_access: ChannelAccess = .{};

/// What the EFR32MG24 has sent.
pub const transmissions = fake.air;

pub var peer: Peer = .{};

/// The peer's image, examples/nordic/nrf5x/src/selftest/ieee802154_mg24_peer.zig.
const Peer = struct {
    /// From TXEN to the end of the SFD, and from the receiver's end to TXEN.
    const start_us = 181 + 22;
    const turn_us = start_us + 90;
    const turnaround_us = 192 + 160;
    const away_us = 1_200;
    /// The receiver needs so much of the preamble.
    const sync_us = 96;
    const receiver_start_us = 140;
    const shr_us = 160;

    const Span = struct { from: u64 = 0, to: u64 = 0 };
    const Kept = struct {
        bytes: [protocol.max_frame_len]u8,
        len: usize,
        at: u20,
        rssi: i8,
        fcs_ok: bool,
        answer: protocol.Answer = .none,
        ack_delay: u32 = 0,
        ack_check: u32 = 0,
    };

    script: ?*const protocol.Script = null,
    /// End of the SFD of the task, on the simulation's clock.
    origin: u64 = 0,
    skip: u4 = 0,
    counter: u32 = 1,
    sealed: [protocol.max_sends][protocol.max_frame_len]u8 = undefined,
    sealed_len: [protocol.max_sends]usize = undefined,
    acks: [protocol.Report.capacity][mac.frame.max_ack_frame_len]u8 = undefined,
    ack_count: usize = 0,
    next: usize = 0,
    channel: u8 = protocol.channel,
    away_until: ?u64 = null,
    /// The board does one thing at a time.
    busy_until: u64 = 0,
    /// The receiver was off in these.
    deaf: [16]Span = @splat(.{}),
    deaf_count: usize = 0,
    /// Transmissions that started before have been dealt with.
    heard_to: u64 = 0,
    kept: [protocol.Report.capacity]Kept = undefined,
    count: usize = 0,
    report: protocol.Report = .{},
    csl: ?struct { at: u64, phase: protocol.Csl } = null,
    ack_end: ?u64 = null,
    /// Its last transmissions, from the preamble on.
    air: [8]struct { span: Span = .{}, channel: u8 = 0 } = @splat(.{}),
    air_count: usize = 0,

    /// A counter goes on from one trial to the next.
    fn start(self: *Peer, script: *const protocol.Script, origin: u64) !void {
        self.* = .{ .origin = origin, .heard_to = origin, .skip = script.acknowledge.skip, .counter = self.counter };
        for (script.slice(), 0..) |*wanted, index| self.sealed_len[index] = try wanted.frame.seal(Cipher, &self.sealed[index]);
        self.script = script;
    }

    /// What `us` of its clock are on that of the simulation.
    fn simulated_us(us: u64) u64 {
        return @intCast(@as(i64, @intCast(us)) - drift(us));
    }

    fn drift(us: u64) i64 {
        return @divTrunc(@as(i64, @intCast(us)) * boards.skew_ppm, 1_000_000);
    }

    fn step(self: *Peer) void {
        const script = self.script orelse return;
        const now = fake.now();
        if (now < self.busy_until or now >= self.origin + simulated_us(script.window)) return;
        if (self.take(now)) return;
        if (self.next < script.count) if (self.due(script)) |at| if (now + turn_us >= at) {
            self.send(script, now, at);
            return;
        };
        if (self.away_until) |until| if (now >= until) {
            self.away_until = null;
            self.channel = protocol.channel;
            self.close(now, now + receiver_start_us);
        };
    }

    fn close(self: *Peer, from: u64, to: u64) void {
        self.deaf[self.deaf_count % self.deaf.len] = .{ .from = from, .to = to };
        self.deaf_count += 1;
    }

    fn due(self: *const Peer, script: *const protocol.Script) ?u64 {
        const wanted = &script.sends[self.next];
        const from, const after = switch (wanted.anchor) {
            .origin => .{ self.origin, 0 },
            .csl => .{ (self.csl orelse return null).at, self.csl.?.phase.delay_us() },
            .csl_missed => .{ (self.csl orelse return null).at, self.csl.?.phase.delay_us() + self.csl.?.phase.period_us() / 2 },
            .ack => .{ self.ack_end orelse return null, 0 },
        };
        return @intCast(@as(i64, @intCast(from + simulated_us(wanted.at + after))) + boards.ramp_us);
    }

    fn send(self: *Peer, script: *const protocol.Script, now: u64, at: u64) void {
        const index = self.next;
        self.next += 1;
        if (now + start_us >= at) return;
        const wanted = &script.sends[index];
        self.channel = if (wanted.on_other_channel) protocol.other_channel else protocol.channel;
        const frame: fake.PeerFrame = .{
            .bytes = self.sealed[index][0..self.sealed_len[index]],
            .channel = self.channel,
            .sfd_end = at,
            .fcs_ok = !wanted.spoil_fcs,
        };
        self.radiate(frame);
        self.report.sent[index] = .{ .at = self.stamp(at), .sent = true };
        self.busy_until = frame.end();
        self.close(now, frame.end() + receiver_start_us);
        self.away_until = if (wanted.on_other_channel) frame.end() + away_us else null;
    }

    fn radiate(self: *Peer, frame: fake.PeerFrame) void {
        fake.hear(frame);
        self.air[self.air_count % self.air.len] = .{ .span = .{ .from = frame.sfd_end - shr_us, .to = frame.end() }, .channel = frame.channel };
        self.air_count += 1;
    }

    /// Now, or as far as the script tells.
    fn is_on_air(self: *const Peer, channel: u8, from: u64, to: u64) bool {
        for (self.air) |sent| if (sent.channel == channel and sent.span.from <= to and from < sent.span.to) return true;
        const script = self.script orelse return false;
        if (self.next == script.count or script.sends[self.next].on_other_channel != (channel == protocol.other_channel)) return false;
        const next = self.due(script) orelse return false;
        return next -| shr_us <= to and from < next;
    }

    fn stamp(self: *const Peer, at: u64) u20 {
        const elapsed = at - self.origin;
        return @intCast(@as(i64, @intCast(elapsed)) + drift(elapsed) + boards.stamp_error_us);
    }

    fn listens(self: *const Peer, from: u64, to: u64) bool {
        for (self.deaf) |span| if (span.from < to and from < span.to) return false;
        return true;
    }

    /// One thing that the EFR32MG24 has sent, once it is over.
    fn take(self: *Peer, now: u64) bool {
        for (fake.air()) |*sent| {
            if (sent.start < self.heard_to) continue;
            const end = sent.end orelse return false;
            const sfd = sent.start + shr_us;
            // A cut frame still has the length that its PHR gives.
            const over = sfd + protocol.octet_us * (1 + @as(u64, sent.len) + protocol.fcs_len);
            if (now < @max(end, over)) return false;
            self.heard_to = sent.start + 1;
            if (end <= sfd + protocol.octet_us or sent.len < 3) continue;
            if (sent.channel != self.channel or !self.listens(sent.start + sync_us, over)) continue;
            self.hear(sent, sfd, over);
            return true;
        }
        return false;
    }

    fn hear(self: *Peer, sent: *const fake.Transmission, sfd: u64, end: u64) void {
        if (self.count == self.kept.len) {
            self.report.overflow = true;
            return;
        }
        const kept = &self.kept[self.count];
        self.count += 1;
        kept.* = .{
            .bytes = undefined,
            .len = sent.len,
            .at = self.stamp(sfd),
            .rssi = @intCast(@divTrunc(sent.power, 10) - 45),
            .fcs_ok = !sent.cut,
        };
        @memcpy(kept.bytes[0..sent.len], sent.bytes());
        if (sent.cut) {
            // Behind the cut the receiver finds noise.
            const whole = (sent.end.? - sfd) / protocol.octet_us - 1;
            for (kept.bytes[@min(whole, sent.len)..sent.len], 0..) |*octet, index| octet.* = @truncate(index * 73 + 41);
            return;
        }
        const bytes = kept.bytes[0..kept.len];
        self.acknowledge(kept, bytes, end);
        if (protocol.csl_of(bytes)) |phase| self.csl = .{ .at = sfd, .phase = phase };
    }

    fn acknowledge(self: *Peer, kept: *Kept, bytes: []const u8, end: u64) void {
        const header = mac.frame.parse(bytes) catch return;
        const how = self.script.?.acknowledge;
        kept.answer = protocol.Answer.of(&header, how, &self.skip);
        if (!kept.answer.is_sent()) return;
        const out = &self.acks[self.ack_count];
        const len = protocol.answer(Cipher, &header, how, self.counter, out) orelse {
            kept.answer = .failed;
            return;
        };
        self.ack_count += 1;
        self.counter += 1;
        var ack: fake.PeerFrame = .{
            .bytes = out[0..len],
            .channel = self.channel,
            .sfd_end = @max(end + turnaround_us, fake.now() + start_us),
        };
        if (how.disturb) {
            const bad: fake.PeerFrame = .{ .bytes = &.{0x01}, .channel = self.channel, .sfd_end = ack.sfd_end, .fcs_ok = false };
            self.radiate(bad);
            ack.sfd_end = bad.end() + shr_us;
        }
        self.radiate(ack);
        kept.ack_delay = @intCast(ack.sfd_end - end);
        kept.ack_check = protocol.ack_check(ack.bytes);
        self.ack_end = ack.end();
        self.busy_until = ack.end();
        self.close(end, ack.end() + receiver_start_us);
    }

    fn finish(self: *Peer) protocol.Report {
        const script = self.script.?;
        for (self.kept[0..self.count]) |*kept| {
            var seen = protocol.inspect(Cipher, script.slice(), kept.bytes[0..kept.len], kept.fcs_ok, kept.at, kept.rssi) orelse continue;
            seen.answer = kept.answer;
            seen.disturbed = script.acknowledge.disturb and kept.answer.is_sent();
            seen.ack_delay = protocol.Seen.delay(kept.ack_delay);
            if (kept.answer.is_sent()) seen.detail = kept.ack_check;
            self.report.note(seen);
        }
        self.script = null;
        return self.report;
    }
};
