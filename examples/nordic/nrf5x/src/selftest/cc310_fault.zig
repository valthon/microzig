const std = @import("std");
const microzig = @import("microzig");
const harness = @import("harness.zig");
const cc310 = microzig.hal.cc310;
const Short = cc310.Driver(.{ .opcode_wait_bound = 0 });
const suite = "cc310_fault";

pub const panic = microzig.panic;
pub const init = harness.init;
pub const microzig_options: microzig.Options = .{ .hal = .{ .usb_track_dtr = true } };
pub const std_options = microzig.std_options(.{});
comptime {
    microzig.export_startup();
}

fn off() bool {
    return microzig.chip.peripherals.CRYPTOCELL.ENABLE.raw == 0;
}

pub fn main() void {
    harness.start_terminal();
    defer harness.finish_terminal(suite);
    const two: [8]u32 = .{ 2, 0, 0, 0, 0, 0, 0, 0 };
    var inverse: [8]u32 = undefined;
    // One pair starts with MODMUL; no earlier arithmetic opcode can fault.
    const forced = Short.p256.invert(&inverse, &two, 0, 382);
    if (forced) |_| {
        harness.check(suite, "forced_opcode_timeout", false, "MODMUL completed, expected HardwareFault, powered_off={}", .{off()});
    } else |err| {
        harness.check(suite, "forced_opcode_timeout", err == error.HardwareFault and off(), "MODMUL returned {s}, expected HardwareFault, powered_off={}", .{ @errorName(err), off() });
    }
    const expected = std.crypto.ecc.P256.Fe.one.dbl().invert().toBytes(.little);
    for (0..32) |unit| {
        cc310.p256.invert(&inverse, &two, unit, 32) catch |err| {
            harness.check(suite, "next_call", false, "invert unit={d} returned {s}, expected success", .{ unit, @errorName(err) });
            return;
        };
        if (!off()) {
            harness.check(suite, "next_call", false, "invert unit={d} ENABLE=1, expected 0", .{unit});
            return;
        }
    }
    const actual: [32]u8 = @bitCast(inverse);
    harness.check(suite, "next_call", std.mem.eql(u8, &actual, &expected), "invert actual={s} expected={s}", .{
        std.fmt.bytesToHex(actual, .lower), std.fmt.bytesToHex(expected, .lower),
    });
}
