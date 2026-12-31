//! The level of BOD33, the detector that resets the chip when its supply falls too low. See "Supply" in
//! docs/design/samd21.md. "DS" is DS40001882L, "ER" is DS80000760M.
const std = @import("std");
const microzig = @import("microzig");
const clocks = @import("clocks.zig");
const clock = @import("clock_config.zig");

pub const Config = struct {
    /// The least supply in regular operation, with all its dips. The detector resets nothing from here up, whatever the
    /// tolerance of the part.
    supply_mv: u16,
    /// The detector resets the chip before the supply falls below this. Null: what the CPU clock and its wait states need.
    floor_mv: ?u16 = null,
};

pub const Error = error{
    /// The detector reports a supply below the new level. The setting that was found is back, with its action.
    SupplyTooLow,
    /// The detector did not take a write, or never got ready. The setting that was found is back, with its action.
    Timeout,
    /// As one of the others, and the detector did not take the setting that was found either. It may be off, or have no
    /// action. Only a reset is sure to end that.
    NotRestored,
};

/// Turns the detector on with the level for this supply, and with a reset as its action. Every reset brings the level of
/// the user row back, so each start of the image calls this, before it writes flash. The user row stays as it is.
///
/// Foreground code only, and one call at a time. For the time of the call the chip has no guard against a low supply. It
/// works in every sleep mode but standby, and there as well if RUNSTDBY was set before.
///
/// An error puts the setting back that was found. If that has a reset as its action, and the supply is below its level as
/// well, the chip resets, as it would have without the call.
pub fn set(comptime config: Config) Error!void {
    comptime {
        if (problem(config, image_needs_mv())) |text| @compileError(text);
    }
    return state.set(config, comptime image_needs_mv());
}

pub const CheckError = error{
    /// It is off, or looks at the supply only now and then.
    BrownOutDetectorOff,
    /// It sees a low supply, but does not reset the chip.
    BrownOutWithoutReset,
    /// The CPU can read wrong instructions from flash at a supply that the detector allows.
    BrownOutLevelTooLow,
};

/// Whether the detector resets the chip before its supply is too low for the CPU clock and the present wait states.
pub fn check() CheckError!void {
    return state.check();
}

/// The level that `set` chooses for this configuration on this chip.
pub fn level_of(comptime config: Config) u6 {
    return Group.of(Registers.revision()).level_for(config.floor_mv orelse comptime image_needs_mv()).?;
}

/// Writes a whole setting without a reset on the way, for a measurement of the supply. A program calls `set`, and has the
/// same errors.
pub fn configure(control: Control) Error!void {
    return state.configure(control);
}

/// Puts a setting back that `read_control` gave before. Its action is in force at once, whatever the supply is.
pub fn restore(found: Control) error{NotRestored}!void {
    return state.restore(found);
}

pub fn read_control() Control {
    return Registers.read_control();
}

pub fn read_status() Status {
    return Registers.read_status();
}

const state: State(Registers) = .{};

/// `Io` makes the register accesses, so that host tests can run this on a model.
pub fn State(comptime Io: type) type {
    return struct {
        const Self = @This();

        pub fn set(self: Self, config: Config, image_mv: u16) Error!void {
            const group = Group.of(Io.revision());
            return self.configure(.{
                .enable = true,
                .hysteresis = true,
                .action = .reset,
                .run_in_standby = Io.read_control().run_in_standby,
                .level = group.level_for(config.floor_mv orelse image_mv).?,
            });
        }

        pub fn configure(self: Self, target: Control) Error!void {
            // Nothing is written yet if this fails.
            try wait_synced();
            const found = Io.read_control();
            change(target, .when_supply_is_good) catch |err| {
                try self.restore(found);
                return err;
            };
        }

        pub fn restore(_: Self, found: Control) error{NotRestored}!void {
            change(found, .at_once) catch return error.NotRestored;
        }

        pub fn check(_: Self) CheckError!void {
            const control = Io.read_control();
            if (!control.enable or control.sampling) return error.BrownOutDetectorOff;
            if (control.action != .reset) return error.BrownOutWithoutReset;
            const needed = Io.least_supply_mv() orelse return error.BrownOutLevelTooLow;
            if (Group.of(Io.revision()).falling_min_mv(control.level) < needed) return error.BrownOutLevelTooLow;
        }

        /// DS 17.8.14 wants the detector off while its level changes. A new setting gets its action only when the detector is
        /// ready and sees a good supply, so that the change resets nothing.
        fn change(target: Control, action: enum { when_supply_is_good, at_once }) error{ SupplyTooLow, Timeout }!void {
            var off = Io.read_control();
            off.enable = false;
            off.action = .none;
            off.sampling_clock = false;
            try write(off);

            var next = target;
            next.enable = false;
            next.action = .none;
            try write(next);
            if (!target.enable) return write(target);

            next.enable = true;
            try write(next);
            if (action == .when_supply_is_good and target.action != .none and !target.sampling) try wait_for_good_supply();
            try write(target);
        }

        /// The detector ignores a write while an earlier one is under way (DS 17.6.9.3).
        fn write(control: Control) error{Timeout}!void {
            try wait_synced();
            Io.write_control(control);
            try wait_synced();
            var taken = Io.read_control();
            // CEN reads as what the clock does, which can be later (DS 17.8.14).
            taken.sampling_clock = control.sampling_clock;
            if (taken != control) return error.Timeout;
        }

        fn wait_synced() error{Timeout}!void {
            for (0..wait_limit) |_| {
                if (Io.read_status().synced) return;
            }
            return error.Timeout;
        }

        /// Many good reads in a row: the flags may still be those of the earlier level during the start-up time, which is
        /// some microseconds (DS Table 37-23).
        fn wait_for_good_supply() error{ SupplyTooLow, Timeout }!void {
            var good: usize = 0;
            var status: Status = undefined;
            for (0..wait_limit) |_| {
                status = Io.read_status();
                good = if (status.ready and !status.below) good + 1 else 0;
                if (good == settled_reads) return;
            }
            return if (status.ready) error.SupplyTooLow else error.Timeout;
        }
    };
}

/// Far above any time of the detector, at every CPU clock.
pub const wait_limit = 100_000;
/// Longer than the start-up time of the detector at 48 MHz, since a read of the bus takes several cycles.
pub const settled_reads = 200;

/// `BOD33`, DS 17.8.14.
pub const Control = packed struct(u32) {
    reserved0: u1 = 0,
    enable: bool = false,
    hysteresis: bool = false,
    action: Action = .none,
    reserved5: u1 = 0,
    run_in_standby: bool = false,
    reserved7: u1 = 0,
    sampling: bool = false,
    sampling_clock: bool = false,
    reserved10: u2 = 0,
    sampling_divider: u4 = 0,
    level: u6 = 0,
    reserved22: u10 = 0,

    pub const Action = enum(u2) { none, reset, interrupt, reserved };
};

/// `PCLKSR`, DS 17.8.4.
pub const Status = struct { synced: bool, ready: bool, below: bool };

/// Silicon revisions with a table of levels of their own. The data sheet has none for the revisions after G, which count
/// as G here: its levels have the wider tolerance.
pub const Group = enum {
    /// DS Table 37-21.
    a_to_f,
    /// DS Table 37-22.
    g_and_later,

    const Row = struct {
        level: u6,
        /// VBOD- at least: the supply can fall this far before the detector acts.
        falling_min_mv: u16,
        /// VBOD+ at most: from here up the detector never acts.
        rising_max_mv: u16,
    };

    /// `revision` as `DSU.DID` has it, from 0 for A.
    pub fn of(revision: u4) Group {
        return if (revision < 6) .a_to_f else .g_and_later;
    }

    fn rows(group: Group) *const [4]Row {
        return switch (group) {
            .a_to_f => &.{
                .{ .level = 6, .falling_min_mv = 1620, .rising_max_mv = 1745 },
                .{ .level = 7, .falling_min_mv = 1640, .rising_max_mv = 1779 },
                .{ .level = 39, .falling_min_mv = 2720, .rising_max_mv = 2920 },
                .{ .level = 48, .falling_min_mv = 3000, .rising_max_mv = 3300 },
            },
            .g_and_later => &.{
                .{ .level = 6, .falling_min_mv = 1590, .rising_max_mv = 1748 },
                .{ .level = 7, .falling_min_mv = 1620, .rising_max_mv = 1795 },
                .{ .level = 39, .falling_min_mv = 2680, .rising_max_mv = 2950 },
                .{ .level = 48, .falling_min_mv = 2980, .rising_max_mv = 3340 },
            },
        };
    }

    /// One step of the level (DS Table 37-23).
    const step_mv = 34;

    /// Zero for a level below the tables.
    pub fn falling_min_mv(group: Group, level: u6) u16 {
        const below, const above = group.around(level) orelse
            return if (level > 48) group.rows()[3].falling_min_mv else 0;
        if (below.level == level) return below.falling_min_mv;
        return between(level, below.level, above.level, below.falling_min_mv, above.falling_min_mv) - step_mv;
    }

    /// Null for a level outside the tables.
    pub fn rising_max_mv(group: Group, level: u6) ?u16 {
        const below, const above = group.around(level) orelse return null;
        if (below.level == level) return below.rising_max_mv;
        return between(level, below.level, above.level, below.rising_max_mv, above.rising_max_mv) + step_mv;
    }

    /// The least level that resets the chip before its supply falls below `floor_mv`.
    pub fn level_for(group: Group, floor_mv: u16) ?u6 {
        for (6..49) |level| {
            if (group.falling_min_mv(@intCast(level)) >= floor_mv) return @intCast(level);
        }
        return null;
    }

    fn around(group: Group, level: u6) ?struct { Row, Row } {
        const all = group.rows();
        if (level < all[0].level or level > all[all.len - 1].level) return null;
        for (all[0 .. all.len - 1], all[1..]) |below, above| {
            if (level < above.level) return .{ below, above };
        }
        return .{ all[all.len - 1], all[all.len - 1] };
    }

    /// The tables have no value for most levels. The straight line between two of their rows, with one step of margin in the
    /// callers, stands in for it.
    fn between(level: u32, level_0: u32, level_1: u32, mv_0: u32, mv_1: u32) u16 {
        return @intCast(mv_0 + (mv_1 - mv_0) * (level - level_0) / (level_1 - level_0));
    }
};

/// Why no revision of the chip, or not every one, can have such a detector.
pub fn problem(config: Config, image_mv: u16) ?[]const u8 {
    for (std.enums.values(Group)) |group| {
        const level = group.level_for(config.floor_mv orelse image_mv) orelse
            return "no brown-out level of the SAMD21 is sure to act at floor_mv (DS Tables 37-21 and 37-22)";
        if (group.rising_max_mv(level).? > config.supply_mv)
            return "the brown-out detector could reset the SAMD21 at supply_mv: lower floor_mv, or min_supply_mv of the clock (DS Tables 37-21, 37-22 and 37-42)";
    }
    return null;
}

fn image_needs_mv() u16 {
    return clock.least_supply_mv(clocks.main_hz, clocks.flash_wait_states).?;
}

const Registers = struct {
    const p = microzig.chip.peripherals;

    fn read_control() Control {
        return @bitCast(p.SYSCTRL.BOD33.raw);
    }

    fn write_control(control: Control) void {
        p.SYSCTRL.BOD33.write_raw(@bitCast(control));
    }

    fn read_status() Status {
        const status = p.SYSCTRL.PCLKSR.read();
        return .{ .synced = status.B33SRDY != 0, .ready = status.BOD33RDY != 0, .below = status.BOD33DET != 0 };
    }

    fn revision() u4 {
        return @intCast(p.DSU.DID.read().REVISION);
    }

    fn least_supply_mv() ?u16 {
        return clock.least_supply_mv(clocks.main_hz, @backingInt(p.NVMCTRL.CTRLB.read().RWS));
    }
};
