//! ST LSM6DS3TR-C over I²C (datasheet DocID030071 Rev 3).
const std = @import("std");
const I2C_Device = @import("../base/I2C_Device.zig");
const IMU = @import("../base/IMU.zig");
const ClockDevice = @import("../base/ClockDevice.zig");
const Digital_IO = @import("../base/Digital_IO.zig");
const TimeSync = @import("../imu/time_sync.zig").TimeSync;

pub const LSM6DS3TR_C = struct {
    pub const Stream = StreamDevice;

    /// Host time allowed for the two counter reads at this bus rate.
    pub fn timestamp_pair_limit_us(scl_hz: u32) ?u16 {
        if (scl_hz == 0 or scl_hz > 400_000) return null;
        const limit = 2 * bus_us(timestamp_read_bytes, scl_hz) + sync_margin_us;
        return if (limit <= TimeSync.max_pair_us) @intCast(limit) else null;
    }

    bus: I2C_Device,
    address: I2C_Device.Address,

    // Datasheet §9.12 and §4.1 Table 3.
    pub const device_id = 0x6a;
    pub const accel_mg_per_lsb = 0.061;
    pub const gyro_mdps_per_lsb = 8.75;

    pub const Sample = struct {
        /// X, Y, Z raw acceleration counts at ±2 g.
        accel: [3]i16,
        /// X, Y, Z raw angular-rate counts at ±250 degrees/s.
        gyro: [3]i16,
    };

    pub fn who_am_i(dev: LSM6DS3TR_C) I2C_Device.InterfaceError!u8 {
        var id: [1]u8 = undefined;
        try dev.bus.write_then_read(dev.address, &.{0x0f}, &id);
        return id[0];
    }

    /// Configure after power-on or reset, when IF_INC is set by default.
    /// Probe WHO_AM_I first and wait for the sensors to settle after setup.
    pub fn configure(dev: LSM6DS3TR_C) I2C_Device.InterfaceError!void {
        // Datasheet §9.13–9.15: CTRL1_XL and CTRL2_G at 104 Hz and default
        // ranges, followed by CTRL3_C with BDU and IF_INC for a coherent burst.
        try dev.bus.write(dev.address, &.{ 0x10, 0x40, 0x40, 0x44 });
    }

    pub fn data_ready(dev: LSM6DS3TR_C) I2C_Device.InterfaceError!bool {
        // Datasheet §9.27: STATUS_REG.GDA and XLDA.
        var status: [1]u8 = undefined;
        try dev.bus.write_then_read(dev.address, &.{0x1e}, &status);
        return status[0] & 0b11 == 0b11;
    }

    pub fn read_sample(dev: LSM6DS3TR_C) I2C_Device.InterfaceError!Sample {
        // Datasheet §9.29–9.40: signed little-endian gyro, then accel.
        var data: [12]u8 = undefined;
        try dev.bus.write_then_read(dev.address, &.{0x22}, &data);
        var sample: Sample = undefined;
        inline for (0..3) |axis| {
            sample.gyro[axis] = std.mem.readInt(i16, data[2 * axis ..][0..2], .little);
            sample.accel[axis] = std.mem.readInt(i16, data[6 + 2 * axis ..][0..2], .little);
        }
        return sample;
    }
};

test "LSM6DS3TR-C register commands and signed axis order" {
    var test_bus = I2C_Device.TestDevice.init(&.{
        &.{0x6a},
        &.{0x03},
        &.{ 0x34, 0x12, 0xfe, 0xff, 0x00, 0x80, 0x42, 0x00, 0x00, 0x40, 0xff, 0x7f },
    }, true);
    defer test_bus.deinit();
    const dev: LSM6DS3TR_C = .{ .bus = test_bus.i2c_device(), .address = @fromBackingInt(0x6a) };

    try std.testing.expectEqual(LSM6DS3TR_C.device_id, try dev.who_am_i());
    try dev.configure();
    try std.testing.expect(try dev.data_ready());
    const sample = try dev.read_sample();
    try std.testing.expectEqual([3]i16{ 0x1234, -2, -32768 }, sample.gyro);
    try std.testing.expectEqual([3]i16{ 0x42, 0x4000, 32767 }, sample.accel);
    try test_bus.expect_sent(&.{ &.{0x0f}, &.{ 0x10, 0x40, 0x40, 0x44 }, &.{0x1e}, &.{0x22} });
}

// DocID030071 Rev 3 §§4.1, 5.5 and 9.4–9.8, 9.13–9.14.
const rates = [_]u32{ 12_500, 26_000, 52_000, 104_000, 208_000, 416_000, 833_000, 1_666_000, 3_333_000, 6_666_000 };
const accel_ranges = [_]u16{ 2, 4, 8, 16 };
const gyro_ranges = [_]u16{ 125, 250, 500, 1000, 2000 };
const accel_fs = [_]u8{ 0, 2, 3, 1 };
const gyro_fs = [_]u8{ 2, 0, 4, 8, 12 };
const gyro_scale = [_]u32{ 4_375_000, 8_750_000, 17_500_000, 35_000_000, 70_000_000 };
// Reserve 10% above nominal ODR for bus admission and startup cadence bounds.
fn worst_rate_mhz(rate: u32) u32 {
    return (rate * 11 + 9) / 10;
}

fn slow_period_us(rate: u32) u64 {
    // Settling and shutdown must allow the longest period, at 90% ODR.
    return std.math.divCeil(u64, 10_000_000_000, @as(u64, rate) * 9) catch unreachable;
}

// Estimate updates after which an establishment error of up to five ticks (the board's
// largest step) has decayed below a tenth of a tick: 5 * (15/16)^64 < 0.1.
const settle_updates = 64;

fn period_tolerance(period: u32) u32 {
    return 8 + period / 64;
}

fn project_tick(anchor: u24, intervals: u8, period_q8: u32) u24 {
    const offset = (intervals * @as(u64, period_q8) + 128) / 256;
    return anchor +% @as(u24, @truncate(offset));
}

fn slow_period_ticks(rate: u32) u32 {
    return @intCast((slow_period_us(rate) + TimeSync.tick_us - 1) / TimeSync.tick_us);
}

fn tick_delta(tick: u24, reference: u24) i24 {
    return @bitCast(tick -% reference);
}

fn near_carry(predicted: u24, tolerance: u32) bool {
    const boundary = (predicted +% 128) & 0xffff00;
    return @abs(tick_delta(predicted, boundary)) <= tolerance or
        @abs(tick_delta(predicted, boundary -% 1)) <= tolerance;
}

comptime {
    // DocID030071 Rev 3 §9.8, Table 41 (FIFO ODR). Establishment
    // accepts at most one and a half slow-side periods at the slowest ODR.
    const max_period = 3 * slow_period_ticks(rates[0]) / 2;
    std.debug.assert(2 * period_tolerance(max_period) + 1 < 256);
}

const fifo_words = 2048;
const frame_words = 9;
const frame_bytes = frame_words * 2;
const fifo_frames = fifo_words / frame_words;
const sync_attempts = 4;
const timestamp_read_bytes = 3 + 3;
const sync_margin_us = 1730; // Keep the 2 ms bracket at 400 kHz.
const status_bytes = 3 + 4;

fn fixed_service_us(scl_hz: u32) u64 {
    return 2 * bus_us(3 + 1, scl_hz) + // Identity and CTRL3_C.
        2 * bus_us(status_bytes, scl_hz) + // Initial and final FIFO status.
        2 * sync_attempts * bus_us(timestamp_read_bytes, scl_hz) +
        bus_us(3 + 3, scl_hz) + bus_us(3 + 2, scl_hz) + // Both event sources.
        2 * bus_us(2 + 1, scl_hz); // Bypass and continuous on a FIFO reset.
}

const Registers = struct {
    tap: u8 = 0,
    tap_6d: u8 = 0,
    tap_duration: u8 = 0,
    wake_threshold: u8 = 0,
    wake_duration: u8 = 0x10, // TIMER_HR, AN5130 §6.5
    free_fall: u8 = 0,
    md1: u8 = 0,
    int1: u8 = 0,
    embedded: u8 = 0,
};

fn field(value: u32, multiplier: u32, divisor: u32, max: u8) IMU.Error!u8 {
    const code = std.math.divCeil(u64, @as(u64, value) * multiplier, divisor) catch unreachable;
    if (code > max) return error.InvalidConfig;
    return @intCast(code);
}

fn tap_duration(ms: u16, rate: u32, step: u32, max: u8) IMU.Error!u8 {
    if (@as(u64, ms) * rate <= step * 500_000) return 0;
    return field(ms, rate, step * 1_000_000, max);
}

fn needs_event_range(e: IMU.EventSet) bool {
    return e.single_tap or e.double_tap or e.wake_up;
}

fn needs_event_rate(config: IMU.EventConfig) bool {
    const e = config.enabled;
    return e.tilt or e.step or e.significant_motion or
        (e.free_fall and config.free_fall_ms != 0) or needs_event_range(e);
}

fn encode_events(config: IMU.EventConfig, accel_range: ?u16, configured_rate: ?u32) IMU.Error!Registers {
    const e = config.enabled;
    if (e.single_tap and e.double_tap) return error.InvalidConfig;
    var regs: Registers = .{};
    if (@as(u8, @bitCast(e)) == 0) return regs;
    if (configured_rate) |rate| {
        if ((e.tilt or e.step or e.significant_motion) and rate < 26_000)
            return error.InvalidConfig;
    }
    // Use the most permissive supported range and rate for unknown inputs
    // to reject impossible thresholds and durations before staging a request.
    const range_mg = @as(u32, accel_range orelse accel_ranges[accel_ranges.len - 1]) * 1000;
    const rate = worst_rate_mhz(configured_rate orelse rates[0]);

    // AN5130 §§5.1–5.5: LIR, interrupt routing, thresholds and time windows.
    regs.tap = 0x81;
    if (e.single_tap or e.double_tap) {
        regs.tap |= 0x0e;
        // AN5130 §5.5.1: DOUBLE_TAP is also required to latch a
        // single tap; SINGLE_TAP still routes that event (DS §9.81).
        regs.md1 |= if (e.single_tap) @as(u8, 0x48) else 0x08;
        regs.tap_6d = try field(config.tap_threshold_mg, 32, range_mg, 31);
        regs.tap_duration = (try tap_duration(config.tap_shock_ms, rate, 8, 3)) |
            ((try tap_duration(config.tap_quiet_ms, rate, 4, 3)) << 2);
        if (e.double_tap) {
            regs.wake_threshold |= 0x80;
            regs.tap_duration |= (try tap_duration(config.double_tap_gap_ms, rate, 32, 15)) << 4;
        }
    }
    if (e.wake_up) {
        const wake = try field(config.wake_up_threshold_mg, 64, range_mg, 63);
        if (e.single_tap or e.double_tap) {
            if (accel_range != null) {
                if (@as(u16, regs.tap_6d) * 2 <= wake) return error.InvalidConfig;
            } else {
                // Rounding can change the ordering. Reject it now only when
                // no supported range can represent both thresholds in order.
                for (accel_ranges) |range| {
                    const mg = @as(u32, range) * 1000;
                    const tap = field(config.tap_threshold_mg, 32, mg, 31) catch continue;
                    const wk = field(config.wake_up_threshold_mg, 64, mg, 63) catch continue;
                    if (@as(u16, tap) * 2 > wk) break;
                } else return error.InvalidConfig;
            }
        }
        regs.md1 |= 0x20;
        regs.wake_threshold |= wake;
        regs.wake_duration |= (try field(config.wake_up_ms, rate, 1_000_000, 3)) << 5;
    }
    if (e.free_fall) {
        const thresholds = [_]u16{ 156, 219, 250, 312, 344, 406, 469, 500 };
        const threshold = for (thresholds, 0..) |value, index| {
            if (value >= config.free_fall_threshold_mg) break @as(u8, @intCast(index));
        } else return error.InvalidConfig;
        const duration = try field(config.free_fall_ms, rate, 1_000_000, 63);
        regs.md1 |= 0x10;
        regs.free_fall = (duration << 3) | threshold;
        regs.wake_duration |= (duration & 0x20) << 2;
    }
    if (e.orientation) {
        regs.md1 |= 0x04;
        regs.tap_6d |= switch (config.orientation_threshold_deg) {
            80 => 0,
            70 => 0x20,
            60 => 0x40,
            50 => 0x60,
            else => return error.InvalidConfig,
        };
    }

    // AN5130 §§6.1–6.3: FUNC_EN, PEDO_EN, SIGN_MOTION_EN and TILT_EN.
    if (e.tilt or e.step or e.significant_motion) regs.embedded |= 0x04;
    if (e.step) {
        regs.embedded |= 0x10;
        regs.int1 |= 0x80;
    }
    if (e.significant_motion) {
        regs.embedded |= 0x01;
        regs.int1 |= 0x40;
    }
    if (e.tilt) {
        regs.embedded |= 0x08;
        regs.md1 |= 0x02;
    }
    return if (accel_range == null) .{} else regs;
}

const FifoStatus = struct {
    words: u16,
    pattern: u16,
    overrun: bool,
    empty: bool,
};

fn decode_word(data: []const u8, index: usize) i16 {
    return std.mem.readInt(i16, data[2 * index ..][0..2], .little);
}

fn decode_frame(data: *const [frame_bytes]u8) struct { accel: [3]i32, gyro: [3]i32, tick: u24 } {
    // AN5130 §§8.5, 8.8 Table 73: gyro then accel then timestamp/step data.
    return .{
        .gyro = .{ decode_word(data, 0), decode_word(data, 1), decode_word(data, 2) },
        .accel = .{ decode_word(data, 3), decode_word(data, 4), decode_word(data, 5) },
        .tick = (@as(u24, data[13]) << 16) | (@as(u24, data[12]) << 8) | data[15],
    };
}

fn bus_us(bytes: u64, scl_hz: u32) u64 {
    return (bytes * 9_000_000 + scl_hz - 1) / scl_hz;
}

const FollowerSteps = struct {
    min: u32 = std.math.maxInt(u32),
    max: u32 = 0,

    fn single(step: u32) FollowerSteps {
        return .{ .min = step, .max = step };
    }

    fn include(self: *FollowerSteps, n1: u24, n2: u24, n3: ?u24) void {
        const step: u32 = n2 -% n1;
        self.min = @min(self.min, step);
        self.max = @max(self.max, step);
        if (n3) |tick| {
            const next_step: u32 = tick -% n2;
            self.min = @min(self.min, next_step);
            self.max = @max(self.max, next_step);
        }
    }
};

fn StreamDevice(comptime decode_frames: u16) type {
    if (decode_frames == 0) @compileError("IMU decode storage must hold at least one frame");
    const batch_limit = @min(decode_frames, fifo_frames / 2);
    const max_held_frames = 3;

    return struct {
        const Self = @This();
        const Phase = enum { off, idle, sampling, streaming, faulted };
        pub const ServiceReason = enum {
            no_complete_frame,
            below_watermark,
            startup,
            settling,
            no_anchor,
            rejected_pair,
            overrun,
            pattern,
            realignment,
            cadence,
            timestamp_repair,
            chip_check_failed,
            fifo_status_io,
            timestamp_io,
            fifo_data_io,
            fifo_reset_io,
            event_source_io,
            interrupt_io,
            deferred_error,
            inactive,
            invalid_output,
            not_streaming,
            retained_loss,
            retained_events,
            dropped_event,
            operation_failed,
        };
        pub const ServiceReasons = std.enums.EnumArray(ServiceReason, u16);

        const rejection_frames = @max(decode_frames, 1 + max_held_frames);

        pub const Rejection = struct {
            reason: ServiceReason,
            before: FifoStatus,
            after: FifoStatus,
            raw: [@as(usize, rejection_frames) * frame_bytes]u8,
            words: usize,
            index: usize = 0,
            previous: ?u24 = null,
            lower: u32 = 0,
            upper: u32 = 0,
        };
        const Last = struct { tick: u24, host: u64 };
        const Anchor = struct {
            tick: u24,
            frames: u8 = 0,
            // A projection from an uncorroborated anchor cannot bound an endpoint.
            corroborated: bool,
        };
        const Cadence = struct {
            ticks: u64 = 0,
            intervals: u64 = 0,
        };

        sensor: LSM6DS3TR_C,
        clock: ClockDevice,
        int1: ?Digital_IO,
        scl_hz: u32,
        max_read_bytes: usize,
        phase: Phase = .off,
        deferred_error: ?IMU.Error = null,
        pending_loss: bool = false,
        event_revision: u32 = 0,
        irq: std.atomic.Value(bool) = .init(false),
        config: ?IMU.Config = null,
        event_config: IMU.EventConfig = .{},
        pending_events: ?IMU.EventConfig = null,
        applied: ?IMU.Applied = null,
        clock_sync: TimeSync = .{},
        /// Foreground diagnostics for the most recent lifecycle or service attempt.
        service_reasons: ServiceReasons = .initFill(0),
        rejection: ?Rejection = null,
        retained_frames: [max_held_frames][frame_bytes]u8 = undefined,
        retained_count: usize = 0,
        repaired_timestamps: u32 = 0,
        ready_frames: [max_held_frames]IMU.Frame = undefined,
        ready_count: usize = 0,
        burst_before: FifoStatus = undefined,
        burst_after: FifoStatus = undefined,
        burst_words: usize = 0,
        output: [@as(usize, decode_frames) * frame_bytes]u8 = undefined,
        slots: [8]?IMU.MotionEvent = @splat(null),
        dropped: u16 = 0,
        settle_until: u64 = 0,
        flush_polled: bool = false,
        settle_ticks: u32 = 0,
        skip_first: bool = false,
        overrun_pending: bool = false,
        gap: bool = false,
        unknown_loss: bool = false,
        last: ?Last = null,
        previous_tick: ?u24 = null,
        period_q8: ?u32 = null,
        anchor: ?Anchor = null,
        candidate: ?u24 = null,
        establish: ?u32 = null,
        misses: u8 = 0,
        failed_pairs: u8 = 0,
        /// Corroborated estimate updates since the period was set, saturating.
        settled: u8 = 0,
        /// The last published tick qualifies as a bounded loss-count endpoint.
        last_bounded: bool = false,
        /// Minimum observed FIFO headroom in words since start.
        min_fifo_headroom_words: u16 = fifo_words,
        run_cadence: Cadence = .{},
        longest_cadence: Cadence = .{},

        /// Borrow an already configured bus and monotonic clock. scl_hz and
        /// max_read_bytes describe the actual bus configuration and adapter.
        /// Supply the actual SCL rate and the maximum FIFO payload the adapter
        /// can read within its transaction deadline at that rate.
        pub fn create(sensor: LSM6DS3TR_C, clock: ClockDevice, int1: ?Digital_IO, scl_hz: u32, max_read_bytes: usize) Self {
            return .{ .sensor = sensor, .clock = clock, .int1 = int1, .scl_hz = scl_hz, .max_read_bytes = max_read_bytes };
        }

        pub fn imu(self: *Self) IMU {
            return IMU.bind(Self, self);
        }

        pub fn capabilities(self: *Self) IMU.Capabilities {
            return .{
                .accel_ranges_g = &accel_ranges,
                .gyro_ranges_dps = &gyro_ranges,
                .rates_mhz = &rates,
                .fifo_frames = fifo_frames,
                .max_batch_frames = batch_limit,
                .chip_timestamp = true,
                .interrupt = self.int1 != null,
                .events = @bitCast(@as(u8, 255)),
            };
        }

        fn now(self: *const Self) u64 {
            return self.clock.get_time_since_boot().to_us();
        }

        fn fault(self: *Self, err: IMU.Error) IMU.Error {
            if (self.retained_count != 0) {
                self.pending_loss = true;
                self.gap = self.last != null;
                self.retained_count = 0;
            }
            self.applied = null;
            self.phase = .faulted;
            return err;
        }

        /// Consume an error deferred by a partial result without doing any I/O.
        pub fn take_deferred_error(self: *Self) ?IMU.Error {
            const result = self.deferred_error;
            self.deferred_error = null;
            return result;
        }

        fn bus_fault(self: *Self, err: I2C_Device.InterfaceError) IMU.Error {
            return self.fault(if (err == error.Timeout) error.Timeout else error.BusError);
        }

        fn read(self: *Self, reg: u8, data: []u8) IMU.Error!void {
            self.sensor.bus.write_then_read(self.sensor.address, &.{reg}, data) catch |err| return self.bus_fault(err);
        }

        fn write(self: *Self, data: []const u8) IMU.Error!void {
            self.sensor.bus.write(self.sensor.address, data) catch |err| return self.bus_fault(err);
        }

        fn get_byte(self: *Self, reg: u8) IMU.Error!u8 {
            var bytes: [1]u8 = undefined;
            try self.read(reg, &bytes);
            return bytes[0];
        }

        fn check_id(self: *Self) IMU.Error!void {
            if (try self.get_byte(0x0f) != LSM6DS3TR_C.device_id) return self.fault(error.NotFound);
        }

        fn check_initialized_chip(self: *Self) IMU.Error!void {
            try self.check_id();
            // DS §9.15: BDU clears on reset. WHO_AM_I alone still
            // succeeds after a sensor brownout.
            if (try self.get_byte(0x12) & 0x44 != 0x44) return self.fault(error.Faulted);
        }

        pub fn init(self: *Self) IMU.Error!void {
            self.service_reasons = .initFill(0);
            errdefer self.record_reason(.operation_failed);
            if (self.take_deferred_error()) |err| return err;
            switch (self.phase) {
                .off, .faulted => {},
                else => return error.Busy,
            }
            try self.check_id();
            // DS §9.15 SW_RESET, then BDU and IF_INC.
            try self.write(&.{ 0x12, 0x01 });
            const deadline = self.now() +| 35_000;
            while (try self.get_byte(0x12) & 0x01 != 0) {
                if (self.now() >= deadline) return self.fault(error.Timeout);
                self.clock.sleep_us(100);
            }
            try self.write(&.{ 0x12, 0x44 });
            self.config = null;
            self.event_config = .{};
            self.pending_events = null;
            self.applied = null;
            self.phase = .idle;
        }

        pub fn deinit(self: *Self) void {
            if (self.phase != .off) {
                self.write(&.{ 0x0a, 0 }) catch |err| std.log.debug("IMU FIFO shutdown: {s}", .{@errorName(err)});
                self.power_down() catch |err| std.log.debug("IMU sensor shutdown: {s}", .{@errorName(err)});
            }
            self.retained_count = 0;
            self.ready_count = 0;
            self.phase = .off;
            self.applied = null;
            self.config = null;
        }

        fn require_idle(self: *Self) IMU.Error!void {
            if (self.take_deferred_error()) |err| return err;
            switch (self.phase) {
                .idle => {},
                .off => return error.NotInitialized,
                .faulted => return error.Faulted,
                else => return error.Busy,
            }
        }

        fn require_active(self: *Self) IMU.Error!void {
            if (self.take_deferred_error()) |err| return err;
            switch (self.phase) {
                .sampling, .streaming => {},
                .off => return error.NotInitialized,
                .faulted => return error.Faulted,
                .idle => return error.Busy,
            }
        }

        fn program_events(self: *Self, regs: Registers) IMU.Error!void {
            try self.write(&.{ 0x58, regs.tap, regs.tap_6d, regs.tap_duration, regs.wake_threshold, regs.wake_duration, regs.free_fall, regs.md1 });
        }

        pub fn configure(self: *Self, cfg: IMU.Config) IMU.Error!IMU.Applied {
            self.service_reasons = .initFill(0);
            errdefer self.record_reason(.operation_failed);
            try self.require_idle();
            if (cfg.mag_rate_mhz != null or cfg.bandwidth_mhz != null or cfg.batch_frames > batch_limit or (cfg.accel_range_g == null and cfg.gyro_range_dps == null))
                return error.InvalidConfig;
            const rate = for (rates) |rate| {
                if (rate >= cfg.rate_mhz) break rate;
            } else return error.InvalidConfig;
            const accel_index = if (cfg.accel_range_g) |g|
                std.mem.indexOfScalar(u16, &accel_ranges, g) orelse return error.InvalidConfig
            else
                0;
            const gyro_index = if (cfg.gyro_range_dps) |dps|
                std.mem.indexOfScalar(u16, &gyro_ranges, dps) orelse return error.InvalidConfig
            else
                0;
            var deadline: ?u32 = null;
            if (cfg.batch_frames != 0) {
                // Budget for adapters that can transfer only one frame per burst.
                const worst_rate = worst_rate_mhz(rate);
                _ = LSM6DS3TR_C.timestamp_pair_limit_us(self.scl_hz) orelse return error.InvalidConfig;
                const fixed_us = fixed_service_us(self.scl_hz);
                const burst_us = 2 * bus_us(status_bytes, self.scl_hz) + bus_us(3 + frame_bytes, self.scl_hz);
                const drain_us = burst_us * cfg.batch_frames;
                const batch_us = @as(u64, cfg.batch_frames) * 1_000_000_000 / worst_rate;
                if (fixed_us + drain_us > batch_us / 2 or fixed_us + drain_us + sync_margin_us > batch_us)
                    return error.InvalidConfig;
                const arrivals = (drain_us * worst_rate + 999_999_999) / 1_000_000_000 + 1;
                const free = @as(u64, fifo_frames - cfg.batch_frames) -| arrivals;
                deadline = @intCast((free * 1_000_000_000 / worst_rate) -| (fixed_us + sync_margin_us));
            }
            const events = self.pending_events orelse self.event_config;
            const regs = encode_events(events, cfg.accel_range_g, rate) catch |err| {
                self.pending_events = null;
                return err;
            };
            try self.check_initialized_chip();
            try self.write(&.{ 0x10, accel_fs[accel_index] << 2, gyro_fs[gyro_index] });
            try self.program_events(regs);
            const applied: IMU.Applied = .{
                .rate_mhz = rate,
                .accel_range_g = cfg.accel_range_g,
                .gyro_range_dps = cfg.gyro_range_dps,
                .batch_frames = cfg.batch_frames,
                .accel_ng_per_lsb = if (cfg.accel_range_g) |g| @as(u32, 30_500) * g else 0,
                .gyro_ndps_per_lsb = if (cfg.gyro_range_dps != null) gyro_scale[gyro_index] else 0,
                .service_deadline_us = deadline,
            };
            if (cfg.accel_range_g != null or !needs_event_range(events.enabled)) {
                self.event_config = events;
                self.pending_events = null;
            }
            self.config = cfg;
            self.applied = applied;
            self.clear_period();
            return applied;
        }

        pub fn configure_events(self: *Self, cfg: IMU.EventConfig) IMU.Error!void {
            self.service_reasons = .initFill(0);
            errdefer self.record_reason(.operation_failed);
            try self.require_idle();
            const range = if (self.applied) |applied| applied.accel_range_g else null;
            const rate = if (self.applied) |applied| applied.rate_mhz else null;
            const regs = try encode_events(cfg, range, rate);
            if ((range == null and needs_event_range(cfg.enabled)) or (rate == null and needs_event_rate(cfg))) {
                self.pending_events = cfg;
                return;
            }
            if (self.applied != null) {
                try self.check_initialized_chip();
                try self.program_events(regs);
            }
            self.event_config = cfg;
            self.pending_events = null;
        }

        fn odr(self: *const Self) u8 {
            // configure only accepts a rate in this table.
            return @intCast(std.mem.indexOfScalar(u32, &rates, self.applied.?.rate_mhz).? + 1);
        }

        pub fn start(self: *Self, options: IMU.Start) IMU.Error!void {
            self.service_reasons = .initFill(0);
            errdefer self.record_reason(.operation_failed);
            try self.require_idle();
            const requested = self.config orelse return error.NotConfigured;
            const applied = self.applied.?;
            const accel_on = applied.accel_range_g != null;
            const gyro_on = applied.gyro_range_dps != null;
            if (options.stream and (!accel_on or !gyro_on or requested.batch_frames == 0 or self.max_read_bytes < frame_bytes))
                return error.InvalidConfig;
            const events = self.event_config.enabled;
            if (!accel_on and (self.pending_events != null or @as(u8, @bitCast(events)) != 0))
                return error.InvalidConfig;
            const regs = try encode_events(self.event_config, applied.accel_range_g, applied.rate_mhz);
            const rate_code = self.odr();
            const accel = if (applied.accel_range_g) |g| (rate_code << 4) |
                (accel_fs[std.mem.indexOfScalar(u16, &accel_ranges, g).?] << 2) else 0;
            const gyro = if (applied.gyro_range_dps) |g| (rate_code << 4) |
                gyro_fs[std.mem.indexOfScalar(u16, &gyro_ranges, g).?] else 0;

            try self.check_initialized_chip();
            try self.program_events(regs);
            try self.write(&.{ 0x0d, regs.int1 | (if (options.stream) @as(u8, 0x08) else 0) });
            // DS §§9.4–9.8, AN5130 §8.8. DEC_FIFO_{GYRO,XL}=1,
            // DEC_DS4_FIFO=1, TIMER_PEDO_FIFO_EN and internally triggered sampling.
            if (options.stream) {
                const words = applied.batch_frames * frame_words;
                try self.write(&.{ 0x06, @truncate(words), 0x80 | @as(u8, @intCast(words >> 8)), 0x09, 0x08, 0 });
            }
            // Program embedded functions while both sensors are powered down.
            try self.write(&.{ 0x19, regs.embedded | (if (options.stream) @as(u8, 0x34) else 0) });
            try self.write(&.{ 0x10, accel, gyro });
            const on_at = self.now();
            // AN5130 §3.9 Tables 13–15. Include the turn-on interval and
            // nominal periods rounded up with the initial 10% rate allowance.
            const accel_discards = [_]u32{ 0, 0, 1, 1, 1, 1, 1, 2, 3, 13 };
            const gyro_discards = [_]u32{ 2, 3, 3, 3, 3, 3, 3, 135, 270, 540 };
            const index = rate_code - 1;
            const slow_period = slow_period_us(applied.rate_mhz);
            const settle = @max(
                if (accel_on) slow_period * accel_discards[index] else 0,
                if (gyro_on) 70_000 + slow_period * gyro_discards[index] else 0,
            );
            self.settle_until = on_at +| settle;
            self.flush_polled = !options.stream;
            if (options.stream) {
                try self.write(&.{ 0x42, 0xaa }); // AN5130 §6.5 reset.
                try self.write(&.{ 0x0a, (rate_code << 3) | 6 });
                self.retained_count = 0;
                self.ready_count = 0;
                self.repaired_timestamps = 0;
                self.clock_sync = .{};
                self.skip_first = true;
                self.overrun_pending = false;
                self.settle_ticks = @intCast((settle + TimeSync.tick_us - 1) / TimeSync.tick_us);
                self.last = null;
                self.previous_tick = null;
                self.gap = false;
                self.unknown_loss = false;
                self.min_fifo_headroom_words = fifo_words;
                self.run_cadence = .{};
                self.longest_cadence = .{};
            }
            self.clear_period();
            self.phase = if (options.stream) .streaming else .sampling;
        }

        fn power_down(self: *Self) IMU.Error!void {
            try self.write(&.{ 0x10, 0, 0 });
        }

        pub fn stop(self: *Self) IMU.Error!void {
            self.service_reasons = .initFill(0);
            errdefer self.record_reason(.operation_failed);
            if (self.phase == .idle) return;
            try self.require_active();
            try self.check_initialized_chip();
            if (self.phase == .streaming) try self.write(&.{ 0x0a, 0 });
            try self.read_events();
            try self.power_down();
            // AN5130 §3.9: ODR changes take effect after the current period.
            self.clock.sleep_us(slow_period_us(self.applied.?.rate_mhz));
            try self.read_events();
            try self.write(&.{ 0x19, 0 });
            self.retained_count = 0;
            self.ready_count = 0;
            self.phase = .idle;
        }

        pub fn pending(self: *const Self) bool {
            return self.irq.load(.acquire);
        }

        pub fn interrupt(self: *Self) void {
            self.irq.store(true, .release);
        }

        fn queue(self: *Self, slot: usize, event: IMU.MotionEvent) void {
            self.event_revision +%= 1;
            if (self.slots[slot] == null) {
                self.slots[slot] = event;
            } else {
                self.dropped +|= 1;
                self.record_reason(.dropped_event);
            }
        }

        fn read_events(self: *Self) IMU.Error!void {
            // DS §§9.24–9.26 and 9.72–9.73. Each source read acknowledges its latch.
            var motion: [3]u8 = undefined;
            try self.read(0x1b, &motion);
            const e = self.event_config.enabled;
            const wake, const tap, const face = motion;
            if (e.free_fall and wake & 0x20 != 0) self.queue(2, .free_fall);
            if (e.wake_up and wake & 0x08 != 0) self.queue(3, .{ .wake_up = .{ .axes = .{
                wake & 4 != 0, wake & 2 != 0, wake & 1 != 0,
            } } });
            if (tap & 0x40 != 0) {
                const axis: ?IMU.Axis = if (tap & 0x04 != 0) .x else if (tap & 0x02 != 0) .y else if (tap & 0x01 != 0) .z else null;
                if (axis) |a| {
                    if (e.single_tap and tap & 0x20 != 0) self.queue(0, .{ .tap = .{ .axis = a, .negative = tap & 8 != 0, .double = false } });
                    if (e.double_tap and tap & 0x10 != 0) self.queue(1, .{ .tap = .{ .axis = a, .negative = tap & 8 != 0, .double = true } });
                }
            }
            if (e.orientation and face & 0x40 != 0 and face & 0x3f != 0) {
                const bit: u3 = @intCast(@ctz(face & 0x3f));
                const faces = [_]IMU.Face{ .x_down, .x_up, .y_down, .y_up, .z_down, .z_up };
                self.queue(4, .{ .orientation = .{ .face = faces[bit] } });
            }
            // The first read cleared its sources. Queue them before any
            // failure reading the embedded sources can fault the device.
            var embedded: [2]u8 = undefined;
            try self.read(0x53, &embedded);
            if (e.tilt and embedded[0] & 0x20 != 0) self.queue(5, .tilt);
            if (e.step and embedded[0] & 0x10 != 0) self.queue(6, .step);
            if (e.significant_motion and embedded[0] & 0x40 != 0) self.queue(7, .significant_motion);
        }

        pub fn next_event(self: *Self) ?IMU.MotionEvent {
            for (&self.slots) |*slot| if (slot.*) |event| {
                slot.* = null;
                return event;
            };
            return null;
        }

        pub fn read_frame(self: *Self) IMU.Error!IMU.Frame {
            try self.require_active();
            if (self.phase == .streaming) return error.Busy;
            const applied = self.applied.?;
            const accel_on = applied.accel_range_g != null;
            const gyro_on = applied.gyro_range_dps != null;
            const needed = @as(u8, @intFromBool(accel_on)) | (@as(u8, @intFromBool(gyro_on)) << 1);
            try self.check_initialized_chip();
            if (self.now() < self.settle_until) return error.NotReady;
            var bytes: [12]u8 = undefined;
            // BDU may still hold output acquired before the settle deadline.
            if (self.flush_polled) {
                try self.read(0x22, &bytes);
                self.flush_polled = false;
                return error.NotReady;
            }
            if ((try self.get_byte(0x1e)) & needed != needed) return error.NotReady;
            try self.read(0x22, &bytes);
            return .{
                .timestamp_us = self.now(),
                .gyro = if (gyro_on) .{ decode_word(&bytes, 0), decode_word(&bytes, 1), decode_word(&bytes, 2) } else @splat(0),
                .accel = if (accel_on) .{ decode_word(&bytes, 3), decode_word(&bytes, 4), decode_word(&bytes, 5) } else @splat(0),
                .flags = .{ .accel = accel_on, .gyro = gyro_on, .gap_before = false },
            };
        }

        pub fn read_temperature(self: *Self) IMU.Error!i32 {
            try self.require_active();
            try self.check_initialized_chip();
            var bytes: [2]u8 = undefined;
            try self.read(0x20, &bytes);
            // DS §4.1 Table 3 and §§9.28–9.29: 256 LSB/°C, zero at 25 °C.
            return 25_000 + @divTrunc(@as(i32, decode_word(&bytes, 0)) * 1000, 256);
        }

        fn fifo_status(self: *Self) IMU.Error!FifoStatus {
            errdefer self.record_reason(.fifo_status_io);
            // DS §§9.53–9.56: 11-bit queue depth and 10-bit pattern.
            var status: [4]u8 = undefined;
            try self.read(0x3a, &status);
            // DS §9.54 and AN5130 §§8.1.7, 8.2.3: OVER_RUN signals
            // overwrite. DIFF_FIFO reads zero on overrun.
            const overrun = status[1] & 0x40 != 0;
            const words = @as(u16, status[0]) | (@as(u16, status[1] & 7) << 8);
            self.overrun_pending = self.overrun_pending or overrun;
            self.min_fifo_headroom_words = @min(self.min_fifo_headroom_words, if (overrun) 0 else fifo_words - words);
            return .{
                .words = words,
                .pattern = @as(u16, status[2]) | (@as(u16, status[3] & 3) << 8),
                .overrun = overrun,
                .empty = status[1] & 0x10 != 0,
            };
        }

        fn chip_time(self: *Self) IMU.Error!u24 {
            var bytes: [3]u8 = undefined;
            try self.read(0x40, &bytes);
            return std.mem.readInt(u24, &bytes, .little);
        }

        fn timestamp_pair(self: *Self) IMU.Error!?TimeSync.Pair {
            errdefer self.record_reason(.timestamp_io);
            const limit = LSM6DS3TR_C.timestamp_pair_limit_us(self.scl_hz).?; // Stream admission checked it.
            const t0 = self.now();
            const a = try self.chip_time();
            const t1 = self.now();
            const b = try self.chip_time();
            const pair = TimeSync.validate(a, b, t0, t1, self.now(), limit);
            if (pair == null) {
                self.clock_sync.rejected_pairs +|= 1;
                self.record_reason(.rejected_pair);
            }
            return pair;
        }

        fn record_reason(self: *Self, reason: ServiceReason) void {
            self.service_reasons.getPtr(reason).* +|= 1;
        }

        fn reset_fifo(self: *Self, result: *IMU.Serviced, reason: ServiceReason) IMU.Error!void {
            if (self.rejection == null and (reason == .pattern or reason == .overrun) and self.burst_words != 0) {
                self.rejection = .{ .reason = reason, .before = self.burst_before, .after = self.burst_after, .raw = undefined, .words = self.burst_words };
                const bytes = self.burst_words * 2;
                @memcpy(self.rejection.?.raw[0..bytes], self.output[0..bytes]);
            }
            self.record_reason(reason);
            self.mark_loss(result);
            self.previous_tick = null;
            self.clear_prediction();
            self.retained_count = 0;
            errdefer self.record_reason(.fifo_reset_io);
            try self.write(&.{ 0x0a, 0 });
            try self.write(&.{ 0x0a, (self.odr() << 3) | 6 });
            self.skip_first = true;
            self.overrun_pending = false;
        }

        fn mark_loss(self: *Self, result: *IMU.Serviced) void {
            self.gap = self.last != null;
            self.pending_loss = true;
            result.lost_since_last = true;
        }

        fn clear_prediction(self: *Self) void {
            self.anchor = null;
            self.candidate = null;
            self.establish = null;
            self.misses = 0;
            self.failed_pairs = 0;
            self.run_cadence = .{};
        }

        fn clear_period(self: *Self) void {
            self.period_q8 = null;
            self.settled = 0;
            self.clear_prediction();
        }

        fn anchor_at(self: *Self, tick: u24, corroborated: bool) void {
            self.anchor = .{ .tick = tick, .corroborated = corroborated };
            self.candidate = null;
            self.establish = null;
            self.misses = 0;
            self.failed_pairs = 0;
        }

        fn add_cadence(self: *Self, intervals: u8, ticks: u32) void {
            self.run_cadence.intervals += intervals;
            self.run_cadence.ticks += ticks;
            if (self.run_cadence.intervals > self.longest_cadence.intervals)
                self.longest_cadence = self.run_cadence;
        }

        fn advance_without_corroboration(self: *Self, tick: u24) void {
            if (self.anchor.?.frames >= 3) {
                self.anchor_at(tick, false);
                self.run_cadence = .{};
            } else {
                self.anchor.?.frames += 1;
            }
        }

        fn accept_window_tick(self: *Self, tick: u24, step: ?u32, period: ?u32, bounded: bool) void {
            if (self.anchor != null) {
                self.anchor.?.frames += 1;
                self.misses += 1;
                self.run_cadence = .{};
                if (self.misses == 2) self.clear_period();
            } else if (period) |p| {
                if (self.candidate) |candidate| {
                    const predicted = project_tick(candidate, 1, self.period_q8.?);
                    const tolerance = period_tolerance(p);
                    if (@abs(tick_delta(tick, predicted)) <= (if (near_carry(predicted, tolerance)) 1 else tolerance)) {
                        self.anchor_at(tick, bounded and self.last_bounded);
                        self.add_cadence(1, tick -% candidate);
                        return;
                    }
                    self.failed_pairs += 1;
                    if (self.failed_pairs == 4) {
                        self.clear_period();
                        return;
                    }
                }
                self.candidate = tick;
            } else if (step) |s2| {
                if (self.establish) |s1| {
                    if (@abs(@as(i32, @intCast(s1)) - @as(i32, @intCast(s2))) <= 2) {
                        self.period_q8 = (s1 + s2) * 128;
                        self.settled = 0;
                        self.anchor_at(tick, bounded and self.last_bounded);
                        self.add_cadence(2, s1 + s2);
                        return;
                    }
                }
                self.establish = s2;
            }
        }

        /// Whether ticks for a frame with no previous tick and its two followers fit the model,
        /// with `intervals` sample periods between the frame and its first follower. The
        /// followers' step must pass the ordinary window (`low`, `high`) and, with an estimate,
        /// lie within `t` of it. The step `q` is the estimate, otherwise the followers' step.
        fn reading_fits(n0: u24, n1: u24, n2: u24, intervals: u32, estimate: ?u32, low: u32, high: u32, reference_error: u32) bool {
            const following: i64 = tick_delta(n2, n1);
            if (following < low or following > high) return false;
            const q: u32 = if (estimate) |p| step: {
                if (@abs(following - p) > period_tolerance(p)) return false;
                break :step p;
            } else @intCast(following);
            const span: i64 = tick_delta(n1, n0);
            return @abs(span - @as(i64, intervals) * q) <= period_tolerance(q) + intervals * reference_error;
        }

        /// Bound the follower steps across both carry candidates for each fitting tear reading.
        fn torn_follower_steps(n0: u24, n1: u24, n2: u24, n3: ?u24, estimate: ?u32, low: u32, high: u32, reference_error: u32) FollowerSteps {
            var steps: FollowerSteps = .{};
            for ([_]u24{ 0xff, 0x100 }) |offset| {
                // With a third follower held, every step outside the reading's anomaly fits too.
                const c1 = (n1 & 0xffff00) +% offset;
                if (reading_fits(n0, c1, n2, 1, estimate, low, high, reference_error) and
                    (n3 == null or reading_fits(c1, n2, n3.?, 1, estimate, low, high, reference_error)))
                    steps.include(c1, n2, n3);
                const c2 = (n2 & 0xffff00) +% offset;
                if (reading_fits(n0, n1, c2, 1, estimate, low, high, reference_error) and
                    (n3 == null or reading_fits(n1, c2, n3.?, 1, estimate, low, high, reference_error)))
                    steps.include(n1, c2, n3);
            }
            return steps;
        }

        /// Whether whole frames can be missing before the first follower.
        fn missing_first_reading(n0: u24, n1: u24, n2: u24, n3: ?u24, estimate: ?u32, low: u32, high: u32, reference_error: u32) bool {
            const following: u32 = n2 -% n1;
            const q = estimate orelse following;
            const span = tick_delta(n1, n0);
            if (q == 0 or span <= 0) return false;
            // The misfit |span - k q| - k r has its minimum at one of the two whole
            // numbers of steps nearest the span, because r < q.
            const k: u32 = @as(u32, @intCast(span)) / q;
            if (n3 != null and !reading_fits(n1, n2, n3.?, 1, estimate, low, high, reference_error)) return false;
            for ([_]u32{ k, k + 1 }) |intervals| {
                if (intervals >= 2 and reading_fits(n0, n1, n2, intervals, estimate, low, high, reference_error)) return true;
            }
            return false;
        }

        fn carry_candidate(tick: u24, predicted: u24, tolerance: u32) ?u24 {
            const before = (tick & 0xffff00) +% 0xff;
            const after = before +% 1;
            const before_error = @abs(tick_delta(before, predicted));
            const after_error = @abs(tick_delta(after, predicted));
            if (@min(before_error, after_error) > tolerance) return null;
            return if (before_error < after_error) before else after;
        }

        fn read_fifo(self: *Self, snapshot: FifoStatus, words: usize, result: *IMU.Serviced) IMU.Error!bool {
            // A failed transfer or follow-up validation may have consumed FIFO words.
            errdefer self.mark_loss(result);
            self.read(0x3e, self.output[0 .. words * 2]) catch |err| {
                self.record_reason(.fifo_data_io);
                return err;
            };
            const end_status = try self.fifo_status();
            self.burst_before = snapshot;
            self.burst_after = end_status;
            self.burst_words = words;
            if (end_status.overrun) {
                try self.reset_fifo(result, .overrun);
                return false;
            }
            // The count can grow after the burst frees slots. OVER_RUN,
            // pattern and frame cadence drive integrity checks.
            // FIFO_PATTERN identifies the next unread word (DS §§9.55–9.56).
            // An empty FIFO has no such word.
            if (!end_status.empty and end_status.pattern != (snapshot.pattern + words) % frame_words) {
                try self.reset_fifo(result, .pattern);
                return false;
            }
            return true;
        }

        fn loss_count(self: *const Self, tick: u24, host: u64, following: FollowerSteps) ?u32 {
            const last = self.last orelse return null;
            const cadence = self.longest_cadence;
            if (self.unknown_loss or cadence.intervals == 0 or following.max == 0) return null;
            const elapsed = TimeSync.unwrap(last.tick, tick, host -| last.host) orelse return null;
            if (elapsed < 0) return null;
            const gap_ticks: u64 = @intCast(elapsed);
            // A count needs a current, settled estimate.
            const q8 = self.period_q8 orelse return null;
            if (self.settled < settle_updates) return null;
            // Period band in 1/256 tick: the run mean and the current estimate, widened by
            // the period allowance max(1 tick, P / 385) and the run's quantization (2/k).
            const k = cadence.intervals;
            const run_q8: u128 = (@as(u128, cadence.ticks) * 256 + k / 2) / k;
            const margin: u128 = @max(256, q8 / 385) + (512 + k - 1) / k;
            const lo_q8: u128 = @min(run_q8, q8) -| margin;
            const hi_q8: u128 = @max(run_q8, q8) + margin;
            if (lo_q8 == 0) return null;
            if (@as(u64, following.min) * 256 < lo_q8 or @as(u64, following.max) * 256 > hi_q8) return null;
            // Endpoint allowance: t at each end, t at the band's low end.
            const ends: u128 = 2 * @as(u128, period_tolerance(@intCast(lo_q8 / 256)));
            const g: u128 = gap_ticks;
            if (g <= ends) return null;
            const fewest = ((g - ends) * 256 + hi_q8 - 1) / hi_q8;
            const most = ((g + ends) * 256) / lo_q8;
            if (fewest != most or fewest == 0) return null;
            return @intCast(fewest - 1);
        }

        fn retain(self: *Self, frames: []const [frame_bytes]u8) void {
            std.debug.assert(frames.len <= self.retained_frames.len);
            @memcpy(self.retained_frames[0..frames.len], frames);
            self.retained_count = frames.len;
        }

        fn record_cadence_rejection(self: *Self, candidates: []const [frame_bytes]u8, cursor: usize, lower: u32, upper: u32) void {
            if (self.rejection != null) return;
            // Keep the decision's raw frames in order. If they exceed the record,
            // start it at the failing frame so its lookahead fits.
            const first = if (candidates.len > rejection_frames) cursor else 0;
            const end = @min(candidates.len, first + rejection_frames);
            const bytes = std.mem.sliceAsBytes(candidates[first..end]);
            self.rejection = .{
                .reason = .cadence,
                .before = self.burst_before,
                .after = self.burst_after,
                .raw = undefined,
                .words = bytes.len / 2,
                .index = cursor - first,
                .previous = self.previous_tick,
                .lower = lower,
                .upper = upper,
            };
            @memcpy(self.rejection.?.raw[0..bytes.len], bytes);
        }

        fn publish(self: *Self, out: []IMU.Frame, frames: usize, sync: *TimeSync, result: *IMU.Serviced) IMU.Error!bool {
            var candidates: [@as(usize, decode_frames) + max_held_frames][frame_bytes]u8 = undefined;
            const held = self.retained_count;
            @memcpy(candidates[0..held], self.retained_frames[0..held]);
            for (0..frames) |i| candidates[held + i] = self.output[i * frame_bytes ..][0..frame_bytes].*;
            self.retained_count = 0;
            const count = frames + held;
            var cursor: usize = 0;
            frames: while (cursor < count) : (cursor += 1) {
                const raw = &candidates[cursor];
                const data = decode_frame(raw);
                var tick = data.tick;
                const skip = self.skip_first;
                self.skip_first = false;
                if (skip or tick < self.settle_ticks) {
                    self.record_reason(if (skip) .startup else .settling);
                    continue;
                }
                const period = if (self.period_q8) |q8| (q8 + 128) / 256 else null;
                var bounded = false;
                var post_gap_steps: FollowerSteps = .{};
                classify: {
                    if (self.anchor) |anchor| {
                        const q8 = self.period_q8.?;
                        const p = period.?;
                        const tolerance = period_tolerance(p);
                        const intervals = anchor.frames + 1;
                        const predicted = project_tick(anchor.tick, intervals, q8);
                        const deviation = @abs(tick_delta(tick, predicted));
                        if (deviation <= tolerance) {
                            if (deviation <= 1 or !near_carry(predicted, tolerance)) {
                                const span = tick_delta(tick, anchor.tick);
                                const step_q8 = @divTrunc(@as(i64, span) * 256, intervals);
                                self.period_q8 = @intCast(@as(i64, q8) + @divTrunc(step_q8 - q8, 16));
                                if (self.settled < settle_updates) self.settled += 1;
                                self.add_cadence(intervals, @intCast(span));
                                // A1 restores the reference for subsequent frames.
                                bounded = anchor.corroborated;
                                self.anchor_at(tick, true);
                            } else {
                                self.advance_without_corroboration(tick);
                            }
                            break :classify;
                        }
                        if (carry_candidate(tick, predicted, tolerance)) |corrected| {
                            for (1..3) |offset| {
                                if (cursor + offset == count) {
                                    self.retain(candidates[cursor..count]);
                                    return true;
                                }
                                const following = decode_frame(&candidates[cursor + offset]).tick;
                                const projected = project_tick(anchor.tick, intervals + @as(u8, @intCast(offset)), q8);
                                if (@abs(tick_delta(following, projected)) > tolerance) {
                                    self.record_cadence_rejection(candidates[0..count], cursor, p / 2, 3 * p / 2);
                                    try self.reset_fifo(result, .cadence);
                                    return false;
                                }
                            }
                            tick = corrected;
                            bounded = anchor.corroborated and anchor.frames < 3;
                            self.advance_without_corroboration(tick);
                            self.repaired_timestamps +|= 1;
                            self.record_reason(.timestamp_repair);
                            break :classify;
                        }
                    }

                    if (self.anchor == null) pre: {
                        // Before an anchor, neighbouring frames give the reference.
                        const known_step = period orelse self.establish;
                        if (self.previous_tick) |previous| if (known_step) |step| {
                            // A forward reference from the previous tick accepts the stored tick at once.
                            const forward = previous +% @as(u24, @intCast(step));
                            const tolerance = period_tolerance(step);
                            const deviation = @abs(tick_delta(tick, forward));
                            if (deviation <= tolerance) {
                                bounded = self.last_bounded and (deviation <= 1 or !near_carry(forward, tolerance));
                                break :pre;
                            }
                        };
                        const need: usize = if (known_step != null and self.previous_tick != null) 1 else 2;
                        if (cursor + need >= count) {
                            self.retain(candidates[cursor..count]);
                            return true;
                        }
                        const n1 = decode_frame(&candidates[cursor + 1]).tick;
                        const rate = self.applied.?.rate_mhz;
                        const low_bound = if (period) |p| p / 2 else (40_000_000 / worst_rate_mhz(rate) + 1) / 2;
                        const high_bound = 3 * (period orelse slow_period_ticks(rate)) / 2;
                        var q: u32 = known_step orelse 0;
                        const n2 = if (need == 2) decode_frame(&candidates[cursor + 2]).tick else 0;
                        if (need == 2) {
                            const following_step: u32 = n2 -% n1;
                            if (following_step < low_bound or following_step > high_bound) {
                                bounded = self.previous_tick == null and (period == null or self.settled >= settle_updates);
                                break :pre;
                            }
                            if (period) |p| {
                                if (@abs(@as(i64, following_step) - p) > period_tolerance(p)) {
                                    bounded = self.previous_tick == null and (period == null or self.settled >= settle_updates);
                                    break :pre;
                                }
                            } else q = following_step;
                        }
                        const tol = period_tolerance(q);
                        const previous = self.previous_tick orelse {
                            // XIAO nRF52840 Sense captures at 416 Hz showed step deviations
                            // up to five ticks. Both sides of the comparison can carry them.
                            const jitter = 5;
                            const reference_error = jitter + if (period) |p| estimate: {
                                // Use the loss-count period allowance, including rounding,
                                // and cover the full establishment error until settled.
                                const drift = (p + 384) / 385;
                                const estimate_error = if (self.settled < settle_updates) @max(jitter, drift) else drift;
                                break :estimate estimate_error + 1;
                            } else jitter;
                            const backward = n1 -% @as(u24, @intCast(q));
                            const window = tol + reference_error;
                            // Readings: all clean, this frame torn, a follower torn, or whole
                            // frames missing before the first follower. Act only on what every
                            // fitting reading says about this frame.
                            const clean = @abs(tick_delta(tick, backward)) <= window;
                            var torn = carry_candidate(tick, backward, window);
                            var n3: ?u24 = null;
                            var follower_steps = if (!clean or self.gap)
                                torn_follower_steps(tick, n1, n2, n3, period, low_bound, high_bound, reference_error)
                            else
                                FollowerSteps{};
                            var missing = !clean and (follower_steps.max == 0 or self.gap) and
                                missing_first_reading(tick, n1, n2, n3, period, low_bound, high_bound, reference_error);
                            var clean_reading = clean or follower_steps.max != 0 or missing;
                            if (torn != null and !clean and clean_reading) {
                                // Ambiguous: a third follower can rule out one of the readings.
                                if (cursor + max_held_frames >= count) {
                                    self.retain(candidates[cursor..count]);
                                    return true;
                                }
                                n3 = decode_frame(&candidates[cursor + max_held_frames]).tick;
                                const steady = reading_fits(n1, n2, n3.?, 1, period, low_bound, high_bound, reference_error);
                                if (!steady) torn = null;
                                follower_steps = torn_follower_steps(tick, n1, n2, n3, period, low_bound, high_bound, reference_error);
                                missing = (follower_steps.max == 0 or self.gap) and
                                    missing_first_reading(tick, n1, n2, n3, period, low_bound, high_bound, reference_error);
                                clean_reading = follower_steps.max != 0 or missing;
                            }
                            if (clean or (torn == null and clean_reading)) {
                                // With no torn reading the stored tick is the true tick.
                                bounded = torn == null;
                                // All-clean and whole-frame-gap readings use the stored followers.
                                if (clean or missing) follower_steps.include(n1, n2, n3);
                                post_gap_steps = follower_steps;
                                break :pre;
                            }
                            if (torn) |corrected| if (!clean_reading) {
                                tick = corrected;
                                bounded = true;
                                post_gap_steps.include(n1, n2, n3);
                                self.repaired_timestamps +|= 1;
                                self.record_reason(.timestamp_repair);
                                break :pre;
                            };
                            self.record_cadence_rejection(candidates[0..count], cursor, low_bound, high_bound);
                            self.mark_loss(result);
                            self.unknown_loss = true;
                            self.record_reason(.cadence);
                            continue :frames;
                        };

                        // The span from the previous tick to the next frame does not depend on this frame.
                        const span: u32 = n1 -% previous;
                        if (@abs(@as(i64, span) - 2 * @as(i64, q)) > q / 4) break :pre;
                        const midpoint = previous +% @as(u24, @intCast(span / 2));
                        const deviation = @abs(tick_delta(tick, midpoint));
                        if (deviation <= tol) {
                            bounded = self.last_bounded and (deviation <= 1 or !near_carry(midpoint, tol));
                            break :pre;
                        }
                        const corrected = carry_candidate(tick, midpoint, tol) orelse break :pre;
                        tick = corrected;
                        bounded = self.last_bounded;
                        self.repaired_timestamps +|= 1;
                        self.record_reason(.timestamp_repair);
                    }
                    const step = if (self.previous_tick) |previous| @as(u32, tick -% previous) else null;
                    if (step) |delta| {
                        const rate = self.applied.?.rate_mhz;
                        const lower = if (period) |p| p / 2 else (40_000_000 / worst_rate_mhz(rate) + 1) / 2;
                        const upper = 3 * (period orelse slow_period_ticks(rate)) / 2;
                        if (delta < lower or delta > upper) {
                            self.record_cadence_rejection(candidates[0..count], cursor, lower, upper);
                            try self.reset_fifo(result, .cadence);
                            return false;
                        }
                    }
                    self.accept_window_tick(tick, step, period, bounded);
                }
                self.previous_tick = tick;
                self.settle_ticks = 0;
                var host = sync.host_time(tick).?; // A usable anchor gates the drain.
                if (self.last) |last| {
                    if (!self.gap) {
                        // Advance at the estimated rate and slew toward the anchor.
                        const step: u32 = tick -% last.tick;
                        const interval: u64 = @intCast(@divTrunc(@as(i64, step) * sync.rate, 1 << 16));
                        const predicted = last.host +| interval;
                        const slew = interval / 8;
                        host = std.math.clamp(host, predicted -| slew, predicted +| slew);
                    }
                    host = @max(host, last.host);
                }
                host = @min(host, self.now());
                if (self.pending_loss and (self.gap or self.last == null)) {
                    const loss = if (bounded and self.last_bounded)
                        self.loss_count(tick, host, post_gap_steps)
                    else
                        null;
                    result.lost_frames = if (result.lost_frames != null and loss != null)
                        result.lost_frames.? +| loss.?
                    else
                        null;
                }
                const frame: IMU.Frame = .{
                    .timestamp_us = host,
                    .accel = data.accel,
                    .gyro = data.gyro,
                    .flags = .{ .accel = true, .gyro = true, .gap_before = self.gap },
                };
                if (result.frames < out.len) {
                    out[result.frames] = frame;
                    result.frames += 1;
                } else {
                    std.debug.assert(self.ready_count < self.ready_frames.len);
                    self.ready_frames[self.ready_count] = frame;
                    self.ready_count += 1;
                    result.more = true;
                }
                self.last = .{ .tick = tick, .host = host };
                self.last_bounded = bounded;
                sync.rejected_pairs = self.clock_sync.rejected_pairs;
                self.clock_sync = sync.*;
                self.gap = false;
                self.unknown_loss = false;
            }
            return true;
        }

        fn drain(self: *Self, out: []IMU.Frame, initial: FifoStatus, result: *IMU.Serviced) IMU.Error!void {
            // Adopt an anchor only when a validated frame is published.
            var sync = self.clock_sync;
            for (0..sync_attempts) |_| {
                if (try self.timestamp_pair()) |pair| {
                    _ = sync.observe(pair);
                    break;
                }
            }
            if (!sync.usable(self.now())) {
                self.record_reason(.no_anchor);
                result.more = true;
                return;
            }

            // Limit each call to one batch of work, even when samples are discarded.
            const budget = @min(initial.words / frame_words, self.applied.?.batch_frames);
            var consumed: usize = 0;
            while (consumed < budget and result.frames < out.len) {
                self.burst_words = 0;
                const snapshot = try self.fifo_status();
                if (snapshot.overrun or snapshot.pattern >= frame_words) {
                    try self.reset_fifo(result, if (snapshot.overrun) .overrun else .pattern);
                    return;
                }
                if (snapshot.pattern != 0) {
                    self.record_reason(.realignment);
                    const words = frame_words - snapshot.pattern;
                    if (snapshot.words < words) return;
                    if (!try self.read_fifo(snapshot, words, result)) return;
                    self.mark_loss(result);
                    self.retained_count = 0;
                    self.previous_tick = null;
                    self.clear_prediction();
                    // Realignment consumes one burst from the service budget.
                    consumed += 1;
                    continue;
                }

                const frames = @min(snapshot.words / frame_words, budget - consumed, self.max_read_bytes / frame_bytes, @max(1, (out.len - result.frames) -| self.retained_count));
                if (frames == 0) {
                    self.record_reason(.no_complete_frame);
                    return;
                }
                if (!try self.read_fifo(snapshot, frames * frame_words, result)) return;
                if (!try self.publish(out, frames, &sync, result)) return;
                consumed += frames;
            }
        }

        pub fn service(self: *Self, out: []IMU.Frame) IMU.Error!IMU.Serviced {
            self.burst_words = 0;
            self.service_reasons = .initFill(0);
            // Validated output owns its timestamps and needs neither a fresh
            // anchor nor another hardware frame. Deliver it before errors or I/O.
            if (self.ready_count != 0) {
                if (out.len == 0 or (self.phase == .streaming and out.len < self.applied.?.batch_frames))
                    return error.InvalidConfig;
                const count = @min(out.len, self.ready_count);
                @memcpy(out[0..count], self.ready_frames[0..count]);
                const remaining = self.ready_count - count;
                std.mem.copyForwards(IMU.Frame, self.ready_frames[0..remaining], self.ready_frames[count..self.ready_count]);
                self.ready_count = remaining;
                // One further service reconciles FIFO status and retained reports.
                return .{ .frames = count, .lost_frames = 0, .dropped_events = 0, .more = true, .drained = false, .lost_since_last = false };
            }
            if (self.take_deferred_error()) |err| {
                self.record_reason(.deferred_error);
                return err;
            }
            const inactive = self.phase == .off or self.phase == .faulted;
            if (inactive and !self.pending_loss and self.dropped == 0) {
                self.record_reason(.inactive);
                return if (self.phase == .off) error.NotInitialized else error.Faulted;
            }
            const streaming = self.phase == .streaming;
            if (streaming and out.len < self.applied.?.batch_frames) {
                self.record_reason(.invalid_output);
                return error.InvalidConfig;
            }
            if (!streaming) self.record_reason(.not_streaming);
            if (self.pending_loss) self.record_reason(.retained_loss);
            if (self.dropped != 0) self.record_reason(.retained_events);
            const edge = self.irq.swap(false, .acq_rel);
            var result: IMU.Serviced = .{
                .frames = 0,
                .lost_frames = 0,
                .dropped_events = 0,
                .more = false,
                .drained = !inactive,
                .lost_since_last = false,
            };
            if (!inactive and self.phase != .idle) {
                const revision = self.event_revision;
                self.service_active(out, streaming, edge, &result) catch |err| {
                    if (result.frames == 0 and !result.lost_since_last and !self.pending_loss and
                        self.dropped == 0 and self.event_revision == revision)
                        return err;
                    self.deferred_error = err;
                    self.record_reason(.deferred_error);
                    result.more = true;
                    result.drained = false;
                };
            }
            result.lost_since_last = self.pending_loss;
            if (result.lost_since_last and (self.gap or result.frames == 0)) {
                result.lost_frames = null;
                // A later frame still carries gap_before. Its timestamp
                // cannot turn a previously reported loss into a new count.
                if (self.gap) self.unknown_loss = true;
            }
            result.dropped_events = self.dropped;
            self.pending_loss = false;
            self.dropped = 0;
            return result;
        }

        fn service_active(self: *Self, out: []IMU.Frame, streaming: bool, edge: bool, result: *IMU.Serviced) IMU.Error!void {
            self.check_initialized_chip() catch |err| {
                self.record_reason(.chip_check_failed);
                return err;
            };
            if (streaming) {
                const status = try self.fifo_status();
                if (self.overrun_pending) {
                    try self.reset_fifo(result, .overrun);
                } else if (status.words < frame_words) {
                    self.record_reason(.no_complete_frame);
                } else if (edge and status.words < self.applied.?.batch_frames * frame_words) {
                    self.record_reason(.below_watermark);
                } else {
                    try self.drain(out, status, result);
                }
            }
            self.read_events() catch |err| {
                self.record_reason(.event_source_io);
                return err;
            };
            if (streaming) {
                const status = try self.fifo_status();
                if (status.overrun) {
                    self.record_reason(.overrun);
                    self.mark_loss(result);
                }
                result.drained = !result.more and !self.overrun_pending and status.words < frame_words and self.retained_count == 0;
                result.more = result.more or self.overrun_pending or status.words >= self.applied.?.batch_frames * frame_words;
            }
            if (self.int1) |pin| {
                const level = pin.read() catch {
                    self.record_reason(.interrupt_io);
                    return self.fault(error.BusError);
                };
                result.more = result.more or level == .high;
            }
        }
    };
}

test "LSM6DS3TR-C refuses streaming with one sensor off" {
    var bus = I2C_Device.TestDevice.init(&.{ &.{0x6a}, &.{0}, &.{0x6a}, &.{0x44}, &.{0x6a}, &.{0x44} }, true);
    defer bus.deinit();
    var clock = ClockDevice.TestDevice.init();
    var dev = LSM6DS3TR_C.Stream(8).create(.{
        .bus = bus.i2c_device(),
        .address = @fromBackingInt(0x6a),
    }, clock.clock_device(), null, 400_000, 144);
    const imu = dev.imu();
    try imu.init();
    for ([_]bool{ false, true }) |accel_only| {
        _ = try imu.configure(.{
            .rate_mhz = 104_000,
            .accel_range_g = if (accel_only) 2 else null,
            .gyro_range_dps = if (accel_only) null else 250,
            .batch_frames = 8,
        });
        try std.testing.expectError(error.InvalidConfig, imu.start(.{ .stream = true }));
    }
}

test "LSM6DS3TR-C configuration encoding and rejection leave applied state intact" {
    var bus = I2C_Device.TestDevice.init(&.{ &.{0x6a}, &.{0}, &.{0x6a}, &.{0x44}, &.{0x6a}, &.{0x44} }, true);
    defer bus.deinit();
    var clock = ClockDevice.TestDevice.init();
    var dev = LSM6DS3TR_C.Stream(8).create(.{
        .bus = bus.i2c_device(),
        .address = @fromBackingInt(0x6a),
    }, clock.clock_device(), null, 400_000, 144);
    const imu = dev.imu();
    try std.testing.expectError(error.NotInitialized, imu.configure_events(.{}));
    try imu.init();
    try std.testing.expectError(error.NotConfigured, imu.start(.{ .stream = false }));
    try std.testing.expectError(error.InvalidConfig, imu.configure_events(.{ .enabled = .{ .single_tap = true, .double_tap = true } }));
    try imu.configure_events(.{
        .enabled = .{ .single_tap = true, .free_fall = true, .wake_up = true, .orientation = true },
        .tap_threshold_mg = 500,
        .tap_shock_ms = 50,
        .tap_quiet_ms = 20,
        .wake_up_threshold_mg = 125,
        .wake_up_ms = 10,
        .free_fall_threshold_mg = 250,
        .free_fall_ms = 30,
        .orientation_threshold_deg = 60,
        .double_tap_gap_ms = 65_535,
    });
    const cfg: IMU.Config = .{ .rate_mhz = 100_000, .accel_range_g = 2, .gyro_range_dps = 125, .batch_frames = 8 };
    const applied = try imu.configure(cfg);
    try std.testing.expectEqual(@as(u32, 104_000), applied.rate_mhz);
    try std.testing.expectEqual(@as(u32, 61_000), applied.accel_ng_per_lsb);
    try std.testing.expectEqual(@as(u32, 4_375_000), applied.gyro_ndps_per_lsb);
    try std.testing.expect(applied.service_deadline_us.? > 1_000_000);

    var invalid = cfg;
    invalid.mag_rate_mhz = 10_000;
    try std.testing.expectError(error.InvalidConfig, imu.configure(invalid));
    invalid = cfg;
    invalid.bandwidth_mhz = 10_000;
    try std.testing.expectError(error.InvalidConfig, imu.configure(invalid));
    invalid = cfg;
    invalid.batch_frames = 9;
    try std.testing.expectError(error.InvalidConfig, imu.configure(invalid));
    invalid = cfg;
    invalid.gyro_range_dps = 42;
    try std.testing.expectError(error.InvalidConfig, imu.configure(invalid));
    invalid = cfg;
    invalid.rate_mhz = 6_666_001;
    try std.testing.expectError(error.InvalidConfig, imu.configure(invalid));
    invalid.rate_mhz = 833_000;
    try std.testing.expectError(error.InvalidConfig, imu.configure(invalid));
    invalid.rate_mhz = 416_000;
    invalid.batch_frames = 0;
    // The requested wake duration no longer fits.
    try std.testing.expectError(error.InvalidConfig, imu.configure(invalid));
    try std.testing.expectEqualDeep(applied, dev.applied.?);
    try bus.expect_sent(&.{
        &.{0x0f}, &.{ 0x12, 1 }, &.{0x12},         &.{ 0x12, 0x44 },
        &.{0x0f}, &.{0x12},      &.{ 0x10, 0, 2 }, &.{ 0x58, 0x8f, 0x48, 0x05, 4, 0x50, 0x22, 0x7c },
    });

    dev.max_read_bytes = 17;
    try std.testing.expectError(error.InvalidConfig, imu.start(.{ .stream = true }));
    dev.max_read_bytes = 18;
    try imu.start(.{ .stream = true });
    try std.testing.expectError(error.Busy, imu.read_frame());
    try std.testing.expectError(error.InvalidConfig, imu.service(&.{}));
}

const FifoTestBus = struct {
    // AN5130 §§6.5 and 8.8. At 104 Hz, each sample advances the FIFO's
    // timestamp by 384 or 385 ticks while the live counter runs independently.
    const TimedFifo = struct {
        rate_mhz: u32 = 104_000,
        scl_hz: u32 = 400_000,
        counter_epoch_us: u64 = 0,
        fifo_epoch_us: ?u64 = null,
        consumed: u64 = 0,

        fn sample_us(index: u64) u64 {
            return sample_at_rate_us(index, 104_000);
        }

        fn sample_at_rate_us(index: u64, rate_mhz: u32) u64 {
            return (index * 1_000_000_000 + rate_mhz - 1) / rate_mhz;
        }
    };

    clock: ClockDevice.TestDevice = .init(),
    timed: ?TimedFifo = null,
    words: u16 = 0,
    pattern: u16 = 0,
    ticks: u24 = 300,
    after_fifo_delay_us: u64 = 0,
    delay_timestamp_reads: ?struct { first: usize, last: usize, us: u64 } = null,
    wrong_pattern: bool = false,
    wrong_tick: bool = false,
    replay: ?[]const u24 = null,
    replay_words: ?[]const u16 = null,
    first_tick_override: ?u24 = null,
    fractional_index: ?u32 = null,
    fail_embedded_read: bool = false,
    fail_fifo_reset: bool = false,
    fail_identity: bool = false,
    fail_status_at: ?usize = null,
    fail_timestamp_at: ?usize = null,
    fail_fifo_data: bool = false,
    timestamp_reads: usize = 0,
    status_reads: usize = 0,
    transient_overrun_at: ?usize = null,
    resets: usize = 0,
    ctrl3: u8 = 0,
    tap: u8 = 0,
    tap_on_power_down: u8 = 0,
    registers: [256]u8 = @splat(0),
    embedded_write_while_on: bool = false,

    fn fail_pin(_: *anyopaque) Digital_IO.ReadError!Digital_IO.State {
        return error.IoError;
    }

    fn device(self: *FifoTestBus) I2C_Device {
        return .{ .ptr = self, .vtable = &vtable };
    }

    const vtable: I2C_Device.VTable = .{ .writev_fn = write, .readv_fn = null, .writev_then_readv_fn = read };

    fn write(ptr: *anyopaque, _: I2C_Device.Address, writes: []const []const u8) I2C_Device.InterfaceError!void {
        const self: *FifoTestBus = @ptrCast(@alignCast(ptr));
        const address = writes[0][0];
        if ((address == 0x58 or address == 0x19) and
            (self.registers[0x10] & 0xf0 != 0 or self.registers[0x11] & 0xf0 != 0))
            self.embedded_write_while_on = true;
        for (writes[0][1..], 0..) |value, offset| self.registers[@as(usize, address) + offset] = value;
        if (std.mem.eql(u8, writes[0], &.{ 0x0a, 0 })) {
            if (self.fail_fifo_reset) return error.Timeout;
            self.resets += 1;
            self.words = 0;
            self.pattern = 0;
        }
        if (self.timed) |*timed| {
            const now = self.clock.clock_device().get_time_since_boot().to_us();
            if (std.mem.eql(u8, writes[0], &.{ 0x42, 0xaa })) timed.counter_epoch_us = now;
            if (writes[0][0] == 0x0a) {
                timed.fifo_epoch_us = if (writes[0][1] & 7 == 6) now else null;
                timed.consumed = 0;
            }
        }
        if (writes[0][0] == 0x12) self.ctrl3 = writes[0][1] & 0x44;
        if (std.mem.eql(u8, writes[0], &.{ 0x10, 0, 0 })) self.tap = self.tap_on_power_down;
    }

    fn read(ptr: *anyopaque, _: I2C_Device.Address, writes: []const []const u8, reads: []const []u8) I2C_Device.InterfaceError!void {
        const self: *FifoTestBus = @ptrCast(@alignCast(ptr));
        const data = reads[0];
        @memset(data, 0);
        self.clock.elapse_time(if (self.timed) |timed| bus_us(3 + data.len, timed.scl_hz) else 100);
        const now = self.clock.clock_device().get_time_since_boot().to_us();
        if (self.timed) |timed| {
            if (timed.fifo_epoch_us) |epoch| {
                const produced = (now - epoch) * timed.rate_mhz / 1_000_000_000;
                self.words = @intCast(@min(fifo_words, (produced - timed.consumed) * frame_words));
            }
        }
        switch (writes[0][0]) {
            0x0f => if (self.fail_identity) return error.Timeout else {
                data[0] = 0x6a;
            },
            0x12 => data[0] = self.ctrl3,
            0x1b => {
                data[1] = self.tap;
                self.tap = 0;
            },
            0x53 => if (self.fail_embedded_read) return error.Timeout,
            0x3a => {
                self.status_reads += 1;
                if (self.status_reads == self.fail_status_at) return error.Timeout;
                if (self.status_reads == self.transient_overrun_at) {
                    data[1] = 0x40;
                    return;
                }
                data[0] = @truncate(self.words);
                data[1] = if (self.words == fifo_words) 0x40 else @truncate(self.words >> 8);
                data[2] = @truncate(self.pattern);
                // No next unread word exists when empty (DS §§9.54–9.56).
                // Model a stale last-word pattern in that state.
                if (self.words == 0) {
                    data[1] |= 0x10;
                    if (self.timed != null) data[2] = frame_words - 1;
                }
            },
            0x40 => {
                self.timestamp_reads += 1;
                if (self.timestamp_reads == self.fail_timestamp_at) return error.Timeout;
                const epoch = if (self.timed) |timed| timed.counter_epoch_us else 0;
                std.mem.writeInt(u24, data[0..3], @truncate((now - epoch) / TimeSync.tick_us), .little);
                if (self.delay_timestamp_reads) |delay| {
                    if (self.timestamp_reads >= delay.first and self.timestamp_reads <= delay.last)
                        self.clock.elapse_time(delay.us);
                }
            },
            0x3e => {
                if (self.fail_fifo_data) return error.Timeout;
                const words = data.len / 2;
                if (words > self.words) return error.UnknownAbort;
                self.words -= @intCast(words);
                self.pattern = @intCast((self.pattern + words + @intFromBool(self.wrong_pattern)) % frame_words);
                if (self.replay_words) |raw| {
                    for (0..words) |i| std.mem.writeInt(u16, data[i * 2 ..][0..2], raw[i], .little);
                    self.replay_words = raw[words..];
                    return;
                }
                for (0..data.len / frame_bytes) |i| {
                    const frame = data[i * frame_bytes ..][0..frame_bytes];
                    const signed: [12]u8 = .{ 0x34, 0x12, 0xfe, 0xff, 0, 0x80, 0x42, 0, 0, 0x40, 0xff, 0x7f };
                    @memcpy(frame[0..12], &signed);
                    const tick = if (self.replay) |ticks| blk: {
                        self.replay = ticks[1..];
                        break :blk ticks[0];
                    } else if (self.timed) |*timed| blk: {
                        timed.consumed += 1;
                        const sample_at = timed.fifo_epoch_us.? + TimedFifo.sample_at_rate_us(timed.consumed, timed.rate_mhz);
                        break :blk @as(u24, @truncate((sample_at - timed.counter_epoch_us) / TimeSync.tick_us));
                    } else self.first_tick_override orelse if (self.fractional_index) |index|
                        @as(u24, @truncate(5000 + @as(u64, index) * 5000 / 13))
                    else
                        self.ticks;
                    if (self.fractional_index) |*index| index.* += 1;
                    self.first_tick_override = null;
                    frame[12] = @truncate(tick >> 8);
                    frame[13] = @truncate(tick >> 16);
                    frame[15] = @truncate(tick);
                    self.ticks +%= if (self.wrong_tick) 768 else 384;
                }
                self.clock.elapse_time(self.after_fifo_delay_us);
            },
            else => {},
        }
    }
};

test "LSM6DS3TR-C publishes watermarks that drain a timed FIFO to empty" {
    const batch = 8;
    var bus: FifoTestBus = .{ .timed = .{} };
    var dev = LSM6DS3TR_C.Stream(batch).create(.{
        .bus = bus.device(),
        .address = @fromBackingInt(0x6a),
    }, bus.clock.clock_device(), null, 400_000, batch * frame_bytes);
    const imu = dev.imu();
    try imu.init();
    _ = try imu.configure(.{ .rate_mhz = 104_000, .accel_range_g = 2, .gyro_range_dps = 250, .batch_frames = batch });
    try imu.start(.{ .stream = true });

    var out: [batch]IMU.Frame = undefined;
    var previous: ?u64 = null;
    const epoch = bus.timed.?.fifo_epoch_us.?;
    for (1..17) |watermark| {
        const now = bus.clock.clock_device().get_time_since_boot().to_us();
        bus.clock.elapse_time(epoch + FifoTestBus.TimedFifo.sample_us(watermark * batch) - now);
        imu.interrupt();
        const serviced = try imu.service(&out);
        // Settle for 70 ms plus three slow-side periods (AN5130 §3.9).
        // The first ten 104 Hz samples fall inside that interval.
        const expected: usize = switch (watermark) {
            1 => 0,
            2 => 6,
            else => batch,
        };
        try std.testing.expectEqual(expected, serviced.frames);
        try std.testing.expect(serviced.drained and !serviced.lost_since_last);
        try std.testing.expectEqual(@as(?u32, 0), serviced.lost_frames);
        for (out[0..serviced.frames]) |frame| {
            try std.testing.expect(!frame.flags.gap_before);
            if (previous) |last| {
                try std.testing.expect(frame.timestamp_us > last);
                try std.testing.expectApproxEqAbs(@as(f64, 1_000_000.0 / 104.0), @as(f64, @floatFromInt(frame.timestamp_us - last)), 150);
            }
            previous = frame.timestamp_us;
        }
    }
    try std.testing.expectEqual(@as(usize, 0), bus.resets);

    bus.clock.elapse_time(2_500_000);
    const late = try imu.service(&out);
    try std.testing.expectEqual(@as(usize, 0), late.frames);
    try std.testing.expect(late.lost_since_last);
    try std.testing.expectEqual(@as(usize, 1), bus.resets);

    const now = bus.clock.clock_device().get_time_since_boot().to_us();
    bus.clock.elapse_time(bus.timed.?.fifo_epoch_us.? + FifoTestBus.TimedFifo.sample_us(batch) - now);
    imu.interrupt();
    const recovered = try imu.service(&out);
    try std.testing.expectEqual(@as(usize, batch - 1), recovered.frames);
    try std.testing.expect(out[0].flags.gap_before and out[0].timestamp_us > previous.?);
    try std.testing.expect(!recovered.lost_since_last);
    try std.testing.expectEqual(@as(?u32, 0), recovered.lost_frames);
    try std.testing.expectEqual(@as(usize, 1), bus.resets);
}

test "LSM6DS3TR-C drains streams at 50 kHz and the minimum admitted bus rate" {
    const batch = 16;
    const min_scl_hz = 23_633;
    for ([_]struct { scl_hz: u32, rate_mhz: u32 }{
        .{ .scl_hz = 50_000, .rate_mhz = 52_000 },
        .{ .scl_hz = min_scl_hz, .rate_mhz = 12_500 },
    }) |cfg| {
        var bus: FifoTestBus = .{ .timed = .{ .rate_mhz = cfg.rate_mhz, .scl_hz = cfg.scl_hz } };
        var dev = LSM6DS3TR_C.Stream(batch).create(.{
            .bus = bus.device(),
            .address = @fromBackingInt(0x6a),
        }, bus.clock.clock_device(), null, cfg.scl_hz, frame_bytes);
        const imu = dev.imu();
        try imu.init();
        const config: IMU.Config = .{
            .rate_mhz = cfg.rate_mhz,
            .accel_range_g = 2,
            .gyro_range_dps = 250,
            .batch_frames = batch,
        };
        if (cfg.scl_hz == min_scl_hz) {
            dev.scl_hz -= 1;
            try std.testing.expectError(error.InvalidConfig, imu.configure(config));
            dev.scl_hz += 1;
        } else {
            var too_fast = config;
            too_fast.rate_mhz = 104_000;
            try std.testing.expectError(error.InvalidConfig, imu.configure(too_fast));
        }
        _ = try imu.configure(config);
        try imu.start(.{ .stream = true });

        const epoch = bus.timed.?.fifo_epoch_us.?;
        var out: [batch]IMU.Frame = undefined;
        var last: ?u64 = null;
        for (1..25) |watermark| {
            const at = FifoTestBus.TimedFifo.sample_at_rate_us(watermark * batch, cfg.rate_mhz);
            bus.clock.elapse_time(epoch + at - dev.now());
            imu.interrupt();
            const result = try imu.service(&out);
            if (watermark == 1) {
                try std.testing.expect(result.frames > 0);
            } else {
                try std.testing.expectEqual(@as(usize, batch), result.frames);
            }
            try std.testing.expect(!result.lost_since_last and !result.more and result.lost_frames == 0);
            try std.testing.expectEqual(@as(usize, 0), bus.resets);
            try std.testing.expectEqual(@as(u16, 0), dev.service_reasons.get(.rejected_pair));
            for (out[0..result.frames]) |frame| {
                try std.testing.expect(!frame.flags.gap_before);
                if (last) |previous| try std.testing.expect(frame.timestamp_us > previous);
                last = frame.timestamp_us;
            }
        }
    }
}

test "LSM6DS3TR-C sustains watermark service with a 1 ms foreground wake" {
    const batch = 8;
    var bus: FifoTestBus = .{ .timed = .{} };
    var dev = LSM6DS3TR_C.Stream(batch).create(.{
        .bus = bus.device(),
        .address = @fromBackingInt(0x6a),
    }, bus.clock.clock_device(), null, 400_000, batch * frame_bytes);
    const imu = dev.imu();
    try imu.init();
    _ = try imu.configure(.{ .rate_mhz = 104_000, .accel_range_g = 2, .gyro_range_dps = 250, .batch_frames = batch });
    try imu.start(.{ .stream = true });

    var out: [batch]IMU.Frame = undefined;
    const epoch = bus.timed.?.fifo_epoch_us.?;
    const end = epoch + 10_250_000;
    var next_wake = epoch + 1_000;
    var next_edge_sample: u64 = batch;
    var more = false;
    var published: usize = 0;
    var previous: u64 = 0;
    while (true) {
        const now = bus.clock.clock_device().get_time_since_boot().to_us();
        if (now >= end) break;
        const edge_at = epoch + FifoTestBus.TimedFifo.sample_us(next_edge_sample);
        if (now >= edge_at) {
            imu.interrupt();
            next_edge_sample += batch;
        }
        if (!more and !imu.pending()) {
            if (next_wake <= now) next_wake = epoch + ((now - epoch) / 1_000 + 1) * 1_000;
            bus.clock.elapse_time(@min(next_wake, edge_at) - now);
            continue;
        }

        const serviced = try imu.service(&out);
        more = serviced.more;
        for (out[0..serviced.frames]) |frame| {
            if (published != 0) {
                try std.testing.expect(!frame.flags.gap_before);
                try std.testing.expect(frame.timestamp_us > previous);
                try std.testing.expect(frame.timestamp_us - previous < 10_000);
            }
            previous = frame.timestamp_us;
            published += 1;
        }
        // The first two watermarks contain the ten required settling discards.
        if (next_edge_sample > 3 * batch) {
            try std.testing.expectEqual(@as(usize, batch), serviced.frames);
            try std.testing.expect(!serviced.lost_since_last);
        }
    }
    try std.testing.expectEqual(@as(usize, 1054), published);
    try std.testing.expectEqual(@as(usize, 0), bus.resets);
}

test "LSM6DS3TR-C retries a delayed sync bracket and publishes a near-full batch" {
    const batch = 8;
    var bus: FifoTestBus = .{ .timed = .{} };
    var dev = LSM6DS3TR_C.Stream(batch).create(.{
        .bus = bus.device(),
        .address = @fromBackingInt(0x6a),
    }, bus.clock.clock_device(), null, 400_000, batch * frame_bytes);
    const imu = dev.imu();
    try imu.init();
    _ = try imu.configure(.{ .rate_mhz = 104_000, .accel_range_g = 2, .gyro_range_dps = 250, .batch_frames = batch });
    try imu.start(.{ .stream = true });

    var out: [batch]IMU.Frame = undefined;
    const epoch = bus.timed.?.fifo_epoch_us.?;
    // Service empty-to-watermark batches first so a spurious reset here
    // cannot silently re-arm the startup discard on the near-full call.
    for (1..17) |watermark| {
        const now = bus.clock.clock_device().get_time_since_boot().to_us();
        bus.clock.elapse_time(epoch + FifoTestBus.TimedFifo.sample_us(watermark * batch) - now);
        imu.interrupt();
        _ = try imu.service(&out);
    }

    const now = bus.clock.clock_device().get_time_since_boot().to_us();
    const fifo = bus.timed.?;
    bus.clock.elapse_time(fifo.fifo_epoch_us.? + FifoTestBus.TimedFifo.sample_us(fifo.consumed + 222) - now);
    var status: [4]u8 = undefined;
    try bus.device().write_then_read(@fromBackingInt(0x6a), &.{0x3a}, &status);
    try std.testing.expectEqual(@as(u16, 1998), @as(u16, status[0]) | (@as(u16, status[1] & 7) << 8));
    const read_to_delay = bus.timestamp_reads + 1;
    bus.delay_timestamp_reads = .{ .first = read_to_delay, .last = read_to_delay, .us = 2500 };
    dev.min_fifo_headroom_words = fifo_words;
    imu.interrupt();
    const guarded = try imu.service(&out);
    try std.testing.expectEqual(@as(u16, 1), dev.service_reasons.get(.rejected_pair));
    try std.testing.expectEqual(@as(usize, batch), guarded.frames);
    try std.testing.expect(!guarded.lost_since_last and !out[0].flags.gap_before);
    try std.testing.expect(dev.min_fifo_headroom_words > 0 and dev.min_fifo_headroom_words < fifo_words);
    try std.testing.expectEqual(@as(usize, 0), bus.resets);
}

test "LSM6DS3TR-C accepts FIFO refill during preemption after a near-full read" {
    var bus: FifoTestBus = .{ .timed = .{} };
    var dev = LSM6DS3TR_C.Stream(1).create(.{
        .bus = bus.device(),
        .address = @fromBackingInt(0x6a),
    }, bus.clock.clock_device(), null, 400_000, frame_bytes);
    const imu = dev.imu();
    try imu.init();
    _ = try imu.configure(.{ .rate_mhz = 104_000, .accel_range_g = 2, .gyro_range_dps = 250, .batch_frames = 1 });
    try imu.start(.{ .stream = true });
    const epoch = bus.timed.?.fifo_epoch_us.?;
    var out: [1]IMU.Frame = undefined;
    for (1..17) |sample| {
        bus.clock.elapse_time(epoch + FifoTestBus.TimedFifo.sample_us(sample) - dev.now());
        _ = try imu.service(&out);
    }
    const previous = out[0].timestamp_us;
    const consumed = bus.timed.?.consumed;

    // Start at 2043 words, drain nine words and let one sample arrive
    // before the end status. At the end, depth plus words read is 2052.
    bus.clock.elapse_time(epoch + FifoTestBus.TimedFifo.sample_us(consumed + fifo_frames) - dev.now());
    const before = try dev.fifo_status();
    try std.testing.expectEqual(@as(u16, 2043), before.words);
    try std.testing.expect(!before.overrun);
    bus.after_fifo_delay_us = 9_615;
    const result = try imu.service(&out);

    try std.testing.expectEqual(@as(u16, 2043), bus.words);
    try std.testing.expectEqual(consumed + 1, bus.timed.?.consumed);
    try std.testing.expectEqual(@as(u16, 5), dev.min_fifo_headroom_words);
    try std.testing.expectEqual(@as(usize, 1), result.frames);
    try std.testing.expectEqual(@as(?u32, 0), result.lost_frames);
    try std.testing.expect(!result.lost_since_last and !out[0].flags.gap_before);
    try std.testing.expect(out[0].timestamp_us > previous);
    try std.testing.expectEqual(@as(usize, 0), bus.resets);
}

test "LSM6DS3TR-C refreshes an expired time anchor without losing adjacent frames" {
    var bus: FifoTestBus = .{};
    var dev = LSM6DS3TR_C.Stream(2).create(.{
        .bus = bus.device(),
        .address = @fromBackingInt(0x6a),
    }, bus.clock.clock_device(), null, 400_000, 2 * frame_bytes);
    const imu = dev.imu();
    try imu.init();
    _ = try imu.configure(.{ .rate_mhz = 104_000, .accel_range_g = 2, .gyro_range_dps = 250, .batch_frames = 2 });
    try imu.start(.{ .stream = true });
    bus.clock.elapse_time(200_000);
    bus.ticks = @intCast(dev.settle_ticks);
    var out: [2]IMU.Frame = undefined;
    const startup = try serve_burst(&bus, imu, &out, 5);
    try std.testing.expect(startup.published == 4 and !startup.lost and dev.retained_count == 0);
    const last = startup.last_host;
    const intervals = dev.longest_cadence.intervals;

    // Isolate host anchor expiry using the manually fed FIFO. The next chip
    // frame retains its adjacent tick even as the host clock advances.
    bus.clock.elapse_time(TimeSync.anchor_limit_us);
    bus.words = 2 * frame_words;
    const reads = bus.timestamp_reads;
    bus.delay_timestamp_reads = .{ .first = reads + 1, .last = reads + 8, .us = 2500 };
    const waiting = try imu.service(&out);
    try std.testing.expect(waiting.frames == 0 and waiting.more and !waiting.drained and !waiting.lost_since_last);
    try std.testing.expectEqual(@as(u16, 1), dev.service_reasons.get(.no_anchor));
    try std.testing.expectEqual(@as(u16, 2 * frame_words), bus.words);
    const recovered = try imu.service(&out);
    try std.testing.expectEqual(@as(usize, 2), recovered.frames);
    try std.testing.expectEqual(@as(?u32, 0), recovered.lost_frames);
    try std.testing.expect(!recovered.lost_since_last and !out[0].flags.gap_before and !out[1].flags.gap_before);
    try std.testing.expectEqual(intervals + 2, dev.longest_cadence.intervals);
    try std.testing.expect(out[0].timestamp_us > last);
    try std.testing.expectEqual(@as(usize, 0), bus.resets);
}

test "LSM6DS3TR-C decodes FIFO frames and rejects overwrite, pattern and time faults" {
    var bus: FifoTestBus = .{};
    var dev = LSM6DS3TR_C.Stream(8).create(.{
        .bus = bus.device(),
        .address = @fromBackingInt(0x6a),
    }, bus.clock.clock_device(), null, 400_000, 144);
    const imu = dev.imu();
    try imu.init();
    _ = try imu.configure(.{ .rate_mhz = 104_000, .accel_range_g = 2, .gyro_range_dps = 250, .batch_frames = 2 });
    try imu.start(.{ .stream = true });
    bus.clock.elapse_time(200_000);
    dev.settle_ticks = 0;

    var out: [2]IMU.Frame = undefined;
    const first = try serve_burst(&bus, imu, &out, 5);
    try std.testing.expectEqual(@as(usize, 4), first.published);
    try std.testing.expect(!first.lost and dev.retained_count == 0);
    try std.testing.expectEqual(@as(?u32, 0), first.first_lost);
    try std.testing.expect(!first.first.?.flags.gap_before);
    try std.testing.expectEqual([3]i32{ 0x1234, -2, -32768 }, first.first.?.gyro);
    try std.testing.expectEqual([3]i32{ 0x42, 0x4000, 32767 }, first.first.?.accel);
    try std.testing.expectEqual(@as(u64, 9600), first.hosts[1] - first.hosts[0]);
    const second = try imu.service(&out);
    try std.testing.expect(second.frames == 0 and second.drained);

    bus.words = 2030;
    bus.transient_overrun_at = bus.status_reads + 3;
    const late = try imu.service(&out);
    try std.testing.expectEqual(@as(usize, 0), late.frames);
    try std.testing.expect(late.lost_since_last);
    try std.testing.expectEqual(@as(u16, 1), dev.service_reasons.get(.overrun));
    try std.testing.expectEqual(@as(usize, 1), bus.resets);
    dev.rejection = null;
    bus.words = 3 * frame_words;
    bus.wrong_pattern = true;
    const pattern = try imu.service(&out);
    try std.testing.expectEqual(@as(usize, 0), pattern.frames);
    try std.testing.expect(pattern.lost_since_last);
    try std.testing.expectEqual(@as(usize, 2), bus.resets);

    try std.testing.expectEqual(StreamDevice(8).ServiceReason.pattern, dev.rejection.?.reason);
    dev.rejection = null;
    bus.wrong_pattern = false;
    const after_pattern = try serve_burst(&bus, imu, &out, 4);
    try std.testing.expect(after_pattern.published == 3 and dev.retained_count == 0);
    bus.ticks +%= 384;
    bus.words = 2 * frame_words;
    bus.wrong_tick = true;
    const timestamp = try imu.service(&out);
    try std.testing.expectEqual(@as(usize, 0), timestamp.frames);
    try std.testing.expect(timestamp.lost_since_last);
    try std.testing.expectEqual(StreamDevice(8).ServiceReason.cadence, dev.rejection.?.reason);
    try std.testing.expectEqual(@as(usize, 18), dev.rejection.?.words);
    try std.testing.expect(dev.rejection.?.upper > 0);
    try std.testing.expectEqual(@as(usize, 3), bus.resets);

    bus.wrong_tick = false;
    bus.first_tick_override = 0xff0000;
    const recovered = try serve_burst(&bus, imu, &out, 4);
    try std.testing.expect(recovered.published >= 1);
    try std.testing.expect(recovered.first.?.flags.gap_before);
    try std.testing.expectEqual(@as(?u32, 0), recovered.first_lost);
}

test "LSM6DS3TR-C stop reconciles sources before and after power-down" {
    var bus: FifoTestBus = .{};
    var dev = LSM6DS3TR_C.Stream(1).create(.{
        .bus = bus.device(),
        .address = @fromBackingInt(0x6a),
    }, bus.clock.clock_device(), null, 400_000, 18);
    const imu = dev.imu();
    try imu.init();
    _ = try imu.configure(.{ .rate_mhz = 416_000, .accel_range_g = 2, .gyro_range_dps = null, .batch_frames = 0 });
    try imu.configure_events(.{ .enabled = .{ .single_tap = true }, .tap_threshold_mg = 500 });
    try imu.start(.{ .stream = false });
    bus.tap = 0x64;
    bus.tap_on_power_down = 0x69;
    imu.interrupt();
    try imu.stop();
    try std.testing.expect(imu.pending());
    try std.testing.expectEqual(IMU.Axis.x, imu.next_event().?.tap.axis);
    try std.testing.expect(imu.next_event() == null);
    const reconciled = try imu.service(&.{});
    try std.testing.expectEqual(@as(u16, 1), reconciled.dropped_events);
    try std.testing.expect(!imu.pending());
}

test "LSM6DS3TR-C event-only wake leaves a partial batch for the next explicit drain" {
    var bus: FifoTestBus = .{};
    var dev = LSM6DS3TR_C.Stream(2).create(.{
        .bus = bus.device(),
        .address = @fromBackingInt(0x6a),
    }, bus.clock.clock_device(), null, 400_000, 36);
    const imu = dev.imu();
    try imu.init();
    _ = try imu.configure(.{ .rate_mhz = 104_000, .accel_range_g = 2, .gyro_range_dps = 250, .batch_frames = 2 });
    try imu.configure_events(.{ .enabled = .{ .single_tap = true }, .tap_threshold_mg = 500 });
    try imu.start(.{ .stream = true });
    bus.clock.elapse_time(200_000);
    bus.words = frame_words;
    bus.tap = 0x61;
    imu.interrupt();

    var out: [2]IMU.Frame = undefined;
    const wake = try imu.service(&out);
    try std.testing.expectEqual(@as(usize, 0), wake.frames);
    try std.testing.expect(!wake.more and !wake.drained and dev.clock_sync.latest == null);
    try std.testing.expectEqual(IMU.Axis.z, imu.next_event().?.tap.axis);
    const explicit = try imu.service(&out);
    try std.testing.expect(explicit.drained and !explicit.lost_since_last);
    bus.ctrl3 = 0;
    try std.testing.expectError(error.Faulted, imu.service(&out));
    try std.testing.expect(dev.applied == null);
}

test "LSM6DS3TR-C discarded startup and settling samples cannot seed cadence" {
    var bus: FifoTestBus = .{};
    var dev = LSM6DS3TR_C.Stream(3).create(.{
        .bus = bus.device(),
        .address = @fromBackingInt(0x6a),
    }, bus.clock.clock_device(), null, 400_000, 54);
    const imu = dev.imu();
    try imu.init();
    const applied = try imu.configure(.{ .rate_mhz = 104_000, .accel_range_g = 2, .gyro_range_dps = 250, .batch_frames = 3 });
    try std.testing.expect(applied.service_deadline_us.? < (fifo_frames - 3) * 1_000_000_000 / 114_400);
    try imu.start(.{ .stream = true });
    bus.clock.elapse_time(200_000);
    bus.first_tick_override = 0xff0000;
    bus.ticks = @intCast(dev.settle_ticks - 2 * 384);

    var out: [3]IMU.Frame = undefined;
    const result = try serve_burst(&bus, imu, &out, 5);
    try std.testing.expectEqual(@as(usize, 1), result.published);
    try std.testing.expect(!result.lost and !result.first.?.flags.gap_before);
    try std.testing.expectEqual(@as(?u32, 0), result.first_lost);
    try std.testing.expectEqual(@as(u64, 0), dev.longest_cadence.intervals);
    try std.testing.expectEqual(@as(usize, 0), bus.resets);
}

test "LSM6DS3TR-C retains acknowledged motion when the embedded-source read fails" {
    var bus: FifoTestBus = .{};
    var dev = LSM6DS3TR_C.Stream(1).create(.{
        .bus = bus.device(),
        .address = @fromBackingInt(0x6a),
    }, bus.clock.clock_device(), null, 400_000, 18);
    const imu = dev.imu();
    try imu.init();
    _ = try imu.configure(.{ .rate_mhz = 416_000, .accel_range_g = 2, .gyro_range_dps = null, .batch_frames = 0 });
    try imu.configure_events(.{ .enabled = .{ .single_tap = true }, .tap_threshold_mg = 500 });
    try imu.start(.{ .stream = false });
    bus.tap = 0x64;
    bus.fail_embedded_read = true;
    const serviced = try imu.service(&.{});
    try std.testing.expect(serviced.more and !serviced.drained and serviced.frames == 0);
    try std.testing.expectError(error.Timeout, imu.service(&.{}));
    try std.testing.expectEqual(@as(u8, 0), bus.tap);
    try std.testing.expectEqual(IMU.Axis.x, imu.next_event().?.tap.axis);
    try std.testing.expect(imu.next_event() == null);
}

test "LSM6DS3TR-C retains an overrun acknowledged by the final snapshot" {
    var bus: FifoTestBus = .{ .transient_overrun_at = 2 };
    var dev = LSM6DS3TR_C.Stream(1).create(.{
        .bus = bus.device(),
        .address = @fromBackingInt(0x6a),
    }, bus.clock.clock_device(), null, 400_000, 18);
    const imu = dev.imu();
    try imu.init();
    _ = try imu.configure(.{ .rate_mhz = 104_000, .accel_range_g = 2, .gyro_range_dps = 250, .batch_frames = 1 });
    try imu.start(.{ .stream = true });

    var out: [1]IMU.Frame = undefined;
    const observed = try imu.service(&out);
    try std.testing.expect(observed.more and observed.lost_since_last and !observed.drained);
    try std.testing.expectEqual(@as(usize, 0), bus.resets);
    const recovered = try imu.service(&out);
    try std.testing.expect(recovered.drained);
    try std.testing.expectEqual(@as(usize, 1), bus.resets);
}

test "LSM6DS3TR-C reports a reset before the first valid frame without a gap" {
    var bus: FifoTestBus = .{};
    var dev = LSM6DS3TR_C.Stream(2).create(.{
        .bus = bus.device(),
        .address = @fromBackingInt(0x6a),
    }, bus.clock.clock_device(), null, 400_000, 2 * frame_bytes);
    const imu = dev.imu();
    try imu.init();
    _ = try imu.configure(.{ .rate_mhz = 104_000, .accel_range_g = 2, .gyro_range_dps = 250, .batch_frames = 2 });
    try imu.start(.{ .stream = true });
    var out: [2]IMU.Frame = undefined;
    bus.words = fifo_words;
    const reset = try imu.service(&out);
    try std.testing.expect(reset.frames == 0 and reset.lost_since_last and reset.lost_frames == null);
    try std.testing.expectEqual(@as(u16, 1), dev.service_reasons.get(.overrun));
    bus.clock.elapse_time(200_000);
    bus.ticks = @intCast(dev.settle_ticks);
    const first = try serve_burst(&bus, imu, &out, 4);
    try std.testing.expect(first.published == 1 and !first.lost and first.first_lost == 0);
    try std.testing.expect(!first.first.?.flags.gap_before);
}

test "LSM6DS3TR-C overrun before measured cadence reports unknown loss" {
    var bus: FifoTestBus = .{};
    var dev = LSM6DS3TR_C.Stream(2).create(.{
        .bus = bus.device(),
        .address = @fromBackingInt(0x6a),
    }, bus.clock.clock_device(), null, 400_000, 36);
    const imu = dev.imu();
    try imu.init();
    _ = try imu.configure(.{ .rate_mhz = 104_000, .accel_range_g = 2, .gyro_range_dps = 250, .batch_frames = 2 });
    try imu.start(.{ .stream = true });
    bus.clock.elapse_time(200_000);
    bus.ticks = @intCast(dev.settle_ticks);
    var out: [2]IMU.Frame = undefined;
    try std.testing.expectEqual(@as(usize, 1), (try serve_burst(&bus, imu, &out, 4)).published);
    try std.testing.expectEqual(@as(u64, 0), dev.longest_cadence.intervals);
    try std.testing.expect(dev.period_q8 == null);
    const last = dev.last.?;

    bus.clock.elapse_time(300 * 360 * TimeSync.tick_us);
    bus.words = fifo_words;
    try std.testing.expect((try imu.service(&out)).lost_since_last);
    bus.ticks = last.tick +% (300 * 360 - 384);
    const recovered = try serve_burst(&bus, imu, &out, 4);
    try std.testing.expectEqual(@as(usize, 1), recovered.published);
    try std.testing.expect(recovered.first.?.flags.gap_before);
    try std.testing.expectEqual(@as(?u32, 0), recovered.first_lost);
}

test "LSM6DS3TR-C validates independent event limits and preserves valid settings on deferred failure" {
    var bus: FifoTestBus = .{};
    var dev = LSM6DS3TR_C.Stream(1).create(.{
        .bus = bus.device(),
        .address = @fromBackingInt(0x6a),
    }, bus.clock.clock_device(), null, 400_000, 18);
    const imu = dev.imu();
    try imu.init();
    const valid: IMU.EventConfig = .{ .enabled = .{ .orientation = true }, .orientation_threshold_deg = 60 };
    try imu.configure_events(valid);
    try std.testing.expectEqualDeep(valid, dev.event_config);
    const gyro_only: IMU.Config = .{ .rate_mhz = 12_500, .accel_range_g = null, .gyro_range_dps = 250, .batch_frames = 0 };
    for (0..2) |phase| {
        if (phase == 1) {
            _ = try imu.configure(gyro_only);
            try std.testing.expectError(error.InvalidConfig, imu.configure_events(.{ .enabled = .{ .step = true } }));
        }
        for ([_]IMU.EventConfig{
            .{ .enabled = .{ .orientation = true }, .orientation_threshold_deg = 55 },
            .{ .enabled = .{ .single_tap = true, .wake_up = true } },
            .{ .enabled = .{ .free_fall = true }, .free_fall_threshold_mg = 501 },
            .{ .enabled = .{ .free_fall = true }, .free_fall_ms = 5041 },
            .{ .enabled = .{ .wake_up = true }, .wake_up_ms = 240 },
            .{ .enabled = .{ .wake_up = true }, .wake_up_threshold_mg = 15_751 },
            .{ .enabled = .{ .single_tap = true }, .tap_threshold_mg = 15_501 },
            .{ .enabled = .{ .single_tap = true }, .tap_quiet_ms = 961 },
            .{ .enabled = .{ .double_tap = true }, .double_tap_gap_ms = 38_401 },
        }) |invalid| try std.testing.expectError(error.InvalidConfig, imu.configure_events(invalid));
        try std.testing.expect(dev.pending_events == null);
    }

    const with_accel: IMU.Config = .{ .rate_mhz = 12_500, .accel_range_g = 2, .gyro_range_dps = 250, .batch_frames = 0 };
    try imu.configure_events(.{ .enabled = .{ .single_tap = true }, .tap_threshold_mg = 3000 });
    try std.testing.expectError(error.InvalidConfig, imu.configure(with_accel));
    try std.testing.expectEqualDeep(valid, dev.event_config);
    try std.testing.expect(dev.pending_events == null);
    _ = try imu.configure(with_accel);
    try imu.start(.{ .stream = false });
}

test "LSM6DS3TR-C 104 Hz loss counts depend on the period band and gap length" {
    const Case = struct { long_run: bool, gap: u32, lost: ?u32 };
    for ([_]Case{
        .{ .long_run = false, .gap = 400, .lost = null },
        .{ .long_run = true, .gap = 100, .lost = 99 },
        .{ .long_run = true, .gap = 400, .lost = null },
    }) |case| {
        const long_run = case.long_run;
        var bus: FifoTestBus = .{ .fractional_index = 0 };
        var dev = LSM6DS3TR_C.Stream(100).create(.{
            .bus = bus.device(),
            .address = @fromBackingInt(0x6a),
        }, bus.clock.clock_device(), null, 400_000, 1800);
        const imu = dev.imu();
        try imu.init();
        _ = try imu.configure(.{ .rate_mhz = 104_000, .accel_range_g = 2, .gyro_range_dps = 250, .batch_frames = 100 });
        try imu.start(.{ .stream = true });
        bus.clock.elapse_time(200_000);
        var out: [100]IMU.Frame = undefined;
        if (long_run) {
            for (0..18) |index| {
                bus.clock.elapse_time(961_538);
                bus.words = 100 * frame_words;
                try std.testing.expectEqual(@as(usize, if (index == 0) 99 else 100), (try imu.service(&out)).frames);
            }
        } else {
            bus.fractional_index = 1;
            bus.words = 5 * frame_words;
            try std.testing.expectEqual(@as(usize, 4), (try imu.service(&out)).frames);
            try std.testing.expectEqual(@as(u64, 1154), dev.longest_cadence.ticks);
        }
        bus.clock.elapse_time(3_846_154);
        // Realign one orphaned word, then deliver a frame case.gap periods after
        // the last accepted frame. The gap is resolved in this same call.
        const last = dev.last.?;
        const gap_ticks = (@as(u64, case.gap) * 40_000 + 52) / 104;
        try std.testing.expectEqual(case.lost, dev.loss_count(
            last.tick + @as(u24, @intCast(gap_ticks)),
            last.host + gap_ticks * TimeSync.tick_us,
            FollowerSteps.single(385),
        ));
        bus.fractional_index.? += case.gap - 1;
        bus.pattern = frame_words - 1;
        bus.words = 4 * frame_words + 1;
        const recovered = try imu.service(&out);
        try std.testing.expectEqual(@as(usize, 3), recovered.frames);
        try std.testing.expect(recovered.lost_since_last and out[0].flags.gap_before);
        try std.testing.expectEqual(case.lost, recovered.lost_frames);

        // Even with the long cadence, a gap already reported as unknown
        // stays unknown when a subsequent service attaches it to a frame.
        bus.clock.elapse_time(3_846_154);
        bus.words = fifo_words;
        const overrun = try imu.service(&out);
        try std.testing.expect(overrun.lost_since_last and overrun.lost_frames == null);
        bus.fractional_index.? += 398;
        bus.words = 4 * frame_words;
        const after_overrun = try imu.service(&out);
        try std.testing.expectEqual(@as(usize, 3), after_overrun.frames);
        try std.testing.expect(out[0].flags.gap_before);
        try std.testing.expectEqual(@as(?u32, 0), after_overrun.lost_frames);
    }
}

test "LSM6DS3TR-C returns accepted frames before a deferred service error" {
    for ([_]bool{ false, true }) |fail_final_status| {
        var bus: FifoTestBus = .{};
        var dev = LSM6DS3TR_C.Stream(2).create(.{
            .bus = bus.device(),
            .address = @fromBackingInt(0x6a),
        }, bus.clock.clock_device(), null, 400_000, 36);
        const imu = dev.imu();
        try imu.init();
        _ = try imu.configure(.{ .rate_mhz = 104_000, .accel_range_g = 2, .gyro_range_dps = 250, .batch_frames = 2 });
        try imu.start(.{ .stream = true });
        bus.clock.elapse_time(200_000);
        bus.ticks = @intCast(dev.settle_ticks);
        var out: [2]IMU.Frame = undefined;
        const reads_before = bus.status_reads;
        const startup = try serve_burst(&bus, imu, &out, 5);
        try std.testing.expect(startup.published == 4 and dev.retained_count == 0);
        bus.fail_embedded_read = !fail_final_status;
        bus.fail_status_at = if (fail_final_status) bus.status_reads + 4 - reads_before else null;
        bus.words = frame_words;
        const partial = try imu.service(&out);
        try std.testing.expectEqual(@as(usize, 1), partial.frames);
        try std.testing.expect(partial.more and !partial.drained and !partial.lost_since_last);
        try std.testing.expectEqual(@as(i32, 0x1234), out[0].gyro[0]);
        try std.testing.expectError(error.Timeout, imu.service(&out));
        try std.testing.expectError(error.Faulted, imu.service(&out));
    }
}

test "LSM6DS3TR-C stop returns its error and preserves reconciled events" {
    var bus: FifoTestBus = .{};
    var dev = LSM6DS3TR_C.Stream(1).create(.{
        .bus = bus.device(),
        .address = @fromBackingInt(0x6a),
    }, bus.clock.clock_device(), null, 400_000, 18);
    const imu = dev.imu();
    try imu.init();
    _ = try imu.configure(.{ .rate_mhz = 416_000, .accel_range_g = 2, .gyro_range_dps = null, .batch_frames = 0 });
    try imu.configure_events(.{ .enabled = .{ .single_tap = true }, .tap_threshold_mg = 500 });
    try imu.start(.{ .stream = false });
    bus.tap = 0x64;
    bus.fail_embedded_read = true;
    try std.testing.expectError(error.Timeout, imu.stop());
    try std.testing.expectEqual(IMU.Axis.x, imu.next_event().?.tap.axis);
    try std.testing.expectError(error.Faulted, imu.stop());
}

test "LSM6DS3TR-C reports an overrun even when its reset fails" {
    var bus: FifoTestBus = .{};
    var dev = LSM6DS3TR_C.Stream(1).create(.{
        .bus = bus.device(),
        .address = @fromBackingInt(0x6a),
    }, bus.clock.clock_device(), null, 400_000, 18);
    const imu = dev.imu();
    try imu.init();
    _ = try imu.configure(.{ .rate_mhz = 104_000, .accel_range_g = 2, .gyro_range_dps = 250, .batch_frames = 1 });
    try imu.start(.{ .stream = true });
    bus.words = fifo_words;
    bus.fail_fifo_reset = true;
    var out: [1]IMU.Frame = undefined;
    const loss = try imu.service(&out);
    try std.testing.expect(loss.frames == 0 and loss.lost_since_last and loss.more and !loss.drained);
    try std.testing.expectEqual(@as(?u32, null), loss.lost_frames);
    // Shutdown must preserve the deferred error until a fallible call sees it.
    imu.deinit();
    try std.testing.expectError(error.Timeout, imu.configure_events(.{}));
    try std.testing.expectError(error.NotInitialized, imu.service(&out));
}

test "LSM6DS3TR-C reports repeats before errors and retains stop accounting across restart" {
    const events: IMU.EventConfig = .{ .enabled = .{ .single_tap = true }, .tap_threshold_mg = 500 };
    for ([_]enum { embedded, final_status, pin, stop, off, restart, configure_events }{ .embedded, .final_status, .pin, .stop, .off, .restart, .configure_events }) |failure| {
        var bus: FifoTestBus = .{};
        var dev = LSM6DS3TR_C.Stream(1).create(.{
            .bus = bus.device(),
            .address = @fromBackingInt(0x6a),
        }, bus.clock.clock_device(), null, 400_000, 18);
        const imu = dev.imu();
        try imu.init();
        _ = try imu.configure(.{ .rate_mhz = 104_000, .accel_range_g = 2, .gyro_range_dps = 250, .batch_frames = 1 });
        try imu.configure_events(events);
        try imu.start(.{ .stream = failure == .final_status });
        var out: [1]IMU.Frame = undefined;
        bus.tap = 0x64;
        _ = try imu.service(&out);
        bus.tap = 0x69;
        bus.fail_embedded_read = failure != .final_status and failure != .pin;
        var test_pin = Digital_IO.TestDevice.init(.input, .low);
        var pin = test_pin.digital_io();
        var pin_table = pin.vtable.*;
        pin_table.read_fn = FifoTestBus.fail_pin;
        pin.vtable = &pin_table;
        if (failure == .pin) dev.int1 = pin;
        if (failure == .final_status) bus.fail_status_at = bus.status_reads + 2;

        switch (failure) {
            .embedded, .final_status, .pin => {},
            .stop, .off, .restart, .configure_events => try std.testing.expectError(error.Timeout, imu.stop()),
        }
        if (failure == .off or failure == .restart or failure == .configure_events) imu.deinit();
        if (failure == .restart or failure == .configure_events) try imu.init();
        if (failure == .configure_events) {
            _ = try imu.configure(.{ .rate_mhz = 104_000, .accel_range_g = 2, .gyro_range_dps = null, .batch_frames = 0 });
            bus.fail_identity = true;
            try std.testing.expectError(error.Timeout, imu.configure_events(events));
        }
        const report = try imu.service(&out);
        try std.testing.expectEqual(@as(usize, 0), report.frames);
        try std.testing.expectEqual(@as(u16, 1), report.dropped_events);
        try std.testing.expectEqual(IMU.Axis.x, imu.next_event().?.tap.axis);
        if (failure == .embedded or failure == .final_status or failure == .pin) {
            try std.testing.expect(report.more);
            try std.testing.expectError(if (failure == .pin) error.BusError else error.Timeout, imu.service(&out));
        }
        if (failure == .off) {
            try std.testing.expectError(error.NotInitialized, imu.service(&out));
        } else if (failure == .restart) {
            try std.testing.expectEqual(@as(u16, 0), (try imu.service(&out)).dropped_events);
        } else {
            try std.testing.expectError(error.Faulted, imu.service(&out));
        }
    }
}

test "LSM6DS3TR-C returns a first transaction error without an empty report" {
    var bus: FifoTestBus = .{};
    var dev = LSM6DS3TR_C.Stream(1).create(.{
        .bus = bus.device(),
        .address = @fromBackingInt(0x6a),
    }, bus.clock.clock_device(), null, 400_000, 18);
    const imu = dev.imu();
    try imu.init();
    _ = try imu.configure(.{ .rate_mhz = 104_000, .accel_range_g = 2, .gyro_range_dps = null, .batch_frames = 0 });
    try imu.start(.{ .stream = false });
    bus.fail_identity = true;
    try std.testing.expectError(error.Timeout, imu.service(&.{}));
    try std.testing.expectError(error.Faulted, imu.service(&.{}));
}

test "LSM6DS3TR-C records an initial FIFO status error before returning it" {
    var bus: FifoTestBus = .{ .fail_status_at = 1 };
    var dev = LSM6DS3TR_C.Stream(1).create(.{
        .bus = bus.device(),
        .address = @fromBackingInt(0x6a),
    }, bus.clock.clock_device(), null, 400_000, frame_bytes);
    const imu = dev.imu();
    try imu.init();
    _ = try imu.configure(.{ .rate_mhz = 104_000, .accel_range_g = 2, .gyro_range_dps = 250, .batch_frames = 1 });
    try imu.start(.{ .stream = true });

    var out: [1]IMU.Frame = undefined;
    try std.testing.expectError(error.Timeout, imu.service(&out));
    try std.testing.expectEqual(@as(u16, 1), dev.service_reasons.get(.fifo_status_io));
    try std.testing.expectEqual(@as(?IMU.Error, null), dev.take_deferred_error());
}

test "LSM6DS3TR-C distinguishes transport failures before and after FIFO consumption" {
    const Stream = LSM6DS3TR_C.Stream(1);
    for ([_]enum { data, timestamp_a, timestamp_b, status }{ .data, .timestamp_a, .timestamp_b, .status }) |failure| {
        var bus: FifoTestBus = .{};
        var dev = Stream.create(.{
            .bus = bus.device(),
            .address = @fromBackingInt(0x6a),
        }, bus.clock.clock_device(), null, 400_000, frame_bytes);
        const imu = dev.imu();
        try imu.init();
        _ = try imu.configure(.{ .rate_mhz = 104_000, .accel_range_g = 2, .gyro_range_dps = 250, .batch_frames = 1 });
        try imu.start(.{ .stream = true });
        bus.words = frame_words;
        const reason: Stream.ServiceReason = switch (failure) {
            .data => blk: {
                bus.fail_fifo_data = true;
                break :blk .fifo_data_io;
            },
            .timestamp_a, .timestamp_b => blk: {
                bus.fail_timestamp_at = if (failure == .timestamp_a) 1 else 2;
                break :blk .timestamp_io;
            },
            .status => blk: {
                bus.fail_status_at = 3;
                break :blk .fifo_status_io;
            },
        };

        var out: [1]IMU.Frame = undefined;
        if (reason == .timestamp_io) {
            try std.testing.expectError(error.Timeout, imu.service(&out));
            try std.testing.expectEqual(@as(u16, 1), dev.service_reasons.get(reason));
            try std.testing.expectEqual(@as(u16, frame_words), bus.words);
            try std.testing.expect(!dev.pending_loss);
            continue;
        }
        const report = try imu.service(&out);
        try std.testing.expect(report.frames == 0 and report.lost_since_last and report.more);
        try std.testing.expectEqual(@as(u16, 1), dev.service_reasons.get(reason));
        try std.testing.expectEqual(@as(u16, 1), dev.service_reasons.get(.deferred_error));
        try std.testing.expectEqual(@as(?IMU.Error, error.Timeout), dev.take_deferred_error());
        try std.testing.expectEqual(@as(?IMU.Error, null), dev.take_deferred_error());
    }
}

test "LSM6DS3TR-C defers a source timeout only after reportable discards" {
    for ([_]enum { settling, realignment, rejected }{ .settling, .realignment, .rejected }) |discard| {
        var bus: FifoTestBus = .{};
        var dev = LSM6DS3TR_C.Stream(1).create(.{
            .bus = bus.device(),
            .address = @fromBackingInt(0x6a),
        }, bus.clock.clock_device(), null, 400_000, 18);
        const imu = dev.imu();
        try imu.init();
        _ = try imu.configure(.{ .rate_mhz = 104_000, .accel_range_g = 2, .gyro_range_dps = 250, .batch_frames = 1 });
        try imu.start(.{ .stream = true });
        dev.skip_first = false;
        bus.words = if (discard == .rejected) 2 * frame_words else frame_words;
        bus.pattern = if (discard == .realignment) 1 else 0;
        bus.wrong_pattern = discard == .rejected;
        bus.fail_embedded_read = true;

        var out: [1]IMU.Frame = undefined;
        if (discard == .settling) {
            try std.testing.expectError(error.Timeout, imu.service(&out));
            try std.testing.expectEqual(@as(u16, 1), dev.service_reasons.get(.settling));
            try std.testing.expectEqual(@as(?IMU.Error, null), dev.take_deferred_error());
            continue;
        }
        const report = try imu.service(&out);
        try std.testing.expect(report.frames == 0 and report.lost_since_last and report.more);
        try std.testing.expectEqual(@as(?u32, null), report.lost_frames);
        try std.testing.expectEqual(@as(u16, 1), dev.service_reasons.get(.event_source_io));
        try std.testing.expectEqual(@as(u16, 1), dev.service_reasons.get(.deferred_error));
        try std.testing.expectError(error.Timeout, imu.service(&out));
    }
}

test "LSM6DS3TR-C trailing loss is unknown after a valid frame prefix" {
    for ([_]bool{ false, true }) |fault_after_prefix| {
        var bus: FifoTestBus = .{};
        var dev = LSM6DS3TR_C.Stream(2).create(.{
            .bus = bus.device(),
            .address = @fromBackingInt(0x6a),
        }, bus.clock.clock_device(), null, 400_000, frame_bytes);
        const imu = dev.imu();
        try imu.init();
        _ = try imu.configure(.{ .rate_mhz = 104_000, .accel_range_g = 2, .gyro_range_dps = 250, .batch_frames = 2 });
        try imu.start(.{ .stream = true });
        bus.clock.elapse_time(200_000);
        bus.ticks = @intCast(dev.settle_ticks);
        var out: [2]IMU.Frame = undefined;
        const startup = try serve_burst(&bus, imu, &out, 5);
        try std.testing.expect(startup.published == 4 and dev.retained_count == 0);

        if (fault_after_prefix) {
            // The second burst consumed its words but its validation read failed.
            bus.words = 2 * frame_words;
            bus.fail_status_at = bus.status_reads + 5;
        } else {
            // The final snapshot observed a new overrun after publishing.
            bus.words = frame_words;
            bus.transient_overrun_at = bus.status_reads + 4;
        }
        const report = try imu.service(&out);
        try std.testing.expectEqual(@as(usize, 1), report.frames);
        try std.testing.expect(!out[0].flags.gap_before);
        try std.testing.expect(report.lost_since_last and report.more and !report.drained);
        try std.testing.expectEqual(@as(?u32, null), report.lost_frames);
        if (fault_after_prefix) try std.testing.expectError(error.Timeout, imu.service(&out));
    }
}

const Burst = struct { published: usize = 0, first: ?IMU.Frame = null, first_lost: ?u32 = 0, lost: bool = false, last_host: u64 = 0, hosts: [8]u64 = @splat(0) };

fn serve_burst(bus: *FifoTestBus, imu: IMU, out: []IMU.Frame, frames: u16) !Burst {
    bus.words = frames * frame_words;
    var burst: Burst = .{};
    var services: usize = 0;
    var full = false;
    // A full output can leave decoded frames retained, so serve again until one falls short.
    while (bus.words != 0 or full) : (services += 1) {
        try std.testing.expect(services < 8);
        const result = try imu.service(out);
        full = result.frames == out.len;
        burst.lost = burst.lost or result.lost_since_last;
        if (result.frames == 0) continue;
        if (burst.first == null) {
            burst.first = out[0];
            burst.first_lost = result.lost_frames;
        }
        for (out[0..result.frames], burst.published..) |frame, index| {
            if (index < burst.hosts.len) burst.hosts[index] = frame.timestamp_us;
        }
        burst.published += result.frames;
        burst.last_host = out[result.frames - 1].timestamp_us;
    }
    return burst;
}

fn seed_settled_cadence(bus: *FifoTestBus, imu: IMU, first: u24, period: u24) !void {
    var ticks: [72]u24 = undefined;
    for (&ticks, 0..) |*tick, index| tick.* = first -% @as(u24, @intCast(ticks.len - index)) * period;
    var out: [8]IMU.Frame = undefined;
    var published: usize = 0;
    var start: usize = 0;
    while (start < ticks.len) : (start += 8) {
        bus.replay = ticks[start..][0..8];
        bus.words = 8 * frame_words;
        const result = try imu.service(&out);
        try std.testing.expect(!result.lost_since_last);
        published += result.frames;
    }
    bus.replay = null;
    try std.testing.expectEqual(ticks.len, published);
}

fn seed_fifo_cadence(bus: *FifoTestBus, imu: IMU, first: u24, period: u24) !void {
    const prefix = [_]u24{ first -% (4 * period), first -% (3 * period), first -% (2 * period), first -% period };
    bus.replay = &prefix;
    defer bus.replay = null;
    var out: [8]IMU.Frame = undefined;
    // Serve the burst until every seed frame is published; a small batch takes several services.
    bus.words = prefix.len * frame_words;
    var published: usize = 0;
    var services: usize = 0;
    while (published < prefix.len) : (services += 1) {
        try std.testing.expect(services < 8);
        const result = try imu.service(&out);
        try std.testing.expect(!result.lost_since_last);
        published += result.frames;
    }
    try std.testing.expectEqual(prefix.len, published);
}

test "LSM6DS3TR-C repairs captured isolated timestamps and waits across bursts" {
    const sequences = [_][8]u24{
        .{ 4725113, 4725248, 4725893, 4726283, 4726673, 4727064, 4727454, 4727844 },
        .{ 9424249, 9424384, 9425030, 9425420, 9425810, 9426200, 9426590, 9426980 },
        .{ 5972858, 5972992, 5973638, 5974027, 5974417, 5974808, 5975197, 5975587 },
    };
    const captured_words = [_][72]u16{
        .{ 0x002f, 0xff09, 0xfffd, 0xfedb, 0xfe36, 0x4200, 0x4819, 0x7903, 0x0000, 0x0031, 0xfef9, 0x0006, 0xfec6, 0xfe2c, 0x41dd, 0x481a, 0x0003, 0x0000, 0x0030, 0xfefd, 0x0008, 0xfed9, 0xfe3b, 0x41ea, 0x481c, 0x8503, 0x0000, 0x002f, 0xfeff, 0x000c, 0xfecb, 0xfe24, 0x41d3, 0x481e, 0x0b03, 0x0000, 0x002f, 0xff01, 0x0008, 0xfed9, 0xfe30, 0x41e5, 0x481f, 0x9103, 0x0000, 0x0032, 0xfefd, 0x000a, 0xfed7, 0xfe26, 0x41f1, 0x4821, 0x1803, 0x0000, 0x0033, 0xfefd, 0x0007, 0xfedb, 0xfe33, 0x41f0, 0x4822, 0x9e03, 0x0000, 0x0031, 0xfeff, 0x0006, 0xfedf, 0xfe38, 0x41e0, 0x4824, 0x2403, 0x0000 },
        .{ 0x0031, 0xff02, 0xfffe, 0xfed6, 0xfe30, 0x41e8, 0x8fcd, 0x7903, 0x0000, 0x0035, 0xfef7, 0x0007, 0xfed5, 0xfe2d, 0x41e6, 0x8fce, 0x0003, 0x0000, 0x002f, 0xfefa, 0x000d, 0xfed3, 0xfe2c, 0x41dd, 0x8fd0, 0x8603, 0x0000, 0x002e, 0xfef9, 0x000e, 0xfece, 0xfe35, 0x41eb, 0x8fd2, 0x0c03, 0x0000, 0x0032, 0xfefb, 0x0004, 0xfee0, 0xfe2e, 0x41ed, 0x8fd3, 0x9203, 0x0000, 0x002f, 0xfefd, 0x0006, 0xfed7, 0xfe2d, 0x41e0, 0x8fd5, 0x1803, 0x0000, 0x002e, 0xff01, 0x0007, 0xfed8, 0xfe26, 0x41e0, 0x8fd6, 0x9e03, 0x0000, 0x0031, 0xfefe, 0x000b, 0xfeda, 0xfe34, 0x41fb, 0x8fd8, 0x2403, 0x0000 },
        .{ 0x002f, 0xff03, 0x0008, 0x0011, 0xfe5a, 0x41e0, 0x5b23, 0x7a04, 0x0000, 0x0033, 0xfef6, 0x000a, 0x0003, 0xfe57, 0x41ec, 0x5b24, 0x0004, 0x0000, 0x0032, 0xfeff, 0x000d, 0x000b, 0xfe56, 0x41dd, 0x5b26, 0x8604, 0x0000, 0x0030, 0xfefb, 0x000c, 0x000f, 0xfe54, 0x41e7, 0x5b28, 0x0b04, 0x0000, 0x002d, 0xfefc, 0x0007, 0x000d, 0xfe4f, 0x41dc, 0x5b29, 0x9104, 0x0000, 0x002c, 0xfefc, 0x000c, 0x000e, 0xfe52, 0x41df, 0x5b2b, 0x1804, 0x0000, 0x002e, 0xfefc, 0x0008, 0x000e, 0xfe51, 0x41e3, 0x5b2c, 0x9d04, 0x0000, 0x002f, 0xfefc, 0x0005, 0x000d, 0xfe52, 0x41df, 0x5b2e, 0x2304, 0x0000 },
    };
    for (sequences, captured_words) |ticks, raw_words| {
        for ([_]usize{ 8, 2, 3 }) |burst_frames| {
            var bus: FifoTestBus = .{};
            var dev = LSM6DS3TR_C.Stream(8).create(.{
                .bus = bus.device(),
                .address = @fromBackingInt(0x6a),
            }, bus.clock.clock_device(), null, 400_000, 144);
            const imu = dev.imu();
            try imu.init();
            _ = try imu.configure(.{ .rate_mhz = 104_000, .accel_range_g = 2, .gyro_range_dps = 250, .batch_frames = 8 });
            try imu.start(.{ .stream = true });
            bus.clock.elapse_time(@as(u64, ticks[7]) * 25 + 200_000);
            dev.skip_first = false;
            dev.settle_ticks = 0;
            try seed_fifo_cadence(&bus, imu, ticks[0], 390);
            bus.replay_words = &raw_words;
            bus.words = @intCast(burst_frames * frame_words);
            var out: [8]IMU.Frame = undefined;
            const first = try imu.service(&out);
            try std.testing.expect(!first.lost_since_last);
            try std.testing.expectEqual(@as(i32, raw_words[0]), out[0].gyro[0]);
            if (burst_frames != 8) {
                try std.testing.expectEqual(@as(usize, 1), first.frames);
                try std.testing.expect(!first.drained);
                const waiting = try imu.service(&out);
                try std.testing.expect(!waiting.drained and !waiting.more);
                bus.words = @intCast((8 - burst_frames) * frame_words);
                const second = try imu.service(&out);
                try std.testing.expectEqual(@as(usize, 7), second.frames);
                try std.testing.expect(!second.lost_since_last);
                try std.testing.expectEqual(@as(?u32, 0), second.lost_frames);
                try std.testing.expectEqual(@as(u64, (ticks[2] - ticks[0] - 390) * 25), out[1].timestamp_us - out[0].timestamp_us);
            } else {
                try std.testing.expectEqual(@as(usize, 8), first.frames);
                try std.testing.expectEqual(@as(?u32, 0), first.lost_frames);
                try std.testing.expectEqual(@as(u64, 390 * 25), out[1].timestamp_us - out[0].timestamp_us);
            }
            try std.testing.expectEqual(@as(u32, 1), dev.repaired_timestamps);
            try std.testing.expectEqual(@as(u64, ticks[7] - ticks[0] + 1560), dev.run_cadence.ticks);
            try std.testing.expectEqual(@as(u64, 11), dev.run_cadence.intervals);
            try std.testing.expect(dev.rejection == null);
            try std.testing.expectEqual(@as(u32, 390), (dev.period_q8.? + 128) / 256);
        }
    }
}

test "LSM6DS3TR-C repairs the captured carry with a nonzero low byte" {
    const ticks = [_]u24{ 9401453, 9401843, 9402233, 9402420, 9403014, 9403404, 9403794, 9404184 };
    const prefix_frames = 3;
    for ([_]usize{ 8, 4, 5 }) |burst_frames| {
        var bus: FifoTestBus = .{};
        var dev = LSM6DS3TR_C.Stream(8).create(.{
            .bus = bus.device(),
            .address = @fromBackingInt(0x6a),
        }, bus.clock.clock_device(), null, 400_000, 144);
        const imu = dev.imu();
        try imu.init();
        _ = try imu.configure(.{ .rate_mhz = 104_000, .accel_range_g = 2, .gyro_range_dps = 250, .batch_frames = 8 });
        try imu.start(.{ .stream = true });
        bus.clock.elapse_time(@as(u64, ticks[7]) * 25 + 200_000);
        dev.skip_first = false;
        dev.settle_ticks = 0;
        try seed_fifo_cadence(&bus, imu, ticks[0], 390);
        bus.replay = &ticks;
        bus.words = @intCast(burst_frames * frame_words);
        // Every service call needs capacity for the configured batch.
        var storage: [ticks.len + prefix_frames]IMU.Frame = undefined;
        const out = storage[0..ticks.len];
        const first = try imu.service(out);
        try std.testing.expectEqual(@as(?StreamDevice(8).ServiceReason, null), if (dev.rejection) |rejection| rejection.reason else null);
        try std.testing.expect(!first.lost_since_last);
        try std.testing.expectEqual(@as(?u32, 0), first.lost_frames);
        if (burst_frames == 8) {
            try std.testing.expectEqual(out.len, first.frames);
        } else {
            try std.testing.expectEqual(@as(usize, prefix_frames), first.frames);
            try std.testing.expectEqual(burst_frames - first.frames, dev.retained_count);
            try std.testing.expect(!first.drained);
            try std.testing.expectEqual(@as(u32, 0), dev.repaired_timestamps);
            const waiting = try imu.service(storage[prefix_frames..]);
            try std.testing.expect(!waiting.drained and !waiting.more);
            try std.testing.expectEqual(@as(usize, 0), waiting.frames);
            bus.words = @intCast((ticks.len - burst_frames) * frame_words);
            const second = try imu.service(storage[prefix_frames..]);
            try std.testing.expectEqual(out.len - first.frames, second.frames);
            try std.testing.expect(!second.lost_since_last);
            try std.testing.expectEqual(@as(?u32, 0), second.lost_frames);
        }
        for (out) |frame| try std.testing.expect(!frame.flags.gap_before);
        try std.testing.expectEqual(@as(u64, 390 * 25), out[3].timestamp_us - out[2].timestamp_us);
        try std.testing.expectEqual(@as(u64, 391 * 25), out[4].timestamp_us - out[3].timestamp_us);
        try std.testing.expectEqual(@as(u32, 1), dev.repaired_timestamps);
        try std.testing.expect(dev.rejection == null);
        try std.testing.expectEqual(@as(u32, 390), (dev.period_q8.? + 128) / 256);
    }
}

test "LSM6DS3TR-C rejects consecutive or uncorroborated timestamp outliers" {
    const Case = struct { ticks: [4]u24, rate_mhz: u32 = 104_000, period: ?u32 = 389 };
    for ([_]Case{
        .{ .ticks = .{ 5000, 5001, 5002, 6170 } },
        .{ .ticks = .{ 4725113, 0x481934, 4725893, 4726283 } }, // Wrong upper bytes for the carry.
        .{ .ticks = .{ 5002, 5121, 5782, 6172 } }, // No carry boundary within tolerance of the prediction.
        .{ .ticks = .{ 4725113, 0x481a01, 4726283, 4726673 } }, // Tear followed by a missing frame.
        // Three periods reach the ordinary window's inclusive upper bound.
        .{ .ticks = .{ 0x4819df, 0x481a01, 0x481c1f, 0x481cdf }, .rate_mhz = 208_000, .period = 192 },
        // The previous carry fits the ordinary window at this rate.
        .{ .ticks = .{ 0x4817fd, 0x481934, 0x481e01, 0x482103 }, .rate_mhz = 52_000, .period = 770 },
        // A second outlier can look like a valid neighbour under the ordinary window.
        .{ .ticks = .{ 0x481a9e, 0x481a34, 0x481b91, 0x481bc1 }, .rate_mhz = 416_000, .period = 97 },
        .{ .ticks = .{ 5000, 6000, 5700, 6170 } },
        // A carry candidate fits the prediction and the next frame, but the
        // successor is off its predicted tick, so this is not a tear.
        .{ .ticks = .{ 4725113, 4725248, 4725893, 4725894 } },
    }) |case| {
        var bus: FifoTestBus = .{};
        var dev = LSM6DS3TR_C.Stream(8).create(.{
            .bus = bus.device(),
            .address = @fromBackingInt(0x6a),
        }, bus.clock.clock_device(), null, 400_000, 144);
        const imu = dev.imu();
        try imu.init();
        const applied = try imu.configure(.{ .rate_mhz = case.rate_mhz, .accel_range_g = 2, .gyro_range_dps = 250, .batch_frames = 8 });
        try std.testing.expectEqual(case.rate_mhz, applied.rate_mhz);
        try imu.start(.{ .stream = true });
        bus.clock.elapse_time(300_000);
        dev.skip_first = false;
        dev.settle_ticks = 0;
        if (case.period) |period| try seed_fifo_cadence(&bus, imu, case.ticks[0], @intCast(period));
        bus.replay = &case.ticks;
        bus.words = 4 * frame_words;
        var out: [8]IMU.Frame = undefined;
        const result = try imu.service(&out);
        try std.testing.expect(result.lost_since_last);
        try std.testing.expectEqual(@as(u32, 0), dev.repaired_timestamps);
        try std.testing.expectEqual(StreamDevice(8).ServiceReason.cadence, dev.rejection.?.reason);
        try std.testing.expectEqual(@as(usize, 1), dev.rejection.?.index);
    }
}

test "LSM6DS3TR-C repairs low-byte carry, middle-byte carry and timestamp wrap" {
    for ([_][4]u24{
        .{ 4725113, 4725249, 4725893, 4726283 },
        .{ 0x12fe7a, 0x12ff00, 0x130186, 0x13030c },
        .{ 0xfffe7a, 0xffff00, 0x000186, 0x00030c },
    }) |ticks| {
        var bus: FifoTestBus = .{};
        var dev = LSM6DS3TR_C.Stream(8).create(.{
            .bus = bus.device(),
            .address = @fromBackingInt(0x6a),
        }, bus.clock.clock_device(), null, 400_000, 144);
        const imu = dev.imu();
        try imu.init();
        _ = try imu.configure(.{ .rate_mhz = 104_000, .accel_range_g = 2, .gyro_range_dps = 250, .batch_frames = 8 });
        try imu.start(.{ .stream = true });
        bus.clock.elapse_time((@as(u64, ticks[0]) + 1170) * 25 + 200_000);
        dev.skip_first = false;
        dev.settle_ticks = 0;
        try seed_fifo_cadence(&bus, imu, ticks[0], 390);
        bus.replay = &ticks;
        bus.words = 4 * frame_words;
        var out: [8]IMU.Frame = undefined;
        const result = try imu.service(&out);
        try std.testing.expect(!result.lost_since_last);
        try std.testing.expectEqual(@as(?u32, 0), result.lost_frames);
        try std.testing.expectEqual(@as(usize, 4), result.frames);
        for (out[0..result.frames]) |frame| try std.testing.expect(!frame.flags.gap_before);
        try std.testing.expectEqual(@as(u64, 390 * 25), out[1].timestamp_us - out[0].timestamp_us);
        try std.testing.expectEqual(@as(u32, 1), dev.repaired_timestamps);
        try std.testing.expect(dev.rejection == null);
    }
}

test "LSM6DS3TR-C validated repair output drains without new FIFO data" {
    for ([_]u16{ 1, 2 }) |batch| {
        var bus: FifoTestBus = .{};
        var dev = LSM6DS3TR_C.Stream(8).create(.{
            .bus = bus.device(),
            .address = @fromBackingInt(0x6a),
        }, bus.clock.clock_device(), null, 400_000, 144);
        const imu = dev.imu();
        try imu.init();
        _ = try imu.configure(.{ .rate_mhz = 104_000, .accel_range_g = 2, .gyro_range_dps = 250, .batch_frames = batch });
        try imu.start(.{ .stream = true });
        bus.clock.elapse_time(120_000_000);
        dev.skip_first = false;
        dev.settle_ticks = 0;
        try seed_fifo_cadence(&bus, imu, 4725113, 390);
        bus.replay = &.{ 4725113, 4725248, 4725893, 4726283 };
        bus.words = 4 * frame_words;
        var storage: [2]IMU.Frame = undefined;
        const out = storage[0..batch];
        var total: usize = 0;
        var finished = false;
        var previous: ?u64 = null;
        for (0..10) |_| {
            const reads = bus.status_reads;
            const had_ready = dev.ready_count != 0;
            const result = try imu.service(out);
            if (had_ready) try std.testing.expectEqual(reads, bus.status_reads);
            try std.testing.expect(!result.lost_since_last);
            try std.testing.expectEqual(@as(?u32, 0), result.lost_frames);
            if (dev.ready_count != 0) try std.testing.expect(result.more and !result.drained);
            for (out[0..result.frames]) |frame| {
                try std.testing.expect(!frame.flags.gap_before);
                if (previous) |last| try std.testing.expectEqual(@as(u64, 9750), frame.timestamp_us - last);
                previous = frame.timestamp_us;
            }
            total += result.frames;
            if (result.drained) {
                try std.testing.expect(!result.more);
                finished = true;
                break;
            }
        }
        try std.testing.expect(finished);
        try std.testing.expectEqual(@as(usize, 4), total);
        try std.testing.expectEqual(@as(u32, 1), dev.repaired_timestamps);
        try std.testing.expectEqual(@as(usize, 0), dev.ready_count);
        try std.testing.expectEqual(@as(usize, 0), dev.retained_count);
        try imu.stop();
    }
}

test "LSM6DS3TR-C latched single tap follows AN5130 section 5.5.4" {
    var bus: FifoTestBus = .{};
    var dev = LSM6DS3TR_C.Stream(1).create(.{
        .bus = bus.device(),
        .address = @fromBackingInt(0x6a),
    }, bus.clock.clock_device(), null, 400_000, 18);
    const imu = dev.imu();
    try imu.init();
    _ = try imu.configure(.{ .rate_mhz = 416_000, .accel_range_g = 2, .gyro_range_dps = null, .batch_frames = 0 });
    try imu.configure_events(.{
        .enabled = .{ .single_tap = true },
        .tap_threshold_mg = 500,
        .tap_shock_ms = 20,
        .tap_quiet_ms = 10,
    });
    try imu.start(.{ .stream = false });
    // AN5130 Rev 1 §5.5.4, DS DocID030071 Rev 3 §§9.11, 9.16,
    // 9.75–9.81. Configure before power-up per the idle-phase contract.
    try std.testing.expect(!bus.embedded_write_while_on);
    try std.testing.expectEqual(@as(u8, 0x60), bus.registers[0x10]);
    try std.testing.expectEqual(@as(u8, 0), bus.registers[0x15] & 0x10); // high performance
    try std.testing.expectEqual(@as(u8, 0x8f), bus.registers[0x58]); // 8e plus LIR
    // 500 mg / (2 g / 32) = 8, rather than example's 562.5 mg = 9.
    // Leave D4D_EN clear: no request to disable Z in orientation detection.
    try std.testing.expectEqual(@as(u8, 0x08), bus.registers[0x59]);
    // 20/10 ms rounded up at the driver's fast-side ODR bound: 2/2.
    // Example uses shock=2, quiet=1; DUR is unused for single tap.
    try std.testing.expectEqual(@as(u8, 0x0a), bus.registers[0x5a]);
    try std.testing.expectEqual(@as(u8, 0), bus.registers[0x5b]);
    // 40 routes single tap; 08 additionally enables latching (§5.5.1).
    try std.testing.expectEqual(@as(u8, 0x48), bus.registers[0x5e]);
    try std.testing.expectEqual(@as(u8, 0), bus.registers[0x0d]);
    try std.testing.expectEqual(@as(u8, 0), bus.registers[0x19]);
    bus.tap = 0x64; // TAP_IA, SINGLE_TAP, X_TAP (DS §9.25).
    imu.interrupt();
    _ = try imu.service(&.{});
    const event = imu.next_event().?;
    try std.testing.expect(event == .tap);
    try std.testing.expectEqual(IMU.Axis.x, event.tap.axis);
    try std.testing.expect(!event.tap.double);
    try std.testing.expect(imu.next_event() == null);
}

test "LSM6DS3TR-C retained and fault-created accounting precedes zero-frame service errors" {
    for (0..3) |kind| {
        var bus: FifoTestBus = .{};
        var dev = LSM6DS3TR_C.Stream(1).create(.{ .bus = bus.device(), .address = @fromBackingInt(0x6a) }, bus.clock.clock_device(), null, 400_000, frame_bytes);
        const imu = dev.imu();
        try imu.init();
        _ = try imu.configure(.{ .rate_mhz = 104_000, .accel_range_g = 2, .gyro_range_dps = 250, .batch_frames = 1 });
        try imu.start(.{ .stream = true });
        if (kind == 0) dev.pending_loss = true;
        if (kind == 1) dev.dropped = 2;
        if (kind == 2) dev.retained_count = 1;
        bus.fail_identity = true;
        var out: [1]IMU.Frame = undefined;
        const report = try imu.service(&out);
        try std.testing.expect(report.frames == 0 and report.more and !report.drained);
        try std.testing.expectEqual(kind != 1, report.lost_since_last);
        try std.testing.expectEqual(@as(u16, if (kind == 1) 2 else 0), report.dropped_events);
        try std.testing.expectError(error.Timeout, imu.service(&out));
        try std.testing.expect(!dev.pending_loss and dev.dropped == 0);
    }
}

fn start_cadence_replay(bus: *FifoTestBus, rate_mhz: u32, end_tick: u24) !StreamDevice(8) {
    var dev = StreamDevice(8).create(.{ .bus = bus.device(), .address = @fromBackingInt(0x6a) }, bus.clock.clock_device(), null, 400_000, 8 * frame_bytes);
    const imu = dev.imu();
    try imu.init();
    _ = try imu.configure(.{ .rate_mhz = rate_mhz, .accel_range_g = 2, .gyro_range_dps = 250, .batch_frames = 8 });
    try imu.start(.{ .stream = true });
    bus.clock.elapse_time(@as(u64, end_tick) * TimeSync.tick_us + 200_000);
    dev.skip_first = false;
    dev.settle_ticks = 0;
    return dev;
}

fn replay_cadence(bus: *FifoTestBus, imu: IMU, ticks: []const u24, out: []IMU.Frame) !IMU.Serviced {
    bus.replay = ticks;
    defer bus.replay = null;
    bus.words = @intCast(ticks.len * frame_words);
    return imu.service(out);
}

const TearSweep = struct {
    rate: u32,
    twice_period: u24,
    later_carry: u24,

    fn offset(self: TearSweep, frame: u24) u24 {
        return (frame * self.twice_period + 1) / 2;
    }
};

const tear_sweeps = [_]TearSweep{
    .{ .rate = 104_000, .twice_period = 779, .later_carry = 23 },
    .{ .rate = 52_000, .twice_period = 1539, .later_carry = 170 },
    .{ .rate = 208_000, .twice_period = 385, .later_carry = 125 },
    .{ .rate = 416_000, .twice_period = 193, .later_carry = 61 },
};

fn exercise_steady_tear(case: TearSweep, low: u8, split: usize) !void {
    const carry: u24 = 0x10000;
    var bus: FifoTestBus = .{};
    var dev = try start_cadence_replay(&bus, case.rate, carry + case.offset(case.later_carry + 2));
    const imu = dev.imu();
    var out: [8]IMU.Frame = undefined;
    const before = [_]u24{ carry - case.offset(4), carry - case.offset(3), carry - case.offset(2), carry - case.offset(1) };
    const seed = try replay_cadence(&bus, imu, &before, &out);
    try std.testing.expectEqual(before.len, seed.frames);
    try std.testing.expectEqual(before[3], dev.anchor.?.tick);
    const first_host = out[3].timestamp_us;
    const predicted = before[3] + @as(u24, @intCast((dev.period_q8.? + 128) / 256));
    const tolerance = period_tolerance((dev.period_q8.? + 128) / 256);
    const prediction_error = @abs(tick_delta(predicted, carry));
    try std.testing.expect(prediction_error <= 1);

    const torn = [_]u24{ (carry - 256) | low, carry + case.offset(1), carry + case.offset(2) };
    const first = try replay_cadence(&bus, imu, torn[0..split], &out);
    try std.testing.expect(!first.lost_since_last);
    var published_host: u64 = undefined;
    if (first.frames != 0) {
        published_host = out[0].timestamp_us;
    } else {
        try std.testing.expectEqual(split, dev.retained_count);
    }
    if (split != torn.len) {
        const second = try replay_cadence(&bus, imu, torn[split..], &out);
        try std.testing.expect(!second.lost_since_last);
        try std.testing.expectEqual(torn.len, first.frames + second.frames);
        if (first.frames == 0) published_host = out[0].timestamp_us;
    } else {
        try std.testing.expectEqual(torn.len, first.frames);
    }
    const published = before[3] + @as(u24, @intCast((published_host - first_host) / TimeSync.tick_us));
    try std.testing.expect(@abs(tick_delta(published, carry)) <= tolerance + prediction_error);
    const repaired = @abs(tick_delta(torn[0], predicted)) > tolerance;
    try std.testing.expectEqual(@as(u32, @intFromBool(repaired)), dev.repaired_timestamps);
    if (!repaired) {
        try std.testing.expectEqual(torn[0], published);
        try std.testing.expect(@abs(tick_delta(published, predicted)) <= tolerance);
    }

    for (3..case.later_carry) |index| {
        const good = try replay_cadence(&bus, imu, &.{carry + case.offset(@intCast(index))}, &out);
        try std.testing.expectEqual(@as(usize, 1), good.frames);
        try std.testing.expect(!good.lost_since_last);
    }
    const later = carry + case.offset(case.later_carry);
    try std.testing.expectEqual(@as(u24, 255), later & 0xff);
    const next_tear = [_]u24{
        (later & 0xffff00) | (if (low == 0) @as(u24, 0x34) else 0),
        carry + case.offset(case.later_carry + 1),
        carry + case.offset(case.later_carry + 2),
    };
    const following = try replay_cadence(&bus, imu, &next_tear, &out);
    try std.testing.expectEqual(next_tear.len, following.frames);
    try std.testing.expect(!following.lost_since_last);
    try std.testing.expectEqual(@as(u32, @intFromBool(repaired)) + 1, dev.repaired_timestamps);
    try std.testing.expectEqual(@as(usize, 0), bus.resets);
}

test "LSM6DS3TR-C validates every torn low byte in whole and split steady cadence bursts" {
    for (tear_sweeps) |case| {
        for (0..256) |low| {
            for ([_]usize{ 1, 2, 3 }) |split|
                try exercise_steady_tear(case, @intCast(low), split);
        }
        const tolerance = period_tolerance((case.twice_period + 1) / 2);
        for ([_]u32{ tolerance - 1, tolerance, tolerance + 1 }) |distance|
            try exercise_steady_tear(case, @intCast(256 - distance), 3);
    }
}

test "LSM6DS3TR-C keeps corroborating steady carry-zone cadence and gradual drift" {
    for ([_]struct { rate: u32, hundredths: u32, ramp: u32 }{
        .{ .rate = 52_000, .hundredths = 76800, .ramp = 0 },
        .{ .rate = 52_000, .hundredths = 76802, .ramp = 0 },
        .{ .rate = 104_000, .hundredths = 38750, .ramp = 0 },
        .{ .rate = 104_000, .hundredths = 38750, .ramp = 387 },
    }) |case| {
        var bus: FifoTestBus = .{};
        var dev = try start_cadence_replay(&bus, case.rate, 0x4000);
        const imu = dev.imu();
        const frames = 4096;
        var position: u64 = 0x4000 * 100 * frames;
        var out: [8]IMU.Frame = undefined;
        for (0..frames) |index| {
            const tick: u24 = @intCast(position / (100 * frames));
            const host = @as(u64, tick) * TimeSync.tick_us + 200_000;
            bus.clock.elapse_time(host -| dev.now());
            const result = try replay_cadence(&bus, imu, &.{tick}, &out);
            try std.testing.expectEqual(@as(usize, switch (index) {
                0, 1 => 0,
                2 => 1,
                3 => 3,
                else => 1,
            }), result.frames);
            try std.testing.expect(!result.lost_since_last);
            if (index >= 3) {
                try std.testing.expect(dev.period_q8 != null);
                try std.testing.expect(dev.anchor.?.frames <= 4);
            }
            position += @as(u64, case.hundredths) * frames + case.ramp * index;
        }
        try std.testing.expectEqual(@as(u64, frames - 1), dev.longest_cadence.intervals);
        try std.testing.expectEqual(@as(u32, 0), dev.repaired_timestamps);
    }
}

test "LSM6DS3TR-C repairs an isolated carry tear during a 104 Hz period ramp" {
    const frames = 24;
    const scale = 100 * frames;
    var position: u64 = 69_542 * scale + 70 * frames;
    var ticks: [frames]u24 = undefined;
    // Start at 383.75 ticks and shorten the period smoothly by about 1%.
    for (&ticks, 0..) |*tick, index| {
        tick.* = @intCast(position / scale);
        position += 38_375 * frames - 383 * index;
    }

    var bus: FifoTestBus = .{};
    var dev = try start_cadence_replay(&bus, 104_000, ticks[0]);
    const imu = dev.imu();
    var out: [8]IMU.Frame = undefined;
    for (ticks[0 .. frames - 3], 0..) |tick, index| {
        const host = @as(u64, tick) * TimeSync.tick_us + 200_000;
        bus.clock.elapse_time(host -| dev.now());
        const result = try replay_cadence(&bus, imu, &.{tick}, &out);
        try std.testing.expectEqual(@as(usize, switch (index) {
            0, 1 => 0,
            2 => 1,
            3 => 3,
            else => 1,
        }), result.frames);
        try std.testing.expect(!result.lost_since_last);
    }

    // At the carry, the second successor (78328) is seven ticks from the
    // Q8 projection (78335) and eight from the rounded-period projection.
    try std.testing.expectEqual(@as(u24, 77_567), ticks[frames - 3]);
    const torn = ticks[frames - 3] & 0xffff00;
    const end_host = @as(u64, ticks[frames - 1]) * TimeSync.tick_us + 200_000;
    bus.clock.elapse_time(end_host -| dev.now());
    const result = try replay_cadence(&bus, imu, &.{ torn, ticks[frames - 2], ticks[frames - 1] }, &out);
    try std.testing.expect(!result.lost_since_last);
    try std.testing.expectEqual(@as(usize, 3), result.frames);
    try std.testing.expectEqual(@as(u32, 1), dev.repaired_timestamps);
    try std.testing.expectEqual(@as(usize, 0), bus.resets);
}

test "LSM6DS3TR-C keeps the period but anchors again after reset or realignment" {
    const carry: u24 = 0x10000;
    const period: u24 = 768;
    for ([_]bool{ false, true }) |realign| {
        var bus: FifoTestBus = .{};
        var dev = try start_cadence_replay(&bus, 52_000, carry + 8 * period);
        const imu = dev.imu();
        var out: [8]IMU.Frame = undefined;
        try seed_fifo_cadence(&bus, imu, carry, period);
        const q8 = dev.period_q8;
        if (!realign) {
            bus.words = fifo_words;
            try std.testing.expect((try imu.service(&out)).lost_since_last);
            try std.testing.expect(dev.anchor == null);
            try std.testing.expectEqual(q8, dev.period_q8);
        }

        const torn = (carry - 256) | 0x34;
        const ticks = if (realign)
            [_]u24{ torn, carry + period, carry + 2 * period, carry + 3 * period }
        else
            [_]u24{ carry - period, torn, carry + period, carry + 2 * period };
        bus.replay = &ticks;
        bus.words = 4 * frame_words;
        if (realign) {
            bus.pattern = frame_words - 1;
            bus.words += 1;
        }
        const first = try imu.service(&out);
        bus.replay = null;
        // After a reset the first frame is a startup discard; after realignment the last
        // frame is left for the next service. Either way three frames publish.
        try std.testing.expectEqual(@as(usize, 3), first.frames);
        try std.testing.expectEqual(realign, first.lost_since_last);
        try std.testing.expect(out[0].flags.gap_before);
        try std.testing.expectEqual(q8, dev.period_q8);
        try std.testing.expectEqual(@as(u32, 1), dev.repaired_timestamps);
        try std.testing.expectEqual(carry + 2 * period, dev.anchor.?.tick);
        try std.testing.expectEqual(@as(usize, if (realign) 0 else 1), bus.resets);
    }
}

test "LSM6DS3TR-C repairs from one frame past the anchor and preserves loss evidence" {
    const carry: u24 = 0x10000;
    const period: u24 = 768;
    var bus: FifoTestBus = .{};
    var dev = try start_cadence_replay(&bus, 52_000, carry + 18 * period);
    const imu = dev.imu();
    var out: [8]IMU.Frame = undefined;
    try seed_settled_cadence(&bus, imu, carry, period);
    const neutral = try replay_cadence(&bus, imu, &.{carry - 2}, &out);
    try std.testing.expect(neutral.frames == 1 and !neutral.lost_since_last);
    try std.testing.expectEqual(@as(u8, 1), dev.anchor.?.frames);

    // The 0xE0 tear is outside tolerance. A subsequent 0x00 tear also repairs.
    for ([_]u24{ 0xe0, 0x00 }, [_]u24{ 1, 4 }) |low, index| {
        const tick = carry + index * period;
        const result = try replay_cadence(&bus, imu, &.{ (tick - 256) | low, tick + period, tick + 2 * period }, &out);
        try std.testing.expect(result.frames == 3 and !result.lost_since_last);
        try std.testing.expectEqual(tick + 2 * period, dev.anchor.?.tick);
        try std.testing.expectEqual(@as(u32, period * 256), dev.period_q8.?);
    }
    try std.testing.expectEqual(@as(u32, 2), dev.repaired_timestamps);
    const last = dev.last.?;
    try std.testing.expectEqual(@as(?u32, 1), dev.loss_count(last.tick + 2 * period, last.host + 2 * period * TimeSync.tick_us, FollowerSteps.single(period)));
    const cadence = dev.longest_cadence;

    // The first two off-prediction frames pass the window. The next two
    // provide lookahead and have unequal steps, so establishment is still pending.
    const off = [_]u24{
        last.tick + period + 30,
        last.tick + 2 * period + 30,
        last.tick + 3 * period + 60,
        last.tick + 4 * period + 90 + 3,
    };
    const missed = try replay_cadence(&bus, imu, &off, &out);
    try std.testing.expect(missed.frames + dev.retained_count == off.len and !missed.lost_since_last);
    try std.testing.expect(dev.period_q8 == null and dev.anchor == null);
    try std.testing.expectEqual(cadence, dev.longest_cadence);
    const after_clear = dev.last.?;
    try std.testing.expectEqual(@as(?u32, null), dev.loss_count(after_clear.tick + 2 * period, after_clear.host + 2 * period * TimeSync.tick_us, FollowerSteps.single(period)));
}

test "LSM6DS3TR-C reports a missing frame at every admitted stream rate" {
    for (rates) |rate| {
        var bus: FifoTestBus = .{};
        var dev = StreamDevice(64).create(.{ .bus = bus.device(), .address = @fromBackingInt(0x6a) }, bus.clock.clock_device(), null, 400_000, 64 * frame_bytes);
        const imu = dev.imu();
        try imu.init();
        const applied = imu.configure(.{ .rate_mhz = rate, .accel_range_g = 2, .gyro_range_dps = 250, .batch_frames = 64 });
        // Even with no fixed transaction overhead these rates exceed the
        // stream's half-bus bandwidth budget at 400 kHz.
        if (rate >= 833_000) {
            try std.testing.expectError(error.InvalidConfig, applied);
            continue;
        }
        _ = try applied;
        try imu.start(.{ .stream = true });
        bus.clock.elapse_time(1_000_000);
        dev.skip_first = false;
        dev.settle_ticks = 0;
        var out: [64]IMU.Frame = undefined;
        const p: u24 = @intCast(40_000_000 / rate);
        const ticks = [_]u24{ 4096, 4096 + p, 4096 + 2 * p, 4096 + 3 * p };
        const seeded = try replay_cadence(&bus, imu, &ticks, &out);
        try std.testing.expectEqual(ticks.len, seeded.frames);
        try std.testing.expect(dev.anchor != null);
        const result = try replay_cadence(&bus, imu, &.{ 4096 + 5 * p, 4096 + 6 * p, 4096 + 7 * p }, &out);
        try std.testing.expect(result.lost_since_last and result.frames == 0);
        try std.testing.expectEqual(StreamDevice(64).ServiceReason.cadence, dev.rejection.?.reason);
        try std.testing.expectEqual(@as(u32, p / 2), dev.rejection.?.lower);
        try std.testing.expectEqual(@as(u32, 3 * p / 2), dev.rejection.?.upper);
        try std.testing.expectEqual(@as(u32, 0), dev.repaired_timestamps);
    }
}

test "LSM6DS3TR-C tight 388/389 carry tear leaves cadence intact" {
    var bus: FifoTestBus = .{};
    const carry: u24 = 0x10000;
    var dev = try start_cadence_replay(&bus, 104_000, carry + 3 * 389);
    const imu = dev.imu();
    var out: [8]IMU.Frame = undefined;
    const prefix = [_]u24{ carry - 1555, carry - 1166, carry - 777, carry - 389 };
    const seeded = try replay_cadence(&bus, imu, &prefix, &out);
    try std.testing.expectEqual(prefix.len, seeded.frames);
    const period = dev.period_q8;
    const anchor = dev.anchor;
    const result = try replay_cadence(&bus, imu, &.{carry - 2}, &out);
    try std.testing.expect(result.frames == 1 and !result.lost_since_last);
    try std.testing.expectEqual(carry - 2, dev.previous_tick.?);
    try std.testing.expectEqual(period, dev.period_q8);
    try std.testing.expectEqual(anchor.?.tick, dev.anchor.?.tick);
    try std.testing.expectEqual(@as(u8, 1), dev.anchor.?.frames);
}

test "LSM6DS3TR-C reports a missing frame at the end of a drain" {
    var bus: FifoTestBus = .{};
    var dev = try start_cadence_replay(&bus, 104_000, 6170);
    const imu = dev.imu();
    try seed_fifo_cadence(&bus, imu, 5390, 390);

    var out: [8]IMU.Frame = undefined;
    const result = try replay_cadence(&bus, imu, &.{ 5780, 6170 }, &out);
    try std.testing.expect(result.lost_since_last);
    try std.testing.expectEqual(@as(usize, 0), result.frames);
    try std.testing.expectEqual(@as(usize, 0), dev.retained_count);
    try std.testing.expectEqual(StreamDevice(8).ServiceReason.cadence, dev.rejection.?.reason);
}

test "LSM6DS3TR-C reports cadence loss when the available lookahead rules out repair" {
    var bus: FifoTestBus = .{};
    var dev = try start_cadence_replay(&bus, 104_000, 4726283);
    const imu = dev.imu();
    try seed_fifo_cadence(&bus, imu, 4725503, 390);

    var out: [8]IMU.Frame = undefined;
    // The first following frame is one full period late.
    const result = try replay_cadence(&bus, imu, &.{ 4725248, 4726283 }, &out);
    try std.testing.expect(result.lost_since_last);
    try std.testing.expectEqual(@as(usize, 0), result.frames);
    try std.testing.expectEqual(@as(usize, 0), dev.retained_count);
    try std.testing.expectEqual(StreamDevice(8).ServiceReason.cadence, dev.rejection.?.reason);
}

test "LSM6DS3TR-C records the rejected retained timestamp with its lookahead" {
    inline for ([_]u16{ 2, 8 }) |capacity| {
        var bus: FifoTestBus = .{};
        var dev = StreamDevice(capacity).create(.{ .bus = bus.device(), .address = @fromBackingInt(0x6a) }, bus.clock.clock_device(), null, 400_000, capacity * frame_bytes);
        const imu = dev.imu();
        try imu.init();
        _ = try imu.configure(.{ .rate_mhz = 104_000, .accel_range_g = 2, .gyro_range_dps = 250, .batch_frames = capacity });
        try imu.start(.{ .stream = true });
        bus.clock.elapse_time(400_000);
        dev.skip_first = false;
        dev.settle_ticks = 0;
        try seed_fifo_cadence(&bus, imu, 4725503, 390);

        var out: [8]IMU.Frame = undefined;
        const ticks = [_]u24{ 4725248, 4725893, 4725894 };
        const held = try replay_cadence(&bus, imu, ticks[0..2], &out);
        try std.testing.expect(held.frames == 0 and !held.lost_since_last and !held.drained);
        try std.testing.expectEqual(@as(usize, 2), dev.retained_count);
        try std.testing.expect(dev.rejection == null);

        const rejected = try replay_cadence(&bus, imu, ticks[2..], &out);
        try std.testing.expect(rejected.frames == 0 and rejected.lost_since_last);
        const record = dev.rejection.?;
        try std.testing.expectEqual(StreamDevice(capacity).ServiceReason.cadence, record.reason);
        try std.testing.expectEqual(@as(usize, 0), record.index);
        try std.testing.expectEqual(@as(?u24, 4725113), record.previous);
        try std.testing.expectEqual(@as(u32, 195), record.lower);
        try std.testing.expectEqual(@as(u32, 585), record.upper);
        try std.testing.expectEqual(@as(u16, frame_words), record.before.words);
        try std.testing.expectEqual(@as(u16, 0), record.after.words);
        try std.testing.expectEqual(ticks.len * frame_words, record.words);
        for (ticks, 0..) |tick, index|
            try std.testing.expectEqual(tick, decode_frame(record.raw[index * frame_bytes ..][0..frame_bytes]).tick);
    }
}

test "LSM6DS3TR-C records the burst with a transfer integrity fault after retention" {
    for ([_]bool{ false, true }) |overrun| {
        var bus: FifoTestBus = .{};
        var dev = try start_cadence_replay(&bus, 104_000, 4726673);
        const imu = dev.imu();
        try seed_fifo_cadence(&bus, imu, 4725503, 390);
        var out: [8]IMU.Frame = undefined;
        const held = try replay_cadence(&bus, imu, &.{ 4725248, 4725893 }, &out);
        try std.testing.expect(held.frames == 0 and !held.lost_since_last);
        try std.testing.expectEqual(@as(usize, 2), dev.retained_count);
        dev.max_read_bytes = frame_bytes;
        if (overrun) {
            bus.transient_overrun_at = bus.status_reads + 3;
        } else {
            bus.wrong_pattern = true;
        }
        const rejected = try replay_cadence(&bus, imu, &.{ 4726283, 4726673 }, &out);
        try std.testing.expect(rejected.frames == 0 and rejected.lost_since_last);
        try std.testing.expectEqual(@as(usize, 0), dev.retained_count);
        const record = dev.rejection.?;
        try std.testing.expectEqual(if (overrun) StreamDevice(8).ServiceReason.overrun else .pattern, record.reason);
        try std.testing.expectEqual(@as(usize, frame_words), record.words);
        try std.testing.expectEqual(@as(u24, 4726283), decode_frame(record.raw[0..frame_bytes]).tick);
    }
}

test "LSM6DS3TR-C indexes a new rejected frame after validated retained frames" {
    var bus: FifoTestBus = .{};
    var dev = try start_cadence_replay(&bus, 104_000, 4727843);
    const imu = dev.imu();
    try seed_fifo_cadence(&bus, imu, 4725503, 390);
    var out: [8]IMU.Frame = undefined;
    const ticks = [_]u24{ 4725248, 4725893, 4726283, 4727063, 4727453, 4727843 };
    const held = try replay_cadence(&bus, imu, ticks[0..2], &out);
    try std.testing.expect(held.frames == 0 and !held.lost_since_last);
    const rejected = try replay_cadence(&bus, imu, ticks[2..], &out);
    try std.testing.expect(rejected.frames == 3 and rejected.lost_since_last);
    try std.testing.expectEqual(@as(u32, 1), dev.repaired_timestamps);
    const record = dev.rejection.?;
    try std.testing.expectEqual(StreamDevice(8).ServiceReason.cadence, record.reason);
    try std.testing.expectEqual(@as(?u24, ticks[2]), record.previous);
    try std.testing.expectEqual(@as(usize, 3), record.index);
    try std.testing.expectEqual(@as(usize, ticks.len * frame_words), record.words);
    for (ticks, 0..) |tick, index|
        try std.testing.expectEqual(tick, decode_frame(record.raw[index * frame_bytes ..][0..frame_bytes]).tick);
}

test "LSM6DS3TR-C WANTED repairs a corroborated carry during cadence establishment" {
    const ticks = [_]u24{ 0x481979, 0x481a00, 0x481c85, 0x481e0b };
    var bus: FifoTestBus = .{};
    var dev = try start_cadence_replay(&bus, 104_000, ticks[3]);
    const imu = dev.imu();
    var out: [8]IMU.Frame = undefined;

    const result = try replay_cadence(&bus, imu, &ticks, &out);
    try std.testing.expectEqual(ticks.len, result.frames);
    try std.testing.expectEqual(@as(usize, 0), bus.resets);
    try std.testing.expect(!result.lost_since_last);
    try std.testing.expectEqual(@as(u32, 1), dev.repaired_timestamps);
    try std.testing.expectEqual(@as(u64, (0x481aff - 0x481979) * TimeSync.tick_us), out[1].timestamp_us - out[0].timestamp_us);
}

test "LSM6DS3TR-C WANTED does not miscount loss after gradual cadence drift" {
    const intervals = 2048;
    const scale = 100 * intervals;
    const start_period = 38_749;
    const drift = 388;
    var position: u64 = 69_542 * scale;
    var bus: FifoTestBus = .{};
    var dev = try start_cadence_replay(&bus, 104_000, @intCast(position / scale));
    const imu = dev.imu();
    var out: [8]IMU.Frame = undefined;

    for (0..intervals + 1) |index| {
        const tick: u24 = @intCast(position / scale);
        const host = @as(u64, tick) * TimeSync.tick_us + 200_000;
        bus.clock.elapse_time(host -| dev.now());
        const result = try replay_cadence(&bus, imu, &.{tick}, &out);
        // The first frame waits for two followers and the second for two more.
        try std.testing.expectEqual(@as(usize, switch (index) {
            0, 1 => 0,
            2 => 1,
            3 => 3,
            else => 1,
        }), result.frames);
        try std.testing.expect(!result.lost_since_last);
        if (index < intervals) position += start_period * scale / 100 + drift * index;
    }

    // An orphaned word precedes the next complete frame. There are 119
    // missing frames between it and the last frame before realignment.
    const final_period = (start_period + drift) * intervals;
    const resumed: u24 = @intCast((position + 120 * final_period) / scale);
    const following: u24 = @intCast((position + 121 * final_period) / scale);
    const second: u24 = @intCast((position + 122 * final_period) / scale);
    const third: u24 = @intCast((position + 123 * final_period) / scale);
    const host = @as(u64, third) * TimeSync.tick_us + 200_000;
    bus.clock.elapse_time(host -| dev.now());
    const last = dev.last.?;
    try std.testing.expectEqual(@as(?u32, 119), dev.loss_count(
        resumed,
        last.host + @as(u64, resumed -% last.tick) * TimeSync.tick_us,
        FollowerSteps.single(second - following),
    ));
    // The resumed frame has no predecessor and waits for two followers; realignment leaves
    // the last complete frame for the next service.
    bus.pattern = frame_words - 1;
    bus.words = 4 * frame_words + 1;
    bus.replay = &.{ resumed, following, second, third };
    const result = try imu.service(&out);
    try std.testing.expectEqual(@as(usize, 3), result.frames);
    try std.testing.expect(result.lost_since_last and out[0].flags.gap_before);
    // The first frame after realignment is away from a carry, so its stored tick bounds the gap.
    try std.testing.expectEqual(@as(?u32, 119), result.lost_frames);
}

test "LSM6DS3TR-C RULE drops an ambiguous first frame without a reset" {
    // 416 Hz before any period: the first frame is 192 ticks (two steps) before the reference
    // its followers give. A tear at the carry and a clean frame followed by one missing frame
    // both fit, so it is dropped with unknown loss and the followers carry on.
    const carry: u24 = 0x10000;
    var bus: FifoTestBus = .{};
    var dev = try start_cadence_replay(&bus, 416_000, carry + 4 * 96);
    const imu = dev.imu();
    var out: [8]IMU.Frame = undefined;
    const ticks = [_]u24{ carry - 192, carry + 96, carry + 192, carry + 288 };
    const result = try replay_cadence(&bus, imu, &ticks, &out);
    try std.testing.expect(result.lost_since_last);
    try std.testing.expectEqual(@as(?u32, null), result.lost_frames);
    try std.testing.expectEqual(@as(usize, 1), result.frames);
    try std.testing.expectEqual(@as(usize, 2), dev.retained_count);
    try std.testing.expect(!result.drained);
    // No frame was published before, so the first one carries no gap flag.
    try std.testing.expect(!out[0].flags.gap_before);
    try std.testing.expectEqual(@as(usize, 0), bus.resets);
    try std.testing.expectEqual(@as(u32, 0), dev.repaired_timestamps);
    try std.testing.expectEqual(@as(u16, 1), dev.service_reasons.get(.cadence));
    try std.testing.expectEqual(carry + 96, dev.previous_tick.?);
}

test "LSM6DS3TR-C reports startup loss with a jittered following interval" {
    const carry: u24 = 0x10000;
    var bus: FifoTestBus = .{};
    var dev = try start_cadence_replay(&bus, 416_000, carry + 4 * 96);
    const imu = dev.imu();
    var out: [8]IMU.Frame = undefined;
    // The frame at the carry is missing. The 101-tick following step puts the
    // backward reference five ticks early and the one-missing projection ten early.
    const ticks = [_]u24{ carry - 96, carry + 96, carry + 197, carry + 293 };
    const result = try replay_cadence(&bus, imu, &ticks, &out);
    try std.testing.expect(result.lost_since_last);
    try std.testing.expectEqual(@as(?u32, null), result.lost_frames);
    try std.testing.expectEqual(@as(usize, 1), result.frames);
    try std.testing.expectEqual(carry + 96, dev.previous_tick.?);
    try std.testing.expectEqual(@as(usize, 2), dev.retained_count);
    try std.testing.expectEqual(@as(usize, 0), bus.resets);
    try std.testing.expectEqual(@as(u32, 0), dev.repaired_timestamps);
    try std.testing.expectEqual(@as(u16, 1), dev.service_reasons.get(.cadence));
}

test "LSM6DS3TR-C preserves a clean startup tick with a jittered following interval" {
    const carry: u24 = 0x10000;
    var bus: FifoTestBus = .{};
    var dev = try start_cadence_replay(&bus, 416_000, carry + 4 * 96);
    const imu = dev.imu();
    var out: [8]IMU.Frame = undefined;
    // Consecutive 101- and 91-tick steps put the reference at the carry,
    // ten ticks past the clean first sample.
    const ticks = [_]u24{ carry - 10, carry + 91, carry + 182, carry + 278 };
    const result = try replay_cadence(&bus, imu, &ticks, &out);
    try std.testing.expect(!result.lost_since_last);
    try std.testing.expect(result.frames >= 2);
    try std.testing.expectEqual(@as(u64, 101 * TimeSync.tick_us), out[1].timestamp_us - out[0].timestamp_us);
    try std.testing.expectEqual(@as(u32, 0), dev.repaired_timestamps);
}

test "LSM6DS3TR-C drops a startup frame before a gap with opposite step jitter" {
    const carry: u24 = 0x10000;
    var bus: FifoTestBus = .{};
    var dev = try start_cadence_replay(&bus, 416_000, carry + 4 * 96);
    const imu = dev.imu();
    var out: [8]IMU.Frame = undefined;
    // The missing tick at carry - 10 leaves two 101-tick intervals, followed by 91.
    const ticks = [_]u24{ carry - 111, carry + 91, carry + 182, carry + 278 };
    const result = try replay_cadence(&bus, imu, &ticks, &out);
    try std.testing.expect(result.lost_since_last);
    try std.testing.expectEqual(@as(?u32, null), result.lost_frames);
    try std.testing.expectEqual(@as(usize, 1), result.frames);
    try std.testing.expectEqual(carry + 91, dev.previous_tick.?);
    try std.testing.expectEqual(@as(usize, 2), dev.retained_count);
    try std.testing.expectEqual(@as(usize, 0), bus.resets);
    try std.testing.expectEqual(@as(u32, 0), dev.repaired_timestamps);
    try std.testing.expectEqual(@as(u16, 1), dev.service_reasons.get(.cadence));
}

test "LSM6DS3TR-C repairs a torn startup frame outside the backward window" {
    const carry: u24 = 0x10000;
    var bus: FifoTestBus = .{};
    var dev = try start_cadence_replay(&bus, 416_000, carry + 4 * 96);
    const imu = dev.imu();
    var out: [8]IMU.Frame = undefined;
    // The first tick tore from carry - 1. The 101-tick following step puts the backward
    // reference at carry - 11, 29 ticks from the stored tick and 10 from carry - 1. No reading
    // with a clean first frame fits, so the first frame is repaired.
    const ticks = [_]u24{ carry - 40, carry + 90, carry + 191, carry + 287 };
    const result = try replay_cadence(&bus, imu, &ticks, &out);
    try std.testing.expect(!result.lost_since_last);
    try std.testing.expect(result.frames >= 2);
    try std.testing.expectEqual(@as(u64, 91 * TimeSync.tick_us), out[1].timestamp_us - out[0].timestamp_us);
    try std.testing.expectEqual(@as(u32, 1), dev.repaired_timestamps);
    try std.testing.expectEqual(@as(usize, 0), bus.resets);
}

test "LSM6DS3TR-C RULE repairs against the midpoint when the forward check fails" {
    // After a FIFO reset the period is kept. The second frame is torn: the forward reference
    // (previous tick plus the period) misses it, so it waits for one follower and is judged
    // against the midpoint of its neighbours.
    const carry: u24 = 0x10000;
    const period: u24 = 768;
    var bus: FifoTestBus = .{};
    var dev = try start_cadence_replay(&bus, 52_000, carry + 8 * period);
    const imu = dev.imu();
    var out: [8]IMU.Frame = undefined;
    try seed_fifo_cadence(&bus, imu, carry - 4 * period, period);
    bus.words = fifo_words;
    try std.testing.expect((try imu.service(&out)).lost_since_last);
    try std.testing.expect(dev.anchor == null and dev.period_q8 != null);
    dev.skip_first = false;

    const torn = (carry - 256) | 0x34;
    // The first frame has no predecessor and waits for two followers.
    const first = try replay_cadence(&bus, imu, &.{ carry - period, torn }, &out);
    try std.testing.expectEqual(@as(usize, 0), first.frames);
    try std.testing.expectEqual(@as(usize, 2), dev.retained_count);
    const second = try replay_cadence(&bus, imu, &.{carry + period}, &out);
    try std.testing.expect(!second.lost_since_last);
    try std.testing.expectEqual(@as(usize, 3), second.frames);
    try std.testing.expectEqual(@as(u32, 1), dev.repaired_timestamps);
    try std.testing.expectEqual(carry + period, dev.previous_tick.?);
    try std.testing.expectEqual(@as(u64, period * TimeSync.tick_us), out[2].timestamp_us - out[1].timestamp_us);
    try std.testing.expectEqual(@as(usize, 1), bus.resets);
}

test "LSM6DS3TR-C RULE bounds the first tick after realignment when no tear reading fits" {
    const carry: u24 = 0x20000;
    const period: u24 = 768;
    var bus: FifoTestBus = .{};
    var dev = try start_cadence_replay(&bus, 52_000, carry + 20 * period);
    const imu = dev.imu();
    var out: [8]IMU.Frame = undefined;
    try seed_settled_cadence(&bus, imu, carry, period);
    const before = try replay_cadence(&bus, imu, &.{carry}, &out);
    try std.testing.expect(before.frames == 1 and !before.lost_since_last);
    try std.testing.expect(dev.last_bounded);
    // Ten frames are missing before an orphaned word and the next complete frames.
    const resumed = carry + 11 * period;
    const last = dev.last.?;
    try std.testing.expectEqual(@as(?u32, 10), dev.loss_count(resumed, last.host + 11 * period * TimeSync.tick_us, FollowerSteps.single(period)));
    bus.pattern = frame_words - 1;
    bus.words = 4 * frame_words + 1;
    bus.replay = &.{ resumed, resumed + period, resumed + 2 * period, resumed + 3 * period };
    const result = try imu.service(&out);
    try std.testing.expectEqual(@as(usize, 3), result.frames);
    try std.testing.expect(result.lost_since_last and out[0].flags.gap_before);
    try std.testing.expectEqual(@as(?u32, 10), result.lost_frames);
}

// ---- No-previous-tick replays from every review round on this path -----------------------

fn noprev_start(bus: *FifoTestBus, rate: u32, ticks: []const u24) !struct { dev: StreamDevice(8), result: IMU.Serviced, out: [8]IMU.Frame } {
    var dev = try start_cadence_replay(bus, rate, ticks[ticks.len - 1] + 4);
    var out: [8]IMU.Frame = undefined;
    const result = try replay_cadence(bus, dev.imu(), ticks, &out);
    return .{ .dev = dev, .result = result, .out = out };
}

test "LSM6DS3TR-C NOPREV original: a jittered follower does not hide a missing frame" {
    // 416 Hz, the frame at the carry is missing; a 101-tick follower step.
    const b: u24 = 0x10000;
    var bus: FifoTestBus = .{};
    const r = try noprev_start(&bus, 416_000, &.{ b - 96, b + 96, b + 197, b + 293 });
    try std.testing.expect(r.result.lost_since_last);
    try std.testing.expectEqual(@as(?u32, null), r.result.lost_frames);
    try std.testing.expectEqual(@as(u32, 0), r.dev.repaired_timestamps);
}

test "LSM6DS3TR-C NOPREV round 1: a clean first tick survives opposite step jitter" {
    const b: u24 = 0x10000;
    var bus: FifoTestBus = .{};
    const r = try noprev_start(&bus, 416_000, &.{ b - 10, b + 91, b + 182, b + 278 });
    try std.testing.expect(!r.result.lost_since_last);
    try std.testing.expect(r.result.frames >= 2);
    try std.testing.expectEqual(@as(u64, 101 * TimeSync.tick_us), r.out[1].timestamp_us - r.out[0].timestamp_us);
    try std.testing.expectEqual(@as(u32, 0), r.dev.repaired_timestamps);
}

test "LSM6DS3TR-C NOPREV round 2a: opposite jitter across a gap does not hide it" {
    const b: u24 = 0x10000;
    var bus: FifoTestBus = .{};
    const r = try noprev_start(&bus, 416_000, &.{ b - 111, b + 91, b + 182, b + 278 });
    try std.testing.expect(r.result.lost_since_last);
    try std.testing.expectEqual(@as(?u32, null), r.result.lost_frames);
    try std.testing.expectEqual(@as(u32, 0), r.dev.repaired_timestamps);
}

test "LSM6DS3TR-C NOPREV round 2b: a torn first tick outside t is repaired" {
    // Torn from carry - 1; the reference sits at carry - 11.
    const b: u24 = 0x10000;
    var bus: FifoTestBus = .{};
    const r = try noprev_start(&bus, 416_000, &.{ b - 40, b + 90, b + 191, b + 287 });
    try std.testing.expect(!r.result.lost_since_last);
    try std.testing.expect(r.result.frames >= 2);
    try std.testing.expectEqual(@as(u64, 91 * TimeSync.tick_us), r.out[1].timestamp_us - r.out[0].timestamp_us);
    try std.testing.expectEqual(@as(u32, 1), r.dev.repaired_timestamps);
}

test "LSM6DS3TR-C NOPREV round 3 F1: a torn first follower costs no frame at 104 Hz" {
    const b: u24 = 0x10000;
    var bus: FifoTestBus = .{};
    const r = try noprev_start(&bus, 104_000, &.{ b - 385, b - 200, b + 385, b + 770, b + 1155 });
    try std.testing.expect(!r.result.lost_since_last);
    try std.testing.expectEqual(@as(usize, 5), r.result.frames);
    try std.testing.expectEqual(@as(u32, 1), r.dev.repaired_timestamps);
    for (1..5) |i| try std.testing.expectEqual(@as(u64, 385 * TimeSync.tick_us), r.out[i].timestamp_us - r.out[i - 1].timestamp_us);
}

test "LSM6DS3TR-C NOPREV round 3 F1: a torn first follower costs no frame at 416 Hz" {
    const b: u24 = 0x10000;
    var bus: FifoTestBus = .{};
    const r = try noprev_start(&bus, 416_000, &.{ b - 96, b - 60, b + 96, b + 192, b + 288 });
    try std.testing.expect(!r.result.lost_since_last);
    try std.testing.expectEqual(@as(usize, 5), r.result.frames);
    try std.testing.expectEqual(@as(u32, 1), r.dev.repaired_timestamps);
    for (1..5) |i| try std.testing.expectEqual(@as(u64, 96 * TimeSync.tick_us), r.out[i].timestamp_us - r.out[i - 1].timestamp_us);
}

test "LSM6DS3TR-C NOPREV round 3 N1: a torn first tick is repaired at 12.5 Hz" {
    const b: u24 = 0x10000;
    var bus: FifoTestBus = .{};
    const r = try noprev_start(&bus, 12_500, &.{ b - 100, b + 3200, b + 6400, b + 9600 });
    try std.testing.expect(!r.result.lost_since_last);
    try std.testing.expect(r.result.frames >= 2);
    try std.testing.expectEqual(@as(u64, 3200 * TimeSync.tick_us), r.out[1].timestamp_us - r.out[0].timestamp_us);
    try std.testing.expectEqual(@as(u32, 1), r.dev.repaired_timestamps);
}

test "LSM6DS3TR-C NOPREV round 3: an all-clean start publishes every frame" {
    const b: u24 = 0x10000;
    var bus: FifoTestBus = .{};
    const r = try noprev_start(&bus, 104_000, &.{ b - 385, b, b + 385, b + 770, b + 1155 });
    try std.testing.expect(!r.result.lost_since_last);
    try std.testing.expectEqual(@as(usize, 5), r.result.frames);
    try std.testing.expectEqual(@as(u32, 0), r.dev.repaired_timestamps);
}

test "LSM6DS3TR-C NOPREV a torn second follower does not make the first frame a repair" {
    // 104 Hz with a 398-tick period: the second follower tore 28 ticks back from a carry, and
    // the carry above the clean first frame is 28 ticks away, so a first-frame tear fits too.
    // The third follower's step rules out the first-frame tear.
    const c: u24 = 0x20000;
    var bus: FifoTestBus = .{};
    const r = try noprev_start(&bus, 104_000, &.{ c - 796, c - 398, c - 28, c + 398, c + 796 });
    try std.testing.expect(!r.result.lost_since_last);
    try std.testing.expectEqual(@as(usize, 5), r.result.frames);
    try std.testing.expectEqual(@as(u32, 1), r.dev.repaired_timestamps);
    for (1..5) |i| try std.testing.expectEqual(@as(u64, 398 * TimeSync.tick_us), r.out[i].timestamp_us - r.out[i - 1].timestamp_us);
    try std.testing.expectEqual(@as(usize, 0), bus.resets);
}

test "LSM6DS3TR-C NOPREV an ambiguous first frame waits for a third follower" {
    // The same stream delivered one frame short: the first frame and its two followers are
    // held until the third follower arrives.
    const c: u24 = 0x20000;
    var bus: FifoTestBus = .{};
    var dev = try start_cadence_replay(&bus, 104_000, c + 800);
    const imu = dev.imu();
    var out: [8]IMU.Frame = undefined;
    const first = try replay_cadence(&bus, imu, &.{ c - 796, c - 398, c - 28 }, &out);
    try std.testing.expect(first.frames == 0 and !first.lost_since_last);
    try std.testing.expectEqual(@as(usize, 3), dev.retained_count);
    const next = try replay_cadence(&bus, imu, &.{ c + 398, c + 796 }, &out);
    try std.testing.expect(!next.lost_since_last);
    try std.testing.expectEqual(@as(usize, 5), next.frames);
    try std.testing.expectEqual(@as(u32, 1), dev.repaired_timestamps);
}

test "LSM6DS3TR-C NOPREV a clean first frame before a gap is kept at 104 Hz" {
    // A torn reading cannot reach two steps at 104 Hz, so the first frame is clean and the
    // missing frame after it goes through the ordinary window.
    const b: u24 = 0x10000;
    var bus: FifoTestBus = .{};
    const r = try noprev_start(&bus, 104_000, &.{ b - 20, b + 750, b + 1135, b + 1520 });
    try std.testing.expect(r.result.lost_since_last);
    try std.testing.expectEqual(@as(u32, 0), r.dev.repaired_timestamps);
    try std.testing.expectEqual(@as(usize, 1), bus.resets);
    try std.testing.expectEqual(@as(usize, 1), r.result.frames);
}

fn noprev_realigned(seed: u24, resumed_ticks: [4]u24) !IMU.Serviced {
    const period: u24 = 768;
    var bus: FifoTestBus = .{};
    var dev = try start_cadence_replay(&bus, 52_000, seed + 20 * period);
    const imu = dev.imu();
    var out: [8]IMU.Frame = undefined;
    try seed_settled_cadence(&bus, imu, seed, period);
    const before = try replay_cadence(&bus, imu, &.{seed}, &out);
    try std.testing.expect(before.frames == 1 and !before.lost_since_last and dev.last_bounded);
    bus.pattern = frame_words - 1;
    bus.words = 4 * frame_words + 1;
    bus.replay = &resumed_ticks;
    const result = try imu.service(&out);
    try std.testing.expectEqual(@as(usize, 3), result.frames);
    try std.testing.expect(result.lost_since_last and out[0].flags.gap_before);
    return result;
}

test "LSM6DS3TR-C NOPREV round 3 F2: counts after realignment follow the tear reading" {
    const period: u24 = 768;
    const b: u24 = 0x20000;
    // Ten frames are missing across the realignment in every case.
    // Away from a carry: the stored tick is the true tick and bounds the count.
    for ([_]u24{ b, b + 100 }) |seed| {
        const resumed = seed + 11 * period;
        const result = try noprev_realigned(seed, .{ resumed, resumed + period, resumed + 2 * period, resumed + 3 * period });
        try std.testing.expectEqual(@as(?u32, 10), result.lost_frames);
    }
    // Three ticks below a carry a torn reading fits too: the stored tick is unbounded.
    {
        const seed = b - 3;
        const resumed = seed + 11 * period;
        const result = try noprev_realigned(seed, .{ resumed, resumed + period, resumed + 2 * period, resumed + 3 * period });
        try std.testing.expectEqual(@as(?u32, null), result.lost_frames);
    }
    // A torn first frame is repaired to the carry and bounds the count.
    {
        const seed = b - 1;
        const resumed = seed + 11 * period;
        const torn = ((resumed + 1) & 0xffff00) -% 256 | 0x34;
        const result = try noprev_realigned(seed, .{ torn, resumed + period, resumed + 2 * period, resumed + 3 * period });
        try std.testing.expectEqual(@as(?u32, 10), result.lost_frames);
    }
}

test "LSM6DS3TR-C 104 Hz realignment leaves loss unknown after a cadence ramp" {
    const seed: u24 = 0x20028;
    const period: u24 = 385;
    const intervals = 100;
    var bus: FifoTestBus = .{};
    var dev = try start_cadence_replay(&bus, 104_000, seed);
    const imu = dev.imu();
    var out: [8]IMU.Frame = undefined;
    try seed_settled_cadence(&bus, imu, seed, period);
    const before = try replay_cadence(&bus, imu, &.{seed}, &out);
    try std.testing.expect(before.frames == 1 and !before.lost_since_last and dev.last_bounded);

    // The period rises from 385 to 392.7 ticks over 100 intervals, with 99 missing frames.
    // Accumulate in fractional ticks so the ramp's rounding agrees with the chip counter.
    const scale = 10 * (intervals - 1);
    var position: u32 = @as(u32, seed) * scale;
    for (0..intervals) |i| position += period * scale + 77 * @as(u32, @intCast(i));
    var ticks: [4]u24 = undefined;
    for (&ticks) |*tick| {
        tick.* = @intCast(position / scale);
        position += 3927 * (scale / 10);
    }
    const host = @as(u64, ticks[3]) * TimeSync.tick_us + 200_000;
    bus.clock.elapse_time(host -| dev.now());
    bus.pattern = frame_words - 1;
    bus.words = 4 * frame_words + 1;
    bus.replay = &ticks;
    const result = try imu.service(&out);
    try std.testing.expectEqual(@as(usize, 3), result.frames);
    try std.testing.expect(result.lost_since_last and out[0].flags.gap_before);
    try std.testing.expectEqual(@as(?u32, null), result.lost_frames);
}

test "LSM6DS3TR-C 416 Hz ramp with a torn second follower leaves loss unknown" {
    const seed: u24 = 0x200d4;
    const period: u24 = 96;
    const intervals = 32;
    var bus: FifoTestBus = .{};
    var dev = try start_cadence_replay(&bus, 416_000, seed);
    const imu = dev.imu();
    var out: [8]IMU.Frame = undefined;
    try seed_settled_cadence(&bus, imu, seed, period);
    const before = try replay_cadence(&bus, imu, &.{seed}, &out);
    try std.testing.expect(before.frames == 1 and !before.lost_since_last and dev.last_bounded);

    // The period rises from 96 to 102 ticks over 32 intervals, with 31 missing frames.
    // Accumulate in fractional ticks so the ramp's rounding agrees with the chip counter.
    const scale = 10 * (intervals - 1);
    var position: u32 = @as(u32, seed) * scale;
    for (0..intervals) |i| position += period * scale + 60 * @as(u32, @intCast(i));
    var ticks: [4]u24 = undefined;
    for (&ticks) |*tick| {
        tick.* = @intCast(position / scale);
        position += 1020 * (scale / 10);
    }
    const host = @as(u64, ticks[3]) * TimeSync.tick_us + 200_000;
    bus.clock.elapse_time(host -| dev.now());
    bus.pattern = frame_words - 1;
    bus.words = 4 * frame_words + 1;
    // The second follower straddles a carry, making its stored interval look like 96 ticks.
    try std.testing.expectEqual(@as(u24, 0), ticks[2] & 0xff);
    ticks[2] -= 6;
    bus.replay = &ticks;
    const result = try imu.service(&out);
    try std.testing.expectEqual(@as(usize, 3), result.frames);
    try std.testing.expect(result.lost_since_last and out[0].flags.gap_before);
    try std.testing.expectEqual(@as(?u32, null), result.lost_frames);
}

test "LSM6DS3TR-C NOPREV a torn first follower leaves the realignment count unknown" {
    // The first frame's stored tick is bounded, but the torn follower leaves no
    // corroborated post-gap interval in this service call.
    const period: u24 = 768;
    const seed: u24 = 0x20000;
    const resumed = seed + 11 * period;
    const torn = (resumed + period - 256) | 0x34;
    const result = try noprev_realigned(seed, .{ resumed, torn, resumed + 2 * period, resumed + 3 * period });
    try std.testing.expectEqual(@as(?u32, null), result.lost_frames);
}

test "LSM6DS3TR-C NOPREV drains three ready frames through one output slot" {
    const carry: u24 = 0x10000;
    const period: u24 = 400;
    var bus: FifoTestBus = .{};
    var dev = StreamDevice(8).create(.{ .bus = bus.device(), .address = @fromBackingInt(0x6a) }, bus.clock.clock_device(), null, 400_000, 8 * frame_bytes);
    const imu = dev.imu();
    try imu.init();
    _ = try imu.configure(.{ .rate_mhz = 104_000, .accel_range_g = 2, .gyro_range_dps = 250, .batch_frames = 1 });
    try imu.start(.{ .stream = true });
    bus.clock.elapse_time(@as(u64, carry + 6 * period) * TimeSync.tick_us + 200_000);
    dev.skip_first = false;
    dev.settle_ticks = 0;

    // The first tick tore from carry. The second follower's carry candidate
    // also fits a reading until the third follower rules it out.
    const ticks = [_]u24{ carry - 230, carry + period, carry + 2 * period, carry + 3 * period, carry + 4 * period };
    var out: [1]IMU.Frame = undefined;
    bus.replay = &ticks;
    bus.words = ticks.len * frame_words;

    for (1..4) |held| {
        const result = try imu.service(&out);
        try std.testing.expect(result.frames == 0 and !result.lost_since_last);
        try std.testing.expectEqual(held, dev.retained_count);
    }
    const first = try imu.service(&out);
    try std.testing.expect(first.frames == 1 and first.more and !first.lost_since_last);
    var timestamp = out[0].timestamp_us;
    for (0..3) |i| {
        try std.testing.expectEqual(3 - i, dev.ready_count);
        const next = try imu.service(&out);
        try std.testing.expect(next.frames == 1 and !next.lost_since_last);
        try std.testing.expect(out[0].timestamp_us > timestamp);
        timestamp = out[0].timestamp_us;
    }
    try std.testing.expectEqual(@as(usize, 0), dev.ready_count);
    const last = try imu.service(&out);
    try std.testing.expect(last.frames == 1 and !last.lost_since_last);
    try std.testing.expect(out[0].timestamp_us > timestamp);
    try std.testing.expectEqual(@as(u32, 1), dev.repaired_timestamps);
    try std.testing.expectEqual(@as(usize, 0), bus.resets);
}

test "LSM6DS3TR-C NOPREV leaves a stored tick unbounded when the estimate is unsettled" {
    const carry: u24 = 0x10000;
    var bus: FifoTestBus = .{};
    var dev = try start_cadence_replay(&bus, 416_000, carry + 4 * 96);
    const imu = dev.imu();
    var out: [8]IMU.Frame = undefined;
    dev.period_q8 = 100 * 256;
    dev.settled = 0;
    // The first tick tore from carry. A true period of 95 can give a
    // 90-tick follower step, which fails the unsettled estimate's tolerance.
    const ticks = [_]u24{ carry - 256, carry + 90, carry + 180 };
    const result = try replay_cadence(&bus, imu, &ticks, &out);
    try std.testing.expectEqual(@as(usize, 1), result.frames);
    try std.testing.expectEqual(ticks[0], dev.last.?.tick);
    try std.testing.expect(!dev.last_bounded);
}

test "LSM6DS3TR-C review regression: cumulative follower jitter resets FIFO and reports loss" {
    const carry: u24 = 0x10000;
    for ([_]bool{ false, true }) |split| {
        var bus: FifoTestBus = .{};
        var dev = try start_cadence_replay(&bus, 416_000, carry + 202);
        const imu = dev.imu();
        var out: [8]IMU.Frame = undefined;
        const seed = try replay_cadence(&bus, imu, &.{ carry - 384, carry - 288, carry - 192, carry - 96 }, &out);
        try std.testing.expectEqual(@as(usize, 4), seed.frames);
        try std.testing.expectEqual(carry - 96, dev.anchor.?.tick);
        try std.testing.expectEqual(@as(u32, 96 * 256), dev.period_q8.?);

        const burst = [_]u24{ carry - 256, carry + 101, carry + 202 };
        if (split) {
            const held = try replay_cadence(&bus, imu, burst[0..2], &out);
            try std.testing.expect(!held.lost_since_last and !held.drained);
            try std.testing.expectEqual(@as(usize, 0), held.frames);
        }
        const result = try replay_cadence(&bus, imu, burst[if (split) @as(usize, 2) else 0..], &out);
        try std.testing.expect(result.lost_since_last);
        try std.testing.expectEqual(@as(?u32, null), result.lost_frames);
        try std.testing.expectEqual(@as(usize, 0), result.frames);
        try std.testing.expectEqual(@as(u32, 0), dev.repaired_timestamps);
        try std.testing.expectEqual(@as(usize, 1), bus.resets);
    }
}

test "LSM6DS3TR-C review regression: carry with in-window raw step resets when follower projections fail" {
    const carry: u24 = 0x10000;
    for ([_]bool{ false, true }) |split| {
        var bus: FifoTestBus = .{};
        var dev = try start_cadence_replay(&bus, 416_000, carry + 202);
        const imu = dev.imu();
        var out: [8]IMU.Frame = undefined;
        const seed = try replay_cadence(&bus, imu, &.{ carry - 384, carry - 288, carry - 192, carry - 96 }, &out);
        try std.testing.expectEqual(@as(usize, 4), seed.frames);
        try std.testing.expectEqual(carry - 96, dev.anchor.?.tick);
        try std.testing.expectEqual(@as(u32, 96 * 256), dev.period_q8.?);

        const burst = [_]u24{ carry - 20, carry + 101, carry + 202 };
        if (split) {
            const held = try replay_cadence(&bus, imu, burst[0..2], &out);
            try std.testing.expect(!held.lost_since_last and !held.drained);
            try std.testing.expectEqual(@as(usize, 0), held.frames);
        }
        const result = try replay_cadence(&bus, imu, burst[if (split) @as(usize, 2) else 0..], &out);
        try std.testing.expect(result.lost_since_last);
        try std.testing.expectEqual(@as(?u32, null), result.lost_frames);
        try std.testing.expectEqual(@as(usize, 0), result.frames);
        try std.testing.expectEqual(@as(u32, 0), dev.repaired_timestamps);
        try std.testing.expectEqual(@as(usize, 1), bus.resets);
        const record = dev.rejection orelse return error.MissingRejection;
        try std.testing.expectEqual(StreamDevice(8).ServiceReason.cadence, record.reason);
        try std.testing.expectEqual(@as(usize, 0), record.index);
        try std.testing.expectEqual(burst.len * frame_words, record.words);
        for (burst, 0..) |raw_tick, i|
            try std.testing.expectEqual(raw_tick, decode_frame(record.raw[i * frame_bytes ..][0..frame_bytes]).tick);
    }
}

test "LSM6DS3TR-C review regression: clean carry-zone outlier with failed lookahead resets" {
    const carry: u24 = 0x10000;
    const fourth = carry + 3 * 765 + 764;
    var bus: FifoTestBus = .{};
    var dev = try start_cadence_replay(&bus, 52_000, fourth + 2 * 768);
    const imu = dev.imu();
    var out: [8]IMU.Frame = undefined;
    const seed = try replay_cadence(&bus, imu, &.{ carry - 1540, carry - 770, carry, carry + 765 }, &out);
    try std.testing.expectEqual(@as(usize, 4), seed.frames);
    try std.testing.expectEqual(@as(u32, 770 * 256), dev.period_q8.?);

    const result = try replay_cadence(&bus, imu, &.{ carry + 2 * 765, carry + 3 * 765, fourth, fourth + 768, fourth + 2 * 768 }, &out);
    try std.testing.expectEqual(@as(u32, 0), dev.repaired_timestamps);
    try std.testing.expect(result.frames == 2 and result.lost_since_last);
    try std.testing.expectEqual(@as(?u32, null), result.lost_frames);
    try std.testing.expectEqual(@as(usize, 1), bus.resets);
    const record = dev.rejection orelse return error.MissingRejection;
    try std.testing.expectEqual(@as(usize, 2), record.index);
    try std.testing.expectEqual(fourth, decode_frame(record.raw[2 * frame_bytes ..][0..frame_bytes]).tick);
}

test "LSM6DS3TR-C review regression: carry-aligned cadence leaves loss counts unknown" {
    const carry: u24 = 0x10000;
    const step: u24 = 768;
    var bus: FifoTestBus = .{};
    var dev = try start_cadence_replay(&bus, 52_000, carry + step);
    const imu = dev.imu();
    var out: [8]IMU.Frame = undefined;
    const seed = try replay_cadence(&bus, imu, &.{ carry - 1540, carry - 770, carry, carry + step }, &out);
    try std.testing.expectEqual(@as(usize, 4), seed.frames);
    try std.testing.expectEqual(@as(u32, 770 * 256), dev.period_q8.?);

    for (2..2 + 4 * settle_updates) |index| {
        const tick = carry + @as(u24, @intCast(index)) * step;
        const host = @as(u64, tick) * TimeSync.tick_us + 200_000;
        bus.clock.elapse_time(host -| dev.now());
        const result = try replay_cadence(&bus, imu, &.{tick}, &out);
        try std.testing.expect(result.frames == 1 and !result.lost_since_last);
    }
    const last = dev.last.?;
    try std.testing.expectEqual(@as(?u32, null), dev.loss_count(last.tick + 2 * step, last.host + 2 * step * TimeSync.tick_us, FollowerSteps.single(step)));
    try std.testing.expectEqual(@as(u32, 770 * 256), dev.period_q8.?);
    try std.testing.expectEqual(@as(u8, 0), dev.settled);
}

test "LSM6DS3TR-C review regression: torn re-anchor cannot move the estimate" {
    const carry: u24 = 0x10000;
    const step: u24 = 768;
    var bus: FifoTestBus = .{};
    var dev = try start_cadence_replay(&bus, 52_000, carry + 8 * step);
    const imu = dev.imu();
    var out: [8]IMU.Frame = undefined;
    const seed = try replay_cadence(&bus, imu, &.{ carry - 1540, carry - 770, carry, carry + step }, &out);
    try std.testing.expectEqual(@as(usize, 4), seed.frames);
    try std.testing.expectEqual(@as(u32, 770 * 256), dev.period_q8.?);

    for (2..9) |index| {
        const boundary = carry + @as(u24, @intCast(index)) * step;
        const tick = if (index == 4) boundary - 10 else boundary;
        const result = try replay_cadence(&bus, imu, &.{tick}, &out);
        try std.testing.expect(result.frames == 1 and !result.lost_since_last);
        if (index == 4) try std.testing.expectEqual(tick, dev.anchor.?.tick);
        try std.testing.expectEqual(@as(u32, 770 * 256), dev.period_q8.?);
        try std.testing.expectEqual(@as(u8, 0), dev.settled);
    }
}

test "LSM6DS3TR-C records a dropped startup frame and its retained lookahead" {
    const carry: u24 = 0x10000;
    const ticks = [_]u24{ carry - 192, carry + 96, carry + 192, carry + 288 };
    var bus: FifoTestBus = .{};
    var dev = try start_cadence_replay(&bus, 416_000, ticks[3]);
    const imu = dev.imu();
    var out: [8]IMU.Frame = undefined;

    const held = try replay_cadence(&bus, imu, ticks[0..3], &out);
    try std.testing.expect(held.frames == 0 and !held.lost_since_last and !held.drained);
    try std.testing.expectEqual(@as(usize, 3), dev.retained_count);

    const result = try replay_cadence(&bus, imu, ticks[3..], &out);
    try std.testing.expect(result.lost_since_last);
    try std.testing.expectEqual(@as(?u32, null), result.lost_frames);
    try std.testing.expectEqual(@as(usize, 1), result.frames);
    try std.testing.expectEqual(@as(usize, 0), bus.resets);

    const record = dev.rejection orelse return error.MissingRejection;
    try std.testing.expectEqual(StreamDevice(8).ServiceReason.cadence, record.reason);
    try std.testing.expectEqual(@as(usize, 0), record.index);
    try std.testing.expectEqual(@as(?u24, null), record.previous);
    try std.testing.expectEqual(ticks.len * frame_words, record.words);
    for (ticks, 0..) |raw_tick, i|
        try std.testing.expectEqual(raw_tick, decode_frame(record.raw[i * frame_bytes ..][0..frame_bytes]).tick);
}

test "LSM6DS3TR-C an uncorroborated re-anchor cannot bound loss" {
    const seed: u24 = 0x20000;
    const period: u24 = 766;
    var bus: FifoTestBus = .{};
    var dev = try start_cadence_replay(&bus, 52_000, seed);
    const imu = dev.imu();
    var out: [8]IMU.Frame = undefined;
    try seed_settled_cadence(&bus, imu, seed, period);
    _ = try replay_cadence(&bus, imu, &.{seed}, &out);
    const true_last = seed + 7 * 768;
    const raw = [_]u24{
        seed + 768,         seed + 2 * 768,     seed + 3 * 768, seed + 4 * 768 - 17,
        seed + 5 * 768 - 1, seed + 6 * 768 - 1, true_last - 42,
    };
    const before = try replay_cadence(&bus, imu, raw[0..6], &out);
    try std.testing.expectEqual(@as(usize, 6), before.frames);
    try std.testing.expect(!before.lost_since_last);
    const reanchor_corroborated = dev.anchor.?.corroborated;
    const last_frame = try replay_cadence(&bus, imu, raw[6..], &out);
    try std.testing.expectEqual(@as(usize, 1), last_frame.frames);
    try std.testing.expect(!last_frame.lost_since_last);
    try std.testing.expectEqual(true_last - 42, dev.last.?.tick);
    const last_bounded = dev.last_bounded;
    const restored = dev.anchor.?.corroborated;
    const n: u24 = 155;
    // Acquisition is continuous. Lose the FIFO records in transport, leaving
    // one orphan word before the first complete frame that reaches the driver.
    var acquired: [n + 3]u24 = undefined;
    for (&acquired, 1..) |*tick, index| {
        tick.* = true_last + @as(u24, @intCast(index)) * 768;
    }
    const ticks = acquired[n - 1 ..][0..4];
    const host = @as(u64, ticks[3]) * TimeSync.tick_us + 200_000;
    bus.clock.elapse_time(host -| dev.now());
    bus.pattern = frame_words - 1;
    bus.words = 4 * frame_words + 1;
    bus.replay = ticks;
    const result = try imu.service(&out);
    try std.testing.expect(result.lost_since_last and out[0].flags.gap_before);
    try std.testing.expectEqual(@as(usize, 3), result.frames);
    try std.testing.expectEqual(@as(usize, 0), bus.resets);
    try std.testing.expectEqual(@as(?u32, null), result.lost_frames);
    try std.testing.expect(!reanchor_corroborated and !last_bounded and restored);
}
