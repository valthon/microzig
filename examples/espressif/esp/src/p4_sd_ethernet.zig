const std = @import("std");
const microzig = @import("microzig");
const echo = @import("p4_ethernet_echo.zig");
const hal = microzig.hal;
const ReadBack = @import("sd_ethernet").ReadBack(struct {
    pub const Host = hal.sdmmc.Host;
    pub const Clock = echo.P4_Clock;
    pub fn init_host(_: Clock) Host {
        return .{};
    }
    pub fn now_ms(_: *Host) u64 {
        return hal.time.get_time_since_boot().to_us() / 1000;
    }
    pub fn clear_fault(_: *Host) void {}
    pub fn report_status(host: *Host) void {
        std.log.scoped(.sd_ethernet).err("SDHOST phase {t}", .{host.phase});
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
