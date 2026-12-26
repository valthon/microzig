//! See README.md for the reserved row, result format and test procedure.
const std = @import("std");
const microzig = @import("microzig");
const options = @import("self_test_options");
const crash_report = @import("crash_report.zig");
const dfll_check = @import("dfll_check.zig");
const hal = microzig.hal;
const p = microzig.chip.peripherals;
const cpu = microzig.cpu.peripherals;
const rtc = &p.RTC.MODE0;
const timer = &p.TC4.COUNT32;
extern const _vector_table: u8;

pub const panic = std.debug.FullPanic(crash_report.panic);
pub const std_options = microzig.std_options(.{});
pub const microzig_options: microzig.Options = .{
    .hal = .{ .clock = if (options.clock) |source|
        .{ .source = @field(@FieldType(hal.clocks.Config, "source"), source) }
    else
        null },
};
comptime {
    _ = microzig.export_startup();
}

/// Where the test is, for a report of a hang.
const Step = enum(u32) {
    startup,
    registers,
    startup_state,
    gpio,
    identity,
    dfll,
    clock_channels,
    rtc_reference,
    osc8m_rate,
    masked_wraps,
    sleep_us,
    sleep_ms,
    flash,
    record,
    blink,
};

fn enter(step: Step) void {
    crash_report.enter(@backingInt(step));
}

const Check = enum(u4) {
    clock_registers,
    rtc_reference,
    clock_rate,
    timestamp_rate,
    masked_wraps,
    sleep_us,
    sleep_ms,
    erase,
    program,
    serial,
    calibration,
    startup_state,
    osc8m_rate,
    gpio_readback,
    dfll_mode,
    clock_channels,
};

const Record = extern struct {
    magic: u32 = 0x31325453, // "ST21"
    version: u32 = 5,
    pass: u32 = 0,
    fail: u32 = 0,
    nominal_hz: u32 = hal.clocks.main_hz,
    max_hz: u32 = hal.clocks.max_hz,
    rtc_ticks: u32 = 0,
    core_ticks: u32 = 0,
    timestamp_us: u32 = 0,
    wraps: u32 = 0,
    delay_us_ticks: u32 = 0,
    delay_us_rtc: u32 = 0,
    delay_ms_ticks: u32 = 0,
    delay_ms_rtc: u32 = 0,
    serial_words: [4]u32 = @splat(0),
    fuse_words: [2]u32 = @splat(0),
    calibration: u32 = 0,
    dfll_value: u32 = 0,
    osc8m: u32 = 0,
    gen0: u32 = 0,
    div0: u32 = 0,
    nvm_ctrlb: u32 = 0,
    pm_dividers: u32 = 0,
    systick_load: u32 = 0,
    systick_ctrl: u32 = 0,
    probe_read: u32 = 0,
    flash_error: u8 = 0,
    clock_channel_step: u8 = 0,
    clock_channel: u16 = 0,
    osc8m_timer_counts: u32 = 0,
    osc8m_rtc_counts: u32 = 0,
    scr: u32 = 0,
    pm_sleep: u8 = 0,
    ahb_mask: u8 = 0,
    pac_protected: [2]u8 = @splat(0),
    apb_masks: [3]u32 = @splat(0),
    nvic_enabled: u32 = 0,
    combined_priorities: u32 = 0,
    icsr: u32 = 0,
    startup_irq_enables: u32 = 0,
    gpio_readback: u32 = 0,
    vtor: u32 = 0,
    dfll_control: u32 = 0,
    dfll_multiplier: u32 = 0,
    startup_pclksr: u32 = 0,
    checksum: u32 = 0,

    comptime {
        std.debug.assert(@sizeOf(Record) == 3 * hal.flash.page_size);
    }

    fn mark(result: *Record, check: Check, pass: bool) void {
        const bit = @as(u32, 1) << @backingInt(check);
        if (pass) result.pass |= bit else result.fail |= bit;
    }
};

const region: hal.flash.Region = .{ .start = options.result_row, .end = options.result_row + hal.flash.row_size };

/// Replaces the HAL's own, which it calls, to catch a hang there as well.
pub fn init() void {
    if (crash_report.start(region, @backingInt(Step.startup))) {
        if (returns_to_bootloader) microzig.board.reset_to_bootloader();
        show_crash();
    }
    hal.init();
}

pub fn main() void {
    enter(.registers);
    var led: hal.drivers.Digital_IO = .{ .pin = red_led };
    const io = led.digital_io();
    io.write(.low) catch @panic("cannot set LED");
    io.set_direction(.output) catch @panic("cannot configure LED");

    var result: Record = .{};
    check_registers(&result);
    enter(.startup_state);
    check_startup_state(&result);
    enter(.gpio);
    result.gpio_readback = sample_output(io);
    result.mark(.gpio_readback, result.gpio_readback == 2);
    enter(.identity);
    check_identity(&result);
    enter(.dfll);
    check_dfll(&result);
    enter(.clock_channels);
    result.mark(.clock_channels, if (check_clock_channels(&result)) |_| true else |_| false);
    check_time(&result);
    enter(.flash);
    check_flash(&result) catch |err| {
        result.flash_error = flash_error(err);
        result.mark(if (result.pass & (1 << @backingInt(Check.erase)) == 0) .erase else .program, false);
    };

    enter(.record);
    const bytes: *const [3 * hal.flash.page_size]u8 = @ptrCast(&result);
    result.checksum = std.hash.Crc32.hash(bytes[0 .. bytes.len - 4]);
    const written = write_record(bytes);
    const all_checks = (1 << @typeInfo(Check).@"enum".field_names.len) - 1;
    var required: u32 = all_checks;
    if (hal.clocks.config.source == .osc8m) required &= ~(@as(u32, 1) << @backingInt(Check.osc8m_rate));
    if (result.dfll_control == dfll_unreadable) required &= ~(@as(u32, 1) << @backingInt(Check.dfll_mode));
    const passed = written and result.fail == 0 and result.pass == required;
    blink(io, passed, result.pass & (1 << @backingInt(Check.masked_wraps)) != 0);
}

fn check_registers(result: *Record) void {
    // Sampled before the test makes any peripheral request OSC8M.
    result.startup_pclksr = p.SYSCTRL.PCLKSR.raw;
    const osc8m = p.SYSCTRL.OSC8M.read();
    const systick = cpu.systick.CTRL.read();
    result.osc8m = @bitCast(osc8m);
    result.gen0 = read_generator(&p.GCLK.GENCTRL, 0);
    result.div0 = read_generator(&p.GCLK.GENDIV, 0);
    result.nvm_ctrlb = p.NVMCTRL.CTRLB.raw;
    result.pm_dividers = @as(u32, p.PM.CPUSEL.raw) | (@as(u32, p.PM.APBASEL.raw) << 8) |
        (@as(u32, p.PM.APBBSEL.raw) << 16) | (@as(u32, p.PM.APBCSEL.raw) << 24);
    result.systick_load = cpu.systick.LOAD.read().RELOAD;
    result.systick_ctrl = @bitCast(systick);
    const osc = hal.clocks.config.source == .osc8m;
    // DS 15.8.4 and 15.8.5: GENEN with source OSC8M or DFLL48M. Startup writes DIV only for the DFLL.
    result.mark(.clock_registers, result.pm_dividers == 0 and
        result.gen0 == @as(u32, if (osc) 0x1_0600 else 0x1_0700) and
        result.div0 == @as(u32, if (osc) 0 else 0x100) and
        osc8m.ENABLE == 1 and osc8m.ONDEMAND == @intFromBool(!osc) and
        @backingInt(osc8m.PRESC) == @as(u2, if (osc) 0 else 3) and
        // DS 22.8.2: MANW and RWS, with the cache on and the other fields zero.
        result.nvm_ctrlb == 0x80 | @as(u32, hal.clocks.flash_wait_states) << 1 and
        systick.ENABLE == 1 and systick.TICKINT == 1 and systick.CLKSOURCE == 1 and
        cpu.scb.SHPR[2] >> 24 == 0 and microzig.interrupt.globally_enabled() and
        result.systick_load == (result.nominal_hz / 1_000_000 << 18) - 1);
}

fn read_generator(reg: anytype, generator: u8) u32 {
    // DS 15.6.4.1. The ID lane is byte-addressable.
    const id: *volatile microzig.mmio.Mmio(packed struct(u8) { ID: u8 }) = @ptrCast(reg);
    const cs = microzig.interrupt.enter_critical_section();
    defer cs.leave();
    id.write(.{ .ID = generator });
    return reg.raw;
}

fn check_startup_state(result: *Record) void {
    result.scr = cpu.scb.SCR.raw;
    result.pm_sleep = p.PM.SLEEP.raw;
    const ahb_mask = p.PM.AHBMASK.raw;
    result.ahb_mask = @truncate(ahb_mask);
    result.apb_masks = .{ p.PM.APBAMASK.raw, p.PM.APBBMASK.raw, p.PM.APBCMASK.raw };
    result.pac_protected = .{ @truncate(p.PAC0.WPSET.raw & 0x0e), @truncate(p.PAC1.WPSET.raw & 0x0c) };
    result.nvic_enabled = cpu.nvic.ISER;
    result.combined_priorities = cpu.scb.SHPR[1] | cpu.scb.SHPR[2];
    for (&cpu.nvic.IPR) |*priority| result.combined_priorities |= priority.*;
    result.icsr = cpu.scb.ICSR.raw;
    result.vtor = cpu.scb.VTOR;
    result.startup_irq_enables = p.SYSCTRL.INTENSET.raw | p.PM.INTENSET.raw | p.NVMCTRL.INTENSET.raw;
    result.mark(.startup_state, result.scr == 0 and result.pm_sleep == 0 and ahb_mask == 0x7f and
        std.mem.eql(u32, &result.apb_masks, &.{ 0x7f, 0x7f, 0x10000 }) and
        result.pac_protected[0] == 0 and result.pac_protected[1] == 0 and
        result.nvic_enabled == 0 and result.combined_priorities == 0 and
        result.icsr & (1 << 28) == 0 and result.startup_irq_enables == 0 and
        result.vtor == @intFromPtr(&_vector_table));
}

fn sample_output(io: microzig.drivers.base.Digital_IO) u32 {
    const low = io.read() catch return 0xffff_ffff;
    io.write(.high) catch return 0xffff_ffff;
    const high = io.read() catch return 0xffff_ffff;
    io.write(.low) catch return 0xffff_ffff;
    return @as(u32, low.value()) | (@as(u32, high.value()) << 1);
}

fn check_identity(result: *Record) void {
    result.serial_words = hal.calibration.serial_number();
    result.mark(.serial, std.mem.eql(u32, &result.serial_words, &hal.calibration.serial_number()) and
        !std.mem.allEqual(u32, &result.serial_words, 0) and !std.mem.allEqual(u32, &result.serial_words, 0xffff_ffff));

    const otp = p.OTP4_FUSES;
    result.fuse_words = .{ otp.OTP4_WORD_0.raw, otp.OTP4_WORD_1.raw };
    const fuse = result.fuse_words[1];
    const coarse = hal.calibration.dfll_coarse();
    const usb = hal.calibration.usb_pads();
    const adc = hal.calibration.adc();
    result.calibration = @as(u32, coarse) | (@as(u32, usb.transn) << 6) |
        (@as(u32, usb.transp) << 11) | (@as(u32, usb.trim) << 16) |
        (@as(u32, adc.linearity) << 19) | (@as(u32, adc.bias) << 27);

    // DS 10.3.2.
    const raw_coarse = (fuse >> 26) & 63;
    const raw_transn = (fuse >> 13) & 31;
    const raw_transp = (fuse >> 18) & 31;
    const raw_trim = (fuse >> 23) & 7;
    result.mark(.calibration, coarse == (if (raw_coarse == 63) 31 else raw_coarse) and
        usb.transn == (if (raw_transn == 31) 5 else raw_transn) and
        usb.transp == (if (raw_transp == 31) 29 else raw_transp) and
        usb.trim == (if (raw_trim == 7) 3 else raw_trim) and
        adc.linearity == ((fuse & 7) << 5) | (result.fuse_words[0] >> 27) and
        adc.bias == (fuse >> 3) & 7);
}

const dfll_unreadable = 0xffff_ffff;
const dfll_failed = 0xffff_fffe;

fn check_dfll(result: *Record) void {
    const registers = read_dfll(result.gen0) catch |err| {
        result.dfll_control = dfll_unreadable;
        // Without SOF the loop has no reference clock, and the registers may never synchronize.
        if (err != error.Timeout or hal.clocks.config.source != .dfll48m_usb) {
            result.dfll_control = dfll_failed;
            result.mark(.dfll_mode, false);
        }
        return;
    };
    result.dfll_control = registers.control;
    result.dfll_multiplier = registers.multiplier;
    result.dfll_value = registers.value;
    result.mark(.dfll_mode, dfll_check.matches(switch (hal.clocks.config.source) {
        .osc8m => .stopped,
        .dfll48m => .open_loop,
        .dfll48m_usb => .usb_recovery,
    }, registers, hal.calibration.dfll_coarse(), hal.clocks.config.fine));
}

fn read_dfll(gen0: u32) error{ NotSelected, Timeout }!dfll_check.Registers {
    const sys = p.SYSCTRL;
    // DS 17.6.14. Reads do not stall the bus while the DFLL is disabled. ER 1.2.1 forbids the
    // DFLLSYNC write when nothing requests the DFLL.
    if (hal.clocks.config.source == .osc8m)
        return .{ .control = sys.DFLLCTRL.raw, .multiplier = 0, .value = 0 };

    // A DFLL register access can stall forever unless generator 0 keeps the DFLL running.
    const generator: @TypeOf(p.GCLK.GENCTRL.read()) = @bitCast(gen0);
    if (generator.GENEN == 0 or generator.SRC != .DFLL48M) return error.NotSelected;
    try sync_dfll_read();
    const control = sys.DFLLCTRL.raw;
    try sync_dfll_read();
    const multiplier = sys.DFLLMUL.raw;
    try sync_dfll_read();
    return .{ .control = control, .multiplier = multiplier, .value = sys.DFLLVAL.raw };
}

fn sync_dfll_read() error{Timeout}!void {
    // DS 17.6.14. A read without READREQ holds the bus until it is synchronized, however long that
    // takes. ER 1.2.3 allows a wrong DFLLRDY in USB recovery only after a USB suspend.
    p.SYSCTRL.DFLLSYNC.write(.{ .READREQ = 1 });
    for (0..100_000) |_| {
        if (p.SYSCTRL.PCLKSR.read().DFLLRDY != 0) return;
    }
    return error.Timeout;
}

/// Nothing uses this channel or its generators, so CLKEN may read 0 while the channel is on.
fn check_clock_channels(result: *Record) !void {
    const channel = .TCC2_TC3;
    const step = &result.clock_channel_step;
    hal.clocks.enable_bus(.tcc2);
    hal.clocks.enable_bus(.tc3);
    step.* = 1;
    try hal.clocks.configure_generator(.GCLK6, .OSCULP32K, 1);
    try hal.clocks.configure_generator(.GCLK7, .OSCULP32K, 1);
    step.* = 2;
    try hal.clocks.connect(channel, .GCLK6);
    result.clock_channel = read_channel(channel);
    step.* = 3;
    try hal.clocks.connect(channel, .GCLK6);
    step.* = 4;
    if (hal.clocks.connect(channel, .GCLK7)) |_| {
        return error.UnexpectedClockChange;
    } else |err| {
        if (err != error.ChannelInUse) return err;
    }
    step.* = 5;
    try hal.clocks.disconnect(channel);
    step.* = 6;
    try hal.clocks.connect(channel, .GCLK7);
    if (read_channel(channel) >> 8 & 0xf != 7) return error.WrongGenerator;
    step.* = 7;
    try hal.clocks.disconnect(channel);
    step.* = 0;
    hal.clocks.disable_bus(.tc3);
    hal.clocks.disable_bus(.tcc2);
}

fn read_channel(channel: hal.clocks.Channel) u16 {
    return @truncate(read_generator(&p.GCLK.CLKCTRL, @backingInt(channel)));
}

fn rtc_sync() bool {
    for (0..100_000) |_| {
        if (rtc.STATUS.read().SYNCBUSY == 0) return true;
    }
    return false;
}

fn start_reference() !void {
    // DS 15.8.3, 19.6 and Table 37-56. Use a dedicated OSCULP32K generator.
    hal.clocks.enable_bus(.rtc);
    const rtc_protection = p.PAC0.WPSET.raw & (1 << 5);
    if (rtc_protection != 0) p.PAC0.WPCLR.write_raw(rtc_protection);
    try hal.clocks.disconnect(.RTC);
    try hal.clocks.configure_generator(.GCLK3, .OSCULP32K, 1);
    try hal.clocks.connect(.RTC, .GCLK3);
    try hal.clocks.connect(.RTC, .GCLK3);
    if (hal.clocks.connect(.RTC, .GCLK0)) |_| {
        return error.UnexpectedClockChange;
    } else |err| {
        if (err != error.ChannelInUse) return err;
    }
    if (!rtc_sync()) return error.RtcTimeout;
    rtc.CTRL.write(.{ .SWRST = 1, .ENABLE = 0, .MODE = .COUNT32, .MATCHCLR = 0, .PRESCALER = .DIV1 });
    if (!rtc_sync()) return error.RtcTimeout;
    rtc.CTRL.write(.{ .SWRST = 0, .ENABLE = 1, .MODE = .COUNT32, .MATCHCLR = 0, .PRESCALER = .DIV1 });
    if (!rtc_sync()) return error.RtcTimeout;
    rtc.READREQ.write(.{ .ADDR = 0x10, .RCONT = 1, .RREQ = 1 });
    if (!rtc_sync()) return error.RtcTimeout;
    for (0..100_000) |_| {
        if (rtc.COUNT.raw != 0) return;
    }
    return error.RtcTimeout;
}

fn timer_sync() bool {
    for (0..100_000) |_| {
        if (timer.STATUS.read().SYNCBUSY == 0) return true;
    }
    return false;
}

fn reset_timer(tc: anytype) !void {
    // DS 30.8.1. Wait for inherited synchronization before SWRST.
    for (0..100_000) |_| {
        if (tc.STATUS.read().SYNCBUSY == 0) break;
    } else return error.TimerTimeout;
    tc.CTRLA.write_raw(1);
    for (0..100_000) |_| {
        if (tc.STATUS.read().SYNCBUSY == 0 and tc.CTRLA.read().SWRST == 0) return;
    }
    return error.TimerTimeout;
}

fn measure_osc8m(result: *Record) !void {
    // DS 15.8.3 and 30.6. TC4 and TC5 form a 32-bit consumer of GCLK4.
    hal.clocks.enable_bus(.pac2);
    const tc_protection = p.PAC2.WPSET.raw & ((1 << 12) | (1 << 13));
    if (tc_protection != 0) p.PAC2.WPCLR.write_raw(tc_protection);
    hal.clocks.disable_bus(.pac2);
    hal.clocks.enable_bus(.tc4);
    hal.clocks.enable_bus(.tc5);
    try hal.clocks.disconnect(.TC4_TC5);
    try hal.clocks.configure_generator(.GCLK4, .OSC8M, 1);
    try hal.clocks.connect(.TC4_TC5, .GCLK4);

    try reset_timer(timer);
    try reset_timer(&p.TC5.COUNT16);
    var control: @TypeOf(timer.CTRLA.read()) = @bitCast(@as(u16, 0));
    control.MODE = .COUNT32;
    timer.CTRLA.write(control);
    if (!timer_sync()) return error.TimerTimeout;
    control.ENABLE = 1;
    timer.CTRLA.write(control);
    if (!timer_sync()) return error.TimerTimeout;
    timer.READREQ.write(.{ .ADDR = 0x10, .RCONT = 1, .RREQ = 1 });
    if (!timer_sync()) return error.TimerTimeout;

    const generator: @TypeOf(p.GCLK.GENCTRL.read()) = @bitCast(read_generator(&p.GCLK.GENCTRL, 4));
    if (generator.SRC != .OSC8M or generator.GENEN == 0 or p.SYSCTRL.PCLKSR.read().OSC8MRDY == 0)
        return error.Osc8mUnavailable;
    const ref_start = rtc.COUNT.raw;
    const count_start = timer.COUNT.raw;
    for (0..2_000_000) |_| {
        const elapsed = rtc.COUNT.raw -% ref_start;
        if (elapsed >= 2048) {
            result.osc8m_timer_counts = timer.COUNT.raw -% count_start;
            result.osc8m_rtc_counts = elapsed;
            break;
        }
    } else return error.RtcTimeout;

    control.ENABLE = 0;
    timer.CTRLA.write(control);
    if (!timer_sync()) return error.TimerTimeout;
    try hal.clocks.disconnect(.TC4_TC5);
    hal.clocks.disable_bus(.tc5);
    hal.clocks.disable_bus(.tc4);

    // DS Table 37-57. Test the measured divided clock at the consumer.
    if (!clock_ratio_ok(result.osc8m_timer_counts, result.osc8m_rtc_counts, 975_000, 1_020_000))
        return error.Osc8mRate;
}

fn clock_ratio_ok(cycles: u64, reference: u32, min_hz: u32, max_hz: u32) bool {
    // DS Table 37-56, full voltage and temperature range. Allow two RTC
    // counts for quantization and continuous read synchronization.
    return cycles * 38_011 >= @as(u64, reference -| 2) * min_hz and
        cycles * 25_559 <= @as(u64, reference + 2) * max_hz;
}

fn check_time(result: *Record) void {
    enter(.rtc_reference);
    start_reference() catch {
        result.mark(.rtc_reference, false);
        return;
    };
    result.mark(.rtc_reference, true);
    // In OSC8M mode the CPU rate measurement exercises this oscillator directly.
    if (hal.clocks.config.source != .osc8m) {
        enter(.osc8m_rate);
        if (measure_osc8m(result)) {
            result.mark(.osc8m_rate, true);
        } else |_| {
            result.mark(.osc8m_rate, false);
        }
    }

    enter(.masked_wraps);
    const start_ref = rtc.COUNT.raw;
    const start_cycles = hal.time.get_ticks();
    var clock_adapter: hal.drivers.ClockDevice = .{};
    const clock = clock_adapter.clock_device();
    const start_us = clock.get_time_since_boot().to_us();
    const period = result.systick_load + 1;
    var previous = start_cycles;
    var monotonic = true;

    // Mask across actual zero crossings. The mask starts only when the
    // counter is close to zero and is released after observing PENDSTSET.
    for (0..32) |_| {
        for (0..600_000) |_| {
            const now = hal.time.get_ticks();
            if (now < previous or rtc.COUNT.raw -% start_ref > 500_000) {
                monotonic = false;
                break;
            }
            previous = now;
            const counter = cpu.systick.VAL.read().CURRENT;
            if (counter == 0 or counter > 2048) continue;
            if (sample_masked_wrap(period)) |after| {
                if (after < previous) monotonic = false;
                previous = after;
                result.wraps += 1;
                break;
            }
        } else {
            monotonic = false;
        }
        if (!monotonic) break;
    }
    const final_cycles = hal.time.get_ticks();
    const elapsed_us = clock.get_time_since_boot().to_us() -| start_us;
    result.rtc_ticks = rtc.COUNT.raw -% start_ref;
    const elapsed = final_cycles -| start_cycles;
    result.core_ticks = @intCast(@min(elapsed, 0xffff_ffff));
    result.timestamp_us = @intCast(@min(elapsed_us, 0xffff_ffff));
    result.mark(.masked_wraps, monotonic and final_cycles >= previous and result.wraps == 32);
    const osc = hal.clocks.config.source == .osc8m;
    const min_hz: u32 = if (osc) 7_800_000 else 45_000_000; // DS Tables 37-52 and 37-57.
    result.mark(.clock_rate, result.rtc_ticks > 32_768 and clock_ratio_ok(elapsed, result.rtc_ticks, min_hz, result.max_hz));
    const us_as_cycles = elapsed_us * (result.nominal_hz / 1_000_000);
    // The cycle and microsecond snapshots bracket calls with different costs.
    const delta = @max(us_as_cycles, elapsed) - @min(us_as_cycles, elapsed);
    result.mark(.timestamp_rate, result.rtc_ticks > 32_768 and delta < 2_048 and
        clock_ratio_ok(us_as_cycles, result.rtc_ticks, min_hz, result.max_hz));

    if (monotonic and result.wraps == 32) {
        enter(.sleep_us);
        check_delay(result, .sleep_us, min_hz);
        enter(.sleep_ms);
        check_delay(result, .sleep_ms, min_hz);
    }
}

fn sample_masked_wrap(period: u32) ?u64 {
    const cs = microzig.interrupt.enter_critical_section();
    defer cs.leave();
    // Recheck after entering the critical section in case the ISR won the race.
    const counter = cpu.systick.VAL.read().CURRENT;
    if (counter == 0 or counter > 2048 or cpu.scb.ICSR.read().PENDSTSET != 0) return null;
    const before = hal.time.get_ticks();
    const before_us = hal.time.get_time_since_boot().to_us();
    for (0..2048) |_| {
        if (cpu.scb.ICSR.read().PENDSTSET != 0) {
            const after = hal.time.get_ticks();
            const after_us = hal.time.get_time_since_boot().to_us();
            const advance = after -| before;
            return if (advance > 0 and advance < period / 16 and after_us >= before_us) after else null;
        }
    }
    return null;
}

fn check_delay(result: *Record, comptime check: Check, min_hz: u32) void {
    const delay_us = 20_000;
    const start_ref = rtc.COUNT.raw;
    const start = hal.time.get_ticks();
    if (check == .sleep_us) hal.time.sleep_us(delay_us) else hal.time.sleep_ms(delay_us / 1000);
    const elapsed = hal.time.get_ticks() -| start;
    const reference = rtc.COUNT.raw -% start_ref;
    const cycles: u32 = @intCast(@min(elapsed, 0xffff_ffff));
    if (check == .sleep_us) {
        result.delay_us_ticks = cycles;
        result.delay_us_rtc = reference;
    } else {
        result.delay_ms_ticks = cycles;
        result.delay_ms_rtc = reference;
    }
    const minimum = @as(u64, delay_us) * result.max_hz / 1_000_000;
    // The allowance is for the code around the wait, with flash wait states.
    result.mark(check, elapsed >= minimum and elapsed < minimum + 4_096 and
        reference > 0 and clock_ratio_ok(elapsed, reference, min_hz, result.max_hz));
}

fn check_flash(result: *Record) hal.flash.Error!void {
    try region.erase_row(options.result_row);
    result.mark(.erase, true);
    const address = options.result_row + 3 * hal.flash.page_size;
    var probe: [hal.flash.page_size]u8 = undefined;
    for (&probe, 0..) |*byte, i| byte.* = @truncate(i * 37 + 0xa5);
    try region.program_page(address, &probe);
    result.probe_read = try region.read_word(address);
    if (result.probe_read != @as(u32, @bitCast(probe[0..4].*))) return error.VerifyFailed;
    result.mark(.program, true);
}

fn flash_error(err: hal.flash.Error) u8 {
    return switch (err) {
        error.OutOfRegion => 1,
        error.Unaligned => 2,
        error.NotErased => 3,
        error.Timeout => 4,
        error.ProgrammingError => 5,
        error.LockError => 6,
        error.NvmError => 7,
        error.VerifyFailed => 8,
    };
}

fn write_record(bytes: *const [3 * hal.flash.page_size]u8) bool {
    for (0..3) |page| {
        const offset = page * hal.flash.page_size;
        region.program_page(options.result_row + offset, bytes[offset..][0..hal.flash.page_size]) catch return false;
    }
    return true;
}

const red_led: hal.gpio.Pin = .{ .port = .a, .number = 17 };
const returns_to_bootloader = microzig.config.has_board and @hasDecl(microzig.board, "reset_to_bootloader");

fn blink(led: microzig.drivers.base.Digital_IO, passed: bool, time_works: bool) noreturn {
    var blinks: u32 = 0;
    while (true) : (blinks +|= 1) {
        // Open the drive that holds the record, so the next image needs no button press.
        if (returns_to_bootloader and blinks == 4) {
            crash_report.stop();
            microzig.board.reset_to_bootloader();
        }
        enter(.blink);
        led.write(.high) catch @panic("cannot set LED");
        blink_delay(passed, time_works);
        led.write(.low) catch @panic("cannot clear LED");
        blink_delay(passed, time_works);
    }
}

/// Blinks fast for good on the reset clock, without the startup that may have hung.
fn show_crash() noreturn {
    var led: hal.drivers.Digital_IO = .{ .pin = red_led };
    const io = led.digital_io();
    io.set_direction(.output) catch {};
    while (true) {
        for ([_]microzig.drivers.base.Digital_IO.State{ .high, .low }) |state| {
            io.write(state) catch {};
            for (0..25_000) |_| asm volatile ("nop");
        }
    }
}

fn blink_delay(passed: bool, time_works: bool) void {
    if (time_works) {
        hal.time.sleep_ms(if (passed) 500 else 100);
    } else {
        // Keep signaling failure if the time base cannot advance.
        for (0..hal.clocks.main_hz / 40) |_| asm volatile ("nop");
    }
}
