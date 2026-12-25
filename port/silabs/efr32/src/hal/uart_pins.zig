const gpio = @import("gpio.zig");

pub const Instance = enum { usart0, eusart0, eusart1 };

pub fn validate(comptime instance: Instance, comptime tx: gpio.Pin, comptime rx: gpio.Pin) void {
    tx.validate();
    rx.validate();
    // EFR32MG24 Data Sheet Table 6.7: USART0 and EUSART1 reach all four
    // ports, while EUSART0 RX and TX are routed only to ports A and B.
    if (comptime instance == .eusart0) {
        if (comptime tx.port == .c or tx.port == .d) @compileError("EUSART0 TX requires port A or B");
        if (comptime rx.port == .c or rx.port == .d) @compileError("EUSART0 RX requires port A or B");
    }
    if (comptime tx.port == rx.port and tx.index == rx.index) @compileError("UART needs distinct TX and RX pins");
}
