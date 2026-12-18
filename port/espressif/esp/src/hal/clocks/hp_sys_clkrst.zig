//! Integer CPU, memory, system and APB clock tree for ESP HP cores.
const std = @import("std");

pub const Source = enum(u2) { xtal, cpll, rc_fast, pll_f240m };
pub const SysParent = enum { cpu, mem };
pub const Frequencies = struct { cpu: u32, mem: u32, sys: u32, apb: u32 };
pub const Dividers = struct {
    cpu: u16 = 1,
    mem: u16 = 1,
    sys: u16 = 1,
    apb: u16 = 1,

    pub fn validate(self: Dividers) error{InvalidDivider}!void {
        if (self.cpu == 0 or self.cpu > 255 or self.mem == 0 or self.mem > 2 or
            self.sys == 0 or self.sys > 256 or self.apb == 0 or self.apb > 256)
            return error.InvalidDivider;
    }
};

pub const Readback = struct {
    cpu_minus_one: u8,
    mem_minus_one: u1,
    sys_minus_one: u8,
    apb_minus_one: u8,

    pub fn decode(self: Readback, source_hz: u32, sys_parent: SysParent) Frequencies {
        const cpu = source_hz / (@as(u16, self.cpu_minus_one) + 1);
        const mem = cpu / (@as(u16, self.mem_minus_one) + 1);
        const sys = (if (sys_parent == .cpu) cpu else mem) / (@as(u16, self.sys_minus_one) + 1);
        return .{ .cpu = cpu, .mem = mem, .sys = sys, .apb = sys / (@as(u16, self.apb_minus_one) + 1) };
    }
};

pub const Config = struct {
    source: Source,
    dividers: Dividers = .{},

    pub fn validate(self: Config, xtal_hz: u32, cpll_configs: []const Config) error{ InvalidDivider, UnsupportedRate }!void {
        try self.dividers.validate();
        const d = self.dividers;
        if (self.source == .xtal and xtal_hz % d.cpu == 0 and d.mem == 1 and d.sys == 1 and d.apb == 1)
            return;
        for (cpll_configs) |config| {
            if (std.meta.eql(self, config)) return;
        }
        return error.UnsupportedRate;
    }

    pub fn encode(self: Config) Readback {
        return .{
            .cpu_minus_one = @intCast(self.dividers.cpu - 1),
            .mem_minus_one = @intCast(self.dividers.mem - 1),
            .sys_minus_one = @intCast(self.dividers.sys - 1),
            .apb_minus_one = @intCast(self.dividers.apb - 1),
        };
    }
};

pub const ModuleGate = struct {
    register: *volatile u32,
    enable_bits: u32,
    reset_bits: u32,

    pub fn enable(gate: ModuleGate, comptime shared: type, comptime interrupt: type) void {
        shared.guarded_update(interrupt, shared.VolatileWord{ .ptr = gate.register }, 0, gate.enable_bits);
    }

    pub fn reset(gate: ModuleGate, comptime shared: type, comptime interrupt: type) void {
        const cs = interrupt.enter_critical_section();
        defer cs.leave();
        const word = shared.VolatileWord{ .ptr = gate.register };
        word.write(word.read() | gate.reset_bits);
        word.write(word.read() & ~gate.reset_bits);
    }
};

pub fn wait_for_update(root_clk: anytype, comptime status_field: []const u8, limit: u32) error{ClockUpdateTimeout}!u32 {
    for (0..limit) |poll| {
        if (@field(root_clk.read(), status_field) == 0) return @intCast(poll + 1);
    }
    return error.ClockUpdateTimeout;
}
