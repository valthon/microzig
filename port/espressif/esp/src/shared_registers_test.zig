const std = @import("std");
const shared = @import("shared_registers.zig");
const counter = @import("hal/systimer_read.zig");

pub const Interrupt = struct {
    var depth: u8 = 0;
    var entries: usize = 0;

    pub fn enter_critical_section() Interrupt {
        if (depth == 0) entries += 1;
        depth += 1;
        return .{};
    }

    pub fn leave(_: Interrupt) void {
        depth -= 1;
    }
};

const Bus = struct {
    const Write = struct { register: u8, value: u32, section: usize };

    writes: [8]Write = undefined,
    len: usize = 0,
    deferred_isr: ?*Word = null,

    fn expect_sequence(self: Bus, expected: []const Write) !void {
        try std.testing.expectEqualSlices(Write, expected, self.writes[0..self.len]);
        try std.testing.expectEqual(0, Interrupt.depth);
    }
};

const Word = struct {
    bus: *Bus,
    register: u8 = 0,
    value: u32 = 0,
    inject: bool = false,

    pub fn read(self: *Word) u32 {
        const old = self.value;
        if (self.inject) {
            self.inject = false;
            if (Interrupt.depth == 0) {
                self.value |= 2;
            } else {
                self.bus.deferred_isr = self;
            }
        }
        return old;
    }

    pub fn write(self: *Word, value: u32) void {
        self.value = value;
        const bus = self.bus;
        bus.writes[bus.len] = .{
            .register = self.register,
            .value = value,
            .section = if (Interrupt.depth == 0) 0 else Interrupt.entries,
        };
        bus.len += 1;
    }

    pub fn write_raw(self: *Word, value: u32) void {
        self.write(value);
    }
};

fn run_deferred_isr(bus: *Bus) void {
    std.debug.assert(Interrupt.depth == 0);
    if (bus.deferred_isr) |word| word.value |= 2;
}

test "shared raw word preserves the ISR change" {
    var bus: Bus = .{};
    var word: Word = .{ .bus = &bus, .inject = true };
    shared.guarded_update(Interrupt, &word, 0, 1);
    run_deferred_isr(&bus);
    try std.testing.expectEqual(3, word.value);
}

const Packed = packed struct(u32) {
    foreground: u1,
    isr: u1,
    other: u30,
};

const PackedWord = struct {
    word: Word,

    pub fn read(self: *PackedWord) Packed {
        return @bitCast(self.word.read());
    }

    pub fn write_raw(self: *PackedWord, value: u32) void {
        self.word.write(value);
    }
};

test "shared packed MMIO word preserves the ISR change" {
    var bus: Bus = .{};
    var register: PackedWord = .{ .word = .{ .bus = &bus, .inject = true, .value = 8 } };
    shared.guarded_modify(Interrupt, &register, .{ .foreground = 1 });
    run_deferred_isr(&bus);
    try std.testing.expectEqual(11, register.word.value);
}

test "shared C3 two-word update preserves the ISR change" {
    for (0..2) |index| {
        var bus: Bus = .{};
        var low: Word = .{ .bus = &bus, .inject = index == 0 };
        var high: Word = .{ .bus = &bus, .inject = index == 1 };
        const pair: shared.Pair(*Word, *Word) = .{ .low = &low, .high = &high };
        shared.guarded_update(Interrupt, pair, 0, 0x1_0000_0001);
        run_deferred_isr(&bus);
        try std.testing.expectEqual(if (index == 0) @as(u32, 3) else 1, low.value);
        try std.testing.expectEqual(if (index == 1) @as(u32, 3) else 1, high.value);
    }
}

test "CPU clear and peripheral reset pulses each use one section" {
    var bus: Bus = .{};
    var low: Word = .{ .bus = &bus, .register = 1 };
    var high: Word = .{ .bus = &bus, .register = 2 };
    const section = Interrupt.entries + 1;
    shared.clear_pending(Interrupt, &low, 4);
    shared.reset_pulse(Interrupt, shared.Pair(*Word, *Word){ .low = &low, .high = &high }, 0x8_0000_0004);
    try bus.expect_sequence(&.{
        .{ .register = 1, .value = 4, .section = section },
        .{ .register = 1, .value = 0, .section = section },
        .{ .register = 1, .value = 4, .section = section + 1 },
        .{ .register = 2, .value = 8, .section = section + 1 },
        .{ .register = 1, .value = 0, .section = section + 1 },
        .{ .register = 2, .value = 0, .section = section + 1 },
    });
}

test "main watchdog unlock change latch lock uses one section" {
    const Config = struct {
        word: Word,

        pub fn read(self: *@This()) packed struct(u32) {
            WDT_EN: u1,
            WDT_FLASHBOOT_MOD_EN: u1,
            WDT_CONF_UPDATE_EN: u1,
            other: u29,
        } {
            return @bitCast(self.word.read());
        }

        pub fn write_raw(self: *@This(), value: u32) void {
            self.word.write(value);
        }
    };
    var bus: Bus = .{};
    var regs = struct { WDTWPROTECT: Word, WDTCONFIG0: Config }{
        .WDTWPROTECT = .{ .bus = &bus, .register = 1 },
        .WDTCONFIG0 = .{ .word = .{ .bus = &bus, .register = 2, .value = 0b1011 } },
    };
    const section = Interrupt.entries + 1;
    shared.disable_main_watchdog(Interrupt, &regs, 0x1234);
    try bus.expect_sequence(&.{
        .{ .register = 1, .value = 0x1234, .section = section },
        .{ .register = 2, .value = 0b1000, .section = section },
        .{ .register = 2, .value = 0b1100, .section = section },
        .{ .register = 1, .value = 0, .section = section },
    });
}

const Counter = struct {
    mode: enum { valid, drop_first, drop_first_sticky, drop_second_sticky, sticky, predecessor, never_valid, relatch, unstable },
    requests: usize = 0,
    reads: usize = 0,
    polls: usize = 0,
    value: u52 = 0x1_ffff_fff0,
    latched: u52 = 0,
    predecessor_completed: bool = false,

    pub fn request(self: *Counter) void {
        self.requests += 1;
        self.polls = 0;
        switch (self.mode) {
            .drop_first, .drop_first_sticky => if (self.requests == 1) return,
            .drop_second_sticky => if (self.requests == 2) return,
            .predecessor => {
                if (self.requests == 1) {
                    // Hardware finishes a predecessor just before this UPDATE
                    // would reach it. Both UPDATE writes in this pair drop.
                    self.latched = self.value - 10_000;
                    self.predecessor_completed = true;
                }
                if (self.requests <= 2) return;
            },
            .sticky, .never_valid => return,
            else => {},
        }
        self.latched = self.value;
        self.value +%= 1;
    }

    fn count_read(self: *Counter) void {
        std.debug.assert(Interrupt.depth == 0);
        self.reads += 1;
        if (self.reads > 2 * counter.reissue_limit * (3 * counter.poll_limit + 1))
            @panic("fake SYSTIMER read budget exhausted");
    }

    pub fn valid(self: *Counter) bool {
        self.count_read();
        self.polls += 1;
        switch (self.mode) {
            .never_valid => return false,
            .drop_first => return self.requests > 1,
            .unstable => return self.polls == counter.poll_limit,
            else => {},
        }
        return true;
    }

    pub fn low(self: *Counter) u32 {
        self.count_read();
        return @truncate(self.latched);
    }

    pub fn high(self: *Counter) u20 {
        self.count_read();
        if (self.mode == .relatch) {
            self.latched = 0x2_0000_0001;
            self.value = self.latched + 1;
            self.mode = .valid;
        }
        if (self.mode == .unstable) self.latched += 1;
        return @truncate(self.latched >> 32);
    }
};

test "SYSTIMER reissues a dropped UPDATE" {
    var io: Counter = .{ .mode = .drop_first };
    const expected = io.value + 1;
    try std.testing.expectEqual(expected, try counter.try_read(&io));
    try std.testing.expectEqual(3, io.requests);
    try std.testing.expectEqual(counter.poll_limit + 8, io.reads);
}

test "SYSTIMER recovers a fresh count when the first UPDATE drops with sticky VALID" {
    var io: Counter = .{ .mode = .drop_first_sticky, .latched = 0x1_ffff_ff00 };
    const expected = io.value;
    try std.testing.expectEqual(expected, try counter.try_read(&io));
    try std.testing.expectEqual(2, io.requests);
}

test "SYSTIMER retries a pair when the second UPDATE is dropped with sticky VALID" {
    var io: Counter = .{ .mode = .drop_second_sticky };
    const expected = io.value + 2;
    try std.testing.expectEqual(expected, try counter.try_read(&io));
    try std.testing.expectEqual(4, io.requests);
    try std.testing.expectEqual(16, io.reads);
}

test "SYSTIMER exhausts the pair budget when VALID stays sticky and VALUE never changes" {
    var io: Counter = .{ .mode = .sticky };
    try std.testing.expectError(error.Timeout, counter.try_read(&io));
    try std.testing.expectEqual(2 * counter.reissue_limit, io.requests);
    try std.testing.expectEqual(8 * counter.reissue_limit, io.reads);
}

test "SYSTIMER does not return an in-flight predecessor after a dropped UPDATE" {
    var io: Counter = .{ .mode = .predecessor };
    const expected = io.value + 1;
    try std.testing.expectEqual(expected, try counter.try_read(&io));
    try std.testing.expect(io.predecessor_completed);
    try std.testing.expectEqual(4, io.requests);
}

test "SYSTIMER never-valid latch times out within the read budget" {
    var io: Counter = .{ .mode = .never_valid };
    try std.testing.expectError(error.Timeout, counter.try_read(&io));
    try std.testing.expectEqual(counter.reissue_limit, io.requests);
    try std.testing.expectEqual(counter.reissue_limit * counter.poll_limit, io.reads);
}

test "SYSTIMER retries LO and HI after a nested latch" {
    var io: Counter = .{ .mode = .relatch };
    try std.testing.expectEqual(0x2_0000_0002, try counter.try_read(&io));
    try std.testing.expectEqual(2, io.requests);
    try std.testing.expectEqual(10, io.reads);
}

test "SYSTIMER reissues and times out when LO never stabilizes" {
    var io: Counter = .{ .mode = .unstable };
    try std.testing.expectError(error.Timeout, counter.try_read(&io));
    try std.testing.expectEqual(counter.reissue_limit, io.requests);
    try std.testing.expectEqual(counter.reissue_limit * (3 * counter.poll_limit + 1), io.reads);
}

/// `State.read` and the inlined `State.read_resident` the BLE callbacks use must agree.
fn read_with(comptime resident: bool, state: *counter.State, io: anytype, comptime unit: Unit) u52 {
    if (!resident) return state.read(Interrupt, io, unit);
    return state.read_resident(Interrupt, io, struct {
        fn fail() noreturn {
            std.debug.panic("SYSTIMER {t} snapshot timed out", .{unit});
        }
    }.fail);
}

const Unit = enum { unit0, unit1 };

test "SYSTIMER keeps its last count during a loss and resumes after repair" {
    inline for (.{ false, true }) |resident| {
        var state: counter.State = .{};
        var io: Counter = .{ .mode = .valid, .value = 5119 };
        const first = read_with(resident, &state, &io, .unit0);
        io.value = first -% 1025;
        try std.testing.expectEqual(first, read_with(resident, &state, &io, .unit0));
        try std.testing.expectEqual(first, state.last);

        // The guard loads the counter without changing the fold state.
        io.value = first +% 99;
        try std.testing.expectEqual(first +% 100, read_with(resident, &state, &io, .unit0));

        // A reader preempted across the repair folds its pre-repair sample last.
        io.value = first -% 1024;
        try std.testing.expectEqual(first +% 100, read_with(resident, &state, &io, .unit0));
    }
}

test "SYSTIMER returns a rolled-over snapshot and a load resets the panic seed" {
    inline for (.{ false, true }) |resident| {
        var state: counter.State = .{};
        const last_tick = std.math.maxInt(u52);
        var io: Counter = .{ .mode = .valid, .value = last_tick - 1 };
        try std.testing.expectEqual(last_tick, read_with(resident, &state, &io, .unit0));
        io.value = last_tick;
        try std.testing.expectEqual(0, read_with(resident, &state, &io, .unit0));
        try std.testing.expectEqual(0, state.last);
        try std.testing.expectEqual(1, state.revolution);

        io.value = 32;
        state.reset_last(Interrupt, io.value);
        try std.testing.expectEqual(32, state.last);
        io.value += 6;
        try std.testing.expectEqual(39, read_with(resident, &state, &io, .unit0));
        try std.testing.expectEqual(39, state.last);
        try std.testing.expectEqual(1, state.revolution);
    }
}

fn unexpected_snapshot_failure() noreturn {
    @panic("unexpected SYSTIMER snapshot failure");
}

test "SYSTIMER extended clock seeds above half span and clamps preempted readers" {
    const wrap: u64 = 1 << 52;
    var state: counter.State = .{};
    var io: Counter = .{ .mode = .valid };
    const Read = struct {
        fn sample(s: *counter.State, fake: *Counter, value: u52) u64 {
            fake.* = .{ .mode = .valid, .value = value -% 1 };
            return s.read_extended(Interrupt, fake, unexpected_snapshot_failure, false, false);
        }
    };

    try std.testing.expectEqual(wrap - 10, Read.sample(&state, &io, std.math.maxInt(u52) - 9));
    try std.testing.expect(state.seeded);
    try std.testing.expectEqual(0, state.revolution);
    try std.testing.expectEqual(wrap + 8, Read.sample(&state, &io, 8));
    try std.testing.expectEqual(wrap + 8, Read.sample(&state, &io, std.math.maxInt(u52) - 1));
    try std.testing.expectEqual(wrap + 8, Read.sample(&state, &io, 5));
    try std.testing.expectEqual(8, state.last);
    try std.testing.expectEqual(1, state.revolution);

    state = .{};
    try std.testing.expectEqual(10, Read.sample(&state, &io, 10));
    const late = (wrap / 2) + 10;
    try std.testing.expectEqual(10, Read.sample(&state, &io, late));
    try std.testing.expectEqual(10, state.last);
    try std.testing.expectEqual(0, state.revolution);
}

test "SYSTIMER extended fallback carries across wrap and a reload preserves failure" {
    const wrap: u64 = 1 << 52;
    var state: counter.State = .{};
    state.reset_last(Interrupt, @intCast(wrap - counter.ticks_per_us));
    var io: Counter = .{ .mode = .never_valid };
    try std.testing.expectEqual(wrap, state.read_extended(Interrupt, &io, unexpected_snapshot_failure, true, false));
    try std.testing.expect(state.failed);
    state.reset_last(Interrupt, 32);
    try std.testing.expectEqual(wrap + 32 + counter.ticks_per_us, state.read_extended(Interrupt, &io, unexpected_snapshot_failure, true, false));
    try std.testing.expectEqual(counter.reissue_limit, io.requests);

    state.revolution = std.math.maxInt(u12);
    state.reset_last(Interrupt, @intCast(wrap - counter.ticks_per_us));
    _ = state.read_extended(Interrupt, &io, unexpected_snapshot_failure, true, false);
    try std.testing.expectEqual(std.math.maxInt(u12), state.revolution);
}

var panic_counter: Counter = .{ .mode = .never_valid };
var panic_state: counter.State = .{ .seeded = true, .last = std.math.maxInt(u52) - counter.ticks_per_us };

fn verify_panic_reads(comptime resident: bool) fn () bool {
    return struct {
        fn verify() bool {
            const reads = panic_counter.reads;
            const last = panic_state.last;
            const first = read_with(resident, &panic_state, &panic_counter, .unit1);
            const second = read_with(resident, &panic_state, &panic_counter, .unit1);
            return reads == counter.reissue_limit * counter.poll_limit and
                panic_counter.reads == reads and first == last +% counter.ticks_per_us and
                second == first +% counter.ticks_per_us and panic_state.last == second;
        }
    }.verify;
}

fn expect_first_timeout_panic(comptime resident: bool) !void {
    const runner = @import("root");
    if (!@hasDecl(runner, "after_panic")) return error.SkipZigTest;
    runner.after_panic = verify_panic_reads(resident);
    _ = read_with(resident, &panic_state, &panic_counter, .unit1);
}

test "SYSTIMER first timeout panics" {
    try expect_first_timeout_panic(false);
}

test "SYSTIMER resident first timeout panics" {
    try expect_first_timeout_panic(true);
}
