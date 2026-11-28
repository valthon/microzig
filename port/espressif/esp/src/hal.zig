const builtin = @import("builtin");
const std = @import("std");

pub const esp_image = @import("esp_image");
const microzig = @import("microzig");

pub const lp_core = unported("lp_core", if (compatibility.chip == .esp32_c6) @import("hal/lp_core.zig") else void);

pub const cache = @import("hal/cache.zig");
pub const adc = unported("adc", @import("hal/adc.zig"));
pub const clocks = if (compatibility.chip == .esp32_h2) @import("hal/clocks/esp32_h2.zig") else @import("hal/clocks.zig");
pub const compatibility = @import("hal/compatibility.zig");
pub const drivers = unported("drivers", @import("hal/drivers.zig"));
pub const efuse = if (compatibility.chip == .esp32_h2) @import("hal/efuse_h2.zig") else @import("hal/efuse.zig");
pub const nvs_flash = unported("nvs_flash", @import("hal/nvs_flash.zig"));
pub const nvs = unported("nvs", @import("hal/nvs.zig"));
pub const partition_table = unported("partition_table", @import("hal/partition_table.zig"));
pub const flash = unported("flash", @import("hal/flash.zig"));
pub const parl_io = unported("parl_io", if (compatibility.chip == .esp32_c6) @import("hal/parl_io.zig") else void);
pub const dedicated_gpio = unported("dedicated_gpio", @import("hal/dedicated_gpio.zig"));
pub const gdma = unported("gdma", @import("hal/gdma.zig"));
pub const gpio = @import("hal/gpio.zig");
pub const i2s = unported("i2s", @import("hal/i2s.zig"));
pub const i2c = unported("i2c", @import("hal/i2c.zig"));
pub const ledc = unported("ledc", switch (compatibility.chip) {
    .esp32_c3 => @import("hal/ledc.zig"),
    .esp32_c6 => @import("hal/ledc/esp32_c6.zig"),
    .esp32_h2 => void,
});
pub const radio = if (compatibility.chip == .esp32_h2) @import("hal/radio/esp32_h2.zig") else @import("hal/radio.zig");
pub const rmt = unported("rmt", @import("hal/rmt.zig"));
pub const rng = unported("rng", @import("hal/rng.zig"));
pub const rom = @import("hal/rom.zig");
pub const rtos = unported("rtos", @import("hal/rtos.zig"));
pub const spi = unported("spi", @import("hal/spi.zig"));
pub const system = @import("hal/system.zig");
pub const systimer = @import("hal/systimer.zig");
pub const timer = unported("timer", @import("hal/timer.zig"));
pub const wdt = unported("wdt", @import("hal/wdt.zig"));
pub const time = @import("hal/time.zig");
pub const twai = unported("twai", @import("hal/twai.zig"));
pub const temperature = unported("temperature", @import("hal/temperature.zig"));
pub const uart = @import("hal/uart.zig");
pub const usb_serial_jtag = @import("hal/usb_serial_jtag.zig");

fn unported(comptime name: []const u8, comptime module: type) type {
    compatibility.require_not_esp32_h2("hal." ++ name);
    return module;
}

comptime {
    if (!builtin.is_test) {
        const radios = microzig.options.hal.radio.radios;
        if (compatibility.chip != .esp32_h2) {
            radios.validate();
        } else if (radios.wifi or radios.ble or radios.ieee802154) {
            @compileError("Radio drivers are not ported to ESP32-H2");
        }
        // Keep otherwise unused register accessors in firmware compile coverage.
        if (compatibility.chip != .esp32_h2)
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
    info: struct {
        project_name: []const u8 = "Untitled Project",
        secure_version: u32 = 0,
        version: []const u8 = "0.0.0",
    } = .{},
    rtos: if (compatibility.chip == .esp32_h2) struct { enable: bool = false } else rtos.Options = .{},
    radio: radio.Options = .{},
    /// On C6, recover USB Serial/JTAG at startup after RWDT core reset (0x09).
    /// Disable when the application manages USB recovery itself.
    recover_usb_at_startup: bool = true,
    /// RAM reserved for complete USB Serial/JTAG log lines on C3 and C6.
    /// The first unmasked call probes immediately at boot. After HAL reattach
    /// it probes once 100 ms have elapsed. An unmasked probe poll waits up to
    /// 2 ms for drain. A TX timeout also holds later lines, with no polling
    /// for drain on later calls. In either hold, unmasked calls re-commit a
    /// pending packet at 500 ms intervals and replay after observing drain
    /// and waiting 100 ms to settle.
    /// The logger also uses this space to preserve a formatted line if its
    /// send times out before the first commit. Oversized lines stream directly.
    /// Set to zero for immediate writes.
    usb_serial_jtag_log_hold_size: usize = 2048,
    /// On C6, disable retained EXT1 selection and release its pad holds at startup.
    /// Disable when the application manages retained wake pads itself.
    release_ext1_holds_at_startup: bool = true,
};

/// Clock config applied by the default `init()` function of the hal.
pub const clock_config: clocks.Config = .default;

pub fn init() void {
    init_sequence(clock_config);
}

/// Allows you to easily swap the clock config while using the recommended init sequence. To be used
/// with a custom `init()` function.
pub fn init_sequence(clock_cfg: clocks.Config) void {
    cache.init();

    disable_watchdogs();

    clock_cfg.apply();

    system.init();

    time.init();

    if (comptime compatibility.chip == .esp32_c6 and microzig.options.hal.release_ext1_holds_at_startup)
        clocks.sleep.release_ext1_holds_at_startup();

    // Reconnect needs the clocks preserved by system.init() and SYSTIMER's
    // bounded waits. Run before RTOS tasks or application USB users can start.
    // C3 USJ is not affected by SRST (C3 TRM v1.4 §30.3.4).
    // It also keeps its USB connection through RWDT core reset.
    if (comptime compatibility.chip == .esp32_c6 and microzig.options.hal.recover_usb_at_startup)
        wdt.Rtc.recover_usb_at_startup();

    if (microzig.options.hal.rtos.enable)
        rtos.init();
}

fn disable_watchdogs() void {
    switch (compatibility.chip) {
        .esp32_c3 => wdt.disable_at_boot(),
        // `hal.wdt` drives the esp32c3 register layout only. The esp32c6 moved the rtc watchdogs
        // into the low power domain and has a second timer group whose watchdog the rom
        // bootloader may have armed as well.
        .esp32_c6, .esp32_h2 => {
            const peripherals = microzig.chip.peripherals;
            const TIMG0 = peripherals.TIMG0;
            const TIMG1 = peripherals.TIMG1;
            const LP_WDT = peripherals.LP_WDT;

            // ESP-IDF v6.1.1 esp_hal_wdt/esp32h2/include/hal/{mwdt,lpwdt}_ll.h
            // uses the same write-protect key and MWDT update latch on H2.
            const dogfood = 0x50D83AA1;

            inline for (.{ TIMG0, TIMG1 }) |timg| {
                timg.WDTWPROTECT.raw = dogfood;
                timg.WDTCONFIG0.raw = 0;
                // TIMG_WDTCONFIG0_REG latches the change on the update strobe
                // (C6 TRM v1.2 §14.6, H2 TRM v1.2 §13.6).
                if (compatibility.chip == .esp32_h2) {
                    var disabled: @TypeOf(timg.WDTCONFIG0.read()) = @bitCast(@as(u32, 0));
                    disabled.WDT_CONF_UPDATE_EN = 1;
                    timg.WDTCONFIG0.write(disabled);
                } else {
                    timg.WDTCONFIG0.modify(.{ .WDT_CONF_UPDATE_EN = 1 });
                }
                timg.WDTWPROTECT.raw = 0;
            }

            LP_WDT.WPROTECT.raw = dogfood;
            LP_WDT.CONFIG0.raw = 0;
            LP_WDT.WPROTECT.raw = 0;

            // C6 TRM v1.2 §15.6, register 15.9: unlike C3, SWD uses
            // the same unlock key as the other watchdogs.
            LP_WDT.SWD_WPROTECT.raw = dogfood;
            if (compatibility.chip == .esp32_h2) {
                // ESP32-H2 TRM v1.2 §14.6, RTC_WDT_SWD_CONFIG_REG mixes
                // persistent configuration, status, and write triggers.
                const config = LP_WDT.SWD_CONFIG.read();
                LP_WDT.SWD_CONFIG.write(.{
                    .SWD_AUTO_FEED_EN = config.SWD_AUTO_FEED_EN,
                    .SWD_SIGNAL_WIDTH = config.SWD_SIGNAL_WIDTH,
                    .SWD_DISABLE = 1,
                });
            } else {
                LP_WDT.SWD_CONFIG.modify(.{ .SWD_DISABLE = 1 });
            }
            LP_WDT.SWD_WPROTECT.raw = 0;
        },
    }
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
    _ = @import("hal/clocks/esp32_h2.zig");
    _ = @import("hal/radio/ieee802154_frame.zig");
    _ = @import("hal/radio/ieee802154_rx.zig");
}

pub const sigma_delta = unported("sigma_delta", @import("hal/sigma_delta.zig"));

pub const pcnt = unported("pcnt", @import("hal/pcnt.zig"));

pub const etm = unported("etm", @import("hal/etm.zig"));

pub const mcpwm = unported("mcpwm", @import("hal/mcpwm.zig"));

pub const lp_io = unported("lp_io", if (compatibility.chip == .esp32_c6) @import("hal/lp_io.zig") else void);

pub const lp_timer = unported("lp_timer", if (compatibility.chip == .esp32_c6) @import("hal/lp_timer.zig") else void);

pub const lp_uart = unported("lp_uart", if (compatibility.chip == .esp32_c6) @import("hal/lp_uart.zig") else void);

pub const lp_i2c = unported("lp_i2c", if (compatibility.chip == .esp32_c6) @import("hal/lp_i2c.zig") else void);

pub const sha = unported("sha", @import("hal/sha.zig"));

pub const aes = unported("aes", @import("hal/aes.zig"));

pub const rsa = unported("rsa", @import("hal/rsa.zig"));

pub const ecc = unported("ecc", @import("hal/ecc.zig"));
