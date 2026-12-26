//! The longest energy scan of the portable IEEE 802.15.4 driver on air
//! (docs/design/esp-openthread.md, GAP-rxafter). Setup and peer are those of
//! `selftest_ieee802154_timed`: an nRF52840 with
//! `selftest_ieee802154_timed_peer`.
//!
//! Each scan takes over a minute. The peer sends one frame near the start of the
//! first, one near the end of the second and one after the third. The lines are
//! those of `selftest_ieee802154_timed_rxafter`.
const std = @import("std");
const bench = @import("ieee802154_bench.zig");
const image = @import("selftest_ieee802154_timed_rxafter.zig");
const timed = @import("selftest_ieee802154_timed.zig");
const launch = @import("timed_launch_verdict.zig");
const verdict = @import("timed_rxafter_verdict.zig");

pub const panic = image.panic;
pub const std_options = image.std_options;
pub const microzig_options = image.microzig_options;
pub const esp_ieee802154_portable = image.esp_ieee802154_portable;
pub const ieee802154_enhanced = image.ieee802154_enhanced;
pub const esp_ieee802154_launch_bench = image.esp_ieee802154_launch_bench;
pub const main = image.main;
comptime {
    bench.export_startup();
}

pub const suite = "ieee802154_timed_scan";
pub const report_len = 16 * 1024;
pub const receive_frame = image.receive_frame;

/// The longest scan that the driver accepts.
const duration_us = std.math.maxInt(u16) * std.time.us_per_ms;

pub fn run_cases(s: *timed.Session, _: launch.Limits) !void {
    const reference = try image.burst_reference(s) orelse return;
    // Its middle tells nothing that its end does not.
    for ([_]verdict.Burst{ .early, .late, .control }) |burst|
        try image.scan_case(s, burst, duration_us, reference, .{ .wanted = 1, .limit = 2 });
}
