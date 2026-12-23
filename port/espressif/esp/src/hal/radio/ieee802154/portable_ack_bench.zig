//! Stimuli and records of the ACK step for its hardware self-test
//! (docs/design/esp-openthread.md, GAP-enhack and GAP-mask). Only an image
//! whose root declares `esp_ieee802154_ack_bench` contains any of it.
const std = @import("std");
const core = @import("portable_core.zig");
const ack_first = @import("portable_ack_first.zig");
const Ticks = ack_first.Ticks;
const ticks_per_us = ack_first.ticks_per_us;

/// Why the driver samples the latches, and the two sides of its last look.
pub const Point = enum {
    /// The first sample of a service.
    service,
    /// The one after a `poll` that armed RX again.
    again,
    decision,
    /// A guard: before the STOP that a due backoff slot, an exhausted backoff,
    /// an expired response window, new settings, a stale window's arm, or a call
    /// asks for.
    slot,
    exhausted,
    response,
    settings,
    window,
    call,
    /// A park's later turn, and its guard.
    park_turn,
    park_guard,
    /// After a STOP, or for an ACK on air: no receiver is live.
    closed,
    /// No sample: an open tail, ahead of the last look and after one that found
    /// no END.
    tail,
    unmask,

    pub const count = @typeInfo(Point).@"enum".field_names.len;

    /// `first`: no sample in this section yet.
    pub fn of(state: *const core.State, kind: core.Read, first: bool, parking: bool) linksection(".iram1.esp154") Point {
        switch (kind) {
            .service => return if (first) .service else if (parking) .park_turn else .again,
            .decision => return .decision,
            .guard => {},
            else => return .closed,
        }
        if (parking) return .park_guard;
        const data = if (state.data) |*data| data else return .call;
        if (state.backoff_exhausted) return .exhausted;
        if (state.tx != null) return .slot;
        if (data.origin == .response and state.response == null) return .response;
        if (data.settings_pin != state.settings_index) return .settings;
        return if (state.arm_stale()) .window else .call;
    }
};

/// Where a service ends and the driver gives the mask up.
pub const Exit = enum { interrupt, poll, call };

/// What a section that ends with our ACK on air found in it.
pub const Found = enum { nothing, notified, legacy };

pub const Points = std.EnumSet(Point);
/// Every guard but a park's.
pub const guards: Points = .initMany(&.{ .slot, .exhausted, .response, .settings, .window, .call });

/// Wait at the next of `points` until a frame's END is latched.
pub const Hold = struct {
    points: Points,
    /// Public clock. A point outside these times is not held.
    from_us: u64,
    until_us: u64,
    /// Ahead of that. It dates the sample before the END, whatever the driver
    /// did before it took the mask.
    first: ?First = null,
    /// The same for the next sample at its point after `first`, and for the one
    /// after that.
    second: ?First = null,
    third: ?First = null,

    /// The next sample at `point` waits for this time.
    pub const First = struct { point: Point, until_us: u64 };

    pub fn applies(self: *const Hold, point: Point, now: Ticks) linksection(".iram1.esp154") bool {
        const us = now / ticks_per_us;
        return self.points.contains(point) and us >= self.from_us and us < self.until_us;
    }
};

/// What a hold did.
pub const Placed = struct {
    point: Point,
    /// The END came during the hold.
    found: bool,
    /// From the previous sample to the end of the hold.
    gap: Ticks,
};

/// The slowest of some times.
fn Longest(comptime T: type) type {
    return struct {
        const Self = @This();

        time: T = 0,
        count: u32 = 0,

        pub inline fn add(self: *Self, time: T) void {
            self.time = @max(self.time, time);
            self.count +|= 1;
        }

        pub fn merge(self: *Self, other: Self) void {
            self.time = @max(self.time, other.time);
            self.count +|= other.count;
        }
    };
}

/// In raw ticks.
pub const Slowest = Longest(Ticks);
pub const SlowestCycles = Longest(u32);

/// Where the driver gave the mask up: CPU cycles, and how often it has.
pub const Left = struct { at: u32 = 0, count: u32 = 0 };

const exits = @typeInfo(Exit).@"enum".field_names.len;

/// The driver's own times. What the bench does between the two ends of a time,
/// holds included, is taken out of it.
pub const Readings = struct {
    /// From the previous sample of the same section to each point's, with a
    /// receiver armed.
    stretches: [Point.count]Slowest = @splat(.{}),
    /// From the check of the ACK for the `.service` sample's frame to where the
    /// `.decision` sample reads the latches.
    decision: Slowest = .{},
    /// To the first poll of `wait_ack`, from the check of the ACK.
    wait_check: Slowest = .{},
    /// The same from the last sample, where one follows the check.
    wait_sample: Slowest = .{},
    /// To the unmask of a section that leaves our ACK on air, from its last sample
    /// or from the check if that is later. By exit, by what the section found,
    /// and by whether a sample followed the check.
    tails_in_a: [exits][@typeInfo(Found).@"enum".field_names.len][2]Slowest = @splat(@splat(@splat(.{}))),
    /// From the last sample to the last look, with the same receiver live at both.
    open_tails: [exits]Slowest = @splat(.{}),
    /// From the first sample to the unmask, of a section that does not wait.
    sections: [exits]Slowest = @splat(.{}),
    /// CPU cycles of a whole section that takes no sample, with a receiver live
    /// or our ACK on air.
    unsampled: SlowestCycles = .{},
    /// An address in the code of the slowest of these.
    unsampled_at: usize = 0,
    /// CPU cycles from the last look with a receiver live to the unmask, and of
    /// an interrupt to its return to the trampoline.
    ways_out: [exits]SlowestCycles = @splat(.{}),
    looks: Looks = .{},

    /// Last looks, those that found an END, and the ACKs for these: how many
    /// were ready, and how many of them were sent.
    pub const Looks = struct { made: u32 = 0, found: u32 = 0, ready: u32 = 0, sent: u32 = 0 };

    pub fn stretch(self: *const Readings, point: Point) Slowest {
        return self.stretches[@backingInt(point)];
    }

    pub fn tail_in_a(self: *const Readings, exit: Exit, found: Found, sampled: bool) Slowest {
        return self.tails_in_a[@backingInt(exit)][@backingInt(found)][@intFromBool(sampled)];
    }

    pub fn open_tail(self: *const Readings, exit: Exit) Slowest {
        return self.open_tails[@backingInt(exit)];
    }

    pub fn section(self: *const Readings, exit: Exit) Slowest {
        return self.sections[@backingInt(exit)];
    }

    pub fn way_out(self: *const Readings, exit: Exit) SlowestCycles {
        return self.ways_out[@backingInt(exit)];
    }

    pub fn merge(self: *Readings, other: *const Readings) void {
        for (&self.stretches, other.stretches) |*into, from| into.merge(from);
        self.decision.merge(other.decision);
        self.wait_check.merge(other.wait_check);
        self.wait_sample.merge(other.wait_sample);
        for (&self.tails_in_a, &other.tails_in_a) |*to, *of| for (to, of) |*pair, *others|
            for (pair, others) |*into, from| into.merge(from);
        for (&self.open_tails, other.open_tails) |*into, from| into.merge(from);
        for (&self.sections, other.sections) |*into, from| into.merge(from);
        if (other.unsampled.time > self.unsampled.time) self.unsampled_at = other.unsampled_at;
        self.unsampled.merge(other.unsampled);
        for (&self.ways_out, other.ways_out) |*into, from| into.merge(from);
        inline for (@typeInfo(Looks).@"struct".field_names) |name| @field(self.looks, name) +|= @field(other.looks, name);
    }
};

/// One ACK step.
pub const Record = struct {
    point: Point,
    /// The receiver was a listening backoff's.
    backoff: bool,
    /// CPU cycles just before the sample that found the END.
    sample: u32,
    /// The look before that sample had found the END.
    carried: bool = false,
    /// From the END's date to that sample.
    dated: Ticks = 0,
    /// From there to the driver's check, whose limit is `ack_budget_us`.
    age: Ticks = 0,
    /// CPU cycles at each mark that the step reached.
    marks: [mark_count]u32 = @splat(0),
    reached: u8 = 0,

    pub const mark_count = @typeInfo(ack_first.Mark).@"enum".field_names.len;

    pub fn at(self: *const Record, mark: ack_first.Mark) ?u32 {
        const i = @backingInt(mark);
        return if (self.reached & @as(u8, 1) << i != 0) self.marks[i] else null;
    }

    /// Whether the look found the END, and the next sample came at most `limit_us`
    /// after the one before the look.
    pub fn carried_within(self: *const Record, limit_us: u32) bool {
        return self.carried and self.dated <= @as(Ticks, limit_us + ack_first.sample_allowance_us) * ticks_per_us;
    }

    pub fn notified(self: *const Record) bool {
        return self.at(.notified) != null;
    }

    /// CPU cycles that the step took up to `mark`, from the mark before it.
    pub fn stage(self: *const Record, mark: ack_first.Mark) ?u32 {
        const end = self.at(mark) orelse return null;
        const i = @backingInt(mark);
        return end -% if (i == 0) self.sample else self.marks[i - 1];
    }
};

/// The executor's part. The caller holds the mask.
pub const Bench = struct {
    hold: ?Hold = null,
    placed: ?Placed = null,
    /// Hold the check of the next ACKs until their END can be this old.
    check_age: ?Ticks = null,
    /// Answer every END, however old it is.
    force: bool = false,
    /// Send ACKs from `aligned_dma`, whose address is a multiple of 4. The
    /// driver's own PHR has an odd address.
    aligned: bool = false,
    aligned_dma: [128]u8 align(4) = undefined,
    record: ?Record = null,
    readings: Readings = .{},
    last: Last = .{},
    section: Section = .{},
    /// CPU cycles just before the last look that was made.
    look: u32 = 0,
    out: Out = .none,
    /// The times in A and of the whole section, which go on to the unmask.
    ending: ?struct { exit: Exit, section: Ticks, tail: ?Ticks, found: Found, sampled: bool, at: u32, own: u32 } = null,
    left: Left = .{},

    /// How the look of the service that ends went.
    const Out = union(enum) {
        /// This masked section holds no service.
        none,
        /// No receiver is live.
        closed,
        /// The look took `cycles`, and the bench was done `at`.
        looked: struct { exit: Exit, end: End, cycles: u32, at: u32 },
    };

    /// Where the driver's work in a section was over, but for the look: CPU
    /// cycles, and how many of them the bench had taken. `tail` says that it
    /// ends an open one.
    const End = struct { at: u32, own: u32, tail: bool };

    /// The last sample.
    const Last = struct {
        point: Point = .closed,
        kind: core.Read = .startup,
        ticks: Ticks = 0,
        date: Ticks = 0,
        cycles: u32 = 0,
        sealed: bool = false,
        /// The END that it holds was found by the look before it.
        carried: bool = false,
        /// The sample before it in its section, if a receiver was armed.
        previous: ?Ticks = null,
    };

    /// From where the driver takes the mask to where it gives it up.
    const Section = struct {
        /// CPU cycles.
        start: u32 = 0,
        /// CPU cycles that the bench has taken in it: so far, up to its first
        /// sample, up to the last one, and up to `mark`.
        own: u32 = 0,
        first_own: u32 = 0,
        last_own: u32 = 0,
        mark_own: u32 = 0,
        /// Its first sample.
        first: ?Ticks = null,
        /// The receiver that was live at the last sample.
        arm: ?u32 = null,
        found: Found = .nothing,
        /// The last sample, or the check of an ACK if that is later.
        mark: Ticks = 0,
        mark_is_check: bool = false,
        /// It waits for our ACK, or parks.
        waits: bool = false,
        /// The `.decision` sample that follows the check began at `cycles`.
        decision: ?struct { cycles: u32, mark: Ticks, own: u32 } = null,

        /// From `from`, where the bench had taken `own`, to `now`.
        fn driver_time(self: *const Section, executor: anytype, now: Ticks, from: Ticks, own: u32) linksection(".iram1.esp154") Ticks {
            return between(executor, now, self.own, from, own);
        }

        /// The same, with the bench at `now_own` by `now`.
        fn between(executor: anytype, now: Ticks, now_own: u32, from: Ticks, own: u32) linksection(".iram1.esp154") Ticks {
            return now -% from -| (now_own -% own) / @TypeOf(executor.*).bench_cycles_per_tick;
        }
    };

    /// A hook has run since `entry`. Returns the CPU cycles now.
    inline fn done(self: *Bench, executor: anytype, entry: u32) u32 {
        const now = executor.bench_cycle_count();
        self.section.own +%= now -% entry;
        return now;
    }

    fn live_arm(state: *const core.State) linksection(".iram1.esp154") ?u32 {
        return if (state.data != null and (state.phase == .R or state.phase == .B)) state.arm else null;
    }

    pub inline fn begin(self: *Bench, executor: anytype) void {
        self.section = .{ .start = executor.bench_cycle_count() };
    }

    /// `executor` is about to sample its latches.
    pub inline fn before_sample(self: *Bench, executor: anytype, state: *const core.State, kind: core.Read) void {
        const entry = executor.bench_cycle_count();
        self.note_before(executor, state, kind);
        _ = self.done(executor, entry);
    }

    fn note_before(self: *Bench, executor: anytype, state: *const core.State, kind: core.Read) linksection(".iram1.esp154") void {
        const samples = &executor.extended.samples;
        const first = self.section.first == null;
        const parking = executor.bench_parking();
        const last = &self.last;
        last.point = .of(state, kind, first, parking);
        last.carried = first and samples.state == .carried;
        last.previous = if (!first and state.data != null) samples.last else null;
        self.section.waits = self.section.waits or parking;
        self.keep(executor, last.point);
    }

    /// Hold here if that is asked for.
    fn keep(self: *Bench, executor: anytype, point: Point) linksection(".iram1.esp154") void {
        const hold = &(self.hold orelse return);
        const start = executor.bench_raw_ticks() orelse return;
        if (hold.first) |first| if (first.point == point and start / ticks_per_us >= hold.from_us) {
            const until = @as(Ticks, @intCast(first.until_us)) * ticks_per_us;
            var now = start;
            while (now < until) now = executor.bench_raw_ticks() orelse break;
            hold.first = hold.second;
            hold.second = hold.third;
            hold.third = null;
            return;
        };
        if (!hold.applies(point, start)) return;
        const until = @as(Ticks, @intCast(hold.until_us)) * ticks_per_us;
        var now = start;
        var found = false;
        while (now < until) {
            found = executor.poll_latches().rx_end;
            if (found) break;
            now = executor.bench_raw_ticks() orelse break;
        }
        self.placed = .{ .point = point, .found = found, .gap = now -% executor.extended.samples.last };
        self.hold = null;
    }

    /// The sample at `now` holds ENDs that are no older than `date`.
    pub inline fn after_sample(self: *Bench, executor: anytype, state: *const core.State, kind: core.Read, now: Ticks, date: Ticks) void {
        const entry = executor.bench_cycle_count();
        self.note_after(executor, state, kind, now, date);
        _ = self.done(executor, entry);
    }

    fn note_after(self: *Bench, executor: anytype, state: *const core.State, kind: core.Read, now: Ticks, date: Ticks) linksection(".iram1.esp154") void {
        const last = &self.last;
        const section = &self.section;
        if (last.previous) |previous| self.readings.stretches[@backingInt(last.point)].add(section.driver_time(executor, now, previous, section.last_own));
        if (kind == .decision and last.kind == .service and section.mark_is_check and section.found != .nothing)
            section.decision = .{ .cycles = last.cycles, .mark = section.mark, .own = section.own -% section.mark_own };
        last.kind = kind;
        last.ticks = now;
        last.date = date;
        last.sealed = false;
        if (section.first == null) {
            section.first = now;
            section.first_own = section.own;
        }
        section.arm = live_arm(state);
        section.last_own = section.own;
        section.mark = now;
        section.mark_own = section.own;
        section.mark_is_check = false;
    }

    /// The driver reads the latches next.
    pub inline fn at_latches(self: *Bench, executor: anytype) void {
        self.last.cycles = executor.bench_cycle_count();
    }

    pub inline fn mark(self: *Bench, executor: anytype, state: *const core.State, comptime point: ack_first.Mark) void {
        const entry = executor.bench_cycle_count();
        self.note_mark(state, point, entry);
        _ = self.done(executor, entry);
    }

    fn note_mark(self: *Bench, state: *const core.State, point: ack_first.Mark, cycles: u32) linksection(".iram1.esp154") void {
        if (point == .admitted) self.record = .{ .point = self.last.point, .backoff = state.phase == .B, .sample = self.last.cycles, .carried = self.last.carried, .dated = self.last.ticks -% self.last.date };
        const record = &(self.record orelse return);
        record.marks[@backingInt(point)] = cycles;
        record.reached |= @as(u8, 1) << @backingInt(point);
        if (point == .sealed) {
            self.last.sealed = true;
            self.readings.looks.ready +|= @intFromBool(self.last.carried);
        }
        if (point == .notified) {
            self.section.found = .notified;
            self.readings.looks.sent +|= @intFromBool(self.last.carried);
        }
    }

    /// The time that decides an ACK: `now`, or the end of a hold. The driver
    /// judges the reading that ends the hold, not one taken after it, so the age
    /// is exact but for the time of one read.
    pub inline fn check(self: *Bench, executor: anytype, now: Ticks) Ticks {
        var entry = executor.bench_cycle_count();
        var judged = now;
        if (!self.last.sealed) {
            // The MAC sends the ACK of a legacy frame by itself.
            self.section.found = .legacy;
        } else if (self.check_age) |age| {
            while (judged -% self.last.date < age) judged = executor.bench_raw_ticks() orelse break;
            // The hold is ahead of the check.
            entry = executor.bench_cycle_count();
        }
        if (self.last.sealed) if (self.record) |*record| {
            record.age = judged -% self.last.date;
        };
        self.section.mark = judged;
        self.section.mark_own = self.section.own;
        self.section.mark_is_check = true;
        _ = self.done(executor, entry);
        return if (self.force) self.last.date else judged;
    }

    /// The address that the MAC sends an ACK from.
    pub fn ack_dma(self: *Bench, phr: *const u8) linksection(".iram1.esp154") *const u8 {
        if (!self.aligned) return phr;
        const frame: [*]const u8 = @ptrCast(phr);
        const len = @min(@as(usize, frame[0]) + 1, self.aligned_dma.len);
        for (self.aligned_dma[0..len], frame[0..len]) |*to, from| to.* = from;
        return &self.aligned_dma[0];
    }

    /// The time at `cycles`, where a hook began. With it the times of this
    /// section that the CPU's counter has dated get their length.
    fn close(self: *Bench, executor: anytype, cycles: u32) linksection(".iram1.esp154") ?Ticks {
        const now = executor.bench_ticks_at(cycles) orelse return null;
        const cycles_per_tick = @TypeOf(executor.*).bench_cycles_per_tick;
        if (self.section.decision) |sample| {
            self.section.decision = null;
            self.readings.decision.add(now -% sample.mark -| (cycles -% sample.cycles +% sample.own) / cycles_per_tick);
        }
        return now;
    }

    /// `wait_ack` has read EVENT_STATUS for the first time.
    pub fn note_wait_ack(self: *Bench, executor: anytype) linksection(".iram1.esp154") void {
        const entry = executor.bench_cycle_count();
        const section = &self.section;
        section.waits = true;
        const now = self.close(executor, entry) orelse return;
        const gap = if (section.mark_is_check) &self.readings.wait_check else &self.readings.wait_sample;
        gap.add(section.driver_time(executor, now, section.mark, section.mark_own));
    }

    /// The driver is about to look for an END and to give the mask up. One that
    /// has come since the last sample waits for all that happens here, so a
    /// section with a receiver live is read after the look.
    pub fn before_look(self: *Bench, executor: anytype, state: *const core.State, exit: Exit) linksection(".iram1.esp154") void {
        const entry = executor.bench_cycle_count();
        const section = &self.section;
        self.out = .closed;
        if (section.first == null) return self.note_unsampled(state, entry -% section.start -% section.own, @returnAddress());
        const live = live_arm(state) orelse {
            self.note_end(executor, state, exit, .{ .at = entry, .own = section.own, .tail = false });
            _ = self.done(executor, entry);
            return;
        };
        const end: End = .{ .at = entry, .own = section.own, .tail = section.arm == live };
        if (end.tail) self.keep(executor, .tail);
        self.out = .{ .looked = .{ .exit = exit, .end = end, .cycles = 0, .at = 0 } };
        self.look = self.done(executor, entry);
    }

    /// The driver has looked, and gives the mask up next. It answers an END that
    /// the look found right after, so that section is only counted.
    pub fn after_look(self: *Bench, executor: anytype, state: *const core.State) linksection(".iram1.esp154") void {
        const looked = switch (self.out) {
            .looked => |*looked| looked,
            else => return,
        };
        const entry = executor.bench_cycle_count();
        const looks = &self.readings.looks;
        looks.made +|= 1;
        if (executor.extended.samples.state == .carried) {
            looks.found +|= 1;
            self.out = .closed;
            return;
        }
        looked.cycles = entry -% self.look;
        self.note_end(executor, state, looked.exit, looked.end);
        self.keep(executor, .unmask);
        looked.at = self.done(executor, entry);
    }

    fn note_end(self: *Bench, executor: anytype, state: *const core.State, exit: Exit, end: End) linksection(".iram1.esp154") void {
        const section = &self.section;
        const now = self.close(executor, end.at) orelse return;
        const between = Section.between;
        if (end.tail) self.readings.open_tails[@backingInt(exit)].add(between(executor, now, end.own, executor.extended.samples.last, section.last_own));
        if (!section.waits) self.ending = .{
            .exit = exit,
            .section = between(executor, now, end.own, section.first.?, section.first_own),
            .tail = if (state.phase == .A) between(executor, now, end.own, section.mark, section.mark_own) else null,
            .found = section.found,
            .sampled = section.found != .nothing and !section.mark_is_check,
            .at = end.at,
            .own = end.own,
        };
    }

    /// The driver has the mask, and has not begun a service.
    pub inline fn enter(self: *Bench) void {
        self.out = .none;
        self.ending = null;
    }

    /// The driver gives the mask up `now`, that it has had for `cycles`, in the
    /// code at `address`.
    pub fn leave(self: *Bench, executor: anytype, state: *const core.State, now: u32, cycles: u32, address: usize) linksection(".iram1.esp154") void {
        if (self.ending) |*end| {
            const more = (now -% end.at -% (self.section.own -% end.own)) / @TypeOf(executor.*).bench_cycles_per_tick;
            const i = @backingInt(end.exit);
            self.readings.sections[i].add(end.section + more);
            if (end.tail) |tail| self.readings.tails_in_a[i][@backingInt(end.found)][@intFromBool(end.sampled)].add(tail + more);
        }
        self.ending = null;
        switch (self.out) {
            .none => self.note_unsampled(state, cycles, address),
            .closed => {},
            .looked => |looked| {
                self.readings.ways_out[@backingInt(looked.exit)].add(looked.cycles +% (now -% looked.at));
            },
        }
        self.out = .none;
        self.left = .{ .at = now, .count = self.left.count +% 1 };
    }

    /// A masked section of the driver that took no sample took `cycles`.
    fn note_unsampled(self: *Bench, state: *const core.State, cycles: u32, address: usize) linksection(".iram1.esp154") void {
        if (state.data == null and state.phase != .A) return;
        if (cycles > self.readings.unsampled.time) self.readings.unsampled_at = address;
        self.readings.unsampled.add(cycles);
    }
};

const t = std.testing;

/// A clock that each read advances, and an END at `end_at`.
const TestExecutor = struct {
    extended: struct { samples: ack_first.Samples = .{} } = .{},
    now: Ticks,
    /// Of one clock read.
    read_cost: Ticks = 8,
    end_at: Ticks = std.math.maxInt(Ticks),
    parking: bool = false,
    /// What each hook takes besides, from its first cycle read to its last.
    hook_cost: Ticks = 0,
    in_hook: bool = false,

    const bench_cycles_per_tick = 5;

    fn bench_raw_ticks(self: *TestExecutor) ?Ticks {
        self.now += self.read_cost;
        return self.now;
    }

    fn bench_ticks_at(self: *TestExecutor, cycles: u32) ?Ticks {
        const now = self.bench_raw_ticks().?;
        return now - (@as(u32, @truncate(now * bench_cycles_per_tick)) -% cycles) / bench_cycles_per_tick;
    }

    pub fn poll_latches(self: *TestExecutor) struct { rx_end: bool } {
        return .{ .rx_end = self.now >= self.end_at };
    }

    fn bench_parking(self: *const TestExecutor) bool {
        return self.parking;
    }

    fn bench_cycle_count(self: *TestExecutor) u32 {
        self.in_hook = !self.in_hook;
        defer self.now += if (self.in_hook) self.hook_cost else 0;
        return @truncate(self.now * bench_cycles_per_tick);
    }

    /// `ack_clock` of the driver's executor.
    fn ack_clock(self: *TestExecutor, bench: *Bench) Ticks {
        return bench.check(self, self.bench_raw_ticks().?);
    }

    fn begin(self: *TestExecutor, bench: *Bench) void {
        bench.enter();
        self.extended.samples.begin_service();
        bench.begin(self);
        self.in_hook = false;
    }

    fn sample(self: *TestExecutor, bench: *Bench, state: *const core.State, kind: core.Read) void {
        bench.before_sample(self, state, kind);
        bench.last.cycles = @truncate(self.now * bench_cycles_per_tick);
        self.now += 8;
        const date = self.extended.samples.take(self.now);
        bench.after_sample(self, state, kind, self.now, date);
    }

    /// `finish` of the ACK step.
    fn answer(self: *TestExecutor, bench: *Bench, state: *const core.State) void {
        inline for (.{ .admitted, .parsed, .built, .sealed }) |point| {
            self.now += 16;
            bench.mark(self, state, point);
        }
        _ = self.ack_clock(bench);
        bench.mark(self, state, .notified);
    }

    /// `end_service` of the driver's executor.
    fn end(self: *TestExecutor, bench: *Bench, state: *const core.State, exit: Exit) void {
        bench.before_look(self, state, exit);
        self.extended.samples.look(self, state);
        bench.after_look(self, state);
        // The way out is the driver's, and the hook that ends it is not.
        self.now += 8;
        bench.leave(self, state, @truncate(self.now * bench_cycles_per_tick), 0, 0);
    }
};

fn on_air() core.State {
    var state = listening();
    state.phase = .A;
    return state;
}

fn listening() core.State {
    return .{ .installed = true, .phase = .R, .data = .{ .slot = 0, .settings_pin = 0, .channel = 11, .origin = .ordinary }, .explicit = .{ .channel = 11, .sequence = 1 } };
}

test "every later sample is named by what asks for it" {
    if (!core.enhanced) return error.SkipZigTest;
    var state = listening();
    try t.expectEqual(.service, Point.of(&state, .service, true, false));
    try t.expectEqual(.service, Point.of(&state, .service, true, true));
    try t.expectEqual(.again, Point.of(&state, .service, false, false));
    try t.expectEqual(.decision, Point.of(&state, .decision, false, false));
    try t.expectEqual(.closed, Point.of(&state, .final, false, false));
    try t.expectEqual(.closed, Point.of(&state, .ack, false, true));
    try t.expectEqual(.park_turn, Point.of(&state, .service, false, true));
    try t.expectEqual(.park_guard, Point.of(&state, .guard, false, true));
    try t.expectEqual(.call, Point.of(&state, .guard, false, false));
    state.settings_index = 1;
    try t.expectEqual(.settings, Point.of(&state, .guard, false, false));
    state.settings_index = 0;
    state.explicit = null;
    try t.expectEqual(.window, Point.of(&state, .guard, false, false));
    state.data.?.origin = .response;
    try t.expectEqual(.response, Point.of(&state, .guard, false, false));
    state.data.?.origin = .backoff;
    state.tx = .{ .request = .{ .len = 3, .channel = 11, .cca = true, .max_backoffs = 1, .retries = 0 }, .config = .{ .chained = true, .channel = 11, .power = 0, .threshold = -75, .cca_mode = .energy, .ack_wait_us = 0 } };
    try t.expectEqual(.slot, Point.of(&state, .guard, false, false));
    state.backoff_exhausted = true;
    try t.expectEqual(.exhausted, Point.of(&state, .guard, false, false));
}

test "a hold ends with the END, waits for its own sample and serves it once" {
    if (!core.enhanced) return error.SkipZigTest;
    const state = listening();
    const start = 1_000 * ticks_per_us;
    var executor: TestExecutor = .{ .now = start, .end_at = start + 300 * ticks_per_us };
    var bench: Bench = .{ .hold = .{ .points = .initOne(.decision), .from_us = 0, .until_us = 2_000 } };
    executor.begin(&bench);
    executor.sample(&bench, &state, .service);
    try t.expect(bench.hold != null and bench.placed == null);
    const previous = executor.extended.samples.last;
    executor.sample(&bench, &state, .decision);
    try t.expectEqual(null, bench.hold);
    try t.expect(bench.placed.?.point == .decision and bench.placed.?.found and executor.now >= executor.end_at);
    try t.expect(executor.extended.samples.last - previous >= bench.placed.?.gap);
    // The driver's own time leaves the hold out.
    const stretch = bench.readings.stretch(.decision);
    try t.expectEqual(1, stretch.count);
    try t.expect(stretch.time <= 16);
    // Without an END the hold runs out, and one that is over holds nothing.
    executor.end_at = std.math.maxInt(Ticks);
    for ([_]u64{ 1_000, 0 }) |ahead| {
        bench.placed = null;
        bench.hold = .{ .points = .initOne(.decision), .from_us = 0, .until_us = executor.now / ticks_per_us + ahead };
        executor.sample(&bench, &state, .decision);
        if (ahead == 0) try t.expectEqual(null, bench.placed) else try t.expect(!bench.placed.?.found);
    }
}

test "the record of one ACK" {
    if (!core.enhanced) return error.SkipZigTest;
    const state = listening();
    var executor: TestExecutor = .{ .now = 16_000 };
    var bench: Bench = .{};
    executor.begin(&bench);
    executor.sample(&bench, &state, .service);
    inline for (.{ .admitted, .parsed, .built, .sealed }) |point| {
        executor.now += 16;
        bench.mark(&executor, &state, point);
    }
    try t.expect(!bench.record.?.notified());
    try t.expectEqual(16 * 5, bench.record.?.stage(.parsed));
    try t.expectEqual(null, bench.record.?.stage(.notified));
    bench.mark(&executor, &state, .notified);
    try t.expect(bench.record.?.notified());
}

/// Between two steps of the driver, and what the bench may add to a time.
const work = 20 * ticks_per_us;
const slack = 40;
/// Of one hook. A single one that stays in a time takes it past `slack`.
const hook_costs = [_]Ticks{ 0, 3 * slack };

fn expect_reading(slowest: Slowest, count: u32, time: Ticks) !void {
    errdefer std.debug.print("{any}, wanted {d} of {d}\n", .{ slowest, count, time });
    try t.expectEqual(count, slowest.count);
    try t.expect(slowest.time >= time and slowest.time <= if (count == 0) 0 else time + slack);
}

test "a time in A counts from the check, or from a sample after it" {
    if (!core.enhanced) return error.SkipZigTest;
    const before = listening();
    const after = on_air();
    // A `poll` or a call whose service sample finds the END, one whose decision
    // sample does, and one that finds nothing. An enhanced and a legacy frame.
    for ([_]Found{ .notified, .legacy, .nothing }) |found| for ([_]bool{ true, false }) |sampled| for ([_]Exit{ .poll, .call }) |exit| for (hook_costs) |cost| {
        var executor: TestExecutor = .{ .now = 16_000, .hook_cost = cost };
        var bench: Bench = .{};
        executor.begin(&bench);
        executor.sample(&bench, if (found == .nothing) &after else &before, .service);
        if (!sampled) {
            executor.now += work;
            executor.sample(&bench, if (found == .nothing) &after else &before, .decision);
        }
        switch (found) {
            .nothing => {},
            .notified => executor.answer(&bench, &before),
            .legacy => _ = executor.ack_clock(&bench),
        }
        if (sampled) {
            executor.now += 3 * work;
            executor.sample(&bench, &after, .decision);
        }
        executor.now += 2 * work;
        executor.end(&bench, &after, exit);
        const readings = &bench.readings;
        const decided = sampled and found != .nothing;
        try expect_reading(readings.decision, @intFromBool(decided), if (decided) 3 * work else 0);
        for (std.enums.values(Exit)) |e| for (std.enums.values(Found)) |f| for ([_]bool{ true, false }) |later| {
            const here = e == exit and f == found and later == decided;
            try expect_reading(readings.tail_in_a(e, f, later), @intFromBool(here), if (here) 2 * work else 0);
        };
        // Its steps are 16 ticks of the driver's each.
        const steps: Ticks = if (found == .notified) 4 * 16 else 0;
        const waited: Ticks = if (sampled) 3 * work else work;
        try expect_reading(readings.section(exit), 1, steps + 2 * work + waited);
        try t.expectEqual(0, readings.open_tail(exit).count);
        try t.expectEqual(0, readings.looks.made);
    };
}

test "a wait for the ACK counts from the check, or from a sample after it, and ends no tail" {
    if (!core.enhanced) return error.SkipZigTest;
    const before = listening();
    const after = on_air();
    for ([_]bool{ true, false }) |sampled| for (hook_costs) |cost| {
        var executor: TestExecutor = .{ .now = 16_000, .hook_cost = cost };
        var bench: Bench = .{};
        executor.begin(&bench);
        executor.sample(&bench, &before, .service);
        executor.answer(&bench, &before);
        if (sampled) {
            executor.now += work;
            executor.sample(&bench, &after, .decision);
        }
        executor.now += 2 * work;
        bench.note_wait_ack(&executor);
        executor.now += 50 * work;
        executor.sample(&bench, &after, .ack);
        executor.end(&bench, &after, .call);
        const readings = &bench.readings;
        try expect_reading(readings.wait_check, @intFromBool(!sampled), if (sampled) 0 else 2 * work);
        try expect_reading(readings.wait_sample, @intFromBool(sampled), if (sampled) 2 * work else 0);
        try t.expectEqual(0, readings.section(.call).count);
        for (&readings.tails_in_a) |*founds| for (founds) |*pair| for (pair) |tail| try t.expectEqual(0, tail.count);
        // The next section is one of its own.
        executor.begin(&bench);
        executor.sample(&bench, &after, .service);
        executor.end(&bench, &after, .call);
        try t.expectEqual(1, readings.section(.call).count);
        try t.expectEqual(1, readings.tail_in_a(.call, .nothing, false).count);
    };
}

test "an open tail has the same receiver at both ends" {
    if (!core.enhanced) return error.SkipZigTest;
    var executor: TestExecutor = .{ .now = 16_000 };
    var bench: Bench = .{};
    var state = listening();
    for ([_]enum { same, rearmed, stopped }{ .same, .rearmed, .stopped }, 1..) |end, sections| {
        state = listening();
        executor.begin(&bench);
        executor.sample(&bench, &state, .service);
        executor.now += work;
        if (end == .rearmed) state.arm += 1;
        if (end == .stopped) state.phase = .I;
        executor.end(&bench, &state, .poll);
        try expect_reading(bench.readings.open_tail(.poll), 1, work);
        try t.expectEqual(sections, bench.readings.section(.poll).count);
        // A new receiver is looked at too.
        try t.expectEqual(@min(sections, 2), bench.readings.looks.made);
    }
    // A section without a sample is read whole, if it can keep a receiver or
    // an ACK of ours waiting.
    for ([_]struct { core.State, u32 }{ .{ listening(), 1 }, .{ on_air(), 2 }, .{ .{}, 2 } }) |case| {
        executor.begin(&bench);
        executor.now += work;
        executor.end(&bench, &case[0], .call);
        try t.expectEqual(case[1], bench.readings.unsampled.count);
    }
    try t.expectEqual(work * 5, bench.readings.unsampled.time);
    try t.expectEqual(0, bench.readings.section(.call).count);
}

test "the way out has the look and what follows it, and only that" {
    if (!core.enhanced) return error.SkipZigTest;
    const state = listening();
    for ([_]bool{ false, true }) |held| {
        var executor: TestExecutor = .{ .now = 16_000 };
        var bench: Bench = .{};
        if (held) bench.hold = .{ .points = .initOne(.unmask), .from_us = 0, .until_us = 2_000 };
        executor.begin(&bench);
        executor.sample(&bench, &state, .service);
        executor.now += work;
        bench.before_look(&executor, &state, .poll);
        executor.now += 30;
        executor.extended.samples.look(&executor, &state);
        bench.after_look(&executor, &state);
        try t.expectEqual(held, bench.placed != null);
        executor.now += 20;
        bench.leave(&executor, &state, executor.bench_cycle_count(), 0, 0);
        const out = bench.readings.way_out(.poll);
        try t.expectEqual(1, bench.left.count);
        try t.expectEqual(1, out.count);
        try t.expect(out.time >= 50 * 5 and out.time <= 60 * 5);
    }
    // A section without a service is one that takes no sample, and the slowest
    // is named. One whose service is over is neither.
    var executor: TestExecutor = .{ .now = 16_000 };
    var bench: Bench = .{};
    for ([_]struct { u32, usize }{ .{ 10, 1 }, .{ 30, 2 }, .{ 20, 3 } }) |section| {
        bench.enter();
        bench.leave(&executor, &state, 0, section[0], section[1]);
    }
    try t.expectEqual(SlowestCycles{ .time = 30, .count = 3 }, bench.readings.unsampled);
    try t.expectEqual(2, bench.readings.unsampled_at);
    executor.begin(&bench);
    executor.sample(&bench, &state, .service);
    executor.end(&bench, &.{}, .call);
    try t.expectEqual(3, bench.readings.unsampled.count);
    for (std.enums.values(Exit)) |exit| try t.expectEqual(0, bench.readings.way_out(exit).count);
    // Each of them gave the mask up.
    try t.expectEqual(4, bench.left.count);
}

test "a hold dates the sample ahead of it, however early the call comes" {
    if (!core.enhanced) return error.SkipZigTest;
    const state = listening();
    const from = 1_000;
    // Too early for the hold, just in it, and late in it.
    for ([_]Ticks{ 400, from, 1_450 }) |call_us| {
        var executor: TestExecutor = .{ .now = call_us * ticks_per_us, .end_at = 1_500 * ticks_per_us };
        var bench: Bench = .{ .hold = .{ .points = .initOne(.decision), .from_us = from, .until_us = 1_530, .first = .{ .point = .service, .until_us = 1_460 } } };
        if (call_us < from) {
            executor.begin(&bench);
            executor.sample(&bench, &state, .service);
            try t.expect(executor.now < from * ticks_per_us and bench.hold.?.first != null);
            executor.now = from * ticks_per_us;
        }
        executor.begin(&bench);
        executor.sample(&bench, &state, .service);
        try t.expectEqual(null, bench.placed);
        const sampled = executor.extended.samples.last;
        try t.expect(sampled >= 1_460 * ticks_per_us and sampled < 1_462 * ticks_per_us);
        executor.sample(&bench, &state, .decision);
        const placed = bench.placed.?;
        try t.expect(placed.found and placed.point == .decision);
        try t.expect(placed.gap <= 41 * ticks_per_us);
        // Neither wait is the driver's time.
        try t.expect(bench.readings.stretch(.decision).time <= slack);
    }
}

test "a hold can wait at three samples ahead of its own" {
    if (!core.enhanced) return error.SkipZigTest;
    var state = listening();
    state.tx = .{ .request = .{ .len = 3, .channel = 11, .cca = true, .max_backoffs = 1, .retries = 0 }, .config = .{ .chained = true, .channel = 11, .power = 0, .threshold = -75, .cca_mode = .energy, .ack_wait_us = 0 } };
    var executor: TestExecutor = .{ .now = 1_000 * ticks_per_us, .end_at = 5_000 * ticks_per_us };
    var bench: Bench = .{ .hold = .{ .points = .initOne(.exhausted), .from_us = 0, .until_us = 6_000, .first = .{ .point = .slot, .until_us = 2_000 }, .second = .{ .point = .slot, .until_us = 4_000 }, .third = .{ .point = .service, .until_us = 4_500 } } };
    for ([_]u64{ 2_000, 4_000 }) |until| {
        executor.begin(&bench);
        executor.sample(&bench, &state, .service);
        executor.sample(&bench, &state, .guard);
        try t.expectEqual(null, bench.placed);
        try t.expect(executor.now >= until * ticks_per_us and executor.now < (until + 2) * ticks_per_us);
    }
    state.backoff_exhausted = true;
    executor.begin(&bench);
    executor.sample(&bench, &state, .service);
    try t.expect(executor.now >= 4_500 * ticks_per_us and executor.now < 4_502 * ticks_per_us);
    executor.sample(&bench, &state, .guard);
    try t.expect(bench.placed.?.found and bench.placed.?.point == .exhausted);
}

test "a hold in an open tail puts the END ahead of the last look or after it" {
    if (!core.enhanced) return error.SkipZigTest;
    const state = listening();
    for ([_]Point{ .tail, .unmask }) |point| {
        var executor: TestExecutor = .{ .now = 16_000, .end_at = 16_000 + 100 * ticks_per_us };
        var bench: Bench = .{ .hold = .{ .points = .initOne(point), .from_us = 0, .until_us = 2_000 } };
        executor.begin(&bench);
        executor.sample(&bench, &state, .service);
        const sampled = executor.now;
        executor.end(&bench, &state, .poll);
        const placed = bench.placed.?;
        try t.expect(placed.point == point and placed.found);
        try expect_reading(.{ .time = placed.gap, .count = 1 }, 1, executor.end_at - sampled);
        const ahead = point == .tail;
        // An END that waits for its service is not kept waiting for a reading.
        try t.expectEqual(@intFromBool(!ahead), bench.readings.open_tail(.poll).count);
        try t.expectEqual(@intFromBool(!ahead), bench.readings.section(.poll).count);
        try t.expect(bench.readings.open_tail(.poll).time <= slack);
        try t.expectEqual(if (ahead) ack_first.Samples.State.carried else .later, executor.extended.samples.state);
        try t.expectEqual(Readings.Looks{ .made = 1, .found = @intFromBool(ahead) }, bench.readings.looks);
        // Its ACK, sent or withheld, counts for the look that found the END.
        executor.begin(&bench);
        executor.sample(&bench, &state, .service);
        try t.expectEqual(Point.service, bench.last.point);
        executor.answer(&bench, &state);
        // Its record tells a late notify from an old date.
        const record = &bench.record.?;
        try t.expectEqual(ahead, record.carried);
        try t.expect(!record.carried_within(98) and record.carried_within(106) == ahead);
        // The step has four marks, 16 ticks apart.
        try t.expect(record.age >= record.dated + 4 * 16 and record.age <= record.dated + 4 * 16 + slack);
        executor.sample(&bench, &state, .decision);
        executor.answer(&bench, &state);
        try t.expectEqual(@intFromBool(ahead), bench.readings.looks.ready);
        try t.expectEqual(@intFromBool(ahead), bench.readings.looks.sent);
    }
}

test "the bench reads an open tail after the look, and leaves its hold out" {
    if (!core.enhanced) return error.SkipZigTest;
    const state = listening();
    // The hold of the tail runs out without an END.
    var executor: TestExecutor = .{ .now = 16_000 };
    var bench: Bench = .{ .hold = .{ .points = .initOne(.tail), .from_us = 0, .until_us = 1_100 } };
    executor.begin(&bench);
    executor.sample(&bench, &state, .service);
    executor.now += work;
    bench.before_look(&executor, &state, .poll);
    try t.expect(executor.now >= 1_100 * ticks_per_us and !bench.placed.?.found);
    try t.expectEqual(0, bench.readings.open_tail(.poll).count);
    executor.now += 8;
    executor.extended.samples.look(&executor, &state);
    bench.after_look(&executor, &state);
    bench.leave(&executor, &state, executor.bench_cycle_count(), 0, 0);
    try expect_reading(bench.readings.open_tail(.poll), 1, work);
    try expect_reading(bench.readings.section(.poll), 1, work);
}

test "readings of two runs merge to the slower of each" {
    var one: Readings = .{};
    var other: Readings = .{};
    one.decision.add(5);
    other.decision.add(9);
    other.decision.add(3);
    one.tails_in_a[1][2][0].add(7);
    other.tails_in_a[1][2][0].add(4);
    other.looks = .{ .made = 3, .found = 1 };
    one.merge(&other);
    try t.expectEqual(Slowest{ .time = 9, .count = 3 }, one.decision);
    try t.expectEqual(Slowest{ .time = 7, .count = 2 }, one.tail_in_a(.poll, .legacy, false));
    try t.expectEqual(3, one.looks.made);
}

test "the check judges the reading that ends its hold" {
    if (!core.enhanced) return error.SkipZigTest;
    const state = listening();
    const budget = 128 * ticks_per_us;
    // The slowest clock read at a qualified clock, 3.4 us, at each phase of the
    // hold's end.
    const read_cost = 55;
    for (0..read_cost) |phase| for ([_]struct { Ticks, bool }{ .{ 124 * ticks_per_us, true }, .{ 129 * ticks_per_us, false } }) |case| {
        const age, const inside = case;
        var executor: TestExecutor = .{ .now = 16_000, .read_cost = read_cost };
        var bench: Bench = .{ .check_age = age };
        executor.begin(&bench);
        executor.sample(&bench, &state, .service);
        executor.now += @intCast(phase);
        // The pending bit of a legacy frame is not held.
        try t.expect(executor.ack_clock(&bench) - bench.last.date < age);
        inline for (.{ .admitted, .parsed, .built, .sealed }) |point| bench.mark(&executor, &state, point);
        const judged = executor.ack_clock(&bench) - bench.last.date;
        try t.expect(judged >= age and judged < age + read_cost);
        try t.expectEqual(inside, judged <= budget);
        // The next service has a check of its own.
        executor.sample(&bench, &state, .service);
        try t.expect(executor.ack_clock(&bench) - bench.last.date < age);
    };
}

test "a forced check finds the END new, however old it is" {
    if (!core.enhanced) return error.SkipZigTest;
    const state = listening();
    for ([_]bool{ false, true }) |forced| {
        var executor: TestExecutor = .{ .now = 16_000 };
        var bench: Bench = .{ .force = forced, .check_age = 1_000 * ticks_per_us };
        executor.sample(&bench, &state, .service);
        bench.last.sealed = true;
        const date = bench.last.date;
        const judged = executor.ack_clock(&bench);
        // The hold still runs, and the readings still count from its end.
        try t.expect(bench.section.mark - date >= 1_000 * ticks_per_us);
        try t.expectEqual(if (forced) date else bench.section.mark, judged);
    }
}

test "an aligned ACK is the same frame at a word address" {
    var frame: [128]u8 align(4) = undefined;
    for (&frame, 0..) |*byte, i| byte.* = @truncate(i * 3);
    frame[ack_first.phr_at] = 40;
    var bench: Bench = .{};
    const phr = &frame[ack_first.phr_at];
    try t.expectEqual(phr, bench.ack_dma(phr));
    bench.aligned = true;
    const moved: [*]const u8 = @ptrCast(bench.ack_dma(phr));
    try t.expectEqual(0, @intFromPtr(moved) % 4);
    try t.expectEqualSlices(u8, frame[ack_first.phr_at..][0..41], moved[0..41]);
}
