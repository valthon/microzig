const mz = @import("microzig");
const hal = @import("../hal.zig");
pub const reset_cause_bits = @import("reset_causes.zig").decode;
const voltage_limits = @import("voltage_limits.zig");
const p = mz.chip.peripherals;

pub const Supply = enum { external_dvdd, dcdc };
pub const reset_deadline_us = 1000;
pub const scale_up_us = 32;
pub const scale_down_us = 172;
// RM §1.2 calls for writing reserved bits at their reset values. For the
// fields listed as reserved in §12.5.15, use the device header's reset word.
pub const reset_control_mask = hal.field_mask(&p.EMU.RSTCTRL, &.{
    "WDOG0RMODE", "SYSRMODE", "LOCKUPRMODE", "AVDDBODRMODE", "IOVDD0BODRMODE", "DECBODRMODE",
});
pub const reset_control_word = 0x60002 | @as(u32, @bitCast(hal.register_value(&p.EMU.RSTCTRL, .{
    .WDOG0RMODE = .ENABLED,
    .SYSRMODE = .ENABLED,
    .DECBODRMODE = .ENABLED,
})));

// RM §12.5.11: EM23VSCALE resets to VSCALE2 and the other fields to zero.
pub const control_defaults = hal.register_value(&p.EMU.CTRL, .{ .EM23VSCALE = .VSCALE2 });

// Cortex-M33 Technical Reference Manual, AIRCR register (VECTKEY).
const aircr_write_key = 0x05fa;
const voltage_done = hal.field_mask(&p.EMU.IF, &.{"VSCALEDONE"});

pub var reset_cause: u32 = 0;

pub fn read_reset_cause() u32 {
    return p.EMU.RSTCAUSE.raw | hal.security.secure_alias(&p.EMU.RSTCAUSE).raw;
}

pub fn ensure_reset(cause: u32) void {
    if (reset_cause_bits(cause) != 0) return;
    p.EMU.LOCK.write(.{ .LOCKKEY = .UNLOCK });
    hal.security.secure_alias(&p.EMU.LOCK).write(.{ .LOCKKEY = .UNLOCK });
    hal.write_alias_bits(&p.EMU.RSTCTRL, .set, &.{"SYSRMODE"});
    hal.write_alias_bits(hal.security.secure_alias(&p.EMU.RSTCTRL), .set, &.{"SYSRMODE"});
    request_reset();
}

pub fn request_reset() noreturn {
    const aircr = &mz.cpu.peripherals.scb.AIRCR;
    asm volatile ("dsb" ::: .{ .memory = true });
    aircr.write(hal.register_value(aircr, .{ .VECTKEY = aircr_write_key, .SYSRESETREQ = 1 }));
    asm volatile ("dsb" ::: .{ .memory = true });
    // Software limit. RM §12.3.11 gives no SYSRESETREQ latency.
    const deadline = hal.clocks.deadline(reset_deadline_us, 78);
    for (0..deadline.budget) |_| {
        if (deadline.expired()) break;
    }
    @panic("System reset request timed out");
}

pub fn init_voltage() void {
    p.EMU.LOCK.write(.{ .LOCKKEY = .UNLOCK });
    if (p.EMU.STATUS.read().VSCALE != .VSCALE2) set_voltage(.high);
}

pub const Voltage = enum { low, high };

fn low_voltage_clock_rate(source: anytype) ?u32 {
    return switch (source) {
        .FSRCO => 21_200_000, // DS Table 4.28 maximum.
        .HFXO => hal.board_options.hfxo_hz,
        // The live rate of other mux sources cannot be inferred from the
        // board's clock plan. In particular, HFRCODPLL can overshoot.
        else => null,
    };
}

pub fn set_voltage(voltage: Voltage) void {
    const cs = mz.interrupt.enter_critical_section();
    defer cs.leave();

    if (voltage == .low) {
        const cmu = p.CMU;
        const sysclk = low_voltage_clock_rate(cmu.SYSCLKCTRL.read().CLKSEL);
        const em01a = low_voltage_clock_rate(cmu.EM01GRPACLKCTRL.read().CLKSEL);
        const em01c = low_voltage_clock_rate(cmu.EM01GRPCCLKCTRL.read().CLKSEL);
        const flash_has_wait_state = p.MSC.READCTRL.read().MODE != .WS0;
        if (!voltage_limits.allows_low(sysclk, em01a, em01c, flash_has_wait_state))
            @panic("Cannot lower to VSCALE1: check SYSCLK, EM01 clocks and flash wait states");
    }

    // DS Table 4.12 gives typical ramp times. Allow eight times those
    // times at up to 40 MHz when lowering, or 22 MHz at startup.
    const attempts: u32 = 8 * (if (voltage == .high) 22 * @as(u32, scale_up_us) else 40 * scale_down_us);
    const command = switch (voltage) {
        .high => comptime hal.field_mask(&p.EMU.CMD, &.{"EM01VSCALE2"}),
        .low => comptime hal.field_mask(&p.EMU.CMD, &.{"EM01VSCALE1"}),
    };
    var remaining = attempts;
    const done = asm volatile (
        \\ str %[flag], [%[clear]]
        \\ str %[command], [%[cmd]]
        \\ 1:
        \\ ldr %[status], [%[flags]]
        \\ tst %[status], %[flag]
        \\ bne 2f
        \\ subs %[left], #1
        \\ bne 1b
        \\ 2:
        : [status] "=&r" (-> u32),
          [left] "+&r" (remaining),
        : [flag] "r" (voltage_done),
          [clear] "r" (@intFromPtr(&p.EMU.IF) + @backingInt(hal.RegisterAlias.clear)),
          [cmd] "r" (&p.EMU.CMD),
          [command] "r" (command),
          [flags] "r" (&p.EMU.IF),
        : .{ .memory = true, .apsr = true });
    if (done & voltage_done == 0) @panic("Voltage scaling timed out");
}

pub fn init(cause: u32, em2_debug: bool, comptime supply: Supply) void {
    reset_cause = cause;
    const cmd = &p.EMU.CMD;
    cmd.write(hal.register_value(cmd, .{ .RSTCAUSECLR = 1 }));
    var ctrl = control_defaults;
    ctrl.EM2DBGEN = @fromBackingInt(@intFromBool(em2_debug));
    p.EMU.CTRL.write(ctrl);
    p.EMU.RSTCTRL.write_raw(reset_control_word);
    if (supply != .external_dvdd) @compileError("EFR32MG24 DC-DC converter is not supported yet");
}
