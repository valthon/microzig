//! ESP32-C3/C6/H2 timer0 in each timer group.
//! H2 TRM v1.2 §§13.3, 13.6; C3 TRM v1.4 §§11.2–11.3; C6 TRM v1.2 §§14.2–14.3.
//! The caller owns configuration and must serialize it with any interrupt handler.

const shared = @import("shared-registers");
const chip = @import("compatibility.zig").chip;
const chip_specific = switch (chip) {
    .esp32_s31 => @compileError("hal.timer is not ported to ESP32-S31"),
    .esp32_p4 => @compileError("hal.timer is not ported to ESP32-P4"),
    .esp32_c3 => @import("timer/esp32_c3.zig"),
    .esp32_c6, .esp32_h2 => @import("timer/esp32_c6.zig"),
};

const microzig = @import("microzig");
const system = @import("system.zig");
const peripherals = microzig.chip.peripherals;

pub const Group = enum(u1) {
    timg0,
    timg1,

    pub fn registers(self: Group) @TypeOf(peripherals.TIMG0) {
        return switch (self) {
            .timg0 => peripherals.TIMG0,
            .timg1 => @ptrCast(peripherals.TIMG1),
        };
    }

    /// Enables the group without resetting an active timer or watchdog.
    /// On C3 and C6, `hal.system.init` holds both groups in reset. Leaving reset restores
    /// TIMG_WDT_FLASHBOOT_MOD_EN = 1: the MWDT then runs its flash-boot stage 0
    /// although WDT_EN = 0 (C3 TRM v1.4 §12.2.2.4, register 11.10; C6 TRM v1.2
    /// §15.2.2.4, register 14.10; H2 TRM v1.2 §13.6). When releasing reset, clear it
    /// atomically with respect to interrupts. An active MWDT is never touched.
    pub fn enable_clock(self: Group) void {
        const cs = microzig.interrupt.enter_critical_section();
        defer cs.leave();
        const was_reset = switch (chip) {
            .esp32_s31 => @compileError("hal.timer is not ported to ESP32-S31"),
            .esp32_p4 => @compileError("hal.timer is not ported to ESP32-P4"),
            .esp32_c3 => switch (self) {
                .timg0 => peripherals.SYSTEM.PERIP_RST_EN0.read().TIMERGROUP_RST != 0,
                .timg1 => peripherals.SYSTEM.PERIP_RST_EN0.read().TIMERGROUP1_RST != 0,
            },
            .esp32_c6, .esp32_h2 => switch (self) {
                .timg0 => peripherals.PCR.TIMERGROUP0_CONF.read().TG0_RST_EN != 0,
                .timg1 => peripherals.PCR.TIMERGROUP1_CONF.read().TG1_RST_EN != 0,
            },
        };
        system.enable_clocks_and_release_reset(switch (self) {
            .timg0 => .{ .timergroup0 = true },
            .timg1 => .{ .timergroup1 = true },
        });
        if (!was_reset) return;
        const r = self.registers();
        const protection = shared.unlock(&r.WDTWPROTECT, 0x50d83aa1);
        defer protection.lock();
        shared.modify(&r.WDTCONFIG0, .{ .WDT_FLASHBOOT_MOD_EN = 0 });
        shared.modify(&r.WDTCONFIG0, .{ .WDT_CONF_UPDATE_EN = 1 });
    }

    pub fn interrupt_source(self: Group) microzig.cpu.interrupt.Source {
        // H2 uses the C6 source names (ESP-IDF v6.1.1 soc/esp32h2/include/soc/interrupts.h).
        return switch (self) {
            .timg0 => if (chip == .esp32_c3) .tg0_t0_level else .tg0_t0,
            .timg1 => if (chip == .esp32_c3) .tg1_t0_level else .tg1_t0,
        };
    }

    pub const Config = struct {
        /// Zero encodes 65536; one and two both divide by two
        /// (C3 TRM v1.4 §11.2.1; C6 TRM v1.2 §14.3.1).
        divider: u16 = if (chip == .esp32_h2) 48 else 80,
        /// Select 40 MHz XTAL instead of 80 MHz APB (C3) / PLL_F80M (C6).
        /// On H2, select 32 MHz XTAL instead of 48 MHz PLL_F48M.
        use_xtal: bool = false,
        increase: bool = true,
    };

    /// Configures a stopped timer with alarm and auto-reload disabled.
    pub fn configure(self: Group, config: Config) void {
        self.enable_clock();
        const r = self.registers();
        shared.guarded_modify(microzig.interrupt, &r.REGCLK, .{ .TIMER_CLK_IS_ACTIVE = 1 });
        self.set_enabled(false);
        if (chip == .esp32_h2) {
            // ESP-IDF v6.1.1 esp_hal_timg/esp32h2/include/hal/timer_ll.h:
            // mux 0 = XTAL, mux 2 = PLL_F48M. The timer registers match C6.
            const sel: u2 = if (config.use_xtal) 0 else 2;
            const pcr = peripherals.PCR;
            switch (self) {
                .timg0 => pcr.TIMERGROUP0_TIMER_CLK_CONF.modify(.{ .TG0_TIMER_CLK_SEL = sel, .TG0_TIMER_CLK_EN = 1 }),
                .timg1 => pcr.TIMERGROUP1_TIMER_CLK_CONF.modify(.{ .TG1_TIMER_CLK_SEL = sel, .TG1_TIMER_CLK_EN = 1 }),
            }
            r.TCONFIG.write(.{
                .T_AUTORELOAD = 0,
                .T_DIVIDER = config.divider,
                .T_INCREASE = @intFromBool(config.increase),
            });
        } else {
            chip_specific.configure_timer(self, config);
        }
        chip_specific.reset_divider(r);
        self.set_interrupt_enabled(false);
        self.clear_interrupt();
        self.set_reload(0);
        self.reload();
    }

    pub fn set_enabled(self: Group, enabled: bool) void {
        chip_specific.set_enabled(self.registers(), enabled);
    }

    /// Bounded latch wait; the caller must serialize concurrent snapshot requests.
    pub fn read(self: Group) error{Timeout}!u54 {
        return chip_specific.read(self.registers());
    }

    pub fn set_reload(self: Group, value: u54) void {
        chip_specific.set_reload(self.registers(), value);
    }

    pub fn reload(self: Group) void {
        chip_specific.reload(self.registers());
    }

    /// Disables the comparator while updating its two halves; call arm_alarm next.
    pub fn set_alarm(self: Group, value: u54, auto_reload: bool) void {
        chip_specific.set_alarm(self.registers(), value, auto_reload);
    }

    /// Hardware clears alarm enable on every firing, including auto-reload mode.
    pub fn arm_alarm(self: Group) void {
        chip_specific.arm_alarm(self.registers());
    }

    pub fn set_interrupt_enabled(self: Group, enabled: bool) void {
        // H2 TRM v1.2 §13.6: timer and watchdog enables share this R/W word.
        shared.guarded_modify(microzig.interrupt, &self.registers().INT_ENA_TIMERS, .{ .T0_INT_ENA = @intFromBool(enabled) });
    }

    pub fn interrupt_raw(self: Group) bool {
        return self.registers().INT_RAW_TIMERS.read().T0_INT_RAW != 0;
    }

    pub fn interrupt_status(self: Group) bool {
        return self.registers().INT_ST_TIMERS.read().T0_INT_ST != 0;
    }

    pub fn clear_interrupt(self: Group) void {
        self.registers().INT_CLR_TIMERS.write(.{ .T0_INT_CLR = 1, .WDT_INT_CLR = 0 });
    }
};
