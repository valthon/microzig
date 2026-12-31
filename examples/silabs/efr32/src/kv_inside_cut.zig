//! Watchdog cuts inside a page erase or a word program of `KvFlash`, for `kv_selftest`.
//!
//! WDOG0 runs on HCLK / 1024, the clock of the CPU, so that a cut falls where it is planned. The
//! reference manual lets software abort an erase or a write at any time (EFR32xG24 RM §6.3.12) and says
//! that a watchdog reset resets the MSC (§12.3.11). It does not say what the page holds then. The
//! erase acts on the page in MSC_ADDRB only (§6.3.12), here one of the storage region.
const std = @import("std");
const mz = @import("microzig");
const plan = @import("kv_cut_plan.zig");
const hal = mz.hal;
const clocks = hal.clocks;
const flash = hal.flash;
const p = mz.chip.peripherals;
const wdog = p.WDOG0;

const Flash = flash.KvFlash;
const page_words = flash.physical_page_size / @sizeOf(u32);
const reads = 8;

/// After the words that `kv_selftest` marks its cuts with.
const first_word = 6;
const record_words = @divExact(@sizeOf(plan.Record), @sizeOf(u32));

pub var record: plan.Record = .{};
var pending = false;
var started: u32 = undefined;
var limit: u32 = undefined;
var first: [page_words]u32 = undefined;
var changed: [page_words]u32 = undefined;

fn save() void {
    const words: *const [record_words]u32 = @ptrCast(&record);
    for (words, first_word..) |word, i| p.BURAM.RET[i].REG.write_raw(word);
    asm volatile ("dsb" ::: .{ .memory = true });
}

/// The state is the first word.
fn enter(state: plan.State) void {
    record.state = state;
    p.BURAM.RET[first_word].REG.write_raw(@backingInt(state));
    asm volatile ("dsb" ::: .{ .memory = true });
}

/// Words of the flash, read again each time. Data reads do not go through the cache (RM §6.5).
const Words = struct {
    address: usize,

    pub fn read(self: Words, index: usize) u32 {
        return @as(*const volatile u32, @ptrFromInt(self.address + index * @sizeOf(u32))).*;
    }
};

fn page_crc() u32 {
    return std.hash.Crc32.hash(std.mem.sliceAsBytes(&first));
}

/// Call before anything reads or writes the storage. `reached` if this boot follows a cut: then it
/// reports what the cut left and counts it. Otherwise nothing is retained.
pub fn examine(reached: bool, comptime log: anytype) void {
    if (reached) {
        const words: *[record_words]u32 = @ptrCast(&record);
        for (words, first_word..) |*word, i| word.* = p.BURAM.RET[i].REG.raw;
        if (record.state != .idle) report(log);
    } else record = .{};
    record.state = .idle;
    save();
}

fn report(comptime log: anytype) void {
    const len: usize = if (record.erase != 0) page_words else 1;
    const steady: plan.Steady = .{ .first = first[0..len], .changed = changed[0..len] };
    const words: Words = .{ .address = record.address };
    steady.start(words);
    for (1..reads) |_| steady.again(words);
    const unsteady = steady.unsteady();
    const zeros = plan.zeros_of(steady.first);
    const new = if (record.erase != 0) zeros == 0 else first[0] == record.after;
    const old = (if (record.erase != 0) page_crc() else first[0]) == record.before;
    const left = plan.content(old, new, unsteady);
    const tally = if (record.erase != 0) &record.erases else &record.programs;
    tally.add(record.state, record.before != record.after, left, unsteady);
    log("KV reset inside_cut op={s} address=0x{x} offset_us={d} state={t} left={t} zeros={d}->{d} unsteady={d}", .{
        operation_name(record.erase != 0),
        record.address,
        @divTrunc(@as(i64, record.offset) * 1_000_000, clocks.rates.cpu),
        record.state,
        left,
        record.zeros,
        zeros,
        unsteady,
    });
}

fn operation_name(erase: bool) []const u8 {
    return if (erase) "erase" else "program";
}

pub fn summary(comptime log: anytype) error{NoCutInsideErase}!void {
    for ([_]plan.Tally{ record.erases, record.programs }, [_]bool{ true, false }) |tally, erase| {
        log("KV reset inside_cuts op={s} cuts={d} running={d} old={d} new={d} partial={d} unsteady={d}", .{
            operation_name(erase), tally.cuts, tally.running, tally.old, tally.new, tally.partial, tally.unsteady,
        });
    }
    if (record.erases.running == 0) return error.NoCutInsideErase;
}

/// The next operation of `CutFlash` gets the cut.
pub fn arm() void {
    pending = true;
}

pub fn wait_for_reset() void {
    while (clocks.cycles() -% started < limit) {}
}

pub fn stop() void {
    // The operation can fail before the watchdog starts, and then its clock gate is closed.
    clocks.enable(.wdog0);
    clocks.gate_barrier();
    // No command was written that this could cut off (RM §4.2.4.4.5).
    wdog.EN.write(hal.register_value(&wdog.EN, .{}));
}

/// `KvFlash` that times its operations and cuts one of them if told so.
pub fn CutFlash(comptime mark: fn () void) type {
    return struct {
        const Self = @This();

        pub const Error = Flash.Error || error{ NotMeasured, UnexpectedTransfer };
        pub const read_size = Flash.read_size;
        pub const write_size = Flash.write_size;
        pub const erase_size = Flash.erase_size;

        flash: Flash,

        pub fn read(self: Self, offset: u32, dest: []u8) Error!void {
            try self.flash.read(offset, dest);
        }

        pub fn write(self: Self, offset: u32, data: []const u8) Error!void {
            if (data.len != write_size) return error.UnexpectedTransfer;
            const words: Words = .{ .address = self.physical(offset) };
            const before = words.read(0);
            // Only ones become zeros.
            const after = before & std.mem.readInt(u32, data[0..4], .little);
            if (!pending) {
                const start = clocks.cycles();
                try self.flash.write(offset, data);
                // The driver skips a word without zeros.
                if (after != before) record.program_cycles = plan.shortest(record.program_cycles, clocks.cycles() -% start);
                return;
            }
            if (record.program_cycles == 0) return error.NotMeasured;
            record.erase = 0;
            record.before = before;
            record.after = after;
            record.zeros = @popCount(~before);
            try start_watchdog(words.address, plan.program_offset(record.programs.cuts, record.program_cycles));
            try self.flash.write(offset, data);
            enter(.returned);
        }

        pub fn erase(self: Self, offset: u32) Error!void {
            const words: Words = .{ .address = self.physical(offset) };
            const steady: plan.Steady = .{ .first = &first, .changed = &changed };
            const reading = clocks.cycles();
            steady.start(words);
            const read_cycles = clocks.cycles() -% reading;
            if (!pending) {
                const start = clocks.cycles();
                try self.flash.erase(offset);
                // `KvFlash` reads the page back after the erase.
                const cycles = clocks.cycles() -% start -| read_cycles;
                record.erase_cycles = plan.shortest(record.erase_cycles, cycles);
                return;
            }
            if (record.erase_cycles == 0) return error.NotMeasured;
            record.erase = 1;
            record.before = page_crc();
            record.zeros = plan.zeros_of(&first);
            @memset(&first, 0xffff_ffff);
            record.after = page_crc();
            try start_watchdog(words.address, plan.erase_offset(record.erases.cuts, record.erase_cycles));
            try self.flash.erase(offset);
            enter(.returned);
        }

        fn physical(self: Self, offset: u32) usize {
            return self.flash.base + 2 * @as(usize, offset);
        }

        /// Returns when the operation is due.
        fn start_watchdog(address: usize, offset: i32) error{NotMeasured}!void {
            pending = false;
            const period = plan.period(offset) orelse return error.NotMeasured;
            record.address = @intCast(address);
            record.offset = offset;
            record.state = .waiting;
            save();
            mark();
            clocks.enable(.wdog0);
            clocks.gate_barrier();
            p.CMU.WDOG0CLKCTRL.write(.{ .CLKSEL = .HCLKDIV1024 });
            wdog.IEN.write(hal.register_value(&wdog.IEN, .{}));
            // This clock stops below EM1 (RM §26.3.1).
            wdog.CFG.write(hal.register_value(&wdog.CFG, .{ .EM1RUN = .ENABLE, .PERSEL = period.selection }));
            limit = period.cycles + 2 * plan.latest;
            started = clocks.cycles();
            wdog.EN.write(hal.register_value(&wdog.EN, .{ .EN = 1 }));
            while (clocks.cycles() -% started < period.lead) {}
            enter(.running);
        }
    };
}
