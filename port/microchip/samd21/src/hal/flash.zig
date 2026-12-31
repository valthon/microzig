//! Synchronous ATSAMD21G18A internal flash access.
const microzig = @import("microzig");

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

pub const Region = RegionOn(Registers);

/// Absolute byte addresses in [start, end). The caller reserves the region
/// outside firmware and bootloader storage, and owns the row erase policy.
/// A row takes at most eight page writes between erases (DS 37.12), and only four on parts for 105 °C (DS 38.7).
///
/// `Io` makes the register and flash accesses, so that host tests can run this on a model of NVMCTRL.
pub fn RegionOn(comptime Io: type) type {
    return struct {
        const Self = @This();

        start: usize,
        end: usize,

        pub fn read_word(region: Self, address: usize) Error!u32 {
            try region.check(address, @sizeOf(u32));
            const cs = Io.enter_critical_section();
            defer cs.leave();
            try wait_ready();
            return Io.read_word(address);
        }

        /// DS 22.6.4.3 and 22.6.4.4. Programs one full page that reads erased, and compares it.
        pub fn program_page(region: Self, address: usize, data: *const [page_size]u8) Error!void {
            try region.check(address, page_size);
            const cs = Io.enter_critical_section();
            defer cs.leave();
            try wait_ready();

            for (0..page_size / 4) |i| {
                if (Io.read_word(address + i * 4) != erased_word) return error.NotErased;
            }
            try write_page(address, data);
            for (0..page_size / 4) |i| {
                const expected: u32 = @bitCast(data[i * 4 ..][0..4].*);
                if (Io.read_word(address + i * 4) != expected) return error.VerifyFailed;
            }
        }

        /// Programs one full page over whatever it reads, without reading it back. A bit that is 0 stays 0. DS 22.6.4.3
        /// asks for an erased row, so this is for repairs after an interrupted write: docs/design/kv-store.md, "Geometry
        /// of the SAMD21".
        pub fn program_page_over(region: Self, address: usize, data: *const [page_size]u8) Error!void {
            try region.check(address, page_size);
            const cs = Io.enter_critical_section();
            defer cs.leave();
            try wait_ready();
            try write_page(address, data);
        }

        pub fn erase_row(region: Self, address: usize) Error!void {
            try region.check(address, row_size);
            const cs = Io.enter_critical_section();
            defer cs.leave();
            try wait_ready();

            Io.set_address(address);
            try command(.erase_row);
            for (0..row_size / 4) |i| {
                if (Io.read_word(address + i * 4) != erased_word) return error.VerifyFailed;
            }
        }

        fn check(region: Self, address: usize, size: usize) Error!void {
            if (region.end > flash_size or address < region.start or
                address > region.end or size > region.end - address) return error.OutOfRegion;
            if (address % size != 0) return error.Unaligned;
        }

        fn write_page(address: usize, data: *const [page_size]u8) Error!void {
            try command(.clear_page_buffer);
            for (0..page_size / 4) |i| {
                Io.load_word(address + i * 4, @bitCast(data[i * 4 ..][0..4].*));
            }
            // DS 22.6.4.3.1. An AHB0 read acts as the memory barrier after WP.
            Io.issue(.write_page);
            _ = Io.read_word(address);
            try check_command();
        }

        fn command(cmd: Command) Error!void {
            Io.issue(cmd);
            try check_command();
        }

        fn check_command() Error!void {
            try wait_ready();
            try Io.check_status();
        }

        fn wait_ready() Error!void {
            // DS Table 37-45. Instruction fetches can stall during programming.
            for (0..100_000) |_| {
                if (Io.is_ready()) return;
            }
            return error.Timeout;
        }
    };
}

pub const Command = enum { clear_page_buffer, write_page, erase_row };

const Registers = struct {
    const regs = microzig.chip.peripherals.NVMCTRL;

    const enter_critical_section = microzig.interrupt.enter_critical_section;

    fn word_at(address: usize) *allowzero volatile u32 {
        return @ptrFromInt(address);
    }

    fn read_word(address: usize) u32 {
        return word_at(address).*;
    }

    /// Into the page buffer.
    fn load_word(address: usize, word: u32) void {
        word_at(address).* = word;
    }

    fn set_address(address: usize) void {
        // DS 22.6.4.5.1. ADDR is in halfwords.
        regs.ADDR.write(.{ .ADDR = @intCast(address / 2) });
    }

    fn issue(cmd: Command) void {
        // DS 22.8. STATUS errors and INTFLAG.ERROR are write-one-to-clear.
        regs.STATUS.write_raw(0x1c);
        regs.INTFLAG.write_raw(0x02);
        regs.CTRLA.write(.{ .CMD = switch (cmd) {
            .clear_page_buffer => .PBC,
            .write_page => .WP,
            .erase_row => .ER,
        }, .CMDEX = .KEY });
    }

    fn is_ready() bool {
        return regs.INTFLAG.read().READY != 0;
    }

    /// Of the last command.
    fn check_status() Error!void {
        const status = regs.STATUS.read();
        if (status.PROGE != 0) return error.ProgrammingError;
        if (status.LOCKE != 0) return error.LockError;
        if (status.NVME != 0) return error.NvmError;
    }
};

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
