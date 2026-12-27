//! AES-128 blocks and the CCM of Bluetooth LE packets on RADIOAES, for radio
//! callbacks and foreground code. See docs/design/efr32mg24-crypto.md.
//!
//! Each block or packet runs in one masked section, which holds off RAIL and
//! every interrupt of its priority or below.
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
pub const PacketError = sequence.PacketError;
pub const Budget = sequence.Budget;
pub const Mic = sequence.Mic;
pub const Block = sequence.Block;

/// The longest time from the start of a block's masked section to its last
/// look. A packet has `packet_budget`.
pub const limit_us = 30;

/// Cost of one look at STATUS with its loop, in CPU cycles, as the mean of a
/// wait. These are bounds for a CPU at 78 MHz; `crypto_selftest` fails if a
/// wait is outside them.
pub const look_cycles = struct {
    pub const shortest = 12;
    pub const longest = 38;
};
/// The longest block at 78 MHz, set up and polled.
const block_cycles = 471;
/// What a packet may take for each of its AES operations. Its data and polling
/// included, `crypto_selftest` measures about half of this.
const packet_operation_cycles = 180;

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

const block_budget: Budget = .{ .cycles = clocks.cpu_cycle_budget(limit_us).?, .looks = looks };

/// The limit of one packet: that of a block, and a part for each AES operation.
/// The looks cover that part at their lowest cost.
pub fn packet_budget(len: usize) Budget {
    const blocks = sequence.packet_blocks(len);
    return .{
        .cycles = block_budget.cycles + blocks * packet_operation_cycles,
        .looks = block_budget.looks + blocks * (packet_operation_cycles / look_cycles.shortest),
    };
}

pub fn resources() hal.ownership.Claim {
    return .{ .owner = "RADIOAES", .resources = &.{.{ .peripheral = .RADIOAES }} };
}

const root = @This();

const IO = struct {
    pub const block_budget = root.block_budget;
    pub const packet_budget = root.packet_budget;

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

    pub inline fn expired(_: IO, elapsed: u32, cycles_max: u32) bool {
        return elapsed >= cycles_max or selftest.expired;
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
var packet: sequence.Packet = .{};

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

/// Encrypt or decrypt one Bluetooth LE packet in place, with interrupts masked
/// for the whole packet. `packet_budget` limits the wait for the engine; the
/// checks and copies around it add to the masked time. `payload` has 0 to 251
/// bytes, without the MIC. `header` is the first byte of the PDU with NESN, SN
/// and MD cleared (Core Vol 6 Part E 2.2).
///
/// `payload` changes to plaintext only if the MIC is right, otherwise the call
/// returns `error.AuthenticationFailed`. Every error wipes `payload`, and the
/// MIC of an encryption.
pub fn ccm_ble(key: *const Block, nonce: *const [13]u8, header: u8, payload: []u8, mic: Mic) PacketError!void {
    return engine.ccm_ble(&packet, key, nonce, header, payload, mic);
}

/// Nothing is running, also not an operation that missed its limit.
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
            .running => .running,
            .late => .late,
        } };
    }

    /// The limit has passed.
    pub var expired = false;
    /// The engine looks busy.
    pub var hide_idle = false;
    pub var after_start: enum { none, expire, hide_idle } = .none;
    /// Takes the cycle count at the start of a call, at each look and before
    /// the engine starts: at most two more than the looks of the budget.
    pub var stamps: ?[*]u32 = null;

    pub fn wiped() bool {
        return zero(&engine.data);
    }

    pub fn packet_wiped() bool {
        return zero(&packet.data);
    }

    fn zero(data: anytype) bool {
        const words: *const volatile [@sizeOf(@TypeOf(data.*)) / 4]u32 = @ptrCast(data);
        for (words) |*word| if (word.* != 0) return false;
        return true;
    }
};
