//! The board's speaker: PWM0 drives the PAM8301 amplifier. The root file routes
//! the PWM0 interrupt to `interrupt`.
const microzig = @import("microzig");
const board = microzig.board;
const hal = microzig.hal;

pub const rate_hz = 16_000;
/// The interrupt refills this many samples and has 8 ms for it.
pub const buffer_frames = 128;

/// `queue_capacity` samples can wait, a power of two.
pub fn Speaker(comptime queue_capacity: u32) type {
    return struct {
        pub const Output = hal.pwm_audio.Output(.{
            .instance = .pwm0,
            .rate_hz = rate_hz,
            // Less noise from the amplifier than at the default carrier, and still inaudible.
            .min_carrier_hz = 32_000,
            .frames = buffer_frames,
            .queue_capacity = queue_capacity,
        });
        /// Holds the DMA buffers.
        pub var output: Output = undefined;
        var enable: hal.drivers.GPIO_Device = .{ .pin = board.speaker_enable };

        /// Mute the amplifier and take PWM0 and the audio pin.
        pub fn open() !void {
            // Set the level before the direction. The pull-up on the enable pin
            // has kept the amplifier on since reset.
            board.speaker_enable.put(0);
            board.speaker_enable.set_direction(.out);
            try output.init(.{
                .pin = board.speaker_audio,
                .mute = .{ .io = enable.digital_io(), .active = .low },
                .clock = hal.drivers.clock_device(),
            });
        }

        /// Start with silence. HFXO must run.
        pub fn start() !void {
            // C9 (0.1 µF) charges to mid-scale through R1 (47 kΩ) and the 10 kΩ
            // input of the amplifier, 5.7 ms. Unmute after seven of these.
            try output.start(.from_ms(40));
        }

        pub fn interrupt() callconv(.c) void {
            output.interrupt();
        }
    };
}
