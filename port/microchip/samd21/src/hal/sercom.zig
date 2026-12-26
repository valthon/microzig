//! Pins, clocks, reset and time sharing of the serial blocks. See docs/design/samd21-sercom.md.
//! "DS" is DS40001882L.
const std = @import("std");
const microzig = @import("microzig");
const clocks = @import("clocks.zig");
const gpio = @import("gpio.zig");
const Pin = gpio.Pin;

/// A driver on a SERCOM. Its address is its identity.
pub const User = struct {
    /// Returns the driver's pins to GPIO. Runs with interrupts masked, when another driver takes
    /// the block or the driver leaves it.
    detach: *const fn () void,
    /// Only for a driver whose claim ends by itself: moves it toward that end. Runs with
    /// interrupts masked.
    advance: ?*const fn () void = null,
};

pub const Acquired = enum {
    /// The block still has the caller's settings and pins.
    ready,
    /// The caller resets and configures the block, then attaches its pins.
    configure,
};

/// Who holds one SERCOM, and whose settings are in it. `Io` masks interrupts and resets the block, so
/// that host tests can run it.
pub fn Sharing(comptime Io: type) type {
    return struct {
        const Self = @This();

        io: Io,
        owner: ?*const User = null,
        last_user: ?*const User = null,

        /// For a driver's `init`: takes the block from its last user and puts the driver's pins to
        /// rest. The two can have pins in common, so a `detach` alone would leave the last user with a
        /// block that is `ready` and pins that are not.
        pub fn enter(self: *Self, user: *const User) error{Busy}!void {
            const cs = self.io.enter_critical_section();
            defer cs.leave();
            if (self.owner != null) return error.Busy;
            if (self.last_user) |last| self.vacate(last);
            user.detach();
        }

        pub fn acquire(self: *Self, user: *const User) error{Busy}!Acquired {
            const cs = self.io.enter_critical_section();
            defer cs.leave();
            if (self.owner != null) return error.Busy;
            self.owner = user;
            if (self.last_user == user) return .ready;
            if (self.last_user) |last| last.detach();
            self.last_user = user;
            return .configure;
        }

        /// Keeps the settings and pins, for the next `acquire` of the same driver.
        pub fn release(self: *Self, user: *const User) void {
            const cs = self.io.enter_critical_section();
            defer cs.leave();
            if (self.owner != user) @panic("released a SERCOM that another driver holds");
            self.owner = null;
        }

        /// Gives the block and the pins back: at the end of a driver, or after an error, so that the
        /// next `acquire` configures the block again. Does nothing if another driver has taken the
        /// block since.
        pub fn leave(self: *Self, user: *const User) void {
            const cs = self.io.enter_critical_section();
            defer cs.leave();
            // `acquire` sets `last_user`, so nobody else holds the claim if it is this driver.
            if (self.last_user != user) return;
            self.vacate(user);
        }

        fn vacate(self: *Self, last: *const User) void {
            // First, because a disabled block lets its outputs float.
            last.detach();
            // The next user resets the block again and sees a failure.
            self.io.reset() catch {};
            self.last_user = null;
            self.owner = null;
        }

        /// For a caller that waits for the block. False if the claim does not end by itself.
        pub fn advance(self: *Self) bool {
            const cs = self.io.enter_critical_section();
            defer cs.leave();
            const owner = self.owner orelse return true;
            const step = owner.advance orelse return false;
            step();
            return true;
        }
    };
}

/// Far above the few core clock cycles of a synchronization (DS 25.6.8).
const sync_limit = 1_000;

pub fn Block(comptime number: u3) type {
    if (number > 5) @compileError("the ATSAMD21G18A has SERCOM0 to SERCOM5");
    return struct {
        const name = std.fmt.comptimePrint("{d}", .{number});
        pub const regs = @field(microzig.chip.peripherals, "SERCOM" ++ name);
        // `CTRLA`, `SYNCBUSY` and `DBGCTRL` have these bits in every mode.
        const common = &regs.SPIM;

        var sharing: Sharing(Registers) = .{ .io = .{} };

        pub fn enter(user: *const User) error{Busy}!void {
            try sharing.enter(user);
        }

        pub fn acquire(user: *const User) error{Busy}!Acquired {
            return sharing.acquire(user);
        }

        pub fn release(user: *const User) void {
            sharing.release(user);
        }

        pub fn leave(user: *const User) void {
            sharing.leave(user);
        }

        pub fn advance() bool {
            return sharing.advance();
        }

        /// Opens the bus gate and connects the core clock. Drivers that share the block need the same
        /// generator. Neither is closed again: another driver can use the block, and the slow clock of
        /// all SERCOMs is one channel (DS 15.8.3, ER 1.5.1).
        pub fn connect(generator: clocks.Generator) clocks.Error!void {
            {
                const cs = microzig.interrupt.enter_critical_section();
                defer cs.leave();
                // DS 11.6.2.3. An image that started without a reset can inherit the protection.
                clocks.enable_bus(.pac2);
                defer clocks.disable_bus(.pac2);
                clocks.clear_protection(microzig.chip.peripherals.PAC2, @as(u32, 1) << (2 + number));
            }
            clocks.enable_bus(@field(clocks.Bus, "sercom" ++ name));
            try clocks.connect(@field(clocks.Channel, "SERCOM" ++ name ++ "_CORE"), generator);
        }

        /// Disables the block and gives every register but the claim's pins its reset value.
        pub fn reset() error{Timeout}!void {
            common.CTRLA.write_raw(1); // SWRST
            // DS 27.8.1. Other registers answer with a bus error until the reset has ended.
            for (0..sync_limit) |_| {
                if (common.SYNCBUSY.read().SWRST == 0 and common.CTRLA.read().SWRST == 0) break;
            } else return error.Timeout;
            // The reset leaves this register alone (DS 27.8.11), and a set bit stops the baud generator
            // while a debugger halts the CPU (ER 1.15.2).
            common.DBGCTRL.write(.{ .DBGSTOP = 0 });
        }

        /// Waits for all of the synchronized registers.
        pub fn synchronize() error{Timeout}!void {
            for (0..sync_limit) |_| {
                if (common.SYNCBUSY.raw == 0) return;
            }
            return error.Timeout;
        }

        /// The driver's settings have to be in place, since the pin follows the block from here on.
        pub fn attach(comptime pin: Pin, comptime pad: u2) void {
            const function = comptime pad_function(pin, number, pad) orelse
                @compileError(std.fmt.comptimePrint("P{c}{d:0>2} is not SERCOM{d} PAD[{d}] on this chip (DS Table 7-1)", .{
                    std.ascii.toUpper(@tagName(pin.port)[0]), pin.number, number, pad,
                }));
            pin.set_input_enable(true);
            pin.set_function(function);
        }

        const Registers = struct {
            fn enter_critical_section(_: Registers) microzig.interrupt.CriticalSection {
                return microzig.interrupt.enter_critical_section();
            }

            fn reset(_: Registers) error{Timeout}!void {
                return Block(number).reset();
            }
        };
    };
}

/// The multiplexer setting that connects a pin to a pad, or `null` if there is none.
pub fn pad_function(pin: Pin, number: u3, pad: u2) ?Pin.Function {
    for (pads) |entry| {
        if (entry.port != pin.port or entry.number != pin.number) continue;
        inline for (.{ .c, .d }) |function| {
            const connection: ?Pad = @field(entry, @tagName(function));
            if (connection) |found| {
                if (found.sercom == number and found.pad == pad) return function;
            }
        }
    }
    return null;
}

/// The pad of a pin on this SERCOM, or `null` if it has none. No pin has two.
pub fn find_pad(pin: Pin, number: u3) ?u2 {
    for (0..4) |pad| {
        if (pad_function(pin, number, @intCast(pad)) != null) return @intCast(pad);
    }
    return null;
}

const Pad = struct { sercom: u3, pad: u2 };

const PinPads = struct {
    port: @FieldType(Pin, "port"),
    number: u5,
    c: ?Pad,
    d: ?Pad,
};

/// DS Table 7-1, the pins of the 48-pin package. Functions C and D.
const pads = blk: {
    var list: []const PinPads = &.{};
    // First pin of four in a row, then the SERCOM of each function. The pad counts up from `pad`.
    for ([_]struct { @FieldType(Pin, "port"), u5, u5, u2, ?u3, ?u3 }{
        .{ .a, 0, 2, 0, null, 1 },
        .{ .a, 4, 4, 0, null, 0 },
        .{ .a, 8, 4, 0, 0, 2 },
        .{ .a, 12, 4, 0, 2, 4 },
        .{ .a, 16, 4, 0, 1, 3 },
        .{ .a, 20, 2, 2, 5, 3 },
        .{ .a, 22, 4, 0, 3, 5 },
        .{ .a, 30, 2, 2, null, 1 },
        .{ .b, 2, 2, 0, null, 5 },
        .{ .b, 8, 2, 0, null, 4 },
        .{ .b, 10, 2, 2, null, 4 },
        .{ .b, 22, 2, 2, null, 5 },
    }) |run| {
        const port, const first, const count, const pad, const c, const d = run;
        for (0..count) |i| {
            list = list ++ &[_]PinPads{.{
                .port = port,
                .number = first + i,
                .c = if (c) |sercom| .{ .sercom = sercom, .pad = pad + i } else null,
                .d = if (d) |sercom| .{ .sercom = sercom, .pad = pad + i } else null,
            }};
        }
    }
    break :blk list[0..list.len].*;
};

const testing = std.testing;

fn pa(number: u5) Pin {
    return .{ .port = .a, .number = number };
}

fn pb(number: u5) Pin {
    return .{ .port = .b, .number = number };
}

test "pads of the Circuit Playground Express, and pins without the pad" {
    const Case = struct { Pin, u3, u2, ?Pin.Function };
    for ([_]Case{
        .{ pa(0), 1, 0, .d },
        .{ pa(1), 1, 1, .d },
        .{ pa(16), 3, 0, .d },
        .{ pa(20), 3, 2, .d },
        .{ pa(21), 3, 3, .d },
        .{ pb(23), 5, 3, .d },
        .{ pb(2), 5, 0, .d },
        .{ pb(3), 5, 1, .d },
        .{ pb(8), 4, 0, .d },
        .{ pb(9), 4, 1, .d },
        .{ pa(5), 0, 1, .d },
        .{ pa(6), 0, 2, .d },
        .{ pa(7), 0, 3, .d },
        // The second SERCOM of a pin.
        .{ pa(16), 1, 0, .c },
        .{ pa(20), 5, 2, .c },
        .{ pa(25), 3, 3, .c },
        .{ pa(31), 1, 3, .d },
        // The wrong pad, the wrong SERCOM, no serial function, and pins this package does not have.
        .{ pa(16), 3, 1, null },
        .{ pa(16), 2, 0, null },
        .{ pa(2), 1, 2, null },
        .{ pa(28), 3, 0, null },
        .{ pb(16), 5, 0, null },
        .{ pb(0), 5, 2, null },
    }) |case| {
        const pin, const sercom, const pad, const function = case;
        try testing.expectEqual(function, pad_function(pin, sercom, pad));
        if (function != null) try testing.expectEqual(pad, find_pad(pin, sercom));
    }
    try testing.expectEqual(null, find_pad(pa(16), 2));
}

/// Two drivers on one block, and what the block and the pins see.
const Bench = struct {
    const Driver = struct {
        /// Both have the same pins, so each `detach` takes them from both.
        var attached: [2]bool = undefined;
        var detached: ?usize = undefined;
        var advanced: usize = undefined;
        var masked: bool = undefined;

        fn detach(comptime index: usize) *const fn () void {
            return &struct {
                fn detach() void {
                    std.debug.assert(masked);
                    detached = index;
                    attached = @splat(false);
                }
            }.detach;
        }

        fn advance() void {
            std.debug.assert(masked);
            advanced += 1;
        }
    };

    const users = [2]User{
        .{ .detach = Driver.detach(0) },
        .{ .detach = Driver.detach(1), .advance = Driver.advance },
    };

    const Model = struct {
        resets: *usize,

        const CriticalSection = struct {
            was_masked: bool,

            fn leave(cs: CriticalSection) void {
                Driver.masked = cs.was_masked;
            }
        };

        fn enter_critical_section(_: Model) CriticalSection {
            defer Driver.masked = true;
            return .{ .was_masked = Driver.masked };
        }

        fn reset(io: Model) error{Timeout}!void {
            std.debug.assert(Driver.masked);
            // The disabled block no longer drives its pins.
            std.debug.assert(!Driver.attached[0] and !Driver.attached[1]);
            io.resets.* += 1;
        }
    };

    const Action = enum { enter, acquire, release, leave };

    resets: usize = 0,
    sharing: Sharing(Model) = undefined,
    owner: ?usize = null,
    /// The driver that configured the block last, unless it has left.
    configured: ?usize = null,

    fn init(bench: *Bench) void {
        bench.sharing = .{ .io = .{ .resets = &bench.resets } };
        Driver.attached = @splat(false);
        Driver.detached = null;
        Driver.advanced = 0;
        Driver.masked = false;
    }

    fn act(bench: *Bench, driver: usize, action: Action) !void {
        const user = &users[driver];
        const other_attached = Driver.attached[1 - driver];
        switch (action) {
            .enter => {
                const resets = bench.resets;
                if (bench.owner != null) {
                    try testing.expectError(error.Busy, bench.sharing.enter(user));
                    try testing.expectEqual(resets, bench.resets);
                } else {
                    try bench.sharing.enter(user);
                    // Its pins have their idle levels now, whoever had them.
                    try testing.expectEqual(driver, Driver.detached);
                    try testing.expectEqual(resets + @intFromBool(bench.configured != null), bench.resets);
                    bench.configured = null;
                }
            },
            .acquire => if (bench.owner != null) {
                try testing.expectError(error.Busy, bench.sharing.acquire(user));
            } else {
                const acquired = try bench.sharing.acquire(user);
                try testing.expectEqual(if (bench.configured == driver) Acquired.ready else .configure, acquired);
                try testing.expect(!Driver.attached[1 - driver]);
                bench.owner = driver;
                bench.configured = driver;
                Driver.attached[driver] = true;
            },
            // Only the owner releases.
            .release => if (bench.owner == driver) {
                bench.sharing.release(user);
                bench.owner = null;
                try testing.expect(Driver.attached[driver]);
            },
            .leave => {
                const resets = bench.resets;
                bench.sharing.leave(user);
                const own = bench.configured == driver;
                try testing.expectEqual(resets + @intFromBool(own), bench.resets);
                if (own) {
                    bench.configured = null;
                    bench.owner = null;
                }
                try testing.expect(!Driver.attached[driver]);
                try testing.expectEqual(other_attached, Driver.attached[1 - driver]);
            },
        }
        try testing.expect(!(Driver.attached[0] and Driver.attached[1]));
        try testing.expect(!Driver.masked);
        // Otherwise the next `acquire` would find the settings in place, but not the pins.
        for (Driver.attached, 0..) |attached, index| try testing.expectEqual(bench.configured == index, attached);
        // The holder ends by itself only if it has an `advance`.
        const advanced = Driver.advanced;
        try testing.expectEqual(bench.owner != 0, bench.sharing.advance());
        try testing.expectEqual(advanced + @intFromBool(bench.owner == 1), Driver.advanced);
    }
};

test "every order of enter, acquire, release and leave of two drivers" {
    const action_count = @typeInfo(Bench.Action).@"enum".field_names.len;
    const length = 6;
    for (0..std.math.pow(usize, 2 * action_count, length)) |order| {
        var bench: Bench = .{};
        bench.init();
        var rest = order;
        for (0..length) |_| {
            const step = rest % (2 * action_count);
            rest /= 2 * action_count;
            try bench.act(step / action_count, @fromBackingInt(@as(u2, @intCast(step % action_count))));
        }
    }
}
