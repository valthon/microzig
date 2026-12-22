//! Measure what the datasheets leave open about this board's accelerometer, touch
//! pads and audio output, and print the raw results. Nothing here passes or fails.
//! docs/design/lis3dh.md and docs/design/nrf52840-pwm-audio-touch.md say what each
//! result decides.
const microzig = @import("microzig");
const accel = @import("circuit_playground").accel;
const menu = @import("menu.zig");
const Probe = @import("probe.zig").Probe;
const prompt = @import("prompt.zig");
const probe_accelerometer = @import("probe_accelerometer.zig");
const probe_audio = @import("probe_audio.zig");
const probe_touch = @import("probe_touch.zig");
const reset_cause = @import("reset_cause.zig");
const power = microzig.hal.power;

pub const panic = microzig.panic;
pub const std_options = microzig.std_options(.{});
pub const microzig_options: microzig.Options = .{ .interrupts = .{
    .GPIOTE = .{ .c = accel.interrupt },
    .PWM0 = .{ .c = probe_audio.interrupt },
} };

comptime {
    _ = microzig.export_startup();
}

const Step = struct {
    key: u8,
    title: []const u8,
    /// Whether it needs a person. `a` runs the others.
    attended: bool = false,
    run: *const fn (*Probe) anyerror!void,
};

const steps = [_]Step{
    .{ .key = '1', .title = "accelerometer: rate at every setting (board still)", .run = probe_accelerometer.rates },
    .{ .key = '2', .title = "accelerometer: resolution of the FIFO (board still)", .run = probe_accelerometer.resolution },
    .{ .key = '3', .title = "accelerometer: order after a FIFO overwrite (board still)", .run = probe_accelerometer.overwrite },
    .{ .key = '4', .title = "accelerometer: interrupts for a batch of one (board still)", .run = probe_accelerometer.single },
    .{ .key = '5', .title = "accelerometer: events after power-down (board still)", .run = probe_accelerometer.power_down },
    .{ .key = '6', .title = "audio: late hand-over of a buffer (silent)", .run = probe_audio.late_handover },
    .{ .key = 't', .title = "touch: level and fall time of every pad after it is let go (hands off)", .run = probe_touch.levels },
    .{ .key = '7', .title = "accelerometer: motion events (you move the board)", .attended = true, .run = probe_accelerometer.motion },
    .{ .key = '8', .title = "touch: counts of every pad with and without a finger", .attended = true, .run = probe_touch.counts },
    .{ .key = '9', .title = "touch: a pad held high (needs a clip lead)", .attended = true, .run = probe_touch.held_high },
};

pub fn main() void {
    // Clear it, so that the next start shows its own cause, and so that the self-test does
    // not take an old watchdog reset for its own and go to the bootloader.
    const reason = power.reset_reason();
    power.clear_reset_reason(reason);
    var probe = Probe.init();
    while (true) {
        const pressed = prompt.key(&probe) catch |err| switch (err) {
            error.Disconnected => null, // The next connection gets the menu again.
        };
        const opened = probe.console.terminal_opened();
        const choice: menu.Choice = if (pressed) |key| menu.choose(key) else .ignore;
        switch (choice) {
            .ignore => if (!opened) continue,
            .show_menu => {},
            .show_log => probe.show_log(),
            .all => for (steps) |step| {
                if (!step.attended) run(&probe, step);
            },
            .step => |key| for (steps) |step| {
                if (step.key == key) run(&probe, step);
            },
        }
        show_menu(&probe, reason);
    }
}

fn show_menu(probe: *Probe, reason: power.ResetReason) void {
    probe.show("Circuit Playground Bluefruit hardware probe", .{});
    var words: [reset_cause.max_len]u8 = undefined;
    probe.show("reset cause: {s} (RESETREAS=0x{x})", .{ reset_cause.describe(reason, &words), @as(u32, @bitCast(reason)) });
    probe.show_link();
    probe.show("Press a key:", .{});
    for (steps) |step| probe.show("  {c}  {s}", .{ step.key, step.title });
    probe.show("  a  all steps that need nobody: 1 to 6 and t", .{});
    probe.show("  p  print the results since the start again", .{});
    probe.show("  Enter or space  this menu", .{});
}

fn run(probe: *Probe, step: Step) void {
    probe.attended = if (step.attended) probe.console.device.get_configuration_generation() else null;
    probe.record("--- {c} {s}", .{ step.key, step.title });
    step.run(probe) catch |err| return probe.record("--- {c} stopped: {s}", .{ step.key, @errorName(err) });
    probe.record("--- {c} done", .{step.key});
}
