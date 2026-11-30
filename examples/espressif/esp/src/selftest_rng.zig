const std = @import("std");
const microzig = @import("microzig");
const hal = microzig.hal;

pub const panic = microzig.panic;
pub const std_options = microzig.std_options(.{ .logFn = hal.usb_serial_jtag.logger.log, .log_level = .info });

comptime {
    _ = microzig.export_startup();
}

pub fn main() void {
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
    const pass = @as(u8, @intFromBool(samples)) + @intFromBool(fill);
    while (true) {
        std.log.info("SELFTEST rng samples: {s} changed={d}", .{ if (samples) "PASS" else "FAIL", changed });
        std.log.info("SELFTEST rng fill: {s}", .{if (fill) "PASS" else "FAIL"});
        std.log.info("SELFTEST rng DONE pass={d} fail={d}", .{ pass, 2 - pass });
        hal.time.sleep_ms(1000);
    }
}
