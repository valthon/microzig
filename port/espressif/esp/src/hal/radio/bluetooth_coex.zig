//! ESP32-C6 BLE controller/HCI, and the ESP32-H2 one that runs beside 802.15.4, paired with the pinned ESP-IDF v6.1 libraries.
//! One controller per boot; storage and allocator must outlive it. No modem
//! sleep. Wi-Fi may run concurrently only in a Wi-Fi + BLE coexistence
//! image. See the port README for evidence.
const shared = @import("shared-registers");
const std = @import("std");
const Cutoff = @import("ieee802154_coex.zig").Cutoff;
const microzig = @import("microzig");
const abi = @import("ble/abi.zig");
const npl = @import("ble/npl.zig");
const StartupMemory = @import("ble/startup_memory.zig").StartupMemory;
pub const SecurityProvider = controller_core.SecurityProvider;
const lifecycle = @This();
const radio = @import("../radio.zig");
const rtos = @import("../rtos.zig");
const osi = @import("osi.zig");
const coex_chip = @import("coex_chip.zig");
const chip = if (coex_chip.is_h2) @import("ble/esp32_h2_coex.zig") else @import("ble/esp32_c6.zig");
const analog = @import("../analog/esp32_c6.zig");
const p = microzig.chip.peripherals;
const cs_enter = microzig.interrupt.enter_critical_section;
pub const host = controller_core.host;
const HCI_Transport = microzig.drivers.base.HCI_Transport;
const SessionGate = @import("ble/session.zig").SessionGate;

const blob_osi = @import("blob_osi.zig");
const shared_heap = @import("shared_heap.zig");
const controller_core = @import("ble/controller.zig");
extern const __ble_heap_ram_start: u8;
extern const __ble_heap_ram_end: u8;

pub const Error = radio.InitError || error{ AllocatorNotResident, RtosNotInitialized, AlreadyStarted, InvalidCpuClock, ControllerFailed, NotEnabled, InvalidPacket, NoBuffer, TransportFailed, ReceiveOverflow, Timeout } || (if (pair_selected) park_clock.ParkTimingError else error{}) || (if (coex_chip.is_h2) error{ClockTimeout} else error{});
pub const interrupt_slot: microzig.cpu.Interrupt = if (pair_selected) .interrupt28 else .interrupt29;
pub const PacketKind = controller_core.PacketKind;
pub const Packet = controller_core.Packet;
pub const receive_queue_capacity = controller_core.queue_capacity;
const ISR = controller_core.ISR;
// Only the blob's C ABI uses this singleton. Application state belongs to Controller.
var active: ?*Controller = null;
var session_gate: SessionGate = .{};
var delivery_open = false;
const invalid_generation = ~@as(SessionGate.Generation, 0);

/// A value bound to one publication of the coexistence controller.
pub const Session = struct {
    generation: SessionGate.Generation,

    fn admit(self: Session) error{ NotEnabled, WouldBlock }!*Controller {
        try controller_core.require_hci_task();
        const cs = cs_enter();
        defer cs.leave();
        const controller = active orelse return error.NotEnabled;
        try session_gate.admit(self.generation);
        return controller;
    }

    fn leave() void {
        const cs = cs_enter();
        defer cs.leave();
        session_gate.leave();
    }

    pub fn send_command(self: Session, data: []const u8) Error!void {
        _ = try self.admit();
        defer leave();
        const reported = heap_record.begin_reported();
        defer heap_record.end_reported(reported);
        return self.commit(controller_core.send_command_admitted(data));
    }

    pub fn send_acl(self: Session, data: []const u8) Error!void {
        _ = try self.admit();
        defer leave();
        const reported = heap_record.begin_reported();
        defer heap_record.end_reported(reported);
        return self.commit(controller_core.send_acl_admitted(data));
    }

    fn commit(self: Session, result: Error!void) Error!void {
        const cs = cs_enter();
        defer cs.leave();
        if (!session_gate.current(self.generation))
            return error.NotEnabled;
        return result;
    }

    pub fn receive(self: Session, timeout_ms: u32) Error!Packet {
        const cs = cs_enter();
        defer cs.leave();
        const controller = try self.admit();
        defer leave();
        const packet = controller_core.receive_admitted(controller, timeout_ms);
        if (!session_gate.current(self.generation))
            return error.NotEnabled;
        return packet;
    }

    pub fn bench_stage_acl(self: Session, data: []const u8, staged: *std.atomic.Value(bool)) Error!void {
        if (!measure_disable) @compileError("select the shared reset bench");
        _ = try self.admit();
        defer leave();
        const reported = heap_record.begin_reported();
        defer heap_record.end_reported(reported);
        return controller_core.send_acl_guarded(data, AclHold{
            .session = self,
            .staged = staged,
        });
    }

    const AclHold = struct {
        session: Session,
        staged: *std.atomic.Value(bool),

        pub fn before_submit(self: AclHold) error{ Timeout, NotEnabled, TransportFailed }!void {
            const cutoff = (park_clock.lifecycle_now() catch return error.Timeout).add(250_000 * 16);
            self.staged.store(true, .release);
            while (true) {
                const closed = closed: {
                    const cs = cs_enter();
                    defer cs.leave();
                    break :closed !session_gate.current(self.session.generation);
                };
                if (closed) {
                    // Read Local Version Information must be refused while
                    // this task still owns the admitted ACL allocation.
                    self.session.send_command(&.{ 1, 0x10, 0 }) catch |err|
                        return if (err == error.NotEnabled) error.NotEnabled else error.TransportFailed;
                    return error.TransportFailed;
                }
                const now = park_clock.lifecycle_now() catch return error.Timeout;
                if (!now.before(cutoff)) return error.Timeout;
                rtos.sleep(.from_ticks(1));
            }
        }
    };
};

pub const Controller = struct {
    npl_state: npl.State = undefined,
    vendor_memory: StartupMemory = .{},
    npl_memory: StartupMemory = .{},
    queue: rtos.Queue(?Packet) = undefined,
    storage: [receive_queue_capacity]?Packet = undefined,
    overflow: bool = false,
    enabled: bool = false,
    isrs: [8]?ISR = @splat(null),

    /// Adapt this controller to the allocation-free Zig host.
    pub fn transport(self: *Controller) HCI_Transport {
        const generation = self.session().generation;
        return Hci.bind_transport(@ptrFromInt(if (generation == 0) invalid_generation else generation));
    }

    pub fn did_overflow(self: *const Controller) bool {
        return controller_core.read_overflow(&self.overflow);
    }

    pub fn session(self: *const Controller) Session {
        if (!pair_selected) @compileError("select an IEEE 802.15.4 coexistence set");
        const cs = cs_enter();
        defer cs.leave();
        return .{ .generation = if (active == self and self.enabled) session_gate.generation else 0 };
    }

    /// Start from task context. In coexistence mode, failure before the NPL
    /// worker is created releases the provisional claim. After that point the
    /// controller has no verified partial-start teardown.
    pub fn start(self: *Controller, allocator: std.mem.Allocator) Error!void {
        const callbacks = @import("callback_context.zig");
        if (callbacks.in_isr()) return error.WouldBlock;
        if (!rtos.is_initialized()) return error.RtosNotInitialized;
        if (callbacks.active()) return error.WouldBlock;
        if (pair_selected and pair_admission.needs_owner())
            return pair_admission.run_on_owner(start, .{ self, allocator });
        comptime {
            @export(&Hci.blob_putchar, .{ .name = "_putchar" });
            @import("ble/os_mempool.zig").export_symbols();
            switch (@import("../compatibility.zig").chip) {
                .esp32_c6 => {},
                .esp32_h2 => if (!pair_selected) @compileError("select the ESP32-H2 BLE controller through hal.bluetooth"),
                else => @compileError("BLE controller is supported only on ESP32-C6 and ESP32-H2"),
            }
            if (!microzig.options.hal.radio.radios.ble)
                @compileError("select hal.radio.radios.ble=true for exclusive BLE mode");
            microzig.cpu.interrupt.expect_handler(interrupt_slot, interrupt_handler);
            if (pair_selected) verify_pair_abi();
        }
        if (radio.coex_enabled and @import("callback_context.zig").active()) return error.WouldBlock;
        if (radio.coex_enabled)
            try controller_core.check_allocator_residency(try shared_heap.allocator(), .{
                .start = @intFromPtr(&__ble_heap_ram_start),
                .end = @intFromPtr(&__ble_heap_ram_end),
            });
        try chip.Chip.admit();
        // A slow noise source fails the start here instead of a hook call.
        if (coex_chip.is_h2) _ = @import("../rng.zig").ble_random_u32() catch return error.ClockTimeout;
        if (pair_selected) try pair_admission.start_live_peer();
        defer if (pair_selected) pair_admission.settle_peer(.idle);
        defer if (pair_selected) park_clock.report_park_diagnostics();
        {
            const cs = cs_enter();
            defer cs.leave();
            if (active != null) return error.AlreadyStarted;
        }
        if (coex_chip.is_h2) try chip.prepare_start();
        const park = if (pair_selected) try Portable.park_for_peer(.ordinary) else {};
        _ = try self.start_parked(.{ .first = allocator }, park);
    }

    /// A first start builds the radio and the NPL state over the
    /// application's allocator. A restart keeps both and starts the worker
    /// `Restart.prepare` reserved, so it takes no allocator.
    const Start = union(enum) {
        first: std.mem.Allocator,
        restart: *rtos.Task,
    };

    fn start_parked(self: *Controller, mode: Start, park: if (pair_selected) Portable.PeerPark else void) Error!?Portable.PeerPark.Completion {
        const reported = heap_record.begin_reported();
        defer heap_record.end_reported(reported);
        const reserved = mode == .restart;
        const cold = pair_selected and park.radio == null and !reserved;
        if (pair_selected and !cold) park_clock.begin_park_wait(park.backstop);
        defer if (pair_selected) park_clock.end_park_wait();
        shared_pulsed = false;
        timer4_requested = false;
        irq_open = false;
        self.queue = .init(&self.storage);
        switch (mode) {
            .restart => |task| {
                check_park(park);
                self.npl_state.start_prepared(task);
            },
            .first => |allocator| {
                errdefer _ = park.finish(false);
                try radio.init(allocator);
                errdefer if (!pair_selected or cold) radio.deinit_verified() else radio.deinit_parked(park.backstop);
                self.npl_state.init_in_place(allocator);
                if (!cold) check_park(park);
                try self.npl_state.start(@import("timer.zig").coex_task_priority(), between_polls);
            },
        }
        if (reserved) {
            self.vendor_memory.replay();
            self.npl_memory.replay();
        } else {
            self.vendor_memory = .{ .backing = shared_heap.route() orelse fatal.panic("BLE vendor heap unavailable after admission") };
            self.npl_memory = .{ .backing = self.npl_state.allocator() };
            self.npl_state.hook_allocator = self.npl_memory.allocator();
        }
        {
            const cs = cs_enter();
            defer cs.leave();
            active = self;
            delivery_open = true;
        }
        errdefer @panic("shared radio BLE startup failed after worker publication");
        if (measure_disable and reserved) restart_trace.mark(.register_callbacks_and_enable_clocks);
        try controller_core.register_hooks(Startup{ .park = if (cold) null else park, .trace = reserved }, &ext_funcs);
        if (!cold) check_park(park);
        clocks_enable();
        if (measure_disable and reserved) restart_trace.mark(.local_reset);
        if (pair_selected) {
            // The first PHY enable can run full RF calibration. With no
            // portable producer to park, finish it before the first edge
            // starts the single reset budget.
            if (cold) osi.phy_modem_enable(.bt);
            const cs = cs_enter();
            defer cs.leave();
            if (!cold) _ = park.sample_before() catch |err| return park_timing("start.reset_preparation", err);
            allow_reset(park, cold);
            pulse_while_parked(chip.local_reset_asserted, chip.local_reset_released);
        }
        defer if (pair_selected) revoke_reset();
        if (pair_selected and cold) park_clock.begin_park_wait(reset_park.?.backstop);
        if (measure_disable and reserved) restart_trace.mark(.register_coex_and_baseband);
        const startup: Startup = .{ .park = reset_park.?, .trace = reserved };
        var cfg = config();
        try controller_core.initialize(startup, chip.Chip, &cfg, &self.npl_state, &coex_funcs, reserved);
        if (measure_disable and reserved) restart_trace.mark(.init_stack_and_hci);
        try controller_core.initialize_stack(startup, chip.Chip, self, Hci);
        if (measure_disable and reserved) restart_trace.mark(.enable_phy_baseband_and_coex);
        // bt.c: PHY for the BT modem, baseband, then the coexistence vote.
        if (!cold) osi.phy_bt_enable_before(startup.park.?.backstop);
        check_park(startup.park.?);
        if (analog.temporary_zb_clock(true)) |proof| return clock_gate_failure("start.btbb_clock_acquire.CLK_CONF", proof.expected, proof.actual);
        _ = startup.park.?.sample_before() catch |err| return park_timing("start.btbb_clock_acquire_cutoff", err);
        coex.btbb_enable_parked(startup.park.?) catch @panic("shared radio BLE BTBB enable lock or deadline failed");
        _ = startup.park.?.sample_before() catch |err| return park_timing("start.btbb_enable_cutoff", err);
        if (analog.temporary_zb_clock(false)) |proof| return clock_gate_failure("start.btbb_clock_release.CLK_CONF", proof.expected, proof.actual);
        _ = startup.park.?.sample_before() catch |err| return park_timing("start.btbb_cutoff", err);
        try checked_vendor("pair_enable.ble", coex.pair_enable_before(.ble, startup.park.?.backstop));
        if (measure_disable and reserved) restart_trace.mark(.enable_stack);
        try controller_core.enable_stack(startup);
        if (measure_disable and reserved) restart_trace.mark(.enable_controller_and_pulse);
        const pulsed_park = enable: {
            osi.phy_temperature_lock_before(reset_park.?.backstop);
            defer osi.phy_temperature_unlock();
            _ = reset_park.?.sample_before() catch |err| return park_timing("start.controller_enable_entry_cutoff", err);
            try controller_core.enable_controller(startup);
            if (reserved and !shared_pulsed) reset_pair_modem(5, 1);
            const proof = reset_park.?;
            revoke_reset();
            check_park(proof);
            if (measure_disable and reserved) restart_trace.mark(.restore_baseband);
            if (shared_pulsed) try restore_btbb(proof);
            break :enable proof;
        };
        {
            const cs = cs_enter();
            defer cs.leave();
            if (measure_disable and reserved) restart_trace.mark(.restore_mac_and_rearm);
            const completion = pulsed_park.finish_with(shared_pulsed or reserved, Publisher{
                .controller = self,
                .trace = reserved,
            });
            if (measure_disable and reserved)
                restart_trace.mark_at(.finished, if (completion) |sample| sample.ticks else null);
            return completion;
        }
    }

    const Publisher = struct {
        controller: *Controller,
        trace: bool,

        pub fn publish(self: Publisher, park: Portable.PeerPark) void {
            if (measure_disable and self.trace) restart_trace.mark(.publish_ble);
            self.publish_checked(park) catch |err| panic_lifecycle("shared radio BLE publication failed", err);
        }

        fn publish_checked(self: Publisher, park: Portable.PeerPark) Error!void {
            check_park(park);
            if (timer4_requested) {
                chip.configure_timer4(CoexModemHw{});
                check_park(park);
                (CoexModemHw{}).timer_enable(4);
                verify_timer4_arm(park);
                _ = park.sample_before() catch |err| return park_timing("start.timer4_enable_cutoff", err);
            }
            try self.controller.publish_irqs();
            _ = park.sample_before() catch |err| return park_timing("start.publish_cutoff", err);
            self.controller.vendor_memory.publish();
            self.controller.npl_memory.publish();
            _ = try session_gate.publish();
            controller_core.set_key_material_enabled(true);
            self.controller.enabled = true;
        }
    };

    pub fn restart_for_shared_reset(self: *Controller) Error!?Portable.PeerPark.Completion {
        const callbacks = @import("callback_context.zig");
        if (callbacks.in_isr()) return error.WouldBlock;
        {
            const cs = cs_enter();
            defer cs.leave();
            if (active != self or !self.enabled) return error.NotEnabled;
            if (callbacks.active()) return error.WouldBlock;
            if (pair_admission.needs_owner() or !pair_admission.transition_pending()) return error.Busy;
        }
        defer {
            if (measure_disable) restart_trace.failure = park_clock.park_failure_snapshot();
            park_clock.report_park_diagnostics();
        }
        var restart: Restart = .{ .controller = self };
        // Keep a ready lifecycle owner ahead of background application work.
        // Radio workers and ISRs keep their priorities and can service waits.
        rtos.begin_lifecycle_priority_floor();
        defer rtos.end_lifecycle_priority_floor();
        try reset_transaction.restart(Error, &restart);
        return restart.completion;
    }

    const Restart = struct {
        controller: *Controller,
        worker: *rtos.Task = undefined,
        completion: ?Portable.PeerPark.Completion = null,

        pub fn prepare(self: *Restart) Error!void {
            try chip.Chip.admit();
            self.worker = try self.controller.npl_state.prepare_worker(@import("timer.zig").coex_task_priority(), between_polls);
        }

        pub fn cancel(self: Restart) void {
            rtos.detach_task(self.worker);
            rtos.free_exited_task(self.controller.npl_state.allocator(), self.worker);
        }

        pub fn stop_parked(self: Restart) Error!Portable.PeerPark {
            return self.controller.stop_on_owner(true, if (measure_disable) null else {}) catch |err| {
                // Admission can refuse a stop while preserving the session.
                if (pair_selected and err == error.Busy) return err;
                park_clock.record_park_failure(.{ .step = "BLE restart.stop", .actual = @intFromError(err) });
                return err;
            };
        }

        pub fn start_parked(self: *Restart, park: Portable.PeerPark) Error!void {
            if (measure_disable) restart_trace.mark(.start_entry);
            self.completion = self.controller.start_parked(.{ .restart = self.worker }, park) catch
                fatal.panic("shared radio BLE restart failed after controller stop");
        }
    };

    pub fn stop_for_coex(self: *Controller) Error!void {
        if (!pair_selected) @compileError("select an IEEE 802.15.4 coexistence set");
        return pair_admission.run_on_owner(stop_and_rearm, .{ self, if (measure_disable) null else {} });
    }

    pub fn stop_for_coex_observed(self: *Controller, boundary: *const fn (bool) void) Error!void {
        if (!pair_selected or !measure_disable) @compileError("select the shared reset bench");
        return pair_admission.run_on_owner(stop_and_rearm, .{ self, boundary });
    }

    const Boundary = if (measure_disable) ?*const fn (bool) void else void;

    fn stop_and_rearm(self: *Controller, boundary: Boundary) Error!void {
        defer park_clock.report_park_diagnostics();
        _ = try self.stop_on_owner(false, boundary);
    }

    fn stop_on_owner(self: *Controller, keep_parked: bool, boundary: Boundary) Error!Portable.PeerPark {
        const reported = heap_record.begin_reported();
        defer heap_record.end_reported(reported);
        if (measure_disable) if (boundary) |observe| observe(true);
        defer if (measure_disable) if (boundary) |observe| observe(false);
        if (!keep_parked) try pair_admission.start_live_peer();
        defer if (!keep_parked) pair_admission.settle_peer(.idle);
        const clock = park_clock.public_ticks;
        {
            const cs = cs_enter();
            defer cs.leave();
            if (active != self) return error.NotEnabled;
            if (!controller_idle_locked()) return error.Busy;
        }
        // r_ble_controller_disable calls r_ble_phy_disable, whose pinned
        // code writes the BTBB bank even on the timer-only reset-hook path.
        const budget: Portable.ParkBudget = if (keep_parked and microzig.options.hal.radio.radios.wifi)
            .triple_restart
        else
            .ordinary;
        const park = try Portable.park_for_peer(budget);
        park_clock.begin_park_wait(park.backstop);
        defer park_clock.end_park_wait();
        const idle = close: {
            const cs = cs_enter();
            defer cs.leave();
            if (!controller_idle_locked()) break :close false;
            self.close_hci_locked();
            break :close true;
        };
        if (!idle) {
            _ = park.finish(false);
            return error.Busy;
        }
        errdefer @panic("shared radio BLE shutdown failed after HCI close");
        shutdown.drain_hci(HciDrain{}, park.backstop) catch @panic("shared radio BLE HCI callbacks did not drain");
        if (measure_disable and keep_parked) {
            const active_budget: Portable.ParkBudget = if (park.radio != null) budget else .ordinary;
            restart_trace = .{ .cutoff = @backingInt(park.cutoff), .budget_ticks = active_budget.ticks() };
        }
        errdefer if (measure_disable and keep_parked) restart_trace.mark(.stop_failed);
        if (measure_disable and keep_parked) restart_trace.mark(.disable_controller);
        check_park(park);
        shared_pulsed = false;
        timer4_requested = false;
        allow_reset(park, false);
        defer revoke_reset();
        while (true) {
            {
                osi.phy_temperature_lock_before(park.backstop);
                defer osi.phy_temperature_unlock();
                // An admitted HCI call can queue work while admission closes.
                if (controller_idle()) {
                    const disable_started_at: u52 = if (measure_disable) try clock() else 0;
                    _ = park.sample_before() catch |err| return park_timing("stop_on_owner.controller_disable", err);
                    const status = Retirement.r_ble_controller_disable();
                    if (measure_disable) {
                        const stopped_at = try clock();
                        disable_durations.observe(@as(u52, @bitCast(stopped_at -% disable_started_at)));
                    }
                    if (status != 0) return controller_failure("stop_on_owner.r_ble_controller_disable", @bitCast(status));
                    break;
                }
            }
            wait_park_worker(park) catch |err| {
                if (!controller_idle() or err != error.Timeout)
                    @panic("shared radio BLE controller did not become idle after HCI close");
            };
        }
        if (measure_disable and keep_parked) restart_trace.mark(.fence_irqs_and_drain_worker);
        check_park(park);
        {
            const cs = cs_enter();
            defer cs.leave();
            check_park(park);
            (CoexModemHw{}).timer_disable(4);
            if (!timer4_is_retired()) return controller_failure("stop_on_owner.timer4_enable_readback", timer4_readback());
            check_park(park);
            irq_open = false;
            self.unmap_irqs();
        }
        check_park(park);
        self.npl_state.begin_retirement();
        self.npl_state.wake_retirement_worker();
        while (true) {
            if (self.npl_state.worker_quiet() and hci_drained()) break;
            wait_park_worker(park) catch |err| {
                if (!self.npl_state.worker_quiet() or !hci_drained() or err != error.Timeout)
                    @panic("shared radio BLE worker did not stop");
                break;
            };
        }
        check_park(park);
        if (measure_disable and keep_parked) restart_trace.mark(.disable_and_deinit_stack);
        const Registration = struct {
            noinline fn install() callconv(.c) void {
                abi.install_paired_hci(.drop, &drop_event, &drop_acl, null);
            }
        };
        comptime @export(&Registration.install, .{ .name = "esp154_hci_retirement" });
        Registration.install();
        check_park(park);
        Retirement.conn_stack_disable();
        check_park(park);
        Retirement.sync_stack_disable();
        check_park(park);
        Retirement.scan_stack_disable();
        check_park(park);
        Retirement.extAdv_stack_disable();
        check_park(park);
        Retirement.adv_stack_disable();
        check_park(park);
        Retirement.base_stack_disable();
        check_park(park);
        Retirement.r_esp_ble_msys_deinit();
        check_park(park);
        Retirement.conn_stack_deinitEnv();
        check_park(park);
        Retirement.sync_stack_deinitEnv();
        check_park(park);
        Retirement.scan_stack_deinitEnv();
        check_park(park);
        Retirement.extAdv_stack_deinitEnv();
        check_park(park);
        Retirement.adv_stack_deinitEnv();
        check_park(park);
        Retirement.base_stack_deinitEnv();
        check_park(park);
        if (measure_disable and keep_parked) restart_trace.mark(.deinit_controller_and_unregister);
        const deinit_status = Retirement.r_ble_controller_deinit();
        if (deinit_status != 0) return controller_failure("stop_on_owner.r_ble_controller_deinit", @bitCast(deinit_status));
        check_park(park);
        Retirement.esp_ble_unregister_bb_funcs();
        check_park(park);
        Retirement.esp_unregister_npl_funcs();
        check_park(park);
        Retirement.esp_unregister_ext_funcs();
        check_park(park);
        revoke_reset();
        {
            const cs = cs_enter();
            defer cs.leave();
            if (!self.irqs_retired()) return controller_failure("stop_on_owner.irq_retirement", 0);
            if (!timer4_is_retired()) return controller_failure("stop_on_owner.timer4_retirement", timer4_readback());
            _ = park.sample_before() catch |err| return park_timing("stop_on_owner.retirement_cutoff", err);
        }
        if (measure_disable and keep_parked) restart_trace.mark(.restore_stop_baseband);
        if (shared_pulsed or park.radio != null) {
            osi.phy_temperature_lock_before(park.backstop);
            defer osi.phy_temperature_unlock();
            try restore_btbb(park);
        }
        if (measure_disable and keep_parked) restart_trace.mark(.join_worker);
        while (true) {
            if (self.npl_state.finish_retirement(park.backstop, keep_parked)) break;
            wait_park_worker(park) catch |err| {
                if (err != error.Timeout or !self.npl_state.finish_retirement(park.backstop, keep_parked))
                    @panic("shared radio BLE worker did not join");
                break;
            };
        }
        {
            const cs = cs_enter();
            defer cs.leave();
            check_park(park);
            self.isrs = @splat(null);
            self.queue = .init(&self.storage);
            self.overflow = false;
        }
        if (measure_disable and keep_parked) restart_trace.mark(.retire_votes_clocks_and_radio);
        // ESP-IDF esp_coexist_internal.h: scheme type 1 is BLE.
        check_park(park);
        osi.coex_schm_status_bit_clear(1, std.math.maxInt(u32));
        check_park(park);
        coex.pair_disable_before(.ble, park.backstop);
        check_park(park);
        coex.btbb_disable_parked(park.backstop) catch @panic("shared radio BLE BTBB disable lock timed out");
        check_park(park);
        osi.phy_bt_disable_before(park.backstop);
        check_park(park);
        {
            const cs = cs_enter();
            defer cs.leave();
            check_park(park);
            const private_clocks_off = if (coex_chip.is_h2) chip.private_clocks_off else .{
                .CLK_BLE_TIMER_EN = 0,
                .CLK_MODEM_SEC_EN = 0,
                .CLK_MODEM_SEC_ECB_EN = 0,
                .CLK_MODEM_SEC_CCM_EN = 0,
                .CLK_MODEM_SEC_BAH_EN = 0,
                .CLK_MODEM_SEC_APB_EN = 0,
            };
            shared.modify(&p.MODEM_SYSCON.CLK_CONF, private_clocks_off);
            if (!coex_chip.is_h2) shared.modify(&p.MODEM_LPCON.CLK_CONF, .{ .CLK_LP_TIMER_EN = 0 });
            asm volatile ("fence iorw, iorw" ::: .{ .memory = true });
            if (!register_matches(&p.MODEM_SYSCON.CLK_CONF, private_clocks_off) or
                (!coex_chip.is_h2 and !register_matches(&p.MODEM_LPCON.CLK_CONF, .{ .CLK_LP_TIMER_EN = 0 })))
                @panic("shared radio BLE register readback failed");
            analog.shared_clocks_set_enabled(.ble, false);
        }
        check_park(park);
        // A restart inherits the incumbent's reference and all startup
        // backing blocks after the vendor and NPL producers have retired.
        if (keep_parked) {
            self.vendor_memory.verify_retired();
            self.npl_memory.verify_retired();
        } else {
            self.vendor_memory.deinit();
            self.npl_memory.deinit();
            radio.deinit_parked(park.backstop);
        }
        {
            const cs = cs_enter();
            defer cs.leave();
            active = null;
        }
        if (measure_disable and keep_parked) restart_trace.mark(.stop_finished);
        if (!keep_parked) _ = park.finish(true);
        return park;
    }

    fn unmap_irqs(self: *Controller) linksection(".iram1.esp154") void {
        const irq = microzig.cpu.interrupt;
        irq.disable(interrupt_slot);
        for (self.isrs) |slot| if (slot) |entry| {
            irq.map(entry.source, null);
        };
    }

    fn irqs_retired(_: *Controller) bool {
        const irq = microzig.cpu.interrupt;
        const status = irq.Status.init();
        if (irq.is_enabled(interrupt_slot) or irq.is_pending(interrupt_slot)) return false;
        for (chip.Chip.interrupt_sources) |id| {
            const source: irq.Source = @fromBackingInt(@as(u7, @intCast(id)));
            if (irq.get_mapped_interrupt(source) != null or status.is_set(source)) return false;
        }
        return true;
    }

    fn publish_irqs(self: *Controller) error{ControllerFailed}!void {
        const irq = microzig.cpu.interrupt;
        irq.set_type(interrupt_slot, .level);
        irq.set_priority(interrupt_slot, .highest);
        for (self.isrs) |slot| if (slot) |entry| {
            if (irq.get_mapped_interrupt(entry.source)) |mapped| {
                park_clock.record_park_failure(.{ .step = "BLE publish_irqs.unmapped", .address = @backingInt(entry.source), .actual = @backingInt(mapped) });
                return error.ControllerFailed;
            }
        };
        for (self.isrs) |slot| if (slot) |entry| {
            irq.map(entry.source, interrupt_slot);
            const mapped = irq.get_mapped_interrupt(entry.source);
            if (mapped != interrupt_slot) {
                park_clock.record_park_failure(.{ .step = "BLE publish_irqs.route", .address = @backingInt(entry.source), .expected = @backingInt(interrupt_slot), .actual = if (mapped) |slot_id| @backingInt(slot_id) else 0 });
                return error.ControllerFailed;
            }
        };
        irq_open = true;
        irq.enable(interrupt_slot);
        if (!irq.is_enabled(interrupt_slot) or irq.get_type(interrupt_slot) != .level or
            irq.get_priority(interrupt_slot) != .highest)
        {
            park_clock.record_park_failure(.{ .step = "BLE publish_irqs.slot", .address = @backingInt(interrupt_slot), .actual = @as(u32, @intFromBool(irq.is_enabled(interrupt_slot))) << 16 |
                @as(u32, @backingInt(irq.get_type(interrupt_slot))) << 8 |
                @as(u32, @backingInt(irq.get_priority(interrupt_slot))) });
            return error.ControllerFailed;
        }
    }

    fn close_hci_locked(self: *Controller) linksection(".iram1.esp154") void {
        session_gate.close();
        delivery_open = false;
        self.enabled = false;
        controller_core.set_key_material_enabled(false);
        var hptw = false;
        // A full queue cannot have a receiver waiting for a packet.
        _ = self.queue.put_one_from_isr(null, &hptw);
        if (hptw) rtos.yield_from_isr();
    }
};

fn verify_pair_abi() void {
    const Fixture = @import("c6-ieee802154-coex-abi");
    const Native = Fixture.c6_ble_coex_funcs_t;
    if (@sizeOf(abi.CoexFuncs) != @sizeOf(Native) or @alignOf(abi.CoexFuncs) != @alignOf(Native) or
        coex_funcs.magic != Fixture.C6_BLE_COEX_MAGIC or coex_funcs.version != Fixture.C6_BLE_COEX_VERSION or
        @offsetOf(abi.CoexFuncs, "set") != @offsetOf(Native, "schm_status_bit_set") or
        @offsetOf(abi.CoexFuncs, "clear") != @offsetOf(Native, "schm_status_bit_clear") or
        @TypeOf(CoexModemHw.coex_hw_timer_set) != @TypeOf(Fixture.coex_hw_timer_set) or
        @TypeOf(CoexModemHw.coex_hw_timer_enable) != @TypeOf(Fixture.coex_hw_timer_enable) or
        @TypeOf(CoexModemHw.coex_hw_timer_disable) != @TypeOf(Fixture.coex_hw_timer_disable))
        @compileError("BLE coexistence ABI mismatch");
}

fn checked(rc: c_int) error{ControllerFailed}!void {
    if (rc != 0) return error.ControllerFailed;
}

inline fn checked_vendor(comptime operation: []const u8, rc: c_int) error{ControllerFailed}!void {
    if (pair_selected and rc != 0) log_vendor_failure(operation, rc);
    return checked(rc);
}

noinline fn log_vendor_failure(operation: []const u8, rc: c_int) void {
    park_clock.record_park_failure(.{ .step = operation, .actual = @bitCast(rc) });
}

noinline fn controller_failure(step: []const u8, detail: u32) error{ControllerFailed} {
    park_clock.record_park_failure(.{ .step = step, .actual = detail });
    return error.ControllerFailed;
}
const Hci = controller_core.Core(struct {
    pub const Lifecycle = HciLifecycle;
    pub const interrupt_sources = chip.Chip.interrupt_sources;
});
const HciLifecycle = struct {
    pub const Handle = lifecycle.Controller;
    pub const TransportSession = lifecycle.Session;
    pub const interrupt_slot = lifecycle.interrupt_slot;

    pub inline fn decode_session(context: *anyopaque) TransportSession {
        return .{ .generation = @intFromPtr(context) };
    }

    pub inline fn owner() ?*Handle {
        return active;
    }

    pub inline fn routes_published() bool {
        return lifecycle.irq_open;
    }

    pub inline fn dispatch_allowed() bool {
        return lifecycle.irq_open;
    }

    pub fn invalid_source(source: c_int) void {
        park_clock.record_park_failure(.{ .step = "BLE intr_alloc.source", .actual = @bitCast(source) });
    }

    pub inline fn delivery_allowed(self: *Controller) bool {
        return active == self and delivery_open;
    }

    pub const track_callback = account_callback;

    pub inline fn receipt_time() ?u64 {
        return if (park_clock.public_ticks()) |ticks| ticks / 16 else |_| null;
    }
};

// The restartable controller's extended pools can allocate from IRQ.
// Admission verifies the attached route before publishing these hooks.
fn hook_malloc(len: usize) linksection(".ram_text") callconv(.c) ?*anyopaque {
    const controller = active orelse return null;
    return blob_osi.malloc_from(controller.vendor_memory.allocator(), len, @returnAddress());
}

fn hook_free(ptr: ?*anyopaque) linksection(".ram_text") callconv(.c) void {
    const allocation = ptr orelse return;
    const controller = active orelse fatal.panic("BLE free after controller retirement");
    blob_osi.free_to(controller.vendor_memory.allocator(), allocation, @returnAddress());
}

// libble_app.a ble_interface_rom.c.o: enable+0x96 creates r_ble_ll_task
// through ExtFuncs; disable+0x20 deletes that handle before stopping the PHY.
fn hook_task_create(entry: ?*anyopaque, name: [*c]const u8, depth: u32, arg: ?*anyopaque, priority: u32, handle: ?*anyopaque, _: u32) callconv(.c) c_int {
    const controller = active orelse return -1;
    const task = blob_osi.spawn_task_from(controller.vendor_memory.allocator(), entry, name, depth, arg, priority, false, @returnAddress()) orelse return -1;
    if (handle) |out| @as(**rtos.Task, @ptrCast(@alignCast(out))).* = task;
    return 1;
}

fn hook_task_delete(handle: ?*anyopaque) callconv(.c) void {
    const controller = active orelse fatal.panic("BLE task deletion after controller retirement");
    rtos.require_reap_context();
    const task: *rtos.Task = @ptrCast(@alignCast(handle orelse fatal.panic("BLE task deletion without a handle")));
    rtos.detach_task(task);
    rtos.free_exited_task(controller.vendor_memory.allocator(), task);
}

const ext_funcs: abi.ExtFuncs linksection(".dram1.ble_ext_funcs") = ext_hooks;
const ext_hooks = controller_core.ext_hooks(struct {
    pub const intr_alloc = Hci.intr_alloc;
    pub const intr_free = Hci.intr_free;
    pub const malloc = hook_malloc;
    pub const free = hook_free;
    pub const task_create = hook_task_create;
    pub const task_delete = hook_task_delete;
    pub const assertion = controller_assert;
    pub const random = Hci.random;
    pub const reset_modem = reset_pair_modem;
});
pub const coex_funcs: abi.CoexFuncs = .{ .set = scheme_set, .clear = scheme_clear };
fn scheme_set(kind: u32, bits: u32) linksection(".iram1.esp154") callconv(.c) void {
    if (!admit_scheme()) return;
    defer account_callback(false);
    osi.pair_schm_status_bit_set(kind, bits);
}

fn scheme_clear(kind: u32, bits: u32) linksection(".iram1.esp154") callconv(.c) void {
    if (!admit_scheme()) return;
    defer account_callback(false);
    osi.pair_schm_status_bit_clear(kind, bits);
}

inline fn admit_scheme() bool {
    const cs = cs_enter();
    defer cs.leave();
    if (active == null) return false;
    if (!delivery_open) return false;
    callback_count += 1;
    return true;
}

// This slot can run with the cache disabled. Halt locally with interrupts
// masked so the exception vector and flash-backed panic path are never entered.
fn controller_assert(_: u32, _: [*:0]const u8, _: u32, _: u32) linksection(".ram_text") callconv(.c) void {
    if (pair_selected) fatal.panic("BLE controller assertion");
    @import("ble/abi.zig").halt_cache_off();
}

pub const interrupt_handler = Hci.interrupt_handler;

// C6 TRM v1.2 §8.2.4.4, §8.5 and H2 TRM v1.2 MODEM_SYSCON/LPCON clock/reset
// registers; C6 sequence and crystal divider from IDF v5.5.1 modem_clock.c,
// modem_syscon_ll.h and bt.c esp_bt_rtc_slow_clk_select.
fn clocks_enable() void {
    const cs = cs_enter();
    defer cs.leave();
    const timer_clock = chip.enable_clocks_locked();
    asm volatile ("fence iorw, iorw" ::: .{ .memory = true });
    if (!register_matches(&p.MODEM_SYSCON.CLK_CONF, chip.private_clocks_on) or
        !register_matches(&p.MODEM_SYSCON.CLK_CONF1, .{ .CLK_BT_APB_EN = 1, .CLK_BT_EN = 1 }) or
        !(if (coex_chip.is_h2)
            register_matches(&p.MODEM_LPCON.CLK_CONF, .{ .CLK_COEX_EN = 1 })
        else
            register_matches(&p.MODEM_LPCON.CLK_CONF, .{ .CLK_LP_TIMER_EN = 1, .CLK_COEX_EN = 1 }) and
                register_matches(&p.MODEM_LPCON.LP_TIMER_CONF, timer_clock)))
        @panic("shared radio BLE register readback failed");
}

const Startup = struct {
    park: ?Portable.PeerPark,
    trace: bool,

    pub fn before(self: Startup, comptime operation: []const u8) Error!void {
        if (self.park) |park| check_park(park);
        if (measure_disable and self.trace and comptime std.mem.eql(u8, operation, "r_ble_controller_init"))
            restart_trace.mark(.controller_init);
    }

    pub fn after(self: Startup, comptime operation: []const u8, rc: c_int) Error!void {
        const initializing = comptime std.mem.eql(u8, operation, "r_ble_controller_init");
        if (initializing) check_park(self.park.?);
        if (rc != 0) log_vendor_failure(operation, rc);
    }
};

const reset_transaction = @import("coex_reset_transaction.zig");
var reset_park: ?Portable.PeerPark = null;
var reset_unowned_start = false;
const fatal = @import("fatal.zig");
const heap_record = @import("heap_record.zig");

inline fn fail_mac_reset(comptime step: [:0]const u8, _: park_clock.MacProof) noreturn {
    fatal.panic(step);
}

inline fn fail_reset(comptime step: [:0]const u8) noreturn {
    fatal.panic(step);
}

inline fn fail_reset_timing(comptime step: [:0]const u8, _: park_clock.ParkTimingError) noreturn {
    fatal.panic(step);
}

inline fn register_matches(register: anytype, fields: anytype) bool {
    const Fields = @TypeOf(register.read());
    var mask: Fields = @bitCast(@as(u32, 0));
    var expected = mask;
    inline for (@typeInfo(@TypeOf(fields)).@"struct".field_names) |field| {
        @field(mask, field) = ~@as(@FieldType(Fields, field), 0);
        @field(expected, field) = @field(fields, field);
    }
    return register.raw & @as(u32, @bitCast(mask)) == @as(u32, @bitCast(expected));
}

var shared_pulsed = false;
var timer4_requested = false;
var irq_open = false;

const coex = @import("coex.zig");
const Portable = @import("ieee802154/portable.zig").Radio;
const park_clock = @import("ieee802154_coex.zig");

noinline fn clock_gate_failure(step: []const u8, expected: u2, actual: u2) error{ControllerFailed} {
    park_clock.record_park_failure(.{ .step = step, .expected = expected, .actual = actual });
    return error.ControllerFailed;
}

noinline fn panic_lifecycle(comptime operation: []const u8, err: anyerror) noreturn {
    std.debug.panic(operation ++ ": {s}", .{@errorName(err)});
}

noinline fn check_park(park: Portable.PeerPark) void {
    _ = park.sample_before() catch |err| fail_reset_timing("shared radio BLE park backstop passed", err);
}

fn wait_park_worker(park: Portable.PeerPark) (park_clock.ParkTimingError || error{Timeout})!void {
    const remaining = park_clock.whole_ticks_while_parked(park) catch |err| return park_timing("BLE wait for worker", err);
    if (remaining != 0) {
        rtos.sleep(.from_ticks(1));
        return;
    }
    // No full scheduler tick fits in the remaining budget.
    _ = park.sample_before() catch |err| return park_timing("BLE wait for worker", err);
    return error.Timeout;
}

noinline fn park_timing(step: []const u8, err: park_clock.ParkTimingError) park_clock.ParkTimingError {
    park_clock.record_park_timing(step, err);
    return err;
}

fn restore_btbb(park: Portable.PeerPark) (error{ControllerFailed} || park_clock.ParkTimingError)!void {
    _ = park.sample_before() catch |err| return park_timing("restore_btbb.entry", err);
    if (analog.temporary_zb_clock(true)) |proof| return clock_gate_failure("restore_btbb.CLK_CONF.acquire", proof.expected, proof.actual);
    coex.restore_parked_btbb(park, .leased) catch |err| {
        if (err == error.BtbbProofFailed) @panic("shared radio BLE BTBB restore readback failed");
        @panic("shared radio BLE BTBB restore lock or deadline failed");
    };
    _ = park.sample_before() catch |err| return park_timing("restore_btbb.restore", err);
    if (analog.temporary_zb_clock(false)) |proof| return clock_gate_failure("restore_btbb.CLK_CONF.release", proof.expected, proof.actual);
    _ = park.sample_before() catch |err| return park_timing("restore_btbb.release", err);
}

fn allow_reset(park: Portable.PeerPark, unowned_start: bool) void {
    const cs = cs_enter();
    defer cs.leave();
    reset_park = park;
    reset_unowned_start = unowned_start;
    if (!unowned_start) pair_admission.allow_reset(park.backstop);
}

fn revoke_reset() void {
    const cs = cs_enter();
    defer cs.leave();
    pair_admission.revoke_reset();
    reset_park = null;
    reset_unowned_start = false;
}

inline fn pulse_while_parked(comptime asserted: anytype, comptime released: anytype) void {
    var park = reset_park orelse return fail_reset("pulse_while_parked.lease");
    const cold = reset_unowned_start;
    if (cold) {
        park = park.bound_unowned_reset() catch return fail_reset_timing("pulse_while_parked.bind_clock", error.ClockUnavailable);
        reset_unowned_start = false;
        reset_park = park;
        pair_admission.allow_reset(park.backstop);
    }
    _ = park.sample_before() catch |err| return fail_reset_timing("pulse_while_parked.entry_cutoff", err);
    if (analog.temporary_zb_clock(true) != null)
        return fail_reset("pulse_while_parked.CLK_CONF.acquire");
    _ = park.sample_before() catch |err| return fail_reset_timing("pulse_while_parked.acquire_cutoff", err);
    if (cold) {
        if (park.prepare_cold()) |failure| return fail_mac_reset("pulse_while_parked.cold_idle", failure);
    }
    _ = park.sample_before() catch |err| return fail_reset_timing("pulse_while_parked.cold_cutoff", err);
    Portable.bench_mask_spin(true);
    const now = reset_transaction.authorize(park) catch |err| {
        if (err != error.ParkProofFailed) return fail_reset_timing("pulse_while_parked.permission", @errorCast(err));
        if (park.retirement_fault()) |failure| return fail_mac_reset("pulse_while_parked.retirement", failure);
        return fail_reset("pulse_while_parked.retirement");
    };
    if (!pair_admission.reset_permitted(now)) return fail_reset("pulse_while_parked.permission");
    pulse_verified_reset(asserted, released);
    _ = park.sample_before() catch |err| return fail_reset_timing("pulse_while_parked.pulse_cutoff", err);
    if (analog.temporary_zb_clock(false) != null)
        return fail_reset("pulse_while_parked.CLK_CONF.release");
    _ = park.sample_before() catch |err| return fail_reset_timing("pulse_while_parked.release_cutoff", err);
}

inline fn pulse_verified_reset(comptime asserted: anytype, comptime released: anytype) void {
    const register = &p.MODEM_SYSCON.MODEM_RST_CONF;
    shared.modify(register, asserted);
    asm volatile ("fence iorw, iorw" ::: .{ .memory = true });
    const asserted_ok = register_matches(register, asserted);
    shared.modify(register, released);
    asm volatile ("fence iorw, iorw" ::: .{ .memory = true });
    const released_ok = register_matches(register, released);
    if (!asserted_ok) fail_reset("shared radio BLE modem reset assertion did not read back");
    if (!released_ok) fail_reset("shared radio BLE modem reset release did not read back");
}

const CoexModemHw = chip.CoexModemHw;

fn reset_pair_modem(opts: u8, start: u8) linksection(".ram_text") callconv(.c) void {
    const cs = cs_enter();
    defer cs.leave();
    if (opts != 5) return;
    if (start == 0) {
        if (reset_park) |park| {
            _ = park.sample_before() catch |err| return fail_reset_timing("reset_pair_modem.stop", err);
        }
        if (active != null) stop_pair_timer4();
        return;
    }
    // A reset request outside a lifecycle transaction cannot pulse.
    if (reset_park == null) return;
    if (shared_pulsed) fail_reset("reset_pair_modem.duplicate_btbb_pulse");
    pulse_while_parked(chip.btbb_reset_asserted, chip.btbb_reset_released);
    shared_pulsed = true;
    timer4_requested = true;
}

const Retirement = struct {
    extern fn r_ble_controller_disable() c_int;
    extern fn r_ble_ll_is_controller_busy() c_int;
    extern fn r_ble_lll_sched_get_cur_entry() ?*const anyopaque;
    extern fn r_ble_lll_sched_get_first_item() ?*const anyopaque;
    extern fn r_ble_controller_deinit() c_int;
    extern fn esp_ble_unregister_bb_funcs() void;
    extern fn esp_unregister_npl_funcs() void;
    extern fn esp_unregister_ext_funcs() void;
    extern fn r_esp_ble_msys_deinit() void;
    extern fn conn_stack_disable() void;
    extern fn sync_stack_disable() void;
    extern fn scan_stack_disable() void;
    extern fn extAdv_stack_disable() void;
    extern fn adv_stack_disable() void;
    extern fn base_stack_disable() void;
    extern fn conn_stack_deinitEnv() void;
    extern fn sync_stack_deinitEnv() void;
    extern fn scan_stack_deinitEnv() void;
    extern fn extAdv_stack_deinitEnv() void;
    extern fn adv_stack_deinitEnv() void;
    extern fn base_stack_deinitEnv() void;
};

const HciDrain = struct {
    pub fn hci_quiet(_: HciDrain) bool {
        return hci_drained();
    }

    pub fn in_time(_: HciDrain, backstop: Cutoff) bool {
        const now = park_clock.lifecycle_now() catch fatal.panic("shared radio BLE HCI drain clock unavailable");
        return now.before(backstop);
    }

    pub fn wait(_: HciDrain, backstop: Cutoff) error{Timeout}!void {
        const now = park_clock.lifecycle_now() catch fatal.panic("shared radio BLE HCI drain clock unavailable");
        const remaining = try park_clock.whole_ticks_before(now, backstop, rtos.Duration.tick_hz);
        if (remaining == 0) return error.Timeout;
        rtos.sleep(.from_ticks(1));
    }
};

const measure_disable = @hasDecl(@import("root"), "esp_ieee802154_shared_reset_bench") and
    @import("root").esp_ieee802154_shared_reset_bench;
// Only the serialized restart owner writes this bench buffer. Record stage
// boundaries in the park and print them after retirement or restoration.
pub const RestartTrace = struct {
    const Step = enum {
        disable_controller,
        fence_irqs_and_drain_worker,
        disable_and_deinit_stack,
        deinit_controller_and_unregister,
        restore_stop_baseband,
        join_worker,
        retire_votes_clocks_and_radio,
        stop_finished,
        stop_failed,
        start_entry,
        register_callbacks_and_enable_clocks,
        local_reset,
        register_coex_and_baseband,
        controller_init,
        init_stack_and_hci,
        enable_phy_baseband_and_coex,
        enable_stack,
        enable_controller_and_pulse,
        restore_baseband,
        publish_ble,
        restore_mac_and_rearm,
        finished,
        start_failed,
    };
    const Sample = struct { step: Step, relative_ticks: ?i52 };

    cutoff: u52 = 0,
    budget_ticks: u52 = 0,
    failure: ?park_clock.ParkDiagnostic = null,
    samples: [@typeInfo(Step).@"enum".field_names.len]Sample = undefined,
    len: usize = 0,

    noinline fn mark(self: *RestartTrace, step: Step) void {
        self.mark_at(step, park_clock.public_ticks() catch null);
    }

    fn mark_at(self: *RestartTrace, step: Step, now: ?u52) void {
        self.samples[self.len] = .{
            .step = step,
            .relative_ticks = if (now) |ticks| @bitCast(ticks -% self.cutoff) else null,
        };
        @atomicStore(usize, &self.len, self.len + 1, .release);
    }

    pub fn within_budget(self: *const RestartTrace, completion: Portable.PeerPark.Completion) bool {
        if (self.budget_ticks == 0 or completion.cutoff != self.cutoff) return false;
        const elapsed: u52 = completion.ticks -% (completion.cutoff -% self.budget_ticks);
        return elapsed < self.budget_ticks;
    }

    pub fn records(self: *const RestartTrace) []const Sample {
        return self.samples[0..self.len];
    }
};

var restart_trace: RestartTrace = .{};

pub fn bench_begin_restart_trace() void {
    if (!measure_disable) @compileError("select bench_coex_shared_reset to measure BLE restart");
    restart_trace = .{};
}

pub fn bench_restart_trace() RestartTrace {
    if (!measure_disable) @compileError("select bench_coex_shared_reset to measure BLE restart");
    const published = @atomicLoad(usize, &restart_trace.len, .acquire);
    var snapshot = restart_trace;
    snapshot.len = published;
    if (snapshot.failure == null) {
        snapshot.failure = park_clock.park_failure_snapshot();
    }
    return snapshot;
}

const shutdown = @import("ble/session.zig");
var disable_durations: shutdown.DisableDurations = .{};

pub fn bench_disable_durations() shutdown.DisableDurations {
    if (!measure_disable) @compileError("select bench_coex_shared_reset to measure BLE disable");
    return disable_durations;
}

fn controller_idle() bool {
    const cs = cs_enter();
    defer cs.leave();
    return controller_idle_locked();
}

fn controller_idle_locked() bool {
    // Pinned libble_app.a r_ble_phy_disable +0x22/+0x26: bit 31
    // selects the recovery wait. This observation does not change PHY state.
    const phy_status: *volatile microzig.mmio.Mmio(u32) = @ptrFromInt(0x600a1900);
    return shutdown.idle_for_disable(.{
        .protocol_busy = Retirement.r_ble_ll_is_controller_busy() != 0,
        .current_entry = Retirement.r_ble_lll_sched_get_cur_entry() != null,
        .queued_entry = Retirement.r_ble_lll_sched_get_first_item() != null,
        .phy_busy = phy_status.read() & (1 << 31) != 0,
    });
}

fn hci_drained() bool {
    const cs = cs_enter();
    defer cs.leave();
    return session_gate.admitted == 0 and callback_count == 0;
}

var callback_count: usize = 0;

inline fn account_callback(started: bool) void {
    const cs = cs_enter();
    defer cs.leave();
    if (started) callback_count += 1 else callback_count -= 1;
}

fn drop_event(data: [*]u8, _: ?*anyopaque) linksection(".iram1.esp154") callconv(.c) c_int {
    abi.r_ble_hci_trans_buf_free(data);
    return 0;
}

fn drop_acl(data: *abi.Mbuf, _: ?*anyopaque) linksection(".iram1.esp154") callconv(.c) c_int {
    _ = abi.r_os_mbuf_free_chain(data);
    return 0;
}

pub const Timer4Stop = enum { clean, refused };

fn stop_pair_timer4() linksection(".iram1.esp154") void {
    timer4_requested = false;
    (CoexModemHw{}).timer_disable(4);
    if (!timer4_is_retired()) fail_reset("shared radio BLE timer 4 retirement readback failed");
}

fn timer4_is_retired() linksection(".iram1.esp154") bool {
    if (p.MODEM_LPCON.CLK_CONF.read().CLK_COEX_EN == 0) return false;
    // Allow clock-domain readback to settle, with a fixed bound for the
    // reset callback. The owner also samples its park on return.
    for (0..64) |_| {
        asm volatile ("fence iorw, iorw" ::: .{ .memory = true });
        if (timer4_request_inactive()) return true;
    }
    return false;
}

fn timer4_readback() u32 {
    const sample = sample_timer4();
    return (sample.enable & 1) | ((sample.cancel & 3) << 1) |
        (@as(u32, p.MODEM_LPCON.CLK_CONF.read().CLK_COEX_EN) << 3);
}

fn timer4_request_inactive() linksection(".iram1.esp154") bool {
    const sample = sample_timer4();
    return sample.enable & 1 == 0 and sample.cancel & 3 == 0;
}

fn verify_timer4_arm(park: Portable.PeerPark) void {
    const settings: *volatile microzig.mmio.Mmio(u32) = @ptrFromInt(coex_chip.values.timer(4));
    const latency: *volatile microzig.mmio.Mmio(u32) = @ptrFromInt(coex_chip.values.timer(4) + 4);
    if (settings.read() & 0x3fff_ffff != timer4_settings or latency.read() & 0x00ff_ffff != 0)
        fatal.panic("shared radio BLE timer 4 configuration readback failed");
    for (0..64) |_| {
        _ = park.sample_before() catch |err| fail_reset_timing("shared radio BLE timer 4 arm backstop passed", err);
        asm volatile ("fence iorw, iorw" ::: .{ .memory = true });
        if (sample_timer4().armed()) return;
    }
    fail_reset("shared radio BLE timer 4 arm readback failed");
}

pub fn controller_owner() ?*Controller {
    const cs = cs_enter();
    defer cs.leave();
    return active;
}

pub const timer4_settings: u32 = coex_chip.values.timer4_settings;

pub const Timer4Sample = struct {
    enable: u32,
    cancel: u32,

    pub fn armed(self: Timer4Sample) bool {
        // The archive writes only bit 0 of each command word. On C6,
        // the observed armed readback is CANCEL bit 1, which clears on stop.
        return self.cancel & 3 == 2;
    }
};

pub fn sample_timer4() linksection(".iram1.esp154") Timer4Sample {
    const words: *volatile [4]microzig.mmio.Mmio(u32) = @ptrFromInt(coex_chip.values.timer(4));
    return .{ .enable = words[2].read(), .cancel = words[3].read() };
}

pub fn bench_arm_timer4() struct { clock: u32, gate: u32, settings: u32, latency: u32, first: Timer4Sample } {
    const root = @import("root");
    if (!pair_selected or !(measure_disable or
        (@hasDecl(root, "esp_ieee802154_admission_bench") and root.esp_ieee802154_admission_bench)))
        @compileError("select the BLE coexistence admission or shared reset bench");
    const cs = cs_enter();
    defer cs.leave();
    const hw = CoexModemHw{};
    chip.configure_timer4(hw);
    hw.timer_enable(4);
    asm volatile ("fence iorw, iorw" ::: .{ .memory = true });
    const first = sample_timer4();
    const words: *volatile [4]microzig.mmio.Mmio(u32) = @ptrFromInt(coex_chip.values.timer(4));
    return .{
        .clock = p.MODEM_LPCON.COEX_LP_CLK_CONF.raw,
        .gate = p.MODEM_LPCON.CLK_CONF.raw,
        .settings = words[0].read(),
        .latency = words[1].read(),
        .first = first,
    };
}

pub fn bench_stop_timer4() Timer4Stop {
    const root = @import("root");
    if (!pair_selected or !(measure_disable or
        (@hasDecl(root, "esp_ieee802154_admission_bench") and root.esp_ieee802154_admission_bench)))
        @compileError("select the BLE coexistence admission or shared reset bench");
    const cs = cs_enter();
    defer cs.leave();
    if (reset_park != null or active == null) return .refused;
    stop_pair_timer4();
    return .clean;
}

pub fn bench_reset_request(opts: u8, start: u8) void {
    const root = @import("root");
    if (!pair_selected or !@hasDecl(root, "esp_ieee802154_admission_bench") or !root.esp_ieee802154_admission_bench)
        @compileError("select the BLE coexistence admission bench");
    reset_pair_modem(opts, start);
}

fn config() chip.Chip.Config {
    var cfg = controller_core.common_config(chip.Chip.Config);
    chip.Chip.configure(&cfg, {});
    return cfg;
}

const pair_admission = @import("ieee802154_admission.zig");
const pair_selected = pair_admission.selected;
pub const NplPark = struct {
    pub const lifecycle_now = park_clock.lifecycle_now;
    pub const parked_backstop = park_clock.parked_backstop;
    pub const NplBackstop = park_clock.NplBackstop;
    pub const require_delay_fits = park_clock.require_npl_delay_fits;
};

fn between_polls(_: *npl.State) void {}
