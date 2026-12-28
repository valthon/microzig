const std = @import("std");
const mz = @import("microzig");
const sequence = @import("flash_sequence.zig");
const hal = @import("../hal.zig");
const clocks = hal.clocks;
const p = mz.chip.peripherals;
const msc = p.MSC;

// EFR32xG24 RM §§6.2, 6.3.12 and EFR32MG24 Data Sheet Table 2.1.
pub const main_start = 0x0800_0000;
pub const physical_page_size = 8192;
const transfer_max = 256;
const erased = sequence.erased;

extern const efr32_flash_storage_start: u8;
extern const efr32_flash_storage_end: u8;
extern const microzig_flash_end: u8;
extern const microzig_data_load_start: u8;
// Startup writes here. If they were const, the compiler could drop that copy.
extern var microzig_data_start: u8;
extern var microzig_data_end: u8;

pub const Error = sequence.Error;

pub fn resources() hal.ownership.Claim {
    return .{ .owner = "flash", .resources = &.{.{ .peripheral = .MSC }} };
}

pub const Budgets = struct {
    word_us: u32,
    page_us: u32,
    word_cleanup_us: u32,
    page_cleanup_us: u32,
};

pub fn image_end() usize {
    return @max(
        @intFromPtr(&microzig_flash_end),
        @intFromPtr(&microzig_data_load_start) +
            (@intFromPtr(&microzig_data_end) - @intFromPtr(&microzig_data_start)),
    );
}

/// A stationary foreground handle. Use disjoint regions for simultaneously
/// live handles and keep the backend pointer borrowed by the Store. During
/// mutations no DMA may read or write flash. Keep any enabled NMI handler
/// and its vector fetch RAM-safe (EFR32xG24 RM §6.3.12).
pub const KvFlash = struct {
    pub const Error = FlashError;
    pub const read_size = 4;
    pub const write_size = 4;
    pub const erase_size = physical_page_size / 2;

    base: usize = 0,
    size: usize = 0,
    word_budget: u32 = 0,
    page_budget: u32 = 0,
    word_cleanup: u32 = 0,
    page_cleanup: u32 = 0,

    pub fn init(physical_offset: usize, physical_size: usize, budgets: Budgets) FlashError!KvFlash {
        const low = @intFromPtr(&efr32_flash_storage_start);
        const high = @intFromPtr(&efr32_flash_storage_end);
        const size_kib = @backingInt(p.DEVINFO.MSIZE.read().FLASH);
        const page_code = @backingInt(p.DEVINFO.MEMINFO.read().FLASHPAGESIZE);
        const flash_end = main_start + @as(usize, size_kib) * 1024;
        // RM §6.4.2.3 encodes 8192 bytes as 2^(3 + 10).
        if (page_code != 3 or size_kib != 1536 or low < image_end() or
            low < main_start or high <= low or high > flash_end or
            low % physical_page_size != 0 or high % physical_page_size != 0)
            return error.InvalidGeometry;
        if (physical_offset % physical_page_size != 0 or physical_size == 0 or
            physical_size % physical_page_size != 0 or physical_offset > high - low or
            physical_size > high - low - physical_offset)
            return error.OutOfRegion;
        if (budgets.word_us == 0 or budgets.page_us == 0 or
            budgets.word_cleanup_us == 0 or budgets.page_cleanup_us == 0)
            return error.InvalidTransfer;
        const word_budget = clocks.cpu_cycle_budget(budgets.word_us) orelse return error.InvalidTransfer;
        const page_budget = clocks.cpu_cycle_budget(budgets.page_us) orelse return error.InvalidTransfer;
        const word_cleanup = clocks.cpu_cycle_budget(budgets.word_cleanup_us) orelse return error.InvalidTransfer;
        const page_cleanup = clocks.cpu_cycle_budget(budgets.page_cleanup_us) orelse return error.InvalidTransfer;
        return .{
            .base = low + physical_offset,
            .size = physical_size / 2,
            .word_budget = word_budget,
            .page_budget = page_budget,
            .word_cleanup = word_cleanup,
            .page_cleanup = page_cleanup,
        };
    }

    pub fn deinit(self: *KvFlash) void {
        self.size = 0;
    }

    fn range(self: *const KvFlash, offset: u32, len: usize, alignment: usize) FlashError!usize {
        return sequence.range(
            @intFromPtr(&efr32_flash_storage_start),
            @intFromPtr(&efr32_flash_storage_end),
            self.base,
            self.size,
            offset,
            len,
            alignment,
        );
    }

    pub fn read(self: *const KvFlash, offset: u32, dest: []u8) FlashError!void {
        if (dest.len > transfer_max) return error.InvalidTransfer;
        const address = try self.range(offset, dest.len, read_size);
        if (dest.len != 0) try require_idle(msc.STATUS.read());
        for (0..dest.len / read_size) |index| {
            std.mem.writeInt(u32, dest[index * read_size ..][0..read_size], mapped_word(address + 8 * index), .little);
        }
    }

    pub fn write(self: *const KvFlash, offset: u32, data: []const u8) FlashError!void {
        try self.write_with_limit(offset, data, null);
    }

    pub fn write_until(self: *const KvFlash, offset: u32, data: []const u8, limit: clocks.Deadline) FlashError!void {
        try self.write_with_limit(offset, data, limit);
    }

    fn write_with_limit(self: *const KvFlash, offset: u32, data: []const u8, limit: ?clocks.Deadline) FlashError!void {
        if (data.len > transfer_max) return error.InvalidTransfer;
        const address = try self.range(offset, data.len, write_size);
        if (data.len != 0) try require_idle(msc.STATUS.read());
        try sequence.program_words(Packing{}, address, data, limit, self.word_budget, self.word_cleanup);
    }

    pub fn erase(self: *const KvFlash, offset: u32) FlashError!void {
        try self.erase_with_limit(offset, null);
    }

    pub fn erase_until(self: *const KvFlash, offset: u32, limit: clocks.Deadline) FlashError!void {
        try self.erase_with_limit(offset, limit);
    }

    fn erase_with_limit(self: *const KvFlash, offset: u32, limit: ?clocks.Deadline) FlashError!void {
        const address = try self.range(offset, erase_size, erase_size);
        try sequence.erase_page(Packing{}, address, limit, self.page_budget, self.page_cleanup);
        for (0..physical_page_size / 4) |index| {
            if (mapped_word(address + 4 * index) != erased) return error.VerifyFailed;
        }
    }
};

const FlashError = Error;

inline fn require_idle(status: @TypeOf(msc.STATUS).underlying_type) error{Busy}!void {
    if (@backingInt(status.BUSY) != 0 or @backingInt(status.PENDING) != 0) return error.Busy;
}

fn mapped_word(address: usize) u32 {
    const word: *const volatile u32 = @ptrFromInt(address);
    return word.*;
}

fn locked_page(address: usize) bool {
    const page = (address - main_start) / physical_page_size;
    const locks = switch (page / 32) {
        0 => @backingInt(msc.PAGELOCK0.read().LOCKBIT),
        1 => @backingInt(msc.PAGELOCK1.read().LOCKBIT),
        2 => @backingInt(msc.PAGELOCK2.read().LOCKBIT),
        3 => @backingInt(msc.PAGELOCK3.read().LOCKBIT),
        4 => @backingInt(msc.PAGELOCK4.read().LOCKBIT),
        5 => @backingInt(msc.PAGELOCK5.read().LOCKBIT),
        else => return true,
    };
    return locks & (@as(u32, 1) << @as(u5, @truncate(page))) != 0;
}

const settles = hal.ownership.claimed(hal.options.claims, .SEMAILBOX);

/// A view for `crypto_selftest`.
pub const selftest = struct {
    /// Runs before each flash command of an image that claims the SEMAILBOX.
    pub var before_command: ?*const fn () void = null;
};

const Packing = struct {
    pub fn cycles(_: Packing) u32 {
        return clocks.cycles();
    }

    pub fn mapped(_: Packing, address: usize) u32 {
        return mapped_word(address);
    }

    pub fn page_locked(_: Packing, address: usize) bool {
        return locked_page(address);
    }

    /// No source says that a running mailbox command survives a stall of the
    /// flash. A late command has no user, so its answer does not matter. With
    /// interrupts masked, or in a handler, a running one cannot be waited for.
    pub fn settle(_: Packing, limit: ?clocks.Deadline) error{ Timeout, Busy }!void {
        if (comptime !settles) return;
        const settled = if (limit) |deadline| try hal.se.settle_until(deadline) else hal.se.settle();
        if (!settled and hal.se.command_running()) return error.Busy;
    }

    pub fn mutate(_: Packing, address: usize, operation: sequence.Operation, limit: clocks.Deadline, cleanup: u32) Error!void {
        if (comptime settles) if (selftest.before_command) |observe| observe();
        return ram_mutate(address, operation, limit, cleanup);
    }
};

// Keep the whole masked sequence, including reset, in startup-copied RAM.
noinline fn ram_mutate(address: usize, operation: sequence.Operation, limit: clocks.Deadline, cleanup: u32) linksection(".ram_text") Error!void {
    @setRuntimeSafety(false);
    return sequence.run(Controller{}, address, operation, limit, cleanup);
}

const Controller = struct {
    pub inline fn mask(_: Controller) u32 {
        return asm volatile ("mrs %[mask], primask\ncpsid i"
            : [mask] "=r" (-> u32),
            :
            : .{ .memory = true });
    }

    pub inline fn unmask(_: Controller, primask: u32) void {
        asm volatile ("msr primask, %[mask]"
            :
            : [mask] "r" (primask),
            : .{ .memory = true });
    }

    pub inline fn read_policy(_: Controller) @TypeOf(msc.WRITECTRL).underlying_type {
        return msc.WRITECTRL.read();
    }

    pub inline fn write_policy(_: Controller, policy: @TypeOf(msc.WRITECTRL).underlying_type) void {
        msc.WRITECTRL.write(policy);
    }

    pub inline fn set_lock(_: Controller, key: @FieldType(@TypeOf(msc.LOCK).underlying_type, "LOCKKEY")) void {
        msc.LOCK.write(.{ .LOCKKEY = key });
    }

    pub inline fn cache_clock_enabled(_: Controller) bool {
        return @backingInt(p.CMU.CLKEN1.read().ICACHE0) != 0;
    }

    pub inline fn cache_clock(_: Controller, comptime enable: bool) void {
        hal.write_alias_bits(&p.CMU.CLKEN1, if (enable) .set else .clear, &.{"ICACHE0"});
    }

    pub inline fn flush_cache(_: Controller) void {
        p.ICACHE0.CMD.write(hal.register_value(&p.ICACHE0.CMD, .{ .FLUSH = 1 }));
    }

    pub inline fn sync_cache(_: Controller) void {
        asm volatile ("dsb\nisb" ::: .{ .memory = true });
    }

    pub inline fn clear_flags(_: Controller) void {
        hal.write_alias_bits(&msc.IF, .clear, &.{ "ERASE", "WRITE", "WDATAOV" });
    }

    pub inline fn address(_: Controller, target: usize) void {
        msc.ADDRB.write(.{ .ADDRB = @fromBackingInt(target) });
    }

    pub inline fn status(_: Controller) sequence.Status {
        const value = msc.STATUS.read();
        return .{
            .busy = @backingInt(value.BUSY) != 0,
            .pending = @backingInt(value.PENDING) != 0,
            .invalid = @backingInt(value.INVADDR) != 0,
            .locked = @backingInt(value.LOCKED) != 0,
            .register_locked = value.REGLOCK == .LOCKED,
            .aborted = @backingInt(value.ERASEABORTED) != 0,
            .underflow = @backingInt(value.TIMEOUT) != 0,
            .ready = @backingInt(value.WREADY) != 0,
            .data_ready = @backingInt(value.WDATAREADY) != 0,
        };
    }

    pub inline fn flags(_: Controller) sequence.Flags {
        const value = msc.IF.read();
        return .{
            .write = @backingInt(value.WRITE) != 0,
            .erase = @backingInt(value.ERASE) != 0,
            .overflow = @backingInt(value.WDATAOV) != 0,
        };
    }

    pub inline fn program(_: Controller, word: u32) void {
        msc.WDATA.write(.{ .DATAW = @fromBackingInt(word) });
    }

    pub inline fn erase(_: Controller) void {
        msc.WRITECMD.write(hal.register_value(&msc.WRITECMD, .{ .ERASEPAGE = 1 }));
    }

    pub inline fn end_write(_: Controller) void {
        msc.WRITECMD.write(hal.register_value(&msc.WRITECMD, .{ .WRITEEND = 1 }));
    }

    pub inline fn abort_erase(_: Controller) void {
        msc.WRITECMD.write(hal.register_value(&msc.WRITECMD, .{ .ERASEABORT = 1 }));
    }

    pub inline fn expired(_: Controller, limit: clocks.Deadline) bool {
        return mz.cpu.peripherals.dwt.CYCCNT -% limit.start >= limit.budget;
    }

    pub inline fn cleanup_deadline(_: Controller, budget: u32) clocks.Deadline {
        return .{ .start = mz.cpu.peripherals.dwt.CYCCNT, .budget = budget };
    }

    pub inline fn reset(_: Controller) noreturn {
        // RM §12.3.11 and Cortex-M33 AIRCR.VECTKEY.
        const aircr = &mz.cpu.peripherals.scb.AIRCR;
        asm volatile ("dsb" ::: .{ .memory = true });
        aircr.write(hal.register_value(aircr, .{ .VECTKEY = 0x05fa, .SYSRESETREQ = 1 }));
        asm volatile ("dsb" ::: .{ .memory = true });
        while (true) asm volatile ("wfi");
    }
};
