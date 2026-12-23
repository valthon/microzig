//! Enhanced ACK construction. The caller owns address filtering, key selection,
//! counter reservation, and the transmit clock.
const std = @import("std");
const Radio = @import("../base/IEEE802154_Radio.zig");
const frame = @import("frame.zig");
const ccm = @import("ccm.zig");

const csl_unit_us = 160;

pub const Csl = struct {
    config: *const Radio.Csl,
    sample_us: u64,
    /// Time of the first MAC header symbol of this ACK.
    reference_us: u64,
};

pub const Probing = struct {
    peer: *const Radio.Peer,
    metrics: Radio.LinkMetrics,
    lqi: u8,
    rssi_dbm: i8,
    sensitivity_dbm: i8,
};

pub const Options = struct {
    frame_pending: bool = false,
    /// A counter reserved under the received key index, or null when that key
    /// cannot secure this ACK. Ignored for unsecured frames.
    counter: ?u32 = null,
    csl: ?*const Csl = null,
    probing: ?*const Probing = null,
};

pub const Built = struct {
    len: usize,
    /// The empty payload and reserved MIC both start here.
    header_len: usize,
};

pub const Error = ccm.Error || error{ NoAck, InvalidMetrics, NoSpace };
pub const Correlation = enum { thread, esp };

/// Time to the next sample modulo the period, rounded to the nearest CSL unit.
/// Phase zero is represented by a whole period. Period zero disables CSL.
pub fn csl_phase(period: u16, reference_us: u64, sample_us: u64) ?u16 {
    if (period == 0) return null;
    const period_us = @as(u32, period) * csl_unit_us;
    const delta = if (sample_us >= reference_us)
        reduce_time(sample_us - reference_us, period_us)
    else
        period_us - reduce_time(reference_us - sample_us, period_us);
    const phase = (delta + csl_unit_us / 2) / csl_unit_us;
    return if (phase == 0) period else @intCast(phase);
}

// A CSL period fits in 24 bits. Reduce one byte at a time for distant
// timestamps so the division stays 32-bit even on a Cortex-M.
fn reduce_time(delta: u64, period_us: u32) u32 {
    if (delta <= std.math.maxInt(u32)) return @as(u32, @truncate(delta)) % period_us;
    const upper: u32 = @truncate(delta >> 32);
    const lower: u32 = @truncate(delta);
    var remainder = upper % period_us;
    inline for (.{ 24, 16, 8, 0 }) |shift| {
        remainder = ((remainder << 8) | @as(u8, @truncate(lower >> shift))) % period_us;
    }
    return remainder;
}

const CslIe = struct { phase: u16, period: u16 };

fn csl_ie(csl: *const Csl, source: *const ?Radio.Address) ?CslIe {
    if (!frame.peer_matches(&csl.config.peer, source)) return null;
    const phase = csl_phase(csl.config.period, csl.reference_us, csl.sample_us) orelse return null;
    return .{ .phase = phase, .period = csl.config.period };
}

fn scale_metric(value: i16) u8 {
    const clamped: u16 = @intCast(std.math.clamp(value, 0, 130));
    return @intCast((clamped * 255 + 65) / 130);
}

const ProbingIe = struct { bytes: [2]u8 = undefined, len: usize = 0 };

fn probing_ie(probing: *const Probing, source: *const ?Radio.Address) Error!ProbingIe {
    var result: ProbingIe = .{};
    if (!frame.peer_matches(probing.peer, source)) return result;
    const metrics = probing.metrics;
    if (metrics.lqi and metrics.link_margin and metrics.rssi) return error.InvalidMetrics;
    if (metrics.lqi) {
        result.bytes[result.len] = probing.lqi;
        result.len += 1;
    }
    if (metrics.link_margin) {
        result.bytes[result.len] = scale_metric(@as(i16, probing.rssi_dbm) - probing.sensitivity_dbm);
        result.len += 1;
    }
    if (metrics.rssi) {
        result.bytes[result.len] = scale_metric(@as(i16, probing.rssi_dbm) + 130);
        result.len += 1;
    }
    return result;
}

fn write_ie_descriptor(out: *[2]u8, id: u8, len: u7) void {
    std.mem.writeInt(u16, out, (@as(u16, id) << 7) | len, .little);
}

/// Build an enhanced ACK without PHR/FCS. The caller may seal the finished
/// header with CCM* after arming the radio. MIC bytes are left zero.
/// All checks run before any bytes are written.
pub fn build(out: []u8, received: *const frame.Header, options: *const Options) Error!Built {
    return build_with_correlation(.thread, out, received, options);
}

pub fn build_with_correlation(comptime correlation: Correlation, out: []u8, received: *const frame.Header, options: *const Options) Error!Built {
    if (received.version != 2) return error.NoAck;
    const sequence = received.sequence;
    if (correlation == .thread) {
        if (!received.requests_ack()) return error.NoAck;
    } else {
        const destination = received.destination orelse return error.NoAck;
        if (!received.ack_requested or (received.frame_type != .data and received.frame_type != .command) or
            (destination == .short and destination.short >= 0xfffe) or
            (sequence == null and received.source == null)) return error.NoAck;
    }
    const address = received.source;
    const security = received.security;
    const secured = security != null;
    var counter: u32 = undefined;
    var key_index: u8 = undefined;
    var mic_len: usize = 0;
    if (security) |aux| {
        mic_len = ccm.mic_len(aux.level);
        if (mic_len == 0 or aux.key_mode != 1) return error.NoAck;
        key_index = aux.key_index orelse return error.NoAck;
        counter = options.counter orelse return error.NoAck;
        try ccm.check_counter(counter);
    }

    const csl = if (options.csl) |config| csl_ie(config, &received.source) else null;
    const probe = if (options.probing) |config| try probing_ie(config, &received.source) else ProbingIe{};
    const ies_len = @as(usize, if (csl != null) 6 else 0) + if (probe.len != 0) 6 + probe.len else 0;
    const terminate_ies = correlation == .esp and ies_len != 0;
    // OpenThread's GenerateEnhAck falls back to the received destination PAN
    // if there's no source PAN on the wire. The Thread variant answers no
    // request without a source.
    const pan = if (correlation == .thread or address != null)
        received.source_pan orelse received.destination_pan
    else
        null;
    const address_len: usize = if (address) |source| switch (source) {
        .short => 2,
        .extended => 8,
    } else 0;
    const len = 2 + @as(usize, @intFromBool(sequence != null)) + @as(usize, if (pan != null) 2 else 0) + address_len +
        @as(usize, if (secured) 6 else 0) + ies_len + (if (terminate_ies) @as(usize, 2) else 0) + mic_len;
    if (out.len < len or len > frame.max_ack_frame_len) return error.NoSpace;

    const dest_mode: u8 = if (address) |source| switch (source) {
        .short => 2,
        .extended => 3,
    } else 0;
    out[0] = 2 | (@as(u8, @intFromBool(secured)) << 3) |
        (@as(u8, @intFromBool(options.frame_pending)) << 4) |
        (@as(u8, @intFromBool(address != null and pan == null)) << 6);
    out[1] = 0x20 | (dest_mode << 2) | (@as(u8, @intFromBool(ies_len != 0)) << 1) |
        @as(u8, @intFromBool(sequence == null));
    var offset: usize = 2;
    if (sequence) |dsn| {
        out[offset] = dsn;
        offset += 1;
    }
    if (pan) |id| {
        std.mem.writeInt(u16, out[offset..][0..2], id, .little);
        offset += 2;
    }
    if (address) |source| switch (source) {
        .short => |short| std.mem.writeInt(u16, out[offset..][0..2], short, .little),
        .extended => |*extended| @memcpy(out[offset..][0..8], extended),
    };
    offset += address_len;
    if (security) |aux| {
        out[offset] = 0x08 | @as(u8, aux.level);
        std.mem.writeInt(u32, out[offset + 1 ..][0..4], counter, .little);
        out[offset + 5] = key_index;
        offset += 6;
    }
    if (csl) |ie| {
        write_ie_descriptor(out[offset..][0..2], frame.csl_ie_id, 4);
        std.mem.writeInt(u16, out[offset + 2 ..][0..2], ie.phase, .little);
        std.mem.writeInt(u16, out[offset + 4 ..][0..2], ie.period, .little);
        offset += 6;
    }
    if (probe.len != 0) {
        write_ie_descriptor(out[offset..][0..2], frame.vendor_ie_id, @intCast(4 + probe.len));
        // Thread OUI 0xeab89b in little-endian order, followed by subtype 0.
        @memcpy(out[offset + 2 ..][0..4], &[_]u8{ 0x9b, 0xb8, 0xea, 0 });
        @memcpy(out[offset + 6 ..][0..probe.len], probe.bytes[0..probe.len]);
        offset += 6 + probe.len;
    }
    if (terminate_ies) {
        // Header Termination 2, with no payload IE list.
        write_ie_descriptor(out[offset..][0..2], 0x7f, 0);
        offset += 2;
    }
    @memset(out[offset..len], 0);
    return .{ .len = len, .header_len = offset };
}

test "enhanced ACK echoes DSN, source and security with a fresh counter" {
    const bytes = [_]u8{ 0x69, 0xa8, 9, 0x34, 0x12, 1, 0, 2, 0, 0x0e, 10, 0, 0, 0, 7 } ++ @as([8]u8, @splat(0));
    const header = try frame.parse(&bytes);
    var out: [frame.max_ack_frame_len]u8 = @splat(0xa5);
    const expect_error = std.testing.expectError;
    try expect_error(error.NoAck, build(&out, &header, &.{}));
    try expect_error(error.CounterExhausted, build(&out, &header, &.{ .counter = 0xffffffff }));
    try expect_error(error.NoSpace, build(out[0..18], &header, &.{ .counter = 20 }));
    try std.testing.expectEqual(@as([out.len]u8, @splat(0xa5)), out);
    const built = try build(&out, &header, &.{ .counter = 20, .frame_pending = true });
    const expected = [_]u8{ 0x1a, 0x28, 9, 0x34, 0x12, 2, 0, 0x0e, 20, 0, 0, 0, 7 } ++ @as([8]u8, @splat(0));
    try std.testing.expectEqualSlices(u8, &expected, out[0..built.len]);
    try std.testing.expectEqual(@as(usize, 13), built.header_len);
    const decoded = try frame.parse(out[0..built.len]);
    try std.testing.expect(decoded.source == null and decoded.frame_pending);
    try std.testing.expect(frame.ack_matches(header, out[0..built.len]));

    var invalid = header;
    invalid.sequence = null;
    try expect_error(error.NoAck, build(&out, &invalid, &.{ .counter = 20 }));
    invalid = header;
    invalid.source = null;
    try expect_error(error.NoAck, build(&out, &invalid, &.{ .counter = 20 }));
    invalid = header;
    invalid.security.?.level = 4;
    try expect_error(error.NoAck, build(&out, &invalid, &.{ .counter = 20 }));
    invalid.security.?.level = 6;
    invalid.security.?.key_mode = 2;
    try expect_error(error.NoAck, build(&out, &invalid, &.{ .counter = 20 }));
}

test "CSL rounding, period rollover and full-range timestamps" {
    const equal = std.testing.expectEqual;
    try equal(@as(?u16, null), csl_phase(0, 0, 1));
    try equal(@as(?u16, 10), csl_phase(10, 0, 0));
    try equal(@as(?u16, 10), csl_phase(10, 0, 79));
    try equal(@as(?u16, 1), csl_phase(10, 0, 80));
    try equal(@as(?u16, 1), csl_phase(10, 1440, 0));
    try equal(@as(?u16, 10), csl_phase(10, 1600, 0));
    const end = std.math.maxInt(u64);
    try equal(@as(?u16, 2), csl_phase(10, end - 1920, end));
    try equal(@as(?u16, 8), csl_phase(10, end, end - 1920));
    try equal(@as(?u16, 0xffff), csl_phase(0xffff, 0, 0));
    try equal(@as(?u16, 8), csl_phase(10, 0, end));
    try equal(@as(?u16, 2), csl_phase(10, end, 0));
}

test "ESP enhanced ACK correlates by sequence or source address with and without security" {
    const dsn_only = [_]u8{ 0x21, 0x28, 9, 0x34, 0x12, 1, 0 };
    const source_only = [_]u8{ 0x61, 0xa9, 0x34, 0x12, 1, 0, 2, 0 };
    const neither = [_]u8{ 0x21, 0x29, 0x34, 0x12, 1, 0 };
    const aux_and_mic = [_]u8{ 0x0d, 1, 0, 0, 0, 7, 0, 0, 0, 0 };
    for ([_][]const u8{ &dsn_only, &source_only, &neither }, 0..) |request_header, case| {
        for ([_]bool{ false, true }) |secured| {
            var bytes: [source_only.len + aux_and_mic.len]u8 = undefined;
            @memcpy(bytes[0..request_header.len], request_header);
            const len = if (secured) len: {
                bytes[0] |= 8;
                @memcpy(bytes[request_header.len..][0..aux_and_mic.len], &aux_and_mic);
                break :len request_header.len + aux_and_mic.len;
            } else request_header.len;
            const request = try frame.parse(bytes[0..len]);
            var out: [frame.max_ack_frame_len]u8 = undefined;
            const ack = build_with_correlation(.esp, &out, &request, &.{ .counter = 42 });
            if (case == 2) {
                try std.testing.expectError(error.NoAck, ack);
                continue;
            }
            const reply = try frame.parse(out[0..(try ack).len]);
            try std.testing.expectEqual(request.sequence, reply.sequence);
            try std.testing.expectEqual(request.source, reply.destination);
            try std.testing.expectEqual(secured, reply.security != null);
            if (reply.security) |security| {
                try std.testing.expectEqual(@as(u32, 42), security.counter.?);
                try std.testing.expectEqual(@as(u8, 7), security.key_index.?);
            }
        }
    }
}

test "ESP enhanced ACK is addressed to the source of a request with a sequence number" {
    // Short and extended sources, with and without a source PAN of their own.
    const requests = [_][]const u8{
        &.{ 0x61, 0xa8, 9, 0x34, 0x12, 1, 0, 2, 0 },
        &.{ 0x61, 0xe8, 9, 0x34, 0x12, 1, 0, 2, 3, 4, 5, 6, 7, 8, 9 },
        &.{ 0x21, 0xa8, 9, 0x34, 0x12, 1, 0, 0x78, 0x56, 2, 0 },
    };
    for (requests) |bytes| {
        const request = try frame.parse(bytes);
        var esp: [frame.max_ack_frame_len]u8 = undefined;
        var thread: [frame.max_ack_frame_len]u8 = undefined;
        const built = try build_with_correlation(.esp, &esp, &request, &.{ .frame_pending = true });
        const expected = try build(&thread, &request, &.{ .frame_pending = true });
        try std.testing.expect(frame.ack_matches(request, esp[0..built.len]));
        try std.testing.expectEqualSlices(u8, thread[0..expected.len], esp[0..built.len]);
    }
}

test "CSL and Thread probing IEs are sent only to the peer on either address" {
    const peer: Radio.Peer = .{ .short = 2, .extended = .{ 2, 3, 4, 5, 6, 7, 8, 9 } };
    const options: Options = .{
        .csl = &.{ .config = &.{ .period = 10, .peer = peer }, .sample_us = 1320, .reference_us = 1000 },
        .probing = &.{ .peer = &peer, .metrics = .{ .lqi = true, .link_margin = true, .rssi = false }, .lqi = 0x42, .rssi_dbm = -35, .sensitivity_dbm = -100 },
    };
    const short = try frame.parse(&.{ 0x61, 0xa8, 9, 0x34, 0x12, 1, 0, 2, 0 });
    const extended = try frame.parse(&.{ 0x61, 0xe8, 9, 0x34, 0x12, 1, 0, 2, 3, 4, 5, 6, 7, 8, 9 });
    const other = try frame.parse(&.{ 0x61, 0xa8, 9, 0x34, 0x12, 1, 0, 3, 0 });
    var out: [frame.max_ack_frame_len]u8 = undefined;
    for ([_]frame.Header{ short, extended }) |header| {
        const built = try build(&out, &header, &options);
        const parsed = try frame.parse(out[0..built.len]);
        try std.testing.expect(frame.ack_matches(header, out[0..built.len]));
        try std.testing.expectEqualSlices(u8, &.{ 4, 0x0d, 2, 0, 10, 0, 6, 0, 0x9b, 0xb8, 0xea, 0, 0x42, 128 }, parsed.header_ies);
        try std.testing.expectEqual(built.len, parsed.payload_offset);
    }
    const built = try build(&out, &other, &options);
    try std.testing.expectEqualSlices(u8, &.{ 2, 0x28, 9, 0x34, 0x12, 3, 0 }, out[0..built.len]);
}

test "probing scales metrics in order and uses supplied receiver sensitivity" {
    var probe: Probing = .{
        .peer = &.{ .short = 2, .extended = @splat(0) },
        .metrics = .{ .lqi = false, .link_margin = true, .rssi = true },
        .lqi = 2,
        .rssi_dbm = -65,
        .sensitivity_dbm = -100,
    };
    const source: ?Radio.Address = .{ .short = 2 };
    try std.testing.expectEqual([2]u8{ 69, 128 }, (try probing_ie(&probe, &source)).bytes);
    probe.sensitivity_dbm = -65;
    try std.testing.expectEqual([2]u8{ 0, 128 }, (try probing_ie(&probe, &source)).bytes);
    probe.rssi_dbm = 127;
    try std.testing.expectEqual([2]u8{ 255, 255 }, (try probing_ie(&probe, &source)).bytes);
    probe.metrics.lqi = true;
    try std.testing.expectError(error.InvalidMetrics, probing_ie(&probe, &source));
}
