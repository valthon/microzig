const std = @import("std");
const mz = @import("microzig");
const hal = @import("../hal.zig");
const gpio = mz.chip.peripherals.GPIO;

pub const Port = enum(u2) { a, b, c, d };

/// IADC uses allocation slot 0. Ports C and D share one analog bus
/// (EFR32xG24 RM §24.3.12.2).
pub const AnalogBus = enum { AEVEN0, AODD0, BEVEN0, BODD0, CDEVEN0, CDODD0 };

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

    pub const Pull = enum { up, down };

    pub fn input_pull(comptime self: Pin, comptime pull: Pull) void {
        self.put(pull == .up);
        self.set_mode(.INPUTPULL);
    }

    /// RM Table 24.1: DOUT selects the pull direction or enables the filter.
    pub fn filtered_input(comptime self: Pin, comptime pull: ?Pull) void {
        self.put(if (pull) |direction| direction == .up else true);
        self.set_mode(if (pull != null) .INPUTPULLFILTER else .INPUT);
    }

    /// A high latch releases the line. Set the latch before enabling the pad
    /// driver (EFR32xG24 RM Table 24.1).
    pub fn wired_and(comptime self: Pin, released: bool, comptime pull_up: bool, comptime filter: bool) void {
        self.put(released);
        self.set_mode(if (pull_up)
            if (filter) .WIREDANDPULLUPFILTER else .WIREDANDPULLUP
        else if (filter) .WIREDANDFILTER else .WIREDAND);
    }

    pub fn disable(comptime self: Pin) void {
        self.set_mode(.DISABLED);
        // A high DOUT enables a pull-up even in DISABLED (RM Table 24.1).
        self.put(false);
    }

    pub fn analog_bus(comptime self: Pin) AnalogBus {
        self.validate();
        const even = self.index % 2 == 0;
        return switch (self.port) {
            .a => if (even) .AEVEN0 else .AODD0,
            .b => if (even) .BEVEN0 else .BODD0,
            .c, .d => if (even) .CDEVEN0 else .CDODD0,
        };
    }

    /// The IADC must be disabled when granting or releasing the allocation.
    /// On release the pad stays disabled.
    pub fn analog(comptime self: Pin, comptime allocated: bool) void {
        if (allocated) self.disable();
        const cs = mz.interrupt.enter_critical_section();
        defer cs.leave();
        const register = switch (self.port) {
            .a => &gpio.ABUSALLOC,
            .b => &gpio.BBUSALLOC,
            .c, .d => &gpio.CDBUSALLOC,
        };
        register.modify_one(@tagName(self.analog_bus()), if (allocated) .ADC0 else .TRISTATE);
    }

    /// Applies to all pads in the port using normal port control (RM §24.3.3).
    pub fn set_slew_rate(comptime self: Pin, rate: u3) void {
        self.validate();
        const cs = mz.interrupt.enter_critical_section();
        defer cs.leave();
        @field(gpio.*, port_name(self.port)).CTRL.modify_one("SLEWRATE", @fromBackingInt(rate));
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
