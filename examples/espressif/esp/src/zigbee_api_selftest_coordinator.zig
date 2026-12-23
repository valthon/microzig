const microzig = @import("microzig");
const board = @import("zigbee_api_selftest_board.zig");
pub const std_options = board.std_options;
pub const panic = board.panic;
pub const microzig_options = board.microzig_options;
pub const esp_ieee802154_portable = board.esp_ieee802154_portable;
pub const esp_ieee802154_fault_record = board.esp_ieee802154_fault_record;
pub const rng_sar_entropy = true;
comptime {
    _ = microzig.export_startup();
}
pub fn main() void {
    @import("zigbee_api_selftest.zig").run(false);
}
