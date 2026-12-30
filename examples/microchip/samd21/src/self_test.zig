//! What the self-tests share: the watchdog, the result row, the LED and the way back to the bootloader.
//! README.md describes the row and the records.
const std = @import("std");
const microzig = @import("microzig");
const options = @import("self_test_options");
const crash_report = @import("crash_report.zig");
const usb_console = @import("usb_console.zig");
const hal = microzig.hal;
const systick = microzig.cpu.peripherals.systick;

pub const row = options.result_row;
pub const region: hal.flash.Region = .{ .start = row, .end = row + hal.flash.row_size };
/// The last page of the row is free for `startup_self_test`.
const record_pages = 3;

pub const clock: ?hal.clocks.Config = if (options.clock) |source|
    .{ .source = @field(@FieldType(hal.clocks.Config, "source"), source) }
else
    null;

/// The red LED of the Circuit Playground Express.
pub const led: hal.gpio.Pin = .{ .port = .a, .number = 17 };

/// Each test has this as its root `panic`, for a record of the message.
pub const panic = std.debug.FullPanic(crash_report.panic);

/// For `microzig_options.interrupts.HardFault` of each test, for a record of the instruction.
pub const hard_fault = crash_report.hard_fault;

/// For `microzig_options.interrupts.USB` of each test whose console mode is not `.off`.
pub const usb_interrupt = usb_console.interrupt;

pub const Test = struct {
    name: []const u8,
    /// Starts the test's record.
    magic: u32,
    console: usb_console.Mode,
    /// Runs under the watchdog.
    before_hal_init: ?*const fn () void = null,
};

/// Each test calls this from its root `init`, which replaces the HAL's own, to catch a hang there as
/// well. Returns only if the previous run did not hang or panic. The console does not wait for a host.
pub fn init(comptime config: Test) void {
    if (crash_report.start(region, config.magic)) {
        if (returns_to_bootloader) microzig.board.reset_to_bootloader();
        show_crash();
    }
    if (config.before_hal_init) |run| run();
    hal.init();
    if (config.console != .off) usb_console.start(config.name, config.console);
}

/// Keeps USB from the CPU until `end`, for a section that counts cycles or has a deadline. Only in a test with
/// the console mode `.windows`. A command of the host waits for the end, so keep it well under a second.
pub const quiet = usb_console.quiet;

/// `step` is an enum value of the test. Its number goes into the record of a hang; 0 is the startup.
/// Gives the test about 16 s until the next call.
pub fn enter(step: anytype) void {
    if (usb_console.is_used) usb_console.step.store(@tagName(step), .monotonic);
    crash_report.enter(@backingInt(step));
}

/// `check` is an enum of bit numbers in the masks `pass` and `fail` of `record`.
pub fn mark(record: anytype, check: anytype, passed: bool) void {
    const bit = @as(u32, 1) << @backingInt(check);
    if (passed) record.pass |= bit else record.fail |= bit;
}

pub fn all_checks(comptime Check: type) u32 {
    return (1 << @typeInfo(Check).@"enum".field_names.len) - 1;
}

/// The largest value stands for all above it.
pub fn narrow(comptime T: type, value: u64) T {
    return std.math.cast(T, value) orelse std.math.maxInt(T);
}

/// Writes the record to the erased result row and blinks the result forever, or returns to the
/// bootloader if the board has one. The record passes with exactly the `required` checks. `Step` has
/// the steps `record` and `blink`.
pub fn finish(comptime Step: type, record: anytype, required: u32, time_works: bool) noreturn {
    enter(Step.record);
    const bytes: *const [record_pages * hal.flash.page_size]u8 = @ptrCast(record);
    record.checksum = std.hash.Crc32.hash(bytes[0 .. bytes.len - 4]);
    const passed = write(bytes) and record.fail == 0 and record.pass == required;
    if (usb_console.is_used) usb_console.state.store(if (passed) .passed else .failed, .monotonic);
    blink(Step, passed, time_works);
}

/// For `cycles_since`. Takes far less time than `hal.time.get_ticks`.
pub fn cycle_counter() u32 {
    return systick.VAL.read().CURRENT;
}

/// CPU cycles since `cycle_counter` returned `start`, less than a SysTick period of 262 ms ago.
pub fn cycles_since(start: u32) u32 {
    return cycles_between(start, cycle_counter());
}

/// Of a read of `VAL`, whose upper bits are reserved.
pub fn counter_value(raw: u32) u32 {
    return @as(@TypeOf(systick.VAL.read()), @bitCast(raw)).CURRENT;
}

pub fn cycles_between(start: u32, end: u32) u32 {
    // The counter runs down.
    return if (start >= end) start - end else start + cycle_period() - end;
}

pub fn cycle_period() u32 {
    return systick.LOAD.read().RELOAD + 1;
}

fn write(bytes: *const [record_pages * hal.flash.page_size]u8) bool {
    for (0..record_pages) |page| {
        const offset = page * hal.flash.page_size;
        region.program_page(row + offset, bytes[offset..][0..hal.flash.page_size]) catch return false;
    }
    return true;
}

const returns_to_bootloader = microzig.config.has_board and @hasDecl(microzig.board, "reset_to_bootloader");

fn blink(comptime Step: type, passed: bool, time_works: bool) noreturn {
    led.set_function(null);
    led.set_direction(.out);
    var blinks: u32 = 0;
    while (true) : (blinks +|= 1) {
        // Open the drive that holds the record, so the next image needs no button press.
        if (returns_to_bootloader and blinks == 4) {
            usb_console.stop();
            crash_report.stop();
            microzig.board.reset_to_bootloader();
        }
        enter(Step.blink);
        led.put(1);
        blink_delay(passed, time_works);
        led.put(0);
        blink_delay(passed, time_works);
    }
}

/// Blinks fast for good on the reset clock, without the startup that may have hung.
fn show_crash() noreturn {
    led.set_direction(.out);
    while (true) {
        led.toggle();
        for (0..25_000) |_| asm volatile ("nop");
    }
}

fn blink_delay(passed: bool, time_works: bool) void {
    if (time_works) {
        hal.time.sleep_ms(if (passed) 500 else 100);
    } else {
        // Keep signaling failure if the time base cannot advance.
        for (0..hal.clocks.main_hz / 40) |_| asm volatile ("nop");
    }
}
