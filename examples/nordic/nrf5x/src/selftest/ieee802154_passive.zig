//! Passive IEEE 802.15.4 capture on channel 25 for the ESP bench, including
//! frames with a bad FCS. Same image as the self-test, started in capture mode.
const microzig = @import("microzig");
const selftest = @import("ieee802154.zig");

pub const ieee802154_passive_capture = true;
pub const panic = selftest.panic;
pub const init = selftest.init;
pub const microzig_options = selftest.microzig_options;
pub const std_options = selftest.std_options;
pub const selftest_report_bytes = selftest.selftest_report_bytes;
pub const main = selftest.main;

comptime {
    _ = microzig.export_startup();
}
