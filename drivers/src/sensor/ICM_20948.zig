//!
//! Generic driver for the TDK ICM-20948 9-axis motion tracker
//!
//! Datasheet:
//! * https://invensense.tdk.com/wp-content/uploads/2024/03/DS-000189-ICM-20948-v1.6.pdf
//!
//! Example usage:
//! ```zig
//! var sensor = try ICM_20948(.{}).init(
//!     i2c_device.i2c_device(),
//!     @fromBackingInt(0x69),
//!     clock.clock_device(),
//!     .{
//!         .accel_range = .gs4,
//!         .gyro_range = .dps1000,
//!         .accel_dlp = .@"50Hz",
//!     },
//! );
//! try sensor.setup();
//!
//! while (true) {
//!     const data = try sensor.get_all_sensor_data();
//!     // Process data...
//! }
//! ```
//!
//! TODO:
//! * Allow configuring the unit of the readings (Gs vs m/s², degrees vs. radians, C vs F)
//! * Test/ensure support for SPI datagram devices (need to set r/w bit in register address)
//! * Add support for calibration/bias correction
//!   * In the accelerometer
//!   * In the gyroscope
//!

const std = @import("std");
const mdf = @import("../root.zig");

pub const Options = struct {
    /// Controls which log messages the driver compiles in.
    /// Works like `std_options.log_level`: messages at this severity or
    /// higher are included. Set to `null` to compile out all logging.
    /// Default `.err` includes only error messages.
    log_level: ?std.log.Level = .err,
};

pub fn ICM_20948(comptime options: Options) type {
    const log = struct {
        const builtin = @import("builtin");
        fn debug(comptime format: []const u8, args: anytype) void {
            if (builtin.is_test) return;
            const level = options.log_level orelse return;
            if (@backingInt(level) > @backingInt(std.log.Level.debug)) return;
            std.log.debug(format, args);
        }

        fn err(comptime format: []const u8, args: anytype) void {
            if (builtin.is_test) return;
            const level = options.log_level orelse return;
            if (@backingInt(level) > @backingInt(std.log.Level.err)) return;
            std.log.err(format, args);
        }
    };

    return struct {
        const Self = @This();
        pub const Stream = StreamDevice;

        const WHOAMI = 0xEA;
        const BANK_SWITCH_DELAY_US = 25;
        const REGISTER_WRITE_DELAY_US = 2;
        const REGISTER_READ_DELAY_US = 2;
        const RESET_DELAY_US = 100_000;

        const MAG_WHOAMI = 0x09;
        const MAG_ADDRESS = 0x0C;
        const MAG_WRITE_DELAY_US = 10_000;
        const MAG_READ_DELAY_US = 10_000;
        const MAG_RESET_DELAY_US = 100_000;

        dev: mdf.base.I2C_Device,
        address: mdf.base.I2C_Device.Address,
        clock: mdf.base.ClockDevice,
        config: Config,
        current_bank: ?u2 = null,
        slave_address: u8 = 0,

        pub const Error = error{
            // Device identification errors
            DeviceNotFound,
            UnexpectedDeviceId,

            // Communication errors
            CommunicationTimeout,
            ReadError,
            WriteError,

            // Device state errors
            DeviceNotReady,
            ResetFailed,
            SetupFailed,
            BankSwitchFailed,

            InvalidParameter,
        };

        const Register = union(enum) {
            bank0: enum(u8) {
                who_am_i = 0x00,
                user_ctrl = 0x03,
                lp_config = 0x05,
                pwr_mgmt_1 = 0x06,
                pwr_mgmt_2 = 0x07,
                int_pin_cfg = 0x0F,
                int_enable = 0x10,
                int_enable_1 = 0x11,
                int_enable_2 = 0x12,
                int_enable_3 = 0x13,
                i2c_mst_status = 0x17,
                int_status = 0x19,
                int_status_1 = 0x1A,
                int_status_2 = 0x1B,
                int_status_3 = 0x1C,
                delay_time_h = 0x28,
                delay_time_l = 0x29,
                accel_xout_h = 0x2D,
                accel_xout_l = 0x2E,
                accel_yout_h = 0x2F,
                accel_yout_l = 0x30,
                accel_zout_h = 0x31,
                accel_zout_l = 0x32,
                gyro_xout_h = 0x33,
                gyro_xout_l = 0x34,
                gyro_yout_h = 0x35,
                gyro_yout_l = 0x36,
                gyro_zout_h = 0x37,
                gyro_zout_l = 0x38,
                temp_out_h = 0x39,
                temp_out_l = 0x3A,
                // 24 of these
                ext_slv_sens_data_00 = 0x3B,

                reg_bank_sel = 0x7F,
            },
            bank1: enum(u8) {
                self_test_x_gyro = 0x02,
                self_test_y_gyro = 0x03,
                self_test_z_gyro = 0x04,
                self_test_x_accel = 0x0E,
                self_test_y_accel = 0x0F,
                self_test_z_accel = 0x10,
                xa_offs_h = 0x14,
                ya_offs_h = 0x17,
                za_offs_h = 0x1A,
                TimebaseCorrectionPll = 0x28,
            },
            bank2: enum(u8) {
                gyro_smplrt_div = 0x00,
                gyro_config_1 = 0x01,
                gyro_config_2 = 0x02,
                xg_offs_usrh = 0x03,
                yg_offs_usrh = 0x05,
                zg_offs_usrh = 0x07,
                odr_align_en = 0x09,
                accel_smplrt_div_1 = 0x10,
                accel_smplrt_div_2 = 0x11,
                accel_intel_ctrl = 0x12,
                accel_wom_thr = 0x13,
                accel_config = 0x14,
                accel_config_2 = 0x15,
                fsing_config = 0x52,
                temp_config = 0x53,
                mod_ctrl_usr = 0x54,
            },
            bank3: enum(u8) {
                i2c_mst_odr_config = 0x00,
                i2c_mst_ctrl = 0x01,
                i2c_mst_delay_ctrl = 0x02,
                i2c_slv0_addr = 0x03,
                i2c_slv0_reg = 0x04,
                i2c_slv0_ctrl = 0x05,
                i2c_slv0_do = 0x06,
            },
            inline fn value(self: @This()) u8 {
                // This peels off the outer union to get access to the inner enum
                return switch (self) {
                    inline else => |e| @backingInt(e),
                };
            }
            inline fn bank(self: @This()) u2 {
                return switch (self) {
                    .bank0 => 0,
                    .bank1 => 1,
                    .bank2 => 2,
                    .bank3 => 3,
                };
            }
        };

        const MagRegister = enum(u8) {
            device_id = 0x01,
            // DRDY (data ready). Set to zero when data is read
            status1 = 0x10,
            // xl, xh, yl, yh, zl, zh
            hxl = 0x11,
            // Must be read after reading sensor
            status2 = 0x18,
            // Operating mode/power down
            control2 = 0x31,
            // Reset control
            control3 = 0x32,
        };

        const Config = struct {
            // TODO: Fields to enable each part and only configure what we need. Put the rest in low power mode
            accel_range: enum(u2) {
                gs2 = 0,
                gs4 = 1,
                gs8 = 2,
                gs16 = 3,

                // DS-000189 Rev 1.6 §§3.1–3.2: sensitivity in LSB per g or °/s.
                fn divisor(self: @This()) f32 {
                    return switch (self) {
                        .gs2 => 16384,
                        .gs4 => 8192,
                        .gs8 => 4096,
                        .gs16 => 2048,
                    };
                }
            } = .gs2,

            gyro_range: enum(u2) {
                dps250 = 0,
                dps500 = 1,
                dps1000 = 2,
                dps2000 = 3,

                // DS-000189 Rev 1.6 §§3.1–3.2: sensitivity in LSB per g or °/s.
                fn divisor(self: @This()) f32 {
                    return switch (self) {
                        .dps250 => 131,
                        .dps500 => 65.5,
                        .dps1000 => 32.8,
                        .dps2000 => 16.4,
                    };
                }
            } = .dps1000,

            accel_dlp: enum(u4) {
                @"473Hz" = 7,
                @"246Hz" = 1,
                @"111Hz" = 2,
                @"50Hz" = 3,
                @"24Hz" = 4,
                @"12Hz" = 5,
                @"6Hz" = 6,
                disabled = 8,
            } = .disabled,

            gyro_dlp: enum(u4) {
                @"361Hz" = 7,
                @"197Hz" = 0,
                @"152Hz" = 1,
                @"120Hz" = 2,
                @"51Hz" = 3,
                @"24Hz" = 4,
                @"12Hz" = 5,
                @"6Hz" = 6,
                disabled = 8,
            } = .disabled,

            // ODR (output data rate) is computed as: 1125Hz / (1 + ACCEL_SMPLRT_DIV)
            accel_odr_div: u12 = 0,
            // ODR = 1100Hz / (1 + GYRO_SMPLRT_DIV)
            gyro_odr_div: u8 = 0,
            // ODR = 1.1kHz/2^(I2C_MST_ODR_CONFIG)
            mag_i2c_mst_odr_config: u8 = 2,
        };

        const user_ctrl = packed struct(u8) {
            reserved_0: u1,
            I2C_MST_RST: u1,
            SRAM_RST: u1,
            DMP_RST: u1,
            I2C_IF_DIS: u1,
            I2C_MST_EN: u1,
            FIFO_EN: u1,
            DMP_EN: u1,
        };

        const pwr_mgmt_1 = packed struct(u8) {
            CLKSEL: u3 = 0,
            TEMP_DIS: u1 = 0,
            reserved_4: u1 = 0,
            LP_EN: bool = false,
            SLEEP: bool = false,
            DEVICE_RESET: bool = false,
        };

        const pwr_mgmt_2 = packed struct(u8) {
            DISABLE_GYRO: enum(u3) { disable = 0b111, enable = 0b000 } = .enable,
            DISABLE_ACCEL: enum(u3) { disable = 0b111, enable = 0b000 } = .enable,
            reserved_6: u2 = 0,
        };

        const lp_config = packed struct(u8) {
            reserved_0: u4,
            GYRO_CYCLE: u1,
            ACCEL_CYCLE: u1,
            I2C_MST_CYCLE: u1,
            reserved_7: u1,
        };

        const i2c_mst_ctrl = packed struct(u8) {
            i2c_mst_clk: u4 = 0,
            i2c_mst_p_nsr: u1 = 0,
            reserved_5: u2 = 0,
            mult_mst_en: u1 = 0,
        };

        const i2c_slv0_ctrl = packed struct(u8) {
            i2c_slv0_leng: u4 = 0,
            i2c_slv0_grp: u1 = 0,
            i2c_slv0_reg_dis: u1 = 0,
            i2c_slv0_byte_sw: u1 = 0,
            i2c_slv0_en: u1 = 0,
        };

        pub fn init(
            dev: mdf.base.I2C_Device,
            address: mdf.base.I2C_Device.Address,
            clock: mdf.base.ClockDevice,
            config: Config,
        ) Error!Self {
            return Self{ .dev = dev, .address = address, .clock = clock, .config = config };
        }

        pub fn setup(self: *Self) Error!void {
            self.reset() catch |err| {
                log.err("Failed to reset device: {}", .{err});
                return Error.ResetFailed;
            };

            // Verify device identity
            const id = self.read_byte(.{ .bank0 = .who_am_i }) catch |err| {
                log.err("Failed to read device ID: {}", .{err});
                return Error.DeviceNotFound;
            };

            if (id != WHOAMI) {
                log.err("Unexpected device ID: expected 0x{X:02}, got 0x{X:02}", .{ WHOAMI, id });
                return Error.UnexpectedDeviceId;
            }

            self.set_clocks() catch |err| {
                log.err("Failed to set clocks: {}", .{err});
                return Error.SetupFailed;
            };

            self.low_power(false) catch |err| {
                log.err("Failed to configure low power mode: {}", .{err});
                return Error.SetupFailed;
            };

            // This sets DLPF as well as full scale and enables the devices
            self.configure_accelerometer(self.config) catch |err| {
                log.err("Failed to configure accelerometer: {}", .{err});
                return Error.SetupFailed;
            };

            self.configure_gyroscope(self.config) catch |err| {
                log.err("Failed to configure gyroscope: {}", .{err});
                return Error.SetupFailed;
            };

            self.configure_magnetometer(self.config) catch |err| {
                log.err("Failed to configure magnetometer: {}", .{err});
                return Error.SetupFailed;
            };

            self.set_sample_mode() catch |err| {
                log.err("Failed to set sample mode: {}", .{err});
                return Error.SetupFailed;
            };
        }

        /// Check if the device is responsive by reading the WHO_AM_I register
        pub fn is_device_responsive(self: *Self) bool {
            const id = self.read_byte(.{ .bank0 = .who_am_i }) catch return false;
            return id == WHOAMI;
        }

        /// Perform a basic device health check
        pub fn health_check(self: *Self) Error!void {
            // Check device identity
            if (!self.is_device_responsive())
                return Error.DeviceNotFound;

            // Try reading some basic registers to ensure communication is working
            _ = self.read_byte(.{ .bank0 = .pwr_mgmt_1 }) catch |err| {
                log.err("Health check failed: cannot read power management register: {}", .{err});
                return Error.DeviceNotReady;
            };

            log.debug("Device health check passed", .{});
        }

        pub inline fn read_reg(self: *Self, reg: Self.Register, buf: []u8) Error!void {
            if (buf.len == 0) return Error.InvalidParameter;

            try self.set_bank(reg.bank());

            self.dev.writev_then_readv(self.address, &.{&.{reg.value()}}, &.{buf}) catch |err| {
                log.err("Failed to read register 0x{X:02}: {}", .{ reg.value(), err });
                return Error.ReadError;
            };

            self.clock.sleep_us(REGISTER_READ_DELAY_US);
        }

        pub inline fn read_byte(self: *Self, reg: Self.Register) Error!u8 {
            var buf: [1]u8 = undefined;
            try self.read_reg(reg, &buf);
            return buf[0];
        }

        pub inline fn write_byte(self: *Self, reg: Self.Register, val: u8) Error!void {
            try self.set_bank(reg.bank());

            self.dev.write(self.address, &.{ reg.value(), val }) catch |err| {
                log.err("Failed to write register 0x{X:02} = 0x{X:02}: {}", .{ reg.value(), val, err });
                return Error.WriteError;
            };

            self.clock.sleep_us(REGISTER_WRITE_DELAY_US);
        }

        /// Read the register and modify the matching fields as provided
        pub inline fn modify_reg(self: *Self, reg: Self.Register, T: type, fields: anytype) Error!void {
            // Read the current value
            const current_val = self.read_byte(reg) catch |err| {
                log.err("Failed to read register 0x{X:02} for modification: {}", .{ reg.value(), err });
                return err;
            };

            // Cast to the correct type and modify the named fields
            var val: T = @bitCast(current_val);
            inline for (@typeInfo(@TypeOf(fields)).@"struct".field_names) |field_name| {
                @field(val, field_name) = @field(fields, field_name);
            }

            // Write back the modified value
            self.write_byte(reg, @bitCast(val)) catch |err| {
                log.err("Failed to write modified register 0x{X:02}: {}", .{ reg.value(), err });
                return err;
            };
        }

        /// Set the register bank for the next read/write. This device tracks which bank was last set to
        /// avoid having to set it continuously when using registers in the same bank.
        pub inline fn set_bank(self: *Self, comptime bank: u2) Error!void {
            // Avoid a write if we are already on the correct bank
            if (bank == self.current_bank) return;

            // Bits 5:4 - directly write to bank0 register without recursion
            self.dev.write(self.address, &.{ 0x7F, @as(u8, bank) << 4 }) catch |err| {
                log.err("Failed to switch to bank {}: {}", .{ bank, err });
                return Error.BankSwitchFailed;
            };

            self.clock.sleep_us(BANK_SWITCH_DELAY_US);
            self.current_bank = bank;
        }

        pub fn reset(self: *Self) Error!void {
            log.debug("Resetting ICM-20948", .{});

            // Reset the current bank cache since we're resetting the device
            self.current_bank = null;
            // Reset the slave address as well
            self.slave_address = 0;

            self.modify_reg(.{ .bank0 = .pwr_mgmt_1 }, pwr_mgmt_1, .{ .DEVICE_RESET = true }) catch
                return Error.ResetFailed;

            // Sleep longer after reset to ensure device is ready
            self.clock.sleep_us(RESET_DELAY_US);

            // Clear the bank cache after reset
            self.current_bank = null;
        }

        pub fn sleep(self: *Self, on: bool) Error!void {
            try self.modify_reg(.{ .bank0 = .pwr_mgmt_1 }, pwr_mgmt_1, .{ .SLEEP = on });
        }

        pub fn low_power(self: *Self, on: bool) Error!void {
            try self.modify_reg(.{ .bank0 = .pwr_mgmt_1 }, pwr_mgmt_1, .{ .LP_EN = on });
        }

        pub fn set_clocks(self: *Self) Error!void {
            try self.modify_reg(.{ .bank0 = .pwr_mgmt_1 }, pwr_mgmt_1, .{
                // 1 = Auto select
                .CLKSEL = 1,
                .SLEEP = false,
                .DEVICE_RESET = false,
            });
        }

        pub fn set_sample_mode(self: *Self) Error!void {
            // TODO: Support setting these individually. Could set based on if ODR fields are set (make
            // optional?)
            try self.modify_reg(.{ .bank0 = .lp_config }, lp_config, .{
                // Use I2C_MST_ODR_CONFIG, unless gyro or accel set their own data rate
                .I2C_MST_CYCLE = 1,
                // DS-000189 Rev 1.6 §8.3: clear cycle bits for continuous low-noise sampling.
                .ACCEL_CYCLE = 0,
                .GYRO_CYCLE = 0,
            });
        }

        pub fn configure_accelerometer(self: *Self, config: Config) Error!void {
            const reg = packed struct(u8) {
                ACCEL_FCHOICE: u1,
                ACCEL_FS_SEL: u2,
                ACCEL_DLPFCFG: u3,
                reserved_6: u2 = 0,
            }{
                .ACCEL_FCHOICE = if (config.accel_dlp == .disabled) 0 else 1,
                .ACCEL_FS_SEL = @backingInt(config.accel_range),
                .ACCEL_DLPFCFG = @truncate(@backingInt(config.accel_dlp)),
            };

            try self.write_byte(.{ .bank2 = .accel_config }, @bitCast(reg));

            try self.write_byte(
                .{ .bank2 = .accel_smplrt_div_1 },
                @truncate(config.accel_odr_div >> 8),
            );
            try self.write_byte(
                .{ .bank2 = .accel_smplrt_div_2 },
                @truncate(config.accel_odr_div),
            );
        }

        pub fn disable_accelerometer(self: *Self) Error!void {
            try self.modify_reg(.{ .bank0 = .pwr_mgmt_2 }, pwr_mgmt_2, .{
                .DISABLE_ACCEL = .disable,
            });
        }

        const AccelDataUnscaled = packed struct {
            x: i16 = 0,
            y: i16 = 0,
            z: i16 = 0,
        };

        pub fn get_accel_data_unscaled(self: *Self) Error!AccelDataUnscaled {
            var raw_data: AccelDataUnscaled = .{};

            self.read_reg(.{ .bank0 = .accel_xout_h }, std.mem.asBytes(&raw_data)) catch |err| {
                log.err("Failed to read accelerometer data: {}", .{err});
                return err;
            };

            return .{
                .x = std.mem.bigToNative(i16, raw_data.x),
                .y = std.mem.bigToNative(i16, raw_data.y),
                .z = std.mem.bigToNative(i16, raw_data.z),
            };
        }

        const AccelData = struct {
            x: f32 = 0,
            y: f32 = 0,
            z: f32 = 0,
        };

        /// Acceleration in g.
        pub fn get_accel_data(self: *Self) Error!AccelData {
            const unscaled_data = try self.get_accel_data_unscaled();
            const scalar_val = self.accel_scalar();

            return .{
                .x = @as(f32, @floatFromInt(unscaled_data.x)) * scalar_val,
                .y = @as(f32, @floatFromInt(unscaled_data.y)) * scalar_val,
                .z = @as(f32, @floatFromInt(unscaled_data.z)) * scalar_val,
            };
        }

        fn accel_scalar(self: *Self) f32 {
            return 1.0 / self.config.accel_range.divisor();
        }

        pub fn configure_gyroscope(self: *Self, config: Config) Error!void {
            const reg = packed struct(u8) {
                GYRO_FCHOICE: u1,
                GYRO_FS_SEL: u2,
                GYRO_DLPFCFG: u3,
                reserved_6: u2 = 0,
            }{
                .GYRO_FCHOICE = if (config.gyro_dlp == .disabled) 0 else 1,
                .GYRO_FS_SEL = @backingInt(config.gyro_range),
                .GYRO_DLPFCFG = @truncate(@backingInt(config.gyro_dlp)),
            };

            try self.write_byte(.{ .bank2 = .gyro_config_1 }, @bitCast(reg));
            try self.write_byte(.{ .bank2 = .gyro_smplrt_div }, config.gyro_odr_div);
        }

        pub fn disable_gyroscope(self: *Self) Error!void {
            try self.modify_reg(.{ .bank0 = .pwr_mgmt_2 }, pwr_mgmt_2, .{
                .DISABLE_GYRO = .disable,
            });
        }

        const GyroDataUnscaled = packed struct {
            x: i16 = 0,
            y: i16 = 0,
            z: i16 = 0,
        };

        pub fn get_gyro_data_unscaled(self: *Self) Error!GyroDataUnscaled {
            var raw_data: GyroDataUnscaled = .{};

            self.read_reg(.{ .bank0 = .gyro_xout_h }, std.mem.asBytes(&raw_data)) catch |err| {
                log.err("Failed to read gyroscope data: {}", .{err});
                return err;
            };

            return .{
                .x = std.mem.bigToNative(i16, raw_data.x),
                .y = std.mem.bigToNative(i16, raw_data.y),
                .z = std.mem.bigToNative(i16, raw_data.z),
            };
        }

        const GyroData = struct {
            x: f32 = 0,
            y: f32 = 0,
            z: f32 = 0,
        };

        /// Angular velocity in °/s.
        pub fn get_gyro_data(self: *Self) Error!GyroData {
            const unscaled_data = try self.get_gyro_data_unscaled();
            const scalar_val = self.gyro_scalar();

            return .{
                .x = @as(f32, @floatFromInt(unscaled_data.x)) * scalar_val,
                .y = @as(f32, @floatFromInt(unscaled_data.y)) * scalar_val,
                .z = @as(f32, @floatFromInt(unscaled_data.z)) * scalar_val,
            };
        }

        fn gyro_scalar(self: *Self) f32 {
            return 1.0 / self.config.gyro_range.divisor();
        }

        const SixDofData = struct {
            accel: AccelData,
            gyro: GyroData,
            temp: f32,
        };

        /// Acceleration in g, angular velocity in °/s, temperature in °C.
        pub fn get_accel_gyro_data(self: *Self) Error!SixDofData {
            var raw_data = packed struct {
                accel: AccelDataUnscaled = .{},
                gyro: GyroDataUnscaled = .{},
                temp: i16 = 0,
            }{};

            self.read_reg(.{ .bank0 = .accel_xout_h }, std.mem.asBytes(&raw_data)) catch |err| {
                log.err("Failed to read combined accel/gyro data: {}", .{err});
                return err;
            };

            const accel_scalar_val = self.accel_scalar();
            const gyro_scalar_val = self.gyro_scalar();

            return .{
                .accel = .{
                    .x = @as(f32, @floatFromInt(std.mem.bigToNative(i16, raw_data.accel.x))) * accel_scalar_val,
                    .y = @as(f32, @floatFromInt(std.mem.bigToNative(i16, raw_data.accel.y))) * accel_scalar_val,
                    .z = @as(f32, @floatFromInt(std.mem.bigToNative(i16, raw_data.accel.z))) * accel_scalar_val,
                },
                .gyro = .{
                    .x = @as(f32, @floatFromInt(std.mem.bigToNative(i16, raw_data.gyro.x))) * gyro_scalar_val,
                    .y = @as(f32, @floatFromInt(std.mem.bigToNative(i16, raw_data.gyro.y))) * gyro_scalar_val,
                    .z = @as(f32, @floatFromInt(std.mem.bigToNative(i16, raw_data.gyro.z))) * gyro_scalar_val,
                },
                .temp = @as(f32, @floatFromInt(std.mem.bigToNative(i16, raw_data.temp))) / 333.87 + 21.0,
            };
        }

        const NineDofData = struct { accel: AccelData, gyro: GyroData, temp: f32, mag: MagData };

        /// Acceleration in g, angular velocity in °/s, temperature in °C, magnetic field in µT.
        pub fn get_accel_gyro_mag_data(self: *Self) Error!NineDofData {
            try self.mag_set_sensor_read();
            var raw_data = packed struct {
                accel: AccelDataUnscaled = .{},
                gyro: GyroDataUnscaled = .{},
                temp: i16 = 0,
                mag: MagDataUnscaled = .{},
            }{};

            self.read_reg(.{ .bank0 = .accel_xout_h }, std.mem.asBytes(&raw_data)) catch |err| {
                log.err("Failed to read combined accel/gyro/mag data: {}", .{err});
                return err;
            };

            const accel_scalar_val = self.accel_scalar();
            const gyro_scalar_val = self.gyro_scalar();

            return .{
                .accel = .{
                    .x = @as(f32, @floatFromInt(std.mem.bigToNative(i16, raw_data.accel.x))) * accel_scalar_val,
                    .y = @as(f32, @floatFromInt(std.mem.bigToNative(i16, raw_data.accel.y))) * accel_scalar_val,
                    .z = @as(f32, @floatFromInt(std.mem.bigToNative(i16, raw_data.accel.z))) * accel_scalar_val,
                },
                .gyro = .{
                    .x = @as(f32, @floatFromInt(std.mem.bigToNative(i16, raw_data.gyro.x))) * gyro_scalar_val,
                    .y = @as(f32, @floatFromInt(std.mem.bigToNative(i16, raw_data.gyro.y))) * gyro_scalar_val,
                    .z = @as(f32, @floatFromInt(std.mem.bigToNative(i16, raw_data.gyro.z))) * gyro_scalar_val,
                },
                .temp = @as(f32, @floatFromInt(std.mem.bigToNative(i16, raw_data.temp))) / 333.87 + 21.0,
                .mag = .{
                    .x = @as(f32, @floatFromInt(raw_data.mag.x)) * 0.15,
                    .y = @as(f32, @floatFromInt(raw_data.mag.y)) * 0.15,
                    .z = @as(f32, @floatFromInt(raw_data.mag.z)) * 0.15,
                },
            };
        }

        pub fn get_temp(self: *Self) Error!f32 {
            var raw_data: i16 = undefined;

            self.read_reg(.{ .bank0 = .temp_out_h }, std.mem.asBytes(&raw_data)) catch |err| {
                log.err("Failed to read temperature data: {}", .{err});
                return err;
            };

            const temp_raw = std.mem.bigToNative(i16, raw_data);
            // Temperature conversion formula from datasheet:
            // Temp_degC = (TEMP_OUT - RoomTemp_Offset)/Temp_Sensitivity + 21°C
            // Where Temp_Sensitivity = 333.87 LSB/°C and RoomTemp_Offset is typically 0
            const temp_celsius = @as(f32, @floatFromInt(temp_raw)) / 333.87 + 21.0;

            return temp_celsius;
        }

        pub fn configure_magnetometer(self: *Self, config: Config) Error!void {
            // Set master odr: 1.1kHz/2^(config)
            try self.write_byte(.{ .bank3 = .i2c_mst_odr_config }, config.mag_i2c_mst_odr_config);

            // Enable I2C master on this device
            try self.modify_reg(.{ .bank0 = .user_ctrl }, user_ctrl, .{ .I2C_MST_EN = 1 });
            // We need to sleep here
            self.clock.sleep_ms(10);

            // Set slave address to address of the magnetometer
            try self.write_byte(.{ .bank3 = .i2c_slv0_addr }, MAG_ADDRESS);
            // Setup this device's I2C master speed at recommended 345.60kHz
            const reg = i2c_mst_ctrl{ .i2c_mst_clk = 7, .mult_mst_en = 1 };
            try self.write_byte(.{ .bank3 = .i2c_mst_ctrl }, @bitCast(reg));

            // Reset to known-good state
            try self.mag_reset();

            // Set to continuous sampling mode (100Hz). This determines how often the magnetometer
            // latches the data, not how often our device requests it.
            try self.mag_write_byte(.control2, 0b01000);

            // Ensure we can read from the magnetometer
            const mag_id = try self.mag_read_byte(.device_id);
            if (mag_id != MAG_WHOAMI) {
                log.err("Unexpected magnetometer device ID: expected 0x{X:02}, got 0x{X:02}", .{ MAG_WHOAMI, mag_id });
                return error.SetupFailed;
            }
        }

        /// Set the sensor's slave address to the magnetometer with the read bit cleared
        inline fn set_mag_write(self: *Self) !void {
            if (self.slave_address == 0x80 | MAG_ADDRESS) return;

            try self.write_byte(.{ .bank3 = .i2c_slv0_addr }, MAG_ADDRESS);
            self.slave_address = MAG_ADDRESS;
        }

        /// Set the sensor's slave address to the magnetometer with the read bit set
        fn set_mag_read(self: *Self) !void {
            if (self.slave_address == 0x80 | MAG_ADDRESS) return;

            try self.write_byte(.{ .bank3 = .i2c_slv0_addr }, 0x80 | MAG_ADDRESS);
            self.slave_address = 0x80 | MAG_ADDRESS;
        }

        pub fn mag_read_register(self: *Self, reg: MagRegister, buf: []u8) Error!void {
            if (buf.len == 0) return Error.InvalidParameter;
            if (buf.len > std.math.maxInt(u4)) return Error.InvalidParameter;

            // Set (read) address
            try self.set_mag_read();
            self.clock.sleep_us(MAG_WRITE_DELAY_US);
            // Set register to read from
            try self.write_byte(.{ .bank3 = .i2c_slv0_reg }, @backingInt(reg));
            // Configure master to auto-read into SENS_DATA regs
            try self.write_byte(.{ .bank3 = .i2c_slv0_ctrl }, @bitCast(i2c_slv0_ctrl{
                .i2c_slv0_leng = @truncate(buf.len),
                .i2c_slv0_en = 1,
            }));
            // Give the device time to hit the magnetometer
            self.clock.sleep_us(MAG_READ_DELAY_US);
            // Read the data the master read in
            return try self.read_reg(.{ .bank0 = .ext_slv_sens_data_00 }, buf);
        }

        pub inline fn mag_read_byte(self: *Self, reg: MagRegister) Error!u8 {
            var buf: [1]u8 = undefined;
            try self.mag_read_register(reg, &buf);
            return buf[0];
        }

        pub inline fn mag_write_byte(self: *Self, reg: MagRegister, val: u8) Error!void {
            try self.set_mag_write();
            self.clock.sleep_us(MAG_WRITE_DELAY_US);
            try self.write_byte(.{ .bank3 = .i2c_slv0_reg }, @backingInt(reg));
            try self.write_byte(.{ .bank3 = .i2c_slv0_do }, val);
            try self.write_byte(.{ .bank3 = .i2c_slv0_ctrl }, @bitCast(i2c_slv0_ctrl{
                .i2c_slv0_leng = 1,
                .i2c_slv0_en = 1,
            }));
            self.clock.sleep_us(MAG_WRITE_DELAY_US);
        }

        /// Reset the magnetometer and reset the I2C master.
        pub fn mag_reset(self: *Self) Error!void {
            // Control 3 only has 1 bit, which initiates soft reset
            try self.mag_write_byte(.control3, 1);
            self.clock.sleep_us(MAG_RESET_DELAY_US);

            // Reset I2C master on device
            try self.modify_reg(.{ .bank0 = .user_ctrl }, user_ctrl, .{ .I2C_MST_RST = 1 });
        }

        const MagDataUnscaled = packed struct {
            status1: u8 = 0,
            x: i16 = 0,
            y: i16 = 0,
            z: i16 = 0,
            dummy: u8 = 0,
            status2: u8 = 0,
        };

        fn mag_set_sensor_read(self: *Self) Error!void {
            // NOTE: We set the address to the byte before hxl, and set the length to 9 bytes so
            // that we read status1 which we can check, but more importantly, we read out
            // status2, which MUST BE READ between reads otherwise the values won't get updated.
            try self.write_byte(.{ .bank3 = .i2c_slv0_reg }, @backingInt(MagRegister.status1));
            try self.write_byte(.{ .bank3 = .i2c_slv0_ctrl }, @bitCast(i2c_slv0_ctrl{
                .i2c_slv0_en = 1,
                .i2c_slv0_leng = 9,
            }));

            // Sleep long enough to give our device time to read from the mag
            self.clock.sleep_us(MAG_READ_DELAY_US);
        }

        pub fn get_mag_data_unscaled(self: *Self) Error!MagDataUnscaled {
            try self.mag_set_sensor_read();
            var raw_data: MagDataUnscaled = .{};

            self.read_reg(.{ .bank0 = .ext_slv_sens_data_00 }, std.mem.asBytes(&raw_data)) catch |err| {
                log.err("Failed to read magnetometer data: {}", .{err});
                return err;
            };

            // We don't need to byte swap here
            return .{
                .x = raw_data.x,
                .y = raw_data.y,
                .z = raw_data.z,
            };
        }

        // Unit: µT
        const MagData = struct {
            x: f32 = 0,
            y: f32 = 0,
            z: f32 = 0,
        };

        pub fn get_mag_data(self: *Self) Error!MagData {
            const unscaled_data = try self.get_mag_data_unscaled();

            return .{
                .x = @as(f32, @floatFromInt(unscaled_data.x)) * 0.15,
                .y = @as(f32, @floatFromInt(unscaled_data.y)) * 0.15,
                .z = @as(f32, @floatFromInt(unscaled_data.z)) * 0.15,
            };
        }
    };
}

// Testing
const Test_I2C_Device = mdf.base.I2C_Device.TestDevice;
const TestTime = mdf.base.ClockDevice.TestDevice;

test "set_bank" {
    var ttd = TestTime.init();
    var d = Test_I2C_Device.init(null, true);
    defer d.deinit();
    const id = d.i2c_device();

    var dev = try ICM_20948(.{}).init(id, @fromBackingInt(0), ttd.clock_device(), .{});

    // Nothing is sent in init
    try d.expect_sent(&.{});

    // First call sets the bank, since it starts as null
    try dev.set_bank(0);
    try d.expect_sent(&.{&.{ 0x7f, 0x00 }});

    // Second call skips all writes, since we cache it and know we don't need to write
    try dev.set_bank(0);
    try d.expect_sent(&.{&.{ 0x7f, 0x00 }});

    // Third call changes the bank, so we need to write again
    try dev.set_bank(3);
    try d.expect_sent(&.{ &.{ 0x7f, 0x00 }, &.{ 0x7F, 0x30 } });

    // Fourth is again repeated, so no data is sent
    try dev.set_bank(3);
    try d.expect_sent(&.{ &.{ 0x7f, 0x00 }, &.{ 0x7F, 0x30 } });
}

test "reset" {
    var ttd = TestTime.init();
    var d = Test_I2C_Device.init(null, true);
    defer d.deinit();
    const id = d.i2c_device();

    var dev = try ICM_20948(.{}).init(id, @fromBackingInt(0), ttd.clock_device(), .{});

    // Nothing is sent in init
    try d.expect_sent(&.{});

    // Reset will set the bank, then the register address, modify, and write it back
    // -- Put in the values it expects to read
    d.input_sequence = &.{&.{0x41}};
    try dev.reset();
    try d.expect_sent(&.{ &.{ 0x7f, 0x00 }, &.{0x06}, &.{ 0x06, 0xC1 } });
}

test "read_byte" {
    var ttd = TestTime.init();
    var d = Test_I2C_Device.init(null, true);
    defer d.deinit();
    const id = d.i2c_device();

    var dev = try ICM_20948(.{}).init(id, @fromBackingInt(0), ttd.clock_device(), .{});

    // Read byte will set the bank
    // -- Put in the values it expects to read
    d.input_sequence = &.{&.{0x41}};
    const b = try dev.read_byte(.{ .bank1 = .xa_offs_h });
    // -- bank sel, bank 1, register 0x14
    try d.expect_sent(&.{ &.{ 0x7f, 0x10 }, &.{0x14} });
    try std.testing.expectEqual(0x41, b);
}

test "error handling in setup" {
    var ttd = TestTime.init();
    var d = Test_I2C_Device.init(null, true);
    defer d.deinit();
    const id = d.i2c_device();

    var dev = try ICM_20948(.{}).init(id, @fromBackingInt(0), ttd.clock_device(), .{});

    // Test wrong WHO_AM_I response, first byte is read during reset()
    d.input_sequence = &.{ &.{0x00}, &.{0xFF} }; // Wrong ID after reset
    const result = dev.setup();
    try std.testing.expectError(ICM_20948(.{}).Error.UnexpectedDeviceId, result);
}

test "device responsiveness check" {
    var ttd = TestTime.init();
    var d = Test_I2C_Device.init(null, true);
    defer d.deinit();
    const id = d.i2c_device();

    var dev = try ICM_20948(.{}).init(id, @fromBackingInt(0), ttd.clock_device(), .{});

    // Test with correct WHO_AM_I
    d.input_sequence = &.{&.{ICM_20948(.{}).WHOAMI}};
    try std.testing.expect(dev.is_device_responsive());

    // Test with incorrect WHO_AM_I
    d.input_sequence = &.{&.{0x00}};
    try std.testing.expect(!dev.is_device_responsive());
}

const IMU = mdf.base.IMU;

/// Auxiliary-read comparison is separate from the held sample: a FIFO reset
/// clears held data but retains the bytes needed to recognize stale reads.
const MagState = struct {
    comparison: ?[7]u8 = null,
    previous: ?[9]u8 = null,
    held: ?struct { counts: [3]i32, overflow: bool, gap: bool } = null,
    pending_gap: bool = false,

    fn reset_fifo(self: *MagState) void {
        self.held = null;
        self.pending_gap = true;
    }

    fn decode(self: *MagState, raw: *const [9]u8, frame: *IMU.Frame) void {
        frame.flags.mag_new = false;
        // AK09916C §§11.3.3, 11.3.5, 11.3.6: reserved bits read zero.
        const valid = raw[0] & 0xfc == 0 and raw[7] == 0 and raw[8] & 0x87 == 0;
        var sample: [7]u8 = undefined;
        @memcpy(sample[0..6], raw[1..7]);
        sample[6] = raw[8] & 8;
        if (!valid) {
            self.pending_gap = true;
        } else {
            if (raw[0] & 2 != 0) self.pending_gap = true;
            const changed = if (self.comparison) |old| !std.mem.eql(u8, &old, &sample) else false;
            const different_read = if (self.previous) |old| !std.mem.eql(u8, &old, raw) else true;
            const fresh = if (self.comparison == null) raw[0] & 1 != 0 else changed or (raw[0] & 1 != 0 and different_read);
            if (fresh) {
                var counts: [3]i32 = undefined;
                inline for (0..3) |i| counts[i] = std.mem.readInt(i16, raw[1 + 2 * i ..][0..2], .little);
                self.held = .{ .counts = counts, .overflow = raw[8] & 8 != 0, .gap = self.pending_gap or raw[0] & 2 != 0 };
                self.pending_gap = false;
                self.comparison = sample;
                frame.flags.mag_new = true;
            }
        }
        self.previous = raw.*;
        if (self.held) |held| {
            frame.mag = held.counts;
            frame.flags.mag = true;
            frame.flags.mag_overflow = held.overflow;
            frame.flags.mag_gap = held.gap;
        }
    }
};

test "ICM auxiliary freshness starts with DRDY and holds counts across repeated reads" {
    var state: MagState = .{};
    var frame: IMU.Frame = .{ .timestamp_us = 0, .accel = @splat(0), .gyro = @splat(0), .flags = .{ .accel = true, .gyro = true, .gap_before = false } };
    const stale = [9]u8{ 0, 1, 0, 0xfe, 0xff, 0, 0x80, 0, 0 };
    for (0..100) |_| state.decode(&stale, &frame);
    try std.testing.expect(!frame.flags.mag);
    var fresh = stale;
    fresh[0] = 1;
    state.decode(&fresh, &frame);
    try std.testing.expect(frame.flags.mag and frame.flags.mag_new);
    try std.testing.expectEqual([3]i32{ 1, -2, -32768 }, frame.mag);
    state.decode(&fresh, &frame);
    try std.testing.expect(frame.flags.mag and !frame.flags.mag_new);
    state.decode(&stale, &frame);
    try std.testing.expect(!frame.flags.mag_new);
    // A DRDY read overwritten by subsequent master reads is still recognized
    // through the changed counts in the record that reaches the driver.
    var changed = stale;
    changed[1] = 2;
    state.decode(&changed, &frame);
    try std.testing.expect(frame.flags.mag_new);
    try std.testing.expectEqual(@as(i32, 2), frame.mag[0]);
}

test "ICM auxiliary fixed bits reject invalid data and defer the gap until a new sample" {
    const good = [9]u8{ 1, 7, 0, 9, 0, 11, 0, 0, 0 };
    for ([_]usize{ 0, 7, 8 }) |offset| {
        const mask: u8 = switch (offset) {
            0 => 0xfc,
            7 => 0xff,
            else => 0x87,
        };
        for (0..8) |bit| {
            const flag = @as(u8, 1) << @as(u3, @intCast(bit));
            if (mask & flag == 0) continue;
            var state: MagState = .{};
            var frame: IMU.Frame = .{ .timestamp_us = 0, .accel = @splat(0), .gyro = @splat(0), .flags = .{ .accel = true, .gyro = true, .gap_before = false } };
            state.decode(&good, &frame);
            var bad = good;
            bad[offset] |= flag;
            bad[1] = 10;
            state.decode(&bad, &frame);
            try std.testing.expect(!frame.flags.mag_new and !frame.flags.mag_gap);
            try std.testing.expectEqual(@as(i32, 7), frame.mag[0]);
            var next = good;
            next[1] = 8;
            state.decode(&next, &frame);
            try std.testing.expect(frame.flags.mag_new and frame.flags.mag_gap);
        }
    }
}

test "ICM auxiliary reset retains comparisons but clears held counts" {
    var state: MagState = .{};
    var frame: IMU.Frame = .{ .timestamp_us = 0, .accel = @splat(0), .gyro = @splat(0), .flags = .{ .accel = true, .gyro = true, .gap_before = false } };
    const sample = [9]u8{ 3, 1, 0, 2, 0, 3, 0, 0, 8 };
    state.decode(&sample, &frame);
    try std.testing.expect(frame.flags.mag_overflow and frame.flags.mag_gap);
    state.reset_fifo();
    frame.flags.mag = false;
    frame.mag = @splat(0);
    state.decode(&sample, &frame);
    try std.testing.expect(!frame.flags.mag and !frame.flags.mag_new);
    var next = sample;
    next[1] = 2;
    state.decode(&next, &frame);
    try std.testing.expect(frame.flags.mag_new and frame.flags.mag_gap);
}

// DS-000189 Rev 1.6 §§10.1, 10.12: equal sensor dividers.
const stream_dividers = [_]u8{ 89, 74, 71, 59, 49, 44, 39, 35, 29, 24, 23, 19, 17, 14, 11, 9, 8, 7, 5, 4, 3, 2, 1, 0 };
const stream_rates = [_]u32{ 12_500, 15_000, 15_625, 18_750, 22_500, 25_000, 28_125, 31_250, 37_500, 45_000, 46_875, 56_250, 62_500, 75_000, 93_750, 112_500, 125_000, 140_625, 187_500, 225_000, 281_250, 375_000, 562_500, 1_125_000 };
const stream_accel_ranges = [_]u16{ 2, 4, 8, 16 };
const stream_gyro_ranges = [_]u16{ 250, 500, 1000, 2000 };
// DS-000189 Rev 1.6 §10.2 Table 16, §10.15 Table 18, millihertz.
const stream_gyro_filters = [_]u32{ 0, 151_800, 119_500, 51_200, 23_900, 11_600, 5_700 };
const stream_accel_filters = [_]u32{ 246_000, 246_000, 111_400, 50_400, 23_900, 11_500, 5_700, 473_000 };
const stream_mag_rates = [_]u32{ 10_000, 20_000, 50_000, 100_000 };
const StreamDevice = Stream;

/// Foreground FIFO driver. Borrow the bus, clock and optional interrupt pin.
pub fn Stream(comptime decode_frames: u16, comptime with_mag: bool) type {
    if (decode_frames == 0) @compileError("decode_frames must be nonzero");
    return struct {
        const Self = @This();
        const ChipClock = mdf.imu.ChipClock(u32);
        const Phase = enum { off, idle, sampling, streaming, faulted };
        const batch_limit: u16 = @min(decode_frames, if (with_mag) 12 else 21);
        bus: mdf.base.I2C_Device,
        address: mdf.base.I2C_Device.Address,
        clock: mdf.base.ClockDevice,
        int1: ?mdf.base.Digital_IO,
        scl_hz: u32,
        max_read_bytes: usize,
        phase: Phase = .off,
        irq: std.atomic.Value(bool) = .init(false),
        applied: ?IMU.Applied = null,
        events: IMU.EventConfig = .{},
        divider: u8 = 0,
        correction: i8 = 0,
        gyro_filter: u8 = 1,
        accel_filter: u8 = 7,
        mag: MagState = .{},
        retained_mag_gap: bool = false,
        mag_delivery_pending: bool = false,
        retained_progress: bool = false,
        clock_sync: ChipClock = .{},
        data_ready_seen: bool = false,
        data_ready_revision: u32 = 0,
        overflow_seen: bool = false,
        wom_seen: bool = false,
        event_slot: bool = false,
        event_revision: u32 = 0,
        dropped_events: u16 = 0,
        settle_until: u64 = 0,
        startup_frames: u32 = 0,
        startup_remaining: u32 = 0,
        startup_safe_until: u64 = 0,
        data_loss_risk: ?bool = null,
        fifo_read_progress: bool = false,
        known_fifo_seen: bool = false,
        consumed: u32 = 0,
        overflow_drain: ?u16 = null,
        previous_count: ?u16 = null,
        pending_gap: bool = false,
        pending_loss: bool = false,
        fifo_loss_reported: bool = false,
        deliberate_discard: bool = false,
        mag_nack_seen: bool = false,
        mag_nack_after: ?u32 = null,
        last: ?struct { index: u32, time: u64 } = null,
        deferred_error: ?IMU.Error = null,
        deinit_error: ?IMU.Error = null,
        guard_frames: u16 = 1,
        output: [@as(usize, batch_limit) * (if (with_mag) 21 else 12)]u8 = undefined,

        pub fn create(bus: mdf.base.I2C_Device, address: mdf.base.I2C_Device.Address, clock: mdf.base.ClockDevice, int1: ?mdf.base.Digital_IO, scl_hz: u32, max_read_bytes: usize) Self {
            return .{ .bus = bus, .address = address, .clock = clock, .int1 = int1, .scl_hz = scl_hz, .max_read_bytes = max_read_bytes };
        }

        pub fn imu(self: *Self) IMU {
            return IMU.bind(Self, self);
        }

        pub fn capabilities(self: *Self) IMU.Capabilities {
            return .{ .accel_ranges_g = &stream_accel_ranges, .gyro_ranges_dps = &stream_gyro_ranges, .rates_mhz = &stream_rates, .fifo_frames = if (with_mag) 24 else 42, .max_batch_frames = batch_limit, .chip_timestamp = false, .interrupt = self.int1 != null, .events = .{ .wake_up = true }, .bandwidth_select = true, .mag = if (with_mag) .{ .rates_mhz = &stream_mag_rates, .ngauss_per_lsb = 1_500_000, .to_chip = .x_ny_nz, .streamed = true } else null };
        }
        fn now(self: *const Self) u64 {
            return self.clock.get_time_since_boot().to_us();
        }
        fn retain_abandoned_mag(self: *Self) void {
            if (!with_mag) return;
            const abandoned = self.mag_delivery_pending or self.mag_nack_seen or self.mag_nack_after != null or (self.mag.pending_gap and !self.retained_mag_gap);
            if (abandoned) {
                self.retained_mag_gap = true;
                self.retained_progress = true;
            }
            self.mag_delivery_pending = false;
            self.mag_nack_seen = false;
            self.mag_nack_after = null;
        }
        fn clear_epoch_reports(self: *Self) void {
            self.retain_abandoned_mag();
            if (self.data_ready_seen) self.retained_progress = true;
            self.mag = .{};
            self.mag.pending_gap = self.retained_mag_gap;
        }
        fn fault(self: *Self, err: IMU.Error) IMU.Error {
            self.retain_abandoned_mag();
            self.record_loss(.ready);
            self.data_ready_seen = false;
            self.phase = .faulted;
            self.applied = null;
            return err;
        }
        fn write(self: *Self, reg: u8, value: u8) IMU.Error!void {
            self.bus.write(self.address, &.{ reg, value }) catch return self.fault(error.BusError);
        }
        fn read(self: *Self, reg: u8, out: []u8) IMU.Error!void {
            self.bus.write_then_read(self.address, &.{reg}, out) catch return self.fault(error.BusError);
        }
        fn byte(self: *Self, reg: u8) IMU.Error!u8 {
            var out: [1]u8 = undefined;
            try self.read(reg, &out);
            return out[0];
        }
        fn bank(self: *Self, value: u2) IMU.Error!void {
            // DS-000189 Rev 1.6 §8.65: REG_BANK_SEL exists in every bank.
            try self.write(0x7f, @as(u8, value) << 4);
        }
        fn take_deferred_error(self: *Self) IMU.Error!void {
            const err = self.deferred_error orelse return;
            self.deferred_error = null;
            return err;
        }
        fn require_idle(self: *Self) IMU.Error!void {
            try self.take_deferred_error();
            switch (self.phase) {
                .off => return error.NotInitialized,
                .faulted => return error.Faulted,
                .idle => {},
                else => return error.Busy,
            }
        }
        fn active(self: *Self) IMU.Error!void {
            try self.take_deferred_error();
            switch (self.phase) {
                .off => return error.NotInitialized,
                .faulted => return error.Faulted,
                .sampling, .streaming => {},
                else => return error.Busy,
            }
        }
        fn mag_on(self: *const Self) bool {
            return with_mag and self.applied != null and self.applied.?.mag_rate_mhz != null;
        }
        fn record(self: *const Self) u16 {
            return if (self.mag_on()) 21 else 12;
        }
        fn master(self: *const Self) u8 {
            _ = self;
            return if (with_mag) 0x20 else 0;
        }

        pub fn init(self: *Self) IMU.Error!void {
            try self.take_deferred_error();
            if (self.phase != .off and self.phase != .faulted) return error.Busy;
            self.applied = null;
            self.deinit_error = null;
            self.fifo_loss_reported = false;
            try self.bank(0);
            if (try self.byte(0x00) != 0xea) return self.fault(error.NotFound);
            // DS-000189 Rev 1.6 §8.4; 100 ms reset allowance follows PX4/Zephyr.
            try self.write(0x06, 1);
            if (try self.byte(0x06) != 1) return self.fault(error.Faulted);
            try self.write(0x06, 0x80);
            self.clock.sleep_us(100_000);
            if (try self.byte(0x06) != 0x41) return self.fault(error.Faulted);
            if (try self.byte(0x00) != 0xea) return self.fault(error.NotFound);
            try self.write(0x06, 1);
            try self.write(0x07, 0x3f);
            try self.write(0x05, 0x40);
            try self.write(0x03, 0);
            try self.write(0x0f, 0);
            try self.write(0x76, 0);
            try self.write(0x69, 1);
            try self.bank(1);
            self.correction = @bitCast(try self.byte(0x28));
            try self.bank(0);
            if (with_mag) try self.mag_init();
            self.events = .{};
            self.clear_epoch_reports();
            self.data_ready_seen = false;
            self.overflow_seen = false;
            self.wom_seen = false;
            self.phase = .idle;
        }

        fn master_status(self: *Self) IMU.Error!u8 {
            const value = try self.byte(0x17);
            if (with_mag and value & 1 != 0) {
                // Retain the acknowledgement now. Its gap becomes eligible only
                // beyond the count boundary (or after abandoning that epoch).
                self.mag_nack_seen = true;
                self.retained_mag_gap = true;
                self.retained_progress = true;
            }
            return value;
        }
        // DS-000189 Rev 1.6 §§11.20–11.24. Call only with both sensors off,
        // so the I2C master cycle is bounded by I2C_MST_ODR_CONFIG.
        fn slave4(self: *Self, reg: u8, value: ?u8) IMU.Error!u8 {
            _ = try self.master_status();
            try self.bank(3);
            try self.write(0x13, if (value != null) 0x0c else 0x8c);
            try self.write(0x14, reg);
            if (value) |v| try self.write(0x16, v);
            try self.write(0x15, 0x80);
            const started = self.now();
            try self.bank(0);
            while (true) {
                const master_bits = try self.master_status();
                if (master_bits & 0x10 != 0) return self.fault(error.BusError);
                if (master_bits & 0x40 != 0) break;
                if (self.now() -| started >= 10_000) {
                    try self.bank(3);
                    try self.write(0x15, 0);
                    try self.bank(0);
                    return self.fault(error.Timeout);
                }
                self.clock.sleep_us(100);
            }
            if (value != null) return 0;
            try self.bank(3);
            const result = try self.byte(0x17);
            try self.bank(0);
            return result;
        }
        fn mag_init(self: *Self) IMU.Error!void {
            // DS-000189 Rev 1.6 §§8.2, 11.1–11.3, 14.5 Table 23.
            try self.write(0x03, 2);
            self.clock.sleep_us(1000);
            try self.bank(3);
            try self.write(0x01, 0x17);
            try self.write(0x00, 0);
            try self.write(0x02, 0x80);
            try self.write(0x05, 0);
            try self.bank(0);
            try self.write(0x03, 0x20);
            _ = try self.slave4(0x32, 1);
            self.clock.sleep_us(100_000); // AK09916C §9.2; PX4 reset allowance.
            if (try self.slave4(0x00, null) != 0x48 or try self.slave4(0x01, null) != 0x09) return self.fault(error.NotFound);
            _ = try self.slave4(0x31, 0);
        }

        fn wire(self: *const Self, bytes: u64) u64 {
            return (bytes * 9_000_000 + self.scl_hz - 1) / self.scl_hz;
        }
        fn fast_rate(self: *const Self, rate: u32) u64 {
            return (@as(u64, rate) * @as(u64, @intCast(100_000 + @as(i32, self.correction) * 79)) * 105 + 9_999_999) / 10_000_000;
        }
        fn slow_period(self: *const Self, rate: u32) u64 {
            const denominator = @as(u64, rate) * @as(u64, @intCast(100_000 + @as(i32, self.correction) * 79)) * 95;
            return (10_000_000_000_000_000 + denominator - 1) / denominator;
        }
        fn nominal(self: *const Self, rate: u32) i64 {
            // DS-000189 Rev 1.6 §§9.13, 14.4: positive signed correction is faster.
            return @intCast(@as(u64, 1_000_000_000) * 100_000 * 65536 / (@as(u64, rate) * @as(u64, @intCast(100_000 + @as(i32, self.correction) * 79))));
        }
        fn filter(comptime values: []const u32, ceiling: u32, first: usize) IMU.Error!u8 {
            var best: ?u8 = null;
            for (values, 0..) |bandwidth, i| {
                if (i < first or bandwidth > ceiling) continue;
                if (best == null or bandwidth > values[best.?]) best = @intCast(i);
            }
            return best orelse error.InvalidConfig;
        }
        fn check_events(self: *const Self, cfg: IMU.EventConfig, rate: ?u32, accel: bool) IMU.Error!void {
            if (@as(u8, @bitCast(cfg.enabled)) & ~@as(u8, 8) != 0) return error.InvalidConfig;
            if (!cfg.enabled.wake_up) return;
            if (!accel or cfg.wake_up_threshold_mg > 1020) return error.InvalidConfig;
            if (rate) |r| if (@as(u64, cfg.wake_up_ms) * self.fast_rate(r) > 1_000_000) return error.InvalidConfig;
        }
        pub fn configure(self: *Self, cfg: IMU.Config) IMU.Error!IMU.Applied {
            try self.require_idle();
            if (cfg.batch_frames > batch_limit or (cfg.accel_range_g == null and cfg.gyro_range_dps == null)) return error.InvalidConfig;
            const ri = for (stream_rates, 0..) |rate, i| {
                if (rate >= cfg.rate_mhz) break i;
            } else return error.InvalidConfig;
            const rate = stream_rates[ri];
            const ai = if (cfg.accel_range_g) |v| std.mem.indexOfScalar(u16, &stream_accel_ranges, v) orelse return error.InvalidConfig else 0;
            const gi = if (cfg.gyro_range_dps) |v| std.mem.indexOfScalar(u16, &stream_gyro_ranges, v) orelse return error.InvalidConfig else 0;
            try self.check_events(self.events, rate, cfg.accel_range_g != null);
            const gf = try filter(&stream_gyro_filters, cfg.bandwidth_mhz orelse rate / 2, 1);
            const af = try filter(&stream_accel_filters, cfg.bandwidth_mhz orelse rate / 2, 1);
            const mr: ?u32 = if (cfg.mag_rate_mhz) |requested| blk: {
                if (!with_mag) return error.InvalidConfig;
                for (stream_mag_rates) |r| {
                    if (r >= requested and r <= rate) break :blk r;
                }
                return error.InvalidConfig;
            } else null;
            if (self.max_read_bytes < @as(usize, if (mr != null) 23 else 12)) return error.InvalidConfig;
            var deadline: ?u32 = null;
            var guard: u16 = 1;
            if (cfg.batch_frames != 0) {
                if (self.scl_hz == 0 or self.scl_hz > 400_000) return error.InvalidConfig;
                const size: u64 = if (mr != null) 21 else 12;
                const chunk = @min(@as(usize, decode_frames), self.max_read_bytes / size);
                if (chunk == 0) return error.InvalidConfig;
                var left: u64 = cfg.batch_frames;
                var burst_bytes: u64 = 0;
                while (left != 0) {
                    const n = @min(left, chunk);
                    burst_bytes += 3 + size * n;
                    left -= n;
                }
                const bursts = self.wire(burst_bytes);
                const fixed = self.wire(if (mr != null) 40 else 36);
                // Prefix count (5), four reset/layout writes (12), status (6).
                const overflow = self.wire(23);
                const fast = self.fast_rate(rate);
                const period = @as(u64, cfg.batch_frames) * 1_000_000_000 / fast;
                if (fixed + bursts + overflow > period / 2 or fixed + bursts + overflow + 1730 > period) return error.InvalidConfig;
                const wake = self.wire(24 + size + (if (mr != null) @as(u64, 4) else 0));
                if (self.int1 != null and wake > 500_000_000 / fast) return error.InvalidConfig;
                const arrivals = (self.wire(5 + burst_bytes) * fast + 999_999_999) / 1_000_000_000 + 1;
                if (arrivals >= 512 / size or arrivals + cfg.batch_frames >= 512 / size) return error.InvalidConfig;
                guard = @intCast(arrivals);
                deadline = @intCast((512 / size - cfg.batch_frames - arrivals) * 1_000_000_000 / fast -| fixed);
            }
            try self.bank(2);
            try self.write(0x00, stream_dividers[ri]);
            try self.write(0x10, 0);
            try self.write(0x11, stream_dividers[ri]);
            try self.write(0x01, (gf << 3) | (@as(u8, @intCast(gi)) << 1) | 1);
            try self.write(0x14, (af << 3) | (@as(u8, @intCast(ai)) << 1) | 1);
            try self.bank(0);
            // DS-000189 Rev 1.6 §3.1 Table 1, §3.2 Table 2: reciprocal sensitivity.
            const applied: IMU.Applied = .{ .rate_mhz = rate, .accel_range_g = cfg.accel_range_g, .gyro_range_dps = cfg.gyro_range_dps, .batch_frames = cfg.batch_frames, .accel_ng_per_lsb = if (cfg.accel_range_g != null) @intCast((@as(u64, 1_000_000_000) + (@as(u64, 16384) >> @intCast(ai)) / 2) / (@as(u64, 16384) >> @intCast(ai))) else 0, .gyro_ndps_per_lsb = if (cfg.gyro_range_dps != null) ([_]u32{ 7_633_588, 15_267_176, 30_487_805, 60_975_610 })[gi] else 0, .service_deadline_us = deadline, .accel_bandwidth_mhz = if (cfg.accel_range_g != null) stream_accel_filters[af] else null, .gyro_bandwidth_mhz = if (cfg.gyro_range_dps != null) stream_gyro_filters[gf] else null, .mag_rate_mhz = mr, .mag_ngauss_per_lsb = if (mr != null) 1_500_000 else 0 };
            self.applied = applied;
            self.divider = stream_dividers[ri];
            self.gyro_filter = gf;
            self.accel_filter = af;
            self.guard_frames = guard;
            const seed = self.nominal(rate);
            self.clock_sync = ChipClock.init(seed, @max(1_000_000, @as(u64, @intCast(seed)) * 256 / 65536));
            return applied;
        }
        pub fn configure_events(self: *Self, cfg: IMU.EventConfig) IMU.Error!void {
            try self.require_idle();
            try self.check_events(cfg, if (self.applied) |a| a.rate_mhz else null, if (self.applied) |a| a.accel_range_g != null else true);
            try self.bank(2);
            try self.write(0x12, if (cfg.enabled.wake_up) 3 else 0);
            try self.write(0x13, if (cfg.enabled.wake_up) @intCast((@as(u32, cfg.wake_up_threshold_mg) + 3) / 4) else 0);
            try self.bank(0);
            self.events = cfg;
        }
        fn status(self: *Self) IMU.Error!void {
            // DS-000189 Rev 1.6 §§8.12–8.14: read-to-clear status burst.
            var raw: [3]u8 = undefined;
            try self.read(0x19, &raw);
            self.wom_seen = self.wom_seen or raw[0] & 8 != 0;
            if (raw[1] & 1 != 0) {
                self.data_ready_seen = true;
                self.data_ready_revision +%= 1;
                // This acknowledgement may describe arrivals after the last
                // count. Preserve known eligible data; invalidate only its old
                // settling-only upper bound, including after host preemption.
                if (self.data_loss_risk == false) self.data_loss_risk = null;
            }
            if (raw[2] & 0x1f != 0) {
                self.overflow_seen = true;
                self.record_loss(.unknown);
            }
            self.queue_event();
        }
        fn queue_event(self: *Self) void {
            if (self.wom_seen and self.events.enabled.wake_up) {
                self.event_revision +%= 1;
                if (self.event_slot) self.dropped_events +|= 1 else self.event_slot = true;
            }
            self.wom_seen = false;
        }
        pub fn next_event(self: *Self) ?IMU.MotionEvent {
            if (!self.event_slot) return null;
            self.event_slot = false;
            return .{ .wake_up = .{ .axes = null } };
        }
        fn power_check(self: *Self) IMU.Error!void {
            if (try self.byte(0x06) != 1) return self.fault(error.Faulted);
        }
        fn reset_fifo(self: *Self, enable: bool, gap: bool) IMU.Error!void {
            // DS-000189 Rev 1.6 §§8.2, 8.56–8.59: USER_CTRL gates serial
            // access only. Hold every FIFO at size zero throughout changes to
            // the independent source gates; release only the complete layout.
            try self.write(0x68, 0x1f);
            try self.write(0x67, if (enable) 0x1e else 0);
            try self.write(0x66, if (enable and self.mag_on()) 1 else 0);
            if (enable) {
                // Index startup_frames is the earliest publishable frame.
                // Start this bound before releasing reset, not after its I/O.
                self.startup_safe_until = self.now() + @as(u64, self.startup_frames) * 1_000_000_000 / self.fast_rate(self.applied.?.rate_mhz);
            }
            try self.write(0x68, 0);
            try self.status();
            self.queue_event();
            self.overflow_seen = false;
            if (self.retained_mag_gap) self.mag.pending_gap = true;
            self.mag_nack_after = null;
            self.mag_nack_seen = false;
            self.fifo_loss_reported = false;
            self.consumed = 0;
            self.startup_remaining = self.startup_frames;
            self.previous_count = null;
            self.overflow_drain = null;
            self.clock_sync.rebase();
            if (gap) {
                self.pending_gap = self.last != null;
                if (self.mag_on()) self.mag.reset_fifo();
            }
        }
        pub fn start(self: *Self, cfg: IMU.Start) IMU.Error!void {
            try self.require_idle();
            const applied = self.applied orelse return error.NotConfigured;
            if (cfg.stream and (applied.batch_frames == 0 or applied.accel_range_g == null or applied.gyro_range_dps == null)) return error.InvalidConfig;
            if (self.events.enabled.wake_up and applied.accel_range_g == null) return error.InvalidConfig;
            self.clear_epoch_reports();
            self.fifo_loss_reported = false;
            self.data_ready_seen = false;
            self.overflow_seen = false;
            self.wom_seen = false;
            self.mag_nack_seen = false;
            self.mag_nack_after = null;
            self.last = null;
            self.pending_gap = false;
            if (self.mag_on()) {
                _ = try self.slave4(0x31, 0);
                self.clock.sleep_us(100);
                const mi = std.mem.indexOfScalar(u32, &stream_mag_rates, applied.mag_rate_mhz.?).?;
                _ = try self.slave4(0x31, ([_]u8{ 2, 4, 6, 8 })[mi]);
                try self.bank(3);
                try self.write(0x03, 0x8c);
                try self.write(0x04, 0x10);
                try self.write(0x05, 0x89);
                try self.bank(0);
            }
            // DS-000189 Rev 1.6 §§8.5,10.10: standby axes and aligned divider start.
            try self.write(0x07, (if (applied.accel_range_g == null) @as(u8, 0x38) else 0) | (if (applied.gyro_range_dps == null) @as(u8, 7) else 0));
            try self.bank(2);
            try self.write(0x09, 1);
            try self.write(0x00, self.divider);
            try self.write(0x10, 0);
            try self.write(0x11, self.divider);
            try self.bank(0);
            try self.write(0x10, if (self.events.enabled.wake_up) 8 else 0);
            try self.write(0x11, 1);
            const discard_us = 35_000 + (1_000_000_000 + stream_gyro_filters[self.gyro_filter] - 1) / stream_gyro_filters[self.gyro_filter];
            self.startup_frames = @intCast((discard_us * self.fast_rate(applied.rate_mhz) + 999_999_999) / 1_000_000_000);
            self.settle_until = self.now() + discard_us;
            if (cfg.stream) {
                try self.write(0x03, 0x40 | self.master());
                try self.reset_fifo(true, false);
                try self.write(0x12, 1);
            }
            self.phase = if (cfg.stream) .streaming else .sampling;
        }

        pub fn interrupt(self: *Self) void {
            self.irq.store(true, .release);
        }
        pub fn pending(self: *Self) bool {
            return self.irq.load(.acquire);
        }
        pub fn stop(self: *Self) IMU.Error!void {
            try self.take_deferred_error();
            if (self.phase == .off) return error.NotInitialized;
            if (self.phase == .faulted) return error.Faulted;
            if (self.phase == .idle) return;
            const prior_discard = self.deliberate_discard;
            self.deliberate_discard = true;
            defer self.deliberate_discard = prior_discard;
            const applied = self.applied.?;
            if (self.phase == .streaming) {
                // DS-000189 Rev 1.6 §§8.2, 8.56–8.58: hold size zero
                // until streaming restarts; do not dismantle the source layout.
                try self.write(0x68, 0x1f);
                try self.status();
                self.queue_event();
                self.overflow_seen = false;
                try self.write(0x03, self.master());
            }
            try self.status();
            self.queue_event();
            try self.write(0x07, 0x3f);
            self.clock.sleep_us(self.slow_period(applied.rate_mhz));
            try self.status();
            self.queue_event();
            try self.write(0x10, 0);
            try self.write(0x11, 0);
            try self.write(0x12, 0);
            if (self.mag_on()) {
                try self.bank(3);
                try self.write(0x05, 0);
                try self.bank(0);
                _ = try self.slave4(0x31, 0);
            }
            self.clear_epoch_reports();
            self.mag_nack_seen = false;
            self.mag_nack_after = null;
            self.data_ready_seen = false;
            self.overflow_seen = false;
            self.wom_seen = false;
            self.overflow_drain = null;
            self.previous_count = null;
            self.clock_sync.rebase();
            self.phase = .idle;
        }
        /// Best effort: each step is attempted even when an earlier transfer failed.
        pub fn deinit(self: *Self) void {
            if (self.phase == .off) return;
            const prior_discard = self.deliberate_discard;
            self.deliberate_discard = true;
            defer self.deliberate_discard = prior_discard;
            self.deinit_error = null;
            const was_active = self.phase == .sampling or self.phase == .streaming or self.phase == .faulted;
            const was_streaming = self.phase == .streaming or self.phase == .faulted;
            const had_mag = self.mag_on() or (with_mag and self.phase == .faulted);
            const period = if (self.applied) |a| self.slow_period(a.rate_mhz) else 0;
            self.bank(0) catch |err| {
                self.deinit_error = err;
            };
            if (was_streaming) {
                // DS-000189 Rev 1.6 §§8.2, 8.56–8.58: hold size zero.
                // If this fails, leave the complete layout unchanged while
                // best-effort shutdown proceeds; never release a partial one.
                self.write(0x68, 0x1f) catch |err| {
                    self.cleanup_error(err);
                };
                self.status() catch |err| {
                    self.cleanup_error(err);
                };
                self.queue_event();
                self.overflow_seen = false;
                self.write(0x03, self.master()) catch |err| {
                    self.cleanup_error(err);
                };
            }
            if (was_active) {
                self.status() catch |err| {
                    self.cleanup_error(err);
                };
                self.queue_event();
                self.write(0x07, 0x3f) catch |err| {
                    self.cleanup_error(err);
                };
                self.clock.sleep_us(period);
                self.status() catch |err| {
                    self.cleanup_error(err);
                };
                self.queue_event();
                self.write(0x10, 0) catch |err| {
                    self.cleanup_error(err);
                };
                self.write(0x11, 0) catch |err| {
                    self.cleanup_error(err);
                };
                self.write(0x12, 0) catch |err| {
                    self.cleanup_error(err);
                };
                if (had_mag) {
                    self.bank(3) catch |err| {
                        self.cleanup_error(err);
                    };
                    self.write(0x05, 0) catch |err| {
                        self.cleanup_error(err);
                    };
                    self.bank(0) catch |err| {
                        self.cleanup_error(err);
                    };
                }
            }
            if (with_mag) {
                _ = self.slave4(0x31, 0) catch |err| blk: {
                    self.cleanup_error(err);
                    break :blk 0;
                };
            }
            self.bank(0) catch |err| {
                self.cleanup_error(err);
            };
            self.write(0x06, 0x41) catch |err| {
                self.cleanup_error(err);
            };
            self.applied = null;
            self.clear_epoch_reports();
            self.mag_nack_seen = false;
            self.mag_nack_after = null;
            self.data_ready_seen = false;
            self.overflow_seen = false;
            self.wom_seen = false;
            self.overflow_drain = null;
            self.phase = .off;
        }
        fn cleanup_error(self: *Self, err: IMU.Error) void {
            if (self.deinit_error == null) self.deinit_error = err;
        }
        pub fn read_temperature(self: *Self) IMU.Error!i32 {
            try self.active();
            // DS-000189 Rev 1.6 §8.31: 333.87 counts/C and zero at 21 C.
            var raw: [2]u8 = undefined;
            try self.read(0x39, &raw);
            return @intCast(@divTrunc(@as(i64, std.mem.readInt(i16, &raw, .big)) * 100_000, 33_387) + 21_000);
        }
        fn decode_frame(raw: []const u8) IMU.Frame {
            var frame: IMU.Frame = .{ .timestamp_us = 0, .accel = @splat(0), .gyro = @splat(0), .flags = .{ .accel = true, .gyro = true, .gap_before = false } };
            inline for (0..3) |i| {
                frame.accel[i] = std.mem.readInt(i16, raw[2 * i ..][0..2], .big);
                frame.gyro[i] = std.mem.readInt(i16, raw[6 + 2 * i ..][0..2], .big);
            }
            return frame;
        }
        pub fn read_frame(self: *Self) IMU.Error!IMU.Frame {
            try self.active();
            if (self.phase != .sampling) return error.Busy;
            if (self.now() < self.settle_until) return error.NotReady;
            if (!self.data_ready_seen) {
                try self.status();
                if (!self.data_ready_seen) {
                    try self.power_check();
                    return error.NotReady;
                }
            }
            var raw: [if (with_mag) 23 else 12]u8 = undefined;
            const mag_enabled = self.mag_on();
            try self.read(0x2d, raw[0..if (mag_enabled) @as(usize, 23) else 12]);
            var frame = decode_frame(&raw);
            if (with_mag and mag_enabled) {
                if (self.mag_nack_seen) self.mag.pending_gap = true;
                self.mag_nack_seen = false;
                // The completed burst acknowledged AK09916 status before this
                // next host transfer, so preserve it before that transfer fails.
                self.mag.decode(raw[14..23], &frame);
                self.mag_delivery_pending = frame.flags.mag_new;
                _ = try self.master_status();
                self.mag_delivery_pending = false;
                if (frame.flags.mag_new and frame.flags.mag_gap and !self.mag_nack_seen and self.mag_nack_after == null) self.retained_mag_gap = false;
            }
            frame.timestamp_us = self.now();
            frame.flags.accel = self.applied.?.accel_range_g != null;
            frame.flags.gyro = self.applied.?.gyro_range_dps != null;
            self.data_ready_seen = false;
            return frame;
        }
        pub fn mag_self_test(self: *Self) IMU.Error!struct { pass: bool, counts: [3]i32 } {
            try self.require_idle();
            if (!with_mag) return error.InvalidConfig;
            // AK09916C §§8.2,8.3,9.4.4: power-down gap, measurement deadline and limits.
            _ = try self.slave4(0x31, 0);
            self.clock.sleep_us(100);
            _ = try self.slave4(0x31, 0x10);
            const started = self.now();
            while (true) {
                const begun = self.now();
                const st = try self.slave4(0x10, null);
                if (st & 1 != 0) break;
                if (begun -| started >= 8200) return self.fault(error.Timeout);
            }
            var raw: [6]u8 = undefined;
            for (&raw, 0..) |*v, i| v.* = try self.slave4(@intCast(0x11 + i), null);
            _ = try self.slave4(0x18, null);
            var counts: [3]i32 = undefined;
            inline for (0..3) |i| counts[i] = std.mem.readInt(i16, raw[2 * i ..][0..2], .little);
            return .{ .pass = counts[0] >= -200 and counts[0] <= 200 and counts[1] >= -200 and counts[1] <= 200 and counts[2] >= -1000 and counts[2] <= -200, .counts = counts };
        }
        fn count(self: *Self) IMU.Error!u16 {
            // DS-000189 Rev 1.6 §8.60: reading high first latches both count bytes.
            var raw: [2]u8 = undefined;
            try self.read(0x70, &raw);
            return std.mem.readInt(u16, &raw, .big);
        }
        const LossKind = enum { ready, data, unknown };
        const LossDisposition = enum { none, progress, loss };
        fn loss_disposition(self: *const Self, kind: LossKind) LossDisposition {
            // A late unlatched failure supplies no acknowledged sample evidence.
            if (kind == .ready and !self.data_ready_seen and !self.known_fifo_seen and self.data_loss_risk == null) return .none;
            if (self.phase != .streaming or self.deliberate_discard) return .progress;
            // Known spans survive delayed service; overflow/integrity invalidates
            // the span but not the earliest possible eligible arrival time.
            const risk = if (kind != .unknown and self.data_loss_risk != null)
                self.data_loss_risk.?
            else
                self.now() >= self.startup_safe_until;
            return if (risk) .loss else .progress;
        }
        fn record_loss(self: *Self, kind: LossKind) void {
            switch (self.loss_disposition(kind)) {
                .none => {},
                .progress => self.retained_progress = true,
                .loss => if (!self.fifo_loss_reported) {
                    self.fifo_loss_reported = true;
                    self.pending_loss = true;
                } else if (kind != .unknown) {
                    // The old loss was already reported, but this newly
                    // consumed readiness/data acknowledgement still progressed.
                    self.retained_progress = true;
                },
            }
        }
        fn overflow_start(self: *Self) IMU.Error!void {
            self.record_loss(.unknown);
            self.previous_count = null;
            // DS-000189 Rev 1.6 §§8.56–8.59: leave the complete layout
            // enabled. Snapshot writes cannot replace the unread prefix, even
            // as reads free space. Freeze its length, not the source gates:
            // changing them separately could append a partial-layout record.
            // Any later arrivals are discarded by reset after this prefix.
            self.overflow_drain = (try self.count()) / self.record();
            self.overflow_seen = false;
        }
        fn summary(self: *Self, frames: usize, more: bool) IMU.Serviced {
            const report_progress = self.retained_progress;
            self.retained_progress = false;
            const lost = self.pending_loss;
            self.pending_loss = false;
            const dropped = self.dropped_events;
            self.dropped_events = 0;
            return .{ .frames = frames, .lost_frames = if (lost) null else 0, .lost_since_last = lost, .dropped_events = dropped, .more = more or report_progress or self.deferred_error != null, .drained = !more and !report_progress and self.deferred_error == null };
        }
        fn publish(self: *Self, frame: *IMU.Frame, index: u32) void {
            const target = self.clock_sync.host_time(index).?;
            var host = target;
            if (self.last) |last| {
                if (!self.pending_gap) {
                    const interval: u64 = @intCast(@divTrunc(@as(i64, index -% last.index) * self.clock_sync.rate, 65536));
                    const predicted = last.time +| interval;
                    host = std.math.clamp(target, predicted -| interval / 8, predicted +| interval / 8);
                }
                host = @max(last.time, host);
            }
            frame.timestamp_us = @min(host, self.now());
            frame.flags.gap_before = self.pending_gap;
            self.pending_gap = false;
            self.last = .{ .index = index, .time = frame.timestamp_us };
        }
        pub fn service(self: *Self, out: []IMU.Frame) IMU.Error!IMU.Serviced {
            try self.take_deferred_error();
            if (self.phase == .off or self.phase == .faulted) {
                if (self.pending_loss or self.dropped_events != 0 or self.retained_progress) return self.summary(0, false);
                return if (self.phase == .off) error.NotInitialized else error.Faulted;
            }
            // Reject the argument before any work, so it is never a deferred error.
            if (self.phase == .streaming and out.len < self.applied.?.batch_frames) return error.InvalidConfig;
            _ = self.irq.swap(false, .acq_rel);
            if (self.phase == .idle) return self.summary(0, false);
            const revision = self.event_revision;
            self.data_loss_risk = null;
            self.fifo_read_progress = false;
            self.known_fifo_seen = false;
            defer {
                self.data_loss_risk = null;
                self.fifo_read_progress = false;
                self.known_fifo_seen = false;
            }
            var frames: usize = 0;
            const more = self.service_pass(out, &frames) catch |err| {
                // Report irreversible progress before its later error. Lifecycle
                // calls retain these counters; the next fallible call gets the error.
                if (frames == 0 and !self.fifo_read_progress and !self.pending_loss and !self.retained_progress and self.dropped_events == 0 and self.event_revision == revision) return err;
                self.deferred_error = err;
                return self.summary(frames, true);
            };
            return self.summary(frames, more);
        }
        fn service_pass(self: *Self, out: []IMU.Frame, frames: *usize) IMU.Error!bool {
            // Another status reader may already have acknowledged WOM in hardware.
            self.queue_event();
            if (self.phase == .streaming and self.overflow_drain == null and self.overflow_seen) self.record_loss(.unknown);
            try self.power_check();
            try self.status();
            self.queue_event();
            if (self.phase == .streaming and self.overflow_drain == null and self.overflow_seen) self.record_loss(.unknown);
            if (self.mag_on()) {
                const master_bits = try self.master_status();
                self.mag_nack_seen = self.mag_nack_seen or master_bits & 1 != 0;
            }
            if (self.phase == .sampling) return false;
            return self.service_fifo(out, frames);
        }
        fn service_fifo(self: *Self, out: []IMU.Frame, frames: *usize) IMU.Error!bool {
            const applied = self.applied.?;
            const size = self.record();
            var available: u16 = 0;
            var observed_pending: u16 = 0;
            var count_ready_revision = self.data_ready_revision;
            if (self.overflow_drain) |n| {
                available = n;
                observed_pending = n;
                self.data_loss_risk = n > self.startup_remaining;
            } else {
                var count_bytes: u16 = 0;
                for (0..4) |_| {
                    // New arrivals invalidate a settling-only upper bound. A
                    // known eligible suffix cannot vanish without a FIFO read.
                    if (self.data_loss_risk != true) self.data_loss_risk = null;
                    const before = self.now();
                    count_bytes = try self.count();
                    const after = self.now();
                    count_ready_revision = self.data_ready_revision;
                    observed_pending = @intCast((@as(u32, count_bytes) + size - 1) / size);
                    self.known_fifo_seen = self.known_fifo_seen or count_bytes != 0;
                    if (self.data_loss_risk != true) self.data_loss_risk = observed_pending > self.startup_remaining;
                    if (self.overflow_seen or count_bytes >= 512 - self.guard_frames * size) {
                        try self.overflow_start();
                        break;
                    }
                    if (count_bytes % size != 0 and self.previous_count != null and self.previous_count.? == count_bytes) {
                        self.record_loss(.unknown);
                        try self.reset_fifo(true, true);
                        return false;
                    }
                    self.previous_count = count_bytes;
                    available = count_bytes / size;
                    if (available == 0) break;
                    if (ChipClock.frame_pair(self.consumed +% available -% 1, before, after, @intCast(self.slow_period(applied.rate_mhz)), @intCast(self.wire(5) + 1730))) |pair| {
                        _ = self.clock_sync.observe(pair);
                        break;
                    }
                    self.clock_sync.rejected_pairs +|= 1;
                }
                if (self.overflow_drain) |n| available = n;
                if (self.mag_nack_seen) {
                    const boundary = self.consumed +% available;
                    if (self.mag_nack_after == null) self.mag_nack_after = boundary;
                    self.mag_nack_seen = false;
                }
            }
            if (self.overflow_drain != null and !self.clock_sync.usable(self.now())) {
                try self.reset_fifo(true, true);
                return false;
            }
            if (available == 0) {
                if (self.overflow_drain != null) try self.reset_fifo(true, true);
                return false;
            }
            if (!self.clock_sync.usable(self.now())) return true;
            var remaining = @min(available, applied.batch_frames);
            const max_frames = @min(@as(usize, decode_frames), self.max_read_bytes / size);
            while (remaining != 0) {
                if (!self.clock_sync.usable(self.now())) {
                    if (self.overflow_drain != null) {
                        try self.reset_fifo(true, true);
                        return false;
                    }
                    return true;
                }
                self.data_loss_risk = observed_pending > self.startup_remaining;
                const n = @min(@as(usize, remaining), max_frames);
                const raw = self.output[0 .. n * size];
                self.read(0x72, raw) catch |err| {
                    self.record_loss(.data);
                    return err;
                };
                self.fifo_read_progress = true;
                if (!self.clock_sync.usable(self.now())) {
                    if (self.overflow_drain == null) self.record_loss(.data);
                    try self.reset_fifo(true, true);
                    return false;
                }
                const start_index = self.consumed;
                self.consumed +%= @intCast(n);
                available -= @intCast(n);
                observed_pending -= @intCast(n);
                remaining -= @intCast(n);
                if (self.previous_count) |prev| self.previous_count = prev - @as(u16, @intCast(n * size));
                if (self.overflow_drain != null) self.overflow_drain = available;
                // Snapshot mode preserves all records read even if the flag sets during this burst.
                for (0..n) |i| {
                    const index = start_index +% @as(u32, @intCast(i));
                    if (self.startup_remaining != 0) {
                        self.startup_remaining -= 1;
                        continue;
                    }
                    var frame = decode_frame(raw[i * size ..]);
                    if (self.mag_on()) {
                        if (self.mag_nack_after) |boundary| {
                            if (@as(i32, @bitCast(index -% boundary)) >= 0) {
                                self.mag.pending_gap = true;
                                self.mag_nack_after = null;
                            }
                        }
                        self.mag.decode(raw[i * size + 12 ..][0..9], &frame);
                        if (frame.flags.mag_new and frame.flags.mag_gap and !self.mag_nack_seen and self.mag_nack_after == null) self.retained_mag_gap = false;
                    }
                    self.publish(&frame, index);
                    out[frames.*] = frame;
                    frames.* += 1;
                }
            }
            self.data_loss_risk = observed_pending > self.startup_remaining;
            try self.status();
            // The count owns earlier readiness when its whole observed span was
            // consumed. A later status acknowledgement belongs to new data.
            if (observed_pending == 0 and self.data_ready_revision == count_ready_revision) self.data_ready_seen = false;
            self.queue_event();
            if (self.overflow_drain == null and self.overflow_seen) {
                try self.overflow_start();
                available = self.overflow_drain.?;
            }
            if (self.overflow_drain != null and available == 0) {
                try self.reset_fifo(true, true);
                return false;
            }
            return available != 0;
        }
    };
}

/// Register fixture: every host transfer is recorded before a scripted error.
/// FIFO data is independent of the register map; count begins at its high byte.
const StreamTestBus = struct {
    const Transfer = struct { bank: u2, reg: u8, value: u8 = 0, len: usize, write: bool, at: u64 };
    clock: mdf.base.ClockDevice.TestDevice = .{},
    regs: [4][128]u8 = @splat(@splat(0)),
    mag_regs: [256]u8 = @splat(0),
    bank: u2 = 0,
    transfers: [4096]Transfer = undefined,
    transferred: usize = 0,
    fail_at: ?usize = null,
    reset_until: u64 = 0,
    reset_bad: bool = false,
    // Optional sampling at every transaction boundary, including preemption
    // between source-enable writes. USER_CTRL does not gate DMA (DS §8.2).
    sample_layout: ?u16 = null,
    sample_on_writes_only: bool = false,
    partial_layout: bool = false,
    sample_attempts: usize = 0,
    samples_written: usize = 0,
    count_bytes: u16 = 0,
    count_sequence: []const u16 = &.{},
    count_i: usize = 0,
    count_delay: u64 = 0,
    fifo: [512]u8 = @splat(0),
    fifo_pos: usize = 0,
    overflow_after_burst: u8 = 0,
    burst_delay: u64 = 0,
    ready_each_read: bool = false,
    slave4_nack: bool = false,
    mag_selftest_not_ready: bool = false,
    slave4_timeout: bool = false,
    slave4_busy: usize = 0,
    slave4_poll: usize = 0,
    slave4_stale: bool = false,
    pulse: ?*std.atomic.Value(bool) = null,

    fn init() StreamTestBus {
        var self: StreamTestBus = .{};
        self.regs[0][0] = 0xea;
        self.regs[0][0x06] = 0x41;
        self.mag_regs[0] = 0x48;
        self.mag_regs[1] = 0x09;
        return self;
    }
    fn device(self: *StreamTestBus) mdf.base.I2C_Device {
        return .{ .ptr = self, .vtable = &vtable };
    }
    fn log(self: *StreamTestBus, transfer: Transfer) mdf.base.I2C_Device.InterfaceError!void {
        if (!self.sample_on_writes_only or transfer.write) self.sample();
        std.debug.assert(self.clock.time >= self.reset_until);
        std.debug.assert(self.transferred < self.transfers.len);
        self.transfers[self.transferred] = transfer;
        self.transferred += 1;
        if (self.fail_at != null and self.transferred - 1 == self.fail_at.?) return error.NoAcknowledge;
        self.clock.time += 10;
        if (self.pulse) |irq| irq.store(true, .release);
    }
    fn writev(ptr: *anyopaque, _: mdf.base.I2C_Device.Address, chunks: []const []const u8) mdf.base.I2C_Device.InterfaceError!void {
        const self: *StreamTestBus = @ptrCast(@alignCast(ptr));
        std.debug.assert(chunks.len == 1 and chunks[0].len == 2);
        const reg = chunks[0][0];
        const value = chunks[0][1];
        try self.log(.{ .bank = self.bank, .reg = reg, .value = value, .len = 2, .write = true, .at = self.clock.time });
        if (reg == 0x7f) {
            self.bank = @intCast(value >> 4);
            return;
        }
        self.regs[self.bank][reg] = value;
        if (self.bank == 0 and reg == 0x06 and value == 0x80) {
            self.regs[0][0x06] = if (self.reset_bad) 1 else 0x41;
            self.reset_until = self.clock.time + 100_000;
        }
        if (self.bank == 0 and reg == 0x68 and value == 0x1f) {
            self.count_bytes = 0;
            self.fifo_pos = 0;
        }
        if (self.bank == 3 and reg == 0x15 and value == 0x80) {
            if (self.fail_at == null) std.debug.assert(self.regs[0][0x07] == 0x3f);
            self.slave4_poll = 0;
            const target = self.regs[3][0x14];
            if (self.regs[3][0x13] & 0x80 == 0) {
                self.mag_regs[target] = self.regs[3][0x16];
                if (target == 0x31 and self.regs[3][0x16] == 0x10 and !self.mag_selftest_not_ready) self.mag_regs[0x10] = 1;
            } else self.regs[3][0x17] = self.mag_regs[target];
            self.regs[0][0x17] = if (self.slave4_nack) 0x10 else if (self.slave4_timeout or self.slave4_busy != 0) 0 else 0x40;
        }
    }
    fn write_read(ptr: *anyopaque, _: mdf.base.I2C_Device.Address, tx: []const []const u8, rx: []const []u8) mdf.base.I2C_Device.InterfaceError!void {
        const self: *StreamTestBus = @ptrCast(@alignCast(ptr));
        std.debug.assert(tx.len == 1 and tx[0].len == 1 and rx.len == 1);
        const reg = tx[0][0];
        const out = rx[0];
        try self.log(.{ .bank = self.bank, .reg = reg, .len = out.len, .write = false, .at = self.clock.time });
        if (self.bank == 0 and reg == 0x70) {
            std.debug.assert(out.len == 2);
            const bytes = if (self.count_i < self.count_sequence.len) self.count_sequence[self.count_i] else self.count_bytes;
            self.count_i += 1;
            std.mem.writeInt(u16, out[0..2], bytes, .big);
            self.clock.time += self.count_delay;
            return;
        }
        if (self.bank == 0 and reg == 0x72) {
            std.debug.assert(out.len <= self.count_bytes);
            @memcpy(out, self.fifo[self.fifo_pos..][0..out.len]);
            self.fifo_pos += out.len;
            self.count_bytes -= @intCast(out.len);
            self.regs[0][0x1b] |= self.overflow_after_burst;
            self.clock.time += self.burst_delay;
            return;
        }
        if (self.bank == 0 and reg == 0x17) {
            if (self.slave4_stale) {
                self.regs[0][0x17] = 0x40;
                self.slave4_stale = false;
            }
            if (self.slave4_busy != 0 and !self.slave4_timeout) {
                self.slave4_poll += 1;
                if (self.slave4_poll > self.slave4_busy) self.regs[0][0x17] = 0x40;
            }
        }
        for (out, 0..) |*v, i| v.* = self.regs[self.bank][reg + i];
        if (self.bank == 0 and reg == 0x19) {
            @memset(self.regs[0][0x19..0x1c], 0);
            if (self.ready_each_read) self.regs[0][0x1a] = 1;
        }
        if (self.bank == 0 and reg == 0x17) self.regs[0][0x17] = 0;
    }
    fn sample(self: *StreamTestBus) void {
        const layout = self.sample_layout orelse return;
        self.sample_attempts += 1;
        // DS-000189 Rev 1.6 §§8.56–8.59: independent source writes,
        // held reset keeps size zero, snapshot never replaces unread bytes.
        if (self.regs[0][0x68] & 0x1f != 0) return;
        const sources = self.regs[0][0x67];
        const size: u16 = (if (sources & 0x10 != 0) @as(u16, 6) else 0) +
            @as(u16, @popCount(sources & 0x0e)) * 2 +
            (if (self.regs[0][0x66] & 1 != 0) @as(u16, 9) else 0);
        if (size == 0) return;
        if (size != layout) self.partial_layout = true;
        if (self.fifo_pos != 0) {
            std.mem.copyForwards(u8, &self.fifo, self.fifo[self.fifo_pos..][0..self.count_bytes]);
            self.fifo_pos = 0;
        }
        const n = @min(size, 512 - self.count_bytes);
        @memset(self.fifo[self.count_bytes..][0..n], 0);
        self.count_bytes += n;
        if (n != 0) self.samples_written += 1;
    }
    fn fill(self: *StreamTestBus, n: u16, mag: bool) void {
        const size: usize = if (mag) 21 else 12;
        self.count_bytes = @intCast(n * size);
        self.fifo_pos = 0;
        for (0..n) |i| {
            inline for (0..6) |axis| std.mem.writeInt(i16, self.fifo[i * size + axis * 2 ..][0..2], @intCast(i * 10 + axis), .big);
            if (mag) @memcpy(self.fifo[i * size + 12 ..][0..9], &[_]u8{ 1, @intCast(i + 1), 0, 2, 0, 3, 0, 0, 0 });
        }
    }
    const vtable: mdf.base.I2C_Device.VTable = .{ .writev_fn = writev, .readv_fn = null, .writev_then_readv_fn = write_read };
};

test "ICM Stream initialization, configuration and sampling register fixture" {
    var bus = StreamTestBus.init();
    var dev = Stream(21, false).create(bus.device(), @fromBackingInt(0x68), bus.clock.clock_device(), null, 400_000, 252);
    const imu = dev.imu();
    try imu.init();
    for ([_]bool{ false, true }) |accel_only| {
        _ = try imu.configure(.{
            .rate_mhz = 1_125_000,
            .accel_range_g = if (accel_only) 2 else null,
            .gyro_range_dps = if (accel_only) null else 250,
            .batch_frames = 21,
        });
        try std.testing.expectError(error.InvalidConfig, imu.start(.{ .stream = true }));
    }
    const applied = try imu.configure(.{ .rate_mhz = 1_125_000, .accel_range_g = 2, .gyro_range_dps = 250, .batch_frames = 21 });
    try std.testing.expectEqual(@as(u8, 0), dev.divider);
    try std.testing.expectEqual(@as(u8, 0x39), bus.regs[2][0x14]);
    try std.testing.expectEqual(@as(?u32, 473_000), applied.accel_bandwidth_mhz);
    try imu.start(.{ .stream = false });
    bus.clock.time = dev.settle_until;
    try std.testing.expectError(error.NotReady, imu.read_frame());
    bus.regs[0][0x1a] = 1;
    bus.regs[0][0x2d] = 0xff;
    bus.regs[0][0x2e] = 0xfe;
    const frame = try imu.read_frame();
    try std.testing.expectEqual(@as(i32, -2), frame.accel[0]);
    try std.testing.expectEqual(@as(i32, 21_000), try imu.read_temperature());
    try imu.stop();
    imu.deinit();
    try std.testing.expectEqual(.off, dev.phase);
}

fn stream_fixture(comptime n: u16, comptime mag: bool, bus: *StreamTestBus) Stream(n, mag) {
    return Stream(n, mag).create(bus.device(), @fromBackingInt(0x68), bus.clock.clock_device(), null, 400_000, 512);
}

fn fixture_stream(comptime mag: bool, bus: *StreamTestBus, batch: u16) !Stream(21, mag) {
    var dev = stream_fixture(21, mag, bus);
    try dev.init();
    _ = try dev.configure(.{ .rate_mhz = 112_500, .accel_range_g = 2, .gyro_range_dps = 250, .batch_frames = batch, .mag_rate_mhz = if (mag) 100_000 else null });
    try dev.start(.{ .stream = true });
    bus.clock.time += 1_000_000;
    return dev;
}

test "ICM Stream every rate, range, filter row and admission rejection preserves configuration" {
    for (stream_rates, stream_dividers) |rate, divider| {
        var bus = StreamTestBus.init();
        var dev = stream_fixture(21, false, &bus);
        try dev.init();
        const applied = try dev.configure(.{ .rate_mhz = rate, .accel_range_g = 2, .gyro_range_dps = 250, .batch_frames = 0 });
        try std.testing.expectEqual(divider, bus.regs[2][0]);
        try std.testing.expectEqual(divider, bus.regs[2][0x11]);
        try std.testing.expectEqual(@as(u8, 0), bus.regs[2][0x10]);
        try std.testing.expect(applied.gyro_bandwidth_mhz.? <= rate / 2 and applied.accel_bandwidth_mhz.? <= rate / 2);
        if (rate != 12_500) try std.testing.expectEqual(rate, (try dev.configure(.{ .rate_mhz = rate - 1, .accel_range_g = 2, .gyro_range_dps = 250, .batch_frames = 0 })).rate_mhz);
    }
    var bus = StreamTestBus.init();
    var dev = stream_fixture(21, false, &bus);
    try dev.init();
    for (stream_accel_ranges, 0..) |a, i| for (stream_gyro_ranges, 0..) |g, j| {
        const applied = try dev.configure(.{ .rate_mhz = 112_500, .accel_range_g = a, .gyro_range_dps = g, .batch_frames = 0, .bandwidth_mhz = 24_000 });
        try std.testing.expectEqual(@as(u8, @intCast(i)), (bus.regs[2][0x14] >> 1) & 3);
        try std.testing.expectEqual(@as(u8, @intCast(j)), (bus.regs[2][1] >> 1) & 3);
        try std.testing.expectEqual(@as(?u32, 23_900), applied.accel_bandwidth_mhz);
        try std.testing.expectEqual(@as(?u32, 23_900), applied.gyro_bandwidth_mhz);
        try std.testing.expectEqual(([_]u32{ 61_035, 122_070, 244_141, 488_281 })[i], applied.accel_ng_per_lsb);
    };
    const before = dev.applied;
    try std.testing.expectError(error.InvalidConfig, dev.configure(.{ .rate_mhz = 1_125_001, .accel_range_g = 2, .gyro_range_dps = 250, .batch_frames = 0 }));
    try std.testing.expectEqualDeep(before, dev.applied);
    try std.testing.expectError(error.InvalidConfig, dev.configure(.{ .rate_mhz = 112_500, .accel_range_g = 2, .gyro_range_dps = 250, .batch_frames = 0, .bandwidth_mhz = 5699 }));
    try std.testing.expectError(error.InvalidConfig, dev.configure(.{ .rate_mhz = 112_500, .accel_range_g = 2, .gyro_range_dps = 250, .batch_frames = 0, .mag_rate_mhz = 10_000 }));
}

test "ICM Stream reset and init failures fault, retry repeats full probe, all banks return zero" {
    var baseline = StreamTestBus.init();
    var good = stream_fixture(21, false, &baseline);
    try good.init();
    const len = baseline.transferred;
    for (0..len) |fail| {
        var bus = StreamTestBus.init();
        bus.fail_at = fail;
        var dev = stream_fixture(21, false, &bus);
        try std.testing.expectError(error.BusError, dev.init());
        try std.testing.expectEqual(.faulted, dev.phase);
        bus.fail_at = null;
        try dev.init();
        try std.testing.expectEqual(.idle, dev.phase);
        try std.testing.expectEqual(@as(u2, 0), bus.bank);
        const start = fail + 1;
        try std.testing.expectEqual(@as(u8, 0x7f), bus.transfers[start].reg);
    }
    for ([_]bool{ false, true }) |reset_bad| {
        var bus = StreamTestBus.init();
        bus.reset_bad = reset_bad;
        if (!reset_bad) bus.regs[0][0] = 0;
        var dev = stream_fixture(21, false, &bus);
        try std.testing.expectError(if (reset_bad) error.Faulted else error.NotFound, dev.init());
    }
    try std.testing.expectEqual(@as(u8, 0x7f), baseline.transfers[0].reg);
    try std.testing.expectEqual(@as(u8, 0), baseline.transfers[0].value);
    var reset_index: usize = 0;
    for (baseline.transfers[0..len], 0..) |t, i| if (t.write and t.reg == 0x06 and t.value == 0x80) {
        reset_index = i;
    };
    try std.testing.expect(baseline.transfers[reset_index + 1].at - baseline.transfers[reset_index].at >= 100_000);
}

const UnexpectedPin = struct {
    const Pin = mdf.base.Digital_IO;
    const vtable: Pin.VTable = .{
        .set_direction_fn = set_direction,
        .set_bias_fn = set_bias,
        .write_fn = write,
        .read_fn = read,
    };
    fn set_direction(_: *anyopaque, _: Pin.Direction) Pin.SetDirError!void {
        @panic("unexpected pin direction change");
    }
    fn set_bias(_: *anyopaque, _: ?Pin.State) Pin.SetBiasError!void {
        @panic("unexpected pin bias change");
    }
    fn write(_: *anyopaque, _: Pin.State) Pin.WriteError!void {
        @panic("unexpected pin write");
    }
    fn read(_: *anyopaque) Pin.ReadError!Pin.State {
        @panic("unexpected pin read");
    }
};

test "ICM Stream decode storage matches the reachable batch and record size" {
    inline for (.{ 1, 2, 12, 21, 100 }) |n| {
        inline for (.{ false, true }) |mag| {
            var bus = StreamTestBus.init();
            var dev = stream_fixture(n, mag, &bus);
            const expected: usize = @min(n, if (mag) 12 else 21) * @as(usize, if (mag) 21 else 12);
            try std.testing.expectEqual(expected, @sizeOf(@TypeOf(dev.output)));
            try std.testing.expectEqual(expected, @as(usize, dev.capabilities().max_batch_frames) * @as(usize, if (mag) 21 else 12));
        }
    }
}

test "ICM adapter must hold the configured sampling burst even with a FIFO batch" {
    inline for (.{ false, true }) |mag_path| {
        for ([_]bool{ false, true }) |mag_on| {
            if (mag_on and !mag_path) continue;
            var bus = StreamTestBus.init();
            var dev = stream_fixture(2, mag_path, &bus);
            try dev.init();
            for ([_]u16{ 0, 2 }) |batch| {
                const cfg: IMU.Config = .{ .rate_mhz = 100_000, .accel_range_g = 2, .gyro_range_dps = 250, .batch_frames = batch, .mag_rate_mhz = if (mag_on) 100_000 else null };
                const required: usize = if (mag_on) 23 else 12;
                dev.max_read_bytes = required - 1;
                const before = bus.transferred;
                try std.testing.expectError(error.InvalidConfig, dev.configure(cfg));
                try std.testing.expectEqual(before, bus.transferred);
                dev.max_read_bytes = required;
                _ = try dev.configure(cfg);
            }
        }
    }
}

test "ICM Stream bus-rule rows, pin admission and deadline examples" {
    inline for (.{ false, true }) |mag| {
        for ([_]u32{ 400_000, 100_000 }) |scl| {
            var bus = StreamTestBus.init();
            var dev = stream_fixture(21, mag, &bus);
            try dev.init();
            dev.scl_hz = scl;
            const batch: u16 = if (mag) 12 else 21;
            const highest: u32 = if (mag) (if (scl == 400_000) 562_500 else 187_500) else (if (scl == 400_000) 1_125_000 else 281_250);
            _ = try dev.configure(.{ .rate_mhz = highest, .accel_range_g = 2, .gyro_range_dps = 250, .batch_frames = batch, .mag_rate_mhz = if (mag) 100_000 else null });
            if (highest < 1_125_000) {
                const i = std.mem.indexOfScalar(u32, &stream_rates, highest).?;
                try std.testing.expectError(error.InvalidConfig, dev.configure(.{ .rate_mhz = stream_rates[i + 1], .accel_range_g = 2, .gyro_range_dps = 250, .batch_frames = batch, .mag_rate_mhz = if (mag) 100_000 else null }));
            }
            // A non-null borrowed pin is never accessed by service; it advertises pulses.
            dev.int1 = .{ .ptr = undefined, .vtable = &UnexpectedPin.vtable };
            const pin_rate: u32 = if (mag) (if (scl == 400_000) 375_000 else 93_750) else (if (scl == 400_000) 562_500 else 140_625);
            _ = try dev.configure(.{ .rate_mhz = pin_rate, .accel_range_g = 2, .gyro_range_dps = 250, .batch_frames = batch, .mag_rate_mhz = if (mag) (if (pin_rate < 100_000) @as(u32, 50_000) else 100_000) else null });
            const pi = std.mem.indexOfScalar(u32, &stream_rates, pin_rate).?;
            try std.testing.expectError(error.InvalidConfig, dev.configure(.{ .rate_mhz = stream_rates[pi + 1], .accel_range_g = 2, .gyro_range_dps = 250, .batch_frames = batch, .mag_rate_mhz = if (mag) (if (pin_rate < 100_000) @as(u32, 50_000) else 100_000) else null }));
        }
        var bus = StreamTestBus.init();
        var dev = stream_fixture(21, mag, &bus);
        try dev.init();
        const applied = try dev.configure(.{ .rate_mhz = 112_500, .accel_range_g = 2, .gyro_range_dps = 250, .batch_frames = if (mag) 12 else 21, .mag_rate_mhz = if (mag) 100_000 else null });
        try std.testing.expectEqual(@as(u16, 2), dev.guard_frames);
        try std.testing.expectApproxEqAbs(if (mag) @as(f64, 83_800) else 160_000, @as(f64, @floatFromInt(applied.service_deadline_us.?)), 100);
    }
}

test "ICM Stream whole records and repeated remainder reset" {
    inline for (.{ false, true }) |mag| {
        var bus = StreamTestBus.init();
        var dev = try fixture_stream(mag, &bus, 2);
        dev.startup_remaining = 0;
        bus.fill(2, mag);
        bus.count_bytes += 1;
        var out: [2]IMU.Frame = undefined;
        const first = try dev.service(&out);
        try std.testing.expectEqual(@as(usize, 2), first.frames);
        try std.testing.expect(first.drained and !first.lost_since_last);
        try std.testing.expectEqual(@as(u16, 1), bus.count_bytes);
        const second = try dev.service(&out);
        try std.testing.expect(second.lost_since_last and second.lost_frames == null and second.frames == 0);
    }
}

test "ICM Stream overflow snapshot drains batches once and marks reset gap" {
    inline for (.{ false, true }) |mag| {
        for (0..5) |bit| {
            var bus = StreamTestBus.init();
            var dev = try fixture_stream(mag, &bus, 2);
            dev.startup_remaining = 0;
            bus.fill(1, mag);
            var out: [2]IMU.Frame = undefined;
            _ = try dev.service(&out);
            bus.fill(5, mag);
            bus.regs[0][0x1b] = @as(u8, 1) << @as(u3, @intCast(bit));
            const first = try dev.service(&out);
            try std.testing.expect(first.lost_since_last and first.lost_frames == null and first.frames == 2 and first.more and !first.drained);
            const pairs = dev.clock_sync.rejected_pairs;
            const second = try dev.service(&out);
            try std.testing.expect(!second.lost_since_last and second.more and !second.drained);
            const third = try dev.service(&out);
            try std.testing.expect(third.drained and !third.lost_since_last and third.frames == 1);
            try std.testing.expectEqual(pairs, dev.clock_sync.rejected_pairs);
            try std.testing.expect(dev.overflow_drain == null and dev.clock_sync.latest == null);
            bus.fill(@intCast(dev.startup_frames + 1), mag);
            var saw_gap = false;
            while (!saw_gap and bus.count_bytes >= dev.record()) {
                const next = try dev.service(&out);
                if (next.frames != 0) saw_gap = out[0].flags.gap_before;
            }
            try std.testing.expect(saw_gap);
        }
    }
}

test "ICM Stream overflow count and anchor expiry discard at once" {
    var bus = StreamTestBus.init();
    var dev = try fixture_stream(false, &bus, 2);
    dev.startup_remaining = 0;
    bus.clock.time = @max(bus.clock.time, dev.startup_safe_until + 1);
    var out: [2]IMU.Frame = undefined;
    bus.fill(42, false);
    const lost = try dev.service(&out);
    try std.testing.expect(lost.lost_since_last and lost.lost_frames == null and lost.frames == 0 and lost.drained);
    dev.startup_remaining = 0;
    bus.clock.time = @max(bus.clock.time, dev.startup_safe_until + 1);
    bus.fill(1, false);
    _ = try dev.service(&out);
    bus.fill(42, false);
    const first = try dev.service(&out);
    try std.testing.expect(first.frames == 2 and first.lost_since_last and first.more);
    bus.clock.time += 100_000_000;
    const expired = try dev.service(&out);
    try std.testing.expect(expired.frames == 0 and expired.drained and !expired.lost_since_last);
    dev.startup_remaining = 0;
    bus.clock.time = @max(bus.clock.time, dev.startup_safe_until + 1);
    bus.fill(1, false);
    _ = try dev.service(&out);
    bus.fill(5, false);
    bus.regs[0][0x1b] = 1;
    bus.burst_delay = 100_000_000;
    const during = try dev.service(&out);
    try std.testing.expect(during.frames == 0 and during.drained and during.lost_since_last);
}

test "ICM Stream overflow after burst retains intact data and power check faults" {
    var bus = StreamTestBus.init();
    var dev = try fixture_stream(false, &bus, 2);
    dev.startup_remaining = 0;
    bus.fill(2, false);
    bus.overflow_after_burst = 1;
    var out: [2]IMU.Frame = undefined;
    const result = try dev.service(&out);
    try std.testing.expect(result.frames == 2 and result.lost_since_last and result.lost_frames == null);
    try std.testing.expectEqual(@as(i32, 10), out[1].accel[0]);
    bus.regs[0][0x06] = 0x41;
    try std.testing.expectError(error.Faulted, dev.service(&out));
}

test "ICM Stream count pair retries and quantization width" {
    var bus = StreamTestBus.init();
    var dev = try fixture_stream(false, &bus, 2);
    dev.startup_remaining = 0;
    bus.fill(1, false);
    bus.count_delay = dev.wire(5) + 1731;
    var out: [2]IMU.Frame = undefined;
    const before = bus.count_i;
    const waiting = try dev.service(&out);
    try std.testing.expect(waiting.more and !waiting.drained and waiting.frames == 0);
    try std.testing.expectEqual(before + 4, bus.count_i);
    try std.testing.expectEqual(@as(u32, 4), dev.clock_sync.rejected_pairs);
    bus.count_delay = 0;
    const got = try dev.service(&out);
    try std.testing.expectEqual(@as(usize, 1), got.frames);
    const latest = dev.clock_sync.latest.?;
    try std.testing.expectEqual(@as(u32, 0), latest.pair.chip);
    try std.testing.expectEqual(@as(u32, @intCast(dev.slow_period(dev.applied.?.rate_mhz) + 10)), latest.pair.width);
    dev.clock_sync.rebase();
    bus.count_bytes = 0;
    _ = try dev.service(&out);
    try std.testing.expect(dev.clock_sync.latest == null);
}

test "ICM Stream startup loss exclusion, notification and deferred partial error" {
    var bus = StreamTestBus.init();
    var dev = try fixture_stream(false, &bus, 2);
    var out: [2]IMU.Frame = undefined;
    var total: usize = 0;
    bus.fill(@intCast(dev.startup_frames + 1), false);
    bus.pulse = &dev.irq;
    dev.interrupt();
    while (bus.count_bytes >= 12) {
        const result = try dev.service(&out);
        total += result.frames;
        try std.testing.expect(!result.lost_since_last);
    }
    try std.testing.expectEqual(@as(usize, 1), total);
    try std.testing.expect(dev.pending());
    bus.pulse = null;
    bus.fill(1, false);
    bus.fail_at = bus.transferred + 4;
    const partial = try dev.service(&out);
    try std.testing.expectEqual(@as(usize, 1), partial.frames);
    try std.testing.expect(partial.more);
    const before = bus.transferred;
    try std.testing.expectError(error.BusError, dev.service(&out));
    try std.testing.expectEqual(before, bus.transferred);
}

test "ICM Stream WOM encoding, duration recheck and data-ready latches" {
    var bus = StreamTestBus.init();
    var dev = stream_fixture(21, false, &bus);
    try dev.init();
    _ = try dev.configure(.{ .rate_mhz = 112_500, .accel_range_g = 2, .gyro_range_dps = 250, .batch_frames = 0 });
    try dev.configure_events(.{ .enabled = .{ .wake_up = true }, .wake_up_threshold_mg = 5, .wake_up_ms = 8 });
    try std.testing.expectEqual(@as(u8, 2), bus.regs[2][0x13]);
    try std.testing.expectError(error.InvalidConfig, dev.configure_events(.{ .enabled = .{ .wake_up = true }, .wake_up_threshold_mg = 1021 }));
    try std.testing.expectError(error.InvalidConfig, dev.configure(.{ .rate_mhz = 1_125_000, .accel_range_g = 16, .gyro_range_dps = 250, .batch_frames = 0 }));
    try dev.start(.{ .stream = false });
    bus.clock.time = dev.settle_until;
    bus.regs[0][0x19] = 8;
    bus.regs[0][0x1a] = 1;
    var out: [1]IMU.Frame = undefined;
    _ = try dev.service(&out);
    const call = bus.transferred;
    _ = try dev.read_frame();
    try std.testing.expectEqual(@as(u8, 0x2d), bus.transfers[call].reg);
    try std.testing.expect(dev.next_event().?.wake_up.axes == null);
    bus.regs[0][0x19] = 8;
    _ = try dev.service(&out);
    bus.regs[0][0x19] = 8;
    const duplicate = try dev.service(&out);
    try std.testing.expectEqual(@as(u16, 1), duplicate.dropped_events);
    try dev.stop();
    try std.testing.expect(dev.next_event() != null);
}

test "ICM Stream mag bring-up identity, slave4 stale DONE, NACK and timeout" {
    for ([_]bool{ false, true }) |second| {
        var bus = StreamTestBus.init();
        bus.mag_regs[if (second) @as(usize, 1) else 0] = 0;
        var dev = stream_fixture(21, true, &bus);
        try std.testing.expectError(error.NotFound, dev.init());
        try std.testing.expectEqual(.faulted, dev.phase);
    }
    for ([_]bool{ false, true }) |timeout| {
        var bus = StreamTestBus.init();
        bus.slave4_timeout = timeout;
        bus.slave4_nack = !timeout;
        var dev = stream_fixture(21, true, &bus);
        try std.testing.expectError(if (timeout) error.Timeout else error.BusError, dev.init());
        try std.testing.expectEqual(.faulted, dev.phase);
        dev.deinit();
        try std.testing.expectEqual(.off, dev.phase);
    }
    var bus = StreamTestBus.init();
    var dev = stream_fixture(21, true, &bus);
    try dev.init();
    bus.slave4_stale = true;
    bus.slave4_busy = 2;
    bus.mag_regs[0x20] = 0x42;
    const before = bus.transferred;
    try std.testing.expectEqual(@as(u8, 0x42), try dev.slave4(0x20, null));
    try std.testing.expectEqual(@as(u8, 0x17), bus.transfers[before].reg);
    try std.testing.expect(!bus.transfers[before].write);
    try std.testing.expectEqual(@as(u2, 0), bus.bank);
    try std.testing.expect(bus.slave4_poll > bus.slave4_busy);
}

test "ICM Stream mag rate start stop and 23-byte sample burst" {
    for (stream_mag_rates, [_]u8{ 2, 4, 6, 8 }) |rate, mode| {
        var bus = StreamTestBus.init();
        var dev = stream_fixture(21, true, &bus);
        try dev.init();
        _ = try dev.configure(.{ .rate_mhz = 112_500, .accel_range_g = 2, .gyro_range_dps = 250, .batch_frames = 0, .mag_rate_mhz = rate });
        const before = bus.transferred;
        try dev.start(.{ .stream = false });
        try std.testing.expectEqual(mode, bus.mag_regs[0x31]);
        try std.testing.expectEqual(@as(u8, 0x8c), bus.regs[3][3]);
        try std.testing.expectEqual(@as(u8, 0x10), bus.regs[3][4]);
        try std.testing.expectEqual(@as(u8, 0x89), bus.regs[3][5]);
        var down: ?u64 = null;
        var continuous: ?u64 = null;
        for (bus.transfers[before..bus.transferred]) |t| {
            if (t.write and t.bank == 3 and t.reg == 0x16 and t.value == 0) down = t.at;
            if (t.write and t.bank == 3 and t.reg == 0x16 and t.value == mode) continuous = t.at;
        }
        try std.testing.expect(continuous.? - down.? >= 100);
        bus.clock.time = dev.settle_until;
        bus.regs[0][0x1a] = 1;
        @memcpy(bus.regs[0][0x3b..0x44], &[_]u8{ 1, 0xfe, 0xff, 2, 0, 3, 0, 0, 8 });
        const sample_start = bus.transferred;
        const sample = try dev.read_frame();
        try std.testing.expect(sample.flags.mag and sample.flags.mag_new and sample.flags.mag_overflow);
        try std.testing.expectEqual(@as(i32, -2), sample.mag[0]);
        try std.testing.expectEqual(@as(usize, 23), bus.transfers[sample_start + 1].len);
        try std.testing.expectEqual(@as(u8, 0x17), bus.transfers[sample_start + 2].reg);
        try dev.stop();
        try std.testing.expectEqual(@as(u8, 0), bus.mag_regs[0x31]);
        try std.testing.expect(dev.mag.held == null);
    }
}

test "ICM Stream slave4 errors in start stop and mag selftest fault" {
    inline for (.{ false, true }) |timeout| {
        for (0..3) |op| {
            var bus = StreamTestBus.init();
            var dev = stream_fixture(21, true, &bus);
            try dev.init();
            _ = try dev.configure(.{ .rate_mhz = 112_500, .accel_range_g = 2, .gyro_range_dps = 250, .batch_frames = 0, .mag_rate_mhz = 100_000 });
            if (op == 1) try dev.start(.{ .stream = false });
            bus.slave4_timeout = timeout;
            bus.slave4_nack = !timeout;
            const expected = if (timeout) error.Timeout else error.BusError;
            if (op == 0) try std.testing.expectError(expected, dev.start(.{ .stream = false })) else if (op == 1) try std.testing.expectError(expected, dev.stop()) else try std.testing.expectError(expected, dev.mag_self_test());
            try std.testing.expectEqual(.faulted, dev.phase);
        }
    }
}

test "ICM Stream mag selftest limits and measurement timeout" {
    for ([_]i16{ -1001, -1000, -200, -199 }) |z| {
        var bus = StreamTestBus.init();
        var dev = stream_fixture(21, true, &bus);
        try dev.init();
        std.mem.writeInt(i16, bus.mag_regs[0x11..0x13], -200, .little);
        std.mem.writeInt(i16, bus.mag_regs[0x13..0x15], 200, .little);
        std.mem.writeInt(i16, bus.mag_regs[0x15..0x17], z, .little);
        const result = try dev.mag_self_test();
        try std.testing.expectEqual(z >= -1000 and z <= -200, result.pass);
        try std.testing.expectEqual([3]i32{ -200, 200, z }, result.counts);
        try std.testing.expectEqual(.idle, dev.phase);
        try std.testing.expectEqual(@as(u2, 0), bus.bank);
    }
    var bus = StreamTestBus.init();
    var dev = stream_fixture(21, true, &bus);
    try dev.init();
    bus.mag_selftest_not_ready = true;
    const before = bus.clock.time;
    try std.testing.expectError(error.Timeout, dev.mag_self_test());
    try std.testing.expect(bus.clock.time - before >= 8200);
    try std.testing.expectEqual(.faulted, dev.phase);
}

test "ICM Stream slave0 NACK gap begins beyond current FIFO count and on later polled frame" {
    var bus = StreamTestBus.init();
    var dev = try fixture_stream(true, &bus, 2);
    dev.startup_remaining = 0;
    bus.fill(2, true);
    bus.regs[0][0x17] = 1;
    var out: [2]IMU.Frame = undefined;
    _ = try dev.service(&out);
    try std.testing.expect(!out[0].flags.mag_gap and !out[1].flags.mag_gap);
    bus.fill(1, true);
    _ = try dev.service(&out);
    try std.testing.expect(out[0].flags.mag_new and out[0].flags.mag_gap);
    try dev.stop();
    try dev.start(.{ .stream = false });
    bus.clock.time = dev.settle_until;
    bus.regs[0][0x17] = 1;
    _ = try dev.service(&out);
    bus.regs[0][0x1a] = 1;
    @memcpy(bus.regs[0][0x3b..0x44], &[_]u8{ 1, 9, 0, 8, 0, 7, 0, 0, 0 });
    const sample = try dev.read_frame();
    try std.testing.expect(sample.flags.mag_new and sample.flags.mag_gap);
}

test "ICM Stream deinit continues every step after error and always ends off" {
    inline for (.{ false, true }) |mag| {
        var baseline = StreamTestBus.init();
        var good = try fixture_stream(mag, &baseline, 2);
        const start = baseline.transferred;
        good.deinit();
        const steps = baseline.transferred - start;
        for (0..steps) |fail| {
            var bus = StreamTestBus.init();
            var dev = try fixture_stream(mag, &bus, 2);
            const first = bus.transferred;
            bus.fail_at = first + fail;
            dev.deinit();
            try std.testing.expectEqual(.off, dev.phase);
            try std.testing.expect(dev.applied == null);
            try std.testing.expect(dev.deinit_error != null);
            const last_transfer = bus.transfers[bus.transferred - 1];
            try std.testing.expect(last_transfer.write and last_transfer.reg == 0x06 and last_transfer.value == 0x41);
            try std.testing.expect(bus.transferred >= first + fail + 1);
        }
    }
}

test "ICM Stream PLL correction centre and capabilities" {
    for ([_]i8{ 12, -12, 127, -128 }) |code| {
        var bus = StreamTestBus.init();
        bus.regs[1][0x28] = @bitCast(code);
        var dev = stream_fixture(21, false, &bus);
        try dev.init();
        _ = try dev.configure(.{ .rate_mhz = 112_500, .accel_range_g = 2, .gyro_range_dps = 250, .batch_frames = 0 });
        const expected = 1_000_000.0 / (112.5 * (1.0 + @as(f64, @floatFromInt(code)) * 0.00079));
        try std.testing.expectApproxEqAbs(expected, @as(f64, @floatFromInt(dev.clock_sync.rate)) / 65536, 0.001);
    }
    var bus = StreamTestBus.init();
    var plain = stream_fixture(21, false, &bus);
    var mag = stream_fixture(21, true, &bus);
    try std.testing.expectEqual(@as(u16, 42), plain.capabilities().fifo_frames);
    try std.testing.expectEqual(@as(u16, 24), mag.capabilities().fifo_frames);
    try std.testing.expectEqual(@as(u16, 12), mag.capabilities().max_batch_frames);
    try std.testing.expect(!plain.capabilities().chip_timestamp and plain.capabilities().mag == null);
    try std.testing.expect(mag.capabilities().bandwidth_select and mag.capabilities().events.wake_up);
}

test "ICM Stream exact filter table and FIFO reset write order" {
    const gyro = [_]u8{ 6, 6, 6, 6, 6, 5, 5, 5, 5, 5, 5, 4, 4, 4, 4, 3, 3, 3, 3, 3, 2, 1, 1, 1 };
    const accel = [_]u8{ 6, 6, 6, 6, 6, 5, 5, 5, 5, 5, 5, 4, 4, 4, 4, 3, 3, 3, 3, 2, 2, 2, 1, 7 };
    for (stream_rates, gyro, accel) |rate, g, a| {
        var bus = StreamTestBus.init();
        var dev = stream_fixture(21, false, &bus);
        try dev.init();
        _ = try dev.configure(.{ .rate_mhz = rate, .accel_range_g = 2, .gyro_range_dps = 250, .batch_frames = 0 });
        try std.testing.expectEqual(g, dev.gyro_filter);
        try std.testing.expectEqual(a, dev.accel_filter);
    }
    inline for (.{ false, true }) |mag| {
        var bus = StreamTestBus.init();
        var dev = try fixture_stream(mag, &bus, 2);
        const before = bus.transferred;
        try dev.reset_fifo(true, true);
        const regs = [_]u8{ 0x68, 0x67, 0x66, 0x68, 0x19 };
        const values = [_]u8{ 0x1f, 0x1e, if (mag) 1 else 0, 0, 0 };
        try std.testing.expectEqual(regs.len, bus.transferred - before);
        for (regs, values, 0..) |reg, value, i| {
            const transfer = bus.transfers[before + i];
            try std.testing.expectEqual(reg, transfer.reg);
            if (i + 1 != regs.len) {
                try std.testing.expect(transfer.write);
                try std.testing.expectEqual(value, transfer.value);
            } else try std.testing.expect(!transfer.write and transfer.len == 3);
        }
    }
}

test "ICM Stream overflow loss remains retained when recount fails and stop cancels drain" {
    var bus = StreamTestBus.init();
    var dev = try fixture_stream(false, &bus, 2);
    dev.startup_remaining = 0;
    var out: [2]IMU.Frame = undefined;
    bus.fill(1, false);
    _ = try dev.service(&out);
    bus.fill(4, false);
    bus.regs[0][0x1b] = 1;
    bus.fail_at = bus.transferred + 3;
    const retained = try dev.service(&out);
    try std.testing.expect(retained.lost_since_last and retained.lost_frames == null and retained.more and !retained.drained);
    const errored_at = bus.transferred;
    try std.testing.expectError(error.BusError, dev.service(&out));
    try std.testing.expectEqual(errored_at, bus.transferred);
    bus.fail_at = null;
    try dev.init();
    _ = try dev.configure(.{ .rate_mhz = 112_500, .accel_range_g = 2, .gyro_range_dps = 250, .batch_frames = 2 });
    try dev.start(.{ .stream = true });
    dev.startup_remaining = 0;
    bus.fill(1, false);
    _ = try dev.service(&out);
    bus.fill(5, false);
    bus.regs[0][0x1b] = 1;
    _ = try dev.service(&out);
    try std.testing.expect(dev.overflow_drain != null);
    try dev.stop();
    try std.testing.expectEqual(.idle, dev.phase);
    try std.testing.expect(dev.overflow_drain == null);
}

test "ICM Stream overflow threshold boundary excludes unsafe pairs in both layouts" {
    inline for (.{ false, true }) |mag| {
        for ([_]bool{ false, true }) |at_threshold| {
            var bus = StreamTestBus.init();
            var dev = try fixture_stream(mag, &bus, 2);
            dev.startup_remaining = 0;
            const threshold = 512 - dev.guard_frames * dev.record();
            bus.fill(if (mag) 24 else 42, mag);
            bus.count_bytes = threshold - @intFromBool(!at_threshold);
            var out: [2]IMU.Frame = undefined;
            const result = try dev.service(&out);
            if (at_threshold) {
                try std.testing.expect(result.lost_since_last and result.frames == 0 and dev.clock_sync.latest == null);
            } else try std.testing.expect(!result.lost_since_last and result.frames == 2 and dev.clock_sync.latest != null);
        }
    }
}

test "ICM Stream reconfiguration bank errors fault and mag invalid rates preserve applied" {
    var baseline = StreamTestBus.init();
    var reference = stream_fixture(21, true, &baseline);
    try reference.init();
    const before = baseline.transferred;
    _ = try reference.configure(.{ .rate_mhz = 112_500, .accel_range_g = 2, .gyro_range_dps = 250, .batch_frames = 0, .mag_rate_mhz = 100_000 });
    const operations = baseline.transferred - before;
    for (0..operations) |i| {
        var bus = StreamTestBus.init();
        var dev = stream_fixture(21, true, &bus);
        try dev.init();
        bus.fail_at = bus.transferred + i;
        try std.testing.expectError(error.BusError, dev.configure(.{ .rate_mhz = 112_500, .accel_range_g = 2, .gyro_range_dps = 250, .batch_frames = 0, .mag_rate_mhz = 100_000 }));
        try std.testing.expectEqual(.faulted, dev.phase);
    }
    const saved = reference.applied;
    try std.testing.expectError(error.InvalidConfig, reference.configure(.{ .rate_mhz = 93_750, .accel_range_g = 2, .gyro_range_dps = 250, .batch_frames = 0, .mag_rate_mhz = 100_000 }));
    try std.testing.expectError(error.InvalidConfig, reference.configure(.{ .rate_mhz = 112_500, .accel_range_g = 2, .gyro_range_dps = 250, .batch_frames = 0, .mag_rate_mhz = 100_001 }));
    try std.testing.expectEqualDeep(saved, reference.applied);
}

test "ICM auxiliary one or ten master reads per record retain changed samples" {
    for ([_]usize{ 1, 10 }) |reads| {
        var state: MagState = .{};
        var frame: IMU.Frame = .{ .timestamp_us = 0, .accel = @splat(0), .gyro = @splat(0), .flags = .{ .accel = true, .gyro = true, .gap_before = false } };
        const initial = [9]u8{ 1, 1, 0, 2, 0, 3, 0, 0, 0 };
        state.decode(&initial, &frame);
        for (2..20) |measurement| {
            const raw = [9]u8{ if (reads == 1) 1 else 0, @intCast(measurement), 0, 2, 0, 3, 0, 0, 0 };
            state.decode(&raw, &frame);
            try std.testing.expect(frame.flags.mag_new);
            try std.testing.expectEqual(@as(i32, @intCast(measurement)), frame.mag[0]);
            state.decode(&raw, &frame);
            try std.testing.expect(!frame.flags.mag_new);
        }
    }
}

test "ICM Stream read_frame power-loss check and overflow latch survive unrelated status reads" {
    var bus = StreamTestBus.init();
    var dev = stream_fixture(21, false, &bus);
    try dev.init();
    _ = try dev.configure(.{ .rate_mhz = 112_500, .accel_range_g = 2, .gyro_range_dps = 250, .batch_frames = 2 });
    try dev.start(.{ .stream = false });
    bus.clock.time = dev.settle_until;
    bus.regs[0][0x1b] = 0x10;
    try std.testing.expectError(error.NotReady, dev.read_frame());
    try std.testing.expect(dev.overflow_seen);
    const last_transfer = bus.transfers[bus.transferred - 1];
    try std.testing.expectEqual(@as(u8, 0x06), last_transfer.reg);
    bus.regs[0][0x06] = 0x41;
    try std.testing.expectError(error.Faulted, dev.read_frame());
    try std.testing.expectEqual(.faulted, dev.phase);
}

test "ICM Stream faulted deinit stops slave0 and reset clears old NACK boundary" {
    var bus = StreamTestBus.init();
    var dev = try fixture_stream(true, &bus, 2);
    dev.mag_nack_after = 1000;
    dev.mag_nack_seen = true;
    try dev.reset_fifo(true, true);
    try std.testing.expect(dev.mag_nack_after == null and !dev.mag_nack_seen);
    dev.phase = .faulted;
    dev.applied = null;
    const before = bus.transferred;
    dev.deinit();
    var slave0_off = false;
    for (bus.transfers[before..bus.transferred]) |transfer| {
        if (transfer.bank == 3 and transfer.reg == 5 and transfer.write and transfer.value == 0) slave0_off = true;
    }
    try std.testing.expect(slave0_off);
    try std.testing.expectEqual(.off, dev.phase);
}

test "ICM Stream startup discard count at every rate and first eligible boundary" {
    // DS-000189 Rev 1.6 §3.1 Table 1 and design policy: 35 ms plus
    // reciprocal selected gyro bandwidth, rounded up at centre plus 5%.
    const expected = [_]u32{ 3, 4, 4, 5, 5, 4, 4, 4, 5, 6, 6, 5, 6, 7, 8, 7, 8, 9, 11, 13, 13, 17, 25, 50 };
    for (stream_rates, expected) |rate, discard| {
        var bus = StreamTestBus.init();
        var dev = stream_fixture(21, false, &bus);
        try dev.init();
        _ = try dev.configure(.{ .rate_mhz = rate, .accel_range_g = 2, .gyro_range_dps = 250, .batch_frames = 21 });
        try dev.start(.{ .stream = true });
        bus.clock.time += 1_000_000;
        try std.testing.expectEqual(discard, dev.startup_frames);
        var out: [21]IMU.Frame = undefined;
        var left = discard;
        while (left != 0) {
            const n = @min(left, 21);
            bus.fill(@intCast(n), false);
            const result = try dev.service(&out);
            try std.testing.expect(result.frames == 0 and !result.lost_since_last and result.lost_frames.? == 0);
            left -= n;
        }
        bus.fill(1, false);
        const first = try dev.service(&out);
        try std.testing.expect(first.frames == 1 and !first.lost_since_last and !out[0].flags.gap_before);
        try std.testing.expectEqual(discard, dev.last.?.index);
    }
}

fn cleanup_steps(transfers: []const StreamTestBus.Transfer, out: []u16) usize {
    var n: usize = 0;
    for (transfers) |t| {
        // Slave4 is one best-effort high-level operation: an error may stop its
        // internal transfer, but never prevents subsequent chip sleep writes.
        // Bank transitions inside that operation are therefore not compared.
        if (t.write and t.reg == 0x7f) continue;
        if (t.bank == 3 and t.reg >= 0x13 and t.reg <= 0x17) continue;
        if (t.bank == 0 and t.reg == 0x17) continue;
        const key: u16 = t.reg; // A failed bank write can leave the physical bank unknown.
        out[n] = key;
        n += 1;
    }
    return n;
}

test "ICM Stream every deinit high-level step survives errors in sampling streaming and faulted" {
    inline for (.{ false, true }) |mag| {
        for (0..3) |phase| {
            var baseline = StreamTestBus.init();
            var reference = try fixture_stream(mag, &baseline, 2);
            if (phase == 0) {
                try reference.stop();
                try reference.start(.{ .stream = false });
            }
            if (phase == 2) {
                reference.phase = .faulted;
                reference.applied = null;
            }
            const begin = baseline.transferred;
            reference.deinit();
            var required: [64]u16 = undefined;
            const required_n = cleanup_steps(baseline.transfers[begin..baseline.transferred], &required);
            for (begin..baseline.transferred) |fail| {
                var bus = StreamTestBus.init();
                var dev = try fixture_stream(mag, &bus, 2);
                if (phase == 0) {
                    try dev.stop();
                    try dev.start(.{ .stream = false });
                }
                if (phase == 2) {
                    dev.phase = .faulted;
                    dev.applied = null;
                }
                const start = bus.transferred;
                bus.fail_at = start + fail - begin;
                dev.deinit();
                var actual: [64]u16 = undefined;
                const n = cleanup_steps(bus.transfers[start..bus.transferred], &actual);
                try std.testing.expectEqualSlices(u16, required[0..required_n], actual[0..n]);
                try std.testing.expectEqual(.off, dev.phase);
            }
        }
    }
}

const ExpectedStreamTransfer = struct { bank: u2, reg: u8, value: ?u8 = null, len: usize = 1 };
fn expect_stream_trace(actual: []const StreamTestBus.Transfer, expected: []const ExpectedStreamTransfer) !void {
    try std.testing.expectEqual(expected.len, actual.len);
    for (actual, expected) |a, e| {
        try std.testing.expectEqual(e.bank, a.bank);
        try std.testing.expectEqual(e.reg, a.reg);
        try std.testing.expectEqual(e.value != null, a.write);
        try std.testing.expectEqual(if (e.value != null) @as(usize, 2) else e.len, a.len);
        if (e.value) |value| try std.testing.expectEqual(value, a.value);
    }
}

test "ICM Stream complete literal magnetometer bring-up bus trace" {
    var bus = StreamTestBus.init();
    var dev = stream_fixture(21, true, &bus);
    try dev.init();
    // Independent sequence from the design's init and AK09916 bring-up rows.
    try expect_stream_trace(bus.transfers[0..bus.transferred], &.{
        .{ .bank = 0, .reg = 0x7f, .value = 0 },    .{ .bank = 0, .reg = 0 },
        .{ .bank = 0, .reg = 6, .value = 1 },       .{ .bank = 0, .reg = 6 },
        .{ .bank = 0, .reg = 6, .value = 0x80 },    .{ .bank = 0, .reg = 6 },
        .{ .bank = 0, .reg = 0 },                   .{ .bank = 0, .reg = 6, .value = 1 },
        .{ .bank = 0, .reg = 7, .value = 0x3f },    .{ .bank = 0, .reg = 5, .value = 0x40 },
        .{ .bank = 0, .reg = 3, .value = 0 },       .{ .bank = 0, .reg = 0x0f, .value = 0 },
        .{ .bank = 0, .reg = 0x76, .value = 0 },    .{ .bank = 0, .reg = 0x69, .value = 1 },
        .{ .bank = 0, .reg = 0x7f, .value = 0x10 }, .{ .bank = 1, .reg = 0x28 },
        .{ .bank = 1, .reg = 0x7f, .value = 0 },    .{ .bank = 0, .reg = 3, .value = 2 },
        .{ .bank = 0, .reg = 0x7f, .value = 0x30 }, .{ .bank = 3, .reg = 1, .value = 0x17 },
        .{ .bank = 3, .reg = 0, .value = 0 },       .{ .bank = 3, .reg = 2, .value = 0x80 },
        .{ .bank = 3, .reg = 5, .value = 0 },       .{ .bank = 3, .reg = 0x7f, .value = 0 },
        .{ .bank = 0, .reg = 3, .value = 0x20 },
        // AK09916 CNTL3 reset write through slave4.
           .{ .bank = 0, .reg = 0x17 },
        .{ .bank = 0, .reg = 0x7f, .value = 0x30 }, .{ .bank = 3, .reg = 0x13, .value = 0x0c },
        .{ .bank = 3, .reg = 0x14, .value = 0x32 }, .{ .bank = 3, .reg = 0x16, .value = 1 },
        .{ .bank = 3, .reg = 0x15, .value = 0x80 }, .{ .bank = 3, .reg = 0x7f, .value = 0 },
        .{ .bank = 0, .reg = 0x17 },
        // WIA1 read, followed by WIA2 read.
                       .{ .bank = 0, .reg = 0x17 },
        .{ .bank = 0, .reg = 0x7f, .value = 0x30 }, .{ .bank = 3, .reg = 0x13, .value = 0x8c },
        .{ .bank = 3, .reg = 0x14, .value = 0 },    .{ .bank = 3, .reg = 0x15, .value = 0x80 },
        .{ .bank = 3, .reg = 0x7f, .value = 0 },    .{ .bank = 0, .reg = 0x17 },
        .{ .bank = 0, .reg = 0x7f, .value = 0x30 }, .{ .bank = 3, .reg = 0x17 },
        .{ .bank = 3, .reg = 0x7f, .value = 0 },    .{ .bank = 0, .reg = 0x17 },
        .{ .bank = 0, .reg = 0x7f, .value = 0x30 }, .{ .bank = 3, .reg = 0x13, .value = 0x8c },
        .{ .bank = 3, .reg = 0x14, .value = 1 },    .{ .bank = 3, .reg = 0x15, .value = 0x80 },
        .{ .bank = 3, .reg = 0x7f, .value = 0 },    .{ .bank = 0, .reg = 0x17 },
        .{ .bank = 0, .reg = 0x7f, .value = 0x30 }, .{ .bank = 3, .reg = 0x17 },
        .{ .bank = 3, .reg = 0x7f, .value = 0 },
        // CNTL2 power-down write.
           .{ .bank = 0, .reg = 0x17 },
        .{ .bank = 0, .reg = 0x7f, .value = 0x30 }, .{ .bank = 3, .reg = 0x13, .value = 0x0c },
        .{ .bank = 3, .reg = 0x14, .value = 0x31 }, .{ .bank = 3, .reg = 0x16, .value = 0 },
        .{ .bank = 3, .reg = 0x15, .value = 0x80 }, .{ .bank = 3, .reg = 0x7f, .value = 0 },
        .{ .bank = 0, .reg = 0x17 },
    });
    try std.testing.expectEqual(@as(u64, 201_000), bus.clock.total_sleep_time);
    // The fixture asserts PWR_MGMT_2=0x3f on every slave4 CTRL issue.
}

test "ICM Stream slave4 literal transfer trace clears stale DONE before write and read" {
    var bus = StreamTestBus.init();
    var dev = stream_fixture(21, true, &bus);
    try dev.init();
    bus.slave4_stale = true;
    bus.slave4_busy = 2;
    const before = bus.transferred;
    _ = try dev.slave4(0x31, 8);
    try expect_stream_trace(bus.transfers[before..bus.transferred], &.{
        .{ .bank = 0, .reg = 0x17 },                .{ .bank = 0, .reg = 0x7f, .value = 0x30 },
        .{ .bank = 3, .reg = 0x13, .value = 0x0c }, .{ .bank = 3, .reg = 0x14, .value = 0x31 },
        .{ .bank = 3, .reg = 0x16, .value = 8 },    .{ .bank = 3, .reg = 0x15, .value = 0x80 },
        .{ .bank = 3, .reg = 0x7f, .value = 0 },    .{ .bank = 0, .reg = 0x17 },
        .{ .bank = 0, .reg = 0x17 },                .{ .bank = 0, .reg = 0x17 },
    });
    try std.testing.expectEqual(@as(u64, 110), bus.transfers[before + 8].at - bus.transfers[before + 7].at);
    try std.testing.expectEqual(@as(u64, 110), bus.transfers[before + 9].at - bus.transfers[before + 8].at);
}

test "ICM Stream literal AK09916 selftest writes, polls and read-through-ST2 trace" {
    var bus = StreamTestBus.init();
    var dev = stream_fixture(21, true, &bus);
    try dev.init();
    std.mem.writeInt(i16, bus.mag_regs[0x15..0x17], -200, .little);
    const before = bus.transferred;
    const result = try dev.mag_self_test();
    try std.testing.expect(result.pass);
    try expect_stream_trace(bus.transfers[before .. before + 16], &.{
        .{ .bank = 0, .reg = 0x17 },                .{ .bank = 0, .reg = 0x7f, .value = 0x30 },
        .{ .bank = 3, .reg = 0x13, .value = 0x0c }, .{ .bank = 3, .reg = 0x14, .value = 0x31 },
        .{ .bank = 3, .reg = 0x16, .value = 0 },    .{ .bank = 3, .reg = 0x15, .value = 0x80 },
        .{ .bank = 3, .reg = 0x7f, .value = 0 },    .{ .bank = 0, .reg = 0x17 },
        .{ .bank = 0, .reg = 0x17 },                .{ .bank = 0, .reg = 0x7f, .value = 0x30 },
        .{ .bank = 3, .reg = 0x13, .value = 0x0c }, .{ .bank = 3, .reg = 0x14, .value = 0x31 },
        .{ .bank = 3, .reg = 0x16, .value = 0x10 }, .{ .bank = 3, .reg = 0x15, .value = 0x80 },
        .{ .bank = 3, .reg = 0x7f, .value = 0 },    .{ .bank = 0, .reg = 0x17 },
    });
    try std.testing.expectEqual(@as(u64, 110), bus.transfers[before + 8].at - bus.transfers[before + 7].at);
    // AK09916C §9.4.4 and §9.4.3.2: ST1, all six data bytes, then ST2.
    const targets = [_]u8{ 0x10, 0x11, 0x12, 0x13, 0x14, 0x15, 0x16, 0x18 };
    try std.testing.expectEqual(@as(usize, 96), bus.transferred - before);
    for (targets, 0..) |reg, i| {
        const start = before + 16 + i * 10;
        try expect_stream_trace(bus.transfers[start .. start + 10], &.{
            .{ .bank = 0, .reg = 0x17 },                .{ .bank = 0, .reg = 0x7f, .value = 0x30 },
            .{ .bank = 3, .reg = 0x13, .value = 0x8c }, .{ .bank = 3, .reg = 0x14, .value = reg },
            .{ .bank = 3, .reg = 0x15, .value = 0x80 }, .{ .bank = 3, .reg = 0x7f, .value = 0 },
            .{ .bank = 0, .reg = 0x17 },                .{ .bank = 0, .reg = 0x7f, .value = 0x30 },
            .{ .bank = 3, .reg = 0x17 },                .{ .bank = 3, .reg = 0x7f, .value = 0 },
        });
    }
}

test "ICM Stream mag selftest rejects X and Y immediately outside limits" {
    for (0..2) |axis| {
        for ([_]i16{ -201, 201 }) |count_value| {
            var bus = StreamTestBus.init();
            var dev = stream_fixture(21, true, &bus);
            try dev.init();
            std.mem.writeInt(i16, bus.mag_regs[0x15..0x17], -500, .little);
            std.mem.writeInt(i16, bus.mag_regs[0x11 + 2 * axis ..][0..2], count_value, .little);
            const result = try dev.mag_self_test();
            try std.testing.expect(!result.pass);
            try std.testing.expectEqual(@as(i32, count_value), result.counts[axis]);
            try std.testing.expectEqual(.idle, dev.phase);
        }
    }
}

test "ICM Stream selftest timeout waits for a poll beginning at or beyond 8.2 ms" {
    var bus = StreamTestBus.init();
    var dev = stream_fixture(21, true, &bus);
    try dev.init();
    bus.mag_selftest_not_ready = true;
    const before = bus.transferred;
    try std.testing.expectError(error.Timeout, dev.mag_self_test());
    // Second CNTL2 write's DONE read ends at the following fake-clock tick.
    const started = bus.transfers[before + 15].at + 10;
    var previous_poll: ?u64 = null;
    var last_poll: ?u64 = null;
    for (bus.transfers[before + 16 .. bus.transferred], before + 16..) |transfer, i| {
        if (transfer.bank == 3 and transfer.reg == 0x14 and transfer.write) {
            try std.testing.expectEqual(@as(u8, 0x10), transfer.value);
            previous_poll = last_poll;
            last_poll = bus.transfers[i - 3].at;
        }
    }
    try std.testing.expect(previous_poll.? - started < 8200);
    try std.testing.expect(last_poll.? - started >= 8200);
    try std.testing.expectEqual(.faulted, dev.phase);
}

test "ICM Stream loss-only progress precedes errors throughout overflow recovery" {
    inline for (.{ false, true }) |mag| {
        var baseline = StreamTestBus.init();
        var reference = try fixture_stream(mag, &baseline, 2);
        baseline.fill(4, mag);
        baseline.regs[0][0x1b] = 1;
        var out: [2]IMU.Frame = undefined;
        const start = baseline.transferred;
        const completed = try reference.service(&out);
        try std.testing.expect(completed.frames == 0 and completed.lost_since_last);
        const steps = baseline.transferred - start;
        // The initial status already proved overflow. Every later error,
        // including master status/count, prefix recount and reset, must
        // report that loss before returning the error on the following call.
        for (2..steps) |fail| {
            var bus = StreamTestBus.init();
            var dev = try fixture_stream(mag, &bus, 2);
            bus.fill(4, mag);
            bus.regs[0][0x1b] = 1;
            bus.fail_at = bus.transferred + fail;
            const result = try dev.service(&out);
            try std.testing.expect(result.frames == 0 and result.lost_since_last and result.lost_frames == null and result.more and !result.drained);
            const after = bus.transferred;
            try std.testing.expectError(error.BusError, dev.service(&out));
            try std.testing.expectEqual(after, bus.transferred);
            try std.testing.expect(!dev.pending_loss);
        }
    }
}

test "ICM Stream zero-frame FIFO transfer loss defers error without another bus access" {
    inline for (.{ false, true }) |mag| {
        var bus = StreamTestBus.init();
        var dev = try fixture_stream(mag, &bus, 2);
        dev.startup_remaining = 0;
        bus.fill(1, mag);
        bus.fail_at = bus.transferred + @as(usize, if (mag) 4 else 3);
        var out: [2]IMU.Frame = undefined;
        const result = try dev.service(&out);
        try std.testing.expect(result.frames == 0 and result.lost_since_last and result.more and !result.drained);
        const after = bus.transferred;
        try std.testing.expectError(error.BusError, dev.service(&out));
        try std.testing.expectEqual(after, bus.transferred);
    }
}

test "ICM Stream acknowledged wake precedes master-status or count errors even without drops" {
    inline for (.{ false, true }) |mag| {
        for ([_]bool{ false, true }) |duplicate| {
            const error_sites = [_]usize{ 2, 3 };
            for (error_sites[0..if (mag) @as(usize, 2) else 1]) |site| {
                var bus = StreamTestBus.init();
                var dev = stream_fixture(21, mag, &bus);
                try dev.init();
                _ = try dev.configure(.{ .rate_mhz = 112_500, .accel_range_g = 2, .gyro_range_dps = 250, .batch_frames = 2, .mag_rate_mhz = if (mag) 100_000 else null });
                try dev.configure_events(.{ .enabled = .{ .wake_up = true }, .wake_up_threshold_mg = 4 });
                try dev.start(.{ .stream = true });
                bus.clock.time += 1_000_000;
                dev.event_slot = duplicate;
                bus.regs[0][0x19] = 8;
                bus.fail_at = bus.transferred + site;
                var out: [2]IMU.Frame = undefined;
                const result = try dev.service(&out);
                try std.testing.expect(result.frames == 0 and !result.lost_since_last and result.more and !result.drained);
                try std.testing.expectEqual(@as(u16, @intFromBool(duplicate)), result.dropped_events);
                try std.testing.expect(dev.next_event() != null);
                const after = bus.transferred;
                try std.testing.expectError(error.BusError, dev.service(&out));
                try std.testing.expectEqual(after, bus.transferred);
            }
        }
    }
}

test "ICM Stream retained loss survives deinit init configure and start" {
    var bus = StreamTestBus.init();
    var dev = try fixture_stream(false, &bus, 2);
    var out: [2]IMU.Frame = undefined;
    // Retained accounting is owned by service, not lifecycle transitions.
    dev.pending_loss = true;
    dev.dropped_events = 2;
    dev.deinit();
    try dev.init();
    _ = try dev.configure(.{ .rate_mhz = 112_500, .accel_range_g = 2, .gyro_range_dps = 250, .batch_frames = 2 });
    try dev.start(.{ .stream = true });
    const retained = try dev.service(&out);
    try std.testing.expect(retained.lost_since_last and retained.lost_frames == null and retained.dropped_events == 2);
    const cleared = try dev.service(&out);
    try std.testing.expect(!cleared.lost_since_last and cleared.dropped_events == 0);
}

test "ICM Stream next fallible call receives a deferred error once without extra I/O" {
    const Call = enum { init, configure, configure_events, start, stop, service, read_frame, read_temperature, mag_self_test };
    inline for (.{ false, true }) |mag| for ([_]bool{ false, true }) |reprobe| for (std.enums.values(Call)) |call| {
        var bus = StreamTestBus.init();
        var dev = try fixture_stream(mag, &bus, 2);
        const config: IMU.Config = .{ .rate_mhz = 112_500, .accel_range_g = 2, .gyro_range_dps = 250, .batch_frames = 2, .mag_rate_mhz = if (mag) 100_000 else null };
        var out: [2]IMU.Frame = undefined;
        bus.fill(1, mag);
        dev.startup_remaining = 0;
        bus.fail_at = bus.transferred + @as(usize, if (mag) 4 else 3);
        const failed = try dev.service(&out);
        try std.testing.expect(failed.lost_since_last and failed.more);
        bus.fail_at = null;
        if (reprobe) dev.deinit();
        const after = bus.transferred;
        try std.testing.expectError(error.BusError, switch (call) {
            .init => dev.init(),
            .configure => if (dev.configure(config)) |_| {} else |err| err,
            .configure_events => dev.configure_events(.{ .enabled = .{} }),
            .start => dev.start(.{ .stream = true }),
            .stop => dev.stop(),
            .service => if (dev.service(&out)) |_| {} else |err| err,
            .read_frame => if (dev.read_frame()) |_| {} else |err| err,
            .read_temperature => if (dev.read_temperature()) |_| {} else |err| err,
            .mag_self_test => if (dev.mag_self_test()) |_| {} else |err| err,
        });
        try std.testing.expectEqual(after, bus.transferred);

        try dev.init();
        _ = try dev.configure(config);
        try dev.start(.{ .stream = true });
        try std.testing.expect(!(try dev.service(&out)).lost_since_last);
    };
}

test "ICM Stream previously acknowledged WOM survives earliest power-check error" {
    var bus = StreamTestBus.init();
    var dev = stream_fixture(21, false, &bus);
    try dev.init();
    _ = try dev.configure(.{ .rate_mhz = 112_500, .accel_range_g = 2, .gyro_range_dps = 250, .batch_frames = 0 });
    try dev.configure_events(.{ .enabled = .{ .wake_up = true }, .wake_up_threshold_mg = 4 });
    try dev.start(.{ .stream = false });
    bus.clock.time = dev.settle_until;
    bus.regs[0][0x19] = 8;
    try std.testing.expectError(error.NotReady, dev.read_frame());
    bus.fail_at = bus.transferred;
    var out: [1]IMU.Frame = undefined;
    try std.testing.expect(dev.next_event() != null);
    try std.testing.expectError(error.BusError, dev.service(&out));
}

test "ICM Stream invalid output latches nothing and leaves a known overflow to the next service" {
    inline for (.{ false, true }) |mag| {
        var bus = StreamTestBus.init();
        var dev = try fixture_stream(mag, &bus, 2);
        bus.fill(4, mag);
        bus.regs[0][0x1b] = 1;
        var empty: [0]IMU.Frame = .{};
        const before = bus.transferred;
        for (0..2) |_| try std.testing.expectError(error.InvalidConfig, dev.service(&empty));
        try std.testing.expectEqual(before, bus.transferred);
        var out: [2]IMU.Frame = undefined;
        const overflow = try dev.service(&out);
        try std.testing.expect(overflow.frames == 0 and overflow.lost_since_last and overflow.lost_frames == null);
        const recovered = try dev.service(&out);
        try std.testing.expect(recovered.frames == 0 and !recovered.lost_since_last and recovered.lost_frames.? == 0 and recovered.drained);
        // Reset opens a new epoch without consuming service-owned accounting.
        bus.clock.time = dev.startup_safe_until + 1;
        bus.fill(if (mag) 24 else 42, mag);
        const next_epoch = try dev.service(&out);
        try std.testing.expect(next_epoch.lost_since_last and next_epoch.lost_frames == null);
        dev.dropped_events = 1;
        try std.testing.expectError(error.InvalidConfig, dev.service(&empty));
        try dev.stop();
        try std.testing.expectEqual(.idle, dev.phase);
        try std.testing.expectEqual(1, (try dev.service(&empty)).dropped_events);
    }
}

test "ICM Stream read_frame queues WOM before every failing suffix and retains across init" {
    for (0..3) |suffix| {
        for ([_]bool{ false, true }) |restart| {
            var bus = StreamTestBus.init();
            var dev = stream_fixture(21, true, &bus);
            try dev.init();
            _ = try dev.configure(.{ .rate_mhz = 112_500, .accel_range_g = 2, .gyro_range_dps = 250, .batch_frames = 0, .mag_rate_mhz = 100_000 });
            try dev.configure_events(.{ .enabled = .{ .wake_up = true }, .wake_up_threshold_mg = 4 });
            try dev.start(.{ .stream = false });
            bus.clock.time = dev.settle_until;
            bus.regs[0][0x19] = 8;
            bus.regs[0][0x1a] = if (suffix == 0) 0 else 1;
            @memcpy(bus.regs[0][0x3b..0x44], &[_]u8{ 3, 9, 0, 8, 0, 7, 0, 0, 8 });
            bus.fail_at = bus.transferred + @as(usize, if (suffix == 2) 2 else 1);
            try std.testing.expectError(error.BusError, dev.read_frame());
            if (restart) {
                bus.fail_at = null;
                try dev.init();
            }
            try std.testing.expect(dev.next_event().?.wake_up.axes == null);
            try std.testing.expect(dev.next_event() == null);
        }
    }
}

test "ICM Stream read_frame WOM prefix survives unrelated temperature fault and reinit" {
    var bus = StreamTestBus.init();
    var dev = stream_fixture(21, false, &bus);
    try dev.init();
    _ = try dev.configure(.{ .rate_mhz = 112_500, .accel_range_g = 2, .gyro_range_dps = 250, .batch_frames = 0 });
    try dev.configure_events(.{ .enabled = .{ .wake_up = true }, .wake_up_threshold_mg = 4 });
    try dev.start(.{ .stream = false });
    bus.clock.time = dev.settle_until;
    bus.regs[0][0x19] = 8;
    try std.testing.expectError(error.NotReady, dev.read_frame());
    bus.fail_at = bus.transferred;
    try std.testing.expectError(error.BusError, dev.read_temperature());
    bus.fail_at = null;
    try dev.init();
    try std.testing.expect(dev.next_event() != null);
}

test "ICM Stream acknowledged AK status survives failing master read as retained gap" {
    var bus = StreamTestBus.init();
    var dev = stream_fixture(21, true, &bus);
    try dev.init();
    _ = try dev.configure(.{ .rate_mhz = 112_500, .accel_range_g = 2, .gyro_range_dps = 250, .batch_frames = 0, .mag_rate_mhz = 100_000 });
    try dev.start(.{ .stream = false });
    bus.clock.time = dev.settle_until;
    bus.regs[0][0x1a] = 1;
    @memcpy(bus.regs[0][0x3b..0x44], &[_]u8{ 3, 9, 0, 8, 0, 7, 0, 0, 8 });
    bus.fail_at = bus.transferred + 2;
    try std.testing.expectError(error.BusError, dev.read_frame());
    try std.testing.expect(dev.mag.held.?.overflow and dev.mag.held.?.gap);
    try std.testing.expectEqual([3]i32{ 9, 8, 7 }, dev.mag.held.?.counts);
    bus.fail_at = null;
    dev.deinit();
    try dev.init();
    _ = try dev.configure(.{ .rate_mhz = 112_500, .accel_range_g = 2, .gyro_range_dps = 250, .batch_frames = 0, .mag_rate_mhz = 100_000 });
    try dev.start(.{ .stream = false });
    bus.clock.time = dev.settle_until;
    var out: [1]IMU.Frame = undefined;
    const retained = try dev.service(&out);
    try std.testing.expect(retained.more and !retained.drained);
    bus.regs[0][0x1a] = 1;
    @memcpy(bus.regs[0][0x3b..0x44], &[_]u8{ 0, 10, 0, 11, 0, 12, 0, 0, 0 });
    const stale = try dev.read_frame();
    try std.testing.expect(!stale.flags.mag and !stale.flags.mag_new);
    bus.regs[0][0x1a] = 1;
    bus.regs[0][0x3b] = 1;
    const fresh = try dev.read_frame();
    try std.testing.expect(fresh.flags.mag and fresh.flags.mag_new and fresh.flags.mag_gap and !fresh.flags.mag_overflow);
    try std.testing.expectEqual([3]i32{ 10, 11, 12 }, fresh.mag);
}

test "ICM Stream reset status retains previously unreported overflow and deduplicates known loss" {
    var bus = StreamTestBus.init();
    var dev = stream_fixture(21, false, &bus);
    try dev.init();
    _ = try dev.configure(.{ .rate_mhz = 112_500, .accel_range_g = 2, .gyro_range_dps = 250, .batch_frames = 2 });
    bus.regs[0][0x1b] = 1;
    try dev.start(.{ .stream = true });
    var out: [2]IMU.Frame = undefined;
    const report = try dev.service(&out);
    try std.testing.expect(!report.lost_since_last and report.lost_frames.? == 0 and report.more);
    try std.testing.expect(!(try dev.service(&out)).lost_since_last);
    bus.clock.time += 1_000_000;
    dev.record_loss(.unknown);
    bus.regs[0][0x1b] = 1;
    try dev.reset_fifo(true, true);
    try std.testing.expect((try dev.service(&out)).lost_since_last);
    try std.testing.expect(!(try dev.service(&out)).lost_since_last);
}

test "ICM Stream slave4 master-status discard preserves slave0 NACK report" {
    var bus = StreamTestBus.init();
    var dev = stream_fixture(21, true, &bus);
    try dev.init();
    bus.regs[0][0x17] = 1;
    _ = try dev.slave4(0x31, 0);
    try std.testing.expect(dev.mag_nack_seen);
    try std.testing.expectError(error.Busy, dev.init());
    dev.deinit();
    try dev.init();
    var out: [1]IMU.Frame = undefined;
    const retained = try dev.service(&out);
    try std.testing.expect(retained.more and !retained.drained);
}

test "ICM Stream start slave4 NACK acknowledgement survives gap-false FIFO reset" {
    var bus = StreamTestBus.init();
    var dev = stream_fixture(21, true, &bus);
    try dev.init();
    _ = try dev.configure(.{ .rate_mhz = 112_500, .accel_range_g = 2, .gyro_range_dps = 250, .batch_frames = 2, .mag_rate_mhz = 100_000 });
    bus.regs[0][0x17] = 1;
    try dev.start(.{ .stream = true });
    try std.testing.expect(dev.retained_mag_gap and dev.mag.pending_gap);
    dev.startup_remaining = 0;
    bus.clock.time += 1_000_000;
    bus.fill(1, true);
    var out: [2]IMU.Frame = undefined;
    _ = try dev.service(&out);
    try std.testing.expect(out[0].flags.mag_new and out[0].flags.mag_gap);
    try std.testing.expect(!dev.retained_mag_gap);
}

test "ICM Stream fresh prefix cannot consume NACK gap before boundary or epoch reset" {
    var bus = StreamTestBus.init();
    var dev = try fixture_stream(true, &bus, 2);
    dev.startup_remaining = 0;
    var out: [2]IMU.Frame = undefined;
    bus.fill(1, true);
    _ = try dev.service(&out);
    bus.fill(3, true);
    bus.regs[0][0x17] = 1;
    const prefix = try dev.service(&out);
    try std.testing.expect(prefix.frames == 2 and !out[0].flags.mag_gap and !out[1].flags.mag_gap);
    try std.testing.expect(out[1].flags.mag_new and dev.retained_mag_gap and dev.mag_nack_after != null);
    try dev.reset_fifo(true, false);
    try std.testing.expect(dev.mag_nack_after == null and dev.mag.pending_gap and dev.retained_mag_gap);
    dev.startup_remaining = 0;
    bus.fill(1, true);
    _ = try dev.service(&out);
    try std.testing.expect(out[0].flags.mag_new and out[0].flags.mag_gap);
    try std.testing.expect(!dev.retained_mag_gap);
}

test "ICM Stream settling DRDY then count NACK reports progress without sample loss" {
    var bus = StreamTestBus.init();
    var dev = try fixture_stream(false, &bus, 2);
    bus.clock.time = dev.settle_until - 100;
    bus.regs[0][0x1a] = 1;
    bus.fail_at = bus.transferred + 2;
    var out: [2]IMU.Frame = undefined;
    const result = try dev.service(&out);
    try std.testing.expect(result.frames == 0 and result.more and !result.drained);
    try std.testing.expect(!result.lost_since_last and result.lost_frames.? == 0);
    const after = bus.transferred;
    try std.testing.expectError(error.BusError, dev.service(&out));
    try std.testing.expectEqual(after, bus.transferred);
}

test "ICM Stream known settling and eligible spans classify FIFO and post-status failures" {
    inline for (.{ false, true }) |mag| {
        for ([_]bool{ false, true }) |after_reset| {
            for ([_]bool{ false, true }) |eligible| {
                for ([_]bool{ false, true }) |status_error| {
                    var bus = StreamTestBus.init();
                    var dev = try fixture_stream(mag, &bus, 2);
                    if (after_reset) try dev.reset_fifo(true, false);
                    bus.clock.time += 1_000_000;
                    dev.startup_remaining = if (eligible) 1 else 3;
                    bus.fill(3, mag);
                    bus.regs[0][0x1a] = 1;
                    bus.fail_at = bus.transferred + @as(usize, if (mag) 4 else 3) + @intFromBool(status_error);
                    var out: [2]IMU.Frame = undefined;
                    const result = try dev.service(&out);
                    try std.testing.expect(result.more and !result.drained);
                    try std.testing.expectEqual(eligible, result.lost_since_last);
                    if (eligible) try std.testing.expect(result.lost_frames == null) else try std.testing.expectEqual(@as(?u32, 0), result.lost_frames);
                    try std.testing.expectEqual(@as(usize, if (status_error and eligible) 1 else 0), result.frames);
                    const after = bus.transferred;
                    try std.testing.expectError(error.BusError, dev.service(&out));
                    try std.testing.expectEqual(after, bus.transferred);
                }
            }
        }
    }
}

test "ICM Stream pre-count errors respect earliest deliverable epoch boundary" {
    inline for (.{ false, true }) |mag| {
        for ([_]bool{ false, true }) |eligible| {
            for (0..if (mag) @as(usize, 4) else 3) |site| {
                var bus = StreamTestBus.init();
                var dev = try fixture_stream(mag, &bus, 2);
                // One us after K periods, strictly before K+1: index zero may
                // arrive immediately when writes start on an already running ODR.
                bus.clock.time = if (eligible) dev.startup_safe_until + 1 else dev.startup_safe_until - 100;
                dev.data_ready_seen = true;
                bus.regs[0][0x1a] = 1;
                bus.fail_at = bus.transferred + site;
                var out: [2]IMU.Frame = undefined;
                const result = try dev.service(&out);
                try std.testing.expect(result.frames == 0 and result.more and !result.drained);
                try std.testing.expectEqual(eligible, result.lost_since_last);
                if (!eligible) try std.testing.expectEqual(@as(?u32, 0), result.lost_frames);
                const after = bus.transferred;
                try std.testing.expectError(error.BusError, dev.service(&out));
                try std.testing.expectEqual(after, bus.transferred);
            }
        }
    }
}

test "ICM Stream overflow and integrity before earliest eligible arrival report only progress" {
    inline for (.{ false, true }) |mag| {
        for ([_]bool{ false, true }) |integrity| {
            for ([_]bool{ false, true }) |recovery_error| {
                var bus = StreamTestBus.init();
                var dev = try fixture_stream(mag, &bus, 2);
                bus.clock.time = dev.startup_safe_until - 100;
                var out: [2]IMU.Frame = undefined;
                if (integrity) {
                    bus.count_bytes = 1;
                    _ = try dev.service(&out);
                } else bus.regs[0][0x1b] = 1;
                if (recovery_error) bus.fail_at = bus.transferred + @as(usize, if (mag) 4 else 3);
                const result = try dev.service(&out);
                try std.testing.expect(result.frames == 0 and !result.lost_since_last and result.lost_frames.? == 0 and result.more and !result.drained);
                if (recovery_error) {
                    try std.testing.expect(result.more and !result.drained);
                    const after = bus.transferred;
                    try std.testing.expectError(error.BusError, dev.service(&out));
                    try std.testing.expectEqual(after, bus.transferred);
                }
            }
        }
    }
}

test "ICM Stream eligible queued suffix and partial successor stay at risk behind settling bursts" {
    inline for (.{ false, true }) |mag| {
        for ([_]bool{ false, true }) |partial| {
            var bus = StreamTestBus.init();
            var dev = try fixture_stream(mag, &bus, 2);
            dev.startup_remaining = 2;
            bus.fill(if (partial) 2 else 3, mag);
            if (partial) bus.count_bytes += 1;
            bus.regs[0][0x1a] = 1;
            dev.max_read_bytes = dev.record();
            bus.fail_at = bus.transferred + @as(usize, if (mag) 6 else 5);
            var out: [2]IMU.Frame = undefined;
            const result = try dev.service(&out);
            try std.testing.expect(result.frames == 0 and result.lost_since_last and result.lost_frames == null and result.more);
            const after = bus.transferred;
            try std.testing.expectError(error.BusError, dev.service(&out));
            try std.testing.expectEqual(after, bus.transferred);
        }
    }
}

test "ICM Stream deliberate cleanup failures never manufacture stream loss after eligible delivery" {
    inline for (.{ false, true }) |mag| {
        for ([_]bool{ false, true }) |deinitialize| {
            var baseline = StreamTestBus.init();
            var good = try fixture_stream(mag, &baseline, 2);
            var out: [2]IMU.Frame = undefined;
            while (good.startup_remaining != 0) {
                baseline.fill(@intCast(@min(good.startup_remaining, 2)), mag);
                _ = try good.service(&out);
            }
            baseline.ready_each_read = true;
            baseline.fill(1, mag);
            baseline.regs[0][0x1a] = 1;
            try std.testing.expectEqual(@as(usize, 1), (try good.service(&out)).frames);
            const start = baseline.transferred;
            if (deinitialize) good.deinit() else try good.stop();
            const steps = baseline.transferred - start;
            for (0..steps) |fail| {
                var bus = StreamTestBus.init();
                var dev = try fixture_stream(mag, &bus, 2);
                while (dev.startup_remaining != 0) {
                    bus.fill(@intCast(@min(dev.startup_remaining, 2)), mag);
                    _ = try dev.service(&out);
                }
                bus.ready_each_read = true;
                bus.fill(1, mag);
                bus.regs[0][0x1a] = 1;
                try std.testing.expectEqual(@as(usize, 1), (try dev.service(&out)).frames);
                bus.fail_at = bus.transferred + fail;
                if (deinitialize) dev.deinit() else try std.testing.expectError(error.BusError, dev.stop());
                const result = try dev.service(&out);
                try std.testing.expect(!result.lost_since_last and result.lost_frames.? == 0);
                try std.testing.expect(result.more and !result.drained);
                try std.testing.expectEqual(if (deinitialize) @TypeOf(dev.phase).off else .faulted, dev.phase);
            }
        }
    }
}

const EntryMatrixCase = enum {
    stop_idle,
    deinit_off,
    service_idle,
    init_off,
    init_faulted,
    configure_idle,
    events_idle,
    start_sampling,
    start_streaming,
    stop_sampling,
    stop_streaming,
    deinit_idle,
    deinit_sampling,
    deinit_streaming,
    deinit_faulted,
    service_sampling,
    service_sampling_no_ready,
    service_settling,
    service_settling_no_ready,
    service_settled,
    service_overflow,
    service_drain,
    service_remainder,
    service_drain_expired,
    service_anchor_settling,
    service_anchor_eligible,
    service_startup_overflow,
    service_startup_remainder,
    read_frame_sampling,
    temperature_sampling,
    temperature_streaming,
    mag_selftest_idle,
};
fn prepare_entry_matrix(comptime mag: bool, bus: *StreamTestBus, which: EntryMatrixCase) !Stream(21, mag) {
    var dev = stream_fixture(21, mag, bus);
    if (which == .init_off or which == .deinit_off) return dev;
    if (which == .init_faulted) {
        dev.phase = .faulted;
        return dev;
    }
    try dev.init();
    if (which == .stop_idle or which == .service_idle or which == .configure_idle or which == .events_idle or which == .deinit_idle or which == .mag_selftest_idle) return dev;
    _ = try dev.configure(.{ .rate_mhz = 112_500, .accel_range_g = 2, .gyro_range_dps = 250, .batch_frames = 2, .mag_rate_mhz = if (mag) 100_000 else null });
    try dev.configure_events(.{ .enabled = .{ .wake_up = true }, .wake_up_threshold_mg = 4 });
    if (which == .start_sampling or which == .start_streaming) return dev;
    const sampling = which == .stop_sampling or which == .deinit_sampling or which == .service_sampling or which == .service_sampling_no_ready or which == .read_frame_sampling or which == .temperature_sampling;
    try dev.start(.{ .stream = !sampling });
    bus.clock.time += 1_000_000;
    if (which == .service_settling or which == .service_settling_no_ready or which == .service_anchor_settling or which == .service_startup_overflow or which == .service_startup_remainder) bus.clock.time = dev.startup_safe_until - 100;
    if (which == .service_settled or which == .service_overflow or which == .service_drain or which == .service_remainder or which == .temperature_streaming or which == .service_anchor_eligible) dev.startup_remaining = 0;
    if (which == .deinit_faulted) {
        dev.phase = .faulted;
        dev.applied = null;
    }
    bus.regs[0][0x19] = 8;
    bus.regs[0][0x1a] = 1;
    if (which == .service_remainder or which == .service_startup_remainder) {
        bus.count_bytes = 1;
        dev.previous_count = 1;
    }
    if (which == .service_settling or which == .service_settling_no_ready or which == .service_settled) bus.fill(if (which == .service_settled) 3 else 1, mag);
    if (which == .service_overflow or which == .service_startup_overflow) {
        bus.fill(4, mag);
        bus.regs[0][0x1b] = 1;
    }
    if (which == .service_drain or which == .service_drain_expired) {
        bus.ready_each_read = true;
        bus.fill(1, mag);
        var out: [2]IMU.Frame = undefined;
        _ = try dev.service(&out);
        bus.fill(5, mag);
        bus.regs[0][0x1b] = 1;
        _ = try dev.service(&out);
        bus.ready_each_read = false;
        bus.regs[0][0x19] = 8;
        bus.regs[0][0x1a] = 1;
    }
    if (which == .service_drain_expired) bus.clock.time += 100_000_000;
    if (which == .service_anchor_settling or which == .service_anchor_eligible) {
        bus.fill(1, mag);
        bus.burst_delay = 100_000_000;
    }
    if (which == .service_startup_overflow or which == .service_startup_remainder) bus.clock.time = dev.startup_safe_until - 1000;
    if (which == .service_sampling_no_ready or which == .service_settling_no_ready) bus.regs[0][0x1a] = 0;
    return dev;
}
fn run_entry_matrix(dev: anytype, which: EntryMatrixCase, out: []IMU.Frame) IMU.Error!?IMU.Serviced {
    switch (which) {
        .init_off, .init_faulted => try dev.init(),
        .configure_idle => {
            _ = try dev.configure(.{ .rate_mhz = 112_500, .accel_range_g = 2, .gyro_range_dps = 250, .batch_frames = 2 });
        },
        .events_idle => try dev.configure_events(.{ .enabled = .{ .wake_up = true }, .wake_up_threshold_mg = 4 }),
        .start_sampling => try dev.start(.{ .stream = false }),
        .start_streaming => try dev.start(.{ .stream = true }),
        .stop_idle, .stop_sampling, .stop_streaming => try dev.stop(),
        .deinit_off, .deinit_idle, .deinit_sampling, .deinit_streaming, .deinit_faulted => dev.deinit(),
        .service_idle, .service_sampling, .service_sampling_no_ready, .service_settling, .service_settling_no_ready, .service_settled, .service_overflow, .service_drain, .service_remainder, .service_drain_expired, .service_anchor_settling, .service_anchor_eligible, .service_startup_overflow, .service_startup_remainder => return try dev.service(out),
        .read_frame_sampling => {
            _ = try dev.read_frame();
        },
        .temperature_sampling, .temperature_streaming => {
            _ = try dev.read_temperature();
        },
        .mag_selftest_idle => {
            _ = try dev.mag_self_test();
        },
    }
    return null;
}

test "ICM Stream every transaction in each running public entry follows phase and loss tables" {
    inline for (.{ false, true }) |mag| {
        for (std.enums.values(EntryMatrixCase)) |which| {
            if (!mag and which == .mag_selftest_idle) continue;
            const deinitializing = which == .deinit_idle or which == .deinit_sampling or which == .deinit_streaming or which == .deinit_faulted;
            const cleanup = deinitializing or which == .stop_sampling or which == .stop_streaming;
            const unknown_bank = which == .init_faulted or which == .deinit_faulted;
            for (0..if (unknown_bank) @as(usize, 4) else 1) |initial_bank| {
                var baseline = StreamTestBus.init();
                var reference = try prepare_entry_matrix(mag, &baseline, which);
                if (unknown_bank) baseline.bank = @intCast(initial_bank);
                var out: [2]IMU.Frame = undefined;
                const begin = baseline.transferred;
                _ = try run_entry_matrix(&reference, which, &out);
                const steps = baseline.transferred - begin;
                for (0..if (cleanup) @as(usize, 2) else 1) |seed| {
                    for (0..steps) |failure| {
                        var bus = StreamTestBus.init();
                        var dev = try prepare_entry_matrix(mag, &bus, which);
                        if (unknown_bank) bus.bank = @intCast(initial_bank);
                        dev.pending_loss = seed != 0;
                        const before = bus.transferred;
                        bus.fail_at = before + failure;
                        var returned: ?IMU.Serviced = null;
                        const op_error: ?IMU.Error = blk: {
                            returned = run_entry_matrix(&dev, which, &out) catch |err| break :blk err;
                            break :blk null;
                        };
                        try std.testing.expectEqual(if (deinitializing) @TypeOf(dev.phase).off else .faulted, dev.phase);
                        const expect_loss = seed != 0 or ((which == .service_settled or which == .service_overflow or which == .service_remainder or which == .service_anchor_eligible) and failure >= 2);
                        const expect_event = switch (which) {
                            .service_sampling, .service_sampling_no_ready, .service_settling, .service_settling_no_ready, .service_settled, .service_overflow, .service_remainder, .service_anchor_settling, .service_anchor_eligible, .service_startup_overflow, .service_startup_remainder => failure >= 2,
                            .service_drain, .service_drain_expired => true,
                            .read_frame_sampling => failure >= 1,
                            .stop_sampling => failure >= 1,
                            .stop_streaming => failure >= 2,
                            .deinit_sampling, .deinit_streaming => true,
                            .deinit_faulted => initial_bank == 0 or failure != 0,
                            else => false,
                        };
                        const expect_partial = switch (which) {
                            .service_drain, .service_drain_expired => true,
                            .service_sampling, .service_sampling_no_ready, .service_settling, .service_settling_no_ready, .service_settled, .service_overflow, .service_remainder, .service_anchor_settling, .service_anchor_eligible, .service_startup_overflow, .service_startup_remainder => failure >= 2,
                            else => false,
                        };
                        try std.testing.expectEqual(expect_partial, returned != null);
                        const terminal: IMU.Error = if (deinitializing) error.NotInitialized else error.Faulted;
                        const after = bus.transferred;
                        if (returned) |result| {
                            try std.testing.expect(op_error == null);
                            try std.testing.expect(result.more and !result.drained);
                            try std.testing.expectEqual(expect_loss, result.lost_since_last);
                            try std.testing.expectEqual(if (expect_loss) @as(?u32, null) else 0, result.lost_frames);
                            try std.testing.expectError(error.BusError, dev.service(&out));
                            try std.testing.expectError(terminal, dev.service(&out));
                        } else {
                            if (deinitializing) try std.testing.expect(op_error == null) else try std.testing.expectEqual(@as(?IMU.Error, error.BusError), op_error);
                            // Literal successful-prefix obligations, independent of trace.
                            const retain_progress = switch (which) {
                                .read_frame_sampling => failure >= 1,
                                .stop_sampling => failure >= 1,
                                .stop_streaming => failure >= 2,
                                .deinit_sampling, .deinit_streaming => true,
                                .deinit_faulted => initial_bank == 0 or failure != 0,
                                else => false,
                            };
                            if (retain_progress or expect_loss) {
                                const report = try dev.service(&out);
                                try std.testing.expectEqual(expect_loss, report.lost_since_last);
                                try std.testing.expectEqual(if (expect_loss) @as(?u32, null) else 0, report.lost_frames);
                                try std.testing.expectEqual(retain_progress, report.more);
                                try std.testing.expectEqual(!retain_progress, report.drained);
                            }
                            try std.testing.expectError(terminal, dev.service(&out));
                        }
                        try std.testing.expectEqual(after, bus.transferred);
                        const event = dev.next_event();
                        try std.testing.expectEqual(expect_event, event != null);
                        if (event) |motion| try std.testing.expect(motion.wake_up.axes == null);
                        try std.testing.expect(dev.next_event() == null);
                    }
                }
            }
        }
    }
}

test "ICM Stream late power and temperature errors without acknowledged readiness invent no report" {
    inline for (.{ false, true }) |mag| {
        for ([_]bool{ false, true }) |temperature| {
            var bus = StreamTestBus.init();
            var dev = try fixture_stream(mag, &bus, 2);
            bus.clock.time += 1_000_000;
            try std.testing.expect(!dev.data_ready_seen);
            bus.fail_at = bus.transferred;
            var out: [2]IMU.Frame = undefined;
            if (temperature) try std.testing.expectError(error.BusError, dev.read_temperature()) else try std.testing.expectError(error.BusError, dev.service(&out));
            try std.testing.expect(!dev.pending_loss and !dev.retained_progress);
            const after = bus.transferred;
            try std.testing.expectError(error.Faulted, dev.service(&out));
            try std.testing.expectEqual(after, bus.transferred);
        }
    }
}

test "ICM Stream eligible known FIFO with DRDY clear records fault loss before phase changes" {
    inline for (.{ false, true }) |mag| {
        for ([_]bool{ false, true }) |known_fifo| {
            var bus = StreamTestBus.init();
            var dev = try fixture_stream(mag, &bus, 2);
            dev.startup_remaining = 0;
            bus.fill(1, mag);
            try std.testing.expect(!dev.data_ready_seen);
            bus.fail_at = bus.transferred + @as(usize, if (mag) 3 else 2) + @intFromBool(known_fifo);
            var out: [2]IMU.Frame = undefined;
            if (known_fifo) {
                const result = try dev.service(&out);
                try std.testing.expect(result.frames == 0 and result.lost_since_last and result.lost_frames == null and result.more and !result.drained);
                const after = bus.transferred;
                try std.testing.expectError(error.BusError, dev.service(&out));
                try std.testing.expectEqual(after, bus.transferred);
            } else {
                try std.testing.expectError(error.BusError, dev.service(&out));
                try std.testing.expect(!dev.pending_loss and !dev.retained_progress);
            }
            try std.testing.expectError(error.Faulted, dev.service(&out));
        }
    }
}

test "ICM Stream failed count retry invalidates only settling-only prior bound" {
    inline for (.{ false, true }) |mag| {
        for ([_]bool{ false, true }) |known_eligible| {
            var bus = StreamTestBus.init();
            var dev = try fixture_stream(mag, &bus, 2);
            dev.startup_remaining = if (known_eligible) 0 else 2;
            bus.fill(1, mag);
            bus.clock.time = dev.startup_safe_until - 1000;
            bus.regs[0][0x1a] = if (known_eligible) 0 else 1;
            bus.count_delay = 5000;
            bus.fail_at = bus.transferred + @as(usize, if (mag) 4 else 3);
            var out: [2]IMU.Frame = undefined;
            const result = try dev.service(&out);
            try std.testing.expect(result.frames == 0 and result.lost_since_last and result.lost_frames == null and result.more and !result.drained);
            try std.testing.expectEqual(@as(u32, 1), dev.clock_sync.rejected_pairs);
            const after = bus.transferred;
            try std.testing.expectError(error.BusError, dev.service(&out));
            try std.testing.expectEqual(after, bus.transferred);
        }
    }
}

test "ICM Stream consumed settling readiness cannot survive as loss evidence but new final status does" {
    inline for (.{ false, true }) |mag| {
        for ([_]bool{ false, true }) |new_ready| {
            var bus = StreamTestBus.init();
            var dev = try fixture_stream(mag, &bus, if (mag) 12 else 21);
            bus.clock.time = dev.startup_safe_until - 1000;
            bus.fill(@intCast(dev.startup_remaining), mag);
            bus.regs[0][0x1a] = 1;
            bus.ready_each_read = new_ready;
            var out: [21]IMU.Frame = undefined;
            const consumed = try dev.service(&out);
            try std.testing.expect(consumed.frames == 0 and !consumed.lost_since_last and dev.startup_remaining == 0);
            try std.testing.expectEqual(new_ready, dev.data_ready_seen);
            bus.fail_at = bus.transferred;
            try std.testing.expectError(error.BusError, dev.read_temperature());
            const after = bus.transferred;
            if (new_ready) {
                const retained = try dev.service(&out);
                try std.testing.expect(retained.more and !retained.drained and !retained.lost_since_last and retained.lost_frames.? == 0);
            }
            try std.testing.expectError(error.Faulted, dev.service(&out));
            try std.testing.expectEqual(after, bus.transferred);
        }
    }
}

test "ICM Stream fresh late post-count readiness invalidates only excluded-span bound" {
    inline for (.{ false, true }) |mag| {
        for ([_]bool{ false, true }) |fresh| {
            var bus = StreamTestBus.init();
            var dev = try fixture_stream(mag, &bus, 2);
            dev.startup_remaining = 2;
            bus.fill(1, mag);
            // Exercise the count/burst/status prefix while retaining its context
            // through a following operation fault, without service's exit defer.
            bus.regs[0][0x1a] = if (fresh) 1 else 0;
            var out: [2]IMU.Frame = undefined;
            var count: usize = 0;
            _ = try dev.service_fifo(&out, &count);
            try std.testing.expectEqual(@as(usize, 0), count);
            if (fresh) try std.testing.expect(dev.data_loss_risk == null) else try std.testing.expectEqual(@as(?bool, false), dev.data_loss_risk);
            bus.fail_at = bus.transferred;
            try std.testing.expectError(error.BusError, dev.read_temperature());
            try std.testing.expectEqual(fresh, dev.pending_loss);
            // A known eligible bound never becomes less conservative.
            dev.data_loss_risk = true;
            dev.phase = .streaming;
            bus.fail_at = null;
            bus.regs[0][0x1a] = 1;
            try dev.status();
            try std.testing.expectEqual(@as(?bool, true), dev.data_loss_risk);
        }
    }
}

fn expect_atomic_fifo_layout(comptime entry: EntryMatrixCase) !void {
    inline for (.{ false, true }) |mag| {
        var bus = StreamTestBus.init();
        var dev = try prepare_entry_matrix(mag, &bus, entry);
        bus.sample_layout = if (mag) 21 else 12;
        // Keep the repeated remainder stable until recovery starts, then
        // produce samples between every reset/source-register transaction.
        bus.sample_on_writes_only = entry == .service_remainder;
        var out: [2]IMU.Frame = undefined;
        _ = try run_entry_matrix(&dev, entry, &out);
        if (entry == .service_drain) {
            for (0..10) |_| {
                if (dev.overflow_drain == null) break;
                _ = try dev.service(&out);
            }
            try std.testing.expect(dev.overflow_drain == null);
        }
        try std.testing.expect(bus.sample_attempts > 0);
        try std.testing.expect(!bus.partial_layout);
        if (dev.phase == .streaming and entry != .service_drain and entry != .service_overflow) {
            try std.testing.expect(bus.regs[0][0x68] == 0);
            try std.testing.expect(bus.count_bytes % dev.record() == 0);
        }
    }
}

test "ICM FIFO layout is atomic at start" {
    try expect_atomic_fifo_layout(.start_streaming);
}
test "ICM FIFO layout is atomic entering overflow drain" {
    try expect_atomic_fifo_layout(.service_overflow);
}
test "ICM FIFO layout is atomic leaving overflow drain" {
    try expect_atomic_fifo_layout(.service_drain);
}
test "ICM FIFO layout is atomic during remainder recovery" {
    try expect_atomic_fifo_layout(.service_remainder);
}
test "ICM FIFO layout is atomic when a drain anchor expires" {
    try expect_atomic_fifo_layout(.service_drain_expired);
}
test "ICM FIFO layout is atomic when a burst anchor expires" {
    try expect_atomic_fifo_layout(.service_anchor_eligible);
}
test "ICM FIFO layout is atomic at stop" {
    try expect_atomic_fifo_layout(.stop_streaming);
}
test "ICM FIFO layout is atomic at deinit" {
    try expect_atomic_fifo_layout(.deinit_streaming);
}

test "ICM restart with magnetometer disabled replaces the retained FIFO layout under reset" {
    var bus = StreamTestBus.init();
    var dev = try fixture_stream(true, &bus, 2);
    bus.sample_layout = 21;
    try dev.stop();
    try std.testing.expect(!bus.partial_layout);
    bus.sample_layout = 12;
    _ = try dev.configure(.{ .rate_mhz = 112_500, .accel_range_g = 2, .gyro_range_dps = 250, .batch_frames = 2 });
    try dev.start(.{ .stream = true });
    bus.sample();
    try std.testing.expect(!bus.partial_layout);
    try std.testing.expectEqual(@as(u8, 0), bus.regs[0][0x66]);
    try std.testing.expect(bus.count_bytes > 0 and bus.count_bytes % 12 == 0);
    try dev.stop();
    bus.sample_layout = 21;
    _ = try dev.configure(.{ .rate_mhz = 112_500, .accel_range_g = 2, .gyro_range_dps = 250, .batch_frames = 2, .mag_rate_mhz = 100_000 });
    try dev.start(.{ .stream = true });
    bus.sample();
    try std.testing.expect(!bus.partial_layout);
    try std.testing.expect(bus.count_bytes > 0 and bus.count_bytes % 21 == 0);
}

test "ICM overflow drain publishes only its frozen prefix while complete records keep arriving" {
    inline for (.{ false, true }) |mag| {
        var bus = StreamTestBus.init();
        var dev = try fixture_stream(mag, &bus, 2);
        dev.startup_remaining = 0;
        var out: [2]IMU.Frame = undefined;
        bus.fill(1, mag);
        _ = try dev.service(&out);
        bus.fill(5, mag);
        bus.regs[0][0x1b] = 1;
        // New arrivals contain zeroes; the original prefix has accel X =
        // 0,10,20,30,40. Snapshot must preserve it as reads free tail space.
        bus.sample_layout = if (mag) 21 else 12;
        var original: usize = 0;
        for (0..20) |_| {
            const result = try dev.service(&out);
            for (out[0..result.frames]) |frame| {
                if (original < 5) try std.testing.expectEqual(@as(i32, @intCast(original * 10)), frame.accel[0]);
                original += 1;
            }
            if (dev.overflow_drain == null) break;
        }
        try std.testing.expect(original >= 5);
        try std.testing.expect(dev.overflow_drain == null);
        try std.testing.expect(bus.samples_written > 0);
        try std.testing.expect(!bus.partial_layout);
    }
}

test "polled accelerometer reports g at every range" {
    var clock = TestTime.init();
    const T = ICM_20948(.{});
    inline for (.{ .gs2, .gs4, .gs8, .gs16 }, .{ 16384, 8192, 4096, 2048 }) |range, sensitivity| {
        var bus = Test_I2C_Device.init(null, true);
        defer bus.deinit();
        var dev = try T.init(bus.i2c_device(), @fromBackingInt(0x69), clock.clock_device(), .{ .accel_range = range });
        const hi = sensitivity >> 8;
        bus.input_sequence = &.{&.{ hi, 0, 0, 0, 256 - hi, 0, 0, 0 }};
        const data = try dev.get_accel_data();
        try std.testing.expectApproxEqAbs(@as(f32, 1), data.x, 0.000001);
        try std.testing.expectEqual(@as(f32, 0), data.y);
        try std.testing.expectApproxEqAbs(@as(f32, -1), data.z, 0.000001);
    }
}

test "polled gyroscope uses datasheet sensitivities at every range" {
    var clock = TestTime.init();
    inline for (.{ .dps250, .dps500, .dps1000, .dps2000 }, .{ 131.0, 65.5, 32.8, 16.4 }) |range, sensitivity| {
        var bus = Test_I2C_Device.init(null, true);
        defer bus.deinit();
        var dev = try ICM_20948(.{}).init(bus.i2c_device(), @fromBackingInt(0x69), clock.clock_device(), .{ .gyro_range = range });
        bus.input_sequence = &.{&.{ 0x40, 0, 0, 0, 0x80, 0, 0, 0 }};
        const data = try dev.get_gyro_data();
        try std.testing.expectApproxEqAbs(@as(f32, 16384.0 / sensitivity), data.x, 0.0001);
        try std.testing.expectEqual(@as(f32, 0), data.y);
        try std.testing.expectApproxEqAbs(@as(f32, -32768.0 / sensitivity), data.z, 0.0002);
    }
}

test "polled sample mode keeps accelerometer and gyroscope continuous" {
    var clock = TestTime.init();
    var bus = Test_I2C_Device.init(null, true);
    defer bus.deinit();
    var dev = try ICM_20948(.{}).init(bus.i2c_device(), @fromBackingInt(0x69), clock.clock_device(), .{});
    bus.input_sequence = &.{&.{0x30}};
    try dev.set_sample_mode();
    try bus.expect_sent(&.{ &.{ 0x7f, 0 }, &.{5}, &.{ 5, 0x40 } });
}
