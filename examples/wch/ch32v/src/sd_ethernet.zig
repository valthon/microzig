const microzig = @import("microzig");
const echo = @import("net/ethernet_echo.zig");
const hal = microzig.hal;
const ReadBack = @import("sd_ethernet").ReadBack(struct {
    pub const Host = hal.sdio.Host;
    pub const Clock = hal.time.PolledClock;
    pub fn init_host(clock: Clock) Host {
        // Ethernet enabled ETHMACEN; use the board's alternate-route wires.
        return .{ .clock = clock, .data_pins = .pb14_pb15 };
    }
    pub fn now_ms(host: *Host) u64 {
        return host.clock.now_ms();
    }
    pub fn clear_fault(host: *Host) void {
        host.clear_fault();
    }
    pub fn report_status(host: *Host) void {
        @import("sd_status_log.zig").report(.sd_ethernet, host.flags);
    }
});
pub const panic = echo.panic;
pub const std_options = echo.std_options;
pub const init = echo.init;
comptime {
    _ = microzig.export_startup();
}
pub fn main() noreturn {
    echo.main_with(ReadBack);
}
