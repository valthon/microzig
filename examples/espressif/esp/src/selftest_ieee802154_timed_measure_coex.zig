//! `selftest_ieee802154_timed_measure` in an image that shares the radio with
//! Wi-Fi or BLE. Each measurement is made with the other protocol not started,
//! started and idle, and active (`timed_pair.zig`). Build in ReleaseSmall
//! for the ESP32-C6 DUT and run selftest_ieee802154_timed_peer on an nRF52840.
//! Set -Dtimed_pair_connected=true to add the connected load. For Wi-Fi,
//! supply -Dwifi_ssid, -Dwifi_password and -Dwifi_auth as needed for a 2.4 GHz
//! AP with DHCP, and -Dcoex_wifi_peer=IP:port for its UDP echo server.
//! For BLE, run selftest_coex_ble_peer on another XIAO ESP32-C6 with
//! -Dcoex_ble_echo=true and matching -Dcoex_run. Set -Dcoex_ble_peer to
//! select a public address, and -Dantenna for the board's antenna.
//! Capture the console from boot for the full report with the connected load.
const std = @import("std");
const bench = @import("ieee802154_bench.zig");
const image = @import("selftest_ieee802154_timed_measure.zig");
const pair = @import("timed_pair.zig");

pub const suite = "ieee802154_timed_measure" ++ pair.suffix;
pub const label = image.label;
pub const measure = image.measure;
pub const report_launch = image.report_launch;
// Keep the boot and fault stacks separate from replay storage. Wi-Fi
// gives up 2 KiB of replay and H2 prints live only. Every line goes out live.
pub const report_len = if (pair.is_h2) 0 else if (pair.connected) pair.connected_report_len else if (@import("pair_options").wifi) image.report_len - 2048 else image.report_len;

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
pub const connected_pair = pair.connected;
pub const partner_reply = pair.Connection.record_reply;
pub const ble_observation = pair.ble_observation;
comptime {
    bench.export_startup();
}
