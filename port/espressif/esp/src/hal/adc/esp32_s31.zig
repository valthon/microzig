//! Polled single-ended ADC on ESP32-S31. See the peripheral design and TRM ADC chapter.
const std = @import("std");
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
pub const Error = clocks.LeaseError || error{ ClockUpdateTimeout, UnsupportedRate, Timeout, AnalogTimeout, Faulted, CleanupFailed };

const gdma = @import("../gdma/esp32_s31.zig");
const dma_logic = @import("../gdma/s31.zig");
const Rx = gdma.Channel(.lp_ahb, 0, .rx);
const dma_conf = &p.ADC_DMA.CONF;
const cleanup_us = 1000;
const cleanup_polls = 16000;

pub const ScanError = Error || gdma.Error || error{ InvalidPattern, InvalidFrame, InvalidPeriod, Overflow };

var drain_words: [16]u32 = undefined;
var drain_descriptor: [1]gdma.Descriptor = undefined;

const Phase = enum { busy, ready, fault };
var owner: ?*Controller = null;

/// Keep this handle stationary until deinit succeeds. The caller configures pads.
pub const Controller = struct {
    lease: clocks.PeripheralLease = .{},
    phase: Phase = .busy,
    weights: [2]logic.Weights = undefined,
    fits: [2]logic.Fits = undefined,
    rx: Rx = .{},
    rx_claimed: bool = false,
    rx_attached: bool = false,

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
        }

        self.setup() catch |err| {
            try self.teardown();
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

    /// Buffers are loaned until return, except on CleanupFailed, when deinit
    /// must succeed before reuse. Any error invalidates the frame. The timeout
    /// includes descriptor setup and DMA service as well as the sampling period.
    pub fn scan(self: *Controller, unit: Unit, channels: []const u3, period_us: u32, words: []u32, descriptors: []gdma.Descriptor, timeout_us: u32, poll_limit: u32) ScanError!void {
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
        var next: Phase = .ready;
        defer self.set_phase(next);

        const target = try logic.scan_target(channels.len, words.len, period_us, timeout_us, poll_limit);
        const buffer = std.mem.sliceAsBytes(words);
        const count = gdma.descriptor_count(buffer.len);
        _ = try dma_logic.validate(.lp_ahb, .{ .address = @intFromPtr(descriptors.ptr), .bytes = count * @sizeOf(gdma.Descriptor) }, .{ .address = @intFromPtr(buffer.ptr), .bytes = buffer.len }, descriptors.len);
        var pattern: [16]u3 = undefined;
        @memcpy(pattern[0..channels.len], channels);

        if (!self.rx_claimed) {
            try self.rx.claim(null);
            self.rx_claimed = true;
        }
        if (!self.rx_attached) {
            self.rx.attach(.{ .trigger = .adc, .direction = .rx }) catch |err| {
                self.finish_arm_error() catch {
                    next = .fault;
                    return error.CleanupFailed;
                };
                return err;
            };
            self.rx_attached = true;
        }
        self.drain() catch |err| {
            if (err == error.CleanupFailed) next = .fault;
            return err;
        };

        const generation = self.arm_scan(unit, pattern[0..channels.len], target, words, descriptors, timeout_us, poll_limit) catch |err| {
            regs.CTRL0.write(idle(.adc1));
            regs.CTRL1.write(idle(.adc2));
            self.finish_arm_error() catch {
                next = .fault;
                return error.CleanupFailed;
            };
            return err;
        };

        var service_error: ?gdma.Error = null;
        var terminal: ?gdma.Completion = null;
        while (true) {
            terminal = self.rx.poll() catch |err| {
                service_error = err;
                break;
            };
            if (terminal != null) break;
            const phase = self.rx.status() catch |err| {
                service_error = err;
                break;
            };
            if (phase != .active and phase != .draining) break;
        }

        requests_off();
        switch (unit) {
            inline else => |selected| {
                const prefix = if (selected == .adc1) "SAR1" else "SAR2";
                control(selected).modify_one(prefix ++ "_TRIGGER_STOP", 1);
                control(selected).write(idle(selected));
            },
        }
        const sar_idle = wait_idle();
        const overflow = regs.INT_RAW.read().FIFO_OVERFLOW_INT_RAW != 0;
        const pending = self.finish_rx() catch {
            next = .fault;
            return error.CleanupFailed;
        };
        const done = terminal orelse pending orelse {
            next = .fault;
            return error.CleanupFailed;
        };
        if (!sar_idle or done.generation != generation) {
            next = .fault;
            return error.CleanupFailed;
        }
        if (overflow) return error.Overflow;
        if (service_error) |err| return err;
        switch (done.outcome) {
            .timeout => return error.Timeout,
            .cancelled, .dma_fault => return error.Failed,
            .success => {},
        }
        try logic.check_frame(@backingInt(unit), pattern[0..channels.len], words);
    }

    pub fn decode_scan_word(self: *Controller, word: u32) error{ Busy, Unavailable, Faulted, InvalidFrame }!Sample {
        guard.require_primary();
        if (microzig.cpu.interrupt.dispatch_masked()) return error.Busy;
        const cs = microzig.interrupt.enter_critical_section();
        defer cs.leave();
        if (owner != self) return error.Unavailable;
        switch (self.phase) {
            .busy => return error.Busy,
            .fault => return error.Faulted,
            .ready => {},
        }
        const tagged = try logic.ScanWord.decode(word);
        const code = logic.fold(tagged.raw, &self.weights[tagged.unit]);
        return .{ .code = code, .millivolts = self.fits[tagged.unit].millivolts(code, tagged.channel) };
    }

    fn drain(self: *Controller) ScanError!void {
        requests_off();
        self.rx.configure() catch |err| {
            try self.finish_arm_error();
            return err;
        };
        dma_conf.write(.{ .APB_ADC_EOF_NUM = 65535, .DMA_EOF_NUM_CLR = 1, .APB_ADC_RESET_FSM = 0, .APB_ADC_TRANS = 0 });
        dma_conf.write(.{ .APB_ADC_EOF_NUM = 65535, .DMA_EOF_NUM_CLR = 0, .APB_ADC_RESET_FSM = 0, .APB_ADC_TRANS = 0 });
        const generation = self.rx.start(&drain_descriptor, std.mem.sliceAsBytes(drain_words[0..]), cleanup_us, cleanup_polls) catch |err| {
            try self.finish_arm_error();
            return err;
        };
        dma_conf.modify_one("APB_ADC_TRANS", 1);
        const dwell = delay_us(100);
        requests_off();
        const done = (self.finish_rx() catch return error.CleanupFailed) orelse return error.CleanupFailed;
        if (done.generation != generation) return error.CleanupFailed;
        try dwell;
        switch (done.outcome) {
            .cancelled, .timeout => {},
            .dma_fault, .success => return error.Failed,
        }
    }

    fn arm_scan(self: *Controller, unit: Unit, channels: []const u3, target: u12, words: []u32, descriptors: []gdma.Descriptor, timeout_us: u32, poll_limit: u32) ScanError!u64 {
        try self.rx.configure();
        // ESP-IDF v6.1.1 adc_ll.h: adc_ll_digi_reset.
        var dma_config: @TypeOf(dma_conf.*).underlying_type = .{
            .APB_ADC_EOF_NUM = 0,
            .DMA_EOF_NUM_CLR = 0,
            .APB_ADC_RESET_FSM = 1,
            .APB_ADC_TRANS = 0,
        };
        dma_conf.write(dma_config);
        dma_config.APB_ADC_RESET_FSM = 0;
        dma_conf.write(dma_config);
        dma_config.DMA_EOF_NUM_CLR = 1;
        dma_conf.write(dma_config);
        dma_config.DMA_EOF_NUM_CLR = 0;
        dma_conf.write(dma_config);

        const tables = logic.pack_pattern(channels);
        switch (unit) {
            inline else => |selected| {
                const prefix = if (selected == .adc1) "SAR1" else "SAR2";
                const peer: Unit = if (selected == .adc1) .adc2 else .adc1;
                control(peer).write(idle(peer));
                inline for (1..5) |i| {
                    const name = prefix ++ std.fmt.comptimePrint("_PATT_TAB{d}", .{i});
                    @field(regs, name).write_raw(tables[i - 1]);
                }
                var config = idle(selected);
                @field(config, prefix ++ "_PATT_LEN") = @intCast(channels.len - 1);
                @field(config, prefix ++ "_PATT_TYPE") = 0;
                @field(config, prefix ++ "_PATT_P_CLEAR") = 1;
                control(selected).write(config);
                @field(config, prefix ++ "_PATT_P_CLEAR") = 0;
                @field(config, prefix ++ "_CLK_POS_SEL") = 1;
                @field(config, prefix ++ "_TRIGGER_MODE") = 1;
                control(selected).write(config);
            },
        }

        regs.CTRL2.write(.{ .TIMER_TARGET = target });
        dma_config.APB_ADC_EOF_NUM = @intCast(words.len);
        dma_conf.write(dma_config);
        const generation = try self.rx.start(descriptors, std.mem.sliceAsBytes(words), timeout_us, poll_limit);
        regs.INT_CLR.write(.{ .FIFO_OVERFLOW_INT_CLR = 1 });
        dma_conf.modify_one("APB_ADC_TRANS", 1);
        regs.CTRL2.modify_one("TIMER_EN", 1);
        return generation;
    }

    fn finish_arm_error(self: *Controller) error{CleanupFailed}!void {
        _ = self.finish_rx() catch return error.CleanupFailed;
        if (!(self.rx.adc_rx_parked() catch return error.CleanupFailed)) {
            self.rx.recover() catch return error.CleanupFailed;
        }
    }

    fn finish_rx(self: *Controller) gdma.Error!?gdma.Completion {
        const stopped = self.rx.stop_adc(cleanup_us, cleanup_polls);
        if (try self.rx.status() == .fault) try self.rx.recover() else try stopped;
        if (try self.rx.status() != .ready) return error.Failed;
        return self.rx.poll();
    }

    pub fn deinit(self: *Controller) Error!void {
        guard.require_primary();
        if (microzig.cpu.interrupt.dispatch_masked()) return error.Busy;
        {
            const cs = microzig.interrupt.enter_critical_section();
            defer cs.leave();
            if (owner != self) return;
            if (self.phase == .busy) return error.Busy;
            self.phase = .busy;
        }
        try self.teardown();
    }

    fn teardown(self: *Controller) Error!void {
        errdefer self.set_phase(.fault);
        {
            const cs = microzig.interrupt.enter_critical_section();
            defer cs.leave();
            try self.lease.check_reset();
            requests_off();
            stop(.adc1);
            stop(.adc2);
            try self.lease.reset();
        }
        const sar_idle = wait_idle();
        if (self.rx_claimed) {
            _ = self.finish_rx() catch return error.CleanupFailed;
        }
        if (!sar_idle) return error.CleanupFailed;
        if (self.rx_claimed) self.release_rx() catch return error.CleanupFailed;
        const cs = microzig.interrupt.enter_critical_section();
        defer cs.leave();
        try self.lease.deinit();
        owner = null;
    }

    fn release_rx(self: *Controller) gdma.Error!void {
        self.rx.deinit() catch |err| {
            if (err != error.Busy or try self.rx.status() != .ready) return err;
            try self.rx.recover();
            try self.rx.deinit();
        };
        self.rx_claimed = false;
        self.rx_attached = false;
    }

    fn set_phase(self: *Controller, phase: Phase) void {
        const cs = microzig.interrupt.enter_critical_section();
        defer cs.leave();
        self.phase = phase;
    }

    fn setup(self: *Controller) Error!void {
        try self.lease.reset();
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

fn requests_off() void {
    regs.CTRL2.modify_one("TIMER_EN", 0);
    dma_conf.modify_one("APB_ADC_TRANS", 0);
}

fn sar_idle_now() bool {
    return regs.SAR1_STATUS.read().SAR1_STATE == 0 and regs.SAR2_STATUS.read().SAR2_STATE == 0;
}

fn wait_idle() bool {
    const timer = systimer.unit(0);
    const start = timer.try_read() catch return sar_idle_now();
    for (0..cleanup_polls) |_| {
        if (sar_idle_now()) return true;
        const now = timer.try_read() catch break;
        if (now -% start >= cleanup_us * systimer.ticks_per_us()) break;
    }
    return sar_idle_now();
}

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
