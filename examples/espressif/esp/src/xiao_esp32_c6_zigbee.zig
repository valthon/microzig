const microzig = @import("microzig");
const antenna = @import("antenna_options").antenna;
const example = @import("zigbee_node_example.zig");
const options = @import("zigbee_options");

pub const std_options = example.std_options;
pub const panic = example.panic;
pub const microzig_options = example.microzig_options;
pub const esp_ieee802154_portable = example.esp_ieee802154_portable;
pub const esp_ieee802154_fault_record = example.esp_ieee802154_fault_record;
pub const rng_sar_entropy = true;

comptime {
    _ = microzig.export_startup();
}

pub fn main() void {
    const rf_switch = microzig.board.antenna;
    rf_switch.apply(@field(rf_switch.Selection, @tagName(antenna)));
    example.run(@field(example.Kind, options.kind));
}
