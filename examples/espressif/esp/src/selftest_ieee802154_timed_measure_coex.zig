//! `selftest_ieee802154_timed_measure` in an image that shares the radio with
//! Wi-Fi or BLE. Each measurement is made with the other protocol not started,
//! started and idle, and active (`timed_pair.zig`).
const std = @import("std");
const bench = @import("ieee802154_bench.zig");
const image = @import("selftest_ieee802154_timed_measure.zig");
const pair = @import("timed_pair.zig");

pub const suite = "ieee802154_timed_measure" ++ pair.suffix;
pub const label = image.label;
pub const measure = image.measure;
pub const report_launch = image.report_launch;
// The Wi-Fi image leaves room for the guard's RAM text and the boot
// stack, and the H2 has no room for the lines at all. All result lines
// still go to the live logger before replay.
pub const report_len = (if (pair.is_h2) 0 else if (std.mem.eql(u8, pair.suffix, "_wifi")) 46 else 48) * 1024;

// No panic path may run from flash while the cache is off.
pub const panic = std.debug.no_panic;
pub const std_options = image.std_options;
pub const esp_ieee802154_portable = image.esp_ieee802154_portable;
pub const ieee802154_enhanced = image.ieee802154_enhanced;
pub const esp_ieee802154_launch_bench = image.esp_ieee802154_launch_bench;
pub const esp_ieee802154_launch_probe = image.esp_ieee802154_launch_probe;
pub const main = image.main;
pub const microzig_options = pair.microzig_options;
pub const cpu_clk_hz = pair.cpu_clk_hz;
pub const init = pair.init;
pub const prepare_radio = pair.prepare_radio;
pub const partner = pair.partner;
comptime {
    bench.export_startup();
}
