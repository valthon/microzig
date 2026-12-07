//! Zig 0.17 requires a Zig ABI panic callback. This module uses ReleaseSmall
//! with frame pointers omitted so the adapters emit only the assembly jump,
//! including in a Debug application. The naked CPU entry then switches stacks.
const panic = @This();

pub const Api = struct {
    pub const call = panic.capture_panic;
    // The retained record has no message field. Safety panics take the same
    // stackless path without first formatting diagnostics on the caller stack.
    pub const sentinelMismatch = panic.panic_pair;
    pub const unwrapError = panic.panic_error;
    pub const outOfBounds = panic.panic_bounds;
    pub const startGreaterThanEnd = panic.panic_bounds;
    pub const inactiveUnionField = panic.panic_pair;
    pub const sliceCastLenRemainder = panic.panic_length;
    pub const reachedUnreachable = panic.safety_panic;
    pub const unwrapNull = panic.safety_panic;
    pub const castToNull = panic.safety_panic;
    pub const incorrectAlignment = panic.safety_panic;
    pub const invalidErrorCode = panic.safety_panic;
    pub const integerOutOfBounds = panic.safety_panic;
    pub const integerOverflow = panic.safety_panic;
    pub const shlOverflow = panic.safety_panic;
    pub const shrOverflow = panic.safety_panic;
    pub const divideByZero = panic.safety_panic;
    pub const exactDivisionRemainder = panic.safety_panic;
    pub const integerPartOutOfBounds = panic.safety_panic;
    pub const corruptSwitch = panic.safety_panic;
    pub const shiftRhsTooBig = panic.safety_panic;
    pub const invalidEnumValue = panic.safety_panic;
    pub const forLenMismatch = panic.safety_panic;
    pub const copyLenMismatch = panic.safety_panic;
    pub const memcpyAlias = panic.safety_panic;
    pub const noreturnReturned = panic.safety_panic;
    pub const loadUninstantiableType = panic.safety_panic;
    pub const unexpectedErrorCode = panic.panic_error;
};

noinline fn safety_panic() noreturn {
    handoff();
}

noinline fn panic_error(_: anyerror) noreturn {
    handoff();
}

noinline fn panic_bounds(_: usize, _: usize) noreturn {
    handoff();
}

noinline fn panic_length(_: usize) noreturn {
    handoff();
}

noinline fn panic_pair(_: anytype, _: anytype) noreturn {
    handoff();
}

noinline fn capture_panic(_: []const u8, _: ?usize) noreturn {
    handoff();
}

inline fn handoff() noreturn {
    @setRuntimeSafety(false);
    asm volatile ("j lp_companion_panic_entry" ::: .{ .memory = true });
    unreachable;
}
