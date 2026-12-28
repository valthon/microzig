//! Peer of the EFR32MG24 `rail_ack` image: channel 25, PAN 0x4d47, short
//! 0x0003. Flash both boards and start them in any order. This image sends the
//! probes of one sweep after another, checks the security of every enhanced
//! ACK and launched frame, and prints a line for each, then `rail_ack: PASS`
//! or `FAIL (...)`. PASS means that every trial measured something and every
//! control held. The schedule and formats are in
//! examples/silabs/efr32/src/rail_ack_plan.zig, and docs/design/efr32-radio.md
//! describes the trial.
//!
//! USB is served between all steps, which never wait. A radio fault is printed
//! and the radio restarts. Send `uf2` and CR or LF to enter the UF2 bootloader.
const std = @import("std");
const microzig = @import("microzig");
const harness = @import("harness.zig");
const plan = @import("rail_ack_plan");
const hal = microzig.hal;
const codec = microzig.drivers.ieee802154;
const Interface = microzig.drivers.base.IEEE802154_Radio;

pub const panic = microzig.panic;
pub const init = harness.init;
pub const std_options = microzig.std_options(.{});
pub const microzig_options: microzig.Options = .{ .hal = .{
    .ieee802154 = true,
    .ieee802154_enhanced = true,
} };

comptime {
    _ = microzig.export_startup();
}

/// The MG24 prints a line of its own inside each slot.
const ack_slot_us = 50_000;
const launch_slot_us = 80_000;
/// The probe, its ACK wait and a refusal while another frame arrives.
const ack_wait_us = 30_000;
/// Longer than the MG24 gives CSMA, the rewrite and the frame.
const launch_wait_us = 65_000;
const sweep_gap_us = 1_000_000;
const restart_us = 1_000_000;
/// Preamble and SFD, which come before the timestamp.
const sync_us = 5 * plan.byte_us;

const Software = struct {
    const Aes = std.crypto.core.aes.Aes128;
    const key = blk: {
        @setEvalBranchQuota(20_000);
        break :blk Aes.initEnc(plan.test_key);
    };

    pub fn encrypt(_: Software, out: *[16]u8, input: *const [16]u8) !void {
        key.encrypt(out, input);
    }
};

var hardware: hal.ieee802154.Radio = undefined;

pub fn main() void {
    hardware.init(.{
        .channel = plan.channel,
        .pan_id = plan.pan,
        .short_address = plan.peer,
        .extended_address = plan.peer_extended,
        .auto_ack = true,
    }) catch |err| {
        harness.append("rail_ack: FAIL (radio init: {s})\r\n", .{@errorName(err)});
        harness.finish("rail_ack");
    };
    var peer: Peer = .{ .radio = hardware.ieee802154_radio() };
    harness.serve_stream(&peer);
}

/// Lines wait here for the host, so that USB never delays a probe.
const Log = struct {
    bytes: [8192]u8 = undefined,
    start: usize = 0,
    len: usize = 0,
    dropped: u32 = 0,
    /// The host has taken part of a line but not its end.
    partial: bool = false,

    fn print(self: *Log, comptime fmt: []const u8, args: anytype) void {
        if (self.dropped != 0) {
            var note: [48]u8 = undefined;
            const text = std.mem.print(&note, "log: dropped={d}\r\n", .{self.dropped}) catch unreachable;
            if (self.push(text)) self.dropped = 0;
        }
        var buffer: [256]u8 = undefined;
        const line = std.mem.print(&buffer, fmt ++ "\r\n", args) catch {
            self.dropped += 1;
            return;
        };
        if (!self.push(line)) self.dropped += 1;
    }

    fn push(self: *Log, line: []const u8) bool {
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

const Peer = struct {
    radio: Interface,
    phase: Phase = .stopped,
    /// When a stopped radio starts again, on the uptime clock. The radio's clock
    /// stands still meanwhile.
    restart_at: u64 = 0,
    /// When the phase must give up.
    deadline: u64 = 0,
    slot_end: u64 = 0,
    sweep: u16 = 0,
    id: u8 = 0,
    attempt: u8 = 0,
    frame: [plan.max_frame_len]u8 = undefined,
    frame_len: usize = 0,
    /// Frames with a bad FCS heard in this trial.
    corrupt: u32 = 0,
    results: plan.Sweep = .{},
    ack_edges: [plan.groups.len]plan.Edge = @splat(.{}),
    launches: [plan.frames.len]LaunchResults = @splat(.{}),
    log: Log = .{},

    const LaunchResults = struct {
        edge: plan.Edge = .{},
        /// The results of the modes without a delay sweep.
        modes: [std.enums.values(plan.Mode).len][]const u8 = @splat("-"),
    };

    const Phase = enum {
        /// The radio is off until `restart_at`.
        stopped,
        /// Until the slot ends.
        idle,
        /// The driver has not accepted the probe yet.
        submit,
        /// The probe is on its way, or its ACK or launch frame is.
        wait,
    };

    pub fn step(self: *Peer, serial: anytype) void {
        self.service() catch |err| self.stop(err);
        self.log.send(serial);
    }

    /// A new configuration or terminal session.
    pub fn boundary(self: *Peer) void {
        self.log.boundary();
    }

    fn stop(self: *Peer, err: anyerror) void {
        self.log.print("rail_ack: FAIL (radio {s}, restarting)", .{@errorName(err)});
        if (self.phase == .submit or self.phase == .wait) self.unusable(@errorName(err));
        self.radio.disable() catch |failure| self.log.print("radio disable: {s}", .{@errorName(failure)});
        self.phase = .stopped;
        self.restart_at = uptime_us() + restart_us;
    }

    fn start(self: *Peer) !void {
        // Results from before the restart belong to no trial.
        while (self.radio.poll()) |_| {}
        try self.radio.enable();
        try self.radio.set_tx_power(0);
        try self.radio.set_deliver_bad_fcs(true);
        try self.radio.receive(plan.channel);
        self.phase = .idle;
    }

    fn service(self: *Peer) !void {
        if (self.phase == .stopped) return if (uptime_us() >= self.restart_at) self.start();
        const now = self.radio.now_us();
        while (self.radio.poll()) |event| switch (event) {
            .fault => |fault| {
                self.log.print("radio fault={t} count={d}", .{ fault.reason, fault.count });
                return error.Fault;
            },
            .rx => |rx| self.heard(&rx),
            .tx_done => |done| if (self.phase == .wait) self.sent(&done),
            else => {},
        };
        switch (self.phase) {
            .stopped => unreachable, // Returned above, and no event stops the radio.
            .idle => if (now >= self.slot_end) self.begin(now),
            .submit => if (now >= self.deadline) self.unusable("driver_busy"),
            .wait => if (now >= self.deadline) switch (plan.trial(self.id).?) {
                .ack => return error.ProbeTimeout,
                .launch => {
                    self.log.print("launch sweep={d} id={d} result=missing corrupt={d}", .{ self.sweep, self.id, self.corrupt });
                    self.finish_trial(.unusable);
                },
            },
        }
        if (self.phase == .submit) try self.submit();
    }

    fn begin(self: *Peer, now: u64) void {
        self.corrupt = 0;
        self.phase = .submit;
        switch (plan.trial(self.id).?) {
            .ack => |ack| {
                const len = ack.group.frame_len();
                self.frame_len = len;
                @memset(self.frame[0..len], 0x5a);
                plan.write_request(&self.frame, self.id, ack.group, self.sweep);
                self.deadline = now + ack_wait_us;
                self.slot_end = now + ack_slot_us;
                if (!ack.group.secured()) return;
                const header_len = ack.group.header_len();
                const plaintext: [plan.max_frame_len]u8 = @splat(0x5a);
                const body = self.frame[header_len..len];
                const text_len = body.len - plan.mic_len;
                codec.ccm.seal(
                    Software{},
                    .{ .extended = plan.peer_extended, .counter = plan.probe_counter(self.id, self.sweep), .level = plan.security_level },
                    self.frame[0..header_len],
                    plaintext[0..text_len],
                    body[0..text_len],
                    body[text_len..],
                ) catch |err| self.unusable(@errorName(err));
            },
            .launch => {
                self.frame_len = plan.command_len;
                self.frame[0..plan.command_len].* = plan.command(self.id, self.sweep);
                self.deadline = now + launch_wait_us;
                self.slot_end = now + launch_slot_us;
            },
        }
    }

    fn submit(self: *Peer) !void {
        self.radio.transmit(&.{
            .bytes = self.frame[0..self.frame_len],
            .channel = plan.channel,
            .csma_ca = false,
            .max_frame_retries = 0,
            .receive_after = true,
        }) catch |err| switch (err) {
            // The driver is receiving. The next step tries again.
            error.Busy => return,
            else => return err,
        };
        self.phase = .wait;
    }

    fn sent(self: *Peer, done: *const Interface.TxDone) void {
        switch (plan.trial(self.id).?) {
            .launch => if (done.status != .sent) self.unusable(@tagName(done.status)),
            .ack => |ack| switch (done.status) {
                .acked => self.acknowledged(ack, done),
                .no_ack => self.record_ack(ack, "none", .bad, null, null),
                else => self.unusable(@tagName(done.status)),
            },
        }
    }

    fn acknowledged(self: *Peer, ack: plan.Ack, done: *const Interface.TxDone) void {
        const reply = if (done.ack) |*frame| frame else return self.unusable("ack_without_frame");
        const header = codec.frame.parse(reply.bytes) catch return self.record_ack(ack, "malformed", .wrong, reply, done);
        const good = if (!ack.group.secured())
            header.security == null and header.payload_offset == reply.bytes.len
        else
            self.verify(reply.bytes, &header, &.{});
        self.record_ack(ack, if (good) "valid" else "bad_security", if (good) .good else .wrong, reply, done);
    }

    fn record_ack(self: *Peer, ack: plan.Ack, result: []const u8, outcome: plan.Outcome, reply: ?*const Interface.RxFrame, done: ?*const Interface.TxDone) void {
        // From the end of the probe to the start of the ACK, both on the air.
        const turnaround: ?i64 = if (reply) |frame| blk: {
            const probe_sfd = done.?.timestamp_us orelse break :blk null;
            const probe_end = probe_sfd + (1 + self.frame_len + plan.fcs_len) * plan.byte_us;
            const ack_sfd = frame.timestamp_us orelse break :blk null;
            break :blk @as(i64, @intCast(ack_sfd)) - @as(i64, @intCast(probe_end)) - sync_us;
        } else null;
        self.log.print("ack sweep={d} id={d} group={t} delay={d} result={s} len={?d} counter={?d} turnaround={?d} rssi={?d} corrupt={d}", .{
            self.sweep,                                   self.id,                                                    ack.group,  ack.delay_us,                            result,
            if (reply) |frame| frame.bytes.len else null, if (reply) |frame| received_counter(frame.bytes) else null, turnaround, if (reply) |frame| frame.rssi else null, self.corrupt,
        });
        if (!plan.repeats(self.id, outcome, self.attempt))
            self.ack_edges[@backingInt(ack.group)].observe(ack.delay_us, outcome);
        self.finish_trial(outcome);
    }

    fn heard(self: *Peer, rx: *const Interface.RxFrame) void {
        if (!rx.fcs_ok) self.corrupt += 1;
        if (self.phase != .wait) return;
        const trial = plan.trial(self.id).?;
        if (trial != .launch or !plan.is_launch(rx.bytes, self.id)) return;
        const launch = trial.launch;
        const result, const outcome: plan.Outcome = judge_launch(launch, rx);
        const body = if (rx.bytes.len > plan.launch_header_len) rx.bytes[plan.launch_header_len..] else &.{};
        self.log.print("launch sweep={d} id={d} frame={t} mode={t} delay={d} result={s} len={d} counter={?d} leading_zeros={d} fcs_ok={} rssi={d} corrupt={d}", .{
            self.sweep,   self.id,                    launch.frame,             launch.mode, launch.delay_us, result,
            rx.bytes.len, received_counter(rx.bytes), plan.leading_zeros(body), rx.fcs_ok,   rx.rssi,         self.corrupt,
        });
        const results = &self.launches[@backingInt(launch.frame)];
        if (launch.mode != .live_ready)
            results.modes[@backingInt(launch.mode)] = result
        else
            results.edge.observe(launch.delay_us, outcome);
        self.finish_trial(outcome);
    }

    fn judge_launch(launch: plan.Launch, rx: *const Interface.RxFrame) struct { []const u8, plan.Outcome } {
        if (!rx.fcs_ok) return .{ "fcs_error", .unusable };
        if (rx.bytes.len != launch.frame.len()) return .{ "bad_length", .wrong };
        const body = rx.bytes[plan.launch_header_len..];
        const counter = received_counter(rx.bytes) orelse return .{ "bad_header", .wrong };
        var buffer: [plan.max_frame_len]u8 = undefined;
        const expected = buffer[0..body.len];
        seal_as_dut(counter, rx.bytes[0..plan.launch_header_len], launch.frame.plaintext(), expected) catch
            return .{ "bad_counter", .wrong };
        const content = plan.classify(counter, body, expected);
        return .{ @tagName(content), plan.judge(launch, content) };
    }

    /// Whether counter, level and MIC of an ACK agree under the test key.
    fn verify(_: *const Peer, bytes: []const u8, header: *const codec.frame.Header, plaintext: []const u8) bool {
        const security = header.security orelse return false;
        const counter = security.counter orelse return false;
        if (security.level != plan.security_level or security.key_index != 1 or
            header.payload_end - header.payload_offset != plaintext.len or
            bytes.len != header.payload_end + plan.mic_len) return false;
        var mic: [plan.mic_len]u8 = undefined;
        seal_as_dut(counter, bytes[0..header.payload_offset], plaintext, &mic) catch return false;
        return std.mem.eql(u8, &mic, bytes[header.payload_end..]);
    }

    fn unusable(self: *Peer, reason: []const u8) void {
        self.log.print("{t} sweep={d} id={d} error={s} corrupt={d}", .{ plan.trial(self.id).?, self.sweep, self.id, reason, self.corrupt });
        self.finish_trial(.unusable);
    }

    fn finish_trial(self: *Peer, outcome: plan.Outcome) void {
        self.phase = .idle;
        if (plan.repeats(self.id, outcome, self.attempt)) {
            self.attempt += 1;
            return;
        }
        self.results.record(.peer, self.id, outcome);
        self.attempt = 0;
        self.id += 1;
        if (self.id < plan.trials) return;
        self.summarize();
        self.slot_end += sweep_gap_us;
        self.id = 0;
        self.sweep +%= 1;
        self.results = .{};
        self.ack_edges = @splat(.{});
        self.launches = @splat(.{});
    }

    fn summarize(self: *Peer) void {
        for (plan.groups, self.ack_edges) |group, edge|
            self.log.print("summary sweep={d} group={t} last_valid_delay={?d} first_missing_delay={?d}", .{ self.sweep, group, edge.last_good, edge.first_bad });
        for (plan.frames, &self.launches) |frame, *results|
            self.log.print("summary sweep={d} frame={t} preloaded={s} cca_only={s} live_radioaes={s} live_software={s} live_ready_last_valid_delay={?d} live_ready_first_bad_delay={?d}", .{
                self.sweep,
                frame,
                results.modes[@backingInt(plan.Mode.preloaded)],
                results.modes[@backingInt(plan.Mode.cca_only)],
                results.modes[@backingInt(plan.Mode.live_radioaes)],
                results.modes[@backingInt(plan.Mode.live_software)],
                results.edge.last_good,
                results.edge.first_bad,
            });
        switch (self.results.verdict(.peer)) {
            .pass => self.log.print("rail_ack: PASS", .{}),
            .silent => self.log.print("rail_ack: FAIL (MG24 not heard, retrying)", .{}),
            .incomplete => self.log.print("rail_ack: FAIL (incomplete: {d} of {d} trials)", .{ self.results.count(), plan.trials }),
            .invalid => self.log.print("rail_ack: FAIL (measurement invalid: control id={d})", .{self.results.broken_control(.peer).?}),
        }
    }
};

fn uptime_us() u64 {
    return hal.time.get_time_since_boot().to_us();
}

/// Null for a frame that is unsecured or malformed.
fn received_counter(bytes: []const u8) ?u32 {
    const header = codec.frame.parse(bytes) catch return null;
    return (header.security orelse return null).counter;
}

/// Ciphertext and MIC as the MG24 makes them.
fn seal_as_dut(counter: u32, header: []const u8, plaintext: []const u8, out: []u8) !void {
    const nonce: codec.ccm.Nonce = .{ .extended = plan.dut_extended, .counter = counter, .level = plan.security_level };
    try codec.ccm.seal(Software{}, nonce, header, plaintext, out[0..plaintext.len], out[plaintext.len..]);
}
