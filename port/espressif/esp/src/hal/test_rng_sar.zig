const std = @import("std");
const microzig = @import("microzig");
const rng = @import("rng.zig");
const fake = microzig.sar_test;
const Event = fake.Event;
const testing = std.testing;
const is_h2 = @import("compatibility.zig").chip == .esp32_h2;

fn analog(reg: u8, msb: u3, lsb: u3, value: u8) Event {
    return .{ .analog = .{ .reg = reg, .msb = msb, .lsb = lsb, .value = value } };
}

const noise_setup = if (is_h2)
    [_]Event{ analog(7, 1, 0, 0), analog(7, 3, 1, 1), analog(7, 5, 5, 1) }
else
    [_]Event{ analog(7, 1, 0, 2), analog(7, 3, 3, 1), analog(7, 4, 4, 1), analog(7, 6, 6, 1) };
const setup = noise_setup ++ [_]Event{
    analog(1, 3, 0, 8), analog(0, 7, 0, 102), analog(4, 3, 0, 8), analog(3, 7, 0, 102),
};
const noise_cleanup = if (is_h2)
    [_]Event{ analog(7, 3, 1, 0), analog(7, 5, 5, 0), analog(7, 1, 0, 0) }
else
    [_]Event{ analog(7, 3, 3, 0), analog(7, 4, 4, 0), analog(7, 6, 6, 0), analog(7, 1, 0, 0) };
const cleanup = [_]Event{.stop_timer} ++ noise_cleanup ++ [_]Event{
    .reset_table1,      .reset_table2,
    analog(1, 3, 0, 0), analog(0, 7, 0, 0),
    analog(4, 3, 0, 0), analog(3, 7, 0, 0),
    .restore_divider,
};

fn expect_cleanup_at(offset: usize) !void {
    try testing.expectEqualDeep(@as([]const Event, &cleanup), fake.log()[offset..]);
}

test "SAR setup rolls back through sar_entropy on every failed write" {
    for (0..setup.len) |failed| {
        fake.reset();
        fake.fail_at = failed;
        fake.failure = if (is_h2) error.DrainTimeout else error.VerificationFailed;
        try testing.expect(!rng.sar_entropy(true));
        try testing.expectEqualDeep(setup[0 .. failed + 1], fake.log()[0 .. failed + 1]);
        try expect_cleanup_at(failed + 1);
        try testing.expect(!rng.sar_entropy_active());
        try testing.expect(!rng.sar_entropy_ready());
    }
}

test "SAR rollback attempts all clears when each teardown write fails" {
    for (0..setup.len) |failed| {
        fake.reset();
        fake.fail_timestamp = true;
        fake.fail_at = setup.len + failed;
        try testing.expect(!rng.sar_entropy(true));
        try expect_cleanup_at(setup.len + 1);
        try testing.expectEqual(failed < noise_cleanup.len, rng.sar_entropy_active());
        try testing.expect(!rng.sar_entropy_ready());

        fake.reset();
        rng.hold_rf(.osi);
        defer rng.release_rf(.osi);
        if (failed < noise_cleanup.len) try expect_cleanup_at(0) else try testing.expectEqual(0, fake.log().len);
        try testing.expect(!rng.sar_entropy_active());
        try testing.expect(!rng.sar_entropy(true));
    }
}

test "SAR rollback guards RF after a failed calibration write cannot drain" {
    fake.reset();
    fake.fail_timestamp = true;
    fake.fail_at = 2 * setup.len - 1;
    fake.failure = error.DrainTimeout;
    try testing.expect(!rng.sar_entropy(true));
    try expect_cleanup_at(setup.len + 1);
    try testing.expect(rng.sar_entropy_active());

    fake.reset();
    rng.hold_rf(.osi);
    defer rng.release_rf(.osi);
    try expect_cleanup_at(0);
    try testing.expect(!rng.sar_entropy_active());
}

test "a failed ADC initialization leaves the SAR to the entropy source" {
    fake.reset();
    fake.fail_adc = true;
    try testing.expectError(error.Timeout, @import("adc/entropy_guard.zig").Adc1.init());
    try testing.expect(rng.sar_entropy(true));
    try testing.expectError(error.Busy, @import("adc/entropy_guard.zig").Adc1.init());
    try testing.expect(!rng.sar_entropy(false));
}

test "ADC initialization succeeds after later SAR writes confirm the bus drained" {
    // Adc1 reserves the SAR for the rest of the boot. Use a separate process.
    if (comptime !@hasDecl(@import("root"), "expect_panic")) return error.SkipZigTest;
    fake.reset();
    fake.fail_timestamp = true;
    fake.fail_at = setup.len + noise_cleanup.len;
    fake.failure = error.DrainTimeout;
    try testing.expect(!rng.sar_entropy(true));
    try expect_cleanup_at(setup.len + 1);

    const instance = try @import("adc/entropy_guard.zig").Adc1.init();
    try testing.expectEqual(@as([4]u12, @splat(1600)), instance.offset_codes);
}

fn cleanup_finished() bool {
    expect_cleanup_at(0) catch return false;
    return true;
}

test "SAR explicit stop reports the failed source clear after cleanup" {
    const runner = @import("root");
    if (comptime !@hasDecl(runner, "expect_panic")) return error.SkipZigTest;
    fake.reset();
    try testing.expect(rng.sar_entropy(true));
    fake.reset();
    fake.fail_at = 0;
    runner.expect_panic(if (is_h2) "SAR entropy: failed to clear ent_sar" else "SAR entropy: failed to clear ent_rtc", cleanup_finished);
    _ = rng.sar_entropy(false);
}

test "SAR RF hold reports the failed calibration clear after cleanup" {
    const runner = @import("root");
    if (comptime !@hasDecl(runner, "expect_panic")) return error.SkipZigTest;
    fake.reset();
    try testing.expect(rng.sar_entropy(true));
    fake.reset();
    fake.fail_at = noise_cleanup.len;
    runner.expect_panic("SAR entropy: failed to clear sar1_initial_code_high", cleanup_finished);
    rng.hold_rf(.osi);
}
