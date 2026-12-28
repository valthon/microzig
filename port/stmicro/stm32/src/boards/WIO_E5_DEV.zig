//! Seeed Studio Wio-E5 Development Kit: a Wio-E5-HF module (STM32WLE5JC) on a carrier board.
//! Pins follow Seeed's schematic "LoRa-E5 Dev Board v1.0".

const microzig = @import("microzig");
const hal = microzig.hal;
const sx126x = microzig.drivers.wireless.sx126x;

comptime {
    // An ELF note that names the board. It takes no flash. The host tool of the serial loader refuses
    // a file without it.
    asm (
        \\.section .note.microzig.board, "", %note
        \\.balign 4
        \\.long 2f - 1f
        \\.long 4f - 3f
        \\.long 1
        \\1: .asciz "MicroZig"
        \\2: .balign 4
        \\3: .ascii "wio_e5_dev"
        \\4: .balign 4
        \\.previous
    );
}

/// The module has a 32.768 kHz crystal.
pub const clocks: hal.rcc.Config = .{ .lse = .MediumLow };

const input: hal.pins.Mode = .{ .input = .{ .resistor = .PullUp } };
const output: hal.pins.Mode = .{ .output = .{ .resistor = .Floating, .o_type = .PushPull } };

pub const pins_config: hal.pins.GlobalConfiguration = .{
    .GPIOA = .{
        // Button K1, low when pressed. Through jumper J14.
        .PIN0 = .{ .name = "user_button", .mode = input },
        // High turns on the 3V3 rail: sensor, I2C pull-ups, RS-485 and the Grove ports. J15.
        .PIN9 = .{ .name = "enable_3v3", .mode = output },
    },
    .GPIOB = .{
        // Lit when low. J16.
        .PIN5 = .{ .name = "led", .mode = output },
        // High turns on the 5V rail on the headers. J6.
        .PIN10 = .{ .name = "enable_5v", .mode = output },
        // Button K3, low when pressed. Also SPI2_SCK.
        .PIN13 = .{ .name = "boot_button", .mode = input },
    },
};

/// Sets up the pins, with the LED off, the 3V3 rail on and the 5V rail off.
pub fn init() hal.pins.Pins(pins_config) {
    const pins = pins_config.apply();
    pins.led.high();
    pins.enable_3v3.high();
    pins.enable_5v.low();
    return pins;
}

/// The USB serial port, and the Grove UART. Far from room temperature the CPU clock can be too
/// inexact for a UART until `hal.rcc.lock_msi_to_lse`.
pub const Console = hal.uart.Uart(.USART1);
pub const console_logger = hal.uart.Logger(.USART1);

pub fn init_console(config: hal.uart.Config) hal.uart.ConfigError!Console {
    _ = (hal.pins.GlobalConfiguration{ .GPIOB = .{
        .PIN7 = .{ .mode = .{ .alternate_function = .{ .afr = .AF7, .resistor = .PullUp } } },
    } }).apply();
    const console: Console = try .init(config);
    // The transmit pin comes last: a USART that is off pulls its pin low, and the host reads a byte.
    _ = (hal.pins.GlobalConfiguration{ .GPIOB = .{
        .PIN6 = .{ .mode = .{ .alternate_function = .{ .afr = .AF7 } } },
    } }).apply();
    return console;
}

/// The Grove I2C ports and the LM75A temperature sensor at 0x48. Needs the 3V3 rail.
pub fn init_i2c() hal.i2c.ConfigError!hal.i2c.I2C_Device {
    const pin: hal.pins.Pin.Configuration = .{
        .mode = .{ .alternate_function = .{ .afr = .AF4, .o_type = .OpenDrain } },
    };
    _ = (hal.pins.GlobalConfiguration{
        .GPIOA = .{ .PIN15 = pin },
        .GPIOB = .{ .PIN15 = pin },
    }).apply();
    const device = try hal.i2c.I2C_Device.init(.I2C2);
    device.apply();
    return device;
}

/// The LoRa radio: `var radio: board.Radio = .{ .connection = .{} };`. Fit an antenna before it transmits.
pub const Radio = sx126x.SX126x(hal.subghz.Connection(RadioParts));

const RadioParts = struct {
    pub const options: sx126x.Options = .{
        .tcxo_voltage = .v1_7,
        .tcxo_startup = .from_ms(5),
        .regulator = .step_down,
        // From EU868 to US915 and AU915, which Seeed lists for the board.
        .lowest_hz = 863_000_000,
        .highest_hz = 928_000_000,
    };

    /// The module's antenna switch. Both low is off.
    const switch_config: hal.pins.GlobalConfiguration = .{ .GPIOA = .{
        .PIN4 = .{ .name = "receive", .mode = output },
        .PIN5 = .{ .name = "transmit", .mode = output },
    } };
    /// Set by `init_antenna`, which every driver calls first.
    var switch_pins: hal.pins.Pins(switch_config) = undefined;

    pub fn init_antenna() void {
        switch_pins = switch_config.apply();
        set_antenna(.off);
    }

    pub fn set_antenna(antenna: sx126x.Antenna) void {
        switch_pins.receive.low();
        switch_pins.transmit.low();
        switch (antenna) {
            .off => {},
            .receive => switch_pins.receive.high(),
            .transmit => switch_pins.transmit.high(),
        }
    }
};
