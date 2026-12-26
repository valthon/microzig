const std = @import("std");
const frame = @import("frame.zig");
const Csma = @import("csma.zig").Csma;
const request = [_]u8{ 0x21, 8, 7, 0x34, 0x12, 1, 0 };
const legacy_ack = [_]u8{ 2, 0, 7 };
const data_request = [_]u8{ 0x63, 0x88, 7, 0x34, 0x12, 1, 0, 2, 0, 4 };
const expect = std.testing.expect;
const equal = std.testing.expectEqual;
const filter: frame.Filter = .{ .pan = 0x1234, .short = 1 };

test "wire/channel_range" {
    for (0..256) |channel| try equal(channel >= 11 and channel <= 26, frame.channel_valid(@intCast(channel)));
}

test "wire/phr_crc" {
    try equal(@as(?frame.Rx_DMA, null), frame.decode_rx_dma(&.{}));
    for ([_]u8{ 0, 1, 128, 255 }) |len|
        try equal(@as(?frame.Rx_DMA, null), frame.decode_rx_dma(&.{ len, 0, 0 }));
    try equal(@as(?frame.Rx_DMA, null), frame.decode_rx_dma(&.{ 4, 1, 2, 3 }));
    var maximum: [128]u8 = @splat(42);
    maximum[0] = 0xff;
    try equal(@as(usize, 125), frame.decode_rx_dma(&maximum).?.bytes.len);
    for ([_]u8{ 5, 0x85 }) |len| {
        const decoded = frame.decode_rx_dma(&.{ len, '1', '2', '3', 0xbc, 90 }).?;
        try std.testing.expectEqualSlices(u8, "123", decoded.bytes);
        try equal(@as(i8, -68), decoded.rssi);
        try equal(@as(u8, 90), decoded.lqi);
    }
    try equal([2]u8{ 0x89, 0x21 }, frame.fcs("123456789"));
    try equal(frame.Reception{}, frame.receive(filter, &request, false));
}

test "wire/filter_and_malformed" {
    const destinationless = [_]u8{ 0x21, 0x80, 7, 0x34, 0x12, 2, 0 };
    var coordinator = filter;
    coordinator.coordinator = true;
    try expect(!frame.receive(filter, &destinationless, true).deliver);
    try equal(frame.Reception{ .deliver = true }, frame.receive(coordinator, &destinationless, true));
    try expect(frame.receive(filter, &.{ 0, 0x80, 7, 0x34, 0x12, 2, 0 }, true).deliver);
    try expect(!frame.receive(filter, &.{ 0, 0x80, 7, 0x35, 0x12, 2, 0 }, true).deliver);
    for ([_][]const u8{
        &.{ 0x21, 0x38, 7, 0x34, 0x12, 1, 0 }, // reserved version
        &.{ 0x21, 0x04, 7, 0x34, 0x12, 1, 0 }, // reserved address mode
        &.{ 0x61, 0x08, 7, 0x34, 0x12, 1, 0 }, // invalid legacy PAN compression
        &.{ 0x21, 0x09, 7, 0x34, 0x12, 1, 0 }, // invalid legacy suppression
        &legacy_ack,
    }) |bytes| {
        try expect(!frame.receive(filter, bytes, true).deliver);
        var promiscuous = filter;
        promiscuous.promiscuous = true;
        try equal(frame.Reception{ .deliver = true }, frame.receive(promiscuous, bytes, true));
    }
    for (0..request.len) |len|
        try expect(!frame.receive(filter, request[0..len], true).deliver);
}

test "wire/ack_eligibility" {
    try equal(frame.Reception{ .deliver = true, .ack = .legacy }, frame.receive(filter, &request, true));
    try equal(frame.Ack.legacy, frame.receive(filter, &.{ 0x21, 8, 7, 0xff, 0xff, 1, 0 }, true).ack);
    try equal(frame.Reception{ .deliver = true }, frame.receive(filter, &.{ 0x21, 8, 7, 0x34, 0x12, 0xff, 0xff }, true));
    try equal(frame.Reception{}, frame.receive(filter, &.{ 0x21, 8, 7, 0x34, 0x12, 2, 0 }, true));
    try equal(frame.Ack.enhanced, frame.receive(filter, &.{ 0x21, 0x28, 7, 0x34, 0x12, 1, 0 }, true).ack);
    try equal(frame.Reception{ .deliver = true }, frame.receive(filter, &.{ 0x21, 0x29, 0x34, 0x12, 1, 0 }, true));
    try frame.validate_tx(&request);
    try std.testing.expectError(error.InvalidFrame, frame.validate_tx(&.{ 0x21, 0x29, 0x34, 0x12, 1, 0 }));
    try std.testing.expectError(error.InvalidFrame, frame.validate_tx(&.{ 0x21, 0, 7 }));
}

test "enhanced ACK wait covers the C6 full-frame receive window" {
    // C6 bench_turnaround DSN 0x45: ACK SFD was serviced 400 µs
    // after TX_DONE. The PHR, 125 MAC octets and FCS then take 4096 µs.
    const request_v2 = [_]u8{ 0x61, 0xa8, 0x45, 0x34, 0x12, 3, 0, 1, 0, 'T', 'A' };
    const end_from_tx_done = 400 + (1 + 125 + 2) * 32;
    try expect(frame.ack_wait_us(&request_v2) > end_from_tx_done);
    try equal(@as(u32, 864), frame.ack_wait_us(&request));
}

test "wire/ack_identity_and_deadline" {
    try expect(frame.match_ack(&request, &legacy_ack, true));
    try expect(!frame.match_ack(&request, &legacy_ack, false));
    try expect(!frame.match_ack(&request, &.{ 2, 0, 8 }, true));
    try expect(!frame.match_ack(&request, &.{ 2, 0, 7, 0 }, true));
    try expect(!frame.match_ack(&request, &.{ 2, 0x10, 7 }, true));
    try equal(@as(u32, 864), frame.ack_wait_us(&request));
    const v2 = [_]u8{ 0x61, 0xa9, 0x34, 0x12, 1, 0, 2, 0 };
    try equal(@as(u32, 4512), frame.ack_wait_us(&v2));
    try expect(frame.match_ack(&v2, &.{ 2, 0x29, 0x34, 0x12, 2, 0 }, true));
    try expect(!frame.match_ack(&v2, &.{ 2, 0x29, 0x35, 0x12, 2, 0 }, true));
    try expect(!frame.match_ack(&v2, &.{ 2, 0x29, 0x34, 0x12, 1, 0 }, true));
    var ack_dma: [128]u8 = undefined;
    try frame.enhanced_ack(&ack_dma, &v2, true);
    try std.testing.expectEqualSlices(u8, &.{ 0x12, 0x29, 0x34, 0x12, 2, 0 }, frame.decode_rx_dma(&ack_dma).?.bytes);
    // A sequence number does not replace the destination.
    const sequenced = [_]u8{ 0x61, 0xa8, 7, 0x34, 0x12, 1, 0, 2, 0 };
    try frame.enhanced_ack(&ack_dma, &sequenced, false);
    try std.testing.expectEqualSlices(u8, &.{ 2, 0x28, 7, 0x34, 0x12, 2, 0 }, frame.decode_rx_dma(&ack_dma).?.bytes);
}

test "wire/secured_and_ie" {
    const enhanced_request = [_]u8{ 0x21, 0x28, 7, 0x34, 0x12, 1, 0 };
    const secured = [_]u8{ 0x29, 0x28, 7, 0x34, 0x12, 1, 0, 1, 0, 0, 0, 0, 0x11, 0x22, 0x33, 0x44 };
    try equal(frame.Reception{ .deliver = true, .ack = if (@import("../portable_enhanced.zig").enabled) .enhanced else .none }, frame.receive(filter, &secured, true));
    try expect(!frame.receive(filter, secured[0 .. secured.len - 1], true).deliver);
    try expect(frame.match_ack(&enhanced_request, &.{ 0x02, 0x22, 7, 0x80, 0x3f }, true));
    try expect(frame.match_ack(&enhanced_request, &.{ 0x02, 0x22, 7, 0, 0x3f, 0, 0xf8 }, true));
    try expect(!frame.match_ack(&enhanced_request, &.{ 0x02, 0x22, 7, 0, 0x3f }, true));
    try expect(!frame.match_ack(&enhanced_request, &.{ 0x02, 0x22, 7, 0x81, 0x3f }, true));
    try expect(!frame.match_ack(&enhanced_request, &.{ 0x02, 0x22, 7, 0x7f, 0x00 }, true));
}

test "wire/pending_response" {
    try expect(frame.known_data_request(&data_request));
    try expect(!frame.known_data_request(&request));
    try expect(frame.pending_response(&data_request, &.{ 0x12, 0, 7 }));
    try expect(!frame.pending_response(&data_request, &.{ 0x12, 0, 8 }));
    try expect(!frame.pending_response(&data_request, &legacy_ack));
    const v2 = [_]u8{ 0x63, 0xa8, 7, 0x34, 0x12, 1, 0, 2, 0, 4 };
    try expect(frame.match_ack(&v2, &.{ 0x1a, 0x20, 7, 1, 0, 0, 0, 0, 1, 2, 3, 4 }, true));
    try expect(!frame.pending_response(&v2, &.{ 0x1a, 0x20, 7, 1, 0, 0, 0, 0, 1, 2, 3, 4 }));
}

test "wire/csma_retry" {
    var csma: Csma = .{};
    try equal(@as(u32, 2240), csma.delay(31));
    try expect(!csma.busy(5));
    try equal(@as(u32, 4800), csma.delay(31));
    try expect(!csma.busy(5));
    try equal(@as(u32, 9920), csma.delay(31));
    for (0..3) |_| try expect(!csma.busy(5));
    try expect(csma.busy(5));
    try equal(@as(u3, 5), csma.exponent);
    csma = .{};
    try expect(csma.busy(0));
}

// IEEE 802.15.4-2020 §§7.2.1.1.4, 7.5.6.2 and 7.5.6.4.
test "wire/ack_eligibility rejects unassigned, broadcast and beacon requests" {
    const unassigned = [_]u8{ 0x21, 0x08, 7, 0x34, 0x12, 0xfe, 0xff };
    const broadcast = [_]u8{ 0x21, 0x08, 7, 0x34, 0x12, 0xff, 0xff };
    const beacon = [_]u8{ 0x20, 0x28, 7, 0x34, 0x12, 1, 0 };
    for ([_][]const u8{ &unassigned, &broadcast, &beacon }) |mpdu| {
        try std.testing.expectError(error.InvalidFrame, frame.validate_tx(mpdu));
        try equal(frame.Ack.none, frame.receive(filter, mpdu, true).ack);
    }
    var unconfigured = filter;
    unconfigured.short = 0xfffe;
    try equal(frame.Ack.none, frame.receive(unconfigured, &unassigned, true).ack);
    const extended = [_]u8{ 0x21, 0x0c, 7, 0x34, 0x12, 1, 2, 3, 4, 5, 6, 7, 8 };
    var with_extended = filter;
    with_extended.extended = extended[5..13].*;
    try frame.validate_tx(&extended);
    try equal(frame.Ack.legacy, frame.receive(with_extended, &extended, true).ack);
}

test "the software filter alone decides every form that the open MAC filter lets through" {
    const enhanced = @import("../portable_enhanced.zig").enabled;
    const reference = @import("../reference_frame.zig");
    const extended = [8]u8{ 1, 0, 0, 0, 0, 0, 0, 2 };
    const peer_extended = [8]u8{ 3, 0, 0, 0, 0, 0, 0, 2 };
    const auxiliary = [6]u8{ 0x0d, 1, 0, 0, 0, 1 };
    const csl_ies = [8]u8{ 0x04, 0x0d, 0xe8, 0x03, 0x35, 0x0c, 0x80, 0x3f };
    const vendor_ies = [8]u8{ 0x04, 0, 0x5e, 0, 0, 0, 0x80, 0x3f };
    const secured = [5]u8{ 4, 0xa1, 0xa2, 0xa3, 0xa4 };
    const Form = struct { bytes: []const u8, for_us: enum { yes, coordinator, unaddressed, no }, ack: frame.Ack = .none };
    const secured_ack: frame.Ack = if (enhanced) .enhanced else .none;
    const forms = [_]Form{
        // Addressed to us, version 0, 1 and 2. All but one name no source PAN.
        .{ .for_us = .yes, .ack = .legacy, .bytes = &.{ 0x61, 0x88, 7, 0x34, 0x12, 1, 0, 3, 0, 0xda } },
        .{ .for_us = .yes, .ack = .legacy, .bytes = &.{ 0x61, 0x98, 7, 0x34, 0x12, 1, 0, 3, 0, 0xda } },
        .{ .for_us = .yes, .ack = .enhanced, .bytes = &.{ 0x61, 0xa8, 7, 0x34, 0x12, 1, 0, 3, 0, 0xda } },
        .{ .for_us = .yes, .ack = .enhanced, .bytes = &([_]u8{ 0x61, 0xaa, 7, 0x34, 0x12, 1, 0, 3, 0 } ++ vendor_ies ++ .{0xda}) },
        .{ .for_us = .yes, .ack = secured_ack, .bytes = &([_]u8{ 0x69, 0xa8, 7, 0x34, 0x12, 1, 0, 3, 0 } ++ auxiliary ++ secured) },
        .{ .for_us = .yes, .ack = secured_ack, .bytes = &([_]u8{ 0x69, 0xaa, 7, 0x34, 0x12, 1, 0, 3, 0 } ++ auxiliary ++ csl_ies ++ secured) },
        .{ .for_us = .yes, .ack = secured_ack, .bytes = &([_]u8{ 0x6b, 0xaa, 7, 0x34, 0x12, 1, 0, 3, 0 } ++ auxiliary ++ csl_ies ++ secured) },
        .{ .for_us = .yes, .ack = .enhanced, .bytes = &.{ 0x21, 0xa8, 7, 0x34, 0x12, 1, 0, 0x34, 0x12, 3, 0, 0xda } },
        .{ .for_us = .yes, .ack = .enhanced, .bytes = &([_]u8{ 0x61, 0xe8, 7, 0x34, 0x12, 1, 0 } ++ peer_extended ++ .{0xda}) },
        .{ .for_us = .yes, .ack = .enhanced, .bytes = &([_]u8{ 0x21, 0xec, 7, 0x34, 0x12 } ++ extended ++ peer_extended ++ .{0xda}) },
        .{ .for_us = .yes, .ack = .enhanced, .bytes = &([_]u8{ 0x61, 0xec, 7 } ++ extended ++ peer_extended ++ .{0xda}) },
        .{ .for_us = .yes, .bytes = &.{ 0x41, 0xa8, 7, 0x34, 0x12, 0xff, 0xff, 3, 0, 0xda } },
        // No destination: ours by the source PAN, then another PAN's.
        .{ .for_us = .coordinator, .bytes = &.{ 0x21, 0x80, 7, 0x34, 0x12, 3, 0, 0xda } },
        .{ .for_us = .coordinator, .bytes = &.{ 0x21, 0xa0, 7, 0x34, 0x12, 3, 0, 0xda } },
        .{ .for_us = .unaddressed, .bytes = &.{ 0x21, 0x80, 7, 0x78, 0x56, 3, 0, 0xda } },
        .{ .for_us = .unaddressed, .bytes = &.{ 0x21, 0xa0, 7, 0x78, 0x56, 3, 0, 0xda } },
        // Addressed to another PAN or device.
        .{ .for_us = .no, .bytes = &.{ 0x61, 0x98, 7, 0x78, 0x56, 1, 0, 3, 0, 0xda } },
        .{ .for_us = .no, .bytes = &.{ 0x61, 0x98, 7, 0x34, 0x12, 5, 0, 3, 0, 0xda } },
        .{ .for_us = .no, .bytes = &.{ 0x61, 0xa8, 7, 0x78, 0x56, 1, 0, 3, 0, 0xda } },
        .{ .for_us = .no, .bytes = &.{ 0x61, 0xa8, 7, 0x34, 0x12, 5, 0, 3, 0, 0xda } },
        .{ .for_us = .no, .bytes = &.{ 0x41, 0xa8, 7, 0x78, 0x56, 0xff, 0xff, 3, 0, 0xda } },
        .{ .for_us = .no, .bytes = &([_]u8{ 0x61, 0xec, 7 } ++ peer_extended ++ extended ++ .{0xda}) },
        .{ .for_us = .no, .bytes = &([_]u8{ 0x69, 0xaa, 7, 0x78, 0x56, 1, 0, 3, 0 } ++ auxiliary ++ csl_ies ++ secured) },
        .{ .for_us = .no, .bytes = &.{ 0x61, 0x20, 7, 0x78, 0x56, 0xda } },
    };
    for ([_]enum { off, coordinator, unaddressed }{ .off, .coordinator, .unaddressed }) |setting| {
        if (setting == .unaddressed and !enhanced) continue;
        const settings: frame.Filter = .{
            .pan = 0x1234,
            .short = 1,
            .extended = extended,
            .coordinator = setting == .coordinator,
            .accept_unaddressed = if (enhanced) setting == .unaddressed else {},
        };
        for (forms) |form| {
            const deliver = switch (form.for_us) {
                .yes => true,
                .coordinator => setting != .off,
                .unaddressed => setting == .unaddressed,
                .no => false,
            };
            try equal(frame.Reception{ .deliver = deliver, .ack = form.ack }, frame.receive(settings, form.bytes, true));
            const model = reference.receive(&.{
                .pan = settings.pan,
                .short = settings.short,
                .extended = settings.extended,
                .coordinator = settings.coordinator,
                .accept_unaddressed = setting == .unaddressed,
            }, form.bytes, true);
            try equal(deliver, model.accepted);
        }
    }
}

test "step 2 enhanced address filter ignores source PAN for destinationless data and commands" {
    if (!@import("../portable_enhanced.zig").enabled) return error.SkipZigTest;
    const reference = @import("../reference_frame.zig");
    for ([_]u8{ 1, 3 }) |kind| {
        for ([_]u16{ 0x1234, 0x5678, 0xffff }) |pan| {
            for ([_]bool{ false, true }) |accept| {
                const config: frame.Filter = .{
                    .pan = 0x1234,
                    .coordinator = true,
                    .accept_unaddressed = accept,
                };
                const bytes = [_]u8{ kind | 0x20, 0xa0, 7, @truncate(pan), @truncate(pan >> 8), 1, 0, 4 };
                const result = frame.receive(config, &bytes, true);
                const model = reference.receive(&.{
                    .pan = config.pan,
                    .coordinator = config.coordinator,
                    .accept_unaddressed = accept,
                }, &bytes, true);
                try equal(model.accepted, result.deliver);
                try equal(model.ack == null, result.ack == .none);
                try equal(accept or pan == config.pan, result.deliver);
                try equal(frame.Ack.none, result.ack);
            }
        }
    }
}

test "round 5 implicit IE end permits secured CSL through TX RX and ACK correlation" {
    if (!@import("../portable_enhanced.zig").enabled) return error.SkipZigTest;
    const secured_csl = [_]u8{ 0x69, 0xaa, 9, 0x34, 0x12, 1, 0, 2, 0, 0x0d, 0, 0, 0, 0, 1, 4, 0x0d, 5, 0, 8, 0, 0x80, 0x3f, 0, 0 };
    try frame.validate_tx(&secured_csl);
    try equal(.enhanced, frame.receive(.{ .pan = 0x1234, .short = 1 }, &secured_csl, true).ack);
    try expect(frame.match_ack(&secured_csl, &.{ 2, 0x20, 9 }, true));
    try std.testing.expectError(error.InvalidFrame, frame.validate_tx(secured_csl[0 .. secured_csl.len - 3]));
}
