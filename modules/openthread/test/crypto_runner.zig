//! Zig exposes the test runner as the image root.
const runner = @import("standard_runner");

pub const main = runner.main;
pub const std_options = runner.std_options;
pub const openthread_crypto = @import("test_image").openthread_crypto;
