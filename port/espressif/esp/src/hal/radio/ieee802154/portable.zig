//! Stationary portable IEEE 802.15.4 handle for the ESP32-C6/H2. Public calls
//! are serialized by the owning task. The masked route also serves slot 29.
const std = @import("std");
const microzig = @import("microzig");
const Cutoff = @import("../ieee802154_coex.zig").Cutoff;
const common = @import("../../radio.zig");
const core = @import("portable_core.zig");
const mac = @import("portable_mac.zig");
const trace = @import("portable_trace.zig");
const lifecycle = @import("portable_lifecycle.zig");
const variant = @import("portable_variant.zig");
const pair_admission = @import("../ieee802154_admission.zig");
pub const has_crc_injection = variant.has_crc_injection;
pub const CompareTrial = mac.CompareTrial;
pub const TraceSample = trace.TraceSample;
pub const Bench = mac.Bench;
pub const TracePoint = trace.TracePoint;
pub const CcaCharges = trace.CcaCharges;
pub const FilterProbe = mac.FilterProbe;
pub const SfdBracket = mac.SfdBracket;

const Interface = microzig.drivers.base.IEEE802154_Radio;
const irq = microzig.cpu.interrupt;
const rtos = microzig.options.hal.rtos;
pub const Options = struct {
    wake: @import("../../system/esp32_c6.zig").CPU_Interrupt,
    instrumented: bool = false,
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
});

extern const __esp154_portable_iram: u8;

var owner: ?*Radio = null;
var releasing = false;

pub const interrupt_handler: microzig.cpu.InterruptHandler = .{ .c = irq_entry };

fn irq_entry(_: *microzig.cpu.TrapFrame) linksection(".ram_text") callconv(.c) void {
    // Slot 29 has highest priority and the ESP RISC-V trampoline keeps MIE masked.
    const self = owner orelse return;
    if (!self.executor.routed) return;
    self.executor.set_dispatch_origin(.slot29);
    defer self.executor.set_dispatch_origin(.foreground);
    self.state.dispatch_interrupt(&self.executor);
}

pub const Radio = struct {
    state: core.State = .{},
    executor: Executor = .{},
    rf: Lifecycle.Rf = .{},
    enrolled: if (variant.pair) bool else void = if (variant.pair) false else {},

    pub const InitError = if (variant.is_h2) Interface.Error || std.mem.Allocator.Error else Interface.Error || common.InitError;

    /// Initialize this stationary handle and reserve the route. Enable
    /// acquires the PHY and maps the two interrupt sources.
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
            if (!variant.is_h2 and microzig.options.hal.radio.interrupt == mac.slot)
                @compileError("portable IEEE 802.15.4 reserves CPU interrupt 29");
            if (variant.is_h2 and option.wake == microzig.hal.phy_scheduler_options.cpu_interrupt)
                @compileError("portable IEEE 802.15.4 wake collides with the H2 PHY scheduler");
            if (!variant.is_h2 and rtos.enable and (rtos.interrupt == mac.slot or rtos.cpu_interrupt == option.wake))
                @compileError("portable IEEE 802.15.4 IRQ resources collide with RTOS");
            if (variant.pair) {
                const common_slot = microzig.options.hal.radio.interrupt;
                const ble = microzig.options.hal.radio.radios.ble;
                if (common_slot == rtos.interrupt or (ble and (common_slot == .interrupt28 or rtos.interrupt == .interrupt28)))
                    @compileError("IEEE 802.15.4 coexistence IRQ resource collision");
                irq.expect_handler(rtos.interrupt, @import("../../rtos.zig").interrupt_handler);
            }
        }
        if (variant.pair and @import("../callback_context.zig").active()) return error.WouldBlock;
        {
            const cs = microzig.interrupt.enter_critical_section();
            defer cs.leave();
            if (owner != null or releasing) return error.Busy;
            self.executor = .{};
            self.rf = .{};
            if (variant.pair) self.enrolled = false;
            try as_void(self.dispatch_locked(.{ .init = true }));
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
        if (variant.is_h2) {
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
            try as_void(self.dispatch_locked(.deinit));
            owner = null;
            releasing = true;
        }
        // RF and timer cleanup can wait on RTOS work. Keep Init excluded
        // until it is safe to give the hardware and common resources away.
        self.release_idle_rf();
        if (variant.is_h2) self.executor.phy_tracker.deinit() else common.deinit();
        const cs = microzig.interrupt.enter_critical_section();
        defer cs.leave();
        releasing = false;
    }

    fn deinit_pair(self: *Radio) (Interface.Error || error{WouldBlock})!void {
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
            if (owner != self.radio) return false;
            if (pair_admission.transition_pending()) return error.Busy;
            try as_void(self.radio.dispatch_locked(.deinit));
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
        cutoff: Cutoff,

        pub const Completion = struct { ticks: u52, cutoff: u52 };

        pub fn finish(self: PeerPark, changed: bool) ?Completion {
            return self.finish_with(changed, {});
        }

        /// Publish a peer's producers under the same mask as MAC restore.
        pub fn finish_with(self: PeerPark, changed: bool, publisher: anytype) ?Completion {
            const cs = microzig.interrupt.enter_critical_section();
            defer cs.leave();
            const handle = self.radio orelse {
                if (@TypeOf(publisher) != void) publisher.publish(self);
                return null;
            };
            defer handle.state.end_peer_park();
            _ = self.finish_sample("PeerPark.finish.entry");
            handle.executor.coexistence.restore_cutoff = self.cutoff;
            defer handle.executor.coexistence.restore_cutoff = null;
            if (changed) {
                if (!handle.executor.pair_reset(&handle.state, false)) @panic("shared radio 802.15.4 reset readback failed");
                _ = self.finish_sample("PeerPark.finish.reset");
                handle.executor.configure_enabled_mac();
                if (!handle.executor.pair_ready()) @panic("shared radio 802.15.4 configuration readback failed");
            }
            _ = reset_transaction.authorize(self) catch @panic("shared radio 802.15.4 restore proof failed");
            handle.state.restore_peer_park(&handle.executor);
            if (@TypeOf(publisher) != void) publisher.publish(self);
            return .{ .ticks = @backingInt(self.finish_sample("PeerPark.finish.rearm")), .cutoff = @backingInt(self.cutoff) };
        }

        fn finish_sample(self: PeerPark, comptime step: []const u8) Cutoff {
            return self.sample_before() catch @panic("shared radio park deadline failed at " ++ step);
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

        pub fn sample_before(self: PeerPark) linksection(".iram1.esp154") error{ ClockUnavailable, ParkCutoff }!Cutoff {
            const cs = microzig.interrupt.enter_critical_section();
            defer cs.leave();
            const now = @import("../ieee802154_coex.zig").lifecycle_now() catch return error.ClockUnavailable;
            if (now.before(self.cutoff)) return now;
            self.record_cutoff_at(@backingInt(now));
            return error.ParkCutoff;
        }

        // Caller holds the interrupt mask.
        fn record_cutoff_at(self: PeerPark, now: u52) linksection(".iram1.esp154") void {
            if (!coex_diagnostics_types.bench_diagnostics) return;
            if (self.radio orelse owner) |handle| {
                const sample = handle.executor.public_clock.sample(now) catch return;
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
            return .{ .cutoff = now.add(ParkBudget.ordinary.ticks()) };
        }
    };

    var unowned_park_timeout: ?core.Timeout = null;

    pub const ParkBudget = reset_transaction.ParkBudget;

    pub fn park_for_peer(budget: ParkBudget) error{Busy}!PeerPark {
        const cs = microzig.interrupt.enter_critical_section();
        defer cs.leave();
        if (!pair_admission.transition_pending()) return error.Busy;
        const candidate = owner;
        const needs_park = if (candidate) |handle| try handle.state.needs_peer_park(handle.rf.enabled) else false;
        const clock = @import("../ieee802154_coex.zig").lifecycle_now;
        const started = clock() catch @import("../coex_fatal.zig").panic("shared radio 802.15.4 park clock failed");
        const cutoff = started.add(ParkBudget.ordinary.ticks());
        if (!needs_park) {
            if (coex_diagnostics_types.bench_diagnostics and candidate == null) unowned_park_timeout = null;
            return .{ .cutoff = cutoff };
        }
        const handle = candidate.?;
        handle.state.begin_peer_park();
        errdefer handle.state.end_peer_park();
        if (bench_shared_reset and handle.executor.coexistence.park_bench.owed) {
            handle.executor.coexistence.park_bench.owed = false;
            const stimulus_deadline = (handle.executor.public_clock.sample(@backingInt(started)) catch @import("../coex_fatal.zig").panic("shared radio 802.15.4 park clock sample failed")) +% 6_000;
            while (handle.state.phase != .A and handle.state.phase != .D and !handle.executor.clock_fault and
                reset_transaction.before(u64, handle.executor.clock(), stimulus_deadline))
            {
                handle.executor.wait_park_progress(stimulus_deadline);
                handle.state.dispatch_interrupt(&handle.executor);
            }
            if (handle.executor.clock_fault) @import("../coex_fatal.zig").panic("shared radio 802.15.4 park clock failed");
            handle.state.require_peer_retirement();
            if (handle.state.phase != .A) return error.Busy;
            handle.executor.coexistence.diagnostics.park_owed_entries +|= 1;
        }
        const deadline = handle.executor.clock() +% core.park_settlement_us;
        const parked_at = handle.state.park(&handle.executor, deadline) catch |err| {
            if (handle.executor.clock_fault) @panic("shared radio 802.15.4 park clock failed");
            // Settlement may have handled a local MAC fault before the peer
            // touched shared hardware. Foreground still owns RF cleanup.
            handle.state.require_peer_retirement();
            if (err == error.Busy or handle.state.phase == .D) return error.Busy;
            @panic("shared radio 802.15.4 park retirement failed");
        };
        if (handle.executor.clock_fault) @panic("shared radio 802.15.4 park clock failed");
        return .{ .radio = handle, .cutoff = parked_at.add(budget.ticks()) };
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

    pub fn ieee802154_radio(self: *Radio) Interface {
        return .{ .ptr = self, .vtable = &vtable };
    }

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
        diagnostics.timeout = self.state.lifecycle.first_timeout;
        diagnostics.park_timeout = self.state.lifecycle.timeout orelse unowned_park_timeout;
        diagnostics.stop_timeout = self.state.lifecycle.stop_timeout;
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

    pub fn bench_fail_reset_readback(self: *Radio) void {
        if (!variant.pair or !@hasDecl(root, "esp_ieee802154_admission_bench") or !root.esp_ieee802154_admission_bench)
            @compileError("select the IEEE 802.15.4 startup admission bench");
        self.executor.bench_reset_failure = true;
    }

    pub fn bench_coex_break(self: *Radio, request: *const Interface.TxRequest, closing: bool, force_launch: bool) Interface.Error!struct { idle: u32, tx: u32, hook: ?u32 } {
        if (!variant.pair or !@hasDecl(root, "esp_ieee802154_register_bench") or !root.esp_ieee802154_register_bench)
            @compileError("select the IEEE 802.15.4 register ownership bench");
        const cs = microzig.interrupt.enter_critical_section();
        defer cs.leave();
        const ccm = &variant.registers.TX_CCM_SCHEDULE_STATUS;
        const idle = ccm.raw;
        try self.transmit(request);
        const tx = ccm.raw;
        self.executor.bench_hook_ccm = null;
        self.executor.bench_break = if (closing) .final else .service;
        self.executor.bench_force_launch = force_launch;
        defer {
            self.executor.bench_break = null;
            self.executor.bench_force_launch = false;
        }
        var event: ?Interface.Event = null;
        try as_void(self.state.dispatch(&self.executor, if (closing) &.sleep else null, &event));
        return .{ .idle = idle, .tx = tx, .hook = self.executor.bench_hook_ccm };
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
        return self.executor.bracket_sfd(receive, hold_us, timeout_us);
    }

    const release_idle_rf = if (variant.pair) release_pair_rf else Lifecycle.release_idle_rf;

    fn release_pair_rf(self: *Radio) void {
        if (@import("../callback_context.zig").active()) return;
        {
            const cs = microzig.interrupt.enter_critical_section();
            defer cs.leave();
            if (self.state.phase != .D or self.state.quarantined or !self.rf.enabled) return;
        }
        pair_admission.rf_transition.lock();
        defer pair_admission.rf_transition.unlock();
        {
            const cs = microzig.interrupt.enter_critical_section();
            defer cs.leave();
            if (self.state.phase != .D or self.state.quarantined or !self.rf.enabled) return;
            if (!self.executor.pair_retired()) @panic("shared radio 802.15.4 MAC retirement readback failed");
            self.executor.sample_coex_counters();
        }
        const coex = @import("../coex.zig");
        if (self.enrolled) {
            @import("../ieee802154_coex.zig").esp_coex_ieee802154_status_disable();
            coex.pair_disable(.ieee802154);
            self.enrolled = false;
        }
        {
            const cs = microzig.interrupt.enter_critical_section();
            defer cs.leave();
            if (!self.executor.pair_retired()) @panic("shared radio 802.15.4 MAC retirement readback failed");
        }
        self.rf.lease.stop(.{});
        self.rf.enabled = false;
        pair_admission.finish_portable();
    }

    fn enable_pair(ptr: *anyopaque) Interface.Error!void {
        if (@import("../callback_context.zig").active()) return error.Busy;
        const self: *Radio = @ptrCast(@alignCast(ptr));
        {
            const cs = microzig.interrupt.enter_critical_section();
            defer cs.leave();
            if (!self.state.installed) return error.InvalidState;
            if (pair_admission.transition_pending()) return error.Busy;
            if (self.state.phase != .D) return as_void(self.dispatch_locked(.{ .enable = true }));
            if (self.state.quarantined) return error.HardwareFault;
            if (irq.get_mapped_interrupt(.zb_mac) != null or
                irq.get_mapped_interrupt(option.wake.source()) != null or irq.is_enabled(mac.slot))
                return error.Busy;
        }
        try pair_admission.start_portable();
        defer self.release_idle_rf();
        const offset = self.rf.lease.start(.{}) catch |err| {
            pair_admission.finish_portable();
            return err;
        };
        self.rf.enabled = true;
        self.executor.rf_started(offset, &self.rf.lease);
        {
            const cs = microzig.interrupt.enter_critical_section();
            defer cs.leave();
            self.executor.startup_fault = false;
            if (!self.executor.pair_reset(&self.state, true) or !self.executor.pair_ready())
                @panic("shared radio 802.15.4 startup reset readback failed");
            self.executor.configure_enabled_mac();
            if (!self.executor.pair_ready()) @panic("shared radio 802.15.4 startup configuration readback failed");
        }
        const rc = @import("../coex.zig").pair_enable(.ieee802154);
        if (rc != 0) {
            std.log.err("COEX enable_pair pair_enable(.ieee802154) rc={d}", .{rc});
            return error.HardwareFault;
        }
        @import("../ieee802154_coex.zig").esp_coex_ieee802154_status_enable();
        self.enrolled = true;

        const cs = microzig.interrupt.enter_critical_section();
        defer cs.leave();
        if (!self.executor.park_retired()) @panic("shared radio 802.15.4 startup retirement readback failed");
        return as_void(self.dispatch_locked(.{ .enable = true }));
    }

    fn disable_pair(ptr: *anyopaque) Interface.Error!void {
        if (@import("../callback_context.zig").active()) return error.Busy;
        const self: *Radio = @ptrCast(@alignCast(ptr));
        errdefer self.release_idle_rf();
        {
            const cs = microzig.interrupt.enter_critical_section();
            defer cs.leave();
            if (pair_admission.transition_pending()) return error.Busy;
            try as_void(self.dispatch_locked(.disable));
        }
        self.release_idle_rf();
        if (self.state.quarantined) return error.HardwareFault;
    }

    fn dispatch_locked(self: *Radio, call: core.Call) core.Reply {
        var unused: ?Interface.Event = null;
        return self.state.dispatch(&self.executor, &call, &unused);
    }

    fn observe(self: *Radio, call: core.Call) core.Reply {
        const cs = microzig.interrupt.enter_critical_section();
        defer cs.leave();
        return self.dispatch_locked(call);
    }

    fn dispatch(self: *Radio, call: core.Call) core.Reply {
        defer self.release_idle_rf();
        const cs = microzig.interrupt.enter_critical_section();
        defer cs.leave();
        return self.dispatch_locked(call);
    }

    fn transmit(self: *Radio, request: *const Interface.TxRequest) Interface.Error!void {
        return self.submit_tx(request, false, {});
    }

    inline fn submit_tx(self: *Radio, request: *const Interface.TxRequest, comptime observe_echo: bool, offer: if (observe_echo) mac.EchoOffer else void) Interface.Error!void {
        const vacant = blk: {
            const cs = microzig.interrupt.enter_critical_section();
            defer cs.leave();
            if (self.state.phase == .D) return error.InvalidState;
            break :blk (!variant.pair or !self.executor.is_parked()) and self.state.can_stage_tx();
        };
        // The only writer of this staging slot is this task. With no
        // admitted TX the ISR can't hand it to DMA before the reducer commits.
        const len = if (vacant) self.state.copy_tx(request.bytes) catch 255 else 255;
        const entropy = if (vacant and request.csma_ca and request.max_csma_backoffs != 0)
            variant.entropy()
        else
            1;
        const call: core.Call = .{ .tx = .{
            .len = len,
            .channel = request.channel,
            .cca = request.csma_ca,
            .max_backoffs = request.max_csma_backoffs,
            .retries = request.max_frame_retries,
            .timed = request.tx_at_us != null,
            .power = if (request.tx_power) |dbm| variant.effective_power(dbm) else null,
            .entropy = entropy,
        } };
        if (observe_echo) {
            defer self.release_idle_rf();
            const cs = microzig.interrupt.enter_critical_section();
            defer cs.leave();
            try as_void(self.dispatch_locked(call));
            // The admitted TX cannot service its terminal under this mask.
            self.executor.echo_windows.admit(offer);
            return;
        }
        return as_void(self.dispatch(call));
    }

    fn poll(self: *Radio, mode: Interface.PollMode) ?Interface.Event {
        if (variant.pair) self.service_coex_lifecycle();
        defer self.release_idle_rf();
        const cs = microzig.interrupt.enter_critical_section();
        defer cs.leave();
        var event: ?Interface.Event = null;
        const call: core.Call = .{ .poll = mode };
        _ = self.state.dispatch(&self.executor, &call, &event);
        // IDF v6.1.1 esp_ieee802154_dev.c:ieee802154_rx_frame_info_update
        // compensates the DMA metadata. Keep the reducer's raw frame view shared.
        if (variant.is_h2) if (event) |*result| switch (result.*) {
            .rx => |*frame| frame.rssi +|= self.executor.rssi_offset,
            .tx_done => |*done| if (done.ack) |*ack| {
                ack.rssi +|= self.executor.rssi_offset;
            },
            else => {},
        };
        return event;
    }

    fn typed_setting(self: *Radio, setting: core.Setting) Interface.Error!void {
        return as_void(self.dispatch(.{ .setting = setting }));
    }

    fn rssi(self: *Radio) Interface.Error!i8 {
        defer self.release_idle_rf();
        const cs = microzig.interrupt.enter_critical_section();
        defer cs.leave();
        self.executor.read_rssi = true;
        defer self.executor.read_rssi = false;
        return as_sample(self.dispatch_locked(.rssi));
    }
};

fn from(ptr: *anyopaque) *Radio {
    return @ptrCast(@alignCast(ptr));
}

const as_void = lifecycle.as_void;

fn as_sample(reply: core.Reply) Interface.Error!i8 {
    return switch (reply) {
        .failure => |err| err,
        .sample => |n| n,
        else => unreachable,
    };
}

fn effect(comptime call: core.Call) *const fn (*anyopaque) Interface.Error!void {
    return &struct {
        fn run(ptr: *anyopaque) Interface.Error!void {
            return as_void(from(ptr).dispatch(call));
        }
    }.run;
}

fn setter(comptime tag: std.meta.Tag(core.Setting)) *const fn (*anyopaque, @FieldType(core.Setting, @tagName(tag))) void {
    return &struct {
        fn run(ptr: *anyopaque, value: @FieldType(core.Setting, @tagName(tag))) void {
            _ = from(ptr).dispatch(.{ .setting = @unionInit(core.Setting, @tagName(tag), value) });
        }
    }.run;
}

fn typed_setter(comptime tag: std.meta.Tag(core.Setting)) *const fn (*anyopaque, @FieldType(core.Setting, @tagName(tag))) Interface.Error!void {
    return &struct {
        fn run(ptr: *anyopaque, value: @FieldType(core.Setting, @tagName(tag))) Interface.Error!void {
            return from(ptr).typed_setting(@unionInit(core.Setting, @tagName(tag), value));
        }
    }.run;
}

const LifecycleEntry = if (variant.pair) struct {
    const enable = Radio.enable_pair;
    const disable = Radio.disable_pair;
} else Lifecycle;

const vtable: Interface.VTable = .{
    .capabilities = Adapter.capabilities,
    .now_us = Adapter.now_us,
    .state = Adapter.state,
    .receive_sensitivity = Adapter.sensitivity,
    .enable = LifecycleEntry.enable,
    .disable = LifecycleEntry.disable,
    .sleep = effect(.sleep),
    .receive = Adapter.receive,
    .transmit = Adapter.transmit,
    .energy_scan = Adapter.scan,
    .cca = effect(.cca),
    .rssi = Adapter.rssi,
    .poll = Adapter.poll,
    .fault_pending = Adapter.fault_pending,
    .set_notify = Adapter.notify,
    .set_pan_id = setter(.pan),
    .set_short_address = setter(.short),
    .set_extended_address = setter(.extended),
    .set_pan_coordinator = setter(.coordinator),
    .set_promiscuous = setter(.promiscuous),
    .get_promiscuous = Adapter.promiscuous,
    .set_rx_on_when_idle = typed_setter(.idle),
    .set_tx_power = Adapter.set_power,
    .get_tx_power = Adapter.power,
    .set_cca_threshold = typed_setter(.threshold),
    .get_cca_threshold = Adapter.threshold,
    .set_src_match_enabled = setter(.match_enabled),
    .add_src_match = typed_setter(.match_add),
    .remove_src_match = typed_setter(.match_remove),
    .clear_src_match = setter(.match_clear),
};

const Adapter = struct {
    fn capabilities(_: *anyopaque) Interface.Capabilities {
        return core.State.capabilities;
    }
    fn now_us(ptr: *anyopaque) u64 {
        return from(ptr).observe(.now_us).time;
    }
    fn state(ptr: *anyopaque) Interface.State {
        return from(ptr).observe(.state).state;
    }
    fn sensitivity(_: *anyopaque) i8 {
        return variant.sensitivity_dbm;
    }
    fn receive(ptr: *anyopaque, channel: u8) Interface.Error!void {
        return as_void(from(ptr).dispatch(.{ .receive = channel }));
    }
    fn transmit(ptr: *anyopaque, request: *const Interface.TxRequest) Interface.Error!void {
        return from(ptr).transmit(request);
    }
    fn scan(ptr: *anyopaque, channel: u8, duration: u32) Interface.Error!void {
        return as_void(from(ptr).dispatch(.{ .scan = .{ .channel = channel, .duration = duration } }));
    }
    fn rssi(ptr: *anyopaque) Interface.Error!i8 {
        return from(ptr).rssi();
    }
    fn poll(ptr: *anyopaque, mode: Interface.PollMode) ?Interface.Event {
        return from(ptr).poll(mode);
    }
    fn fault_pending(ptr: *anyopaque) Interface.FaultPending {
        return from(ptr).observe(.fault_pending).fault;
    }
    fn notify(ptr: *anyopaque, hook: ?Interface.Notify) void {
        _ = from(ptr).dispatch(.{ .notify = hook });
    }
    fn promiscuous(ptr: *anyopaque) bool {
        return from(ptr).observe(.get_promiscuous).value;
    }
    fn set_power(ptr: *anyopaque, dbm: i8) Interface.Error!void {
        return from(ptr).typed_setting(.{ .power = variant.effective_power(dbm) });
    }
    fn power(ptr: *anyopaque) i8 {
        return from(ptr).observe(.get_tx_power).sample;
    }
    fn threshold(ptr: *anyopaque) Interface.Error!i8 {
        return as_sample(from(ptr).observe(.get_cca_threshold));
    }
};

const coex_diagnostics_types = @import("../ieee802154_coex.zig");
const reset_transaction = @import("../coex_reset_transaction.zig");
const bench_shared_reset = variant.pair and @hasDecl(root, "esp_ieee802154_shared_reset_bench") and root.esp_ieee802154_shared_reset_bench;
