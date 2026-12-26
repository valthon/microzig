//! The part of the IEEE 802.15.4 self-test that needs no radio: what the boards
//! say to each other, the trials, and the judgement. Both images and the host
//! tests use it.
pub const protocol = @import("protocol.zig");
pub const cases = @import("cases.zig");
pub const judge = @import("judge.zig");

test {
    _ = protocol;
    _ = cases;
    _ = judge;
}
