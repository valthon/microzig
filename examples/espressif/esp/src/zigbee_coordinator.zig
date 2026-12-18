const microzig = @import("microzig");
const example = @import("zigbee_node_example.zig");

pub const std_options = example.std_options;
pub const panic = example.panic;

comptime {
    _ = microzig.export_startup();
}

pub fn main() void {
    example.run(false);
}
