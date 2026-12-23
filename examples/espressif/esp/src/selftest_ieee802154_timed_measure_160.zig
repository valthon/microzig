//! `selftest_ieee802154_timed_measure` at a CPU clock of 160 MHz.
const bench = @import("ieee802154_bench.zig");
const image = @import("selftest_ieee802154_timed_measure.zig");

pub const suite = "ieee802154_timed_measure_160";
pub const label = image.label;
pub const measure = image.measure;
pub const report_launch = image.report_launch;
pub const report_len = image.report_len;

pub const panic = image.panic;
pub const std_options = image.std_options;
pub const microzig_options = image.microzig_options;
pub const esp_ieee802154_portable = image.esp_ieee802154_portable;
pub const ieee802154_enhanced = image.ieee802154_enhanced;
pub const esp_ieee802154_launch_bench = image.esp_ieee802154_launch_bench;
pub const esp_ieee802154_launch_probe = image.esp_ieee802154_launch_probe;
pub const main = image.main;
comptime {
    bench.export_startup();
}

const clock_config: bench.hal.clocks.Config = .init_comptime(cpu_clk_hz);
pub const cpu_clk_hz = 160_000_000;

pub fn init() void {
    bench.hal.init_sequence(clock_config);
}
