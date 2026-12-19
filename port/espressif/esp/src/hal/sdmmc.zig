//! Slot 0, 3.3 V SDR host for ESP32-P4. See docs/design/esp32-p4-sd-card.md.
const std = @import("std");
const microzig = @import("microzig");
const hal = microzig.hal;
const shared = @import("shared-registers");
const controller = @import("sdmmc/controller.zig");
const logic = @import("sdmmc/logic.zig");
const cache = @import("cache_p4.zig");
const p = microzig.chip.peripherals;

pub const Host = controller.Controller(Backend, microzig.drivers.base.SD_Host);
const Backend = struct {
    pub const SetupError = error{ UnsupportedVoltage, LdoReadback };
    pub fn read(_: *Backend, comptime reg: controller.Register) u32 {
        return @field(p.SDHOST, @tagName(reg)).raw;
    }
    pub fn write(_: *Backend, comptime reg: controller.Register, value: u32) void {
        @field(p.SDHOST, @tagName(reg)).write_raw(value);
    }
    pub fn now_us(_: *Backend) u64 {
        return hal.time.get_time_since_boot().to_us();
    }
    pub fn setup(self: *Backend) SetupError!void {
        try hal.ldo.Channel.vo4.enable(3300);
        hal.clocks.enable(.sdmmc);
        self.reset();
        inline for (.{ 43, 44, 39, 40, 41, 42 }) |number| {
            const pin = hal.gpio.num(number);
            pin.apply(.{ .input_enable = true, .drive_strength = .@"40mA", .pull = if (number == 43) .disabled else .up });
            pin.set_function(.function0);
        }
        p.SDHOST.CLK_EDGE_SEL.write_raw(1 << 23); // low-speed clock, no DLL
    }
    pub fn reset(_: *Backend) void {
        const reg = &p.LP_AON_CLKRST.LP_AONCLKRST_HP_SDMMC_EMAC_RST_CTRL;
        const bit = @as(u32, 1) << @bitOffsetOf(@TypeOf(reg.read()), "LP_AONCLKRST_RST_EN_SDMMC");
        const word: shared.VolatileWord = .{ .ptr = &reg.raw };
        const cs = microzig.interrupt.enter_critical_section();
        defer cs.leave();
        shared.guarded_update(microzig.interrupt, word, 0, bit);
        shared.guarded_update(microzig.interrupt, word, bit, 0);
    }
    pub fn shutdown(_: *Backend) void {
        inline for (.{ 43, 44, 39, 40, 41, 42 }) |number| {
            const pin = hal.gpio.num(number);
            pin.apply(.{ .input_enable = true });
        }
        shared.guarded_modify(microzig.interrupt, &p.HP_SYS_CLKRST.PERI_CLK_CTRL01, .{ .REG_SDIO_LS_CLK_EN = 0 });
        shared.guarded_modify(microzig.interrupt, &p.HP_SYS_CLKRST.SOC_CLK_CTRL1, .{ .REG_SDMMC_SYS_CLK_EN = 0 });
    }
    // IDF v6.1.1 P4 sdmmc_ll_set_clock_div / init_phase_delay.
    pub fn set_divider(_: *Backend, div: u5) void {
        {
            const cs = microzig.interrupt.enter_critical_section();
            defer cs.leave();
            p.HP_SYS_CLKRST.PERI_CLK_CTRL01.modify(.{ .REG_SDIO_LS_CLK_SRC_SEL = 0, .REG_SDIO_LS_CLK_EN = 1, .REG_SDIO_HS_MODE = @intFromBool(div == 1) });
            p.HP_SYS_CLKRST.PERI_CLK_CTRL02.modify(.{
                .REG_SDIO_LS_CLK_EDGE_H = if (div == 1) 0 else @as(u4, @intCast(div / 2 - 1)),
                .REG_SDIO_LS_CLK_EDGE_N = @as(u4, @intCast(div - 1)),
                .REG_SDIO_LS_CLK_EDGE_L = @as(u4, @intCast(div - 1)),
                .REG_SDIO_LS_DRV_CLK_EN = 1,
                .REG_SDIO_LS_SAM_CLK_EN = 1,
                .REG_SDIO_LS_SLF_CLK_EN = 1,
                .REG_SDIO_LS_DRV_CLK_EDGE_SEL = 1,
                .REG_SDIO_LS_SAM_CLK_EDGE_SEL = 0,
                .REG_SDIO_LS_SLF_CLK_EDGE_SEL = 0,
                .REG_SDIO_LS_CLK_EDGE_CFG_UPDATE = 1,
            });
            p.HP_SYS_CLKRST.PERI_CLK_CTRL02.modify(.{ .REG_SDIO_LS_CLK_EDGE_CFG_UPDATE = 0 });
        }
        // IDF sd_host_set_clk_div: allow the new parent clock to propagate.
        hal.time.sleep_us(11);
    }
    pub fn capable(_: *const Backend, bytes: []const u8) bool {
        const addr = @intFromPtr(bytes.ptr);
        const len = (std.math.add(usize, bytes.len, 63) catch return false) & ~@as(usize, 63);
        return addr % 64 == 0 and cache.in_app_ram(@import("p4_revision.zig").family, addr, len);
    }
    pub fn address(_: *Backend, ptr: anytype) u32 {
        return @intCast(@intFromPtr(ptr));
    }
    pub fn prepare_chain(_: *Backend, chain: *logic.Chain) void {
        cache.writeback_invalidate(std.mem.asBytes(chain));
    }
    pub fn alias(_: *Backend, chain: *logic.Chain) *volatile logic.Chain {
        return @ptrCast(@alignCast(cache.uncached_alias(std.mem.asBytes(chain)).ptr));
    }
    pub fn fence(_: *Backend) void {
        asm volatile ("fence iorw, iorw" ::: .{ .memory = true });
    }
    pub fn sync(_: *Backend, bytes: []const u8, op: enum { writeback, writeback_invalidate, invalidate }) void {
        const rounded = bytes.ptr[0..std.mem.alignForward(usize, bytes.len, 64)];
        switch (op) {
            .writeback => cache.writeback(rounded),
            .writeback_invalidate => cache.writeback_invalidate(rounded),
            .invalidate => cache.invalidate(rounded),
        }
    }
};
