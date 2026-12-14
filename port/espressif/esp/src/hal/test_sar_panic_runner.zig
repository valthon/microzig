const builtin = @import("builtin");
const std = @import("std");

pub const panic = std.debug.FullPanic(check_panic);
var expected: ?[]const u8 = null;
var verify_cleanup: ?*const fn () bool = null;

pub fn expect_sar_panic(message: []const u8, verify: *const fn () bool) void {
    expected = message;
    verify_cleanup = verify;
}

fn check_panic(message: []const u8, _: ?usize) noreturn {
    const want = expected orelse std.process.exit(1);
    const verify = verify_cleanup orelse std.process.exit(1);
    expected = null;
    std.process.exit(if (std.mem.eql(u8, want, message) and verify()) 0 else 1);
}

pub fn main(init: std.process.Init.Minimal) void {
    var buffer: [4096]u8 = undefined;
    var fixed: std.heap.FixedBufferAllocator = .init(&buffer);
    var args = init.args.iterateAllocator(fixed.allocator()) catch std.process.exit(6);
    _ = args.skip();
    const suffix = args.next() orelse std.process.exit(5);
    for (builtin.test_functions) |test_fn| {
        if (!std.mem.endsWith(u8, test_fn.name, suffix)) continue;
        test_fn.func() catch |err| {
            std.debug.print("{s}: {s}\n", .{ test_fn.name, @errorName(err) });
            std.process.exit(4);
        };
        std.process.exit(if (expected == null) 0 else 2);
    }
    std.process.exit(5);
}
