//! Shows on the ten NeoPixels of the Circuit Playground Express which side of the board is up, one color for
//! each. A tap makes them white for a moment, and a fall red, also when it ends with a hit.
//!
//! The accelerometer finds these events itself and raises its interrupt pin. Nothing else is read from it.
const microzig = @import("microzig");
const hal = microzig.hal;
const board = microzig.board;
const drivers = microzig.drivers;
const Color = hal.ws2812.Color;

pub const panic = microzig.panic;
pub const std_options = microzig.std_options(.{});
pub const microzig_options: microzig.Options = .{
    .interrupts = .{
        .DMAC = .{ .c = hal.dmac.interrupt },
        .EIC = .{ .c = hal.eic.interrupt },
    },
};
comptime {
    _ = microzig.export_startup();
}

const Pixels = hal.ws2812.Ws2812(.{ .sercom = 5, .data = board.neopixels, .led_count = 10 });

const scl_hz = 400_000;
const Bus = hal.i2c.Bus(.{
    .sercom = 1,
    .sda = board.accelerometer_sda,
    .scl = board.accelerometer_scl,
    .rate_hz = scl_hz,
});
/// Without a stream of samples it needs no memory for them.
const Accelerometer = drivers.sensor.LIS3DH.Stream(1);

// All of these must stay at their place, since the drivers keep pointers to them.
var bus: hal.drivers.I2C_Device(Bus) = .init(null);
var clock: hal.drivers.ClockDevice = .{};
var interrupt_pin: hal.drivers.Digital_IO = .{ .pin = board.accelerometer_interrupt };
var accelerometer: Accelerometer = undefined;

const off: Color = .{ .r = 0, .g = 0, .b = 0 };
const tapped: Color = .{ .r = 24, .g = 24, .b = 24 };
const falling: Color = .{ .r = 40, .g = 0, .b = 0 };

fn color_of(face: drivers.base.IMU.Face) Color {
    return switch (face) {
        .z_up => .{ .r = 0, .g = 10, .b = 0 },
        .z_down => .{ .r = 0, .g = 0, .b = 14 },
        .x_up => .{ .r = 8, .g = 6, .b = 0 },
        .x_down => .{ .r = 8, .g = 0, .b = 8 },
        .y_up => .{ .r = 0, .g = 7, .b = 8 },
        .y_down => .{ .r = 12, .g = 3, .b = 0 },
    };
}

/// Runs in the interrupt handler, so it only leaves a note.
fn on_interrupt(_: ?*anyopaque) void {
    accelerometer.interrupt();
}

pub fn main() !void {
    try Pixels.init();
    // A reset leaves the LEDs as they were, and a tilted board has no side up that would change them.
    try show(off);
    try Bus.init();

    accelerometer = .create(
        bus.i2c_device(),
        @fromBackingInt(0x19),
        clock.clock_device(),
        interrupt_pin.digital_io(),
        scl_hz,
        255,
    );
    try accelerometer.init();
    // Fast enough for a tap.
    _ = try accelerometer.configure(.{
        .rate_mhz = 400_000,
        .accel_range_g = 2,
        .gyro_range_dps = null,
        .batch_frames = 0,
    });
    try accelerometer.configure_events(.{
        .enabled = .{ .single_tap = true, .free_fall = true, .orientation = true },
        .tap_threshold_mg = 400,
        .tap_shock_ms = 20,
        // The board rings after a tap.
        .tap_quiet_ms = 150,
        .free_fall_threshold_mg = 450,
        .free_fall_ms = 20,
        .orientation_threshold_deg = 60,
    });
    // Before `start`, so that its first edge is not missed.
    try hal.eic.attach(board.accelerometer_interrupt, .rising, .init(on_interrupt, null));
    try accelerometer.start(.{ .stream = false });

    var face_color = off;
    var flash_ms: u32 = 0;
    var fell = false;
    var more = false;
    while (true) : (hal.time.sleep_ms(1)) {
        if (more or accelerometer.pending()) {
            // `more` also covers an event that came while the pin was still high from the one before.
            more = (try accelerometer.service(&.{})).more;
            while (accelerometer.next_event()) |event| switch (event) {
                .orientation => |orientation| {
                    face_color = color_of(orientation.face);
                    if (flash_ms == 0) try show(face_color);
                },
                // A fall ends with a hit, which is a tap too.
                .tap => if (!fell) {
                    try show(tapped);
                    flash_ms = 150;
                },
                .free_fall => {
                    try show(falling);
                    flash_ms = 500;
                    fell = true;
                },
                else => {},
            };
        }
        if (flash_ms > 0) {
            flash_ms -= 1;
            if (flash_ms == 0) {
                fell = false;
                try show(face_color);
            }
        }
    }
}

fn show(color: Color) !void {
    try Pixels.write(&@as([10]Color, @splat(color)));
}
