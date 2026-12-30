//! I2C controller on a SERCOM. One interrupt per byte, or polled.
//! See docs/design/samd21-sercom.md. "DS" is DS40001882L.
const std = @import("std");
const microzig = @import("microzig");
const clocks = @import("clocks.zig");
const power_holds = @import("power_holds.zig");
const rates = @import("sercom_rates.zig");
const sercom = @import("sercom.zig");
const steps = @import("i2c_steps.zig");
const time = @import("time.zig");
const Pin = @import("gpio.zig").Pin;

pub const Address = microzig.drivers.base.I2C_Device.Address;
pub const Error = steps.Error;

pub const Config = struct {
    sercom: u3,
    sda: Pin,
    scl: Pin,
    /// Not exceeded. 100 kHz and below is Standard-mode, above it Fast-mode up to 400 kHz.
    rate_hz: u32 = 400_000,
    /// How long a device can hold the clock low before the hardware ends the transaction.
    stretch_limit: enum {
        /// 25 to 35 ms, and 21.5 to 45 ms over the range of the oscillator that counts it.
        smbus,
        /// Until the time-out of the call, which has to be set to a longer time as well.
        none,
    } = .smbus,
};

/// Each configuration is one driver, and its state is in the type. A bus needs external pull-ups.
/// Functions work in any context; while a transaction runs, another caller gets `Busy`.
pub fn Bus(comptime config: Config) type {
    return struct {
        const Block = sercom.Block(config.sercom);
        const regs = &Block.regs.I2CM;
        const timing = rates.i2c_timing(.{ .nominal_hz = clocks.main_hz, .max_hz = clocks.max_hz }, config.rate_hz) catch |err|
            @compileError(switch (err) {
                error.TooFast => "the SERCOM's I2C pins work up to 400 kHz",
                error.TooSlow => "this I2C rate is too slow for the clock",
            });
        /// With the longest rise time that the bus allows at 400 kHz.
        pub const slowest_hz = timing.bus_hz(clocks.main_hz, 300);
        const line = "SERCOM" ++ std.fmt.comptimePrint("{d}", .{config.sercom});

        const user: sercom.User = .{ .detach = &detach };
        var engine: steps.Engine(Registers) = .{ .io = .{} };

        /// Tests for pull-ups, frees a bus that a device holds, and takes the pins. After an error the bus
        /// is off.
        pub fn init() (clocks.Error || Error || error{NoPullUp})!void {
            try Block.connect(.GCLK0);
            // The channel is shared by all SERCOMs, so it is never disconnected.
            if (config.stretch_limit != .none) try clocks.connect(.SERCOMX_SLOW, .GCLK2);
            try engine.init();
            if (comptime handler_installed()) microzig.interrupt.enable(@field(microzig.cpu.Interrupt, line));
        }

        pub fn deinit() void {
            engine.deinit();
        }

        /// Without bytes this only sends the address, which tells whether the device is there. A
        /// `null` time-out means 50 ms plus twice the time on the wire, here and below.
        pub fn write(address: Address, bytes: []const u8, timeout_us: ?u32) Error!void {
            try run(.{ .address = @backingInt(address), .write = &.{bytes} }, timeout_us);
        }

        pub fn read(address: Address, buffer: []u8, timeout_us: ?u32) Error!void {
            try run(.{ .address = @backingInt(address), .read = &.{buffer} }, timeout_us);
        }

        pub fn write_then_read(address: Address, bytes: []const u8, buffer: []u8, timeout_us: ?u32) Error!void {
            try run(.{ .address = @backingInt(address), .write = &.{bytes}, .read = &.{buffer} }, timeout_us);
        }

        pub fn writev(address: Address, chunks: []const []const u8, timeout_us: ?u32) Error!void {
            try run(.{ .address = @backingInt(address), .write = chunks }, timeout_us);
        }

        /// The read follows a repeated START. Without bytes to write there is only the read.
        pub fn writev_then_readv(
            address: Address,
            write_chunks: []const []const u8,
            read_chunks: []const []u8,
            timeout_us: ?u32,
        ) Error!void {
            try run(.{ .address = @backingInt(address), .write = write_chunks, .read = read_chunks }, timeout_us);
        }

        fn run(transaction: steps.Transaction, timeout_us: ?u32) Error!void {
            try engine.run(transaction, timeout_us orelse steps.default_timeout_us(transaction, slowest_hz));
        }

        /// Like `writev_then_readv`, but returns at once; the interrupt does the rest. Without `read_chunks`
        /// it only writes. The bytes and the lists of chunks belong to the bus until `poll` returns the
        /// result or `cancel` returns. `poll` is also what ends a transaction at its time-out.
        pub fn start(
            address: Address,
            write_chunks: []const []const u8,
            read_chunks: ?[]const []u8,
            timeout_us: ?u32,
        ) Error!void {
            if (comptime !handler_installed())
                @compileError("`start` needs `." ++ line ++ " = .{ .c = Bus.interrupt }` in microzig_options.interrupts");
            const transaction: steps.Transaction = .{
                .address = @backingInt(address),
                .write = write_chunks,
                .read = read_chunks,
            };
            try engine.start(transaction, timeout_us orelse steps.default_timeout_us(transaction, slowest_hz));
        }

        /// The result of the transaction, once. `null` while it runs, and when there is none.
        pub fn poll() ?(Error!void) {
            return engine.poll();
        }

        /// Ends a transaction early and drops its result.
        pub fn cancel() void {
            engine.cancel();
        }

        /// The next transaction after an error does this by itself.
        pub fn recover() Error!void {
            try engine.recover();
        }

        pub fn interrupt() callconv(.c) void {
            engine.interrupt();
        }

        fn handler_installed() bool {
            const handler = @field(microzig.options.interrupts, line) orelse return false;
            return handler.c == &interrupt;
        }

        /// The pull-ups keep both lines high, so that devices see nothing.
        fn detach() void {
            Registers.release_lines(.{});
        }

        const Registers = struct {
            fn pin_of(comptime which: steps.Line) Pin {
                return @field(config, @tagName(which));
            }

            pub fn enter_critical_section(_: Registers) microzig.interrupt.CriticalSection {
                return microzig.interrupt.enter_critical_section();
            }

            pub fn prevent_standby(_: Registers) void {
                power_holds.hold(.i2c);
            }

            pub fn allow_standby(_: Registers) void {
                power_holds.release(.i2c);
            }

            pub fn acquire(_: Registers) error{Busy}!sercom.Acquired {
                return Block.acquire(&user);
            }

            pub fn release(_: Registers) void {
                Block.release(&user);
            }

            pub fn leave(_: Registers) void {
                Block.leave(&user);
            }

            pub fn advance(_: Registers) bool {
                return Block.advance();
            }

            pub fn timeout(_: Registers, us: u32) time.Timeout {
                return .init(us);
            }

            pub fn delay_us(_: Registers, us: u32) void {
                time.sleep_us(us);
            }

            pub fn reset(_: Registers) error{Timeout}!void {
                try Block.reset();
            }

            /// Leaves the bus state idle.
            pub fn configure(_: Registers) error{Timeout}!void {
                try Block.reset();
                var control: @TypeOf(regs.CTRLA.read()) = .{
                    .SWRST = 0,
                    .ENABLE = 0,
                    .MODE = .I2C_MASTER,
                    .RUNSTDBY = 0,
                    .PINOUT = 0,
                    .SDAHOLD = .@"450NS",
                    .MEXTTOEN = 0,
                    .SEXTTOEN = 0,
                    .SPEED = .STANDARD_AND_FAST_MODE,
                    .SCLSM = 0,
                    .INACTOUT = .DISABLE,
                    .LOWTOUTEN = @intFromBool(config.stretch_limit != .none),
                };
                regs.CTRLA.write(control);
                regs.CTRLB.write_raw(0);
                regs.BAUD.write_raw(@as(u32, timing.baud) | @as(u32, timing.baud_low) << 8);
                try Block.synchronize();
                Block.attach(config.sda, 0);
                Block.attach(config.scl, 1);
                control.ENABLE = 1;
                regs.CTRLA.write(control);
                try Block.synchronize();
                // DS 28.6.2.3. The state is unknown after the enable. STATUS is written only here, where
                // no clock hold can be disturbed (ER 1.15.11).
                regs.STATUS.write_raw(@bitCast(steps.Status{ .bus_state = .idle }));
                try Block.synchronize();
            }

            pub fn status(_: Registers) steps.Status {
                return @bitCast(regs.STATUS.raw);
            }

            pub fn flags(_: Registers) steps.Flags {
                return @bitCast(regs.INTFLAG.raw);
            }

            pub fn clear_flags(_: Registers) void {
                regs.INTFLAG.write_raw(all_interrupts);
            }

            /// Another driver's handler must never get an interrupt that only this one can clear.
            pub fn enable_interrupts(_: Registers) void {
                if (comptime handler_installed()) regs.INTENSET.write_raw(all_interrupts);
            }

            pub fn disable_interrupts(_: Registers) void {
                regs.INTENCLR.write_raw(all_interrupts);
            }

            pub fn send_address(_: Registers, address: u7, direction: steps.Direction) void {
                regs.ADDR.write_raw(@as(u32, address) << 1 | @backingInt(direction));
            }

            pub fn send(_: Registers, byte: u8) void {
                regs.DATA.write_raw(byte);
            }

            pub fn receive(_: Registers) u8 {
                return regs.DATA.raw;
            }

            pub fn command(_: Registers, which: steps.Command) void {
                regs.CTRLB.write_raw(switch (which) {
                    .acknowledge => 2 << 16,
                    .stop => 3 << 16 | not_acknowledge,
                });
            }

            pub fn synchronize(_: Registers) error{Timeout}!void {
                try Block.synchronize();
            }

            /// Both pins become GPIO inputs.
            pub fn release_lines(io: Registers) void {
                for ([_]Pin{ config.sda, config.scl }, [_]steps.Line{ .sda, .scl }) |pin, which| {
                    pin.set_direction(.in);
                    io.pull(which, .none);
                    pin.set_input_enable(true);
                    // A normal pin sinks less than the bus can ask for (DS Table 37-15, UM10204 Table 10).
                    pin.set_drive_strength(true);
                    pin.set_function(null);
                }
            }

            pub fn pull(_: Registers, which: steps.Line, direction: steps.Pull) void {
                const pin = switch (which) {
                    inline else => |tag| pin_of(tag),
                };
                pin.set_pull(switch (direction) {
                    .none => .none,
                    .up => .up,
                    .down => .down,
                }) catch unreachable;
            }

            pub fn is_high(_: Registers, which: steps.Line) bool {
                return switch (which) {
                    inline else => |tag| pin_of(tag).read() != 0,
                };
            }

            pub fn drive_low(_: Registers, which: steps.Line) void {
                switch (which) {
                    inline else => |tag| {
                        // The latch is also the direction of the pull.
                        pin_of(tag).put(0);
                        pin_of(tag).set_direction(.out);
                    },
                }
            }

            pub fn release_line(_: Registers, which: steps.Line) void {
                switch (which) {
                    inline else => |tag| pin_of(tag).set_direction(.in),
                }
            }
        };
    };
}

// DS 28.10.2 and 28.10.6.
const not_acknowledge = 1 << 18;
const all_interrupts = 1 << 7 | 1 << 1 | 1 << 0;
