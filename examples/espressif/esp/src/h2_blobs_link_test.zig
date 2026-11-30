const std = @import("std");
const microzig = @import("microzig");
const radio = microzig.hal.radio;
const blobs = radio.blobs;

pub const panic = microzig.panic;
pub const std_options = microzig.std_options(.{ .logFn = microzig.hal.usb_serial_jtag.logger.log });
comptime {
    microzig.export_startup();
}

pub fn main() void {
    var phy: radio.PhyState = .{};
    var clocks: radio.ClockUsers = .{};
    clocks.update(.ieee802154, true);
    radio.apply_shared_clocks(clocks, phy.enable(.ieee802154));
    std.mem.doNotOptimizeAway(phy.track(0));
    std.mem.doNotOptimizeAway(blobs.get_phy_version_str());
    std.mem.doNotOptimizeAway(blobs.coex_version_get());
    std.mem.doNotOptimizeAway(&link_initializers);
}

// Retain the entry points in the linked image without initializing a radio.
fn link_initializers(adapter: *blobs.CoexAdapter) void {
    std.mem.doNotOptimizeAway(blobs.register_chipv7_phy(null, null, .full));
    blobs.phy_version_print();
    std.mem.doNotOptimizeAway(blobs.esp_coex_adapter_register(adapter));
    std.mem.doNotOptimizeAway(blobs.coex_pre_init());
    std.mem.doNotOptimizeAway(blobs.coex_init());
}
