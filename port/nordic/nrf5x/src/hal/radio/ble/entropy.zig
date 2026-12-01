//! Single-producer, single-consumer entropy pool for the nRF52840 BLE glue.
const std = @import("std");
const microzig = @import("microzig");
const root = @import("root");

// Provisional until F1 measures the largest controller request and provider draws.
pub const pool_size = 64;
pub const Pool = PoolWith(Hardware);
pub const Event = union(enum) {
    rand_poll: usize,
    provider_draw: struct { requested: usize, available: u32 },
};

fn fill_level(head: u32, tail: u32) u32 {
    return head -% tail;
}

fn slot(counter: u32) usize {
    return counter % pool_size;
}

fn wait_budget_us(missing: usize) u64 {
    // nRF52840 PS v1.11 §6.21, typical t_RNG,START and t_RNG,BC.
    return 16 *| (128 +| (120 *| @as(u64, missing)));
}

fn PoolWith(comptime Registers: type) type {
    return struct {
        const Self = @This();
        pub const capacity = pool_size;

        bytes: [pool_size]u8 = undefined,
        // The handler writes head. Only the foreground writes tail.
        head: u32 = 0,
        tail: u32 = 0,
        regs: Registers = .{},

        /// Init step 7, after routing the owner and configuring the IRQ priority.
        pub fn start(self: *Self) void {
            self.regs.enable_bias_correction();
            self.clear_event();
            self.regs.clear_pending();
            self.regs.enable_event_interrupt();
            self.regs.enable_irq();
            self.regs.start_rng();
        }

        /// The BLE vector passes the pool of its routed owner, if any.
        pub fn rng_interrupt(owner: ?*Self) void {
            const self = owner orelse return Registers.reset(null);
            self.handle_ready();
        }

        /// Handles VALRDY when the vector already has a stationary pool.
        pub fn handle_ready(self: *Self) void {
            if (!self.regs.event_ready()) return;
            const byte = self.regs.read_value();
            self.clear_event();

            const head = @atomicLoad(u32, &self.head, .monotonic);
            const tail = @atomicLoad(u32, &self.tail, .acquire);
            if (fill_level(head, tail) == pool_size) {
                self.regs.stop_rng();
                return;
            }
            self.bytes[slot(head)] = byte;
            @atomicStore(u32, &self.head, head +% 1, .release);
        }

        fn clear_event(self: *Self) void {
            self.regs.clear_event();
            // nrfx nrf_event_readback: complete the clear on the peripheral bus.
            _ = self.regs.event_ready();
        }

        /// Fill the request in order, waiting only for bytes missing on the first take.
        /// A timeout can leave a prefix written.
        pub fn take(self: *Self, out: []u8) error{Timeout}!void {
            return self.take_request(out, Registers.observe_enabled);
        }

        pub fn take_coex_seed(self: *Self, out: *[8]u8) error{Timeout}!void {
            // PS v1.11 §4.1: the CPU cannot run more than 64 loop
            // iterations per microsecond, even if HAL time stops.
            const initial_head = self.sample_head();
            if (Registers.observe_enabled) self.observe_draw(out.len, initial_head);
            if (self.take_once(initial_head, out, .whole) == out.len) return;
            const budget = wait_budget_us(out.len);
            const deadline = self.regs.now_us() +| budget;
            const checks: usize = @intCast(64 * budget);
            for (0..checks) |_| {
                const head = self.sample_head();
                if (self.regs.now_us() >= deadline) break;
                if (self.take_once(head, out, .whole) == out.len) return;
            }
            return error.Timeout;
        }

        fn take_request(self: *Self, out: []u8, comptime provider_draw: bool) error{Timeout}!void {
            const initial_head = self.sample_head();
            if (provider_draw and Registers.observe_enabled) self.observe_draw(out.len, initial_head);
            var taken = self.take_once(initial_head, out, .partial);
            if (taken == out.len) return;
            const deadline = self.regs.now_us() +| wait_budget_us(out.len - taken);
            while (taken < out.len) {
                const head = self.sample_head();
                if (self.regs.now_us() >= deadline) return error.Timeout;
                taken += self.take_once(head, out[taken..], .partial);
            }
        }

        /// SDC rand_poll must fill the request or reset (sdc_soc.h, sdc_rand_source_t).
        pub fn rand_poll(owner: ?*Self, out: []u8) void {
            const self = owner orelse return Registers.reset(null);
            if (Registers.observe_enabled) self.regs.observe(.{ .rand_poll = out.len });
            self.take_request(out, false) catch Registers.reset(&self.regs);
        }

        /// Try a whole draw without waiting. The first attempt sets its deadline.
        /// An expired or short draw leaves the output and tail alone.
        pub fn take_whole(self: *Self, out: []u8, deadline: *?u64) error{Timeout}!bool {
            const head = self.sample_head();
            if (Registers.observe_enabled) self.observe_draw(out.len, head);
            const now = self.regs.now_us();
            if (deadline.* == null) deadline.* = now +| wait_budget_us(out.len);
            if (now >= deadline.*.?) return error.Timeout;
            return self.take_once(head, out, .whole) == out.len;
        }

        const TakeMode = enum { partial, whole };

        /// Foreground snapshot, used to prefill the standalone P-256 timing test.
        pub fn fill(self: *const Self) u32 {
            return self.fill_at(@atomicLoad(u32, &self.head, .acquire));
        }

        fn fill_at(self: *const Self, head: u32) u32 {
            return fill_level(head, @atomicLoad(u32, &self.tail, .monotonic));
        }

        fn observe_draw(self: *Self, requested: usize, head: u32) void {
            self.regs.observe(.{ .provider_draw = .{ .requested = requested, .available = self.fill_at(head) } });
        }

        // Timed callers check the clock after this load and consume only this snapshot.
        fn sample_head(self: *Self) u32 {
            const head = @atomicLoad(u32, &self.head, .acquire);
            if (Registers == FakeRng) self.regs.after_head_sample(self);
            return head;
        }

        fn take_once(self: *Self, head: u32, out: []u8, mode: TakeMode) usize {
            const tail = @atomicLoad(u32, &self.tail, .monotonic);
            const available = fill_level(head, tail);
            const count = if (mode == .whole and available < out.len) 0 else @min(available, out.len);
            for (out[0..count], 0..) |*byte, offset| {
                byte.* = self.bytes[slot(tail +% @as(u32, @intCast(offset)))];
            }
            if (Registers == FakeRng) self.regs.inject(self, .before_tail_store);
            if (mode == .partial or count != 0)
                @atomicStore(u32, &self.tail, tail +% @as(u32, @intCast(count)), .release);
            if (Registers == FakeRng) self.regs.inject(self, .after_tail_store);
            // Keep START after the tail store so it undoes a STOP that saw the old tail.
            if (Registers == Hardware) asm volatile ("dmb" ::: .{ .memory = true });
            self.regs.start_rng();
            return count;
        }
    };
}

const Hardware = struct {
    const rng = microzig.chip.peripherals.RNG;
    const irq = microzig.cpu.interrupt;
    const observe_enabled = @hasDecl(root, "ble_entropy_observer");

    fn observe(_: Hardware, event: Event) void {
        root.ble_entropy_observer(event);
    }

    fn enable_bias_correction(_: Hardware) void {
        rng.CONFIG.write(.{ .DERCEN = .Enabled });
    }

    fn clear_event(_: Hardware) void {
        rng.EVENTS_VALRDY.write_raw(0);
    }

    fn clear_pending(_: Hardware) void {
        irq.clear_pending(.RNG);
    }

    fn enable_event_interrupt(_: Hardware) void {
        rng.INTENSET.write(.{ .VALRDY = .Enabled });
    }

    fn enable_irq(_: Hardware) void {
        irq.enable(.RNG);
    }

    fn start_rng(_: Hardware) void {
        rng.TASKS_START.write_raw(1);
    }

    fn stop_rng(_: Hardware) void {
        rng.TASKS_STOP.write_raw(1);
    }

    fn event_ready(_: Hardware) bool {
        return rng.EVENTS_VALRDY.raw != 0;
    }

    fn read_value(_: Hardware) u8 {
        return rng.VALUE.read().VALUE;
    }

    fn now_us(_: Hardware) u64 {
        return microzig.hal.time.get_time_since_boot().to_us();
    }

    fn reset(_: ?*Hardware) noreturn {
        microzig.hal.ble.reset();
    }
};

pub const TestPool = PoolWith(FakeRng);

const FakeRng = struct {
    const Boundary = enum { before_tail_store, after_tail_store };
    const ResetCalls = struct { owned: usize = 0, ownerless: usize = 0 };

    // The reset path can run before a pool exists. Keep its record in the fake.
    threadlocal var reset_calls: ResetCalls = .{};
    const observe_enabled = true;

    init_steps: u8 = 0,
    running: bool = false,
    starts: usize = 0,
    stops: usize = 0,
    event: bool = false,
    clear_pending_read: bool = false,
    event_reads: usize = 0,
    event_clears: usize = 0,
    value: u8 = 0,
    value_reads: usize = 0,
    clear_readbacks: usize = 0,
    clock_reads: usize = 0,
    clock_us: u64 = 0,
    tick_us: u64 = 0,
    refill_pool: ?*TestPool = null,
    late_byte: ?struct { before_us: u64, value: u8 } = null,
    late_injections: usize = 0,
    hook: ?Boundary = null,
    injections: usize = 0,
    injected_tail: u32 = 0,
    starts_at_injection: usize = 0,
    observations: []Event = &.{},
    observed: usize = 0,

    fn observe(self: *FakeRng, event: Event) void {
        if (self.observed == self.observations.len) return;
        self.observations[self.observed] = event;
        self.observed += 1;
    }

    fn enable_bias_correction(self: *FakeRng) void {
        std.debug.assert(self.init_steps == 0);
        self.init_steps = 1;
    }

    fn clear_event(self: *FakeRng) void {
        self.event_clears += 1;
        if (self.init_steps == 1) self.init_steps = 2;
        self.clear_pending_read = self.event;
    }

    fn clear_pending(self: *FakeRng) void {
        std.debug.assert(self.init_steps == 2);
        self.init_steps = 3;
    }

    fn enable_event_interrupt(self: *FakeRng) void {
        std.debug.assert(self.init_steps == 3);
        self.init_steps = 4;
    }

    fn enable_irq(self: *FakeRng) void {
        std.debug.assert(self.init_steps == 4);
        self.init_steps = 5;
    }

    fn start_rng(self: *FakeRng) void {
        std.debug.assert(self.init_steps == 5 or self.init_steps == 6);
        self.init_steps = 6;
        self.starts += 1;
        self.running = true;
    }

    fn stop_rng(self: *FakeRng) void {
        self.stops += 1;
        self.running = false;
    }

    fn event_ready(self: *FakeRng) bool {
        self.event_reads += 1;
        if (self.clear_pending_read) {
            self.clear_pending_read = false;
            self.event = false;
            self.clear_readbacks += 1;
        }
        return self.event;
    }

    fn read_value(self: *FakeRng) u8 {
        self.value_reads += 1;
        return self.value;
    }

    fn now_us(self: *FakeRng) u64 {
        self.clock_reads += 1;
        if (self.refill_pool) |pool| {
            if (self.running) feed_byte(pool, @truncate(self.value_reads));
        }
        defer self.clock_us +|= self.tick_us;
        return self.clock_us;
    }

    fn reset(self: ?*FakeRng) void {
        if (self == null) {
            reset_calls.ownerless += 1;
        } else {
            reset_calls.owned += 1;
        }
    }

    fn after_head_sample(self: *FakeRng, pool: *TestPool) void {
        const late = self.late_byte orelse return;
        if (self.clock_us != late.before_us) return;
        self.late_byte = null;
        // Model an interrupt after the snapshot that publishes a byte past expiry.
        self.clock_us += 2;
        self.late_injections += 1;
        feed_byte(pool, late.value);
    }

    fn inject(self: *FakeRng, pool: *TestPool, boundary: Boundary) void {
        if (self.hook != boundary) return;
        self.hook = null;
        self.injections += 1;
        self.injected_tail = @atomicLoad(u32, &pool.tail, .monotonic);
        self.starts_at_injection = self.starts;
        feed_byte(pool, 0xee);
        // After tail moves, the first byte takes the free slot. The next stops at full.
        if (boundary == .after_tail_store) feed_byte(pool, 0xff);
    }
};

pub fn reset_count_for_test() usize {
    return FakeRng.reset_calls.owned + FakeRng.reset_calls.ownerless;
}

pub fn feed_byte(pool: *TestPool, byte: u8) void {
    std.debug.assert(!pool.regs.event);
    pool.regs.value = byte;
    pool.regs.event = true;
    TestPool.rng_interrupt(pool);
}

fn fill_for_test(pool: *TestPool) void {
    for (0..pool_size) |byte| feed_byte(pool, @truncate(byte));
}

test "entropy: observer sees controller requests and each provider draw's sampled fill" {
    var events: [4]Event = undefined;
    var pool: TestPool = .{};
    pool.regs.observations = &events;
    pool.start();
    for (0..8) |byte| feed_byte(&pool, @intCast(byte));

    var request: [3]u8 = undefined;
    TestPool.rand_poll(&pool, &request);
    var candidate: [6]u8 = undefined;
    var deadline: ?u64 = null;
    try std.testing.expect(!try pool.take_whole(&candidate, &deadline));
    feed_byte(&pool, 8);
    feed_byte(&pool, 9);
    try std.testing.expect(try pool.take_whole(&candidate, &deadline));
    try pool.take(request[0..1]);

    try std.testing.expectEqual(events.len, pool.regs.observed);
    try std.testing.expectEqualSlices(Event, &.{
        .{ .rand_poll = 3 },
        .{ .provider_draw = .{ .requested = 6, .available = 5 } },
        .{ .provider_draw = .{ .requested = 6, .available = 7 } },
        .{ .provider_draw = .{ .requested = 1, .available = 1 } },
    }, &events);
}

test "entropy: refill and drain" {
    var pool: TestPool = .{ .head = std.math.maxInt(u32) - 1, .tail = std.math.maxInt(u32) - 1 };
    pool.start();
    try std.testing.expectEqual(@as(u8, 6), pool.regs.init_steps);
    fill_for_test(&pool);
    var out: [pool_size]u8 = undefined;
    try pool.take(&out);
    for (out, 0..) |byte, i| try std.testing.expectEqual(i, byte);
    try std.testing.expectEqual(@as(u32, pool_size - 2), pool.tail);
    try std.testing.expectEqual(pool.head, pool.tail);
    feed_byte(&pool, 8);
    feed_byte(&pool, 9);
    try pool.take(out[0..2]);
    try std.testing.expectEqualSlices(u8, &.{ 8, 9 }, out[0..2]);
    try std.testing.expectEqual(@as(usize, 3), pool.regs.starts);
    try std.testing.expectEqual(@as(usize, 0), pool.regs.clock_reads);
}

test "entropy: request larger than the pool" {
    var pool: TestPool = .{};
    pool.start();
    fill_for_test(&pool);
    pool.regs.refill_pool = &pool;
    pool.regs.tick_us = 120;
    // Cross both the pool boundary and the fake's repeating byte sequence.
    const request_size = @max(pool_size, 1 << @bitSizeOf(u8)) + 7;
    var out: [request_size]u8 = undefined;
    try pool.take(&out);
    for (out, 0..) |byte, i| try std.testing.expectEqual(@as(u8, @truncate(i)), byte);
}

test "entropy: rand_poll past its deadline resets" {
    var pool: TestPool = .{};
    pool.start();
    feed_byte(&pool, 5);
    pool.regs.tick_us = 1;
    var out: [2]u8 = @splat(0xff);
    const before = FakeRng.reset_calls;
    TestPool.rand_poll(&pool, &out);
    try std.testing.expectEqual(before.owned + 1, FakeRng.reset_calls.owned);
    try std.testing.expectEqual(before.ownerless, FakeRng.reset_calls.ownerless);
    try std.testing.expectEqual(@as(u64, 3969), pool.regs.clock_us);
    try std.testing.expectEqualSlices(u8, &.{ 5, 0xff }, &out);
}

test "entropy: rand_poll resets when the final byte arrives after the deadline" {
    var pool: TestPool = .{};
    pool.start();
    feed_byte(&pool, 5);
    const one_byte_deadline_us = 3968;
    pool.regs.tick_us = one_byte_deadline_us - 1;
    pool.regs.late_byte = .{ .before_us = one_byte_deadline_us - 1, .value = 6 };
    const before = FakeRng.reset_calls;
    var out: [2]u8 = @splat(0xff);

    TestPool.rand_poll(&pool, &out);

    try std.testing.expectEqual(@as(usize, 1), pool.regs.late_injections);
    try std.testing.expectEqual(@as(usize, 2), pool.regs.clock_reads);
    try std.testing.expectEqual(before.owned + 1, FakeRng.reset_calls.owned);
    try std.testing.expectEqual(@as(u32, 2), pool.head);
    try std.testing.expectEqual(@as(u32, 1), pool.tail);
    try std.testing.expectEqualSlices(u8, &.{ 5, 0xff }, &out);
}

test "entropy: RNG interrupt without an owner resets once" {
    const before = FakeRng.reset_calls;
    TestPool.rng_interrupt(null);
    try std.testing.expectEqual(before.ownerless + 1, FakeRng.reset_calls.ownerless);
    try std.testing.expectEqual(before.owned, FakeRng.reset_calls.owned);
}

test "entropy: rand_poll without an owner resets once" {
    const before = FakeRng.reset_calls;
    var out: [1]u8 = .{0xff};
    TestPool.rand_poll(null, &out);
    try std.testing.expectEqual(before.ownerless + 1, FakeRng.reset_calls.ownerless);
    try std.testing.expectEqual(before.owned, FakeRng.reset_calls.owned);
    try std.testing.expectEqual(@as(u8, 0xff), out[0]);
}

fn test_tail_store_race(boundary: FakeRng.Boundary, expected_tail: u32) !void {
    var pool: TestPool = .{};
    pool.start();
    fill_for_test(&pool);
    pool.regs.hook = boundary;
    var first: [1]u8 = undefined;
    try pool.take(&first);
    try std.testing.expectEqual(@as(u8, 0), first[0]);
    try std.testing.expectEqual(@as(usize, 1), pool.regs.injections);
    try std.testing.expectEqual(expected_tail, pool.regs.injected_tail);
    try std.testing.expectEqual(@as(usize, 1), pool.regs.starts_at_injection);
    try std.testing.expectEqual(@as(usize, 1), pool.regs.stops);
    try std.testing.expect(pool.regs.running);
    try std.testing.expectEqual(@as(u32, pool_size) + expected_tail, pool.head);
    if (boundary == .after_tail_store) try std.testing.expectEqual(@as(u8, 0xee), pool.bytes[0]);
}

test "entropy: handler stops at full before the take's tail store, RNG running after the take" {
    try test_tail_store_race(.before_tail_store, 0);
}

test "entropy: handler stops at full after the take's tail store, RNG running after the take" {
    try test_tail_store_race(.after_tail_store, 1);
}

test "entropy: byte latched after a stop" {
    var pool: TestPool = .{};
    pool.start();
    fill_for_test(&pool);
    feed_byte(&pool, 0xaa);
    try std.testing.expect(!pool.regs.running);
    feed_byte(&pool, 0xbb);
    try std.testing.expectEqual(@as(usize, 2), pool.regs.stops);
    try std.testing.expectEqual(@as(u32, pool_size), pool.head);
    try std.testing.expectEqual(@as(usize, pool_size + 2), pool.regs.clear_readbacks);
    try std.testing.expect(!pool.regs.event);
}

test "entropy: entry with EVENTS_VALRDY clear stores nothing" {
    var pool: TestPool = .{};
    pool.start();
    feed_byte(&pool, 42);
    const reads = pool.regs.event_reads;
    const clears = pool.regs.event_clears;
    TestPool.rng_interrupt(&pool);
    try std.testing.expectEqual(reads + 1, pool.regs.event_reads);
    try std.testing.expectEqual(clears, pool.regs.event_clears);
    try std.testing.expectEqual(@as(usize, 1), pool.regs.value_reads);
    try std.testing.expectEqual(@as(usize, 1), pool.regs.clear_readbacks);
    try std.testing.expectEqual(@as(u32, 1), pool.head);
}

test "entropy: start clears a prelatched byte before receiving a fresh byte" {
    var pool: TestPool = .{ .regs = .{ .event = true, .value = 0xee } };
    pool.start();
    try std.testing.expect(!pool.regs.event);
    try std.testing.expectEqual(@as(usize, 1), pool.regs.clear_readbacks);
    try std.testing.expectEqual(@as(usize, 0), pool.regs.value_reads);
    try std.testing.expectEqual(@as(u32, 0), pool.head);

    feed_byte(&pool, 0xab);
    try std.testing.expectEqual(@as(u32, 1), pool.head);
    var out: [1]u8 = undefined;
    try pool.take(&out);
    try std.testing.expectEqual(@as(u8, 0xab), out[0]);
}

test "entropy: coexistence seed times out with stopped HAL time and an empty pool" {
    var pool: TestPool = .{};
    pool.start();
    var seed: [8]u8 = @splat(0xff);
    try std.testing.expectError(error.Timeout, pool.take_coex_seed(&seed));
    try std.testing.expectEqual(0, pool.regs.clock_us);
    try std.testing.expectEqual(@as([8]u8, @splat(0xff)), seed);
}
