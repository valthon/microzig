//! Exercise the same logger entry points without the cycle hooks or loss ledger.
const instrumented = @import("selftest_usj_hold.zig");
const microzig = @import("microzig");

pub const panic = instrumented.panic;
pub const std_options = instrumented.std_options;
pub const microzig_options: microzig.Options = options: {
    var config = instrumented.microzig_options;
    config.hal.usb_serial_jtag_bench = null;
    break :options config;
};

pub const init = instrumented.init;
pub const main = instrumented.main;

comptime {
    _ = microzig.export_startup();
}
