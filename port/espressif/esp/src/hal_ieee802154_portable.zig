//! A C6 or H2 portable image selects this HAL at build time. The shared HAL
//! and legacy namespace are unchanged in all other targets.
const common = @import("hal.zig");

pub const Portable = true;
pub const esp_image = common.esp_image;
pub const lp_core = common.lp_core;
pub const lp_companion_enabled = common.lp_companion_enabled;
pub const lp_companion = common.lp_companion;
pub const sleep = common.sleep;
pub const brownout = common.brownout;
pub const cache = common.cache;
pub const ldo = common.ldo;
pub const sdmmc = common.sdmmc;
pub const emac = common.emac;
pub const adc = common.adc;
pub const clocks = common.clocks;
pub const compatibility = common.compatibility;
pub const drivers = common.drivers;
pub const efuse = common.efuse;
pub const nvs_flash = common.nvs_flash;
pub const nvs = common.nvs;
pub const partition_table = common.partition_table;
pub const flash = common.flash;
pub const parl_io = common.parl_io;
pub const dedicated_gpio = common.dedicated_gpio;
pub const gdma = common.gdma;
pub const gpio = common.gpio;
pub const i2s = common.i2s;
pub const i2c = common.i2c;
pub const ledc = common.ledc;
pub const rmt = common.rmt;
pub const rng = common.rng;
pub const rom = common.rom;
pub const rtos = common.rtos;
pub const spi = common.spi;
pub const system = common.system;
pub const systimer = common.systimer;
pub const systimer_guard = common.systimer_guard;
pub const timer = common.timer;
pub const wdt = common.wdt;
pub const time = common.time;
pub const twai = common.twai;
pub const temperature = if (ieee802154_coex_layout) struct {
    const impl = @import("hal/temperature/esp32_c6_coex.zig");
    pub const init = impl.init;
    pub const read_celsius = impl.read_celsius;
} else common.temperature;
pub const ieee802154_coex_layout = @import("portable-radio-options").coexistence;
pub const uart = common.uart;
pub const usb_serial_jtag = common.usb_serial_jtag;
pub const HAL_Options = if (compatibility.chip == .esp32_h2 and !ieee802154_coex_layout) opts: {
    // Only the portable target without BLE needs scheduler options on H2. Preserve
    // the common HAL's other fields and their defaults.
    const fields = @typeInfo(common.HAL_Options).@"struct";
    const count = fields.field_names.len;
    const index = std.meta.fieldIndex(common.HAL_Options, "rtos").?;
    var types = fields.field_types[0..count].*;
    var attrs = fields.field_attrs[0..count].*;
    types[index] = scheduler.Options;
    attrs[index].default_value_ptr = @ptrCast(&@as(scheduler.Options, .{}));
    break :opts @Struct(.auto, null, fields.field_names, &types, &attrs);
} else common.HAL_Options;
pub const clock_config = common.clock_config;
const std = @import("std");
const microzig = @import("microzig");
const scheduler = @import("hal/rtos.zig");

// A bare-metal H2 portable image uses the same scheduler for the PHY
// worker. It owns the scheduler interrupt, software source and alarm.
pub const phy_scheduler_options = microzig.options.hal.rtos;

pub fn interrupt_at(comptime name: []const u8) ?microzig.cpu.InterruptHandler {
    const application = @field(microzig.options.interrupts, name);
    // A coexistence image enables the RTOS and installs its handler itself.
    if (ieee802154_coex_layout) return application;
    if (!std.mem.eql(u8, name, @tagName(phy_scheduler_options.interrupt))) return application;
    if (application != null) @compileError("H2 portable PHY scheduler interrupt is reserved");
    return scheduler.interrupt_handler;
}

pub fn init() void {
    init_sequence(clock_config);
}

pub fn init_sequence(config: clocks.Config) void {
    common.init_sequence(config);
    if (compatibility.chip == .esp32_h2 and !ieee802154_coex_layout) scheduler.init();
}
pub const sigma_delta = common.sigma_delta;
pub const pcnt = common.pcnt;
pub const etm = common.etm;
pub const mcpwm = common.mcpwm;
pub const lp_io = common.lp_io;
pub const lp_timer = common.lp_timer;
pub const lp_uart = common.lp_uart;
pub const lp_i2c = common.lp_i2c;
pub const sha = common.sha;
pub const aes = common.aes;
pub const rsa = common.rsa;
pub const ecc = common.ecc;
pub const mmu = common.mmu;

pub const radio = struct {
    pub const ieee802154 = @compileError("select exactly one IEEE 802.15.4 driver");
    pub const ieee802154_portable = @import("hal/radio/ieee802154/portable.zig");
    pub const Portable802154 = ieee802154_portable.Options;
    pub const HeapFaultSite = common.radio.HeapFaultSite;

    pub const bluetooth = if (ieee802154_coex_layout)
        @import("hal/radio/bluetooth_coex.zig")
    else
        common.radio.bluetooth;
    pub const espnow = common.radio.espnow;
    pub const wifi = common.radio.wifi;
    pub const Radios = common.radio.Radios;
    pub const coex_enabled = common.radio.coex_enabled;
    pub const Options = common.radio.Options;
    pub const wifi_connect_154_interrupt_handler = common.radio.wifi_connect_154_interrupt_handler;
    pub const InitError = common.radio.InitError;
    pub const SharedHeap = common.radio.SharedHeap;
    pub const AttachError = common.radio.AttachError;
    pub const attach_shared_heap = common.radio.attach_shared_heap;
    pub const init = common.radio.init;
    pub const deinit = common.radio.deinit;
    pub const coex_semaphore_stats = common.radio.coex_semaphore_stats;
    pub const read_mac = common.radio.read_mac;
    pub const interrupt_handler = common.radio.interrupt_handler;
    pub const heap_exhaustion = common.radio.heap_exhaustion;
};

comptime {
    // HAL code reads its own declarations through `microzig.hal`, so this
    // HAL must declare every one the shared HAL does.
    for (std.meta.declarations(common)) |name| {
        if (!@hasDecl(@This(), name))
            @compileError("portable IEEE 802.15.4 HAL does not declare hal." ++ name);
    }
    if (ieee802154_coex_layout and !microzig.options.hal.radio.radios.ieee802154_coexistence())
        @compileError("the portable IEEE 802.15.4 coexistence target requires an IEEE 802.15.4 coexistence selection");
    if (!@hasDecl(@import("root"), "esp_ieee802154_portable"))
        @compileError("declare esp_ieee802154_portable in the image root to use the portable IEEE 802.15.4 target");
}
