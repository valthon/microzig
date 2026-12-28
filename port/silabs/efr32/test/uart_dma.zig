const std = @import("std");
const t = std.testing;
const Port = @import("uart").Port(Model);

// RM §§21.3.2.5–6, 21.3.2.14, 25.3.1.6, 25.3.9, 25.7.27.
// One request per octet. DST reaches one past the end before the
// four-word descriptor reload. IF.DONE is sticky across reload.
const Model = struct {
    now_us: u64 = 0,
    interrupt_at: ?usize = null,
    delay_us: u64 = 0,
    arrivals: usize = 0,
    during_copy: enum { none, framing, parity, overrun, dma } = .none,
    reads: usize = 0,
    pause: usize = 0,
    ring: ?*[2048]u8 = null,
    dst: usize = 0,
    done: bool = false,
    fault: bool = false,
    rxof: bool = false,
    ferr: bool = false,
    perr: bool = false,
    queued: usize = 0,
    rx_fifo: [16]u8 = undefined,
    in_flight: ?u8 = null,
    hold: bool = false,
    burst_on_enable: bool = false,
    shared: ?*bool = null,
    owned: bool = false,
    pending: bool = false,
    event: usize = 0,
    inject: usize = 0,
    interrupt_us: u64 = 653,
    paused_while_disabled: bool = false,
    burst: usize = 0,
    stop_error: bool = false,
    paused_us: u32 = 0,
    panic_writer: ?*Port = null,
    panic_written: ?usize = null,

    source: ?[]const u8 = null,
    tx_done: bool = false,
    fifo: usize = 0,
    shifting: bool = false,
    wire: [8192]u8 = undefined,
    count: usize = 0,
    enabled: bool = false,
    timeout: bool = false,
    stalled: bool = false,
    steps: usize = 16,

    fn step(m: *Model) void {
        m.event += 1;
        if (m.event == m.inject) {
            m.now_us += m.interrupt_us;
            if (m.hold) {
                m.hold = false;
                m.service();
            }
            m.traffic(m.burst);
        }
    }
    pub fn owner(m: *Model) *bool {
        return m.shared orelse &m.owned;
    }
    pub fn select(_: *Model, baud: u32) error{InvalidBaud}!struct { actual: u32, divider: u20 } {
        if (baud == 0) return error.InvalidBaud;
        return .{ .actual = baud, .divider = 0 };
    }
    pub fn prepare(m: *Model) error{Timeout}!void {
        m.step();
        _ = m.stop(true, true);
        m.queued = 0;
        m.fifo = 0;
        m.shifting = false;
        m.step();
    }
    pub fn enable(m: *Model, _: u20) error{Timeout}!void {
        m.command(.start);
        m.enabled = true;
        if (m.burst_on_enable) {
            m.now_us += 653;
            m.traffic(30);
            m.ferr = true;
        }
        if (m.timeout) return error.Timeout;
        m.wait_command(.sync);
    }
    pub fn disable(m: *Model) void {
        m.wait_command(.sync);
        m.command(.stop);
        m.enabled = false;
        m.wait_command(.sync);
    }
    pub fn command(m: *Model, comptime cmd: anytype) void {
        if (m.pending) @panic("command while synchronization pending");
        m.pending = true;
        if (cmd == .clear) m.discard_tx();
        m.step();
    }
    pub fn wait_command(m: *Model, comptime _: anytype) void {
        m.step();
        m.pending = false;
    }
    pub fn pause_tx(m: *Model, us: u32) void {
        m.paused_while_disabled = !m.enabled and m.owner().*;
        if (m.panic_writer) |port| {
            m.panic_writer = null;
            m.panic_written = port.write("panic");
        }
        m.paused_us = us;
        m.step();
    }
    pub fn status(m: *Model) bool {
        m.step();
        return m.queued != 0;
    }
    pub fn pop(m: *Model) u8 {
        const b = m.rx_fifo[0];
        m.queued -= 1;
        std.mem.copyForwards(u8, m.rx_fifo[0..m.queued], m.rx_fifo[1..][0..m.queued]);
        m.step();
        return b;
    }
    pub fn clear_underflow(m: *Model) void {
        m.step();
    }
    pub fn close(m: *Model) void {
        std.debug.assert(!m.enabled and m.ring == null and m.owner().*);
        m.step();
        m.enabled = false;
    }
    pub fn arm(m: *Model, ring: *[2048]u8, _: *[4]u32) void {
        m.ring = ring;
        m.dst = 0;
        m.done = false;
        // RXFL is still asserted after a channel stop. Old queued frames
        // will request transfers as soon as the channel is armed again.
        m.step();
        m.service();
    }
    // RM §25.3.7. The third word replaces DST. Reload itself neither
    // transfers a frame nor clears the per-descriptor interrupt flag.
    fn load_word(m: *Model, index: usize) void {
        if (index == 2) m.dst = 0;
    }
    fn push(m: *Model, b: u8) void {
        if (!m.enabled) return;
        if (m.queued == 16) {
            m.rxof = true;
            return;
        }
        m.rx_fifo[m.queued] = b;
        m.queued += 1;
        m.service();
    }
    fn service(m: *Model) void {
        const ring = m.ring orelse return;
        while (m.queued != 0 or m.in_flight != null) {
            if (m.in_flight == null) {
                m.in_flight = m.rx_fifo[0];
                m.queued -= 1;
                if (m.queued != 0) std.mem.copyForwards(u8, m.rx_fifo[0..m.queued], m.rx_fifo[1..][0..m.queued]);
            }
            if (m.hold) return;
            ring[m.dst] = m.in_flight.?;
            m.in_flight = null;
            m.dst += 1;
            if (m.dst == 2048) {
                m.done = true;
                for (0..4) |word| m.load_word(word);
            }
        }
    }
    fn traffic(m: *Model, n: usize) void {
        for (0..n) |i| m.push(@truncate(i));
    }
    fn read(m: *Model) void {
        m.step();
        m.reads += 1;
        if (m.reads == m.pause) {
            m.now_us += 653;
            for (0..31) |_| {
                m.push(42);
                m.tick();
            }
        }
    }
    pub fn now(m: *Model) u64 {
        m.read();
        return m.now_us;
    }
    pub fn destination(m: *Model, _: *[2048]u8) usize {
        m.read();
        return m.dst;
    }
    pub fn flags(m: *Model) struct { rx: bool, tx: bool, fault: bool } {
        m.read();
        return .{ .rx = m.done, .tx = m.tx_done, .fault = m.fault };
    }
    pub fn errors(m: *Model) struct { overrun: bool, bad: bool } {
        m.read();
        return .{ .overrun = m.rxof, .bad = m.ferr or m.perr };
    }
    pub fn clear_errors(m: *Model) void {
        m.rxof = false;
        m.ferr = false;
        m.perr = false;
        m.step();
    }
    pub fn clear_done(m: *Model) void {
        m.step();
        m.done = false;
    }
    pub fn barrier(_: *Model) void {}
    fn interrupt(m: *Model) void {
        m.interrupt_at = null;
        m.now_us += m.delay_us;
        switch (m.during_copy) {
            .none => {},
            .framing => m.ferr = true,
            .parity => m.perr = true,
            .overrun => m.rxof = true,
            .dma => m.fault = true,
        }
        for (0..m.arrivals) |_| m.push(0xee);
    }
    pub fn copy(m: *Model, dest: []u8, src: []const u8) void {
        if (m.interrupt_at) |offset| {
            if (offset <= src.len) {
                @memcpy(dest[0..offset], src[0..offset]);
                m.interrupt();
                @memcpy(dest[offset..], src[offset..]);
                return;
            }
            m.interrupt_at = offset - src.len;
        }
        @memcpy(dest, src);
    }
    pub fn check_ram(_: *Model, _: []const u8) void {}
    pub fn transmit(m: *Model, data: []const u8) void {
        std.debug.assert(m.source == null and data.len <= 2048 and data.len != 0);
        m.source = data;
        m.fill();
    }
    fn fill(m: *Model) void {
        if (m.stalled) return;
        for (0..m.steps) |_| {
            const s = m.source orelse break;
            if (m.fifo == 16) break;
            m.wire[m.count] = s[0];
            m.count += 1;
            m.fifo += 1;
            m.source = s[1..];
            if (s.len == 1) {
                m.tx_done = true;
                m.source = null;
            }
        }
    }
    fn tick(m: *Model) void {
        m.shifting = m.fifo != 0;
        if (m.shifting) m.fifo -= 1;
        m.fill();
    }
    pub fn complete(m: *Model) bool {
        m.read();
        return !m.shifting and m.fifo == 0;
    }
    pub fn stop(m: *Model, rx: bool, tx: bool) bool {
        m.step();
        if (rx) {
            if (m.in_flight != null) {
                m.ring.?[m.dst] = m.in_flight.?;
                m.in_flight = null;
            }
            m.ring = null;
        }
        m.step();
        if (m.stop_error) {
            m.fault = true;
            m.stop_error = false;
        }
        if (tx) {
            m.source = null;
            m.tx_done = false;
        }
        const fault = m.fault;
        m.fault = false;
        return fault;
    }
    pub fn discard_tx(m: *Model) void {
        m.fifo = 0;
        m.shifting = false;
    }
};
const Deadline = struct {
    model: *Model,
    budget: usize,
    pub fn expired(d: Deadline) bool {
        d.model.tick();
        return d.budget == 0;
    }
};

test "closed and setup failures, idle and busy entry points" {
    var p: Port = .{};
    var b: [4097]u8 = @splat(7);
    const limit = Deadline{ .model = &p.io, .budget = 5000 };
    p.poll();
    try t.expectEqual(0, try p.receive(&b));
    try t.expectEqual(0, p.write(&b));
    try t.expect(p.sent() and p.flush(limit));
    p.abort();
    p.deinit();
    try t.expectError(error.InvalidBaud, p.init(0));
    p.io.timeout = true;
    try t.expectError(error.Timeout, p.init(460800));
    p.io.timeout = false;
    try p.init(460800);
    try t.expectError(error.Busy, p.init(460800));
    try t.expect(p.sent() and p.flush(limit));
    p.io.push(9);
    p.abort();
    try t.expectEqual(0, try p.receive(&b));
    p.send(&b);
    try t.expectError(error.Busy, p.init(460800));
    try t.expect(!p.sent());
    try t.expectEqual(0, p.write(&b));
    p.io.push(7);
    var reply: [1]u8 = undefined;
    try t.expectEqual(1, try p.receive(&reply));
    try t.expectEqual(7, reply[0]);
    try t.expect(!p.flush(Deadline{ .model = &p.io, .budget = 0 }));
    try t.expect(p.flush(limit));
    try t.expectEqualSlices(u8, &b, p.io.wire[0..p.io.count]);
    try t.expect(p.io.complete());
    p.send(b[0..1]);
    try t.expect(p.sent());
    try t.expect(!p.io.complete());
    try t.expect(p.flush(limit));
    const n = p.write(&b);
    try t.expect(n > 16 and n <= 2048);
    @memset(&b, 1);
    try t.expect(p.flush(limit));
    for (p.io.wire[b.len + 1 .. p.io.count]) |byte| try t.expectEqual(7, byte);
    p.deinit();
    try t.expect(!p.io.enabled and p.io.ring == null);
}

test "every DST and phase of link load, DONE before or after final increment" {
    for (0..5) |words_loaded| for ([_]bool{ false, true }) |early| {
        var p: Port = .{};
        try p.init(460800);
        var b: [1]u8 = undefined;
        for (0..2047) |i| {
            p.io.push(@truncate(i));
            try t.expectEqual(1, try p.receive(&b));
            try t.expectEqual(@as(u8, @truncate(i)), b[0]);
        }
        p.io.done = early;
        try t.expectEqual(0, try p.receive(&b));
        p.io.ring.?[2047] = 91;
        p.io.dst = 2048;
        // Sample before the late flag, or partway through reload after it.
        const late = !early and words_loaded == 0;
        if (!late) p.io.done = true;
        for (0..words_loaded) |word| p.io.load_word(word);
        try t.expectEqual(1, try p.receive(&b));
        try t.expectEqual(91, b[0]);
        try t.expect(!p.io.done);
        if (late) p.io.done = true;
        for (words_loaded..4) |word| p.io.load_word(word);
        try t.expectEqual(0, try p.receive(&b));
        p.io.now_us += 100000;
        if (late) try t.expectError(error.Lost, p.receive(&b)) else try t.expectEqual(0, try p.receive(&b));
    };
}

test "short and long gaps, quiet, wrap, two laps, full and copy reserve" {
    for ([_]usize{ 0, 1, 1984, 1985, 2048, 4096 }) |n| {
        var p: Port = .{};
        try p.init(115200);
        var b: [2048]u8 = undefined;
        p.io.traffic(n);
        p.io.now_us = 2000000;
        if (n > 1984) try t.expectError(error.Lost, p.receive(&b)) else try t.expectEqual(n, try p.receive(&b));
        p.io.push(55);
        try t.expectEqual(1, try p.receive(&b));
        try t.expectEqual(55, b[0]);
    }
    for ([_]u64{ 100000, 200000 }) |gap| {
        var p: Port = .{};
        try p.init(115200);
        var b: [2048]u8 = undefined;
        p.io.traffic(1536);
        try t.expectEqual(1536, try p.receive(&b));
        p.io.traffic(512);
        p.io.now_us = gap;
        if (gap == 100000) try t.expectEqual(512, try p.receive(&b)) else try t.expectError(error.Lost, p.receive(&b));
    }
}

test "long gap raw end before DONE, negative delta, unread accumulation" {
    var p: Port = .{};
    try p.init(115200);
    var b: [2048]u8 = undefined;
    p.io.traffic(1536);
    _ = try p.receive(&b);
    p.io.traffic(512);
    p.io.done = false;
    p.io.dst = 2048;
    p.io.now_us += 200000;
    try t.expectEqual(512, try p.receive(&b));
    p.io.dst = 0;
    p.io.traffic(1000);
    p.poll();
    p.io.traffic(985);
    try t.expectError(error.Lost, p.receive(&b));
    p.io.traffic(100);
    p.poll();
    p.io.dst = 0;
    p.io.now_us += 200000;
    try t.expectError(error.Lost, p.receive(&b));
    p.io.dst = 2048;
    p.io.now_us += 200000;
    try t.expectError(error.Lost, p.receive(&b));
}

test "RX faults, lost ERROR, shared ERROR during TX and timeout preserves RX" {
    var p: Port = .{};
    try p.init(100000);
    var b: [32]u8 = @splat(9);
    for (0..5) |i| {
        p.io.push(1);
        switch (i) {
            0 => p.io.rxof = true,
            1 => p.io.ferr = true,
            2 => p.io.perr = true,
            3 => {
                p.io.ring = null;
                p.io.traffic(17);
            },
            else => {
                p.send(&b);
                p.io.fault = true;
            },
        }
        p.poll();
        p.io.push(4);
        try t.expectError(error.Lost, p.receive(&b));
        try t.expectEqual(1, try p.receive(&b));
        try t.expectEqual(4, b[0]);
        try t.expect(p.sent());
    }
    p.io.stalled = true;
    p.send(&b);
    p.io.push(5);
    p.io.now_us = 10000;
    try t.expect(!p.sent());
    p.io.now_us = 20000;
    try t.expect(p.sent() and p.io.source == null);
    try t.expectEqual(1, try p.receive(&b));
    try t.expectEqual(5, b[0]);
}

test "abort and deinit at every TX step release the source and discard FIFO" {
    for (0..83) |i| for ([_]bool{ true, false }) |close| {
        var p: Port = .{};
        try p.init(115200);
        var b: [64]u8 = @splat(1);
        p.io.steps = @min(i, 16);
        p.send(&b);
        p.io.push(2);
        for (0..i -| 16) |_| p.io.tick();
        if (close) p.deinit() else p.abort();
        try t.expect(p.io.source == null and (close or p.io.complete()) and p.sent());
        try t.expectEqual(0, try p.receive(&b));
        try t.expectEqual(!close, p.io.enabled);
    };
}

test "callback between reads around wrap and TX deadline, DONE wins" {
    for (1..18) |pause| {
        var p: Port = .{};
        try p.init(460800);
        var b: [2048]u8 = @splat(1);
        p.io.traffic(1500);
        _ = try p.receive(&b);
        p.io.traffic(540);
        _ = try p.receive(&b);
        const outgoing: [32]u8 = @splat(1);
        p.send(&outgoing);
        p.io.now_us = 11000;
        p.io.reads = 0;
        p.io.pause = pause;
        p.poll();
        _ = p.sent();
        var n = try p.receive(&b);
        n += try p.receive(b[n..]);
        try t.expect(p.io.reads >= pause);
        n += try p.receive(b[n..]);
        try t.expectEqual(31, n);
        for (b[0..n]) |byte| try t.expectEqual(42, byte);
        try t.expect(p.sent() and p.io.fifo != 0);
    }
}

test "random bursts and partial reads preserve every octet" {
    var p: Port = .{};
    try p.init(460800);
    var seed: u32 = 12345;
    var expected: [65536]u8 = undefined;
    var received: [65536]u8 = undefined;
    var sent: usize = 0;
    var got: usize = 0;
    while (sent < expected.len) {
        seed = seed *% 1664525 +% 1013904223;
        const n = @min(seed % 701 + 1, expected.len - sent);
        for (expected[sent..][0..n]) |*b| {
            seed = seed *% 1664525 +% 1013904223;
            b.* = @truncate(seed >> 16);
            p.io.push(b.*);
        }
        sent += n;
        p.io.now_us += n * 22;
        got += try p.receive(received[got..][0..@min(seed % 900, received.len - got)]);
        if (sent - got > 1000) got += try p.receive(received[got..]);
    }
    got += try p.receive(received[got..]);
    try t.expectEqualSlices(u8, &expected, received[0..got]);
}

test "a fault ends only the active chunk, the next starts from sent" {
    for ([_]bool{ false, true }) |lost_error| {
        var p: Port = .{};
        try p.init(460800);
        var data: [2049]u8 = @splat(0);
        data[2048] = 73;
        p.io.stalled = true;
        p.send(&data);
        p.io.stalled = false;
        if (lost_error) {
            p.io.now_us = 100000;
        } else {
            p.io.fault = true;
            p.poll();
            try t.expectError(error.Lost, p.receive(&data));
        }
        try t.expectEqual(0, p.io.count);
        try t.expect(!p.sent());
        try t.expectEqual(1, p.io.count);
        try t.expectEqual(73, p.io.wire[0]);
        try t.expect(p.sent());
    }
}

test "write observes DONE before reusing staging and flush waits through the last stop bit" {
    var p: Port = .{};
    try p.init(115200);
    try t.expectEqual(3, p.write("one"));
    try t.expectEqual(3, p.write("two"));
    try t.expect(p.sent());
    try t.expectEqualStrings("onetwo", p.io.wire[0..p.io.count]);
    for (0..6) |_| p.io.tick();
    try t.expect(!p.flush(Deadline{ .model = &p.io, .budget = 0 }));
    try t.expect(p.flush(Deadline{ .model = &p.io, .budget = 1 }));
}

test "short intervals count across two wraps with a partial read on each side" {
    var p: Port = .{};
    try p.init(460800);
    var bytes: [1024]u8 = undefined;
    for (0..5) |_| {
        p.io.traffic(1024);
        p.io.now_us += 22223;
        p.poll();
        try t.expectEqual(1, try p.receive(bytes[0..1]));
        try t.expectEqual(1023, try p.receive(bytes[1..]));
        for (bytes, 0..) |b, i| try t.expectEqual(@as(u8, @truncate(i)), b);
    }
}

test "reject rates above the qualified ceiling before opening hardware" {
    var p: Port = .{};
    try t.expectError(error.InvalidBaud, p.init(921601));
    try t.expectError(error.InvalidBaud, p.init(2000000));
    try t.expect(!p.io.enabled);
    try p.init(921600);
}

test "interrupt at every byte boundary of a nearly full wrapping copy" {
    for ([_]u32{ 460800, 921600 }) |baud| {
        for ([_]u64{ 653, 3000, 100000 }) |delay| {
            const arrivals: usize = @intCast(delay * baud / 10_000_000);
            // Leave room for a callback, then start at the unread limit.
            // Longer delays overwrite the oldest bytes or lap several times.
            for ([_]usize{ 1924, 1984 }) |n| {
                var p: Port = .{};
                try p.init(baud);
                var b: [2048]u8 = undefined;
                p.io.traffic(1024);
                _ = try p.receive(&b);
                p.io.traffic(1000);
                p.poll();
                p.io.traffic(n - 1000);
                p.poll();
                const snapshot = p;
                for (0..n + 1) |offset| {
                    p = snapshot;
                    p.io.interrupt_at = offset;
                    p.io.delay_us = delay;
                    p.io.arrivals = arrivals;
                    if (n + arrivals > 1984) {
                        try t.expectError(error.Lost, p.receive(&b));
                        p.io.push(99);
                        try t.expectEqual(1, try p.receive(&b));
                        try t.expectEqual(99, b[0]);
                    } else {
                        try t.expectEqual(n, try p.receive(&b));
                        for (b[0..n], 0..) |byte, i| try t.expectEqual(@as(u8, @truncate(if (i < 1000) i else i - 1000)), byte);
                        try t.expectEqual(arrivals, try p.receive(&b));
                        for (b[0..arrivals]) |byte| try t.expectEqual(0xee, byte);
                    }
                    try t.expect(p.io.interrupt_at == null);
                }
            }
        }
    }
}

test "a fault during the copy invalidates this receive exactly once" {
    inline for (.{ .framing, .parity, .overrun, .dma }) |fault| {
        var p: Port = .{};
        try p.init(921600);
        p.io.traffic(16);
        p.io.interrupt_at = 8;
        p.io.during_copy = fault;
        var b: [16]u8 = undefined;
        try t.expectError(error.Lost, p.receive(&b));
        p.io.push(77);
        try t.expectEqual(1, try p.receive(&b));
        try t.expectEqual(77, b[0]);
    }
}

test "callback at receiver enable cannot hide an error" {
    var p: Port = .{};
    p.io.burst_on_enable = true;
    try p.init(460800);
    var b: [32]u8 = undefined;
    try t.expectError(error.Lost, p.receive(&b));
    try t.expectEqual(0, try p.receive(&b));
}

test "second handle cannot capture an open EUSART and setup failure releases ownership" {
    var owner = false;
    var a: Port = .{};
    var b: Port = .{};
    a.io.shared = &owner;
    b.io.shared = &owner;
    try a.init(115200);
    try t.expectError(error.Busy, b.init(460800));
    a.deinit();
    b.io.timeout = true;
    try t.expectError(error.Timeout, b.init(460800));
    try t.expect(!owner and !b.io.enabled and b.io.ring == null);
    try a.init(115200);
}

test "a popped but unstored bad octet cannot cross loss or abort" {
    for ([_]bool{ true, false }) |aborting| {
        var p: Port = .{};
        try p.init(460800);
        p.io.hold = true;
        p.io.push(0xba);
        p.io.ferr = !aborting;
        var b: [16]u8 = undefined;
        if (aborting) p.abort() else try t.expectError(error.Lost, p.receive(&b));
        p.io.hold = false;
        p.io.push(42);
        try t.expectEqual(1, try p.receive(&b));
        try t.expectEqual(42, b[0]);
    }
}

test "multipart deinit and reopen cannot resume an old transfer" {
    var p: Port = .{};
    var data: [4097]u8 = @splat(1);
    try p.init(115200);
    p.send(&data);
    p.deinit();
    try p.init(115200);
    try t.expect(p.sent());
    try t.expectEqual(16, p.io.count);
    p.deinit();
    // Independently require init to establish idle even with stale fields.
    p.remaining = &data;
    p.tx_until = 100;
    try p.init(115200);
    try t.expect(p.sent());
}

test "pause and arrivals at each init, loss and transfer stop step" {
    for ([_]usize{ 0, 1, 30 }) |burst| for (0..4) |phase| {
        var at: usize = 1;
        while (true) : (at += 1) {
            var p: Port = .{};
            var b: [64]u8 = @splat(1);
            if (phase != 0) try p.init(460800);
            if (phase >= 2) p.send(&b);
            p.io.event = 0;
            p.io.inject = at;
            p.io.burst = burst;
            switch (phase) {
                0 => try p.init(460800),
                1 => {
                    p.io.ferr = true;
                    p.poll();
                },
                2 => p.abort(),
                else => p.deinit(),
            }
            if (p.io.event < at) break;
            if (phase == 3) {
                try t.expect(!p.io.enabled and p.io.ring == null and !p.io.owned);
                continue;
            }
            try t.expect(!p.io.pending and p.io.enabled and p.io.ring != null);
            if (phase == 2) try t.expect(p.io.paused_us >= 44);
            if (phase == 0 and p.io.dst > 0) try t.expectEqual(burst, p.io.dst);
            const loss = p.io.rxof or phase == 1;
            if (loss) try t.expectError(error.Lost, p.receive(&b));
            _ = try p.receive(&b);
            p.io.push(77);
            try t.expectEqual(1, try p.receive(&b));
            try t.expectEqual(77, b[0]);
        }
    };
}

test "ERROR first observed by either stop recovers both directions" {
    for ([_]bool{ false, true }) |rx_stop| {
        var p: Port = .{};
        try p.init(115200);
        var data: [32]u8 = @splat(0);
        p.send(if (rx_stop) &data else data[0..1]);
        p.io.push(99);
        p.io.stop_error = true;
        if (rx_stop) {
            p.io.ferr = true;
            p.poll();
        }
        try t.expect(p.sent());
        try t.expect(p.io.source == null and p.io.fifo == 0 and p.io.paused_us >= 174);
        try t.expectError(error.Lost, p.receive(&data));
        try t.expectEqual(0, try p.receive(&data));
    }
}

test "abort cancels a pending loss and all remaining chunks" {
    var p: Port = .{};
    try p.init(460800);
    var data: [2049]u8 = @splat(0);
    p.send(&data);
    p.io.ferr = true;
    p.poll();
    p.abort();
    try t.expect(p.sent());
    try t.expectEqual(0, try p.receive(&data));
}

test "a new overrun after flag clear survives the FIFO drain and rearm" {
    var p: Port = .{};
    try p.init(460800);
    p.io.hold = true;
    p.io.traffic(17);
    p.io.hold = false;
    p.io.ferr = true;
    // Five sample reads, two stop steps, then clear_errors.
    p.io.event = 0;
    p.io.inject = 8;
    p.io.burst = 30;
    var data: [32]u8 = undefined;
    try t.expectError(error.Lost, p.receive(&data));
    try t.expect(p.io.rxof and p.io.queued == 0);
    try t.expectError(error.Lost, p.receive(&data));
    try t.expectEqual(0, try p.receive(&data));
}

fn crossing(p: *Port, baud: u32, n: usize) !void {
    try p.init(baud);
    var buffer: [1024]u8 = undefined;
    for (0..2) |_| {
        p.io.traffic(1000);
        try t.expectEqual(1000, try p.receive(&buffer));
    }
    p.io.traffic(n);
    p.io.event = 0;
}

test "a lap during any wrapping sample step cannot be hidden by DONE clear" {
    // Clock, DST, IF, EUSART errors, clock, DONE clear, clock.
    for (1..8) |step| {
        var p: Port = .{};
        try crossing(&p, 921600, 58);
        p.io.inject = step;
        p.io.interrupt_us = 23000;
        p.io.burst = 2048;
        var data: [58]u8 = undefined;
        try t.expectError(error.Lost, p.receive(&data));
        p.io.push(77);
        try t.expectEqual(1, try p.receive(&data));
        try t.expectEqual(77, data[0]);
    }
}

fn hidden_lap(baud: u32, n: usize, ticks: u64) !void {
    var p: Port = .{};
    try crossing(&p, baud, n);
    p.io.inject = 6;
    p.io.interrupt_us = ticks;
    p.io.burst = 2048;
    var data: [58]u8 = undefined;
    try t.expectError(error.Lost, p.receive(&data));
}

test "a slow TIMER1 cannot hide a lap during DONE clear" {
    try hidden_lap(921600, 58, 21620);
}

test "a frame already on the line can finish a lap early" {
    try hidden_lap(115200, 48, 174260);
}

test "interruptions with independent timer and line clocks never return overwritten data" {
    var generator: std.Random.DefaultPrng = .init(314159);
    const random = generator.random();
    for ([_]u32{ 115200, 230400, 460800, 921600 }) |baud| {
        var successes: usize = 0;
        for (0..512) |i| {
            var p: Port = .{};
            const n = random.intRangeAtMost(usize, 48, 1984);
            try crossing(&p, baud, n);
            // One frame may already be in LDMA and sixteen in the FIFO.
            const pending = random.intRangeAtMost(usize, 0, 17);
            p.io.hold = true;
            p.io.traffic(pending);
            const timer = random.intRangeAtMost(u64, 860000, 1060000);
            const host = random.intRangeAtMost(u64, 980000, 1020000);
            const us = random.intRangeAtMost(u64, 0, 4096 * @as(u64, 10_000_000) / baud);
            const frame = 10_000_000_000_000; // ten bits, microseconds and ppm
            const phase = random.uintLessThan(u64, frame);
            // The previous sample preceded the n frames and the backlog.
            p.io.now_us = (n + pending) * 10_000_000 * timer / (baud * host);
            p.io.burst = @intCast((us * baud * host + phase) / frame);
            p.io.interrupt_us = us * timer / 1_000_000;
            p.io.inject = if (i % 2 == 0) 6 else random.intRangeAtMost(usize, 1, 7);

            var data: [1984]u8 = undefined;
            const got = p.receive(data[0..n]) catch |err| {
                try t.expectEqual(error.Lost, err);
                continue;
            };
            try t.expect(n + pending + p.io.burst <= 2048);
            try t.expectEqual(n, got);
            for (data[0..got], 0..) |byte, j| try t.expectEqual(@as(u8, @truncate(j)), byte);
            successes += 1;
        }
        try t.expect(successes > 0);
    }
}

test "shutdown holds ownership for two old octets before another handle starts" {
    for ([_]bool{ false, true }) |fail_enable| {
        var step: usize = 1;
        while (true) : (step += 1) {
            var shared = false;
            var old: Port = .{};
            old.io.shared = &shared;
            old.io.timeout = fail_enable;
            if (!fail_enable) {
                try old.init(115200);
                try t.expectEqual(3, old.write("old"));
            }
            old.io.event = 0;
            old.io.inject = step;
            if (fail_enable) try t.expectError(error.Timeout, old.init(115200)) else old.deinit();
            if (old.io.event < step) break;
            try t.expect(old.io.paused_while_disabled);
            try t.expect(old.io.paused_us >= 174);
            var next: Port = .{};
            next.io.shared = &shared;
            try next.init(921600);
            try t.expectEqual(3, next.write("new"));
            next.deinit();
        }
    }
}

test "panic write cannot start in the pause after ERROR cuts idle TX" {
    var p: Port = .{};
    try p.init(115200);
    try t.expectEqual(1, p.write("x"));
    try t.expect(p.sent());
    try t.expect(!p.io.complete());
    p.io.panic_writer = &p;
    p.io.fault = true;
    p.poll();
    try t.expectEqual(0, p.io.panic_written.?);
    try t.expectEqual(5, p.write("after"));
}
