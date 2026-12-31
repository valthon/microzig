//! HP lifecycle and foreground delivery for a paired ESP32-C6 LP image.
const std = @import("std");
const microzig = @import("microzig");
const abi = @import("lp_companion_abi.zig");
const shared = @import("lp_companion_shared.zig");
const config = @import("lp_companion_config.zig");
const clocks = @import("clocks/sleep_c6.zig");
const power = @import("pmu_c6.zig");
const p = shared.p;
const pmu = shared.pmu;
const mem = shared.memory;
const time = microzig.hal.time;

pub const Descriptor = abi.Descriptor;
pub const descriptor = config.descriptor;
pub const Cause = abi.Cause;
pub const FaultRecord = abi.FaultRecord;
pub const FaultKind = abi.FaultKind;
pub const Result = struct { sequence: u32, payload: [4]u32 };
pub const Fault = union(enum) { none, record: FaultRecord, fault_record_unavailable };
pub const Phase = enum { boot, awake, entering, unknown, stopping, stop_requested, preflight_failed, cold_setup_failed };
pub const Error = error{ Busy, LpResetRequired, InvalidImage, UnsupportedClock, InvalidBaud, InvalidTiming, Timeout, DebuggerAttached, ResourceOwned };
pub const BootEvidence = struct {
    reset: u5,
    before: u32,
    after: u32,
    store9: u32,
    lp_interrupts: u32,
    hp_interrupts: u32,
    ext1_pins: u8,
    classification: abi.Boot,
    cause: Cause,
};

const irq: microzig.cpu.Interrupt = .interrupt31;
const image = microzig.options.hal.lp_companion_image;
const expected_crc = crc: {
    @setEvalBranchQuota(40_000);
    break :crc abi.image_crc(image, descriptor);
};
const deadline_us = 10_000;
var phase: Phase = .boot;
var boot_evidence: ?BootEvidence = null;
var startup_error: ?Error = null;
var software_pending = false;
var exception_pending = false;
var cold_setup = false;
var preflight_complete = false;

fn capture_boot() callconv(.c) void {
    const cs = microzig.interrupt.enter_critical_section();
    defer cs.leave();
    if (boot_evidence != null) return;
    const reset = p.LP_CLKRST.RESET_CAUSE.read().RESET_CAUSE;
    const rev0 = abi.is_revision_zero(@bitCast(p.EFUSE.RD_MAC_SPI_SYS_3.read()));
    const classification: abi.Boot = if (abi.is_cold_reset(reset, rev0)) .cold else abi.classify(reset, rev0, mem.header, expected_crc);
    config.bench("before_boot_capture", .{classification});
    const before = pmu.SLP_WAKEUP_STATUS0.read().WAKEUP_CAUSE;
    const store9 = @as(u32, @bitCast(p.LP_AON.STORE9.read()));
    const hp_interrupts = @as(u32, @bitCast(pmu.INT_RAW.read()));
    const lp_interrupts = @as(u32, @bitCast(pmu.LP_INT_RAW.read()));
    const ext1_pins = p.LP_AON.EXT_WAKEUP_CNTL.read().EXT_WAKEUP_STATUS;
    const after = pmu.SLP_WAKEUP_STATUS0.read().WAKEUP_CAUSE;
    shared.fence();
    boot_evidence = .{
        .reset = reset,
        .before = before,
        .after = after,
        .store9 = store9,
        .lp_interrupts = lp_interrupts,
        .hp_interrupts = hp_interrupts,
        .ext1_pins = ext1_pins,
        .classification = classification,
        .cause = abi.decode(classification, before, after, store9, classification == .deep_attach and mem.sequence != mem.header.consumed, descriptor.pmu_sleep, ext1_pins),
    };
}

pub fn test_capture_cold_boot() void {
    if (!@hasDecl(microzig, "test_companion_periods")) @compileError("sleep recording backend required");
    phase = .boot;
    boot_evidence = null;
    startup_error = null;
    preflight_complete = false;
    capture_boot();
}

pub fn startup_phase() Phase {
    return phase;
}

pub fn boot() BootEvidence {
    return boot_evidence.?;
}

pub fn startup_result() Error!void {
    if (startup_error) |err| return err;
    if (phase == .boot) return error.Busy;
}

pub fn init_sequence(clock: microzig.hal.clocks.Config) void {
    {
        const cs = microzig.interrupt.enter_critical_section();
        defer cs.leave();
        if (phase != .boot or boot_evidence == null) return;
        microzig.hal.cache.init();
        @import("wdt/esp32_c6.zig").disable_at_boot();
        clock.apply();
        @import("system/esp32_c6.zig").init_companion_hp();
        time.init();
        if (comptime config.hp_bench and config.bench_has("skip_lp_startup")) {
            if (@import("root").lp_companion_bench.skip_lp_startup()) {
                phase = .unknown;
                startup_error = error.LpResetRequired;
                return;
            }
        }

        finish_startup() catch |err| {
            startup_error = err;
            phase = if (boot().classification != .cold) .unknown else if (preflight_complete) .cold_setup_failed else .preflight_failed;
            return;
        };
    }
    if (microzig.options.hal.recover_usb_at_startup)
        microzig.hal.wdt.Rtc.recover_usb_at_startup();
    microzig.hal.usb_serial_jtag.init_interrupt();
    if (microzig.options.hal.rtos.enable)
        microzig.hal.rtos.init();
}

fn finish_startup() Error!void {
    try start_or_attach();
    phase = .awake;
    config.bench("before_startup_delivery", .{});
    arm_delivery();
    config.bench("after_startup_delivery", .{});
    microzig.cpu.interrupt.map(.pmu, irq);
    microzig.cpu.interrupt.enable(irq);
}

fn start_or_attach() Error!void {
    switch (boot().classification) {
        .unknown => return error.LpResetRequired,
        .attach, .deep_attach => {
            const aon = p.LP_AON;
            const selected = aon.EXT_WAKEUP_CNTL.read().EXT_WAKEUP_SEL;
            aon.GPIO_HOLD0.modify(.{ .GPIO_HOLD0 = aon.GPIO_HOLD0.read().GPIO_HOLD0 & ~@as(u32, selected & descriptor.ext1) });
            shared.fence();
            aon.EXT_WAKEUP_CNTL.modify(.{ .EXT_WAKEUP_SEL = selected & ~descriptor.ext1, .EXT_WAKEUP_STATUS_CLR = 0 });
            @import("wdt/esp32_c6.zig").disable_lp_at_startup();
            return;
        },
        .cold => {},
    }

    if (!abi.valid_image(image, descriptor)) return error.InvalidImage;
    if (p.LP_CLKRST.LP_CLK_CONF.read().SLOW_CLK_SEL > 1) return error.UnsupportedClock;
    if (comptime descriptor.uart != null or descriptor.i2c)
        try abi.validate_peripheral_revision(descriptor, p.EFUSE.RD_MAC_SPI_SYS_3.raw);
    // calibrate() touches only HP-facing routing and restores it on exit.
    const periods = try clocks.calibrate();
    const hz: u32 = @intCast((@as(u64, 1_000_000) << 19) / periods.fast);
    if (descriptor.uart) |selected| {
        const divider = (@as(u64, hz) * 16) / selected.baud;
        if (divider < 16 or divider > 0xffff) return error.InvalidBaud;
    }
    const i2c_hz = 50_000;
    if (descriptor.i2c and (hz / i2c_hz / 2 < 10 or hz / i2c_hz / 2 > 256))
        return error.InvalidTiming;
    try power.validate_companion_clock(periods);

    preflight_complete = true;
    mem.header.magic = 0;
    shared.fence();
    p.LP_AON.LPBUS.modify(.{ .FAST_MEM_MUX_SEL = 0, .FAST_MEM_MUX_SEL_UPDATE = 1 });
    const counter = microzig.hal.systimer.unit(0);
    const started = try counter.try_read();
    while (p.LP_AON.LPBUS.read().FAST_MEM_MUX_SEL_STATUS != 0)
        if ((try counter.try_read()) -% started >= deadline_us * microzig.hal.systimer.ticks_per_us())
            return error.Timeout;

    cold_setup = true;
    defer cold_setup = false;
    @import("system/esp32_c6.zig").reset_etm_cold();
    p.LP_APM0.FUNC_CTRL.write(.{});
    p.LP_APM.FUNC_CTRL.write(.{});
    p.LP_TEE.M0_MODE_CTRL.modify(.{ .M0_MODE = 0 });
    @import("clocks/esp32_c6.zig").init_lp_fast();
    @import("wdt/esp32_c6.zig").disable_lp_at_startup();
    try @import("pmu_analog_c6.zig").give_regulators_to_pmu();
    p.LP_TIMER.UPDATE.write(.{});
    try power.apply_companion_cold(periods, boot().reset == 1);

    const debug = descriptor.debug_pmu_sleep and debugger_attached();
    // The private word records the cold choice across HP-only resets.
    const ram: [*]volatile u32 = if (@hasDecl(microzig, "test_companion_ram"))
        &microzig.test_companion_ram
    else
        @ptrFromInt(abi.sram_base);
    for (0..0x3fe0 / 4) |index| ram[index] = 0;
    for (0..(image.len + 3) / 4) |index| {
        var bytes: [4]u8 = @splat(0);
        const start = index * 4;
        const len = @min(image.len - start, 4);
        @memcpy(bytes[0..len], image[start..][0..len]);
        ram[index] = std.mem.readInt(u32, &bytes, .little);
    }
    shared.debug_resume.* = @intFromBool(debug);
    sleep_periods.* = periods;
    mem.header.version = abi.version;
    mem.header.crc = expected_crc;
    p.LP_AON.STORE9.write(.{ .LP_AON_STORE9 = 1 });
    @import("lp_timer_park.zig").park();
    p.LP_TIMER.LP_INT_ENA.write(.{});
    p.LP_TIMER.LP_INT_CLR.write(.{ .MAIN_TIMER_LP_INT_CLR = 1 });
    p.LP_PERI.MEM_CTRL.modify(.{ .UART_WAKEUP_EN = 0 });
    try configure_peripherals(hz, i2c_hz);
    p.LP_PERI.CPU.modify(.{ .LPCORE_DBGM_UNAVALIABLE = 0 });
    pmu.HP_INT_CLR.write(.{ .SW_INT_CLR = 1, .LP_CPU_EXC_INT_CLR = 1 });
    pmu.LP_INT_CLR.write(.{ .HP_SW_TRIGGER_INT_CLR = 1 });
    pmu.LP_INT_ENA.write(.{ .HP_SW_TRIGGER_INT_ENA = 1 });
    pmu.LP_CPU_PWR0.modify(.{
        .LP_CPU_FORCE_STALL = 0,
        .LP_CPU_SLP_STALL_FLAG_EN = 1,
        .LP_CPU_SLP_STALL_EN = 1,
        .LP_CPU_SLP_RESET_EN = @intFromBool(!debug),
    });
    pmu.LP_CPU_PWR1.write(.{ .LP_CPU_WAKEUP_EN = shared.hardware_wake_sources() });
    shared.ring_lp();
    shared.fence();
    mem.header.magic = abi.magic;
    shared.fence();
}

const sleep_periods: *volatile clocks.Periods = if (@hasDecl(microzig, "test_companion_periods"))
    &microzig.test_companion_periods
else
    @ptrFromInt(0x5000_3fd4);

pub fn test_sleep_context(test_phase: Phase) void {
    if (!@hasDecl(microzig, "test_companion_periods")) @compileError("sleep recording backend required");
    phase = test_phase;
    cold_setup = false;
    boot_evidence = .{
        .reset = 1,
        .before = 0,
        .after = 0,
        .store9 = 0,
        .lp_interrupts = 0,
        .hp_interrupts = 0,
        .ext1_pins = 0,
        .classification = .cold,
        .cause = abi.decode(.cold, 0, 0, 0, false, false, 0),
    };
}

pub fn debugger_attached() bool {
    // ESP-IDF v6.1.1 assist_debug_ll.h:132–135 and lp_core.c:139–169.
    return p.ASSIST_DEBUG.C0RE_0_DEBUG_MODE.read().CORE_0_DEBUG_MODULE_ACTIVE != 0;
}

fn configure_peripherals(hz: u32, i2c_hz: u32) Error!void {
    const pad = @import("lp_io.zig");
    p.LP_AON.EXT_WAKEUP_CNTL.modify(.{ .EXT_WAKEUP_SEL = 0, .EXT_WAKEUP_STATUS_CLR = 0 });
    p.LP_AON.GPIO_HOLD0.modify(.{ .GPIO_HOLD0 = 0 });
    p.LP_PERI.CLK_EN.modify(.{ .LP_IO_CK_EN = 1 });
    inline for (0..8) |pin| {
        const bit = @as(u8, 1) << pin;
        if ((descriptor.inputs | descriptor.outputs | descriptor.ext1) & bit != 0)
            pad.apply_cold(pin, .{
                .input = (descriptor.inputs | descriptor.ext1) & bit != 0,
                .output = descriptor.outputs & bit != 0,
                .pull = if (descriptor.pull_up & bit != 0) .up else if (descriptor.pull_down & bit != 0) .down else .none,
            });
        if ((descriptor.rising | descriptor.falling) & bit != 0) {
            const reg = &@field(p.LP_IO, std.fmt.comptimePrint("PIN{d}", .{pin}));
            reg.modify(.{ .INT_TYPE = if (descriptor.rising & bit != 0) (if (descriptor.falling & bit != 0) 3 else 1) else 2, .WAKEUP_ENABLE = 1 });
        }
    }
    if (descriptor.uart) |selected| {
        try @import("lp_uart.zig").apply_cold(.{ .baud = selected.baud, .source_hz = hz }, 100_000);
        if (selected.match) |pattern| try @import("lp_uart.zig").configure_match(pattern);
    }
    if (descriptor.i2c)
        try @import("lp_i2c.zig").apply_cold(.{ .source_hz = hz, .bus_hz = i2c_hz });
    if (descriptor.rising | descriptor.falling != 0) {
        // Hardware issue: without this clock LP_IO.STATUS never latches, so
        // neither the LP interrupt nor the LP wake fires. ESP-IDF v6.1.1
        // esp_hal_gpio/esp32c6 rtc_io_ll.h, rtcio_ll_intr_enable().
        p.LP_IO.DATE.modify(.{ .CLK_EN = 1 });
        shared.fence();
        p.LP_IO.STATUS_W1TC.write(.{ .STATUS_W1TC = descriptor.rising | descriptor.falling });
    }
}

pub fn require_watchdog_startup() void {
    require_initializing();
    switch (boot().classification) {
        .attach, .deep_attach => {},
        .cold => require_cold_setup(),
        .unknown => @panic("ESP32-C6 LP resource owned or identity unknown"),
    }
}

pub fn require_initializing() void {
    if (phase != .boot or boot_evidence == null or microzig.interrupt.globally_enabled())
        @panic("ESP32-C6 LP resource owned or identity unknown");
}

pub fn require_cold_setup() void {
    if (!cold_setup or microzig.interrupt.globally_enabled()) @panic("ESP32-C6 LP resource owned or identity unknown");
}

fn check_pad_access(pin: u5) Error!void {
    if (pin >= 8) return;
    if (phase != .awake or descriptor.lp_pads() & (@as(u8, 1) << @as(u3, @intCast(pin))) != 0)
        return error.ResourceOwned;
}

pub fn require_pad_access(pin: u5) void {
    check_pad_access(pin) catch @panic("ESP32-C6 LP resource owned or identity unknown");
}

/// Whether `require_hp_owned_lp_access` passes under an interrupt mask.
pub inline fn hp_owns_lp_access() bool {
    return phase == .awake;
}

/// Inline: the BLE controller's random hook calls this from RAM.
pub inline fn require_hp_owned_lp_access() void {
    if (phase != .awake or microzig.interrupt.globally_enabled()) fail_lp_access();
}

noinline fn fail_lp_access() noreturn {
    @branchHint(.cold);
    @panic("ESP32-C6 LP resource owned or identity unknown");
}

fn deadline() microzig.drivers.time.Deadline {
    return .init_relative(time.get_time_since_boot(), .from_us(deadline_us));
}

fn require_awake() Error!void {
    switch (phase) {
        .awake => {},
        .boot, .entering, .stopping => return error.Busy,
        .unknown, .stop_requested, .preflight_failed, .cold_setup_failed => return error.LpResetRequired,
    }
}

pub fn begin_sleep() Error!clocks.Periods {
    if (microzig.interrupt.globally_enabled()) unreachable;
    try require_awake();
    if (debugger_attached() or shared.debug_resume.* != 0) return error.DebuggerAttached;
    phase = .entering;
    return sleep_periods.*;
}

pub fn finish_sleep() void {
    if (phase != .entering or microzig.interrupt.globally_enabled()) unreachable;
    config.bench("before_rollback_delivery", .{});
    arm_delivery();
    config.bench("after_rollback_delivery", .{});
    phase = .awake;
}

fn hp_irq(_: *microzig.cpu.TrapFrame) callconv(.c) void {
    const cs = microzig.interrupt.enter_critical_section();
    defer cs.leave();
    if (phase != .awake) return;
    const status = pmu.HP_INT_ST.read();
    if (status.SW_INT_ST != 0) software_pending = true;
    if (status.LP_CPU_EXC_INT_ST != 0) exception_pending = true;
    if (software_pending or exception_pending)
        pmu.HP_INT_ENA.modify(.{ .SW_INT_ENA = @intFromBool(!software_pending), .LP_CPU_EXC_INT_ENA = @intFromBool(!exception_pending) });
    config.bench("on_hp_irq", .{ status.SW_INT_ST != 0, status.LP_CPU_EXC_INT_ST != 0 });
}

fn arm_delivery() void {
    const raw = pmu.INT_RAW.read();
    software_pending = raw.SW_INT_RAW != 0;
    exception_pending = raw.LP_CPU_EXC_INT_RAW != 0;
    pmu.HP_INT_ENA.modify(.{ .SW_INT_ENA = @intFromBool(!software_pending), .LP_CPU_EXC_INT_ENA = @intFromBool(!exception_pending) });
}

pub fn kick(input: u32) Error!void {
    const cs = microzig.interrupt.enter_critical_section();
    defer cs.leave();
    try require_awake();
    mem.input = input;
    shared.ring_lp();
}

pub fn wake() Error!void {
    const cs = microzig.interrupt.enter_critical_section();
    defer cs.leave();
    try require_awake();
    shared.ring_lp();
}

pub fn drain() Error!?Result {
    const cs = microzig.interrupt.enter_critical_section();
    defer cs.leave();
    try require_awake();
    const latch = pmu.INT_RAW.read().SW_INT_RAW != 0;
    shared.fence();
    const sequence = mem.sequence;
    const consumed = mem.header.consumed;
    var result: ?Result = null;
    switch (abi.result_action(latch, sequence, consumed)) {
        .wait => return null,
        .clear => {},
        .consume => {
            result = .{ .sequence = sequence, .payload = mem.payload };
            shared.fence();
            mem.header.consumed = sequence;
            shared.fence();
            config.bench("after_consumption", .{});
        },
    }
    shared.fence();
    pmu.HP_INT_CLR.write(.{ .SW_INT_CLR = 1 });
    shared.fence();
    software_pending = false;
    pmu.HP_INT_ENA.modify(.{ .SW_INT_ENA = 1 });
    config.bench("after_drain_delivery", .{});
    shared.ring_lp();
    return result;
}

pub fn fault() Error!Fault {
    try require_awake();
    if (!fault_pending()) return .none;
    const limit = deadline();
    while (mem.fault.state != @backingInt(abi.FaultState.committed))
        if (limit.is_reached_by(time.get_time_since_boot())) return .fault_record_unavailable;
    shared.fence();
    return .{ .record = mem.fault };
}

fn fault_pending() bool {
    const cs = microzig.interrupt.enter_critical_section();
    defer cs.leave();
    return exception_pending or pmu.INT_RAW.read().LP_CPU_EXC_INT_RAW != 0 or boot().cause.trap;
}

/// Request LP PMU sleep and close the wake-mask write window.
/// Returns DebuggerAttached for the debug-resume profile or an active debugger.
/// Reuse requires an LP-domain reset.
pub fn stop() Error!void {
    const cs = microzig.interrupt.enter_critical_section();
    defer cs.leave();
    if (phase == .stopping or phase == .stop_requested) return;
    try require_awake();
    if (descriptor.debug_pmu_sleep or debugger_attached()) return error.DebuggerAttached;
    microzig.cpu.interrupt.map(.pmu, null);
    mem.header.magic = 0;
    shared.fence();
    phase = .stopping;
    config.bench("after_stop_invalidation", .{});
    config.bench("before_stop_wake_mask", .{});
    shared.stop_submitted.* = 1;
    shared.fence();
    // TRM v1.2 §3.9.2 and register 12.55. Mask wake in the same write
    // as the sleep strobe, including when LP is already asleep.
    pmu.LP_CPU_PWR1.write(.{ .LP_CPU_WAKEUP_EN = 0, .LP_CPU_SLEEP_REQ = 1 });
    shared.fence();
    // LP_FAST is RC_FAST (TRM §8.2.4.2). Use twice its retained,
    // calibrated Q13.19 period and round strictly up to whole microseconds.
    const window_q19 = 2 * shared.sleep_request_cycles * @as(u64, sleep_periods.fast);
    const window_us = (window_q19 >> 19) + 1;
    // Keep the existing factor-of-two margin for LP bus timing.
    microzig.hal.rom.functions.ets_delay_us(@intCast(2 * window_us));
    // An LP request that sampled the old mask could have overwritten the
    // first clear. Requests that observe stop_submitted write a zero mask.
    config.bench("before_stop_remask", .{});
    // Resubmit sleep in case the PMU accepted a wake with that old mask.
    pmu.LP_CPU_PWR1.write(.{ .LP_CPU_WAKEUP_EN = 0, .LP_CPU_SLEEP_REQ = 1 });
    shared.fence();
    phase = .stop_requested;
}

pub const Api = struct {
    pub const Descriptor = impl.Descriptor;
    pub const descriptor = impl.descriptor;
    pub const Cause = impl.Cause;
    pub const FaultRecord = impl.FaultRecord;
    pub const FaultKind = impl.FaultKind;
    pub const Result = impl.Result;
    pub const Fault = impl.Fault;
    pub const Phase = impl.Phase;
    pub const Error = impl.Error;
    pub const BootEvidence = impl.BootEvidence;
    pub const startup_phase = impl.startup_phase;
    pub const boot = impl.boot;
    pub const startup_result = impl.startup_result;
    pub const debugger_attached = impl.debugger_attached;
    pub const kick = impl.kick;
    pub const wake = impl.wake;
    pub const drain = impl.drain;
    pub const fault = impl.fault;
    pub const stop = impl.stop;
};

const impl = @This();

pub fn export_cpu_hooks() void {
    if (comptime config.hp_bench)
        @export(&@import("wdt/companion_bench.zig").start, .{ .name = "lp_companion_bench_arm_watchdog" });
    @export(&capture_boot, .{ .name = "lp_companion_capture_boot" });
    @export(&hp_irq, .{ .name = "lp_companion_hp_irq" });
}
