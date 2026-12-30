//! `selftest_ieee802154_timed_ack` in an image that shares the radio with Wi-Fi
//! or BLE (`timed_pair.zig`): the ACK step with the partner idle and active, and
//! the places where a park of the radio finds a frame's END. The image keeps the
//! first-fault record, whose copies are part of the driver's times.
const std = @import("std");
const bench = @import("ieee802154_bench.zig");
const image = @import("selftest_ieee802154_timed_ack.zig");
const pair = @import("timed_pair.zig");

pub const suite = "ieee802154_timed_ack" ++ pair.suffix;
pub const run_cases = image.run_cases;
pub const receive_frame = image.receive_frame;
/// The H2 has no RAM for the lines to print them again.
pub const report_len = if (pair.is_h2) 0 else image.report_len;

// No panic path may run from flash while the cache is off.
pub const panic = std.debug.no_panic;
pub const std_options = image.std_options;
pub const esp_ieee802154_portable = image.esp_ieee802154_portable;
pub const ieee802154_enhanced = image.ieee802154_enhanced;
pub const esp_ieee802154_launch_bench = image.esp_ieee802154_launch_bench;
pub const esp_ieee802154_ack_bench = image.esp_ieee802154_ack_bench;
pub const esp_ieee802154_fault_record = {};
pub const main = image.main;
pub const microzig_options = pair.microzig_options;
pub const cpu_clk_hz = pair.cpu_clk_hz;
pub const init = pair.init;
pub const prepare_radio = pair.prepare_radio;
pub const partner = pair.partner;
comptime {
    bench.export_startup();
}
