//! What the two boards of the IEEE 802.15.4 self-test say to each other, and the
//! frames that they test with. Pure: both images and the host tests use it.
//!
//! The EFR32MG24 leads. It sends a task: a script of frames that the peer sends at
//! given times, and how the peer acknowledges. The peer runs the script and keeps
//! what it heard. The EFR32MG24 fetches that and judges. Control frames are plain
//! data frames without an ACK, so nothing under test helps them along. A lost one
//! is asked for again, and every answer names the session and the trial, so an
//! answer from before a reset or from another trial counts for nothing.
const std = @import("std");
const mac = @import("microzig").drivers.ieee802154;
const Interface = @import("microzig").drivers.base.IEEE802154_Radio;

pub const Header = mac.frame.Header;
pub const Kind = mac.frame.FrameType;

pub const channel = 25;
pub const other_channel = 26;
pub const pan = 0x4d47;
pub const other_pan = 0x4d48;

pub const dut_extended = "MG24test".*;
pub const peer_extended = "nRF-peer".*;
pub const key_index = 1;
/// Test values, with nothing to protect.
pub const key = "802.15.4 selftst".*;
/// Of a node that is not part of the network.
pub const other_key = "another test key".*;

/// PHR, preamble and SFD, and one octet, at 250 kb/s.
pub const octet_us = 32;
pub const max_frame_len = Interface.max_frame_len;
pub const fcs_len = Interface.fcs_len;

/// Sequence numbers tell the frames of a trial apart. Control frames have zero.
pub const peer_sequence = 0x10;
pub const dut_sequence = 0x80;

/// Who a frame names as its receiver or sender.
pub const Party = enum(u4) {
    none,
    dut,
    dut_extended,
    /// The address that the EFR32MG24 takes when a trial moves it.
    dut_moved,
    dut_moved_extended,
    peer,
    peer_extended,
    /// Children: the first has a frame waiting at the EFR32MG24.
    child,
    child_extended,
    other_child,
    broadcast,
    nobody,

    /// One that a frame can wait for.
    pub fn is_child(self: Party) bool {
        return switch (self) {
            .child, .child_extended, .other_child => true,
            else => false,
        };
    }

    pub fn address(self: Party) ?Interface.Address {
        return switch (self) {
            .none => null,
            .dut => .{ .short = 0x0024 },
            .dut_extended => .{ .extended = dut_extended },
            .dut_moved => .{ .short = 0x0025 },
            .dut_moved_extended => .{ .extended = "MG24move".* },
            .peer => .{ .short = 0x0003 },
            .peer_extended => .{ .extended = peer_extended },
            .child => .{ .short = 0x0031 },
            .child_extended => .{ .extended = "child-31".* },
            .other_child => .{ .short = 0x0032 },
            .broadcast => .{ .short = 0xffff },
            .nobody => .{ .short = 0x0033 },
        };
    }

    pub fn short(self: Party) u16 {
        return self.address().?.short;
    }
};

/// A test frame in short form. `build` writes it out.
pub const Frame = packed struct(u72) {
    kind: Kind = .data,
    version: u2 = 0,
    /// Security level, or none.
    level: u3 = 0,
    ack_request: bool = true,
    to: Party = .dut,
    from: Party = .peer,
    other_destination_pan: bool = false,
    other_source_pan: bool = false,
    no_sequence: bool = false,
    /// A command that is no Data Request.
    association: bool = false,
    _: u5 = 0,
    sequence: u8 = 0,
    /// Octets of the payload behind the command identifier.
    len: u7 = 0,
    counter: u32 = 0,

    pub const Layout = struct {
        len: usize,
        /// The security control octet.
        aux: usize,
        payload: usize,
        /// Start of the MIC.
        end: usize,
    };

    /// The whole frame without FCS, not encrypted, with zeros for the MIC.
    pub fn build(self: Frame, out: *[max_frame_len]u8) Layout {
        const to = self.to.address();
        const from = self.from.address();
        const both = to != null and from != null;
        const long = both and to.? == .extended and from.? == .extended;
        const compressed = both and !self.other_source_pan and !(self.version == 2 and long);
        const secured = self.level != 0;
        var control: u16 = @backingInt(self.kind);
        control |= @as(u16, @intFromBool(secured)) << 3;
        control |= @as(u16, @intFromBool(self.ack_request)) << 5;
        control |= @as(u16, @intFromBool(compressed)) << 6;
        control |= @as(u16, @intFromBool(self.no_sequence)) << 8;
        control |= mode(to) << 10;
        control |= @as(u16, self.version) << 12;
        control |= mode(from) << 14;

        var writer: Writer = .{ .out = out };
        writer.int(u16, control);
        if (!self.no_sequence) writer.int(u8, self.sequence);
        if (to != null) writer.int(u16, if (self.other_destination_pan) other_pan else pan);
        writer.address(to);
        const source_pan = if (self.version == 2) from != null and !compressed and !long else from != null and !compressed;
        if (source_pan) writer.int(u16, if (self.other_source_pan) other_pan else pan);
        writer.address(from);
        const aux = writer.len;
        if (secured) {
            writer.int(u8, @as(u8, self.level) | 1 << 3);
            writer.int(u32, self.counter);
            writer.int(u8, key_index);
        }
        // The identifier of a version 1 command is in the clear.
        if (self.kind == .command and self.version < 2) writer.int(u8, self.command());
        const payload = writer.len;
        if (self.kind == .command and self.version == 2) writer.int(u8, self.command());
        for (0..self.len) |index| writer.int(u8, self.octet(index));
        const end = writer.len;
        for (0..mac.ccm.mic_len(self.level)) |_| writer.int(u8, 0);
        return .{ .len = writer.len, .aux = aux, .payload = payload, .end = end };
    }

    fn command(self: Frame) u8 {
        return if (self.association) 1 else 4;
    }

    /// Never zero, which stands for a payload that was not encrypted in time.
    fn octet(self: Frame, index: usize) u8 {
        const first = if (self.no_sequence) 0 else self.sequence;
        return first +% @as(u8, @intCast(index)) *% 7 | 1;
    }

    /// The length that `payload` octets give.
    pub fn total(self: Frame) usize {
        var bytes: [max_frame_len]u8 = undefined;
        return self.build(&bytes).len;
    }

    /// The same frame, as long as a frame can be.
    pub fn longest(self: Frame) Frame {
        var result = self;
        result.len = 0;
        result.len = @intCast(max_frame_len - result.total());
        return result;
    }

    /// `build`, encrypted and with its MIC, as a node with the peer's extended
    /// address sends it.
    pub fn seal(self: Frame, comptime Cipher: type, out: *[max_frame_len]u8) !usize {
        const layout = self.build(out);
        if (self.level == 0) return layout.len;
        const payload = out[layout.payload..layout.end];
        try mac.ccm.seal(Cipher{ .key = key }, .{
            .extended = peer_extended,
            .counter = self.counter,
            .level = self.level,
        }, out[0..layout.payload], payload, payload, out[layout.end..layout.len]);
        return layout.len;
    }

    /// From the SFD's end to the end of the frame.
    pub fn air_us(self: Frame) u32 {
        return octet_us * @as(u32, @intCast(1 + self.total() + fcs_len));
    }
};

fn mode(address: ?Interface.Address) u16 {
    return switch (address orelse return 0) {
        .short => 2,
        .extended => 3,
    };
}

const Writer = struct {
    out: []u8,
    len: usize = 0,

    fn int(self: *Writer, comptime T: type, value: T) void {
        std.mem.writeInt(T, self.out[self.len..][0..@sizeOf(T)], value, .little);
        self.len += @sizeOf(T);
    }

    fn address(self: *Writer, value: ?Interface.Address) void {
        switch (value orelse return) {
            .short => |short| self.int(u16, short),
            .extended => |extended| {
                self.out[self.len..][0..8].* = extended;
                self.len += 8;
            },
        }
    }
};

/// A frame that the peer sends.
pub const Send = packed struct(u104) {
    frame: Frame,
    /// End of its SFD, from the anchor.
    at: u20,
    anchor: Anchor = .origin,
    spoil_fcs: bool = false,
    on_other_channel: bool = false,
    _: u8 = 0,

    pub const Anchor = enum(u2) {
        /// End of the SFD of the task.
        origin,
        /// The sample time that the EFR32MG24 has put into its last ACK.
        csl,
        /// Half a CSL period after that.
        csl_missed,
        /// End of the last ACK that the peer sent.
        ack,
    };
};

pub const Acknowledge = packed struct(u8) {
    how: enum(u3) {
        never,
        /// As the frame asks: immediate, or enhanced and secured like the frame.
        normal,
        /// Enhanced, but to another node.
        wrong_destination,
    } = .normal,
    /// A frame with a bad FCS comes before the ACK.
    disturb: bool = false,
    /// So many frames get no ACK first.
    skip: u4 = 0,
};

pub const max_sends = 8;

/// What the peer does in a trial.
pub const Script = struct {
    /// The peer listens for so long after the end of the task's SFD.
    window: u20 = 20_000,
    acknowledge: Acknowledge = .{},
    sends: [max_sends]Send = undefined,
    count: u8 = 0,

    pub fn add(self: *Script, send: Send) void {
        self.sends[self.count] = send;
        self.sends[self.count].frame.sequence = peer_sequence + self.count;
        self.count += 1;
    }

    pub fn slice(self: *const Script) []const Send {
        return self.sends[0..self.count];
    }

    const fixed_len = 4;
    const send_len = @divExact(@bitSizeOf(Send), 8);
    pub const max_len = fixed_len + max_sends * send_len;

    pub fn encode(self: *const Script, out: *[max_len]u8) usize {
        std.mem.writeInt(u24, out[0..3], @as(u24, self.window) << 4 | self.count, .little);
        out[3] = @bitCast(self.acknowledge);
        for (self.slice(), 0..) |send, index|
            std.mem.writeInt(u104, out[fixed_len + index * send_len ..][0..send_len], @bitCast(send), .little);
        return fixed_len + self.slice().len * send_len;
    }

    pub fn decode(bytes: []const u8) ?Script {
        if (bytes.len < fixed_len) return null;
        const start = std.mem.readInt(u24, bytes[0..3], .little);
        var script: Script = .{ .window = @intCast(start >> 4), .count = @as(u4, @truncate(start)) };
        if (script.count > max_sends or bytes.len != fixed_len + @as(usize, script.count) * send_len) return null;
        if (bytes[3] & 7 > 2) return null;
        script.acknowledge = @bitCast(bytes[3]);
        for (script.sends[0..script.count], 0..) |*send, index| {
            const bits = std.mem.readInt(u104, bytes[fixed_len + index * send_len ..][0..send_len], .little);
            // The only fields that do not take every value.
            if (party(bits, "to") > party_max or party(bits, "from") > party_max) return null;
            send.* = @bitCast(bits);
        }
        return script;
    }

    fn party(bits: u104, comptime name: []const u8) u4 {
        return @truncate(bits >> @bitOffsetOf(Send, "frame") + @bitOffsetOf(Frame, name));
    }

    const party_max = @typeInfo(Party).@"enum".field_names.len - 1;
};

/// What became of the ACK that a frame asks the peer for.
pub const Answer = enum(u3) {
    /// The frame asks for none, or is not for the peer.
    none,
    /// The script holds it back.
    withheld,
    /// It should have gone out and did not.
    failed,
    /// The one that the frame asks for.
    normal,
    /// One that does not belong to the frame.
    wrong,
    _,

    /// What the script says, before the ACK is built. Counts `skip` down.
    pub fn of(header: *const Header, how: Acknowledge, skip: *u4) Answer {
        if (!header.requests_ack() or !is_for_peer(header)) return .none;
        if (how.how == .never) return .withheld;
        if (skip.* != 0) {
            skip.* -= 1;
            return .withheld;
        }
        return if (how.how == .normal) .normal else .wrong;
    }

    pub fn is_sent(self: Answer) bool {
        return self == .normal or self == .wrong;
    }
};

/// A frame that the peer heard, and what it says about it.
pub const Seen = packed struct(u160) {
    /// End of its SFD, from the end of the task's SFD.
    at: u20,
    rssi: i8,
    /// With a bad FCS the rest is what the first octets seem to say.
    fcs_ok: bool,
    kind: Kind,
    version: u2,
    /// Without FCS.
    len: u7,
    sequence: u8,
    secured: bool = false,
    /// The MIC is right with the network's key, and the payload is the test's.
    genuine: bool = false,
    /// The same with the other key.
    genuine_elsewhere: bool = false,
    /// The frame counter and what follows are zero.
    zeros: bool = false,
    /// The payload should be encrypted and is not.
    plaintext: bool = false,
    pending: bool = false,
    ack_request: bool = false,
    /// An ACK belongs to a frame of the script. Any other frame has the test's
    /// payload, if it is readable.
    fitting: bool = false,
    level: u3 = 0,
    answer: Answer = .none,
    /// A frame with a bad FCS went out before the ACK.
    disturbed: bool = false,
    /// From the end of the frame to the end of the SFD of the ACK that was sent.
    ack_delay: u12 = 0,
    _: u5 = 0,
    counter: u32 = 0,
    /// `head_check` of a frame. It shows a wrong address, which the rest does not.
    head: u16 = 0,
    /// Of a frame that the peer answered: `ack_check` of that ACK. Of an ACK: the CSL
    /// phase and period in it, or zero.
    detail: u32 = 0,

    pub fn delay(measured_us: u32) u12 {
        return std.math.lossyCast(u12, measured_us);
    }
};

pub const Sent = packed struct(u24) {
    at: u20 = 0,
    sent: bool = false,
    _: u3 = 0,
};

/// All that the peer has to say about a trial.
pub const Report = struct {
    pub const capacity = 24;
    sent: [max_sends]Sent = @splat(.{}),
    seen: [capacity]Seen = undefined,
    count: u8 = 0,
    /// The peer heard more than fits.
    overflow: bool = false,

    const seen_len = @divExact(@bitSizeOf(Seen), 8);
    const sent_len = @divExact(@bitSizeOf(Sent), 8);
    const fixed_len = 1 + max_sends * sent_len;
    pub const max_len = fixed_len + capacity * seen_len;
    pub const parts = std.math.divCeil(usize, max_len, Message.report_len) catch unreachable;

    pub fn note(self: *Report, seen: Seen) void {
        if (self.count == capacity) {
            self.overflow = true;
            return;
        }
        self.seen[self.count] = seen;
        self.count += 1;
    }

    pub fn slice(self: *const Report) []const Seen {
        return self.seen[0..self.count];
    }

    pub fn encode(self: *const Report, out: *[max_len]u8) usize {
        out[0] = self.count | @as(u8, @intFromBool(self.overflow)) << 7;
        for (self.sent, 0..) |sent, index|
            std.mem.writeInt(u24, out[1 + index * sent_len ..][0..sent_len], @bitCast(sent), .little);
        for (self.slice(), 0..) |seen, index|
            std.mem.writeInt(u160, out[fixed_len + index * seen_len ..][0..seen_len], @bitCast(seen), .little);
        return fixed_len + self.slice().len * seen_len;
    }

    /// The length of a report from its first octet.
    pub fn length(first: u8) ?usize {
        const count: usize = first & 0x7f;
        return if (count > capacity) null else fixed_len + count * seen_len;
    }

    pub fn decode(bytes: []const u8) ?Report {
        if (bytes.len == 0 or bytes.len != length(bytes[0]) orelse return null) return null;
        var report: Report = .{ .count = @intCast(bytes[0] & 0x7f), .overflow = bytes[0] & 0x80 != 0 };
        for (&report.sent, 0..) |*sent, index|
            sent.* = @bitCast(std.mem.readInt(u24, bytes[1 + index * sent_len ..][0..sent_len], .little));
        for (report.seen[0..report.count], 0..) |*seen, index|
            seen.* = @bitCast(std.mem.readInt(u160, bytes[fixed_len + index * seen_len ..][0..seen_len], .little));
        return report;
    }
};

/// The result of a part, which the peer prints as well.
pub const Outcome = struct {
    /// Index of the part, or `whole` for the run.
    part: u8,
    passed: bool,
    trials: u16,
    failures: u16,

    pub const whole = 0xff;
};

pub const Message = union(enum) {
    /// The EFR32MG24 starts a session. The peer answers with the same nonce.
    hello: u32,
    welcome: struct { nonce: u32, session: u16 },
    task: struct { session: u16, trial: u16, script: Script },
    fetch: struct { session: u16, trial: u16, part: u8 },
    report: struct { session: u16, trial: u16, part: u8, bytes: []const u8 },
    /// The peer does not know this trial, or for an outcome this session.
    unknown: struct { session: u16, trial: u16 },
    outcome: struct { session: u16, outcome: Outcome },
    outcome_noted: struct { session: u16, part: u8 },

    const header_len = 9;
    const magic = 0xd4;
    /// Octets of a report in one message.
    pub const report_len = max_frame_len - header_len - 7;

    /// A whole MAC frame without FCS.
    pub fn encode(self: *const Message, from: Party, to: Party, out: *[max_frame_len]u8) usize {
        var writer: Writer = .{ .out = out };
        // A version 0 data frame in one PAN, with short addresses and no ACK request.
        writer.int(u16, 0x8841);
        writer.int(u8, 0);
        writer.int(u16, pan);
        writer.int(u16, to.short());
        writer.int(u16, from.short());
        writer.int(u8, magic);
        writer.int(u8, @backingInt(self.*));
        switch (self.*) {
            .hello => |nonce| writer.int(u32, nonce),
            .welcome => |welcome| {
                writer.int(u16, welcome.session);
                writer.int(u32, welcome.nonce);
            },
            .task => |*task| {
                writer.int(u16, task.session);
                writer.int(u16, task.trial);
                writer.len += task.script.encode(out[writer.len..][0..Script.max_len]);
            },
            .fetch => |fetch| {
                writer.int(u16, fetch.session);
                writer.int(u16, fetch.trial);
                writer.int(u8, fetch.part);
            },
            .report => |report| {
                writer.int(u16, report.session);
                writer.int(u16, report.trial);
                writer.int(u8, report.part);
                @memcpy(out[writer.len..][0..report.bytes.len], report.bytes);
                writer.len += report.bytes.len;
            },
            .unknown => |unknown| {
                writer.int(u16, unknown.session);
                writer.int(u16, unknown.trial);
            },
            .outcome => |outcome| {
                writer.int(u16, outcome.session);
                writer.int(u8, outcome.outcome.part);
                writer.int(u8, @intFromBool(outcome.outcome.passed));
                writer.int(u16, outcome.outcome.trials);
                writer.int(u16, outcome.outcome.failures);
            },
            .outcome_noted => |noted| {
                writer.int(u16, noted.session);
                writer.int(u8, noted.part);
            },
        }
        return writer.len;
    }

    /// Null if this is no control frame from `from` to `to`.
    pub fn decode(bytes: []const u8, from: Party, to: Party) ?Message {
        if (bytes.len < header_len + 4) return null;
        if (word(bytes, 0) != 0x8841 or word(bytes, 3) != pan or
            word(bytes, 5) != to.short() or word(bytes, 7) != from.short()) return null;
        if (bytes[header_len] != magic or bytes[header_len + 1] >= @typeInfo(Message).@"union".field_names.len) return null;
        const rest = bytes[header_len + 2 ..];
        const tag: std.meta.Tag(Message) = @fromBackingInt(@intCast(bytes[header_len + 1]));
        switch (tag) {
            .hello => return if (rest.len == 4) .{ .hello = std.mem.readInt(u32, rest[0..4], .little) } else null,
            .welcome => return if (rest.len == 6)
                .{ .welcome = .{ .session = word(rest, 0), .nonce = std.mem.readInt(u32, rest[2..6], .little) } }
            else
                null,
            .task => {
                if (rest.len < 4) return null;
                const script = Script.decode(rest[4..]) orelse return null;
                return .{ .task = .{ .session = word(rest, 0), .trial = word(rest, 2), .script = script } };
            },
            .fetch => return if (rest.len == 5)
                .{ .fetch = .{ .session = word(rest, 0), .trial = word(rest, 2), .part = rest[4] } }
            else
                null,
            .report => return if (rest.len > 5)
                .{ .report = .{ .session = word(rest, 0), .trial = word(rest, 2), .part = rest[4], .bytes = rest[5..] } }
            else
                null,
            .unknown => return if (rest.len == 4)
                .{ .unknown = .{ .session = word(rest, 0), .trial = word(rest, 2) } }
            else
                null,
            .outcome => return if (rest.len == 8) .{ .outcome = .{ .session = word(rest, 0), .outcome = .{
                .part = rest[2],
                .passed = rest[3] != 0,
                .trials = word(rest, 4),
                .failures = word(rest, 6),
            } } } else null,
            .outcome_noted => return if (rest.len == 3)
                .{ .outcome_noted = .{ .session = word(rest, 0), .part = rest[2] } }
            else
                null,
        }
    }
};

fn word(bytes: []const u8, offset: usize) u16 {
    return std.mem.readInt(u16, bytes[offset..][0..2], .little);
}

/// Puts the parts of a report together.
pub const Collector = struct {
    session: u16,
    trial: u16,
    bytes: [Report.max_len]u8 = undefined,
    len: usize = 0,
    next: u8 = 0,

    /// Takes a part that was asked for. A late or repeated answer changes nothing.
    pub fn take(self: *Collector, message: *const Message) bool {
        if (message.* != .report) return false;
        const report = message.report;
        if (report.session != self.session or report.trial != self.trial or report.part != self.next) return false;
        if (report.bytes.len > self.bytes.len - self.len) return false;
        @memcpy(self.bytes[self.len..][0..report.bytes.len], report.bytes);
        self.len += report.bytes.len;
        self.next += 1;
        return true;
    }

    pub fn finished(self: *const Collector) bool {
        if (self.len == 0) return false;
        // A length that no report has ends the collection, and `decode` refuses it.
        return self.len >= Report.length(self.bytes[0]) orelse return true;
    }

    pub fn result(self: *const Collector) ?Report {
        return Report.decode(self.bytes[0..self.len]);
    }
};

/// The peer derives the session from the nonce, so the same `hello` brings a peer
/// that was reset back into the session.
pub fn session_of(nonce: u32) u16 {
    return @as(u16, @truncate(nonce)) ^ @as(u16, @truncate(nonce >> 16));
}

/// What the peer notes of a frame. An ACK is compared with the frames `sends` of
/// the script.
pub fn inspect(comptime Cipher: type, sends: []const Send, bytes: []const u8, fcs_ok: bool, at: u20, rssi: i8) ?Seen {
    const header = mac.frame.parse(bytes) catch {
        // A cut frame can still say what it was.
        if (fcs_ok or bytes.len < 3) return null;
        return .{
            .at = at,
            .rssi = rssi,
            .fcs_ok = false,
            .kind = @fromBackingInt(@intCast(@as(u2, @truncate(bytes[0])))),
            .version = @truncate(bytes[1] >> 4),
            .len = @intCast(@min(bytes.len, max_frame_len)),
            .sequence = bytes[2],
        };
    };
    var seen: Seen = .{
        .at = at,
        .rssi = rssi,
        .fcs_ok = fcs_ok,
        .kind = header.frame_type,
        .version = header.version,
        .len = @intCast(bytes.len),
        .sequence = header.sequence orelse 0,
        .pending = header.frame_pending,
        .ack_request = header.ack_requested,
    };
    // Other networks can be on the channel, and use the same sequence numbers.
    if (fcs_ok and header.frame_type != .ack and !is_of_test(&header)) return null;
    if (header.frame_type != .ack) seen.head = head_check(bytes, &header) else if (csl_of(bytes)) |csl| seen.detail = csl.pack();
    if (fcs_ok) seen.fitting = if (header.frame_type == .ack)
        fits_frame(sends, bytes)
    else if (header.security) |security|
        security.level < 4 and is_payload(bytes[header.payload_offset..header.payload_end], &header)
    else
        is_payload(bytes[header.payload_offset..header.payload_end], &header);
    const security = header.security orelse return seen;
    seen.secured = true;
    seen.level = security.level;
    seen.counter = security.counter orelse 0;
    const protected = bytes[header.auxiliary_offset + 1 ..];
    seen.zeros = std.mem.allEqual(u8, if (fcs_ok) protected else protected[0..@min(4, protected.len)], 0);
    if (!fcs_ok) return seen;
    seen.genuine = is_genuine(Cipher{ .key = key }, bytes, &header);
    seen.genuine_elsewhere = is_genuine(Cipher{ .key = other_key }, bytes, &header);
    seen.plaintext = security.level >= 4 and shows_payload(bytes, &header);
    return seen;
}

/// Over the frame control, the sequence number, the addresses and the security
/// control. The counter behind them is noted by itself.
pub fn head_check(bytes: []const u8, header: *const Header) u16 {
    const len = if (header.security != null) header.auxiliary_offset + 1 else header.payload_offset;
    return @truncate(std.hash.Crc32.hash(bytes[0..len]));
}

/// Tells one ACK, without its FCS, from another.
pub fn ack_check(bytes: []const u8) u32 {
    return std.hash.Crc32.hash(bytes);
}

/// With one of its PANs or its sender right, a frame of the EFR32MG24 is noted even if
/// the rest of its addresses is wrong.
fn is_of_test(header: *const Header) bool {
    if (header.source_pan == pan or header.destination_pan == pan) return true;
    const from = header.source orelse return false;
    return std.meta.eql(from, Party.dut.address().?) or std.meta.eql(from, Party.dut_extended.address().?);
}

fn fits_frame(sends: []const Send, ack: []const u8) bool {
    for (sends) |*send| {
        var frame: [max_frame_len]u8 = undefined;
        const sent = mac.frame.parse(frame[0..send.frame.build(&frame).len]) catch continue;
        if (mac.frame.ack_matches(sent, ack)) return true;
    }
    return false;
}

/// The MIC is right for a frame of the EFR32MG24, and its payload is a test's.
fn is_genuine(cipher: anytype, bytes: []const u8, header: *const Header) bool {
    const security = header.security.?;
    if (security.key_index != key_index or mac.ccm.mic_len(security.level) == 0) return false;
    const nonce: mac.ccm.Nonce = .{ .extended = dut_extended, .counter = security.counter orelse return false, .level = security.level };
    const head = bytes[0..header.payload_offset];
    const received = bytes[header.payload_offset..header.payload_end];
    var plain: [max_frame_len]u8 = undefined;
    var again: [max_frame_len]u8 = undefined;
    var mic: [16]u8 = undefined;
    const tag = mic[0..mac.ccm.mic_len(security.level)];
    // CCM* encrypts and decrypts with the same key stream, and has its MIC over
    // the plaintext. So what the first pass decrypts, the second one checks.
    if (security.level >= 4) {
        mac.ccm.seal(cipher, nonce, head, received, plain[0..received.len], tag) catch return false;
    } else @memcpy(plain[0..received.len], received);
    mac.ccm.seal(cipher, nonce, head, plain[0..received.len], again[0..received.len], tag) catch return false;
    if (!std.mem.eql(u8, tag, bytes[header.payload_end..])) return false;
    return header.frame_type == .ack or is_payload(plain[0..received.len], header);
}

fn shows_payload(bytes: []const u8, header: *const Header) bool {
    const payload = bytes[header.payload_offset..header.payload_end];
    // A few octets can look like the payload by chance.
    return payload.len >= 8 and header.frame_type != .ack and is_payload(payload, header);
}

fn is_payload(payload: []const u8, header: *const Header) bool {
    // Without security the identifier always counts as payload.
    const command = header.frame_type == .command and (header.version == 2 or header.security == null);
    if (command and (payload.len == 0 or (payload[0] != 1 and payload[0] != 4))) return false;
    const frame: Frame = .{ .sequence = header.sequence orelse 0 };
    for (payload[@intFromBool(command)..], 0..) |octet, index| if (octet != frame.octet(index)) return false;
    return true;
}

/// The peer takes and acknowledges what is for one of its two addresses.
fn is_for_peer(header: *const Header) bool {
    const to = header.destination orelse return false;
    if (header.destination_pan != pan) return false;
    return std.meta.eql(to, Party.peer.address().?) or std.meta.eql(to, Party.peer_extended.address().?);
}

/// The peer's ACK, or null if the frame gets none.
pub fn answer(comptime Cipher: type, header: *const Header, how: Acknowledge, counter: u32, out: *[mac.frame.max_ack_frame_len]u8) ?usize {
    if (how.how == .never or !header.requests_ack() or !is_for_peer(header)) return null;
    if (header.version < 2) {
        const sequence = header.sequence.?;
        out[0..3].* = .{ 2, 0, if (how.how == .normal) sequence else sequence +% 1 };
        return 3;
    }
    var other = header.*;
    if (how.how == .wrong_destination) switch (other.source.?) {
        .short => |*short| short.* ^= 0x0100,
        .extended => |*extended| extended[0] ^= 1,
    };
    const built = mac.ack.build(out, &other, &.{ .counter = counter }) catch return null;
    const security = header.security orelse return built.len;
    mac.ccm.seal(Cipher{ .key = key }, .{
        .extended = peer_extended,
        .counter = counter,
        .level = security.level,
    }, out[0..built.header_len], &.{}, &.{}, out[built.header_len..built.len]) catch return null;
    return built.len;
}

pub const Csl = struct {
    phase: u16,
    period: u16,

    /// From the end of the SFD of the ACK with this phase to the SFD's end of a
    /// frame that meets the sample. Both the phase and the sample count from the
    /// first octet behind the PHR.
    pub fn delay_us(self: Csl) u32 {
        return @as(u32, self.phase) * csl_unit_us;
    }

    pub fn period_us(self: Csl) u32 {
        return @as(u32, self.period) * csl_unit_us;
    }

    pub fn pack(self: Csl) u32 {
        return self.phase | @as(u32, self.period) << 16;
    }

    /// Null for zero, as no period is zero.
    pub fn unpack(detail: u32) ?Csl {
        return if (detail == 0) null else .{ .phase = @truncate(detail), .period = @truncate(detail >> 16) };
    }
};

pub const csl_unit_us = 160;

/// The CSL phase in an ACK of the EFR32MG24.
pub fn csl_of(bytes: []const u8) ?Csl {
    const header = mac.frame.parse(bytes) catch return null;
    var rest = header.header_ies;
    while (mac.frame.next_header_ie(&rest) catch return null) |ie| {
        if (ie.id == mac.frame.csl_ie_id and ie.bytes.len >= 4) return .{ .phase = word(ie.bytes, 0), .period = word(ie.bytes, 2) };
    }
    return null;
}

/// AES for host tests.
pub const HostCipher = struct {
    key: [16]u8,

    pub fn encrypt(self: HostCipher, output: *[16]u8, input: *const [16]u8) !void {
        std.crypto.core.aes.Aes128.initEnc(self.key).encrypt(output, input);
    }
};

const expect = std.testing.expect;
const expect_equal = std.testing.expectEqual;

test "every shape of a frame parses as what it stands for" {
    for ([_]Kind{ .data, .command }) |kind| for ([_]u2{ 0, 1, 2 }) |version| for ([_]u3{ 0, 1, 5, 6, 7 }) |level| {
        if (level != 0 and version == 0) continue;
        for (std.enums.values(Party)) |to| for (std.enums.values(Party)) |from| for ([_]bool{ false, true }) |foreign| {
            const both = to != .none and from != .none;
            const long = both and to.address().? == .extended and from.address().? == .extended;
            if (foreign and (!both or (version == 2 and long))) continue;
            const frame: Frame = .{ .kind = kind, .version = version, .level = level, .to = to, .from = from, .sequence = 7, .len = 9, .counter = 5, .other_source_pan = foreign };
            var bytes: [max_frame_len]u8 = undefined;
            const layout = frame.build(&bytes);
            const header = try mac.frame.parse(bytes[0..layout.len]);
            try expect_equal(kind, header.frame_type);
            try expect_equal(version, header.version);
            try expect_equal(to.address(), header.destination);
            try expect_equal(from.address(), header.source);
            try expect_equal(layout.end, header.payload_end);
            try expect_equal(level != 0, header.security != null);
            if (from != .none) try expect_equal(@as(?u16, if (foreign) other_pan else pan), header.source_pan);
            if (level != 0) {
                try expect_equal(layout.aux, header.auxiliary_offset);
                try expect_equal(layout.payload, header.payload_offset);
            }
            try expect_equal(@as(usize, max_frame_len), frame.longest().total());
        };
    };
}

test "the peer tells a sealed frame from zeros, plaintext, damage and another key" {
    for ([_]u3{ 1, 2, 3, 5, 6, 7 }) |level| for ([_]Kind{ .data, .command }) |kind| for ([_]u2{ 1, 2 }) |version| {
        const frame: Frame = .{ .kind = kind, .version = version, .level = level, .to = .peer, .from = .dut_extended, .sequence = 0x81, .len = 20, .counter = 9 };
        var bytes: [max_frame_len]u8 = undefined;
        const layout = frame.build(&bytes);
        const plain = bytes;
        const shown = inspect(HostCipher, &.{}, plain[0..layout.len], true, 0, 0).?;
        try expect(!shown.genuine and !shown.zeros);
        try expect_equal(level >= 5, shown.plaintext);

        const payload = bytes[layout.payload..layout.end];
        for ([_][16]u8{ key, other_key }, [_]bool{ true, false }) |used, ours| {
            bytes = plain;
            try mac.ccm.seal(HostCipher{ .key = used }, .{ .extended = dut_extended, .counter = 9, .level = level }, bytes[0..layout.payload], payload, payload, bytes[layout.end..layout.len]);
            const seen = inspect(HostCipher, &.{}, bytes[0..layout.len], true, 77, -40).?;
            try expect_equal(ours, seen.genuine);
            try expect_equal(!ours, seen.genuine_elsewhere);
            try expect(!seen.zeros and !seen.plaintext and seen.secured);
            try expect_equal(level, seen.level);
            try expect_equal(level < 4, seen.fitting);
            try expect_equal(@as(u32, 9), seen.counter);
            try expect_equal(@as(u20, 77), seen.at);
            try expect_equal(@as(i8, -40), seen.rssi);
            bytes[layout.len - 1] ^= 1;
            try expect(!inspect(HostCipher, &.{}, bytes[0..layout.len], true, 0, 0).?.genuine);
        }
        bytes = plain;
        @memset(bytes[layout.aux + 1 .. layout.len], 0);
        const late = inspect(HostCipher, &.{}, bytes[0..layout.len], true, 0, 0).?;
        try expect(late.zeros and !late.genuine);
        // Cut in the middle: the first octets still tell.
        bytes[layout.len - 1] = 0x55;
        try expect(inspect(HostCipher, &.{}, bytes[0..layout.len], false, 0, 0).?.zeros);
    };
}

test "messages survive the air, and nothing else passes for one" {
    var script: Script = .{ .window = 1_000_000, .acknowledge = .{ .how = .wrong_destination, .disturb = true, .skip = 3 } };
    for (0..max_sends) |index| script.add(.{
        .frame = .{ .kind = .command, .version = 2, .level = 5, .to = .dut_moved, .from = .nobody, .len = 100, .counter = 0xffff_fffe },
        .at = @intCast(8_000 + index),
        .anchor = .csl_missed,
        .spoil_fcs = true,
        .on_other_channel = true,
    });
    const report_bytes: [Message.report_len]u8 = @splat(0xa5);
    const messages = [_]Message{
        .{ .hello = 0x1234_5678 },
        .{ .welcome = .{ .nonce = 0x1234_5678, .session = 0xbeef } },
        .{ .task = .{ .session = 1, .trial = 2, .script = script } },
        .{ .fetch = .{ .session = 1, .trial = 2, .part = 3 } },
        .{ .report = .{ .session = 1, .trial = 2, .part = 3, .bytes = &report_bytes } },
        .{ .unknown = .{ .session = 1, .trial = 2 } },
        .{ .outcome = .{ .session = 1, .outcome = .{ .part = 3, .passed = true, .trials = 400, .failures = 5 } } },
        .{ .outcome_noted = .{ .session = 1, .part = 3 } },
    };
    var bytes: [max_frame_len]u8 = undefined;
    for (&messages) |*message| {
        const len = message.encode(.dut, .peer, &bytes);
        const decoded = Message.decode(bytes[0..len], .dut, .peer).?;
        try expect_equal(std.meta.activeTag(message.*), std.meta.activeTag(decoded));
        switch (decoded) {
            .task => |task| {
                try expect_equal(script.window, task.script.window);
                try expect_equal(script.acknowledge, task.script.acknowledge);
                try std.testing.expectEqualSlices(Send, script.slice(), task.script.slice());
            },
            .report => |report| {
                try expect_equal(@as(u8, 3), report.part);
                try std.testing.expectEqualSlices(u8, &report_bytes, report.bytes);
            },
            else => try std.testing.expectEqualDeep(message.*, decoded),
        }
        try expect_equal(@as(?Message, null), Message.decode(bytes[0..len], .peer, .dut));
        try expect_equal(@as(?Message, null), Message.decode(bytes[0 .. len - @min(len - 1, 1 + report_bytes.len)], .dut, .peer));
    }
    // Any octets: a wrong one may be refused, but never trips a check.
    var random: std.Random.DefaultPrng = .init(1);
    for (0..20_000) |_| {
        const len = messages[random.random().uintLessThan(usize, messages.len)].encode(.dut, .peer, &bytes);
        bytes[9 + random.random().uintLessThan(usize, len - 9)] = random.random().int(u8);
        if (Message.decode(bytes[0..len], .dut, .peer)) |decoded| if (decoded == .task) {
            var frame: [max_frame_len]u8 = undefined;
            for (decoded.task.script.slice()) |send| std.mem.doNotOptimizeAway(send.frame.to.address());
            _ = decoded.task.script.encode(frame[0..Script.max_len]);
        };
    }
}

test "a report comes together from its parts in order, and only from its own trial" {
    var report: Report = .{};
    report.sent[2] = .{ .at = 12_345, .sent = true };
    for (0..Report.capacity) |index| report.note(.{
        .at = @intCast(index * 1000),
        .rssi = -60,
        .fcs_ok = true,
        .kind = .data,
        .version = 2,
        .len = 100,
        .sequence = @intCast(index),
        .counter = @intCast(index),
    });
    try expect(!report.overflow);
    report.note(report.seen[0]);
    try expect(report.overflow);
    var bytes: [Report.max_len]u8 = undefined;
    const whole = bytes[0..report.encode(&bytes)];
    try expect_equal(Report.max_len, whole.len);

    var collector: Collector = .{ .session = 5, .trial = 6 };
    var rest: []const u8 = whole;
    var part: u8 = 0;
    while (rest.len != 0) : (part += 1) {
        try expect(!collector.finished());
        const piece = rest[0..@min(rest.len, Message.report_len)];
        rest = rest[piece.len..];
        const message: Message = .{ .report = .{ .session = 5, .trial = 6, .part = part, .bytes = piece } };
        var stale = message;
        stale.report.trial = 7;
        try expect(!collector.take(&stale));
        stale = message;
        stale.report.session = 4;
        try expect(!collector.take(&stale));
        try expect(collector.take(&message));
        try expect(!collector.take(&message));
    }
    try expect_equal(Report.parts, part);
    try expect(collector.finished());
    const result = collector.result().?;
    try std.testing.expectEqualSlices(Seen, report.slice(), result.slice());
    try expect_equal(report.sent, result.sent);
    try expect(result.overflow);
}

test "the peer's ACK is the one that the frame asks for" {
    var bytes: [max_frame_len]u8 = undefined;
    var ack: [mac.frame.max_ack_frame_len]u8 = undefined;
    for ([_]u2{ 0, 1, 2 }) |version| for ([_]u3{ 0, 5 }) |level| {
        if (version == 0 and level != 0) continue;
        const frame: Frame = .{ .version = version, .level = level, .to = .peer, .from = .dut_extended, .sequence = 0x80, .counter = 1 };
        const header = try mac.frame.parse(bytes[0..frame.build(&bytes).len]);
        const right = answer(HostCipher, &header, .{}, 3, &ack).?;
        try expect(mac.frame.ack_matches(header, ack[0..right]));
        const wrong = answer(HostCipher, &header, .{ .how = .wrong_destination }, 3, &ack).?;
        try expect(!mac.frame.ack_matches(header, ack[0..wrong]));
        try expect_equal(@as(?usize, null), answer(HostCipher, &header, .{ .how = .never }, 3, &ack));
    };
}

test "the peer sees what an unsecured frame or an ACK is made of" {
    var bytes: [max_frame_len]u8 = undefined;
    for ([_]u2{ 0, 1, 2 }) |version| for ([_]Kind{ .data, .command }) |kind| {
        const frame: Frame = .{ .kind = kind, .version = version, .to = .peer, .from = .dut, .sequence = 0x80, .len = 12 };
        const len = frame.build(&bytes).len;
        try expect(inspect(HostCipher, &.{}, bytes[0..len], true, 0, 0).?.fitting);
        try expect(!inspect(HostCipher, &.{}, bytes[0..len], false, 0, 0).?.fitting);
        bytes[len - 1] ^= 2;
        try expect(!inspect(HostCipher, &.{}, bytes[0..len], true, 0, 0).?.fitting);
    };
    for ([_]u2{ 0, 2 }) |version| for ([_]u3{ 0, 5 }) |level| {
        if (version == 0 and level != 0) continue;
        var script: Script = .{};
        script.add(.{ .frame = .{ .version = version, .level = level, .from = .child }, .at = 0 });
        script.add(.{ .frame = .{ .version = version, .level = level, .from = .peer_extended }, .at = 0 });
        for (script.slice(), 0..) |*send, index| {
            const header = try mac.frame.parse(bytes[0..send.frame.build(&bytes).len]);
            var ack: [mac.frame.max_ack_frame_len]u8 = undefined;
            ack[0..3].* = .{ 2, 0, header.sequence.? };
            const len = if (version == 0) 3 else (try mac.ack.build(&ack, &header, &.{ .counter = 1 })).len;
            const seen = inspect(HostCipher, script.slice(), ack[0..len], true, 0, 0).?;
            try expect(seen.fitting);
            try expect_equal(level, seen.level);
            // Without the frame, or for another one.
            try expect(!inspect(HostCipher, script.slice()[0..index], ack[0..len], true, 0, 0).?.fitting);
            ack[2] = peer_sequence + @as(u8, @intCast(index ^ 1));
            if (version == 2) try expect(!inspect(HostCipher, script.slice(), ack[0..len], true, 0, 0).?.fitting);
        }
    };
}

test "the peer's note tells a frame with other addresses" {
    var bytes: [max_frame_len]u8 = undefined;
    for ([_]u3{ 0, 5 }) |level| {
        const right: Frame = .{ .version = 2, .level = level, .to = .peer, .from = .dut_extended, .sequence = 0x80, .len = 12, .counter = 3 };
        const layout = right.build(&bytes);
        const wanted = inspect(HostCipher, &.{}, bytes[0..layout.len], true, 0, 0).?.head;
        // The counter is no part of it.
        if (level != 0) bytes[layout.aux + 1] +%= 1;
        try expect_equal(wanted, inspect(HostCipher, &.{}, bytes[0..layout.len], true, 0, 0).?.head);
        for ([_]Frame{
            changed(right, "to", .other_child),
            changed(right, "to", .peer_extended),
            changed(right, "from", .dut_moved_extended),
            changed(right, "from", .dut),
            changed(right, "other_destination_pan", true),
            changed(right, "sequence", 0x81),
        }) |other| {
            const seen = inspect(HostCipher, &.{}, bytes[0..other.build(&bytes).len], true, 0, 0).?;
            try expect(seen.head != wanted);
        }
    }
    // Neither PAN is right, but the sender is.
    const lone: Frame = .{ .version = 2, .to = .peer, .from = .dut, .other_destination_pan = true, .other_source_pan = true };
    try expect(inspect(HostCipher, &.{}, bytes[0..lone.build(&bytes).len], true, 0, 0) != null);
    try expect(inspect(HostCipher, &.{}, bytes[0..changed(lone, "from", .nobody).build(&bytes).len], true, 0, 0) == null);
}

fn changed(frame: Frame, comptime name: []const u8, value: @FieldType(Frame, name)) Frame {
    var result = frame;
    @field(result, name) = value;
    return result;
}

test "the CSL phase and period of an ACK fit in the peer's note" {
    const csl: Csl = .{ .phase = 0x1234, .period = 100 };
    try expect_equal(@as(?Csl, csl), Csl.unpack(csl.pack()));
    try expect_equal(@as(?Csl, null), Csl.unpack(0));
}

test "the script decides on an ACK only where the frame asks the peer for one" {
    var bytes: [max_frame_len]u8 = undefined;
    const asks: Frame = .{ .to = .peer, .from = .dut };
    var frame = asks;
    var skip: u4 = 1;
    const header = try mac.frame.parse(bytes[0..asks.build(&bytes).len]);
    try expect_equal(Answer.withheld, Answer.of(&header, .{ .skip = 1 }, &skip));
    try expect_equal(Answer.normal, Answer.of(&header, .{ .skip = 1 }, &skip));
    try expect_equal(Answer.wrong, Answer.of(&header, .{ .how = .wrong_destination }, &skip));
    try expect_equal(Answer.withheld, Answer.of(&header, .{ .how = .never }, &skip));
    frame.ack_request = false;
    try expect_equal(Answer.none, Answer.of(&try mac.frame.parse(bytes[0..frame.build(&bytes).len]), .{}, &skip));
    frame = asks;
    frame.to = .child;
    try expect_equal(Answer.none, Answer.of(&try mac.frame.parse(bytes[0..frame.build(&bytes).len]), .{}, &skip));
}
