//!
//! The driver framework provides device-independent drivers for peripherals supported by MicroZig.
//!
const std = @import("std");
const config = @import("config");

/// Panics if `ok` is false, in any optimize mode, but only when asserts are
/// enabled: by the `asserts` option of MicroBuild's `add_firmware` (the same
/// flag as `microzig.assert`, which also checks in Debug and ReleaseSafe
/// without it), or with `-Dasserts=true` when building the drivers alone.
/// Otherwise it does nothing.
pub fn assert(ok: bool) void {
    if (!config.asserts) return;
    if (!ok) @panic("Assertion failed");
}

pub const display = struct {
    pub const sh1106 = @import("display/sh1106.zig");
    pub const ssd1306 = @import("display/ssd1306.zig");
    pub const st77xx = @import("display/st77xx.zig");
    pub const hd44780 = @import("display/hd44780.zig");
    pub const sharp_memory_lcd = @import("display/sharp_memory_lcd.zig");

    // Export generic drivers:
    pub const SH1106 = sh1106.SH1106;
    pub const SSD1306_I2C = ssd1306.SSD1306_I2C;
    pub const ST7735 = st77xx.ST7735;
    pub const ST7789 = st77xx.ST7789;
    pub const HD44780 = hd44780.HD44780;
    pub const SharpMemory_LCD = sharp_memory_lcd.SharpMemory_LCD;

    // Export color types:
    pub const colors = @import("display/colors.zig");
};

pub const audio = struct {
    pub const sample_queue = @import("audio/sample_queue.zig");
    pub const SampleQueue = sample_queue.SampleQueue;
};

pub const input = struct {
    pub const rotary_encoder = @import("input/rotary_encoder.zig");
    pub const keyboard_matrix = @import("input/keyboard_matrix.zig");
    pub const debounced_button = @import("input/debounced_button.zig");
    pub const touch_pad = @import("input/touch_pad.zig");

    // Export generic drivers:
    pub const Key = keyboard_matrix.Key;
    pub const KeyboardMatrix = keyboard_matrix.KeyboardMatrix;
    pub const DebouncedButton = debounced_button.DebouncedButton;
    pub const RotaryEncoder = rotary_encoder.RotaryEncoder;
    pub const TouchPad = touch_pad.TouchPad;

    pub const touch = struct {
        // const xpt2046 = @import("input/touch/xpt2046.zig");
    };
};

pub const ir = struct {
    pub const nec = @import("ir/nec.zig");
};

pub const led = struct {
    pub const ws2812 = @import("led/ws2812.zig");

    pub const Color = ws2812.Color;
    pub const WS2812 = ws2812.WS2812;
};

pub const sensor = struct {
    pub const BetaThermistor = @import("sensor/BetaThermistor.zig").BetaThermistor;
    pub const AS5600 = @import("sensor/AS5600.zig").AS5600;
    pub const LM75A = @import("sensor/LM75A.zig").LM75A;
    pub const HTS221 = @import("sensor/HTS221.zig").HTS221;
    pub const DS18B20 = @import("sensor/DS18B20.zig").DS18B20;
    pub const ICM_20948 = @import("sensor/ICM_20948.zig").ICM_20948;
    pub const LIS3DH = @import("sensor/LIS3DH.zig");
    pub const LSM6DS3TR_C = @import("sensor/LSM6DS3TR_C.zig").LSM6DS3TR_C;
    pub const MLX90640 = @import("sensor/MLX90640.zig").MLX90640;
    pub const MPU_6050 = @import("sensor/MPU_6050.zig").MPU_6050;
    pub const TLV493D = @import("sensor/TLV493D.zig").TLV493D;
    pub const TMP117 = @import("sensor/TMP117.zig").TMP117;
    pub const AHT30 = @import("sensor/AHT30.zig").AHT30;
};

pub const stepper = struct {
    const s = @import("stepper/stepper.zig");
    pub const A4988 = s.Stepper(s.A4988);
    pub const DRV8825 = s.Stepper(s.DRV8825);
    pub const ULN2003 = @import("stepper/ULN2003.zig").ULN2003;
};

pub const io_expander = struct {
    pub const pcf8574 = @import("io_expander/pcf8574.zig");
    pub const PCF8574 = pcf8574.PCF8574;

    pub const pca9685 = @import("io_expander/pca9685.zig");
    pub const PCA9685 = pca9685.PCA9685;
};

pub const wireless = struct {
    pub const cyw43 = @import("wireless/cyw43/cyw43.zig");
    pub const cyw43_bus = @import("wireless/cyw43/bus.zig");
    pub const cyw43_runner = @import("wireless/cyw43/runner.zig");
    pub const CYW43_SPI = cyw43_bus.CYW43_SPI;
    pub const CYW43_Bus = cyw43_bus.CYW43_Bus;
    pub const CYW43_Runner = cyw43_runner.CYW43_Runner;

    pub const Cyw43439 = @import("wireless/cyw43439.zig");

    pub const nrf24l01 = @import("wireless/nrf24l01.zig");
    pub const NRF24L01 = nrf24l01.NRF24L01;

    pub const sx126x = @import("wireless/sx126x.zig");
};

pub const time = struct {
    ///
    /// An absolute point in time since the startup of the device.
    ///
    /// NOTE: Using an enum to make it a distinct type, the underlying number is
    ///       time since boot in microseconds.
    ///
    pub const Absolute = enum(u64) {
        _,

        pub fn from_us(us: u64) Absolute {
            return @fromBackingInt(us);
        }

        pub fn to_us(abs: Absolute) u64 {
            return @backingInt(abs);
        }

        pub fn is_reached_by(deadline: Absolute, point: Absolute) bool {
            return deadline.to_us() <= point.to_us();
        }

        pub fn diff(future: Absolute, past: Absolute) Duration {
            return Duration.from_us(future.to_us() - past.to_us());
        }

        pub fn add_duration(abs: Absolute, dur: Duration) Absolute {
            return Absolute.from_us(abs.to_us() + dur.to_us());
        }
    };

    ///
    /// A duration with microsecond precision.
    ///
    /// NOTE: Using an `enum` type here prevents type confusion with other
    ///       related or unrelated integer-like types.
    ///
    pub const Duration = enum(u64) {
        _,

        pub fn from_us(us: u64) Duration {
            return @fromBackingInt(us);
        }

        pub fn from_ms(ms: u64) Duration {
            return from_us(1000 * ms);
        }

        pub fn to_us(duration: Duration) u64 {
            return @backingInt(duration);
        }

        pub fn less_than(self: Duration, other: Duration) bool {
            return self.to_us() < other.to_us();
        }

        pub fn minus(self: Duration, other: Duration) Duration {
            return from_us(self.to_us() - other.to_us());
        }

        pub fn plus(self: Duration, other: Duration) Duration {
            return from_us(self.to_us() + other.to_us());
        }
    };

    ///
    /// The deadline construct is a construct to create optional timeouts.
    ///
    /// NOTE: Deadlines use maximum possible `Absolute` time for
    ///       marking the deadline as "unreachable", as this would mean the device
    ///       would ever reach an uptime of over 500.000 years.
    ///
    pub const Deadline = struct {
        pub const no_deadline: Deadline = .init_absolute(null);

        const disabled_sentinel = Absolute.from_us(std.math.maxInt(u64));

        timeout: Absolute,

        /// Create a new deadline with an absolute end point.
        ///
        /// NOTE: `abs` must not point to the absolute maximum time stamp, as this is
        ///       used as a sentinel for "unset" deadlines.
        pub fn init_absolute(abs: ?Absolute) Deadline {
            if (abs) |a|
                std.debug.assert(a != disabled_sentinel);
            return .{ .timeout = abs orelse disabled_sentinel };
        }

        /// Create a new deadline with a certain duration from provided time.
        pub fn init_relative(since: Absolute, dur: ?Duration) Deadline {
            return init_absolute(if (dur) |d|
                make_timeout(since, d)
            else
                null);
        }

        /// Returns `true` if the deadline can be reached.
        pub fn can_be_reached(deadline: Deadline) bool {
            return (deadline.timeout != disabled_sentinel);
        }

        /// Returns `true` if the deadline is reached.
        pub fn is_reached_by(deadline: Deadline, now: Absolute) bool {
            return deadline.can_be_reached() and deadline.timeout.is_reached_by(now);
        }

        /// Checks if the deadline is reached and returns an error if so,
        pub fn check(deadline: Deadline, now: Absolute) error{Timeout}!void {
            if (deadline.is_reached_by(now))
                return error.Timeout;
        }
    };

    pub fn make_timeout(since: Absolute, timeout: Duration) Absolute {
        return @fromBackingInt(since.to_us() + timeout.to_us());
    }

    pub fn make_timeout_us(since: Absolute, timeout_us: u64) Absolute {
        return @fromBackingInt(since.to_us() + timeout_us);
    }
};

pub const net = struct {
    pub const frame_checksum = @import("net/frame_checksum.zig");
    pub const phy_c22 = @import("net/phy_c22.zig");
    pub const phy_ip101 = @import("net/phy_ip101.zig");
};

pub const storage = struct {
    pub const sd_card = @import("storage/sd_card.zig");
    pub const SD_Card = sd_card.SD_Card;
    pub const spi_nor = @import("storage/spi_nor.zig");
    pub const SPI_NOR = spi_nor.SPI_NOR;
};

pub const kv_store = @import("kv_store.zig");

pub const DateTime = @import("base/DateTime.zig");

pub const imu = struct {
    pub const MountCheck = @import("imu/mount_check.zig").MountCheck;
    pub const Mount = @import("imu/mount.zig").Mount;
    pub const Stillness = @import("imu/stillness.zig").Stillness;
    pub const TimeSync = @import("imu/time_sync.zig").TimeSync;
    pub const ChipClock = @import("imu/time_sync.zig").ChipClock;
};

pub const base = struct {
    pub const IMU = @import("base/IMU.zig");
    pub const DatagramDevice = @import("base/DatagramDevice.zig");
    pub const StreamDevice = @import("base/StreamDevice.zig");
    pub const Digital_IO = @import("base/Digital_IO.zig");
    pub const ClockDevice = @import("base/ClockDevice.zig");
    pub const BlockDevice = @import("base/BlockDevice.zig");
    pub const SD_Host = @import("base/SD_Host.zig");
    pub const BlockMemory = @import("base/BlockMemory.zig");
    pub const IEEE802154_Radio = @import("base/IEEE802154_Radio.zig");
    pub const I2C_Device = @import("base/I2C_Device.zig");
    pub const SMP_Crypto = @import("base/SMP_Crypto.zig");
    pub const HCI_Transport = @import("base/HCI_Transport.zig");
};

test {
    _ = base.IMU;
    _ = imu.Mount;
    _ = imu.TimeSync;
    _ = imu.Stillness;
    _ = imu.MountCheck;
    _ = display.sh1106;
    _ = display.ssd1306;
    _ = display.st77xx;
    _ = display.HD44780;
    _ = display.sharp_memory_lcd;

    _ = audio.sample_queue;

    _ = input.keyboard_matrix;
    _ = input.debounced_button;
    _ = input.rotary_encoder;
    _ = input.touch_pad;

    _ = ir.nec;

    _ = sensor.ICM_20948;
    _ = sensor.LIS3DH;
    _ = sensor.LM75A;
    _ = sensor.LSM6DS3TR_C;
    _ = sensor.MLX90640;
    _ = sensor.MPU_6050;
    _ = sensor.TLV493D;
    _ = sensor.TMP117;
    _ = sensor.AHT30;
    _ = sensor.AS5600;
    _ = sensor.BetaThermistor;

    _ = @import("stepper/common.zig");
    _ = stepper.A4988;
    _ = stepper.DRV8825;
    _ = stepper.ULN2003;

    _ = io_expander.pcf8574;
    _ = io_expander.pca9685;

    _ = time;
    _ = DateTime;
    _ = kv_store;
    _ = storage.sd_card;
    _ = storage.spi_nor;
    _ = net.frame_checksum;
    _ = net.phy_c22;

    _ = base.DatagramDevice;
    _ = base.StreamDevice;
    _ = base.Digital_IO;
    _ = base.BlockMemory;
    _ = base.ClockDevice;
    _ = base.IEEE802154_Radio;
    _ = base.I2C_Device;

    _ = wireless.nrf24l01;
    _ = wireless.sx126x;
    _ = @import("wireless/cyw43/sdpcm.zig");
    _ = @import("wireless/cyw43/wifi.zig");
    _ = @import("wireless/cyw43439/wifi.zig");

    _ = ieee802154.Sniffer;
    _ = ieee802154.frame;
    _ = ieee802154.ack;
    _ = ieee802154.ccm;
    _ = ieee802154.keys;

    _ = ble.host;
    _ = ble.smp;
}

pub const ieee802154 = struct {
    pub const Sniffer = @import("ieee802154/Sniffer.zig");
    pub const frame = @import("ieee802154/frame.zig");
    pub const ack = @import("ieee802154/ack.zig");
    pub const ccm = @import("ieee802154/ccm.zig");
    pub const keys = @import("ieee802154/keys.zig");
};

pub const ble = struct {
    pub const host = @import("ble/host.zig");
    pub const smp = @import("ble/smp.zig");
};
