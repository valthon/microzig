//! ESP32-H2 chip adapters for the BLE controller and HCI transport.
const std = @import("std");
const microzig = @import("microzig");
const shared = @import("shared-registers");
const abi = @import("ble/abi.zig");
const controller = @import("ble/controller.zig");
const modem_reset = @import("ble/modem_reset.zig");
const blob_osi = @import("blob_osi.zig");
const blobs = @import("esp32_h2_blobs.zig");
const clock_gates = @import("esp32_h2_clock_gates.zig");
const ble_clocks = @import("../clocks/esp32_h2_ble.zig");
const clocks = @import("../clocks/esp32_h2.zig");
const rng = @import("../rng.zig");
const systimer = @import("../systimer.zig");
const cs_enter = microzig.interrupt.enter_critical_section;
const p = microzig.chip.peripherals;

const Core = controller.Core(Chip);
pub const Controller = Core.Controller;
pub const Error = Core.Error;
pub const interrupt_handler = Core.interrupt_handler;
pub const Packet = controller.Packet;
pub const PacketKind = controller.PacketKind;
pub const host = controller.host;
pub const SecurityProvider = controller.SecurityProvider;

const Chip = struct {
    pub const InitError = error{ InvalidCpuClock, ModemAccessDenied, ClockTimeout };
    pub const Admission = clocks.Frequencies;
    pub const Config = @import("ble/config_h2.zig").Config;
    extern fn r_ble_controller_init(*Config) c_int;
    pub const controller_init = r_ble_controller_init;

    // IDF v6.1.1 soc/esp32h2/include/soc/interrupts.h: BT MAC, BT BB,
    // LP BLE timer, BLE timer and BLE security.
    pub const interrupt_sources: []const c_int = &.{ 15, 16, 3, 19, 20 };
    pub const callout_priority: @import("../rtos.zig").Priority = .lowest;

    pub fn export_symbols() void {
        _ = blobs;
        @export(&blob_osi.malloc, .{ .name = "malloc" });
        @export(&blob_osi.free, .{ .name = "free" });
        @export(&blob_osi.__assert_func, .{ .name = "__assert_func" });
    }

    pub fn admit() InitError!Admission {
        const freq = clocks.read_frequencies() orelse return error.InvalidCpuClock;
        try check_frequencies(freq);
        return freq;
    }

    pub const pin_admission = ble_clocks.pin;

    pub fn prepare(allocator: std.mem.Allocator, _: Admission) InitError!void {
        {
            const cs = cs_enter();
            defer cs.leave();
            try allow_modem_sram_access(&p.TEE.M4_MODE_CTRL);
            blob_osi.gpa = allocator;
        }
        _ = rng.ble_random_u32() catch return error.ClockTimeout;
    }

    pub fn clocks_on() error{ClockTimeout}!void {
        try start_clocks(Modem{});
    }

    pub fn configure(cfg: *Config, freq: clocks.Frequencies) void {
        cfg.rtc_freq = lp_timer_hz;
        cfg.main_xtal_freq = clocks.xtal_clk_freq / 1_000_000;
        cfg.cpu_freq_mhz = @intCast(freq.cpu_clk_freq / 1_000_000);
    }

    pub const coex_funcs: abi.CoexFuncs linksection(".dram1.ble_coex_funcs") = .{ .set = no_coex, .clear = no_coex };
    fn no_coex(_: u32, _: u32) callconv(.c) void {}
    pub fn coex_init() InitError!void {}

    pub fn public_address() [6]u8 {
        // IDF v6.1.1 esp_hw_support/mac_addr.c and port/esp32h2/Kconfig.mac.
        return @import("../efuse_h2.zig").read_mac();
    }

    pub fn phy_on() InitError!void {
        if (comptime rng.sar_option_enabled()) rng.hold_rf(.h2_ble); // IDF v6.1.1 phy_init_esp32hxx.c esp_phy_enable and btbb_init.c.
        _ = blobs.register_chipv7_phy(null, null, .full);
        abi.bt_bb_v2_init_cmplx(1);
    }

    pub fn reset_modem(opts: u8, start: u8) linksection(".ram_text") callconv(.c) void {
        reset_on_start(ModemReset{}, opts, start);
    }
};

fn check_frequencies(freq: clocks.Frequencies) Chip.InitError!void {
    // IDF v6.1.1 esp_system/port/soc/esp32h2/Kconfig.cpu lists 48/64/96 MHz
    // for silicon. The RNG's 16 MHz APB floor bounds the wait to 96 us:
    // 1536 APB cycles (IDF esp_hw_support/hw_random.c), within one tenth
    // of the default 1 ms tick in rtos.Options.
    switch (freq.cpu_clk_freq) {
        48_000_000, 64_000_000, 96_000_000 => {},
        else => return error.InvalidCpuClock,
    }
    if (freq.apb_clk_freq < rng.h2_ble_min_apb_hz) return error.InvalidCpuClock;
}

// Like the portable 802.15.4 RF lease, put only the modem bus master in TEE
// mode so the MAC can access SRAM. BLE owns the lease for the boot.
// IDF v6.1.1: hal/apm_types.h APM_MASTER_MODEM and APM_SEC_MODE_TEE,
// soc/esp32h2/register/soc/tee_reg.h TEE_M4_MODE, and bootloader_init_mem.
fn allow_modem_sram_access(register: anytype) error{ModemAccessDenied}!void {
    const tee_mode = 0;
    shared.modify(register, .{ .M4_MODE = tee_mode });
    if (register.read().M4_MODE != tee_mode) return error.ModemAccessDenied;
}

fn start_clocks(hw: anytype) error{ClockTimeout}!void {
    hw.enable_and_reset();
    const rc32k_was_off = !hw.rc32k_enabled();
    if (rc32k_was_off) hw.power_rc32k(true);
    // Restore the original RC32K power state on success or timeout.
    defer if (rc32k_was_off) hw.power_rc32k(false);
    if (rc32k_was_off) try hw.settle_rc32k();
    hw.select_rc32k();
    hw.select_xtal();
    if (rc32k_was_off) {
        // The BLE timer has been ungated and is running from XTAL.
        try hw.wait_ble_ticks();
    }
}

const lp_timer_hz = 100_000;
const lp_timer_divider = clocks.xtal_clk_freq / lp_timer_hz - 1;

const Modem = struct {
    // IDF v6.1.1 modem_clock_impl.c, modem_clock.c, and
    // hal/esp32h2/include/hal/modem_syscon_ll.h.
    fn enable_and_reset(_: Modem) void {
        const cs = cs_enter();
        defer cs.leave();
        clock_gates.apply(.{ .ble = 1 }, true);
        shared.modify(&p.MODEM_SYSCON.CLK_CONF, .{
            .CLK_MODEM_SEC_EN = 1,
            .CLK_MODEM_SEC_ECB_EN = 1,
            .CLK_MODEM_SEC_CCM_EN = 1,
            .CLK_MODEM_SEC_BAH_EN = 1,
            .CLK_BLE_TIMER_EN = 1,
            .CLK_BLE_TIMER_APB_EN = 1,
        });
        const reset = &p.MODEM_SYSCON.MODEM_RST_CONF;
        shared.modify(reset, .{ .RST_BTMAC = 1 });
        shared.modify(reset, .{ .RST_BTMAC = 0 });
        shared.modify(reset, .{ .RST_BTMAC_APB = 1 });
        shared.modify(reset, .{ .RST_BTMAC_APB = 0 });
        shared.modify(reset, .{ .RST_BLE_TIMER = 1 });
        shared.modify(reset, .{ .RST_BLE_TIMER = 0 });
        shared.modify(reset, .{ .RST_MODEM_ECB = 1, .RST_MODEM_CCM = 1, .RST_MODEM_BAH = 1, .RST_MODEM_SEC = 1 });
        shared.modify(reset, .{ .RST_MODEM_ECB = 0, .RST_MODEM_CCM = 0, .RST_MODEM_BAH = 0, .RST_MODEM_SEC = 0 });
    }

    // IDF v6.1.1 modem_clock_impl.c and hal/esp32h2/modem_clock_hal.c:
    // select RC32K temporarily before switching to the main XTAL.
    fn rc32k_enabled(_: Modem) bool {
        return p.PMU.HP_SLEEP_LP_CK_POWER.read().HP_SLEEP_XPD_RC32K != 0;
    }

    fn power_rc32k(_: Modem, enabled: bool) void {
        // The RNG can also update this register from another task.
        shared.guarded_modify(microzig.interrupt, &p.PMU.HP_SLEEP_LP_CK_POWER, .{ .HP_SLEEP_XPD_RC32K = @intFromBool(enabled) });
    }

    fn settle_rc32k(_: Modem) error{ClockTimeout}!void {
        // IDF v6.1.1 esp_hw_support/port/esp32h2/include/soc/rtc.h:
        // SOC_DELAY_RC32K_ENABLE. Pad by one tick for quantization.
        const timer = systimer.Unit.unit0;
        timer.delay_ticks(comptime 300 * systimer.ticks_per_us() + 1) catch return error.ClockTimeout;
    }

    fn select_rc32k(_: Modem) void {
        shared.guarded_modify(microzig.interrupt, &p.LP_CLKRST.LPPERI, .{ .LP_SEL_XTAL32K = 1, .LP_BLETIMER_32K_SEL = 1 });
    }

    fn select_xtal(_: Modem) void {
        const cs = cs_enter();
        defer cs.leave();
        clear_sources();
        shared.modify(&p.LP_CLKRST.LPPERI, .{ .LP_SEL_XTAL = 1, .LP_BLETIMER_DIV_NUM = lp_timer_divider });
    }

    fn clear_sources() void {
        shared.modify(&p.LP_CLKRST.LPPERI, .{
            .LP_SEL_OSC_SLOW = 0,
            .LP_SEL_OSC_FAST = 0,
            .LP_SEL_XTAL = 0,
            .LP_SEL_XTAL32K = 0,
        });
    }

    fn wait_ble_ticks(_: Modem) error{ClockTimeout}!void {
        // IDF v6.1.1 modem_clock_impl.c waits two BLE RTC ticks. Its
        // archive routine has an unbounded loop. The BLE-only register patch
        // records the routine's start/read/stop/clear sequence.
        const timer = p.BLE_RTC_TIMER;
        timer.START.write(.{ .TRIGGER = 1 });
        defer {
            timer.STOP.write(.{ .TRIGGER = 1 });
            timer.CLEAR.write(.{ .TRIGGER = 1 });
        }
        const start = timer.COUNT.read().TICKS;
        // Allow an extra RTC tick for the phase of the start snapshot.
        // 4096 CPU polls cover 30 us even at 96 MHz and one cycle per poll.
        for (0..4096) |_| {
            if (timer.COUNT.read().TICKS -% start >= 3) return;
        }
        return error.ClockTimeout;
    }
};

fn reset_on_start(hw: anytype, opts: u8, start: u8) linksection(".ram_text") void {
    if (opts == 5 and start != 0) hw.pulse();
}

const ModemReset = struct {
    fn pulse(_: ModemReset) void {
        const cs = cs_enter();
        defer cs.leave();
        modem_reset.pulse(&p.MODEM_SYSCON.MODEM_RST_CONF);
    }
};

test {
    _ = modem_reset;
}

test "H2 controller interrupt sources and LP divider" {
    for (0..32) |index| {
        const source: c_int = @intCast(index);
        try std.testing.expectEqual(switch (source) {
            3, 15, 16, 19, 20 => true,
            else => false,
        }, controller.supports_source(Chip.interrupt_sources, source));
    }
    try std.testing.expectEqual(319, lp_timer_divider);
}

test "H2 modem reset only pulses MAC and baseband on a start request" {
    const Fake = struct {
        count: u8 = 0,
        fn pulse(self: *@This()) void {
            self.count += 1;
        }
    };
    var fake: Fake = .{};
    reset_on_start(&fake, 4, 1);
    reset_on_start(&fake, 5, 0);
    try std.testing.expectEqual(0, fake.count);
    reset_on_start(&fake, 5, 1);
    try std.testing.expectEqual(1, fake.count);
}

test "H2 BLE verifies the TEE mode write and preserves the other register bits" {
    const Register = struct {
        const Fields = packed struct(u32) { M4_MODE: u2, reserved: u30 };
        value: u32 = 0x1237,
        writable: bool,

        pub fn read(self: *@This()) Fields {
            return @bitCast(self.value);
        }

        pub fn write_raw(self: *@This(), value: u32) void {
            if (self.writable) self.value = value;
        }
    };
    var locked: Register = .{ .writable = false };
    try std.testing.expectError(error.ModemAccessDenied, allow_modem_sram_access(&locked));
    var reg: Register = .{ .writable = true };
    try allow_modem_sram_access(&reg);
    try std.testing.expectEqual(0x1234, reg.value);
}

test "H2 gates the modem on before switching and waiting on the BLE timer" {
    const Event = enum { clocks, power_on, settle, rc32k, xtal, ticks, power_off };
    const Fake = struct {
        oscillator_enabled: bool,
        events: [7]Event = undefined,
        fail_at: ?Event = null,
        len: usize = 0,

        fn add(self: *@This(), event: Event) void {
            self.events[self.len] = event;
            self.len += 1;
        }

        fn enable_and_reset(self: *@This()) void {
            self.add(.clocks);
        }
        fn rc32k_enabled(self: *@This()) bool {
            return self.oscillator_enabled;
        }
        fn power_rc32k(self: *@This(), enabled: bool) void {
            self.add(if (enabled) .power_on else .power_off);
        }
        fn settle_rc32k(self: *@This()) error{ClockTimeout}!void {
            self.add(.settle);
            if (self.fail_at == .settle) return error.ClockTimeout;
        }
        fn select_rc32k(self: *@This()) void {
            self.add(.rc32k);
        }
        fn select_xtal(self: *@This()) void {
            self.add(.xtal);
        }
        fn wait_ble_ticks(self: *@This()) error{ClockTimeout}!void {
            self.add(.ticks);
            if (self.fail_at == .ticks) return error.ClockTimeout;
        }
    };
    var cold: Fake = .{ .oscillator_enabled = false };
    try start_clocks(&cold);
    try std.testing.expectEqualSlices(Event, &.{ .clocks, .power_on, .settle, .rc32k, .xtal, .ticks, .power_off }, cold.events[0..cold.len]);
    var warm: Fake = .{ .oscillator_enabled = true };
    try start_clocks(&warm);
    try std.testing.expectEqualSlices(Event, &.{ .clocks, .rc32k, .xtal }, warm.events[0..warm.len]);
    var settle_timeout: Fake = .{ .oscillator_enabled = false, .fail_at = .settle };
    try std.testing.expectError(error.ClockTimeout, start_clocks(&settle_timeout));
    try std.testing.expectEqualSlices(Event, &.{ .clocks, .power_on, .settle, .power_off }, settle_timeout.events[0..settle_timeout.len]);
    var timer_timeout: Fake = .{ .oscillator_enabled = false, .fail_at = .ticks };
    try std.testing.expectError(error.ClockTimeout, start_clocks(&timer_timeout));
    try std.testing.expectEqualSlices(Event, cold.events[0..cold.len], timer_timeout.events[0..timer_timeout.len]);
}

test "H2 BLE admission rejects a slow APB clock before claiming the controller" {
    for ([_]u32{ 48_000_000, 64_000_000, 96_000_000 }) |cpu| {
        try check_frequencies(.{ .cpu_clk_freq = cpu, .ahb_clk_freq = 24_000_000, .apb_clk_freq = rng.h2_ble_min_apb_hz });
        try std.testing.expectError(error.InvalidCpuClock, check_frequencies(.{
            .cpu_clk_freq = cpu,
            .ahb_clk_freq = 24_000_000,
            .apb_clk_freq = rng.h2_ble_min_apb_hz - 1,
        }));
    }
    try std.testing.expectError(error.InvalidCpuClock, check_frequencies(.{
        .cpu_clk_freq = 32_000_000,
        .ahb_clk_freq = 32_000_000,
        .apb_clk_freq = 32_000_000,
    }));
}

test "BLE controller admission by phase and context" {
    if (@import("../compatibility.zig").chip != .esp32_h2) return error.SkipZigTest;
    try Core.test_admission(.{ .cpu_clk_freq = 96_000_000, .ahb_clk_freq = 32_000_000, .apb_clk_freq = 32_000_000 });
}

test "BLE ExtFuncs malloc returns null and sets the record" {
    if (@import("../compatibility.zig").chip != .esp32_h2) return error.SkipZigTest;
    try Core.test_malloc_record();
}

test "BLE ExtFuncs task create records the hook's return address" {
    if (@import("../compatibility.zig").chip != .esp32_h2) return error.SkipZigTest;
    try Core.test_task_create_record();
}

test "BLE controller reports HCI loss before the receiver runs and wakes a blocked receiver" {
    try Core.test_hci_loss();
}
