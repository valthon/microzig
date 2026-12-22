const microzig = @import("microzig");
const hal = microzig.hal;

// The self-test reaches the files it shares with the examples through this one.
pub const accel = @import("accel.zig");
pub const light_steps = @import("light_steps.zig");
pub const pixels = @import("pixels.zig");
pub const speaker_output = @import("speaker_output.zig");
pub const stopwatch = @import("stopwatch.zig");
pub const stream_stats = @import("stream_stats.zig");
pub const tone_detector = @import("tone_detector.zig");
pub const tones = @import("tones.zig");
pub const touch_pads = @import("touch_pads.zig");
pub const touch_stats = @import("touch_stats.zig");

pub const adc_full_scale = 4096;

// The HAL retains the DMA loan if STOP times out.
var adc_result: i16 align(4) = undefined;

pub fn deadline(us: u64) microzig.drivers.time.Absolute {
    return microzig.drivers.time.make_timeout_us(hal.time.get_time_since_boot(), us);
}

/// The name of an error, or `ok`. Takes anyerror because it only names the errors
/// of unrelated operations.
pub fn result_name(result: anyerror!void) []const u8 {
    return if (result) |_| "ok" else |err| @errorName(err);
}

pub fn analog_count(input: hal.saadc.Input) !u32 {
    // nRF52840 PS v1.11 §6.23.3. Gain and reference cancel VDD, so
    // the conversion is proportional to the sensed fraction of the rail.
    const sample = try hal.saadc.sample(.{
        .positive = input,
        .gain = .Gain1_4,
        .reference = .VDD1_4,
    }, &adc_result, deadline(20_000));
    // A 12-bit single-ended converter clips the top endpoint to 4095.
    if (sample >= adc_full_scale - 1) return adc_full_scale;
    return @intCast(@max(0, sample));
}
