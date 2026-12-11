const std = @import("std");
const HCI_Transport = @import("base/HCI_Transport.zig");

test "BLE observations honor the root selection" {
    const mode = @field(HCI_Transport.Observation, @import("observation_options").mode);
    try std.testing.expectEqual(mode, HCI_Transport.observation);
    try std.testing.expectEqual(mode != .none, @hasField(HCI_Transport.Packet, "received_us"));
    _ = @import("ble/host.zig");
}
