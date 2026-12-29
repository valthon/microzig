//! The driver's call table and `TxRequest` translation
//! (docs/design/esp-openthread.md proposal 16, "The host test").
const std = @import("std");
const Interface = @import("drivers").base.IEEE802154_Radio;
const requirements = @import("openthread_radio_requirements");
const core = @import("portable_core.zig");
const enhanced_mac = @import("portable_enhanced.zig");
const host = @import("portable_host_radio.zig");
const HostRadio = host.HostRadio;

const expect = std.testing.expect;
const expect_equal = std.testing.expectEqual;

test "the driver declares what the OpenThread adapter requires" {
    var radio: HostRadio = undefined;
    try radio.init(host.qualified_cpu_hz);
    if (requirements.missing(radio.interface())) |name| {
        if (!core.enhanced) return;
        std.debug.print("the driver lacks {s}\n", .{name});
        return error.Unsupported;
    }
    try expect(core.enhanced);
    // At any other CPU clock the driver offers no timed operations.
    try radio.init(host.qualified_cpu_hz / 2);
    try std.testing.expectError(error.Unsupported, requirements.check(radio.interface()));
    try expect(radio.interface().capabilities().receive_after_transmit);
}

test "the OpenThread adapter accepts an enhanced ReleaseSmall C6 with coexistence at 160 MHz" {
    if (!core.enhanced or host.qualified_cpu_hz == 96_000_000) return;
    var radio: HostRadio = undefined;
    for ([_]u32{ 80_000_000, 120_000_000, 160_000_000 }) |hz| {
        try radio.init_image(.{ .is_h2 = false, .mode = .small, .coexistence = true }, hz);
        const link = radio.interface();
        const caps = link.capabilities();
        const offered = hz == 160_000_000;
        try expect_equal(offered, caps.transmit_timing);
        try expect_equal(offered, caps.receive_timing);
        try expect_equal(offered, link.vtable.receive_at != null);
        try expect_equal(offered, link.vtable.tx_at_lead_us != null);
        if (offered) {
            try requirements.check(link);
        } else {
            try std.testing.expectError(error.Unsupported, requirements.check(link));
        }
    }
}

test "the declared lead leaves the launch stage its lead once the admission is over" {
    if (!core.enhanced) return;
    for ([_]u64{ enhanced_mac.timed_admission_us - 1, enhanced_mac.timed_admission_us }, [_]bool{ true, false }) |spent, waiting| {
        var radio: HostRadio = undefined;
        try radio.init(host.qualified_cpu_hz);
        const interface = radio.interface();
        try interface.enable();
        const target = interface.now_us() + try interface.tx_at_lead_us();
        radio.mac.now += spent;
        // With CCA, whose launch offset is the longer.
        try interface.transmit(&.{ .bytes = &.{ 0x41, 0x88, 1, 0xff, 0xff, 0xff, 0xff, 0, 0 }, .channel = 11, .max_frame_retries = 0, .tx_at_us = target });
        try expect_equal(waiting, radio.mac.state.extension().timed.queued != null);
    }
}

fn translate(request: *const Interface.TxRequest) !core.Tx {
    var radio: HostRadio = undefined;
    try radio.init(host.qualified_cpu_hz);
    var call: core.Call = undefined;
    try HostRadio.Table.stage_tx(&radio, request, &call);
    return call.tx;
}

test "every TxRequest field reaches the reducer's call" {
    // A secured version-2 data frame: key ID mode 1, level 5, ACK requested.
    const secured = [_]u8{ 0x69, 0xa8, 7, 0x34, 0x12, 1, 0, 2, 0, 0x0d, 1, 0, 0, 0, 1, 0xaa, 0xbb, 0, 0, 0, 0 };
    const plain: Interface.TxRequest = .{ .bytes = &secured, .channel = 11 };
    const base = try translate(&plain);
    // A field added to `TxRequest` does not compile until it is handled here.
    inline for (comptime std.enums.values(std.meta.FieldEnum(Interface.TxRequest))) |field| {
        var request = plain;
        switch (field) {
            .bytes => {
                request.bytes = secured[0 .. secured.len - 1];
                try expect_equal(base.len - 1, (try translate(&request)).len);
                var radio: HostRadio = undefined;
                try radio.init(host.qualified_cpu_hz);
                var call: core.Call = undefined;
                try HostRadio.Table.stage_tx(&radio, &request, &call);
                try std.testing.expectEqualSlices(u8, request.bytes, radio.mac.state.tx_staging()[1..][0..request.bytes.len]);
            },
            .channel => {
                request.channel = 26;
                try expect_equal(26, (try translate(&request)).channel);
            },
            .csma_ca => {
                request.csma_ca = false;
                try expect(base.cca and !(try translate(&request)).cca);
            },
            .max_csma_backoffs => {
                request.max_csma_backoffs = 0;
                try expect_equal(0, (try translate(&request)).max_backoffs);
            },
            .max_frame_retries => {
                request.max_frame_retries = 7;
                try expect_equal(7, (try translate(&request)).retries);
            },
            .tx_at_us => {
                request.tx_at_us = 123_456;
                // Without the opt-in the reducer needs only to know that the
                // request is timed, to refuse it.
                try expect_equal(if (core.enhanced) 123_456 else true, (try translate(&request)).timed);
            },
            .tx_power => {
                request.tx_power = 4;
                try expect(base.power == null);
                try expect_equal(3, (try translate(&request)).power);
            },
            .security => if (core.enhanced) {
                request.security = .assign_counter;
                try expect_equal(Interface.TxSecurity.assign_counter, (try translate(&request)).security.security);
            }, // Otherwise `Interface.transmit` refuses it before the table.
            .receive_after => if (core.enhanced) {
                request.receive_after = true;
                try expect(!base.receive_after and (try translate(&request)).receive_after);
            }, // Otherwise `Interface.transmit` refuses it before the table.
        }
    }
}

const ack_first = @import("portable_ack_first.zig");

/// What the ACK step compares agrees with what the setters keep.
fn expect_peers(radio: *HostRadio) !void {
    const extension = radio.mac.state.extension();
    var peers: ack_first.Peers = .{};
    peers.rebuild(&extension.security);
    try std.testing.expectEqualDeep(peers, extension.peers);
}

test "a setter keeps what it does not set, and a refused one changes nothing" {
    if (!core.enhanced) return error.SkipZigTest;
    var radio: HostRadio = undefined;
    try radio.init(host.qualified_cpu_hz);
    const interface = radio.interface();
    const security = &radio.mac.state.extension().security;
    const parent: Interface.Peer = .{ .short = 0x2345, .extended = @splat(3) };
    const child: Interface.Peer = .{ .short = 0x4567, .extended = @splat(5) };
    const metrics: Interface.LinkMetrics = .{ .lqi = true, .link_margin = false, .rssi = true };

    try interface.set_mac_keys(&.{ .index = 7, .previous = @splat(1), .current = @splat(2), .next = @splat(3), .frame_counter = 40 });
    try interface.raise_frame_counter(60);
    try interface.set_csl_sample_time(1_234_567);
    try interface.set_ack_probing(child, metrics);
    try expect_peers(&radio);
    try interface.set_csl(.{ .period = 3_125, .peer = parent });
    try expect_peers(&radio);
    try expect_equal(metrics, security.probes[0].?.metrics);
    try interface.set_ack_probing(parent, metrics);
    try expect_peers(&radio);
    try expect_equal(3_125, security.csl.?.period);
    try std.testing.expectEqualDeep(child, security.probes[0].?.peer);
    try std.testing.expectEqualDeep(parent, security.probes[1].?.peer);

    const installed = security.*;
    try std.testing.expectError(error.InvalidArgument, interface.set_ack_probing(child, .{ .lqi = true, .link_margin = true, .rssi = true }));
    try std.testing.expectError(error.InvalidArgument, interface.set_mac_keys(&.{ .index = 129, .previous = @splat(4), .current = @splat(4), .next = @splat(4), .frame_counter = 0 }));
    try std.testing.expectEqualDeep(installed, security.*);
    try expect_equal(60, security.keys.lookup(7).?.next);
    try expect_equal(1_234_567, security.sample_us);

    // A period of zero turns CSL off, and no metric ends the probing.
    try interface.set_csl(.{ .period = 0, .peer = parent });
    try interface.set_ack_probing(child, .{ .lqi = false, .link_margin = false, .rssi = false });
    try expect(security.csl == null and security.probes[0] == null);
    try expect_peers(&radio);
}

test "a counter that the interrupt takes while keys are prepared stays taken" {
    if (!core.enhanced) return error.SkipZigTest;
    var extension: @TypeOf(@as(core.State, .{}).extension().*) = .{};
    const live = &extension.security.keys;
    try live.install(&.{ .index = 7, .previous = @splat(1), .current = @splat(2), .next = @splat(3), .frame_counter = 40 });
    // The key switch keeps two of the keys and brings one.
    var next = live.*;
    try next.install(&.{ .index = 8, .previous = @splat(2), .current = @splat(3), .next = @splat(4), .frame_counter = 5 });
    // An enhanced ACK takes one counter, and a second one is returned.
    try expect_equal(40, live.lookup(7).?.take().?.counter);
    const unsent = live.lookup(7).?.take().?;
    try expect(live.return_counter(7, unsent));
    extension.publish_keys(&next);
    try expect_equal(41, live.lookup(7).?.next);
    try expect_equal(40, live.lookup(8).?.next);
    try expect_equal(5, live.slots[2].next);

    // A removal wipes the installed keys.
    next = live.*;
    try next.install(&.{ .index = 0, .previous = @splat(0), .current = @splat(0), .next = @splat(0), .frame_counter = 0 });
    extension.publish_keys(&next);
    try expect(live.lookup(8) == null);
    for (&live.slots) |*slot| try expect(std.mem.allEqual(u8, &slot.bytes, 0));
}

test "each backoff seed follows from the words of Enable and the clock" {
    if (!core.enhanced) return error.SkipZigTest;
    const Backoffs = @import("portable_enhanced.zig").Backoffs;
    var one: Backoffs = .{};
    var other: Backoffs = .{};
    one.stir(0x1234_5678);
    other.stir(0x1234_5679);
    var seen: [256]u32 = undefined;
    for (&seen, 0..) |*word, i| {
        word.* = one.next(1_000);
        // Neither another draw at Enable nor another clock gives the same seeds.
        try expect(word.* != other.next(1_000));
        var later = one;
        var same = one;
        try expect(later.next(1_000) != same.next(1_001));
        for (seen[0..i]) |earlier| try expect(word.* != earlier);
    }
}

test "a secured frame's payload digest comes from the accelerator, or from software if that times out" {
    if (!core.enhanced) return;
    const Sha256 = std.crypto.hash.sha2.Sha256;
    const header = [_]u8{ 0x69, 0xa8, 7, 0x34, 0x12, 1, 0, 2, 0, 0x0d, 1, 0, 0, 0, 1 };
    const mic_len = 4;
    var bytes: [Interface.max_frame_len]u8 = undefined;
    for (&bytes, 0..) |*byte, i| byte.* = @truncate(i *% 37 +% 11);
    @memcpy(bytes[0..header.len], &header);
    defer host.accelerator = .{};
    // Every payload length, among them both sides of a 64-byte block's end.
    for (header.len + mic_len..bytes.len + 1) |len| for ([_]bool{ false, true }) |fails| {
        host.accelerator = .{ .fails = fails };
        const tx = try translate(&.{ .bytes = bytes[0..len], .channel = 11, .security = .assign_counter });
        var expected: [Sha256.digest_length]u8 = undefined;
        Sha256.hash(bytes[header.len .. len - mic_len], &expected, .{});
        try std.testing.expectEqualSlices(u8, &expected, &tx.security.payload_digest);
        try expect_equal(1, host.accelerator.runs);
    };
    host.accelerator = .{};
    _ = try translate(&.{ .bytes = &bytes, .channel = 11 });
    try expect_equal(0, host.accelerator.runs);
}
