//! The simulated RAIL against what was measured on the chip, and its controls.
const std = @import("std");
const rail = @import("rail_calls.zig");
const fake = @import("ieee802154_fake_rail.zig");

const calls = fake.calls;
const Events = rail.Events;
const expect = std.testing.expect;
const equal = std.testing.expectEqual;

const Call = struct { at: u64, events: Events };
var seen: [32]Call = undefined;
var seen_len: usize = 0;
var on_events: ?*const fn (Events) void = null;
var on_expiry: ?*const fn () void = null;
var asserted_at: ?u64 = null;
var expired_at: [4]u64 = undefined;
var expired_len: usize = 0;
var pending_at_expiry = false;
var refused: ?rail.Status = null;

fn note_events(events: Events) void {
    seen[seen_len] = .{ .at = fake.now(), .events = events };
    seen_len += 1;
    if (on_events) |act| act(events);
}

fn note_assertion(_: u32) void {
    asserted_at = fake.now();
}

fn note_expiry() void {
    expired_at[expired_len] = fake.now();
    expired_len += 1;
    pending_at_expiry = calls.interrupt_pending();
    if (on_expiry) |act| act();
}

fn expire_again() void {
    if (expired_len < 2) _ = calls.set_timer(20, .delay, note_expiry);
}

/// The driver's half of the protocol options: addresses set, everything accepted that can be.
fn start(channel: ?u8) !void {
    fake.reset();
    seen_len = 0;
    on_events = null;
    on_expiry = null;
    asserted_at = null;
    expired_len = 0;
    refused = null;
    calls.mask();
    defer calls.unmask();
    try equal(.ok, calls.start_library(.{ .events = note_events, .assertion = note_assertion }));
    try equal(.ok, calls.start_protocol());
    try equal(.ok, calls.set_pan_id(0x1234, 0));
    try equal(.ok, calls.set_short_address(1, 0));
    try equal(.ok, calls.set_extended_address(&@splat(7), 0));
    try equal(.ok, calls.set_accept_no_destination(true));
    if (channel) |number| {
        try equal(.ok, calls.start_rx(number));
        fake.run_for(200);
    }
}

fn Args(comptime Pointer: type) type {
    return std.meta.ArgsTuple(@typeInfo(Pointer).pointer.child);
}

fn Result(comptime Pointer: type) type {
    return @typeInfo(@typeInfo(Pointer).pointer.child).@"fn".return_type.?;
}

fn masked(call: anytype, args: Args(@TypeOf(call))) Result(@TypeOf(call)) {
    calls.mask();
    defer calls.unmask();
    return @call(.auto, call, args);
}

/// When the callback first had the event, from `origin`.
fn when(event: Events, origin: u64) ?u64 {
    for (seen[0..seen_len]) |call| if (call.events.has_any(event)) return call.at - origin;
    return null;
}

fn count(event: Events) usize {
    var total: usize = 0;
    for (seen[0..seen_len]) |call| total += @intFromBool(call.events.has_any(event));
    return total;
}

fn all_events() Events {
    var set: Events = .{};
    for (seen[0..seen_len]) |call| set = set.with(call.events);
    return set;
}

fn near(wanted: u64, found: ?u64, tolerance: u64) !void {
    const value = found orelse return error.Missing;
    if (value + tolerance < wanted or value > wanted + tolerance) {
        std.debug.print("expected {d}, found {d}\n", .{ wanted, value });
        return error.WrongTime;
    }
}

const request: Events = .{ .data_request_command = true };
const passed: Events = .{ .rx_filter_passed = true };
const received: Events = .{ .rx_packet_received = true };
const ack_sent: Events = .{ .txack_packet_sent = true };
const ack_events: Events = .{ .txack_packet_sent = true, .txack_aborted = true, .txack_blocked = true, .txack_underflow = true };
const tx_done: Events = .{ .tx_packet_sent = true, .tx_aborted = true, .tx_blocked = true, .tx_underflow = true };

const data: []const u8 = &.{ 0x61, 0x98, 9, 0x34, 0x12, 1, 0, 2, 0 };
const quiet_data: []const u8 = [_]u8{0x41} ++ data[1..];
const poll: []const u8 = [_]u8{0x63} ++ data[1..] ++ [_]u8{4};
const long_data: []const u8 = data ++ @as([55]u8, @splat(0));

fn hear(bytes: []const u8) fake.PeerFrame {
    const frame: fake.PeerFrame = .{ .bytes = bytes, .channel = 11, .sfd_end = fake.now() + 400 };
    fake.hear(frame);
    return frame;
}

fn at(time: u64, call: anytype, args: Args(@TypeOf(call))) Result(@TypeOf(call)) {
    fake.run_until(time);
    return masked(call, args);
}

test "request event times for each class of frame" {
    const auxiliary = [_]u8{ 0x0d, 1, 0, 0, 0, 1 };
    const mic: [4]u8 = @splat(0);
    const extended_source = [_]u8{ 0x63, 0xd8, 9, 0x34, 0x12, 1, 0 } ++ @as([8]u8, @splat(3)) ++ [_]u8{4};
    const cases = [_]struct { bytes: []const u8, octets: u8, at: ?u64 }{
        .{ .bytes = long_data, .octets = 10, .at = 343 },
        .{ .bytes = quiet_data, .octets = 0, .at = null },
        .{ .bytes = poll, .octets = 11, .at = 368 },
        .{ .bytes = &[_]u8{0x23} ++ data[1..7] ++ [_]u8{ 0x78, 0x56, 2, 0, 4 }, .octets = 13, .at = 432 },
        .{ .bytes = &extended_source, .octets = 17, .at = 560 },
        .{ .bytes = &[_]u8{ 0x69, 0xa8 } ++ data[2..] ++ auxiliary ++ mic, .octets = 16, .at = 528 },
        .{ .bytes = &[_]u8{0x6b} ++ data[1..] ++ auxiliary ++ [_]u8{4} ++ mic, .octets = 17, .at = 560 },
        .{ .bytes = &[_]u8{ 0x6b, 0xd8 } ++ extended_source[2..15] ++ auxiliary ++ [_]u8{4} ++ mic, .octets = 23, .at = 752 },
        .{ .bytes = &.{ 0x21, 0x80, 9, 0x34, 0x12, 2, 0, 0, 0, 0 }, .octets = 8, .at = 297 },
    };
    const Request = struct {
        var octets: u8 = undefined;
        fn act(events: Events) void {
            if (!events.has_any(request)) return;
            var bytes: [128]u8 = undefined;
            octets = calls.incoming(&bytes).?;
        }
    };
    for (cases) |case| {
        try start(11);
        Request.octets = 0;
        on_events = Request.act;
        const frame = hear(case.bytes);
        fake.run_until(frame.end() + 100);
        try near(10, when(.{ .rx_sync_detect = true }, frame.sfd_end), 2);
        try near(280, when(passed, frame.sfd_end), 2);
        if (case.at) |time| try near(time, when(request, frame.sfd_end), 2) else try equal(null, when(request, 0));
        try equal(case.octets, Request.octets);
        try near(29, when(received, frame.end()), 2);
        try fake.check();
    }
}

test "frames that RAIL drops" {
    try start(11);
    var frame = hear([_]u8{ 0x61, 0x98, 9, 0x34, 0x12, 5, 0 } ++ data[7..]);
    fake.run_until(frame.end() + 500);
    try near(296, when(.{ .rx_address_filtered = true }, frame.sfd_end), 2);
    frame = .{ .bytes = data, .channel = 11, .sfd_end = fake.now() + 400, .fcs_ok = false };
    fake.hear(frame);
    fake.run_until(frame.end() + 500);
    try near(29, when(.{ .rx_frame_error = true }, frame.end()), 2);
    frame = hear(&.{ 0x20, 0x80, 9, 0x34, 0x12, 2, 0, 0, 0 });
    fake.run_until(frame.end() + 500);
    try near(130, when(.{ .rx_packet_aborted = true }, frame.sfd_end), 2);
    try equal(0, count(received));
    try equal(0, fake.air().len);
    // Another channel.
    seen_len = 0;
    fake.hear(.{ .bytes = data, .channel = 12, .sfd_end = fake.now() + 400 });
    fake.run_for(1_000);
    try equal(0, seen_len);
    try fake.check();
}

test "a legacy ACK follows the frame, with Pending from the request event" {
    const Request = struct {
        var toggle = false;
        fn act(events: Events) void {
            if (toggle and events.has_any(request)) refused = calls.toggle_frame_pending();
        }
    };
    for ([_]bool{ false, true }) |pending| {
        try start(11);
        Request.toggle = pending;
        on_events = Request.act;
        const frame = hear(poll);
        fake.run_until(frame.end() + 1_000);
        const ack = fake.last(.ack, 0).?;
        try equal(frame.end() + 190, ack.start);
        try equal(ack.start + 192 + 5 * 32, ack.end.?);
        try std.testing.expectEqualSlices(u8, &.{ if (pending) 0x12 else 2, 0, 9 }, ack.bytes());
        try expect(when(ack_sent, 0) != null);
        try fake.check();
    }
}

test "a cancel or a pause before the end sends no ACK and raises no ACK event" {
    const Cancel = struct {
        var event: Events = undefined;
        fn act(events: Events) void {
            if (events.has_any(event)) refused = calls.cancel_auto_ack();
        }
    };
    for ([_]Events{ passed, request }) |event| {
        try start(11);
        Cancel.event = event;
        on_events = Cancel.act;
        const frame = hear(poll);
        fake.run_until(frame.end() + 1_000);
        try equal(.ok, refused.?);
        try equal(0, fake.air().len);
        try expect(!all_events().has_any(ack_events));
        try equal(1, count(received));
    }
    try start(11);
    const frame = hear(long_data);
    try equal(.ok, at(frame.end() - 40, calls.pause_rx_auto_ack, .{true}));
    fake.run_until(frame.end() + 1_000);
    try equal(0, fake.air().len);
    try expect(!all_events().has_any(ack_events));
    try fake.check();
}

test "a cancel before the filter event is refused and changes nothing" {
    for ([_][]const u8{ long_data, &.{ 0x61, 0x9c, 9, 0x34, 0x12, 7, 7, 7, 7, 7, 7, 7, 7, 2, 0, 1, 2, 3 } }) |bytes| {
        try start(11);
        const frame = hear(bytes);
        fake.run_until(frame.sfd_end + 1);
        while (count(passed) == 0) {
            const before = seen_len;
            const status = masked(calls.cancel_auto_ack, .{});
            const state = masked(calls.radio_state, .{});
            try expect(state.receive and state.active);
            // RAIL has judged it when it raises the event, a little before the callback.
            if (status == .ok) break;
            try equal(.invalid_state, status);
            if (seen_len == before) fake.run_for(5);
        }
        try near(if (bytes.len == long_data.len) 280 else 470, fake.now() - frame.sfd_end, 20);
        fake.run_until(frame.end() + 1_000);
        try equal(1, count(received));
        try fake.check();
    }
}

test "a cancel after the frame, until the radio has decided to send the ACK" {
    for ([_]struct { after: u64, in_turnaround: bool, cancelled: bool }{
        .{ .after = 5, .in_turnaround = true, .cancelled = true },
        .{ .after = 180, .in_turnaround = true, .cancelled = true },
        .{ .after = 200, .in_turnaround = true, .cancelled = false },
        .{ .after = 5, .in_turnaround = false, .cancelled = false },
        .{ .after = 180, .in_turnaround = false, .cancelled = false },
    }) |case| {
        try start(11);
        try load(10);
        fake.controls.cancel_in_turnaround = case.in_turnaround;
        const frame = hear(long_data);
        try equal(.ok, at(frame.end() - 100, calls.idle, .{ .idle, false }));
        const status: rail.Status = if (case.cancelled) .ok else .invalid_state;
        try equal(status, at(frame.end() + case.after, calls.cancel_auto_ack, .{}));
        // The radio is free at once, and nothing follows but the end of the frame.
        try equal(!case.cancelled, masked(calls.radio_state, .{}).active);
        const wanted = fake.rail_time(fake.now() + 200);
        try equal(.ok, masked(calls.start_scheduled_tx, .{ 11, .{}, wanted, .abort }));
        fake.run_until(frame.end() + 2_000);
        try equal(1, count(received));
        try equal(case.cancelled, fake.last(.ack, 0) == null);
        try equal(!case.cancelled, all_events().has_any(ack_events));
        if (fake.last(.ack, 0)) |ack| try expect(ack.whole());
        if (case.cancelled) try equal(wanted, fake.rail_time(fake.last(.frame, 0).?.start));
        try equal(case.cancelled, count(.{ .tx_packet_sent = true }) == 1);
        // Without a frame it succeeds only while the radio looks for one.
        try equal(.ok, masked(calls.idle, .{ .idle, false }));
        try equal(.invalid_state, masked(calls.cancel_auto_ack, .{}));
        try equal(.ok, masked(calls.start_rx, .{11}));
        try equal(.ok, masked(calls.cancel_auto_ack, .{}));
        try fake.check();
    }
}

test "an enhanced ACK is written before its slot or not sent" {
    const Write = struct {
        var delay: u64 = undefined;
        fn act(events: Events) void {
            if (!events.has_any(request)) return;
            fake.run_for(delay);
            refused = calls.write_enhanced_ack(&.{ 2, 0x20, 9, 0xaa });
        }
    };
    const enhanced = [_]u8{ 0x61, 0xa8 } ++ data[2..];
    for ([_]struct { delay: u64, sent: bool }{ .{ .delay = 60, .sent = true }, .{ .delay = 400, .sent = false } }) |case| {
        try start(11);
        Write.delay = case.delay;
        on_events = Write.act;
        const frame = hear(enhanced);
        fake.run_until(frame.end() + 1_000);
        try equal(if (case.sent) rail.Status.ok else .invalid_state, refused.?);
        try equal(case.sent, when(ack_sent, 0) != null);
        try equal(!case.sent, when(.{ .txack_underflow = true }, 0) != null);
        if (case.sent) try std.testing.expectEqualSlices(u8, &.{ 2, 0x20, 9, 0xaa }, fake.last(.ack, 0).?.bytes());
        try fake.check();
    }
}

test "idle lets the frame in progress finish and admits no other" {
    for ([_]u64{ 1, 1_000, 2_000, 2_200, 2_400 }) |offset| {
        try start(11);
        const frame = hear(long_data);
        const before = frame.sfd_end + offset;
        try equal(.ok, at(before, calls.idle, .{ .idle, false }));
        try expect(fake.now() - before <= 12 + 5);
        fake.run_until(frame.end() + 1_000);
        try equal(1, count(received));
        try expect(when(ack_sent, 0) != null);
        try expect(!masked(calls.radio_state, .{}).receive);
        seen_len = 0;
        const next = hear(data);
        fake.run_until(next.end() + 1_000);
        try equal(0, seen_len);
    }
    // An SFD that has not ended is lost without an event.
    try start(11);
    const frame = hear(long_data);
    try equal(.ok, at(frame.sfd_end - 1 - 12, calls.idle, .{ .idle, false }));
    fake.run_until(frame.end() + 1_000);
    try equal(0, seen_len);
    try fake.check();
}

test "receive on the same channel is harmless, on another it aborts" {
    for ([_]u8{ 11, 12 }) |channel| for ([_]bool{ false, true }) |acking| {
        try start(11);
        const frame = hear(long_data);
        try equal(.ok, at(if (acking) frame.end() + 250 else frame.sfd_end + 1_000, calls.start_rx, .{channel}));
        fake.run_until(frame.end() + 1_000);
        const ended: Events = if (acking) .{ .txack_aborted = true } else .{ .rx_packet_aborted = true };
        try equal(channel == 12, when(ended, 0) != null);
        try equal(channel == 11, when(ack_sent, 0) != null);
        if (acking) try equal(channel == 12, fake.air()[0].cut);
        try fake.check();
    };
}

test "after a change of channel the receiver warms up for 100 us" {
    for ([_]struct { sfd: u64, heard: bool }{ .{ .sfd = 255, .heard = false }, .{ .sfd = 260, .heard = true } }) |case| {
        try start(11);
        const frame: fake.PeerFrame = .{ .bytes = data, .channel = 12, .sfd_end = fake.now() + case.sfd };
        fake.hear(frame);
        try equal(.ok, masked(calls.start_rx, .{12}));
        fake.run_until(frame.end() + 100);
        try equal(case.heard, count(received) == 1);
    }
}

test "an address counts from when the destination passes" {
    for ([_]struct { at: u64, heard: bool }{ .{ .at = 100, .heard = false }, .{ .at = 300, .heard = true } }) |case| {
        try start(11);
        const frame = hear(long_data);
        try equal(.ok, at(frame.sfd_end + case.at, calls.set_pan_id, .{ 0x4321, 0 }));
        fake.run_until(frame.end() + 1_000);
        try equal(case.heard, when(ack_sent, 0) != null);
        try equal(case.heard, count(received) == 1);
    }
}

fn load(len: u8) !void {
    calls.tx_fifo[0] = len + 2;
    for (calls.tx_fifo[1..][0..len], 0..) |*octet, index| octet.* = @truncate(index);
    try equal(.ok, masked(calls.set_tx_fifo, .{len + 1}));
}

test "a transmit after a clear channel, and when the FIFO is read" {
    const Clear = struct {
        var rewrite_at: u64 = undefined;
        var clear: u64 = undefined;
        var taken: [5]u8 = undefined;
        fn act(events: Events) void {
            if (!events.has_any(.{ .tx_channel_clear = true })) return;
            clear = fake.now() - 10;
            for (&taken, [_]u64{ 100, 130, 255, 265, 300 }) |*value, time| {
                fake.run_until(clear + time);
                value.* = calls.tx_fifo_space() - (rail.tx_fifo_len - 31);
            }
            fake.run_until(clear + rewrite_at);
            // The tenth octet of the MAC frame.
            calls.tx_fifo[11] = 0xee;
        }
    };
    for ([_]struct { at: u64, whole: bool }{ .{ .at = 515, .whole = true }, .{ .at = 528, .whole = false } }) |case| {
        try start(11);
        try load(30);
        Clear.rewrite_at = case.at;
        on_events = Clear.act;
        const before = fake.now();
        try equal(.ok, masked(calls.start_csma_tx, .{ 11, .{}, .{} }));
        fake.run_for(3_000);
        const frame = fake.last(.frame, 0).?;
        try near(330, Clear.clear - before, 5);
        try equal(121, frame.start - Clear.clear);
        try equal(frame.start + 192 + 32 * 32, frame.end.?);
        try equal(case.whole, frame.bytes()[10] == 0xee);
        try std.testing.expectEqualSlices(u8, &.{ 0, 2, 2, 3, 4 }, &Clear.taken);
        try equal(1, count(.{ .tx_packet_sent = true }));
        const start_time = masked(calls.tx_preamble_start, .{});
        try equal(fake.rail_time(frame.start), start_time.time);
        try fake.check();
    }
}

test "too few octets end a frame after its start" {
    try start(11);
    try load(30);
    try equal(.ok, masked(calls.set_tx_fifo, .{1}));
    try equal(.ok, masked(calls.start_csma_tx, .{ 11, .{}, .{} }));
    fake.run_for(3_000);
    try expect(when(.{ .tx_started = true }, 0).? <= when(.{ .tx_underflow = true }, 0).?);
    try expect(fake.air()[0].cut);
}

test "a CCA during a frame or its ACK leaves both whole" {
    for ([_]bool{ false, true }) |acking| {
        try start(11);
        try load(10);
        const frame = hear(long_data);
        try equal(.ok, at(if (acking) frame.end() + 200 else frame.sfd_end + 500, calls.start_csma_tx, .{ 11, .{}, .{ .tries = 1 } }));
        fake.run_until(frame.end() + 5_000);
        try expect(when(ack_sent, 0) != null);
        try expect(fake.last(.ack, 0).?.whole());
        try equal(!acking, when(.{ .tx_channel_busy = true }, 0) != null);
        try fake.check();
    }
}

test "scheduled transmits: least lead, and a frame that has begun" {
    try start(null);
    try load(10);
    calls.mask();
    try equal(.invalid_parameter, calls.start_scheduled_tx(11, .{}, calls.get_time() + 100, .abort));
    try equal(.ok, calls.start_scheduled_tx(11, .{}, calls.get_time() + 151, .abort));
    calls.unmask();
    fake.run_for(2_000);
    try equal(1, count(.{ .tx_packet_sent = true }));

    for ([_]rail.DuringRx{ .postpone, .abort }) |during_rx| {
        try start(11);
        try load(10);
        try equal(.ok, masked(calls.start_csma_tx, .{ 11, .{ .cca_only = true }, .{ .min_exponent = 0, .max_exponent = 0, .tries = 1 } }));
        fake.run_for(400);
        try near(340, when(.{ .tx_channel_clear = true }, seen[0].at - 340), 5);
        const frame = hear(long_data);
        fake.run_until(frame.sfd_end + 50);
        const wanted = fake.rail_time(frame.sfd_end + 500);
        try equal(.ok, masked(calls.start_scheduled_tx, .{ 11, .{}, wanted, during_rx }));
        fake.run_until(frame.end() + 5_000);
        try equal(during_rx == .abort, count(.{ .tx_blocked = true }) == 1);
        if (during_rx == .postpone) try expect(fake.last(.frame, 0).?.start > frame.end() + 400);
        try expect(when(ack_sent, 0) != null);
        try fake.check();
    }
}

test "a stop before the CCA's result gives one blocked event, after it nothing" {
    try start(11);
    try load(10);
    try equal(.ok, masked(calls.start_csma_tx, .{ 11, .{ .cca_only = true }, .{} }));
    fake.run_for(100);
    try equal(.ok, masked(calls.stop_tx, .{}));
    fake.run_for(1_000);
    try equal(1, seen_len);
    try expect(seen[0].events.tx_blocked);
    try equal(.ok, masked(calls.start_csma_tx, .{ 11, .{ .cca_only = true }, .{} }));
    fake.run_for(1_000);
    try equal(.invalid_state, masked(calls.stop_tx, .{}));
    try equal(2, seen_len);
}

test "an abort is bounded and completes everything once" {
    var offset: u64 = 0;
    while (offset < 3_000) : (offset += 7) {
        try start(11);
        try load(20);
        try equal(.ok, masked(calls.start_csma_tx, .{ 11, .{ .wait_for_ack = true }, .{} }));
        fake.run_for(offset);
        const before = fake.now();
        try equal(.ok, masked(calls.idle, .{ .abort, true }));
        try expect(fake.now() - before <= 211);
        fake.run_for(2_000);
        const timed_out = count(.{ .rx_ack_timeout = true }) == 1;
        try equal(1, count(tx_done));
        const set = all_events();
        if (set.tx_aborted) try expect(set.tx_started and fake.air()[0].cut);
        if (set.tx_blocked) try equal(0, fake.air().len);
        // A stop in the ACK wait raises no timeout.
        try equal(false, timed_out and set.tx_aborted);
        try fake.check();
    }
    // A reception ends at once, unless it is nearly over. Then its ACK is cut.
    for ([_]struct { left: u64, received: bool }{ .{ .left = 100, .received = false }, .{ .left = 30, .received = true } }) |case| {
        try start(11);
        const frame = hear(long_data);
        try equal(.ok, at(frame.end() - case.left, calls.idle, .{ .abort, true }));
        fake.run_until(frame.end() + 1_000);
        try equal(case.received, count(received) == 1);
        try equal(case.received, count(.{ .txack_aborted = true }) == 1);
        try equal(!case.received, count(.{ .rx_packet_aborted = true }) == 1);
        try equal(0, fake.air().len);
    }
    try start(11);
    const frame = hear(long_data);
    try equal(.ok, at(frame.end() + 300, calls.idle, .{ .abort, true }));
    fake.run_for(100);
    try expect(fake.air()[0].cut);
    try expect(when(.{ .txack_aborted = true }, 0) != null);
}

test "without a start the preamble time is that of the frame before" {
    try start(11);
    try load(10);
    try equal(.ok, masked(calls.start_csma_tx, .{ 11, .{}, .{} }));
    fake.run_for(2_000);
    const first = masked(calls.tx_preamble_start, .{});
    try equal(.ok, masked(calls.start_csma_tx, .{ 11, .{}, .{} }));
    fake.run_for(100);
    try equal(.ok, masked(calls.idle, .{ .abort, true }));
    try equal(first, masked(calls.tx_preamble_start, .{}));

    // Events from the preceding frame cannot start a frame still in backoff.
    fake.controls.cca_us = 2_000;
    try equal(.ok, masked(calls.start_csma_tx, .{ 11, .{}, .{} }));
    fake.deliver(.{ .tx_started = true }, null);
    try equal(first, masked(calls.tx_preamble_start, .{}));
    fake.deliver(.{ .tx_packet_sent = true }, null);
    try equal(first, masked(calls.tx_preamble_start, .{}));
}

test "force shutdown deletes latched events" {
    for ([_]rail.IdleMode{ .abort, .force_shutdown_clear_flags }) |mode| {
        try start(11);
        const frame = hear(quiet_data);
        fake.run_until(frame.end() - 100);
        seen_len = 0;
        calls.mask();
        fake.run_until(frame.end() + 50);
        try equal(.ok, calls.idle(mode, true));
        calls.unmask();
        fake.run_for(100);
        try equal(mode == .abort, count(received) == 1);
        // It loses the packets that RAIL holds, too.
        var bytes: [127]u8 = undefined;
        try equal(mode == .abort, masked(calls.take_packet, .{&bytes}) != null);
    }
}

test "a stop of the transmit ends an ACK on the air" {
    try start(11);
    const frame = hear(data);
    try equal(.ok, at(frame.end() + 300, calls.stop_tx, .{}));
    fake.run_for(1_000);
    try expect(fake.last(.ack, 0).?.cut);
    try equal(1, count(.{ .txack_aborted = true }));
    try equal(0, count(ack_sent));
    try equal(.invalid_state, masked(calls.stop_tx, .{}));
    try fake.check();
}

test "an idle with a wait returns when the frame in progress has its ACK" {
    try start(11);
    const frame = hear(data);
    try equal(.ok, at(frame.sfd_end + 20, calls.idle, .{ .idle, true }));
    try expect(fake.last(.ack, 0).?.whole());
    try equal(null, fake.receiving_channel());
    try fake.check();
}

test "a scheduled transmit leaves a receiver that is closing off" {
    try start(11);
    try load(20);
    const frame = hear(long_data);
    try equal(.ok, at(frame.sfd_end + 20, calls.idle, .{ .idle, false }));
    // On another channel, which aborts the frame.
    try equal(.ok, masked(calls.start_scheduled_tx, .{ 12, .{}, fake.rail_time(fake.now() + 1_000), .abort }));
    fake.run_for(100);
    try equal(1, count(.{ .rx_packet_aborted = true }));
    try equal(null, fake.receiving_channel());
    try fake.check();
}

test "radio entropy fills the buffer, or a part of it and says so" {
    for ([_]usize{ 0, 1, 3, 4, 16 }) |len| for ([_]bool{ false, true }) |short| {
        if (len == 0 and short) continue;
        try start(null);
        fake.controls.no_entropy = short;
        var buffer: [17]u8 = @splat(0);
        try equal(!short, masked(calls.entropy, .{buffer[0..len]}));
        const filled = if (short) len / 2 else len;
        for (buffer, 0..) |octet, i| try equal(i < filled, octet != 0);
        try std.testing.expectEqualSlices(u8, fake.radio_entropy[0..@min(filled, 4)], buffer[0..@min(filled, 4)]);
        try fake.check();
    };
}

test "the ACK wait ends on an ACK, or 672 us after the frame" {
    for ([_]bool{ false, true }) |answered| {
        try start(11);
        try load(20);
        calls.tx_fifo[1] = 0x61;
        calls.tx_fifo[2] = 0x98;
        try equal(.ok, masked(calls.start_csma_tx, .{ 11, .{ .wait_for_ack = true }, .{} }));
        while (count(.{ .tx_packet_sent = true }) == 0) fake.run_for(1);
        const end = fake.air()[0].end.?;
        if (answered) fake.hear(.{ .bytes = &.{ 2, 0, 2 }, .channel = 11, .sfd_end = end + 192 + 160 });
        fake.run_until(end + 2_000);
        var bytes: [127]u8 = undefined;
        const packet = masked(calls.take_packet, .{&bytes});
        if (answered) {
            try expect(packet.?.is_ack);
            try equal(fake.rail_time(end + 192 + 160), packet.?.sync_end);
            try equal(null, when(.{ .rx_ack_timeout = true }, 0));
        } else {
            try equal(null, packet);
            try near(672 + 10, when(.{ .rx_ack_timeout = true }, end), 2);
        }
        try fake.check();
    }
}

test "the receiver is on after a transmit, and after an assessment as before it" {
    const Case = struct {
        options: rail.TxOptions = .{},
        scheduled: bool = false,
        busy: bool = false,
        stopped: bool = false,
        idled: bool = false,
        end: Events,
        /// If it was off before.
        on: bool,
    };
    for ([_]Case{
        .{ .end = .{ .tx_packet_sent = true }, .on = true },
        .{ .scheduled = true, .end = .{ .tx_packet_sent = true }, .on = true },
        .{ .idled = true, .end = .{ .tx_packet_sent = true }, .on = false },
        .{ .options = .{ .wait_for_ack = true }, .end = .{ .rx_ack_timeout = true }, .on = true },
        .{ .options = .{ .wait_for_ack = true }, .idled = true, .end = .{ .tx_packet_sent = true }, .on = false },
        .{ .busy = true, .end = .{ .tx_channel_busy = true }, .on = true },
        .{ .stopped = true, .end = .{ .tx_blocked = true }, .on = true },
        .{ .scheduled = true, .stopped = true, .end = .{ .tx_blocked = true }, .on = true },
        .{ .options = .{ .cca_only = true }, .end = .{ .tx_channel_clear = true }, .on = false },
        .{ .options = .{ .cca_only = true }, .busy = true, .end = .{ .tx_channel_busy = true }, .on = false },
    }, 0..) |case, index| for ([_]?u8{ null, 11 }) |before| {
        errdefer std.debug.print("case {}, {?}\n", .{ index, before });
        try start(before);
        try load(20);
        if (case.busy) fake.hear(.{ .bytes = quiet_data, .channel = 11, .sfd_end = fake.now() + 350 });
        const status = if (case.scheduled)
            masked(calls.start_scheduled_tx, .{ 11, case.options, fake.rail_time(fake.now() + 300), .abort })
        else
            masked(calls.start_csma_tx, .{ 11, case.options, .{ .tries = 1 } });
        try equal(.ok, status);
        if (case.stopped) try equal(.ok, masked(calls.stop_tx, .{}));
        if (case.idled) {
            while (fake.last(.frame, 0) == null) fake.run_for(10);
            try equal(.ok, masked(calls.idle, .{ .idle, false }));
        }
        while (count(case.end) == 0) fake.run_for(1);
        if (case.idled) try equal(null, fake.receiving_channel());
        fake.run_for(2_000);
        try equal(!case.idled and case.options.wait_for_ack, count(.{ .rx_ack_timeout = true }) == 1);
        const on = case.on or (before != null and !case.idled);
        try equal(if (on) 11 else @as(?u8, null), fake.receiving_channel());
        try fake.check();
    };
}

test "timer: a past time is refused, a latched expiry still comes" {
    try start(null);
    calls.mask();
    try equal(.invalid_parameter, calls.set_timer(calls.get_time() -% 1, .absolute, note_expiry));
    try equal(.ok, calls.set_timer(calls.get_time() +% 100, .absolute, note_expiry));
    fake.run_for(200);
    calls.cancel_timer();
    try equal(0, expired_len);
    calls.unmask();
    try equal(1, expired_len);
    try equal(.ok, masked(calls.set_timer, .{ 0, .delay, note_expiry }));
    try equal(2, expired_len);
    try fake.check();
}

test "a mask merges what is latched into one set" {
    try start(11);
    const frame = hear(quiet_data);
    calls.mask();
    fake.run_until(frame.end() + 100);
    try equal(0, seen_len);
    try expect(calls.interrupt_pending());
    calls.unmask();
    try equal(1, seen_len);
    try expect(seen[0].events.rx_sync_detect and seen[0].events.rx_packet_received);
    try fake.check();
}

test "controls drop an event, delay it, and choose the order against the timer" {
    for ([_]bool{ false, true }) |timer_first| {
        try start(11);
        fake.controls.drop = passed;
        const frame = hear(quiet_data);
        try equal(.ok, masked(calls.set_timer, .{ fake.rail_time(frame.end() + 10), .absolute, note_expiry }));
        fake.controls.hold = .{ .from = frame.end() - 50, .until = frame.end() + 500, .again = 2, .again_us = 300 };
        on_expiry = if (timer_first) expire_again else null;
        fake.controls.timer_first = timer_first;
        fake.run_until(frame.end() + 2_000);
        try equal(0, count(passed));
        try equal(frame.end() + 500, expired_at[0]);
        try equal(timer_first, pending_at_expiry);
        // Another hold follows each timer callback, up to `again` of them.
        try equal(@as(usize, if (timer_first) 2 else 1), expired_len);
        try near(if (timer_first) 1_100 else 500, when(received, frame.end()), 10);
        try fake.check();
    }
    try start(11);
    fake.controls.late = passed;
    fake.controls.late_us = 1_000;
    const frame = hear(quiet_data);
    fake.run_until(frame.end() + 2_000);
    try expect(when(passed, 0).? > when(received, 0).?);
}

test "another interrupt in front of a cancel or an abort, and around a clock reading" {
    for ([_]bool{ false, true }) |cancel| {
        try start(11);
        const frame = hear(long_data);
        fake.controls.preemption = .{ .at = if (cancel) .cancel else .abort, .us = 400 };
        fake.run_until(frame.end() - 150);
        if (cancel) {
            // The ACK has begun, and stays whole.
            try equal(.invalid_state, masked(calls.cancel_auto_ack, .{}));
        } else try equal(.ok, masked(calls.idle, .{ .abort, true }));
        fake.run_until(frame.end() + 1_000);
        try equal(1, count(received));
        try equal(cancel, fake.last(.ack, 0).?.whole());
        try fake.check();
    }
    // With the ACK cancelled first, the late abort finds nothing to cut.
    try start(11);
    const frame = hear(long_data);
    fake.controls.preemption = .{ .at = .abort, .us = 400 };
    fake.run_until(frame.end() - 150);
    calls.mask();
    try equal(.ok, calls.cancel_auto_ack());
    try equal(.ok, calls.idle(.abort, true));
    calls.unmask();
    fake.run_until(frame.end() + 1_000);
    try equal(1, count(received));
    try equal(0, fake.air().len);

    fake.controls.preemption = .{ .at = .clock, .us = 1_000 };
    calls.mask();
    defer calls.unmask();
    const before = fake.now();
    try equal(fake.rail_time(before + 1_001), calls.get_time());
    try equal(before + 2_001, fake.now());
    // Only as often as asked for.
    try equal(fake.rail_time(before + 2_002), calls.get_time());
}

test "another interrupt between a reading of the state and a start" {
    for ([_]bool{ false, true }) |transmits| {
        try start(11);
        const frame = hear(data);
        fake.run_until(frame.end() - 100);
        fake.controls.preemption = .{ .at = .state, .us = 200 };
        calls.mask();
        // What was read is out of date when it returns.
        const old = calls.radio_state();
        try expect(old.receive and old.active);
        const ack = calls.radio_state();
        try expect(ack.transmit and ack.active);
        const before = fake.now();
        fake.controls.preemption = .{ .at = .start, .us = 2_000 };
        try equal(.ok, if (transmits) calls.start_csma_tx(11, .{ .cca_only = true }, .{ .tries = 1 }) else calls.start_rx(11));
        try near(before + 2_000, fake.now(), 60);
        calls.unmask();
        try expect(fake.last(.ack, 0).?.whole());
        try fake.check();
    }
}

test "a stopped clock stops the timer and not the radio" {
    try start(11);
    try equal(.ok, masked(calls.set_timer, .{ 500, .delay, note_expiry }));
    fake.controls.clock_stopped = true;
    const before = masked(calls.get_time, .{});
    const frame = hear(data);
    fake.run_until(frame.end() + 1_000);
    try equal(before, masked(calls.get_time, .{}));
    try equal(0, expired_len);
    try expect(when(ack_sent, 0) != null);
}

test "another interrupt around a reading of the frame in progress" {
    const Read = struct {
        var taken: u64 = 0;
        var octets: ?u8 = null;

        fn read(events: Events) void {
            if (!events.has_any(passed)) return;
            var bytes: [1 + rail.max_psdu_len]u8 = undefined;
            const before = fake.now();
            octets = calls.incoming(&bytes);
            taken = fake.now() - before;
        }
    };
    var plain: u8 = 0;
    for ([_]bool{ false, true }) |held_up| {
        try start(11);
        on_events = Read.read;
        if (held_up) fake.controls.preemption = .{ .at = .incoming, .us = 320 };
        const frame = hear(long_data);
        fake.run_until(frame.end() + 1_000);
        if (held_up) {
            try equal(643, Read.taken);
            try equal(plain + 10, Read.octets.?);
        } else plain = Read.octets.?;
        try fake.check();
    }
}

test "a debugger stops the CPU and its time, and not the radio" {
    try start(11);
    try equal(.ok, masked(calls.set_timer, .{ 500, .delay, note_expiry }));
    const time = calls.time_us();
    const clock = masked(calls.get_time, .{});
    const frame = hear(data);
    const from = fake.now();
    fake.halt(100_000);
    try near(0, calls.time_us() - time, 5);
    try near(100_000, masked(calls.get_time, .{}) -% clock, 5);
    // The interrupts come when the CPU goes on.
    try equal(from + 100_000, expired_at[0]);
    try equal(from + 100_000, seen[0].at);
    try expect(fake.last(.ack, frame.end()) != null);
}

test "one AES block fails after some good ones" {
    try start(null);
    calls.aes.?.seed(1);
    fake.controls.failing_block = 1;
    var out: [16]u8 = undefined;
    const block = struct {
        fn run(output: *[16]u8) error{Timeout}!void {
            return masked(calls.aes.?.block, .{ &@as([16]u8, @splat(1)), output, &@as([16]u8, @splat(2)) });
        }
    }.run;
    try block(&out);
    const before = fake.now();
    try std.testing.expectError(error.Timeout, block(&out));
    try equal(before + 30, fake.now());
    try block(&out);
}

test "an assertion comes before the events that are latched" {
    try start(11);
    const frame = hear(data);
    fake.controls.hold = .{ .from = frame.end() - 10, .until = frame.end() + 600 };
    fake.controls.assert_at = frame.end() + 500;
    fake.run_until(frame.end() + 1_000);
    try equal(frame.end() + 600, asserted_at.?);
    try equal(frame.end() + 600, seen[seen_len - 1].at);
    try expect(seen[seen_len - 1].events.rx_packet_received);
    try fake.check();
    _ = masked(calls.get_time, .{});
    try std.testing.expectError(error.RuleBroken, fake.check());
}

test "broken rules fail the check" {
    const Break = struct {
        fn no_mask() void {
            _ = calls.get_time();
        }
        fn still_masked() void {
            calls.mask();
        }
        fn unmasked_twice() void {
            calls.unmask();
        }
        fn endless() void {
            calls.mask();
            defer calls.unmask();
            fake.controls.clock_stopped = true;
            const from = calls.get_time();
            while (calls.get_time() -% from < 200) {}
        }
        fn pending_outside_event() void {
            _ = masked(calls.toggle_frame_pending, .{});
        }
        fn started_while_receiving() void {
            _ = masked(calls.start_protocol, .{});
        }
        fn receive_during_transmit() void {
            _ = masked(calls.start_csma_tx, .{ 11, .{ .cca_only = true }, .{} });
            _ = masked(calls.start_rx, .{11});
        }
        fn read_outside_callback() void {
            var bytes: [128]u8 = undefined;
            _ = masked(calls.incoming, .{&bytes});
        }
    };
    for ([_]struct { act: *const fn () void, what: []const u8 }{
        .{ .act = Break.no_mask, .what = "RAIL was called without the mask" },
        .{ .act = Break.still_masked, .what = "the interrupts are still masked" },
        .{ .act = Break.unmasked_twice, .what = "the mask was left twice" },
        .{ .act = Break.endless, .what = "the driver holds the interrupts without end" },
        .{ .act = Break.pending_outside_event, .what = "Pending was changed outside the request event" },
        .{ .act = Break.started_while_receiving, .what = "the protocol was started while the radio was on" },
        .{ .act = Break.receive_during_transmit, .what = "reception was started during a transmit" },
        .{ .act = Break.read_outside_callback, .what = "the frame in progress was read outside a callback" },
    }) |case| {
        try start(11);
        try fake.check();
        case.act();
        try std.testing.expectError(error.RuleBroken, fake.check());
        try std.testing.expectEqualStrings(case.what, fake.violation().?);
    }
    fake.reset();
    _ = masked(calls.get_time, .{});
    try std.testing.expectError(error.RuleBroken, fake.check());
}
