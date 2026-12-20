const std = @import("std");
const owner = @import("owner.zig");
const radio_test = @import("radio_test.zig");

extern fn microzig_zigbee_check_vectors() c_int;
extern fn microzig_zigbee_check_rng(output: [*]u8, length: usize) c_int;

var encryptions: usize = 0;

fn block(key: *const [16]u8, input: *const [16]u8, output: *[16]u8) error{HardwareFailure}!void {
    encryptions += 1;
    std.crypto.core.aes.Aes128.initEnc(key.*).encrypt(output, input);
}

fn failing_block(_: *const [16]u8, _: *const [16]u8, output: *[16]u8) error{HardwareFailure}!void {
    encryptions += 1;
    @memset(output, 0xaa);
    return error.HardwareFailure;
}

fn entropy(bytes: []u8) error{EntropyUnavailable}!void {
    @memset(bytes, 0x71);
}

test "PSA CCM and CCM star use the AES hook and its software fallback" {
    var fake: radio_test.Fake = .{};
    var state: owner.Owner = .{
        .radio = undefined,
        .alarms = undefined,
        .heap = undefined,
        .datasets = undefined,
        .aes = block,
        .entropy = entropy,
    };
    try state.radio.init(fake.radio(), radio_test.fatal, @splat(0));
    owner.active.store(&state, .release);
    defer owner.active.store(null, .release);

    encryptions = 0;
    try std.testing.expectEqual(@as(c_int, 0), microzig_zigbee_check_vectors());
    const accelerated = encryptions;
    try std.testing.expect(accelerated > 0);

    state.aes = failing_block;
    try std.testing.expectEqual(@as(c_int, 0), microzig_zigbee_check_vectors());
    try std.testing.expectEqual(accelerated * 2, encryptions);

    var bytes: [33]u8 = undefined;
    try std.testing.expectEqual(@as(c_int, 0), microzig_zigbee_check_rng(&bytes, bytes.len));
    try std.testing.expectEqualSlices(u8, &@as([33]u8, @splat(0x71)), &bytes);
}

extern fn microzig_zigbee_test_catch_fatal(*const fn () callconv(.c) void) c_int;
extern fn microzig_zigbee_test_fatal() noreturn;

var fatal_reason: ?@import("radio.zig").FatalReason = null;

fn intercept(reason: @import("radio.zig").FatalReason, _: @import("radio.zig").FaultKinds) noreturn {
    fatal_reason = reason;
    microzig_zigbee_test_fatal();
}

fn no_entropy(_: []u8) error{EntropyUnavailable}!void {
    return error.EntropyUnavailable;
}

fn draw_random() callconv(.c) void {
    var bytes: [16]u8 = undefined;
    _ = microzig_zigbee_check_rng(&bytes, bytes.len);
}

test "a failed entropy draw through PSA is fatal" {
    var fake: radio_test.Fake = .{};
    var state: owner.Owner = .{
        .radio = undefined,
        .alarms = undefined,
        .heap = undefined,
        .datasets = undefined,
        .aes = null,
        .entropy = no_entropy,
    };
    try state.radio.init(fake.radio(), intercept, @splat(0));
    fake.phase = .receive;
    owner.active.store(&state, .release);
    defer owner.active.store(null, .release);
    // Initializing PSA twice is supported. The vectors also exercise init.
    try std.testing.expectEqual(@as(c_int, 0), microzig_zigbee_check_vectors());
    fake.queue(.{ .fault = .{ .reason = .clock_stalled } });
    fatal_reason = null;
    try std.testing.expectEqual(@as(c_int, 1), microzig_zigbee_test_catch_fatal(draw_random));
    try std.testing.expectEqual(.entropy, fatal_reason.?);
    try std.testing.expectEqual(@as(u32, 1), state.radio.fault_counts.get(.clock_stalled));
    try std.testing.expectEqual(.disabled, fake.phase);
}
