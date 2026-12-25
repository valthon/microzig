const receive = @import("uart_receive.zig");

pub const Ip = enum { usart, eusart };
pub const Phase = enum { closed, open, stopping };

pub const Entry = error{ Parity, Framing }!u8;

fn Ring(comptime T: type) type {
    return struct {
        storage: []T,
        head: usize = 0,
        len: usize = 0,

        fn push(self: *@This(), value: T) void {
            const until_wrap = self.storage.len - self.head;
            const tail = if (self.len < until_wrap) self.head + self.len else self.len - until_wrap;
            self.storage[tail] = value;
            self.len += 1;
        }

        fn pop(self: *@This()) T {
            const value = self.storage[self.head];
            self.head += 1;
            if (self.head == self.storage.len) self.head = 0;
            self.len -= 1;
            return value;
        }
    };
}

pub const State = struct {
    rx: Ring(Entry),
    tx: Ring(u8),
    loss: enum { accepting, unreported, draining } = .accepting,
    sent: bool = false,

    pub fn init(rx: []Entry, tx: []u8) State {
        return .{ .rx = .{ .storage = rx }, .tx = .{ .storage = tx } };
    }

    fn lose(self: *State) void {
        self.rx.len = 0;
        if (self.loss == .accepting) self.loss = .unreported;
    }

    pub fn rx_service(self: *State, io: anytype, depth: usize, comptime ip: Ip) void {
        if (io.overrun()) {
            self.lose();
            io.clear_overrun();
        }
        for (0..depth) |_| {
            if (!io.data_ready()) break;
            const frame = io.pop(ip);
            if (self.loss != .accepting) continue;
            if (self.rx.len == self.rx.storage.len) {
                self.lose();
            } else {
                self.rx.push(receive.byte(frame.data, frame.parity, frame.framing));
            }
        }
        io.ack_rx(ip);
        const ready = io.data_ready();
        const overflow = io.overrun();
        if (overflow) {
            self.lose();
            io.clear_overrun();
        }
        if (ready or overflow) {
            io.pend_rx();
        } else if (self.loss == .draining) {
            self.loss = .accepting;
        }
    }

    pub fn read_one(self: *State, io: anytype, progress: bool) error{ Overrun, Parity, Framing }!?u8 {
        if (self.loss == .unreported) {
            if (progress) return null;
            self.loss = .draining;
            io.pend_rx();
            return error.Overrun;
        }
        if (self.rx.len == 0) return null;
        if (progress) {
            _ = self.rx.storage[self.rx.head] catch return null;
        }
        return try self.rx.pop();
    }

    pub fn write_one(self: *State, io: anytype, byte: u8) bool {
        if (self.tx.len == self.tx.storage.len) return false;
        const start_feed = self.tx.len == 0;
        self.tx.push(byte);
        if (start_feed) {
            io.feed(true);
            if (io.space()) io.pend_tx();
        }
        return true;
    }

    pub fn tx_service(self: *State, io: anytype, depth: usize, comptime ip: Ip) void {
        for (0..depth) |index| {
            if (self.tx.len == 0 or !io.space()) break;
            // The shifter can have gone idle while this IRQ was waiting.
            if (index == 0) io.clear_completion();
            io.push(self.tx.pop());
            self.sent = true;
        }
        if (self.tx.len == 0) io.feed(false);
        if (ip == .eusart) io.ack_tx();
        if (self.tx.len != 0 and io.space()) io.pend_tx();
    }

    pub fn tx_idle(self: *const State, io: anytype) bool {
        return self.tx.len == 0 and (!self.sent or io.complete());
    }

    pub fn readv(self: *State, chunks: []const []u8, io: anytype, limit: anytype) receive.Error!usize {
        var count: usize = 0;
        for (chunks) |chunk| for (chunk) |*byte| {
            for (0..@max(limit.budget, 1)) |_| {
                const cs = io.lock();
                defer cs.leave();
                if (count != 0 and limit.expired()) return count;
                if (try self.read_one(io, count != 0)) |value| {
                    byte.* = value;
                    count += 1;
                    break;
                }
                if (count != 0) return count;
                if (limit.expired()) return error.Timeout;
            } else return error.Timeout;
        };
        return count;
    }

    pub fn writev(self: *State, chunks: []const []const u8, io: anytype, limit: anytype) receive.Error!usize {
        var count: usize = 0;
        for (chunks) |chunk| for (chunk) |byte| {
            for (0..@max(limit.budget, 1)) |_| {
                const cs = io.lock();
                defer cs.leave();
                if (limit.expired()) return if (count != 0) count else error.Timeout;
                if (self.write_one(io, byte)) {
                    count += 1;
                    break;
                }
                if (count != 0) return count;
            } else return error.Timeout;
        };
        return count;
    }

    pub fn flush(self: *State, io: anytype, limit: anytype) error{Timeout}!void {
        for (0..@max(limit.budget, 1)) |_| {
            const cs = io.lock();
            defer cs.leave();
            if (self.tx_idle(io)) return;
            if (limit.expired()) break;
        }
        return error.Timeout;
    }
};

/// UART view of the shared EUSART RXDATA field (RM §21.5.16).
pub fn eusart_frame(raw: u16) receive.Frame {
    const AsyncData = packed struct(u16) { data: u9, parity: bool, framing: bool, reserved: u5 };
    const frame: AsyncData = @bitCast(raw);
    return .{ .data = @truncate(frame.data), .parity = frame.parity, .framing = frame.framing };
}

pub fn deinit(phase: *Phase, io: anytype, limit: anytype) !void {
    if (phase.* == .closed) return;
    if (phase.* == .open) try io.flush(limit);
    io.mask();
    phase.* = .stopping;
    try io.disable();
    io.release();
    phase.* = .closed;
}

const testing = @import("std").testing;

const Limit = struct {
    budget: u32 = 2,
    elapsed: bool = false,

    fn expired(self: Limit) bool {
        return self.elapsed;
    }
};

const Fifo = struct {
    input: [16]u16 = undefined,
    index: usize = 0,
    end: usize = 0,
    output: [16]u8 = undefined,
    written: usize = 0,
    inject_at_sample: ?u16 = null,
    inject_at_ack: ?u16 = null,
    overflow_at_ack: bool = false,
    overflow: bool = false,
    rx_latched: bool = false,
    rx_pends: usize = 0,
    tx_pends: usize = 0,
    tx_space: usize = 0,
    feeding: bool = false,
    completion: bool = true,
    space_at_ack: bool = false,
    shifter_idle: bool = true,
    locked: bool = false,
    lose_after_unlock: ?*State = null,

    fn arrive(self: *Fifo, raw: u16) void {
        self.input[self.end] = raw;
        self.end += 1;
        self.rx_latched = true;
    }

    fn lock(self: *Fifo) Lock {
        testing.expect(!self.locked) catch @panic("nested foreground lock");
        self.locked = true;
        return .{ .fifo = self };
    }

    const Lock = struct {
        fifo: *Fifo,

        fn leave(self: Lock) void {
            self.fifo.locked = false;
            if (self.fifo.lose_after_unlock) |uart| {
                uart.lose();
                self.fifo.lose_after_unlock = null;
            }
        }
    };

    fn data_ready(self: *Fifo) bool {
        const ready = self.index != self.end;
        if (ready) if (self.inject_at_sample) |raw| {
            self.inject_at_sample = null;
            self.arrive(raw);
        };
        return ready;
    }

    fn overrun(self: *Fifo) bool {
        return self.overflow;
    }

    fn clear_overrun(self: *Fifo) void {
        self.overflow = false;
    }

    fn pop(self: *Fifo, comptime ip: Ip) receive.Frame {
        testing.expect(self.index < self.end) catch @panic("empty FIFO pop");
        const value = self.input[self.index];
        self.index += 1;
        return switch (ip) {
            .usart => .{
                .data = @truncate(value),
                .parity = value & 0x200 != 0,
                .framing = value & 0x400 != 0,
            },
            .eusart => eusart_frame(value),
        };
    }

    fn ack_rx(self: *Fifo, comptime ip: Ip) void {
        if (self.inject_at_ack) |raw| {
            self.arrive(raw);
            self.inject_at_ack = null;
        }
        if (self.overflow_at_ack) {
            self.overflow = true;
            self.overflow_at_ack = false;
        }
        if (ip == .eusart) self.rx_latched = false;
    }

    fn pend_rx(self: *Fifo) void {
        self.rx_pends += 1;
    }

    fn feed(self: *Fifo, enabled: bool) void {
        if (enabled) testing.expect(self.locked) catch @panic("feed enabled outside foreground lock");
        self.feeding = enabled;
    }

    fn space(self: *Fifo) bool {
        return self.tx_space != 0;
    }

    fn clear_completion(self: *Fifo) void {
        self.completion = false;
    }

    fn push(self: *Fifo, value: u8) void {
        testing.expect(self.feeding and self.tx_space != 0) catch @panic("TX requires enabled feed and space");
        testing.expect(!self.completion) catch @panic("stale TXC before first hardware write");
        self.output[self.written] = value;
        self.written += 1;
        self.tx_space -= 1;
        self.shifter_idle = false;
    }

    fn ack_tx(self: *Fifo) void {
        if (self.space_at_ack) self.tx_space = 1;
    }

    fn pend_tx(self: *Fifo) void {
        self.tx_pends += 1;
    }

    fn complete(self: *Fifo) bool {
        return self.completion and self.shifter_idle;
    }
};

test "both UART RX traces attribute late errors and repend an arrival during acknowledgement" {
    inline for (.{ Ip.usart, Ip.eusart }) |ip| {
        var entries: [4]Entry = undefined;
        var tx: [1]u8 = undefined;
        var uart = State.init(&entries, &tx);
        var fifo: Fifo = .{};
        fifo.arrive(0x11);
        fifo.inject_at_sample = 0x222;
        fifo.inject_at_ack = 0x433;
        uart.rx_service(&fifo, 2, ip);
        try testing.expectEqual(@as(usize, 2), fifo.index);
        try testing.expectEqual(@as(usize, 1), fifo.rx_pends);
        fifo.arrive(0x44);
        uart.rx_service(&fifo, 2, ip);
        try testing.expectEqual(@as(usize, 4), fifo.index);
        try testing.expectEqual(@as(usize, 1), fifo.rx_pends);

        var bytes: [3]u8 = undefined;
        try testing.expectEqual(@as(usize, 1), try uart.readv(&.{ bytes[0..0], bytes[0..1], bytes[1..] }, &fifo, Limit{}));
        try testing.expectEqual(@as(u8, 0x11), bytes[0]);
        try testing.expectError(error.Parity, uart.readv(&.{&bytes}, &fifo, Limit{}));
        try testing.expectError(error.Framing, uart.readv(&.{&bytes}, &fifo, Limit{}));
        try testing.expectEqual(@as(usize, 1), try uart.readv(&.{&bytes}, &fifo, Limit{}));
        try testing.expectEqual(@as(u8, 0x44), bytes[0]);
        try testing.expectError(error.Timeout, uart.readv(&.{&bytes}, &fifo, Limit{ .elapsed = true }));
    }
}

test "empty EUSART RX service clears its latched watermark without popping" {
    var entries: [1]Entry = undefined;
    var tx: [1]u8 = undefined;
    var uart = State.init(&entries, &tx);
    var fifo: Fifo = .{ .rx_latched = true };
    uart.rx_service(&fifo, 16, .eusart);
    try testing.expect(!fifo.rx_latched);
    try testing.expectEqual(@as(usize, 0), fifo.rx_pends);
}

test "ring exhaustion and independent hardware overrun require acknowledgement and an empty FIFO" {
    inline for (.{ false, true }) |hardware| {
        var entries: [1]Entry = undefined;
        var tx: [1]u8 = undefined;
        var uart = State.init(&entries, &tx);
        var fifo: Fifo = .{};
        fifo.arrive(1);
        if (hardware) {
            fifo.overflow_at_ack = true;
        } else {
            fifo.arrive(2);
        }
        uart.rx_service(&fifo, 2, .eusart);
        try testing.expectEqual(@as(usize, 0), uart.rx.len);
        try testing.expectEqual(@as(?u8, null), try uart.read_one(&fifo, true));
        const pends = fifo.rx_pends;
        var dest: [1]u8 = undefined;
        try testing.expectEqual(@as(usize, 0), try uart.readv(&.{dest[0..0]}, &fifo, Limit{}));
        try testing.expectError(error.Overrun, uart.readv(&.{&dest}, &fifo, Limit{}));
        try testing.expectEqual(pends + 1, fifo.rx_pends);
        fifo.arrive(3);
        fifo.inject_at_ack = 4;
        uart.rx_service(&fifo, 2, .eusart);
        try testing.expectEqual(@as(usize, 0), uart.rx.len);
        uart.rx_service(&fifo, 2, .eusart);
        try testing.expectEqual(@as(usize, 0), uart.rx.len);
        fifo.arrive(5);
        uart.rx_service(&fifo, 2, .eusart);
        try testing.expectEqual(@as(usize, 1), try uart.readv(&.{&dest}, &fifo, Limit{}));
        try testing.expectEqual(@as(u8, 5), dest[0]);
    }
}

test "TX bounds refill, repends after clear and preserves short vectors" {
    var entries: [1]Entry = undefined;
    var tx: [3]u8 = undefined;
    var uart = State.init(&entries, &tx);
    var fifo: Fifo = .{ .tx_space = 3 };
    try testing.expectEqual(@as(usize, 0), try uart.writev(&.{""}, &fifo, Limit{ .elapsed = true }));
    try testing.expectError(error.Timeout, uart.writev(&.{"x"}, &fifo, Limit{ .elapsed = true }));
    try testing.expectEqual(@as(usize, 3), try uart.writev(&.{ "", "ab", "cd" }, &fifo, Limit{}));
    try testing.expectEqual(@as(usize, 1), fifo.tx_pends);
    try testing.expectError(error.Timeout, uart.writev(&.{"x"}, &fifo, Limit{}));
    uart.tx_service(&fifo, 2, .eusart);
    try testing.expect(fifo.feeding);
    try testing.expectEqualStrings("ab", fifo.output[0..fifo.written]);
    try testing.expectEqual(@as(usize, 2), fifo.tx_pends);

    fifo.tx_space = 0;
    fifo.completion = true;
    fifo.space_at_ack = true;
    uart.tx_service(&fifo, 2, .eusart);
    try testing.expectEqual(@as(usize, 3), fifo.tx_pends);
    try testing.expectEqual(@as(usize, 2), fifo.written);
    uart.tx_service(&fifo, 2, .eusart);
    try testing.expect(!fifo.feeding);
    try testing.expectEqualStrings("abc", fifo.output[0..fifo.written]);

    fifo.completion = true;
    try testing.expectEqual(@as(usize, 1), try uart.writev(&.{"d"}, &fifo, Limit{}));
    uart.tx_service(&fifo, 2, .eusart);
    try testing.expectEqualStrings("abcd", fifo.output[0..fifo.written]);
}

test "flush timeout keeps the queue live and requires fresh wire completion" {
    var entries: [1]Entry = undefined;
    var tx: [1]u8 = undefined;
    var uart = State.init(&entries, &tx);
    var fifo: Fifo = .{ .tx_space = 1 };
    try testing.expectEqual(@as(usize, 1), try uart.writev(&.{"a"}, &fifo, Limit{}));
    try testing.expectError(error.Timeout, uart.flush(&fifo, Limit{}));
    try testing.expect(fifo.feeding);
    uart.tx_service(&fifo, 2, .usart);
    try testing.expectError(error.Timeout, uart.flush(&fifo, Limit{}));
    fifo.completion = true;
    try testing.expectError(error.Timeout, uart.flush(&fifo, Limit{}));
    fifo.shifter_idle = true;
    try uart.flush(&fifo, Limit{ .elapsed = true });
}

test "deinit waits for flush and retries disable before releasing resources" {
    const Closing = struct {
        steps: []const enum { flush_timeout, flush_ok, mask, disable_timeout, disable_ok, release },

        fn flush(self: *@This(), _: Limit) error{Timeout}!void {
            const step = self.steps[0];
            self.steps = self.steps[1..];
            return switch (step) {
                .flush_timeout => error.Timeout,
                .flush_ok => {},
                else => @panic("unexpected flush"),
            };
        }

        fn mask(self: *@This()) void {
            testing.expect(self.steps[0] == .mask) catch @panic("unexpected mask");
            self.steps = self.steps[1..];
        }

        fn disable(self: *@This()) error{Timeout}!void {
            const step = self.steps[0];
            self.steps = self.steps[1..];
            return switch (step) {
                .disable_timeout => error.Timeout,
                .disable_ok => {},
                else => @panic("unexpected disable"),
            };
        }

        fn release(self: *@This()) void {
            testing.expect(self.steps[0] == .release) catch @panic("unexpected release");
            self.steps = self.steps[1..];
        }
    };
    var closing: Closing = .{ .steps = &.{
        .flush_timeout, .flush_ok, .mask, .disable_timeout, .mask, .disable_ok, .release,
    } };
    var phase: Phase = .open;
    try testing.expectError(error.Timeout, deinit(&phase, &closing, Limit{}));
    try testing.expectEqual(Phase.open, phase);
    try testing.expectError(error.Timeout, deinit(&phase, &closing, Limit{}));
    try testing.expectEqual(Phase.stopping, phase);
    try deinit(&phase, &closing, Limit{});
    try testing.expectEqual(Phase.closed, phase);
    try deinit(&phase, &closing, Limit{});
    try testing.expectEqual(@as(usize, 0), closing.steps.len);
}

test "RX yields at its FIFO budget even if live data is still ready" {
    var entries: [4]Entry = undefined;
    var tx: [1]u8 = undefined;
    var uart = State.init(&entries, &tx);
    var fifo: Fifo = .{};
    fifo.arrive(1);
    fifo.inject_at_sample = 2;
    uart.rx_service(&fifo, 1, .usart);
    try testing.expectEqual(@as(usize, 1), fifo.index);
    try testing.expectEqual(@as(usize, 1), fifo.rx_pends);
}

test "discontinuity during a vectored read returns the short count before the error" {
    var entries: [2]Entry = undefined;
    var tx: [1]u8 = undefined;
    var uart = State.init(&entries, &tx);
    var fifo: Fifo = .{};
    fifo.arrive(1);
    fifo.arrive(2);
    uart.rx_service(&fifo, 2, .usart);
    fifo.lose_after_unlock = &uart;
    var dest: [2]u8 = undefined;
    try testing.expectEqual(@as(usize, 1), try uart.readv(&.{ dest[0..1], dest[1..] }, &fifo, Limit{}));
    try testing.expectEqual(@as(u8, 1), dest[0]);
    try testing.expectError(error.Overrun, uart.readv(&.{&dest}, &fifo, Limit{}));
}
