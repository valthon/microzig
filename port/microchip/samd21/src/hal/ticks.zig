//! Pure ARMv6-M SysTick arithmetic (ARM DDI 0419E B3.3.1).
pub fn Counter(comptime mhz: u32) type {
    return struct {
        pub const period: u24 = @intCast(mhz << 18);
        pub const span = (@as(u64, 1) << 32) * period;

        epoch: u32,
        elapsed: u24,
        /// The time that passed while SysTick stood still, in microseconds.
        offset: u64 = 0,

        pub fn sample(epoch: u32, counter: u24, pending: bool) @This() {
            return .{
                .epoch = epoch +% @intFromBool(pending),
                .elapsed = if (counter == 0) 0 else period - counter,
            };
        }

        pub fn cycles(value: @This()) u64 {
            return @as(u64, value.epoch) * period + value.elapsed + value.offset * mhz;
        }

        pub fn us(value: @This()) u64 {
            return (@as(u64, value.epoch) << 18) + value.elapsed / mhz + value.offset;
        }
    };
}

pub fn delay_cycles(us: u32, max_hz: u32) u64 {
    return (@as(u64, us) * max_hz + 999_999) / 1_000_000;
}

/// Counts the cycles between samples of `Counter.cycles`. While interrupts are masked, one wrap stays
/// pending and each later one is lost, which takes the samples back by one period.
pub const Elapsed = struct {
    last: u64,
    cycles: u64 = 0,

    /// Never counts more than has passed. It counts less if two calls are more than a period apart
    /// while interrupts are masked.
    pub fn update(elapsed: *Elapsed, now: u64, period: u24) u64 {
        elapsed.cycles += if (now >= elapsed.last) now - elapsed.last else now + period - elapsed.last;
        elapsed.last = now;
        return elapsed.cycles;
    }
};

test "SysTick counter zero and pending wrap at both rates" {
    const expect = @import("std").testing.expectEqual;
    inline for (.{ 8, 48 }) |mhz| {
        const C = Counter(mhz);
        try expect(0, C.sample(0, 0, false).cycles());
        try expect(1, C.sample(0, C.period - 1, false).cycles());
        try expect(C.period - 1, C.sample(0, 1, false).cycles());
        try expect(C.period, C.sample(0, 0, true).cycles());
        try expect(C.period, C.sample(1, 0, false).cycles());
        try expect(C.period + 1, C.sample(0, C.period - 1, true).cycles());
        try expect((1 << 18) + 1, C.sample(1, C.period - mhz, false).us());
        try expect(C.span - 1, C.sample(0xffff_ffff, 1, false).cycles());
        try expect(0, C.sample(0xffff_ffff, 0, true).cycles());
    }
}

test "an offset moves the time and the cycles alike" {
    const expect = @import("std").testing.expectEqual;
    inline for (.{ 8, 48 }) |mhz| {
        const C = Counter(mhz);
        // A week.
        const offset = 7 * 86_400 * 1_000_000;
        inline for (.{ .{ 0, false }, .{ C.period - 1, false }, .{ 5, true } }) |state| {
            var counter: C = .sample(3, state[0], state[1]);
            const us = counter.us();
            const cycles = counter.cycles();
            counter.offset = offset;
            try expect(us + offset, counter.us());
            try expect(cycles + offset * mhz, counter.cycles());
            try expect(counter.us(), counter.cycles() / mhz);
        }
    }
}

test "delays round up using the fastest clock" {
    const expect = @import("std").testing.expectEqual;
    try expect(9, delay_cycles(1, 8_160_000));
    try expect(204, delay_cycles(25, 8_160_000));
    try expect(49, delay_cycles(1, 49_000_000));
}

/// SysTick and its handler over real time. The handler runs only while interrupts are on.
fn TimeModel(comptime mhz: u32) type {
    return struct {
        const C = Counter(mhz);

        now: u64,
        epoch: u32,
        pending: bool = false,
        masked: bool = false,

        fn init(start: u64) @This() {
            return .{ .now = start, .epoch = @intCast(start / C.period) };
        }

        fn advance(model: *@This(), step: u64) void {
            for (model.now / C.period..(model.now + step) / C.period) |_| {
                if (model.masked) model.pending = true else model.epoch += 1;
            }
            model.now += step;
        }

        fn unmask(model: *@This()) void {
            model.epoch += @intFromBool(model.pending);
            model.pending = false;
            model.masked = false;
        }

        fn sample(model: @This()) u64 {
            const elapsed: u24 = @intCast(model.now % C.period);
            const counter: u24 = if (elapsed == 0) 0 else C.period - elapsed;
            return C.sample(model.epoch, counter, model.pending).cycles();
        }
    };
}

test "elapsed time stays right with interrupts masked for any length" {
    const expect = @import("std").testing.expectEqual;
    inline for (.{ 8, 48 }) |mhz| {
        const Model = TimeModel(mhz);
        const period: u64 = Model.C.period;
        for ([_]u64{ 0, 1, period / 2, period - 1, 5 * period + 17 }) |start| {
            for ([_]u64{ 997, period / 3, period - 1 }) |step| {
                var model: Model = .init(start);
                var elapsed: Elapsed = .{ .last = model.sample() };
                // On, masked over several wraps, on again.
                for (0..3) |round| {
                    if (round == 1) model.masked = true;
                    if (round == 2) model.unmask();
                    for (0..4 * period / step + 1) |_| {
                        model.advance(step);
                        const counted = elapsed.update(model.sample(), Model.C.period);
                        try expect(model.now - start, counted);
                    }
                }
            }
        }
    }
}

test "elapsed time counts an offset that is raised between two checks, also across a lost wrap" {
    const std = @import("std");
    const Model = TimeModel(48);
    const period: u64 = Model.C.period;
    for ([_]u64{ 0, 48, period - 48, period, 100 * period }) |offset| {
        for ([_]u64{ 0, 480, period - 1 }) |step| {
            var model: Model = .init(5 * period - 240);
            var elapsed: Elapsed = .{ .last = model.sample() };
            model.masked = true;
            model.advance(step);
            try std.testing.expectEqual(step + offset, elapsed.update(model.sample() + offset, Model.C.period));
            // A second wrap is lost. The offset can hide that it is, and then a period is missing.
            model.advance(period);
            const counted = elapsed.update(model.sample() + 2 * offset, Model.C.period);
            try std.testing.expect(counted <= step + period + 2 * offset);
            try std.testing.expect(counted + period >= step + period + 2 * offset);
        }
    }
}

test "a check that is late by more than a period counts less, never more" {
    const expect = @import("std").testing.expect;
    const Model = TimeModel(48);
    const period: u64 = Model.C.period;
    var model: Model = .init(1234);
    model.masked = true;
    var elapsed: Elapsed = .{ .last = model.sample() };
    for ([_]u64{ 3 * period + 5, 10, 2 * period }) |step| {
        model.advance(step);
        try expect(elapsed.update(model.sample(), Model.C.period) <= model.now - 1234);
    }
}
