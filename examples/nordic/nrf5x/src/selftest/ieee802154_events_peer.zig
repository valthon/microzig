//! Peer of the EFR32MG24 `rail_events` image: channel 25, PAN 0x4d47, short
//! 0x0003. Flash both boards and start them in any order. The MG24 starts each
//! trial with a task frame. This image sends the probe of that trial at a fixed
//! time after it, listens for the ACK and for frames of the MG24, and reports
//! both by radio. The MG24 prints the results. The schedule and formats are in
//! examples/silabs/efr32/src/rail_events_plan.zig, and
//! docs/design/efr32-radio.md describes the trials.
//!
//! A line every few seconds tells how many trials ran. USB is served between all
//! steps. A step never waits, except for a frame that the driver refuses to send:
//! that one holds the CPU for a few milliseconds. A radio fault is printed and the
//! radio restarts. Send `uf2` and CR or LF to enter the UF2 bootloader.
const std = @import("std");
const microzig = @import("microzig");
const harness = @import("harness.zig");
const plan = @import("rail_events_plan");
const hal = microzig.hal;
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

const restart_us = 1_000_000;
const status_us = 5_000_000;
/// The driver is stopped this long before a raw frame is due.
const raw_lead_us = 2_000;
/// A report that has not gone out by now is of no use.
const give_up_us = plan.give_up_us;

var hardware: hal.ieee802154.Radio = undefined;

pub fn main() void {
    microzig.cpu.dwt_cycle_counter.enable() catch {
        harness.append("rail_events: FAIL (no cycle counter)\r\n", .{});
        harness.finish("rail_events");
    };
    hardware.init(.{
        .channel = plan.channel,
        .pan_id = plan.pan,
        .short_address = plan.peer,
        .extended_address = .{ plan.peer, 'r', 'a', 'd', 'i', 'o', 0, 1 },
        .auto_ack = true,
    }) catch |err| {
        harness.append("rail_events: FAIL (radio init: {s})\r\n", .{@errorName(err)});
        harness.finish("rail_events");
    };
    var peer: Peer = .{ .radio = hardware.ieee802154_radio() };
    harness.serve_stream(&peer);
}

/// Lines wait here for the host, so that USB never delays a probe.
const Log = struct {
    bytes: [2048]u8 = undefined,
    start: usize = 0,
    len: usize = 0,
    /// The host has taken part of a line but not its end.
    partial: bool = false,

    fn print(self: *Log, comptime fmt: []const u8, args: anytype) void {
        var buffer: [160]u8 = undefined;
        const line = std.mem.print(&buffer, fmt ++ "\r\n", args) catch return;
        // Without a reader the oldest lines are worth the most.
        if (line.len > self.bytes.len - self.len) return;
        for (line, self.start + self.len..) |byte, i| self.bytes[i % self.bytes.len] = byte;
        self.len += line.len;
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
    /// Uptime at which the radio starts again after a fault. The radio's own clock
    /// stands still while it is disabled.
    restart_at: u64 = 0,
    task: plan.Task = .{ .id = 0 },
    /// End of the task frame's SFD.
    origin: u64 = 0,
    report: plan.Report = .{},
    /// SFD of each probe.
    probe_sfd: [2]?u64 = @splat(null),
    /// What the driver sends now. A trial that starts meanwhile disowns it.
    sending: ?enum { first, second, report, disowned } = null,
    log: Log = .{},
    status_at: u64 = 0,
    trials: u32 = 0,
    reported: u32 = 0,

    const Phase = enum {
        /// The radio is off.
        stopped,
        /// For a task.
        listen,
        first,
        second,
        /// Until the report is due and accepted by the driver.
        report,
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
        self.log.print("rail_events: FAIL (radio {s}, restarting)", .{@errorName(err)});
        self.radio.disable() catch |failure| self.log.print("radio disable: {s}", .{@errorName(failure)});
        self.phase = .stopped;
        self.restart_at = uptime_us() + restart_us;
    }

    fn start(self: *Peer) !void {
        // Results from before the restart belong to no trial.
        while (self.radio.poll()) |_| {}
        self.sending = null;
        try self.radio.enable();
        try self.radio.set_tx_power(0);
        try self.radio.set_deliver_bad_fcs(true);
        self.radio.set_promiscuous(false);
        try self.radio.receive(plan.channel);
        self.phase = .listen;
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
            .tx_done => |done| self.sent(&done),
            else => {},
        };
        try self.advance();
        if (now < self.status_at) return;
        self.status_at = now + status_us;
        if (self.trials == 0)
            self.log.print("rail_events: FAIL (MG24 not heard, waiting)", .{})
        else
            self.log.print("rail_events: peer trials={d} reported={d}", .{ self.trials, self.reported });
        self.trials = 0;
        self.reported = 0;
    }

    fn begin(self: *Peer, task: plan.Task, sfd: u64) void {
        self.trials += 1;
        self.task = task;
        self.origin = sfd;
        self.report = .{};
        self.probe_sfd = @splat(null);
        if (self.sending != null) self.sending = .disowned;
        const probes = task.case().scene == .peer_sends;
        // While it sends probes it must see each ACK, wanted or not. While the MG24
        // sends, it is an ordinary receiver that acknowledges.
        self.radio.set_promiscuous(probes);
        self.phase = if (probes) .first else .report;
    }

    fn advance(self: *Peer) !void {
        const now = self.radio.now_us();
        switch (self.phase) {
            .stopped, .listen => {},
            .first => if (self.sending == null) {
                const case = self.task.case();
                const frame = plan.probe(case, self.task.sequence());
                if (!case.is_raw()) return self.send_probe(&frame, .first, plan.probe_us);
                const target = self.origin + plan.probe_us;
                if (now + raw_lead_us < target) return;
                try self.send_raw(&frame, case.class == .bad_fcs, target);
                self.phase = .report;
            },
            .second => if (self.sending == null) {
                var frame = plan.probe(.{ .phase = .classes }, self.task.sequence() +% 1);
                try self.send_probe(&frame, .second, plan.second_us);
            },
            .report => {
                if (now < self.origin + plan.report_us or self.sending != null) return;
                if (now >= self.origin + give_up_us) {
                    self.phase = .listen;
                    self.radio.set_promiscuous(false);
                    return;
                }
                const message: plan.Message = .{ .kind = .report, .task = self.task, .report = self.report };
                const frame = message.encode(true);
                self.radio.set_promiscuous(false);
                self.radio.transmit(&.{ .bytes = frame.slice(), .channel = plan.channel, .receive_after = true }) catch |err| switch (err) {
                    // The driver is receiving. The next step tries again.
                    error.Busy => return,
                    else => return err,
                };
                self.sending = .report;
                self.phase = .listen;
            },
        }
    }

    fn send_probe(self: *Peer, frame: *const plan.Frame, comptime which: enum { first, second }, at_us: u32) !void {
        self.radio.transmit(&.{
            .bytes = frame.slice(),
            .channel = plan.channel,
            .csma_ca = false,
            .max_frame_retries = 0,
            .tx_at_us = self.origin + at_us,
            .receive_after = true,
        }) catch |err| switch (err) {
            // Another try. In the end the driver takes it and says that it missed.
            error.Busy => return,
            // Without a report the MG24 prints the trial as failed.
            error.InvalidFrame => {
                self.log.print("rail_events: FAIL (probe id={d} refused)", .{self.task.id});
                self.phase = .listen;
                return;
            },
            else => return err,
        };
        self.sending = if (which == .first) .first else .second;
    }

    fn sent(self: *Peer, done: *const Interface.TxDone) void {
        const owner = self.sending orelse return;
        self.sending = null;
        const index: usize = switch (owner) {
            .disowned => return,
            .report => {
                self.reported += @intFromBool(done.status == .acked);
                return;
            },
            .first => 0,
            .second => 1,
        };
        self.phase = if (owner == .first and self.task.case().second()) .second else .report;
        const probe = &self.report.probes[index];
        switch (done.status) {
            .sent, .acked, .no_ack => {},
            else => {
                probe.sent = .missed;
                return;
            },
        }
        const sfd = done.timestamp_us orelse {
            probe.sent = .missed;
            return;
        };
        const place = self.origin + if (index == 0) @as(u32, plan.probe_us) else plan.second_us;
        probe.sent = .sent;
        probe.offset_us = distance(sfd, place);
        self.probe_sfd[index] = sfd;
        if (done.ack) |*ack| self.acknowledged(ack.bytes, ack.rssi, ack.timestamp_us);
    }

    fn heard(self: *Peer, rx: *const Interface.RxFrame) void {
        const time = rx.timestamp_us orelse return;
        if (!rx.fcs_ok) {
            if (self.report.good == 0 and self.report.bad == 0) self.report.first_us = distance(time, self.origin + plan.probe_us);
            self.report.bad +|= 1;
            return;
        }
        const message = plan.Message.decode(rx.bytes) orelse return self.acknowledged(rx.bytes, rx.rssi, time);
        switch (message.kind) {
            .task => self.begin(message.task, time),
            .trial => {
                if (message.task.id != self.task.id or message.task.attempt != self.task.attempt) return;
                if (self.report.good == 0) self.report.first_us = distance(time, self.origin + plan.probe_us);
                self.report.good +|= 1;
            },
            .report => {},
        }
    }

    /// Notes an ACK, also one that its probe did not ask for or that has the wrong
    /// format.
    fn acknowledged(self: *Peer, bytes: []const u8, rssi: i8, sfd: ?u64) void {
        const answer = plan.answer(bytes, self.task.sequence()) orelse return;
        const probe = &self.report.probes[answer.index];
        const probe_sfd = self.probe_sfd[answer.index] orelse return;
        if (probe.ack != .none) return;
        probe.ack = answer.kind;
        probe.rssi = rssi;
        probe.ack_us = if (sfd) |time| distance(time, probe_sfd) else 0;
    }

    /// Sends a frame that the driver would refuse, and listens for its ACK. The
    /// driver is off meanwhile, and the RADIO is off before it starts again.
    fn send_raw(self: *Peer, frame: *const plan.Frame, spoil_fcs: bool, target: u64) !void {
        const before = self.radio.now_us();
        const from = cycles();
        const lead: u32 = @intCast(target -| before);
        try self.radio.disable();
        const result = raw.exchange(frame, spoil_fcs, self.task.sequence(), from, lead);
        while (self.radio.poll()) |_| {}
        try self.radio.enable();
        try self.radio.receive(plan.channel);
        // The driver's clock can lose time while it is off.
        const elapsed = cycles_to_us(cycles() -% from);
        self.origin -|= before + elapsed -| self.radio.now_us();

        const probe = &self.report.probes[0];
        const sent_at = result.sfd orelse {
            probe.sent = .missed;
            return;
        };
        probe.sent = if (result.disturbed) .disturbed else .sent;
        probe.offset_us = distance(sent_at, lead);
        self.probe_sfd[0] = sent_at;
        if (result.ack_sfd) |time| self.acknowledged(result.ack[0..result.ack_len], result.rssi, time);
        // Nothing that the driver receives from now on answers this probe.
        self.probe_sfd[0] = null;
    }
};

fn distance(time: u64, from: u64) i16 {
    const us = @as(i64, @intCast(time)) - @as(i64, @intCast(from));
    return @intCast(std.math.clamp(us, std.math.minInt(i16), std.math.maxInt(i16)));
}

fn uptime_us() u64 {
    return hal.time.get_time_since_boot().to_us();
}

/// The uptime clock is too coarse to place a frame.
const cycles = microzig.cpu.dwt_cycle_counter.read;

/// The CPU of the nRF52840 always runs at 64 MHz.
fn cycles_to_us(count: u32) u32 {
    return count / 64;
}

/// The RADIO without the driver. PS v1.11 RADIO, IEEE 802.15.4 operation.
const raw = struct {
    const radio = microzig.chip.peripherals.RADIO;
    /// Fast ramp-up, preamble, SFD: from TASKS_TXEN to the end of the SFD.
    const start_us = 40 + plan.sync_us;
    /// Turnaround, preamble and SFD of the ACK, and as much again.
    const ack_wait_us = 2 * (192 + plan.sync_us);
    /// More than the longest frame or ACK.
    const frame_limit_us = 5_000;

    /// PHR and frame. EasyDMA reads and writes RAM behind the compiler's back.
    var packet: [1 + 127]u8 = undefined;

    /// Times count from the `begin` of the exchange.
    const Exchange = struct {
        sfd: ?u32 = null,
        ack_sfd: ?u32 = null,
        ack: [16]u8 = undefined,
        ack_len: usize = 0,
        rssi: i8 = 0,
        /// No ACK, but another frame or a damaged one in its window.
        disturbed: bool = false,
    };

    /// Puts the end of the SFD `lead` us after `begin`.
    fn exchange(frame: *const plan.Frame, spoil_fcs: bool, sequence: u8, begin: u32, lead: u32) Exchange {
        var result: Exchange = .{};
        radio.POWER.write_raw(0);
        _ = radio.POWER.raw;
        radio.POWER.write_raw(1);
        // The driver needs the RADIO off to start.
        defer {
            radio.POWER.write_raw(0);
            _ = radio.POWER.raw;
        }
        radio.MODE.write(.{ .MODE = .Ieee802154_250Kbit });
        // The PHR counts the FCS, which EasyDMA leaves out.
        radio.PCNF0.write(.{ .LFLEN = 8, .PLEN = .@"32bitZero", .CRCINC = .Include });
        radio.PCNF1.write(.{ .MAXLEN = 127, .ENDIAN = .Little, .WHITEEN = .Disabled });
        radio.SFD.write(.{ .SFD = 0xa7 });
        radio.CRCCNF.write(.{ .LEN = .Two, .SKIPADDR = .Ieee802154 });
        radio.CRCPOLY.write(.{ .CRCPOLY = 0x11021 });
        // Any other start value gives a wrong FCS.
        radio.CRCINIT.write(.{ .CRCINIT = @intFromBool(spoil_fcs) });
        radio.MODECNF0.write(.{ .RU = .Fast, .DTX = .Center });
        radio.FREQUENCY.write(.{ .FREQUENCY = 5 + (plan.channel - 11) * 5 });
        radio.TXPOWER.write(.{ .TXPOWER = .@"0dBm" });
        radio.PACKETPTR.write(.{ .PACKETPTR = @intFromPtr(&packet) });

        packet[0] = @intCast(frame.len + plan.fcs_len);
        @memcpy(packet[1..][0..frame.len], frame.slice());
        radio.SHORTS.write(.{ .TXREADY_START = .Enabled, .PHYEND_DISABLE = .Enabled });
        barrier();
        while (cycles_to_us(cycles() -% begin) + start_us < lead) {}
        radio.TASKS_TXEN.write_raw(1);
        result.sfd = wait(&radio.EVENTS_ADDRESS, begin, 2 * start_us);
        if (result.sfd == null or wait(&radio.EVENTS_DISABLED, begin, frame_limit_us) == null) {
            result.sfd = null;
            return result;
        }

        // PS v1.11 §6.20, radio states: a transmitter ramps down before it receives.
        radio.CRCINIT.write(.{ .CRCINIT = 0 });
        radio.SHORTS.write(.{ .RXREADY_START = .Enabled, .END_DISABLE = .Enabled, .ADDRESS_RSSISTART = .Enabled });
        const opened = cycles();
        while (true) {
            radio.EVENTS_ADDRESS.write_raw(0);
            radio.EVENTS_DISABLED.write_raw(0);
            radio.TASKS_RXEN.write_raw(1);
            const sfd = wait(&radio.EVENTS_ADDRESS, begin, ack_wait_us -| cycles_to_us(cycles() -% opened)) orelse {
                stop();
                return result;
            };
            const ended = wait(&radio.EVENTS_DISABLED, begin, frame_limit_us) != null;
            barrier();
            if (ended and radio.CRCSTATUS.raw & 1 != 0 and packet[0] >= plan.fcs_len) {
                const bytes = packet[1..][0..@min(packet[0] - plan.fcs_len, result.ack.len)];
                const answers = if (plan.answer(bytes, sequence)) |answer| answer.index == 0 else false;
                if (answers) {
                    result.ack_sfd = sfd;
                    result.ack_len = bytes.len;
                    @memcpy(result.ack[0..bytes.len], bytes);
                    result.rssi = -@as(i8, @intCast(radio.RSSISAMPLE.raw & 0x7f));
                    result.disturbed = false;
                    return result;
                }
            }
            result.disturbed = true;
            if (!ended) {
                stop();
                return result;
            }
        }
    }

    fn stop() void {
        radio.TASKS_DISABLE.write_raw(1);
        _ = wait(&radio.EVENTS_DISABLED, cycles(), 100);
    }

    /// When the event came, from `begin`, or null after the limit.
    fn wait(event: anytype, begin: u32, limit_us: u32) ?u32 {
        const entered = cycles();
        while (true) {
            const now = cycles();
            if (event.raw != 0) return cycles_to_us(now -% begin);
            if (cycles_to_us(now -% entered) >= limit_us) return null;
        }
    }

    fn barrier() void {
        asm volatile ("dmb" ::: .{ .memory = true });
    }
};
