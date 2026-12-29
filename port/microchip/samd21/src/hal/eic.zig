//! Owner of the external interrupt lines. See docs/design/samd21-eic.md. "DS" is DS40001882L.
const std = @import("std");
const microzig = @import("microzig");
const clocks = @import("clocks.zig");
const time = @import("time.zig");
const Pin = @import("gpio.zig").Pin;

pub const Error = clocks.Error || error{
    /// Another pin, or an earlier `attach` of this one, holds the line.
    Busy,
};

pub const Edge = enum { rising, falling, both };
pub const Level = enum { low, high };

/// Runs in the EIC handler, once for each flag. An edge that arrives meanwhile gives another call.
pub const Callback = struct {
    function: *const fn (context: ?*anyopaque) void,
    context: ?*anyopaque,

    /// Drivers build callbacks here, because only an image with the handler gets the interrupt.
    pub fn init(function: *const fn (context: ?*anyopaque) void, context: ?*anyopaque) Callback {
        if (comptime !handler_installed())
            @compileError("an EIC callback needs `.EIC = .{ .c = hal.eic.interrupt }` in microzig_options.interrupts");
        return .{ .function = function, .context = context };
    }
};

/// Calls the function on each edge. An edge during the call can be lost, so read the pin after it if
/// the level matters. The pin's direction and pull stay as they are.
pub fn attach(comptime pin: Pin, edge: Edge, callback: Callback) Error!void {
    try lines.attach(line_of(pin), pin, .{ .edge = edge }, callback);
}

/// The line gives an event while the pin has the level, and no interrupt.
pub fn attach_event(comptime pin: Pin, level: Level) Error!void {
    try lines.attach(line_of(pin), pin, .{ .level = level }, null);
}

/// The level ends a sleep of `hal.power`, and does nothing while the chip is awake. The line needs no handler.
/// While the pin has the level each sleep ends at once.
pub fn attach_wake(comptime pin: Pin, level: Level) Error!void {
    try lines.attach(line_of(pin), pin, .{ .wake = level }, null);
}

/// For `hal.power`, as `take_wake_lines`. Turns the lines of `attach_wake` on. Both with interrupts masked, and always as a
/// pair.
pub fn arm_wake_lines() void {
    lines.arm_wake_lines();
}

/// Turns the lines off, and returns those whose level was there since `arm_wake_lines`.
pub fn take_wake_lines() u16 {
    return lines.take_wake_lines();
}

/// Afterwards the pin is a GPIO. Does nothing if the pin is not attached.
pub fn detach(comptime pin: Pin) void {
    lines.detach(line_of(pin), pin);
}

/// Install it as `microzig_options.interrupts.EIC`.
pub fn interrupt() callconv(.c) void {
    lines.interrupt();
}

pub fn line_of(comptime pin: Pin) u4 {
    return comptime pin_line(pin) orelse
        @compileError(std.fmt.comptimePrint("P{c}{d:0>2} has no external interrupt line that this driver can use", .{
            std.ascii.toUpper(@tagName(pin.port)[0]), pin.number,
        }));
}

/// `EXTINT` of DS Table 7-1, for the 48-pin package. PA08 has the NMI. PA24 and PA25 have lines, but the
/// errata of their pads (ER 1.13) leave them to USB.
pub fn pin_line(pin: Pin) ?u4 {
    return switch (pin.port) {
        .a => switch (pin.number) {
            0...7, 9...15 => @intCast(pin.number),
            16...23 => @intCast(pin.number - 16),
            27 => 15,
            28 => 8,
            30, 31 => @intCast(pin.number - 20),
            else => null,
        },
        .b => switch (pin.number) {
            2, 3, 8...11 => @intCast(pin.number),
            22, 23 => @intCast(pin.number - 16),
            else => null,
        },
    };
}

fn handler_installed() bool {
    const handler = microzig.options.interrupts.EIC orelse return false;
    return handler.c == &interrupt;
}

var lines: Lines(Registers) = .{ .io = .{} };

pub const line_count = 16;

/// `CONFIGn.SENSEx`, DS 21.8.10.
pub const Sense = enum(u4) { none = 0, rising = 1, falling = 2, both = 3, high = 4, low = 5 };

/// Far above the few clock periods of a reset (DS 14.3.1.7).
pub const synchronization_timeout_us = 1_000;

const Trigger = union(enum) {
    edge: Edge,
    level: Level,
    wake: Level,

    fn sense(trigger: Trigger) Sense {
        return switch (trigger) {
            .edge => |edge| switch (edge) {
                .rising => .rising,
                .falling => .falling,
                .both => .both,
            },
            .level, .wake => |level| switch (level) {
                .low => .low,
                .high => .high,
            },
        };
    }
};

/// The state machine of the lines. `Io` makes the register accesses, one for each call, so that host tests
/// can run it on a model of the EIC.
pub fn Lines(comptime Io: type) type {
    return struct {
        const Self = @This();

        const Line = struct {
            pin: Pin,
            /// Null for a line that gives events or wakes.
            callback: ?Callback,
            sense: Sense,
        };

        io: Io,
        ready: bool = false,
        /// Null while the line is free.
        table: [line_count]?Line = @splat(null),
        /// A bit for each line that wakes, so that a sleep without one does not go through the table.
        wake_lines: u16 = 0,
        /// Whether the NVIC lets the block's interrupt through while no line wakes.
        is_enabled: bool = false,

        pub fn attach(self: *Self, line: u4, pin: Pin, trigger: Trigger, callback: ?Callback) Error!void {
            const cs = self.io.enter_critical_section();
            defer cs.leave();
            if (self.table[line] != null) return error.Busy;
            if (!self.ready) {
                try self.set_up();
                self.ready = true;
            }
            self.table[line] = .{ .pin = pin, .callback = callback, .sense = trigger.sense() };
            if (trigger == .wake) self.wake_lines |= @as(u16, 1) << line;
            self.io.connect_pin(pin);
            if (trigger != .wake) self.io.set_sense(line, trigger.sense());
            if (trigger == .level) {
                self.io.set_event_output(line, true);
                return;
            }
            // The change of the sense can set the flag, also the last one of an earlier use.
            self.io.wait_for_detector();
            self.io.clear_flag(line);
            if (trigger == .edge) self.io.enable_interrupt(line);
        }

        fn set_up(self: *Self) clocks.Error!void {
            self.io.open_bus_gate();
            // Edge detection needs it (DS 21.6.2.1).
            try self.io.connect_clock();
            var timeout = self.io.timeout(synchronization_timeout_us);
            // DS 21.6.9. An access during synchronization stalls the bus.
            try self.synchronize(&timeout);
            self.io.reset();
            try self.synchronize(&timeout);
            self.io.enable();
            try self.synchronize(&timeout);
            self.io.enable_interrupt_line();
        }

        fn synchronize(self: *Self, timeout: anytype) error{Timeout}!void {
            var expired = false;
            while (!self.io.is_synchronized()) {
                if (expired) return error.Timeout;
                expired = timeout.expired();
            }
        }

        pub fn detach(self: *Self, line: u4, pin: Pin) void {
            const cs = self.io.enter_critical_section();
            defer cs.leave();
            const entry = self.table[line] orelse return;
            if (!std.meta.eql(entry.pin, pin)) return;
            self.io.disable_interrupt(line);
            self.io.set_event_output(line, false);
            self.io.set_sense(line, .none);
            // Two pins on one line do not work, even with the first one unused (DS 21.6.6).
            self.io.disconnect_pin(pin);
            self.io.clear_flag(line);
            self.table[line] = null;
            self.wake_lines &= ~(@as(u16, 1) << line);
        }

        pub fn arm_wake_lines(self: *Self) void {
            var rest = self.wake_lines;
            if (rest == 0) return;
            while (rest != 0) : (rest &= rest - 1) {
                const line: u4 = @intCast(@ctz(rest));
                // From here on a flag is a level, and has to end the sleep. This includes the one that a level sets
                // which is there already.
                self.io.set_sense(line, self.table[line].?.sense);
                self.io.set_wake(line, true);
                self.io.enable_interrupt(line);
            }
            self.is_enabled = self.io.is_line_enabled();
            self.io.set_line_enabled(true);
        }

        pub fn take_wake_lines(self: *Self) u16 {
            const armed = self.wake_lines;
            if (armed == 0) return 0;
            const taken = self.io.pending() & armed;
            var rest = armed;
            while (rest != 0) : (rest &= rest - 1) {
                const line: u4 = @intCast(@ctz(rest));
                self.io.disable_interrupt(line);
                self.io.set_wake(line, false);
                self.io.set_sense(line, .none);
            }
            // A level can still be on its way through the detector.
            self.io.wait_for_detector();
            rest = armed;
            while (rest != 0) : (rest &= rest - 1) self.io.clear_flag(@intCast(@ctz(rest)));
            // The NVIC keeps the interrupt pending without the flag. One of another line has to stay.
            self.io.clear_line_pending();
            if (self.io.pending() != 0) self.io.set_line_pending();
            self.io.set_line_enabled(self.is_enabled);
            return taken;
        }

        /// One pass over the lines whose flag is set on entry, so that no line can hold the CPU.
        pub fn interrupt(self: *Self) void {
            var entered = self.io.pending();
            while (entered != 0) : (entered &= entered - 1) {
                const line: u4 = @intCast(@ctz(entered));
                if (self.take(line)) |callback| callback.function(callback.context);
            }
        }

        /// An earlier callback of this pass can have detached the line, or attached it anew.
        fn take(self: *Self, line: u4) ?Callback {
            const cs = self.io.enter_critical_section();
            defer cs.leave();
            if (self.io.pending() & @as(u16, 1) << line == 0) return null;
            self.io.clear_flag(line);
            const entry = self.table[line] orelse return null;
            return entry.callback;
        }
    };
}

const Registers = struct {
    const regs = microzig.chip.peripherals.EIC;

    fn enter_critical_section(_: Registers) microzig.interrupt.CriticalSection {
        return microzig.interrupt.enter_critical_section();
    }

    fn timeout(_: Registers, us: u32) time.Timeout {
        return .init(us);
    }

    fn open_bus_gate(_: Registers) void {
        clocks.open_bus(.eic);
    }

    fn connect_clock(_: Registers) clocks.Error!void {
        try clocks.connect(.EIC, .GCLK0);
    }

    fn is_synchronized(_: Registers) bool {
        return regs.STATUS.read().SYNCBUSY == 0;
    }

    fn reset(_: Registers) void {
        regs.CTRL.write(.{ .SWRST = 1, .ENABLE = 0 });
    }

    fn enable(_: Registers) void {
        regs.CTRL.write(.{ .SWRST = 0, .ENABLE = 1 });
    }

    fn enable_interrupt_line(_: Registers) void {
        if (comptime handler_installed()) microzig.interrupt.enable(.EIC);
    }

    fn is_line_enabled(_: Registers) bool {
        return microzig.cpu.interrupt.is_enabled(.EIC);
    }

    /// Unlike `microzig.interrupt.enable` this takes an image without the handler. Only with interrupts masked.
    fn set_line_enabled(_: Registers, enabled: bool) void {
        if (enabled) microzig.cpu.interrupt.enable(.EIC) else microzig.cpu.interrupt.disable(.EIC);
    }

    fn clear_line_pending(_: Registers) void {
        microzig.cpu.interrupt.clear_pending(.EIC);
    }

    fn set_line_pending(_: Registers) void {
        microzig.cpu.interrupt.set_pending(.EIC);
    }

    fn connect_pin(_: Registers, pin: Pin) void {
        pin.set_function(.a);
        pin.set_input_enable(true);
    }

    fn disconnect_pin(_: Registers, pin: Pin) void {
        pin.set_function(null);
    }

    /// Without the filter (ER 1.9.1).
    fn set_sense(_: Registers, line: u4, sense: Sense) void {
        const config = &regs.CONFIG[line / 8];
        const shift = 4 * @as(u5, line % 8);
        config.write_raw(config.raw & ~(@as(u32, 0xf) << shift) | @as(u32, @backingInt(sense)) << shift);
    }

    fn set_event_output(_: Registers, line: u4, enabled: bool) void {
        const others = regs.EVCTRL.raw & ~mask(line);
        regs.EVCTRL.write_raw(if (enabled) others | mask(line) else others);
    }

    fn set_wake(_: Registers, line: u4, enabled: bool) void {
        const others = regs.WAKEUP.raw & ~mask(line);
        regs.WAKEUP.write_raw(if (enabled) others | mask(line) else others);
    }

    /// Four periods of the generic clock and three of the bus clock (DS Table 21-2). Both are the CPU
    /// clock.
    fn wait_for_detector(_: Registers) void {
        for (0..8) |_| asm volatile ("nop");
    }

    fn clear_flag(_: Registers, line: u4) void {
        regs.INTFLAG.write_raw(mask(line));
    }

    fn enable_interrupt(_: Registers, line: u4) void {
        regs.INTENSET.write_raw(mask(line));
    }

    fn disable_interrupt(_: Registers, line: u4) void {
        regs.INTENCLR.write_raw(mask(line));
    }

    /// The lines whose flag is set and whose interrupt is on.
    fn pending(_: Registers) u16 {
        return @truncate(regs.INTFLAG.raw & regs.INTENSET.raw);
    }

    fn mask(line: u4) u32 {
        return @as(u32, 1) << line;
    }
};
