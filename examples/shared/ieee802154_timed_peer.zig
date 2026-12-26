//! Air protocol between the ESP timed 802.15.4 self-test (the DUT) and its
//! nRF52840 reference. The DUT sends a plan of frames and energy scans; the
//! peer runs it, logs what it sent, heard and scanned, and returns the log on
//! request. Plan and log times count from the end of the plan command's SFD.
const std = @import("std");

pub const channel = 25;
/// The second window's channel; like 25, between the usual Wi-Fi channels.
pub const second_channel = 20;
pub const pan = 0x1234;
pub const dut = 1;
pub const peer = 3;

pub const fcs_len = 2;
pub const max_frame_len = 125;
pub const header_len = 12;
/// A frame's MAC header, magic, operation and token.
pub const reference_len = header_len + 1;
pub const max_steps = 6;
pub const log_capacity = 64;
pub const entries_per_frame = 14;

pub const Op = enum(u8) { plan = 'P', query = 'Q', entries = 'E', finish = 'F', reference = 'R', launch = 'D', _ };

pub const Step = struct {
    kind: enum(u8) { send, scan } = .send,
    /// The first action's sequence number; later ones count up.
    sequence: u8,
    count: u8 = 1,
    delay_us: u32,
    spacing_us: u32 = 0,
    channel: u8 = channel,
    /// Frame length without the FCS.
    len: u8 = reference_len,
    ack: bool = false,
    /// Scan length.
    duration_us: u16 = 0,
    /// A frame's TX power. Null: the peer's own. Sent in the place of a scan's
    /// length.
    power_dbm: ?i8 = null,

    const size = 16;
};

pub const Plan = struct {
    token: u8,
    steps: [max_steps]Step = undefined,
    len: u8 = 0,

    pub fn init(token: u8, steps: []const Step) Plan {
        var plan: Plan = .{ .token = token, .len = @intCast(steps.len) };
        @memcpy(plan.steps[0..steps.len], steps);
        return plan;
    }

    /// When the last action starts.
    pub fn duration_us(self: *const Plan) u32 {
        var end: u32 = 0;
        for (self.steps[0..self.len]) |step| end = @max(end, step.delay_us + (step.count - 1) * step.spacing_us);
        return end;
    }
};

pub const Kind = enum(u8) {
    sent,
    acked,
    no_ack,
    send_failed,
    heard,
    scan,
    _,
};

pub const Entry = struct {
    kind: Kind,
    sequence: u8,
    /// End of the frame's SFD, or the start of the scan.
    at_us: u32,
    /// RSSI, or the scan's peak, in dBm.
    dbm: i8 = 0,

    const size = 7;
};

pub const Command = union(enum) {
    plan: Plan,
    query: struct { token: u8, first: u8 },
    /// `undecided`: checks whose measurement did not resolve their limit.
    finish: struct { passed: u16, failed: u16, undecided: u16 },
};

pub const Entries = struct {
    token: u8,
    total: u8,
    first: u8,
    items: [entries_per_frame]Entry = undefined,
    len: u8 = 0,
};

fn write_header(out: []u8, source: u16, destination: u16, sequence: u8, ack: bool, op: Op) void {
    out[0..header_len].* = .{
        if (ack) 0x61 else 0x41,     0x88,
        sequence,                    @truncate(pan),
        pan >> 8,                    @truncate(destination),
        @truncate(destination >> 8), @truncate(source),
        @truncate(source >> 8),      'T',
        'L',                         @backingInt(op),
    };
}

fn operation(bytes: []const u8, source: u16) ?Op {
    if (bytes.len < header_len or !std.mem.eql(u8, bytes[9..11], "TL")) return null;
    if (std.mem.readInt(u16, bytes[7..9], .little) != source) return null;
    return @fromBackingInt(bytes[11]);
}

/// Encode a DUT command. It asks for an ACK.
pub fn encode_command(out: *[max_frame_len]u8, sequence: u8, command: *const Command) []const u8 {
    write_header(out, dut, peer, sequence, true, switch (command.*) {
        .plan => .plan,
        .query => .query,
        .finish => .finish,
    });
    const body = out[header_len..];
    switch (command.*) {
        .plan => |*plan| {
            body[0..2].* = .{ plan.token, plan.len };
            for (plan.steps[0..plan.len], 0..) |step, i| {
                const raw = body[2 + i * Step.size ..][0..Step.size];
                raw[0..6].* = .{ @backingInt(step.kind), step.sequence, step.count, step.channel, step.len, @intFromBool(step.ack) };
                std.mem.writeInt(u32, raw[6..10], step.delay_us, .little);
                std.mem.writeInt(u32, raw[10..14], step.spacing_us, .little);
                const power: u16 = if (step.power_dbm) |dbm| 0x100 | @as(u16, @as(u8, @bitCast(dbm))) else 0;
                std.mem.writeInt(u16, raw[14..16], if (step.kind == .send) power else step.duration_us, .little);
            }
            return out[0 .. header_len + 2 + @as(usize, plan.len) * Step.size];
        },
        .query => |query| {
            body[0..2].* = .{ query.token, query.first };
            return out[0 .. header_len + 2];
        },
        .finish => |totals| {
            std.mem.writeInt(u16, body[0..2], totals.passed, .little);
            std.mem.writeInt(u16, body[2..4], totals.failed, .little);
            std.mem.writeInt(u16, body[4..6], totals.undecided, .little);
            return out[0 .. header_len + 6];
        },
    }
}

/// Null for anything but a well-formed command from the DUT.
pub fn decode_command(bytes: []const u8) ?Command {
    const op = operation(bytes, dut) orelse return null;
    const body = bytes[header_len..];
    switch (op) {
        .plan => {
            if (body.len < 2) return null;
            const len = body[1];
            if (len == 0 or len > max_steps or body.len != 2 + @as(usize, len) * Step.size) return null;
            var plan: Plan = .{ .token = body[0], .len = len };
            for (plan.steps[0..len], 0..) |*step, i| {
                const raw = body[2 + i * Step.size ..][0..Step.size];
                step.* = .{
                    .kind = switch (raw[0]) {
                        0 => .send,
                        1 => .scan,
                        else => return null,
                    },
                    .sequence = raw[1],
                    .count = raw[2],
                    .channel = raw[3],
                    .len = raw[4],
                    .ack = raw[5] != 0,
                    .delay_us = std.mem.readInt(u32, raw[6..10], .little),
                    .spacing_us = std.mem.readInt(u32, raw[10..14], .little),
                };
                const last = std.mem.readInt(u16, raw[14..16], .little);
                switch (step.kind) {
                    .send => if (last & 0x100 != 0) {
                        step.power_dbm = @bitCast(@as(u8, @truncate(last)));
                    },
                    .scan => step.duration_us = last,
                }
                if (step.count == 0 or step.len < reference_len or step.len > max_frame_len) return null;
            }
            return .{ .plan = plan };
        },
        .query => return if (body.len == 2) .{ .query = .{ .token = body[0], .first = body[1] } } else null,
        .finish => return if (body.len == 6) .{ .finish = .{
            .passed = std.mem.readInt(u16, body[0..2], .little),
            .failed = std.mem.readInt(u16, body[2..4], .little),
            .undecided = std.mem.readInt(u16, body[4..6], .little),
        } } else null,
        else => return null,
    }
}

pub fn encode_entries(out: *[max_frame_len]u8, sequence: u8, token: u8, log: []const Entry, first: u8) []const u8 {
    write_header(out, peer, dut, sequence, true, .entries);
    const start = @min(first, log.len);
    const items = log[start..@min(log.len, start + entries_per_frame)];
    const body = out[header_len..];
    body[0..4].* = .{ token, @intCast(log.len), @intCast(start), @intCast(items.len) };
    for (items, 0..) |entry, i| {
        const raw = body[4 + i * Entry.size ..][0..Entry.size];
        raw[0..2].* = .{ @backingInt(entry.kind), entry.sequence };
        std.mem.writeInt(u32, raw[2..6], entry.at_us, .little);
        raw[6] = @bitCast(entry.dbm);
    }
    return out[0 .. header_len + 4 + items.len * Entry.size];
}

pub fn decode_entries(bytes: []const u8) ?Entries {
    if (operation(bytes, peer) != .entries) return null;
    const body = bytes[header_len..];
    if (body.len < 4) return null;
    const len = body[3];
    if (len > entries_per_frame or body.len != 4 + @as(usize, len) * Entry.size) return null;
    var result: Entries = .{ .token = body[0], .total = body[1], .first = body[2], .len = len };
    if (result.total > log_capacity) return null;
    for (result.items[0..len], 0..) |*entry, i| {
        const raw = body[4 + i * Entry.size ..][0..Entry.size];
        entry.* = .{
            .kind = @fromBackingInt(raw[0]),
            .sequence = raw[1],
            .at_us = std.mem.readInt(u32, raw[2..6], .little),
            .dbm = @bitCast(raw[6]),
        };
    }
    return result;
}

/// A frame the peer sends for a plan. One that asks for an ACK is addressed
/// to the DUT, the others are broadcast.
pub fn encode_reference(out: *[max_frame_len]u8, sequence: u8, token: u8, len: u8, ack: bool) []const u8 {
    write_header(out, peer, if (ack) dut else 0xffff, sequence, ack, .reference);
    out[header_len] = token;
    for (out[reference_len..len], reference_len..) |*byte, i| byte.* = sequence ^ @as(u8, @intCast(i));
    return out[0..len];
}

/// The sequence number of this plan's reference frame.
pub fn decode_reference(bytes: []const u8, token: u8) ?u8 {
    if (operation(bytes, peer) != .reference or bytes.len < reference_len or bytes[header_len] != token) return null;
    return bytes[2];
}

/// An unsecured timed frame of the DUT.
pub fn encode_launch(sequence: u8) [header_len]u8 {
    var out: [header_len]u8 = undefined;
    write_header(&out, dut, 0xffff, sequence, false, .launch);
    return out;
}

/// A frame of the DUT for `destination`, `len` bytes long without its FCS.
pub fn encode_probe(out: *[max_frame_len]u8, sequence: u8, destination: u16, len: u8, ack: bool) []const u8 {
    write_header(out, dut, destination, sequence, ack, .launch);
    for (out[header_len..len], header_len..) |*byte, i| byte.* = sequence ^ @as(u8, @intCast(i));
    return out[0..len];
}

/// The sequence number of a DUT frame that is not a command. Version 2
/// frames with short addresses and one PAN keep the source at the same place.
pub fn dut_sequence(bytes: []const u8) ?u8 {
    if (bytes.len < 9 or bytes[0] & 0x07 != 1) return null;
    if (std.mem.readInt(u16, bytes[3..5], .little) != pan or std.mem.readInt(u16, bytes[7..9], .little) != dut) return null;
    if (operation(bytes, dut)) |op| switch (op) {
        .plan, .query, .finish => return null,
        else => {},
    };
    return bytes[2];
}

/// Yields a plan's actions in time order.
pub const Schedule = struct {
    plan: Plan,
    done: [max_steps]u8 = @splat(0),

    pub const Action = struct { step: Step, sequence: u8, at_us: u32 };

    fn earliest(self: *const Schedule) ?struct { usize, u32 } {
        var best: ?struct { usize, u32 } = null;
        for (self.plan.steps[0..self.plan.len], 0..) |step, i| {
            if (self.done[i] == step.count) continue;
            const at = step.delay_us +% @as(u32, self.done[i]) *% step.spacing_us;
            if (best == null or at < best.?[1]) best = .{ i, at };
        }
        return best;
    }

    pub fn next(self: *const Schedule) ?Action {
        const index, const at = self.earliest() orelse return null;
        const step = self.plan.steps[index];
        return .{ .step = step, .sequence = step.sequence +% self.done[index], .at_us = at };
    }

    pub fn advance(self: *Schedule) void {
        if (self.earliest()) |best| self.done[best[0]] += 1;
    }
};

/// The suite's name in the peer's console lines.
pub const peer_suite = "ieee802154_timed_peer";
/// Queue a planned frame this long before its SFD: well over the driver's
/// launch lead, and short enough that a new plan soon replaces an old one.
pub const queue_lead_us = 3_000;
const report_period_us = 2_000_000;

/// The peer: runs the DUT's plans on `Radio`, the 802.15.4 radio interface or
/// a host model with its calls.
pub fn Peer(comptime Radio: type) type {
    return struct {
        const Self = @This();

        radio: Radio,
        schedule: ?Schedule = null,
        /// End of the plan command's SFD.
        epoch: u64 = 0,
        token: u8 = 0,
        log: [log_capacity]Entry = undefined,
        logged: u8 = 0,
        busy: Busy = .none,
        query: ?u8 = null,
        sequence: u8 = 0,
        failures: u32 = 0,
        totals: ?@FieldType(Command, "finish") = null,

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

        pub fn step(self: *Self, serial: anytype) void {
            self.service() catch |err| {
                // Mid-ACK the driver refuses new work: the next step tries again.
                if (err != error.Busy) self.failures += 1;
            };
            self.report(serial);
        }

        pub fn service(self: *Self) !void {
            while (self.radio.poll()) |event| switch (event) {
                .rx => |rx| if (rx.fcs_ok) self.received(rx),
                .tx_started => |started| if (self.busy == .send) {
                    self.busy.send.sfd = started.timestamp_us;
                },
                .tx_done => |done| {
                    if (self.busy == .send) {
                        const sent = self.busy.send;
                        const kind: Kind = switch (done.status) {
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
                    var buffer: [max_frame_len]u8 = undefined;
                    const bytes = encode_reference(&buffer, action.sequence, self.token, action.step.len, action.step.ack);
                    try self.radio.transmit(&.{
                        .bytes = bytes,
                        .channel = action.step.channel,
                        .csma_ca = false,
                        .max_frame_retries = 0,
                        .tx_power = action.step.power_dbm,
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

        fn listen(self: *Self) !void {
            self.busy = .none;
            try self.radio.receive(channel);
        }

        fn received(self: *Self, rx: anytype) void {
            const stamp = rx.timestamp_us orelse {
                self.failures += 1;
                return;
            };
            if (decode_command(rx.bytes)) |command| switch (command) {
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
            } else if (dut_sequence(rx.bytes)) |sequence| {
                self.record(self.token, .heard, sequence, stamp, rx.rssi);
            }
        }

        fn record(self: *Self, token: u8, kind: Kind, sequence: u8, at: u64, dbm: i8) void {
            if (token != self.token or self.logged == self.log.len) return;
            self.log[self.logged] = .{ .kind = kind, .sequence = sequence, .at_us = @truncate(at -% self.epoch), .dbm = dbm };
            self.logged += 1;
        }

        fn reply(self: *Self, first: u8) !void {
            self.sequence +%= 1;
            var buffer: [max_frame_len]u8 = undefined;
            const bytes = encode_entries(&buffer, self.sequence, self.token, self.log[0..self.logged], first);
            try self.radio.transmit(&.{ .bytes = bytes, .channel = channel, .csma_ca = false });
            self.busy = .reply;
            self.query = null;
        }

        /// Never blocks: a plan's deadlines come first.
        fn report(self: *Self, serial: anytype) void {
            if (self.written == self.len) {
                const now = self.radio.now_us();
                if (self.schedule != null or now < self.next_report_us) return;
                self.next_report_us = now + report_period_us;
                const line = if (self.totals) |totals|
                    std.fmt.bufPrint(&self.line, "SELFTEST {s} DONE pass={d} fail={d} no_verdict={d} radio_errors={d}\r\n", .{
                        peer_suite, totals.passed, totals.failed + self.failures, totals.undecided, self.failures,
                    })
                else
                    std.fmt.bufPrint(&self.line, "SELFTEST {s} READY channel={d} radio_errors={d}\r\n", .{ peer_suite, channel, self.failures });
                self.len = (line catch return).len;
                self.written = 0;
            }
            self.written += serial.write(self.line[self.written..self.len]);
            _ = serial.flush();
        }
    };
}

const expect = std.testing.expect;
const expectEqual = std.testing.expectEqual;

test "commands survive encoding and foreign frames decode to nothing" {
    const steps = [_]Step{
        .{ .sequence = 7, .count = 17, .delay_us = 30_000, .spacing_us = 10_000 },
        .{ .kind = .scan, .sequence = 0x40, .count = 3, .delay_us = 100_000, .spacing_us = 5_000, .channel = second_channel, .duration_us = 3_000 },
        .{ .sequence = 9, .delay_us = 1 << 20, .len = 40, .ack = true },
        .{ .sequence = 10, .delay_us = 1 << 19, .power_dbm = -20 },
    };
    var buffer: [max_frame_len]u8 = undefined;
    const plan: Command = .{ .plan = .init(0xa5, &steps) };
    const bytes = encode_command(&buffer, 3, &plan);
    const decoded = decode_command(bytes).?.plan;
    try expectEqual(0xa5, decoded.token);
    try std.testing.expectEqualSlices(Step, &steps, decoded.steps[0..decoded.len]);
    try expectEqual(1 << 20, decoded.duration_us());
    try expect(bytes[0] & 0x20 != 0);
    try expectEqual(null, decode_command(bytes[0 .. bytes.len - 1]));
    buffer[7] = peer;
    try expectEqual(null, decode_command(bytes));

    const query = decode_command(encode_command(&buffer, 4, &.{ .query = .{ .token = 1, .first = 28 } })).?.query;
    try expectEqual(28, query.first);
    const totals = decode_command(encode_command(&buffer, 5, &.{ .finish = .{ .passed = 300, .failed = 2, .undecided = 260 } })).?.finish;
    try expectEqual(300, totals.passed);
    try expectEqual(2, totals.failed);
    try expectEqual(260, totals.undecided);
}

test "a full plan fits one frame" {
    var buffer: [max_frame_len]u8 = undefined;
    const steps: [max_steps]Step = @splat(.{ .sequence = 1, .delay_us = 1 });
    try expect(encode_command(&buffer, 0, &.{ .plan = .init(1, &steps) }).len <= max_frame_len);
}

test "the log pages through frames" {
    var log: [entries_per_frame + 2]Entry = undefined;
    for (&log, 0..) |*entry, i| entry.* = .{ .kind = .heard, .sequence = @intCast(i), .at_us = @intCast(i * 70_000), .dbm = -40 };
    var buffer: [max_frame_len]u8 = undefined;
    const first = decode_entries(encode_entries(&buffer, 1, 9, &log, 0)).?;
    try expectEqual(entries_per_frame, first.len);
    try expectEqual(log.len, first.total);
    const rest = decode_entries(encode_entries(&buffer, 1, 9, &log, entries_per_frame)).?;
    try std.testing.expectEqualSlices(Entry, log[entries_per_frame..], rest.items[0..rest.len]);
    try expectEqual(0, decode_entries(encode_entries(&buffer, 1, 9, &log, 200)).?.len);
    try expectEqual(null, decode_command(encode_entries(&buffer, 1, 9, &log, 0)));
}

test "a reference frame carries its plan's token and length" {
    var buffer: [max_frame_len]u8 = undefined;
    const bytes = encode_reference(&buffer, 0x31, 8, 13, true);
    try expectEqual(13, bytes.len);
    try expectEqual(0x31, decode_reference(bytes, 8));
    try expectEqual(null, decode_reference(bytes, 9));
    try expectEqual(null, dut_sequence(bytes));
}

test "DUT launches count as heard, secured or not, and commands do not" {
    try expectEqual(5, dut_sequence(&encode_launch(5)));
    var probe: [max_frame_len]u8 = undefined;
    for ([_]u8{ header_len, max_frame_len }) |len| {
        const bytes = encode_probe(&probe, 6, peer, len, true);
        try expectEqual(len, bytes.len);
        try expect(bytes[0] & 0x20 != 0);
        try expectEqual(peer, std.mem.readInt(u16, bytes[5..7], .little));
        try expectEqual(6, dut_sequence(bytes));
    }
    const secured = [_]u8{ 0x49, 0xa8, 77, 0x34, 0x12, peer, 0, dut, 0, 0x0d, 1, 0, 0, 0, 1, 0xaa, 0, 0, 0, 0 };
    try expectEqual(77, dut_sequence(&secured));
    var buffer: [max_frame_len]u8 = undefined;
    try expectEqual(null, dut_sequence(encode_command(&buffer, 5, &.{ .query = .{ .token = 0, .first = 0 } })));
}

test "a schedule interleaves steps in time order" {
    var schedule: Schedule = .{ .plan = .init(1, &.{
        .{ .sequence = 10, .count = 2, .delay_us = 100, .spacing_us = 100 },
        .{ .kind = .scan, .sequence = 20, .delay_us = 150 },
    }) };
    for ([_]struct { u8, u32 }{ .{ 10, 100 }, .{ 20, 150 }, .{ 11, 200 } }) |expected| {
        const action = schedule.next().?;
        try expectEqual(expected[0], action.sequence);
        try expectEqual(expected[1], action.at_us);
        schedule.advance();
    }
    try expectEqual(null, schedule.next());
}
