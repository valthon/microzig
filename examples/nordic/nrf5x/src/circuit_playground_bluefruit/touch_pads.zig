//! The board's seven touch pads, measured with TIMER1, PPI channel 0 and GPIOTE
//! channel 1.
const microzig = @import("microzig");
const board = microzig.board;
const hal = microzig.hal;

pub const Sensor = hal.touch.Sensor(.{
    .timer = .timer1,
    .ppi = @fromBackingInt(0),
    .gpiote = @fromBackingInt(1),
});

pub const Pad = struct { name: []const u8, pin: hal.gpio.Pin };

/// Each has 1 MΩ to ground.
pub const pads = [_]Pad{
    .{ .name = "A1", .pin = board.a1 },
    .{ .name = "A2", .pin = board.a2 },
    .{ .name = "A3", .pin = board.a3 },
    .{ .name = "A4", .pin = board.a4 },
    .{ .name = "A5", .pin = board.a5 },
    .{ .name = "A6", .pin = board.a6 },
    .{ .name = "TX", .pin = board.uart_tx },
};

/// Measurements that make one reading, which averages mains pickup.
const measurements = 8;
/// In the ticks of one reading. A fingertip adds several times the press threshold on
/// this board, and a neighboring pad far less than the release threshold. The
/// `hardware_probe` example shows both.
pub const thresholds: microzig.drivers.input.touch_pad.Config = .{ .press_threshold = 1500, .release_threshold = 750 };

pub const Reading = struct { ticks: u32, saturated: bool };

/// Takes 9 ms at most, if the pad never discharges. An error concerns this pad only.
pub fn read(sensor: Sensor, pin: hal.gpio.Pin) !Reading {
    var sum: Reading = .{ .ticks = 0, .saturated = false };
    for (0..measurements) |_| {
        const one = try sensor.measure(pin, hal.touch.default_timeout);
        sum.ticks += one.ticks;
        sum.saturated = sum.saturated or one.saturated;
    }
    return sum;
}
