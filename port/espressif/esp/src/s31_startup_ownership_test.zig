const std = @import("std");

test "S31 DMA cancel reconciles inside the transition mask" {
    const source = @embedFile("hal/gdma/esp32_s31.zig");
    const start = std.mem.indexOf(u8, source, "pub fn cancel(self: *Self)").?;
    const end = std.mem.indexOfPos(u8, source, start, "pub fn stop(").?;
    const body = source[start..end];
    const masked = std.mem.indexOf(u8, body, "defer cs.leave();").?;
    const snapshot = std.mem.indexOf(u8, body, "self.record_locked(false);").?;
    const cancel = std.mem.indexOf(u8, body, "try self.machine.cancel();").?;
    try std.testing.expect(masked < snapshot and snapshot < cancel);
}

test "S31 peripheral lease entries guard before handle or singleton access" {
    const source = @embedFile("hal/clocks/esp32_s31.zig");
    inline for (.{
        "pub fn claim(self: *PeripheralLease, peripheral: Peripheral, parent: Parent) (LeaseError || error{ ClockUpdateTimeout, UnsupportedRate })!void {",
        "pub fn reset(self: *PeripheralLease) LeaseError!void {",
        "pub fn readback(self: *PeripheralLease) LeaseError!bool {",
        "pub fn deinit(self: *PeripheralLease) LeaseError!void {",
    }) |signature| try expect_first(source, signature, "@import(\"../primary_guard.zig\").require_primary();");
}

test "S31 DMA hardware entries guard before handle or registry access" {
    const source = @embedFile("hal/gdma/esp32_s31.zig");
    var offset: usize = 0;
    var entries: usize = 0;
    while (std.mem.indexOfPos(u8, source, offset, "pub fn ")) |start| {
        const signature_end = std.mem.indexOfPos(u8, source, start, "{").? + 1;
        const signature = source[start..signature_end];
        offset = signature_end;
        if (std.mem.startsWith(u8, signature, "pub fn Channel(") or
            std.mem.startsWith(u8, signature, "pub fn Copy(") or
            std.mem.startsWith(u8, signature, "pub fn source(")) continue;
        const body = std.mem.trimStart(u8, source[signature_end..], " \r\n");
        try std.testing.expect(std.mem.startsWith(u8, body, "guard.require_primary();"));
        entries += 1;
    }
    try std.testing.expect(entries >= 19);
}

fn expect_first(source: []const u8, signature: []const u8, first: []const u8) !void {
    const offset = std.mem.indexOf(u8, source, signature) orelse return error.MissingEntry;
    const body = std.mem.trimStart(u8, source[offset + signature.len ..], " \r\n");
    try std.testing.expect(std.mem.startsWith(u8, body, first));
}

test "global S31 HAL initialization rejects secondary before system or RTOS initialization" {
    const hal = @embedFile("hal.zig");
    try expect_first(hal, "pub fn init() void {", "init_sequence(clock_config);");
    try expect_first(hal, "pub fn init_sequence(clock_cfg: clocks.Config) void {", "if (is_s31) {\n        system.require_primary_init();");
}

test "direct S31 system initialization rejects secondary before watchdog clocks or reset" {
    const system = @embedFile("hal/system/esp32_s31.zig");
    try expect_first(system, "pub fn early_init() void {", "require_primary_init();");
    try expect_first(system, "pub fn init(config: clocks.Config) void {", "require_primary_init();");
    const guard = system[std.mem.indexOf(u8, system, "pub inline fn require_primary_init() void {").?..];
    const hart = std.mem.indexOf(u8, guard, "if (core_id() != 0)").?;
    const fault = std.mem.indexOf(u8, guard, "multicore.secondary_fault(.primary_handler_wrong_core)").?;
    const barrier = std.mem.indexOf(u8, guard, "asm volatile").?;
    try std.testing.expect(hart < fault and fault < barrier);
}

test "shared HAL entries guard before their first operation" {
    try expect_first(@embedFile("hal/rng.zig"), "pub fn random_u32() u32 {", "@import(\"primary_guard.zig\").require_primary();");
    try expect_first(@embedFile("hal/rng.zig"), "pub fn s31_startup_result() u32 {", "@import(\"primary_guard.zig\").require_primary();");
    try expect_first(@embedFile("hal/rng.zig"), "pub fn s31_recovery_result() struct { recoveries: u32, last_error_code: u32 } {", "@import(\"primary_guard.zig\").require_primary();");
    try expect_first(@embedFile("hal/rng.zig"), "pub fn enable_s31() void {", "@import(\"primary_guard.zig\").require_primary();");
    try expect_first(@embedFile("hal/rng.zig"), "pub fn read(buf: []u8) void {", "@import(\"primary_guard.zig\").require_primary();");
    try expect_first(@embedFile("hal/gpio.zig"), "pub fn connect_constant_to_peripheral(signal: InputSignal, level: u1) void {", "@import(\"primary_guard.zig\").require_primary();");
    try expect_first(@embedFile("hal/gpio.zig"), "pub fn apply(self: Pin, config: Config) void {", "@import(\"primary_guard.zig\").require_primary();");
    try expect_first(@embedFile("hal/gpio.zig"), "pub fn connect_peripheral_to_output(self: Pin, options: ConnectToOutputOptions) void {", "@import(\"primary_guard.zig\").require_primary();");
    try expect_first(@embedFile("hal/gpio.zig"), "pub fn get_output_routing(self: Pin) OutputRouting {", "@import(\"primary_guard.zig\").require_primary();");
    try expect_first(@embedFile("hal/gpio.zig"), "pub fn restore_output_routing(self: Pin, routing: OutputRouting) void {", "@import(\"primary_guard.zig\").require_primary();");
    try expect_first(@embedFile("hal/gpio.zig"), "pub fn connect_input_to_peripheral(self: Pin, options: ConnectToInputOptions) void {", "@import(\"primary_guard.zig\").require_primary();");
    try expect_first(@embedFile("hal/gpio.zig"), "pub fn set_output_enabled(self: Pin, enable: bool) void {", "@import(\"primary_guard.zig\").require_primary();");
    try expect_first(@embedFile("hal/gpio.zig"), "pub fn set_output_invert(self: Pin, invert: bool) void {", "@import(\"primary_guard.zig\").require_primary();");
    try expect_first(@embedFile("hal/gpio.zig"), "pub fn set_input_enabled(self: Pin, enable: bool) void {", "@import(\"primary_guard.zig\").require_primary();");
    try expect_first(@embedFile("hal/gpio.zig"), "pub fn set_input_filter_enabled(self: Pin, enable: bool) void {", "@import(\"primary_guard.zig\").require_primary();");
    try expect_first(@embedFile("hal/gpio.zig"), "pub fn set_pull(self: Pin, pull: Pull) void {", "@import(\"primary_guard.zig\").require_primary();");
    try expect_first(@embedFile("hal/gpio.zig"), "pub fn set_drive_strength(self: Pin, drive_strength: DriveStrength) void {", "@import(\"primary_guard.zig\").require_primary();");
    try expect_first(@embedFile("hal/gpio.zig"), "pub fn set_open_drain(self: Pin, open_drain: bool) void {", "@import(\"primary_guard.zig\").require_primary();");
    try expect_first(@embedFile("hal/gpio.zig"), "pub fn set_interrupt_type(self: Pin, event: Event) void {", "@import(\"primary_guard.zig\").require_primary();");
    try expect_first(@embedFile("hal/gpio.zig"), "pub fn set_interrupt_enabled(self: Pin, enable: bool) void {", "@import(\"primary_guard.zig\").require_primary();");
    try expect_first(@embedFile("hal/gpio.zig"), "pub fn interrupt_status(self: Pin) bool {", "@import(\"primary_guard.zig\").require_primary();");
    try expect_first(@embedFile("hal/gpio.zig"), "pub fn clear_interrupt(self: Pin) void {", "@import(\"primary_guard.zig\").require_primary();");
    try expect_first(@embedFile("hal/gpio.zig"), "pub fn put(self: Pin, level: u1) void {", "@import(\"primary_guard.zig\").require_primary();");
    try expect_first(@embedFile("hal/gpio.zig"), "pub fn read(self: Pin) u1 {", "@import(\"primary_guard.zig\").require_primary();");
    try expect_first(@embedFile("hal/gpio.zig"), "pub fn toggle(self: Pin) void {", "@import(\"primary_guard.zig\").require_primary();");
    try expect_first(@embedFile("hal/psram_s31.zig"), "pub fn is_mapped() bool {", "@import(\"primary_guard.zig\").require_primary();");
    try expect_first(@embedFile("hal/psram_s31.zig"), "pub fn init() Error![]align(4) u8 {", "@import(\"primary_guard.zig\").require_primary();");
    try expect_first(@embedFile("hal/time.zig"), "pub fn is_initialized() bool {", "@import(\"primary_guard.zig\").require_primary();");
    try expect_first(@embedFile("hal/time.zig"), "pub fn init() void {", "@import(\"primary_guard.zig\").require_primary();");
    try expect_first(@embedFile("hal/time.zig"), "pub fn get_time_since_boot() time.Absolute {", "@import(\"primary_guard.zig\").require_primary();");
    try expect_first(@embedFile("hal/time.zig"), "pub noinline fn get_time_for_paired_timer() linksection(\".iram1.esp154\") time.Absolute {", "@import(\"primary_guard.zig\").require_primary();");
    try expect_first(@embedFile("hal/time.zig"), "pub fn get_time_since_boot_for_panic() time.Absolute {", "@import(\"primary_guard.zig\").require_primary();");
    try expect_first(@embedFile("hal/time.zig"), "pub fn sleep_ms(time_ms: u32) void {", "@import(\"primary_guard.zig\").require_primary();");
    try expect_first(@embedFile("hal/time.zig"), "pub fn sleep_us(time_us: u64) void {", "@import(\"primary_guard.zig\").require_primary();");
    try expect_first(@embedFile("hal/wdt.zig"), "pub fn disable_at_boot() void {", "@import(\"primary_guard.zig\").require_primary();");
    try expect_first(@embedFile("hal/uart.zig"), "pub fn init(self: UART, config: Config) ConfigError!void {", "@import(\"primary_guard.zig\").require_primary();");
    try expect_first(@embedFile("hal/uart.zig"), "pub fn connect_pins(self: UART, pins: struct { tx: ?gpio.Pin = null, rx: ?gpio.Pin = null }) void {", "@import(\"primary_guard.zig\").require_primary();");
    try expect_first(@embedFile("hal/uart.zig"), "pub fn check_rx_errors(self: UART) Error!void {", "@import(\"primary_guard.zig\").require_primary();");
    try expect_first(@embedFile("hal/uart.zig"), "pub fn clear_rx_errors(self: UART) void {", "@import(\"primary_guard.zig\").require_primary();");
    try expect_first(@embedFile("hal/uart.zig"), "pub fn try_write(self: UART, bytes: []const u8) usize {", "@import(\"primary_guard.zig\").require_primary();");
    try expect_first(@embedFile("hal/uart.zig"), "pub fn try_read(self: UART, bytes: []u8) Error!usize {", "@import(\"primary_guard.zig\").require_primary();");
    try expect_first(@embedFile("hal/uart.zig"), "pub fn write_blocking(self: UART, bytes: []const u8, timeout: ?mtime.Duration) error{Timeout}!void {", "@import(\"primary_guard.zig\").require_primary();");
    try expect_first(@embedFile("hal/uart.zig"), "pub fn write_deadline(self: UART, bytes: []const u8, deadline: mtime.Deadline) error{Timeout}!void {", "@import(\"primary_guard.zig\").require_primary();");
    try expect_first(@embedFile("hal/uart.zig"), "pub fn read_blocking(self: UART, bytes: []u8, timeout: ?mtime.Duration) Error!void {", "@import(\"primary_guard.zig\").require_primary();");
    try expect_first(@embedFile("hal/uart.zig"), "pub fn read_deadline(self: UART, bytes: []u8, deadline: mtime.Deadline) Error!void {", "@import(\"primary_guard.zig\").require_primary();");
    try expect_first(@embedFile("hal/uart.zig"), "pub fn is_tx_idle(self: UART) bool {", "@import(\"primary_guard.zig\").require_primary();");
    try expect_first(@embedFile("hal/uart.zig"), "pub fn flush_blocking(self: UART, timeout: ?mtime.Duration) error{Timeout}!void {", "@import(\"primary_guard.zig\").require_primary();");
    try expect_first(@embedFile("hal/uart.zig"), "pub fn write(comptime index: comptime_int, bytes: []const u8) void {", "@import(\"primary_guard.zig\").require_primary();");
    try expect_first(@embedFile("hal/systimer.zig"), "pub fn apply(self: Unit, config: Config) void {", "@import(\"primary_guard.zig\").require_primary();");
    try expect_first(@embedFile("hal/systimer.zig"), "pub fn write(self: Unit, value: u52) void {", "@import(\"primary_guard.zig\").require_primary();");
    try expect_first(@embedFile("hal/systimer.zig"), "pub fn wait_ticks(self: Unit, start: u52, ticks: u32) error{Timeout}!void {", "@import(\"primary_guard.zig\").require_primary();");
    try expect_first(@embedFile("hal/systimer.zig"), "pub fn delay_ticks(self: Unit, ticks: u32) error{Timeout}!void {", "@import(\"primary_guard.zig\").require_primary();");
    try expect_first(@embedFile("hal/systimer.zig"), "pub inline fn delay_ticks_resident(self: Unit, ticks: u32) error{Timeout}!void {", "@import(\"primary_guard.zig\").require_primary();");
    try expect_first(@embedFile("hal/systimer.zig"), "pub inline fn wait_ticks_resident(self: Unit, start: u52, ticks: u32) error{Timeout}!void {", "@import(\"primary_guard.zig\").require_primary();");
    try expect_first(@embedFile("hal/systimer.zig"), "pub inline fn try_read_resident(self: Unit) error{Timeout}!u52 {", "@import(\"primary_guard.zig\").require_primary();");
    try expect_first(@embedFile("hal/systimer.zig"), "pub inline fn try_read(self: Unit) error{Timeout}!u52 {", "@import(\"primary_guard.zig\").require_primary();");
    try expect_first(@embedFile("hal/systimer.zig"), "pub fn read_or_fallback(self: Unit) u52 {", "@import(\"primary_guard.zig\").require_primary();");
    try expect_first(@embedFile("hal/systimer.zig"), "pub fn read(self: Unit) u52 {", "@import(\"primary_guard.zig\").require_primary();");
    try expect_first(@embedFile("hal/systimer.zig"), "pub fn read_extended(self: Unit) u64 {", "@import(\"primary_guard.zig\").require_primary();");
    try expect_first(@embedFile("hal/systimer.zig"), "pub fn read_extended_or_fallback(self: Unit) u64 {", "@import(\"primary_guard.zig\").require_primary();");
    try expect_first(@embedFile("hal/systimer.zig"), "pub inline fn refresh_timeline(comptime self: Unit) void {", "@import(\"primary_guard.zig\").require_primary();");
    try expect_first(@embedFile("hal/systimer.zig"), "pub inline fn read_resident(self: Unit) u52 {", "@import(\"primary_guard.zig\").require_primary();");
    try expect_first(@embedFile("hal/systimer.zig"), "pub inline fn read_raw_resident(comptime self: Unit, comptime fail: fn () noreturn) u52 {", "@import(\"primary_guard.zig\").require_primary();");
    try expect_first(@embedFile("hal/systimer.zig"), "pub inline fn read_extended_resident(comptime self: Unit, comptime fail: ?fn () noreturn) u64 {", "@import(\"primary_guard.zig\").require_primary();");
    try expect_first(@embedFile("hal/systimer.zig"), "pub inline fn try_read_extended_masked(comptime self: Unit, stats: anytype, out: *u64) bool {", "@import(\"primary_guard.zig\").require_primary();");
    try expect_first(@embedFile("hal/systimer.zig"), "pub fn request(self: *Fake) void {", "@import(\"primary_guard.zig\").require_primary();");
    try expect_first(@embedFile("hal/systimer.zig"), "pub fn wait_valid(self: *Fake, _: u32) bool {", "@import(\"primary_guard.zig\").require_primary();");
    try expect_first(@embedFile("hal/systimer.zig"), "pub fn snapshot(self: *Fake, _: u32) ?u52 {", "@import(\"primary_guard.zig\").require_primary();");
    try expect_first(@embedFile("hal/systimer.zig"), "pub inline fn request(_: Self) void {", "@import(\"primary_guard.zig\").require_primary();");
    try expect_first(@embedFile("hal/systimer.zig"), "pub inline fn wait_valid(self: Self, comptime limit: u32) bool {", "@import(\"primary_guard.zig\").require_primary();");
    try expect_first(@embedFile("hal/systimer.zig"), "pub inline fn poll_valid(_: Self, comptime limit: u32, comptime count: bool) u32 {", "@import(\"primary_guard.zig\").require_primary();");
    try expect_first(@embedFile("hal/systimer.zig"), "pub inline fn snapshot(_: Self, comptime limit: u32) ?u52 {", "@import(\"primary_guard.zig\").require_primary();");
    try expect_first(@embedFile("hal/systimer.zig"), "pub inline fn read_op(_: Self) Op {", "@import(\"primary_guard.zig\").require_primary();");
    try expect_first(@embedFile("hal/systimer.zig"), "pub inline fn valid(self: Self) bool {", "@import(\"primary_guard.zig\").require_primary();");
    try expect_first(@embedFile("hal/systimer.zig"), "pub inline fn low(_: Self) u32 {", "@import(\"primary_guard.zig\").require_primary();");
    try expect_first(@embedFile("hal/systimer.zig"), "pub inline fn high(_: Self) u20 {", "@import(\"primary_guard.zig\").require_primary();");
    try expect_first(@embedFile("hal/systimer.zig"), "pub fn set_enabled(self: Alarm, enable: bool) void {", "@import(\"primary_guard.zig\").require_primary();");
    try expect_first(@embedFile("hal/systimer.zig"), "pub fn set_unit(self: Alarm, unit_: Unit) void {", "@import(\"primary_guard.zig\").require_primary();");
    try expect_first(@embedFile("hal/systimer.zig"), "pub fn set_mode(self: Alarm, mode: Mode) void {", "@import(\"primary_guard.zig\").require_primary();");
    try expect_first(@embedFile("hal/systimer.zig"), "pub fn set_period(self: Alarm, value: u26) void {", "@import(\"primary_guard.zig\").require_primary();");
    try expect_first(@embedFile("hal/systimer.zig"), "pub fn set_target(self: Alarm, value: u52) void {", "@import(\"primary_guard.zig\").require_primary();");
    try expect_first(@embedFile("hal/systimer.zig"), "pub fn set_interrupt_enabled(self: Alarm, enable: bool) void {", "@import(\"primary_guard.zig\").require_primary();");
    try expect_first(@embedFile("hal/systimer.zig"), "pub inline fn clear_interrupt(self: Alarm) void {", "@import(\"primary_guard.zig\").require_primary();");
    try expect_first(@embedFile("hal/clocks/esp32_s31.zig"), "pub fn apply(self: Config) !u32 {", "@import(\"../primary_guard.zig\").require_primary();");
    try expect_first(@embedFile("hal/clocks/esp32_s31.zig"), "pub fn read_frequencies() error{ ClockUpdateTimeout, UnsupportedRate }!Frequencies {", "@import(\"../primary_guard.zig\").require_primary();");
    try expect_first(@embedFile("hal/clocks/esp32_s31.zig"), "pub fn configure_regulator() error{RegulatorNotReady}!void {", "@import(\"../primary_guard.zig\").require_primary();");
    try expect_first(@embedFile("hal/clocks/esp32_s31.zig"), "pub fn regulator_ready() bool {", "@import(\"../primary_guard.zig\").require_primary();");
    try expect_first(@embedFile("hal/clocks/esp32_s31.zig"), "pub fn enable(module: Module) void {", "@import(\"../primary_guard.zig\").require_primary();");
    try expect_first(@embedFile("hal/clocks/esp32_s31.zig"), "pub fn reset(module: Module) void {", "@import(\"../primary_guard.zig\").require_primary();");
    try expect_first(@embedFile("hal/clocks/esp32_s31.zig"), "pub fn open_gate(reg: anytype, comptime field: []const u8) bool {", "@import(\"../primary_guard.zig\").require_primary();");
    try expect_first(@embedFile("hal/clocks/esp32_s31.zig"), "pub fn release_gate(reg: anytype, comptime field: []const u8, opened: bool) void {", "@import(\"../primary_guard.zig\").require_primary();");
    try expect_first(@embedFile("hal/clocks/esp32_s31.zig"), "pub fn init_systimer() void {", "@import(\"../primary_guard.zig\").require_primary();");
    try expect_first(@embedFile("hal/clocks/esp32_s31.zig"), "pub fn ensure_systimer_unit0() SystimerError!void {", "@import(\"../primary_guard.zig\").require_primary();");
    try expect_first(@embedFile("hal/clocks/esp32_s31.zig"), "pub fn ensure_usb_bbpll(comptime systimer: type) ReferenceClockError!bool {", "@import(\"../primary_guard.zig\").require_primary();");
    try expect_first(@embedFile("hal/gpio/esp32_s31.zig"), "pub fn set_input_invert(self: InputSignal, invert: bool) void {", "@import(\"../primary_guard.zig\").require_primary();");
    try expect_first(@embedFile("hal/gpio/esp32_s31.zig"), "pub fn assert_usb_disabled(pin: u6) void {", "@import(\"../primary_guard.zig\").require_primary();");
    try expect_first(@embedFile("hal/gpio/esp32_s31.zig"), "pub fn set_mux(pin: u6, options: struct {\n    pull_down: bool,\n    pull_up: bool,\n    drive_strength: u2,\n    input_enable: bool,\n    function: u3,\n    input_filter_enable: bool,\n}) void {", "@import(\"../primary_guard.zig\").require_primary();");
    try expect_first(@embedFile("hal/gpio/esp32_s31.zig"), "pub fn set_pull(pin: u6, down: bool, up: bool) void {", "@import(\"../primary_guard.zig\").require_primary();");
    try expect_first(@embedFile("hal/gpio/esp32_s31.zig"), "pub fn set_drive_strength(pin: u6, value: u2) void {", "@import(\"../primary_guard.zig\").require_primary();");
    try expect_first(@embedFile("hal/gpio/esp32_s31.zig"), "pub fn set_input_enabled(pin: u6, enable: bool) void {", "@import(\"../primary_guard.zig\").require_primary();");
    try expect_first(@embedFile("hal/gpio/esp32_s31.zig"), "pub fn get_input_enabled(pin: u6) bool {", "@import(\"../primary_guard.zig\").require_primary();");
    try expect_first(@embedFile("hal/gpio/esp32_s31.zig"), "pub fn set_input_filter_enabled(pin: u6, enable: bool) void {", "@import(\"../primary_guard.zig\").require_primary();");
    try expect_first(@embedFile("hal/gpio/esp32_s31.zig"), "pub fn set_open_drain(pin: u6, enable: bool) void {", "@import(\"../primary_guard.zig\").require_primary();");
    try expect_first(@embedFile("hal/gpio/esp32_s31.zig"), "pub fn select_gpio_output(pin: u6) void {", "@import(\"../primary_guard.zig\").require_primary();");
    try expect_first(@embedFile("hal/gpio/esp32_s31.zig"), "pub fn set_output_signal(pin: u6, options: struct {\n    signal: u9,\n    invert: bool,\n    output_enable_signal_controlled_by_peripheral: bool,\n    invert_output_enable_signal: bool,\n}) void {", "@import(\"../primary_guard.zig\").require_primary();");
    try expect_first(@embedFile("hal/gpio/esp32_s31.zig"), "pub fn get_output_routing(pin: u6) u32 {", "@import(\"../primary_guard.zig\").require_primary();");
    try expect_first(@embedFile("hal/gpio/esp32_s31.zig"), "pub fn set_output_routing(pin: u6, raw: u32) void {", "@import(\"../primary_guard.zig\").require_primary();");
    try expect_first(@embedFile("hal/gpio/esp32_s31.zig"), "pub fn set_output_invert(pin: u6, invert: bool) void {", "@import(\"../primary_guard.zig\").require_primary();");
    try expect_first(@embedFile("hal/gpio/esp32_s31.zig"), "pub fn set_input_signal(signal: u8, pin: u6, invert: bool) void {", "@import(\"../primary_guard.zig\").require_primary();");
    try expect_first(@embedFile("hal/gpio/esp32_s31.zig"), "pub fn set_input_constant(signal: u8, level: u1) void {", "@import(\"../primary_guard.zig\").require_primary();");
    try expect_first(@embedFile("hal/gpio/esp32_s31.zig"), "pub fn input_has_reset_routing(signal: u8) bool {", "@import(\"../primary_guard.zig\").require_primary();");
    try expect_first(@embedFile("hal/gpio/esp32_s31.zig"), "pub fn uart0_rxd_on_iomux() bool {", "@import(\"../primary_guard.zig\").require_primary();");
    try expect_first(@embedFile("hal/gpio/esp32_s31.zig"), "pub fn set_output_enabled(pin: u6, enable: bool) void {", "@import(\"../primary_guard.zig\").require_primary();");
    try expect_first(@embedFile("hal/gpio/esp32_s31.zig"), "pub fn put(pin: u6, level: u1) void {", "@import(\"../primary_guard.zig\").require_primary();");
    try expect_first(@embedFile("hal/gpio/esp32_s31.zig"), "pub fn read(pin: u6) u1 {", "@import(\"../primary_guard.zig\").require_primary();");
    try expect_first(@embedFile("hal/gpio/esp32_s31.zig"), "pub fn set_interrupt_type(pin: u6, event: u3) void {", "@import(\"../primary_guard.zig\").require_primary();");
    try expect_first(@embedFile("hal/gpio/esp32_s31.zig"), "pub fn set_interrupt_enabled(pin: u6, enable: bool) void {", "@import(\"../primary_guard.zig\").require_primary();");
    try expect_first(@embedFile("hal/gpio/esp32_s31.zig"), "pub fn interrupt_status(pin: u6) bool {", "@import(\"../primary_guard.zig\").require_primary();");
    try expect_first(@embedFile("hal/gpio/esp32_s31.zig"), "pub fn clear_interrupt(pin: u6) void {", "@import(\"../primary_guard.zig\").require_primary();");
}

test "launch preserves wrong core error before shared state" {
    const source = @embedFile("hal/system/multicore_s31.zig");
    try expect_first(source, "pub fn launch_core1(config: Descriptor) Error!void {", "const core = system.core_id();");
    const begin = std.mem.indexOf(u8, source, "const core = system.core_id();").?;
    try std.testing.expect(std.mem.startsWith(u8, source[begin..],
        \\const core = system.core_id();
        \\    // Preserve wrong-core rejection before consulting any local mask or state.
        \\    try logic.preflight(core, if (core == 0) microzig.cpu.interrupt.dispatch_masked() else false);
        \\    try logic.launch_gate(state());
    ));
    try std.testing.expectError(error.WrongCore, @import("hal/system/s31_launch.zig").preflight(1, false));
    try std.testing.expectError(error.WrongCore, @import("hal/system/s31_launch.zig").preflight(1, true));
}

test "owned pending lines permit secondary without primary guard" {
    try expect_first(@embedFile("hal/system/esp32_s31.zig"), "pub fn set_pending(self: CPU_Interrupt, pending: bool) void {", "const hp = peripherals.HP_SYS;");
}

test "S31 PSRAM init accepts a supply left on by a reset" {
    const source = @embedFile("hal/psram_s31.zig");
    const start = std.mem.indexOf(u8, source, "pub fn init() ") orelse return error.MissingEntry;
    const end = std.mem.indexOfPos(u8, source, start, "try clocks.ensure_systimer_unit0();") orelse return error.MissingEffect;
    try std.testing.expect(std.mem.indexOf(u8, source[start..end], "PSRAM_CFG.read()") == null);
}

test "S31 PSRAM holds MPLL calibration stopped before power-up" {
    const source = @embedFile("hal/psram_s31.zig");
    const stop = std.mem.indexOf(u8, source, "pll.modify(.{ .REG_MSPI_CAL_STOP = 1 });") orelse return error.MissingCheck;
    const strobe = std.mem.indexOf(u8, source, "mpll_strobe(.{ \"TIE_HIGH_XPD_MPLL\", \"TIE_HIGH_XPD_MPLL_I2C\" });") orelse return error.MissingEffect;
    const active = std.mem.indexOf(u8, source, ".HP_ACTIVE_XPD_MPLL = 1") orelse return error.MissingEffect;
    try std.testing.expect(stop < strobe and stop < active);
}
