//! Bounded sends for the coexistence bench control exchanges.
const std = @import("std");

const completion_us = 30_000;
pub const retirement_us = 2 * completion_us;

pub fn SendResult(comptime Terminal: type) type {
    return struct {
        terminal: ?Terminal = null,
        timed_out: bool = false,
        admission_busy: bool = false,
    };
}

/// Keep the blocking send's deadline and forward events from both of its wait phases.
pub fn send_blocking_observed(
    comptime Interface: type,
    radio: Interface,
    bytes: []const u8,
    channel: u8,
    observer: anytype,
) !Interface.TxDone {
    const Observer = @TypeOf(observer.*);
    const Callback = struct {
        fn receive(context: ?*anyopaque, event: Interface.Event) void {
            const target: *Observer = @ptrCast(@alignCast(context.?));
            target.observe(event);
        }
    };
    return radio.transmit_blocking(&.{
        .bytes = bytes,
        .channel = channel,
        .csma_ca = false,
        .max_csma_backoffs = 0,
        .max_frame_retries = 0,
    }, completion_us, .{ .context = observer, .call = Callback.receive });
}

/// Retire an admitted attempt before returning. The peer can use a late
/// terminal as evidence, but the DUT must not park on a late trigger.
pub fn send(
    comptime Interface: type,
    radio: Interface,
    bytes: []const u8,
    channel: u8,
    comptime pause: fn (Interface) void,
    comptime poll: fn (Interface) ?Interface.Event,
    observer: anytype,
) !SendResult(Interface.TxDone) {
    if (bytes.len > Interface.max_frame_len) return error.InvalidFrame;
    var copy: [Interface.max_frame_len]u8 = undefined;
    const payload = copy[0..bytes.len];
    @memcpy(payload, bytes);
    const start = radio.now_us();
    const deadline = start + completion_us;
    // Each verdict uses the clock read before the evidence it rests on. A
    // preemption after the attempt or poll cannot turn evidence that met a
    // deadline into a miss.
    const admitted_at = while (true) {
        const attempt_at = radio.now_us();
        radio.transmit(&.{ .bytes = payload, .channel = channel, .csma_ca = false, .max_frame_retries = 0 }) catch |err| {
            if (err != error.Busy) return err;
            if (poll(radio)) |event| switch (event) {
                .fault => return error.HardwareFault,
                .tx_done => return error.UnexpectedTerminal,
                else => if (@TypeOf(observer) != void) observer.observe(event),
            };
            if (attempt_at >= deadline) return .{ .timed_out = true, .admission_busy = true };
            pause(radio);
            continue;
        };
        break attempt_at;
    };
    const retirement = start + retirement_us;
    // Late if the attempt was admitted at or after the deadline, or if a poll
    // that started at or after it found nothing.
    var missed_deadline = admitted_at >= deadline;
    while (true) {
        const poll_at = radio.now_us();
        if (poll(radio)) |event| switch (event) {
            .tx_done => |terminal| return .{ .terminal = terminal, .timed_out = missed_deadline },
            .fault => return error.HardwareFault,
            else => if (@TypeOf(observer) != void) observer.observe(event),
        } else {
            missed_deadline = missed_deadline or poll_at >= deadline;
        }
        // Any poll that started at or after retirement without the terminal
        // retires the attempt, so a stream of other events cannot hold it.
        if (poll_at >= retirement) return error.TxRetirementTimeout;
        pause(radio);
    }
}

test "control send drains a late terminal before admitting the next attempt" {
    const Fake = struct {
        clock: *u64,
        terminal_at: ?u64,
        busy: bool = false,
        submitted: *u8,
        admission_rx: ?*bool = null,
        completion_rx_at: ?u64 = null,

        const max_frame_len = 127;
        const TxDone = u8;
        const Event = union(enum) { tx_done: TxDone, fault, rx: u8 };
        const Request = struct { bytes: []const u8, channel: u8, csma_ca: bool, max_frame_retries: u8 };

        fn transmit(self: @This(), request: *const Request) error{Busy}!void {
            if (self.busy or (if (self.admission_rx) |pending| pending.* else false)) return error.Busy;
            self.submitted.* = request.bytes[0];
        }
        fn now_us(self: @This()) u64 {
            return self.clock.*;
        }
        fn pause(self: @This()) void {
            self.clock.* += 1_000;
        }
        fn poll(self: @This()) ?Event {
            if (self.admission_rx) |pending| {
                if (pending.*) {
                    pending.* = false;
                    return .{ .rx = 1 };
                }
            }
            if (self.completion_rx_at == self.now_us()) return .{ .rx = 2 };
            if (self.terminal_at == self.now_us()) return .{ .tx_done = self.submitted.* };
            return null;
        }
    };
    var clock: u64 = 0;
    var submitted: u8 = 0;
    var link: Fake = .{ .clock = &clock, .terminal_at = 32_000, .submitted = &submitted };
    const late = try send(Fake, link, &.{1}, 25, Fake.pause, Fake.poll, {});
    try std.testing.expect(late.timed_out);
    try std.testing.expectEqual(@as(?u8, 1), late.terminal);
    try std.testing.expectEqual(@as(u64, 32_000), clock);
    link.terminal_at = 33_000;
    const retry = try send(Fake, link, &.{2}, 25, Fake.pause, Fake.poll, {});
    try std.testing.expect(!retry.timed_out);
    try std.testing.expectEqual(@as(?u8, 2), retry.terminal);

    link.terminal_at = null;
    link.busy = true;
    const refused = try send(Fake, link, &.{3}, 25, Fake.pause, Fake.poll, {});
    try std.testing.expect(refused.admission_busy and refused.terminal == null);
    try std.testing.expectEqual(@as(u8, 2), submitted);
    link.busy = false;
    try std.testing.expectError(error.TxRetirementTimeout, send(Fake, link, &.{4}, 25, Fake.pause, Fake.poll, {}));

    const Control = @import("coex_qualification.zig").RecoveryControl;
    const Observer = struct {
        receipts: *Control.Receipts,
        fn observe(self: @This(), event: Fake.Event) void {
            switch (event.rx) {
                1 => self.receipts.record(.arm, .{}),
                2 => self.receipts.record(.close, Control.Evidence.from_counts(0, 1)),
                else => unreachable,
            }
        }
    };
    var pending = true;
    var receipts: Control.Receipts = .{};
    link.admission_rx = &pending;
    link.completion_rx_at = clock + 2_000;
    link.terminal_at = clock + 3_000;
    const settled = try send(Fake, link, &.{5}, 25, Fake.pause, Fake.poll, Observer{ .receipts = &receipts });
    try std.testing.expectEqual(@as(?u8, 5), settled.terminal);
    try std.testing.expectEqual(.pass, receipts.result(.arm).?.decision(.initial));
    try std.testing.expectEqual(.repeat, receipts.result(.close).?.decision(.initial));
    try std.testing.expectEqual(.fail, receipts.result(.close).?.decision(.repeat));
}

test "control send reads each deadline before the evidence it checks" {
    // A higher-priority task can run between a poll and the next clock read.
    // `stall` models that preemption: the poll at `stall.at` returns after the
    // clock has moved to `stall.until`.
    const Bench = struct {
        clock: u64,
        busy_until: u64 = 0,
        terminal_at: ?u64 = null,
        stall: ?struct { at: u64, until: u64 } = null,
        /// Preemption between an admitted transmit and the next clock read.
        admit_stall_us: u64 = 0,
        /// Another frame for every poll that finds no terminal.
        chatter: bool = false,
    };
    const Fake = struct {
        bench: *Bench,

        const max_frame_len = 127;
        const TxDone = u8;
        const Event = union(enum) { tx_done: TxDone, fault, rx: u8 };
        const Request = struct { bytes: []const u8, channel: u8, csma_ca: bool, max_frame_retries: u8 };

        fn transmit(self: @This(), _: *const Request) error{Busy}!void {
            if (self.bench.clock < self.bench.busy_until) return error.Busy;
            self.bench.clock += self.bench.admit_stall_us;
        }
        fn now_us(self: @This()) u64 {
            return self.bench.clock;
        }
        fn pause(self: @This()) void {
            self.bench.clock += 1_000;
        }
        fn poll(self: @This()) ?Event {
            const b = self.bench;
            const published = if (b.terminal_at) |at| at <= b.clock else false;
            if (b.stall) |stall| if (stall.at == b.clock) {
                b.clock = stall.until;
            };
            if (!published) return if (b.chatter) .{ .rx = 0 } else null;
            b.terminal_at = null;
            return .{ .tx_done = 1 };
        }
    };

    // Published before the completion deadline, collected by a poll that the
    // preemption pushed past it: on time.
    var on_time: Bench = .{ .clock = 0, .terminal_at = 29_000, .stall = .{ .at = 29_000, .until = 31_000 } };
    const collected = try send(Fake, .{ .bench = &on_time }, &.{1}, 25, Fake.pause, Fake.poll, {});
    try std.testing.expect(!collected.timed_out);
    try std.testing.expectEqual(@as(?u8, 1), collected.terminal);

    // Refused until after the admission deadline, but the last refused attempt
    // started before it. The next attempt starts after the deadline and is admitted.
    var refused: Bench = .{ .clock = 100_000, .busy_until = 131_000, .terminal_at = 133_000, .stall = .{ .at = 129_000, .until = 131_000 } };
    const admitted = try send(Fake, .{ .bench = &refused }, &.{2}, 25, Fake.pause, Fake.poll, {});
    try std.testing.expect(!admitted.admission_busy);
    try std.testing.expect(admitted.timed_out);
    try std.testing.expectEqual(@as(?u8, 1), admitted.terminal);

    // An empty poll that started before retirement cannot retire the attempt,
    // even when it returns after the retirement deadline.
    var retiring: Bench = .{ .clock = 200_000, .terminal_at = 260_000, .stall = .{ .at = 259_000, .until = 261_000 } };
    const retired = try send(Fake, .{ .bench = &retiring }, &.{3}, 25, Fake.pause, Fake.poll, {});
    try std.testing.expect(retired.timed_out);
    try std.testing.expectEqual(@as(?u8, 1), retired.terminal);

    // Refused until the deadline and admitted at it. A preemption after the
    // transmit lets the first poll collect the terminal: it is still late.
    var admitted_late: Bench = .{ .clock = 300_000, .busy_until = 330_000, .terminal_at = 331_000, .admit_stall_us = 2_000 };
    const late = try send(Fake, .{ .bench = &admitted_late }, &.{4}, 25, Fake.pause, Fake.poll, {});
    try std.testing.expect(!late.admission_busy);
    try std.testing.expect(late.timed_out);
    try std.testing.expectEqual(@as(?u8, 1), late.terminal);

    // Other frames on every poll cannot hold an attempt past retirement.
    var chatter: Bench = .{ .clock = 400_000, .chatter = true };
    try std.testing.expectError(error.TxRetirementTimeout, send(Fake, .{ .bench = &chatter }, &.{5}, 25, Fake.pause, Fake.poll, {}));
    try std.testing.expectEqual(@as(u64, 460_000), chatter.clock);
}
