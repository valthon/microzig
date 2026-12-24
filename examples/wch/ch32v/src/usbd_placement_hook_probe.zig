//! Build fixture for the USBD placement check ("Merged-stage code placement" in
//! docs/design/usb-device.md): on the flash bench target, whose opt-out moves
//! `.ch32v_flash_probe` past R0WAIT, a `usbd_interrupt_hook` placed in that section. The
//! opt-out does not bypass the check: it must fail the image and name the hook.
const std = @import("std");
const microzig = @import("microzig");
const device = @import("usbd_gate_device.zig");

pub const ch32v_usbd = true;
pub const std_options = microzig.std_options(.{});

pub const microzig_options: microzig.Options = .{
    .hal = .{ .usbd_interrupt_hook = usbd_placement_probe_hook },
};

comptime {
    _ = microzig.export_startup();
    @export(&bench_opt_out, .{ .name = "ch32v_flash_bench_allow_past_r0wait" });
}

/// The flash bench opt-out is a defined symbol; its value does not matter. `main` refers to
/// it, so that section garbage collection keeps it.
const bench_opt_out: u8 = 0;

var hook_runs: u32 = 0;

/// Past R0WAIT on the flash bench layout.
noinline fn usbd_placement_probe_hook() linksection(".ch32v_flash_probe") void {
    @as(*volatile u32, &hook_runs).* +%= 1;
}

pub fn main() void {
    std.mem.doNotOptimizeAway(&bench_opt_out);
    device.run();
}
