//! Host test root for the pure parts of the P4 HAL.
test {
    _ = @import("p4_revision.zig");
    _ = @import("emac/ring.zig");
    _ = @import("emac/address.zig");
    _ = @import("emac/mdio.zig");
    _ = @import("emac/controller.zig");
    _ = @import("uart/timing.zig");
    _ = @import("clocks/esp32_p4.zig");
    _ = @import("cache_p4.zig");
}
