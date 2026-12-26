//! The driver's bookkeeping under random calls, against a model that knows only
//! the interface: which settings were in force when a frame ended, and what the
//! simulated radio put on the air. Every setter is called at any moment, also
//! while its caller holds the events back. What a result says about a frame or
//! an ACK is compared with that frame and that ACK, field by field.
const std = @import("std");
const drivers = @import("radio_drivers");
const fake = @import("ieee802154_fake_rail.zig");
const rules = @import("ieee802154_rules.zig");
const mac = drivers.ieee802154;
const Interface = drivers.base.IEEE802154_Radio;
const Driver = @import("ieee802154.zig").Radio(drivers, fake.calls, true, .{});

const channel = 11;
const shr_us = 160;
const first_counter = 100;
/// The frames of a run, and more than its changes of the settings.
const max_frames = 40;
const max_changes = 512;
/// The longest that a caller holds the events back.
const longest_mask_us = 9_000;
/// A set has several frames then, but fewer than the driver has slots.
const most_unjudged = 4;
/// From the last thing that the radio does with a frame until the driver has
/// told its result, with nothing in between.
const result_us = 400;
/// Events that were held back have come after this.
const callback_us = 50;
/// The event of a frame's end has come after this if nothing held it back.
const event_us = 40;
/// The driver needs no more to answer the request event, held back or not.
const answer_us = longest_hold_us + longest_preemption_us + 100;
const longest_hold_us = 400;
const longest_preemption_us = 150;
/// A wait for an ACK that the driver cannot know not to be owed.
const unclear_us = rules.acking_limit_us + 500;

const home = 0x1234;
const own_sequence = 77;

const Settings = struct {
    pan: u16 = home,
    short: u16 = 1,
    extended: [8]u8 = @splat(7),
    alternate: ?u16 = null,
    coordinator: bool = false,
    unaddressed: bool = false,
    promiscuous: bool = false,
    bad_fcs: bool = false,

    fn accepts(self: *const Settings, frame: *const Frame) bool {
        if (self.promiscuous) return true;
        if (frame.answers != .nothing) return false;
        if (frame.to == .nobody) return self.unaddressed or (self.coordinator and self.pan == home);
        if (self.pan != home) return false;
        return switch (frame.to) {
            .short => |short| short == 0xffff or short == self.short or short == self.alternate,
            .extended => |extended| std.mem.eql(u8, &extended, &self.extended),
            .nobody => unreachable,
        };
    }
};

const To = union(enum) { short: u16, extended: [8]u8, nobody };

/// Of the peer.
const Frame = struct {
    to: To,
    good: bool,
    /// Whether it is an ACK to a frame of ours, or only looks like one. RAIL
    /// drops a beacon that asks for an ACK, unless it is promiscuous.
    answers: enum { nothing, ours, another, beacon } = .nothing,
    /// Lowest counter that its ACK may use, and the key.
    floor: u32,
    key_index: u8 = 0,
    sfd_end: u64 = 0,
    buffer: [40]u8 = undefined,
    len: usize = 0,

    fn put(self: *Frame, octets: []const u8) void {
        @memcpy(self.buffer[self.len..][0..octets.len], octets);
        self.len += octets.len;
    }

    fn bytes(self: *const Frame) []const u8 {
        return self.buffer[0..self.len];
    }
};

/// The settings, and when the call that made them began and returned.
const Change = struct { settings: Settings, called: u64, returned: u64 };

/// What decides about Pending: whether the peer is a child with a frame waiting.
const Waiting = struct { enabled: bool = true, child: bool = true };
const Match = struct { waiting: Waiting, called: u64, returned: u64 };

/// The transmit in progress, or the last one.
const Own = struct {
    active: bool = false,
    asks: bool = false,
    csma_ca: bool = false,
    index: u8 = 0,
    at: ?u64 = null,
    retries: u8 = 0,
    launched: u64 = 0,
    /// When a call that ends it was made, and accepted.
    stopped_at: ?u64 = null,
    /// The end of the SFD of the ACK that its result has told of.
    acked_by: ?u64 = null,
};

/// Whose peer answers.
var current: ?*Model = null;

/// A counter with the key that it belongs to.
const Used = struct { index: u8, counter: u32 };

fn used_by(bytes: []const u8) !?Used {
    const header = try mac.frame.parse(bytes);
    const security = header.security orelse return null;
    return .{ .index = security.key_index.?, .counter = security.counter.? };
}

const Model = struct {
    driver: Driver,
    radio: Interface,
    random: std.Random,

    now: Settings,
    changes: [max_changes]Change,
    changes_len: usize,

    frames: [max_frames]Frame,
    frames_len: usize,
    matches: [max_changes]Match,
    matches_len: usize,
    answers: [32]Frame,
    answers_len: usize,
    /// Those of `fake.heard` whose results have been read.
    judged: usize,
    /// The end of the last one on the air, and of its longest ACK.
    peer_until: u64,

    masked_since: ?u64,
    unmasked_at: u64,
    /// The length of an assessment varies, and an ACK can come behind a frame
    /// that RAIL aborts.
    varies: bool,
    /// Something can come between two steps of the driver.
    preempts: bool,

    key_index: u8,
    /// By key index.
    floors: [8]u32,
    highest: [8]?u32,
    /// Counters that the driver has reported, and that no frame or ACK on the
    /// air had.
    unseen: [64]Used,
    unseen_len: usize,

    own: Own,
    own_floor: u32,
    own_bytes: [64]u8,
    own_len: usize,
    air_seen: u64,

    fn start(self: *Model, random: std.Random, varies: bool) !void {
        fake.reset();
        Driver.chip = .{};
        self.* = .{
            .driver = undefined,
            .radio = undefined,
            .random = random,
            .now = .{},
            .changes = undefined,
            .changes_len = 0,
            .frames = undefined,
            .frames_len = 0,
            .matches = undefined,
            .matches_len = 0,
            .answers = undefined,
            .answers_len = 0,
            .judged = 0,
            .peer_until = 0,
            .masked_since = null,
            .unmasked_at = 0,
            .varies = varies,
            .preempts = false,
            .key_index = 1,
            .floors = @splat(first_counter),
            .highest = @splat(null),
            .unseen = undefined,
            .unseen_len = 0,
            .own = .{},
            .own_floor = 0,
            .own_bytes = undefined,
            .own_len = 0,
            .air_seen = 0,
        };
        try self.driver.init();
        self.radio = self.driver.ieee802154_radio();
        self.radio.set_pan_id(self.now.pan);
        self.radio.set_short_address(self.now.short);
        self.radio.set_extended_address(self.now.extended);
        try self.set_keys();
        try self.radio.set_src_match_enabled(true);
        try self.radio.add_src_match(.{ .short = 2 });
        try self.radio.set_rx_on_when_idle(true);
        try self.radio.enable();
        // None of these changes counts for a frame.
        fake.run_for(rules.timer_overdue_us);
        self.note(fake.now());
        self.note_match(.{}, fake.now());
        current = self;
        fake.controls.answer = reply_to;
    }

    fn chance(self: *Model, one_in: u32) bool {
        return self.random.uintLessThan(u32, one_in) == 0;
    }

    fn below(self: *Model, limit: u64) u64 {
        return self.random.uintLessThan(u64, limit);
    }

    fn note(self: *Model, called: u64) void {
        self.changes[self.changes_len] = .{ .settings = self.now, .called = called, .returned = fake.now() };
        self.changes_len += 1;
    }

    fn note_match(self: *Model, waiting: Waiting, called: u64) void {
        self.matches[self.matches_len] = .{ .waiting = waiting, .called = called, .returned = fake.now() };
        self.matches_len += 1;
    }

    fn set_keys(self: *Model) !void {
        const i = self.key_index;
        try self.radio.set_mac_keys(&.{ .index = i, .previous = @splat(i), .current = @splat(i + 1), .next = @splat(i + 2), .frame_counter = first_counter });
    }

    // What a caller does

    /// Changes a setting that decides about delivery.
    fn change(self: *Model) !void {
        if (self.changes_len == max_changes) return;
        const called = fake.now();
        const now = &self.now;
        switch (self.below(12)) {
            0...3 => {
                now.promiscuous = !now.promiscuous;
                self.radio.set_promiscuous(now.promiscuous);
            },
            4 => {
                const wanted = self.random.boolean();
                if (!try accepted(self.radio.set_deliver_bad_fcs(wanted))) return;
                now.bad_fcs = wanted;
            },
            5, 6 => {
                now.short = if (self.random.boolean()) 1 else 5;
                self.radio.set_short_address(now.short);
            },
            7 => {
                now.pan = if (self.random.boolean()) home else 0x4321;
                self.radio.set_pan_id(now.pan);
            },
            8 => {
                now.extended = @splat(if (self.random.boolean()) 7 else 8);
                self.radio.set_extended_address(now.extended);
            },
            9 => {
                now.alternate = if (self.random.boolean()) 5 else null;
                try self.radio.set_alternate_short_address(now.alternate);
            },
            10 => {
                now.coordinator = self.random.boolean();
                self.radio.set_pan_coordinator(now.coordinator);
            },
            else => {
                now.unaddressed = self.random.boolean();
                try self.radio.set_accept_unaddressed(now.unaddressed);
            },
        }
        self.note(called);
    }

    /// Changes a setting that decides nothing about delivery.
    fn change_other(self: *Model) !void {
        const radio = self.radio;
        const done = switch (self.below(8)) {
            0 => radio.set_tx_power(if (self.random.boolean()) 0 else -7),
            1 => radio.set_cca_threshold(if (self.random.boolean()) -75 else -60),
            2...4 => return self.change_waiting(),
            5 => radio.set_csl(if (self.random.boolean()) .{ .period = 100, .peer = .{ .short = 2, .extended = @splat(1) } } else null),
            6 => radio.set_csl_sample_time(radio.now_us() + 5_000),
            else => radio.set_ack_probing(.{ .short = 2, .extended = @splat(1) }, .{ .lqi = true, .link_margin = self.random.boolean(), .rssi = false }),
        };
        _ = try accepted(done);
    }

    fn change_waiting(self: *Model) !void {
        if (self.matches_len == max_changes) return;
        const radio = self.radio;
        const called = fake.now();
        var waiting = self.matches[self.matches_len - 1].waiting;
        const done = switch (self.below(4)) {
            0 => done: {
                waiting.enabled = self.random.boolean();
                break :done radio.set_src_match_enabled(waiting.enabled);
            },
            1 => done: {
                waiting.child = false;
                break :done if (self.random.boolean()) radio.clear_src_match(.short) else radio.remove_src_match(.{ .short = 2 });
            },
            else => done: {
                waiting.child = true;
                break :done radio.add_src_match(.{ .short = 2 });
            },
        };
        if (done) {} else |failure| if (failure != error.NotFound) {
            if (!try accepted(failure)) return;
        }
        self.note_match(waiting, called);
    }

    fn change_counters(self: *Model) !void {
        if (self.chance(4) and self.key_index < 5) {
            self.key_index += 1;
            if (!try accepted(self.set_keys())) self.key_index -= 1;
            return;
        }
        const highest = self.highest[self.key_index] orelse first_counter;
        const floor = highest + @as(u32, @intCast(self.below(4)));
        try self.radio.raise_frame_counter(floor);
        const kept = &self.floors[self.key_index];
        kept.* = @max(kept.*, floor);
    }

    /// Whether the call did it. Most of them refuse a caller with a mask.
    fn accepted(answer: Interface.Error!void) !bool {
        answer catch |failure| return if (failure == error.Busy) false else failure;
        return true;
    }

    fn toggle_mask(self: *Model) void {
        if (self.masked_since == null) {
            fake.calls.mask();
            self.masked_since = fake.now();
        } else self.unmask();
    }

    fn unmask(self: *Model) void {
        if (self.masked_since == null) return;
        fake.calls.unmask();
        self.masked_since = null;
        self.unmasked_at = fake.now();
    }

    fn transmit(self: *Model) !void {
        if (self.own.active) return;
        try self.look_at_air();
        const asks = !self.chance(4);
        const index = self.key_index;
        const bytes: []const u8 = &[_]u8{
            if (asks) 0x69 else 0x49, if (self.random.boolean()) 0x98 else 0xa8, own_sequence,
            0x34,                     0x12,                                      2,
            0,                        1,                                         0,
            0x0d,                     0,                                         0,
            0,                        0,                                         index,
        } ++ @as([24]u8, @splat(0x33));
        const timed = self.random.boolean();
        const own: Own = .{
            .active = true,
            .asks = asks,
            .csma_ca = self.random.boolean(),
            .index = index,
            .at = if (timed) self.radio.now_us() + 500 + self.below(2_500) else null,
            .retries = if (timed) 0 else self.random.uintLessThan(u8, 3),
            .launched = fake.now(),
        };
        const taken = self.radio.transmit(&.{
            .bytes = bytes,
            .channel = channel,
            .csma_ca = own.csma_ca,
            .max_frame_retries = own.retries,
            .tx_at_us = own.at,
            .security = .assign_counter,
        });
        if (!try accepted(taken)) return;
        self.own = own;
        self.own_floor = self.floors[index];
        self.own_len = 0;
    }

    /// The peer hears a frame of ours that asks for an ACK.
    fn reply_to(sent: *const fake.Transmission) ?fake.PeerFrame {
        const self = current.?;
        if (self.varies and !self.now.promiscuous and self.chance(4)) {
            // Something in front of it that RAIL aborts.
            const damaged = self.next_answer();
            damaged.* = .{ .to = .nobody, .good = true, .floor = 0, .answers = .beacon };
            damaged.put(&.{ 0x20, 0, 1, 2, 3, 4, 5, 6 });
            damaged.sfd_end = sent.end.? + shr_us + self.below(60);
            fake.hear(self.received(damaged));
        }
        if (self.chance(5)) return null;
        const frame = self.next_answer();
        frame.* = .{ .to = .nobody, .good = !self.chance(5), .floor = 0, .answers = if (self.chance(4)) .another else .ours };
        const enhanced = sent.bytes()[1] & 0x20 != 0;
        const other_place = frame.answers == .another and enhanced and self.random.boolean();
        const sequence: u8 = if (frame.answers == .ours or other_place) own_sequence else own_sequence + 1;
        const type_and_pending: u8 = if (self.random.boolean()) 0x12 else 0x02;
        frame.put(&.{ type_and_pending, if (enhanced) 0x28 else 0, sequence });
        if (enhanced) frame.put(&.{ home & 0xff, home >> 8, if (other_place) 9 else 1, 0 });
        frame.sfd_end = sent.end.? + 192 + shr_us;
        return self.received(frame);
    }

    fn next_answer(self: *Model) *Frame {
        defer self.answers_len += 1;
        return &self.answers[self.answers_len % self.answers.len];
    }

    /// Ends what is in progress.
    fn interrupt(self: *Model) !void {
        const own = &self.own;
        if (self.masked_since == null and own.stopped_at == null) own.stopped_at = fake.now();
        if (self.random.boolean()) {
            if (!try accepted(self.radio.sleep())) return;
            try self.radio.receive(channel);
        } else {
            if (!try accepted(self.radio.disable())) return;
            try self.radio.enable();
        }
        try self.radio.set_rx_on_when_idle(true);
    }

    fn hear(self: *Model) void {
        if (self.frames_len == max_frames or fake.now() <= self.peer_until) return;
        const to: To = switch (self.below(8)) {
            0...3 => .{ .short = 1 },
            4 => .{ .short = 5 },
            5 => .{ .extended = @splat(7) },
            6 => .{ .short = 0xffff },
            else => .nobody,
        };
        const enhanced = self.random.boolean();
        const command = self.chance(4);
        const secured = (enhanced or command) and self.random.boolean();
        const index = if (self.chance(4) and self.key_index > 1) self.key_index - 1 else self.key_index;
        const frame = &self.frames[self.frames_len];
        if (self.frames_len != 0 and self.chance(3)) {
            // The peer repeats a frame as it is.
            frame.* = self.frames[self.frames_len - 1];
            frame.good = !self.chance(3);
            frame.floor = self.floors[frame.key_index];
            return self.send(frame);
        }
        frame.* = .{ .to = to, .good = !self.chance(3), .floor = self.floors[index], .key_index = index };
        const asks = !(to == .short and to.short == 0xffff) and !self.chance(4);
        const mode: u8 = switch (to) {
            .short => 0x08,
            .extended => 0x0c,
            .nobody => 0,
        };
        frame.put(&.{
            @as(u8, if (command) 3 else 1) | @as(u8, if (secured) 0x08 else 0) | @as(u8, if (asks) 0x20 else 0) | @as(u8, if (to == .nobody) 0 else 0x40),
            0x80 | mode | @as(u8, if (enhanced) 0x20 else 0x10),
            @intCast(self.frames_len),
        });
        frame.put(&.{ home & 0xff, home >> 8 });
        switch (to) {
            .short => |short| frame.put(&.{ @truncate(short), @truncate(short >> 8) }),
            .extended => |extended| frame.put(&extended),
            .nobody => {},
        }
        frame.put(&.{ 2, 0 });
        if (secured) frame.put(&.{ 0x0d, 7, 0, 0, 0, index });
        // A poll, or another command.
        if (command) frame.put(&.{if (self.chance(4)) 7 else 4});
        const payload: [16]u8 = @splat(0x55);
        // With room for the MIC.
        frame.put(payload[0..if (!command) 5 + self.below(12) else if (secured) 4 else 0]);
        self.send(frame);
    }

    fn send(self: *Model, frame: *Frame) void {
        self.frames_len += 1;
        frame.sfd_end = fake.now() + shr_us + 1 + self.below(400);
        const sent = self.received(frame);
        fake.hear(sent);
        const asks = frame.bytes()[0] & 0x20 != 0;
        self.peer_until = sent.end() + if (asks) 1_600 else self.below(200);
    }

    fn received(self: *Model, frame: *const Frame) fake.PeerFrame {
        return .{
            .bytes = frame.bytes(),
            .channel = channel,
            .sfd_end = frame.sfd_end,
            .fcs_ok = frame.good,
            .fcs = .{ self.random.int(u8), self.random.int(u8) },
            .rssi = -@as(i8, @intCast(30 + self.below(60))),
            .lqi = self.random.int(u8),
        };
    }

    fn disturb(self: *Model) void {
        const controls = &fake.controls;
        controls.timer_first = self.random.boolean();
        controls.cancel_in_turnaround = self.random.boolean();
        if (self.varies) controls.cca_us = 185 + @as(u32, @intCast(self.below(146)));
        const from = fake.now() + self.below(1_500);
        controls.hold = if (self.chance(3)) .{ .from = from, .until = from + self.below(longest_hold_us) } else null;
        controls.preemption = if (self.chance(4)) .{
            .at = self.random.enumValue(@FieldType(fake.Preemption, "at")),
            .us = @intCast(self.below(longest_preemption_us)),
        } else null;
        if (controls.preemption != null) self.preempts = true;
    }

    fn act(self: *Model) !void {
        switch (self.below(16)) {
            0...4 => self.hear(),
            5, 6 => try self.change(),
            7 => for (0..self.below(12)) |_| {
                try self.change();
                fake.run_for(self.below(20));
            },
            8 => try self.change_other(),
            9, 10 => try self.change_counters(),
            11, 12 => self.toggle_mask(),
            13 => try self.transmit(),
            14 => self.disturb(),
            else => if (self.chance(3)) try self.interrupt(),
        }
        // Often around the end of a frame.
        const heard = fake.heard();
        const until = if (heard.len != 0) heard[heard.len - 1].frame.end() else 0;
        fake.run_for(if (until > fake.now() and self.random.boolean()) until - fake.now() + self.below(40) else self.below(500));
        if (self.masked_since) |since| if (fake.now() - since > longest_mask_us - 1_500) self.unmask();
    }

    // What the model says

    /// Waits until every result has to be there, then judges them all.
    fn settle(self: *Model) !void {
        self.unmask();
        fake.controls.hold = null;
        try self.look_at_air();
        fake.run_until(@max(self.peer_until, fake.now() + callback_us));
        var results: Results = .{ .model = self };
        const limit = fake.now() + 200_000;
        while (true) {
            while (self.due()) |until| fake.run_until(until);
            try self.look_at_air();
            // No frame ends while the results are read.
            const preemption = fake.controls.preemption;
            fake.controls.preemption = null;
            try results.judge();
            fake.controls.preemption = preemption;
            if (!self.own.active) break;
            // An own transmit goes on beside the frames.
            if (fake.now() > limit) return error.NoTerminal;
            fake.run_for(100);
        }
        try results.finish();
        try fake.check();
    }

    /// When every result has to be there, if that is still to come.
    fn due(self: *const Model) ?u64 {
        var until: u64 = 0;
        const all = fake.heard();
        for (all[self.judged..], self.judged..) |*heard, i| {
            const over = @max(heard.over_at orelse return fake.now() + 100, self.unmasked_at);
            // One completion for two ACKs settles the first of them.
            const settled = i == 0 or heard.acked_in == null or all[i - 1].acked_in != heard.acked_in;
            until = @max(until, over + @as(u64, if (heard.pause_unclear or !settled) unclear_us else result_us));
        }
        return if (until > fake.now()) until else null;
    }

    /// No counter comes twice, below a floor or after a higher one.
    fn look_at_air(self: *Model) !void {
        for (fake.air()) |*sent| {
            if (sent.start <= self.air_seen or sent.end == null) continue;
            self.air_seen = sent.start;
            if (!sent.whole()) continue;
            const used = try used_by(sent.bytes()) orelse continue;
            for (self.unseen[0..self.unseen_len]) |spent| if (std.meta.eql(spent, used)) return error.CounterUsedAgain;
            if (sent.kind == .frame) {
                // The place of a counter that was written too late.
                if (used.counter == 0) continue;
                // A retry.
                if (std.mem.eql(u8, sent.bytes(), self.own_bytes[0..self.own_len])) continue;
                self.own_len = sent.bytes().len;
                @memcpy(self.own_bytes[0..self.own_len], sent.bytes());
                if (used.counter < self.own_floor) return error.CounterBelowFloor;
            } else {
                const acked = for (fake.heard()) |*frame| {
                    if (frame.ack_start == sent.start) break frame;
                } else return error.AckForNothing;
                if (used.counter < self.frame_of(acked).floor) return error.CounterBelowFloor;
            }
            const highest = &self.highest[used.index];
            if (highest.*) |before| if (used.counter <= before) return error.CounterUsedAgain;
            highest.* = used.counter;
        }
    }

    fn frame_of(self: *const Model, heard: *const fake.Heard) *const Frame {
        for (self.frames[0..self.frames_len]) |*frame| if (frame.bytes().ptr == heard.frame.bytes.ptr) return frame;
        for (&self.answers) |*frame| if (frame.bytes().ptr == heard.frame.bytes.ptr) return frame;
        unreachable;
    }

    /// The driver says that a counter is spent. No frame or ACK has it later.
    fn note_unseen(self: *Model, used: Used) !void {
        for (fake.air()) |*sent| {
            if (sent.whole()) if (try used_by(sent.bytes())) |other| if (std.meta.eql(other, used)) return error.WrongCounter;
        }
        self.unseen[self.unseen_len] = used;
        self.unseen_len += 1;
    }

    /// The key of our own frame. Only the present one and the one before are kept.
    fn key_is_gone(self: *const Model) bool {
        return self.key_index > self.own.index + 1;
    }

    /// Whether the ACK may have had this Pending bit: the settings from the end
    /// of the frame until the ACK say so.
    fn may_have_pending(self: *const Model, heard: *const fake.Heard, pending: bool) !bool {
        const header = try mac.frame.parse(heard.frame.bytes);
        const end = heard.frame.end();
        const matches = self.matches[0..self.matches_len];
        for (matches, 0..) |*made, i| {
            const until = if (i + 1 == matches.len) std.math.maxInt(u64) else matches[i + 1].returned;
            if (made.called > heard.ack_start.? or until < end) continue;
            if (mac.frame.frame_pending(&header, heard.frame.bytes, made.waiting.enabled, made.waiting.child) == pending) return true;
        }
        // RAIL has begun the ACK before the driver could tell.
        return !pending and is_late(heard);
    }

    /// The driver was held back until it could not prevent the ACK any more.
    fn is_late(heard: *const fake.Heard) bool {
        const asked_at = heard.asked_at orelse return false;
        return asked_at + answer_us >= heard.frame.end();
    }

    const Verdict = struct { accepted: bool = false, refused: bool = false };

    /// What the settings that counted at the end of the frame say. Those of
    /// before and after count both for one that ended during the call. So does
    /// every later one after more changes than the driver remembers.
    fn verdict(self: *const Model, frame: *const Frame, end: u64) Verdict {
        if (frame.answers == .beacon) return .{ .accepted = true, .refused = true };
        var found: Verdict = .{};
        var later: usize = 0;
        const changes = self.changes[0..self.changes_len];
        for (changes) |*made| later += @intFromBool(made.returned + rules.timer_overdue_us >= end);
        const forgotten = later >= rules.delivery_changes;
        for (changes, 0..) |*made, i| {
            const until = if (i + 1 == changes.len) std.math.maxInt(u64) else changes[i + 1].returned;
            const counts = if (end < made.called) forgotten else end <= until;
            if (!counts) continue;
            const settings = &made.settings;
            const yes = if (frame.good) settings.accepts(frame) else settings.promiscuous and settings.bad_fcs;
            if (yes) found.accepted = true else found.refused = true;
        }
        return found;
    }
};

/// What the driver tells, in the order of the frames.
const Results = struct {
    model: *Model,
    event: ?Interface.Event = null,
    /// Errors that a merged frame has taken. An error does not name its frame,
    /// so it can be the one of a later frame.
    doubtful: u32 = 0,
    /// Those that a merged frame has not had yet. An error comes after every
    /// packet of its set.
    belated: u32 = 0,
    starts: [8]Interface.TxStarted = undefined,
    starts_len: usize = 0,
    /// The end of the SFD of an ACK that can only have ended our transmit.
    taken: ?u64 = null,

    /// The next result that is not about our own transmit.
    fn next(self: *Results) !?*const Interface.Event {
        while (self.event == null) {
            self.event = self.model.radio.poll() orelse return null;
            switch (self.event.?) {
                .tx_started => |started| {
                    self.starts[self.starts_len] = started;
                    self.starts_len += 1;
                    self.event = null;
                },
                .tx_done => |*done| {
                    if (!self.model.own.active) return error.TerminalWithoutTransmit;
                    try self.judge_transmit(done);
                    self.model.own.active = false;
                    self.event = null;
                },
                else => {},
            }
        }
        return &self.event.?;
    }

    fn finish(self: *Results) !void {
        errdefer std.debug.print("told {any}\n", .{self.event});
        if (try self.next() != null) return error.ResultWithoutFrame;
        if (self.taken) |sfd_end| if (self.model.own.acked_by != sfd_end) return error.NotDeliveredUnderItsSettings;
    }

    fn judge_transmit(self: *Results, done: *const Interface.TxDone) !void {
        const own = &self.model.own;
        const starts = self.starts[0..self.starts_len];
        var attempts: u16 = 0;
        var started: usize = 0;
        var last: ?*const fake.Transmission = null;
        var last_answer: ?*const fake.Heard = null;
        errdefer std.debug.print("{any}\n{any}\n{any}\nlast {any}\nanswer {any}\n", .{ own, starts, done, last, last_answer });
        for (fake.air()) |*sent| {
            if (sent.kind != .frame or sent.start < own.launched) continue;
            const end = sent.end orelse return error.TerminalTooEarly;
            if (last_answer != null) return error.RepeatedAfterItsAck;
            attempts += 1;
            last = sent;
            last_answer = self.acknowledged(sent);
            if (end - sent.start < shr_us) {
                // The driver knows when its stop has returned, not when that
                // took effect, and must not leave out a start.
                const is_close = own.stopped_at != null and (sent.cut_known_at orelse 0) >= sent.start + shr_us;
                if (is_close and started != starts.len and starts[started].attempt == attempts) started += 1;
                continue;
            }
            if (started == starts.len) return error.StartNotReported;
            const told = &starts[started];
            started += 1;
            if (told.attempt != attempts or told.timestamp_us.? != sent.start + shr_us + fake.clock_offset) return error.WrongStart;
        }
        if (started != starts.len) return error.StartInvented;
        if (done.timestamp_us.? != if (started == 0) 0 else starts[started - 1].timestamp_us.?) return error.WrongTime;

        try self.judge_header(done.sent_header, last);
        const good = if (last) |sent| sent.whole() and is_as_asked(own, sent) else false;
        // The commitment of a frame without CSMA can come too late for RAIL.
        const may_miss = self.model.preempts and !own.csma_ca and own.at == null;
        const fits = switch (done.status) {
            .sent => good and !own.asks,
            .acked => good and last_answer != null,
            .no_ack => good and own.asks and last_answer == null and attempts == own.retries + 1,
            .failed => (!good and (last != null or self.model.key_is_gone())) or
                (may_miss and last_answer == null and attempts <= own.retries),
            // The ACK can still come in while the call stops the radio.
            .aborted => own.stopped_at != null and (last_answer == null or !good or
                last_answer.?.frame.end() + event_us > own.stopped_at.?),
            .missed => own.at != null and last == null,
            .channel_access_failure => last_answer == null and !(own.at != null and last != null),
        };
        if (!fits) return error.WrongStatus;
        // Whatever the settings were in the meantime.
        if (done.status == .no_ack and self.was_answered()) return error.OwnAckTurnedAway;
        if ((done.ack != null) != (done.status == .acked)) return error.WrongAck;
        const ack = &(done.ack orelse return);
        try compare_reception(last_answer.?, ack);
        if (ack.ack_sent or ack.acked_with_frame_pending or ack.ack_security != null) return error.AckInvented;
        own.acked_by = last_answer.?.frame.sfd_end;
    }

    /// Whether RAIL has turned away an ACK for the present transmit.
    fn was_answered(self: *const Results) bool {
        for (fake.heard()) |*heard| {
            if (heard.outcome != .refused or heard.frame.sfd_end < self.model.own.launched) continue;
            const frame = self.model.frame_of(heard);
            if (frame.answers == .ours and frame.good) return true;
        }
        return false;
    }

    /// The ACK that the peer sent to this frame of ours, and that came in whole.
    fn acknowledged(self: *const Results, sent: *const fake.Transmission) ?*const fake.Heard {
        for (fake.heard()) |*heard| {
            const frame = self.model.frame_of(heard);
            if (frame.answers == .ours and frame.good and heard.outcome == .packet and
                heard.frame.sfd_end == sent.end.? + 192 + shr_us) return heard;
        }
        return null;
    }

    /// With its counter, and at the time that was asked for.
    fn is_as_asked(own: *const Own, sent: *const fake.Transmission) bool {
        if (std.mem.readInt(u32, sent.bytes()[10..14], .little) == 0) return false;
        const at = own.at orelse return true;
        const sfd_end = sent.start + shr_us + fake.clock_offset;
        return sfd_end >= at and sfd_end - at <= rules.tx_at_lateness_us;
    }

    /// `last` is what went on the air last.
    fn judge_header(self: *Results, told: ?[]const u8, last: ?*const fake.Transmission) !void {
        const header = told orelse {
            const sent = last orelse return;
            // The driver has no counter without a key, or takes none for a
            // frame that began while it was being stopped.
            const held_back = !sent.whole() or self.model.key_is_gone() or self.model.own.stopped_at != null;
            const unspent = !shows_counter(sent) and held_back;
            return if (unspent) {} else error.CounterNotReported;
        };
        const used: Used = .{ .index = header[14], .counter = std.mem.readInt(u32, header[10..14], .little) };
        if (used.index != self.model.own.index) return error.WrongCounter;
        if (last) |sent| if (shows_counter(sent)) {
            if (!std.mem.eql(u8, header, sent.bytes()[0..15])) return error.WrongCounter;
            return;
        };
        // A retry that was cut has the counter of the frame before.
        if (self.model.own_len != 0 and std.mem.eql(u8, header, self.model.own_bytes[0..15])) return;
        try self.model.note_unseen(used);
    }

    /// Whether the counter of our frame got on the air. Zero is the place of one
    /// that was written too late.
    fn shows_counter(sent: *const fake.Transmission) bool {
        const header_us = shr_us + rules.octet_us * (1 + 15);
        return sent.end.? - sent.start >= header_us and std.mem.readInt(u32, sent.bytes()[10..14], .little) != 0;
    }

    fn judge(self: *Results) !void {
        const model = self.model;
        const all = fake.heard();
        for (all[model.judged..], model.judged..) |*heard, i| {
            const merged = (i != 0 and share_a_set(&all[i - 1], heard)) or
                (i + 1 != all.len and share_a_set(heard, &all[i + 1]));
            errdefer std.debug.print("frame {}, {t}, ended {}, {any}, merged {}, told {any}\n", .{ heard.frame.bytes[2], heard.outcome, heard.frame.end(), heard.frame.bytes, merged, self.event });
            const frame = model.frame_of(heard);
            const said = model.verdict(frame, heard.frame.end());
            if (heard.outcome == .packet and (frame.good or !said.refused)) try self.skip_belated();
            if (heard.outcome == .bad_fcs and self.belated != 0) if (try self.next()) |told| {
                // That was the error of a frame before.
                if (told.* == .rx_error and told.rx_error == .aborted) {
                    self.belated -= 1;
                    self.event = null;
                }
            };
            const event = try self.next();
            const delivered = if (event) |told| told.* == .rx and is_told(heard, &told.rx) else false;
            const failed = if (event) |told| told.* == .rx_error else false;
            switch (heard.outcome) {
                .arriving => return error.StillInProgress,
                .filtered, .refused => {
                    if (delivered) return error.FilteredFrameDelivered;
                    if (heard.outcome == .filtered or !heard.cut_since) continue;
                    // The driver has ended reception too, and there is one event
                    // for both. Its result comes after the packets of the set.
                    if (failed and event.?.rx_error == .aborted) self.event = null else if (merged) self.belated += 1;
                    continue;
                },
                .aborted => if (failed) {
                    if (event.?.rx_error != .aborted and self.belated != 0) {
                        // That was the error of a frame before.
                        self.belated -= 1;
                        self.event = null;
                        if (try self.next()) |own| if (own.* != .rx_error) continue;
                    }
                    if (merged) self.doubtful += 1;
                    self.event = null;
                    continue;
                } else if (delivered) return error.AbortedFrameDelivered else continue,
                .bad_fcs => if (!failed) {
                    if (merged) self.belated += 1 else if (!self.redeem(false)) return error.NoResult;
                    continue;
                },
                .packet => {
                    // RAIL acknowledges more than the settings accept, and the
                    // driver was held back until it could not cancel that.
                    if (heard.ack_start != null and !delivered and !(Model.is_late(heard) and said.refused)) return error.AcknowledgedFrameLost;
                    if (frame.answers == .ours and frame.good) {
                        if (delivered and model.own.acked_by == heard.frame.sfd_end) return error.AckDelivered;
                        if (!delivered and !said.refused) {
                            self.taken = heard.frame.sfd_end;
                            continue;
                        }
                    }
                    if (delivered and !said.accepted) return error.DeliveredUnderOtherSettings;
                    if (!delivered and !said.refused) return error.NotDeliveredUnderItsSettings;
                    if (!delivered and frame.good) continue;
                    if (!delivered and !failed) return if (self.redeem(merged)) continue else error.NoResult;
                },
            }
            if (failed) {
                if (event.?.rx_error != .fcs and !merged) return error.WrongError;
                if (merged) self.doubtful += 1;
            } else {
                try self.compare(i, &event.?.rx);
                self.doubtful = 0;
            }
            self.event = null;
        }
        model.judged = all.len;
        try self.skip_belated();
        errdefer std.debug.print("told {any}\n", .{self.event});
        if (try self.next() != null) return error.ResultWithoutFrame;
    }

    fn skip_belated(self: *Results) !void {
        while (self.belated != 0) : (self.belated -= 1) {
            const event = try self.next() orelse return;
            if (event.* != .rx_error) return;
            self.event = null;
        }
    }

    fn redeem(self: *Results, merged: bool) bool {
        if (self.doubtful == 0) return false;
        self.doubtful -= 1;
        if (merged) self.belated += 1;
        return true;
    }

    /// RAIL has told of both in the same moment, with one bit where it had two
    /// events of a kind.
    fn share_a_set(one: *const fake.Heard, after: *const fake.Heard) bool {
        const begun = after.synced_in orelse return false;
        return begun <= @max(one.filtered_in orelse 0, one.ended_in orelse 0, one.acked_in orelse 0);
    }

    /// The peer repeats frames, so the octets alone do not say which one it is.
    fn is_told(heard: *const fake.Heard, told: *const Interface.RxFrame) bool {
        const same = std.mem.eql(u8, told.bytes, heard.frame.bytes);
        return same and told.timestamp_us.? == heard.frame.sfd_end + fake.clock_offset;
    }

    fn compare(self: *Results, index: usize, told: *const Interface.RxFrame) !void {
        const heard = &fake.heard()[index];
        try compare_reception(heard, told);
        const frame = self.model.frame_of(heard);
        const ack = for (fake.air()) |*sent| {
            if (sent.start == heard.ack_start) break sent;
        } else null;
        const whole = if (ack) |sent| sent.whole() else false;
        const pending = if (ack) |sent| sent.bytes()[0] & 0x10 != 0 else false;
        errdefer std.debug.print("ack {any}\n", .{ack});
        if (told.ack_sent and !whole) return error.AckInvented;
        if (whole and !told.ack_sent and !is_ambiguous(index)) return error.AckNotReported;
        if (told.acked_with_frame_pending != (told.ack_sent and pending)) return error.WrongPending;
        if (ack != null and !try self.model.may_have_pending(heard, pending)) return error.WrongPendingOnAir;

        const used = if (ack) |sent| try used_by(sent.bytes()) else null;
        const reported: ?Used = if (told.ack_security) |spent| .{ .index = spent.key_index, .counter = spent.frame_counter } else null;
        if (used) |spent| {
            if (!std.meta.eql(reported, spent)) return error.CounterNotReported;
        } else if (reported) |spent| {
            const enhanced = heard.frame.bytes[1] & 0x20 != 0;
            const wanted = enhanced and heard.frame.bytes[0] & 0x28 == 0x28 and told.fcs_ok;
            if (!wanted or spent.index != frame.key_index or spent.counter < frame.floor) return error.WrongCounter;
            try self.model.note_unseen(spent);
        }
    }

    /// Everything but the ACK.
    fn compare_reception(heard: *const fake.Heard, told: *const Interface.RxFrame) !void {
        const frame = &heard.frame;
        if (!is_told(heard, told)) return error.WrongFrame;
        if (told.fcs_ok != frame.fcs_ok or !std.mem.eql(u8, &told.fcs, &frame.fcs)) return error.WrongFcs;
        if (told.channel != frame.channel or told.rssi != frame.rssi) return error.WrongReception;
        if (told.lqi != frame.lqi) return error.WrongReception;
    }

    /// RAIL has told of several ACKs at once, and of one that was not sent. Or
    /// the driver paused ACKs, or resumed them, just when one of the frames
    /// ended, so it does not know which of them RAIL has answered.
    fn is_ambiguous(index: usize) bool {
        const heard = &fake.heard()[index];
        for (fake.heard(), 0..) |*other, i| {
            if (i == index or other.acked_in == null or other.acked_in != heard.acked_in) continue;
            if (other.ack_end == .aborted or other.pause_unclear or heard.pause_unclear) return true;
        }
        return false;
    }
};

fn run(seed: u64, varies: bool) !void {
    var generator: std.Random.DefaultPrng = .init(seed);
    var model: Model = undefined;
    try model.start(generator.random(), varies);
    errdefer std.debug.print("at {}\n", .{fake.now()});
    for (0..8) |_| {
        for (0..model.below(20)) |_| {
            if (fake.heard().len >= model.judged + most_unjudged - 1) break;
            try model.act();
        }
        try model.settle();
    }
    // The peer can still answer a transmit that has ended.
    fake.run_for(500);
    try model.settle();
    // Nothing is left behind that the next frame could meet.
    fake.controls = .{};
    model.unmask();
    model.radio.set_promiscuous(false);
    model.radio.set_pan_id(home);
    model.radio.set_short_address(1);
    try model.radio.set_rx_on_when_idle(true);
    fake.run_for(500);
    var last: Frame = .{ .to = .{ .short = 1 }, .good = true, .floor = 0 };
    last.put(&.{ 0x69, 0xa8, 0, home & 0xff, home >> 8, 1, 0, 2, 0, 0x0d, 7, 0, 0, 0, model.key_index, 1, 2, 3, 4, 5 });
    fake.hear(.{ .bytes = last.bytes(), .channel = channel, .sfd_end = fake.now() + 200 });
    fake.run_for(3_000);
    const event = model.radio.poll() orelse return error.NotWorking;
    if (event != .rx or !event.rx.ack_sent) return error.NotWorking;
    const counter = event.rx.ack_security.?.frame_counter;
    if (counter < model.floors[model.key_index]) return error.CounterBelowFloor;
    if (model.highest[model.key_index]) |before| if (counter <= before) return error.CounterUsedAgain;
    try model.radio.disable();
    if (model.radio.poll() != null) return error.ResultWithoutFrame;
    try model.driver.deinit();
    try fake.check();
}

test "every frame is judged by the settings of its end" {
    for (0..3_500) |seed| {
        errdefer std.debug.print("seed {}: {s}\n", .{ seed, fake.violation() orelse "" });
        try run(seed, true);
    }
}

// Orders of events that few seeds have.
test "rare orders of events" {
    for ([_]u64{ 6_095, 10_049, 14_071, 17_885, 28_347, 54_554, 98_887, 251_070, 587_998, 671_551, 1_711_549, 18_934_693 }) |seed| {
        errdefer std.debug.print("seed {}: {s}\n", .{ seed, fake.violation() orelse "" });
        try run(seed, false);
    }
}
