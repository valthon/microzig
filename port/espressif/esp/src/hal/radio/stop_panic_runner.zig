//! Test runner for radio panics. `<runner> <test name> <message>`
//! runs the one test whose name ends with <test name>. An optional fourth
//! argument selects a scenario. An empty message
//! expects success. Otherwise the test must panic with exactly <message>.
//! A scenario that starts with `record` also requires the radio fail-stop
//! to pass a record with a nonzero count; its further words `size=<n>` and
//! `logs=<n>` require that last failed size and that many OSI log lines, and
//! `caller` a return address inside the bounds in `slot_call`.
//! The word `reached` requires the radio heap bench fault to have fired.
const builtin = @import("builtin");
const std = @import("std");

/// Tests that must panic check for this declaration and skip without it.
pub const stop_panic_runner = {};

pub const panic = std.debug.FullPanic(check_panic);
pub const std_options: std.Options = .{
    .log_level = .warn,
    .log_scope_levels = &.{
        .{ .scope = .esp_radio_osi, .level = .debug },
        .{ .scope = .rtos, .level = .debug },
        .{ .scope = .esp_radio_timer, .level = .debug },
    },
    .logFn = count_logs,
};

pub var osi_logs: usize = 0;
pub var rtos_logs: usize = 0;
pub var timer_logs: usize = 0;
/// Called for each line of the scheduler's log.
pub var on_rtos_log: ?*const fn () void = null;
pub var isr_yield_requests: usize = 0;

/// The addresses around a probe's slot call. A slot that stops does not
/// return, so the probe first makes the same call with memory to set `after`.
pub var slot_call: struct { before: usize = 0, after: usize = 0 } = .{};

/// The radio heap bench fault's host form: a test selects the site in
/// `heap_record.test_fault_site`.
pub const esp_radio_heap_fault_host = {};
/// Set by the record writer that consumes the bench fault.
pub var esp_coex_fault_reached = false;

fn count_logs(comptime _: std.log.Level, comptime scope: @EnumLiteral(), comptime _: []const u8, _: anytype) void {
    if (scope == .esp_radio_osi) osi_logs += 1;
    if (scope == .esp_radio_timer) timer_logs += 1;
    if (scope == .rtos) {
        rtos_logs += 1;
        if (on_rtos_log) |callback| callback();
    }
}

pub var scenario: []const u8 = "";
var expected_panic: []const u8 = "";

/// The radio fail-stop's host entry (`fatal.zig`) calls this before it
/// panics, with the radio heap exhaustion record it would print.
pub fn radio_fatal_hook(step: []const u8, record: anytype) noreturn {
    if (!record_matches(record.count, record.last_size, record.last_return_address)) std.process.exit(6);
    exit_for(step);
}

fn check_panic(message: []const u8, _: ?usize) noreturn {
    // A record scenario needs the fail-stop, which reports the record.
    if (std.mem.startsWith(u8, scenario, "record")) std.process.exit(6);
    exit_for(message);
}

fn exit_for(message: []const u8) noreturn {
    std.process.exit(if (expected_panic.len != 0 and std.mem.eql(u8, message, expected_panic)) 0 else 1);
}

fn record_matches(count: u32, last_size: usize, last_return_address: usize) bool {
    if (!std.mem.startsWith(u8, scenario, "record")) return true;
    if (count == 0) return false;
    var words = std.mem.tokenizeScalar(u8, scenario["record".len..], ' ');
    while (words.next()) |word| {
        if (std.mem.startsWith(u8, word, "size=")) {
            const size = std.fmt.parseInt(usize, word["size=".len..], 10) catch return false;
            if (size != last_size) return false;
        } else if (std.mem.startsWith(u8, word, "logs=")) {
            const logs = std.fmt.parseInt(usize, word["logs=".len..], 10) catch return false;
            if (logs != osi_logs) return false;
        } else if (std.mem.eql(u8, word, "caller")) {
            if (last_return_address <= slot_call.before or last_return_address >= slot_call.after) return false;
        } else if (std.mem.eql(u8, word, "reached")) {
            if (!esp_coex_fault_reached) return false;
        } else return false;
    }
    return true;
}

var args_buffer: [4096]u8 = undefined;

pub fn main(init: std.process.Init.Minimal) void {
    var fba: std.heap.FixedBufferAllocator = .init(&args_buffer);
    const args = init.args.toSlice(fba.allocator()) catch std.process.exit(3);
    if (args.len != 3 and args.len != 4) std.process.exit(3);
    if (args.len == 4) scenario = args[3];
    std.testing.allocator_instance = .init(std.heap.page_allocator, .{});
    std.testing.io_instance = .init(std.testing.allocator, .{});
    for (builtin.test_functions) |test_fn| {
        if (!std.mem.endsWith(u8, test_fn.name, args[1])) continue;
        expected_panic = args[2];
        test_fn.func() catch std.process.exit(4);
        std.process.exit(if (expected_panic.len == 0) 0 else 2);
    }
    std.process.exit(5); // no such test
}
