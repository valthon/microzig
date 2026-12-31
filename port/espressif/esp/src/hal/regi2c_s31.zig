//! S31 analog bus transactions, following ESP-IDF regi2c_impl.c.
const microzig = @import("microzig");
const clocks = @import("clocks/esp32_s31.zig");
const p = microzig.chip.peripherals;
const analog = p.I2C_ANA_MST;
const Control = @TypeOf(&analog.I2C0_CTRL);

pub const Block = enum(u8) { mpll = 0x0b, sar1 = 0x10, sar2 = 0x11, ulp = 0x61 };

// Also called during PSRAM startup. The bootloader has mapped flash and
// PSRAM initialization leaves that mapping active.
pub fn update(comptime block: Block, address: u8, mask: u8, value: u8) error{AnalogTimeout}!void {
    _ = try transfer(block, address, mask, value);
}

pub fn read(comptime block: Block, address: u8) error{AnalogTimeout}!u8 {
    return transfer(block, address, 0, 0);
}

/// Returns the previous register value. An empty mask only reads.
fn transfer(comptime block: Block, address: u8, mask: u8, value: u8) error{AnalogTimeout}!u8 {
    @import("primary_guard.zig").require_primary();
    const cs = microzig.interrupt.enter_critical_section();
    defer cs.leave();
    const gate = &p.MODEM_LPCON.CLK_CONF;
    const opened = clocks.open_gate(gate, "CLK_I2C_MST_EN");
    defer clocks.release_gate(gate, "CLK_I2C_MST_EN", opened);
    const previous = analog.ANA_CONF1.read();
    defer analog.ANA_CONF1.write(previous);

    const select = analog.ANA_CONF2.read();
    const master0 = switch (block) {
        .mpll => select.MPLL_MST_SEL,
        .sar1 => select.SAR_MASTER_MST_SEL,
        .sar2 => select.SAR_SLAVE_MST_SEL,
        .ulp => select.ULP_MST_SEL,
    };
    const read_bit = switch (block) {
        .mpll => 14,
        .sar1 => 9,
        .sar2 => 10,
        .ulp => 8,
    };
    const reg = if (master0 != 0) &analog.I2C0_CTRL else @as(Control, @ptrCast(&analog.I2C1_CTRL));
    try wait_idle(reg);
    analog.ANA_CONF1.write(.{ .READ_MASK = ~(@as(u24, 1) << read_bit) });
    reg.write(.{ .SLAVE_ID = @backingInt(block), .REGISTER = address, .DATA = 0, .WRITE = 0, .BUSY = 0 });
    try wait_idle(reg);
    const old = reg.read().DATA;
    if (mask == 0) return old;
    reg.write(.{ .SLAVE_ID = @backingInt(block), .REGISTER = address, .DATA = (old & ~mask) | (value & mask), .WRITE = 1, .BUSY = 0 });
    try wait_idle(reg);
    return old;
}

fn wait_idle(reg: Control) error{AnalogTimeout}!void {
    for (0..4096) |_| {
        if (reg.read().BUSY == 0) return;
    }
    return error.AnalogTimeout;
}
