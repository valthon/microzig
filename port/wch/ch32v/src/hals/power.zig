const microzig = @import("microzig");
const clock = @import("time.zig");
const Deadline = microzig.drivers.time.Deadline;
const peripherals = microzig.chip.peripherals;

/// Enable APB1 access and writes to the backup domain (RM §4.2, §2.4.1).
pub fn enable_backup_access() error{ClockUnconfigured}!void {
    if (!@import("clocks.zig").is_ready()) return error.ClockUnconfigured;
    open_backup_domain(null) catch unreachable;
    @import("clocks.zig").note_claim();
}

pub fn enable_backup_access_before(deadline: ?Deadline) error{ ClockUnconfigured, Timeout }!void {
    if (!@import("clocks.zig").is_ready() or (deadline != null and !clock.is_usable()))
        return error.ClockUnconfigured;
    try open_backup_domain(deadline);
    @import("clocks.zig").note_claim();
}

/// Gate-only backup data access and the checked entries share this sequence.
pub fn open_backup_domain(deadline: ?Deadline) error{Timeout}!void {
    const cs = microzig.interrupt.enter_critical_section();
    defer cs.leave();

    const clocks = peripherals.RCC.APB1PCENR.read();
    if (clocks.PWREN == 0 or clocks.BKPEN == 0) {
        if (deadline) |limit| try limit.check(clock.get_time_since_boot());
        @import("rcc_gate.zig").modify(.APB1PCENR, .{ .PWREN = 1, .BKPEN = 1 });
    }
    if (peripherals.PWR.CTLR.read().DBP == 0) {
        if (deadline) |limit| try limit.check(clock.get_time_since_boot());
        peripherals.PWR.CTLR.modify(.{ .DBP = 1 });
    }
}
