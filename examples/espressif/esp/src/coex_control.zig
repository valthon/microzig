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
    while (true) {
        radio.transmit(&.{ .bytes = payload, .channel = channel, .csma_ca = false, .max_frame_retries = 0 }) catch |err| {
            if (err != error.Busy) return err;
            if (poll(radio)) |event| switch (event) {
                .fault => return error.HardwareFault,
                .tx_done => return error.UnexpectedTerminal,
                else => if (@TypeOf(observer) != void) observer.observe(event),
            };
            if (radio.now_us() >= deadline) return .{ .timed_out = true, .admission_busy = true };
            pause(radio);
            continue;
        };
        break;
    }
    const retirement = start + retirement_us;
    while (true) {
        if (poll(radio)) |event| switch (event) {
            .tx_done => |terminal| return .{ .terminal = terminal, .timed_out = radio.now_us() >= deadline },
            .fault => return error.HardwareFault,
            else => if (@TypeOf(observer) != void) observer.observe(event),
        };
        if (radio.now_us() >= retirement) return error.TxRetirementTimeout;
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

    const Observer = struct {
        mask: *u8,
        fn observe(self: @This(), event: Fake.Event) void {
            self.mask.* |= event.rx;
        }
    };
    var pending = true;
    var observed: u8 = 0;
    link.admission_rx = &pending;
    link.completion_rx_at = clock + 2_000;
    link.terminal_at = clock + 3_000;
    const settled = try send(Fake, link, &.{5}, 25, Fake.pause, Fake.poll, Observer{ .mask = &observed });
    try std.testing.expectEqual(@as(?u8, 5), settled.terminal);
    try std.testing.expectEqual(@as(u8, 3), observed);
}
