// Host-test checklist for docs/design/esp32c3-sleep.md.
// Design rule                                      | Test
// Source, clock, crystal and pad admission         | c3_deep_source_validation, c3_deep_clock_admission, C3 enters and rolls back with the 1 MHz XTAL clock config, c3_deep_pad_ownership
// Post-settle and bracketed GPIO decisions          | c3_deep_gpio_masks_and_admission
// Early refusal preserves previous owners           | both refusal phases restore the previous RTC GPIO enable selection, c3_deep_gpio_masks_and_admission
// Half-range, wrap and re-arm across an old match  | c3_deep_timer_order_and_wrap, c3_deep_rearm_during_old_expiry, C3 programs and samples the entire 48-bit timer
// Timer refusals and owned compare retirement      | c3_deep_late_refusals, c3_deep_gpio_masks_and_admission
// Reject, wake/reject and ambiguous request        | c3_deep_request_outcome
// RTC/core resets and once-only hold cleanup       | c3_deep_boot_capture_and_cleanup
// Partial/invalid records and timer-only cleanup  | c3_deep_boot_record_validation
// Reset reason and combined/unknown wake bits      | c3_deep_boot_decode
// Paused watchdog and independent RTC-domain reset | c3_deep_paused_watchdog_recovery, c3_deep_request_outcome
// Watchdog stages, scale and ownership             | incompatible enabled watchdog is rejected before any register writes, c3_deep_watchdog_setup_and_ownership, c3_deep_late_refusals
// Parked compare and next owner's delivery         | c3_deep_boot_capture_and_cleanup, c3_deep_next_timer_owner
// Forced-download rollback                        | c3_deep_boot_override
//! ESP32-C3 deep sleep. Register policy and ownership are documented in
//! docs/design/esp32c3-sleep.md.
const microzig = @import("microzig");
const shared = @import("shared-registers");
const sleep = @import("sleep_c3_api.zig");
const usb = @import("sleep.zig").usb_serial_jtag;
const plan = @import("sleep_c3_plan.zig");
const rsa_owner = &@import("rsa/owner.zig").owner;
const host_test = @import("builtin").is_test;
const rom = if (host_test) microzig.testing_rom else @import("rom.zig");
const pins = @import("gpio/esp32_c3.zig");

const peripherals = microzig.chip.peripherals;
const rtc = peripherals.RTC_CNTL;
const system = peripherals.SYSTEM;
const gpio_regs = peripherals.GPIO;
const mux = peripherals.IO_MUX;
const efuse = peripherals.EFUSE;

pub const Deep_GPIO_Wake = plan.Deep_GPIO_Wake;
pub const ResetReason = plan.ResetReason;
pub const BootCause = struct {
    reset: ResetReason,
    wake: sleep.WakeCause,
};

extern fn rtc_get_reset_reason(cpu: c_int) callconv(.c) c_uint;
extern const __c3_rtc_layout: u8;
extern const __c3_rtc_start: u8;
extern const __c3_rtc_end: u8;

var record: plan.Record align(4) linksection(".rtc.noinit.c3_sleep_record") = undefined;
var boot: BootCause = undefined;
var startup_complete = false;

comptime {
    if (!host_test and @import("c3-deep-sleep").enabled) @export(&startup_anchor, .{ .name = "__c3_deep_sleep_startup" });
}

fn startup_anchor() callconv(.c) void {
    // The layout relocations enforce pairing. Keep the verifier's named RAM
    // roots linked even when the opted-in app only uses retained data.
    asm volatile (""
        :
        : [layout] "r" (&__c3_rtc_layout),
          [start] "r" (&__c3_rtc_start),
          [end] "r" (&__c3_rtc_end),
          [request] "r" (&request),
          [ticks] "r" (&rtc_ticks_ram),
          [restore] "r" (&Undo.restore),
          [park] "r" (&park_cpu),
        : .{ .memory = true });
    startup_impl();
}

inline fn require_enabled() void {
    if (!@import("c3-deep-sleep").enabled) @compileError("C3 deep sleep requires with_c3_deep_sleep on the image boot target");
}

pub fn retained_section() []const u8 {
    comptime require_enabled();
    return ".rtc.noinit";
}

pub fn wake_cause() BootCause {
    require_enabled();
    return boot;
}

pub fn startup() void {
    require_enabled();
    startup_anchor();
}

const Registers = struct {
    pub inline fn recover(_: Registers) void {
        install_watchdog(false, production_watchdog_ticks);
        if (host_test) microzig.park() else park_cpu();
    }

    pub inline fn levels(_: Registers) u32 {
        return gpio_regs.IN.read().DATA_NEXT;
    }

    pub inline fn gpio_status(_: Registers) u6 {
        return rtc.GPIO_WAKEUP.read().RTC_GPIO_WAKEUP_STATUS;
    }

    pub inline fn ticks(_: Registers) u48 {
        return rtc_ticks_ram();
    }

    pub inline fn strobe_compare(_: Registers, target: u48) void {
        @setRuntimeSafety(false);
        const high: u16 = @truncate(@as(u64, target) >> 32);
        rtc.SLP_TIMER0.write(.{ .SLP_VAL_LO = @truncate(target) });
        rtc.SLP_TIMER1.write(.{ .SLP_VAL_HI = high, .RTC_MAIN_TIMER_ALARM_EN = 0 });
        rtc.SLP_TIMER1.write(.{
            .SLP_VAL_HI = high,
            .RTC_MAIN_TIMER_ALARM_EN = 1,
        });
    }

    pub inline fn clear_timer(_: Registers) void {
        rtc.INT_CLR_RTC.write(.{ .RTC_MAIN_TIMER_INT_CLR = 1 });
    }

    pub inline fn timer_pending(_: Registers) bool {
        return rtc.INT_RAW_RTC.read().RTC_MAIN_TIMER_INT_RAW != 0;
    }

    pub inline fn sleep_status(_: Registers) u2 {
        const status = rtc.INT_RAW_RTC.read();
        return @as(u2, status.SLP_REJECT_INT_RAW) << 1 | status.SLP_WAKEUP_INT_RAW;
    }

    pub inline fn mask_timer_wake(_: Registers) void {
        var wake = rtc.WAKEUP_STATE.read();
        wake.RTC_WAKEUP_ENA &= ~plan.timer_wake;
        rtc.WAKEUP_STATE.write(wake);
    }

    pub inline fn mask_timer_interrupt(_: Registers) void {
        var interrupts = rtc.INT_ENA_RTC.read();
        interrupts.RTC_MAIN_TIMER_INT_ENA = 0;
        rtc.INT_ENA_RTC.write(interrupts);
    }

    pub inline fn disarm_gpio(_: Registers) void {
        disable_gpio_selection();
    }

    pub inline fn release_holds(_: Registers, mask: u6) void {
        rtc.PAD_HOLD.write_raw(raw(rtc.PAD_HOLD.read()) & ~@as(u32, mask));
    }

    pub inline fn clear_gpio(_: Registers) void {
        clear_gpio_status();
    }

    pub inline fn clear_sleep(_: Registers) void {
        clear_sleep_status();
    }

    pub inline fn retire(_: Registers) void {
        retire_record();
    }

    pub inline fn boot_override(_: Registers) u1 {
        return rtc.OPTION1.read().FORCE_DOWNLOAD_BOOT;
    }

    pub inline fn set_boot_override(_: Registers, value: u1) void {
        var option = rtc.OPTION1.read();
        option.FORCE_DOWNLOAD_BOOT = value;
        rtc.OPTION1.write(option);
    }

    pub inline fn fence(_: Registers) void {
        sleep_gpio.fence();
    }
};

const io: Registers = .{};

noinline fn rtc_ticks_ram() linksection(".c3_sleep_iram") u48 {
    @setRuntimeSafety(false);
    // Same bridge delay as sleep.rtc_ticks, with the caller's interrupt exclusion.
    // ESP32-C3 TRM v1.4 §§9.3.2–9.3.3.
    var update = rtc.TIME_UPDATE.read();
    update.RTC_TIME_UPDATE = 1;
    rtc.TIME_UPDATE.write(update);
    rom.functions.ets_delay_us(10);
    return (@as(u48, rtc.TIME_HIGH0.read().RTC_TIMER_VALUE0_HIGH) << 32) |
        rtc.TIME_LOW0.read().RTC_TIMER_VALUE0_LOW;
}

// TRM v1.4 register 9.60 orders enables GPIO0..5 from bit 31 down to bit 26.
inline fn raw(value: anytype) u32 {
    return @bitCast(value);
}

const gpio_enable_bits: u32 = 0x3f << 26;
const gpio_status_bits: u32 = 0x3f;

inline fn disable_gpio_selection() void {
    rtc.GPIO_WAKEUP.write_raw(raw(rtc.GPIO_WAKEUP.read()) & ~(gpio_enable_bits | gpio_status_bits));
}

inline fn clear_gpio_status() void {
    var detector = rtc.GPIO_WAKEUP.read();
    detector.RTC_GPIO_WAKEUP_STATUS = 0;
    detector.RTC_GPIO_WAKEUP_STATUS_CLR = 1;
    rtc.GPIO_WAKEUP.write(detector);
    detector.RTC_GPIO_WAKEUP_STATUS_CLR = 0;
    rtc.GPIO_WAKEUP.write(detector);
}

inline fn clear_request() void {
    var state = rtc.STATE0.read();
    state.SLEEP_EN = 0;
    state.RTC_SLP_REJECT_CAUSE_CLR = 0;
    rtc.STATE0.write(state);
}

inline fn clear_sleep_status() void {
    rtc.INT_CLR_RTC.write(.{ .SLP_WAKEUP_INT_CLR = 1, .SLP_REJECT_INT_CLR = 1 });
    var state = rtc.STATE0.read();
    state.SLEEP_EN = 0;
    state.RTC_SLP_REJECT_CAUSE_CLR = 1;
    rtc.STATE0.write(state);
}

inline fn attempt_record() *volatile plan.Record {
    return &record;
}

const RecordField = enum { tag, mask, complement };

inline fn record_access(comptime field: RecordField, value: u32, write: bool) void {
    if (host_test) microzig.append(switch (field) {
        .tag => microzig.tag_address,
        .mask => microzig.mask_address,
        .complement => microzig.complement_address,
    }, value, write);
}

inline fn write_record(comptime field: RecordField, value: @FieldType(plan.Record, @tagName(field))) void {
    @field(attempt_record(), @tagName(field)) = value;
    record_access(field, value, true);
}

inline fn read_record(comptime field: RecordField) @FieldType(plan.Record, @tagName(field)) {
    const value = @field(attempt_record(), @tagName(field));
    record_access(field, value, false);
    return value;
}

fn publish(mask: u6) void {
    write_record(.tag, 0);
    write_record(.mask, mask);
    write_record(.complement, ~mask);
    io.fence();
    write_record(.tag, @backingInt(plan.Phase.prepare));
    io.fence();
}

inline fn retire_record() void {
    write_record(.tag, 0);
    io.fence();
}

fn startup_impl() void {
    if (startup_complete) return;
    const reset: ResetReason = @fromBackingInt(@intCast(@as(u6, @truncate(if (host_test) rom.get_reset_reason() else rtc_get_reset_reason(0)))));
    const cause, const status, const selection = if (reset == .deep_sleep)
        .{ rtc.SLP_WAKEUP_CAUSE.read().WAKEUP_CAUSE, io.gpio_status(), @bitReverse(@as(u6, @truncate(raw(rtc.GPIO_WAKEUP.read()) >> 26))) }
    else
        .{ 0, 0, 0 };
    const decoded = plan.decode(reset, cause, status);
    const retained: plan.Record = .{
        .mask = read_record(.mask),
        .complement = read_record(.complement),
        .tag = read_record(.tag),
    };
    const mask: u6 = @truncate(retained.mask);
    plan.apply_boot_action(io, plan.boot_action(reset, retained.phase()), if (reset == .deep_sleep) mask & selection else mask);
    boot = .{ .reset = reset, .wake = .{
        .timer = decoded.timer,
        .gpio = decoded.gpio,
        .raw = decoded.raw,
        .gpio_mask = decoded.gpio_mask,
    } };
    startup_complete = true;
}

const watchdog_key = 0x50d83aa1;
const production_watchdog_ticks = 136_000;

// IDF v6.1.1 esp_hw_support/sleep_modes.c:737–758 and
// esp_hal_wdt/esp32c3/include/hal/rwdt_ll.h:92–128.
fn install_watchdog(pause: bool, ticks: u32) void {
    const hold = plan.watchdog_hold(ticks, efuse.RD_REPEAT_DATA1.read().WDT_DELAY_SEL);
    const protection = shared.unlock(&rtc.WDTWPROTECT, watchdog_key);
    defer protection.lock();
    var config: @TypeOf(rtc.WDTCONFIG0.read()) = .{
        .WDT_EN = 0,
        .WDT_CHIP_RESET_WIDTH = 0,
        .WDT_APPCPU_RESET_EN = 0,
        .WDT_FLASHBOOT_MOD_EN = 0,
        .WDT_CHIP_RESET_EN = 0,
        .WDT_STG0 = 4,
        .WDT_STG1 = 0,
        .WDT_STG2 = 0,
        .WDT_STG3 = 0,
        .WDT_SYS_RESET_LENGTH = 7,
        .WDT_CPU_RESET_LENGTH = 7,
        .WDT_PROCPU_RESET_EN = 1,
        .WDT_PAUSE_IN_SLP = @intFromBool(pause),
    };
    rtc.WDTCONFIG0.write(config);
    rtc.WDTCONFIG1.write(.{ .WDT_STG0_HOLD = hold });
    rtc.WDTFEED.write(.{ .RTC_WDT_FEED = 1 });
    config.WDT_EN = 1;
    rtc.WDTCONFIG0.write(config);
}

/// The bench supplies the already-armed independent watchdog. The breadcrumb
/// is a tagged run token published immediately before SLEEP_EN.
pub const Bench = struct {
    pub const Breadcrumb = extern struct { tag: u32, token: u32 };

    request_pending: *volatile Breadcrumb,
    tag: u32,
    token: u32,
    /// GPIO-only attempt. The pin must be selected for wake and its external
    /// driver must be High-Z. The bench handoff restores the output on reject.
    drive_wake_pad: ?u3 = null,
};

const sleep_gpio = @import("sleep_c3_gpio.zig");
const PinConfig = sleep_gpio.PinConfig;

// The normal pad preparation keeps the digital interrupt masked through the drive.
const BenchDrive = struct {
    bit: u6,
    latch_high: bool,
    inline fn start(pin: u3, gpio: Deep_GPIO_Wake) BenchDrive {
        // Admission validates the pad index and settling interval. Keep Debug
        // panic paths out of the RAM handoff too.
        @setRuntimeSafety(false);
        const bit = @as(u6, 1) << pin;
        gpio_regs.PIN[pin].modify(.{ .PIN_PAD_DRIVER = 0 });
        io.fence();
        const saved: BenchDrive = .{
            .bit = bit,
            .latch_high = raw(gpio_regs.OUT.read()) & bit != 0,
        };
        write_gpio_latch(bit, gpio.high_mask & bit != 0);
        gpio_regs.ENABLE_W1TS.write(.{ .ENABLE_W1TS = bit });
        // TRM v1.4 §§5.5.2, 5.9–5.11. Release this pad's hold only after
        // staging its output. The RTC wake input remains enabled.
        rtc.PAD_HOLD.write_raw(raw(rtc.PAD_HOLD.read()) & ~@as(u32, bit));
        io.fence();
        rom.functions.ets_delay_us(@as(u32, gpio.settle_us) + 10);
        return saved;
    }

    inline fn restore_output(self: BenchDrive, config: PinConfig) void {
        @setRuntimeSafety(false);
        gpio_regs.ENABLE_W1TC.write(.{ .ENABLE_W1TC = self.bit });
        write_gpio_latch(self.bit, self.latch_high);
        gpio_regs.PIN[@ctz(self.bit)].write(sleep_gpio.without_interrupt(config));
    }
};

inline fn write_gpio_latch(bit: u6, high: bool) void {
    if (high) {
        gpio_regs.OUT_W1TS.write(.{ .OUT_W1TS = bit });
    } else {
        gpio_regs.OUT_W1TC.write(.{ .OUT_W1TC = bit });
    }
}

const PadUndo = struct {
    pin_config: PinConfig,
    mux_value: u32,
    routing: u32,
};

const WatchdogUndo = struct {
    config: @TypeOf(rtc.WDTCONFIG0.read()),
    hold: @TypeOf(rtc.WDTCONFIG1.read()),
    write_key: u32,

    fn save_if_disabled() ?WatchdogUndo {
        const config = rtc.WDTCONFIG0.read();
        if (config.WDT_EN != 0) return null;
        return .{
            .config = config,
            .hold = rtc.WDTCONFIG1.read(),
            .write_key = raw(rtc.WDTWPROTECT.read()),
        };
    }

    inline fn restore(self: WatchdogUndo) void {
        // TRM v1.4 §9.8. The saved configuration stops the borrowed watchdog
        // before restoring its hold time. WDTFEED is a write-only command.
        rtc.WDTWPROTECT.write_raw(watchdog_key);
        rtc.WDTCONFIG0.write(self.config);
        rtc.WDTCONFIG1.write(self.hold);
        rtc.WDTWPROTECT.write_raw(self.write_key);
    }
};

const Undo = struct {
    option1: u1,
    option0: @TypeOf(rtc.OPTIONS0.read()),
    sysclk: @TypeOf(system.SYSCLK_CONF.read()),
    rom_cpu_ticks_per_us: u32,
    dig_pwc: @TypeOf(rtc.DIG_PWC.read()),
    dig_iso: @TypeOf(rtc.DIG_ISO.read()),
    clock: @TypeOf(rtc.CLK_CONF.read()),
    timer1: @TypeOf(rtc.TIMER1.read()),
    regulator: @TypeOf(rtc.RTC_CNTL.read()),
    analog: @TypeOf(rtc.ANA_CONF.read()),
    bias: @TypeOf(rtc.BIAS_CONF.read()),
    retention: @TypeOf(rtc.RETENTION_CTRL.read()),
    sdio: @TypeOf(rtc.SDIO_CONF.read()),
    gpio_wake: u32,
    filter: @TypeOf(rtc.EXT_WAKEUP_CONF.read()),
    reject: @TypeOf(rtc.SLP_REJECT_CONF.read()),
    wake: @TypeOf(rtc.WAKEUP_STATE.read()),
    interrupts: @TypeOf(rtc.INT_ENA_RTC.read()),
    stub: u32,
    rtc_bias: u8,
    dig_bias: u8,
    ulp_bias: u8,
    gpio_enable: u32,
    pads: [6]PadUndo = undefined,
    pending_gpio_interrupts: u6 = 0,
    held: u6 = 0,
    watchdog: ?WatchdogUndo,
    timer_owned: bool = false,
    rtc_wake_owned: bool = false,

    fn save(comptime borrow_watchdog: bool) Undo {
        return .{
            .option1 = undefined,
            .option0 = rtc.OPTIONS0.read(),
            .sysclk = system.SYSCLK_CONF.read(),
            .rom_cpu_ticks_per_us = rom.functions.ets_get_cpu_frequency(),
            .dig_pwc = rtc.DIG_PWC.read(),
            .dig_iso = rtc.DIG_ISO.read(),
            .clock = rtc.CLK_CONF.read(),
            .timer1 = rtc.TIMER1.read(),
            .regulator = rtc.RTC_CNTL.read(),
            .analog = rtc.ANA_CONF.read(),
            .bias = rtc.BIAS_CONF.read(),
            .retention = rtc.RETENTION_CTRL.read(),
            .sdio = rtc.SDIO_CONF.read(),
            .gpio_wake = raw(rtc.GPIO_WAKEUP.read()) & ~(gpio_status_bits | (1 << 6)),
            .filter = rtc.EXT_WAKEUP_CONF.read(),
            .reject = rtc.SLP_REJECT_CONF.read(),
            .wake = rtc.WAKEUP_STATE.read(),
            .interrupts = rtc.INT_ENA_RTC.read(),
            .stub = raw(rtc.STORE6.read()),
            .rtc_bias = rom.regi2c_read_mask(0x6d, 0, 5, 4, 0),
            .dig_bias = rom.regi2c_read_mask(0x6d, 0, 7, 4, 0),
            .ulp_bias = rom.regi2c_read_mask(0x61, 0, 0, 2, 2),
            .gpio_enable = raw(gpio_regs.ENABLE.read()),
            .watchdog = if (borrow_watchdog) WatchdogUndo.save_if_disabled() else null,
        };
    }

    inline fn restore_pads(self: *const Undo, mask: u6) void {
        @setRuntimeSafety(false);
        for (0..6) |pin| {
            const bit = @as(u32, 1) << @as(u5, @intCast(pin));
            if (mask & bit == 0) continue;
            mux.GPIO[pin].write_raw(self.pads[pin].mux_value);
            gpio_regs.FUNC_OUT_SEL_CFG[pin].write_raw(self.pads[pin].routing);
        }
        if (mask != 0) {
            gpio_regs.ENABLE_W1TS.write(.{ .ENABLE_W1TS = @truncate(self.gpio_enable & mask) });
            rtc.PAD_HOLD.write_raw(raw(rtc.PAD_HOLD.read()) & ~@as(u32, self.held));
        }
    }

    inline fn restore_gpio_interrupts(self: *const Undo, mask: u6) void {
        @setRuntimeSafety(false);
        sleep_gpio.clear_new_pending(mask, self.pending_gpio_interrupts);
        for (0..6) |pin| {
            const bit = @as(u6, 1) << @intCast(pin);
            if (mask & bit == 0) continue;
            gpio_regs.PIN[pin].write(self.pads[pin].pin_config);
        }
    }

    noinline fn restore(self: *const Undo, mask: u6) linksection(".c3_sleep_iram") void {
        @setRuntimeSafety(false);
        self.restore_pads(mask);
        rtc.GPIO_WAKEUP.write_raw(self.gpio_wake);
        rtc.EXT_WAKEUP_CONF.write(self.filter);
        if (self.rtc_wake_owned) {
            rtc.SLP_REJECT_CONF.write(self.reject);
            var wake = self.wake;
            if (self.timer_owned) wake.RTC_WAKEUP_ENA &= ~plan.timer_wake;
            rtc.WAKEUP_STATE.write(wake);
            var interrupts = self.interrupts;
            if (self.timer_owned) interrupts.RTC_MAIN_TIMER_INT_ENA = 0;
            rtc.INT_ENA_RTC.write(interrupts);
            rtc.STORE6.write_raw(self.stub);
        }

        rtc.SDIO_CONF.write(self.sdio);
        rtc.RTC_CNTL.write(self.regulator);
        rtc.CLK_CONF.write(self.clock);
        rtc.TIMER1.write(self.timer1);
        rtc.DIG_PWC.write(self.dig_pwc);
        var isolation = self.dig_iso;
        isolation.CLR_DG_PAD_AUTOHOLD = 0;
        rtc.DIG_ISO.write(isolation);
        rtc.RETENTION_CTRL.write(self.retention);
        rtc.ANA_CONF.write(self.analog);
        rtc.BIAS_CONF.write(self.bias);
        rtc.OPTIONS0.write(self.option0);
        rom.functions.esp_rom_regi2c_write_mask(0x6d, 0, 5, 4, 0, self.rtc_bias);
        rom.functions.esp_rom_regi2c_write_mask(0x6d, 0, 7, 4, 0, self.dig_bias);
        rom.functions.esp_rom_regi2c_write_mask(0x61, 0, 0, 2, 2, self.ulp_bias);
        if (self.timer_owned) plan.park_compare(io);
        system.SYSCLK_CONF.write(self.sysclk);
        rom.functions.ets_update_cpu_frequency(self.rom_cpu_ticks_per_us);
        if (self.watchdog) |watchdog| watchdog.restore();
        io.set_boot_override(self.option1);
        self.restore_gpio_interrupts(mask);
        retire_record();
    }
};

fn admit(gpio: Deep_GPIO_Wake, usb_policy: ?sleep.USB_Policy) sleep.Error!usb.Disconnect.SleepAdmission {
    // TRM v1.4 §§5.10.1, 6.2 and 9.3.2. Both C3 HAL PLL profiles
    // in clocks/esp32_c3.zig support 80 and 160 MHz with divider bypassed.
    const clock = rtc.CLK_CONF.read();
    const cpu = system.SYSCLK_CONF.read();
    if (plan.cpu_mhz(
        clock.ANA_CLK_RTC_SEL,
        cpu.SOC_CLK_SEL,
        cpu.PRE_DIV_CNT,
        system.CPU_PER_CONF.read().CPUPERIOD_SEL,
    ) == null) return error.UnsupportedClock;

    if (gpio.mask() & 3 != 0) {
        const crystal = rtc.EXT_XTL_CONF.read();
        const owner: plan.Crystal = .{
            .software_power_control = crystal.XTAL32K_XPD_FORCE != 0,
            .oscillator_on = crystal.XPD_XTAL_32K != 0,
            .external_clock = crystal.XTAL32K_EXT_CLK_FO != 0,
            .watchdog_on = crystal.XTAL32K_WDT_EN != 0,
            .digital_clock_on = clock.DIG_XTAL32K_EN != 0,
        };
        if (!owner.pads_available()) return error.InvalidPin;
    }
    const usb_state = if (usb_policy) |policy| try usb.Disconnect.admit_sleep(policy) else .unchecked;

    // TRM v1.4 §§4.6, 5.10.2 and registers 9.30, 9.51–9.52.
    const flash_pads = @as(u32, 0x3f) << 12;
    const isolation = rtc.DIG_ISO.read();
    const watchdog = rtc.WDTCONFIG0.read();
    const resources: plan.Resources = .{
        .holds = @truncate(raw(rtc.PAD_HOLD.read())),
        .autohold_enabled = isolation.DG_PAD_AUTOHOLD_EN != 0,
        .autohold_latched = isolation.DG_PAD_AUTOHOLD != 0,
        .digital_force_hold = isolation.DG_PAD_FORCE_HOLD != 0,
        .rtc_force_hold = rtc.PWC.read().RTC_PAD_FORCE_HOLD != 0,
        .flash_held = rtc.DIG_PAD_HOLD.read().DIG_PAD_HOLD & flash_pads != 0,
        .watchdog_running = watchdog.WDT_EN != 0,
        .watchdog_stages = .{ watchdog.WDT_STG0, watchdog.WDT_STG1, watchdog.WDT_STG2, watchdog.WDT_STG3 },
    };
    if (!resources.available(gpio.mask())) return error.Rejected;
    return usb_state;
}

fn configure_wake_pads(undo: *Undo, gpio: Deep_GPIO_Wake) u32 {
    const mask = gpio.mask();
    disable_gpio_selection();
    if (mask == 0) {
        // Even timer-only preparation acknowledges stale RTC GPIO wake status.
        clear_gpio_status();
        return 0;
    }
    // TRM v1.4 §5.7 and registers 5.12–5.14. Mask every selected digital
    // trigger before changing any pad. The RTC uses a separate detector.
    for (0..6) |pin| {
        const bit = @as(u6, 1) << @intCast(pin);
        if (mask & bit == 0) continue;
        const config = gpio_regs.PIN[pin].read();
        undo.pads[pin].pin_config = config;
        gpio_regs.PIN[pin].write(sleep_gpio.without_interrupt(config));
    }
    undo.pending_gpio_interrupts = @truncate(sleep_gpio.pending_after_mask());
    // TRM v1.4 §§5.5.2, 5.8–5.10 and IDF gpio_sig_map.h:49–63,176.
    // Replacing the selected pad's matrix output disconnects dedicated GPIO
    // channels without changing the channel's CPU-wide output-enable CSR.
    gpio_regs.ENABLE_W1TC.write(.{ .ENABLE_W1TC = mask });
    var types: u32 = 0;
    for (0..6) |pin| {
        const bit = @as(u32, 1) << @as(u5, @intCast(pin));
        if (mask & bit == 0) continue;
        const high = gpio.high_mask & bit != 0;
        undo.pads[pin].mux_value = raw(mux.GPIO[pin].read());
        undo.pads[pin].routing = raw(gpio_regs.FUNC_OUT_SEL_CFG[pin].read());
        gpio_regs.FUNC_OUT_SEL_CFG[pin].write(.{ .OUT_SEL = @backingInt(pins.OutputSignal.gpio), .OEN_SEL = 1, .INV_SEL = 0, .OEN_INV_SEL = 0 });
        configure_wake_pad_mux(pin, gpio.pull == .internal, high);
        types |= detector_type(pin, high);
    }
    return types | (1 << 7);
}

fn configure_wake_pad_mux(pin: usize, internal: bool, high: bool) void {
    mux.GPIO[pin].modify(.{
        .MCU_SEL = 1,
        .SLP_SEL = 0,
        .FUN_IE = 1,
        .FUN_WPD = @intFromBool(internal and high),
        .FUN_WPU = @intFromBool(internal and !high),
    });
}

fn detector_type(pin: usize, high: bool) u32 {
    return @as(u32, if (high) 5 else 4) << @as(u5, @intCast(23 - 3 * pin));
}

fn prepare_power() void {
    // TRM v1.4 §§9.3–9.6 and IDF v6.1.1 rtc_sleep.c:178–268.
    rtc.OPTIONS0.modify(.{
        .XTL_FORCE_PU = 0,
        .BBPLL_FORCE_PU = 0,
        .BBPLL_I2C_FORCE_PU = 0,
        .BB_I2C_FORCE_PU = 0,
        .XTL_FORCE_NOISO = 0,
        .PLL_FORCE_NOISO = 0,
        .DG_WRAP_FORCE_NORST = 0,
        .DG_WRAP_FORCE_RST = 0,
    });
    rtc.DIG_PWC.modify(.{
        .DG_WRAP_PD_EN = 1,
        .WIFI_PD_EN = 1,
        .BT_PD_EN = 1,
        .DG_WRAP_FORCE_PU = 0,
        .CPU_TOP_FORCE_PU = 0,
        .DG_PERI_FORCE_PU = 0,
        .WIFI_FORCE_PU = 0,
        .BT_FORCE_PU = 0,
        .LSLP_MEM_FORCE_PD = 0,
        .LSLP_MEM_FORCE_PU = 1,
        .RTC_FASTMEM_FORCE_LPD = 0,
        .RTC_FASTMEM_FORCE_LPU = 1,
    });
    rtc.DIG_ISO.modify(.{
        .CLR_DG_PAD_AUTOHOLD = 0,
        .DG_WRAP_FORCE_NOISO = 0,
        .DG_PAD_FORCE_NOISO = 0,
        .WIFI_FORCE_NOISO = 0,
        .BT_FORCE_NOISO = 0,
        .CPU_TOP_FORCE_NOISO = 0,
        .DG_PERI_FORCE_NOISO = 0,
    });
    rtc.CLK_CONF.modify(.{
        .XTAL_GLOBAL_FORCE_GATING = 0,
        .XTAL_GLOBAL_FORCE_NOGATING = 0,
        .XTAL_FORCE_NOGATING = 0,
        .CK8M_FORCE_PU = 0,
        .CK8M_FORCE_NOGATING = 0,
    });
    rtc.RETENTION_CTRL.modify(.{ .RETENTION_EN = 0 });
    rtc.TIMER1.modify(.{ .CPU_STALL_EN = 1, .PLL_BUF_WAIT = 20, .XTL_BUF_WAIT = 100, .CK8M_WAIT = 20 });
    rtc.RTC_CNTL.modify(.{ .REGULATOR_FORCE_PD = 0, .REGULATOR_FORCE_PU = 1 });
    rtc.ANA_CONF.modify(.{ .CKGEN_I2C_PU = 0, .PLL_I2C_PU = 0, .RFRX_PBUS_PU = 0, .TXRF_I2C_PU = 0 });

    // IDF v6.1.1 rtc_sleep.c:64–125,212–235 and the C3 eFuse table:164,176–177.
    const minor_low = (raw(efuse.RD_MAC_SPI_SYS_3.read()) >> 18) & 7;
    const revision_high = (raw(efuse.RD_MAC_SPI_SYS_5.read()) >> 23) & 7;
    rom.regi2c_write_mask(0x6d, 0, 5, 4, 0, 25);
    rom.regi2c_write_mask(0x6d, 0, 7, 4, 0, 0);
    rom.regi2c_write_mask(0x61, 0, 0, 2, 2, 0);
    rtc.BIAS_CONF.modify(.{
        .DBG_ATTEN_DEEP_SLP = @as(u4, if (revision_high != 0 or minor_low >= 3) 15 else 0),
        .BIAS_SLEEP_DEEP_SLP = 1,
        .PD_CUR_DEEP_SLP = 1,
        .DBG_ATTEN_MONITOR = 0,
        .BIAS_SLEEP_MONITOR = 0,
        .PD_CUR_MONITOR = 0,
    });
}

inline fn disarm_attempt(requested: bool, gpio_armed: bool) void {
    if (requested) clear_request();
    disable_gpio_selection();
    if (gpio_armed) clear_gpio_status();
    clear_sleep_status();
}

inline fn capture_snapshot(diagnostics: ?*sleep.Diagnostics, comptime check: plan.Refusal.Check) void {
    if (diagnostics) |diag| {
        const levels = io.levels();
        diag.refusal = .{ .check = check, .levels = levels, .gpio_status = io.gpio_status() };
    }
}

const PadPreparation = struct {
    undo: *Undo,
    diag: ?*sleep.Diagnostics = null,

    pub fn configure_pads(self: PadPreparation, gpio: Deep_GPIO_Wake) u32 {
        const detector = configure_wake_pads(self.undo, gpio);
        if (gpio.mask() != 0) rom.delay_us(@as(u32, gpio.settle_us) + 10);
        return detector;
    }

    pub fn levels(_: PadPreparation) u32 {
        return io.levels();
    }

    pub fn gpio_status(_: PadPreparation) u6 {
        return io.gpio_status();
    }

    pub fn capture_pre_arm(self: PadPreparation, first: u32) void {
        if (self.diag) |diag| diag.refusal = .{ .check = .pre_arm_level, .levels = first, .gpio_status = io.gpio_status() };
    }

    pub fn capture_refusal(self: PadPreparation, refusal: plan.Refusal) void {
        if (self.diag) |diag| diag.refusal = refusal;
    }

    pub fn arm_gpio(self: PadPreparation, mask: u6, detector: u32) void {
        rtc.PAD_HOLD.write_raw(raw(rtc.PAD_HOLD.read()) | mask);
        self.undo.held = mask;
        rtc.EXT_WAKEUP_CONF.modify(.{ .GPIO_WAKEUP_FILTER = 1 });
        // TRM v1.4 register 9.60. Program type and detector clock disarmed.
        rtc.GPIO_WAKEUP.write_raw(detector);
        clear_gpio_status();
        rtc.GPIO_WAKEUP.write_raw(detector | (@as(u32, @bitReverse(mask)) << 26));
    }

    pub fn rollback(self: PadPreparation, mask: u6, _: bool) void {
        disable_gpio_selection();
        // arm_gpio owns the latch only after programming the detector.
        if (self.undo.held != 0) clear_gpio_status();
        self.undo.restore(mask);
    }
};

pub const PadProbe = struct {
    pub const Pin = enum(u3) { gpio3 = 3, gpio4, gpio5 };
    pub const times_us = [_]u32{ 0, 10, 1000, 10_000, 100_000 };

    pub const Sample = struct {
        levels: u32,
        mux: u32,
        status: u6,

        fn read(pin: u3) Sample {
            return .{ .levels = io.levels(), .mux = raw(mux.GPIO[pin].read()), .status = io.gpio_status() };
        }
    };

    pub const Step = enum { reset_pull_down, pull_up, pull_down_after_up, no_pull };
    pub const steps = [_]Step{ .reset_pull_down, .pull_up, .pull_down_after_up, .no_pull };

    pub const Trial = struct {
        samples: [times_us.len]Sample,
        armed: Sample,
        armed_later: Sample,

        pub fn passes(self: Trial, pin: Pin, step: Step) bool {
            for (self.samples) |sample| {
                const config: @TypeOf(mux.GPIO[0].read()) = @bitCast(sample.mux);
                if (config.MCU_SEL != 1 or config.SLP_SEL != 0 or config.FUN_IE != 1 or
                    (config.FUN_WPD != 0) != (step == .reset_pull_down or step == .pull_down_after_up) or
                    (config.FUN_WPU != 0) != (step == .pull_up)) return false;
            }
            // A floating input has no required level when both pulls are off.
            if (step == .no_pull) return true;
            const bit = @as(u32, 1) << @backingInt(pin);
            return (self.samples[times_us.len - 1].levels & bit != 0) == (step == .pull_up);
        }
    };

    initial: Sample,
    trials: [steps.len]Trial,
};

/// Bench only. Takes exclusive ownership of the wake detector and clears its status.
pub fn probe_wake_pad(pin: PadProbe.Pin) sleep.Error!PadProbe {
    require_enabled();
    const cs = microzig.interrupt.enter_critical_section();
    defer cs.leave();
    const index = @backingInt(pin);
    const bit = @as(u6, 1) << index;
    const gpio: Deep_GPIO_Wake = .{ .high_mask = bit };
    _ = try admit(gpio, null);
    var undo = Undo.save(false);
    const preparation: PadPreparation = .{ .undo = &undo };
    var trace: PadProbe = undefined;
    trace.initial = .read(index);
    const initial_detector = configure_wake_pads(&undo, gpio);
    defer {
        undo.restore_pads(bit);
        rtc.GPIO_WAKEUP.write_raw(undo.gpio_wake);
        rtc.EXT_WAKEUP_CONF.write(undo.filter);
        undo.restore_gpio_interrupts(bit);
    }

    for (PadProbe.steps, &trace.trials) |step, *trial| {
        const high = step != .pull_up;
        const detector = if (step == .reset_pull_down) initial_detector else blk: {
            configure_wake_pad_mux(index, step != .no_pull, high);
            break :blk detector_type(index, high) | (1 << 7);
        };
        trial.samples[0] = .read(index);
        for (1..PadProbe.times_us.len) |i| {
            rom.delay_us(PadProbe.times_us[i] - PadProbe.times_us[i - 1]);
            trial.samples[i] = .read(index);
        }
        preparation.arm_gpio(bit, detector);
        trial.armed = .read(index);
        rom.delay_us(1000);
        trial.armed_later = .read(index);
        disable_gpio_selection();
        clear_gpio_status();
        // Release the hold while keeping the current pull through the next IO MUX write.
        rtc.PAD_HOLD.write_raw(raw(rtc.PAD_HOLD.read()) & ~@as(u32, bit));
        undo.held = 0;
    }
    return trace;
}

pub inline fn enter(config: sleep.Config, bench: ?Bench) sleep.Error!noreturn {
    if (bench) |options| return enter_impl(config, options);
    return enter_impl(config, null);
}

fn enter_impl(config: sleep.Config, bench: anytype) sleep.Error!noreturn {
    require_enabled();
    if (config.diagnostics) |diagnostics| diagnostics.* = .{};
    const gpio = validate_entry(config, bench) catch |err| {
        capture_snapshot(config.diagnostics, .admission);
        return err;
    };
    const cs = microzig.interrupt.enter_critical_section();
    defer cs.leave();
    // Sleep stops the engine's clock, and RSA calculates with interrupts enabled.
    if (rsa_owner.is_owned()) {
        capture_snapshot(config.diagnostics, .admission);
        return error.Busy;
    }
    const usb_state = admit(gpio, config.usb_policy) catch |err| {
        capture_snapshot(config.diagnostics, .admission);
        return err;
    };
    // This chip has no radio refusal in Disconnect.begin.
    var disconnected = usb.Disconnect.begin_admitted(usb_state, config.usb_reattach, config.usb_policy == .detach_and_wait_for_host) catch unreachable;
    defer {
        const reset_seen = disconnected.finish(true);
        if (config.diagnostics) |diag| diag.usb_bus_reset = reset_seen;
    }
    var undo = Undo.save(true);
    undo.option1 = plan.clear_boot_override(io);
    publish(gpio.mask());
    if (undo.watchdog != null) install_watchdog(true, production_watchdog_ticks);

    // TRM v1.4 §6.2. Switch off the PLL as the CPU source before dropping overrides.
    system.SYSCLK_CONF.modify(.{ .PRE_DIV_CNT = 0, .SOC_CLK_SEL = 0 });
    rom.functions.ets_update_cpu_frequency(40);
    if (!plan.prepare_attempt(PadPreparation{ .undo = &undo, .diag = config.diagnostics }, gpio)) return error.Rejected;
    undo.timer_owned = true;
    prepare_power();

    const gpio_source = if (gpio.mask() != 0) plan.gpio_wake else 0;
    const requested = gpio_source | @as(u17, if (config.timer_ticks != null) plan.timer_wake else 0);
    undo.rtc_wake_owned = true;
    rtc.WAKEUP_STATE.write(.{ .RTC_WAKEUP_ENA = gpio_source });
    rtc.SLP_REJECT_CONF.write(.{ .DEEP_SLP_REJECT_EN = 1, .LIGHT_SLP_REJECT_EN = 0, .RTC_SLEEP_REJECT_ENA = requested });
    rtc.INT_ENA_RTC.modify(.{ .RTC_MAIN_TIMER_INT_ENA = 0, .SLP_WAKEUP_INT_ENA = 0, .SLP_REJECT_INT_ENA = 0 });
    clear_sleep_status();
    rtc.STORE6.write_raw(0);

    const target = if (config.timer_ticks) |ticks| blk: {
        const compare = io.ticks() +% ticks;
        plan.replace_compare(io, compare);
        rtc.WAKEUP_STATE.write(.{ .RTC_WAKEUP_ENA = requested });
        if (config.diagnostics) |diag| {
            diag.timer_entry_ticks = compare -% ticks;
            diag.timer_compare_readback = (@as(u48, rtc.SLP_TIMER1.read().SLP_VAL_HI) << 32) | rtc.SLP_TIMER0.read().SLP_VAL_LO;
        }
        break :blk compare;
    } else null;
    const outcome = if (@TypeOf(bench) == Bench)
        request_bench(gpio, target, config.diagnostics, bench, &undo, &disconnected)
    else
        request(gpio, target, config.diagnostics, &undo, &disconnected);
    return switch (outcome) {
        .gpio_refused, .hardware_reject => error.Rejected,
        .timer_expired => error.TimerExpired,
        .parked => park_cpu(),
    };
}

fn validate_entry(config: sleep.Config, bench: anytype) sleep.Error!Deep_GPIO_Wake {
    const gpio = try plan.validate(config);
    if (@TypeOf(bench) == Bench) {
        if (bench.drive_wake_pad) |pin| {
            if (pin >= 6 or gpio.mask() & (@as(u6, 1) << pin) == 0) return error.InvalidPin;
            if (config.timer_ticks != null) return error.InvalidTimer;
        }
    }
    return gpio;
}

fn Handoff(comptime bench_enabled: bool) type {
    return struct {
        const Self = @This();
        requested: bool = false,
        diag: ?*sleep.Diagnostics,
        bench: if (bench_enabled) Bench else void,
        drive: if (bench_enabled) ?BenchDrive else void = if (bench_enabled) null else {},
        undo: *const Undo,
        disconnected: *usb.Disconnect,

        pub inline fn levels(_: *Self) u32 {
            return io.levels();
        }

        pub inline fn gpio_status(_: *Self) u6 {
            return io.gpio_status();
        }

        pub inline fn ticks(_: *Self) u48 {
            return io.ticks();
        }

        pub inline fn timer_pending(_: *Self) bool {
            return io.timer_pending();
        }

        pub inline fn sleep_status(_: *Self) u2 {
            return io.sleep_status();
        }

        pub inline fn park(_: *Self) void {
            if (host_test) microzig.park() else park_cpu();
        }

        pub inline fn request_sleep(self: *Self, gpio: Deep_GPIO_Wake, now: u48) u48 {
            self.requested = true;
            var start = now;
            write_record(.tag, @backingInt(plan.Phase.requested));
            if (bench_enabled) {
                const breadcrumb = self.bench;
                breadcrumb.request_pending.token = breadcrumb.token;
                if (host_test) microzig.append(microzig.breadcrumb_token_address, breadcrumb.token, true);
                io.fence();
                breadcrumb.request_pending.tag = breadcrumb.tag;
                if (host_test) microzig.append(microzig.breadcrumb_tag_address, breadcrumb.tag, true);
                if (breadcrumb.drive_wake_pad) |pin| {
                    io.fence();
                    self.drive = BenchDrive.start(pin, gpio);
                    start = io.ticks();
                }
            }
            io.fence();
            var state = rtc.STATE0.read();
            state.SLEEP_EN = 1;
            state.RTC_SLP_REJECT_CAUSE_CLR = 0;
            self.disconnected.drop_pads();
            rtc.STATE0.write(state);
            io.fence();
            return start;
        }

        pub inline fn capture_refusal(self: *Self, refusal: plan.Refusal) void {
            if (self.diag) |diag| diag.refusal = refusal;
        }

        pub inline fn capture_timer_refusal(self: *Self) void {
            capture_snapshot(self.diag, .final_timer);
        }

        pub inline fn capture_reject(self: *Self) void {
            if (self.diag) |diagnostics| {
                diagnostics.wake = rtc.SLP_WAKEUP_CAUSE.read().WAKEUP_CAUSE;
                diagnostics.reject = rtc.SLP_REJECT_CAUSE.read().REJECT_CAUSE;
                diagnostics.interrupt_raw = raw(rtc.INT_RAW_RTC.read());
                capture_snapshot(diagnostics, .hardware_reject);
            }
        }

        pub inline fn rollback(self: *Self, mask: u6, _: bool) void {
            disarm_attempt(self.requested, mask != 0);
            if (bench_enabled) {
                if (self.drive) |drive| drive.restore_output(self.undo.pads[@ctz(drive.bit)].pin_config);
            }
            self.undo.restore(mask);
        }
    };
}

noinline fn request(gpio: Deep_GPIO_Wake, target: ?u48, diag: ?*sleep.Diagnostics, undo: *const Undo, disconnected: *usb.Disconnect) linksection(".c3_sleep_iram") plan.AttemptResult {
    @setRuntimeSafety(false);
    var handoff: Handoff(false) = .{ .diag = diag, .bench = {}, .undo = undo, .disconnected = disconnected };
    return request_impl(gpio, target, &handoff);
}

noinline fn request_bench(gpio: Deep_GPIO_Wake, target: ?u48, diag: ?*sleep.Diagnostics, bench: Bench, undo: *const Undo, disconnected: *usb.Disconnect) linksection(".c3_sleep_iram") plan.AttemptResult {
    @setRuntimeSafety(false);
    var handoff: Handoff(true) = .{ .diag = diag, .bench = bench, .undo = undo, .disconnected = disconnected };
    return request_impl(gpio, target, &handoff);
}

inline fn request_impl(gpio: Deep_GPIO_Wake, target: ?u48, handoff: anytype) plan.AttemptResult {
    // The bounded handoff cannot call the flash panic or error-tracing paths.
    // TRM v1.4 §§9.3.3, 9.4.4 and IDF v6.1.1 rtc_sleep.c:318–368.
    @setRuntimeSafety(false);
    // Explicit packed-field writes keep Debug's generic modify metadata out of flash.
    var sdio = rtc.SDIO_CONF.read();
    sdio.SDIO_FORCE = 0;
    sdio.SDIO_REG_PD_EN = 1;
    rtc.SDIO_CONF.write(sdio);
    return plan.commit_attempt(handoff, gpio, target, io.ticks());
}

noinline fn park_cpu() linksection(".c3_sleep_iram") noreturn {
    if (host_test) @panic("unexpected host park");
    while (true) asm volatile ("wfi");
}

fn expect_event(index: usize, address: usize, value: u32, write: bool) !void {
    const expect = @import("std").testing;
    try expect.expect(index < microzig.len);
    try expect.expectEqual(microzig.Access{ .address = address, .value = value, .write = write }, microzig.log[index]);
}

fn expect_retirement(index: usize) !void {
    try expect_event(index, microzig.tag_address, 0, true);
    try expect_event(index + 1, microzig.fence_address, 0, true);
    try @import("std").testing.expectEqual(index + 2, microzig.len);
}

fn expect_access(index: usize, register: anytype, write: bool) !void {
    const expect = @import("std").testing;
    try expect.expect(index < microzig.len);
    try expect.expectEqual(@intFromPtr(register), microzig.log[index].address);
    try expect.expectEqual(write, microzig.log[index].write);
}

fn expect_compare(start: usize, target: u48) !usize {
    const expect = @import("std").testing;
    try expect_access(start, &rtc.SLP_TIMER0, true);
    try expect_access(start + 1, &rtc.SLP_TIMER1, true);
    try expect_access(start + 2, &rtc.SLP_TIMER1, true);
    try expect.expectEqual(@as(u32, @truncate(target)), microzig.log[start].value);
    try expect.expectEqual(@as(u32, @intCast(target >> 32)), microzig.log[start + 1].value);
    try expect.expectEqual(@as(u32, @intCast(target >> 32)) | (1 << 16), microzig.log[start + 2].value);
    try expect.expectEqual(microzig.Access{ .address = microzig.fence_address, .value = 0, .write = true }, microzig.log[start + 3]);
    try expect_access(start + 4, &rtc.INT_CLR_RTC, true);
    try expect.expectEqual(@as(u32, 1 << 10), microzig.log[start + 4].value);
    return start + 5;
}

fn expect_park_compare(wake_read: usize) !usize {
    const expect = @import("std").testing;
    try expect_access(wake_read, &rtc.WAKEUP_STATE, false);
    try expect_access(wake_read + 1, &rtc.WAKEUP_STATE, true);
    try expect.expectEqual(@as(u32, 0), microzig.log[wake_read + 1].value & (8 << 15));
    try expect_access(wake_read + 2, &rtc.INT_ENA_RTC, false);
    try expect_access(wake_read + 3, &rtc.INT_ENA_RTC, true);
    try expect.expectEqual(@as(u32, 0), microzig.log[wake_read + 3].value & (1 << 10));
    try expect_access(wake_read + 4, &rtc.TIME_UPDATE, false);
    try expect_access(wake_read + 5, &rtc.TIME_UPDATE, true);
    try expect_event(wake_read + 6, microzig.delay_address, 10, false);
    try expect_access(wake_read + 7, &rtc.TIME_HIGH0, false);
    try expect_access(wake_read + 8, &rtc.TIME_LOW0, false);
    const ticks = (@as(u48, @intCast(microzig.log[wake_read + 7].value)) << 32) | microzig.log[wake_read + 8].value;
    return expect_compare(wake_read + 9, ticks +% plan.half_range);
}

fn expect_entry_compare(ticks: u48) !usize {
    const expect = @import("std").testing;
    const low = try microzig.next(0, &rtc.SLP_TIMER0, true);
    const wake = try microzig.next(0, &rtc.WAKEUP_STATE, true);
    try expect.expectEqual(@as(u32, 0), microzig.log[wake].value & (8 << 15));
    const interrupt = try microzig.next(wake + 1, &rtc.INT_ENA_RTC, true);
    try expect.expectEqual(@as(u32, 0), microzig.log[interrupt].value & (1 << 10));
    try expect.expect(interrupt < low);
    try expect_access(low - 1, &rtc.TIME_LOW0, false);
    try expect_access(low - 2, &rtc.TIME_HIGH0, false);
    try expect_event(low - 3, microzig.delay_address, 10, false);
    const now = (@as(u48, @intCast(microzig.log[low - 2].value)) << 32) | microzig.log[low - 1].value;
    const end = try expect_compare(low, now +% ticks);
    try expect_access(end, &rtc.WAKEUP_STATE, true);
    try expect.expect(microzig.log[end].value & (8 << 15) != 0);
    return end + 1;
}

fn expect_sequence(start: usize, accesses: anytype) !usize {
    inline for (accesses, 0..) |access, i| try expect_access(start + i, access[0], access[1]);
    return start + accesses.len;
}

fn expect_rollback(start: usize, requested: bool, gpio4: bool, timer_owned: bool, watchdog_owned: bool, restored_ticks_per_us: u32) !void {
    const expect = @import("std").testing;
    var cursor = start;
    if (requested) cursor = try expect_sequence(cursor, .{ .{ &rtc.STATE0, false }, .{ &rtc.STATE0, true } });
    cursor = try expect_sequence(cursor, .{
        .{ &rtc.GPIO_WAKEUP, false }, .{ &rtc.GPIO_WAKEUP, true },
    });
    if (gpio4) cursor = try expect_sequence(cursor, .{
        .{ &rtc.GPIO_WAKEUP, false }, .{ &rtc.GPIO_WAKEUP, true }, .{ &rtc.GPIO_WAKEUP, true },
    });
    cursor = try expect_sequence(cursor, .{
        .{ &rtc.INT_CLR_RTC, true }, .{ &rtc.STATE0, false }, .{ &rtc.STATE0, true },
    });
    try expect.expectEqual(@as(u32, 3), microzig.log[cursor - 3].value);
    if (gpio4) cursor = try expect_sequence(cursor, .{
        .{ &mux.GPIO[4], true },           .{ &gpio_regs.FUNC_OUT_SEL_CFG[4], true },
        .{ &gpio_regs.ENABLE_W1TS, true }, .{ &rtc.PAD_HOLD, false },
        .{ &rtc.PAD_HOLD, true },
    });
    cursor = try expect_sequence(cursor, .{
        .{ &rtc.GPIO_WAKEUP, true },    .{ &rtc.EXT_WAKEUP_CONF, true }, .{ &rtc.SLP_REJECT_CONF, true },
        .{ &rtc.WAKEUP_STATE, true },   .{ &rtc.INT_ENA_RTC, true },     .{ &rtc.STORE6, true },
        .{ &rtc.SDIO_CONF, true },      .{ &rtc.RTC_CNTL, true },        .{ &rtc.CLK_CONF, true },
        .{ &rtc.TIMER1, true },         .{ &rtc.DIG_PWC, true },         .{ &rtc.DIG_ISO, true },
        .{ &rtc.RETENTION_CTRL, true }, .{ &rtc.ANA_CONF, true },        .{ &rtc.BIAS_CONF, true },
        .{ &rtc.OPTIONS0, true },
    });
    for ([_]u32{ 0x6d01_6000, 0x6d01_e000, 0x6100_1200 }) |selector| {
        try expect_event(cursor, microzig.bias_write_address, selector, true);
        cursor += 1;
    }
    if (timer_owned) {
        cursor = try expect_park_compare(cursor);
        try expect.expectEqual(@as(usize, 2), microzig.writes(&rtc.SLP_TIMER0));
        try expect.expectEqual(@as(usize, 4), microzig.writes(&rtc.SLP_TIMER1));
        try expect.expectEqual(@as(u32, 0), microzig.peek(&rtc.INT_RAW_RTC) & (1 << 10));
    }
    cursor = try expect_sequence(cursor, .{.{ &system.SYSCLK_CONF, true }});
    try expect_event(cursor, microzig.cpu_frequency_address, restored_ticks_per_us, true);
    cursor += 1;
    if (watchdog_owned) cursor = try expect_sequence(cursor, .{
        .{ &rtc.WDTWPROTECT, true }, .{ &rtc.WDTCONFIG0, true },
        .{ &rtc.WDTCONFIG1, true },  .{ &rtc.WDTWPROTECT, true },
    });
    cursor = try expect_sequence(cursor, .{ .{ &rtc.OPTION1, false }, .{ &rtc.OPTION1, true } });
    if (gpio4) {
        try expect_event(cursor, microzig.fence_address, 0, true);
        try expect_event(cursor + 1, @intFromPtr(&gpio_regs.STATUS_W1TC), 1 << 4, true);
        try expect_event(cursor + 2, microzig.fence_address, 0, true);
        try expect_access(cursor + 3, &gpio_regs.PIN[4], true);
        cursor += 4;
    }
    try expect_retirement(cursor);
    try expect.expectEqual(@as(u32, 0), attempt_record().tag);
}

test "a refused sleep restores the borrowed RTC watchdog configuration" {
    const expect = @import("std").testing;
    for ([_]enum { pre_arm, timer_expired, hardware_reject }{ .pre_arm, .timer_expired, .hardware_reject }) |scenario| {
        microzig.reset();
        record = undefined;
        const saved: @TypeOf(rtc.WDTCONFIG0.read()) = .{
            .WDT_EN = 0,
            .WDT_PAUSE_IN_SLP = 0,
            .WDT_STG0 = 2,
            .WDT_STG1 = 3,
        };
        microzig.seed(&rtc.WDTCONFIG0, raw(saved));
        microzig.seed(&rtc.WDTCONFIG1, 321);
        microzig.seed(&rtc.WDTWPROTECT, watchdog_key);
        microzig.digital = if (scenario == .pre_arm) &.{16} else &.{0};
        if (scenario == .hardware_reject) microzig.sleep_status = 2;
        var diagnostics: sleep.Diagnostics = .{};
        try expect.expectError(if (scenario == .timer_expired) error.TimerExpired else error.Rejected, enter(.{
            .usb_policy = .detach,
            .deep_gpio = .{ .high_mask = 16 },
            .timer_ticks = if (scenario == .timer_expired) 1 else null,
            .diagnostics = &diagnostics,
        }, null));
        try expect.expectEqual(switch (scenario) {
            .pre_arm => plan.Refusal.Check.pre_arm_level,
            .timer_expired => .final_timer,
            .hardware_reject => .hardware_reject,
        }, diagnostics.refusal.?.check);
        try expect.expectEqual(raw(saved), microzig.peek(&rtc.WDTCONFIG0));
        try expect.expectEqual(@as(u32, 321), microzig.peek(&rtc.WDTCONFIG1));
        try expect.expectEqual(@as(u32, watchdog_key), microzig.peek(&rtc.WDTWPROTECT));
    }
}

test "both refusal phases restore the previous RTC GPIO enable selection" {
    for ([_]bool{ false, true }) |late| {
        microzig.reset();
        record = undefined;
        const previous = 0x8400_3580;
        microzig.seed(&rtc.GPIO_WAKEUP, previous);
        microzig.digital = if (late) &.{ 0, 0, 0, 16, 0 } else &.{16};
        try @import("std").testing.expectError(error.Rejected, enter(.{
            .usb_policy = .detach,
            .deep_gpio = .{ .high_mask = 16 },
        }, null));
        try @import("std").testing.expectEqual(@as(u32, previous), microzig.peek(&rtc.GPIO_WAKEUP));
        try @import("std").testing.expectEqual(@as(u32, 0), attempt_record().tag);
    }
}

fn expect_startup_prefix(start: usize, reason: ResetReason, saved: plan.Record) !usize {
    try expect_event(start, microzig.reset_reason_address, @backingInt(reason), false);
    var cursor = start + 1;
    if (reason == .deep_sleep) cursor = try expect_sequence(cursor, .{
        .{ &rtc.SLP_WAKEUP_CAUSE, false }, .{ &rtc.GPIO_WAKEUP, false }, .{ &rtc.GPIO_WAKEUP, false },
    });
    try expect_event(cursor, microzig.mask_address, saved.mask, false);
    try expect_event(cursor + 1, microzig.complement_address, saved.complement, false);
    try expect_event(cursor + 2, microzig.tag_address, saved.tag, false);
    return cursor + 3;
}

fn expect_cleanup(start: usize, held_after: u32) !void {
    const cursor = try expect_sequence(start, .{
        .{ &rtc.GPIO_WAKEUP, false }, .{ &rtc.GPIO_WAKEUP, true },
        .{ &rtc.PAD_HOLD, false },    .{ &rtc.PAD_HOLD, true },
        .{ &rtc.GPIO_WAKEUP, false }, .{ &rtc.GPIO_WAKEUP, true },
        .{ &rtc.GPIO_WAKEUP, true },  .{ &rtc.INT_CLR_RTC, true },
        .{ &rtc.STATE0, false },      .{ &rtc.STATE0, true },
    });
    const expect = @import("std").testing;
    try expect.expectEqual(@as(u32, 0), microzig.log[start + 1].value & gpio_enable_bits);
    try expect.expectEqual(held_after, microzig.log[start + 3].value);
    try expect.expect(microzig.log[start + 5].value & (1 << 6) != 0);
    try expect.expect(microzig.log[start + 6].value & (1 << 6) == 0);
    try expect.expectEqual(@as(u32, 3), microzig.log[start + 7].value);
    try expect_retirement(try expect_park_compare(cursor));
}

test "c3_deep_boot_capture_and_cleanup" {
    const expect = @import("std").testing;
    for ([_]ResetReason{ .deep_sleep, .rtc_watchdog_cpu }) |reason| {
        microzig.reset();
        startup_complete = false;
        microzig.reset_reason = @backingInt(reason);
        const deep_wake = reason == .deep_sleep;
        const original: plan.Record = if (deep_wake)
            .{ .tag = @backingInt(plan.Phase.requested), .mask = 24, .complement = 39 }
        else
            .{ .tag = @backingInt(plan.Phase.prepare), .mask = 16, .complement = 47 };
        const other_holds: u32 = if (deep_wake) 9 else 1;
        record = original;
        microzig.seed(&rtc.PAD_HOLD, other_holds | 16);
        microzig.seed(&rtc.GPIO_WAKEUP, 1 << 27 | 16);
        microzig.seed(&rtc.SLP_WAKEUP_CAUSE, raw(@as(@TypeOf(rtc.SLP_WAKEUP_CAUSE.read()), .{ .WAKEUP_CAUSE = plan.gpio_wake })));
        microzig.seed(&rtc.WAKEUP_STATE, 8 << 15);
        microzig.seed(&rtc.INT_ENA_RTC, 1 << 10);
        microzig.seed_compare(12);
        microzig.old_compare_expires_on_strobe = true;
        startup_impl();
        try expect.expectEqual(other_holds, microzig.peek(&rtc.PAD_HOLD));
        try expect.expectEqual(@as(u32, 0), attempt_record().tag);
        try expect.expectEqual(@as(u6, if (reason == .deep_sleep) 16 else 0), boot.wake.gpio_mask);
        try expect_cleanup(try expect_startup_prefix(0, reason, original), other_holds);
        try expect.expectEqual(@as(u32, 0), microzig.peek(&rtc.INT_RAW_RTC));
        try expect.expect(!microzig.wake_delivered and !microzig.interrupt_delivered);
        microzig.seed(&rtc.WAKEUP_STATE, 8 << 15);
        microzig.seed(&rtc.INT_ENA_RTC, 1 << 10);
        microzig.advance_to(12);
        try expect.expectEqual(@as(u32, 0), microzig.peek(&rtc.INT_RAW_RTC));
        microzig.seed(&rtc.PAD_HOLD, 17);
        microzig.len = 0;
        startup_complete = false;
        microzig.reset_reason = @backingInt(ResetReason.rtc_watchdog_cpu);
        startup_impl();
        try expect.expectEqual(microzig.len, try expect_startup_prefix(0, .rtc_watchdog_cpu, record));
        try expect.expectEqual(@as(u32, 17), microzig.peek(&rtc.PAD_HOLD));
    }
}

test "c3_deep_boot_record_validation" {
    const expect = @import("std").testing;
    for ([_]ResetReason{ .deep_sleep, .rtc_watchdog_cpu }) |reason| {
        for ([_]plan.Record{
            .{ .tag = 0, .mask = 0, .complement = 0 },
            .{ .tag = 0, .mask = 16, .complement = 0 },
            .{ .tag = 0, .mask = 16, .complement = 47 },
            .{ .tag = @backingInt(plan.Phase.prepare), .mask = 16, .complement = 46 },
            .{ .tag = @backingInt(plan.Phase.requested), .mask = 0x80, .complement = 0xbf },
            .{ .tag = 0x4333_5300, .mask = 16, .complement = 47 },
        }) |invalid| {
            microzig.reset();
            startup_complete = false;
            microzig.reset_reason = @backingInt(reason);
            record = invalid;
            microzig.seed(&rtc.GPIO_WAKEUP, 1 << 27 | 16);
            microzig.seed(&rtc.PAD_HOLD, 16);
            microzig.seed(&rtc.INT_RAW_RTC, 1 << 10);
            startup_impl();
            try expect.expectEqual(microzig.len, try expect_startup_prefix(0, reason, invalid));
            try expect.expectEqual(invalid.tag, record.tag);
            try expect.expectEqual(@as(u32, 1 << 27 | 16), microzig.peek(&rtc.GPIO_WAKEUP));
            try expect.expectEqual(@as(u32, 16), microzig.peek(&rtc.PAD_HOLD));
            try expect.expectEqual(@as(u32, 1 << 10), microzig.peek(&rtc.INT_RAW_RTC));
        }
        microzig.reset();
        startup_complete = false;
        microzig.reset_reason = @backingInt(reason);
        const timer_only: plan.Record = .{ .tag = @backingInt(if (reason == .deep_sleep) plan.Phase.requested else .prepare), .mask = 0, .complement = 63 };
        record = timer_only;
        microzig.seed(&rtc.PAD_HOLD, 16);
        microzig.seed(&rtc.INT_RAW_RTC, 1 << 10);
        startup_impl();
        try expect_cleanup(try expect_startup_prefix(0, reason, timer_only), 16);
        try expect.expectEqual(@as(u32, 0), microzig.peek(&rtc.INT_RAW_RTC));
        try expect.expectEqual(@as(u32, 0), record.tag);
    }
}

test "c3_deep_gpio_masks_and_admission" {
    const expect = @import("std").testing;
    for (0..8) |scenario| {
        microzig.reset();
        record = undefined;
        const levels: [5]u32 = switch (scenario) {
            0 => .{ 16, 0, 0, 0, 0 },
            1 => .{ 0, 16, 0, 0, 0 },
            2 => .{ 0, 0, 16, 0, 0 },
            4 => .{ 0, 0, 0, 16, 0 },
            5 => .{ 0, 0, 0, 0, 16 },
            else => .{ 0, 0, 0, 0, 0 },
        };
        microzig.digital = &levels;
        microzig.gpio_status = switch (scenario) {
            3 => &.{16},
            6 => &.{ 0, 16 },
            else => &.{},
        };
        if (scenario == 7) {
            microzig.sleep_status = 3;
        } else {
            microzig.seed(usb_conf0, @bitCast(enabled_usb));
            usb.test_record_sleep(false);
        }
        usb.test_record_sleep(false);
        microzig.seed_compare(12);
        microzig.seed(&rtc.WAKEUP_STATE, 8 << 15);
        microzig.seed(&rtc.INT_ENA_RTC, 1 << 10);
        microzig.seed(&rtc.GPIO_WAKEUP, 0x8400_3580 | @as(u32, if (scenario == 0) 1 else 0));
        if (scenario < 4) {
            microzig.seed(&rtc.INT_RAW_RTC, 3);
            microzig.seed(&rtc.SLP_WAKEUP_CAUSE, raw(@as(@TypeOf(rtc.SLP_WAKEUP_CAUSE.read()), .{ .WAKEUP_CAUSE = 4 })));
            microzig.seed(&rtc.SLP_REJECT_CAUSE, raw(@as(@TypeOf(rtc.SLP_REJECT_CAUSE.read()), .{ .REJECT_CAUSE = 4 })));
        }
        var diagnostics: sleep.Diagnostics = .{};
        try expect.expectError(error.Rejected, enter(.{
            .usb_policy = .detach,
            .timer_ticks = 32,
            .deep_gpio = .{ .high_mask = 16 },
            .diagnostics = &diagnostics,
        }, null));
        if (scenario < 4) {
            try expect.expectEqual(3, microzig.peek(&rtc.INT_RAW_RTC));
            try expect.expectEqual(4, rtc.SLP_WAKEUP_CAUSE.read().WAKEUP_CAUSE);
            try expect.expectEqual(4, rtc.SLP_REJECT_CAUSE.read().REJECT_CAUSE);
            try expect.expectEqual(@as(usize, 0), microzig.writes(&rtc.SLP_TIMER0));
            try expect.expectEqual(@as(usize, 0), microzig.writes(&rtc.SLP_TIMER1));
            for (microzig.log[0..microzig.len]) |access| {
                if (access.address == @intFromPtr(&rtc.INT_CLR_RTC) and access.write)
                    try expect.expect(access.value & (1 << 10) == 0);
            }
            microzig.advance_to(12);
            try expect.expect(microzig.wake_delivered and microzig.interrupt_delivered);
        }
        const after_arm = if (scenario >= 4) try expect_entry_compare(32) else 0;
        if (scenario == 7) {
            const request_state = try microzig.next(after_arm, &rtc.STATE0, false);
            const rollback = try microzig.next(request_state + 1, &rtc.STATE0, false);
            try expect_rollback(rollback, true, true, true, true, microzig.initial_rom_cpu_ticks_per_us);
        } else if (scenario >= 4) {
            const gpio_ack = try microzig.next(after_arm, &rtc.GPIO_WAKEUP, true);
            try expect_rollback(gpio_ack - 1, false, true, true, true, microzig.initial_rom_cpu_ticks_per_us);
        } else {
            try expect.expectEqual(0, microzig.writes(&rtc.STATE0));
            try expect.expectEqual(0, microzig.writes(&rtc.WAKEUP_STATE));
            try expect.expectEqual(0, microzig.writes(&rtc.SLP_REJECT_CONF));
            try expect.expectEqual(0, microzig.writes(&rtc.INT_CLR_RTC));
        }
        const first = try microzig.next(0, &gpio_regs.IN, false);
        try expect_event(first - 1, microzig.delay_address, 1010, false);
        try expect_access(first - 2, &mux.GPIO[4], true);
        const publish_at = try microzig.next(0, @as(*const u8, @ptrFromInt(microzig.tag_address)), true);
        try expect_event(publish_at, microzig.tag_address, 0, true);
        try expect_event(publish_at + 1, microzig.mask_address, 16, true);
        try expect_event(publish_at + 2, microzig.complement_address, 47, true);
        try expect_event(publish_at + 3, microzig.fence_address, 0, true);
        try expect_event(publish_at + 4, microzig.tag_address, @backingInt(plan.Phase.prepare), true);
        try expect_event(publish_at + 5, microzig.fence_address, 0, true);
        try expect.expect(publish_at + 5 < first - 2);
        const hold_write = try microzig.next(0, &rtc.PAD_HOLD, true);
        try expect.expect(publish_at + 5 < hold_write);
        if (scenario != 0) {
            const digital_first = try microzig.next(first + 1, &gpio_regs.IN, false);
            const latch = try microzig.next(digital_first + 1, &rtc.GPIO_WAKEUP, false);
            try expect.expectEqual(digital_first + 1, latch);
            try expect.expectEqual(latch + 1, try microzig.next(latch + 1, &gpio_regs.IN, false));
        }
        if (scenario >= 4) {
            const first_ordered = try microzig.next(first + 1, &gpio_regs.IN, false);
            const earlier_end = try microzig.next(first_ordered + 1, &gpio_regs.IN, false);
            const final_first = try microzig.next(earlier_end + 1, &gpio_regs.IN, false);
            const final_latch = try microzig.next(final_first + 1, &rtc.GPIO_WAKEUP, false);
            try expect.expectEqual(final_first + 1, final_latch);
            try expect.expectEqual(final_latch + 1, try microzig.next(final_latch + 1, &gpio_regs.IN, false));
        }
        var requests: usize = 0;
        for (microzig.log[0..microzig.len]) |access| {
            if (access.address == @intFromPtr(&rtc.STATE0) and access.write and access.value >> 31 != 0)
                requests += 1;
        }
        try expect.expectEqual(@as(usize, @intFromBool(scenario == 7)), requests);
        try expect.expectEqual(@as(u32, 0), record.tag);
        try expect.expectEqual(0x8400_3580 | @as(u32, if (scenario == 0) 1 else 0), microzig.peek(&rtc.GPIO_WAKEUP));
        const refusal = diagnostics.refusal orelse return error.MissingRefusal;
        const check: plan.Refusal.Check = switch (scenario) {
            0 => .pre_arm_level,
            1...3 => .post_arm,
            4...6 => .final_gpio,
            else => .hardware_reject,
        };
        try expect.expectEqual(check, refusal.check);
        try expect.expectEqual(@as(u32, if (scenario == 0 or scenario == 1 or scenario == 4) 16 else 0), refusal.levels);
        try expect.expectEqual(@as(?u32, switch (scenario) {
            2, 5 => 16,
            1, 3, 4, 6 => 0,
            else => null,
        }), refusal.last_levels);
        try expect.expectEqual(@as(u6, if (scenario == 0) 1 else if (scenario == 3 or scenario == 6) 16 else 0), refusal.gpio_status);
        try expect.expectEqual(@as(u32, if (scenario == 7) 3 else 0), diagnostics.interrupt_raw);
        if (scenario != 7) try expect_usb_untouched();
    }
}

test "C3 timer-only preparation clears old GPIO status and rollback preserves a late latch" {
    const expect = @import("std").testing;
    for ([_]bool{ false, true }) |bench| {
        microzig.reset();
        record = undefined;
        microzig.seed(&rtc.GPIO_WAKEUP, 1);
        microzig.gpio_latch_on_alarm_load = 2;
        var breadcrumb: Bench.Breadcrumb = .{ .tag = 0, .token = 0 };
        try expect.expectError(error.TimerExpired, sleep.enter_deep_sleep_bench(
            .{ .timer_ticks = 1 },
            if (bench) .{ .request_pending = &breadcrumb, .tag = 1, .token = 2 } else null,
        ));
        try expect.expectEqual(2, rtc.GPIO_WAKEUP.read().RTC_GPIO_WAKEUP_STATUS);
    }
}

test "c3_deep_late_refusals" {
    const expect = @import("std").testing;
    for ([_]bool{ false, true }) |caller_owned| {
        for ([_]u48{ 1, 32 }) |ticks| {
            microzig.reset_with_raw(if (ticks == 1) 1 << 10 else 0);
            record = undefined;
            const saved: @TypeOf(rtc.WDTCONFIG0.read()) = .{ .WDT_EN = 1, .WDT_STG0 = 4, .WDT_PAUSE_IN_SLP = 0 };
            if (caller_owned) microzig.seed(&rtc.WDTCONFIG0, raw(saved));
            microzig.seed(&rtc.WDTCONFIG1, 321);
            microzig.seed(&rtc.GPIO_WAKEUP, 0x8400_3580);
            try expect.expectEqual(@as(u32, if (ticks == 1) 1 << 10 else 0), microzig.peek(&rtc.INT_RAW_RTC));
            microzig.seed(usb_conf0, @bitCast(enabled_usb));
            usb.test_record_sleep(false);
            microzig.expire_after_strobe = ticks == 32;
            var diagnostics: sleep.Diagnostics = .{};
            microzig.digital = &.{16};
            try expect.expectError(error.TimerExpired, enter(.{
                .usb_policy = .detach,
                .timer_ticks = ticks,
                .diagnostics = &diagnostics,
            }, null));
            try expect.expectEqual(plan.Refusal{
                .check = .final_timer,
                .levels = 16,
                .gpio_status = 0,
            }, diagnostics.refusal.?);
            for (microzig.log[0..microzig.len]) |access| {
                if (access.address == @intFromPtr(&rtc.STATE0) and access.write) try expect.expect(access.value >> 31 == 0);
            }
            try expect.expectEqual(@as(u32, 0), record.tag);
            try expect.expectEqual(@as(u32, 0x8400_3580), microzig.peek(&rtc.GPIO_WAKEUP));
            const entry_end = try expect_entry_compare(ticks);
            try expect.expectEqual(@as(u32, if (ticks == 1) 1 << 10 else 0), microzig.log[entry_end - 2].pending_before_ack);
            const rollback = (try microzig.next(entry_end, &rtc.GPIO_WAKEUP, true)) - 1;
            try expect_event(rollback - 3 - @as(usize, @intFromBool(ticks == 32)), @intFromPtr(&rtc.TIME_LOW0), 2, false);
            if (ticks == 32) try expect_event(rollback - 3, @intFromPtr(&rtc.INT_RAW_RTC), 1 << 10, false);
            try expect_event(rollback - 2, @intFromPtr(&gpio_regs.IN), 16, false);
            try expect_access(rollback - 1, &rtc.GPIO_WAKEUP, false);
            try expect_rollback(rollback, false, false, true, !caller_owned, microzig.initial_rom_cpu_ticks_per_us);
            const park_low = try microzig.next(entry_end, &rtc.SLP_TIMER0, true);
            try expect.expectEqual(@as(u32, 1 << 10), microzig.log[park_low + 4].pending_before_ack & (1 << 10));
            if (caller_owned) {
                try expect.expectEqual(@as(usize, 0), microzig.writes(&rtc.WDTCONFIG0));
                try expect.expectEqual(@as(u32, 321), microzig.peek(&rtc.WDTCONFIG1));
            } else {
                const first = try microzig.next(0, &rtc.WDTCONFIG0, true);
                const hold = try microzig.next(first + 1, &rtc.WDTCONFIG1, true);
                const feed = try microzig.next(hold + 1, &rtc.WDTFEED, true);
                const armed = try microzig.next(feed + 1, &rtc.WDTCONFIG0, true);
                const disabled = try microzig.next(armed + 1, &rtc.WDTCONFIG0, true);
                const active: @TypeOf(saved) = @bitCast(microzig.log[armed].value);
                const stopped: @TypeOf(saved) = @bitCast(microzig.log[disabled].value);
                try expect.expect(active.WDT_EN == 1 and active.WDT_FLASHBOOT_MOD_EN == 0);
                try expect.expect(stopped.WDT_EN == 0 and stopped.WDT_FLASHBOOT_MOD_EN == 0);
            }
            try expect_usb_untouched();
        }
    }
}

test "C3 clock config rejects fractional MHz" {
    const expect = @import("std").testing;
    const Config = @import("clocks/esp32_c3.zig").Config;
    try expect.expectError(error.InvalidCpuClockFrequency, Config.init(500_000));
    try expect.expectError(error.InvalidCpuClockFrequency, Config.init(13_333_333));
    for ([_]u10{ 0, 3, 80, 1023 }) |div|
        try expect.expectError(error.InvalidCpuClockFrequency, Config.init_from_cpu_clock_source(.{ .xtal_clk = div }));
    try expect.expectEqual(@as(u32, 1_000_000), (try Config.init_from_cpu_clock_source(.{ .xtal_clk = 40 })).cpu_clk_freq);
}

fn no_access() bool {
    return microzig.len == 0;
}

test "C3 clock change during an RSA operation panics before any write" {
    const runner = @import("root");
    if (comptime !@hasDecl(runner, "expect_panic")) return error.SkipZigTest;
    microzig.reset();
    try rsa_owner.acquire();
    runner.expect_panic("ESP32-C3 clock change during an RSA operation", no_access);
    @import("clocks/esp32_c3.zig").Config.default.apply();
}

test "C3 enters and rolls back with the 1 MHz XTAL clock config" {
    const expect = @import("std").testing;
    const crystal = comptime @import("clocks/esp32_c3.zig").Config.init_comptime(1_000_000);
    microzig.reset();
    record = undefined;
    crystal.apply();
    const original = system.SYSCLK_CONF.read();
    try expect.expectEqual(@as(u10, 39), original.PRE_DIV_CNT);
    try expect.expectEqual(@as(u32, 1), microzig.rom_cpu_ticks_per_us);
    const saved_ticks_per_us: u32 = 2;
    microzig.rom_cpu_ticks_per_us = saved_ticks_per_us;
    microzig.len = 0;
    try expect.expectError(error.TimerExpired, enter(.{ .usb_policy = .detach, .timer_ticks = 1 }, null));
    try expect.expectEqual(saved_ticks_per_us, microzig.rom_cpu_ticks_per_us);
    const entry_end = try expect_entry_compare(1);
    try expect_rollback((try microzig.next(entry_end, &rtc.GPIO_WAKEUP, true)) - 1, false, false, true, true, saved_ticks_per_us);
    try expect.expectEqual(original, system.SYSCLK_CONF.read());
}

test "C3 programs and samples the entire 48-bit timer" {
    const expect = @import("std").testing;
    for ([_]u48{ 0x1234_ffff_fff0, 0xffff_ffff_fff0 }) |initial| {
        microzig.reset();
        record = undefined;
        microzig.ticks = initial;
        microzig.sleep_status = 2;
        var diagnostics: sleep.Diagnostics = .{};
        try expect.expectError(error.Rejected, enter(.{
            .usb_policy = .detach,
            .timer_ticks = 32,
            .diagnostics = &diagnostics,
        }, null));
        try expect.expectEqual(initial +% 1, diagnostics.timer_entry_ticks);
        try expect.expectEqual(initial +% 33, diagnostics.timer_compare_readback);
        const entry_end = try expect_entry_compare(32);
        const request_write = try microzig.next(entry_end, &rtc.STATE0, true);
        try expect.expectEqual(@as(u32, 1), microzig.log[request_write].value >> 31);
        try expect_rollback(try microzig.next(request_write + 1, &rtc.STATE0, false), true, false, true, true, microzig.initial_rom_cpu_ticks_per_us);
    }
}

test "c3_deep_rearm_during_old_expiry" {
    const expect = @import("std").testing;
    microzig.reset();
    record = undefined;
    microzig.seed_compare(12);
    microzig.seed(&rtc.WAKEUP_STATE, 8 << 15);
    microzig.seed(&rtc.INT_ENA_RTC, 1 << 10);
    microzig.old_compare_expires_on_strobe = true;
    microzig.sleep_status = 2;
    try expect.expectError(error.Rejected, enter(.{ .usb_policy = .detach, .timer_ticks = 32 }, null));
    const entry_end = try expect_entry_compare(32);
    const pending = try microzig.next(entry_end, &rtc.INT_RAW_RTC, false);
    try expect.expectEqual(@as(u32, 0), microzig.log[pending].value & (1 << 10));
    const request_write = try microzig.next(pending + 1, &rtc.STATE0, true);
    try expect.expectEqual(@as(u32, 1), microzig.log[request_write].value >> 31);
    try expect.expect(!microzig.wake_delivered and !microzig.interrupt_delivered);
    try expect_rollback(try microzig.next(request_write + 1, &rtc.STATE0, false), true, false, true, true, microzig.initial_rom_cpu_ticks_per_us);
}

test "C3 deep sleep preserves an edge just before masking" {
    const expect = @import("std").testing;
    microzig.reset();
    const bit = 1 << 4;
    const trigger: PinConfig = .{ .PIN_INT_TYPE = 1, .PIN_INT_ENA = 1 };
    microzig.seed(&gpio_regs.PIN[4], raw(trigger));
    microzig.rising_edge_before_pin_write = 4;

    try expect.expectError(error.TimerExpired, enter(.{
        .timer_ticks = 1,
        .deep_gpio = .{ .high_mask = bit },
    }, null));
    try expect.expectEqual(@as(u32, bit), microzig.peek(&gpio_regs.STATUS));

    const masked = try microzig.next(0, &gpio_regs.PIN[4], true);
    const snapshot = try microzig.next(masked + 1, &gpio_regs.STATUS, false);
    const pad_write = try microzig.next(snapshot + 1, &gpio_regs.ENABLE_W1TC, true);
    try expect_event(masked + 1, microzig.fence_address, 0, true);
    try expect.expectEqual(snapshot + 1, pad_write);
}

test "C3 pad preparation preserves caller GPIO interrupt state on refusal" {
    const expect = @import("std").testing;
    const falling = 1 << 4;
    const pending = 1 << 5;
    microzig.reset();
    record = undefined;
    microzig.digital = &.{pending};
    const armed: @TypeOf(gpio_regs.PIN[0].read()) = @bitCast(microzig.peek(&gpio_regs.PIN[4]));
    var trigger = armed;
    trigger.PIN_INT_TYPE = 2;
    trigger.PIN_INT_ENA = 1;
    microzig.seed(&gpio_regs.PIN[4], raw(trigger));
    microzig.seed(&gpio_regs.PIN[5], raw(trigger));
    var pull: @TypeOf(mux.GPIO[0].read()) = @bitCast(microzig.peek(&mux.GPIO[4]));
    pull.FUN_WPU = 1;
    microzig.seed(&mux.GPIO[4], raw(pull));
    microzig.seed(&gpio_regs.STATUS, pending);
    var diagnostics: sleep.Diagnostics = .{};
    try expect.expectError(error.Rejected, enter(.{
        .usb_policy = .detach,
        .deep_gpio = .{ .high_mask = falling | pending },
        .diagnostics = &diagnostics,
    }, null));
    try expect.expectEqual(.pre_arm_level, diagnostics.refusal.?.check);
    try expect.expectEqual(@as(u32, pending), microzig.peek(&gpio_regs.STATUS));

    const first_pad_write = try microzig.next(0, &gpio_regs.ENABLE_W1TC, true);
    for (4..6) |pin| {
        const mask_trigger = try microzig.next(0, &gpio_regs.PIN[pin], true);
        try expect.expect(mask_trigger < first_pad_write);
        try expect.expectEqual(raw(armed), microzig.log[mask_trigger].value);
        const set_mux = try microzig.next(first_pad_write + 1, &mux.GPIO[pin], true);
        const restore_mux = try microzig.next(set_mux + 1, &mux.GPIO[pin], true);
        const ack = try microzig.next(restore_mux + 1, &gpio_regs.STATUS_W1TC, true);
        try expect_event(ack, @intFromPtr(&gpio_regs.STATUS_W1TC), falling, true);
        const restore_trigger = try microzig.next(mask_trigger + 1, &gpio_regs.PIN[pin], true);
        try expect.expect(restore_trigger > ack);
        try expect_event(restore_trigger, @intFromPtr(&gpio_regs.PIN[pin]), raw(trigger), true);
    }
}

test "C3 bench drives the wake pad after refusal checks and undoes it after hardware reject" {
    const expect = @import("std").testing;
    const bit = 1 << 4;
    microzig.reset();
    record = undefined;
    microzig.sleep_status = 2;
    microzig.seed(&gpio_regs.OUT, 1 << 3);
    microzig.seed(&gpio_regs.ENABLE, 1 << 3);
    const sibling_pending = 1 << 3;
    const pin_config: @TypeOf(gpio_regs.PIN[4].read()) = @bitCast(microzig.peek(&gpio_regs.PIN[4]));
    var armed = pin_config;
    armed.PIN_PAD_DRIVER = 1;
    armed.PIN_INT_TYPE = 1;
    armed.PIN_INT_ENA = 1;
    microzig.seed(&gpio_regs.PIN[4], raw(armed));
    microzig.seed(&gpio_regs.STATUS, sibling_pending);
    var breadcrumb: Bench.Breadcrumb = .{ .tag = 0, .token = 0 };
    var diagnostics: sleep.Diagnostics = .{};
    try expect.expectError(error.Rejected, enter(.{
        .usb_policy = .detach,
        .deep_gpio = .{ .high_mask = bit },
        .diagnostics = &diagnostics,
    }, .{ .request_pending = &breadcrumb, .tag = 1, .token = 2, .drive_wake_pad = 4 }));

    try expect.expectEqual(@as(u32, sibling_pending), microzig.peek(&gpio_regs.STATUS));

    const sent = for (microzig.log[0..microzig.len], 0..) |event, index| {
        if (event.address == @intFromPtr(&rtc.STATE0) and event.write and event.value >> 31 == 1) break index;
    } else return error.MissingSleepRequest;
    const final_sample = for (0..sent) |offset| {
        const index = sent - offset - 1;
        const event = microzig.log[index];
        if (event.address == @intFromPtr(&gpio_regs.IN) and !event.write) break index;
    } else return error.MissingFinalSample;
    const tag = try microzig.next(final_sample + 1, @as(*const u8, @ptrFromInt(microzig.breadcrumb_tag_address)), true);
    const preload = try microzig.next(tag + 1, &gpio_regs.OUT_W1TS, true);
    const enable = try microzig.next(preload + 1, &gpio_regs.ENABLE_W1TS, true);
    const release = try microzig.next(enable + 1, &rtc.PAD_HOLD, true);
    try expect.expect(release < sent);
    const mask_interrupt = try microzig.next(tag + 1, &gpio_regs.PIN[4], true);
    try expect.expect(mask_interrupt < preload);
    try expect_event(mask_interrupt, @intFromPtr(&gpio_regs.PIN[4]), 0, true);
    try expect_event(preload, @intFromPtr(&gpio_regs.OUT_W1TS), bit, true);
    try expect_event(enable, @intFromPtr(&gpio_regs.ENABLE_W1TS), bit, true);
    try expect_event(release, @intFromPtr(&rtc.PAD_HOLD), 0, true);

    const diagnostic = try microzig.next(sent + 1, &rtc.SLP_REJECT_CAUSE, false);
    const cancel = try microzig.next(diagnostic + 1, &rtc.STATE0, true);
    const disarm = try microzig.next(cancel + 1, &rtc.GPIO_WAKEUP, true);
    const disable = try microzig.next(disarm + 1, &gpio_regs.ENABLE_W1TC, true);
    const restore = try microzig.next(disable + 1, &gpio_regs.OUT_W1TC, true);
    const restore_mux = try microzig.next(disarm + 1, &mux.GPIO[4], true);
    try expect.expect(restore < restore_mux);
    try expect_event(disable, @intFromPtr(&gpio_regs.ENABLE_W1TC), bit, true);
    try expect_event(restore, @intFromPtr(&gpio_regs.OUT_W1TC), bit, true);
    var masked = armed;
    masked.PIN_INT_TYPE = 0;
    masked.PIN_INT_ENA = 0;
    try expect_event(restore + 1, @intFromPtr(&gpio_regs.PIN[4]), raw(masked), true);
    const ack = try microzig.next(restore_mux + 1, &gpio_regs.STATUS_W1TC, true);
    try expect_event(ack, @intFromPtr(&gpio_regs.STATUS_W1TC), bit, true);
    try expect_event(ack + 1, microzig.fence_address, 0, true);
    try expect_event(ack + 2, @intFromPtr(&gpio_regs.PIN[4]), raw(armed), true);
    try expect.expectEqual(@as(u32, 1 << 3), microzig.peek(&gpio_regs.OUT));
    try expect.expectEqual(@as(u32, 1 << 3), microzig.peek(&gpio_regs.ENABLE));
    try expect.expectEqual(@as(u32, 0), microzig.peek(&rtc.PAD_HOLD));
    try expect.expectEqual(@as(u18, 4), diagnostics.reject);
    try expect.expectEqual(@as(u32, 2), diagnostics.interrupt_raw);
    try expect.expectEqual(@as(u32, 0), attempt_record().tag);
}

test "C3 bench preserves a pending caller interrupt on the driven pad" {
    const expect = @import("std").testing;
    microzig.reset();
    record = undefined;
    microzig.sleep_status = 2;
    microzig.seed(&gpio_regs.STATUS, 1 << 4);
    var breadcrumb: Bench.Breadcrumb = .{ .tag = 0, .token = 0 };
    try expect.expectError(error.Rejected, enter(.{
        .usb_policy = .detach,
        .deep_gpio = .{ .high_mask = 1 << 4 },
    }, .{ .request_pending = &breadcrumb, .tag = 1, .token = 2, .drive_wake_pad = 4 }));
    try expect.expectEqual(@as(usize, 0), microzig.writes(&gpio_regs.STATUS_W1TC));
    try expect.expectEqual(@as(u32, 1 << 4), microzig.peek(&gpio_regs.STATUS));
}

test "c3_deep_request_outcome" {
    const expect = @import("std").testing;
    for ([_]enum { stalled, wake_only, late_reject, simultaneous }{ .stalled, .wake_only, .late_reject, .simultaneous }) |scenario| {
        microzig.reset();
        microzig.sleep_status = if (scenario == .simultaneous) 3 else if (scenario == .stalled) 0 else 1;
        microzig.reject_on_final_read = scenario == .late_reject;
        record = .{ .tag = 0, .mask = 0, .complement = 63 };
        var diagnostics: sleep.Diagnostics = .{};
        microzig.rom_cpu_ticks_per_us = 80;
        var undo = Undo.save(false);
        undo.rtc_wake_owned = true;
        undo.option1 = 0;
        var breadcrumb: Bench.Breadcrumb = .{ .tag = 0, .token = 0 };
        const bench: ?Bench = if (scenario == .stalled)
            .{ .request_pending = &breadcrumb, .tag = 0x1234, .token = 0x5678 }
        else
            null;
        var disconnected = try usb.Disconnect.begin(.{}, false);
        const result = if (bench) |options|
            request_bench(.{}, null, &diagnostics, options, &undo, &disconnected)
        else
            request(.{}, null, &diagnostics, &undo, &disconnected);
        const park = scenario == .stalled or scenario == .wake_only;
        try expect.expectEqual(if (park) plan.AttemptResult.parked else .hardware_reject, result);
        try expect.expectEqual(park, microzig.request_live);
        try expect.expectEqual(park, microzig.parked);
        const sent = try microzig.next(0, &rtc.STATE0, true);
        try expect.expect(microzig.log[sent].value >> 31 == 1);
        if (scenario == .stalled) {
            try expect_event(sent - 6, microzig.tag_address, @backingInt(plan.Phase.requested), true);
            try expect_event(sent - 5, microzig.breadcrumb_token_address, 0x5678, true);
            try expect_event(sent - 4, microzig.fence_address, 0, true);
            try expect_event(sent - 3, microzig.breadcrumb_tag_address, 0x1234, true);
            try expect.expectEqual(@as(u32, 0x1234), breadcrumb.tag);
            try expect.expectEqual(@as(u32, 0x5678), breadcrumb.token);
        } else try expect_event(sent - 3, microzig.tag_address, @backingInt(plan.Phase.requested), true);
        try expect_event(sent - 2, microzig.fence_address, 0, true);
        try expect_access(sent - 1, &rtc.STATE0, false);
        try expect.expectEqual(microzig.fence_address, microzig.log[sent + 1].address);
        try expect_access(sent + 2, &rtc.INT_RAW_RTC, false);
        var outcome = sent + 2;
        if (scenario != .simultaneous) {
            try expect.expectEqual(@as(u32, if (scenario == .stalled) 0 else 1), microzig.log[outcome].value);
            try expect_access(sent + 3, &rtc.TIME_UPDATE, false);
            try expect_access(sent + 4, &rtc.TIME_UPDATE, true);
            try expect_event(sent + 5, microzig.delay_address, 10, false);
            try expect_access(sent + 6, &rtc.TIME_HIGH0, false);
            try expect_access(sent + 7, &rtc.TIME_LOW0, false);
            outcome = sent + 8;
            try expect_access(outcome, &rtc.INT_RAW_RTC, false);
        }
        if (park) {
            try expect.expectEqual(@as(u32, if (scenario == .stalled) 0 else 1), microzig.log[outcome].value);
            try expect.expectEqual(microzig.park_address, microzig.log[outcome + 1].address);
            try expect.expectEqual(outcome + 2, microzig.len);
            try expect.expectEqual(@backingInt(plan.Phase.requested), record.tag);
        } else {
            try expect.expectEqual(@as(u32, 3), microzig.log[outcome].value);
            try expect_access(outcome + 1, &rtc.SLP_WAKEUP_CAUSE, false);
            try expect_access(outcome + 2, &rtc.SLP_REJECT_CAUSE, false);
            try expect_access(outcome + 3, &rtc.INT_RAW_RTC, false);
            try expect.expectEqual(@as(u32, 3), microzig.log[outcome + 3].value);
            try expect.expectEqual(@as(u32, 3), diagnostics.interrupt_raw);
            try expect.expectEqual(@as(u32, 4), diagnostics.reject);
            const rollback = try expect_sequence(outcome + 4, .{
                .{ &gpio_regs.IN, false }, .{ &rtc.GPIO_WAKEUP, false },
            });
            try expect_rollback(rollback, true, false, false, false, 80);
            const ack = try microzig.next(rollback, &rtc.INT_CLR_RTC, true);
            try expect.expectEqual(@as(u32, 3), microzig.log[ack].value);
            try expect.expectEqual(@as(u32, 0), microzig.peek(&rtc.INT_RAW_RTC));
            try expect.expectEqual(@as(u32, 0), microzig.peek(&rtc.SLP_REJECT_CAUSE));
            try expect.expectEqual(@as(u32, 0), record.tag);
        }
    }
    for ([_]ResetReason{ .rtc_watchdog, .rtc_watchdog_cpu }) |reason| {
        microzig.reset();
        startup_complete = false;
        record = .{ .tag = @backingInt(plan.Phase.prepare), .mask = 0, .complement = 63 };
        microzig.sleep_status = 1;
        var undo = Undo.save(false);
        var disconnected = try usb.Disconnect.begin(.{}, false);
        try expect.expectEqual(plan.AttemptResult.parked, request(.{}, null, null, &undo, &disconnected));
        try expect.expect(microzig.request_live);
        try expect.expectEqual(@as(u32, 1), microzig.peek(&rtc.INT_RAW_RTC));
        try expect.expectEqual(@backingInt(plan.Phase.requested), record.tag);
        if (reason == .rtc_watchdog) {
            boot = .{ .reset = .deep_sleep, .wake = .{ .raw = 12, .gpio_mask = 16, .gpio = true, .timer = true } };
            microzig.rtc_domain_reset(@backingInt(reason));
        } else microzig.reset_reason = @backingInt(reason);
        const before_boot = microzig.len;
        const saved = record;
        startup_impl();
        const action = try expect_startup_prefix(before_boot, reason, saved);
        if (reason == .rtc_watchdog) {
            try expect_retirement(action);
            try expect.expectEqual(@as(u32, 0), record.tag);
            try expect.expect(!microzig.request_live);
            try expect.expectEqual(@as(u32, 0), microzig.peek(&rtc.INT_RAW_RTC));
            try expect.expectEqual(reason, boot.reset);
            try expect.expectEqual(sleep.WakeCause{ .raw = 0, .timer = false, .gpio = false }, boot.wake);
        } else {
            try expect.expect(microzig.parked and microzig.request_live);
            try expect.expectEqual(@as(usize, 2), microzig.writes(&rtc.WDTCONFIG0));
            try expect.expectEqual(@as(usize, 1), microzig.writes(&rtc.STATE0));
            const end = try expect_sequence(action, .{
                .{ &efuse.RD_REPEAT_DATA1, false }, .{ &rtc.WDTWPROTECT, true },
                .{ &rtc.WDTCONFIG0, true },         .{ &rtc.WDTCONFIG1, true },
                .{ &rtc.WDTFEED, true },            .{ &rtc.WDTCONFIG0, true },
                .{ &rtc.WDTWPROTECT, true },
            });
            const active: @TypeOf(rtc.WDTCONFIG0.read()) = @bitCast(microzig.log[end - 2].value);
            try expect.expect(active.WDT_EN == 1 and active.WDT_PAUSE_IN_SLP == 0 and active.WDT_FLASHBOOT_MOD_EN == 0);
            try expect.expect(active.WDT_STG0 == 4 and active.WDT_STG1 == 0 and active.WDT_STG2 == 0 and active.WDT_STG3 == 0);
            try expect.expectEqual(@as(u32, 68_000), microzig.log[end - 4].value);
            try expect.expectEqual(microzig.park_address, microzig.log[end].address);
            try expect.expectEqual(end + 1, microzig.len);
        }
    }
}

test "c3_deep_next_timer_owner" {
    const expect = @import("std").testing;
    for ([_]bool{ false, true }) |wake_only| {
        microzig.reset();
        plan.replace_compare(io, 24);
        const strobe = try microzig.next(try microzig.next(0, &rtc.SLP_TIMER1, true) + 1, &rtc.SLP_TIMER1, true);
        const ack = try microzig.next(strobe + 1, &rtc.INT_CLR_RTC, true);
        try expect.expectEqual(microzig.fence_address, microzig.log[strobe + 1].address);
        try expect.expectEqual(strobe + 2, ack);
        if (wake_only) rtc.WAKEUP_STATE.write(.{ .RTC_WAKEUP_ENA = 8 }) else rtc.INT_ENA_RTC.write(.{ .RTC_MAIN_TIMER_INT_ENA = 1 });
        microzig.advance_to(24);
        try expect.expectEqual(wake_only, microzig.wake_delivered);
        try expect.expectEqual(!wake_only, microzig.interrupt_delivered);
    }
}

test "incompatible enabled watchdog is rejected before any register writes" {
    const expect = @import("std").testing;
    for ([_]struct { stage0: u3, stage1: u3 }{ .{ .stage0 = 2, .stage1 = 0 }, .{ .stage0 = 4, .stage1 = 2 } }) |actions| {
        microzig.reset();
        microzig.seed(&rtc.WDTCONFIG0, raw(@as(@TypeOf(rtc.WDTCONFIG0.read()), .{
            .WDT_EN = 1,
            .WDT_STG0 = actions.stage0,
            .WDT_STG1 = actions.stage1,
        })));
        microzig.digital = &.{16};
        microzig.seed(&rtc.GPIO_WAKEUP, 16);
        var diagnostics: sleep.Diagnostics = .{};
        try expect.expectError(error.Rejected, enter(.{
            .usb_policy = .detach,
            .timer_ticks = 32,
            .diagnostics = &diagnostics,
        }, null));
        try expect.expectEqual(plan.Refusal{
            .check = .admission,
            .levels = 16,
            .gpio_status = 16,
        }, diagnostics.refusal.?);
        for (microzig.log[0..microzig.len]) |access| try expect.expect(!access.write);
    }
}

test "c3_deep_boot_override" {
    const expect = @import("std").testing;
    microzig.reset();
    record = undefined;
    const original = raw(@as(@TypeOf(rtc.OPTION1.read()), .{ .FORCE_DOWNLOAD_BOOT = 1 }));
    microzig.seed(&rtc.OPTION1, original);
    try expect.expectError(error.TimerExpired, enter(.{ .usb_policy = .detach, .timer_ticks = 1 }, null));
    const clear = try microzig.next(0, &rtc.OPTION1, true);
    const restore = try microzig.next(clear + 1, &rtc.OPTION1, true);
    try expect.expectEqual(@as(u32, 0), microzig.log[clear].value);
    try expect.expectEqual(original, microzig.log[restore].value);
}

test "C3 production timer entry reaches SLEEP_EN again after timer wake" {
    const expect = @import("std").testing;
    for ([_]u1{ 0, 1 }) |watchdog_enabled| {
        microzig.reset_with_raw(1 | 1 << 10);
        startup_complete = false;
        microzig.reset_reason = @backingInt(ResetReason.deep_sleep);
        record = .{ .tag = @backingInt(plan.Phase.requested), .mask = 0, .complement = 63 };
        microzig.seed(&rtc.SLP_WAKEUP_CAUSE, raw(@as(@TypeOf(rtc.SLP_WAKEUP_CAUSE.read()), .{ .WAKEUP_CAUSE = plan.timer_wake })));
        microzig.seed(&rtc.WAKEUP_STATE, @as(u32, plan.timer_wake) << 15);
        microzig.seed(&rtc.SLP_TIMER0, 12);
        microzig.seed_compare(12);
        microzig.old_compare_expires_on_strobe = true;
        microzig.seed(&rtc.WDTCONFIG0, raw(@as(@TypeOf(rtc.WDTCONFIG0.read()), .{
            .WDT_EN = watchdog_enabled,
            .WDT_FLASHBOOT_MOD_EN = 0,
            .WDT_STG0 = 4,
        })));
        microzig.seed(&rtc.WDTCONFIG1, 900_000);
        startup_impl();

        try expect.expectEqual(plan.timer_wake, boot.wake.raw);
        try expect.expectEqual(@as(u32, 0), microzig.peek(&rtc.INT_RAW_RTC));
        try expect.expectEqual(@as(u32, 0), record.tag);
        try expect.expectEqual(@as(u32, 0), microzig.peek(&rtc.WAKEUP_STATE) & (@as(u32, plan.timer_wake) << 15));
        microzig.len = 0;
        microzig.seed(&rtc.OPTION1, raw(@as(@TypeOf(rtc.OPTION1.read()), .{ .FORCE_DOWNLOAD_BOOT = 1 })));
        microzig.sleep_status = 2; // Force a return only after the request write.
        try expect.expectError(error.Rejected, enter(.{ .usb_policy = .detach, .timer_ticks = 32 }, null));
        const override_write = try microzig.next(0, &rtc.OPTION1, true);
        try expect.expectEqual(@as(u32, 0), microzig.log[override_write].value);
        const compare = try expect_entry_compare(32);
        const request_write = try microzig.next(compare, &rtc.STATE0, true);
        try expect.expectEqual(@as(u32, 1), microzig.log[request_write].value >> 31);
        if (watchdog_enabled != 0) {
            try expect.expectEqual(0, microzig.writes(&rtc.WDTCONFIG0));
            try expect.expectEqual(0, microzig.writes(&rtc.WDTCONFIG1));
            try expect.expectEqual(0, microzig.writes(&rtc.WDTFEED));
        }
    }
}

test "C3 wake-pad probe ignores a service raw TX grant" {
    const expect = @import("std").testing;
    microzig.reset();
    microzig.seed(usb_conf0, @bitCast(enabled_usb));
    usb.test_record_sleep_without_host();
    usb.test_sleep_raw_grant();
    const before = usb.test_sleep_snapshot();
    _ = try probe_wake_pad(.gpio4);
    try expect.expectEqualDeep(before, usb.test_sleep_snapshot());
    try expect_usb_untouched();
}

test "C3 cancelled sleep leaves the logger and USB latches unchanged" {
    const expect = @import("std").testing;
    for ([_]usb.TestSleepLoggerMode{ .call_driven, .service, .zero_hold }) |mode| {
        for ([_]bool{ false, true }) |pending_reset| {
            microzig.reset();
            microzig.seed(usb_conf0, @bitCast(enabled_usb));
            usb.test_record_sleep_without_host();
            usb.test_sleep_logger(mode, pending_reset);
            const before = usb.test_sleep_snapshot();
            var attachment: usb.Attachment = .{};
            try expect.expectError(error.TimerExpired, sleep.enter_light_sleep(.{
                .timer_ticks = 1,
                .usb_policy = .detach_and_wait_for_host,
                .usb_reattach = .{ .attachment = &attachment },
            }));
            try expect.expectEqualDeep(before, usb.test_sleep_snapshot());
            try expect.expectEqualDeep(usb.Attachment{}, attachment);
        }
    }
}

test "C3 probe switches pull-up directly to pull-down before restoring the pad" {
    const expect = @import("std").testing;
    microzig.reset();
    microzig.seed(&mux.GPIO[4], 0);
    const samples_per_trial = PadProbe.times_us.len + 2;
    // The input starts low, rises with pull-up, then sticks high after the direct switch.
    var levels: [1 + 4 * samples_per_trial]u32 = undefined;
    @memset(levels[0 .. 1 + samples_per_trial], 0);
    @memset(levels[1 + samples_per_trial ..], 16);
    microzig.digital = &levels;
    const trace = try probe_wake_pad(.gpio4);
    const expected = [_]bool{ true, true, false, true };
    for (PadProbe.steps, trace.trials, expected) |step, trial, passes| {
        try expect.expectEqual(passes, trial.passes(.gpio4, step));
    }

    var pulls: [5]u32 = undefined;
    var count: usize = 0;
    for (microzig.log[0..microzig.len]) |event| {
        if (event.address != @intFromPtr(&mux.GPIO[4]) or !event.write) continue;
        if (count == pulls.len) return error.ExtraMuxWrite;
        pulls[count] = event.value & 0x180;
        count += 1;
    }
    try expect.expectEqualSlices(u32, &.{ 0x80, 0x100, 0x80, 0, 0 }, pulls[0..count]);
}

const usb_conf0 = &peripherals.USB_DEVICE.CONF0;
const enabled_usb = @as(@TypeOf(usb_conf0.read()), .{ .USB_PAD_ENABLE = 1 });

fn rejected_usb_sleep(deep: bool, ticks: u48, host_reset: bool) !void {
    microzig.reset();
    record = undefined;
    microzig.sleep_status = 2;
    microzig.seed(usb_conf0, @bitCast(enabled_usb));
    usb.test_record_sleep(host_reset);
    var diagnostics: sleep.Diagnostics = .{};
    const config: sleep.Config = .{
        .diagnostics = &diagnostics,
        .timer_ticks = ticks,
        .usb_policy = if (host_reset) .detach_and_wait_for_host else .detach,
    };
    if (deep) {
        try @import("std").testing.expectError(error.Rejected, sleep.enter_deep_sleep(config));
    } else {
        try @import("std").testing.expectError(error.Rejected, sleep.enter_light_sleep(config));
    }
    try @import("std").testing.expectEqual(if (host_reset) @as(?bool, true) else null, diagnostics.usb_bus_reset);
}

test "sleep never requests with the pads enabled" {
    const expect = @import("std").testing;
    for ([_]bool{ false, true }) |deep| {
        try rejected_usb_sleep(deep, 32, false);
        var pads_enabled = true;
        var requested = false;
        for (microzig.log[0..microzig.len]) |access| {
            if (!access.write) continue;
            if (access.address == @intFromPtr(usb_conf0)) {
                const pads: @TypeOf(enabled_usb) = @bitCast(access.value);
                pads_enabled = pads.USB_PAD_ENABLE != 0;
            }
            if (access.address == @intFromPtr(&rtc.STATE0) and access.value >> 31 == 1) {
                try expect.expect(!pads_enabled);
                requested = true;
            }
        }
        try expect.expect(requested and pads_enabled);
    }
}

test "the pad write is the last access before the request" {
    const expect = @import("std").testing;
    for ([_]bool{ false, true }) |deep| {
        try rejected_usb_sleep(deep, 32, false);
        const drop = try microzig.next(0, usb_conf0, true);
        const request_index = try microzig.next(drop + 1, &rtc.STATE0, true);
        try expect.expectEqual(drop + 1, request_index);
        const detached: @TypeOf(enabled_usb) = @bitCast(microzig.log[drop].value);
        try expect.expectEqual(@as(@TypeOf(enabled_usb), .{
            .USB_PAD_ENABLE = 0,
            .PAD_PULL_OVERRIDE = 1,
            .DP_PULLUP = 0,
            .DP_PULLDOWN = 1,
            .DM_PULLUP = 0,
            .DM_PULLDOWN = 0,
        }), detached);
    }
}

fn expect_usb_untouched() !void {
    const expect = @import("std").testing;
    try expect.expectEqual(@as(u32, @bitCast(enabled_usb)), microzig.peek(usb_conf0));
    try expect.expectEqual(0, microzig.writes(usb_conf0));
    for (microzig.log[0..microzig.len]) |access|
        try expect.expect(access.address != microzig.delay_address or access.value != 10_000);
}

test "C3 public light and deep sleep classify every error by its USB effects" {
    for ([_]bool{ false, true }) |pending_reset| {
        for ([_]usb.TestSleepLoggerMode{ .call_driven, .service, .zero_hold }) |mode| {
            const zero = mode == .zero_hold;
            const expect = @import("std").testing;
            inline for (@typeInfo(sleep.Error).error_set.error_names.?) |entry| {
                const err: sleep.Error = @field(sleep.Error, entry);
                for ([_]enum { light, deep, bench }{ .light, .deep, .bench }) |path| {
                    const deep = path != .light;
                    var breadcrumb: Bench.Breadcrumb = .{ .tag = 0, .token = 0 };
                    microzig.reset();
                    record = undefined;
                    microzig.seed(usb_conf0, @bitCast(enabled_usb));
                    usb.test_record_sleep_without_host();
                    var diag: sleep.Diagnostics = .{
                        .refusal = .{ .check = .final_timer, .levels = 63, .gpio_status = 63 },
                        .wake = 127,
                        .reject = 127,
                        .interrupt_raw = 127,
                        .usb_bus_reset = true,
                        .timer_entry_ticks = 1 << 40,
                        .timer_compare_readback = 1 << 40,
                    };
                    var config: sleep.Config = .{ .timer_ticks = 32, .usb_policy = .detach_and_wait_for_host, .diagnostics = &diag };
                    const stage: enum { admission, preparation, request } = switch (err) {
                        error.NoWakeSource => stage: {
                            config.timer_ticks = null;
                            break :stage .admission;
                        },
                        error.InvalidTimer => stage: {
                            config.timer_ticks = 0;
                            break :stage .admission;
                        },
                        error.InvalidPin => stage: {
                            config.gpio = .{ .pin = 31, .level = 1 };
                            break :stage .admission;
                        },
                        error.UsbSerialJtagActive => stage: {
                            if (zero) {
                                config.usb_policy = .refuse;
                            } else {
                                if (deep) config.usb_policy = .detach;
                                usb.test_sleep_raw_grant();
                            }
                            break :stage .admission;
                        },
                        error.UnsupportedClock => stage: {
                            microzig.seed(&system.SYSCLK_CONF, raw(@as(@TypeOf(system.SYSCLK_CONF.read()), .{ .SOC_CLK_SEL = 2 })));
                            break :stage .admission;
                        },
                        error.TimerExpired => stage: {
                            config.timer_ticks = 1;
                            break :stage .preparation;
                        },
                        error.Rejected => stage: {
                            microzig.sleep_status = 2;
                            break :stage .request;
                        },
                        error.Timeout => stage: {
                            if (deep) continue; // A stalled deep-sleep FSM parks until reset.
                            break :stage .request;
                        },
                        error.Busy => stage: {
                            try rsa_owner.acquire();
                            break :stage .admission;
                        },
                    };
                    defer rsa_owner.release();
                    const terminal_unowned = stage == .admission or (!deep and stage == .preparation);
                    if (terminal_unowned) {
                        microzig.seed(&rtc.INT_RAW_RTC, 3);
                        microzig.seed(&rtc.SLP_WAKEUP_CAUSE, raw(@as(@TypeOf(rtc.SLP_WAKEUP_CAUSE.read()), .{ .WAKEUP_CAUSE = 4 })));
                        microzig.seed(&rtc.SLP_REJECT_CAUSE, raw(@as(@TypeOf(rtc.SLP_REJECT_CAUSE.read()), .{ .REJECT_CAUSE = 4 })));
                    }
                    usb.test_sleep_logger(mode, stage != .request and pending_reset);
                    const usb_before = usb.test_sleep_snapshot();
                    const before = usb.test_sleep_usb_time();
                    if (path == .bench) {
                        try expect.expectError(err, sleep.enter_deep_sleep_bench(config, .{
                            .request_pending = &breadcrumb,
                            .tag = 1,
                            .token = 2,
                        }));
                        if (stage != .request) try expect.expectEqualDeep(Bench.Breadcrumb{ .tag = 0, .token = 0 }, breadcrumb);
                    } else if (deep) {
                        try expect.expectError(err, sleep.enter_deep_sleep(config));
                    } else {
                        try expect.expectError(err, sleep.enter_light_sleep(config));
                    }
                    if (stage != .request) try expect.expectEqualDeep(usb_before, usb.test_sleep_snapshot());
                    if (terminal_unowned) {
                        try expect.expectEqual(3, microzig.peek(&rtc.INT_RAW_RTC) & 3);
                        try expect.expectEqual(4, rtc.SLP_WAKEUP_CAUSE.read().WAKEUP_CAUSE);
                        try expect.expectEqual(4, rtc.SLP_REJECT_CAUSE.read().REJECT_CAUSE);
                    }
                    try expect.expect(diag.wake != 127 and diag.reject != 127 and diag.interrupt_raw != 127);
                    try expect.expect(!@import("std").meta.eql(diag.refusal, @as(?plan.Refusal, .{ .check = .final_timer, .levels = 63, .gpio_status = 63 })));
                    try expect.expect(diag.timer_entry_ticks != 1 << 40 and diag.timer_compare_readback != 1 << 40);
                    try expect.expectEqual(null, diag.usb_bus_reset);
                    try expect.expectEqual(stage != .admission, usb.test_sleep_usb_prepared());
                    if (stage == .admission) {
                        try usb.test_expect_no_usb_aux_accesses();
                        try expect.expectEqual(before, usb.test_sleep_usb_time());
                        var reads: usize = 0;
                        for (microzig.log[0..microzig.len]) |access| {
                            if (access.address == @intFromPtr(usb_conf0) and !access.write) reads += 1;
                        }
                        try expect.expectEqual(@as(usize, @intFromBool(err == error.UsbSerialJtagActive)), reads);
                    }
                    if (stage == .request) {
                        const drop = try microzig.next(0, usb_conf0, true);
                        const restore = try microzig.next(drop + 1, usb_conf0, true);
                        const hold = for (microzig.log[drop + 1 .. restore], drop + 1..) |access, index| {
                            if (access.address == microzig.delay_address and access.value == 10_000) break index;
                        } else return error.MissingDetachHold;
                        try expect.expect(hold < restore);
                        if (path == .deep) {
                            const stopped = try microzig.next(drop + 1, &rtc.WDTCONFIG0, true);
                            const watchdog: @TypeOf(rtc.WDTCONFIG0.read()) = @bitCast(microzig.log[stopped].value);
                            try expect.expectEqual(0, watchdog.WDT_EN);
                            try expect.expect(stopped < hold);
                        }
                    } else {
                        try expect_usb_untouched();
                    }
                }
            }
        }
    }
}

test "C3 deep final pad checks keep USB attached on a late active wake level" {
    const expect = @import("std").testing;
    for ([_]usb.TestSleepLoggerMode{ .call_driven, .service, .zero_hold }) |mode| {
        for ([_]bool{ false, true }) |bench| {
            microzig.reset();
            record = undefined;
            microzig.seed(usb_conf0, @bitCast(enabled_usb));
            microzig.digital = &.{ 0, 0, 0, 16, 0 };
            usb.test_record_sleep_without_host();
            usb.test_sleep_logger(mode, true);
            const before = usb.test_sleep_snapshot();
            var diagnostics: sleep.Diagnostics = .{};
            const config: sleep.Config = .{
                .usb_policy = .detach_and_wait_for_host,
                .deep_gpio = .{ .high_mask = 16 },
                .diagnostics = &diagnostics,
            };
            var breadcrumb: Bench.Breadcrumb = .{ .tag = 0, .token = 0 };
            if (bench) {
                try expect.expectError(error.Rejected, sleep.enter_deep_sleep_bench(config, .{
                    .request_pending = &breadcrumb,
                    .tag = 1,
                    .token = 2,
                }));
                try expect.expectEqualDeep(Bench.Breadcrumb{ .tag = 0, .token = 0 }, breadcrumb);
            } else {
                try expect.expectError(error.Rejected, sleep.enter_deep_sleep(config));
            }
            try expect.expect(usb.test_sleep_usb_prepared());
            try expect.expectEqual(null, diagnostics.usb_bus_reset);
            try expect_usb_untouched();
            try expect.expectEqualDeep(before, usb.test_sleep_snapshot());
        }
    }
}

test "C3 deep resource refusals do not detach USB" {
    const expect = @import("std").testing;
    const config: sleep.Config = .{ .timer_ticks = 32, .usb_policy = .detach_and_wait_for_host, .deep_gpio = .{ .high_mask = 16 } };
    for ([_]enum { held_wake_pad, held_flash, incompatible_watchdog, crystal }{ .held_wake_pad, .held_flash, .incompatible_watchdog, .crystal }) |resource| {
        microzig.reset();
        record = undefined;
        microzig.seed(usb_conf0, @bitCast(enabled_usb));
        usb.test_record_sleep_without_host();
        var attempt = config;
        const expected: sleep.Error = switch (resource) {
            .held_wake_pad => blk: {
                microzig.seed(&rtc.PAD_HOLD, 16);
                break :blk error.Rejected;
            },
            .held_flash => blk: {
                microzig.seed(&rtc.DIG_PAD_HOLD, 1 << 12);
                break :blk error.Rejected;
            },
            .incompatible_watchdog => blk: {
                microzig.seed(&rtc.WDTCONFIG0, raw(@as(@TypeOf(rtc.WDTCONFIG0.read()), .{ .WDT_EN = 1 })));
                break :blk error.Rejected;
            },
            .crystal => blk: {
                attempt.deep_gpio = .{ .high_mask = 1 };
                attempt.deep_gpio01_available = 1;
                break :blk error.InvalidPin;
            },
        };
        const before = usb.test_sleep_usb_time();
        try expect.expectError(expected, sleep.enter_deep_sleep(attempt));
        try expect.expect(!usb.test_sleep_usb_prepared());
        try expect.expectEqual(before, usb.test_sleep_usb_time());
        try expect_usb_untouched();
    }
}

test "a short timed sleep is not expired by the detach" {
    try rejected_usb_sleep(true, 8, false);
    try rejected_usb_sleep(false, 8, false);
}

test "usb waits follow the sleep watchdog release" {
    const expect = @import("std").testing;
    try rejected_usb_sleep(true, 32, true);
    const drop = try microzig.next(0, usb_conf0, true);
    const stopped = try microzig.next(drop + 1, &rtc.WDTCONFIG0, true);
    const watchdog: @TypeOf(rtc.WDTCONFIG0.read()) = @bitCast(microzig.log[stopped].value);
    try expect.expectEqual(0, watchdog.WDT_EN);
    const hold = try microzig.next(stopped + 1, @as(*const u8, @ptrFromInt(microzig.delay_address)), false);
    try expect.expectEqual(10_000, microzig.log[hold].value);
    const reset = try microzig.next(hold + 1, @as(*const u8, @ptrFromInt(microzig.usb_sleep_trace.reset_address)), false);
    try expect.expect(reset > hold and hold > stopped);
}

test "C3 deep sleep refuses enabled pads by default" {
    microzig.reset();
    record = undefined;
    microzig.seed(usb_conf0, @bitCast(enabled_usb));
    usb.test_record_sleep(true);
    try @import("std").testing.expectError(error.UsbSerialJtagActive, enter(.{
        .timer_ticks = 32,
    }, null));
    try expect_usb_untouched();
}

test "C3 pads-off sleep and reconnect read only CONF0" {
    for ([_]bool{ false, true }) |zero| {
        const expect = @import("std").testing;
        for ([_]bool{ false, true }) |busy| {
            inline for (@typeInfo(sleep.USB_Policy).@"enum".field_values) |value| {
                for ([_]enum { light, deep, bench }{ .light, .deep, .bench }) |path| {
                    microzig.reset();
                    record = undefined;
                    microzig.sleep_status = 2;
                    usb.test_record_sleep_without_host();
                    usb.test_sleep_zero_hold(zero);
                    usb.test_sleep_busy_logger(busy);
                    defer usb.test_sleep_busy_logger(false);
                    const before = usb.test_sleep_usb_time();
                    var diag: sleep.Diagnostics = .{};
                    const config: sleep.Config = .{ .timer_ticks = 32, .usb_policy = @fromBackingInt(@intCast(value)), .diagnostics = &diag };
                    if (path == .bench) {
                        var breadcrumb: Bench.Breadcrumb = .{ .tag = 0, .token = 0 };
                        try expect.expectError(error.Rejected, sleep.enter_deep_sleep_bench(config, .{
                            .request_pending = &breadcrumb,
                            .tag = 1,
                            .token = 2,
                        }));
                    } else if (path == .deep) {
                        try expect.expectError(error.Rejected, sleep.enter_deep_sleep(config));
                    } else {
                        try expect.expectError(error.Rejected, sleep.enter_light_sleep(config));
                    }
                    try expect.expectEqual(null, diag.usb_bus_reset);
                    try expect_c3_pads_off(before);
                }
            }
        }
        microzig.reset();
        usb.test_record_sleep_without_host();
        usb.test_sleep_zero_hold(zero);
        const before = usb.test_sleep_usb_time();
        try expect.expectEqual(null, try usb.reconnect(.{}));
        try expect_c3_pads_off(before);
    }
}

fn expect_c3_pads_off(before: u64) !void {
    const expect = @import("std").testing;
    var reads: usize = 0;
    for (microzig.log[0..microzig.len]) |access| {
        if (access.address == @intFromPtr(usb_conf0)) {
            try expect.expect(!access.write);
            reads += 1;
        }
    }
    try expect.expectEqual(1, reads);
    try expect.expectEqual(before, usb.test_sleep_usb_time());
    try usb.test_expect_no_usb_aux_accesses();
}
