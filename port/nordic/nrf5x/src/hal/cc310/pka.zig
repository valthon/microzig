//! CryptoCell PKA register file and opcode encoding.
const core = @import("core.zig");

pub const Register = u5;
pub const register_count = 32;
pub const register_words = 12;
pub const Word = [8]u32;

pub const modulus: u256 = 0xffffffff00000001000000000000000000000000ffffffffffffffffffffffff;
pub const exponent = modulus - 2;
pub const one = words(1);

pub fn words(value: u256) Word {
    var result: Word = undefined;
    for (&result, 0..) |*word, i| word.* = @truncate(value >> @as(u8, @intCast(32 * i)));
    return result;
}

// TF-M cc3xx_ec_curve_data.c, secp_256_r1.barrett_tag.
const barrett_tag = [_]u32{
    0xffffffff, 0x7f, 0x80, 0, 0,
    0xffffffff, 0x7f, 0x80, 0, 0,
};

pub const curve_b = words(0x5ac635d8aa3a93e7b3ebbd55769886bc651d06b0cc53b0f63bce3c3e27d2604b);
pub const b_reg: Register = 3;

pub const Opcode = enum(u5) {
    add = 0x06,
    sub = 0x07,
    mask = 0x08,
    mul = 0x11,
};

pub const Instruction = packed struct(u32) {
    tag: u6 = 0,
    out: Register,
    discard: bool = false,
    right: Register,
    immediate_right: bool = false,
    left: Register,
    immediate_left: bool = false,
    length: u3,
    op: Opcode,
};

const map = entries: {
    var entries: [register_count]u32 = undefined;
    for (&entries, 0..) |*address, i| address.* = @intCast(i * register_words);
    break :entries entries;
};

pub fn Engine(comptime Driver: type) type {
    return struct {
        const Self = @This();
        const bus = Driver.bus;

        ctx: Driver.CallContext,

        pub fn init(ctx: Driver.CallContext) core.Error!Self {
            const self: Self = .{ .ctx = ctx };
            for (map, 0..) |address, i| {
                bus.write(.memory_map, i, address);
            }
            bus.write(.pka_length, 0, 256);
            bus.write(.pka_length, 1, register_words * 32);
            // SVD CC_PKA.N_NP_T0_T1_ADDR: N, NP, T0 and T1 each occupy five bits.
            bus.write(.pka_special, 0, (1 << 5) | (30 << 10) | (31 << 15));
            try self.load(0, &words(modulus));
            try self.load(1, &barrett_tag);
            try self.load(2, &words(~@as(u256, 0)));
            try self.load(b_reg, &curve_b);
            return self;
        }

        pub fn load(self: Self, dest: Register, value: []const u32) core.Error!void {
            try self.ctx.wait_opcode(Driver.pka_done);
            // Opcodes can swap the mappings of the destination and a temporary
            // (TF-M cc3xx_pka.c, opcode_construct and register read/write).
            bus.write(.sram_waddr, 0, bus.read(.memory_map, dest));
            for (value) |word| {
                bus.write(.sram_wdata, 0, word);
            }
            for (value.len..register_words) |_| {
                bus.write(.sram_wdata, 0, 0);
            }
        }

        pub fn read(self: Self, src: Register) core.Error!Word {
            try self.ctx.wait_opcode(Driver.pka_done);
            bus.write(.sram_raddr, 0, bus.read(.memory_map, src));
            var value: Word = undefined;
            for (&value) |*word| {
                word.* = bus.read(.sram_rdata, 0);
            }
            return value;
        }

        fn pipe_ready() core.Poll {
            return if (bus.read(.pka_pipe, 0) & 1 != 0) .ready else .pending;
        }

        pub fn issue(self: Self, op: Opcode, out: Register, left: Register, right: Register) core.Error!void {
            try self.ctx.wait_opcode(pipe_ready);
            const instruction: Instruction = .{
                .out = out,
                .left = left,
                .right = right,
                .length = if (op == .mul) 0 else 1,
                .op = op,
            };
            bus.write(.opcode, 0, @bitCast(instruction));
            try self.ctx.wait_opcode(Driver.pka_done);
        }

        pub fn add(self: Self, out: Register, left: Register, right: Register) core.Error!void {
            try self.issue(.add, out, left, right);
        }

        pub fn sub(self: Self, out: Register, left: Register, right: Register) core.Error!void {
            try self.issue(.sub, out, left, right);
        }

        pub fn mul(self: Self, out: Register, left: Register, right: Register) core.Error!void {
            try self.issue(.mul, out, left, right);
            try self.issue(.mask, out, out, 2);
        }

        pub fn triple(self: Self, out: Register, src: Register, scratch: Register) core.Error!void {
            try self.add(scratch, src, src);
            try self.add(out, scratch, src);
        }
    };
}

test "cc310 pka: P-256 Barrett tag matches the leading words of calc_Np" {
    const actual: u96 = @as(u96, barrett_tag[2]) << 64 | @as(u96, barrett_tag[1]) << 32 | barrett_tag[0];
    const expected: u96 = @intCast((@as(u328, 1) << (256 + 71)) / modulus);
    try @import("std").testing.expectEqual(expected, actual);
}
