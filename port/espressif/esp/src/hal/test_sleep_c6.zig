//! HAL entry points used by the C6 host tests.
pub const pmu = @import("pmu_c6.zig");
pub const clocks = @import("clocks/esp32_c6.zig");
pub const ClockSnapshot = @import("clocks/sleep_c6.zig").Saved;
pub const request_sleep = @import("sleep_c6.zig").test_request_sleep;
pub const ocode_init = @import("pmu_analog_c6.zig").ocode_init;
