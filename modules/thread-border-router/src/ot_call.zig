const std = @import("std");
const builtin = @import("builtin");

pub var test_before_call: ?*const fn () void = null;

var test_core_depth: usize = 0;

pub fn locked() void {
    if (builtin.is_test) test_core_depth += 1;
}

pub fn unlocked() void {
    if (builtin.is_test) test_core_depth -= 1;
}

pub fn call(comptime function: anytype, args: anytype) @typeInfo(@TypeOf(function)).@"fn".return_type.? {
    if (builtin.is_test) {
        std.debug.assert(test_core_depth == 0);
        if (test_before_call) |hook| hook();
    }
    return @call(.auto, function, args);
}
