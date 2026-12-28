//! OpenThread radio coprocessor on the XIAO nRF52840 Sense.
const std = @import("std");
const microzig = @import("microzig");
const openthread = @import("openthread");
const console = @import("cdc_console");
const nrf = microzig.hal;
const board = microzig.board;
const usb = microzig.core.usb;
const Rcp = openthread.Rcp;
const Link = if (@import("rcp_options").uart) @import("openthread_rcp_uart.zig").Link else USB_Link;

pub const panic = std.debug.FullPanic(on_panic);
pub const microzig_options: microzig.Options = .{
    .hal = .{ .ieee802154 = true, .ieee802154_enhanced = true },
};
pub const std_options = microzig.std_options(.{ .log_level = .warn, .logFn = log });

comptime {
    _ = microzig.export_startup();
}

var radio: nrf.ieee802154.Radio = undefined;
var clock: nrf.drivers.ClockDevice = .{};
var link: Link = undefined;
var rcp: Rcp = undefined;
var logging = false;
var reset_flags: nrf.power.ResetReason = undefined;

pub fn init() void {
    reset_flags = board.arm_bootloader_fallback(20_000);
    nrf.init();
}

pub fn main() !void {
    board.init();
    nrf.clocks.hfxo.start();
    link.init();
    try radio.init(.{});
    try rcp.init(.{
        .radio = radio.ieee802154_radio(),
        .sleep_after_receive = @TypeOf(radio).sleep_after_receive,
        .transmit_with_poll_response = @TypeOf(radio).transmit_with_poll_response,
        .receive_after_exchange = @TypeOf(radio).receive_after_exchange,
        .receive_intent_channel = @TypeOf(radio).receive_intent_channel,
        .recover_fault_receive = @TypeOf(radio).recover_fault_receive,
        .is_quarantined = @TypeOf(radio).is_quarantined,
        .clock = clock.clock_device(),
        .entropy = fill_random,
        .eui64 = nrf.ieee802154.eui64(),
        .aes = encrypt_block,
        .transport = link.transport(),
        .reset_reason = @import("openthread_reset_reason.zig").decode(Rcp.ResetReason, reset_flags),
        .fatal = fatal,
        .bootloader = enter_bootloader,
    });
    logging = true;
    while (true) {
        board.feed_bootloader_fallback();
        rcp.process();
    }
}

fn enter_bootloader() void {
    board.reboot_to_bootloader();
}

const USB_Link = struct {
    const USBD = nrf.usbd.USBD;
    const Controller = usb.DeviceController(.{
        .device_triple = .unspecified,
        .vendor = .{ .id = 0x1209, .str = "MicroZig" },
        .product = .{ .id = 0x0001, .str = "MicroZig Thread RCP" },
        .bcd_device = .v1_00,
        .runtime_serial = usb_serial,
        .device_capabilities = USBD.device_capabilities,
    }, &.{usb.Configuration(
        .{ .attributes = .{ .self_powered = false }, .max_current_ma = 50 },
        .{ .serial = usb.drivers.CDC{ .itf_notifi_str = "Thread RCP", .itf_data_str = "Spinel HDLC" } },
    )});
    device: USBD,
    controller: Controller = .init,
    remaining: []const u8 = &.{},

    fn init(self: *USB_Link) void {
        self.* = .{ .device = .init() };
    }

    fn transport(self: *USB_Link) Rcp.Transport {
        return .{ .context = self, .vtable = &.{
            .poll = poll,
            .send = send,
            .sent = sent,
            .abort = abort,
            .receive = receive,
            .dtr = dtr,
            .terminal = terminal,
            .session = session,
        } };
    }

    fn cast(ptr: *anyopaque) *USB_Link {
        return @ptrCast(@alignCast(ptr));
    }

    fn serial(self: *USB_Link) ?*usb.drivers.CDC.Runtime {
        return console.serial(&self.device, &self.controller);
    }

    fn poll(ptr: *anyopaque) void {
        const self = cast(ptr);
        console.poll(&self.device, &self.controller);
    }

    fn send(ptr: *anyopaque, bytes: []const u8) void {
        cast(ptr).remaining = bytes;
    }

    fn sent(ptr: *anyopaque) bool {
        const self = cast(ptr);
        const cdc = self.serial() orelse return false;
        // Bytes a closed session dropped were not sent. The RCP sees the new identity at
        // its next poll and resets.
        const now = cdc.session();
        if (!now.eligible() or !now.tx_idle) return false;
        if (self.remaining.len == 0) return true;
        // There is no unsent copy in CDC when abort runs. Each write starts
        // from an idle IN endpoint and hands it at most one packet.
        self.remaining = self.remaining[cdc.write(self.remaining)..];
        _ = cdc.flush();
        return false;
    }

    /// A session boundary already retired CDC's data. A reset without one, such as the
    /// host's Spinel RESET, also drops input that arrived before it.
    fn abort(ptr: *anyopaque) void {
        const self = cast(ptr);
        self.remaining = &.{};
        if (self.serial()) |cdc| {
            self.device.discard_pending_out(cdc.descriptor.ep_out.endpoint.num);
            cdc.discard_rx();
        }
    }

    fn receive(ptr: *anyopaque, buffer: []u8) usize {
        const cdc = cast(ptr).serial() orelse return 0;
        var size: usize = 0;
        while (size < buffer.len) {
            const n = cdc.read(buffer[size..]);
            size += n;
            if (n == 0 and cdc.available() == 0) break;
        }
        return size;
    }

    fn dtr(ptr: *anyopaque) bool {
        const cdc = cast(ptr).serial() orelse return false;
        return cdc.session().dtr;
    }

    fn terminal(ptr: *anyopaque) u32 {
        const cdc = cast(ptr).serial() orelse return 0;
        return cdc.session().generation;
    }

    fn session(ptr: *anyopaque) u32 {
        return cast(ptr).controller.get_configuration_generation();
    }

    fn usb_serial() usb.descriptor.String {
        const storage = struct {
            var data: [2 + 2 * 16]u8 = undefined;
        };
        const id = microzig.chip.peripherals.FICR.DEVICEID;
        var text: [16]u8 = undefined;
        _ = std.fmt.bufPrint(&text, "{X:0>8}{X:0>8}", .{ id[1].raw, id[0].raw }) catch unreachable;
        storage.data = usb.descriptor.String.encode_ascii(text.len, &text);
        return .{ .data = &storage.data };
    }
};

fn fill_random(buffer: []u8) error{EntropyUnavailable}!void {
    const limit_us = 10_000 + 2_000 * @as(u64, buffer.len);
    const deadline = nrf.time.get_time_since_boot().add_duration(.from_us(limit_us));
    nrf.rng.fill(buffer, .enabled, deadline) catch return error.EntropyUnavailable;
}

fn encrypt_block(key: *const [16]u8, input: *const [16]u8, output: *[16]u8) !void {
    output.* = try nrf.ecb.encrypt_block(key, input);
}

fn fatal(cause: openthread.FatalCause) noreturn {
    std.debug.panic("Thread RCP stopped: {t}", .{cause});
}

fn on_panic(_: []const u8, _: ?usize) noreturn {
    board.reset();
}

fn log(comptime level: std.log.Level, comptime scope: @EnumLiteral(), comptime format: []const u8, args: anytype) void {
    if (!logging) return;
    const severity = switch (level) {
        .err => openthread.c.OT_LOG_LEVEL_CRIT,
        .warn => openthread.c.OT_LOG_LEVEL_WARN,
        .info => openthread.c.OT_LOG_LEVEL_INFO,
        .debug => openthread.c.OT_LOG_LEVEL_DEBG,
    };
    var buffer: [192]u8 = undefined;
    const line = std.fmt.bufPrint(&buffer, "[" ++ @tagName(scope) ++ "] " ++ format, args) catch return;
    rcp.log(severity, line);
}
