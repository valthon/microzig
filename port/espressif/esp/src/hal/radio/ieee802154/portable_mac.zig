//! ESP32-C6/H2 MMIO for the portable reducer. Register semantics are from ESP-IDF
//! v6.1.1 ieee802154_common_ll.h and esp_ieee802154_{dev,timer}.c. The C6 TRM
//! covers the interrupt matrix and SYSTIMER, but leaves the MAC to vendor code.
const std = @import("std");
const security_registers = @import("portable_security_registers.zig");
const microzig = @import("microzig");
const Cutoff = @import("../ieee802154_coex.zig").Cutoff;
const assessment = @import("portable_assessment.zig");
const core = @import("portable_core.zig");
const timing = @import("portable_timing.zig");
const enhanced_mac = @import("portable_enhanced.zig");
const ack_first = @import("portable_ack_first.zig");
const launch_waits = @import("portable_launch_waits.zig");
const scan_bench = @import("portable_scan_bench.zig");
const security = @import("security.zig");
const ack_aes = @import("ack_aes.zig");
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
const systimer = microzig.hal.systimer;
/// The radio deadline comparator (esp-openthread.md proposal 8): the root
/// decl `ieee802154_deadline_alarm` picks the SYSTIMER alarm, default
/// `alarm2`. Only `ieee802154_enhanced` images use it.
pub const deadline_alarm: systimer.Alarm = if (@hasDecl(@import("root"), "ieee802154_deadline_alarm"))
    @import("root").ieee802154_deadline_alarm
else
    .alarm2;
const coex = @import("../ieee802154_coex.zig");
const coex_chip = @import("../coex_chip.zig");
const pause = @import("../ieee802154_pause.zig");
const pair_enabled = variant.pair;
const bench_diagnostics = pair_enabled and coex.bench_diagnostics;
const root = @import("root");
const echo_breaks = @import("portable_echo_breaks.zig");
pub const observe_echo_windows = pair_enabled and @hasDecl(root, "esp_ieee802154_echo_windows") and root.esp_ieee802154_echo_windows;
pub const EchoOffer = echo_breaks.Offer;
const ResetMode = if (pair_enabled) enum { recovery, parked, cold } else void;

const CoexState = struct {
    parked: bool = false,
    park_cutoff: ?u64 = null,
    park_fault_saved: if (bench_diagnostics) bool else void = if (bench_diagnostics) false else {},
    /// Set while a parked restore runs: its `.cutoff` proof fails only past the backstop.
    restore_backstop: ?Cutoff = null,
    response_start_expired: bool = false,
    park_bench: if (bench_shared_reset) struct {
        owed: bool = false,
        refusals: u3 = 0,
        delay_us: u32 = 0,
    } else void = if (bench_shared_reset) .{} else {},
    pti: u9 = 0,
    break_due: bool = false,
    grants: coex.GrantCounts = .{},
    mac_proof: ?coex.MacProof = null,
    diagnostics: if (bench_diagnostics) coex.Diagnostics else void = if (bench_diagnostics) .{} else {},
    raw_counters: [5]u16 = @splat(0),
    // Initialized once. K binds the slot as-is and the MAC generates FCS.
    recovery_dma: [8]u8 align(4) = .{ 5, 2, 0, 0, 0, 0, 0, 0 },
};
/// Register-bench K record, indexed [closing][hook launched][cache off].
pub const Bench_K = struct {
    pub const Cell = struct {
        count: u32 = 0,
        /// From the admission clock read to the return of `retire`.
        max_check_us: u32 = 0,
        /// From `recover_break` entry to the admission clock read.
        max_pre_us: u32 = 0,
    };
    cells: [2][2][2]Cell = @splat(@splat(@splat(.{}))),
    /// Settled terminal minus K entry in the last delayed K.
    landed_us: ?i32 = null,
};
const Recovery = enum { verified, skipped, failed };
const rx_ramp_us = 146; // dev.h:IEEE802154_RX_RAMPUP_TIME_US; GAP-ramp.
pub const CrcRejects = struct {
    data: u32 = 0,
    peer_ack: u32 = 0,
};
const aborted_by_crc = core.crc_error;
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

pub const launch_bench = enhanced_mac.launch_bench;

/// The timed-launch measurement, on top of the self-test's bench.
pub const launch_probe = launch_bench and enhanced_mac.launch_probe;

/// The ACK step's self-test, on top of the timed-launch self-test's bench: the
/// image root declares `esp_ieee802154_ack_bench`.
pub const ack_bench = launch_bench and @hasDecl(root, "esp_ieee802154_ack_bench") and root.esp_ieee802154_ack_bench;
pub const AckBench = @import("portable_ack_bench.zig");

pub const TickSpan = launch_waits.TickSpan;

pub const LaunchBench = struct {
    /// Hold the next launch this long after its TIMER0 overflow.
    hold_us: ?u32 = null,
    /// Tens of CPU cycles by which the next hold delays its start: at 80 to
    /// 160 MHz, sixteen holds start at phases all over a TIMER0 count.
    phase: u4 = 0,
    delay_us: u32 = 0,
    held: ?Held = null,
    record: ?Record = null,
    /// TX_ABORT_STATUS of the first TX abort since it was last taken.
    tx_abort: ?u8 = null,
    scans: scan_bench.Recorder = .{},
    /// Here, not in the executor: a further field there would move others in
    /// the self-test's image.
    probe: if (launch_probe) LaunchProbe else void = if (launch_probe) .{} else {},
    /// Here for the same reason.
    ack: if (ack_bench) AckBench.Bench else void = if (ack_bench) .{} else {},

    pub const Held = launch_waits.Held;

    pub const Scan = scan_bench.Scan;

    /// Reads of TIMER0's count while it runs: `clocks[i]` and `clocks[i + 1]`
    /// are the ticks around `values[i]`.
    pub const Counts = struct {
        len: u8 = 0,
        values: [16]u32 = undefined,
        clocks: [17]u64 = undefined,
    };

    pub const Record = struct {
        /// Null when the frame could not be prepared.
        outcome: ?enhanced_mac.TimedLaunch,
        /// Public-clock microsecond of the launch.
        tick: u64,
        /// The TIMER0 threshold; meaningful once the timer was started.
        delay_us: u32,
        /// Empty unless armed.
        counts: Counts = .{},
        held: ?Held = null,
        marks: if (launch_probe) LaunchProbe.Marks else void = if (launch_probe) .{} else {},
    };
};

/// Step times of the last launch, and of the last window close after
/// `Radio.bench_take_close` emptied the record.
pub const LaunchProbe = struct {
    marks: Marks = .{},
    /// Replaces the skew limit of launches that are not held.
    skew_limit_us: ?u32 = null,
    close: ?Close = null,
    closing: bool = false,
    /// The target the radio deadline was last armed with.
    deadline_us: u64 = 0,
    /// The target the terminal watchdog was last armed with by `arm_timer`,
    /// and the clock sample that it counts from.
    terminal_us: u64 = 0,
    terminal_from_us: u64 = 0,
    /// CPU cycles just before the last clock latch was asked for and just
    /// after it was seen. A clock read's value is that of its last latch.
    latch: [2]u32 = .{ 0, 0 },
    configuring: u32 = 0,
    open: ?Open = null,
    receive: ?Receive = null,
    untimed: ?Untimed = null,

    /// CPU cycle counts. A point that the launch did not reach keeps an
    /// earlier launch's count.
    pub const Marks = struct {
        cycles: [@typeInfo(enhanced_mac.LaunchMark).@"enum".field_names.len]u32 = @splat(0),
        /// The radio interrupt runs the launch stage. Without it, a
        /// foreground call does, and `entry` is an earlier interrupt's.
        interrupt: bool = false,
        /// Low halves of the raw ticks behind `now1` and `now2`.
        now1_ticks: u32 = 0,
        now2_ticks: u32 = 0,
        /// `latch` of the `now1` read.
        now1_latch: [2]u32 = .{ 0, 0 },
        /// Just before TIMER0's start is written.
        starting: u32 = 0,

        pub fn at(self: *const Marks, point: enhanced_mac.LaunchMark) u32 {
            return self.cycles[@backingInt(point)];
        }
    };

    /// A quiet close, as at a receive window's end.
    pub const Close = struct {
        deadline_us: u64,
        interrupt: bool,
        entry: u32,
        /// The close starts.
        begun: u32,
        /// Null: no arm was live to sample.
        guard: ?Sample = null,
        /// The STOP command is issued. Null: the guard found a reception.
        stop: ?u32 = null,
        /// After the MAC reported all processes idle.
        final: ?Sample = null,

        pub const Sample = struct {
            cycles: u32,
            /// Low half of the raw ticks.
            ticks: u32,
            rx_state: u3,
            /// TXRX_STATUS.
            process: u32,
            events: u13,
        };
    };

    /// The start of a receive window.
    pub const Open = struct {
        interrupt: bool,
        entry: u32,
        /// The MAC configuration starts.
        configuring: u32,
        /// `latch` of the last clock read before RX_START, and the low half
        /// of its raw ticks.
        latch: [2]u32,
        ticks: u32,
        /// RX_START is issued.
        start: u32,
    };

    /// The start of RX that is not a receive window's.
    pub const Receive = struct {
        interrupt: bool,
        entry: u32,
        /// RX_START is issued.
        start: u32,
    };

    /// An untimed TX command that waited for the time in its CSL IE. The last
    /// preparation pass counts.
    pub const Untimed = struct {
        result: enhanced_mac.TxCommand,
        passes: u32,
        /// The planned command time, the watchdog's target, and the clock
        /// sample that the watchdog counts from.
        command_us: u64,
        terminal_us: u64,
        terminal_from_us: u64,
        /// Low half of the raw ticks of the sample that planned the first pass.
        first_ticks: u32,
        /// From the clock read that planned the command to the wait.
        planned: u32,
        waiting: u32,
        /// `latch` and the low half of the raw ticks of the wait's last read.
        latch: [2]u32,
        ticks: u32,
        issued: u32,
    };

    /// CPU cycles of single accesses, each measured between two marks.
    pub const Costs = struct {
        pub const Item = enum { mark, mark_now1, clock, latch_pair, mac_write, mac_write_fence, mac_read };
        cycles: [@typeInfo(Item).@"enum".field_names.len][16]u32,
    };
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
        // Set only by acquisition. Isolation read-back can observe a route
        // even when another owner mapped it.
        owns_route: bool = false,
        rssi_offset: i8 = 0,
        phy_tracker: if (variant.exclusive_h2) @import("phy_tracker_h2.zig").Tracker else void = if (variant.exclusive_h2) .{} else {},
        enhanced_ack: bool = false,
        rx_started_at: u64 = 0,
        public_clock: core.PublicClock = .{},
        clock_fault: bool = false,
        clock_unpublished: bool = false,
        startup_fault: bool = false,
        bench: if (instrumented) Bench else void = if (instrumented) .{} else {},
        crc_rejects: if (@import("portable_queue.zig").observe_probes) CrcRejects else void =
            if (@import("portable_queue.zig").observe_probes) .{} else {},
        coexistence: if (pair_enabled) CoexState else void = if (pair_enabled) .{} else {},
        echo_windows: if (observe_echo_windows) echo_breaks.Windows else void = if (observe_echo_windows) .{} else {},
        bench_break: if (register_bench) ?core.Read else void = if (register_bench) null else {},
        bench_force_launch: if (register_bench) bool else void = if (register_bench) false else {},
        bench_hook_ccm: if (register_bench) ?u32 else void = if (register_bench) null else {},
        /// Suspend the instruction cache around K.
        bench_cache_off: if (register_bench) bool else void = if (register_bench) false else {},
        /// Delay K entry until this many microseconds before the settled terminal.
        bench_k_offset_us: if (register_bench) ?i32 else void = if (register_bench) null else {},
        bench_terminal: if (register_bench) u64 else void = if (register_bench) 0 else {},
        bench_k: if (register_bench) Bench_K else void = if (register_bench) .{} else {},
        bench_reset_failure: if (admission_bench) bool else void = if (admission_bench) false else {},
        bench_hide_tx_end: if (bench_hide_tx) bool else void = if (bench_hide_tx) false else {},
        // The opt-in's fields come last: void fields ahead of the others still
        // change this struct's auto layout in images without the opt-in.
        /// The radio deadline had passed when its post-arm comparison ran:
        /// hold the software wake until Resolve clears the deadline.
        deadline_due: if (core.enhanced) bool else void = if (core.enhanced) false else {},
        extended: Extended = .{},
        launch_bench_state: if (launch_bench) LaunchBench else void = if (launch_bench) .{} else {},

        const Extended = if (core.enhanced) struct {
            /// The comparator is armed. Isolation turns its interrupt enable off
            /// and keeps its work enable, so a target passed in a park stays
            /// latched; acquisition turns the interrupt back on. An arm made in
            /// a park leaves the interrupt enable to that acquisition.
            deadline_armed: bool = false,
            samples: ack_first.Samples = .{},
            backoffs: enhanced_mac.Backoffs = .{},
        } else struct {};

        /// The caller holds the mask, and has not sampled the latches since
        /// it took it.
        pub inline fn begin_service(self: *Self) void {
            if (core.enhanced) self.extended.samples.begin_service();
            if (ack_bench) self.launch_bench_state.ack.begin(self);
        }

        pub inline fn calibrated_rssi(self: *const Self, raw: i8) i8 {
            return @import("portable_rx_metrics.zig").rssi(variant.is_h2, raw, self.rssi_offset);
        }

        pub fn rf_started(self: *Self, offset: i8, lease: *const variant.NativeRf.Lease) void {
            self.rssi_offset = offset;
            if (variant.exclusive_h2) {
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

        pub fn configure_enabled_mac(self: *Self) void {
            // Reapply the timing and initial PIB before every fresh Enable,
            // including after reset with the PHY lease still held.
            ieee802154_txon_delay_set();
            if (pair_enabled) {
                const reset_pti = mac.COEX_PTI.read();
                self.coexistence.raw_counters = read_coex_counters();
                coex.ack_middle();
                fence();
                const ack_pti = mac.COEX_PTI.read();
                var expected_ack = reset_pti;
                expected_ack.COEX_ACK_PTI = 8;
                if (!self.prove(.configure_ack_pti, pti_bits(expected_ack), pti_bits(ack_pti))) {
                    self.startup_fault = true;
                    return;
                }
                self.coexistence.pti = @truncate(mac.COEX_PTI.raw);
                if (!self.set_pti(.idle) or !self.prove(.txon_delay, coex_chip.values.txon_delay, mac.TXON_DELAY.read().TXON_DELAY) or
                    !self.prove(.txoff_delay, coex_chip.values.txoff_delay, mac.TXOFF_DELAY.read().TXOFF_DELAY) or
                    !self.prove(.rxon_delay, coex_chip.values.rxon_delay, mac.RXON_DELAY.read().RXON_DELAY) or
                    !self.prove(.txrx_switch_delay, coex_chip.values.txrx_switch_delay, mac.TXRX_SWITCH_DELAY.read().TXRX_SWITCH_DELAY))
                    self.startup_fault = true;
            } else mac.COEX_PTI.modify(.{ .COEX_PTI = 3, .COEX_ACK_PTI = 3 });
            self.clear_security();
            if (!self.security_disabled()) self.startup_fault = true;
        }

        fn pti_bits(value: @TypeOf(mac.COEX_PTI.read())) u9 {
            return @truncate(@as(u32, @bitCast(value)));
        }

        inline fn set_pti(self: *Self, scene: coex.PtiScene) bool {
            coex.txrx_scene(scene);
            // coexist_core.o .dram1.2 entries 0x29..0x2c.
            const scene_pti: u9 = switch (scene) {
                .middle => 8,
                .low => 3,
                .idle => 1,
            };
            const expected: u9 = (self.coexistence.pti & 0x100) | 0x80 | scene_pti;
            if (!self.prove(.configure_scene_pti, expected, @as(u9, @truncate(mac.COEX_PTI.raw)))) return false;
            self.coexistence.pti = expected;
            return true;
        }

        inline fn prove(self: *Self, check: @FieldType(coex.MacProof, "check"), expected: u32, actual: u32) bool {
            if (actual == expected) return true;
            self.save_proof(.{ .check = check, .expected = expected, .actual = actual });
            return false;
        }

        pub fn normalize_cold_events(self: *Self) bool {
            const gates = MacClocks.open();
            defer gates.restore();
            if (prepare_cold_park(wake.source())) |failure| {
                self.save_proof(failure);
                return false;
            }
            return self.prove(.park_event_en, 0, mac.EVENT_EN.read().EVENT_EN);
        }

        pub fn pair_ready(self: *Self) bool {
            const process = mac.TXRX_STATUS.read();
            return !self.startup_fault and self.prove(.park_txrx_status, 0, process_bits(process)) and self.isolation_verified();
        }

        pub fn pair_retired(self: *Self) bool {
            return self.isolation_verified() and stopped(mac.TXRX_STATUS.read()) and
                mac.EVENT_STATUS.read().EVENT_STATUS & 0x1cff == 0;
        }

        const register_bench = pair_enabled and @hasDecl(root, "esp_ieee802154_register_bench") and root.esp_ieee802154_register_bench;
        const admission_bench = pair_enabled and @hasDecl(root, "esp_ieee802154_admission_bench") and root.esp_ieee802154_admission_bench;

        pub const coex_recovery = pair_enabled;

        pub inline fn note_coex_loss(self: *Self, source: coex.Loss, at: u64) void {
            self.coexistence.grants.latches[@backingInt(source)] +|= 1;
            if (observe_echo_windows and !self.clock_fault and (source == .data or source == .own_ack))
                self.echo_windows.record_break(at);
        }

        pub inline fn sample_coex_counters(self: *Self) void {
            const counters = read_coex_counters();
            const clear_counters = @import("portable_coex_counters.zig").fold(
                &self.coexistence.raw_counters,
                &self.coexistence.grants.hardware,
                counters,
            );
            if (clear_counters != 0) {
                mac.ERROR_CNT_CLEAR.raw = clear_counters;
                fence();
            }
        }

        inline fn read_coex_counters() [5]u16 {
            return .{
                mac.RX_ABORT_COEX_CNT.read().RX_ABORT_COEX_CNT,
                mac.TX_ACK_ABORT_COEX_CNT.read().TX_ACK_ABORT_COEX_CNT,
                mac.RX_ACK_ABORT_COEX_CNT.read().RX_ACK_ABORT_COEX_CNT,
                mac.TX_BREAK_COEX_CNT.read().TX_BREAK_COEX_CNT,
                mac.ED_SCAN_COEX_CNT.read().ED_SCAN_COEX_CNT,
            };
        }

        pub inline fn note_coex_break(self: *Self) void {
            self.coexistence.break_due = true;
        }

        /// Register bench: the settled frame's terminal, before STOP replaces it.
        pub inline fn bench_note_terminal(self: *Self, target: u64) void {
            if (register_bench) self.bench_terminal = target;
        }

        /// Coexistence benches: how long after its ACK's terminal sample a STOP was issued.
        pub inline fn bench_note_ack_stop(self: *Self, terminal_sample: u64) void {
            if (bench_diagnostics) {
                const longest = &self.coexistence.diagnostics.ack_stop_max_us;
                longest.* = @max(longest.*, @as(u32, @truncate(self.clock() -% terminal_sample)));
            }
        }

        pub fn recover_coex_break(self: *Self, state: *core.State, stop_cutoff: u64, closing: bool) linksection(".iram1.esp154") bool {
            if (!self.coexistence.break_due) return true;
            self.coexistence.break_due = false;
            const suspend_cache = register_bench and self.bench_cache_off;
            const rom = @import("../../rom.zig").functions;
            const autoload = if (suspend_cache) rom.Cache_Suspend_ICache() else 0;
            const outcome = self.recover_break(state, stop_cutoff, closing);
            if (suspend_cache) rom.Cache_Resume_ICache(autoload);
            if (bench_diagnostics) switch (outcome) {
                .verified => {},
                .skipped => self.coexistence.diagnostics.recovery_skipped +|= 1,
                .failed => self.coexistence.diagnostics.recovery_fault +|= 1,
            };
            return outcome == .verified;
        }

        fn recover_break(self: *Self, state: *core.State, stop_cutoff: u64, closing: bool) linksection(".iram1.esp154") Recovery {
            const recovery = @import("portable_coex_recovery.zig");
            const bench_entry = if (register_bench) self.clock() else {};
            // K's deadline counts from the admission read below and ends no
            // later than the STOP cutoff. The hook can still perform its STOP
            // after the local clock times out.
            if (!stopped(mac.TXRX_STATUS.read())) return .failed;
            const saved = self.coexistence.pti;
            if (@as(u9, @truncate(mac.COEX_PTI.raw)) != saved) return .failed;

            self.arm_mask = .{};
            self.update_event_enable();
            auto_ack(false, false);
            self.clear_security();
            acknowledge(@bitCast(@as(u13, 0x1cff)));
            mac.TXDMA_ADDR.write(.{ .TXDMA_ADDR = @intFromPtr(&self.coexistence.recovery_dma) });
            state.arm +%= 1;
            mac.COEX_PTI.modify_one("CLOSE_RF_SEL", 0);
            fence();
            if (@as(u9, @truncate(mac.COEX_PTI.raw)) != saved & 0xff or !self.security_disabled()) return .failed;
            const pre_end = if (register_bench) self.bench_delay_k_entry() else {};
            const now = self.clock();
            if (register_bench) self.bench_k.landed_us = if (self.bench_k_offset_us != null)
                @truncate(@as(i64, @bitCast(self.bench_terminal -% now)))
            else
                null;
            const deadline = switch (recovery.admit(now, stop_cutoff, self.clock_fault, coex_chip.values.k_budget_us)) {
                .run => |deadline| deadline,
                .refuse => {
                    mac.COEX_PTI.modify_one("CLOSE_RF_SEL", @truncate(saved >> 8));
                    return .skipped;
                },
                .fault => {
                    mac.COEX_PTI.modify_one("CLOSE_RF_SEL", @truncate(saved >> 8));
                    return .failed;
                },
            };
            // Pinned libcoexist.a:hal_ieee802154_coex_break_notify bypasses
            // COMMAND entirely when bit 18 in this status word is set.
            if (register_bench) self.bench_hook_ccm = mac.TX_CCM_SCHEDULE_STATUS.raw;
            const result = coex.run_break(register_bench, register_bench and self.bench_force_launch);
            if (bench_diagnostics) {
                if (result.launched) self.coexistence.diagnostics.recovery_launch +|= 1 else self.coexistence.diagnostics.recovery_bypass +|= 1;
            }
            const verified = recovery.retire(
                RecoveryHardware{ .executor = self, .state = state },
                saved,
                deadline,
                result.status == .ready,
            );
            if (register_bench) {
                const cell = &self.bench_k.cells[@intFromBool(closing)][@intFromBool(result.launched)][@intFromBool(self.bench_cache_off)];
                cell.count +|= 1;
                cell.max_check_us = @max(cell.max_check_us, @as(u32, @truncate(self.clock() -% now)));
                cell.max_pre_us = @max(cell.max_pre_us, @as(u32, @truncate((pre_end orelse now) -% bench_entry)));
            }
            if (bench_diagnostics and verified) {
                const bit: u2 = (@as(u2, @truncate(saved >> 8)) << 1) | @intFromBool(result.launched);
                self.coexistence.diagnostics.recovery_cases[@intFromBool(closing)] |= @as(u4, 1) << bit;
            }
            recovery.settle_hook_clock(self, result.status);
            return if (verified) .verified else .failed;
        }

        /// Register bench: spin, masked, until K entry lands the requested
        /// offset before the settled terminal. Bounded past any STOP cutoff.
        /// Returns the clock read before the spin, which ends the
        /// pre-admission segment, or null when no offset was requested.
        inline fn bench_delay_k_entry(self: *Self) ?u64 {
            const offset = self.bench_k_offset_us orelse return null;
            const target = self.bench_terminal -% @as(u64, @bitCast(@as(i64, offset)));
            const start = self.clock();
            while (!self.clock_fault) {
                const now = self.clock();
                if (@as(i64, @bitCast(now -% target)) >= 0 or now -% start > 20_000) break;
            }
            return start;
        }

        const RecoveryHardware = struct {
            executor: *Self,
            state: *core.State,

            pub inline fn wait_inactive(self: @This(), deadline: u64) bool {
                return self.executor.wait_stop(self.state, deadline);
            }

            pub inline fn policy(_: @This()) u9 {
                return @truncate(mac.COEX_PTI.raw);
            }

            pub inline fn restore_policy(_: @This(), close_rf: u1) void {
                mac.COEX_PTI.modify_one("CLOSE_RF_SEL", close_rf);
                fence();
            }

            pub inline fn sample(self: @This()) @import("portable_coex_recovery.zig").Latches {
                const latches = event_register.sample_latches(mac, self.executor, fence);
                return .{ .raw = latches.raw, .tx_reason = latches.tx.TX_ABORT_STATUS, .now = latches.now };
            }

            pub inline fn clear(_: @This(), raw: u13) void {
                acknowledge(@bitCast(raw & @as(u13, 0x1cff)));
            }

            pub inline fn inactive(_: @This()) bool {
                return stopped(mac.TXRX_STATUS.read());
            }

            pub inline fn in_time(self: @This(), cutoff: u64) bool {
                return !self.executor.reached(cutoff);
            }
        };

        pub fn bench_coex_policy(self: *Self, close_rf: u1) bool {
            if (!stopped(mac.TXRX_STATUS.read())) return false;
            const expected = (self.coexistence.pti & 0xff) | (@as(u9, close_rf) << 8);
            mac.COEX_PTI.modify_one("CLOSE_RF_SEL", close_rf);
            if (!self.prove(.configure_scene_pti, expected, @as(u9, @truncate(mac.COEX_PTI.raw)))) return false;
            self.coexistence.pti = expected;
            return true;
        }

        pub fn rf_stopping(self: *Self) void {
            if (variant.exclusive_h2) self.phy_tracker.disarm();
        }

        pub fn note_crc_reject(self: *Self, kind: enum { data, peer_ack }) linksection(".iram1.esp154") void {
            switch (kind) {
                .data => self.crc_rejects.data +|= 1,
                .peer_ack => self.crc_rejects.peer_ack +|= 1,
            }
        }

        /// The coexistence ACK abort delta of the run's first settlement
        /// that ended with a fault. The record holds the rest of it.
        pub fn note_settlement_fault(self: *Self, phase: core.Phase, evidence: *const core.Evidence) linksection(".iram1.esp154") void {
            if (!bench_diagnostics) return;
            const diag = &self.coexistence.diagnostics;
            if (diag.fault_abort != null) return;
            diag.fault_abort = .{
                .delta = if (phase == .C or phase == .T or phase == .W)
                    diag.peer_abort.delta(evidence.arm, @truncate(mac.RX_ACK_ABORT_COEX_CNT.raw))
                else
                    null,
            };
        }

        pub fn note_peer_expiry(self: *Self, arm: u32, now: u64, target: u64) linksection(".iram1.esp154") void {
            if (!bench_diagnostics) return;
            const diag = &self.coexistence.diagnostics;
            diag.peer_expiries +|= 1;
            if (diag.first_peer_expiry == null) diag.first_peer_expiry = .{
                .arm = arm,
                .now = now,
                .target = target,
                .mac = diag.mac_sample,
                .pti = mac.COEX_PTI.raw,
                .ack_timeout = mac.ACK_TIMEOUT.read().ACK_TIMEOUT,
                .abort_delta = diag.peer_abort.delta(arm, @truncate(mac.RX_ACK_ABORT_COEX_CNT.raw)),
            };
        }

        pub const check_public_clock = if (@import("../../systimer_guard_config.zig").enabled) guarded_clock else {};

        fn guarded_clock(_: *Self) linksection(".iram1.esp154") u64 {
            const guard = @import("../../systimer_guard.zig");
            const checked = guard.check();
            return if (checked.conclusive) checked.unit0 else guard.missing_sample;
        }

        pub inline fn read_clock_ticks(self: *Self) error{Timeout}!u52 {
            if (launch_probe) return @import("../../systimer_read.zig").try_read(ProbedCounter{ .latch = &self.launch_bench_state.probe.latch });
            return if (pair_enabled) coex.public_ticks() else microzig.hal.systimer.Unit.unit0.try_read_resident();
        }

        pub fn clock(self: *Self) linksection(".iram1.esp154") u64 {
            const ticks = self.read_clock_ticks() catch {
                self.latch_clock_fault();
                return self.public_clock.now_us;
            };
            return self.extend_clock(ticks);
        }

        /// The last clock read, in 1/16 us past its whole microsecond.
        pub inline fn clock_phase(self: *const Self) u4 {
            return @truncate(@backingInt(self.public_clock.last.?));
        }

        /// The last clock read that succeeded.
        pub inline fn raw_ticks(self: *const Self) ack_first.Ticks {
            return @backingInt(self.public_clock.last.?);
        }

        pub fn latch_clock_fault(self: *Self) linksection(".iram1.esp154") void {
            if (self.clock_fault) return;
            self.clock_fault = true;
            self.clock_unpublished = true;
            self.wake_pending = true;
            self.update_wake();
        }

        pub inline fn extend_clock(self: *Self, ticks: u52) u64 {
            return core.extend_public_clock(self, ticks);
        }

        pub inline fn sample_park(self: *Self) error{HardwareFault}!core.ParkSample {
            const us = self.clock();
            if (self.clock_fault) return error.HardwareFault;
            return .{ .us = us, .unit0 = self.public_clock.last.? };
        }

        pub fn read(self: *Self, state: *core.State, kind: core.Read) linksection(".iram1.esp154") core.Evidence {
            if (instrumented) self.bench.trace_arm = state.arm;
            if (kind == .startup) return .{
                .now = self.clock(),
                .arm = state.arm,
                .failure = if (self.clock_fault) .clock_stalled else if (self.startup_fault) .interrupt_isolation else null,
            };
            if (ack_bench) self.launch_bench_state.ack.before_sample(self, state, kind);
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
            if (ack_bench) self.launch_bench_state.ack.at_latches(self);
            const snapshot = event_register.sample_latches(mac, self, fence);
            const latched = snapshot.raw;
            const rx = snapshot.rx;
            const tx = snapshot.tx;
            const now = snapshot.now;
            // A failed clock read leaves an older time behind, which is safe.
            const date = if (comptime !core.enhanced) {} else if (self.clock_fault) 0 else self.extended.samples.take(self.raw_ticks());
            if (ack_bench) self.launch_bench_state.ack.after_sample(self, state, kind, self.raw_ticks(), date);
            if (launch_probe) self.sample_close(kind, guard_rx orelse rx.RX_STATE, @bitCast(process), latched);
            if (bench_diagnostics) self.coexistence.diagnostics.mac_sample = .{
                @bitCast(process), latched, @bitCast(rx), @bitCast(tx),
            };
            if (comptime core.recording) state.note_raw_read(kind, .{
                @bitCast(process), latched, @bitCast(rx), @bitCast(tx),
            });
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
            const injected_break = register_bench and self.bench_break == kind;
            if (injected_break) {
                self.bench_break = null;
                bits.tx_abort = true;
            }
            if (launch_bench and bits.tx_abort and self.launch_bench_state.tx_abort == null)
                self.launch_bench_state.tx_abort = tx.TX_ABORT_STATUS;
            if (launch_bench and state.phase == .M and (bits.rx_abort or bits.ed_end))
                self.launch_bench_state.scans.end(now, if (bits.rx_abort) rx.RX_ABORT_STATUS else null);
            const settled = self.read_rssi and (!pair_enabled or !bits.rx_abort or rx.RX_ABORT_STATUS != 7) and
                (state.phase == .R or state.phase == .B) and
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
                .extended = if (comptime core.enhanced) .{
                    .tx_security_reason = tx.TX_SEC_ERROR_CODE,
                    .date = date,
                } else .{},
                .tx_reason = if (injected_break) 18 else if (bits.tx_abort) tx.TX_ABORT_STATUS else 0,
                .rx_owned = rx_owned,
                .rx_receiving = rx.RX_STATE > receive_sfd,
                // A TX or chained CCA still in progress can enter peer RX
                // before EVENT_STATUS reports TX_DONE in this snapshot.
                .peer_active = !quiescent,
                .software_peer_timeout = true,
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
                .failure = if (self.clock_fault) .clock_stalled else if (pair_enabled and self.startup_fault) .producer_revocation else null,
                .peak = @as(i8, @bitCast(ed.ED_RSS)) +| self.rssi_offset,
                .clear = ed.CCA_BUSY == 0,
            };
        }

        pub inline fn bench_energy_level(self: *const Self) i8 {
            return @as(i8, @bitCast(mac.ED_SCAN_CFG.read().ED_RSS)) +| self.rssi_offset;
        }

        pub inline fn is_parked(self: *const Self) bool {
            return pair_enabled and self.coexistence.parked;
        }

        pub inline fn set_parked(self: *Self, parked: bool) void {
            self.coexistence.parked = parked;
        }

        pub inline fn set_park_deadline(self: *Self, deadline: ?u64) void {
            self.coexistence.park_cutoff = deadline;
        }

        pub inline fn park_deadline(self: *const Self) ?u64 {
            return self.coexistence.park_cutoff;
        }

        /// Shared reset bench: refuse one park retry as the guard would,
        /// whether or not an RX producer is armed.
        pub inline fn take_park_refusal(self: *Self) bool {
            if (!bench_shared_reset or self.coexistence.park_bench.refusals == 0) return false;
            self.coexistence.park_bench.refusals -= 1;
            if (bench_diagnostics) self.coexistence.diagnostics.park_guard_deferrals +|= 1;
            return true;
        }

        /// A park retired an RX break hold, so it ran no RX END guard.
        pub inline fn note_park_hold_retired(self: *Self) void {
            if (bench_diagnostics) self.coexistence.diagnostics.park_hold_retirements +|= 1;
        }

        /// The final quiet guard and STOP share one commitment window
        /// with the inactive readback.
        pub fn park_rx_stop(self: *Self, cutoff: u64) linksection(".iram1.esp154") ?u64 {
            if (bench_shared_reset and self.coexistence.park_bench.delay_us != 0) {
                const delay = self.coexistence.park_bench.delay_us;
                self.coexistence.park_bench.delay_us = 0;
                const injected_cutoff = self.clock() +% delay;
                while (!self.reached(injected_cutoff) and !self.reached(cutoff)) {
                    const status: Events = @bitCast(mac.EVENT_STATUS.read().EVENT_STATUS);
                    if (status.rx_end) break;
                    // A coexistence break (reason 7) ends this arm inside
                    // the mask. Leave it to the park's next settlement,
                    // which retires it as a break that owes a hold, not to
                    // STOP's final snapshot, which owes none.
                    if (status.rx_abort and mac.RX_STATUS.read().RX_ABORT_STATUS == 7) return null;
                }
            }
            const commitment_cutoff = self.clock() +% 40;
            const deadline = if (transaction.before(u64, cutoff, commitment_cutoff)) cutoff else commitment_cutoff;
            const rx = mac.RX_STATUS.read();
            const process = mac.TXRX_STATUS.read();
            fence();
            const events: Events = @bitCast(mac.EVENT_STATUS.read().EVENT_STATUS);
            if (rx.RX_STATE > receive_sfd or process.TX_PROC != 0 or events.rx_sfd or events.rx_end or events.own_ack or self.reached(deadline)) {
                if (bench_diagnostics) self.coexistence.diagnostics.park_guard_deferrals +|= 1;
                return null;
            }
            command(.stop);
            return deadline;
        }

        // The same receive and ACK ownership boundary as the quiet park
        // guard. Observation leaves the current producer armed.
        pub fn probe_rx_in_flight(_: *const Self) bool {
            const rx = mac.RX_STATUS.read();
            const process = mac.TXRX_STATUS.read();
            fence();
            const events: Events = @bitCast(mac.EVENT_STATUS.read().EVENT_STATUS);
            return rx.RX_STATE > receive_sfd or process.TX_PROC != 0 or events.has_rx_settlement();
        }

        pub fn wait_park_progress(self: *Self, deadline: u64) linksection(".iram1.esp154") void {
            ack_first.wait_park_progress(self, deadline);
        }

        pub inline fn record_poll(self: *Self) void {
            if (core.enhanced) self.extended.samples.record(self.raw_ticks());
        }

        pub inline fn poll_latches(_: *Self) Events {
            return @bitCast(mac.EVENT_STATUS.read().EVENT_STATUS);
        }

        pub fn park_retired(self: *Self) linksection(".iram1.esp154") bool {
            const gates = MacClocks.open();
            defer gates.restore();
            if (!MacClocks.available()) return self.prove(.mac_clocks, MacClocks.mask, modem.CLK_CONF.raw & MacClocks.mask);
            const isolated = self.isolation_verified();
            const sample = self.capture_park_evidence();
            const process: @TypeOf(mac.TXRX_STATUS.read()) = @bitCast(sample.process);
            return self.prove(.park_txrx_status, 0, process_bits(process)) and self.prove(.park_event_status, 0, sample.events) and isolated;
        }

        fn capture_park_evidence(self: *Self) ParkSample {
            self.sample_coex_counters();
            const sample = park_sample();
            if (bench_diagnostics and !sample.quiet() and !self.coexistence.park_fault_saved) {
                self.coexistence.park_fault_saved = true;
                self.coexistence.diagnostics.park_process = sample.process;
                self.coexistence.diagnostics.park_packet_latches = sample.events;
            }
            return sample;
        }

        pub inline fn rearm_failed(self: *Self) bool {
            return pair_enabled and self.startup_fault;
        }

        pub inline fn take_expired_response_start(self: *Self) bool {
            if (!pair_enabled) return false;
            const expired = self.coexistence.response_start_expired;
            self.coexistence.response_start_expired = false;
            return expired;
        }

        fn restore_in_time(self: *Self) bool {
            const backstop = self.coexistence.restore_backstop orelse return true;
            const now = coex.lifecycle_now() catch {
                self.latch_clock_fault();
                return self.prove(.cutoff, 1, coex.MacProof.restore_cutoff_reading(error.Timeout, backstop));
            };
            return self.prove(.cutoff, 1, coex.MacProof.restore_cutoff_reading(now, backstop));
        }

        pub fn restore_backstop_passed(self: *const Self) bool {
            return pair_enabled and coex.MacProof.backstop_passed(self.coexistence.mac_proof);
        }

        const StopWait = struct {
            executor: *Self,

            pub inline fn inactive(_: StopWait) bool {
                return stopped(mac.TXRX_STATUS.read());
            }

            pub inline fn reached(self: StopWait, cutoff: u64) bool {
                return self.executor.reached(cutoff);
            }
        };

        pub fn wait_stop(self: *Self, _: *core.State, deadline: u64) linksection(".iram1.esp154") bool {
            if (launch_probe and self.launch_bench_state.probe.closing) self.launch_bench_state.probe.close.?.stop = bench_cycles();
            if (pair_enabled and !instrumented)
                return transaction.wait_inactive(StopWait{ .executor = self }, deadline);
            while (true) {
                const process = mac.TXRX_STATUS.read();
                if (pair_enabled and self.reached(deadline)) return false;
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
            var first = ack_bench;
            while (true) {
                const events = self.visible_events(mac.EVENT_STATUS.read().EVENT_STATUS);
                if (ack_bench and first) self.launch_bench_state.ack.note_wait_ack(self);
                if (ack_bench) first = false;
                if (events.own_ack or events.rx_abort or events.watchdog or self.reached(deadline))
                    return self.read(state, .ack);
            }
        }

        pub inline fn stop_early(self: *Self) void {
            self.issue_stop(null);
        }

        inline fn issue_stop(self: *Self, issued_at: ?*u64) void {
            // Only peer STOP needs a clock sample. Read it immediately before
            // writing the command, with the caller's interrupt mask still held.
            const before = if (issued_at != null) self.clock() else 0;
            command(.stop);
            if (issued_at) |sample| sample.* = before;
        }

        pub fn entropy_word_ready(self: *Self, state: *core.State) bool {
            if (state.phase != .M) return false;
            const arm = state.measurement.?.entropy orelse return false;
            const now = self.clock();
            // Check raw latches even when a bench or the event route hides a bit.
            const bits = (@as(Events, @bitCast(mac.EVENT_STATUS.read().EVENT_STATUS))).decode();
            return !self.clock_fault and arm.ready(state.arm, now, bits.ed_end, bits.rx_abort);
        }

        pub fn clear_security(_: *Self) linksection(".iram1.esp154") void {
            mac.SEC_CTRL.modify(.{ .SEC_EN = 0 });
        }

        pub fn security_disabled(_: *Self) linksection(".iram1.esp154") bool {
            fence();
            return mac.SEC_CTRL.read().SEC_EN == 0;
        }

        pub fn seal_frame(
            self: *Self,
            key: *const [16]u8,
            extended: [8]u8,
            level: u3,
            counter: u32,
            bytes: []u8,
            payload: usize,
            mic: usize,
        ) linksection(".iram1.esp154") bool {
            if (level < 4) {
                const cipher = ack_aes.Cipher.init_resident(key);
                defer cipher.deinit_resident();
                const nonce = security.nonce(extended, counter, level);
                security.seal_with_cipher(cipher, nonce, level, bytes[0..mic], payload, bytes[mic..]) catch return false;
                return true;
            }
            // ESP-IDF v6.1.1 esp_ieee802154_sec.c and ieee802154_common_ll.h.
            // SEC_PAYLOAD_OFFSET counts octets from the MAC header, after PHR.
            return self.program_security(key, extended, @intCast(payload));
        }

        pub inline fn program_security(self: *Self, key: *const [16]u8, extended: [8]u8, payload: u7) bool {
            return security_registers.program(self, key, extended, payload);
        }

        // The writes of the ACK step (portable_ack_first.zig), which precede
        // the batch of the settlement that they belong to.

        pub inline fn load_ack_cipher(_: *Self, key: *const [16]u8) ack_aes.Cipher {
            return ack_aes.Cipher.init_resident(key);
        }

        /// `dma` is the PHR. Clears the latches that the MAC set for `sampled`.
        pub inline fn hand_over_ack(self: *Self, dma: *const u8, sampled: core.Bits) void {
            const address = if (ack_bench) self.launch_bench_state.ack.ack_dma(dma) else dma;
            mac.TXDMA_ADDR.write(.{ .TXDMA_ADDR = @intFromPtr(address) });
            var events = @call(.always_inline, Events.encode, .{sampled});
            events.deadline = false;
            events.watchdog = false;
            acknowledge(events);
            fence();
        }

        /// The time that decides an ACK. Null once the clock has failed.
        pub inline fn ack_clock(self: *Self) ?ack_first.Ticks {
            if (instrumented) {
                self.bench_delay(self.bench.ack_write_delay_us);
                if (self.clock_fault) return null;
            }
            const now = self.read_clock_ticks() catch {
                self.latch_clock_fault();
                return null;
            };
            return if (ack_bench) self.launch_bench_state.ack.check(self, now) else now;
        }

        pub inline fn notify_ack(self: *Self, sequence: u32) void {
            self.enhanced_ack = true;
            mac.ENHANCE_ACK_CFG.write(.{ .TX_ENH_ACK_GENERATE_DONE_NOTIFY = 1 });
            if (instrumented) self.trace_ack_step(.enhanced_notify, sequence);
        }

        pub inline fn write_ack_pending(self: *Self, pending: bool, sequence: u32) void {
            mac.ACK_FRAME_PENDING_EN.modify(.{ .ACK_FRAME_PENDING_EN = @intFromBool(pending) });
            if (instrumented) self.trace_ack_step(.legacy_pending, sequence);
        }

        pub inline fn mark_ack(self: *Self, state: *const core.State, comptime point: ack_first.Mark) void {
            if (ack_bench) self.launch_bench_state.ack.mark(self, state, point);
        }

        /// The caller is about to give the mask up.
        pub inline fn end_service(self: *Self, state: *const core.State, comptime exit: AckBench.Exit) void {
            if (ack_bench) self.launch_bench_state.ack.before_look(self, state, exit);
            if (comptime core.enhanced) self.extended.samples.look(self, state);
            if (ack_bench) self.launch_bench_state.ack.after_look(self, state);
            if (comptime pause.releases_status) record_activity(state);
        }

        // Not inlined: each service would carry a copy, and its frame on the interrupt stack. In
        // RAM in every image, because the interrupt runs it.
        noinline fn record_activity(state: *const core.State) linksection(".iram1.esp154") void {
            pause.record_activity_locked(state.activity());
        }

        pub inline fn bench_raw_ticks(self: *Self) ?ack_first.Ticks {
            return self.read_clock_ticks() catch null;
        }

        /// The time at `cycles`, just before this. It is not early.
        pub inline fn bench_ticks_at(_: *Self, cycles: u32) ?ack_first.Ticks {
            var latch: [2]u32 = undefined;
            const ticks = @import("../../systimer_read.zig").try_read(ProbedCounter{ .latch = &latch }) catch return null;
            return ticks -% (latch[0] -% cycles) / bench_cycles_per_tick;
        }

        /// Of the CPU clock that `Radio.init` requires for timed TX.
        pub const bench_cycles_per_tick: u32 = if (variant.is_h2) 6 else 5;

        pub inline fn bench_cycle_count(_: *const Self) u32 {
            return cycle_count();
        }

        /// The driver settles for a shared radio reset.
        pub inline fn bench_parking(self: *const Self) bool {
            return pair_enabled and self.park_deadline() != null;
        }

        fn trace_ack_step(self: *Self, point: TracePoint, sequence: u32) linksection(".iram1.esp154") void {
            const dsn: u13 = if (sequence == ack_first.absent) 0 else @intCast(sequence + 1);
            self.trace_raw(point, self.clock(), mac.TX_STATUS.read().TX_STATE, mac.TXRX_STATUS.read().TX_PROC, dsn, 0, 0);
        }

        pub inline fn write_security_word(_: *Self, comptime word: security_registers.Word, value: u32) void {
            @field(mac, @tagName(word)).write(@bitCast(value));
        }

        pub inline fn read_security_word(_: *Self, comptime word: security_registers.Word) u32 {
            return @bitCast(@field(mac, @tagName(word)).read());
        }

        pub inline fn write_security_control(_: *Self, control: security_registers.Control) void {
            mac.SEC_CTRL.modify(.{ .SEC_EN = @as(u1, @intFromBool(control.enabled)), .SEC_PAYLOAD_OFFSET = control.payload });
        }

        pub inline fn read_security_control(_: *Self) security_registers.Control {
            const control = mac.SEC_CTRL.read();
            return .{ .enabled = control.SEC_EN != 0, .payload = control.SEC_PAYLOAD_OFFSET };
        }

        pub inline fn security_fence(_: *Self) void {
            fence();
        }

        pub fn wipe_security(self: *Self) linksection(".iram1.esp154") bool {
            const gates = MacClocks.open();
            defer gates.restore();
            return MacClocks.available() and security_registers.wipe(self);
        }

        pub inline fn frame_readback_fence(_: *Self, _: []u8) void {
            fence();
        }

        pub fn launch_tx_command(self: *Self, chained: bool, target: ?u64) linksection(".iram1.esp154") enhanced_mac.TxCommand {
            const opcode: Opcode = if (chained) .cca_tx_start else .tx_start;
            if (target) |command_us| {
                if (launch_probe) self.begin_untimed(command_us);
                const result = enhanced_mac.await_launch_clock(self, command_us);
                // The read-back fence already made the DMA writes visible.
                if (result == .issued) mac.COMMAND.write(.{ .OPCODE = opcode });
                if (launch_probe) self.end_untimed(result);
                return result;
            }
            if (self.clock_fault) return .fault;
            command(opcode);
            return .issued;
        }

        /// Timed TX route (esp-openthread.md proposal 6, step 1): ETM
        /// channel 0 from the TIMER0 overflow to the launch task. ESP-IDF
        /// v6.1.1 esp_ieee802154_dev.c:ieee802154_transmit_at uses the same
        /// event and tasks. TIMER1 is the terminal watchdog.
        pub fn launch_route(self: *Self, enable: bool, chained: bool) linksection(".iram1.esp154") void {
            if (comptime !core.enhanced) return;
            if (enable) {
                command(.timer0_stop);
                acknowledge(.{ .deadline = true });
                variant.Etm.route(variant.Etm.event_timer0_overflow, if (chained) variant.Etm.task_ed_trig_tx else variant.Etm.task_tx_start);
            } else variant.Etm.clear();
            self.timer_mask.deadline = enable;
            self.timer_mask.watchdog = enable;
            self.soft_due.deadline = false;
            self.soft_due.watchdog = false;
            self.update_event_enable();
        }

        /// Both thresholds from the one `now1` read: TIMER1 first, so the
        /// terminal runs before the launch can start.
        pub fn launch_timers(self: *Self, delay0: u32, delay1: u32, generation: u32) linksection(".iram1.esp154") void {
            if (comptime !core.enhanced) return;
            self.timer_generation[@backingInt(core.Timer.terminal)] = generation;
            mac.TIME1_THRESHOLD.write(.{ .TIMER1_THRESHOLD = delay1 });
            command(.timer1_start);
            self.mark_launch(.timer1);
            mac.TIME0_THRESHOLD.write(.{ .TIMER0_THRESHOLD = delay0 });
            if (launch_bench) {
                self.launch_bench_state.delay_us = delay0;
                if (self.launch_bench_state.hold_us) |hold_us| return self.hold_launch(delay0, hold_us);
            }
            if (launch_probe) self.launch_bench_state.probe.marks.starting = bench_cycles();
            command(.timer0_start);
            self.mark_launch(.timer0);
        }

        pub inline fn mark_launch(self: *Self, comptime point: enhanced_mac.LaunchMark) void {
            if (!launch_probe) return;
            const marks = &self.launch_bench_state.probe.marks;
            marks.cycles[@backingInt(point)] = bench_cycles();
            switch (point) {
                .now1 => {
                    marks.now1_ticks = self.last_ticks();
                    marks.now1_latch = self.launch_bench_state.probe.latch;
                },
                .now2 => marks.now2_ticks = self.last_ticks(),
                else => {},
            }
        }

        /// The interrupt handler's entry and exit.
        pub inline fn mark_interrupt(self: *Self, comptime entered: bool) void {
            if (launch_bench and !launch_probe) {
                const scans = &self.launch_bench_state.scans;
                if (entered) scans.enter(bench_cycles()) else scans.leave(bench_cycles());
            }
            if (!launch_probe) return;
            if (entered) self.mark_launch(.entry);
            self.launch_bench_state.probe.marks.interrupt = entered;
        }

        /// The skew limit of the launch in progress. A held launch keeps the
        /// driver's own, which is what its hold is there to exceed.
        pub inline fn launch_skew_limit_us(self: *const Self) u32 {
            if (!launch_probe or self.launch_bench_state.held != null) return enhanced_mac.timed_launch_skew_us;
            return self.launch_bench_state.probe.skew_limit_us orelse enhanced_mac.timed_launch_skew_us;
        }

        inline fn last_ticks(self: *const Self) u32 {
            return @truncate(if (self.public_clock.last) |last| @backingInt(last) else 0);
        }

        fn begin_untimed(self: *Self, command_us: u64) linksection(".iram1.esp154") void {
            const probe = &self.launch_bench_state.probe;
            const earlier: ?LaunchProbe.Untimed = if (probe.untimed) |last| if (last.result == .late) last else null else null;
            probe.untimed = .{
                .result = .fault,
                .passes = if (earlier) |pass| pass.passes + 1 else 1,
                .command_us = command_us,
                .terminal_us = probe.terminal_us,
                .terminal_from_us = probe.terminal_from_us,
                .first_ticks = if (earlier) |pass| pass.first_ticks else self.last_ticks(),
                .planned = probe.latch[0],
                .waiting = bench_cycles(),
                .latch = probe.latch,
                .ticks = 0,
                .issued = 0,
            };
        }

        inline fn end_untimed(self: *Self, result: enhanced_mac.TxCommand) void {
            const probe = &self.launch_bench_state.probe;
            const untimed = &probe.untimed.?;
            untimed.issued = bench_cycles();
            untimed.result = result;
            untimed.latch = probe.latch;
            untimed.ticks = self.last_ticks();
        }

        /// The first window start since the record was taken.
        inline fn sample_open(self: *Self) void {
            const probe = &self.launch_bench_state.probe;
            if (probe.open == null) probe.open = .{
                .interrupt = probe.marks.interrupt,
                .entry = probe.marks.at(.entry),
                .configuring = probe.configuring,
                .latch = probe.latch,
                .ticks = self.last_ticks(),
                .start = bench_cycles(),
            };
        }

        /// The first other RX start since the record was taken.
        inline fn sample_receive(self: *Self) void {
            const probe = &self.launch_bench_state.probe;
            if (probe.receive == null) probe.receive = .{
                .interrupt = probe.marks.interrupt,
                .entry = probe.marks.at(.entry),
                .start = bench_cycles(),
            };
        }

        inline fn begin_close(self: *Self, quiet: bool) void {
            const probe = &self.launch_bench_state.probe;
            probe.closing = quiet and probe.close == null;
            if (probe.closing) probe.close = .{
                .deadline_us = probe.deadline_us,
                .interrupt = probe.marks.interrupt,
                .entry = probe.marks.at(.entry),
                .begun = bench_cycles(),
            };
        }

        inline fn sample_close(self: *Self, kind: core.Read, rx_state: u3, process: u32, events: u13) void {
            const probe = &self.launch_bench_state.probe;
            if (!probe.closing) return;
            const sample: LaunchProbe.Close.Sample = .{
                .cycles = bench_cycles(),
                .ticks = self.last_ticks(),
                .rx_state = rx_state,
                .process = process,
                .events = events,
            };
            switch (kind) {
                .guard => probe.close.?.guard = sample,
                .final => {
                    probe.close.?.final = sample;
                    probe.closing = false;
                },
                else => {},
            }
        }

        /// The caller holds the driver's mask and keeps the MAC clocks on.
        /// The writes repeat the TIMER1 threshold that is already set.
        pub fn measure_costs(self: *Self) linksection(".iram1.esp154") LaunchProbe.Costs {
            var costs: LaunchProbe.Costs = undefined;
            const threshold = mac.TIME1_THRESHOLD.read();
            inline for (comptime std.enums.values(LaunchProbe.Costs.Item)) |item| {
                for (&costs.cycles[@backingInt(item)]) |*cost| {
                    fence();
                    const before = bench_cycles();
                    switch (item) {
                        .mark => self.mark_launch(.routed),
                        .mark_now1 => self.mark_launch(.now1),
                        .clock => _ = self.clock(),
                        .latch_pair => _ = self.bench_ticks(),
                        .mac_write => mac.TIME1_THRESHOLD.write(threshold),
                        .mac_write_fence => {
                            mac.TIME1_THRESHOLD.write(threshold);
                            fence();
                        },
                        .mac_read => std.mem.doNotOptimizeAway(mac.TXRX_STATUS.read()),
                    }
                    cost.* = bench_cycles() -% before;
                }
            }
            return costs;
        }

        /// Start TIMER0 and stay here until `hold_us` after its overflow, as a
        /// stall before the skew check would. Runs only when the bench asks.
        noinline fn hold_launch(self: *Self, delay0: u32, hold_us: u32) linksection(".iram1.esp154") void {
            const bench = &self.launch_bench_state;
            bench.hold_us = null;
            const entered = bench_cycles();
            while (bench_cycles() -% entered < @as(u32, bench.phase) * 10) {}
            bench.phase +%= 1;
            const before = bench_cycles();
            command(.timer0_start);
            fence();
            const started = bench_cycles();
            var held: LaunchBench.Held = .{ .start = .{ before, started } };
            launch_waits.hold(Waits{ .mac = self, .event = .deadline }, &held, delay0, hold_us);
            bench.held = held;
        }

        inline fn bench_cycles() u32 {
            return cycle_count();
        }

        /// Null when the read fails.
        inline fn bench_ticks(self: *Self) ?u64 {
            return self.read_clock_ticks() catch null;
        }

        fn record_launch(self: *Self, state: *core.State, tick: u64) linksection(".iram1.esp154") void {
            const bench = &self.launch_bench_state;
            bench.record = .{
                .outcome = state.extension().timed.outcome,
                .tick = tick,
                .delay_us = bench.delay_us,
                .held = bench.held,
                .marks = if (launch_probe) self.launch_bench_state.probe.marks else {},
            };
            bench.held = null;
            const record = &bench.record.?;
            if (record.outcome != .armed) return;
            const counts = &record.counts;
            counts.clocks[0] = self.bench_ticks() orelse return;
            for (&counts.values, counts.clocks[1..]) |*value, *clock_after| {
                value.* = variant.timer0_count();
                fence();
                clock_after.* = self.bench_ticks() orelse break;
                // The count means nothing once the overflow is near.
                if (value.* +| 2 >= record.delay_us) break;
                counts.len += 1;
            }
        }

        /// Bracket the SFD latch in raw ticks without consuming it. The caller
        /// holds the driver's mask. Null if the latch was already set at entry,
        /// did not appear in time, or a clock read failed.
        pub fn bracket_sfd_ticks(self: *Self, receive: bool, timeout_us: u32) ?TickSpan {
            return launch_waits.bracket(Waits{ .mac = self, .event = if (receive) .rx_sfd else .tx_sfd }, timeout_us);
        }

        const Waits = struct {
            mac: *Self,
            event: enum { deadline, rx_sfd, tx_sfd },

            pub inline fn cycles(_: Waits) u32 {
                return bench_cycles();
            }

            pub inline fn ticks(waits: Waits) ?u64 {
                return waits.mac.bench_ticks();
            }

            pub inline fn latched(waits: Waits) bool {
                const events: Events = @bitCast(mac.EVENT_STATUS.read().EVENT_STATUS);
                fence();
                return switch (waits.event) {
                    inline else => |event| @field(events, @tagName(event)),
                };
            }
        };

        /// Stop TIMER0 and the route. With `read_latch`, a set overflow latch
        /// means the launch task ran: STOP it in the ramp and report it.
        pub fn launch_halt(self: *Self, read_latch: bool) linksection(".iram1.esp154") bool {
            if (comptime !core.enhanced) return false;
            command(.timer0_stop);
            variant.Etm.clear();
            fence();
            const latched = (@as(Events, @bitCast(mac.EVENT_STATUS.read().EVENT_STATUS))).deadline;
            acknowledge(.{ .deadline = true });
            self.timer_mask.deadline = false;
            self.soft_due.deadline = false;
            self.update_event_enable();
            if (!read_latch or !latched) return false;
            command(.stop);
            return true;
        }

        /// Arm the radio deadline at public-clock microsecond `at` (proposal
        /// 8). A target already passed alarms at once (C6 TRM v1.2 §13.4.2);
        /// the post-arm comparison also holds the software wake.
        fn arm_deadline(self: *Self, at: u64) linksection(".iram1.esp154") void {
            if (comptime !core.enhanced) return;
            self.disarm_deadline();
            if (launch_probe) self.launch_bench_state.probe.deadline_us = at;
            const now = self.clock();
            if (self.clock_fault) return;
            const ahead: i64 = @bitCast(at -% now);
            const lead: u52 = if (ahead > 0) @truncate(@as(u64, @intCast(ahead)) *% 16) else 0;
            const target = @backingInt(self.public_clock.last.?) +% lead;
            @call(.always_inline, systimer.Alarm.set_target, .{ deadline_alarm, target });
            if (core.deadline_arm_enables_interrupt(self))
                @call(.always_inline, systimer.Alarm.set_interrupt_enabled, .{ deadline_alarm, true });
            @call(.always_inline, systimer.Alarm.set_enabled, .{ deadline_alarm, true });
            self.extended.deadline_armed = true;
            const after = self.clock();
            if (self.clock_fault) return self.disarm_deadline();
            if (@as(i64, @bitCast(after -% at)) >= 0) {
                self.deadline_due = true;
                self.update_wake();
            }
        }

        /// Work and interrupt enables off, the level cleared.
        fn disarm_deadline(self: *Self) linksection(".iram1.esp154") void {
            if (comptime !core.enhanced) return;
            @call(.always_inline, systimer.Alarm.set_enabled, .{ deadline_alarm, false });
            @call(.always_inline, systimer.Alarm.set_interrupt_enabled, .{ deadline_alarm, false });
            @call(.always_inline, systimer.Alarm.clear_interrupt, .{deadline_alarm});
            self.extended.deadline_armed = false;
            if (self.deadline_due) {
                self.deadline_due = false;
                self.update_wake();
            }
        }

        pub fn apply(self: *Self, state: *core.State, actions: []const core.Action) linksection(".iram1.esp154") void {
            if (instrumented) self.bench.trace_arm = state.arm;
            var pending_compare: ?CompareTrial = null;
            var batch: core.ActionBatch = .{ .remaining = actions };
            while (batch.next(self.clock_fault, self.clock_unpublished)) |action| switch (action.*) {
                .acquire => |mode| self.acquire(mode == .enable),
                .isolate => self.isolate(),
                .reset => {
                    if (comptime @import("../radios.zig").association_pause_selected)
                        @import("portable.zig").Radio.pause_fault_locked(state);
                    self.reset(state, if (pair_enabled) .recovery else {});
                },
                .clear => |bits| self.clear(bits),
                .clear_stale => {
                    if (instrumented) {
                        self.bench_delay(self.bench.delay_after_final_us);
                        self.sample_raw_at(.stale_clear);
                        if (self.clock_fault) continue;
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
                // With the opt-in, the ACK step has made these three writes.
                .install_own_ack_dma => if (comptime !core.enhanced) {
                    if (instrumented and self.bench.longest_ack) pad_ack(&state.outgoing_ack);
                    mac.TXDMA_ADDR.write(.{ .TXDMA_ADDR = @intFromPtr(&state.outgoing_ack) });
                },
                .fence => fence(),
                .configure_rx => |config| {
                    if (launch_probe) self.launch_bench_state.probe.configuring = bench_cycles();
                    configure_rx(config);
                    if (pair_enabled and !verify_rx(self, config)) self.startup_fault = true;
                },
                .rx_start => {
                    // A window's RX_START goes at MIDDLE (esp-openthread.md proposal 7).
                    if (pair_enabled and (self.startup_fault or
                        !self.set_pti(if (core.enhanced and state.window_arm()) .middle else .low) or
                        !self.restore_in_time()))
                    {
                        self.startup_fault = true;
                        continue;
                    }
                    self.enhanced_ack = false;
                    self.rx_started_at = self.clock();
                    if (self.clock_fault) continue;
                    if (pair_enabled) {
                        if (state.response_start_expired(self.rx_started_at)) {
                            self.coexistence.response_start_expired = true;
                            continue;
                        }
                    }
                    if (launch_probe) if (state.window_arm()) self.sample_open() else self.sample_receive();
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
                .stop => |stop| {
                    if (instrumented and self.bench.quiet_guard_start == null) {
                        self.bench_delay(self.bench.delay_before_stop_us);
                        const before = self.clock();
                        const raw = mac.EVENT_STATUS.read().EVENT_STATUS;
                        self.issue_stop(stop.issued_at);
                        const after = self.clock();
                        self.trace_raw(.stop, before, 0, 0, raw, 0, 0);
                        self.trace(.stop_command, after, mac.TX_STATUS.read().TX_STATE, mac.TXRX_STATUS.read().TX_PROC);
                    } else self.issue_stop(stop.issued_at);
                },
                .pending_bit => |pending| if (comptime !core.enhanced) {
                    if (pair_enabled and self.startup_fault) continue;
                    if (instrumented) {
                        self.bench_delay(self.bench.ack_write_delay_us);
                        if (self.clock_fault) continue;
                    }
                    mac.ACK_FRAME_PENDING_EN.modify(.{ .ACK_FRAME_PENDING_EN = @intFromBool(pending) });
                    if (instrumented) self.trace_ack_write(state, .legacy_pending);
                },
                .notify_enhanced_ack => if (comptime !core.enhanced) {
                    if (pair_enabled and self.startup_fault) continue;
                    if (instrumented) {
                        self.bench_delay(self.bench.ack_write_delay_us);
                        if (self.clock_fault) continue;
                    }
                    self.enhanced_ack = true;
                    mac.ENHANCE_ACK_CFG.write(.{ .TX_ENH_ACK_GENERATE_DONE_NOTIFY = 1 });
                    if (instrumented) self.trace_ack_write(state, .enhanced_notify);
                },
                .tx_start => |config| {
                    // esp-ieee802154-coex.md, fair time-sharing Rule 1: C and
                    // T launch at MIDDLE, kept through the chained start and
                    // W. IDF v6.1.1 uses LOW here. RX, ED and standalone CCA
                    // stay LOW.
                    if (pair_enabled and (self.startup_fault or !self.set_pti(.middle))) {
                        self.startup_fault = true;
                        continue;
                    }
                    channel(config.channel);
                    auto_ack(false, config.ack_wait_us != 0);
                    mac.TX_POWER.modify(.{ .TX_POWER = variant.power_index(config.power) });
                    assessment.configure(&mac.ED_SCAN_CFG, config.threshold, config.cca_mode);
                    mac.ED_SCAN_DURATION.modify(.{ .ED_SCAN_DURATION = @as(u24, @intCast(timing.symbols(timing.cca_us))) });
                    const ack_timeout: u16 = @intCast(timing.symbols(config.ack_wait_us));
                    mac.ACK_TIMEOUT.modify(.{ .ACK_TIMEOUT = if (instrumented)
                        self.bench.ack_timeout_symbols orelse ack_timeout
                    else
                        ack_timeout });
                    if (instrumented) {
                        const staging = state.tx_staging();
                        if (staging[0] >= 11) self.apply_filter_probe(staging);
                        self.trace_now(if (config.chained) .cca_before_launch else .tx_before_launch);
                    }
                    const inactive = if (instrumented and config.chained and self.bench.inspect_assessment)
                        self.assessment_inactive()
                    else
                        null;
                    if (bench_diagnostics) self.coexistence.diagnostics.peer_abort = .{
                        .arm = state.arm,
                        .baseline = if (config.ack_wait_us != 0) @truncate(mac.RX_ACK_ABORT_COEX_CNT.raw) else null,
                    };
                    if (instrumented and self.clock_fault) continue;
                    if (comptime core.enhanced) {
                        if (!state.launch_prepared_tx(self)) {
                            // The reducer clears the engine and reads it back.
                            state.extension().security_results.tx_refused = true;
                            continue;
                        }
                    } else command(if (config.chained) .cca_tx_start else .tx_start);
                    if (inactive) |lower| {
                        self.inspect_assessment(timing.cca_us, lower, true);
                    } else {
                        self.trace_now(if (config.chained) .cca_launch else .tx_launch);
                    }
                },
                .ed_start => |config| {
                    if (pair_enabled and (self.startup_fault or !self.set_pti(.low))) {
                        self.startup_fault = true;
                        continue;
                    }
                    channel(config.channel);
                    auto_ack(false, false);
                    assessment.configure(&mac.ED_SCAN_CFG, config.threshold, .energy);
                    mac.ED_SCAN_DURATION.modify(.{ .ED_SCAN_DURATION = @as(u24, @intCast(timing.symbols(config.duration))) });
                    const inactive = if (instrumented and self.bench.inspect_assessment)
                        self.assessment_inactive()
                    else
                        null;
                    if (comptime core.entropy_enabled) if (state.measurement.?.entropy) |*arm| {
                        arm.started = self.clock();
                    };
                    if (launch_bench) self.launch_bench_state.scans.start(self.clock(), state.measurement.?.end, config.duration);
                    if (self.clock_fault) continue;
                    command(.ed_start);
                    if (inactive) |lower| {
                        self.inspect_assessment(config.duration, lower, false);
                    } else {
                        self.trace_now(.ed_start);
                    }
                },
                .timer_stop => |timer| self.stop_timer(timer),
                .timer_arm => |timer| {
                    if (pair_enabled and (self.startup_fault or !self.restore_in_time())) {
                        self.startup_fault = true;
                        continue;
                    }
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
                    if (launch_probe and timer.timer == .terminal) self.launch_bench_state.probe.terminal_from_us = state.now;
                    self.arm_timer(timer.timer, timer.generation, target);
                },
                .pend_wake => {
                    self.wake_pending = true;
                    self.update_wake();
                },
                .deliver_wake => if (state.notification()) |notify| notify.call(notify.context),
                .publish_result => |result| {
                    if (observe_echo_windows and result == .tx_done) {
                        if (self.clock_fault) self.echo_windows.pending = null else self.echo_windows.start(state.now);
                    }
                },
                .reserve_rx, .reserve_operation, .rx_starved, .release_rx, .publish_settings => {},
                // The reducer emits it only with the opt-in.
                .timed => |timed| if (comptime !core.enhanced) unreachable else switch (timed) {
                    .launch => |call| {
                        // As `.tx_start`: C and T launch at MIDDLE (esp-ieee802154-coex.md,
                        // fair time-sharing Rule 1).
                        if (pair_enabled and (self.startup_fault or !self.set_pti(.middle))) {
                            self.startup_fault = true;
                            continue;
                        }
                        // As `.tx_start` configures it. A shared inline helper
                        // would change `.tx_start`'s code in images without the opt-in.
                        const config = call.config;
                        channel(config.channel);
                        auto_ack(false, config.ack_wait_us != 0);
                        mac.TX_POWER.modify(.{ .TX_POWER = variant.power_index(config.power) });
                        assessment.configure(&mac.ED_SCAN_CFG, config.threshold, config.cca_mode);
                        mac.ED_SCAN_DURATION.modify(.{ .ED_SCAN_DURATION = @as(u24, @intCast(timing.symbols(timing.cca_us))) });
                        const ack_timeout: u16 = @intCast(timing.symbols(config.ack_wait_us));
                        mac.ACK_TIMEOUT.modify(.{ .ACK_TIMEOUT = if (instrumented)
                            self.bench.ack_timeout_symbols orelse ack_timeout
                        else
                            ack_timeout });
                        state.run_timed_launch(self, call);
                        if (launch_bench) self.record_launch(state, call.tick);
                    },
                    .launch_disarm => {
                        self.stop_timer(.continuation);
                        variant.Etm.clear();
                    },
                    .deadline_arm => |at| self.arm_deadline(at),
                    .deadline_clear, .deadline_disarm => self.disarm_deadline(),
                },
            };
            if (self.clock_fault) return;
            if (instrumented) if (pending_compare) |trial| self.inspect_compare(trial);
            if (instrumented and self.clock_fault) return;
            if (pair_enabled and self.routed and state.requests_no_rf() and
                !self.coexistence.break_due and self.coexistence.pti & 0xf != 1 and stopped(mac.TXRX_STATUS.read()))
            {
                if (!self.set_pti(.idle)) self.startup_fault = true;
            }
        }

        fn acquire(self: *Self, enable: bool) linksection(".iram1.esp154") void {
            if (!core.acquire_allowed(self, enable)) return;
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
            irq.set_type(slot, .level);
            irq.set_priority(slot, .highest);
            @call(.always_inline, irq.map, .{ .zb_mac, slot });
            @call(.always_inline, irq.map, .{ wake.source(), slot });
            if (core.enhanced) {
                @call(.always_inline, systimer.Alarm.set_unit, .{ deadline_alarm, .unit0 });
                @call(.always_inline, systimer.Alarm.set_mode, .{ deadline_alarm, .target });
                @call(.always_inline, irq.map, .{ deadline_alarm.interrupt_source(), slot });
                if (self.extended.deadline_armed)
                    @call(.always_inline, systimer.Alarm.set_interrupt_enabled, .{ deadline_alarm, true });
            }
            self.owns_route = true;
            self.update_wake();
            @call(.always_inline, irq.enable, .{slot});
            self.routed = true;
            if (pair_enabled) {
                fence();
                if (!self.prove(.acquire_txrx_status, 0, process_bits(mac.TXRX_STATUS.read())) or
                    !self.prove_active_route() or
                    !self.prove(.acquire_event_en, 0, mac.EVENT_EN.read().EVENT_EN) or
                    !self.prove(.acquire_cpu_type, @backingInt(@TypeOf(irq.get_type(slot)).level), @backingInt(irq.get_type(slot))) or
                    !self.prove(.acquire_cpu_priority, @backingInt(@TypeOf(irq.get_priority(slot)).highest), @backingInt(irq.get_priority(slot))) or
                    !self.security_disabled() or
                    !self.restore_in_time())
                    self.startup_fault = true;
            } else {
                self.startup_fault = !stopped(mac.TXRX_STATUS.read()) or
                    irq.get_mapped_interrupt(.zb_mac) != slot or
                    irq.get_mapped_interrupt(wake.source()) != slot or !irq.is_enabled(slot) or
                    !self.security_disabled();
            }
        }

        inline fn prove_active_route(self: *Self) bool {
            const expected = @backingInt(slot);
            const zb = irq.get_mapped_interrupt(.zb_mac);
            const wake_route = irq.get_mapped_interrupt(wake.source());
            const enabled = irq.is_enabled(slot);
            return self.prove(.active_zb_route, expected, if (zb) |number| @backingInt(number) else 0) and
                self.prove(.active_wake_route, expected, if (wake_route) |number| @backingInt(number) else 0) and
                self.prove(.active_cpu_enabled, 1, @intFromBool(enabled));
        }

        // A D-phase handle may have released RF and gated the MAC bus.
        // Open only the ZB gates for readback or reset, then restore them.
        const MacClocks = struct {
            apb: u1,
            mac: u1,

            const Fields = @TypeOf(modem.CLK_CONF.read());
            const mask = @as(u32, 1) << @bitOffsetOf(Fields, "CLK_ZB_APB_EN") |
                @as(u32, 1) << @bitOffsetOf(Fields, "CLK_ZB_MAC_EN");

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

        inline fn save_proof(self: *Self, failure: coex.MacProof) void {
            if (self.coexistence.mac_proof == null) self.coexistence.mac_proof = failure;
        }

        fn isolate(self: *Self) linksection(".iram1.esp154") void {
            const gates = MacClocks.open();
            defer gates.restore();
            if (MacClocks.available()) mac.EVENT_EN.write(.{ .EVENT_EN = 0 });
            self.wake_pending = false;
            self.soft_due = .{};
            if (!self.owns_route) return;
            irq.disable(slot);
            if (irq.get_mapped_interrupt(.zb_mac) == slot)
                @call(.always_inline, irq.map, .{ .zb_mac, null });
            if (irq.get_mapped_interrupt(wake.source()) == slot) {
                self.update_wake();
                @call(.always_inline, irq.map, .{ wake.source(), null });
            }
            if (core.enhanced) {
                @call(.always_inline, systimer.Alarm.set_interrupt_enabled, .{ deadline_alarm, false });
                if (irq.get_mapped_interrupt(deadline_alarm.interrupt_source()) == slot)
                    @call(.always_inline, irq.map, .{ deadline_alarm.interrupt_source(), null });
            }
            // Keep the claim only for hardware that can still need a retry
            // by reset and isolation in this masked transaction.
            fence();
            self.owns_route = irq.is_enabled(slot) or irq.get_mapped_interrupt(.zb_mac) == slot or
                irq.get_mapped_interrupt(wake.source()) == slot or
                (core.enhanced and irq.get_mapped_interrupt(deadline_alarm.interrupt_source()) == slot);
        }

        pub fn isolation_verified(self: *Self) linksection(".iram1.esp154") bool {
            const gates = MacClocks.open();
            defer gates.restore();
            fence();
            const route_live = !MacClocks.available() or mac.EVENT_EN.read().EVENT_EN != 0 or irq.is_enabled(slot) or
                irq.get_mapped_interrupt(.zb_mac) != null or irq.get_mapped_interrupt(wake.source()) != null;
            const pending = irq.Status.init();
            self.routed = route_live or irq.is_pending(slot) or pending.is_set(.zb_mac) or pending.is_set(wake.source()) or
                (core.enhanced and (irq.get_mapped_interrupt(deadline_alarm.interrupt_source()) != null or
                    pending.is_set(deadline_alarm.interrupt_source()) or
                    microzig.chip.peripherals.SYSTIMER.INT_ENA.raw & (@as(u32, 1) << @backingInt(deadline_alarm)) != 0));
            if (pair_enabled and self.routed) {
                if (bench_diagnostics) {
                    const flags: packed struct(u8) {
                        mac_gates_off: bool,
                        events_enabled: bool,
                        slot_enabled: bool,
                        slot_pending: bool,
                        mac_mapped: bool,
                        mac_pending: bool,
                        wake_mapped: bool,
                        wake_pending: bool,
                    } = .{
                        .mac_gates_off = !MacClocks.available(),
                        .events_enabled = MacClocks.available() and mac.EVENT_EN.read().EVENT_EN != 0,
                        .slot_enabled = irq.is_enabled(slot),
                        .slot_pending = irq.is_pending(slot),
                        .mac_mapped = irq.get_mapped_interrupt(.zb_mac) != null,
                        .mac_pending = pending.is_set(.zb_mac),
                        .wake_mapped = irq.get_mapped_interrupt(wake.source()) != null,
                        .wake_pending = pending.is_set(wake.source()),
                    };
                    self.coexistence.diagnostics.isolate_fault = @bitCast(flags);
                }
                if (park_route_fault(wake.source(), true)) |failure| self.save_proof(failure);
            }
            return !self.routed;
        }

        pub fn pair_reset(self: *Self, state: *core.State, cold: bool) core.PairReset {
            if (state.quarantined) return .unverified;
            state.begin_pair_reset();
            self.reset(state, if (cold) .cold else .parked);
            return state.finish_pair_reset(self);
        }

        fn reset(self: *Self, state: *core.State, mode: ResetMode) linksection(".iram1.esp154") void {
            if (pair_enabled) {
                self.coexistence.break_due = false;
            }
            const gates = MacClocks.open();
            defer gates.restore();
            if (!MacClocks.available()) {
                if (pair_enabled) _ = self.prove(.mac_clocks, MacClocks.mask, modem.CLK_CONF.raw & MacClocks.mask);
                return state.reset_result(false);
            }
            if (bench_diagnostics and state.fault_record_full() and self.coexistence.diagnostics.timeout_hardware == null) {
                const p = microzig.chip.peripherals;
                self.coexistence.diagnostics.timeout_hardware = .{
                    .mac = self.coexistence.diagnostics.mac_sample,
                    .dma = .{ mac.RXDMA_ADDR.raw, mac.TXDMA_ADDR.raw },
                    .m4_mode = p.TEE.M4_MODE_CTRL.read().M4_MODE,
                    .hp_apm = p.HP_APM.FUNC_CTRL.raw,
                    // The H2 has no LP_APM0.
                    .lp_apm0 = if (variant.is_h2) 0 else p.LP_APM0.FUNC_CTRL.raw,
                    .lp_apm = p.LP_APM.FUNC_CTRL.raw,
                };
            }
            if (instrumented and variant.is_h2 and self.bench.diagnose) self.sample_h2_dma_fault();
            if (instrumented) self.trace(.reset, self.public_clock.now_us, mac.TX_STATUS.read().TX_STATE, mac.TXRX_STATUS.read().TX_PROC);
            // IDF modem_clock_module_mac_reset. A failed assertion, process
            // check or isolation readback quarantines DMA.
            if (pair_enabled) {
                if (mode != .recovery) {
                    if (mode == .cold) {
                        if (prepare_cold_park(wake.source())) |failure| {
                            self.save_proof(failure);
                            return state.reset_result(false);
                        }
                    }
                    if (!self.park_retired() or !self.restore_in_time()) return state.reset_result(false);
                } else _ = self.capture_park_evidence();
                if (mode != .recovery) self.sample_coex_counters();
            }
            modem.MODEM_RST_CONF.modify(.{ .RST_ZBMAC = 1 });
            fence();
            const asserted = modem.MODEM_RST_CONF.read().RST_ZBMAC != 0;
            modem.MODEM_RST_CONF.modify(.{ .RST_ZBMAC = 0 });
            fence();
            if (pair_enabled) {
                if (!self.prove(.reset_assert, 1, @intFromBool(asserted)) or
                    !self.prove(.reset_release, 0, modem.MODEM_RST_CONF.read().RST_ZBMAC))
                    return state.reset_result(false);
            }
            self.isolate();
            const isolated = self.isolation_verified();
            const released = modem.MODEM_RST_CONF.read().RST_ZBMAC == 0;
            const status = mac.TXRX_STATUS.read();
            const idle = if (pair_enabled) self.prove(.park_txrx_status, 0, process_bits(status)) else stopped(status);
            const genuine = asserted and released and idle and isolated and !(instrumented and self.bench.force_reset_unverified) and
                (!pair_enabled or self.restore_in_time());
            const injected = admission_bench and self.bench_reset_failure;
            // The quarantine bench's verdict counts only a failure this
            // injection decided, not a genuine reset fault.
            if (comptime admission_bench and @hasDecl(@import("root"), "esp_coex_expected_fatal")) {
                if (injected and genuine) @import("root").esp_coex_fault_reached = true;
            }
            const verified = genuine and !injected;
            if (instrumented) self.trace_now(if (verified) .reset_verified else .reset_unverified);
            state.reset_result(verified);
            if (pair_enabled and asserted and released) {
                self.coexistence.raw_counters = read_coex_counters();
            }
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
            if (launch_probe) self.begin_close(quiet);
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
            if (bench_hide_tx and self.bench_hide_tx_end) {
                const hidden = raw & hidden_tx_events;
                acknowledge(@bitCast(hidden));
                raw &= ~hidden;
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

        fn inspect_assessment(self: *Self, duration_us: u32, inactive: u64, chained: bool) linksection(".iram1.esp154") void {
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

        pub fn reached(self: *Self, target: u64) linksection(".iram1.esp154") bool {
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
            if (core.clear_drops_wake(self, bits)) self.wake_pending = false;
            if (bits.deadline) self.soft_due.deadline = false;
            if (bits.watchdog) self.soft_due.watchdog = false;
            if (bits.wake or bits.deadline or bits.watchdog) self.update_wake();
        }

        noinline fn update_wake(self: *Self) linksection(".iram1.esp154") void {
            const owned = self.owns_route and irq.get_mapped_interrupt(wake.source()) == slot;
            const pending = self.wake_pending or self.soft_due.deadline or self.soft_due.watchdog;
            core.write_owned_wake(wake, owned, if (comptime core.enhanced) pending or self.deadline_due else pending);
        }

        inline fn update_event_enable(self: *Self) void {
            var raw = @as(u13, @bitCast(self.arm_mask)) | @as(u13, @bitCast(self.timer_mask));
            if (instrumented) {
                raw &= ~@as(u13, @bitCast(Events.encode(self.bench.suppress)));
                raw = event_register.mask_retained_ack(raw, self.bench.retained_own_ack);
            }
            if (bench_hide_tx and self.bench_hide_tx_end) raw &= ~hidden_tx_events;
            mac.EVENT_EN.write(.{ .EVENT_EN = raw });
            const rx_mask = event_register.rx_abort_reasons(self.arm_mask.rx_abort);
            mac.RX_ABORT_INTR_CTRL.write(.{ .RX_ABORT_INTR_CTRL = rx_mask });
            mac.TX_ABORT_INTERRUPT_CONTROL.write(.{ .TX_ABORT_INTERRUPT_CONTROL = if (self.arm_mask.tx_abort) 0x7fff_ffff else 0 });
            if (pair_enabled and self.routed) {
                fence();
                if (!self.prove(.arm_event_en, raw, mac.EVENT_EN.read().EVENT_EN) or
                    !self.prove(.arm_rx_abort_intr_ctrl, rx_mask, mac.RX_ABORT_INTR_CTRL.read().RX_ABORT_INTR_CTRL) or
                    !self.prove(.arm_tx_abort_interrupt_control, if (self.arm_mask.tx_abort) 0x7fff_ffff else 0, mac.TX_ABORT_INTERRUPT_CONTROL.read().TX_ABORT_INTERRUPT_CONTROL) or
                    !self.prove_active_route() or !self.restore_in_time())
                    self.startup_fault = true;
            }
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
            if (launch_probe and !first) self.launch_bench_state.probe.terminal_us = target;
            self.timer_generation[@backingInt(timer)] = generation;
            const now = self.clock();
            if (self.clock_fault) return;
            const delta = timing.compare_us(now, target) orelse {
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
            if (self.clock_fault or (pair_enabled and self.startup_fault)) return;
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

/// The image root starts the counter.
inline fn cycle_count() u32 {
    return microzig.cpu.csr.mpccr.read_raw();
}

/// SYSTIMER unit 0, noting when each of its latches is taken.
const ProbedCounter = struct {
    latch: *[2]u32,

    const Counter = systimer.Counter(.unit0);

    pub inline fn request(self: ProbedCounter) void {
        self.latch[0] = cycle_count();
        (Counter{}).request();
    }

    pub inline fn wait_valid(self: ProbedCounter, comptime limit: u32) bool {
        const valid = (Counter{}).wait_valid(limit);
        self.latch[1] = cycle_count();
        return valid;
    }

    pub inline fn snapshot(_: ProbedCounter, comptime limit: u32) ?u52 {
        return (Counter{}).snapshot(limit);
    }
};

inline fn command(opcode: Opcode) void {
    fence();
    mac.COMMAND.write(.{ .OPCODE = opcode });
}

inline fn acknowledge(events: Events) void {
    const raw: u13 = @bitCast(events);
    if (raw != 0) mac.EVENT_STATUS.write(.{ .EVENT_STATUS = raw });
}

inline fn channel_hop(ch: u8) u7 {
    return @intCast((ch - 11) * 5 + 3);
}

inline fn channel(ch: u8) void {
    mac.CHANNEL.modify(.{ .HOP = channel_hop(ch) });
}

inline fn auto_ack(tx: bool, rx: bool) void {
    mac.CTRL_CFG.modify(.{
        .HW_AUTO_ACK_TX_EN = @intFromBool(tx),
        .HW_ENHANCE_ACK_TX_EN = @intFromBool(tx),
        .HW_AUTO_ACK_RX_EN = @intFromBool(rx),
    });
}

const RxConfig = @FieldType(core.Action, "configure_rx");
const RxControl = @import("portable_rx_control.zig").Control;

inline fn configure_rx(config: RxConfig) void {
    const filter = config.filter;
    channel(config.channel);
    mac.TX_POWER.modify(.{ .TX_POWER = variant.power_index(config.ack_power) });
    mac.INF0_PAN_ID.modify(.{ .MAC_INF0_PAN_ID = filter.pan });
    mac.INF0_SHORT_ADDR.modify(.{ .MAC_INF0_SHORT_ADDR = filter.short });
    mac.INF0_EXTEND_ADDR0.write(.{ .MAC_INF0_EXTEND_ADDR0 = std.mem.readInt(u32, filter.extended[0..4], .little) });
    mac.INF0_EXTEND_ADDR1.write(.{ .MAC_INF0_EXTEND_ADDR1 = std.mem.readInt(u32, filter.extended[4..8], .little) });
    mac.ACK_FRAME_PENDING_EN.modify(.{ .ACK_FRAME_PENDING_EN = 0 });
    mac.CTRL_CFG.modify(rx_control(config));
}

inline fn rx_control(config: RxConfig) RxControl {
    return .init(variant.is_h2, config.auto_ack, config.filter);
}

inline fn verify_rx(executor: anytype, config: RxConfig) bool {
    const filter = config.filter;
    const ctrl = rx_control(config);
    const Fields = @TypeOf(mac.CTRL_CFG.read());
    var mask: Fields = @bitCast(@as(u32, 0));
    var expected = mask;
    inline for (@typeInfo(@TypeOf(ctrl)).@"struct".field_names) |field| {
        @field(mask, field) = ~@as(@FieldType(Fields, field), 0);
        @field(expected, field) = @field(ctrl, field);
    }
    fence();
    return executor.prove(.rx_channel, channel_hop(config.channel), mac.CHANNEL.read().HOP) and
        executor.prove(.rx_ack_power, variant.power_index(config.ack_power), mac.TX_POWER.read().TX_POWER) and
        executor.prove(.rx_pan, filter.pan, mac.INF0_PAN_ID.read().MAC_INF0_PAN_ID) and
        executor.prove(.rx_short, filter.short, mac.INF0_SHORT_ADDR.read().MAC_INF0_SHORT_ADDR) and
        executor.prove(.rx_extended_lo, std.mem.readInt(u32, filter.extended[0..4], .little), mac.INF0_EXTEND_ADDR0.read().MAC_INF0_EXTEND_ADDR0) and
        executor.prove(.rx_extended_hi, std.mem.readInt(u32, filter.extended[4..8], .little), mac.INF0_EXTEND_ADDR1.read().MAC_INF0_EXTEND_ADDR1) and
        executor.prove(.rx_ack_pending, 0, mac.ACK_FRAME_PENDING_EN.read().ACK_FRAME_PENDING_EN) and
        executor.prove(.rx_control, @bitCast(expected), mac.CTRL_CFG.raw & @as(u32, @bitCast(mask)));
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

const transaction = @import("../coex_reset_transaction.zig");

const ParkSample = struct {
    process: u32,
    events: u13,

    fn quiet(self: ParkSample) bool {
        return stopped(@bitCast(self.process)) and self.events == 0;
    }
};

inline fn park_sample() ParkSample {
    fence();
    return .{
        .process = @bitCast(mac.TXRX_STATUS.read()),
        .events = mac.EVENT_STATUS.read().EVENT_STATUS,
    };
}

fn process_bits(status: @TypeOf(mac.TXRX_STATUS.read())) u32 {
    const Fields = @TypeOf(status);
    const mask = @as(u32, 1) << @bitOffsetOf(Fields, "RX_PROC") |
        @as(u32, 1) << @bitOffsetOf(Fields, "TX_PROC") |
        @as(u32, 1) << @bitOffsetOf(Fields, "ED_PROC") |
        @as(u32, 1) << @bitOffsetOf(Fields, "ED_TRIGGER_TX_PROC");
    return @as(u32, @bitCast(status)) & mask;
}

const ColdMac = struct {
    wake_source: ?irq.Source,
    fault: ?coex.MacProof = null,

    pub inline fn idle(self: *ColdMac) bool {
        self.fault = park_route_fault(self.wake_source, false) orelse park_sample_fault();
        return self.fault == null;
    }

    pub inline fn mask_events(_: *ColdMac) void {
        mac.EVENT_EN.write(.{ .EVENT_EN = 0 });
        fence();
    }
};

pub fn prepare_cold_park(wake_source: ?irq.Source) linksection(".iram1.esp154") ?coex.MacProof {
    var cold: ColdMac = .{ .wake_source = wake_source };
    _ = transaction.mask_cold_mac(&cold);
    return cold.fault;
}

// Only the caller may open the ZB clock gates, including for a disabled
// handle. There is no software wake route to retire without a live handle.
pub fn unowned_park_fault() linksection(".iram1.esp154") ?coex.MacProof {
    return park_route_fault(null, true) orelse park_sample_fault();
}

fn park_route_fault(wake_source: ?irq.Source, check_event_en: bool) ?coex.MacProof {
    const clocks = modem.CLK_CONF.read();
    if (clocks.CLK_ZB_APB_EN == 0 or clocks.CLK_ZB_MAC_EN == 0) {
        const actual = @as(u2, clocks.CLK_ZB_APB_EN) << 1 | clocks.CLK_ZB_MAC_EN;
        return .{ .check = .mac_clocks, .expected = 3, .actual = actual };
    }
    if (check_event_en) {
        const event_en = mac.EVENT_EN.read().EVENT_EN;
        if (event_en != 0) return .{ .check = .park_event_en, .expected = 0, .actual = event_en };
    }
    if (irq.is_enabled(slot)) return .{ .check = .park_cpu_enabled, .expected = 0, .actual = 1 };
    if (irq.is_pending(slot)) return .{ .check = .park_cpu_pending, .expected = 0, .actual = 1 };
    if (irq.get_mapped_interrupt(.zb_mac)) |mapped|
        return .{ .check = .park_zb_route, .expected = 0, .actual = @backingInt(mapped) };
    const status = irq.Status.init();
    if (check_event_en and status.is_set(.zb_mac)) return .{ .check = .park_zb_pending, .expected = 0, .actual = 1 };
    if (wake_source) |source| {
        if (irq.get_mapped_interrupt(source)) |mapped|
            return .{ .check = .park_wake_route, .expected = 0, .actual = @backingInt(mapped) };
        if (status.is_set(source)) return .{ .check = .park_wake_pending, .expected = 0, .actual = 1 };
    }
    return null;
}

fn park_sample_fault() linksection(".iram1.esp154") ?coex.MacProof {
    const sample = park_sample();
    const process = process_bits(@bitCast(sample.process));
    if (process != 0) return .{ .check = .park_txrx_status, .expected = 0, .actual = process };
    if (sample.events != 0) return .{ .check = .park_event_status, .expected = 0, .actual = sample.events };
    return null;
}

const bench_root = @import("root");
const bench_shared_reset = pair_enabled and @hasDecl(bench_root, "esp_ieee802154_shared_reset_bench") and bench_root.esp_ieee802154_shared_reset_bench;
/// Fault record bench (root decl `esp_ieee802154_fault_record_inject`): while
/// `bench_hide_tx_end` is set, TX_DONE and TX_ABORT stay unrouted and are
/// acknowledged unseen, so a TX ends only at its terminal watchdog. The raw
/// read still notes the latches, as the record's raw words must.
pub const bench_hide_tx = pair_enabled and @hasDecl(bench_root, "esp_ieee802154_fault_record_inject") and bench_root.esp_ieee802154_fault_record_inject;
const hidden_tx_events: u13 = @bitCast(Events{ .tx_end = true, .tx_abort = true });
