const microzig = @import("microzig");
const core = @import("cc310/core.zig");
const Hardware = @import("cc310/registers.zig").Hardware;

pub const Options = core.Options;
pub const Error = core.Error;

pub fn Driver(comptime options: Options) type {
    var target_options = options;
    target_options.trng_mode = switch (microzig.options.hal.cc310_trng) {
        .off => .off,
        .harvest => .harvest,
        .collect => .collect,
    };
    return core.Driver(Hardware, target_options);
}

const Default = Driver(.{});
pub const p256 = Default.p256;
pub const hash = Default.hash;
pub const trng = Default.trng;
