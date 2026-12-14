//! RP2350 SHA-256 engine (§12.13 of the RP2350 datasheet).
//! HAL calls require privileged execution, in the Secure state on RP2350.
//! A Non-secure image (hal.bootmeta.image_def_exe_security = .non_secure)
//! gets the software Sha256 only, as on RP2040.
//! Context owns a lease. Move it by value if needed and use one live copy
//! from one execution context. Lend a claimed, idle DMA channel with its
//! routing disabled on every IRQ line for the entire borrow.
const std = @import("std");
const builtin = @import("builtin");
const microzig = @import("microzig");
const Chip = @import("chip.zig").Chip;
const compatibility = @import("compatibility.zig");
const dma = @import("dma.zig");
const resets = @import("resets.zig");
const time = @import("time.zig");

const Software = std.crypto.hash.sha2.Sha256;
const SHA = microzig.chip.peripherals.SHA256;
const BOOTRAM = microzig.chip.peripherals.BOOTRAM;
const CLOCKS = microzig.chip.peripherals.CLOCKS;
const timing = microzig.drivers.time;
const block_length = Software.block_length;
const Digest = [Software.digest_length]u8;

const Availability = enum {
    engine,
    no_block,
    non_secure,

    fn of(chip: Chip, non_secure: bool) Availability {
        return switch (chip) {
            .RP2040 => .no_block,
            // The lease is boot lock 0. Boot RAM, which holds the boot locks, is
            // hardwired to Secure access (§2.1.2, §4.3), and ACCESSCTRL.SHA256
            // resets to Secure, Privileged access only (Table 991).
            .RP2350 => if (non_secure) .non_secure else .engine,
        };
    }

    fn reason(comptime self: Availability, comptime name: []const u8) []const u8 {
        return switch (self) {
            .engine => unreachable,
            .no_block => "RP2040 has no SHA256 accelerator (" ++ name ++ ")",
            .non_secure => "SHA256 engine needs Secure access to boot RAM and SHA256; this image sets " ++
                "hal.bootmeta.image_def_exe_security = .non_secure (" ++ name ++ ")",
        };
    }
};

const availability: Availability = if (builtin.is_test) .no_block else switch (compatibility.chip) {
    .RP2040 => Availability.of(.RP2040, false),
    .RP2350 => Availability.of(.RP2350, microzig.options.hal.bootmeta.image_def_exe_security == .non_secure),
};

/// False on RP2040 and in a Non-secure RP2350 image: `hal.init` then never
/// touches boot lock 0 and `Sha256` is the software wrapper.
pub const engine_available = availability == .engine;

pub const Context = if (engine_available) EngineContext else @compileError(availability.reason("Context"));
pub const Error = if (engine_available) EngineError else @compileError(availability.reason("Error"));
pub const hash = if (engine_available) engine_hash else @compileError(availability.reason("hash"));

const EngineError = error{ Busy, ClockGated, InvalidTimeout, DmaPending, Timeout, DataLost, DmaBusError, NotOwner };
const Failure = error{ Timeout, DataLost, DmaBusError };

const Stamp = struct {
    generation: u64 = 0,
    blocks: u64 = 0,
};

const Lease = struct {
    // Native-width atomic accesses also let a stale copy check ownership
    // while the holder on the other core releases or advances the record.
    generation: Words = .{},
    blocks: Words = .{},
    held: u32 = 0,

    const Words = struct {
        upper: u32 = 0,
        lower: u32 = 0,

        fn read(self: *const Words) u64 {
            const upper = @atomicLoad(u32, &self.upper, .monotonic);
            const lower = @atomicLoad(u32, &self.lower, .monotonic);
            return (@as(u64, upper) << 32) | lower;
        }

        fn write(self: *Words, n: u64) void {
            @atomicStore(u32, &self.upper, @truncate(n >> 32), .monotonic);
            @atomicStore(u32, &self.lower, @truncate(n), .monotonic);
        }
    };

    fn claim(self: *Lease) Stamp {
        const stamp: Stamp = .{ .generation = self.generation.read() +% 1 };
        self.generation.write(stamp.generation);
        self.blocks.write(0);
        @atomicStore(u32, &self.held, 1, .release);
        return stamp;
    }

    fn owns(self: *const Lease, stamp: Stamp) bool {
        return @atomicLoad(u32, &self.held, .acquire) != 0 and
            self.generation.read() == stamp.generation and self.blocks.read() == stamp.blocks and
            self.generation.read() == stamp.generation and @atomicLoad(u32, &self.held, .acquire) != 0;
    }

    fn check_owner(self: *const Lease, stamp: Stamp) error{NotOwner}!void {
        if (!self.owns(stamp)) return error.NotOwner;
    }

    fn advance(self: *Lease, stamp: *Stamp, blocks: usize) void {
        stamp.blocks += blocks;
        self.blocks.write(stamp.blocks);
    }

    fn renew(self: *Lease, stamp: *Stamp) void {
        stamp.generation +%= 1;
        self.generation.write(stamp.generation);
    }

    fn release(self: *Lease) void {
        @atomicStore(u32, &self.held, 0, .release);
    }
};

var lease: Lease = .{};

inline fn io_fence() void {
    switch (compatibility.arch) {
        .arm => asm volatile ("dmb sy" ::: .{ .memory = true }),
        .riscv => asm volatile ("fence iorw, iorw" ::: .{ .memory = true }),
    }
}

fn unlock() void {
    lease.release();
    io_fence();
    BOOTRAM.BOOTLOCK0.write_raw(0);
}

/// Called by hal.init at startup with the other core and old users stopped,
/// only when `engine_available`.
pub fn init_lease() void {
    if (!engine_available) @compileError(availability.reason("init_lease"));
    lease.generation.write(lease.generation.read() +% 1);
    lease.blocks.write(0);
    unlock();
}

fn checked_deadline(now: u64, timeout: u64) error{InvalidTimeout}!u64 {
    if (timeout == 0 or timeout >= std.math.maxInt(u64) - now) return error.InvalidTimeout;
    return now + timeout;
}

fn deadline_for(timeout: timing.Duration) error{InvalidTimeout}!timing.Deadline {
    const end = try checked_deadline(time.get_time_since_boot().to_us(), timeout.to_us());
    return .init_absolute(.from_us(end));
}

const FeedPlan = struct {
    head: usize,
    body: usize,
    unit: Unit,

    const Unit = enum(u2) {
        byte,
        halfword,
        word,

        fn bytes(self: Unit) usize {
            return @as(usize, 1) << @backingInt(self);
        }

        fn max_run(self: Unit) usize {
            // RP2350 §12.6.2.2: MODE 0 has a 28-bit transfer count.
            return std.mem.alignBackward(usize, @as(usize, std.math.maxInt(u28)) * self.bytes(), block_length);
        }
    };

    fn init(buffered: usize, addr: usize, len: usize) FeedPlan {
        const head = if (buffered == 0) 0 else @min(block_length - buffered, len);
        const start = addr +% head;
        return .{
            .head = head,
            .body = std.mem.alignBackward(usize, len - head, block_length),
            .unit = if (start % 4 == 0) .word else if (start % 2 == 0) .halfword else .byte,
        };
    }
};

fn padding(buf: *[2 * block_length]u8, tail: []const u8, total_len: u64) []const u8 {
    const len: usize = if (tail.len < 56) block_length else 2 * block_length;
    @memcpy(buf[0..tail.len], tail);
    buf[tail.len] = 0x80;
    @memset(buf[tail.len + 1 .. len - 8], 0);
    std.mem.writeInt(u64, buf[len - 8 ..][0..8], total_len *% 8, .big);
    return buf[0..len];
}

fn software_state(sum: [8]u32, tail: []const u8, total_len: u64) Software {
    var result = Software.init(.{});
    result.s = sum;
    @memcpy(result.buf[0..tail.len], tail);
    result.buf_len = @intCast(tail.len);
    result.total_len = total_len;
    return result;
}

const reset_mask = resets.Mask.only(.sha256);
const reset_polls = 10_000; // Provisional: measured by sha256_selftest.
const ready_polls = 128; // clk_sys, 57 cycles per digest (§12.13.2).

fn unreset() error{Timeout}!void {
    resets.unreset_block(reset_mask);
    for (0..reset_polls) |_| {
        if (resets.reset_done(reset_mask)) return;
    }
    return error.Timeout;
}

fn write_csr(unit: FeedPlan.Unit, start: bool, clear_error: bool) void {
    SHA.CSR.write(.{
        .BSWAP = 1,
        .DMA_SIZE = @fromBackingInt(@backingInt(unit)),
        .START = @intFromBool(start),
        .ERR_WDATA_NOT_RDY = @intFromBool(clear_error),
        .WDATA_RDY = 0,
        .SUM_VLD = 0,
    });
}

fn wait_csr(comptime field: []const u8) Failure!void {
    for (0..ready_polls) |_| {
        const status = SHA.CSR.read();
        if (status.ERR_WDATA_NOT_RDY != 0) return error.DataLost;
        if (@field(status, field) != 0) return;
    }
    return error.Timeout;
}

fn read_sum() [8]u32 {
    return .{
        SHA.SUM0.read().SUM0, SHA.SUM1.read().SUM1, SHA.SUM2.read().SUM2, SHA.SUM3.read().SUM3,
        SHA.SUM4.read().SUM4, SHA.SUM5.read().SUM5, SHA.SUM6.read().SUM6, SHA.SUM7.read().SUM7,
    };
}

const EngineContext = struct {
    stamp: Stamp,
    phase: enum { open, dma_running, failed, done } = .open,
    failure: Failure = error.Timeout,
    run: ?Run = null,
    buf: [block_length]u8 = undefined,
    buf_len: usize = 0,
    total_len: u64 = 0,

    const Run = struct {
        channel: dma.Channel,
        rest: []const u8,
        unit: FeedPlan.Unit,
    };

    pub fn start() EngineError!EngineContext {
        if (CLOCKS.WAKE_EN0.read().CLK_SYS_SHA256 == 0 or CLOCKS.SLEEP_EN0.read().CLK_SYS_SHA256 == 0)
            return error.ClockGated;
        if (BOOTRAM.BOOTLOCK0.read().BOOTLOCK0 == 0) return error.Busy;
        io_fence();
        const stamp = lease.claim();
        errdefer unlock();
        if (!resets.reset_done(reset_mask)) try unreset();
        write_csr(.word, true, true);
        return .{ .stamp = stamp };
    }

    fn check_open(self: *const EngineContext) EngineError!void {
        try lease.check_owner(self.stamp);
        switch (self.phase) {
            .open => {},
            .dma_running => return error.DmaPending,
            .failed => return self.failure,
            .done => unreachable,
        }
    }

    fn fail(self: *EngineContext, err: Failure) Failure {
        lease.renew(&self.stamp);
        self.phase = .failed;
        self.failure = err;
        return err;
    }

    fn write_block(self: *EngineContext, block: *const [block_length]u8) Failure!void {
        wait_csr("WDATA_RDY") catch |err| return self.fail(err);
        // §12.13.3: the bus assembles little-endian words, CSR.BSWAP
        // swaps them before the message scheduler consumes them.
        for (0..block_length / 4) |word| {
            SHA.WDATA.write(.{ .WDATA = std.mem.readInt(u32, block[word * 4 ..][0..4], .little) });
        }
        lease.advance(&self.stamp, 1);
        if (SHA.CSR.read().ERR_WDATA_NOT_RDY != 0) return self.fail(error.DataLost);
    }

    fn feed_cpu(self: *EngineContext, src: []const u8) Failure!void {
        var rest = src;
        if (self.buf_len != 0) {
            const head = @min(block_length - self.buf_len, rest.len);
            @memcpy(self.buf[self.buf_len..][0..head], rest[0..head]);
            self.buf_len += head;
            rest = rest[head..];
            if (self.buf_len != block_length) return;
            try self.write_block(&self.buf);
            self.buf_len = 0;
        }
        while (rest.len >= block_length) : (rest = rest[block_length..]) {
            try self.write_block(rest[0..block_length]);
        }
        @memcpy(self.buf[0..rest.len], rest);
        self.buf_len = rest.len;
    }

    pub fn update(self: *EngineContext, src: []const u8) EngineError!void {
        try self.check_open();
        if (src.len == 0) return;
        lease.renew(&self.stamp);
        self.total_len += src.len;
        try self.feed_cpu(src);
    }

    fn trigger(self: *EngineContext, channel: dma.Channel, src: []const u8, unit: FeedPlan.Unit, deadline: ?timing.Deadline) Failure!void {
        const len = @min(src.len, unit.max_run());
        write_csr(unit, false, false);
        const regs = channel.get_regs();
        regs.read_addr = @intFromPtr(src.ptr);
        regs.write_addr = @intFromPtr(&SHA.WDATA);
        regs.trans_count = @intCast(len / unit.bytes());
        channel.write_control(.{
            .EN = 1,
            .DATA_SIZE = @fromBackingInt(@backingInt(unit)),
            .INCR_READ = 1,
            .TREQ_SEL = .sha256,
            .CHAIN_TO = @backingInt(channel),
            .IRQ_QUIET = 1,
            .READ_ERROR = 1,
            .WRITE_ERROR = 1,
        });
        channel.clear_dreq_credits();
        self.run = .{ .channel = channel, .rest = src[len..], .unit = unit };
        self.phase = .dma_running;
        lease.advance(&self.stamp, len / block_length);
        io_fence(); // Publish source writes and context before the DMA reads.
        if (deadline) |end| {
            const started = start_before_deadline(channel, end);
            if (!started) {
                self.park(channel);
                return self.fail(error.Timeout);
            }
        } else {
            dma.multi_channel_trigger(&.{channel});
        }
    }

    fn start_before_deadline(channel: dma.Channel, deadline: timing.Deadline) bool {
        const cs = microzig.interrupt.enter_critical_section();
        defer cs.leave();
        if (deadline.is_reached_by(time.get_time_since_boot())) return false;
        dma.multi_channel_trigger(&.{channel});
        return true;
    }

    /// Borrow the whole-block portion of src and the channel if a run starts.
    /// The caller must keep all IRQ routes for this channel masked while lent.
    /// The caller can reuse the CPU head and copied tail as soon as this returns.
    /// Use poll or wait to observe completion, or deinit to cancel and clean up.
    pub fn start_dma(self: *EngineContext, channel: dma.Channel, src: []const u8) EngineError!void {
        try self.prepare_dma(channel, src, null);
    }

    fn prepare_dma(self: *EngineContext, channel: dma.Channel, src: []const u8, deadline: ?timing.Deadline) EngineError!void {
        try self.check_open();
        if (src.len == 0) return;
        lease.renew(&self.stamp);
        self.total_len += src.len;
        const plan = FeedPlan.init(self.buf_len, @intFromPtr(src.ptr), src.len);
        try self.feed_cpu(src[0..plan.head]);
        const rest = src[plan.head..];
        const tail = rest[plan.body..];
        try self.feed_cpu(tail);
        if (plan.body != 0) {
            wait_csr("WDATA_RDY") catch |err| return self.fail(err);
            try self.trigger(channel, rest[0..plan.body], plan.unit, deadline);
        }
    }

    fn park(self: *EngineContext, channel: dma.Channel) void {
        channel.write_control(.{ .TREQ_SEL = .permanent, .CHAIN_TO = @backingInt(channel) });
        channel.clear_dreq_credits();
        channel.clear_interrupt();
        io_fence();
        self.run = null;
    }

    fn sample_dma(_: *EngineContext, channel: dma.Channel, deadline: ?timing.Deadline) DmaSample {
        // An interrupt before the status sample can only make the completion
        // observation newer than the clock sample.
        const expired = if (deadline) |end| end.is_reached_by(time.get_time_since_boot()) else false;
        const regs = channel.get_regs();
        var control = regs.ctrl_trig.read();
        if (expired and control.BUSY != 0 and regs.trans_count == 0) {
            // The last transfer retired across the reads. Reconcile BUSY and
            // AHB_ERROR once more before considering cancellation.
            control = regs.ctrl_trig.read();
        }
        return .{ .busy = control.BUSY != 0, .bus_error = control.AHB_ERROR != 0, .expired = expired };
    }

    fn finish_run(self: *EngineContext, run: Run, deadline: ?timing.Deadline) Failure!bool {
        lease.renew(&self.stamp);
        self.park(run.channel);
        if (SHA.CSR.read().ERR_WDATA_NOT_RDY != 0) return self.fail(error.DataLost);
        if (run.rest.len == 0) {
            self.phase = .open;
            return true;
        }
        wait_csr("WDATA_RDY") catch |err| return self.fail(err);
        try self.trigger(run.channel, run.rest, run.unit, deadline);
        return false;
    }

    fn reconcile(self: *EngineContext, deadline: ?timing.Deadline) EngineError!bool {
        try lease.check_owner(self.stamp);
        switch (self.phase) {
            .open => return true,
            .failed => return self.failure,
            .done => unreachable,
            .dma_running => {},
        }
        return reconcile_run(self, deadline);
    }

    /// True, DataLost and DmaBusError return the source and channel. False
    /// leaves them borrowed. On Timeout retain both until deinit succeeds
    /// because an abort may still be draining transfers.
    /// NotOwner does not change the current holder's borrow.
    pub fn poll(self: *EngineContext) EngineError!bool {
        return self.reconcile(null);
    }

    /// Success, DataLost and DmaBusError return the source and channel.
    /// Timeout can mean a parked run or an abort still draining transfers.
    /// Retain both until deinit succeeds. InvalidTimeout and NotOwner leave
    /// the current holder's borrow unchanged.
    pub fn wait(self: *EngineContext, timeout: timing.Duration) EngineError!void {
        try wait_until(self, try deadline_for(timeout));
    }

    /// Borrow src and channel for a blocking update. Success, DataLost and
    /// DmaBusError return both. The same Timeout reports a parked run and an
    /// abort that is still draining transfers. If a run may have started,
    /// keep src alive and unchanged and the channel claimed and unrouted
    /// until deinit succeeds. A rejected call leaves existing borrows unchanged.
    /// The caller must mask all IRQ routes for the channel before lending it.
    pub fn update_dma(self: *EngineContext, channel: dma.Channel, src: []const u8, timeout: timing.Duration) EngineError!void {
        try update_dma_until(self, channel, src, try deadline_for(timeout));
    }

    pub fn to_software(self: *EngineContext) EngineError!Software {
        try self.check_open();
        wait_csr("SUM_VLD") catch |err| return self.fail(err);
        return software_state(read_sum(), self.buf[0..self.buf_len], self.total_len);
    }

    fn digest(self: *EngineContext, out: *Digest) Failure!void {
        var blocks: [2 * block_length]u8 = undefined;
        defer std.crypto.secureZero(u8, &blocks);
        const padded = padding(&blocks, self.buf[0..self.buf_len], self.total_len);
        var offset: usize = 0;
        while (offset < padded.len) : (offset += block_length) {
            try self.write_block(padded[offset..][0..block_length]);
        }
        wait_csr("SUM_VLD") catch |err| return self.fail(err);
        for (read_sum(), 0..) |word, i| {
            std.mem.writeInt(u32, out[i * 4 ..][0..4], word, .big);
        }
    }

    fn release(self: *EngineContext) void {
        write_csr(.word, true, false);
        std.crypto.secureZero(u8, &self.buf);
        self.phase = .done;
        unlock();
    }

    fn recover(self: *EngineContext) Failure!void {
        lease.renew(&self.stamp);
        self.phase = .failed;
        try abort_run(self);
        resets.reset_block(reset_mask);
        try unreset();
        self.release();
    }

    pub fn final(self: *EngineContext, out: *Digest) EngineError!void {
        try lease.check_owner(self.stamp);
        switch (self.phase) {
            .open => self.digest(out) catch |err| {
                try self.recover();
                return err;
            },
            .dma_running => return error.DmaPending,
            .failed => {
                const err = self.failure;
                try self.recover();
                return err;
            },
            .done => unreachable,
        }
        self.release();
    }

    /// The owner returns any DMA source and channel after successful cleanup.
    /// On Timeout retain both and retry deinit before reusing either. On a
    /// stale copy this is a no-op and does not return the live owner's borrow.
    pub fn deinit(self: *EngineContext) EngineError!void {
        lease.check_owner(self.stamp) catch return;
        switch (self.phase) {
            .open => self.release(),
            .dma_running, .failed => try self.recover(),
            .done => unreachable,
        }
    }
};

const DmaSample = struct { busy: bool, bus_error: bool, expired: bool };

// The blocking DMA transitions are shared with the host's fake channel.
fn reconcile_run(ctx: anytype, deadline: anytype) Failure!bool {
    const run = ctx.run.?;
    const sample = ctx.sample_dma(run.channel, deadline);
    if (sample.bus_error) {
        const err = ctx.fail(error.DmaBusError);
        if (sample.busy) try abort_run(ctx) else ctx.park(run.channel);
        return err;
    }
    if (!sample.busy) return ctx.finish_run(run, deadline);
    if (sample.expired) {
        const err = ctx.fail(error.Timeout);
        try abort_run(ctx);
        return err;
    }
    return false;
}

fn abort_run(ctx: anytype) Failure!void {
    if (ctx.run) |run| {
        run.channel.abort() catch |err| return ctx.fail(err);
        ctx.park(run.channel);
    }
}

fn wait_until(ctx: anytype, deadline: anytype) EngineError!void {
    while (!try ctx.reconcile(deadline)) {}
}

fn update_dma_until(ctx: anytype, channel: anytype, src: []const u8, deadline: anytype) EngineError!void {
    try ctx.prepare_dma(channel, src, deadline);
    try wait_until(ctx, deadline);
}

const HashOptions = struct {
    dma: ?struct { channel: dma.Channel, timeout: timing.Duration } = null,
};

/// With options.dma, borrow msg and the channel until this call returns.
/// The caller must keep all IRQ routes for the channel masked during the call.
/// All returns, including Timeout, have ended the borrow. If cleanup cannot
/// retire the outstanding transfers or release the lease, this call panics
/// because there is no context with which to retry cleanup.
fn engine_hash(msg: []const u8, out: *Digest, options: HashOptions) EngineError!void {
    const deadline = if (options.dma) |transfer| try deadline_for(transfer.timeout) else null;
    var ctx = try EngineContext.start();
    errdefer ctx.deinit() catch |err| std.debug.panic("SHA256 one-shot recovery: {t}", .{err});
    if (options.dma) |transfer| {
        try update_dma_until(&ctx, transfer.channel, msg, deadline.?);
    } else {
        try ctx.update(msg);
    }
    try ctx.final(out);
}

pub const Sha256 = if (engine_available) AcceleratedSha256 else SoftwareSha256;

const SoftwareSha256 = struct {
    state: Software,

    pub const block_length = Software.block_length;
    pub const digest_length = Software.digest_length;
    pub const Options = Software.Options;
    pub const hash = Software.hash;

    pub fn init(options: Options) SoftwareSha256 {
        return .{ .state = .init(options) };
    }

    pub fn update(self: *SoftwareSha256, bytes: []const u8) void {
        self.state.update(bytes);
    }

    pub fn final(self: *SoftwareSha256, out: *Digest) void {
        self.state.final(out);
    }

    pub fn finalResult(self: *SoftwareSha256) Digest {
        return self.state.finalResult();
    }

    pub fn peek(self: SoftwareSha256) Digest {
        return self.state.peek();
    }

    pub fn deinit(_: *SoftwareSha256) void {}

    pub fn uses_engine(_: *const SoftwareSha256) bool {
        return false;
    }
};

const AcceleratedSha256 = union(enum) {
    buffering: struct { bytes: [Software.block_length]u8 = undefined, len: usize = 0 },
    engine: EngineContext,
    software: Software,
    done,

    pub const block_length = Software.block_length;
    pub const digest_length = Software.digest_length;
    pub const Options = Software.Options;

    pub fn init(_: Options) AcceleratedSha256 {
        return .{ .buffering = .{} };
    }

    pub fn hash(msg: []const u8, out: *Digest, options: Options) void {
        var self = init(options);
        self.update(msg);
        self.final(out);
    }

    fn panic_error(err: EngineError) noreturn {
        std.debug.panic("SHA256 engine: {t}", .{err});
    }

    fn begin(self: *AcceleratedSha256) void {
        const buffered = self.buffering.bytes[0..self.buffering.len];
        if (EngineContext.start()) |started| {
            var engine = started;
            engine.update(buffered) catch |err| panic_error(err);
            std.crypto.secureZero(u8, &self.buffering.bytes);
            self.* = .{ .engine = engine };
        } else |err| switch (err) {
            error.Busy, error.ClockGated, error.Timeout => {
                var software = Software.init(.{});
                software.update(buffered);
                std.crypto.secureZero(u8, &self.buffering.bytes);
                self.* = .{ .software = software };
            },
            else => panic_error(err),
        }
    }

    pub fn update(self: *AcceleratedSha256, bytes: []const u8) void {
        if (self.* == .buffering) {
            const buffer = &self.buffering;
            if (bytes.len <= Software.block_length - buffer.len) {
                @memcpy(buffer.bytes[buffer.len..][0..bytes.len], bytes);
                buffer.len += bytes.len;
                return;
            }
            self.begin();
        }
        switch (self.*) {
            .engine => |*engine| engine.update(bytes) catch |err| panic_error(err),
            .software => |*software| software.update(bytes),
            .done => @panic("SHA256 update after final or deinit"),
            .buffering => unreachable,
        }
    }

    pub fn final(self: *AcceleratedSha256, out: *Digest) void {
        if (self.* == .buffering) self.begin();
        switch (self.*) {
            .engine => |*engine| engine.final(out) catch |err| panic_error(err),
            .software => |*software| software.final(out),
            .done => @panic("SHA256 final after final or deinit"),
            .buffering => unreachable,
        }
        self.deinit();
    }

    pub fn finalResult(self: *AcceleratedSha256) Digest {
        var out: Digest = undefined;
        self.final(&out);
        return out;
    }

    pub fn peek(self: AcceleratedSha256) Digest {
        switch (self) {
            .buffering => |*buffer| {
                var out: Digest = undefined;
                Software.hash(buffer.bytes[0..buffer.len], &out, .{});
                return out;
            },
            .engine => |engine| {
                // A successful snapshot changes neither the context nor the lease.
                var copy = engine;
                const snapshot = copy.to_software() catch |err| panic_error(err);
                return snapshot.peek();
            },
            .software => |software| return software.peek(),
            .done => @panic("SHA256 peek after final or deinit"),
        }
    }

    pub fn deinit(self: *AcceleratedSha256) void {
        switch (self.*) {
            .buffering => |*buffer| std.crypto.secureZero(u8, &buffer.bytes),
            .engine => |*engine| {
                if (engine.phase != .done)
                    lease.check_owner(engine.stamp) catch |err| panic_error(err);
                engine.deinit() catch |err| panic_error(err);
            },
            .software => |*software| std.crypto.secureZero(u8, std.mem.asBytes(software)),
            .done => return,
        }
        self.* = .done;
    }

    pub fn uses_engine(self: *const AcceleratedSha256) bool {
        if (self.* != .engine) return false;
        lease.check_owner(self.engine.stamp) catch |err| panic_error(err);
        return true;
    }
};

const FakeEngine = struct {
    state: Software = .init(.{}),

    fn write_block(self: *FakeEngine, input: *const [block_length]u8, unit: FeedPlan.Unit) void {
        var block: [block_length]u8 = undefined;
        const width = unit.bytes();
        for (0..block_length / 4) |i| {
            const word = input[i * 4 ..][0..4];
            var assembled: u32 = 0;
            var offset: usize = 0;
            while (offset < 4) : (offset += width) {
                const shift: u5 = @intCast(offset * 8);
                const data: u32 = switch (unit) {
                    .byte => word[offset],
                    .halfword => std.mem.readInt(u16, word[offset..][0..2], .little),
                    .word => std.mem.readInt(u32, word, .little),
                };
                assembled |= data << shift;
            }
            std.mem.writeInt(u32, block[i * 4 ..][0..4], @byteSwap(assembled), .big);
        }
        self.state.update(&block);
    }
};

test "padding tail for every length mod 64" {
    var msg: [3 * block_length]u8 = undefined;
    for (&msg, 0..) |*byte, i| byte.* = @truncate(i);
    for (0..block_length) |tail_len| {
        const len = 2 * block_length + tail_len;
        var fake: FakeEngine = .{};
        fake.write_block(msg[0..block_length], .word);
        fake.write_block(msg[block_length..][0..block_length], .word);
        var scratch: [2 * block_length]u8 = undefined;
        const padded = padding(&scratch, msg[2 * block_length .. len], len);
        fake.write_block(padded[0..block_length], .word);
        if (padded.len == 2 * block_length)
            fake.write_block(padded[block_length..][0..block_length], .word);
        var expected: Digest = undefined;
        Software.hash(msg[0..len], &expected, .{});
        var actual: Digest = undefined;
        for (fake.state.s, 0..) |word, i|
            std.mem.writeInt(u32, actual[i * 4 ..][0..4], word, .big);
        try std.testing.expectEqual(expected, actual);
    }
}

test "fake engine assembles and swaps words" {
    var data: [block_length]u8 = undefined;
    for (&data, 0..) |*byte, i| byte.* = @truncate(i * 13);
    var expected: Digest = undefined;
    Software.hash(&data, &expected, .{});
    for ([_]FeedPlan.Unit{ .byte, .halfword, .word }) |unit| {
        var fake: FakeEngine = .{};
        fake.write_block(&data, unit);
        try std.testing.expectEqual(expected, fake.state.peek());
    }
}

test "snapshot continues in software" {
    const prefix = "0123456789abcdef" ++ "0123456789abcdef" ++ "0123456789abcdef" ++ "0123456789abcdef";
    const tail = "abc";
    var fake: FakeEngine = .{};
    fake.write_block(prefix, .word);
    var snapshot = software_state(fake.state.s, tail, prefix.len + tail.len);
    var expected: Digest = undefined;
    Software.hash(prefix ++ tail, &expected, .{});
    try std.testing.expectEqual(expected, snapshot.peek());
    snapshot.update("def");
    Software.hash(prefix ++ tail ++ "def", &expected, .{});
    try std.testing.expectEqual(expected, snapshot.finalResult());
}

test "feed plan never starts DMA mid-block" {
    for (0..block_length) |buffered| {
        for (0..4) |offset| {
            for (0..3 * block_length) |len| {
                const plan = FeedPlan.init(buffered, offset, len);
                try std.testing.expect(plan.head + plan.body <= len);
                try std.testing.expectEqual(@as(usize, 0), plan.body % block_length);
                if (plan.body != 0) {
                    try std.testing.expectEqual(@as(usize, 0), (buffered + plan.head) % block_length);
                    const aligned = (offset + plan.head) % 4;
                    try std.testing.expectEqual(@as(usize, if (aligned == 0) 4 else if (aligned == 2) 2 else 1), plan.unit.bytes());
                    try std.testing.expect(plan.unit.max_run() / plan.unit.bytes() <= std.math.maxInt(u28));
                    try std.testing.expect(len - plan.head - plan.body < block_length);
                }
            }
        }
    }
}

test "copy after release is NotOwner" {
    var record: Lease = .{};
    const stamp = record.claim();
    record.release();
    try std.testing.expectError(error.NotOwner, record.check_owner(stamp));
    const replacement = record.claim();
    try std.testing.expect(record.owns(replacement));
    try std.testing.expectError(error.NotOwner, record.check_owner(stamp));
}

test "copy after sibling advances is NotOwner" {
    var record: Lease = .{};
    var holder = record.claim();
    const copy = holder;
    record.advance(&holder, 1);
    try std.testing.expectError(error.NotOwner, record.check_owner(copy));
    try std.testing.expect(record.owns(holder));
}

test "copy during split-phase run is NotOwner" {
    var record: Lease = .{};
    var holder = record.claim();
    const before = holder;
    record.advance(&holder, 2);
    const running = holder;
    try std.testing.expectError(error.NotOwner, record.check_owner(before));
    record.renew(&holder);
    try std.testing.expectError(error.NotOwner, record.check_owner(running));
    try std.testing.expect(record.owns(holder));
}

test "stale copy final/deinit leaves the holder intact" {
    var record: Lease = .{};
    var holder = record.claim();
    const copy = holder;
    record.renew(&holder);
    // Both teardown paths check the stamp before touching the engine or lease.
    if (record.check_owner(copy)) |_| record.release() else |err| try std.testing.expectEqual(error.NotOwner, err);
    try record.check_owner(holder);
}

test "timeout bounds" {
    const max = std.math.maxInt(u64);
    try std.testing.expectError(error.InvalidTimeout, checked_deadline(0, 0));
    try std.testing.expectError(error.InvalidTimeout, checked_deadline(max - 1, 1));
    try std.testing.expectError(error.InvalidTimeout, checked_deadline(max - 1, 2));
    try std.testing.expectEqual(max - 1, try checked_deadline(max - 2, 1));
}

const FakeDmaUpdate = struct {
    const Channel = struct {
        abort_fails: *bool,

        fn abort(self: Channel) error{Timeout}!void {
            if (self.abort_fails.*) return error.Timeout;
        }
    };

    const Run = struct { channel: Channel, source: []const u8 };

    run: ?Run = null,
    sample: DmaSample,
    failure: ?Failure = null,

    fn prepare_dma(self: *FakeDmaUpdate, channel: Channel, source: []const u8, _: u64) EngineError!void {
        self.run = .{ .channel = channel, .source = source };
    }

    fn reconcile(self: *FakeDmaUpdate, deadline: u64) EngineError!bool {
        return reconcile_run(self, deadline);
    }

    fn sample_dma(self: *FakeDmaUpdate, _: Channel, _: u64) DmaSample {
        return self.sample;
    }

    fn fail(self: *FakeDmaUpdate, err: Failure) Failure {
        self.failure = err;
        return err;
    }

    fn park(self: *FakeDmaUpdate, _: Channel) void {
        self.run = null;
    }

    fn finish_run(self: *FakeDmaUpdate, run: Run, _: u64) Failure!bool {
        self.park(run.channel);
        return true;
    }
};

test "update_dma Timeout keeps the source and channel borrowed when abort expires" {
    for ([_]DmaSample{
        .{ .busy = true, .bus_error = false, .expired = true },
        .{ .busy = true, .bus_error = true, .expired = false },
    }) |sample| {
        var abort_fails = true;
        const channel: FakeDmaUpdate.Channel = .{ .abort_fails = &abort_fails };
        var source: [block_length]u8 = @splat(42);
        var ctx: FakeDmaUpdate = .{ .sample = sample };
        try std.testing.expectError(error.Timeout, update_dma_until(&ctx, channel, &source, @as(u64, 1)));
        try std.testing.expectEqual(error.Timeout, ctx.failure.?);
        try std.testing.expect(ctx.run.?.source.ptr == &source);
        try std.testing.expectEqual(channel, ctx.run.?.channel);

        // Cleanup retries the same abort path before returning either resource.
        abort_fails = false;
        try abort_run(&ctx);
        try std.testing.expect(ctx.run == null);
    }
}

test "update_dma accepts observed completion at the deadline" {
    var abort_fails = true;
    const channel: FakeDmaUpdate.Channel = .{ .abort_fails = &abort_fails };
    const source: [block_length]u8 = @splat(42);
    var ctx: FakeDmaUpdate = .{ .sample = .{ .busy = false, .bus_error = false, .expired = true } };
    try update_dma_until(&ctx, channel, &source, @as(u64, 1));
    try std.testing.expect(ctx.run == null);
    try std.testing.expect(ctx.failure == null);
}

test "engine only in a Secure RP2350 image" {
    try std.testing.expectEqual(Availability.engine, Availability.of(.RP2350, false));
    try std.testing.expectEqual(Availability.non_secure, Availability.of(.RP2350, true));
    try std.testing.expectEqual(Availability.no_block, Availability.of(.RP2040, false));
    try std.testing.expectEqual(Availability.no_block, Availability.of(.RP2040, true));
    const why = comptime Availability.non_secure.reason("Context");
    try std.testing.expect(std.mem.indexOf(u8, why, "image_def_exe_security = .non_secure") != null);
}

test "software wrapper supplies the std hash interface" {
    const input = "sha256 software fallback";
    var state = Sha256.init(.{});
    defer state.deinit();
    state.update(input[0..5]);
    state.update(input[5..]);
    try std.testing.expect(!state.uses_engine());
    var expected: Digest = undefined;
    Software.hash(input, &expected, .{});
    try std.testing.expectEqual(expected, state.peek());
    try std.testing.expectEqual(expected, state.finalResult());

    const Hmac = std.crypto.auth.hmac.Hmac(Sha256);
    const Kdf = std.crypto.kdf.hkdf.Hkdf(Hmac);
    const standard = std.crypto.kdf.hkdf.HkdfSha256;
    const prk = Kdf.extract("salt", input);
    try std.testing.expectEqual(standard.extract("salt", input), prk);
    var actual: [42]u8 = undefined;
    var want: [42]u8 = undefined;
    Kdf.expand(&actual, "info", prk);
    standard.expand(&want, "info", prk);
    try std.testing.expectEqual(want, actual);
}
