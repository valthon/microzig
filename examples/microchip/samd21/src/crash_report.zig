//! Finds out where a self-test hangs or panics. The watchdog resets the hung image, and the next
//! start stores the step that it hung in.
const std = @import("std");
const microzig = @import("microzig");
const options = @import("self_test_options");
const hal = microzig.hal;
const p = microzig.chip.peripherals;

/// In RAM that the linker leaves out. A watchdog reset keeps it, and the UF2 bootloader does not
/// use it on its way to the image.
const trace: *volatile Trace = @ptrFromInt(options.trace_address);

const text_length = 36;

/// The nominal 1 kHz gives each step about 16 s. The lock keeps the watchdog alive through the GCLK reset in
/// `hal.init`, and until the next power-up. Generator 2 stays at 32 kHz for the SERCOM time-outs.
const watchdog: hal.watchdog.Config = .{
    .clock = .{ .generator = .GCLK5, .divider = 32, .lock = true },
    .period = .@"16384",
};

const Trace = extern struct {
    magic: u32,
    test_magic: u32,
    step: u32,
    panic_address: u32,
    text: [text_length]u8,

    /// The next watchdog reset is a hang.
    const valid = 0x4543_4152; // "RACE"
    /// The run has ended itself, with any reset.
    const ended = 0x4543_4153;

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
    hal.watchdog.start(watchdog) catch {
        set_text("the watchdog does not run");
        store(region, reset_cause);
        return true;
    };
    trace.magic = Trace.valid;
    return false;
}

/// Whether the previous run hung or panicked. Until `start`.
pub fn crashed() bool {
    return switch (trace.magic) {
        Trace.valid => hal.reset.cause() == .watchdog,
        Trace.ended => true,
        else => false,
    };
}

/// The next reset is part of the test. Until `restart`, only a panic or an abort by the host counts as one.
pub fn expect_reset() void {
    trace.magic = 0;
}

/// Takes the watchdog back after a step that had one of its own.
pub fn restart() void {
    hal.watchdog.start(watchdog) catch @panic("the watchdog does not run");
    trace.magic = Trace.valid;
}

pub fn enter(step: u32) void {
    trace.step = step;
    hal.watchdog.feed();
}

pub fn stop() void {
    // If this fails, the reset into the bootloader that follows ends the watchdog.
    hal.watchdog.stop() catch {};
    trace.magic = 0;
}

pub fn panic(message: []const u8, return_address: ?usize) noreturn {
    microzig.cpu.interrupt.disable_interrupts();
    trace.panic_address = @intCast(return_address orelse @returnAddress());
    set_text(message);
    trace.magic = Trace.ended;
    hal.watchdog.reset();
}

/// For `microzig_options.interrupts.HardFault`. Ends the test as a panic does, with the address of the instruction that
/// failed.
pub const hard_fault: microzig.interrupt.Handler = .{ .naked = enter_hard_fault };

/// The CPU has put the registers of the interrupted code on the stack, its program counter as the seventh.
fn enter_hard_fault() callconv(.naked) void {
    asm volatile (
        \\mrs r0, msp
        \\ldr r0, [r0, #24]
        \\bl %[handler]
        :
        : [handler] "s" (&on_hard_fault),
    );
}

fn on_hard_fault(address: u32) callconv(.c) noreturn {
    // The `panic` of the image can fail in the same way, which locks the CPU up until the watchdog resets it.
    set_text(hard_fault_text);
    trace.panic_address = address;
    @import("root").panic.call(hard_fault_text, address);
}

const hard_fault_text = "hard fault";

/// Ends the test as a hang would, with `reason` as the text. `leave` runs before the reset.
pub fn abort(reason: []const u8, leave: *const fn () void) noreturn {
    set_text(reason);
    // The reset has another cause if the watchdog is off.
    trace.magic = Trace.ended;
    leave();
    hal.watchdog.reset();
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
