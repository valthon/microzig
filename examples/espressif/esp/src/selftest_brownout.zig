//! Brown-out detector setup on every ESP chip, without wiring. The levels tried
//! here lie well below a healthy 3.3 V supply, so the board must not restart.
const std = @import("std");
const microzig = @import("microzig");
const hal = microzig.hal;
const brownout = hal.brownout;
const Level = brownout.Level;
const console = if (hal.compatibility.chip == .esp32_p4) microzig.board.console else hal.usb_serial_jtag;

pub const panic = microzig.panic;
pub const std_options = microzig.std_options(.{ .logFn = console.logger.log, .log_level = .info });

comptime {
    _ = microzig.export_startup();
}

const levels: [3]Level = switch (hal.compatibility.chip) {
    .esp32_c3, .esp32_c6 => .{ .@"2.51V", .@"2.64V", .@"2.76V" },
    .esp32_h2 => .{ .@"2.57V", .@"2.62V", .@"2.67V" },
    .esp32_s31 => .{ .@"2.40V", .@"2.51V", .@"2.65V" },
    .esp32_p4 => .{ .@"2.60V", .@"2.52V", .@"2.42V" },
};

fn expect(comptime name: []const u8, expected: ?Level, passed: *u8) void {
    const actual = brownout.active_level() catch |err| {
        std.log.err("SELFTEST brownout {s}: FAIL {s}", .{ name, @errorName(err) });
        return;
    };
    // A P4 before v1.0 has one level only.
    const single = hal.compatibility.chip == .esp32_p4 and hal.efuse.revision().major == 0;
    const wanted = if (single and expected != null) levels[1] else expected;
    const ok = std.meta.eql(actual, wanted);
    passed.* += @intFromBool(ok);
    std.log.info("SELFTEST brownout {s}: {s} level={s}", .{ name, if (ok) "PASS" else "FAIL", if (actual) |level| @tagName(level) else "none" });
}

fn apply(mode: brownout.Mode) void {
    brownout.init(mode) catch |err| std.log.err("brownout.init failed: {s}", .{@errorName(err)});
}

pub fn main() void {
    while (true) {
        var passed: u8 = 0;
        expect("startup", .default, &passed);
        for (levels) |level| {
            apply(.{ .reset_below = level });
            expect("change", level, &passed);
        }
        apply(.off);
        expect("off", null, &passed);
        apply(.unchanged);
        expect("unchanged", null, &passed);
        apply(.default);
        expect("restore", .default, &passed);
        std.log.info("SELFTEST brownout DONE pass={d} fail={d}", .{ passed, 7 - passed });
        hal.time.sleep_ms(1000);
    }
}
