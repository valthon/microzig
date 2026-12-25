//! AES-128 blocks on RADIOAES, for radio callbacks and foreground code. See
//! docs/design/efr32mg24-crypto.md.
//!
//! Each block runs in one masked section, which holds off RAIL and every
//! interrupt of its priority or below.
const mz = @import("microzig");
const hal = @import("../hal.zig");
const atomic = @import("atomic.zig");
const sequence = @import("radioaes_sequence.zig");
const power_bus = @import("power_bus.zig");
const Bus = power_bus.Bus;
const clocks = hal.clocks;
const p = mz.chip.peripherals;
const aes = p.RADIOAES;

pub const Error = sequence.Error;
pub const InitError = sequence.InitError;
pub const Block = sequence.Block;

/// The longest time from the start of the masked section to the last look.
pub const limit_us = 30;

/// Cost of one look at STATUS with its loop, in CPU cycles. These are bounds
/// for a CPU at 78 MHz; `crypto_selftest` fails if a look is outside them.
pub const look_cycles = struct {
    pub const shortest = 12;
    pub const longest = 38;
};
/// The longest block at 78 MHz, set up and polled.
const block_cycles = 471;

/// The longest time that the looks of one call take. It is above `limit_us`,
/// so that the cheapest looks still cover a slow block.
const looks_limit_us = 40;

/// Looks at STATUS in one call. They bound the call while a debugger holds
/// the cycle counter still.
pub const looks = blk: {
    if (clocks.rates.cpu != 78_000_000)
        @compileError("RADIOAES needs a CPU clock of 78 MHz: the cost of a look at STATUS is not measured at another clock");
    const count = clocks.cpu_cycle_budget(looks_limit_us).? / look_cycles.longest;
    if (count * look_cycles.shortest < 2 * block_cycles)
        @compileError("The number of looks does not cover a slow RADIOAES block");
    break :blk count;
};

pub fn resources() hal.ownership.Claim {
    return .{ .owner = "RADIOAES", .resources = &.{.{ .peripheral = .RADIOAES }} };
}

const root = @This();

const IO = struct {
    pub const looks = root.looks;

    const Section = if (@hasDecl(mz, "power_bus")) Bus.CriticalSection else atomic.Section;

    pub fn enter(_: IO) Section {
        if (comptime @hasDecl(mz, "power_bus")) return Bus.mask();
        return atomic.mask_interrupts();
    }

    pub fn leave(_: IO, section: Section) void {
        section.leave();
    }

    pub fn address(_: IO, pointer: *const anyopaque) u32 {
        return @intCast(@intFromPtr(pointer));
    }

    pub fn open_clock(_: IO) void {
        clocks.enable(.radioaes);
        Bus.alias_bits(&p.CMU.RADIOCLKCTRL, .set, &.{"EN"});
    }

    pub fn clock_barrier(_: IO) void {
        clocks.gate_barrier();
    }

    pub inline fn cycles(_: IO) u32 {
        const now = clocks.cycles();
        if (selftest.stamps) |next| {
            next[0] = now;
            selftest.stamps = next + 1;
        }
        return now;
    }

    pub inline fn expired(_: IO, elapsed: u32) bool {
        return elapsed >= (comptime clocks.cpu_cycle_budget(limit_us).?) or selftest.expired;
    }

    pub inline fn busy(_: IO) bool {
        return Bus.read_raw(&aes.STATUS) & (comptime hal.field_mask(&aes.STATUS, &.{ "FETCHERBSY", "PUSHERBSY", "SOFTRSTBSY" })) != 0 or
            selftest.hide_idle;
    }

    pub fn faulted(_: IO) bool {
        return aes.IF.raw & (comptime hal.field_mask(&aes.IF, &.{ "FETCHERERROR", "PUSHERERROR" })) != 0;
    }

    pub fn clear_faults(_: IO) void {
        aes.IF_CLR.write(hal.register_value(&aes.IF_CLR, .{ .FETCHERERROR = 1, .PUSHERERROR = 1 }));
    }

    pub fn enable_scatter_gather(_: IO) void {
        aes.CTRL.write(hal.register_value(&aes.CTRL, .{ .FETCHERSCATTERGATHER = 1, .PUSHERSCATTERGATHER = 1 }));
    }

    pub fn set_addresses(_: IO, fetch: u32, push: u32) void {
        aes.FETCHADDR.write_raw(fetch);
        aes.PUSHADDR.write_raw(push);
    }

    pub fn barrier(_: IO) void {
        power_bus.dmb();
    }

    pub fn start(_: IO) void {
        aes.CMD.write(hal.register_value(&aes.CMD, .{ .STARTFETCHER = 1, .STARTPUSHER = 1 }));
        switch (selftest.after_start) {
            .none => {},
            .expire => selftest.expired = true,
            .hide_idle => selftest.hide_idle = true,
        }
    }
};

var engine: sequence.Engine(IO) = .{ .io = .{} };

/// Take 32 random bits for the mask that hides the key schedule, from
/// `se.random` or the radio's entropy. Call it in the foreground before the
/// first block. A later call sets a new mask.
pub fn init(seed: u32) InitError!void {
    comptime if (!hal.ownership.claimed(hal.options.claims, .RADIOAES))
        @compileError("Add radioaes.resources() to the HAL option `claims`");
    return engine.init(seed);
}

/// Encrypt one AES-128 block, about 6 us with interrupts masked. `output`
/// changes only on success and may be `input`.
pub fn encrypt_block(key: *const Block, input: *const Block, output: *Block) Error!void {
    return engine.encrypt(key, input, output);
}

/// No block is running, also not one that missed its limit.
pub fn quiet() bool {
    return engine.quiet();
}

/// The cipher that `drivers/src/ieee802154/ccm.zig` asks for.
pub const Cipher = struct {
    key: Block,

    pub fn encrypt(self: Cipher, output: *Block, input: *const Block) Error!void {
        return encrypt_block(&self.key, input, output);
    }
};

/// Faults and views for `crypto_selftest`.
pub const selftest = struct {
    pub fn set_block_state(state: enum { idle, running, late }) void {
        comptime @import("std").debug.assert(@hasDecl(mz, "power_bus"));
        engine = .{ .io = .{}, .phase = switch (state) {
            .idle => .idle,
            .running => .block,
            .late => .late,
        } };
    }

    /// The limit has passed.
    pub var expired = false;
    /// The engine looks busy.
    pub var hide_idle = false;
    pub var after_start: enum { none, expire, hide_idle } = .none;
    /// Takes the cycle count at the start of a call, at each look and before
    /// a block starts: at most `looks` + 2 of them for one call.
    pub var stamps: ?[*]u32 = null;

    pub fn wiped() bool {
        for ([_]*const volatile [4]u32{ &engine.key, &engine.input, &engine.output }) |words| {
            for (words) |*word| if (word.* != 0) return false;
        }
        return true;
    }
};
