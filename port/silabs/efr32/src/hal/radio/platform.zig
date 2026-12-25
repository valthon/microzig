// Silicon Labs SDK 2026.12.0 platform ABI for the xG24 LLVM RAIL library.
const mz = @import("microzig");
const hal = @import("../../hal.zig");
const p = mz.chip.peripherals;
const irq = mz.cpu.interrupt;

// SDK common/inc/sl_core.h uses BASEPRI level 3 in atomic sections.
const atomic_priority = 3;
const priority_bits = mz.chip.properties.interrupt_priority_bits.?;
const atomic_basepri = atomic_priority << (8 - priority_bits);

pub const Options = struct {
    priority: irq.Priority = @fromBackingInt(atomic_priority),
    /// Called in the vector after the RAIL handler, with its elapsed DWT cycles.
    interrupt_sample: ?*const fn (u32) void = null,
};

pub const AtomicSection = struct {
    previous: u32,

    pub fn leave(self: AtomicSection) void {
        exit_atomic(self.previous);
    }
};

pub fn mask_interrupts() AtomicSection {
    return .{ .previous = enter_atomic() };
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
        @field(vectors, name) = .{ .c = if (options.interrupt_sample) |sample| struct {
            fn measure() callconv(.c) void {
                const start = hal.clocks.cycles();
                line[1]();
                sample(hal.clocks.cycles() -% start);
            }
        }.measure else line[1] };
    }
}

pub fn init(comptime options: Options) void {
    if (comptime @backingInt(options.priority) < atomic_priority)
        @compileError("RAIL interrupt priority must be masked by the SDK BASEPRI level");
    if (hal.board_options.hfxo_hz != 39_000_000 or hal.clocks.rates.rhclk != 39_000_000 or
        hal.clocks.selected.config.sysclk == .fsrco)
        @compileError("RAIL requires the 39 MHz HFXO and radio clock");

    comptime {
        @export(&clock_enable, .{ .name = "CMU_ClockEnable" });
        @export(&enter_atomic, .{ .name = "CORE_EnterAtomic" });
        @export(&exit_atomic, .{ .name = "CORE_ExitAtomic" });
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
    inline for (lines) |line| irq.set_priority(line[0], options.priority);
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

fn enter_atomic() callconv(.c) u32 {
    return asm volatile ("mrs %[previous], basepri\nmsr basepri_max, %[threshold]"
        : [previous] "=&r" (-> u32),
        : [threshold] "r" (@as(u32, atomic_basepri)),
        : .{ .memory = true });
}

fn exit_atomic(previous: u32) callconv(.c) void {
    asm volatile ("msr basepri, %[previous]\nisb"
        :
        : [previous] "r" (previous),
        : .{ .memory = true });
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
