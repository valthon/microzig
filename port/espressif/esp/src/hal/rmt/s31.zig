//! S31 RMT RAM-mode contract: event bits, RAM binding, WS2812 frames and the
//! channel state machine. Pure; host tests import it without microzig.
//! TRM v0.2 §§32.3.2–32.4; IDF v6.1.1 esp_hal_rmt/esp32s31/include/hal/
//! rmt_ll.h:32-47 (event bits), 654-656 (RX writer offset).
const std = @import("std");
const items = @import("items.zig");

pub const Item = items.Item;
pub const block_words = items.block_words;
/// Four TX channels (0–3) and four RX channels (logical 0–3, RAM blocks 4–7).
pub const channel_count = 4;
pub const Channel = u2;
pub const Direction = enum { tx, rx };
pub const Phase = enum { off, ready, active, draining, stopping, fault };
/// `done`: TX reached its terminator or RX saw idle. `failed`: the channel
/// error event or RX MEM_FULL status at reception end (TX RAM empty, RX RAM full).
/// RX overflow is learned at idle, not when RAM fills; continuous input can
/// leave RX active indefinitely. Stop/cancel without a terminal event reports stopped. `stopped`: the caller stopped it
/// first. `timeout`: stop could not prove the channel idle.
pub const Outcome = enum { done, failed, stopped, timeout };
/// `items`: RX pulse codes the receiver wrote (writer offset); zero for TX.
pub const Completion = struct { generation: u64, outcome: Outcome, items: u16 = 0 };
pub const Error = error{ Busy, Unavailable, Failed, GenerationExhausted, BufferFull, InvalidItems, InvalidConfig };

/// INT_RAW/INT_ST/INT_ENA/INT_CLR bits of one channel (rmt_ll.h:32-47).
pub const Events = struct {
    done: u32,
    failed: u32,
    /// Done, error, threshold and (TX) loop: every event the channel owns.
    all: u32,
};

pub fn events(direction: Direction, channel: Channel) Events {
    const ch: u5 = channel;
    return switch (direction) {
        .tx => .{
            .done = bit(ch),
            .failed = bit(ch + 4),
            .all = bit(ch) | bit(ch + 4) | bit(ch + 8) | bit(ch + 12),
        },
        .rx => .{
            .done = bit(ch + 16),
            .failed = bit(ch + 20),
            .all = bit(ch + 16) | bit(ch + 20) | bit(ch + 24),
        },
    };
}

fn bit(shift: u5) u32 {
    return @as(u32, 1) << shift;
}

/// RAM block of a channel: TX n uses block n, RX m uses block 4 + m
/// (TRM §32.3.2.3 NONFIFO addresses; rmt_ll.h:654-656).
pub fn block(direction: Direction, channel: Channel) u3 {
    return switch (direction) {
        .tx => channel,
        .rx => @as(u3, channel) + 4,
    };
}

/// Received pulse codes from MEM_WADDR_EX, which counts words from RAM base.
pub fn rx_length(waddr_ex: u10, channel: Channel) Error!u16 {
    const base = @as(u16, block(.rx, channel)) * block_words;
    if (waddr_ex < base or waddr_ex - base > block_words) return error.Failed;
    return waddr_ex - base;
}

/// Words copied out after RX stops: the counted codes plus the word at the
/// writer position, which holds a final partial code or the zero the start
/// sequence wrote there.
pub fn rx_copy_words(length: u16) u16 {
    return @min(length + 1, block_words);
}

/// Index of the code holding the first zero duration. TX stops there
/// (TRM §32.3.4.1). A block without one reads past its end and raises the
/// channel error, so start rejects it before writing RAM.
pub fn validate_tx(codes: []const Item) Error!usize {
    if (codes.len == 0) return error.InvalidItems;
    if (codes.len > block_words) return error.BufferFull;
    for (codes, 0..) |code, index| {
        if (code.duration0 == 0 or code.duration1 == 0) return index;
    }
    return error.InvalidItems;
}

pub const TxConfig = struct {
    /// Channel tick = rmt_sclk / divider; 0 divides by 256 (TRM §32.3.3).
    divider: u8 = 1,
    /// Output level while idle, including after the terminator.
    idle_level: u1 = 0,
};

pub const RxConfig = struct {
    divider: u8 = 1,
    /// Ticks without an edge that end reception (TRM §32.3.5.1).
    idle_threshold: u15 = 2000,
    /// rmt_sclk cycles; shorter pulses are dropped. 0 disables the filter.
    filter_threshold: u8 = 0,
};

pub fn validate_rx(config: RxConfig) Error!void {
    if (config.idle_threshold == 0) return error.InvalidConfig;
}

/// WS2812 waveform in channel ticks. Defaults: 40 MHz XTAL, divider 1;
/// 0.3/0.9 µs and 0.9/0.3 µs bits as IDF examples/peripherals/rmt/led_strip/
/// main/led_strip_encoder.c:86-112, and a 300 µs reset-low policy.
pub const Ws2812Timing = struct {
    zero: Item = .{ .duration0 = 12, .level0 = 1, .duration1 = 36, .level1 = 0 },
    one: Item = .{ .duration0 = 36, .level0 = 1, .duration1 = 12, .level1 = 0 },
    reset_low_ticks: u32 = 12_000,
};

fn valid_bit(code: Item) bool {
    return code.duration0 != 0 and code.duration1 != 0 and code.level0 == 1 and code.level1 == 0;
}

/// One complete RAM frame: GRB bytes MSB first, the reset-low code, then
/// the terminator. Capacity is checked before any write to `out`.
pub fn pack_ws2812(bytes: []const u8, timing: Ws2812Timing, out: []Item) Error![]Item {
    if (!valid_bit(timing.zero) or !valid_bit(timing.one)) return error.InvalidItems;
    const max_half = std.math.maxInt(u15);
    // A single tick would leave a zero half, which is a terminator.
    if (timing.reset_low_ticks == 1 or timing.reset_low_ticks > 2 * max_half) return error.InvalidItems;
    const reset_codes: usize = @intFromBool(timing.reset_low_ticks != 0);
    const needed = std.math.mul(usize, bytes.len, 8) catch return error.BufferFull;
    const total = needed + reset_codes + 1;
    if (total > out.len or total > block_words) return error.BufferFull;
    const data = items.encode_ws2812(bytes, out[0..needed], timing.zero, timing.one) catch return error.BufferFull;
    var n = data.len;
    if (reset_codes != 0) {
        const first = timing.reset_low_ticks - timing.reset_low_ticks / 2;
        out[n] = .{ .duration0 = @intCast(first), .level0 = 0, .duration1 = @intCast(timing.reset_low_ticks / 2), .level1 = 0 };
        n += 1;
    }
    out[n] = Item.end;
    return out[0 .. n + 1];
}

const Pulse = struct { level: u1, duration: u15 };

const Pulses = struct {
    codes: []const Item,
    index: usize = 0,

    fn next(self: *Pulses) ?Pulse {
        const code = self.codes[self.index / 2 ..];
        if (code.len == 0) return null;
        const pulse: Pulse = if (self.index % 2 == 0)
            .{ .level = code[0].level0, .duration = code[0].duration0 }
        else
            .{ .level = code[0].level1, .duration = code[0].duration1 };
        if (pulse.duration == 0) return null;
        self.index += 1;
        return pulse;
    }
};

fn near(measured: u15, expected: u15, tolerance: u15) bool {
    const difference = if (measured > expected) measured - expected else expected - measured;
    return difference <= tolerance;
}

/// Recover bytes from received WS2812 pulses, checking every level and
/// duration. A high pulse must match exactly one timing window.
/// The last bit's low half merges into the reset low, so it may
/// be longer than a bit or absent; any other deviation is `InvalidItems`.
pub fn decode_ws2812(received: []const Item, timing: Ws2812Timing, tolerance: u15, out: []u8) Error![]u8 {
    var pulses: Pulses = .{ .codes = received };
    var count: usize = 0;
    while (pulses.next()) |high| {
        if (high.level != 1) return error.InvalidItems;
        const zero = near(high.duration, timing.zero.duration0, tolerance);
        const one = near(high.duration, timing.one.duration0, tolerance);
        if (zero == one) return error.InvalidItems;
        if (count / 8 >= out.len) return error.BufferFull;
        if (count % 8 == 0) out[count / 8] = 0;
        if (one) out[count / 8] |= @as(u8, 0x80) >> @intCast(count % 8);
        count += 1;
        const expected_low = if (one) timing.one.duration1 else timing.zero.duration1;
        const low = pulses.next() orelse break;
        if (low.level != 0) return error.InvalidItems;
        if (near(low.duration, expected_low, tolerance)) continue;
        if (low.duration < expected_low or pulses.next() != null) return error.InvalidItems;
        break;
    }
    if (count % 8 != 0) return error.InvalidItems;
    return out[0 .. count / 8];
}

/// Events captured under the mask. `idle`: the channel is stopped and its
/// count is frozen (RX writer offset; 0 for TX).
pub const Snapshot = struct { done: bool = false, failed: bool = false, idle: ?u16 = null };

/// S31 rev v0.0 reports RX END with MEM_FULL instead of ERR on overflow.
/// Decode the status captured before acknowledgement/reset, for every RX
/// channel. MEM_FULL is bit 26 (IDF v6.1.1 soc/esp32s31/register/soc/
/// rmt_reg.h:1182-1188); TX status bit 26 has different semantics.
pub fn terminal_snapshot(direction: Direction, channel: Channel, raw: u32, status: u32) Snapshot {
    const ev = events(direction, channel);
    const terminal = raw & (ev.done | ev.failed) != 0;
    return .{
        .done = raw & ev.done != 0,
        .failed = raw & ev.failed != 0 or (direction == .rx and terminal and status & bit(26) != 0),
    };
}

test "RAM full RX END fails on every channel and delivery path" {
    for (0..channel_count) |index| {
        const channel: Channel = @intCast(index);
        const ev = events(.rx, channel);
        for ([_]u32{ ev.done, ev.failed, ev.done | ev.failed }) |raw| {
            for ([_]bool{ false, true }) |cancel_first| {
                var machine: Machine = .{};
                try machine.claim();
                _ = try machine.start();
                if (cancel_first) try machine.cancel();
                machine.reconcile(terminal_snapshot(.rx, channel, raw, 0x40600f0));
                machine.reconcile(.{ .idle = block_words });
                const completion = machine.poll().?;
                try std.testing.expectEqual(Outcome.failed, completion.outcome);
                try std.testing.expectEqual(block_words, completion.items);
                try std.testing.expect(machine.poll() == null);
            }
        }
        const idle = terminal_snapshot(.rx, channel, ev.done, 0x600d8);
        try std.testing.expect(idle.done and !idle.failed);
        try std.testing.expect(!terminal_snapshot(.rx, channel, 0, 1 << 26).failed);
        const tx_done = terminal_snapshot(.tx, channel, events(.tx, channel).done, 1 << 26);
        try std.testing.expect(tx_done.done and !tx_done.failed);
    }
}

/// One channel's generation. Done is terminal, the channel error is failure
/// and wins over done and stop; done latched before the stop froze the
/// channel wins over stop. The reserved terminal slot survives a failed stop.
pub const Machine = struct {
    phase: Phase = .off,
    generation: u64 = 0,
    terminal: ?Completion = null,
    outcome: ?Outcome = null,

    pub fn claim(self: *Machine) Error!void {
        if (self.phase != .off) return error.Busy;
        self.phase = .ready;
    }

    pub fn configure(self: *const Machine) Error!void {
        if (self.phase == .off) return error.Unavailable;
        if (self.phase == .fault) return error.Failed;
        if (self.phase != .ready or self.terminal != null) return error.Busy;
    }

    pub fn start(self: *Machine) Error!u64 {
        try self.configure();
        if (self.generation == std.math.maxInt(u64)) return error.GenerationExhausted;
        self.generation += 1;
        self.outcome = null;
        self.phase = .active;
        return self.generation;
    }

    pub fn reconcile(self: *Machine, snapshot: Snapshot) void {
        switch (self.phase) {
            // Stale events in ready are acknowledged without a result.
            .off, .ready, .fault => return,
            .active, .draining, .stopping => {},
        }
        if (snapshot.failed) {
            self.outcome = .failed;
            if (self.phase == .active) self.phase = .draining;
        } else if (snapshot.done and (self.outcome == null or self.outcome == .stopped)) {
            self.outcome = .done;
            if (self.phase == .active) self.phase = .draining;
        }
        if (self.phase != .active and self.outcome != null) {
            if (snapshot.idle) |count| self.finish(count);
        }
    }

    /// Call only after reconciling latched events under the same mask.
    pub fn cancel(self: *Machine) Error!void {
        switch (self.phase) {
            .off => return error.Unavailable,
            .fault => return error.Failed,
            .ready, .stopping => return,
            .draining => {},
            .active => self.outcome = .stopped,
        }
        self.phase = .stopping;
    }

    pub fn failed_stop(self: *Machine) void {
        if (self.phase == .active or self.phase == .draining or self.phase == .stopping) {
            self.outcome = .timeout;
            self.phase = .fault;
        }
    }

    pub fn recover(self: *Machine, exclusive: bool) Error!void {
        if (self.phase == .off) return error.Unavailable;
        if (!exclusive) return error.Failed;
        if (self.terminal != null) {
            if (self.phase != .fault) return error.Busy;
            self.phase = .ready;
            return;
        }
        if (self.phase == .ready) return;
        if (self.phase != .fault) return error.Busy;
        if (self.outcome) |outcome| self.terminal = .{ .generation = self.generation, .outcome = outcome };
        self.phase = .ready;
    }

    fn finish(self: *Machine, count: u16) void {
        self.terminal = .{ .generation = self.generation, .outcome = self.outcome.?, .items = count };
        self.phase = .ready;
    }

    pub fn poll(self: *Machine) ?Completion {
        const result = self.terminal;
        self.terminal = null;
        if (result != null) self.outcome = null;
        return result;
    }

    pub fn deinit(self: *Machine) Error!void {
        if (self.phase == .off) return;
        try self.configure();
        self.* = .{};
    }
};

test "s31_rmt_pack_and_capacity" {
    const timing: Ws2812Timing = .{};
    var frame: [block_words]Item = undefined;
    // One LED: 24 data codes, one reset code and the terminator.
    const packed_frame = try pack_ws2812(&.{ 0x00, 0xff, 0x00 }, timing, &frame);
    try std.testing.expectEqual(@as(usize, 26), packed_frame.len);
    for (packed_frame[0..8]) |code| try std.testing.expectEqual(timing.zero, code);
    for (packed_frame[8..16]) |code| try std.testing.expectEqual(timing.one, code);
    for (packed_frame[16..24]) |code| try std.testing.expectEqual(timing.zero, code);
    const reset = packed_frame[24];
    try std.testing.expectEqual(@as(u32, 12_000), @as(u32, reset.duration0) + reset.duration1);
    try std.testing.expect(reset.level0 == 0 and reset.level1 == 0 and reset.duration1 != 0);
    try std.testing.expectEqual(Item.end, packed_frame[25]);
    try std.testing.expectEqual(@as(usize, 25), try validate_tx(packed_frame));
    // 1.2 µs per bit at 40 MHz ticks.
    try std.testing.expectEqual(@as(u32, 48), @as(u32, timing.zero.duration0) + timing.zero.duration1);
    try std.testing.expectEqual(@as(u32, 48), @as(u32, timing.one.duration0) + timing.one.duration1);

    // Five bytes need 40 + 1 + 1 codes; six need 50 > 48. Nothing is written
    // when the frame does not fit.
    _ = try pack_ws2812(&.{ 1, 2, 3, 4, 5 }, timing, &frame);
    var untouched: [block_words]Item = @splat(timing.one);
    try std.testing.expectError(error.BufferFull, pack_ws2812(&.{ 1, 2, 3, 4, 5, 6 }, timing, &untouched));
    for (untouched) |code| try std.testing.expectEqual(timing.one, code);
    var small: [25]Item = @splat(timing.one);
    try std.testing.expectError(error.BufferFull, pack_ws2812(&.{ 1, 2, 3 }, timing, &small));
    for (small) |code| try std.testing.expectEqual(timing.one, code);
    // Without a reset code: data plus terminator only.
    const bare = try pack_ws2812(&.{0x80}, .{ .reset_low_ticks = 0 }, &frame);
    try std.testing.expectEqual(@as(usize, 9), bare.len);
    // Reset-low ticks that would leave a zero half or overflow two halves.
    try std.testing.expectError(error.InvalidItems, pack_ws2812(&.{0}, .{ .reset_low_ticks = 1 }, &frame));
    try std.testing.expectError(error.InvalidItems, pack_ws2812(&.{0}, .{ .reset_low_ticks = 2 * 32767 + 1 }, &frame));
    const odd = try pack_ws2812(&.{}, .{ .reset_low_ticks = 2 * 32767 }, &frame);
    try std.testing.expectEqual(@as(u15, 32767), odd[0].duration0);
    // A zero-duration bit would end the frame early.
    try std.testing.expectError(error.InvalidItems, pack_ws2812(&.{0}, .{ .zero = .{ .duration0 = 0, .level0 = 1, .duration1 = 4, .level1 = 0 } }, &frame));

    // RAM binding: TX n in block n, RX m in block 4 + m; 48-word blocks.
    try std.testing.expectEqual(@as(u3, 0), block(.tx, 0));
    try std.testing.expectEqual(@as(u3, 7), block(.rx, 3));
    try std.testing.expectEqual(@as(u16, 25), try rx_length(4 * 48 + 25, 0));
    try std.testing.expectEqual(@as(u16, 48), try rx_length(7 * 48 + 48, 3));
    try std.testing.expectError(error.Failed, rx_length(4 * 48 - 1, 0));
    try std.testing.expectError(error.Failed, rx_length(5 * 48 + 49, 1));
    try std.testing.expectEqual(@as(u16, 26), rx_copy_words(25));
    try std.testing.expectEqual(@as(u16, 48), rx_copy_words(48));
}

test "s31_rmt_terminator_and_done" {
    const timing: Ws2812Timing = .{};
    // Duration zero terminates, in either half; no terminator is rejected.
    const lone_end = [_]Item{Item.end};
    try std.testing.expectEqual(@as(usize, 0), try validate_tx(&lone_end));
    const second_half = [_]Item{ timing.one, .{ .duration0 = 5, .level0 = 0, .duration1 = 0, .level1 = 0 } };
    try std.testing.expectEqual(@as(usize, 1), try validate_tx(&second_half));
    const unterminated: [block_words]Item = @splat(timing.zero);
    try std.testing.expectError(error.InvalidItems, validate_tx(&unterminated));
    try std.testing.expectError(error.InvalidItems, validate_tx(&.{}));
    const oversized: [block_words + 1]Item = @splat(Item.end);
    try std.testing.expectError(error.BufferFull, validate_tx(&oversized));

    // Event bits: TX done 0–3, TX error 4–7, RX done 16–19, RX error 20–23.
    try std.testing.expectEqual(Events{ .done = 1 << 2, .failed = 1 << 6, .all = 0x4444 }, events(.tx, 2));
    try std.testing.expectEqual(Events{ .done = 1 << 17, .failed = 1 << 21, .all = 0x0222_0000 }, events(.rx, 1));

    // Decoding the receiver's view of a packed frame recovers the bytes; the
    // last low merges into reset and idle.
    var frame: [block_words]Item = undefined;
    const sent = try pack_ws2812(&.{ 0x5a, 0x01, 0x80 }, timing, &frame);
    var seen: [block_words]Item = frame;
    seen[23].duration1 = 2001;
    seen[24] = Item.end;
    var bytes: [3]u8 = undefined;
    try std.testing.expectEqualSlices(u8, &.{ 0x5a, 0x01, 0x80 }, try decode_ws2812(&seen, timing, 4, &bytes));
    // A final low recorded as zero (end marker) also ends the frame.
    seen[23].duration1 = 0;
    try std.testing.expectEqualSlices(u8, &.{ 0x5a, 0x01, 0x80 }, try decode_ws2812(&seen, timing, 4, &bytes));
    // Durations off by more than the tolerance, wrong levels, short frames.
    seen[23].duration1 = 2001;
    seen[3].duration0 = 30;
    try std.testing.expectError(error.InvalidItems, decode_ws2812(&seen, timing, 4, &bytes));
    seen[3] = sent[3];
    seen[5].level1 = 1;
    try std.testing.expectError(error.InvalidItems, decode_ws2812(&seen, timing, 4, &bytes));
    seen[5] = sent[5];
    seen[10].duration1 = 2001;
    try std.testing.expectError(error.InvalidItems, decode_ws2812(&seen, timing, 4, &bytes));
    seen[10] = sent[10];
    try std.testing.expectError(error.BufferFull, decode_ws2812(&seen, timing, 4, bytes[0..2]));
    try std.testing.expectError(error.InvalidItems, decode_ws2812(seen[0..12], timing, 4, &bytes));
    try std.testing.expectEqual(@as(usize, 0), (try decode_ws2812(&.{Item.end}, timing, 4, &bytes)).len);

    // Done is terminal and publishes once the channel is idle.
    var machine: Machine = .{};
    try machine.claim();
    try std.testing.expectError(error.Busy, machine.claim());
    const first = try machine.start();
    machine.reconcile(.{ .done = true });
    try std.testing.expectEqual(Phase.draining, machine.phase);
    try std.testing.expectError(error.Busy, machine.start());
    machine.reconcile(.{ .idle = 25 });
    try std.testing.expectEqual(Completion{ .generation = first, .outcome = .done, .items = 25 }, machine.poll().?);
    try std.testing.expect(machine.poll() == null);

    // The channel error wins over done, in either order.
    _ = try machine.start();
    machine.reconcile(.{ .done = true });
    machine.reconcile(.{ .failed = true, .idle = 48 });
    try std.testing.expectEqual(Outcome.failed, machine.poll().?.outcome);
    _ = try machine.start();
    machine.reconcile(.{ .done = true, .failed = true, .idle = 3 });
    try std.testing.expectEqual(Outcome.failed, machine.poll().?.outcome);

    // Done latched before stop froze the channel wins over stop.
    _ = try machine.start();
    try machine.cancel();
    try std.testing.expectEqual(Phase.stopping, machine.phase);
    machine.reconcile(.{ .done = true });
    machine.reconcile(.{ .idle = 0 });
    try std.testing.expectEqual(Outcome.done, machine.poll().?.outcome);
    // Without one the outcome is stopped, with the frozen count.
    const stopped = try machine.start();
    try machine.cancel();
    machine.reconcile(.{ .idle = 7 });
    try std.testing.expectEqual(Completion{ .generation = stopped, .outcome = .stopped, .items = 7 }, machine.poll().?);
    // Stale events in ready are acknowledged without a result.
    machine.reconcile(.{ .done = true, .failed = true, .idle = 1 });
    try std.testing.expect(machine.poll() == null);
    // An idle proof without an event publishes nothing while active.
    _ = try machine.start();
    machine.reconcile(.{ .idle = 4 });
    try std.testing.expectEqual(Phase.active, machine.phase);

    // A failed stop keeps the slot reserved; recovery publishes the timeout.
    try machine.cancel();
    machine.failed_stop();
    try std.testing.expect(machine.poll() == null);
    try std.testing.expectError(error.Failed, machine.start());
    try std.testing.expectError(error.Failed, machine.deinit());
    try std.testing.expectError(error.Failed, machine.recover(false));
    try machine.recover(true);
    try std.testing.expectEqual(Outcome.timeout, machine.poll().?.outcome);
    try machine.deinit();
    try std.testing.expectEqual(Phase.off, machine.phase);
}

test "S31 RMT entry admission covers every phase" {
    const phases = [_]Phase{ .off, .ready, .active, .draining, .stopping, .fault };
    const configure = [_]?Error{ error.Unavailable, null, error.Busy, error.Busy, error.Busy, error.Failed };
    const cancel = [_]?Error{ error.Unavailable, null, null, null, null, error.Failed };
    const recover = [_]?Error{ error.Unavailable, null, error.Busy, error.Busy, error.Busy, null };
    for (phases, configure, cancel, recover) |phase, expected_configure, expected_cancel, expected_recover| {
        var machine: Machine = .{ .phase = phase };
        if (expected_configure) |err| try std.testing.expectError(err, machine.configure()) else try machine.configure();
        if (expected_recover) |err| try std.testing.expectError(err, machine.recover(true)) else try machine.recover(true);
        machine = .{ .phase = phase };
        if (expected_cancel) |err| try std.testing.expectError(err, machine.cancel()) else try machine.cancel();
    }
    var unread: Machine = .{ .phase = .ready, .terminal = .{ .generation = 1, .outcome = .done } };
    try std.testing.expectError(error.Busy, unread.start());
    try std.testing.expectError(error.Busy, unread.recover(true));
    try std.testing.expectError(error.Busy, unread.deinit());
    var exhausted: Machine = .{ .phase = .ready, .generation = std.math.maxInt(u64) };
    try std.testing.expectError(error.GenerationExhausted, exhausted.start());
    try validate_rx(.{});
    try std.testing.expectError(error.InvalidConfig, validate_rx(.{ .idle_threshold = 0 }));
}

test {
    _ = items;
}

test "WS2812 decoding rejects overlapping high windows" {
    const timing: Ws2812Timing = .{};
    var seen: [8]Item = @splat(timing.one);
    var bytes: [1]u8 = undefined;
    try std.testing.expectEqualSlices(u8, &.{0xff}, try decode_ws2812(&seen, timing, 23, &bytes));
    try std.testing.expectError(error.InvalidItems, decode_ws2812(&seen, timing, 24, &bytes));

    // A pulse at the intersection is also ambiguous when its final low is absent.
    seen[7].duration0 = 24;
    seen[7].duration1 = 0;
    try std.testing.expectError(error.InvalidItems, decode_ws2812(&seen, timing, 12, &bytes));
}

test "S31 RMT machine releases its generation" {
    var machine: Machine = .{};
    try machine.claim();
    _ = try machine.start();
    machine.reconcile(.{ .done = true, .idle = 0 });
    _ = machine.poll();
    try machine.deinit();
    try std.testing.expectEqualDeep(Machine{}, machine);
}
