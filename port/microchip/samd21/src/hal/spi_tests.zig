//! Runs the transfer state machine of spi.zig on a model of the SERCOM, its DMA channels and time.
const std = @import("std");
const dmac = @import("dmac.zig");
const sercom = @import("sercom.zig");
const spi = @import("spi.zig");
const Seat = @import("sercom_tests.zig").Seat;
const testing = std.testing;

/// A device answers byte `i` with this. The period is not a power of two, so a lost, doubled or
/// moved byte shows.
fn answer(i: usize) u8 {
    return @truncate(i *% 7 +% i / 251 +% 3);
}

/// Every access takes one microsecond.
const Model = struct {
    const Channel = struct {
        running: bool = false,
        left: usize = 0,
        result: ?dmac.Result = null,
        /// Moves no further beat after this many of this block.
        stall_after: ?usize = null,
        fails_after: ?usize = null,
        start_fails: bool = false,
        moved: usize = 0,
        most: usize = 0,
        starts: usize = 0,

        fn start(channel: *Channel, count: usize) error{Timeout}!void {
            std.debug.assert(!channel.running and count > 0);
            channel.starts += 1;
            if (channel.start_fails) return error.Timeout;
            channel.* = .{
                .running = true,
                .left = count,
                .stall_after = channel.stall_after,
                .fails_after = channel.fails_after,
                .most = @max(channel.most, count),
                .starts = channel.starts,
            };
        }

        /// True if the channel moves a beat now.
        fn beat(channel: *Channel) bool {
            if (!channel.running) return false;
            if (channel.stall_after == channel.moved) return false;
            if (channel.fails_after == channel.moved) {
                channel.running = false;
                channel.result = .bus_error;
                return false;
            }
            channel.moved += 1;
            channel.left -= 1;
            if (channel.left == 0) {
                channel.running = false;
                channel.result = .done;
            }
            return true;
        }
    };

    /// In microseconds.
    byte_time: usize = 2,
    masked: bool = false,
    now: u64 = 0,

    // The SERCOM.
    configured: bool = false,
    data: ?u8 = null,
    shift: ?u8 = null,
    shift_left: usize = 0,
    fifo: [2]u8 = undefined,
    fifo_count: usize = 0,
    overflow: bool = false,
    transmitted: bool = false,
    /// The shift register stops after this many bytes in total.
    dies_after: ?usize = null,
    configure_fails: bool = false,
    never_transmitted: bool = false,
    never_ready: bool = false,

    // The device.
    exchanged: usize = 0,
    expected: ?spi.Source = null,
    mismatches: usize = 0,
    in_flight_most: usize = 0,

    rx: Channel = .{},
    receive_to: [*]u8 = undefined,
    tx: Channel = .{},
    transmit_from: spi.Source = undefined,

    // The claim. Without a seat the driver has the SERCOM for itself.
    seat: ?Seat = null,
    owned: bool = false,
    ours: bool = false,
    other_owner: bool = false,
    configurations: usize = 0,
    leaves: usize = 0,

    /// Time that a preemption takes, before the access with this number.
    preempt_at: ?usize = null,
    preempt_us: u64 = 0,
    accesses: usize = 0,
    timeout_us: u32 = 0,
    isr: ?*const fn (*Model) void = null,
    isr_runs: usize = 0,

    fn access(model: *Model) void {
        if (model.preempt_at == model.accesses) {
            model.preempt_at = null;
            for (0..model.preempt_us) |_| model.tick();
        }
        model.accesses += 1;
        model.tick();
        if (model.isr) |isr| {
            if (!model.masked) {
                model.isr = null;
                model.isr_runs += 1;
                isr(model);
                model.isr = isr;
            }
        }
    }

    fn tick(model: *Model) void {
        model.now += 1;
        if (model.fifo_count > 0 and model.rx.beat()) {
            model.receive_to[model.rx.moved - 1] = model.pop();
        }
        if (model.data == null and model.tx.beat()) model.load(switch (model.transmit_from) {
            .bytes => |bytes| bytes[model.tx.moved - 1],
            .fill => |byte| byte.*,
        });
        if (model.shift != null and model.dies_after != model.exchanged) {
            model.shift_left -= 1;
            if (model.shift_left == 0) model.exchange();
        }
        if (model.shift == null) if (model.data) |byte| {
            model.shift = byte;
            model.shift_left = model.byte_time;
            model.data = null;
        };
        if (model.rx.running == false and model.tx.running == false)
            model.in_flight_most = @max(model.in_flight_most, model.in_flight());
    }

    fn in_flight(model: *Model) usize {
        return @as(usize, @intFromBool(model.data != null)) + @intFromBool(model.shift != null) + model.fifo_count;
    }

    fn exchange(model: *Model) void {
        const sent = switch (model.expected.?) {
            .bytes => |bytes| bytes[model.exchanged],
            .fill => |byte| byte.*,
        };
        model.mismatches += @intFromBool(sent != model.shift.?);
        if (model.fifo_count == 2) model.overflow = true else {
            model.fifo[model.fifo_count] = answer(model.exchanged);
            model.fifo_count += 1;
        }
        model.exchanged += 1;
        model.shift = null;
        if (model.data == null) model.transmitted = true;
    }

    fn load(model: *Model, byte: u8) void {
        std.debug.assert(model.configured and model.data == null);
        if (model.seat) |seat| seat.check();
        model.data = byte;
        // DS 27.8.6.
        model.transmitted = false;
    }

    fn pop(model: *Model) u8 {
        std.debug.assert(model.fifo_count > 0);
        model.fifo_count -= 1;
        const byte = model.fifo[0];
        model.fifo[0] = model.fifo[1];
        return byte;
    }

    fn is_quiet(model: *Model) bool {
        return model.in_flight() == 0 and !model.overflow and !model.rx.running and !model.tx.running;
    }

    const CriticalSection = struct {
        model: *Model,
        was_masked: bool,

        pub fn leave(cs: CriticalSection) void {
            cs.model.masked = cs.was_masked;
        }
    };

    pub fn enter_critical_section(model: *Model) CriticalSection {
        defer model.masked = true;
        return .{ .model = model, .was_masked = model.masked };
    }

    pub fn enter(model: *Model) error{Busy}!void {
        if (model.seat) |seat| try seat.enter();
        if (model.other_owner) return error.Busy;
    }

    pub fn acquire(model: *Model) error{Busy}!sercom.Acquired {
        model.access();
        if (model.other_owner) return error.Busy;
        if (model.seat) |seat| model.ours = try seat.acquire() == .ready;
        std.debug.assert(!model.owned);
        model.owned = true;
        defer model.ours = true;
        return if (model.ours) .ready else .configure;
    }

    pub fn release(model: *Model) void {
        // Another driver, and the select of a device, may follow at once.
        std.debug.assert(model.owned and model.is_quiet());
        if (model.seat) |seat| seat.release();
        model.owned = false;
    }

    pub fn leave(model: *Model) void {
        std.debug.assert(model.owned);
        // The caller owns its buffers after this.
        std.debug.assert(!model.rx.running and !model.tx.running);
        model.owned = false;
        model.ours = false;
        model.leaves += 1;
        if (model.seat) |seat| seat.leave();
        model.reset();
    }

    fn reset(model: *Model) void {
        model.configured = false;
        model.data = null;
        model.shift = null;
        model.fifo_count = 0;
        model.overflow = false;
        model.transmitted = false;
    }

    pub fn configure(model: *Model) error{Timeout}!void {
        model.access();
        model.configurations += 1;
        model.reset();
        if (model.configure_fails) return error.Timeout;
        model.configured = true;
        if (model.seat) |seat| seat.configure();
    }

    const Timeout = struct {
        model: *Model,
        start: u64,
        us: u64,

        pub fn expired(timer: *Timeout) bool {
            timer.model.access();
            return timer.model.now - timer.start >= timer.us;
        }
    };

    pub fn timeout(model: *Model, count: usize) Timeout {
        return .{ .model = model, .start = model.now, .us = 1_000 + count * 2 * model.byte_time };
    }

    pub fn reached(model: *Model, comptime event: spi.Event) bool {
        model.access();
        return switch (event) {
            .transmit_ready => model.data == null and !model.never_ready,
            .received => model.fifo_count > 0,
            .transmitted => model.transmitted and !model.never_transmitted,
        };
    }

    pub fn clear_transmitted(model: *Model) void {
        model.access();
        model.transmitted = false;
    }

    pub fn send(model: *Model, byte: u8) void {
        model.access();
        model.load(byte);
    }

    pub fn receive(model: *Model) u8 {
        model.access();
        return model.pop();
    }

    pub fn overflowed(model: *Model) bool {
        model.access();
        return model.overflow;
    }

    pub fn clear_overflow(model: *Model) void {
        model.access();
        model.overflow = false;
    }

    pub fn start_receive(model: *Model, buffer: [*]u8, count: u16) error{Timeout}!void {
        model.access();
        // A byte of the last transfer would be the first of this one.
        std.debug.assert(model.fifo_count == 0);
        model.receive_to = buffer;
        try model.rx.start(count);
    }

    pub fn start_transmit(model: *Model, source: spi.Source, count: u16) error{Timeout}!void {
        model.access();
        model.transmit_from = source;
        try model.tx.start(count);
    }

    fn channel_of(model: *Model, side: spi.Side) *Channel {
        return switch (side) {
            .receive => &model.rx,
            .transmit => &model.tx,
        };
    }

    pub fn poll(model: *Model, side: spi.Side) ?dmac.Result {
        model.access();
        defer model.channel_of(side).result = null;
        return model.channel_of(side).result;
    }

    pub fn stop(model: *Model, side: spi.Side) error{Timeout}!void {
        model.access();
        model.channel_of(side).running = false;
        model.channel_of(side).result = null;
    }
};

const Kind = enum { write, read, transceive };

/// One bus. The model is behind a field named like the methods it has, so the machine holds a pointer.
pub const Bench = struct {
    model: Model = .{},
    engine: spi.Engine(*Model) = undefined,

    const fill: u8 = 0x5a;
    var out_buffer: [140_000]u8 = undefined;
    var in_buffer: [140_000]u8 = undefined;

    fn init(bench: *Bench) void {
        bench.connect() catch unreachable;
    }

    fn connect(bench: *Bench) error{Busy}!void {
        bench.engine = .{ .io = &bench.model };
        for (&out_buffer, 0..) |*byte, i| byte.* = @truncate(i *% 13 +% i / 247 +% 1);
        try bench.engine.start_up();
    }

    pub fn start(bench: *Bench, seat: Seat) error{Busy}!void {
        bench.model.seat = seat;
        try bench.connect();
    }

    pub fn exchange(bench: *Bench) !void {
        for (kinds) |kind| try bench.run(kind, 20);
    }

    /// Checks every byte on both sides, and that a success leaves nothing in the block.
    fn run(bench: *Bench, kind: Kind, count: usize) !void {
        const model = &bench.model;
        const out: spi.Source = if (kind == .read) .{ .fill = &fill } else .{ .bytes = &out_buffer };
        const in: ?[*]u8 = if (kind == .write) null else &in_buffer;
        @memset(in_buffer[0 .. count + 1], 0xee);
        model.exchanged = 0;
        model.mismatches = 0;
        model.expected = out;
        try bench.engine.transfer(null, out, in, count);
        try testing.expectEqual(count, model.exchanged);
        try testing.expectEqual(0, model.mismatches);
        if (kind != .write) {
            for (in_buffer[0..count], 0..) |byte, i| try testing.expectEqual(answer(i), byte);
        }
        try testing.expectEqual(0xee, in_buffer[count]);
        try testing.expect(count == 0 or model.transmitted);
        try bench.expect_idle();
    }

    fn expect_idle(bench: *Bench) !void {
        try testing.expect(bench.engine.phase == .idle);
        try testing.expect(!bench.model.owned and !bench.model.masked and bench.model.is_quiet());
    }
};

const kinds = [_]Kind{ .write, .read, .transceive };

test "every short length moves every byte, by CPU below the threshold and by DMA from it" {
    for (kinds) |kind| {
        var bench: Bench = .{};
        bench.init();
        for (0..80) |count| {
            const starts = bench.model.tx.starts;
            bench.model.in_flight_most = 0;
            try bench.run(kind, count);
            try testing.expectEqual(starts + @intFromBool(count >= spi.dma_threshold), bench.model.tx.starts);
            // A third byte could overflow the receiver.
            if (count < spi.dma_threshold) try testing.expect(bench.model.in_flight_most <= 2);
        }
        try testing.expectEqual(1, bench.model.configurations);
    }
}

test "a transfer after any other starts with its own first byte" {
    var bench: Bench = .{};
    bench.init();
    for (kinds) |first| for ([_]usize{ 1, 15, 16, 40 }) |first_count| for (kinds) |second| for ([_]usize{ 1, 15, 16, 40 }) |second_count| {
        try bench.run(first, first_count);
        try bench.run(second, second_count);
    };
}

test "long transfers are split into blocks" {
    for (kinds) |kind| {
        const Case = struct { usize, usize };
        for ([_]Case{ .{ 65535, 1 }, .{ 65536, 2 }, .{ 2 * 65535, 2 }, .{ 2 * 65535 + 7, 3 } }) |case| {
            const count, const parts = case;
            var bench: Bench = .{};
            bench.init();
            try bench.run(kind, count);
            try testing.expectEqual(parts, bench.model.tx.starts);
            try testing.expectEqual(if (kind == .write) 0 else parts, bench.model.rx.starts);
            try testing.expectEqual(65535, bench.model.tx.most);
        }
    }
}

/// A failed transfer returns within its time-out, and the next one configures the block again.
fn expect_failure(bench: *Bench, expected: spi.Error, kind: Kind, count: usize) !void {
    const model = &bench.model;
    const start = model.now;
    try testing.expectError(expected, bench.run(kind, count));
    try testing.expect(model.now - start < 1_200 + 2 * model.byte_time * count);
    try testing.expectEqual(1, model.leaves);
    try bench.expect_idle();

    const configurations = model.configurations;
    model.dies_after = null;
    model.configure_fails = false;
    model.never_ready = false;
    model.never_transmitted = false;
    model.rx = .{};
    model.tx = .{};
    try bench.run(kind, count);
    try bench.run(.read, count);
    try testing.expectEqual(configurations + 1, model.configurations);
}

test "a block that stops at any byte ends in a time-out" {
    for (kinds) |kind| for ([_]usize{ 1, 2, 15, 16, 40 }) |count| {
        for (0..count) |dies_after| {
            var bench: Bench = .{};
            bench.init();
            bench.model.dies_after = dies_after;
            try expect_failure(&bench, error.Timeout, kind, count);
        }
    };
}

test "a flag that never comes ends in a time-out" {
    for (kinds) |kind| for ([_]usize{ 1, 15, 16, 40 }) |count| {
        const Fault = enum { never_ready, never_transmitted, configure_fails };
        for ([_]Fault{ .never_ready, .never_transmitted, .configure_fails }) |fault| {
            // One byte, and the DMA, do not wait for it.
            if (fault == .never_ready and (count == 1 or count >= spi.dma_threshold)) continue;
            var bench: Bench = .{};
            bench.init();
            switch (fault) {
                inline else => |tag| @field(bench.model, @tagName(tag)) = true,
            }
            try expect_failure(&bench, error.Timeout, kind, count);
        }
    };
}

test "a DMA channel that starves, fails or does not start" {
    for (kinds) |kind| for ([_]usize{ 0, 1, 17, 39 }) |beats| {
        for ([_]spi.Side{ .receive, .transmit }) |side| {
            if (kind == .write and side == .receive) continue;
            for (0..3) |fault| {
                var bench: Bench = .{};
                bench.init();
                const channel = bench.model.channel_of(side);
                switch (fault) {
                    0 => channel.stall_after = beats,
                    1 => channel.fails_after = beats,
                    else => channel.start_fails = true,
                }
                const expected: spi.Error = if (fault != 0)
                    error.DmaFailed
                else if (side == .receive and beats < 38)
                    // The transmit channel goes on, and the buffer is full after two bytes.
                    error.Overrun
                else
                    error.Timeout;
                try expect_failure(&bench, expected, kind, 40);
            }
        }
    };
}

test "a preemption longer than the time-out does no harm" {
    // The slow byte outlasts the polls that come before a time-out starts.
    for ([_]usize{ 2, 100 }) |byte_time| for (kinds) |kind| for ([_]usize{ 1, 2, 15, 16, 24 }) |count| {
        var accesses: usize = 0;
        {
            var bench: Bench = .{};
            bench.init();
            bench.model.byte_time = byte_time;
            try bench.run(kind, count);
            accesses = bench.model.accesses;
        }
        for (0..accesses) |preempt_at| {
            var bench: Bench = .{};
            bench.init();
            bench.model.byte_time = byte_time;
            bench.model.preempt_at = preempt_at;
            bench.model.preempt_us = 10_000;
            try bench.run(kind, count);
            try testing.expectEqual(null, bench.model.preempt_at);
        }
    };
}

const Preempting = struct {
    var engine: *spi.Engine(*Model) = undefined;
    var refused: usize = 0;

    fn isr(_: *Model) void {
        var byte: [1]u8 = undefined;
        testing.expectError(error.Busy, engine.transfer(null, .{ .bytes = "x" }, &byte, 1)) catch @panic("the ISR got the bus");
        testing.expectError(error.Busy, engine.select(&byte)) catch @panic("the ISR selected a device");
        refused += 1;
    }
};

test "an ISR between any two accesses of a transfer gets Busy" {
    for (kinds) |kind| for ([_]usize{ 1, 15, 16, 40 }) |count| {
        var bench: Bench = .{};
        bench.init();
        Preempting.engine = &bench.engine;
        Preempting.refused = 0;
        bench.model.isr = Preempting.isr;
        try bench.run(kind, count);
        try testing.expect(Preempting.refused > count);
    };
}

test "another driver on the SERCOM, and another device on the bus" {
    var bench: Bench = .{};
    bench.init();
    try bench.run(.read, 20);
    bench.model.other_owner = true;
    try testing.expectError(error.Busy, bench.run(.read, 20));
    try bench.expect_idle();
    try testing.expectEqual(0, bench.model.leaves);
    var a: u8 = 0;
    var b: u8 = 0;
    try testing.expectError(error.Busy, bench.engine.select(&a));
    bench.model.other_owner = false;
    try testing.expectEqual(null, bench.engine.selected);

    const fill: u8 = 0;
    const out: spi.Source = .{ .fill = &fill };
    try bench.engine.select(&a);
    try testing.expectError(error.Busy, bench.engine.select(&b));
    try testing.expectError(error.Busy, bench.engine.select(&a));
    try testing.expectError(error.Busy, bench.run(.read, 20));
    try testing.expectError(error.Busy, bench.engine.transfer(&b, out, null, 1));
    bench.model.exchanged = 0;
    bench.model.expected = out;
    try bench.engine.transfer(&a, out, null, 1);
    try bench.engine.transfer(&a, out, null, 20);
    try testing.expectEqual(21, bench.model.exchanged);
    bench.engine.deselect(&a);
    try testing.expectError(error.Busy, bench.engine.transfer(&a, out, null, 1));
    try bench.engine.select(&b);
    bench.engine.deselect(&b);
    try bench.run(.read, 20);
    bench.engine.shut_down();
    try testing.expect(bench.engine.phase == .off);
}

test "select puts the settings in place before the device sees its select" {
    var bench: Bench = .{};
    bench.init();
    const model = &bench.model;
    var device: u8 = 0;
    model.configure_fails = true;
    try testing.expectError(error.Timeout, bench.engine.select(&device));
    try testing.expectEqual(null, bench.engine.selected);
    try testing.expectEqual(1, model.leaves);
    try bench.expect_idle();
    model.configure_fails = false;
    for (0..2) |_| {
        try bench.engine.select(&device);
        try testing.expect(model.configured);
        try bench.expect_idle();
        bench.engine.deselect(&device);
    }
    try testing.expectEqual(2, model.configurations);
    try bench.run(.transceive, 20);
    try testing.expectEqual(2, model.configurations);
}
