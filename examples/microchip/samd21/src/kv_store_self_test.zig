//! Lets the watchdog reset the chip while the key-value store programs and erases the internal flash, and checks after
//! each reset that no value is lost and that the answers stay as they are. The progress is in RAM that outlives a reset.
//! See README.md for the checks and the record, and docs/design/kv-store.md for the store.
const std = @import("std");
const microzig = @import("microzig");
const options = @import("self_test_options");
const self_test = @import("self_test.zig");
const crash_report = @import("crash_report.zig");
const usb_console = @import("usb_console.zig");
const hal = microzig.hal;
const watchdog = hal.watchdog;
const nvm = microzig.chip.peripherals.NVMCTRL;

pub const panic = self_test.panic;
pub const std_options = microzig.std_options(.{});
pub const microzig_options: microzig.Options = .{
    .interrupts = .{ .USB = self_test.usb_interrupt },
    .hal = .{ .clock = self_test.clock },
};
comptime {
    _ = microzig.export_startup();
}

const name = "kv_store_self_test";

const Check = enum(u5) {
    operations,
    reset_time,
    page_control,
    row_control,
    page_cuts,
    sector_cuts,
    repair_control,
    values,
    wear,
};

/// Where the test is, for the record of a hang.
const Step = enum(u32) {
    startup,
    console,
    operations,
    // Each of these is a series of resets.
    reset_time,
    page_control,
    row_control,
    store,
    commit,
    // After the last one.
    last_values,
    record,
    blink,
};

const Failure = enum(u32) {
    none,
    /// `detail` is an index in `errors`.
    store_error,
    /// A reset that the test did not cause. `detail` is RCAUSE.
    wrong_cause,
    /// The watchdog has reset the chip, and the RAM does not say why.
    progress_lost,
    no_reset,
    watchdog_error,
    /// The control row does not take a page write or an erase. `detail` is an index in `errors`.
    flash_error,
    /// No operation came that the next reset is for.
    no_target,
    /// `detail` is the key in the lower half and what was found: 0 no value, 1 another one.
    value_lost,
    /// As above, for the key in work, which is neither at its old nor at its new value.
    value_torn,
    /// As above. The store had returned the new value before the reset.
    value_forgotten,
    /// `detail` is the sector.
    worn,
    /// As for `value_lost`, but the key has the other one of the two values that a reset had left open.
    value_unsettled,
    /// `detail` is the row.
    too_many_writes,
};

const magic = 0x3132_564b; // "KV21"

const reset_time_count = 5;
const page_cut_count = 120;
const sector_cut_count = 60;
const store_cut_count = page_cut_count + sector_cut_count;
/// Of each kind of operation of the store. A fault that shows in one of seven of them stays hidden in less than 5 % of
/// the runs: (6/7)^20.
const least_partial_cuts = 20;
/// Of the resets that left bits that did not read the same each time.
const least_undecided_cuts = 10;

/// The resets at commit units go on until this many of them have shown both answers without the repair.
const least_flips = 4;
const least_commit_cuts = 60;
const most_commit_cuts = 360;
/// After each of them, without the repair and with it.
const starts_after_commit_cut = 16;
/// After one whose commit unit was complete in some reads, but not in all. Few reads may be of one kind.
const starts_after_mixed_reads = 128;

/// What a reset is for. In a control, an operation on the row outside the store. There an erase takes one row.
const Kind = enum(u8) { page_write, sector_erase, commit };

/// Of the resets that were meant for one kind of operation. `inside` came while the driver was at work on one, and left
/// nothing, a part or all of it in the flash.
const Cuts = extern struct {
    inside: u16 = 0,
    nothing: u16 = 0,
    part: u16 = 0,
    all: u16 = 0,
    /// How many left bits that did not read the same each time, and the most bits of one.
    undecided: u16 = 0,
    most_undecided_bits: u16 = 0,
};

/// The moments of a reset, in CPU cycles from the start of the driver's call, between which it leaves a part of the
/// operation.
const Window = extern struct {
    /// The last one that left nothing.
    nothing: i32 = 0,
    /// The first one that left all of it.
    all: i32 = 0,
};

/// How a control went.
const Control = extern struct {
    resets: u8 = 0,
    /// Resets inside the operation that left a part of it.
    parts: u8 = 0,
    /// Resets that came before the operation or after it.
    misses: u8 = 0,
    /// The first resets, which searched for the window.
    searches: u8 = 0,
};

const Record = extern struct {
    magic: u32 = magic,
    version: u32 = 4,
    pass: u32 = 0,
    fail: u32 = 0,
    nominal_hz: u32 = hal.clocks.main_hz,
    /// `RCAUSE` at the start of the test.
    first_cause: u32 = 0,
    /// The supply monitor, and the wait states of the flash.
    bod33: u32 = 0,
    nvm_ctrlb: u32 = 0,
    /// CPU cycles of the driver's page write without its checks, and of its row erase.
    page_cycles: u32 = 0,
    row_cycles: u32 = 0,
    /// From the start of the watchdog to the reset, the shortest and the longest of those that `reset_cycles` has.
    reset_us: [2]u16 = .{ 0xffff, 0 },
    /// In the order of `Kind`, as the next ones. Bits that an operation without a reset has changed.
    undisturbed_bits: [2]u16 = @splat(0),
    /// Bits of the control row that did not read the same each time after a reset.
    unstable_bits: [2]u16 = @splat(0),
    windows: [2]Window = @splat(.{}),
    controls: [2]Control = @splat(.{}),
    /// The earliest and the latest moment that `Sweep` has chosen for a page write of the store, as in `Window`.
    first_aim: i32 = std.math.maxInt(i32),
    last_aim: i32 = std.math.minInt(i32),
    resets: u16 = 0,
    /// All changes of the store.
    changes: u16 = 0,
    cuts: [3]Cuts = @splat(.{}),
    /// What the key in work read after a reset.
    old_values: u16 = 0,
    new_values: u16 = 0,
    /// Resets after the store had returned.
    returned: u16 = 0,
    /// Resets inside an operation without a finished change since the one before.
    second_cuts: u16 = 0,
    /// Cuts in a commit unit after which starts without the repair gave both answers.
    flips: u16 = 0,
    /// Starts after those cuts.
    unrepaired_starts: u16 = 0,
    repaired_starts: u16 = 0,
    /// Page writes to a row of the store between two complete erases.
    most_writes: u16 = 0,
    /// Erases of each sector, and of the control row.
    erases: [4]u16 = @splat(0),
    /// Bytes below the caller of the store.
    stack_init: u16 = 0,
    stack_store: u16 = 0,
    /// `init` that has nothing to repair, and the longest one after a reset.
    init_us: u16 = 0,
    longest_init_us: u32 align(2) = 0,
    /// A change without a compaction, and the longest one.
    store_us: u16 = 0,
    longest_store_us: u32 align(2) = 0,
    failure: Failure = .none,
    failure_detail: u32 = 0,
    /// `DSU.DID`, with the revision of the chip.
    device_id: u32 = 0,
    /// As `reset_us`, in a start in which the image was on USB.
    reset_after_usb_us: u16 = 0,
    /// Resets after a time on USB, with nothing at work.
    idle_resets: u16 = 0,
    /// Cuts in a commit unit after which it was complete in some reads and not in others.
    mixed_commits: u16 = 0,
    reserved0: u16 = 0,
    reserved: [1]u32 = @splat(0),
    checksum: u32 = 0,

    comptime {
        if (@sizeOf(Record) != 3 * hal.flash.page_size) @compileError("three pages");
    }
};

// The flash that the test wears, above everything the linker places.

const region: hal.flash.Region = .{ .start = options.store_start, .end = options.store_end };
const InternalFlash = hal.drivers.InternalFlash(region);
const page_size = InternalFlash.write_size;
const row_size = hal.flash.row_size;
const sector_size = InternalFlash.erase_size;
const store_size = options.store_end - options.store_start;
const sector_count = store_size / sector_size;
const control: hal.flash.Region = .{ .start = options.control_row, .end = options.control_row + row_size };

comptime {
    std.debug.assert(control.start >= region.end and control.end <= self_test.row);
}

/// Two percent of the 25,000 cycles in DS Table 37-43. The test ends before a sector gets there.
const erase_limit = 500;
/// DS 37.12, for each row between two erases.
const write_limit = 8;

// The changes of the store.

/// Only the first four change. The others are what a compaction copies.
const Key = enum(u8) { a, b, c, d, still_0, still_1, still_2 };
const still_keys = [_]Key{ .still_0, .still_1, .still_2 };
const keys = std.enums.values(Key);
const max_value_len = 118;
const Store = microzig.drivers.kv_store.Store(WatchedFlash, Key, .{
    .sector_count = sector_count,
    .max_value_len = max_value_len,
});

/// Which value a key has. Zero for none.
const Version = u16;

const Change = extern struct {
    key: Key,
    is_returned: bool = false,
    version: Version,
};

/// Every seventh one removes its key.
fn change_of(index: u16) Change {
    return .{
        .key = @fromBackingInt(@as(u8, @intCast(index % 4))),
        .version = if (index % 7 == 6) 0 else index + 1,
    };
}

fn value_of(key: Key, version: Version, buffer: *[max_value_len]u8) []const u8 {
    var prng: std.Random.SplitMix64 = .init(@as(u32, version) << 8 | @backingInt(key));
    const value = buffer[0 .. 1 + @as(usize, @truncate(prng.next() >> 32)) % max_value_len];
    for (value) |*byte| byte.* = @truncate(prng.next());
    return value;
}

const errors = [_]anyerror{
    error.TransferTooLarge, error.OutOfRegion,      error.Unaligned, error.NotErased,
    error.Timeout,          error.ProgrammingError, error.LockError, error.NvmError,
    error.VerifyFailed,     error.Corrupt,          error.NotOpen,   error.FormatMismatch,
    error.EmptyValue,       error.ValueTooLong,     error.NoSpace,   error.BufferTooSmall,
};

fn number_of(err: anyerror) u32 {
    return for (errors, 1..) |known, number| {
        if (known == err) break @intCast(number);
    } else 0;
}

// What outlives a reset.

const State = extern struct {
    magic: u32 = valid,
    record: Record = .{},
    stage: Stage = .reset_time,
    /// The next reset only ends a start that has been on USB.
    is_idle: bool = false,
    /// Of the next reset in its stage.
    index: u16 = 0,
    reset_cycles: [reset_time_count]u32 = @splat(0),
    search: Search = .{},
    /// Of the control that runs, and then of the page writes of the store.
    sweep: Sweep = .{},
    edge: Edge = .{},
    contents: [keys.len]Version = @splat(0),
    /// What a key could also read after the reset that came while it was in work. The same as `contents` for the others.
    others: [keys.len]Version = @splat(0),
    /// The key in work, until its value has been read after a reset.
    has_pending: bool = false,
    /// A change has finished since the last reset inside an operation.
    is_first_cut: bool = true,
    /// The last reset came in the commit unit of the key in work. How many starts there are after it.
    is_commit_cut: bool = false,
    starts: u8 = 0,
    pending: Change = .{ .key = .a, .version = 0 },
    checksum: u32 = 0,

    const valid = 0x5453_564b; // "KVST"

    fn crc(saved: *const State) u32 {
        return std.hash.Crc32.hash(std.mem.asBytes(saved)[0..@offsetOf(State, "checksum")]);
    }
};

/// What the CPU did when the reset came. Written while a reset is due, so apart from the checksum.
const Moment = extern struct {
    /// `waiting` is before the target, and `other` is after it.
    operation: enum(u8) { none, waiting, target, other },
    is_returned: bool,
    address: u32,
    size: u32,
    /// Checksums of the target.
    before: u32,
    after: u32,
    waited_cycles: u32,
};

const Progress = extern struct {
    state: State,
    moment: Moment,
    /// Of `fail`, for the case that a reset which is due comes before its record is in flash.
    failure: Failure,
    failure_detail: u32,
    erases: [sector_count + 1]u16,
    /// Of each row of the store, since its last complete erase.
    writes: [store_size / row_size]u8,

    comptime {
        std.debug.assert(@sizeOf(Progress) <= options.store_progress_size);
    }
};

/// In RAM that the linker leaves out.
const progress: *volatile Progress = @ptrFromInt(options.store_progress_address);

var state: State = .{};
const record = &state.record;
var is_resumed = false;

/// Never while a reset is due.
fn save() void {
    state.checksum = state.crc();
    progress.state = state;
    progress.moment = std.mem.zeroes(Moment);
    progress.failure = .none;
}

/// Takes the progress of the last run. After power-up the RAM holds anything.
fn take_progress() void {
    const saved = progress.state;
    progress.state.magic = 0;
    if (saved.magic != State.valid or saved.checksum != saved.crc()) return;
    // The next start stores the hang or the panic instead.
    if (crash_report.crashed()) return;
    state = saved;
    is_resumed = true;
}

pub fn init() void {
    take_progress();
    // The host would lose a console with each reset. `open_window` has one now and then.
    self_test.init(.{ .name = name, .magic = magic, .console = .off });
}

pub fn main() void {
    if (is_resumed) {
        const cause = microzig.chip.peripherals.PM.RCAUSE.raw;
        if (progress.failure != .none) fail(progress.failure, progress.failure_detail);
        if (hal.reset.cause() != .watchdog) fail(.wrong_cause, cause);
        judge();
        record.resets += 1;
        if (record.resets % resets_between_windows == 0) {
            open_window();
            reset_idle();
        }
    } else {
        progress.erases = @splat(0);
        progress.writes = @splat(0);
        self_test.region.erase_row(self_test.row) catch {};
        record.first_cause = microzig.chip.peripherals.PM.RCAUSE.raw;
        // Without this, a RAM that does not outlive a reset would let the test start again and again.
        if (hal.reset.cause() == .watchdog) fail(.progress_lost, 0);
        open_window();
        self_test.enter(Step.operations);
        check_operations();
    }
    switch (state.stage) {
        .reset_time => {
            self_test.enter(Step.reset_time);
            save();
            store_time_until_reset(start_watchdog());
        },
        .page_control => {
            self_test.enter(Step.page_control);
            cut_control(.page_write);
        },
        .row_control => {
            self_test.enter(Step.row_control);
            cut_control(.sector_erase);
        },
        .store => {
            self_test.enter(Step.store);
            // Every other reset comes without a finished change since the one before. So there are never three of them.
            cut_store(cut_of(state.index), if (state.index % 2 == 1) 0 else 1 + state.index / 2 % 2);
        },
        .commit => {
            self_test.enter(Step.commit);
            if (state.is_commit_cut) start_without_repair();
            cut_store(.{ .kind = .commit, .skip = 0, .aim = state.edge.aim }, 1);
        },
        .end => {
            self_test.enter(Step.last_values);
            if (state.is_commit_cut) start_without_repair();
            check_last_values();
            finish();
        },
    }
}

const Stage = enum(u8) { reset_time, page_control, row_control, store, commit, end };

fn next_stage() void {
    state.stage = @fromBackingInt(@backingInt(state.stage) + 1);
    state.index = 0;
}

/// So that the host can end the test.
fn open_window() void {
    self_test.enter(Step.console);
    usb_console.start(name, .live);
    hal.time.sleep_ms(5_000);
    usb_console.stop();
}

const resets_between_windows = 100;

/// The frames of the host set the pace of the CPU clock until the next reset, and a moment that is counted in its cycles
/// comes at another time. So no such start aims at anything.
fn reset_idle() noreturn {
    state.is_idle = true;
    save();
    store_time_until_reset(start_watchdog());
}

fn mark(check: Check, passed: bool) void {
    self_test.mark(record, check, passed);
}

fn finish() noreturn {
    record.erases = progress.erases;
    const most = std.mem.max(u16, &record.erases);
    mark(.wear, most <= erase_limit and record.failure != .worn and record.failure != .too_many_writes);
    progress.state.magic = 0;
    progress.failure = .none;
    self_test.finish(Step, record, self_test.all_checks(Check), true);
}

/// Ends the test. The next reset would have no meaning.
fn fail(failure: Failure, detail: u32) noreturn {
    progress.failure_detail = detail;
    progress.failure = failure;
    // The one that runs may be about to reset the chip. The next start then ends here.
    crash_report.restart();
    record.failure = failure;
    record.failure_detail = detail;
    mark(switch (failure) {
        .none => unreachable,
        .flash_error => .operations,
        .progress_lost, .no_reset, .wrong_cause, .watchdog_error => .reset_time,
        .worn, .too_many_writes => .wear,
        .store_error, .no_target, .value_lost, .value_torn, .value_forgotten, .value_unsettled => .values,
    }, false);
    finish();
}

// The reset.

/// The one that crash_report.zig has locked. Nominally a cycle takes a millisecond.
const clock: watchdog.Clock = .{ .generator = .GCLK5, .divider = 32, .lock = true };

/// Longer than an erase of eight rows, which takes up to 48 ms.
const period: watchdog.Period = .@"64";

/// uf2-samdx1 inc/uf2.h, DBL_TAP_PTR and DBL_TAP_MAGIC_QUICK_BOOT. The bootloader then starts the image without its wait for
/// a second press of the button. One that does not know the value only takes longer.
const boot_flag: *volatile u32 = @ptrFromInt(0x2000_7ffc);
const boots_at_once = 0xf026_69ef;

/// The start returns at an edge of the watchdog's clock, so the time until the reset hardly changes.
fn start_watchdog() u64 {
    watchdog.start(.{ .clock = clock, .period = period }) catch fail(.watchdog_error, 0);
    const start = hal.time.get_ticks();
    crash_report.expect_reset();
    boot_flag.* = boots_at_once;
    return start;
}

fn store_time_until_reset(start: u64) noreturn {
    var timeout: hal.time.Timeout = .init(200_000);
    while (!timeout.expired()) progress.moment.waited_cycles = @truncate(hal.time.get_ticks() - start);
    fail(.no_reset, 0);
}

fn await_reset() noreturn {
    hal.time.sleep_ms(200);
    fail(.no_reset, 0);
}

/// Waits until the reset is `aim` CPU cycles away, by the median of the times that were measured.
fn wait_for_moment(start: u64, aim: i32) void {
    var cycles = state.reset_cycles;
    std.sort.insertion(u32, &cycles, {}, std.sort.asc(u32));
    const at = @as(i32, @intCast(cycles[reset_time_count / 2])) - aim;
    while (hal.time.get_ticks() - start < @as(u32, @intCast(@max(at, 0)))) {}
}

/// After a reset, before anything else reads or writes the flash.
fn judge() void {
    const moment = progress.moment;
    for (&progress.writes) |*writes| record.most_writes = @max(record.most_writes, writes.*);
    if (state.is_idle) {
        state.is_idle = false;
        record.idle_resets += 1;
        return;
    }
    switch (state.stage) {
        .reset_time => {
            const waited = moment.waited_cycles;
            const times = comptime watchdog.times(.{ .clock = clock, .period = period });
            if (moment.operation != .none or waited < times.feed_before_us * hal.clocks.min_hz / 1_000_000 or
                waited > times.resets_by_us * hal.clocks.max_hz / 1_000_000) fail(.no_reset, waited);
            const time_us = to_us(u16, waited);
            // The first start was on USB.
            if (state.index == 0) {
                record.reset_after_usb_us = time_us;
            } else {
                record.reset_us = .{ @min(record.reset_us[0], time_us), @max(record.reset_us[1], time_us) };
                state.reset_cycles[state.index - 1] = waited;
            }
            state.index += 1;
            if (state.index <= reset_time_count) return;
            mark(.reset_time, true);
            next_stage();
            state.search = .init(.page_write);
        },
        .page_control => judge_control(moment, .page_write),
        .row_control => judge_control(moment, .sector_erase),
        .store => {
            const cut = cut_of(state.index);
            const outcome = judge_store(moment, cut.kind);
            if (cut.is_swept) {
                record.first_aim = @min(record.first_aim, state.sweep.aim);
                record.last_aim = @max(record.last_aim, state.sweep.aim);
                state.sweep.next(outcome);
            }
            state.index += 1;
            if (state.index < store_cut_count) return;
            next_stage();
            state.edge = .{ .aim = record.windows[@backingInt(Kind.page_write)].all };
        },
        .commit => {
            const outcome = judge_store(moment, .commit);
            state.is_commit_cut = state.has_pending and moment.operation == .target;
            state.starts = starts_after_commit_cut;
            if (state.is_commit_cut and reads_both_ways(moment.address)) {
                record.mixed_commits += 1;
                state.starts = starts_after_mixed_reads;
            }
            state.edge.next(switch (outcome) {
                .nothing => std.math.maxInt(u32),
                .all => 0,
                .part => missing_commit_bits(moment.address),
            });
            state.index += 1;
            const is_enough = state.index >= least_commit_cuts and record.flips >= least_flips;
            if (is_enough or state.index == most_commit_cuts) next_stage();
        },
        .end => unreachable,
    }
}

/// What a reset has left of an operation.
const Outcome = enum { nothing, part, all };

fn judge_store(moment: Moment, kind: Kind) Outcome {
    if (state.has_pending and moment.is_returned) state.pending.is_returned = true;
    switch (moment.operation) {
        .none, .waiting => return .nothing,
        .other => return .all,
        .target => {},
    }
    if (!state.is_first_cut) record.second_cuts += 1;
    state.is_first_cut = false;

    const flash = look_at(moment.address, moment.size);
    const outcome: Outcome = if (flash.undecided_bits != 0)
        .part
    else if (flash.checksum == moment.after)
        .all
    else if (flash.checksum == moment.before)
        .nothing
    else
        .part;
    const cuts = &record.cuts[@backingInt(kind)];
    cuts.inside += 1;
    switch (outcome) {
        .nothing => cuts.nothing += 1,
        .part => cuts.part += 1,
        .all => cuts.all += 1,
    }
    if (flash.undecided_bits != 0) cuts.undecided += 1;
    cuts.most_undecided_bits = @max(cuts.most_undecided_bits, flash.undecided_bits);
    return outcome;
}

// Reads of the flash as it is.

const Look = struct { undecided_bits: u16, checksum: u32 };

/// DS 22.6.7 and 22.8.2: `hal.init` turns the cache on, and then a repeated read tells nothing. The store reads with the
/// cache, as in a program.
fn set_cache(is_on: bool) void {
    nvm.CTRLB.modify(.{ .CACHEDIS = @intFromBool(!is_on) });
}

const Reads = struct { always_one: u32 = 0xffff_ffff, always_zero: u32 = 0xffff_ffff, first: u32 };

/// Call it without the cache. A bit that differs in one of 16 reads shows in 98 % of the calls.
fn read_many(address: usize) Reads {
    const word: *const volatile u32 = @ptrFromInt(address);
    var reads: Reads = .{ .first = word.* };
    for (0..64) |_| {
        const value = word.*;
        reads.always_one &= value;
        reads.always_zero &= ~value;
    }
    return reads;
}

fn look_at(address: usize, size: usize) Look {
    set_cache(false);
    defer set_cache(true);
    var undecided_bits: u16 = 0;
    var crc: std.hash.Crc32 = .init();
    for (0..size / 4) |i| {
        const reads = read_many(address + i * 4);
        undecided_bits += @popCount(~(reads.always_one | reads.always_zero));
        crc.update(std.mem.asBytes(&reads.first));
    }
    return .{ .undecided_bits = undecided_bits, .checksum = crc.final() };
}

// Where to aim. The chip changes the bits in a short part of the driver's call, and the reset does not come at the same
// time after each start.

/// Finds the window of a kind of operation: a reset before it and one after it, wherever these are, then its start, then
/// its end. A reset that misses the driver's call tells the direction like any other. All in CPU cycles, as in `Window`.
const Search = extern struct {
    phase: enum(u8) { before, after, start, end, done } = .before,
    /// How far the next step outside goes.
    reach: i32 = 0,
    precision: i32 = 0,
    /// The earliest reset that has left something.
    something: i32 = 0,
    /// The latest reset that has not left all.
    not_all: i32 = 0,

    /// Begins at the start and at the end of the driver's call.
    fn init(kind: Kind) Search {
        const cycles: i32 = @intCast(if (kind == .page_write) record.page_cycles else record.row_cycles);
        record.windows[@backingInt(kind)] = .{ .all = cycles };
        return .{ .reach = @divTrunc(cycles, 2), .precision = @divTrunc(cycles, 32), .something = cycles };
    }

    fn aim(search: Search, window: Window) i32 {
        return switch (search.phase) {
            .before => window.nothing,
            .after => window.all,
            .start => @divTrunc(window.nothing + search.something, 2),
            .end => @divTrunc(search.not_all + window.all, 2),
            .done => unreachable,
        };
    }

    fn take(search: *Search, window: *Window, outcome: Outcome) void {
        const at = search.aim(window.*);
        switch (search.phase) {
            .before => if (outcome == .nothing) {
                search.phase = .after;
            } else {
                search.something = at;
                window.nothing -= search.reach;
                search.reach *= 2;
            },
            .after => if (outcome == .all) {
                search.phase = .start;
                search.something = @min(search.something, window.all);
            } else {
                window.all += search.reach;
                if (outcome == .nothing) {
                    // The window starts after this moment, so the search for its start has to go on up to the next one.
                    window.nothing = at;
                    search.something = window.all;
                }
                search.reach *= 2;
            },
            .start => {
                if (outcome == .nothing) window.nothing = at else search.something = at;
                if (outcome == .all) window.all = at;
                if (search.something - window.nothing > search.precision) return;
                search.phase = .end;
                search.not_all = window.nothing;
            },
            .end => if (outcome == .all) {
                window.all = at;
            } else {
                search.not_all = at;
            },
            .done => unreachable,
        }
        if (search.phase == .end and window.all - search.not_all <= search.precision) search.phase = .done;
    }
};

/// Goes through the window from end to end and back, by what each reset has left. So it follows a watchdog that gets
/// faster or slower as the chip warms up.
const Sweep = extern struct {
    aim: i32 = 0,
    /// Below zero on the way back.
    step: i32 = 0,

    /// Three microseconds. The search can find a window that is narrower than the real one, and a smaller step would not keep
    /// up with the watchdog.
    const least_step: i32 = 3 * hal.clocks.main_hz / 1_000_000;

    fn init(window: Window) Sweep {
        const width = window.all - window.nothing;
        return .{ .aim = window.nothing + @divTrunc(width, 2), .step = @max(@divTrunc(width, 6), least_step) };
    }

    fn next(sweep: *Sweep, outcome: Outcome) void {
        sweep.step = switch (outcome) {
            .nothing => @intCast(@abs(sweep.step)),
            .part => sweep.step,
            .all => -@as(i32, @intCast(@abs(sweep.step))),
        };
        sweep.aim += sweep.step;
    }
};

/// Stays at the moment at which the last bit of a page is open. There a start can read the page as complete, and the next
/// one can not.
const Edge = extern struct {
    aim: i32 = 0,

    const step: i32 = 3 * hal.clocks.main_hz / 4_000_000;
    const longest_step = 10 * step;

    /// `missing` bits did not read as programmed each time.
    fn next(edge: *Edge, missing: u32) void {
        // One bit is what it looks for. The more there are, the further away is the end of the program.
        edge.aim += if (missing == 0) -step else @min(step * std.math.log2_int(u32, missing), longest_step);
    }
};

// The controls: resets in page writes and in row erases, in a row that the store does not use. They show that a reset stops
// the operation, and find the moments for the resets of the store. Without a stop these would prove nothing.

/// Only a reset that has stopped the chip at work leaves a part. One that has left nothing can also have come before the
/// driver's command.
const control_parts = 2;
const max_control_resets = 40;

fn cut_control(kind: Kind) void {
    prepare_control(if (kind == .page_write) 0 else 4) catch |err| fail(.flash_error, number_of(err));
    save();
    progress.moment.operation = .waiting;
    const start = start_watchdog();
    wait_for_moment(start, if (state.search.phase == .done) state.sweep.aim else state.search.aim(record.windows[@backingInt(kind)]));
    progress.moment.operation = .target;
    (if (kind == .page_write) program_control(0) else erase_control()) catch {};
    progress.moment.operation = .other;
    await_reset();
}

fn judge_control(moment: Moment, kind: Kind) void {
    const number = @backingInt(kind);
    const result = &record.controls[number];
    const count = count_control_bits(kind);
    const outcome: Outcome = if (count == 0) .nothing else if (count == bits_of(kind)) .all else .part;
    if (moment.operation != .target) {
        result.misses += 1;
    } else if (outcome == .part) result.parts += 1;
    state.index += 1;
    if (state.search.phase != .done) {
        state.search.take(&record.windows[number], outcome);
        result.searches = @intCast(state.index);
        if (state.search.phase == .done) state.sweep = .init(record.windows[number]);
    } else state.sweep.next(outcome);
    if (state.index < max_control_resets and (state.search.phase != .done or result.parts < control_parts)) return;
    result.resets = @intCast(state.index);
    mark(switch (kind) {
        .page_write => .page_control,
        .sector_erase => .row_control,
        .commit => unreachable,
    }, state.search.phase == .done and result.parts >= control_parts and record.undisturbed_bits[number] == bits_of(kind));
    next_stage();
    if (kind == .page_write) state.search = .init(.sector_erase) else state.sweep = .init(record.windows[@backingInt(Kind.page_write)]);
}

/// Erases the control row and programs its first `pages` to zeros.
fn prepare_control(pages: usize) hal.flash.Error!void {
    try erase_control();
    for (0..pages) |page| try program_control(page);
}

fn erase_control() hal.flash.Error!void {
    count_erase(sector_count);
    try control.erase_row(control.start);
}

fn count_erase(index: usize) void {
    if (progress.erases[index] == erase_limit) fail(.worn, index);
    progress.erases[index] += 1;
}

/// As the store's adapter does it.
fn program_control(page: usize) hal.flash.Error!void {
    try control.program_page_over(control.start + page * page_size, &@splat(0));
}

/// What a whole operation changes in the control row.
fn bits_of(kind: Kind) u16 {
    return 8 * @as(u16, if (kind == .page_write) page_size else row_size);
}

/// Bits that read as the operation leaves them, zeros in a page and ones in a row, at each read.
fn count_control_bits(kind: Kind) u16 {
    set_cache(false);
    defer set_cache(true);
    var count: u16 = 0;
    for (0..bits_of(kind) / 32) |i| {
        const reads = read_many(control.start + i * 4);
        record.unstable_bits[@backingInt(kind)] +|= @popCount(~(reads.always_one | reads.always_zero));
        count += @popCount(if (kind == .page_write) reads.always_zero else reads.always_one);
    }
    return count;
}

fn checksum_of(address: usize, size: usize) u32 {
    return std.hash.Crc32.hash(@as([*]const u8, @ptrFromInt(address))[0..size]);
}

// The store.

/// The operation of the store that a reset is for: the one after `skip` of its kind.
const Cut = struct {
    kind: Kind,
    /// Counts from the page that begins a new sector, so from the start of a compaction.
    in_compaction: bool = false,
    skip: usize,
    /// When the reset has to come, in CPU cycles from the start of the operation.
    aim: i32,
    /// `aim` comes from `state.sweep`.
    is_swept: bool = false,
};

/// Three of four operations are cut in the window. The others from before the operation to after its end.
fn cut_of(index: usize) Cut {
    const count = index / 3;
    const is_swept = count % 4 != 3;
    // The marker, the copies, the slots, and the item that did not fit before.
    const in_compaction = index % 3 == 1;
    if (index % 3 != 2) return .{
        .kind = .page_write,
        .in_compaction = in_compaction,
        .skip = count % @as(usize, if (in_compaction) 13 else 5),
        .aim = if (is_swept) state.sweep.aim else part_of(record.page_cycles, (count / 4 * 2 + index % 3) * 5 % 21 * 4),
        .is_swept = is_swept,
    };
    const rows = sector_size / row_size;
    const window = record.windows[@backingInt(Kind.sector_erase)];
    return .{
        .kind = .sector_erase,
        .skip = count % 2,
        .aim = if (is_swept)
            @as(i32, @intCast(count * 3 % rows * record.row_cycles)) + window.nothing + @divTrunc((window.all - window.nothing) * @as(i32, @intCast(count * 5 % 9)), 8)
        else
            part_of(record.row_cycles * rows, count * 29 % 80),
    };
}

/// `part` 64ths of `cycles`, less eight.
fn part_of(cycles: u32, part: usize) i32 {
    return @as(i32, @intCast(cycles / 64)) * (@as(i32, @intCast(part)) - 8);
}

var next_cut: ?Cut = null;
var is_reset_due = false;

/// The adapter, with a reset at a moment of one of its operations.
const WatchedFlash = struct {
    pub const Error = InternalFlash.Error;
    pub const write_size = InternalFlash.write_size;
    pub const read_size = InternalFlash.read_size;
    pub const erase_size = InternalFlash.erase_size;
    /// The test takes the supply as good, and leaves the brown-out detector as it finds it.
    const flash = InternalFlash.init(.{ .supply_guard = .elsewhere }) catch unreachable;
    const erased_checksum = blk: {
        @setEvalBranchQuota(10_000);
        break :blk std.hash.Crc32.hash(&@as([erase_size]u8, @splat(0xff)));
    };
    var is_after_commit = false;

    /// Writes and erases do not reach the flash. So a start decides as always, and leaves everything as undecided as it was.
    in_ram: bool = false,

    pub fn read(watched: WatchedFlash, offset: u32, dest: []u8) Error!void {
        if (!watched.in_ram) return flash.read(offset, dest);
        var done: usize = 0;
        while (done < dest.len) {
            const at = offset + done;
            const len = @min(dest.len - done, page_size - at % page_size);
            if (Copy.pages_used.isSet(at / page_size)) {
                @memcpy(dest[done..][0..len], Copy.bytes[at..][0..len]);
            } else try flash.read(@intCast(at), dest[done..][0..len]);
            done += len;
        }
    }

    pub fn write(watched: WatchedFlash, offset: u32, bytes: []const u8) Error!void {
        std.debug.assert(bytes.len == page_size);
        if (watched.in_ram) {
            var page: [page_size]u8 = undefined;
            try watched.read(offset, &page);
            for (Copy.bytes[offset..][0..page_size], page, bytes) |*to, old, new| to.* = old & new;
            Copy.pages_used.set(offset / page_size);
            return;
        }
        const row = offset / row_size;
        if (progress.writes[row] == write_limit) fail(.too_many_writes, row);
        progress.writes[row] += 1;
        // Of the two of an item, the first one makes it valid.
        const is_commit = !is_after_commit and std.mem.eql(u8, bytes, &commit_unit);
        is_after_commit = is_commit;
        begin(if (is_commit) .commit else .page_write, offset, std.hash.Crc32.hash(bytes));
        defer progress.moment.operation = .other;
        try flash.write(offset, bytes);
    }

    pub fn erase(watched: WatchedFlash, offset: u32) Error!void {
        if (watched.in_ram) {
            @memset(Copy.bytes[offset..][0..erase_size], 0xff);
            for (0..erase_size / page_size) |page| Copy.pages_used.set(offset / page_size + page);
            return;
        }
        count_erase(offset / erase_size);
        begin(.sector_erase, offset, erased_checksum);
        defer progress.moment.operation = .other;
        try flash.erase(offset);
        for (progress.writes[offset / row_size ..][0 .. erase_size / row_size]) |*writes| writes.* = 0;
    }

    fn begin(kind: Kind, offset: u32, after: u32) void {
        const target = take_target(kind, offset) orelse {
            progress.moment.operation = .other;
            return;
        };
        const size: usize = if (kind == .sector_erase) erase_size else write_size;
        progress.moment = .{
            .operation = .waiting,
            .is_returned = false,
            .address = region.start + offset,
            .size = size,
            .before = checksum_of(region.start + offset, size),
            .after = after,
            .waited_cycles = 0,
        };
        const start = start_watchdog();
        is_reset_due = true;
        wait_for_moment(start, target.aim);
        progress.moment.operation = .target;
    }

    fn take_target(kind: Kind, offset: u32) ?Cut {
        const cut = if (next_cut) |*cut| cut else return null;
        // A commit unit is a page write like any other, unless the reset is for one.
        if (cut.kind != kind and !(cut.kind == .page_write and kind == .commit)) return null;
        if (cut.in_compaction and offset % erase_size != 0) return null;
        cut.in_compaction = false;
        if (cut.skip > 0) {
            cut.skip -= 1;
            return null;
        }
        defer next_cut = null;
        return cut.*;
    }
};

/// What starts without the repair have written.
const Copy = struct {
    const page_count = store_size / page_size;
    var bytes: [store_size]u8 align(4) = undefined;
    var pages_used: std.bit_set.Static(page_count) = .empty;
};

/// The commit unit in docs/design/kv-store.md, "On-flash layout".
const commit_unit: [page_size]u8 = std.mem.toBytes(@as(u32, 0x3c5b_a5c1)) ++ @as([page_size - 4]u8, @splat(0));

/// Bits of the page that have to be zero and were not at each read.
fn missing_commit_bits(address: usize) u32 {
    set_cache(false);
    defer set_cache(true);
    var count: u32 = 0;
    for (0..page_size / 4) |i| {
        const pattern = std.mem.readInt(u32, commit_unit[i * 4 ..][0..4], .little);
        count += @popCount(~pattern & ~read_many(address + i * 4).always_zero);
    }
    return count;
}

/// Whether the page reads as a commit unit at some reads and not at others.
fn reads_both_ways(address: usize) bool {
    set_cache(false);
    defer set_cache(true);
    const page: *const volatile [page_size / 4]u32 = @ptrFromInt(address);
    const expected: [page_size / 4]u32 = @bitCast(commit_unit);
    var complete: usize = 0;
    const reads = 4096;
    for (0..reads) |_| {
        const is_other = for (page, expected) |*word, wanted| {
            if (word.* != wanted) break true;
        } else false;
        complete += @intFromBool(!is_other);
    }
    return complete != 0 and complete != reads;
}

var store: Store = .{};

fn cut_store(cut: Cut, finished_changes: usize) void {
    // The counts of the last reset, for the case that the next one comes while the store opens.
    save();
    if (finished_changes == 0) next_cut = cut;
    open_and_check();
    // Enough for a trip round the ring.
    for (0..100) |i| {
        if (finished_changes != 0 and i == finished_changes) next_cut = cut;
        begin_change();
        save();
        apply(state.pending);
        if (is_reset_due) {
            progress.moment.is_returned = true;
            await_reset();
        }
        end_change();
        state.is_first_cut = true;
    }
    fail(.no_target, 0);
}

/// The first start after a reset decides what the key in work reads. All starts after it have to agree.
fn open_and_check() void {
    const is_after_commit_cut = state.is_commit_cut;
    const change = state.pending;
    open();
    record.longest_init_us = @max(record.longest_init_us, last_us);
    check_values();
    if (is_after_commit_cut) {
        for (0..state.starts) |_| {
            open();
            const version = state.contents[@backingInt(change.key)];
            const found = find(change.key, version);
            if (found != .expected) fail_value(.value_lost, change.key, found, .{ version, state.others[@backingInt(change.key)] });
        }
        record.repaired_starts += state.starts;
        state.is_commit_cut = false;
        hal.watchdog.feed();
    }
    open();
    check_values();
}

/// The control for the repair: the same starts, with the same flash, but nothing that they write is there at the next one.
fn start_without_repair() void {
    const change = state.pending;
    const old = state.contents[@backingInt(change.key)];
    var is_new = false;
    var is_old = false;
    for (0..state.starts) |_| {
        Copy.pages_used = .empty;
        store = .{};
        store.init(.{ .in_ram = true }) catch |err| fail(.store_error, number_of(err));
        record.unrepaired_starts += 1;
        const as_new = find(change.key, change.version);
        if (as_new == .expected) is_new = true else if (find(change.key, old) == .expected) is_old = true else fail(.value_torn, detail_of(change.key, as_new));
        if (is_new and is_old) {
            record.flips += 1;
            break;
        }
    }
    hal.watchdog.feed();
}

var last_us: u32 = 0;

fn open() void {
    store = .{};
    const start = hal.time.get_ticks();
    const result = store.init(.{});
    last_us = to_us(u32, hal.time.get_ticks() - start);
    result catch |err| fail(.store_error, number_of(err));
    if (is_reset_due) await_reset();
}

fn to_us(comptime T: type, cycles: u64) T {
    return self_test.narrow(T, cycles / (hal.clocks.main_hz / 1_000_000));
}

fn begin_change() void {
    state.pending = change_of(record.changes);
    state.has_pending = true;
    record.changes += 1;
}

fn end_change() void {
    const key = @backingInt(state.pending.key);
    state.contents[key] = state.pending.version;
    state.others[key] = state.pending.version;
    state.has_pending = false;
}

fn apply(change: Change) void {
    var buffer: [max_value_len]u8 = undefined;
    const value = value_of(change.key, change.version, &buffer);
    const start = hal.time.get_ticks();
    const result = if (change.version == 0) store.remove(change.key) else store.store(change.key, value);
    last_us = to_us(u32, hal.time.get_ticks() - start);
    result catch |err| fail(.store_error, number_of(err));
}

const Found = enum(u32) { nothing, another, expected };

fn find(key: Key, version: Version) Found {
    var buffer: [max_value_len]u8 = undefined;
    const found = store.fetch(key, &buffer) catch |err| fail(.store_error, number_of(err));
    const value = found orelse return if (version == 0) .expected else .nothing;
    var expected: [max_value_len]u8 = undefined;
    return if (version != 0 and std.mem.eql(u8, value, value_of(key, version, &expected))) .expected else .another;
}

/// The key in work has its old or its new value, and every other key has its own.
fn check_values() void {
    if (state.has_pending) {
        const change = state.pending;
        const old = state.contents[@backingInt(change.key)];
        const as_new = find(change.key, change.version);
        if (change.is_returned) record.returned += 1;
        if (as_new == .expected) {
            record.new_values += 1;
            end_change();
            if (!change.is_returned) state.others[@backingInt(change.key)] = old;
        } else {
            if (change.is_returned) fail(.value_forgotten, detail_of(change.key, as_new));
            if (find(change.key, old) != .expected) fail_value(.value_torn, change.key, as_new, .{ old, change.version });
            record.old_values += 1;
            state.others[@backingInt(change.key)] = change.version;
            state.has_pending = false;
        }
    }
    for (keys, state.contents, state.others) |key, version, other| {
        const found = find(key, version);
        if (found != .expected) fail_value(.value_lost, key, found, .{ version, other });
    }
}

fn detail_of(key: Key, found: Found) u32 {
    return @as(u32, @backingInt(found)) << 16 | @backingInt(key);
}

/// Tells a value that is gone from one that is there in some reads.
fn fail_value(failure: Failure, key: Key, found: Found, versions: [2]Version) noreturn {
    for (0..16) |_| {
        for (versions) |version| {
            if (find(key, version) == .expected) fail(.value_unsettled, detail_of(key, found));
        }
    }
    fail(failure, detail_of(key, found));
}

/// Without a reset: how long the operations take, and a store that goes round its ring and opens again.
fn check_operations() void {
    record.bod33 = microzig.chip.peripherals.SYSCTRL.BOD33.raw;
    record.nvm_ctrlb = nvm.CTRLB.raw;
    record.device_id = microzig.chip.peripherals.DSU.DID.raw;
    prepare_control(1) catch |err| fail(.flash_error, number_of(err));
    record.undisturbed_bits[@backingInt(Kind.page_write)] = count_control_bits(.page_write);
    var start = hal.time.get_ticks();
    program_control(1) catch |err| fail(.flash_error, number_of(err));
    record.page_cycles = @intCast(hal.time.get_ticks() - start);
    // The whole row, as before the resets, so that the erase has every bit to change.
    for (2..4) |page| program_control(page) catch |err| fail(.flash_error, number_of(err));
    start = hal.time.get_ticks();
    erase_control() catch |err| fail(.flash_error, number_of(err));
    record.row_cycles = @intCast(hal.time.get_ticks() - start);
    record.undisturbed_bits[@backingInt(Kind.sector_erase)] = count_control_bits(.sector_erase);

    // Whatever another program has left there.
    store = .{};
    store.format(.{}) catch |err| fail(.store_error, number_of(err));
    for (still_keys) |key| {
        apply(.{ .key = key, .version = 1 });
        state.contents[@backingInt(key)] = 1;
        state.others[@backingInt(key)] = 1;
    }
    record.store_us = 0xffff;
    for (0..40) |_| {
        begin_change();
        record.stack_store = @max(record.stack_store, Stack.used_by(apply_pending));
        record.store_us = @min(record.store_us, self_test.narrow(u16, last_us));
        record.longest_store_us = @max(record.longest_store_us, last_us);
        end_change();
    }
    check_values();
    record.stack_init = Stack.used_by(open);
    open();
    record.init_us = self_test.narrow(u16, last_us);
    check_values();
    // DS Table 37-45. The rest is for the checks of the driver.
    const checks = 10_000;
    mark(.operations, record.page_cycles < hal.clocks.max_hz / 400 + checks and
        record.row_cycles < hal.clocks.max_hz / 1000 * 6 + checks);
}

fn apply_pending() void {
    apply(state.pending);
}

/// Finds out how deep a function goes, together with an interrupt that comes meanwhile.
const Stack = struct {
    const fill = 0xa5c3_5a3c;
    extern var microzig_bss_end: u32;

    fn pointer() usize {
        return asm volatile ("mov %[sp], sp"
            : [sp] "=r" (-> usize),
        );
    }

    noinline fn used_by(comptime run: fn () void) u16 {
        const top = pointer();
        const free = @as([*]volatile u32, @ptrCast(&microzig_bss_end))[0 .. (top - @intFromPtr(&microzig_bss_end)) / 4];
        for (free) |*word| word.* = fill;
        @call(.never_inline, run, .{});
        const untouched = for (free, 0..) |*word, i| {
            if (word.* != fill) break i;
        } else free.len;
        return @intCast((free.len - untouched) * 4);
    }
};

fn check_last_values() void {
    open_and_check();
    store.purge() catch |err| fail(.store_error, number_of(err));
    check_values();
    mark(.values, true);
    const cuts = &record.cuts;
    const pages = cuts[@backingInt(Kind.page_write)];
    const sectors = cuts[@backingInt(Kind.sector_erase)];
    // Most are meant to come inside.
    mark(.page_cuts, pages.inside >= page_cut_count / 2 and pages.part >= least_partial_cuts and pages.undecided >= least_undecided_cuts);
    mark(.sector_cuts, sectors.inside >= sector_cut_count / 2 and sectors.part >= least_partial_cuts and sectors.undecided >= least_undecided_cuts);
    mark(.repair_control, record.flips >= least_flips);
}
