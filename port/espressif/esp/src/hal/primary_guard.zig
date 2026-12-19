//! Shared HAL ownership boundary; eliminated in single-core images.
const builtin = @import("builtin");

pub inline fn require_primary() void {
    if (@inComptime()) return;
    if (comptime builtin.is_test and builtin.target.os.tag != .freestanding) return;
    if (comptime @import("compatibility.zig").chip == .esp32_s31) {
        @import("system/esp32_s31.zig").require_primary_init();
    }
}
