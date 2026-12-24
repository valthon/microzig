//! Portable raw MAC validation and ACK rules. Frame slices exclude PHR and FCS.
const std = @import("std");
const header = @import("../header.zig");
const crc = std.hash.crc.@"CRC-16/KERMIT";
const enhanced = @import("../portable_enhanced.zig").enabled;

pub const Filter = struct {
    pan: u16 = 0xffff,
    short: u16 = 0xffff,
    extended: [8]u8 = @splat(0),
    coordinator: bool = false,
    promiscuous: bool = false,
    accept_unaddressed: if (enhanced) bool else void = if (enhanced) false else {},
};

pub const Ack = enum { none, legacy, enhanced };
pub const Reception = struct { deliver: bool = false, ack: Ack = .none };

pub fn channel_valid(channel: u8) linksection(".iram1.esp154") bool {
    return channel >= 11 and channel <= 26;
}

pub const Rx_DMA = struct { bytes: []const u8, rssi: i8, lqi: u8 };

/// ESP-IDF v6.1.1 esp_ieee802154_dev.c:ieee802154_rx_frame_info_update
/// uses the low seven PHR bits and places RSSI and LQI in the FCS positions.
/// esp32c6/ieee802154_ll.h sets the RSSI compensation to zero.
pub fn decode_rx_dma(dma: []const u8) linksection(".iram1.esp154") ?Rx_DMA {
    if (dma.len == 0) return null;
    const phr: usize = dma[0] & 0x7f;
    if (phr < 2 or dma.len <= phr) return null;
    return .{
        .bytes = dma[1 .. phr - 1],
        .rssi = @bitCast(dma[phr - 1]),
        .lqi = dma[phr],
    };
}

pub fn fcs(bytes: []const u8) [2]u8 {
    var result: [2]u8 = undefined;
    std.mem.writeInt(u16, &result, crc.hash(bytes), .little);
    return result;
}

pub const Parsed = struct { fields: header.Header, payload_start: usize, payload_end: usize };

pub fn parse(bytes: []const u8) linksection(".iram1.esp154") !Parsed {
    var implicit_end = false;
    const h = if (comptime enhanced)
        try header.parse_implicit_ies(bytes, &implicit_end)
    else
        try header.parse(bytes);
    const mic = if (h.auxiliary) |aux| header.security.mic_len(aux.level) else 0;
    if (h.payload_offset + mic > bytes.len) return error.InvalidFrame;
    const end = bytes.len - mic;
    var payload_start = h.payload_offset;
    if (bytes[1] & 2 != 0 and !(enhanced and implicit_end)) {
        // For legacy secured commands payload_offset also skips the command ID,
        // but only version 2 can carry IEs.
        const terminator = std.mem.readInt(u16, bytes[h.payload_offset - 2 ..][0..2], .little);
        const encrypted = if (h.auxiliary) |aux| aux.level >= 4 else false;
        if (terminator == 0x3f00 and !encrypted) {
            var offset = h.payload_offset;
            while (true) {
                if (end - offset < 2) return error.InvalidFrame;
                const descriptor = std.mem.readInt(u16, bytes[offset..][0..2], .little);
                offset += 2;
                if (descriptor & 0x8000 == 0) return error.InvalidFrame;
                const length = descriptor & 0x7ff;
                if (length > end - offset) return error.InvalidFrame;
                if (descriptor >> 11 & 0xf == 0xf) {
                    if (length != 0) return error.InvalidFrame;
                    payload_start = offset;
                    break;
                }
                offset += length;
            }
        }
    }
    const legacy_clear_command = h.version < 2 and h.auxiliary != null;
    if (bytes[0] & 7 == 3 and !legacy_clear_command and payload_start == end)
        return error.InvalidFrame;
    return .{ .fields = h, .payload_start = payload_start, .payload_end = end };
}

fn broadcast(address: []const u8) linksection(".iram1.esp154") bool {
    return std.mem.eql(u8, address, &.{ 0xff, 0xff });
}

fn correlatable(h: header.Header) linksection(".iram1.esp154") bool {
    return h.sequence != null or (h.version == 2 and h.source.len != 0);
}

// IEEE 802.15.4-2020 §§7.2.1.1.4, 7.5.6.2 and 7.5.6.4.
fn ack_eligible(fcf: u8, h: header.Header) linksection(".iram1.esp154") bool {
    const kind = fcf & 7;
    const unicast = switch (h.destination.len) {
        2 => std.mem.readInt(u16, h.destination[0..2], .little) < 0xfffe,
        8 => true,
        else => false,
    };
    return fcf & 0x20 != 0 and (kind == 1 or kind == 3) and unicast and correlatable(h);
}

pub fn validate_tx(bytes: []const u8) linksection(".iram1.esp154") error{InvalidFrame}!void {
    const h = (parse(bytes) catch return error.InvalidFrame).fields;
    if (bytes[0] & 7 == 2 and h.version < 2 and !legacy_ack_shape(bytes)) return error.InvalidFrame;
    if (ack_requested(bytes) and !ack_eligible(bytes[0], h))
        return error.InvalidFrame;
}

pub fn receive(filter: Filter, bytes: []const u8, crc_good: bool) linksection(".iram1.esp154") Reception {
    if (!crc_good or bytes.len > 125) return .{};
    if (filter.promiscuous) return .{ .deliver = true };
    const h = (parse(bytes) catch return .{}).fields;
    const kind = bytes[0] & 7;
    if (kind == 2) return .{};
    if (kind == 0 and h.version < 2) {
        const pan = h.source_pan orelse return .{};
        return .{ .deliver = h.destination.len == 0 and (filter.pan == 0xffff or pan == filter.pan or (enhanced and filter.accept_unaddressed)) };
    }
    if (enhanced and filter.accept_unaddressed) {
        if (h.destination_pan) |pan| {
            if (pan != filter.pan and pan != 0xffff and !(kind == 0 and filter.pan == 0xffff)) return .{};
        }
        if (h.destination.len == 0 or kind == 0) return .{ .deliver = true };
    }
    if (h.destination.len == 0) {
        const pan = h.source_pan orelse h.destination_pan;
        return .{ .deliver = if (kind == 0)
            filter.pan == 0xffff or pan == filter.pan
        else
            filter.coordinator and pan == filter.pan };
    }
    if (h.destination_pan) |pan| {
        if (pan != filter.pan and pan != 0xffff) return .{};
    }
    if (broadcast(h.destination)) return .{ .deliver = true };
    const local = if (h.destination.len == 2)
        filter.short < 0xfffe and std.mem.readInt(u16, h.destination[0..2], .little) == filter.short
    else
        std.mem.eql(u8, h.destination, &filter.extended);
    if (!local) return .{};
    const ack: Ack = if (!ack_eligible(bytes[0], h))
        .none
    else if (h.version < 2)
        .legacy
    else if (enhanced or h.auxiliary == null)
        .enhanced
    else
        .none;
    return .{ .deliver = true, .ack = ack };
}

fn legacy_ack_shape(bytes: []const u8) linksection(".iram1.esp154") bool {
    return bytes.len == 3 and bytes[0] & ~@as(u8, 0x10) == 2 and bytes[1] == 0;
}

pub fn match_ack(sent: []const u8, bytes: []const u8, crc_good: bool) linksection(".iram1.esp154") bool {
    if (!crc_good or bytes.len < 2 or bytes[0] & 7 != 2 or bytes[0] & 0x20 != 0) return false;
    const request = (parse(sent) catch return false).fields;
    if (!ack_eligible(sent[0], request)) return false;
    if (request.version < 2) {
        return legacy_ack_shape(bytes) and request.sequence == bytes[2];
    }
    const candidate = parse(bytes) catch return false;
    const reply = candidate.fields;
    if (reply.version != 2) return false;
    if (request.sequence) |seq| return reply.sequence == seq;
    return reply.sequence == null and reply.destination.len != 0 and
        std.mem.eql(u8, request.source, reply.destination) and
        (reply.source.len == 0 or std.mem.eql(u8, request.destination, reply.source)) and
        (reply.destination_pan == null or request.source_pan == null or reply.destination_pan == request.source_pan) and
        (reply.source.len == 0 or reply.source_pan == null or request.destination_pan == null or reply.source_pan == request.destination_pan);
}

pub fn enhanced_ack(dma: []u8, bytes: []const u8, pending: bool) linksection(".iram1.esp154") error{InvalidFrame}!void {
    if (dma.len < 3) return error.InvalidFrame;
    const len = header.ack(dma[1 .. dma.len - 2], bytes, null, &.{}) catch return error.InvalidFrame;
    dma[0] = @intCast(len + 2);
    if (pending) dma[1] |= 0x10;
    dma[len + 1 ..][0..2].* = .{ 0, 0 };
}

/// An encrypted command may be a Data Request. An unsecured command must
/// carry the identifier. Legacy secured command identifiers remain in clear.
pub fn possible_data_request(bytes: []const u8) linksection(".iram1.esp154") bool {
    const parsed = parse(bytes) catch return false;
    const h = parsed.fields;
    if (bytes[0] & 7 != 3) return false;
    if (h.auxiliary) |aux| {
        if (h.version < 2) return bytes[h.payload_offset - 1] == 4;
        if (aux.level >= 4) return h.payload_offset < parsed.payload_end;
    }
    return parsed.payload_start < parsed.payload_end and bytes[parsed.payload_start] == 4;
}

pub fn known_data_request(bytes: []const u8) linksection(".iram1.esp154") bool {
    const h = (parse(bytes) catch return false).fields;
    if (h.version == 2 and h.auxiliary != null and h.auxiliary.?.level >= 4) return false;
    return possible_data_request(bytes);
}

pub fn source(bytes: []const u8) linksection(".iram1.esp154") []const u8 {
    return (parse(bytes) catch return &.{}).fields.source;
}

pub fn pending_response(sent: []const u8, ack: []const u8) linksection(".iram1.esp154") bool {
    return match_ack(sent, ack, true) and ack[0] & 0x18 == 0x10 and known_data_request(sent);
}

pub fn ack_requested(bytes: []const u8) linksection(".iram1.esp154") bool {
    return bytes.len > 0 and bytes[0] & 0x20 != 0;
}

pub fn ack_wait_us(bytes: []const u8) linksection(".iram1.esp154") u32 {
    // C6 full enhanced ACK: budget 400 µs through observed ACK SFD,
    // then 128 PHY octets through FCS, plus one symbol for completion.
    return if (bytes[1] >> 4 & 3 == 2) 282 * 16 else 54 * 16;
}
