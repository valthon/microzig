//! A serial port over which the host can ask a self-test for its status, abort it, or send the board back to
//! its bootloader. See "The self-test console" in docs/design/samd21-usb.md. console_commands.zig has the
//! commands.
const std = @import("std");
const microzig = @import("microzig");
const options = @import("self_test_options");
const commands = @import("console_commands.zig");
const crash_report = @import("crash_report.zig");
const hal = microzig.hal;
const usb = microzig.core.usb;

pub const Mode = enum {
    /// The console always runs.
    live,
    /// It pauses in the test's quiet windows.
    windows,
    /// USB is never attached.
    off,
};

/// Without this clock there is no USB, and every test runs as with `.off`. `hal.clocks.config` has the same
/// answer, but the options of the image, which need `interrupt`, decide about it.
const is_available = has_bootloader and if (options.clock) |clock| std.mem.eql(u8, clock, usb_clock) else true;
const has_bootloader = microzig.config.has_board and @hasDecl(microzig.board, "reset_to_bootloader");
const usb_clock = "dfll48m_usb";

pub const interrupt: @FieldType(microzig.InterruptOptions, "USB") = if (is_available) .{ .c = handler } else null;

/// Whether the image has the console. Its handler is in the options of a test whose mode is not `.off`.
pub const is_used = if (microzig.options.interrupts.USB) |installed| is_available and installed.c == handler else false;

/// The name of the step, one word, so that the handler never sees half of a change.
pub var step: std.atomic.Value([*:0]const u8) = .init("startup");
/// Not `running` once the test has written its record.
pub var state: std.atomic.Value(commands.State) = .init(.running);

const Device = hal.usb.Polled(.{ .max_endpoint = 2, .dispatch = .interrupt });
const Controller = usb.DeviceController(.{
    .device_triple = .unspecified,
    .product = .{ .id = 0x0004, .str = "SAMD21 self-test console" },
    .bcd_device = .v1_00,
    .serial = "self-test-console",
    .device_capabilities = Device.device_capabilities,
}, &.{usb.Configuration(
    .{ .attributes = .{ .self_powered = false }, .max_current_ma = 100, .unique_endpoints = false },
    .{ .serial = usb.drivers.CDC{} },
)});

// Of the USB handler, once `is_running` is set.
var device: Device = .{};
var controller: Controller = .init;
var line: commands.CommandLine = .{};

var name: []const u8 = "";
var mode: Mode = .off;
/// The USB line of the NVIC is on, apart from quiet windows.
var is_running = false;

/// Call after `hal.init`. The test goes on without a console if USB does not start.
pub fn start(comptime test_name: []const u8, comptime console_mode: Mode) void {
    if (!is_available) return;
    comptime {
        std.debug.assert(hal.clocks.config.source == @field(@TypeOf(hal.clocks.config.source), usb_clock));
        if (!is_used) @compileError("the self-test's console needs self_test.usb_interrupt in microzig_options.interrupts.USB");
    }
    name = test_name;
    mode = console_mode;
    device.init() catch return;
    is_running = true;
}

/// Leaves the bus before the board resets.
pub fn stop() void {
    if (!is_used or !is_running) return;
    _ = quiet();
    is_running = false;
    leave();
}

pub const Window = struct {
    ends: bool,

    pub fn end(window: Window) void {
        if (is_used and window.ends) microzig.interrupt.enable(.USB);
    }
};

/// In a window that is open already this opens none.
pub fn quiet() Window {
    if (!is_used or !is_running or !microzig.cpu.interrupt.is_enabled(.USB)) return .{ .ends = false };
    microzig.interrupt.disable(.USB);
    microzig.cpu.dsb();
    microzig.cpu.isb();
    return .{ .ends = true };
}

fn handler() callconv(.c) void {
    device.poll(&controller);
    const drivers = controller.drivers() orelse return;
    // What the host began before the silence is not finished after it.
    if (controller.suspended()) return line.drop();
    const serial = &drivers.serial;
    switch (line.serve(
        serial,
        .{ .configuration = controller.get_configuration_generation(), .generation = serial.session().generation },
        serial.closes().touches,
        .{
            .name = name,
            .step = std.mem.span(step.load(.monotonic)),
            .mode = @tagName(mode),
            .state = state.load(.monotonic),
        },
        hal.time.get_ticks(),
        hal.clocks.main_hz / 1_000,
    )) {
        .none => {},
        .call_again => device.wake_at_next_frame(),
        .abort => crash_report.abort("aborted by host", leave),
        .leave => {
            leave();
            crash_report.stop();
            microzig.board.reset_to_bootloader();
        },
    }
}

fn leave() void {
    device.leave(&controller);
}
