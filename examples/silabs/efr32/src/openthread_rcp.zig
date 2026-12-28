//! Spinel over the XIAO MG24 USB-to-UART bridge.
const std = @import("std");
const mz = @import("microzig");
const hal = mz.hal;
const ot = @import("openthread");
const board = @import("openthread_board.zig");
const Radio = board.Radio;

pub const microzig_options = board.options(false);
pub const panic = std.debug.FullPanic(on_panic);
pub const std_options = mz.std_options(.{ .logFn = discard });

comptime {
    mz.export_startup();
}

var radio: Radio = undefined;
var link: @import("openthread_rcp_uart.zig").Link(board.Serial) = .{};
var rcp: ot.Rcp = undefined;

// Keep the Cortex-M startup FPU literal within reach of its load.
pub noinline fn main() !void {
    try link.uart.init(@import("rcp_options").baud);
    try hal.se.init();
    try radio.init();
    try rcp.init(.{
        .radio = radio.ieee802154_radio(),
        .sleep_after_receive = Radio.sleep_after_receive,
        .transmit_with_poll_response = Radio.transmit_with_poll_response,
        .receive_after_exchange = Radio.receive_after_exchange,
        .receive_intent_channel = Radio.receive_intent_channel,
        .recover_fault_receive = Radio.recover_fault_receive,
        .is_quarantined = Radio.is_quarantined,
        .clock = hal.drivers.clock_device(),
        .entropy = board.entropy,
        .eui64 = hal.ieee802154.eui64(),
        .aes = hal.radioaes.encrypt_block,
        .transport = link.transport(),
        .reset_reason = @import("openthread_reset_reason.zig").decode(ot.Rcp.ResetReason, hal.power.reset_cause),
        .fatal = fatal,
    });
    while (true) rcp.process();
}

fn fatal(cause: ot.FatalCause) noreturn {
    if (cause == .reset_request) hal.power.request_reset();
    @panic(@tagName(cause));
}

fn on_panic(_: []const u8, _: ?usize) noreturn {
    hal.power.request_reset();
}

fn discard(comptime _: std.log.Level, comptime _: @EnumLiteral(), comptime _: []const u8, _: anytype) void {}
