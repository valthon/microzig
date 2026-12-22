//! CH32V regular ADC conversions (RM §12). A handle has one foreground owner.
const std = @import("std");
const microzig = @import("microzig");
const logic = @import("adc_logic.zig");
const clocks = @import("clocks.zig");
const systick = @import("systick_deadline.zig");
const hal_time = @import("time.zig");
const mdf_time = microzig.drivers.time;
const peripherals = microzig.chip.peripherals;
const DMA = @import("peripheral_dma.zig").Transfer(.dma1, 1);

pub const Channel = enum(u5) {
    in0,
    in1,
    in2,
    in3,
    in4,
    in5,
    in6,
    in7,
    in8,
    in9,
    in10,
    in11,
    in12,
    in13,
    in14,
    in15,
    temperature,
    vrefint,
};

pub const SampleTime = logic.SampleTime;
pub const Config = struct {
    sample_time: SampleTime = .c239_5,
    buffer: bool = false,
    gain: enum(u2) { x1, x4, x16, x64 } = .x1,
    sdk_offset: bool = true,
};
pub const Error = error{
    Timeout,
    ClockTooFast,
    ClockConflict,
    InvalidSequence,
    InvalidConfig,
    Busy,
    DmaTransferFailed,
    DmaBoundary,
    Overrun,
    NoData,
    Stopped,
};

/// Provisional pending the QT Py sweep. DS V2.7 Table 4-27 lists ADC tSTAB
/// as 1 us. RM §12.2.6 does not specify a duration for TSVREFE settling.
pub const internal_settle_us = 10;

const adc_status_flags = 0x1f; // RM §12.3.1: STRT, JSTRT, JEOC, EOC, AWD
const eoc = 1 << 1;
const Unit = enum { adc1, adc2 };
const rcc = peripherals.RCC;
// ADC1 and ADC2 share RCC.ADCPRE (RM §3.4.2). Include initializers
// that are still calibrating and ADC1 ownership held by Continuous.
var adc_clock_users: u2 = 0;

pub fn Adc(comptime unit: Unit) type {
    const adc = switch (unit) {
        .adc1 => peripherals.ADC1,
        .adc2 => peripherals.ADC2,
    };
    const is_d6 = comptime (@import("variant").chip == .v203_d6);
    if (unit == .adc2 and !is_d6 and !@hasDecl(peripherals, "TIM6"))
        @compileError("ADC2 is absent on this CH32V20x part");

    return struct {
        const Self = @This();
        var claim: @import("claim.zig").Claim = .{};

        config: Config,
        offset: i16 = 0,
        internal_enabled: bool = false,
        owns_adc: bool = true,

        pub fn init(config: Config) Error!Self {
            if (!clocks.is_ready()) return error.Timeout;
            try claim.acquire();
            errdefer claim.release();

            if ((!config.buffer and config.gain != .x1) or
                (config.buffer and config.sample_time == .c1_5)) return error.InvalidConfig;
            if (!hal_time.is_usable()) return error.Timeout;
            const clock_hz = blk: {
                const cs = microzig.interrupt.enter_critical_section();
                defer cs.leave();
                const rates = clocks.try_get_freqs() orelse return error.Timeout;
                const pclk = rates.pclk2;
                const held = if (adc_clock_users == 0) null else rcc.CFGR0.read().ADCPRE;
                const requested = try logic.adc_prescaler(pclk, held);
                if (adc_clock_users == 0) rcc.CFGR0.modify_one("ADCPRE", requested);
                adc_clock_users += 1;
                clocks.enable_peripheral_clock(if (unit == .adc1) .ADC1 else .ADC2);
                const reset = if (unit == .adc1) "ADC1RST" else "ADC2RST";
                @import("rcc_gate.zig").pulse_reset(.APB2PRSTR, reset);
                break :blk clocks.get_freqs().adcclk;
            };
            errdefer release_clock();
            var self: Self = .{ .config = config };
            errdefer ctlr2(.{ .ADON = 0 });
            ctlr2(.{ .ADON = 1 });
            // tSTAB (DS V2.7 Table 4-27) and at least two ADCCLK (RM §12.2.2).
            wait_us(@max(4, cycles_us(4, clock_hz)));

            const hclk = hal_time.tick_hz();
            const calibration_ticks = logic.cycles_to_ticks(800, hclk, clock_hz); // 4 × 100 ADCCLK
            var codes: [10]u16 = undefined;
            for (codes[0..if (config.sdk_offset) codes.len else 1]) |*code| {
                try calibrate("RSTCAL", .{ .RSTCAL = 1 }, calibration_ticks);
                try calibrate("CAL", .{ .CAL = 1 }, calibration_ticks);
                code.* = @as(u12, @truncate(adc.RDATAR_DR_ACT_DCG.raw));
            }
            if (config.sdk_offset) self.offset = calibration_offset(&codes, is_d6);
            adc.CTLR1.modify(.{ .BUFEN = @intFromBool(config.buffer), .PGA = @backingInt(config.gain) });
            clocks.note_claim();
            return self;
        }

        /// ADC CTLR2 ADON (RM §12.3.3): rewriting an unchanged powered
        /// register triggers a conversion. Centralize every control write.
        fn prepare_ctlr2(fields: anytype) ?@TypeOf(adc.CTLR2.read()) {
            const old = adc.CTLR2.read();
            var next = old;
            inline for (@typeInfo(@TypeOf(fields)).@"struct".field_names) |field| {
                @field(next, field) = @field(fields, field);
            }
            const old_bits: u32 = @bitCast(old);
            const next_bits: u32 = @bitCast(next);
            return if (next_bits == old_bits) null else next;
        }

        fn ctlr2(fields: anytype) void {
            if (prepare_ctlr2(fields)) |value| adc.CTLR2.write(value);
        }

        fn calibrate(comptime flag: []const u8, fields: anytype, ticks: u64) error{Timeout}!void {
            const Poll = struct {
                fn ready(_: void) error{}!bool {
                    return @field(adc.CTLR2.read(), flag) == 0;
                }
            };
            // A short ISR can exceed the hardware budget even when the
            // ADC finishes on time. Keep the bounded poll in this section.
            const cs = microzig.interrupt.enter_critical_section();
            defer cs.leave();
            const control = prepare_ctlr2(fields);
            const started = hal_time.get_ticks();
            if (control) |value| adc.CTLR2.write(value);
            const deadline: systick.TickDeadline = .{ .start = started, .budget = ticks };
            try hal_time.wait_until_ready({}, Poll.ready, deadline, hal_time.get_ticks, null);
        }

        /// Enable and settle the internal channels before returning. Keep
        /// HCLK stable during this call, as for other SysTick-based waits.
        pub fn enable_internal(self: *Self) void {
            if (unit != .adc1) @compileError("internal channels are available on ADC1 only");
            if (!self.owns_adc or self.internal_enabled) return;
            ctlr2(.{ .TSVREFE = 1 });
            wait_us(internal_settle_us);
            self.internal_enabled = true;
        }

        fn validate(self: Self, channels: []const Channel) Error!void {
            if (!self.owns_adc) return error.Busy;
            if (channels.len == 0 or channels.len > 16) return error.InvalidSequence;
            for (channels) |channel| {
                if (is_internal(channel) and !self.internal_enabled) return error.InvalidConfig;
            }
        }

        fn choice(self: Self, channel: Channel, clock_hz: u32) SampleTime {
            return logic.sample_time(self.config.sample_time, self.config.buffer or
                self.internal_enabled, is_internal(channel), clock_hz);
        }

        fn program_sequence(self: Self, channels: []const Channel, scan_mode: bool, clock_hz: u32) u32 {
            var ranks: [3]u32 = .{ 0, 0, @as(u32, @intCast(channels.len - 1)) << 20 };
            var pass_cycles: u32 = 0;
            for (channels, 0..) |channel, rank| {
                const number = @backingInt(channel);
                const sample = self.choice(channel, clock_hz);
                if (number < 10)
                    set_sample(&adc.SAMPTR2_CHARGE2, number, sample)
                else
                    set_sample(&adc.SAMPTR1_CHARGE1, number - 10, sample);
                ranks[rank / 6] |= @as(u32, number) << @as(u5, @intCast((rank % 6) * 5));
                pass_cycles += @as(u32, sample.half_cycles()) + 22; // RM §12.2.2
            }
            adc.RSQR3__CHANNEL.write_raw(ranks[0]);
            adc.RSQR2.write_raw(ranks[1]);
            adc.RSQR1.write_raw(ranks[2]);
            adc.CTLR1.modify(.{ .SCAN = @intFromBool(scan_mode) });
            return pass_cycles;
        }

        fn clear_result() void {
            adc.STATR.write_raw(@import("flag_clear.zig").rw0(adc_status_flags, eoc));
            _ = adc.RDATAR_DR_ACT_DCG.raw;
        }

        // Caller masks interrupts, including for the final clock sample and
        // write. Prepare the register before checking the start deadline.
        const software_trigger = .{ .EXTSEL = 7, .EXTTRIG = 1, .SWSTART = 1 };

        fn start(deadline: ?systick.TickDeadline) error{Timeout}!void {
            const control = prepare_ctlr2(software_trigger);
            if (deadline) |limit| try limit.check(hal_time.get_ticks());
            if (control) |value| adc.CTLR2.write(value);
        }

        fn recover(self: *Self) void {
            ctlr2(.{ .DMA = 0, .CONT = 0, .EXTTRIG = 0 });
            ctlr2(.{ .ADON = 0 });
            wait_us(4);
            ctlr2(.{ .ADON = 1 });
            wait_us(4);
            if (self.internal_enabled) wait_us(internal_settle_us);
            clear_result();
        }

        pub fn read(self: *Self, channel: Channel, timeout: mdf_time.Duration) Error!u12 {
            try self.validate(&.{channel});
            if (!hal_time.is_usable()) return error.Timeout;
            const caller_deadline = hal_time.tick_deadline_after(timeout);
            const Poll = struct {
                fn ready(_: void) error{}!bool {
                    return adc.STATR.raw & eoc != 0;
                }
            };
            const completion = blk: {
                const cs = microzig.interrupt.enter_critical_section();
                defer cs.leave();
                const rates = clocks.try_get_freqs() orelse return error.Timeout;
                const clock_hz = try checked_adc_clock(rates.adcclk);
                const conversion_cycles = self.program_sequence(&.{channel}, false, clock_hz);
                // Calculate the 4× hardware budget before starting conversion.
                const budget = logic.cycles_to_ticks(conversion_cycles * 4, hal_time.tick_hz(), clock_hz);
                const caller = caller_deadline;
                clear_result();
                const control = prepare_ctlr2(software_trigger);
                const started = hal_time.get_ticks();
                try caller.check(started);
                if (control) |value| adc.CTLR2.write(value);
                const limit = caller.limit_from(started, budget);
                break :blk hal_time.wait_until_ready({}, Poll.ready, limit, hal_time.get_ticks, null);
            };
            completion catch |err| {
                self.recover();
                return err;
            };
            const result = corrected(adc.RDATAR_DR_ACT_DCG.raw, self.offset);
            ctlr2(.{ .EXTTRIG = 0 });
            return result;
        }

        fn arm_dma(comptime channel: @import("dma.zig").Channel, buffer: []u16, circular: bool) Error!void {
            comptime {
                if (unit != .adc1) @compileError("only ADC1 supports regular DMA");
                if (channel != .Ch1) @compileError("ADC1 needs DMA1 channel 1 (RM Table 11-2)");
            }
            DMA.arm(@intFromPtr(&adc.RDATAR_DR_ACT_DCG), @intFromPtr(buffer.ptr), buffer.len, .halfword, false, circular) catch |err| switch (err) {
                error.OutOfRange => return error.InvalidSequence,
                error.ClockUnavailable => return error.Timeout,
                else => |e| return e,
            };
        }

        pub fn scan(self: *Self, comptime channel: @import("dma.zig").Channel, channels: []const Channel, out: []u16, timeout: mdf_time.Duration) Error!void {
            if (!hal_time.is_usable()) return error.Timeout;
            try self.validate(channels);
            if (out.len != channels.len) return error.InvalidSequence;
            const clock_hz = try adc_clock();
            const deadline = hal_time.tick_deadline_after(timeout);
            {
                const cs = microzig.interrupt.enter_critical_section();
                defer cs.leave();
                try deadline.check(hal_time.get_ticks());
                try arm_dma(channel, out, false);
                errdefer {
                    DMA.stop();
                    ctlr2(.{ .DMA = 0 });
                    DMA.release();
                }
                _ = self.program_sequence(channels, true, clock_hz);
                clear_result();
                // With EXTTRIG off, setting DMA alone cannot start conversion.
                const request = prepare_ctlr2(.{ .DMA = 1 });
                try deadline.check(hal_time.get_ticks());
                if (request) |value| adc.CTLR2.write(value);
                try start(deadline);
            }
            const result = DMA.wait(deadline);
            DMA.stop();
            defer DMA.release();
            if (DMA.flags() & DMA.failed != 0) {
                self.recover();
                return error.DmaTransferFailed;
            }
            result catch |err| {
                self.recover();
                return err;
            };
            ctlr2(.{ .DMA = 0, .EXTTRIG = 0 });
            for (out) |*sample| sample.* = corrected(sample.*, self.offset);
        }

        pub fn start_continuous(self: *Self, comptime channel: @import("dma.zig").Channel, channels: []const Channel, ring: []u16) Error!Continuous {
            try self.validate(channels);
            if (ring.len != channels.len * 2) return error.InvalidSequence;
            if (!hal_time.is_usable()) return error.Timeout;
            const pass_cycles = blk: {
                const cs = microzig.interrupt.enter_critical_section();
                defer cs.leave();
                const clock_hz = try adc_clock();
                try arm_dma(channel, ring, true);
                const cycles = self.program_sequence(channels, true, clock_hz);
                clear_result();
                // RM §12.2.2: arm DMA and enable the ADC request before triggering.
                ctlr2(.{ .CONT = 1, .DMA = 1 });
                start(null) catch unreachable;
                break :blk cycles;
            };
            const owned = self.*;
            self.owns_adc = false;
            return .{ .adc = owned, .ring = ring, .pass_cycles = pass_cycles };
        }

        pub fn deinit(self: *Self) void {
            if (!self.owns_adc) return;
            ctlr2(.{ .ADON = 0, .TSVREFE = 0 });
            self.owns_adc = false;
            release_clock();
            claim.release();
        }
    };
}

pub const Continuous = struct {
    adc: Adc(.adc1),
    // Remains DMA-owned until stop succeeds or a transfer failure aborts it.
    ring: []u16,
    pass_cycles: u32,
    has_pass: bool = false,
    state: enum { running, stopped, returned } = .running,

    /// `out` must be separate from the DMA ring. It changes only on success.
    pub fn latest(self: *Continuous, out: []u16) Error!void {
        return self.latest_after_copy(out, struct {
            fn run() void {}
        }.run);
    }

    /// The bench uses this hook to force DMA progress within the copy's
    /// validation window. The hook must not access this handle or its buffers.
    pub fn latest_after_copy(self: *Continuous, out: []u16, comptime after_copy: fn () void) Error!void {
        switch (self.state) {
            .stopped => return error.Stopped,
            .returned => return error.Busy,
            .running => {},
        }
        const half_len = self.ring.len / 2;
        if (out.len != half_len) return error.InvalidSequence;

        const flags = DMA.flags();
        if (flags & DMA.failed != 0) {
            self.abort_dma();
            return error.DmaTransferFailed;
        }
        if (!self.has_pass) {
            if (flags & (DMA.half | DMA.complete) == 0) return error.NoData;
            self.has_pass = true;
        }
        DMA.clear(DMA.half | DMA.complete);
        const half = logic.last_complete_half(half_len, DMA.remaining());
        const start_index = if (half == .first) 0 else half_len;
        const samples: [*]const volatile u16 = self.ring.ptr;
        var copy: [16]u16 = undefined;
        for (copy[0..half_len], 0..) |*sample, i|
            sample.* = samples[start_index + i];
        after_copy();
        const end_flags = DMA.flags();
        if (end_flags & DMA.failed != 0) {
            self.abort_dma();
            return error.DmaTransferFailed;
        }
        const watched = if (half == .first) DMA.complete else DMA.half;
        if (end_flags & watched != 0) return error.Overrun;
        for (out, copy[0..half_len]) |*sample, raw|
            sample.* = corrected(raw, self.adc.offset);
    }

    fn abort_dma(self: *Continuous) void {
        DMA.stop();
        self.adc.recover();
        DMA.release();
        self.state = .stopped;
    }

    pub fn stop(self: *Continuous) Error!Adc(.adc1) {
        if (self.state == .returned) return error.Busy;
        if (self.state == .running) {
            const clock_hz = adc_clock() catch |err| {
                DMA.stop();
                const failed = DMA.flags() & DMA.failed != 0;
                self.adc.recover();
                DMA.release();
                self.state = .stopped;
                return if (failed) error.DmaTransferFailed else err;
            };
            Adc(.adc1).ctlr2(.{ .CONT = 0 });
            wait_us(cycles_us(self.pass_cycles * 4, clock_hz));
            DMA.stop();
            if (DMA.flags() & DMA.failed != 0) {
                self.adc.recover();
                DMA.release();
                self.state = .stopped;
                return error.DmaTransferFailed;
            }
            Adc(.adc1).ctlr2(.{ .DMA = 0, .EXTTRIG = 0 });
            Adc(.adc1).clear_result();
            DMA.release();
        }
        self.state = .returned;
        return self.adc;
    }
};

fn release_clock() void {
    const cs = microzig.interrupt.enter_critical_section();
    defer cs.leave();
    adc_clock_users -= 1;
}

fn set_sample(reg: anytype, slot: u5, sample: SampleTime) void {
    const shift: u5 = @intCast(slot * 3);
    reg.write_raw((reg.raw & ~(@as(u32, 7) << shift)) | (@as(u32, @backingInt(sample)) << shift));
}

fn is_internal(channel: Channel) bool {
    return @backingInt(channel) >= @backingInt(Channel.temperature);
}

fn ready_after(us: u64) u64 {
    // now() rounds down to a whole microsecond.
    return hal_time.get_time_since_boot().to_us() +| (us +| 1);
}

fn adc_clock() error{ ClockTooFast, Timeout }!u32 {
    const rates = clocks.try_get_freqs() orelse return error.Timeout;
    return checked_adc_clock(rates.adcclk);
}

fn checked_adc_clock(clock_hz: u32) error{ClockTooFast}!u32 {
    if (clock_hz > 14_000_000) return error.ClockTooFast;
    return clock_hz;
}

fn cycles_us(half_cycles: u32, clock_hz: u32) u64 {
    const denominator = @as(u64, clock_hz) * 2;
    return (@as(u64, half_cycles) * 1_000_000 + denominator - 1) / denominator;
}

fn wait_until_us(ready: u64) void {
    while (hal_time.get_time_since_boot().to_us() < ready) {}
}

fn wait_us(us: u64) void {
    wait_until_us(ready_after(us));
}

fn corrected(raw: u32, offset: i16) u12 {
    const sample: u12 = @truncate(raw);
    return @intCast(std.math.clamp(@as(i32, sample) + offset, 0, 4095));
}

fn calibration_offset(codes: *[10]u16, dual_reference: bool) i16 {
    std.mem.sort(u16, codes, {}, comptime std.sort.asc(u16));
    const middle = codes[2..8];
    if (!dual_reference) return 2048 - rounded_mean(middle, 2048);
    // WCH EVT ch32v20x_adc.c Get_CalibrationValue, D6 reference split.
    const split = for (middle, 0..) |code, i| {
        if (code > 1536) break i;
    } else middle.len;
    const sum = (1024 - rounded_mean(middle[0..split], 1024)) +
        (2048 - rounded_mean(middle[split..], 2048));
    return @divTrunc(sum, 2) + @rem(sum, 2);
}

fn rounded_mean(samples: []const u16, fallback: i16) i16 {
    if (samples.len == 0) return fallback;
    var sum: u32 = 0;
    for (samples) |sample| sum += sample;
    return @intCast((sum + samples.len / 2) / samples.len);
}

pub fn temperature_c(mv: i32) i32 {
    // Factory word from WCH EVT TempSensor_Volt_To_Temper.
    const factory: *const volatile u32 = @ptrFromInt(0x1ffff720);
    return logic.temperature_from_word(mv, factory.*);
}
