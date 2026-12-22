const microzig = @import("microzig");
const board = microzig.board;

pub const panic = microzig.panic;
pub const std_options = microzig.std_options(.{});

comptime {
    _ = microzig.export_startup();
}

pub fn main() void {
    board.init();
    while (true) {
        // An image before this one, usb_cdc for example, can have left a watchdog running.
        board.feed_bootloader_fallback();
        board.led1.toggle();
        microzig.hal.time.sleep_ms(500);
    }
}
