//! ESP32-H2 chip adapters for the BLE controller and HCI transport.
const std = @import("std");
const microzig = @import("microzig");
const abi = @import("ble/abi.zig");
const controller = @import("ble/controller.zig");
const modem_reset = @import("ble/modem_reset.zig");
const blob_osi = @import("blob_osi.zig");
const blobs = @import("esp32_h2_blobs.zig");
const chip_clocks = @import("ble/esp32_h2_clocks.zig");
const ble_clocks = @import("../clocks/esp32_h2_ble.zig");
const clocks = @import("../clocks/esp32_h2.zig");
const rng = @import("../rng.zig");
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
        try chip_clocks.check_frequencies(freq);
        return freq;
    }

    pub const pin_admission = ble_clocks.pin;

    pub fn prepare(allocator: std.mem.Allocator, _: Admission) InitError!void {
        {
            const cs = cs_enter();
            defer cs.leave();
            try chip_clocks.allow_modem_sram_access(&p.TEE.M4_MODE_CTRL);
            blob_osi.gpa = allocator;
        }
        _ = rng.ble_random_u32() catch return error.ClockTimeout;
    }

    pub fn clocks_on() error{ClockTimeout}!void {
        try start_clocks(chip_clocks.Modem{});
    }

    pub fn configure(cfg: *Config, freq: clocks.Frequencies) void {
        cfg.rtc_freq = chip_clocks.lp_timer_hz;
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

fn start_clocks(hw: anytype) error{ClockTimeout}!void {
    hw.enable_and_reset();
    try chip_clocks.select_timer_source(hw);
}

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
    _ = chip_clocks;
}

test "H2 controller interrupt sources and LP divider" {
    for (0..32) |index| {
        const source: c_int = @intCast(index);
        try std.testing.expectEqual(switch (source) {
            3, 15, 16, 19, 20 => true,
            else => false,
        }, controller.supports_source(Chip.interrupt_sources, source));
    }
    try std.testing.expectEqual(319, chip_clocks.lp_timer_divider);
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

        pub fn enable_and_reset(self: *@This()) void {
            self.add(.clocks);
        }
        pub fn rc32k_enabled(self: *@This()) bool {
            return self.oscillator_enabled;
        }
        pub fn power_rc32k(self: *@This(), enabled: bool) void {
            self.add(if (enabled) .power_on else .power_off);
        }
        pub fn settle_rc32k(self: *@This()) error{ClockTimeout}!void {
            self.add(.settle);
            if (self.fail_at == .settle) return error.ClockTimeout;
        }
        pub fn select_rc32k(self: *@This()) void {
            self.add(.rc32k);
        }
        pub fn select_xtal(self: *@This()) void {
            self.add(.xtal);
        }
        pub fn wait_ble_ticks(self: *@This()) error{ClockTimeout}!void {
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
