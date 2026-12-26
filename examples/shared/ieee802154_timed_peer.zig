//! Air protocol between the ESP timed 802.15.4 self-tests (the DUT) and their
//! nRF52840 reference. The DUT sends a plan of frames and energy scans; the
//! peer runs it, logs what it sent, heard and scanned, and returns the log on
//! request. Plan and log times count from the end of the plan command's SFD.
//!
//! A plan can also send frames that the DUT has written, its templates, and the
//! peer returns the bytes of every ACK and DUT frame in its log. It does not
//! judge them, and needs no key. An ACK that its driver would not match, such as
//! one without a sequence number, it can still hear and log.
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
pub const template_slots = 4;
/// Bytes of a template that its command carries. The rest is a pattern.
pub const max_prefix_len = 48;

pub const Op = enum(u8) { plan = 'P', query = 'Q', entries = 'E', finish = 'F', reference = 'R', launch = 'D', template = 'T', fetch = 'C', capture = 'B', _ };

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
    /// Send this template instead of a reference frame. It has its own length
    /// and its own ACK request. With `ack`, log every ACK on air after it as
    /// `overheard`, for a template whose ACK the peer's driver does not wait for.
    template: ?u8 = null,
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
    /// An ACK on air after the template with this sequence number.
    overheard,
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

/// A frame that the DUT writes for the peer to send. The peer sets its sequence
/// number and nothing else. A frame that suppresses it has it in the last octet.
pub const Template = struct {
    slot: u8,
    /// Frame length without the FCS.
    len: u8,
    prefix: [max_prefix_len]u8 = undefined,
    prefix_len: u8,

    pub fn init(slot: u8, len: u8, prefix: []const u8) Template {
        var template: Template = .{ .slot = slot, .len = len, .prefix_len = @intCast(prefix.len) };
        @memcpy(template.prefix[0..prefix.len], prefix);
        return template;
    }

    /// The frame with this sequence number.
    pub fn write(self: *const Template, out: *[max_frame_len]u8, sequence: u8) []const u8 {
        for (out, 0..) |*byte, i| byte.* = @truncate(i);
        @memcpy(out[0..self.prefix_len], self.prefix[0..self.prefix_len]);
        const suppressed = out[1] & 0x31 == 0x21;
        out[if (suppressed) self.len - 1 else 2] = sequence;
        return out[0..self.len];
    }

    fn is_valid(self: *const Template) bool {
        return self.slot < template_slots and self.len >= 3 and self.len <= max_frame_len and self.prefix_len <= self.len;
    }
};

/// Part of the frame that belongs to a log entry: the ACK that an `acked` entry
/// got or an `overheard` one means, or the DUT frame that a `heard` one means.
pub const Capture = struct {
    token: u8,
    index: u8,
    /// Of the whole frame, without the FCS. Zero if there is none.
    total: u8,
    offset: u8,
    /// End of the captured frame's SFD.
    at_us: u32,
    bytes: [chunk]u8 = undefined,
    len: u8 = 0,

    pub const chunk = 100;
    const fixed_len = 8;
};

pub const Command = union(enum) {
    template: Template,
    /// Read a `Capture` of the log entry at `index`.
    fetch: struct { token: u8, index: u8, offset: u8 },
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
        .template => .template,
        .fetch => .fetch,
    });
    const body = out[header_len..];
    switch (command.*) {
        .plan => |*plan| {
            body[0..2].* = .{ plan.token, plan.len };
            for (plan.steps[0..plan.len], 0..) |step, i| {
                const raw = body[2 + i * Step.size ..][0..Step.size];
                raw[0..6].* = .{ @backingInt(step.kind), step.sequence, step.count, step.channel, step.len, @as(u8, @intFromBool(step.ack)) | (if (step.template) |slot| slot + 1 else 0) << 1 };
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
        .template => |*template| {
            body[0..3].* = .{ template.slot, template.len, template.prefix_len };
            @memcpy(body[3..][0..template.prefix_len], template.prefix[0..template.prefix_len]);
            return out[0 .. header_len + 3 + @as(usize, template.prefix_len)];
        },
        .fetch => |fetch| {
            body[0..3].* = .{ fetch.token, fetch.index, fetch.offset };
            return out[0 .. header_len + 3];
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
                    .ack = raw[5] & 1 != 0,
                    .template = if (raw[5] >> 1 == 0) null else (raw[5] >> 1) - 1,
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
                if (step.template) |slot| if (slot >= template_slots) return null;
            }
            return .{ .plan = plan };
        },
        .query => return if (body.len == 2) .{ .query = .{ .token = body[0], .first = body[1] } } else null,
        .finish => return if (body.len == 6) .{ .finish = .{
            .passed = std.mem.readInt(u16, body[0..2], .little),
            .failed = std.mem.readInt(u16, body[2..4], .little),
            .undecided = std.mem.readInt(u16, body[4..6], .little),
        } } else null,
        .template => {
            if (body.len < 3 or body[2] > max_prefix_len or body.len != 3 + @as(usize, body[2])) return null;
            const template: Template = .init(body[0], body[1], body[3..]);
            return if (template.is_valid()) .{ .template = template } else null;
        },
        .fetch => return if (body.len == 3) .{ .fetch = .{ .token = body[0], .index = body[1], .offset = body[2] } } else null,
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

/// The part of `frame` from `offset` on that fits.
pub fn encode_capture(out: *[max_frame_len]u8, sequence: u8, token: u8, index: u8, at_us: u32, frame: []const u8, offset: u8) []const u8 {
    write_header(out, peer, dut, sequence, true, .capture);
    const start = @min(offset, frame.len);
    const bytes = frame[start..@min(frame.len, start + Capture.chunk)];
    const body = out[header_len..];
    body[0..4].* = .{ token, index, @intCast(frame.len), @intCast(start) };
    std.mem.writeInt(u32, body[4..8], at_us, .little);
    @memcpy(body[Capture.fixed_len..][0..bytes.len], bytes);
    return out[0 .. header_len + Capture.fixed_len + bytes.len];
}

pub fn decode_capture(bytes: []const u8) ?Capture {
    if (operation(bytes, peer) != .capture) return null;
    const body = bytes[header_len..];
    if (body.len < Capture.fixed_len) return null;
    const part = body[Capture.fixed_len..];
    const total, const offset = .{ body[2], body[3] };
    if (part.len > Capture.chunk or total > max_frame_len or offset + part.len > total) return null;
    var result: Capture = .{ .token = body[0], .index = body[1], .total = total, .offset = offset, .at_us = std.mem.readInt(u32, body[4..8], .little), .len = @intCast(part.len) };
    @memcpy(result.bytes[0..part.len], part);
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
        .plan, .query, .finish, .template, .fetch => return null,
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
/// From a frame's SFD to after the longest ACK of the longest frame, and before
/// the ESP board asks for the log.
const overhear_us = 8_000;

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
        /// The frame that belongs to the log entry at the same index.
        captures: [log_capacity]Captured = undefined,
        templates: [template_slots]?Template = @splat(null),
        busy: Busy = .none,
        /// ACKs on air until then belong to the template with this sequence number.
        /// The radio is promiscuous and sends no ACK meanwhile.
        overhearing: ?struct { sequence: u8, until: u64 } = null,
        query: ?Query = null,
        sequence: u8 = 0,
        failures: u32 = 0,
        totals: ?@FieldType(Command, "finish") = null,

        next_report_us: u64 = 0,
        line: [160]u8 = undefined,
        len: usize = 0,
        written: usize = 0,

        const Query = union(enum) {
            entries: u8,
            capture: struct { index: u8, offset: u8 },
        };

        const Captured = struct {
            at_us: u32 = 0,
            len: u8 = 0,
            bytes: [max_frame_len]u8 = undefined,

            fn set(self: *Captured, at_us: u32, bytes: []const u8) void {
                self.at_us = at_us;
                self.len = @intCast(bytes.len);
                @memcpy(self.bytes[0..bytes.len], bytes);
            }
        };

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
                        const captured = self.record(sent.token, if (sent.sfd == null) .send_failed else kind, sent.sequence, sent.sfd orelse self.epoch, 0);
                        if (captured) |capture| if (done.ack) |ack| if (ack.timestamp_us) |at| capture.set(self.since_epoch(at), ack.bytes);
                    }
                    try self.listen();
                },
                .energy_scan_done => |peak| {
                    if (self.busy == .scan) {
                        const scan = self.busy.scan;
                        _ = self.record(scan.token, .scan, scan.sequence, scan.start, peak);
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
            if (self.query) |query| return self.reply(query);
            const schedule = if (self.schedule) |*schedule| schedule else return;
            const now = self.radio.now_us();
            const action = schedule.next() orelse {
                if (self.overhearing) |overhearing| if (now < overhearing.until) return;
                self.stop_overhearing();
                self.schedule = null;
                return;
            };
            const at = self.epoch + action.at_us;
            switch (action.step.kind) {
                .send => {
                    if (now + queue_lead_us < at) return;
                    var buffer: [max_frame_len]u8 = undefined;
                    const bytes = if (action.step.template) |slot| bytes: {
                        const template = self.templates[slot] orelse {
                            _ = self.record(self.token, .send_failed, action.sequence, at, 0);
                            schedule.advance();
                            return;
                        };
                        if (action.step.ack) {
                            self.radio.set_promiscuous(true);
                            self.overhearing = .{ .sequence = action.sequence, .until = at + overhear_us };
                        }
                        break :bytes template.write(&buffer, action.sequence);
                    } else encode_reference(&buffer, action.sequence, self.token, action.step.len, action.step.ack);
                    self.radio.transmit(&.{
                        .bytes = bytes,
                        .channel = action.step.channel,
                        .csma_ca = false,
                        .max_frame_retries = 0,
                        .tx_power = action.step.power_dbm,
                        .tx_at_us = at,
                    }) catch |err| {
                        if (err != error.InvalidFrame) return err;
                        // A template that this driver does not send.
                        _ = self.record(self.token, .send_failed, action.sequence, at, 0);
                        schedule.advance();
                        return;
                    };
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

        fn stop_overhearing(self: *Self) void {
            if (self.overhearing != null) self.radio.set_promiscuous(false);
            self.overhearing = null;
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
                    self.stop_overhearing();
                },
                .query => |query| if (query.token == self.token) {
                    self.query = .{ .entries = query.first };
                },
                .finish => |totals| self.totals = totals,
                .template => |template| self.templates[template.slot] = template,
                .fetch => |fetch| if (fetch.token == self.token and fetch.index < self.logged) {
                    self.query = .{ .capture = .{ .index = fetch.index, .offset = fetch.offset } };
                },
            } else if (dut_sequence(rx.bytes)) |sequence| {
                if (self.record(self.token, .heard, sequence, stamp, rx.rssi)) |capture| capture.set(self.since_epoch(stamp), rx.bytes);
            } else if (self.overhearing) |overhearing| {
                if (rx.bytes.len < 2 or rx.bytes[0] & 0x07 != 2) return;
                if (self.record(self.token, .overheard, overhearing.sequence, stamp, rx.rssi)) |capture| capture.set(self.since_epoch(stamp), rx.bytes);
            }
        }

        fn since_epoch(self: *const Self, at: u64) u32 {
            return @truncate(at -% self.epoch);
        }

        /// The new entry's place for a frame, empty. Null if there is no entry.
        fn record(self: *Self, token: u8, kind: Kind, sequence: u8, at: u64, dbm: i8) ?*Captured {
            if (token != self.token or self.logged == self.log.len) return null;
            self.log[self.logged] = .{ .kind = kind, .sequence = sequence, .at_us = self.since_epoch(at), .dbm = dbm };
            const capture = &self.captures[self.logged];
            capture.at_us = 0;
            capture.len = 0;
            self.logged += 1;
            return capture;
        }

        fn reply(self: *Self, query: Query) !void {
            self.sequence +%= 1;
            var buffer: [max_frame_len]u8 = undefined;
            const bytes = switch (query) {
                .entries => |first| encode_entries(&buffer, self.sequence, self.token, self.log[0..self.logged], first),
                .capture => |part| bytes: {
                    const capture = &self.captures[part.index];
                    break :bytes encode_capture(&buffer, self.sequence, self.token, part.index, capture.at_us, capture.bytes[0..capture.len], part.offset);
                },
            };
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

        /// Drop the rest of a line begun for another terminal; later lines are fresh.
        pub fn boundary(self: *Self) void {
            self.written = self.len;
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
        .{ .sequence = 11, .delay_us = 1, .template = 0 },
        .{ .sequence = 12, .delay_us = 1, .template = template_slots - 1, .ack = true },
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

test "a template reaches the peer and is the same frame on both sides" {
    var buffer: [max_frame_len]u8 = undefined;
    const prefix: [max_prefix_len]u8 = @splat(0xee);
    for ([_]Template{ .init(0, 3, &.{ 1, 2 }), .init(template_slots - 1, max_frame_len, &prefix) }) |template| {
        const bytes = encode_command(&buffer, 9, &.{ .template = template });
        try expectEqual(null, dut_sequence(bytes));
        try expectEqual(null, decode_command(bytes[0 .. bytes.len - 1]));
        const decoded = decode_command(bytes).?.template;
        try expectEqual(template.slot, decoded.slot);
        var sent: [max_frame_len]u8 = undefined;
        var expected: [max_frame_len]u8 = undefined;
        try std.testing.expectEqualSlices(u8, template.write(&expected, 0x55), decoded.write(&sent, 0x55));
        try expectEqual(template.len, decoded.write(&sent, 0x55).len);
        try expectEqual(0x55, sent[2]);
    }
    // Version 2 without a sequence number.
    const suppressed: Template = .init(0, 20, &.{ 0x61, 0xa9, 0x34, 0x12 });
    var sent: [max_frame_len]u8 = undefined;
    try expectEqual(0x34, suppressed.write(&sent, 0x55)[2]);
    try expectEqual(0x55, sent[19]);
    for ([_]Template{ .init(template_slots, 20, &.{1}), .init(0, 2, &.{1}), .init(0, max_frame_len + 1, &.{1}), .init(0, 4, &.{ 1, 2, 3, 4, 5 }) }) |template|
        try expectEqual(null, decode_command(encode_command(&buffer, 9, &.{ .template = template })));
    const plan: Plan = .init(1, &.{.{ .sequence = 1, .delay_us = 1, .template = template_slots }});
    try expectEqual(null, decode_command(encode_command(&buffer, 9, &.{ .plan = plan })));
}

test "a captured frame of any length comes back in parts" {
    var frame: [max_frame_len]u8 = undefined;
    for (&frame, 0..) |*byte, i| byte.* = @truncate(i * 7);
    var buffer: [max_frame_len]u8 = undefined;
    for ([_]usize{ 0, 1, Capture.chunk, Capture.chunk + 1, max_frame_len }) |len| {
        var copy: [max_frame_len]u8 = undefined;
        var filled: u8 = 0;
        while (true) {
            const bytes = encode_capture(&buffer, 1, 8, 63, 123_456, frame[0..len], filled);
            try expect(bytes.len <= max_frame_len);
            const part = decode_capture(bytes).?;
            try expectEqual(8, part.token);
            try expectEqual(63, part.index);
            try expectEqual(123_456, part.at_us);
            try expectEqual(len, part.total);
            try expectEqual(filled, part.offset);
            @memcpy(copy[filled..][0..part.len], part.bytes[0..part.len]);
            filled += part.len;
            if (filled == part.total) break;
            try expect(part.len != 0);
        }
        try std.testing.expectEqualSlices(u8, frame[0..len], copy[0..filled]);
    }
    // A part past the frame's end is empty, and one that claims more is no part.
    const past = encode_capture(&buffer, 1, 8, 0, 0, frame[0..10], 200);
    try expectEqual(0, decode_capture(past).?.len);
    const bytes = encode_capture(&buffer, 1, 8, 0, 0, frame[0..10], 0);
    buffer[header_len + 2] = 9;
    try expectEqual(null, decode_capture(bytes));
    const fetch = decode_command(encode_command(&buffer, 4, &.{ .fetch = .{ .token = 1, .index = 2, .offset = 100 } })).?.fetch;
    try expectEqual(100, fetch.offset);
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
