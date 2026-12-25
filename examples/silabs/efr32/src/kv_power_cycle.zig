const std = @import("std");

pub const Result = enum {
    pending,
    pass,
    fail,

    pub fn line(self: Result) []const u8 {
        return switch (self) {
            .pending => "kv_power_cycle: PENDING",
            .pass => "kv_power_cycle: PASS",
            .fail => "kv_power_cycle: FAIL",
        };
    }

    pub fn led_passes(self: Result, reset_passed: bool) bool {
        return reset_passed and self != .fail;
    }
};

pub fn token(image_crc: u32) [16]u8 {
    const tag: u32 = 0x5057_5243;
    var bytes: [16]u8 = undefined;
    for ([_]u32{ tag, image_crc, ~image_crc, ~tag }, 0..) |word, index|
        std.mem.writeInt(u32, bytes[4 * index ..][0..4], word, .little);
    return bytes;
}

pub const Boot = enum { continue_workload, restart, verify };

pub fn consume(scratch: anytype, journal: @TypeOf(scratch), image_crc: u32, cold: bool, detached: bool, result: *Result) @TypeOf(scratch).Error!Boot {
    const expected = token(image_crc);
    var observed: @TypeOf(expected) = undefined;
    try scratch.read(0, &observed);
    if (std.mem.allEqual(u8, &observed, 0xff)) return .continue_workload;

    const verify = cold and detached and std.mem.eql(u8, &observed, &expected);
    // Keep the token until the old verdict is gone, even on the verify
    // path: a reset after consumption must start with an empty journal.
    result.* = .fail;
    try journal.erase(0);
    try scratch.erase(0);
    if (!verify) result.* = .pending;
    return if (verify) .verify else .restart;
}

const Model = struct {
    const Error = error{ Reset, EraseFailed };
    const Page = enum { journal, token };

    bytes: *[16]u8,
    page: Page,
    cut: Cut = .none,

    const Cut = enum { none, read, journal_partial, journal_erased, token_partial, token_erased, token_refused };

    fn read(self: Model, offset: u32, dest: []u8) Error!void {
        std.debug.assert(offset == 0 and self.page == .token);
        @memcpy(dest, self.bytes);
        if (self.cut == .read) return error.Reset;
    }

    fn erase(self: Model, offset: u32) Error!void {
        std.debug.assert(offset == 0);
        if (self.page == .token and self.cut == .token_refused) return error.EraseFailed;
        if ((self.page == .journal and self.cut == .journal_partial) or
            (self.page == .token and self.cut == .token_partial))
        {
            self.bytes[15] = 0xff;
            return error.Reset;
        }
        @memset(self.bytes, 0xff);
        if ((self.page == .journal and self.cut == .journal_erased) or
            (self.page == .token and self.cut == .token_erased)) return error.Reset;
    }
};

test "KV token boot can reset at every step without replaying a verdict or verifying twice" {
    const erased: [16]u8 = @splat(0xff);
    for ([_]bool{ false, true }) |qualified| {
        for ([_]Model.Cut{ .read, .journal_partial, .journal_erased, .token_partial, .token_erased, .none }) |cut| {
            var token_bytes = token(42);
            var journal_bytes: [16]u8 = @splat(0x55);
            const scratch: Model = .{ .bytes = &token_bytes, .page = .token };
            const journal: Model = .{ .bytes = &journal_bytes, .page = .journal };

            var result: Result = .pending;
            if (cut == .none) {
                try std.testing.expectEqual(if (qualified) Boot.verify else Boot.restart, try consume(scratch, journal, 42, qualified, true, &result));
                try std.testing.expectEqual(if (qualified) Result.fail else Result.pending, result);
                try std.testing.expectEqual(erased, token_bytes);
                result = .pending;
                try std.testing.expectEqual(Boot.continue_workload, try consume(scratch, journal, 42, true, true, &result));
            } else {
                var cut_scratch = scratch;
                cut_scratch.cut = cut;
                var cut_journal = journal;
                cut_journal.cut = cut;
                try std.testing.expectError(error.Reset, consume(cut_scratch, cut_journal, 42, qualified, true, &result));
            }

            // Reboot after each boundary.
            // A software reset can replay the old verdict if it sees no token.
            result = .pending;
            const remaining = !std.mem.eql(u8, &token_bytes, &erased);
            try std.testing.expectEqual(if (remaining) Boot.restart else Boot.continue_workload, try consume(scratch, journal, 42, false, true, &result));
            try std.testing.expectEqual(erased, journal_bytes);
            try std.testing.expectEqual(erased, token_bytes);
            try std.testing.expectEqual(Result.pending, result);
            try std.testing.expectEqual(Boot.continue_workload, try consume(scratch, journal, 42, true, true, &result));
        }
    }
}

test "KV restarts on an attached, stale or partial token" {
    var token_bytes: [16]u8 = undefined;
    var journal_bytes: [16]u8 = @splat(0x55);
    const scratch: Model = .{ .bytes = &token_bytes, .page = .token };
    const journal: Model = .{ .bytes = &journal_bytes, .page = .journal };
    var result: Result = .pending;
    token_bytes = token(42);
    try std.testing.expectEqual(Boot.restart, try consume(scratch, journal, 42, true, false, &result));
    token_bytes = token(42);
    try std.testing.expectEqual(Boot.restart, try consume(scratch, journal, 43, true, true, &result));
    token_bytes = token(42);
    token_bytes[15] = 0xff;
    try std.testing.expectEqual(Boot.restart, try consume(scratch, journal, 42, true, true, &result));
    try std.testing.expectEqual(Result.pending, result);
}

test "KV reports FAIL on every boot that cannot erase the token" {
    var token_bytes = token(42);
    var journal_bytes: [16]u8 = @splat(0x55);
    const scratch: Model = .{ .bytes = &token_bytes, .page = .token, .cut = .token_refused };
    const journal: Model = .{ .bytes = &journal_bytes, .page = .journal };
    for ([_]bool{ true, false, true }) |cold| {
        var result: Result = .pending;
        try std.testing.expectError(error.EraseFailed, consume(scratch, journal, 42, cold, true, &result));
        try std.testing.expectEqual(Result.fail, result);
        try std.testing.expectEqual(token(42), token_bytes);
    }
}

test "KV reports power pending separately and only power failure changes a passing LED" {
    try std.testing.expectEqualStrings("kv_power_cycle: PENDING", Result.pending.line());
    try std.testing.expectEqualStrings("kv_power_cycle: PASS", Result.pass.line());
    try std.testing.expectEqualStrings("kv_power_cycle: FAIL", Result.fail.line());
    try std.testing.expect(Result.pending.led_passes(true));
    try std.testing.expect(Result.pass.led_passes(true));
    try std.testing.expect(!Result.fail.led_passes(true));
    try std.testing.expect(!Result.pass.led_passes(false));
}
