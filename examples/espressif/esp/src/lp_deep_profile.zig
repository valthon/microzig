const microzig = @import("microzig");
pub const variant = @import("lp_deep_options").variant;
pub const uart_deep = variant == .uart_irq or variant == .uart_pmu;
pub const gpio_deep = variant == .gpio or variant == .pulse;
pub const paired = uart_deep or gpio_deep or switch (variant) {
    .independent_wake, .i2c, .lp_irq_uart, .lp_irq_gpio => true,
    else => false,
};
pub const needs_debugger = switch (variant) {
    .debug_attached, .debug_irq_attached, .debug_pmu_attached => true,
    else => false,
};
pub const shared_irq = switch (variant) {
    .hp_irq_awake_both, .hp_irq_awake_masked => .awake,
    .hp_irq_attach_both, .hp_irq_attach_masked => .attach,
    .hp_irq_rollback_both, .hp_irq_rollback_masked => .rollback,
    else => .none,
};
pub const mask_software_first = switch (variant) {
    .hp_irq_awake_masked, .hp_irq_attach_masked, .hp_irq_rollback_masked => true,
    else => false,
};
pub const lp_irq_bench = switch (variant) {
    .lp_irq_kick, .lp_irq_uart, .lp_irq_gpio, .lp_irq_timer, .debug_irq_attached => true,
    else => false,
};
pub const irq_timer = variant == .lp_irq_timer or variant == .debug_irq_attached;
pub const debugger = variant == .debug_attached or variant == .debug_detached;
pub const stop_race = variant == .stop_pmu_race or variant == .stop_pmu_race_wake;
pub const stop_phase: enum { none, running, wfi, pmu, faulted } = switch (variant) {
    .stop_running => .running,
    .stop_waiting => .wfi,
    .stop_pmu, .stop_pmu_race, .stop_pmu_race_wake => .pmu,
    .stop_faulted => .faulted,
    else => .none,
};
pub const stop = stop_phase != .none;
const Descriptor = @typeInfo(@TypeOf(@as(microzig.Options, .{}).hal.lp_companion_descriptor)).optional.child;
pub const descriptor: Descriptor = switch (variant) {
    .timer_irq, .lp_irq_timer, .debug_irq_attached, .i2c, .trap, .panic, .safety_panic, .unhandled_irq, .unowned_source, .fault_before_deadline, .fault_after_deadline => .{
        .target1 = true,
        .i2c = variant == .i2c,
        .uart = if (variant == .unhandled_irq) .{ .fault_output = true } else null,
    },
    .timer_pmu, .debug_pmu_attached => .{ .target1 = true, .pmu_sleep = true },
    .uart_irq, .uart_pmu, .lp_irq_uart, .uart_calibration_timeout => .{
        .uart = .{ .match = .{ 'L', 'P', '!' } },
        .target1 = true,
        .pmu_sleep = variant == .uart_pmu,
        .inputs = if (uart_deep) 5 else 4,
        .outputs = if (uart_deep) 0xa else 2,
        .pull_down = if (uart_deep) 5 else 4,
    },
    .gpio, .pulse, .lp_irq_gpio => .{ .inputs = 4, .pull_down = 4, .rising = 4, .outputs = if (gpio_deep) 1 else 0 },
    .independent_wake => .{ .inputs = 4, .outputs = 1, .pull_down = 4, .rising = 4, .ext1 = 8 },
    .attach, .mismatch, .power_cycle => .{ .inputs = 4, .pull_down = 4, .rising = 4, .ext1 = 8 },
    .debug_attached, .debug_detached => .{ .pmu_sleep = true, .debug_pmu_sleep = true },
    .stop_pmu, .stop_pmu_race, .stop_pmu_race_wake, .stop_faulted => .{ .pmu_sleep = true },
    else => .{},
};

pub const starts: *volatile u32 = @ptrFromInt(0x5000_3f40);
pub const count: *volatile u32 = @ptrFromInt(0x5000_3f44);
pub const stage: *volatile u32 = @ptrFromInt(0x5000_3f48);
pub const ready: *volatile u32 = @ptrFromInt(0x5000_3f4c);
pub const observed: *volatile u32 = @ptrFromInt(0x5000_3f50);
pub const irq_entries: *volatile u32 = @ptrFromInt(0x5000_3f54);
pub const acknowledgements: *volatile u32 = @ptrFromInt(0x5000_3f78);
pub const trap_csrs: *volatile [3]u32 = @ptrFromInt(0x5000_3f7c);
pub const uart_retry_captures: *volatile u32 = @ptrFromInt(0x5000_3f88);
pub const pmu_restarts: *volatile u32 = @ptrFromInt(0x5000_3f8c);
pub const pmu_continuations: *volatile u32 = @ptrFromInt(0x5000_3f90);
pub const pmu_requests: *volatile u32 = @ptrFromInt(0x5000_3fd0);
pub const boundary_gpio_captures: *volatile u32 = @ptrFromInt(0x5000_3f94);
pub const canary_attempt: *volatile u32 = @ptrFromInt(0x5000_3fc8);
pub const canary_entered: *volatile u32 = @ptrFromInt(0x5000_3fc4);
// The paired UART PMU trial retains its HP witnesses through HP resets.
pub const uart_pmu_clock_starts: *volatile u32 = canary_entered;
// The recovery canary and paired trials are mutually exclusive.
pub const canary_id: *volatile u64 = @ptrFromInt(0x5000_3fb8);
pub const canary_usb_timeout: *volatile u32 = @ptrFromInt(0x5000_3fc0);

// Canary-only aliases of UART, PMU and paired-trial scratch words.
pub const CanaryTrace = struct {
    pub const reset_entries_address = 0x5000_3fac;
    pub const trap_context_address = 0x5000_3f88;
    pub const reset_entries: *volatile u32 = @ptrFromInt(reset_entries_address);
    pub const progress: *volatile u32 = @ptrFromInt(0x5000_3fa4);
    pub const progress_cycle: *volatile u32 = @ptrFromInt(0x5000_3fa8);
    pub const fault: *volatile FaultContext = @ptrFromInt(trap_context_address);

    pub const FaultContext = extern struct {
        // The naked trap entry writes the first three words.
        ra: u32,
        sp: u32,
        mcycle: u32,
        progress: u32,
        lp_raw: u32,
        clk_state: u32,
        progress_cycle: u32,
    };

    pub const Step = enum(u3) {
        command,
        witness,
        sleep_start,
        xtal_off,
        entered,
        pmu_sleep,
        wfi,
        park,
    };

    pub inline fn mark(step: Step, cycle: u32) void {
        const index: u32 = @backingInt(step);
        const seen = (progress.* & 0xff) | (@as(u32, 1) << @backingInt(step));
        progress_cycle.* = cycle;
        progress.* = ((index + 1) << 8) | seen;
        fence();
    }
};

pub const uart_entry_witness: *volatile u32 = @ptrFromInt(0x5000_3f98);
pub const uart_entry_request: *volatile u32 = @ptrFromInt(0x5000_3fa0);
pub const uart_nonmatch_sent: *volatile u32 = @ptrFromInt(0x5000_3f9c);
pub const trial_tag: *volatile u32 = @ptrFromInt(0x5000_3fcc);
pub const trial_id: *volatile [32]u8 = @ptrFromInt(0x5000_3fa4);
pub const fault_sp: *volatile u32 = @ptrFromInt(0x5000_3f74);
pub const saved: *volatile u32 = @ptrFromInt(0x5000_3f58);
pub const stamp: *volatile u32 = @ptrFromInt(0x5000_3f5c);
pub const witness: *volatile u32 = @ptrFromInt(0x5000_3f60);
// timer_pmu and the UART rearm witness use separate images.
pub const timer_hold_request = witness;
pub const timer_hold_vector_request = stamp;
pub const hp_timer_wake = 1 << 4; // TRM v1.2 Table 12.4-1, HP target 0.

// The stop and timer cases use separate images.
pub const heartbeat = stamp;
pub const timer_sleep_sample: *volatile TimerSleepSample = @ptrFromInt(0x5000_3f94);
pub const TimerSleepSample = extern struct {
    live: u32,
    state: u32,

    pub const State = packed struct(u32) {
        backed_up: bool,
        target_armed: bool,
        request: u30,
    };
};

pub const irq_captures: *volatile [4]u32 = @ptrFromInt(0x5000_3f64);

pub const command = struct {
    pub const uart_entry = 7;
    pub const uart_entry_again = 8;
    pub const timer = 1;
    pub const timer_again = 2;
    pub const report = 3;
    pub const report_again = 4;
    pub const trap = 5;
    pub const hold_running = 6;
    pub const deep_entry = 9;
    pub const boundary_pair = 10;
    pub const recovery_canary = 11;
    pub const timer_hold = 12;
};

pub fn fence() void {
    asm volatile ("fence iorw, iorw" ::: .{ .memory = true });
}
