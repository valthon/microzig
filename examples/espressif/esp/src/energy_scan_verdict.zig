//! Bounds and verdicts for the energy scans of the portable IEEE 802.15.4 driver
//! (docs/design/esp-ieee802154.md, "Timing of a scan" and "Bench: GAP-scan"), and
//! for the single energy detections of the legacy driver. Times are in
//! microseconds.
const std = @import("std");
const Interval = @import("bench_timing_verdict.zig").Interval;
const Verdict = @import("timed_launch_verdict.zig").Verdict;

const ramp_us = 146;
const shortest_piece_us = 128;
/// The hold after a piece that the arbiter refused.
const refusal_hold_us = 1000;
/// The driver's allowance for its interrupt's entry.
const service_us = 64;
/// The longest that the MAC is busy past a detection's programmed time (table 5).
const occupancy_us = 112;

/// How long before its end time a scan may end, without a refused piece and
/// with one.
pub const early_us = ramp_us + shortest_piece_us;
pub const refused_early_us = refusal_hold_us + early_us;
/// The same for the last piece's terminal, which is what the driver's record
/// has. A refusal with just enough time left for another piece starts the hold,
/// at a clock sample at the end of its service, and the service of the hold's
/// compare finds too little left. So the scan ends in time, and its last
/// terminal is older by the hold and by both services.
pub const refused_record_early_us = refused_early_us + 2 * service_us;
/// How long after its end time the driver may serve a scan's end.
pub const late_us = occupancy_us + service_us;

const symbol_us = 16;
/// The legacy driver's own work before and after a detection.
const detection_software_us = 60;
/// How much longer than asked a call of the legacy driver may take: the rounding
/// to a whole symbol, the receiver's ramp and the driver's work. It is short
/// enough that microseconds written as symbols, which make even 15 us last 240 us,
/// never pass.
const detection_over_us = symbol_us + ramp_us + detection_software_us;

/// The mean time from one piece's start to the next.
const start_to_start_us = 1_200;
/// The CPU time that a scan may take.
const load_permille = 100;

pub const End = enum { in_time, early, late };

/// `after_end_us`: the service of the scan's end, after the scan's end time.
pub fn judge_end(after_end_us: i64, allowed_early_us: u32) End {
    if (after_end_us < -@as(i64, allowed_early_us)) return .early;
    return if (after_end_us > late_us) .late else .in_time;
}

/// The longest that a call of the legacy driver may take.
pub fn detection_limit_us(asked_us: u32) u32 {
    return asked_us + detection_over_us;
}

/// `shortest_us`: the shortest of several calls of the legacy driver that asked for
/// `asked_us`. An interrupt can only lengthen a call.
pub fn judge_detection(asked_us: u32, shortest_us: u32) End {
    if (shortest_us < asked_us) return .early;
    return if (shortest_us > detection_limit_us(asked_us)) .late else .in_time;
}

/// The mean time from one start to the next, from the first and the last of
/// `pieces` starts. Null: only one piece.
pub fn mean_pace_us(started_us: u64, last_started_us: u64, pieces: u32) ?u32 {
    if (pieces < 2) return null;
    return @intCast((last_started_us - started_us) / (pieces - 1));
}

/// The CPU time that a scan took from a loop, which made `idle` turns without
/// the scan and `loaded` turns in the same time with it.
pub fn permille_taken(idle: u32, loaded: u32) u32 {
    return @intCast(@as(u64, idle -| loaded) * 1000 / @max(idle, 1));
}

pub fn judge_load(pace_us: ?u32, taken_permille: u32) Verdict {
    const pace = pace_us orelse return .no_verdict;
    return .of(pace > start_to_start_us or taken_permille > load_permille, true);
}

/// Where the receiver was surely measuring in a scan of more than one piece,
/// but for the time between the pieces.
pub const Window = struct {
    start: Interval,
    end: Interval,
    pieces: u32,
    after_end_us: i64,

    /// `trace`: the driver's trace of one whole scan of `duration_us`, a whole
    /// number of symbols. Null: it has no start, or no end after the last start.
    pub fn of(trace: anytype, duration_us: u32) ?Window {
        var first: ?u64 = null;
        var last: ?u64 = null;
        var pieces: u32 = 0;
        for (trace) |entry| switch (entry.point) {
            .ed_start => {
                first = first orelse entry.us;
                last = null;
                pieces += 1;
            },
            .ed_done => last = entry.us,
            else => {},
        };
        const started = first orelse return null;
        const ended = last orelse return null;
        return .{
            .start = .{ .lower = started, .upper = started + ramp_us },
            .end = .{ .lower = ended -| service_us, .upper = ended },
            .pieces = pieces,
            .after_end_us = @as(i64, @intCast(ended)) - @as(i64, @intCast(started + ramp_us + duration_us)),
        };
    }
};

/// The peer's frames in a scan of GAP-scan.
pub const Arm = enum {
    /// A faint frame long before a strong one.
    faint,
    /// The same with short frames, close together.
    close,
    /// Two strong frames late in a long scan.
    long,
};

/// How far a level may be from the strong frame's reference and still show it.
const tolerance_db = 6;

/// One scan of GAP-scan.
pub const Reading = enum {
    /// The peak is the strong frame's level.
    right,
    /// The peak is below it.
    low,
    /// Another sender was as loud: it says nothing.
    foreign,
    /// The peer did not send every frame in its place.
    unsent,
    not_done,
    early,
    late,

    pub const Scan = struct {
        done: bool,
        peak_dbm: i8,
        /// Null: the driver has no record of the scan's end.
        after_end_us: ?i64,
        /// The highest level that the MAC showed before the first strong frame.
        before_dbm: ?i8,
        /// The peer sent every frame during the scan.
        sent: bool,
    };

    pub fn of(scan: Scan, reference_dbm: i8) Reading {
        if (!scan.done) return .not_done;
        switch (judge_end(scan.after_end_us orelse return .unsent, early_us)) {
            .in_time => {},
            .early => return .early,
            .late => return .late,
        }
        if (!scan.sent) return .unsent;
        const lowest = @as(i16, reference_dbm) - tolerance_db;
        if (scan.peak_dbm > @as(i16, reference_dbm) + tolerance_db) return .foreign;
        if (scan.before_dbm) |before| if (before >= lowest) return .foreign;
        return if (scan.peak_dbm >= lowest) .right else .low;
    }

    /// It decides the arm against the driver.
    fn is_wrong(self: Reading) bool {
        return switch (self) {
            .low, .not_done, .early, .late => true,
            .right, .foreign, .unsent => false,
        };
    }
};

/// The runs of one arm: each is the driver's scan and a control, one detection
/// of the whole time, with the same frames.
pub const Runs = struct {
    arm: Arm,
    wanted: u32,
    limit: u32,
    made: u32 = 0,
    decided: u32 = 0,
    failed: bool = false,
    driver: std.EnumArray(Reading, u32) = .initFill(0),
    control: std.EnumArray(Reading, u32) = .initFill(0),

    pub fn add(self: *Runs, driver: Reading, control: Reading) void {
        self.made += 1;
        self.driver.getPtr(driver).* += 1;
        self.control.getPtr(control).* += 1;
        self.failed = self.failed or driver.is_wrong();
        // A control that reads the strong frame right behind the faint one did
        // not meet the problem, so the driver's scan proves nothing.
        const met = self.arm != .faint or control == .low;
        self.decided += @intFromBool(driver == .right and met);
    }

    /// A wrong scan does not end the arm: how often it happens is part of the
    /// answer.
    pub fn more(self: *const Runs) bool {
        return self.made < self.limit and self.decided < self.wanted;
    }

    pub fn verdict(self: *const Runs) Verdict {
        return .of(self.failed, self.decided >= self.wanted);
    }
};

const expect = std.testing.expect;
const expectEqual = std.testing.expectEqual;

test "a scan's end is held to its end time" {
    for ([_]struct { i64, u32, End }{
        .{ -274, early_us, .in_time },
        .{ -275, early_us, .early },
        .{ -1_274, refused_early_us, .in_time },
        .{ -1_275, refused_early_us, .early },
        .{ 176, early_us, .in_time },
        .{ 177, early_us, .late },
        .{ 177, refused_early_us, .late },
        // Read beside a Wi-Fi station.
        .{ -1_330, refused_record_early_us, .in_time },
        .{ -1_402, refused_record_early_us, .in_time },
        .{ -1_403, refused_record_early_us, .early },
    }) |case| try expectEqual(case[2], judge_end(case[0], case[1]));
}

test "a detection lasts as long as asked, and not as many symbols" {
    for ([_]struct { u32, u32, End }{
        .{ 15, 14, .early },
        .{ 15, 15, .in_time },
        .{ 15, 237, .in_time },
        .{ 15, 238, .late },
        .{ 65_535, 65_534, .early },
        .{ 65_535, 65_535 + detection_over_us, .in_time },
        .{ 65_535, 65_536 + detection_over_us, .late },
    }) |case| try expectEqual(case[2], judge_detection(case[0], case[1]));
    // Microseconds written as symbols, and a CCA of 8 us where 8 symbols are due.
    for ([_]u32{ 15, 128, 1_000, 10_000, 65_535 }) |us|
        try expectEqual(.late, judge_detection(us, us * symbol_us));
    try expectEqual(.early, judge_detection(8 * symbol_us, symbol_us));
}

test "a scan's load is its pace and the CPU time that it takes" {
    try expectEqual(null, mean_pace_us(5_000, 5_000, 1));
    try expectEqual(1_140, mean_pace_us(5_000, 5_000 + 9 * 1_140, 10));
    try expectEqual(75, permille_taken(100_000, 92_500));
    // The loop's own scatter.
    try expectEqual(0, permille_taken(100_000, 100_010));

    try expectEqual(.pass, judge_load(1_200, 100));
    try expectEqual(.fail, judge_load(1_201, 100));
    try expectEqual(.fail, judge_load(1_200, 101));
    try expectEqual(.no_verdict, judge_load(null, 0));
}

const Point = enum { service, ed_start, ed_done };
const Sample = struct { point: Point, us: u64 };

test "a trace's window runs from the first piece's ramp to the last terminal" {
    const trace = [_]Sample{
        .{ .point = .ed_start, .us = 10_000 },
        .{ .point = .ed_done, .us = 11_100 },
        .{ .point = .service, .us = 11_110 },
        .{ .point = .ed_start, .us = 11_150 },
        .{ .point = .ed_done, .us = 12_640 },
        .{ .point = .service, .us = 12_700 },
    };
    const window = Window.of(&trace, 2_496).?;
    try expectEqual(Interval{ .lower = 10_000, .upper = 10_146 }, window.start);
    try expectEqual(Interval{ .lower = 12_576, .upper = 12_640 }, window.end);
    try expectEqual(2, window.pieces);
    try expectEqual(-2, window.after_end_us);
    // The last piece's terminal is not in the trace.
    try expectEqual(null, Window.of(trace[0..4], 2_496));
    try expectEqual(null, Window.of(trace[1..3], 2_496));
}

const shown: Reading.Scan = .{ .done = true, .peak_dbm = -42, .after_end_us = -90, .before_dbm = -70, .sent = true };

fn changed(comptime field: []const u8, value: @FieldType(Reading.Scan, field)) Reading.Scan {
    var scan = shown;
    @field(scan, field) = value;
    return scan;
}

test "a scan shows the strong frame, reads it low or says nothing" {
    for ([_]struct { Reading, Reading.Scan }{
        .{ .right, shown },
        .{ .right, changed("before_dbm", null) },
        .{ .right, changed("peak_dbm", -46) },
        .{ .low, changed("peak_dbm", -47) },
        .{ .right, changed("peak_dbm", -34) },
        .{ .foreign, changed("peak_dbm", -33) },
        .{ .right, changed("before_dbm", -47) },
        .{ .foreign, changed("before_dbm", -46) },
        .{ .unsent, changed("sent", false) },
        .{ .unsent, changed("after_end_us", null) },
        .{ .early, changed("after_end_us", -275) },
        .{ .late, changed("after_end_us", 200) },
        .{ .not_done, changed("done", false) },
    }) |case| try expectEqual(case[0], Reading.of(case[1], -40));
}

test "an arm passes only if the driver is right every time and its control met the problem" {
    for (std.enums.values(Arm)) |arm| {
        var runs: Runs = .{ .arm = arm, .wanted = 3, .limit = 6 };
        while (runs.more()) runs.add(.right, .low);
        try expectEqual(3, runs.made);
        try expectEqual(.pass, runs.verdict());

        // Only behind a faint frame has the control to read low.
        runs = .{ .arm = arm, .wanted = 3, .limit = 6 };
        while (runs.more()) runs.add(.right, .right);
        try expectEqual(@as(Verdict, if (arm == .faint) .no_verdict else .pass), runs.verdict());

        // Foreign traffic and a silent peer cost a run and no verdict.
        for ([_]Reading{ .foreign, .unsent }) |reading| {
            runs = .{ .arm = arm, .wanted = 3, .limit = 6 };
            for (0..3) |_| runs.add(reading, .low);
            while (runs.more()) runs.add(.right, .low);
            try expectEqual(6, runs.made);
            try expectEqual(.pass, runs.verdict());
        }
        // One wrong scan of the driver decides, whatever the control says.
        for ([_]Reading{ .low, .not_done, .early, .late }) |reading| for ([_]Reading{ .low, .right }) |control| {
            runs = .{ .arm = arm, .wanted = 3, .limit = 6 };
            runs.add(reading, control);
            try expect(runs.more());
            while (runs.more()) runs.add(.right, .low);
            try expectEqual(.fail, runs.verdict());
        };
        // The control's own faults do not count against the driver.
        runs = .{ .arm = arm, .wanted = 3, .limit = 6 };
        runs.add(.right, .not_done);
        while (runs.more()) runs.add(.right, .low);
        try expectEqual(.pass, runs.verdict());
    }
}
