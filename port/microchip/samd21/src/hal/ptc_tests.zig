//! Runs the state machine of ptc.zig on a model of the register block.
const std = @import("std");
const ptc = @import("ptc.zig");
const testing = std.testing;

const Register = ptc.Register;
const Controller = ptc.Controller(*Model);

const Step = union(enum) {
    open,
    close,
    attach: u4,
    write: struct { register: Register, value: u8 },
};

/// Each access sets `SYNC` busy for some polls, except for reads of `SYNC` itself. A conversion takes
/// some looks at `CONVERT`.
const Model = struct {
    controller: *Controller = undefined,
    memory: [0x24]u8 = @splat(0),
    clocked: bool = false,
    masked: bool = false,
    now_us: u32 = 0,
    busy_polls: u32 = 0,
    conversion_looks: u32 = 0,

    sync_time: u32 = 3,
    conversion_time: u32 = 5,
    sync_sticks: bool = false,
    conversion_sticks: bool = false,
    /// Time that each look at the clock takes.
    tick_us: u32 = 1,
    open_error: ?ptc.Error = null,
    close_error: ?ptc.Error = null,
    /// Runs when the next conversion starts.
    isr: ?*const fn (*Model) void = null,

    steps: [64]Step = undefined,
    step_count: usize = 0,

    fn log(model: *Model, step: Step) void {
        model.steps[model.step_count] = step;
        model.step_count += 1;
    }

    fn logged(model: *const Model) []const Step {
        return model.steps[0..model.step_count];
    }

    pub const CriticalSection = struct {
        model: *Model,

        pub fn leave(cs: CriticalSection) void {
            cs.model.masked = false;
        }
    };

    pub fn enter_critical_section(model: *Model) CriticalSection {
        std.debug.assert(!model.masked);
        model.masked = true;
        return .{ .model = model };
    }

    pub fn open(model: *Model) ptc.Error!void {
        model.log(.open);
        if (model.open_error) |err| return err;
        model.clocked = true;
    }

    pub fn close(model: *Model) ptc.Error!void {
        model.log(.close);
        if (model.close_error) |err| return err;
        model.clocked = false;
    }

    pub fn attach(model: *Model, pad: ptc.Pad) void {
        model.log(.{ .attach = pad.line });
    }

    pub fn read(model: *Model, comptime register: Register) ptc.Fields(register) {
        std.debug.assert(model.clocked);
        if (register == .SYNC) {
            const busy = model.sync_sticks or model.busy_polls != 0;
            model.busy_polls -|= 1;
            return .{ .reserved0 = 0, .BUSY = @intFromBool(busy) };
        }
        std.debug.assert(!model.is_busy());
        if (register == .CONVCTRL and model.conversion_looks != 0 and !model.conversion_sticks) {
            model.conversion_looks -= 1;
            if (model.conversion_looks == 0) model.end_conversion();
        }
        const offset = @backingInt(register);
        const size = @sizeOf(ptc.Fields(register));
        return @bitCast(model.memory[offset..][0..size].*);
    }

    pub fn write(model: *Model, comptime register: Register, value: ptc.Fields(register)) void {
        std.debug.assert(model.clocked);
        const raw: u8 = @bitCast(value);
        model.log(.{ .write = .{ .register = register, .value = raw } });
        if (register == .CTRLA and raw & 1 != 0) {
            if (model.sync_sticks) return;
            model.memory = @splat(0);
            model.busy_polls = model.sync_time;
            model.conversion_looks = 0;
            return;
        }
        std.debug.assert(!model.is_busy());
        model.busy_polls = model.sync_time;
        const offset = @backingInt(register);
        switch (register) {
            .INTFLAG => model.memory[offset] &= ~raw,
            .INTENCLR => {},
            .YENABLEL, .YENABLEH => {
                std.debug.assert(model.memory[@backingInt(Register.CTRLA)] & 2 == 0);
                model.memory[offset] = raw;
            },
            else => model.memory[offset] = raw,
        }
        if (register == .CONVCTRL and raw & 0x80 != 0) {
            std.debug.assert(model.memory[@backingInt(Register.INTFLAG)] == 0);
            model.conversion_looks = model.conversion_time;
            if (model.isr) |isr| {
                model.isr = null;
                isr(model);
            }
        }
    }

    fn is_busy(model: *const Model) bool {
        return model.sync_sticks or model.busy_polls != 0;
    }

    fn end_conversion(model: *Model) void {
        const control = &model.memory[@backingInt(Register.CONVCTRL)];
        control.* &= 0x7f;
        model.memory[@backingInt(Register.INTFLAG)] |= 1;
        const sum = one_reading << @intCast(control.* & 7);
        std.mem.writeInt(u16, model.memory[@backingInt(Register.RESULT)..][0..2], sum, .little);
    }

    const one_reading: u16 = 300;

    pub const Timeout = struct {
        model: *Model,
        deadline: u32,

        pub fn expired(wait: *@This()) bool {
            wait.model.now_us += wait.model.tick_us;
            return wait.model.now_us >= wait.deadline;
        }
    };

    pub fn timeout(model: *Model, us: u32) Timeout {
        return .{ .model = model, .deadline = model.now_us + us };
    }
};

const pad_a: ptc.Pad = .from_pin(.{ .port = .a, .number = 5 });
const pad_b: ptc.Pad = .from_pin(.{ .port = .b, .number = 8 });
const all_lines = @as(u16, 1) << pad_a.line | @as(u16, 1) << pad_b.line;

fn start(model: *Model) Controller {
    return .{ .io = model, .lines = all_lines, .timeouts = .{ .sync_us = 700, .conversion_us = 9_000 } };
}

fn wrote(register: Register, value: u8) Step {
    return .{ .write = .{ .register = register, .value = value } };
}

fn expect_steps(expected: []const Step, model: *const Model) !void {
    try testing.expectEqual(expected.len, model.logged().len);
    for (expected, model.logged()) |want, got| try testing.expectEqual(want, got);
}

test "init runs the sequence of the design with the enable last" {
    var model: Model = .{};
    // Bits that init has to clear, and those that it leaves alone.
    model.memory[0x04] = 0xaf;
    model.memory[0x0c] = 0xff;
    var controller = start(&model);
    try controller.init();
    try expect_steps(&.{
        .open,
        wrote(.CTRLA, 0),
        wrote(.UNNAMED, 0xa0),
        wrote(.FREQCTRL, 0x80),
        wrote(.CTRLC, 1),
        wrote(.INTENCLR, 3),
        wrote(.YENABLEL, 0x08),
        wrote(.YENABLEH, 0x40),
        // Without `RUNSTDBY`.
        wrote(.CTRLA, 2),
    }, &model);
    try testing.expectEqual(.idle, controller.phase);
    // The caller finds the block synchronized.
    try testing.expect(!model.is_busy());
}

test "a second init changes nothing" {
    var model: Model = .{};
    var controller = start(&model);
    try controller.init();
    model.step_count = 0;
    try controller.init();
    try expect_steps(&.{}, &model);
}

test "measure selects one line and converts once" {
    var model: Model = .{};
    var controller = start(&model);
    try controller.init();
    model.step_count = 0;
    const sum = try controller.measure(pad_b, .{
        .samples = .@"4",
        .series_resistor = .@"50k",
        .compensation = 0x1234,
        .gain = 0x15,
    });
    try testing.expectEqual(4 * Model.one_reading, sum);
    try expect_steps(&.{
        .{ .attach = 14 },
        wrote(.INTFLAG, 3),
        wrote(.YSELECTL, 0),
        wrote(.YSELECTH, 0x40),
        wrote(.SERRES, 2),
        wrote(.CONVCTRL, 2),
        wrote(.COMPCAPL, 0x34),
        wrote(.COMPCAPH, 0x12),
        wrote(.INTCAP, 0x15),
        wrote(.BURSTMODE, 0xa4),
        wrote(.CONVCTRL, 0x82),
    }, &model);

    // The line of the last pad does not stay selected.
    _ = try controller.measure(pad_a, .{});
    try testing.expectEqual(0x08, model.memory[@backingInt(Register.YSELECTL)]);
    try testing.expectEqual(0, model.memory[@backingInt(Register.YSELECTH)]);
}

test "an old end of conversion does not end the next one" {
    var model: Model = .{};
    var controller = start(&model);
    try controller.init();
    _ = try controller.measure(pad_a, .{ .samples = .@"1" });
    // The model asserts that no flag is left when a conversion starts.
    try testing.expectEqual(1, model.memory[@backingInt(Register.INTFLAG)]);
    model.conversion_time = 50;
    try testing.expectEqual(2 * Model.one_reading, try controller.measure(pad_a, .{ .samples = .@"2" }));
}

test "the default is 16 samples, and the largest sum fits the result" {
    var model: Model = .{};
    var controller = start(&model);
    try controller.init();
    try testing.expectEqual(16 * Model.one_reading, try controller.measure(pad_a, .{}));
    try testing.expectEqual(65_472, ptc.Samples.full_scale(.@"64"));
    try testing.expectEqual(1, ptc.Samples.count(.@"1"));
}

fn expect_off_then_works(model: *Model, controller: *Controller) !void {
    try testing.expectEqual(.off, controller.phase);
    try testing.expect(!model.clocked);
    const steps = model.logged();
    try testing.expectEqual(wrote(.CTRLA, 1), steps[steps.len - 2]);
    try testing.expectEqual(Step.close, steps[steps.len - 1]);
    model.step_count = 0;
    try testing.expectError(error.NotReady, controller.measure(pad_a, .{}));
    try expect_steps(&.{}, model);

    model.sync_sticks = false;
    model.conversion_sticks = false;
    try controller.init();
    _ = try controller.measure(pad_a, .{});
}

test "a conversion that never ends turns the block off" {
    var model: Model = .{};
    var controller = start(&model);
    try controller.init();
    model.conversion_sticks = true;
    const before = model.now_us;
    try testing.expectError(error.Timeout, controller.measure(pad_a, .{}));
    try testing.expect(model.now_us - before >= 9_000);
    try testing.expect(model.now_us - before < 9_800);
    try expect_off_then_works(&model, &controller);
}

test "a busy flag that never clears turns the block off" {
    var model: Model = .{};
    var controller = start(&model);
    try controller.init();
    model.sync_sticks = true;
    const before = model.now_us;
    try testing.expectError(error.Timeout, controller.measure(pad_a, .{}));
    // One bound for the access and one for the reset.
    try testing.expect(model.now_us - before >= 700);
    try testing.expect(model.now_us - before <= 1_410);
    try expect_off_then_works(&model, &controller);
}

test "a busy flag that never clears fails init and deinit" {
    var model: Model = .{ .sync_sticks = true };
    var controller = start(&model);
    try testing.expectError(error.Timeout, controller.init());
    try expect_off_then_works(&model, &controller);
    model.sync_sticks = true;
    model.step_count = 0;
    try testing.expectError(error.Timeout, controller.deinit());
    try expect_off_then_works(&model, &controller);
}

test "a caller that was held up past the bound still gets its result" {
    // The first look at the clock passes every bound, so only the look after it can find the end.
    var model: Model = .{ .tick_us = 100_000, .sync_time = 1, .conversion_time = 1 };
    var controller = start(&model);
    try controller.init();
    try testing.expectEqual(16 * Model.one_reading, try controller.measure(pad_a, .{}));
    model.conversion_time = 2;
    try testing.expectError(error.Timeout, controller.measure(pad_a, .{}));
}

test "the errors of the clocks reach the caller" {
    var model: Model = .{ .open_error = error.ChannelInUse };
    var controller = start(&model);
    try testing.expectError(error.ChannelInUse, controller.init());
    try testing.expectEqual(.off, controller.phase);
    // Nothing was opened, so nothing is closed, and no register is touched.
    try expect_steps(&.{.open}, &model);
    model.open_error = null;
    try controller.init();

    model.close_error = error.ChannelLocked;
    try testing.expectError(error.ChannelLocked, controller.deinit());
    try testing.expectEqual(.off, controller.phase);
}

test "deinit disables, resets and closes, and can run again" {
    var model: Model = .{};
    var controller = start(&model);
    try controller.deinit();
    try expect_steps(&.{}, &model);
    try controller.init();
    model.step_count = 0;
    try controller.deinit();
    try expect_steps(&.{ wrote(.CTRLA, 0), wrote(.CTRLA, 1), .close }, &model);
    try controller.deinit();
    try testing.expectError(error.NotReady, controller.measure(pad_a, .{}));
    try controller.init();
    _ = try controller.measure(pad_a, .{});
}

test "calls from an interrupt during a measurement are refused and change nothing" {
    const ISR = struct {
        var refused: usize = 0;

        fn run(model: *Model) void {
            const steps = model.step_count;
            if (model.controller.measure(pad_b, .{})) |_| {} else |err| refused += @intFromBool(err == error.Busy);
            if (model.controller.init()) |_| {} else |err| refused += @intFromBool(err == error.Busy);
            if (model.controller.deinit()) |_| {} else |err| refused += @intFromBool(err == error.Busy);
            std.debug.assert(model.step_count == steps);
        }
    };
    var model: Model = .{ .isr = ISR.run };
    var controller = start(&model);
    model.controller = &controller;
    try controller.init();
    try testing.expectEqual(16 * Model.one_reading, try controller.measure(pad_a, .{}));
    try testing.expectEqual(3, ISR.refused);
    try testing.expectEqual(.idle, controller.phase);
}

test "the Y lines are those of DS Table 7-1" {
    for (0..32) |number| {
        const a = ptc.find_line(.{ .port = .a, .number = @intCast(number) });
        const b = ptc.find_line(.{ .port = .b, .number = @intCast(number) });
        try testing.expectEqual(switch (number) {
            2 => @as(?u4, 0),
            3 => 1,
            4 => 2,
            5 => 3,
            6 => 4,
            7 => 5,
            else => null,
        }, a);
        try testing.expectEqual(switch (number) {
            0 => @as(?u4, 6),
            1 => 7,
            2 => 8,
            3 => 9,
            4 => 10,
            5 => 11,
            6 => 12,
            7 => 13,
            8 => 14,
            9 => 15,
            else => null,
        }, b);
    }
}

test "the default divider keeps the fastest oscillator at 4 MHz or less" {
    try testing.expectEqual(14, ptc.default_divider(49_000_000));
    try testing.expectEqual(12, ptc.default_divider(48_000_000));
    try testing.expectEqual(4, ptc.default_divider(8_160_000));
}

/// Over their tolerances, DS Tables 37-52 and 37-57.
const dfll: ptc.Range = .{ .min_hz = 45_000_000, .max_hz = 49_000_000 };
const osc8m: ptc.Range = .{ .min_hz = 7_800_000, .max_hz = 8_160_000 };

test "a divider has to fit both ends of the oscillator's range" {
    for ([_]struct { ptc.Range, u8, u8 }{ .{ dfll, 13, 112 }, .{ osc8m, 3, 19 } }) |case| {
        const source, const first, const last = case;
        for (0..256) |divider| {
            const fits = divider >= first and divider <= last;
            try testing.expectEqual(fits, ptc.divider_fits(source, @intCast(divider)));
        }
    }
    try testing.expect(ptc.divider_fits(dfll, ptc.default_divider(dfll.max_hz)));
    try testing.expect(ptc.divider_fits(osc8m, ptc.default_divider(osc8m.max_hz)));
}

test "the time-outs last a number of PTC clocks at every rate" {
    for ([_]u32{ 400_000, 401_785, 1_950_000, 3_214_285, 4_000_000 }) |hz| {
        const timeouts: ptc.Timeouts = .at(hz);
        const sync_clocks = @as(u64, timeouts.sync_us) * hz / 1_000_000;
        const conversion_clocks = @as(u64, timeouts.conversion_us) * hz / 1_000_000;
        try testing.expect(sync_clocks >= 4_000 and sync_clocks < 4_010);
        try testing.expect(conversion_clocks >= 96_000 and conversion_clocks < 96_010);
    }
}

test "register offsets and fields" {
    const fields: ptc.Fields(.CONVCTRL) = .{ .ADCACCUM = 5, .CONVERT = 1 };
    try testing.expectEqual(0x85, @as(u8, @bitCast(fields)));
    try testing.expectEqual(0x1c, @backingInt(Register.RESULT));
    try testing.expectEqual(2, @sizeOf(ptc.Fields(.RESULT)));
}
