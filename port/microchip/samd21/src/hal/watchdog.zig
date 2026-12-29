//! Watchdog timer. See docs/design/samd21-watchdog.md. "DS" is DS40001882L.
const std = @import("std");
const microzig = @import("microzig");
const clocks = @import("clocks.zig");
const reset_controller = @import("reset.zig");

pub const Error = clocks.Error || error{
    /// It runs until the next power-up with other settings than these.
    AlwaysOn,
};

/// A length in cycles of the watchdog's clock, `CONFIG.PER` in DS 18.8.2.
pub const Period = enum(u4) {
    @"8",
    @"16",
    @"32",
    @"64",
    @"128",
    @"256",
    @"512",
    @"1024",
    @"2048",
    @"4096",
    @"8192",
    @"16384",

    pub fn cycles(period: Period) u15 {
        return @as(u15, 8) << @backingInt(period);
    }

    /// The shortest period that lets the program feed every `us` microseconds, however fast the oscillator runs at up to
    /// 85 °C.
    pub fn at_least(comptime us: u64, comptime clock: Clock) Period {
        return comptime shortest(us, clock.divider) orelse
            @compileError(std.fmt.comptimePrint("no period of this watchdog clock is sure to last {d} us", .{us}));
    }
};

/// Generator 0 is the CPU clock.
pub const Generator = enum(u4) { GCLK1 = 1, GCLK2, GCLK3, GCLK4, GCLK5, GCLK6, GCLK7, GCLK8 };

/// Divides OSCULP32K, which always runs and has nominally 32.768 kHz.
pub const Clock = struct {
    /// The driver sets it up. Generator 2 has 32 kHz already, and takes no other divider. The image must not
    /// use any other one for anything else, unless with the same settings.
    generator: Generator = .GCLK2,
    /// Up to 32, for 1 kHz.
    divider: u8 = 1,
    /// Keeps the generator and the watchdog's channel as they are until the next power-up, in this image and the
    /// ones after it. Without the lock, `hal.init` can stop a watchdog that was started before.
    lock: bool = false,
};

pub const Config = struct {
    clock: Clock = .{},
    /// The time-out. In the window mode it begins when the closed window ends.
    period: Period,
    /// Selects the window mode: a feed resets the chip if it comes earlier than this after the one before.
    closed_window: ?Period = null,
    early_warning: ?EarlyWarning = null,
    /// Only a loss of power ends it then. A UF2 bootloader does not feed the watchdog, so its drive does not stay.
    always_on: bool = false,
};

pub const EarlyWarning = struct {
    /// Since the last feed. Null in the window mode, where the warning comes when the window opens.
    after: ?Period = null,
    /// Runs in the WDT handler, once in each period, and may feed. It can still come in the first cycles
    /// after a feed. Without it, use `has_warned`.
    callback: ?*const fn () void = null,
};

/// Turns the watchdog on, or on again with new settings, whatever left it running. Works with interrupts masked,
/// and before `hal.init` if the clock is locked. A warning that comes during `hal.init` calls back at its end.
/// An error leaves the watchdog off, unless it is always on or takes no writes.
pub fn start(comptime config: Config) Error!void {
    comptime {
        if (problem(config)) |text| @compileError(text);
        if (config.early_warning) |warning| if (warning.callback != null and !handler_installed())
            @compileError("a watchdog callback needs `.WDT = .{ .c = hal.watchdog.interrupt }` in microzig_options.interrupts");
    }
    try state.start(config);
}

/// Starts the period again. Any context but NMI and HardFault may call it, at any time, and it never waits.
/// It does nothing while the watchdog is off. In the closed window it resets the chip.
pub fn feed() void {
    state.feed();
}

/// Whether the early warning has come since the last feed. In the window mode this says that the window is open. In
/// the normal mode a warning can still come in the first cycles after a feed.
/// Not for a config with a callback, whose handler clears the flag.
pub fn has_warned() bool {
    return state.has_warned();
}

pub fn stop() error{ Timeout, AlwaysOn }!void {
    try state.stop();
}

/// Any context may call it, and it never waits. In a handler it is also true while `start` or `stop` waits, and
/// anywhere after one of them has failed with `Timeout`.
pub fn is_running() bool {
    return state.is_running();
}

/// Resets the chip at once. The cause is `watchdog` if the watchdog runs, otherwise `system_request`.
pub fn reset() noreturn {
    microzig.cpu.interrupt.disable_interrupts();
    microzig.cpu.dsb();
    state.expire();
    reset_controller.request();
}

/// Install it as `microzig_options.interrupts.WDT`.
pub fn interrupt() callconv(.c) void {
    state.interrupt();
}

/// `hal.init` calls this, because it disables every line of the NVIC. There is no code if the handler is not installed.
pub fn enable_line() void {
    if (comptime handler_installed()) state.enable_line();
}

/// What a config promises for the temperatures up to 85 °C, in microseconds between the calls.
pub const Times = struct {
    /// Zero in the normal mode. In the window mode, a feed this late after the one before is safe.
    feed_after_us: u64,
    /// A feed this early after the one before, or after `start`, is in time. If this is less than
    /// `feed_after_us`, feed by the early warning instead.
    feed_before_us: u64,
    /// Without a feed the chip has reset by then.
    resets_by_us: u64,
};

pub fn times(config: Config) Times {
    const divider = config.clock.divider;
    const closed: u32 = if (config.closed_window) |window| window.cycles() else 0;
    const total = closed + config.period.cycles();
    return .{
        .feed_after_us = if (closed == 0) 0 else longest_us(closed + margin, divider),
        .feed_before_us = shortest_us(total - margin, divider),
        .resets_by_us = longest_us(total + margin, divider),
    };
}

/// OSCULP32K from -40 to 85 °C and over the supply (DS Table 37-56). In the grades for more, it is specified up to
/// 40,305 Hz (DS Tables 38-28 and 39-43).
const min_hz = 25_559;
const max_hz = 38_011;

/// Cycles. SYNCBUSY stays set for up to six after a write (DS 14.3.1.8), and the driver drops a feed in that time. The
/// period then runs from the write before, up to six cycles earlier. When in that time a write acts does not matter,
/// because it delays both feeds alike, but for one cycle. The last one is for the phase of the counter.
const margin = 8;

fn shortest_us(cycles: u64, divider: u8) u64 {
    return cycles * @max(divider, 1) * 1_000_000 / max_hz;
}

fn longest_us(cycles: u64, divider: u8) u64 {
    return std.math.divCeil(u64, cycles * @max(divider, 1) * 1_000_000, min_hz) catch unreachable;
}

pub fn shortest(us: u64, divider: u8) ?Period {
    return for (std.enums.values(Period)) |period| {
        if (shortest_us(period.cycles() - margin, divider) >= us) break period;
    } else null;
}

/// Why the block cannot run this config.
pub fn problem(config: Config) ?[]const u8 {
    if (config.clock.generator == .GCLK2 and config.clock.divider > 1)
        return "generator 2 has 32 kHz for the I2C time-outs; use another one for a slower watchdog";
    if (config.always_on and !config.clock.lock)
        return "an always-on watchdog needs `clock.lock`, because its clock must never stop (DS 18.6.3.1)";
    if (times(config).feed_before_us == 0)
        return "no feed is sure to be in time in so short a period";
    const warning = config.early_warning orelse return null;
    if (config.closed_window != null)
        return if (warning.after == null) null else "in the window mode the warning comes when the window opens; leave `after` null";
    const after = warning.after orelse return "in the normal mode the early warning needs `after`";
    return if (after.cycles() < config.period.cycles()) null else "the early warning has to come before the end of the period";
}

fn handler_installed() bool {
    const handler = microzig.options.interrupts.WDT orelse return false;
    return handler.c == &interrupt;
}

var state: State(Registers) = .{ .io = .{} };

/// Reads of STATUS. Six cycles at 799 Hz, the slowest generator, are 7.5 ms. The reads take more than 20 ms
/// at 48 MHz. There is no time base before `hal.init`.
pub const wait_limit = 200_000;

pub const Control = struct {
    enabled: bool = false,
    window: bool = false,
    always_on: bool = false,

    fn runs(control: Control) bool {
        return control.enabled or control.always_on;
    }
};

/// The fields as they are, because the user row can have loaded values that `Period` does not have.
pub const Settings = struct {
    period: u4,
    closed_window: u4,
    warning: u4,
};

/// The state machine. `Io` makes the register accesses, one for each call, so that host tests can run it on
/// a model of the watchdog.
pub fn State(comptime Io: type) type {
    return struct {
        const Self = @This();

        io: Io,
        /// Written while the interrupt is off.
        callback: ?*const fn () void = null,

        pub fn start(self: *Self, comptime config: Config) Error!void {
            self.io.open_bus();
            try self.settle(config.clock);
            const inherited = self.io.control();
            if (inherited.always_on) return self.adopt(config);
            if (inherited.enabled) {
                try self.turn_off();
                try self.settle(config.clock);
                self.io.clear_flag();
            }
            self.io.connect_clock(config.clock) catch |err| {
                if (err != error.ChannelInUse) return err;
                // This gives the channel the CPU clock for a moment, so the watchdog has to be off.
                try self.io.disconnect_clock();
                try self.io.connect_clock(config.clock);
            };
            const window = config.closed_window != null;
            // The watchdog is off from here on, so no feed writes. DS 18.6.2.1 discards a change of WEN while it is on
            // or being turned on.
            if (self.io.control().window != window) {
                self.io.set_control(.{ .window = window });
                try self.wait();
            }
            // The longest one never comes before the end of a period.
            self.io.set_warning(if (config.early_warning) |warning| warning.after orelse .@"16384" else .@"16384");
            self.io.set_periods(config.period, config.closed_window orelse .@"8");
            // DS 18.8.2 has this write synchronize, and DS 18.6.5 does not.
            try self.wait();
            self.io.clear_flag();
            self.set_callback(config);
            self.io.set_control(.{ .enabled = !config.always_on, .always_on = config.always_on, .window = window });
            try self.wait();
        }

        /// DS 18.6.3.1. Nothing but the interrupt can change.
        fn adopt(self: *Self, comptime config: Config) Error!void {
            const settings = self.io.settings();
            if (self.io.control().window != (config.closed_window != null)) return error.AlwaysOn;
            if (settings.period != @backingInt(config.period)) return error.AlwaysOn;
            if (config.closed_window) |window| if (settings.closed_window != @backingInt(window)) return error.AlwaysOn;
            if (config.early_warning) |warning| if (warning.after) |after| if (settings.warning != @backingInt(after)) return error.AlwaysOn;
            try self.io.connect_clock(config.clock);
            self.set_callback(config);
            if (config.closed_window == null) self.feed();
        }

        fn set_callback(self: *Self, comptime config: Config) void {
            self.io.disable_interrupt();
            self.callback = if (config.early_warning) |warning| warning.callback else null;
            if (self.callback == null) return;
            self.io.enable_interrupt();
            self.io.enable_line();
        }

        /// A warning that came while the line was off has left its flag, so the handler runs now.
        pub fn enable_line(self: *Self) void {
            if (self.callback != null) self.io.enable_line();
        }

        pub fn stop(self: *Self) error{ Timeout, AlwaysOn }!void {
            try self.wait();
            const control = self.io.control();
            if (control.always_on) return error.AlwaysOn;
            if (!control.enabled) return;
            try self.turn_off();
            try self.wait();
            self.io.clear_flag();
        }

        /// It counts until the write has arrived, so the warning can set the flag once more. Clear it after that.
        fn turn_off(self: *Self) error{Timeout}!void {
            const cs = try self.synchronized();
            defer cs.leave();
            self.io.disable_interrupt();
            // Otherwise a handler that is pending already would clear it, and hold the bus.
            self.io.clear_flag();
            self.io.set_control(.{});
        }

        pub fn feed(self: *Self) void {
            const cs = self.io.enter_critical_section();
            defer cs.leave();
            // DS 18.6.5. The write would hold the bus. What is under way restarts the period as well.
            if (self.io.is_busy()) return;
            // Without a clock the write would never end.
            if (!self.io.control().runs()) return;
            self.io.clear_flag();
            self.io.clear(key);
        }

        pub fn has_warned(self: *Self) bool {
            return self.io.has_flag();
        }

        pub fn is_running(self: *Self) bool {
            // DS 14.3.1.2. A read of CTRL waits for a write of it. Only the foreground writes it, so none begins here.
            return self.io.is_busy() or self.io.control().runs();
        }

        pub fn interrupt(self: *Self) void {
            // A feed can have cleared it since the interrupt became pending.
            if (!self.io.has_flag()) return;
            self.io.clear_flag();
            if (self.callback) |callback| callback();
        }

        /// Returns if the watchdog does not reset the chip.
        pub fn expire(self: *Self) void {
            {
                const cs = self.synchronized() catch return;
                defer cs.leave();
                if (!self.io.control().runs()) return;
                // DS 18.6.2.4. Any value but the key resets at once.
                self.io.clear(0);
            }
            // The reset can come later than the end of the synchronization.
            for (0..wait_limit) |_| _ = self.io.is_busy();
        }

        /// A write waits for good while the watchdog has no clock, as after a reset of GCLK.
        fn settle(self: *Self, comptime clock: Clock) Error!void {
            self.wait() catch {
                try self.io.connect_clock(clock);
                try self.wait();
            };
        }

        fn wait(self: *Self) error{Timeout}!void {
            (try self.synchronized()).leave();
        }

        /// Returns inside a critical section in which CTRL and CLEAR can be written without holding the bus.
        fn synchronized(self: *Self) error{Timeout}!@TypeOf(@as(Io, undefined).enter_critical_section()) {
            for (0..wait_limit) |_| {
                const cs = self.io.enter_critical_section();
                if (!self.io.is_busy()) return cs;
                cs.leave();
            }
            return error.Timeout;
        }
    };
}

pub const key = 0xa5;

const Registers = struct {
    const regs = microzig.chip.peripherals.WDT;

    fn enter_critical_section(_: Registers) microzig.interrupt.CriticalSection {
        return microzig.interrupt.enter_critical_section();
    }

    fn open_bus(_: Registers) void {
        clocks.open_bus(.wdt);
    }

    fn connect_clock(_: Registers, comptime clock: Clock) clocks.Error!void {
        const generator: clocks.Generator = @fromBackingInt(@backingInt(clock.generator));
        if (clock.generator != .GCLK2) {
            try clocks.configure_generator(generator, .OSCULP32K, clock.divider);
        } else if (!try clocks.generator_has(generator, .OSCULP32K, 1)) {
            return error.ChannelLocked;
        }
        if (clock.lock) try clocks.lock(.WDT, generator) else try clocks.connect(.WDT, generator);
    }

    fn disconnect_clock(_: Registers) clocks.Error!void {
        try clocks.disconnect(.WDT);
    }

    fn is_busy(_: Registers) bool {
        return regs.STATUS.read().SYNCBUSY != 0;
    }

    fn control(_: Registers) Control {
        const value = regs.CTRL.read();
        return .{ .enabled = value.ENABLE != 0, .window = value.WEN != 0, .always_on = value.ALWAYSON != 0 };
    }

    fn set_control(_: Registers, value: Control) void {
        regs.CTRL.write(.{
            .ENABLE = @intFromBool(value.enabled),
            .WEN = @intFromBool(value.window),
            .ALWAYSON = @intFromBool(value.always_on),
        });
    }

    fn settings(_: Registers) Settings {
        const config = regs.CONFIG.read();
        return .{
            .period = @backingInt(config.PER),
            .closed_window = @backingInt(config.WINDOW),
            .warning = @backingInt(regs.EWCTRL.read().EWOFFSET),
        };
    }

    fn set_warning(_: Registers, warning: Period) void {
        regs.EWCTRL.write(.{ .EWOFFSET = @fromBackingInt(@backingInt(warning)) });
    }

    fn set_periods(_: Registers, period: Period, closed_window: Period) void {
        regs.CONFIG.write(.{
            .PER = @fromBackingInt(@backingInt(period)),
            .WINDOW = @fromBackingInt(@backingInt(closed_window)),
        });
    }

    fn clear(_: Registers, value: u8) void {
        regs.CLEAR.write_raw(value);
    }

    fn has_flag(_: Registers) bool {
        return regs.INTFLAG.read().EW != 0;
    }

    fn clear_flag(_: Registers) void {
        regs.INTFLAG.write(.{ .EW = 1 });
    }

    fn enable_interrupt(_: Registers) void {
        regs.INTENSET.write(.{ .EW = 1 });
    }

    fn enable_line(_: Registers) void {
        microzig.interrupt.enable(.WDT);
    }

    fn disable_interrupt(_: Registers) void {
        regs.INTENCLR.write(.{ .EW = 1 });
    }
};
