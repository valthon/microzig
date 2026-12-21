const std = @import("std");
const microzig = @import("microzig");
const zigbee = @import("zigbee");

const hal = microzig.hal;
const Result = error{EntropyUnavailable};

pub const panic = microzig.panic;
pub const std_options = microzig.std_options(.{ .log_level = .info, .logFn = hal.usb_serial_jtag.logger.log });

comptime {
    _ = microzig.export_startup();
}

// Reproducible test bytes for ECDH in this fixture. This image never starts
// the Zigbee stack or provisions keys.
var fixture_prng: std.Random.DefaultPrng = .init(53);
var hardware_blocks: usize = 0;
var hardware_failures: usize = 0;

pub fn main() void {
    var heap = microzig.Allocator.init_with_heap(16_384) catch @panic("Zigbee self-test heap");
    const status = zigbee.check_crypto(heap.allocator(), test_entropy, aes, fatal) catch @panic("Zigbee self-test owner busy");
    if (status != 0) std.debug.panic("Zigbee crypto check failed at C source line {}", .{status});
    if (hardware_blocks == 0 or hardware_failures != 0) @panic("Zigbee AES hardware check failed");
    std.log.info("Zigbee CCM, CCM* and ECDH self-test passed", .{});
}

fn test_entropy(output: []u8) Result!void {
    fixture_prng.random().bytes(output);
}

fn aes(key: *const [16]u8, input: *const [16]u8, output: *[16]u8) error{HardwareFailure}!void {
    var iv: [16]u8 = @splat(0);
    hal.aes.crypt(key, .ecb, .encrypt, &iv, input, output) catch {
        hardware_failures += 1;
        return error.HardwareFailure;
    };
    hardware_blocks += 1;
}

fn fatal(reason: zigbee.FatalReason, faults: zigbee.FaultKinds) noreturn {
    std.debug.panic("Zigbee crypto self-test fatal: {s} {f}", .{ @tagName(reason), faults });
}
