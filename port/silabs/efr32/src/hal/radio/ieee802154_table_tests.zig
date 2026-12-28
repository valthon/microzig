//! Tables 3 and 4 of docs/design/efr32-ieee802154.md: every event and every call
//! in every phase and stage. The events are handed to the driver in a phase that
//! the simulated RAIL has led it to.
const std = @import("std");
const drivers = @import("radio_drivers");
const fake = @import("ieee802154_fake_rail.zig");
const rail = @import("rail_calls.zig");
const Interface = drivers.base.IEEE802154_Radio;
const Driver = @import("ieee802154.zig").Radio(drivers, fake.calls, true, .{});

const Events = rail.Events;
const Stage = enum { none, arriving, acking };

const Place = enum {
    disabled,
    off,
    rx,
    csma,
    tx_cca,
    /// With a launch time.
    armed,
    /// Without one.
    armed_untimed,
    tx,
    ack_wait,
    ed,
    cca,

    fn phase(self: Place) Driver.Phase {
        return switch (self) {
            .armed_untimed => .armed,
            inline else => |place| @field(Driver.Phase, @tagName(place)),
        };
    }

    fn transmits(self: Place) bool {
        return switch (self) {
            .csma, .tx_cca, .armed, .armed_untimed, .tx, .ack_wait => true,
            else => false,
        };
    }

    fn is_idle(self: Place) bool {
        return switch (self) {
            .disabled, .off, .rx => true,
            else => false,
        };
    }
};

const pan = 0x1234;
/// To us, with an ACK request.
const unicast: []const u8 = &[_]u8{ 0x61, 0x98, 9, 0x34, 0x12, 1, 0, 2, 0 } ++ @as([55]u8, @splat(0x55));
/// The one after it.
const next_unicast: []const u8 = &[_]u8{ 0x61, 0x98, 10, 0x34, 0x12, 1, 0, 2, 0 } ++ @as([55]u8, @splat(0x55));
/// From us, with an ACK request.
const own: []const u8 = &[_]u8{ 0x61, 0x98, 77, 0x34, 0x12, 2, 0, 1, 0 } ++ @as([20]u8, @splat(0x33));
const own_ack: []const u8 = &.{ 0x02, 0, 77 };

const Seen = struct {
    events: [40]Interface.Event = undefined,
    len: usize = 0,

    fn count(self: *const Seen, tag: std.meta.Tag(Interface.Event)) usize {
        var total: usize = 0;
        for (self.events[0..self.len]) |event| total += @intFromBool(event == tag);
        return total;
    }

    fn terminals(self: *const Seen) usize {
        return self.count(.tx_done) + self.count(.energy_scan_done) + self.count(.energy_scan_failed) + self.count(.cca_done);
    }

    fn find(self: *const Seen, tag: std.meta.Tag(Interface.Event)) !Interface.Event {
        for (self.events[0..self.len]) |event| if (event == tag) return event;
        return error.NotPublished;
    }
};

const Bench = struct {
    driver: Driver,
    radio: Interface,
    seen: Seen,

    fn start(self: *Bench) !void {
        fake.reset();
        Driver.chip = .{};
        self.seen = .{};
        try self.driver.init();
        self.radio = self.driver.ieee802154_radio();
        self.radio.set_pan_id(pan);
        self.radio.set_short_address(1);
    }

    fn reach(self: *Bench, place: Place, stage: Stage) !void {
        try self.start();
        const radio = self.radio;
        if (place != .disabled) try radio.enable();
        switch (place) {
            .disabled, .off => {},
            else => {
                try radio.set_rx_on_when_idle(true);
                try radio.receive(11);
                fake.run_for(300);
            },
        }
        var request: Interface.TxRequest = .{ .bytes = own, .channel = 11, .max_frame_retries = 0 };
        switch (place) {
            .disabled, .off, .rx => {},
            .csma, .tx, .ack_wait => try radio.transmit(&request),
            .armed_untimed => {
                request.csma_ca = false;
                try radio.transmit(&request);
            },
            .tx_cca, .armed => {
                request.csma_ca = place == .tx_cca;
                request.tx_at_us = radio.now_us() + 5_000;
                try radio.transmit(&request);
            },
            .ed => try radio.energy_scan(11, 3_000),
            .cca => try radio.cca(),
        }
        const limit = fake.now() + 10_000;
        while (self.driver.phase != place.phase() or (place == .tx and self.driver.tx.preamble == null)) {
            if (fake.now() > limit) return error.PlaceNotReached;
            fake.run_for(1);
        }
        if (stage == .none) return;
        fake.slip_in(&frame_of(unicast));
        while (self.driver.staged.part != .arriving) fake.run_for(1);
        if (stage == .arriving) return;
        fake.deliver(.{ .rx_packet_received = true }, frame_of(unicast));
        if (self.driver.staged.part != .acking) return error.StageNotReached;
    }

    fn collect(self: *Bench) void {
        while (self.radio.poll()) |event| {
            self.seen.events[self.seen.len] = event;
            self.seen.len += 1;
        }
    }

    /// Whatever happened, the operation has its one end and the radio works again.
    fn finish(self: *Bench, place: Place) !void {
        try self.radio.disable();
        self.collect();
        try std.testing.expectEqual(@as(usize, @intFromBool(!place.is_idle())), self.seen.terminals());
        for (self.seen.events[0..self.seen.len]) |event| if (event == .fault)
            try std.testing.expectEqual(Interface.FaultReason.radio_timeout, event.fault.reason);
        self.seen = .{};
        try self.radio.enable();
        try self.radio.receive(11);
        fake.hear(.{ .bytes = unicast, .channel = 11, .sfd_end = fake.now() + 1_000 });
        fake.run_for(5_000);
        self.collect();
        const received = try self.seen.find(.rx);
        try std.testing.expect(received.rx.ack_sent);
        try std.testing.expectEqual(@as(usize, 1), self.seen.len);
        try self.radio.disable();
        try self.driver.deinit();
        try fake.check();
    }
};

fn frame_of(bytes: []const u8) fake.PeerFrame {
    return .{ .bytes = bytes, .channel = 11, .sfd_end = fake.now() };
}

/// A packet of the peer that has just ended.
fn ended(bytes: []const u8, fcs_ok: bool) fake.PeerFrame {
    var frame = frame_of(bytes);
    frame.fcs_ok = fcs_ok;
    frame.sfd_end -= 32 * (3 + bytes.len);
    return frame;
}

const Transmitted = union(enum) {
    /// Counted, and nothing else.
    impossible,
    ignored,
    to: Driver.Phase,
    status: Interface.TxStatus,
    assessed: ?bool,
};

const transmit_events = [_][]const u8{
    "tx_channel_clear", "tx_channel_busy", "tx_started",             "tx_packet_sent", "tx_aborted",
    "tx_underflow",     "tx_blocked",      "tx_scheduled_tx_missed", "rx_ack_timeout",
};

/// Table 3, transmit events by phase. `tx` is after its start, and the frame wants an ACK.
fn transmit_cell(comptime event: []const u8, place: Place) Transmitted {
    const Event = enum { tx_channel_clear, tx_channel_busy, tx_started, tx_packet_sent, tx_aborted, tx_underflow, tx_blocked, tx_scheduled_tx_missed, rx_ack_timeout };
    return switch (@field(Event, event)) {
        .tx_channel_clear => switch (place) {
            .csma => .{ .to = .tx },
            .tx_cca => .{ .to = .armed },
            .cca => .{ .assessed = true },
            else => .impossible,
        },
        .tx_channel_busy => switch (place) {
            .csma, .tx_cca => .{ .status = .channel_access_failure },
            .cca => .{ .assessed = false },
            else => .impossible,
        },
        .tx_started => switch (place) {
            .armed, .armed_untimed, .tx => .{ .to = .tx },
            else => .impossible,
        },
        .tx_packet_sent => switch (place) {
            // RAIL does not say whether it began at the time that was asked for.
            .armed => .{ .status = .failed },
            .armed_untimed, .tx => .{ .to = .ack_wait },
            else => .impossible,
        },
        .tx_aborted, .tx_underflow => switch (place) {
            .csma, .tx_cca, .armed, .armed_untimed, .tx => .{ .status = .failed },
            .cca => .{ .assessed = null },
            else => .impossible,
        },
        .tx_blocked => switch (place) {
            .csma, .tx_cca, .armed_untimed, .tx => .{ .status = .failed },
            .armed => .{ .status = .missed },
            .cca => .{ .assessed = null },
            .ack_wait => .impossible,
            .disabled, .off, .rx, .ed => .ignored,
        },
        .tx_scheduled_tx_missed => switch (place) {
            .armed => .{ .status = .missed },
            .armed_untimed => .{ .status = .failed },
            .tx => .ignored,
            else => .impossible,
        },
        .rx_ack_timeout => switch (place) {
            // RAIL waits only after the whole frame.
            .tx, .ack_wait => .{ .status = .no_ack },
            .cca => .impossible,
            else => .ignored,
        },
    };
}

fn one(comptime name: []const u8) Events {
    var events: Events = .{};
    @field(events, name) = true;
    return events;
}

test "every transmit event in every phase" {
    inline for (transmit_events) |name| for (std.enums.values(Place)) |place| {
        errdefer std.debug.print("{s} in {t}: {s}\n", .{ name, place, fake.violation() orelse "" });
        var bench: Bench = undefined;
        try bench.reach(place, .none);
        const driver = &bench.driver;
        const counted = driver.impossible_events;
        fake.deliver(one(name), null);
        const cell = transmit_cell(name, place);
        try std.testing.expectEqual(counted + @intFromBool(cell == .impossible), driver.impossible_events);
        switch (cell) {
            .impossible, .ignored => try std.testing.expectEqual(place.phase(), driver.phase),
            .to => |phase| try std.testing.expectEqual(phase, driver.phase),
            else => {},
        }
        bench.collect();
        const terminal = cell == .status or cell == .assessed;
        try std.testing.expectEqual(@as(usize, @intFromBool(terminal)), bench.seen.terminals());
        // Its SFD is known to be out after a completion that follows it.
        const armed = place == .armed or place == .armed_untimed;
        const sent = comptime std.mem.eql(u8, name, "tx_packet_sent");
        const waited = comptime std.mem.eql(u8, name, "rx_ack_timeout");
        const ran_out = comptime std.mem.eql(u8, name, "tx_underflow");
        const started = switch (place) {
            .ack_wait => true,
            .tx => sent or waited or ran_out,
            .csma => ran_out,
            else => armed and (sent or ran_out),
        };
        try std.testing.expectEqual(@as(usize, @intFromBool(started)), bench.seen.count(.tx_started));
        try std.testing.expectEqual(@as(usize, 0), bench.seen.count(.fault));
        switch (cell) {
            .status => |status| try std.testing.expectEqual(status, (try bench.seen.find(.tx_done)).tx_done.status),
            .assessed => |answer| {
                const got = (try bench.seen.find(.cca_done)).cca_done;
                if (answer) |clear| {
                    try std.testing.expectEqual(clear, try got);
                } else try std.testing.expectError(error.Aborted, got);
            },
            else => {},
        }
        try bench.finish(place);
    };
}

test "an ACK timeout with a retry left starts the next attempt" {
    var bench: Bench = undefined;
    try bench.reach(.rx, .none);
    try bench.radio.transmit(&.{ .bytes = own, .channel = 11, .max_frame_retries = 1 });
    while (bench.driver.phase != .ack_wait) fake.run_for(1);
    fake.deliver(.{ .rx_ack_timeout = true }, null);
    try std.testing.expectEqual(Driver.Phase.csma, bench.driver.phase);
    bench.collect();
    try std.testing.expectEqual(@as(usize, 0), bench.seen.terminals());
    try bench.finish(.csma);
}

test "RAIL starts a launch at another time than the wanted one" {
    var bench: Bench = undefined;
    try bench.reach(.armed, .none);
    fake.deliver(.{ .tx_started = true }, null);
    fake.run_for(1_000);
    bench.collect();
    try std.testing.expectEqual(Interface.TxStatus.failed, (try bench.seen.find(.tx_done)).tx_done.status);
    try bench.finish(.armed);
}

const Received = struct {
    /// What is published, in this order.
    first: Published = .nothing,
    second: Published = .nothing,
    next: Stage,
    impossible: bool = false,

    const Published = union(enum) {
        nothing,
        loss: Interface.RxError,
        /// With `ack_sent`.
        frame: bool,
    };
};

const Reception = enum { sync, request, good_packet, bad_packet, frame_error, aborted, filtered, overflow, ack_sent, ack_aborted, ack_blocked, ack_underflow };

/// Table 3, reception events by stage, for a frame to us that asks for an ACK.
fn reception_cell(event: Reception, stage: Stage) Received {
    return switch (event) {
        .sync => switch (stage) {
            .none => .{ .next = .arriving },
            // Its own one, which is late.
            .arriving => .{ .next = .arriving },
            .acking => .{ .first = .{ .frame = false }, .next = .arriving },
        },
        .request => switch (stage) {
            // The packet was taken before its request was told, unless RAIL has
            // another frame.
            .none, .acking => .{ .next = stage },
            .arriving => .{ .next = .arriving },
        },
        .good_packet => switch (stage) {
            .none, .arriving => .{ .next = .acking },
            .acking => .{ .first = .{ .frame = false }, .next = .acking },
        },
        .bad_packet => switch (stage) {
            .none, .arriving => .{ .first = .{ .loss = .fcs }, .next = .none },
            .acking => .{ .first = .{ .frame = false }, .second = .{ .loss = .fcs }, .next = .none },
        },
        .frame_error => if (stage == .arriving) .{ .first = .{ .loss = .fcs }, .next = .none } else .{ .next = stage },
        // The driver has cut nothing, so RAIL did not want the frame.
        .aborted, .filtered => .{ .next = if (stage == .arriving) .none else stage },
        .overflow => .{ .first = .{ .loss = .overrun }, .next = if (stage == .arriving) .none else stage },
        .ack_sent, .ack_aborted, .ack_blocked, .ack_underflow => if (stage == .acking)
            .{ .first = .{ .frame = event == .ack_sent }, .next = .none }
        else
            // An ACK that is written too late ends this way without a frame.
            .{ .impossible = event != .ack_underflow, .next = stage },
    };
}

fn hand_over(event: Reception) void {
    switch (event) {
        .sync => fake.deliver(.{ .rx_sync_detect = true }, null),
        .request => fake.deliver(.{ .data_request_command = true }, null),
        .good_packet => fake.deliver(.{ .rx_packet_received = true }, ended(unicast, true)),
        .bad_packet => fake.deliver(.{ .rx_packet_received = true }, ended(unicast, false)),
        .frame_error => fake.deliver(.{ .rx_frame_error = true }, null),
        .aborted => fake.deliver(.{ .rx_packet_aborted = true }, null),
        .filtered => fake.deliver(.{ .rx_address_filtered = true }, null),
        .overflow => fake.deliver(.{ .rx_fifo_overflow = true }, null),
        .ack_sent => fake.deliver(.{ .txack_packet_sent = true }, null),
        .ack_aborted => fake.deliver(.{ .txack_aborted = true }, null),
        .ack_blocked => fake.deliver(.{ .txack_blocked = true }, null),
        .ack_underflow => fake.deliver(.{ .txack_underflow = true }, null),
    }
}

fn expect_published(event: Interface.Event, wanted: Received.Published) !void {
    switch (wanted) {
        .nothing => return error.Published,
        .loss => |reason| {
            if (event != .rx_error) return error.NotAnError;
            try std.testing.expectEqual(reason, event.rx_error);
        },
        .frame => |ack_sent| {
            if (event != .rx) return error.NotAFrame;
            try std.testing.expectEqual(ack_sent, event.rx.ack_sent);
            try std.testing.expectEqualSlices(u8, unicast, event.rx.bytes);
        },
    }
}

test "every reception event in every stage and phase" {
    for (std.enums.values(Reception)) |event| for (std.enums.values(Stage)) |stage| for (std.enums.values(Place)) |place| {
        errdefer std.debug.print("{t} in {t}, {t}: {s}\n", .{ event, place, stage, fake.violation() orelse "" });
        var bench: Bench = undefined;
        // Automatic ACK is paused then, and no frame can be under way.
        if (place == .disabled) continue;
        try bench.reach(place, stage);
        const driver = &bench.driver;
        const counted = driver.impossible_events;
        const cell = reception_cell(event, stage);
        hand_over(event);
        try std.testing.expectEqual(counted + @intFromBool(cell.impossible), driver.impossible_events);
        try std.testing.expectEqualStrings(@tagName(cell.next), @tagName(driver.staged.part));
        // The ACK of our own frame may be what was lost.
        const settles = event == .overflow and place == .ack_wait;
        if (!settles and driver.phase != place.phase()) return error.WrongPhase;
        bench.collect();
        var left: []const Received.Published = &.{ cell.first, cell.second };
        while (left.len != 0 and left[left.len - 1] == .nothing) left.len -= 1;
        for (bench.seen.events[0..bench.seen.len]) |published| switch (published) {
            .tx_started => try std.testing.expectEqual(Place.ack_wait, place),
            .tx_done => |*done| {
                try std.testing.expect(settles);
                try std.testing.expectEqual(Interface.TxStatus.no_ack, done.status);
            },
            else => {
                if (left.len == 0) return error.PublishedTooMuch;
                try expect_published(published, left[0]);
                left = left[1..];
            },
        };
        try std.testing.expectEqual(@as(usize, 0), left.len);
        try std.testing.expectEqual(@as(usize, @intFromBool(settles)), bench.seen.terminals());
        try bench.finish(place);
    };
}

test "the ACK of our own frame, a foreign one and none" {
    const answers = [_]struct { bytes: []const u8, status: ?Interface.TxStatus }{
        .{ .bytes = own_ack, .status = .acked },
        // RAIL compares only the sequence number, so this is an enhanced one to somebody else.
        .{ .bytes = &.{ 0x02, 0xa8, 77, 0x34, 0x12, 9, 0 }, .status = .no_ack },
        .{ .bytes = unicast, .status = null },
    };
    for (answers) |answer| for ([_]Stage{ .none, .arriving }) |stage| {
        var bench: Bench = undefined;
        try bench.reach(.ack_wait, stage);
        fake.deliver(.{ .rx_packet_received = true }, ended(answer.bytes, true));
        bench.collect();
        if (answer.status) |status| {
            const done = (try bench.seen.find(.tx_done)).tx_done;
            try std.testing.expectEqual(status, done.status);
            try std.testing.expectEqual(@as(usize, 0), bench.seen.count(.rx));
            if (done.ack) |ack| try std.testing.expectEqualSlices(u8, own_ack, ack.bytes) else try std.testing.expect(status != .acked);
        } else try std.testing.expectEqual(Driver.Phase.ack_wait, bench.driver.phase);
        try bench.finish(.ack_wait);
    };
}

// All pairs

const NamedEvent = struct { name: []const u8, events: Events };

const all_events: []const NamedEvent = found: {
    var found: []const NamedEvent = &.{};
    for (@typeInfo(Events).@"struct".field_names) |name| if (name[0] != '_') {
        found = found ++ &[_]NamedEvent{.{ .name = name, .events = one(name) }};
    };
    break :found found;
};

test "every pair of events in one set, in every phase and stage" {
    for (all_events, 0..) |*first, index| for (all_events[index..]) |*second| {
        for (std.enums.values(Place)) |place| for (std.enums.values(Stage)) |stage| {
            errdefer std.debug.print("{s} with {s} in {t}, {t}: {s}\n", .{ first.name, second.name, place, stage, fake.violation() orelse "" });
            if (place == .disabled and stage != .none) continue;
            var bench: Bench = undefined;
            try bench.reach(place, stage);
            const events = first.events.with(second.events);
            fake.deliver(events, if (events.rx_packet_received) ended(unicast, true) else null);
            bench.collect();
            try std.testing.expect(bench.seen.terminals() <= 1);
            fake.run_for(500);
            bench.collect();
            try bench.finish(place);
        };
    };
}

/// Where the design's order of a set puts an event beside another one.
fn rank(event: *const NamedEvent, beside: *const NamedEvent, stage: Stage) u8 {
    const settles_early = stage == .acking and (beside.events.rx_packet_received or beside.events.data_request_command);
    const order = [_]Events{
        // The ACK of the staged frame is older than the packet of the next one.
        if (settles_early) .{ .txack_packet_sent = true, .txack_aborted = true, .txack_blocked = true, .txack_underflow = true } else .{},
        .{ .tx_channel_clear = true },
        .{ .tx_channel_busy = true },
        .{ .tx_started = true },
        .{ .tx_packet_sent = true },
        .{ .tx_aborted = true },
        .{ .tx_underflow = true },
        .{ .tx_blocked = true },
        .{ .tx_scheduled_tx_missed = true },
        .{ .data_request_command = true },
        .{ .rx_packet_received = true },
        .{ .rx_frame_error = true },
        .{ .rx_packet_aborted = true },
        .{ .rx_address_filtered = true },
        .{ .rx_fifo_overflow = true },
        .{ .rx_ack_timeout = true },
        // The ACK that was sent has the only frame.
        .{ .txack_packet_sent = true },
        .{ .txack_aborted = true, .txack_blocked = true, .txack_underflow = true },
        .{ .rx_sync_detect = true },
    };
    for (order, 0..) |events, place| if (events.has_any(event.events)) return @intCast(place);
    return order.len;
}

const Outcome = struct {
    /// In the order of publication, but for the terminal.
    published: [8]Published = @splat(.{}),
    len: usize = 0,
    /// A set publishes it at its end, whatever else is in the set.
    terminal: Published = .{},
    phase: Driver.Phase = .off,
    stage: u8 = 0,

    const Published = struct {
        event: ?std.meta.Tag(Interface.Event) = null,
        detail: u8 = 0,
        /// Of a received frame.
        sequence: u8 = 0,
    };

    fn of(bench: *Bench) !Outcome {
        bench.collect();
        var self: Outcome = .{ .phase = bench.driver.phase, .stage = @backingInt(bench.driver.staged.part) };
        for (bench.seen.events[0..bench.seen.len]) |event| {
            const detail: u8 = switch (event) {
                .tx_done => |*done| @backingInt(done.status),
                .rx => |*frame| @intFromBool(frame.ack_sent),
                .rx_error => |reason| @backingInt(reason),
                .cca_done => |answer| if (answer) |clear| @intFromBool(clear) else |_| 2,
                else => 0,
            };
            const published: Published = .{ .event = event, .detail = detail, .sequence = if (event == .rx) event.rx.bytes[2] else 0 };
            switch (event) {
                .tx_done, .cca_done, .energy_scan_done, .energy_scan_failed => {
                    if (self.terminal.event != null) return error.TwoTerminals;
                    self.terminal = published;
                },
                else => {
                    self.published[self.len] = published;
                    self.len += 1;
                },
            }
        }
        return self;
    }
};

test "a set acts as its events do one after the other" {
    for (all_events, 0..) |*a, index| for (all_events[index + 1 ..]) |*b| {
        for (std.enums.values(Place)) |place| for (std.enums.values(Stage)) |stage| {
            if (place == .disabled and stage != .none) continue;
            // What comes with the answer of the CCA is older than the launch.
            if (place == .tx_cca and a.events.with(b.events).tx_channel_clear) continue;
            // The error is of a frame that has begun with this set too and is
            // over. One by one it would be of nothing.
            const pair = a.events.with(b.events);
            if (stage != .arriving and pair.rx_sync_detect and (pair.rx_frame_error or pair.rx_packet_aborted)) continue;
            // The driver stops this launch, which has no right time, and by then
            // the ACK is over.
            if (place == .armed and stage == .acking and (pair.tx_started or pair.tx_packet_sent)) continue;
            errdefer std.debug.print("{s} with {s} in {t}, {t}\n", .{ a.name, b.name, place, stage });
            const swap = rank(a, b, stage) > rank(b, a, stage);
            const first = if (swap) b else a;
            const second = if (swap) a else b;
            // One that ends during an ACK is another frame.
            const bytes = if (stage == .acking) next_unicast else unicast;
            var bench: Bench = undefined;
            try bench.reach(place, stage);
            const both = first.events.with(second.events);
            fake.deliver(both, if (both.rx_packet_received) ended(bytes, true) else null);
            const together: Outcome = try .of(&bench);
            try bench.reach(place, stage);
            for ([_]*const NamedEvent{ first, second }) |event|
                fake.deliver(event.events, if (event.events.rx_packet_received) ended(bytes, true) else null);
            try std.testing.expectEqual(try Outcome.of(&bench), together);
        };
    };
}

// Table 4

/// The columns, with a frame in progress and a waiting transmit apart.
const Column = enum {
    disabled,
    off,
    rx,
    arriving,
    acking,
    /// The receiver goes off after the frame in progress.
    closed,
    waiting,
    csma,
    csma_arriving,
    tx_cca,
    armed,
    tx,
    ack_wait,
    ed,
    cca,
    quarantined,

    fn is_live(self: Column) bool {
        return self != .disabled and self != .quarantined;
    }

    fn has_operation(self: Column) bool {
        return switch (self) {
            .disabled, .off, .rx, .arriving, .acking, .closed, .quarantined => false,
            else => true,
        };
    }

    fn has_frame(self: Column) bool {
        return self == .arriving or self == .acking or self == .closed;
    }

    fn reach(self: Column, bench: *Bench) !void {
        switch (self) {
            .arriving, .acking => try bench.reach(.rx, if (self == .arriving) .arriving else .acking),
            .csma_arriving => try bench.reach(.csma, .arriving),
            .closed => {
                try bench.reach(.rx, .arriving);
                try bench.radio.set_rx_on_when_idle(false);
                try std.testing.expect(bench.driver.rx_closed);
            },
            .waiting => {
                try bench.reach(.rx, .none);
                try bench.radio.transmit(&.{
                    .bytes = own,
                    .channel = 11,
                    .max_frame_retries = 0,
                    .tx_at_us = bench.radio.now_us() + 5_000,
                });
            },
            .quarantined => {
                try bench.reach(.rx, .none);
                fake.controls.assert_at = fake.now();
                fake.run_for(1);
                bench.collect();
                try std.testing.expectEqual(Driver.Phase.quarantined, bench.driver.phase);
            },
            inline else => |place| try bench.reach(@field(Place, @tagName(place)), .none),
        }
        bench.seen = .{};
    }
};

const Call = enum {
    retire,
    close_poll,
    poll_tx,
    exchange,
    intent,
    restore,
    discard,
    quarantine,
    init,
    deinit,
    enable,
    disable,
    sleep,
    receive,
    receive_elsewhere,
    receive_at,
    transmit,
    transmit_elsewhere,
    transmit_without_cca,
    transmit_timed,
    cca,
    energy_scan,
    rssi,

    fn run(self: Call, bench: *Bench) !void {
        const radio = bench.radio;
        const plain: Interface.TxRequest = .{ .bytes = own, .channel = 11, .max_frame_retries = 0 };
        var request = plain;
        switch (self) {
            .retire, .close_poll => try Driver.sleep_after_receive(radio.ptr, self == .close_poll),
            .poll_tx => try Driver.transmit_with_poll_response(radio.ptr, &request, true),
            .exchange => try Driver.receive_after_exchange(radio.ptr, 12),
            .intent => try std.testing.expectEqual(if (bench.driver.want.idle and bench.driver.phase != .quarantined) @as(?u8, 11) else null, Driver.receive_intent_channel(radio.ptr)),
            .restore, .discard => try std.testing.expectEqual(null, try Driver.recover_fault_receive(radio.ptr, self == .restore)),
            .quarantine => try std.testing.expectEqual(bench.driver.phase == .quarantined, Driver.is_quarantined(radio.ptr)),
            .init => try bench.driver.init(),
            .deinit => try bench.driver.deinit(),
            .enable => try radio.enable(),
            .disable => try radio.disable(),
            .sleep => try radio.sleep(),
            .receive => try radio.receive(11),
            .receive_elsewhere => try radio.receive(12),
            .receive_at => try radio.receive_at(13, radio.now_us() + 20_000, 1_000),
            .transmit => try radio.transmit(&request),
            .transmit_elsewhere => {
                request.channel = 12;
                try radio.transmit(&request);
            },
            .transmit_without_cca => {
                request.csma_ca = false;
                try radio.transmit(&request);
            },
            .transmit_timed => {
                request.tx_at_us = radio.now_us() + 3_000;
                try radio.transmit(&request);
            },
            .cca => try radio.cca(),
            .energy_scan => try radio.energy_scan(11, 1_000),
            .rssi => _ = try radio.rssi(),
        }
    }

    /// Null runs.
    fn cell(self: Call, column: Column) ?Interface.Error {
        const operation: ?Interface.Error = if (!column.is_live()) error.InvalidState else if (column.has_operation()) error.Busy else null;
        return switch (self) {
            .intent, .quarantine, .discard => null,
            .retire, .close_poll => if (column.is_live()) null else error.InvalidState,
            .restore, .exchange => operation,
            .init => error.Busy,
            .deinit => if (column == .quarantined) error.HardwareFault else if (column.has_operation() or column.has_frame()) error.Busy else null,
            .enable => if (column == .quarantined) error.HardwareFault else null,
            .disable => null,
            .sleep, .receive_at => if (column.is_live()) null else error.InvalidState,
            .receive, .transmit_timed => operation,
            .receive_elsewhere, .poll_tx, .transmit, .transmit_elsewhere, .transmit_without_cca, .cca, .energy_scan => operation orelse if (column.has_frame()) error.Busy else null,
            .rssi => switch (column) {
                .rx, .arriving, .waiting, .csma, .csma_arriving => null,
                .acking, .closed => error.Busy,
                else => error.InvalidState,
            },
        };
    }

    fn starts_operation(self: Call) bool {
        return switch (self) {
            .poll_tx, .transmit, .transmit_elsewhere, .transmit_without_cca, .transmit_timed, .cca, .energy_scan => true,
            else => false,
        };
    }
};

test "every call in every phase and stage" {
    for (std.enums.values(Call)) |call| for (std.enums.values(Column)) |column| {
        errdefer std.debug.print("{t} in {t}: {s}\n", .{ call, column, fake.violation() orelse "" });
        var bench: Bench = undefined;
        try column.reach(&bench);
        const before = bench.driver.phase;
        const result = call.run(&bench);
        if (call.cell(column)) |wanted| {
            try std.testing.expectError(wanted, result);
        } else try result;
        if (column == .quarantined) {
            try std.testing.expectEqual(Driver.Phase.quarantined, bench.driver.phase);
            try fake.check();
            continue;
        }
        if (call == .deinit and call.cell(column) == null) {
            try fake.check();
            continue;
        }
        const ends = call == .sleep or call == .disable or call == .deinit;
        if (call.cell(column) != null and !ends) try std.testing.expectEqual(before, bench.driver.phase);
        if (ends) {
            bench.collect();
            try std.testing.expectEqual(@as(usize, @intFromBool(column.has_operation())), bench.seen.terminals());
            try std.testing.expectEqual(@as(usize, 0), bench.seen.count(.fault));
        }
        // What was there and what the call began run to their end.
        fake.run_for(8_000);
        bench.collect();
        const operations = @intFromBool(column.has_operation()) + @as(usize, @intFromBool(call.starts_operation() and call.cell(column) == null));
        try std.testing.expectEqual(operations, bench.seen.terminals());
        try std.testing.expectEqual(@as(usize, 0), bench.seen.count(.fault));
        try std.testing.expectEqual(@as(u32, 0), bench.driver.impossible_events);
        bench.seen = .{};
        try bench.finish(.rx);
    };
}

test "an unread result keeps the next operation off" {
    for ([_]Call{ .transmit, .cca, .energy_scan }) |unread| for ([_]Call{ .transmit, .transmit_timed, .cca, .energy_scan }) |next| {
        var bench: Bench = undefined;
        try bench.reach(.rx, .none);
        try unread.run(&bench);
        fake.run_for(8_000);
        try std.testing.expectError(error.Busy, next.run(&bench));
        bench.collect();
        try std.testing.expectEqual(@as(usize, 1), bench.seen.terminals());
        try next.run(&bench);
        bench.seen = .{};
        try bench.finish(.csma);
    };
}

const Setting = enum {
    promiscuous,
    bad_fcs,
    power,

    fn set(self: Setting, radio: Interface) !void {
        switch (self) {
            .promiscuous => radio.set_promiscuous(true),
            // It has an effect in promiscuous mode only.
            .bad_fcs => try radio.set_deliver_bad_fcs(true),
            .power => try radio.set_tx_power(-7),
        }
    }

    fn is_given(self: Setting) bool {
        const given = fake.configured();
        return switch (self) {
            .promiscuous => given.promiscuous,
            .bad_fcs => given.options.ignore_crc_errors,
            .power => given.power == -70,
        };
    }

    const When = enum { at_once, after_the_frame, after_the_operation };

    fn cell(self: Setting, column: Column) When {
        return switch (column) {
            .tx_cca, .armed, .tx, .ack_wait => if (self == .promiscuous) .at_once else .after_the_operation,
            // Our frame keeps its own power. A bad frame could end its ACK wait.
            .csma => if (self == .promiscuous) .at_once else .after_the_operation,
            .waiting => if (self == .bad_fcs) .after_the_operation else .at_once,
            .acking => .after_the_frame,
            else => .at_once,
        };
    }
};

test "RAIL gets a setting when it cannot disturb what is on the air" {
    for (std.enums.values(Setting)) |setting| for (std.enums.values(Column)) |column| {
        errdefer std.debug.print("{t} in {t}: {s}\n", .{ setting, column, fake.violation() orelse "" });
        var bench: Bench = undefined;
        if (setting == .bad_fcs) {
            // Promiscuous mode acknowledges nothing, so no frame there is in progress for long.
            switch (column) {
                .arriving, .acking, .closed, .csma_arriving => continue,
                else => {},
            }
        }
        try column.reach(&bench);
        if (setting == .bad_fcs) {
            bench.radio.set_promiscuous(true);
        }
        try setting.set(bench.radio);
        switch (setting) {
            .promiscuous => try std.testing.expect(bench.radio.get_promiscuous()),
            .bad_fcs => {},
            .power => try std.testing.expectEqual(@as(i8, -7), bench.radio.get_tx_power()),
        }
        if (!column.is_live()) {
            try fake.check();
            if (column == .quarantined) continue;
            try bench.radio.enable();
            try std.testing.expect(setting.is_given());
            continue;
        }
        try std.testing.expectEqual(setting.cell(column) == .at_once, setting.is_given());
        fake.run_for(8_000);
        bench.collect();
        try std.testing.expect(setting.is_given());
        try std.testing.expectEqual(@as(usize, 0), bench.seen.count(.fault));
        try fake.check();
    };
}

test "calls that work in every phase" {
    for (std.enums.values(Column)) |column| {
        errdefer std.debug.print("{t}: {s}\n", .{ column, fake.violation() orelse "" });
        var bench: Bench = undefined;
        try column.reach(&bench);
        const radio = bench.radio;
        const before = bench.driver.phase;
        radio.set_pan_id(0x4321);
        radio.set_short_address(3);
        radio.set_extended_address(@splat(6));
        try radio.set_alternate_short_address(4);
        radio.set_pan_coordinator(true);
        try radio.set_accept_unaddressed(true);
        try radio.set_src_match_enabled(true);
        try radio.add_src_match(.{ .short = 2 });
        try radio.add_src_match(.{ .extended = @splat(1) });
        try radio.remove_src_match(.{ .short = 2 });
        try std.testing.expectError(error.NotFound, radio.remove_src_match(.{ .short = 2 }));
        try radio.clear_src_match(.extended);
        try radio.set_cca_threshold(-60);
        try std.testing.expectEqual(@as(i8, -60), try radio.get_cca_threshold());
        try radio.set_mac_keys(&.{ .index = 1, .previous = @splat(1), .current = @splat(2), .next = @splat(3), .frame_counter = 5 });
        try radio.raise_frame_counter(9);
        try radio.set_csl(.{ .period = 100, .peer = .{ .short = 2, .extended = @splat(1) } });
        try radio.set_csl_sample_time(1_000);
        radio.set_notify(null);
        _ = radio.receive_sensitivity();
        _ = radio.state();
        const now = radio.now_us();
        try std.testing.expect(radio.now_us() >= now);
        try std.testing.expect(!radio.fault_pending().pending);
        try std.testing.expectEqual(before, bench.driver.phase);
        bench.collect();
        try std.testing.expect(radio.vtable.poll(radio.ptr, .preserve_fault) == null);
        fake.run_for(8_000);
        bench.collect();
        try std.testing.expectEqual(@as(usize, @intFromBool(column.has_operation())), bench.seen.terminals());
        try std.testing.expectEqual(@as(usize, 0), bench.seen.count(.fault));
        try fake.check();
    }
}

test "a fault in each live phase settles before a hook uses the handle" {
    for (std.enums.values(Column)) |column| {
        if (!column.is_live()) continue;
        for ([_]bool{ false, true }) |assertion| {
            errdefer std.debug.print("{t}, assertion {}\n", .{ column, assertion });
            var fixture: Bench = undefined;
            try column.reach(&fixture);
            const radio = fixture.radio;
            if (assertion) {
                fake.controls.assert_at = fake.now();
                fake.run_for(1);
            } else {
                fake.controls.refuse = .set_timer;
                try std.testing.expectError(error.InvalidState, radio.receive_at(11, radio.now_us() + 300, 500));
            }
            try std.testing.expectEqual(assertion, Driver.is_quarantined(radio.ptr));
            try std.testing.expectEqual(null, Driver.receive_intent_channel(radio.ptr));
            try std.testing.expectError(error.InvalidState, Driver.recover_fault_receive(radio.ptr, true));
            fixture.collect();
            try std.testing.expectEqual(1, fixture.seen.count(.fault));
            try std.testing.expectEqual(@as(usize, @intFromBool(column.has_operation())), fixture.seen.terminals());
            if (column == .ack_wait) try std.testing.expectEqual(Interface.TxStatus.no_ack, (try fixture.seen.find(.tx_done)).tx_done.status);
            if (assertion) {
                try std.testing.expectEqual(null, fixture.driver.want.after_fault);
            } else {
                try radio.enable();
                const saved = try Driver.recover_fault_receive(radio.ptr, true);
                try std.testing.expectEqual(if (column == .off or column == .closed) null else @as(?u8, 11), saved);
            }
            try fake.check();
        }
    }
}

test "each hook is first to settle a pending callback fault" {
    for ([_]Call{ .retire, .close_poll, .poll_tx, .exchange, .intent, .restore, .discard, .quarantine }) |call| {
        var fixture: Bench = undefined;
        try fixture.reach(.off, .none);
        const radio = fixture.radio;
        try radio.receive(11);
        try radio.receive_at(12, radio.now_us() + 1000, 5000);
        fake.controls.refuse = .set_timer;
        fake.run_for(1200);
        try std.testing.expect(fixture.driver.unsettled);
        const result = call.run(&fixture);
        if (call.cell(.disabled)) |err| try std.testing.expectError(err, result) else try result;
        try std.testing.expectEqual(Driver.Phase.disabled, fixture.driver.phase);
        try std.testing.expectEqual(call != .discard, fixture.driver.want.after_fault != null);
        try fake.check();
    }
}
