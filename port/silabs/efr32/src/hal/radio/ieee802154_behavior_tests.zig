//! What the shared interface promises and the tables of the design do not show:
//! refused arguments, receive windows, reception settings, a slow consumer, and
//! the driver without the enhanced part.
const std = @import("std");
const builtin = @import("builtin");
const drivers = @import("radio_drivers");
const fake = @import("ieee802154_fake_rail.zig");
const rules = @import("ieee802154_rules.zig");
const Interface = drivers.base.IEEE802154_Radio;
const radio_of = @import("ieee802154.zig").Radio;
const Driver = radio_of(drivers, fake.calls, true, .{});
const PlainDriver = radio_of(drivers, fake.calls, false, .{});

const pan = 0x1234;
const own: []const u8 = &[_]u8{ 0x41, 0x98, 77, 0x34, 0x12, 2, 0, 1, 0 } ++ @as([20]u8, @splat(0x33));
const to_us: []const u8 = &[_]u8{ 0x61, 0x98, 9, 0x34, 0x12, 1, 0, 2, 0 } ++ @as([20]u8, @splat(0x55));
const to_all: []const u8 = [_]u8{0x41} ++ to_us[1..5] ++ [_]u8{ 0xff, 0xff } ++ to_us[7..];
const to_other: []const u8 = to_us[0..5] ++ [_]u8{ 9, 0 } ++ to_us[7..];
/// Version 2 with a sequence number.
const enhanced_to_us: []const u8 = [_]u8{ 0x61, 0xa8 } ++ to_us[2..];

fn start(driver: anytype) !Interface {
    fake.reset();
    @TypeOf(driver.*).chip = .{};
    try driver.init();
    const radio = driver.ieee802154_radio();
    radio.set_pan_id(pan);
    radio.set_short_address(1);
    try radio.enable();
    return radio;
}

/// A frame whose SFD ends at `at` on the time of the radio.
fn hear_at(radio: Interface, bytes: []const u8, channel: u8, at: u64) void {
    fake.hear(.{ .bytes = bytes, .channel = channel, .sfd_end = fake.now() + (at - radio.now_us()) });
}

fn run_to(radio: Interface, at: u64) void {
    fake.run_for(at -| radio.now_us());
}

fn count_frames(radio: Interface) usize {
    var frames: usize = 0;
    while (radio.poll()) |event| frames += @intFromBool(event == .rx);
    return frames;
}

test "arguments that no radio can serve are refused" {
    var driver: Driver = undefined;
    const radio = try start(&driver);
    const refused = error.InvalidArgument;
    const now = radio.now_us();
    const requests = [_]Interface.TxRequest{
        .{ .bytes = own, .channel = 10 },
        .{ .bytes = own, .channel = 27 },
        .{ .bytes = own, .channel = 11, .max_frame_retries = 8 },
        .{ .bytes = own, .channel = 11, .max_csma_backoffs = 6 },
        .{ .bytes = own, .channel = 11, .tx_power = 20 },
        .{ .bytes = own, .channel = 11, .tx_power = -35 },
        .{ .bytes = own, .channel = 11, .tx_at_us = now + 5_000, .max_frame_retries = 1 },
        .{ .bytes = own, .channel = 11, .tx_at_us = now + (1 << 31) + 1_000, .max_frame_retries = 0 },
    };
    for (&requests, 0..) |*request, index| {
        errdefer std.debug.print("request {}\n", .{index});
        try std.testing.expectError(refused, radio.transmit(request));
    }
    try std.testing.expectError(refused, radio.receive(10));
    try std.testing.expectError(refused, radio.receive(27));
    try std.testing.expectError(refused, radio.receive_at(27, now + 1_000, 100));
    try std.testing.expectError(refused, radio.energy_scan(27, 100));
    try std.testing.expectError(refused, radio.energy_scan(11, 0));
    try std.testing.expectError(refused, radio.set_tx_power(20));
    try std.testing.expectError(error.InvalidFrame, radio.transmit(&.{ .bytes = &@as([126]u8, @splat(0x41)), .channel = 11 }));
    // Nothing has changed.
    try std.testing.expectEqual(Interface.State.sleep, radio.state());
    try std.testing.expectEqual(null, radio.poll());
    try fake.check();
}

test "the largest arguments are served" {
    var driver: Driver = undefined;
    const radio = try start(&driver);
    const requests = [_]Interface.TxRequest{
        .{ .bytes = own, .channel = 26, .max_frame_retries = 7, .max_csma_backoffs = 5, .tx_power = 19 },
        // Backoffs do not matter without CSMA.
        .{ .bytes = own, .channel = 11, .csma_ca = false, .max_csma_backoffs = 255, .tx_power = -34 },
        .{ .bytes = own, .channel = 11, .max_csma_backoffs = 0 },
    };
    for (&requests) |*request| {
        try radio.transmit(request);
        fake.run_for(20_000);
        try std.testing.expect(radio.poll().? == .tx_started);
        try std.testing.expectEqual(Interface.TxStatus.sent, radio.poll().?.tx_done.status);
        try std.testing.expectEqual(null, radio.poll());
    }
    try fake.check();
}

test "a transmit far ahead can be taken back" {
    var driver: Driver = undefined;
    const radio = try start(&driver);
    try radio.transmit(&.{ .bytes = own, .channel = 11, .tx_at_us = radio.now_us() + (1 << 31) - 1_000, .max_frame_retries = 0 });
    fake.run_for(1_000_000);
    try std.testing.expectEqual(null, radio.poll());
    try radio.sleep();
    try std.testing.expectEqual(Interface.TxStatus.aborted, radio.poll().?.tx_done.status);
    try std.testing.expectEqual(0, fake.air().len);
    try fake.check();
}

test "a window receives what begins inside it" {
    var driver: Driver = undefined;
    const Moment = struct { offset: i32, heard: bool };
    for ([_]Moment{
        .{ .offset = -400, .heard = false },
        // The preamble begins with the window.
        .{ .offset = 160, .heard = true },
        .{ .offset = 1_000, .heard = true },
        // The frame goes on after the end.
        .{ .offset = 1_999, .heard = true },
        .{ .offset = 2_400, .heard = false },
    }) |moment| {
        errdefer std.debug.print("offset {}\n", .{moment.offset});
        const radio = try start(&driver);
        const from = radio.now_us() + 5_000;
        try radio.receive_at(11, from, 2_000);
        hear_at(radio, to_us, 11, from +% @as(u64, @bitCast(@as(i64, moment.offset))));
        run_to(radio, from + 10_000);
        try std.testing.expectEqual(@as(usize, @intFromBool(moment.heard)), count_frames(radio));
        // The ACK too is sent in full.
        try std.testing.expectEqual(moment.heard, fake.last(.ack, 0) != null);
        try std.testing.expectEqual(Interface.State.sleep, radio.state());
        try std.testing.expectEqual(null, fake_channel());
        try fake.check();
    }
}

fn fake_channel() ?u8 {
    return fake.receiving_channel();
}

test "deadlines far ahead at any time of the clock" {
    var driver: Driver = undefined;
    const half: u64 = 1 << 31;
    const hour = 3_600_000_000;
    for ([_]u64{ half, 2 * half, 3 * half, 4 * half }) |wrap| for ([_]i64{ -hour / 2, -1_000_000, -1_000, 0, 1_000, 1_000_000 }) |offset| {
        errdefer std.debug.print("{} from {x}: {s}\n", .{ offset, wrap, fake.violation() orelse "" });
        const radio = try start(&driver);
        run_to(radio, wrap +% @as(u64, @bitCast(offset)));
        const from = radio.now_us() + hour;
        try radio.receive_at(11, from, 2_000);
        try std.testing.expectEqual(null, radio.poll());
        run_to(radio, from - 10_000);
        try std.testing.expectEqual(null, radio.poll());
        try std.testing.expectEqual(null, fake_channel());
        hear_at(radio, to_us, 11, from + 1_000);
        run_to(radio, from + 5_000);
        try std.testing.expectEqual(1, count_frames(radio));

        // The furthest time that a transmit can have.
        const at = radio.now_us() + half;
        const before = fake.air().len;
        try radio.transmit(&.{ .bytes = own, .channel = 11, .tx_at_us = at, .max_frame_retries = 0 });
        try std.testing.expectEqual(null, radio.poll());
        run_to(radio, at - 10_000);
        try std.testing.expectEqual(null, radio.poll());
        try std.testing.expectEqual(before, fake.air().len);
        run_to(radio, at + 5_000);
        const started = radio.poll().?.tx_started.timestamp_us.?;
        try std.testing.expect(started >= at and started <= at + 4);
        try std.testing.expectEqual(Interface.TxStatus.sent, radio.poll().?.tx_done.status);
        try std.testing.expectEqual(null, radio.poll());
        try fake.check();
    };
}

test "a window gives the radio to its successor" {
    var driver: Driver = undefined;
    const radio = try start(&driver);
    const from = radio.now_us() + 5_000;
    try radio.receive_at(11, from, 3_000);
    run_to(radio, from + 100);
    try std.testing.expectEqual(11, fake_channel());
    // Replaced before it begins.
    try radio.receive_at(13, from + 4_000, 1_000);
    try radio.receive_at(12, from + 5_000, 1_000);
    run_to(radio, from + 2_900);
    try std.testing.expectEqual(11, fake_channel());
    run_to(radio, from + 4_200);
    try std.testing.expectEqual(null, fake_channel());
    run_to(radio, from + 5_100);
    try std.testing.expectEqual(12, fake_channel());
    run_to(radio, from + 6_100);
    try std.testing.expectEqual(null, fake_channel());
    try fake.check();
}

test "a pending window is replaced, and a duration of zero cancels both" {
    var driver: Driver = undefined;
    const radio = try start(&driver);
    const from = radio.now_us() + 5_000;
    try radio.receive_at(11, from, 1_000);
    try radio.receive_at(12, from + 5_000, 3_000);
    run_to(radio, from + 500);
    try std.testing.expectEqual(null, fake_channel());
    run_to(radio, from + 5_500);
    try std.testing.expectEqual(12, fake_channel());
    try radio.receive_at(11, from + 9_000, 1_000);
    try radio.receive_at(0, 0, 0);
    fake.run_for(100);
    try std.testing.expectEqual(null, fake_channel());
    run_to(radio, from + 9_500);
    try std.testing.expectEqual(null, fake_channel());
    try fake.check();
}

test "sleep keeps the pending window and ends the open one" {
    var driver: Driver = undefined;
    for ([_]bool{ false, true }) |open| for ([_]bool{ false, true }) |disable| {
        const radio = try start(&driver);
        const from = radio.now_us() + 5_000;
        try radio.receive_at(11, from, 5_000);
        if (open) run_to(radio, from + 100);
        if (disable) {
            try radio.disable();
            try radio.enable();
        } else try radio.sleep();
        run_to(radio, from + 1_000);
        try std.testing.expectEqual(if (open or disable) null else @as(?u8, 11), fake_channel());
        try fake.check();
    };
}

test "a window listens again after a timed transmit" {
    var driver: Driver = undefined;
    const radio = try start(&driver);
    const from = radio.now_us() + 5_000;
    try radio.receive_at(11, from, 20_000);
    run_to(radio, from + 100);
    try radio.transmit(&.{ .bytes = own, .channel = 15, .csma_ca = false, .tx_at_us = from + 6_000, .max_frame_retries = 0 });
    // It listens until the commitment.
    hear_at(radio, to_us, 11, from + 2_000);
    run_to(radio, from + 4_500);
    try std.testing.expectEqual(1, count_frames(radio));
    run_to(radio, from + 10_000);
    try std.testing.expectEqual(15, fake.last(.frame, 0).?.channel);
    try std.testing.expectEqual(11, fake_channel());
    hear_at(radio, to_us, 11, from + 12_000);
    run_to(radio, from + 16_000);
    try std.testing.expectEqual(1, count_frames(radio));
    run_to(radio, from + 20_100);
    try std.testing.expectEqual(null, fake_channel());
    try fake.check();
}

test "a promiscuous radio hears everything and acknowledges nothing" {
    var driver: Driver = undefined;
    const radio = try start(&driver);
    radio.set_promiscuous(true);
    try std.testing.expect(radio.get_promiscuous());
    try radio.set_rx_on_when_idle(true);
    try radio.receive(11);
    fake.run_for(300);
    for ([_][]const u8{ to_us, to_all, to_other, &.{ 0x02, 0, 5 } }) |bytes| {
        fake.hear(.{ .bytes = bytes, .channel = 11, .sfd_end = fake.now() + 500 });
        fake.run_for(3_000);
        const frame = radio.poll().?.rx;
        try std.testing.expectEqualSlices(u8, bytes, frame.bytes);
        try std.testing.expect(!frame.ack_sent);
    }
    try std.testing.expectEqual(0, fake.air().len);
    radio.set_promiscuous(false);
    fake.hear(.{ .bytes = to_other, .channel = 11, .sfd_end = fake.now() + 500 });
    fake.run_for(3_000);
    try std.testing.expectEqual(null, radio.poll());
    fake.hear(.{ .bytes = to_us, .channel = 11, .sfd_end = fake.now() + 500 });
    fake.run_for(3_000);
    try std.testing.expect(radio.poll().?.rx.ack_sent);
    try fake.check();
}

test "a bad frame does not end a request for one frame" {
    var driver: Driver = undefined;
    const radio = try start(&driver);
    radio.set_promiscuous(true);
    try radio.set_deliver_bad_fcs(true);
    try radio.receive(11);
    fake.run_for(300);
    for ([_]bool{ false, true }) |good| {
        fake.hear(.{ .bytes = to_us, .channel = 11, .sfd_end = fake.now() + 500, .fcs_ok = good });
        fake.run_for(3_000);
        try std.testing.expectEqual(good, radio.poll().?.rx.fcs_ok);
        try std.testing.expectEqual(if (good) null else @as(?u8, 11), fake_channel());
    }
    try fake.check();
}

test "a frame that comes during a backoff or an assessment is acknowledged" {
    var driver: Driver = undefined;
    for ([_]bool{ false, true }) |transmits| {
        const radio = try start(&driver);
        try radio.set_rx_on_when_idle(true);
        try radio.set_tx_power(-7);
        try radio.receive(11);
        fake.run_for(300);
        // Its SFD ends after the call and before the receiver stops for the assessment.
        fake.hear(.{ .bytes = to_us, .channel = 11, .sfd_end = fake.now() + 165 });
        fake.run_for(60);
        if (transmits) try radio.transmit(&.{ .bytes = own, .channel = 11, .tx_power = 10 }) else try radio.cca();
        fake.run_for(40_000);
        var frames: usize = 0;
        while (radio.poll()) |event| switch (event) {
            .rx => |*frame| {
                try std.testing.expect(frame.ack_sent);
                frames += 1;
            },
            else => {},
        };
        try std.testing.expectEqual(1, frames);
        // The ACK has the power of ACKs, and the frame its own.
        try std.testing.expectEqual(-70, fake.last(.ack, 0).?.power);
        if (transmits) try std.testing.expectEqual(100, fake.last(.frame, 0).?.power);
        try fake.check();
    }
}

test "no ACK that the peer could not check" {
    var driver: Driver = undefined;
    const radio = try start(&driver);
    try radio.set_mac_keys(&.{ .index = 1, .previous = @splat(1), .current = @splat(2), .next = @splat(3), .frame_counter = 5 });
    try radio.set_rx_on_when_idle(true);
    try radio.receive(11);
    fake.run_for(300);
    // Data, version 2, secured with a key index that we have, and with another.
    for ([_]struct { index: u8, acked: bool }{ .{ .index = 1, .acked = true }, .{ .index = 7, .acked = false }, .{ .index = 1, .acked = true } }) |case| {
        const bytes = [_]u8{ 0x69, 0xa8 } ++ to_us[2..9] ++ [_]u8{ 0x0d, 1, 0, 0, 0, case.index } ++ @as([20]u8, @splat(0x55));
        const before = fake.now();
        fake.hear(.{ .bytes = bytes, .channel = 11, .sfd_end = fake.now() + 500 });
        fake.run_for(4_000);
        const frame = radio.poll().?.rx;
        try std.testing.expectEqual(case.acked, frame.ack_sent);
        try std.testing.expectEqual(case.acked, frame.ack_security != null);
        try std.testing.expectEqual(case.acked, fake.last(.ack, before) != null);
    }
    try fake.check();
}

/// Data, version 2, secured with key 1.
const secured_to_us: []const u8 = [_]u8{ 0x69, 0xa8 } ++ to_us[2..9] ++ [_]u8{ 0x0d, 1, 0, 0, 0, 1 } ++ @as([20]u8, @splat(0x55));
const own_secured: []const u8 = [_]u8{ 0x49, 0x98 } ++ own[2..9] ++ [_]u8{ 0x0d, 0, 0, 0, 0, 1 } ++ @as([24]u8, @splat(0x33));

/// The counter of the ACK to a fresh secured frame.
fn next_ack_counter(radio: Interface) !u32 {
    while (radio.poll()) |_| {}
    fake.hear(.{ .bytes = secured_to_us, .channel = 11, .sfd_end = fake.now() + 500 });
    fake.run_for(4_000);
    return radio.poll().?.rx.ack_security.?.frame_counter;
}

test "a counter that comes back respects a floor set since" {
    const first = 5;
    var driver: Driver = undefined;
    const Path = enum { bad_fcs, cancelled, stopped, busy, stopped_transmit };
    for (std.enums.values(Path)) |path| for ([_]u32{ first - 1, first, first + 1, first + 2 }) |floor| {
        errdefer std.debug.print("{t}, floor {}: {s}\n", .{ path, floor, fake.violation() orelse "" });
        const radio = try start(&driver);
        try radio.set_mac_keys(&.{ .index = 1, .previous = @splat(1), .current = @splat(2), .next = @splat(3), .frame_counter = first });
        try radio.set_rx_on_when_idle(true);
        try radio.receive(11);
        fake.run_for(300);
        switch (path) {
            .bad_fcs, .cancelled, .stopped => {
                const frame: fake.PeerFrame = .{ .bytes = secured_to_us, .channel = 11, .sfd_end = fake.now() + 500, .fcs_ok = path != .bad_fcs };
                fake.hear(frame);
                fake.run_until(frame.end() - 50);
                try std.testing.expectEqual(first, driver.staged.reply.counter.?.counter);
                if (path == .cancelled) radio.set_promiscuous(true);
                fake.calls.mask();
                fake.run_until(frame.end() + @as(u64, if (path == .stopped) 0 else 50));
                try radio.raise_frame_counter(floor);
                fake.calls.unmask();
                if (path == .stopped) try radio.sleep();
            },
            .busy, .stopped_transmit => {
                const at = radio.now_us() + 5_000;
                // Its preamble is on the air when the assessment ends.
                if (path == .busy) hear_at(radio, to_other, 11, at - 900);
                try radio.transmit(&.{ .bytes = own_secured, .channel = 11, .tx_at_us = at, .max_frame_retries = 0, .security = .assign_counter });
                while (driver.phase != .tx_cca) fake.run_for(1);
                try std.testing.expectEqual(first, driver.tx.taken.?.counter);
                try radio.raise_frame_counter(floor);
                if (path == .stopped_transmit) try radio.sleep();
            },
        }
        fake.run_for(5_000);
        try std.testing.expectEqual(0, fake.air().len);
        radio.set_promiscuous(false);
        try radio.receive(11);
        fake.run_for(300);
        const next = try next_ack_counter(radio);
        try std.testing.expect(next >= floor);
        // It does come back otherwise.
        if (floor <= first and path != .stopped) try std.testing.expectEqual(first, next);
        try fake.check();
    };
}

test "a transmit writes its frame before it masks the interrupts" {
    var driver: Driver = undefined;
    for ([_][]const u8{ own, own_secured }) |bytes| for ([_]bool{ false, true }) |timed| {
        const radio = try start(&driver);
        try radio.set_mac_keys(&.{ .index = 1, .previous = @splat(1), .current = @splat(2), .next = @splat(3), .frame_counter = 5 });
        const sealed = bytes.ptr == own_secured.ptr;
        try radio.transmit(&.{
            .bytes = bytes,
            .channel = 11,
            .tx_at_us = if (timed) radio.now_us() + 5_000 else null,
            .max_frame_retries = 0,
            .security = if (sealed) .assign_counter else .none,
        });
        // A timed one meets its next masked section at the launch.
        while (fake.fifo().len == 0) fake.run_for(1);
        const written = fake.fifo_before_mask();
        try std.testing.expectEqual(bytes.len + 2, written[0]);
        // The counter and what depends on it are not known yet.
        const final = if (sealed) 10 else bytes.len;
        try std.testing.expectEqualSlices(u8, bytes[0..final], written[1..][0..final]);
        fake.run_for(20_000);
        try std.testing.expect(radio.poll().? == .tx_started);
        try std.testing.expectEqual(Interface.TxStatus.sent, radio.poll().?.tx_done.status);
        try fake.check();
    };
}

/// What the driver's own code takes in the longest section of either class
/// beside its calls.
const own_code_us = 32;

test "a call that can come beside a pending answer holds the interrupts shortly" {
    var driver: Driver = undefined;
    const Beside = enum { reception, frame, ack, commitment, awaited_ack };
    const Call = enum {
        pan,
        short,
        extended,
        alternate,
        coordinator,
        unaddressed,
        promiscuous,
        bad_fcs,
        power,
        threshold,
        source_match,
        add_source,
        idle_off,
        window,
        timed,
        state,
        rssi,
        poll,

        fn run(self: @This(), radio: Interface, on: bool) !void {
            switch (self) {
                .pan => radio.set_pan_id(if (on) 0x4321 else pan),
                .short => radio.set_short_address(if (on) 3 else 1),
                .extended => radio.set_extended_address(@splat(@intFromBool(on))),
                .alternate => try radio.set_alternate_short_address(if (on) 4 else null),
                .coordinator => radio.set_pan_coordinator(on),
                .unaddressed => try radio.set_accept_unaddressed(on),
                .promiscuous => radio.set_promiscuous(on),
                .bad_fcs => try radio.set_deliver_bad_fcs(on),
                .power => try radio.set_tx_power(if (on) 5 else 0),
                .threshold => try radio.set_cca_threshold(if (on) -60 else -75),
                .source_match => try radio.set_src_match_enabled(on),
                .add_source => if (on) try radio.add_src_match(.{ .short = 2 }) else try radio.remove_src_match(.{ .short = 2 }),
                .idle_off => if (!on) try radio.set_rx_on_when_idle(false),
                .window => try radio.receive_at(11, radio.now_us() + 5_000, if (on) 1_000 else 0),
                .timed => radio.transmit(&.{ .bytes = own_secured, .channel = 11, .tx_at_us = radio.now_us() + 5_000, .max_frame_retries = 0, .security = .assign_counter }) catch |err| {
                    if (err != error.Busy) return err;
                },
                .state => _ = radio.state(),
                .rssi => _ = radio.rssi() catch {},
                .poll => _ = radio.poll(),
            }
        }
    };
    for (std.enums.values(Beside)) |beside| for (std.enums.values(Call)) |call| {
        const radio = try start(&driver);
        try radio.set_mac_keys(&.{ .index = 1, .previous = @splat(1), .current = @splat(2), .next = @splat(3), .frame_counter = 5 });
        try radio.set_rx_on_when_idle(true);
        try radio.receive(11);
        fake.run_for(300);
        switch (beside) {
            .reception => {},
            .frame, .ack => {
                fake.hear(.{ .bytes = to_us, .channel = 11, .sfd_end = fake.now() + 500 });
                while (driver.staged.part != @as(@TypeOf(driver.staged.part), if (beside == .ack) .acking else .arriving)) fake.run_for(1);
            },
            .commitment => try radio.transmit(&.{ .bytes = own_secured, .channel = 11, .tx_at_us = radio.now_us() + 5_000, .max_frame_retries = 0, .security = .assign_counter }),
            .awaited_ack => {
                try radio.transmit(&.{ .bytes = asking, .channel = 11 });
                while (driver.phase != .ack_wait) fake.run_for(1);
            },
        }
        for ([_]bool{ true, false }) |on| {
            errdefer std.debug.print("{t} {} beside {t}: {s}\n", .{ call, on, beside, fake.violation() orelse "" });
            _ = fake.take_longest_hold();
            try call.run(radio, on);
            try std.testing.expect(fake.take_longest_hold() + own_code_us <= rules.mask_hold_us);
        }
        try fake.check();
    };
}

test "a call that needs the radio at once is over before the next frame wants an answer" {
    var driver: Driver = undefined;
    const Call = enum { transmit, cca, scan, receive, idle_on };
    // RAIL raises the request event of a frame after its destination.
    var first_answer: u64 = std.math.maxInt(u64);
    for ([_][]const u8{ to_us, enhanced_to_us, &.{ 0x63, 0x98, 9, 0x34, 0x12, 1, 0, 2, 0, 4 } }) |bytes| {
        const radio = try start(&driver);
        try radio.receive(11);
        fake.run_for(300);
        const frame: fake.PeerFrame = .{ .bytes = bytes, .channel = 11, .sfd_end = fake.now() + 500 };
        fake.hear(frame);
        while (driver.staged.part != .arriving or !driver.staged.requested) fake.run_for(1);
        first_answer = @min(first_answer, fake.now() - frame.sfd_end);
    }
    try std.testing.expect(rules.start_hold_us < first_answer);
    for (std.enums.values(Call)) |call| for ([_]u8{ 11, 12 }) |channel| for (0..40) |step| {
        const radio = try start(&driver);
        try radio.receive(11);
        fake.run_for(300);
        if (call == .idle_on) try radio.sleep();
        // Its sync word ends at any moment of the call.
        fake.hear(.{ .bytes = to_us, .channel = 11, .sfd_end = fake.now() + 170 });
        fake.run_for(140 + step);
        _ = fake.take_longest_hold();
        const result = switch (call) {
            .transmit => radio.transmit(&.{ .bytes = own, .channel = channel, .tx_power = 5 }),
            .cca => radio.cca(),
            .scan => radio.energy_scan(channel, 1_000),
            .receive => radio.receive(channel),
            .idle_on => radio.set_rx_on_when_idle(true),
        };
        result catch |err| if (err != error.Busy) return err;
        errdefer std.debug.print("{t} on {}, step {}\n", .{ call, channel, step });
        try std.testing.expect(fake.take_longest_hold() + own_code_us <= rules.start_hold_us);
        fake.run_for(20_000);
        try fake.check();
    };
}

test "a commitment reaches its time in the worst case" {
    const longest_sealed: []const u8 = own_secured[0..15] ++ @as([Interface.max_frame_len - 15]u8, @splat(0x33));
    const longest_heard: []const u8 = to_us[0..9] ++ @as([Interface.max_frame_len - 9]u8, @splat(0x55));
    // The driver's own code up to RAIL's start, and between the clear event and
    // the start.
    const launch_code_us = 146;
    const clear_code_us = 14;
    var driver: Driver = undefined;
    const Case = struct { late: u64, sent: bool };
    for ([_]bool{ false, true }) |cca| for ([_]Case{
        .{ .late = 0, .sent = true },
        .{ .late = rules.callback_delay_us, .sent = true },
        .{ .late = rules.callback_delay_us + 75, .sent = true },
        .{ .late = rules.callback_delay_us + 250, .sent = false },
    }) |case| {
        errdefer std.debug.print("CCA {}, late {}: {s}\n", .{ cca, case.late, fake.violation() orelse "" });
        const radio = try start(&driver);
        try radio.set_mac_keys(&.{ .index = 1, .previous = @splat(1), .current = @splat(2), .next = @splat(3), .frame_counter = 5 });
        try radio.receive(11);
        const at = radio.now_us() + 10_000;
        try radio.transmit(&.{ .bytes = longest_sealed, .channel = 11, .tx_at_us = at, .csma_ca = cca, .max_frame_retries = 0, .tx_power = 5, .security = .assign_counter });
        const commitment = rules.commit_time(at, cca);
        // Its end is far away when the commitment is due.
        hear_at(radio, longest_heard, 11, commitment - 1_500);
        run_to(radio, commitment - 10);
        fake.controls.hold = .{ .from = fake.now(), .until = fake.now() + 10 + case.late };
        fake.controls.preemption = .{ .at = .start, .us = launch_code_us };
        if (cca) {
            while (driver.op == .transmit and driver.phase != .tx_cca) fake.run_for(1);
            const clear = fake.now() - 54 + 330;
            fake.controls.hold = .{ .from = fake.now(), .until = clear + rules.callback_delay_us };
            fake.controls.preemption = .{ .at = .start, .us = clear_code_us };
        }
        fake.run_for(20_000);
        var started: ?u64 = null;
        var status: ?Interface.TxStatus = null;
        while (radio.poll()) |event| switch (event) {
            .rx_error => |reason| try std.testing.expectEqual(Interface.RxError.aborted, reason),
            .tx_started => |*first| started = first.timestamp_us.?,
            .tx_done => |*done| status = done.status,
            else => return error.UnexpectedEvent,
        };
        try std.testing.expectEqual(if (case.sent) Interface.TxStatus.sent else .missed, status);
        try std.testing.expectEqual(case.sent, started != null);
        if (started) |time| try std.testing.expect(time - at <= rules.tx_at_lateness_us);
        try fake.check();
    };
}

test "a commitment takes the radio from a frame at any moment after its sync word" {
    const longest: []const u8 = to_us[0..9] ++ @as([Interface.max_frame_len - 9]u8, @splat(0x55));
    // Its destination is the last thing that comes in before the filter event.
    const extended: []const u8 = &[_]u8{ 0x61, 0x9c, 9, 0x34, 0x12, 7, 7, 7, 7, 7, 7, 7, 7, 2, 0 } ++ @as([100]u8, @splat(0x55));
    var driver: Driver = undefined;
    for ([_]bool{ false, true }) |cca| for ([_][]const u8{ to_us, longest, extended }) |bytes| for (0..500) |step| {
        errdefer std.debug.print("CCA {}, {} octets, step {}: {s}\n", .{ cca, bytes.len, step, fake.violation() orelse "" });
        const radio = try start(&driver);
        radio.set_extended_address(@splat(7));
        try radio.set_mac_keys(&.{ .index = 1, .previous = @splat(1), .current = @splat(2), .next = @splat(3), .frame_counter = 5 });
        try radio.receive(11);
        const at = radio.now_us() + 10_000;
        try radio.transmit(&.{ .bytes = own_secured, .channel = 11, .tx_at_us = at, .csma_ca = cca, .max_frame_retries = 0, .security = .assign_counter });
        fake.controls.cca_us = 185;
        // Also in the assessment, and up to the start that comes after it.
        const commit = rules.commit_time(at, cca);
        const sfd_end = commit - 600 + 3 * step;
        hear_at(radio, bytes, 11, sfd_end);
        // An extended destination is judged so late that a wait for it takes the time.
        const waits = bytes.len == extended.len and commit -| sfd_end + 20 > rules.young_frame_us and commit -| sfd_end < 480;
        fake.run_for(20_000);
        var sent: usize = 0;
        while (radio.poll()) |event| switch (event) {
            .rx_error => |reason| try std.testing.expectEqual(Interface.RxError.aborted, reason),
            .tx_started => {},
            .tx_done => |*done| {
                const is_busy = cca and done.status == .channel_access_failure;
                const is_late = waits and done.status == .missed;
                if (!is_busy and !is_late) try std.testing.expectEqual(Interface.TxStatus.sent, done.status);
                sent += 1;
            },
            .rx => {},
            else => return error.UnexpectedEvent,
        };
        try std.testing.expectEqual(1, sent);
        for (fake.air()) |*one| try std.testing.expect(one.whole());
        try std.testing.expectEqual(0, driver.impossible_events);
        try fake.check();
    };
}

test "an interrupt in front of an abort does not make it cut an ACK" {
    const short: []const u8 = to_us[0..9];
    var driver: Driver = undefined;
    for ([_][]const u8{ short, enhanced_to_us }) |bytes| for ([_]u32{ 100, 250, 450 }) |delay_us| for (0..400) |step| {
        errdefer std.debug.print("{} octets, {} us, step {}: {s}\n", .{ bytes.len, delay_us, step, fake.violation() orelse "" });
        const radio = try start(&driver);
        try radio.set_rx_on_when_idle(true);
        try radio.receive(11);
        const at = radio.now_us() + 10_000;
        try radio.transmit(&.{ .bytes = own, .channel = 11, .tx_at_us = at, .csma_ca = false, .max_frame_retries = 0 });
        hear_at(radio, bytes, 11, rules.commit_time(at, false) - 1_100 + 3 * step);
        fake.controls.preemption = .{ .at = .abort, .us = delay_us };
        fake.run_for(20_000);
        for (fake.air()) |*one| try std.testing.expect(one.whole());
        while (radio.poll()) |event| switch (event) {
            .rx => |*frame| try std.testing.expectEqual(fake.last(.ack, 0) != null, frame.ack_sent),
            .rx_error => |reason| try std.testing.expectEqual(Interface.RxError.aborted, reason),
            .tx_done => |*done| try std.testing.expect(done.status == .sent or done.status == .missed),
            else => {},
        };
        // The next frame gets its ACK again.
        fake.controls.preemption = null;
        hear_at(radio, bytes, 11, radio.now_us() + 300);
        fake.run_for(3_000);
        try std.testing.expect(radio.poll().?.rx.ack_sent);
        try std.testing.expectEqual(0, driver.impossible_events);
        try fake.check();
    };
}

test "a frame without security tells the CSL phase of its launch" {
    // Version 2 with the CSL IE, the end of the header IEs and a payload.
    const bytes: []const u8 = [_]u8{ 0x41, 0xaa } ++ own[2..9] ++ [_]u8{ 0x04, 0x0d, 0, 0, 0, 0, 0x80, 0x3f, 1, 2, 3 };
    const period = 1000;
    var driver: Driver = undefined;
    for ([_]bool{ false, true }) |timed| {
        const radio = try start(&driver);
        const sample = radio.now_us() + 1_000_000;
        try radio.set_csl(.{ .period = period, .peer = .{ .short = 2, .extended = @splat(1) } });
        try radio.set_csl_sample_time(sample);
        try radio.transmit(&.{ .bytes = bytes, .channel = 11, .tx_at_us = if (timed) radio.now_us() + 5_000 else null, .max_frame_retries = 0 });
        fake.run_for(30_000);
        const start_at = radio.poll().?.tx_started.timestamp_us.?;
        const done = radio.poll().?.tx_done;
        try std.testing.expectEqual(Interface.TxStatus.sent, done.status);
        try std.testing.expectEqual(null, done.sent_header);
        const sent = fake.last(.frame, 0).?.bytes();
        try std.testing.expectEqual(period, std.mem.readInt(u16, sent[13..15], .little));
        const phase = std.mem.readInt(u16, sent[11..13], .little);
        // In units of 160 us from the first octet after the PHR.
        const wanted: i64 = @intCast((sample - start_at - 32) / 160 % period);
        try std.testing.expect(@abs(wanted - phase) <= 1);
        try std.testing.expectEqualSlices(u8, bytes[0..11], sent[0..11]);
        try std.testing.expectEqualSlices(u8, bytes[15..], sent[15..]);
        try fake.check();
    }
    // Without the enhanced part the frame goes out as it was given.
    var plain: PlainDriver = undefined;
    const radio = try start(&plain);
    try radio.transmit(&.{ .bytes = bytes, .channel = 11 });
    fake.run_for(30_000);
    try std.testing.expectEqualSlices(u8, bytes, fake.last(.frame, 0).?.bytes());
}

test "a frame with a bad FCS" {
    var driver: Driver = undefined;
    for ([_]bool{ false, true }) |promiscuous| for ([_]bool{ false, true }) |wanted| {
        const radio = try start(&driver);
        radio.set_promiscuous(promiscuous);
        try radio.set_deliver_bad_fcs(wanted);
        try radio.receive(11);
        fake.run_for(300);
        fake.hear(.{ .bytes = to_us, .channel = 11, .sfd_end = fake.now() + 500, .fcs_ok = false });
        fake.run_for(3_000);
        const event = radio.poll().?;
        if (promiscuous and wanted) {
            try std.testing.expect(!event.rx.fcs_ok);
            try std.testing.expectEqualSlices(u8, to_us, event.rx.bytes);
        } else try std.testing.expectEqual(Interface.RxError.fcs, event.rx_error);
        try std.testing.expectEqual(null, radio.poll());
        try std.testing.expectEqual(0, fake.air().len);
        try fake.check();
    };
}

/// A change of a setting that decides about delivery, and what becomes of a
/// frame before and after it.
const Change = struct {
    promiscuous: bool = false,
    bad_fcs: bool = false,
    to: union(enum) { promiscuous: bool, bad_fcs: bool, pan: u16, unaddressed: bool },
    bytes: []const u8,
    fcs_ok: bool = true,
    old: Fate,
    new: Fate,

    const Fate = enum { nothing, frame, acked, bad_frame, fcs_error };

    /// Without a destination.
    const unaddressed: []const u8 = &[_]u8{ 0x01, 0x80, 9, 0x34, 0x12, 2, 0 } ++ @as([20]u8, @splat(0x55));

    const all = [_]Change{
        .{ .to = .{ .promiscuous = true }, .bytes = to_other, .old = .nothing, .new = .frame },
        .{ .to = .{ .promiscuous = true }, .bytes = to_us, .old = .acked, .new = .frame },
        .{ .to = .{ .promiscuous = true }, .bad_fcs = true, .bytes = to_us, .fcs_ok = false, .old = .fcs_error, .new = .bad_frame },
        .{ .to = .{ .promiscuous = false }, .promiscuous = true, .bytes = to_other, .old = .frame, .new = .nothing },
        // The pause of ACKs lasts until the end of the frame in progress.
        .{ .to = .{ .promiscuous = false }, .promiscuous = true, .bytes = to_us, .old = .frame, .new = .frame },
        .{ .to = .{ .promiscuous = false }, .promiscuous = true, .bad_fcs = true, .bytes = to_us, .fcs_ok = false, .old = .bad_frame, .new = .fcs_error },
        .{ .to = .{ .bad_fcs = true }, .promiscuous = true, .bytes = to_us, .fcs_ok = false, .old = .fcs_error, .new = .bad_frame },
        .{ .to = .{ .bad_fcs = false }, .promiscuous = true, .bad_fcs = true, .bytes = to_us, .fcs_ok = false, .old = .bad_frame, .new = .fcs_error },
        .{ .to = .{ .pan = pan + 1 }, .bytes = to_all, .old = .frame, .new = .nothing },
        .{ .to = .{ .unaddressed = true }, .bytes = unaddressed, .old = .nothing, .new = .frame },
        .{ .to = .{ .unaddressed = false }, .bytes = unaddressed, .old = .frame, .new = .nothing },
    };

    fn make(self: *const Change, radio: Interface) !void {
        switch (self.to) {
            .promiscuous => |on| radio.set_promiscuous(on),
            .bad_fcs => |on| try radio.set_deliver_bad_fcs(on),
            .pan => |id| radio.set_pan_id(id),
            .unaddressed => |on| try radio.set_accept_unaddressed(on),
        }
    }

    fn prepare(self: *const Change, radio: Interface) !void {
        radio.set_promiscuous(self.promiscuous);
        try radio.set_deliver_bad_fcs(self.bad_fcs);
        if (self.to == .unaddressed) try radio.set_accept_unaddressed(!self.to.unaddressed);
        try radio.set_rx_on_when_idle(true);
        try radio.receive(11);
        fake.run_for(300);
    }

    fn fate(radio: Interface) !Fate {
        const event = radio.poll() orelse return .nothing;
        try std.testing.expectEqual(null, radio.poll());
        return switch (event) {
            .rx => |frame| if (!frame.fcs_ok) .bad_frame else if (frame.ack_sent) .acked else .frame,
            .rx_error => |reason| if (reason == .fcs) .fcs_error else error.WrongReason,
            else => error.UnexpectedEvent,
        };
    }
};

test "a setting counts for the frames that end after it" {
    var driver: Driver = undefined;
    for (&Change.all, 0..) |*change, index| for (0..200) |step| {
        const radio = try start(&driver);
        try change.prepare(radio);
        const frame: fake.PeerFrame = .{ .bytes = change.bytes, .channel = 11, .sfd_end = fake.now() + 300, .fcs_ok = change.fcs_ok };
        fake.hear(frame);
        // The last steps are close together, around the end and the event.
        const at = if (step < 100) frame.sfd_end - 200 + 13 * step else frame.end() - 60 + (step - 100);
        errdefer std.debug.print("change {}, at the SFD + {}, the end {}: {s}\n", .{ index, @as(i64, @intCast(at)) - @as(i64, @intCast(frame.sfd_end)), frame.end() - frame.sfd_end, fake.violation() orelse "" });
        fake.run_until(at);
        try change.make(radio);
        const returned = fake.now();
        fake.run_until(frame.end() + 2_000);
        const fate = try Change.fate(radio);
        // RAIL drops a frame for others when its destination has passed.
        const dropped = change.old == .nothing and returned > frame.sfd_end + 7 * 32;
        const is_old = fate == change.old and (at >= frame.end() or returned >= frame.end() or dropped);
        const settled: Change.Fate = if (change.promiscuous and change.new == .frame and change.bytes[0] & 0x20 != 0) .acked else change.new;
        const is_new = (fate == change.new and at <= frame.end()) or (fate == settled and at <= frame.sfd_end);
        if (!is_old and !is_new) {
            std.debug.print("{t}\n", .{fate});
            return error.WrongFate;
        }
        try std.testing.expectEqual(fate == .acked, fake.last(.ack, 0) != null);
        // The next frame meets RAIL's half too.
        fake.hear(.{ .bytes = change.bytes, .channel = 11, .sfd_end = fake.now() + 300, .fcs_ok = change.fcs_ok });
        fake.run_for(3_000);
        const next = try Change.fate(radio);
        try std.testing.expectEqual(settled, next);
        try fake.check();
    };
}

/// A setting that decides about delivery, with a frame that it lets through or
/// turns away.
const Gate = enum {
    promiscuous,
    bad_fcs,
    pan,
    short,
    extended,
    alternate_short,
    coordinator,
    unaddressed,

    const extended_address: [8]u8 = .{ 1, 2, 3, 4, 5, 6, 7, 8 };
    const to_extended: []const u8 = &[_]u8{ 0x41, 0x8c, 9, 0x34, 0x12 } ++ extended_address ++ [_]u8{ 2, 0 } ++ @as([20]u8, @splat(0x55));

    fn frame(self: Gate) []const u8 {
        return switch (self) {
            .promiscuous => to_other,
            .bad_fcs, .pan => to_all,
            .short, .alternate_short => [_]u8{0x41} ++ to_us[1..],
            .extended => to_extended,
            .coordinator, .unaddressed => Change.unaddressed,
        };
    }

    fn set(self: Gate, radio: Interface, open: bool) !void {
        switch (self) {
            .promiscuous => radio.set_promiscuous(open),
            .bad_fcs => try radio.set_deliver_bad_fcs(open),
            .pan => radio.set_pan_id(if (open) pan else pan + 1),
            .short => radio.set_short_address(if (open) 1 else 3),
            .extended => radio.set_extended_address(if (open) extended_address else @splat(9)),
            .alternate_short => try radio.set_alternate_short_address(if (open) 1 else null),
            .coordinator => radio.set_pan_coordinator(open),
            .unaddressed => try radio.set_accept_unaddressed(open),
        }
    }

    fn prepare(self: Gate, radio: Interface) !void {
        if (self == .alternate_short) radio.set_short_address(3);
        if (self == .bad_fcs) radio.set_promiscuous(true);
        try self.set(radio, true);
        try radio.set_rx_on_when_idle(true);
        try radio.receive(11);
        fake.run_for(300);
    }
};

test "a frame keeps the settings of its end, whatever is set before it is delivered" {
    const Step = enum {
        open,
        shut,
        // These decide nothing about delivery.
        power,
        match,

        fn make(self: @This(), radio: Interface, gate: Gate) !void {
            switch (self) {
                .open, .shut => try gate.set(radio, self == .open),
                .power => try radio.set_tx_power(-7),
                .match => try radio.set_src_match_enabled(true),
            }
        }
    };
    const sequences = [_][]const Step{
        &.{ .shut, .shut },
        &.{ .shut, .open },
        &.{ .shut, .power },
        &.{ .shut, .match },
        &.{ .power, .shut },
        &.{ .shut, .open, .shut },
        &.{ .shut, .shut, .open },
        &.{ .shut, .power, .open },
        &.{ .open, .shut, .match },
        &.{ .power, .shut, .open },
        &.{ .shut, .open, .open },
    };
    var driver: Driver = undefined;
    for (std.enums.values(Gate)) |gate| for (sequences, 0..) |sequence, index| for ([_]u32{ 0, 60 }) |gap| for (0..110) |step| {
        const radio = try start(&driver);
        try gate.prepare(radio);
        // The event of the end comes behind the last call.
        fake.controls.late = .{ .rx_packet_received = true };
        fake.controls.late_us = 500;
        const frame: fake.PeerFrame = .{ .bytes = gate.frame(), .channel = 11, .sfd_end = fake.now() + 300, .fcs_ok = gate != .bad_fcs };
        fake.hear(frame);
        const end = frame.end();
        const offset = 5 * @as(i64, @intCast(step)) - 400;
        errdefer std.debug.print("{t}, sequence {}, {} apart, {} from the end: {s}\n", .{ gate, index, gap, offset, fake.violation() orelse "" });
        fake.run_until(@intCast(@as(i64, @intCast(end)) + offset));
        var is_open = true;
        var before: ?bool = null;
        for (sequence) |one| {
            const called = fake.now();
            try one.make(radio, gate);
            const next = if (one == .open) true else if (one == .shut) false else is_open;
            // Either one counts for a frame that ends during the call.
            if (called <= end and end <= fake.now()) before = is_open;
            if (called <= end) is_open = next;
            fake.run_for(gap);
        }
        fake.run_until(end + 2_000);
        var delivered = false;
        while (radio.poll()) |event| switch (event) {
            .rx => |received| {
                try std.testing.expectEqual(gate != .bad_fcs, received.fcs_ok);
                delivered = true;
            },
            .rx_error => |reason| {
                try std.testing.expectEqual(Interface.RxError.fcs, reason);
                try std.testing.expect(gate == .bad_fcs);
            },
            else => return error.UnexpectedEvent,
        };
        if (delivered != is_open and delivered != before) return error.WrongSettings;
        try fake.check();
    };
}

test "the settings of a frame's end say whether its ACK is owed" {
    var driver: Driver = undefined;
    for ([_]bool{ false, true }) |acknowledges| {
        const radio = try start(&driver);
        radio.set_promiscuous(!acknowledges);
        try radio.set_rx_on_when_idle(true);
        try radio.receive(11);
        fake.run_for(300);
        const frame: fake.PeerFrame = .{ .bytes = to_us, .channel = 11, .sfd_end = fake.now() + 500 };
        fake.hear(frame);
        if (acknowledges) fake.run_until(frame.end() - 100);
        fake.calls.mask();
        fake.run_until(frame.end() + 50);
        radio.set_promiscuous(acknowledges);
        fake.calls.unmask();
        fake.run_for(500);
        try std.testing.expectEqual(acknowledges, radio.poll().?.rx.ack_sent);
        try std.testing.expectEqual(acknowledges, fake.last(.ack, 0) != null);
        try std.testing.expectEqual(null, radio.poll());
        // Nothing is left that the next frame could meet.
        radio.set_promiscuous(false);
        fake.hear(.{ .bytes = enhanced_to_us, .channel = 11, .sfd_end = fake.now() + 200 });
        const next = fake.now();
        fake.run_for(2_500);
        try std.testing.expect(radio.poll().?.rx.ack_sent);
        try std.testing.expect(fake.last(.ack, next) != null);
        try fake.check();
    }
}

test "more changes than the driver remembers" {
    var driver: Driver = undefined;
    // A frame that ends after them keeps the settings of its end.
    for ([_]u16{ 1, 6, 8, 20 }) |changes| {
        errdefer std.debug.print("{} changes: {s}\n", .{ changes, fake.violation() orelse "" });
        const radio = try start(&driver);
        radio.set_promiscuous(true);
        try radio.set_deliver_bad_fcs(true);
        try radio.receive(11);
        fake.run_for(300);
        fake.calls.mask();
        for (0..changes) |i| radio.set_short_address(@intCast(100 + i));
        const frame: fake.PeerFrame = .{ .bytes = to_us, .channel = 11, .sfd_end = fake.now() + 200, .fcs_ok = false };
        fake.hear(frame);
        fake.run_until(frame.end() + 50);
        radio.set_promiscuous(false);
        fake.calls.unmask();
        fake.run_for(500);
        try std.testing.expect(!radio.poll().?.rx.fcs_ok);
        try std.testing.expectEqual(null, radio.poll());
        try fake.check();
    }
    // Pauses of ACKs are never forgotten: rather ACKs stay paused for longer.
    for (0..30) |changes| {
        errdefer std.debug.print("{} pauses: {s}\n", .{ changes, fake.violation() orelse "" });
        const radio = try start(&driver);
        try radio.set_rx_on_when_idle(true);
        try radio.receive(11);
        fake.run_for(300);
        fake.calls.mask();
        for (0..changes) |i| {
            radio.set_promiscuous(i % 2 == 0);
            if (i % 3 == 0) radio.set_short_address(1);
            if (i % 5 == 0) radio.set_pan_coordinator(i % 2 == 0);
        }
        const frame: fake.PeerFrame = .{ .bytes = to_us, .channel = 11, .sfd_end = fake.now() + 200 };
        fake.hear(frame);
        fake.run_until(frame.end() + 50);
        const owed = !fake.configured().ack_paused;
        for (0..changes) |i| radio.set_promiscuous(i % 2 == 0);
        radio.set_promiscuous(false);
        fake.calls.unmask();
        fake.run_for(600);
        try std.testing.expectEqual(owed, radio.poll().?.rx.ack_sent);
        try std.testing.expectEqual(null, radio.poll());
        try std.testing.expect(!fake.configured().ack_paused);
        try fake.check();
    }
}

test "promiscuous mode begins in an ACK wait" {
    var driver: Driver = undefined;
    const radio = try start(&driver);
    try radio.set_rx_on_when_idle(true);
    try radio.receive(11);
    try radio.transmit(&.{ .bytes = asking, .channel = 11, .max_frame_retries = 0 });
    while (driver.phase != .ack_wait) fake.run_for(1);
    fake.hear(.{ .bytes = to_other, .channel = 11, .sfd_end = fake.now() + 400 });
    fake.run_for(450);
    radio.set_promiscuous(true);
    fake.run_for(5_000);
    try std.testing.expect(radio.poll().? == .tx_started);
    try std.testing.expectEqualSlices(u8, to_other, radio.poll().?.rx.bytes);
    try std.testing.expectEqual(Interface.TxStatus.no_ack, radio.poll().?.tx_done.status);
    try std.testing.expectEqual(null, radio.poll());
    try fake.check();
}

/// Looks at the radio's state, then starts something.
const Start = enum {
    transmit,
    transmit_without_cca,
    cca,
    energy_scan,

    fn call(self: Start, radio: Interface) Interface.Error!void {
        return switch (self) {
            .transmit, .transmit_without_cca => radio.transmit(&.{ .bytes = own, .channel = 11, .csma_ca = self == .transmit }),
            .cca => radio.cca(),
            .energy_scan => radio.energy_scan(11, 500),
        };
    }

    const Told = struct { frames: usize = 0, results: usize = 0 };

    /// Every frame has its ACK on the air, and that ACK is whole.
    fn collect(radio: Interface, after: u64) !Told {
        var told: Told = .{};
        while (radio.poll()) |event| switch (event) {
            .rx => |frame| {
                try std.testing.expect(frame.ack_sent);
                told.frames += 1;
            },
            .tx_started => {},
            // A scan that was held up for longer than it lasts has no answer.
            .tx_done, .cca_done, .energy_scan_done, .energy_scan_failed => told.results += 1,
            else => return error.UnexpectedEvent,
        };
        var acks: usize = 0;
        for (fake.air()) |*sent| if (sent.kind == .ack and sent.start > after) {
            try std.testing.expect(sent.whole());
            acks += 1;
        };
        try std.testing.expectEqual(told.frames, acks);
        return told;
    }
};

test "an operation waits for the end of an ACK" {
    var driver: Driver = undefined;
    for (std.enums.values(Start)) |operation| for (0..90) |step| {
        const radio = try start(&driver);
        try radio.set_rx_on_when_idle(true);
        try radio.receive(11);
        const frame: fake.PeerFrame = .{ .bytes = to_us, .channel = 11, .sfd_end = fake.now() + 400 };
        fake.hear(frame);
        const at = frame.end() + 1 + 7 * step;
        errdefer std.debug.print("{t}, {} after the frame: {s}\n", .{ operation, at - frame.end(), fake.violation() orelse "" });
        fake.run_until(at);
        const result = operation.call(radio);
        const ack = fake.last(.ack, 0);
        if (ack == null or ack.?.end == null) try std.testing.expectError(error.Busy, result);
        if (result) |_| {} else |reason| {
            try std.testing.expectEqual(error.Busy, reason);
            fake.run_until(frame.end() + 1_000);
            try std.testing.expect(radio.poll().?.rx.ack_sent);
            try std.testing.expectEqual(null, radio.poll());
            try operation.call(radio);
        }
        fake.run_for(8_000);
        try std.testing.expect(fake.last(.ack, 0).?.whole());
        var results: usize = 0;
        while (radio.poll()) |event| switch (event) {
            .rx => |received| try std.testing.expect(received.ack_sent),
            .tx_started => {},
            .tx_done => |done| {
                try std.testing.expectEqual(Interface.TxStatus.sent, done.status);
                results += 1;
            },
            .cca_done => |clear| {
                try std.testing.expect(try clear);
                results += 1;
            },
            .energy_scan_done => results += 1,
            else => return error.UnexpectedEvent,
        };
        try std.testing.expectEqual(1, results);
        try fake.check();
    };
}

test "a scan soon after an ACK sends nothing" {
    var driver: Driver = undefined;
    for (60..300) |after| {
        errdefer std.debug.print("{} us after the ACK\n", .{after});
        const radio = try start(&driver);
        try radio.receive(11);
        fake.hear(.{ .bytes = to_us, .channel = 11, .sfd_end = fake.now() + 400 });
        const ack_end = for (0..5_000) |_| {
            fake.run_for(1);
            if (fake.last(.ack, 0)) |ack| if (ack.end) |end| break end;
        } else return error.NoAck;
        fake.run_until(ack_end + after);
        try radio.energy_scan(11, 1_000);
        fake.run_for(3_000);
        try std.testing.expect(radio.poll().?.rx.ack_sent);
        try std.testing.expectEqual(-95, radio.poll().?.energy_scan_done);
        try std.testing.expectEqual(null, radio.poll());
        try std.testing.expectEqual(@as(u32, 0), driver.impossible_events);
        try fake.check();
    }
}

test "an operation is refused while a frame that it could cut is in progress" {
    var driver: Driver = undefined;
    for (std.enums.values(Start)) |operation| for ([_]@FieldType(fake.Preemption, "at"){ .state, .start }) |point| for (0..50) |step| for (0..30) |length| {
        const radio = try start(&driver);
        try radio.set_rx_on_when_idle(true);
        try radio.receive(11);
        const frame: fake.PeerFrame = .{ .bytes = to_us, .channel = 11, .sfd_end = fake.now() + 400 };
        fake.hear(frame);
        const at = frame.sfd_end - 60 + 37 * step;
        const pause: u32 = @intCast(61 * length);
        errdefer std.debug.print("{t}, {} after the SFD, {} at the {t}: {s}\n", .{ operation, @as(i64, @intCast(at)) - @as(i64, @intCast(frame.sfd_end)), pause, point, fake.violation() orelse "" });
        fake.run_until(at);
        // The frame is in progress until its ACK is over.
        const in_progress = at > frame.sfd_end and (fake.last(.ack, 0) == null or fake.last(.ack, 0).?.end == null);
        fake.controls.preemption = .{ .at = point, .us = pause };
        const result = operation.call(radio);
        fake.controls.preemption = null;
        if (in_progress) try std.testing.expectError(error.Busy, result);
        fake.run_for(12_000);
        const first = try Start.collect(radio, 0);
        if (result) |_| {
            try std.testing.expectEqual(1, first.results);
        } else |reason| {
            try std.testing.expectEqual(error.Busy, reason);
            try std.testing.expectEqual(Start.Told{ .frames = 1 }, first);
            const again = fake.now();
            try operation.call(radio);
            fake.run_for(12_000);
            try std.testing.expectEqual(Start.Told{ .results = 1 }, try Start.collect(radio, again));
        }
        try fake.check();
    };
}

test "a consumer that does not read" {
    var driver: Driver = undefined;
    const radio = try start(&driver);
    try radio.set_rx_on_when_idle(true);
    try radio.receive(11);
    fake.run_for(300);
    for (0..40) |_| {
        fake.hear(.{ .bytes = to_us, .channel = 11, .sfd_end = fake.now() + 500 });
        fake.run_for(3_000);
    }
    // Nothing is acknowledged that is not kept.
    var acks: usize = 0;
    for (fake.air()) |*sent| acks += @intFromBool(sent.kind == .ack);
    var frames: usize = 0;
    var overruns: usize = 0;
    while (radio.poll()) |event| switch (event) {
        .rx => |*frame| {
            // The loss comes after what was kept.
            try std.testing.expectEqual(0, overruns);
            try std.testing.expect(frame.ack_sent);
            frames += 1;
        },
        .rx_error => |reason| {
            try std.testing.expectEqual(Interface.RxError.overrun, reason);
            overruns += 1;
        },
        else => return error.UnexpectedEvent,
    };
    try std.testing.expect(frames != 0);
    try std.testing.expectEqual(frames, acks);
    try std.testing.expectEqual(1, overruns);
    fake.hear(.{ .bytes = to_us, .channel = 11, .sfd_end = fake.now() + 500 });
    fake.run_for(3_000);
    try std.testing.expect(radio.poll().?.rx.ack_sent);
    try fake.check();
}

test "frames that are acknowledged during a page erase have slots" {
    // An empty data frame and its ACK, a turnaround, a CCA and 20 µs.
    const period_us = 544 + 190 + 352 + 192 + 128 + 20;
    var driver: Driver = undefined;
    const radio = try start(&driver);
    try radio.set_rx_on_when_idle(true);
    try radio.receive(11);
    fake.run_for(300);
    const unread = 6;
    for (0..unread) |_| {
        fake.hear(.{ .bytes = to_us[0..9], .channel = 11, .sfd_end = fake.now() + 200 });
        fake.run_for(period_us);
    }
    fake.calls.mask();
    const during = 10;
    for (0..during) |_| {
        fake.hear(.{ .bytes = to_us[0..9], .channel = 11, .sfd_end = fake.now() + 200 });
        fake.run_for(period_us);
    }
    fake.calls.unmask();
    fake.run_for(3_000);
    var acks: usize = 0;
    for (fake.air()) |*sent| acks += @intFromBool(sent.kind == .ack);
    try std.testing.expectEqual(unread + during, acks);
    while (radio.poll()) |event| switch (event) {
        .rx => |*frame| acks -= @intFromBool(frame.ack_sent),
        else => return error.UnexpectedEvent,
    };
    try std.testing.expectEqual(0, acks);
    try fake.check();
}

test "the consumer is called for what it can poll" {
    const Hook = struct {
        var calls: usize = 0;

        fn call(_: ?*anyopaque) void {
            calls += 1;
        }
    };
    Hook.calls = 0;
    var driver: Driver = undefined;
    const radio = try start(&driver);
    radio.set_notify(.{ .call = Hook.call, .context = null });
    try radio.set_rx_on_when_idle(true);
    try radio.receive(11);
    fake.run_for(300);
    try std.testing.expectEqual(0, Hook.calls);
    fake.hear(.{ .bytes = to_all, .channel = 11, .sfd_end = fake.now() + 500 });
    fake.run_for(3_000);
    try std.testing.expectEqual(1, Hook.calls);
    try std.testing.expect(radio.poll().? == .rx);
    radio.set_notify(null);
    fake.hear(.{ .bytes = to_all, .channel = 11, .sfd_end = fake.now() + 500 });
    fake.run_for(3_000);
    try std.testing.expectEqual(1, Hook.calls);
    try std.testing.expect(radio.poll().? == .rx);
}

test "the driver without the enhanced part" {
    var driver: PlainDriver = undefined;
    const radio = try start(&driver);
    const capabilities = radio.capabilities();
    try std.testing.expect(!capabilities.enhanced_ack and !capabilities.transmit_security);
    try std.testing.expect(!capabilities.transmit_timing and !capabilities.receive_timing);
    inline for (.{ "receive_at", "set_mac_keys", "raise_frame_counter", "set_csl", "set_csl_sample_time", "clock_accuracy", "tx_at_lateness_us", "set_ack_probing", "set_alternate_short_address", "set_accept_unaddressed" }) |name|
        try std.testing.expectEqual(null, @field(radio.vtable, name));
    try std.testing.expectError(error.Unsupported, radio.transmit(&.{ .bytes = own, .channel = 11, .tx_at_us = radio.now_us() + 5_000, .max_frame_retries = 0 }));
    try std.testing.expectError(error.Unsupported, radio.transmit(&.{ .bytes = own, .channel = 11, .security = .assign_counter }));

    try radio.set_rx_on_when_idle(true);
    try radio.receive(11);
    fake.run_for(300);
    fake.hear(.{ .bytes = to_us, .channel = 11, .sfd_end = fake.now() + 500 });
    fake.run_for(3_000);
    try std.testing.expect(radio.poll().?.rx.ack_sent);
    // It cannot build this ACK, and sends no wrong one.
    fake.hear(.{ .bytes = enhanced_to_us, .channel = 11, .sfd_end = fake.now() + 500 });
    fake.run_for(3_000);
    try std.testing.expect(!radio.poll().?.rx.ack_sent);
    try radio.transmit(&.{ .bytes = own, .channel = 11 });
    fake.run_for(10_000);
    try std.testing.expect(radio.poll().? == .tx_started);
    try std.testing.expectEqual(Interface.TxStatus.sent, radio.poll().?.tx_done.status);
    try fake.check();
}

test "a peer that probes the link reads it in the ACK" {
    var driver: Driver = undefined;
    const radio = try start(&driver);
    const peer: Interface.Peer = .{ .short = 2, .extended = @splat(7) };
    try radio.set_ack_probing(peer, .{ .lqi = true, .link_margin = false, .rssi = true });
    try std.testing.expectError(error.InvalidArgument, radio.set_ack_probing(peer, .{ .lqi = true, .link_margin = true, .rssi = true }));
    try radio.set_rx_on_when_idle(true);
    try radio.receive(11);
    fake.run_for(300);
    // Vendor IE, Thread OUI, subtype 0.
    const probe: []const u8 = &.{ 6, 0, 0x9b, 0xb8, 0xea, 0 };
    fake.hear(.{ .bytes = enhanced_to_us, .channel = 11, .sfd_end = fake.now() + 500 });
    fake.run_for(3_000);
    const frame = radio.poll().?.rx;
    const ack = fake.last(.ack, 0).?;
    const at = std.mem.find(u8, ack.bytes(), probe) orelse return error.NoProbe;
    const metrics = ack.bytes()[at + probe.len ..][0..2];
    // RAIL has no LQI before the end of the frame. The one of the ACK follows from
    // the RSSI.
    try std.testing.expectEqual(255, metrics[0]);
    // Thread scales -130 dBm to 0 dBm over the octet.
    try std.testing.expectEqual(@as(u8, @intCast(@divFloor((@as(i32, frame.rssi) + 130) * 255 + 65, 130))), metrics[1]);
    // Another peer does not ask.
    fake.hear(.{ .bytes = enhanced_to_us[0..7] ++ [_]u8{ 3, 0 } ++ enhanced_to_us[9..], .channel = 11, .sfd_end = fake.now() + 500 });
    fake.run_for(3_000);
    try std.testing.expect(radio.poll().?.rx.ack_sent);
    try std.testing.expectEqual(null, std.mem.find(u8, fake.last(.ack, 0).?.bytes(), probe));
    try fake.check();
}

const poll_frame: []const u8 = &.{ 0x63, 0x98, 77, 0x34, 0x12, 2, 0, 1, 0, 4 };
const asking: []const u8 = [_]u8{0x61} ++ own[1..];

test "the ACK behind a frame that RAIL has aborted ends the wait" {
    // A beacon that asks for an ACK.
    const damaged: []const u8 = &.{ 0x20, 0, 1, 2, 3, 4, 5, 6, 7, 8 };
    const ack: []const u8 = &.{ 0x02, 0, 77 };
    var driver: Driver = undefined;
    // RAIL's timeout comes with the ACK, in the callback after it, or never.
    for (0..300) |step| {
        errdefer std.debug.print("held for {}: {s}\n", .{ 3 * step, fake.violation() orelse "" });
        const radio = try start(&driver);
        try radio.receive(11);
        for (0..2) |_| {
            const before = fake.now();
            try radio.transmit(&.{ .bytes = asking, .channel = 11, .max_frame_retries = 1 });
            while (fake.last(.frame, before) == null or fake.last(.frame, before).?.end == null) fake.run_for(1);
            const end = fake.last(.frame, before).?.end.?;
            fake.hear(.{ .bytes = damaged, .channel = 11, .sfd_end = end + 170 });
            fake.hear(.{ .bytes = ack, .channel = 11, .sfd_end = end + 192 + 160 });
            const ack_end = end + 192 + 160 + 32 * 6;
            fake.controls.hold = .{ .from = ack_end, .until = ack_end + 3 * step };
            while (driver.op != .none) fake.run_for(1);
            try std.testing.expect(radio.poll().? == .tx_started);
            const done = radio.poll().?.tx_done;
            try std.testing.expectEqual(Interface.TxStatus.acked, done.status);
            try std.testing.expectEqualSlices(u8, ack, done.ack.?.bytes);
            try std.testing.expect(fake.now() <= ack_end + 3 * step + 100);
        }
        fake.controls.hold = null;
        // The receiver goes on.
        hear_at(radio, to_us, 11, radio.now_us() + 300);
        fake.run_for(3_000);
        try std.testing.expect(radio.poll().?.rx.ack_sent);
        try std.testing.expectEqual(0, driver.impossible_events);
        try fake.check();
    }
}

/// Hears the ACK for our next frame as soon as that frame is over.
fn acknowledge(radio: Interface, pending: bool) !void {
    const before = fake.now();
    while (fake.last(.frame, before) == null or fake.last(.frame, before).?.end == null) {
        if (fake.now() > before + 60_000) return error.NothingSent;
        fake.run_for(10);
    }
    const sent = fake.last(.frame, before).?;
    fake.hear(.{ .bytes = &.{ if (pending) 0x12 else 0x02, 0, 77 }, .channel = sent.channel, .sfd_end = sent.end.? + 192 + 160 });
    fake.run_for(1_500);
    try std.testing.expect(radio.poll().? == .tx_started);
    try std.testing.expectEqual(Interface.TxStatus.acked, radio.poll().?.tx_done.status);
}

test "a poll whose ACK promises a frame is followed by reception" {
    var driver: Driver = undefined;
    const Case = struct { bytes: []const u8 = poll_frame, pending: bool = true, idle: bool = false, window: bool };
    for ([_]Case{
        .{ .window = true },
        .{ .pending = false, .window = false },
        .{ .bytes = asking, .window = false },
        // Reception does not end with the window.
        .{ .idle = true, .window = false },
    }) |case| {
        const radio = try start(&driver);
        try radio.set_rx_on_when_idle(case.idle);
        if (case.idle) try radio.receive(20);
        try radio.transmit(&.{ .bytes = case.bytes, .channel = 20 });
        try acknowledge(radio, case.pending);
        try std.testing.expectEqual(if (case.window or case.idle) 20 else @as(?u8, null), fake_channel());
        if (case.window) {
            // More than one frame can follow.
            for (0..2) |_| {
                fake.hear(.{ .bytes = to_us, .channel = 20, .sfd_end = fake.now() + 500 });
                fake.run_for(5_000);
                try std.testing.expect(radio.poll().?.rx.ack_sent);
            }
            fake.run_for(85_000);
            try std.testing.expectEqual(20, fake_channel());
        }
        fake.run_for(105_000);
        try std.testing.expectEqual(if (case.idle) 20 else @as(?u8, null), fake_channel());
        try fake.check();
    }
}

test "the window after a poll goes before others and ends with sleep" {
    var driver: Driver = undefined;
    for ([_]bool{ false, true }) |sleeps| {
        const radio = try start(&driver);
        const from = radio.now_us() + 60_000;
        try radio.receive_at(11, from, 200_000);
        try radio.transmit(&.{ .bytes = poll_frame, .channel = 20 });
        try acknowledge(radio, true);
        if (sleeps) try radio.sleep();
        try std.testing.expectEqual(if (sleeps) null else @as(?u8, 20), fake_channel());
        run_to(radio, from + 1_000);
        try std.testing.expectEqual(if (sleeps) 11 else @as(?u8, 20), fake_channel());
        run_to(radio, from + 150_000);
        try std.testing.expectEqual(11, fake_channel());
        try fake.check();
    }
}

test "calibration waits for the end of a transmit" {
    var driver: Driver = undefined;
    const radio = try start(&driver);
    try radio.set_rx_on_when_idle(true);
    try radio.receive(11);
    fake.run_for(300);
    fake.deliver(.{ .cal_needed = true }, null);
    try std.testing.expectEqual(1, fake.configured().calibrations);
    fake.run_for(10_000);
    try radio.transmit(&.{ .bytes = own, .channel = 11 });
    fake.deliver(.{ .cal_needed = true }, null);
    try std.testing.expectEqual(1, fake.configured().calibrations);
    fake.run_for(20_000);
    try std.testing.expectEqual(2, fake.configured().calibrations);
    fake.run_for(50_000);
    try std.testing.expectEqual(2, fake.configured().calibrations);
    try fake.check();
}

test "a fault that nobody has read stays for the poll that takes it" {
    var driver: Driver = undefined;
    const radio = try start(&driver);
    try radio.set_rx_on_when_idle(true);
    try radio.receive(11);
    fake.run_for(300);
    for (0..2) |_| {
        fake.hear(.{ .bytes = to_all, .channel = 11, .sfd_end = fake.now() + 500 });
        fake.run_for(3_000);
    }
    const poll = radio.vtable.poll;
    try std.testing.expect(poll(radio.ptr, .preserve_fault).? == .rx);
    fake.controls.assert_at = fake.now() + 10;
    fake.run_for(20);
    try std.testing.expectEqual(null, poll(radio.ptr, .preserve_fault));
    try std.testing.expect(radio.fault_pending().pending);
    try std.testing.expect(radio.poll().? == .fault);
    try std.testing.expect(!radio.fault_pending().pending);
    // What was earned before it is still there, for a poll that takes all.
    try std.testing.expectEqual(null, poll(radio.ptr, .preserve_fault));
    try std.testing.expect(radio.poll().? == .rx);
    try std.testing.expectEqual(null, radio.poll());
}

test "receive errors that nobody reads become one overrun" {
    var driver: Driver = undefined;
    const radio = try start(&driver);
    try radio.set_rx_on_when_idle(true);
    try radio.receive(11);
    fake.run_for(300);
    for (0..7) |_| {
        fake.hear(.{ .bytes = to_us, .channel = 11, .sfd_end = fake.now() + 500, .fcs_ok = false });
        fake.run_for(3_000);
    }
    for (0..4) |_| try std.testing.expectEqual(Interface.RxError.fcs, radio.poll().?.rx_error);
    try std.testing.expectEqual(Interface.RxError.overrun, radio.poll().?.rx_error);
    try std.testing.expectEqual(null, radio.poll());
}

test "an address that changes in a transmit leaves the ACK its way" {
    var driver: Driver = undefined;
    const When = enum { backoff, frame, ack_wait };
    const Address = enum { pan, short, alternate, extended };
    const extended = [_]u8{ 1, 2, 3, 4, 5, 6, 7, 8 };
    for (std.enums.values(When)) |when| for (std.enums.values(Address)) |change| {
        errdefer std.debug.print("{t} in {t}\n", .{ change, when });
        const radio = try start(&driver);
        radio.set_extended_address(extended);
        try radio.set_alternate_short_address(5);
        try radio.set_rx_on_when_idle(true);
        try radio.receive(11);
        fake.run_for(300);
        // The source address of our frame, and the header of a frame that goes there.
        const source: []const u8 = switch (change) {
            .pan, .short => &.{ 1, 0 },
            .alternate => &.{ 5, 0 },
            .extended => &extended,
        };
        const mode: u8 = if (change == .extended) 0xe8 else 0xa8;
        const back: u8 = if (change == .extended) 0xac else 0xa8;
        var buffers: [3][40]u8 = undefined;
        const sent = try std.fmt.bufPrint(&buffers[0], "{s}{s}{s}", .{ &[_]u8{ 0x61, mode, 77, 0x34, 0x12, 2, 0 }, source, &[_]u8{ 7, 7 } });
        const answer = try std.fmt.bufPrint(&buffers[1], "{s}{s}", .{ &[_]u8{ 0x02, back & 0x3c, 77, 0x34, 0x12 }, source });
        const to_old = try std.fmt.bufPrint(&buffers[2], "{s}{s}{s}", .{ &[_]u8{ 0x61, back, 9, 0x34, 0x12 }, source, &[_]u8{ 2, 0, 7 } });
        const to_new: []const u8 = switch (change) {
            .pan => &.{ 0x61, 0xa8, 9, 0x35, 0x12, 1, 0, 2, 0, 7 },
            .short, .alternate => &.{ 0x61, 0xa8, 9, 0x34, 0x12, 6, 0, 2, 0, 7 },
            .extended => &.{ 0x61, 0xac, 9, 0x34, 0x12, 8, 8, 8, 8, 8, 8, 8, 8, 2, 0, 7 },
        };
        // The old address is gone, and the new one counts.
        const Receives = struct {
            fn check(from: Interface, old: []const u8, new: []const u8) !void {
                fake.hear(.{ .bytes = old, .channel = 11, .sfd_end = fake.now() + 200 });
                fake.run_for(3_000);
                try std.testing.expectEqual(null, from.poll());
                fake.hear(.{ .bytes = new, .channel = 11, .sfd_end = fake.now() + 200 });
                fake.run_for(3_000);
                try std.testing.expect(from.poll().?.rx.ack_sent);
            }
        };

        try radio.transmit(&.{ .bytes = sent, .channel = 11, .max_frame_retries = 0 });
        const phase: @TypeOf(driver.phase) = switch (when) {
            .backoff => .csma,
            .frame => .tx,
            .ack_wait => .ack_wait,
        };
        while (driver.phase != phase) fake.run_for(1);
        switch (change) {
            .pan => radio.set_pan_id(0x1235),
            .short => radio.set_short_address(6),
            .alternate => try radio.set_alternate_short_address(6),
            .extended => radio.set_extended_address(@splat(8)),
        }
        while (fake.last(.frame, 0) == null or fake.last(.frame, 0).?.end == null) fake.run_for(1);
        fake.hear(.{ .bytes = answer, .channel = 11, .sfd_end = fake.last(.frame, 0).?.end.? + 192 + 160 });
        fake.run_for(3_000);
        try std.testing.expect(radio.poll().? == .tx_started);
        try std.testing.expectEqual(Interface.TxStatus.acked, radio.poll().?.tx_done.status);
        try Receives.check(radio, to_old, to_new);
        // RAIL does not look at frames for the old address any more.
        try std.testing.expect(!fake.passes_filter(to_old));
        try fake.check();
    };
}

test "an address that comes back in the ACK wait lets the ACK in at any moment" {
    var driver: Driver = undefined;
    // The filter looks at the destination once it is in, before, in and after the change.
    for (0..60) |step| {
        errdefer std.debug.print("step {}\n", .{step});
        const radio = try start(&driver);
        try radio.set_rx_on_when_idle(true);
        try radio.receive(11);
        fake.run_for(300);
        try radio.transmit(&.{ .bytes = &.{ 0x61, 0xa8, 77, 0x34, 0x12, 2, 0, 1, 0, 7, 7 }, .channel = 11, .max_frame_retries = 0 });
        radio.set_short_address(6);
        while (driver.phase != .ack_wait) fake.run_for(1);
        const sfd_end = fake.last(.frame, 0).?.end.? + 192 + 160;
        fake.hear(.{ .bytes = &.{ 0x02, 0x28, 77, 0x34, 0x12, 1, 0 }, .channel = 11, .sfd_end = sfd_end });
        fake.run_for(sfd_end + 8 * 32 - 50 + step - fake.now());
        radio.set_short_address(1);
        fake.run_for(3_000);
        try std.testing.expect(radio.poll().? == .tx_started);
        try std.testing.expectEqual(Interface.TxStatus.acked, radio.poll().?.tx_done.status);
        try fake.check();
    }
}

test "each address setting lets its frames in, and only them" {
    var driver: Driver = undefined;
    const Setting = enum { none, alternate, coordinator, unaddressed };
    const extended = [_]u8{ 1, 2, 3, 4, 5, 6, 7, 8 };
    const Case = struct { bytes: []const u8, by: ?Setting = null, always: bool = false, also: ?Setting = null, acked: bool };
    const cases = [_]Case{
        .{ .bytes = to_us, .always = true, .acked = true },
        .{ .bytes = to_us[0..5] ++ [_]u8{ 5, 0 } ++ to_us[7..], .by = .alternate, .acked = true },
        .{ .bytes = &([_]u8{ 0x61, 0x9c, 9, 0x34, 0x12 } ++ extended ++ [_]u8{ 2, 0, 1, 2 }), .always = true, .acked = true },
        // From our PAN and without a destination.
        .{ .bytes = &.{ 0x01, 0x80, 9, 0x34, 0x12, 2, 0, 1, 2 }, .by = .coordinator, .also = .unaddressed, .acked = false },
        // From another one, RAIL lets them in from version 2 on.
        .{ .bytes = &.{ 0x01, 0x80, 9, 0x35, 0x12, 2, 0, 1, 2 }, .acked = false },
        .{ .bytes = &.{ 0x01, 0x90, 9, 0x35, 0x12, 2, 0, 1, 2 }, .acked = false },
        .{ .bytes = &.{ 0x01, 0xa0, 9, 0x35, 0x12, 2, 0, 1, 2 }, .by = .unaddressed, .acked = false },
        // One that asks for an ACK gets none.
        .{ .bytes = &.{ 0x21, 0x80, 9, 0x34, 0x12, 2, 0, 1, 2 }, .by = .coordinator, .also = .unaddressed, .acked = false },
        .{ .bytes = &.{ 0x21, 0xa0, 9, 0x35, 0x12, 2, 0, 1, 2 }, .by = .unaddressed, .acked = false },
    };
    for (std.enums.values(Setting)) |setting| {
        const radio = try start(&driver);
        radio.set_extended_address(extended);
        switch (setting) {
            .none => {},
            .alternate => try radio.set_alternate_short_address(5),
            .coordinator => radio.set_pan_coordinator(true),
            .unaddressed => try radio.set_accept_unaddressed(true),
        }
        try radio.set_rx_on_when_idle(true);
        try radio.receive(11);
        fake.run_for(300);
        for ([_]bool{ true, false }) |set| {
            for (&cases, 0..) |*case, index| {
                errdefer std.debug.print("{t} {} case {}\n", .{ setting, set, index });
                fake.hear(.{ .bytes = case.bytes, .channel = 11, .sfd_end = fake.now() + 500 });
                fake.run_for(3_000);
                const wanted = case.always or set and (case.by == setting or case.also == setting);
                const event = radio.poll();
                try std.testing.expectEqual(wanted, event != null);
                if (event) |heard| try std.testing.expectEqual(case.acked, heard.rx.ack_sent);
            }
            switch (setting) {
                .none => {},
                .alternate => try radio.set_alternate_short_address(null),
                .coordinator => radio.set_pan_coordinator(false),
                .unaddressed => try radio.set_accept_unaddressed(false),
            }
        }
        try fake.check();
    }
}

test "reception requests replace each other" {
    var driver: Driver = undefined;
    const radio = try start(&driver);
    try std.testing.expectEqual(Interface.State.sleep, radio.state());
    // Idle reception is off already.
    try radio.receive(12);
    try radio.set_rx_on_when_idle(false);
    try std.testing.expectEqual(12, fake_channel());
    try std.testing.expectEqual(Interface.State.receive, radio.state());
    // It ends with one frame.
    fake.run_for(300);
    fake.hear(.{ .bytes = to_us, .channel = 12, .sfd_end = fake.now() + 500 });
    fake.run_for(3_000);
    try std.testing.expect(radio.poll().?.rx.ack_sent);
    try std.testing.expectEqual(Interface.State.sleep, radio.state());
    try std.testing.expectEqual(null, fake_channel());
    // Idle reception comes back on the last channel, and does not end.
    try radio.set_rx_on_when_idle(true);
    try std.testing.expectEqual(12, fake_channel());
    try std.testing.expectEqual(Interface.State.receive, radio.state());
    try radio.sleep();
    try std.testing.expectEqual(null, fake_channel());
    try std.testing.expectEqual(Interface.State.sleep, radio.state());
    // A new start ends the sleep.
    try radio.disable();
    try radio.enable();
    try std.testing.expectEqual(12, fake_channel());
    try radio.set_rx_on_when_idle(false);
    try std.testing.expectEqual(null, fake_channel());
    // An assessment from sleep uses the last channel, and leaves the radio asleep.
    try radio.cca();
    try std.testing.expectEqual(Interface.State.sleep, radio.state());
    fake.run_for(1_000);
    try std.testing.expect(try radio.poll().?.cca_done);
    try std.testing.expectEqual(null, fake_channel());
    try fake.check();
}

test "a later request takes back receive_after" {
    var driver: Driver = undefined;
    const Later = enum { nothing, idle_off, sleep, disable };
    for (std.enums.values(Later)) |later| {
        errdefer std.debug.print("{t}\n", .{later});
        const radio = try start(&driver);
        try radio.transmit(&.{ .bytes = own, .channel = 20, .receive_after = true });
        fake.run_for(100);
        switch (later) {
            .nothing => {},
            .idle_off => try radio.set_rx_on_when_idle(false),
            .sleep => try radio.sleep(),
            .disable => {
                try radio.disable();
                try radio.enable();
            },
        }
        fake.run_for(20_000);
        try std.testing.expectEqual(if (later == .nothing) 20 else @as(?u8, null), fake_channel());
        try fake.check();
    }
}

const Ended = enum { sent, acked, no_ack, busy, sent_timed, busy_timed, missed, cut, clear, assessed_busy };

/// Runs an operation on channel 20 to the end that the case names.
fn end_operation(radio: Interface, how: Ended) !void {
    var request: Interface.TxRequest = .{ .bytes = own, .channel = 20, .max_frame_retries = 0 };
    const at = radio.now_us() + 5_000;
    switch (how) {
        .sent => {},
        .acked, .no_ack => request.bytes = asking,
        .busy => {
            request.max_csma_backoffs = 0;
            fake.hear(.{ .bytes = to_other, .channel = 20, .sfd_end = fake.now() + 350 });
        },
        .sent_timed, .cut => {
            request.csma_ca = false;
            request.tx_at_us = at;
        },
        .busy_timed => {
            request.tx_at_us = at;
            // Its preamble is on the air when the assessment ends.
            hear_at(radio, to_other, 20, at - 900);
        },
        .missed => {
            request.csma_ca = false;
            request.tx_at_us = at - 5_100;
        },
        .clear, .assessed_busy => {
            if (how == .assessed_busy) fake.hear(.{ .bytes = to_other, .channel = 20, .sfd_end = fake.now() + 350 });
            try radio.cca();
            fake.run_for(5_000);
            return std.testing.expectEqual(how == .clear, try radio.poll().?.cca_done);
        },
    }
    try radio.transmit(&request);
    if (how == .acked) return acknowledge(radio, false);
    if (how == .cut) {
        // RAIL starts it at another time than the wanted one.
        run_to(radio, at - 400);
        fake.deliver(.{ .tx_started = true }, null);
    }
    fake.run_for(30_000);
    const wanted: Interface.TxStatus = switch (how) {
        .no_ack => .no_ack,
        .busy, .busy_timed => .channel_access_failure,
        .missed => .missed,
        .cut => .failed,
        else => .sent,
    };
    while (radio.poll()) |event| switch (event) {
        .tx_done => |*done| return std.testing.expectEqual(wanted, done.status),
        .tx_started => {},
        else => return error.UnexpectedEvent,
    };
    return error.NoTerminal;
}

test "the receiver is off after an operation when nothing asks for reception" {
    var driver: Driver = undefined;
    for (std.enums.values(Ended)) |how| for ([_]bool{ false, true }) |wanted| {
        errdefer std.debug.print("{t}, wanted {}: {s}\n", .{ how, wanted, fake.violation() orelse "" });
        const radio = try start(&driver);
        // The last channel is that of the assessment.
        try radio.receive(20);
        if (wanted) try radio.set_rx_on_when_idle(true) else try radio.sleep();
        fake.run_for(300);
        try end_operation(radio, how);
        try std.testing.expectEqual(if (wanted) 20 else @as(?u8, null), fake_channel());
        try std.testing.expectEqual(if (wanted) Interface.State.receive else .sleep, radio.state());
        const before = fake.now();
        fake.hear(.{ .bytes = to_us, .channel = 20, .sfd_end = before + 500 });
        fake.run_for(5_000);
        try std.testing.expectEqual(wanted, fake.last(.ack, before) != null);
        try std.testing.expectEqual(@as(usize, @intFromBool(wanted)), count_frames(radio));
        try fake.check();
    };
}

/// Calls everything that can say no, and expects no effect.
fn expect_refused(driver: *Driver, radio: Interface) !void {
    const now = radio.now_us();
    var handle: [@sizeOf(Driver)]u8 = undefined;
    @memcpy(&handle, std.mem.asBytes(driver));
    const chip = Driver.chip;
    const configured = fake.configured();
    const state = radio.state();
    const refused = error.Busy;
    const request: Interface.TxRequest = .{ .bytes = own, .channel = 11 };
    var timed = request;
    timed.tx_at_us = now + 5_000;
    timed.max_frame_retries = 0;

    try std.testing.expectError(refused, driver.init());
    try std.testing.expectError(refused, driver.deinit());
    try std.testing.expectError(refused, radio.enable());
    try std.testing.expectError(refused, radio.disable());
    try std.testing.expectError(refused, radio.sleep());
    try std.testing.expectError(refused, radio.receive(11));
    try std.testing.expectError(refused, radio.receive_at(11, now, 0));
    try std.testing.expectError(refused, radio.transmit(&request));
    try std.testing.expectError(refused, radio.transmit(&timed));
    try std.testing.expectError(refused, radio.energy_scan(11, 100));
    try std.testing.expectError(refused, radio.cca());
    try std.testing.expectError(refused, radio.rssi());
    try std.testing.expectError(refused, radio.set_rx_on_when_idle(false));
    try std.testing.expectError(refused, radio.set_deliver_bad_fcs(true));
    try std.testing.expectError(refused, radio.set_tx_power(-7));
    try std.testing.expectError(refused, radio.set_cca_threshold(-60));
    try std.testing.expectError(refused, radio.add_src_match(.{ .short = 2 }));
    try std.testing.expectError(refused, radio.remove_src_match(.{ .short = 2 }));
    try std.testing.expectError(refused, radio.set_mac_keys(&.{ .index = 0, .previous = @splat(1), .current = @splat(2), .next = @splat(3), .frame_counter = 5 }));
    try std.testing.expectError(refused, radio.set_csl(null));
    try std.testing.expectError(refused, radio.set_ack_probing(.{ .short = 2, .extended = @splat(1) }, .{ .lqi = true, .link_margin = false, .rssi = false }));
    try std.testing.expectEqual(null, radio.poll());
    try std.testing.expectEqual(null, radio.vtable.poll(radio.ptr, .preserve_fault));

    // What only looks still answers.
    try std.testing.expectEqual(Interface.FaultPending{}, radio.fault_pending());
    try std.testing.expectEqual(state, radio.state());
    try std.testing.expect(!radio.get_promiscuous());
    try std.testing.expectEqual(0, radio.get_tx_power());
    try std.testing.expectEqualSlices(u8, &handle, std.mem.asBytes(driver));
    try std.testing.expectEqual(chip, Driver.chip);
    try std.testing.expectEqual(configured, fake.configured());
    try std.testing.expect(radio.now_us() > now);
}

/// Calls everything that cannot say no.
fn change_all(radio: Interface) !void {
    radio.set_pan_id(0x4321);
    radio.set_short_address(3);
    radio.set_extended_address(@splat(6));
    radio.set_pan_coordinator(true);
    radio.set_promiscuous(true);
    radio.set_notify(null);
    try radio.set_alternate_short_address(4);
    try radio.set_accept_unaddressed(true);
    try radio.set_src_match_enabled(true);
    try radio.clear_src_match(.short);
    try radio.raise_frame_counter(9);
    try radio.set_csl_sample_time(1_000);
}

fn expect_changed(driver: *Driver) !void {
    const settings = &driver.settings;
    const filter: drivers.ieee802154.frame.Filter = .{
        .pan = 0x4321,
        .short = 3,
        .extended = @splat(6),
        .alternate_short = 4,
        .pan_coordinator = true,
        .accept_unaddressed = true,
        .promiscuous = true,
    };
    try std.testing.expectEqual(filter, settings.delivery.filter);
    try std.testing.expect(settings.source_match.enabled);
    try std.testing.expect(!settings.source_match.contains(&.{ .short = 2 }));
    try std.testing.expectEqual(null, driver.notify);
    try std.testing.expectEqual(9, driver.mac_state.keys.lookup(1).?.next);
    try std.testing.expectEqual(1_000, driver.mac_state.sample_us);
}

test "a caller that holds back the interrupts of RAIL is refused, or served" {
    var driver: Driver = undefined;
    const Context = enum {
        ack,
        frame,
        operation,
        callback,

        var state: struct { driver: *Driver, radio: Interface, result: anyerror!void } = undefined;

        fn call(_: ?*anyopaque) void {
            state.result = use(state.driver, state.radio);
        }

        fn use(of: *Driver, radio: Interface) !void {
            try expect_refused(of, radio);
            try change_all(radio);
            try expect_changed(of);
        }
    };
    for (std.enums.values(Context)) |context| {
        errdefer std.debug.print("{t}: {s}\n", .{ context, fake.violation() orelse "" });
        const radio = try start(&driver);
        try radio.set_mac_keys(&.{ .index = 1, .previous = @splat(1), .current = @splat(2), .next = @splat(3), .frame_counter = 5 });
        try radio.add_src_match(.{ .short = 2 });
        try radio.receive(11);
        fake.run_for(300);
        const frame: fake.PeerFrame = .{ .bytes = to_us, .channel = 11, .sfd_end = fake.now() + 1_000 };
        if (context == .callback) {
            Context.state = .{ .driver = &driver, .radio = radio, .result = error.NotCalled };
            radio.set_notify(.{ .call = Context.call, .context = null });
        }
        if (context == .operation) try radio.transmit(&.{ .bytes = own, .channel = 11 }) else fake.hear(frame);
        switch (context) {
            .ack => while (driver.staged.part != .acking) fake.run_for(1),
            .frame => while (driver.staged.part != .arriving) fake.run_for(1),
            else => {},
        }
        if (context == .callback) {
            fake.run_for(5_000);
            try Context.state.result;
        } else {
            fake.calls.mask();
            // The end of the frame, of its ACK or of the attempt waits behind the mask.
            fake.run_for(5_000);
            const result = Context.use(&driver, radio);
            fake.calls.unmask();
            try result;
        }
        if (context == .operation) {
            fake.run_for(5_000);
            try std.testing.expect(radio.poll().? == .tx_started);
            try std.testing.expectEqual(Interface.TxStatus.sent, radio.poll().?.tx_done.status);
        } else {
            const received = radio.poll().?.rx;
            try std.testing.expectEqualSlices(u8, to_us, received.bytes);
            try std.testing.expectEqual(fake.last(.ack, 0) != null, received.ack_sent);
            if (context != .frame) try std.testing.expect(received.ack_sent);
        }
        try std.testing.expectEqual(null, radio.poll());
        // RAIL has its half too: the new address passes, and nothing is acknowledged.
        try expect_changed(&driver);
        const before = fake.now();
        try radio.receive(11);
        const to_new: []const u8 = to_us[0..3] ++ [_]u8{ 0x21, 0x43, 3, 0 } ++ to_us[7..];
        fake.hear(.{ .bytes = to_new, .channel = 11, .sfd_end = fake.now() + 1_000 });
        fake.run_for(5_000);
        try std.testing.expectEqualSlices(u8, to_new, radio.poll().?.rx.bytes);
        try std.testing.expectEqual(null, fake.last(.ack, before));
        radio.set_promiscuous(false);
        fake.hear(.{ .bytes = to_new, .channel = 11, .sfd_end = fake.now() + 1_000 });
        try radio.receive(11);
        fake.run_for(5_000);
        try std.testing.expect(radio.poll().?.rx.ack_sent);
        try fake.check();
    }
}

test "a call that cannot be served or refused from an interrupt above RAIL's stops the image" {
    // The panic of a child process is its result.
    if (builtin.target.os.tag != .linux) return error.SkipZigTest;
    const Call = enum {
        none,
        set_pan_id,
        set_promiscuous,
        set_accept_unaddressed,
        set_src_match_enabled,
        clear_src_match,
        raise_frame_counter,
        set_csl_sample_time,
        set_notify,
        now_us,
        fault_pending,

        fn run(self: @This(), radio: Interface) !void {
            switch (self) {
                // These refuse, or change and keep nothing.
                .none => {
                    try std.testing.expectError(error.Busy, radio.set_tx_power(1));
                    try std.testing.expectError(error.Busy, radio.receive(11));
                    try std.testing.expectEqual(null, radio.poll());
                    try std.testing.expectEqual(Interface.State.sleep, radio.state());
                },
                .set_pan_id => radio.set_pan_id(1),
                .set_promiscuous => radio.set_promiscuous(true),
                .set_accept_unaddressed => try radio.set_accept_unaddressed(true),
                .set_src_match_enabled => try radio.set_src_match_enabled(true),
                .clear_src_match => try radio.clear_src_match(.short),
                .raise_frame_counter => try radio.raise_frame_counter(9),
                .set_csl_sample_time => try radio.set_csl_sample_time(1_000),
                .set_notify => radio.set_notify(null),
                .now_us => _ = radio.now_us(),
                .fault_pending => _ = radio.fault_pending(),
            }
        }
    };
    const linux = std.os.linux;
    var driver: Driver = undefined;
    const radio = try start(&driver);
    fake.controls.outranking = true;
    fake.calls.mask();
    defer fake.calls.unmask();
    for (std.enums.values(Call)) |call| {
        errdefer std.debug.print("{t}\n", .{call});
        const child: isize = @bitCast(linux.fork());
        if (child == 0) {
            // Its message and trace are not a failure of this test.
            _ = linux.close(2);
            call.run(radio) catch linux.exit_group(1);
            linux.exit_group(0);
        }
        try std.testing.expect(child > 0);
        var status: i32 = undefined;
        try std.testing.expectEqual(child, @as(isize, @bitCast(linux.waitpid(@intCast(child), &status, 0))));
        try std.testing.expectEqual(call != .none, status != 0);
        // Not an error that the call has returned.
        try std.testing.expect(status != 1 << 8);
    }
}

test "the time goes on for a caller that holds back the interrupts" {
    var driver: Driver = undefined;
    const radio = try start(&driver);
    var last: u64 = 0;
    for (0..200) |_| {
        const now = radio.now_us();
        fake.calls.mask();
        const masked = radio.now_us();
        fake.calls.unmask();
        const after = radio.now_us();
        try std.testing.expect(now >= last and masked >= now and after >= masked);
        last = after;
        fake.run_for(777);
    }
    try fake.check();
}

test "the time does not go back when the clocks differ" {
    const Hook = struct {
        var radio_of_hook: Interface = undefined;
        var time: ?u64 = null;

        fn call(_: ?*anyopaque) void {
            time = radio_of_hook.now_us();
        }
    };
    // A halted CPU stops `hal.time` and not RAIL's clock. So much is no fault.
    for ([_]u64{ 0, 1, 500, 900 }) |halted| for ([_]bool{ false, true }) |masked_first| {
        var driver: Driver = undefined;
        const radio = try start(&driver);
        errdefer std.debug.print("{} us apart, masked first {}\n", .{ halted, masked_first });
        fake.halt(halted);
        var last: u64 = 0;
        for (0..6) |turn| {
            const is_masked = (turn % 2 == 0) == masked_first;
            if (is_masked) fake.calls.mask();
            const now = radio.now_us();
            if (is_masked) fake.calls.unmask();
            try std.testing.expect(now >= last);
            last = now;
        }
        Hook.radio_of_hook = radio;
        Hook.time = null;
        radio.set_notify(.{ .call = Hook.call, .context = null });
        fake.run_for(1_000);
        last = radio.now_us();
        try radio.energy_scan(11, 1);
        fake.run_for(3_000);
        try std.testing.expect(Hook.time.? >= last);
        try std.testing.expect(radio.now_us() >= Hook.time.?);
        try std.testing.expect(radio.poll().? == .energy_scan_done);
        // Without a handle too.
        try radio.disable();
        last = radio.now_us();
        try driver.deinit();
        try std.testing.expect(radio.now_us() >= last);
        try fake.check();
    };
}

test "RAIL that does not start leaves a handle of no use" {
    var driver: Driver = undefined;
    for ([_]fake.Refusable{ .start_library, .start_protocol }) |refused| {
        fake.reset();
        Driver.chip = .{};
        fake.controls.refuse = refused;
        try std.testing.expectError(error.HardwareFault, driver.init());
        const radio = driver.ieee802154_radio();
        try std.testing.expectError(error.HardwareFault, radio.enable());
        try std.testing.expectError(error.InvalidState, radio.receive(11));
        try std.testing.expectError(error.HardwareFault, driver.deinit());
        try std.testing.expectError(error.Busy, driver.init());
        try std.testing.expectEqual(Interface.State.disabled, radio.state());
        try fake.check();
    }
}

test "the AES engine has a seed before the radio is enabled" {
    var driver: Driver = undefined;
    const given = [4]u8{ 1, 2, 3, 4 };
    const Case = struct { random: ?[4]u8 = null, no_entropy: bool = false, seed: ?[4]u8 };
    for ([_]Case{
        .{ .random = given, .seed = given },
        .{ .random = given, .no_entropy = true, .seed = given },
        .{ .seed = fake.radio_entropy },
        .{ .no_entropy = true, .seed = null },
    }) |case| {
        fake.reset();
        Driver.chip = .{};
        fake.controls.random = case.random;
        fake.controls.no_entropy = case.no_entropy;
        const result = driver.init();
        const seed = case.seed orelse {
            try std.testing.expectError(error.HardwareFault, result);
            try std.testing.expectEqual(null, fake.aes_seed());
            try std.testing.expectError(error.HardwareFault, driver.ieee802154_radio().enable());
            try fake.check();
            continue;
        };
        try result;
        try std.testing.expectEqual(std.mem.readInt(u32, &seed, .little), fake.aes_seed());
        // A MAC reset keeps it, and the next handle brings a new one.
        const radio = driver.ieee802154_radio();
        try radio.enable();
        fake.controls.random = .{ 5, 6, 7, 8 };
        try radio.receive(11);
        fake.controls.refuse = .set_pan_id;
        radio.set_pan_id(0x1234);
        try std.testing.expect(radio.poll().? == .fault);
        try radio.enable();
        try std.testing.expectEqual(std.mem.readInt(u32, &seed, .little), fake.aes_seed());
        try driver.deinit();
        try driver.init();
        try std.testing.expectEqual(0x08070605, fake.aes_seed());
        try fake.check();
    }
}

test "a radio that RAIL does not restart is of no use" {
    const Step = struct { refused: fake.Refusable, after: u8 = 0 };
    var driver: Driver = undefined;
    for ([_]Step{
        .{ .refused = .idle },
        .{ .refused = .stop_protocol },
        .{ .refused = .start_protocol },
        .{ .refused = .pause_rx_auto_ack },
        .{ .refused = .set_pan_id },
        .{ .refused = .set_short_address },
        .{ .refused = .set_pan_id, .after = 1 },
        .{ .refused = .set_short_address, .after = 1 },
        .{ .refused = .set_extended_address },
        .{ .refused = .set_accept_no_destination },
        .{ .refused = .config_rx_options },
        .{ .refused = .set_promiscuous },
        .{ .refused = .set_tx_power },
        .{ .refused = .set_cca_threshold },
    }) |step| {
        errdefer std.debug.print("{t} after {}: {s}\n", .{ step.refused, step.after, fake.violation() orelse "" });
        const radio = try start(&driver);
        try radio.set_rx_on_when_idle(true);
        try radio.receive(11);
        try radio.transmit(&.{ .bytes = own, .channel = 11 });
        // The end of the transmit is lost, and the watchdog stops the radio.
        fake.controls.drop = .{ .tx_packet_sent = true };
        while (!radio.fault_pending().pending) fake.run_for(100);
        fake.controls.refuse = step.refused;
        fake.controls.refuse_after = step.after;
        try std.testing.expectEqual(Interface.FaultReason.radio_timeout, radio.poll().?.fault.reason);
        try std.testing.expectEqual(null, fake.controls.refuse);
        try std.testing.expect(radio.poll().? == .tx_started);
        try std.testing.expectEqual(Interface.TxStatus.failed, radio.poll().?.tx_done.status);
        try std.testing.expectEqual(null, radio.poll());
        try std.testing.expectError(error.HardwareFault, radio.enable());
        try std.testing.expectError(error.InvalidState, radio.receive(11));
        try std.testing.expectError(error.InvalidState, radio.transmit(&.{ .bytes = own, .channel = 11 }));
        radio.set_promiscuous(true);
        try radio.set_tx_power(-7);
        try radio.disable();
        try std.testing.expectError(error.HardwareFault, driver.deinit());
        try std.testing.expectError(error.Busy, driver.init());
        const on_air = fake.air().len;
        fake.run_for(20_000);
        try std.testing.expectEqual(on_air, fake.air().len);
        try std.testing.expectEqual(null, fake_channel());
        try std.testing.expectEqual(Interface.State.disabled, radio.state());
        try fake.check();
    }
}

test "a call that RAIL refuses" {
    var driver: Driver = undefined;
    const Outcome = union(enum) { terminal: Interface.TxStatus, fault: Interface.FaultReason };
    const Case = struct { refused: fake.Refusable, timed: bool = false, csma: bool = true, outcome: Outcome };
    for ([_]Case{
        .{ .refused = .start_csma_tx, .outcome = .{ .fault = .unexpected_disabled } },
        .{ .refused = .start_scheduled_tx, .csma = false, .outcome = .{ .terminal = .failed } },
        .{ .refused = .start_scheduled_tx, .csma = false, .timed = true, .outcome = .{ .terminal = .missed } },
        .{ .refused = .start_csma_tx, .timed = true, .outcome = .{ .terminal = .missed } },
        .{ .refused = .start_scheduled_tx, .timed = true, .outcome = .{ .terminal = .missed } },
        .{ .refused = .set_timer, .csma = false, .outcome = .{ .fault = .radio_timeout } },
    }, 0..) |case, index| {
        errdefer std.debug.print("case {}\n", .{index});
        const radio = try start(&driver);
        try radio.set_mac_keys(&.{ .index = 1, .previous = @splat(1), .current = @splat(2), .next = @splat(3), .frame_counter = 5 });
        fake.controls.refuse = case.refused;
        const request: Interface.TxRequest = .{
            .bytes = secured,
            .channel = 11,
            .security = .assign_counter,
            .csma_ca = case.csma,
            .tx_at_us = if (case.timed) radio.now_us() + 5_000 else null,
            .max_frame_retries = 0,
        };
        const admitted = radio.transmit(&request);
        fake.run_for(20_000);
        try std.testing.expectEqual(0, fake.air().len);
        switch (case.outcome) {
            .fault => |reason| {
                if (admitted) |_| {} else |failure| try std.testing.expectEqual(error.InvalidState, failure);
                try std.testing.expectEqual(reason, radio.poll().?.fault.reason);
                if (admitted) |_| try std.testing.expectEqual(Interface.TxStatus.aborted, radio.poll().?.tx_done.status) else |_| {}
                try radio.enable();
            },
            .terminal => |status| {
                try admitted;
                const done = radio.poll().?.tx_done;
                try std.testing.expectEqual(status, done.status);
                try std.testing.expectEqual(null, done.sent_header);
            },
        }
        try std.testing.expectEqual(null, radio.poll());
        // It works again, with the counter that nobody has used.
        try radio.transmit(&.{ .bytes = secured, .channel = 11, .security = .assign_counter });
        fake.run_for(20_000);
        try std.testing.expect(radio.poll().? == .tx_started);
        const done = radio.poll().?.tx_done;
        try std.testing.expectEqual(5, std.mem.readInt(u32, done.sent_header.?[10..14], .little));
        try fake.check();
    }
}

/// Encryption with a MIC of four octets, key index 1.
const secured: []const u8 = [_]u8{ 0x49, 0x98 } ++ own[2..9] ++ [_]u8{ 0x0d, 0, 0, 0, 0, 1 } ++ @as([24]u8, @splat(0x44));

test "a scan without a valid sample has no result" {
    var driver: Driver = undefined;
    const radio = try start(&driver);
    fake.controls.no_rssi = true;
    try radio.energy_scan(11, 100);
    fake.run_for(5_000);
    try std.testing.expectEqual(error.Aborted, radio.poll().?.energy_scan_failed);
    fake.controls.no_rssi = false;
    try radio.energy_scan(11, 1);
    fake.run_for(5_000);
    try std.testing.expectEqual(-95, radio.poll().?.energy_scan_done);
    try std.testing.expectEqual(null, fake_channel());
    try fake.check();
}

test "energy after a scan is not in its result" {
    var driver: Driver = undefined;
    const radio = try start(&driver);
    try radio.energy_scan(11, 2_000);
    const now = fake.now();
    // The callback of the timer waits until a preamble that begins after the scan.
    fake.controls.hold = .{ .from = now + 1_500, .until = now + 5_000 };
    fake.hear(.{ .bytes = own, .channel = 11, .sfd_end = now + 5_100 });
    fake.run_for(8_000);
    try std.testing.expectEqual(-95, radio.poll().?.energy_scan_done);
    try fake.check();
}

test "a key that is replaced before the launch is not used" {
    var driver: Driver = undefined;
    const radio = try start(&driver);
    const keys: Interface.MacKeys = .{ .index = 1, .previous = @splat(1), .current = @splat(2), .next = @splat(3), .frame_counter = 5 };
    var others = keys;
    others.index = 9;
    try radio.set_mac_keys(&keys);
    for ([_]?u64{ null, 5_000 }) |ahead| {
        try radio.set_mac_keys(&keys);
        const before = fake.air().len;
        try radio.transmit(&.{
            .bytes = secured,
            .channel = 11,
            .security = .assign_counter,
            .tx_at_us = if (ahead) |us| radio.now_us() + us else null,
            .max_frame_retries = 0,
        });
        try radio.set_mac_keys(&others);
        fake.run_for(20_000);
        const event = radio.poll().?;
        const done = if (event == .tx_started) radio.poll().?.tx_done else event.tx_done;
        try std.testing.expectEqual(Interface.TxStatus.failed, done.status);
        try std.testing.expectEqual(null, done.sent_header);
        // A frame that had begun went out without its plaintext.
        for (fake.air()[before..]) |*sent| try std.testing.expect(std.mem.find(u8, sent.bytes(), &.{ 0x44, 0x44 }) == null);
        try fake.check();
    }
}

test "a frame is sealed with the address that it was requested under" {
    var driver: Driver = undefined;
    const addresses = [_][8]u8{ @splat(1), @splat(2) };
    const Case = struct { first: usize, later: usize };
    for ([_]?u64{ null, 5_000 }) |ahead| {
        errdefer std.debug.print("{?} us ahead\n", .{ahead});
        var sent: [3][secured.len]u8 = undefined;
        for ([_]Case{ .{ .first = 0, .later = 0 }, .{ .first = 0, .later = 1 }, .{ .first = 1, .later = 1 } }, &sent) |case, *bytes| {
            const radio = try start(&driver);
            try radio.set_mac_keys(&.{ .index = 1, .previous = @splat(1), .current = @splat(2), .next = @splat(3), .frame_counter = 5 });
            radio.set_extended_address(addresses[case.first]);
            try radio.transmit(&.{
                .bytes = secured,
                .channel = 11,
                .security = .assign_counter,
                .tx_at_us = if (ahead) |us| radio.now_us() + us else null,
                .max_frame_retries = 0,
            });
            radio.set_extended_address(addresses[case.later]);
            fake.run_for(20_000);
            bytes.* = fake.last(.frame, 0).?.bytes()[0..secured.len].*;
            try fake.check();
        }
        try std.testing.expectEqualSlices(u8, &sent[0], &sent[1]);
        try std.testing.expect(!std.mem.eql(u8, &sent[0], &sent[2]));
    }
}

test "a resend keeps its counter only for the same frame" {
    var driver: Driver = undefined;
    const radio = try start(&driver);
    try radio.set_mac_keys(&.{ .index = 1, .previous = @splat(1), .current = @splat(2), .next = @splat(3), .frame_counter = 5 });
    const bytes = struct {
        var frame: [secured.len]u8 = secured[0..secured.len].*;
    };
    var first: [secured.len]u8 = undefined;
    for ([_]struct { security: Interface.TxSecurity, payload: u8, counter: u32 }{
        .{ .security = .assign_counter, .payload = 0x44, .counter = 5 },
        .{ .security = .keep_counter, .payload = 0x44, .counter = 5 },
        // Another plaintext needs another nonce.
        .{ .security = .keep_counter, .payload = 0x45, .counter = 6 },
    }) |step| {
        bytes.frame[20] = step.payload;
        if (step.security == .keep_counter) std.mem.writeInt(u32, bytes.frame[10..14], 5, .little);
        const before = fake.now();
        try radio.transmit(&.{ .bytes = &bytes.frame, .channel = 11, .security = step.security });
        fake.run_for(20_000);
        try std.testing.expect(radio.poll().? == .tx_started);
        const done = radio.poll().?.tx_done;
        try std.testing.expectEqual(Interface.TxStatus.sent, done.status);
        const sent = fake.last(.frame, before).?.bytes();
        try std.testing.expectEqual(step.counter, std.mem.readInt(u32, sent[10..14], .little));
        if (step.security == .assign_counter) first = sent[0..secured.len].*;
        try std.testing.expectEqual(step.counter == 5, std.mem.eql(u8, &first, sent));
    }
    try fake.check();
}

test "a fault calls the consumer once" {
    const Hook = struct {
        var calls: usize = 0;

        fn call(_: ?*anyopaque) void {
            calls += 1;
        }
    };
    Hook.calls = 0;
    var driver: Driver = undefined;
    const radio = try start(&driver);
    radio.set_notify(.{ .call = Hook.call, .context = null });
    try radio.receive(11);
    fake.controls.assert_at = fake.now() + 100;
    fake.run_for(500);
    try std.testing.expectEqual(1, Hook.calls);
    try std.testing.expect(radio.poll().? == .fault);
    try std.testing.expectEqual(null, radio.poll());
    fake.run_for(5_000);
    try std.testing.expectEqual(1, Hook.calls);
}

/// Leave one completed frame in RAIL and return its preamble time on the air.
fn send_once(radio: Interface) !u64 {
    try radio.transmit(&.{ .bytes = own, .channel = 11 });
    fake.run_for(30_000);
    try std.testing.expect(radio.poll().? == .tx_started);
    try std.testing.expectEqual(Interface.TxStatus.sent, radio.poll().?.tx_done.status);
    return fake.air()[0].start;
}

test "a stop in backoff one clock turn after a frame reports no second start" {
    var driver: Driver = undefined;
    const radio = try start(&driver);
    const repeated = try send_once(radio) + (1 << 32);
    fake.run_until(repeated - 1_000);
    fake.controls.cca_us = 2_000;
    try radio.transmit(&.{ .bytes = own, .channel = 11 });
    fake.run_until(repeated + 300);
    try std.testing.expectEqual(.csma, driver.phase);
    try radio.sleep();
    try std.testing.expectEqual(1, fake.air().len);
    try std.testing.expectEqual(.tx_done, std.meta.activeTag(radio.poll().?));
    try std.testing.expectEqual(null, radio.poll());
    try fake.check();
}

test "a late ACK timeout two clock turns after a frame cannot complete an armed attempt" {
    var driver: Driver = undefined;
    const radio = try start(&driver);
    const repeated = try send_once(radio) + (2 << 32);
    fake.run_until(repeated - 300);
    try radio.transmit(&.{ .bytes = asking, .channel = 11, .csma_ca = false, .max_frame_retries = 0 });
    fake.run_until(repeated + 200);
    try std.testing.expectEqual(.armed, driver.phase);
    fake.deliver(.{ .rx_ack_timeout = true }, null);
    try std.testing.expectEqual(.armed, driver.phase);
    fake.run_for(5_000);
    try std.testing.expectEqual(fake.air()[1].start + fake.clock_offset + rules.shr_us, radio.poll().?.tx_started.timestamp_us);
    try std.testing.expectEqual(.no_ack, radio.poll().?.tx_done.status);
    try fake.check();
}

test "a stop before a retry goes on air reports only the first attempt" {
    for ([_]bool{ true, false }) |csma| {
        var driver: Driver = undefined;
        const radio = try start(&driver);
        try radio.transmit(&.{ .bytes = asking, .channel = 11, .csma_ca = csma, .max_frame_retries = 1 });
        const limit = fake.now() + 30_000;
        while (driver.tx.attempt < 2 and fake.now() < limit) fake.run_for(10);
        try std.testing.expectEqual(2, driver.tx.attempt);
        try radio.sleep();
        try std.testing.expectEqual(1, fake.air().len);
        try std.testing.expectEqual(1, radio.poll().?.tx_started.attempt);
        try std.testing.expectEqual(.tx_done, std.meta.activeTag(radio.poll().?));
        try fake.check();
    }
}

test "without a retained tick a stop rejects captures before the attempt and in the future" {
    for ([_]u64{ 30_000, 3_000_000_000 }) |delay| {
        var driver: Driver = undefined;
        const radio = try start(&driver);
        const first = try send_once(radio);
        fake.run_until(first + delay);

        fake.controls.refuse = .tx_preamble_start;
        fake.controls.cca_us = 2_000;
        try radio.transmit(&.{ .bytes = own, .channel = 11 });
        try std.testing.expectEqual(null, fake.controls.refuse);
        try radio.sleep();
        try std.testing.expectEqual(.tx_done, std.meta.activeTag(radio.poll().?));
        try fake.check();
    }
}

test "stale preamble during backoff" {
    var driver: Driver = undefined;
    const radio = try start(&driver);
    try radio.transmit(&.{ .bytes = own, .channel = 11 });
    fake.run_for(30_000);
    try std.testing.expect(radio.poll().? == .tx_started);
    try std.testing.expectEqual(Interface.TxStatus.sent, radio.poll().?.tx_done.status);

    // More than half a RAIL clock turn since the last preamble.
    fake.run_for(3_000_000_000);
    fake.controls.cca_us = 2_000;
    try radio.transmit(&.{ .bytes = own, .channel = 11 });
    try std.testing.expect(driver.phase == .csma);
    try radio.sleep();
    try std.testing.expectEqual(1, fake.air().len);
    try std.testing.expectEqual(std.meta.Tag(Interface.Event).tx_done, std.meta.activeTag(radio.poll().?));
    try fake.check();
}

test "receive renewal survives the frame and its ACK" {
    var driver: Driver = undefined;
    for ([_]u64{ 1_300, 500 }) |after_sync| {
        const radio = try start(&driver);
        try radio.receive(11);
        const sync = fake.now() + 500;
        fake.hear(.{ .bytes = to_us, .channel = 11, .sfd_end = sync });
        fake.run_until(sync + after_sync);
        if (after_sync == 1_300) try std.testing.expect(driver.staged.part == .acking);
        try radio.receive(11);
        fake.run_for(2_000);
        try std.testing.expect(radio.poll().?.rx.ack_sent);
        try std.testing.expectEqual(@as(?u8, 11), fake_channel());

        fake.hear(.{ .bytes = to_all, .channel = 11, .sfd_end = fake.now() + 500 });
        fake.run_for(3_000);
        try std.testing.expect(radio.poll().? == .rx);
        try std.testing.expectEqual(null, fake_channel());
        try fake.check();
    }
}

test "failed retry keeps the transmitted CSL header" {
    const bytes: []const u8 = [_]u8{ 0x69, 0xaa } ++ own_secured[2..15] ++ [_]u8{ 0x04, 0x0d, 0, 0, 0, 0, 0x80, 0x3f } ++ own_secured[15..];
    var driver: Driver = undefined;
    for ([_]bool{ true, false }) |csma| {
        const radio = try start(&driver);
        var keys: Interface.MacKeys = .{ .index = 1, .previous = @splat(1), .current = @splat(2), .next = @splat(3), .frame_counter = 5 };
        try radio.set_mac_keys(&keys);
        try radio.set_csl(.{ .period = 1000, .peer = .{ .short = 2, .extended = @splat(1) } });
        try radio.set_csl_sample_time(radio.now_us() + 1_000_000);
        try radio.transmit(&.{ .bytes = bytes, .channel = 11, .security = .assign_counter, .csma_ca = csma, .max_frame_retries = 1 });
        const limit = fake.now() + 30_000;
        while (driver.phase != .ack_wait and fake.now() < limit) fake.run_for(1);
        try std.testing.expect(driver.phase == .ack_wait);
        const sent = fake.last(.frame, 0).?.bytes()[0..23].*;
        if (csma) {
            keys.index = 9;
            try radio.set_mac_keys(&keys);
        } else {
            // The scheduled retry returns its counter when the seal fails.
            fake.controls.failing_block = 1;
        }
        try radio.set_csl(.{ .period = 500, .peer = .{ .short = 2, .extended = @splat(1) } });
        fake.run_for(30_000);
        try std.testing.expect(radio.poll().? == .tx_started);
        const event = radio.poll().?;
        const done = if (event == .tx_started) radio.poll().?.tx_done else event.tx_done;
        try std.testing.expectEqual(Interface.TxStatus.failed, done.status);
        try std.testing.expectEqualSlices(u8, &sent, done.sent_header.?);
        try fake.check();
    }
}

test "response window preserves a receive renewal" {
    var driver: Driver = undefined;
    const radio = try start(&driver);
    try radio.transmit(&.{ .bytes = poll_frame, .channel = 20 });
    try acknowledge(radio, true);
    try radio.receive(20);
    fake.hear(.{ .bytes = to_all, .channel = 20, .sfd_end = fake.now() + 500 });
    // Another frame belongs to the window even though its ACK ends later.
    hear_at(radio, to_us, 20, driver.want.response_until.? - 1_200);
    fake.run_for(105_000);
    try std.testing.expect(radio.poll().? == .rx);
    try std.testing.expect(radio.poll().?.rx.ack_sent);
    try std.testing.expectEqual(@as(?u8, 20), fake_channel());
    try fake.check();
}

const contract = @import("receive_contract");

fn fail_timer(radio: Interface) !void {
    // An earlier deadline forces a new arm, even during the wait for an ACK.
    fake.controls.refuse = .set_timer;
    try std.testing.expectError(error.InvalidState, radio.receive_at(11, radio.now_us() + rules.window_open_lead_us + 100, 500));
    try std.testing.expect(radio.poll().? == .fault);
    try std.testing.expectEqual(Interface.State.disabled, radio.state());
}

const ReceiveFixture = struct {
    driver: Driver,
    radio: Interface,
    idle: bool,
    staged: ?Interface.TxRequest,
    slept: bool,

    pub fn init(self: *ReceiveFixture) !void {
        self.radio = try start(&self.driver);
        self.idle = false;
        self.staged = null;
        self.slept = false;
    }

    pub fn deinit(_: *ReceiveFixture) void {
        Driver.chip = .{};
    }

    fn receive(self: *ReceiveFixture, channel: u8) !void {
        try Driver.receive_after_exchange(self.radio.ptr, channel);
        try self.radio.set_rx_on_when_idle(self.idle);
    }

    fn fault(self: *ReceiveFixture, during_tx: bool, replaced: bool) !void {
        const radio = self.radio;
        try fail_timer(radio);
        try radio.enable();
        if (try Driver.recover_fault_receive(radio.ptr, !replaced) != null) {
            try radio.set_rx_on_when_idle(self.idle);
        } else if (!replaced and during_tx and self.idle) try self.receive(18);
    }

    fn stage(self: *ReceiveFixture, bytes: []const u8) !void {
        // An unread terminal prevents the driver taking the next request.
        try self.radio.cca();
        fake.run_for(600);
        const request: Interface.TxRequest = .{ .channel = 18, .bytes = bytes, .csma_ca = false, .max_frame_retries = 0 };
        try std.testing.expectError(error.Busy, Driver.transmit_with_poll_response(self.radio.ptr, &request, true));
        self.staged = request;
    }

    fn send(self: *ReceiveFixture, action: contract.Step) !contract.Event {
        const radio = self.radio;
        const ack = switch (action) {
            .tx_acked, .tx_no_ack, .tx_ack_fault, .tx_alt_fault, .retry_no_ack, .retry_ack_fault, .resume_retry => true,
            else => false,
        };
        var request = self.staged orelse Interface.TxRequest{
            .channel = 18,
            .bytes = if (ack) asking else own,
            .csma_ca = action == .tx_cca_fail,
            .max_frame_retries = 0,
            .max_csma_backoffs = 0,
        };
        if (self.staged != null) {
            try std.testing.expect(radio.poll().? == .cca_done);
            self.staged = null;
        }
        request.receive_after = self.idle and !self.slept;
        self.slept = false;
        if (action == .tx_miss or action == .tx_alt_miss) request.tx_at_us = radio.now_us();
        try Driver.transmit_with_poll_response(radio.ptr, &request, true);
        switch (action) {
            .tx_acked => {
                try acknowledge(radio, false);
                return .acked;
            },
            .tx_cca_fail => fake.deliver(.{ .tx_channel_busy = true }, null),
            .tx_fault, .tx_ack_fault, .tx_alt_fault, .retry_ack_fault => {
                const limit = fake.now() + 5000;
                const phase: Driver.Phase = if (ack) .ack_wait else .armed;
                while (self.driver.phase != phase) {
                    if (fake.now() >= limit) return error.MissingPhase;
                    fake.run_for(1);
                }
                try self.fault(true, self.idle and (action == .tx_alt_fault or action == .retry_ack_fault));
            },
            else => fake.run_for(6000),
        }
        while (radio.poll()) |event| switch (event) {
            .tx_started => {},
            .tx_done => |done| return switch (done.status) {
                .sent => .sent,
                .acked => .acked,
                .missed => .missed,
                .no_ack => .no_ack,
                .aborted, .failed => .aborted,
                .channel_access_failure => .cca_fail,
            },
            else => return error.UnexpectedEvent,
        };
        return error.MissingTerminal;
    }

    pub fn step(self: *ReceiveFixture, action: contract.Step) !contract.Observation {
        const radio = self.radio;
        var event: contract.Event = .none;
        switch (action) {
            .receive_a, .receive_b, .receive_c => {
                try self.receive(if (action == .receive_a) 20 else if (action == .receive_b) 18 else 24);
                event = .ok;
            },
            .policy_on, .policy_off => {
                self.idle = action == .policy_on;
                try radio.set_rx_on_when_idle(self.idle);
                event = .ok;
            },
            .sleep, .enable => {
                if (action == .enable) try radio.enable();
                self.slept = self.staged != null;
                try Driver.sleep_after_receive(radio.ptr, true);
                event = .ok;
            },
            .disable => {
                try radio.disable();
                self.staged = null;
                self.slept = false;
                event = .ok;
            },
            .receive_at => {
                try radio.receive_at(20, radio.now_us() + 20000, 15000);
                event = .ok;
            },
            .window_start, .window_end, .retire_poll => run_to(radio, self.driver.alarm.?.deadline + 50),
            .scan => {
                try radio.energy_scan(18, 128);
                fake.run_for(2000);
                try std.testing.expect(radio.poll().? == .energy_scan_done);
                event = .scan_done;
            },
            .open_poll, .sleep_poll_tx => {
                try Driver.transmit_with_poll_response(radio.ptr, &.{ .channel = 20, .bytes = poll_frame }, true);
                if (action == .sleep_poll_tx) {
                    try Driver.sleep_after_receive(radio.ptr, true);
                    event = .acked;
                }
                try acknowledge(radio, true);
            },
            .frame, .bad_crc, .filtered => {
                fake.hear(.{ .channel = fake_channel() orelse return error.NotListening, .bytes = if (action == .filtered) to_other else to_all, .sfd_end = fake.now() + 500, .fcs_ok = action != .bad_crc });
                fake.run_for(2000);
            },
            .fault => try self.fault(false, false),
            .fault_retune_enable => {
                try self.fault(false, true);
                self.idle = true;
                try self.receive(18);
                event = .ok;
            },
            .stage_tx => try self.stage(own),
            .reject_tx => {
                var request = self.staged.?;
                request.channel = 5;
                self.staged = null;
                self.slept = false;
                try std.testing.expect(radio.poll().? == .cca_done);
                try std.testing.expectError(error.InvalidArgument, Driver.transmit_with_poll_response(radio.ptr, &request, true));
                event = .rejected;
            },
            .retry_no_ack, .retry_ack_fault => {
                try std.testing.expectEqual(contract.Event.no_ack, try self.send(action));
                try self.receive(18);
                try self.stage(asking);
            },
            else => {
                event = try self.send(action);
                if (self.idle and (action == .tx_alt_sent or action == .tx_alt_miss or action == .tx_alt_fault)) try self.receive(24);
            },
        }
        if (self.staged == null) while (radio.poll()) |result| switch (result) {
            .rx => event = .frame,
            .rx_error, .cca_done => {},
            else => return error.UnexpectedEvent,
        };
        try fake.check();
        return .{ .event = event, .listening = if (fake_channel()) |channel| switch (channel) {
            20 => .a,
            18 => .b,
            24 => .c,
            else => return error.UnexpectedChannel,
        } else null };
    }
};

test "simulated RAIL follows the shared receive contract" {
    try contract.check(ReceiveFixture);
}

test "response owns RX until expiry or an accepted start" {
    const End = enum { expiry, cca, scan, csma, scheduled, scheduled_cca, refused, missed, other, sleep, disable, keep };
    for (std.enums.values(End)) |how| {
        errdefer std.debug.print("window end {t}\n", .{how});
        var driver: Driver = undefined;
        const radio = try start(&driver);
        try radio.receive(11);
        try radio.transmit(&.{ .bytes = poll_frame, .channel = 20 });
        try acknowledge(radio, true);
        try std.testing.expectEqual(20, fake_channel());
        try std.testing.expectEqual(11, Driver.receive_intent_channel(radio.ptr));
        try radio.receive(20);
        try std.testing.expect(driver.want.promise == .behind_window);
        const until = driver.want.response_until.?;
        try radio.set_rx_on_when_idle(false);
        try radio.receive_at(13, radio.now_us() + 200000, 10000);
        radio.set_pan_id(pan);
        try std.testing.expectEqual(null, radio.poll());
        try std.testing.expect(driver.want.promise == .behind_window);
        switch (how) {
            .expiry => run_to(radio, until + 1),
            .cca => try radio.cca(),
            .scan => try radio.energy_scan(11, 1000),
            .csma => try radio.transmit(&.{ .channel = 11, .bytes = own }),
            .scheduled, .scheduled_cca, .refused, .missed => {
                const at = radio.now_us() + 5000;
                if (how == .refused) fake.controls.refuse = .start_scheduled_tx;
                try radio.transmit(&.{ .channel = 11, .bytes = own, .max_frame_retries = 0, .csma_ca = how == .scheduled_cca, .tx_at_us = if (how == .missed) radio.now_us() else at });
                try std.testing.expectEqual(until, driver.want.response_until);
                run_to(radio, at + 3000);
                if (how == .refused or how == .missed) {
                    try std.testing.expectEqual(Interface.TxStatus.missed, radio.poll().?.tx_done.status);
                    try std.testing.expectEqual(until, driver.want.response_until);
                    try std.testing.expect(driver.want.promise == .behind_window);
                    continue;
                }
            },
            .other => try radio.receive(12),
            .sleep => try radio.sleep(),
            .disable => try radio.disable(),
            .keep => {
                try Driver.sleep_after_receive(radio.ptr, false);
                try std.testing.expectEqual(until, driver.want.response_until);
                try std.testing.expect(driver.want.promise == .none);
                continue;
            },
        }
        try std.testing.expectEqual(null, driver.want.response_until);
        if (how == .other or how == .sleep or how == .disable) {
            try std.testing.expect(driver.want.promise == .none);
        } else {
            try std.testing.expect(driver.want.promise == .owed);
            fake.run_for(10000);
            try std.testing.expectEqual(20, fake_channel());
        }
        try fake.check();
    }
}

test "withdrawal and replacement before, at and after the packet and ACK ends" {
    const Action = enum { sleep, idle_off, return_request, return_idle, renew, same, retune, replace };
    for (std.enums.values(Action)) |action| for ([_]u64{ 0, 542 }) |offset| for ([_]i64{ -100, 0, 100 }) |delta| {
        errdefer std.debug.print("{t} offset {d} delta {d}\n", .{ action, offset, delta });
        var driver: Driver = undefined;
        const radio = try start(&driver);
        if (action == .return_idle) try radio.set_rx_on_when_idle(true) else try radio.receive(11);
        if (action == .idle_off) try radio.set_rx_on_when_idle(true);
        const frame: fake.PeerFrame = .{ .channel = 11, .bytes = to_us, .sfd_end = fake.now() + 500 };
        fake.hear(frame);
        fake.run_until(@intCast(@as(i64, @intCast(frame.end() + offset)) + delta));
        const in_flight = driver.staged.part != .none;
        switch (action) {
            .sleep => try Driver.sleep_after_receive(radio.ptr, true),
            .idle_off => try radio.set_rx_on_when_idle(false),
            .return_request, .return_idle => {
                if (action == .return_idle) try radio.set_rx_on_when_idle(false) else try Driver.sleep_after_receive(radio.ptr, false);
                try Driver.receive_after_exchange(radio.ptr, 11);
            },
            .renew => try radio.receive(11),
            .same => try Driver.receive_after_exchange(radio.ptr, 11),
            .retune, .replace => {
                if (in_flight) try std.testing.expectError(error.Busy, radio.receive(12));
                try Driver.receive_after_exchange(radio.ptr, 12);
                if (action == .replace) try Driver.receive_after_exchange(radio.ptr, 13);
            },
        }
        fake.run_for(3000);
        try std.testing.expect(radio.poll().?.rx.ack_sent);
        const expected: ?u8 = switch (action) {
            .sleep, .idle_off => null,
            .renew, .return_request, .return_idle => 11,
            .same => if (in_flight) null else 11,
            .retune => 12,
            .replace => 13,
        };
        try std.testing.expectEqual(expected, fake_channel());
        try fake.check();
    };
}

test "fault snapshot survives another fault until restored, replaced or discarded" {
    const Action = enum { restore, disable, sleep, replace, discard, discard_disabled, fail_restore, fail_enable, quarantine, busy };
    for (std.enums.values(Action)) |action| {
        errdefer std.debug.print("{t}\n", .{action});
        var driver: Driver = undefined;
        const radio = try start(&driver);
        try radio.transmit(&.{ .bytes = poll_frame, .channel = 20 });
        try acknowledge(radio, true);
        try Driver.receive_after_exchange(radio.ptr, 20);
        const idle = action == .fail_enable or action == .discard or action == .discard_disabled;
        try radio.set_rx_on_when_idle(idle);
        try fail_timer(radio);
        try std.testing.expect(driver.want.after_fault.?.owed);
        try std.testing.expectError(error.InvalidState, Driver.recover_fault_receive(radio.ptr, true));
        switch (action) {
            .disable => try radio.disable(),
            .discard_disabled => _ = try Driver.recover_fault_receive(radio.ptr, false),
            .fail_enable => {
                fake.controls.refuse = .start_rx;
                try std.testing.expectError(error.HardwareFault, radio.enable());
                try std.testing.expect(driver.want.after_fault.?.owed);
                continue;
            },
            else => {},
        }
        try radio.enable();
        switch (action) {
            .sleep => try radio.sleep(),
            .replace => try radio.receive(12),
            .discard => _ = try Driver.recover_fault_receive(radio.ptr, false),
            .busy => {
                try radio.cca();
                try std.testing.expectError(error.Busy, Driver.recover_fault_receive(radio.ptr, true));
                try std.testing.expect(driver.want.after_fault.?.owed);
                fake.run_for(1000);
            },
            .quarantine => {
                fake.controls.assert_at = fake.now();
                fake.run_for(1);
                try std.testing.expect(Driver.is_quarantined(radio.ptr));
                try std.testing.expectEqual(null, driver.want.after_fault);
                continue;
            },
            .restore => {
                try fail_timer(radio);
                try radio.enable();
            },
            .fail_restore => {
                fake.controls.refuse = .start_rx;
                try std.testing.expectError(error.InvalidState, Driver.recover_fault_receive(radio.ptr, true));
                try std.testing.expect(driver.want.after_fault.?.owed);
                try radio.enable();
            },
            else => {},
        }
        const saved = try Driver.recover_fault_receive(radio.ptr, true);
        const restored = action == .restore or action == .fail_restore or action == .busy;
        try std.testing.expectEqual(if (restored) @as(?u8, 20) else null, saved);
        try std.testing.expectEqual(restored, driver.want.promise == .owed);
        try std.testing.expectEqual(if (action == .replace) @as(?u8, 12) else saved, fake_channel());
        try std.testing.expectEqual(null, driver.want.after_fault);
        try fake.check();
    }
}

test "masked hooks refuse changes and queries read memory" {
    var driver: Driver = undefined;
    const radio = try start(&driver);
    try radio.receive(11);
    try std.testing.expectError(error.InvalidArgument, Driver.receive_after_exchange(radio.ptr, 27));
    fake.calls.mask();
    defer fake.calls.unmask();
    try std.testing.expectError(error.Busy, Driver.receive_after_exchange(radio.ptr, 12));
    try std.testing.expectError(error.Busy, Driver.sleep_after_receive(radio.ptr, true));
    try std.testing.expectError(error.Busy, Driver.recover_fault_receive(radio.ptr, false));
    try std.testing.expectError(error.Busy, Driver.transmit_with_poll_response(radio.ptr, &.{ .bytes = own, .channel = 11 }, false));
    try std.testing.expectEqual(11, Driver.receive_intent_channel(radio.ptr));
    try std.testing.expect(!Driver.is_quarantined(radio.ptr));
}

test "a fault saves only what the last packet left outstanding" {
    for ([_]bool{ false, true }) |retune| for ([_]i64{ -200, 0, 200, 542, 700 }) |delta| {
        var driver: Driver = undefined;
        const radio = try start(&driver);
        try radio.receive(11);
        const frame: fake.PeerFrame = .{ .bytes = to_us, .channel = 11, .sfd_end = fake.now() + 500 };
        fake.hear(frame);
        fake.run_until(frame.sfd_end + 200);
        if (retune) try Driver.receive_after_exchange(radio.ptr, 12);
        fake.run_until(@intCast(@as(i64, @intCast(frame.end())) + delta));
        try fail_timer(radio);
        const count = count_frames(radio);
        try std.testing.expectEqual(@as(usize, @intFromBool(delta >= 0)), count);
        try radio.enable();
        const expected: ?u8 = if (retune) 12 else if (delta < 0) 11 else null;
        try std.testing.expectEqual(expected, try Driver.recover_fault_receive(radio.ptr, true));
        try std.testing.expectEqual(expected, fake_channel());
        try fake.check();
    };
}

test "a poll needs permission at admission and at its ACK" {
    for ([_]bool{ false, true }) |allow| for ([_]bool{ false, true }) |close| {
        var driver: Driver = undefined;
        const radio = try start(&driver);
        try radio.receive(11);
        try Driver.transmit_with_poll_response(radio.ptr, &.{ .channel = 20, .bytes = poll_frame, .receive_after = true }, allow);
        try Driver.sleep_after_receive(radio.ptr, close);
        try acknowledge(radio, true);
        try std.testing.expectEqual(null, Driver.receive_intent_channel(radio.ptr));
        try std.testing.expectEqual(if (allow and !close) @as(?u8, 20) else null, fake_channel());
        try fake.check();
    };
}

test "a promise survives bad frames and a transmit but a good idle frame fulfils it" {
    for ([_]bool{ false, true }) |idle| {
        var driver: Driver = undefined;
        const radio = try start(&driver);
        try radio.transmit(&.{ .channel = 20, .bytes = poll_frame });
        try acknowledge(radio, true);
        try radio.receive(20);
        try radio.set_rx_on_when_idle(idle);
        run_to(radio, driver.want.response_until.? + 10);
        try radio.receive(20);
        fake.hear(.{ .channel = 20, .bytes = to_other, .sfd_end = fake.now() + 500 });
        fake.run_for(3000);
        fake.hear(.{ .channel = 20, .bytes = to_all, .sfd_end = fake.now() + 500, .fcs_ok = false });
        fake.run_for(3000);
        try std.testing.expect(driver.want.promise == .owed);
        try radio.transmit(&.{ .channel = 11, .bytes = own, .receive_after = true });
        fake.run_for(10000);
        try std.testing.expectEqual(20, fake_channel());
        try std.testing.expect(driver.want.promise == .owed);
        fake.hear(.{ .channel = 20, .bytes = to_all, .sfd_end = fake.now() + 500 });
        fake.run_for(3000);
        try std.testing.expect(driver.want.promise == .none);
        try std.testing.expectEqual(20, fake_channel());
        try std.testing.expectEqual(1, count_frames(radio));
        try radio.transmit(&.{ .channel = 11, .bytes = own, .receive_after = true });
        fake.run_for(10000);
        try std.testing.expectEqual(11, fake_channel());
        try fake.check();
    }
}

test "a refused admission cannot change a poll promise or transmit permissions" {
    var driver: Driver = undefined;
    const radio = try start(&driver);
    try radio.transmit(&.{ .channel = 20, .bytes = poll_frame });
    try acknowledge(radio, true);
    try radio.receive(20);
    const want = driver.want;
    const request: Interface.TxRequest = .{
        .channel = 11,
        .bytes = own,
        .tx_at_us = radio.now_us() + (1 << 31) + 1000,
        .max_frame_retries = 0,
    };
    try std.testing.expectError(error.InvalidArgument, Driver.transmit_with_poll_response(radio.ptr, &request, false));
    try std.testing.expectEqualDeep(want, driver.want);
    try std.testing.expect(!driver.tx.keep_receive and driver.tx.may_open_window);
    try fake.check();
}

test "a frame heard during CSMA cannot fulfil a poll promise" {
    var driver: Driver = undefined;
    const radio = try start(&driver);
    try radio.transmit(&.{ .channel = 20, .bytes = poll_frame });
    try acknowledge(radio, true);
    try Driver.receive_after_exchange(radio.ptr, 20);
    fake.controls.cca_us = 3000;
    try radio.transmit(&.{ .channel = 20, .bytes = own });
    fake.hear(.{ .channel = 20, .bytes = to_all, .sfd_end = fake.now() + 500 });
    fake.run_for(2000);
    try std.testing.expect(radio.poll().? == .rx);
    try std.testing.expect(driver.want.promise == .owed);
    fake.run_for(6000);
    try std.testing.expectEqual(20, fake_channel());
    try std.testing.expect(driver.want.promise == .owed);
    try fake.check();
}

test "receive after expiry with the timer pending does not acquire a promise" {
    const Call = enum { native, exchange, recover };
    for (std.enums.values(Call)) |call| {
        var driver: Driver = undefined;
        const radio = try start(&driver);
        if (call == .recover) {
            try radio.receive(20);
            try fail_timer(radio);
            try radio.enable();
        }
        try radio.transmit(&.{ .bytes = poll_frame, .channel = 20 });
        try acknowledge(radio, true);
        const end = driver.want.response_until.? - fake.clock_offset;
        fake.controls.hold = .{ .from = end - 5, .until = end + 100 };
        fake.run_until(end + 2);
        try std.testing.expect(driver.want.response_until != null);
        switch (call) {
            .native => try radio.receive(20),
            .exchange => try Driver.receive_after_exchange(radio.ptr, 20),
            .recover => try std.testing.expectEqual(20, try Driver.recover_fault_receive(radio.ptr, true)),
        }
        fake.run_for(200);
        try radio.transmit(&.{ .bytes = own, .channel = 11, .receive_after = true });
        fake.run_for(10000);
        try std.testing.expectEqual(11, fake_channel());
        try fake.check();
    }
}

test "a fresh Receive after withdrawal cannot give a poll response to ordinary RX" {
    const Withdraw = enum { keep, close, idle_off, idle_only };
    const Expiry = enum { before, during, after };
    for (std.enums.values(Withdraw)) |how| for (std.enums.values(Expiry)) |expiry| {
        errdefer std.debug.print("{t} {t}\n", .{ how, expiry });
        var driver: Driver = undefined;
        const radio = try start(&driver);
        try radio.receive(20);
        if (how == .idle_only) {
            fake.hear(.{ .channel = 20, .bytes = to_all, .sfd_end = fake.now() + 500 });
            fake.run_for(2000);
            try std.testing.expectEqual(1, count_frames(radio));
        }
        try radio.transmit(&.{ .channel = 20, .bytes = poll_frame });
        try acknowledge(radio, true);
        if (how != .idle_only) try radio.receive(20);
        if (how == .idle_only or how == .idle_off) try radio.set_rx_on_when_idle(true);
        const end = driver.want.response_until.? - fake.clock_offset;
        fake.hear(.{ .channel = 20, .bytes = to_us, .sfd_end = end - 700 });
        fake.run_until(if (expiry == .before) end + 50 else end - 300);
        switch (how) {
            .idle_only, .idle_off => try radio.set_rx_on_when_idle(false),
            .keep, .close => try Driver.sleep_after_receive(radio.ptr, how == .close),
        }
        if (expiry == .during) fake.run_until(end + 50);
        try Driver.receive_after_exchange(radio.ptr, 20);
        fake.run_until(end + 2000);
        try std.testing.expect(radio.poll().?.rx.ack_sent);
        try std.testing.expectEqual(20, fake_channel());
        fake.hear(.{ .channel = 20, .bytes = to_all, .sfd_end = fake.now() + 500 });
        fake.run_for(2000);
        try std.testing.expectEqual(1, count_frames(radio));
        try std.testing.expectEqual(null, fake_channel());
        try fake.check();
    };
}

test "a timed miss before submit returns has its own receive permissions at arming" {
    const Probe = struct {
        var keep: bool = undefined;
        var allow: bool = undefined;
        fn armed() void {
            fake.controls.timer_armed = null;
            const tx = &Driver.chip.route.?.tx;
            keep = tx.keep_receive;
            allow = tx.may_open_window;
            // The timer interrupt runs on the unmask at the end of admission.
            fake.run_for(rules.timer_min_us);
        }
    };
    for ([_]bool{ false, true }) |rcp| {
        var driver: Driver = undefined;
        const radio = try start(&driver);
        var request: Interface.TxRequest = .{ .channel = 11, .bytes = own, .csma_ca = false, .max_frame_retries = 0, .receive_after = true };
        if (rcp) try radio.transmit(&request) else try Driver.transmit_with_poll_response(radio.ptr, &request, false);
        fake.run_for(5000);
        try std.testing.expect(radio.poll().? == .tx_started);
        try std.testing.expect(radio.poll().?.tx_done.status == .sent);
        try radio.receive(20);
        request.tx_at_us = radio.now_us();
        fake.controls.timer_armed = Probe.armed;
        if (rcp) try Driver.transmit_with_poll_response(radio.ptr, &request, false) else try radio.transmit(&request);
        try std.testing.expect(driver.op == .none);
        try std.testing.expectEqual(Interface.TxStatus.missed, radio.poll().?.tx_done.status);
        try std.testing.expectEqual(if (rcp) @as(u8, 20) else 11, fake_channel());
        try std.testing.expectEqual(rcp, Probe.keep);
        try std.testing.expectEqual(!rcp, Probe.allow);
        try fake.check();
    }
}

test "SFD at each step of withdrawal and the following Receive" {
    const Withdrawal = enum { keep, close, idle_off, discard };
    const Boundary = enum { expired, closed, open };
    const During = enum { withdrawal, receive };
    for (std.enums.values(Withdrawal)) |how| for (std.enums.values(Boundary)) |boundary| {
        // A close at withdrawal cannot leave an open window.
        if (how == .close and boundary != .closed) continue;
        for (std.enums.values(During)) |during| for (0..rules.mask_hold_us + 1) |tick| {
            errdefer std.debug.print("{t} {t} {t} +{d}\n", .{ how, boundary, during, tick });
            var driver: Driver = undefined;
            const radio = try start(&driver);
            try radio.transmit(&.{ .channel = 20, .bytes = poll_frame });
            try acknowledge(radio, true);
            try radio.receive(20);
            if (how == .idle_off or how == .discard) try radio.set_rx_on_when_idle(true);
            const end = driver.want.response_until.? - fake.clock_offset;
            const withdraw_at = end - 700;
            const receive_at = if (boundary == .expired) end + 100 else end - 300;
            // Keep the receiver physically on through closing the response
            // window, even when the SFD comes during the second call.
            try radio.receive_at(20, radio.now_us() + 500, 105000);
            const sync = (if (during == .withdrawal) withdraw_at else receive_at) + tick;
            fake.hear(.{ .channel = 20, .bytes = to_us, .sfd_end = sync });
            fake.run_until(withdraw_at);
            switch (how) {
                .keep, .close => try Driver.sleep_after_receive(radio.ptr, how == .close),
                .idle_off => try radio.set_rx_on_when_idle(false),
                .discard => _ = try Driver.recover_fault_receive(radio.ptr, false),
            }
            const close_at = fake.now();
            if (boundary == .closed and how != .close) try Driver.sleep_after_receive(radio.ptr, true);
            fake.run_until(receive_at);
            try Driver.receive_after_exchange(radio.ptr, 20);
            fake.run_until(end + 10000);
            try std.testing.expect(radio.poll().?.rx.ack_sent);
            // The fake samples RAIL after one tick each for time_us and get_time.
            const from = receive_at + 2;
            const cutoff = if (how == .close) withdraw_at + 2 else if (boundary == .closed) close_at + 2 else end;
            const ordinary = sync >= @max(from, cutoff);
            try std.testing.expectEqual(if (ordinary) null else @as(?u8, 20), fake_channel());
            try fake.check();
        };
    };
}

test "an accepted CCA ends the response window at the admission sample" {
    for ([_]bool{ true, false }) |before| {
        var driver: Driver = undefined;
        const radio = try start(&driver);
        try radio.transmit(&.{ .channel = 20, .bytes = poll_frame });
        try acknowledge(radio, true);
        try radio.receive(20);
        const at = fake.now() + 500;
        fake.hear(.{ .channel = 20, .bytes = to_us, .sfd_end = at });
        fake.run_until(at - if (before) @as(u64, 20) else 150);
        fake.controls.preemption = .{ .at = .start, .us = 40 };
        try radio.cca();
        fake.run_for(4000);
        try std.testing.expectEqual(1, count_frames(radio));
        try std.testing.expectEqual(null, fake_channel());
        try fake.check();
    }
}

test "CSMA busy excludes the overlapping frame before and after withdrawal" {
    const Arm = enum { live, keep, close, idle_off, discard, idle_only };
    for (std.enums.values(Arm)) |arm| for ([_]bool{ false, true }) |after_terminal| {
        errdefer std.debug.print("{t} after terminal {}\n", .{ arm, after_terminal });
        var driver: Driver = undefined;
        const radio = try start(&driver);
        if (arm != .idle_only) try radio.receive(11);
        if (arm == .idle_off or arm == .idle_only or arm == .discard) try radio.set_rx_on_when_idle(true);
        fake.run_for(300);
        fake.controls.cca_us = 900;
        try radio.transmit(&.{ .channel = 11, .bytes = own, .max_csma_backoffs = 0 });
        const sync = fake.now() + 300;
        fake.hear(.{ .channel = 11, .bytes = to_us, .sfd_end = sync });
        fake.run_until(sync + if (after_terminal) @as(u64, 700) else 100);
        try std.testing.expectEqual(after_terminal, driver.op == .none);
        switch (arm) {
            .live => {},
            .keep, .close => try Driver.sleep_after_receive(radio.ptr, arm == .close),
            .idle_off, .idle_only => try radio.set_rx_on_when_idle(false),
            .discard => _ = try Driver.recover_fault_receive(radio.ptr, false),
        }
        fake.run_until(sync + 800);
        try std.testing.expectEqual(Interface.TxStatus.channel_access_failure, radio.poll().?.tx_done.status);
        if (arm != .live) try Driver.receive_after_exchange(radio.ptr, 11);
        fake.run_for(2000);
        try std.testing.expect(radio.poll().?.rx.ack_sent);
        try std.testing.expectEqual(11, fake_channel());
        fake.hear(.{ .channel = 11, .bytes = to_all, .sfd_end = fake.now() + 500 });
        fake.run_for(2000);
        try std.testing.expectEqual(1, count_frames(radio));
        try std.testing.expectEqual(null, fake_channel());
        try fake.check();
    };
}

test "a deferred close or retune keeps the timed commitment armed" {
    const Deferred = enum { none, sleep, idle_off, retune };
    const long_frame = to_us ++ @as([78]u8, @splat(1));
    for (std.enums.values(Deferred)) |change| for ([_]bool{ false, true }) |before| {
        errdefer std.debug.print("{t} before admission {}\n", .{ change, before });
        var driver: Driver = undefined;
        const radio = try start(&driver);
        try radio.receive(11);
        if (change == .idle_off) try radio.set_rx_on_when_idle(true);
        fake.hear(.{ .channel = 11, .bytes = long_frame, .sfd_end = fake.now() + 500 });
        fake.run_for(1000);
        const request: Interface.TxRequest = .{ .bytes = own, .channel = 12, .csma_ca = false, .max_frame_retries = 0, .tx_at_us = radio.now_us() + 2400 };
        if (!before) try radio.transmit(&request);
        switch (change) {
            .none => {},
            .sleep => try Driver.sleep_after_receive(radio.ptr, false),
            .idle_off => try radio.set_rx_on_when_idle(false),
            .retune => if (before) try Driver.receive_after_exchange(radio.ptr, 13) else try std.testing.expectError(error.Busy, Driver.receive_after_exchange(radio.ptr, 13)),
        }
        if (before) try radio.transmit(&request);
        fake.run_for(8000);
        var sent = false;
        while (radio.poll()) |event| if (event == .tx_done) {
            try std.testing.expectEqual(Interface.TxStatus.sent, event.tx_done.status);
            sent = true;
        };
        try std.testing.expect(sent);
        try fake.check();
    };
}

test "window ends and transmit terminals bound late delivery independently of the arm" {
    const End = enum { expiry, close, receive, exchange, sleep, disable, scan, cca, miss_with_rx, csma, scheduled, scheduled_cca, acked, no_ack, retry, busy, refused, abort, failed, fault };
    const Arm = enum { live, keep, close, idle_off, discard, idle_only };
    for (std.enums.values(End)) |how| for (std.enums.values(Arm)) |arm| for ([_]i64{ -1, 0, 1 }) |delta| {
        errdefer std.debug.print("{t} {t} SFD {d}\n", .{ how, arm, delta });
        var driver: Driver = undefined;
        const radio = try start(&driver);
        try radio.transmit(&.{ .channel = 20, .bytes = poll_frame });
        try acknowledge(radio, true);
        const expiry = driver.want.response_until.?;
        const entry = fake.now() + fake.clock_offset + 2;
        switch (how) {
            .expiry => run_to(radio, expiry + 100),
            .close => try Driver.sleep_after_receive(radio.ptr, true),
            .receive => try radio.receive(11),
            .exchange => try Driver.receive_after_exchange(radio.ptr, 11),
            .sleep => try radio.sleep(),
            .disable => {
                try radio.disable();
                try radio.enable();
            },
            .scan => try radio.energy_scan(11, 500),
            .cca => try radio.cca(),
            .fault => {
                try fail_timer(radio);
                try radio.enable();
            },
            else => {
                const timed = how == .scheduled or how == .scheduled_cca or how == .refused;
                if (how == .refused) fake.controls.refuse = .start_scheduled_tx;
                try radio.transmit(&.{
                    .channel = 11,
                    .bytes = if (how == .acked or how == .no_ack or how == .retry) asking else own,
                    .csma_ca = how == .csma or how == .scheduled_cca or how == .busy or how == .abort or how == .failed,
                    .max_frame_retries = if (how == .retry) 1 else 0,
                    .receive_after = how == .miss_with_rx or how == .refused,
                    .tx_at_us = if (timed) radio.now_us() + 5000 else if (how == .miss_with_rx) radio.now_us() else null,
                });
                if (how == .failed) fake.deliver(.{ .tx_underflow = true }, null);
                if (how == .busy) fake.deliver(.{ .tx_channel_busy = true }, null);
                if (how == .abort) try radio.sleep();
                if (how == .acked) try acknowledge(radio, false);
            },
        }
        fake.run_for(10000);
        try std.testing.expectEqual(null, driver.want.response_until);
        const bound = driver.want.counts_from;
        switch (how) {
            .expiry => try std.testing.expectEqual(expiry, bound),
            .close, .receive, .exchange, .sleep, .disable, .scan, .cca => try std.testing.expectEqual(entry, bound),
            .fault => try std.testing.expect(bound >= entry and bound < expiry),
            else => try std.testing.expectEqual(driver.entered, bound),
        }
        while (radio.poll()) |event| try std.testing.expect(event != .fault);
        // Inject a late packet against each form of an older request. Some
        // endings (disable, sleep) would otherwise erase that request entirely.
        try radio.receive(11);
        try radio.set_rx_on_when_idle(arm == .idle_only or arm == .idle_off or arm == .discard);
        driver.want.explicit_from = if (arm == .idle_only) null else entry - 100;
        fake.run_for(300);
        fake.slip_in(&.{ .channel = 11, .bytes = to_all, .sfd_end = fake.now() });
        fake.run_for(50);
        switch (arm) {
            .live => {},
            .keep, .close => try Driver.sleep_after_receive(radio.ptr, arm == .close),
            .idle_only, .idle_off => try radio.set_rx_on_when_idle(false),
            .discard => _ = try Driver.recover_fault_receive(radio.ptr, false),
        }
        if (arm != .live) try Driver.receive_after_exchange(radio.ptr, 11);
        fake.deliver(.{ .rx_packet_received = true }, .{ .channel = 11, .bytes = to_all, .sfd_end = @intCast(@as(i64, @intCast(bound - fake.clock_offset)) + delta) });
        try std.testing.expect(radio.poll().? == .rx);
        try std.testing.expectEqual(if (arm != .live or delta < 0) @as(?u8, 11) else null, fake_channel());
        try fake.check();
    };
}

test "Receive after withdrawal waits for a frame that starts with the new request" {
    const End = enum { lost_then_late_sync, packet, ack, ack_abort, ack_blocked, ack_underflow, filter, abort, fcs, overflow };
    const Withdrawal = enum { keep, close, idle_off, discard };
    for (std.enums.values(End)) |end| for (std.enums.values(Withdrawal)) |how| {
        errdefer std.debug.print("{t} {t}\n", .{ end, how });
        var driver: Driver = undefined;
        const radio = try start(&driver);
        if (how == .idle_off or how == .discard) try radio.set_rx_on_when_idle(true) else try radio.receive(11);
        try radio.receive_at(11, radio.now_us() + 500, 5000);
        fake.run_for(800);
        const bytes = switch (end) {
            .lost_then_late_sync, .filter => to_other,
            .ack, .ack_abort, .ack_blocked, .ack_underflow => to_us,
            else => to_all,
        };
        const frame: fake.PeerFrame = .{ .channel = 11, .bytes = bytes, .sfd_end = fake.now(), .fcs_ok = end != .fcs };
        fake.slip_in(&frame);
        fake.run_for(100);
        switch (how) {
            .keep, .close => try Driver.sleep_after_receive(radio.ptr, how == .close),
            .idle_off => try radio.set_rx_on_when_idle(false),
            .discard => _ = try Driver.recover_fault_receive(radio.ptr, false),
        }
        if (end == .lost_then_late_sync) {
            // The old stage is still visible when Receive samples the clock.
            fake.controls.drop.rx_address_filtered = true;
            fake.run_for(500);
            fake.controls.late.rx_sync_detect = true;
            fake.controls.late_us = 300;
            fake.slip_in(&.{ .channel = 11, .bytes = to_all, .sfd_end = fake.now() });
            fake.run_for(100);
            try std.testing.expect(driver.staged.part == .arriving);
        }
        try Driver.receive_after_exchange(radio.ptr, 11);
        switch (end) {
            .ack_abort, .ack_blocked, .ack_underflow => {
                fake.run_until(frame.end() + 100);
                fake.deliver(.{
                    .txack_aborted = end == .ack_abort,
                    .txack_blocked = end == .ack_blocked,
                    .txack_underflow = end == .ack_underflow,
                }, null);
            },
            .abort => fake.deliver(.{ .rx_packet_aborted = true }, null),
            .overflow => fake.deliver(.{ .rx_fifo_overflow = true }, null),
            else => {},
        }
        fake.run_for(6000);
        const good = switch (end) {
            .abort, .filter, .overflow, .fcs => false,
            else => true,
        };
        var delivered: usize = 0;
        while (radio.poll()) |event| {
            try std.testing.expect(event != .fault);
            if (event == .rx) delivered += 1;
        }
        try std.testing.expectEqual(@as(usize, @intFromBool(good)), delivered);
        try std.testing.expectEqual(11, fake_channel());
        fake.hear(.{ .channel = 11, .bytes = to_all, .sfd_end = fake.now() + 500 });
        fake.run_for(2000);
        try std.testing.expectEqual(1, count_frames(radio));
        try std.testing.expectEqual(null, fake_channel());
        try fake.check();
    };
}

test "a fault while stopping saves a Receive behind a response as owed" {
    const Stop = enum { sleep, disable, deinit };
    for ([_]bool{ true, false }) |pause| for (std.enums.values(Stop)) |how| {
        if (pause and how == .sleep) continue;
        errdefer std.debug.print("{t}\n", .{how});
        var driver: Driver = undefined;
        const radio = try start(&driver);
        try radio.transmit(&.{ .bytes = poll_frame, .channel = 20 });
        try acknowledge(radio, true);
        try radio.receive(20);
        try std.testing.expect(driver.want.promise == .behind_window);
        if (pause) {
            fake.controls.refuse = .pause_rx_auto_ack;
        } else {
            fake.slip_in(&.{ .channel = 20, .bytes = to_all, .sfd_end = fake.now() });
            fake.run_for(100);
            fake.controls.drop.rx_packet_aborted = true;
        }
        switch (how) {
            .sleep => try std.testing.expectError(error.InvalidState, radio.sleep()),
            .disable => try radio.disable(),
            .deinit => try std.testing.expectError(error.Busy, driver.deinit()),
        }
        var fault = false;
        while (radio.poll()) |event| if (event == .fault) {
            fault = true;
        };
        try std.testing.expect(fault);
        try radio.enable();
        try std.testing.expectEqual(20, try Driver.recover_fault_receive(radio.ptr, true));
        try std.testing.expect(driver.want.promise == .owed);
        try radio.transmit(&.{ .bytes = own, .channel = 11, .receive_after = true });
        fake.run_for(10000);
        try std.testing.expectEqual(20, fake_channel());
        try fake.check();
    };
}
