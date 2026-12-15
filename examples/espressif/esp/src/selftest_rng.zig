const std = @import("std");
const microzig = @import("microzig");
const hal = microzig.hal;

pub const microzig_options: microzig.Options = .{};
pub const rng_sar_entropy = true;
pub const panic = microzig.panic;
pub const std_options = microzig.std_options(.{ .logFn = hal.usb_serial_jtag.logger.log, .log_level = .info });

comptime {
    _ = microzig.export_startup();
}

pub fn main() void {
    const eui64 = hal.efuse.read_eui64();
    const first = hal.rng.random_u32();
    var changed: usize = 0;
    for (0..32) |_| {
        if (hal.rng.random_u32() != first) changed += 1;
    }
    // Require evidence for every byte over multiple independently initialized
    // fills. A random byte can legitimately equal the sentinel on any one fill.
    var first_fill: [9]u8 = undefined;
    var varied_bytes: [9]bool = @splat(false);
    var changed_bytes: [9]bool = @splat(false);
    var guards_intact = true;
    for (0..8) |trial| {
        const sentinel: u8 = @truncate(trial * 37);
        var buffer: [11]u8 = @splat(sentinel);
        hal.rng.read(buffer[1..10]);
        guards_intact = guards_intact and buffer[0] == sentinel and buffer[10] == sentinel;
        if (trial == 0) first_fill = buffer[1..10].*;
        for (buffer[1..10], 0..) |byte, i| {
            changed_bytes[i] = changed_bytes[i] or byte != sentinel;
            varied_bytes[i] = varied_bytes[i] or byte != first_fill[i];
        }
    }
    const samples = changed >= 24;
    const fill = guards_intact and
        std.mem.allEqual(bool, &changed_bytes, true) and std.mem.allEqual(bool, &varied_bytes, true);
    const off_before = hal.rng.random_u32_checked(hal.rng.sar_entropy_ready) == null;
    const enabled = hal.rng.sar_entropy(true);
    const adc_busy = enabled and if (hal.adc.Adc1.init()) |_| false else |err| err == error.Busy;
    // One microsecond past the 200 µs SAR settle: sleep_us truncates its
    // start to whole microseconds, so a 200 µs sleep can end up to 15
    // SYSTIMER ticks short of sar_entropy_ready.
    hal.time.sleep_us(201);
    const on = hal.rng.random_u32_checked(hal.rng.sar_entropy_ready) != null;
    _ = hal.rng.sar_entropy(false);
    const off_after = hal.rng.random_u32_checked(hal.rng.sar_entropy_ready) == null;
    const sar_ok = off_before and enabled and adc_busy and on and off_after;
    const pass = @as(u8, @intFromBool(samples)) + @intFromBool(fill) + @intFromBool(sar_ok);
    while (true) {
        std.log.info("SELFTEST rng samples: {s} changed={d}", .{ if (samples) "PASS" else "FAIL", changed });
        std.log.info("SELFTEST rng fill: {s}", .{if (fill) "PASS" else "FAIL"});
        std.log.info("EUI-64 {x}", .{eui64});
        std.log.info("SELFTEST rng SAR source: {s}", .{if (sar_ok) "PASS" else "FAIL"});
        std.log.info("SELFTEST rng DONE pass={d} fail={d}", .{ pass, 3 - pass });
        hal.time.sleep_ms(1000);
    }
}
