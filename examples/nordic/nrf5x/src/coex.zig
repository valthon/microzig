//! Advertise over BLE while receiving IEEE 802.15.4 frames on channel 25.
const microzig = @import("microzig");
const hal = microzig.hal;
const Host = microzig.drivers.ble.host.Host;

pub const microzig_options: microzig.Options = .{ .hal = .{ .ble = true, .ieee802154 = true } };
pub const std_options = microzig.std_options(.{});
pub const panic = microzig.panic;

comptime {
    microzig.export_startup();
}

var ble: hal.ble.Ble = .{};
var radio: hal.ieee802154.Radio = undefined;
// Legacy data frame on PAN 0x1234, addressed to all short addresses; byte 2 is the sequence number.
var frame = [_]u8{ 0x41, 0x88, 0, 0x34, 0x12, 0xff, 0xff, 1, 0, 'c', 'o', 'e', 'x' };
var sequence: u8 = 0;

pub fn main() void {
    ble.init(.crystal) catch @panic("MPSL initialization failed");
    ble.enable() catch @panic("SDC initialization failed");
    var host = Host.init(ble.transport());
    // The chip has no public address, and the controller does not advertise without an address.
    host.identity = .{ .random_static = hal.ble.static_address() catch @panic("no BLE address") };
    host.initialize() catch @panic("BLE host initialization failed");
    host.advertise_nonconnectable(&.{ 2, 1, 6, 5, 9, 'c', 'o', 'e', 'x' }) catch @panic("BLE advertising failed");

    radio.init(.{ .channel = 25, .pan_id = 0x1234, .short_address = 1 }) catch @panic("802.15.4 initialization failed");
    const iface = radio.ieee802154_radio();
    iface.enable() catch @panic("802.15.4 enable failed");
    // Receive returns Busy while an immediate ACK or a latched RX completion is being serviced.
    while (true) {
        iface.receive(25) catch |err| switch (err) {
            error.Busy => {
                hal.ble.service();
                while (iface.poll()) |event| {
                    if (event == .fault) @panic("802.15.4 fault");
                }
                continue;
            },
            else => @panic("802.15.4 receive failed"),
        };
        break;
    }
    var next_send = iface.now_us() +| 1_000_000;
    while (true) {
        // An earlier image, `usb_cdc` for example, can have left a watchdog running.
        microzig.board.feed_bootloader_fallback();
        hal.ble.service();
        while (iface.poll()) |event| {
            if (event == .fault) @panic("802.15.4 fault");
        }
        const now = iface.now_us();
        if (now >= next_send) {
            next_send = now +| 1_000_000;
            // Each broadcast carries a new sequence number, so a receiver's duplicate
            // filter does not discard it as a retransmission.
            frame[2] = sequence;
            if (iface.transmit(&.{ .bytes = &frame, .channel = 25 })) {
                sequence +%= 1;
            } else |err| switch (err) {
                error.Busy => {},
                else => @panic("802.15.4 transmit submission failed"),
            }
        }
    }
}
