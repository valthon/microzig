//! Reference for the ESP32-C6/H2 `selftest_ieee802154_timed` image: channel
//! 25, PAN 0x1234, short 0x0003. Flash this image, then start the ESP board,
//! in any order. The ESP board sends plans over the air; this image sends and
//! scans on their schedule, stamps every SFD in hardware and returns the log.
//! It repeats a READY line until the ESP board reports its totals, then the
//! DONE line, whose failures include this radio's own errors. The protocol is
//! examples/shared/ieee802154_timed_peer.zig.
const std = @import("std");
const microzig = @import("microzig");
const harness = @import("harness.zig");
const protocol = @import("ieee802154_timed_peer");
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

const suite = "ieee802154_timed_peer";
/// Queue a planned frame this long before its SFD: well over the driver's
/// launch lead, and short enough that a new plan soon replaces an old one.
const queue_lead_us = 3_000;
const report_period_us = 2_000_000;

var hardware: hal.ieee802154.Radio = undefined;

pub fn main() void {
    start() catch |err| {
        harness.check(suite, "init", false, "error={s}", .{@errorName(err)});
        harness.finish(suite);
    };
    var peer: Peer = .{ .radio = hardware.ieee802154_radio() };
    harness.serve_stream(&peer);
}

fn start() !void {
    try hardware.init(.{
        .channel = protocol.channel,
        .pan_id = protocol.pan,
        .short_address = protocol.peer,
        .auto_ack = true,
    });
    const radio = hardware.ieee802154_radio();
    try radio.enable();
    try radio.receive(protocol.channel);
}

const Peer = struct {
    radio: Interface,
    schedule: ?protocol.Schedule = null,
    /// End of the plan command's SFD.
    epoch: u64 = 0,
    token: u8 = 0,
    log: [protocol.log_capacity]protocol.Entry = undefined,
    logged: u8 = 0,
    busy: Busy = .none,
    query: ?u8 = null,
    sequence: u8 = 0,
    failures: u32 = 0,
    totals: ?@FieldType(protocol.Command, "finish") = null,

    next_report_us: u64 = 0,
    line: [160]u8 = undefined,
    len: usize = 0,
    written: usize = 0,

    const Busy = union(enum) {
        none,
        reply,
        send: struct { token: u8, sequence: u8, sfd: ?u64 = null },
        scan: struct { token: u8, sequence: u8, start: u64 },
    };

    pub fn step(self: *Peer, serial: anytype) void {
        self.service() catch |err| {
            // Mid-ACK the driver refuses new work: the next step tries again.
            if (err != error.Busy) self.failures += 1;
        };
        self.report(serial);
    }

    fn service(self: *Peer) !void {
        while (self.radio.poll()) |event| switch (event) {
            .rx => |rx| if (rx.fcs_ok) self.heard(rx),
            .tx_started => |started| if (self.busy == .send) {
                self.busy.send.sfd = started.timestamp_us;
            },
            .tx_done => |done| {
                if (self.busy == .send) {
                    const sent = self.busy.send;
                    const kind: protocol.Kind = switch (done.status) {
                        .sent => .sent,
                        .acked => .acked,
                        .no_ack => .no_ack,
                        else => .send_failed,
                    };
                    // Without its SFD capture the frame is no reference.
                    self.record(sent.token, if (sent.sfd == null) .send_failed else kind, sent.sequence, sent.sfd orelse self.epoch, 0);
                }
                try self.listen();
            },
            .energy_scan_done => |peak| {
                if (self.busy == .scan) {
                    const scan = self.busy.scan;
                    self.record(scan.token, .scan, scan.sequence, scan.start, peak);
                }
                try self.listen();
            },
            .energy_scan_failed => |err| {
                try self.listen();
                return err;
            },
            .fault => return error.HardwareFault,
            .rx_error, .cca_done => {},
        };
        if (self.busy != .none) return;
        if (self.query) |first| return self.reply(first);
        const schedule = if (self.schedule) |*schedule| schedule else return;
        const action = schedule.next() orelse {
            self.schedule = null;
            return;
        };
        const at = self.epoch + action.at_us;
        const now = self.radio.now_us();
        switch (action.step.kind) {
            .send => {
                if (now + queue_lead_us < at) return;
                var buffer: [protocol.max_frame_len]u8 = undefined;
                const bytes = protocol.encode_reference(&buffer, action.sequence, self.token, action.step.len, action.step.ack);
                try self.radio.transmit(&.{
                    .bytes = bytes,
                    .channel = action.step.channel,
                    .csma_ca = false,
                    .max_frame_retries = 0,
                    .tx_at_us = at,
                });
                schedule.advance();
                self.busy = .{ .send = .{ .token = self.token, .sequence = action.sequence } };
            },
            .scan => {
                if (now < at) return;
                try self.radio.energy_scan(action.step.channel, action.step.duration_us);
                schedule.advance();
                self.busy = .{ .scan = .{ .token = self.token, .sequence = action.sequence, .start = now } };
            },
        }
    }

    fn listen(self: *Peer) !void {
        self.busy = .none;
        try self.radio.receive(protocol.channel);
    }

    fn heard(self: *Peer, rx: Interface.RxFrame) void {
        const stamp = rx.timestamp_us orelse {
            self.failures += 1;
            return;
        };
        if (protocol.decode_command(rx.bytes)) |command| switch (command) {
            .plan => |plan| {
                // A plan after the totals is a new run of the ESP image.
                if (self.totals != null) {
                    self.totals = null;
                    self.failures = 0;
                }
                self.schedule = .{ .plan = plan };
                self.epoch = stamp;
                self.token = plan.token;
                self.logged = 0;
                self.query = null;
            },
            .query => |query| if (query.token == self.token) {
                self.query = query.first;
            },
            .finish => |totals| self.totals = totals,
        } else if (protocol.dut_sequence(rx.bytes)) |sequence| {
            self.record(self.token, .heard, sequence, stamp, rx.rssi);
        }
    }

    fn record(self: *Peer, token: u8, kind: protocol.Kind, sequence: u8, at: u64, dbm: i8) void {
        if (token != self.token or self.logged == self.log.len) return;
        self.log[self.logged] = .{ .kind = kind, .sequence = sequence, .at_us = @truncate(at -% self.epoch), .dbm = dbm };
        self.logged += 1;
    }

    fn reply(self: *Peer, first: u8) !void {
        self.sequence +%= 1;
        var buffer: [protocol.max_frame_len]u8 = undefined;
        const bytes = protocol.encode_entries(&buffer, self.sequence, self.token, self.log[0..self.logged], first);
        try self.radio.transmit(&.{ .bytes = bytes, .channel = protocol.channel, .csma_ca = false });
        self.busy = .reply;
        self.query = null;
    }

    /// Never blocks: a plan's deadlines come first.
    fn report(self: *Peer, serial: anytype) void {
        if (self.written == self.len) {
            const now = self.radio.now_us();
            if (self.schedule != null or now < self.next_report_us) return;
            self.next_report_us = now + report_period_us;
            const line = if (self.totals) |totals|
                std.fmt.bufPrint(&self.line, "SELFTEST {s} DONE pass={d} fail={d} no_verdict={d} radio_errors={d}\r\n", .{
                    suite, totals.passed, totals.failed + self.failures, totals.undecided, self.failures,
                })
            else
                std.fmt.bufPrint(&self.line, "SELFTEST {s} READY channel={d} radio_errors={d}\r\n", .{ suite, protocol.channel, self.failures });
            self.len = (line catch return).len;
            self.written = 0;
        }
        self.written += serial.write(self.line[self.written..self.len]);
        _ = serial.flush();
    }
};
