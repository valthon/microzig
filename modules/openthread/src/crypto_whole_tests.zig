//! Whole-multiplication routes with both modes bound and `generator` false,
//! the CC310 binding, under the fail policy (test/ecp_routes.c).
const std = @import("std");
const provider = @import("provider.zig");
const fakes = @import("crypto_fakes.zig");

comptime {
    _ = @import("root.zig");
}

var diagnostics: provider.Diagnostics = .{};

pub const openthread_crypto: provider.Provider = .{
    .p256 = .{ .steps = fakes.steps, .multiply = fakes.multiply_without_generator },
    .diagnostics = &diagnostics,
    .fatal = fakes.fatal,
};

extern fn microzig_test_ecp_whole_routes() c_int;

test "P-256 routes: generator terms keep the steps, every other term is one whole call" {
    const before = provider.counts(.p256);
    try std.testing.expectEqual(0, microzig_test_ecp_whole_routes());
    // Three accepted faults, and the fail policy retried none.
    const after = provider.counts(.p256);
    try std.testing.expectEqual(before.faults + 3, after.faults);
    try std.testing.expectEqual(before.retries, after.retries);
}
