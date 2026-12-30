const std = @import("std");
const microzig = @import("microzig");
const SYSTIMER = microzig.chip.peripherals.SYSTIMER;
const chip = @import("compatibility.zig").chip;
const is_h2 = chip == .esp32_h2;

const guard_enabled = @import("systimer_guard_config.zig").enabled;
const guard = @import("systimer_guard.zig");
const shared = @import("shared-registers");
const snapshot = @import("systimer_read.zig");
const system = @import("system.zig");

pub fn ticks_per_us() u52 {
    // ESP-IDF v6.1.1 esp_hw_support/port/esp32h2/systimer.c: 32 MHz XTAL / 2.
    return snapshot.ticks_per_us;
}

pub fn unit(num: u1) Unit {
    return @fromBackingInt(num);
}

pub fn alarm(num: u2) Alarm {
    std.debug.assert(num <= 2);
    return @fromBackingInt(num);
}

pub const Unit = enum(u1) {
    unit0,
    unit1,

    pub const Config = enum {
        disabled,
        disabled_if_cpu_stalled,
        enabled,
    };

    fn require_writable(comptime loading: bool, config: Config) void {
        if (comptime !guard_enabled) return;
        if (guard.owns_units() and (loading or config != .enabled))
            @panic("the SYSTIMER guard owns both counters; with hal.systimer_guard = .off the application may write unit 0");
    }

    // TODO: Not sure how this should be called.
    pub fn apply(self: Unit, config: Config) void {
        @import("primary_guard.zig").require_primary();
        const cs = if (guard_enabled) microzig.interrupt.enter_critical_section() else {};
        defer if (guard_enabled) cs.leave();
        require_writable(false, config);
        if (chip == .esp32_s31) {
            @import("clocks/esp32_s31.zig").init_systimer();
        } else if (chip == .esp32_p4) {
            @import("clocks/esp32_p4.zig").init_systimer();
        } else {
            system.enable_clocks_and_release_reset(.{ .systimer = true });
        }

        if (chip != .esp32_c3 and !@import("compatibility.zig").has_clic) {
            // C6 TRM v1.2 §13.3 and ESP-IDF v6.1.1
            // esp_hal_systimer/esp32h2/include/hal/systimer_ll.h select XTAL with 0.
            shared.guarded_modify(microzig.interrupt, &microzig.chip.peripherals.PCR.SYSTIMER_FUNC_CLK_CONF, .{
                .SYSTIMER_FUNC_CLK_SEL = 0,
                .SYSTIMER_FUNC_CLK_EN = 1,
            });
        }

        if (is_h2) {
            // ESP-IDF v6.1.1 esp_hal_systimer/systimer_hal.c and the H2 systimer_ll.h
            // force the internal clock on before the counter is used.
            shared.guarded_modify(microzig.interrupt, &SYSTIMER.CONF, .{ .SYSTIMER_CLK_FO = 1 });
        }

        switch (config) {
            .disabled => switch (self) {
                .unit0 => shared.guarded_modify(microzig.interrupt, &SYSTIMER.CONF, .{
                    .TIMER_UNIT0_WORK_EN = 0,
                }),
                .unit1 => shared.guarded_modify(microzig.interrupt, &SYSTIMER.CONF, .{
                    .TIMER_UNIT1_WORK_EN = 0,
                }),
            },
            .disabled_if_cpu_stalled => switch (self) {
                .unit0 => shared.guarded_modify(microzig.interrupt, &SYSTIMER.CONF, .{
                    .TIMER_UNIT0_WORK_EN = 1,
                    .TIMER_UNIT0_CORE0_STALL_EN = 1,
                    .TIMER_UNIT0_CORE1_STALL_EN = 0,
                }),
                .unit1 => shared.guarded_modify(microzig.interrupt, &SYSTIMER.CONF, .{
                    .TIMER_UNIT1_WORK_EN = 1,
                    .TIMER_UNIT1_CORE0_STALL_EN = 1,
                    .TIMER_UNIT1_CORE1_STALL_EN = 0,
                }),
            },
            .enabled => switch (self) {
                .unit0 => shared.guarded_modify(microzig.interrupt, &SYSTIMER.CONF, .{
                    .TIMER_UNIT0_WORK_EN = 1,
                    .TIMER_UNIT0_CORE0_STALL_EN = 0,
                    .TIMER_UNIT0_CORE1_STALL_EN = 0,
                }),
                .unit1 => shared.guarded_modify(microzig.interrupt, &SYSTIMER.CONF, .{
                    .TIMER_UNIT1_WORK_EN = 1,
                    .TIMER_UNIT1_CORE0_STALL_EN = 0,
                    .TIMER_UNIT1_CORE1_STALL_EN = 0,
                }),
            },
        }
    }

    /// Starts a new counter epoch. Serialize the load with all readers of this unit.
    pub fn write(self: Unit, value: u52) void {
        @import("primary_guard.zig").require_primary();
        const cs = if (guard_enabled) microzig.interrupt.enter_critical_section() else {};
        defer if (guard_enabled) cs.leave();
        require_writable(true, .enabled);
        if (comptime !timeline_test) @import("systimer_load.zig").load(self, value);
        read_states[@backingInt(self)].reset_last(microzig.interrupt, value);
    }

    /// Wait against a live unit with a CPU-side poll limit. try_read also
    /// bounds each snapshot. A successful snapshot consumes at least one
    /// tick, so ticks polls suffice for a normally advancing counter.
    pub fn wait_ticks(self: Unit, start: u52, ticks: u32) error{Timeout}!void {
        @import("primary_guard.zig").require_primary();
        return wait_until(self, start, ticks, read_serialized_resident);
    }

    pub fn delay_ticks(self: Unit, ticks: u32) error{Timeout}!void {
        @import("primary_guard.zig").require_primary();
        if (ticks == 0) return;
        return self.wait_ticks(try self.try_read_serialized(), ticks);
    }

    /// `delay_ticks` for code in RAM (`.ram_text`), inlined into the caller.
    pub inline fn delay_ticks_resident(self: Unit, ticks: u32) error{Timeout}!void {
        @import("primary_guard.zig").require_primary();
        if (ticks == 0) return;
        var start: u52 = 0;
        if (!self.read_serialized_resident(&start)) return error.Timeout;
        return self.wait_ticks_resident(start, ticks);
    }

    /// `wait_ticks` for code in RAM, inlined into the caller: the same wait as `wait_until`,
    /// with each snapshot held in a scalar rather than an error-union temporary, which the
    /// compiler would copy from a flash constant.
    pub inline fn wait_ticks_resident(self: Unit, start: u52, ticks: u32) error{Timeout}!void {
        @import("primary_guard.zig").require_primary();
        return wait_until(self, start, ticks, read_serialized_resident);
    }

    /// `try_read` for code in RAM, inlined into the caller.
    pub inline fn try_read_resident(self: Unit) error{Timeout}!u52 {
        @import("primary_guard.zig").require_primary();
        return @call(.always_inline, try_read, .{self});
    }

    inline fn read_serialized_resident(self: Unit, out: *u52) bool {
        const cs = microzig.interrupt.enter_critical_section();
        defer cs.leave();
        out.* = @call(.always_inline, try_read, .{self}) catch return false;
        return true;
    }

    fn try_read_serialized(self: Unit) error{Timeout}!u52 {
        const cs = microzig.interrupt.enter_critical_section();
        defer cs.leave();
        return self.try_read();
    }

    var read_states: [2]snapshot.State = @splat(.{});

    /// Takes a bounded snapshot of an active unit with its clocks enabled.
    pub inline fn try_read(self: Unit) error{Timeout}!u52 {
        @import("primary_guard.zig").require_primary();
        return switch (self) {
            inline else => |selected| snapshot.try_read(Counter(selected){}),
        };
    }

    /// Records a failed snapshot and advances the synthetic count for panic output.
    pub fn read_or_fallback(self: Unit) u52 {
        @import("primary_guard.zig").require_primary();
        return switch (self) {
            inline else => |selected| read_states[@backingInt(selected)].read_or_fallback(microzig.interrupt, clock_io(selected)),
        };
    }

    /// Panics on the first failed snapshot. Later reads advance a synthetic count.
    pub fn read(self: Unit) u52 {
        @import("primary_guard.zig").require_primary();
        return switch (self) {
            inline else => |selected| read_states[@backingInt(selected)].read(microzig.interrupt, clock_io(selected), selected),
        };
    }

    pub fn read_extended(self: Unit) u64 {
        @import("primary_guard.zig").require_primary();
        return switch (self) {
            inline else => |selected| read_states[@backingInt(selected)].read_extended(microzig.interrupt, clock_io(selected), fail_snapshot(selected), false, false),
        };
    }

    pub fn read_extended_or_fallback(self: Unit) u64 {
        @import("primary_guard.zig").require_primary();
        return switch (self) {
            inline else => |selected| read_states[@backingInt(selected)].read_extended(microzig.interrupt, clock_io(selected), fail_snapshot(selected), true, false),
        };
    }

    /// Called with interrupts masked by the tick ISR.
    pub inline fn refresh_timeline(comptime self: Unit) void {
        @import("primary_guard.zig").require_primary();
        read_states[@backingInt(self)].refresh(clock_io(self));
    }

    /// `read` inlined into its caller, for code in RAM (`.ram_text`). A failed first snapshot
    /// leaves RAM only to panic, through `fail_snapshot`.
    pub inline fn read_resident(self: Unit) u52 {
        @import("primary_guard.zig").require_primary();
        return switch (self) {
            inline else => |selected| read_states[@backingInt(selected)].read_resident(microzig.interrupt, clock_io(selected), fail_snapshot(selected)),
        };
    }

    /// `read_resident` for a comptime unit with a caller-chosen failure path.
    pub inline fn read_raw_resident(comptime self: Unit, comptime fail: fn () noreturn) u52 {
        @import("primary_guard.zig").require_primary();
        return read_states[@backingInt(self)].read_resident(microzig.interrupt, clock_io(self), fail);
    }

    /// `read_extended` inlined into its caller, for code in RAM. A failed first snapshot
    /// calls `fail`, or panics through `fail_snapshot` when `fail` is null.
    pub inline fn read_extended_resident(comptime self: Unit, comptime fail: ?fn () noreturn) u64 {
        @import("primary_guard.zig").require_primary();
        return read_states[@backingInt(self)].read_extended(microzig.interrupt, clock_io(self), fail orelse fail_snapshot(self), false, true);
    }

    pub inline fn try_read_extended_resident(comptime self: Unit) ?u64 {
        @import("primary_guard.zig").require_primary();
        return read_states[@backingInt(self)].try_read_extended(microzig.interrupt, clock_io(self));
    }

    /// Short snapshot attempt for a deadline whose final check must share
    /// the caller's critical section with the action it guards.
    pub inline fn try_read_extended_masked(comptime self: Unit, stats: anytype, out: *u64) bool {
        @import("primary_guard.zig").require_primary();
        return read_states[@backingInt(self)].try_read_extended_masked(stats, clock_io(self), out);
    }

    fn fail_snapshot(comptime selected: Unit) fn () noreturn {
        return struct {
            noinline fn fail() noreturn {
                @branchHint(.cold);
                std.debug.panic("SYSTIMER {t} snapshot timed out", .{selected});
            }
        }.fail;
    }
};

const timeline_test = @import("builtin").is_test and @hasDecl(microzig, "radio_test");

inline fn clock_io(comptime selected: Unit) if (timeline_test) *TestTimeline.Fake else Counter(selected) {
    return if (timeline_test) &TestTimeline.counter else .{};
}

/// Unit 0 input for host tests of the extended clock and the tick ISR.
pub const TestTimeline = struct {
    var counter: Fake = .{};

    const Fake = struct {
        next: u52 = 0,
        step: u52 = 1,
        stopped: bool = false,
        requests: usize = 0,
        latched: u52 = 0,

        pub fn request(self: *Fake) void {
            @import("primary_guard.zig").require_primary();
            self.requests += 1;
            self.latched = self.next;
            self.next +%= self.step;
        }

        pub fn wait_valid(self: *Fake, _: u32) bool {
            @import("primary_guard.zig").require_primary();
            return !self.stopped;
        }

        pub fn snapshot(self: *Fake, _: u32) ?u52 {
            @import("primary_guard.zig").require_primary();
            return self.latched;
        }
    };

    pub fn reset() void {
        comptime std.debug.assert(timeline_test);
        Unit.read_states[0] = .{};
        counter = .{};
    }

    pub fn set_samples(next: u52, step: u52) void {
        counter.next = next;
        counter.step = step;
    }

    pub fn seed_ticks(ticks: u64) void {
        Unit.read_states[0] = .{
            .seeded = true,
            .revolution = @intCast(ticks >> 52),
            .last = @truncate(ticks),
        };
        set_samples(@truncate(ticks), 1);
    }

    pub fn set_stopped(stopped: bool) void {
        counter.stopped = stopped;
    }

    pub fn requests() usize {
        return counter.requests;
    }
};

inline fn wait_until(counter: anytype, start: u52, ticks: u32, comptime read: anytype) error{Timeout}!void {
    if (ticks == 0) return;
    for (0..ticks) |_| {
        var now: u52 = 0;
        if (!read(counter, &now)) return error.Timeout;
        if (snapshot.elapsed_at_least(start, now, ticks)) return;
    }
    return error.Timeout;
}

test "counter wait times out without progress and accepts native rollover" {
    const Fake = struct {
        value: u52,
        step: u52,
        reads: usize = 0,

        fn read(self: *@This(), out: *u52) bool {
            self.reads += 1;
            self.value +%= self.step;
            out.* = self.value;
            return true;
        }
    };
    var stopped: Fake = .{ .value = 5, .step = 0 };
    try std.testing.expectError(error.Timeout, wait_until(&stopped, 5, 4, Fake.read));
    try std.testing.expectEqual(4, stopped.reads);
    var behind: Fake = .{ .value = 4, .step = 0 };
    try std.testing.expectError(error.Timeout, wait_until(&behind, 5, 4, Fake.read));
    try std.testing.expectEqual(4, behind.reads);
    var running: Fake = .{ .value = std.math.maxInt(u52), .step = 1 };
    try wait_until(&running, running.value, 4, Fake.read);
    try std.testing.expectEqual(3, running.value);
}

/// Low-level snapshot IO, also used by the debugger attach probe.
pub fn Counter(comptime selected: Unit) type {
    const name = switch (selected) {
        .unit0 => "UNIT0",
        .unit1 => "UNIT1",
    };
    const op = &@field(SYSTIMER.*, name ++ "_OP");
    const lo = &@field(SYSTIMER.*, name ++ "_VALUE_LO");
    const hi = &@field(SYSTIMER.*, name ++ "_VALUE_HI");
    const Op = @TypeOf(op.*).underlying_type;

    return struct {
        const Self = @This();

        const valid_shift = 31 - @bitOffsetOf(Op, "TIMER_" ++ name ++ "_VALUE_VALID");
        const update_bit: u32 = 1 << @bitOffsetOf(Op, "TIMER_" ++ name ++ "_UPDATE");

        pub inline fn request(_: Self) void {
            @import("primary_guard.zig").require_primary();
            asm volatile (
                \\ li t0, %[address]
                \\ li t1, %[update]
                \\ sw t1, 0(t0)
                :
                : [address] "i" (@intFromPtr(op)),
                  [update] "i" (update_bit),
                : .{ .x5 = true, .x6 = true, .x10 = true, .memory = true });
        }

        /// Polls VALUE_VALID with a0 free and a fresh immediate address per read.
        pub inline fn wait_valid(self: Self, comptime limit: u32) bool {
            @import("primary_guard.zig").require_primary();
            return self.poll_valid(limit, false) != 0;
        }

        /// Returns zero on exhaustion, otherwise the poll number when counting
        /// is enabled or one when only the VALID result is needed.
        pub inline fn poll_valid(_: Self, comptime limit: u32, comptime count: bool) u32 {
            @import("primary_guard.zig").require_primary();
            comptime std.debug.assert(limit > 0);
            return asm volatile (
                \\ li t2, %[limit]
                \\ 1:
                \\ li t0, %[address]
                \\ lw t1, 0(t0)
                \\ slli t1, t1, %[shift]
                \\ bltz t1, 2f
                \\ addi t2, t2, -1
                \\ bnez t2, 1b
                \\ li %[ok], 0
                \\ j 3f
                \\ 2:
            ++ "\n" ++ (if (count)
                \\ neg %[ok], t2
                \\ addi %[ok], %[ok], %[limit_plus_one]
            else
                \\ li %[ok], 1
            ) ++ "\n" ++
                \\ 3:
                : [ok] "=r" (-> u32),
                : [address] "i" (@intFromPtr(op)),
                  [limit] "i" (limit),
                  [shift] "i" (valid_shift),
                  [limit_plus_one] "i" (if (count) limit + 1 else 0),
                : .{ .x5 = true, .x6 = true, .x7 = true, .x10 = true, .memory = true });
        }

        /// Reads LO, HI, LO until the two LO reads agree, up to `limit` times,
        /// in one asm block like `wait_valid`.
        pub inline fn snapshot(_: Self, comptime limit: u32) ?u52 {
            @import("primary_guard.zig").require_primary();
            comptime std.debug.assert(limit > 0);
            var high_word: u32 = undefined;
            var low_word: u32 = undefined;
            const ok = asm volatile (
                \\ li t2, %[limit]
                \\ li t0, %[lo]
                \\ lw t1, 0(t0)
                \\ 1:
                \\ li t0, %[hi]
                \\ lw %[high], 0(t0)
                \\ li t0, %[lo]
                \\ lw %[low], 0(t0)
                \\ beq t1, %[low], 2f
                \\ mv t1, %[low]
                \\ addi t2, t2, -1
                \\ bnez t2, 1b
                \\ li %[ok], 0
                \\ j 3f
                \\ 2:
                \\ li %[ok], 1
                \\ 3:
                : [ok] "=&r" (-> u32),
                  [high] "=&r" (high_word),
                  [low] "=&r" (low_word),
                : [lo] "i" (@intFromPtr(lo)),
                  [hi] "i" (@intFromPtr(hi)),
                  [limit] "i" (limit),
                : .{ .x5 = true, .x6 = true, .x7 = true, .x10 = true, .memory = true });
            if (ok == 0) return null;
            const high_bits: u20 = @truncate(high_word);
            return (@as(u52, high_bits) << 32) | low_word;
        }

        pub inline fn read_op(_: Self) Op {
            @import("primary_guard.zig").require_primary();
            return read_register(op);
        }

        pub inline fn valid(self: Self) bool {
            @import("primary_guard.zig").require_primary();
            return @field(self.read_op(), "TIMER_" ++ name ++ "_VALUE_VALID") != 0;
        }

        pub inline fn low(_: Self) u32 {
            @import("primary_guard.zig").require_primary();
            return @field(read_register(lo), "TIMER_" ++ name ++ "_VALUE_LO");
        }

        pub inline fn high(_: Self) u20 {
            @import("primary_guard.zig").require_primary();
            return @field(read_register(hi), "TIMER_" ++ name ++ "_VALUE_HI");
        }
    };
}

// A debugger attach can write 0x20000000 into a0 (x10) (#92). Like the
// batched accesses used by the snapshot path, these single reads (for
// `read_op`, `valid`, `low`, `high`) build the address inside their own asm
// block and declare a0 clobbered.
inline fn read_register(comptime register: anytype) @TypeOf(register.*).underlying_type {
    const raw = asm volatile (
        \\ li %[value], %[address]
        \\ lw %[value], 0(%[value])
        : [value] "=r" (-> u32),
        : [address] "i" (@intFromPtr(register)),
        : .{ .x10 = true, .memory = true });
    return @bitCast(raw);
}

pub const Alarm = enum(u2) {
    alarm0,
    alarm1,
    alarm2,

    pub fn set_enabled(self: Alarm, enable: bool) void {
        @import("primary_guard.zig").require_primary();
        const en = @intFromBool(enable);
        switch (self) {
            .alarm0 => shared.guarded_modify(microzig.interrupt, &SYSTIMER.CONF, .{ .TARGET0_WORK_EN = en }),
            .alarm1 => shared.guarded_modify(microzig.interrupt, &SYSTIMER.CONF, .{ .TARGET1_WORK_EN = en }),
            .alarm2 => shared.guarded_modify(microzig.interrupt, &SYSTIMER.CONF, .{ .TARGET2_WORK_EN = en }),
        }
    }

    pub fn set_unit(self: Alarm, unit_: Unit) void {
        @import("primary_guard.zig").require_primary();
        const conf = self.target_conf_reg();
        conf.modify(.{ .TARGET0_TIMER_UNIT_SEL = @backingInt(unit_) });
    }

    pub const Mode = enum {
        target,
        period,
    };

    /// To start periodic alarms, call `set_period`, `set_mode(.target)` and then
    /// `set_mode(.period)`, also when the mode is `.period` already (ESP32-H2 TRM v1.2 §12.5.3).
    /// On the H2, an alarm started a second time without this change stops after one interrupt.
    pub fn set_mode(self: Alarm, mode: Mode) void {
        @import("primary_guard.zig").require_primary();
        const conf = self.target_conf_reg();
        conf.modify(.{ .TARGET0_PERIOD_MODE = @intFromBool(mode == .period) });
    }

    pub fn set_period(self: Alarm, value: u26) void {
        @import("primary_guard.zig").require_primary();
        const conf = self.target_conf_reg();
        const comp_load = self.comp_load_reg();

        conf.modify(.{
            .TARGET0_PERIOD = value,
        });

        comp_load.write(.{
            .TIMER_COMP0_LOAD = 1,
        });
    }

    pub fn set_target(self: Alarm, value: u52) void {
        @import("primary_guard.zig").require_primary();
        const target_lo: @TypeOf(&SYSTIMER.TARGET0_LO) = switch (self) {
            .alarm0 => &SYSTIMER.TARGET0_LO,
            .alarm1 => @ptrCast(&SYSTIMER.TARGET1_LO),
            .alarm2 => @ptrCast(&SYSTIMER.TARGET2_LO),
        };
        const target_hi: @TypeOf(&SYSTIMER.TARGET0_HI) = switch (self) {
            .alarm0 => &SYSTIMER.TARGET0_HI,
            .alarm1 => @ptrCast(&SYSTIMER.TARGET1_HI),
            .alarm2 => @ptrCast(&SYSTIMER.TARGET2_HI),
        };
        const comp_load = self.comp_load_reg();

        target_lo.write(.{ .TIMER_TARGET0_LO = @intCast(value & 0xffff_ffff) });
        target_hi.write(.{ .TIMER_TARGET0_HI = @intCast(value >> 32) });

        comp_load.write(.{
            .TIMER_COMP0_LOAD = 1,
        });
    }

    pub fn interrupt_source(self: Alarm) microzig.cpu.interrupt.Source {
        return switch (self) {
            .alarm0 => .systimer_target0,
            .alarm1 => .systimer_target1,
            .alarm2 => .systimer_target2,
        };
    }

    pub fn set_interrupt_enabled(self: Alarm, enable: bool) void {
        @import("primary_guard.zig").require_primary();
        switch (self) {
            .alarm0 => shared.guarded_modify(microzig.interrupt, &SYSTIMER.INT_ENA, .{ .TARGET0_INT_ENA = @intFromBool(enable) }),
            .alarm1 => shared.guarded_modify(microzig.interrupt, &SYSTIMER.INT_ENA, .{ .TARGET1_INT_ENA = @intFromBool(enable) }),
            .alarm2 => shared.guarded_modify(microzig.interrupt, &SYSTIMER.INT_ENA, .{ .TARGET2_INT_ENA = @intFromBool(enable) }),
        }
    }

    pub inline fn clear_interrupt(self: Alarm) void {
        @import("primary_guard.zig").require_primary();
        // Write-one-to-clear strobes (ESP32-H2 TRM v1.2 §12.7 lists the same
        // fields as the C3 and C6).
        switch (self) {
            .alarm0 => SYSTIMER.INT_CLR.write(.{ .TARGET0_INT_CLR = 1 }),
            .alarm1 => SYSTIMER.INT_CLR.write(.{ .TARGET1_INT_CLR = 1 }),
            .alarm2 => SYSTIMER.INT_CLR.write(.{ .TARGET2_INT_CLR = 1 }),
        }
    }

    fn target_conf_reg(self: Alarm) @TypeOf(&SYSTIMER.TARGET0_CONF) {
        return switch (self) {
            .alarm0 => &SYSTIMER.TARGET0_CONF,
            .alarm1 => @ptrCast(&SYSTIMER.TARGET1_CONF),
            .alarm2 => @ptrCast(&SYSTIMER.TARGET2_CONF),
        };
    }

    fn comp_load_reg(self: Alarm) @TypeOf(&SYSTIMER.COMP0_LOAD) {
        return switch (self) {
            .alarm0 => &SYSTIMER.COMP0_LOAD,
            .alarm1 => @ptrCast(&SYSTIMER.COMP1_LOAD),
            .alarm2 => @ptrCast(&SYSTIMER.COMP2_LOAD),
        };
    }
};
