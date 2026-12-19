const microzig = @import("microzig");
const hal = microzig.hal;
pub const P4_Clock = struct {
    pub fn now_ms(_: @This()) u64 {
        return hal.time.get_time_since_boot().to_us() / 1000;
    }
};
const application = @import("ethernet_echo").App(struct {
    pub const Clock = P4_Clock;
    pub const Ethernet = hal.emac.Emac;
    // USB Serial/JTAG owns its own bounded log queue.
    pub const Queue = struct {
        dropped: u32 = 0,
        pub fn enqueue(_: *@This(), _: []const u8) void {}
    };
    pub const usb_console = void;
    pub const checksum_offload = .{ .generate_ipv4 = false, .generate_tcp = false, .check_ipv4 = true, .check_tcp = true };
    pub fn init_clock() Clock {
        hal.init();
        return .{};
    }
    pub fn setup_console() void {
        microzig.board.console.init() catch |err| @panic(@errorName(err));
    }
    pub fn chip_id() u32 {
        const rev = hal.efuse.revision();
        return (@as(u32, rev.major) << 8) | rev.minor;
    }
    pub const factory_mac = hal.efuse.read_mac;
    pub fn init_ethernet(eth: *Ethernet, _: Clock, address: [6]u8) !void {
        try eth.init(address);
    }
    pub fn set_link_led(_: bool) void {}
    pub fn set_activity_led(_: bool) void {}
    pub fn drain(_: *Queue, _: Clock) void {}
});
pub const panic = microzig.panic;
pub const std_options = microzig.std_options(.{ .logFn = microzig.board.console.logger.log, .log_level = .info });
pub const init = application.init;
pub const main = application.main;
pub const main_with = application.main_with;
export fn lwip_sys_now() u32 {
    return application.lwip_sys_now();
}
export fn lwip_rand() u32 {
    return application.lwip_rand();
}
comptime {
    _ = microzig.export_startup();
}
