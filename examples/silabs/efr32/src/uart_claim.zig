const mz = @import("microzig");

const tx = mz.board.pins[6];
const rx = mz.board.pins[7];
const Serial = mz.hal.uart.Uart(tx, rx, 115_200);

pub const microzig_options: mz.Options = .{ .hal = .{
    .reserve_board_console = false,
    .claims = &.{.{
        .owner = "application UART",
        .resources = mz.hal.uart.resources(.usart0, tx, rx),
    }},
} };

pub const panic = mz.panic;
pub const std_options = mz.std_options(.{});

comptime {
    mz.export_startup();
}

pub fn main() void {
    Serial.init(Serial.deadline_for(1)) catch @panic("UART initialization timed out");
}
