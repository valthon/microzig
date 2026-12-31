const provider = @import("provider.zig");
const fakes = @import("crypto_fakes.zig");

var diagnostics: provider.Diagnostics = .{};

pub const openthread_crypto: provider.Provider = .{
    .Sha256 = fakes.Sha256,
    .p256 = .{ .multiply = fakes.multiply, .steps = fakes.steps },
    .fault_policy = .{ .sha256 = .retry_software, .p256 = .retry_software },
    .diagnostics = &diagnostics,
    .fatal = fakes.fatal,
};

test {
    _ = @import("c").OT_ERROR_NONE;
    _ = @import("crypto_test.zig");
    _ = @import("ecp_checks.zig");
    _ = @import("ecp_output_test.zig");
    _ = @import("package_test.zig");
    _ = @import("network_test.zig");
    _ = @import("settings_test.zig");
}
