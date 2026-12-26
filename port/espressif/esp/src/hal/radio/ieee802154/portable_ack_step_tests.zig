//! Host tests of the ACK step in the reducer (esp-openthread.md proposal 17):
//! where it may run, how it ends, and what the settlement makes of it.
const std = @import("std");
const core = @import("portable_core.zig");
const enhanced_mac = @import("portable_enhanced.zig");
const ack_first = @import("portable_ack_first.zig");
const security = @import("security.zig");
const Radio = @import("drivers").base.IEEE802154_Radio;

const t = std.testing;
const State = core.State;
const TestMac = core.TestMac;
const Ticks = ack_first.Ticks;
const budget: Ticks = 128 * ack_first.ticks_per_us;
const entry: Ticks = enhanced_mac.irq_entry_allowance_us * ack_first.ticks_per_us;
const allowance: Ticks = ack_first.sample_allowance_us * ack_first.ticks_per_us;

pub const key_index = 7;
pub const first_counter = 9;
const keys: Radio.MacKeys = .{
    .index = key_index,
    .previous = @splat(1),
    .current = @splat(2),
    .next = @splat(3),
    .frame_counter = first_counter,
};

/// The receiver that holds the frame.
pub const Where = enum { receive, window, backoff };

/// The sample that finds the frame's END.
pub const Place = enum {
    /// The only sample of an interrupt.
    interrupt,
    /// A second dispatch under one mask.
    second,
    /// The decision sample of Sleep, and the guard before its STOP.
    decision,
    guard,
    /// The first sample of a park, and its guard.
    park,
    park_guard,

    fn is_first(place: Place) bool {
        return place == .interrupt or place == .park;
    }

    /// The time from this sample to the check of an ACK that is just on time.
    pub fn limit(place: Place) Ticks {
        return budget - if (place.is_first()) entry else allowance;
    }
};

const Cause = enum {
    none,
    late,
    aes_timeout,
    engine_mismatch,
    engine_stuck,
    clock,
    cut,
    level_4,
    unknown_key,
    exhausted_counter,

    fn outcome(cause: Cause) ack_first.Answer.Outcome {
        return switch (cause) {
            .none => .notified,
            .late, .aes_timeout, .engine_mismatch, .engine_stuck, .clock => .withheld,
            .cut, .level_4, .unknown_key, .exhausted_counter => .unanswered,
        };
    }

    fn applies(cause: Cause, where: Where, level: u3) bool {
        return switch (cause) {
            .none, .late, .clock => level != 4,
            .aes_timeout => level != 0 and level < 4,
            .engine_mismatch => level > 4,
            .engine_stuck => level < 4,
            // A backoff leaves no room for a queued TX.
            .cut => where != .backoff and level != 4,
            .level_4 => level == 4,
            .unknown_key, .exhausted_counter => level != 0 and level != 4,
        };
    }

    /// The settlement ends such a frame with a fault.
    fn faults(cause: Cause) bool {
        return cause == .clock or cause == .engine_stuck;
    }
};

pub fn request(out: *[125]u8, level: u3, index: u8) []const u8 {
    const head = [_]u8{ 0x61, 0xa8, 9, 0x34, 0x12, 1, 0, 2, 0 };
    @memcpy(out[0..head.len], &head);
    var len: usize = head.len;
    if (level != 0) {
        out[0] |= 8;
        out[len..][0..6].* = .{ 8 | @as(u8, level), 0, 0, 0, 0, index };
        len += 6;
    }
    out[len] = 7;
    len += 1;
    const mic = security.mic_len(level);
    @memset(out[len..][0..mic], 0x5a);
    return out[0 .. len + mic];
}

pub const legacy_poll = [_]u8{ 0x63, 0x88, 9, 0x34, 0x12, 1, 0, 2, 0, 4 };

pub const end: core.Evidence = .{ .bits = .{ .rx_end = true } };
pub const ack_done: core.Evidence = .{ .bits = .{ .our_ack = true } };

/// A receiver in one of its three phases.
pub const Bench = struct {
    state: State = .{ .installed = true, .phase = .I },
    mac: TestMac = .{ .now = 10_000 },

    pub fn start(self: *Bench, where: Where) !void {
        const state = &self.state;
        state.generations[0].filter = .{ .pan = 0x1234, .short = 1 };
        state.generations[0].idle = false;
        state.extension().timed.offered = true;
        try state.extension().security.keys.install(&keys);
        self.mac.begin_service();
        switch (where) {
            .receive => try self.call(&.{ .receive = 11 }),
            .window => {
                const at = self.mac.now + 5_000;
                try self.call(&.{ .receive_at = .{ .channel = 11, .start = at, .duration = 60_000 } });
                self.mac.now = at;
                self.mac.begin_service();
                state.dispatch_interrupt(&self.mac);
                try t.expect(state.window_arm());
            },
            .backoff => {
                const len = try state.stage_tx(&.{ 1, 8, 7, 0x34, 0x12, 1, 0 });
                try self.call(&.{ .tx = .{ .len = len, .channel = 11, .cca = true, .max_backoffs = 4, .retries = 0 } });
            },
        }
        try t.expectEqual(if (where == .backoff) core.Phase.B else .R, state.phase);
        try t.expect(state.data != null);
    }

    /// A receiver on channel 11 that keeps listening after a frame.
    fn listen_on(self: *Bench) !void {
        try self.start(.receive);
        try self.call(&.{ .setting = .{ .idle = true } });
    }

    pub fn call(self: *Bench, input: *const core.Call) !void {
        var event: ?Radio.Event = null;
        try t.expectEqual(core.Reply.ok, self.state.dispatch(&self.mac, input, &event));
    }

    pub fn receive(self: *Bench, frame: []const u8) void {
        self.state.rx_dma[0] = @intCast(frame.len + Radio.fcs_len);
        @memcpy(self.state.rx_dma[1..][0..frame.len], frame);
    }

    /// Bring the sample `found` to the driver at `place`.
    pub fn sample(self: *Bench, place: Place, found: core.Evidence) !void {
        const mac = &self.mac;
        mac.begin_service();
        switch (place) {
            .interrupt => {
                mac.service = found;
                self.state.dispatch_interrupt(mac);
            },
            .second => {
                self.state.dispatch_interrupt(mac);
                mac.service = found;
                self.state.dispatch_interrupt(mac);
            },
            .decision, .guard => {
                mac.park_ack = ack_done;
                if (place == .decision) mac.decision = found else mac.guard = found;
                var event: ?Radio.Event = null;
                _ = self.state.dispatch(mac, &.sleep, &event);
            },
            .park, .park_guard => if (core.parking_enabled) {
                mac.park_ack = ack_done;
                if (place == .park) mac.service = found else mac.guard = found;
                _ = self.state.park(mac, mac.now + 20_000) catch {};
            },
        }
    }

    /// The end of an ACK that an interrupt has sent.
    pub fn finish_ack(self: *Bench) void {
        if (self.state.phase != .A) return;
        self.mac.begin_service();
        self.mac.service = ack_done;
        self.state.dispatch_interrupt(&self.mac);
    }

    /// The receiver listens on `channel`, answers a frame there, and then
    /// listens on as before.
    fn answers(self: *Bench, channel: u8) !void {
        const notifies = self.mac.ack_notifies;
        var storage: [125]u8 = undefined;
        for (0..2) |i| {
            try t.expectEqual(core.Phase.R, self.state.phase);
            try t.expectEqual(channel, self.state.data.?.channel);
            try t.expectEqual(channel, self.mac.last_rx_channel);
            if (i != 0) return;
            self.receive(request(&storage, 5, key_index));
            try self.sample(.interrupt, end);
            try t.expectEqual(core.Phase.A, self.state.phase);
            self.finish_ack();
            try t.expectEqual(notifies + 1, self.mac.ack_notifies);
            try t.expect((try self.drain()).frame.?.ack_sent);
        }
    }

    const Received = struct { frame: ?Radio.RxFrame = null, fault: bool = false };

    pub fn drain(self: *Bench) !Received {
        var received: Received = .{};
        while (true) {
            var event: ?Radio.Event = null;
            _ = self.state.dispatch(&self.mac, &.{ .poll = .drain }, &event);
            switch (event orelse return received) {
                .rx => |frame| {
                    try t.expectEqual(null, received.frame);
                    received.frame = frame;
                },
                .fault => received.fault = true,
                else => {},
            }
        }
    }

    fn next_counter(self: *Bench) u32 {
        return self.state.extension().security.keys.lookup(key_index).?.next;
    }
};

fn run(where: Where, place: Place, level: u3, cause: Cause) !void {
    errdefer std.debug.print("{t} {t} level {d} {t}\n", .{ where, place, level, cause });
    var bench: Bench = .{};
    try bench.start(where);
    const mac = &bench.mac;
    var storage: [125]u8 = undefined;
    bench.receive(request(&storage, level, if (cause == .unknown_key) key_index + 9 else key_index));
    mac.ack_delay_ticks = place.limit();
    switch (cause) {
        .none, .level_4, .unknown_key => {},
        .late => mac.ack_delay_ticks += 1,
        .aes_timeout => mac.mic_timeout = true,
        .engine_mismatch => mac.security_bank.mismatch = .SEC_EXTEND_ADDRESS1,
        .engine_stuck => mac.security_bank.enable_stuck = true,
        .clock => mac.clock_injection = .ack_check,
        .cut => {
            const len = try bench.state.stage_tx(&.{ 1, 8, 7, 0x34, 0x12, 1, 0 });
            try bench.call(&.{ .tx = .{ .len = len, .channel = 11, .cca = false, .max_backoffs = 0, .retries = 0, .timed = mac.now + 1_200 } });
        },
        .exhausted_counter => bench.state.extension().security.keys.lookup(key_index).?.next = std.math.maxInt(u32),
    }
    const counter = bench.next_counter();
    const stops = mac.stop_count;
    const checks = mac.witness.clean;
    try bench.sample(place, end);
    const outcome = cause.outcome();
    try t.expectEqual(null, mac.witness.failure);
    // An unsecured ACK with the engine stuck ends before any call of the step's own.
    if (outcome != .unanswered and (level != 0 or cause != .engine_stuck)) try t.expect(mac.witness.clean > checks);
    try t.expectEqual(@intFromBool(outcome == .notified), mac.ack_notifies);
    // The key leaves the AES block with the step, whatever its end.
    try t.expectEqual(@intFromBool(level != 0 and level < 4 and outcome != .unanswered), mac.aes_loads);
    try t.expect(!mac.aes_loaded);
    // An ACK that the MAC still waits for is retired by STOP.
    if (outcome != .notified and !cause.faults()) try t.expect(mac.stop_count > stops);
    if (place.is_first() and place == .interrupt and outcome == .notified) {
        try t.expectEqual(core.Phase.A, bench.state.phase);
        try t.expectEqual(stops, mac.stop_count);
        try t.expectEqual(level > 4, mac.security_bank.control.enabled);
    }
    bench.finish_ack();
    const received = try bench.drain();
    const frame = received.frame orelse return error.FrameLost;
    try t.expectEqual(outcome == .notified, frame.ack_sent);
    try t.expectEqual(cause.faults(), received.fault);
    const spent = level != 0 and outcome != .unanswered;
    try t.expectEqual(counter + @intFromBool(spent), bench.next_counter());
    if (spent) {
        const used = frame.ack_security orelse return error.CounterNotReported;
        try t.expectEqual(first_counter, used.frame_counter);
        try t.expectEqual(key_index, used.key_index);
    } else try t.expectEqual(null, frame.ack_security);
    try t.expect(!mac.security_bank.control.enabled);
    try t.expect(!bench.state.own_ack_dma_live);
}

fn run_all(causes: []const Cause) !void {
    for (std.enums.values(Where)) |where| for (std.enums.values(Place)) |place| {
        if (!core.parking_enabled and (place == .park or place == .park_guard)) continue;
        for (0..8) |level| for (causes) |cause| {
            if (cause.applies(where, @intCast(level))) try run(where, place, @intCast(level), cause);
        };
    };
}

test "nothing precedes the notify of an enhanced ACK" {
    if (!core.enhanced) return error.SkipZigTest;
    // The register fixture makes the same check on every ACK of the matrix.
    try run_all(&.{ .none, .late });
}

test "every cause that withholds an ACK reports the counter it took" {
    if (!core.enhanced) return error.SkipZigTest;
    try run_all(&.{ .late, .aes_timeout, .engine_mismatch, .engine_stuck, .clock });
}

test "an ACK without a counter spends none" {
    if (!core.enhanced) return error.SkipZigTest;
    try run_all(&.{ .cut, .level_4, .unknown_key, .exhausted_counter });
}

test "every ACK that loaded the AES key wipes it" {
    if (!core.enhanced) return error.SkipZigTest;
    for (1..4) |level| for (std.enums.values(Cause)) |cause| {
        if (!cause.applies(.receive, @intCast(level))) continue;
        for (std.enums.values(Place)) |place| {
            if (!core.parking_enabled and (place == .park or place == .park_guard)) continue;
            try run(.receive, place, @intCast(level), cause);
        }
    };
}

/// One settlement of `sampled`, up to the batch and its clear.
const Settled = struct {
    out: core.Actions = .{},

    fn init(bench: *Bench, sampled: core.Evidence) !Settled {
        var self: Settled = .{};
        bench.mac.begin_service();
        bench.mac.service = sampled;
        const evidence = bench.mac.read(&bench.state, .service);
        _ = bench.state.settle(&bench.mac, &evidence, &self.out, .live, null);
        try t.expect(self.out.len != 0 and self.out.items[0] == .clear);
        return self;
    }
};

test "an abort latched after the ACK step survives the settlement" {
    if (!core.enhanced) return error.SkipZigTest;
    const Bits = core.Bits;
    const Late = struct { name: []const u8, evidence: core.Evidence, sampled: core.Evidence };
    const restart: core.Evidence = .{ .bits = .{ .rx_end = true, .rx_abort = true }, .rx_reason = 9 };
    const cases = [_]Late{
        .{ .name = "18", .evidence = .{ .bits = .{ .rx_abort = true }, .rx_reason = 18 }, .sampled = restart },
        .{ .name = "19", .evidence = .{ .bits = .{ .rx_abort = true }, .rx_reason = 19 }, .sampled = restart },
        .{ .name = "SFD", .evidence = .{ .bits = .{ .rx_sfd = true } }, .sampled = .{ .bits = .{ .rx_end = true, .rx_sfd = true } } },
        .{ .name = "END", .evidence = .{ .bits = .{ .rx_sfd = true, .rx_end = true } }, .sampled = .{ .bits = .{ .rx_end = true, .rx_sfd = true } } },
    };
    for (cases) |case| for ([_]bool{ true, false }) |held| for ([_]u3{ 0, 2, 5 }) |level| for ([_]bool{ true, false }) |late| {
        errdefer std.debug.print("{s} held {} level {d} late {}\n", .{ case.name, held, level, late });
        var bench: Bench = .{};
        try bench.start(.receive);
        const mac = &bench.mac;
        var storage: [125]u8 = undefined;
        bench.receive(request(&storage, level, key_index));
        mac.ack_delay_ticks = Place.interrupt.limit() + @intFromBool(late);
        mac.latched_after_ack = case.evidence;
        var sampled = if (held) case.sampled else end;
        sampled.bits.wake = true;
        sampled.bits.deadline = true;
        var settled: Settled = try .init(&bench, sampled);
        try t.expectEqual(@intFromBool(!late), mac.ack_notifies);
        // The settlement clears what the step left to it, and no more.
        try t.expectEqual(Bits{ .wake = true, .deadline = true }, settled.out.items[0].clear);
        mac.apply(&bench.state, settled.out.items[0..1]);
        try t.expectEqual(case.evidence.bits, mac.service.bits);
        if (late) continue;

        // The next service ends A with what came after the notify.
        try t.expectEqual(core.Phase.A, bench.state.phase);
        settled = try .init(&bench, mac.service);
        mac.apply(&bench.state, settled.out.slice());
        const received = try bench.drain();
        try t.expect(!received.frame.?.ack_sent);
        // Only an engine can refuse the ACK with 19, and a successor's SFD
        // or END leaves the ACK in doubt.
        const ends_quietly = case.evidence.rx_reason == 18 or (case.evidence.rx_reason == 19 and level == 5);
        try t.expectEqual(!ends_quietly, received.fault);
        if (level != 0) try t.expectEqual(first_counter, received.frame.?.ack_security.?.frame_counter);
    };
}

test "our ACK leaves the windows to its terminal" {
    if (!core.enhanced) return error.SkipZigTest;
    const Boundary = enum { start, end };
    // Whether the deadline falls due at the section that enters A, later in
    // A, or not before the terminal.
    for (std.enums.values(Boundary)) |boundary| for ([_]enum { entry, during, terminal }{ .entry, .during, .terminal }) |when| {
        errdefer std.debug.print("{t} due at {t}\n", .{ boundary, when });
        var bench: Bench = .{};
        const mac = &bench.mac;
        const state = &bench.state;
        try bench.start(if (boundary == .end) .window else .receive);
        if (boundary == .start) try bench.call(&.{ .receive_at = .{ .channel = 12, .start = mac.now + 10_000, .duration = 5_000 } });
        const timed = &state.extension().timed;
        const due = mac.deadline.?;
        const arms = mac.deadline_arms;
        const clears = mac.deadline_clears;
        var storage: [125]u8 = undefined;
        bench.receive(request(&storage, 5, key_index));
        mac.now = if (when == .entry) due else due - 1_000;
        try bench.sample(.interrupt, end);
        try t.expectEqual(core.Phase.A, state.phase);
        // The section that enters A leaves a due level latched.
        try t.expectEqual(due, mac.deadline);
        if (when != .terminal) {
            mac.now = due;
            for (0..3) |_| {
                mac.begin_service();
                state.dispatch_interrupt(mac);
                // The next one ends it, once.
                try t.expectEqual(core.Phase.A, state.phase);
                try t.expectEqual(null, mac.deadline);
                try t.expectEqual(clears + 1, mac.deadline_clears);
                try t.expectEqual(0, mac.clocks);
            }
        }
        try t.expectEqual(arms, mac.deadline_arms);
        try t.expectEqual(boundary == .end, timed.current != null);

        mac.now = @max(mac.now, due);
        bench.finish_ack();
        try t.expectEqual(null, mac.witness.failure);
        if (boundary == .start) {
            try t.expectEqual(12, timed.current.?.channel);
            try t.expectEqual(timed.current.?.end, mac.deadline.?);
            try t.expect(mac.deadline_arms > arms);
        } else {
            try t.expectEqual(null, timed.current);
            try t.expectEqual(core.Phase.I, state.phase);
            try t.expectEqual(null, mac.deadline);
        }
    };
}

test "what a call records during our ACK gets its deadline from the terminal" {
    if (!core.enhanced) return error.SkipZigTest;
    // The queued TX launches after the ACK, or its far stage passes in it.
    for ([_]enum { window, launched, missed }{ .window, .launched, .missed }) |end_of| {
        errdefer std.debug.print("{t}\n", .{end_of});
        const window = end_of == .window;
        var bench: Bench = .{};
        const mac = &bench.mac;
        try bench.start(.receive);
        var storage: [125]u8 = undefined;
        bench.receive(request(&storage, 5, key_index));
        try bench.sample(.interrupt, end);
        const len = try bench.state.stage_tx(&.{ 1, 8, 7, 0x34, 0x12, 1, 0 });
        const timed = &bench.state.extension().timed;
        mac.begin_service();
        try bench.call(if (window)
            &.{ .receive_at = .{ .channel = 12, .start = mac.now + 20_000, .duration = 5_000 } }
        else
            &.{ .tx = .{ .len = len, .channel = 11, .cca = true, .max_backoffs = 4, .retries = 0, .timed = mac.now + @as(u64, if (end_of == .missed) 2_000 else 20_000) } });
        try t.expectEqual(core.Phase.A, bench.state.phase);
        try t.expectEqual(0, mac.deadline_arms);
        // One CCA at the launch.
        if (!window) try t.expectEqual(0, timed.queued.?.request.max_backoffs);
        if (end_of == .missed) {
            mac.now += 1_900;
            mac.begin_service();
            bench.state.dispatch_interrupt(mac);
            try t.expectEqual(core.Phase.A, bench.state.phase);
            try t.expectEqual(0, mac.clocks);
            try t.expect(timed.queued != null);
            bench.finish_ack();
            try t.expectEqual(null, timed.queued);
            try t.expectEqual(0, mac.deadline_arms);
            try t.expectEqual(0, mac.timed_launches);
            continue;
        }
        bench.finish_ack();
        try t.expectEqual(1, mac.deadline_arms);
        mac.now = mac.deadline.?;
        mac.begin_service();
        bench.state.dispatch_interrupt(mac);
        try t.expectEqual(@intFromBool(!window), mac.timed_launches);
        try t.expectEqual(window, timed.current != null);
    }
}

test "a frame that fails its check is refused as a timed TX in A" {
    if (!core.enhanced) return error.SkipZigTest;
    var bench: Bench = .{};
    try bench.start(.receive);
    var storage: [125]u8 = undefined;
    bench.receive(request(&storage, 5, key_index));
    try bench.sample(.interrupt, end);
    // An ACK with a sequence number only has three octets.
    const len = try bench.state.stage_tx(&.{ 2, 0, 7, 0 });
    var event: ?Radio.Event = null;
    const reply = bench.state.dispatch(&bench.mac, &.{ .tx = .{ .len = len, .channel = 11, .cca = false, .max_backoffs = 0, .retries = 0, .timed = bench.mac.now + 20_000 } }, &event);
    try t.expectEqual(core.Reply{ .failure = error.InvalidFrame }, reply);
    try t.expectEqual(null, bench.state.extension().timed.queued);
}

test "a frame that fails its check is refused as an untimed TX" {
    if (!core.enhanced) return error.SkipZigTest;
    const invalid = [_][]const u8{
        // An ACK with a sequence number only has three octets.
        &.{ 2, 0, 7, 0 },
        // Version 2 with a cut address, and with a cut security header.
        &.{ 0x61, 0xa8, 9, 0x34, 0x12, 1 },
        &.{ 0x69, 0xa8, 9, 0x34, 0x12, 1, 0, 2, 0, 0x0d, 0, 0 },
    };
    for (invalid) |frame| for ([_]bool{ false, true }) |cca| {
        errdefer std.debug.print("{any} cca {}\n", .{ frame, cca });
        var bench: Bench = .{};
        try bench.listen_on();
        const arm = bench.state.arm;
        const len = try bench.state.stage_tx(frame);
        var event: ?Radio.Event = null;
        const reply = bench.state.dispatch(&bench.mac, &.{ .tx = .{ .len = len, .channel = 11, .cca = cca, .max_backoffs = 0, .retries = 0 } }, &event);
        try t.expectEqual(core.Reply{ .failure = error.InvalidFrame }, reply);
        try t.expectEqual(null, bench.state.tx);
        try t.expectEqual(0, bench.mac.tx_commands);
        // The receiver goes on as it was, and takes the next request.
        try t.expectEqual(core.Phase.R, bench.state.phase);
        try t.expectEqual(arm, bench.state.arm);
        try bench.answers(11);
    };
}

/// Where a call meets the ACK that the driver owes.
const Owed = enum { on_air, service, decision, guard };

test "an energy scan waits for our ACK and hands the receiver back" {
    if (!core.enhanced) return error.SkipZigTest;
    const scan: core.Call = .{ .scan = .{ .channel = 15, .duration = 3_500 } };
    for (std.enums.values(Owed)) |owed| {
        errdefer std.debug.print("{t}\n", .{owed});
        var bench: Bench = .{};
        const mac = &bench.mac;
        const state = &bench.state;
        try bench.listen_on();
        var storage: [125]u8 = undefined;
        bench.receive(request(&storage, 5, key_index));
        mac.begin_service();
        switch (owed) {
            .on_air => try bench.sample(.interrupt, end),
            .service => mac.service = end,
            .decision => mac.decision = end,
            .guard => mac.guard = end,
        }
        var event: ?Radio.Event = null;
        try t.expectEqual(core.Reply{ .failure = error.Busy }, state.dispatch(mac, &scan, &event));
        try t.expectEqual(core.Phase.A, state.phase);
        try t.expectEqual(1, mac.ack_notifies);
        try t.expectEqual(core.Role.own_ack, state.timers[@backingInt(core.Timer.terminal)].role);
        bench.finish_ack();
        try t.expect((try bench.drain()).frame.?.ack_sent);
        try t.expectEqual(0, mac.ed_starts);

        try bench.call(&scan);
        while (state.phase == .M) {
            mac.now = mac.ed_started_at + 146 + mac.ed_last.?.duration;
            try bench.sample(.interrupt, .{ .bits = .{ .ed_end = true }, .peak = -60 });
        }
        try t.expectEqual(3, mac.ed_starts);
        try bench.answers(11);
    }
}

test "the compare of a scan hold that Sleep ended does not end our ACK" {
    if (!core.enhanced or !TestMac.coex_recovery) return error.SkipZigTest;
    const terminal = @backingInt(core.Timer.terminal);
    var bench: Bench = .{};
    const mac = &bench.mac;
    const state = &bench.state;
    try bench.listen_on();
    try bench.call(&.{ .scan = .{ .channel = 15, .duration = 20_000 } });
    try bench.sample(.interrupt, .{ .bits = .{ .rx_abort = true }, .rx_reason = 26 });
    try t.expectEqual(core.Role.scan_hold, state.timers[terminal].role);
    const hold = state.timers[terminal];
    mac.service = .{};
    try bench.call(&.sleep);
    try bench.call(&.{ .receive = 11 });
    var storage: [125]u8 = undefined;
    bench.receive(request(&storage, 5, key_index));
    mac.now = hold.target - 10;
    try bench.sample(.interrupt, end);
    const own = state.timers[terminal];
    try t.expectEqual(core.Role.own_ack, own.role);
    mac.now = hold.target + 1;
    try bench.sample(.interrupt, .{ .bits = .{ .watchdog = true }, .timer1 = hold.generation });
    try t.expectEqual(core.Phase.A, state.phase);
    try t.expectEqual(own, state.timers[terminal]);
    try t.expectEqual(1, mac.ed_starts);
    bench.finish_ack();
    const received = try bench.drain();
    try t.expect(received.frame.?.ack_sent and !received.fault);
    try bench.answers(11);
}

test "a window that waited for a scan ends behind our ACK" {
    if (!core.enhanced) return error.SkipZigTest;
    var bench: Bench = .{};
    const mac = &bench.mac;
    const state = &bench.state;
    try bench.start(.receive);
    try bench.call(&.sleep);
    const start = mac.now + 1_500;
    try bench.call(&.{ .receive_at = .{ .channel = 12, .start = start, .duration = 10_000 } });
    try bench.call(&.{ .scan = .{ .channel = 15, .duration = 3_500 } });
    while (state.phase == .M) {
        mac.now = mac.ed_started_at + 146 + mac.ed_last.?.duration;
        try bench.sample(.interrupt, .{ .bits = .{ .ed_end = true }, .peak = -60 });
    }
    try t.expect(state.window_arm());
    try t.expectEqual(start + 10_000, mac.deadline.?);
    var storage: [125]u8 = undefined;
    bench.receive(request(&storage, 5, key_index));
    mac.now = mac.deadline.? - 100;
    try bench.sample(.interrupt, end);
    mac.now += 200;
    try bench.sample(.interrupt, .{});
    try t.expectEqual(core.Phase.A, state.phase);
    try t.expectEqual(null, mac.deadline);
    bench.finish_ack();
    try t.expectEqual(core.Phase.I, state.phase);
    try t.expectEqual(null, state.extension().timed.current);
    try t.expect((try bench.drain()).frame.?.ack_sent);
}

test "the receiver that follows a TX answers a frame and listens on" {
    if (!core.enhanced) return error.SkipZigTest;
    // The TX ends before the frame, or its time passes while our ACK is on air.
    for ([_]enum { sent, missed, superseded, slept }{ .sent, .missed, .superseded, .slept }) |end_of| {
        errdefer std.debug.print("{t}\n", .{end_of});
        var bench: Bench = .{};
        const mac = &bench.mac;
        const state = &bench.state;
        try bench.listen_on();
        const len = try state.stage_tx(&.{ 1, 8, 7, 0x34, 0x12, 1, 0 });
        var tx: core.Call = .{ .tx = .{ .len = len, .channel = 15, .cca = false, .max_backoffs = 0, .retries = 0, .receive_after = true } };
        if (end_of == .sent) {
            try bench.call(&tx);
            try bench.sample(.interrupt, .{ .bits = .{ .tx_end = true } });
            try bench.answers(15);
            try bench.answers(15);
            continue;
        }
        var storage: [125]u8 = undefined;
        bench.receive(request(&storage, 5, key_index));
        try bench.sample(.interrupt, end);
        tx.tx.timed = mac.now + 2_000;
        try bench.call(&tx);
        try t.expectEqual(core.Phase.A, state.phase);
        if (end_of == .superseded) try bench.call(&.{ .setting = .{ .idle = false } });
        if (end_of == .slept) {
            mac.park_ack = ack_done;
            try bench.call(&.sleep);
            try t.expectEqual(core.Phase.I, state.phase);
            try t.expectEqual(null, state.data);
            continue;
        }
        mac.now += 1_900;
        try bench.sample(.interrupt, .{});
        // Neither the end of the TX nor its receiver comes before the ACK's end.
        try t.expectEqual(core.Phase.A, state.phase);
        try t.expectEqual(11, state.data.?.channel);
        bench.finish_ack();
        try t.expect((try bench.drain()).frame.?.ack_sent);
        try t.expectEqual(0, mac.timed_launches);
        if (end_of == .missed) try bench.answers(15) else try t.expectEqual(core.Phase.I, state.phase);
    }
}

test "a step that hands over no ACK leaves every sampled latch to the settlement" {
    if (!core.enhanced) return error.SkipZigTest;
    const sampled: core.Evidence = .{ .bits = .{ .rx_end = true, .rx_sfd = true, .rx_abort = true, .wake = true, .deadline = true }, .rx_reason = 9 };
    for ([_]Cause{ .aes_timeout, .unknown_key, .level_4 }) |cause| {
        var bench: Bench = .{};
        try bench.start(.receive);
        var storage: [125]u8 = undefined;
        bench.receive(request(&storage, if (cause == .level_4) 4 else 2, if (cause == .unknown_key) key_index + 9 else key_index));
        bench.mac.mic_timeout = cause == .aes_timeout;
        const settled: Settled = try .init(&bench, sampled);
        try t.expectEqual(sampled.bits, settled.out.items[0].clear);
        try t.expectEqual(0, bench.mac.ack_notifies);
    }
}

test "an END late in a park's wait is answered on time" {
    if (comptime !(core.enhanced and core.parking_enabled)) return error.SkipZigTest;
    const us = ack_first.ticks_per_us;
    const Poll = TestMac.Poll;
    const begin: Ticks = 10_000 * us;
    const found: core.Bits = .{ .rx_end = true };
    const Case = struct { polls: []const Poll, previous: Ticks };
    const cases = [_]Case{
        // After most of the wait. The age counts from the last poll without it.
        .{ .polls = &.{ .{ .at = begin + 100 * us }, .{ .at = begin + 900 * us }, .{ .at = begin + 901 * us, .bits = found } }, .previous = begin + 900 * us },
        // The first poll shows it: the guard before the wait is the previous sample.
        .{ .polls = &.{.{ .at = begin + 20 * us, .bits = found }}, .previous = begin },
        .{ .polls = &.{ .{ .at = begin + 700 * us }, .{ .at = begin + 710 * us, .bits = .{ .rx_end = true, .rx_sfd = true } } }, .previous = begin + 700 * us },
    };
    for (cases, 0..) |case, i| for ([_]bool{ false, true }) |legacy| for ([_]bool{ false, true }) |late| {
        errdefer std.debug.print("case {d} legacy {} late {}\n", .{ i, legacy, late });
        var bench: Bench = .{};
        try bench.start(.receive);
        const mac = &bench.mac;
        var storage: [125]u8 = undefined;
        bench.receive(if (legacy) &legacy_poll else request(&storage, 5, key_index));
        const last = case.polls[case.polls.len - 1].at;
        mac.ack_delay_ticks = budget - allowance - (last - case.previous) + @intFromBool(late);
        mac.set_ticks(begin);
        mac.begin_service();
        mac.guard = .{ .rx_owned = true };
        mac.polls = case.polls;
        mac.park_ack = ack_done;
        _ = try bench.state.park(mac, mac.now + 20_000);
        try t.expectEqual(0, mac.polls.len);
        try t.expectEqual(null, mac.witness.failure);
        try t.expectEqual(@intFromBool(!late and !legacy), mac.ack_notifies);
        try t.expectEqual(@intFromBool(!late and legacy), mac.pending_writes);
        const received = try bench.drain();
        // The MAC sends a legacy ACK by itself, with pending clear when the
        // bit was too late.
        try t.expectEqual(legacy or !late, received.frame.?.ack_sent);
        try t.expectEqual(legacy and !late, received.frame.?.acked_with_frame_pending);
        try t.expect(!received.fault);
    };
    // A poll that shows only ACK_TX_DONE or RX_ABORT ends the wait and is
    // recorded. It dates an END of the turn that follows it.
    for ([_]core.Bits{ .{ .our_ack = true }, .{ .rx_abort = true } }) |bits| {
        var state: State = .{ .installed = true, .phase = .R };
        var mac: TestMac = .{ .polls = &.{.{ .at = begin + 50 * us, .bits = bits }} };
        mac.begin_service();
        _ = mac.read(&state, .service);
        mac.wait_park_progress(1_000_000);
        mac.set_ticks(begin + 60 * us);
        try t.expectEqual(begin + 50 * us - allowance, mac.read(&state, .service).extended.date);
    }
}

test "the pending bit of a legacy ACK is written at the notify's limit" {
    if (!core.enhanced) return error.SkipZigTest;
    for (std.enums.values(Where)) |where| for (std.enums.values(Place)) |place| for ([_]bool{ false, true }) |late| {
        if (!core.parking_enabled and (place == .park or place == .park_guard)) continue;
        errdefer std.debug.print("{t} {t} late {}\n", .{ where, place, late });
        var bench: Bench = .{};
        try bench.start(where);
        const mac = &bench.mac;
        bench.receive(&legacy_poll);
        mac.ack_delay_ticks = place.limit() + @intFromBool(late);
        try bench.sample(place, end);
        try t.expectEqual(null, mac.witness.failure);
        try t.expectEqual(0, mac.ack_notifies);
        try t.expectEqual(@intFromBool(!late), mac.pending_writes);
        // Without a source match table every poll is told to wait.
        try t.expectEqual(!late, mac.pending_bit);
        bench.finish_ack();
        const received = try bench.drain();
        try t.expect(received.frame.?.ack_sent and !received.fault);
        try t.expectEqual(!late, received.frame.?.acked_with_frame_pending);
    };
}

test "the step does nothing when one condition of its admission fails" {
    if (!core.enhanced) return error.SkipZigTest;
    const Condition = enum {
        stale_arm,
        idle,
        ack_wait,
        no_slot,
        no_end,
        dma_running,
        bad_crc,
        own_ack_done,
        second_sfd,
        abort,
        restart_while_receiving,
        failed_sample,
        clock_fault,
        coex_tx_abort_7,
        coex_tx_abort_18,
        busy_buffer,
        promiscuous,
        // And two that only look like them.
        first_sfd,
        restart,
    };
    for (std.enums.values(Condition)) |condition| for ([_]bool{ false, true }) |legacy| {
        errdefer std.debug.print("{t} legacy {}\n", .{ condition, legacy });
        var bench: Bench = .{};
        try bench.start(.receive);
        const state = &bench.state;
        const mac = &bench.mac;
        var storage: [125]u8 = undefined;
        bench.receive(if (legacy) &legacy_poll else request(&storage, 2, key_index));
        mac.service = end;
        var evidence = mac.read(state, .service);
        switch (condition) {
            .stale_arm => evidence.arm -%= 1,
            .idle => state.phase = .I,
            .ack_wait => state.phase = .A,
            .no_slot => state.data = null,
            .no_end => evidence.bits.rx_end = false,
            .dma_running => evidence.rx_dma_finished = false,
            .bad_crc => evidence.crc_good = false,
            .own_ack_done => evidence.bits.our_ack = true,
            .second_sfd, .first_sfd => {
                evidence.bits.rx_sfd = true;
                if (condition == .second_sfd) state.data.?.sfd = 9_000;
            },
            .abort => {
                evidence.bits.rx_abort = true;
                evidence.rx_reason = 3;
            },
            .restart, .restart_while_receiving => {
                evidence.bits.rx_abort = true;
                evidence.rx_reason = 9;
                evidence.rx_receiving = condition == .restart_while_receiving;
            },
            .failed_sample => evidence.failure = .producer_revocation,
            .clock_fault => mac.clock_fault = true,
            .coex_tx_abort_7, .coex_tx_abort_18 => {
                evidence.bits.tx_abort = true;
                evidence.tx_reason = if (condition == .coex_tx_abort_7) 7 else 18;
            },
            .busy_buffer => state.own_ack_dma_live = true,
            .promiscuous => state.generations[state.settings_index].filter.promiscuous = true,
        }
        const admitted = switch (condition) {
            .first_sfd, .restart => true,
            .coex_tx_abort_7, .coex_tx_abort_18 => !TestMac.coex_recovery,
            // A legacy ACK does not use the buffer.
            .busy_buffer => legacy,
            else => false,
        };
        mac.witness.sample(state);
        const batch: core.Actions = .{};
        mac.witness.watch(&batch);
        var answer: ack_first.Answer = .{};
        ack_first.answer(state, mac, &evidence, &answer);
        try t.expectEqual(null, mac.witness.failure);
        try t.expectEqual(if (admitted and !legacy) ack_first.Answer.Outcome.notified else .none, answer.outcome);
        try t.expectEqual(@intFromBool(admitted and !legacy), mac.ack_notifies);
        try t.expectEqual(@intFromBool(admitted and legacy), mac.pending_writes);
        try t.expectEqual(first_counter + @as(u32, @intFromBool(admitted and !legacy)), bench.next_counter());
        try t.expectEqual(admitted and !legacy, answer.cleared);
    };
}

test "a completion of an ACK that software never launched faults, wherever the END is found" {
    if (!core.enhanced) return error.SkipZigTest;
    const Kind = enum { legacy, unsecured, secured, unanswered };
    for (std.enums.values(Where)) |where| for (std.enums.values(Kind)) |kind| for (0..std.enums.values(Place).len + 1) |at| {
        const place: ?Place = if (at < std.enums.values(Place).len) @fromBackingInt(@intCast(at)) else null;
        if (!core.parking_enabled and (place == .park or place == .park_guard)) continue;
        // After STOP the MAC is back in RX, or the STOP has cut its next ACK.
        const reasons: []const u8 = if (place == null) &.{ 0, 1, 17 } else &.{0};
        for (reasons) |reason| {
            errdefer std.debug.print("{t} {t} at {?t} reason {d}\n", .{ where, kind, place, reason });
            var bench: Bench = .{};
            try bench.start(where);
            var storage: [125]u8 = undefined;
            bench.receive(switch (kind) {
                .legacy => &legacy_poll,
                .unsecured => request(&storage, 0, key_index),
                .secured => request(&storage, 5, key_index),
                .unanswered => request(&storage, 4, key_index),
            });
            const found: core.Evidence = .{ .bits = .{ .rx_end = true, .our_ack = true, .rx_abort = reason != 0 }, .rx_reason = reason };
            if (place) |live| try bench.sample(live, found) else {
                bench.mac.begin_service();
                bench.mac.final = found;
                var event: ?Radio.Event = null;
                _ = bench.state.dispatch(&bench.mac, &.sleep, &event);
            }
            const received = try bench.drain();
            const frame = received.frame orelse return error.FrameLost;
            try t.expectEqual(kind == .legacy, frame.ack_sent);
            try t.expectEqual(kind != .legacy, received.fault);
            try t.expect(!frame.acked_with_frame_pending);
            try t.expectEqual(null, frame.ack_security);
            try t.expectEqual(first_counter, bench.next_counter());
            try t.expectEqual(0, bench.mac.ack_notifies);
        }
    };
}

test "a withheld ACK wakes the foreground, even with a frame already in the queue" {
    if (!core.enhanced) return error.SkipZigTest;
    const Hook = struct {
        wakes: usize = 0,

        fn call(context: ?*anyopaque) void {
            const self: *@This() = @ptrCast(@alignCast(context.?));
            self.wakes += 1;
        }
    };
    for ([_]Cause{ .late, .unknown_key }) |cause| {
        var bench: Bench = .{};
        try bench.start(.receive);
        var hook: Hook = .{};
        // Idle reception, so that the end of a frame opens nothing for a caller.
        try bench.call(&.{ .setting = .{ .idle = true } });
        try bench.call(&.{ .notify = .{ .context = &hook, .call = Hook.call } });
        // A frame that asks for no ACK.
        bench.receive(&.{ 0x41, 0x88, 9, 0x34, 0x12, 1, 0, 2, 0, 4 });
        try bench.sample(.interrupt, end);
        // The software interrupt that the first frame has pended delivers it.
        const woken: core.Evidence = .{ .bits = .{ .wake = true } };
        try bench.sample(.interrupt, woken);
        const wakes = hook.wakes;
        try t.expectEqual(core.Phase.R, bench.state.phase);
        var storage: [125]u8 = undefined;
        bench.receive(request(&storage, 2, if (cause == .late) key_index else key_index + 9));
        bench.mac.ack_delay_ticks = Place.interrupt.limit() + 1;
        try bench.sample(.interrupt, end);
        try t.expectEqual(0, bench.mac.ack_notifies);
        try bench.sample(.interrupt, woken);
        try t.expectEqual(wakes + @intFromBool(cause == .late), hook.wakes);
    }
}
