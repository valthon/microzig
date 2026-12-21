//! Target dependencies, separated so the session contract can run on the host.
pub const microzig = @import("microzig");
pub const c = @import("esp-wifi-driver");
pub const wifi = @import("wifi.zig");
const heap_record = @import("heap_record.zig");
/// Every ESP-NOW blob call returns its allocation failure as a Zig error.
pub const begin_reported = heap_record.begin_reported;
pub const end_reported = heap_record.end_reported;

pub fn lifecycle_busy() bool {
    return @import("../radio.zig").coex_enabled and @import("callback_context.zig").active();
}
