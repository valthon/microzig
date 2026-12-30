//! SAMD21 startup table. The target and host model run the same sequence.
const clock = @import("clock_config.zig");

pub const Wait = enum { osc8m, gclk_idle, handoff_before, handoff_after, handoff_sync, gclk_reset, dmac_disabled, nvm_ready, apb_ready, cpu_ready, dfll_enable, dfll_mul, dfll_value, main_div, main_sync };
pub const Error = error{
    DmacDisableTimeout,
    NvmReadyTimeout,
    BusDividerTimeout,
    Osc8mTimeout,
    GclkBusy,
    HandoffTimeout,
    GclkResetTimeout,
    DfllEnableTimeout,
    DfllMultiplierTimeout,
    DfllValueTimeout,
    MainDividerTimeout,
    MainClockTimeout,
};

pub fn run(io: anytype, comptime config: clock.Config, comptime systick: bool) Error!void {
    const rws = clock.wait_states(config.nominal_hz(), config.min_supply_mv);
    io.mask_interrupts();
    io.stop_systick();
    io.clear_systick();
    io.clear_system_pending();
    io.reset_sleep_control();
    io.disable_nvic();
    io.clear_nvic();
    io.reset_priorities();
    io.install_vectors();
    io.unlock_pm();
    inline for (.{ .ahb, .apba, .apbb, .apbc }) |bus| io.reset_bus_mask(bus);
    io.unlock_startup_peripherals();
    io.disable_dmac();
    if (!io.wait(.dmac_disabled)) return error.DmacDisableTimeout;
    if (!io.wait(.nvm_ready)) return error.NvmReadyTimeout;
    io.reset_pm_sleep();
    io.disable_startup_interrupt_sources();
    io.set_flash_control(flash_control(@max(io.flash_wait_states(), rws)));
    io.request_osc8m(config.source == .osc8m);
    if (!io.wait(.osc8m)) return error.Osc8mTimeout;
    if (!io.wait(.gclk_idle)) return error.GclkBusy;
    if (io.main_is_dfll()) {
        // ER 1.2.3. Inherited USB recovery can make DFLLRDY unreliable.
        _ = io.wait(.handoff_before);
        io.set_dfll(.on_demand);
        _ = io.wait(.handoff_after);
    }
    io.set_main_source(.osc8m);
    if (!io.wait(.handoff_sync)) return error.HandoffTimeout;
    const rtc_has_clock = io.rtc_has_clock();
    io.reset_gclk();
    if (!io.wait(.gclk_reset)) return error.GclkResetTimeout;
    // In every image, so that the date outlives one that does not use the RTC.
    if (rtc_has_clock) io.reconnect_rtc();
    // DS 16.6.2.4. No APB clock may run faster than the CPU.
    if (io.set_bus_divider(.cpu) and !io.wait(.cpu_ready)) return error.BusDividerTimeout;
    var apb_changed = false;
    inline for (.{ .apba, .apbb, .apbc }) |bus| apb_changed = io.set_bus_divider(bus) or apb_changed;
    if (apb_changed and !io.wait(.apb_ready)) return error.BusDividerTimeout;

    // ER 1.2.1. Request the DFLL before polling its ready bit.
    io.set_dfll(.open_loop);
    if (!io.wait(.dfll_enable)) return error.DfllEnableTimeout;
    if (config.source == .osc8m) {
        io.set_dfll(.off);
    } else {
        if (config.source == .dfll48m_usb) {
            io.set_dfll_multiplier();
            if (!io.wait(.dfll_mul)) return error.DfllMultiplierTimeout;
        }
        io.set_dfll_value(config.fine);
        if (!io.wait(.dfll_value)) return error.DfllValueTimeout;
        if (config.source == .dfll48m_usb) io.set_dfll(.usb_recovery);

        io.release_osc8m();
        io.set_main_divider();
        if (!io.wait(.main_div)) return error.MainDividerTimeout;
        io.set_main_source(.dfll);
        if (!io.wait(.main_sync)) return error.MainClockTimeout;
    }

    io.set_flash_control(flash_control(rws));
    io.clear_nvic();
    if (systick) io.start_systick();
    io.enable_watchdog_line();
    io.enable_interrupts();
}

/// NVMCTRL.CTRLB (DS 22.8.2), with the cache on. MANW is set. With another SLEEPPRM than DISABLED the chip may not wake from
/// Standby, Idle 1 and Idle 2 (ER 1.14.2), or may run a corrupted instruction after a Standby (ER 1.5.8).
fn flash_control(wait_states: u4) u32 {
    return 0x380 | @as(u32, wait_states) << 1;
}

pub const Dfll = enum { off, on_demand, open_loop, usb_recovery };
pub const MainSource = enum { osc8m, dfll };
pub const BusDivider = enum { cpu, apba, apbb, apbc };
pub const BusMask = enum { ahb, apba, apbb, apbc };
