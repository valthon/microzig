const std = @import("std");
const mz = @import("microzig");
const hal = @import("../hal.zig");
const gpio = mz.chip.peripherals.GPIO;

pub const Port = enum(u2) { a, b, c, d };

pub const Pin = struct {
    port: Port,
    index: u4,

    pub fn validate(comptime self: Pin) void {
        if (comptime self.index >= port_width(self.port)) @compileError("Pin does not exist on EFR32MG24B220F1536IM48");
    }

    pub fn output(comptime self: Pin, initial: bool) void {
        self.put(initial);
        self.set_mode(.PUSHPULL);
    }

    pub fn input(comptime self: Pin) void {
        self.set_mode(.INPUT);
    }

    pub fn put(comptime self: Pin, high: bool) void {
        self.validate();
        const action: hal.RegisterAlias = if (high) .set else .clear;
        self.write_output_alias(action);
    }

    pub fn toggle(comptime self: Pin) void {
        self.validate();
        self.write_output_alias(.toggle);
    }

    pub fn get(comptime self: Pin) bool {
        self.validate();
        const input_bits = @backingInt(@field(gpio.*, port_name(self.port)).DIN.read().DIN);
        return input_bits & (@as(u32, 1) << self.index) != 0;
    }

    fn write_output_alias(comptime self: Pin, action: hal.RegisterAlias) void {
        write_output(self.port, self.index, action);
    }

    const Mode = @TypeOf(gpio.P0.MODEL.read().MODE0);

    fn set_mode(comptime self: Pin, comptime mode: Mode) void {
        self.validate();
        const cs = mz.interrupt.enter_critical_section();
        defer cs.leave();
        const registers = &@field(gpio.*, port_name(self.port));
        const reg = if (self.index < 8) &registers.MODEL else &registers.MODEH;
        const field = comptime std.fmt.comptimePrint("MODE{d}", .{self.index % 8});
        reg.modify_one(field, @field(@FieldType(@TypeOf(reg.*).underlying_type, field), @tagName(mode)));
    }
};

fn port_name(comptime port: Port) []const u8 {
    return switch (port) {
        .a => "P0",
        .b => "P1",
        .c => "P2",
        .d => "P3",
    };
}

fn port_width(port: Port) u5 {
    return switch (port) {
        .a, .c => 10,
        .b, .d => 6,
    };
}

/// Radio callbacks get port and pin numbers at runtime from the vendor ABI.
pub fn try_put(port: Port, index: u8, high: bool) bool {
    if (index >= port_width(port)) return false;
    switch (port) {
        inline else => |bank| write_output(bank, @intCast(index), if (high) .set else .clear),
    }
    return true;
}

inline fn write_output(comptime port: Port, index: u4, action: hal.RegisterAlias) void {
    const reg = &@field(gpio.*, port_name(port)).DOUT;
    const pin_mask = @as(u32, 1) << index;
    const value = hal.register_value(reg, .{ .DOUT = pin_mask });
    hal.write_alias(reg, action, @bitCast(value));
}
