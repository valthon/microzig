//! Target selection for the portable RF lease. Only hardware operations
//! vary between the H2 host fixture and the generated target registers.
const h2 = @import("portable_h2_rf.zig");

pub const NoHardware = struct {};

pub fn Binding(comptime is_h2: bool, comptime H2_Hardware: type, comptime C6_Lease: type) type {
    return struct {
        pub const Lease = if (is_h2) h2.Lease else C6_Lease;
        pub const Hardware = if (is_h2) H2_Hardware else NoHardware;
    };
}
