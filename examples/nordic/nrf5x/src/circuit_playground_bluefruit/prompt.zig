//! Questions to the person at the other end of the USB connection.
const microzig = @import("microzig");
const hal = microzig.hal;
const common = @import("circuit_playground");
const Probe = @import("probe.zig").Probe;
const menu = @import("menu.zig");

/// Print an instruction and wait until a key follows it. Keys that arrived
/// earlier don't count.
pub fn ask(probe: *Probe, comptime fmt: []const u8, args: anytype) error{Disconnected}!void {
    try probe.print(">>> " ++ fmt ++ " Then press a key.", args);
    // A terminal can send more than one character for a key.
    const settled = common.deadline(100_000);
    while (!settled.is_reached_by(hal.time.get_time_since_boot())) _ = try key(probe);
    while (try key(probe) == null) {}
}

/// The last key that has arrived, if any.
pub fn key(probe: *Probe) error{Disconnected}!?u8 {
    const generation = probe.console.device.get_configuration_generation();
    probe.poll();
    const serial = probe.console.serial() orelse return error.Disconnected;
    if (probe.console.device.get_configuration_generation() != generation) return error.Disconnected;
    var input: [16]u8 = undefined;
    return menu.last_key(input[0..serial.read(&input)]);
}
