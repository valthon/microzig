const std = @import("std");
const microzig = @import("microzig");
const shared = @import("non_secure_shared.zig");
pub const microzig_options: microzig.Options = .{ .hal = .{ .bootmeta = .{ .image_def_exe_security = .non_secure } } };
pub const panic = std.debug.FullPanic(panic_handler);
comptime {
    _ = microzig.export_startup();
}
fn finish(status: u32, message: []const u8) noreturn {
    for (0..64) |i| shared.mailbox.detail[i] = if (i < message.len) message[i] else 0;
    asm volatile ("dmb" ::: .{ .memory = true });
    shared.mailbox.status = status;
    while (true) asm volatile ("wfe");
}
fn panic_handler(message: []const u8, _: ?usize) noreturn {
    finish(2, message);
}
var numerator: f32 = 9;
var denominator: f32 = 2;
var multiplicand: f64 = 1.5;
var multiplier: f64 = 4;
pub fn main() void {
    // Record CPACR_NS and NSACR as Non-secure code sees them before any
    // coprocessor instruction runs (rp2350-non-secure.md, N3).
    shared.mailbox.cpacr = microzig.cpu.peripherals.scb.CPACR.raw;
    shared.mailbox.nsacr = microzig.cpu.peripherals.scb.NSACR;
    asm volatile ("dmb" ::: .{ .memory = true });
    @call(.never_inline, check_arithmetic, .{});
    const lock = microzig.hal.multicore.Spinlock.init(5);
    if (!lock.try_lock()) finish(3, "spinlock busy");
    lock.unlock();
    finish(1, "main arithmetic spinlock");
}
fn check_arithmetic() void {
    const a: *volatile f32 = &numerator;
    const b: *volatile f32 = &denominator;
    const c: *volatile f64 = &multiplicand;
    const d: *volatile f64 = &multiplier;
    if (a.* / b.* != 4.5 or c.* * d.* != 6) finish(3, "arithmetic mismatch");
}
