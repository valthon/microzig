//! Stationary portable IEEE 802.15.4 handle for the ESP32-C6/H2. Public calls
//! are serialized by the owning task. The masked route also serves slot 29.
const std = @import("std");
const microzig = @import("microzig");
const Cutoff = @import("../ieee802154_coex.zig").Cutoff;
const common = @import("../../radio.zig");
const core = @import("portable_core.zig");
const fault_record_types = @import("portable_fault_record.zig");
const Operation = @import("portable_queue.zig").Operation;
const calls = @import("portable_calls.zig");
const enhanced_mac = @import("portable_enhanced.zig");
const entropy = @import("portable_entropy.zig");
const rng = @import("../../rng.zig");
const mac = @import("portable_mac.zig");
const qualification = @import("portable_qualification.zig");
const irq_load = @import("portable_irq_load.zig");
const trace = @import("portable_trace.zig");
const lifecycle = @import("portable_lifecycle.zig");
const variant = @import("portable_variant.zig");
const pause = @import("../ieee802154_pause.zig");
const callbacks = @import("../callback_context.zig");
const heap_record = @import("../heap_record.zig");
const pair_admission = @import("../ieee802154_admission.zig");
/// The least `cpu.interrupt_stack.size` for this image's options and optimize mode.
pub const minimum_interrupt_stack = @import("stacks.zig").interrupt(core.enhanced, @import("builtin").mode);
pub const has_crc_injection = variant.has_crc_injection;
pub const CompareTrial = mac.CompareTrial;
pub const TraceSample = trace.TraceSample;
pub const Bench = mac.Bench;
pub const TracePoint = trace.TracePoint;
pub const CcaCharges = trace.CcaCharges;
pub const FilterProbe = mac.FilterProbe;
pub const SfdBracket = mac.SfdBracket;
pub const Bench_K = mac.Bench_K;
pub const LaunchBench = mac.LaunchBench;
pub const LaunchProbe = mac.LaunchProbe;
pub const AckBench = mac.AckBench;
/// The oldest END that an enhanced ACK may answer (esp-openthread.md table 5).
pub const ack_budget_us = enhanced_mac.ack_timing(variant.is_h2).budget();
/// The longest ACK, from the service sample to its end.
pub const own_ack_air_us = core.own_ack_air_us;
pub const LaunchMark = enhanced_mac.LaunchMark;
pub const timed_stage_lead_us = enhanced_mac.timed_stage_lead_us;
pub const irq_entry_allowance_us = enhanced_mac.irq_entry_allowance_us;
pub const timed_stage_work_us = enhanced_mac.timed_stage_work_us;
pub const tx_preparation_lead_us = enhanced_mac.tx_preparation_lead_us;
pub const timed_launch_margin_us = enhanced_mac.timed_launch_margin_us;
pub const timed_launch_skew_us = enhanced_mac.timed_launch_skew_us;
pub const window_service_guard_us = enhanced_mac.window_service_guard_us;
pub const tx_command_late_tolerance_us = enhanced_mac.tx_command_late_tolerance_us;
pub const tx_launch_steps_us = enhanced_mac.tx_launch_steps_us;
pub const section_us = enhanced_mac.section_us;
pub const tx_section_us = enhanced_mac.tx_section_us;
pub const window_open_lead_us = enhanced_mac.window_open_lead_us;
pub const window_close_latency_us = enhanced_mac.window_close_latency_us;
pub const rx_ramp_us = enhanced_mac.rx_ramp_us;
pub const TickSpan = mac.TickSpan;
/// What can keep the driver Busy, for the timed-launch bench.
pub const Occupancy = struct {
    phase: core.Phase,
    owned: bool,
    sfd_us: ?u64,
    terminal_role: ?core.Role,
    terminal_us: u64,
    tx_dma_live: bool,
    tx_credit: ?u8,
};
/// The chip values of a shared radio image, for the coexistence benches.
pub const coex_chip = @import("../coex_chip.zig");
pub const k_budget_us = coex_chip.values.k_budget_us;
pub const rx_hold_us = core.rx_hold_us;
/// The shared reset bench's owed stimulus wait record.
pub const OwedWait = core.OwedWait;
pub const IRQ_Load = irq_load.Load;
pub const park_lost_to_hold = core.park_lost_to_hold;
/// Indexes `GrantCounts` from `Radio.coex_grant_counts`.
pub const CoexLoss = @import("../ieee802154_coex.zig").Loss;

/// Launch tick to `tx_at_us`.
pub fn timed_launch_offset_us(chained: bool) u32 {
    return enhanced_mac.timed_launch_offset_us(variant.is_h2, chained);
}

const Interface = microzig.drivers.base.IEEE802154_Radio;
const irq = microzig.cpu.interrupt;
const rtos = microzig.options.hal.rtos;
pub const Options = struct {
    wake: @import("../../system/esp32_c6.zig").CPU_Interrupt,
    instrumented: bool = false,
    // ESP-IDF v6.1.1 OPENTHREAD_CSL_ACCURACY and CSL_UNCERTAIN defaults.
    clock_accuracy: Interface.ClockAccuracy = .{ .ppm = 50, .uncertainty_10us = 50 },
    /// In an image with Wi-Fi, how long the radio sleeps before it gives its share of the air time
    /// to Wi-Fi. Null keeps the share through Sleep, as ESP-IDF does.
    sleep_release_us: ?u32 = 10_000,
};

const root = @import("root");
const option: Options = if (@hasDecl(root, "esp_ieee802154_portable"))
    root.esp_ieee802154_portable
else
    @compileError("declare esp_ieee802154_portable in the image root to use the portable radio");
const Executor = mac.Executor(option.wake, option.instrumented);
const Lifecycle = lifecycle.Adapter(Radio, struct {
    pub const RfBinding = variant.NativeRf;
    pub const mask = microzig.interrupt.enter_critical_section;

    pub fn route_busy(_: *Radio) bool {
        return irq.get_mapped_interrupt(.zb_mac) != null or
            irq.get_mapped_interrupt(option.wake.source()) != null or irq.is_enabled(mac.slot);
    }

    pub fn routed(self: *Radio) bool {
        return self.executor.routed;
    }

    pub fn rf_hardware(_: *Radio) RfBinding.Hardware {
        return .{};
    }

    pub fn rf_started(self: *Radio, offset: i8) void {
        self.executor.rf_started(offset, &self.rf.lease);
    }

    pub fn configure_mac(self: *Radio) void {
        self.executor.configure_enabled_mac();
    }

    pub fn rf_stopping(self: *Radio) void {
        self.executor.rf_stopping();
    }

    pub fn claim_pair(_: *Radio) error{Busy}!void {
        try pair_admission.start_portable();
    }

    pub fn start_pair_rf(self: *Radio) error{HardwareFault}!i8 {
        return self.rf.lease.start(.{});
    }

    pub fn abort_pair_startup(self: *Radio) void {
        // Startup never acquired the IRQs. Release the vote and RF lease
        // without testing, masking or unmapping a foreign route.
        if (!self.rf.enabled) return pair_admission.finish_portable();
        pair_admission.rf_transition.lock();
        defer if (comptime pause.selected) pair_admission.unlock_rf_transition() else pair_admission.rf_transition.unlock();
        self.unenroll_pair();
        self.stop_pair_rf();
        pair_admission.finish_portable();
    }

    pub fn release_pair_idle(self: *Radio) void {
        self.release_pair_rf();
    }

    pub fn prepare_pair_mac_locked(self: *Radio) error{HardwareFault}!void {
        self.executor.startup_fault = false;
        const reset = self.executor.pair_reset(&self.state, true);
        // An earlier clock fault does not explain this reset's readback.
        if (reset == .clock_stalled) return error.HardwareFault;
        if (reset != .verified or !self.executor.pair_ready())
            @panic("shared radio 802.15.4 startup reset readback failed");
        self.executor.configure_enabled_mac();
        if (!self.executor.pair_ready()) @panic("shared radio 802.15.4 startup configuration readback failed");
    }

    pub fn enroll_pair(self: *Radio) error{HardwareFault}!void {
        const rc = @import("../coex.zig").pair_enable(.ieee802154);
        if (rc != 0) {
            std.log.err("COEX enable_pair pair_enable(.ieee802154) rc={d}", .{rc});
            return error.HardwareFault;
        }
        @import("../ieee802154_coex.zig").esp_coex_ieee802154_status_enable();
        self.enrolled = true;
        pause.status_enrolled(true);
    }

    pub fn verify_pair_retired_locked(self: *Radio) error{HardwareFault}!void {
        if (!self.executor.park_retired()) @panic("shared radio 802.15.4 startup retirement readback failed");
    }

    pub fn enable_pair_mac_locked(self: *Radio) Interface.Error!void {
        return as_void(self.dispatch_locked(.{ .enable = true }));
    }
});

const radios = microzig.options.hal.radio.radios;
const image: qualification.Image = .{
    .is_h2 = variant.is_h2,
    .mode = @import("builtin").mode,
    .coexistence = variant.pair,
    .triple = variant.pair and radios.wifi and radios.ble,
    .fault_record = core.recording,
    .launch_bench = mac.launch_bench,
};
/// Whether this image can offer timed TX and receive windows. `Radio.init`
/// also requires the CPU clock that their budgets were measured at.
pub const timing_qualified = core.enhanced and image.qualified();

fn cpu_frequency() ?u32 {
    if (!variant.is_h2) return @import("../../clocks/esp32_c6_pll.zig").read_cpu_frequency();
    const clocks = @import("../../clocks/esp32_h2.zig").read_frequencies() orelse return null;
    return clocks.cpu_clk_freq;
}

extern const __esp154_portable_iram: u8;

var owner: ?*Radio = null;
var releasing = false;
var irq_load_counts: if (irq_load.enabled) irq_load.Load else void = if (irq_load.enabled) .{} else {};

pub const interrupt_handler: microzig.cpu.InterruptHandler = .{ .c = irq_entry };

fn irq_entry(_: *microzig.cpu.TrapFrame) linksection(".ram_text") callconv(.c) void {
    // Slot 29 has highest priority and the ESP RISC-V trampoline keeps MIE masked.
    const self = owner orelse return;
    if (!self.executor.routed) return;
    const load_start = if (irq_load.enabled) .{ .cycles = microzig.cpu.csr.mpccr.read_raw(), .mark = self.irq_load_mark() } else {};
    defer if (irq_load.enabled) {
        const class = irq_load.classify(load_start.mark, self.irq_load_mark());
        irq_load_counts.spans[@backingInt(class)].add(microzig.cpu.csr.mpccr.read_raw() -% load_start.cycles);
    };
    defer if (mac.ack_bench) self.ack_bench().leave(&self.executor, &self.state, self.executor.bench_cycle_count(), 0, 0);
    if (@hasDecl(@import("root"), "esp_ieee802154_usj_overlap"))
        self.executor.bench.usj_overlap = @import("root").esp_ieee802154_usj_overlap();
    self.executor.set_dispatch_origin(.slot29);
    self.executor.mark_interrupt(true);
    defer {
        self.executor.mark_interrupt(false);
        self.executor.set_dispatch_origin(.foreground);
        if (@hasDecl(@import("root"), "esp_ieee802154_usj_overlap")) self.executor.bench.usj_overlap = false;
    }
    self.executor.begin_service();
    self.state.dispatch_interrupt(&self.executor);
    self.executor.end_service(&self.state, .interrupt);
}

pub const Radio = struct {
    state: core.State = .{},
    executor: Executor = .{},
    rf: Lifecycle.Rf = .{},
    enrolled: if (variant.pair) bool else void = if (variant.pair) false else {},

    pub const InitError = if (variant.exclusive_h2) Interface.Error || std.mem.Allocator.Error else Interface.Error || common.InitError;

    /// Initialize this stationary handle and reserve the route. Enable
    /// acquires the PHY and maps the two interrupt sources. Timed TX and
    /// receive windows are offered only at the CPU clock they were measured
    /// at, read here: 80 MHz or more on a standalone C6, 160 MHz on a C6 shared
    /// with Wi-Fi or BLE, 96 MHz on an H2 that is not shared. The
    /// application must not lower it until `deinit`.
    pub fn init(self: *Radio, allocator: std.mem.Allocator) InitError!void {
        // Require the linker layout that keeps the compiler's anonymous
        // ISR constants in RAM with the executable code.
        asm volatile (""
            :
            : [layout] "r" (&__esp154_portable_iram),
        );
        comptime {
            if (!microzig.options.hal.radio.radios.ieee802154)
                @compileError("portable IEEE 802.15.4 requires hal.radio.radios.ieee802154");
            irq.expect_handler(mac.slot, interrupt_handler);
            if (!variant.exclusive_h2 and microzig.options.hal.radio.interrupt == mac.slot)
                @compileError("portable IEEE 802.15.4 reserves CPU interrupt 29");
            if (variant.exclusive_h2 and option.wake == microzig.hal.phy_scheduler_options.cpu_interrupt)
                @compileError("portable IEEE 802.15.4 wake collides with the H2 PHY scheduler");
            if (!variant.exclusive_h2 and rtos.enable and (rtos.interrupt == mac.slot or rtos.cpu_interrupt == option.wake))
                @compileError("portable IEEE 802.15.4 IRQ resources collide with RTOS");
            const interrupt_stack = microzig.options.cpu.interrupt_stack;
            if (interrupt_stack.enable and interrupt_stack.size < minimum_interrupt_stack)
                @compileError(std.fmt.comptimePrint("portable IEEE 802.15.4 needs cpu.interrupt_stack.size of at least {d}", .{minimum_interrupt_stack}));
            // esp-openthread.md proposal 8: the radio deadline's alarm.
            if (core.enhanced and (mac.deadline_alarm == rtos.systimer_alarm or
                (variant.is_h2 and mac.deadline_alarm == .alarm0) or
                (@import("../radios.zig").association_pause_selected and mac.deadline_alarm == .alarm1)))
                @compileError("portable IEEE 802.15.4 radio deadline alarm collides");
            if (variant.pair) {
                const common_slot = microzig.options.hal.radio.interrupt;
                const ble = microzig.options.hal.radio.radios.ble;
                if (common_slot == rtos.interrupt or (ble and (common_slot == .interrupt28 or rtos.interrupt == .interrupt28)))
                    @compileError("IEEE 802.15.4 coexistence IRQ resource collision");
                irq.expect_handler(rtos.interrupt, @import("../../rtos.zig").interrupt_handler);
            }
        }
        if (variant.pair and @import("../callback_context.zig").active()) return error.WouldBlock;
        const reported = heap_record.begin_reported();
        defer heap_record.end_reported(reported);
        {
            const cs = microzig.interrupt.enter_critical_section();
            defer cs.leave();
            if (owner != null or releasing) return error.Busy;
            self.executor = .{};
            self.rf = .{};
            if (variant.pair) self.enrolled = false;
            self.executor.begin_service();
            defer self.executor.end_service(&self.state, .call);
            try as_void(self.dispatch_locked(.{ .init = true }));
            if (comptime core.enhanced) self.state.extension().timed.offered = image.offered(cpu_frequency());
            owner = self;
            if (variant.pair) pair_admission.set_owner_locked(@import("../callback_context.zig").current_task());
        }
        errdefer {
            const cs = microzig.interrupt.enter_critical_section();
            defer cs.leave();
            self.state.installed = false;
            owner = null;
            if (variant.pair) pair_admission.set_owner_locked(null);
        }
        if (variant.exclusive_h2) {
            try self.executor.phy_tracker.init(allocator);
        } else {
            try common.init(allocator);
            if (!variant.pair) @import("../timer.zig").prioritize_phy_worker();
        }
    }

    pub fn deinit(self: *Radio) (Interface.Error || if (variant.pair) error{WouldBlock} else error{})!void {
        if (variant.pair) return self.deinit_pair();
        errdefer self.release_idle_rf();
        {
            const cs = microzig.interrupt.enter_critical_section();
            defer cs.leave();
            if (owner != self) return;
            self.executor.begin_service();
            defer self.executor.end_service(&self.state, .call);
            try as_void(self.dispatch_locked(.deinit));
            owner = null;
            releasing = true;
        }
        // RF and timer cleanup can wait on RTOS work. Keep Init excluded
        // until it is safe to give the hardware and common resources away.
        self.release_idle_rf();
        if (variant.exclusive_h2) self.executor.phy_tracker.deinit() else common.deinit();
        const cs = microzig.interrupt.enter_critical_section();
        defer cs.leave();
        releasing = false;
    }

    fn deinit_pair(self: *Radio) (Interface.Error || error{WouldBlock})!void {
        const client = if (comptime pause.selected) !callbacks.active() else false;
        if (client) pause.begin_client();
        defer if (client) pause.end_client();
        return core.release_pair(PairRelease{ .radio = self });
    }

    const PairRelease = struct {
        radio: *Radio,

        pub fn admit(_: PairRelease) error{WouldBlock}!pair_admission.Release {
            return pair_admission.admit_release();
        }

        pub fn close(self: PairRelease) Interface.Error!bool {
            const cs = microzig.interrupt.enter_critical_section();
            defer cs.leave();
            if (comptime pause.selected) pause.wait_for_cleanup_locked();
            if (owner != self.radio) return false;
            if (pair_admission.transition_pending()) return error.Busy;
            self.radio.executor.begin_service();
            defer self.radio.executor.end_service(&self.radio.state, .call);
            if (comptime pause.selected) {
                try self.radio.retire_client_locked(.deinit);
            } else {
                try as_void(self.radio.dispatch_locked(.deinit));
            }
            return true;
        }

        pub fn clean_rf(self: PairRelease) void {
            self.radio.release_idle_rf();
        }

        pub fn quarantined(self: PairRelease) bool {
            if (!self.radio.state.quarantined) return false;
            self.radio.state.installed = true;
            return true;
        }

        pub fn commit(_: PairRelease, permit: pair_admission.Release) void {
            permit.commit();
            const cs = microzig.interrupt.enter_critical_section();
            defer cs.leave();
            owner = null;
            pair_admission.set_owner_locked(null);
        }
    };

    pub const PeerPark = struct {
        radio: ?*Radio = null,
        /// The qualification budget's end: lateness is measured from it.
        cutoff: Cutoff,
        /// Past this the parked transaction stops the chip.
        backstop: Cutoff,

        pub const Completion = struct { ticks: u52, cutoff: u52 };

        pub fn finish(self: PeerPark, changed: bool) ?Completion {
            return self.finish_with(changed, {});
        }

        /// Publish a peer's producers under the same mask as MAC restore.
        pub fn finish_with(self: PeerPark, changed: bool, publisher: anytype) ?Completion {
            const cs = microzig.interrupt.enter_critical_section();
            defer cs.leave();
            bench_mask_spin(false);
            const handle = self.radio orelse {
                reset_transaction.finish_cold(self, publisher);
                return null;
            };
            // After the client's callback, which `end_peer_park` runs.
            defer handle.executor.end_service(&handle.state, .call);
            defer handle.state.end_peer_park();
            handle.executor.begin_service();
            _ = self.finish_sample("PeerPark.finish.entry");
            handle.executor.coexistence.restore_backstop = self.backstop;
            defer handle.executor.coexistence.restore_backstop = null;
            if (changed) {
                switch (handle.executor.pair_reset(&handle.state, false)) {
                    .verified => {},
                    .clock_stalled => @panic("shared radio 802.15.4 restore reset clock failed"),
                    .unverified => {
                        if (handle.executor.restore_backstop_passed()) @panic("shared radio 802.15.4 reset backstop passed");
                        @panic("shared radio 802.15.4 reset readback failed");
                    },
                }
                _ = self.finish_sample("PeerPark.finish.reset");
                handle.executor.configure_enabled_mac();
                if (!handle.executor.pair_ready()) @panic("shared radio 802.15.4 configuration readback failed");
            }
            _ = reset_transaction.authorize(self) catch |err| switch (err) {
                error.ParkBackstop => @panic("shared radio 802.15.4 rearm backstop passed"),
                error.ParkProofFailed, error.ClockUnavailable => @panic("shared radio 802.15.4 restore proof failed"),
            };
            handle.state.restore_peer_park(&handle.executor);
            if (@TypeOf(publisher) != void) publisher.publish(self);
            return .{ .ticks = @backingInt(self.finish_sample("PeerPark.finish.rearm")), .cutoff = @backingInt(self.cutoff) };
        }

        fn finish_sample(self: PeerPark, comptime step: []const u8) Cutoff {
            return reset_transaction.final_sample(self, step);
        }

        // The caller holds the IRQ mask and supplies ZB clocks when there is
        // no live owner. A failed observation leaves the latches untouched.
        pub fn observe_parked(self: PeerPark) linksection(".iram1.esp154") bool {
            if (self.radio) |handle| return !handle.state.quarantined and handle.executor.is_parked() and handle.executor.park_retired();
            return @import("portable_mac.zig").unowned_park_fault() == null;
        }

        // Used once for a cold reset, after its temporary bus clocks are readable.
        pub fn prepare_cold(self: PeerPark) linksection(".iram1.esp154") ?coex_diagnostics_types.MacProof {
            return if (self.radio == null) @import("portable_mac.zig").prepare_cold_park(null) else null;
        }

        pub fn retirement_fault(self: PeerPark) linksection(".iram1.esp154") ?coex_diagnostics_types.MacProof {
            if (self.radio) |handle| return handle.executor.coexistence.mac_proof;
            return @import("portable_mac.zig").unowned_park_fault();
        }

        pub fn in_time(self: PeerPark) linksection(".iram1.esp154") bool {
            _ = self.sample_before() catch return false;
            return true;
        }

        /// Past the budget a sample records its lateness; past the backstop it fails.
        pub fn sample_before(self: PeerPark) linksection(".iram1.esp154") error{ ClockUnavailable, ParkBackstop }!Cutoff {
            const cs = microzig.interrupt.enter_critical_section();
            defer cs.leave();
            const park_clock = @import("../ieee802154_coex.zig");
            const now = park_clock.lifecycle_now() catch return error.ClockUnavailable;
            if (now.before(self.cutoff)) return now;
            self.record_cutoff_at(@backingInt(now));
            return park_clock.check_park_sample(now, self.cutoff, self.backstop);
        }

        // Caller holds the interrupt mask.
        fn record_cutoff_at(self: PeerPark, now: u52) linksection(".iram1.esp154") void {
            if (!coex_diagnostics_types.bench_diagnostics) return;
            if (self.radio orelse owner) |handle| {
                // The coex proof can run with cache off. Keep this
                // diagnostic in the same raw epoch as its cutoff.
                const sample = now / 16;
                const delta: i52 = @bitCast(@backingInt(self.cutoff) -% now);
                const target = sample +% @as(u64, @bitCast(@as(i64, @divTrunc(delta, 16))));
                handle.state.note_park_cutoff(sample, target);
            } else if (unowned_park_timeout == null) {
                unowned_park_timeout = .{ .site = .park_cutoff, .phase = .D, .role = null, .arm = 0, .now = now / 16, .target = @backingInt(self.cutoff) / 16 };
            }
        }

        pub fn bound_unowned_reset(self: PeerPark) linksection(".iram1.esp154") error{HardwareFault}!PeerPark {
            if (self.radio != null) return self;
            const now = @import("../ieee802154_coex.zig").lifecycle_now() catch return error.HardwareFault;
            return .{ .cutoff = now.add(ParkBudget.ordinary.ticks()), .backstop = reset_transaction.park_backstop(now) };
        }
    };

    var unowned_park_timeout: ?core.Timeout = null;

    /// Shared reset bench: spin under the mask in every parked reset, standing
    /// in for masked HAL work that delays it. The image root selects the
    /// length and whether the spin runs just before every pulse is authorized
    /// (twice in a BLE start) or once at the start of `PeerPark.finish_with`,
    /// after the pulse.
    pub inline fn bench_mask_spin(comptime before_pulse: bool) void {
        if (comptime !bench_shared_reset) return;
        const us: u32 = if (@hasDecl(root, "esp_ieee802154_park_inject_mask_us")) root.esp_ieee802154_park_inject_mask_us else 0;
        const at_pulse = @hasDecl(root, "esp_ieee802154_park_inject_before_pulse") and root.esp_ieee802154_park_inject_before_pulse;
        if (comptime us == 0 or at_pulse != before_pulse) return;
        const cs = microzig.interrupt.enter_critical_section();
        defer cs.leave();
        const clock = @import("../ieee802154_coex.zig");
        const end = (clock.lifecycle_now() catch return).add(@as(u52, us) * 16);
        while ((clock.lifecycle_now() catch return).before(end)) {}
    }

    /// Parked resets that ran past their budget since boot, and the largest
    /// lateness of any, in SYSTIMER ticks (1/16 µs).
    pub const park_overrun_snapshot = @import("../ieee802154_coex.zig").park_overrun_snapshot;

    pub const ParkBudget = reset_transaction.ParkBudget;

    fn require_park_clock(self: *Radio, comptime step: []const u8) void {
        if (!self.executor.clock_fault) return;
        self.state.finish_clock_observation(&self.executor);
        @import("../fatal.zig").panic("shared radio 802.15.4 park clock failed at " ++ step);
    }

    pub fn park_for_peer(budget: ParkBudget) error{Busy}!PeerPark {
        const cs = microzig.interrupt.enter_critical_section();
        defer cs.leave();
        // Bench park stimuli serve one park: one left unconsumed, by a
        // retired producer or an early return, never reaches the next.
        defer if (bench_shared_reset) if (owner) |handle| {
            handle.executor.coexistence.park_bench = .{};
        };
        if (comptime pause.selected) {
            if (!callbacks.active()) pause.wait_for_cleanup_locked();
        }
        if (!pair_admission.transition_pending()) return error.Busy;
        const candidate = owner;
        const needs_park = if (candidate) |handle| try handle.state.needs_peer_park(handle.rf.enabled) else false;
        const clock = @import("../ieee802154_coex.zig").lifecycle_now;
        const started = clock() catch @import("../fatal.zig").panic("shared radio 802.15.4 park clock failed");
        const cutoff = started.add(ParkBudget.ordinary.ticks());
        if (!needs_park) {
            if (coex_diagnostics_types.bench_diagnostics and candidate == null) unowned_park_timeout = null;
            return .{ .cutoff = cutoff, .backstop = reset_transaction.park_backstop(started) };
        }
        const handle = candidate.?;
        // After the client's callback, which `end_peer_park` runs.
        defer handle.executor.end_service(&handle.state, .call);
        handle.state.begin_peer_park();
        errdefer handle.state.end_peer_park();
        handle.executor.begin_service();
        if (bench_shared_reset and handle.executor.coexistence.park_bench.owed) {
            handle.executor.coexistence.park_bench.owed = false;
            const stimulus_deadline = handle.executor.extend_clock(@backingInt(started)) +% 6_000;
            handle.require_park_clock("stimulus entry");
            const wait = handle.state.bench_wait_owed_ack(&handle.executor, stimulus_deadline);
            handle.require_park_clock("stimulus wait");
            handle.state.require_peer_retirement();
            const diagnostics = &handle.executor.coexistence.diagnostics;
            diagnostics.park_owed_waits +|= 1;
            diagnostics.park_owed_wait = wait;
            if (handle.state.phase == .D) return error.Busy;
            // A stimulus that never makes its ACK owed parks like any other
            // reset. The bench reads the wait record to judge the attempt.
            if (handle.state.phase == .A) diagnostics.park_owed_entries +|= 1;
        }
        const park_start = handle.executor.clock();
        handle.require_park_clock("settlement entry");
        if (bench_shared_reset) handle.executor.coexistence.diagnostics.park_start_us = park_start;
        const deadline = park_start +% core.park_settlement_us;
        const parked_at = handle.state.park(&handle.executor, deadline) catch |err| {
            handle.require_park_clock("settlement");
            // Settlement may have handled a local MAC fault before the peer
            // touched shared hardware. Foreground still owns RF cleanup.
            handle.state.require_peer_retirement();
            if (err == error.Busy or handle.state.phase == .D) return error.Busy;
            @panic("shared radio 802.15.4 park retirement failed");
        };
        handle.require_park_clock("settlement exit");
        return .{ .radio = handle, .cutoff = parked_at.add(budget.ticks()), .backstop = reset_transaction.park_backstop(parked_at) };
    }

    pub fn bench_park_stimulus(self: *Radio, already_owed: bool) void {
        if (!bench_shared_reset) @compileError("select the shared reset bench");
        const cs = microzig.interrupt.enter_critical_section();
        defer cs.leave();
        self.executor.coexistence.park_bench.owed = already_owed;
        self.executor.coexistence.park_bench.delay_us = if (already_owed) 0 else 6_000;
    }

    pub fn bench_exhaust_park(self: *Radio) void {
        if (!bench_shared_reset) @compileError("select the shared reset bench");
        const cs = microzig.interrupt.enter_critical_section();
        defer cs.leave();
        self.executor.coexistence.park_bench.refusals = 5;
    }

    /// The reset bench samples this with the same mask as its Wi-Fi boundaries.
    pub fn bench_rx_ready(self: *const Radio, channel: u8) bool {
        if (!bench_shared_reset) @compileError("select the shared reset bench");
        return self.executor.routed and self.state.phase == .R and
            (if (self.state.data) |arm| arm.channel == channel else false);
    }

    pub const ack_stop_limit_us = core.ack_stop_limit_us;
    pub const bench_fail_live_vote = common.bench_fail_live_vote;
    pub const bench_unexpected_trap = common.bench_unexpected_trap;
    pub const bench_report_panic = common.bench_report_panic;
    pub const shared_reset = if (variant.pair) @import("../ieee802154_shared_reset.zig").standalone else void;
    pub const shared_reset_timed = if (variant.pair) @import("../ieee802154_shared_reset.zig").standalone_timed else void;

    pub const bench_shared_reset_observed = if (variant.pair and bench_shared_reset) @import("../ieee802154_shared_reset.zig").standalone_observed else void;

    /// Service requests queued by another task while this handle owns the radio.
    pub fn service_coex_lifecycle(_: *Radio) void {
        if (!variant.pair) @compileError("select an IEEE 802.15.4 coexistence set");
        pair_admission.service_owner();
    }

    /// Take the interface after `init`, which decides whether it has the
    /// calls for timed operations.
    pub fn ieee802154_radio(self: *Radio) Interface {
        if (core.enhanced and !self.state.offers_timing()) return .{ .ptr = self, .vtable = &untimed_vtable };
        return .{ .ptr = self, .vtable = &vtable };
    }

    /// The first-fault record of an opt-in image (docs/design/esp-ieee802154.md,
    /// First-fault record). Take it after polling `.fault` and before Enable.
    pub const fault_record = if (fault_record_types.enabled) struct {
        pub const Record = fault_record_types.Record;
        pub const Taken = fault_record_types.Taken;

        /// Return the record, if any, and the batches lost since the last
        /// take, empty both, and close an open batch. Dispatches nothing.
        pub fn take(self: *Radio) Taken {
            const cs = microzig.interrupt.enter_critical_section();
            defer cs.leave();
            return self.state.take_fault_record();
        }

        pub const Cost = fault_record_types.Cost;
        pub const measuring = fault_record_types.measuring;

        /// The per-frame cost counters, left in place. They count MPCCR
        /// cycles, so the caller enables cycle counting first. Empty unless
        /// the image measures.
        pub fn cost(self: *Radio) Cost {
            const cs = microzig.interrupt.enter_critical_section();
            defer cs.leave();
            return self.state.fault_record_cost();
        }

        pub fn reset_cost(self: *Radio) void {
            const cs = microzig.interrupt.enter_critical_section();
            defer cs.leave();
            self.state.reset_fault_record_cost();
        }
    } else struct {};

    /// Optional probe evidence. Standalone firmware opts in with
    /// `pub const esp_ieee802154_probe_peer = {};` in its root module.
    pub const probe_diagnostics = if (@import("portable_queue.zig").observe_probes) struct {
        /// Publish tagged rejection evidence to the diagnostic consumer.
        pub fn enable_data_reject_observation(self: *Radio) void {
            const cs = microzig.interrupt.enter_critical_section();
            defer cs.leave();
            self.state.queue.observed.retain_rejects = true;
        }

        /// Evidence associated with the result returned by the last poll.
        /// A rejected frame's bytes are borrowed until the next poll.
        pub const Observation = @import("portable_queue.zig").Observation;

        pub fn last_observation(self: *const Radio) Observation {
            const cs = microzig.interrupt.enter_critical_section();
            defer cs.leave();
            return self.state.queue.observed.result;
        }

        /// Counts CRC aborts on data RX and on the TX peer-ACK producer.
        pub fn crc_reject_counts(self: *Radio) mac.CrcRejects {
            const cs = microzig.interrupt.enter_critical_section();
            defer cs.leave();
            return self.executor.crc_rejects;
        }
    } else void;

    pub fn transmit_for_echo(self: *Radio, request: *const Interface.TxRequest, offer: mac.EchoOffer) Interface.Error!void {
        if (!mac.observe_echo_windows) @compileError("select coexistence echo evidence");
        return self.submit_tx(request, true, offer);
    }

    pub fn echo_break_seen(self: *const Radio, sequence: u8) bool {
        if (!mac.observe_echo_windows) @compileError("select coexistence echo evidence");
        const cs = microzig.interrupt.enter_critical_section();
        defer cs.leave();
        return self.executor.echo_windows.has_break(sequence);
    }

    /// Leave the current producer armed while checking cutoff settlement.
    pub fn probe_settling(self: *const Radio) bool {
        if (!@import("portable_queue.zig").observe_probes) @compileError("select portable probe observations");
        const cs = microzig.interrupt.enter_critical_section();
        defer cs.leave();
        return self.state.probe_settling() or
            (self.rf.enabled and self.executor.routed and !self.state.quarantined and self.executor.probe_rx_in_flight());
    }

    pub fn queued_event_count(self: *Radio) usize {
        if (!option.instrumented and !coex_diagnostics_types.bench_diagnostics) @compileError("select portable bench diagnostics");
        const cs = microzig.interrupt.enter_critical_section();
        defer cs.leave();
        return self.state.queue.len;
    }

    /// Read the cumulative grant-loss evidence without enabling bench instrumentation.
    pub fn coex_grant_counts(self: *Radio) coex_diagnostics_types.GrantCounts {
        if (!variant.pair) @compileError("select an IEEE 802.15.4 coexistence set");
        const cs = microzig.interrupt.enter_critical_section();
        defer cs.leave();
        if (self.rf.enabled and self.executor.routed and !self.state.quarantined) self.executor.sample_coex_counters();
        return self.executor.coexistence.grants;
    }

    inline fn irq_load_mark(self: *const Radio) irq_load.Mark {
        const latches = &self.executor.coexistence.grants.latches;
        return .{
            .breaks = latches[@backingInt(CoexLoss.data)] +% latches[@backingInt(CoexLoss.own_ack)],
            .hold = self.state.rx_hold_generation(),
        };
    }

    /// The interrupt counts since the last call. They are in MPCCR cycles, so
    /// the caller enables cycle counting first. For an image whose root sets
    /// `esp_ieee802154_irq_load`.
    pub fn take_irq_load(_: *Radio) IRQ_Load {
        if (!variant.pair or !irq_load.enabled) @compileError("select the IEEE 802.15.4 interrupt load bench");
        const cs = microzig.interrupt.enter_critical_section();
        defer cs.leave();
        defer irq_load_counts = .{};
        return irq_load_counts;
    }

    pub fn coex_mac_proof(self: *const Radio) ?coex_diagnostics_types.MacProof {
        if (!variant.pair) @compileError("select an IEEE 802.15.4 coexistence set");
        const cs = microzig.interrupt.enter_critical_section();
        defer cs.leave();
        return self.executor.coexistence.mac_proof;
    }

    pub fn coex_diagnostics(self: *Radio) @import("../ieee802154_coex.zig").Diagnostics {
        if (!variant.pair or !coex_diagnostics_types.bench_diagnostics) @compileError("select coexistence bench diagnostics");
        const cs = microzig.interrupt.enter_critical_section();
        defer cs.leave();
        var diagnostics = self.executor.coexistence.diagnostics;
        diagnostics.park_timeout = self.state.lifecycle_state().timeout orelse unowned_park_timeout;
        diagnostics.fault_record = self.state.peek_fault_record();
        diagnostics.fault_record_lost = self.state.fault_record_lost();
        if (diagnostics.fault_record) |*record| {
            diagnostics.timeout = core.Timeout.of_record(record);
            diagnostics.stop_timeout = core.StopTimeout.of_record(record);
        }
        return diagnostics;
    }

    pub fn bench_coex_policy(self: *Radio, close_rf: u1) Interface.Error!void {
        if (!variant.pair or !@hasDecl(root, "esp_ieee802154_register_bench") or !root.esp_ieee802154_register_bench)
            @compileError("select the IEEE 802.15.4 register ownership bench");
        const cs = microzig.interrupt.enter_critical_section();
        defer cs.leave();
        if (!self.executor.routed or self.state.phase != .I) return error.Busy;
        if (!self.executor.bench_coex_policy(close_rf)) return error.HardwareFault;
    }

    pub const RegisterTrace = @import("../ieee802154_coex_trace.zig");

    pub fn bench_drain_registers(output: *[64]RegisterTrace.Entry) RegisterTrace.Report {
        if (!variant.pair or !RegisterTrace.enabled) @compileError("select the IEEE 802.15.4 register ownership bench");
        const cs = microzig.interrupt.enter_critical_section();
        defer cs.leave();
        return RegisterTrace.drain(output);
    }

    pub fn bench_fail_before_pre_init() void {
        if (!variant.pair or !@hasDecl(root, "esp_ieee802154_register_bench") or !root.esp_ieee802154_register_bench)
            @compileError("select the IEEE 802.15.4 register ownership bench");
        const coex = @import("../coex.zig");
        coex.bench_pre_init_clock = null;
        coex.fail_before_pre_init = true;
    }

    pub fn bench_pre_init_clock() ?u32 {
        if (!variant.pair or !@hasDecl(root, "esp_ieee802154_register_bench") or !root.esp_ieee802154_register_bench)
            @compileError("select the IEEE 802.15.4 register ownership bench");
        return @import("../coex.zig").bench_pre_init_clock;
    }

    /// Take the frequency-hop word that the last RF close left. Null if the
    /// RF has not been closed since the last call.
    pub fn bench_take_closed_hop() ?u32 {
        if (!variant.pair or !@hasDecl(root, "esp_ieee802154_admission_bench") or !root.esp_ieee802154_admission_bench)
            @compileError("select the IEEE 802.15.4 startup admission bench");
        const osi = @import("../osi.zig");
        const cs = microzig.interrupt.enter_critical_section();
        defer cs.leave();
        defer osi.bench_closed_hop = null;
        return osi.bench_closed_hop;
    }

    pub fn bench_fail_reset_readback(self: *Radio) void {
        if (!variant.pair or !@hasDecl(root, "esp_ieee802154_admission_bench") or !root.esp_ieee802154_admission_bench)
            @compileError("select the IEEE 802.15.4 startup admission bench");
        self.executor.bench_reset_failure = true;
    }

    /// Fault record bench: while `hide` holds, the reducer never sees TX_DONE
    /// or TX_ABORT, so the next TX faults at its terminal watchdog.
    pub fn bench_hide_tx_end(self: *Radio, hide: bool) void {
        if (!mac.bench_hide_tx) @compileError("select the fault record injection bench");
        const cs = microzig.interrupt.enter_critical_section();
        defer cs.leave();
        self.executor.bench_hide_tx_end = hide;
    }

    /// `cache_off` suspends the instruction cache around K. `k_entry_offset_us`
    /// delays K entry until that many microseconds before the settled
    /// frame's terminal (negative: after it); `landed_us` is where it landed.
    /// `tx_pti` is the TX/RX scene read right after the launch.
    pub fn bench_coex_break(
        self: *Radio,
        request: *const Interface.TxRequest,
        closing: bool,
        force_launch: bool,
        cache_off: bool,
        k_entry_offset_us: ?i32,
    ) Interface.Error!struct { idle: u32, tx: u32, tx_pti: u9, hook: ?u32, landed_us: ?i32 } {
        if (!variant.pair or !@hasDecl(root, "esp_ieee802154_register_bench") or !root.esp_ieee802154_register_bench)
            @compileError("select the IEEE 802.15.4 register ownership bench");
        const cs = microzig.interrupt.enter_critical_section();
        defer cs.leave();
        const ccm = &variant.registers.TX_CCM_SCHEDULE_STATUS;
        const idle = ccm.raw;
        try self.transmit(request);
        const tx = ccm.raw;
        const tx_pti: u9 = @truncate(variant.registers.COEX_PTI.raw);
        self.executor.bench_hook_ccm = null;
        self.executor.bench_break = if (closing) .final else .service;
        self.executor.bench_force_launch = force_launch;
        self.executor.bench_cache_off = cache_off;
        self.executor.bench_k_offset_us = k_entry_offset_us;
        self.executor.bench_k.landed_us = null;
        defer {
            self.executor.bench_break = null;
            self.executor.bench_force_launch = false;
            self.executor.bench_cache_off = false;
            self.executor.bench_k_offset_us = null;
        }
        var event: ?Interface.Event = null;
        try as_void(self.state.dispatch(&self.executor, if (closing) &.sleep else null, &event));
        return .{ .idle = idle, .tx = tx, .tx_pti = tx_pti, .hook = self.executor.bench_hook_ccm, .landed_us = self.executor.bench_k.landed_us };
    }

    /// Request receive from a quiet radio and read the TX/RX scene the arm
    /// wrote, masked so that no break, hold or completion rewrites it first.
    pub fn bench_receive_pti(self: *Radio, channel: u8) Interface.Error!u9 {
        if (!variant.pair or !@hasDecl(root, "esp_ieee802154_register_bench") or !root.esp_ieee802154_register_bench)
            @compileError("select the IEEE 802.15.4 register ownership bench");
        const cs = microzig.interrupt.enter_critical_section();
        defer cs.leave();
        try as_void(self.dispatch(.{ .receive = channel }));
        return @truncate(variant.registers.COEX_PTI.raw);
    }

    /// K run time per [closing][hook launched][cache off] cell.
    pub fn bench_coex_k(self: *Radio) mac.Bench_K {
        if (!variant.pair or !@hasDecl(root, "esp_ieee802154_register_bench") or !root.esp_ieee802154_register_bench)
            @compileError("select the IEEE 802.15.4 register ownership bench");
        const cs = microzig.interrupt.enter_critical_section();
        defer cs.leave();
        return self.executor.bench_k;
    }

    /// One radio clock read, in microseconds rounded up, from a masked run
    /// of reads: the read that K's budget allows on top of its run.
    pub fn bench_clock_read_us(self: *Radio) u32 {
        if (!variant.pair or !@hasDecl(root, "esp_ieee802154_register_bench") or !root.esp_ieee802154_register_bench)
            @compileError("select the IEEE 802.15.4 register ownership bench");
        const reads = 64;
        const cs = microzig.interrupt.enter_critical_section();
        defer cs.leave();
        const start = self.executor.clock();
        var now = start;
        for (0..reads) |_| now = self.executor.clock();
        return @intCast((now -% start + reads - 1) / reads);
    }

    /// Bench-only storage. Inspect trace data while masked or after Disable.
    pub fn bench(self: *Radio) *mac.Bench {
        if (!option.instrumented) @compileError("select IEEE 802.15.4 bench instrumentation");
        return &self.executor.bench;
    }

    /// Capture a live latch while the caller controls interrupt masking.
    pub fn bench_bracket_sfd(self: *Radio, receive: bool, hold_us: u32, timeout_us: u32) ?SfdBracket {
        const cs = microzig.interrupt.enter_critical_section();
        defer cs.leave();
        const result = self.executor.bracket_sfd(receive, hold_us, timeout_us);
        self.state.finish_clock_observation(&self.executor);
        return if (self.executor.clock_fault) null else result;
    }

    /// Hold the next timed launch until `hold_us` after its TIMER0 overflow,
    /// before the driver's skew check, so that the check stops it in the ramp.
    /// Null takes back a hold no launch has used.
    pub fn bench_hold_next_launch(self: *Radio, hold_us: ?u32) void {
        if (!mac.launch_bench) @compileError("select the timed-launch bench");
        const cs = microzig.interrupt.enter_critical_section();
        defer cs.leave();
        self.executor.launch_bench_state.hold_us = hold_us;
    }

    /// What can keep the driver Busy now.
    pub fn bench_occupancy(self: *Radio) Occupancy {
        if (!mac.launch_bench) @compileError("select the timed-launch bench");
        const cs = microzig.interrupt.enter_critical_section();
        defer cs.leave();
        const state = &self.state;
        const terminal = &state.timers[@backingInt(core.Timer.terminal)];
        return .{
            .phase = state.phase,
            .owned = if (state.data) |data| data.owned else false,
            .sfd_us = if (state.data) |data| data.sfd else null,
            .terminal_role = terminal.role,
            .terminal_us = terminal.target,
            .tx_dma_live = state.tx_dma_live,
            .tx_credit = state.queue.credits[@backingInt(Operation.tx)],
        };
    }

    /// The last frame handed to the MAC, PHR first. Call it after `tx_done`.
    pub fn bench_copy_tx(self: *Radio) [128]u8 {
        if (!mac.launch_probe) @compileError("select the timed-launch measurement");
        const cs = microzig.interrupt.enter_critical_section();
        defer cs.leave();
        return self.state.tx_dma;
    }

    /// The last timed launch's record, once.
    pub fn bench_take_launch(self: *Radio) ?LaunchBench.Record {
        if (!mac.launch_bench) @compileError("select the timed-launch bench");
        const cs = microzig.interrupt.enter_critical_section();
        defer cs.leave();
        defer self.executor.launch_bench_state.record = null;
        return self.executor.launch_bench_state.record;
    }

    /// The MAC's reason for the first TX abort since the last call.
    pub fn bench_take_tx_abort(self: *Radio) ?u8 {
        if (!mac.launch_bench) @compileError("select the timed-launch bench");
        const cs = microzig.interrupt.enter_critical_section();
        defer cs.leave();
        defer self.executor.launch_bench_state.tx_abort = null;
        return self.executor.launch_bench_state.tx_abort;
    }

    /// The record of the last energy scan or CCA, once.
    pub fn bench_take_scan(self: *Radio) ?LaunchBench.Scan {
        if (!mac.launch_bench) @compileError("select the timed-launch bench");
        const cs = microzig.interrupt.enter_critical_section();
        defer cs.leave();
        defer self.executor.launch_bench_state.scans.scan = null;
        return self.executor.launch_bench_state.scans.scan;
    }

    /// Run the scans that follow as one hardware detection each, as a control
    /// for the driver's own scan.
    pub fn bench_scan_whole(self: *Radio, whole: bool) void {
        if (!mac.launch_bench) @compileError("select the timed-launch bench");
        const cs = microzig.interrupt.enter_critical_section();
        defer cs.leave();
        self.state.extension().timed.bench_scan_whole = whole;
    }

    /// The MAC's energy level register while a measurement runs. The driver
    /// reads it only at the measurement's end.
    pub fn bench_energy_level(self: *Radio) ?i8 {
        if (!mac.launch_bench) @compileError("select the timed-launch bench");
        const cs = microzig.interrupt.enter_critical_section();
        defer cs.leave();
        return if (self.state.phase == .M) self.executor.bench_energy_level() else null;
    }

    /// Let launches past the driver's skew limit and start the launch stage
    /// earlier. A launch made with either says nothing about the driver.
    pub fn bench_override_launch(self: *Radio, skew_limit_us: ?u32, extra_lead_us: u32) void {
        if (!mac.launch_probe) @compileError("select the timed-launch measurement");
        const cs = microzig.interrupt.enter_critical_section();
        defer cs.leave();
        self.executor.launch_bench_state.probe.skew_limit_us = skew_limit_us;
        self.state.extension().timed.bench_extra_lead_us = extra_lead_us;
    }

    /// The first quiet close since the last call, once it has ended.
    pub fn bench_take_close(self: *Radio) ?LaunchProbe.Close {
        if (!mac.launch_probe) @compileError("select the timed-launch measurement");
        const cs = microzig.interrupt.enter_critical_section();
        defer cs.leave();
        const probe = &self.executor.launch_bench_state.probe;
        defer probe.close = null;
        probe.closing = false;
        return probe.close;
    }

    /// The first window start since the last call.
    pub fn bench_take_open(self: *Radio) ?LaunchProbe.Open {
        if (!mac.launch_probe) @compileError("select the timed-launch measurement");
        const cs = microzig.interrupt.enter_critical_section();
        defer cs.leave();
        defer self.executor.launch_bench_state.probe.open = null;
        return self.executor.launch_bench_state.probe.open;
    }

    /// The first start of RX that is not a receive window's since the last call.
    pub fn bench_take_receive(self: *Radio) ?LaunchProbe.Receive {
        if (!mac.launch_probe) @compileError("select the timed-launch measurement");
        const cs = microzig.interrupt.enter_critical_section();
        defer cs.leave();
        defer self.executor.launch_bench_state.probe.receive = null;
        return self.executor.launch_bench_state.probe.receive;
    }

    /// The last untimed command that waited for its CSL time, once.
    pub fn bench_take_untimed(self: *Radio) ?LaunchProbe.Untimed {
        if (!mac.launch_probe) @compileError("select the timed-launch measurement");
        const cs = microzig.interrupt.enter_critical_section();
        defer cs.leave();
        defer self.executor.launch_bench_state.probe.untimed = null;
        return self.executor.launch_bench_state.probe.untimed;
    }

    /// The radio is enabled and has no operation in progress.
    pub fn bench_launch_costs(self: *Radio) LaunchProbe.Costs {
        if (!mac.launch_probe) @compileError("select the timed-launch measurement");
        const cs = microzig.interrupt.enter_critical_section();
        defer cs.leave();
        // In RAM, as the launch is: inlined here it would run from flash.
        return @call(.never_inline, Executor.measure_costs, .{&self.executor});
    }

    /// Hold one sample until it has a frame's END. Null takes the hold back.
    pub fn bench_place_end(self: *Radio, hold: ?AckBench.Hold) void {
        const hooks = self.ack_bench();
        const cs = microzig.interrupt.enter_critical_section();
        defer cs.leave();
        hooks.hold = hold;
        hooks.placed = null;
    }

    /// Whether that hold has ended, and with what.
    pub fn bench_take_placed(self: *Radio) ?AckBench.Placed {
        const hooks = self.ack_bench();
        const cs = microzig.interrupt.enter_critical_section();
        defer cs.leave();
        defer hooks.placed = null;
        return hooks.placed;
    }

    /// Hold the check of the next ACKs until their END can be `age_us` old.
    /// `ack_budget_us` is the oldest that is still answered.
    pub fn bench_hold_ack(self: *Radio, age_us: ?u16) void {
        const hooks = self.ack_bench();
        const cs = microzig.interrupt.enter_critical_section();
        defer cs.leave();
        hooks.check_age = if (age_us) |us| @as(u52, us) * 16 else null;
    }

    /// Send ACKs that the check would withhold. The driver relies on no answer
    /// to what the MAC does with them.
    pub fn bench_force_ack(self: *Radio, forced: bool) void {
        const hooks = self.ack_bench();
        const cs = microzig.interrupt.enter_critical_section();
        defer cs.leave();
        hooks.force = forced;
    }

    /// Send ACKs from a word-aligned address instead of the driver's odd one.
    pub fn bench_align_ack(self: *Radio, aligned: bool) void {
        const hooks = self.ack_bench();
        const cs = microzig.interrupt.enter_critical_section();
        defer cs.leave();
        hooks.aligned = aligned;
    }

    /// The last ACK step's record, once.
    pub fn bench_take_ack(self: *Radio) ?AckBench.Record {
        const hooks = self.ack_bench();
        const cs = microzig.interrupt.enter_critical_section();
        defer cs.leave();
        defer hooks.record = null;
        return hooks.record;
    }

    /// The slowest times since the last call.
    pub fn bench_take_ack_readings(self: *Radio) AckBench.Readings {
        const hooks = self.ack_bench();
        const cs = microzig.interrupt.enter_critical_section();
        defer cs.leave();
        defer hooks.readings = .{};
        return hooks.readings;
    }

    /// When the driver last gave the mask up, and how often it has. An interrupt
    /// has the trampoline's exit still ahead of it.
    pub inline fn bench_left(self: *Radio) *const volatile AckBench.Left {
        return &self.ack_bench().left;
    }

    /// Whether a word that the RNG gives now would count, in an entropy arm.
    pub fn bench_arm_word_ready() bool {
        if (!mac.ack_bench or !core.entropy_enabled) @compileError("select the ACK bench and the entropy arm");
        return arm_word_ready();
    }

    /// Park as for a reset of the shared radio, and take RX up again without
    /// one. No other protocol may start or stop meanwhile.
    pub fn bench_park(_: *Radio) error{Busy}!void {
        if (!variant.pair or !mac.ack_bench) @compileError("select the ACK bench of a pair image");
        try pair_admission.start_live_peer();
        defer pair_admission.settle_peer(.idle);
        const park = try park_for_peer(.ordinary);
        _ = park.finish(false);
    }

    inline fn ack_bench(self: *Radio) *AckBench.Bench {
        if (!mac.ack_bench) @compileError("select the ACK bench");
        return &self.executor.launch_bench_state.ack;
    }

    /// Bracket the next SFD latch in raw SYSTIMER unit 0 ticks, masking
    /// interrupts until it appears or `timeout_us` has passed.
    pub fn bench_bracket_sfd_ticks(self: *Radio, receive: bool, timeout_us: u32) ?TickSpan {
        if (!mac.launch_bench) @compileError("select the timed-launch bench");
        const cs = microzig.interrupt.enter_critical_section();
        defer cs.leave();
        return self.executor.bracket_sfd_ticks(receive, timeout_us);
    }

    const release_idle_rf = if (variant.pair) release_pair_rf else Lifecycle.release_idle_rf;

    fn release_pair_rf(self: *Radio) void {
        self.release_pair_rf_owned(false);
    }

    inline fn release_pair_rf_owned(self: *Radio, comptime admission_cleanup: bool) void {
        if (callbacks.active()) return;
        {
            const cs = microzig.interrupt.enter_critical_section();
            defer cs.leave();
            if (self.state.phase != .D or self.state.quarantined or !self.rf.enabled) return;
            if (comptime pause.selected and !admission_cleanup) {
                if (pause.cleanup_owned_locked(self)) return;
            }
        }
        pair_admission.rf_transition.lock();
        defer if (comptime pause.selected) pair_admission.unlock_rf_transition() else pair_admission.rf_transition.unlock();
        {
            const cs = microzig.interrupt.enter_critical_section();
            defer cs.leave();
            if (self.state.phase != .D or self.state.quarantined or !self.rf.enabled) return;
            if (comptime pause.selected and !admission_cleanup) {
                if (pause.cleanup_owned_locked(self)) return;
            }
            if (!self.executor.pair_retired()) @panic("shared radio 802.15.4 MAC retirement readback failed");
            self.executor.sample_coex_counters();
        }
        self.unenroll_pair();
        {
            const cs = microzig.interrupt.enter_critical_section();
            defer cs.leave();
            if (!self.executor.pair_retired()) @panic("shared radio 802.15.4 MAC retirement readback failed");
        }
        self.stop_pair_rf();
        pair_admission.finish_portable();
    }

    fn unenroll_pair(self: *Radio) void {
        const coex = @import("../coex.zig");
        if (self.enrolled) {
            pause.status_enrolled(false);
            @import("../ieee802154_coex.zig").esp_coex_ieee802154_status_disable();
            coex.pair_disable(.ieee802154);
            self.enrolled = false;
        }
    }

    fn stop_pair_rf(self: *Radio) void {
        self.executor.rf_stopping();
        self.rf.lease.stop(.{});
        self.rf.enabled = false;
    }

    fn enable_pair(ptr: *anyopaque) Interface.Error!void {
        const self: *Radio = @ptrCast(@alignCast(ptr));
        return lifecycle.public_enable(self.enable_pair_checked());
    }

    fn enable_pair_checked(self: *Radio) lifecycle.EnableError!void {
        if (callbacks.active()) return error.CallbackBusy;
        if (comptime pause.selected) pause.begin_client();
        defer if (comptime pause.selected) pause.end_client();
        {
            const cs = microzig.interrupt.enter_critical_section();
            defer cs.leave();
            if (comptime pause.selected) pause.wait_for_cleanup_locked();
            if (!self.state.installed) return error.InvalidState;
            if (pair_admission.transition_pending()) return error.Busy;
            self.executor.begin_service();
            defer self.executor.end_service(&self.state, .call);
            if (self.state.phase != .D) return as_void(self.dispatch_locked(.{ .enable = true }));
            if (self.state.quarantined) return error.HardwareFault;
            try Lifecycle.check_route(self);
        }
        return Lifecycle.enable_pair_startup(self);
    }

    fn disable_pair(ptr: *anyopaque) Interface.Error!void {
        if (callbacks.active()) return error.Busy;
        const self: *Radio = @ptrCast(@alignCast(ptr));
        if (comptime pause.selected) pause.begin_client();
        defer if (comptime pause.selected) pause.end_client();
        errdefer self.release_idle_rf();
        try @call(core.masked_call, disable_pair_masked, .{self});
        self.release_idle_rf();
        if (self.state.quarantined) return error.HardwareFault;
    }

    fn disable_pair_masked(self: *Radio) linksection(core.masked_text("portable.Radio.disable_pair_masked")) Interface.Error!void {
        const cs = microzig.interrupt.enter_critical_section();
        defer cs.leave();
        if (comptime pause.selected) pause.wait_for_cleanup_locked();
        if (pair_admission.transition_pending()) return error.Busy;
        self.executor.begin_service();
        defer self.executor.end_service(&self.state, .call);
        if (comptime pause.selected) {
            try self.retire_client_locked(.disable);
        } else {
            try as_void(self.dispatch_locked(.disable));
        }
    }

    fn retire_client_locked(self: *Radio, call: core.Call) linksection(core.masked_text("portable.Radio.retire_client_locked")) Interface.Error!void {
        const reply = self.dispatch_locked(call);
        if (self.state.phase == .D) pause.retire_client_locked(self);
        try as_void(reply);
    }

    pub fn coex_pause_status(self: *const Radio) pause.Status {
        if (!pause.selected) return .{};
        const cs = microzig.interrupt.enter_critical_section();
        defer cs.leave();
        return pause.status_locked(self);
    }

    pub fn bench_pause_begin(self: *const Radio) void {
        if (!pause.selected) return;
        const cs = microzig.interrupt.enter_critical_section();
        defer cs.leave();
        if (owner == self) pause.bench_trace_begin_locked();
    }

    pub fn bench_pause_trace(self: *const Radio) pause.Trace {
        if (!pause.selected) return .{};
        const cs = microzig.interrupt.enter_critical_section();
        defer cs.leave();
        return if (owner == self) pause.bench_trace_locked() else .{};
    }

    pub fn bench_pause_take_recovery(self: *const Radio) ?bool {
        if (!pause.selected) return null;
        const cs = microzig.interrupt.enter_critical_section();
        defer cs.leave();
        return if (owner == self) pause.bench_trace_take_recovery_locked() else null;
    }

    pub inline fn pause_incumbent_locked() ?*Radio {
        return owner;
    }

    pub inline fn pause_begin_service_locked(self: *Radio) void {
        self.executor.begin_service();
    }

    pub inline fn pause_end_service_locked(self: *Radio) void {
        self.executor.end_service(&self.state, .call);
    }

    pub fn pause_eligible_locked(self: *const Radio) linksection(core.masked_text("portable.Radio.pause_eligible_locked")) bool {
        return self.state.installed and self.state.phase != .D and !self.state.quarantined and self.rf.enabled;
    }

    pub const sleep_release_us = option.sleep_release_us;

    pub inline fn pause_activity_locked(self: *const Radio) @import("../coex_sleep_status.zig").Activity {
        return self.state.activity();
    }

    pub fn pause_idle_locked(self: *const Radio) linksection(core.masked_text("portable.Radio.pause_idle_locked")) bool {
        return self.state.settings().idle and self.state.idle_requested;
    }

    pub fn pause_notify_locked(self: *const Radio) linksection(".iram1.esp154") void {
        if (self.state.notification()) |notify| {
            const callback = callbacks.Scope.enter();
            defer callback.leave();
            notify.call(notify.context);
        }
    }

    pub fn pause_sleep_locked(self: *Radio) linksection(core.masked_text("portable.Radio.pause_sleep_locked")) void {
        // Windows open no RX while the pause holds (esp-openthread.md proposal 12).
        if (comptime core.enhanced) {
            const timed = &self.state.extension().timed;
            timed.hold_windows = true;
            timed.idle_owed = false;
        }
        as_void(self.settle_locked(.sleep)) catch {
            if (!pause.cleanup_owned_locked(self)) @import("../fatal.zig").panic("association pause Sleep failed");
        };
    }

    pub const pause_can_owe_idle = core.enhanced;

    /// The pause's Sleep ended a TX that asked for idle RX after it.
    pub fn pause_idle_owed_locked(self: *Radio) bool {
        return self.state.extension().timed.idle_owed;
    }

    pub fn pause_resume_locked(self: *Radio, idle: bool) linksection(core.masked_text("portable.Radio.pause_resume_locked")) void {
        const result = if (self.state.phase == .D and self.executor.clock_fault)
            error.HardwareFault
        else
            as_void(self.settle_locked(.{ .enable = true }));
        result catch {
            if (!pause.cleanup_owned_locked(self)) @import("../fatal.zig").panic("association pause Enable failed");
            return;
        };
        if (idle) as_void(self.settle_locked(.{ .setting = .{ .idle = true } })) catch {
            if (!pause.cleanup_owned_locked(self)) @import("../fatal.zig").panic("association pause idle RX restore failed");
            return;
        };
        // After Enable and idle RX, the continuation opens a still-due window.
        if (comptime core.enhanced) {
            self.state.extension().timed.hold_windows = false;
            if (self.state.phase != .D) @call(.never_inline, core.State.dispatch_interrupt, .{ &self.state, &self.executor });
        }
    }

    pub fn pause_cleanup_rf(self: *Radio) void {
        self.release_pair_rf_owned(true);
    }

    /// Invoked by the production executor before applying a reset action.
    pub fn pause_fault_locked(state: *core.State) linksection(".iram1.esp154") void {
        pause.fault_locked(@alignCast(@fieldParentPtr("state", state)));
    }

    fn dispatch_locked(self: *Radio, call: core.Call) linksection(core.masked_text("portable.Radio.dispatch_locked")) core.Reply {
        if (comptime pause.selected) return self.dispatch_pause_locked(call);
        var unused: ?Interface.Event = null;
        return self.state.dispatch(&self.executor, &call, &unused);
    }

    fn dispatch_pause_locked(self: *Radio, call: core.Call) linksection(core.masked_text("portable.Radio.dispatch_pause_locked")) core.Reply {
        return self.state.dispatch_association_locked(&self.executor, call, pause.held_state_locked(self), pause.status_locked(self).episode != null);
    }

    /// The admission task's dispatch. Not inlined, like the one that resumes
    /// a window: a caller that holds the frame of one dispatch while it makes
    /// the next needs a stack for both.
    noinline fn settle_locked(self: *Radio, call: core.Call) linksection(core.masked_text("portable.Radio.settle_locked")) core.Reply {
        var unused: ?Interface.Event = null;
        return self.state.dispatch(&self.executor, &call, &unused);
    }

    pub fn observe(self: *Radio, call: core.Call) core.Reply {
        if (comptime core.enhanced) return @call(core.masked_call, observe_masked, .{ self, @as(std.meta.Tag(core.Call), call) });
        const cs = microzig.interrupt.enter_critical_section();
        defer cs.leave();
        self.executor.begin_service();
        defer self.executor.end_service(&self.state, .call);
        return self.dispatch_locked(call);
    }

    fn observe_masked(self: *Radio, call: std.meta.Tag(core.Call)) linksection(core.masked_text("portable.Radio.observe_masked")) core.Reply {
        const cs = mask_driver();
        defer cs.leave();
        return self.state.observe(&self.executor, call);
    }

    pub fn dispatch(self: *Radio, call: core.Call) core.Reply {
        if (comptime pause.selected) return self.dispatch_pause(call);
        defer self.release_idle_rf();
        if (comptime core.enhanced) return @call(.never_inline, dispatch_masked, .{ self, in_ram(&call) });
        return self.dispatch_section(call);
    }

    fn dispatch_masked(self: *Radio, call: core.Call) linksection(core.masked_text("portable.Radio.dispatch_masked")) core.Reply {
        return self.dispatch_section(call);
    }

    inline fn dispatch_section(self: *Radio, call: core.Call) core.Reply {
        const cs = mask_driver();
        defer cs.leave();
        self.executor.begin_service();
        defer self.executor.end_service(&self.state, .call);
        return self.dispatch_locked(call);
    }

    /// The caller's constant is in flash: read it ahead of the mask.
    inline fn in_ram(call: *const core.Call) core.Call {
        var copy = call.*;
        // Without this the optimizer reads the constant itself.
        std.mem.doNotOptimizeAway(&copy);
        return copy;
    }

    fn dispatch_pause(self: *Radio, call: core.Call) core.Reply {
        const client = (call == .sleep or (call == .setting and call.setting == .idle and !call.setting.idle)) and
            !callbacks.active();
        if (client) pause.begin_client();
        defer if (client) pause.end_client();
        defer self.release_idle_rf();
        const cs = mask_driver();
        defer cs.leave();
        if (client) pause.wait_for_cleanup_locked();
        self.executor.begin_service();
        defer self.executor.end_service(&self.state, .call);
        return self.dispatch_locked(call);
    }

    /// Draw bytes only while the SAR source or this radio's internal ED arm
    /// supplies noise. Call from the task that owns this stationary handle.
    pub fn entropy_fill(self: *Radio, output: []u8) error{EntropyUnavailable}!void {
        if (!core.entropy_enabled) @compileError("entropy_fill requires rng_sar_entropy");
        if (output.len == 0) return;
        const disabled = @call(core.shared_masked_call, begin_entropy_draw, .{self}) orelse return error.EntropyUnavailable;
        defer @call(core.masked_call, end_entropy_draw, .{self});
        if (!entropy.fill(self, output, disabled)) return error.EntropyUnavailable;
    }

    fn end_entropy_draw(self: *Radio) linksection(core.masked_text("portable.Radio.end_entropy_draw")) void {
        const cs = microzig.interrupt.enter_critical_section();
        defer cs.leave();
        self.state.extension().entropy_drawing = false;
        _ = self.state.take_entropy_end();
    }

    fn begin_entropy_draw(self: *Radio) linksection(core.masked_text("portable.Radio.begin_entropy_draw")) ?bool {
        const cs = microzig.interrupt.enter_critical_section();
        defer cs.leave();
        if (owner != self or self.state.extension().entropy_drawing) return null;
        self.state.extension().entropy_drawing = true;
        _ = self.state.take_entropy_end();
        return self.state.phase == .D;
    }

    pub fn enable_entropy_rf(self: *Radio) entropy.EnableError!void {
        const result = if (variant.pair) self.enable_pair_checked() else Lifecycle.enable_checked(self);
        result catch |err| switch (err) {
            error.Busy, error.CallbackBusy, error.RouteOccupied => |reason| return reason,
            else => return error.HardwareFault,
        };
    }

    pub fn disable_entropy_rf(self: *Radio) bool {
        self.ieee802154_radio().disable() catch return false;
        return true;
    }

    /// Sleep a tick, as `hal.rng` does on contention, so a task that holds
    /// a peer start runs whatever its priority. Before the scheduler starts
    /// no other task exists, and interrupts end the remaining Busy causes.
    /// In an interrupt nothing that ends a Busy can run.
    pub fn wait_busy(_: *Radio) bool {
        if (callbacks.in_isr()) return false;
        const scheduler = @import("../../rtos.zig");
        if (scheduler.is_initialized()) scheduler.sleep(.from_ticks(1));
        return true;
    }

    pub fn fill_from_sar(self: *Radio, output: []u8) []u8 {
        const start = @call(core.shared_masked_call, entropy_time, .{self}) orelse return output;
        const already_running = @call(core.shared_masked_call, sar_running, .{});
        if (!already_running and !rng.sar_entropy(true)) return output;
        defer if (!already_running) {
            _ = rng.sar_entropy(false);
        };
        var remaining = output;
        while (remaining.len != 0 and @call(core.shared_masked_call, sar_running, .{})) {
            if (rng.random_u32_checked(rng.sar_entropy_ready)) |word|
                remaining = entropy.put_word(remaining, word);
            if ((@call(core.shared_masked_call, entropy_time, .{self}) orelse break) -% start >= entropy.retry_us) break;
        }
        return remaining;
    }

    fn sar_running() linksection(core.masked_text("portable.Radio.sar_running")) bool {
        const cs = microzig.interrupt.enter_critical_section();
        defer cs.leave();
        return rng.sar_entropy_running();
    }

    fn arm_word_ready() bool {
        const self = owner orelse return false;
        const ready = self.executor.entropy_word_ready(&self.state);
        self.state.finish_clock_observation(&self.executor);
        return ready;
    }

    pub fn entropy_time(self: *Radio) linksection(core.masked_text("portable.Radio.entropy_time")) ?u64 {
        const cs = microzig.interrupt.enter_critical_section();
        defer cs.leave();
        if (owner != self) return null;
        const now = self.executor.clock();
        self.state.finish_clock_observation(&self.executor);
        return if (self.executor.clock_fault) null else now;
    }

    pub const arm_status = if (core.enhanced) arm_status_from_flash else arm_status_masked;

    fn arm_status_from_flash(self: *Radio, start: bool) Interface.Error!?entropy.End {
        defer self.release_idle_rf();
        return @call(.never_inline, arm_status_masked, .{ self, start });
    }

    fn arm_status_masked(self: *Radio, start: bool) linksection(core.masked_text("portable.Radio.arm_status_masked")) Interface.Error!?entropy.End {
        defer if (comptime !core.enhanced) self.release_idle_rf();
        const cs = mask_driver();
        defer cs.leave();
        if (owner != self) return error.InvalidState;
        if (self.state.take_entropy_end()) |terminal| return terminal;
        self.executor.begin_service();
        defer self.executor.end_service(&self.state, .call);
        const reply = if (start)
            self.dispatch_locked(.{ .scan = .{ .channel = 0, .duration = entropy.duration_us, .entropy = true } })
        else blk: {
            if (comptime pause.selected) {
                if (pause.held_locked(self)) return error.Busy;
            }
            var unused: ?Interface.Event = null;
            break :blk self.state.dispatch(&self.executor, null, &unused);
        };
        return self.state.entropy_outcome(reply);
    }

    pub fn read_arm_word(_: *Radio) ?u32 {
        return rng.random_u32_checked(arm_word_ready);
    }

    pub fn transmit(self: *Radio, request: *const Interface.TxRequest) Interface.Error!void {
        return self.submit_tx(request, false, {});
    }

    inline fn submit_tx(self: *Radio, request: *const Interface.TxRequest, comptime observe_echo: bool, offer: if (observe_echo) mac.EchoOffer else void) Interface.Error!void {
        // Without the opt-in the reducer refuses a timed TX, echo or not.
        if (observe_echo and core.enhanced) if (core.echo_refusal(request.tx_at_us != null)) |err| return err;
        if (comptime core.enhanced) try @call(.never_inline, check_tx, .{ self, request.tx_at_us != null }) else try self.check_tx_section(request);
        var call: core.Call = undefined;
        try Table.stage_tx(self, request, &call);
        if (observe_echo) {
            defer self.release_idle_rf();
            if (comptime core.enhanced) return @call(.never_inline, dispatch_echo, .{ self, &call, offer });
            return self.dispatch_echo_section(&call, offer);
        }
        return as_void(self.dispatch(call));
    }

    fn check_tx(self: *Radio, timed: bool) linksection(core.masked_text("portable.Radio.check_tx")) Interface.Error!void {
        return self.check_tx_section(timed);
    }

    /// Whether the staging slot is free for a TX. With the opt-in the caller
    /// has read whether the TX is timed, as its request may be in flash.
    inline fn check_tx_section(self: *Radio, request: if (core.enhanced) bool else *const Interface.TxRequest) Interface.Error!void {
        const cs = mask_driver();
        defer cs.leave();
        if (core.enhanced and request and !self.state.offers_timing()) return error.Unsupported;
        if (self.state.phase == .D) return error.InvalidState;
        if (comptime pause.selected) {
            if (pause.held_locked(self)) {
                if (!core.enhanced and request.tx_at_us != null) return error.Unsupported;
                return error.Busy;
            }
        }
        try self.state.check_tx_staging(variant.pair and self.executor.is_parked());
    }

    fn dispatch_echo(self: *Radio, call: *const core.Call, offer: mac.EchoOffer) linksection(core.masked_text("portable.Radio.dispatch_echo")) Interface.Error!void {
        return self.dispatch_echo_section(call, offer);
    }

    inline fn dispatch_echo_section(self: *Radio, call: *const core.Call, offer: mac.EchoOffer) Interface.Error!void {
        const cs = mask_driver();
        defer cs.leave();
        self.executor.begin_service();
        defer self.executor.end_service(&self.state, .call);
        try as_void(self.dispatch_locked(call.*));
        // The admitted TX cannot service its terminal under this mask.
        self.executor.echo_windows.admit(offer);
    }

    pub fn poll(self: *Radio, mode: Interface.PollMode) ?Interface.Event {
        if (variant.pair) self.service_coex_lifecycle();
        defer self.release_idle_rf();
        var event = if (comptime core.enhanced) @call(.never_inline, poll_masked, .{ self, mode }) else self.poll_section(mode);
        if (comptime core.enhanced) core.State.fill_fcs(&event);
        return event;
    }

    fn poll_masked(self: *Radio, mode: Interface.PollMode) linksection(core.masked_text("portable.Radio.poll_masked")) ?Interface.Event {
        return self.poll_section(mode);
    }

    inline fn poll_section(self: *Radio, mode: Interface.PollMode) ?Interface.Event {
        const cs = mask_driver();
        defer cs.leave();
        self.executor.begin_service();
        defer self.executor.end_service(&self.state, .poll);
        var event: ?Interface.Event = null;
        const call: core.Call = .{ .poll = mode };
        _ = self.state.dispatch(&self.executor, &call, &event);
        // IDF v6.1.1 esp_ieee802154_dev.c:ieee802154_rx_frame_info_update
        // compensates the DMA metadata. Keep the reducer's raw frame view shared.
        if (variant.is_h2) if (event) |*result| switch (result.*) {
            .rx => |*frame| if (!core.enhanced) {
                frame.rssi = self.executor.calibrated_rssi(frame.rssi);
            },
            .tx_done => |*done| if (done.ack) |*ack| {
                ack.rssi = self.executor.calibrated_rssi(ack.rssi);
            },
            else => {},
        };
        return event;
    }

    pub fn rssi(self: *Radio) Interface.Error!i8 {
        defer self.release_idle_rf();
        return @call(core.masked_call, rssi_masked, .{self});
    }

    fn rssi_masked(self: *Radio) linksection(core.masked_text("portable.Radio.rssi_masked")) Interface.Error!i8 {
        const cs = mask_driver();
        defer cs.leave();
        self.executor.begin_service();
        defer self.executor.end_service(&self.state, .call);
        self.executor.read_rssi = true;
        defer self.executor.read_rssi = false;
        return calls.as_sample(self.dispatch_locked(.rssi));
    }
};

const as_void = lifecycle.as_void;

/// For a masked section beside a live receiver. The ACK bench reads its length
/// if it takes no sample, and the way from its last look to the unmask.
const mask_driver = if (mac.ack_bench) TimedSection.enter else microzig.interrupt.enter_critical_section;

const TimedSection = struct {
    inner: microzig.interrupt.CriticalSection,
    start: ?u32,

    inline fn enter() TimedSection {
        const inner = microzig.interrupt.enter_critical_section();
        const radio = owner orelse return .{ .inner = inner, .start = null };
        radio.ack_bench().enter();
        return .{ .inner = inner, .start = radio.executor.bench_cycle_count() };
    }

    pub inline fn leave(self: TimedSection) void {
        defer self.inner.leave();
        const radio = owner orelse return;
        const start = self.start orelse return;
        const now = radio.executor.bench_cycle_count();
        const here = asm volatile ("1: lla %[pc], 1b"
            : [pc] "=r" (-> usize),
        );
        radio.ack_bench().leave(&radio.executor, &radio.state, now, now -% start, here);
    }
};

/// CSMA-CA backoffs draw from one word of the hardware source, read while the
/// receiver is off: the HAL reads it with interrupts masked for longer than a
/// live receiver allows.
const Backoffs = struct {
    fn enable(ptr: *anyopaque) Interface.Error!void {
        const self: *Radio = @ptrCast(@alignCast(ptr));
        if (self.state.phase == .D) self.executor.extended.backoffs.stir(variant.entropy());
        return LifecycleEntry.enable(ptr);
    }

    fn seed(self: *Radio) u32 {
        return self.executor.extended.backoffs.next(@truncate(self.executor.public_clock.now_us));
    }
};

const LifecycleEntry = if (variant.pair) struct {
    const enable = Radio.enable_pair;
    const disable = Radio.disable_pair;
} else Lifecycle;

const Table = calls.Table(Radio, struct {
    pub const enable = if (core.enhanced) Backoffs.enable else LifecycleEntry.enable;
    pub const disable = LifecycleEntry.disable;
    pub const mask = mask_driver;
    pub const sensitivity_dbm = variant.sensitivity_dbm;
    pub const clock_accuracy = option.clock_accuracy;
    pub const tx_at_lead_us = enhanced_mac.tx_at_lead_us(variant.is_h2);
    pub const effective_power = variant.effective_power;

    pub inline fn entropy(self: *Radio) u32 {
        return if (comptime core.enhanced) Backoffs.seed(self) else variant.entropy();
    }

    pub fn sha256(input: []const u8, digest: *[32]u8) error{Timeout}!void {
        microzig.hal.sha.hash(.sha256, input, digest) catch return error.Timeout;
    }

    pub inline fn owns(self: *const Radio) bool {
        return owner == self;
    }

    pub inline fn state(self: *Radio) *core.State {
        return &self.state;
    }
});

const vtable: Interface.VTable = Table.vtable;
const untimed_vtable: Interface.VTable = Table.untimed_vtable;

const coex_diagnostics_types = @import("../ieee802154_coex.zig");
const reset_transaction = @import("../coex_reset_transaction.zig");
const bench_shared_reset = variant.pair and @hasDecl(root, "esp_ieee802154_shared_reset_bench") and root.esp_ieee802154_shared_reset_bench;
