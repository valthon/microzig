const std = @import("std");
const entropy = @import("trng.zig");

pub const Error = error{ Busy, HardwareFault };
pub const TrngMode = enum { off, harvest, collect };

pub const Options = struct {
    wait_bound: u32 = 64_000,
    opcode_wait_bound: ?u32 = null,
    trng_mode: TrngMode = .off,
    // Calibrated point from cc310_trng on the XIAO nRF52840.
    trng_rosc_len: u2 = 0,
    trng_sample_cnt: u32 = 128,
    // A turn takes at least a cycle. Cover the measured interval even
    // without the calibration counters that slowed each sweep turn.
    trng_wait_bound: u32 = entropy.calibrated_collection_us * cycles_per_us,
    trng_start_turns: u32 = 8,
    // XIAO nRF52840 cc310_trng sweep, ROSC_LEN=0 and SAMPLE_CNT=128:
    // 0 of 64 discarded. The one-sided 95% upper bound is 1 - 0.05^(1/64).
    // Nine is the first run length whose probability is at most 2^-40.
    trng_max_discards: u32 = 9,
    trng_repetition_cutoff: ?u16 = null,
    trng_bench: bool = false,
    trng_step_costs: entropy.StepCosts = entropy.step_costs,
    top_up_budget: u32 = 500,
    trng_collection_us: ?u32 = entropy.calibrated_collection_us,
    calibrating: bool = false,
    timing_bench: bool = false,
    disable_harvest: bool = false,
    bench_harvest_all: bool = false,
};

pub const Kind = enum { table, add, dbl, invert, encode, double_jac, add_mixed, normalize_jac, hash, trng_collect, trng_measure, blind };

pub const Poll = enum { pending, ready, fault };
pub const dma_done = 1 << 6;
pub const dma_error = 1 << 8;
pub const signature = 0x20E0_0000;
pub const step_us = 968;
pub const cycles_per_us = 64;
pub fn Driver(comptime Backend: type, comptime options: Options) type {
    comptime if (options.trng_mode == .collect) {
        if (options.trng_step_costs.provisional and !options.calibrating)
            @compileError("cc310_trng .collect requires calibrated step costs");
        if (!entropy.top_up_budget_fits(options.trng_step_costs, options.top_up_budget))
            @compileError("CC310 top_up_budget is below the opening reservation");
    };
    return struct {
        const Self = @This();
        pub const bus = Backend;
        pub const p256 = @import("p256.zig").Engine(Self);
        pub const hash = @import("hash.zig").Engine(Self);
        pub const timing = if (options.timing_bench) @import("timing.zig").Bench(Self) else struct {};
        pub var signature_polls: u32 = 0;
        pub var signature_cycles: u32 = 0;
        pub const trng = if (options.trng_mode == .off) struct {} else @import("trng.zig").Engine(Self, options);
        pub const opcode_wait_bound = options.opcode_wait_bound orelse options.wait_bound;

        const has_trng = options.trng_mode != .off;

        const Context = struct {
            cycles_available: bool,

            /// Sample once more at the bound: a preempted wait may already be done.
            pub fn wait(self: @This(), bound: u32, comptime sample: fn () Poll) Poll {
                const start = if (self.cycles_available) bus.cycles() else 0;
                return self.wait_since(bound, start, sample);
            }

            fn wait_since(self: @This(), bound: u32, start: u32, comptime sample: fn () Poll) Poll {
                for (0..bound) |_| {
                    const status = sample();
                    if (status != .pending) return status;
                    if (self.cycles_available and bus.cycles() -% start >= bound) break;
                }
                return sample();
            }

            pub fn wait_opcode(self: @This(), comptime sample: fn () Poll) Error!void {
                if (self.wait(opcode_wait_bound, sample) != .ready) return error.HardwareFault;
            }
        };

        pub const CallContext = Context;

        fn reset_pka(ctx: Context) bool {
            bus.write(.pka_reset, 0, 1);
            if (ctx.wait(options.wait_bound, pka_done) != .ready) return false;
            return true;
        }

        fn reset_fault(ctx: Context, comptime kind: Kind) void {
            if (kind == .hash) {
                // SVD HASH_SW_RESET and DIN_SW_RESET take four CPU cycles each.
                bus.write(.hash_reset, 0, 1);
                bus.write(.din_reset, 0, 1);
                bus.reset_delay();
                bus.write(.din_fifo_reset, 0, 1);
            } else {
                // Best effort: still gate the peripheral if reset times out.
                _ = reset_pka(ctx);
            }
        }

        pub fn call(comptime kind: Kind, comptime operation: anytype, args: anytype) Error!void {
            return call_inner(kind, operation, args);
        }

        /// The TRNG entry point has already reserved power-up, RNG start and shutdown.
        pub fn collect(comptime kind: Kind, comptime operation: anytype, args: anytype) Error!void {
            return call_inner(kind, operation, args);
        }

        fn call_inner(comptime kind: Kind, comptime operation: anytype, args: anytype) Error!void {
            const bracket_at = if (has_trng and options.trng_bench and options.timing_bench) bus.cycles() else 0;
            defer if (has_trng and options.trng_bench and options.timing_bench)
                trng.kind_spans.getPtr(kind).bracket.record(bus.cycles() -% bracket_at);
            std.debug.assert(bus.thread_mode());
            if (bus.in_call) return error.Busy;
            bus.in_call = true;
            defer bus.in_call = false;
            const ctx: Context = .{ .cycles_available = bus.enable_cycles() };
            const collecting = kind == .trng_collect or kind == .trng_measure;

            var collection: if (has_trng) trng.Collection else void = if (has_trng) .off else {};
            if (options.timing_bench) signature_polls = 0;
            const power_at = if (ctx.cycles_available and (collecting or options.timing_bench)) bus.cycles() else 0;
            if (kind == .trng_collect and trng.trace_steps) trng.step_boundary(.power_span, power_at);
            bus.write(.enable, 0, 1);
            defer {
                // nRF52840 PS, CRYPTOCELL, Power gating and Interrupt handling.
                if (kind == .trng_collect and trng.trace_steps) trng.step_boundary(.off, bus.cycles());
                if (has_trng and collection != .off) {
                    trng.stop(kind);
                } else {
                    bus.write(.rng_icr, 0, 0x3f);
                }
                if (kind == .trng_collect and trng.trace_steps) trng.step_boundary(.exit, bus.cycles());
                bus.write(.icr, 0, 0x7f0);
                bus.write(.enable, 0, 0);
            }

            const status = if (collecting)
                ctx.wait_since(options.trng_step_costs.power_wait_cycles(), power_at, if (kind == .trng_collect and trng.trace_steps) measure_host_ready else host_ready)
            else
                ctx.wait(options.wait_bound, host_ready);
            const signed_at = if (options.timing_bench or (collecting and options.trng_bench)) bus.cycles() else 0;
            if (options.timing_bench) signature_cycles = signed_at -% power_at;
            if (kind == .trng_collect and trng.trace_steps) trng.step_boundary(.power_tail, signed_at);
            if (collecting and status != .ready) return error.HardwareFault;
            bus.write(.imr, 0, 0x7f0);
            if (kind == .hash) {
                bus.write(.hash_clock, 0, 1);
                bus.write(.dma_clock, 0, 1);
            } else if (!collecting) {
                bus.write(.pka_clock, 0, 1);
            }
            errdefer if (!collecting) reset_fault(ctx, kind);
            if (status != .ready) return error.HardwareFault;
            if (collecting) {
                if (kind == .trng_collect and trng.trace_steps) trng.step_boundary(.start, bus.cycles());
                @call(.auto, operation, .{&collection} ++ args);
            } else {
                if (has_trng and trng.harvests(kind)) collection = trng.start(kind);
                if (kind != .hash and !reset_pka(ctx)) return error.HardwareFault;
                try @call(.auto, operation, .{ctx} ++ args);
                if (has_trng and collection == .running) trng.finish(kind);
            }
        }

        fn measure_host_ready() Poll {
            const at = bus.cycles();
            const status = host_ready();
            trng.spans.power_poll.record(bus.cycles() -% at);
            return status;
        }

        fn host_ready() Poll {
            if (options.timing_bench) signature_polls += 1;
            return if (bus.read(.host_signature, 0) == signature) .ready else .pending;
        }

        pub fn pka_done() Poll {
            return if (bus.read(.pka_done, 0) & 1 != 0) .ready else .pending;
        }
    };
}
