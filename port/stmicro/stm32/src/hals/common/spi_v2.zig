const std = @import("std");
const microzig = @import("microzig");
const enums = @import("enums.zig");

const hal = microzig.hal;
const Digital_IO = microzig.drivers.base.Digital_IO;
const spi_v2 = microzig.chip.types.peripherals.spi_v2;
const SPI_Peripheral = spi_v2.SPI;
pub const Instances = enums.SPI_Type;
const Error = error{
    MissingGpioPin,
    /// Even the largest divider gives a clock above `max_frequency`.
    FrequencyTooLow,
    /// The transfers move single bytes, so a frame has at most 8 bits.
    UnsupportedDataSize,
} || Digital_IO.SetDirError || Digital_IO.SetBiasError || Digital_IO.WriteError || Digital_IO.ReadError;

const ChipSelect = enum {
    /// The peripheral drives its NSS pin low from `apply` on, and does not raise it between transfers
    /// (RM0316 30.5.5). For a device that needs an edge for each transfer, use `GPIO`.
    NSS,
    /// The driver holds the given pin low during each transfer.
    GPIO,
};

pub const Config = struct {
    phase: spi_v2.CPHA = .FirstEdge,
    polarity: spi_v2.CPOL = .IdleLow,
    chip_select: ChipSelect = .NSS,
    frame_format: spi_v2.LSBFIRST = .MSBFirst,
    data_size: spi_v2.DS = .Bits8,
    max_frequency: u32,
};

pub const SPI = Spi(SPI_Peripheral);

fn Spi(comptime Peripheral: type) type {
    return struct {
        const Self = @This();

        instance: Instances,
        spi: *volatile Peripheral,
        nss: ?*Digital_IO,

        pub fn apply(self: *const Self, config: Config) Error!void {
            if (@backingInt(config.data_size) > @backingInt(spi_v2.DS.Bits8)) return Error.UnsupportedDataSize;
            if (config.max_frequency == 0) return Error.FrequencyTooLow;

            const clk = switch (self.instance) {
                inline else => |instance| hal.rcc.get_clock(enums.to_peripheral(instance)),
            };

            const divider = (clk - 1) / config.max_frequency + 1;

            const br: spi_v2.BR = switch (divider) {
                0...2 => .Div2,
                3...4 => .Div4,
                5...8 => .Div8,
                9...16 => .Div16,
                17...32 => .Div32,
                33...64 => .Div64,
                65...128 => .Div128,
                129...256 => .Div256,
                else => return Error.FrequencyTooLow,
            };

            self.spi.CR1.raw = 0; // Disable SPI end clear configs before configuration
            self.spi.CR1.modify(.{
                .CPOL = config.polarity,
                .CPHA = config.phase,
                .LSBFIRST = config.frame_format,
                .BR = br,
                .MSTR = spi_v2.MSTR.Master,
            });

            self.spi.CR2.modify(.{
                .DS = config.data_size,
                .SSOE = 1,
                .FRXTH = .Quarter,
            });

            // for now we only support master mode
            switch (config.chip_select) {
                .GPIO => {
                    if (self.nss) |nss| {
                        try nss.set_direction(.output);
                        try nss.set_bias(null);
                        try nss.write(.high);
                    } else {
                        return Error.MissingGpioPin;
                    }
                    self.spi.CR1.modify(.{ .SSM = 1, .SSI = 1 }); // Enable software slave management
                    self.spi.CR2.modify(.{ .SSOE = 0 }); // output disable for NSS pin
                },
                .NSS => {
                    self.spi.CR1.modify(.{ .SSM = 0, .SSI = 0 }); // Disable software slave management
                    self.spi.CR2.modify(.{ .SSOE = 1 }); // output enable for NSS pin
                },
            }

            self.spi.CR1.modify(.{ .SPE = 1 }); // Enable SPI
        }

        fn check_tx(self: *const Self) bool {
            return self.spi.SR.read().TXE != 0;
        }

        fn check_rx(self: *const Self) bool {
            return self.spi.SR.read().RXNE != 0;
        }

        fn busy_wait(self: *const Self) void {
            while (self.spi.SR.read().BSY != 0) {}
        }

        fn software_nss(self: *const Self) ?*Digital_IO {
            // RM0316 §30.5.5, NSS pin management. SSM selects software NSS.
            return if (self.spi.CR1.read().SSM == 1) self.nss else null;
        }

        pub fn write_blocking(self: *const Self, out: []const u8) Error!void {
            const pin = self.software_nss();
            if (pin) |nss| {
                try nss.write(.low);
            }
            defer if (pin) |nss| {
                nss.write(.high) catch {
                    @panic("NSS pin can not unselect chip");
                };
            };

            for (out) |byte| {
                self.spi.DR8 = byte;
                while (!self.check_tx()) {}
            }

            // Empting the read fifo
            while (self.check_rx()) {
                std.mem.doNotOptimizeAway(self.spi.DR8);
            }

            self.busy_wait();
        }

        /// Sends `out`, then receives `in` while it sends zeros. What arrives during `out` is dropped.
        /// Needs both data lines: 3-wire mode and data bursts are not supported.
        pub fn transceive_blocking(self: *const Self, out: []const u8, in: []u8) Error!void {
            const pin = self.software_nss();
            if (pin) |nss| {
                try nss.write(.low);
            }
            defer if (pin) |nss| {
                nss.write(.high) catch {
                    @panic("NSS pin can not unselect chip");
                };
            };
            const total = out.len + in.len;
            if (total == 0) return;

            //  Let's purge the RX fifo
            while (self.check_rx()) {
                std.mem.doNotOptimizeAway(self.spi.DR8);
            }

            // Writing one byte ahead of the reads keeps the clock running.
            self.spi.DR8 = if (out.len > 0) out[0] else 0;
            for (0..total) |at| {
                const next = at + 1;
                if (next < total) {
                    while (!self.check_tx()) {}
                    self.spi.DR8 = if (next < out.len) out[next] else 0;
                }
                while (!self.check_rx()) {}
                const byte = self.spi.DR8;
                if (at >= out.len) in[at - out.len] = byte;
            }

            self.busy_wait();
        }

        pub fn init(comptime spi_inst: Instances, nss: ?*Digital_IO) Self {
            hal.rcc.enable_clock(enums.to_peripheral(spi_inst));
            return .{ .spi = enums.get_regs(Peripheral, spi_inst), .instance = spi_inst, .nss = nss };
        }
    };
}

test "the SPI clock stays at or below the wanted frequency" {
    var regs = std.mem.zeroes(SPI_Peripheral);
    const spi: SPI = .{ .instance = .SPI1, .spi = &regs, .nss = null };
    try spi.apply(.{ .max_frequency = 1_000_000 });
    // 48 MHz / 64 = 750 kHz.
    try std.testing.expectEqual(.Div64, regs.CR1.read().BR);
    try std.testing.expectEqual(1, regs.CR1.read().SPE);
    // The slowest clock is 48 MHz / 256 = 187.5 kHz.
    try spi.apply(.{ .max_frequency = 187_500 });
    try std.testing.expectEqual(.Div256, regs.CR1.read().BR);
    try std.testing.expectError(error.FrequencyTooLow, spi.apply(.{ .max_frequency = 187_499 }));
    try std.testing.expectError(error.FrequencyTooLow, spi.apply(.{ .max_frequency = 0 }));
}

test "frames of more than 8 bits are refused before the peripheral changes" {
    var regs = std.mem.zeroes(SPI_Peripheral);
    const spi: SPI = .{ .instance = .SPI1, .spi = &regs, .nss = null };
    try std.testing.expectError(error.UnsupportedDataSize, spi.apply(.{ .data_size = .Bits9, .max_frequency = 1_000_000 }));
    try std.testing.expectEqual(0, regs.CR1.raw);
    try spi.apply(.{ .data_size = .Bits4, .max_frequency = 1_000_000 });
    try std.testing.expectEqual(.Bits4, regs.CR2.read().DS);
}

test "a transfer clocks as many bytes as it sends and receives" {
    const total = 5;
    const Status = @FieldType(SPI_Peripheral, "SR").underlying_type;
    const Peripheral = struct {
        CR1: @FieldType(SPI_Peripheral, "CR1") = .{ .raw = 0 },
        SR: StatusRegister = .{},
        DR8: u8 = idle,

        // Answers are idle + 1, idle + 2 and so on. The driver sends none of these values.
        const Self = @This();
        const idle = 0xA0;
        const StatusRegister = struct {
            sent: [8]u8 = undefined,
            sent_count: usize = 0,
            received: u8 = 0,

            fn read(self: *volatile @This()) Status {
                const spi: *volatile Self = @alignCast(@fieldParentPtr("SR", self));
                if (spi.DR8 != idle + self.received) {
                    self.sent[self.sent_count] = spi.DR8;
                    self.sent_count += 1;
                }
                const under_way = self.sent_count - self.received;
                // The receiver answers late, so that a driver may send one byte ahead.
                const answer = under_way == 2 or (under_way == 1 and self.sent_count >= total);
                if (answer) self.received += 1;
                spi.DR8 = idle + self.received;
                return std.mem.zeroInit(Status, .{ .TXE = 1, .RXNE = @intFromBool(answer) });
            }
        };
    };
    var regs: Peripheral = .{};
    const spi: Spi(Peripheral) = .{ .instance = undefined, .spi = &regs, .nss = null };
    var input: [3]u8 = undefined;
    try spi.transceive_blocking("xy", &input);
    try std.testing.expectEqualSlices(u8, "xy\x00\x00\x00", regs.SR.sent[0..regs.SR.sent_count]);
    try std.testing.expectEqualSlices(u8, &.{ 0xA3, 0xA4, 0xA5 }, &input);
}

test "blocking SPI transfers toggle a supplied GPIO only in software NSS mode" {
    const Status = @FieldType(SPI_Peripheral, "SR").underlying_type;
    const Peripheral = struct {
        CR1: @FieldType(SPI_Peripheral, "CR1") = .{ .raw = 0 },
        SR: StatusRegister,
        DR8: u8 = 0,

        const StatusRegister = struct {
            reads: usize = 0,
            rx_after: usize,

            fn read(self: *volatile @This()) Status {
                self.reads += 1;
                if (self.reads > 8) @panic("unexpected SPI status poll");
                return std.mem.zeroInit(Status, .{
                    .TXE = 1,
                    .RXNE = @intFromBool(self.reads >= self.rx_after),
                });
            }
        };
    };
    const Fake_GPIO = struct {
        writes: [2]Digital_IO.State = undefined,
        count: usize = 0,

        fn write(ctx: *anyopaque, value: Digital_IO.State) Digital_IO.WriteError!void {
            const gpio: *@This() = @ptrCast(@alignCast(ctx));
            gpio.writes[gpio.count] = value;
            gpio.count += 1;
        }

        const vtable: Digital_IO.VTable = .{
            .set_direction_fn = undefined,
            .set_bias_fn = undefined,
            .write_fn = write,
            .read_fn = undefined,
        };
    };

    for ([_]u1{ 0, 1 }) |ssm| {
        const expected: []const Digital_IO.State = if (ssm == 1) &.{ .low, .high } else &.{};
        var gpio: Fake_GPIO = .{};
        var pin: Digital_IO = .{ .ptr = &gpio, .vtable = &Fake_GPIO.vtable };
        var regs: Peripheral = .{ .SR = .{ .rx_after = std.math.maxInt(usize) } };
        regs.CR1.modify(.{ .SSM = ssm });
        const spi: Spi(Peripheral) = .{ .instance = undefined, .spi = &regs, .nss = &pin };

        try spi.write_blocking("x");
        try std.testing.expectEqualSlices(Digital_IO.State, expected, gpio.writes[0..gpio.count]);

        gpio.count = 0;
        // The FIFO starts empty and receives data after the first write.
        regs.SR = .{ .rx_after = 2 };
        var input: [1]u8 = undefined;
        try spi.transceive_blocking("x", &input);
        try std.testing.expectEqualSlices(Digital_IO.State, expected, gpio.writes[0..gpio.count]);
    }
}
