//!
//! Generic driver for the MPU-6050 accelerometer/gyroscope(/temperature)
//! sensor.
//!
//! Datasheet:
//! * https://invensense.tdk.com/wp-content/uploads/2015/02/MPU-6000-Datasheet1.pdf
//! * https://invensense.tdk.com/wp-content/uploads/2015/02/MPU-6000-Register-Map1.pdf
//!
//! Example usage:
//! ```zig
//! const mpu_6050: MPU_6050 = try .init(i2c_driver.datagram_device(), clock_device.clock_device());
//!
//! while (true) {
//!     const data = try mpu_6050.read_accel_temp_gyro();
//!     // Process data...
//! }
//! ```
//!
//! TODO:
//! * MPU-6000
//! * Add missing functionality (maybe also getters for some registers)
//! * DMP support

const mdf = @import("../root.zig");
const DatagramDevice = mdf.base.DatagramDevice;
const ClockDevice = mdf.base.ClockDevice;

pub const MPU_6050 = struct {
    pub const Stream = @import("MPU_6050.zig").Stream;
    dev: DatagramDevice,
    clock: ClockDevice,
    accel_range: AccelRange,
    gyro_range: GyroRange,

    pub const DEFAULT_SLAVE_ADDRESS = 0x68;
    pub const TEMP_SENSITIVITY: f32 = 340;
    pub const TEMP_OFFSET: f32 = 36.53;
    pub const TEMP_SCALE: f32 = 1.0 / TEMP_SENSITIVITY;

    pub const Error = DatagramDevice.AnyError;
    pub const VerifyError = error{ DeviceNotResponding, UnexpectedDeviceId };
    pub const InitError = Error || VerifyError;

    pub fn init(dev: DatagramDevice, clock: ClockDevice) InitError!MPU_6050 {
        var self: MPU_6050 = .{
            .dev = dev,
            .clock = clock,
            .accel_range = undefined,
            .gyro_range = undefined,
        };

        try self.verify();

        try self.reset();

        try self.modify_reg(.pwr_mgmt_1, regs.PWR_MGMT_1, .{
            .CLK_SEL = .x_ref,
            .TEMP_DIS = false,
            .CYCLE = false,
            .SLEEP = false, // disable sleep
        });

        return self;
    }

    pub fn verify(self: MPU_6050) VerifyError!void {
        const address = self.read_byte(.whoami) catch {
            return VerifyError.DeviceNotResponding;
        };

        if (address != DEFAULT_SLAVE_ADDRESS) {
            return VerifyError.UnexpectedDeviceId;
        }
    }

    /// Resets the device. On reset, the device will be in a sleep state.
    pub fn reset(self: *MPU_6050) Error!void {
        try self.modify_reg(.pwr_mgmt_1, regs.PWR_MGMT_1, .{
            .DEVICE_RESET = true,
        });

        self.clock.sleep_ms(100);

        self.accel_range = .@"2G";
        self.gyro_range = .@"250d";

        // Wait for device to complete reset
        var timeout: usize = 1000;
        while ((try self.read_reg(.pwr_mgmt_1, regs.PWR_MGMT_1)).DEVICE_RESET) {
            timeout -= 1;
            if (timeout == 0) {
                return Error.Timeout;
            }
            self.clock.sleep_ms(1);
        }

        try self.modify_reg(.user_ctrl, regs.USER_CTRL, .{
            .SIG_COND_RESET = true,
            .I2C_MST_RESET = true,
            .FIFO_RESET = true,
        });

        self.clock.sleep_ms(100);
    }

    pub fn set_clock_source(self: MPU_6050, source: ClockSource) Error!void {
        try self.modify_reg(.pwr_mgmt_1, regs.PWR_MGMT_1, .{
            .CLK_SEL = source,
        });
    }

    pub const ClockSource = enum(u3) {
        /// Internal 8MHz oscillator. This is the default on reset but not
        /// recommended.
        internal = 0,
        /// PLL with X axis gyroscope reference. This is set by `init`.
        x_ref = 1,
        /// PLL with Y axis gyroscope reference.
        y_ref = 2,
        /// PLL with Z axis gyroscope reference.
        z_ref = 3,
        /// PLL with external 32.768kHz reference.
        ext_32k = 4,
        /// PLL with external 19.2MHz reference.
        ext_19m = 5,
        /// Stops the clock and keeps the timing generator in reset.
        stop = 7,
    };

    pub fn set_sleep_enabled(self: MPU_6050, enabled: bool) Error!void {
        try self.modify_reg(.pwr_mgmt_1, regs.PWR_MGMT_1, .{
            .SLEEP = enabled,
        });
    }

    pub fn set_digital_lpf(self: MPU_6050, dlpf: Digital_LPF) Error!void {
        try self.modify_reg(.config, regs.CONFIG, .{
            .DLPF_CFG = dlpf,
        });
    }

    pub const Digital_LPF = enum(u3) {
        @"256Hz" = 0,
        @"188Hz" = 1,
        @"98Hz" = 2,
        @"42Hz" = 3,
        @"20Hz" = 4,
        @"10Hz" = 5,
        @"5Hz" = 6,
    };

    pub fn set_accel_range(self: *MPU_6050, range: AccelRange) Error!void {
        try self.modify_reg(.accel_config, regs.ACCEL_CONFIG, .{
            .AFS_SEL = range,
        });

        self.accel_range = range;
    }

    pub const AccelRange = enum(u2) {
        @"2G" = 0,
        @"4G" = 1,
        @"8G" = 2,
        @"16G" = 3,

        pub fn sensitivity(range: AccelRange) f32 {
            return switch (range) {
                .@"2G" => 16384,
                .@"4G" => 8192,
                .@"8G" => 4096,
                .@"16G" => 2048,
            };
        }

        pub fn scale(range: AccelRange) f32 {
            return 1.0 / range.sensitivity();
        }
    };

    pub fn set_accel_hpf(self: MPU_6050, filter: Accel_HPF) Error!void {
        try self.modify_reg(.accel_config, regs.ACCEL_CONFIG, .{
            .HPF_CFG = filter,
        });
    }

    pub const Accel_HPF = enum(u3) {
        none = 0,
        @"5Hz" = 1,
        @"2.5Hz" = 2,
        @"1.25Hz" = 3,
        @"0.63Hz" = 4,
        hold = 7,
    };

    pub fn set_accel_self_test(self: MPU_6050, enable: packed struct(u3) {
        x: bool,
        y: bool,
        z: bool,
    }) Error!void {
        try self.modify_reg(.accel_config, regs.ACCEL_CONFIG, .{
            .XA_ST = enable.x,
            .YA_ST = enable.y,
            .ZA_ST = enable.z,
        });
    }

    pub fn set_gyro_range(self: *MPU_6050, range: GyroRange) Error!void {
        try self.modify_reg(.gyro_config, regs.GYRO_CONFIG, .{
            .FS_SEL = range,
        });

        self.gyro_range = range;
    }

    pub const GyroRange = enum(u2) {
        @"250d" = 0,
        @"500d" = 1,
        @"1000d" = 2,
        @"2000d" = 3,

        pub fn sensitivity(range: GyroRange) f32 {
            return switch (range) {
                .@"250d" => 131,
                .@"500d" => 65.5,
                .@"1000d" => 32.8,
                .@"2000d" => 16.4,
            };
        }

        pub fn scale(range: GyroRange) f32 {
            return 1.0 / range.sensitivity();
        }
    };

    pub fn set_gyro_self_test(self: MPU_6050, enable: packed struct(u3) {
        x: bool,
        y: bool,
        z: bool,
    }) Error!void {
        try self.modify_reg(.gyro_config, regs.GYRO_CONFIG, .{
            .XG_ST = enable.x,
            .YG_ST = enable.y,
            .ZG_ST = enable.z,
        });
    }

    pub fn read_accel_raw(self: MPU_6050) Error!AccelDataRaw {
        const data = try self.read_raw_data(.acc_regx_h, 3);
        return .{
            .x = data[0],
            .y = data[1],
            .z = data[2],
        };
    }

    /// Acceleration in g.
    pub fn read_accel(self: MPU_6050) Error!AccelData {
        const raw = try self.read_accel_raw();
        const scale = self.accel_range.scale();
        return .{
            .x = @as(f32, @floatFromInt(raw.x)) * scale,
            .y = @as(f32, @floatFromInt(raw.y)) * scale,
            .z = @as(f32, @floatFromInt(raw.z)) * scale,
        };
    }

    pub fn read_temp_raw(self: MPU_6050) Error!i16 {
        return try self.read_raw_data(.temp_out_h, 1)[0];
    }

    pub fn read_temp(self: MPU_6050) Error!f32 {
        return @as(f32, @floatFromInt(try self.read_temp_raw())) * TEMP_SCALE + TEMP_OFFSET;
    }

    pub fn read_gyro_raw(self: MPU_6050) Error!GyroDataRaw {
        const data = try self.read_raw_data(.gyro_regx_h, 3);
        return .{
            .x = data[0],
            .y = data[1],
            .z = data[2],
        };
    }

    /// Angular velocity in °/s.
    pub fn read_gyro(self: MPU_6050) Error!GyroData {
        const raw = try self.read_gyro_raw();
        const scale = self.gyro_range.scale();
        return .{
            .x = @as(f32, @floatFromInt(raw.x)) * scale,
            .y = @as(f32, @floatFromInt(raw.y)) * scale,
            .z = @as(f32, @floatFromInt(raw.z)) * scale,
        };
    }

    pub fn read_accel_temp_gyro_raw(self: MPU_6050) Error!struct {
        accel: AccelDataRaw,
        temp: i16,
        gyro: GyroDataRaw,
    } {
        const data = try self.read_raw_data(.acc_regx_h, 7);
        return .{
            .accel = .{
                .x = data[0],
                .y = data[1],
                .z = data[2],
            },
            .temp = data[3],
            .gyro = .{
                .x = data[4],
                .y = data[5],
                .z = data[6],
            },
        };
    }

    /// Acceleration in g, temperature in °C, angular velocity in °/s.
    pub fn read_accel_temp_gyro(self: MPU_6050) Error!struct {
        accel: AccelData,
        temp: f32,
        gyro: GyroData,
    } {
        const raw = try self.read_accel_temp_gyro_raw();
        const accel_scale = self.accel_range.scale();
        const gyro_scale = self.gyro_range.scale();
        return .{
            .accel = .{
                .x = @as(f32, @floatFromInt(raw.accel.x)) * accel_scale,
                .y = @as(f32, @floatFromInt(raw.accel.y)) * accel_scale,
                .z = @as(f32, @floatFromInt(raw.accel.z)) * accel_scale,
            },
            .temp = @as(f32, @floatFromInt(raw.temp)) * TEMP_SCALE + TEMP_OFFSET,
            .gyro = .{
                .x = @as(f32, @floatFromInt(raw.gyro.x)) * gyro_scale,
                .y = @as(f32, @floatFromInt(raw.gyro.y)) * gyro_scale,
                .z = @as(f32, @floatFromInt(raw.gyro.z)) * gyro_scale,
            },
        };
    }

    pub const AccelDataRaw = struct {
        x: i16,
        y: i16,
        z: i16,
    };

    pub const AccelData = struct {
        x: f32,
        y: f32,
        z: f32,
    };

    pub const GyroDataRaw = struct {
        x: i16,
        y: i16,
        z: i16,
    };

    pub const GyroData = struct {
        x: f32,
        y: f32,
        z: f32,
    };

    fn write_byte(self: MPU_6050, reg: Register, value: u8) Error!void {
        try self.dev.connect();
        defer self.dev.disconnect();

        try self.dev.write(&.{ @backingInt(reg), value });
    }

    fn read_byte(self: MPU_6050, reg: Register) Error!u8 {
        try self.dev.connect();
        defer self.dev.disconnect();

        var value: u8 = undefined;
        try self.dev.write_then_read(&.{@backingInt(reg)}, (&value)[0..1]);
        return value;
    }

    fn read_raw_data(self: MPU_6050, reg: Register, comptime n: usize) Error![n]i16 {
        try self.dev.connect();
        defer self.dev.disconnect();

        var buf: [2 * n]u8 = undefined;
        try self.dev.write_then_read(&.{@backingInt(reg)}, &buf);
        var out: [n]i16 = undefined;
        inline for (0..n) |i| {
            out[i] = @bitCast(@as(u16, buf[2 * i]) << 8 | buf[2 * i + 1]);
        }
        return out;
    }

    inline fn read_reg(self: MPU_6050, reg: Register, T: type) Error!T {
        return @bitCast(try self.read_byte(reg));
    }

    inline fn modify_reg(self: MPU_6050, reg: Register, T: type, fields: anytype) Error!void {
        const current_val = try self.read_reg(reg, T);

        var val: T = @bitCast(current_val);
        inline for (@typeInfo(@TypeOf(fields)).@"struct".field_names) |field_name| {
            @field(val, field_name) = @field(fields, field_name);
        }

        try self.write_byte(reg, @bitCast(val));
    }

    pub const Register = enum(u8) {
        config = 0x1a,
        gyro_config = 0x1b,
        accel_config = 0x1c,
        mot_thr = 0x1F,
        motion_duration = 0x20,
        gyro_regx_h = 0x43,
        gyro_regy_h = 0x45,
        gyro_regz_h = 0x47,
        acc_regx_h = 0x3b,
        temp_out_h = 0x41,
        user_ctrl = 0x6a,
        pwr_mgmt_1 = 0x6b,
        whoami = 0x75,
        _,
    };

    pub const regs = struct {
        pub const CONFIG = packed struct(u8) {
            DLPF_CFG: Digital_LPF,
            EXT_SYNC_SET: u3,
            reserved6: u2,
        };

        pub const GYRO_CONFIG = packed struct(u8) {
            reserved0: u3,
            FS_SEL: GyroRange,
            ZG_ST: bool,
            YG_ST: bool,
            XG_ST: bool,
        };

        pub const ACCEL_CONFIG = packed struct(u8) {
            HPF_CFG: Accel_HPF,
            AFS_SEL: AccelRange,
            ZA_ST: bool,
            YA_ST: bool,
            XA_ST: bool,
        };

        pub const USER_CTRL = packed struct(u8) {
            SIG_COND_RESET: bool,
            I2C_MST_RESET: bool,
            FIFO_RESET: bool,
            reserved3: u1,
            I2C_IF_DIS: bool,
            I2C_MST_EN: bool,
            FIFO_EN: bool,
            reserved7: u1,
        };

        pub const PWR_MGMT_1 = packed struct(u8) {
            CLK_SEL: ClockSource,
            TEMP_DIS: bool,
            reserved4: u1,
            CYCLE: bool,
            SLEEP: bool,
            DEVICE_RESET: bool,
        };
    };
};

const std = @import("std");
const IMU = @import("../base/IMU.zig");
const I2C_Device = @import("../base/I2C_Device.zig");
const Digital_IO = @import("../base/Digital_IO.zig");
const ChipClock = @import("../imu/time_sync.zig").ChipClock;

// RM-MPU-6000A-00 Rev 4.2 §§4.2–4.5: whole-millihertz dividers and DLPF tables.
const stream_rates = [_]u32{ 10_000, 12_500, 15_625, 20_000, 25_000, 31_250, 40_000, 50_000, 62_500, 100_000, 125_000, 200_000, 250_000, 500_000, 1_000_000 };
const stream_accel_ranges = [_]u16{ 2, 4, 8, 16 };
const stream_gyro_ranges = [_]u16{ 250, 500, 1000, 2000 };
const accel_bw = [_]u32{ 260_000, 184_000, 94_000, 44_000, 21_000, 10_000, 5_000 };
const gyro_bw = [_]u32{ 256_000, 188_000, 98_000, 42_000, 20_000, 10_000, 5_000 };
const filter_delay_us = [_]u32{ 0, 2000, 3000, 4900, 8500, 13800, 19000 };

fn wire_us(bytes: u64, scl: u32) u64 {
    return (bytes * 9_000_000 + scl - 1) / scl;
}

/// Caller-owned foreground stream; only interrupt and pending may run in an ISR.
pub fn Stream(comptime decode_frames: u16) type {
    if (decode_frames == 0) @compileError("IMU decode storage must hold a frame");
    const limit = @min(decode_frames, 42); // PS-MPU-6000A-00 §7.17: 1024 bytes.
    return struct {
        const Self = @This();
        const Phase = enum { off, idle, sampling, streaming, faulted };
        const Sync = ChipClock(u32);
        bus: I2C_Device,
        address: I2C_Device.Address,
        clock: ClockDevice,
        int1: ?Digital_IO,
        scl_hz: u32,
        max_read_bytes: usize,
        phase: Phase = .off,
        applied: ?IMU.Applied = null,
        irq: std.atomic.Value(bool) = .init(false),
        data_ready_seen: bool = false,
        ready_revision: u32 = 0,
        serviced_ready_revision: ?u32 = null,
        overflow_seen: bool = false,
        registers: [4]u8 = @splat(0), // divider, filter, gyro, accel
        consumed: u32 = 0,
        remainder_count: ?u16 = null,
        threshold: u16 = 1024,
        startup_frames: u32 = 0,
        settle_until: u64 = 0,
        sync: Sync = .{},
        last_host: ?u64 = null,
        gap: bool = false,
        deferred_error: ?IMU.Error = null,
        pending_loss: bool = false,
        pending_progress: bool = false,
        discarding: bool = false,
        service_loss_risk: ?bool = null,
        earliest_deliverable_us: u64 = 0,
        fifo_loss_reported: bool = false,
        output: [@as(usize, limit) * 12]u8 = undefined,

        pub fn create(bus: I2C_Device, address: I2C_Device.Address, clock: ClockDevice, int1: ?Digital_IO, scl_hz: u32, max_read_bytes: usize) Self {
            return .{ .bus = bus, .address = address, .clock = clock, .int1 = int1, .scl_hz = scl_hz, .max_read_bytes = max_read_bytes };
        }
        pub fn imu(self: *Self) IMU {
            return IMU.bind(Self, self);
        }
        pub fn capabilities(self: *Self) IMU.Capabilities {
            return .{ .accel_ranges_g = &stream_accel_ranges, .gyro_ranges_dps = &stream_gyro_ranges, .rates_mhz = &stream_rates, .fifo_frames = 85, .max_batch_frames = limit, .chip_timestamp = false, .interrupt = self.int1 != null, .events = .{}, .bandwidth_select = true };
        }
        fn now(self: *Self) u64 {
            return self.clock.get_time_since_boot().to_us();
        }
        const LossEvidence = enum { acknowledged_ready, known_span, unknown_integrity };
        fn record_stream_loss(self: *Self, evidence: LossEvidence) bool {
            const potentially_deliverable = switch (evidence) {
                .acknowledged_ready => (self.service_loss_risk != null or self.data_ready_seen) and (self.service_loss_risk orelse (self.now() >= self.earliest_deliverable_us)),
                .known_span => self.service_loss_risk orelse (self.now() >= self.earliest_deliverable_us),
                .unknown_integrity => self.now() >= self.earliest_deliverable_us,
            };
            // Sole loss predicate; acknowledgement and discard are distinct.
            const loss = self.phase == .streaming and !self.discarding and potentially_deliverable;
            if (loss and !self.fifo_loss_reported) {
                self.pending_loss = true;
                self.fifo_loss_reported = true;
                self.gap = self.last_host != null;
            }
            return loss;
        }
        fn fault(self: *Self, err: IMU.Error) IMU.Error {
            _ = self.record_stream_loss(.acknowledged_ready);
            self.abandon_ready();
            self.phase = .faulted;
            self.applied = null;
            return err;
        }
        fn read(self: *Self, reg: u8, out: []u8) IMU.Error!void {
            self.bus.write_then_read(self.address, &.{reg}, out) catch return self.fault(error.BusError);
        }
        fn byte(self: *Self, reg: u8) IMU.Error!u8 {
            var data: [1]u8 = undefined;
            try self.read(reg, &data);
            return data[0];
        }
        fn write(self: *Self, reg: u8, value: u8) IMU.Error!void {
            self.bus.write(self.address, &.{ reg, value }) catch return self.fault(error.BusError);
        }
        fn take_deferred_error(self: *Self) IMU.Error!void {
            const err = self.deferred_error orelse return;
            self.deferred_error = null;
            return err;
        }
        fn require(self: *Self, phase: Phase) IMU.Error!void {
            try self.take_deferred_error();
            if (self.phase == .off) return error.NotInitialized;
            if (self.phase == .faulted) return error.Faulted;
            if (self.phase != phase) return error.Busy;
        }
        fn check_power(self: *Self) IMU.Error!void {
            if (try self.byte(0x6b) != 1) return self.fault(error.Faulted);
        }
        fn abandon_ready(self: *Self) void {
            self.pending_progress = self.pending_progress or self.data_ready_seen;
            self.data_ready_seen = false;
        }

        fn status(self: *Self) IMU.Error!void {
            const bits = try self.byte(0x3a); // RM §4.16: read clears flags.
            if (bits & 1 != 0) {
                self.data_ready_seen = true;
                self.ready_revision +%= 1;
                // New post-count readiness can describe a successor outside
                // an excluded prefix; retain positive prior span evidence.
                if (self.service_loss_risk == false) self.service_loss_risk = null;
            }
            self.overflow_seen = self.overflow_seen or bits & 0x10 != 0;
            // Retain acknowledged loss before another transfer can fail.
            if (bits & 0x10 != 0 and !self.record_stream_loss(.unknown_integrity)) self.pending_progress = true;
        }
        pub fn init(self: *Self) IMU.Error!void {
            try self.take_deferred_error();
            if (self.phase != .off and self.phase != .faulted) return error.Busy;
            self.abandon_ready();
            if (try self.byte(0x75) != 0x68) return self.fault(error.NotFound);
            try self.write(0x6b, 1);
            if (try self.byte(0x6b) != 1) return self.fault(error.Faulted);
            try self.write(0x6b, 0x80);
            self.clock.sleep_ms(100); // RM §4.28 note: reset waits, no intervening access.
            if (try self.byte(0x6b) != 0x40) return self.fault(error.Faulted);
            if (try self.byte(0x75) != 0x68) return self.fault(error.NotFound);
            try self.write(0x68, 7);
            self.clock.sleep_ms(100);
            try self.write(0x6b, 1);
            try self.write(0x6c, 0x3f); // RM §4.29: axes in standby.
            try self.write(0x37, 0);
            try self.write(0x6a, 0);
            self.applied = null;
            self.registers = @splat(0);
            self.abandon_ready();
            self.overflow_seen = false;
            self.fifo_loss_reported = false;
            self.phase = .idle;
        }
        pub fn deinit(self: *Self) void {
            const phase = self.phase;
            if (phase == .off) return;
            self.discarding = true;
            defer self.discarding = false;
            // Snapshot the phase: any failed step faults the driver, but must
            // not change which remaining stop steps cleanup attempts.
            if (phase != .idle) {
                self.write(0x38, 0) catch {};
                self.write(0x6c, 0x3f) catch {};
                if (phase == .streaming or phase == .faulted) self.write(0x6a, 0) catch {};
                self.status() catch {};
            }
            self.write(0x6b, 0x40) catch {};
            self.abandon_ready();
            self.phase = .off;
            self.applied = null;
            self.sync.rebase();
        }
        pub fn configure(self: *Self, cfg: IMU.Config) IMU.Error!IMU.Applied {
            try self.require(.idle);
            if (cfg.mag_rate_mhz != null or cfg.batch_frames > limit or (cfg.accel_range_g == null and cfg.gyro_range_dps == null)) return error.InvalidConfig;
            if (self.scl_hz == 0 or self.scl_hz > 400_000 or self.max_read_bytes < 14) return error.InvalidConfig;
            const rate = for (stream_rates) |rate| {
                if (rate >= cfg.rate_mhz) break rate;
            } else return error.InvalidConfig;
            const ai = std.mem.indexOfScalar(u16, &stream_accel_ranges, cfg.accel_range_g orelse 2) orelse return error.InvalidConfig;
            const gi = std.mem.indexOfScalar(u16, &stream_gyro_ranges, cfg.gyro_range_dps orelse 250) orelse return error.InvalidConfig;
            const ceiling = cfg.bandwidth_mhz orelse (rate / 2);
            const filter = for (accel_bw, gyro_bw, 0..) |a, g, i| {
                if ((cfg.bandwidth_mhz != null or i != 0) and a <= ceiling and g <= ceiling) break i;
            } else return error.InvalidConfig;
            const divider = (if (filter == 0) @as(u32, 8_000_000) else 1_000_000) / rate - 1;
            if (divider > 255) return error.InvalidConfig;
            const fast: u64 = (@as(u64, rate) * 11 + 9) / 10;
            const burst_frames = @min(self.max_read_bytes / 12, cfg.batch_frames);
            const bursts = if (burst_frames > 0) (@as(u64, cfg.batch_frames) + burst_frames - 1) / burst_frames else 0;
            const fixed = wire_us(32, self.scl_hz);
            const drain = wire_us(@as(u64, cfg.batch_frames) * 12 + bursts * 3, self.scl_hz);
            const reset = wire_us(16, self.scl_hz);
            const batch_period = @as(u64, cfg.batch_frames) * 1_000_000_000 / fast;
            if (cfg.batch_frames != 0 and (fixed + drain + reset > batch_period / 2 or fixed + drain + reset + 1730 > batch_period or
                (self.int1 != null and wire_us(32, self.scl_hz) > 500_000_000 / fast))) return error.InvalidConfig;
            const guard = (fast * (wire_us(5, self.scl_hz) + drain) + 999_999_999) / 1_000_000_000 + 1;
            const deadline = ((85 -| (@as(u64, cfg.batch_frames) + guard)) * 1_000_000_000 / fast) -| fixed;
            const regs_cfg = [4]u8{ @intCast(divider), @intCast(filter), @as(u8, @intCast(gi)) << 3, @as(u8, @intCast(ai)) << 3 };
            for (regs_cfg, 0..) |value, i| try self.write(@intCast(0x19 + i), value);
            const applied: IMU.Applied = .{ .rate_mhz = rate, .accel_range_g = cfg.accel_range_g, .gyro_range_dps = cfg.gyro_range_dps, .batch_frames = cfg.batch_frames, .accel_ng_per_lsb = if (cfg.accel_range_g != null) @intCast((@as(u64, 1_000_000_000) * cfg.accel_range_g.? + 16384) / 32768) else 0, .gyro_ndps_per_lsb = if (cfg.gyro_range_dps != null) ([_]u32{ 7_633_588, 15_267_176, 30_487_805, 60_975_610 })[gi] else 0, .service_deadline_us = if (cfg.batch_frames != 0) @intCast(deadline) else null, .accel_bandwidth_mhz = if (cfg.accel_range_g != null) accel_bw[filter] else null, .gyro_bandwidth_mhz = if (cfg.gyro_range_dps != null) gyro_bw[filter] else null };
            self.threshold = @intCast(1024 -| (guard * 12));
            self.registers = regs_cfg;
            self.applied = applied;
            const nominal = @divTrunc(@as(i64, 1_000_000_000) << 16, rate);
            self.sync = Sync.init(nominal, @max(1_000_000, @as(u64, @intCast(nominal)) * 256 / 65536));
            return applied;
        }
        pub fn configure_events(self: *Self, cfg: IMU.EventConfig) IMU.Error!void {
            try self.require(.idle);
            if (@as(u8, @bitCast(cfg.enabled)) != 0) return error.InvalidConfig;
        }
        fn reset_fifo(self: *Self) IMU.Error!void {
            // RM-MPU-6000A-00 Rev 4.2 §§4.6, 4.27: USER_CTRL.FIFO_EN=0
            // blocks both reads and writes (unlike ICM-20948). Keep it clear
            // across the self-clearing reset and source-layout write.
            try self.write(0x6a, 0);
            try self.write(0x6a, 4);
            try self.write(0x23, 0x78);
            const enabled_at = self.now();
            try self.write(0x6a, 0x40);
            try self.status();
            self.abandon_ready();
            self.overflow_seen = false;
            self.fifo_loss_reported = false;
            self.consumed = 0;
            if (self.applied) |a| self.startup_frames = @intCast((@as(u64, 60_000 + filter_delay_us[self.registers[1]]) * a.rate_mhz * 11 + 9_999_999_999) / 10_000_000_000);
            if (self.applied) |a| {
                const fast = (@as(u64, a.rate_mhz) * 11 + 9) / 10;
                self.earliest_deliverable_us = enabled_at + @as(u64, self.startup_frames) * 1_000_000_000 / fast;
            }
            self.remainder_count = null;
            self.sync.rebase();
        }
        pub fn start(self: *Self, options: IMU.Start) IMU.Error!void {
            try self.require(.idle);
            const a = self.applied orelse return error.NotConfigured;
            if (options.stream and (a.batch_frames == 0 or a.accel_range_g == null or a.gyro_range_dps == null)) return error.InvalidConfig;
            self.abandon_ready();
            self.overflow_seen = false;
            self.fifo_loss_reported = false;
            self.last_host = null;
            self.gap = false;
            try self.write(0x6c, (if (a.accel_range_g == null) @as(u8, 0x38) else 0) | (if (a.gyro_range_dps == null) @as(u8, 7) else 0));
            try self.write(0x38, 1);
            const settle = 60_000 + filter_delay_us[self.registers[1]]; // PS §6.1, §6.6 and RM §4.3; Linux 60 ms policy.
            self.settle_until = self.now() + settle;
            self.startup_frames = @intCast((@as(u64, settle) * a.rate_mhz * 11 + 9_999_999_999) / 10_000_000_000);
            if (options.stream) {
                try self.reset_fifo();
                try self.write(0x38, 0x11);
            }
            self.phase = if (options.stream) .streaming else .sampling;
        }
        pub fn stop(self: *Self) IMU.Error!void {
            try self.take_deferred_error();
            if (self.phase == .idle) return;
            if (self.phase == .off) return error.NotInitialized;
            if (self.phase == .faulted) return error.Faulted;
            self.discarding = true;
            defer self.discarding = false;
            const streamed = self.phase == .streaming;
            try self.write(0x38, 0);
            try self.write(0x6c, 0x3f);
            if (streamed) try self.write(0x6a, 0);
            try self.status();
            self.abandon_ready();
            self.overflow_seen = false;
            self.phase = .idle;
        }
        pub fn interrupt(self: *Self) void {
            self.irq.store(true, .release);
        }
        pub fn pending(self: *Self) bool {
            return self.irq.load(.acquire);
        }
        pub fn next_event(_: *Self) ?IMU.MotionEvent {
            return null;
        }
        fn decode(data: []const u8, a: IMU.Applied, at: u64, gyro_offset: usize) IMU.Frame {
            var frame: IMU.Frame = .{ .timestamp_us = at, .accel = @splat(0), .gyro = @splat(0), .flags = .{ .accel = a.accel_range_g != null, .gyro = a.gyro_range_dps != null, .gap_before = false } };
            for (0..3) |i| {
                frame.accel[i] = std.mem.readInt(i16, data[2 * i ..][0..2], .big);
                frame.gyro[i] = std.mem.readInt(i16, data[gyro_offset + 2 * i ..][0..2], .big);
            }
            return frame;
        }
        pub fn read_frame(self: *Self) IMU.Error!IMU.Frame {
            try self.require(.sampling);
            if (self.now() < self.settle_until) return error.NotReady;
            if (!self.data_ready_seen) {
                try self.status();
                if (!self.data_ready_seen) {
                    try self.check_power();
                    return error.NotReady;
                }
            }
            var raw: [14]u8 = undefined;
            try self.read(0x3b, &raw);
            self.data_ready_seen = false;
            return decode(&raw, self.applied.?, self.now(), 8);
        }
        pub fn read_temperature(self: *Self) IMU.Error!i32 {
            if (self.phase != .streaming) try self.require(.sampling);
            var raw: [2]u8 = undefined;
            try self.read(0x41, &raw);
            return @divTrunc((@as(i32, std.mem.readInt(i16, &raw, .big)) + 521) * 1000, 340) + 35_000; // RM §4.18.
        }
        pub const SelfTest = struct { accel: [3]AxisTest, gyro: [3]AxisTest };
        pub const AxisTest = struct { passed: bool, response: f64, change: ?f64 };

        fn test_average(self: *Self) IMU.Error![6]f64 {
            try self.status();
            self.abandon_ready();
            var end = self.now();
            var sum: [6]f64 = @splat(0);
            for (0..50) |_| {
                while (true) {
                    try self.status();
                    if (self.data_ready_seen) break;
                    if (self.now() -| end >= 2223) return self.fault(error.Timeout);
                    self.clock.sleep_us(100);
                }
                var raw: [14]u8 = undefined;
                try self.read(0x3b, &raw);
                self.data_ready_seen = false;
                end = self.now();
                for (0..3) |i| {
                    sum[i] += @floatFromInt(std.mem.readInt(i16, raw[i * 2 ..][0..2], .big));
                    sum[3 + i] += @floatFromInt(std.mem.readInt(i16, raw[8 + i * 2 ..][0..2], .big));
                }
            }
            for (&sum) |*value| value.* /= 50;
            return sum;
        }
        pub fn self_test(self: *Self) IMU.Error!SelfTest {
            try self.require(.idle);
            // RM §4.1: ±8 g, ±250 dps; MotionDriver's 200 ms/50 sample policy.
            try self.write(0x19, 0);
            try self.write(0x1a, 1);
            try self.write(0x1b, 0);
            try self.write(0x1c, 0x10);
            try self.write(0x38, 1);
            try self.write(0x6c, 0);
            self.clock.sleep_ms(200);
            const normal = try self.test_average();
            try self.write(0x1b, 0xe0);
            try self.write(0x1c, 0xf0);
            self.clock.sleep_ms(200);
            const stimulated = try self.test_average();
            var codes: [4]u8 = undefined;
            try self.read(0x0d, &codes);
            var result: SelfTest = undefined;
            for (0..3) |i| {
                const ac: u8 = ((codes[i] >> 3) & 0x1c) | ((codes[3] >> @as(u3, @intCast(4 - 2 * i))) & 3);
                const gc = codes[i] & 0x1f;
                // RM §4.1: factory trim equations and signed Y gyro response.
                const at = if (ac == 0) 0 else 4096.0 * 0.34 * std.math.pow(f64, 0.92 / 0.34, (@as(f64, @floatFromInt(ac)) - 1) / 30);
                const gt = if (gc == 0) 0 else (if (i == 1) @as(f64, -1) else 1) * 25 * 131 * std.math.pow(f64, 1.046, @as(f64, @floatFromInt(gc)) - 1);
                const ar = stimulated[i] - normal[i];
                const gr = stimulated[i + 3] - normal[i + 3];
                const ach: ?f64 = if (ac == 0) null else (ar - at) / at;
                const gch: ?f64 = if (gc == 0) null else (gr - gt) / gt;
                result.accel[i] = .{ .passed = if (ach) |v| @abs(v) <= 0.14 else false, .response = ar, .change = ach };
                result.gyro[i] = .{ .passed = if (gch) |v| @abs(v) <= 0.14 else false, .response = gr, .change = gch };
            }
            try self.write(0x1b, self.registers[2]);
            try self.write(0x1c, self.registers[3]);
            try self.write(0x19, self.registers[0]);
            try self.write(0x1a, self.registers[1]);
            try self.write(0x38, 0);
            try self.write(0x6c, 0x3f);
            try self.status();
            self.abandon_ready();
            return result;
        }

        pub fn service(self: *Self, frames: []IMU.Frame) IMU.Error!IMU.Serviced {
            self.service_loss_risk = null;
            self.serviced_ready_revision = null;
            defer {
                self.service_loss_risk = null;
                self.serviced_ready_revision = null;
            }
            try self.take_deferred_error();
            // Reject the argument before any work, so it is never a deferred error.
            if (self.phase == .streaming and frames.len < self.applied.?.batch_frames) return error.InvalidConfig;
            var result: IMU.Serviced = .{ .frames = 0, .lost_frames = 0, .dropped_events = 0, .more = false, .drained = true, .lost_since_last = false };
            if (self.pending_loss or self.pending_progress) {
                if (self.pending_loss) {
                    result.lost_frames = null;
                    result.lost_since_last = true;
                }
                self.pending_loss = false;
                self.pending_progress = false;
                result.more = true;
                result.drained = false;
                return result;
            }
            self.service_active(frames, &result) catch |err| {
                if (self.pending_loss) {
                    self.pending_loss = false;
                    self.gap = self.last_host != null;
                    result.lost_frames = null;
                    result.lost_since_last = true;
                }
                const acknowledged = self.pending_progress;
                self.pending_progress = false;
                // Accounting is progress even when no frame survived the pass.
                // Return it once; the next fallible call gets the error without I/O.
                if (result.frames == 0 and !result.lost_since_last and result.dropped_events == 0 and !acknowledged) return err;
                self.deferred_error = err;
                result.more = true;
                result.drained = false;
                return result;
            };
            if (self.pending_loss) {
                result.lost_frames = null;
                result.lost_since_last = true;
                self.pending_loss = false;
            }
            if (self.pending_progress) {
                self.pending_progress = false;
                result.more = true;
                result.drained = false;
            }
            if (self.phase == .streaming and self.serviced_ready_revision != null and self.serviced_ready_revision.? == self.ready_revision) self.data_ready_seen = false;
            return result;
        }

        fn note_fifo_loss(self: *Self) void {
            if (!self.record_stream_loss(.unknown_integrity)) self.pending_progress = true;
        }
        fn note_data_abandonment(self: *Self) void {
            if (!self.record_stream_loss(.known_span)) self.pending_progress = true;
        }

        fn service_active(self: *Self, frames: []IMU.Frame, result: *IMU.Serviced) IMU.Error!void {
            if (self.phase == .off) return error.NotInitialized;
            if (self.phase == .faulted) return error.Faulted;
            _ = self.irq.swap(false, .acq_rel);
            if (self.phase == .idle) return;
            // A status latch already proves loss even if the next transfer fails.
            if (self.phase == .streaming and self.overflow_seen) self.note_fifo_loss();
            try self.check_power();
            try self.status();
            if (self.phase == .streaming and self.overflow_seen) self.note_fifo_loss();
            if (self.phase == .sampling) return;
            const a = self.applied.?;
            var count: u16 = 0;
            const slow: u32 = @intCast((10_000_000_000 + @as(u64, a.rate_mhz) * 9 - 1) / (@as(u64, a.rate_mhz) * 9));
            for (0..4) |_| {
                if (self.service_loss_risk == false) self.service_loss_risk = null;
                const before = self.now();
                var raw: [2]u8 = undefined;
                try self.read(0x72, &raw);
                const after = self.now();
                count = std.mem.readInt(u16, &raw, .big);
                // The known unreturned span includes both buffered and unread
                // frames. A partial successor can also be a deliverable sample.
                self.service_loss_risk = (self.service_loss_risk orelse false) or ((@as(u32, count) + 11) / 12 > self.startup_frames);
                if (count >= self.threshold or self.overflow_seen) break;
                if (count >= 12) {
                    if (Sync.frame_pair(self.consumed +% (count / 12 - 1), before, after, slow, @intCast(wire_us(5, self.scl_hz) + 1730))) |pair| {
                        _ = self.sync.observe(pair);
                        break;
                    }
                    self.sync.rejected_pairs +|= 1;
                } else break;
            }
            const prefix_ready_revision = self.ready_revision;
            const bad_remainder = count % 12 != 0 and self.remainder_count != null and self.remainder_count.? == count;
            self.remainder_count = if (count % 12 != 0) count else null;
            if (count >= self.threshold or self.overflow_seen or bad_remainder) {
                self.note_fifo_loss();
                try self.reset_fifo();
                return;
            }
            if (!self.sync.usable(self.now()) and count >= 12) {
                result.more = true;
                result.drained = false;
                return;
            }
            const take = @min(count / 12, a.batch_frames);
            var n: usize = 0;
            while (n < take) {
                const batch = @min(@as(usize, take) - n, self.max_read_bytes / 12);
                self.read(0x74, self.output[n * 12 ..][0 .. batch * 12]) catch |err| {
                    self.note_data_abandonment();
                    return err;
                };
                n += batch;
            }
            self.status() catch |err| {
                if (take != 0) self.note_data_abandonment();
                return err;
            };
            if (self.overflow_seen or (take != 0 and !self.sync.usable(self.now()))) {
                if (self.overflow_seen) self.note_fifo_loss() else self.note_data_abandonment();
                try self.reset_fifo();
                return;
            }
            for (0..take) |i| {
                const index = self.consumed +% @as(u32, @intCast(i));
                if (self.startup_frames != 0) {
                    self.startup_frames -= 1;
                    continue;
                }
                var stamp = @min(self.sync.host_time(index).?, self.now());
                if (self.last_host) |last| {
                    const period: u64 = @intCast(@divTrunc(self.sync.rate, 65536));
                    if (!self.gap) stamp = std.math.clamp(stamp, last +| period -| period / 8, last +| period +| period / 8);
                    stamp = @max(last, @min(stamp, self.now()));
                }
                var frame = decode(self.output[i * 12 ..][0..12], a, stamp, 6);
                frame.flags.gap_before = self.gap;
                frames[result.frames] = frame;
                result.frames += 1;
                self.gap = false;
                self.last_host = stamp;
            }
            if (take != 0 and count % 12 == 0 and count / 12 == take) self.serviced_ready_revision = prefix_ready_revision;
            self.consumed +%= take;
            if (self.remainder_count) |old| self.remainder_count = old - take * 12;
            result.more = count / 12 > take;
            result.drained = !result.more;
            return;
        }
    };
}

test "MPU stream interface instantiation" {
    var bus = I2C_Device.TestDevice.init(&.{ &.{0x68}, &.{1}, &.{0x40}, &.{0x68} }, true);
    defer bus.deinit();
    var clock: ClockDevice.TestDevice = .{};
    var dev = Stream(42).create(bus.i2c_device(), @fromBackingInt(0x68), clock.clock_device(), null, 400_000, 504);
    const imu = dev.imu();
    try imu.init();
    for ([_]bool{ false, true }) |accel_only| {
        _ = try imu.configure(.{
            .rate_mhz = 100_000,
            .accel_range_g = if (accel_only) 2 else null,
            .gyro_range_dps = if (accel_only) null else 250,
            .batch_frames = 42,
        });
        try std.testing.expectError(error.InvalidConfig, imu.start(.{ .stream = true }));
    }
    _ = try imu.configure(.{ .rate_mhz = 100_000, .accel_range_g = 2, .gyro_range_dps = 250, .batch_frames = 42 });
    try imu.configure_events(.{});
    try imu.start(.{ .stream = false });
    try std.testing.expectError(error.Busy, dev.self_test());
}

test "MPU every rate divider and filter, rounding, range scales and bandwidth" {
    var bus = I2C_Device.TestDevice.init(&.{ &.{0x68}, &.{1}, &.{0x40}, &.{0x68} }, true);
    defer bus.deinit();
    var clock: ClockDevice.TestDevice = .{};
    var dev = Stream(42).create(bus.i2c_device(), @fromBackingInt(0x68), clock.clock_device(), null, 400_000, 504);
    try dev.init();
    try std.testing.expectEqual(@as(u64, 200_000), clock.time);
    const filters = [_]u8{ 6, 6, 6, 5, 5, 5, 5, 4, 4, 3, 3, 2, 2, 1, 1 };
    for (stream_rates, filters) |rate, filter| {
        const a = try dev.configure(.{ .rate_mhz = rate - 1, .accel_range_g = 2, .gyro_range_dps = 250, .batch_frames = 42 });
        try std.testing.expectEqual(rate, a.rate_mhz);
        try std.testing.expectEqual(@as(u8, @intCast(1_000_000 / rate - 1)), dev.registers[0]);
        try std.testing.expectEqual(filter, dev.registers[1]);
    }
    for (stream_accel_ranges, 0..) |g, ai| {
        for (stream_gyro_ranges, 0..) |dps, gi| {
            const a = try dev.configure(.{ .rate_mhz = 31_250, .accel_range_g = g, .gyro_range_dps = dps, .batch_frames = 42, .bandwidth_mhz = 260_000 });
            try std.testing.expectEqual(@as(u8, 255), dev.registers[0]);
            try std.testing.expectEqual(@as(u8, 0), dev.registers[1]);
            try std.testing.expectEqual(@as(u8, @intCast(ai * 8)), dev.registers[3]);
            try std.testing.expectEqual(@as(u8, @intCast(gi * 8)), dev.registers[2]);
            try std.testing.expectEqual(([_]u32{ 61035, 122070, 244141, 488281 })[ai], a.accel_ng_per_lsb);
            try std.testing.expectEqual(([_]u32{ 7633588, 15267176, 30487805, 60975610 })[gi], a.gyro_ndps_per_lsb);
        }
    }
    try std.testing.expectError(error.InvalidConfig, dev.configure(.{ .rate_mhz = 25_000, .accel_range_g = 2, .gyro_range_dps = 250, .batch_frames = 42, .bandwidth_mhz = 260_000 }));
    try std.testing.expectError(error.InvalidConfig, dev.configure(.{ .rate_mhz = 1_000_001, .accel_range_g = 2, .gyro_range_dps = 250, .batch_frames = 42 }));
    try std.testing.expectError(error.InvalidConfig, dev.configure(.{ .rate_mhz = 100_000, .accel_range_g = 2, .gyro_range_dps = 250, .batch_frames = 42, .mag_rate_mhz = 10_000 }));
    for (0..8) |i| try std.testing.expectError(error.InvalidConfig, dev.configure_events(.{ .enabled = @bitCast(@as(u8, 1) << @as(u3, @intCast(i))) }));
}

test "MPU reset bytes, count high-byte latch, startup discard, remainder recovery and unknown loss" {
    var bus = I2C_Device.TestDevice.init(&.{ &.{0x68}, &.{1}, &.{0x40}, &.{0x68}, &.{0}, &.{1}, &.{0}, &.{ 0, 13 }, &.{ 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0 }, &.{0}, &.{1}, &.{0}, &.{ 0, 1 }, &.{0} }, true);
    defer bus.deinit();
    var clock: ClockDevice.TestDevice = .{};
    var dev = Stream(42).create(bus.i2c_device(), @fromBackingInt(0x68), clock.clock_device(), null, 400_000, 504);
    try dev.init();
    _ = try dev.configure(.{ .rate_mhz = 100_000, .accel_range_g = 2, .gyro_range_dps = 250, .batch_frames = 42 });
    try dev.start(.{ .stream = true });
    const start_packets = bus.packets.items;
    const reset_writes = [_][]const u8{ &.{ 0x6a, 0 }, &.{ 0x6a, 4 }, &.{ 0x23, 0x78 }, &.{ 0x6a, 0x40 }, &.{0x3a}, &.{ 0x38, 0x11 } };
    for (reset_writes, start_packets[start_packets.len - 6 ..]) |want, got| try std.testing.expectEqualSlices(u8, want, got);

    var frames: [42]IMU.Frame = undefined;
    const first = try dev.service(&frames);
    try std.testing.expectEqual(@as(usize, 0), first.frames);
    try std.testing.expectEqual(@as(?u32, 0), first.lost_frames);
    clock.elapse_time(100_000);
    const second = try dev.service(&frames);
    try std.testing.expect(second.lost_since_last and second.lost_frames == null);
}

test "MPU sampling latch survives service and temperature datasheet point" {
    var bus = I2C_Device.TestDevice.init(&.{ &.{0x68}, &.{1}, &.{0x40}, &.{0x68}, &.{1}, &.{1}, &.{ 0, 1, 0xff, 0xfe, 0x80, 0, 0, 0, 0, 2, 0xff, 0xfd, 0x7f, 0xff }, &.{ 0xfd, 0xf7 } }, true);
    defer bus.deinit();
    var clock: ClockDevice.TestDevice = .{};
    var dev = Stream(2).create(bus.i2c_device(), @fromBackingInt(0x68), clock.clock_device(), null, 400_000, 24);
    try dev.init();
    _ = try dev.configure(.{ .rate_mhz = 100_000, .accel_range_g = 2, .gyro_range_dps = 250, .batch_frames = 0 });
    try dev.start(.{ .stream = false });
    clock.elapse_time(100_000);
    _ = try dev.service(&.{});
    const frame = try dev.read_frame();
    try std.testing.expectEqual([3]i32{ 1, -2, -32768 }, frame.accel);
    try std.testing.expectEqual([3]i32{ 2, -3, 32767 }, frame.gyro);
    try std.testing.expectEqual(@as(i32, 35000), try dev.read_temperature());
}

test "MPU self test factory trims, signed Y, zero codes and register restoration" {
    const normal: [14]u8 = @splat(0);
    const Case = struct { zero: bool = false, accel: i16, gyro: i16, pass: bool };
    for ([_]Case{ .{ .zero = true, .accel = 0, .gyro = 0, .pass = false }, .{ .accel = 1393, .gyro = 3275, .pass = true }, .{ .accel = 1587, .gyro = 3733, .pass = true }, .{ .accel = 1588, .gyro = 3734, .pass = false }, .{ .accel = 1197, .gyro = 2816, .pass = false } }) |case| {
        const zero_codes = case.zero;
        var stimulated: [14]u8 = @splat(0);
        for (0..3) |i| {
            std.mem.writeInt(i16, stimulated[i * 2 ..][0..2], case.accel, .big);
            std.mem.writeInt(i16, stimulated[8 + i * 2 ..][0..2], if (i == 1) -case.gyro else case.gyro, .big);
        }
        var script: [208][]const u8 = undefined;
        script[0] = &.{0x68};
        script[1] = &.{1};
        script[2] = &.{0x40};
        script[3] = &.{0x68};
        var at: usize = 4;
        for (0..2) |stage| {
            script[at] = &.{0};
            at += 1;
            for (0..50) |_| {
                script[at] = &.{1};
                at += 1;
                script[at] = if (stage == 0 or zero_codes) &normal else &stimulated;
                at += 1;
            }
        }
        script[at] = if (zero_codes) &.{ 0, 0, 0, 0 } else &.{ 1, 1, 1, 0x15 };
        script[at + 1] = &.{0};
        var bus = I2C_Device.TestDevice.init(&script, true);
        defer bus.deinit();
        var clock: ClockDevice.TestDevice = .{};
        var traced: StreamFaultBus = .{ .inner = bus.i2c_device(), .clock = &clock };
        var dev = Stream(42).create(traced.bus(), @fromBackingInt(0x68), clock.clock_device(), null, 400_000, 504);
        try dev.init();
        const result = try dev.self_test();
        for (result.accel, result.gyro) |accel, gyro| {
            try std.testing.expectEqual(case.pass, accel.passed);
            try std.testing.expectEqual(case.pass, gyro.passed);
            try std.testing.expectEqual(zero_codes, accel.change == null);
            try std.testing.expectEqual(zero_codes, gyro.change == null);
        }
        try std.testing.expect(dev.phase == .idle);
        try std.testing.expectEqual(@as(u64, 600_000), clock.time);
        for (traced.access_times[0..traced.accesses]) |time| {
            try std.testing.expect(time == 0 or time == 100_000 or time == 200_000 or time == 400_000 or time == 600_000);
        }
        const packets = bus.packets.items;
        const restored = [_][]const u8{ &.{ 0x1b, 0 }, &.{ 0x1c, 0 }, &.{ 0x19, 0 }, &.{ 0x1a, 0 }, &.{ 0x38, 0 }, &.{ 0x6c, 0x3f }, &.{0x3a} };
        for (restored, packets[packets.len - 7 ..]) |want, got| try std.testing.expectEqualSlices(u8, want, got);
    }
}

test "MPU count threshold and post burst overflow discard the pass" {
    const zeros: [504]u8 = @splat(0);
    for ([_]bool{ false, true }) |after_burst| {
        var count: [2]u8 = undefined;
        var bus = I2C_Device.TestDevice.init(&.{ &.{0x68}, &.{1}, &.{0x40}, &.{0x68}, &.{0}, &.{1}, &.{0}, &count, if (after_burst) &zeros else &.{0}, &.{0x10}, &.{0} }, true);
        defer bus.deinit();
        var clock: ClockDevice.TestDevice = .{};
        var dev = Stream(42).create(bus.i2c_device(), @fromBackingInt(0x68), clock.clock_device(), null, 400_000, 504);
        try dev.init();
        _ = try dev.configure(.{ .rate_mhz = 100_000, .accel_range_g = 2, .gyro_range_dps = 250, .batch_frames = 42 });
        std.mem.writeInt(u16, &count, dev.threshold - @as(u16, if (after_burst) 1 else 0), .big);
        try dev.start(.{ .stream = true });
        clock.elapse_time(1_000_000);
        var frames: [42]IMU.Frame = undefined;
        const result = try dev.service(&frames);
        try std.testing.expectEqual(@as(usize, 0), result.frames);
        try std.testing.expect(result.lost_since_last and result.lost_frames == null);
        try std.testing.expectEqual(@as(u32, 0), dev.consumed);
        try std.testing.expect(dev.sync.latest == null);
    }
}

test "MPU self test bounded data ready timeout faults" {
    var script: [40][]const u8 = @splat(&.{0});
    script[0] = &.{0x68};
    script[1] = &.{1};
    script[2] = &.{0x40};
    script[3] = &.{0x68};
    var bus = I2C_Device.TestDevice.init(&script, true);
    defer bus.deinit();
    var clock: ClockDevice.TestDevice = .{};
    var dev = Stream(42).create(bus.i2c_device(), @fromBackingInt(0x68), clock.clock_device(), null, 400_000, 504);
    try dev.init();
    try std.testing.expectError(error.Timeout, dev.self_test());
    try std.testing.expect(dev.phase == .faulted);
    try std.testing.expect(clock.time >= 402_223 and clock.time <= 402_400);
}

test "MPU no pin admission at 400 and 100 kHz plus deadline" {
    for ([_]u32{ 400_000, 100_000 }) |scl| {
        var bus = I2C_Device.TestDevice.init(&.{ &.{0x68}, &.{1}, &.{0x40}, &.{0x68} }, true);
        defer bus.deinit();
        var clock: ClockDevice.TestDevice = .{};
        var dev = Stream(42).create(bus.i2c_device(), @fromBackingInt(0x68), clock.clock_device(), null, scl, 504);
        try dev.init();
        _ = try dev.configure(.{ .rate_mhz = if (scl == 400_000) 1_000_000 else 250_000, .accel_range_g = 2, .gyro_range_dps = 250, .batch_frames = 42 });
        if (scl == 100_000) try std.testing.expectError(error.InvalidConfig, dev.configure(.{ .rate_mhz = 500_000, .accel_range_g = 2, .gyro_range_dps = 250, .batch_frames = 42 }));
        const a = try dev.configure(.{ .rate_mhz = 100_000, .accel_range_g = 2, .gyro_range_dps = 250, .batch_frames = 42 });
        if (scl == 400_000) try std.testing.expectEqual(@as(?u32, 362916), a.service_deadline_us);
    }
}

const StreamFaultBus = struct {
    inner: I2C_Device,
    write_count: usize = 0,
    fail_at: ?usize = null,
    read_count: usize = 0,
    fail_read_at: ?usize = null,
    clock: ?*ClockDevice.TestDevice = null,
    count_delay_us: u64 = 0,
    fifo_delay_us: u64 = 0,
    pulse: ?*std.atomic.Value(bool) = null,
    access_times: [512]u64 = undefined,
    accesses: usize = 0,
    fn record(self: *StreamFaultBus) void {
        if (self.clock) |clock| {
            self.access_times[self.accesses] = clock.time;
            self.accesses += 1;
        }
    }
    fn bus(self: *StreamFaultBus) I2C_Device {
        return .{ .ptr = self, .vtable = &.{ .writev_fn = write, .readv_fn = null, .writev_then_readv_fn = read } };
    }
    fn write(ptr: *anyopaque, address: I2C_Device.Address, chunks: []const []const u8) I2C_Device.InterfaceError!void {
        const self: *StreamFaultBus = @ptrCast(@alignCast(ptr));
        self.record();
        const fail = self.fail_at == self.write_count;
        self.write_count += 1;
        try self.inner.writev(address, chunks);
        if (fail) return error.NoAcknowledge;
    }
    fn read(ptr: *anyopaque, address: I2C_Device.Address, writes: []const []const u8, reads: []const []u8) I2C_Device.InterfaceError!void {
        const self: *StreamFaultBus = @ptrCast(@alignCast(ptr));
        self.record();
        const fails = self.fail_read_at == self.read_count;
        self.read_count += 1;
        if (self.pulse) |pulse| pulse.store(true, .release);
        if (writes[0][0] == 0x72 and self.clock != null) self.clock.?.elapse_time(self.count_delay_us);
        if (writes[0][0] == 0x74 and self.clock != null) self.clock.?.elapse_time(self.fifo_delay_us);
        if (fails) return error.NoAcknowledge;
        return self.inner.vtable.writev_then_readv_fn.?(self.inner.ptr, address, writes, reads);
    }
};

test "MPU deinit attempts every phase sequence after each read or write failure" {
    const idle = [_][]const u8{&.{ 0x6b, 0x40 }};
    const sampling = [_][]const u8{ &.{ 0x38, 0 }, &.{ 0x6c, 0x3f }, &.{0x3a}, &.{ 0x6b, 0x40 } };
    const streaming = [_][]const u8{ &.{ 0x38, 0 }, &.{ 0x6c, 0x3f }, &.{ 0x6a, 0 }, &.{0x3a}, &.{ 0x6b, 0x40 } };
    for (0..4) |mode| {
        const expected: []const []const u8 = if (mode == 0) &idle else if (mode == 1) &sampling else &streaming;
        for (0..expected.len) |failure| {
            var bus = I2C_Device.TestDevice.init(&.{ &.{0x68}, &.{1}, &.{0x40}, &.{0x68}, &.{0}, &.{0} }, true);
            defer bus.deinit();
            var faults: StreamFaultBus = .{ .inner = bus.i2c_device() };
            var clock: ClockDevice.TestDevice = .{};
            var dev = Stream(42).create(faults.bus(), @fromBackingInt(0x68), clock.clock_device(), null, 400_000, 504);
            try dev.init();
            _ = try dev.configure(.{ .rate_mhz = 100_000, .accel_range_g = 2, .gyro_range_dps = 250, .batch_frames = 42 });
            if (mode == 1 or mode == 2) try dev.start(.{ .stream = mode == 2 });
            if (mode == 3) {
                dev.phase = .faulted;
                dev.applied = null;
            }
            var prior_writes: usize = 0;
            for (expected[0..failure]) |packet| if (packet.len == 2) {
                prior_writes += 1;
            };
            if (expected[failure].len == 1) faults.fail_read_at = faults.read_count else faults.fail_at = faults.write_count + prior_writes;
            const before = bus.packets.items.len;
            dev.deinit();
            try std.testing.expect(dev.phase == .off);
            // Failed reads are injected before reaching the recording adapter.
            var got = before;
            for (expected, 0..) |want, i| {
                if (i == failure and want.len == 1) continue;
                try std.testing.expectEqualSlices(u8, want, bus.packets.items[got]);
                got += 1;
            }
            try std.testing.expectEqual(got, bus.packets.items.len);
        }
    }
}

test "MPU adapter must hold the sampling burst even with a FIFO batch" {
    var bus = I2C_Device.TestDevice.init(&.{ &.{0x68}, &.{1}, &.{0x40}, &.{0x68} }, true);
    defer bus.deinit();
    var clock: ClockDevice.TestDevice = .{};
    var dev = Stream(2).create(bus.i2c_device(), @fromBackingInt(0x68), clock.clock_device(), null, 400_000, 13);
    try dev.init();
    for ([_]u16{ 0, 2 }) |batch| {
        const cfg: IMU.Config = .{ .rate_mhz = 100_000, .accel_range_g = 2, .gyro_range_dps = 250, .batch_frames = batch };
        dev.max_read_bytes = 13;
        const before = bus.packets.items.len;
        try std.testing.expectError(error.InvalidConfig, dev.configure(cfg));
        try std.testing.expectEqual(before, bus.packets.items.len);
        dev.max_read_bytes = 14;
        _ = try dev.configure(cfg);
    }
}

test "MPU pin admission rows and capabilities" {
    for ([_]u32{ 400_000, 100_000 }) |scl| {
        var bus = I2C_Device.TestDevice.init(&.{ &.{0x68}, &.{1}, &.{0x40}, &.{0x68} }, true);
        defer bus.deinit();
        var clock: ClockDevice.TestDevice = .{};
        var pin = Digital_IO.TestDevice.init(.input, .low);
        var dev = Stream(42).create(bus.i2c_device(), @fromBackingInt(0x68), clock.clock_device(), pin.digital_io(), scl, 504);
        try dev.init();
        const caps = dev.capabilities();
        try std.testing.expect(caps.interrupt and !caps.chip_timestamp and caps.bandwidth_select and caps.mag == null);
        try std.testing.expectEqual(@as(u16, 85), caps.fifo_frames);
        try std.testing.expectEqual(@as(u16, 42), caps.max_batch_frames);
        try std.testing.expectEqualSlices(u32, &stream_rates, caps.rates_mhz);
        try std.testing.expectEqualSlices(u16, &stream_accel_ranges, caps.accel_ranges_g);
        try std.testing.expectEqualSlices(u16, &stream_gyro_ranges, caps.gyro_ranges_dps);
        _ = try dev.configure(.{ .rate_mhz = if (scl == 400_000) 500_000 else 125_000, .accel_range_g = 2, .gyro_range_dps = 250, .batch_frames = 42 });
        try std.testing.expectError(error.InvalidConfig, dev.configure(.{ .rate_mhz = if (scl == 400_000) 1_000_000 else 200_000, .accel_range_g = 2, .gyro_range_dps = 250, .batch_frames = 42 }));
    }
}

test "MPU exact init sequence and reset failure recovery" {
    var bus = I2C_Device.TestDevice.init(&.{ &.{0x68}, &.{1}, &.{0x68}, &.{1}, &.{0x40}, &.{0x68} }, true);
    defer bus.deinit();
    var clock: ClockDevice.TestDevice = .{};
    var faults: StreamFaultBus = .{ .inner = bus.i2c_device(), .fail_at = 1 };
    var dev = Stream(42).create(faults.bus(), @fromBackingInt(0x68), clock.clock_device(), null, 400_000, 504);
    try std.testing.expectError(error.BusError, dev.init());
    try std.testing.expect(dev.phase == .faulted);
    faults.fail_at = null;
    try dev.init();
    try std.testing.expect(dev.phase == .idle);
    const p = bus.packets.items;
    const expected = [_][]const u8{ &.{0x75}, &.{ 0x6b, 1 }, &.{0x6b}, &.{ 0x6b, 0x80 }, &.{0x6b}, &.{0x75}, &.{ 0x68, 7 }, &.{ 0x6b, 1 }, &.{ 0x6c, 0x3f }, &.{ 0x37, 0 }, &.{ 0x6a, 0 } };
    for (expected, p[p.len - expected.len ..]) |want, got| try std.testing.expectEqualSlices(u8, want, got);
}

test "MPU wrong identity and power readback faults" {
    var bus = I2C_Device.TestDevice.init(&.{ &.{0}, &.{0x68}, &.{0}, &.{0x68}, &.{1}, &.{0} }, true);
    defer bus.deinit();
    var clock: ClockDevice.TestDevice = .{};
    var dev = Stream(42).create(bus.i2c_device(), @fromBackingInt(0x68), clock.clock_device(), null, 400_000, 504);
    try std.testing.expectError(error.NotFound, dev.init());
    try std.testing.expect(dev.phase == .faulted);
    try std.testing.expectError(error.Faulted, dev.init());
    try std.testing.expect(dev.phase == .faulted);
    try std.testing.expectError(error.Faulted, dev.init());
    try std.testing.expect(dev.phase == .faulted);
}

test "MPU count bracket four attempts, no pair before frame, and notification race" {
    var bus = I2C_Device.TestDevice.init(&.{ &.{0x68}, &.{1}, &.{0x40}, &.{0x68}, &.{0}, &.{1}, &.{0}, &.{ 0, 24 }, &.{ 0, 24 }, &.{ 0, 24 }, &.{ 0, 24 }, &.{1}, &.{0}, &.{ 0, 0 }, &.{0} }, true);
    defer bus.deinit();
    var clock: ClockDevice.TestDevice = .{};
    var faults: StreamFaultBus = .{ .inner = bus.i2c_device(), .clock = &clock, .count_delay_us = 2000 };
    var dev = Stream(2).create(faults.bus(), @fromBackingInt(0x68), clock.clock_device(), null, 400_000, 24);
    try dev.init();
    _ = try dev.configure(.{ .rate_mhz = 100_000, .accel_range_g = 2, .gyro_range_dps = 250, .batch_frames = 2 });
    try dev.start(.{ .stream = true });
    var out: [2]IMU.Frame = undefined;
    dev.interrupt();
    faults.pulse = &dev.irq;
    const first = try dev.service(&out);
    try std.testing.expect(first.more and !first.drained and first.frames == 0);
    try std.testing.expectEqual(@as(u32, 4), dev.sync.rejected_pairs);
    try std.testing.expect(dev.pending());
    faults.pulse = null;
    faults.count_delay_us = 0;
    const second = try dev.service(&out);
    try std.testing.expect(second.drained and second.frames == 0 and !dev.pending());
    try std.testing.expect(dev.sync.latest == null);
    const p = bus.packets.items;
    var count_reads: usize = 0;
    for (p) |packet| if (packet.len == 1 and packet[0] == 0x72) {
        count_reads += 1;
    };
    try std.testing.expectEqual(@as(usize, 5), count_reads);
}

test "MPU power loss checked before polled NotReady and service status" {
    for ([_]bool{ false, true }) |service| {
        var bus = I2C_Device.TestDevice.init(&.{ &.{0x68}, &.{1}, &.{0x40}, &.{0x68}, if (service) &.{0x40} else &.{0}, &.{0x40} }, true);
        defer bus.deinit();
        var clock: ClockDevice.TestDevice = .{};
        var dev = Stream(2).create(bus.i2c_device(), @fromBackingInt(0x68), clock.clock_device(), null, 400_000, 24);
        try dev.init();
        _ = try dev.configure(.{ .rate_mhz = 100_000, .accel_range_g = 2, .gyro_range_dps = 250, .batch_frames = 0 });
        try dev.start(.{ .stream = false });
        clock.elapse_time(100_000);
        if (service) try std.testing.expectError(error.Faulted, dev.service(&.{})) else try std.testing.expectError(error.Faulted, dev.read_frame());
        try std.testing.expect(dev.phase == .faulted);
    }
}

test "MPU wrapped index startup countdown, gap epoch and stop discard bytes" {
    const raw: [24]u8 = @splat(0);
    var bus = I2C_Device.TestDevice.init(&.{ &.{0x68}, &.{1}, &.{0x40}, &.{0x68}, &.{0}, &.{1}, &.{0}, &.{ 0, 24 }, &raw, &.{0}, &.{0} }, true);
    defer bus.deinit();
    var clock: ClockDevice.TestDevice = .{};
    var dev = Stream(2).create(bus.i2c_device(), @fromBackingInt(0x68), clock.clock_device(), null, 400_000, 24);
    try dev.init();
    _ = try dev.configure(.{ .rate_mhz = 100_000, .accel_range_g = 2, .gyro_range_dps = 250, .batch_frames = 2 });
    try dev.start(.{ .stream = true });
    clock.time = 1_000_000;
    dev.consumed = 0xffff_ffff;
    dev.startup_frames = 1;
    dev.last_host = 100;
    dev.gap = true;
    var frames: [2]IMU.Frame = undefined;
    const result = try dev.service(&frames);
    try std.testing.expectEqual(@as(usize, 1), result.frames);
    try std.testing.expect(frames[0].flags.gap_before and frames[0].timestamp_us > 900_000);
    try std.testing.expectEqual(@as(u32, 0), dev.startup_frames);
    try std.testing.expectEqual(@as(u32, 1), dev.consumed);
    try std.testing.expect(result.drained and !result.lost_since_last);
    try dev.stop();
    try std.testing.expect(dev.phase == .idle and !dev.pending_loss);
    const p = bus.packets.items;
    const expected = [_][]const u8{ &.{ 0x38, 0 }, &.{ 0x6c, 0x3f }, &.{ 0x6a, 0 }, &.{0x3a} };
    for (expected, p[p.len - 4 ..]) |want, got| try std.testing.expectEqualSlices(u8, want, got);
}

test "MPU FIFO and both reset paths return zero frame loss before deferred errors" {
    const raw: [12]u8 = @splat(0);
    for (0..13) |scenario| {
        var count: [2]u8 = undefined;
        const early_reset = scenario < 5;
        const late_reset = scenario >= 5 and scenario < 10;
        var bus = I2C_Device.TestDevice.init(&.{ &.{0x68}, &.{1}, &.{0x40}, &.{0x68}, &.{0}, &.{1}, &.{0}, &count, &raw, &raw, if (late_reset) &.{0x10} else &.{0}, &.{0} }, true);
        defer bus.deinit();
        var clock: ClockDevice.TestDevice = .{};
        var faults: StreamFaultBus = .{ .inner = bus.i2c_device() };
        var dev = Stream(2).create(faults.bus(), @fromBackingInt(0x68), clock.clock_device(), null, 400_000, 14);
        try dev.init();
        _ = try dev.configure(.{ .rate_mhz = 10_000, .accel_range_g = 2, .gyro_range_dps = 250, .batch_frames = 2 });
        try dev.start(.{ .stream = true });
        std.mem.writeInt(u16, &count, if (early_reset) dev.threshold else 24, .big);
        if (early_reset or late_reset) {
            const step = scenario % 5;
            if (step < 4) faults.fail_at = faults.write_count + step else faults.fail_read_at = faults.read_count + @as(usize, if (early_reset) 3 else 6);
        } else faults.fail_read_at = faults.read_count + scenario - 7;
        clock.elapse_time(200_000);
        var out: [2]IMU.Frame = undefined;
        const loss = try dev.service(&out);
        try std.testing.expect(loss.frames == 0 and loss.lost_since_last and loss.lost_frames == null and loss.more and !loss.drained);
        const reads = faults.read_count;
        const writes = faults.write_count;
        try std.testing.expectError(error.BusError, dev.service(&out));
        try std.testing.expectEqual(reads, faults.read_count);
        try std.testing.expectEqual(writes, faults.write_count);
        try std.testing.expectError(error.Faulted, dev.service(&out));
        try std.testing.expect(!dev.pending_loss and dev.deferred_error == null);
    }
}

test "MPU status read by read_frame preserves overflow for service" {
    const sample: [14]u8 = @splat(0);
    var bus = I2C_Device.TestDevice.init(&.{ &.{0x68}, &.{1}, &.{0x40}, &.{0x68}, &.{0x11}, &sample, &.{1}, &.{0} }, true);
    defer bus.deinit();
    var clock: ClockDevice.TestDevice = .{};
    var dev = Stream(2).create(bus.i2c_device(), @fromBackingInt(0x68), clock.clock_device(), null, 400_000, 24);
    try dev.init();
    _ = try dev.configure(.{ .rate_mhz = 100_000, .accel_range_g = 2, .gyro_range_dps = 250, .batch_frames = 0 });
    try dev.start(.{ .stream = false });
    clock.elapse_time(100_000);
    _ = try dev.read_frame();
    try std.testing.expect(dev.overflow_seen);
    _ = try dev.service(&.{});
    try std.testing.expect(dev.overflow_seen);
}

test "MPU startup discard per rate publishes only the boundary successor without loss" {
    // ceil((60 ms + RM §4.3 DLPF delay) * nominal rate * 1.1).
    // The 60 ms policy covers PS-MPU-6000A-00 §§6.1, 6.6 start-up.
    const expected = [_]u32{ 1, 2, 2, 2, 3, 3, 4, 4, 5, 8, 9, 14, 18, 35, 69 };
    const zeros: [504]u8 = @splat(0);
    for (stream_rates, expected) |rate, discard| {
        var script: [20][]const u8 = undefined;
        script[0] = &.{0x68};
        script[1] = &.{1};
        script[2] = &.{0x40};
        script[3] = &.{0x68};
        script[4] = &.{0};
        var counts: [3][2]u8 = undefined;
        var chunks: [3]u16 = undefined;
        var remaining = discard;
        var nc: usize = 0;
        while (remaining != 0) {
            const chunk: u16 = @intCast(@min(remaining, 42));
            chunks[nc] = chunk;
            remaining -= chunk;
            nc += 1;
        }
        chunks[nc] = 1;
        nc += 1;
        for (chunks[0..nc], 0..) |chunk, i| {
            std.mem.writeInt(u16, &counts[i], chunk * 12, .big);
            const j = 5 + i * 5;
            script[j] = &.{1};
            script[j + 1] = &.{0};
            script[j + 2] = &counts[i];
            script[j + 3] = zeros[0 .. @as(usize, chunk) * 12];
            script[j + 4] = &.{0};
        }
        var bus = I2C_Device.TestDevice.init(script[0 .. 5 + nc * 5], true);
        defer bus.deinit();
        var clock: ClockDevice.TestDevice = .{};
        var dev = Stream(42).create(bus.i2c_device(), @fromBackingInt(0x68), clock.clock_device(), null, 400_000, 504);
        try dev.init();
        _ = try dev.configure(.{ .rate_mhz = rate, .accel_range_g = 2, .gyro_range_dps = 250, .batch_frames = 42 });
        try dev.start(.{ .stream = true });
        try std.testing.expectEqual(discard, dev.startup_frames);
        var out: [42]IMU.Frame = undefined;
        for (chunks[0..nc], 0..) |chunk, i| {
            clock.elapse_time(@as(u64, chunk) * 1_000_000_000 / rate);
            const result = try dev.service(&out);
            try std.testing.expectEqual(@as(usize, if (i + 1 == nc) 1 else 0), result.frames);
            try std.testing.expect(result.drained and !result.lost_since_last and result.lost_frames == 0);
        }
        try std.testing.expect(!out[0].flags.gap_before);
    }
}

test "MPU ordinary publication then overflow reset marks only next delivered frame" {
    const samples: [108]u8 = @splat(0);
    var bus = I2C_Device.TestDevice.init(&.{ &.{0x68}, &.{1}, &.{0x40}, &.{0x68}, &.{0}, &.{1}, &.{0}, &.{ 0, 108 }, &samples, &.{0}, &.{1}, &.{0x10}, &.{ 0, 12 }, &.{0}, &.{1}, &.{0}, &.{ 0, 108 }, &samples, &.{0}, &.{1}, &.{0}, &.{ 0, 12 }, samples[0..12], &.{0} }, true);
    defer bus.deinit();
    var clock: ClockDevice.TestDevice = .{};
    var dev = Stream(42).create(bus.i2c_device(), @fromBackingInt(0x68), clock.clock_device(), null, 400_000, 504);
    try dev.init();
    _ = try dev.configure(.{ .rate_mhz = 100_000, .accel_range_g = 2, .gyro_range_dps = 250, .batch_frames = 42 });
    try dev.start(.{ .stream = true });
    var out: [42]IMU.Frame = undefined;
    clock.elapse_time(90_000);
    const first = try dev.service(&out);
    const previous = out[0].timestamp_us;
    try std.testing.expect(first.frames == 1 and !out[0].flags.gap_before);
    clock.elapse_time(20_000);
    const loss = try dev.service(&out);
    try std.testing.expect(loss.frames == 0 and loss.lost_since_last and loss.lost_frames == null);
    clock.elapse_time(90_000);
    const recovered = try dev.service(&out);
    try std.testing.expect(recovered.frames == 1 and !recovered.lost_since_last and recovered.lost_frames == 0);
    try std.testing.expect(out[0].flags.gap_before and out[0].timestamp_us > previous + 50_000);
    clock.elapse_time(10_000);
    const next = try dev.service(&out);
    try std.testing.expect(next.frames == 1 and !out[0].flags.gap_before and !next.lost_since_last);
}

test "MPU anchor expiration during FIFO transfer discards bytes and rebases with loss" {
    const samples: [108]u8 = @splat(0);
    var bus = I2C_Device.TestDevice.init(&.{ &.{0x68}, &.{1}, &.{0x40}, &.{0x68}, &.{0}, &.{1}, &.{0}, &.{ 0, 108 }, &samples, &.{0}, &.{1}, &.{0}, &.{ 0, 12 }, samples[0..12], &.{0}, &.{0} }, true);
    defer bus.deinit();
    var clock: ClockDevice.TestDevice = .{};
    var delayed: StreamFaultBus = .{ .inner = bus.i2c_device(), .clock = &clock };
    var dev = Stream(42).create(delayed.bus(), @fromBackingInt(0x68), clock.clock_device(), null, 400_000, 504);
    try dev.init();
    _ = try dev.configure(.{ .rate_mhz = 100_000, .accel_range_g = 2, .gyro_range_dps = 250, .batch_frames = 42 });
    try dev.start(.{ .stream = true });
    var out: [42]IMU.Frame = undefined;
    clock.elapse_time(90_000);
    try std.testing.expectEqual(@as(usize, 1), (try dev.service(&out)).frames);
    clock.elapse_time(10_000);
    delayed.fifo_delay_us = 100_000_000;
    const expired = try dev.service(&out);
    try std.testing.expect(expired.frames == 0 and expired.lost_since_last and expired.lost_frames == null);
    try std.testing.expect(dev.sync.latest == null and dev.gap);
    try std.testing.expectEqual(@as(u32, 0), dev.consumed);
}

test "MPU next fallible call receives a deferred service error once without extra I/O" {
    const Call = enum { init, configure, configure_events, start, stop, service, read_frame, read_temperature, self_test };
    for ([_]bool{ false, true }) |reprobe| for (std.enums.values(Call)) |call| {
        const raw: [12]u8 = @splat(0);
        var bus = I2C_Device.TestDevice.init(&.{ &.{0x68}, &.{1}, &.{0x40}, &.{0x68}, &.{0}, &.{1}, &.{0}, &.{ 0, 24 }, &raw }, true);
        defer bus.deinit();
        var recovered_bus = I2C_Device.TestDevice.init(&.{ &.{0x68}, &.{1}, &.{0x40}, &.{0x68}, &.{1}, &.{0} }, true);
        defer recovered_bus.deinit();
        var clock: ClockDevice.TestDevice = .{};
        var faults: StreamFaultBus = .{ .inner = bus.i2c_device() };
        var dev = Stream(2).create(faults.bus(), @fromBackingInt(0x68), clock.clock_device(), null, 400_000, 14);
        const config: IMU.Config = .{ .rate_mhz = 10_000, .accel_range_g = 2, .gyro_range_dps = 250, .batch_frames = 2 };
        try dev.init();
        _ = try dev.configure(config);
        try dev.start(.{ .stream = true });
        faults.fail_read_at = faults.read_count + 3;
        var out: [2]IMU.Frame = undefined;
        clock.elapse_time(200_000);
        const loss = try dev.service(&out);
        try std.testing.expect(loss.frames == 0 and loss.lost_since_last and loss.more and !loss.drained);
        if (reprobe) dev.deinit();
        const reads = faults.read_count;
        const writes = faults.write_count;
        try std.testing.expectError(error.BusError, switch (call) {
            .init => dev.init(),
            .configure => if (dev.configure(config)) |_| {} else |err| err,
            .configure_events => dev.configure_events(.{ .enabled = .{} }),
            .start => dev.start(.{ .stream = true }),
            .stop => dev.stop(),
            .service => if (dev.service(&out)) |_| {} else |err| err,
            .read_frame => if (dev.read_frame()) |_| {} else |err| err,
            .read_temperature => if (dev.read_temperature()) |_| {} else |err| err,
            .self_test => if (dev.self_test()) |_| {} else |err| err,
        });
        try std.testing.expectEqual(reads, faults.read_count);
        try std.testing.expectEqual(writes, faults.write_count);

        faults.fail_read_at = null;
        faults.inner = recovered_bus.i2c_device();
        try dev.init();
        _ = try dev.configure(config);
        try dev.start(.{ .stream = false });
        const next = try dev.service(&out);
        try std.testing.expect(next.drained and !next.more and !next.lost_since_last);
    };
}

test "MPU retained loss survives stop start and deinit init start" {
    for ([_]bool{ false, true }) |reprobe| {
        var bus = I2C_Device.TestDevice.init(&.{ &.{0x68}, &.{1}, &.{0x40}, &.{0x68}, &.{0}, &.{0x68}, &.{1}, &.{0x40}, &.{0x68} }, true);
        defer bus.deinit();
        var clock: ClockDevice.TestDevice = .{};
        var faults: StreamFaultBus = .{ .inner = bus.i2c_device() };
        var dev = Stream(2).create(faults.bus(), @fromBackingInt(0x68), clock.clock_device(), null, 400_000, 14);
        const config: IMU.Config = .{ .rate_mhz = 100_000, .accel_range_g = 2, .gyro_range_dps = 250, .batch_frames = 2 };
        try dev.init();
        _ = try dev.configure(config);
        try dev.start(.{ .stream = false });
        // Retained accounting belongs to a previous operation, independent of
        // the next sampling epoch. Restarting is not delivery to the consumer.
        dev.pending_loss = true;
        if (reprobe) {
            dev.deinit();
            try dev.init();
            _ = try dev.configure(config);
        } else try dev.stop();
        try dev.start(.{ .stream = false });
        const reads = faults.read_count;
        const writes = faults.write_count;
        var out: [2]IMU.Frame = undefined;
        const loss = try dev.service(&out);
        try std.testing.expect(loss.frames == 0 and loss.lost_since_last and loss.lost_frames == null and loss.more and !loss.drained);
        try std.testing.expectEqual(reads, faults.read_count);
        try std.testing.expectEqual(writes, faults.write_count);
        try std.testing.expect(!dev.pending_loss);
    }
}

test "MPU failure without FIFO or accounting progress returns directly" {
    var bus = I2C_Device.TestDevice.init(&.{ &.{0x68}, &.{1}, &.{0x40}, &.{0x68}, &.{0}, &.{1}, &.{0}, &.{ 0, 0 } }, true);
    defer bus.deinit();
    var clock: ClockDevice.TestDevice = .{};
    var faults: StreamFaultBus = .{ .inner = bus.i2c_device() };
    var dev = Stream(2).create(faults.bus(), @fromBackingInt(0x68), clock.clock_device(), null, 400_000, 14);
    try dev.init();
    _ = try dev.configure(.{ .rate_mhz = 100_000, .accel_range_g = 2, .gyro_range_dps = 250, .batch_frames = 2 });
    try dev.start(.{ .stream = true });
    faults.fail_read_at = faults.read_count + 3;
    var out: [2]IMU.Frame = undefined;
    try std.testing.expectError(error.BusError, dev.service(&out));
    try std.testing.expect(!dev.pending_loss and dev.deferred_error == null);
}

test "MPU overflow latch reports loss before count or power NACK" {
    for ([_]bool{ false, true }) |earlier_latch| {
        var bus = I2C_Device.TestDevice.init(&.{ &.{0x68}, &.{1}, &.{0x40}, &.{0x68}, &.{0}, &.{1}, &.{0x10} }, true);
        defer bus.deinit();
        var clock: ClockDevice.TestDevice = .{};
        var faults: StreamFaultBus = .{ .inner = bus.i2c_device() };
        var dev = Stream(2).create(faults.bus(), @fromBackingInt(0x68), clock.clock_device(), null, 400_000, 14);
        try dev.init();
        _ = try dev.configure(.{ .rate_mhz = 100_000, .accel_range_g = 2, .gyro_range_dps = 250, .batch_frames = 2 });
        try dev.start(.{ .stream = true });
        if (earlier_latch) dev.overflow_seen = true;
        faults.fail_read_at = faults.read_count + @as(usize, if (earlier_latch) 0 else 2);
        clock.elapse_time(200_000);
        var out: [2]IMU.Frame = undefined;
        const loss = try dev.service(&out);
        try std.testing.expect(loss.frames == 0 and loss.lost_since_last and loss.lost_frames == null and loss.more and !loss.drained);
        const reads = faults.read_count;
        const writes = faults.write_count;
        try std.testing.expectError(error.BusError, dev.service(&out));
        try std.testing.expectEqual(reads, faults.read_count);
        try std.testing.expectEqual(writes, faults.write_count);
        try std.testing.expectError(error.Faulted, dev.service(&out));
    }
}

test "MPU argument error latches nothing and leaves a known overflow to the next service" {
    var bus = I2C_Device.TestDevice.init(&.{ &.{0x68}, &.{1}, &.{0x40}, &.{0x68}, &.{0}, &.{1}, &.{0x10}, &.{ 0, 12 }, &.{0}, &.{1}, &.{0}, &.{ 0, 0 }, &.{0}, &.{0} }, true);
    defer bus.deinit();
    var clock: ClockDevice.TestDevice = .{};
    var faults: StreamFaultBus = .{ .inner = bus.i2c_device() };
    var dev = Stream(2).create(faults.bus(), @fromBackingInt(0x68), clock.clock_device(), null, 400_000, 14);
    try dev.init();
    _ = try dev.configure(.{ .rate_mhz = 100_000, .accel_range_g = 2, .gyro_range_dps = 250, .batch_frames = 2 });
    try dev.start(.{ .stream = true });
    clock.elapse_time(200_000);
    const reads = faults.read_count;
    for (0..2) |_| try std.testing.expectError(error.InvalidConfig, dev.service(&.{}));
    try std.testing.expectEqual(reads, faults.read_count);
    var out: [2]IMU.Frame = undefined;
    const recovered = try dev.service(&out);
    try std.testing.expect(recovered.frames == 0 and recovered.lost_since_last and recovered.lost_frames == null);
    try std.testing.expect(!dev.overflow_seen and !dev.fifo_loss_reported);
    const next = try dev.service(&out);
    try std.testing.expect(next.drained and !next.lost_since_last and next.lost_frames == 0);
    dev.pending_loss = true;
    try std.testing.expectError(error.InvalidConfig, dev.service(&.{}));
    try dev.stop();
    try std.testing.expectEqual(.idle, dev.phase);
    try std.testing.expect((try dev.service(&.{})).lost_since_last);
}

test "MPU acknowledged data ready survives following I/O faults with phase loss rules" {
    for (0..3) |mode| {
        var bus = I2C_Device.TestDevice.init(&.{ &.{0x68}, &.{1}, &.{0x40}, &.{0x68}, if (mode == 0) &.{1} else &.{0}, &.{1}, &.{1}, &.{1}, &.{1} }, true);
        defer bus.deinit();
        var clock: ClockDevice.TestDevice = .{};
        var faults: StreamFaultBus = .{ .inner = bus.i2c_device() };
        var dev = Stream(2).create(faults.bus(), @fromBackingInt(0x68), clock.clock_device(), null, 400_000, 14);
        const config: IMU.Config = .{ .rate_mhz = 100_000, .accel_range_g = 2, .gyro_range_dps = 250, .batch_frames = 2 };
        try dev.init();
        _ = try dev.configure(config);
        try dev.start(.{ .stream = mode != 0 });
        var out: [2]IMU.Frame = undefined;
        if (mode == 0) {
            _ = try dev.service(&out);
            faults.fail_read_at = faults.read_count;
        } else {
            if (mode == 2) clock.elapse_time(100_000);
            faults.fail_read_at = faults.read_count + 2; // count after ready status
        }
        const progress = try dev.service(&out);
        try std.testing.expect(progress.frames == 0 and progress.more and !progress.drained);
        try std.testing.expectEqual(mode == 2, progress.lost_since_last);
        if (mode == 2) try std.testing.expect(progress.lost_frames == null);
        try std.testing.expect(!dev.data_ready_seen);
        const reads = faults.read_count;
        try std.testing.expectError(error.BusError, dev.service(&out));
        try std.testing.expectEqual(reads, faults.read_count);
    }
}

test "MPU sampling overflow acknowledgement survives lifecycle as progress" {
    const sample: [14]u8 = @splat(0);
    for ([_]bool{ false, true }) |reprobe| {
        var bus = I2C_Device.TestDevice.init(&.{ &.{0x68}, &.{1}, &.{0x40}, &.{0x68}, &.{0x11}, &sample, &.{0}, &.{0x68}, &.{1}, &.{0x40}, &.{0x68} }, true);
        defer bus.deinit();
        var clock: ClockDevice.TestDevice = .{};
        var dev = Stream(2).create(bus.i2c_device(), @fromBackingInt(0x68), clock.clock_device(), null, 400_000, 14);
        const config: IMU.Config = .{ .rate_mhz = 100_000, .accel_range_g = 2, .gyro_range_dps = 250, .batch_frames = 2 };
        try dev.init();
        _ = try dev.configure(config);
        try dev.start(.{ .stream = false });
        clock.elapse_time(100_000);
        _ = try dev.read_frame();
        if (reprobe) {
            dev.deinit();
            try dev.init();
            _ = try dev.configure(config);
        } else try dev.stop();
        try dev.start(.{ .stream = false });
        const packets = bus.packets.items.len;
        const retained = try dev.service(&.{});
        try std.testing.expect(!retained.lost_since_last and retained.lost_frames == 0 and retained.more and !retained.drained);
        try std.testing.expectEqual(packets, bus.packets.items.len);
        try std.testing.expect(!dev.data_ready_seen and !dev.pending_loss);
    }
}

test "MPU sampling abandoned ready acknowledgement is progress without stale delivery" {
    for ([_]bool{ false, true }) |reprobe| {
        var bus = I2C_Device.TestDevice.init(&.{ &.{0x68}, &.{1}, &.{0x40}, &.{0x68}, &.{1}, &.{1}, &.{0}, &.{0x68}, &.{1}, &.{0x40}, &.{0x68} }, true);
        defer bus.deinit();
        var clock: ClockDevice.TestDevice = .{};
        var dev = Stream(2).create(bus.i2c_device(), @fromBackingInt(0x68), clock.clock_device(), null, 400_000, 14);
        const config: IMU.Config = .{ .rate_mhz = 100_000, .accel_range_g = 2, .gyro_range_dps = 250, .batch_frames = 2 };
        try dev.init();
        _ = try dev.configure(config);
        try dev.start(.{ .stream = false });
        _ = try dev.service(&.{});
        if (reprobe) {
            dev.deinit();
            try dev.init();
            _ = try dev.configure(config);
        } else try dev.stop();
        try dev.start(.{ .stream = false });
        try std.testing.expect(!dev.data_ready_seen);
        const packets = bus.packets.items.len;
        const retained = try dev.service(&.{});
        try std.testing.expect(retained.frames == 0 and !retained.lost_since_last and retained.more and !retained.drained);
        try std.testing.expectEqual(packets, bus.packets.items.len);
        try std.testing.expect(!dev.pending_progress);
    }
}

fn settling_failure_fixture(path: enum { first_fifo, second_fifo, post_status, reset_before, reset_after }, epoch: enum { settling, deliverable, reset_settling, mixed, mixed_burst }) !void {
    const raw: [12]u8 = @splat(0);
    var script: [40][]const u8 = undefined;
    script[0] = &.{0x68};
    script[1] = &.{1};
    script[2] = &.{0x40};
    script[3] = &.{0x68};
    script[4] = &.{0};
    var at: usize = 5;
    const drain_passes: usize = if (epoch == .settling) 3 else if (epoch == .mixed or epoch == .mixed_burst) 3 else if (epoch == .deliverable) 4 else 0;
    for (0..drain_passes) |_| {
        script[at] = &.{1};
        script[at + 1] = &.{0};
        script[at + 2] = &.{ 0, 24 };
        script[at + 3] = &raw;
        script[at + 4] = &raw;
        script[at + 5] = &.{0};
        at += 6;
    }
    if (epoch == .mixed_burst) {
        script[at] = &.{1};
        script[at + 1] = &.{0};
        script[at + 2] = &.{ 0, 12 };
        script[at + 3] = &raw;
        script[at + 4] = &.{0};
        at += 5;
    }
    if (epoch == .reset_settling) {
        script[at] = &.{1};
        script[at + 1] = &.{0x10};
        script[at + 2] = &.{ 4, 0 };
        script[at + 3] = &.{0};
        at += 4;
    }
    script[at] = &.{1};
    script[at + 1] = if (path == .reset_before) &.{0x10} else &.{1};
    script[at + 2] = if (epoch == .mixed) &.{ 0, 36 } else &.{ 0, 24 };
    script[at + 3] = &raw;
    script[at + 4] = &raw;
    script[at + 5] = if (path == .reset_after) &.{0x10} else &.{0};
    at += 6;
    var bus = I2C_Device.TestDevice.init(script[0..at], true);
    defer bus.deinit();
    var clock: ClockDevice.TestDevice = .{};
    var faults: StreamFaultBus = .{ .inner = bus.i2c_device() };
    var dev = Stream(2).create(faults.bus(), @fromBackingInt(0x68), clock.clock_device(), null, 400_000, 14);
    try dev.init();
    _ = try dev.configure(.{ .rate_mhz = 100_000, .accel_range_g = 2, .gyro_range_dps = 250, .batch_frames = 2 });
    try dev.start(.{ .stream = true });
    var out: [2]IMU.Frame = undefined;
    for (0..drain_passes) |_| {
        clock.elapse_time(20_000);
        const discarded = try dev.service(&out);
        try std.testing.expect(discarded.frames == 0 and !discarded.lost_since_last);
    }
    if (epoch == .mixed_burst) {
        clock.elapse_time(10_000);
        const discarded = try dev.service(&out);
        try std.testing.expect(discarded.frames == 0 and !discarded.lost_since_last);
    }
    if (epoch == .reset_settling) {
        clock.elapse_time(1_000_000);
        const overflow = try dev.service(&out);
        // Explicit overflow/integrity rule: unknown loss even before delivery.
        try std.testing.expect(overflow.lost_since_last and overflow.lost_frames == null);
    }
    if (epoch == .mixed_burst) try std.testing.expectEqual(@as(u32, 1), dev.startup_frames) else try std.testing.expectEqual(epoch != .deliverable, dev.startup_frames >= 2);
    clock.elapse_time(20_000);
    try std.testing.expect(clock.time >= dev.settle_until);
    const offset: usize = switch (path) {
        .first_fifo => 3,
        .second_fifo => 4,
        .post_status => 5,
        .reset_before, .reset_after => 0,
    };
    if (path == .reset_before or path == .reset_after) faults.fail_at = faults.write_count else faults.fail_read_at = faults.read_count + offset;
    const failed = try dev.service(&out);
    const reset_loss = (path == .reset_before or path == .reset_after) and epoch != .reset_settling;
    const loss = epoch == .deliverable or epoch == .mixed or epoch == .mixed_burst or reset_loss;
    try std.testing.expectEqual(loss, failed.lost_since_last);
    try std.testing.expectEqual(@as(?u32, if (loss) null else 0), failed.lost_frames);
    try std.testing.expect(failed.frames == 0 and failed.more and !failed.drained);
    const reads = faults.read_count;
    const writes = faults.write_count;
    try std.testing.expectError(error.BusError, dev.service(&out));
    try std.testing.expectEqual(reads, faults.read_count);
    try std.testing.expectEqual(writes, faults.write_count);
}

test "MPU first FIFO failure excludes remaining settling despite elapsed startup time" {
    try settling_failure_fixture(.first_fifo, .settling);
}
test "MPU second FIFO failure excludes remaining settling despite elapsed startup time" {
    try settling_failure_fixture(.second_fifo, .settling);
}
test "MPU post status failure excludes remaining settling despite elapsed startup time" {
    try settling_failure_fixture(.post_status, .settling);
}
test "MPU first FIFO failure reports deliverable loss" {
    try settling_failure_fixture(.first_fifo, .deliverable);
}
test "MPU second FIFO failure reports deliverable loss" {
    try settling_failure_fixture(.second_fifo, .deliverable);
}
test "MPU post status failure reports deliverable loss" {
    try settling_failure_fixture(.post_status, .deliverable);
}
test "MPU first post reset FIFO failure excludes settling" {
    try settling_failure_fixture(.first_fifo, .reset_settling);
}
test "MPU second post reset FIFO failure excludes settling" {
    try settling_failure_fixture(.second_fifo, .reset_settling);
}
test "MPU first post reset status failure excludes settling" {
    try settling_failure_fixture(.post_status, .reset_settling);
}

test "MPU early overflow reset failure still loses unknown settling data" {
    try settling_failure_fixture(.reset_before, .settling);
}
test "MPU late overflow reset failure still loses unknown settling data" {
    try settling_failure_fixture(.reset_after, .settling);
}
test "MPU early overflow reset failure loses unknown deliverable data" {
    try settling_failure_fixture(.reset_before, .deliverable);
}
test "MPU late overflow reset failure loses unknown deliverable data" {
    try settling_failure_fixture(.reset_after, .deliverable);
}
test "MPU first post reset overflow reset failure remains unknown loss" {
    try settling_failure_fixture(.reset_before, .reset_settling);
}
test "MPU post burst post reset overflow failure remains unknown loss" {
    try settling_failure_fixture(.reset_after, .reset_settling);
}

test "MPU first settling burst failure retains known unread deliverable successor loss" {
    try settling_failure_fixture(.first_fifo, .mixed);
}
test "MPU second settling burst failure retains known unread deliverable successor loss" {
    try settling_failure_fixture(.second_fifo, .mixed);
}
test "MPU post settling burst status failure retains known unread deliverable successor loss" {
    try settling_failure_fixture(.post_status, .mixed);
}

test "MPU immediate first FIFO arrival makes index K eligible after K fast periods" {
    for ([_]bool{ false, true }) |reset| {
        var script: [11][]const u8 = undefined;
        script[0] = &.{0x68};
        script[1] = &.{1};
        script[2] = &.{0x40};
        script[3] = &.{0x68};
        script[4] = &.{0};
        var at: usize = 5;
        if (reset) {
            script[at] = &.{1};
            script[at + 1] = &.{0x10};
            script[at + 2] = &.{ 4, 0 };
            script[at + 3] = &.{0};
            at += 4;
        }
        script[at] = &.{1};
        script[at + 1] = &.{1};
        at += 2;
        var bus = I2C_Device.TestDevice.init(script[0..at], true);
        defer bus.deinit();
        var clock: ClockDevice.TestDevice = .{};
        var faults: StreamFaultBus = .{ .inner = bus.i2c_device() };
        var dev = Stream(2).create(faults.bus(), @fromBackingInt(0x68), clock.clock_device(), null, 400_000, 14);
        try dev.init();
        _ = try dev.configure(.{ .rate_mhz = 100_000, .accel_range_g = 2, .gyro_range_dps = 250, .batch_frames = 2 });
        try dev.start(.{ .stream = true });
        var out: [2]IMU.Frame = undefined;
        if (reset) {
            clock.elapse_time(1_000_000);
            try std.testing.expect((try dev.service(&out)).lost_since_last);
        }
        // Eight discarded samples, unknown FIFO-enable phase: at 110 Hz the
        // first eligible successor can arrive after 72.727 ms, not 81.818 ms.
        // The 10% fast-side policy is based on PS-MPU-6000A-00 §6.6.
        clock.elapse_time(75_000);
        faults.fail_read_at = faults.read_count + 2;
        const report = try dev.service(&out);
        try std.testing.expect(report.lost_since_last and report.lost_frames == null and report.more and !report.drained);
        try std.testing.expect(dev.service_loss_risk == null);
    }
}

test "MPU first FIFO failure with one settling and one eligible frame reports loss" {
    try settling_failure_fixture(.first_fifo, .mixed_burst);
}
test "MPU second FIFO failure on eligible boundary successor reports loss" {
    try settling_failure_fixture(.second_fifo, .mixed_burst);
}
test "MPU post status failure after settling plus eligible bursts reports loss" {
    try settling_failure_fixture(.post_status, .mixed_burst);
}

fn settling_anchor_expiry_fixture(epoch: enum { settling, mixed, deliverable }) !void {
    const raw: [12]u8 = @splat(0);
    var script: [40][]const u8 = undefined;
    script[0] = &.{0x68};
    script[1] = &.{1};
    script[2] = &.{0x40};
    script[3] = &.{0x68};
    script[4] = &.{0};
    var at: usize = 5;
    const drain_passes: usize = if (epoch == .deliverable) 4 else 3;
    for (0..drain_passes) |_| {
        script[at] = &.{1};
        script[at + 1] = &.{0};
        script[at + 2] = &.{ 0, 24 };
        script[at + 3] = &raw;
        script[at + 4] = &raw;
        script[at + 5] = &.{0};
        at += 6;
    }
    script[at] = &.{1};
    script[at + 1] = &.{0};
    script[at + 2] = if (epoch == .mixed) &.{ 0, 36 } else &.{ 0, 24 };
    script[at + 3] = &raw;
    script[at + 4] = &raw;
    script[at + 5] = &.{0};
    script[at + 6] = &.{0};
    at += 7;
    var bus = I2C_Device.TestDevice.init(script[0..at], true);
    defer bus.deinit();
    var clock: ClockDevice.TestDevice = .{};
    var delayed: StreamFaultBus = .{ .inner = bus.i2c_device(), .clock = &clock };
    var dev = Stream(2).create(delayed.bus(), @fromBackingInt(0x68), clock.clock_device(), null, 400_000, 14);
    try dev.init();
    _ = try dev.configure(.{ .rate_mhz = 100_000, .accel_range_g = 2, .gyro_range_dps = 250, .batch_frames = 2 });
    try dev.start(.{ .stream = true });
    var out: [2]IMU.Frame = undefined;
    for (0..drain_passes) |_| {
        clock.elapse_time(20_000);
        const discarded = try dev.service(&out);
        try std.testing.expect(discarded.frames == 0 and !discarded.lost_since_last);
    }
    clock.elapse_time(20_000);
    delayed.fifo_delay_us = 100_000_000;
    const expired = try dev.service(&out);
    try std.testing.expectEqual(epoch != .settling, expired.lost_since_last);
    try std.testing.expectEqual(@as(?u32, if (epoch == .settling) 0 else null), expired.lost_frames);
    try std.testing.expect(expired.frames == 0 and dev.sync.latest == null and dev.consumed == 0);
    try std.testing.expectEqual(@as(u32, 8), dev.startup_frames);
    if (epoch == .settling) try std.testing.expect(expired.more and !expired.drained);
}

test "MPU anchor expiry discards only excluded settling with progress not loss" {
    try settling_anchor_expiry_fixture(.settling);
}
test "MPU anchor expiry discards known mixed FIFO with unknown loss" {
    try settling_anchor_expiry_fixture(.mixed);
}
test "MPU anchor expiry discards eligible FIFO with unknown loss" {
    try settling_anchor_expiry_fixture(.deliverable);
}

const PublicFaultMatrix = struct {
    const Device = Stream(2);
    const Phase = enum { off, idle, sampling, streaming, faulted };
    const Mode = enum { ordinary, startup, overflow_startup, overflow_settled, recovery, sampling_overflow, remainder_startup, remainder_settled, expiry_startup, expiry_settled, retained_cleanup };
    const Entry = enum { init, configure, configure_events, start_sampling, start_streaming, stop, deinit, service, read_frame, temperature, self_test, capabilities, imu, pending, interrupt, next_event };
    const Fixture = struct {
        registers: [128]u8 = @splat(0),
        count: u16 = 0,
        status_bits: u8 = 0,
        clock: ?*ClockDevice.TestDevice = null,
        delay_fifo: bool = false,
        sample_between_writes: bool = false,
        partial_layout: bool = false,
        samples_written: usize = 0,
        transactions: usize = 0,
        fail_at: ?usize = null,
        fn bus(self: *Fixture) I2C_Device {
            return .{ .ptr = self, .vtable = &.{ .writev_fn = write, .readv_fn = null, .writev_then_readv_fn = read } };
        }
        fn access(self: *Fixture) I2C_Device.InterfaceError!void {
            const index = self.transactions;
            self.transactions += 1;
            if (self.fail_at == index) return error.NoAcknowledge;
        }
        fn write(ptr: *anyopaque, _: I2C_Device.Address, chunks: []const []const u8) I2C_Device.InterfaceError!void {
            const self: *Fixture = @ptrCast(@alignCast(ptr));
            try self.access();
            const bytes = chunks[0];
            self.registers[bytes[0]] = bytes[1];
            if (bytes[0] == 0x6b and bytes[1] == 0x80) self.registers[0x6b] = 0x40;
            if (bytes[0] == 0x6a and bytes[1] == 4) {
                self.count = 0;
                self.registers[0x6a] = 0;
            }
            // RM §§4.6, 4.27: a sample may arrive after every transaction;
            // self-clearing FIFO_RESET is not a persistent write barrier.
            if (self.sample_between_writes and self.registers[0x6a] & 0x40 != 0) {
                const sources = self.registers[0x23];
                const size: u16 = (if (sources & 8 != 0) @as(u16, 6) else 0) + @as(u16, @popCount(sources & 0x70)) * 2;
                if (size != 12) self.partial_layout = true;
                self.count += size;
                self.samples_written += 1;
            }
        }
        fn read(ptr: *anyopaque, _: I2C_Device.Address, writes: []const []const u8, reads: []const []u8) I2C_Device.InterfaceError!void {
            const self: *Fixture = @ptrCast(@alignCast(ptr));
            try self.access();
            const reg = writes[0][0];
            const out = reads[0];
            @memset(out, 0);
            switch (reg) {
                0x75 => out[0] = 0x68,
                0x6b => out[0] = self.registers[0x6b],
                0x3a => {
                    out[0] = self.status_bits;
                    self.status_bits &= 1;
                },
                0x72 => std.mem.writeInt(u16, out[0..2], self.count, .big),
                0x74 => {
                    self.count -= @intCast(out.len);
                    if (self.delay_fifo) self.clock.?.elapse_time(100_000_000);
                },
                else => {},
            }
        }
    };
    const config: IMU.Config = .{ .rate_mhz = 100_000, .accel_range_g = 2, .gyro_range_dps = 250, .batch_frames = 2 };
    fn prepare(fixture: *Fixture, clock: *ClockDevice.TestDevice, phase: Phase, mode: Mode) !Device {
        fixture.clock = clock;
        var dev = Device.create(fixture.bus(), @fromBackingInt(0x68), clock.clock_device(), null, 400_000, 24);
        if (phase != .off) {
            try dev.init();
            _ = try dev.configure(config);
            if (phase == .sampling or phase == .streaming) try dev.start(.{ .stream = phase == .streaming });
            if (phase == .faulted) {
                dev.phase = .faulted;
                dev.applied = null;
            }
        }
        const startup = mode == .startup or mode == .overflow_startup or mode == .remainder_startup or mode == .expiry_startup;
        if (!startup) clock.elapse_time(200_000);
        if (phase == .streaming and !startup) {
            fixture.count = 96;
            var out: [2]IMU.Frame = undefined;
            for (0..4) |_| {
                clock.elapse_time(20_000);
                _ = try dev.service(&out);
            }
        }
        fixture.status_bits = if (mode == .overflow_startup or mode == .overflow_settled or mode == .recovery or mode == .sampling_overflow) 0x11 else 1;
        fixture.count = 24;
        if (mode == .recovery) {
            try dev.status();
            var out: [2]IMU.Frame = undefined;
            const acknowledged = try dev.service(&out);
            try std.testing.expect(acknowledged.lost_since_last);
        }
        if (mode == .remainder_startup or mode == .remainder_settled) {
            fixture.count = 13;
            fixture.status_bits = 0;
            clock.elapse_time(10_000);
            var out: [2]IMU.Frame = undefined;
            _ = try dev.service(&out);
            fixture.count = 1;
            fixture.status_bits = 1;
        }
        if (mode == .expiry_startup or mode == .expiry_settled) fixture.delay_fifo = true;
        if (mode == .retained_cleanup) dev.pending_loss = true;
        fixture.transactions = 0;
        return dev;
    }
    fn invoke(dev: *Device, entry: Entry) IMU.Error!?IMU.Serviced {
        switch (entry) {
            .init => try dev.init(),
            .configure => {
                _ = try dev.configure(config);
            },
            .configure_events => try dev.configure_events(.{}),
            .start_sampling => try dev.start(.{ .stream = false }),
            .start_streaming => try dev.start(.{ .stream = true }),
            .stop => try dev.stop(),
            .deinit => dev.deinit(),
            .service => {
                var out: [2]IMU.Frame = undefined;
                return try dev.service(&out);
            },
            .read_frame => {
                _ = try dev.read_frame();
            },
            .temperature => {
                _ = try dev.read_temperature();
            },
            .self_test => {
                _ = try dev.self_test();
            },
            .capabilities => {
                _ = dev.capabilities();
            },
            .imu => {
                _ = dev.imu();
            },
            .pending => {
                _ = dev.pending();
            },
            .interrupt => dev.interrupt(),
            .next_event => {
                _ = dev.next_event();
            },
        }
        return null;
    }
};

test "MPU exhaustive public entry phase transaction NACK matrix" {
    const M = PublicFaultMatrix;
    for (std.enums.values(M.Phase)) |phase| for (std.enums.values(M.Entry)) |entry| for (std.enums.values(M.Mode)) |mode| {
        if (mode == .retained_cleanup) {
            if (entry != .stop and entry != .deinit) continue;
        } else if (mode == .sampling_overflow) {
            if (phase != .sampling or entry != .service) continue;
        } else if ((phase != .streaming or entry != .service) and mode != .ordinary) continue;
        var base_fixture: M.Fixture = .{};
        var base_clock: ClockDevice.TestDevice = .{};
        var base = try M.prepare(&base_fixture, &base_clock, phase, mode);
        var base_error: ?IMU.Error = null;
        const base_report = M.invoke(&base, entry) catch |err| blk: {
            base_error = err;
            break :blk null;
        };
        // A successful trace supplies only transaction count, never verdicts.
        const count = base_fixture.transactions;
        if (count == 0) {
            const expected_error: ?IMU.Error = switch (entry) {
                .deinit, .capabilities, .imu, .pending, .interrupt, .next_event => null,
                .configure_events, .stop => if (phase == .idle) null else if (phase == .off) error.NotInitialized else if (phase == .faulted) error.Faulted else error.Busy,
                .service => if (phase == .idle) null else if (phase == .off) error.NotInitialized else error.Faulted,
                else => if (phase == .off) error.NotInitialized else if (phase == .faulted) error.Faulted else error.Busy,
            };
            try std.testing.expectEqual(expected_error, base_error);
            if (entry == .service and phase == .idle) try std.testing.expect(base_report.?.drained and base_report.?.frames == 0 and !base_report.?.lost_since_last);
            if (entry == .interrupt) try std.testing.expect(base.pending());
            if (mode == .retained_cleanup) {
                var out: [2]IMU.Frame = undefined;
                try std.testing.expect((try base.service(&out)).lost_since_last);
            }
            try std.testing.expect(base.next_event() == null);
            // Silent cells: ISR notifications, no events, unsupported phases,
            // disabled event configuration, idle stop and off deinit.
            continue;
        }
        try std.testing.expect(base_error == null);
        if (entry == .service) {
            try std.testing.expectEqual(mode == .overflow_settled or mode == .remainder_settled or mode == .expiry_settled or mode == .expiry_startup, base_report.?.lost_since_last);
            if (mode == .sampling_overflow or mode == .overflow_startup or mode == .overflow_settled or mode == .recovery or mode == .remainder_startup or mode == .remainder_settled or mode == .expiry_startup or mode == .expiry_settled) try std.testing.expect(base_report.?.more and !base_report.?.drained);
        }
        for (0..count) |failed| {
            errdefer std.debug.print("MPU matrix phase={s} entry={s} mode={s} NACK={d}/{d}\n", .{ @tagName(phase), @tagName(entry), @tagName(mode), failed, count });
            var fixture: M.Fixture = .{};
            var clock: ClockDevice.TestDevice = .{};
            var dev = try M.prepare(&fixture, &clock, phase, mode);
            fixture.fail_at = failed;
            const loss = mode == .retained_cleanup or (phase == .streaming and entry == .service and ((mode == .expiry_startup and failed >= 5) or (failed >= 2 and mode != .startup and mode != .overflow_startup and mode != .recovery and mode != .remainder_startup and mode != .expiry_startup)));
            const progress = loss or switch (entry) {
                .start_streaming => failed >= 7,
                .self_test => failed >= 7,
                .read_frame => failed >= 1,
                .deinit => if (phase == .idle or phase == .off) false else failed != @as(usize, if (phase == .sampling) 2 else 3),
                .service => if (phase == .streaming) (mode == .recovery or failed >= 2) else false,
                else => false,
            };
            var returned: ?IMU.Serviced = null;
            if (entry == .service and progress) {
                returned = try M.invoke(&dev, entry);
                const report = returned.?;
                try std.testing.expect(report.frames == 0 and report.more and !report.drained);
                try std.testing.expectEqual(loss, report.lost_since_last);
                try std.testing.expectEqual(@as(?u32, if (loss) null else 0), report.lost_frames);
            } else if (entry == .deinit) {
                _ = try M.invoke(&dev, entry);
            } else try std.testing.expectError(error.BusError, M.invoke(&dev, entry));
            try std.testing.expectEqual(if (entry == .deinit) M.Device.Phase.off else M.Device.Phase.faulted, dev.phase);
            const reads_before = fixture.transactions;
            if (entry == .service and progress) {
                var out: [2]IMU.Frame = undefined;
                try std.testing.expectError(error.BusError, dev.service(&out));
            } else if (progress) {
                var out: [2]IMU.Frame = undefined;
                const report = try dev.service(&out);
                try std.testing.expect(report.frames == 0 and report.more and !report.drained);
                try std.testing.expectEqual(loss, report.lost_since_last);
                try std.testing.expectEqual(@as(?u32, if (loss) null else 0), report.lost_frames);
            }
            try std.testing.expectEqual(reads_before, fixture.transactions);
            var out: [2]IMU.Frame = undefined;
            try std.testing.expectError(if (entry == .deinit) error.NotInitialized else error.Faulted, dev.service(&out));
            try std.testing.expect(dev.next_event() == null);
        }
    };
}

test "MPU late unacknowledged power and temperature NACK do not invent loss" {
    const M = PublicFaultMatrix;
    for ([_]M.Entry{ .service, .temperature }) |entry| {
        var fixture: M.Fixture = .{};
        var clock: ClockDevice.TestDevice = .{};
        var dev = try M.prepare(&fixture, &clock, .streaming, .ordinary);
        try std.testing.expect(clock.time >= dev.earliest_deliverable_us and !dev.data_ready_seen);
        fixture.fail_at = 0;
        try std.testing.expectError(error.BusError, M.invoke(&dev, entry));
        try std.testing.expect(!dev.pending_loss and !dev.pending_progress and dev.deferred_error == null);
        var out: [2]IMU.Frame = undefined;
        try std.testing.expectError(error.Faulted, dev.service(&out));
        try std.testing.expect(dev.service_loss_risk == null);
    }
}

test "MPU known eligible FIFO NACK records loss without a data ready bit" {
    const M = PublicFaultMatrix;
    var fixture: M.Fixture = .{};
    var clock: ClockDevice.TestDevice = .{};
    var dev = try M.prepare(&fixture, &clock, .streaming, .ordinary);
    fixture.status_bits = 0;
    fixture.fail_at = 3;
    var out: [2]IMU.Frame = undefined;
    const report = try dev.service(&out);
    try std.testing.expect(report.frames == 0 and report.lost_since_last and report.lost_frames == null and report.more and !report.drained);
    const transactions = fixture.transactions;
    try std.testing.expectError(error.BusError, dev.service(&out));
    try std.testing.expectEqual(transactions, fixture.transactions);
    try std.testing.expect(dev.service_loss_risk == null);
}

test "MPU count retry drops stale excluded span but preserves observed eligible span" {
    for ([_]bool{ false, true }) |eligible| {
        var bus = I2C_Device.TestDevice.init(&.{ &.{0x68}, &.{1}, &.{0x40}, &.{0x68}, &.{0}, &.{1}, if (eligible) &.{0} else &.{1}, &.{ 0, 24 } }, true);
        defer bus.deinit();
        var clock: ClockDevice.TestDevice = .{};
        var faults: StreamFaultBus = .{ .inner = bus.i2c_device(), .clock = &clock, .count_delay_us = 100_000_000 };
        var dev = Stream(2).create(faults.bus(), @fromBackingInt(0x68), clock.clock_device(), null, 400_000, 14);
        try dev.init();
        _ = try dev.configure(.{ .rate_mhz = if (eligible) 10_000 else 100_000, .accel_range_g = 2, .gyro_range_dps = 250, .batch_frames = 2 });
        try dev.start(.{ .stream = true });
        faults.fail_read_at = faults.read_count + 3; // second count read
        var out: [2]IMU.Frame = undefined;
        const loss = try dev.service(&out);
        try std.testing.expect(loss.frames == 0 and loss.lost_since_last and loss.lost_frames == null and loss.more and !loss.drained);
        const reads = faults.read_count;
        try std.testing.expectError(error.BusError, dev.service(&out));
        try std.testing.expectEqual(reads, faults.read_count);
        try std.testing.expect(dev.service_loss_risk == null);
    }
}

test "MPU service consumes old prefix readiness but retains a post count successor acknowledgement" {
    const raw: [24]u8 = @splat(0);
    for ([_]bool{ false, true }) |new_successor| {
        var script: [32][]const u8 = undefined;
        script[0] = &.{0x68};
        script[1] = &.{1};
        script[2] = &.{0x40};
        script[3] = &.{0x68};
        script[4] = &.{0};
        var at: usize = 5;
        const prelude: usize = if (new_successor) 4 else 3;
        for (0..prelude) |_| {
            script[at] = &.{1};
            script[at + 1] = &.{1};
            script[at + 2] = &.{ 0, 24 };
            script[at + 3] = &raw;
            script[at + 4] = &.{0};
            at += 5;
        }
        script[at] = &.{1};
        script[at + 1] = &.{1};
        script[at + 2] = &.{ 0, 24 };
        script[at + 3] = &raw;
        script[at + 4] = if (new_successor) &.{1} else &.{0};
        at += 5;
        var bus = I2C_Device.TestDevice.init(script[0..at], true);
        defer bus.deinit();
        var clock: ClockDevice.TestDevice = .{};
        var faults: StreamFaultBus = .{ .inner = bus.i2c_device() };
        var dev = Stream(2).create(faults.bus(), @fromBackingInt(0x68), clock.clock_device(), null, 400_000, 24);
        try dev.init();
        _ = try dev.configure(.{ .rate_mhz = 100_000, .accel_range_g = 2, .gyro_range_dps = 250, .batch_frames = 2 });
        try dev.start(.{ .stream = true });
        var out: [2]IMU.Frame = undefined;
        for (0..prelude) |_| {
            clock.elapse_time(20_000);
            _ = try dev.service(&out);
        }
        clock.elapse_time(20_000);
        const report = try dev.service(&out);
        try std.testing.expect(report.drained and !report.lost_since_last);
        try std.testing.expectEqual(@as(usize, if (new_successor) 2 else 0), report.frames);
        try std.testing.expectEqual(new_successor, dev.data_ready_seen);
        try std.testing.expect(dev.startup_frames == 0 and clock.time >= dev.earliest_deliverable_us);
        faults.fail_read_at = faults.read_count;
        try std.testing.expectError(error.BusError, dev.read_temperature());
        if (new_successor) {
            const loss = try dev.service(&out);
            try std.testing.expect(loss.lost_since_last and loss.lost_frames == null);
        } else try std.testing.expectError(error.Faulted, dev.service(&out));
    }
}

test "MPU late postcount ready broadens excluded prefix before a reset write NACK" {
    const raw: [24]u8 = @splat(0);
    for ([_]bool{ false, true }) |fresh_ready| {
        var bus = I2C_Device.TestDevice.init(&.{ &.{0x68}, &.{1}, &.{0x40}, &.{0x68}, &.{0}, &.{1}, &.{1}, &.{ 0, 24 }, &raw, if (fresh_ready) &.{1} else &.{0} }, true);
        defer bus.deinit();
        var clock: ClockDevice.TestDevice = .{};
        var delayed: StreamFaultBus = .{ .inner = bus.i2c_device(), .clock = &clock, .fifo_delay_us = 100_000_000 };
        var dev = Stream(2).create(delayed.bus(), @fromBackingInt(0x68), clock.clock_device(), null, 400_000, 24);
        try dev.init();
        _ = try dev.configure(.{ .rate_mhz = 100_000, .accel_range_g = 2, .gyro_range_dps = 250, .batch_frames = 2 });
        try dev.start(.{ .stream = true });
        delayed.fail_at = delayed.write_count;
        var out: [2]IMU.Frame = undefined;
        const report = try dev.service(&out);
        try std.testing.expectEqual(fresh_ready, report.lost_since_last);
        try std.testing.expectEqual(@as(?u32, if (fresh_ready) null else 0), report.lost_frames);
        try std.testing.expect(report.frames == 0 and report.more and !report.drained);
        const reads = delayed.read_count;
        const writes = delayed.write_count;
        try std.testing.expectError(error.BusError, dev.service(&out));
        try std.testing.expectEqual(reads, delayed.read_count);
        try std.testing.expectEqual(writes, delayed.write_count);
        try std.testing.expect(dev.service_loss_risk == null);
    }
}

test "MPU samples between reset and enable writes retain the complete layout" {
    const M = PublicFaultMatrix;
    for ([_]M.Mode{ .ordinary, .overflow_settled, .remainder_settled, .expiry_settled }) |mode| {
        var fixture: M.Fixture = .{};
        var clock: ClockDevice.TestDevice = .{};
        const starting = mode == .ordinary;
        var dev = try M.prepare(&fixture, &clock, if (starting) .idle else .streaming, mode);
        fixture.sample_between_writes = true;
        if (starting) try dev.start(.{ .stream = true }) else {
            var out: [2]IMU.Frame = undefined;
            _ = try dev.service(&out);
        }
        try std.testing.expect(!fixture.partial_layout);
        try std.testing.expectEqual(@as(usize, if (starting) 2 else 1), fixture.samples_written);
        try std.testing.expectEqual(@as(u16, if (starting) 24 else 12), fixture.count);
        try dev.stop();
        try std.testing.expect(!fixture.partial_layout);
        dev.deinit();
        try std.testing.expect(!fixture.partial_layout);
    }
}
