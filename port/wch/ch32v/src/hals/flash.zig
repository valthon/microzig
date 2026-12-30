const std = @import("std");
const microzig = @import("microzig");
const FLASH = microzig.chip.peripherals.FLASH;
const Claim = @import("claim.zig").Claim;
const flag_clear = @import("flag_clear.zig");
const part = @import("variant");
const clock = @import("time.zig");
const wait_until_ready = @import("time.zig").wait_until_ready;
const time = microzig.drivers.time;

pub const base_address = 0x0800_0000;
pub const page_size = 256;
pub const block_size = 32 * 1024;
pub const erased_halfword: u16 = 0xe339;
pub const erased_word: u32 = 0xe339_e339;
pub const end_address = base_address + switch (part.chip) {
    .v203_d6, .v203_d8 => 224 * 1024,
    else => part.flash_size,
};
pub const Error = error{
    OutOfRange,
    Misaligned,
    Overlap,
    Locked,
    WriteProtected,
    Busy,
    VerifyFailed,
    Timeout,
    EnhancedReadActive,
    ClockTooFast,
    ClockUnconfigured,
};

extern const ch32v_flash_image_end: u8;

// DS V2.7 Table 4-17 and the design's BER32 timing assumption.
const program_us = 8_000;
const erase_us = 64_000;
const block_erase_us = 512_000;

const write_protect_flag = 1 << 4;
const end_flag = 1 << 5;
const status_flags = write_protect_flag | end_flag;

var claim: Claim = .{};

/// The controller owns one region. Use bus addresses starting at base_address.
/// A live handle must not be copied or used after deinit.
pub const Region = struct {
    start: u32,
    len: u32,
    in_progress: u32 = 0,
    cleanup_pending: bool = false,
    command_pending: bool = false,

    pub noinline fn init(start: u32, len: u32) Error!Region {
        try require_clock();
        try @call(.always_inline, Claim.acquire, .{&claim});
        errdefer @call(.always_inline, Claim.release, .{&claim});

        if (comptime microzig.config.ram_image)
            @compileError("CH32V flash requires a flash image with the controller code in R0WAIT");
        try validate_region(start, len, end_address, @intFromPtr(&ch32v_flash_image_end));
        return .{ .start = start, .len = len };
    }

    pub noinline fn erase_page(self: *Region, offset: u32) Error!void {
        try self.erase(offset, page_size);
    }

    pub noinline fn erase_block(self: *Region, offset: u32) Error!void {
        try self.erase(offset, block_size);
    }

    fn erase(self: *Region, offset: u32, comptime size: u32) Error!void {
        const deadline = try operation_deadline(if (size == page_size) erase_us else block_erase_us);
        try self.enter();
        defer self.leave();

        try self.finish_cleanup(deadline);
        const address = try self.operation_address(offset, size);
        try wait_until_ready({}, idle, deadline, clock.get_time_since_boot, null);
        defer self.cleanup_if_ready();
        try self.prepare(if (size == page_size) .page_erase else .block_erase, address, size, deadline);
        try self.start_command(.erase, deadline);
        try self.complete(deadline);

        const words: [*]const volatile u32 = @ptrFromInt(address);
        for (0..size / 4) |index| {
            if (words[index] != erased_word) {
                try deadline.check(clock.get_time_since_boot());
                return error.VerifyFailed;
            }
        }
        try deadline.check(clock.get_time_since_boot());
    }

    pub noinline fn program_page(self: *Region, offset: u32, data: *const [page_size]u8) Error!void {
        const deadline = try operation_deadline(program_us);
        try self.enter();
        defer self.leave();

        try self.finish_cleanup(deadline);
        const address = try self.operation_address(offset, page_size);
        // Preserve the requested bytes even if the input points into flash.
        const expected = data.*;
        try wait_until_ready({}, idle, deadline, clock.get_time_since_boot, null);
        defer self.cleanup_if_ready();
        try self.prepare(.program, address, page_size, deadline);

        const words: [*]volatile u32 = @ptrFromInt(address);
        for (0..page_size / 4) |index| {
            try wait_until_ready({}, buffer_ready, deadline, clock.get_time_since_boot, null);
            const word = std.mem.readInt(u32, expected[index * 4 ..][0..4], .little);
            const cs = microzig.interrupt.enter_critical_section();
            defer cs.leave();
            try deadline.check(clock.get_time_since_boot());
            words[index] = word;
        }
        try wait_until_ready({}, buffer_ready, deadline, clock.get_time_since_boot, null);
        try self.start_command(.program, deadline);
        try self.complete(deadline);
        self.cleanup_if_ready();

        for (0..page_size / 4) |index| {
            if (words[index] != std.mem.readInt(u32, expected[index * 4 ..][0..4], .little)) {
                try deadline.check(clock.get_time_since_boot());
                return error.VerifyFailed;
            }
        }
        try deadline.check(clock.get_time_since_boot());
    }

    pub noinline fn read(self: *Region, offset: u32, out: []u8) Error!void {
        try self.enter();
        defer self.leave();

        try require_clock();
        if (!cleanup_ready(self.command_pending)) return error.Busy;
        if (self.cleanup_pending) self.cleanup_if_ready();
        try check_range(self.len, offset, out.len);
        const bytes: [*]const volatile u8 = @ptrFromInt(self.start + offset);
        for (out, 0..) |*byte, index| byte.* = bytes[index];
    }

    pub noinline fn deinit(self: *Region) Error!void {
        const deadline = try operation_deadline(block_erase_us);
        try self.enter();
        defer self.leave();
        try self.finish_cleanup(deadline);
        const cs = microzig.interrupt.enter_critical_section();
        defer cs.leave();
        try deadline.check(clock.get_time_since_boot());
        // Hold the per-handle operation guard until the claim has been released.
        claim.release();
    }

    inline fn enter(self: *Region) Error!void {
        if (@atomicRmw(u32, &self.in_progress, .Xchg, 1, .acquire) != 0) return error.Busy;
    }

    inline fn leave(self: *Region) void {
        @atomicStore(u32, &self.in_progress, 0, .release);
    }

    fn operation_address(self: *const Region, offset: u32, size: u32) Error!u32 {
        try check_range(self.len, offset, size);
        const address = self.start + offset;
        if (address % size != 0) return error.Misaligned;
        return address;
    }

    fn prepare(self: *Region, comptime mode: enum { page_erase, block_erase, program }, address: u32, size: u32, deadline: time.Deadline) Error!void {
        const ctl = FLASH.CTLR.read();
        const max_hclk: u32 = if (ctl.SCKMODE != 0) 60_000_000 else 120_000_000;
        const clock_too_fast = microzig.hal.clocks.get_freqs().hclk > max_hclk;
        const write_protected = protected(FLASH.WPR.raw, address - base_address, size);

        // Read-only checks can be preempted. No preparation write may begin
        // after expiry, and recovery is armed only once preparation can start.
        const cs = microzig.interrupt.enter_critical_section();
        defer cs.leave();

        try deadline.check(clock.get_time_since_boot());
        if (clock_too_fast) return error.ClockTooFast;
        if (write_protected) return error.WriteProtected;
        self.cleanup_pending = true;
        if (ctl.LOCK != 0) try unlock_pair(&FLASH.KEYR, deadline);
        if (FLASH.CTLR.read().LOCK != 0) return error.Locked;
        if (FLASH.CTLR.read().FLOCK != 0) try unlock_pair(&FLASH.MODEKEYR, deadline);
        if (FLASH.CTLR.read().FLOCK != 0) return error.Locked;

        if (ctl.EHMOD != 0 or FLASH.STATR.read().EHMODS != 0) {
            try deadline.check(clock.get_time_since_boot());
            FLASH.CTLR.modify(.{ .EHMOD = 0, .STRT = 0, .PGSTRT = 0, .RSENACT = 0 });
            try deadline.check(clock.get_time_since_boot());
            FLASH.CTLR.modify(.{ .RSENACT = 1 });
            if (FLASH.STATR.read().EHMODS != 0) return error.EnhancedReadActive;
        }
        const stale = terminal_flags(FLASH.STATR.raw);
        try deadline.check(clock.get_time_since_boot());
        acknowledge_terminal(stale);
        try deadline.check(clock.get_time_since_boot());
        FLASH.CTLR.modify(.{
            .FTPG = @intFromBool(mode == .program),
            .FTER = @intFromBool(mode == .page_erase),
            .BER32 = @intFromBool(mode == .block_erase),
            .STRT = 0,
            .PGSTRT = 0,
            .RSENACT = 0,
        });
        if (mode != .program) {
            try deadline.check(clock.get_time_since_boot());
            FLASH.ADDR.write(.{ .FAR = address });
        }
    }

    fn start_command(self: *Region, comptime command: enum { erase, program }, deadline: time.Deadline) Error!void {
        const cs = microzig.interrupt.enter_critical_section();
        defer cs.leave();

        try deadline.check(clock.get_time_since_boot());
        // Published before the launch, so that no reset, an NMI's included, can see
        // the command started and not yet tracked. A reset between the two waits for
        // a flag that will not come and resets when the bound ends.
        set_launched(true);
        if (command == .erase) FLASH.CTLR.modify(.{ .STRT = 1 }) else FLASH.CTLR.modify(.{ .PGSTRT = 1 });
        self.command_pending = true;
    }

    fn complete(self: *Region, deadline: time.Deadline) Error!void {
        try wait_until_ready(true, poll_cleanup, deadline, clock.get_time_since_boot, null);
        const cs = microzig.interrupt.enter_critical_section();
        defer cs.leave();

        const recorded = terminal_flags(FLASH.STATR.raw);
        try deadline.check(clock.get_time_since_boot());
        set_launched(false);
        acknowledge_terminal(recorded);
        self.command_pending = false;
        if (recorded & write_protect_flag != 0) return error.WriteProtected;
        if (recorded & end_flag == 0) return error.VerifyFailed;
    }

    fn finish_cleanup(self: *Region, deadline: time.Deadline) Error!void {
        if (!self.cleanup_pending) return;
        try wait_until_ready(self.command_pending, poll_cleanup, deadline, clock.get_time_since_boot, null);
        const cs = microzig.interrupt.enter_critical_section();
        defer cs.leave();
        try deadline.check(clock.get_time_since_boot());
        self.cleanup_if_ready();
        try deadline.check(clock.get_time_since_boot());
    }

    fn cleanup_if_ready(self: *Region) void {
        if (!self.cleanup_pending) return;
        const status = FLASH.STATR.raw;
        if (!cleanup_ready_from(status, self.command_pending)) return;
        // Record and acknowledge a terminal result that arrived too late
        // to report for the old operation. It cannot complete a new one.
        // `launched` clears first and under the mask: a reset between the
        // acknowledgement and the clear would otherwise wait for a flag
        // that is gone.
        {
            const cs = microzig.interrupt.enter_critical_section();
            defer cs.leave();
            set_launched(false);
            acknowledge_terminal(terminal_flags(status));
        }
        self.command_pending = false;
        const control = FLASH.CTLR.read();
        if (control.FLOCK == 0) {
            FLASH.CTLR.modify(.{ .FTPG = 0, .FTER = 0, .BER32 = 0, .STRT = 0, .PGSTRT = 0, .RSENACT = 0 });
            FLASH.CTLR.modify(.{ .FLOCK = 1 });
        }
        if (control.LOCK == 0) FLASH.CTLR.modify(.{ .LOCK = 1 });
        self.cleanup_pending = false;
    }
};

inline fn check_range(len: u32, offset: u32, size: usize) error{OutOfRange}!void {
    if (offset > len or size > len - offset) return error.OutOfRange;
}

inline fn validate_region(start: u32, len: u32, end: u32, image_end: u32) Error!void {
    if (start < base_address or len == 0) return error.OutOfRange;
    try check_range(end - base_address, start - base_address, len);
    if (start % page_size != 0 or len % page_size != 0) return error.Misaligned;
    if (start < image_end) return error.Overlap;
}

fn protected(wpr: u32, offset: u32, size: u32) bool {
    // RM §32.6: bit 31 protects every sector from sector 31 onward.
    const first = @min(offset / 4096, 31);
    const last = @min((offset + size - 1) / 4096, 31);
    for (first..@as(u32, last) + 1) |index| {
        if (wpr & (@as(u32, 1) << @as(u5, @intCast(index))) == 0) return true;
    }
    return false;
}

// The caller holds the interrupt mask across both key writes.
inline fn unlock_pair(reg: anytype, deadline: time.Deadline) error{Timeout}!void {
    try deadline.check(clock.get_time_since_boot());
    reg.write_raw(0x4567_0123);
    reg.write_raw(0xcdef_89ab);
}

/// Waits until the controller has no program or erase in progress: BSY and WRBSY clear
/// (RM §32.4.3), and a command this driver launched has set its terminal flag. Call it with
/// interrupts off before a software reset (`power.software_reset`): on a CH32V203 a reset
/// during an operation has left the chip unable to start again until power was removed, and
/// the reset button did not help. Code that drives the controller's registers itself must not
/// reset between its STRT or PGSTRT and BSY.
///
/// It needs no time base, so that a panic can use it before clocks are set. The bound counts
/// polls: each takes at least 3 core cycles (a load, a test and a branch on a single-issue
/// core), so at the family's fastest HCLK, 144 MHz, it lasts at least ten times
/// `block_erase_us`, and at the 8 MHz HSI a few minutes at most. A controller still busy then
/// is outside every time the datasheet gives (DS V2.7 Table 4-17), and the reset follows anyway:
/// waiting longer would leave an application without a watchdog stopped for good.
pub fn wait_idle() void {
    var polls: u32 = idle_polls;
    while (!reset_may_proceed(FLASH.STATR.raw, launched_now()) and polls != 0) polls -= 1;
}

/// Ten times the longest budget, in polls of at least 3 cycles at the family's fastest HCLK.
const idle_polls: u32 = 10 * block_erase_us * 144 / 3;

/// A command this driver launched and has not yet seen end: set with STRT or PGSTRT, cleared
/// once its terminal flag is acknowledged. BSY may not be visible yet right after the launch
/// (RM §32.5.6), so the busy flags alone would let a reset through in that window.
/// Read and written only through volatile accesses, so that the compiler keeps them in program
/// order with the controller's registers.
var launched: bool = false;

fn set_launched(value: bool) void {
    @as(*volatile bool, &launched).* = value;
}

fn launched_now() bool {
    return @as(*volatile bool, &launched).*;
}

fn reset_may_proceed(status: u32, command_launched: bool) bool {
    return cleanup_ready_from(status, command_launched);
}

inline fn idle(_: void) error{}!bool {
    return FLASH.STATR.read().BSY == 0;
}

inline fn buffer_ready(_: void) error{WriteProtected}!bool {
    const status = FLASH.STATR.read();
    if (status.WRPRTERR != 0) return error.WriteProtected;
    return status.WRBSY == 0;
}

const driver_linked: u8 linksection(".ch32v_flash_requirement") = 1;

fn operation_deadline(comptime budget_us: u64) error{ClockUnconfigured}!time.Deadline {
    try require_clock();
    return clock.deadline_after_admitted(.from_us(budget_us));
}

fn require_clock() error{ClockUnconfigured}!void {
    comptime {
        @export(&driver_linked, .{ .name = "ch32v_flash_driver_linked" });
    }
    if (!microzig.hal.clocks.is_configured() or !clock.is_usable()) return error.ClockUnconfigured;
}

inline fn poll_cleanup(command_pending: bool) error{}!bool {
    return cleanup_ready(command_pending);
}

fn terminal_flags(status: u32) u32 {
    return flag_clear.rw1(status_flags, status);
}

fn acknowledge_terminal(recorded: u32) void {
    if (recorded != 0) FLASH.STATR.write_raw(recorded);
}

fn cleanup_ready(command_pending: bool) bool {
    return cleanup_ready_from(FLASH.STATR.raw, command_pending);
}

fn cleanup_ready_from(status: u32, command_pending: bool) bool {
    // Bits 0 and 1 are BSY and WRBSY (RM §32.4.3).
    return status & 3 == 0 and (!command_pending or terminal_flags(status) != 0);
}

test "a reset waits for both busy flags and for a launched command's end" {
    const testing = std.testing;
    try testing.expect(reset_may_proceed(0, false));
    try testing.expect(reset_may_proceed(end_flag | write_protect_flag, false));
    try testing.expect(!reset_may_proceed(1, false));
    try testing.expect(!reset_may_proceed(2, false));
    try testing.expect(!reset_may_proceed(end_flag | 1, false));
    // Launched, BSY not yet visible: wait.
    try testing.expect(!reset_may_proceed(0, true));
    try testing.expect(reset_may_proceed(end_flag, true));
    try testing.expect(reset_may_proceed(write_protect_flag, true));
    try testing.expect(!reset_may_proceed(end_flag | 1, true));
}

test "the reset wait lasts at least ten block erase budgets at 144 MHz" {
    try std.testing.expect(@as(u64, idle_polls) * 3 >= 10 * block_erase_us * 144);
}

test "a launched flash command needs an idle terminal result before cleanup" {
    const testing = std.testing;
    try testing.expect(!cleanup_ready_from(0, true));
    try testing.expect(!cleanup_ready_from(end_flag | 1, true));
    try testing.expect(!cleanup_ready_from(write_protect_flag | 2, true));
    try testing.expect(cleanup_ready_from(end_flag, true));
    try testing.expect(cleanup_ready_from(write_protect_flag, true));
    try testing.expect(cleanup_ready_from(0, false));
    try testing.expectEqual(status_flags, terminal_flags(status_flags | 0x83));
}

test "flash ranges reject wrap, image overlap and incomplete pages" {
    const testing = std.testing;
    const end = base_address + 224 * 1024;
    const image_end = base_address + 411;
    try testing.expectError(error.OutOfRange, validate_region(base_address - 1, page_size, end, image_end));
    try testing.expectError(error.OutOfRange, validate_region(base_address, 0xffff_ffff, end, image_end));
    try testing.expectError(error.Misaligned, validate_region(end - page_size, 1, end, image_end));
    try testing.expectError(error.Overlap, validate_region(base_address + page_size, page_size, end, image_end));
    try validate_region(end - page_size, page_size, end, image_end);
    try check_range(page_size, page_size, 0);
    try testing.expectError(error.OutOfRange, check_range(page_size, page_size, 1));
    const region: Region = .{ .start = base_address + page_size, .len = block_size };
    try testing.expectError(error.Misaligned, region.operation_address(0, block_size));
}

test "flash write protection checks every sector and the high-sector group" {
    const testing = std.testing;
    try testing.expect(protected(~@as(u32, 1 << 6), 0, block_size));
    try testing.expect(!protected(~@as(u32, 1 << 8), 0, block_size));
    try testing.expect(protected(0x7fff_ffff, 192 * 1024, block_size));
}

test "TIM2 flash operation deadlines use foreground admission and remain readable under the mask" {
    if (comptime !@hasDecl(microzig, "HAL_Options")) return error.SkipZigTest;
    const testing = std.testing;
    try @import("clocks.zig").init();
    try testing.expect(clock.uses_tim2());
    const page = try operation_deadline(erase_us);
    const block = try operation_deadline(block_erase_us);
    const program = try operation_deadline(program_us);
    const cs = microzig.interrupt.enter_critical_section();
    defer cs.leave();
    try testing.expectError(error.ClockUnconfigured, operation_deadline(erase_us));
    try testing.expectError(error.ClockUnconfigured, operation_deadline(block_erase_us));
    try testing.expectError(error.ClockUnconfigured, operation_deadline(program_us));
    try page.check(clock.get_time_since_boot());
    try block.check(clock.get_time_since_boot());
    try program.check(clock.get_time_since_boot());
    try testing.expectEqual(erase_us + 1, page.timeout.to_us());
    try testing.expectEqual(block_erase_us + 1, block.timeout.to_us());
    try testing.expectEqual(program_us + 1, program.timeout.to_us());
}
