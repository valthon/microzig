//! Register model for the ESP SPI tests: every transfer completes at once and
//! MISO reads back the inverse of what MOSI sent.
const std = @import("std");

pub const config = .{ .chip_name = "ESP32-C3" };
pub const utilities = @import("core-utilities");

pub const chip = struct {
    pub const types = struct {
        pub const peripherals = struct {
            pub const SPI2 = extern struct {
                CMD: Command,
                USER: Register(struct {
                    DOUTDIN: u1,
                    SIO: u1,
                    USR_COMMAND: u1,
                    USR_ADDR: u1,
                    USR_DUMMY: u1,
                    USR_MOSI: u1,
                    USR_MISO: u1,
                    FWRITE_DUAL: u1,
                    FWRITE_QUAD: u1,
                }),
                CTRL: Register(struct {
                    FCMD_DUAL: u1,
                    FCMD_QUAD: u1,
                    FADDR_DUAL: u1,
                    FADDR_QUAD: u1,
                    FREAD_DUAL: u1,
                    FREAD_QUAD: u1,
                }),
                MS_DLEN: Length,
                DMA_CONF: Register(struct { RX_AFIFO_RST: u1, BUF_AFIFO_RST: u1, DMA_AFIFO_RST: u1 }),
                DMA_INT_CLR: Register(struct { TRANS_DONE_INT_CLR: u1 }),
                DMA_INT_RAW: Done,
                W0: [16]u32,
            };
        };
    };
    pub const peripherals = struct {
        pub const SPI2: *volatile types.peripherals.SPI2 = &spi_test.registers;
    };
};

pub const spi_test = struct {
    var registers: chip.types.peripherals.SPI2 = undefined;
    var bits: [8]u32 = undefined;
    var count: usize = 0;

    pub fn reset() void {
        registers = std.mem.zeroes(chip.types.peripherals.SPI2);
        count = 0;
    }

    /// The bit length of every transfer since the reset, in order.
    pub fn transfers() []const u32 {
        return bits[0..count];
    }
};

const Command = extern struct {
    const Fields = struct { UPDATE: u1, USR: u1 };

    unused: u32,

    pub fn read(_: *volatile Command) Fields {
        return .{ .UPDATE = 0, .USR = 0 };
    }

    pub fn write(_: *volatile Command, value: Fields) void {
        if (value.USR == 0) return;
        const registers = &spi_test.registers;
        spi_test.bits[spi_test.count] = registers.MS_DLEN.raw + 1;
        spi_test.count += 1;
        for (&registers.W0) |*word| word.* = ~word.*;
    }
};

const Length = extern struct {
    raw: u32,

    pub fn write_raw(self: *volatile Length, value: u32) void {
        self.raw = value;
    }
};

const Done = extern struct {
    unused: u32,

    pub fn read(_: *volatile Done) struct { TRANS_DONE_INT_RAW: u1 } {
        return .{ .TRANS_DONE_INT_RAW = 1 };
    }
};

fn Register(comptime Fields: type) type {
    return extern struct {
        unused: u32,

        pub fn read(_: *volatile @This()) Fields {
            return std.mem.zeroes(Fields);
        }

        pub fn write(_: *volatile @This(), _: Fields) void {}
    };
}
