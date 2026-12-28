//! Finds out where a self-test hangs or panics. The watchdog resets the hung image, and the next
//! start stores the step that it hung in. Citations are to DS40001882L.
const std = @import("std");
const microzig = @import("microzig");
const options = @import("self_test_options");
const hal = microzig.hal;
const p = microzig.chip.peripherals;
const wdt = p.WDT;

/// In RAM that the linker leaves out. A watchdog reset keeps it, and the UF2 bootloader does not
/// use it on its way to the image.
const trace: *volatile Trace = @ptrFromInt(options.trace_address);

const text_length = 36;

const Trace = extern struct {
    magic: u32,
    test_magic: u32,
    step: u32,
    panic_address: u32,
    text: [text_length]u8,

    const valid = 0x4543_4152; // "RACE"

    comptime {
        std.debug.assert(@sizeOf(Trace) <= options.trace_size);
    }
};

/// Replaces the first page of the test's own record.
const Record = extern struct {
    magic: u32 = 0x3132_4748, // "HG21"
    version: u32 = 2,
    test_magic: u32,
    step: u32,
    reset_cause: u32,
    panic_address: u32,
    text: [text_length]u8,
    checksum: u32 = 0,

    comptime {
        std.debug.assert(@sizeOf(Record) == hal.flash.page_size);
    }
};

/// Call before `hal.init`. Returns whether the previous run hung or panicked, or the watchdog does not
/// run, with a record stored.
/// `test_magic` starts the test's own record. A test that has not entered a step is in step 0.
pub fn start(region: hal.flash.Region, test_magic: u32) bool {
    const reset_cause = p.PM.RCAUSE.raw;
    const after_crash = crashed();
    trace.magic = 0;
    if (after_crash) {
        store(region, reset_cause);
        return true;
    }
    trace.test_magic = test_magic;
    trace.step = 0;
    trace.panic_address = 0;
    set_text("");
    start_watchdog() catch {
        set_text("the watchdog does not run");
        store(region, reset_cause);
        return true;
    };
    trace.magic = Trace.valid;
    return false;
}

/// Whether the previous run hung or panicked. Until `start`.
pub fn crashed() bool {
    return p.PM.RCAUSE.read().WDT != 0 and trace.magic == Trace.valid;
}

fn start_watchdog() hal.clocks.Error!void {
    // DS 18.6.2.1 and 18.6.2.2. The period can be written only while the watchdog is off, and the user
    // row can start it.
    if (wdt.CTRL.read().ENABLE != 0) try enable(false);
    try connect_clock();
    wdt.CONFIG.write(.{ .PER = .@"16K", .WINDOW = .@"8" });
    try enable(true);
}

/// Without a clock the write never synchronizes.
fn enable(on: bool) error{Timeout}!void {
    if (!sync()) return error.Timeout;
    wdt.CTRL.write(.{ .ENABLE = @intFromBool(on), .WEN = 0, .ALWAYSON = 0 });
    if (!sync() or wdt.CTRL.read().ENABLE != @intFromBool(on)) return error.Timeout;
}

/// 1 kHz gives each step about 16 s. A reset leaves the watchdog's channel on generator 2. The data sheet
/// disagrees with itself on whether that clock is on: DS 8.3.1 and 14.8 say so, Tables 15-3 and 15-4 do
/// not. CLKEN can read 0 then, which does not settle it: it also reads 0 while nothing uses the clock.
/// Generator 2 stays at 32 kHz for the SERCOM time-outs.
fn connect_clock() hal.clocks.Error!void {
    try hal.clocks.configure_generator(.GCLK5, .OSCULP32K, 32);
    hal.clocks.connect(.WDT, .GCLK5) catch |err| {
        if (err != error.ChannelInUse) return err;
        try hal.clocks.disconnect(.WDT);
        try hal.clocks.connect(.WDT, .GCLK5);
    };
    // DS 15.6.3.4 and 15.8.1. The lock keeps both through the GCLK reset in `hal.init`, and until the
    // next power-up. After any other reset the calls above change nothing and succeed.
    p.GCLK.CLKCTRL.write(.{ .ID = .WDT, .GEN = .GCLK5, .CLKEN = 1, .WRTLOCK = 1 });
}

pub fn enter(step: u32) void {
    trace.step = step;
    // DS 18.6.5. A write while the last one synchronizes would hold the bus.
    if (sync()) wdt.CLEAR.write_raw(0xa5);
}

pub fn stop() void {
    enable(false) catch {};
    trace.magic = 0;
}

pub fn panic(message: []const u8, return_address: ?usize) noreturn {
    microzig.cpu.interrupt.disable_interrupts();
    trace.panic_address = @intCast(return_address orelse @returnAddress());
    set_text(message);
    reset();
}

/// Ends the test as a hang would, with `reason` as the text. `leave` runs before the reset.
pub fn abort(reason: []const u8, leave: *const fn () void) noreturn {
    set_text(reason);
    leave();
    reset();
}

fn reset() noreturn {
    microzig.cpu.dsb();
    // DS 18.6.2.4. Any value but the key resets at once.
    wdt.CLEAR.write_raw(0);
    while (true) {}
}

/// Puts `note` in front of the text that `start` stores if the previous run `crashed`. For what a test does about that
/// run before it calls `start`.
pub fn annotate(note: []const u8) void {
    var i: usize = text_length;
    while (i > 0) {
        i -= 1;
        trace.text[i] = if (i < note.len) note[i] else trace.text[i - note.len];
    }
}

fn set_text(text: []const u8) void {
    for (&trace.text, 0..) |*byte, i| byte.* = if (i < text.len) text[i] else 0;
}

fn sync() bool {
    for (0..1_000_000) |_| {
        if (wdt.STATUS.read().SYNCBUSY == 0) return true;
    }
    return false;
}

fn store(region: hal.flash.Region, reset_cause: u32) void {
    var record: Record = .{
        .test_magic = trace.test_magic,
        .step = trace.step,
        .reset_cause = reset_cause,
        .panic_address = trace.panic_address,
        .text = undefined,
    };
    for (&record.text, &trace.text) |*byte, *from| byte.* = from.*;
    const bytes: *const [@sizeOf(Record)]u8 = @ptrCast(&record);
    record.checksum = std.hash.Crc32.hash(bytes[0 .. bytes.len - 4]);
    // The driver writes pages by hand. Startup sets this too, but it may be what hung.
    p.NVMCTRL.CTRLB.modify(.{ .MANW = 1 });
    region.erase_row(region.start) catch return;
    region.program_page(region.start, bytes) catch return;
}
