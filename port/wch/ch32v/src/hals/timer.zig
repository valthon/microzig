//! CH32V general, advanced and basic timers (RM Chapters 14–16).
//! A handle has one foreground owner. GPIO setup stays with the caller.
const std = @import("std");
const microzig = @import("microzig");
const logic = @import("timer_logic.zig");
const clocks = @import("clocks.zig");
const hal_time = @import("time.zig");
const systick = @import("systick_deadline.zig");
const timer_dma = @import("peripheral_dma.zig");
const Duration = microzig.drivers.time.Duration;
const peripherals = microzig.chip.peripherals;
const v30x = @hasDecl(peripherals, "TIM6");

pub const Instance = logic.Instance;
pub const DMA2_Channel = timer_dma.DMA2_Channel;
pub const Error = error{ ClockUnavailable, OutOfRange, ChannelUnavailable, Timeout, Busy, Overcapture, DmaTransferFailed, DmaBoundary };
pub const Ch = enum(u2) { ch1, ch2, ch3, ch4 };
pub const CountMode = enum(u3) { up = 0, down = 1, center_down = 2, center_up = 4, center_both = 6 };
pub const CompareMode = enum(u3) { frozen, active, inactive, toggle, force_inactive, force_active };
pub const CaptureConfig = struct {
    source: enum(u2) { direct = 1, indirect, trc } = .direct,
    edge: enum { rising, falling } = .rising,
    filter: u4 = 0,
    prescaler: enum(u2) { every, every_second, every_fourth, every_eighth } = .every,
};
// RM §15.3.7: SMS=001 counts TI2 edges, SMS=010 counts TI1 edges.
pub const EncoderMode = enum(u3) { ti2 = 1, ti1, ti12 };
pub const Master = enum(u3) { reset, enable, update, cc1, oc1ref, oc2ref, oc3ref, oc4ref };
pub const SlaveMode = enum(u3) { disabled = 0, reset = 4, gated, trigger, external_clock };
pub const Trigger = union(enum) {
    internal: u2,
    timer: Instance,
    ti1_edge,
    ti1,
    ti2,
    etr,

    pub fn itr(index: u2) Trigger {
        return .{ .internal = index };
    }

    fn select(comptime self: Trigger, comptime slave: Instance) u3 {
        return switch (self) {
            .internal => |index| blk: {
                if (logic.shared_itr(slave, index)) break :blk index;
                const source = logic.itr_source(slave, index) orelse @compileError("timer has no ITR");
                require_timer(source);
                break :blk index;
            },
            .timer => |source| blk: {
                if (slave == .tim2 and source == .tim8) break :blk 1;
                require_timer(source);
                break :blk logic.itr_index(slave, source) orelse @compileError("source timer does not drive this slave's ITRs");
            },
            .ti1_edge => 4,
            .ti1 => 5,
            .ti2 => 6,
            .etr => 7,
        };
    }
};

// RM §14.4.19 and §15.4.23 DBA is the register index at stride four.
pub const Reg = logic.Reg;

fn advanced(comptime instance: Instance) bool {
    return switch (instance) {
        .tim1, .tim8, .tim9, .tim10 => true,
        else => false,
    };
}

fn require_timer(comptime instance: Instance) void {
    switch (instance) {
        .tim1, .tim2, .tim3, .tim4 => {},
        .tim5 => if (!v30x and (@import("variant").chip == .v203_d6))
            @compileError("TIM5 is absent on CH32V20x_D6"),
        else => if (!v30x) @compileError("this timer is available on CH32V30x only"),
    }
}

// RM Tables 11-2 through 11-6. Zero denotes a request without a DMA route.
fn dma_channel(comptime t: Instance, comptime ch: ?Ch) u4 {
    const routes: [5]u4 = switch (t) {
        .tim1 => .{ 2, 3, 6, 4, 5 },
        .tim2 => .{ 5, 7, 1, 7, 2 },
        .tim3 => .{ 6, 0, 2, 3, 3 },
        .tim4 => .{ 1, 4, 5, 0, 7 },
        .tim5 => if (v30x) .{ 5, 4, 2, 1, 2 } else .{ 7, 1, 3, 5, 8 },
        .tim6 => .{ 0, 0, 0, 0, 3 },
        .tim7 => .{ 0, 0, 0, 0, 4 },
        .tim8 => .{ 3, 5, 1, 2, 1 },
        .tim9 => .{ 7, 9, 11, 8, 6 },
        .tim10 => .{ 8, 10, 9, 6, 11 },
    };
    return routes[if (ch) |c| @as(usize, @backingInt(c)) else 4];
}

pub fn Timer(comptime instance: Instance) type {
    require_timer(instance);
    if (instance == .tim2 and hal_time.uses_tim2())
        @compileError("TIM2 is owned by hal.time");

    const name = std.fmt.comptimePrint("TIM{d}", .{@as(u8, @backingInt(instance)) + 1});
    const regs = @field(peripherals, name);
    const is_advanced = advanced(instance);
    const basic = instance == .tim6 or instance == .tim7;
    const wide = instance == .tim5 and !v30x;
    const use_dma2 = v30x and @backingInt(instance) >= @backingInt(Instance.tim5);

    return struct {
        const Self = @This();
        pub const Counter = if (wide) u32 else u16;
        pub const DMA_Channel = if (use_dma2) DMA2_Channel else @import("dma.zig").Channel;
        pub const Base = struct { prescaler: u16, period: Counter, mode: CountMode = .up };
        pub const PwmConfig = struct {
            compare: Counter,
            mode: enum(u3) { pwm1 = 6, pwm2 = 7 } = .pwm1,
            inverted: bool = false,
            complementary: bool = false,
        };
        pub const OutputConfig = struct {
            dead_time_ticks: u16 = 0,
            break_input: enum { disabled, active_low, active_high } = .disabled,
        };
        var claim: @import("claim.zig").Claim = .{};

        pub fn init(base: Base) Error!Self {
            if (!clocks.is_ready()) return error.ClockUnavailable;
            try claim.acquire();
            errdefer claim.release();
            // RM §§14.4.14, 15.4.13–14 and 16.4.9: ARR=0 blocks counting.
            if (base.period == 0 or (basic and base.mode != .up)) return error.OutOfRange;
            reset();
            if (!basic) regs.CTLR1.write_raw(@as(u32, @backingInt(base.mode)) << 4);
            // ARR transfers at update in every mode (RM §§14.4.1, 15.4.1, 16.4.1).
            // A burst triggered by one update prepares ARR for the next one.
            regs.CTLR1.modify(.{ .ARPE = 1 });
            regs.PSC.write(.{ .PSC = base.prescaler });
            regs.ATRLR.write_raw(base.period);
            latch_preloads();
            clocks.note_claim();
            return .{};
        }

        fn reset() void {
            const cs = microzig.interrupt.enter_critical_section();
            defer cs.leave();
            clocks.enable_peripheral_clock(@field(clocks.Peripheral, name));
            const rcc_gate = @import("rcc_gate.zig");
            rcc_gate.pulse_reset(if (is_advanced) .APB2PRSTR else .APB1PRSTR, name ++ "RST");
        }

        pub fn init_frequency(hz: u32, resolution: u32) Error!Self {
            if (!clocks.is_ready()) return error.ClockUnavailable;
            if (claim.claimed) return error.Busy;
            const bus = clocks.try_get_freqs() orelse return error.ClockUnavailable;
            const pclk = if (is_advanced) bus.pclk2 else bus.pclk1;
            const clock = if (pclk == bus.hclk) pclk else 2 * pclk;
            const div = try logic.frequency(clock, hz, resolution, std.math.maxInt(Counter));
            return init(.{ .prescaler = div.prescaler, .period = @intCast(div.period) });
        }

        pub fn deinit(_: Self) void {
            reset();
            claim.release();
        }

        pub fn start(_: Self) void {
            regs.CTLR1.modify(.{ .CEN = 1 });
        }

        /// Stop counting and disarm hardware slave starts.
        pub fn stop(_: Self) void {
            const cs = microzig.interrupt.enter_critical_section();
            defer cs.leave();
            const Controls = struct {
                pub fn slave_trigger(_: @This()) bool {
                    return regs.SMCFGR.read().SMS == @backingInt(SlaveMode.trigger);
                }
                pub fn counter_enabled(_: @This()) bool {
                    return regs.CTLR1.read().CEN != 0;
                }
                pub fn disable_counter(_: @This()) void {
                    regs.CTLR1.modify(.{ .CEN = 0 });
                }
                pub fn disable_slave(_: @This()) void {
                    regs.SMCFGR.modify(.{ .SMS = 0 });
                }
            };
            logic.stop_counter(Controls{}, basic);
        }

        // Disable slave starts before trusting CEN. An edge that starts the
        // counter just before disarm leaves CEN set and the call returns Busy.
        fn begin_reconfigure() Error!u3 {
            if (regs.CTLR1.read().CEN != 0) return error.Busy;
            if (basic) return 0;
            const sms = regs.SMCFGR.read().SMS;
            restore_slave(0);
            if (regs.CTLR1.read().CEN != 0) {
                restore_slave(sms);
                return error.Busy;
            }
            return sms;
        }

        fn restore_slave(sms: u3) void {
            if (!basic) regs.SMCFGR.modify(.{ .SMS = sms });
        }

        pub fn count(_: Self) Counter {
            return @truncate(regs.CNT.raw);
        }

        fn compare_reg(comptime ch: Ch) @TypeOf(&regs.CH1CVR) {
            return @ptrCast(&@field(regs.*, std.fmt.comptimePrint("CH{d}CVR", .{@as(u3, @backingInt(ch)) + 1})));
        }

        fn mode_reg(comptime ch: Ch) @TypeOf(&regs.CHCTLR1_Output) {
            if (@backingInt(ch) < 2) return &regs.CHCTLR1_Output;
            return @ptrCast(&regs.CHCTLR2_Output);
        }

        fn mode_shift(comptime ch: Ch) u5 {
            return if (@backingInt(ch) % 2 == 0) 0 else 8;
        }

        fn arm_channel(comptime ch: Ch, mode: u8, inverted: bool, complementary: bool, value: ?Counter) void {
            const enable_shift: u5 = @as(u5, @backingInt(ch)) * 4;
            const channel_mask: u32 = @as(u32, if (is_advanced and ch != .ch4) 0xf else 0x3) << enable_shift;
            const ccer = regs.CCER.raw & ~channel_mask;
            regs.CCER.write_raw(ccer);
            const control = mode_reg(ch);
            const shift = mode_shift(ch);
            control.write_raw((control.raw & ~(@as(u32, 0xff) << shift)) | (@as(u32, mode) << shift));
            if (value) |v| compare_reg(ch).write_raw(v);
            clear_flags(capture_flag(ch) | overcapture_flag(ch));
            const enable: u32 = 1 | (@as(u32, @intFromBool(inverted)) << 1) |
                (if (complementary) @as(u32, 1) << 2 else 0);
            regs.CCER.write_raw(ccer | (enable << enable_shift));
        }

        fn latch_preloads() void {
            clear_flags(1);
            regs.SWEVGR.write(.{ .UG = 1 });
            clear_flags(1);
        }

        /// Configure the shared BDTR controls (RM §14.4.18) while stopped.
        pub fn configure_outputs(_: Self, config: OutputConfig) Error!void {
            if (!is_advanced) return error.ChannelUnavailable;
            const dtg = try logic.dead_time(config.dead_time_ticks);
            const sms = try begin_reconfigure();
            defer restore_slave(sms);
            // Never replay a stale MOE across an asynchronous break.
            regs.BDTR.modify(.{
                .DTG = dtg,
                .BKE = @intFromBool(config.break_input != .disabled),
                .BKP = @intFromBool(config.break_input == .active_high),
                .MOE = 0,
            });
        }

        /// Explicitly enable or rearm advanced outputs after configuring them.
        pub fn set_outputs_enabled(_: Self, enabled: bool) Error!void {
            if (!is_advanced) return error.ChannelUnavailable;
            regs.BDTR.modify(.{ .MOE = @intFromBool(enabled) });
        }

        pub fn pwm(_: Self, ch: Ch, config: PwmConfig) Error!void {
            if (basic) return error.ChannelUnavailable;
            // ARR reads the programmed value, including a pending preload.
            // A complete or partial burst can have replaced it.
            const period: Counter = @truncate(regs.ATRLR.raw);
            if (period == 0 or config.compare > @as(u64, period) + 1) return error.OutOfRange;
            if (config.complementary and (!is_advanced or ch == .ch4)) return error.ChannelUnavailable;
            const sms = try begin_reconfigure();
            defer restore_slave(sms);
            inline for (std.enums.values(Ch)) |channel| {
                if (ch == channel) arm_channel(channel, (@as(u8, @backingInt(config.mode)) << 4) | (1 << 3), config.inverted, config.complementary, config.compare);
            }
            latch_preloads();
        }

        pub fn compare(_: Self, ch: Ch, mode: CompareMode, value: Counter) Error!void {
            if (basic) return error.ChannelUnavailable;
            const sms = try begin_reconfigure();
            defer restore_slave(sms);
            inline for (std.enums.values(Ch)) |channel| {
                if (ch == channel) arm_channel(channel, (@as(u8, @backingInt(mode)) << 4) | (1 << 3), false, false, value);
            }
            latch_preloads();
        }

        /// Write the preload of a PWM or output compare channel.
        pub fn set_compare(_: Self, comptime ch: Ch, value: Counter) Error!void {
            if (basic) @compileError("basic timers have no compare channels");
            if (!logic.compare_writable(@truncate(mode_reg(ch).raw >> mode_shift(ch))))
                return error.ChannelUnavailable;
            compare_reg(ch).write_raw(value);
        }

        pub fn capture(_: Self, ch: Ch, config: CaptureConfig) Error!void {
            if (basic) return error.ChannelUnavailable;
            const mode = @as(u8, @backingInt(config.source)) |
                (@as(u8, @backingInt(config.prescaler)) << 2) | (@as(u8, config.filter) << 4);
            const sms = try begin_reconfigure();
            defer restore_slave(sms);
            inline for (std.enums.values(Ch)) |channel| {
                if (ch == channel) arm_channel(channel, mode, config.edge == .falling, false, null);
            }
        }

        fn capture_flag(ch: Ch) u32 {
            return @as(u32, 1) << (@as(u5, @backingInt(ch)) + 1);
        }

        fn overcapture_flag(ch: Ch) u32 {
            return @as(u32, 1) << (@as(u5, @backingInt(ch)) + 9);
        }

        fn clear_flags(mask: u32) void {
            const all = if (basic) 1 else if (is_advanced) 0x1eff else 0x1e5f;
            regs.INTFR.write_raw(@import("flag_clear.zig").rw0(all, mask));
        }

        fn capture_enabled(comptime ch: Ch) bool {
            return (mode_reg(ch).raw >> mode_shift(ch)) & 3 != 0 and
                regs.CCER.raw & (@as(u32, 1) << (@as(u5, @backingInt(ch)) * 4)) != 0;
        }

        fn pause_capture(ch: Ch) u32 {
            const ccer = regs.CCER.raw;
            regs.CCER.write_raw(ccer & ~(@as(u32, 1) << (@as(u5, @backingInt(ch)) * 4)));
            return ccer;
        }

        pub fn read_capture(_: Self, ch: Ch, timeout: Duration) Error!Counter {
            if (!clocks.is_ready()) return error.ClockUnavailable;
            if (basic) return error.ChannelUnavailable;
            inline for (std.enums.values(Ch)) |channel| {
                if (ch == channel) {
                    if (!capture_enabled(channel)) return error.ChannelUnavailable;
                    if (!hal_time.is_usable()) return error.ClockUnavailable;
                    const deadline = hal_time.tick_deadline_after(timeout);
                    const mask = capture_flag(channel);
                    {
                        const cs = microzig.interrupt.enter_critical_section();
                        defer cs.leave();
                        try deadline.check(hal_time.get_ticks());
                        // Keep CCxE high. Enabling a channel while TRC is
                        // already high can create a capture unrelated to an edge.
                        clear_flags(mask | overcapture_flag(channel));
                    }
                    while (true) {
                        const cs = microzig.interrupt.enter_critical_section();
                        defer cs.leave();
                        const before = deadline.check(hal_time.get_ticks());
                        if (before != error.Timeout and regs.INTFR.raw & mask == 0) continue;
                        const ccer = pause_capture(channel);
                        defer regs.CCER.write_raw(ccer);
                        const status = regs.INTFR.raw;
                        const after = deadline.check(hal_time.get_ticks());
                        // Reading CCR consumes CCxIF. Do it once even if the
                        // frozen capture is being discarded on error.
                        const value: ?Counter = if (status & mask != 0) @truncate(compare_reg(channel).raw) else null;
                        const overcapture = overcapture_flag(channel);
                        if (status & overcapture != 0) {
                            clear_flags(overcapture);
                            return error.Overcapture;
                        }
                        try before;
                        try after;
                        if (value) |sample| return sample;
                    }
                }
            }
            unreachable;
        }

        pub fn encoder(_: Self, mode: EncoderMode, filter: u4) Error!void {
            if (basic) return error.ChannelUnavailable;
            _ = try begin_reconfigure();
            regs.CTLR1.modify(.{ .CMS = 0 });
            const input_mode = 1 | (@as(u8, filter) << 4); // CCxS=01, direct input.
            arm_channel(.ch1, input_mode, false, false, null);
            arm_channel(.ch2, input_mode, false, false, null);
            regs.SMCFGR.modify(.{ .ECE = 0 });
            restore_slave(@backingInt(mode));
        }

        pub fn master(_: Self, trgo: Master) Error!void {
            if (basic and @backingInt(trgo) > @backingInt(Master.update)) return error.ChannelUnavailable;
            const sms = try begin_reconfigure();
            defer restore_slave(sms);
            regs.CTLR2.modify(.{ .MMS = @backingInt(trgo) });
        }

        /// Disabled slave counting can still route TS to capture via TRC.
        pub fn slave(_: Self, comptime trigger: Trigger, mode: SlaveMode) Error!void {
            if (basic) return error.ChannelUnavailable;
            const selection = comptime trigger.select(instance);
            if (selection < 4 and logic.shared_itr(instance, @truncate(selection)))
                return error.ChannelUnavailable;
            if (trigger == .ti1_edge and mode == .gated) return error.OutOfRange;
            _ = try begin_reconfigure();
            regs.SMCFGR.modify(.{ .TS = selection, .ECE = 0 });
            restore_slave(@backingInt(mode));
        }

        fn transfer(comptime ch: ?Ch, comptime channel: DMA_Channel) type {
            if (@backingInt(channel) != dma_channel(instance, ch))
                @compileError("DMA channel does not carry this timer request (RM Tables 11-2 through 11-6)");
            return timer_dma.Transfer(if (use_dma2) .dma2 else .dma1, @backingInt(channel));
        }

        pub const CaptureResult = logic.CaptureResult(Counter);

        /// Supply one phase reference word plus one word per measurement.
        pub fn capture_dma(_: Self, comptime ch: Ch, comptime channel: DMA_Channel, staging: []Counter, timeout: Duration) Error!CaptureResult {
            if (!clocks.is_ready()) return error.ClockUnavailable;
            if (basic) return error.ChannelUnavailable;
            if (staging.len < 2) return error.OutOfRange;
            if (!capture_enabled(ch)) return error.ChannelUnavailable;
            const DMA = transfer(ch, channel);
            const size = if (wide) .word else .halfword;
            const elements = try DMA.validate(@intFromPtr(staging.ptr), staging.len, size);
            const request = @as(u32, 1) << (@as(u5, @backingInt(ch)) + 9);
            const usable = hal_time.is_usable();
            const idle = blk: {
                const cs = microzig.interrupt.enter_critical_section();
                defer cs.leave();
                const requests = regs.DMAINTENR.raw;
                if (requests & (0x1e00 & ~request) != 0) return error.Busy;
                if (!usable) return error.ClockUnavailable;
                const deadline = hal_time.tick_deadline_after(timeout);
                try DMA.reserve();
                deadline.check(hal_time.get_ticks()) catch |err| {
                    DMA.release_reservation();
                    return err;
                };
                const ccer = pause_capture(ch);
                const ccds = regs.CTLR2.read().CCDS;
                regs.DMAINTENR.write_raw(requests & ~request);
                regs.CTLR2.modify(.{ .CCDS = 0 }); // RM §14.4.2, §15.4.2.
                clear_flags(capture_flag(ch) | overcapture_flag(ch));
                DMA.program(@intFromPtr(compare_reg(ch)), @intFromPtr(staging.ptr), elements, size, false, false);
                regs.DMAINTENR.write_raw(requests | request);
                deadline.check(hal_time.get_ticks()) catch |err| {
                    restore_capture_dma(ch, DMA, request, ccer, ccds);
                    return err;
                };
                regs.CCER.write_raw(ccer);
                break :blk .{ ccer, ccds, deadline };
            };

            while (true) {
                const cs = microzig.interrupt.enter_critical_section();
                defer cs.leave();
                const Status = struct {
                    pub fn remaining(_: @This()) u16 {
                        return DMA.remaining();
                    }
                    pub fn overcapture(_: @This()) bool {
                        return regs.INTFR.raw & overcapture_flag(ch) != 0;
                    }
                    pub fn failed(_: @This()) bool {
                        return DMA.flags() & DMA.failed != 0;
                    }
                };
                const Deadline = struct {
                    limit: systick.TickDeadline,

                    pub fn expired(self: @This()) bool {
                        return self.limit.check(hal_time.get_ticks()) == error.Timeout;
                    }
                };
                const outcome = logic.capture_poll(Status{}, Deadline{ .limit = idle[2] });
                if (outcome == .pending) continue;
                restore_capture_dma(ch, DMA, request, idle[0], idle[1]);
                switch (outcome) {
                    .pending => unreachable,
                    .complete => return .from_staging(staging),
                    .overcapture => return error.Overcapture,
                    .failed => return error.DmaTransferFailed,
                    .expired => return error.Timeout,
                }
            }
        }

        fn restore_capture_dma(comptime ch: Ch, comptime DMA: type, request: u32, ccer: u32, ccds: u1) void {
            _ = pause_capture(ch);
            DMA.stop();
            regs.DMAINTENR.write_raw(regs.DMAINTENR.raw & ~request);
            clear_flags(capture_flag(ch) | overcapture_flag(ch));
            DMA.release();
            regs.CTLR2.modify(.{ .CCDS = ccds });
            regs.CCER.write_raw(ccer);
        }

        /// DMA writes a caller-provided sequence through the timer's burst window.
        pub fn burst_dma(self: Self, comptime channel: DMA_Channel, first: Reg, n: u5, data: []const u16, timeout: Duration) Error!void {
            try logic.validate_burst_values(first, n, data);
            return self.burst(channel, first, n, @intFromPtr(data.ptr), data.len, true, timeout);
        }

        /// DMA reads the burst window into a caller-provided buffer.
        pub fn burst_read_dma(self: Self, comptime channel: DMA_Channel, first: Reg, n: u5, data: []u16, timeout: Duration) Error!void {
            return self.burst(channel, first, n, @intFromPtr(data.ptr), data.len, false, timeout);
        }

        fn burst(_: Self, comptime channel: DMA_Channel, first: Reg, n: u5, memory: usize, len: usize, to_timer: bool, timeout: Duration) Error!void {
            if (!clocks.is_ready()) return error.ClockUnavailable;
            if (basic) return error.ChannelUnavailable;
            if (n == 0 or n > 18 or len == 0 or len % n != 0) return error.OutOfRange;
            if (!logic.burst_range_allowed(first, n, is_advanced, to_timer)) return error.OutOfRange;
            if (to_timer) {
                const begin: u6 = @backingInt(first);
                inline for (std.enums.values(Ch)) |ch| {
                    const slot = @as(u6, @backingInt(Reg.ch1cvr)) + @backingInt(ch);
                    if (begin <= slot and slot < begin + n and
                        !logic.compare_writable(@truncate(mode_reg(ch).raw >> mode_shift(ch))))
                        return error.ChannelUnavailable;
                }
            }
            if (!hal_time.is_usable()) return error.ClockUnavailable;
            const deadline = hal_time.tick_deadline_after(timeout);
            const DMA = transfer(null, channel);
            {
                const cs = microzig.interrupt.enter_critical_section();
                defer cs.leave();
                try deadline.check(hal_time.get_ticks());
                try DMA.arm(@intFromPtr(&regs.DMAADR), memory, len, .halfword, to_timer, false);
                errdefer {
                    DMA.stop();
                    DMA.release();
                }
                const previous = regs.DMACFGR.read();
                errdefer regs.DMACFGR.write(previous);
                regs.DMACFGR.modify(.{ .DBA = @backingInt(first), .DBL = n - 1 });
                var requests = regs.DMAINTENR.read();
                requests.UDE = 1;
                try deadline.check(hal_time.get_ticks());
                regs.DMAINTENR.write(requests);
            }
            const result = DMA.wait(deadline);
            DMA.stop();
            regs.DMAINTENR.modify(.{ .UDE = 0 });
            defer DMA.release();
            if (DMA.flags() & DMA.failed != 0) return error.DmaTransferFailed;
            try result;
        }
    };
}

pub const DebugFreeze = struct {
    tim1: ?bool = null,
    tim2: ?bool = null,
    tim3: ?bool = null,
    tim4: ?bool = null,
    tim5: ?bool = null,
    tim6: ?bool = null,
    tim7: ?bool = null,
    tim8: ?bool = null,
    tim9: ?bool = null,
    tim10: ?bool = null,
};

pub fn debug_freeze(config: DebugFreeze) void {
    // RM §34.2.1. Preserve the watchdog and CAN bits and any unspecified timers.
    const csr = microzig.cpu.csr.Csr(0x7c0, u32);
    const cs = microzig.interrupt.enter_critical_section();
    defer cs.leave();
    var value = csr.read_raw();
    inline for (std.enums.values(Instance), .{ 12, 13, 14, 15, 16, 17, 18, 19, 22, 23 }) |instance, bit| {
        if (@field(config, @tagName(instance))) |freeze| {
            const mask = @as(u32, 1) << bit;
            value = (value & ~mask) | (if (freeze) mask else 0);
        }
    }
    csr.write_raw(value);
}
