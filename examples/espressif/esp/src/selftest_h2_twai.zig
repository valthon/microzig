const std = @import("std");
const microzig = @import("microzig");
const hal = microzig.hal;
const twai = hal.twai;
const selftest = @import("h2_bus_selftest.zig");
const time = microzig.drivers.time;

pub const panic = microzig.panic;
pub const std_options = microzig.std_options(.{ .logFn = hal.usb_serial_jtag.logger.log, .log_level = .info });
comptime {
    microzig.export_startup();
}

fn deadline() time.Deadline {
    return .init_relative(hal.time.get_time_since_boot(), .from_ms(20));
}

fn check(comptime rate: twai.Bitrate, frame: twai.Frame, timing: *?selftest.Timing) !void {
    const pad = selftest.pads[0];
    defer pad.apply(.{});
    // ESP-IDF v6.1.1 esp_hal_twai/esp32h2/include/hal/twai_ll.h:
    // TWAI clock uses XTAL. Self reception uses the external TX/RX signals,
    // routed here to the same GPIO pad.
    var controller: twai.Controller = .init(.{
        .timing = .init(hal.clocks.xtal_clk_freq, rate),
        .mode = .self_test,
        .tx = pad,
        .rx = pad,
    });
    defer controller.deinit();
    // Eleven recessive bits synchronize the controller before transmitting.
    hal.time.sleep_us(100);
    selftest.Capture.start(pad);
    defer selftest.Capture.stop();
    try controller.transmit(frame, true, deadline());
    const got = try controller.receive(deadline());
    if (!std.meta.eql(frame, got)) return error.FrameMismatch;
    // H2 TRM v1.2 §34.2.4 and §34.4.4: dominant SOF followed by
    // the identifier MSB first. Each fixture ID starts with binary 10,
    // so the first two captured pulses each span exactly one bit.
    const captured = try selftest.Capture.read();
    if (captured.len < 2 or captured.pulses[0].level != 0 or captured.pulses[1].level != 1)
        return error.MissingFrameStart;
    const bit_ticks = 1_000_000 * selftest.Capture.ticks_per_us / @backingInt(rate);
    for (captured.pulses[0..2], [_][]const u8{ "dominant_sof", "recessive_id_bit" }) |pulse, measurement| {
        try (selftest.Timing{
            .measurement = measurement,
            .measured = pulse.ticks,
            .expected = bit_ticks,
            .unit = .rmt_ticks,
            .tolerance_pct = 5,
        }).expect(timing);
    }
}

pub fn main() void {
    selftest.report("twai", &.{
        selftest.run_timed("standard_125k", check, .{ twai.Bitrate.kbps125, twai.Frame{ .id = .{ .standard = 0x523 }, .dlc = 2, .data = .{ 0x55, 0xaa, 0, 0, 0, 0, 0, 0 } } }),
        selftest.run_timed("extended_500k", check, .{ twai.Bitrate.kbps500, twai.Frame{ .id = .{ .extended = 0x11234567 }, .dlc = 8, .data = .{ 1, 2, 3, 4, 5, 6, 7, 8 } } }),
        selftest.run_timed("remote_500k", check, .{ twai.Bitrate.kbps500, twai.Frame{ .id = .{ .standard = 0x592 }, .dlc = 4, .rtr = true } }),
    });
}
