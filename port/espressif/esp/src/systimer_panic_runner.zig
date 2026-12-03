//! Run the timeout case in its own process, like the Wi-Fi stop panic runner.
const builtin = @import("builtin");
const std = @import("std");

pub const panic = std.debug.FullPanic(check_systimer_panic);
pub var after_panic: ?*const fn () bool = null;

pub fn check_systimer_panic(message: []const u8, _: ?usize) noreturn {
    const verify = after_panic orelse std.process.exit(1);
    after_panic = null;
    if (!std.mem.eql(u8, message, "SYSTIMER unit1 snapshot timed out")) std.process.exit(1);
    std.process.exit(if (verify()) 0 else 1);
}

/// The test to run: the suffix given as the first argument, or the `State.read` case.
pub fn main(init: std.process.Init.Minimal) void {
    // Windows decodes its command line into a buffer.
    var buffer: [4096]u8 = undefined;
    var fixed: std.heap.FixedBufferAllocator = .init(&buffer);
    var args = init.args.iterateAllocator(fixed.allocator()) catch std.process.exit(6);
    _ = args.skip();
    const suffix = args.next() orelse "SYSTIMER first timeout panics";
    for (builtin.test_functions) |test_fn| {
        if (!std.mem.endsWith(u8, test_fn.name, suffix)) continue;
        test_fn.func() catch std.process.exit(4);
        std.process.exit(2);
    }
    std.process.exit(5);
}
