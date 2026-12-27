// Silicon Labs SDK 2026.12.0 platform ABI for the xG24 LLVM RAIL library.
const mz = @import("microzig");
const hal = @import("../../hal.zig");
const p = mz.chip.peripherals;
const irq = mz.cpu.interrupt;

/// Need the library: `link_rail_msla` in the port's build.zig.
pub const rail = @import("rail.zig");
pub const rail_calls = @import("rail_calls.zig");
/// The driver behind `hal.ieee802154`, for a self-test that gives it calls of
/// its own to inject faults.
pub const ieee802154 = @import("ieee802154.zig");

const atomic = hal.atomic;
pub const AtomicSection = atomic.Section;
pub const mask_interrupts = atomic.mask_interrupts;

/// The radio's driver compares `hal.time` with RAIL's clock, which counts the crystal.
pub fn require_crystal_time() void {
    if (hal.options.time_base != .timer1 or hal.clocks.selected.config.em01a == .fsrco)
        @compileError("The radio's driver needs HAL_Options.time_base = .timer1 on a clock plan whose em01a is not .fsrco");
}

pub const Options = struct {
    priority: irq.Priority = atomic.priority,
    /// Called in the vector after the RAIL handler, with its elapsed DWT cycles.
    interrupt_sample: ?*const fn (u32) void = null,
};

/// RAIL's interrupt waits for a mask or a higher priority to end.
pub fn interrupt_pending() bool {
    inline for (lines) |line| {
        if (irq.is_enabled(line[0]) and irq.is_pending(line[0])) return true;
    }
    return false;
}

/// The running handler has a higher priority than RAIL's, so it can come into a
/// callback. One above the mask is among them: the mask is never below RAIL's priority.
pub fn outranks_radio() bool {
    const first_interrupt = 16;
    const first_settable = 4;
    const active: u32 = asm volatile ("mrs %[active], ipsr"
        : [active] "=r" (-> u32),
    );
    if (active == 0) return false;
    if (active < first_settable) return true;
    const peripherals = mz.cpu.peripherals;
    const priority = if (active < first_interrupt)
        peripherals.scb.SHPR[active - first_settable]
    else
        peripherals.nvic.IPR[active - first_interrupt];
    return priority < peripherals.nvic.IPR[@backingInt(@as(mz.cpu.Interrupt, lines[0][0]))];
}

const lines = .{
    .{ .AGC, &AGC_IRQHandler },
    .{ .BUFC, &BUFC_IRQHandler },
    .{ .FRC_PRI, &FRC_PRI_IRQHandler },
    .{ .FRC, &FRC_IRQHandler },
    .{ .MODEM, &MODEM_IRQHandler },
    .{ .PROTIMER, &PROTIMER_IRQHandler },
    .{ .RAC_RSM, &RAC_RSM_IRQHandler },
    .{ .RAC_SEQ, &RAC_SEQ_IRQHandler },
    .{ .SYNTH, &SYNTH_IRQHandler },
    .{ .RFECA0, &RFECA0_IRQHandler },
    .{ .RFECA1, &RFECA1_IRQHandler },
    .{ .HOSTMAILBOX, &HOSTMAILBOX_IRQHandler },
    .{ .SYSRTC_SEQ, &SYSRTC_SEQ_IRQHandler },
    .{ .EMUDG, &EMUDG_IRQHandler },
};

extern fn AGC_IRQHandler() void;
extern fn BUFC_IRQHandler() void;
extern fn FRC_PRI_IRQHandler() void;
extern fn FRC_IRQHandler() void;
extern fn MODEM_IRQHandler() void;
extern fn PROTIMER_IRQHandler() void;
extern fn RAC_RSM_IRQHandler() void;
extern fn RAC_SEQ_IRQHandler() void;
extern fn SYNTH_IRQHandler() void;
extern fn RFECA0_IRQHandler() void;
extern fn RFECA1_IRQHandler() void;
extern fn HOSTMAILBOX_IRQHandler() void;
extern fn SYSRTC_SEQ_IRQHandler() void;
extern fn EMUDG_IRQHandler() void;

pub fn install_vectors(vectors: *mz.InterruptOptions, comptime options: Options) void {
    inline for (lines) |line| {
        const name = @tagName(@as(mz.cpu.Interrupt, line[0]));
        if (@field(mz.options.interrupts, name) != null)
            @compileError("Interrupt " ++ name ++ " belongs to RAIL");
        const handler = if (options.interrupt_sample) |sample| struct {
            fn measure() callconv(.c) void {
                const start = hal.clocks.cycles();
                line[1]();
                sample(hal.clocks.cycles() -% start);
            }
        }.measure else line[1];
        @field(vectors, name) = .{ .c = if (hal.options.bluetooth != null) struct {
            fn handle() callconv(.c) void {
                hal.ble.radio_interrupt(handler);
            }
        }.handle else handler };
    }
}

pub fn init(comptime options: Options) void {
    if (comptime @backingInt(options.priority) < atomic.level)
        @compileError("RAIL interrupt priority must be masked by the SDK BASEPRI level");
    if (hal.board_options.hfxo_hz != 39_000_000 or hal.clocks.rates.rhclk != 39_000_000 or
        hal.clocks.selected.config.sysclk == .fsrco)
        @compileError("RAIL requires the 39 MHz HFXO and radio clock");

    comptime {
        @export(&clock_enable, .{ .name = "CMU_ClockEnable" });
        @export(&atomic.enter, .{ .name = "CORE_EnterAtomic" });
        @export(&atomic.exit, .{ .name = "CORE_ExitAtomic" });
        @export(&enter_critical, .{ .name = "CORE_EnterCritical" });
        @export(&exit_critical, .{ .name = "CORE_ExitCritical" });
        @export(&dcdc_timeout, .{ .name = "EMU_DCDCSetPFMXTimeoutMaxCtrl" });
        @export(&chip_revision, .{ .name = "SYSTEM_ChipRevisionGet" });
        @export(&hfrco_clock, .{ .name = "SystemHFRCODPLLClockGet" });
        @export(&hfxo_clock, .{ .name = "SystemHFXOClockGet" });
        @export(&system_clock, .{ .name = "SystemSYSCLKGet" });
        @export(&gpio_set, .{ .name = "sl_gpio_set_pin" });
        @export(&gpio_clear, .{ .name = "sl_gpio_clear_pin" });
    }
    // RAIL controls when each of its lines is enabled.
    set_priorities(options.priority);
}

pub inline fn set_priorities(priority: irq.Priority) void {
    inline for (lines) |line| irq.set_priority(line[0], priority);
}

pub fn disable_lines() void {
    inline for (lines) |line| irq.disable(line[0]);
}

/// What the Bluetooth link layer calls beyond the functions of RAIL.
pub fn export_bluetooth_functions() void {
    comptime {
        @export(&unique_id, .{ .name = "SYSTEM_GetUnique" });
    }
}

/// The factory EUI-64 (SDK em_system.c).
fn unique_id() callconv(.c) u64 {
    const high: u32 = @bitCast(p.DEVINFO.EUI64H.read());
    const low: u32 = @bitCast(p.DEVINFO.EUI64L.read());
    return @as(u64, high) << 32 | low;
}

// SDK emlib/inc/em_cmu.h encodes the enable register above the low five bits.
fn clock_enable(clock: c_uint, enable: bool) callconv(.c) void {
    const action: hal.RegisterAlias = if (enable) .set else .clear;
    const bit: u5 = @truncate(clock);
    const mask = @as(u32, 1) << bit;
    switch (clock >> 5) {
        1 => hal.write_alias(&p.CMU.CLKEN0, action, mask),
        2 => hal.write_alias(&p.CMU.CLKEN1, action, mask),
        else => @panic("RAIL requested an invalid CMU clock gate"),
    }
}

fn enter_critical() callconv(.c) u32 {
    return asm volatile ("mrs %[previous], primask\ncpsid i"
        : [previous] "=r" (-> u32),
        :
        : .{ .memory = true });
}

fn exit_critical(previous: u32) callconv(.c) void {
    if (previous == 0) asm volatile ("cpsie i\nisb" ::: .{ .memory = true });
}

fn dcdc_timeout(value: c_uint) callconv(.c) void {
    // SDK em_emu.c changes PFMXCTRL, preserving the clock and lock state.
    // RM §12.7.5 and §12.7.9–11. Clocking it does not enable switching.
    const cs = mz.interrupt.enter_critical_section();
    defer cs.leave();
    const clock_was_on = @backingInt(p.CMU.CLKEN0.read().DCDC) != 0;
    hal.write_alias_bits(&p.CMU.CLKEN0, .set, &.{"DCDC"});
    defer if (!clock_was_on) hal.write_alias_bits(&p.CMU.CLKEN0, .clear, &.{"DCDC"});
    const locked = p.DCDC.LOCKSTATUS.read().LOCK == .LOCKED;
    p.DCDC.LOCK.write(hal.register_value(&p.DCDC.LOCK, .{ .LOCKKEY = 0xabcd }));
    defer if (locked) p.DCDC.LOCK.write_raw(0);
    hal.clocks.wait_or_panic(
        &p.DCDC.SYNCBUSY,
        hal.field_mask(&p.DCDC.SYNCBUSY, &.{"PFMXCTRL"}),
        0,
        hal.clocks.deadline(1000, 78),
        "RAIL DCDC timeout register synchronization",
    );
    p.DCDC.PFMXCTRL.modify_one("IPKTMAXCTRL", @fromBackingInt(@as(u5, @truncate(value))));
}

const ChipRevision = extern struct { minor: u8, major: u8, family: u8 };

fn chip_revision(out: *ChipRevision) callconv(.c) void {
    hal.write_alias_bits(&p.CMU.CLKEN0, .set, &.{"SYSCFG"});
    const revision = p.SYSCFG.CHIPREV.read();
    out.* = .{ .minor = @backingInt(revision.MINOR), .major = @backingInt(revision.MAJOR), .family = @backingInt(revision.FAMILY) };
}

fn hfrco_clock() callconv(.c) u32 {
    // SDK system_efr32mg24.c initializes the cached rate to 19 MHz.
    const dpll = hal.clocks.selected.dpll orelse return 19_000_000;
    return @intCast(@as(u64, hal.board_options.hfxo_hz) * (1 + @as(u32, dpll.n)) / (1 + @as(u32, dpll.m)));
}

fn hfxo_clock() callconv(.c) u32 {
    return hal.board_options.hfxo_hz;
}

fn system_clock() callconv(.c) u32 {
    return switch (p.CMU.SYSCLKCTRL.read().CLKSEL) {
        .HFRCODPLL => hfrco_clock(),
        .HFXO => hfxo_clock(),
        .FSRCO => 20_000_000, // DS Table 4.28 nominal rate, as in the SDK.
        else => @panic("RAIL requested the rate of an unsupported SYSCLK source"),
    };
}

const GPIO = extern struct { port: u8, pin: u8 };

fn gpio_set(gpio: ?*const GPIO) callconv(.c) u32 {
    return write_gpio(gpio, true);
}

fn gpio_clear(gpio: ?*const GPIO) callconv(.c) u32 {
    return write_gpio(gpio, false);
}

fn write_gpio(gpio: ?*const GPIO, high: bool) u32 {
    const pin = gpio orelse return 0x22; // SL_STATUS_NULL_POINTER
    if (pin.port > @backingInt(hal.gpio.Port.d)) return 0x21; // SL_STATUS_INVALID_PARAMETER
    if (!hal.gpio.try_put(@fromBackingInt(@as(u2, @intCast(pin.port))), pin.pin, high)) return 0x21;
    return 0; // SL_STATUS_OK
}

extern fn sl_rail_is_initialized(handle: *anyopaque) bool;

pub fn is_initialized() bool {
    // SDK sl_rail_types.h: SL_RAIL_EFR32_HANDLE names the chip's radio.
    return sl_rail_is_initialized(@ptrFromInt(0xffff_ffff));
}
