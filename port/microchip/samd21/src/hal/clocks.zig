const std = @import("std");
const microzig = @import("microzig");
const clock = @import("clock_config.zig");
const clock_channels = @import("clock_channels.zig");
const startup = @import("startup.zig");
const time = @import("time.zig");
const watchdog = @import("watchdog.zig");
const calibration = @import("calibration.zig");

const p = microzig.chip.peripherals;
const cpu = microzig.cpu.peripherals;
const gclk = p.GCLK;
const sys = p.SYSCTRL;

pub const Config = clock.Config;
pub const config: Config = microzig.options.hal.clock orelse
    if (microzig.config.has_board and @hasDecl(microzig.board, "clock")) microzig.board.clock else .{};
pub const main_hz = config.nominal_hz();
pub const min_hz = config.minimum_hz();
pub const max_hz = config.maximum_hz();
pub const flash_wait_states = clock.wait_states(main_hz, config.min_supply_mv);

pub const Channel = @FieldType(@TypeOf(gclk.CLKCTRL.read()), "ID");
pub const Generator = @FieldType(@TypeOf(gclk.CLKCTRL.read()), "GEN");
pub const Source = @FieldType(@TypeOf(gclk.GENCTRL.read()), "SRC");
pub const Error = clock_channels.Error;

pub const Bus = enum {
    pac0,
    pm,
    sysctrl,
    gclk,
    wdt,
    rtc,
    eic,
    pac1,
    dsu,
    nvmctrl,
    port,
    dmac,
    usb,
    hmatrix,
    pac2,
    evsys,
    sercom0,
    sercom1,
    sercom2,
    sercom3,
    sercom4,
    sercom5,
    tcc0,
    tcc1,
    tcc2,
    tc3,
    tc4,
    tc5,
    adc,
    ac,
    dac,
    ptc,
    i2s,
};

pub fn enable_bus(comptime bus: Bus) void {
    set_bus(bus, 1);
}

pub fn disable_bus(comptime bus: Bus) void {
    set_bus(bus, 0);
}

fn set_bus(comptime bus: Bus, enabled: u1) void {
    const field = comptime blk: {
        const name = @tagName(bus);
        var buf: [name.len]u8 = undefined;
        _ = std.ascii.upperString(&buf, name);
        break :blk buf;
    };
    const cs = microzig.interrupt.enter_critical_section();
    defer cs.leave();
    const register = switch (bus) {
        .pac0, .pm, .sysctrl, .gclk, .wdt, .rtc, .eic => &p.PM.APBAMASK,
        .pac1, .dsu, .nvmctrl, .port, .dmac, .usb, .hmatrix => &p.PM.APBBMASK,
        else => &p.PM.APBCMASK,
    };
    register.modify_one(field ++ "_", enabled);
}

var channels: clock_channels.Channels = .{};

/// Written by startup alone.
var rtc_kept: bool = false;

/// Whether the RTC had its clock when startup looked, and has it again since. Another image, or a loss of power,
/// can have stopped its count otherwise.
pub fn rtc_kept_its_clock() bool {
    return rtc_kept;
}

/// Opens the gate of a peripheral and removes a write protection. An image that started without a reset
/// can inherit one (DS 11.6.2).
pub fn open_bus(comptime bus: Bus) void {
    {
        const cs = microzig.interrupt.enter_critical_section();
        defer cs.leave();
        switch (bus) {
            // Startup leaves the gate of PAC0 open.
            .wdt, .rtc, .eic => clear_protection(p.PAC0, protection_bit(@TypeOf(p.PM.APBAMASK.read()), bus)),
            .pac0, .pm, .sysctrl, .gclk, .pac1, .dsu, .nvmctrl, .port, .dmac, .usb, .hmatrix, .pac2 => @compileError("startup, or no driver, owns the protection of this bus"),
            else => {
                enable_bus(.pac2);
                defer disable_bus(.pac2);
                clear_protection(p.PAC2, protection_bit(@TypeOf(p.PM.APBCMASK.read()), bus));
            },
        }
    }
    enable_bus(bus);
}

/// A PAC has a peripheral at the same bit as the gates of its bridge (DS 11.6.2, 16.8.8, 16.8.10).
fn protection_bit(comptime Gates: type, comptime bus: Bus) u32 {
    const bit = comptime blk: {
        const name = @tagName(bus);
        var upper: [name.len]u8 = undefined;
        break :blk @bitOffsetOf(Gates, std.ascii.upperString(&upper, name) ++ "_");
    };
    return 1 << bit;
}

/// Open the peripheral's APB gate first. Shared channels stay connected until
/// the image has stopped all users (ER 1.5.1, DS 15.8.3).
pub fn connect(channel: Channel, generator: Generator) Error!void {
    const cs = microzig.interrupt.enter_critical_section();
    defer cs.leave();
    return channels.connect(ChannelRegisters{}, @backingInt(channel), @backingInt(generator));
}

/// Only the owner of a channel can disconnect it, after it has stopped the peripherals that use it: they
/// get the CPU clock for a moment. Close APB gates afterwards.
pub fn disconnect(channel: Channel) Error!void {
    const cs = microzig.interrupt.enter_critical_section();
    defer cs.leave();
    return channels.disconnect(ChannelRegisters{}, @backingInt(channel));
}

/// Connects the channel for good. Until the next power-up nothing changes it or its generator, not even the
/// GCLK reset in `hal.init` (DS 15.6.3.4 and 15.8.1).
pub fn lock(channel: Channel, generator: Generator) Error!void {
    try connect(channel, generator);
    const cs = microzig.interrupt.enter_critical_section();
    defer cs.leave();
    gclk.CLKCTRL.write(.{ .ID = channel, .GEN = generator, .CLKEN = 1, .WRTLOCK = 1 });
}

const ChannelRegisters = struct {
    pub fn idle(_: @This()) bool {
        return wait_for(.gclk_idle);
    }
    pub fn read(_: @This(), id: u6) clock_channels.State {
        select_id(&gclk.CLKCTRL, id);
        const control = gclk.CLKCTRL.read();
        return .{ .generator = @backingInt(control.GEN), .enabled = control.CLKEN != 0, .locked = control.WRTLOCK != 0 };
    }
    pub fn write(_: @This(), id: u6, generator: u4, enabled: bool) void {
        gclk.CLKCTRL.write(.{
            .ID = @fromBackingInt(id),
            .GEN = @fromBackingInt(generator),
            .CLKEN = @intFromBool(enabled),
            .WRTLOCK = 0,
        });
    }
    pub fn wait_off(registers: @This(), id: u6) bool {
        for (0..wait_limit) |_| {
            if (!registers.read(id).enabled) return true;
        }
        return false;
    }
};

/// Configure an image-owned generator before connecting any channels to it.
/// GCLK0 belongs to startup and GCLK2 to the watchdog, the RTC and the I2C time-outs. The generator
/// must run at `clock.min_generator_hz` or more: the time-outs here assume it. `ChannelLocked` if an
/// earlier image has locked the generator with other settings.
pub fn configure_generator(comptime generator: Generator, comptime source: Source, comptime divider: u8) Error!void {
    if (generator == .GCLK0 or generator == .GCLK2)
        @compileError("SAMD21 generator 0 and generator 2 are reserved");
    switch (source) {
        .OSCULP32K, .OSC32K, .XOSC32K => if (comptime clock.generator_hz(32_768, divider) < clock.min_generator_hz)
            @compileError("the SAMD21 generator would run too slowly for the time-outs of the HAL"),
        // The caller knows the rate of GCLKIN and GCLKGEN1. The others are fast enough.
        else => {},
    }
    const cs = microzig.interrupt.enter_critical_section();
    defer cs.leave();
    if (!wait_for(.gclk_idle)) return error.Timeout;
    gclk.GENDIV.write(.{ .ID = @backingInt(generator), .DIV = divider });
    if (!wait_for(.main_div)) return error.Timeout;
    write_generator(generator, source);
    if (!try generator_has(generator, source, divider)) return error.ChannelLocked;
}

/// Whether the generator runs with these settings.
pub fn generator_has(generator: Generator, source: Source, divider: u8) error{Timeout}!bool {
    const cs = microzig.interrupt.enter_critical_section();
    defer cs.leave();
    if (!wait_for(.main_sync)) return error.Timeout;
    select_id(&gclk.GENCTRL, @backingInt(generator));
    const control = gclk.GENCTRL.read();
    select_id(&gclk.GENDIV, @backingInt(generator));
    // DS 15.8.4. Zero divides by one as well.
    return control.SRC == source and control.GENEN != 0 and control.DIVSEL == .DIV1 and
        @max(gclk.GENDIV.read().DIV, 1) == @max(divider, 1);
}

fn write_generator(generator: Generator, source: Source) void {
    gclk.GENCTRL.write(.{
        .ID = @backingInt(generator),
        .SRC = source,
        .GENEN = 1,
        .IDC = 0,
        .DIVSEL = .DIV1,
        .OOV = 0,
        .OE = 0,
        .RUNSTDBY = 0,
    });
}

fn select_id(register: anytype, id: u8) void {
    // DS 15.6.4.1 requires a byte write to the little-endian ID lane.
    const byte: *volatile microzig.mmio.Mmio(packed struct(u8) { ID: u8 }) = @ptrCast(register);
    byte.write(.{ .ID = id });
}

const wait_limit = 100_000;

fn wait_for(comptime event: startup.Wait) bool {
    // DS Tables 37-52 and 37-57 give oscillator start times. This bound also
    // covers GCLK synchronization, at most six generator periods and three bus
    // periods (DS 14.3.1.8), to a generator of `clock.min_generator_hz`.
    for (0..wait_limit) |_| {
        if (switch (event) {
            .osc8m => sys.PCLKSR.read().OSC8MRDY != 0,
            .handoff_before, .handoff_after, .dfll_enable, .dfll_mul, .dfll_value => sys.PCLKSR.read().DFLLRDY != 0,
            .dmac_disabled => p.DMAC.CTRL.read().DMAENABLE == 0,
            .nvm_ready => p.NVMCTRL.INTFLAG.read().READY != 0,
            .apb_ready, .cpu_ready => p.PM.INTFLAG.read().CKRDY != 0,
            .gclk_reset => gclk.CTRL.read().SWRST == 0 and gclk.STATUS.read().SYNCBUSY == 0,
            else => gclk.STATUS.read().SYNCBUSY == 0,
        }) return true;
    }
    return false;
}

extern const _vector_table: u8;

pub const StartupRegisters = struct {
    pub fn mask_interrupts(_: @This()) void {
        microzig.interrupt.disable_interrupts();
    }
    pub fn stop_systick(_: @This()) void {
        cpu.systick.CTRL.write_raw(0);
    }
    pub fn clear_systick(_: @This()) void {
        cpu.systick.LOAD.write_raw(0);
        cpu.systick.VAL.write_raw(0);
        time.reset_epoch();
    }
    pub fn clear_system_pending(_: @This()) void {
        cpu.scb.ICSR.write_raw((1 << 27) | (1 << 25)); // ARM B3.2.4 PENDSVCLR and PENDSTCLR.
    }
    pub fn reset_sleep_control(_: @This()) void {
        cpu.scb.SCR.write_raw(0); // ARM B3.2.7.
        microzig.cpu.dsb();
        microzig.cpu.isb();
    }
    pub fn reset_priorities(_: @This()) void {
        // ARM B3.2.9–B3.2.10 and B3.4. SHPR1 is reserved on ARMv6-M.
        cpu.scb.SHPR[1] = 0;
        cpu.scb.SHPR[2] = 0;
        for (&cpu.nvic.IPR) |*priority| priority.* = 0;
    }
    pub fn disable_nvic(_: @This()) void {
        cpu.nvic.ICER = 0xffff_ffff;
    }
    pub fn clear_nvic(_: @This()) void {
        cpu.nvic.ICPR = 0xffff_ffff;
    }
    pub fn install_vectors(_: @This()) void {
        if (!microzig.cpu.using_ram_vector_table and !microzig.config.ram_image) {
            cpu.scb.VTOR = @intFromPtr(&_vector_table);
            microzig.cpu.dsb();
            microzig.cpu.isb();
        }
    }
    pub fn unlock_pm(_: @This()) void {
        // DS 16.6.2.6. The running image needs HPB0 and PM to be accessible.
        // If PAC0 alone was gated, PM must still allow restoring that gate.
        if (p.PM.APBAMASK.read().PAC0_ == 0) p.PM.APBAMASK.modify(.{ .PAC0_ = 1 });
        clear_protection(p.PAC0, 1 << 1);
    }
    pub fn reset_bus_mask(_: @This(), comptime bus: startup.BusMask) void {
        // DS 16.8.7–16.8.10. Restore bridges before accessing APBB.
        switch (bus) {
            .ahb => p.PM.AHBMASK.write_raw(0x7f),
            .apba => p.PM.APBAMASK.write_raw(0x7f),
            .apbb => p.PM.APBBMASK.write_raw(0x7f),
            .apbc => p.PM.APBCMASK.write_raw(0x1_0000),
        }
    }
    pub fn unlock_startup_peripherals(_: @This()) void {
        clear_protection(p.PAC0, (1 << 2) | (1 << 3)); // SYSCTRL, GCLK.
        clear_protection(p.PAC1, (1 << 2) | (1 << 3) | (1 << 4)); // NVMCTRL, PORT, DMAC.
    }
    pub fn disable_dmac(_: @This()) void {
        // DS 20.6.2.2. A channel of an earlier image could write to this image's RAM.
        p.DMAC.CTRL.write_raw(0);
    }
    pub fn reset_pm_sleep(_: @This()) void {
        p.PM.SLEEP.write_raw(0); // DS 16.8.2, Idle 0.
    }
    pub fn disable_startup_interrupt_sources(_: @This()) void {
        p.PM.INTENCLR.write_raw(1);
        sys.INTENCLR.write_raw(sys.INTENSET.raw);
        p.NVMCTRL.INTENCLR.write_raw(3);
    }
    pub fn flash_wait_states(_: @This()) u4 {
        return @backingInt(p.NVMCTRL.CTRLB.read().RWS);
    }
    pub fn set_flash_wait_states(_: @This(), states: u4) void {
        p.NVMCTRL.CTRLB.write(.{
            .MANW = 1,
            .RWS = @fromBackingInt(states),
            .SLEEPPRM = .WAKEONACCESS,
            .READMODE = .NO_MISS_PENALTY,
            .CACHEDIS = 0,
        });
    }
    pub fn request_osc8m(_: @This(), full_rate: bool) void {
        const prescaler: @FieldType(@TypeOf(sys.OSC8M.read()), "PRESC") = if (full_rate) .@"0" else .@"3";
        sys.OSC8M.modify(.{ .ENABLE = 1, .ONDEMAND = 0, .PRESC = prescaler });
    }
    pub fn wait(_: @This(), comptime event: startup.Wait) bool {
        return wait_for(event);
    }
    pub fn main_is_dfll(_: @This()) bool {
        select_id(&gclk.GENCTRL, 0);
        return gclk.GENCTRL.read().SRC == .DFLL48M;
    }
    pub fn set_dfll(_: @This(), state: startup.Dfll) void {
        var control: @TypeOf(sys.DFLLCTRL.read()) = @bitCast(@as(u16, 0));
        control.ENABLE = @intFromBool(state != .off);
        control.ONDEMAND = @intFromBool(state == .on_demand);
        if (state == .usb_recovery) {
            control.MODE = 1;
            control.USBCRM = 1;
            control.CCDIS = 1;
        }
        sys.DFLLCTRL.write(control);
    }
    pub fn set_main_source(_: @This(), source: startup.MainSource) void {
        write_generator(.GCLK0, if (source == .osc8m) .OSC8M else .DFLL48M);
    }
    pub fn reset_gclk(_: @This()) void {
        gclk.CTRL.write(.{ .SWRST = 1 });
        channels.forget();
    }
    /// The clock that `hal.rtc` gives it.
    pub fn rtc_has_clock(_: @This()) bool {
        const channel = (ChannelRegisters{}).read(@backingInt(Channel.RTC));
        return channel.enabled and channel.generator == @backingInt(Generator.GCLK2) and
            (generator_has(.GCLK2, .OSCULP32K, 1) catch false);
    }
    /// The counter stands still since the reset of GCLK.
    pub fn reconnect_rtc(_: @This()) void {
        connect(.RTC, .GCLK2) catch return;
        rtc_kept = true;
    }
    /// Divide by one and report a change. DS 16.6.2.5 and 16.8.13 describe
    /// CKRDY only for a changed divider, so an unchanged one has nothing to wait for.
    pub fn set_bus_divider(_: @This(), comptime bus: startup.BusDivider) bool {
        const register = switch (bus) {
            .cpu => &p.PM.CPUSEL,
            .apba => &p.PM.APBASEL,
            .apbb => &p.PM.APBBSEL,
            .apbc => &p.PM.APBCSEL,
        };
        if (register.raw == 0) return false;
        // DS 16.8.13. An earlier image can have left the flag set.
        p.PM.INTFLAG.write(.{ .CKRDY = 1 });
        register.write_raw(0);
        return true;
    }
    pub fn set_dfll_multiplier(_: @This()) void {
        sys.DFLLMUL.write(.{ .MUL = 48_000, .FSTEP = 10, .CSTEP = 7 });
    }
    pub fn set_dfll_value(_: @This(), fine: u10) void {
        sys.DFLLVAL.write(.{ .COARSE = calibration.dfll_coarse(), .FINE = fine, .DIFF = 0 });
    }
    pub fn release_osc8m(_: @This()) void {
        sys.OSC8M.modify(.{ .ONDEMAND = 1 });
    }
    pub fn set_main_divider(_: @This()) void {
        gclk.GENDIV.write(.{ .ID = 0, .DIV = 1 });
    }
    pub fn start_systick(_: @This()) void {
        time.init();
    }
    pub fn enable_watchdog_line(_: @This()) void {
        watchdog.enable_line();
    }
    pub fn enable_interrupts(_: @This()) void {
        microzig.interrupt.enable_interrupts();
    }
};

pub fn clear_protection(pac: @TypeOf(p.PAC0), mask: u32) void {
    // DS 11.6.1. Only unprotect bits that are currently set.
    const protected = pac.WPSET.raw & mask;
    if (protected != 0) pac.WPCLR.write_raw(protected);
}
