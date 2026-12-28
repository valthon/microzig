//! CYW43 3-wire SPI driver build on PIO
//! Code based on embassy cyw43-pio driver https://github.com/embassy-rs/embassy/tree/main/cyw43-pio (last commit: d41eeea)
const std = @import("std");
const microzig = @import("microzig");
const hal = @import("../hal.zig");

const CYW43_SPI = microzig.drivers.wireless.CYW43_SPI;

const cyw43spi_program = blk: {
    @setEvalBranchQuota(5000);
    break :blk hal.pio.assemble(
        \\.program cyw43spi
        \\.side_set 1
        \\
        \\.wrap_target
        \\
        \\; write out x-1 bits
        \\lp:
        \\out pins, 1    side 0
        \\jmp x-- lp     side 1
        \\
        \\; switch directions
        \\set pindirs, 0 side 0
        \\nop            side 0
        \\
        \\; read in y-1 bits
        \\lp2:
        \\in pins, 1     side 1
        \\jmp y-- lp2    side 0
        \\
        \\; wait for event and irq host
        \\wait 1 pin 0   side 0
        \\irq 0          side 0
        \\
        \\.wrap
    , .{}).get_program_by_name("cyw43spi");
};

pub const CYW43_PIO_SPI_Config = struct {
    pio: hal.pio.PIO,
    cs_pin: hal.gpio.Pin,
    io_pin: hal.gpio.Pin,
    clk_pin: hal.gpio.Pin,
};

pub fn init(config: CYW43_PIO_SPI_Config) !CYW43_PIO_SPI {
    // Everything that can fail comes first: a failed init must not take the pins from their user.
    const sm, const offset = try claim_and_start(config.pio, config.io_pin, config.clk_pin);

    // Chip select pin setup
    config.cs_pin.set_function(.sio);
    config.cs_pin.set_direction(.out);
    config.cs_pin.put(1);

    // IO pin setup
    config.pio.gpio_init(config.io_pin);
    config.io_pin.set_output_disabled(false);
    config.io_pin.set_pull(.disabled);
    config.io_pin.set_schmitt_trigger_enabled(true);
    config.io_pin.set_drive_strength(.@"12mA");
    config.io_pin.set_slew_rate(.fast);

    // Clock pin setup
    config.pio.gpio_init(config.clk_pin);
    config.clk_pin.set_output_disabled(false);
    config.clk_pin.set_drive_strength(.@"12mA");
    config.clk_pin.set_slew_rate(.fast);

    return .{
        .pio = config.pio,
        .sm = sm,
        .offset = offset,
        .cs_pin = config.cs_pin,
        .io_pin = config.io_pin,
        .clk_pin = config.clk_pin,
    };
}

/// On an error, the state machines, instruction memory and input synchronizers of `pio` are as
/// before the call.
/// `pio` is generic so that a host test can fail each step.
fn claim_and_start(pio: anytype, io_pin: hal.gpio.Pin, clk_pin: hal.gpio.Pin) !struct { hal.pio.StateMachine, u5 } {
    const sm = try pio.claim_unused_state_machine();
    errdefer pio.unclaim(sm);

    const offset = try pio.sm_load_and_start_program(sm, cyw43spi_program, hal.pio.LoadAndStartProgramOptions{
        // Default max value from pico-sdk 62.5Mhz
        .clkdiv = .from_float(2.0),
        .pin_mappings = .{
            .out = .single(io_pin),
            .set = .single(io_pin),
            .side_set = .single(clk_pin),
            .in_base = io_pin,
        },
        .shift = .{
            .out_shiftdir = .left,
            .in_shiftdir = .left,
            .autopull = true,
            .autopush = true,
        },
    });
    errdefer unload(pio, sm, offset);

    try pio.sm_set_pindir(sm, clk_pin, 1, .out);
    try pio.sm_set_pindir(sm, io_pin, 1, .out);

    try pio.sm_set_pin(sm, clk_pin, 1, 0);
    try pio.sm_set_pin(sm, io_pin, 1, 0);

    // Shared by all state machines, so set it only when nothing can fail any more.
    try pio.set_input_sync_bypass(io_pin);

    return .{ sm, offset };
}

fn unload(pio: anytype, sm: hal.pio.StateMachine, offset: u5) void {
    pio.sm_set_enabled(sm, false);
    pio.remove_program(cyw43spi_program, offset) catch @panic("gSPI program reservation lost");
}

pub const CYW43_PIO_SPI = struct {
    const Self = @This();

    pio: hal.pio.PIO,
    sm: hal.pio.StateMachine,
    offset: u5,
    cs_pin: hal.gpio.Pin,
    io_pin: hal.gpio.Pin,
    clk_pin: hal.gpio.Pin,

    /// Release the state machine and the program, restore the input synchronizer and clear the IRQ
    /// flag that the program sets. The pins keep their configuration.
    pub fn deinit(self: *Self) void {
        unload(self.pio, self.sm, self.offset);
        const io_index: u5 = @intCast(@backingInt(self.io_pin) - self.pio.get_gpio_base());
        self.pio.set_input_sync_bypass_mask(@as(u32, 1) << io_index, false);
        self.pio.clear_irq_flags(1 << 0);
        self.pio.unclaim(self.sm);
        self.* = undefined;
    }

    pub fn spi_read_blocking(self: *Self, cmd: u32, buffer: []u32) u32 {
        self.cs_pin.put(0);
        defer self.cs_pin.put(1);

        return self.read_blocking(cmd, buffer);
    }

    pub fn spi_write_blocking(self: *Self, buffer: []const u32) u32 {
        self.cs_pin.put(0);
        defer self.cs_pin.put(1);

        return self.write_blocking(buffer);
    }

    fn read_blocking(self: *Self, cmd: u32, buffer: []u32) u32 {
        self.pio.sm_set_enabled(self.sm, false);

        const write_bits = 31;
        const read_bits = buffer.len * 32 + 32 - 1;

        self.pio.sm_exec_set_y(self.sm, read_bits);
        self.pio.sm_exec_set_x(self.sm, write_bits);
        self.pio.sm_exec_set_pindir(self.sm, 0b1);
        self.pio.sm_exec_jmp(self.sm, self.offset + cyw43spi_program.wrap_target.?);

        self.pio.sm_set_enabled(self.sm, true);

        const dma_ch = hal.dma.claim_unused_channel().?;
        defer dma_ch.unclaim();

        dma_ch.setup_transfer_raw(self.get_pio_tx_fifo_addr(), @intFromPtr(&cmd), 1, .{
            .trigger = true,
            .data_size = .size_32,
            .enable = true,
            .read_increment = true,
            .write_increment = false,
            .dreq = self.get_pio_tx_dreq(),
        });

        dma_ch.wait_for_finish_blocking();

        dma_ch.setup_transfer_raw(@intFromPtr(buffer.ptr), self.get_pio_rx_fifo_addr(), buffer.len, .{
            .trigger = true,
            .data_size = .size_32,
            .enable = true,
            .read_increment = false,
            .write_increment = true,
            .dreq = self.get_pio_rx_dreq(),
        });

        dma_ch.wait_for_finish_blocking();

        var status: u32 = 0;
        dma_ch.setup_transfer_raw(@intFromPtr(&status), self.get_pio_rx_fifo_addr(), 1, .{
            .data_size = .size_32,
            .enable = true,
            .read_increment = false,
            .write_increment = true,
            .dreq = self.get_pio_rx_dreq(),
        });

        dma_ch.wait_for_finish_blocking();

        return status;
    }

    fn write_blocking(self: *Self, buffer: []const u32) u32 {
        self.pio.sm_set_enabled(self.sm, false);

        const write_bits = buffer.len * 32 - 1;
        const read_bits = 31;

        self.pio.sm_exec_set_x(self.sm, write_bits);
        self.pio.sm_exec_set_y(self.sm, read_bits);
        self.pio.sm_exec_set_pindir(self.sm, 0b1);
        self.pio.sm_exec_jmp(self.sm, self.offset + cyw43spi_program.wrap_target.?);

        self.pio.sm_set_enabled(self.sm, true);

        const dma_ch = hal.dma.claim_unused_channel().?;
        defer dma_ch.unclaim();

        dma_ch.setup_transfer_raw(self.get_pio_tx_fifo_addr(), @intFromPtr(buffer.ptr), buffer.len, .{
            .data_size = .size_32,
            .enable = true,
            .read_increment = true,
            .write_increment = false,
            .dreq = self.get_pio_tx_dreq(),
        });

        dma_ch.wait_for_finish_blocking();

        var status: u32 = 0;
        dma_ch.setup_transfer_raw(@intFromPtr(&status), self.get_pio_rx_fifo_addr(), 1, .{
            .data_size = .size_32,
            .enable = true,
            .read_increment = false,
            .write_increment = true,
            .dreq = self.get_pio_rx_dreq(),
        });

        dma_ch.wait_for_finish_blocking();

        return status;
    }

    inline fn get_pio_tx_fifo_addr(self: *Self) u32 {
        return @intFromPtr(self.pio.sm_get_tx_fifo(self.sm));
    }

    inline fn get_pio_rx_fifo_addr(self: *Self) u32 {
        return @intFromPtr(self.pio.sm_get_rx_fifo(self.sm));
    }

    inline fn get_pio_tx_dreq(self: *Self) hal.dma.Dreq {
        return self.pio.sm_dreq(self.sm, .tx);
    }

    inline fn get_pio_rx_dreq(self: *Self) hal.dma.Dreq {
        return self.pio.sm_dreq(self.sm, .rx);
    }

    /// CYW43_SPI interface implementation
    pub fn cyw43_spi(self: *Self) CYW43_SPI {
        return .{
            .ptr = self,
            .vtable = &vtable,
        };
    }

    const vtable = CYW43_SPI.VTable{
        .spi_read_blocking_fn = spi_read_blocking_fn,
        .spi_write_blocking_fn = spi_write_blocking_fn,
    };

    fn spi_read_blocking_fn(spi: *anyopaque, cmd: u32, buffer: []u32) u32 {
        const cyw43spi: *Self = @ptrCast(@alignCast(spi));
        return cyw43spi.spi_read_blocking(cmd, buffer);
    }

    fn spi_write_blocking_fn(spi: *anyopaque, buffer: []const u32) u32 {
        const cyw43spi: *Self = @ptrCast(@alignCast(spi));
        return cyw43spi.spi_write_blocking(buffer);
    }
};

test "a failed init releases its state machine and instruction memory" {
    if (!@import("i2c-test-options").use_fake_registers) return error.SkipZigTest;
    const Test_PIO = struct {
        const sm: hal.pio.StateMachine = .sm2;
        const offset = 7;

        /// Fallible calls left before the one that fails.
        steps: usize,
        claimed: bool = false,
        loaded: bool = false,
        running: bool = false,
        bypassed: bool = false,

        fn step(self: *@This()) !void {
            if (self.steps == 0) return error.Injected;
            self.steps -= 1;
        }

        fn claim_unused_state_machine(self: *@This()) !hal.pio.StateMachine {
            try self.step();
            self.claimed = true;
            return sm;
        }

        fn unclaim(self: *@This(), released: hal.pio.StateMachine) void {
            std.debug.assert(released == sm and self.claimed and !self.running);
            self.claimed = false;
        }

        fn set_input_sync_bypass(self: *@This(), _: hal.gpio.Pin) !void {
            try self.step();
            self.bypassed = true;
        }

        fn sm_load_and_start_program(self: *@This(), _: hal.pio.StateMachine, _: hal.pio.Program, _: hal.pio.LoadAndStartProgramOptions) !u5 {
            try self.step();
            self.loaded = true;
            self.running = true;
            return offset;
        }

        fn remove_program(self: *@This(), _: hal.pio.Program, released: u5) !void {
            std.debug.assert(released == offset and self.loaded and !self.running);
            self.loaded = false;
        }

        fn sm_set_enabled(self: *@This(), _: hal.pio.StateMachine, enabled: bool) void {
            self.running = enabled;
        }

        fn sm_set_pindir(self: *@This(), _: hal.pio.StateMachine, _: hal.gpio.Pin, _: u5, _: hal.gpio.Direction) !void {
            try self.step();
        }

        fn sm_set_pin(self: *@This(), _: hal.pio.StateMachine, _: hal.gpio.Pin, _: u5, _: u1) !void {
            try self.step();
        }
    };

    var failures: usize = 0;
    while (true) : (failures += 1) {
        var pio: Test_PIO = .{ .steps = failures };
        const sm, const offset = claim_and_start(&pio, hal.gpio.num(24), hal.gpio.num(29)) catch |err| {
            try std.testing.expectEqual(error.Injected, err);
            try std.testing.expect(!pio.claimed);
            try std.testing.expect(!pio.loaded);
            try std.testing.expect(!pio.bypassed);
            continue;
        };
        try std.testing.expectEqual(Test_PIO.sm, sm);
        try std.testing.expectEqual(Test_PIO.offset, offset);
        try std.testing.expect(pio.claimed and pio.loaded and pio.running and pio.bypassed);
        break;
    }
    // Every fallible call failed once.
    try std.testing.expectEqual(7, failures);
}
