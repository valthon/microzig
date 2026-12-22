//! This test root deliberately receives no c module or ESP package imports.
test {
    _ = @import("zcl.zig");
    _ = @import("zcl/codec.zig");
    _ = @import("zcl/foundation.zig");
    _ = @import("zcl/clusters.zig");
    _ = @import("device.zig");
    _ = @import("application.zig");
    _ = @import("testing.zig");
    _ = @import("application_test.zig");
}
