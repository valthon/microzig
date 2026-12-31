//! The radio fail-stop: reports a fault and finishes in RAM, so it works with
//! the flash cache off and under `std.debug.no_panic`. Every radio image
//! links it (docs/design/esp-radio.md, "Radio fail-stop").
const builtin = @import("builtin");
const heap_record = @import("heap_record.zig");

pub const vote_timeout = "shared radio vote enable lock timed out";
pub const join_timeout = "common release timer worker join timed out";
pub const clock_readback = "common release clock readback mismatch";
pub const timer_setfn = "radio timer_setfn: out of memory";
pub const npl_alloc = "BLE NPL allocation failed";
pub const npl_event_pool = "BLE NPL event pool exhausted";
pub const heap_exhausted = "radio heap allocation failed";

extern fn ets_delay_us(us: u32) callconv(.c) void;

/// A non-null `esp_coex_expected_fatal` makes the radio fail-stop repeat
/// its verdict and step. PASS requires a matching step and the injection
/// site's `esp_coex_fault_reached` flag.
const expected_fatal: ?[]const u8 = if (@hasDecl(@import("root"), "esp_coex_expected_fatal"))
    @import("root").esp_coex_expected_fatal
else
    null;

/// Stops with a named step. The text is a RAM constant, so a fault with the
/// flash cache off can read it.
pub noinline fn stop(comptime step: []const u8) linksection(".ram_text") noreturn {
    @branchHint(.cold);
    const Text = struct {
        const bytes: [step.len]u8 linksection(".dram1.radio_fatal") = step[0..step.len].*;
    };
    panic(&Text.bytes);
}

/// Stops with a step whose storage the caller keeps readable, as a panic
/// handler's message is. After the step it writes the exhaustion line when
/// the radio heap record holds a failure. On the host it calls the test
/// root's `radio_fatal_hook(step, record)` when the root declares one, then
/// `@panic`.
pub noinline fn panic(step: []const u8) linksection(".ram_text") noreturn {
    @branchHint(.cold);
    // A safety check here would call the flash-resident panic handler, which a
    // fault with the flash cache off cannot run; off, Debug images also keep
    // the fail-stop small.
    @setRuntimeSafety(false);
    if (builtin.is_test) {
        const root = @import("root");
        if (@hasDecl(root, "radio_fatal_hook")) root.radio_fatal_hook(step, heap_record.snapshot());
        @panic(step);
    }
    fault.begin(.trap);
    if (comptime expected_fatal != null) {
        const Expected = struct {
            const text = expected_fatal.?;
            const bytes: [text.len]u8 linksection(".dram1.radio_fatal") = text[0..text.len].*;
        };
        const pass = @import("root").esp_coex_fault_reached and matches(step, &Expected.bytes);
        // A fault bench can stop before the capture host reopens the port
        // after reset, so it repeats the verdict once a second instead of
        // halting silently.
        while (true) {
            var console = Console.init();
            console.write_text(if (pass) &verdict.pass else &verdict.fail);
            console.write_text(step);
            heap_record.write_fault_landing(&console);
            console.end();
            write_record(&console);
            ets_delay_us(1_000_000);
        }
    }
    var console = Console.init();
    console.write_text(step);
    console.end();
    write_record(&console);
    fault.finish();
}

/// The exhaustion line, read with interrupts already masked.
inline fn write_record(console: *Console) void {
    @setRuntimeSafety(false);
    const record = heap_record.snapshot_masked();
    if (record.count == 0) return;
    heap_record.write_line(record, console);

    console.end();
}

const fault = @import("microzig").cpu.fault;
const Console = fault.Console;

// Vendor file and function names can live in flash. With the cache off
// the address still identifies the string in the linked ELF.
inline fn readable(name: [*:0]const u8) bool {
    const mz = @import("microzig");
    const address = @intFromPtr(name);
    // IDF v6.1.1 soc/<chip>/include/soc/soc.h SOC_DRAM_LOW/HIGH,
    // soc/esp32c3/register/soc/extmem_reg.h ICACHE_CTRL and ICACHE_CTRL1.
    if (mz.hal.compatibility.chip == .esp32_c3) {
        const ext = mz.chip.peripherals.EXTMEM;
        return (address >= 0x3fc80000 and address < 0x3fce0000) or
            (ext.ICACHE_CTRL.read().ICACHE_ENABLE != 0 and ext.ICACHE_CTRL1.read().ICACHE_SHUT_DBUS == 0);
    }
    const high: usize = if (mz.hal.compatibility.chip == .esp32_h2) 0x40850000 else 0x40880000;
    return (address >= 0x40800000 and address < high) or !@import("../rtos_cache_off.zig").cache_off();
}

const assertion_label linksection(".dram1.radio_fatal") = "radio assertion line 0x".*;

/// The location is a function name for BLE and a file for libc and Wi-Fi.
/// Bound the walk even when the vendor supplied an unterminated string.
pub noinline fn assertion(location: ?[*:0]const u8, line: u32) linksection(".ram_text") noreturn {
    @setRuntimeSafety(false);
    if (builtin.is_test) @panic("radio assertion");
    fault.begin(.trap);
    var console = Console.init();
    console.write_text(&assertion_label);
    console.hex(line);
    console.write(' ');
    if (location) |name| {
        if (!readable(name)) {
            console.write('@');
            console.hex(@intFromPtr(name));
        } else for (0..256) |i| {
            const byte = name[i];
            if (byte == 0) break;
            console.write(byte);
        }
    }
    console.end();
    write_record(&console);
    fault.finish();
}

/// The bench verdicts, RAM constants: a Debug build keeps comptime text as a
/// slice of flash.
const verdict = struct {
    const pass linksection(".dram1.radio_fatal") = "PASS ".*;
    const fail linksection(".dram1.radio_fatal") = "FAIL ".*;
};

inline fn matches(step: []const u8, expected: []const u8) bool {
    @setRuntimeSafety(false);
    if (step.len != expected.len) return false;
    for (step, expected) |byte, want| {
        if (byte != want) return false;
    }
    return true;
}
