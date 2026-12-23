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
            std.mem.startsWith(u8, signature, "pub fn I2sPair(") or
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

test "S31 I2C cancel reconciles inside the transition mask" {
    const source = @embedFile("hal/i2c/esp32_s31.zig");
    const start = std.mem.indexOf(u8, source, "pub fn cancel(self: *Bus)").?;
    const end = std.mem.indexOfPos(u8, source, start, "pub fn stop(").?;
    const body = source[start..end];
    const masked = std.mem.indexOf(u8, body, "defer cs.leave();").?;
    const snapshot = std.mem.indexOf(u8, body, "self.record_locked(launch);").?;
    const cancel = std.mem.indexOf(u8, body, "try self.machine.cancel();").?;
    try std.testing.expect(masked < snapshot and snapshot < cancel);
}

test "S31 I2C hardware entries guard before handle or registry access" {
    const source = @embedFile("hal/i2c/esp32_s31.zig");
    var offset: usize = 0;
    var entries: usize = 0;
    while (std.mem.indexOfPos(u8, source, offset, "pub fn ")) |start| {
        const signature_end = std.mem.indexOfPos(u8, source, start, "{").? + 1;
        offset = signature_end;
        const body = std.mem.trimStart(u8, source[signature_end..], " \r\n");
        try std.testing.expect(std.mem.startsWith(u8, body, "guard.require_primary();"));
        entries += 1;
    }
    // Bus: claim, configure, connect_pins, transaction, diagnostics, status,
    // poll, cancel, stop, recover, deinit, handle; I2C: six blocking aliases.
    try std.testing.expect(entries >= 18);
    // The private blocking core is reached only from the guarded aliases.
    try std.testing.expect(std.mem.indexOf(u8, source, "pub fn blocking(") == null);
}

test "S31 PCNT entries guard before any hardware or ownership access" {
    const source = @embedFile("hal/pcnt/esp32_s31.zig");
    for ([_][]const u8{
        "pub fn init(",  "pub fn configure(", "pub fn start(",      "pub fn stop(",
        "pub fn clear(", "pub fn count(",     "pub fn take_event(", "pub fn deinit(",
    }) |signature| {
        const function = source[std.mem.indexOf(u8, source, signature).?..];
        const body = std.mem.trimStart(u8, function[std.mem.indexOfScalar(u8, function, '{').? + 1 ..], " \n");
        try std.testing.expect(std.mem.startsWith(u8, body, "guard.require_primary();"));
    }
    try expect_reset_admission(source, "pub fn deinit(", "try self.lease.check_reset();", "self.faulted = true;");
}

test "S31 ADC entries reject masked dispatch before touching ownership" {
    const source = @embedFile("hal/adc/esp32_s31.zig");
    for ([_][]const u8{ "pub fn init(", "pub fn read(", "pub fn deinit(" }) |signature| {
        const entry = source[std.mem.indexOf(u8, source, signature).?..];
        const start = std.mem.indexOfScalar(u8, entry, '{').? + 1;
        try std.testing.expect(std.mem.startsWith(u8, entry[start..],
            \\
            \\        guard.require_primary();
            \\        if (microzig.cpu.interrupt.dispatch_masked()) return error.Busy;
        ));
    }
}

test "S31 MCPWM entries guard before hardware or ownership access" {
    const source = @embedFile("hal/mcpwm/esp32_s31.zig");
    for ([_][]const u8{
        "pub fn init(",        "pub fn configure(",         "pub fn start(",
        "pub fn set_duty(",    "pub fn stop(",              "pub fn faulted(",
        "pub fn clear_fault(", "pub fn configure_capture(", "pub fn read_capture(",
        "pub fn deinit(",
    }) |signature| {
        const function = source[std.mem.indexOf(u8, source, signature).?..];
        const body = std.mem.trimStart(u8, function[std.mem.indexOfScalar(u8, function, '{').? + 1 ..], " \n");
        try std.testing.expect(std.mem.startsWith(u8, body, "guard.require_primary();"));
    }
    try expect_reset_admission(source, "pub fn deinit(", "try self.lease.check_reset();", "self.state.reset_failed = true;");
}

test "S31 SPI cancel reconciles inside the transition mask" {
    const source = @embedFile("hal/spi/esp32_s31.zig");
    const start = std.mem.indexOf(u8, source, "pub fn cancel(self: *Bus)").?;
    const end = std.mem.indexOfPos(u8, source, start, "pub fn stop(").?;
    const body = source[start..end];
    const masked = std.mem.indexOf(u8, body, "defer cs.leave();").?;
    const snapshot = std.mem.indexOf(u8, body, "self.record_locked();").?;
    const cancel = std.mem.indexOf(u8, body, "try self.machine.cancel();").?;
    try std.testing.expect(masked < snapshot and snapshot < cancel);
}

test "S31 SPI hardware entries guard before handle or registry access" {
    const source = @embedFile("hal/spi/esp32_s31.zig");
    var offset = std.mem.indexOf(u8, source, "pub const Bus = struct").?;
    var entries: usize = 0;
    while (std.mem.indexOfPos(u8, source, offset, "pub fn ")) |start| {
        const signature_end = std.mem.indexOfPos(u8, source, start, "{").? + 1;
        offset = signature_end;
        const body = std.mem.trimStart(u8, source[signature_end..], " \r\n");
        try std.testing.expect(std.mem.startsWith(u8, body, "guard.require_primary();"));
        entries += 1;
    }
    // Bus: claim, configure, connect_pins, transfer, diagnostics, status,
    // poll, cancel, stop, recover, deinit, handle; SPI: six blocking aliases.
    try std.testing.expect(entries >= 18);
    // The private blocking core is reached only from the guarded aliases.
    try std.testing.expect(std.mem.indexOf(u8, source, "pub fn blocking(") == null);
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

test "blocking deadlines precede hardware submission" {
    const i2c = @embedFile("hal/i2c/esp32_s31.zig");
    const spi = @embedFile("hal/spi/esp32_s31.zig");
    const cases = .{
        .{ i2c, "    fn blocking(", "self.submit(" },
        .{ i2c, "    pub fn recover(", "self.reset_fsm()" },
        .{ spi, "    fn blocking(", "self.transfer_inner(" },
        .{ spi, "fn update(", "r.SPI_CMD.modify(" },
    };
    inline for (cases) |case| {
        const start = std.mem.indexOf(u8, case[0], case[1]).?;
        const source = case[0][start..];
        try std.testing.expect(std.mem.indexOf(u8, source, "Budget.init(").? < std.mem.indexOf(u8, source, case[2]).?);
    }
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

test "S31 foreground context refusal precedes all storage access" {
    const cases = .{
        .{ @embedFile("hal/spi/esp32_s31.zig"), .{ "claim", "configure", "connect_pins", "claim_dma", "transfer", "transfer_dma", "status", "poll", "cancel", "stop", "recover" } },
        .{ @embedFile("hal/i2c/esp32_s31.zig"), .{ "claim", "configure", "connect_pins", "transaction", "stop", "recover" } },
    };
    inline for (cases) |case| inline for (case[1]) |name| {
        var offset: usize = 0;
        const signature = "pub fn " ++ name ++ "(";
        while (std.mem.indexOfPos(u8, case[0], offset, signature)) |start| {
            const body = try entry_body(case[0][start..], signature);
            try std.testing.expect(std.mem.startsWith(u8, std.mem.trimStart(u8, body, " \n"), "guard.require_primary();\n"));
            const rest = std.mem.trimStart(u8, std.mem.trimStart(u8, body, " \n")["guard.require_primary();".len..], " \n");
            try std.testing.expect(std.mem.startsWith(u8, rest, "if (irq.current_level() != 0) return error.Busy;"));
            offset = start + signature.len;
        }
    };
}

test "S31 portable aliases reject ISR before even empty requests" {
    inline for (.{ .{ "spi", "IoError" }, .{ "i2c", "UnknownAbort" } }) |case| {
        const source = @embedFile("hal/" ++ case[0] ++ "/esp32_s31.zig");
        var offset: usize = 0;
        var entries: usize = 0;
        while (std.mem.indexOfPos(u8, source, offset, "pub fn ")) |start| {
            const signature_end = std.mem.indexOfPos(u8, source, start, "{").?;
            offset = signature_end;
            if (std.mem.indexOf(u8, source[start..signature_end], "_blocking(") == null) continue;
            const body = std.mem.trimStart(u8, source[signature_end + 1 ..], " \n");
            try std.testing.expect(std.mem.startsWith(u8, body, "guard.require_primary();"));
            const rest = std.mem.trimStart(u8, body["guard.require_primary();".len..], " \n");
            try std.testing.expect(std.mem.startsWith(u8, rest, "if (irq.current_level() != 0) return error." ++ case[1] ++ ";"));
            entries += 1;
        }
        try std.testing.expectEqual(6, entries);
    }
}

test "S31 recovery hardware waits release the admission mask" {
    const source = @embedFile("hal/i2c/esp32_s31.zig");
    const body = try entry_body(source, "pub fn recover(");
    const wait = std.mem.indexOf(u8, body, "while (r.SCL_SP_CONF").?;
    const reserve = std.mem.indexOf(u8, body, "self.recovering = true;") orelse return error.MissingReservation;
    const release = std.mem.indexOfPos(u8, body, reserve, "\n        }") orelse return error.MissingRelease;
    try std.testing.expect(reserve < release and release < wait);
    const owned = try entry_body(source, "fn owned(");
    const deinit = try entry_body(source, "pub fn deinit(");
    inline for (.{ owned, deinit }) |entry| {
        try std.testing.expect(std.mem.indexOf(u8, entry, "if (self.recovering) return error.Busy;") != null);
    }
    // IRQ-callable observation/cancellation must pass the same reservation.
    inline for (.{ "pub fn diagnostics(", "fn service(", "fn cancel_locked(" }) |signature| {
        const entry = try entry_body(source, signature);
        try std.testing.expect(std.mem.indexOf(u8, entry, "try self.owned();") != null);
    }
}

test "S31 recovery faults before changing hardware" {
    inline for (.{
        .{ @embedFile("hal/i2c/esp32_s31.zig"), "pub fn recover(", "self.machine.phase = .fault;" },
        .{ @embedFile("hal/spi/esp32_s31.zig"), "fn recover_inner(", "self.machine.hardware_fault();" },
    }) |case| {
        const body = try entry_body(case[0], case[1]);
        const fault = std.mem.indexOf(u8, body, case[2]) orelse return error.MissingFault;
        const reset = std.mem.indexOf(u8, body, "self.lease.reset()").?;
        const proof = std.mem.indexOf(u8, body, if (comptime std.mem.eql(u8, case[1], "fn recover_inner(")) "next.recover(true)" else "self.machine.recover(true)").?;
        const admission = std.mem.indexOf(u8, body, "try self.lease.check_reset();") orelse return error.MissingResetAdmission;
        try std.testing.expect(admission < fault and fault < reset and reset < proof);
    }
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

test "S31 I2C reset refusal preserves phase" {
    try expect_reset_admission(@embedFile("hal/i2c/esp32_s31.zig"), "pub fn recover(", "try self.lease.check_reset();", "self.machine.phase = .fault;");
}

test "S31 SPI reset refusal preserves phase" {
    try expect_reset_admission(@embedFile("hal/spi/esp32_s31.zig"), "fn recover_inner(", "try self.lease.check_reset();", "self.machine.hardware_fault();");
}

test "S31 TIMG reset refusal preserves phase" {
    try expect_reset_admission(@embedFile("hal/timer/esp32_s31.zig"), "pub fn recover(", "try self.leases[index].check_reset();", "machine.phase = .fault;");
}

test "S31 RMT reset refusal preserves group" {
    try expect_reset_admission(@embedFile("hal/rmt/esp32_s31.zig"), "pub fn recover(", "try self.lease.check_reset();", "self.faulted = true;");
}

// These helpers reach polling through SYSTIMER snapshots, TIMG latches,
// SPI UPDATE, or foreground service. Check callers as well as loop sites.
test "S31 masked scopes never call polling helpers" {
    inline for (.{ "i2c", "spi", "rmt", "timer", "pcnt", "mcpwm", "adc" }) |driver| {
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
                inline for (.{ "tick(", ".try_read(", "latch(", "finish_update(", "Budget.init(", "deadline_expired(", "wait_for_filter(" }) |helper|
                    try std.testing.expect(std.mem.indexOf(u8, code, helper) == null);
                if (comptime std.mem.eql(u8, driver, "adc")) {
                    inline for (.{ "trigger(", "wait_done(", ".setup(", "calibrate(", "delay_us(" }) |helper|
                        try std.testing.expect(std.mem.indexOf(u8, code, helper) == null);
                }
                if (comptime std.mem.eql(u8, driver, "spi")) {
                    // shared.update is a register operation, not SPI UPDATE.
                    try std.testing.expect(std.mem.indexOf(u8, code, "update(regs(") == null);
                }
                if (comptime std.mem.eql(u8, driver, "spi") or std.mem.eql(u8, driver, "timer")) {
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

test "S31 I2C stop timeout revalidates ownership and generation" {
    const body = try entry_body(@embedFile("hal/i2c/esp32_s31.zig"), "pub fn stop(");
    const expiry = body[std.mem.indexOf(u8, body, "if (budget.expired(now))").?..];
    const publication = std.mem.indexOf(u8, expiry, "self.machine.failed_stop();").?;
    const validation = expiry[0..publication];
    try std.testing.expect(std.mem.indexOf(u8, validation, "try self.owned();") != null);
    try std.testing.expect(std.mem.indexOf(u8, validation, "self.machine.generation != generation") != null);
    try std.testing.expect(std.mem.indexOf(u8, validation, "self.record_locked(.expired);") != null);
    try std.testing.expect(std.mem.indexOf(u8, validation, "if (self.machine.phase == .ready) return;") == null);
}

test "S31 spi stop rejects late ready in 1 paths" {
    const source = @embedFile("hal/spi/esp32_s31.zig");
    try std.testing.expectEqual(@as(usize, 1), std.mem.count(u8, source, "if (budget.expired(stop_now)) return error.Failed;"));
}

test "S31 i2c stop rejects late ready in 1 paths" {
    const source = @embedFile("hal/i2c/esp32_s31.zig");
    try std.testing.expectEqual(@as(usize, 1), std.mem.count(u8, source, "if (budget.expired(stop_now)) return error.Failed;"));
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

test "S31 spi blocking deadline precedes observed completion" {
    const body = try entry_body(@embedFile("hal/spi/esp32_s31.zig"), "fn blocking(");
    const expiry = std.mem.indexOf(u8, body, "if (budget.expired(now))") orelse return error.TestUnexpectedResult;
    const accept = std.mem.indexOf(u8, body, "if (observed) |value| break value;") orelse return error.TestUnexpectedResult;
    try std.testing.expect(expiry < accept);
    try std.testing.expect(std.mem.indexOf(u8, body[expiry..accept], "return error.Timeout;") != null);
}

test "S31 i2c blocking deadline precedes observed completion" {
    const body = try entry_body(@embedFile("hal/i2c/esp32_s31.zig"), "fn blocking(");
    const expiry = std.mem.indexOf(u8, body, "if (budget.expired(now))") orelse return error.TestUnexpectedResult;
    const accept = std.mem.indexOf(u8, body, "if (observed) |value| break value;") orelse return error.TestUnexpectedResult;
    try std.testing.expect(expiry < accept);
    try std.testing.expect(std.mem.indexOf(u8, body[expiry..accept], "return error.Timeout;") != null);
}

test "S31 SPI cancel discards loaded untriggered chunk" {
    const body = try entry_body(@embedFile("hal/spi/esp32_s31.zig"), "fn cancel_inner(");
    const cancel = std.mem.indexOf(u8, body, "try self.machine.cancel();").?;
    const discard = std.mem.indexOf(u8, body, "if (self.pending_update)") orelse return error.TestUnexpectedResult;
    try std.testing.expect(cancel < discard);
    try std.testing.expect(std.mem.indexOf(u8, body[discard..], "self.pending_update = false;") != null);
    try std.testing.expect(std.mem.indexOf(u8, body[discard..], "self.machine.chunk_open = false;") != null);
}

test "S31 TIMG latch checks deadline before accepting snapshot" {
    const body = try entry_body(@embedFile("hal/timer/s31.zig"), "pub fn latch(");
    const expiry = std.mem.indexOf(u8, body, "port.expired()") orelse return error.TestUnexpectedResult;
    const accept = std.mem.indexOf(u8, body, "if (!pending) break;") orelse return error.TestUnexpectedResult;
    try std.testing.expect(expiry < accept);
}

test "S31 cancellation inhibits continuation before reconciliation" {
    inline for (.{
        .{ @embedFile("hal/spi/esp32_s31.zig"), "fn cancel_inner(" },
        .{ @embedFile("hal/i2c/esp32_s31.zig"), "fn cancel_locked(" },
    }) |entry| {
        const body = try entry_body(entry[0], entry[1]);
        const inhibit = std.mem.indexOf(u8, body, "self.machine.inhibit_load = true;").?;
        const record = std.mem.indexOf(u8, body, "self.record_locked(").?;
        try std.testing.expect(inhibit < record);
    }
}

test "S31 SPI and I2C masked copies retain vector cursors" {
    inline for (.{ @embedFile("hal/spi/esp32_s31.zig"), @embedFile("hal/i2c/esp32_s31.zig") }) |source| {
        try std.testing.expect(std.mem.indexOf(u8, source, ".tx_cursor.copy(") != null);
        try std.testing.expect(std.mem.indexOf(u8, source, ".rx_cursor.copy(") != null);
        try std.testing.expect(std.mem.indexOf(u8, source, ".admitted_total(") != null);
    }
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

test "S31 I2C reserves blocking completion across wait and timeout cleanup" {
    const source = @embedFile("hal/i2c/esp32_s31.zig");
    const submit = try entry_body(source, "fn submit(");
    try expect_order(submit, &.{ "enter_critical_section()", "self.machine.start(", "self.blocking_generation = generation;", "self.load(" });

    const public_poll = try entry_body(source, "pub fn poll(");
    try expect_order(public_poll, &.{"self.poll_generation(null, .untimed)"});
    const poll = try entry_body(source, "fn poll_generation(");
    try expect_order(poll, &.{ "enter_critical_section()", "if (generation != reserved) return error.Busy;", "pending.generation != expected", "self.machine.poll()" });

    const blocking = try entry_body(source, "fn blocking(");
    try expect_order(blocking, &.{ "tx_total, rx_total, &budget)", "defer self.release_blocking();", "self.poll_generation(generation, launch)", "self.stop(", "self.poll_generation(generation, .untimed)", "self.recover()", "self.poll_generation(generation, .untimed)" });
    const release = try entry_body(source, "fn release_blocking(");
    try expect_order(release, &.{ "enter_critical_section()", "self.blocking_generation = null;" });
}

test "S31 I2C blocking read shortcut and SPI empty and duplex checks use checked totals" {
    const i2c = @embedFile("hal/i2c/esp32_s31.zig");
    const spi = @embedFile("hal/spi/esp32_s31.zig");
    try expect_order(try entry_body(i2c, "pub fn readv_blocking("), &.{"self.bus.blocking(address, &.{}, chunks, timeout, true)"});
    try expect_order(try entry_body(i2c, "fn blocking("), &.{ "logic.admitted_total(writes)", "logic.admitted_total(reads)", "if (read_only and rx_total == 0)", "tx_total, rx_total, &budget)" });
    try expect_order(try entry_body(spi, "pub fn transceivev_blocking("), &.{"self.bus.blocking(src, dst, .single_two_wires, true)"});
    try expect_order(try entry_body(spi, "fn blocking("), &.{ "vectors.admitted_total(tx)", "vectors.admitted_total(rx)", "(tx_length catch 1) == 0", "self.admit_transfer()", "if (duplex and tx_total != rx_total)", "self.transfer_inner(tx, rx, tx_total, rx_total)" });
}

test "S31 I2C drains a reconciled RX count before committing completion" {
    const source = @embedFile("hal/i2c/esp32_s31.zig");
    const record = try entry_body(source, "fn record_locked(");
    try expect_order(record, &.{ "next.record(", "bus_status.RXFIFO_CNT", "bytes[0..step.drain]", "r.DATA.read()", "self.rx_cursor.copy(bytes[0..step.drain])", "self.machine = next;" });
    try expect_order(try entry_body(source, "fn blocking("), &.{".execution_incomplete => error.ExecutionIncomplete"});
}

test "S31 portable writev submits display vectors through checked preparation" {
    const i2c = @embedFile("hal/i2c/esp32_s31.zig");
    const spi = @embedFile("hal/spi/esp32_s31.zig");
    try expect_order(try entry_body(i2c, "pub fn writev_blocking("), &.{"self.bus.blocking(address, chunks, &.{}, timeout, false)"});
    try expect_order(try entry_body(i2c, "fn submit("), &.{ "tx_cursor.prepare(writes,", "enter_critical_section()", "self.tx_cursor = tx_cursor;", "self.load(" });
    try expect_order(try entry_body(spi, "pub fn writev_blocking("), &.{"self.bus.blocking(chunks, &.{}, bit_mode, false)"});
    try expect_order(try entry_body(spi, "fn transfer_inner("), &.{ "tx_cursor.prepare(tx,", "enter_critical_section()", "self.tx_cursor = tx_cursor;", "self.load();" });
    try expect_order(try entry_body(i2c, "fn submit("), &.{ "rx_cursor.prepare(reads,", "enter_critical_section()", "self.rx_cursor = rx_cursor;", "self.load(" });
    try expect_order(try entry_body(i2c, "fn record_locked("), &.{ "next.continue_at_end()", "self.tx_cursor.prepare(", "self.rx_cursor.prepare(", "self.load(" });
    try expect_order(try entry_body(spi, "fn record_locked("), &.{ "self.rx_cursor.prepare(", "self.tx_cursor.prepare(", "self.rx_cursor.copy(", "self.machine = next;" });
}

fn expect_order(body: []const u8, parts: []const []const u8) !void {
    var offset: usize = 0;
    for (parts) |part| {
        const index = std.mem.indexOfPos(u8, body, offset, part) orelse return error.UnexpectedSource;
        offset = index + part.len;
    }
}

test "S31 I2C requires hardware evidence before committing segment counts" {
    const source = @embedFile("hal/i2c/s31.zig");
    const body = try entry_body(source, "pub fn record(");
    try expect_order(body, &.{
        "snapshot.fifo_error",
        "snapshot.commands_done",
        "snapshot.complete and (!segment.final or missing_write)",
        "@min(segment.read_len, snapshot.rx_available)",
        "self.plan.commit(segment, step.drain)",
        "if (step.shortfall != 0)",
        "self.outcome = .execution_incomplete;",
    });
}

test "S31 I2C samples before atomic admission and launch" {
    const source = @embedFile("hal/i2c/esp32_s31.zig");
    try expect_order(try entry_body(source, "fn submit("), &.{ "tx_cursor.prepare(writes,", "deadline_expired(limit)", "enter_critical_section()", "self.owned()", "self.record_locked(.untimed)", "self.machine.check_submit(", "self.machine.start(", "self.load(" });
    try expect_order(try entry_body(source, "fn load("), &.{ "CONF_UPGATE", "TRANS_START = 1" });
    try expect_order(try entry_body(source, "fn blocking("), &.{ "deadline_expired(&budget)", "self.poll_generation(generation, launch)" });
    try expect_order(try entry_body(source, "pub fn stop("), &.{ "self.cancel_locked(if (deadline_expired(&budget))", "const launch: Launch = if (deadline_expired(&budget))", "self.record_locked(launch)" });
    try expect_order(try entry_body(source, "pub fn transaction("), &.{ "self.owned()", "self.record_locked(.untimed)", "self.machine.configure()", "logic.admitted_total(writes)" });
}

test "S31 I2C ISR cancellation has no staged-list refusal" {
    const source = @embedFile("hal/i2c/esp32_s31.zig");
    const cancel = try entry_body(source, "fn cancel_locked(");
    try expect_order(cancel, &.{ "enter_critical_section()", "self.machine.inhibit_load = true", "self.record_locked(launch)", "self.machine.cancel()" });
    try std.testing.expect(std.mem.indexOf(u8, cancel, "return error.Busy") == null);
    try std.testing.expect(std.mem.indexOf(u8, source, "pending_start") == null);
}

test "S31 SPI admits before expiry and checks SYSTIMER before USR" {
    const source = @embedFile("hal/spi/esp32_s31.zig");
    try expect_order(try entry_body(source, "pub fn transfer("), &.{ "self.enter()", "self.admit_transfer()", "vectors.admitted_total(tx)" });
    try expect_order(try entry_body(source, "pub fn claim("), &.{ "owners[", "self.machine.phase != .off", "logic.calculate_clock(" });
    try expect_order(try entry_body(source, "fn admit_transfer("), &.{ "self.owned()", "self.record_locked()", "self.machine.configure()" });
    try expect_order(try entry_body(source, "fn transfer_inner("), &.{ "tx_cursor.prepare(tx,", "self.deadline_expired()", "self.owned()", "self.machine.check_submit(", "self.machine.start(" });
    try expect_order(try entry_body(source, "fn finish_update("), &.{ "update(regs(instance))", "self.deadline_expired()", "enter_critical_section()", "if (!self.pending_update) return;", "if (expired)", "SPI_USR = 1" });
}

test "S31 bus stop checks fault before deadline validation" {
    const i2c = @embedFile("hal/i2c/esp32_s31.zig");
    const spi = @embedFile("hal/spi/esp32_s31.zig");
    for ([_][]const u8{ try entry_body(i2c, "pub fn stop("), try entry_body(spi, "fn stop_inner(") }) |body| {
        try expect_order(body, &.{ "try self.owned()", "if (self.machine.phase == .fault) return error.Failed;", "Budget.init(" });
    }
}

test "S31 I2C continuation acknowledges only its snapshot and checks errors at start" {
    const source = @embedFile("hal/i2c/esp32_s31.zig");
    const load = try entry_body(source, "fn load(");
    try std.testing.expect(std.mem.indexOf(u8, load, "INT_CLR") == null);
    try std.testing.expect(std.mem.indexOf(u8, load,
        \\if (kind == .continuation and !self.machine.confirm_continuation(r.INT_RAW.raw)) return;
        \\        r.CTR.modify(.{ .TRANS_START = 1 });
        \\        self.diagnostic.segments +|= 1;
    ) != null);
    try expect_order(try entry_body(source, "fn submit("), &.{
        "INT_CLR.write_raw(logic.events.all)", "self.load(self.machine.segment, .first)",
    });

    const record = try entry_body(source, "fn record_locked(");
    try expect_order(record, &.{
        "const raw = r.INT_RAW.raw & logic.events.master;",
        "next.record(logic.Snapshot.decode(raw,",
        "self.diagnostic.raw |= raw;",
        "r.INT_CLR.write_raw(raw);",
        "self.load(self.machine.segment, .continuation);",
    });
    try std.testing.expectEqual(@as(usize, 2), std.mem.count(u8, record, "INT_CLR.write_raw(raw)"));
    try std.testing.expectEqual(@as(usize, 2), std.mem.count(u8, record, "INT_CLR"));
}

test "S31 I2C public contract requires a single controller" {
    const source = @embedFile("hal/i2c/esp32_s31.zig");
    try std.testing.expect(std.mem.indexOf(u8, source, "/// Use on a single-controller bus.\npub const Bus") != null);
    try std.testing.expect(std.mem.indexOf(u8, source, "/// Use on a single-controller bus.\npub const I2C") != null);
    try std.testing.expect(std.mem.indexOf(u8, source, "`ArbitrationLost` is unexpected") != null);
    try std.testing.expect(std.mem.indexOf(u8, source, ".ARBITRATION_EN = 0") != null);
}

test "S31 I2C commits RX before the launch deadline gate" {
    const record = try entry_body(@embedFile("hal/i2c/esp32_s31.zig"), "fn record_locked(");
    try expect_order(record, &.{
        "self.rx_cursor.copy(bytes[0..step.drain])",
        "self.machine = next;",
        "if (launch == .expired or (launch == .untimed and self.blocking_generation != null)) return;",
    });
}

test "S31 SPI refuses entries before touching active DMA TRANS_DONE" {
    const source = @embedFile("hal/spi/esp32_s31.zig");
    for ([_][]const u8{ "fn configure_inner(", "fn connect_pins_inner(", "fn admit_transfer(" }) |entry| {
        try expect_order(try entry_body(source, entry), &.{ "self.machine.refuse_active_dma()", "self.record_locked()" });
    }
    try expect_order(try entry_body(source, "fn blocking("), &.{ "self.machine.refuse_active_dma()", "(tx_length catch 1) == 0", "self.status()" });
    try expect_order(try entry_body(source, "pub fn claim_dma("), &.{ "self.machine.configure()", "channels.claim(" });
    try expect_order(try entry_body(source, "pub fn transfer_dma("), &.{ "self.machine.configure()", "logic.validate_dma(", "Budget.init(", "next.start_dma(", "update(r)", "self.dma_budget.elapsed(", ".SPI_USR = 1" });
}

test "S31 SPI stop expiry faults active DMA and disables both requests" {
    const source = @embedFile("hal/spi/esp32_s31.zig");
    try expect_order(try entry_body(source, "fn stop_inner("), &.{ "if (dma_active and budget.expired(", "self.status_inner()", "self.machine.expire_stop(" });
    try expect_order(try entry_body(source, "fn disable_dma_requests(self: *Bus)"), &.{"SPI_DMA_RX_ENA = 0, .SPI_DMA_TX_ENA = 0"});
}

test "S31 GDMA abort resets only a channel it still owns and faulted" {
    const abort = try entry_body(@embedFile("hal/gdma/esp32_s31.zig"), "pub fn abort(");
    try expect_order(abort, &.{ "for (0..poll_limit)", "try self.owned()", "self.machine.phase != .fault", "reset_direction()" });
}

test "S31 GDMA disconnects the old peripheral on attach and release" {
    const source = @embedFile("hal/gdma/esp32_s31.zig");
    try expect_order(try entry_body(source, "pub fn attach("), &.{ "state.routes.attach(", "disconnect();" });
    try expect_order(try entry_body(source, "pub fn deinit("), &.{ "disconnect();", "state.routes.release(self)", "state.clock.deinit()" });
}

test "S31 I2S hardware entries guard before accessing claims" {
    const source = @embedFile("hal/i2s/esp32_s31.zig");
    inline for (.{
        "pub fn init(self: *Self) Error!void {",
        "pub fn deinit(self: *Self) Error!void {",
        "pub fn transfer(self: *Self, config: Config, buffers: Transfer, timeout_us: u32) Error!usize {",
    }) |signature| try expect_first(source, signature, "guard.require_primary();");
}
