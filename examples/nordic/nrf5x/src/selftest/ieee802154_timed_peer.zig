//! Reference for the ESP32-C6/H2 `selftest_ieee802154_timed` image: channel
//! 25, PAN 0x1234, short 0x0003. Flash this image, then start the ESP board,
//! in any order. The ESP board sends plans over the air; this image sends and
//! scans on their schedule, stamps every SFD in hardware and returns the log.
//! It repeats a READY line until the ESP board reports its totals, then the
//! DONE line, whose failures include this radio's own errors. The protocol and
//! the peer's logic are in examples/shared/ieee802154_timed_peer.zig.
const microzig = @import("microzig");
const harness = @import("harness.zig");
const protocol = @import("ieee802154_timed_peer");
const hal = microzig.hal;
const Interface = microzig.drivers.base.IEEE802154_Radio;

pub const panic = microzig.panic;
pub const init = harness.init;
pub const std_options = microzig.std_options(.{});
pub const microzig_options: microzig.Options = .{ .hal = .{
    .ieee802154 = true,
    .ieee802154_enhanced = true,
} };

comptime {
    _ = microzig.export_startup();
}

const suite = protocol.peer_suite;

var hardware: hal.ieee802154.Radio = undefined;
/// Too large for the stack.
var peer: protocol.Peer(Interface) = undefined;

pub fn main() void {
    start() catch |err| {
        harness.check(suite, "init", false, "error={s}", .{@errorName(err)});
        harness.finish(suite);
    };
    peer = .{ .radio = hardware.ieee802154_radio() };
    harness.serve_stream(&peer);
}

fn start() !void {
    try hardware.init(.{
        .channel = protocol.channel,
        .pan_id = protocol.pan,
        .short_address = protocol.peer,
        .auto_ack = true,
    });
    const radio = hardware.ieee802154_radio();
    try radio.enable();
    try radio.receive(protocol.channel);
}
