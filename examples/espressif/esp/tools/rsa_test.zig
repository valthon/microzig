//! Host tests of `hal.rsa`, and its microzig module: the generated registers of the chip on an RSA
//! engine that calculates, and that checks how the driver uses it.
const std = @import("std");
const expect = std.testing.expect;
const expectEqual = std.testing.expectEqual;
const expectError = std.testing.expectError;
pub const chip = @import("chip");
pub const mmio = @This();
pub const config = .{ .chip_name = @import("options").chip_name };
pub const options = .{ .interrupts = .{} };
const rsa = @import("rsa");
const p = chip.peripherals;
const is_c3 = std.mem.eql(u8, config.chip_name, "ESP32-C3");
const is_h2 = std.mem.eql(u8, config.chip_name, "ESP32-H2");
const power = if (is_c3) &p.SYSTEM.RSA_PD_CTRL else &p.PCR.RSA_PD_CTRL;

pub const interrupt = struct {
    pub fn enter_critical_section() @This() {
        engine.masks += 1;
        return .{};
    }
    pub fn leave(_: @This()) void {
        engine.masks -= 1;
    }
};

pub const cpu = struct {
    pub fn fence() void {
        engine.reset_posted = false;
        engine.start_posted = false;
    }
};

const Bank = enum(u2) { m, z, y, x };
const memory_base = @intFromPtr(&p.RSA_CPU.M0);
/// One bank in bytes, and the distance between two.
const bank_size = 96 * 4;
const bank_step = 0x200;

const Engine = struct {
    masks: usize = 0,
    /// Masks that the caller of the driver holds.
    caller_masks: usize = 0,
    words: std.AutoHashMapUnmanaged(usize, u32) = .empty,
    memory: [4][96]u32 = @splat(@splat(0xdead_beef)),
    reset_posted: bool = false,
    start_posted: bool = false,
    state: enum { idle, running } = .idle,
    /// Reads until the operand memory is clean, or the operation has ended.
    clean_reads: usize = 0,
    idle_reads: usize = 0,
    never_clean: bool = false,
    never_idle: bool = false,
    /// Accesses to the engine, its memory or its clocks with interrupts masked for no reason, and
    /// updates of a register with other writers without a mask.
    masked_accesses: usize = 0,
    unguarded_updates: usize = 0,
    writes: usize = 0,
    /// Runs in every wait of the driver, as an interrupt does.
    in_wait: ?*const fn () anyerror!void = null,
    waits: usize = 0,
    wait_error: ?anyerror = null,

    fn clocked(self: *Engine) bool {
        _ = self;
        return if (is_c3) p.SYSTEM.PERIP_CLK_EN1.raw_value() & c3_rsa != 0 else p.PCR.RSA_CONF.peek().RSA_CLK_EN == 1;
    }

    fn held(self: *Engine) bool {
        _ = self;
        return if (is_c3) p.SYSTEM.PERIP_RST_EN1.raw_value() & c3_rsa != 0 else p.PCR.RSA_CONF.peek().RSA_RST_EN == 1;
    }

    fn held_by_another(self: *Engine) bool {
        _ = self;
        if (is_c3) return p.SYSTEM.PERIP_RST_EN1.raw_value() & c3_ds != 0;
        return p.PCR.DS_CONF.peek().DS_RST_EN == 1 or (is_h2 and p.PCR.ECDSA_CONF.peek().ECDSA_RST_EN == 1);
    }

    fn powered(self: *Engine) bool {
        _ = self;
        const bits = power.peek();
        return bits.RSA_MEM_FORCE_PD == 0 and (bits.RSA_MEM_PD == 0 or bits.RSA_MEM_FORCE_PU == 1);
    }

    fn usable(self: *Engine) bool {
        return self.clocked() and !self.held() and !self.held_by_another() and self.powered() and !self.reset_posted;
    }

    fn note_access(self: *Engine) void {
        std.debug.assert(self.usable());
        if (self.masks > self.caller_masks) self.masked_accesses += 1;
    }

    fn wait(self: *Engine) void {
        self.waits += 1;
        const callback = self.in_wait orelse return;
        self.in_wait = null;
        defer self.in_wait = callback;
        const writes = self.writes;
        callback() catch |err| {
            self.wait_error = err;
        };
        std.debug.assert(self.writes == writes);
    }
};
var engine: Engine = .{};

const c3_rsa = 1 << 3;
const c3_ds = 1 << 4;

fn start_from(comptime state: enum { startup, forced_off, held_by_another }) void {
    const words = engine.words;
    engine = .{ .words = words };
    engine.words.clearRetainingCapacity();
    if (is_c3) {
        p.SYSTEM.PERIP_RST_EN1.store(c3_rsa | c3_ds);
    } else {
        p.PCR.RSA_CONF.store(@bitCast(@as(@TypeOf(p.PCR.RSA_CONF.peek()), .{ .RSA_CLK_EN = 0, .RSA_RST_EN = 1 })));
    }
    // Reset values of the C6 and the H2 force the memory on, that of the C3 does not.
    power.store(if (is_c3) 1 else 2);
    switch (state) {
        .startup => {},
        .forced_off => power.store(4),
        .held_by_another => if (!is_c3) {
            p.PCR.DS_CONF.store(@bitCast(@as(@TypeOf(p.PCR.DS_CONF.peek()), .{ .DS_CLK_EN = 0, .DS_RST_EN = 1 })));
            if (is_h2) p.PCR.ECDSA_CONF.store(@bitCast(@as(@TypeOf(p.PCR.ECDSA_CONF.peek()), .{ .ECDSA_CLK_EN = 0, .ECDSA_RST_EN = 1 })));
        },
    }
}

fn expect_ended() !void {
    try expect(engine.held() and !engine.clocked() and !engine.powered());
    try expectEqual(1, power.peek().RSA_MEM_PD);
    try expectEqual(0, engine.masks - engine.caller_masks);
    try expectEqual(null, engine.wait_error);
    try expectEqual(0, engine.unguarded_updates);
    try expectEqual(0, engine.masked_accesses);
}

pub fn Mmio(comptime Packed: type) type {
    return packed struct(u32) {
        const Self = @This();
        pub const underlying_type = Packed;
        raw: u32,

        fn raw_value(self: *volatile Self) u32 {
            return engine.words.get(@intFromPtr(self)) orelse 0;
        }
        fn peek(self: *volatile Self) Packed {
            return @bitCast(self.raw_value());
        }
        fn store(self: *volatile Self, value: u32) void {
            engine.words.put(std.testing.allocator, @intFromPtr(self), value) catch unreachable;
        }

        pub fn read(self: *volatile Self) Packed {
            return @bitCast(read_word(@intFromPtr(self)) orelse self.raw_value());
        }
        pub fn write_raw(self: *volatile Self, value: u32) void {
            const old = self.raw_value();
            if (!write_word(@intFromPtr(self), value)) self.store(value);
            after_write(@intFromPtr(self), old, value);
        }
        pub fn write(self: *volatile Self, value: Packed) void {
            self.write_raw(@bitCast(value));
        }
        pub fn modify_one(self: *volatile Self, comptime name: []const u8, value: @FieldType(Packed, name)) void {
            var current = self.read();
            @field(current, name) = value;
            self.write(current);
        }
        pub fn modify(self: *volatile Self, fields: anytype) void {
            var value = self.read();
            inline for (@typeInfo(@TypeOf(fields)).@"struct".field_names) |name| @field(value, name) = @field(fields, name);
            self.write(value);
        }
    };
}

fn memory_word(address: usize) ?*u32 {
    if (address < memory_base or address >= memory_base + 4 * bank_step) return null;
    const offset = address - memory_base;
    std.debug.assert(offset % bank_step < bank_size);
    return &engine.memory[offset / bank_step][offset % bank_step / 4];
}

fn is_engine(address: usize) bool {
    return address >= @intFromPtr(&p.RSA.M_PRIME) and address <= @intFromPtr(&p.RSA.DATE);
}

fn read_word(address: usize) ?u32 {
    if (memory_word(address)) |word| {
        engine.note_access();
        std.debug.assert(engine.state == .idle);
        return word.*;
    }
    if (address == @intFromPtr(&p.RSA.QUERY_CLEAN)) {
        engine.note_access();
        engine.wait();
        if (engine.never_clean) return 0;
        engine.clean_reads -|= 1;
        return @intFromBool(engine.clean_reads == 0);
    }
    if (address == @intFromPtr(&p.RSA.QUERY_IDLE)) {
        engine.note_access();
        // The start may still be on its way to the engine, which then reads as idle.
        if (engine.start_posted) return 1;
        engine.wait();
        if (engine.never_idle) return 0;
        if (engine.idle_reads > 0) {
            engine.idle_reads -= 1;
            return 0;
        }
        if (engine.state == .running) calculate();
        engine.state = .idle;
        return 1;
    }
    return null;
}

fn write_word(address: usize, value: u32) bool {
    engine.writes += 1;
    const word = memory_word(address) orelse return false;
    engine.note_access();
    std.debug.assert(engine.clean_reads == 0 and !engine.never_clean and engine.state == .idle);
    word.* = value;
    return true;
}

var operation: enum { exponentiate, modular_multiply, multiply } = undefined;

fn after_write(address: usize, old: u32, value: u32) void {
    if (is_engine(address)) {
        engine.note_access();
        const started: @TypeOf(operation) = if (address == @intFromPtr(&p.RSA.SET_START_MODEXP))
            .exponentiate
        else if (address == @intFromPtr(&p.RSA.SET_START_MODMULT))
            .modular_multiply
        else if (address == @intFromPtr(&p.RSA.SET_START_MULT))
            .multiply
        else
            return;
        std.debug.assert(engine.state == .idle and value == 1);
        operation = started;
        engine.state = .running;
        engine.start_posted = true;
        engine.idle_reads = 5;
        return;
    }
    if (is_c3) {
        const clock = @intFromPtr(&p.SYSTEM.PERIP_CLK_EN1);
        const reset = @intFromPtr(&p.SYSTEM.PERIP_RST_EN1);
        if ((address == clock or address == reset) and engine.masks == engine.caller_masks) engine.unguarded_updates += 1;
        if (address == reset) note_reset(old & c3_rsa != 0, value & c3_rsa != 0);
        return;
    }
    if (address == @intFromPtr(&p.PCR.RSA_CONF)) {
        const Fields = @TypeOf(p.PCR.RSA_CONF.peek());
        return note_reset(@as(Fields, @bitCast(old)).RSA_RST_EN == 1, @as(Fields, @bitCast(value)).RSA_RST_EN == 1);
    }
    const shared = address == @intFromPtr(&p.PCR.DS_CONF) or (is_h2 and address == @intFromPtr(&p.PCR.ECDSA_CONF));
    if (shared and engine.masks == engine.caller_masks) engine.unguarded_updates += 1;
}

fn note_reset(old: bool, new: bool) void {
    if (new) engine.state = .idle;
    if (new or !old) return;
    // The end of a reset starts the cleaning of the operand memory.
    engine.reset_posted = true;
    engine.clean_reads = 3;
}

fn number(bank: Bank, comptime n: usize) @Int(.unsigned, n * 32) {
    var value: @Int(.unsigned, n * 32) = 0;
    for (engine.memory[@backingInt(bank)][0..n], 0..) |word, i| value |= @as(@TypeOf(value), word) << @intCast(i * 32);
    return value;
}

fn set_result(comptime n: usize, value: @Int(.unsigned, n * 32)) void {
    for (engine.memory[@backingInt(Bank.z)][0..n], 0..) |*word, i| word.* = @truncate(value >> @intCast(i * 32));
}

fn calculate() void {
    const length = @as(usize, p.RSA.MODE.peek().MODE) + 1;
    inline for (.{ 1, 2, 4, 96 }) |n| {
        if (length == n) return calculate_length(n);
    }
    unreachable;
}

fn calculate_length(comptime n: usize) void {
    const Wide = @Int(.unsigned, n * 64 + 1);
    if (operation == .multiply) {
        if (n == 1) unreachable;
        // Y is in the upper half of the Z memory, above zeros.
        const y = number(.z, n);
        std.debug.assert(y << (n * 16) == 0);
        return set_result(n, @intCast(@as(Wide, number(.x, n / 2)) * (y >> (n * 16))));
    }
    const modulus = number(.m, n);
    std.debug.assert(p.RSA.M_PRIME.peek().M_PRIME *% @as(u32, @truncate(modulus)) == 0xffff_ffff);
    std.debug.assert(number(.z, n) == (@as(Wide, 1) << (n * 64)) % modulus);
    std.debug.assert(p.RSA.CONSTANT_TIME.peek().CONSTANT_TIME == 1 and p.RSA.SEARCH_ENABLE.peek().SEARCH_ENABLE == 0);
    var x: Wide = number(.x, n);
    var y = number(.y, n);
    if (operation == .modular_multiply) return set_result(n, @intCast(x * y % modulus));
    var result: Wide = 1;
    while (y != 0) : (y >>= 1) {
        if (y & 1 == 1) result = result * x % modulus;
        x = x * x % modulus;
    }
    set_result(n, @intCast(result));
}

fn limbs(comptime n: usize, value: @Int(.unsigned, n * 32)) [n]u32 {
    var words: [n]u32 = undefined;
    for (&words, 0..) |*word, i| word.* = @truncate(value >> @intCast(i * 32));
    return words;
}

const Numbers = struct {
    const modulus = 0xffff_ffff_ffff_ffc5;
    const m = limbs(2, modulus);
    const rr = limbs(2, (1 << 128) % modulus);
    const x = limbs(2, modulus - 2);
    const y = limbs(2, modulus - 3);
    const exponent = limbs(2, 65537);
    const power_of_x = limbs(2, 0xcbd8_3653_5b08_50b2);
};

fn exponentiate() !void {
    var output: [2]u32 = undefined;
    try rsa.mod_exp(&Numbers.x, &Numbers.exponent, &Numbers.m, &Numbers.rr, &output);
    try expectEqual(Numbers.power_of_x, output);
}

fn all_operations() !void {
    try exponentiate();
    try expect_ended();
    var product: [2]u32 = undefined;
    // (M - 2)(M - 3) is 6 modulo M.
    try rsa.mod_multiply(&Numbers.x, &Numbers.y, &Numbers.m, &Numbers.rr, &product);
    try expectEqual([2]u32{ 6, 0 }, product);
    try expect_ended();
    var square: [2]u32 = undefined;
    try rsa.multiply(&.{0xffff_ffff}, &.{0xffff_ffff}, &square);
    try expectEqual([2]u32{ 1, 0xffff_fffe }, square);
    try expect_ended();
}

test "every operation calculates with interrupts enabled, from any state of the engine" {
    defer release_words();
    inline for (.{ .startup, .forced_off, .held_by_another }) |state| {
        start_from(state);
        try all_operations();
    }
}

test "the longest operands reach every word of the operand memory" {
    defer release_words();
    start_from(.startup);
    var modulus: [96]u32 = undefined;
    var x: [96]u32 = undefined;
    var y: [96]u32 = undefined;
    for (&modulus, &x, &y, 0..) |*m, *a, *b, i| {
        m.* = 0xd931_5a81 + @as(u32, @intCast(i)) * 0x0012_3456;
        a.* = 0x2498_7feb + @as(u32, @intCast(i)) * 0x0013_579b;
        b.* = 0x78c6_2a35 + @as(u32, @intCast(i)) * 0x000b_eef3;
    }
    const wide = wide_number;
    const rr = limbs(96, @intCast((@as(u6145, 1) << 6144) % wide(&modulus)));
    var output: [96]u32 = undefined;
    try rsa.mod_multiply(&x, &y, &modulus, &rr, &output);
    try expectEqual(limbs(96, @intCast(@as(u6144, wide(&x)) * wide(&y) % wide(&modulus))), output);
    try rsa.multiply(x[0..48], y[0..48], &output);
    const mask = (1 << 1536) - 1;
    try expectEqual(limbs(96, (wide(&x) & mask) * (wide(&y) & mask)), output);
    try expect_ended();
}

fn wide_number(words: *const [96]u32) u3072 {
    var value: u3072 = 0;
    for (words, 0..) |word, i| value |= @as(u3072, word) << @intCast(i * 32);
    return value;
}

fn second_caller() !void {
    var output: [2]u32 = @splat(0xaaaa_aaaa);
    try expectError(error.Busy, rsa.mod_exp(&Numbers.x, &Numbers.exponent, &Numbers.m, &Numbers.rr, &output));
    try expectError(error.Busy, rsa.mod_multiply(&Numbers.x, &Numbers.y, &Numbers.m, &Numbers.rr, &output));
    try expectError(error.Busy, rsa.multiply(&.{3}, &.{5}, &output));
    // A wrong argument is reported also while another caller owns the engine.
    try expectError(error.InvalidLength, rsa.multiply(&.{3}, &.{ 5, 7 }, &output));
    try expectError(error.InvalidModulus, rsa.mod_exp(&Numbers.x, &Numbers.x, &.{ 2, 0 }, &Numbers.rr, &output));
    try expectError(error.NonCanonical, rsa.mod_exp(&Numbers.m, &Numbers.x, &Numbers.m, &Numbers.rr, &output));
    try expectEqual([2]u32{ 0xaaaa_aaaa, 0xaaaa_aaaa }, output);
}

test "a second caller gets an error in every wait and disturbs nothing" {
    defer release_words();
    start_from(.startup);
    engine.in_wait = second_caller;
    try all_operations();
    try expect(engine.waits > 6);
}

test "a wrong argument touches no register" {
    defer release_words();
    start_from(.startup);
    var output: [2]u32 = undefined;
    try expectError(error.InvalidLength, rsa.multiply(&.{}, &.{}, &output));
    try expectError(error.InvalidModulus, rsa.mod_exp(&Numbers.x, &Numbers.x, &.{ 2, 0 }, &Numbers.rr, &output));
    try expectError(error.NonCanonical, rsa.mod_multiply(&Numbers.x, &Numbers.m, &Numbers.m, &Numbers.rr, &output));
    try expectEqual(0, engine.writes);
}

test "the engine works again after either wait timed out" {
    defer release_words();
    for ([_]bool{ false, true }) |clean| {
        start_from(.startup);
        if (clean) engine.never_clean = true else engine.never_idle = true;
        try expectError(error.Timeout, exponentiate());
        try expect_ended();
        engine.never_clean = false;
        engine.never_idle = false;
        try all_operations();
    }
}

test "a caller that masked interrupts is served and stays masked" {
    defer release_words();
    start_from(.startup);
    const cs = interrupt.enter_critical_section();
    engine.caller_masks = 1;
    try all_operations();
    try expectEqual(1, engine.masks);
    engine.caller_masks = 0;
    cs.leave();
}

fn release_words() void {
    engine.words.deinit(std.testing.allocator);
    engine.words = .empty;
}
