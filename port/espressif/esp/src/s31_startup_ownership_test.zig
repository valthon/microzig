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
        "pub fn check_reset(self: *PeripheralLease) LeaseError!void {",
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

test "S31 TIMG cancel reconciles inside the transition mask" {
    const source = @embedFile("hal/timer/esp32_s31.zig");
    const start = std.mem.indexOf(u8, source, "pub fn cancel(self: *Self, timer: Timer)").?;
    const end = std.mem.indexOfPos(u8, source, start, "pub fn stop(").?;
    const body = source[start..end];
    const masked = std.mem.indexOf(u8, body, "defer cs.leave();").?;
    const snapshot = std.mem.indexOf(u8, body, "self.record_locked(timer);").?;
    const cancel = std.mem.indexOf(u8, body, "try machine.cancel();").?;
    try std.testing.expect(masked < snapshot and snapshot < cancel);
}

test "S31 TIMG hardware entries guard before handle or registry access" {
    const source = @embedFile("hal/timer/esp32_s31.zig");
    var offset: usize = 0;
    var entries: usize = 0;
    while (std.mem.indexOfPos(u8, source, offset, "pub fn ")) |start| {
        const signature_end = std.mem.indexOfPos(u8, source, start, "{").? + 1;
        const signature = source[start..signature_end];
        offset = signature_end;
        // Group returns a type; source is a pure encoding accessor; LatchPort
        // is a private register adapter reached only from guarded entries.
        if (std.mem.startsWith(u8, signature, "pub fn Group(") or
            std.mem.startsWith(u8, signature, "pub fn source(") or
            std.mem.indexOf(u8, signature, "(port: *LatchPort)") != null) continue;
        const body = std.mem.trimStart(u8, source[signature_end..], " \r\n");
        try std.testing.expect(std.mem.startsWith(u8, body, "guard.require_primary();"));
        entries += 1;
    }
    try std.testing.expect(entries >= 15);
    try std.testing.expect(std.mem.indexOf(u8, source, "const LatchPort = struct {") != null);
    try std.testing.expect(std.mem.indexOf(u8, source, "pub const LatchPort") == null);
}

test "S31 RMT cancel reconciles inside the transition mask" {
    const source = @embedFile("hal/rmt/esp32_s31.zig");
    const start = std.mem.indexOf(u8, source, "pub fn cancel(self: *Self)").?;
    const end = std.mem.indexOfPos(u8, source, start, "pub fn stop(").?;
    const body = source[start..end];
    const masked = std.mem.indexOf(u8, body, "defer cs.leave();").?;
    const snapshot = std.mem.indexOf(u8, body, "self.record_locked();").?;
    const cancel = std.mem.indexOf(u8, body, "try self.machine.cancel();").?;
    try std.testing.expect(masked < snapshot and snapshot < cancel);
}

test "S31 RMT RAM transfers run between critical sections" {
    const source = @embedFile("hal/rmt/esp32_s31.zig");
    const transfers = [_]struct { entry: []const u8, copy: []const u8, next: []const u8 }{
        .{ .entry = "fn start_tx(", .copy = "for (codes[", .next = "fn start_rx(" },
        .{ .entry = "fn start_rx(", .copy = "for (0..block_words)", .next = "fn record_locked(" },
        .{ .entry = "fn service(", .copy = "for (self.buffer[", .next = "fn read_channel_status(" },
    };
    for (transfers) |transfer| {
        const start = std.mem.indexOf(u8, source, transfer.entry).?;
        const end = std.mem.indexOfPos(u8, source, start, transfer.next).?;
        const body = source[start..end];
        const copy = std.mem.indexOf(u8, body, transfer.copy).?;
        const mask = "defer cs.leave();";
        const first_mask = std.mem.indexOf(u8, body, mask).?;
        // The preparation mask must leave lexical scope before the loop.
        try std.testing.expect(first_mask < copy);
        try std.testing.expect(std.mem.indexOf(u8, body[first_mask..copy], "\n            }") != null);
        try std.testing.expect(std.mem.indexOf(u8, body[copy..], mask) != null);
    }
}

test "S31 RMT hardware entries guard before handle or registry access" {
    const source = @embedFile("hal/rmt/esp32_s31.zig");
    var offset: usize = 0;
    var entries: usize = 0;
    while (std.mem.indexOfPos(u8, source, offset, "pub fn ")) |start| {
        const signature_end = std.mem.indexOfPos(u8, source, start, "{").? + 1;
        offset = signature_end;
        const body = std.mem.trimStart(u8, source[signature_end..], " \r\n");
        try std.testing.expect(std.mem.startsWith(u8, body, "guard.require_primary();"));
        entries += 1;
    }
    try std.testing.expect(entries >= 15);
    // `start` aliases a private function per direction; both guard first.
    inline for (.{
        "fn start_tx(self: *Self, codes: []const Item) Error!u64 {",
        "fn start_rx(self: *Self, buffer: []Item) Error!u64 {",
    }) |signature| try expect_first(source, signature, "guard.require_primary();");
    try std.testing.expect(std.mem.indexOf(u8, source, "pub const start = if (direction == .tx) start_tx else start_rx;") != null);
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

fn entry_body(source: []const u8, signature: []const u8) ![]const u8 {
    const start = std.mem.indexOf(u8, source, signature) orelse return error.MissingEntry;
    const open = std.mem.indexOfPos(u8, source, start + signature.len, "{").?;
    var depth: usize = 1;
    var end = open + 1;
    while (depth != 0) : (end += 1) {
        if (source[end] == '{') depth += 1;
        if (source[end] == '}') depth -= 1;
    }
    return source[open + 1 .. end - 1];
}

test "S31 TIMG and RMT reset failures block new work" {
    const timer = try entry_body(@embedFile("hal/timer/esp32_s31.zig"), "pub fn recover(");
    try std.testing.expect(std.mem.indexOf(u8, timer, "try self.leases[index].check_reset();").? <
        std.mem.indexOf(u8, timer, "machine.phase = .fault;").?);
    try std.testing.expect(std.mem.indexOf(u8, timer, "machine.phase = .fault;").? <
        std.mem.indexOf(u8, timer, "self.leases[index].reset()").?);
    const source = @embedFile("hal/rmt/esp32_s31.zig");
    const recover = try entry_body(source, "pub fn recover(");
    try std.testing.expect(std.mem.indexOf(u8, recover, "try self.lease.check_reset();").? <
        std.mem.indexOf(u8, recover, "self.faulted = true;").?);
    try std.testing.expect(std.mem.indexOf(u8, recover, "self.faulted = true;").? <
        std.mem.indexOf(u8, recover, "self.lease.reset()").?);
    const claim = try entry_body(source[std.mem.indexOf(u8, source, "fn Handle(").?..], "pub fn claim(");
    try std.testing.expect(std.mem.indexOf(u8, claim, "if (group.faulted) return error.Failed;") != null);
}

fn expect_reset_admission(source: []const u8, signature: []const u8, lease: []const u8, fault: []const u8) !void {
    const body = try entry_body(source, signature);
    const mask = std.mem.indexOf(u8, body, "defer cs.leave();") orelse return error.MissingMask;
    const admission = std.mem.indexOf(u8, body, lease) orelse return error.MissingResetAdmission;
    const publish = std.mem.indexOf(u8, body, fault) orelse return error.MissingFault;
    try std.testing.expect(mask < admission and admission < publish);
    try std.testing.expect(std.mem.indexOf(u8, body[admission..publish], "cs.leave()") == null);
}

test "S31 TIMG reset refusal preserves phase" {
    try expect_reset_admission(@embedFile("hal/timer/esp32_s31.zig"), "pub fn recover(", "try self.leases[index].check_reset();", "machine.phase = .fault;");
}

test "S31 RMT reset refusal preserves group" {
    try expect_reset_admission(@embedFile("hal/rmt/esp32_s31.zig"), "pub fn recover(", "try self.lease.check_reset();", "self.faulted = true;");
}

// These helpers reach polling through SYSTIMER snapshots, TIMG latches,
// or foreground service. Check callers as well as loop sites.
test "S31 masked scopes never call polling helpers" {
    inline for (.{ "rmt", "timer" }) |driver| {
        const source = @embedFile("hal/" ++ driver ++ "/esp32_s31.zig");
        var scopes: [64]bool = @splat(false);
        var depth: usize = 0;
        var lines = std.mem.splitScalar(u8, source, '\n');
        while (lines.next()) |line| {
            const code = line[0 .. std.mem.indexOf(u8, line, "//") orelse line.len];
            if (std.mem.indexOf(u8, code, "defer cs.leave();") != null) scopes[depth] = true;
            var masked = false;
            for (scopes[0 .. depth + 1]) |active| masked = masked or active;
            if (masked) {
                inline for (.{ "tick(", ".try_read(", "latch(", "finish_update(", "Budget.init(" }) |helper|
                    try std.testing.expect(std.mem.indexOf(u8, code, helper) == null);
                if (comptime std.mem.eql(u8, driver, "timer")) {
                    inline for (.{ ".service(", ".status_inner(", ".poll_inner(", ".cancel_inner(", ".stop_inner(" }) |helper|
                        try std.testing.expect(std.mem.indexOf(u8, code, helper) == null);
                }
            }
            for (code) |byte| {
                if (byte == '{') {
                    depth += 1;
                    scopes[depth] = false;
                } else if (byte == '}') {
                    scopes[depth] = false;
                    depth -= 1;
                }
            }
        }
    }
}

test "S31 TIMG latch and deadline exclude ISR lifecycle replacement" {
    const source = @embedFile("hal/timer/esp32_s31.zig");
    inline for (.{ "claim", "configure", "set_alarm", "start", "read", "status", "poll", "cancel", "stop", "recover", "deinit" }) |name| {
        const signature = "pub fn ";
        const body = try entry_body(source, signature ++ name ++ "(self: *Self");
        const rest = std.mem.trimStart(u8, std.mem.trimStart(u8, body, " \n")["guard.require_primary();".len..], " \n");
        try std.testing.expect(std.mem.startsWith(u8, rest, "if (irq.current_level() != 0) return error.Busy;"));
    }
}

test "S31 RMT stop deadline exclude ISR lifecycle replacement" {
    const source = @embedFile("hal/rmt/esp32_s31.zig");
    inline for (.{ "claim", "configure", "start_tx", "start_rx", "status", "poll", "cancel", "stop", "recover", "deinit" }) |name| {
        const signature = comptime if (std.mem.startsWith(u8, name, "start_")) "fn " else "pub fn ";
        const body = try entry_body(source, signature ++ name ++ "(self: *Self");
        const rest = std.mem.trimStart(u8, std.mem.trimStart(u8, body, " \n")["guard.require_primary();".len..], " \n");
        try std.testing.expect(std.mem.startsWith(u8, rest, "if (irq.current_level() != 0) return error.Busy;"));
    }
}

test "S31 timer stop rejects late ready in 1 paths" {
    const source = @embedFile("hal/timer/esp32_s31.zig");
    try std.testing.expectEqual(@as(usize, 1), std.mem.count(u8, source, "if (budget.expired(stop_now)) return error.Failed;"));
}

test "S31 RMT service checks hardware idle before publishing" {
    const body = try entry_body(@embedFile("hal/rmt/esp32_s31.zig"), "fn service(");
    const idle_check = "if (!self.channel_idle()) return;";
    const last_record = std.mem.lastIndexOf(u8, body, "self.record_locked();") orelse return error.MissingEffect;
    const idle_pos = std.mem.indexOf(u8, body, idle_check) orelse return error.MissingCheck;
    try std.testing.expect(idle_pos < last_record);
    try expect_before(body, idle_check, "self.writer_offset()");
    try expect_before(body, idle_check, "self.modify_conf1(.{ .MEM_OWNER_CH = 0 });");
    try expect_before(body, idle_check, "self.machine.reconcile(.{ .idle = count });");
}

test "S31 rmt stop rejects late ready in 1 paths" {
    const source = @embedFile("hal/rmt/esp32_s31.zig");
    try std.testing.expectEqual(@as(usize, 1), std.mem.count(u8, source, "if (budget.expired(stop_now)) return error.Failed;"));
}

test "S31 TIMG latch checks deadline before accepting snapshot" {
    const body = try entry_body(@embedFile("hal/timer/s31.zig"), "pub fn latch(");
    const expiry = std.mem.indexOf(u8, body, "port.expired()") orelse return error.TestUnexpectedResult;
    const accept = std.mem.indexOf(u8, body, "if (!pending) break;") orelse return error.TestUnexpectedResult;
    try std.testing.expect(expiry < accept);
}

test "S31 TIMG cancel suppresses periodic rearm" {
    const source = @embedFile("hal/timer/esp32_s31.zig");
    const body = try entry_body(source, "pub fn cancel(");
    const inhibit = std.mem.indexOf(u8, body, "self.inhibit_rearm = true;").?;
    const record = std.mem.indexOf(u8, body, "self.record_locked(timer);").?;
    try std.testing.expect(inhibit < record);
    try std.testing.expect(std.mem.indexOf(u8, source, "machine.mode == .periodic and !self.inhibit_rearm") != null);
}

test "S31 TIMG type documents cross-task serialization" {
    const source = @embedFile("hal/timer/esp32_s31.zig");
    const declaration = std.mem.indexOf(u8, source, "pub fn Group(").?;
    try std.testing.expect(std.mem.endsWith(u8, source[0..declaration], "/// across tasks, including calls on different handles for this group.\n"));
}

test "S31 RMT types document cross-task serialization" {
    const source = @embedFile("hal/rmt/esp32_s31.zig");
    const group = std.mem.indexOf(u8, source, "pub const Group = struct").?;
    const tx = std.mem.indexOf(u8, source, "pub const Tx =").?;
    const rx = std.mem.indexOf(u8, source, "pub const Rx =").?;
    for ([_]usize{ group, tx, rx }) |declaration| {
        const doc = source[0..declaration];
        try std.testing.expect(std.mem.endsWith(u8, doc, "/// The caller must serialize calls across tasks on handles sharing the group.\n"));
    }
}

test "S31 TIMG stop samples SYSTIMER before cancellation" {
    try expect_stop_initial_clock(@embedFile("hal/timer/esp32_s31.zig"));
}

test "S31 RMT stop samples SYSTIMER before cancellation" {
    try expect_stop_initial_clock(@embedFile("hal/rmt/esp32_s31.zig"));
}

fn expect_stop_initial_clock(source: []const u8) !void {
    const body = try entry_body(source, "pub fn stop(");
    const cancel = std.mem.indexOf(u8, body, "try self.cancel(").?;
    try std.testing.expect(std.mem.indexOf(u8, body[0..cancel], "Budget.init(try tick(),") != null);
}

test "S31 TIMG stop propagates clock failures during drain" {
    try expect_stop_drain_clock(@embedFile("hal/timer/esp32_s31.zig"));
}

test "S31 RMT stop propagates clock failures during drain" {
    try expect_stop_drain_clock(@embedFile("hal/rmt/esp32_s31.zig"));
}

fn expect_stop_drain_clock(source: []const u8) !void {
    const body = try entry_body(source, "pub fn stop(");
    const cancel = std.mem.indexOf(u8, body, "try self.cancel(").?;
    const drain = body[cancel..];
    const samples = std.mem.count(u8, drain, "try tick()");
    try std.testing.expect(samples != 0);
    try std.testing.expectEqual(samples, std.mem.count(u8, drain, "tick()"));
}

test "S31 TIMG latch propagates a failed SYSTIMER sample" {
    const adapter = try entry_body(@embedFile("hal/timer/esp32_s31.zig"), "pub fn expired(port: *LatchPort) error{SystimerUnavailable}!bool");
    try std.testing.expect(std.mem.indexOf(u8, adapter, "const now = try tick();") != null);
    const latch = try entry_body(@embedFile("hal/timer/s31.zig"), "pub fn latch(");
    try std.testing.expect(std.mem.indexOf(u8, latch, "try port.expired()") != null);
}

test "S31 RMT claim clears diagnostics before publishing ownership" {
    const body = try entry_body(@embedFile("hal/rmt/esp32_s31.zig"), "pub fn claim(");
    const publish = std.mem.indexOf(u8, body, "owners[channel] = self;").?;
    try std.testing.expect(std.mem.indexOf(u8, body[0..publish], "self.diagnostic = .{};") != null);
}

test "S31 RMT release clears channel storage" {
    const body = try entry_body(@embedFile("hal/rmt/esp32_s31.zig"), "pub fn deinit(self: *Self)");
    try std.testing.expect(std.mem.indexOf(u8, body, "self.* = .{};") != null);
}

test "S31 RMT release clears group storage" {
    const body = try entry_body(@embedFile("hal/rmt/esp32_s31.zig"), "pub fn deinit(self: *Group)");
    try std.testing.expect(std.mem.indexOf(u8, body, "self.* = .{};") != null);
}

test "S31 TIMG release clears per-timer storage" {
    const body = try entry_body(@embedFile("hal/timer/esp32_s31.zig"), "pub fn deinit(");
    inline for (.{ "interrupts", "previous_priority", "previous_clock", "config", "alarm", "final_polls", "isr_count" }) |field| {
        try std.testing.expect(std.mem.indexOf(u8, body, "self." ++ field ++ "[index] = ") != null);
    }
}

fn expect_before(body: []const u8, check: []const u8, effect: []const u8) !void {
    const check_pos = std.mem.indexOf(u8, body, check) orelse return error.MissingCheck;
    const effect_pos = std.mem.indexOf(u8, body, effect) orelse return error.MissingEffect;
    try std.testing.expect(check_pos < effect_pos);
}

test "S31 route check refuses a source that is already mapped" {
    const helper = @embedFile("hal/interrupt_route_s31.zig");
    try std.testing.expect(std.mem.indexOf(u8, helper, "irq.get_mapped_interrupt(source) != null) return error.Busy;") != null);
}

test "S31 TIMG checks its source before claiming a timer" {
    const body = try entry_body(@embedFile("hal/timer/esp32_s31.zig"), "pub fn claim(");
    try expect_before(body, "if (interrupt) |line| try route.check_available(source(timer), line);", "try self.machines[index].claim();");
}

test "S31 RMT checks its source before claiming the group" {
    const body = try entry_body(@embedFile("hal/rmt/esp32_s31.zig"), "pub fn init(");
    try expect_before(body, "if (interrupt) |line| try route.check_available(.rmt, line);", "try self.lease.claim(");
}

test "S31 GDMA checks its directional source before claiming a channel" {
    const source = @embedFile("hal/gdma/esp32_s31.zig");
    const claim = try entry_body(source, "pub fn claim(self: *Self, interrupt:");
    try expect_before(claim, "try self.check_claim(interrupt);", "try self.claim_checked(interrupt);");
    const check = try entry_body(source, "fn check_claim(");
    try std.testing.expect(std.mem.indexOf(u8, check, "try route.check_available(source(), line);") != null);
}

test "S31 GDMA copy checks both routes before claiming either channel" {
    const body = try entry_body(@embedFile("hal/gdma/esp32_s31.zig"), "pub fn claim(self: *Self, tx_interrupt:");
    try expect_before(body, "try self.tx.check_claim(tx_interrupt);", "state.memory_selectors.claim(");
    try expect_before(body, "try self.rx.check_claim(rx_interrupt);", "state.memory_selectors.claim(");
    try expect_before(body, "if (tx_interrupt != null and tx_interrupt == rx_interrupt) return error.Busy;", "state.memory_selectors.claim(");
}
