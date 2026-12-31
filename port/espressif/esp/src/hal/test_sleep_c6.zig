//! HAL entry points used by the C6 host tests.
pub const pmu = @import("pmu_c6.zig");
pub const clocks = @import("clocks/esp32_c6.zig");
pub const ClockSnapshot = @import("clocks/sleep_c6.zig").Saved;
pub const request_sleep = @import("sleep_c6.zig").test_request_sleep;
pub const ocode_with_usb_off = @import("pmu_analog_c6.zig").ocode_with_usb_off;
pub const cleanup_plan = @import("sleep_c6.zig").test_cleanup_plan;
pub const sleep = @import("sleep_c6.zig");
pub const companion = @import("lp_companion_hp.zig");
pub const read_analog = @import("analog/esp32_c6.zig").read;
pub const Periods = @import("clocks/sleep_c6.zig").Periods;
pub const usb = @import("usb_serial_jtag.zig");
pub const set_radio_calibrating = @import("analog/esp32_c6.zig").set_radio_calibrating;
pub const CompanionMemory = @import("lp_companion_abi.zig").Layout;
pub const rsa_owner = &@import("rsa/owner.zig").owner;
