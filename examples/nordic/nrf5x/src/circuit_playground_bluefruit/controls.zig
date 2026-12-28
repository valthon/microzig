const std = @import("std");
const microzig = @import("microzig");
const board = microzig.board;
const hal = microzig.hal;
const ChangeLog = @import("change_log.zig").ChangeLog;
const Console = @import("console.zig").Console;

pub const panic = microzig.panic;
pub const std_options = microzig.std_options(.{});
pub const microzig_options: microzig.Options = .{ .interrupts = .{
    .TIMER2 = .{ .c = sample_interrupt },
} };

comptime {
    _ = microzig.export_startup();
}

const Button = microzig.drivers.input.DebouncedButton(.{ .active_state = .high });
const Slide = microzig.drivers.input.DebouncedButton(.{ .active_state = .low });
const Pin = hal.drivers.GPIO_Device;
const SampleError = microzig.drivers.base.Digital_IO.ReadError;
const sample_timer: hal.timer.Timer = .timer2;

const State = struct {
    a: bool = false,
    b: bool = false,
    slide_grounded: bool = false,
};

var a_pin: Pin = .{ .pin = board.button_a };
var b_pin: Pin = .{ .pin = board.button_b };
var slide_pin: Pin = .{ .pin = board.slide_switch };

// The timer interrupt owns these after start_sampling.
var a: Button = undefined;
var b: Button = undefined;
var slide: Slide = undefined;

/// Shared with the timer interrupt. Main accesses it in a critical section.
var shared: struct {
    log: ChangeLog(State, 32) = .{},
    current: State = .{},
    fault: ?SampleError = null,
} = .{};

pub fn main() void {
    var console = Console.init();
    start_sampling() catch |err| console.fail("Controls setup: {s}", .{@errorName(err)});

    var line: [96]u8 = undefined;
    var pending: []const u8 = &.{};
    // Nothing is sent before a terminal has opened the port or a key has arrived.
    var reporting = false;
    var owner: ?Console.Identity = null;
    while (true) {
        console.poll();
        if (sampling_fault()) |err| console.fail("Controls sampling: {s}", .{@errorName(err)});
        const serial = console.serial() orelse {
            reporting = false;
            continue;
        };
        // A new configuration or terminal session, which a DTR edge starts, stops reporting
        // until the terminal opens again or a key arrives.
        const current = console.identity();
        if (!Console.Identity.eql(owner, current)) reporting = false;
        owner = current;
        if (!reporting) pending = &.{};
        var input: [16]u8 = undefined;
        const key = serial.read(&input) != 0;
        if (console.terminal_opened() or key) {
            reporting = true;
            pending = &.{};
            restart_log();
        }
        if (!reporting) continue;
        if (pending.len == 0) {
            if (next_change()) |change| {
                pending = std.fmt.bufPrint(&line, "A={} B={} slide_grounded={} missed_changes={d}\r\n", .{
                    change.state.a, change.state.b, change.state.slide_grounded, change.missed,
                }) catch |err| console.fail("Controls report: {s}", .{@errorName(err)});
            }
        }
        // Keep what USB has yet to accept, so a slow host delays a report
        // without losing it.
        pending = pending[serial.write(pending)..];
        _ = serial.flush();
    }
}

fn start_sampling() !void {
    a = try .init(a_pin.digital_io());
    b = try .init(b_pin.digital_io());
    slide = try .init(slide_pin.digital_io());
    // nRF52840 PS v1.11 §6.30. Sample every 1 ms from an interrupt, because
    // USB polling and output can hold the main loop for longer.
    try sample_timer.apply(.{ .prescaler = 4 });
    sample_timer.set_compare(0, 1000);
    sample_timer.set_shortcuts(0, .{ .clear = true });
    sample_timer.clear_compare(0);
    sample_timer.set_compare_interrupt(0, true);
    microzig.cpu.interrupt.clear_pending(.TIMER2);
    microzig.cpu.interrupt.enable(.TIMER2);
    sample_timer.start();
}

fn sample_interrupt() callconv(.c) void {
    sample_timer.clear_compare(0);
    sample() catch |err| {
        sample_timer.stop();
        shared.fault = err;
    };
}

fn sample() SampleError!void {
    const events = [_]microzig.drivers.input.debounced_button.Event{
        try a.poll(),
        try b.poll(),
        try slide.poll(),
    };
    for (events) |event| {
        if (event != .idle) break;
    } else return;
    shared.current = .{
        .a = a.is_pressed(),
        .b = b.is_pressed(),
        .slide_grounded = slide.is_pressed(),
    };
    shared.log.record(shared.current);
}

fn sampling_fault() ?SampleError {
    const cs = microzig.interrupt.enter_critical_section();
    defer cs.leave();
    return shared.fault;
}

fn restart_log() void {
    const cs = microzig.interrupt.enter_critical_section();
    defer cs.leave();
    shared.log.restart(shared.current);
}

fn next_change() ?ChangeLog(State, 32).Change {
    const cs = microzig.interrupt.enter_critical_section();
    defer cs.leave();
    return shared.log.take();
}
