//! Host-side interpretation of the MAC octets for the scenario ledger.
//! PAN fields follow IEEE 802.15.4-2020 §7.2.1 and the version 2 PAN table.
const std = @import("std");
const Radio = @import("drivers").base.IEEE802154_Radio;
const enhanced = @import("portable_enhanced.zig").enabled;
pub const max_ack_frame_len = 62;

pub const Header = struct {
    kind: u3,
    version: u2,
    sequence: ?u8,
    destination: []const u8,
    source: []const u8,
    destination_pan: ?u16,
    source_pan: ?u16,
    security: bool,
    security_level: u3,
    key_index: ?u8,
    ack: bool,
    pending: bool,
    request: enum { no, possible, known },

    fn unicast(self: Header) bool {
        return self.destination.len == 8 or
            (self.destination.len == 2 and le16(self.destination) < 0xfffe);
    }

    pub fn can_ack(self: Header) bool {
        return self.ack and (self.kind == 1 or self.kind == 3) and
            self.unicast() and (self.sequence != null or self.source.len != 0);
    }
};

const Reader = struct {
    rest: []const u8,

    fn take(self: *Reader, n: usize) error{Truncated}![]const u8 {
        if (n > self.rest.len) return error.Truncated;
        const prefix = self.rest[0..n];
        self.rest = self.rest[n..];
        return prefix;
    }
};

fn le16(bytes: []const u8) u16 {
    return @as(u16, bytes[0]) | (@as(u16, bytes[1]) << 8);
}

pub fn decode(bytes: []const u8) ?Header {
    return read(bytes) catch null;
}

fn read(bytes: []const u8) error{ Truncated, Malformed }!Header {
    if (bytes.len > Radio.max_frame_len) return error.Malformed;
    var cursor = Reader{ .rest = bytes };
    const control = le16(try cursor.take(2));
    const kind: u3 = @truncate(control);
    const version: u2 = @truncate(control >> 12);
    const dst: u2 = @truncate(control >> 10);
    const src: u2 = @truncate(control >> 14);
    const compressed = control & 0x40 != 0;
    const sequence_suppressed = control & 0x100 != 0;
    const ie = control & 0x200 != 0;
    const secured = control & 8 != 0;
    if (kind > 3 or version == 3 or dst == 1 or src == 1 or control & 0x80 != 0) return error.Malformed;
    if (version == 0 and secured) return error.Malformed;
    if (version < 2 and (sequence_suppressed or ie or (compressed and (src == 0 or dst == 0))))
        return error.Malformed;
    const sequence = if (sequence_suppressed) null else (try cursor.take(1))[0];
    const dest_pan_present, const source_pan_present = if (version < 2)
        .{ dst != 0, src != 0 and !compressed }
    else if (dst == 0)
        .{ src == 0 and compressed, src != 0 and !compressed }
    else if (src == 0 or (src == 3 and dst == 3))
        .{ !compressed, false }
    else
        .{ true, !compressed };
    const lengths = [4]usize{ 0, 0, 2, 8 };
    const destination_pan = if (dest_pan_present) le16(try cursor.take(2)) else null;
    const destination = try cursor.take(lengths[dst]);
    const source_pan = if (source_pan_present) le16(try cursor.take(2)) else destination_pan;
    const source = try cursor.take(lengths[src]);

    var encrypted = false;
    var security_level: u3 = 0;
    var key_index: ?u8 = null;
    if (secured) {
        const security = (try cursor.take(1))[0];
        const mic = [4]usize{ 0, 4, 8, 16 };
        const key_id = [4]usize{ 0, 1, 5, 9 };
        encrypted = security & 4 != 0;
        if (encrypted and kind == 0 and version < 2) return error.Malformed;
        if (security & 0xe0 != 0 or security & 7 == 0) return error.Malformed;
        security_level = @truncate(security);
        const aux_tail = try cursor.take(4 + key_id[security >> 3 & 3]);
        if (aux_tail.len == 5) key_index = aux_tail[4];
        const tail = mic[security & 3];
        if (cursor.rest.len < tail) return error.Truncated;
        cursor.rest = cursor.rest[0 .. cursor.rest.len - tail];
    }
    if (ie) {
        var payload_ies = false;
        var saw_ie = false;
        while (true) {
            if (enhanced and saw_ie and cursor.rest.len == 0) break;
            const descriptor = le16(try cursor.take(2));
            if (descriptor & 0x8000 != 0) return error.Malformed;
            const id = descriptor >> 7;
            const length = descriptor & 127;
            if (id == 126 or id == 127) {
                if (length != 0) return error.Malformed;
                payload_ies = id == 126 and !encrypted;
                break;
            }
            _ = try cursor.take(length);
            saw_ie = true;
        }
        while (payload_ies) {
            const descriptor = le16(try cursor.take(2));
            if (descriptor & 0x8000 == 0) return error.Malformed;
            const length = descriptor & 2047;
            if (descriptor >> 11 == 31) {
                if (length != 0) return error.Malformed;
                break;
            }
            _ = try cursor.take(length);
        }
    }
    return .{
        .kind = kind,
        .version = version,
        .sequence = sequence,
        .destination = destination,
        .source = source,
        .destination_pan = destination_pan,
        .source_pan = source_pan,
        .security = secured,
        .security_level = security_level,
        .key_index = key_index,
        .ack = control & 0x20 != 0,
        .pending = control & 0x10 != 0,
        .request = if (kind != 3) .no else if (cursor.rest.len == 0)
            return error.Truncated
        else if (encrypted and version == 2)
            .possible
        else if (cursor.rest[0] == 4)
            .known
        else
            .no,
    };
}

pub const AckSecurity = struct { key_index: u8, counter: u32 };

pub const Settings = struct {
    ack_security: ?AckSecurity = null,
    // Expected header IE octets excluding HT2. The air fixtures supply
    // independently chosen IE values to compare against the driver.
    ack_ies: []const u8 = &.{},
    pan: u16 = 0xffff,
    short: u16 = 0xffff,
    extended: [8]u8 = @splat(0),
    coordinator: bool = false,
    accept_unaddressed: bool = false,
    promiscuous: bool = false,
    idle: bool = true,
    /// The application's value. Unset, the driver sends at 20 dBm, on a C6's channel 26 at 15.
    power: ?i8 = null,
    threshold: i8 = -75,
    match_enabled: bool = false,
    entries: [32]?Radio.Address = @splat(null),

    pub fn power_for(self: *const Settings, channel: u8) i8 {
        if (self.power) |power| return power;
        return if (channel == 26 and !@import("portable-host-options").is_h2) 15 else 20;
    }

    fn accepts(self: *const Settings, frame: Header) bool {
        if (frame.kind == 2) return false;
        if (frame.kind == 0 and frame.version < 2)
            return frame.destination.len == 0 and frame.source_pan != null and
                (self.pan == 0xffff or frame.source_pan == self.pan or self.accept_unaddressed);
        if (self.accept_unaddressed and (frame.destination.len == 0 or frame.kind == 0))
            return frame.destination_pan == null or frame.destination_pan == self.pan or
                frame.destination_pan == 0xffff or (frame.kind == 0 and self.pan == 0xffff);
        if (frame.destination.len == 0) {
            const pan = frame.source_pan orelse frame.destination_pan;
            return (frame.kind == 0 and self.pan == 0xffff) or
                ((frame.kind == 0 or self.coordinator) and pan == self.pan);
        }
        if (frame.destination_pan) |pan| if (pan != 0xffff and pan != self.pan) return false;
        return if (frame.destination.len == 2)
            le16(frame.destination) == 0xffff or (self.short < 0xfffe and le16(frame.destination) == self.short)
        else
            std.mem.eql(u8, frame.destination, &self.extended);
    }

    fn pending(self: *const Settings, frame: Header) bool {
        if (frame.request == .no) return false;
        if (!self.match_enabled) return true;
        for (self.entries) |maybe| if (maybe) |entry| {
            switch (entry) {
                .short => |addr| if (frame.source.len == 2 and le16(frame.source) == addr) return true,
                .extended => |addr| if (std.mem.eql(u8, frame.source, &addr)) return true,
            }
        };
        return false;
    }
};

pub const Ack = struct {
    bytes: [max_ack_frame_len]u8 = @splat(0),
    len: u8 = 0,
    pending: bool = false,
    autonomous: bool,
};

pub const Reception = struct {
    accepted: bool = false,
    ack: ?Ack = null,
    // The radio has an enhanced ACK obligation, but no suitable key or MIC.
    withhold: bool = false,
};

pub fn receive(settings: *const Settings, bytes: []const u8, crc_good: bool) Reception {
    if (!crc_good or bytes.len > Radio.max_frame_len) return .{};
    if (settings.promiscuous) return .{ .accepted = true };
    const frame = decode(bytes) orelse return .{};
    if (!settings.accepts(frame)) return .{};
    if (!frame.can_ack()) return .{ .accepted = true };
    const needs_security = frame.version == 2 and frame.security;
    const security = if (needs_security) settings.ack_security else null;
    if (needs_security and !enhanced) return .{ .accepted = true };
    if (needs_security and (security == null or security.?.key_index != frame.key_index or
        security.?.counter == 0xffffffff or frame.security_level & 3 == 0))
        return .{ .accepted = true, .withhold = true };
    const pending = settings.pending(frame);
    var ack = Ack{ .pending = pending, .autonomous = frame.version < 2 };
    ack.bytes[0] = if (pending) 0x12 else 2;
    ack.bytes[1] = if (ack.autonomous) 0 else 0x20;
    ack.len = 2;
    if (frame.sequence) |sequence| {
        ack.bytes[2] = sequence;
        ack.len = 3;
    } else ack.bytes[1] |= 1;
    // An enhanced ACK is addressed to the request's source, if it has one.
    if (!ack.autonomous and frame.source.len != 0) {
        ack.bytes[1] |= if (frame.source.len == 2) 8 else 12;
        if (frame.source_pan) |pan| {
            ack.bytes[ack.len] = @truncate(pan);
            ack.bytes[ack.len + 1] = @truncate(pan >> 8);
            ack.len += 2;
        } else ack.bytes[0] |= 0x40;
        @memcpy(ack.bytes[ack.len..][0..frame.source.len], frame.source);
        ack.len += @intCast(frame.source.len);
    }
    if (security) |seal| {
        ack.bytes[0] |= 8;
        ack.bytes[ack.len] = 8 | @as(u8, frame.security_level);
        std.mem.writeInt(u32, ack.bytes[ack.len + 1 ..][0..4], seal.counter, .little);
        ack.bytes[ack.len + 5] = seal.key_index;
        ack.len += 6;
    }
    if (!ack.autonomous and settings.ack_ies.len != 0) {
        ack.bytes[1] |= 2;
        @memcpy(ack.bytes[ack.len..][0..settings.ack_ies.len], settings.ack_ies);
        ack.len += @intCast(settings.ack_ies.len);
        ack.bytes[ack.len..][0..2].* = .{ 0x80, 0x3f };
        ack.len += 2;
    }
    if (security != null) ack.len += (@as([4]u8, .{ 0, 4, 8, 16 }))[frame.security_level & 3];
    return .{ .accepted = true, .ack = ack };
}

pub fn peer_match(request: Header, bytes: []const u8, crc_good: bool) ?Header {
    if (!crc_good or !request.can_ack()) return null;
    const candidate = decode(bytes) orelse return null;
    if (candidate.kind != 2 or candidate.ack) return null;
    if (request.version < 2) {
        if (bytes.len != 3 or bytes[1] != 0 or bytes[0] & 0xef != 2 or request.sequence != candidate.sequence)
            return null;
    } else {
        if (candidate.version != 2 or request.sequence != candidate.sequence) return null;
        if (request.sequence == null) {
            if (!std.mem.eql(u8, candidate.destination, request.source)) return null;
            if (candidate.source.len != 0 and !std.mem.eql(u8, candidate.source, request.destination)) return null;
            if (candidate.destination_pan != null and request.source_pan != null and candidate.destination_pan != request.source_pan) return null;
            if (candidate.source.len != 0 and candidate.source_pan != null and request.destination_pan != null and candidate.source_pan != request.destination_pan) return null;
        }
    }
    return candidate;
}

test "reference frame resolves local broadcast PAN and builds an addressed enhanced ACK" {
    const settings = Settings{ .pan = 0x1234, .short = 1 };
    const legacy = receive(&settings, &.{ 0x21, 0x08, 9, 0xff, 0xff, 1, 0 }, true);
    try std.testing.expect(legacy.ack.?.autonomous);
    try std.testing.expectEqualSlices(u8, &.{ 2, 0, 9 }, legacy.ack.?.bytes[0..3]);
    const reply = receive(&settings, &.{ 0x61, 0xa9, 0x34, 0x12, 1, 0, 2, 0 }, true);
    try std.testing.expect(!reply.ack.?.autonomous);
    try std.testing.expectEqualSlices(u8, &.{ 2, 0x29, 0x34, 0x12, 2, 0 }, reply.ack.?.bytes[0..6]);
}
