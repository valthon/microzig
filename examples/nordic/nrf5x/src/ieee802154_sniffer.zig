//! Passive IEEE 802.15.4 capture over USB CDC on the XIAO nRF52840 Sense.
const std = @import("std");
const microzig = @import("microzig");
const console = @import("cdc_console");
const nrf = microzig.hal;
const board = microzig.board;
const usb = microzig.core.usb;
const USBD = nrf.usbd.USBD;
const Sniffer = microzig.drivers.ieee802154.Sniffer;

pub const panic = microzig.panic;
pub const microzig_options: microzig.Options = .{ .hal = .{ .ieee802154 = true } };
pub const std_options = microzig.std_options(.{});

comptime {
    _ = microzig.export_startup();
}

var hardware: nrf.ieee802154.Radio = undefined;
var capture_output: [64 * 1024]u8 = undefined;
var held_line: [console.Lines.capacity]u8 = undefined;
var controller: usb.DeviceController(.{
    .device_triple = .unspecified,
    .vendor = .{ .id = 0x1209, .str = "MicroZig" },
    .product = .{ .id = 0x0001, .str = "MicroZig 802.15.4 sniffer" },
    .bcd_device = .v1_00,
    .serial = "MZ154",
    .device_capabilities = USBD.device_capabilities,
}, &.{usb.Configuration(
    .{ .attributes = .{ .self_powered = false }, .max_current_ma = 50 },
    .{ .serial = usb.drivers.CDC{ .itf_notifi_str = "Sniffer CDC", .itf_data_str = "Sniffer CDC Data" } },
)}) = .init;

pub fn init() void {
    _ = board.arm_bootloader_fallback(20_000);
    nrf.init();
}

pub fn main() !void {
    board.init();
    nrf.clocks.hfxo.start();
    var device: USBD = .init();
    try hardware.init(.{});
    var sniffer = try Sniffer.init(hardware.ieee802154_radio(), &capture_output);
    var lines: console.Lines = .{};
    var held_line_len: usize = 0;

    while (true) {
        console.poll(&device, &controller);
        const now = nrf.time.get_time_since_boot().to_us();
        const current = console.identity(&device, &controller);
        if (!console.Identity.eql(console.Identity.from_key(lines.connection), current)) {
            lines.sync(console.Identity.key(current));
            held_line_len = 0;
            end_capture(&sniffer, now);
        }

        sniffer.step(now);
        const serial = console.serial(&device, &controller) orelse continue;
        board.feed_bootloader_fallback();

        // Limit input work to one USB packet per pass. The host waits for each reply.
        if (held_line_len != 0 and sniffer.command(held_line[0..held_line_len], now))
            held_line_len = 0;
        for (0..64) |_| {
            var byte: [1]u8 = undefined;
            if (serial.read(&byte) == 0) break;
            const overflow = lines.overflow;
            const line = lines.push(byte[0]) orelse
                if (overflow and (byte[0] == '\r' or byte[0] == '\n')) "?" else continue;
            if (std.mem.eql(u8, std.mem.trim(u8, line, " \t"), "uf2"))
                board.reboot_to_bootloader();
            if (sniffer.command(line, now)) {
                // Start and stop can supersede a held line without USB IN progress.
                held_line_len = 0;
            } else if (held_line_len == 0) {
                @memcpy(held_line[0..line.len], line);
                held_line_len = line.len;
            }
        }

        sniffer.consume(serial.write(sniffer.output()));
        _ = serial.flush();
    }
}

/// A new configuration or terminal gets no part of the old stream or its replies: it sends a
/// fresh `start`, which opens its stream with new pcapng section and interface blocks.
fn end_capture(sniffer: *Sniffer, now: u64) void {
    discard_output(sniffer);
    _ = sniffer.command("stop", now);
    discard_output(sniffer);
    // The ring was empty for the stop's reply unless frames it drained filled it.
    sniffer.pending_reply = null;
}

fn discard_output(sniffer: *Sniffer) void {
    while (sniffer.output().len != 0) sniffer.consume(sniffer.output().len);
}
