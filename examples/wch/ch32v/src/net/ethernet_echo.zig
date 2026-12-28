const microzig = @import("microzig");
const hal = microzig.hal;
const board = microzig.board;
const console = if (@import("config").usb_console) @import("usb_console.zig") else void;
const application = @import("ethernet_echo").App(struct {
    pub const Clock = hal.time.PolledClock;
    pub const Ethernet = hal.eth.Ethernet;
    pub const Queue = @import("uart_log_queue.zig").Queue;
    pub const usb_console = console;
    pub const checksum_offload = .{ .generate_ipv4 = true, .generate_tcp = true, .check_ipv4 = true, .check_tcp = true };
    pub fn init_clock() Clock {
        microzig.cpu.interrupt.disable_interrupts();
        return board.init();
    }
    pub fn setup_console() void {
        if (console != void) console.init() else board.uart_setup.apply(.{ .baud_rate = 115200 });
    }
    pub const chip_id = hal.eth.chip_id;
    pub const factory_mac = hal.eth.factory_mac;
    pub fn init_ethernet(eth: *Ethernet, clock: Clock, address: [6]u8) !void {
        try eth.init(clock, address);
    }
    pub fn set_link_led(off: bool) void {
        board.link_led.put(@intFromBool(off));
    }
    pub fn set_activity_led(off: bool) void {
        board.activity_led.put(@intFromBool(off));
    }
    pub fn drain(queue: *Queue, clock: Clock) void {
        if (console != void) {
            // Lines go to the session open when they are sent; bytes left for a session
            // that has since ended are dropped, not sent to the next one.
            console.poll(clock.now_ms());
            log_owner.drain(queue);
        } else queue.drain(board.uart_setup.instance);
    }
});
var log_owner: if (console != void) console.QueueOwner else struct {} = .{};
pub const panic = application.panic;
pub const std_options = application.std_options;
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
