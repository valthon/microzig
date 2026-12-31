//! Runs the brown-out driver on a model of the detector and of a supply, from DS 17.6.9, 17.8.4 and 17.8.14.
const std = @import("std");
const brown_out = @import("brown_out.zig");
const Control = brown_out.Control;
const expect = std.testing.expect;
const equal = std.testing.expectEqual;

/// A detector as the user row delivers it, on a chip of revision D with a supply of 3.3 V.
const delivered: Control = .{ .enable = true, .action = .reset, .level = 7 };

const Model = struct {
    var control: Control = delivered;
    var supply_mv: u16 = 3300;
    var chip: u4 = 3;
    var needed_mv: ?u16 = 2700;
    /// Whether the part switches at the upper or the lower end of its tolerance.
    var part: enum { switches_low, switches_high } = .switches_high;
    /// Reads of the status until a write is through, and until the flags follow a new setting.
    var sync_reads: u32 = 3;
    var start_up_reads: u32 = 100;
    var never_ready = false;
    /// The number of a write that the detector does not take, counted from 0.
    var ignored_write: ?u32 = null;

    var coming: ?Control = null;
    var syncing: u32 = 0;
    var starting: u32 = 0;
    var flag_below = false;
    var resets: u32 = 0;
    var writes: u32 = 0;
    var lost_writes: u32 = 0;
    var changes_while_on: u32 = 0;
    var unguarded_level: ?u6 = null;

    fn start() void {
        control = delivered;
        supply_mv = 3300;
        chip = 3;
        needed_mv = 2700;
        part = .switches_high;
        sync_reads = 3;
        start_up_reads = 100;
        never_ready = false;
        ignored_write = null;
        coming = null;
        syncing = 0;
        starting = 0;
        flag_below = false;
        resets = 0;
        writes = 0;
        lost_writes = 0;
        changes_while_on = 0;
    }

    /// DS Tables 37-21 and 37-22: VBOD- at least and VBOD+ at most, on a line through levels 7, 39 and 48.
    fn threshold_mv(level: u32) u32 {
        const mv: [3]u32 = switch (part) {
            .switches_low => if (chip < 6) .{ 1640, 2720, 3000 } else .{ 1620, 2680, 2980 },
            .switches_high => if (chip < 6) .{ 1779, 2920, 3300 } else .{ 1795, 2950, 3340 },
        };
        if (level < 39) return mv[0] + (mv[1] - mv[0]) * (level -| 7) / 32;
        return mv[1] + (mv[2] - mv[1]) * (level - 39) / 9;
    }

    /// One read of the status passes.
    fn step() void {
        if (syncing > 0) {
            syncing -= 1;
            if (syncing > 0) return;
            const next = coming.?;
            if (control.enable and control.level != next.level) changes_while_on += 1;
            if (next.enable and (!control.enable or control.level != next.level)) starting = start_up_reads;
            control = next;
        }
        if (starting > 0) {
            starting -= 1;
        } else {
            flag_below = control.enable and supply_mv < threshold_mv(control.level);
        }
        // What the flags show does not matter to the reset.
        if (control.enable and control.action == .reset and supply_mv < threshold_mv(control.level)) resets += 1;
    }

    pub fn read_control() Control {
        return control;
    }

    pub fn write_control(value: Control) void {
        if (syncing > 0) {
            lost_writes += 1;
            return;
        }
        coming = if (ignored_write == writes) control else value;
        writes += 1;
        syncing = @max(sync_reads, 1);
    }

    pub fn read_status() brown_out.Status {
        step();
        return .{ .synced = syncing == 0, .ready = control.enable and !never_ready, .below = flag_below };
    }

    pub fn revision() u4 {
        return chip;
    }

    pub fn least_supply_mv() ?u16 {
        return needed_mv;
    }

    fn expect_quiet() !void {
        try equal(0, resets);
        try equal(0, lost_writes);
        try equal(0, changes_while_on);
    }
};

const detector: brown_out.State(Model) = .{};

test "a new level resets nothing, and the check accepts it" {
    for ([_]u4{ 0, 3, 5, 6, 7, 15 }, [_]u6{ 39, 39, 39, 41, 41, 41 }) |chip, level| {
        Model.start();
        Model.chip = chip;
        Model.supply_mv = 3200;
        try equal(error.BrownOutLevelTooLow, detector.check());
        try detector.set(.{ .supply_mv = 3200 }, 2700);
        try Model.expect_quiet();
        try equal(Control{ .enable = true, .hysteresis = true, .action = .reset, .level = level }, Model.control);
        try detector.check();
    }
}

test "the detector keeps its operation in standby" {
    Model.start();
    Model.control.run_in_standby = true;
    try detector.set(.{ .supply_mv = 3200 }, 2700);
    try expect(Model.control.run_in_standby);
}

test "a supply below the new level brings an error and no reset" {
    Model.start();
    Model.supply_mv = 2850;
    try equal(error.SupplyTooLow, detector.set(.{ .supply_mv = 3200 }, 2700));
    try Model.expect_quiet();
    try equal(delivered, Model.control);
    try equal(error.BrownOutLevelTooLow, detector.check());
}

test "no supply and no part lets the change reset the chip" {
    for ([_]u4{ 3, 7 }) |chip| {
        for ([_]@TypeOf(Model.part){ .switches_low, .switches_high }) |part| {
            var supply: u16 = 1800;
            while (supply <= 3600) : (supply += 25) {
                Model.start();
                Model.chip = chip;
                Model.part = part;
                Model.supply_mv = supply;
                if (detector.set(.{ .supply_mv = 3200 }, 2700)) |_| {
                    try expect(supply >= 2700);
                    try detector.check();
                } else |err| {
                    try equal(error.SupplyTooLow, err);
                    try expect(supply < 3200);
                    try equal(delivered, Model.control);
                }
                try Model.expect_quiet();
            }
        }
    }
}

test "after an error the setting that was found is back, with its action" {
    const armed: Control = .{ .enable = true, .hysteresis = true, .action = .reset, .level = 39 };
    var in_standby = armed;
    in_standby.run_in_standby = true;
    var interrupt = armed;
    interrupt.action = .interrupt;
    var sampling = armed;
    sampling.sampling = true;
    sampling.sampling_clock = true;
    sampling.sampling_divider = 3;
    var off = armed;
    off.enable = false;
    for ([_]Control{ delivered, armed, in_standby, interrupt, sampling, off }) |found| {
        for ([_]brown_out.Error{ error.SupplyTooLow, error.Timeout }) |err| {
            Model.start();
            Model.control = found;
            // With hysteresis, a supply at which a detector of level 39 may or may not act.
            if (err == error.SupplyTooLow) Model.supply_mv = 2850 else Model.never_ready = true;
            try equal(err, detector.set(.{ .supply_mv = 3200 }, 2700));
            try equal(found, Model.control);
            try equal(0, Model.lost_writes);
            try equal(0, Model.changes_while_on);
            // The level that was found may reset the chip, as before the call.
            if (err == error.Timeout or found.level == delivered.level) try equal(0, Model.resets);

            Model.control = found;
            try equal(err, detector.configure(armed));
            try equal(found, Model.control);
        }
    }
}

test "a write that the detector does not take brings an error" {
    for ([_]u16{ 3300, 2850 }) |supply_mv| {
        for (0..10) |number| {
            Model.start();
            Model.supply_mv = supply_mv;
            Model.ignored_write = @intCast(number);
            if (detector.set(.{ .supply_mv = 3200 }, 2700)) |_| {
                try detector.check();
            } else |err| switch (err) {
                error.NotRestored => try expect(Model.control != delivered),
                error.SupplyTooLow, error.Timeout => try equal(delivered, Model.control),
            }
            try Model.expect_quiet();
        }
    }
}

test "a detector that is stuck brings an error in bounded time" {
    Model.start();
    Model.sync_reads = std.math.maxInt(u32);
    try equal(error.NotRestored, detector.set(.{ .supply_mv = 3200 }, 2700));
    try Model.expect_quiet();

    // From before the call. Nothing is written then.
    Model.start();
    Model.coming = delivered;
    Model.syncing = std.math.maxInt(u32);
    try equal(error.Timeout, detector.set(.{ .supply_mv = 3200 }, 2700));
    try Model.expect_quiet();
    try equal(0, Model.writes);
}

test "the check tells what the detector lacks" {
    Model.start();
    Model.control.level = 39;
    try detector.check();
    Model.control.enable = false;
    try equal(error.BrownOutDetectorOff, detector.check());
    Model.control.enable = true;
    Model.control.sampling = true;
    try equal(error.BrownOutDetectorOff, detector.check());
    Model.control.sampling = false;
    for ([_]Control.Action{ .none, .interrupt, .reserved }) |action| {
        Model.control.action = action;
        try equal(error.BrownOutWithoutReset, detector.check());
    }
    Model.control.action = .reset;
    Model.control.level = 38;
    try equal(error.BrownOutLevelTooLow, detector.check());
    // Level 39 is not enough where the tolerance is wider.
    Model.control.level = 39;
    Model.chip = 7;
    try equal(error.BrownOutLevelTooLow, detector.check());
    // A slow clock, or one with enough wait states, can do with the level of the user row.
    Model.control.level = 7;
    Model.needed_mv = 1620;
    try detector.check();
    Model.needed_mv = null;
    try equal(error.BrownOutLevelTooLow, detector.check());
}

test "a level that a regular supply could trip is no configuration" {
    try equal(null, brown_out.problem(.{ .supply_mv = 3200 }, 2700));
    try expect(brown_out.problem(.{ .supply_mv = 3000 }, 2700) != null);
    try expect(brown_out.problem(.{ .supply_mv = 3600, .floor_mv = 3100 }, 2700) != null);
    try equal(null, brown_out.problem(.{ .supply_mv = 1900 }, 1620));
    try equal(null, brown_out.problem(.{ .supply_mv = 1900, .floor_mv = 1620 }, 2700));
}

test "levels between the rows of the data sheet stay on the safe side" {
    for (std.enums.values(brown_out.Group)) |group| {
        for (6..48) |level| {
            const below: u6 = @intCast(level);
            try expect(group.falling_min_mv(below) <= group.falling_min_mv(below + 1) + 34);
            try expect(group.rising_max_mv(below).? <= group.rising_max_mv(below + 1).? + 34);
            try expect(group.falling_min_mv(below) < group.rising_max_mv(below).?);
        }
        try equal(0, group.falling_min_mv(5));
        try equal(null, group.rising_max_mv(5));
        try equal(null, group.rising_max_mv(49));
    }
    try equal(2720, brown_out.Group.a_to_f.falling_min_mv(39));
    try equal(2920, brown_out.Group.a_to_f.rising_max_mv(39));
    try equal(2680, brown_out.Group.g_and_later.falling_min_mv(39));
    try equal(3000, brown_out.Group.a_to_f.falling_min_mv(48));
    try equal(3000, brown_out.Group.a_to_f.falling_min_mv(63));
}
