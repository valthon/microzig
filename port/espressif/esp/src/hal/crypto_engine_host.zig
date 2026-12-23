//! The microzig module of `crypto_engine_test.zig`: AES and SHA engines that
//! calculate with std.crypto and belong to somebody else as soon as interrupts
//! are unmasked.
const std = @import("std");

pub const config = struct {
    pub const chip_name = @import("options").chip_name;
};

pub const cpu = struct {
    pub fn fence() void {
        posted_reset = false;
    }
};

/// Blocks since interrupts were masked, and the most of them under one mask.
var blocks: usize = 0;
pub var most_blocks: usize = 0;
var masked = false;
/// The end of a reset may still be on its way to the engine.
var posted_reset = true;
/// The engine never finishes.
pub var stuck = false;

pub const interrupt = struct {
    pub fn critical_sections(comptime _: anytype) type {
        return struct {
            pub fn enter_critical_section() Section {
                std.debug.assert(!masked);
                masked = true;
                blocks = 0;
                return .{};
            }
        };
    }

    const Section = struct {
        /// Another user takes the engines and leaves its own state in them.
        pub fn leave(_: Section) void {
            std.debug.assert(masked);
            masked = false;
            for (std.mem.asBytes(aes), 0..) |*byte, i| byte.* = @truncate(0xa5 ^ i);
            for (std.mem.asBytes(sha_cpu), 0..) |*byte, i| byte.* = @truncate(0x5a ^ i);
            sha.MODE.value = .{ .MODE = 3 };
            reset(.AES);
            reset(.SHA);
        }
    };
};

/// The key registers at the end of the last masked section.
pub fn has_key() bool {
    return key_left;
}
var key_left = false;

const Name = enum { AES, SHA };
var clocked: std.EnumSet(Name) = .empty;
var held: std.EnumSet(Name) = .full;

fn reset(name: Name) void {
    held.insert(name);
    clocked.remove(name);
}

fn start(name: Name) void {
    std.debug.assert(masked and !posted_reset);
    std.debug.assert(clocked.contains(name) and !held.contains(name));
    std.debug.assert(parents.count() == 0);
    blocks += 1;
    most_blocks = @max(most_blocks, blocks);
}

fn Register(comptime Fields: type, comptime on_write: fn () void) type {
    return struct {
        value: Fields = undefined,

        pub fn read(self: *@This()) Fields {
            return self.value;
        }
        pub fn write(self: *@This(), value: Fields) void {
            self.value = value;
            on_write();
        }
    };
}
fn nothing() void {}
const Raw = struct { raw: u32 = 0 };
const Word = Register(struct { VALUE: u32 = 0 }, nothing);

const Aes = struct {
    KEY_0: Raw = .{},
    KEY_1: Raw = .{},
    KEY_2: Raw = .{},
    KEY_3: Raw = .{},
    KEY_4: Raw = .{},
    KEY_5: Raw = .{},
    KEY_6: Raw = .{},
    KEY_7: Raw = .{},
    TEXT_IN_0: Raw = .{},
    TEXT_IN_1: Raw = .{},
    TEXT_IN_2: Raw = .{},
    TEXT_IN_3: Raw = .{},
    TEXT_OUT_0: Raw = .{},
    TEXT_OUT_1: Raw = .{},
    TEXT_OUT_2: Raw = .{},
    TEXT_OUT_3: Raw = .{},
    MODE: Register(struct { MODE: u8 }, nothing) = .{},
    DMA_ENABLE: Register(struct { DMA_ENABLE: u8 }, nothing) = .{},
    TRIGGER: Register(struct { TRIGGER: u8 }, encrypt) = .{},
    STATE: Register(struct { STATE: u8 }, nothing) = .{},
};
var aes_storage: Aes = .{};
const aes = &aes_storage;

fn words(comptime name: []const u8, comptime len: usize) [len * 4]u8 {
    @setEvalBranchQuota(20_000);
    var out: [len * 4]u8 = undefined;
    inline for (0..len) |i| std.mem.writeInt(u32, out[i * 4 ..][0..4], @field(aes, name ++ std.fmt.comptimePrint("{d}", .{i})).raw, .little);
    return out;
}

fn encrypt() void {
    start(.AES);
    aes.STATE.value = .{ .STATE = if (stuck) 1 else 0 };
    if (stuck) return;
    std.debug.assert(aes.DMA_ENABLE.value.DMA_ENABLE == 0);
    const key = words("KEY_", 8);
    const input = words("TEXT_IN_", 4);
    var output: [16]u8 = undefined;
    const core = std.crypto.core.aes;
    switch (aes.MODE.value.MODE) {
        0 => core.Aes128.initEnc(key[0..16].*).encrypt(&output, &input),
        2 => core.Aes256.initEnc(key).encrypt(&output, &input),
        4 => core.Aes128.initDec(key[0..16].*).decrypt(&output, &input),
        6 => core.Aes256.initDec(key).decrypt(&output, &input),
        else => unreachable,
    }
    inline for (0..4) |i| @field(aes, "TEXT_OUT_" ++ std.fmt.comptimePrint("{d}", .{i})).raw = std.mem.readInt(u32, output[i * 4 ..][0..4], .little);
}

const Sha = struct {
    MODE: Register(struct { MODE: u8 }, nothing) = .{},
    BUSY: Register(struct { STATE: u8 }, nothing) = .{},
};
var sha_storage: Sha = .{};
const sha = &sha_storage;
const Sha_CPU = struct {
    H0: Word = .{},
    H1: Word = .{},
    H2: Word = .{},
    H3: Word = .{},
    H4: Word = .{},
    H5: Word = .{},
    H6: Word = .{},
    H7: Word = .{},
    M0: Word = .{},
    M1: Word = .{},
    M2: Word = .{},
    M3: Word = .{},
    M4: Word = .{},
    M5: Word = .{},
    M6: Word = .{},
    M7: Word = .{},
    M8: Word = .{},
    M9: Word = .{},
    M10: Word = .{},
    M11: Word = .{},
    M12: Word = .{},
    M13: Word = .{},
    M14: Word = .{},
    M15: Word = .{},
    START: Register(struct { VALUE: u32 }, first_block) = .{},
    CONTINUE: Register(struct { VALUE: u32 }, next_block) = .{},
};
var sha_cpu_storage: Sha_CPU = .{};
const sha_cpu = &sha_cpu_storage;

fn first_block() void {
    hash_block(true);
}
fn next_block() void {
    hash_block(false);
}

fn hash_block(first: bool) void {
    start(.SHA);
    sha.BUSY.value = .{ .STATE = if (stuck) 1 else 0 };
    if (stuck) return;
    switch (sha.MODE.value.MODE) {
        0 => compress(std.crypto.hash.Sha1, first),
        1 => compress(std.crypto.hash.sha2.Sha224, first),
        2 => compress(std.crypto.hash.sha2.Sha256, first),
        else => unreachable,
    }
}

fn compress(comptime Hash: type, first: bool) void {
    @setEvalBranchQuota(20_000);
    var hash: Hash = .init(.{});
    var message: [64]u8 = undefined;
    inline for (0..16) |i| std.mem.writeInt(u32, message[i * 4 ..][0..4], @field(sha_cpu, "M" ++ std.fmt.comptimePrint("{d}", .{i})).value.VALUE, .little);
    inline for (0..hash.s.len) |i| {
        if (!first) hash.s[i] = @byteSwap(@field(sha_cpu, "H" ++ std.fmt.comptimePrint("{d}", .{i})).value.VALUE);
    }
    hash.update(&message);
    inline for (0..hash.s.len) |i| @field(sha_cpu, "H" ++ std.fmt.comptimePrint("{d}", .{i})).value.VALUE = @byteSwap(hash.s[i]);
}

const Parent = enum { ECDSA, HMAC, DS };
/// The peripherals whose reset also holds the engine in reset.
var parents: std.EnumSet(Parent) = .full;
pub fn hold_parents(list: []const Parent) void {
    parents = .empty;
    for (list) |parent| parents.insert(parent);
}

/// The clock and reset registers of all three chips.
const Clocks = struct {
    pub fn modify_one(_: *Clocks, comptime field: []const u8, value: u1) void {
        std.debug.assert(masked);
        inline for (std.enums.values(Parent)) |parent| {
            if (comptime std.mem.indexOf(u8, field, @tagName(parent)) != null) {
                std.debug.assert(value == 0);
                return parents.remove(parent);
            }
        }
        const name: Name = if (comptime std.mem.indexOf(u8, field, "AES") != null) .AES else .SHA;
        if (comptime std.mem.indexOf(u8, field, "CLK") != null) return clocked.setPresent(name, value == 1);
        held.setPresent(name, value == 1);
        if (value == 0) posted_reset = true;
        if (name == .AES) key_left = !std.mem.allEqual(u8, &words("KEY_", 8), 0);
    }

    pub fn modify(self: *Clocks, fields: anytype) void {
        inline for (@typeInfo(@TypeOf(fields)).@"struct".field_names) |name| self.modify_one(name, @field(fields, name));
    }
};
var clocks: Clocks = .{};

pub const chip = struct {
    pub const peripherals = struct {
        pub const AES = aes;
        pub const SHA = sha;
        pub const SHA_CPU = sha_cpu;
        pub const PCR = struct {
            pub const AES_CONF = &clocks;
            pub const SHA_CONF = &clocks;
            pub const DS_CONF = &clocks;
            pub const HMAC_CONF = &clocks;
            pub const ECDSA_CONF = &clocks;
        };
        pub const SYSTEM = struct {
            pub const PERIP_CLK_EN1 = &clocks;
            pub const PERIP_RST_EN1 = &clocks;
        };
    };
};
