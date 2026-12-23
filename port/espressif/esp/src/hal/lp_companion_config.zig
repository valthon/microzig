const microzig = @import("microzig");
const abi = @import("lp_companion_abi.zig");
const root = if (@hasDecl(microzig, "test_companion_periods")) microzig else @import("root");

pub const enabled = @hasDecl(root, "lp_deep_companion") and root.lp_deep_companion;
pub const descriptor: abi.Descriptor = if (enabled) microzig.options.hal.lp_companion_descriptor orelse
    @compileError("ESP32-C6 LP companion requires a descriptor") else .{};

pub const hp_bench = enabled and !is_lp and @hasDecl(root, "lp_companion_bench_watchdog") and root.lp_companion_bench_watchdog;

pub const is_lp = @hasDecl(microzig, "options") and @hasField(@TypeOf(microzig.options.interrupts), "handler");

pub fn validate() void {
    comptime descriptor.validate();
    if (!is_lp and !microzig.options.hal.release_ext1_holds_at_startup)
        @compileError("ESP32-C6 LP companion requires startup EXT1 hold release");
}

/// Optional timing and reset injections used by the paired firmware self-tests.
pub inline fn bench(comptime name: []const u8, args: anytype) void {
    if (!@hasDecl(root, "lp_companion_bench")) return;
    const hooks = root.lp_companion_bench;
    if (@hasDecl(hooks, name)) @call(.auto, @field(hooks, name), args);
}

pub fn bench_has(comptime name: []const u8) bool {
    return @hasDecl(root, "lp_companion_bench") and @hasDecl(root.lp_companion_bench, name);
}
