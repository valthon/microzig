//! Synchronous ATSAMD21G18A internal flash access.
const microzig = @import("microzig");
const regs = microzig.chip.peripherals.NVMCTRL;

pub const page_size = 64;
pub const row_size = 256;
pub const flash_size = 256 * 1024;
const erased_word = 0xffff_ffff;

pub const Error = error{
    OutOfRegion,
    Unaligned,
    NotErased,
    Timeout,
    ProgrammingError,
    LockError,
    NvmError,
    VerifyFailed,
};

/// Absolute byte addresses in [start, end). The caller reserves the region
/// outside firmware and bootloader storage, and owns the row erase policy.
/// Program each page at most once between erases.
pub const Region = struct {
    start: usize,
    end: usize,

    pub fn read_word(region: Region, address: usize) Error!u32 {
        try region.check(address, @sizeOf(u32));
        const cs = microzig.interrupt.enter_critical_section();
        defer cs.leave();
        try wait_ready();
        return word_at(address).*;
    }

    /// DS 22.6.4.3 and 22.6.4.4. Load one full, previously erased page.
    pub fn program_page(region: Region, address: usize, data: *const [page_size]u8) Error!void {
        try region.check(address, page_size);
        const cs = microzig.interrupt.enter_critical_section();
        defer cs.leave();
        try wait_ready();

        for (0..page_size / 4) |i| {
            if (word_at(address + i * 4).* != erased_word) return error.NotErased;
        }

        try command(.PBC);
        for (0..page_size / 4) |i| {
            word_at(address + i * 4).* = @bitCast(data[i * 4 ..][0..4].*);
        }
        // DS 22.6.4.3.1. An AHB0 read acts as the memory barrier after WP.
        issue(.WP);
        _ = word_at(address).*;
        try check_command();

        for (0..page_size / 4) |i| {
            const expected: u32 = @bitCast(data[i * 4 ..][0..4].*);
            if (word_at(address + i * 4).* != expected) return error.VerifyFailed;
        }
    }

    pub fn erase_row(region: Region, address: usize) Error!void {
        try region.check(address, row_size);
        const cs = microzig.interrupt.enter_critical_section();
        defer cs.leave();
        try wait_ready();

        // DS 22.6.4.5.1. ADDR is in halfwords.
        regs.ADDR.write(.{ .ADDR = @intCast(address / 2) });
        try command(.ER);
        for (0..row_size / 4) |i| {
            if (word_at(address + i * 4).* != erased_word) return error.VerifyFailed;
        }
    }

    fn check(region: Region, address: usize, size: usize) Error!void {
        if (region.end > flash_size or address < region.start or
            address > region.end or size > region.end - address) return error.OutOfRegion;
        if (address % size != 0) return error.Unaligned;
    }
};

fn word_at(address: usize) *allowzero volatile u32 {
    return @ptrFromInt(address);
}

const Command = @FieldType(@TypeOf(regs.CTRLA.read()), "CMD");

fn issue(cmd: Command) void {
    // DS 22.8. STATUS errors and INTFLAG.ERROR are write-one-to-clear.
    regs.STATUS.write_raw(0x1c);
    regs.INTFLAG.write_raw(0x02);
    regs.CTRLA.write(.{ .CMD = cmd, .CMDEX = .KEY });
}

fn command(cmd: Command) Error!void {
    issue(cmd);
    try check_command();
}

fn check_command() Error!void {
    try wait_ready();
    const status = regs.STATUS.read();
    if (status.PROGE != 0) return error.ProgrammingError;
    if (status.LOCKE != 0) return error.LockError;
    if (status.NVME != 0) return error.NvmError;
}

fn wait_ready() Error!void {
    // DS Table 37-45. Instruction fetches can stall during programming.
    for (0..100_000) |_| {
        if (regs.INTFLAG.read().READY != 0) return;
    }
    return error.Timeout;
}

test "region rejects crossing either bound, overflow and unaligned access" {
    const testing = @import("std").testing;
    const region: Region = .{ .start = 256, .end = 512 };
    try region.check(256, row_size);
    try region.check(448, page_size);
    try testing.expectError(error.OutOfRegion, region.check(0, row_size));
    try testing.expectError(error.OutOfRegion, region.check(512, page_size));
    try testing.expectError(error.OutOfRegion, region.check(~@as(usize, 0), 4));
    try testing.expectError(error.Unaligned, region.check(257, page_size));
    try testing.expectError(error.OutOfRegion, (Region{ .start = 0, .end = flash_size + 1 }).check(0, row_size));
}
