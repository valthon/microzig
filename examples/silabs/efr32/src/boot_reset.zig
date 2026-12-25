const std = @import("std");

pub const Action = enum { request_reset, report_retention, record_lost };

pub fn decide(valid_record: bool, attempted: bool) Action {
    if (valid_record) return .report_retention;
    if (attempted) return .record_lost;
    return .request_reset;
}

test "start with no record or attempt" {
    try std.testing.expectEqual(.request_reset, decide(false, false));
}

test "report a valid record even if the attempt marker was lost" {
    try std.testing.expectEqual(.report_retention, decide(true, false));
}

test "a lost record after the requested reset fails without retrying" {
    try std.testing.expectEqual(.record_lost, decide(false, true));
}

test "the second start with both markers reports without resetting" {
    try std.testing.expectEqual(.report_retention, decide(true, true));
}
