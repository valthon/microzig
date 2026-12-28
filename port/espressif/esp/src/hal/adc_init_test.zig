//! How long `Adc1.init` masks interrupts, and what another task can do between its conversions.
const std = @import("std");
const host = @import("microzig");
const Adc1 = @import("adc/esp32_c6.zig").Adc1;
const testing = std.testing;

/// Attenuations, searches and steps of a binary search over 12 bits.
const calibration_conversions = 4 * 10 * 12;

const OtherTask = struct {
    var busy: usize = 0;
    var other_result: usize = 0;

    fn init() void {
        host.on_unmask = null;
        defer host.on_unmask = init;
        if (Adc1.init()) |_| {
            other_result += 1;
        } else |err| if (err == error.Busy) {
            busy += 1;
        } else {
            other_result += 1;
        }
    }
};

// One test, because self-calibration runs once per process.
test "self-calibration masks interrupts for one conversion at a time" {
    // A failed calibration leaves neither internal ground nor a claim behind.
    host.reset();
    host.stuck_after = 100;
    try testing.expectError(error.Timeout, Adc1.init());
    try testing.expect(!host.ground);

    // Another task that calls init meanwhile is refused and disturbs nothing.
    host.reset();
    host.on_unmask = OtherTask.init;
    const converter = try Adc1.init();
    host.on_unmask = null;
    try testing.expectEqual(host.ground_codes, converter.offset_codes);
    try testing.expectEqual(null, converter.calibration);
    try testing.expect(!host.ground);
    try testing.expectEqual(calibration_conversions, host.conversions);
    try testing.expect(OtherTask.busy >= calibration_conversions);
    try testing.expectEqual(1, host.most_conversions_per_mask);
    // Settling, the start pulse and the end of one conversion.
    try testing.expect(host.longest_mask_us <= 65);

    // A later init reads no internal ground, which `converter` would get too.
    host.reset();
    try testing.expectEqual(host.ground_codes, (try Adc1.init()).offset_codes);
    try testing.expectEqual(0, host.conversions);
    const sample = try converter.read(.gpio1, .{});
    try testing.expectEqual(host.pad_value, sample.raw);
}
