//! Ownership of the RSA engine. The clock and sleep code reads it too, so this file imports
//! neither the driver nor the clocks.
const Owner = @import("../engine_owner.zig").Owner;

pub var owner: Owner = .{};
