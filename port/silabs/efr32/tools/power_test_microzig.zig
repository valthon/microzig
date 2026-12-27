const tests = @import("power_register_tests");
const port = tests.port;
const profile = @import("test_config").profile;
const std = @import("std");
pub const services = std.mem.eql(u8, profile, "services");
pub const even_only = std.mem.eql(u8, profile, "even");
pub const power_bus = tests.Backend;
pub const chip = @import("chip");
pub const cpu = @import("cpu");
pub const mmio = @import("mmio");

pub const config = struct {
    pub const has_board = false;
    pub const cpu_name = "cortex_m33";
};

pub const options = struct {
    pub const hal: port.HAL_Options = .{
        .low_frequency = .lfxo,
        .radio = if (services) .{} else null,
        .claims = &[_]port.ownership.Claim{.{ .owner = "application", .resources = &.{
            .{ .peripheral = .TIMER0 },
            .{ .peripheral = .USART0 },
            .{ .exti_line = 2 },
            .{ .exti_line = 3 },
        } }} ++ if (services) &[_]port.ownership.Claim{ port.se.resources(), port.radioaes.resources() } else &[_]port.ownership.Claim{},
        .low_power = if (!std.mem.eql(u8, profile, "normal")) .{
            .debug_window_ms = 1,
            .allow_unreachable = true,
            .wake_pins = if (even_only) &.{
                .{ .pin = .{ .port = .a, .index = 5 }, .level = .low },
            } else &.{
                .{ .pin = .{ .port = .a, .index = 5 }, .level = .low, .em4 = true },
                .{ .pin = .{ .port = .c, .index = 0 }, .level = .low },
                .{ .pin = .{ .port = .d, .index = 2 }, .level = .high, .em4 = true },
                .{ .pin = .{ .port = .b, .index = 3 }, .level = .high },
                .{ .pin = .{ .port = .a, .index = 9 }, .level = .high },
            },
        } else null,
    };
};

pub const utilities = struct {
    pub fn GenerateInterruptEnum(comptime Tag: type) type {
        const count = chip.interrupts.len;
        var names: [count][]const u8 = undefined;
        var values: [count]Tag = undefined;
        for (chip.interrupts, &names, &values) |interrupt, *name, *value| {
            name.* = interrupt.name;
            value.* = interrupt.index;
        }
        return @Enum(Tag, .exhaustive, &names, &values);
    }
};
