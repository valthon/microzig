const std = @import("std");
const drivers = @import("drivers");
const transaction = @import("i2c_transaction.zig");
const timing = @import("i2c_timing.zig");

const expect = std.testing.expect;
const expect_equal = std.testing.expectEqual;
const expect_error = std.testing.expectError;
const Host = transaction.Host(drivers, Script);
const address: drivers.base.I2C_Device.Address = @fromBackingInt(0x50);

const Bit = enum(u1) { zero, one };
const Flags = packed struct(u32) {
    START: Bit = .zero,
    RSTART: Bit = .zero,
    TXC: Bit = .zero,
    TXBL: Bit = .zero,
    RXDATAV: Bit = .zero,
    ACK: Bit = .zero,
    NACK: Bit = .zero,
    MSTOP: Bit = .zero,
    ARBLOST: Bit = .zero,
    BUSERR: Bit = .zero,
    BUSHOLD: Bit = .zero,
    TXOF: Bit = .zero,
    RXUF: Bit = .zero,
    SSTOP: Bit = .zero,
    RXFULL: Bit = .zero,
    CLERR: Bit = .zero,
    padding: u16 = 0,
};
const State = packed struct(u8) {
    BUSY: Bit = .zero,
    MASTER: Bit = .zero,
    TRANSMITTER: Bit = .zero,
    NACKED: Bit = .zero,
    BUSHOLD: Bit = .zero,
    STATE: enum(u3) { IDLE, WAIT, START, ADDR, ADDRACK, DATA, DATAACK, _ } = .IDLE,
};
const Status = struct {
    PSTART: Bit = .zero,
    PSTOP: Bit = .zero,
    PACK: Bit = .zero,
    PNACK: Bit = .zero,
    PCONT: Bit = .zero,
    PABORT: Bit = .zero,
    TXBL: Bit = .one,
    TXBUFCNT: enum(u2) { empty, one } = .empty,
    RXDATAV: Bit = .zero,
    RXFULL: Bit = .zero,
};

const leader: State = .{ .BUSY = .one, .MASTER = .one, .TRANSMITTER = .one, .STATE = .DATA };
const other: State = .{ .BUSY = .one };
const waiting: State = .{ .BUSY = .one, .STATE = .WAIT };
const staged: Status = .{ .PSTART = .one, .TXBL = .zero, .TXBUFCNT = .one };
const ready: Status = .{ .RXDATAV = .one };
const final_ready: Status = .{ .RXDATAV = .one, .PNACK = .one };
const Action = enum { setup, enable, abort, purge, route_on, cancel, tx, start, stop, nack_stop, ack, nack, pop, reset, disable, route_off, shutdown };
const Effect = struct {
    state: ?State = null,
    status: ?Status = null,
    flags: Flags = .{},
};
const Step = struct {
    action: Action,
    byte: u8 = 0,
    effect: Effect = .{},
    delayed: ?Effect = null,
    delay: u32 = 1,
    nack_settled: bool = false,
    nack_pending: bool = false,
};
const cleanup = [_]Step{step(.purge)};
const settled_stop: Step = .{ .action = .stop, .effect = .{ .state = .{}, .flags = .{ .MSTOP = .one } }, .nack_settled = true };
const completed_stop: Step = .{ .action = .stop, .effect = .{ .state = .{}, .flags = .{ .MSTOP = .one } } };

fn step(action: Action) Step {
    return .{ .action = action };
}

fn tx(byte: u8) Step {
    return .{ .action = .tx, .byte = byte };
}

fn reply(byte: u8, flags: Flags) Step {
    return .{ .action = .tx, .byte = byte, .effect = .{ .flags = flags } };
}

fn pop(byte: u8) Step {
    return .{ .action = .pop, .byte = byte, .effect = .{ .status = .{} } };
}

fn final_pop(byte: u8) Step {
    return .{
        .action = .pop,
        .byte = byte,
        .nack_pending = true,
        .effect = .{ .status = .{ .PNACK = .one } },
        .delayed = .{ .status = .{} },
        .delay = 2,
    };
}

fn command_bit(fields: anytype, comptime name: []const u8) bool {
    return @hasField(@TypeOf(fields), name) and @field(fields, name) == 1;
}

fn initial(flags: Flags, status: Status) Step {
    return .{ .action = .start, .effect = .{ .state = leader, .status = status, .flags = flags } };
}

const Access = enum { clock, status, state, flags, command, clear, rx, route, reset };
const Event = enum { stop, arbitration, bus_error, byte, quiet };
const Interleave = struct {
    event: Event,
    at: usize,
    abort_stalls: bool,
    accesses: usize = 0,
    active: bool = false,
    previous: ?Access = null,
    sampled_arbitration: bool = false,
    sampled_stop_release: bool = false,
    sampled_bus_error: bool = false,
    quiet_at: ?usize = null,
    bad_command: bool = false,
    routed_when_quiet: bool = false,
};

const Script = struct {
    pub const Deadline = struct { start: u32, budget: u32 };
    pub const cpu_mhz = 1;

    script: []const Step = &.{},
    offset: usize = 0,
    now: u32 = 0,
    scheduled: ?struct { at: u32, effect: Effect } = null,
    flags: Flags = .{},
    state: State = .{},
    status: Status = .{},
    released: bool = true,
    /// Calls to `lines_released` between two that see a low line.
    low_every: u32 = 0,
    low_after_us: u32 = 0,
    line_samples: u32 = 0,
    /// Time at which one long interrupt starts.
    jump_at: ?u32 = null,
    /// Count of STATUS reads until one long interrupt comes with a read.
    jump_in_sample: usize = 0,
    tick: u32 = 1,
    routes: bool = false,
    clock_on: bool = true,
    counter_runs: bool = true,
    release_at_cancel: enum { none, before, after } = .none,
    starts_after_cancel: usize = 0,

    interleave: ?Interleave = null,

    fn access(self: *Script, kind: Access) void {
        if (self.interleave) |*trace| {
            if (!trace.active) return;
            defer trace.previous = kind;
            const index = trace.accesses;
            trace.accesses += 1;
            if (index == trace.at) switch (trace.event) {
                .stop => {
                    self.state = .{};
                    self.status.PSTOP = .zero;
                    self.flags.MSTOP = .one;
                },
                .arbitration => {
                    self.state = other;
                    self.status.PSTOP = .zero;
                    self.flags.ARBLOST = .one;
                },
                .bus_error => {
                    self.state = .{};
                    self.status.PSTOP = .zero;
                    self.flags.BUSERR = .one;
                },
                // A command finishes without raising a flag.
                .quiet => {
                    self.state = .{};
                    self.status = .{};
                    trace.quiet_at = index;
                },
                .byte => {
                    if (self.status.RXDATAV == .one) self.status.RXFULL = .one;
                    self.status.RXDATAV = .one;
                    self.flags.RXDATAV = .one;
                    if (self.state.MASTER == .one) self.state = @bitCast(@as(u8, 0xb3));
                },
            };
            if (kind == .flags) {
                if (trace.previous != .state) trace.bad_command = true;
                trace.sampled_arbitration = trace.sampled_arbitration or self.flags.ARBLOST == .one;
                trace.sampled_bus_error = self.flags.BUSERR == .one;
                trace.sampled_stop_release = self.flags.MSTOP == .one and self.state.MASTER == .zero;
            }
            // STATUS, STATE and IF make one sample, so a full sample follows
            // any change that is at least two samples old.
            const seen_quiet = if (trace.quiet_at) |at| index >= at + 6 else true;
            if (kind == .route and seen_quiet and self.state.MASTER == .zero and self.state.BUSHOLD == .zero and
                std.meta.eql(self.status, Status{})) trace.routed_when_quiet = true;
        }
    }

    fn recovery_command(self: *Script, fields: anytype) void {
        const previous = self.interleave.?.previous;
        self.access(.command);
        if (command_bit(fields, "STOP") or command_bit(fields, "ABORT")) {
            const trace = &self.interleave.?;
            if (previous != .flags or trace.sampled_arbitration or trace.sampled_stop_release or trace.sampled_bus_error)
                trace.bad_command = true;
            // STOP can become pending even when the event beat the CMD write.
            if (command_bit(fields, "STOP")) self.status.PSTOP = .one;
            if (command_bit(fields, "ABORT")) {
                if (trace.abort_stalls) {
                    self.status.PABORT = .one;
                } else {
                    self.state = .{};
                    self.status.PSTOP = .zero;
                }
            }
        }
        if (command_bit(fields, "CLEARPC")) {
            self.status.PSTART = .zero;
            self.status.PSTOP = .zero;
            self.status.PNACK = .zero;
        }
        if (command_bit(fields, "CLEARTX")) {
            self.status.TXBL = .one;
            self.status.TXBUFCNT = .empty;
        }
    }

    fn apply(self: *Script, effect: Effect) void {
        if (effect.state) |state| self.state = state;
        if (effect.status) |status| self.status = status;
        inline for (@typeInfo(Flags).@"struct".field_names) |name| {
            if (comptime !std.mem.eql(u8, name, "padding")) {
                if (@field(effect.flags, name) == .one) @field(self.flags, name) = .one;
            }
        }
    }

    fn consume(self: *Script, action: Action) Step {
        if (!self.clock_on and action != .setup) @panic("I2C access with gate closed");
        if (self.offset == self.script.len) {
            std.debug.print("Unexpected {t} after end of trace\n", .{action});
            @panic("I2C trace");
        }
        const expected = self.script[self.offset];
        self.offset += 1;
        expect_equal(expected.action, action) catch @panic("I2C trace");
        if (expected.nack_pending) expect_equal(Bit.one, self.status.PNACK) catch
            @panic("Final RX pop without pending NACK");
        self.apply(expected.effect);
        if (expected.delayed) |effect| self.scheduled = .{ .at = self.now + expected.delay, .effect = effect };
        return expected;
    }

    fn done(self: *Script) !void {
        try expect_equal(self.script.len, self.offset);
    }

    pub fn read(self: *Script, comptime name: []const u8) switch (name[0]) {
        'I' => Flags,
        'S' => if (std.mem.eql(u8, name, "STATE")) State else Status,
        'R' => struct { RXDATA: enum(u8) { _ } },
        else => @compileError("Unexpected read"),
    } {
        if (comptime std.mem.eql(u8, name, "IF")) {
            self.access(.flags);
            var flags = self.flags;
            flags.TXBL = self.status.TXBL;
            return flags;
        }
        if (comptime std.mem.eql(u8, name, "STATE")) {
            self.access(.state);
            return self.state;
        }
        if (comptime std.mem.eql(u8, name, "STATUS")) {
            self.access(.status);
            if (self.jump_in_sample != 0) {
                self.jump_in_sample -= 1;
                if (self.jump_in_sample == 0) self.now += transaction.abandoned_bus_us;
            }
            return self.status;
        }
        self.access(.rx);
        if (self.interleave != null and self.interleave.?.active) {
            self.status.RXDATAV = self.status.RXFULL;
            self.status.RXFULL = .zero;
            return .{ .RXDATA = @fromBackingInt(0x77) };
        }
        expect_equal(Bit.one, self.status.RXDATAV) catch @panic("Pop from empty RX FIFO");
        return .{ .RXDATA = @fromBackingInt(self.consume(.pop).byte) };
    }

    pub fn write(self: *Script, comptime name: []const u8, fields: anytype) void {
        if (comptime std.mem.eql(u8, name, "CMD")) {
            if (self.interleave != null and self.interleave.?.active) {
                self.recovery_command(fields);
                return;
            }
        }
        if (comptime std.mem.eql(u8, name, "TXDATA")) {
            expect_equal(Bit.zero, self.flags.ACK) catch @panic("Stale ACK at TXDATA");
            expect_equal(Bit.zero, self.flags.NACK) catch @panic("Stale NACK at TXDATA");
            expect_equal(self.consume(.tx).byte, @as(u8, fields.TXDATA)) catch @panic("TX byte");
        } else if (comptime std.mem.eql(u8, name, "EN")) {
            _ = self.consume(if (fields.EN == 1) .enable else .disable);
        } else if (command_bit(fields, "START")) {
            expect_equal(Bit.zero, self.flags.ARBLOST) catch @panic("Stale ARBLOST at START");
            expect_equal(Bit.zero, self.flags.BUSERR) catch @panic("Stale BUSERR at START");
            _ = self.consume(.start);
        } else if (command_bit(fields, "STOP")) {
            expect_equal(Bit.zero, self.flags.MSTOP) catch @panic("Stale MSTOP at STOP");
            if (self.offset < self.script.len and self.script[self.offset].nack_settled)
                expect_equal(Bit.zero, self.status.PNACK) catch @panic("STOP before final NACK");
            expect_equal(Bit.zero, self.flags.RXDATAV) catch @panic("RX flag cleared after STOP");
            expect_equal(Bit.zero, self.flags.ARBLOST) catch @panic("STOP after ARBLOST");
            expect_equal(Bit.one, self.state.MASTER) catch @panic("STOP without ownership");
            _ = self.consume(if (command_bit(fields, "NACK")) .nack_stop else .stop);
        } else if (command_bit(fields, "ACK")) {
            expect_equal(Bit.zero, self.flags.RXDATAV) catch @panic("RX flag cleared after ACK");
            _ = self.consume(.ack);
        } else if (command_bit(fields, "NACK")) {
            expect_equal(Bit.zero, self.flags.RXDATAV) catch @panic("RX flag cleared after NACK");
            _ = self.consume(.nack);
        } else if (command_bit(fields, "ABORT")) {
            _ = self.consume(.abort);
        } else if (command_bit(fields, "CLEARPC")) {
            if (command_bit(fields, "CLEARTX")) {
                _ = self.consume(.purge);
            } else {
                if (self.release_at_cancel == .before) self.other_stop();
                _ = self.consume(.cancel);
                self.status.PSTART = .zero;
                if (self.release_at_cancel == .after) self.other_stop();
                self.release_at_cancel = .none;
            }
        } else if (command_bit(fields, "CLEARTX")) @panic("CLEARTX without CLEARPC");
    }

    fn other_stop(self: *Script) void {
        self.flags.SSTOP = .one;
        if (self.status.PSTART == .one) {
            self.starts_after_cancel += @intFromBool(self.release_at_cancel == .after);
            self.status.PSTART = .zero;
            self.state = leader;
            self.flags.START = .one;
        } else {
            self.state = .{};
        }
    }

    pub fn clear(self: *Script, comptime names: []const []const u8) void {
        inline for (names) |name| @field(self.flags, name) = .zero;
    }

    pub fn clear_mask(self: *Script, mask: u32) void {
        self.access(.clear);
        self.flags = @bitCast(@as(u32, @bitCast(self.flags)) & ~mask);
    }

    pub fn lines_released(self: *Script) bool {
        self.line_samples += 1;
        if (self.low_every != 0 and self.now >= self.low_after_us and self.line_samples % self.low_every == 0) return false;
        return self.released;
    }

    pub fn route(self: *Script, enabled: bool) void {
        self.access(.route);
        if (self.interleave == null or !self.interleave.?.active)
            _ = self.consume(if (enabled) .route_on else .route_off);
        self.routes = enabled;
    }

    pub fn core_reset(self: *Script) void {
        expect(!self.routes) catch @panic("CORERST with routes enabled");
        self.access(.reset);
        if (self.interleave != null and self.interleave.?.active) {
            self.state = .{};
            self.status.PABORT = .zero;
        } else _ = self.consume(.reset);
    }

    pub fn reset_mcu(_: *Script) noreturn {
        @panic("Unexpected MCU reset");
    }

    pub fn deadline(self: *Script, us: u32) Deadline {
        if (self.interleave) |*trace| trace.active = true;
        self.access(.clock);
        return .{ .start = self.now, .budget = us };
    }

    pub fn cycles(self: *Script) u32 {
        return self.now;
    }

    pub fn expired(self: *Script, boundary: Deadline) bool {
        self.access(.clock);
        const past = self.now -% boundary.start >= boundary.budget;
        if (self.counter_runs) self.now +%= self.tick;
        if (self.jump_at) |at| if (self.now >= at) {
            self.jump_at = null;
            self.now += 2 * transaction.abandoned_bus_us;
        };
        if (self.scheduled) |event| if (self.now == event.at) {
            self.scheduled = null;
            self.apply(event.effect);
        };
        return past;
    }

    pub fn disabled(_: *Script, _: Deadline) bool {
        return true;
    }

    pub fn shutdown(self: *Script) void {
        _ = self.consume(.shutdown);
        self.clock_on = false;
    }

    pub fn choose_timing(config: timing.Config) error{InvalidTiming}!timing.Timing {
        return timing.choose(39_000_000, 38_998_440, 39_001_560, config);
    }

    pub fn setup(self: *Script, _: timing.Timing) void {
        self.clock_on = true;
        _ = self.consume(.setup);
    }
};

fn scripted(sequence: []const Step) Host {
    return .{ .backend = .{ .script = sequence, .routes = true }, .state = .open };
}

const limit: Script.Deadline = .{ .start = 0, .budget = 100 };

test "I2C setup always aborts, then enables routes and tears down" {
    var host: Host = .{ .backend = .{ .script = &.{
        step(.setup),    step(.enable),
        .{
            .action = .abort,
            .effect = .{ .status = .{ .PABORT = .one } },
            .delayed = .{ .status = .{} },
        },
        step(.purge),    step(.route_on),
        step(.disable),  step(.route_off),
        step(.shutdown),
    } } };
    _ = try host.init(.{ .rise_ns = 1000, .fall_ns = 300 });
    try expect(host.backend.routes);
    try host.deinit();
    try expect(!host.backend.clock_on);
    try host.backend.done();
}

test "I2C one-byte read arms NACK before START and verifies the reply and STOP" {
    var host = scripted(&([_]Step{
        step(.nack),    tx(0xa1),     initial(.{ .ACK = .one, .RXDATAV = .one }, final_ready),
        final_pop('x'), settled_stop,
    } ++ cleanup));
    var byte: [1]u8 = undefined;
    try expect_equal(1, try host.readv(address, &.{ &.{}, &byte, &.{} }, limit));
    try std.testing.expectEqualStrings("x", &byte);
    try expect(host.observation.stop_observed and host.local_quiet());
    try host.backend.done();
}

test "I2C two-byte read ACKs the penultimate byte and prearms the final NACK" {
    var host = scripted(&([_]Step{
        tx(0xa1),                                                                                  initial(.{ .ACK = .one, .RXDATAV = .one }, ready),
        pop('a'),                                                                                  step(.ack),
        .{ .action = .nack, .effect = .{ .status = final_ready, .flags = .{ .RXDATAV = .one } } }, final_pop('b'),
        settled_stop,
    } ++ cleanup));
    var data: [2]u8 = undefined;
    try expect_equal(2, try host.readv(address, &.{&data}, limit));
    try std.testing.expectEqualStrings("ab", &data);
    try host.backend.done();
}

test "I2C repeated START and vectors share one address in each direction" {
    var host = scripted(&([_]Step{
        tx(0xa0),                                                                                  initial(.{ .ACK = .one }, .{}),
        reply(0x12, .{ .ACK = .one }),                                                             reply(0x34, .{ .ACK = .one }),
        step(.start),                                                                              .{ .action = .tx, .byte = 0xa1, .effect = .{ .status = ready, .flags = .{ .ACK = .one } } },
        // RXDATAV is a live STATUS bit, regardless of the corresponding IF latch.
        .{ .action = .pop, .byte = 'a', .effect = .{ .status = .{} } },                            .{ .action = .ack, .effect = .{ .status = ready, .flags = .{ .RXDATAV = .one } } },
        pop('b'),                                                                                  step(.ack),
        .{ .action = .nack, .effect = .{ .status = final_ready, .flags = .{ .RXDATAV = .one } } }, final_pop('c'),
        settled_stop,
    } ++ cleanup));
    var head: [1]u8 = undefined;
    var tail: [2]u8 = undefined;
    try host.writev_then_readv(address, &.{ "", "\x12", "", "\x34" }, &.{ &head, &.{}, &tail }, limit);
    try std.testing.expectEqualStrings("a", &head);
    try std.testing.expectEqualStrings("bc", &tail);
    try host.backend.done();
}

test "I2C repeated START for a single-byte read prearms NACK" {
    var host = scripted(&([_]Step{
        tx(0xa0),      initial(.{ .ACK = .one }, .{}), reply(3, .{ .ACK = .one }),
        step(.nack),   step(.start),                   .{ .action = .tx, .byte = 0xa1, .effect = .{ .status = final_ready, .flags = .{ .ACK = .one } } },
        final_pop(17), settled_stop,
    } ++ cleanup));
    var result: [1]u8 = undefined;
    try host.writev_then_readv(address, &.{"\x03"}, &.{&result}, limit);
    try expect_equal(17, result[0]);
    try host.backend.done();
}

test "I2C validates reserved addresses even when empty and reduces empty directions" {
    var host = scripted(&([_]Step{
        tx(0xa0), initial(.{ .ACK = .one }, .{}), completed_stop,
    } ++ cleanup ++ [_]Step{
        tx(0), initial(.{ .ACK = .one }, .{}), reply(0xff, .{ .ACK = .one }), completed_stop,
    } ++ cleanup ++ [_]Step{
        tx(0xa0), initial(.{ .ACK = .one }, .{}), reply(0x11, .{ .ACK = .one }), completed_stop,
    } ++ cleanup ++ [_]Step{
        step(.nack), tx(0xa1), initial(.{ .ACK = .one }, final_ready), final_pop('b'), settled_stop,
    } ++ cleanup));

    var result: [1]u8 = undefined;
    for ([_]u7{ 0, 1, 2, 3, 4, 7, 0x78, 0x7b, 0x7c, 0x7f }) |number| {
        const reserved: drivers.base.I2C_Device.Address = @fromBackingInt(number);
        try expect_error(error.TargetAddressReserved, host.writev(reserved, &.{""}, limit));
        try expect_error(error.TargetAddressReserved, host.readv(reserved, &.{}, limit));
        try expect_error(error.TargetAddressReserved, host.writev_then_readv(reserved, &.{}, &.{}, limit));
    }
    const general = drivers.base.I2C_Device.Address.general_call;
    try expect_error(error.TargetAddressReserved, host.writev_then_readv(general, &.{"x"}, &.{}, limit));
    try expect_error(error.TargetAddressReserved, host.writev_then_readv(general, &.{}, &.{&result}, limit));
    try expect_error(error.TargetAddressReserved, host.readv(general, &.{&result}, limit));
    try expect_equal(0, try host.readv(address, &.{&.{}}, limit));
    try host.writev_then_readv(address, &.{""}, &.{&.{}}, limit);

    try host.writev(address, &.{""}, limit);
    try host.writev(general, &.{"\xff"}, limit);
    try host.writev_then_readv(address, &.{"\x11"}, &.{&.{}}, limit);
    try host.writev_then_readv(address, &.{""}, &.{&result}, limit);
    try expect_equal('b', result[0]);
    try host.backend.done();
}

test "I2C distinguishes address NACK and data NACK and preserves NACK over cleanup failure" {
    var host = scripted(&([_]Step{
        tx(0xa0), initial(.{ .NACK = .one }, .{}), completed_stop,
    } ++ cleanup ++ [_]Step{
        tx(0xa0),         initial(.{ .ACK = .one }, .{}),                     reply('x', .{ .NACK = .one }),
        step(.stop),      step(.abort),                                       step(.purge),
        step(.route_off), .{ .action = .reset, .effect = .{ .state = .{} } }, step(.purge),
    }));
    try expect_error(error.DeviceNotPresent, host.writev(address, &.{}, limit));
    try expect(host.observation.stop_observed);
    try expect_error(error.NoAcknowledge, host.writev(address, &.{"x"}, host.backend.deadline(100)));
    try expect(!host.backend.routes);
    try expect_error(error.NeedsReinitialization, host.writev(address, &.{}, host.backend.deadline(100)));
    try host.backend.done();
}

test "I2C checks bus error before ACK and arbitration wins even during recovery" {
    var host = scripted(&([_]Step{
        tx(0xa0),                                                                             initial(.{ .ACK = .one, .BUSERR = .one }, .{}),
        .{ .action = .cancel, .effect = .{ .state = other, .flags = .{ .ARBLOST = .one } } }, step(.purge),
    }));
    host.backend.flags = .{ .ARBLOST = .one, .BUSERR = .one, .ACK = .one, .NACK = .one, .MSTOP = .one };
    try expect_error(error.UnknownAbort, host.writev(address, &.{"unsent"}, limit));
    try expect(host.local_quiet());
    try expect_equal(Flags{}, host.backend.flags);
    try host.backend.done();
}

test "I2C ARBLOST skips STOP and drains RX despite BUSY and low pins" {
    var host = scripted(&.{
        tx(0xa1),
        .{ .action = .start, .effect = .{ .state = other, .status = ready, .flags = .{ .ARBLOST = .one, .ACK = .one } } },
        step(.cancel),
        step(.purge),
        pop(0x77),
    });
    var data: [2]u8 = .{ 0x11, 0x22 };
    try expect_error(error.UnknownAbort, host.readv(address, &.{&data}, limit));
    try std.testing.expectEqualSlices(u8, &.{ 0x11, 0x22 }, &data);
    host.backend.released = false;
    try expect(host.local_quiet());
    try host.backend.done();
}

test "I2C gives RX faults priority over live data and STOP faults priority over MSTOP" {
    var rx = scripted(&([_]Step{
        step(.nack),                                                                                                                                                                       tx(0xa1),
        .{ .action = .start, .effect = .{ .state = leader, .flags = .{ .ACK = .one } }, .delayed = .{ .state = other, .status = ready, .flags = .{ .ARBLOST = .one, .RXDATAV = .one } } }, step(.cancel),
        step(.purge),                                                                                                                                                                      pop(0x66),
    }));
    var byte: [1]u8 = .{0x55};
    try expect_error(error.UnknownAbort, rx.readv(address, &.{&byte}, limit));
    try expect_equal(0x55, byte[0]);
    try rx.backend.done();

    var stop = scripted(&([_]Step{
        tx(0xa0),                                                                                       initial(.{ .ACK = .one }, .{}),
        .{ .action = .stop, .effect = .{ .state = .{}, .flags = .{ .BUSERR = .one, .MSTOP = .one } } }, step(.purge),
    }));
    try expect_error(error.UnknownAbort, stop.writev(address, &.{}, limit));
    try expect(!stop.observation.stop_observed);
    try stop.backend.done();
}

test "I2C stages an address but issues no START if the deadline expires" {
    var host = scripted(&([_]Step{ tx(0xa0), step(.cancel) } ++ cleanup));
    try expect_error(error.Timeout, host.writev(address, &.{}, .{ .start = 0, .budget = 2 }));
    try expect(!host.observation.start_commanded);
    try expect(host.local_quiet());
    try host.backend.done();
}

test "I2C issues no START if the deadline expires during the last sample" {
    var host = scripted(&([_]Step{ tx(0xa0), step(.cancel) } ++ cleanup));
    // The samples before it: setup, admission and the address byte.
    host.backend.jump_in_sample = 4;
    try expect_error(error.Timeout, host.writev(address, &.{}, limit));
    try expect(!host.observation.start_commanded);
    try expect(host.local_quiet());
    try host.backend.done();
}

test "I2C stretch timeout stays bounded with a stopped cycle counter" {
    var host = scripted(&([_]Step{
        tx(0xa0), initial(.{}, .{}), step(.cancel), completed_stop,
    } ++ [_]Step{step(.purge)}));
    host.backend.counter_runs = false;
    try expect_error(error.Timeout, host.writev(address, &.{}, .{ .start = 0, .budget = 8 }));
    try expect(host.local_quiet());
    try host.backend.done();
}

test "I2C STOP waits for a fresh MSTOP and loss of ownership, checking completion before expiry" {
    // Replace the old MSTOP only after the new STOP is armed, and relinquish
    // MASTER at the deadline. Seeing either condition alone is insufficient.
    for ([_]bool{ false, true }) |flag_first| {
        const first: Effect = if (flag_first) .{ .flags = .{ .MSTOP = .one } } else .{ .state = .{} };
        const final: Effect = if (flag_first) .{ .state = .{} } else .{ .flags = .{ .MSTOP = .one } };
        var host = scripted(&([_]Step{
            tx(0xa0),                                                            initial(.{ .ACK = .one, .MSTOP = .one }, .{}),
            .{ .action = .stop, .effect = first, .delayed = final, .delay = 2 },
        } ++ cleanup));
        try host.writev(address, &.{}, .{ .start = 0, .budget = 6 });
        try expect(host.observation.stop_observed);
        try host.backend.done();
    }
}

test "I2C late STOP preserves routes for success and both NACK paths" {
    for ([_]enum { normal, address_nack, data_nack }{ .normal, .address_nack, .data_nack }) |phase| {
        const response: Flags = if (phase == .address_nack) .{ .NACK = .one } else .{ .ACK = .one };
        for ([_]bool{ false, true }) |flag_first| {
            const first: Effect = if (flag_first) .{ .flags = .{ .MSTOP = .one } } else .{ .state = .{} };
            const final: Effect = if (flag_first) .{ .state = .{} } else .{ .flags = .{ .MSTOP = .one } };
            var sequence = [_]Step{
                tx(0xa0),                                                            initial(response, .{}), reply('x', .{ .NACK = .one }),
                .{ .action = .stop, .effect = first, .delayed = final, .delay = 9 }, step(.purge),
            };
            const len: usize = if (phase == .data_nack) sequence.len else len: {
                sequence[2] = sequence[3];
                sequence[3] = sequence[4];
                break :len sequence.len - 1;
            };
            var host = scripted(sequence[0..len]);
            const data: []const []const u8 = if (phase == .data_nack) &.{"x"} else &.{};
            const expected: transaction.Error = switch (phase) {
                .normal => error.Timeout,
                .address_nack => error.DeviceNotPresent,
                .data_nack => error.NoAcknowledge,
            };
            try expect_error(expected, host.writev(address, data, .{ .start = 0, .budget = 6 }));
            try expect(host.backend.routes and host.local_quiet());
            try host.backend.done();
        }
    }
}

test "I2C recovery selects STOP commands across leader-receiver states" {
    const cases = [_]struct { state: u8, command: Action }{
        .{ .state = 0x63, .command = .stop }, // START transmitted
        .{ .state = 0x67, .command = .stop }, // repeated START transmitted
        .{ .state = 0x83, .command = .stop }, // address reply shifting
        .{ .state = 0xa3, .command = .stop }, // read address ACK
        .{ .state = 0x9b, .command = .stop }, // read address NACK
        .{ .state = 0xb3, .command = .nack_stop }, // data held for reply
        .{ .state = 0xc3, .command = .stop }, // data reply shifting
    };
    for (cases) |case| {
        const state: State = @bitCast(case.state);
        const held = case.command == .nack_stop;
        for ([_]bool{ false, true }) |combined| {
            var sequence: [9]Step = undefined;
            const prefix: []const Step = if (combined) &.{
                tx(0xa0),     initial(.{ .ACK = .one }, .{}), reply(3, .{ .ACK = .one }),
                step(.start), tx(0xa1),
            } else &.{ tx(0xa1), step(.start) };
            @memcpy(sequence[0..prefix.len], prefix);
            sequence[prefix.len - 1].effect = .{
                .state = state,
                .status = if (held) ready else .{},
                .flags = .{ .ACK = .one },
            };
            var count = prefix.len;
            if (held) {
                sequence[count] = pop('x');
                count += 1;
            }
            sequence[count..][0..3].* = .{
                step(.cancel),
                .{ .action = case.command, .effect = completed_stop.effect },
                step(.purge),
            };
            var host = scripted(sequence[0 .. count + 3]);
            var data: [2]u8 = .{ 0, 0 };
            const read_limit: Script.Deadline = .{ .start = 0, .budget = if (combined) 5 else 3 };
            if (combined) {
                try expect_error(error.Timeout, host.writev_then_readv(address, &.{"\x03"}, &.{&data}, read_limit));
            } else {
                try expect_error(error.Timeout, host.readv(address, &.{&data}, read_limit));
            }
            if (held) try expect_equal('x', data[0]);
            try expect(host.observation.stop_observed and host.backend.routes and host.local_quiet());
            try host.backend.done();
        }
    }
}

test "I2C recovery adds NACK when a byte arrives after STOP was queued" {
    const receiving: State = @bitCast(@as(u8, 0xa3));
    const unanswered: State = @bitCast(@as(u8, 0xb3));
    var host = scripted(&.{
        tx(0xa1),
        .{ .action = .start, .effect = .{ .state = receiving, .flags = .{ .ACK = .one } } },
        step(.cancel),
        .{ .action = .stop, .delayed = .{ .state = unanswered, .status = ready } },
        .{ .action = .nack_stop, .effect = completed_stop.effect },
        step(.purge),
        pop('x'),
    });
    var data: [2]u8 = undefined;
    try expect_error(error.Timeout, host.readv(address, &.{&data}, .{ .start = 0, .budget = 4 }));
    try expect(host.observation.stop_observed and host.backend.routes and host.local_quiet());
    try host.backend.done();
}

test "I2C STOP finishing at the recovery boundary keeps the routes" {
    for ([_]bool{ false, true }) |at_abort| {
        var sequence = [_]Step{
            tx(0xa0),             initial(.{ .ACK = .one }, .{}),
            .{ .action = .stop }, .{ .action = .abort, .delayed = completed_stop.effect, .delay = 2 },
            step(.purge),
        };
        if (!at_abort) {
            sequence[2].delayed = completed_stop.effect;
            sequence[2].delay = 1003;
            sequence[3] = sequence[4];
        }
        var host = scripted(sequence[0..if (at_abort) 5 else 4]);
        try expect_error(error.Timeout, host.writev(address, &.{}, .{ .start = 0, .budget = 6 }));
        try expect(host.observation.stop_observed and host.backend.routes and host.local_quiet());
        try host.backend.done();
    }
}

test "I2C queued START completes after the other leader STOP" {
    var host = scripted(&([_]Step{
        tx(0xa0),
        .{ .action = .start, .effect = .{ .state = waiting, .status = staged }, .delayed = .{ .state = leader, .status = .{}, .flags = .{ .ACK = .one, .SSTOP = .one } }, .delay = 3 },
        completed_stop,
    } ++ cleanup));
    try host.writev(address, &.{}, limit);
    try expect(host.observation.stop_observed);
    try host.backend.done();
}

test "I2C cancels pending START across competing STOP before or after CLEARPC" {
    inline for (.{ true, false }) |release_before_cancel| {
        const after_cancel = if (release_before_cancel) [_]Step{completed_stop} else [_]Step{};
        var host = scripted(&([_]Step{
            tx(0xa0),      .{ .action = .start, .effect = .{ .state = waiting, .status = staged } },
            step(.cancel),
        } ++ after_cancel ++ [_]Step{.{ .action = .purge, .effect = .{ .status = .{} } }}));
        host.backend.release_at_cancel = if (release_before_cancel) .before else .after;
        try expect_error(error.Timeout, host.writev(address, &.{}, .{ .start = 0, .budget = 12 }));
        try expect(host.local_quiet());
        try expect_equal(release_before_cancel, host.observation.start_observed);
        try expect_equal(release_before_cancel, host.observation.stop_observed);
        try expect_equal(0, host.backend.starts_after_cancel);
        try expect_equal(Bit.zero, host.backend.status.PSTART);
        try host.backend.done();
    }
}

test "I2C failed admission cleans local staging without a START" {
    var host = scripted(&.{ step(.cancel), .{ .action = .purge, .effect = .{ .status = .{} } } });
    host.backend.released = false;
    host.backend.status = .{ .TXBL = .zero, .TXBUFCNT = .one };
    try expect_error(error.Timeout, host.writev(address, &.{}, .{ .start = 0, .budget = 4 }));
    try expect(!host.observation.start_commanded);
    try expect(host.local_quiet());
    try host.backend.done();
}

test "I2C frees a bus left busy with both lines high" {
    var host = scripted(&([_]Step{
        .{ .action = .abort, .effect = .{ .state = .{} } },
        tx(0xa0),
        initial(.{ .ACK = .one }, .{}),
        completed_stop,
    } ++ cleanup));
    host.backend.state = other;
    try host.writev(address, &.{}, .{ .start = 0, .budget = 4 * transaction.abandoned_bus_us });
    try expect(host.backend.now >= transaction.abandoned_bus_us);
    try host.backend.done();
}

test "I2C frees an abandoned bus with a stopped cycle counter" {
    var host = scripted(&([_]Step{
        .{ .action = .abort, .effect = .{ .state = .{} } },
        tx(0xa0),
        initial(.{ .ACK = .one }, .{}),
        completed_stop,
    } ++ cleanup));
    host.backend.state = other;
    host.backend.counter_runs = false;
    try host.writev(address, &.{}, .{ .start = 0, .budget = 2 * transaction.abandoned_bus_us });
    try host.backend.done();
}

test "I2C does not start into a transfer that ABORT hid" {
    var host = scripted(&.{
        .{ .action = .abort, .effect = .{ .state = .{} } },
        step(.cancel),
        step(.purge),
    });
    host.backend.state = other;
    host.backend.low_every = transaction.abandoned_bus_samples / 2;
    host.backend.low_after_us = transaction.abandoned_bus_us;
    try expect_error(error.Timeout, host.writev(address, &.{}, .{ .start = 0, .budget = 4 * transaction.abandoned_bus_us }));
    try host.backend.done();
}

test "I2C times a bus that turns busy after ABORT from the beginning" {
    var host = scripted(&.{
        .{
            .action = .abort,
            .effect = .{ .state = .{} },
            .delay = transaction.abandoned_bus_samples / 2,
            .delayed = .{ .state = other },
        },
        step(.cancel),
        step(.purge),
    });
    host.backend.state = other;
    try expect_error(error.Timeout, host.writev(address, &.{}, .{ .start = 0, .budget = transaction.abandoned_bus_us * 9 / 5 }));
    try host.backend.done();
}

test "I2C leaves a busy bus alone for a deadline shorter than the idle time" {
    var host = scripted(&.{ step(.cancel), step(.purge) });
    host.backend.state = other;
    // The clock jumps past both limits after enough samples.
    host.backend.jump_at = transaction.abandoned_bus_us / 2;
    try expect_error(error.Timeout, host.writev(address, &.{}, .{ .start = 0, .budget = transaction.abandoned_bus_us * 9 / 10 }));
    try host.backend.done();
}

test "I2C leaves a busy bus alone while its lines move" {
    var host = scripted(&.{ step(.cancel), step(.purge) });
    host.backend.state = other;
    host.backend.low_every = transaction.abandoned_bus_us / 2;
    try expect_error(error.Timeout, host.writev(address, &.{}, .{ .start = 0, .budget = 4 * transaction.abandoned_bus_us }));
    try host.backend.done();
}

test "I2C needs many samples to call a busy bus abandoned" {
    var host = scripted(&.{ step(.cancel), step(.purge) });
    host.backend.state = other;
    // Each step stands for an interrupt longer than the idle time.
    host.backend.tick = 2 * transaction.abandoned_bus_us;
    try expect_error(error.Timeout, host.writev(address, &.{}, .{ .start = 0, .budget = 40 * transaction.abandoned_bus_us }));
    try host.backend.done();
}

test "I2C hold after STOP disables the routes and reports cleanup failure" {
    var host = scripted(&.{
        tx(0xa0),                                                                                                        initial(.{ .ACK = .one }, .{}),
        .{ .action = .stop, .effect = .{ .state = .{ .STATE = .WAIT, .BUSHOLD = .one }, .flags = .{ .MSTOP = .one } } }, step(.purge),
        step(.route_off),                                                                                                .{ .action = .reset, .effect = .{ .state = .{} } },
        step(.purge),                                                                                                    step(.disable),
        step(.route_off),                                                                                                step(.shutdown),
    });
    try expect_error(error.CleanupFailed, host.writev(address, &.{}, limit));
    try expect(!host.backend.routes);
    try host.deinit();
    try host.backend.done();
}

test "I2C divider limits use every CLHR ratio with balanced ties and budget slow edges" {
    const standard: timing.Config = .{ .rise_ns = 1000, .fall_ns = 300 };
    const fast: timing.Config = .{ .mode = .fast, .rise_ns = 300, .fall_ns = 300 };
    const balance = try timing.choose(1_000_000, 1_000_000, 1_000_000, standard);
    try expect_equal(timing.Ratio.balanced, balance.ratio);
    try expect_equal(0, balance.divider);
    const plan = try timing.choose(39_000_000, 38_998_440, 39_001_560, standard);
    try expect_equal(timing.Ratio.fast, plan.ratio);
    try expect_equal(25, plan.divider);
    try expect_equal(502, plan.period_cycles);
    try expect_equal(322, try plan.wire_time_us(.combined, 0, 38));
    try expect_error(error.Overflow, plan.wire_time_us(.combined, std.math.maxInt(usize), 0));
    const fast_plan = try timing.choose(78_000_000, 77_996_880, 78_003_120, fast);
    try expect_equal(11, fast_plan.divider);
    try expect_equal(timing.Ratio.fast, fast_plan.ratio);
    const wide = try timing.choose(100_000_000, 100_000_000, 100_000_000, fast);
    try expect(wide.nominal_hz <= 400_000);
    try expect_equal(timing.Ratio.asymmetric, (try timing.choose(6_200_000, 6_200_000, 6_200_000, fast)).ratio);
    try expect_error(error.InvalidTiming, timing.choose(2_000_000_000, 2_000_000_000, 2_000_000_000, standard));
    try expect_error(error.InvalidTiming, timing.choose(39_000_000, 39_000_000, 39_000_000, .{ .mode = .fast, .rise_ns = 301, .fall_ns = 0 }));
}

test "I2C TMP117 uses the real erased adapter and datagram retirement survives reopen" {
    var host = scripted(&([_]Step{
        tx(0xa0), initial(.{ .ACK = .one }, .{}), reply(0, .{ .ACK = .one }), completed_stop,
    } ++ cleanup ++ [_]Step{
        tx(0xa1),                                                   initial(.{ .ACK = .one }, ready),
        pop(0x0c),                                                  step(.ack),
        .{ .action = .nack, .effect = .{ .status = final_ready } }, final_pop(0x80),
        settled_stop,
    } ++ cleanup ++ [_]Step{
        tx(0xa0), initial(.{ .NACK = .one }, .{}), completed_stop,
    } ++ cleanup ++ [_]Step{
        tx(0xa0),       initial(.{ .ACK = .one }, .{}), reply('r', .{ .ACK = .one }),
        step(.nack),    step(.start),                   .{ .action = .tx, .byte = 0xa1, .effect = .{ .status = final_ready, .flags = .{ .ACK = .one } } },
        final_pop('s'), settled_stop,
    } ++ cleanup ++ [_]Step{
        tx(0xa0),                                              .{ .action = .start, .effect = .{ .state = waiting, .status = staged } },
        .{ .action = .cancel, .effect = .{ .state = other } }, .{ .action = .purge, .effect = .{ .status = .{} } },
        step(.disable),                                        step(.route_off),
        step(.shutdown),                                       step(.setup),
        step(.enable),                                         step(.abort),
        step(.purge),                                          step(.route_on),
    }));
    host.backend.now = 200;
    var binding = try host.bind_i2c(100);
    var datagram = try host.bind_address(address, 100);
    const sensor = try drivers.sensor.TMP117.init(binding.i2c_device(), address);
    const device = datagram.datagram_device();
    try device.connect();
    try expect_equal(@as(f32, 25), try sensor.read_temperature());
    try expect_error(error.IoError, device.write(""));
    var byte: [1]u8 = undefined;
    try device.write_then_read("r", &byte);
    try expect_equal('s', byte[0]);
    try expect_error(error.Timeout, device.write(""));
    try expect_error(error.Unsupported, device.transceive("x", &byte));
    device.disconnect();
    host.state = .active;
    try expect_error(error.UnknownAbort, sensor.read_temperature());
    host.state = .open;
    try expect_error(error.InvalidDeadline, host.bind_i2c(0));
    try expect_error(error.InvalidDeadline, host.bind_i2c(std.math.maxInt(u32)));
    try host.deinit();
    _ = try host.init(.{ .rise_ns = 1000, .fall_ns = 300 });
    try expect_error(error.Unsupported, sensor.read_temperature());
    try expect_error(error.NotConnected, device.read(&byte));
    try expect_error(error.NotConnected, device.transceive("x", &byte));
    try expect_error(error.IoError, device.connect());
    device.disconnect();
    try host.backend.done();
}

fn recovery_interleave(abort_stalls: bool, event: Event, at: usize) !usize {
    var host = scripted(&.{ tx(0xa0), initial(.{ .NACK = .one, .BUSHOLD = .one, .RXDATAV = .one }, ready) });
    host.backend.interleave = .{ .event = event, .at = at, .abort_stalls = abort_stalls };
    // The address NACK wins over the expired transfer deadline and any
    // subsequent recovery fault. Hold ABORT pending until CORERST so the
    // route-off path is also exercised by the sweep.
    try expect_error(error.DeviceNotPresent, host.writev(address, &.{}, .{ .start = 0, .budget = 3 }));
    try host.backend.done();
    const trace = host.backend.interleave.?;
    if (at != std.math.maxInt(usize)) try expect(at < trace.accesses);
    try expect(!trace.bad_command);
    try expect(!trace.routed_when_quiet);
    try expect_equal(Bit.zero, host.backend.state.MASTER);
    try expect_equal(Bit.zero, host.backend.state.BUSHOLD);
    try expect_equal((State{}).STATE, host.backend.state.STATE);
    try expect_equal(Status{}, host.backend.status);
    if (!abort_stalls) try expect(host.backend.routes);
    return trace.accesses;
}

test "I2C recovery reconciles events at each register access" {
    for ([_]bool{ false, true }) |abort_stalls| {
        const count = try recovery_interleave(abort_stalls, .stop, std.math.maxInt(usize));
        for (std.enums.values(Event)) |event| {
            for (0..count) |at| {
                _ = recovery_interleave(abort_stalls, event, at) catch |err| {
                    std.debug.print("Recovery event {t} at access {d} (stalled ABORT: {})\n", .{ event, at, abort_stalls });
                    return err;
                };
            }
        }
    }
}

test "I2C remembers acknowledged arbitration loss while STATE still shows ownership" {
    var host = scripted(&.{
        tx(0xa0),      initial(.{ .ARBLOST = .one }, .{}),
        step(.cancel), .{ .action = .purge, .effect = .{ .state = other } },
    });
    try expect_error(error.UnknownAbort, host.writev(address, &.{}, limit));
    try expect(host.local_quiet());
    try host.backend.done();
}

test "I2C recovery accepts quiet without a STOP flag" {
    for ([_]State{ .{}, .{ .BUSY = .one } }) |released_state| {
        var host = scripted(&.{
            tx(0xa0),                                                     initial(.{ .ACK = .one }, .{}),
            .{ .action = .stop, .effect = .{ .state = released_state } }, step(.purge),
        });
        try expect_error(error.Timeout, host.writev(address, &.{}, limit));
        try expect(!host.observation.stop_observed and host.local_quiet());
        try host.backend.done();
    }
}
