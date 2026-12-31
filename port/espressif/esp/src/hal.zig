const builtin = @import("builtin");
const std = @import("std");

pub const esp_image = @import("esp_image");
const microzig = @import("microzig");

pub const lp_core = unported("lp_core", if (compatibility.chip == .esp32_c6) @import("hal/lp_core.zig") else void);
pub const lp_companion_enabled = @import("hal/lp_companion_config.zig").enabled;
pub const lp_companion = if (compatibility.has_clic) clic_unported("lp_companion") else if (lp_companion_enabled) @import("hal/lp_companion_hp.zig").Api else void;

pub const cache = if (is_s31) clic_unported("cache") else @import("hal/cache.zig");
pub const sdmmc = if (is_p4) @import("hal/sdmmc.zig") else void;
pub const emac = if (is_p4) @import("hal/emac.zig") else void;
pub const ldo = if (is_p4) @import("hal/ldo.zig") else void;
pub const adc = if (is_s31) @import("hal/adc/esp32_s31.zig") else if (compatibility.has_clic) clic_unported("adc") else @import("hal/adc.zig");
pub const sleep = if (compatibility.has_clic) clic_unported("sleep") else clocks.sleep;
pub const clocks = switch (compatibility.chip) {
    .esp32_p4 => @import("hal/clocks/esp32_p4.zig"),
    .esp32_s31 => @import("hal/clocks/esp32_s31.zig"),
    .esp32_h2 => @import("hal/clocks/esp32_h2.zig"),
    else => @import("hal/clocks.zig"),
};
pub const compatibility = @import("hal/compatibility.zig");
pub const drivers = if (is_p4) clic_unported("drivers") else @import("hal/drivers.zig");
pub const efuse = switch (compatibility.chip) {
    .esp32_s31 => @import("hal/efuse_s31.zig"),
    .esp32_p4 => @import("hal/efuse_p4.zig"),
    .esp32_h2 => @import("hal/efuse_h2.zig"),
    else => @import("hal/efuse.zig"),
};
pub const nvs_flash = if (compatibility.has_clic) clic_unported("nvs_flash") else @import("hal/nvs_flash.zig");
pub const nvs = if (compatibility.has_clic) clic_unported("nvs") else @import("hal/nvs.zig");
pub const partition_table = if (compatibility.has_clic) clic_unported("partition_table") else @import("hal/partition_table.zig");
pub const flash = if (compatibility.has_clic) clic_unported("flash") else @import("hal/flash.zig");
pub const parl_io = if (compatibility.has_clic) clic_unported("parl_io") else if (compatibility.chip == .esp32_c3) void else @import("hal/parl_io.zig");
pub const dedicated_gpio = if (compatibility.has_clic) clic_unported("dedicated_gpio") else @import("hal/dedicated_gpio.zig");
pub const gdma = if (compatibility.chip == .esp32_s31) @import("hal/gdma/esp32_s31.zig").Api else if (compatibility.has_clic) clic_unported("gdma") else @import("hal/gdma.zig");
pub const gpio = @import("hal/gpio.zig");
pub const i2s = if (compatibility.chip == .esp32_s31) @import("hal/i2s/esp32_s31.zig") else if (compatibility.has_clic) clic_unported("i2s") else @import("hal/i2s.zig");
pub const i2c = if (compatibility.chip == .esp32_s31) @import("hal/i2c/esp32_s31.zig") else if (compatibility.has_clic) clic_unported("i2c") else @import("hal/i2c.zig");
pub const ledc = switch (compatibility.chip) {
    .esp32_c3 => @import("hal/ledc.zig"),
    .esp32_c6, .esp32_h2 => @import("hal/ledc/esp32_c6.zig"),
    .esp32_s31 => @import("hal/ledc/esp32_s31.zig"),
    .esp32_p4 => clic_unported("ledc"),
};
// An H2 image with BLE and 802.15.4 together uses the shared radio HAL.
const h2_pair_layout = compatibility.chip == .esp32_h2 and @hasDecl(microzig, "hal") and
    @hasDecl(microzig.hal, "ieee802154_coex_layout") and microzig.hal.ieee802154_coex_layout;
pub const radio = if (compatibility.has_clic) clic_unported("radio") else if (compatibility.chip == .esp32_h2 and !h2_pair_layout) @import("hal/radio/esp32_h2.zig") else @import("hal/radio.zig");
pub const rng = if (is_p4) clic_unported("rng") else if (is_s31) struct {
    pub const random_u32 = rng_impl.random_u32;
    pub const read = rng_impl.read;
    pub const startup_result = rng_impl.s31_startup_result;
    pub const recovery_result = rng_impl.s31_recovery_result;
} else struct {
    pub const random_u32 = rng_impl.random_u32;
    pub const read = rng_impl.read;
    /// Number of controller RNG timing failures, wrapping at 32 bits.
    pub const ble_spacing_timeouts = rng_impl.ble_spacing_timeouts;
    pub const sar_entropy = rng_impl.sar_entropy;
    pub const sar_entropy_ready = rng_impl.sar_entropy_ready;
    pub const random_u32_checked = rng_impl.random_u32_checked;
    pub const CriticalSectionSite = rng_impl.CriticalSectionSite;
};
pub const rmt = if (compatibility.chip == .esp32_s31) @import("hal/rmt/esp32_s31.zig") else if (compatibility.has_clic) clic_unported("rmt") else @import("hal/rmt.zig");
pub const rom = if (compatibility.has_clic) clic_unported("rom") else @import("hal/rom.zig");
pub const rtos = if (compatibility.chip == .esp32_p4) clic_unported("rtos") else @import("hal/rtos.zig");
pub const spi = if (compatibility.chip == .esp32_s31) @import("hal/spi/esp32_s31.zig") else if (compatibility.has_clic) clic_unported("spi") else @import("hal/spi.zig");
pub const system = switch (compatibility.chip) {
    .esp32_p4 => @import("hal/system/esp32_p4.zig"),
    .esp32_s31 => @import("hal/system/esp32_s31.zig"),
    else => @import("hal/system.zig"),
};
pub const systimer = @import("hal/systimer.zig");
const guard_config = @import("hal/systimer_guard_config.zig");
pub const systimer_guard = if (guard_config.enabled) @import("hal/systimer_guard.zig") else @import("hal/systimer_guard.zig").Disabled;
pub const timer = if (compatibility.chip == .esp32_s31) @import("hal/timer/esp32_s31.zig") else if (compatibility.has_clic) clic_unported("timer") else @import("hal/timer.zig");
pub const wdt = if (compatibility.has_clic) struct {
    pub const disable_at_boot = @import("hal/wdt.zig").disable_at_boot;
} else if (lp_companion_enabled) @import("hal/wdt.zig").CompanionApi else @import("hal/wdt.zig");
pub const time = @import("hal/time.zig");
pub const temperature = if (compatibility.has_clic) clic_unported("temperature") else @import("hal/temperature.zig");
pub const twai = if (compatibility.chip == .esp32_s31) @import("hal/twai/esp32_s31.zig") else if (compatibility.has_clic) clic_unported("twai") else @import("hal/twai.zig");
pub const uart = @import("hal/uart.zig");
pub const usb_serial_jtag = @import("hal/usb_serial_jtag.zig");
fn unported(comptime name: []const u8, comptime module: type) type {
    compatibility.require_not_esp32_p4("hal." ++ name);
    compatibility.require_not_esp32_s31("hal." ++ name);
    compatibility.require_not_esp32_h2("hal." ++ name);
    return module;
}

const is_p4 = compatibility.chip == .esp32_p4;

fn clic_unported(comptime name: []const u8) type {
    compatibility.require_not_esp32_p4("hal." ++ name);
    compatibility.require_not_esp32_s31("hal." ++ name);
    return void;
}

const is_s31 = compatibility.chip == .esp32_s31;
const S31_RtosOptions = struct { enable: bool = false };
const S31_RadioOptions = struct {
    radios: struct { wifi: bool = false, ble: bool = false, ieee802154: bool = false } = .{},
};

comptime {
    if (!builtin.is_test) {
        _ = guard_config.enabled;
        const radios = microzig.options.hal.radio.radios;
        if (lp_companion_enabled) {
            if (compatibility.chip != .esp32_c6 or microzig.config.ram_image)
                @compileError("ESP32-C6 LP companion requires a C6 flash image");
            @import("hal/lp_companion_config.zig").validate();
            @import("hal/lp_companion_hp.zig").export_cpu_hooks();
        }
        if (is_s31) {
            if (microzig.options.hal.multicore.enable) {
                // Enabled trap-common assembly references the secondary stack.
                _ = system.multicore;
                const opts = microzig.options.hal;
                if (opts.rtos.enable and (opts.rtos.cpu_interrupt == .cpu_interrupt_0 or opts.rtos.cpu_interrupt == .cpu_interrupt_1))
                    @compileError("multicore reserves FROM_CPU_0 and FROM_CPU_1 for doorbells");
                if (opts.rtos.enable and opts.rtos.interrupt == .interrupt30)
                    @compileError("multicore doorbell conflicts with RTOS dispatch slot");
                if (opts.usb_serial_jtag_log_hold_size != 0 and opts.usb_serial_jtag_log_interrupt != null) {
                    if (opts.usb_serial_jtag_log_interrupt.? == .interrupt30)
                        @compileError("multicore doorbell conflicts with USB logger slot");
                    if (opts.usb_serial_jtag_log_pend == .cpu_interrupt_0 or opts.usb_serial_jtag_log_pend == .cpu_interrupt_1)
                        @compileError("multicore doorbell conflicts with USB logger source");
                    if (opts.rtos.enable and opts.usb_serial_jtag_log_pend == opts.rtos.cpu_interrupt)
                        @compileError("USB logger source conflicts with RTOS dispatch");
                }
            }
            if (radios.wifi or radios.ble or radios.ieee802154)
                _ = clic_unported("radio");
        } else if (compatibility.chip == .esp32_p4) {
            if (radios.wifi or radios.ble or radios.ieee802154) _ = clic_unported("radio");
            if (microzig.options.hal.rtos.enable) _ = clic_unported("rtos");
        } else if (compatibility.chip != .esp32_h2) {
            radios.validate();
            if (compatibility.chip == .esp32_c6 and radios.ble) _ = @import("with_ble");
        } else if (h2_pair_layout) {
            radios.validate();
            _ = @import("esp-h2-ble-archives");
            _ = @import("esp-h2-radio-blobs");
        } else if (radios.ble and radios.ieee802154) {
            @compileError("ESP32-H2 BLE and IEEE 802.15.4 together require with_portable_ieee802154_coex");
        } else if (radios.wifi or (radios.ieee802154 and !@hasDecl(microzig.hal.radio, "Portable802154"))) {
            @compileError("Radio drivers are not ported to ESP32-H2");
        } else if (radios.ble) {
            _ = @import("esp-h2-ble-archives");
        }
        @import("hal/ecc/policy.zig").validate(compatibility.chip, microzig.options.hal.ecc);
        // Keep otherwise unused register accessors in firmware compile coverage.
        if (!compatibility.has_clic and compatibility.chip != .esp32_h2)
            @export(&compile_check_accessors, .{ .name = "esp_compile_check_accessors" });

        // export atomic intrinsics
        _ = @import("hal/atomic.zig");

        @export(&app_desc, .{
            .name = "esp_app_desc",
            .section = ".app_desc",
        });
    }
}

pub const HAL_Options = struct {
    /// Independent S31 secondary handlers; no automatic core-0 slot injection.
    core1_interrupts: microzig.cpu.InterruptOptions = .{},
    multicore: if (is_s31) system.MulticoreOptions else struct {
        enable: bool = false,
    } = .{},
    info: struct {
        project_name: []const u8 = "Untitled Project",
        secure_version: u32 = 0,
        version: []const u8 = "0.0.0",
    } = .{},
    rtos: if (compatibility.chip == .esp32_p4) S31_RtosOptions else rtos.Options = .{},
    /// ESP32-C6: repair the SYSTIMER counters, which can lose bits while a radio transmits. `.auto` turns
    /// it on with `rtos.enable` and a radio in `radio.radios`, where Wi-Fi is selected by default, unless
    /// the image has an LP core companion. Such an image needs `.off` to write unit 0 itself. The RTOS
    /// owns unit 1 either way. See docs/design/esp-systimer-guard.md.
    systimer_guard: guard_config.Mode = .auto,
    radio: if (compatibility.has_clic) S31_RadioOptions else radio.Options = .{},
    /// The secret P-256 policy of `hal.ecc`: `secret_policy` and `secret_policy_not_default`
    /// (docs/design/esp-ecc-blinding.md, Secret policy).
    ecc: @import("hal/ecc/policy.zig").Options = .{},
    /// Recover USB Serial/JTAG at startup after RWDT core reset on C6 or watchdog reset on H2.
    /// Disable when the application manages USB recovery itself.
    recover_usb_at_startup: bool = true,
    /// RAM reserved for complete USB Serial/JTAG log lines, including their lengths.
    /// Defaults to 2048 bytes. Images declaring esp_ieee802154_portable default
    /// to zero (immediate writes) while held replay is qualified against the radio
    /// IRQ entry budget. Set a positive size to opt back into holding.
    usb_serial_jtag_log_hold_size: usize = if (@hasDecl(@import("root"), "esp_ieee802154_portable")) 0 else 2048,
    /// CPU slot for held log replay. Null leaves replay to log calls and flush.
    /// Ignored when holding is disabled. Service mode owns all USB INT_ENA bits
    /// and the .usb_device source mapping. Application USB interrupts are unsupported.
    /// Log calls can return before delivery. Flush the logger before reset or sleep.
    usb_serial_jtag_log_interrupt: ?@import("interrupt-encoding").Interrupt = .interrupt27,
    /// FROM_CPU source reserved for the USB logger service slot.
    usb_serial_jtag_log_pend: system.CPU_Interrupt = .cpu_interrupt_3,
    /// Instrumentation for the USB logger self-test. The normal logger has no trace.
    usb_serial_jtag_bench: ?type = null,
    /// On C6 and H2, disable retained EXT1 selection and release its pad holds at startup.
    /// Disable when the application manages retained wake pads itself.
    release_ext1_holds_at_startup: bool = true,
    lp_companion_descriptor: ?@import("hal/lp_companion_abi.zig").Descriptor = null,
    lp_companion_image: []const u8 = &.{},
};

/// Clock config applied by the default `init()` function of the hal.
pub const clock_config: clocks.Config = .default;

pub fn init() void {
    init_sequence(clock_config);
}

/// Allows you to easily swap the clock config while using the recommended init sequence. To be used
/// with a custom `init()` function.
pub fn init_sequence(clock_cfg: clocks.Config) void {
    if (is_s31) {
        system.require_primary_init();
        system.init(clock_cfg);
        if (microzig.options.hal.multicore.enable or microzig.options.hal.rtos.enable) time.init();
        if (microzig.options.hal.rtos.enable) rtos.init();
        return;
    }
    if (compatibility.chip == .esp32_p4) {
        system.init(clock_cfg);
        return;
    }
    if (comptime lp_companion_enabled) {
        @import("hal/lp_companion_hp.zig").init_sequence(clock_cfg);
        return;
    }
    cache.init();

    wdt.disable_at_boot();

    clock_cfg.apply();

    system.init();

    if (comptime compatibility.chip == .esp32_h2)
        sleep.startup(microzig.options.hal.release_ext1_holds_at_startup);

    time.init();

    if (comptime compatibility.chip == .esp32_c6 and microzig.options.hal.release_ext1_holds_at_startup)
        clocks.sleep.release_ext1_holds_at_startup();

    // Reconnect needs the clocks preserved by system.init() and SYSTIMER's
    // bounded waits. Run before RTOS tasks or application USB users can start.
    // C3 USJ is not affected by SRST (C3 TRM v1.4 §30.3.4).
    // It also keeps its USB connection through RWDT core reset.
    if (comptime compatibility.chip != .esp32_c3 and microzig.options.hal.recover_usb_at_startup)
        wdt.Rtc.recover_usb_at_startup();

    if (comptime compatibility.chip == .esp32_c3 or compatibility.chip == .esp32_c6 or compatibility.chip == .esp32_h2)
        usb_serial_jtag.init_interrupt();

    if (microzig.options.hal.rtos.enable)
        rtos.init();
}

// Don't change the name of this export, it is checked by espflash tool. Only
// these fields are populated here. The others will be set by elf2image.
const app_desc: esp_image.AppDesc = .{
    .secure_version = microzig.options.hal.info.secure_version,
    .version = str(32, microzig.options.hal.info.version),
    .project_name = str(32, microzig.options.hal.info.project_name),
};

fn str(comptime l: usize, comptime s: []const u8) [l]u8 {
    // l - 1 because we need to add a null byte at the end
    if (s.len > l - 1) {
        @compileError(std.fmt.comptimePrint("string `{s}` doesn't fit in buffer with len {d}", .{ s, l }));
    }

    var buf = std.mem.zeroes([l]u8);
    std.mem.copyForwards(u8, buf[0..s.len], s);
    return buf;
}

test {
    _ = twai;
    _ = rmt;
    _ = flash;
    _ = adc;
    _ = efuse;
    _ = temperature;
    _ = rtos;
    _ = radio;
    _ = usb_serial_jtag;
    _ = @import("hal/usb_serial_jtag/state.zig");
    _ = @import("hal/gpio_encoding.zig");
    _ = @import("hal/gpio/esp32_c6.zig");
    _ = @import("hal/i2c_logic.zig");
    _ = @import("interrupt-encoding");
}

// Never called: exporting forces body analysis for the real chip register types.
// A host test cannot validate these MMIO layouts or RISC-V interrupt accessors.
fn compile_check_accessors(index: u32) callconv(.c) void {
    const pin = gpio.num(@intCast(index % gpio.pin_count));
    const unit_index: u1 = @truncate(index);
    const int: microzig.cpu.Interrupt = @fromBackingInt(@as(u5, @intCast(index % 31 + 1)));
    systimer.unit(unit_index).write(0);
    pin.set_drive_strength(.@"10mA");
    pin.set_input_filter_enabled(false);
    gpio.InputSignal.i2cext0_sda.set_input_invert(false);
    pin.set_output_invert(false);
    microzig.cpu.interrupt.clear_pending(int);
    std.mem.doNotOptimizeAway(microzig.cpu.interrupt.get_type(int));
    std.mem.doNotOptimizeAway(microzig.cpu.interrupt.get_mapped_interrupt(.i2c_ext0));
    // Compile the partition/flash adapter for each target without executing it.
    const device: flash.Flash = .{ .size = 0x400000, .protected_end = 0x400000, .allow_running_image = false };
    const backend = nvs_flash.open(device, "nvs") catch return;
    var word: [4]u8 = undefined;
    backend.read(0, &word) catch return;
    backend.write(0, &word) catch return;
    backend.erase(0) catch return;
}

test {
    _ = @import("hal/uart/timing.zig");
    _ = @import("hal/clocks/esp32_c6_pll.zig");
    _ = @import("hal/clocks/esp32_h2.zig");
    _ = @import("hal/radio/ieee802154_frame.zig");
    _ = @import("hal/radio/ieee802154_rx.zig");
    _ = @import("hal/radio/esp32_h2_bluetooth.zig");
    _ = @import("hal/radio/ble/esp32_h2_coex.zig");
    _ = @import("hal/radio/ieee802154_coex_clocks.zig");
    if (@hasDecl(microzig, "ble_scheduler_test") and compatibility.chip == .esp32_h2)
        _ = @import("hal/radio/ble/npl.zig");
}

test "BLE controller API exposes only application declarations" {
    if (!@hasDecl(microzig, "ble_scheduler_test")) return error.SkipZigTest;
    const ble = radio.bluetooth;
    const names = .{ "Controller", "Error", "Packet", "PacketKind", "host", "SecurityProvider", "interrupt_handler" };
    try std.testing.expectEqual(names.len, std.meta.declarations(ble).len);
    inline for (names) |name| try std.testing.expect(@hasDecl(ble, name));

    try std.testing.expect(!@hasDecl(radio, "set_clock_user"));
    try std.testing.expect(!@hasDecl(clocks, "pin_ble_frequencies"));
    try std.testing.expect(!@hasDecl(clocks, "ble_apb_frequency"));
    try std.testing.expect(!@hasDecl(rng, "ble_random_u32"));
    try std.testing.expect(!@hasDecl(rng, "c6_ble_random_u32"));
    try std.testing.expect(!@hasDecl(rng, "random_u32_spaced"));
}

pub const sigma_delta = if (compatibility.has_clic) clic_unported("sigma_delta") else @import("hal/sigma_delta.zig");

pub const pcnt = switch (compatibility.chip) {
    .esp32_s31 => @import("hal/pcnt/esp32_s31.zig"),
    .esp32_p4 => clic_unported("pcnt"),
    else => @import("hal/pcnt.zig"),
};

pub const etm = if (compatibility.has_clic) clic_unported("etm") else @import("hal/etm.zig");

pub const mcpwm = switch (compatibility.chip) {
    .esp32_s31 => @import("hal/mcpwm/esp32_s31.zig"),
    .esp32_p4 => clic_unported("mcpwm"),
    else => @import("hal/mcpwm.zig"),
};

pub const lp_io = unported("lp_io", if (compatibility.chip == .esp32_c6) if (lp_companion_enabled) @import("hal/lp_io.zig").CompanionApi else @import("hal/lp_io.zig") else void);

pub const lp_timer = switch (compatibility.chip) {
    .esp32_c3 => unported("lp_timer", void),
    .esp32_c6 => @import("hal/lp_timer.zig"),
    .esp32_h2 => @import("hal/lp_timer_h2.zig"),
    .esp32_s31, .esp32_p4 => clic_unported("lp_timer"),
};

pub const lp_uart = unported("lp_uart", if (compatibility.chip == .esp32_c6) if (lp_companion_enabled) @import("hal/lp_uart.zig").CompanionApi else @import("hal/lp_uart.zig") else void);

pub const lp_i2c = unported("lp_i2c", if (compatibility.chip == .esp32_c6) if (lp_companion_enabled) @import("hal/lp_i2c.zig").CompanionApi else @import("hal/lp_i2c.zig") else void);

pub const sha = if (compatibility.has_clic) clic_unported("sha") else @import("hal/sha.zig");

pub const aes = if (compatibility.has_clic) clic_unported("aes") else @import("hal/aes.zig");

pub const rsa = if (compatibility.has_clic) clic_unported("rsa") else @import("hal/rsa.zig");

pub const ecc = if (compatibility.has_clic) clic_unported("ecc") else @import("hal/ecc.zig");

const rng_impl = @import("hal/rng.zig");

pub const mmu = if (is_s31) @import("hal/mmu_s31.zig") else @compileError("hal.mmu requires ESP32-S31");
