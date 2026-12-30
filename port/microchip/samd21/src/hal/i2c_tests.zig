//! Runs the transaction state machine of i2c.zig on a model of the SERCOM, the two lines, a device and
//! time. "DS" is DS40001882L.
const std = @import("std");
const sercom = @import("sercom.zig");
const steps = @import("i2c_steps.zig");
const Seat = @import("sercom_tests.zig").Seat;
const testing = std.testing;

const Engine = steps.Engine(*Model);
const Transaction = steps.Transaction;

const device_address = 0x19;

/// The device answers a read with these bytes. The period is not a power of two, so a lost, doubled
/// or moved byte shows.
fn answer(i: usize) u8 {
    return @truncate(i *% 7 +% i / 251 +% 3);
}

/// Every access takes one microsecond.
const Model = struct {
    const Action = enum { address_write, address_read, send, acknowledge, stop };
    const Fault = union(enum) {
        /// The byte ends with this instead.
        event: struct { steps.Flags, steps.Status },
        refused,
        /// The byte never ends.
        hang,
        /// The register write never synchronizes.
        never_synchronized,
    };
    const Lines = struct {
        external_pull_up: bool = true,
        pull: steps.Pull = .none,
        driven_low: bool = false,
        /// By something else on the bus.
        held_low: bool = false,

        fn is_high(line: Lines) bool {
            if (line.driven_low or line.held_low) return false;
            return line.external_pull_up or line.pull == .up;
        }
    };

    engine: *Engine = undefined,
    now: u64 = 0,
    masked: bool = false,
    /// This driver's handler is in the vector table.
    installed: bool = true,
    dispatches: bool = true,

    // The SERCOM.
    configured: bool = false,
    configurations: usize = 0,
    configure_fails: bool = false,
    reset_fails: bool = false,
    enabled: bool = false,
    flags_register: steps.Flags = .{},
    status_register: steps.Status = .{},
    action: ?Action = null,
    /// The old flag stays until the write is synchronized (DS 28.10.8).
    synchronizing: usize = 0,
    moving: usize = 0,
    byte_time: usize = 10,
    data: u8 = 0,

    // The transfer, as the device sees it.
    actions: usize = 0,
    bytes: usize = 0,
    fault_at: ?usize = null,
    fault: Fault = undefined,
    stop_hangs: bool = false,
    written: [700]u8 = undefined,
    written_count: usize = 0,
    read_count: usize = 0,
    acknowledges: usize = 0,
    stops: usize = 0,
    addressed: [4]struct { u7, steps.Direction } = undefined,
    addressed_count: usize = 0,

    // The lines while they are GPIO.
    sda: Lines = .{},
    scl: Lines = .{},
    scl_held_until: u64 = 0,
    /// What a device still drives on SDA, the next bit in bit 0.
    bits: u16 = 0,
    bits_left: usize = 0,
    pulses: usize = 0,
    line_starts: usize = 0,
    line_stops: usize = 0,

    // The claim. Without a seat the only other driver is `other`.
    seat: ?Seat = null,
    owned: bool = false,
    ours: bool = false,
    other: union(enum) { none, holds, frame: usize } = .none,
    leaves: usize = 0,
    holds: usize = 0,

    /// Runs once, before the access with this number that comes with interrupts on.
    preempt_at: ?usize = null,
    preemption: *const fn (*Model) void = undefined,
    accesses: usize = 0,

    fn access(model: *Model) void {
        if (!model.masked) {
            if (model.preempt_at == model.accesses) {
                model.preempt_at = null;
                model.preemption(model);
            }
            model.accesses += 1;
        }
        model.tick();
    }

    fn tick(model: *Model) void {
        model.now += 1;
        if (model.synchronizing > 0) {
            if (model.fault_at != model.bytes or model.fault != .never_synchronized) model.synchronizing -= 1;
            if (model.synchronizing == 0) {
                model.flags_register.controller_on_bus = false;
                model.flags_register.client_on_bus = false;
                model.moving = model.byte_time;
            }
        } else if (model.moving > 0) {
            model.moving -= 1;
            if (model.moving == 0) model.end_action();
        }
        model.dispatch();
    }

    fn dispatch(model: *Model) void {
        if (model.masked or !model.dispatches or !model.is_requested()) return;
        model.engine.interrupt();
        // The line follows the flags, so this would enter the handler again without end.
        std.debug.assert(!model.is_requested());
    }

    fn is_requested(model: *Model) bool {
        return model.enabled and @as(u8, @bitCast(model.flags_register)) != 0;
    }

    fn end_action(model: *Model) void {
        const action = model.action.?;
        if (action == .stop) {
            if (model.stop_hangs) return;
            model.stops += 1;
            model.status_register.bus_state = .idle;
            return;
        }
        defer model.bytes += 1;
        var refused = false;
        if (model.fault_at == model.bytes) switch (model.fault) {
            .event => |event| {
                model.flags_register, model.status_register = event;
                return;
            },
            .refused => refused = true,
            .hang => return,
            .never_synchronized => {},
        };
        model.status_register.not_acknowledged = refused;
        switch (action) {
            .address_write, .send => {
                if (action == .send) {
                    model.written[model.written_count] = model.data;
                    model.written_count += 1;
                }
                model.flags_register.controller_on_bus = true;
            },
            .address_read, .acknowledge => if (refused) {
                model.flags_register.controller_on_bus = true;
            } else {
                model.data = answer(model.read_count);
                model.read_count += 1;
                model.flags_register.client_on_bus = true;
            },
            .stop => unreachable,
        }
    }

    /// Any of the writes that move the bus.
    fn act(model: *Model, action: Action) void {
        model.access();
        std.debug.assert(model.owned and model.configured and model.synchronizing == 0 and model.moving == 0);
        if (model.seat) |seat| seat.check();
        const status_bits = model.status_register;
        // DS 28.6.2.4.2.
        std.debug.assert(!status_bits.bus_error and !status_bits.arbitration_lost);
        model.actions += 1;
        model.action = action;
        model.synchronizing = 3;
    }

    const CriticalSection = struct {
        model: *Model,
        was_masked: bool,

        pub fn leave(cs: CriticalSection) void {
            cs.model.masked = cs.was_masked;
            // From the first event of a transaction until its result is taken.
            const has_transaction = switch (cs.model.engine.phase) {
                .off, .idle => false,
                .writing, .reading, .stopping => true,
                .failed => cs.model.engine.result != null,
            };
            std.debug.assert(cs.model.holds == @intFromBool(has_transaction));
            cs.model.dispatch();
        }
    };

    pub fn enter_critical_section(model: *Model) CriticalSection {
        defer model.masked = true;
        return .{ .model = model, .was_masked = model.masked };
    }

    pub fn prevent_standby(model: *Model) void {
        model.holds += 1;
    }

    pub fn allow_standby(model: *Model) void {
        model.holds -= 1;
    }

    pub fn acquire(model: *Model) error{Busy}!sercom.Acquired {
        model.access();
        if (model.owned or model.other != .none) return error.Busy;
        if (model.seat) |seat| model.ours = try seat.acquire() == .ready;
        model.owned = true;
        defer model.ours = true;
        return if (model.ours) .ready else .configure;
    }

    pub fn release(model: *Model) void {
        std.debug.assert(model.owned and !model.is_requested());
        // Another driver can take the block at once.
        std.debug.assert(model.moving == 0 and model.synchronizing == 0);
        if (model.seat) |seat| seat.release();
        model.owned = false;
    }

    pub fn leave(model: *Model) void {
        if (model.seat) |seat| seat.leave();
        if (!model.ours) return;
        std.debug.assert(!model.enabled or !model.owned);
        model.owned = false;
        model.ours = false;
        model.leaves += 1;
        model.clear();
        model.release_lines();
    }

    fn clear(model: *Model) void {
        model.configured = false;
        model.enabled = false;
        model.flags_register = .{};
        model.status_register = .{};
        model.synchronizing = 0;
        model.moving = 0;
    }

    pub fn advance(model: *Model) bool {
        model.access();
        switch (model.other) {
            .none => return if (model.seat) |seat| seat.advance() else !model.owned,
            .holds => return false,
            .frame => |*left| {
                left.* -|= 1;
                if (left.* == 0) model.other = .none;
                return true;
            },
        }
    }

    const Timeout = struct {
        model: *Model,
        start: u64,
        us: u64,

        pub fn expired(timer: *Timeout) bool {
            timer.model.access();
            return timer.model.now - timer.start >= timer.us;
        }
    };

    pub fn timeout(model: *Model, us: u32) Timeout {
        return .{ .model = model, .start = model.now, .us = us };
    }

    pub fn delay_us(model: *Model, us: u32) void {
        for (0..us) |_| model.access();
    }

    pub fn reset(model: *Model) error{Timeout}!void {
        model.access();
        std.debug.assert(model.owned);
        model.clear();
        if (model.reset_fails) return error.Timeout;
    }

    pub fn configure(model: *Model) error{Timeout}!void {
        try model.reset();
        model.configurations += 1;
        if (model.configure_fails) return error.Timeout;
        std.debug.assert(model.is_high(.sda) and model.is_high(.scl));
        std.debug.assert(model.sda.pull == .none and model.scl.pull == .none);
        model.configured = true;
        if (model.seat) |seat| seat.configure();
        model.status_register.bus_state = .idle;
    }

    pub fn status(model: *Model) steps.Status {
        model.access();
        return model.status_register;
    }

    pub fn flags(model: *Model) steps.Flags {
        model.access();
        return model.flags_register;
    }

    pub fn clear_flags(model: *Model) void {
        model.access();
        model.flags_register = .{};
    }

    pub fn enable_interrupts(model: *Model) void {
        model.access();
        model.enabled = model.installed;
    }

    pub fn disable_interrupts(model: *Model) void {
        model.access();
        model.enabled = false;
    }

    pub fn send_address(model: *Model, address: u7, direction: steps.Direction) void {
        std.debug.assert(model.status_register.bus_state == .idle or model.status_register.bus_state == .owner);
        model.act(if (direction == .read) .address_read else .address_write);
        model.addressed[model.addressed_count] = .{ address, direction };
        model.addressed_count += 1;
        model.status_register.bus_state = .owner;
    }

    pub fn send(model: *Model, byte: u8) void {
        std.debug.assert(model.flags_register.controller_on_bus);
        model.act(.send);
        model.data = byte;
    }

    pub fn receive(model: *Model) u8 {
        model.access();
        std.debug.assert(model.flags_register.client_on_bus);
        return model.data;
    }

    pub fn command(model: *Model, which: steps.Command) void {
        std.debug.assert(model.status_register.bus_state == .owner);
        model.act(switch (which) {
            .acknowledge => .acknowledge,
            .stop => .stop,
        });
        if (which == .acknowledge) model.acknowledges += 1;
    }

    pub fn synchronize(model: *Model) error{Timeout}!void {
        for (0..1_000) |_| {
            if (model.synchronizing == 0) return;
            model.access();
        }
        return error.Timeout;
    }

    fn line_of(model: *Model, line: steps.Line) *Lines {
        return switch (line) {
            .sda => &model.sda,
            .scl => &model.scl,
        };
    }

    pub fn release_lines(model: *Model) void {
        for ([_]steps.Line{ .sda, .scl }) |line| {
            model.release_line(line);
            model.pull(line, .none);
        }
    }

    pub fn pull(model: *Model, line: steps.Line, direction: steps.Pull) void {
        model.line_of(line).pull = direction;
    }

    pub fn is_high(model: *Model, line: steps.Line) bool {
        model.access();
        if (line == .scl and model.now < model.scl_held_until) return false;
        if (line == .sda and model.bits_left > 0 and model.bits & 1 == 0) return false;
        return model.line_of(line).is_high();
    }

    pub fn drive_low(model: *Model, line: steps.Line) void {
        const was_high = model.is_high(line);
        model.line_of(line).driven_low = true;
        if (!was_high) return;
        switch (line) {
            // The device puts its next bit on the line after the falling edge.
            .scl => {
                model.pulses += 1;
                model.bits >>= 1;
                model.bits_left -|= 1;
            },
            .sda => if (model.is_high(.scl)) {
                model.line_starts += 1;
            },
        }
    }

    pub fn release_line(model: *Model, line: steps.Line) void {
        const was_high = model.is_high(line);
        model.line_of(line).driven_low = false;
        if (line == .sda and !was_high and model.is_high(.sda) and model.is_high(.scl)) model.line_stops += 1;
    }
};

pub const Bench = struct {
    model: Model = .{},
    engine: Engine = undefined,

    /// The model is on, with an initialized bus.
    fn init(bench: *Bench) !void {
        bench.connect();
        try bench.engine.init();
        bench.model.accesses = 0;
    }

    pub fn start(bench: *Bench, seat: Seat) !void {
        bench.model.seat = seat;
        try bench.init();
    }

    pub fn exchange(bench: *Bench) !void {
        try bench.expect_works();
    }

    /// Starts a transaction that holds the claim until `finish`.
    pub fn begin(bench: *Bench) !void {
        bench.forget_transfer();
        try bench.engine.start(.{ .address = device_address, .write = &.{"ab"} }, 10_000);
    }

    pub fn finish(bench: *Bench) !void {
        while (true) if (bench.engine.poll()) |result| return result;
    }

    fn connect(bench: *Bench) void {
        bench.engine = .{ .io = &bench.model };
        bench.model.engine = &bench.engine;
    }

    fn forget_transfer(bench: *Bench) void {
        const model = &bench.model;
        model.actions = 0;
        model.bytes = 0;
        model.written_count = 0;
        model.read_count = 0;
        model.acknowledges = 0;
        model.stops = 0;
        model.addressed_count = 0;
    }

    /// Runs a transaction on a bus without faults, and checks all of it.
    fn expect_works(bench: *Bench) !void {
        bench.forget_transfer();
        var buffer: [3]u8 = undefined;
        try bench.engine.run(.{ .address = device_address, .write = &.{"ab"}, .read = &.{&buffer} }, 10_000);
        try testing.expectEqualStrings("ab", bench.model.written[0..bench.model.written_count]);
        for (buffer, 0..) |byte, i| try testing.expectEqual(answer(i), byte);
        try testing.expectEqual(1, bench.model.stops);
        try bench.expect_idle();
    }

    fn expect_idle(bench: *Bench) !void {
        try testing.expectEqual(steps.Phase.idle, bench.engine.phase);
        try testing.expectEqual(null, bench.engine.result);
        try testing.expect(bench.model.status_register.bus_state != .owner);
        try bench.expect_released();
    }

    fn expect_released(bench: *Bench) !void {
        try testing.expect(!bench.model.owned and !bench.model.enabled and !bench.model.masked);
        try testing.expectEqual(0, bench.model.holds);
        try testing.expectEqual(null, bench.engine.poll());
    }

    fn clear_fault(bench: *Bench) void {
        bench.model.fault_at = null;
        bench.model.stop_hangs = false;
    }
};

const Mode = enum {
    /// The interrupt moves the bytes, `poll` takes the result.
    interrupt,
    /// The blocking call without a handler.
    polled,
    /// The blocking call with a handler, but interrupts masked.
    masked,
};

fn transfer(bench: *Bench, mode: Mode, transaction: Transaction, timeout_us: u32) steps.Error!void {
    bench.forget_transfer();
    const model = &bench.model;
    model.installed = mode != .polled;
    switch (mode) {
        .interrupt => {
            try bench.engine.start(transaction, timeout_us);
            while (true) if (bench.engine.poll()) |result| return result;
        },
        .polled => return bench.engine.run(transaction, timeout_us),
        .masked => {
            const cs = model.enter_critical_section();
            defer cs.leave();
            return bench.engine.run(transaction, timeout_us);
        },
    }
}

const modes = [_]Mode{ .interrupt, .polled, .masked };

const Flags = steps.Flags;
const Status = steps.Status;

/// A transaction right after an event, before the handler has seen it.
const Situation = struct {
    write: usize,
    read: ?usize,
    handled: usize,

    /// The bus uses the lists of chunks after `start`.
    const Chunks = struct { write: [1][]const u8, read: [1][]u8 };

    fn reach(situation: Situation, bench: *Bench, bytes: []const u8, buffer: []u8, chunks: *Chunks) !void {
        const model = &bench.model;
        model.dispatches = false;
        chunks.* = .{ .write = .{bytes[0..situation.write]}, .read = .{buffer[0 .. situation.read orelse 0]} };
        try bench.engine.start(.{
            .address = device_address,
            .write = &chunks.write,
            .read = if (situation.read == null) null else &chunks.read,
        }, 100_000);
        for (0..situation.handled + 1) |i| {
            while (!model.is_requested()) model.tick();
            if (i < situation.handled) bench.engine.interrupt();
        }
    }
};

const Expected = struct {
    phase: steps.Phase,
    result: ?(steps.Error!void) = null,
    action: ?Model.Action = null,
};

/// The rows of the handler's table in the design doc, in their order.
fn expected_step(situation: Situation, phase: steps.Phase, flags: Flags, status: Status) Expected {
    const main = flags.controller_on_bus;
    const sub = flags.client_on_bus;
    const nack = status.not_acknowledged;
    const reading = phase == .reading;
    if (!main and !sub and !flags.@"error") return .{ .phase = phase };
    if (status.low_timeout or status.client_timeout or status.controller_timeout) return .{ .phase = .failed, .result = error.Timeout };
    if (status.bus_error) return .{ .phase = .failed, .result = error.BusError };
    if (status.arbitration_lost) return .{ .phase = .stopping, .result = error.ArbitrationLost };
    if (flags.@"error" or (main and sub) or (sub and !reading) or (main and !nack and reading))
        return .{ .phase = .failed, .result = error.BusError };

    const addresses: usize = if (situation.write > 0 and situation.read != null) situation.write + 1 else 0;
    const addressing = situation.handled == 0 or situation.handled == addresses;
    if (main and nack) return .{
        .phase = .stopping,
        .result = if (addressing) error.DeviceNotPresent else error.NoAcknowledge,
        .action = .stop,
    };
    if (main) {
        if (situation.handled < situation.write) return .{ .phase = .writing, .action = .send };
        if (situation.read != null) return .{ .phase = .reading, .action = .address_read };
        return .{ .phase = .stopping, .result = {}, .action = .stop };
    }
    const last = situation.handled - addresses + 1 == situation.read.?;
    if (last) return .{ .phase = .stopping, .result = {}, .action = .stop };
    return .{ .phase = .reading, .action = .acknowledge };
}

test "every combination of flags and errors, at every kind of step" {
    for ([_]Situation{
        .{ .write = 0, .read = null, .handled = 0 },
        .{ .write = 2, .read = null, .handled = 0 },
        .{ .write = 2, .read = null, .handled = 1 },
        .{ .write = 2, .read = null, .handled = 2 },
        .{ .write = 1, .read = 2, .handled = 1 },
        .{ .write = 1, .read = 2, .handled = 2 },
        .{ .write = 1, .read = 2, .handled = 3 },
        .{ .write = 0, .read = 1, .handled = 0 },
        .{ .write = 0, .read = 3, .handled = 0 },
        .{ .write = 0, .read = 3, .handled = 1 },
        .{ .write = 0, .read = 3, .handled = 2 },
    }) |situation| for (0..8) |flag_bits| for (0..128) |error_bits| {
        const flags: Flags = @bitCast(@as(u8, @intCast(flag_bits & 3 | flag_bits >> 2 << 7)));
        const errors: u8 = @intCast(error_bits);
        const status: Status = .{
            .bus_error = errors & 1 != 0,
            .arbitration_lost = errors & 2 != 0,
            .not_acknowledged = errors & 4 != 0,
            .low_timeout = errors & 8 != 0,
            .controller_timeout = errors & 16 != 0,
            .client_timeout = errors & 32 != 0,
            .length_error = errors & 64 != 0,
            .bus_state = .owner,
        };
        var bench: Bench = .{};
        try bench.init();
        const model = &bench.model;
        var buffer: [4]u8 = @splat(0xee);
        var chunks: Situation.Chunks = undefined;
        try situation.reach(&bench, "xy", &buffer, &chunks);
        const expected = expected_step(situation, bench.engine.phase, flags, status);
        model.flags_register = flags;
        model.status_register = status;
        const actions = model.actions;
        const data = model.data;
        const stored = buffer;
        bench.engine.interrupt();

        try testing.expect(!model.is_requested());
        try testing.expectEqual(expected.phase, bench.engine.phase);
        try testing.expectEqualDeep(expected.result, bench.engine.result);
        try testing.expectEqual(expected.phase == .writing or expected.phase == .reading, model.enabled);
        if (expected.action) |action| {
            try testing.expectEqual(actions + 1, model.actions);
            try testing.expectEqual(action, model.action.?);
        } else {
            try testing.expectEqual(actions, model.actions);
            try testing.expectEqual(Flags{}, model.flags_register);
        }
        const stores = bench.engine.phase != .failed and flags.client_on_bus and !status.arbitration_lost;
        const position = situation.handled -| if (situation.write > 0 and situation.read != null) situation.write + 1 else @as(usize, 0);
        for (stored, buffer, 0..) |before, after, i|
            try testing.expectEqual(if (stores and i == position) data else before, after);

        // The handler has nothing to do before the next event.
        const phase = bench.engine.phase;
        model.flags_register = .{};
        bench.engine.interrupt();
        try testing.expectEqual(phase, bench.engine.phase);
        bench.engine.cancel();
        model.dispatches = true;
        try bench.expect_released();
    };
}

test "the handler does nothing outside of a transaction" {
    for ([_]enum { off, idle, stopping, failed }{ .off, .idle, .stopping, .failed }) |state| {
        var bench: Bench = .{};
        bench.connect();
        if (state != .off) try bench.engine.init();
        const model = &bench.model;
        if (state == .stopping or state == .failed) {
            model.fault_at = 0;
            model.fault = if (state == .failed) .{ .event = .{ .{ .@"error" = true }, .{ .bus_error = true } } } else .refused;
            try bench.engine.start(.{ .address = device_address }, 1_000);
            while (bench.engine.phase == .writing) model.tick();
        }
        const phase = bench.engine.phase;
        const actions = model.actions;
        model.flags_register = @bitCast(@as(u8, 0x83));
        bench.engine.interrupt();
        try testing.expectEqualStrings(@tagName(state), @tagName(phase));
        try testing.expectEqual(phase, bench.engine.phase);
        try testing.expectEqual(actions, model.actions);
    }
}

test "writes and reads of every kind, by interrupt and polled" {
    var bytes: [256]u8 = undefined;
    for (&bytes, 0..) |*byte, i| byte.* = @truncate(i *% 13 +% 1);
    for (modes) |mode| for ([_]usize{ 0, 1, 2, 5, 256 }) |write| for ([_]?usize{ null, 1, 2, 3, 255, 256, 600 }) |read| {
        var bench: Bench = .{};
        try bench.init();
        const model = &bench.model;
        var buffer: [601]u8 = @splat(0xee);
        const chunks: [1][]u8 = .{buffer[0 .. read orelse 0]};
        const transaction: Transaction = .{
            .address = device_address,
            .write = &.{bytes[0..write]},
            .read = if (read == null) null else &chunks,
        };
        // The second one finds the block configured.
        for (0..2) |_| {
            try transfer(&bench, mode, transaction, 100_000);
            try testing.expectEqualSlices(u8, bytes[0..write], model.written[0..model.written_count]);
            const count = read orelse 0;
            for (buffer[0..count], 0..) |byte, i| try testing.expectEqual(answer(i), byte);
            try testing.expectEqual(0xee, buffer[count]);
            // Only the last byte is not acknowledged.
            try testing.expectEqual(count, model.read_count);
            try testing.expectEqual(count -| 1, model.acknowledges);
            try testing.expectEqual(1, model.stops);
            const addresses: []const steps.Direction = if (read == null) &.{.write} else if (write == 0) &.{.read} else &.{ .write, .read };
            try testing.expectEqual(addresses.len, model.addressed_count);
            for (addresses, model.addressed[0..addresses.len]) |direction, addressed| {
                try testing.expectEqual(device_address, addressed[0]);
                try testing.expectEqual(direction, addressed[1]);
            }
            try bench.expect_idle();
        }
        try testing.expectEqual(1, model.configurations);
        try testing.expectEqual(0, model.leaves);
    };
}

test "chunks of any size make one transfer" {
    var bench: Bench = .{};
    try bench.init();
    var a: [2]u8 = undefined;
    var b: [0]u8 = undefined;
    var c: [3]u8 = undefined;
    try transfer(&bench, .interrupt, .{
        .address = device_address,
        .write = &.{ "", "ab", "", "", "cde", "" },
        .read = &.{ &b, &a, &b, &c, &b },
    }, 1_000);
    try testing.expectEqualStrings("abcde", bench.model.written[0..bench.model.written_count]);
    for (a ++ c, 0..) |byte, i| try testing.expectEqual(answer(i), byte);
    try testing.expectError(error.NoData, transfer(&bench, .interrupt, .{ .address = 1, .write = &.{"a"}, .read = &.{ &b, &b } }, 1_000));
    try testing.expectError(error.NoData, transfer(&bench, .polled, .{ .address = 1, .read = &.{} }, 1_000));
    try testing.expectEqual(0, bench.model.actions);
    try bench.expect_idle();
}

/// Writes three bytes and reads four. Seven bytes with the addresses end with an event.
const bytes_moved = 1 + 3 + 4;
var fault_buffer: [4]u8 = undefined;
const mixed: Transaction = .{ .address = device_address, .write = &.{ "a", "bc" }, .read = &.{&fault_buffer} };

test "a NACK at the address and at each data byte ends the transfer" {
    for (modes) |mode| for (0..5) |at| {
        var bench: Bench = .{};
        try bench.init();
        const model = &bench.model;
        model.fault_at = at;
        model.fault = .refused;
        const expected: steps.Error = if (at == 0 or at == 4) error.DeviceNotPresent else error.NoAcknowledge;
        try testing.expectError(expected, transfer(&bench, mode, mixed, 1_000));
        // The byte that was refused is the last.
        try testing.expectEqual(@min(at, 3), model.written_count);
        try testing.expectEqual(0, model.read_count);
        try testing.expectEqual(1, model.stops);
        try bench.expect_idle();
        try testing.expectEqual(1, model.configurations);
        bench.clear_fault();
        try bench.expect_works();
    };
}

test "after a lost arbitration nothing touches the bus" {
    for (modes) |mode| for (0..bytes_moved) |at| for ([_]Flags{ .{ .controller_on_bus = true }, .{ .controller_on_bus = true, .@"error" = true }, .{ .@"error" = true } }) |flags| {
        var bench: Bench = .{};
        try bench.init();
        const model = &bench.model;
        model.fault_at = at;
        model.fault = .{ .event = .{ flags, .{ .arbitration_lost = true, .bus_state = .busy } } };
        const start = model.now;
        try testing.expectError(error.ArbitrationLost, transfer(&bench, mode, mixed, 10_000));
        // It does not wait for the other host.
        try testing.expect(model.now - start < 1_000);
        try testing.expectEqual(at + 1, model.actions);
        try testing.expectEqual(0, model.stops);
        try bench.expect_idle();
        bench.clear_fault();

        try testing.expectError(error.Busy, bench.engine.start(mixed, 1_000));
        try bench.expect_idle();
        model.status_register = .{ .bus_state = .idle };
        try bench.expect_works();
        try testing.expectEqual(1, model.configurations);
    };
}

test "a bus error or a clock held too long is reported, and the next transaction recovers" {
    const Case = struct { Status, steps.Error };
    for (modes) |mode| for (0..bytes_moved) |at| for ([_]Case{
        .{ .{ .bus_error = true, .arbitration_lost = true, .bus_state = .busy }, error.BusError },
        .{ .{ .bus_error = true, .low_timeout = true }, error.Timeout },
    }) |case| {
        const status, const expected = case;
        var bench: Bench = .{};
        try bench.init();
        const model = &bench.model;
        model.fault_at = at;
        model.fault = .{ .event = .{ .{ .controller_on_bus = true, .@"error" = true }, status } };
        try testing.expectError(expected, transfer(&bench, mode, mixed, 10_000));
        try testing.expectEqual(at + 1, model.actions);
        try testing.expectEqual(1, model.leaves);
        try testing.expectEqual(steps.Phase.failed, bench.engine.phase);
        try bench.expect_released();
        bench.clear_fault();
        try bench.expect_works();
        try testing.expectEqual(2, model.configurations);
    };
}

test "a flag that comes with the STOP does not reach the next transaction" {
    for (modes) |mode| {
        var bench: Bench = .{};
        try bench.init();
        try transfer(&bench, mode, mixed, 1_000);
        bench.model.flags_register = .{ .@"error" = true };
        try transfer(&bench, mode, mixed, 1_000);
        try bench.expect_idle();
    }
}

test "a byte, a register write or a STOP that never ends" {
    for (modes) |mode| for (0..bytes_moved + 1) |at| for ([_]Model.Fault{ .hang, .never_synchronized }) |fault| {
        var bench: Bench = .{};
        try bench.init();
        const model = &bench.model;
        // The last one is the STOP.
        if (at == bytes_moved and fault == .hang) model.stop_hangs = true else {
            model.fault_at = at;
            model.fault = fault;
        }
        const start = model.now;
        // `start` does not wait for its own write.
        const expected: steps.Error = if (fault == .hang or at == 0) error.Timeout else error.BusError;
        try testing.expectError(expected, transfer(&bench, mode, mixed, 1_000));
        try testing.expect(model.now - start < 2_500);
        try testing.expectEqual(steps.Phase.failed, bench.engine.phase);
        try bench.expect_released();
        bench.clear_fault();
        try bench.expect_works();
    };
}

const Preemptions = struct {
    var outcome: ?(steps.Error!void) = null;
    var buffer: [2]u8 = undefined;

    /// The hardware and the handler go on meanwhile.
    fn long(model: *Model) void {
        for (0..20_000) |_| model.tick();
    }

    fn uses_the_bus(model: *Model) void {
        const transaction: Transaction = .{ .address = device_address, .write = &.{"z"}, .read = &.{&buffer} };
        if (model.owned) {
            outcome = model.engine.run(transaction, 1_000);
            return;
        }
        // Its own bytes must not count as the foreground's.
        const saved = .{ model.written_count, model.read_count, model.addressed_count, model.stops };
        model.addressed_count = 0;
        model.read_count = 0;
        outcome = model.engine.run(transaction, 1_000);
        std.debug.assert(buffer[0] == answer(0) and buffer[1] == answer(1));
        model.written_count, model.read_count, model.addressed_count, model.stops = saved;
    }

    fn cancels(model: *Model) void {
        model.engine.cancel();
    }
};

test "a preemption longer than the time-out does no harm" {
    var at: usize = 0;
    while (true) : (at += 1) {
        var bench: Bench = .{};
        try bench.init();
        bench.model.preempt_at = at;
        bench.model.preemption = Preemptions.long;
        try transfer(&bench, .interrupt, mixed, 1_000);
        try bench.expect_idle();
        if (bench.model.preempt_at != null) break;
    }
    try testing.expect(at > 20);
}

test "an ISR between any two accesses gets Busy or a whole transaction" {
    for ([_]Mode{ .interrupt, .polled }) |mode| {
        var ran: usize = 0;
        var refused: usize = 0;
        var at: usize = 0;
        while (true) : (at += 1) {
            var bench: Bench = .{};
            try bench.init();
            const model = &bench.model;
            model.preempt_at = at;
            model.preemption = Preemptions.uses_the_bus;
            Preemptions.outcome = null;
            @memset(&fault_buffer, 0);
            try transfer(&bench, mode, mixed, 1_000);
            try testing.expectEqualStrings("abc", model.written[0..model.written_count]);
            for (fault_buffer, 0..) |byte, i| try testing.expectEqual(answer(i), byte);
            try bench.expect_idle();
            if (Preemptions.outcome) |outcome| if (outcome) |_| {
                ran += 1;
            } else |err| {
                try testing.expectEqual(error.Busy, err);
                refused += 1;
            };
            if (model.preempt_at != null) break;
        }
        try testing.expect(ran > 0 and refused > 20);
    }
}

test "cancel at any time frees the memory and the claim" {
    for ([_]bool{ false, true }) |from_isr| for (0..200) |ticks| {
        var bench: Bench = .{};
        try bench.init();
        const model = &bench.model;
        try bench.engine.start(mixed, 10_000);
        for (0..ticks) |_| model.tick();
        if (from_isr) {
            model.accesses = 0;
            model.preempt_at = ticks % 3;
            model.preemption = Preemptions.cancels;
            // The foreground was about to take the result.
            _ = bench.engine.poll();
            _ = bench.engine.poll();
        }
        bench.engine.cancel();
        try bench.expect_released();
        model.preempt_at = null;
        const actions = model.actions;
        for (0..100) |_| model.tick();
        try testing.expectEqual(actions, model.actions);
        try bench.expect_works();
    };
}

test "cancel gives up on a STOP that never ends" {
    var bench: Bench = .{};
    try bench.init();
    bench.model.stop_hangs = true;
    try bench.engine.start(.{ .address = device_address }, 100_000);
    while (bench.engine.phase == .writing) bench.model.tick();
    const start = bench.model.now;
    bench.engine.cancel();
    try testing.expect(bench.model.now - start < 1_100);
    try testing.expectEqual(steps.Phase.failed, bench.engine.phase);
    try bench.expect_released();
    bench.clear_fault();
    try bench.expect_works();
}

test "a result waits for its owner" {
    for ([_]bool{ false, true }) |fails| {
        var bench: Bench = .{};
        try bench.init();
        const model = &bench.model;
        if (fails) {
            model.fault_at = 0;
            model.fault = .{ .event = .{ .{ .@"error" = true }, .{ .bus_error = true } } };
        }
        try bench.engine.start(.{ .address = device_address }, 1_000);
        while (bench.engine.phase == .writing) model.tick();
        for (0..100) |_| model.tick();
        const phase = bench.engine.phase;
        try testing.expectEqual(if (fails) steps.Phase.failed else .stopping, phase);
        try testing.expectError(error.Busy, bench.engine.start(mixed, 1_000));
        try testing.expectError(error.Busy, bench.engine.run(mixed, 1_000));
        try testing.expectError(error.Busy, bench.engine.recover());
        try testing.expectEqual(phase, bench.engine.phase);
        try testing.expectEqual(1, model.holds);
        const result = bench.engine.poll().?;
        if (fails) try testing.expectError(error.BusError, result) else try result;
        try testing.expectEqual(null, bench.engine.poll());
        bench.clear_fault();
        try bench.expect_works();
    }
}

test "a busy bus is waited for, and forced free after the time-out" {
    var bench: Bench = .{};
    try bench.init();
    const model = &bench.model;
    model.status_register.bus_state = .busy;
    try testing.expectError(error.Busy, bench.engine.start(mixed, 1_000));
    try bench.expect_idle();
    const start = model.now;
    try testing.expectError(error.Timeout, bench.engine.run(mixed, 1_000));
    try testing.expect(model.now - start >= 1_000 and model.now - start < 1_100);
    try testing.expectEqual(0, model.actions);
    try bench.expect_works();
    try testing.expectEqual(2, model.configurations);

    model.status_register.bus_state = .busy;
    model.accesses = 0;
    model.preempt_at = 200;
    model.preemption = struct {
        fn ends(other: *Model) void {
            other.status_register.bus_state = .idle;
        }
    }.ends;
    try bench.expect_works();
    try testing.expectEqual(2, model.configurations);
}

test "a frame of another driver is waited for, and any other claim is Busy" {
    var bench: Bench = .{};
    try bench.init();
    const model = &bench.model;
    const Lender = struct {
        fn takes_the_block(other: *Model, how: @FieldType(Model, "other")) void {
            std.debug.assert(!other.owned);
            other.ours = false;
            other.clear();
            other.other = how;
        }
    };
    for ([_]bool{ false, true }) |blocking| {
        Lender.takes_the_block(model, .{ .frame = 100 });
        const configurations = model.configurations;
        if (blocking) try bench.expect_works() else {
            bench.forget_transfer();
            try bench.engine.start(mixed, 1_000);
            while (true) if (bench.engine.poll()) |result| break try result;
        }
        try testing.expectEqual(configurations + 1, model.configurations);
        // The devices saw nothing.
        try testing.expectEqual(0, model.pulses);
    }

    // A frame that never ends.
    Lender.takes_the_block(model, .{ .frame = 1_000_000 });
    var start = model.now;
    try testing.expectError(error.Busy, bench.engine.start(mixed, 5_000));
    try testing.expect(model.now - start < 1_100);
    try testing.expectError(error.Busy, bench.engine.recover());
    start = model.now;
    try testing.expectError(error.Timeout, bench.engine.run(mixed, 5_000));
    try testing.expect(model.now - start >= 5_000 and model.now - start < 7_100);

    Lender.takes_the_block(model, .holds);
    start = model.now;
    try testing.expectError(error.Busy, bench.engine.start(mixed, 5_000));
    try testing.expectError(error.Busy, bench.engine.run(mixed, 5_000));
    try testing.expectError(error.Busy, bench.engine.recover());
    try testing.expect(model.now - start < 50);
    try testing.expectEqual(steps.Phase.idle, bench.engine.phase);

    // Something happened on the bus meanwhile.
    model.other = .none;
    model.bits_left = 4;
    try bench.expect_works();
    try testing.expect(model.pulses > 0 and model.line_stops == 1);
}

test "nine pulses free a device that drives SDA, whatever it still sends" {
    for (0..10) |bits_left| for (0..@as(usize, 1) << @intCast(@min(bits_left, 8))) |bits| {
        var bench: Bench = .{};
        try bench.init();
        const model = &bench.model;
        model.bits_left = bits_left;
        // Bit nine is the acknowledge.
        model.bits = @intCast(bits);
        const was_low = !model.is_high(.sda);
        const start = model.now;
        try bench.engine.recover();
        try testing.expect(model.now - start < 400);
        try testing.expect(model.is_high(.sda) and model.is_high(.scl));
        try testing.expect(model.pulses <= 10);
        try testing.expect(model.pulses == 0 or was_low);
        try testing.expectEqual(@intFromBool(was_low), @intFromBool(model.line_stops > 0));
        // A device would take one for the begin of a transfer.
        try testing.expectEqual(0, model.line_starts);
        try bench.expect_works();
    };
}

test "a line that is never let go" {
    for ([_]steps.Line{ .sda, .scl }) |line| {
        var bench: Bench = .{};
        try bench.init();
        const model = &bench.model;
        model.line_of(line).held_low = true;
        for (0..2) |_| {
            const start = model.now;
            try testing.expectError(error.BusStuck, bench.engine.recover());
            try testing.expect(model.now - start < 1_300);
            try testing.expectEqual(if (line == .sda) @as(usize, 9) else 0, model.pulses);
            try testing.expectEqual(steps.Phase.failed, bench.engine.phase);
            try bench.expect_released();
            model.pulses = 0;
        }
        try testing.expectError(error.BusStuck, bench.engine.run(mixed, 1_000));
        try testing.expectError(error.BusStuck, bench.engine.start(mixed, 1_000));
        try testing.expect(!model.sda.driven_low and !model.scl.driven_low);
        model.line_of(line).held_low = false;
        try bench.expect_works();

        // Without a pull-up the line looks the same.
        model.line_of(line).external_pull_up = false;
        try testing.expectError(error.BusStuck, bench.engine.recover());
    }
}

test "a device that stretches the clock during the recovery" {
    var bench: Bench = .{};
    try bench.init();
    bench.model.scl_held_until = bench.model.now + 800;
    bench.model.bits_left = 3;
    try bench.engine.recover();
    try testing.expectEqual(1, bench.model.line_stops);
    try bench.expect_works();
}

test "init tests for pull-ups without driving a line" {
    const Line = enum { pulled_up, floating, held_low };
    const all = [_]Line{ .pulled_up, .floating, .held_low };
    for (all) |sda| for (all) |scl| {
        var bench: Bench = .{};
        bench.connect();
        const model = &bench.model;
        for ([_]Line{ sda, scl }, [_]steps.Line{ .sda, .scl }) |state, line| {
            model.line_of(line).external_pull_up = state != .floating;
            model.line_of(line).held_low = state == .held_low;
        }
        const result = bench.engine.init();
        if (sda == .pulled_up and scl == .pulled_up) {
            try result;
            try testing.expectEqual(0, model.pulses);
            try bench.expect_works();
            continue;
        }
        const missing = sda == .floating or (sda == .pulled_up and scl == .floating);
        if (missing) {
            try testing.expectError(error.NoPullUp, result);
            try testing.expectEqual(0, model.pulses);
        } else if (scl == .floating) {
            // The first pass finds SDA low and then the missing pull-up.
            try testing.expectError(error.NoPullUp, result);
        } else try testing.expectError(error.BusStuck, result);
        try testing.expectEqual(steps.Phase.off, bench.engine.phase);
        try testing.expect(!model.owned and !model.configured);
        try testing.expect(model.sda.pull == .none and model.scl.pull == .none);
        try testing.expect(!model.sda.driven_low and !model.scl.driven_low);
        // The next attempt starts from the beginning.
        model.sda = .{};
        model.scl = .{};
        try bench.engine.init();
        try bench.expect_works();
    };
}

test "init frees a device that a reset stopped in the middle of a read" {
    for (1..10) |bits_left| {
        var bench: Bench = .{};
        bench.connect();
        bench.model.bits_left = bits_left;
        try bench.engine.init();
        try testing.expectEqual(1, bench.model.line_stops);
        try bench.expect_works();
    }
}

test "init, deinit and init again" {
    var bench: Bench = .{};
    bench.connect();
    const model = &bench.model;
    bench.engine.deinit();
    model.other = .holds;
    try testing.expectError(error.Busy, bench.engine.init());
    model.other = .{ .frame = 100 };
    try bench.engine.init();
    try bench.expect_works();
    for (0..200) |ticks| {
        try bench.engine.start(mixed, 1_000);
        for (0..ticks) |_| model.tick();
        bench.engine.deinit();
        try testing.expectEqual(steps.Phase.off, bench.engine.phase);
        try testing.expect(!model.owned and !model.ours and !model.configured and !model.enabled);
        try testing.expectEqual(0, model.holds);
        try bench.engine.init();
        bench.forget_transfer();
    }
    try bench.expect_works();

    model.configure_fails = true;
    bench.engine.deinit();
    try testing.expectError(error.Timeout, bench.engine.init());
    try testing.expectEqual(steps.Phase.off, bench.engine.phase);
    model.configure_fails = false;
    try bench.engine.init();
    // Another driver has the block, so the pins and settings are not touched.
    model.ours = false;
    model.other = .holds;
    const leaves = model.leaves;
    bench.engine.deinit();
    try testing.expectEqual(leaves, model.leaves);
}

test "a block that does not leave its reset" {
    var bench: Bench = .{};
    try bench.init();
    const model = &bench.model;
    model.reset_fails = true;
    try testing.expectError(error.Timeout, bench.engine.recover());
    try testing.expectError(error.Timeout, bench.engine.run(mixed, 1_000));
    try testing.expectError(error.Timeout, bench.engine.start(mixed, 1_000));
    try bench.expect_released();
    model.reset_fails = false;
    try bench.expect_works();
}

test "default time-outs" {
    // A probe: the address, the START and the STOP, with 60 us for twice nine bits at 300 kHz.
    try testing.expectEqual(50_000 + 3 * 60, steps.default_timeout_us(.{ .address = 1 }, 300_000));
    var buffer: [10]u8 = undefined;
    try testing.expectEqual(
        50_000 + 18 * 60,
        steps.default_timeout_us(.{ .address = 1, .write = &.{ "ab", "cde" }, .read = &.{&buffer} }, 300_000),
    );
}
