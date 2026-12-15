//! ESP32-C6/H2 MMIO for the portable reducer. Register semantics are from ESP-IDF
//! v6.1.1 ieee802154_common_ll.h and esp_ieee802154_{dev,timer}.c. The C6 TRM
//! covers the interrupt matrix and SYSTIMER, but leaves the MAC to vendor code.
const std = @import("std");
const microzig = @import("microzig");
const core = @import("portable_core.zig");
const timing = @import("portable_timing.zig");
const trace_types = @import("portable_trace.zig");
const TracePoint = trace_types.TracePoint;
const TraceSample = trace_types.TraceSample;
const DispatchOrigin = trace_types.DispatchOrigin;
const variant = @import("portable_variant.zig");
const system = @import("../../system/esp32_c6.zig");
const mac = variant.registers;
const modem = microzig.chip.peripherals.MODEM_SYSCON;
const irq = microzig.cpu.interrupt;
const Opcode = variant.Opcode;

extern fn ieee802154_txon_delay_set() void;
extern fn bt_bb_get_cur_rx_info() u32;

pub const slot: microzig.cpu.Interrupt = .interrupt29;
const rx_ramp_us = 146; // dev.h:IEEE802154_RX_RAMPUP_TIME_US; GAP-ramp.
const aborted_by_crc = 3;
const receive_sfd = 1; // common_ll.h:IEEE802154_RX_STATUS_RECEIVE_SFD.

inline fn rssi_ready(process: @TypeOf(mac.TXRX_STATUS.read()), elapsed_us: u64) bool {
    return process.RX_PROC != 0 and elapsed_us >= rx_ramp_us;
}

const event_register = @import("portable_events.zig");
const Events = event_register.Events;

const RssiProbe = struct {
    arm: u32,
    command_lower_us: u64,
    sample_upper_us: u64,
    process: u32,
    settled: bool,
};

const H2_DMA_Trace = struct {
    previous_mode: u2,
    active_mode: u2,
    apm_paths: u32,
};

const H2_DMA_Fault = struct {
    mode: u2,
    tx_address: u32,
    rx_address: u32,
    exceptions: [4]struct { status: u2, master: u5, mode: u2, address: u32 },
};

pub const FilterProbe = enum(u3) {
    local,
    broadcast_pan,
    wrong_address,
    bad_crc,
    malformed,
    reserved_version,
    no_destination,
    broadcast_address,
};

pub const SfdBracket = struct {
    arm: u32 = 0,
    lower_us: u64,
    upper_us: u64,
    mask_start_us: u64,
    mask_end_us: u64,
};

pub const CompareTrial = struct {
    role: core.Role,
    terminal: enum { tx_done, peer_ack, rx_done, own_ack_done, ed_done },
    delay_us: u32,
};

pub const Bench = struct {
    samples: [768]TraceSample = undefined,
    len: usize = 0,
    lost: usize = 0,
    capture: bool = true,
    diagnose: bool = false,
    measure_quiet: bool = false,
    quiet_guard_start: ?u64 = null,
    quiet_guard_count: usize = 0,
    quiet_guard_worst: u64 = 0,
    h2_dma: ?H2_DMA_Trace = null,
    h2_dma_fault: ?H2_DMA_Fault = null,
    force_stop_timeout: bool = false,
    retain_own_ack_latch: bool = false,
    retain_next_own_ack_clear: bool = false,
    retained_own_ack: bool = false,
    force_reset_unverified: bool = false,
    suppress: core.Bits = .{},
    longest_ack: bool = false,
    ack_timeout_symbols: ?u16 = null,
    filter_probe: FilterProbe = .local,
    inspect_assessment: bool = false,
    inspect_rssi: bool = false,
    sfd_stop_on_rx_abort: bool = false,
    early_rssi: ?RssiProbe = null,
    last_rssi: ?RssiProbe = null,
    ack_write_delay_us: u32 = 0,
    compare_trial: ?CompareTrial = null,
    slot_target: ?u64 = null,
    delay_before_guard_us: u32 = 0,
    delay_before_stop_us: u32 = 0,
    delay_after_final_us: u32 = 0,
    trace_arm: u32 = 0,
    usj_overlap: bool = false,
    origin: DispatchOrigin = .foreground,
    quiet: bool = false,
    trace_close: u32 = 0,
    stop_producer: ?core.Stop = null,

    pub fn trace(self: *const Bench) []const TraceSample {
        return self.samples[0..self.len];
    }
};

pub fn Executor(comptime wake: system.CPU_Interrupt, comptime instrumented: bool) type {
    return struct {
        const Self = @This();

        timer_generation: [2]u32 = @splat(0),
        timer_mask: Events = .{},
        arm_mask: Events = .{},
        soft_due: Events = .{},
        wake_pending: bool = false,
        read_rssi: bool = false,
        routed: bool = false,
        rssi_offset: i8 = 0,
        phy_tracker: if (variant.is_h2) @import("phy_tracker_h2.zig").Tracker else void = if (variant.is_h2) .{} else {},
        enhanced_ack: bool = false,
        rx_started_at: u64 = 0,
        public_clock: core.PublicClock = .{},
        clock_fault: bool = false,
        startup_fault: bool = false,
        bench: if (instrumented) Bench else void = if (instrumented) .{} else {},

        pub fn rf_started(self: *Self, offset: i8, lease: *const variant.NativeRf.Lease) void {
            self.rssi_offset = offset;
            if (variant.is_h2) {
                self.phy_tracker.arm();
                if (instrumented and self.bench.h2_dma == null) {
                    const p = microzig.chip.peripherals;
                    self.bench.h2_dma = .{
                        .previous_mode = lease.previous_dma_mode,
                        .active_mode = p.TEE.M4_MODE_CTRL.read().M4_MODE,
                        .apm_paths = @bitCast(p.HP_APM.FUNC_CTRL.read()),
                    };
                }
            }
        }

        pub fn configure_enabled_mac(_: *Self) void {
            // Reapply the timing and initial PIB before every fresh Enable,
            // including after reset with the PHY lease still held.
            ieee802154_txon_delay_set();
            mac.COEX_PTI.modify(.{ .COEX_PTI = 3, .COEX_ACK_PTI = 3 });
            mac.SEC_CTRL.modify(.{ .SEC_EN = 0 });
        }

        pub fn rf_stopping(self: *Self) void {
            if (variant.is_h2) self.phy_tracker.disarm();
        }

        pub fn clock(self: *Self) linksection(".iram1.esp154") u64 {
            const ticks = @call(.always_inline, microzig.hal.systimer.Unit.read, .{.unit0});
            return self.public_clock.sample(ticks) catch {
                self.clock_fault = true;
                return self.public_clock.now_us;
            };
        }

        pub fn read(self: *Self, state: *core.State, kind: core.Read) linksection(".iram1.esp154") core.Evidence {
            if (instrumented) self.bench.trace_arm = state.arm;
            if (kind == .startup) return .{
                .now = self.clock(),
                .arm = state.arm,
                .failure = if (self.clock_fault) .clock_stalled else if (self.startup_fault) .interrupt_isolation else null,
            };
            // Establish retirement before sampling the latches. A busy sample
            // keeps the producer pinned even if it finishes during this read.
            // Read abort reasons after their latches, including in the guard.
            const time_guard = instrumented and kind == .guard and self.bench.quiet and self.bench.measure_quiet;
            if (time_guard) {
                self.bench.quiet_guard_start = self.clock();
            } else if (instrumented and kind == .guard) {
                self.bench_delay(self.bench.delay_before_guard_us);
                self.trace(.guard_begin, self.clock(), 0, 0);
            }
            const guard_rx = if (kind == .guard) mac.RX_STATUS.read().RX_STATE else null;
            const process = mac.TXRX_STATUS.read();
            const quiescent = stopped(process);
            const snapshot = event_register.sample_latches(mac, self, fence);
            const latched = snapshot.raw;
            const rx = snapshot.rx;
            const tx = snapshot.tx;
            const now = snapshot.now;
            const events = self.visible_events(latched);
            const ed = mac.ED_SCAN_CFG.read();
            const rx_owned = (guard_rx orelse rx.RX_STATE) > receive_sfd or
                ((state.phase == .R or state.phase == .B) and process.TX_PROC != 0);
            var bits = events.decode();
            bits.wake = self.wake_pending;
            bits.deadline = bits.deadline or self.soft_due.deadline;
            bits.watchdog = bits.watchdog or self.soft_due.watchdog;
            if (instrumented) {
                if (kind == .ack and !quiescent and self.bench.retain_own_ack_latch and bits.our_ack)
                    self.bench.retain_next_own_ack_clear = true;
                const raw: Events = @bitCast(latched);
                const terminal = state.timers[@backingInt(core.Timer.terminal)];
                const elapsed = terminal.role != null and @as(i64, @bitCast(now -% terminal.target)) >= 0;
                if (!time_guard and (latched != 0 or kind == .guard or kind == .final or kind == .ack or (self.bench.diagnose and elapsed))) {
                    const point: TracePoint = switch (kind) {
                        .guard => .guard,
                        .final => .final,
                        .ack => .ack_drain,
                        else => .service,
                    };
                    const before = self.bench.len;
                    self.trace_raw(point, now, tx.TX_STATE, process.TX_PROC, latched, if (raw.rx_abort) rx.RX_ABORT_STATUS else 0, if (raw.tx_abort) tx.TX_ABORT_STATUS else 0);
                    if (self.bench.diagnose and self.bench.len != before) {
                        const dma: *const volatile [12]u8 = @ptrCast(&state.rx_dma);
                        self.bench.samples[before].snapshot = .{
                            .phase = state.phase,
                            .role = terminal.role,
                            .target = terminal.target,
                            .guard_rx = guard_rx,
                            .rx_status = @bitCast(rx),
                            .process = @bitCast(process),
                            .rx_dma_prefix = if (bits.rx_end and state.data != null) dma.* else null,
                        };
                    }
                }
                if (bits.rx_sfd) self.trace(.rx_sfd, now, tx.TX_STATE, process.TX_PROC);
                if (bits.rx_end) self.trace(.rx_done, now, tx.TX_STATE, process.TX_PROC);
                if (bits.tx_sfd) self.trace(.tx_sfd, now, tx.TX_STATE, process.TX_PROC);
                if (bits.tx_end) self.trace(.tx_done, now, tx.TX_STATE, process.TX_PROC);
                if (bits.tx_abort) self.trace(.tx_abort, now, tx.TX_STATE, process.TX_PROC);
                if (bits.our_ack) self.trace(.own_ack_done, now, tx.TX_STATE, process.TX_PROC);
                if (bits.peer_ack) self.trace(.peer_ack, now, tx.TX_STATE, process.TX_PROC);
                if (bits.ed_end) self.trace(.ed_done, now, tx.TX_STATE, process.TX_PROC);
                if (raw.watchdog) {
                    self.trace(.raw_watchdog, now, tx.TX_STATE, process.TX_PROC);
                } else if (elapsed) {
                    self.trace(.elapsed_watchdog, now, tx.TX_STATE, process.TX_PROC);
                }
                if (time_guard and (rx_owned or bits.rx_sfd or bits.rx_end or bits.rx_abort or bits.our_ack))
                    self.bench.quiet_guard_start = null;
            }
            const settled = self.read_rssi and (state.phase == .R or state.phase == .B) and
                rssi_ready(process, now -% self.rx_started_at);
            if (instrumented and self.bench.inspect_rssi and self.read_rssi) {
                self.bench.last_rssi = .{
                    .arm = state.arm,
                    .command_lower_us = self.rx_started_at,
                    .sample_upper_us = now,
                    .process = @bitCast(process),
                    .settled = settled,
                };
            }
            return .{
                .now = now,
                .arm = state.arm,
                .bits = bits,
                .rx_reason = if (bits.rx_abort) rx.RX_ABORT_STATUS else 0,
                .tx_reason = if (bits.tx_abort) tx.TX_ABORT_STATUS else 0,
                .rx_owned = rx_owned,
                .rx_receiving = rx.RX_STATE > receive_sfd,
                // A TX or chained CCA still in progress can enter peer RX
                // before EVENT_STATUS reports TX_DONE in this snapshot.
                .peer_active = !quiescent,
                .software_peer_timeout = variant.is_h2,
                .settled = settled,
                .rssi = if (settled) @bitCast(@as(u8, @truncate(bt_bb_get_cur_rx_info()))) else 0,
                .crc_good = !(bits.rx_abort and rx.RX_ABORT_STATUS == aborted_by_crc) and
                    !(bits.tx_abort and tx.TX_ABORT_STATUS == aborted_by_crc),
                .ack_pending = if (bits.our_ack and !self.enhanced_ack)
                    mac.ACK_FRAME_PENDING_EN.read().ACK_FRAME_PENDING_EN != 0
                else
                    null,
                // GAP-close must identify a hardware state distinguishing on-air
                // TX from ramp and CCA. The event latches are the current proof.
                .tx_on_air = false,
                .quiescent = quiescent,
                .rx_dma_finished = bits.rx_end,
                .peer_dma_finished = bits.peer_ack,
                .timer0 = self.timer_generation[0],
                .timer1 = self.timer_generation[1],
                .failure = if (self.clock_fault) .clock_stalled else null,
                .peak = @as(i8, @bitCast(ed.ED_RSS)) +| self.rssi_offset,
                .clear = ed.CCA_BUSY == 0,
            };
        }

        pub fn wait_stop(self: *Self, _: *core.State, deadline: u64) linksection(".iram1.esp154") bool {
            while (true) {
                const process = mac.TXRX_STATUS.read();
                if (stopped(process) and !(instrumented and self.bench.force_stop_timeout)) {
                    if (instrumented) {
                        const now = self.clock();
                        if (self.bench.quiet_guard_start) |start| {
                            self.bench.quiet_guard_count += 1;
                            self.bench.quiet_guard_worst = @max(self.bench.quiet_guard_worst, now -% start);
                            self.bench.quiet_guard_start = null;
                        }
                        self.trace(.retired, now, mac.TX_STATUS.read().TX_STATE, process.TX_PROC);
                    }
                    return true;
                }
                if (self.reached(deadline)) return false;
            }
        }

        pub fn wait_ack(self: *Self, state: *core.State, deadline: u64) linksection(".iram1.esp154") core.Evidence {
            // The lifecycle caller holds the same mask as normal service. The
            // live sequencer continues and we service its terminal in that mask.
            while (true) {
                const events = self.visible_events(mac.EVENT_STATUS.read().EVENT_STATUS);
                if (events.own_ack or events.rx_abort or events.watchdog or self.reached(deadline))
                    return self.read(state, .ack);
            }
        }

        pub fn apply(self: *Self, state: *core.State, actions: []const core.Action) linksection(".iram1.esp154") void {
            if (instrumented) self.bench.trace_arm = state.arm;
            var pending_compare: ?CompareTrial = null;
            for (actions) |*action| switch (action.*) {
                .acquire => self.acquire(),
                .isolate => self.isolate(),
                .reset => self.reset(state),
                .clear => |bits| self.clear(bits),
                .clear_stale => {
                    if (instrumented) {
                        self.bench_delay(self.bench.delay_after_final_us);
                        self.sample_raw_at(.stale_clear);
                    }
                    // Timer latches may still belong to a response or backoff.
                    acknowledge(@bitCast(@as(u13, 0x1cff)));
                    if (instrumented) {
                        self.sample_raw_at(.stale_cleared);
                        if (self.bench.retained_own_ack) {
                            self.bench.retained_own_ack = false;
                            self.update_event_enable();
                        }
                    }
                },
                .event_mask => |bits| {
                    self.arm_mask = Events.encode(bits);
                    self.update_event_enable();
                },
                .install_rx_dma => mac.RXDMA_ADDR.write(.{ .RXDMA_ADDR = @intFromPtr(&state.rx_dma) }),
                .install_peer_dma => |index| mac.RXDMA_ADDR.write(.{
                    .RXDMA_ADDR = @intFromPtr(state.queue.bytes(index)),
                }),
                .install_tx_dma => mac.TXDMA_ADDR.write(.{ .TXDMA_ADDR = @intFromPtr(&state.tx_dma) }),
                .install_own_ack_dma => {
                    if (instrumented and self.bench.longest_ack) pad_ack(&state.outgoing_ack);
                    mac.TXDMA_ADDR.write(.{ .TXDMA_ADDR = @intFromPtr(&state.outgoing_ack) });
                },
                .fence => fence(),
                .configure_rx => |config| configure_rx(config),
                .rx_start => {
                    self.enhanced_ack = false;
                    self.rx_started_at = self.clock();
                    command(.rx_start);
                    if (instrumented and self.bench.inspect_rssi and self.bench.early_rssi == null) {
                        const process = mac.TXRX_STATUS.read();
                        const now = self.clock();
                        self.bench.early_rssi = .{
                            .arm = state.arm,
                            .command_lower_us = self.rx_started_at,
                            .sample_upper_us = now,
                            .process = @bitCast(process),
                            .settled = rssi_ready(process, now -% self.rx_started_at),
                        };
                    }
                    self.trace_now(.rx_start);
                },
                .stop => {
                    if (instrumented and self.bench.quiet_guard_start == null) {
                        self.bench_delay(self.bench.delay_before_stop_us);
                        // Keep the clocks and trace writes outside the event-read-to-command interval.
                        const before = self.clock();
                        const raw = mac.EVENT_STATUS.read().EVENT_STATUS;
                        command(.stop);
                        const after = self.clock();
                        self.trace_raw(.stop, before, 0, 0, raw, 0, 0);
                        self.trace(.stop_command, after, mac.TX_STATUS.read().TX_STATE, mac.TXRX_STATUS.read().TX_PROC);
                    } else command(.stop);
                },
                .pending_bit => |pending| {
                    if (instrumented) self.bench_delay(self.bench.ack_write_delay_us);
                    mac.ACK_FRAME_PENDING_EN.modify(.{ .ACK_FRAME_PENDING_EN = @intFromBool(pending) });
                    if (instrumented) self.trace_ack_write(state, .legacy_pending);
                },
                .notify_enhanced_ack => {
                    if (instrumented) self.bench_delay(self.bench.ack_write_delay_us);
                    self.enhanced_ack = true;
                    mac.ENHANCE_ACK_CFG.write(.{ .TX_ENH_ACK_GENERATE_DONE_NOTIFY = 1 });
                    if (instrumented) self.trace_ack_write(state, .enhanced_notify);
                },
                .tx_start => |config| {
                    channel(config.channel);
                    auto_ack(false, config.ack_wait_us != 0);
                    mac.TX_POWER.modify(.{ .TX_POWER = variant.power_index(config.power) });
                    assessment(config.threshold, config.cca_mode);
                    if (instrumented) mac.ED_SCAN_CFG.modify(.{ .ED_SAMPLE_MODE = 0 });
                    mac.ED_SCAN_DURATION.modify(.{ .ED_SCAN_DURATION = @as(u24, @intCast(timing.symbols(timing.cca_us))) });
                    const ack_timeout: u16 = @intCast(timing.symbols(config.ack_wait_us));
                    mac.ACK_TIMEOUT.modify(.{ .ACK_TIMEOUT = if (instrumented)
                        self.bench.ack_timeout_symbols orelse ack_timeout
                    else
                        ack_timeout });
                    if (instrumented) {
                        if (state.tx_dma[0] >= 11) self.apply_filter_probe(&state.tx_dma);
                        self.trace_now(if (config.chained) .cca_before_launch else .tx_before_launch);
                    }
                    const inactive = if (instrumented and config.chained and self.bench.inspect_assessment)
                        self.assessment_inactive()
                    else
                        null;
                    command(if (config.chained) .cca_tx_start else .tx_start);
                    if (inactive) |lower| {
                        self.inspect_assessment(timing.cca_us, lower, true);
                    } else {
                        self.trace_now(if (config.chained) .cca_launch else .tx_launch);
                    }
                },
                .ed_start => |config| {
                    channel(config.channel);
                    auto_ack(false, false);
                    assessment(config.threshold, .energy);
                    if (instrumented) mac.ED_SCAN_CFG.modify(.{ .ED_SAMPLE_MODE = 0 });
                    mac.ED_SCAN_DURATION.modify(.{ .ED_SCAN_DURATION = @as(u24, @intCast(timing.symbols(config.duration))) });
                    const inactive = if (instrumented and self.bench.inspect_assessment)
                        self.assessment_inactive()
                    else
                        null;
                    command(.ed_start);
                    if (inactive) |lower| {
                        self.inspect_assessment(config.duration, lower, false);
                    } else {
                        self.trace_now(.ed_start);
                    }
                },
                .timer_stop => |timer| self.stop_timer(timer),
                .timer_arm => |timer| {
                    var target = state.now +% timer.delay;
                    if (instrumented and timer.timer == .continuation and
                        state.timers[@backingInt(core.Timer.continuation)].role == .slot)
                    {
                        self.bench.slot_target = target;
                    }
                    if (instrumented and timer.timer == .terminal) {
                        if (self.bench.compare_trial) |trial| {
                            if (state.timers[@backingInt(core.Timer.terminal)].role == trial.role) {
                                self.bench.compare_trial = null;
                                pending_compare = trial;
                                target = self.clock() +% trial.delay_us;
                            }
                        }
                    }
                    self.arm_timer(timer.timer, timer.generation, target);
                },
                .pend_wake => {
                    self.wake_pending = true;
                    self.update_wake();
                },
                .deliver_wake => if (state.notify) |notify| notify.call(notify.context),
                .reserve_rx, .reserve_operation, .rx_starved, .release_rx, .publish_result, .publish_settings => {},
            };
            if (instrumented) if (pending_compare) |trial| self.inspect_compare(trial);
        }

        fn acquire(self: *Self) linksection(".iram1.esp154") void {
            self.arm_mask = .{};
            self.timer_mask = .{};
            self.soft_due = .{};
            self.wake_pending = false;
            if (instrumented) {
                self.bench.retain_next_own_ack_clear = false;
                self.bench.retained_own_ack = false;
            }
            mac.EVENT_EN.write(.{ .EVENT_EN = 0 });
            acknowledge(@bitCast(@as(u13, 0x1fff)));
            wake.set_pending(false);
            irq.set_type(slot, .level);
            irq.set_priority(slot, .highest);
            @call(.always_inline, irq.map, .{ .zb_mac, slot });
            @call(.always_inline, irq.map, .{ wake.source(), slot });
            @call(.always_inline, irq.enable, .{slot});
            self.routed = true;
            self.startup_fault = !stopped(mac.TXRX_STATUS.read()) or
                irq.get_mapped_interrupt(.zb_mac) != slot or
                irq.get_mapped_interrupt(wake.source()) != slot or !irq.is_enabled(slot);
        }

        // A D-phase handle may have released RF and gated the MAC bus.
        // Open only the ZB gates for readback or reset, then restore them.
        const MacClocks = struct {
            apb: u1,
            mac: u1,

            inline fn open() MacClocks {
                const saved = modem.CLK_CONF.read();
                if (saved.CLK_ZB_APB_EN == 0 or saved.CLK_ZB_MAC_EN == 0) {
                    modem.CLK_CONF.modify(.{ .CLK_ZB_APB_EN = 1, .CLK_ZB_MAC_EN = 1 });
                    fence();
                }
                return .{ .apb = saved.CLK_ZB_APB_EN, .mac = saved.CLK_ZB_MAC_EN };
            }

            inline fn restore(self: MacClocks) void {
                if (self.apb == 0 or self.mac == 0)
                    modem.CLK_CONF.modify(.{ .CLK_ZB_APB_EN = self.apb, .CLK_ZB_MAC_EN = self.mac });
            }

            inline fn available() bool {
                const current = modem.CLK_CONF.read();
                return current.CLK_ZB_APB_EN != 0 and current.CLK_ZB_MAC_EN != 0;
            }
        };

        fn isolate(self: *Self) linksection(".iram1.esp154") void {
            const gates = MacClocks.open();
            defer gates.restore();
            if (MacClocks.available()) mac.EVENT_EN.write(.{ .EVENT_EN = 0 });
            irq.disable(slot);
            @call(.always_inline, irq.map, .{ .zb_mac, null });
            @call(.always_inline, irq.map, .{ wake.source(), null });
            wake.set_pending(false);
            self.wake_pending = false;
            self.soft_due = .{};
        }

        pub fn isolation_verified(self: *Self) linksection(".iram1.esp154") bool {
            const gates = MacClocks.open();
            defer gates.restore();
            fence();
            const route_live = !MacClocks.available() or mac.EVENT_EN.read().EVENT_EN != 0 or irq.is_enabled(slot) or
                irq.get_mapped_interrupt(.zb_mac) != null or irq.get_mapped_interrupt(wake.source()) != null;
            const pending = irq.Status.init();
            self.routed = route_live or irq.is_pending(slot) or pending.is_set(.zb_mac) or pending.is_set(wake.source());
            return !self.routed;
        }

        fn reset(self: *Self, state: *core.State) linksection(".iram1.esp154") void {
            const gates = MacClocks.open();
            defer gates.restore();
            if (!MacClocks.available()) return state.reset_result(false);
            if (instrumented and variant.is_h2 and self.bench.diagnose) self.sample_h2_dma_fault();
            self.trace_now(.reset);
            // IDF modem_clock_module_mac_reset. A failed assertion, process
            // check or isolation readback quarantines DMA.
            modem.MODEM_RST_CONF.modify(.{ .RST_ZBMAC = 1 });
            fence();
            const asserted = modem.MODEM_RST_CONF.read().RST_ZBMAC != 0;
            modem.MODEM_RST_CONF.modify(.{ .RST_ZBMAC = 0 });
            fence();
            self.isolate();
            const isolated = self.isolation_verified();
            const released = modem.MODEM_RST_CONF.read().RST_ZBMAC == 0;
            const idle = stopped(mac.TXRX_STATUS.read());
            const verified = asserted and released and idle and isolated and !(instrumented and self.bench.force_reset_unverified);
            if (instrumented) self.trace_now(if (verified) .reset_verified else .reset_unverified);
            state.reset_result(verified);
        }

        fn sample_h2_dma_fault(self: *Self) linksection(".iram1.esp154") void {
            const p = microzig.chip.peripherals;
            var fault: H2_DMA_Fault = .{
                .mode = p.TEE.M4_MODE_CTRL.read().M4_MODE,
                .tx_address = mac.TXDMA_ADDR.read().TXDMA_ADDR,
                .rx_address = mac.RXDMA_ADDR.read().RXDMA_ADDR,
                .exceptions = undefined,
            };
            inline for (&fault.exceptions, 0..) |*entry, i| {
                const prefix = std.fmt.comptimePrint("M{d}", .{i});
                const status = @field(p.HP_APM, prefix ++ "_STATUS").read();
                const info = @field(p.HP_APM, prefix ++ "_EXCEPTION_INFO0").read();
                const addr = @field(p.HP_APM, prefix ++ "_EXCEPTION_INFO1").read();
                entry.* = .{
                    .status = @field(status, prefix ++ "_EXCEPTION_STATUS"),
                    .master = @field(info, prefix ++ "_EXCEPTION_ID"),
                    .mode = @field(info, prefix ++ "_EXCEPTION_MODE"),
                    .address = @field(addr, prefix ++ "_EXCEPTION_ADDR"),
                };
            }
            self.bench.h2_dma_fault = fault;
        }

        pub inline fn note_close(self: *Self, arm: u32, producer: core.Stop, quiet: bool) void {
            if (instrumented) {
                self.bench.trace_arm = arm;
                self.bench.trace_close +%= 1;
                self.bench.stop_producer = producer;
                self.bench.quiet = quiet;
                self.bench.quiet_guard_start = null;
            }
        }

        pub inline fn set_dispatch_origin(self: *Self, origin: DispatchOrigin) void {
            if (instrumented) self.bench.origin = origin;
        }

        inline fn visible_events(self: *Self, latched: u13) Events {
            var raw = latched;
            if (instrumented) {
                const suppressed = raw & @as(u13, @bitCast(Events.encode(self.bench.suppress)));
                acknowledge(@bitCast(suppressed));
                raw &= ~suppressed;
                raw = event_register.mask_retained_ack(raw, self.bench.retained_own_ack);
            }
            return @bitCast(raw);
        }

        inline fn bench_delay(self: *Self, us: u32) void {
            if (us == 0) return;
            const end = self.clock() +% us;
            while (!self.reached(end)) {}
        }

        fn sample_raw_at(self: *Self, point: TracePoint) linksection(".iram1.esp154") void {
            const raw = mac.EVENT_STATUS.read().EVENT_STATUS;
            fence();
            const now = self.clock();
            const flags: Events = @bitCast(raw);
            const tx = mac.TX_STATUS.read();
            const rx_reason = if (flags.rx_abort) mac.RX_STATUS.read().RX_ABORT_STATUS else 0;
            self.trace_raw(point, now, tx.TX_STATE, mac.TXRX_STATUS.read().TX_PROC, raw, rx_reason, if (flags.tx_abort) tx.TX_ABORT_STATUS else 0);
        }

        inline fn assessment_inactive(self: *Self) ?u64 {
            const before = self.clock();
            return if (mac.TXRX_STATUS.read().ED_PROC == 0) before else null;
        }

        fn inspect_assessment(self: *Self, duration_us: u16, inactive: u64, chained: bool) linksection(".iram1.esp154") void {
            // ESP-IDF v6.1.1 C6/H2 ieee802154_reg.h exposes ED_PROC and
            // ED_TRIGGER_TX_PROC separately. The latter tracks the chain;
            // its edges are diagnostic and do not define the CCA window.
            const until = inactive +% timing.rounded_symbols_us(duration_us) +% (if (chained) @as(u64, 256 + 320) else 320);
            var assessing = false;
            var triggered = false;
            // Record launch after observation so trace work cannot widen the
            // bracket between the pre-command sample and the first active read.
            var process = mac.TXRX_STATUS.read();
            var upper = self.clock();
            const launch_upper = upper;
            const ed_symbols: u13 = @truncate(mac.ED_SCAN_DURATION.read().ED_SCAN_DURATION);
            defer self.trace_raw(if (chained) .cca_launch else .ed_start, launch_upper, 0, 0, ed_symbols, 0, 0);
            if (self.bench.slot_target) |target| {
                self.trace(.slot_due, target, mac.TX_STATUS.read().TX_STATE, process.TX_PROC);
                self.bench.slot_target = null;
            }
            var lower = inactive;
            var before = inactive;
            var transition_lower = inactive;
            while (!self.clock_fault and @as(i64, @bitCast(upper -% until)) < 0) {
                const active = process.ED_PROC != 0;
                if (active != assessing) {
                    const tx = mac.TX_STATUS.read().TX_STATE;
                    self.trace(if (active) .cca_assess_start_lower else .cca_assess_end_lower, lower, tx, process.TX_PROC);
                    self.trace(if (active) .cca_assess_start else .cca_assess_end, upper, tx, process.TX_PROC);
                    if (!active and !chained) return;
                    assessing = active;
                }
                lower = before;
                if (chained) {
                    const chain_active = process.ED_TRIGGER_TX_PROC != 0;
                    if (chain_active != triggered) {
                        self.trace(if (chain_active) .cca_trigger_start else .cca_trigger_end, upper, mac.TX_STATUS.read().TX_STATE, process.TX_PROC);
                        triggered = chain_active;
                    }
                    const before_events = self.clock();
                    const events: Events = @bitCast(mac.EVENT_STATUS.read().EVENT_STATUS);
                    if (events.tx_sfd or events.tx_abort) {
                        const after_events = self.clock();
                        const tx = mac.TX_STATUS.read();
                        self.trace(.cca_transition_lower, transition_lower, tx.TX_STATE, process.TX_PROC);
                        self.trace_raw(.cca_transition_upper, after_events, tx.TX_STATE, process.TX_PROC, @bitCast(events), 0, if (events.tx_abort) tx.TX_ABORT_STATUS else 0);
                        return;
                    }
                    transition_lower = before_events;
                }
                // For standalone scans this is the only clock read per poll.
                // The preceding post-read time also bounds the next read below.
                before = upper;
                process = mac.TXRX_STATUS.read();
                upper = self.clock();
            }
        }

        fn inspect_compare(self: *Self, trial: CompareTrial) linksection(".iram1.esp154") void {
            const deadline = self.clock() +% 2_500;
            var saw_timer = false;
            var saw_terminal = false;
            while (!self.reached(deadline)) {
                const raw = mac.EVENT_STATUS.read().EVENT_STATUS;
                const flags: Events = @bitCast(raw);
                const terminal = switch (trial.terminal) {
                    .tx_done => flags.tx_end,
                    .peer_ack => flags.peer_ack,
                    .rx_done => flags.rx_end,
                    .own_ack_done => flags.own_ack,
                    .ed_done => flags.ed_end,
                };
                const show_timer = flags.watchdog and !saw_timer;
                const show_terminal = terminal and !saw_terminal;
                if (show_timer or show_terminal) {
                    fence();
                    const now = self.clock();
                    const tx = mac.TX_STATUS.read().TX_STATE;
                    const proc = mac.TXRX_STATUS.read().TX_PROC;
                    if (show_timer) self.trace_raw(.compare_first, now, tx, proc, raw, 0, 0);
                    if (show_terminal) self.trace_raw(.terminal_first, now, tx, proc, raw, 0, 0);
                }
                saw_timer = saw_timer or flags.watchdog;
                saw_terminal = saw_terminal or terminal;
                if (saw_timer and saw_terminal) return;
            }
        }

        /// Bench only. Bracket the first SFD latch without consuming it.
        /// Caller holds the same mask as ordinary dispatch, then unmasks.
        pub fn bracket_sfd(self: *Self, receive: bool, hold_us: u32, timeout_us: u32) ?SfdBracket {
            if (!instrumented) @compileError("SFD bracketing requires instrumentation");
            const mask_start = self.clock();
            var lower = mask_start;
            while (true) {
                const before = self.clock();
                const events: Events = @bitCast(mac.EVENT_STATUS.read().EVENT_STATUS);
                fence();
                const upper = self.clock();
                if (self.clock_fault or upper -% mask_start > timeout_us) return null;
                if (receive and self.bench.sfd_stop_on_rx_abort and events.rx_abort) return null;
                if (if (receive) events.rx_sfd else events.tx_sfd) {
                    const end = upper +% hold_us;
                    while (!self.reached(end)) {}
                    return .{
                        .arm = self.bench.trace_arm,
                        .lower_us = lower,
                        .upper_us = upper,
                        .mask_start_us = mask_start,
                        .mask_end_us = self.clock(),
                    };
                }
                lower = before;
            }
        }

        fn reached(self: *Self, target: u64) linksection(".iram1.esp154") bool {
            const now = self.clock();
            return self.clock_fault or @as(i64, @bitCast(now -% target)) >= 0;
        }

        fn clear(self: *Self, bits: core.Bits) linksection(".iram1.esp154") void {
            if (instrumented and (bits.tx_end or bits.tx_abort))
                if (variant.has_crc_injection) mac.TEST_CONTROL.modify(.{ .WRONG_CRC = 0 });
            var events = Events.encode(bits);
            // Bench fault injection retains an actual latched ACK_DONE across
            // final readback. Only stale retirement may clear it a second time.
            if (instrumented and self.bench.retain_next_own_ack_clear and events.own_ack) {
                self.bench.retain_next_own_ack_clear = false;
                self.bench.retained_own_ack = true;
                self.update_event_enable();
                events.own_ack = false;
            }
            acknowledge(events);
            if (bits.wake) self.wake_pending = false;
            if (bits.deadline) self.soft_due.deadline = false;
            if (bits.watchdog) self.soft_due.watchdog = false;
            if (bits.wake or bits.deadline or bits.watchdog) self.update_wake();
        }

        inline fn update_wake(self: *Self) void {
            wake.set_pending(self.routed and (self.wake_pending or self.soft_due.deadline or self.soft_due.watchdog));
        }

        inline fn update_event_enable(self: *Self) void {
            var raw = @as(u13, @bitCast(self.arm_mask)) | @as(u13, @bitCast(self.timer_mask));
            if (instrumented) {
                raw &= ~@as(u13, @bitCast(Events.encode(self.bench.suppress)));
                raw = event_register.mask_retained_ack(raw, self.bench.retained_own_ack);
            }
            mac.EVENT_EN.write(.{ .EVENT_EN = raw });
            mac.RX_ABORT_INTR_CTRL.write(.{ .RX_ABORT_INTR_CTRL = if (self.arm_mask.rx_abort) 0x7fff_ffff else 0 });
            mac.TX_ABORT_INTERRUPT_CONTROL.write(.{ .TX_ABORT_INTERRUPT_CONTROL = if (self.arm_mask.tx_abort) 0x7fff_ffff else 0 });
        }

        fn stop_timer(self: *Self, timer: core.Timer) linksection(".iram1.esp154") void {
            const first = timer == .continuation;
            command(if (first) .timer0_stop else .timer1_stop);
            if (first) {
                self.timer_mask.deadline = false;
                self.soft_due.deadline = false;
            } else {
                self.timer_mask.watchdog = false;
                self.soft_due.watchdog = false;
            }
            self.update_event_enable();
            acknowledge(if (first) .{ .deadline = true } else .{ .watchdog = true });
            self.update_wake();
        }

        fn arm_timer(self: *Self, timer: core.Timer, generation: u32, target: u64) linksection(".iram1.esp154") void {
            const first = timer == .continuation;
            self.timer_generation[@backingInt(timer)] = generation;
            const delta = timing.compare_us(self.clock(), target) orelse {
                if (first) self.soft_due.deadline = true else self.soft_due.watchdog = true;
                self.update_wake();
                return;
            };
            if (first) {
                mac.TIME0_THRESHOLD.write(.{ .TIMER0_THRESHOLD = @intCast(delta) });
                self.timer_mask.deadline = true;
            } else {
                mac.TIME1_THRESHOLD.write(.{ .TIMER1_THRESHOLD = @intCast(delta) });
                self.timer_mask.watchdog = true;
            }
            self.update_event_enable();
            command(if (first) .timer0_start else .timer1_start);
        }

        // Bench peer only. Start from a valid staged short-address probe and
        // modify its wire representation after local TX admission. The air
        // observer verifies the SVD TEST_CONTROL.WRONG_CRC injection.
        inline fn apply_filter_probe(self: *Self, dma: *[128]u8) void {
            const probe = self.bench.filter_probe;
            if (variant.has_crc_injection) mac.TEST_CONTROL.modify(.{ .WRONG_CRC = @intFromBool(probe == .bad_crc) });
            switch (probe) {
                .local, .bad_crc => {},
                .broadcast_pan => dma[4..6].* = .{ 0xff, 0xff },
                .wrong_address => dma[6..8].* = .{ 0x99, 0 },
                .malformed => dma[2] = 0xcc, // Both addresses extended, too short for either pair.
                .reserved_version => dma[2] = 0xb8,
                .no_destination => {
                    dma[1] = 0x21;
                    dma[2] = 0x80;
                    dma[6..8].* = dma[8..10].*; // Source PAN and source short.
                },
                .broadcast_address => dma[6..8].* = .{ 0xff, 0xff },
            }
            self.bench.filter_probe = .local;
        }

        pub inline fn note_software_busy_slot(self: *Self) void {
            if (instrumented) {
                if (self.bench.inspect_assessment) self.trace_now(.software_busy_slot);
                self.bench.slot_target = null;
            }
        }

        inline fn trace_now(self: *Self, point: TracePoint) void {
            if (instrumented)
                self.trace(point, self.clock(), mac.TX_STATUS.read().TX_STATE, mac.TXRX_STATUS.read().TX_PROC);
        }

        fn trace_ack_write(self: *Self, state: *const core.State, point: TracePoint) linksection(".iram1.esp154") void {
            const now = self.clock();
            // Record the sequence from the saved request, which survives DMA reuse.
            const dsn: u13 = if (state.data) |data| blk: {
                const frame = data.saved orelse break :blk 0;
                break :blk if (frame.bytes.len >= 3 and frame.bytes[1] & 1 == 0) @as(u13, frame.bytes[2]) + 1 else 0;
            } else 0;
            self.trace_raw(point, now, mac.TX_STATUS.read().TX_STATE, mac.TXRX_STATUS.read().TX_PROC, dsn, 0, 0);
        }

        fn trace(self: *Self, point: TracePoint, now: u64, tx_state: u4, tx_proc: u1) linksection(".iram1.esp154") void {
            self.trace_raw(point, now, tx_state, tx_proc, 0, 0, 0);
        }

        fn trace_raw(self: *Self, point: TracePoint, now: u64, tx_state: u4, tx_proc: u1, raw: u13, rx_reason: u5, tx_reason: u5) linksection(".iram1.esp154") void {
            if (!instrumented or !self.bench.capture) return;
            if (self.bench.len == self.bench.samples.len) {
                self.bench.lost +|= 1;
                return;
            }
            self.bench.samples[self.bench.len] = .{
                .point = point,
                .origin = self.bench.origin,
                .quiet = self.bench.quiet,
                .usj_overlap = if (@hasDecl(@import("root"), "esp_ieee802154_usj_overlap")) self.bench.usj_overlap else false,
                .us = now,
                .tx_state = tx_state,
                .tx_proc = tx_proc,
                .arm = self.bench.trace_arm,
                .close = self.bench.trace_close,
                .raw = raw,
                .rx_reason = rx_reason,
                .tx_reason = tx_reason,
            };
            self.bench.len += 1;
        }
    };
}

inline fn stopped(status: @TypeOf(mac.TXRX_STATUS.read())) bool {
    return status.TX_PROC == 0 and status.RX_PROC == 0 and status.ED_PROC == 0 and status.ED_TRIGGER_TX_PROC == 0;
}

inline fn fence() void {
    asm volatile ("fence iorw, iorw" ::: .{ .memory = true });
}

inline fn command(opcode: Opcode) void {
    fence();
    mac.COMMAND.write(.{ .OPCODE = opcode });
}

inline fn acknowledge(events: Events) void {
    const raw: u13 = @bitCast(events);
    if (raw != 0) mac.EVENT_STATUS.write(.{ .EVENT_STATUS = raw });
}

inline fn channel(ch: u8) void {
    mac.CHANNEL.modify(.{ .HOP = @as(u7, @intCast((ch - 11) * 5 + 3)) });
}

inline fn auto_ack(tx: bool, rx: bool) void {
    mac.CTRL_CFG.modify(.{
        .HW_AUTO_ACK_TX_EN = @intFromBool(tx),
        .HW_ENHANCE_ACK_TX_EN = @intFromBool(tx),
        .HW_AUTO_ACK_RX_EN = @intFromBool(rx),
    });
}

inline fn assessment(threshold: i8, mode: core.CcaMode) void {
    mac.ED_SCAN_CFG.modify(.{
        .CCA_ED_THRESHOLD = @as(u8, @bitCast(threshold)),
        .CCA_MODE = switch (mode) {
            .energy => 1, // common_ll.h:IEEE802154_CCA_MODE_ED
        },
        .DIS_ED_POWER_SEL = 0,
    });
}

inline fn configure_rx(config: @FieldType(core.Action, "configure_rx")) void {
    const filter = config.filter;
    channel(config.channel);
    mac.TX_POWER.modify(.{ .TX_POWER = variant.power_index(config.ack_power) });
    mac.INF0_PAN_ID.modify(.{ .MAC_INF0_PAN_ID = filter.pan });
    mac.INF0_SHORT_ADDR.modify(.{ .MAC_INF0_SHORT_ADDR = filter.short });
    mac.INF0_EXTEND_ADDR0.write(.{ .MAC_INF0_EXTEND_ADDR0 = std.mem.readInt(u32, filter.extended[0..4], .little) });
    mac.INF0_EXTEND_ADDR1.write(.{ .MAC_INF0_EXTEND_ADDR1 = std.mem.readInt(u32, filter.extended[4..8], .little) });
    mac.ACK_FRAME_PENDING_EN.modify(.{ .ACK_FRAME_PENDING_EN = 0 });
    mac.CTRL_CFG.modify(.{
        .HW_AUTO_ACK_TX_EN = @intFromBool(config.auto_ack),
        .HW_ENHANCE_ACK_TX_EN = @intFromBool(config.auto_ack),
        .HW_AUTO_ACK_RX_EN = 0,
        .PAN_COORDINATOR = @intFromBool(filter.coordinator),
        .PROMISCUOUS_MODE = @intFromBool(filter.promiscuous),
        .AUTOPEND_ENHANCE = 0,
        .MAC_INF0_ENABLE = 1,
        .MAC_INF1_ENABLE = 0,
        .MAC_INF2_ENABLE = 0,
        .MAC_INF3_ENABLE = 0,
    });
}

/// Bench peer only. Add one vendor-defined header IE and HT2 to an
/// unsecured minimal v2 ACK. The descriptor length excludes its two bytes.
/// IEEE Std 802.15.4-2020 §§7.2.4.2, 7.4.2 and 7.5.6.4.
inline fn pad_ack(dma: *[128]u8) void {
    const mac_len = dma[0] - 2;
    const descriptor_at = @as(usize, mac_len) + 1;
    const termination_at = 124;
    const ie_len = termination_at - descriptor_at - 2;
    dma[0] = 127;
    dma[2] |= 2; // FCF IE-present.
    std.mem.writeInt(u16, dma[descriptor_at..][0..2], @intCast(ie_len), .little);
    @memset(dma[descriptor_at + 2 .. termination_at], 0);
    // IEEE Registration Authority OUI 00-00-5E, IANA (RFC 9542 §2.1).
    dma[descriptor_at + 4] = 0x5e;
    dma[termination_at..][0..4].* = .{ 0x80, 0x3f, 0, 0 };
}
