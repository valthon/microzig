//! Host test root for the pure parts of the P4 HAL.
test {
    _ = @import("p4_revision.zig");
    _ = @import("uart/timing.zig");
    _ = @import("clocks/esp32_p4.zig");
    _ = @import("cache_p4.zig");
}
