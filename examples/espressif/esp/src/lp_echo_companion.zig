//! LP companion for `selftest_lp_ieee802154`. Each new HP input is answered
//! with one result: the input, the input plus one, the LP passes that found
//! no new input since the last answer, and the number of LP starts. The
//! status query (any input with `status_query` set) is answered with the
//! address of its `Status`.
const microzig = @import("microzig");
const lp = microzig.hal.lp_companion;
const echo = @import("lp_echo_status.zig");

pub const lp_deep_companion = true;
pub const microzig_options: microzig.Options = .{ .hal = .{
    .lp_companion_descriptor = descriptor,
} };
pub const panic = lp.panic;
comptime {
    microzig.export_startup();
}

/// The companion owns no pads, timer or UART. The PMU variant waits in
/// PMU sleep, which restarts LP at its vector on every wake.
pub const descriptor: @typeInfo(@TypeOf(@as(microzig.Options, .{}).hal.lp_companion_descriptor)).optional.child = .{
    .pmu_sleep = @import("lp_echo_options").pmu_sleep,
};

// A PMU wake zeroes .bss, so state that spans wakes lives in .data.

/// The startup doorbell delivers input 0 before the HP sends a command, so
/// the HP never sends 0.
var last_input: u32 linksection(".data") = 0;
var idle_passes: u32 linksection(".data") = 0;
var status_data: echo.Status linksection(".data") = .{};
/// The HP reads this while LP runs.
const status: *volatile echo.Status = &status_data;

pub fn main() noreturn {
    status.starts +%= 1;
    while (true) {
        var answered = false;
        if (lp.events().kick) {
            const input = lp.input();
            // The drain acknowledgement rings the same doorbell. Answer
            // each input once.
            if (last_input != input) {
                const payload: [4]u32 = if (input & echo.status_query != 0)
                    .{ input, @intFromPtr(status), 0, 0 }
                else
                    .{ input, input +% 1, idle_passes, status.starts };
                // A result the HP has not drained yet keeps the slot busy.
                // The HP sends the next input only after draining the last.
                status.answer_waits = status.waits;
                if (lp.publish(payload)) |_| {
                    last_input = input;
                    idle_passes = 0;
                    answered = true;
                } else |_| {}
            }
        }
        if (!answered) idle_passes +%= 1;
        lp.service_complete();
        status.wait_start = status.starts;
        status.waits +%= 1;
        lp.wait() catch @panic("companion wait refused");
    }
}
