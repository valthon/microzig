//! Runs the rings and the handlers of uart.zig on a model of the SERCOM, its DMA channel and time.
const std = @import("std");
const dmac = @import("dmac.zig");
const uart = @import("uart.zig");
const Seat = @import("sercom_tests.zig").Seat;
const testing = std.testing;

const transmit_size = 16;
const receive_size = 32;
const Machine = uart.Engine(*Model, transmit_size, receive_size);

const Character = struct { byte: u8, frame: bool = false, parity: bool = false };

/// Every access takes one microsecond, and an interrupt can come before each.
const Model = struct {
    machine: *Machine = undefined,
    /// In microseconds.
    byte_time: usize = 5,
    masked: bool = false,
    now: u64 = 0,
    accesses: usize = 0,
    /// Time that a preemption takes, before the first access from this number on that has no interrupts
    /// masked.
    preempt_at: ?usize = null,
    preempt_us: usize = 0,

    configured: bool = false,
    owned: bool = false,
    other_owner: bool = false,
    configure_fails: bool = false,
    leaves: usize = 0,
    holds: usize = 0,
    seat: ?Seat = null,

    // The DMA channel.
    part: []const u8 = "",
    moved: usize = 0,
    running: bool = false,
    stuck: bool = false,
    result: ?dmac.Result = null,
    starts: usize = 0,
    start_fails: bool = false,
    stop_fails: bool = false,
    /// Bytes until the channel ends with an error, or moves no further.
    fails_after: ?usize = null,
    stalls_after: ?usize = null,

    // The transmitter.
    data: ?u8 = null,
    shift: ?u8 = null,
    shift_left: usize = 0,
    complete: bool = false,
    never_transmitted: bool = false,
    sent: [1024]u8 = undefined,
    sent_count: usize = 0,

    // The receiver.
    loops_back: bool = false,
    line: []const Character = &.{},
    line_left: usize = 0,
    fifo: [2]Character = undefined,
    fifo_count: usize = 0,
    /// Complete, but still in the shift register.
    waiting: ?Character = null,
    overflow: bool = false,
    error_flag: bool = false,
    enabled: bool = false,
    in_handler: bool = false,
    handler_bytes: usize = 0,

    fn access(model: *Model) void {
        if (!model.masked and model.accesses >= model.preempt_at orelse std.math.maxInt(usize)) {
            model.preempt_at = null;
            const end = model.now + model.preempt_us;
            while (model.now < end) {
                model.tick();
                model.take_interrupts();
            }
        }
        model.accesses += 1;
        model.tick();
        model.take_interrupts();
    }

    fn take_interrupts(model: *Model) void {
        if (model.masked) return;
        model.masked = true;
        defer model.masked = false;
        model.poll_channel();
        if (!model.enabled or model.fifo_count == 0) return;
        model.in_handler = true;
        defer model.in_handler = false;
        model.handler_bytes = 0;
        model.machine.interrupt();
        // Otherwise the handler would run again without end.
        std.debug.assert(model.handler_bytes > 0 and model.handler_bytes <= 4);
        // A status that a byte still in the buffer does not explain is old.
        std.debug.assert(!model.overflow or model.fifo_count > 0);
    }

    fn poll_channel(model: *Model) void {
        std.debug.assert(model.masked);
        const result = model.result orelse return;
        model.result = null;
        model.machine.end_part(result);
    }

    fn tick(model: *Model) void {
        model.now += 1;
        model.move_beat();
        if (model.shift != null) {
            model.shift_left -= 1;
            if (model.shift_left == 0) model.finish_byte();
        }
        if (model.shift == null) if (model.data) |byte| {
            model.shift = byte;
            model.shift_left = model.byte_time;
            model.data = null;
        };
        if (model.line_left > 0) {
            model.line_left -= 1;
        } else if (model.line.len > 0) {
            model.arrive(model.line[0]);
            model.line = model.line[1..];
            model.line_left = model.byte_time;
        }
    }

    fn move_beat(model: *Model) void {
        if (!model.running or model.stuck or model.data != null) return;
        if (model.stalls_after == 0) return;
        if (model.stalls_after) |*left| left.* -= 1;
        if (model.fails_after) |*left| {
            if (left.* == 0) {
                model.fails_after = null;
                model.running = false;
                model.result = .bus_error;
                return;
            }
            left.* -= 1;
        }
        if (model.seat) |seat| seat.check();
        std.debug.assert(model.configured);
        model.data = model.part[model.moved];
        model.complete = false;
        model.moved += 1;
        if (model.moved < model.part.len) return;
        model.running = false;
        model.result = .done;
    }

    fn finish_byte(model: *Model) void {
        const byte = model.shift.?;
        model.shift = null;
        model.sent[model.sent_count] = byte;
        model.sent_count += 1;
        if (model.data == null) model.complete = true;
        if (model.loops_back) model.arrive(.{ .byte = byte });
    }

    fn arrive(model: *Model, character: Character) void {
        if (!model.configured) return;
        if (model.seat) |seat| seat.check();
        if (model.fifo_count == 2) {
            // DS 26.8.8. The next start bit finds the shift register full.
            if (model.waiting != null) {
                model.overflow = true;
                model.error_flag = true;
            } else model.waiting = character;
            return;
        }
        model.fifo[model.fifo_count] = character;
        model.fifo_count += 1;
        if (character.frame or character.parity) model.error_flag = true;
    }

    const CriticalSection = struct {
        model: *Model,
        was_masked: bool,

        pub fn leave(cs: CriticalSection) void {
            cs.model.masked = cs.was_masked;
            cs.model.access();
        }
    };

    pub fn enter_critical_section(model: *Model) CriticalSection {
        model.access();
        defer model.masked = true;
        return .{ .model = model, .was_masked = model.masked };
    }

    pub fn prevent_standby(model: *Model) void {
        model.holds += 1;
    }

    pub fn allow_standby(model: *Model) void {
        model.holds -= 1;
    }

    pub fn acquire(model: *Model) error{Busy}!void {
        if (model.other_owner) return error.Busy;
        if (model.seat) |seat| std.debug.assert(try seat.acquire() == .configure);
        std.debug.assert(!model.owned);
        model.owned = true;
    }

    pub fn leave(model: *Model) void {
        std.debug.assert(model.owned and !model.enabled and model.holds == 1);
        // The channel must not write to a block that another driver takes.
        std.debug.assert(!model.running or model.stuck);
        if (model.seat) |seat| seat.leave();
        model.leaves += 1;
        model.owned = false;
        model.configured = false;
        model.data = null;
        model.shift = null;
        model.complete = false;
        model.fifo_count = 0;
        model.waiting = null;
        model.overflow = false;
        model.error_flag = false;
    }

    pub fn configure(model: *Model) error{Timeout}!void {
        std.debug.assert(model.owned and model.holds == 1);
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

    pub fn timeout(model: *Model, us: u32) Timeout {
        return .{ .model = model, .start = model.now, .us = us };
    }

    pub fn enable_interrupt(model: *Model) void {
        std.debug.assert(model.configured);
        model.enabled = true;
        model.access();
    }

    pub fn disable_interrupt(model: *Model) void {
        model.enabled = false;
    }

    pub fn received(model: *Model) bool {
        model.access();
        return model.fifo_count > 0;
    }

    pub fn transmitted(model: *Model) bool {
        model.access();
        return model.complete and !model.never_transmitted;
    }

    fn is_sent(model: *Model) bool {
        return model.data == null and model.shift == null and !model.running and model.result == null;
    }

    pub fn status(model: *Model) uart.Status {
        model.access();
        std.debug.assert(model.fifo_count > 0);
        return .{ .parity = model.fifo[0].parity, .frame = model.fifo[0].frame, .overflow = model.overflow };
    }

    pub fn clear_errors(model: *Model, found: uart.Status) void {
        if (found.overflow) model.overflow = false;
        model.error_flag = false;
    }

    pub fn receive(model: *Model) u8 {
        model.access();
        std.debug.assert(model.in_handler and model.fifo_count > 0);
        model.handler_bytes += 1;
        const byte = model.fifo[0].byte;
        model.fifo[0] = model.fifo[1];
        model.fifo_count -= 1;
        if (model.waiting) |character| {
            model.fifo[model.fifo_count] = character;
            model.fifo_count += 1;
            model.waiting = null;
            if (character.frame or character.parity) model.error_flag = true;
        }
        return byte;
    }

    pub fn start_transmit(model: *Model, bytes: []const u8) error{Timeout}!void {
        std.debug.assert(model.masked and !model.running and !model.stuck and model.result == null);
        std.debug.assert(bytes.len > 0);
        model.starts += 1;
        if (model.start_fails) {
            model.stuck = true;
            return error.Timeout;
        }
        model.part = bytes;
        model.moved = 0;
        model.running = true;
    }

    pub fn poll_transmit(model: *Model) void {
        model.access();
        const was_masked = model.masked;
        model.masked = true;
        defer model.masked = was_masked;
        model.poll_channel();
    }

    pub fn stop_transmit(model: *Model) error{Timeout}!void {
        if (model.stop_fails) {
            model.stuck = true;
            model.result = null;
            return error.Timeout;
        }
        model.stuck = false;
        model.running = false;
        model.result = null;
    }
};

/// One port, with its receiver on the line of the test or on its own output.
pub const Bench = struct {
    model: Model = .{},
    machine: Machine = undefined,

    /// From `start` to `stop`, so another driver can't have the block in between.
    pub const keeps_claim = true;

    fn connect(bench: *Bench) void {
        bench.model.machine = &bench.machine;
        bench.machine = .{ .io = &bench.model };
    }

    fn init(bench: *Bench) !void {
        bench.connect();
        try bench.machine.start_up();
    }

    pub fn start(bench: *Bench, seat: Seat) !void {
        bench.model.seat = seat;
        bench.model.loops_back = true;
        try bench.init();
    }

    pub fn stop(bench: *Bench) void {
        bench.machine.shut_down();
    }

    pub fn exchange(bench: *Bench) !void {
        var buffer: [receive_size]u8 = undefined;
        for (0..4) |i| {
            const bytes = text[i..][0 .. 20 + i];
            try bench.send(bytes, plenty);
            try testing.expectEqualStrings(bytes, try bench.receive(&buffer, bytes.len));
        }
        try testing.expectEqual(uart.Errors{}, bench.machine.take_errors());
    }

    fn send(bench: *Bench, bytes: []const u8, timeout_us: u32) !void {
        const model = &bench.model;
        const sent = model.sent_count;
        var rest = bytes;
        while (rest.len > 0) {
            const count = try bench.machine.write(rest, timeout_us);
            try testing.expect(count > 0);
            rest = rest[count..];
        }
        try bench.machine.flush(timeout_us);
        try testing.expect(model.is_sent());
        try testing.expectEqualStrings(bytes, model.sent[sent..model.sent_count]);
    }

    fn receive(bench: *Bench, buffer: []u8, count: usize) ![]const u8 {
        var total: usize = 0;
        while (total < count) total += try bench.machine.read(buffer[total..], plenty);
        return buffer[0..total];
    }
};

const plenty = 10_000;
const text = text: {
    var bytes: [200]u8 = undefined;
    @setEvalBranchQuota(2_000);
    for (&bytes, 0..) |*byte, i| byte.* = @truncate(i * 7 + i / 32 + 1);
    break :text bytes;
};

test "bytes go out once and in order, with the DMA interrupt between any two accesses" {
    for ([_]usize{ 1, 15, 16, 17, 50 }) |length| {
        var accesses: usize = 0;
        while (true) : (accesses += 1) {
            var bench: Bench = .{};
            try bench.init();
            // The first one moves the start in the ring.
            try bench.send(text[0..5], plenty);
            bench.model.preempt_at = bench.model.accesses + accesses;
            // Longer than the time-out, and enough to send all of the ring.
            bench.model.preempt_us = 2 * transmit_size * bench.model.byte_time;
            try bench.send(text[0..length], 100);
            try bench.send(text[0..3], plenty);
            if (bench.model.preempt_at != null) break;
        }
        try testing.expect(accesses > length);

        var masked: Bench = .{};
        try masked.init();
        masked.model.masked = true;
        try masked.send(text[0..5], plenty);
        try masked.send(text[0..length], plenty);
    }
}

test "a write takes what fits and waits only for a full ring" {
    var bench: Bench = .{};
    try bench.init();
    const model = &bench.model;
    model.stalls_after = 0;
    try testing.expectEqual(0, try bench.machine.write("", 0));
    try testing.expectEqual(0, model.starts);
    try testing.expectEqual(transmit_size, try bench.machine.write(&text, 0));
    const start = model.now;
    try testing.expectError(error.Timeout, bench.machine.write("a", 100));
    try testing.expect(model.now - start >= 100 and model.now - start < 120);
    try testing.expectError(error.Timeout, bench.machine.flush(100));
    // Never waits, and drops all of it.
    const before = model.now;
    bench.machine.offer("lost");
    try testing.expect(model.now - before < 5);
    model.stalls_after = null;
    try testing.expectEqual(1, try bench.machine.write("a", plenty));
    try bench.machine.flush(plenty);
    try testing.expectEqualStrings(text[0..transmit_size] ++ "a", model.sent[0..model.sent_count]);
    bench.machine.offer(text[0..20]);
    try bench.machine.flush(plenty);
    try testing.expectEqualStrings(text[0..transmit_size], model.sent[transmit_size + 1 .. model.sent_count]);
    try testing.expectEqual(uart.Errors{}, bench.machine.take_errors());
}

test "flush before the first byte, and without the end of the last one" {
    for ([_]bool{ false, true }) |masked| {
        var bench: Bench = .{};
        try bench.init();
        bench.model.masked = masked;
        try bench.machine.flush(0);
        try bench.send(text[0..3], plenty);
        try bench.machine.flush(0);
        bench.model.never_transmitted = true;
        _ = try bench.machine.write("a", plenty);
        const start = bench.model.now;
        try testing.expectError(error.Timeout, bench.machine.flush(200));
        try testing.expect(bench.model.now - start < 220);
    }
}

test "a DMA error is reported until it is taken, and drops the ring" {
    for (0..17) |fault| for ([_]bool{ false, true }) |masked| {
        var bench: Bench = .{};
        try bench.init();
        const model = &bench.model;
        model.masked = masked;
        try bench.send(text[0..9], plenty);
        if (fault == 16) model.start_fails = true else model.fails_after = fault;
        const starts = model.starts;
        const result: anyerror!void = if (bench.machine.write(text[0..transmit_size], plenty)) |_| bench.machine.flush(plenty) else |err| err;
        try testing.expectError(error.DmaFailed, result);
        model.start_fails = false;
        for (0..2) |_| {
            try testing.expectError(error.DmaFailed, bench.machine.write("a", plenty));
            try testing.expectError(error.DmaFailed, bench.machine.write("", plenty));
            try testing.expectError(error.DmaFailed, bench.machine.flush(plenty));
        }
        // The ring wraps, so the part after the fault may have been the second one.
        try testing.expect(model.starts <= starts + 2);
        try testing.expect(!model.running and !model.stuck);
        try testing.expectEqual(uart.Errors{ .transmit_failed = true }, bench.machine.take_errors());
        try testing.expectEqual(uart.Errors{}, bench.machine.take_errors());
        // The last bytes before the fault can still be in the block.
        for (0..4 * model.byte_time) |_| model.tick();
        try bench.send(text[0..30], plenty);
    };
}

test "each combination of errors, on each of three bytes" {
    for (0..64) |combination| for ([_]bool{ false, true }) |held| {
        var line: [3]Character = undefined;
        var good: [3]u8 = undefined;
        var good_count: usize = 0;
        var expected: uart.Errors = .{};
        for (&line, 0..) |*character, i| {
            const bits = combination >> @intCast(2 * i);
            character.* = .{ .byte = text[i], .frame = bits & 1 != 0, .parity = bits & 2 != 0 };
            expected.frame = expected.frame or character.frame;
            expected.parity = expected.parity or character.parity;
            if (character.frame or character.parity) continue;
            good[good_count] = text[i];
            good_count += 1;
        }
        var bench: Bench = .{};
        try bench.init();
        const model = &bench.model;
        model.masked = held;
        model.line = &line;
        for (0..100) |_| model.access();
        // Two in the buffer and one in the shift register.
        if (held) try testing.expectEqual(2, model.fifo_count);
        model.masked = false;
        for (0..10) |_| model.access();
        try testing.expect(!model.error_flag and !model.overflow and model.fifo_count == 0);
        try testing.expectEqual(expected, bench.machine.take_errors());
        try testing.expectEqual(uart.Errors{}, bench.machine.take_errors());
        var buffer: [4]u8 = undefined;
        const count = bench.machine.read(&buffer, 0) catch |err| switch (err) {
            error.Timeout => 0,
            else => return err,
        };
        try testing.expectEqualStrings(good[0..good_count], buffer[0..count]);
    };
}

test "bytes that come faster than the handler or the reader" {
    var line: [receive_size + 8]Character = undefined;
    for (&line, text[0..line.len]) |*character, byte| character.* = .{ .byte = byte };
    var buffer: [receive_size + 8]u8 = undefined;

    var held: Bench = .{};
    try held.init();
    held.model.masked = true;
    held.model.line = line[0..5];
    for (0..100) |_| held.model.access();
    try testing.expect(held.model.overflow);
    held.model.masked = false;
    // The buffer is good. The data sheet does not say which byte the shift register keeps.
    try testing.expectEqualStrings(text[0..3], try held.receive(&buffer, 3));
    try testing.expectEqual(uart.Errors{ .overrun = true }, held.machine.take_errors());
    try testing.expect(!held.model.overflow);

    var full: Bench = .{};
    try full.init();
    full.model.line = &line;
    for (0..1_000) |_| full.model.access();
    try testing.expectEqualStrings(text[0..receive_size], try full.receive(&buffer, receive_size));
    try testing.expectEqual(uart.Errors{ .overrun = true }, full.machine.take_errors());
    full.model.line = line[0..3];
    try testing.expectEqualStrings(text[0..3], try full.receive(&buffer, 3));
    try testing.expectEqual(uart.Errors{}, full.machine.take_errors());
}

test "the handler does not hold the CPU while bytes keep coming" {
    var line: [100]Character = undefined;
    for (&line, text[0..line.len]) |*character, byte| character.* = .{ .byte = byte };
    var bench: Bench = .{};
    try bench.init();
    // A byte comes with every access. The model checks the length of each run.
    bench.model.byte_time = 0;
    bench.model.line = &line;
    for (0..200) |_| bench.model.access();
    try testing.expect(bench.machine.take_errors().overrun);
}

test "reads get every byte in order, with the receive interrupt between any two accesses" {
    var line: [60]Character = undefined;
    for (&line, text[0..line.len]) |*character, byte| character.* = .{ .byte = byte };
    var buffer: [line.len]u8 = undefined;
    var accesses: usize = 0;
    while (true) : (accesses += 1) {
        var bench: Bench = .{};
        try bench.init();
        bench.model.line = &line;
        bench.model.preempt_at = bench.model.accesses + accesses;
        // Longer than the time-out.
        bench.model.preempt_us = 100;
        var total: usize = 0;
        while (total < line.len) total += try bench.machine.read(buffer[total..@min(total + 7, line.len)], 50);
        try testing.expectEqualStrings(text[0..line.len], &buffer);
        try testing.expectEqual(uart.Errors{}, bench.machine.take_errors());
        if (bench.model.preempt_at != null) break;
    }
}

test "a read ends, with and without interrupts" {
    for ([_]bool{ false, true }) |masked| {
        var bench: Bench = .{};
        try bench.init();
        bench.model.masked = masked;
        var buffer: [4]u8 = undefined;
        try testing.expectEqual(0, try bench.machine.read(&.{}, plenty));
        const start = bench.model.now;
        try testing.expectError(error.Timeout, bench.machine.read(&buffer, 100));
        try testing.expect(bench.model.now - start >= 100 and bench.model.now - start < 110);
    }
}

test "the end of a port, at any time" {
    const line: [4]Character = @splat(.{ .byte = 'x' });
    for (0..120) |delay| for ([_]bool{ false, true }) |stop_fails| {
        var bench: Bench = .{};
        try bench.init();
        const model = &bench.model;
        model.line = &line;
        _ = try bench.machine.write(text[0..10], 0);
        for (0..delay) |_| model.access();
        model.stop_fails = stop_fails;
        try testing.expectEqual(1, model.holds);
        bench.machine.shut_down();
        try testing.expectEqual(0, model.holds);
        try testing.expect(!model.owned and !model.configured and !model.enabled and !model.masked);
        try testing.expectEqual(1, model.leaves);
        const starts = model.starts;
        const sent = model.sent_count;
        bench.machine.offer("dropped");
        bench.machine.interrupt();
        for (0..200) |_| model.access();
        var buffer: [4]u8 = undefined;
        try testing.expectError(error.NotConnected, bench.machine.write("a", 0));
        try testing.expectError(error.NotConnected, bench.machine.flush(0));
        try testing.expectError(error.NotConnected, bench.machine.read(&buffer, 0));
        try testing.expectEqual(uart.Errors{}, bench.machine.take_errors());
        try testing.expectEqual(starts, model.starts);
        try testing.expectEqual(sent, model.sent_count);

        // It starts again on a channel that works, and with empty rings.
        model.stop_fails = false;
        model.stuck = false;
        model.running = false;
        model.line = &.{};
        try bench.machine.start_up();
        try bench.machine.flush(0);
        try testing.expectError(error.Timeout, bench.machine.read(&buffer, 0));
        try bench.send(text[0..20], plenty);
    };
}

test "a port that does not start" {
    var bench: Bench = .{};
    bench.connect();
    bench.model.other_owner = true;
    try testing.expectError(error.Busy, bench.machine.start_up());
    try testing.expectEqual(0, bench.model.leaves);
    try testing.expectEqual(0, bench.model.holds);
    bench.model.other_owner = false;
    bench.model.configure_fails = true;
    try testing.expectError(error.Timeout, bench.machine.start_up());
    try testing.expectEqual(1, bench.model.leaves);
    try testing.expectEqual(0, bench.model.holds);
    try testing.expect(!bench.model.owned and !bench.model.enabled);
    try testing.expectError(error.NotConnected, bench.machine.write("a", 0));
    bench.model.configure_fails = false;
    try bench.machine.start_up();
    try bench.send(text[0..20], plenty);
}
