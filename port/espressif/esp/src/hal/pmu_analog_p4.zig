//! ESP-IDF v6.1.1 esp_hal_regi2c/esp32p4/regi2c_impl.c.
const microzig = @import("microzig");
const p = microzig.chip.peripherals;
const regs = p.LP_I2C_ANA_MST;
const gate = &p.LP_PERI.CLK_EN;
pub const Error = error{AnalogI2cTimeout};
const Slave = enum(u8) { cpll = 0x67, bias = 0x6a, mpll = 0x63 };

pub const Bus = struct {
    clock: u1,
    select1: u24,
    select2: u24,

    // Caller holds the interrupt mask from begin through end.
    pub fn begin() Bus {
        const clock = gate.read().CK_EN_LP_I2CMST;
        gate.modify(.{ .CK_EN_LP_I2CMST = 1 });
        return .{
            .clock = clock,
            .select1 = regs.ANA_CONF1.read().ANA_CONF1,
            .select2 = regs.ANA_CONF2.read().ANA_CONF2,
        };
    }

    pub fn end(bus: Bus) void {
        regs.ANA_CONF1.modify(.{ .ANA_CONF1 = bus.select1 });
        regs.ANA_CONF2.modify(.{ .ANA_CONF2 = bus.select2 });
        gate.modify(.{ .CK_EN_LP_I2CMST = bus.clock });
    }
};

pub fn read(slave: Slave, register: u8) Error!u8 {
    try transfer(slave, register, null);
    return @truncate(regs.I2C0_CTRL.read().I2C0_CTRL >> 16);
}

pub fn write(slave: Slave, register: u8, value: u8) Error!void {
    try transfer(slave, register, value);
}

pub fn write_mask(slave: Slave, register: u8, mask: u8, value: u8) Error!void {
    try write(slave, register, ((try read(slave, register)) & ~mask) | (value & mask));
}

fn transfer(slave: Slave, register: u8, value: ?u8) Error!void {
    try wait_idle();
    regs.ANA_CONF1.modify(.{ .ANA_CONF1 = 0 });
    regs.ANA_CONF2.modify(.{ .ANA_CONF2 = @as(u24, 1) << switch (slave) {
        .cpll => 11,
        .bias => 12,
        .mpll => 9,
    } });
    const word = @as(u25, @backingInt(slave)) |
        (@as(u25, register) << 8) |
        (@as(u25, value orelse 0) << 16) |
        (@as(u25, @intFromBool(value != null)) << 24);
    regs.I2C0_CTRL.write_raw(word);
    try wait_idle();
}

fn wait_idle() Error!void {
    for (0..100_000) |_| {
        if (regs.I2C0_CTRL.read().I2C0_BUSY == 0) return;
    }
    return error.AnalogI2cTimeout;
}
