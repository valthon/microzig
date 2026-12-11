//! USB diagnostics and bounded control exchanges for the coexistence workload.
const std = @import("std");
const bench = @import("ieee802154_bench.zig");
const coex_control = @import("coex_control.zig");
const Interface = bench.Interface;
const Driver = bench.Driver;
const hal = bench.hal;

pub const interop_tx_power = 20;

pub fn capture_start(suite: []const u8, run_tag: u8) void {
    std.log.info("SELFTEST {s} BOOT run={d}", .{ suite, run_tag });
    bench.pause_ms(1000); // Allow the capture host to reopen USB after reset.
    std.log.info("SELFTEST {s} START run={d}", .{ suite, run_tag });
}

pub fn send_settled(radio: Interface, bytes: []const u8) !coex_control.SendResult(Interface.TxDone) {
    return send_settled_observed(radio, bytes, {});
}

pub fn send_settled_observed(radio: Interface, bytes: []const u8, observer: anytype) !coex_control.SendResult(Interface.TxDone) {
    return coex_control.send(Interface, radio, bytes, bench.channel, pause_control, bench.poll_with_fault_log, observer);
}

fn pause_control(_: Interface) void {
    // Keep the trigger-to-park path within the peer's turnaround guard.
    hal.time.sleep_us(16);
}

pub fn log_coex_crc(device: *Driver, before: @TypeOf(Driver.probe_diagnostics.crc_reject_counts(device)), run_tag: u8, kind: []const u8) void {
    const after = Driver.probe_diagnostics.crc_reject_counts(device);
    const data = after.data -| before.data;
    const peer_ack = after.peer_ack -| before.peer_ack;
    if (data != 0 or peer_ack != 0)
        std.log.info("COEX crc_rejects run={d} window={s} data={d} peer_ack={d}", .{ run_tag, kind, data, peer_ack });
}

const CompactMessage = struct {
    context: *const anyopaque,
    render: *const fn (*const anyopaque, *std.Io.Writer) std.Io.Writer.Error!void,

    pub fn format(self: CompactMessage, output: *std.Io.Writer) std.Io.Writer.Error!void {
        try self.render(self.context, output);
    }
};

noinline fn log_message(comptime level: std.log.Level, comptime scope: @TypeOf(.EnumLiteral), message: CompactMessage) void {
    bench.hal.usb_serial_jtag.logger.log(level, scope, "{f}", .{message});
}

/// Share the USB transport across formats in firmware with many
/// diagnostic messages.
pub fn log(
    comptime level: std.log.Level,
    comptime scope: @TypeOf(.EnumLiteral),
    comptime format: []const u8,
    args: anytype,
) void {
    const Render = struct {
        fn render(context: *const anyopaque, output: *std.Io.Writer) std.Io.Writer.Error!void {
            const values: *const @TypeOf(args) = @ptrCast(@alignCast(context));
            try output.print(format, values.*);
        }
    };
    log_message(level, scope, .{ .context = &args, .render = Render.render });
}
