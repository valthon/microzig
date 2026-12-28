//! Peer of the EFR32MG24 `ieee802154_selftest` image, for the XIAO nRF52840. The
//! EFR32MG24 leads: each trial starts with a task frame that has the script of this
//! board, frames to send at given times and how to acknowledge. This image runs the
//! script, notes everything that it hears with the hardware's time of each SFD, and
//! hands the notes over when asked. The script, the control frames and what is
//! noted are in examples/silabs/efr32/src/ieee802154_selftest/protocol.zig.
//!
//! It drives the RADIO without the driver of this port, because the trials need a
//! bad FCS, a wrong ACK or none, and frames at places where a driver would not send
//! them. The verdict is the EFR32MG24's, and is printed here as well. Start the
//! boards in any order. While a script runs, for some 60 ms at most, USB waits. Send
//! `uf2` and CR or LF to enter the UF2 bootloader.
const std = @import("std");
const microzig = @import("microzig");
const harness = @import("harness.zig");
const plan = @import("ieee802154_selftest_plan");
const protocol = plan.protocol;
const cases = plan.cases;
const mac = microzig.drivers.ieee802154;
const hal = microzig.hal;
const ppi = hal.ppi.Channel;
const radio = microzig.chip.peripherals.RADIO;

pub const panic = microzig.panic;
pub const init = harness.init;
pub const std_options = microzig.std_options(.{});

comptime {
    _ = microzig.export_startup();
}

const name = "ieee802154_mg24_peer";
const status_us = 5_000_000;
/// Low enough for boards some 20 cm apart.
const power_dbm: i8 = -8;

// The times of this board are those of the end of the SFD on air. The hardware
// takes others, which docs/design/ieee802154.md compares with the air ("Hardware
// facts").
/// ADDRESS of a transmit comes that long before the end of the SFD, as measured
/// against PHYEND, the last bit on air (PS v1.11 §6.20).
const tx_address_lead_us = 22;
/// END of a reception comes that long after the last bit (PS v1.11 §6.20.12,
/// Receive sequence, and the nRF52 delays of Nordic's 802.15.4 driver).
const rx_end_delay_us = 23;
/// Measured from TASKS_TXEN with the fast ramp-up to ADDRESS, and the rest.
const start_us = 181 + tx_address_lead_us;
const sync_us = 160;
/// The receiver closes that long before the end of the SFD of a frame to send.
const turn_us = start_us + 90;
const turnaround_us = 192;
/// A frame that a trial sends on the other channel has its ACK in this time.
const away_us = 1_200;
/// The EFR32MG24 listens again by then.
const reply_after_us = 1_000;

var peer: Peer = .{};

pub fn main() void {
    // The only way to fail is a wrong prescaler.
    clock.timer.apply(.{}) catch unreachable;
    clock.timer.clear();
    clock.timer.start();
    ppi.radio_address_timer0_capture1.enable();
    ppi.radio_end_timer0_capture2.enable();
    harness.serve_stream(&peer);
}

/// Microseconds on TIMER0, which also starts frames and takes the times of the
/// RADIO's events: ADDRESS in CC[1], and END in CC[2].
const clock = struct {
    const timer: hal.timer.Timer = .timer0;

    fn now() u32 {
        return timer.capture(3);
    }

    /// `a` is at or after `b`.
    fn reached(a: u32, b: u32) bool {
        return a -% b < 1 << 31;
    }

    /// End of the SFD of the frame that this board sends or has sent.
    fn sent_sfd() u32 {
        return captured(1) +% tx_address_lead_us;
    }

    /// End of the last frame that this board has received.
    fn received_end() u32 {
        return captured(2) -% rx_end_delay_us;
    }

    fn captured(comptime channel: u2) u32 {
        return microzig.chip.peripherals.TIMER0.CC[channel].read().CC;
    }
};

const Cipher = struct {
    key: [16]u8,

    pub fn encrypt(self: Cipher, output: *[16]u8, input: *const [16]u8) !void {
        output.* = try hal.ecb.encrypt_block(&self.key, input);
    }
};

/// The RADIO. PS v1.11 §6.20, IEEE 802.15.4 operation. EasyDMA reads and writes
/// RAM behind the compiler's back, so barriers stand around it.
const air = struct {
    const Packet = [1 + 127]u8;

    var channel: u8 = protocol.channel;

    fn setup() void {
        radio.POWER.write_raw(0);
        _ = radio.POWER.raw;
        radio.POWER.write_raw(1);
        radio.MODE.write(.{ .MODE = .Ieee802154_250Kbit });
        // The PHR counts the FCS, which EasyDMA leaves out.
        radio.PCNF0.write(.{ .LFLEN = 8, .PLEN = .@"32bitZero", .CRCINC = .Include });
        radio.PCNF1.write(.{ .MAXLEN = 127, .ENDIAN = .Little, .WHITEEN = .Disabled });
        radio.SFD.write(.{ .SFD = 0xa7 });
        radio.CRCCNF.write(.{ .LEN = .Two, .SKIPADDR = .Ieee802154 });
        radio.CRCPOLY.write(.{ .CRCPOLY = 0x11021 });
        radio.MODECNF0.write(.{ .RU = .Fast, .DTX = .Center });
        radio.TXPOWER.write_raw(@as(u8, @bitCast(power_dbm)));
        tune(channel);
    }

    fn tune(to: u8) void {
        channel = to;
        radio.FREQUENCY.write(.{ .FREQUENCY = @intCast(5 + (@as(u32, channel) - 11) * 5) });
    }

    /// Until a frame has ended. The RADIO has to be off.
    fn listen(packet: *Packet) void {
        radio.CRCINIT.write(.{ .CRCINIT = 0 });
        radio.PACKETPTR.write(.{ .PACKETPTR = @intFromPtr(packet) });
        radio.SHORTS.write(.{ .RXREADY_START = .Enabled, .END_DISABLE = .Enabled, .ADDRESS_RSSISTART = .Enabled });
        radio.EVENTS_ADDRESS.write_raw(0);
        radio.EVENTS_DISABLED.write_raw(0);
        barrier();
        radio.TASKS_RXEN.write_raw(1);
    }

    /// `listen` has come to an end.
    fn has_heard() bool {
        return radio.EVENTS_DISABLED.raw != 0;
    }

    const Heard = struct { bytes: []const u8, sfd: u32, end: u32, rssi: i8, fcs_ok: bool };

    /// Null for what is too short for a frame.
    fn heard(packet: *const Packet) ?Heard {
        barrier();
        // The top bit of the PHR is reserved.
        const len = packet[0] & 0x7f;
        if (len < 3 + protocol.fcs_len) return null;
        const end = clock.received_end();
        return .{
            .bytes = packet[1..][0 .. len - protocol.fcs_len],
            .sfd = end -% protocol.octet_us * (1 + @as(u32, len)),
            .end = end,
            .rssi = -@as(i8, @intCast(radio.RSSISAMPLE.raw & 0x7f)),
            .fcs_ok = radio.CRCSTATUS.raw & 1 != 0,
        };
    }

    fn stop() void {
        ppi.timer0_compare0_radio_txen.disable();
        radio.TASKS_DISABLE.write_raw(1);
        // If a frame has just ended, the event is there already.
        if (!wait(&radio.EVENTS_DISABLED, clock.now(), 100)) setup();
    }

    /// Sends with the end of the SFD at `at`. The RADIO has to be off, and it is
    /// afterwards. Returns when the SFD has ended, or null if it was too late or
    /// nothing came.
    fn send(packet: *const Packet, spoil_fcs: bool, at: u32) ?u32 {
        prepare(packet, spoil_fcs);
        radio.SHORTS.write(.{ .TXREADY_START = .Enabled, .PHYEND_DISABLE = .Enabled });
        if (!schedule(at -% start_us)) return null;
        return finish(packet, at);
    }

    /// The same, but at once if the time has passed.
    fn send_by(packet: *const Packet, at: u32) ?u32 {
        prepare(packet, false);
        radio.SHORTS.write(.{ .TXREADY_START = .Enabled, .PHYEND_DISABLE = .Enabled });
        if (schedule(at -% start_us)) return finish(packet, at);
        radio.TASKS_TXEN.write_raw(1);
        return finish(packet, clock.now());
    }

    /// Sends the shortest frame with a bad FCS at `at`, and `packet` right after it
    /// without a pause for the ramp-up. Null unless both went out.
    fn send_behind_bad(packet: *const Packet, at: u32) ?u32 {
        var bad: Packet = undefined;
        // A data frame. RAIL takes no ACK that it does not wait for.
        bad[0..2].* = .{ 1 + protocol.fcs_len, 0x01 };
        prepare(&bad, true);
        radio.SHORTS.write(.{ .TXREADY_START = .Enabled });
        if (!schedule(at -% start_us)) radio.TASKS_TXEN.write_raw(1);
        if (!wait(&radio.EVENTS_PHYEND, clock.now(), 2 * start_us + 200)) {
            stop();
            return null;
        }
        prepare(packet, false);
        radio.SHORTS.write(.{ .PHYEND_DISABLE = .Enabled });
        radio.TASKS_START.write_raw(1);
        return finish(packet, clock.now());
    }

    fn prepare(packet: *const Packet, spoil_fcs: bool) void {
        // Any other start value gives a wrong FCS.
        radio.CRCINIT.write(.{ .CRCINIT = @intFromBool(spoil_fcs) });
        radio.PACKETPTR.write(.{ .PACKETPTR = @intFromPtr(packet) });
        radio.EVENTS_ADDRESS.write_raw(0);
        radio.EVENTS_PHYEND.write_raw(0);
        radio.EVENTS_DISABLED.write_raw(0);
        barrier();
    }

    /// TASKS_TXEN at `at`, or false if that is too close.
    fn schedule(at: u32) bool {
        ppi.timer0_compare0_radio_txen.disable();
        if (clock.reached(clock.now() +% 4, at)) return false;
        clock.timer.set_compare(0, at);
        ppi.timer0_compare0_radio_txen.enable();
        return true;
    }

    fn finish(packet: *const Packet, from: u32) ?u32 {
        defer ppi.timer0_compare0_radio_txen.disable();
        if (!wait(&radio.EVENTS_ADDRESS, from, 2 * start_us)) {
            stop();
            return null;
        }
        const sfd = clock.sent_sfd();
        if (!wait(&radio.EVENTS_DISABLED, sfd, protocol.octet_us * (1 + @as(u32, packet[0])) + 100)) {
            stop();
            return null;
        }
        return sfd;
    }

    /// For the event, until `limit_us` after `from`.
    fn wait(event: anytype, from: u32, limit_us: u32) bool {
        while (event.raw == 0) if (clock.reached(clock.now(), from +% limit_us)) return event.raw != 0;
        return true;
    }

    fn barrier() void {
        asm volatile ("dmb" ::: .{ .memory = true });
    }
};

/// Runs a script and keeps what it hears.
const Trial = struct {
    const Kept = struct { at: u20, rssi: i8, fcs_ok: bool, ack: Ack = .{} };
    const Ack = struct { answer: protocol.Answer = .none, disturbed: bool = false, delay_us: u32 = 0, check: u32 = 0 };

    /// EasyDMA fills these directly. The last takes what does not fit.
    var packets: [protocol.Report.capacity + 1]air.Packet = undefined;
    var sealed: [protocol.max_sends]air.Packet = undefined;

    script: protocol.Script,
    /// End of the SFD of the task.
    origin: u32,
    /// Counter of the next secured ACK.
    counter: *u32,
    kept: [protocol.Report.capacity]Kept = undefined,
    count: usize = 0,
    report: protocol.Report = .{},
    skip: u4,
    /// End of the SFD of the last ACK with a CSL phase, and that phase.
    csl: ?struct { at: u32, phase: protocol.Csl } = null,
    /// End of the last ACK that this board has sent.
    ack_end: ?u32 = null,
    /// On the other channel until then.
    away_until: ?u32 = null,

    /// The RADIO is off before and after.
    fn run(self: *Trial) !void {
        for (self.script.slice(), 0..) |*wanted, index| {
            const packet = &sealed[index];
            const len = try wanted.frame.seal(Cipher, packet[1..][0..protocol.max_frame_len]);
            packet[0] = @intCast(len + protocol.fcs_len);
        }
        self.listen();
        var next: usize = 0;
        while (true) {
            const now = self.elapsed();
            if (now >= self.script.window) break;
            if (air.has_heard()) {
                self.take();
                continue;
            }
            if (next < self.script.count) if (self.due(next)) |at| if (now + turn_us >= at) {
                self.send(next, at);
                next += 1;
                continue;
            };
            if (self.away_until) |until| if (now >= until) {
                self.away_until = null;
                air.stop();
                air.tune(protocol.channel);
                self.listen();
            };
        }
        air.stop();
        air.tune(protocol.channel);
    }

    /// Since the origin.
    fn elapsed(self: *const Trial) u32 {
        return clock.now() -% self.origin;
    }

    fn listen(self: *const Trial) void {
        air.listen(&packets[self.count]);
    }

    /// When the SFD of a frame has to end, or null if that is not known yet.
    fn due(self: *const Trial, index: usize) ?u32 {
        const wanted = &self.script.sends[index];
        return wanted.at + switch (wanted.anchor) {
            .origin => 0,
            .csl => (self.csl orelse return null).at + self.csl.?.phase.delay_us(),
            .csl_missed => (self.csl orelse return null).at + self.csl.?.phase.delay_us() + self.csl.?.phase.period_us() / 2,
            .ack => self.ack_end orelse return null,
        };
    }

    /// Ends whatever it was receiving.
    fn send(self: *Trial, index: usize, at: u32) void {
        if (self.elapsed() + start_us >= at) return;
        const wanted = &self.script.sends[index];
        air.stop();
        air.tune(if (wanted.on_other_channel) protocol.other_channel else protocol.channel);
        if (air.send(&sealed[index], wanted.spoil_fcs, self.origin +% at)) |sfd|
            self.report.sent[index] = .{ .at = @truncate(sfd -% self.origin), .sent = true };
        self.away_until = if (wanted.on_other_channel) self.elapsed() + away_us else null;
        self.listen();
    }

    fn take(self: *Trial) void {
        const index = self.count;
        const heard = air.heard(&packets[index]) orelse return self.listen();
        const at = heard.sfd -% self.origin;
        const fits = index < self.kept.len;
        if (fits) {
            self.kept[index] = .{ .at = @truncate(at), .rssi = heard.rssi, .fcs_ok = heard.fcs_ok };
            self.count += 1;
        } else self.report.overflow = true;
        const ack: Ack = if (heard.fcs_ok) self.acknowledge(heard.bytes, heard.end) else .{};
        if (fits) self.kept[index].ack = ack;
        if (heard.fcs_ok) if (protocol.csl_of(heard.bytes)) |phase| {
            self.csl = .{ .at = at, .phase = phase };
        };
        self.listen();
    }

    /// Answers a frame that ended at `end`, if the script says so.
    fn acknowledge(self: *Trial, bytes: []const u8, end: u32) Ack {
        const header = mac.frame.parse(bytes) catch return .{};
        const how = self.script.acknowledge;
        const answer = protocol.Answer.of(&header, how, &self.skip);
        if (!answer.is_sent()) return .{ .answer = answer };
        var packet: air.Packet = undefined;
        const len = protocol.answer(Cipher, &header, how, self.counter.*, packet[1..][0..mac.frame.max_ack_frame_len]) orelse
            return .{ .answer = .failed };
        self.counter.* += 1;
        packet[0] = @intCast(len + protocol.fcs_len);
        const at = end +% turnaround_us +% sync_us;
        const sfd = (if (how.disturb) air.send_behind_bad(&packet, at) else air.send_by(&packet, at)) orelse
            return .{ .answer = .failed };
        self.ack_end = sfd -% self.origin +% protocol.octet_us * (1 + @as(u32, packet[0]));
        return .{ .answer = answer, .disturbed = how.disturb, .delay_us = sfd -% end, .check = protocol.ack_check(packet[1..][0..len]) };
    }

    /// Checks the frames, for which there is no time while the script runs.
    fn finish(self: *Trial) *const protocol.Report {
        for (self.kept[0..self.count], packets[0..self.count]) |*kept, *packet| {
            const bytes = packet[1..][0 .. (packet[0] & 0x7f) - protocol.fcs_len];
            var seen = protocol.inspect(Cipher, self.script.slice(), bytes, kept.fcs_ok, kept.at, kept.rssi) orelse continue;
            seen.answer = kept.ack.answer;
            seen.disturbed = kept.ack.disturbed;
            seen.ack_delay = protocol.Seen.delay(kept.ack.delay_us);
            if (kept.ack.answer.is_sent()) seen.detail = kept.ack.check;
            self.report.note(seen);
        }
        return &self.report;
    }
};

/// Lines wait here for the host, so that USB never delays a trial.
const Log = struct {
    bytes: [2048]u8 = undefined,
    start: usize = 0,
    len: usize = 0,
    /// The host has taken part of a line but not its end.
    partial: bool = false,

    fn print(self: *Log, comptime fmt: []const u8, args: anytype) void {
        _ = self.keep(fmt, args);
    }

    /// Whether the line is in the log.
    fn keep(self: *Log, comptime fmt: []const u8, args: anytype) bool {
        var buffer: [160]u8 = undefined;
        const line = std.mem.print(&buffer, name ++ ": " ++ fmt ++ "\r\n", args) catch return false;
        // Without a reader the oldest lines are worth the most.
        if (line.len > self.bytes.len - self.len) return false;
        for (line, self.start + self.len..) |byte, i| self.bytes[i % self.bytes.len] = byte;
        self.len += line.len;
        return true;
    }

    fn send(self: *Log, serial: anytype) void {
        const contiguous = @min(self.len, self.bytes.len - self.start);
        const sent = serial.write(self.bytes[self.start..][0..contiguous]);
        self.start = (self.start + sent) % self.bytes.len;
        self.len -= sent;
        if (sent != 0) self.partial = self.bytes[(self.start + self.bytes.len - 1) % self.bytes.len] != '\n';
        // A refused flush is tried again on the next step.
        _ = serial.flush();
    }

    /// Drop the rest of a line that another terminal took a part of. The whole lines queued
    /// at this boundary are left for the next session, but none waits for a terminal: while
    /// a session is Closed, `CDC.write` takes and drops every byte it is given.
    fn boundary(self: *Log) void {
        while (self.partial and self.len != 0) {
            self.partial = self.bytes[self.start] != '\n';
            self.start = (self.start + 1) % self.bytes.len;
            self.len -= 1;
        }
        self.partial = false;
    }
};

/// Between the trials: control frames, and lines for the host.
const Peer = struct {
    /// One control frame waits here until the next step.
    var packet: air.Packet = undefined;
    var trial: Trial = undefined;

    started: bool = false,
    session: ?u16 = null,
    /// The trial whose report is here, encoded.
    reported: ?u16 = null,
    report: [protocol.Report.max_len]u8 = undefined,
    report_len: usize = 0,
    counter: u32 = 1,
    outcome: ?protocol.Outcome = null,
    log: Log = .{},
    status_at: u32 = 0,
    trials: u32 = 0,
    heard: u32 = 0,

    pub fn step(self: *Peer, serial: anytype) void {
        if (!self.started) {
            self.started = true;
            self.status_at = clock.now();
            restart();
        }
        if (air.has_heard()) self.take();
        if (clock.reached(clock.now(), self.status_at)) self.status();
        self.log.send(serial);
    }

    /// A new configuration or terminal session.
    pub fn boundary(self: *Peer) void {
        self.log.boundary();
    }

    fn restart() void {
        air.setup();
        air.listen(&packet);
    }

    fn status(self: *Peer) void {
        self.status_at = clock.now() +% status_us;
        if (self.heard != 0) {
            self.log.print("{d} control frames, {d} trials in all", .{ self.heard, self.trials });
        } else if (self.whole()) |outcome| {
            self.log.print("the run had {d} trials, {d} failed, {s}", .{ outcome.trials, outcome.failures, verdict(outcome) });
        } else self.log.print("FAIL (MG24 not heard, waiting)", .{});
        // A RADIO that does not listen any more would look just the same.
        if (self.heard == 0) restart();
        self.heard = 0;
    }

    fn whole(self: *const Peer) ?protocol.Outcome {
        const outcome = self.outcome orelse return null;
        return if (outcome.part == protocol.Outcome.whole) outcome else null;
    }

    fn verdict(outcome: protocol.Outcome) []const u8 {
        return if (outcome.passed) "PASS" else "FAIL";
    }

    fn take(self: *Peer) void {
        const heard = air.heard(&packet) orelse return air.listen(&packet);
        const message = (if (heard.fcs_ok) protocol.Message.decode(heard.bytes, .dut, .peer) else null) orelse return air.listen(&packet);
        if (message == .task and message.task.session == self.session)
            // It listens again by itself, before it checks what it has heard.
            return self.run(message.task.trial, &message.task.script, heard.sfd);
        defer air.listen(&packet);
        self.heard += 1;
        const end = heard.end;
        switch (message) {
            .hello => |nonce| {
                const session = protocol.session_of(nonce);
                if (self.session != session) {
                    self.log.print("session 0x{x:0>4}", .{session});
                    self.reported = null;
                    self.outcome = null;
                }
                self.session = session;
                self.reply(&.{ .welcome = .{ .nonce = nonce, .session = session } }, end);
            },
            .fetch => |fetch| {
                const from = @as(usize, fetch.part) * protocol.Message.report_len;
                const known = fetch.session == self.session and fetch.trial == self.reported;
                if (!known) return self.reply(&.{ .unknown = .{ .session = fetch.session, .trial = fetch.trial } }, end);
                if (from >= self.report_len) return;
                self.reply(&.{ .report = .{
                    .session = fetch.session,
                    .trial = fetch.trial,
                    .part = fetch.part,
                    .bytes = self.report[from..@min(self.report_len, from + protocol.Message.report_len)],
                } }, end);
            },
            .outcome => |told| {
                if (told.session != self.session)
                    return self.reply(&.{ .unknown = .{ .session = told.session, .trial = told.outcome.part } }, end);
                // It confirms nothing that the host cannot read here.
                if (self.note(told.outcome)) self.reply(&.{ .outcome_noted = .{ .session = told.session, .part = told.outcome.part } }, end);
            },
            // A task of a session that this board does not know, after a reset. The
            // fetch that follows will be told so.
            .task => {},
            .welcome, .report, .unknown, .outcome_noted => {},
        }
    }

    fn run(self: *Peer, number: u16, script: *const protocol.Script, origin: u32) void {
        self.reported = null;
        self.heard += 1;
        self.trials += 1;
        trial = .{ .script = script.*, .origin = origin, .counter = &self.counter, .skip = script.acknowledge.skip };
        const result = trial.run();
        // The next control frame waits in its buffer until the notes are written.
        air.listen(&packet);
        result catch |failure| {
            // The EFR32MG24 hears that there is no report.
            self.log.print("trial {d}: {t}", .{ number, failure });
            return;
        };
        self.report_len = trial.finish().encode(&self.report);
        self.reported = number;
    }

    /// Prints an outcome once, however often it comes. False if the log has no room
    /// for it.
    fn note(self: *Peer, outcome: protocol.Outcome) bool {
        if (self.outcome) |last| if (last.part == outcome.part) return true;
        const what = if (std.enums.fromInt(cases.Part, outcome.part)) |part| @tagName(part) else "all";
        if (!self.log.keep("{s}: {d} trials, {d} failed, {s}", .{ what, outcome.trials, outcome.failures, verdict(outcome) })) return false;
        self.outcome = outcome;
        return true;
    }

    /// After a request that ended at `end`. Checking frames can have taken longer.
    fn reply(self: *Peer, message: *const protocol.Message, end: u32) void {
        var answer: air.Packet = undefined;
        const len = message.encode(.peer, .dut, answer[1..][0..protocol.max_frame_len]);
        answer[0] = @intCast(len + protocol.fcs_len);
        if (air.send_by(&answer, end +% reply_after_us) == null) self.log.print("a control frame did not go out", .{});
    }
};
