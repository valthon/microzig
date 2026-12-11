//! Use bench_turnaround with -Dcoex_154_peer=true and select peer mode.
//! The Wi-Fi AP supplies DHCP and echoes UDP port 7 at 192.168.4.1.
//! Build the BLE peer with -Dcoex_ble_echo=true.
const std = @import("std");
const coex_bench = @import("coex_bench.zig");
const coex_control = @import("coex_control.zig");
const bench = @import("ieee802154_bench.zig");
const microzig = bench.microzig;
const hal = bench.hal;
const radio = hal.radio;
const portable = radio.ieee802154_portable;
const options = @import("pair_options");
const Wifi = @import("coex_ieee802154_wifi.zig");
const Ble = @import("coex_ieee802154_ble.zig");
const peer = if (options.wifi) Wifi else Ble;
const qualification = @import("coex_qualification.zig");
const peer_154 = options.ieee802154_peer orelse 3;
const triple = options.wifi and options.ble;
const use_peer = options.use_wifi or options.use_ble;

// Keep compiler safety checks in Debug without a flash-backed panic logger.
// The quarantine stimulus passes only through the HAL's named fail-stop, so
// that build hands panic messages to the RAM-safe fail-stop reporter.
pub const panic = if (quarantine_bench) QuarantinePanic else std.debug.no_panic;

const QuarantinePanic = struct {
    const none = std.debug.no_panic;
    pub const call = portable.Radio.bench_report_panic;
    pub const sentinelMismatch = none.sentinelMismatch;
    pub const unwrapError = none.unwrapError;
    pub const outOfBounds = none.outOfBounds;
    pub const startGreaterThanEnd = none.startGreaterThanEnd;
    pub const inactiveUnionField = none.inactiveUnionField;
    pub const sliceCastLenRemainder = none.sliceCastLenRemainder;
    pub const reachedUnreachable = none.reachedUnreachable;
    pub const unwrapNull = none.unwrapNull;
    pub const castToNull = none.castToNull;
    pub const incorrectAlignment = none.incorrectAlignment;
    pub const invalidErrorCode = none.invalidErrorCode;
    pub const unexpectedErrorCode = none.unexpectedErrorCode;
    pub const integerOutOfBounds = none.integerOutOfBounds;
    pub const integerOverflow = none.integerOverflow;
    pub const shlOverflow = none.shlOverflow;
    pub const shrOverflow = none.shrOverflow;
    pub const divideByZero = none.divideByZero;
    pub const exactDivisionRemainder = none.exactDivisionRemainder;
    pub const integerPartOutOfBounds = none.integerPartOutOfBounds;
    pub const corruptSwitch = none.corruptSwitch;
    pub const shiftRhsTooBig = none.shiftRhsTooBig;
    pub const invalidEnumValue = none.invalidEnumValue;
    pub const forLenMismatch = none.forLenMismatch;
    pub const copyLenMismatch = none.copyLenMismatch;
    pub const memcpyAlias = none.memcpyAlias;
    pub const noreturnReturned = none.noreturnReturned;
    pub const loadUninstantiableType = none.loadUninstantiableType;
};

pub const std_options = microzig.std_options(.{ .logFn = coex_bench.log });
pub const esp_ieee802154_portable: radio.Portable802154 = .{ .wake = .cpu_interrupt_1 };
pub const microzig_options: microzig.Options = .{
    .cpu = .{ .interrupt_stack = .{ .enable = true, .size = 8192 } },
    .interrupts = .{
        .Exception = .{ .c = trap_handler },
        .interrupt28 = if (options.ble) radio.bluetooth.interrupt_handler else null,
        .interrupt29 = portable.interrupt_handler,
        .interrupt30 = radio.interrupt_handler,
        .interrupt31 = hal.rtos.interrupt_handler,
    },
    .hal = .{
        .usb_serial_jtag_log_hold_size = 0,
        .rtos = .{ .enable = true, .priority_bits = 5, .preempt_same_priority_tasks_on_tick = true },
        .radio = .{
            .radios = .{ .wifi = options.wifi, .ble = options.ble, .ieee802154 = true },
            .wifi = if (options.use_wifi) .{ .on_packet_received = Wifi.receive, .on_event = Wifi.on_event } else .{},
        },
    },
};

comptime {
    if (options.use_wifi) _ = Wifi.exports;
    _ = microzig.export_startup();
}

const clock_config: hal.clocks.Config = .init_comptime(160_000_000);

pub fn init() void {
    paint_main_stack();
    hal.init_sequence(clock_config);
}

const debug_wifi = options.debug_build and options.wifi;
const use_local_heap = !debug_wifi and !triple;
const local_stack_reserve = 24 * 1024;
const minimum_stack_headroom = 2 * 1024;
const stack_paint: u32 = 0x8ab6_e529;
extern var microzig_heap_start: u8;
var stack_painted_to: usize = 0;

fn stack_bottom() usize {
    const static_end = @intFromPtr(&microzig_heap_start);
    const top = @intFromPtr(microzig.utilities.end_of_stack);
    return if (use_local_heap) @max(static_end, top -| local_stack_reserve) else static_end;
}

noinline fn paint_main_stack() void {
    const cs = microzig.interrupt.enter_critical_section();
    defer cs.leave();
    const bottom = stack_bottom();
    // RISC-V frames have no red zone. Sample after the prologue and paint
    // strictly below sp, with interrupts masked until the stores finish.
    const sp = asm volatile ("mv %[sp], sp"
        : [sp] "=r" (-> usize),
        :
        : .{ .memory = true });
    var address = bottom;
    while (address < sp) : (address += @sizeOf(u32)) {
        const word: *volatile u32 = @ptrFromInt(address);
        word.* = stack_paint;
    }
    stack_painted_to = @max(bottom, sp);
}

noinline fn report_main_stack() bool {
    const bottom = stack_bottom();
    const total = @intFromPtr(microzig.utilities.end_of_stack) - bottom;
    if (stack_painted_to == 0) {
        std.log.err("COEX main_stack high_water_bytes=unavailable total_bytes={d}", .{total});
        return false;
    }
    var address = bottom;
    while (address < stack_painted_to) : (address += @sizeOf(u32)) {
        const word: *const volatile u32 = @ptrFromInt(address);
        if (word.* != stack_paint) break;
    }
    const untouched = address - bottom;
    std.log.info("COEX main_stack high_water_bytes={d} total_bytes={d} untouched_bytes={d}", .{
        total - untouched, total, untouched,
    });
    return untouched >= minimum_stack_headroom;
}

// A Debug build links Debug helpers into RAM. It only checks the link, since
// it does not fit the app partition, so its three-radio heap gives up 1 KiB
// to keep the boot stack.
const triple_storage = if (options.compact_debug) 109 * 1024 else 110 * 1024;
var shared_storage: [if (debug_wifi) 104 * 1024 else if (triple) triple_storage else 112 * 1024]u8 align(16) = undefined;
var shared_heap: radio.SharedHeap = undefined;
var local_heap: microzig.Allocator = undefined;
var device: portable.Radio = .{};

const register_bench = std.mem.eql(u8, options.suite, "bench_coex_register_ownership");
const admission_bench = std.mem.eql(u8, options.suite, "bench_coex_startup_admission");
pub const esp_ieee802154_coex_bench = {};
pub const esp_coex_fault = if (@hasDecl(options, "fault")) options.fault else .off;
const quarantine_bench = admission_bench and options.admission_quarantine;
pub const esp_coex_expected_fatal: ?[]const u8 = if (esp_coex_fault == .live)
    "shared radio vote enable lock timed out"
else if (esp_coex_fault == .join)
    "common release timer worker join timed out"
else if (esp_coex_fault == .readback)
    "common release clock readback mismatch"
else if (quarantine_bench)
    "shared radio 802.15.4 startup reset readback failed"
else
    null;
pub var esp_coex_fault_armed = false;
pub var esp_coex_fault_reached = false;
pub const esp_ieee802154_echo_windows = !esp_ieee802154_shared_reset_bench and !admission_bench;
pub const esp_ieee802154_register_bench = register_bench;
pub const esp_ieee802154_admission_bench = admission_bench;
pub const esp_ieee802154_shared_reset_bench = std.mem.eql(u8, options.suite, "bench_coex_shared_reset");
pub const ble_observation: microzig.drivers.base.HCI_Transport.Observation = if (options.ble) .writes else .none;

pub fn main() void {
    coex_bench.capture_start(options.suite, options.run);
    if (esp_coex_fault != .off) {
        run_fault_bench() catch |err| std.log.err("FAIL {t}", .{err});
        return;
    }
    if (register_bench) std.log.info("COEX register ownership public_temperature={}", .{options.public_temperature});
    if (admission_bench and (options.post_claim_failure or options.admission_quarantine)) {
        std.log.info("COEX admission stimulus={s}", .{if (options.post_claim_failure) "postclaim" else "fail-stop"});
    }
    const failure = finish(run());
    const stack_ok = report_main_stack();
    if (failure) |reason| {
        report_failed(reason);
    } else if (!stack_ok) {
        report_failed("MainStackHeadroom");
    } else {
        std.log.info("SELFTEST {s} DONE run={d}", .{ options.suite, options.run });
    }
}

// Keep the failure diagnostics' frame off the stack during radio startup
// and scoring.
noinline fn finish(result: anyerror!void) ?[]const u8 {
    const trace_result: TraceDeliveryError!void = if (esp_ieee802154_shared_reset_bench and triple) report_reset_traces(false) else {};
    trace_result catch |err| std.log.err("COEX BLE park trace delivery reason={t}", .{err});
    if (result) |_| {} else |_| report_remaining_peer_evidence();
    report_remaining_network_evidence();
    report_characterization();
    result catch |err| {
        qualification.report_failure(err);
        bench.report_failure(options.suite, &device, false);
        const diag = device.coex_diagnostics();
        report_peer_expiry(diag);
        const crc = bench.Driver.probe_diagnostics.crc_reject_counts(&device);
        std.log.err("COEX crc_rejects data={d} peer_ack={d}", .{ crc.data, crc.peer_ack });
        if (diag.settlement_fault) |sample| std.log.err("COEX settlement_fault phase={t} mode={t} close={?} arm={d} process={x} events={x} rx={x}/{d} tx={x}/{d} rx_ack_coex_delta={?}", .{
            sample.phase,  sample.mode,      sample.close,  sample.arm,       sample.mac[0],      sample.mac[1],
            sample.mac[2], sample.rx_reason, sample.mac[3], sample.tx_reason, sample.abort_delta,
        });
        std.log.err("COEX fault recovery={d} park_process={x} park_events={x}", .{
            diag.recovery_fault, diag.park_process, diag.park_packet_latches,
        });
        std.log.err("COEX fault isolation=0x{x} mac_process=0x{x} mac_events=0x{x} rx_status=0x{x} tx_status=0x{x}", .{
            diag.isolate_fault, diag.mac_sample[0], diag.mac_sample[1], diag.mac_sample[2], diag.mac_sample[3],
        });
        if (diag.timeout) |timeout| report_timeout(timeout);
        if (diag.park_timeout) |timeout| report_timeout(timeout);
        if (diag.stop_timeout) |stop| std.log.err("COEX STOP inactive_verified={} command_late={} within_cutoff={}", .{
            stop.inactive_verified, stop.command_late, stop.within_cutoff,
        });
        if (diag.timeout_hardware) |hardware| std.log.err("COEX timeout TXRX_STATUS=0x{x} EVENT_STATUS=0x{x} RX_STATUS=0x{x} TX_STATUS=0x{x} RXDMA=0x{x} TXDMA=0x{x} TEE.M4_MODE={d} APM HP/LP0/LP={x}/{x}/{x}", .{
            hardware.mac[0],  hardware.mac[1], hardware.mac[2],  hardware.mac[3], hardware.dma[0], hardware.dma[1],
            hardware.m4_mode, hardware.hp_apm, hardware.lp_apm0, hardware.lp_apm,
        });
        if (device.coex_mac_proof()) |proof| std.log.err("COEX MAC check={t} expected=0x{x} actual=0x{x}", .{
            proof.check, proof.expected, proof.actual,
        });
        return @errorName(err);
    };
    trace_result catch |err| return @errorName(err);
    if (scoring_error) |err| {
        qualification.report_failure(err);
        return @errorName(err);
    }
    report_peer_expiry(device.coex_diagnostics());
    return null;
}

const Diagnostics = @TypeOf(device.coex_diagnostics());

noinline fn report_timeout(timeout: @typeInfo(@FieldType(Diagnostics, "timeout")).optional.child) void {
    std.log.err("COEX timeout site={t} phase={t} role={?t} arm={d} now_us={d} target_us={d}", .{
        timeout.site, timeout.phase, timeout.role, timeout.arm, timeout.now, timeout.target,
    });
}

fn report_peer_expiry(diag: @TypeOf(device.coex_diagnostics())) void {
    if (diag.first_peer_expiry) |expiry| std.log.info(
        "COEX peer_expiry count={d} arm={d} now_us={d} target_us={d} process=0x{x} events=0x{x} rx=0x{x} tx=0x{x} pti=0x{x} ack_timeout_symbols={d} rx_ack_coex_delta={?}",
        .{ diag.peer_expiries, expiry.arm, expiry.now, expiry.target, expiry.mac[0], expiry.mac[1], expiry.mac[2], expiry.mac[3], expiry.pti, expiry.ack_timeout, expiry.abort_delta },
    );
}

fn report_failed(reason: []const u8) void {
    std.log.err("SELFTEST {s} FAIL run={d} error={s}", .{ options.suite, options.run, reason });
}

fn trap_handler(frame: *microzig.cpu.TrapFrame) linksection(".ram_text") callconv(.c) void {
    if (esp_coex_fault != .off) portable.Radio.bench_unexpected_trap();
    const csr = microzig.cpu.csr;
    const cause = csr.mcause.read_raw();
    const pc = csr.mepc.read_raw();
    const value = csr.mtval.read_raw();
    microzig.cpu.prepare_panic();
    const reason = if (std.enums.fromInt(microzig.cpu.Exception, cause)) |exception| @tagName(exception) else "Unknown";
    std.log.err("COEX step=trap_handler reason={s} mcause=0x{x} mepc=0x{x} mtval=0x{x} ra=0x{x}", .{
        reason, cause, pc, value, frame.ra,
    });
    if (esp_ieee802154_shared_reset_bench and triple) report_reset_traces(true) catch |err|
        std.log.err("COEX BLE park trace delivery reason={t}", .{err});
    report_characterization();
    _ = report_main_stack();
    report_failed(reason);
    while (true) microzig.cpu.wfi();
}

fn check(name: []const u8, ok: bool) error{CheckFailed}!void {
    errdefer qualification.mark_failure(@src().fn_name);
    bench.check(options.suite, name, ok, "run={d} direction=local seq=0", .{options.run});
    if (!ok) return error.CheckFailed;
}

fn run_fault_bench() !void {
    shared_heap = try .init(&shared_storage);
    try radio.attach_shared_heap(&shared_heap);
    if (esp_coex_fault == .live) {
        const allocator = shared_heap.heap.allocator();
        try Wifi.start(allocator);
        try Ble.start(allocator);
        try device.init(allocator);
        const link = device.ieee802154_radio();
        try link.enable();
        try link.receive(bench.channel);
        portable.Radio.bench_fail_live_vote();
        return error.ExpectedPanic;
    }
    try radio.init(.failing);
    esp_coex_fault_armed = true;
    try radio.deinit();
    return error.ExpectedPanic;
}

fn run() !void {
    errdefer qualification.mark_failure(@src().fn_name);
    if (options.run == 0 or !(options.use_ieee802154 or use_peer)) return error.InvalidRunTag;
    try validate_inputs();
    if (comptime triple and !esp_ieee802154_shared_reset_bench) return run_triple();
    if (admission_bench) {
        try check("preclaim_failure", if (peer.start(.failing)) |_| false else |err| err == error.SharedHeapNotAttached);
        qualification.clear_failure();
    }
    shared_heap = try .init(&shared_storage);
    try radio.attach_shared_heap(&shared_heap);
    const allocator = if (use_local_heap) local: {
        const heap: [*]u8 = @ptrCast(&microzig_heap_start);
        local_heap = try .init_with_buffer(heap[0 .. stack_bottom() - @intFromPtr(heap)]);
        break :local local_heap.allocator();
    } else shared_heap.heap.allocator();
    if (esp_ieee802154_shared_reset_bench) return bench_late_ack(allocator);
    if (register_bench and options.public_temperature) try hal.temperature.init();
    if (options.post_claim_failure) return failed_ble_start(allocator);
    if (admission_bench and options.admission_quarantine) return fail_stop_admission(allocator);
    if (register_bench) {
        try pre_init_rollback(allocator);
        try report_register_trace(.pre_init_rollback, 0);
        try register_fresh_acquire(allocator, 0);
        try portable.Radio.shared_reset(allocator);
        const bt = microzig.chip.peripherals.MODEM_SYSCON.CLK_CONF1.read();
        const arbiter = microzig.chip.peripherals.MODEM_LPCON.CLK_CONF.read();
        try check("standalone_reset_clock_release", bt.CLK_BT_APB_EN == 0 and bt.CLK_BT_EN == 0 and arbiter.CLK_COEX_EN == 0);
        try report_register_trace(.standalone_reset, 0);
    }
    const portable_first = options.use_ieee802154 and (options.ieee802154_first or !use_peer or admission_bench);
    if (use_peer and !portable_first) try peer.start(allocator);
    if (!options.use_ieee802154) {
        try interval(null, 0, true);
        return peer.stop();
    }
    const after_deinit = admission_bench and use_peer and options.admission_after_deinit;
    try device.init(allocator);
    if (after_deinit) {
        try device.deinit();
        if (!options.wifi) try expect_reset_refusal("deinitialized_without_permit", false);
        try peer.start(allocator);
        try device.init(allocator);
        try check("cold_start_after_deinit", true);
    }
    const link = device.ieee802154_radio();
    link.set_pan_id(bench.pan);
    link.set_short_address(1);
    try link.set_tx_power(coex_bench.interop_tx_power);
    try link.set_rx_on_when_idle(false);
    try link.enable();
    try wait_for_154_peer(link);
    if (portable_first and use_peer and !after_deinit) {
        try link.receive(bench.channel);
        if (options.wifi) {
            try Wifi.start_monitored(allocator, wifi_stage_monitor(link, false), check_cold_wifi_rx);
        } else {
            try Ble.start(allocator);
            try check("cold_start_during_rx", link.state() == .receive);
        }
    }
    if (register_bench) {
        try link.sleep();
        try ownership(false);
        try report_register_trace(.startup, 1);
    }
    try link.receive(bench.channel);
    try check("startup", true);
    if (admission_bench and !options.wifi) {
        try expect_reset_refusal("ble_live_reset_refusal", true);
    }
    if (register_bench) try recovery_stimuli(link);
    try interval(link, 0, use_peer);
    if (use_peer) {
        try link.receive(bench.channel);
        if (options.ble) try Ble.stop() else try peer.pause();
        try interval(link, 1, false);
        if (options.ble) {
            try Ble.start(allocator);
        } else {
            try Wifi.resume_monitored(wifi_stage_monitor(link, false));
        }
        try interval(link, 2, true);
        if (register_bench) try report_register_trace(.peer_cycle, 2);
        try link.disable();
        try interval(null, 3, true);
        if (register_bench) {
            try ownership(true);
            try report_register_trace(.portable_disable, 2);
        }
        try link.enable();
        try interval(link, 4, true);
        if (options.ble and !register_bench and !admission_bench) {
            const incumbent = Ble.bench_session();
            const pause_evidence = try Ble.pause();
            try score_interval(link, 5, false, false, true);
            try Ble.verify_activity_pause(pause_evidence);
            try Ble.resume_link();
            try check("ble_activity_same_session", incumbent.generation == Ble.bench_session().generation);
            try score_interval(link, 6, false, true, false);
        }
    }
    try endpoint_summary(link);
    try link.disable();
    while (bench.poll_with_fault_log(link)) |event| {
        if (event == .fault) return error.RadioFault;
    }
    try device.deinit();
    if (use_peer) try peer.stop();
    if (register_bench) {
        const sensor = microzig.chip.peripherals.APB_SARADC.APB_TSENS_CTRL.read();
        const log = device.coex_diagnostics();
        if (options.public_temperature) {
            std.log.info("COEX TSENS run={d} celsius={d}", .{ options.run, hal.temperature.read_celsius() });
            try check("temperature_power", sensor.TSENS_PU == 1);
        } else if (options.wifi) try check("phy_temperature_power_down", sensor.TSENS_PU == 0);
        try report_register_trace(.retirement, 3);
        if (options.wifi) {
            try check("final_arbiter_release", microzig.chip.peripherals.MODEM_LPCON.CLK_CONF.read().CLK_COEX_EN == 0);
            try register_fresh_acquire(allocator, 4);
        }
        std.log.info("COEX recovery coverage service={x} close={x} launch={d} bypass={d} faults={d}", .{
            log.recovery_cases[0], log.recovery_cases[1], log.recovery_launch, log.recovery_bypass, log.recovery_fault,
        });
        const service_result = check("recovery_service_branches", log.recovery_cases[0] == 0xf and log.recovery_fault == 0);
        const close_result = check("recovery_close_branches", log.recovery_cases[1] == 0xf and log.recovery_fault == 0);
        try service_result;
        try close_result;
    }
    try check("portable_retirement", true);
}

fn bench_late_ack(allocator: std.mem.Allocator) !void {
    errdefer qualification.mark_failure(@src().fn_name);
    try device.init(allocator);
    const link = device.ieee802154_radio();
    link.set_pan_id(bench.pan);
    link.set_short_address(1);
    try link.set_tx_power(coex_bench.interop_tx_power);
    try link.enable();
    try wait_for_154_peer(link);
    const traffic = &reset_wifi_traffic;
    if (options.use_wifi) try Wifi.start(allocator);
    errdefer if (options.use_wifi and !traffic.stop.load(.acquire)) Wifi.stop() catch |err|
        std.log.err("COEX shared reset Wi-Fi cleanup reason={t}", .{err});
    const worker: ?*hal.rtos.Task = if (options.use_wifi)
        try hal.rtos.spawn(allocator, ResetWifiTraffic.run, .{traffic}, .{
            .name = "reset_wifi",
            .priority = .lowest,
            .stack_size = 4096,
        })
    else
        null;
    const result = bench_reset_trials(allocator, link, traffic);
    if (worker) |task| {
        traffic.stop.store(true, .release);
        hal.rtos.wait_and_free(allocator, task);
        const cleanup = Wifi.stop();
        if (result) |_| {
            try cleanup;
        } else |_| cleanup catch |err|
            std.log.err("COEX shared reset Wi-Fi cleanup reason={t}", .{err});
    }
    try result;
}

fn bench_reset_trials(allocator: std.mem.Allocator, link: bench.Interface, traffic: *ResetWifiTraffic) !void {
    var ble_running = false;
    errdefer if (options.use_ble and ble_running) Ble.bench_stop() catch |err|
        std.log.err("COEX shared reset BLE cleanup reason={t}", .{err});
    if (options.use_wifi) {
        traffic.begin();
        try traffic.require("wifi_before_reset");
    }
    // Exhaustion is a no-pulse trial.
    try link.receive(bench.channel);
    const registers = shared_snapshot();
    device.bench_exhaust_park();
    const refused = if (portable.Radio.shared_reset(allocator)) |_| false else |err| err == error.Busy;
    try check("park_exhaustion", refused and link.state() == .receive and
        std.mem.eql(u32, &registers, &shared_snapshot()));
    if (triple) {
        Ble.bench_start(allocator) catch |err| {
            qualification.mark_failure("shared_reset_initial_ble_start");
            return err;
        };
        ble_running = true;
        const incumbent = Ble.bench_session();
        device.bench_exhaust_park();
        const busy = if (portable.Radio.shared_reset(allocator)) |_| false else |err| err == error.Busy;
        try check("park_exhaustion_preserves_session", busy and Ble.bench_session().generation == incumbent.generation);
        try Ble.bench_verify_current();
    }
    if (triple) {
        try link.receive(bench.channel);
        try traffic.wait_recent();
        var trial: Ble.RetirementTrial = .{};
        try trial.start(allocator);
        defer trial.join(allocator);
        const result = portable.Radio.bench_shared_reset_observed(allocator, ResetWifiTraffic.restart_boundary);
        const retired = trial.retired_by_reset(traffic.snapshot().end);
        _ = try result;
        try check("ble_hci_overlap", retired);
        trial.join(allocator);
        try Ble.bench_verify_restart(trial.session);
        try traffic.mark_rx_ready(link, {});
        try traffic.require("ble_hci_overlap");
    }
    for (reset_triggers, 0..) |trigger, index| {
        const already_owed = index >= 2;
        const crc_before = bench.Driver.probe_diagnostics.crc_reject_counts(&device);
        defer coex_bench.log_coex_crc(&device, crc_before, options.run, "park_stimulus_verdict");
        const grant_before = if (triple) device.coex_grant_counts() else {};
        const seq = establish_park_trigger(link, trigger, @intCast(index * park_attempts), traffic) catch |err| {
            qualification.mark_failure("shared_reset_trigger");
            return err;
        };
        // Enter park within the peer's turnaround guard. Synchronous
        // logging here consumes time from the very edge under test.
        try rearm_consumed_rx(link);
        const prior = device.coex_diagnostics();
        device.bench_park_stimulus(already_owed);
        const old_session = if (triple) Ble.bench_session() else {};
        if (triple) {
            radio.bluetooth.bench_begin_restart_trace();
            active_reset_trace.store(index, .release);
        }
        const reset = if (options.use_wifi)
            portable.Radio.bench_shared_reset_observed(
                allocator,
                if (triple) ResetWifiTraffic.restart_boundary else ResetWifiTraffic.boundary,
            )
        else
            portable.Radio.shared_reset_timed(allocator);
        const grant_after = if (triple) device.coex_grant_counts() else {};
        defer if (triple) std.log.info("COEX park_arbiter run={d} seq={d} latch_delta={any} hardware_delta={any}", .{
            options.run, seq, counter_delta(5, grant_before.latches, grant_after.latches), counter_delta(5, grant_before.hardware, grant_after.hardware),
        });
        if (triple) {
            reset_traces[index] = radio.bluetooth.bench_restart_trace();
            active_reset_trace.store(reset_triggers.len, .release);
        }
        const completion = reset catch |err| {
            qualification.mark_failure("shared_reset_transaction");
            return err;
        };
        if (triple and (completion == null or !reset_traces[index].?.within_budget(completion.?))) {
            qualification.mark_failure("ble_restart_park_cutoff");
            return error.BleRestartParkCutoff;
        }
        const after = device.coex_diagnostics();
        try check("park_stimulus_trigger", true);
        const boundary_observed = if (already_owed)
            after.park_owed_entries > prior.park_owed_entries
        else
            after.park_guard_deferrals > prior.park_guard_deferrals;
        var evidence: ParkAck = .{ .seq = seq };
        if (options.use_wifi) try traffic.mark_rx_ready(link, &evidence);
        read_park_ack(link, &evidence) catch |err| {
            qualification.mark_failure("shared_reset_ack_query");
            return err;
        };
        const item = if (already_owed)
            (if (trigger == 'G') "owed_legacy_ack" else "owed_enhanced_ack")
        else
            (if (trigger == 'G') "late_legacy_ack" else "late_enhanced_ack");
        std.log.info("COEX bench_late_ack trigger={c} seq={d} guard_deferrals={d} owed_entries={d} boundary={} local_ack={} peer_ack={?}", .{
            trigger, seq, after.park_guard_deferrals -| prior.park_guard_deferrals, after.park_owed_entries -| prior.park_owed_entries, boundary_observed, evidence.local_ack, evidence.peer_ack,
        });
        if (options.use_wifi and !boundary_observed) {
            const window = traffic.snapshot();
            std.log.info("COEX park_stimulus_timing run={d} seq={d} start_us={d} first_submission_us={?d} end_us={?d} stimulus_sfd_us={?d}", .{
                options.run, seq, window.start, window.first_submission, window.end, evidence.stimulus_sfd,
            });
        }
        try check(item, boundary_observed and evidence.local_ack and evidence.peer_ack == true);
        if (options.use_wifi) try traffic.require(item);
        if (triple) {
            try Ble.bench_verify_restart(old_session);
            try check("ble_restarted_session", true);
        }
    }
    if (options.use_ble) {
        for ([_][]const u8{ "ble_stop_first", "ble_stop_second" }, 0..) |item, index| {
            if (!triple or index != 0) {
                try Ble.bench_start(allocator);
                ble_running = true;
            }
            if (options.use_wifi) {
                try traffic.wait_recent();
                try Ble.bench_stop_observed(ResetWifiTraffic.boundary);
            } else try Ble.bench_stop();
            ble_running = false;
            if (options.use_wifi) {
                try traffic.mark_rx_ready(link, {});
                try traffic.require(item);
            }
        }
        try Ble.bench_check_disable_samples(if (triple) 7 else 2);
    }
    try link.disable();
    try device.deinit();
    if (options.use_wifi) {
        traffic.begin();
        try traffic.require("wifi_progress_after_retirement");
    }
}

const reset_triggers = [_]u8{ 'G', 'H', 'G', 'H' };
var reset_traces: [reset_triggers.len]?radio.bluetooth.RestartTrace = @splat(null);

// The trap reads the active HAL buffer until the archived copy is published.
var active_reset_trace: std.atomic.Value(usize) = .init(reset_triggers.len);
const TraceDeliveryError = error{ Busy, Timeout, NoSpaceLeft };

fn report_reset_traces(fatal: bool) TraceDeliveryError!void {
    const active = active_reset_trace.load(.acquire);
    var any = false;
    var first_error: ?TraceDeliveryError = null;
    for (&reset_traces, 0..) |*entry, attempt| {
        if (attempt == active) {
            const snapshot = radio.bluetooth.bench_restart_trace();
            report_reset_trace(&snapshot, attempt, fatal, &first_error);
        } else if (entry.*) |*trace| {
            report_reset_trace(trace, attempt, fatal, &first_error);
        } else continue;
        any = true;
    }
    if (!any) write_reset_record(fatal, &first_error, "COEX BLE park attempts=0", .{});
    if (first_error) |err| return err;
}

fn report_reset_trace(trace: *const radio.bluetooth.RestartTrace, attempt: usize, fatal: bool, first_error: *?TraceDeliveryError) void {
    for (trace.records()) |sample| {
        write_reset_record(fatal, first_error, "COEX BLE park step={t} relative_ticks={?d} cutoff_ticks={d} budget_ticks={d} attempt={d}", .{
            sample.step, sample.relative_ticks, trace.cutoff, trace.budget_ticks, attempt + 1,
        });
    }
    if (trace.failure) |failure|
        write_reset_record(fatal, first_error, "COEX BLE park {f} attempt={d}", .{ failure, attempt + 1 });
    if (trace.records().len == 0)
        write_reset_record(fatal, first_error, "COEX BLE park attempt={d} records=0", .{attempt + 1});
}

noinline fn write_reset_record(fatal: bool, first_error: *?TraceDeliveryError, comptime format: []const u8, args: anytype) void {
    var buffer: [224]u8 = undefined;
    // A timed-out write can have sent a fragment. Start retries on a new line.
    const line = std.fmt.bufPrint(&buffer, "\r\n" ++ format ++ "\r\n", args) catch |err| {
        if (first_error.* == null) first_error.* = err;
        return;
    };
    const logger = hal.usb_serial_jtag.logger;
    for (0..3) |attempt| {
        logger.write_diagnostic(if (attempt == 0) line[2..] else line, .from_ms(30)) catch |err| {
            if (attempt == 2) {
                if (first_error.* == null) first_error.* = err;
            } else if (!fatal and err == error.Busy) {
                hal.rtos.sleep(.from_ticks(1));
            }
            continue;
        };
        return;
    }
}

var reset_wifi_traffic: ResetWifiTraffic = .{};

const ResetWifiTraffic = struct {
    stop: std.atomic.Value(bool) = .init(false),
    window: ?qualification.ResetTrafficWindow = null,
    pending: [256]Offer = undefined,
    pending_sequences: std.StaticBitSet(256) = .empty,
    retained_sequences: std.StaticBitSet(256) = .empty,
    offer_armed: bool = false,
    wake: hal.rtos.Semaphore = .init(0, 1),

    // At this pacing a complete sequence bank spans longer than observation_us.
    // The previous bank therefore remains available for every outstanding offer.
    const Offer = qualification.ResetTrafficWindow.Offer;
    // Use the normal UDP load between the immediate boundary offers.
    const max_pre_call_age_us = qualification.observation_us;
    comptime {
        // Each of the four resets and two explicit BLE stops may shorten one period.
        if ((256 - reset_triggers.len - 2) * Wifi.offer_period_us <= qualification.observation_us) @compileError("reset sequence bank can wrap before observation ends");
    }

    fn collect_submission(self: *ResetWifiTraffic) void {
        const submission = Wifi.take_reset_submission() orelse return;
        const offer = &self.pending[submission.seq];
        if (offer.run != submission.run) return;
        offer.submitted = submission.at;
        const cs = microzig.interrupt.enter_critical_section();
        defer cs.leave();
        if (self.window) |*window| {
            if (window.submitted_in_window(submission.at)) {
                window.submitted += 1;
                if (window.first_submission == null) window.first_submission = submission.at;
            }
        }
    }

    fn run(self: *ResetWifiTraffic) void {
        var seq: u8 = 0;
        var tag = options.run;
        var next_offer: u64 = 0;
        while (!self.stop.load(.acquire)) {
            const armed = self.take_armed_offer();
            const offered_at = now_us();
            if (armed or offered_at >= next_offer) {
                const sent = offer: {
                    const cs = microzig.interrupt.enter_critical_section();
                    defer cs.leave();
                    const sent = now_us();
                    self.pending[seq] = .{ .sent = sent, .run = tag };
                    self.pending_sequences.set(seq);
                    break :offer sent;
                };
                if (!Wifi.send_probe(tag, seq, sent)) {
                    self.finish_offer(seq, .{ .failure = .wifi_probe_admission });
                }
                next_offer = sent + Wifi.offer_period_us;
                seq +%= 1;
                if (seq == 0) {
                    tag +%= 1;
                    if (tag == options.run) return;
                }
            }
            self.collect_submission();
            Wifi.service();
            self.collect_submission();
            var entries = self.pending_sequences.iterator(.{});
            while (entries.next()) |index| {
                const offer = &self.pending[index];
                const terminal = Wifi.reset_probe_terminal(offer.run, @intCast(index), offer.sent + qualification.observation_us);
                self.finish_offer(@intCast(index), terminal);
            }

            self.wake.take_with_timeout(.{ .after = .from_ticks(1) }) catch |err| switch (err) {
                error.Timeout => {},
            };
        }
    }

    fn take_armed_offer(self: *ResetWifiTraffic) bool {
        const cs = microzig.interrupt.enter_critical_section();
        defer cs.leave();
        const armed = self.offer_armed;
        self.offer_armed = false;
        return armed;
    }

    fn finish_offer(self: *ResetWifiTraffic, seq: u8, terminal: ?qualification.ProbeTerminal) void {
        const offer = self.pending[seq];
        const retained_result = result: {
            const cs = microzig.interrupt.enter_critical_section();
            defer cs.leave();
            const window = if (self.window) |*window| window else return;
            const retained = self.retained_sequences.isSet(seq);
            const result = window.poll(offer, terminal, now_us(), retained) orelse return;
            self.pending_sequences.unset(seq);
            if (!retained) return;
            self.retained_sequences.unset(seq);
            break :result result;
        };
        std.log.info("COEX reset_wifi_retained run={d} seq={d} offered_us={d} submitted_us={?d} result={t} cause={?t}", .{
            offer.run,                                                          seq, offer.sent, offer.submitted, std.meta.activeTag(retained_result),
            if (retained_result == .failure) retained_result.failure else null,
        });
    }

    fn enter_boundary(self: *ResetWifiTraffic, mode: qualification.ResetTrafficWindow.Mode) void {
        const cs = microzig.interrupt.enter_critical_section();
        defer cs.leave();
        self.window = qualification.ResetTrafficWindow.begin(now_us(), self.window.?.latest, max_pre_call_age_us);
        self.window.?.mode = mode;
        if (mode == .continuity) {
            self.retained_sequences = self.pending_sequences;
            self.window.?.retained_pending = self.retained_sequences.count();
        }
    }

    fn restart_boundary(entering: bool) void {
        const self = &reset_wifi_traffic;
        if (entering) return self.enter_boundary(.continuity);
        self.close();
        self.wake.give();
    }

    fn boundary(entering: bool) void {
        const self = &reset_wifi_traffic;
        if (!entering) return self.close();
        self.enter_boundary(.in_call);
        {
            const cs = microzig.interrupt.enter_critical_section();
            defer cs.leave();
            self.offer_armed = true;
        }
        self.wake.give();
        // Give the equal-priority probe task a dispatch at operation entry,
        // without waiting for a reply or extending the operation's end.
        hal.rtos.yield(.reschedule);
    }

    fn begin(self: *ResetWifiTraffic) void {
        const cs = microzig.interrupt.enter_critical_section();
        defer cs.leave();
        self.window = .{
            .start = now_us(),
            .latest = if (self.window) |window| window.latest else null,
        };
    }

    fn close(self: *ResetWifiTraffic) void {
        const cs = microzig.interrupt.enter_critical_section();
        defer cs.leave();
        self.window.?.end = now_us();
        self.offer_armed = false;
    }

    fn snapshot(self: *const ResetWifiTraffic) qualification.ResetTrafficWindow {
        const cs = microzig.interrupt.enter_critical_section();
        defer cs.leave();
        return self.window.?;
    }

    fn mark_rx_ready(self: *ResetWifiTraffic, link: bench.Interface, observer: anytype) !void {
        const deadline = now_us() + mac_settle_us;
        while (now_us() < deadline) {
            while (bench.poll_with_fault_log(link)) |event| {
                if (event == .fault) return error.RadioFault;
                if (@TypeOf(observer) != void) observer.observe(event);
            }
            link.receive(bench.channel) catch |err| if (err != error.Busy) return err;
            {
                const cs = microzig.interrupt.enter_critical_section();
                defer cs.leave();
                if (device.bench_rx_ready(bench.channel)) {
                    self.window.?.rx_ready = now_us();
                    return;
                }
            }
            bench.pause_ms(1);
        }
        return error.MissingRxRearm;
    }

    fn wait_recent(self: *const ResetWifiTraffic) !void {
        const deadline = now_us() + max_pre_call_age_us;
        while (now_us() <= deadline) {
            if (self.snapshot().latest) |at| {
                if (now_us() -| at <= max_pre_call_age_us) return;
            }
            bench.pause_ms(1);
        }
        return error.MissingWifiTrafficAtEntry;
    }

    fn require(self: *ResetWifiTraffic, item: []const u8) !void {
        var evidence = self.snapshot();
        if (!evidence.entry_recent) return error.MissingWifiTrafficAtEntry;
        const open = evidence.end == null;
        const deadline = (evidence.rx_ready orelse evidence.start) + qualification.observation_us;
        while (!evidence.passed() and now_us() <= deadline) {
            bench.pause_ms(1);
            evidence = self.snapshot();
        }
        const passed = evidence.passed();
        if (open) self.close();
        std.log.info("COEX reset_wifi boundary={s} mode={t} start_us={d} end_us={?d} rx_ready_us={?d} submitted={d} matched={d} retained_pending={d} retained_matched={d} retained_caused={d} retained_unknown={d} fresh_matched={d}", .{
            item,                      evidence.mode,             evidence.start,           evidence.end,              evidence.rx_ready,      evidence.submitted, evidence.matched,
            evidence.retained_pending, evidence.retained_matched, evidence.retained_caused, evidence.retained_unknown, evidence.fresh_matched,
        });
        if (evidence.retained_unknown != 0) return error.UnexplainedLoss;
        if (!passed) return error.MissingWifiTraffic;
    }
};

const ParkAck = struct {
    seq: u8,
    local_ack: bool = false,
    stimulus_sfd: ?u64 = null,
    peer_ack: ?bool = null,

    pub fn observe(self: *ParkAck, event: bench.Interface.Event) void {
        if (event != .rx or !event.rx.fcs_ok) return;
        const bytes = event.rx.bytes;
        if (bytes.len < 11 or bytes[10] != options.run or
            std.mem.readInt(u16, bytes[7..9], .little) != peer_154) return;
        if (bytes[2] == self.seq and bytes[9] == 'R') {
            self.local_ack = self.local_ack or event.rx.ack_sent;
            if (self.stimulus_sfd == null) self.stimulus_sfd = event.rx.timestamp_us;
        }
        if (bytes[2] == self.seq ^ 0x80 and bytes[9] == 'V' and bytes.len == 12 and bytes[11] <= 1)
            self.peer_ack = bytes[11] == 1;
    }
};

fn read_park_ack(link: bench.Interface, evidence: *ParkAck) !void {
    const request = bench.frame(1, peer_154, evidence.seq ^ 0x80, true, .{ 'Q', options.run });
    const deadline = now_us() + 500_000;
    var next_query: u64 = 0;
    var queries: u32 = 0;
    var acknowledged: u32 = 0;
    while (now_us() < deadline) {
        while (bench.poll_with_fault_log(link)) |event| {
            if (event == .fault) return error.RadioFault;
            evidence.observe(event);
        }
        if (evidence.peer_ack != null) break;
        try rearm_consumed_rx(link);
        const now = now_us();
        // Leave room for the control helper's admission and terminal retirement.
        if (now >= next_query and now + coex_control.retirement_us < deadline) {
            const result = try coex_bench.send_settled_observed(link, &request, evidence);
            queries += 1;
            if (result.terminal) |terminal| acknowledged += @intFromBool(terminal.status == .acked);
            try rearm_consumed_rx(link);
            // Re-query the cached result in a different coexistence slice.
            next_query = now_us() + 23_000;
        }
        bench.pause_ms(1);
    }
    if (evidence.peer_ack == null)
        std.log.warn("COEX park verdict missing seq={d} queries={d} query_acks={d}", .{ evidence.seq, queries, acknowledged });
}

const park_attempts = 4;

fn establish_park_trigger(
    link: bench.Interface,
    trigger: u8,
    base: u8,
    traffic: *const ResetWifiTraffic,
) !u8 {
    for (0..park_attempts) |attempt| {
        if (options.use_wifi) try traffic.wait_recent();
        const seq = base + @as(u8, @intCast(attempt)) + 1;
        const request = bench.frame(1, peer_154, seq, true, .{ trigger, options.run });
        const sent = try coex_bench.send_settled(link, &request);
        if (!sent.timed_out and sent.terminal.?.status == .acked) return seq;

        // A lost trigger ACK can leave the peer sending its stimulus.
        // Drain that attempt before issuing a fresh on-air sequence.
        const until = now_us() + 100_000 + 7_000 * attempt;
        var accepted = false;
        while (now_us() < until) {
            while (bench.poll_with_fault_log(link)) |event| switch (event) {
                .rx => |frame| {
                    const bytes = frame.bytes;
                    if (frame.fcs_ok and bytes.len >= 11 and bytes[10] == options.run and
                        std.mem.readInt(u16, bytes[7..9], .little) == peer_154 and
                        bytes[2] == seq and bytes[9] == 'R')
                        accepted = true;
                },
                .fault => return error.RadioFault,
                else => {},
            };
            try rearm_consumed_rx(link);
            bench.pause_ms(1);
        }
        std.log.info("COEX park_trigger run={d} trigger={c} seq={d} terminal={?t} timeout={} peer_accepted={}", .{
            options.run, trigger, seq, if (sent.terminal) |terminal| terminal.status else null, sent.timed_out, accepted,
        });
    }
    return error.ParkTriggerUnconfirmed;
}

fn wait_for_154_peer(link: bench.Interface) !void {
    errdefer qualification.mark_failure(@src().fn_name);
    const probe = bench.frame(1, peer_154, 0xfc, true, .{ 'P', options.run });
    const cutoff = now_us() + 15_000_000;
    std.log.info("COEX wait_for_154_peer short={d} channel={d}", .{ peer_154, bench.channel });
    while (now_us() < cutoff) {
        const sent = try coex_bench.send_settled(link, &probe);
        if (!sent.timed_out and sent.terminal.?.status == .acked) {
            std.log.info("COEX wait_for_154_peer ready", .{});
            return link.receive(bench.channel);
        }
        bench.pause_ms(100);
    }
    return error.PeerReadyTimeout;
}

fn report_register_trace(stage: qualification.RegisterCoverage.Stage, seq: u8) !void {
    errdefer qualification.mark_failure(@src().fn_name);
    var entries: [64]portable.Radio.RegisterTrace.Entry = undefined;
    const report = portable.Radio.bench_drain_registers(&entries);
    var pass = !report.overflow;
    var coverage: qualification.RegisterCoverage = .{};
    for (entries[0..report.count]) |entry| {
        // ESP32-C6 TRM v1.2 §8.5 and IDF v6.1.1 modem_syscon_reg.h.
        const known = switch (entry.owner) {
            .arbiter_gate => entry.address == 0x600af018 and entry.mask == 2,
            .arbiter_clock => entry.address == 0x600af008 and entry.mask == 0xffff,
            .temporary_zb => entry.address == @intFromPtr(&microzig.chip.peripherals.MODEM_SYSCON.CLK_CONF) and
                entry.mask == 0x0180_0000,
            .temporary_bt => entry.address == @intFromPtr(&microzig.chip.peripherals.MODEM_SYSCON.CLK_CONF1) and
                entry.mask == 0x0006_0000,
            .shared_reset => entry.address == @intFromPtr(&microzig.chip.peripherals.MODEM_SYSCON.MODEM_RST_CONF) and
                entry.mask == 1 << 17 | 1 << 18 and (entry.before ^ entry.after) & entry.mask == entry.mask,
            .timer_retirement => entry.address >= 0x600af408 and entry.address <= 0x600af44c and
                (entry.address & 0xf == 8 or entry.address & 0xf == 12) and entry.mask == 1,
        };
        const preserved = (entry.before ^ entry.after) & ~entry.mask == 0;
        if (!known or !preserved) std.log.err("COEX ledger owner={t} known={} preserved={}", .{ entry.owner, known, preserved });
        pass = pass and known and preserved;
        if (known and preserved) switch (entry.owner) {
            .arbiter_gate => coverage.arbiter_gate(entry.before & entry.mask != 0, entry.after & entry.mask != 0),
            .arbiter_clock => coverage.arbiter_clock = true,
            .temporary_bt => coverage.bt = true,
            .temporary_zb => coverage.zb = true,
            .shared_reset => coverage.shared_reset(entry.after & entry.mask == entry.mask),
            .timer_retirement => {
                const offset = entry.address - 0x600af408;
                const cancel = offset & 0xf == 4;
                if (cancel or entry.after & entry.mask == 0)
                    coverage.timer_write(@intCast(2 * (offset / 16) + @intFromBool(cancel)));
            },
        };
        std.log.info("COEX run={d} direction=register seq={d} owner={t} addr={x} width=32 mask={x} before={x} after={x}", .{
            options.run, seq, entry.owner, entry.address, entry.mask, entry.before, entry.after,
        });
    }
    pass = pass and coverage.covers(stage, report.count, options.ble);
    bench.check(options.suite, @tagName(stage), pass, "run={d} direction=register seq={d} writes={d}", .{ options.run, seq, report.count });
    if (!pass) return error.RegisterLedgerMismatch;
}

fn shared_snapshot() [6]u32 {
    const p = microzig.chip.peripherals;
    const cs = microzig.interrupt.enter_critical_section();
    defer cs.leave();
    const zb_enabled = p.MODEM_SYSCON.CLK_CONF.read().CLK_ZB_APB_EN != 0;
    return .{
        p.MODEM_LPCON.CLK_CONF.raw,
        p.MODEM_LPCON.COEX_LP_CLK_CONF.raw,
        p.MODEM_SYSCON.CLK_CONF.raw,
        p.MODEM_SYSCON.CLK_CONF1.raw,
        p.MODEM_SYSCON.MODEM_RST_CONF.raw,
        if (zb_enabled) p.IEEE802154.COEX_PTI.raw & 0x1ff else 0,
    };
}

fn expect_cold_refusal(allocator: std.mem.Allocator, name: []const u8) !void {
    errdefer qualification.mark_failure(@src().fn_name);
    const registers = shared_snapshot();
    const result = peer.start(allocator);
    if (result) |_| {
        std.log.err("COEX {s} unexpectedly admitted startup", .{name});
    } else |err| if (err != error.Busy) {
        std.log.err("COEX {s} startup refusal reason={t} expected=Busy", .{ name, err });
    }
    try check(name, if (result) |_| false else |err| err == error.Busy);
    qualification.clear_failure();
    try check("refusal_preserves_registers", std.mem.eql(u32, &registers, &shared_snapshot()));
    if (admission_bench and !options.wifi) try expect_reset_refusal(name, false);
}

fn expect_reset_refusal(name: []const u8, controller_running: bool) !void {
    errdefer qualification.mark_failure(@src().fn_name);
    const before = shared_snapshot();
    const timer_enable: *volatile microzig.mmio.Mmio(u32) = @ptrFromInt(0x600af448);
    const timer_cancel: *volatile microzig.mmio.Mmio(u32) = @ptrFromInt(0x600af44c);
    const arbiter_on = before[0] & 2 != 0;
    const enable = if (arbiter_on) timer_enable.read() else 0;
    const cancel = if (arbiter_on) timer_cancel.read() else 0;
    hal.radio.bluetooth.bench_reset_request(5, 1);
    hal.radio.bluetooth.bench_reset_request(4, 1);
    try check(name, std.mem.eql(u32, &before, &shared_snapshot()) and
        (!arbiter_on or (timer_enable.read() == enable and timer_cancel.read() == cancel)));
    if (controller_running) {
        const bluetooth = hal.radio.bluetooth;
        const stopped = blk: {
            const cs = microzig.interrupt.enter_critical_section();
            defer cs.leave();
            if (!arbiter_on) return error.Timer4ClockOff;
            const initial = bluetooth.sample_timer4();
            const armed = bluetooth.bench_arm_timer4();
            const during_arm = observe_timer4(armed.first);
            const route = bluetooth.bench_stop_timer4();
            const during_stop = observe_timer4(bluetooth.sample_timer4());
            break :blk .{ .initial = initial, .armed = armed, .during_arm = during_arm, .during_stop = during_stop, .route = route };
        };
        const armed = stopped.armed;
        std.log.info("COEX timer4 stimulus clock={x} gate={x} config={x} latency={x} initial={x}/{x} immediate={x}/{x}", .{
            armed.clock, armed.gate, armed.settings, armed.latency, stopped.initial.enable, stopped.initial.cancel, armed.first.enable, armed.first.cancel,
        });
        report_timer4("arm", stopped.during_arm);
        report_timer4("stop", stopped.during_stop);
        const after = shared_snapshot();
        std.log.info("COEX ble_timer_only_stop route={t} registers={any}->{any}", .{ stopped.route, before, after });
        const arm_verified = !stopped.initial.armed() and stopped.during_arm.last.armed() and
            armed.settings & 0x3fff_ffff == bluetooth.timer4_settings and armed.latency & 0x00ff_ffff == 0;
        if (!arm_verified) return error.Timer4ArmUnverified;
        try check("ble_timer_only_stop", after[0] & 2 != 0 and
            qualification.timer_stop_observed(arm_verified, stopped.route == .clean, stopped.during_stop.seen.enable, stopped.during_stop.seen.cancel) and
            std.mem.eql(u32, &before, &after));
    }
}

const Timer4Observation = struct {
    first: hal.radio.bluetooth.Timer4Sample,
    seen: hal.radio.bluetooth.Timer4Sample,
    last: hal.radio.bluetooth.Timer4Sample,
    elapsed_us: u64,
};

fn observe_timer4(first: hal.radio.bluetooth.Timer4Sample) Timer4Observation {
    // The bench clock is XTAL / 50 (1.25 us per tick), from COEX_LP_CLK_CONF
    // and libcoexist.a:coex_hw_timer_tick_get. Sample across clock edges,
    // well before the configured 5 ms period. The sampled arm and stop
    // transitions provide the readback evidence for CANCEL bit 1.
    const start = now_us();
    var observation: Timer4Observation = .{ .first = first, .seen = first, .last = first, .elapsed_us = 0 };
    for (0..1024) |_| {
        observation.last = hal.radio.bluetooth.sample_timer4();
        observation.seen.enable |= observation.last.enable;
        observation.seen.cancel |= observation.last.cancel;
        observation.elapsed_us = now_us() -| start;
        if (observation.elapsed_us >= 100) break;
    }
    return observation;
}

noinline fn report_timer4(phase: []const u8, sample: Timer4Observation) void {
    std.log.info("COEX timer4 {s} elapsed_us={d} enable first/seen/last={x}/{x}/{x} cancel first/seen/last={x}/{x}/{x}", .{
        phase,               sample.elapsed_us,  sample.first.enable, sample.seen.enable, sample.last.enable,
        sample.first.cancel, sample.seen.cancel, sample.last.cancel,
    });
}

fn earned_result_refusal(link: bench.Interface, allocator: std.mem.Allocator) !void {
    errdefer qualification.mark_failure(@src().fn_name);
    const bytes = bench.frame(1, 3, 0xfd, false, .{ 'A', options.run });
    try link.transmit(&.{ .bytes = &bytes, .channel = bench.channel, .csma_ca = false });
    const deadline = now_us() + 100_000;
    while (device.queued_event_count() < 2 and now_us() < deadline) bench.pause_ms(1);
    const queued = device.queued_event_count();
    try expect_cold_refusal(allocator, "earned_result_admission");
    var earned = false;
    while (bench.poll_with_fault_log(link)) |event| switch (event) {
        .tx_done => |done| earned = done.status == .sent,
        .fault => return error.RadioFault,
        else => {},
    };
    try check("preserve_earned_result", queued >= 2 and earned);
}

fn fail_stop_admission(allocator: std.mem.Allocator) !void {
    errdefer qualification.mark_failure(@src().fn_name);
    try device.init(allocator);
    const link = device.ieee802154_radio();
    device.bench_fail_reset_readback();
    // This stimulus passes when the HAL panics with its startup reset
    // readback diagnostic. Returning means the fail-stop did not run.
    try link.enable();
    return error.ExpectedRadioPanic;
}

fn pre_init_rollback(allocator: std.mem.Allocator) !void {
    errdefer qualification.mark_failure(@src().fn_name);
    const p = microzig.chip.peripherals;
    portable.Radio.bench_fail_before_pre_init();
    try check("pre_init_failure", if (device.init(allocator)) |_| false else |err| err == error.CoexPreInitFailed);
    // Common startup opens MODEM_APB before taking the clock snapshot.
    // Public TSENS also opens it, but PHY-only boots leave that to startup.
    const initial_clock = portable.Radio.bench_pre_init_clock();
    const actual_clock = p.MODEM_LPCON.COEX_LP_CLK_CONF.raw;
    const gate = p.MODEM_LPCON.CLK_CONF.read().CLK_COEX_EN;
    const restored = initial_clock != null and actual_clock == initial_clock.? and gate == 0;
    bench.check(options.suite, "pre_init_clock_rollback", restored, "run={d} lp_before={?x} lp_after={x} gate={d}", .{
        options.run, initial_clock, actual_clock, gate,
    });
    if (!restored) return error.CheckFailed;
}

fn register_fresh_acquire(allocator: std.mem.Allocator, seq: u8) !void {
    const gate = &microzig.chip.peripherals.MODEM_LPCON.CLK_CONF;
    try device.init(allocator);
    try check("fresh_arbiter_acquire", gate.read().CLK_COEX_EN == 1);
    try device.deinit();
    try report_register_trace(.fresh_retirement, seq);
}

fn recovery_stimuli(link: bench.Interface) !void {
    errdefer qualification.mark_failure(@src().fn_name);
    try link.sleep();
    for ([_]bool{ false, true }) |closing| {
        for ([_]u1{ 0, 1 }) |policy| {
            try device.bench_coex_policy(policy);
            for ([_]bool{ false, true }, 0..) |force_launch, round| {
                const seq: u8 = 0xf0 + 4 * @as(u8, @intFromBool(closing)) + 2 * @as(u8, policy) + @as(u8, @intCast(round));
                try recovery_control(link, seq, 'W');
                // The peer returns to promiscuous RX after its unacknowledged
                // ready frame. Allow the normal turnaround before the stimulus.
                bench.pause_ms(2);
                // Fence ordinary receive before measuring the DUT recovery path.
                try link.sleep();
                try link.set_rx_on_when_idle(false);
                const bytes = bench.frame(1, peer_154, seq, false, .{ 'K', options.run }) ++ @as([110]u8, @splat(0));
                const before = device.coex_diagnostics();
                const stimulus = try device.bench_coex_break(&.{ .bytes = &bytes, .channel = bench.channel, .csma_ca = false }, closing, force_launch);
                var failed_tx = false;
                while (bench.poll_with_fault_log(link)) |event| switch (event) {
                    .tx_done => |done| failed_tx = done.status == .failed,
                    .fault => return error.RadioFault,
                    else => {},
                };
                const after = device.coex_diagnostics();
                const pass = failed_tx and stimulus.hook != null and after.recovery_fault == before.recovery_fault and
                    after.recovery_launch -| before.recovery_launch == @intFromBool(force_launch) and
                    after.recovery_bypass -| before.recovery_bypass == @intFromBool(!force_launch);
                bench.check(options.suite, "controlled_k", pass, "run={d} direction=154_tx seq={d} close={} bit8={d} forced_launch={} ccm idle/tx/hook={x}/{x}/{?x} launch={d} bypass={d}", .{
                    options.run, seq, closing, policy, force_launch, stimulus.idle, stimulus.tx, stimulus.hook, after.recovery_launch, after.recovery_bypass,
                });
                if (!pass) return error.MissingRecovery;
                try recovery_control(link, seq, 'Y');
                try link.sleep();
            }
        }
    }
}

fn recovery_control(link: bench.Interface, seq: u8, command: u8) !void {
    const request = bench.frame(1, peer_154, seq, false, .{ command, options.run });
    try link.receive(bench.channel);
    try link.set_rx_on_when_idle(true);
    // The command is idempotent. Vary retry spacing so retries sample
    // different phases of the incumbent Wi-Fi beacon period.
    for (0..12) |attempt| {
        try link.receive(bench.channel);
        const sent = send: {
            const before = bench.Driver.probe_diagnostics.crc_reject_counts(&device);
            defer coex_bench.log_coex_crc(&device, before, options.run, "recovery_control");
            break :send try coex_bench.send_settled(link, &request);
        };
        std.log.info("COEX recovery_control run={d} seq={d} command={c} attempt={d} terminal={?t} timeout={} busy={}", .{
            options.run, seq, command, attempt + 1, if (sent.terminal) |terminal| terminal.status else null, sent.timed_out, sent.admission_busy,
        });
        // Even a late terminal may have put the command on air. Listen for
        // its verdict before a retry. The send helper has retired the TX.
        try rearm_consumed_rx(link);
        const deadline = now_us() + 100_000 + 7_000 * @as(u64, @intCast(attempt));
        while (now_us() < deadline) {
            while (bench.poll_with_fault_log(link)) |event| switch (event) {
                .rx => |frame| {
                    const bytes = frame.bytes;
                    if (frame.fcs_ok and bytes.len == 13 and bytes[2] == seq and
                        std.mem.readInt(u16, bytes[7..9], .little) == peer_154 and
                        bytes[9] == 'V' and bytes[10] == options.run and bytes[11] == command)
                    {
                        std.log.info("COEX recovery_receipt run={d} seq={d} command={c} frames_or_crc={d}", .{
                            options.run, seq, command, bytes[12],
                        });
                        try check(if (command == 'W') "recovery_peer_armed" else "recovery_off_air", bytes[12] == 0);
                        return;
                    }
                    try rearm_consumed_rx(link);
                },
                .fault => return error.RadioFault,
                else => {},
            };
            bench.pause_ms(1);
        }
    }
    return error.RecoveryPeerTimeout;
}

fn failed_ble_start(allocator: std.mem.Allocator) !void {
    errdefer qualification.mark_failure(@src().fn_name);
    try device.init(allocator);
    const link = device.ieee802154_radio();
    try link.enable();
    try link.receive(bench.channel);
    try check("postclaim_failure", if (peer.start(.failing)) |_| false else |err| err == error.OutOfMemory);
    try check("rx_restored_after_postclaim_failure", link.state() == .receive);
    try Ble.bench_start_and_stop(allocator);
    try link.disable();
    try link.enable();
    try link.disable();
    try device.deinit();
}

fn ownership(disabled: bool) !void {
    errdefer qualification.mark_failure(@src().fn_name);
    const p = microzig.chip.peripherals;
    const cs = microzig.interrupt.enter_critical_section();
    const coex_gate = p.MODEM_LPCON.CLK_CONF.read().CLK_COEX_EN;
    const coex_clock = p.MODEM_LPCON.COEX_LP_CLK_CONF.raw & 0xffff;
    const gates = p.MODEM_SYSCON.CLK_CONF.read();
    const pti = if (disabled) 0 else p.IEEE802154.COEX_PTI.raw & 0x1ff;
    const timing_ok = disabled or (p.IEEE802154.TXON_DELAY.read().TXON_DELAY == 0x23 and
        p.IEEE802154.TXOFF_DELAY.read().TXOFF_DELAY == 0 and p.IEEE802154.RXON_DELAY.read().RXON_DELAY == 0x32 and
        p.IEEE802154.TXRX_SWITCH_DELAY.read().TXRX_SWITCH_DELAY == 0x7f);
    cs.leave();
    const zb: u1 = @intFromBool(!disabled);
    try check("lease_readback", coex_gate == 1 and gates.CLK_ZB_MAC_EN == zb and gates.CLK_ZB_APB_EN == zb);
    try check("arbiter_clock_selection", coex_clock == 0x314);
    try check("portable_timing", timing_ok);
    if (!disabled) try check("idle_pti", pti & 0xff == 0x81);
}

fn validate_inputs() !void {
    errdefer qualification.mark_failure(@src().fn_name);
    if (options.use_wifi and options.wifi_peer != null)
        _ = try qualification.Endpoint.parse(options.wifi_peer.?);
    if (options.use_ieee802154 and (peer_154 == 1 or peer_154 >= 0xfffe)) return error.InvalidPeer;
    if (!options.qualify) return;
    if ((options.use_wifi and options.wifi_peer == null) or
        (options.use_ble and options.ble_peer == null) or
        (options.use_ieee802154 and options.ieee802154_peer == null)) return error.MissingPeer;
}

const Link = qualification.Probe.Link;
const probe_links = [_]Link{ .tx, .rx, .ble, .wifi };
const link_names = [_][]const u8{ "154_tx", "154_rx", "ble_echo", "wifi_udp_echo" };
var link_totals: [probe_links.len]qualification.Totals = @splat(.{});
var scoring_error: ?anyerror = null;
var unresolved_network: [2]std.StaticBitSet(256) = @splat(.empty);

fn remember_score(err: anyerror) void {
    if (scoring_error == null) scoring_error = err;
}

fn report_characterization() void {
    if (options.qualify) return;
    if (esp_ieee802154_shared_reset_bench or options.post_claim_failure or
        (admission_bench and options.admission_quarantine)) return;
    for (&link_totals, link_names, probe_links) |*totals, name, direction| {
        if (!switch (direction) {
            .tx, .rx => options.use_ieee802154,
            .ble => options.use_ble,
            .wifi => options.use_wifi,
        }) continue;
        std.log.info(qualification.Totals.format, totals.summary_args(
            options.suite,
            options.isolation,
            options.start_order,
            options.ieee802154_first,
            options.run,
            name,
        ));
    }
}

fn report_probes(link: Link, direction: []const u8, number: u8, first: u8, samples: []const qualification.Probe, start: u64, end: u64, survivor: bool) !void {
    errdefer qualification.mark_failure(@src().fn_name);
    const timing = if (options.use_ble and link == .ble) Ble.connection_timing() else null;
    const steady_limits = switch (link) {
        .tx => qualification.mac_tx_limits,
        .rx => qualification.mac_rx_limits,
        .ble => (timing orelse unreachable).at(start) orelse return error.MissingBleConnectionParameters,
        .wifi => qualification.wifi_limits,
    };
    const limits = if (is_wifi_stage_mac(link, first)) qualification.WifiStartup.mac_limits else steady_limits;
    var interval_totals: qualification.Totals = .{};
    var arrivals: [probes]u64 = undefined;
    var arrival_count: usize = 0;
    var loss_burst: u32 = 0;
    var worst_loss_burst: u32 = 0;
    for (samples, first..) |probe, seq| {
        const sent = probe.sent_for(link) orelse continue;
        const arrival = probe.arrivals[@backingInt(link)];
        const late_after = if (timing) |timeline| (timeline.at(sent) orelse return error.MissingBleConnectionParameters).max_us else limits.max_us;
        const outcome = probe.outcome(link, late_after);
        std.log.info("COEX run={d} direction={s} interval={d} seq={d} offered_us={d} received_us={?d} outcome={t}", .{
            options.run, direction, number, seq, sent, arrival, std.meta.activeTag(outcome),
        });
        if (outcome == .lost) {
            loss_burst += 1;
            worst_loss_burst = @max(worst_loss_burst, loss_burst);
            if (link == .wifi or link == .ble) {
                if (probe.unsent.isSet(@backingInt(link))) {
                    const cause = if (link == .wifi and options.use_wifi) Wifi.probe_failure(options.run, @intCast(seq)) else null;
                    report_network_loss(number, direction, seq, if (cause) |failure| @tagName(failure) else "submission_rejected");
                } else {
                    unresolved_network[@backingInt(link) - @backingInt(Link.ble)].set(seq);
                }
            }
        } else {
            if (arrival) |at| {
                if (qualification.in_service_window(at, start, end)) {
                    arrivals[arrival_count] = at;
                    arrival_count += 1;
                }
            }
            loss_burst = 0;
        }
        interval_totals.record(outcome);
        if (!options.qualify) link_totals[@backingInt(link)].record(outcome);
    }
    const received = interval_totals.received;
    const max_gap = qualification.service_gap(arrivals[0..arrival_count], start, end);
    const latency = qualification.Latency.measure(interval_totals.samples[0 .. received - interval_totals.timing_unknown]);
    std.log.info("COEX run={d} direction={s} interval={d} offered={d} received={d} in_window={d} late={d} lost={d} timing_unknown={d} loss_burst={d} max_gap_us={d} initial_latency_limit_us={d} median_us={?d} p95_us={?d} max_us={?d}", .{
        options.run, direction, number, received + interval_totals.lost, received, arrival_count, interval_totals.late, interval_totals.lost, interval_totals.timing_unknown, worst_loss_burst, max_gap, limits.max_us, latency.median, latency.p95, latency.max,
    });
    if (survivor) {
        const progress = qualification.require_survivor_progress(arrival_count);
        bench.check(options.suite, "survivor_progress", if (progress) |_| true else |_| false, "run={d} interval={d} direction={s} seq={d}", .{ options.run, number, direction, first });
        progress catch |err| remember_score(err);
    }
    if (!options.qualify) return;
    const result = if (timing) |timeline|
        qualification.score_interval(arrival_count, interval_totals.timing_unknown, timeline.gap_passes(arrivals[0..arrival_count], start, end), interval_totals.late == 0)
    else
        limits.score(arrival_count, interval_totals.timing_unknown, max_gap, latency);
    bench.check(options.suite, direction, if (result) |_| true else |_| false, "run={d} interval={d} direction={s} seq={d}", .{ options.run, number, direction, first });
    try result;
}

fn report_network_loss(number: u8, direction: []const u8, seq: usize, cause: []const u8) void {
    std.log.info("COEX loss_evidence run={d} interval={d} direction={s} seq={d} cause={s}", .{
        options.run, number, direction, seq, cause,
    });
}

fn report_remaining_network_evidence() void {
    inline for (.{ .{ .ble, Ble, options.use_ble }, .{ .wifi, Wifi, options.use_wifi } }) |network| {
        if (network[2]) {
            const link: Link = network[0];
            const Network = network[1];
            var missing = unresolved_network[@backingInt(link) - @backingInt(Link.ble)].iterator(.{});
            while (missing.next()) |seq| {
                const cause = Network.probe_failure(options.run, @intCast(seq));
                const in_stage = options.use_wifi and seq >= first_stage_sequence;
                const number: u8 = if (in_stage) stage_for_sequence(@intCast(seq)) else @intCast(seq / probes);
                const startup = if (link == .wifi and !in_stage) qualification.wifi_startup_stage(number, seq % probes) else null;
                const direction = if (in_stage)
                    stage_direction(@fromBackingInt(@intCast((number - 1) % 3)), link)
                else if (startup != null)
                    wifi_startup_direction
                else
                    link_names[@backingInt(link)];
                report_network_loss(startup orelse number, direction, seq, if (cause) |failure| @tagName(failure) else "unknown");
                if (options.qualify) qualification.require_loss_cause(if (cause) |failure| @tagName(failure) else null) catch |err| remember_score(err);
            }
        }
    }
}

const first_stage_sequence = 7 * probes;
const stage_probes = [_]u8{
    qualification.WifiStartup.offer_capacity(Wifi.stage_limit_us(.scan)),
    qualification.WifiStartup.offer_capacity(Wifi.stage_limit_us(.association)),
    qualification.WifiStartup.offer_capacity(Wifi.stage_limit_us(.dhcp)),
};
const stage_cycle_probes = stage_probes[0] + stage_probes[1] + stage_probes[2];
const stage_offsets = [_]u8{ 0, stage_probes[0], stage_probes[0] + stage_probes[1] };
const max_stage_probes = @max(stage_probes[0], stage_probes[1], stage_probes[2]);

comptime {
    if (options.use_wifi)
        std.debug.assert(first_stage_sequence + 2 * @as(usize, stage_cycle_probes) <= 256 and max_stage_probes <= probes);
}

fn stage_for_sequence(seq: u8) u8 {
    const offset = seq - first_stage_sequence;
    const within_cycle = offset % stage_cycle_probes;
    const stage: u8 = if (within_cycle < stage_offsets[1]) 1 else if (within_cycle < stage_offsets[2]) 2 else 3;
    return (offset / stage_cycle_probes) * 3 + stage;
}

fn is_wifi_stage_mac(link: Link, seq: usize) bool {
    return options.use_wifi and (link == .tx or link == .rx) and seq >= first_stage_sequence;
}

fn is_mac_coex_cause(cause: ?[]const u8) bool {
    const Cause = portable.Radio.probe_diagnostics.Observation.Cause;
    const reason = std.meta.stringToEnum(Cause, cause orelse return false) orelse return false;
    return switch (reason) {
        .tx_coex, .peer_ack_coex, .own_ack_coex, .data_coex => true,
        else => false,
    };
}
const RxError = @FieldType(bench.Interface.Event, "rx_error");
const rx_error_count = std.enums.values(RxError).len;
const RxErrors = [rx_error_count]u32;
const TxStatus = @FieldType(bench.Interface.TxDone, "status");
var unresolved_tx: std.StaticBitSet(256) = .empty;
var unresolved_rx: std.StaticBitSet(256) = .empty;
var launched_request_breaks: std.StaticBitSet(256) = .empty;

const MacCounters = struct {
    latches: [5]u32,
    hardware: [5]u32,
    peer_expiries: u32,
    crc_data: u32,
    crc_peer_ack: u32,
    rx_errors: RxErrors,

    fn capture(rx_errors: RxErrors) MacCounters {
        const diag = device.coex_grant_counts();
        const crc = bench.Driver.probe_diagnostics.crc_reject_counts(&device);
        return .{
            .latches = diag.latches,
            .hardware = diag.hardware,
            .peer_expiries = device.coex_diagnostics().peer_expiries,
            .crc_data = crc.data,
            .crc_peer_ack = crc.peer_ack,
            .rx_errors = rx_errors,
        };
    }

    fn delta(before: MacCounters, after: MacCounters) MacCounters {
        return .{
            .latches = counter_delta(5, before.latches, after.latches),
            .hardware = counter_delta(5, before.hardware, after.hardware),
            .peer_expiries = after.peer_expiries -| before.peer_expiries,
            .crc_data = after.crc_data -| before.crc_data,
            .crc_peer_ack = after.crc_peer_ack -| before.crc_peer_ack,
            .rx_errors = counter_delta(rx_error_count, before.rx_errors, after.rx_errors),
        };
    }
};

const MacWindow = struct {
    /// At offer until captured at the observation edge, then the delta.
    counters: MacCounters,
    end_us: ?u64 = null,
    terminal: ?TxStatus = null,
    tx_cause: ?[]const u8 = null,
    no_launch: bool = false,
    ack_pending: bool = false,
    pending_until: ?u64 = null,
};

fn close_mac_windows(samples: []const qualification.Probe, windows: []MacWindow, progress: *const MacProgress, at: u64, settling: bool) void {
    for (samples, windows) |sample, *window| {
        if (window.end_us != null or at <= sample.sent + qualification.observation_us) continue;
        // The polling cadence can straddle a cutoff. Keep possible
        // in-flight packets and their result counters through retirement.
        if (at <= sample.sent + qualification.observation_us + mac_settle_us and settling) continue;
        window.counters = window.counters.delta(.capture(progress.rx_errors));
        window.end_us = at;
    }
}

fn report_mac_losses(number: u8, first: u8, samples: []const qualification.Probe, windows: []const MacWindow) void {
    for (samples, windows, first..) |sample, window, seq| {
        const tx_lost = sample.outcome(.tx, qualification.observation_us) == .lost;
        const rx_lost = sample.outcome(.rx, qualification.observation_us) == .lost;
        if (!tx_lost and !rx_lost) continue;
        const tx_cause = if (tx_lost) window.tx_cause else null;
        const tx_coex = std.mem.eql(u8, window.tx_cause orelse "", "tx_coex");
        const request_cause: ?[]const u8 = if (tx_coex and window.no_launch)
            window.tx_cause
        else if (window.no_launch and window.tx_cause != null)
            "request_not_launched"
        else
            null;
        const startup = is_wifi_stage_mac(.rx, seq);
        const rx_break = esp_ieee802154_echo_windows and !window.no_launch and device.echo_break_seen(@intCast(seq));
        const rx_cause: ?[]const u8 = if (!rx_lost) null else if (rx_break) "rx_coex_break" else request_cause;
        if (tx_lost and (if (startup) !is_mac_coex_cause(tx_cause) else tx_cause == null)) unresolved_tx.set(seq);
        if (rx_lost and !rx_break and (if (startup) !is_mac_coex_cause(request_cause) else request_cause == null)) {
            unresolved_rx.set(seq);
            if (!window.no_launch and tx_coex) launched_request_breaks.set(seq);
        }
        std.log.info("COEX loss_evidence run={d} interval={d} seq={d} tx_lost={} rx_lost={} tx_cause={s} rx_cause={s} terminal={?t} end_us={?d}", .{
            options.run, number, seq, tx_lost, rx_lost, tx_cause orelse "none", rx_cause orelse "none", window.terminal, window.end_us,
        });
        // Full observation windows can overlap several probes. Their
        // counters are diagnostic, separate from the short RX exchange.
        const counters = window.counters;
        if (window.end_us == null) continue;
        std.log.info("COEX loss_counters run={d} interval={d} seq={d} latches={any} hardware={any} peer_expiries={d} crc_data={d} crc_peer_ack={d} rx_errors={any}", .{
            options.run, number, seq, counters.latches, counters.hardware, counters.peer_expiries, counters.crc_data, counters.crc_peer_ack, counters.rx_errors,
        });
    }
}

const StageTraffic = struct {
    mac: ?bench.Interface,
    ble: bool,
    stage_number: u8 = 0,
    first: u8 = 0,
    offered: u8 = 0,
    next: u64 = 0,
    started: u64 = 0,
    mac_before: MacCounters = undefined,
    mac_progress: MacProgress = .{},
};

var stage_traffic: StageTraffic = .{ .mac = null, .ble = false };
// Wi-Fi's startup observer runs synchronously during start/resume, between
// steady intervals. Both use this workspace from the boot task.
var probe_batch: struct {
    windows: [probes]MacWindow,
    samples: [probes]qualification.Probe,
} = undefined;
var mac_offered: usize = 0;
var peer_summary_attempted = false;

fn wifi_stage_monitor(mac: ?bench.Interface, ble: bool) ?Wifi.Observer {
    stage_traffic.mac = mac;
    stage_traffic.ble = ble;
    if (mac == null and !ble) return null;
    return stage_traffic_sample;
}

fn check_cold_wifi_rx() !void {
    try check("cold_start_during_rx", device.ieee802154_radio().state() == .receive);
}

fn stage_traffic_sample(stage: Wifi.Stage, sample: Wifi.Sample, at: u64) !void {
    errdefer qualification.mark_failure(@src().fn_name);
    const traffic = &stage_traffic;
    switch (sample) {
        .begin => {
            traffic.first = first_stage_sequence + (traffic.stage_number / 3) * stage_cycle_probes + stage_offsets[@backingInt(stage)];
            traffic.stage_number += 1;
            traffic.offered = 0;
            traffic.next = at;
            traffic.started = at;
            traffic.mac_progress = .{};
            if (traffic.mac != null) traffic.mac_before = .capture(traffic.mac_progress.rx_errors);
        },
        .poll => {
            try drain_stage_probes(traffic);
            try offer_stage_probe(traffic, stage, at);
        },
        .end => {
            const samples = probe_batch.samples[0..traffic.offered];
            const windows = probe_batch.windows[0..traffic.offered];
            const observed = if (samples.len != 0)
                observe_probes(traffic.mac, traffic.ble, traffic.first, samples, windows, &traffic.mac_progress)
            else {};
            if (options.use_ble and traffic.ble) collect_echoes(Ble, .ble, traffic.first, samples);
            if (traffic.mac != null) {
                mac_offered += traffic.offered;
                const after = MacCounters.capture(traffic.mac_progress.rx_errors);
                report_mac_counters(stage_direction(stage, .tx), traffic.stage_number, traffic.mac_before.delta(after));
                report_mac_losses(traffic.stage_number, traffic.first, samples, windows);
            }
            for ([_]Link{ .tx, .rx, .ble }) |direction| {
                const enabled = if (direction == .ble) traffic.ble else traffic.mac != null;
                if (!enabled) continue;
                report_probes(direction, stage_direction(stage, direction), traffic.stage_number, traffic.first, samples, traffic.started, at, false) catch |err| remember_score(err);
            }
            try observed;
        },
    }
}

fn drain_stage_probes(traffic: *StageTraffic) !void {
    if (traffic.mac) |link| {
        _ = try service_mac(link, traffic.first, probe_batch.samples[0..traffic.offered], probe_batch.windows[0..traffic.offered], &traffic.mac_progress);
    }
    if (options.use_ble and traffic.ble) try Ble.service();
}

fn stage_direction(stage: Wifi.Stage, link: qualification.Probe.Link) []const u8 {
    const names = [3][3][]const u8{
        .{ "scan_154_tx", "scan_154_rx", "scan_ble_echo" },
        .{ "association_154_tx", "association_154_rx", "association_ble_echo" },
        .{ "dhcp_154_tx", "dhcp_154_rx", "dhcp_ble_echo" },
    };
    return names[@backingInt(stage)][@backingInt(link)];
}

fn offer_stage_probe(traffic: *StageTraffic, stage: Wifi.Stage, cutoff: u64) !void {
    errdefer qualification.mark_failure(@src().fn_name);
    const capacity = stage_probes[@backingInt(stage)];
    if (traffic.offered == capacity) return;
    const at = Wifi.reserve_stage_probe(stage, traffic.next, cutoff) orelse return;
    const seq = traffic.first + traffic.offered;
    if (traffic.mac != null) {
        probe_batch.windows[traffic.offered] = .{ .counters = .capture(traffic.mac_progress.rx_errors) };
    }
    probe_batch.samples[traffic.offered] = .{ .sent = at };
    traffic.offered += 1;
    traffic.next = at + qualification.WifiStartup.offer_period_us;
    if (traffic.mac) |link| {
        const request = qualification.ScoredFrame.encode(bench.frame(1, peer_154, seq, true, .{ 'Q', options.run }));
        try offer_mac(link, &.{ .bytes = &request, .channel = bench.channel, .csma_ca = false, .max_frame_retries = qualification.mac_frame_retries }, traffic.first, probe_batch.samples[0..traffic.offered], probe_batch.windows[0..traffic.offered], &traffic.mac_progress);
    }
    if (options.use_ble and traffic.ble) {
        const sent = if (traffic.mac == null) at else Wifi.reserve_stage_probe(stage, at, cutoff) orelse return;
        probe_batch.samples[traffic.offered - 1].ble_sent = sent;
        if (!try Ble.send_probe(options.run, seq))
            probe_batch.samples[traffic.offered - 1].unsent.set(@backingInt(Link.ble));
    }
}

fn now_us() u64 {
    return hal.time.get_time_since_boot().to_us();
}

fn interval(mac: ?bench.Interface, number: u8, peers_running: bool) !void {
    errdefer qualification.mark_failure(@src().fn_name);
    return score_interval(mac, number, options.use_wifi and peers_running, options.use_ble and peers_running, number == 1 or number == 3);
}

// Reserve the remaining one-byte tags for two Wi-Fi startup cycles.
const probes = if (options.use_wifi) 23 else 24;
const probe_period_us = Wifi.offer_period_us;
const wifi_startup_direction = "startup_wifi_udp_echo";
// Two maximum 4256 us PPDUs, ACK turnaround and service allowance.
// See esp-ieee802154.md §5, Symbol and PHY serialization and Our ACK in A.
const mac_settle_us = qualification.mac_admission_us;

const MacProgress = struct {
    submitted: u32 = 0,
    starts: u32 = 0,
    terminals: u32 = 0,
    rx_errors: RxErrors = @splat(0),
    tx_owner: ?usize = null,
};

fn drain_mac(link: bench.Interface, first: u8, samples: []qualification.Probe, windows: []MacWindow, progress: *MacProgress) !void {
    while (bench.poll_with_fault_log(link)) |event| switch (event) {
        .tx_started => progress.starts += 1,
        .tx_done => |done| {
            progress.terminals += 1;
            const owner = progress.tx_owner orelse return error.UnexpectedTerminal;
            progress.tx_owner = null;
            const window = &windows[owner];
            const observation = bench.Driver.probe_diagnostics.last_observation(&device);
            window.terminal = done.status;
            window.no_launch = done.timestamp_us == 0;
            window.pending_until = observation.pending_until;
            if (observation.cause) |cause| window.tx_cause = @tagName(cause);
            if (done.status == .acked) if (done.ack) |ack| {
                samples[owner].record(.tx, ack.timestamp_us);
                window.ack_pending = ack.bytes[0] & 0x10 != 0;
            };
            // Renew before any network operation. Receive defers behind a
            // live Pending window and keeps an already-owned frame intact.
            link.receive(bench.channel) catch |err| if (err != error.Busy) return err;
        },
        .rx => |frame| if (frame.fcs_ok and frame.ack_sent) {
            if (echo_sequence(frame.bytes)) |seq| {
                if (seq >= first and seq - first < samples.len)
                    samples[seq - first].record(.rx, frame.timestamp_us);
            }
        },
        .rx_error => |reason| progress.rx_errors[@backingInt(reason)] +|= 1,
        .fault => return error.RadioFault,
        else => {},
    };
    if (progress.tx_owner == null) try rearm_consumed_rx(link);
}

fn offer_mac(link: bench.Interface, request: *const bench.Interface.TxRequest, first: u8, samples: []qualification.Probe, windows: []MacWindow, progress: *MacProgress) !void {
    const owner = samples.len - 1;
    const seq: u8 = first + @as(u8, @intCast(owner));
    const startup = is_wifi_stage_mac(.tx, seq);
    const offer_deadline = samples[owner].sent + if (startup) qualification.observation_us else qualification.mac_rx_limits.max_us;
    // At most two startup offers can remain inside their observation windows.
    comptime {
        std.debug.assert(qualification.observation_us < 2 * qualification.WifiStartup.offer_period_us);
        std.debug.assert(qualification.mac_rx_limits.max_us < probe_period_us);
    }
    const deadline = now_us() + mac_settle_us;
    while (true) {
        try drain_mac(link, first, samples, windows, progress);
        const result = if (esp_ieee802154_echo_windows)
            device.transmit_for_echo(request, .{
                .sequence = seq,
                .deadline_us = offer_deadline,
                .response_us = qualification.mac_echo_us,
            })
        else
            link.transmit(request);
        result catch |err| {
            if (err != error.Busy) return err;
            if (now_us() >= deadline) {
                windows[owner].tx_cause = "admission_busy";
                windows[owner].no_launch = true;
                return;
            }
            bench.pause_ms(1);
            continue;
        };
        progress.tx_owner = owner;
        progress.submitted += 1;
        break;
    }
    const terminal_cutoff = if (startup)
        offer_deadline
    else
        now_us() + qualification.mac_tx_settle_us;
    while (progress.tx_owner != null) {
        try drain_mac(link, first, samples, windows, progress);
        if (progress.tx_owner == null) break;
        if (now_us() >= terminal_cutoff) return error.MissingTerminal;
        bench.pause_ms(1);
    }
}

fn service_mac(link: bench.Interface, first: u8, samples: []qualification.Probe, windows: []MacWindow, progress: *MacProgress) !bool {
    try drain_mac(link, first, samples, windows, progress);
    const at = now_us();
    const settling = device.probe_settling();
    close_mac_windows(samples, windows, progress, at, settling);
    return settling;
}

fn collect_echoes(comptime Network: type, direction: Link, first: u8, samples: []qualification.Probe) void {
    for (samples, first..) |*sample, seq| {
        if (sample.sent_for(direction) == null) continue;
        if (Network.probe_completion(options.run, @intCast(seq))) |receipt| sample.record(direction, receipt.at);
    }
}

fn observe_probes(mac: ?bench.Interface, ble_running: bool, first: u8, samples: []qualification.Probe, windows: []MacWindow, progress: *MacProgress) !void {
    const last = samples[samples.len - 1];
    const cutoff = @max(last.sent, last.ble_sent orelse 0, last.wifi_sent orelse 0) + qualification.observation_us;
    while (true) {
        const closing = now_us() > cutoff;
        if (options.use_wifi) Wifi.service();
        if (options.use_ble and ble_running) try Ble.service();
        const settling = if (mac) |link| try service_mac(link, first, samples, windows, progress) else false;
        if (closing) {
            if (!settling) break;
            if (now_us() > cutoff + mac_settle_us) return error.ProbeDrainTimeout;
        }
        bench.pause_ms(1);
    }
}

fn score_interval(mac: ?bench.Interface, number: u8, wifi_running: bool, ble_running: bool, survivor: bool) !void {
    errdefer qualification.mark_failure(@src().fn_name);
    if (register_bench) if (mac) |link| {
        try link.sleep();
        try device.bench_coex_policy(if (number == 4) 1 else @truncate(number));
    };
    if (mac) |link| try link.set_rx_on_when_idle(false);
    const start = now_us();
    const first = number * probes;
    const samples = &probe_batch.samples;
    const windows = &probe_batch.windows;
    var progress: MacProgress = .{};
    var offered: usize = 0;
    var end = start;
    const mac_start = if (mac != null) MacCounters.capture(progress.rx_errors) else null;
    const observed = run_interval(mac, wifi_running, ble_running, first, samples, windows, &progress, &offered, &end);
    const offered_samples = samples[0..offered];
    const offered_windows = windows[0..offered];
    if (options.use_wifi and wifi_running) collect_echoes(Wifi, .wifi, first, offered_samples);
    if (options.use_ble and ble_running) collect_echoes(Ble, .ble, first, offered_samples);
    if (mac != null) {
        mac_offered += offered;
        const after = MacCounters.capture(progress.rx_errors);
        report_mac_counters("154", number, mac_start.?.delta(after));
        report_mac_losses(number, first, offered_samples, offered_windows);
        var requests_acked: u32 = 0;
        var acks_pending: u32 = 0;
        var pending_responses: u32 = 0;
        for (offered_samples, offered_windows, first..) |sample, window, seq| {
            if (seq & 1 == 0) continue;
            if (window.terminal == .acked) requests_acked += 1;
            if (window.ack_pending) acks_pending += 1;
            if (window.pending_until) |cutoff| {
                if (sample.arrivals[@backingInt(Link.rx)]) |at| {
                    if (at < cutoff) pending_responses += 1;
                }
            }
        }
        check("terminal_accounting", progress.terminals == progress.submitted and progress.starts <= progress.terminals) catch |err| remember_score(err);
        std.log.info("COEX pending evidence interval={d} requests_acked={d} acks_pending={d} responses_acked={d}", .{
            number, requests_acked, acks_pending, pending_responses,
        });
        check("pending_response", pending_responses != 0) catch |err| remember_score(err);
    }
    for (probe_links, link_names) |direction, name| {
        const enabled = switch (direction) {
            .tx, .rx => mac != null,
            .ble => options.use_ble and ble_running,
            .wifi => options.use_wifi and wifi_running,
        };
        if (!enabled) continue;
        var split: u8 = 0;
        var window_start = start;
        if (direction == .wifi) if (qualification.wifi_startup_stage(number, 0)) |stage| {
            split = @intCast(@min(offered_samples.len, qualification.wifi_startup_offer_count));
            window_start = if (split < offered_samples.len) offered_samples[split].wifi_sent orelse offered_samples[split].sent else end;
            const startup_start = if (split != 0) offered_samples[0].wifi_sent orelse start else start;
            const startup_end = qualification.wifi_startup_progress_end(startup_start, end);
            report_probes(.wifi, wifi_startup_direction, stage, first, offered_samples[0..split], startup_start, startup_end, true) catch |err| remember_score(err);
        };
        report_probes(direction, name, number, first + split, offered_samples[split..], window_start, end, survivor) catch |err| remember_score(err);
    }
    try observed;
}

fn run_interval(mac: ?bench.Interface, wifi_running: bool, ble_running: bool, first: u8, samples: []qualification.Probe, windows: []MacWindow, progress: *MacProgress, offered: *usize, end: *u64) !void {
    errdefer end.* = now_us();
    for (samples, 0..) |*sample, index| {
        const seq = first + @as(u8, @intCast(index));
        const data_request = seq & 1 != 0;
        const sent = now_us();
        sample.* = .{ .sent = sent };
        offered.* += 1;
        if (mac) |link| {
            windows[index] = .{ .counters = .capture(progress.rx_errors) };
            var request = bench.frame(1, peer_154, seq, true, .{ 'Q', options.run });
            const ordinary = qualification.ScoredFrame.encode(request);
            request[0] = 0x63;
            request[9] = 4;
            try offer_mac(link, &.{
                .bytes = if (data_request) request[0..10] else &ordinary,
                .channel = bench.channel,
                .csma_ca = seq & 2 != 0,
                .max_csma_backoffs = qualification.mac_csma_backoffs,
                .max_frame_retries = qualification.mac_frame_retries,
            }, first, samples[0 .. index + 1], windows[0 .. index + 1], progress);
        }
        if (options.use_wifi and wifi_running) {
            const offered_at = now_us();
            sample.wifi_sent = offered_at;
            if (!Wifi.send_probe(options.run, seq, offered_at)) sample.unsent.set(@backingInt(Link.wifi));
        }
        if (options.use_ble and ble_running) {
            sample.ble_sent = now_us();
            if (!try Ble.send_probe(options.run, seq)) sample.unsent.set(@backingInt(Link.ble));
        }
        while (now_us() < sent + probe_period_us) {
            if (options.use_wifi and wifi_running) Wifi.service();
            if (mac) |link| _ = try service_mac(link, first, samples[0 .. index + 1], windows[0 .. index + 1], progress);
            if (options.use_ble and ble_running) try Ble.service();
            bench.pause_ms(1);
        }
    }
    end.* = now_us();
    // Keep receiving across subsequent offers and through the final observation edge.
    try observe_probes(mac, ble_running, first, samples, windows, progress);
}

fn counter_delta(comptime count: usize, before: [count]u32, after: [count]u32) [count]u32 {
    var delta: [count]u32 = undefined;
    for (&delta, before, after) |*entry, first, last| entry.* = last -| first;
    return delta;
}

fn report_mac_counters(direction: []const u8, number: u8, counters: MacCounters) void {
    std.log.info("COEX arbiter run={d} direction={s} interval={d} latch_delta={any} hardware_delta={any} peer_expiry_delta={d} crc_data={d} crc_peer_ack={d}", .{
        options.run, direction, number, counters.latches, counters.hardware, counters.peer_expiries, counters.crc_data, counters.crc_peer_ack,
    });
}

fn echo_sequence(bytes: []const u8) ?u8 {
    if (!qualification.ScoredFrame.valid(bytes) or std.mem.readInt(u16, bytes[7..9], .little) != peer_154 or
        bytes[9] != 'E' or bytes[10] != options.run) return null;
    return bytes[2] ^ 0x40;
}

fn rearm_consumed_rx(link: bench.Interface) !void {
    if (link.state() == .sleep) link.receive(bench.channel) catch |err| if (err != error.Busy) return err;
}

fn endpoint_summary(link: bench.Interface) !void {
    errdefer qualification.mark_failure(@src().fn_name);
    peer_summary_attempted = true;
    // A summary is an idempotent read of the peer's sequence counters.
    // Keep control-plane retries outside the scored traffic intervals.
    try link.set_rx_on_when_idle(true);
    const seq = qualification.PeerLossEvidence.first_request_seq;
    const first = try request_summary_page(link, seq);
    const second = try request_summary_page(link, seq + 1);
    const complete = first.complete and second.complete;
    const pass = first.unique != 0 and first.unique <= mac_offered and first.echoes != 0 and first.echoes <= first.unique and
        first.unique == second.unique and first.echoes == second.echoes;
    bench.check(options.suite, "peer_summary", pass, "run={d} direction=154_peer seq={d} offered={d} unique={d} echoed={d} complete={}", .{
        options.run, seq + 1, mac_offered, first.unique, first.echoes, complete,
    });
    if (!pass) return error.PeerSummaryInvalid;
    const evidence: qualification.PeerLossEvidence = .{ .pages = .{ first.payload, second.payload }, .complete = complete };
    check_peer_losses(&evidence) catch |err| remember_score(err);
}

fn request_summary_page(link: bench.Interface, seq: u8) !EndpointSummaryPage {
    const request = bench.frame(1, peer_154, seq, true, .{ 'S', options.run });
    // Budget both control sends, the peer's turnaround guard, and one
    // poll at either endpoint. Each retry is a new single-attempt MAC send.
    const attempt_us = 2 * coex_control.retirement_us + qualification.mac_turnaround_guard_us + 2 * 1_000;
    var receipt: EndpointSummaryReceipt = .{ .seq = seq, .start = now_us() };
    var acknowledged = false;
    // IEEE 802.15.4-2020 MAC PIB default macMaxFrameRetries is three.
    for (0..1 + 3) |attempt| {
        try rearm_consumed_rx(link);
        receipt.deadline = now_us() + attempt_us;
        const crc_before = bench.Driver.probe_diagnostics.crc_reject_counts(&device);
        defer coex_bench.log_coex_crc(&device, crc_before, options.run, "summary_exchange");
        const attempt_result = try coex_bench.send_settled_observed(link, &request, &receipt);
        const status = if (attempt_result.terminal) |terminal| terminal.status else null;
        acknowledged = acknowledged or status == .acked;
        while (now_us() < receipt.deadline) {
            while (bench.poll_with_fault_log(link)) |event| {
                if (event == .fault) return error.RadioFault;
                receipt.observe(event);
            }
            if (acknowledged and receipt.page != null) break;
            try rearm_consumed_rx(link);
            bench.pause_ms(1);
        }
        std.log.info("COEX peer_summary_request run={d} seq={d} attempt={d} terminal={?t} response={} matching_unacked={d}", .{
            options.run, seq, attempt + 1, status, receipt.page != null, receipt.unacked,
        });
        if (acknowledged and receipt.page != null) break;
    }
    const request_check = check("peer_summary_request", acknowledged);
    const page = receipt.page orelse {
        bench.check(options.suite, "peer_summary", false, "run={d} direction=154_peer seq={d}", .{ options.run, seq });
        return error.PeerSummaryTimeout;
    };
    try request_check;
    return page;
}

fn check_peer_losses(evidence: ?*const qualification.PeerLossEvidence) !void {
    var unknown = false;
    for ([_]Link{ .tx, .rx }, [_]std.StaticBitSet(256){ unresolved_tx, unresolved_rx }) |direction, missing| {
        var iter = missing.iterator(.{});
        while (iter.next()) |seq| {
            const evidence_for_seq = if (evidence) |summary| summary.get(@intCast(seq)) else null;
            const cause = if (evidence_for_seq) |failure| (if (failure.explains(direction)) failure else null) else null;
            const startup = is_wifi_stage_mac(direction, seq);
            const request_unobserved = direction == .rx and launched_request_breaks.isSet(seq) and
                if (evidence) |summary| summary.confirms_unobserved(@intCast(seq)) else false;
            const peer_cause: ?[]const u8 = if (cause) |failure|
                if (direction == .tx and (!startup or failure.is_coex())) @tagName(failure) else null
            else
                null;
            const recorded: ?[]const u8 = peer_cause orelse if (request_unobserved) @as([]const u8, "peer_request_unobserved") else null;
            std.log.info("COEX peer_loss_evidence run={d} direction={t} seq={d} cause={s}", .{
                options.run, direction, seq, recorded orelse if (cause) |failure| @tagName(failure) else "unknown",
            });
            unknown = unknown or recorded == null;
        }
    }
    unresolved_tx = .empty;
    unresolved_rx = .empty;
    launched_request_breaks = .empty;
    if (options.qualify and unknown) try qualification.require_loss_cause(null);
}

fn report_remaining_peer_evidence() void {
    if (options.use_ieee802154 and mac_offered != 0 and !peer_summary_attempted) {
        const link = device.ieee802154_radio();
        if (link.state() != .disabled) {
            endpoint_summary(link) catch |err|
                std.log.warn("COEX peer_summary after failure error={t}", .{err});
        }
    }
    check_peer_losses(null) catch |err| remember_score(err);
}

const EndpointSummaryPage = struct { unique: u8, echoes: u8, complete: bool, payload: qualification.PeerLossEvidence.WirePage };

const EndpointSummaryReceipt = struct {
    seq: u8,
    start: u64,
    deadline: u64 = 0,
    unacked: u8 = 0,
    page: ?EndpointSummaryPage = null,

    pub fn observe(self: *EndpointSummaryReceipt, event: bench.Interface.Event) void {
        if (event != .rx or !event.rx.fcs_ok) return;
        const bytes = event.rx.bytes;
        if (bytes.len != 14 + @sizeOf(qualification.PeerLossEvidence.WirePage) or bytes[13] > 1 or
            bytes[2] != self.seq or std.mem.readInt(u16, bytes[7..9], .little) != peer_154 or
            bytes[9] != qualification.PeerLossEvidence.response_marker or bytes[10] != options.run) return;
        const at = event.rx.timestamp_us orelse now_us();
        if (qualification.echo_latency(self.start, at, self.deadline) == null) return;
        if (!event.rx.ack_sent) {
            self.unacked +|= 1;
        } else if (self.page == null) {
            self.page = .{ .unique = bytes[11], .echoes = bytes[12], .complete = bytes[13] == 1, .payload = bytes[14..][0..@sizeOf(qualification.PeerLossEvidence.WirePage)].* };
        }
    }
};

fn run_triple() !void {
    errdefer qualification.mark_failure(@src().fn_name);
    shared_heap = try .init(&shared_storage);
    try radio.attach_shared_heap(&shared_heap);
    const allocator = shared_heap.heap.allocator();
    var link: ?bench.Interface = null;
    var ble_running = false;
    for (options.start_order) |protocol| switch (protocol) {
        'z' => if (options.use_ieee802154) {
            try device.init(allocator);
            const mac = device.ieee802154_radio();
            mac.set_pan_id(bench.pan);
            mac.set_short_address(1);
            try mac.set_tx_power(coex_bench.interop_tx_power);
            try mac.set_rx_on_when_idle(false);
            try mac.enable();
            try mac.receive(bench.channel);
            try wait_for_154_peer(mac);
            link = mac;
        },
        'w' => if (options.use_wifi) try Wifi.start_monitored(allocator, wifi_stage_monitor(link, ble_running), null),
        'b' => if (options.use_ble) {
            try Ble.start(allocator);
            ble_running = true;
        },
        else => unreachable,
    };
    try score_interval(link, 0, options.use_wifi, options.use_ble, false);
    if (options.use_wifi and (options.use_ble or link != null)) {
        try Wifi.pause();
        try score_interval(link, 1, false, options.use_ble, true);
        try Wifi.resume_monitored(wifi_stage_monitor(link, options.use_ble));
        try score_interval(link, 2, true, options.use_ble, false);
    }
    if (options.use_ble and (options.use_wifi or link != null)) {
        try Ble.stop();
        try score_interval(link, 3, options.use_wifi, false, true);
        try Ble.start(allocator);
        try score_interval(link, 4, options.use_wifi, true, false);
    }
    if (link) |mac| {
        if (use_peer) {
            try mac.disable();
            try score_interval(null, 5, options.use_wifi, options.use_ble, true);
            try mac.enable();
            try score_interval(mac, 6, options.use_wifi, options.use_ble, false);
        }
    }
    // Scoring is complete. Keep the 802.15.4 owner alive while retiring
    // the competing producers, then read the peer's retained ledger.
    if (options.use_ble) try Ble.stop();
    if (options.use_wifi) try Wifi.stop();
    if (link) |mac| {
        try endpoint_summary(mac);
        try mac.disable();
        while (bench.poll_with_fault_log(mac)) |event| {
            if (event == .fault) return error.RadioFault;
        }
        try device.deinit();
    }
}
