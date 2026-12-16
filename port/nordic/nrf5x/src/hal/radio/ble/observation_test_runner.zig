const builtin = @import("builtin");

pub const ble_observation = .writes;

pub fn main() !void {
    for (builtin.test_functions) |test_case| try test_case.func();
}
