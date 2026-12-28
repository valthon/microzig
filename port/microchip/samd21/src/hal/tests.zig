const std = @import("std");
const startup = @import("startup.zig");

test {
    _ = @import("clock_channels.zig");
    _ = @import("clock_config.zig");
    _ = @import("ticks.zig");
    _ = @import("flash.zig");
    _ = @import("gpio_pad.zig");
    _ = @import("events.zig");
    _ = @import("dmac_rules.zig");
    _ = @import("dmac_tests.zig");
    _ = @import("adc.zig");
    _ = @import("adc_tests.zig");
    _ = @import("eic.zig");
    _ = @import("eic_tests.zig");
    _ = @import("infrared.zig");
    _ = @import("infrared_tests.zig");
    _ = @import("sercom.zig");
    _ = @import("sercom_rates.zig");
    _ = @import("sercom_tests.zig");
    _ = @import("i2c_steps.zig");
    _ = @import("i2c_tests.zig");
    _ = @import("drivers_tests.zig");
    _ = @import("spi.zig");
    _ = @import("spi_tests.zig");
    _ = @import("uart.zig");
    _ = @import("uart_tests.zig");
    _ = @import("ws2812.zig");
    _ = @import("ws2812_tests.zig");
    _ = @import("ptc_tests.zig");
    _ = @import("pdm_decimator.zig");
    _ = @import("pdm_microphone_tests.zig");
    _ = @import("dac_audio_tests.zig");
    _ = @import("usb.zig");
    _ = @import("usb_tests.zig");
}

const Fake = struct {
    events: [64][]const u8 = undefined,
    count: usize = 0,
    masked: bool = false,
    tick_running: bool = false,
    tick_counter: u24 = 0,
    tick_pending: bool = false,
    pendsv_pending: bool = false,
    scr: u32 = 0,
    exception_priorities: [2]u32 = @splat(0),
    irq_priorities: [32]u8 = @splat(0),
    startup_interrupt_sources: bool = false,
    pm_sleep: u2 = 0,
    dmac_enabled: bool = false,
    gates: [4]u32 = .{ 0x7f, 0x7f, 0x7f, 0x10000 },
    startup_pac_bits: [2]u32 = @splat(0),
    dividers: [4]u3 = @splat(0),
    dividers_changed: bool = false,
    nvic_enabled: bool = false,
    nvic_pending: bool = false,
    vectors_installed: bool = false,
    flash_rws: u4 = 0,
    manual_write: bool = false,
    osc_on_demand: bool = true,
    osc_full_rate: bool = false,
    main_source: startup.MainSource = .osc8m,
    dfll: startup.Dfll = .off,
    failed_wait: ?startup.Wait = null,

    const inherited: Fake = .{
        .masked = true,
        .tick_running = true,
        .tick_counter = 92,
        .tick_pending = true,
        .pendsv_pending = true,
        .scr = 0x16,
        .exception_priorities = @splat(0xc0c0c0c0),
        .irq_priorities = @splat(0xc0),
        .startup_interrupt_sources = true,
        .pm_sleep = 2,
        .gates = .{ 0x11, 0x03, 0, 0xfff7f },
        .dmac_enabled = true,
        .startup_pac_bits = .{ 0x0e, 0x1c },
        .dividers = @splat(7),
        .nvic_enabled = true,
        .nvic_pending = true,
        .flash_rws = 3,
        .main_source = .dfll,
        .dfll = .usb_recovery,
    };

    fn record(model: *Fake, event: []const u8) void {
        model.events[model.count] = event;
        model.count += 1;
    }

    pub fn mask_interrupts(model: *Fake) void {
        model.masked = true;
        model.record("mask");
    }
    pub fn stop_systick(model: *Fake) void {
        std.debug.assert(model.masked);
        model.tick_running = false;
        model.record("stop tick");
    }
    pub fn clear_systick(model: *Fake) void {
        std.debug.assert(!model.tick_running);
        model.tick_counter = 0;
        model.record("clear tick");
    }
    pub fn clear_system_pending(model: *Fake) void {
        model.tick_pending = false;
        model.pendsv_pending = false;
        model.record("clear system pending");
    }
    pub fn disable_nvic(model: *Fake) void {
        model.nvic_enabled = false;
        model.record("disable NVIC");
    }
    pub fn clear_nvic(model: *Fake) void {
        model.nvic_pending = false;
        model.record("clear NVIC");
    }
    pub fn install_vectors(model: *Fake) void {
        std.debug.assert(model.masked and !model.nvic_enabled and !model.nvic_pending);
        model.vectors_installed = true;
        model.record("vectors");
    }
    pub fn reset_sleep_control(model: *Fake) void {
        model.scr = 0;
        model.record("reset SCR");
    }
    pub fn reset_priorities(model: *Fake) void {
        model.exception_priorities = @splat(0);
        model.irq_priorities = @splat(0);
        model.record("reset priorities");
    }
    pub fn unlock_pm(model: *Fake) void {
        model.startup_pac_bits[0] &= ~@as(u32, 2);
        model.record("unlock PM");
    }
    pub fn reset_bus_mask(model: *Fake, comptime bus: startup.BusMask) void {
        std.debug.assert(model.startup_pac_bits[0] & 2 == 0);
        model.gates[@backingInt(bus)] = if (bus == .apbc) 0x10000 else 0x7f;
        model.record(@tagName(bus) ++ " mask");
    }
    pub fn unlock_startup_peripherals(model: *Fake) void {
        std.debug.assert(model.gates[1] == 0x7f and model.gates[2] == 0x7f);
        model.startup_pac_bits = @splat(0);
        model.record("unlock startup peripherals");
    }
    pub fn disable_dmac(model: *Fake) void {
        std.debug.assert(model.gates[2] == 0x7f and model.startup_pac_bits[1] == 0);
        model.dmac_enabled = false;
        model.record("disable DMAC");
    }
    pub fn reset_pm_sleep(model: *Fake) void {
        model.pm_sleep = 0;
        model.record("reset PM sleep");
    }
    pub fn disable_startup_interrupt_sources(model: *Fake) void {
        model.startup_interrupt_sources = false;
        model.record("disable startup IRQ sources");
    }
    pub fn flash_wait_states(model: *Fake) u4 {
        std.debug.assert(model.gates[0] == 0x7f and model.gates[1] == 0x7f and
            model.gates[2] == 0x7f and model.gates[3] == 0x10000);
        std.debug.assert(model.startup_pac_bits[0] == 0 and model.startup_pac_bits[1] == 0);
        model.record("read RWS");
        return model.flash_rws;
    }
    pub fn set_flash_wait_states(model: *Fake, states: u4) void {
        model.flash_rws = states;
        model.manual_write = true;
        model.record(switch (states) {
            0 => "RWS 0",
            1 => "RWS 1",
            3 => "RWS 3",
            else => unreachable,
        });
    }
    pub fn request_osc8m(model: *Fake, full_rate: bool) void {
        std.debug.assert(model.manual_write);
        model.osc_on_demand = false;
        model.osc_full_rate = full_rate;
        model.record(if (full_rate) "OSC8M /1" else "OSC8M /8");
    }
    pub fn wait(model: *Fake, comptime event: startup.Wait) bool {
        // DS 16.6.2.5 and 16.8.13. Only a changed divider is known to set CKRDY.
        if (event == .apb_ready or event == .cpu_ready)
            std.debug.assert(model.dividers_changed);
        if (event == .osc8m) std.debug.assert(!model.osc_on_demand);
        if (event == .dfll_enable or event == .dfll_mul or event == .dfll_value)
            std.debug.assert(model.dfll == .open_loop);
        model.record(@tagName(event));
        return model.failed_wait != event;
    }
    pub fn main_is_dfll(model: *Fake) bool {
        model.record("select/read gen0");
        return model.main_source == .dfll;
    }
    pub fn set_dfll(model: *Fake, state: startup.Dfll) void {
        model.dfll = state;
        model.record(switch (state) {
            .off => "DFLL off",
            .on_demand => "DFLL demand",
            .open_loop => "DFLL open loop",
            .usb_recovery => "DFLL USB",
        });
    }
    pub fn set_main_source(model: *Fake, source: startup.MainSource) void {
        if (source == .dfll) std.debug.assert(model.flash_rws >= 1);
        model.main_source = source;
        model.record(if (source == .dfll) "main DFLL" else "main OSC8M");
    }
    pub fn reset_gclk(model: *Fake) void {
        std.debug.assert(model.main_source == .osc8m);
        model.record("GCLK reset");
    }
    pub fn set_bus_divider(model: *Fake, comptime bus: startup.BusDivider) bool {
        // DS 16.6.2.4. No APB clock may run faster than the CPU.
        if (bus != .cpu) std.debug.assert(model.dividers[@backingInt(startup.BusDivider.cpu)] == 0);
        if (model.dividers[@backingInt(bus)] == 0) return false;
        model.dividers[@backingInt(bus)] = 0;
        model.dividers_changed = true;
        model.record(@tagName(bus) ++ " /1");
        return true;
    }
    pub fn set_dfll_multiplier(model: *Fake) void {
        model.record("DFLL multiplier");
    }
    pub fn set_dfll_value(model: *Fake, fine: u10) void {
        std.debug.assert(fine == 512);
        model.record("DFLL calibration");
    }
    pub fn release_osc8m(model: *Fake) void {
        model.osc_on_demand = true;
        model.record("OSC8M demand");
    }
    pub fn set_main_divider(model: *Fake) void {
        model.record("gen0 /1");
    }
    pub fn start_systick(model: *Fake) void {
        std.debug.assert(model.masked and model.vectors_installed);
        std.debug.assert(!model.tick_pending and model.tick_counter == 0);
        model.tick_running = true;
        model.record("start tick");
    }
    pub fn enable_interrupts(model: *Fake) void {
        model.masked = false;
        model.record("unmask");
    }
};

const prefix = [_][]const u8{ "mask", "stop tick", "clear tick", "clear system pending", "reset SCR", "disable NVIC", "clear NVIC", "reset priorities", "vectors", "unlock PM", "ahb mask", "apba mask", "apbb mask", "apbc mask", "unlock startup peripherals", "disable DMAC", "dmac_disabled", "nvm_ready", "reset PM sleep", "disable startup IRQ sources", "read RWS" };
const handoff = [_][]const u8{ "handoff_before", "DFLL demand", "handoff_after" };
const reset_gclk = [_][]const u8{ "main OSC8M", "handoff_sync", "GCLK reset", "gclk_reset" };
const reset_dividers = [_][]const u8{ "cpu /1", "cpu_ready", "apba /1", "apbb /1", "apbc /1", "apb_ready" };
const open_loop = [_][]const u8{ "DFLL open loop", "dfll_enable" };
const calibrate = [_][]const u8{ "DFLL calibration", "dfll_value" };
const select_dfll = [_][]const u8{ "OSC8M demand", "gen0 /1", "main_div", "main DFLL", "main_sync", "RWS 1", "clear NVIC", "start tick", "unmask" };

fn expect_trace(fake: Fake, expected: []const []const u8) !void {
    try std.testing.expectEqual(expected.len, fake.count);
    for (expected, fake.events[0..fake.count]) |want, got|
        try std.testing.expectEqualStrings(want, got);
}

test "reset startup in open loop, USB recovery and OSC8M modes" {
    var reset: Fake = .{};
    try startup.run(&reset, .{}, true);
    try expect_trace(reset, &(prefix ++ .{ "RWS 1", "OSC8M /8", "osc8m", "gclk_idle", "select/read gen0" } ++ reset_gclk ++ open_loop ++ calibrate ++ select_dfll));
    try std.testing.expect(!reset.masked and reset.tick_running);

    var usb: Fake = .{};
    try startup.run(&usb, .{ .source = .dfll48m_usb }, true);
    try expect_trace(usb, &(prefix ++ .{ "RWS 1", "OSC8M /8", "osc8m", "gclk_idle", "select/read gen0" } ++ reset_gclk ++ open_loop ++ .{ "DFLL multiplier", "dfll_mul" } ++ calibrate ++ .{"DFLL USB"} ++ select_dfll));

    var osc: Fake = .{};
    try startup.run(&osc, .{ .source = .osc8m }, false);
    try expect_trace(osc, &(prefix ++ .{ "RWS 0", "OSC8M /1", "osc8m", "gclk_idle", "select/read gen0" } ++ reset_gclk ++ open_loop ++ .{ "DFLL off", "RWS 0", "clear NVIC", "unmask" }));
    try std.testing.expect(!osc.masked and !osc.tick_running and osc.osc_full_rate);
}

test "inherited startup clears exceptions and keeps the higher flash setting until handoff" {
    var model = Fake.inherited;
    try startup.run(&model, .{ .source = .osc8m }, true);
    try expect_trace(model, &(prefix ++ .{ "RWS 3", "OSC8M /1", "osc8m", "gclk_idle", "select/read gen0" } ++ handoff ++ reset_gclk ++ reset_dividers ++ open_loop ++ .{ "DFLL off", "RWS 0", "clear NVIC", "start tick", "unmask" }));
    try std.testing.expect(!model.masked and model.tick_running and !model.tick_pending);
}

test "each fatal wait halts startup at that wait in reset and inherited states" {
    const cases: []const struct { startup.Wait, startup.Error } = &.{
        .{ .dmac_disabled, error.DmacDisableTimeout },
        .{ .nvm_ready, error.NvmReadyTimeout },
        .{ .apb_ready, error.BusDividerTimeout },
        .{ .cpu_ready, error.BusDividerTimeout },
        .{ .osc8m, error.Osc8mTimeout },
        .{ .gclk_idle, error.GclkBusy },
        .{ .handoff_sync, error.HandoffTimeout },
        .{ .gclk_reset, error.GclkResetTimeout },
        .{ .dfll_enable, error.DfllEnableTimeout },
        .{ .dfll_mul, error.DfllMultiplierTimeout },
        .{ .dfll_value, error.DfllValueTimeout },
        .{ .main_div, error.MainDividerTimeout },
        .{ .main_sync, error.MainClockTimeout },
    };
    for ([_]Fake{ .{}, Fake.inherited }) |initial| {
        for (cases) |case| {
            const divider_wait = case[0] == .apb_ready or case[0] == .cpu_ready;
            if (divider_wait and std.mem.allEqual(u3, &initial.dividers, 0)) continue;
            var model = initial;
            model.failed_wait = case[0];
            try std.testing.expectError(case[1], startup.run(&model, .{ .source = .dfll48m_usb }, true));
            try std.testing.expectEqualStrings(@tagName(case[0]), model.events[model.count - 1]);
            try std.testing.expect(model.masked and !model.tick_running);
        }
    }
}

test "inherited DFLL readiness waits can expire without blocking handoff" {
    for ([_]startup.Wait{ .handoff_before, .handoff_after }) |event| {
        var model = Fake.inherited;
        model.failed_wait = event;
        try startup.run(&model, .{}, true);
        try std.testing.expect(!model.masked and model.tick_running);
    }
}

test "a CPU divider changes without waiting for unchanged APB dividers" {
    var model: Fake = .{ .dividers = .{ 1, 0, 0, 0 } };
    model.failed_wait = .apb_ready;
    try startup.run(&model, .{}, true);
    try std.testing.expectEqual(@as([4]u3, @splat(0)), model.dividers);
}

test "handoff restores inherited CPU, clock access and dividers" {
    var model = Fake.inherited;
    try startup.run(&model, .{}, true);
    try std.testing.expect(!model.pendsv_pending and !model.startup_interrupt_sources and !model.dmac_enabled);
    try std.testing.expectEqual(0, model.scr);
    try std.testing.expectEqual([2]u32{ 0, 0 }, model.exception_priorities);
    try std.testing.expectEqual(@as([32]u8, @splat(0)), model.irq_priorities);
    try std.testing.expectEqual(0, model.pm_sleep);
    try std.testing.expectEqual([4]u32{ 0x7f, 0x7f, 0x7f, 0x10000 }, model.gates);
    try std.testing.expectEqual([2]u32{ 0, 0 }, model.startup_pac_bits);
    try std.testing.expectEqual(@as([4]u3, @splat(0)), model.dividers);
}
