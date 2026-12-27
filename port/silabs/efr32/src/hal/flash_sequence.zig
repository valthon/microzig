const std = @import("std");

pub const Error = error{
    InvalidGeometry,
    OutOfRegion,
    InvalidTransfer,
    Retired,
    Locked,
    Busy,
    NotErased,
    Timeout,
    ControllerFault,
    VerifyFailed,
};
pub const Operation = union(enum) { program: u32, erase };
pub const erased = 0xffff_ffff;

pub const Status = struct {
    busy: bool = false,
    pending: bool = false,
    invalid: bool = false,
    locked: bool = false,
    ready: bool = false,
    data_ready: bool = false,
    register_locked: bool = false,
    aborted: bool = false,
    underflow: bool = false,
};

pub const Flags = struct {
    write: bool = false,
    erase: bool = false,
    overflow: bool = false,
};

pub inline fn run(io: anytype, address: usize, operation: Operation, limit: anytype, cleanup: u32) Error!void {
    const mask = io.mask();
    var safe = true;
    defer if (safe) io.unmask(mask);
    const saved = io.read_policy();
    const initial = io.status();
    if (initial.busy or initial.pending or @backingInt(saved.WREN) != 0) return error.Busy;
    if (io.expired(limit)) return error.Timeout;

    io.set_lock(.UNLOCK);
    var active = saved;
    active.WREN = @fromBackingInt(1);
    active.LPWRITE = @fromBackingInt(0);
    active.IRQERASEABORT = @fromBackingInt(0);
    io.write_policy(active);
    defer if (safe) {
        io.write_policy(saved);
        if (initial.register_locked) io.set_lock(.LOCK);
        const cache_on = io.cache_clock_enabled();
        if (!cache_on) io.cache_clock(true);
        io.flush_cache();
        io.sync_cache();
        if (!cache_on) io.cache_clock(false);
    };

    io.clear_flags();
    io.address(address);
    for (0..@max(limit.budget, 1)) |_| {
        const status = io.status();
        if (status.invalid) return error.OutOfRegion;
        if (status.locked or status.register_locked) return error.Locked;
        if (io.expired(limit)) return error.Timeout;
        if (status.ready and (operation == .erase or status.data_ready)) break;
    } else return error.Timeout;

    switch (operation) {
        .program => |word| {
            io.program(word);
            io.end_write();
        },
        .erase => io.erase(),
    }

    const result = complete(io, operation, limit);
    if (result) |_| {} else |_| {
        if (operation == .erase) io.abort_erase() else io.end_write();
        if (!quiescent(io, io.cleanup_deadline(cleanup))) {
            safe = false;
            io.reset();
        }
    }
    if (safe) io.clear_flags();
    return result;
}

inline fn complete(io: anytype, operation: Operation, limit: anytype) Error!void {
    var idle = false;
    for (0..@max(limit.budget, 1)) |_| {
        const status = io.status();
        const flags = io.flags();
        // RM §6.8.8: BUSY and PENDING track active and queued work.
        // REGLOCK tracks the key, and LOCKED reports address/access rejection
        // (§6.3.12). INVADDR was checked after loading ADDRB, before the
        // program engine could advance it. WREADY tracks flash power-up and
        // WDATAREADY clears on WDATA and sets when the buffer is consumed.
        // TIMEOUT persists until the next write and can be normal at burst
        // end. ERASEABORTED is set by interrupt abort, which we disable;
        // §6.8.8 specifies no clear on a new erase.
        // §6.8.9: only this command's freshly cleared IF bits apply.
        if (status.locked or status.register_locked) return error.Locked;
        if (operation == .program and flags.overflow) return error.ControllerFault;
        const now_idle = !status.busy and !status.pending;
        if (idle and now_idle) {
            if (operation == .erase and flags.erase or operation == .program and flags.write) return;
        }
        idle = now_idle;
        if (io.expired(limit)) return error.Timeout;
    }
    return error.Timeout;
}

inline fn quiescent(io: anytype, limit: anytype) bool {
    var idle = false;
    for (0..@max(limit.budget, 1)) |_| {
        const status = io.status();
        const now_idle = !status.busy and !status.pending;
        if (idle and now_idle) return true;
        idle = now_idle;
        if (io.expired(limit)) break;
    }
    return false;
}

pub fn range(low: usize, high: usize, base: usize, size: usize, offset: u32, len: usize, alignment: usize) Error!usize {
    if (size == 0) return error.Retired;
    if (base < low or base >= high or size > (high - base) / 2) return error.OutOfRegion;
    if (offset % alignment != 0 or len % alignment != 0) return error.InvalidTransfer;
    if (offset > size or len > size - offset) return error.OutOfRegion;
    return base + 2 * @as(usize, offset);
}

pub fn command_deadline(now: u32, budget: u32, call: anytype) Error!@TypeOf(call.?) {
    const remaining = if (call) |limit| limit.budget -| (now -% limit.start) else budget;
    if (remaining == 0) return error.Timeout;
    return .{ .start = now, .budget = @min(budget, remaining) };
}

pub fn issue(io: anytype, address: usize, operation: Operation, call: anytype, budget: u32, cleanup: u32) Error!void {
    const limit = try command_deadline(io.cycles(), budget, call);
    try io.mutate(address, operation, limit, cleanup);
}

/// `io.settle(call)` ends what a stalled flash would disturb. It fails with
/// `Timeout` if that takes longer than `call`, and with `Busy` if it cannot
/// wait here. Then nothing has changed.
pub fn erase_page(io: anytype, address: usize, call: anytype, budget: u32, cleanup: u32) Error!void {
    if (io.page_locked(address)) return error.Locked;
    try io.settle(call);
    try issue(io, address, .erase, call, budget, cleanup);
}

/// Settles like `erase_page`, but only if there is something to program.
pub fn program_words(io: anytype, address: usize, data: []const u8, call: anytype, budget: u32, cleanup: u32) Error!void {
    for (0..data.len / 4) |index| {
        const target = address + 8 * index;
        if (io.page_locked(target)) return error.Locked;
        if (io.mapped(target) != erased or io.mapped(target + 4) != erased) return error.NotErased;
    }
    var settled = false;
    for (0..data.len / 4) |index| {
        const word = std.mem.readInt(u32, data[index * 4 ..][0..4], .little);
        if (word == erased) continue;
        const target = address + 8 * index;
        if (!settled) try io.settle(call);
        settled = true;
        try issue(io, target, .{ .program = word }, call, budget, cleanup);
        if (io.mapped(target) != word or io.mapped(target + 4) != erased) return error.VerifyFailed;
    }
}

const Bit = enum(u1) { off, on };
const LockKey = enum { LOCK, UNLOCK };
const TracePolicy = struct {
    WREN: Bit = .off,
    LPWRITE: Bit = .on,
    IRQERASEABORT: Bit = .on,
    RANGECOUNT: u10 = 19,
};
const saved_policy: TracePolicy = .{};
const prepare_trace: []const Event = &.{
    .mask,                 .read_policy,         .{ .status = .{ .register_locked = true } },
    .{ .expired = false }, .{ .lock = .UNLOCK }, .{ .policy = .{ .WREN = .on, .LPWRITE = .off, .IRQERASEABORT = .off } },
    .clear,                .address,
};
const restore_trace: []const Event = &.{
    .{ .policy = saved_policy }, .{ .lock = .LOCK },
    .{ .cache_enabled = false }, .{ .cache_clock = true },
    .flush,                      .sync,
    .{ .cache_clock = false },   .unmask,
};

const Event = union(enum) {
    mask,
    read_policy,
    policy: TracePolicy,
    lock: LockKey,
    cache_enabled: bool,
    cache_clock: bool,
    flush,
    sync,
    clear,
    address,
    status: Status,
    expired: bool,
    program,
    end_write,
    erase,
    flags: Flags,
    abort_erase,
    cleanup,
    reset,
    unmask,
};

const Trace = struct {
    events: []const Event,
    policy: TracePolicy = saved_policy,

    const Deadline = struct { budget: u32 };

    fn next(self: *Trace, comptime tag: []const u8) @FieldType(Event, tag) {
        const event = self.events[0];
        self.events = self.events[1..];
        return @field(event, tag);
    }

    fn read_policy(self: *Trace) TracePolicy {
        self.next("read_policy");
        return self.policy;
    }

    fn mask(self: *Trace) u32 {
        self.next("mask");
        return 1;
    }

    fn unmask(self: *Trace, saved: u32) void {
        std.debug.assert(saved == 1);
        self.next("unmask");
    }

    fn set_lock(self: *Trace, key: LockKey) void {
        std.debug.assert(self.next("lock") == key);
    }

    fn write_policy(self: *Trace, policy: TracePolicy) void {
        std.debug.assert(std.meta.eql(self.next("policy"), policy));
    }

    fn cache_clock_enabled(self: *Trace) bool {
        return self.next("cache_enabled");
    }

    fn cache_clock(self: *Trace, comptime enable: bool) void {
        std.debug.assert(self.next("cache_clock") == enable);
    }

    fn flush_cache(self: *Trace) void {
        self.next("flush");
    }

    fn sync_cache(self: *Trace) void {
        self.next("sync");
    }

    fn clear_flags(self: *Trace) void {
        self.next("clear");
    }

    fn address(self: *Trace, target: usize) void {
        std.debug.assert(target == 8192);
        self.next("address");
    }

    fn expired(self: *Trace, _: Deadline) bool {
        return self.next("expired");
    }

    fn status(self: *Trace) Status {
        return self.next("status");
    }

    fn flags(self: *Trace) Flags {
        return self.next("flags");
    }

    fn program(self: *Trace, word: u32) void {
        std.debug.assert(word == 0x12345678);
        self.next("program");
    }

    fn end_write(self: *Trace) void {
        self.next("end_write");
    }

    fn erase(self: *Trace) void {
        self.next("erase");
    }

    fn abort_erase(self: *Trace) void {
        self.next("abort_erase");
    }

    fn cleanup_deadline(self: *Trace, budget: u32) Deadline {
        self.next("cleanup");
        return .{ .budget = budget };
    }

    fn reset(self: *Trace) void {
        self.next("reset");
    }
};

test "MSC Prepare leaves active, queued and write-enabled controllers alone" {
    for ([_]struct { busy: bool, pending: bool, wren: Bit }{
        .{ .busy = true, .pending = true, .wren = .on },
        .{ .busy = true, .pending = false, .wren = .off },
        .{ .busy = false, .pending = true, .wren = .off },
        .{ .busy = false, .pending = false, .wren = .on },
    }) |initial| {
        var trace: Trace = .{
            .events = &.{ .mask, .read_policy, .{ .status = .{
                .busy = initial.busy,
                .pending = initial.pending,
            } }, .unmask },
            .policy = .{ .WREN = initial.wren },
        };
        try std.testing.expectError(error.Busy, run(&trace, 8192, .erase, Trace.Deadline{ .budget = 8 }, 4));
        try std.testing.expectEqual(@as(usize, 0), trace.events.len);
    }
}

test "MSC Prepare checks deadline before changing controller policy" {
    var trace: Trace = .{ .events = &.{
        .mask, .read_policy, .{ .status = .{} }, .{ .expired = true }, .unmask,
    } };
    try std.testing.expectError(error.Timeout, run(&trace, 8192, .erase, Trace.Deadline{ .budget = 8 }, 4));
    try std.testing.expectEqual(@as(usize, 0), trace.events.len);
}

test "MSC Issue waits for both readiness bits and issues exactly one word and WRITEEND" {
    var trace: Trace = .{ .events = prepare_trace ++ &[_]Event{
        .{ .status = .{ .ready = true } },
        .{ .expired = false },
        .{ .status = .{ .data_ready = true } },
        .{ .expired = false },
        .{ .status = .{ .ready = true, .data_ready = true } },
        .{ .expired = false },
        .program,
        .end_write,
        .{ .status = .{} },
        .{ .flags = .{ .write = true } },
        .{ .expired = false },
        .{ .status = .{ .underflow = true } },
        .{ .flags = .{ .write = true } },
        .clear,
    } ++ restore_trace };
    try run(&trace, 8192, .{ .program = 0x12345678 }, Trace.Deadline{ .budget = 8 }, 4);
    try std.testing.expectEqual(@as(usize, 0), trace.events.len);
}

test "MSC Issue rejects a locked page and restores policy before unmasking" {
    var trace: Trace = .{ .events = prepare_trace ++ &[_]Event{
        .{ .status = .{ .locked = true, .ready = true } },
    } ++ restore_trace };
    try std.testing.expectError(error.Locked, run(&trace, 8192, .erase, Trace.Deadline{ .budget = 8 }, 4));
    try std.testing.expectEqual(@as(usize, 0), trace.events.len);
}

test "MSC Wait requires two consecutive idle samples with a fresh terminal flag" {
    var trace: Trace = .{ .events = prepare_trace ++ &[_]Event{
        .{ .status = .{ .ready = true } },
        .{ .expired = false },
        .erase,
        .{ .status = .{ .aborted = true, .underflow = true } },
        .{ .flags = .{ .write = true } },
        .{ .expired = false },
        .{ .status = .{ .aborted = true, .underflow = true } },
        .{ .flags = .{ .write = true } },
        .{ .expired = false },
        .{ .status = .{ .pending = true } },
        .{ .flags = .{ .erase = true, .overflow = true } },
        .{ .expired = false },
        .{ .status = .{ .busy = true } },
        .{ .flags = .{ .erase = true, .overflow = true } },
        .{ .expired = false },
        .{ .status = .{ .aborted = true, .underflow = true } },
        .{ .flags = .{ .erase = true, .overflow = true } },
        .{ .expired = false },
        .{ .status = .{ .aborted = true, .underflow = true } },
        .{ .flags = .{ .erase = true, .overflow = true } },
        .clear,
    } ++ restore_trace };
    try run(&trace, 8192, .erase, Trace.Deadline{ .budget = 9 }, 4);
    try std.testing.expectEqual(@as(usize, 0), trace.events.len);
}

test "MSC Restore aborts expired erase, waits for quiescence and preserves timeout" {
    var trace: Trace = .{ .events = prepare_trace ++ &[_]Event{
        .{ .status = .{ .ready = true } },
        .{ .expired = false },
        .erase,
        .{ .status = .{ .pending = true } },
        .{ .flags = .{} },
        .{ .expired = true },
        .abort_erase,
        .cleanup,
        .{ .status = .{ .busy = true } },
        .{ .expired = false },
        .{ .status = .{} },
        .{ .expired = false },
        .{ .status = .{} },
        .clear,
    } ++ restore_trace };
    try std.testing.expectError(error.Timeout, run(&trace, 8192, .erase, Trace.Deadline{ .budget = 8 }, 4));
    try std.testing.expectEqual(@as(usize, 0), trace.events.len);
}

test "KvFlash rejects retired handles and validates the full mapped range" {
    const base = 0x0801_0000;
    const end = base + 8192;
    try std.testing.expectError(error.Retired, range(base, end, base, 0, 0, 0, 4));
    try std.testing.expectError(error.OutOfRegion, range(base, end, base - 8192, 4096, 0, 4, 4));
    try std.testing.expectError(error.OutOfRegion, range(base, end, base, 4096, 4092, 8, 4));
    try std.testing.expectError(error.InvalidTransfer, range(base, end, base, 4096, 4095, 0, 4));
    try std.testing.expectEqual(@as(usize, end), try range(base, end, base, 4096, 4096, 0, 4));
    try std.testing.expectEqual(@as(usize, base + 8), try range(base, end, base, 4096, 4, 4, 4));
}

test "MSC failed program ends the write again and preserves the first fault" {
    var trace: Trace = .{ .events = prepare_trace ++ &[_]Event{
        .{ .status = .{ .ready = true, .data_ready = true } },
        .{ .expired = false },
        .program,
        .end_write,
        .{ .status = .{ .busy = true } },
        .{ .flags = .{ .overflow = true } },
        .end_write,
        .cleanup,
        .{ .status = .{} },
        .{ .expired = false },
        .{ .status = .{} },
        .clear,
    } ++ restore_trace };
    try std.testing.expectError(error.ControllerFault, run(&trace, 8192, .{ .program = 0x12345678 }, Trace.Deadline{ .budget = 8 }, 4));
    try std.testing.expectEqual(@as(usize, 0), trace.events.len);
}

test "MSC stuck cleanup resets with flash policy and IRQ mask still active" {
    var trace: Trace = .{ .events = prepare_trace ++ &[_]Event{
        .{ .status = .{ .ready = true } }, .{ .expired = false }, .erase,
        .{ .status = .{ .busy = true } },  .{ .flags = .{} },     .{ .expired = true },
        .abort_erase,                      .cleanup,              .{ .status = .{ .pending = true } },
        .{ .expired = true },              .reset,
    } };
    try std.testing.expectError(error.Timeout, run(&trace, 8192, .erase, Trace.Deadline{ .budget = 8 }, 4));
    try std.testing.expectEqual(@as(usize, 0), trace.events.len);
}

test "MSC restores an unlocked controller with the cache clock already open" {
    var trace: Trace = .{ .events = &.{
        .mask,
        .read_policy,
        .{ .status = .{} },
        .{ .expired = false },
        .{ .lock = .UNLOCK },
        .{ .policy = .{ .WREN = .on, .LPWRITE = .off, .IRQERASEABORT = .off } },
        .clear,
        .address,
        .{ .status = .{ .invalid = true } },
        .{ .policy = saved_policy },
        .{ .cache_enabled = true },
        .flush,
        .sync,
        .unmask,
    } };
    try std.testing.expectError(error.OutOfRegion, run(&trace, 8192, .erase, Trace.Deadline{ .budget = 8 }, 4));
    try std.testing.expectEqual(@as(usize, 0), trace.events.len);
}
