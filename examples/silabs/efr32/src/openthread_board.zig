const mz = @import("microzig");
const hal = mz.hal;
const tx = mz.board.pins[12];
const rx = mz.board.pins[11];
pub const Serial = hal.uart_dma.DmaUart(.eusart0, tx, rx, .{});
pub const Radio = hal.ieee802154.Radio(.{});

pub fn options(comptime settings: bool) mz.Options {
    const claims = [_]hal.ownership.Claim{
        .{ .owner = "bridge", .resources = hal.uart_dma.resources(.eusart0, tx, rx, .{}) },
        hal.se.resources(),
        hal.radioaes.resources(),
        hal.flash.resources(),
    };
    return .{ .hal = .{
        .reserve_board_console = false,
        .radio = .{},
        .ieee802154_enhanced = true,
        .claims = claims[0..if (settings) 4 else 3],
    } };
}

pub fn entropy(bytes: []u8) error{EntropyUnavailable}!void {
    hal.se.random(bytes) catch return error.EntropyUnavailable;
}
