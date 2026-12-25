//! Output and RNG rules of every build with a P-256 capability (test/ecp_output.c).
const std = @import("std");

extern fn microzig_test_ecp_output_rules() c_int;

test "P-256: an RNG error keeps its status and a failed call leaves the output unchanged" {
    try std.testing.expectEqual(0, microzig_test_ecp_output_rules());
}
