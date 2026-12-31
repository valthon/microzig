const microzig = @import("microzig");
const hal = microzig.hal;
const options = @import("lp_deep_refusal");

pub const lp_deep_companion = true;
pub const lp_companion_bench_watchdog = options.hp_bench;
pub const std_options = if (options.hp_bench)
    microzig.std_options(.{ .logFn = hal.usb_serial_jtag.logger.log })
else
    @import("std").Options{};
pub const panic = if (options.lp) hal.lp_companion.panic else microzig.panic;
pub const microzig_options: microzig.Options = .{ .cpu = if (options.lp) .{} else .{ .on_fatal = if (options.refusal == .bench_fault_restart) .restart else .halt }, .hal = if (options.lp) .{
    .lp_companion_descriptor = .{},
} else .{
    .lp_companion_descriptor = switch (options.refusal) {
        .missing_descriptor => null,
        .overlap => .{ .inputs = 4, .ext1 = 4 },
        else => .{},
    },
    .release_ext1_holds_at_startup = options.refusal != .manual_ext1,
} };

comptime {
    microzig.export_startup();
}

extern fn esp_rom_software_reset_cpu(cpu: c_int) callconv(.c) void;
extern fn esp_rom_software_reset_system() callconv(.c) void;

pub fn main() void {
    if (options.hp_bench) hal.usb_serial_jtag.logger.flush(hal.time.deadline_from(hal.time.get_time_since_boot(), .from_ms(150))) catch {
        // Keep the reset or sleep test bounded with no host reading.
    };
    switch (options.refusal) {
        .legacy_config => hal.sleep.enter_deep_sleep(hal.sleep.Config{ .lp_core = false }) catch @panic("sleep refused"),
        .light_sleep => _ = hal.sleep.enter_light_sleep(.{}) catch @panic("sleep refused"),
        .raw_load => hal.lp_core.load(&.{}) catch @panic("load refused"),
        .mailbox => _ = hal.lp_core.Mailbox.read(.sequence),
        .local_irq => microzig.cpu.interrupt.enable(.peripheral),
        .lp_halt => hal.lp_core.halt(),
        .lp_i2c_probe => hal.lp_i2c.probe(0x42, 1000) catch @panic("probe refused"),
        .bench_watchdog_disable => hal.wdt.Rtc.disable(),
        .bench_app_restart => hal.system.restart(),
        .bench_raw_sleep => hal.sleep.enter_deep_sleep(.{}) catch @panic("sleep refused"),
        .bench_sleep_request => _ = hal.sleep.request_sleep(true, 1),
        .bench_rom_cpu => esp_rom_software_reset_cpu(0),
        .bench_rom_system => esp_rom_software_reset_system(),
        else => {},
    }
}
