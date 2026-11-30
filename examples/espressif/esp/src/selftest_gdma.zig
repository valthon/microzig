const std = @import("std");
const microzig = @import("microzig");
const hal = microzig.hal;
const gdma = hal.gdma;
pub const panic = microzig.panic;
pub const std_options = microzig.std_options(.{ .logFn = hal.usb_serial_jtag.logger.log, .log_level = .info });
comptime {
    _ = microzig.export_startup();
}
var source: [10000]u8 align(4) = undefined;
var destination: [10000]u8 align(4) = undefined;
var output: [3]gdma.Descriptor = undefined;
var input: [3]gdma.Descriptor = undefined;
// Only the dummy clients selected by Channel.copy may have changed mode.
fn permission_modes() [16]u2 {
    var modes: [16]u2 = undefined;
    inline for (0..16) |selector| {
        const master = std.fmt.comptimePrint("M{d}", .{16 + selector});
        modes[selector] = @field(@field(microzig.chip.peripherals.TEE, master ++ "_MODE_CTRL").read(), master ++ "_MODE");
    }
    return modes;
}

fn set_permission_modes(modes: [16]u2) void {
    inline for (0..16) |selector| {
        const master = std.fmt.comptimePrint("M{d}", .{16 + selector});
        @field(microzig.chip.peripherals.TEE, master ++ "_MODE_CTRL").modify_one(master ++ "_MODE", modes[selector]);
    }
}

const has_tee = hal.compatibility.chip != .esp32_c3;

pub fn main() void {
    var state: u32 = 0x12345678;
    for (&source) |*byte| {
        state ^= state << 13;
        state ^= state >> 17;
        state ^= state << 5;
        byte.* = @truncate(state);
    }
    gdma.init();
    const original_modes = if (has_tee) permission_modes() else undefined;
    // H2 TRM v1.2 Table 15.4-1 and C6 TRM v1.2 §16.4. Give every
    // GDMA client a known REE2 mode so an unintended write of TEE mode
    // is observable even if startup already granted that client access.
    const restricted_modes: [16]u2 = @splat(3);
    var pass: usize = 0;
    var fail: usize = 0;
    const lengths = [_]usize{ 1, 64, 4092, 4096, 10000 };
    // Per case: null passed, otherwise the copy error or "Mismatch".
    var results: [3][lengths.len]?[]const u8 = undefined;
    var permissions_ok = true;
    const copy_selectors = [_]u4{ 1, 4, 5 };
    inline for (0..3) |channel| {
        for (lengths, 0..) |length, case| {
            const before = if (has_tee) blk: {
                set_permission_modes(restricted_modes);
                break :blk permission_modes();
            } else undefined;
            @memset(&destination, 0xa5);
            var ok = true;
            gdma.Channel(channel).copy(destination[0..length], source[0..length], &output, &input, 100000) catch |err| {
                results[channel][case] = @errorName(err);
                ok = false;
            };
            if (has_tee) {
                const after = permission_modes();
                set_permission_modes(original_modes);
                var expected = restricted_modes;
                expected[copy_selectors[channel]] = 0;
                const isolated = std.mem.eql(u2, &before, &restricted_modes) and std.mem.eql(u2, &after, &expected);
                if (!isolated) {
                    permissions_ok = false;
                    if (ok) results[channel][case] = "PermissionIsolation";
                    ok = false;
                }
            }
            if (ok) {
                ok = std.mem.eql(u8, source[0..length], destination[0..length]);
                for (destination[length..]) |byte| {
                    if (byte != 0xa5) ok = false;
                }
                results[channel][case] = if (ok) null else "Mismatch";
            }
            if (ok) pass += 1 else fail += 1;
        }
    }
    if (has_tee) {
        if (permissions_ok) pass += 1 else fail += 1;
    }
    // Lines logged in the first moments after the RAM load are lost before the
    // host reopens the port; report once it is back, and repeat.
    hal.time.sleep_ms(1500);
    while (true) {
        for (results, 0..) |row, channel| {
            for (row, lengths) |result, length| {
                if (result) |reason| {
                    std.log.err("SELFTEST gdma ch{d}_{d}: FAIL {s}", .{ channel, length, reason });
                } else std.log.info("SELFTEST gdma ch{d}_{d}: PASS", .{ channel, length });
            }
        }
        if (has_tee) std.log.info("SELFTEST gdma permissions: {s}", .{if (permissions_ok) "PASS" else "FAIL"});
        std.log.info("SELFTEST gdma DONE pass={d} fail={d}", .{ pass, fail });
        hal.time.sleep_ms(1000);
    }
}
