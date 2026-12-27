//! Random numbers, SHA-256 blocks and P-256 from the Secure Engine, through
//! its mailbox (EFR32xG24 RM 11). See docs/design/efr32mg24-crypto.md.
//!
//! All calls are for foreground code with interrupts enabled. The engine
//! reads and writes only static memory of this file.
const std = @import("std");
const Bus = @import("power_bus.zig").Bus;
const mz = @import("microzig");
const hal = @import("../hal.zig");
const sequence = @import("se_sequence.zig");
const clocks = hal.clocks;
const mailbox = mz.chip.peripherals.SEMAILBOX_HOST;

pub const Error = sequence.Error;
pub const InitError = sequence.InitError;
pub const MultiplyError = sequence.MultiplyError;
pub const StartKeyPairError = sequence.StartKeyPairError;
pub const StartMultiplyError = sequence.StartMultiplyError;
pub const PollError = sequence.PollError;
pub const Point = sequence.Point;
pub const KeyPair = sequence.KeyPair;
pub const Result = sequence.Result;

/// The longest input of `sha256_blocks`.
pub const hash_max = @sizeOf(sequence.HashBuffer);

pub fn resources() hal.ownership.Claim {
    return .{ .owner = "Secure Engine", .resources = &.{.{ .peripheral = .SEMAILBOX }} };
}

const IO = struct {
    pub const has_time = hal.options.time_base != .none;

    pub fn foreground(_: IO) bool {
        return Bus.foreground();
    }

    pub fn address(_: IO, pointer: *const anyopaque) u32 {
        return @intCast(@intFromPtr(pointer));
    }

    pub fn open_clock(_: IO) void {
        clocks.enable(.semailbox);
    }

    pub fn clock_barrier(_: IO) void {
        clocks.gate_barrier();
    }

    pub fn sync(_: IO) void {
        Bus.dsb();
    }

    pub fn response_ready(_: IO) bool {
        return !selftest.hide_responses and
            Bus.read_raw(&mailbox.RX_STATUS) & (comptime hal.field_mask(&mailbox.RX_STATUS, &.{"RXINT"})) != 0;
    }

    pub fn read_header(_: IO) u32 {
        return Bus.read_raw(&mailbox.RX_HEADER);
    }

    pub fn has_room(_: IO) bool {
        return mailbox.TX_STATUS.raw & (comptime hal.field_mask(&mailbox.TX_STATUS, &.{"TXINT"})) != 0;
    }

    pub fn write_header(_: IO, word: u32) void {
        mailbox.TX_HEADER.write_raw(word);
    }

    pub fn write_fifo(_: IO, word: u32) void {
        mailbox.FIFO.write_raw(word);
    }

    pub fn limit(_: IO, us: u32) u32 {
        return selftest.limit_us orelse us;
    }

    pub fn time_us(_: IO) u64 {
        return hal.time.get_time_since_boot();
    }

    pub fn cycles(_: IO) u32 {
        return clocks.cycles();
    }

    pub fn cycle_budget(_: IO, us: u32) u32 {
        return @max(clocks.cpu_cycle_budget(us).?, 1);
    }
};

const Driver = sequence.Driver(IO);
var driver: Driver = .{ .io = .{} };
/// Linked only into images that hash.
var hash_buffer: sequence.HashBuffer align(4) = undefined;

/// Open the mailbox and prove it with a known answer. Call it once after
/// `hal.init`. A repeated call does nothing, or tries again after an error.
pub fn init() InitError!void {
    comptime if (!hal.ownership.claimed(hal.options.claims, .SEMAILBOX))
        @compileError("Add se.resources() to the HAL option `claims`");
    return driver.init();
}

/// Fill `out` from the hardware generator. On an error all of it is zero.
/// This waits for the command of a running job.
pub fn random(out: []u8) Error!void {
    return driver.random(out);
}

/// Random numbers for std's interfaces. They cannot report an error, so an
/// error is a panic.
pub fn std_random() std.Random {
    return .{ .ptr = &driver, .fillFn = fill };
}

fn fill(_: *anyopaque, out: []u8) void {
    random(out) catch @panic("Secure Engine gave no random numbers");
}

/// One hash command: whole blocks, at most `hash_max` bytes. `state` changes
/// only on success. During a job this is `Unavailable` and does not wait.
pub fn sha256_blocks(state: *[8]u32, blocks: []const u8) Error!void {
    return driver.sha256_blocks(&hash_buffer, state, blocks);
}

/// scalar * point, about 6 ms. During a job this is `Unavailable` and does
/// not wait.
pub fn p256_multiply(scalar: *const [32]u8, point: *const Point) MultiplyError!Point {
    return driver.p256_multiply(scalar, point);
}

/// Start a job that makes a new key pair. `poll` returns it.
pub fn start_key_pair() StartKeyPairError!void {
    return driver.start_key_pair();
}

/// Start a job that computes scalar * point. `poll` returns the point.
pub fn start_multiply(scalar: *const [32]u8, point: *const Point) StartMultiplyError!void {
    return driver.start_multiply(scalar, point);
}

/// Look at the job once. Null while it runs. A result or an error other than
/// `WrongContext` ends it.
pub fn poll() PollError!?Result {
    return driver.poll();
}

/// End the job. This waits for its running command, about 6 ms.
pub fn cancel() void {
    driver.cancel();
}

/// Wait for the running command of a job, which keeps its outcome. True if no
/// command is outstanding then.
pub fn settle() bool {
    return driver.settle();
}

/// The same, but no longer than `deadline`. After a timeout the command still
/// runs, and `poll` returns the result of its job.
pub fn settle_until(deadline: clocks.Deadline) error{Timeout}!bool {
    return driver.settle_until(deadline);
}

/// Whether a command is outstanding that no look has found late. For any
/// context.
pub fn command_running() bool {
    return driver.command_running();
}

/// Faults and views for `crypto_selftest`.
pub const selftest = struct {
    /// Seed a command already admitted by the driver for the power model.
    pub fn set_mailbox_state(comptime state: enum { idle, running, late }) void {
        comptime std.debug.assert(@hasDecl(mz, "power_bus"));
        driver = .{ .io = .{}, .phase = .idle };
        switch (state) {
            .idle => {},
            .running => {
                driver.phase = .busy;
                driver.job = .running;
                driver.job_limit.end = hal.time.get_time_since_boot() + 100_000;
            },
            .late => driver.phase = .{ .late = .{ .block = .call } },
        }
    }

    pub var limit_us: ?u32 = null;
    pub var hide_responses = false;

    /// A second driver, in memory that startup does not clear. Both share one
    /// mailbox, so only one may have a command outstanding.
    pub const Retained = extern struct {
        bytes: [@sizeOf(Driver)]u8 align(@alignOf(Driver)),

        fn inner(self: *Retained) *Driver {
            return @ptrCast(&self.bytes);
        }

        pub fn init(self: *Retained) InitError!void {
            self.inner().* = .{ .io = .{} };
            return self.inner().init();
        }

        pub fn start_multiply(self: *Retained, scalar: *const [32]u8, point: *const Point) StartMultiplyError!void {
            return self.inner().start_multiply(scalar, point);
        }

        pub fn cancel(self: *Retained) void {
            self.inner().cancel();
        }

        /// Where the Secure Engine writes the result of a job.
        pub fn output(self: *Retained) *volatile [16]u32 {
            return &self.inner().job_block.output;
        }
    };

    /// Responses so far that belonged to no command.
    pub fn unexpected() u32 {
        return driver.unexpected;
    }

    /// Commands sent so far, modulo 2^32.
    pub fn sent() u32 {
        return driver.sent;
    }

    /// The driver has taken the response of the job's command.
    pub fn job_answered() bool {
        return driver.job == .done and driver.outcome != null;
    }

    pub fn wiped() struct { call: bool, job: bool, call_descriptors: bool, job_descriptors: bool } {
        return .{
            .call = driver.call.data_wiped(),
            .job = driver.job_block.data_wiped(),
            .call_descriptors = driver.call.result.address == 0,
            .job_descriptors = driver.job_block.result.address == 0,
        };
    }
};
