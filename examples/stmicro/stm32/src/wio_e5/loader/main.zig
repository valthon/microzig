//! The resident serial loader for the Wio-E5 Development Kit, in the first 8 KB of the flash.
//! docs/design/stm32wle5-serial-loader.md describes it, upload.py is its host side.
//!
//! It runs at the 4 MHz of a reset, with HSI16 for the USART alone, and uses no interrupt.

const std = @import("std");
const microzig = @import("microzig");
const hal = microzig.hal;
const board = microzig.board;
const protocol = @import("protocol.zig");

const peripherals = microzig.chip.peripherals;
const scb = microzig.cpu.peripherals.scb;
const systick = microzig.cpu.peripherals.systick;
const usart = peripherals.USART1;
const Pins = hal.pins.GlobalConfiguration;

/// Nothing may stop the loader from listening again.
pub const panic = std.debug.FullPanic(struct {
    fn reset(_: []const u8, _: ?usize) noreturn {
        hal.reset();
    }
}.reset);

pub const microzig_options: microzig.Options = .{
    .hal = .{ .clocks = .{ .msi = .Range4M } },
    // A guard region would still be there when the image runs.
    .cpu = .{ .stack_protection = false },
    .interrupts = .{
        // An uncorrectable error in the flash, for one.
        .NMI = .{ .c = on_fault },
        .HardFault = .{ .c = on_fault },
        .MemManageFault = .{ .c = on_fault },
        .BusFault = .{ .c = on_fault },
        .UsageFault = .{ .c = on_fault },
    },
};

comptime {
    _ = microzig.export_startup();
}

fn on_fault() callconv(.c) void {
    hal.reset();
}

/// Instead of `hal.init`, which would change the clock and clear the reset flags the image wants to see.
/// SysTick counts 24 bits down, without its interrupt.
pub fn init() void {
    systick.LOAD.write(.{ .RELOAD = 0xFFFFFF });
    systick.VAL.raw = 0;
    systick.CTRL.write(.{ .COUNTFLAG = 0, .CLKSOURCE = 1, .TICKINT = 0, .ENABLE = 1 });
}

pub fn main() void {
    // A wake from Standby is not a reset: the clock may be another one, and the radio may be running.
    if (peripherals.PWR.EXTSCR.read().C1SBF == 1) {
        peripherals.PWR.EXTSCR.modify(.{ .C1CSSF = 1 });
        for (0..10_000) |_| if (peripherals.PWR.EXTSCR.read().C1SBF == 0) break;
        hal.reset();
    }

    start_serial_clock();
    var hardware: Hardware = .{ .console = start_receiver() };
    switch (protocol.run(&hardware)) {
        .reset => hal.reset(),
        .start_image => start_image(hardware.console),
    }
}

const Hardware = struct {
    console: board.Console,
    elapsed: u32 = 0,
    last: u24 = 0,

    pub const ticks_per_ms = hal.rcc.hclk_hz / 1000;

    /// Has to be called once in four seconds, except where no limit runs.
    pub fn now(self: *Hardware) u32 {
        const current = systick.VAL.read().CURRENT;
        self.elapsed +%= self.last -% current;
        self.last = current;
        return self.elapsed;
    }

    pub fn receive(self: *Hardware) hal.uart.ReadError!?u8 {
        return self.console.read();
    }

    pub fn restart_receiver(self: *Hardware) void {
        self.console = start_receiver();
    }

    pub fn send(self: *Hardware, byte: u8) void {
        self.console.write(&.{byte}) catch hal.reset();
    }

    pub fn read(_: *Hardware, address: u32) u8 {
        return @as(*const volatile u8, @ptrFromInt(address)).*;
    }

    pub fn erase_page(_: *Hardware, page: u7) bool {
        hal.flash.erase_page(page) catch return false;
        return true;
    }

    pub fn write(_: *Hardware, address: u32, value: [2]u32) bool {
        hal.flash.write(address, value) catch return false;
        return true;
    }
};

/// At 115200 baud a bit has 139 periods of HSI16. The 35 of the CPU clock are too few to measure and to
/// divide the speed with.
fn start_serial_clock() void {
    peripherals.RCC.CR.modify(.{ .HSION = 1 });
    for (0..10_000) |_| {
        if (peripherals.RCC.CR.read().HSIRDY == 1) break;
    } else hal.reset();
    // HSI16.
    peripherals.RCC.CCIPR.modify(.{ .USART1SEL = 2 });
}

/// The USART measures the speed of the next byte, if that is 0x7F (RM 33.5.9).
fn start_receiver() board.Console {
    // A USART that is off pulls its transmit pin low, which the host takes for a byte. So that pin
    // comes last, and goes first when the measurement starts again.
    _ = (Pins{ .GPIOB = .{ .PIN6 = .{ .mode = .{ .input = .{ .resistor = .PullUp } } } } }).apply();
    reset_usart();
    _ = (Pins{ .GPIOB = .{ .PIN7 = .{ .mode = .{ .alternate_function = .{ .afr = .AF7, .resistor = .PullUp } } } } }).apply();
    const console: board.Console = board.Console.init(.{ .parity = .even }) catch unreachable;
    usart.CR1.modify(.{ .UE = 0 });
    usart.CR2.modify(.{ .ABRMOD = .Frame7F, .ABREN = 1 });
    usart.CR1.modify(.{ .UE = 1 });
    for (0..10_000) |_| {
        const status = usart.ISR.read();
        if (status.TEACK == 1 and status.REACK == 1) break;
    } else hal.reset();
    _ = (Pins{ .GPIOB = .{ .PIN6 = .{ .mode = .{ .alternate_function = .{ .afr = .AF7 } } } } }).apply();
    return console;
}

fn reset_usart() void {
    peripherals.RCC.APB2RSTR.modify(.{ .USART1RST = 1 });
    peripherals.RCC.APB2RSTR.modify(.{ .USART1RST = 0 });
}

/// Leaves everything but the vector table as after a reset.
fn start_image(console: board.Console) noreturn {
    console.flush() catch {};
    peripherals.RCC.AHB2RSTR.modify(.{ .GPIOBRST = 1 });
    peripherals.RCC.AHB2RSTR.modify(.{ .GPIOBRST = 0 });
    reset_usart();
    hal.rcc.disable_clock(.USART1);
    peripherals.RCC.CCIPR.modify(.{ .USART1SEL = 0 });
    peripherals.RCC.CR.modify(.{ .HSION = 0 });
    hal.rcc.disable_clock(.GPIOB);
    systick.CTRL.raw = 0;
    systick.LOAD.raw = 0;
    systick.VAL.raw = 0;
    // MicroZig's startup code has turned these on.
    scb.SHCSR.modify(.{ .MEMFAULTENA = 0, .BUSFAULTENA = 0, .USGFAULTENA = 0 });

    const vectors: *const volatile [2]u32 = @ptrFromInt(protocol.image_start);
    const stack_pointer = vectors[0];
    const entry = vectors[1];
    scb.VTOR = protocol.image_start;
    asm volatile (
        \\dsb
        \\isb
        \\msr msp, %[stack_pointer]
        \\bx %[entry]
        :
        : [stack_pointer] "r" (stack_pointer),
          [entry] "r" (entry),
    );
    unreachable;
}
