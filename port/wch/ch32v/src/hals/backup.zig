const microzig = @import("microzig");
const flag_clear = @import("flag_clear.zig");
const power = @import("power.zig");
const clock = @import("time.zig");
const Deadline = microzig.drivers.time.Deadline;
const BKP = microzig.chip.peripherals.BKP;

pub const count = if (@import("variant").chip == .v203_d6) 10 else 42;
pub const TamperConfig = struct { active_high: bool };

const clear_event = 1 << 0;
const clear_interrupt = 1 << 1;
const clear_mask = clear_event | clear_interrupt;
const interrupt_enable = 1 << 2;

/// RM §4.3 Table 4-1. The tamper and calibration registers occupy the gap.
fn data_offset(index: u6, limit: u6) error{OutOfRange}!usize {
    if (index == 0 or index > limit) return error.OutOfRange;
    return 4 * @as(usize, index) + @as(usize, if (index <= 10) 0 else 0x14);
}

fn data_register(index: u6) @TypeOf(&BKP.DATAR1) {
    const offset = data_offset(index, count) catch @panic("backup register index out of range");
    return @ptrFromInt(@intFromPtr(BKP) + offset);
}

pub fn read(index: u6) u16 {
    return read_data(index, null) catch unreachable;
}

pub fn read_before(index: u6, deadline: ?Deadline) error{ ClockUnconfigured, Timeout }!u16 {
    try require_clock(deadline);
    return read_admitted(index, deadline);
}

/// For an admitted operation sharing its existing deadline.
pub fn read_admitted(index: u6, deadline: ?Deadline) error{Timeout}!u16 {
    const value = try read_data(index, deadline);
    @import("clocks.zig").note_claim();
    return value;
}

fn read_data(index: u6, deadline: ?Deadline) error{Timeout}!u16 {
    const reg = data_register(index);
    try power.open_backup_domain(deadline);
    const value: u16 = @truncate(reg.raw);
    if (deadline) |limit| try limit.check(clock.get_time_since_boot());
    return value;
}

pub fn write(index: u6, value: u16) error{TamperLatched}!void {
    write_data(index, value, null) catch |err| switch (err) {
        error.Timeout => unreachable,
        error.TamperLatched => return error.TamperLatched,
    };
}

pub fn write_before(index: u6, value: u16, deadline: ?Deadline) error{ TamperLatched, ClockUnconfigured, Timeout }!void {
    try require_clock(deadline);
    try write_admitted(index, value, deadline);
}

/// For an admitted operation sharing its existing deadline.
pub fn write_admitted(index: u6, value: u16, deadline: ?Deadline) error{ TamperLatched, Timeout }!void {
    try write_data(index, value, deadline);
    @import("clocks.zig").note_claim();
}

fn require_clock(deadline: ?Deadline) error{ClockUnconfigured}!void {
    if (!@import("clocks.zig").is_ready() or (deadline != null and !clock.is_usable()))
        return error.ClockUnconfigured;
}

fn write_data(index: u6, value: u16, deadline: ?Deadline) error{ TamperLatched, Timeout }!void {
    const reg = data_register(index);
    const cs = microzig.interrupt.enter_critical_section();
    defer cs.leave();

    try power.open_backup_domain(deadline);
    const already_tampered = BKP.TPCSR.read().TEF != 0;
    if (already_tampered) {
        if (deadline) |limit| try limit.check(clock.get_time_since_boot());
        return error.TamperLatched;
    }
    if (deadline) |limit| try limit.check(clock.get_time_since_boot());
    reg.write_raw(value);
    const tampered = BKP.TPCSR.read().TEF != 0;
    if (deadline) |limit| try limit.check(clock.get_time_since_boot());
    if (tampered) return error.TamperLatched;
}

fn clear_tamper(flags: u32) void {
    BKP.TPCSR.write_raw((BKP.TPCSR.raw & interrupt_enable) | flag_clear.rw1(clear_mask, flags));
}

pub fn configure_tamper(cfg: ?TamperConfig) error{ClockUnconfigured}!void {
    const cs = microzig.interrupt.enter_critical_section();
    defer cs.leave();

    try power.enable_backup_access();
    BKP.TPCTLR.modify(.{ .TPE = 0 });
    if (cfg) |config| {
        BKP.TPCTLR.modify(.{ .TPAL = @intFromBool(!config.active_high) });
        clear_tamper(clear_mask);
        BKP.TPCTLR.modify(.{ .TPE = 1 });
    }
}

pub fn take_tamper() error{ClockUnconfigured}!bool {
    const cs = microzig.interrupt.enter_critical_section();
    defer cs.leave();

    try power.enable_backup_access();
    if (BKP.TPCSR.read().TEF == 0) return false;
    clear_tamper(clear_event);
    return true;
}

test "backup indices span the gap and respect variant capacity" {
    const testing = @import("std").testing;
    try testing.expectError(error.OutOfRange, data_offset(0, 10));
    try testing.expectEqual(0x04, try data_offset(1, 10));
    try testing.expectEqual(0x28, try data_offset(10, 10));
    try testing.expectError(error.OutOfRange, data_offset(11, 10));
    try testing.expectEqual(0x40, try data_offset(11, 42));
    try testing.expectEqual(0xbc, try data_offset(42, 42));
    try testing.expectError(error.OutOfRange, data_offset(43, 42));
}
