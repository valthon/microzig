//! ESP-IDF v6.1.1 esp_hal_pmu/esp32p4/include/hal/ldo_ll.h.
//! Phase 1 selects the 3300 mV rail bypass for the SD I/O bank.
const microzig = @import("microzig");
const regs = microzig.chip.peripherals.P4_LDO;

pub const Channel = enum {
    vo1,
    vo2,
    vo3,
    vo4,

    pub fn enable(comptime channel: Channel, millivolts: u16) error{ UnsupportedVoltage, LdoReadback }!void {
        if (millivolts != 3300) return error.UnsupportedVoltage;
        const cs = microzig.interrupt.enter_critical_section();
        defer cs.leave();
        const reg = register(channel);
        reg.modify(.{ .FORCE_TIEH_SEL = 1, .TIEH_SEL = 0, .TIEH = 1, .TIEH_POS_EN = 0, .TIEH_NEG_EN = 0 });
        if (channel == .vo1 and @import("efuse_p4.zig").revision().major >= 1) {
            const regulator = &microzig.chip.peripherals.PMU.HP_ACTIVE_HP_REGULATOR0;
            const old = regulator.read().HP_ACTIVE_HP_REGULATOR_SLP_MEM_DBIAS;
            regulator.modify(.{ .HP_ACTIVE_HP_REGULATOR_SLP_MEM_DBIAS = old | 8 });
        }
        reg.modify(.{ .XPD = 1 });
        if (!is_rail_enabled(channel)) return error.LdoReadback;
    }

    pub fn is_rail_enabled(comptime channel: Channel) bool {
        const state = register(channel).read();
        return state.XPD != 0 and state.FORCE_TIEH_SEL != 0 and state.TIEH_SEL == 0 and state.TIEH != 0;
    }

    fn register(comptime channel: Channel) switch (channel) {
        .vo1 => @TypeOf(&regs.VO1),
        .vo2 => @TypeOf(&regs.VO2),
        .vo3 => @TypeOf(&regs.VO3),
        .vo4 => @TypeOf(&regs.VO4),
    } {
        return switch (channel) {
            .vo1 => &regs.VO1,
            .vo2 => &regs.VO2,
            .vo3 => &regs.VO3,
            .vo4 => &regs.VO4,
        };
    }
};
