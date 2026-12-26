//! Reads the identity and the first bytes of the Circuit Playground Express's flash chip, and writes a text to a
//! spare sector and erases it again. Pad A7 sends what it finds at 115200 baud, and the red LED lights at the end if
//! all went well.
const std = @import("std");
const microzig = @import("microzig");
const hal = microzig.hal;
const board = microzig.board;
const SPI_NOR = microzig.drivers.storage.SPI_NOR;

const UART = hal.uart.Port(.{ .sercom = 4, .tx = board.uart_tx, .rx = board.uart_rx });
const Bus = hal.spi.Bus(.{
    .sercom = 3,
    .sck = board.flash_sck,
    .mosi = board.flash_mosi,
    .miso = board.flash_miso,
});

pub const panic = microzig.panic;
pub const std_options = microzig.std_options(.{ .logFn = UART.log });
pub const microzig_options: microzig.Options = .{ .interrupts = .{
    .DMAC = .{ .c = hal.dmac.interrupt },
    .SERCOM4 = .{ .c = UART.interrupt },
} };
comptime {
    _ = microzig.export_startup();
}

pub fn main() !void {
    board.red_led.set_direction(.out);
    try UART.init();
    if (run()) |_| board.red_led.put(1) else |err| std.log.err("{t}", .{err});
    while (true) hal.time.sleep_ms(1000);
}

fn run() !void {
    // Deselects the chip before the bus moves its clock.
    var device: hal.drivers.SPI_Device(Bus) = .init(board.flash_cs);
    try Bus.init();
    var clock: hal.drivers.ClockDevice = .{};
    const flash: SPI_NOR = try .init(device.datagram_device(), clock.clock_device());
    std.log.info("maker {x:0>2}, type {x:0>2}, {d} KiB", .{ flash.identity.manufacturer, flash.identity.memory_type, flash.size / 1024 });

    var start: [16]u8 = undefined;
    try flash.read(0, &start);
    std.log.info("first bytes: {x}", .{&start});

    // The chip can hold files, so only a sector without data will do.
    const sector = try find_blank_sector(flash) orelse {
        std.log.info("no spare sector", .{});
        return;
    };
    const text = "a text of the flash example";
    try flash.write(sector, text);
    var read_back: [text.len]u8 = undefined;
    try flash.read(sector, &read_back);
    try flash.erase_sector(sector);
    std.log.info("sector {x}: {s}", .{ sector, &read_back });
    if (!std.mem.eql(u8, text, &read_back)) return error.WrongData;
}

/// The last one. Looks at the whole chip if there is none, which takes a few seconds.
fn find_blank_sector(flash: SPI_NOR) !?u32 {
    var sector = flash.size;
    next: while (sector > 0) {
        sector -= SPI_NOR.sector_size;
        var at: u32 = 0;
        while (at < SPI_NOR.sector_size) : (at += 256) {
            var part: [256]u8 = undefined;
            try flash.read(sector + at, &part);
            if (!std.mem.allEqual(u8, &part, 0xff)) continue :next;
        }
        return sector;
    }
    return null;
}
