const std = @import("std");
const tls = @import("c");

/// Models the least-aligned SHA context that OpenThread’s 32-bit heap can return.
pub const FourAlignedContext = extern struct {
    prefix: u32 align(8),
    context: tls.mbedtls_sha256_context,

    pub fn ptr(self: *FourAlignedContext) !*tls.mbedtls_sha256_context {
        try std.testing.expectEqual(4, @intFromPtr(&self.context) % 8);
        return &self.context;
    }
};
