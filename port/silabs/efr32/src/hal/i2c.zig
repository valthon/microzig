//! Polled EFR32MG24 I2C host for EM0/EM1. Keep the clocks fixed while
//! initialized, use external pull-ups, and call from the owning foreground.

const mz = @import("microzig");
const hal = @import("../hal.zig");
const transaction = @import("i2c_transaction.zig");
const timing = @import("i2c_timing.zig");
const clock_plan = @import("clocks/plan.zig");
const p = mz.chip.peripherals;
const clocks = hal.clocks;
const Pin = hal.gpio.Pin;

pub const Address = mz.drivers.base.I2C_Device.Address;
pub const Config = timing.Config;
pub const Error = transaction.Error;
pub const Instance = enum(u1) { i2c0, i2c1 };

/// Declare resources without resolving clocks or accessing registers.
pub fn resources(comptime instance: Instance, comptime scl: Pin, comptime sda: Pin) []const hal.ownership.Resource {
    comptime validate_pins(instance, scl, sda);
    return &.{
        .{ .peripheral = switch (instance) {
            .i2c0 => .I2C0,
            .i2c1 => .I2C1,
        } },
        .{ .pin = scl },
        .{ .pin = sda },
    };
}

/// Keep the host and its bindings stationary while their adapters are in use.
/// The internal pull setting is for unloaded board diagnostics.
pub fn Host(comptime instance: Instance, comptime scl: Pin, comptime sda: Pin, comptime internal_pull_up: bool) type {
    comptime validate_pins(instance, scl, sda);
    return transaction.Host(mz.drivers, Hardware(instance, scl, sda, internal_pull_up));
}

fn validate_pins(comptime instance: Instance, comptime scl: Pin, comptime sda: Pin) void {
    scl.validate();
    sda.validate();
    if (scl.port == sda.port and scl.index == sda.index) @compileError("I2C needs distinct SCL and SDA pins");
    // EFR32MG24 datasheet Table 6.7 lists both I2C1 signals on PC and PD.
    if (instance == .i2c1) {
        if (scl.port == .a or scl.port == .b) @compileError("I2C1 SCL requires port C or D");
        if (sda.port == .a or sda.port == .b) @compileError("I2C1 SDA requires port C or D");
    }
}

fn Hardware(comptime instance: Instance, comptime scl: Pin, comptime sda: Pin, comptime internal_pull_up: bool) type {
    return struct {
        const Self = @This();
        const reg = switch (instance) {
            .i2c0 => p.I2C0,
            .i2c1 => p.I2C1,
        };
        const gate: clocks.Gate = switch (instance) {
            .i2c0 => .i2c0,
            .i2c1 => .i2c1,
        };
        const routes = &p.GPIO.I2CROUTE[@backingInt(instance)];
        pub const Deadline = clocks.Deadline;
        const cpu_max = clock_plan.tolerance(clocks.selected.config.sysclk).maximum(clocks.rates.cpu);
        pub const cpu_mhz: u32 = @intCast((cpu_max + 999_999) / 1_000_000);

        pub fn choose_timing(config: Config) error{InvalidTiming}!timing.Timing {
            const clock = clocks.kernel_clock(gate);
            const lo = clock.tolerance.minimum(clock.source_hz) / clock.divisor;
            const hi = (clock.tolerance.maximum(clock.source_hz) + clock.divisor - 1) / clock.divisor;
            return timing.choose(clock.source_hz / clock.divisor, @intCast(lo), @intCast(hi), config);
        }

        pub fn setup(self: *Self, speed: timing.Timing) void {
            clocks.enable(gate);
            self.route(false);
            // RM §22.4 lists only generic and INTFLAG registers for I2C.
            // No SYNC or LFSYNC access can stall the CPU (RM §4.2.4.4).
            reg.EN.write(.{ .EN = .DISABLE });
            reg.IEN.write(hal.register_value(&reg.IEN, .{}));
            const ratio: @FieldType(@TypeOf(reg.CTRL).underlying_type, "CLHR") = switch (speed.ratio) {
                .balanced => .STANDARD,
                .asymmetric => .ASYMMETRIC,
                .fast => .FAST,
            };
            reg.CTRL.write(hal.register_value(&reg.CTRL, .{ .CLHR = ratio }));
            reg.CLKDIV.write(hal.register_value(&reg.CLKDIV, .{ .DIV = speed.divider }));
            scl.wired_and(true, internal_pull_up, false);
            sda.wired_and(true, internal_pull_up, false);
            routes.SCLROUTE.write(hal.register_value(&routes.SCLROUTE, .{ .PORT = @backingInt(scl.port), .PIN = scl.index }));
            routes.SDAROUTE.write(hal.register_value(&routes.SDAROUTE, .{ .PORT = @backingInt(sda.port), .PIN = sda.index }));
        }

        pub fn read(_: *Self, comptime name: []const u8) @FieldType(@TypeOf(reg.*), name).underlying_type {
            return @field(reg, name).read();
        }

        pub fn write(_: *Self, comptime name: []const u8, fields: anytype) void {
            const register = &@field(reg, name);
            register.write(hal.register_value(register, fields));
        }

        pub fn clear(_: *Self, comptime fields: []const []const u8) void {
            hal.write_alias_bits(&reg.IF, .clear, fields);
        }

        pub fn clear_mask(_: *Self, mask: u32) void {
            hal.write_alias(&reg.IF, .clear, mask);
        }

        pub fn lines_released(_: *Self) bool {
            return scl.get() and sda.get();
        }

        pub fn route(_: *Self, enabled: bool) void {
            const value: u1 = @intFromBool(enabled);
            routes.ROUTEEN.write(hal.register_value(&routes.ROUTEEN, .{ .SCLPEN = value, .SDAPEN = value }));
        }

        pub fn core_reset(_: *Self) void {
            // Hold the internal state in reset until reinitialization.
            hal.write_alias_bits(&reg.CTRL, .set, &.{"CORERST"});
        }

        pub fn reset_mcu(_: *Self) noreturn {
            hal.power.request_reset();
        }

        pub fn deadline(_: *Self, us: u32) Deadline {
            return clocks.deadline(us, cpu_mhz);
        }

        pub fn cycles(_: *Self) u32 {
            return clocks.cycles();
        }

        pub fn expired(_: *Self, limit: Deadline) bool {
            return limit.expired();
        }

        pub fn disabled(_: *Self, limit: Deadline) bool {
            return clocks.wait_bits(&reg.EN, &.{"EN"}, false, limit);
        }

        pub fn shutdown(_: *Self) void {
            routes.SCLROUTE.write(hal.register_value(&routes.SCLROUTE, .{}));
            routes.SDAROUTE.write(hal.register_value(&routes.SDAROUTE, .{}));
            scl.disable();
            sda.disable();
            clocks.disable(gate);
        }
    };
}
