//! Runs the state machine of adc.zig on a model of the ADC and its clocks. "DS" is DS40001882L.
const std = @import("std");
const adc = @import("adc.zig");
const clocks = @import("clocks.zig");
const Pin = @import("gpio.zig").Pin;
const testing = std.testing;

const Engine = adc.Engine(*Model);

/// Every access takes one microsecond.
const Model = struct {
    const sync_time = 3;
    const conversion_time = 430;
    const Step = enum { open_gate, connect_clock, disable, reset, configure, enable, disconnect_clock, close_gate };
    const Fault = enum { none, no_clock, stuck_after_reset, stuck_after_enable, no_result, one_lost_result, disconnect };

    engine: *Engine = undefined,
    now: u64 = 0,
    masked: bool = false,
    fault: Fault = .none,
    /// An ISR that runs before the access with this number.
    isr_at: ?u64 = null,
    isr: *const fn (*Engine) void = undefined,

    steps: [32]Step = undefined,
    step_count: usize = 0,
    gate_open: bool = false,
    clock_runs: bool = false,
    configured: bool = false,
    enabled: bool = false,
    /// The bus stalls on some registers until then (DS 33.6.15).
    synchronized_at: u64 = 0,
    input: ?u5 = null,
    ready_at: ?u64 = null,
    result_flag: bool = false,
    overrun_flag: bool = false,
    bandgap_output: bool = false,
    pin: ?Pin = null,

    code: u16 = 1000,
    conversions: usize = 0,
    since_reference: usize = 0,

    fn access(model: *Model) void {
        if (model.isr_at) |at| if (model.now >= at and !model.masked) {
            model.isr_at = null;
            model.isr(model.engine);
        };
        model.now += 1;
        if (model.ready_at) |at| if (model.now >= at) {
            model.ready_at = null;
            model.overrun_flag = model.result_flag;
            model.result_flag = true;
            model.conversions += 1;
            model.since_reference += 1;
        };
    }

    fn register(model: *Model) void {
        model.access();
        std.debug.assert(model.gate_open);
        // Anything else would hide the order in the driver.
        std.debug.assert(model.clock_runs);
    }

    fn synchronized_write(model: *Model) void {
        model.register();
        std.debug.assert(model.now >= model.synchronized_at);
        model.synchronized_at = model.now + sync_time;
    }

    fn record(model: *Model, step: Step) void {
        model.steps[model.step_count] = step;
        model.step_count += 1;
    }

    const CriticalSection = struct {
        model: *Model,
        was_masked: bool,

        pub fn leave(cs: CriticalSection) void {
            cs.model.masked = cs.was_masked;
        }
    };

    pub fn enter_critical_section(model: *Model) CriticalSection {
        model.access();
        defer model.masked = true;
        return .{ .model = model, .was_masked = model.masked };
    }

    const Timeout = struct {
        model: *Model,
        end: u64,

        pub fn expired(timer: *Timeout) bool {
            timer.model.access();
            return timer.model.now >= timer.end;
        }
    };

    pub fn timeout(model: *Model, us: u32) Timeout {
        return .{ .model = model, .end = model.now + us };
    }

    pub fn open_bus_gate(model: *Model) void {
        model.access();
        model.gate_open = true;
        model.record(.open_gate);
    }

    pub fn close_bus_gate(model: *Model) void {
        model.access();
        // ER 1.5.1.
        std.debug.assert(!model.clock_runs);
        model.gate_open = false;
        model.record(.close_gate);
    }

    pub fn connect_clock(model: *Model) clocks.Error!void {
        model.access();
        std.debug.assert(model.gate_open);
        if (model.fault == .no_clock) return error.ChannelLocked;
        model.clock_runs = true;
        model.record(.connect_clock);
    }

    pub fn disconnect_clock(model: *Model) clocks.Error!void {
        model.access();
        if (model.fault == .disconnect) return error.Timeout;
        model.clock_runs = false;
        model.record(.disconnect_clock);
    }

    pub fn reached(model: *Model, comptime event: adc.Wait) bool {
        model.register();
        return switch (event) {
            .synchronized, .reset_done => model.now >= model.synchronized_at,
            .result => model.result_flag,
        };
    }

    pub fn disable(model: *Model) void {
        model.synchronized_write();
        model.enabled = false;
        model.record(.disable);
    }

    pub fn reset(model: *Model) void {
        std.debug.assert(!model.enabled);
        model.synchronized_write();
        model.configured = false;
        model.input = null;
        model.ready_at = null;
        model.result_flag = false;
        model.overrun_flag = false;
        model.record(.reset);
        if (model.fault == .stuck_after_reset) model.synchronized_at = std.math.maxInt(u64);
    }

    pub fn configure(model: *Model) void {
        model.synchronized_write();
        std.debug.assert(!model.enabled);
        model.configured = true;
        model.since_reference = 0;
        model.record(.configure);
    }

    pub fn enable(model: *Model) void {
        model.synchronized_write();
        std.debug.assert(model.configured);
        model.enabled = true;
        model.record(.enable);
        if (model.fault == .stuck_after_enable) model.synchronized_at = std.math.maxInt(u64);
    }

    pub fn connect_pin(model: *Model, pin: Pin) void {
        model.access();
        model.pin = pin;
    }

    pub fn set_bandgap_output(model: *Model, enabled: bool) void {
        model.access();
        model.bandgap_output = enabled;
    }

    pub fn select_input(model: *Model, channel: u5) void {
        std.debug.assert(model.ready_at == null);
        model.synchronized_write();
        model.input = channel;
    }

    pub fn clear_flags(model: *Model) void {
        model.register();
        model.result_flag = false;
        model.overrun_flag = false;
    }

    pub fn start(model: *Model) void {
        model.synchronized_write();
        std.debug.assert(model.enabled and model.ready_at == null and !model.result_flag);
        std.debug.assert(model.input != null);
        std.debug.assert((model.input == 0x19) == model.bandgap_output);
        switch (model.fault) {
            .no_result => return,
            .one_lost_result => model.fault = .none,
            else => model.ready_at = model.now + conversion_time,
        }
    }

    pub fn result(model: *Model) u16 {
        model.synchronized_write();
        model.synchronized_at = model.now;
        std.debug.assert(model.result_flag);
        model.result_flag = false;
        return model.code;
    }
};

const Bench = struct {
    model: Model = .{},
    engine: Engine = undefined,

    fn attach(bench: *Bench) void {
        bench.engine = .{ .io = &bench.model };
        bench.model.engine = &bench.engine;
    }

    fn start(bench: *Bench) !void {
        bench.attach();
        try bench.engine.init();
        bench.model.step_count = 0;
        bench.model.conversions = 0;
    }

    fn expect_steps(bench: *Bench, steps: []const Model.Step) !void {
        try testing.expectEqualSlices(Model.Step, steps, bench.model.steps[0..bench.model.step_count]);
    }

    fn expect_reads(bench: *Bench) !void {
        const conversions = bench.model.conversions;
        bench.model.code = 1234;
        try testing.expectEqual(1234, (try bench.engine.read(.supply_quarter)).count);
        try testing.expectEqual(conversions + 1, bench.model.conversions);
        try testing.expect(bench.engine.phase == .idle and !bench.model.masked);
    }
};

const start_up = [_]Model.Step{ .disable, .reset, .configure, .enable };

test "init and deinit in order, and again" {
    var bench: Bench = .{};
    bench.attach();
    for (0..2) |_| {
        bench.model.step_count = 0;
        bench.model.conversions = 0;
        try bench.engine.init();
        try bench.expect_steps(&(.{ .open_gate, .connect_clock } ++ start_up));
        // The conversion that the reference spoils.
        try testing.expectEqual(1, bench.model.conversions);
        try bench.engine.init();
        try testing.expectEqual(1, bench.model.conversions);
        try bench.expect_reads();

        bench.model.step_count = 0;
        try bench.engine.deinit();
        try bench.expect_steps(&.{ .disable, .reset, .disconnect_clock, .close_gate });
        try bench.engine.deinit();
        try testing.expectError(error.NotReady, bench.engine.read(.dac));
        try testing.expectEqual(4, bench.model.step_count);
    }
}

test "each reading starts one conversion of its input" {
    var bench: Bench = .{};
    try bench.start();
    const pin: Pin = .{ .port = .b, .number = 3 };
    const cases = [_]struct { adc.Input, u5 }{
        .{ .from_pin(pin), 11 }, .{ .supply_quarter, 0x1b }, .{ .bandgap, 0x19 }, .{ .dac, 0x1c },
    };
    for (cases, 1..) |case, conversions| {
        _ = try bench.engine.read(case[0]);
        try testing.expectEqual(case[1], bench.model.input);
        try testing.expectEqual(conversions, bench.model.conversions);
        try testing.expect(!bench.model.bandgap_output);
    }
    try testing.expectEqual(pin, bench.model.pin);
}

test "the largest code is the full scale" {
    var bench: Bench = .{};
    try bench.start();
    for ([_]struct { u16, u16 }{ .{ 0, 0 }, .{ 1, 1 }, .{ 4094, 4094 }, .{ 4095, 4096 } }) |case| {
        bench.model.code = case[0];
        const reading = try bench.engine.read(.dac);
        try testing.expectEqual(case[1], reading.count);
        try testing.expectEqual(case[0] == 4095, reading.is_saturated());
    }
}

test "a result that never comes, and the readings after it" {
    var bench: Bench = .{};
    try bench.start();
    bench.model.fault = .one_lost_result;
    const begin = bench.model.now;
    try testing.expectError(error.Timeout, bench.engine.read(.bandgap));
    try testing.expect(bench.model.now - begin < adc.read_timeout_us + 1_000);
    // The settings of `init`, and its conversion.
    try bench.expect_steps(&start_up);
    try testing.expectEqual(1, bench.model.conversions);
    try testing.expect(!bench.model.bandgap_output);
    try bench.expect_reads();

    bench.model.step_count = 0;
    bench.model.fault = .no_result;
    try testing.expectError(error.Timeout, bench.engine.read(.dac));
    try bench.expect_steps(&(start_up ++ .{ .disable, .reset, .disconnect_clock, .close_gate }));
    try testing.expectError(error.NotReady, bench.engine.read(.dac));
    bench.model.fault = .none;
    try bench.engine.init();
    try bench.expect_reads();
}

test "a failed init or deinit leaves the ADC off, and the next init works" {
    for ([_]Model.Fault{ .no_clock, .stuck_after_reset, .stuck_after_enable, .no_result }) |fault| {
        var bench: Bench = .{};
        bench.attach();
        bench.model.fault = fault;
        const expected: adc.Error = if (fault == .no_clock) error.ChannelLocked else error.Timeout;
        try testing.expectError(expected, bench.engine.init());
        try testing.expectError(error.NotReady, bench.engine.read(.dac));
        // ER 1.5.1. A clock that could not be connected may run from another generator.
        try testing.expectEqual(fault == .no_clock, bench.model.gate_open);
        bench.model.fault = .none;
        bench.model.synchronized_at = 0;
        try bench.engine.init();
        try bench.expect_reads();
    }
    var bench: Bench = .{};
    try bench.start();
    bench.model.fault = .disconnect;
    try testing.expectError(error.Timeout, bench.engine.deinit());
    try testing.expect(bench.model.gate_open);
    bench.model.fault = .none;
    try bench.engine.init();
    try bench.expect_reads();
}

test "a caller in an ISR never disturbs what runs" {
    const InterruptedReader = struct {
        var results: [3]?anyerror = undefined;

        fn run(engine: *Engine) void {
            results = .{ error_of(engine.init()), error_of(engine.read(.dac)), error_of(engine.deinit()) };
        }

        fn error_of(result: anytype) ?anyerror {
            return if (result) |_| null else |err| err;
        }
    };
    var bench: Bench = .{};
    try bench.start();
    const begin = bench.model.now;
    try bench.expect_reads();
    const length = bench.model.now - begin;
    // The first access is the critical section that takes the ADC.
    for (1..length) |offset| {
        bench = .{};
        try bench.start();
        bench.model.isr = &InterruptedReader.run;
        bench.model.isr_at = bench.model.now + offset;
        try bench.expect_reads();
        try testing.expectEqual(null, bench.model.isr_at);
        for (InterruptedReader.results) |result| try testing.expect(result.? == error.Busy);
        try bench.expect_steps(&.{});
    }
}

test "analog pins of DS Table 7-1" {
    // PORT A and PORT B of the 48-pin package.
    const inputs = [_]struct { Pin, u5 }{
        .{ .{ .port = .a, .number = 2 }, 0 },   .{ .{ .port = .a, .number = 3 }, 1 },
        .{ .{ .port = .b, .number = 8 }, 2 },   .{ .{ .port = .b, .number = 9 }, 3 },
        .{ .{ .port = .a, .number = 4 }, 4 },   .{ .{ .port = .a, .number = 5 }, 5 },
        .{ .{ .port = .a, .number = 6 }, 6 },   .{ .{ .port = .a, .number = 7 }, 7 },
        .{ .{ .port = .b, .number = 2 }, 10 },  .{ .{ .port = .b, .number = 3 }, 11 },
        .{ .{ .port = .a, .number = 8 }, 16 },  .{ .{ .port = .a, .number = 9 }, 17 },
        .{ .{ .port = .a, .number = 10 }, 18 }, .{ .{ .port = .a, .number = 11 }, 19 },
    };
    for ([_]@FieldType(Pin, "port"){ .a, .b }) |port| for (0..32) |number| {
        const pin: Pin = .{ .port = port, .number = @intCast(number) };
        const expected = for (inputs) |input| {
            if (std.meta.eql(input[0], pin)) break input[1];
        } else null;
        try testing.expectEqual(expected, adc.pin_channel(pin));
    };
}

test "prescalers" {
    // The highest rates are those of clock_config.zig.
    try testing.expectEqual(3, adc.choose_prescaler(48_000_000, 49_000_000));
    try testing.expectEqual(1, adc.choose_prescaler(8_000_000, 8_160_000));
    try testing.expectEqual(null, adc.choose_prescaler(100_000, 100_000));
    try testing.expectEqual(null, adc.choose_prescaler(1_000_000_000, 1_000_000_000));
}
