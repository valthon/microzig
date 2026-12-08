//! IEEE 802.15.4 MAC headers. All slices exclude the PHR and FCS.
const std = @import("std");
const Radio = @import("../base/IEEE802154_Radio.zig");
const ccm = @import("ccm.zig");

pub const Error = error{ InvalidFrame, UnsupportedFrame };
pub const FrameType = enum(u2) { beacon, data, ack, command };
pub const Reception = enum { reject, accept, ack };
pub const max_ack_frame_len = 64 - Radio.fcs_len;

pub const Security = struct {
    level: u3,
    key_mode: u2,
    key_index: ?u8,
    counter: ?u32,
};

pub const Header = struct {
    frame_type: FrameType,
    version: u2,
    sequence: ?u8,
    ack_requested: bool,
    frame_pending: bool,
    destination_pan: ?u16,
    /// Effective source PAN, including an elided PAN shared with the destination.
    source_pan: ?u16,
    destination: ?Radio.Address,
    source: ?Radio.Address,
    security_enabled: bool,
    auxiliary_offset: usize,
    security: ?Security,
    header_ies: []const u8,
    /// Whether Header Termination 1 announces payload IEs at payload_offset.
    payload_ies_present: bool,
    payload_offset: usize,
    /// End of payload / start of MIC.
    payload_end: usize,

    pub fn requests_ack(self: *const Header) bool {
        if (!self.ack_requested or self.sequence == null) return false;
        if (self.frame_type != .data and self.frame_type != .command) return false;
        if (self.version == 2 and self.source == null) return false;
        return switch (self.destination orelse return false) {
            .short => |short| short < 0xfffe,
            .extended => true,
        };
    }
};

const AddressMode = enum(u2) { none, reserved, short, extended };

fn take(rest: *[]const u8, len: usize) Error![]const u8 {
    if (rest.len < len) return error.InvalidFrame;
    const bytes = rest.*[0..len];
    rest.* = rest.*[len..];
    return bytes;
}

fn take_pan(rest: *[]const u8) Error!u16 {
    return std.mem.readInt(u16, (try take(rest, 2))[0..2], .little);
}

fn take_address(rest: *[]const u8, mode: AddressMode) Error!?Radio.Address {
    return switch (mode) {
        .none => null,
        .reserved => error.InvalidFrame,
        .short => .{ .short = try take_pan(rest) },
        .extended => .{ .extended = (try take(rest, 8))[0..8].* },
    };
}

const PanPresence = struct { destination: bool, source: bool };

/// IEEE 802.15.4-2015 Table 7-2. Enumerate the cases with elided PAN IDs.
fn pan_presence(version: u2, dst: AddressMode, src: AddressMode, compressed: bool) Error!PanPresence {
    if (dst == .reserved or src == .reserved) return error.InvalidFrame;
    if (version < 2) {
        if (compressed and (dst == .none or src == .none)) return error.InvalidFrame;
        return .{ .destination = dst != .none, .source = src != .none and !compressed };
    }
    if (dst == .none) {
        if (src == .none) return .{ .destination = compressed, .source = false };
        return .{ .destination = false, .source = !compressed };
    }
    if (src == .none or (dst == .extended and src == .extended)) {
        return .{ .destination = !compressed, .source = false };
    }
    return .{ .destination = true, .source = !compressed };
}

fn take_security(rest: *[]const u8, version: u2) Error!Security {
    const control = (try take(rest, 1))[0];
    const level: u3 = @truncate(control);
    const key_mode: u2 = @truncate(control >> 3);
    const counter_suppressed = version == 2 and control & 0x20 != 0;
    if (level == 0) return error.UnsupportedFrame;
    const counter = if (counter_suppressed) null else std.mem.readInt(u32, (try take(rest, 4))[0..4], .little);
    const key_len: usize = switch (key_mode) {
        0 => 0,
        1 => 1,
        2 => 5,
        3 => 9,
    };
    const key = try take(rest, key_len);
    return .{
        .level = level,
        .key_mode = key_mode,
        .key_index = if (key.len == 0) null else key[key.len - 1],
        .counter = counter,
    };
}

pub const csl_ie_id = 0x1a;
pub const vendor_ie_id = 0;
const termination_1 = 0x7e;
const termination_2 = 0x7f;

pub const HeaderIe = struct {
    id: u8,
    bytes: []const u8,
};

/// Consume one header IE, including a terminator if present.
pub fn next_header_ie(rest: *[]const u8) Error!?HeaderIe {
    if (rest.len > Radio.max_frame_len) return error.InvalidFrame;
    if (rest.len == 0) return null;
    const descriptor = try take_pan(rest);
    if (descriptor & 0x8000 != 0) return error.InvalidFrame;
    const id: u8 = @truncate(descriptor >> 7);
    const len = descriptor & 0x7f;
    if ((id == termination_1 or id == termination_2) and len != 0) return error.InvalidFrame;
    return .{ .id = id, .bytes = try take(rest, len) };
}

/// Parse addressing, auxiliary security and header IEs. Payload, payload IEs,
/// legacy 2003 security and received MIC verification belong to the stack.
pub fn parse(bytes: []const u8) Error!Header {
    var result: Header = undefined;
    try parse_into(bytes, &result);
    return result;
}

/// Parse directly into the caller's header storage.
pub fn parse_into(bytes: []const u8, result: *Header) Error!void {
    if (bytes.len > Radio.max_frame_len) return error.InvalidFrame;
    var rest = bytes;
    const fcf = try take_pan(&rest);
    const version: u2 = @truncate(fcf >> 12);
    if (version == 3 or fcf & 7 > 3) return error.UnsupportedFrame;
    const frame_type: FrameType = @fromBackingInt(@intCast(@as(u2, @truncate(fcf))));
    const dst: AddressMode = @fromBackingInt(@intCast(@as(u2, @truncate(fcf >> 10))));
    const src: AddressMode = @fromBackingInt(@intCast(@as(u2, @truncate(fcf >> 14))));
    const present = try pan_presence(version, dst, src, fcf & 0x40 != 0);
    const sequence = if (version == 2 and fcf & 0x100 != 0) null else (try take(&rest, 1))[0];
    const destination_pan = if (present.destination) try take_pan(&rest) else null;
    const destination = try take_address(&rest, dst);
    const source_pan = if (present.source) try take_pan(&rest) else if (src != .none) destination_pan else null;
    const source = try take_address(&rest, src);
    const auxiliary_offset = bytes.len - rest.len;
    const security_enabled = fcf & 8 != 0;
    const security = if (security_enabled and version != 0) try take_security(&rest, version) else null;
    const mic_len = if (security) |aux| ccm.mic_len(aux.level) else 0;
    if (rest.len < mic_len) return error.InvalidFrame;
    const payload_end = bytes.len - mic_len;
    rest = rest[0 .. rest.len - mic_len];

    var ies: []const u8 = &.{};
    var payload_ies_present = false;
    if (version == 2 and fcf & 0x200 != 0) {
        const start = rest;
        while (try next_header_ie(&rest)) |ie| {
            ies = start[0 .. start.len - rest.len];
            if (ie.id == termination_1 or ie.id == termination_2) {
                payload_ies_present = ie.id == termination_1;
                if (payload_ies_present and rest.len < 2) return error.InvalidFrame;
                break;
            }
        } else {
            // Table 7-6: an empty payload needs no header termination.
            if (ies.len == 0) return error.InvalidFrame;
        }
    }
    // For 2006 security the clear command identifier is authenticated with the header.
    if (version == 1 and frame_type == .command and security != null) _ = try take(&rest, 1);

    result.frame_type = frame_type;
    result.version = version;
    result.sequence = sequence;
    result.ack_requested = fcf & 0x20 != 0;
    result.frame_pending = fcf & 0x10 != 0;
    result.destination_pan = destination_pan;
    result.source_pan = source_pan;
    result.destination = destination;
    result.source = source;
    result.security_enabled = security_enabled;
    result.auxiliary_offset = auxiliary_offset;
    result.security = security;
    result.header_ies = ies;
    result.payload_ies_present = payload_ies_present;
    result.payload_offset = payload_end - rest.len;
    result.payload_end = payload_end;
}

pub const Filter = struct {
    pan: u16,
    short: u16,
    extended: [8]u8,
    alternate_short: ?u16 = null,
    pan_coordinator: bool = false,
    /// Thread's rule: needs no destination address and checks no source PAN.
    accept_unaddressed: bool = false,
    promiscuous: bool = false,
    auto_ack: bool = true,
};

/// Address filtering for ordinary RX. The caller handles CRC and ACK admission
/// during its own TX. An ack result still requires any applicable key checks.
pub fn filter(bytes: []const u8, settings: Filter) Reception {
    if (settings.promiscuous) return .accept;
    const parsed = parse(bytes) catch return .reject;
    return filter_header(&parsed, &settings);
}

/// Use an already parsed header when RX also needs to build an ACK.
pub fn filter_header(header: *const Header, settings: *const Filter) Reception {
    if (settings.promiscuous) return .accept;
    switch (header.frame_type) {
        .ack => return .reject,
        .beacon => {
            if (header.version < 2 and header.destination != null) return .reject;
            const pan = header.destination_pan orelse if (settings.accept_unaddressed) return .accept else header.source_pan orelse return if (header.version == 2 and settings.pan == 0xffff) .accept else .reject;
            return if (settings.pan == 0xffff or pan == settings.pan) .accept else .reject;
        },
        .data, .command => {},
    }
    if (header.destination_pan) |pan| {
        if (pan != settings.pan and pan != 0xffff) return .reject;
    }
    switch (header.destination orelse return if (settings.accept_unaddressed or
        (settings.pan_coordinator and header.source_pan == settings.pan)) .accept else .reject) {
        .short => |short| {
            if (short == 0xffff) return .accept;
            if (short == 0xfffe or (short != settings.short and short != settings.alternate_short)) return .reject;
        },
        .extended => |extended| if (!std.mem.eql(u8, &extended, &settings.extended)) return .reject,
    }
    return if (settings.auto_ack and header.requests_ack()) .ack else .accept;
}

/// Match only the ACK format for this attempt. The caller checks channel,
/// timing and CRC, and the stack verifies any received security.
pub fn ack_matches(sent: Header, received: []const u8) bool {
    if (!sent.requests_ack()) return false;
    if (sent.version < 2) {
        if (received.len != 3) return false;
        const fcf = std.mem.readInt(u16, received[0..2], .little);
        // An immediate ACK has neither addresses nor security. Ignore unused bits.
        return fcf & 0xcc0f == 2 and (fcf >> 12) & 3 < 2 and sent.sequence == received[2];
    }
    if (received.len > max_ack_frame_len) return false;
    const ack = parse(received) catch return false;
    return ack.version == 2 and ack.frame_type == .ack and ack.sequence == sent.sequence and
        std.meta.eql(sent.source, ack.destination);
}

pub fn peer_matches(peer: *const Radio.Peer, address: *const ?Radio.Address) bool {
    return switch (address.* orelse return false) {
        .short => |short| short < 0xfffe and short == peer.short,
        .extended => |*extended| std.mem.eql(u8, extended, &peer.extended),
    };
}

/// The caller supplies the source-match result from its own address table.
/// Disabled matching sets pending for enhanced ACKs and possible legacy polls.
pub fn frame_pending(header: *const Header, bytes: []const u8, match_enabled: bool, source_matched: bool) bool {
    if (header.version < 2) {
        if (header.frame_type != .command) return false;
        if (!header.security_enabled and
            (header.payload_offset >= bytes.len or bytes[header.payload_offset] != 0x04)) return false;
    }
    return !match_enabled or (header.source != null and source_matched);
}

test "Table 7-2 PAN ID presence for every address mode and compression bit" {
    const expect = std.testing.expectEqual;
    // Indexed by destination and source mode in the order none, short, extended.
    // Each entry is a pair of masks (destination bit 0, source bit 1).
    const cases = [3][3][2]u2{
        .{ .{ 0, 1 }, .{ 2, 0 }, .{ 2, 0 } },
        .{ .{ 1, 0 }, .{ 3, 1 }, .{ 3, 1 } },
        .{ .{ 1, 0 }, .{ 3, 1 }, .{ 1, 0 } },
    };
    const lengths = [4]usize{ 0, 0, 2, 8 };
    for (0..4) |dst| for (0..4) |src| for (0..2) |compressed| {
        var bytes: [23]u8 = @splat(0xa5);
        bytes[0] = 1 | (@as(u8, @intCast(compressed)) << 6);
        bytes[1] = 0x20 | (@as(u8, @intCast(dst)) << 2) | (@as(u8, @intCast(src)) << 6);
        if (dst == 1 or src == 1) {
            try std.testing.expectError(error.InvalidFrame, parse(&bytes));
            continue;
        }
        const mask = cases[dst - @intFromBool(dst != 0)][src - @intFromBool(src != 0)][compressed];
        var end: usize = 3;
        if (mask & 1 != 0) {
            @memcpy(bytes[end..][0..2], &[_]u8{ 0x34, 0x12 });
            end += 2;
        }
        end += lengths[dst];
        if (mask & 2 != 0) {
            @memcpy(bytes[end..][0..2], &[_]u8{ 0x78, 0x56 });
            end += 2;
        }
        end += lengths[src];
        const header = try parse(bytes[0..end]);
        try expect(end, header.payload_offset);
        try expect(if (mask & 1 != 0) @as(?u16, 0x1234) else null, header.destination_pan);
        try expect(if (mask & 2 != 0) @as(?u16, 0x5678) else if (src != 0) header.destination_pan else null, header.source_pan);
        for (0..end) |n| try std.testing.expectError(error.InvalidFrame, parse(bytes[0..n]));
    };
}

test "promiscuous receive bypasses reserved version and unsupported frame types" {
    const settings: Filter = .{ .pan = 0x1234, .short = 1, .extended = @splat(1) };
    for (0..4) |version| for (0..8) |kind| {
        const bytes = [3]u8{ @intCast(kind), @as(u8, @intCast(version)) << 4, 0 };
        if (version == 3 or kind > 3) {
            try std.testing.expectError(error.UnsupportedFrame, parse(&bytes));
            try std.testing.expectEqual(Reception.reject, filter(&bytes, settings));
        }
        var capture = settings;
        capture.promiscuous = true;
        try std.testing.expectEqual(Reception.accept, filter(&bytes, capture));
    };
}

test "filter for PAN, alternate short address, broadcast and sequence suppression" {
    const settings: Filter = .{ .pan = 0x1234, .short = 1, .alternate_short = 2, .extended = @splat(1) };
    var bytes = [9]u8{ 0x61, 0xa8, 9, 0x34, 0x12, 2, 0, 3, 0 };
    try std.testing.expectEqual(Reception.ack, filter(&bytes, settings));
    bytes[3] = 0x35;
    try std.testing.expectEqual(Reception.reject, filter(&bytes, settings));
    @memcpy(bytes[3..5], &[_]u8{ 0xff, 0xff });
    try std.testing.expectEqual(Reception.ack, filter(&bytes, settings));
    @memcpy(bytes[5..7], &[_]u8{ 0xff, 0xff });
    try std.testing.expectEqual(Reception.accept, filter(&bytes, settings));
    @memcpy(bytes[5..7], &[_]u8{ 0xfe, 0xff });
    try std.testing.expectEqual(Reception.reject, filter(&bytes, settings));
    const suppressed = [_]u8{ 0x61, 0xa9, 0x34, 0x12, 1, 0, 3, 0 };
    try std.testing.expectEqual(@as(?u8, null), (try parse(&suppressed)).sequence);
    try std.testing.expectEqual(Reception.accept, filter(&suppressed, settings));
}

test "accept_unaddressed ignores the source PAN and never ACKs" {
    const thread: Filter = .{ .pan = 0x1234, .short = 1, .extended = @splat(1), .accept_unaddressed = true };
    var plain = thread;
    plain.accept_unaddressed = false;
    var coordinator = plain;
    coordinator.pan_coordinator = true;
    // Data and command from another PAN, legacy and version 2, ACK requested.
    // A beacon, then a version-2 frame with neither address nor PAN.
    for ([_][]const u8{
        &.{ 0x21, 0x80, 9, 0x78, 0x56, 2, 0 },
        &.{ 0x23, 0x80, 9, 0x78, 0x56, 2, 0, 4 },
        &.{ 0x21, 0xa0, 9, 0x78, 0x56, 2, 0 },
        &.{ 0x61, 0xa0, 9, 2, 0 },
        &.{ 0x00, 0x80, 9, 0x78, 0x56, 2, 0 },
        &.{ 0x21, 0x20, 9 },
    }) |bytes| {
        try std.testing.expectEqual(Reception.accept, filter(bytes, thread));
        try std.testing.expectEqual(Reception.reject, filter(bytes, plain));
        try std.testing.expectEqual(Reception.reject, filter(bytes, coordinator));
    }
    // A destination PAN still has to match, with or without an address.
    for ([_][]const u8{
        &.{ 0x61, 0x88, 9, 0x78, 0x56, 1, 0, 2, 0 },
        &.{ 0x61, 0x20, 9, 0x78, 0x56 },
    }) |bytes| try std.testing.expectEqual(Reception.reject, filter(bytes, thread));
}

test "ACK matching selects immediate or enhanced EUI or short destination plus DSN" {
    const legacy = try parse(&.{ 0x61, 0x88, 9, 0x34, 0x12, 1, 0, 2, 0 });
    const enhanced = try parse(&.{ 0x61, 0xa8, 9, 0x34, 0x12, 1, 0, 2, 0 });
    const immediate = &.{ 0x12, 0x00, 9 };
    const addressed = &.{ 0x42, 0x28, 9, 2, 0 };
    try std.testing.expect(ack_matches(legacy, immediate));
    try std.testing.expect(!ack_matches(legacy, addressed));
    try std.testing.expect(!ack_matches(enhanced, immediate));
    try std.testing.expect(ack_matches(enhanced, addressed));
    try std.testing.expect(!ack_matches(enhanced, &.{ 0x42, 0x28, 10, 2, 0 }));
    try std.testing.expect(!ack_matches(enhanced, &.{ 0x42, 0x28, 9, 3, 0 }));
    try std.testing.expect(!ack_matches(enhanced, &.{ 2, 0x20, 9 }));
    const extended = try parse(&.{ 0x61, 0xe8, 9, 0x34, 0x12, 1, 0, 2, 3, 4, 5, 6, 7, 8, 9 });
    try std.testing.expect(ack_matches(extended, &.{ 0x42, 0x2c, 9, 2, 3, 4, 5, 6, 7, 8, 9 }));
}

test "HT1 and HT2, unknown header IEs and unterminated ACK" {
    // Unknown ID 0x01, one octet, then a terminator and payload.
    var bytes = [_]u8{ 1, 0x22, 4, 0x81, 0, 0xab, 0, 0x3f, 0, 0x80 };
    const ht1 = try parse(&bytes);
    try std.testing.expect(ht1.payload_ies_present);
    try std.testing.expectEqual(@as(usize, 8), ht1.payload_offset);
    for ([_]usize{ 0, 1, 2, 3, 4, 5, 7, 8, 9 }) |n| try std.testing.expectError(error.InvalidFrame, parse(bytes[0..n]));
    try std.testing.expectEqual(@as(usize, 6), (try parse(bytes[0..6])).payload_offset);
    bytes[6] = 0x80;
    try std.testing.expect(!(try parse(&bytes)).payload_ies_present);
    bytes[6] = 0x81;
    try std.testing.expectError(error.InvalidFrame, parse(&bytes));
    bytes[0] = 2;
    const ack = try parse(bytes[0..6]);
    try std.testing.expectEqual(@as(usize, 6), ack.payload_offset);
    var ies = ack.header_ies;
    const ie = (try next_header_ie(&ies)).?;
    try std.testing.expectEqual(@as(u8, 1), ie.id);
    try std.testing.expectEqualSlices(u8, &.{0xab}, ie.bytes);
    try std.testing.expectEqual(@as(?HeaderIe, null), try next_header_ie(&ies));
    bytes[4] = 0x80; // Payload IE descriptor before header termination.
    try std.testing.expectError(error.InvalidFrame, parse(bytes[0..6]));
}

test "pending follows source match on enhanced data and legacy polls only" {
    var bytes = [_]u8{ 0x61, 0xa8, 9, 0x34, 0x12, 1, 0, 2, 0, 4 };
    var header = try parse(&bytes);
    try std.testing.expect(frame_pending(&header, &bytes, true, true));
    try std.testing.expect(!frame_pending(&header, &bytes, true, false));
    try std.testing.expect(frame_pending(&header, &bytes, false, false));
    bytes[1] = 0x88;
    header = try parse(&bytes);
    try std.testing.expect(!frame_pending(&header, &bytes, true, true));
    bytes[0] = 0x63;
    header = try parse(&bytes);
    try std.testing.expect(frame_pending(&header, &bytes, true, true));
    try std.testing.expect(!frame_pending(&header, &bytes, true, false));
    try std.testing.expect(!frame_pending(&header, bytes[0..9], true, true));
}

test "auxiliary security key modes and MIC truncation" {
    const base = [_]u8{ 0x0a, 0x22, 9, 0, 0x78, 0x56, 0x34, 0x12 };
    for ([_]usize{ 0, 1, 5, 9 }, 0..) |key_len, mode| {
        var bytes: [24]u8 = @splat(0);
        @memcpy(bytes[0..base.len], &base);
        bytes[3] = 5 | (@as(u8, @intCast(mode)) << 3);
        const ie_start = base.len + key_len;
        if (key_len != 0) bytes[ie_start - 1] = 7;
        @memcpy(bytes[ie_start..][0..3], &[_]u8{ 0x81, 0, 4 });
        const len = ie_start + 3 + 4;
        const header = try parse(bytes[0..len]);
        try std.testing.expectEqual(ie_start + 3, header.payload_offset);
        try std.testing.expectEqual(header.payload_offset, header.payload_end);
        try std.testing.expectEqual(@as(?u32, 0x12345678), header.security.?.counter);
        try std.testing.expectEqual(@as(u2, @intCast(mode)), header.security.?.key_mode);
        try std.testing.expectEqual(if (key_len == 0) null else @as(?u8, 7), header.security.?.key_index);
        for (0..len) |n| try std.testing.expectError(error.InvalidFrame, parse(bytes[0..n]));
    }
}

test "random MPDU prefixes are bounded" {
    var prng = std.Random.DefaultPrng.init(0xabcd);
    const random = prng.random();
    var bytes: [Radio.max_frame_len + 1]u8 = undefined;
    for (0..512) |_| {
        random.bytes(&bytes);
        for (0..bytes.len + 1) |len| {
            const result = parse(bytes[0..len]);
            if (result) |header| {
                try std.testing.expect(header.auxiliary_offset <= header.payload_offset);
                try std.testing.expect(header.payload_offset <= header.payload_end);
                try std.testing.expect(header.payload_end <= len);
            } else |err| switch (err) {
                error.InvalidFrame, error.UnsupportedFrame => {},
            }
        }
    }
}
