//! Host implementation of the adapter's owner seam.
const c = @import("c");

pub const is_rcp = false;
/// A build option of a node. The tests run the adapter both ways.
pub var has_csl = true;

pub const adapter_from = microzig_radio_test_owner_from;
pub const frame_counter = microzig_radio_test_owner_frame_counter;
pub const store = microzig_radio_test_owner_store;

extern fn microzig_radio_test_owner_from(instance: *c.otInstance) *anyopaque;
extern fn microzig_radio_test_owner_store(instance: *c.otInstance) void;
extern fn microzig_radio_test_owner_frame_counter(instance: *c.otInstance) u32;
