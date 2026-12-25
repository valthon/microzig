const std = @import("std");
const gpio = @import("gpio.zig");
const TimeBase = @import("clocks/plan.zig").TimeBase;

pub const Peripheral = @import("ownership_peripheral.zig").Peripheral;

pub const Resource = union(enum) {
    // The instance also owns its dedicated GPIO route registers. UART and
    // SPI use the same tag for a shared serial instance.
    peripheral: Peripheral,
    pin: gpio.Pin,
    // GPIO-backed IADC inputs claim the pad and its Pin.analog_bus() field.
    analog_bus: gpio.AnalogBus,
    dma_channel: u3,
    sync_prs_channel: u2,
    exti_line: u4,

    fn name(comptime self: Resource) []const u8 {
        return switch (self) {
            .peripheral => |instance| @tagName(instance),
            .pin => |pin| std.fmt.comptimePrint("P{c}{d}", .{ std.ascii.toUpper(@tagName(pin.port)[0]), pin.index }),
            .analog_bus => |bus| @tagName(bus),
            .dma_channel => |channel| std.fmt.comptimePrint("LDMA channel {d}", .{channel}),
            .exti_line => |line| std.fmt.comptimePrint("GPIO EXTI line {d}", .{line}),
            .sync_prs_channel => |channel| std.fmt.comptimePrint("synchronous PRS channel {d}", .{channel}),
        };
    }
};

pub const Claim = struct {
    owner: []const u8,
    resources: []const Resource,
};

const debug: Claim = .{
    .owner = "SWD debug",
    .resources = &.{
        // EFR32MG24 Data Sheet §6, GPIO.SWCLK and GPIO.SWDIO.
        .{ .pin = .{ .port = .a, .index = 1 } },
        .{ .pin = .{ .port = .a, .index = 2 } },
    },
};

const timer: Claim = .{
    .owner = "TIMER1 time base",
    .resources = &.{.{ .peripheral = .TIMER1 }},
};

pub fn claimed(comptime claims: []const Claim, comptime instance: Peripheral) bool {
    comptime {
        for (claims) |claim| {
            for (claim.resources) |resource| {
                if (resource == .peripheral and resource.peripheral == instance) return true;
            }
        }
        return false;
    }
}

pub fn validate(
    comptime time_base: TimeBase,
    comptime console: ?Claim,
    comptime radio: ?Claim,
    comptime application: []const Claim,
) void {
    comptime {
        @setEvalBranchQuota(100_000);
        var resources: []const Resource = &.{};
        var owners: []const []const u8 = &.{};
        var reserved: []const Claim = &.{debug};
        if (time_base == .timer1) reserved = reserved ++ .{timer};
        if (console) |claim| reserved = reserved ++ .{claim};
        if (radio) |claim| reserved = reserved ++ .{claim};
        // Include repeats within a claim, such as TX and RX on the same pin.
        for (reserved ++ application) |claim| {
            for (claim.resources) |resource| {
                if (resource == .pin) resource.pin.validate();
                for (resources, owners) |used, owner| {
                    if (std.meta.eql(used, resource))
                        @compileError(std.fmt.comptimePrint("{s} claimed by {s} and {s}", .{ resource.name(), owner, claim.owner }));
                }
                resources = resources ++ .{resource};
                owners = owners ++ .{claim.owner};
            }
        }
    }
}

pub fn pin_claimed(comptime claims: []const Claim, comptime pin: gpio.Pin) bool {
    comptime {
        for (claims) |claim| {
            for (claim.resources) |resource| {
                if (resource == .pin and std.meta.eql(resource.pin, pin)) return true;
            }
        }
        return false;
    }
}
