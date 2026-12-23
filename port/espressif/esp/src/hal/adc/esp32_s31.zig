//! Polled single-ended ADC on ESP32-S31. See the peripheral design and TRM ADC chapter.
const microzig = @import("microzig");
const clocks = @import("../clocks/esp32_s31.zig");
const guard = @import("../primary_guard.zig");
const regi2c = @import("../regi2c_s31.zig");
const systimer = @import("../systimer.zig");
const logic = @import("s31.zig");
const p = microzig.chip.peripherals;
const regs = p.ADC;

pub const Unit = enum(u1) { adc1, adc2 };
pub const Sample = struct { code: u16, millivolts: ?i32 };
pub const Error = clocks.LeaseError || error{ ClockUpdateTimeout, UnsupportedRate, Timeout, AnalogTimeout, Faulted };

const Phase = enum { busy, ready, fault };
var owner: ?*Controller = null;

/// Keep this handle stationary until deinit succeeds. The caller configures pads.
pub const Controller = struct {
    lease: clocks.PeripheralLease = .{},
    phase: Phase = .busy,
    weights: [2]logic.Weights = undefined,
    fits: [2]logic.Fits = undefined,

    pub fn init(self: *Controller) Error!void {
        guard.require_primary();
        if (microzig.cpu.interrupt.dispatch_masked()) return error.Busy;
        {
            const cs = microzig.interrupt.enter_critical_section();
            defer cs.leave();
            if (owner != null) return error.Busy;
            try self.lease.claim(.adc, .xtal);
            self.lease.check_reset() catch |err| {
                try self.lease.deinit();
                return err;
            };
            owner = self;
            self.phase = .busy;
            self.lease.reset() catch |err| {
                try self.teardown_locked();
                return err;
            };
        }

        self.setup() catch |err| {
            const cs = microzig.interrupt.enter_critical_section();
            defer cs.leave();
            try self.teardown_locked();
            return err;
        };
        self.set_phase(.ready);
    }

    pub fn read(self: *Controller, unit: Unit, channel: u3) Error!Sample {
        guard.require_primary();
        if (microzig.cpu.interrupt.dispatch_masked()) return error.Busy;
        {
            const cs = microzig.interrupt.enter_critical_section();
            defer cs.leave();
            if (owner != self) return error.Unavailable;
            switch (self.phase) {
                .busy => return error.Busy,
                .fault => return error.Faulted,
                .ready => self.phase = .busy,
            }
        }

        const raw = switch (unit) {
            inline else => |selected| trigger(selected, channel),
        } catch |err| {
            self.set_phase(.fault);
            return err;
        };
        const index = @backingInt(unit);
        const code = logic.fold(raw, &self.weights[index]);
        const sample: Sample = .{ .code = code, .millivolts = self.fits[index].millivolts(code, channel) };
        self.set_phase(.ready);
        return sample;
    }

    pub fn deinit(self: *Controller) Error!void {
        guard.require_primary();
        if (microzig.cpu.interrupt.dispatch_masked()) return error.Busy;
        const cs = microzig.interrupt.enter_critical_section();
        defer cs.leave();
        if (owner != self) return;
        if (self.phase == .busy) return error.Busy;
        try self.teardown_locked();
    }

    fn set_phase(self: *Controller, phase: Phase) void {
        const cs = microzig.interrupt.enter_critical_section();
        defer cs.leave();
        self.phase = phase;
    }

    fn teardown_locked(self: *Controller) Error!void {
        self.phase = .fault;
        try self.lease.check_reset();
        stop(.adc1);
        stop(.adc2);
        try self.lease.reset();
        try self.lease.deinit();
        owner = null;
    }

    fn setup(self: *Controller) Error!void {
        // TRM ADC clock and one-shot configuration, ESP-IDF adc_ll.h.
        p.LP_PERICLKRST.ADC_CTRL.modify(.{ .LP_ADC_CLK_SEL = 1, .LP_ADC_DIV_NUM = 4 });
        regs.CTRL_DATE.modify_one("CLK_EN", 1);
        regs.INT_ENA.write(.{});
        regs.CTRL2.write(.{ .TIMER_TARGET = 0 });
        regs.DMA_CONF.write(.{ .APB_ADC_EOF_NUM = 0 });
        regs.THRES_CTRL.write(.{});
        regs.FILTER_CTRL1.write(.{});
        regs.FSM_WAIT.write(.{ .XPD_WAIT = 8, .RSTB_WAIT = 2 });

        regs.REF_CONTROL.write(.{ .RTC_PRE_CHARGE = 1 });
        try delay_us(2);
        regs.REF_CONTROL.write(.{ .RTC_XPD_REFGEN = 1 });
        try delay_us(600);
        regs.REF_CONTROL.write(.{ .RTC_XPD_REFGEN = 1, .RTC_REF_DELAY = 1 });
        try delay_us(2);

        regs.CTRL0.write(idle(.adc1));
        regs.CTRL1.write(idle(.adc2));
        inline for (.{ Unit.adc1, Unit.adc2 }) |unit| {
            const block = comptime analog_block(unit);
            // ESP-IDF regi2c_saradc.h: REF_SEL_IN and EN_RAW_DATA.
            try regi2c.update(block, 1, 0x30, 0x10);
            try regi2c.update(block, 4, 0x10, 0x10);
            self.weights[@backingInt(unit)] = try calibrate(unit);
        }

        const version = microzig.hal.efuse.block_version();
        const block_version = @as(u9, version.major) * 100 + version.minor;
        const protected = p.EFUSE.RD_REPEAT_DATA0.read().RD_DIS & (1 << 5) != 0;
        const fields = @as(u128, p.EFUSE.RD_SYS_PART2_DATA0.read().SYS_DATA_PART2_0) |
            (@as(u128, p.EFUSE.RD_SYS_PART2_DATA1.read().SYS_DATA_PART2_1) << 32) |
            (@as(u128, p.EFUSE.RD_SYS_PART2_DATA2.read().SYS_DATA_PART2_2) << 64) |
            (@as(u128, p.EFUSE.RD_SYS_PART2_DATA3.read().SYS_DATA_PART2_3) << 96);
        self.fits = .{ logic.decode_fits(block_version, protected, fields, 0), logic.decode_fits(block_version, protected, fields, 1) };
    }
};

fn delay_us(us: u32) error{Timeout}!void {
    const timer = systimer.unit(0);
    const ticks = us * @as(u32, @intCast(systimer.ticks_per_us())) + 1;
    const start = try timer.try_read();
    for (0..ticks) |_| {
        const now = try timer.try_read();
        if (now -% start >= ticks) return;
    }
    return error.Timeout;
}

fn analog_block(comptime unit: Unit) regi2c.Block {
    return if (unit == .adc1) .sar1 else .sar2;
}

fn calibrate(comptime unit: Unit) Error!logic.Weights {
    const block = comptime analog_block(unit);
    try regi2c.update(block, 0, 1, 0); // CAL_DONE
    var differences: logic.Differences = @splat(@splat(0));
    // ESP-IDF adc_periph.c and adc_hal_sw_weight.c.
    for (&differences, 1..) |*row, shift| {
        const mask = @as(u8, 1) << @as(u3, @intCast(shift));
        try regi2c.update(block, 2, 0xff, mask);
        try regi2c.update(block, 3, 0xff, mask - 1);
        for ([_]i8{ 1, -1 }) |sign| {
            try regi2c.update(block, 0, 2, if (sign > 0) 2 else 0); // POL_SEL
            for (0..logic.samples_per_polarity) |_| {
                var raw = try trigger(unit, 0);
                while (raw != 0) {
                    row[@ctz(raw)] += sign;
                    raw &= raw - 1;
                }
            }
        }
    }
    try regi2c.update(block, 2, 0xff, 0);
    try regi2c.update(block, 3, 0xff, 0);
    try regi2c.update(block, 0, 3, 1); // CAL_DONE set, POL_SEL clear
    return logic.calibrate(&differences);
}

fn control(comptime unit: Unit) if (unit == .adc1) @TypeOf(&regs.CTRL0) else @TypeOf(&regs.CTRL1) {
    return if (unit == .adc1) &regs.CTRL0 else &regs.CTRL1;
}

fn idle(comptime unit: Unit) @TypeOf(control(unit).*).underlying_type {
    return if (unit == .adc1)
        .{ .SAR1_PATT_LEN = 0, .SAR1_PATT_TYPE = 1, .XPD_SAR1_FORCE = 3 }
    else
        .{ .SAR2_PATT_LEN = 0, .SAR2_PATT_TYPE = 1, .XPD_SAR2_FORCE = 3 };
}

fn trigger(comptime unit: Unit, channel: u3) error{Timeout}!u17 {
    const first = unit == .adc1;
    const peer: Unit = if (first) .adc2 else .adc1;
    const ctrl = control(unit);
    control(peer).write(idle(peer));
    // ESP-IDF adc_ll.h: channel occupies the high bits of the first pattern entry.
    const pattern = @as(u24, channel) << 20;
    if (first) regs.SAR1_PATT_TAB1.write(.{ .SAR1_PATT_TAB1 = pattern }) else regs.SAR2_PATT_TAB1.write(.{ .SAR2_PATT_TAB1 = pattern });
    const prefix = if (first) "SAR1" else "SAR2";
    var config = idle(unit);
    @field(config, prefix ++ "_TRIGGER_MODE") = 2;
    @field(config, prefix ++ "_PATT_P_CLEAR") = 1;
    ctrl.write(config);
    @field(config, prefix ++ "_PATT_P_CLEAR") = 0;
    ctrl.write(config);
    regs.INT_CLR.write(if (first) .{ .SAR1_DONE_INT_CLR = 1 } else .{ .SAR2_DONE_INT_CLR = 1 });
    @field(config, prefix ++ "_TRIGGER_START") = 1;
    ctrl.write(config);

    if (wait_done(prefix)) {
        const raw = if (first) regs.SAR1_DATA_STATUS.read().APB_SARADC1_DATA else regs.SAR2_DATA_STATUS.read().APB_SARADC2_DATA;
        ctrl.write(idle(unit));
        return @truncate(raw);
    }
    stop(unit);
    ctrl.write(idle(unit));
    return error.Timeout;
}

fn stop(comptime unit: Unit) void {
    const prefix = if (unit == .adc1) "SAR1" else "SAR2";
    var config = idle(unit);
    @field(config, prefix ++ "_TRIGGER_MODE") = 2;
    @field(config, prefix ++ "_TRIGGER_STOP") = 1;
    control(unit).write(config);
}

fn wait_done(comptime prefix: []const u8) bool {
    const done = prefix ++ "_DONE_INT_RAW";
    const timer = systimer.unit(0);
    const start = timer.try_read() catch return @field(regs.INT_RAW.read(), done) != 0;
    const limit: u32 = @intCast(1000 * systimer.ticks_per_us());
    for (0..limit) |_| {
        if (@field(regs.INT_RAW.read(), done) != 0) return true;
        const now = timer.try_read() catch break;
        if (now -% start >= limit) break;
    }
    return @field(regs.INT_RAW.read(), done) != 0;
}
