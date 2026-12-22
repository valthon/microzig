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

fn StreamDevice(comptime decode_frames: u16) type {
    if (decode_frames == 0) @compileError("IMU decode storage must hold at least one frame");
    const batch_limit = @min(decode_frames, fifo_frames / 2);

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

        pub const Rejection = struct {
            reason: ServiceReason,
            before: FifoStatus,
            after: FifoStatus,
            raw: [decode_frames * frame_bytes]u8,
            words: usize,
            index: usize = 0,
            previous: ?u24 = null,
            lower: u32 = 0,
            upper: u32 = 0,
        };
        const Last = struct { tick: u24, host: u64 };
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
        retained_frames: [2][frame_bytes]u8 = undefined,
        retained_count: usize = 0,
        repaired_timestamps: u32 = 0,
        ready_frames: [2]IMU.Frame = undefined,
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
        measured_period: ?u32 = null,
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
                self.measured_period = null;
                self.gap = false;
                self.unknown_loss = false;
                self.min_fifo_headroom_words = fifo_words;
                self.run_cadence = .{};
                self.longest_cadence = .{};
            }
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
            if (self.rejection == null and (reason == .cadence or reason == .pattern or reason == .overrun) and self.burst_words != 0) {
                self.rejection = .{ .reason = reason, .before = self.burst_before, .after = self.burst_after, .raw = self.output, .words = self.burst_words };
            }
            self.record_reason(reason);
            self.mark_loss(result);
            self.previous_tick = null;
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

        fn safe_period_ticks(self: *const Self) u32 {
            return if (self.measured_period) |period|
                @max(1, period -| 1)
            else
                @max(1, 40_000_000 / worst_rate_mhz(self.applied.?.rate_mhz));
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

        fn loss_count(self: *const Self, tick: u24, host: u64) ?u32 {
            const last = self.last orelse return null;
            const cadence = self.longest_cadence;
            if (self.unknown_loss or cadence.intervals == 0) return null;
            const elapsed = TimeSync.unwrap(last.tick, tick, host -| last.host) orelse return null;
            if (elapsed < 0) return null;
            const gap_ticks: u64 = @intCast(elapsed);
            // With P = ticks / k, 2*gap_ticks/(k*P) + 2/P < 1/2
            // reduces to 4*(gap_ticks+k) < ticks.
            if (4 * (@as(u128, gap_ticks) + cadence.intervals) >= cadence.ticks) return null;
            const scaled = @as(u128, gap_ticks) * cadence.intervals;
            return @intCast((scaled + cadence.ticks / 2) / cadence.ticks -| 1);
        }

        fn retain(self: *Self, frames: []const [frame_bytes]u8) void {
            std.debug.assert(frames.len <= self.retained_frames.len);
            @memcpy(self.retained_frames[0..frames.len], frames);
            self.retained_count = frames.len;
        }

        fn publish(self: *Self, out: []IMU.Frame, frames: usize, sync: *TimeSync, result: *IMU.Serviced) IMU.Error!bool {
            var candidates: [decode_frames + 2][frame_bytes]u8 = undefined;
            const held = self.retained_count;
            @memcpy(candidates[0..held], self.retained_frames[0..held]);
            for (0..frames) |i| candidates[held + i] = self.output[i * frame_bytes ..][0..frame_bytes].*;
            self.retained_count = 0;
            const count = frames + held;
            var cursor: usize = 0;
            while (cursor < count) : (cursor += 1) {
                const index = cursor -| held;
                const raw = &candidates[cursor];
                const data = decode_frame(raw);
                var tick = data.tick;
                const skip = self.skip_first;
                self.skip_first = false;
                if (skip or tick < self.settle_ticks) {
                    self.record_reason(if (skip) .startup else .settling);
                    continue;
                }
                if (self.previous_tick) |previous| {
                    var step: u32 = tick -% previous;
                    const lower = self.safe_period_ticks();
                    const upper = self.measured_period orelse @as(u32, @intCast(
                        (slow_period_us(self.applied.?.rate_mhz) + TimeSync.tick_us - 1) / TimeSync.tick_us,
                    ));
                    if (2 * step < lower or 2 * step > 3 * upper) {
                        if (cursor + 1 == count) {
                            self.retain(candidates[cursor..count]);
                            return true;
                        }
                        const next = decode_frame(&candidates[cursor + 1]).tick;
                        const span: u32 = next -% previous;
                        const corrected = previous +% @as(u24, @intCast(span / 2));
                        // A torn carry pairs the new zero low byte with the
                        // upper bytes from before the carry. Either boundary tick
                        // must fit both neighbours, including across 24-bit wrap.
                        var carry_matches = false;
                        for ([_]u24{ 0xff, 0x100 }) |offset| {
                            const carry = tick +% offset;
                            const before: u32 = carry -% previous;
                            const after: u32 = next -% carry;
                            if (2 * before >= lower and 2 * before <= 3 * upper and
                                2 * after >= lower and 2 * after <= 3 * upper)
                                carry_matches = true;
                        }
                        const candidate = tick & 0xff == 0 and carry_matches and
                            2 * (span / 2) >= lower and
                            2 * ((span + 1) / 2) <= 3 * upper;
                        if (candidate and cursor + 2 == count) {
                            self.retain(candidates[cursor..count]);
                            return true;
                        }
                        const next_step: u32 = if (cursor + 2 < count)
                            decode_frame(&candidates[cursor + 2]).tick -% next
                        else
                            0;
                        // Only a torn-carry correction with independently corroborated
                        // neighbours can be published.
                        if (candidate and 2 * next_step >= lower and 2 * next_step <= 3 * upper) {
                            tick = corrected;
                            step = tick -% previous;
                            self.repaired_timestamps +|= 1;
                            self.record_reason(.timestamp_repair);
                        } else {
                            if (self.rejection == null) {
                                self.rejection = .{
                                    .reason = .cadence,
                                    .before = self.burst_before,
                                    .after = self.burst_after,
                                    .raw = self.output,
                                    .words = self.burst_words,
                                    .index = index,
                                    .previous = previous,
                                    .lower = lower,
                                    .upper = upper,
                                };
                            }
                            try self.reset_fifo(result, .cadence);
                            return false;
                        }
                    }
                    self.measured_period = @min(self.measured_period orelse step, step);
                    self.run_cadence.ticks += step;
                    self.run_cadence.intervals += 1;
                    if (self.run_cadence.intervals > self.longest_cadence.intervals)
                        self.longest_cadence = self.run_cadence;
                } else {
                    self.run_cadence = .{};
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
                    const loss = self.loss_count(tick, host);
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
    bus.words = 2 * frame_words;
    var out: [2]IMU.Frame = undefined;
    try std.testing.expectEqual(@as(usize, 1), (try imu.service(&out)).frames);
    const last = out[0].timestamp_us;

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
    try std.testing.expectEqual(@as(u64, 2), dev.longest_cadence.intervals);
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

    bus.words = 3 * frame_words;
    var out: [2]IMU.Frame = undefined;
    const first = try imu.service(&out);
    try std.testing.expectEqual(@as(usize, 1), first.frames);
    try std.testing.expect(!first.lost_since_last and !first.drained);
    try std.testing.expectEqual(@as(?u32, 0), first.lost_frames);
    try std.testing.expect(!out[0].flags.gap_before);
    try std.testing.expectEqual([3]i32{ 0x1234, -2, -32768 }, out[0].gyro);
    try std.testing.expectEqual([3]i32{ 0x42, 0x4000, 32767 }, out[0].accel);
    const first_host = out[0].timestamp_us;
    const second = try imu.service(&out);
    try std.testing.expectEqual(@as(usize, 1), second.frames);
    try std.testing.expect(second.drained and !out[0].flags.gap_before);
    try std.testing.expectEqual(@as(u64, 9600), out[0].timestamp_us - first_host);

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
    bus.words = 2 * frame_words;
    try std.testing.expectEqual(@as(usize, 1), (try imu.service(&out)).frames);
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
    bus.words = 2 * frame_words;
    const recovered = try imu.service(&out);
    try std.testing.expectEqual(@as(usize, 1), recovered.frames);
    try std.testing.expect(out[0].flags.gap_before);
    try std.testing.expectEqual(@as(?u32, 0), recovered.lost_frames);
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
    bus.words = 3 * frame_words;

    var out: [3]IMU.Frame = undefined;
    const result = try imu.service(&out);
    try std.testing.expectEqual(@as(usize, 1), result.frames);
    try std.testing.expect(!result.lost_since_last and !out[0].flags.gap_before);
    try std.testing.expectEqual(@as(?u32, 0), result.lost_frames);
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
    bus.words = 2 * frame_words;
    const first = try imu.service(&out);
    try std.testing.expect(first.frames == 1 and !first.lost_since_last and first.lost_frames == 0);
    try std.testing.expect(!out[0].flags.gap_before);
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
    bus.words = 2 * frame_words;
    var out: [2]IMU.Frame = undefined;
    try std.testing.expectEqual(@as(usize, 1), (try imu.service(&out)).frames);
    try std.testing.expectEqual(@as(u64, 0), dev.longest_cadence.intervals);
    const last = dev.last.?;

    bus.clock.elapse_time(300 * 360 * TimeSync.tick_us);
    bus.words = fifo_words;
    try std.testing.expect((try imu.service(&out)).lost_since_last);
    bus.ticks = last.tick +% (300 * 360 - 384);
    bus.words = 2 * frame_words;
    const recovered = try imu.service(&out);
    try std.testing.expectEqual(@as(usize, 1), recovered.frames);
    try std.testing.expect(out[0].flags.gap_before);
    try std.testing.expectEqual(@as(?u32, 0), recovered.lost_frames);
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

test "LSM6DS3TR-C 400-period loss needs a sufficiently long 104 Hz cadence run" {
    for ([_]bool{ false, true }) |long_run| {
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
            bus.words = 3 * frame_words;
            try std.testing.expectEqual(@as(usize, 2), (try imu.service(&out)).frames);
            try std.testing.expectEqual(@as(u64, 384), dev.longest_cadence.ticks);
        }
        bus.clock.elapse_time(3_846_154);
        // Realign one orphaned word, then deliver a frame 400 periods after
        // the last accepted frame. The gap is resolved in this same call.
        bus.fractional_index.? += 399;
        bus.pattern = frame_words - 1;
        bus.words = 2 * frame_words + 1;
        const recovered = try imu.service(&out);
        try std.testing.expectEqual(@as(usize, 1), recovered.frames);
        try std.testing.expect(recovered.lost_since_last and out[0].flags.gap_before);
        try std.testing.expectEqual(if (long_run) @as(?u32, 399) else null, recovered.lost_frames);

        // Even with the long cadence, a gap already reported as unknown
        // stays unknown when a subsequent service attaches it to a frame.
        bus.clock.elapse_time(3_846_154);
        bus.words = fifo_words;
        const overrun = try imu.service(&out);
        try std.testing.expect(overrun.lost_since_last and overrun.lost_frames == null);
        bus.fractional_index.? += 398;
        bus.words = 2 * frame_words;
        const after_overrun = try imu.service(&out);
        try std.testing.expectEqual(@as(usize, 1), after_overrun.frames);
        try std.testing.expect(out[0].flags.gap_before);
        try std.testing.expectEqual(@as(?u32, 0), after_overrun.lost_frames);
    }
}

test "LSM6DS3TR-C returns accepted frames before a deferred service error" {
    for ([_]bool{ false, true }) |fail_final_status| {
        var bus: FifoTestBus = .{
            .fail_embedded_read = !fail_final_status,
            .fail_status_at = if (fail_final_status) 4 else null,
        };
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
        bus.words = 2 * frame_words;

        var out: [2]IMU.Frame = undefined;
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
        bus.words = 2 * frame_words;
        var out: [2]IMU.Frame = undefined;
        try std.testing.expectEqual(@as(usize, 1), (try imu.service(&out)).frames);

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
            dev.measured_period = 373;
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
                try std.testing.expectEqual(@as(u64, (ticks[2] - ticks[0] - (ticks[2] - ticks[0]) / 2) * 25), out[1].timestamp_us - out[0].timestamp_us);
            } else {
                try std.testing.expectEqual(@as(usize, 8), first.frames);
                try std.testing.expectEqual(@as(?u32, 0), first.lost_frames);
                try std.testing.expectEqual(@as(u64, (ticks[2] - ticks[0]) / 2 * 25), out[1].timestamp_us - out[0].timestamp_us);
            }
            try std.testing.expectEqual(@as(u32, 1), dev.repaired_timestamps);
            try std.testing.expectEqual(@as(u64, ticks[7] - ticks[0]), dev.run_cadence.ticks);
            try std.testing.expectEqual(@as(u64, 7), dev.run_cadence.intervals);
            try std.testing.expect(dev.rejection == null);
            try std.testing.expectEqual(@as(?u32, 373), dev.measured_period);
        }
    }
}

test "LSM6DS3TR-C rejects consecutive timestamp outliers" {
    for ([_][4]u24{
        .{ 5000, 5001, 5002, 6170 },
        .{ 4725113, 4725249, 4725893, 4726283 }, // Nonzero low byte.
        .{ 4725113, 0x481900, 4725893, 4726283 }, // Carry too far away.
        .{ 5000, 6000, 5700, 6170 },
        // Midpoint 0x481aff matches the torn frame's upper bytes, but the
        // purported next frame fails cadence against its successor.
        .{ 4725113, 4725248, 4725893, 4725894 },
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
        bus.clock.elapse_time(300_000);
        dev.skip_first = false;
        dev.settle_ticks = 0;
        dev.measured_period = 373;
        bus.replay = &ticks;
        bus.words = 4 * frame_words;
        var out: [8]IMU.Frame = undefined;
        const result = try imu.service(&out);
        try std.testing.expect(result.lost_since_last);
        try std.testing.expectEqual(@as(u32, 0), dev.repaired_timestamps);
        try std.testing.expectEqual(StreamDevice(8).ServiceReason.cadence, dev.rejection.?.reason);
    }
}

test "LSM6DS3TR-C repairs middle-byte carry and timestamp wrap" {
    for ([_][4]u24{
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
        dev.measured_period = 373;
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
        dev.measured_period = 373;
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
