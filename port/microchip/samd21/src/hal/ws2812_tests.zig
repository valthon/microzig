//! Runs the state machine of ws2812.zig on a model of the SERCOM, the DMA channel, the pin and the LEDs.
const std = @import("std");
const dmac = @import("dmac.zig");
const sercom = @import("sercom.zig");
const ws2812 = @import("ws2812.zig");
const Seat = @import("sercom_tests.zig").Seat;
const I2C_Bench = @import("i2c_tests.zig").Bench;
const testing = std.testing;

const Color = ws2812.Color;
const led_count = 3;
const bit_count = 24 * led_count;
const Engine = ws2812.Engine(*Model, led_count);

/// One tick is one SPI bit.
const ticks_per_us = 3;

/// The data line as the LEDs see it, one call for each tick.
const Chain = struct {
    /// A little over the 280 us that the V5 needs.
    const latch = 281 * ticks_per_us;

    high: usize = 0,
    low: usize = latch,
    pulses: usize = 0,
    last_high: usize = 0,
    bits: @Int(.unsigned, bit_count) = 0,
    /// After the last LED has its bits.
    extra_pulses: usize = 0,

    colors: [led_count]Color = @splat(.{ .r = 1, .g = 2, .b = 3 }),
    frames: usize = 0,
    /// Frames that some LED did not get in full, or with a bit of the wrong length.
    broken: usize = 0,
    wrong_time: bool = false,

    fn see(chain: *Chain, level: u1) void {
        if (level == 1) {
            // Each bit lasts four ticks. The last one has no next.
            if (chain.high == 0 and chain.pulses > 0 and chain.pulses < bit_count and
                chain.last_high + chain.low != 4) chain.wrong_time = true;
            chain.high += 1;
            chain.low = 0;
            return;
        }
        chain.low += 1;
        if (chain.high > 0) {
            if (chain.pulses < bit_count) {
                if (chain.high > 2) chain.wrong_time = true;
                chain.bits = chain.bits << 1 | @intFromBool(chain.high == 2);
            } else chain.extra_pulses += 1;
            chain.pulses += 1;
            chain.last_high = chain.high;
            chain.high = 0;
        }
        if (chain.low == latch and chain.pulses > 0) chain.show();
    }

    fn show(chain: *Chain) void {
        // Two extra ones could also be a frame that came before the latch time.
        if (chain.pulses < bit_count or chain.extra_pulses > 1 or chain.wrong_time) chain.broken += 1 else {
            for (&chain.colors, 0..) |*color, i| {
                const word: u24 = @truncate(chain.bits >> @intCast(24 * (led_count - 1 - i)));
                color.* = .{ .g = @intCast(word >> 16), .r = @truncate(word >> 8), .b = @truncate(word) };
            }
            chain.frames += 1;
        }
        chain.pulses = 0;
        chain.extra_pulses = 0;
        chain.wrong_time = false;
    }
};

/// Every access takes one tick.
const Model = struct {
    engine: *Engine = undefined,
    seat: Seat = undefined,
    chain: Chain = .{},
    now_ticks: u64 = 0,
    masked: bool = false,

    // The SERCOM.
    /// Of the data output while nothing is sent. The data sheet does not say.
    idle_level: u1 = 1,
    enabled: bool = false,
    receives: bool = false,
    received_flag: bool = false,
    data: ?u8 = null,
    shift: u8 = 0,
    bits_left: usize = 0,
    configurations: usize = 0,

    // The DMA channel.
    transfer: []const u8 = &.{},
    position: usize = 0,
    running: bool = false,
    stuck: bool = false,
    latched: ?dmac.Result = null,
    latched_at: u64 = 0,
    /// How late the handler is. `null` if it never runs.
    handler_delay: ?u64 = 0,
    in_isr: bool = false,

    fault: Fault = .none,

    /// Runs once, before the access with this number that comes with interrupts on.
    preempt_at: ?usize = null,
    preemption: *const fn (*Model) void = undefined,
    accesses: usize = 0,

    const Fault = union(enum) {
        none,
        /// The DMAC reports an error instead of this byte.
        bus_error: usize,
        /// The DMAC gets no further request.
        stall: usize,
        stall_and_stuck: usize,
        start,
        configure,
        enable,
        disable,
        /// The receiver never gets a byte.
        silent,
    };

    fn access(model: *Model) void {
        if (!model.masked and !model.in_isr) {
            if (model.preempt_at == model.accesses) {
                model.preempt_at = null;
                model.in_isr = true;
                model.preemption(model);
                model.in_isr = false;
            }
            model.accesses += 1;
        }
        model.tick();
    }

    fn tick(model: *Model) void {
        model.now_ticks += 1;
        model.chain.see(model.level());
        if (model.enabled) {
            if (model.bits_left > 0) {
                model.bits_left -= 1;
                model.shift <<= 1;
                if (model.bits_left == 0 and model.receives and model.fault != .silent) model.received_flag = true;
            }
            model.load();
            model.serve();
            model.load();
        }
        model.dispatch();
    }

    fn level(model: *Model) u1 {
        if (!model.seat.is_attached()) return 0;
        if (!model.enabled) @panic("the pin floats");
        return if (model.bits_left > 0) @truncate(model.shift >> 7) else model.idle_level;
    }

    fn load(model: *Model) void {
        if (model.bits_left > 0) return;
        const byte = model.data orelse return;
        model.seat.check_settings();
        model.data = null;
        model.shift = byte;
        model.bits_left = 8;
    }

    /// One beat, if the data register is empty.
    fn serve(model: *Model) void {
        if (!model.running or model.latched != null or model.data != null) return;
        switch (model.fault) {
            .stall, .stall_and_stuck => |at| if (at == model.position) return,
            .bus_error => |at| if (at == model.position) return model.latch(.bus_error),
            else => {},
        }
        model.data = model.transfer[model.position];
        model.position += 1;
        if (model.position == model.transfer.len) model.latch(.done);
    }

    fn latch(model: *Model, result: dmac.Result) void {
        model.latched = result;
        model.latched_at = model.now_ticks;
    }

    fn dispatch(model: *Model) void {
        if (model.masked or model.in_isr or model.latched == null) return;
        const delay = model.handler_delay orelse return;
        if (model.now_ticks >= model.latched_at + delay) model.poll();
    }

    const CriticalSection = struct {
        model: *Model,
        was_masked: bool,

        pub fn leave(cs: CriticalSection) void {
            cs.model.masked = cs.was_masked;
            cs.model.dispatch();
        }
    };

    pub fn enter_critical_section(model: *Model) CriticalSection {
        model.access();
        defer model.masked = true;
        return .{ .model = model, .was_masked = model.masked };
    }

    pub fn enter(model: *Model) error{Busy}!void {
        model.access();
        try model.seat.enter();
    }

    pub fn acquire(model: *Model) error{Busy}!sercom.Acquired {
        model.access();
        // Otherwise an ISR could find a claim that nothing ends.
        std.debug.assert(model.masked);
        return model.seat.acquire();
    }

    pub fn release(model: *Model) void {
        model.access();
        std.debug.assert(!model.seat.is_attached() and !model.enabled and !model.running);
        model.seat.release();
    }

    pub fn leave(model: *Model) void {
        model.access();
        std.debug.assert(!model.running or model.stuck);
        model.seat.leave();
        model.clear();
    }

    fn clear(model: *Model) void {
        model.enabled = false;
        model.receives = false;
        model.received_flag = false;
        model.data = null;
        model.bits_left = 0;
    }

    pub fn configure(model: *Model) error{Timeout}!void {
        model.access();
        std.debug.assert(!model.seat.is_attached());
        model.clear();
        model.configurations += 1;
        if (model.fault == .configure) return error.Timeout;
        model.seat.set_up();
    }

    pub fn enable(model: *Model) error{Timeout}!void {
        model.access();
        model.seat.check_settings();
        std.debug.assert(!model.enabled);
        if (model.fault == .enable) return error.Timeout;
        model.enabled = true;
        model.receives = true;
    }

    pub fn disable(model: *Model) error{Timeout}!void {
        model.access();
        model.seat.check_settings();
        std.debug.assert(!model.seat.is_attached());
        model.received_flag = false;
        if (model.fault == .disable) return error.Timeout;
        model.clear();
    }

    pub fn received(model: *Model) bool {
        model.access();
        return model.received_flag;
    }

    pub fn attach(model: *Model) void {
        model.access();
        model.seat.attach();
    }

    pub fn detach(model: *Model) void {
        model.access();
        model.seat.detach_pins();
    }

    pub fn start(model: *Model, frame: []const u8) error{Timeout}!void {
        model.access();
        if (model.fault == .start or model.stuck) return error.Timeout;
        std.debug.assert(!model.running);
        model.transfer = frame;
        model.position = 0;
        model.running = true;
    }

    /// The result reaches the engine in the critical section that takes it.
    pub fn poll(model: *Model) void {
        const result = model.latched orelse return;
        const was_masked = model.masked;
        model.masked = true;
        model.latched = null;
        model.running = false;
        model.engine.end(result);
        model.masked = was_masked;
    }

    pub fn stop(model: *Model) error{Timeout}!void {
        model.access();
        if (model.running and model.fault == .stall_and_stuck) model.stuck = true;
        if (model.stuck and model.fault != .none) return error.Timeout;
        model.stuck = false;
        model.running = false;
        model.latched = null;
    }

    pub fn now(model: *Model) u64 {
        model.access();
        return model.now_ticks;
    }

    const Timeout = struct {
        model: *Model,
        begin: u64,
        ticks: u64,

        pub fn expired(timer: *Timeout) bool {
            timer.model.access();
            return timer.model.now_ticks - timer.begin >= timer.ticks;
        }
    };

    pub fn timeout_since(model: *Model, begin: u64, us: u32) Timeout {
        return .{ .model = model, .begin = begin, .ticks = us * ticks_per_us };
    }
};

pub const Bench = struct {
    model: Model = .{},
    engine: Engine = undefined,

    /// The chain has the SERCOM for itself.
    fn init(bench: *Bench) !void {
        Seat.clear_block();
        try bench.start(.{ .index = 0 });
        bench.model.accesses = 0;
    }

    pub fn start(bench: *Bench, seat: Seat) error{Busy}!void {
        bench.model.seat = seat;
        bench.model.engine = &bench.engine;
        bench.engine = .{ .io = &bench.model };
        seat.set_frame(.{ .context = &bench.model, .advance = &advance });
        try bench.engine.start_up();
    }

    fn advance(context: *anyopaque) void {
        const model: *Model = @ptrCast(@alignCast(context));
        // The caller's own time.
        for (0..ticks_per_us) |_| model.tick();
        model.poll();
    }

    pub fn exchange(bench: *Bench) !void {
        const shown: u8 = @truncate(bench.model.chain.frames);
        try bench.expect_shows(&.{ .{ .r = shown, .g = 0x80, .b = 0x01 }, .{ .r = 0x5a, .g = shown, .b = 0xff }, .{ .r = 0, .g = 0, .b = shown } });
    }

    fn expect_shows(bench: *Bench, colors: *const [led_count]Color) !void {
        // The end of the frame before.
        bench.wait_for_latch();
        const frames = bench.model.chain.frames;
        const broken = bench.model.chain.broken;
        try bench.engine.write(colors);
        try bench.engine.flush();
        try bench.expect_idle();
        bench.wait_for_latch();
        try testing.expectEqual(broken, bench.model.chain.broken);
        try testing.expectEqual(frames + 1, bench.model.chain.frames);
        try testing.expectEqualSlices(Color, colors, &bench.model.chain.colors);
    }

    fn wait_for_latch(bench: *Bench) void {
        for (0..Chain.latch) |_| bench.model.tick();
    }

    fn expect_idle(bench: *Bench) !void {
        const model = &bench.model;
        try testing.expect(bench.engine.phase == .idle and !bench.engine.failed);
        try testing.expect(!model.masked and !model.enabled and !model.seat.is_attached());
        try testing.expect(!model.running or model.stuck);
        try testing.expect(model.seat.is_free());
    }
};

const red: Color = .{ .r = 0xff, .g = 0, .b = 0 };
const green: Color = .{ .r = 0, .g = 0xff, .b = 0 };
const mixed: Color = .{ .r = 0x12, .g = 0x84, .b = 0x0f };
const black: Color = .{ .r = 0, .g = 0, .b = 0 };

test "frames of any length reach every LED, whatever the idle level and however late the handler" {
    for ([_]u1{ 0, 1 }) |idle_level| for ([_]?u64{ 0, 5, 16, 17, 40, 200, null }) |delay| {
        var bench: Bench = .{};
        try bench.init();
        const model = &bench.model;
        model.idle_level = idle_level;
        model.handler_delay = delay;
        const steps = [_]struct { []const Color, [led_count]Color }{
            .{ &.{mixed}, .{ mixed, black, black } },
            .{ &.{ red, green, mixed }, .{ red, green, mixed } },
            .{ &.{}, .{ red, green, mixed } },
            .{ &.{ black, red }, .{ black, red, mixed } },
        };
        for (steps, 0..) |step, i| {
            // Without a `flush` the next write waits for the frame.
            try bench.engine.write(step[0]);
            try testing.expect(bench.engine.phase == .sending);
            try testing.expectEqual(i, model.chain.frames);
            if (i % 2 == 1) {
                try bench.engine.flush();
                try testing.expect(bench.engine.phase == .idle and !model.seat.is_attached());
            }
            if (i + 1 < steps.len) continue;
            try bench.engine.flush();
            bench.wait_for_latch();
            try testing.expectEqualSlices(Color, &step[1], &model.chain.colors);
        }
        try testing.expectEqual(steps.len, model.chain.frames);
        try testing.expectEqual(0, model.chain.broken);
        // No other driver has used the block.
        try testing.expectEqual(1, model.configurations);
        try bench.expect_idle();
    };
}

test "each frame in a row shows its own colors" {
    var bench: Bench = .{};
    try bench.init();
    for (0..4) |_| {
        const frames = bench.model.chain.frames;
        try bench.engine.write(&.{ red, red, red });
        try bench.engine.write(&.{ green, green, green });
        try testing.expectEqual(frames + 1, bench.model.chain.frames);
        try testing.expectEqualSlices(Color, &.{ red, red, red }, &bench.model.chain.colors);
        try bench.engine.flush();
        try bench.exchange();
    }
    try testing.expectEqual(0, bench.model.chain.broken);
}

test "frames with interrupts masked" {
    var bench: Bench = .{};
    try bench.init();
    {
        const cs = bench.model.enter_critical_section();
        defer cs.leave();
        try bench.engine.write(&.{ red, red, red });
        try bench.engine.write(&.{ green, red, mixed });
        try bench.engine.flush();
    }
    bench.wait_for_latch();
    try testing.expectEqualSlices(Color, &.{ green, red, mixed }, &bench.model.chain.colors);
    try testing.expectEqual(2, bench.model.chain.frames);
    try testing.expectEqual(0, bench.model.chain.broken);
    try bench.expect_idle();
}

test "more colors than LEDs, and another driver on the SERCOM" {
    var bench: Bench = .{};
    try bench.init();
    try testing.expectError(error.TooManyLeds, bench.engine.write(&@as([led_count + 1]Color, @splat(red))));
    try bench.exchange();
    const frames = bench.model.chain.frames;

    const other: Seat = .{ .index = 1 };
    _ = try other.acquire();
    other.configure();
    try testing.expectError(error.Busy, bench.engine.write(&.{red}));
    try testing.expectError(error.Busy, bench.engine.write(&.{red}));
    try bench.engine.flush();
    // Not one access to the other driver's block.
    other.check();
    other.release();
    bench.wait_for_latch();
    try testing.expectEqual(frames, bench.model.chain.frames);
    try testing.expectEqual(0, bench.model.chain.broken);
    try bench.exchange();
}

test "a DMA error or a stalled DMA at any byte ends in bounded time, and is reported once" {
    const length = ws2812.frame_length(led_count);
    for ([_]bool{ false, true }) |by_flush| for ([_]u1{ 0, 1 }) |idle_level| for (0..length) |at| for ([_]Model.Fault{
        .{ .bus_error = at }, .{ .stall = at }, .{ .stall_and_stuck = at },
    }) |fault| {
        var bench: Bench = .{};
        try bench.init();
        const model = &bench.model;
        model.idle_level = idle_level;
        model.fault = fault;
        const started = bench.engine.write(&.{ red, green, mixed });
        // The first byte is sent, and the next one waits in the data register.
        if (at == 0) try testing.expectError(error.DmaFailed, started) else {
            try started;
            const begin = model.now_ticks;
            const expected: ws2812.Error = if (fault == .bus_error) error.DmaFailed else error.Timeout;
            try testing.expectError(expected, if (by_flush) bench.engine.flush() else bench.engine.write(&.{red}));
            try testing.expect(model.now_ticks - begin < (ws2812.frame_timeout_us(led_count) + 100) * ticks_per_us);
        }
        try testing.expect(!model.seat.is_attached());
        model.fault = .none;
        try bench.engine.flush();
        bench.wait_for_latch();
        const configurations = model.configurations;
        // The driver makes the channel usable again, if the hardware lets it.
        if (fault == .stall_and_stuck) try testing.expectError(error.DmaFailed, bench.engine.write(&.{red}));
        try bench.exchange();
        // The error can have left anything in the block.
        try testing.expect(model.configurations > configurations);
    };
}

test "a frame that does not start sends nothing" {
    for ([_]Model.Fault{ .start, .configure, .enable, .silent }) |fault| for ([_]bool{ false, true }) |used| {
        var bench: Bench = .{};
        try bench.init();
        const model = &bench.model;
        if (used) try bench.exchange();
        const frames = model.chain.frames;
        model.fault = fault;
        // Another driver has used the block.
        if (fault == .configure) model.seat.leave();
        const expected: ws2812.Error = switch (fault) {
            .configure, .enable => error.Timeout,
            else => error.DmaFailed,
        };
        for (0..2) |_| {
            const begin = model.now_ticks;
            try testing.expectError(expected, bench.engine.write(&.{red}));
            try testing.expect(model.now_ticks - begin < 400 * ticks_per_us);
            try bench.expect_idle();
        }
        // It is not an error of a frame before.
        try bench.engine.flush();
        bench.wait_for_latch();
        try testing.expectEqual(frames, model.chain.frames);
        try testing.expectEqual(0, model.chain.pulses + model.chain.broken);
        model.fault = .none;
        try bench.exchange();
    };
}

test "a block that does not switch off is reset after the frame" {
    var bench: Bench = .{};
    try bench.init();
    const model = &bench.model;
    model.fault = .disable;
    try bench.exchange();
    model.fault = .none;
    const configurations = model.configurations;
    try bench.exchange();
    try testing.expectEqual(configurations + 1, model.configurations);
}

const Preemptions = struct {
    var other: I2C_Bench = undefined;
    var outcome: ?anyerror!void = null;

    fn starts(bench: *Bench) !void {
        try bench.init();
        other = .{};
        outcome = null;
        try other.start(.{ .index = 1 });
    }

    /// The LEDs see the time that the caller has used.
    fn pass_time(model: *Model, since: u64) void {
        for (0..(other.model.now - since) * ticks_per_us) |_| model.tick();
    }

    fn runs_i2c(model: *Model) void {
        const begin = other.model.now;
        outcome = other.exchange();
        pass_time(model, begin);
    }

    fn starts_i2c(model: *Model) void {
        const begin = other.model.now;
        outcome = other.begin();
        pass_time(model, begin);
    }

    /// The hardware and the handler of the DMAC go on meanwhile.
    fn long(model: *Model) void {
        model.in_isr = false;
        for (0..60_000 * ticks_per_us) |_| model.tick();
        model.in_isr = true;
    }
};

test "an ISR runs an I2C transaction between any two accesses" {
    for ([_]?u64{ 0, 7, 40, null }) |delay| {
        var during_frame: usize = 0;
        var at: usize = 0;
        while (true) : (at += 1) {
            var bench: Bench = .{};
            try Preemptions.starts(&bench);
            const model = &bench.model;
            model.handler_delay = delay;
            model.accesses = 0;
            model.preempt_at = at;
            model.preemption = Preemptions.runs_i2c;
            try bench.engine.write(&.{ red, green, mixed });
            const before_flush = Preemptions.outcome != null;
            try bench.engine.flush();
            if (Preemptions.outcome) |outcome| {
                try outcome;
                if (!before_flush) during_frame += 1;
            }
            bench.wait_for_latch();
            try testing.expectEqual(1, model.chain.frames);
            try testing.expectEqual(0, model.chain.broken);
            try testing.expectEqualSlices(Color, &.{ red, green, mixed }, &model.chain.colors);
            const done = model.preempt_at != null;
            model.preempt_at = null;
            // Both take the block back.
            try bench.exchange();
            try Preemptions.other.exchange();
            if (done) break;
        }
        try testing.expect(during_frame > 50 and at > during_frame + 500);
    }
}

test "an ISR that only starts an I2C transaction" {
    var refused: usize = 0;
    var shown: usize = 0;
    var at: usize = 0;
    while (true) : (at += 1) {
        var bench: Bench = .{};
        try Preemptions.starts(&bench);
        const model = &bench.model;
        model.accesses = 0;
        model.preempt_at = at;
        model.preemption = Preemptions.starts_i2c;
        if (bench.engine.write(&.{ red, green, mixed })) |_| {
            shown += 1;
        } else |err| {
            try testing.expectEqual(error.Busy, err);
            refused += 1;
        }
        try bench.engine.flush();
        if (Preemptions.outcome) |outcome| {
            try outcome;
            // Its transaction goes on, whatever the NeoPixels do.
            try Preemptions.other.finish();
        }
        const done = model.preempt_at != null;
        model.preempt_at = null;
        try bench.exchange();
        try testing.expectEqual(0, model.chain.broken);
        if (done) break;
    }
    try testing.expect(refused > 500 and shown > 50);
}

test "a preemption longer than the time-outs does no harm" {
    var at: usize = 0;
    while (true) : (at += 13) {
        var bench: Bench = .{};
        try bench.init();
        const model = &bench.model;
        model.preempt_at = at;
        model.preemption = Preemptions.long;
        try bench.engine.write(&.{ red, green, mixed });
        try bench.engine.flush();
        bench.wait_for_latch();
        try testing.expectEqual(1, model.chain.frames);
        try testing.expectEqual(0, model.chain.broken);
        if (model.preempt_at != null) break;
    }
    try testing.expect(at > 900);
}

test "the end at any time, and a new start" {
    var bench: Bench = .{};
    try bench.init();
    bench.engine.shut_down();
    // Off, so there is no frame to wait for.
    try bench.engine.flush();
    for (0..400) |ticks| {
        try bench.engine.start_up();
        try bench.engine.write(&.{ red, mixed, green });
        for (0..ticks) |_| bench.model.tick();
        bench.engine.shut_down();
        try testing.expect(bench.engine.phase == .off and !bench.model.seat.is_attached() and !bench.model.running);
        bench.wait_for_latch();
        try testing.expectEqualSlices(Color, &.{ red, mixed, green }, &bench.model.chain.colors);
    }
    try testing.expectEqual(400, bench.model.chain.frames);
    try testing.expectEqual(0, bench.model.chain.broken);

    // An error that nobody took is not one of the next chain.
    try bench.engine.start_up();
    bench.model.fault = .{ .bus_error = 9 };
    try bench.engine.write(&.{red});
    bench.engine.shut_down();
    bench.model.fault = .none;
    bench.wait_for_latch();
    bench.model.chain.broken = 0;
    try bench.engine.start_up();
    try bench.exchange();

    // Another driver has the block, which stays as it is.
    const other: Seat = .{ .index = 1 };
    _ = try other.acquire();
    other.configure();
    bench.engine.shut_down();
    other.check();
    try testing.expectError(error.Busy, bench.engine.start_up());
    other.check();
}
