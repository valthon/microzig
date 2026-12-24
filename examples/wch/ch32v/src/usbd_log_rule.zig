//! Build fixture for the USBD log-level rule ("Merged-stage code placement" in
//! docs/design/usb-device.md): the gate fixtures' CDC device under the levels that
//! `usbd_log_rule_case` names. A `logFn` of the image's own is graded; `no_op_log` is not.
const std = @import("std");
const microzig = @import("microzig");
const case = @import("usbd_log_rule_case");
const device = @import("usbd_gate_device.zig");

pub const ch32v_usbd = true;
pub const std_options = microzig.std_options(.{
    .logFn = if (case.own_log_fn) log else microzig.no_op_log,
    .log_level = @field(std.log.Level, case.log_level),
    .log_scope_levels = &.{
        .{ .scope = .usb_ctrl, .level = @field(std.log.Level, case.usb_ctrl) },
        .{ .scope = .usb_cdc, .level = @field(std.log.Level, case.usb_cdc) },
    },
});

comptime {
    _ = microzig.export_startup();
}

/// A `logFn` of the image's own; what it does with a message does not matter to the rule.
fn log(
    comptime level: std.log.Level,
    comptime scope: @TypeOf(.enum_literal),
    comptime format: []const u8,
    args: anytype,
) void {
    _ = level;
    _ = scope;
    _ = format;
    _ = args;
}

pub fn main() void {
    device.run();
}
