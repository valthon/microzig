//! Message layout, phases, retries and limits of the Secure Engine mailbox.
//! See docs/design/efr32mg24-crypto.md.
const std = @import("std");
const P256 = std.crypto.ecc.P256;

/// The only commands that this port sends. The same mailbox accepts commands
/// that change the chip for good, so no other word belongs here (SDK
/// sli_se_manager_mailbox.h).
pub const Command = enum(u32) {
    random = 0x0700_0000,
    hash_blocks = 0x0301_0400,
    create_key = 0x0200_0000,
    read_public_key = 0x0201_0000,
    multiply = 0x0e00_0000,
};

pub const Error = error{ WrongContext, Unavailable, Timeout, CommandRejected, HardwareFault };
pub const InitError = error{ WrongContext, Unavailable, Timeout, HardwareFault };
pub const MultiplyError = Error || error{ InvalidScalar, InvalidPoint };
pub const StartKeyPairError = error{ WrongContext, Unavailable, Busy };
pub const StartMultiplyError = StartKeyPairError || error{ InvalidScalar, InvalidPoint };
pub const PollError = error{ WrongContext, NoJob, Timeout, CommandRejected, HardwareFault };

/// Coordinates and scalars are big-endian.
pub const Point = struct { x: [32]u8, y: [32]u8 };
pub const KeyPair = struct { public: Point, private: [32]u8 };
pub const Result = union(enum) { key_pair: KeyPair, point: Point };

/// Transfer descriptor of the SE's DMA (SDK sli_se_manager_mailbox.h).
pub const Descriptor = extern struct { address: u32, next: u32, length: u32 };

/// Everything that the SE reads or writes for one command, except the input
/// of a hash.
pub const Block = extern struct {
    inputs: [3]Descriptor,
    result: Descriptor,
    /// The private key or the chaining value.
    first: [8]u32,
    /// The peer's point or the message of the known answer.
    second: [16]u32,
    output: [16]u32,

    const empty = std.mem.zeroes(Block);

    pub fn data_wiped(self: *const Block) bool {
        for ([_][]const u32{ &self.first, &self.second, &self.output }) |words| {
            if (!std.mem.allEqual(u32, words, 0)) return false;
        }
        return true;
    }
};

/// At most 16 blocks for one hash command.
pub const HashBuffer = [1024]u8;

pub const multiply_limit_us = 25_000;
pub const other_limit_us = 10_000;
/// SDK sli_se_manager_internal.h, SLI_SE_MAX_POINT_MULT_RETRIES.
const attempts = 3;
/// Depth of the FIFO (RM 11.3).
const fifo_words = 64;

/// The realign flag, which the SDK sets on every descriptor.
const realign = 0x2000_0000;
const last_descriptor = 1;

/// A plaintext P-256 private key.
const private_key = 0x8000_401f;
/// A public point of 64 bytes.
const public_point = 0x40;

const Code = u4;
const ok: Code = 0;

fn retryable(code: Code) bool {
    // INTERNAL_ERROR and CRYPTO_ERROR.
    return code == 5 or code == 6;
}

/// The padded message "abc" and its digest (FIPS 180-4, NIST example).
const known_message: [16]u32 = blk: {
    var words: [16]u32 = @splat(0);
    words[0] = std.mem.nativeToBig(u32, 0x6162_6380);
    words[15] = std.mem.nativeToBig(u32, 24);
    break :blk words;
};
const known_digest = [8]u32{
    0xba78_16bf, 0x8f01_cfea, 0x4141_40de, 0x5dae_2223,
    0xb003_61a3, 0x9617_7a9c, 0xb410_ff61, 0xf200_15ad,
};
const initial_state = std.crypto.hash.sha2.Sha256.init(.{}).s;

/// `value` points to whole words. ReleaseSmall clears and copies bytes one by
/// one, which takes a large part of the time of a hash command.
fn wipe(value: anytype) void {
    wipe_words(std.mem.bytesAsSlice(u32, std.mem.asBytes(value)));
}

fn wipe_words(words: []volatile u32) void {
    for (words) |*word| word.* = 0;
}

fn valid_scalar(scalar: *const [32]u8) bool {
    const order = comptime blk: {
        var bytes: [32]u8 = undefined;
        std.mem.writeInt(u256, &bytes, P256.scalar.field_order, .big);
        break :blk bytes;
    };
    var any: u8 = 0;
    for (scalar) |byte| any |= byte;
    return any != 0 and std.crypto.timing_safe.compare(u8, scalar, &order, .big) == .lt;
}

fn valid_point(point: *const Point) bool {
    _ = P256.fromSerializedAffineCoordinates(point.x, point.y, .big) catch return false;
    return true;
}

/// IO reaches the registers. It has
/// - `has_time`: whether `time_us` may be used;
/// - `foreground()`: thread mode with no interrupt masked;
/// - `address(pointer)`: the bus address of static memory;
/// - `open_clock()`, `clock_barrier()`: the clock gate, and the barrier that
///   comes before the first register access behind it;
/// - `sync()`: a memory barrier;
/// - `response_ready()`, `read_header()`: `RXINT` and `RX_HEADER`;
/// - `has_room()`, `write_header(word)`, `write_fifo(word)`: `TXINT`,
///   `TX_HEADER` and `FIFO`;
/// - `limit(us)`: the limit of a command, shorter in a self-test;
/// - `time_us()`: microseconds since the start, 64 bits;
/// - `cycles()`, `cycle_budget(us)`: the CPU cycle counter.
///
/// The driver must have a fixed address in memory that the SE can reach.
pub fn Driver(comptime IO: type) type {
    return struct {
        const Self = @This();

        const Phase = union(enum) {
            off,
            idle,
            busy,
            late: struct { block: enum { call, job }, from_init: bool = false },
        };
        const Job = enum { none, running, done };
        const Step = enum {
            create_key,
            read_public_key,
            multiply,

            fn command(step: Step) Command {
                return switch (step) {
                    .create_key => .create_key,
                    .read_public_key => .read_public_key,
                    .multiply => .multiply,
                };
            }

            fn limit_us(step: Step) u32 {
                return if (step == .create_key) other_limit_us else multiply_limit_us;
            }
        };
        const Limit = if (IO.has_time) TimeLimit else CycleLimit;

        io: IO,
        phase: Phase = .off,
        /// `phase` is `busy`, for a handler that asks.
        running: std.atomic.Value(bool) = .init(false),
        call: Block = .empty,
        job_block: Block = .empty,
        job: Job = .none,
        step: Step = .multiply,
        attempt: u8 = 0,
        job_limit: TimeLimit = .{ .end = 0 },
        /// Response code of the job's command, or null after a missed limit.
        outcome: ?Code = null,
        /// Commands sent, modulo 2^32.
        sent: u32 = 0,
        /// Responses that belonged to no command.
        unexpected: u32 = 0,

        /// Ends a wait whose clock stands still. A look takes more than one
        /// CPU cycle, so as many looks as the limit has cycles cannot end a
        /// wait before its limit.
        const Backstop = struct {
            looks: u32,

            fn start(io: IO, us: u32) Backstop {
                return .{ .looks = io.cycle_budget(io.limit(us)) };
            }

            /// True for the last look.
            fn last(self: *Backstop) bool {
                self.looks -|= 1;
                return self.looks == 0;
            }
        };

        /// The cycle counter stops when a debugger detaches, so it is not
        /// used where there is a time base.
        const TimeLimit = struct {
            end: u64,

            fn start(io: IO, us: u32) TimeLimit {
                return .{ .end = io.time_us() + io.limit(us) };
            }

            fn passed(self: TimeLimit, io: IO) bool {
                return io.time_us() >= self.end;
            }
        };

        const CycleLimit = struct {
            start_cycles: u32,
            budget: u32,

            fn start(io: IO, us: u32) CycleLimit {
                return .{ .start_cycles = io.cycles(), .budget = io.cycle_budget(io.limit(us)) };
            }

            fn passed(self: CycleLimit, io: IO) bool {
                return io.cycles() -% self.start_cycles >= self.budget;
            }
        };

        const NoDeadline = struct {
            fn expired(_: NoDeadline) bool {
                return false;
            }
        };

        /// Open the mailbox and check it with a known answer. Nothing happens
        /// if it is open already.
        pub fn init(self: *Self) InitError!void {
            if (!self.io.foreground()) return error.WrongContext;
            if (self.phase == .late and !self.look_late()) return error.Unavailable;
            if (self.phase != .off) return;
            self.io.open_clock();
            self.io.clock_barrier();
            self.call.second = known_message;
            const state = self.hash(&initial_state, self.io.address(&self.call.second), 64) catch |err| {
                self.end_call();
                switch (err) {
                    error.NoRoom => return error.Unavailable,
                    error.Timeout => {
                        self.phase.late.from_init = true;
                        return error.Timeout;
                    },
                    error.CommandRejected => {
                        self.phase = .off;
                        return error.HardwareFault;
                    },
                }
            };
            self.end_call();
            if (!std.mem.eql(u32, &state, &known_digest)) {
                self.phase = .off;
                return error.HardwareFault;
            }
        }

        /// Fill `out`, or zero it on any error.
        pub fn random(self: *Self, out: []u8) Error!void {
            self.fill(out) catch |err| {
                std.crypto.secureZero(u8, out);
                return err;
            };
        }

        fn fill(self: *Self, out: []u8) Error!void {
            if (!self.io.foreground()) return error.WrongContext;
            if (self.job == .running) self.settle_job();
            try self.require_idle();
            defer self.end_call();
            var done: usize = 0;
            while (done < out.len) {
                const len = @min(out.len - done, 64);
                const words: u32 = @intCast((len + 3) / 4);
                self.call = .empty;
                self.stage_result(&self.call, 4 * words);
                const code = self.run(.random, false, &.{4 * words}, other_limit_us) catch |err| switch (err) {
                    error.NoRoom => return if (done == 0) error.Unavailable else error.HardwareFault,
                    error.Timeout => return error.Timeout,
                };
                if (code != ok) return error.CommandRejected;
                @memcpy(out[done..][0..len], std.mem.asBytes(&self.call.output)[0..len]);
                done += len;
            }
        }

        /// Hash one run of whole blocks through `buffer`. `state` holds native
        /// words and changes only on success.
        pub fn sha256_blocks(self: *Self, buffer: *align(4) HashBuffer, state: *[8]u32, blocks: []const u8) Error!void {
            std.debug.assert(blocks.len != 0 and blocks.len <= buffer.len and blocks.len % 64 == 0);
            if (!self.io.foreground()) return error.WrongContext;
            if (self.job == .running and !self.look_job()) return error.Unavailable;
            try self.require_idle();
            defer self.end_call();
            const words = std.mem.bytesAsSlice(u32, buffer[0..blocks.len]);
            defer wipe_words(words);
            for (words, std.mem.bytesAsSlice(u32, blocks)) |*word, value| word.* = value;
            state.* = self.hash(state, self.io.address(buffer), @intCast(blocks.len)) catch |err| return switch (err) {
                error.NoRoom => error.Unavailable,
                else => |other| other,
            };
        }

        fn hash(self: *Self, state: *const [8]u32, address: u32, len: u32) error{ NoRoom, Timeout, CommandRejected }![8]u32 {
            const block = &self.call;
            for (&block.first, state) |*word, value| word.* = std.mem.nativeToBig(u32, value);
            block.inputs[0] = .{ .address = self.io.address(&block.first), .next = self.io.address(&block.inputs[1]), .length = realign | 32 };
            block.inputs[1] = .{ .address = address, .next = last_descriptor, .length = realign | len };
            self.stage_result(block, 32);
            if (try self.run(.hash_blocks, true, &.{len}, other_limit_us) != ok) return error.CommandRejected;
            var next: [8]u32 = undefined;
            for (&next, block.output[0..8]) |*word, value| word.* = std.mem.bigToNative(u32, value);
            return next;
        }

        /// scalar * point, checked before and after the command.
        pub fn p256_multiply(self: *Self, scalar: *const [32]u8, point: *const Point) MultiplyError!Point {
            if (!self.io.foreground()) return error.WrongContext;
            if (self.job == .running and !self.look_job()) return error.Unavailable;
            try self.require_idle();
            if (!valid_scalar(scalar)) return error.InvalidScalar;
            if (!valid_point(point)) return error.InvalidPoint;
            defer self.end_call();
            self.stage_multiply(&self.call, scalar, point);
            for (0..attempts) |attempt| {
                const code = self.run(.multiply, true, &.{ private_key, public_point }, multiply_limit_us) catch |err| switch (err) {
                    error.NoRoom => return if (attempt == 0) error.Unavailable else error.HardwareFault,
                    error.Timeout => return error.Timeout,
                };
                if (code == ok) return result_point(&self.call) orelse error.HardwareFault;
                if (!retryable(code)) break;
                wipe(&self.call.output);
            }
            return error.CommandRejected;
        }

        /// Start a job that ends in `poll` with a new key pair.
        pub fn start_key_pair(self: *Self) StartKeyPairError!void {
            try self.start();
            const block = &self.job_block;
            block.inputs[0] = .{ .address = self.io.address(&block.first), .next = last_descriptor, .length = realign };
            self.stage_result(block, 32);
            return self.send_first(.create_key);
        }

        /// Start a job that ends in `poll` with scalar * point.
        pub fn start_multiply(self: *Self, scalar: *const [32]u8, point: *const Point) StartMultiplyError!void {
            try self.start();
            if (!valid_scalar(scalar)) return error.InvalidScalar;
            if (!valid_point(point)) return error.InvalidPoint;
            self.stage_multiply(&self.job_block, scalar, point);
            return self.send_first(.multiply);
        }

        fn start(self: *Self) StartKeyPairError!void {
            if (comptime !IO.has_time) @compileError("P-256 jobs need a time base");
            if (!self.io.foreground()) return error.WrongContext;
            if (self.job != .none) return error.Busy;
            try self.require_idle();
        }

        fn send_first(self: *Self, step: Step) error{Unavailable}!void {
            self.attempt = 0;
            self.send_step(step) catch {
                self.end_job();
                return error.Unavailable;
            };
        }

        /// One look at the job. Null while its command runs.
        pub fn poll(self: *Self) PollError!?Result {
            if (comptime !IO.has_time) @compileError("P-256 jobs need a time base");
            if (!self.io.foreground()) return error.WrongContext;
            switch (self.job) {
                .none => {
                    if (self.phase == .late) _ = self.look_late();
                    return error.NoJob;
                },
                .running => {
                    const passed = self.job_limit.passed(self.io);
                    if (!self.look_job()) {
                        if (!passed) return null;
                        self.miss_job();
                    }
                },
                .done => {},
            }
            const next = self.finish_step() catch |err| {
                self.end_job();
                return err;
            };
            switch (next) {
                .send => |step| {
                    self.send_next(step) catch {
                        self.end_job();
                        return error.HardwareFault;
                    };
                    return null;
                },
                .result => |result| {
                    self.end_job();
                    return result;
                },
            }
        }

        /// Judge the stored outcome and say what comes next.
        fn finish_step(self: *Self) PollError!union(enum) { send: Step, result: Result } {
            const block = &self.job_block;
            const code = self.outcome orelse return error.Timeout;
            if (code != ok) {
                if (self.step == .create_key or !retryable(code) or self.attempt == attempts) return error.CommandRejected;
                wipe(&block.output);
                return .{ .send = self.step };
            }
            if (self.step == .create_key) {
                block.first = block.output[0..8].*;
                wipe(&block.output);
                if (!valid_scalar(std.mem.asBytes(&block.first))) return error.HardwareFault;
                self.stage_key(block, last_descriptor);
                self.stage_result(block, 64);
                self.attempt = 0;
                return .{ .send = .read_public_key };
            }
            const point = result_point(block) orelse return error.HardwareFault;
            return .{ .result = if (self.step == .multiply) .{ .point = point } else .{ .key_pair = .{
                .public = point,
                .private = std.mem.asBytes(&block.first).*,
            } } };
        }

        fn send_next(self: *Self, step: Step) error{ Unavailable, NoRoom }!void {
            try self.require_idle();
            try self.send_step(step);
        }

        fn send_step(self: *Self, step: Step) error{NoRoom}!void {
            const specs = [_]u32{ private_key, public_point };
            const block = &self.job_block;
            try self.send(step.command(), block, true, specs[0..if (step == .multiply) 2 else 1]);
            self.job_limit = .start(self.io, step.limit_us());
            self.step = step;
            self.attempt += 1;
            self.job = .running;
        }

        /// End the job, whatever its phase. A running command is waited for.
        pub fn cancel(self: *Self) void {
            if (!self.io.foreground()) return;
            if (self.job == .running) self.settle_job();
            if (self.phase == .late) _ = self.look_late();
            self.end_job();
        }

        /// Wait for the command of a job and keep its outcome. True if no
        /// command is outstanding then.
        pub fn settle(self: *Self) bool {
            return self.settle_until(NoDeadline{}) catch unreachable;
        }

        /// The same until `deadline.expired()`. After a timeout the job runs
        /// on as if there had been no call.
        pub fn settle_until(self: *Self, deadline: anytype) error{Timeout}!bool {
            if (!self.io.foreground()) return false;
            if (self.job == .running) {
                try self.settle_job_until(deadline);
                return self.phase != .late;
            }
            return self.phase != .late or self.look_late();
        }

        /// Whether a command is outstanding that no look has found late. For
        /// any context.
        pub fn command_running(self: *const Self) bool {
            return self.running.load(.monotonic);
        }

        fn enter(self: *Self, phase: Phase) void {
            self.phase = phase;
            self.running.store(phase == .busy, .monotonic);
        }

        fn settle_job(self: *Self) void {
            self.settle_job_until(NoDeadline{}) catch unreachable;
        }

        fn settle_job_until(self: *Self, deadline: anytype) error{Timeout}!void {
            // A job cannot start without a time base.
            if (comptime !IO.has_time) unreachable;
            var backstop: Backstop = .start(self.io, self.step.limit_us());
            while (true) {
                // Both are sampled before the look, as in `run`.
                const expired = deadline.expired();
                const passed = self.job_limit.passed(self.io) or backstop.last();
                if (self.look_job()) return;
                if (expired) return error.Timeout;
                if (passed) return self.miss_job();
            }
        }

        fn look_job(self: *Self) bool {
            if (!self.io.response_ready()) return false;
            self.outcome = self.read_response();
            self.job = .done;
            return true;
        }

        fn miss_job(self: *Self) void {
            self.enter(.{ .late = .{ .block = .job } });
            wipe_data(&self.job_block);
            self.outcome = null;
            self.job = .done;
        }

        fn end_job(self: *Self) void {
            if (self.phase == .late and self.phase.late.block == .job) wipe_data(&self.job_block) else wipe(&self.job_block);
            self.job = .none;
        }

        /// Wipe the call block. After a missed limit the SE may still follow
        /// the descriptors.
        fn end_call(self: *Self) void {
            if (self.phase == .late) wipe_data(&self.call) else wipe(&self.call);
        }

        fn require_idle(self: *Self) error{Unavailable}!void {
            if (self.phase == .late) _ = self.look_late();
            if (self.phase != .idle) return error.Unavailable;
        }

        /// The response of a late command ends the use of its block.
        fn look_late(self: *Self) bool {
            if (!self.io.response_ready()) return false;
            const late = self.phase.late;
            _ = self.read_response();
            wipe(switch (late.block) {
                .call => &self.call,
                .job => &self.job_block,
            });
            if (late.from_init) self.phase = .off;
            return true;
        }

        fn read_response(self: *Self) Code {
            const header = self.io.read_header();
            // What the SE wrote is read only after this.
            self.io.sync();
            self.enter(.idle);
            return @truncate(header >> 16);
        }

        /// Send one command of a call and wait for its response.
        fn run(self: *Self, command: Command, has_inputs: bool, parameters: []const u32, limit_us: u32) error{ NoRoom, Timeout }!Code {
            try self.send(command, &self.call, has_inputs, parameters);
            const limit: Limit = .start(self.io, limit_us);
            var backstop: Backstop = .start(self.io, limit_us);
            while (true) {
                // Sampled before the look, so an interrupt between the two
                // cannot hide a response that is there.
                const passed = limit.passed(self.io) or backstop.last();
                if (self.io.response_ready()) return self.read_response();
                if (passed) break;
            }
            self.enter(.{ .late = .{ .block = .call } });
            return error.Timeout;
        }

        /// The only writer of the mailbox (RM 11.3, SDK
        /// sli_se_manager_mailbox.c).
        fn send(self: *Self, command: Command, block: *const Block, has_inputs: bool, parameters: []const u32) error{NoRoom}!void {
            const io = self.io;
            for (0..fifo_words) |_| {
                if (!io.response_ready()) break;
                _ = io.read_header();
                self.unexpected +%= 1;
            }
            // A write to a full FIFO would stall the CPU.
            if (!io.has_room()) return error.NoRoom;
            self.enter(.busy);
            // The first word comes after the block, for the SE, and after the
            // phase, for a handler that asks `command_running`.
            io.sync();
            io.write_header(@intCast(4 * (4 + parameters.len)));
            io.write_fifo(@backingInt(command));
            io.write_fifo(if (has_inputs) io.address(&block.inputs) else 0);
            io.write_fifo(io.address(&block.result));
            for (parameters) |word| io.write_fifo(word);
            self.sent +%= 1;
        }

        fn stage_result(self: *Self, block: *Block, len: u32) void {
            block.result = .{ .address = self.io.address(&block.output), .next = last_descriptor, .length = realign | len };
        }

        /// An empty authorization and the private key in `first`.
        fn stage_key(self: *Self, block: *Block, next: u32) void {
            const key = self.io.address(&block.first);
            block.inputs[0] = .{ .address = key, .next = self.io.address(&block.inputs[1]), .length = realign };
            block.inputs[1] = .{ .address = key, .next = next, .length = realign | 32 };
        }

        fn stage_multiply(self: *Self, block: *Block, scalar: *const [32]u8, point: *const Point) void {
            std.mem.asBytes(&block.first).* = scalar.*;
            std.mem.asBytes(&block.second)[0..32].* = point.x;
            std.mem.asBytes(&block.second)[32..64].* = point.y;
            self.stage_key(block, self.io.address(&block.inputs[2]));
            block.inputs[2] = .{ .address = self.io.address(&block.second), .next = last_descriptor, .length = realign | 64 };
            self.stage_result(block, 64);
        }

        fn result_point(block: *const Block) ?Point {
            const bytes = std.mem.asBytes(&block.output);
            const point: Point = .{ .x = bytes[0..32].*, .y = bytes[32..64].* };
            return if (valid_point(&point)) point else null;
        }

        fn wipe_data(block: *Block) void {
            wipe(&block.first);
            wipe(&block.second);
            wipe(&block.output);
        }
    };
}
