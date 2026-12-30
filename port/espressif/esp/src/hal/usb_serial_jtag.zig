const shared = @import("shared-registers");
const std = @import("std");
const microzig = @import("microzig");
// ESP-IDF v6.1.1 soc/esp32h2/register/soc/usb_serial_jtag_reg.h
// documents the H2 layout shared by this FIFO and logger implementation.
const compatibility = @import("compatibility.zig");
const USB_SERIAL_JTAG = if (compatibility.chip == .esp32_p4)
    microzig.chip.peripherals.P4_USB_DEVICE
else
    microzig.chip.peripherals.USB_DEVICE;
const builtin = @import("builtin");
const host_test = builtin.is_test and builtin.target.os.tag != .freestanding;
const test_host = @import("usb_serial_jtag/test_host.zig");
const primary_owned = !host_test and @import("compatibility.zig").chip == .esp32_s31 and microzig.options.hal.multicore.enable;

// Keep the check at each public entry before bench hooks, local masks, singleton
// state and USB MMIO. Default S31 and other chips retain their existing paths.
inline fn require_primary() void {
    if (comptime primary_owned) @import("primary_guard.zig").require_primary();
}

const time = @import("time.zig");
const Absolute = microzig.drivers.time.Absolute;
const Deadline = microzig.drivers.time.Deadline;
const tx_clock = if (host_test)
    test_host
else if (zero_hold)
    struct {
        pub const get_time_since_boot = service_now;
        pub const get_time_since_boot_for_panic = time.get_time_since_boot_for_panic;
    }
else
    time;
const log_interrupt = if (host_test) test_host.interrupt else microzig.interrupt;
const log_state = @import("usb_serial_jtag/state.zig");

// Common INT_RAW/INT_ST/INT_ENA/INT_CLR layout: C3 TRM v1.4 regs 30.16–19,
// C6 TRM v1.2 regs 32.12–15, and ESP32-H2.svd USB_DEVICE.
const sof: u32 = 1 << 1;
const empty: u32 = 1 << 3;
const token: u32 = 1 << 8;
const reset: u32 = 1 << 9;
pub const logger_interrupt_mask = sof | empty | token | reset;

pub const bus_reset = struct {
    pub var count: u32 = 0;
    var attach_mark: u32 = 0;
};

inline fn int_raw() u32 {
    if (record_sleep_usb and recording_sleep()) test_usb_accesses[@backingInt(Test_USB_Access.raw_read)] += 1;
    return if (host_test) test_host.int_raw else USB_SERIAL_JTAG.INT_RAW.raw;
}

fn int_ena() linksection(call_text) u32 {
    if (record_sleep_usb and recording_sleep()) test_usb_accesses[@backingInt(Test_USB_Access.enable_read)] += 1;
    return if (host_test) test_host.int_ena else USB_SERIAL_JTAG.INT_ENA.raw;
}

fn set_int_ena(bits: u32) linksection(call_text) void {
    if (record_sleep_usb and recording_sleep()) test_usb_accesses[@backingInt(Test_USB_Access.enable_write)] += 1;
    if (host_test) test_host.int_ena = bits else USB_SERIAL_JTAG.INT_ENA.write_raw(bits);
}

fn clear_interrupts(bits: u32) linksection(call_text) void {
    if (record_sleep_usb and recording_sleep()) test_usb_accesses[@backingInt(Test_USB_Access.clear_write)] += 1;
    if (host_test) test_host.clear_interrupts(bits) else USB_SERIAL_JTAG.INT_CLR.write_raw(bits);
}

fn fold_reset_latch() linksection(call_text) void {
    if (int_raw() & reset == 0) return;
    fold_sampled_reset();
}

fn fold_sampled_reset() linksection(call_text) void {
    raw_retry_since = null;
    clear_interrupts(reset);
    bus_reset.count +%= 1;
}

/// Observe USB resets through bus_reset.count. This is the sole reset-latch
/// consumer, including when the application supplies its own USJ handler.
pub fn fold_bus_reset() void {
    if (comptime primary_owned) require_primary();
    const active = if (host_test) host_active_logger else logger;
    if (active.hold_enabled and active.service_active) {
        active.pend();
    } else {
        fold_call_reset(active);
    }
}

noinline fn fold_call_reset(active: anytype) linksection(call_text) void {
    const cs = call_section(.zero_fold_reset);
    defer leave_section(cs);
    _ = active.fold_reset();
}

pub const interrupt_slot = if (host_test or !logger.hold_enabled)
    null
else
    microzig.options.hal.usb_serial_jtag_log_interrupt;

const pend_source = if (interrupt_slot != null) source: {
    const options = microzig.options.hal;
    const pend = options.usb_serial_jtag_log_pend;
    const root = @import("root");
    const h2_phy_scheduler = @import("compatibility.zig").chip == .esp32_h2 and
        @hasDecl(microzig.hal, "phy_scheduler_options");
    if (!compatibility.has_clic and (options.rtos.enable or h2_phy_scheduler) and options.rtos.cpu_interrupt == pend)
        @compileError("usb_serial_jtag_log_pend conflicts with the scheduler software interrupt");
    if (@hasDecl(root, "esp_ieee802154_portable") and root.esp_ieee802154_portable.wake == pend)
        @compileError("usb_serial_jtag_log_pend conflicts with the portable 802.15.4 wake source");
    break :source @as(?@TypeOf(pend), pend);
} else null;

inline fn set_service_pend(pending: bool) void {
    if (host_test) {
        test_host.set_pending(pending);
    } else if (pend_source) |source| {
        @call(.always_inline, @TypeOf(source).set_pending, .{ source, pending });
    }
}

fn caller_masked() bool {
    if (host_test) return test_host.caller_masked();
    if (compatibility.has_clic) return microzig.cpu.interrupt.dispatch_masked();
    return !microzig.interrupt.globally_enabled() or microzig.cpu.interrupt.get_priority_threshold() != .zero;
}

pub const MaskedLatchStats = @import("systimer_read.zig").MaskedLatchStats;
pub const masked_valid_limit = @import("systimer_read.zig").masked_valid_limit;
pub const ClockSite = @import("systimer_read.zig").CriticalSectionSite;

pub const CriticalSectionSite = enum {
    producer_claim,
    producer_space,
    producer_publish,
    waiter,
    raw_request,
    raw_status,
    raw_cancel,
    raw_release,
    raw_check,
    body_sample,
    body_retire,
    body_progress,
    body_grant,
    body_publish,
    attachment,
    detach_request,
    detach_mark,
    pend,
    selftest_sample,
    selftest_retire,
    selftest_claim,
    selftest_publish,
    zero_fold_reset,
    zero_reenumerate_detach,
    zero_reenumerate_attach,
    zero_disconnect_sample,
    zero_detach_pads,
    zero_attach_pads,
    zero_restore_interrupts,
    zero_attachment,
    zero_raw_recover,
    zero_boot_recover,
    zero_raw_packet,
    zero_guarded_packet,
    zero_guarded_poll,
    zero_guarded_timeout,
    zero_start_hold,
    zero_drop_line,
    zero_release,
    zero_raw_flush,
    zero_claim,
    zero_log_claim,
    zero_stalled,
    zero_confirm_report,
    zero_log_finish,
};

inline fn service_section(comptime site: CriticalSectionSite) if (host_test) test_host.interrupt.CriticalSection else @TypeOf(microzig.interrupt.critical_sections(site).enter_critical_section()) {
    const sections = if (host_test) test_host.interrupt else microzig.interrupt.critical_sections(site);
    return @call(.always_inline, sections.enter_critical_section, .{});
}

// The portable radio default has no hold ring. Keep its measurements separate
// from the deferred body and the older call-driven hold implementation.
const call_text = if (zero_hold) ".ram_text" else ".text";
const zero_hold = !host_test and microzig.options.hal.usb_serial_jtag_log_hold_size == 0;

inline fn call_section(comptime site: CriticalSectionSite) if (zero_hold) @TypeOf(service_section(site)) else log_interrupt.CriticalSection {
    return if (zero_hold) service_section(site) else log_interrupt.enter_critical_section();
}

inline fn leave_section(cs: anytype) void {
    @call(.always_inline, @TypeOf(cs).leave, .{cs});
}

noinline fn service_now() linksection(".ram_text") Absolute {
    if (host_test) return test_host.get_time_since_boot();
    const systimer = @import("systimer.zig");
    return .from_us((comptime systimer.unit(0)).read_extended_resident(null) / systimer.ticks_per_us());
}

/// The radio timing probe samples this at handler entry.
pub inline fn service_body_active() bool {
    if (comptime primary_owned) require_primary();
    return @as(*volatile bool, &logger.body_active).*;
}

const host_active_logger = if (@hasDecl(@import("root"), "stop_panic_runner")) logger else HeldTestLogger;

const InitError = if (compatibility.chip == .esp32_s31)
    error{ UsjPhyRemapped, BbpllCalibrationTimeout, SystimerUnavailable } || @import("clocks/esp32_s31.zig").ReferenceClockError
else
    error{ UsjPhyRemapped, BbpllCalibrationTimeout, SystimerUnavailable } ||
        if (compatibility.chip == .esp32_p4) error{UsjClockUnavailable} else error{};

/// S31 logger initialization. Retain the bootloader's PHY routing and host
/// attachment when it already enabled both clocks. See ESP-IDF v6.1.1
/// esp_hal_usb/esp32s31/include/hal/usb_serial_jtag_ll.h.
pub fn init() InitError!void {
    if (comptime primary_owned) require_primary();
    if (compatibility.chip == .esp32_p4) {
        try @import("clocks/esp32_p4.zig").init_usb();
        init_interrupt();
        return;
    }
    if (compatibility.chip != .esp32_s31) {
        init_interrupt();
        return;
    }
    const peripherals = microzig.chip.peripherals;
    const cs = microzig.interrupt.enter_critical_section();
    defer cs.leave();
    const phy = peripherals.LP_SYS.USB_CTRL.read();
    if (phy.SW_HW_USB_PHY_SEL != 0 and phy.SW_USB_PHY_SEL != 0) return error.UsjPhyRemapped;
    const started_bbpll = try @import("clocks/esp32_s31.zig").ensure_usb_bbpll(@import("systimer.zig"));
    const apb = &peripherals.HP_SYS_CLKRST.USB_DEVICE_CTRL0;
    const control = &peripherals.CNNT_SYS.SYS_HP_USB_DEVICE_CTRL;
    const usb_clock_enabled = control.read().SYS_USB_DEVICE_48M_CLK_EN != 0;
    if (started_bbpll or !usb_clock_enabled) {
        // IDF soc/esp32s31/register/soc/cnnt_sys_reg.h:214-220.
        // The USB device divides 480 MHz directly by ten.
        peripherals.CNNT_SYS.SYS_USB_CLK_CTRL.modify(.{ .SYS_USB_48M_DIV_NUM = 9 });
    }
    if (apb.read().REG_USB_DEVICE_APB_CLK_EN == 0)
        apb.modify(.{ .REG_USB_DEVICE_APB_CLK_EN = 1 });
    if (!usb_clock_enabled)
        control.modify(.{ .SYS_USB_DEVICE_48M_CLK_EN = 1 });
    if (started_bbpll) {
        raw_retry_since = null;
        control.modify(.{ .SYS_USB_DEVICE_RST_EN = 1 });
        control.modify(.{ .SYS_USB_DEVICE_RST_EN = 0 });
    }
    init_interrupt();
}

/// Activate service mode with the call-driven logger quiescent.
pub noinline fn init_interrupt() void {
    if (comptime primary_owned) require_primary();
    if (!host_test and interrupt_slot == null) return;
    const active = if (host_test) host_active_logger else logger;
    if (active.service_active) return;
    const cs = log_interrupt.enter_critical_section();
    defer cs.leave();
    if (active.service_active) return;
    if (host_test) {
        test_host.handler = &struct {
            fn handler() void {
                dispatch_service_interrupt(active);
            }
        }.handler;
        active.activate_service();
        return;
    }
    const slot = interrupt_slot orelse return;
    const irq = microzig.cpu.interrupt;
    irq.map(.usb_device, slot);
    irq.map(pend_source.?.source(), slot);
    irq.set_type(slot, .level);
    irq.set_priority(slot, irq.dispatch_priority);
    logger.activate_service();
    irq.enable(slot);
}

pub fn interrupt_handler(_: *microzig.cpu.TrapFrame) callconv(.c) void {
    if (comptime primary_owned) require_primary();
    const start = if (bench) |trace| trace.Timing.begin_handler() else 0;
    defer if (bench) |trace| trace.Timing.end_handler(start);
    dispatch_service_interrupt(logger);
}

fn dispatch_service_interrupt(comptime Active: type) void {
    if (comptime primary_owned) require_primary();
    const status: struct { usb: bool, software: bool } = if (host_test) sampled: {
        test_host.run_source_hook(&test_host.before_source_status);
        const usb = test_host.int_raw & test_host.int_ena != 0;
        const software = test_host.pended;
        test_host.run_source_hook(&test_host.after_source_status);
        break :sampled .{ .usb = usb, .software = software };
    } else sampled: {
        const source = pend_source orelse return;
        const cpu_status: microzig.cpu.interrupt.Status = .init();
        break :sampled .{
            .usb = cpu_status.is_set(.usb_device),
            .software = cpu_status.is_set(source.source()),
        };
    };
    if (status.usb or status.software) {
        const active: *volatile bool = &Active.body_active;
        active.* = true;
        defer active.* = false;
        Active.service();
    }
}

/// Destructive C3 reconnect experiment: discards pending CDC/JTAG transfers and
/// interrupt configuration. Serialize against raw USB users throughout the
/// detach interval. Quiesce logging too in call-driven mode, including before
/// service initialization, and with zero hold size. Service-mode logs queue.
/// Requires an already clocked controller, with PLL/APB suitable for USB (§30.4).
/// Keep detached for a host-visible interval AFTER this returns, then attach.
/// This is not a light-sleep state backup and does not preserve endpoint state.
pub const Reenumeration = struct {
    conf0: if (host_test) void else @TypeOf(USB_SERIAL_JTAG.CONF0.read()),

    pub fn detach_and_reset() Reenumeration {
        if (comptime primary_owned) require_primary();
        const active = if (host_test) host_active_logger else logger;
        const service_mode = active.hold_enabled and !active.begin_call_driven();
        if (service_mode) {
            const mark = active.change_hold(.detach_request, true);
            if (!caller_masked()) {
                for (0..256) |_| {
                    if (active.hold_applied(mark)) break;
                    active.pend();
                } else @panic("USB Serial/JTAG detach request did not apply");
            }
        }
        if (service_mode) return reset_pads_service();
        if (zero_hold) return reset_pads_zero(active);
        return reset_pads_held(active);
    }

    noinline fn reset_pads_service() linksection(".ram_text") Reenumeration {
        const cs = log_interrupt.enter_critical_section();
        defer cs.leave();
        return reset_controller_pads();
    }

    noinline fn reset_pads_zero(active: anytype) linksection(".ram_text") Reenumeration {
        const cs = call_section(.zero_reenumerate_detach);
        defer leave_section(cs);
        _ = active.fold_reset();
        return reset_controller_pads();
    }

    noinline fn reset_pads_held(active: anytype) Reenumeration {
        const cs = log_interrupt.enter_critical_section();
        defer cs.leave();
        _ = active.fold_reset();
        return reset_controller_pads();
    }

    inline fn reset_controller_pads() Reenumeration {
        raw_retry_since = null;
        if (host_test) {
            test_host.reset_controller();
            test_host.pads_enabled = false;
            return .{ .conf0 = {} };
        }
        @import("compatibility.zig").require_esp32_c3("USB re-enumeration experiment");
        // C3 TRM v1.4 §30.6 reg 30.2: pad enable and pull override are
        // separate controls. Remove both pull-ups, not just pad functionality.
        const saved = USB_SERIAL_JTAG.CONF0.read();
        USB_SERIAL_JTAG.CONF0.modify(.{ .USB_PAD_ENABLE = 0, .PAD_PULL_OVERRIDE = 1, .DP_PULLUP = 0, .DM_PULLUP = 0 });
        const system = microzig.chip.peripherals.SYSTEM;
        // §16.3.5/§16.4, PERIP_CLK_EN0/PERIP_RST_EN0: USB_DEVICE reset;
        // §30.6 EP state registers expose status, not endpoint reset controls.
        // Same reset pulse as local ESP-IDF usb_serial_jtag_ll_reset_register.
        shared.modify(&system.PERIP_CLK_EN0, .{ .USB_DEVICE_CLK_EN = 1 });
        shared.modify(&system.PERIP_RST_EN0, .{ .USB_DEVICE_RST = 1 });
        shared.modify(&system.PERIP_RST_EN0, .{ .USB_DEVICE_RST = 0 });
        var detached = saved;
        detached.USB_PAD_ENABLE = 0;
        detached.PAD_PULL_OVERRIDE = 1;
        detached.DP_PULLUP = 0;
        detached.DM_PULLUP = 0;
        detached.DP_PULLDOWN = 0;
        detached.DM_PULLDOWN = 0;
        USB_SERIAL_JTAG.CONF0.write(detached);
        // Reset may restore pad defaults briefly; the disconnect interval
        // starts here, after the reset and the final pull/pad write.
        return .{ .conf0 = saved };
    }

    /// Restore the saved pads. With logger holding enabled, SYSTIMER unit 0
    /// must be running to timestamp the start of the hold. Call once.
    pub noinline fn attach(self: Reenumeration) void {
        if (comptime primary_owned) require_primary();
        const active = if (host_test) host_active_logger else logger;
        // A call-driven detach reserves the mode until attach. Service
        // activation is one-way, so the selected mode is stable here.
        if (active.hold_enabled and active.service_active) {
            _ = self.attach_service(active) orelse @panic("USB Serial/JTAG detach with raw TX locked");
        } else if (zero_hold) {
            self.attach_pads_zero(active);
        } else {
            self.attach_held(active);
        }
    }

    noinline fn attach_service(self: Reenumeration, active: anytype) linksection(".ram_text") ?u32 {
        const cs = log_interrupt.enter_critical_section();
        defer cs.leave();
        self.restore_saved_pads();
        return active.publish_hold(.detach_request, false);
    }

    noinline fn attach_pads_zero(self: Reenumeration, active: anytype) linksection(".ram_text") void {
        const cs = call_section(.zero_reenumerate_attach);
        defer leave_section(cs);
        fold_call_reset(active);
        self.restore_saved_pads();
        active.start_hold();
    }

    noinline fn attach_held(self: Reenumeration, active: anytype) void {
        const cs = log_interrupt.enter_critical_section();
        defer cs.leave();
        fold_call_reset(active);
        self.restore_saved_pads();
        active.start_hold();
        active.end_call_driven();
    }

    inline fn restore_saved_pads(self: Reenumeration) void {
        // Restore PHY selection, pin exchange, thresholds and pull policy.
        // C3 TRM v1.4 §30.6 register 30.2 (CONF0).
        // The bus clock is already enabled, as in IDF sleep_console.c restore.
        bus_reset.attach_mark = bus_reset.count;
        if (host_test) test_host.pads_enabled = true else USB_SERIAL_JTAG.CONF0.write(self.conf0);
    }
};

/// Options for one Disconnect (begin, drop_pads, finish) or one reconnect().
pub const ReattachOptions = struct {
    /// Bound on the post-attach wait for a host bus reset. The wait runs at
    /// the caller's interrupt level when begin() counted a host as attached.
    /// Reconnect with holding enabled keeps its mask through the wait.
    bus_reset_timeout: microzig.drivers.time.Duration = .from_ms(1000),
    /// Caller-owned attachment history; pass the same handle to every
    /// Disconnect and reconnect() of the device. With a handle, a bus reset
    /// seen by the last wait also counts, and finish() records its result
    /// there. null: begin() counts a host only by an advancing SOF frame index
    /// or a reset counted since the last attach mark.
    attachment: ?*Attachment = null,
};

/// Attachment history for back-to-back detaches, owned by the caller and
/// passed through ReattachOptions.attachment. The SOF sample alone misses a
/// host that is still debouncing the attach or resetting the bus after the
/// previous re-attach (USB 2.0 §7.1.7.3), and sends no SOFs meanwhile. With a
/// handle, the last finish() result is sticky: a seen bus reset keeps the
/// host counted as attached until a wait times out, so an unplugged host costs
/// at most one bus_reset_timeout.
///
/// Limitation: the history starts empty. On the first detach after power-up,
/// or after the host attaches, a host still in its attach debounce shows no
/// SOF and no pending reset, so begin() counts no host. finish() still holds the
/// detach, then skips the bus reset wait and leaves the history unchanged.
/// Detaching again right away can keep the host
/// from ever resetting the bus. Before the first back-to-back detach, call
/// wait_for_host() with the same handle.
pub const Attachment = struct {
    /// The last bus reset wait that ran saw a reset, or wait_for_host() saw a
    /// host after it.
    reset_seen: bool = false,
};

inline fn host_present(attachment: ?*const Attachment, sof_advanced: bool, bus_reset_pending: bool) bool {
    const reset_seen = if (attachment) |history| history.reset_seen else false;
    return sof_advanced or bus_reset_pending or reset_seen;
}

/// wait_for_host()'s check: a SOF or a pending reset is a host, which the
/// handle then remembers as if a bus reset wait had seen it.
inline fn note_host(attachment: ?*Attachment, sof_advanced: bool, bus_reset_pending: bool) bool {
    if (!host_present(null, sof_advanced, bus_reset_pending)) return false;
    record(attachment, true);
    return true;
}

/// Records a finish() result; null (no wait ran) keeps the previous one.
inline fn record(attachment: ?*Attachment, reset_seen: ?bool) void {
    const history = attachment orelse return;
    if (reset_seen) |seen| history.reset_seen = seen;
}

test "an Attachment keeps a host that reset the bus until a wait times out" {
    var state: Attachment = .{};
    // No SOF, no pending reset and no history: no host, so no wait runs.
    try std.testing.expect(!host_present(&state, false, false));
    record(&state, null);
    // First sleep: SOFs seen, the wait sees a reset.
    try std.testing.expect(host_present(&state, true, false));
    record(&state, true);
    // Next sleep right after: the host is still enumerating and sends no SOF.
    try std.testing.expect(host_present(&state, false, false));
    record(&state, true);
    try std.testing.expect(host_present(&state, false, false));
    // Host unplugged: one wait times out, after which no wait runs.
    record(&state, false);
    try std.testing.expect(!host_present(&state, false, false));
    // A reset still pending in INT_RAW also counts as a host.
    try std.testing.expect(host_present(&state, false, true));
}

test "a host seen by wait_for_host makes the next Disconnect wait" {
    var state: Attachment = .{};
    // After boot: the host is still debouncing, nothing counts it yet.
    try std.testing.expect(!note_host(&state, false, false));
    try std.testing.expect(!host_present(&state, false, false));
    // A SOF or a pending reset is a host, and the handle remembers it.
    try std.testing.expect(note_host(&state, true, false));
    try std.testing.expect(host_present(&state, false, false));
    state = .{};
    try std.testing.expect(note_host(&state, false, true));
    try std.testing.expect(host_present(&state, false, false));
    // Without a handle the host is reported but not remembered.
    try std.testing.expect(note_host(null, true, false));
    // The history alone is not a host: wait_for_host must see the bus.
    state = .{ .reset_seen = true };
    try std.testing.expect(!note_host(&state, false, false));
}

test "without an Attachment only a SOF or a pending bus reset counts" {
    try std.testing.expect(!host_present(null, false, false));
    try std.testing.expect(host_present(null, true, false));
    try std.testing.expect(host_present(null, false, true));
    // A seen reset is not remembered without a handle.
    record(null, true);
    try std.testing.expect(!host_present(null, false, false));
}

const record_sleep_usb = host_test and @hasDecl(microzig, "usb_sleep_trace");

fn recording_sleep() bool {
    return if (record_sleep_usb) microzig.usb_sleep_trace.active else false;
}

const Test_USB_Access = enum { raw_read, enable_read, enable_write, clear_write, frame_read, ep1_conf_read, ep1_conf_write };
var test_usb_accesses: [@typeInfo(Test_USB_Access).@"enum".field_names.len]usize = @splat(0);

pub fn test_expect_no_usb_aux_accesses() !void {
    if (!record_sleep_usb) @compileError("sleep USB recording backend required");
    for (test_usb_accesses) |accesses| try std.testing.expectEqual(0, accesses);
}

pub fn test_sleep_usb_time() u64 {
    if (!record_sleep_usb) @compileError("sleep USB recording backend required");
    return test_host.clock_us();
}

var test_zero_disconnect = false;

fn use_zero_disconnect() bool {
    return zero_hold or (recording_sleep() and test_zero_disconnect);
}

pub fn test_sleep_zero_hold(enabled: bool) void {
    if (!record_sleep_usb) @compileError("sleep USB recording backend required");
    test_zero_disconnect = enabled;
}

pub fn test_sleep_raw_grant() void {
    if (!record_sleep_usb) @compileError("sleep USB recording backend required");
    HeldTestLogger.service_active = true;
    HeldTestLogger.irq_state.raw_granted = true;
}

pub fn test_sleep_busy_logger(busy: bool) void {
    if (!record_sleep_usb) @compileError("sleep recording backend required");
    if (use_zero_disconnect()) {
        logger.state.busy = busy;
    } else {
        HeldTestLogger.service_active = busy;
        HeldTestLogger.irq_state.raw_granted = busy;
    }
}

pub fn test_record_sleep(host_reset: bool) void {
    if (!record_sleep_usb) @compileError("sleep USB recording backend required");
    reset_held_test_logger();
    test_usb_accesses = @splat(0);
    test_zero_disconnect = false;
    microzig.usb_sleep_trace.active = true;
    if (host_reset) test_host.bus_reset();
}

/// Start with enabled pads but no pending bus reset or SOF activity.
pub fn test_record_sleep_without_host() void {
    test_record_sleep(false);
    test_host.frames = false;
}

pub const TestSleepLoggerMode = enum { call_driven, service, zero_hold };

pub fn test_sleep_logger(mode: TestSleepLoggerMode, pending_reset: bool) void {
    if (!record_sleep_usb) @compileError("sleep recording backend required");
    test_sleep_zero_hold(mode == .zero_hold);
    if (mode == .service) HeldTestLogger.service_active = true;
    test_host.int_raw = token | if (pending_reset) reset else @as(u32, 0);
    test_host.int_ena = token | reset;
}

fn TestLoggerSnapshot(comptime active: type) type {
    return struct {
        hold: @TypeOf(active.hold),
        state: @TypeOf(active.state),
        requests: @TypeOf(active.requests),
        irq_state: @TypeOf(active.irq_state),
        call_driven_users: usize,
        body_hold_mark: u32,
        body_release_mark: u32,
        raw_claim: bool,
        body_had_grant: bool,
        service_active: bool,
    };
}

fn test_snapshot_logger(comptime active: type) TestLoggerSnapshot(active) {
    return .{
        .hold = active.hold,
        .state = active.state,
        .requests = active.requests,
        .irq_state = active.irq_state,
        .call_driven_users = active.call_driven_users,
        .body_hold_mark = active.body_hold_mark,
        .body_release_mark = active.body_release_mark,
        .raw_claim = active.raw_claim,
        .body_had_grant = active.body_had_grant,
        .service_active = active.service_active,
    };
}

const TestSleepSnapshot = struct {
    held: TestLoggerSnapshot(HeldTestLogger),
    zero: TestLoggerSnapshot(logger),
    reset_count: u32,
    attach_mark: u32,
    raw: u32,
    ena: u32,
    pended: bool,
    pads_enabled: bool,
    packets: usize,
    bytes_written: usize,
};

pub fn test_sleep_snapshot() TestSleepSnapshot {
    if (!record_sleep_usb) @compileError("sleep recording backend required");
    return .{
        .held = test_snapshot_logger(HeldTestLogger),
        .zero = test_snapshot_logger(logger),
        .reset_count = bus_reset.count,
        .attach_mark = bus_reset.attach_mark,
        .raw = test_host.int_raw,
        .ena = test_host.int_ena,
        .pended = test_host.pended,
        .pads_enabled = test_host.pads_enabled,
        .packets = test_host.packet_count,
        .bytes_written = test_host.byte_writes,
    };
}

pub fn test_sleep_usb_prepared() bool {
    if (!record_sleep_usb) @compileError("sleep USB recording backend required");
    return test_host.radio_checked_masked != null;
}

/// C3/C6 soft detach state. C6 TRM v1.2 §32.7 CONF0 (register 32.3),
/// FRAM_NUM (32.17), INT_RAW/INT_ENA/INT_CLR (32.12/32.14/32.15) have the same pad,
/// pull-override, SOF and bus-reset fields used below. This also preserves
/// C6's USB_JTAG_BRIDGE_EN bit. Call-driven and zero-hold modes save and restore
/// the caller's interrupt enables, clearing INT_ENA in preparation. Service
/// mode leaves INT_ENA programmed and publishes a reattach hold in finish().
/// drop_pads uses one prepared CONF0 store. The 10 ms hold runs in finish()
/// after a drop with a good clock.
/// C3 TRM v1.4 §30.6 describes CONF0 (30.2) and INT_ENA (30.18).
/// Serialize the entire begin/finish interval against all
/// USB users; pending CDC/JTAG transfers may be lost. Masking interrupts alone
/// does not exclude a preempted logger owner. Quiesce logging and other TX
/// users before begin(), and keep them quiescent through finish().
/// Requires running PLL/APB clocks (C3 TRM v1.4 §30.4) and SYSTIMER unit 0.
pub const Disconnect = struct {
    /// Under the sleep mask, reject an enabled port when policy or logger
    /// ownership prevents a detach. Inspect logger state without touching USB.
    pub const SleepAdmission = enum { unchecked, pads_off };

    pub fn admit_sleep(policy: @import("sleep_usb_policy.zig").Policy) error{UsbSerialJtagActive}!SleepAdmission {
        if (comptime primary_owned) require_primary();
        if (!host_test) std.debug.assert(!microzig.interrupt.globally_enabled());
        const busy = if (host_test and !use_zero_disconnect()) logger_busy(host_active_logger) else logger_busy(logger);
        if (policy != .refuse and !busy) return .unchecked;
        if (USB_SERIAL_JTAG.CONF0.read().USB_PAD_ENABLE != 0) return error.UsbSerialJtagActive;
        return .pads_off;
    }

    /// The same uninterrupted sleep mask protects the admission result.
    pub fn begin_admitted(admission: SleepAdmission, options: ReattachOptions, account_for_host: bool) RadioError!Disconnect {
        if (comptime primary_owned) require_primary();
        if (admission == .pads_off) return pads_disabled;
        return begin(options, account_for_host);
    }

    fn logger_busy(active: type) bool {
        if (active.panic_mode) return true;
        if (active.service_active) return active.irq_state.raw_granted or active.requests.hold.detached;
        return active.state.busy or active.raw_claim;
    }

    test "sleep detects every logger ownership state that excludes detachment" {
        const active = HeldTestLogger;
        for ([_]enum { panic, raw_grant, detach_request, writer, raw_claim }{ .panic, .raw_grant, .detach_request, .writer, .raw_claim }) |owner| {
            reset_held_test_logger();
            try std.testing.expect(!logger_busy(active));
            switch (owner) {
                .panic => active.panic_mode = true,
                .raw_grant => {
                    active.service_active = true;
                    active.irq_state.raw_granted = true;
                },
                .detach_request => {
                    active.service_active = true;
                    active.requests.hold.detached = true;
                },
                .writer => active.state.busy = true,
                .raw_claim => active.raw_claim = true,
            }
            try std.testing.expect(logger_busy(active));
        }
        reset_held_test_logger();
    }

    const Conf0 = if (host_test and !record_sleep_usb) struct { USB_PAD_ENABLE: u1 } else @TypeOf(USB_SERIAL_JTAG.CONF0.read());

    conf0: Conf0,
    pads_off: Conf0 = undefined,
    dropped: bool = false,
    int_ena: u32,
    options: ReattachOptions,
    call_driven_reserved: bool = false,
    /// begin() counted a host as attached, so finish() waits for a bus reset.
    host_attached: bool,

    /// Empty transaction after sleep admission has already found the pads off.
    pub const pads_disabled: Disconnect = .{
        .conf0 = std.mem.zeroes(Conf0),
        .int_ena = 0,
        .options = .{},
        .host_attached = false,
    };

    /// Pads disabled by the application (CONF0.USB_PAD_ENABLE = 0) are left
    /// untouched: only CONF0 is read, and finish() returns null.
    /// Otherwise prepares the detach while leaving the pads enabled. With host
    /// accounting enabled, a host counts as
    /// attached if a bus reset has been counted since the last attach mark,
    /// if options.attachment records a reset seen by the last wait (see
    /// Attachment), or else if the SOF frame index advances while
    /// it is sampled for up to 3 ms before the detach (§30.6 register 30.8; a
    /// full-speed host sends one SOF per 1 ms frame, USB 2.0 §8.4.3). The
    /// sampling is skipped when one of the first two already holds. A host
    /// that suspended the bus counts as absent unless the history holds, and
    /// a host still in its attach debounce counts as absent (see Attachment).
    /// The caller must keep interrupts masked through finish(). On the C6,
    /// returns error.RadioActive before touching USB while a radio lifecycle
    /// is live (see RadioError); the check runs under the caller's mask, so
    /// none can start before finish() returns.
    pub fn begin(options: ReattachOptions, account_for_host: bool) RadioError!Disconnect {
        if (comptime primary_owned) require_primary();
        if (!host_test) std.debug.assert(!microzig.interrupt.globally_enabled());
        try check_radio_idle();
        if (if (comptime record_sleep_usb) use_zero_disconnect() else zero_hold) return begin_zero(options, account_for_host);
        var saved: Disconnect = .{
            .conf0 = if (record_sleep_usb and recording_sleep()) microzig.usb_sleep_trace.read_conf0() else if (host_test) .{ .USB_PAD_ENABLE = @intFromBool(test_host.pads_enabled) } else USB_SERIAL_JTAG.CONF0.read(),
            .int_ena = 0,
            .options = options,
            .host_attached = false,
        };
        if (saved.conf0.USB_PAD_ENABLE == 0) return saved;
        // finish() cannot publish the hold over a raw TX grant. Refuse before
        // the pads change. Sleep admission returns an error for this state.
        const active = if (host_test) host_active_logger else logger;
        if (active.hold_enabled and active.service_active and active.irq_state.raw_granted)
            @panic("USB Serial/JTAG detach with raw TX locked");
        saved.int_ena = int_ena();
        const service_mode = active.hold_enabled and !active.begin_call_driven();
        saved.call_driven_reserved = active.hold_enabled and !service_mode;
        // Preserve reset and token latches until the transaction has dropped
        // the pads. A sampled reset counts without folding it into the logger.
        const reset_pending = account_for_host and sampled_reset();
        saved.host_attached = account_for_host and host_present(options.attachment, false, reset_pending);
        if (account_for_host and !saved.host_attached) {
            const frame = frame_index();
            const sof_deadline = Deadline.init_relative(logger_now(service_mode), .from_ms(3));
            while (!sof_deadline.is_reached_by(logger_now(service_mode))) {
                if (frame_index() != frame) {
                    saved.host_attached = host_present(options.attachment, true, reset_pending);
                    break;
                }
            }
        }
        if (!service_mode) set_int_ena(0);
        saved.prepare_pads();
        return saved;
    }

    inline fn sampled_reset() bool {
        return bus_reset.count != bus_reset.attach_mark or int_raw() & reset != 0;
    }

    inline fn prepare_pads(self: *Disconnect) void {
        self.pads_off = if (host_test and !record_sleep_usb) .{ .USB_PAD_ENABLE = 0 } else @import("usb_sleep_pads.zig").prepare(self.conf0);
    }

    pub noinline fn drop_pads(self: *Disconnect) linksection(".ram_text") void {
        if (comptime primary_owned) require_primary();
        if (self.conf0.USB_PAD_ENABLE == 0 or self.dropped) return;
        // Both begin paths prepare pads_off before returning enabled pads.
        raw_retry_since = null;
        self.dropped = true;
        if (record_sleep_usb and recording_sleep()) USB_SERIAL_JTAG.CONF0.write(self.pads_off);
        if (host_test) {
            test_host.pads_enabled = false;
        } else {
            USB_SERIAL_JTAG.CONF0.write(self.pads_off);
        }
    }

    fn begin_zero(options: ReattachOptions, account_for_host: bool) Disconnect {
        var saved: Disconnect = .{
            .conf0 = std.mem.zeroes(@FieldType(Disconnect, "conf0")),
            .int_ena = 0,
            .options = options,
            .host_attached = false,
        };
        if (!saved.sample_disconnect(account_for_host)) return saved;
        if (account_for_host and !saved.host_attached) {
            const frame = frame_index();
            const deadline = Deadline.init_relative(service_now(), .from_ms(3));
            while (!deadline.is_reached_by(service_now())) {
                if (frame_index() != frame) {
                    saved.host_attached = true;
                    break;
                }
            }
        }
        saved.prepare_zero();
        return saved;
    }

    noinline fn sample_disconnect(self: *Disconnect, account_for_host: bool) linksection(".ram_text") bool {
        const cs = call_section(.zero_disconnect_sample);
        defer leave_section(cs);
        if (USB_SERIAL_JTAG.CONF0.read().USB_PAD_ENABLE == 0) return false;
        if (!account_for_host) return true;
        self.host_attached = host_present(self.options.attachment, false, sampled_reset());
        return true;
    }

    noinline fn prepare_zero(self: *Disconnect) linksection(".ram_text") void {
        const cs = call_section(.zero_detach_pads);
        defer leave_section(cs);
        const conf0 = USB_SERIAL_JTAG.CONF0.read();
        if (conf0.USB_PAD_ENABLE == 0) return;
        self.conf0 = conf0;
        self.int_ena = int_ena();
        set_int_ena(0);
        self.prepare_pads();
    }

    /// Reattach after clocks are restored and return whether a fresh host bus
    /// reset arrived within the begin() options' bus_reset_timeout (§30.6
    /// registers 30.16/30.19). A drop with a good clock always incurs the
    /// 10 ms hold before reattach. With no host counted, returns null after
    /// reattach and skips the reset wait. Without a drop, skips both waits.
    /// A wait's result is recorded in options.attachment when one was given:
    /// a seen reset makes later begin() calls count the host as attached, a
    /// timeout ends that. This does not prove CDC traffic works. Restores
    /// CONF0 even on a bus reset timeout. With the pads still on or the PHY
    /// clock bad, only releases the logger and interrupt enables.
    /// Call-driven and zero-hold modes restore the
    /// saved interrupt enables. Service mode publishes the new hold phase's
    /// mask. If the pads were restored, the hold starts after any wait. Call once.
    pub fn finish(self: Disconnect, clock_good: bool) ?bool {
        if (comptime primary_owned) require_primary();
        if (!host_test) std.debug.assert(!microzig.interrupt.globally_enabled());
        if (self.conf0.USB_PAD_ENABLE == 0) return null;
        if (if (comptime record_sleep_usb) use_zero_disconnect() else zero_hold) return self.finish_zero(clock_good);
        const reattach_logger = if (host_test) host_active_logger else logger;
        const service_mode = reattach_logger.hold_enabled and reattach_logger.service_active;
        defer {
            if (service_mode) {
                if (self.dropped and clock_good) {
                    // Sleep admission excluded a raw grant. With the caller
                    // masked through recovery the service body cannot grant one.
                    _ = reattach_logger.change_hold(.detach_request, false);
                }
            } else {
                // The call-driven reservation prevents service activation.
                if (self.dropped and clock_good) reattach_logger.start_hold();
                set_int_ena(self.int_ena);
                // Only a successful reservation sets this flag. Finish consumes it once.
                if (self.call_driven_reserved) reattach_logger.end_call_driven();
            }
        }
        if (!self.dropped or !clock_good) return null;
        wait_detach_hold(service_mode);
        if (service_mode) clear_interrupts(reset) else fold_bus_reset();
        const mark = bus_reset.count;
        bus_reset.attach_mark = mark;
        self.restore_pads();
        const seen = self.wait_for_reset(mark, service_mode);
        record(self.options.attachment, seen);
        return seen;
    }

    inline fn restore_pads(self: Disconnect) void {
        if (!host_test or (record_sleep_usb and recording_sleep())) {
            // ESP-IoT-Solution, "Using USB-Serial-JTAG pins as normal GPIO":
            // https://docs.espressif.com/projects/esp-iot-solution/en/latest/usb/usb_overview/usb_serial_jtag.html
            // drop_pads supplied override and D+ pulldown; finish waited the hold.
            // That page's pad enable, D+ pull-down off and D+ pull-up on, folded
            // into one write: separate writes would leave the pad enabled with D+
            // pulled down (SE0) in between. §30.6 register 30.2 documents these as
            // independent R/W fields with no required write order.
            var attach = USB_SERIAL_JTAG.CONF0.read();
            attach.PHY_SEL = 0;
            attach.USB_PAD_ENABLE = 1;
            attach.DP_PULLDOWN = 0;
            attach.DP_PULLUP = 1;
            USB_SERIAL_JTAG.CONF0.write(attach);
            // Then release the override, restoring the saved pull policy.
            USB_SERIAL_JTAG.CONF0.write(self.conf0);
        }
        // §30.4: controller/CDC endpoints are self-initializing; there is no
        // firmware endpoint re-arm sequence. §30.3.2 FIFO flags determine readiness.
        if (host_test) test_host.pads_enabled = true;
    }

    fn wait_for_reset(self: Disconnect, mark: u32, service_mode: bool) ?bool {
        if (!self.host_attached) return null;
        if (record_sleep_usb and recording_sleep()) {
            microzig.usb_sleep_trace.reset_wait();
            test_host.bus_reset_at_us = test_host.clock_us() + 500;
        }
        const deadline = time.deadline_from(logger_now(service_mode), self.options.bus_reset_timeout);
        while (true) {
            if (!service_mode) fold_bus_reset();
            if (bus_reset.count != mark or (service_mode and int_raw() & reset != 0)) return true;
            if (deadline.is_reached_by(logger_now(service_mode))) return false;
        }
    }

    fn wait_detach_hold(service_mode: bool) void {
        if (record_sleep_usb and recording_sleep()) microzig.usb_sleep_trace.detach_hold();
        const deadline = Deadline.init_relative(logger_now(service_mode), .from_ms(10));
        while (!deadline.is_reached_by(logger_now(service_mode))) {}
    }

    fn finish_zero(self: Disconnect, clock_good: bool) ?bool {
        if (!self.dropped or !clock_good) {
            self.restore_zero_interrupts(null, false);
            return null;
        }
        wait_detach_hold(false);
        const mark = self.attach_zero();
        const seen = self.wait_for_reset(mark, false);
        self.restore_zero_interrupts(seen, true);
        return seen;
    }

    noinline fn attach_zero(self: Disconnect) linksection(".ram_text") u32 {
        const cs = call_section(.zero_attach_pads);
        defer leave_section(cs);
        fold_call_reset(logger);
        const mark = bus_reset.count;
        bus_reset.attach_mark = mark;
        self.restore_pads();
        return mark;
    }

    noinline fn restore_zero_interrupts(self: Disconnect, seen: ?bool, reattached: bool) linksection(".ram_text") void {
        const cs = call_section(.zero_restore_interrupts);
        defer leave_section(cs);
        record(self.options.attachment, seen);
        // The zero-hold logger has no deferred service owner.
        if (reattached) logger.start_hold_zero();
        set_int_ena(self.int_ena);
    }
};

/// Waits until the SOF frame index advances (C3 TRM v1.4 §30.6 register
/// 30.8) or a bus reset has been counted since attach (register 30.16), then returns
/// true and records the host in attachment (when given) so that the next
/// Disconnect counts it and waits for its bus reset. A reset latched by an
/// earlier enumeration counts even if that host has since left; the next
/// Disconnect then costs one bus_reset_timeout. Returns false when the
/// timeout expires (recording nothing), and at once when the application
/// disabled the pads (CONF0.USB_PAD_ENABLE = 0). Call it after
/// boot or attach, before back-to-back detaches or sleeps with
/// .detach_and_wait_for_host: a host still in its attach debounce sends
/// neither (see Attachment). A reset already cleared by the caller's USB
/// interrupt handler through fold_bus_reset is visible in bus_reset.count. Interrupts stay
/// enabled; requires active USB clocks and SYSTIMER unit 0. C6 register
/// references: TRM v1.2 §32.7 registers 32.3, 32.12, 32.17.
pub fn wait_for_host(timeout: microzig.drivers.time.Duration, attachment: ?*Attachment) bool {
    if (comptime primary_owned) require_primary();
    const pads_enabled = if (host_test) test_host.pads_enabled else USB_SERIAL_JTAG.CONF0.read().USB_PAD_ENABLE != 0;
    if (!pads_enabled) return false;
    const active = if (host_test) host_active_logger else logger;
    const service_mode = active.hold_enabled and active.service_active;
    const frame = frame_index();
    const deadline = time.deadline_from(logger_now(service_mode), timeout);
    while (true) {
        const sof_advanced = frame_index() != frame;
        const reset_latched = service_mode and int_raw() & reset != 0;
        fold_bus_reset();
        if (service_mode) {
            if (service_note_host(attachment, sof_advanced or reset_latched)) return true;
        } else if (call_note_host(attachment, sof_advanced)) return true;
        if (deadline.is_reached_by(logger_now(service_mode))) return false;
    }
}

noinline fn call_note_host(attachment: ?*Attachment, sof_advanced: bool) linksection(call_text) bool {
    const cs = call_section(.zero_attachment);
    defer leave_section(cs);
    return note_host(attachment, sof_advanced, bus_reset.count != bus_reset.attach_mark);
}

inline fn logger_now(service_mode: bool) Absolute {
    return if (service_mode) service_now() else tx_clock.get_time_since_boot();
}

noinline fn service_note_host(attachment: ?*Attachment, evidence: bool) linksection(".ram_text") bool {
    const cs = service_section(.attachment);
    defer leave_section(cs);
    return note_host(attachment, evidence, bus_reset.count != bus_reset.attach_mark);
}

fn frame_index() u11 {
    if (record_sleep_usb and recording_sleep()) test_usb_accesses[@backingInt(Test_USB_Access.frame_read)] += 1;
    if (host_test) return if (test_host.frames) @truncate(test_host.clock_us() / 1000) else 0;
    return USB_SERIAL_JTAG.FRAM_NUM.read().SOF_FRAME_INDEX;
}

/// Recover USB without sleeping. Close/reopen the host port after detach.
/// Returns bus-reset evidence (null: pads disabled or no host counted, see
/// Disconnect.begin), not proof of enumeration or working IN/OUT.
/// Requires active USB clocks and SYSTIMER. Serialize against other USB users.
/// On the C6, returns error.RadioActive without touching USB while a radio
/// lifecycle is live, as sleep entry does (see RadioError).
/// With holding enabled this wrapper masks interrupts through the SOF sample,
/// the detach hold and the reset wait, and checks for a radio under the same
/// mask, so no radio lifecycle starts during the wait.
/// At hold size zero this wrapper checks for a radio once, then leaves
/// interrupts at the caller's level during the SOF, detach hold and reset
/// waits. A radio lifecycle that another task starts during them is not
/// refused; the waits then delay it as any busy task at the caller's priority
/// would. ISR-side USB users and ISR logging can run during those waits.
/// Quiesce them if they use the FIFO or change the USB configuration, and keep
/// any shared attachment record serialized.
pub fn reconnect(options: ReattachOptions) RadioError!?bool {
    if (comptime primary_owned) require_primary();
    if (if (comptime record_sleep_usb) use_zero_disconnect() else zero_hold) {
        try check_radio_idle();
        var disconnected = Disconnect.begin_zero(options, true);
        if (disconnected.conf0.USB_PAD_ENABLE == 0) return null;
        disconnected.drop_pads();
        return disconnected.finish_zero(true);
    }
    return reconnect_held(options);
}

noinline fn reconnect_held(options: ReattachOptions) RadioError!?bool {
    const cs = log_interrupt.enter_critical_section();
    defer cs.leave();
    // begin() checks for a radio under this mask, which lasts through finish().
    var disconnected = try Disconnect.begin(options, true);
    disconnected.drop_pads();
    return disconnected.finish(true);
}

/// error.RadioActive: a USB detach was refused because a radio lifecycle is
/// live. Only the C6 refuses. A detach with holding enabled masks interrupts
/// through its SOF sampling, detach hold and bus reset wait, which stalls
/// every radio interrupt far beyond the radio masked-interval allowance
/// (docs/design/usb_serial_jtag_logger.md, masked-interval budget). The check is
/// analog.sleep_blocked(), the one sleep entry uses. It holds from radio
/// initialization through final release, including the shared coexistence
/// arbiter reference that every parked reset runs under. Other chips have no
/// such check and the set is empty there.
pub const RadioError = if (host_test)
    error{RadioActive}
else if (@import("compatibility.zig").chip == .esp32_c6)
    error{RadioActive}
else
    error{};

/// Held callers hold an interrupt mask from this check through their waits,
/// so that no radio lifecycle can start in between. The check masks briefly
/// itself, so zero-hold images place it in RAM like their other maskers.
noinline fn check_radio_idle() linksection(call_text) RadioError!void {
    if (host_test) {
        test_host.radio_checked_masked = test_host.caller_masked();
        if (test_host.radio_active) return error.RadioActive;
        return;
    }
    if (comptime @import("compatibility.zig").chip != .esp32_c6) return;
    if (@import("analog/esp32_c6.zig").sleep_blocked()) return error.RadioActive;
}

// EP1/EP1_CONF FIFO registers: C3 TRM v1.4 §30.6 registers 30.1/30.6,
// C6 TRM v1.2 §32.7 registers 32.1/32.2.

/// After false, write at most 64 bytes and flush before polling again.
/// Byte 64 commits automatically. Serialize the entire packet with other TX.
/// A full FIFO gets WR_DONE at boot and at most once per 500 ms thereafter.
/// With holding enabled, polling without a lock_tx grant only reads status.
pub fn tx_fifo_full() linksection(call_text) bool {
    if (comptime primary_owned) require_primary();
    if (host_test and test_held_tx) return HeldTestLogger.raw_full();
    return logger.raw_full();
}

fn fifo_full() linksection(call_text) bool {
    if (record_sleep_usb and recording_sleep()) test_usb_accesses[@backingInt(Test_USB_Access.ep1_conf_read)] += 1;
    if (host_test) return test_host.full();
    return USB_SERIAL_JTAG.EP1_CONF.read().SERIAL_IN_EP_DATA_FREE == 0;
}

/// Call this after you are done writing data. After `tx_fifo_full()` returns false
/// you can start sending more data.
/// With holding enabled, requires a grant from `lock_tx`.
pub fn tx_fifo_flush() void {
    if (comptime primary_owned) require_primary();
    logger.raw_flush();
}

fn fifo_flush() linksection(call_text) void {
    raw_retry_since = null;
    if (record_sleep_usb and recording_sleep()) test_usb_accesses[@backingInt(Test_USB_Access.ep1_conf_write)] += 1;
    if (host_test) return test_host.flush();
    if (compatibility.chip == .esp32_p4) {
        USB_SERIAL_JTAG.EP1_CONF.write_raw(1); // P4 usb_serial_jtag_reg.h, WR_DONE strobe.
    } else {
        USB_SERIAL_JTAG.EP1_CONF.write(.{ .WR_DONE = 1 });
    }
}

/// Writes one byte to the fifo.
/// With holding enabled, requires a grant from `lock_tx`.
pub fn tx_fifo_write(byte: u8) void {
    if (comptime primary_owned) require_primary();
    logger.raw_write(byte);
}

inline fn fifo_write(byte: u8) void {
    raw_retry_since = null;
    if (host_test) return test_host.write(byte);
    USB_SERIAL_JTAG.EP1.write(.{
        .RDWR_BYTE = byte,
    });
}

inline fn fifo_write_unless_reset(byte: u8) bool {
    if (int_raw() & reset != 0) return false;
    fifo_write(byte);
    return true;
}

/// Returns true while the OUT endpoint contains unread bytes.
/// C3 TRM v1.4 §30.3.2; C6 TRM v1.2 §32.3.2: identical EP1 FIFO protocol.
pub fn rx_fifo_available() bool {
    if (comptime primary_owned) require_primary();
    if (record_sleep_usb and recording_sleep()) test_usb_accesses[@backingInt(Test_USB_Access.ep1_conf_read)] += 1;
    return USB_SERIAL_JTAG.EP1_CONF.read().SERIAL_OUT_EP_DATA_AVAIL != 0;
}

/// Caller must first check rx_fifo_available(). Reading consumes one byte.
pub fn rx_fifo_read() u8 {
    if (comptime primary_owned) require_primary();
    return USB_SERIAL_JTAG.EP1.read().RDWR_BYTE;
}

/// Reads up to buffer.len bytes without waiting. Returns zero when no data is ready.
/// RX must have a single consumer; do not also read the FIFO from an interrupt.
pub fn read(buffer: []u8) usize {
    if (comptime primary_owned) require_primary();
    var n: usize = 0;
    while (n < buffer.len and rx_fifo_available()) : (n += 1) {
        buffer[n] = rx_fifo_read();
    }
    return n;
}

/// Waits for at least one byte, then returns the currently available data.
/// An empty buffer returns immediately. Uses one deadline for the entire wait.
pub fn read_blocking(buffer: []u8, deadline: Deadline) error{Timeout}!usize {
    if (comptime primary_owned) require_primary();
    if (buffer.len == 0) return 0;
    while (true) {
        const n = read(buffer);
        if (n != 0) return n;
        if (deadline.is_reached_by((if (host_test) time else tx_clock).get_time_since_boot())) return error.Timeout;
    }
}

const TxDeadline = union(enum) {
    absolute: Deadline,
    caller_absolute: Deadline,
    service_absolute: Deadline,
    // hal.time converts the 52-bit SYSTIMER count at 16 ticks/us to
    // microseconds (C3 TRM v1.4 §10.3; C6 TRM v1.2 §13.3).
    panic_start_us: u48,

    fn reached(self: TxDeadline) bool {
        return switch (self) {
            .service_absolute => |deadline| deadline.is_reached_by(service_now()),
            .absolute, .caller_absolute => |deadline| deadline.is_reached_by(tx_clock.get_time_since_boot()),
            .panic_start_us => |start| @as(u48, @truncate(tx_clock.get_time_since_boot_for_panic().to_us())) -% start >= packet_timeout.to_us(),
        };
    }

    fn check_before_commit(self: TxDeadline) error{Timeout}!void {
        switch (self) {
            .caller_absolute => |deadline| if (deadline.can_be_reached()) try deadline.check(tx_clock.get_time_since_boot()),
            .service_absolute => |deadline| if (deadline.can_be_reached()) try deadline.check(service_now()),
            else => {},
        }
    }
};

const TxWait = struct {
    deadline: TxDeadline,
    pub fn full(_: *TxWait) bool {
        if (comptime primary_owned) require_primary();
        return fifo_full();
    }
    pub fn expired(self: *TxWait) bool {
        if (comptime primary_owned) require_primary();
        return self.deadline.reached();
    }
    pub fn release_stuck(self: *TxWait) void {
        if (comptime primary_owned) require_primary();
        if (self.deadline == .service_absolute) {
            boot_tx_checked = false;
            raw_retry_since = self.deadline.service_absolute.timeout;
            return;
        }
        recover_raw(self.deadline);
    }

    noinline fn recover_raw(deadline: TxDeadline) linksection(call_text) void {
        const cs = call_section(.zero_raw_recover);
        defer leave_section(cs);
        if (!fifo_full()) return;
        if (deadline == .caller_absolute) {
            boot_tx_checked = false;
            // Leave immediate recovery to the next bounded writer.
            raw_retry_since = deadline.caller_absolute.timeout;
            return;
        }
        logger.prepare_raw_commit();
        release_stuck_tx();
        logger.note_raw_commit(null);
    }
};

/// Like TxWait, on the clock that still runs if SYSTIMER has stopped.
const DiagnosticWait = struct {
    start_us: u48,
    timeout: microzig.drivers.time.Duration,

    pub fn full(_: *DiagnosticWait) bool {
        if (comptime primary_owned) require_primary();
        return fifo_full();
    }
    pub fn expired(self: *DiagnosticWait) bool {
        if (comptime primary_owned) require_primary();
        return @as(u48, @truncate(tx_clock.get_time_since_boot_for_panic().to_us())) -% self.start_us >= self.timeout.to_us();
    }
    pub fn release_stuck(_: *DiagnosticWait) void {
        if (comptime primary_owned) require_primary();
        release_stuck_tx();
    }
};

fn wait_for_tx(deadline: TxDeadline) error{Timeout}!void {
    var wait: TxWait = .{ .deadline = deadline };
    try log_state.wait_for_tx(&wait);
}

/// Re-commits the IN buffer (WR_DONE) while SERIAL_IN_EP_DATA_FREE reads 0.
/// DATA_FREE stays 0 after a flush "until data in UART TX FIFO is read by the
/// USB Host" (C6 TRM v1.2 §32.7 register 32.2; C3 TRM v1.4 register 30.6).
/// No TRM text describes a DATA_FREE that stays 0 with nothing committed;
/// the cause and this remedy are empirical (C6 bench observations, see the
/// port README). Callers write it only after reading DATA_FREE as 0. If the
/// host reads the buffer between that read and this write, WR_DONE commits
/// an empty buffer, sending a zero-length packet that can end an IN transfer.
/// Our writers commit every packet before waiting for it to drain, so this
/// recovery write never commits a partial packet of ours.
fn release_stuck_tx() linksection(call_text) void {
    fifo_flush();
}

var boot_tx_checked = false;
// A retry interval belongs to one committed packet. Any byte can be
// the auto-committing 64th, and WR_DONE can commit an empty packet.
var raw_retry_since: ?Absolute = null;

/// Before the first write after boot or a bounded timeout, release a still
/// full IN buffer within the new writer's deadline (see release_stuck_tx).
fn release_stuck_tx_at_boot(deadline: TxDeadline) error{Timeout}!void {
    if (deadline == .service_absolute) {
        try deadline.check_before_commit();
        if (boot_tx_checked) return;
        const full = fifo_full();
        if (full) try deadline.check_before_commit();
        boot_tx_checked = true;
        if (full and fifo_full()) release_stuck_tx();
        return;
    }
    if (zero_hold) {
        const limit = caller_limit(deadline);
        while (true) switch (zero_boot_recover(limit)) {
            .ready => return,
            .expired => return error.Timeout,
            .retry => try limit.check(service_now()),
        };
    }
    return recover_held_raw_at_boot(deadline);
}

noinline fn recover_held_raw_at_boot(deadline: TxDeadline) error{Timeout}!void {
    const cs = call_section(.zero_boot_recover);
    defer leave_section(cs);
    try deadline.check_before_commit();
    if (boot_tx_checked) return;
    const full = fifo_full();
    if (full) try deadline.check_before_commit();
    boot_tx_checked = true;
    if (full) {
        if (logger.raw_claim) logger.prepare_raw_commit();
        release_stuck_tx();
        if (logger.raw_claim) logger.note_raw_commit(null);
    }
}

fn caller_limit(deadline: TxDeadline) Deadline {
    return if (deadline == .caller_absolute) deadline.caller_absolute else .no_deadline;
}

const CommitCheck = enum { ready, expired, retry };

// A slow SYSTIMER handshake retries at the caller's interrupt level. A
// successful check samples time inside the same mask as the FIFO write.
inline fn check_masked_deadline(limit: Deadline) CommitCheck {
    if (!limit.can_be_reached()) return .ready;
    const now = masked_now() orelse return .retry;
    return if (limit.is_reached_by(now)) .expired else .ready;
}

noinline fn raw_poll_now() linksection(".ram_text") ?Absolute {
    if (host_test) return if (test_host.never_latches) null else test_host.get_time_since_boot();
    const systimer = @import("systimer.zig");
    const ticks = (comptime systimer.unit(0)).try_read_extended_resident() orelse return null;
    return .from_us(ticks / systimer.ticks_per_us());
}

inline fn masked_now() ?Absolute {
    if (host_test and test_host.never_latches) return null;
    if (host_test) return test_host.get_time_since_boot();
    const systimer = @import("systimer.zig");
    const root = @import("root");
    const stats = if (@hasDecl(root, "usj_masked_latch_stats")) &root.usj_masked_latch_stats else null;
    var ticks: u64 = 0;
    if (!(comptime systimer.unit(0)).try_read_extended_masked(stats, &ticks)) return null;
    return .from_us(ticks / systimer.ticks_per_us());
}

noinline fn zero_boot_recover(limit: Deadline) linksection(".ram_text") CommitCheck {
    const cs = call_section(.zero_boot_recover);
    defer leave_section(cs);
    const full = !boot_tx_checked and fifo_full();
    const check = check_masked_deadline(limit);
    if (check != .ready) return check;
    boot_tx_checked = true;
    if (full) release_stuck_tx();
    return .ready;
}

/// Claim the FIFO for raw TX. With holding disabled, serialize raw callers
/// and logging in the application. Service mode can grant immediately at an
/// attached unit boundary on the first attempt. A waiting caller must collect
/// its grant before the deadline or returns Busy.
pub fn lock_tx(deadline: Deadline) error{Busy}!void {
    if (comptime primary_owned) require_primary();
    return logger.lock_tx(deadline);
}

/// Release the raw TX grant so the logger can resume. Pairs with `lock_tx`.
pub fn unlock_tx() void {
    if (comptime primary_owned) require_primary();
    logger.unlock_tx();
}

/// Success means the host consumed every packet, including the zero-length
/// terminator when the final data packet fills EP1.
/// A host can consume packets before an application opens the port.
/// Timeout means the write or its final drain did not complete before the deadline.
/// A timeout can follow partial delivery; retrying the whole slice may duplicate data.
/// Serializes TX through lock_tx. Busy means the deadline expired before
/// claiming the writer. The deadline covers the whole write.
pub fn write_blocking(data: []const u8, deadline: Deadline) error{ Timeout, Busy }!usize {
    if (comptime primary_owned) require_primary();
    return logger.write_blocking(data, deadline);
}

fn write_data(data: []const u8, deadline: TxDeadline) error{Timeout}!void {
    try release_stuck_tx_at_boot(deadline);
    try wait_for_tx(deadline);
    var offset: usize = 0;
    while (offset < data.len) {
        const packet = data[offset..][0..@min(64, data.len - offset)];
        try commit_packet(packet, deadline);
        try wait_for_tx(deadline);
        offset += packet.len;
    }
}

/// Call after the final full packet drains. ESP-IDF v6.1.1's
/// usb_serial_jtag_isr_handler_default flushes the empty FIFO to end the IN transfer.
fn send_zlp(deadline: TxDeadline) error{Timeout}!void {
    if (deadline == .caller_absolute or deadline == .service_absolute) {
        try commit_packet(&.{}, deadline);
    } else {
        logger.raw_flush();
    }
    try wait_for_tx(deadline);
}

fn commit_packet(packet: []const u8, deadline: TxDeadline) error{Timeout}!void {
    if (deadline == .service_absolute) {
        try deadline.check_before_commit();
        for (packet) |byte| fifo_write(byte);
        if (packet.len < 64) fifo_flush();
        return;
    }
    if (zero_hold) {
        var staging: [64]u8 = undefined;
        const bytes = staging[0..packet.len];
        @memcpy(bytes, packet);
        const limit = caller_limit(deadline);
        while (true) switch (zero_raw_packet(bytes, limit)) {
            .ready => return,
            .expired => return error.Timeout,
            .retry => try limit.check(service_now()),
        };
    }
    return commit_held_packet(packet, deadline);
}

noinline fn commit_held_packet(packet: []const u8, deadline: TxDeadline) error{Timeout}!void {
    const cs = call_section(.zero_raw_packet);
    defer leave_section(cs);
    try deadline.check_before_commit();
    for (packet, 0..) |byte, index| {
        // The 64th byte flushes automatically (C3 TRM v1.4 §30.3.2; C6 TRM v1.2 §32.3.2).
        if (index == 63) logger.prepare_raw_commit();
        fifo_write(byte);
    }
    if (packet.len < 64) {
        logger.prepare_raw_commit();
        fifo_flush();
    }
    logger.note_raw_commit(null);
}

noinline fn zero_raw_packet(packet: []const u8, limit: Deadline) linksection(".ram_text") CommitCheck {
    const cs = call_section(.zero_raw_packet);
    defer leave_section(cs);
    const check = check_masked_deadline(limit);
    if (check != .ready) return check;
    // The caller stages at most 64 FIFO bytes in RAM before masking.
    for (packet) |byte| fifo_write(byte);
    if (packet.len < 64) fifo_flush();
    return .ready;
}

/// Buffered writer with bounded host-consumption waits. Inspect err after WriteFailed.
/// Each drain sends at most one 64-byte packet and gets one timeout, or the
/// shared `deadline` when set. A reservation that needs room sends packets the
/// same way until the moved bytes fit in the sent prefix. No failed bytes are
/// retained for a later message. Only the logger holds lines for a port open.
/// Flush to finish the transfer, including any required zero-length packet.
/// With logger holding enabled, retain lock_tx through the flush.
pub const Writer = struct {
    const tx_vtable: std.Io.Writer.VTable = .{ .drain = drain, .rebase = rebase, .flush = flush };

    interface: std.Io.Writer,
    storage: []u8,
    timeout: microzig.drivers.time.Duration = .from_ms(100),
    /// When set, every drain uses this deadline instead of `timeout`.
    deadline: ?Deadline = null,
    panic_start_us: ?u48 = null,
    err: ?error{Timeout} = null,
    zlp_deadline: ?TxDeadline = null,
    guard: ?*TransferGuard = null,

    pub fn init(buffer: []u8) Writer {
        return .{
            .interface = .{ .buffer = buffer, .vtable = &tx_vtable },
            .storage = buffer,
        };
    }

    /// Discards buffered bytes and restores the full buffer that drains shorten.
    /// A terminator owed for data already sent remains pending until flush.
    pub fn discard(self: *Writer) void {
        self.interface = .{ .buffer = self.storage, .vtable = &tx_vtable };
    }

    fn abandon_transfer(self: *Writer) void {
        self.discard();
        self.zlp_deadline = null;
    }

    fn fail(self: *Writer, err: error{Timeout}) std.Io.Writer.Error {
        self.abandon_transfer();
        self.err = err;
        return error.WriteFailed;
    }

    fn send_packet(self: *Writer, bytes: []const u8) std.Io.Writer.Error!usize {
        const deadline: TxDeadline = if (self.panic_start_us) |start|
            .{ .panic_start_us = start }
        else if (self.guard == null and logger.hold_enabled and logger.service_active)
            .{ .service_absolute = self.deadline orelse time.deadline_from(service_now(), self.timeout) }
        else if (self.deadline) |limit|
            if (self.guard == null) .{ .caller_absolute = limit } else .{ .absolute = limit }
        else
            .{ .absolute = time.deadline_from(tx_clock.get_time_since_boot(), self.timeout) };
        self.err = null;
        const packet = bytes[0..@min(64, bytes.len)];
        if (!self.send_guarded(packet, deadline)) return self.fail(error.Timeout);
        self.zlp_deadline = if (packet.len == 64) deadline else null;
        return packet.len;
    }

    noinline fn check_held_raw() void {
        const cs = log_interrupt.enter_critical_section();
        defer cs.leave();
        logger.check_raw();
    }

    fn send_guarded(self: *Writer, packet: []const u8, deadline: TxDeadline) bool {
        const guard = self.guard orelse {
            if (deadline == .service_absolute) {
                logger.require_service_grant();
            } else if (logger.hold_enabled) {
                check_held_raw();
            }
            if (packet.len == 0) {
                send_zlp(deadline) catch return false;
            } else {
                write_data(packet, deadline) catch return false;
            }
            return true;
        };
        if (!guard.wait(deadline)) return false;
        if (zero_hold) {
            var staging: [64]u8 = undefined;
            const bytes = staging[0..packet.len];
            @memcpy(bytes, packet);
            if (!guard.commit_guarded(bytes, deadline)) return false;
        } else if (!guard.commit_guarded(packet, deadline)) return false;
        return guard.wait(deadline);
    }

    fn flush(w: *std.Io.Writer) std.Io.Writer.Error!void {
        if (comptime primary_owned) require_primary();
        const self: *Writer = @alignCast(@fieldParentPtr("interface", w));
        try w.defaultFlush();
        const deadline = self.zlp_deadline orelse return;
        if (!self.send_guarded("", deadline)) return self.fail(error.Timeout);
        self.zlp_deadline = null;
    }

    fn rebase(w: *std.Io.Writer, preserve: usize, capacity: usize) std.Io.Writer.Error!void {
        if (comptime primary_owned) require_primary();
        const self: *Writer = @alignCast(@fieldParentPtr("interface", w));
        // Send until the reservation fits and the bytes to move are no more
        // than the sent prefix they move into, so relocation stays linear in
        // bytes sent; only the `preserve` bytes may be moved unsent.
        while (w.end > preserve) {
            const consumed = w.buffer.ptr - self.storage.ptr;
            if (self.storage.len - w.end >= capacity and w.end <= consumed) break;
            const n = try self.send_packet(w.buffer[0 .. w.end - preserve]);
            w.buffer = w.buffer[n..];
            w.end -= n;
        }
        @memmove(self.storage[0..w.end], w.buffered());
        w.buffer = self.storage;
    }

    fn drain(w: *std.Io.Writer, data: []const []const u8, splat: usize) std.Io.Writer.Error!usize {
        if (comptime primary_owned) require_primary();
        const self: *Writer = @alignCast(@fieldParentPtr("interface", w));
        if (w.end != 0) {
            const n = try self.send_packet(w.buffered());
            w.end -= n;
            w.buffer = if (w.end == 0) self.storage else w.buffer[n..];
            return 0; // Only bytes consumed from data count toward the result.
        }
        for (data, 0..) |bytes, i| {
            if (i == data.len - 1 and splat == 0) break;
            if (bytes.len == 0) continue;
            return self.send_packet(bytes);
        }
        return 0;
    }
};

const bench = if (host_test) null else microzig.options.hal.usb_serial_jtag_bench;

/// USB Serial/JTAG logger. Use `.logFn = logger.log` in std_options.
/// Holding uses fresh host IN tokens and the bus-reset latch. Service mode
/// drains queued lines without another log call. Use flush before discarding RAM.
/// In service mode, a formatter reservation larger than the 64-byte staging
/// buffer must fit in one contiguous unpublished ring span. A reservation
/// that would cross the ring wrap fails and the line is counted as lost.
pub const logger = if (host_test)
    Logger(if (@hasDecl(@import("root"), "stop_panic_runner")) 256 else 0, null)
else
    Logger(microzig.options.hal.usb_serial_jtag_log_hold_size, if (bench) |trace| if (@hasDecl(trace, "Loss")) trace.Loss else null else null);

// Retry cadence from the same diagnostic, using the WR_DONE recovery in
// release_stuck_tx for a buffer that still reads full.
const probe_retry_interval: microzig.drivers.time.Duration = .from_ms(500);

/// Time from observing an IN packet drain until the hold can release.
/// On Windows, pyserial 3.5's `Serial.open` calls SetCommState and then
/// PurgeComm(PURGE_RXCLEAR)
/// (serialwin32.py). On the C6 bench, immediate replay could lose lines to
/// that purge.
const open_settle: microzig.drivers.time.Duration = .from_ms(100);
const blind_retry_limit = 2;
const packet_timeout: microzig.drivers.time.Duration = .from_ms(2);
const panic_replay_limit: microzig.drivers.time.Duration = .from_ms(16);
const panic_report_limit: microzig.drivers.time.Duration = .from_ms(4);

// An ordinary Writer has no guard. The logger's synchronous sender stamps
// the byte writes and the final drain against the reset count.
const TransferGuard = struct {
    count: u32,
    touched: bool = false,
    panic_mode: bool = false,
    service_panic: bool = false,

    fn current(self: *const TransferGuard) linksection(call_text) bool {
        if (self.panic_mode) return !self.service_panic or int_raw() & reset == 0;
        fold_reset_latch();
        return self.count == bus_reset.count;
    }

    fn commit(self: *TransferGuard, packet: []const u8) linksection(call_text) bool {
        if (!self.current()) return false;
        self.touched = true;
        for (packet, 0..) |byte, index| {
            if (!zero_hold and self.service_panic) {
                if (!fifo_write_unless_reset(byte)) return false;
                continue;
            }
            if (index == 63) {
                if (!self.current()) return false;
                if (!self.panic_mode) clear_interrupts(token);
            }
            fifo_write(byte);
        }
        if (packet.len < 64) {
            if (!self.current()) return false;
            if (!self.panic_mode) clear_interrupts(token);
            fifo_flush();
        }
        return true;
    }

    noinline fn commit_guarded(self: *TransferGuard, packet: []const u8, deadline: TxDeadline) linksection(call_text) bool {
        // Keep reset checks, staging and commit together so fatal takeover
        // cannot append to a partial packet. The caller supplies at most 64 bytes.
        const cs = call_section(.zero_guarded_packet);
        defer leave_section(cs);
        if (!zero_hold and self.service_panic and deadline.reached()) return false;
        return self.commit(packet);
    }

    const Poll = enum { ready, full, reset_seen };

    noinline fn poll_guarded(self: *TransferGuard) linksection(call_text) Poll {
        const cs = call_section(.zero_guarded_poll);
        defer leave_section(cs);
        const full = fifo_full();
        if (!self.current()) return .reset_seen;
        return if (full) .full else .ready;
    }

    noinline fn timeout_guarded(self: *TransferGuard) linksection(call_text) bool {
        const cs = call_section(.zero_guarded_timeout);
        defer leave_section(cs);
        const full = fifo_full();
        if (!self.current()) return false;
        if (!full) return true;
        if (!self.panic_mode) clear_interrupts(token);
        release_stuck_tx();
        return false;
    }

    fn wait(self: *TransferGuard, deadline: TxDeadline) bool {
        while (true) {
            switch (self.poll_guarded()) {
                .ready => return true,
                .reset_seen => return false,
                .full => {},
            }
            if (deadline.reached()) return self.timeout_guarded();
        }
    }
};

fn Logger(comptime hold_size: usize, comptime loss_trace: ?type) type {
    comptime {
        if (hold_size == 0 and loss_trace != null)
            @compileError("the USB loss ledger requires a hold buffer");
    }
    return struct {
        const hold_enabled = hold_size != 0;
        const length_size = @sizeOf(usize);
        const Sequence = if (loss_trace != null) u8 else void;
        const entry_size: usize = length_size + @sizeOf(Sequence);
        const staging_vtable: std.Io.Writer.VTable = .{
            .drain = spill_drain,
            .rebase = spill_rebase,
            .flush = std.Io.Writer.noopFlush,
        };
        const HoldPhase = union(enum) {
            probe: ?microzig.drivers.time.Absolute,
            probe_pending: microzig.drivers.time.Absolute,
            tx_pending: microzig.drivers.time.Absolute,
            settling: microzig.drivers.time.Absolute,
            draining: ?Absolute,
            idle,
            inactive,
        };
        const HoldWait = union(enum) {
            probe,
            settle: microzig.drivers.time.Absolute,
        };
        var hold_bytes: [hold_size]u8 = undefined;
        var hold: struct {
            phase: HoldPhase = .{ .probe = null },
            len: usize = 0,
            lines: usize = 0,
            head: usize = 0,
            boot: bool = true,
            applied_reset_count: u32 = 0,
            polled_at: ?Absolute = null,
            blind: u8 = 0,
            inflight: ?Unit = null,
        } = .{};
        var service_active = false;
        var call_driven_users: usize = 0;
        var raw_claim = false;
        // Written only by the logger handler. A higher-level handler can sample it.
        var body_active = false;

        const HoldRequest = struct {
            mark: u32 = 0,
            detached: bool = false,
        };

        var requests: struct {
            hold: HoldRequest = .{},
            raw: ?Deadline = null,
            raw_mark: u32 = 0,
            release_mark: u32 = 0,
        } = .{};

        var irq_state: struct {
            used: usize = 0,
            tail: usize = 0,
            unit: ?ServiceUnit = null,
            raw_request: ?Deadline = null,
            raw_granted: bool = false,
            raw_applied: u32 = 0,
            raw_immediate: bool = false,
            hold_applied: u32 = 0,
            unit_in_flight: bool = false,
            detached: bool = false,
            can_drain: bool = false,
            line_progress: usize = 0,
        } = .{};

        const ServiceUnit = struct {
            touched: bool = false,
            sent: usize = 0,
            final: bool = false,
            commit_time: Absolute,
            report_count: usize,
        };
        const Unit = struct {
            guard: TransferGuard,
            sent: usize = 0,
            commit_time: Absolute,
            report_count: usize = 0,
        };
        const loss_format = "\r\n[usb logger: lost at most {d} lines since last confirmed report]\r\n";

        var buffer: [64]u8 = undefined;
        // Keep its flash vtable out of the compiler's merged RAM object
        // containing the shared service state.
        var writer linksection(".data.usj_writer") = Writer.init(&buffer);
        // All state accesses are guarded by critical sections, or owned by the
        // context that claimed the writer (host_stalled).
        var state: log_state.State = .{};
        var panic_mode = false;

        fn begin_hold() linksection(call_text) void {
            state.host_stalled = false;
            if (!hold_enabled) return;
            const full_since = if (fifo_full()) tx_clock.get_time_since_boot() else null;
            hold.phase = .{ .probe = full_since };
            hold.boot = false;
            hold.polled_at = null;
            hold.blind = 0;
            clear_interrupts(token);
        }

        // All transition helpers run under the critical section.
        fn fold_reset() linksection(call_text) bool {
            if (panic_mode) return false;
            fold_reset_latch();
            const changed = bus_reset.count != hold.applied_reset_count;
            hold.applied_reset_count = bus_reset.count;
            if (changed or (hold_enabled and hold.boot)) begin_hold();
            return changed;
        }

        fn start_hold() void {
            if (hold_enabled and service_active) unreachable;
            if (zero_hold) return start_hold_zero();
            return start_hold_held();
        }

        noinline fn start_hold_zero() linksection(".ram_text") void {
            const cs = call_section(.zero_start_hold);
            defer leave_section(cs);
            start_hold_masked();
        }

        noinline fn start_hold_held() void {
            const cs = log_interrupt.enter_critical_section();
            defer cs.leave();
            start_hold_masked();
        }

        inline fn start_hold_masked() void {
            fold_reset_latch();
            hold.applied_reset_count = bus_reset.count;
            if (hold_enabled) retire_unit(false);
            begin_hold();
        }

        fn activate_service() void {
            if (!hold_enabled or service_active) return;
            if (call_driven_users != 0 or state.busy or hold.inflight != null)
                @panic("USB Serial/JTAG service activation requires a quiescent logger");
            irq_state.used = hold.len - hold.head;
            irq_state.tail = hold.len % hold_size;
            hold.head %= hold_size;
            service_active = true;
            if (hold.phase == .inactive) hold.phase = .idle;
            set_service_pend(true);
        }

        // Reserve the linear queue's mode before any call-driven work. A
        // waiter can yield before it acquires the writer claim.
        noinline fn begin_call_driven() bool {
            if (!hold_enabled) return true;
            if (service_active) return false;
            return reserve_call_driven();
        }

        noinline fn reserve_call_driven() bool {
            const cs = log_interrupt.enter_critical_section();
            defer cs.leave();
            if (service_active) return false;
            call_driven_users += 1;
            return true;
        }

        noinline fn end_call_driven() void {
            if (!hold_enabled) return;
            const cs = log_interrupt.enter_critical_section();
            defer cs.leave();
            call_driven_users -= 1;
        }

        fn owed() bool {
            return hold.lines != 0 or state.dropped_lines != 0 or hold.inflight != null;
        }

        fn pending() bool {
            return hold.phase == .probe_pending or hold.phase == .tx_pending;
        }

        fn settle(now: Absolute) void {
            hold.polled_at = null;
            hold.phase = .{ .settling = microzig.drivers.time.make_timeout(now, open_settle) };
        }

        fn elapsed(since: Absolute, duration: microzig.drivers.time.Duration, now: Absolute) bool {
            return time.deadline_from(since, duration).is_reached_by(now);
        }

        fn deadline_reached(deadline: Deadline) bool {
            return deadline.can_be_reached() and deadline.is_reached_by(tx_clock.get_time_since_boot());
        }

        fn retry_due(since: Absolute, now: Absolute) bool {
            if (!elapsed(since, probe_retry_interval, now)) return false;
            if (hold.polled_at) |polled_at| return elapsed(polled_at, packet_timeout, now);
            return true;
        }

        const ProbeCommit = enum { fresh, retry };

        fn probe_commit(phase: HoldPhase, comptime kind: ProbeCommit, deadline: Deadline) bool {
            if (deadline_reached(deadline)) return false;
            if (fold_reset()) return false;
            // A first pending poll can latch after the pass sampled
            // readiness. Leave it for the next pass to establish the spacing.
            if (kind == .retry and pending() and hold.polled_at == null and int_raw() & token != 0)
                return false;
            // A call-driven log verifies the claim is free here.
            // A call-driven flush already holds it.
            const already_claimed = state.busy;
            state.busy = true;
            defer if (!already_claimed) state.release();
            clear_interrupts(token);
            fifo_flush();
            boot_tx_checked = true;
            hold.phase = phase;
            return true;
        }

        fn retry_probe(now: Absolute, deadline: Deadline) void {
            if (!probe_commit(.{ .probe = now }, .retry, deadline)) return;
            hold.blind +|= 1;
        }

        fn retry_pending(now: Absolute, deadline: Deadline) bool {
            const phase: HoldPhase = if (hold.phase == .probe_pending)
                .{ .probe_pending = now }
            else
                .{ .tx_pending = now };
            if (!probe_commit(phase, .retry, deadline)) return false;
            if (hold.polled_at == null) hold.blind +|= 1;
            hold.polled_at = null;
            return true;
        }

        fn observed_token(now: Absolute) void {
            if (hold.polled_at == null) {
                hold.polled_at = now;
                hold.blind = 0;
            }
        }

        /// Called only on a fatal path that never returns to the interrupted owner.
        pub fn prepare_panic() void {
            if (comptime primary_owned) require_primary();
            if (host_test) {
                test_host.masked = true;
            } else {
                microzig.cpu.interrupt.disable_interrupts();
            }
            if (hold_enabled and service_active) {
                if (!panic_mode) prepare_service_panic();
                return;
            }
            state.takeover(&writer.interface.end);
            writer.abandon_transfer();
            panic_mode = true;
            raw_claim = false;
            hold.inflight = null;
            if (hold_enabled) {
                hold.phase = .inactive;
                state.dropped_lines +|= hold.lines;
                hold.len = 0;
                hold.head = 0;
                hold.lines = 0;
            }
        }

        /// True after fatal takeover. Log wrappers can skip work that depends
        /// on peripherals other than the panic logger.
        pub fn is_panicking() bool {
            if (comptime primary_owned) require_primary();
            return panic_mode;
        }

        // The optional bench callbacks run under the same critical section
        // as the counter updates and carry no state in normal images.
        fn record_drop_with(comptime ledger: ?type, sequence: Sequence) linksection(call_text) void {
            state.count_dropped();
            if (ledger) |trace| trace.drop(sequence);
        }

        fn record_drop(sequence: Sequence) linksection(call_text) void {
            record_drop_with(loss_trace, sequence);
        }

        noinline fn count_dropped(sequence: Sequence) linksection(call_text) void {
            const cs = log_interrupt.enter_critical_section();
            defer cs.leave();
            record_drop(sequence);
        }

        fn confirm_report_with(comptime ledger: ?type, count: usize) linksection(call_text) void {
            state.confirm_report(count);
            if (ledger) |trace| trace.confirm_report();
        }

        fn confirm_report(count: usize) linksection(call_text) void {
            confirm_report_with(loss_trace, count);
        }

        /// Owner only: drops the current call's line. Replay accounts for its own line.
        fn drop_line(guard: *const TransferGuard, sequence: Sequence) void {
            writer.abandon_transfer();
            mark_dropped(guard, sequence);
        }

        noinline fn mark_dropped(guard: *const TransferGuard, sequence: Sequence) linksection(call_text) void {
            const cs = call_section(.zero_drop_line);
            defer leave_section(cs);
            state.host_stalled = guard.current();
            record_drop(sequence);
        }

        fn print_line(w: *std.Io.Writer, comptime service_mode: bool, comptime format: []const u8, args: anytype) std.Io.Writer.Error!void {
            const current_time = (if (panic_mode)
                tx_clock.get_time_since_boot_for_panic()
            else
                logger_now(service_mode)).to_us();
            try w.print(format ++ "\r\n", .{ current_time / std.time.us_per_s, current_time % std.time.us_per_s } ++ args);
        }

        fn send_line(comptime format: []const u8, args: anytype) std.Io.Writer.Error!void {
            try print_line(&writer.interface, false, format, args);
            try writer.interface.flush();
        }

        fn spill_drain(w: *std.Io.Writer, data: []const []const u8, splat: usize) std.Io.Writer.Error!usize {
            try spill_rebase(w, 0, 0);
            return w.writeSplat(data, splat);
        }

        // Switch the same formatter to direct TX, keeping any requested suffix
        // buffered for a writableSlicePreserve reservation.
        fn spill_rebase(w: *std.Io.Writer, preserve: usize, capacity: usize) std.Io.Writer.Error!void {
            if (preserve +| capacity > writer.storage.len) return error.WriteFailed;
            const staged = w.buffered();
            const split = staged.len -| preserve;
            writer.discard();
            try w.writeAll(staged[0..split]);
            const suffix = staged[split..];
            try w.ensureUnusedCapacity(suffix.len + capacity);
            try w.writeAll(suffix);
        }

        // The previous queue has drained. Stage this line in the same RAM
        // budget and stream excess bytes without restarting the formatter.
        fn stage_or_send_line(sequence: Sequence, comptime format: []const u8, args: anytype) std.Io.Writer.Error!void {
            writer.err = null;
            if (hold_size > entry_size) {
                writer.interface = .{ .buffer = hold_bytes[entry_size..], .vtable = &staging_vtable };
            }
            defer writer.abandon_transfer();
            try print_line(&writer.interface, false, format, args);
            if (writer.interface.vtable == &staging_vtable) {
                append_line(&hold_bytes, writer.interface.end, sequence);
            } else {
                try writer.interface.flush();
            }
        }

        fn save_line(sequence: Sequence, comptime format: []const u8, args: anytype) std.Io.Writer.Error!void {
            const space = hold_bytes[hold.len..];
            if (space.len < entry_size) return error.WriteFailed;
            var fixed: std.Io.Writer = .fixed(space[entry_size..]);
            try print_line(&fixed, false, format, args);
            append_line(space, fixed.end, sequence);
        }

        noinline fn append_line(space: []u8, len: usize, sequence: Sequence) void {
            std.mem.writeInt(usize, space[0..length_size], len, .little);
            if (loss_trace != null) space[length_size] = sequence;
            const cs = log_interrupt.enter_critical_section();
            defer cs.leave();
            hold.len += entry_size + len;
            hold.lines += 1;
        }

        fn first_line() []const u8 {
            const entry = hold_bytes[hold.head..hold.len];
            const len = std.mem.readInt(usize, entry[0..length_size], .little);
            return entry[entry_size..][0..len];
        }

        fn retire_unit(confirmed: bool) void {
            const unit = hold.inflight orelse return;
            hold.inflight = null;
            if (!unit.guard.touched) return;
            if (unit.report_count != 0) {
                if (confirmed) confirm_report(unit.report_count);
            } else {
                const sequence = if (loss_trace != null) hold_bytes[hold.head + length_size] else {};
                hold.head += entry_size + first_line().len;
                hold.lines -= 1;
                if (!confirmed) record_drop(sequence);
            }
        }

        fn confirm_drained_unit() void {
            if (hold.inflight) |unit| {
                // A final short packet or ZLP resets the cursor. A touched
                // unit at that position is waiting for its final drain.
                if (unit.guard.touched and unit.sent == 0) retire_unit(true);
            }
        }

        fn reconcile_unit() linksection(call_text) void {
            if (!hold_enabled) return;
            if (hold.inflight) |unit| {
                if (unit.guard.count != hold.applied_reset_count) retire_unit(false);
            }
        }

        noinline fn compact() void {
            if (hold.head == 0) return;
            const remaining = hold_bytes[hold.head..hold.len];
            @memmove(hold_bytes[0..remaining.len], remaining);
            const cs = log_interrupt.enter_critical_section();
            defer cs.leave();
            hold.len = remaining.len;
            hold.head = 0;
        }

        fn rehold(now: Absolute) void {
            hold.phase = .{ .tx_pending = now };
            hold.blind = 0;
            hold.polled_at = null;
        }

        // DATA_FREE was sampled and its reset fold succeeded. Confirm the
        // preceding packet and send at most one packet of the selected unit.
        fn send_next(now: Absolute, allow_report: bool, deadline: Deadline) error{Timeout}!void {
            confirm_drained_unit();
            if (hold.inflight == null) {
                const report = if (allow_report) state.dropped_lines else 0;
                if (report == 0 and hold.lines == 0) return;
                if (report != 0) if (loss_trace) |trace| trace.begin_report();
                hold.inflight = .{
                    .guard = .{ .count = hold.applied_reset_count },
                    .commit_time = now,
                    .report_count = report,
                };
            }
            const unit = &hold.inflight.?;
            var report_buffer: [96]u8 = undefined;
            const bytes = if (unit.report_count == 0)
                first_line()
            else
                std.fmt.bufPrint(&report_buffer, loss_format, .{unit.report_count}) catch unreachable;
            const left = bytes[unit.sent..];
            const packet = left[0..@min(left.len, 64)];
            if (deadline_reached(deadline)) return error.Timeout;
            if (!unit.guard.commit(packet)) {
                _ = fold_reset();
                reconcile_unit();
                return;
            }
            unit.commit_time = tx_clock.get_time_since_boot();
            unit.sent += packet.len;
            if (unit.sent == bytes.len and packet.len < 64) unit.sent = 0;
        }

        noinline fn release() linksection(call_text) void {
            const cs = call_section(.zero_release);
            defer leave_section(cs);
            _ = fold_reset();
            reconcile_unit();
            state.release();
        }

        noinline fn pend() linksection(".ram_text") void {
            const cs = service_section(.pend);
            defer leave_section(cs);
            set_service_pend(true);
        }

        fn change_hold(comptime site: CriticalSectionSite, detached: bool) u32 {
            return publish_hold(site, detached) orelse @panic("USB Serial/JTAG detach with raw TX locked");
        }

        noinline fn publish_hold(comptime site: CriticalSectionSite, detached: bool) linksection(".ram_text") ?u32 {
            const cs = service_section(site);
            defer leave_section(cs);
            if (irq_state.raw_granted) return null;
            requests.hold.detached = detached;
            requests.hold.mark +%= 1;
            set_service_pend(true);
            return requests.hold.mark;
        }

        noinline fn hold_applied(mark: u32) linksection(".ram_text") bool {
            const cs = service_section(.detach_mark);
            defer leave_section(cs);
            return irq_state.hold_applied == mark;
        }

        const ServiceSample = struct {
            hold_request: HoldRequest,
            raw: ?Deadline,
            raw_mark: u32,
            release_mark: u32,
            raw_granted: bool,
            raw_applied: u32,
            lines: usize,
            losses: usize,

            fn owed(self: ServiceSample) bool {
                return self.lines != 0 or self.losses != 0;
            }
        };

        // A traced transaction keeps the ledger and count under one mask,
        // and is measured at its own site. With Loss absent the product
        // transaction has no trace type or callbacks to instantiate.
        fn LossSection(comptime product: CriticalSectionSite, comptime traced: CriticalSectionSite) type {
            return struct {
                const site = if (loss_trace == null) product else traced;
                const Trace = if (site == traced) loss_trace else null;

                comptime {
                    if (Trace != null and !std.mem.startsWith(u8, @tagName(site), "selftest_"))
                        @compileError("a loss ledger callback needs a self-test timing site");
                }

                inline fn enter() @TypeOf(service_section(site)) {
                    return service_section(site);
                }
            };
        }

        noinline fn sample_service(sample: *ServiceSample) linksection(".ram_text") void {
            const Section = LossSection(.body_sample, .selftest_sample);
            const cs = Section.enter();
            defer leave_section(cs);
            // Snapshot the ledger with the numeric report count. A producer
            // preempting after this sample belongs to a later report.
            if (Section.Trace) |trace| {
                if (irq_state.unit == null and state.dropped_lines != 0) trace.begin_report();
            }
            sample.* = .{
                .hold_request = requests.hold,
                .raw = requests.raw,
                .raw_mark = requests.raw_mark,
                .release_mark = requests.release_mark,
                .raw_granted = irq_state.raw_granted,
                .raw_applied = irq_state.raw_applied,
                .lines = hold.lines,
                .losses = state.dropped_lines,
            };
        }

        noinline fn publish_service() linksection(".ram_text") void {
            const cs = service_section(.body_publish);
            defer leave_section(cs);
            irq_state.can_drain = hold.phase == .draining and !irq_state.detached and !irq_state.raw_granted;
            irq_state.unit_in_flight = irq_state.unit != null;
            irq_state.hold_applied = body_hold_mark;
        }

        var body_hold_mark: u32 = 0;
        var body_release_mark: u32 = 0;
        var body_had_grant = false;

        noinline fn apply_raw(sample: *ServiceSample, grant: bool) linksection(".ram_text") bool {
            const cs = service_section(.body_grant);
            defer leave_section(cs);
            if (requests.raw_mark != sample.raw_mark or requests.hold.mark != body_hold_mark) return false;
            irq_state.raw_immediate = grant and sample.raw_mark != sample.raw_applied;
            irq_state.raw_applied = sample.raw_mark;
            irq_state.raw_granted = grant;
            sample.raw_applied = sample.raw_mark;
            sample.raw_granted = grant;
            return grant;
        }

        fn service_grant_raw(sample: *ServiceSample, now: Absolute) bool {
            if (sample.raw_granted) return true;
            const deadline = sample.raw orelse return false;
            if (irq_state.detached or irq_state.unit != null) return false;
            return apply_raw(sample, sample.raw_mark != sample.raw_applied or !deadline.is_reached_by(now));
        }

        fn service_enables(sample: ServiceSample) u32 {
            if (irq_state.detached) return 0;
            if (sample.raw_granted) return reset;
            return reset | switch (hold.phase) {
                .probe => |since| if (!sample.owed()) @as(u32, 0) else token | (if (since != null and hold.blind < blind_retry_limit) sof else 0),
                .probe_pending, .tx_pending => empty |
                    (if (hold.polled_at == null) token else 0) |
                    (if (hold.polled_at != null or hold.blind < blind_retry_limit) sof else 0),
                .settling => sof,
                .draining => empty | sof,
                .idle => 0,
                .inactive => unreachable,
            };
        }

        fn service_hold(full: bool, now: Absolute) void {
            service_retire(false);
            hold.boot = false;
            hold.polled_at = null;
            hold.blind = 0;
            clear_interrupts(token | empty | sof);
            hold.phase = .{ .probe = if (full) now else null };
        }

        // Called exclusively by dispatch_service_interrupt, with higher
        // priorities enabled by the trap path.
        fn service() void {
            if (comptime primary_owned) require_primary();
            set_service_pend(false);
            if (panic_mode) return;
            if (host_test) test_host.handler_service_runs += 1;
            const raw = int_raw();
            const preserve_wakes = irq_state.detached or body_had_grant;
            const events = if (preserve_wakes) 0 else raw & (token | empty | sof);
            if (events != 0) clear_interrupts(events);
            if (raw & reset != 0) fold_sampled_reset();

            var sample: ServiceSample = undefined;
            sample_service(&sample);
            const full = fifo_full();
            const now = service_now();
            const new_hold = sample.hold_request.mark != body_hold_mark;
            body_hold_mark = sample.hold_request.mark;
            defer {
                if (!panic_mode) {
                    body_had_grant = sample.raw_granted;
                    publish_service();
                    set_int_ena(service_enables(sample));
                }
            }
            irq_state.detached = sample.hold_request.detached;
            const reset_late = service_fold_new_reset(now);
            const resync = sample.release_mark != body_release_mark;
            body_release_mark = sample.release_mark;
            if (sample.raw_mark != sample.raw_applied and (sample.raw == null or irq_state.detached or irq_state.unit != null)) {
                _ = apply_raw(&sample, false);
            }

            if (reset_late or hold.applied_reset_count != bus_reset.count or new_hold or hold.boot) {
                hold.applied_reset_count = bus_reset.count;
                if (!reset_late) service_hold(full, now);
                if (irq_state.unit == null) _ = service_grant_raw(&sample, now);
                return;
            }
            if (irq_state.detached or sample.raw_granted) return;
            if (resync) {
                if (full) {
                    if (!pending()) hold.blind = 0;
                    hold.phase = .{ .tx_pending = now };
                    hold.polled_at = null;
                    clear_interrupts(token | empty | sof);
                    _ = service_grant_raw(&sample, now);
                    return;
                }
                if (hold.phase == .draining) hold.phase = .idle;
            }
            if (!service_grant_raw(&sample, now)) service_phase(full, events & token != 0, now, &sample);
        }

        inline fn service_fold_new_reset(now: Absolute) bool {
            if (int_raw() & reset == 0) return false;
            fold_sampled_reset();
            hold.applied_reset_count = bus_reset.count;
            service_hold(fifo_full(), now);
            return true;
        }

        inline fn service_stopped() bool {
            // One word, written by request publishers. A newly published hold
            // prevents further FIFO work before the next run applies it.
            return @as(*volatile bool, &panic_mode).* or @as(*volatile u32, &requests.hold.mark).* != body_hold_mark;
        }

        fn service_commit(now: Absolute) bool {
            if (service_stopped() or service_fold_new_reset(now)) return false;
            fifo_flush();
            return true;
        }

        fn service_recommit(now: Absolute) bool {
            if (!fifo_full()) {
                set_service_pend(true);
                return false;
            }
            return service_commit(now);
        }

        fn service_phase(full: bool, polled: bool, now: Absolute, sample: *ServiceSample) void {
            switch (hold.phase) {
                .probe => |since| {
                    if (polled and sample.owed()) {
                        if (!service_commit(now)) return;
                        boot_tx_checked = true;
                        hold.blind = 0;
                        hold.polled_at = null;
                        hold.phase = .{ .probe_pending = now };
                    } else if (!full) {
                        hold.phase = .{ .probe = null };
                    } else if (since) |start| {
                        if (sample.owed() and retry_due(start, now)) {
                            if (!service_recommit(now)) return;
                            boot_tx_checked = true;
                            hold.blind +|= 1;
                            hold.phase = .{ .probe = now };
                        }
                    }
                    return;
                },
                .probe_pending, .tx_pending => |last| {
                    if (!full) {
                        if (service_fold_new_reset(now)) return;
                        settle(now);
                    } else {
                        if (polled) observed_token(now);
                        if (retry_due(last, now)) {
                            if (!service_recommit(now)) return;
                            if (hold.polled_at == null) hold.blind +|= 1;
                            hold.polled_at = null;
                            if (hold.phase == .probe_pending)
                                hold.phase = .{ .probe_pending = now }
                            else
                                hold.phase = .{ .tx_pending = now };
                        }
                    }
                    return;
                },
                .settling => |until| {
                    if (!until.is_reached_by(now)) return;
                    hold.phase = .{ .draining = null };
                },
                .idle => {
                    if (!sample.owed()) return;
                    hold.phase = .{ .draining = null };
                },
                .draining => {},
                .inactive => unreachable,
            }
            if (full) {
                const since = if (irq_state.unit) |unit| unit.commit_time else hold.phase.draining orelse {
                    hold.phase.draining = now;
                    return;
                };
                if (elapsed(since, packet_timeout, now)) {
                    if (!service_recommit(now)) return;
                    service_retire(false);
                    rehold(now);
                    _ = service_grant_raw(sample, now);
                }
                return;
            }
            if (service_fold_new_reset(now)) return;
            hold.phase.draining = null;
            if (irq_state.unit) |unit| if (unit.final) {
                service_retire(true);
                sample_service(sample);
            };
            if (service_stopped()) return;
            if (service_grant_raw(sample, now)) return;
            if (!sample.owed() and irq_state.unit == null) {
                hold.phase = .idle;
            } else {
                service_send_packet(.service, now, sample.losses, .no_deadline) catch unreachable;
            }
        }

        fn ring_write(offset: usize, bytes: []const u8) void {
            const start = offset % hold_size;
            const first = @min(bytes.len, hold_size - start);
            @memcpy(hold_bytes[start..][0..first], bytes[0..first]);
            @memcpy(hold_bytes[0 .. bytes.len - first], bytes[first..]);
        }

        fn ring_read(offset: usize, bytes: []u8) void {
            const start = offset % hold_size;
            const first = @min(bytes.len, hold_size - start);
            @memcpy(bytes[0..first], hold_bytes[start..][0..first]);
            @memcpy(bytes[first..], hold_bytes[0 .. bytes.len - first]);
        }

        fn ring_line_size() usize {
            var header: [length_size]u8 = undefined;
            ring_read(hold.head, &header);
            return std.mem.readInt(usize, &header, .little);
        }

        noinline fn retire_shared(size: usize, lost: bool, sequence: Sequence, confirmed_report: usize) linksection(".ram_text") void {
            const Section = LossSection(.body_retire, .selftest_retire);
            const cs = Section.enter();
            defer leave_section(cs);
            if (lost) record_drop_with(Section.Trace, sequence);
            if (confirmed_report != 0) confirm_report_with(Section.Trace, confirmed_report);
            if (size != 0) {
                irq_state.used -= size;
                hold.lines -= 1;
                irq_state.line_progress +%= 1;
            }
        }

        fn ring_remove_line(lost: bool) void {
            const size = entry_size + ring_line_size();
            const sequence = if (loss_trace != null) hold_bytes[(hold.head + length_size) % hold_size] else {};
            retire_shared(size, lost, sequence, 0);
            hold.head = (hold.head + size) % hold_size;
        }

        fn service_retire(confirmed: bool) void {
            const unit = irq_state.unit orelse return;
            irq_state.unit = null;
            if (!unit.touched) return;
            if (unit.report_count == 0) {
                ring_remove_line(!confirmed);
            } else if (confirmed) {
                retire_shared(0, false, if (loss_trace != null) 0 else {}, unit.report_count);
            }
        }

        const PacketContext = enum { service, fatal };

        inline fn service_write_byte(comptime context: PacketContext, byte: u8, now: Absolute) bool {
            if (host_test) test_host.observe_service_write(.byte);
            if (context == .service and service_stopped()) return false;
            if (fifo_write_unless_reset(byte)) return true;
            if (context == .service) _ = service_fold_new_reset(now);
            return false;
        }

        fn service_send_packet(comptime context: PacketContext, now: Absolute, report: usize, deadline: Deadline) error{Timeout}!void {
            const new_unit = irq_state.unit == null;
            if (new_unit) {
                if (context == .fatal and report == 0 and hold.lines == 0) return;
                // The service body already took this snapshot in sample_service.
                // Fatal takeover runs with the global mask held throughout.
                if (context == .fatal and report != 0) if (loss_trace) |trace| trace.begin_report();
                irq_state.unit = .{ .commit_time = now, .report_count = report };
            }
            const unit = &irq_state.unit.?;
            const packet_size = 64;
            var storage: [96]u8 = undefined;
            const size, const packet = if (unit.report_count == 0) payload: {
                const size = ring_line_size();
                const packet = storage[0..@min(size - unit.sent, packet_size)];
                ring_read(hold.head + entry_size + unit.sent, packet);
                break :payload .{ size, packet };
            } else payload: {
                const text = std.fmt.bufPrint(&storage, loss_format, .{unit.report_count}) catch unreachable;
                const left = text[unit.sent..];
                break :payload .{ text.len, left[0..@min(left.len, packet_size)] };
            };
            const len = packet.len;
            // A packet is staged as one bounded operation. Clock reads
            // belong before staging, with reset checked at every write.
            if (context == .fatal and deadline.is_reached_by(tx_clock.get_time_since_boot_for_panic())) {
                if (new_unit) irq_state.unit = null;
                return error.Timeout;
            }
            var first: usize = 0;
            if (!unit.touched and len != 0) {
                if (!service_write_byte(context, packet[0], now)) return;
                unit.touched = true;
                first = 1;
            }
            // The final byte of a full packet also commits it.
            for (packet[first..len]) |byte| {
                if (!service_write_byte(context, byte, now)) return;
            }
            if (len < packet_size) {
                if (host_test) test_host.observe_service_write(.wr_done);
                if (context == .fatal) {
                    if (int_raw() & reset != 0) return;
                    fifo_flush();
                } else if (!service_commit(now)) return;
            }
            if (context == .service) {
                if (bench) |trace| if (@hasDecl(trace.Timing, "commit")) trace.Timing.commit();
            }
            unit.sent += len;
            unit.final = unit.sent == size and len < packet_size;
            unit.commit_time = if (context == .fatal) tx_clock.get_time_since_boot_for_panic() else now;
            if (unit.report_count == 0) {
                if (context == .service) line_progress() else irq_state.line_progress +%= 1;
            }
        }

        noinline fn line_progress() linksection(".ram_text") void {
            const cs = service_section(.body_progress);
            defer leave_section(cs);
            irq_state.line_progress +%= 1;
        }

        const RingWriter = struct {
            interface: std.Io.Writer,
            scratch: []u8,
            start: usize,
            masked: bool,
            reserved: usize = 0,
            len: usize = 0,
            truncated: bool = false,
            in_ring: bool = false,

            const payload_capacity = hold_size - entry_size;

            const vtable: std.Io.Writer.VTable = .{
                .drain = drain,
                .rebase = rebase,
            };

            fn reserve(self: *RingWriter, needed: usize) std.Io.Writer.Error!void {
                var waiting_since: ?Absolute = null;
                var progress: usize = 0;
                while (true) {
                    const space = producer_space();
                    self.reserved = space.available;
                    if (needed <= self.reserved) return;
                    if (self.masked or !space.can_wait) return error.WriteFailed;
                    const now = service_now();
                    if (waiting_since) |start| {
                        if (progress == space.progress and elapsed(start, packet_timeout, now))
                            return error.WriteFailed;
                    }
                    if (waiting_since == null or progress != space.progress) {
                        waiting_since = now;
                        progress = space.progress;
                    }
                    pend();
                }
            }

            fn put(self: *RingWriter, bytes: []const u8) std.Io.Writer.Error!void {
                const count = @min(bytes.len, payload_capacity - self.len);
                if (count != 0) {
                    const needed = entry_size + self.len + count;
                    // Only the claimed producer can consume its reservation.
                    if (needed > self.reserved) try self.reserve(needed);
                    ring_write(self.start + self.len, bytes[0..count]);
                }
                self.len += count;
                self.truncated = self.truncated or count < bytes.len;
            }

            fn write_line(self: *RingWriter, comptime format: []const u8, args: anytype) std.Io.Writer.Error!void {
                try self.reserve(entry_size + 2);
                try print_line(&self.interface, true, format, args);
                try self.interface.flush();
            }

            fn keep_prefix(self: *RingWriter, prefix: usize) std.Io.Writer.Error!void {
                if (self.in_ring) {
                    self.len += prefix;
                } else {
                    try self.put(self.interface.buffer[0..prefix]);
                }
            }

            fn drain(w: *std.Io.Writer, data: []const []const u8, splat: usize) std.Io.Writer.Error!usize {
                if (comptime primary_owned) require_primary();
                const self: *RingWriter = @fieldParentPtr("interface", w);
                try self.keep_prefix(w.end);
                self.in_ring = false;
                w.buffer = self.scratch;
                w.end = 0;
                for (data[0 .. data.len - 1]) |bytes| try self.put(bytes);
                const pattern = data[data.len - 1];
                if (pattern.len != 0) {
                    var remaining = splat;
                    while (remaining > 0 and self.len < payload_capacity) : (remaining -= 1)
                        try self.put(pattern);
                    self.truncated = self.truncated or remaining != 0;
                }
                // Drain consumes the entire valid input even when only a
                // prefix fits in the ring. Buffered bytes are counted separately.
                return std.Io.Writer.countSplat(data, splat);
            }

            fn rebase(w: *std.Io.Writer, preserve: usize, capacity: usize) std.Io.Writer.Error!void {
                if (comptime primary_owned) require_primary();
                const self: *RingWriter = @fieldParentPtr("interface", w);
                const span = preserve +| capacity;
                const kept = @min(w.end, preserve);
                const prefix = w.end - kept;
                const suffix = w.buffer[prefix..w.end];
                if (span <= self.scratch.len) {
                    if (!self.in_ring) return w.defaultRebase(preserve, capacity);
                    try self.keep_prefix(prefix);
                    @memcpy(self.scratch[0..kept], suffix);
                    w.buffer = self.scratch;
                    self.in_ring = false;
                } else {
                    const offset = self.len +| prefix;
                    if (span > payload_capacity -| offset) return error.WriteFailed;
                    const start = (self.start + offset) % hold_size;
                    if (span > hold_size - start) return error.WriteFailed;
                    try self.reserve(entry_size + offset + span);
                    try self.keep_prefix(prefix);
                    const contiguous = @min(hold_size - start, self.reserved - entry_size - offset);
                    const window = hold_bytes[start..][0..contiguous];
                    if (!self.in_ring) @memcpy(window[0..kept], suffix);
                    w.buffer = window;
                    self.in_ring = true;
                }
                w.end = kept;
            }
        };

        const ProducerSpace = struct { available: usize, progress: usize, can_wait: bool };

        noinline fn producer_space() linksection(".ram_text") ProducerSpace {
            const cs = service_section(.producer_space);
            defer leave_section(cs);
            return .{
                .available = hold_size - irq_state.used,
                .progress = irq_state.line_progress,
                .can_wait = irq_state.can_drain and requests.raw == null and requests.hold.mark == irq_state.hold_applied,
            };
        }

        noinline fn producer_claim(sequence: Sequence) linksection(".ram_text") ?usize {
            const Section = LossSection(.producer_claim, .selftest_claim);
            const cs = Section.enter();
            defer leave_section(cs);
            if (state.claim() == null) {
                if (Section.Trace) |trace| trace.drop(sequence);
                set_service_pend(true);
                return null;
            }
            return irq_state.tail;
        }

        noinline fn producer_publish(sequence: Sequence, tail: usize, entry_len: usize, lost: bool, release_claim: bool) linksection(".ram_text") void {
            const next_tail = (tail + entry_len) % hold_size;
            const Section = LossSection(.producer_publish, .selftest_publish);
            const cs = Section.enter();
            defer leave_section(cs);
            if (entry_len != 0) {
                irq_state.tail = next_tail;
                irq_state.used += entry_len;
                hold.lines += 1;
            }
            if (lost) record_drop_with(Section.Trace, sequence);
            if (release_claim) state.release();
            set_service_pend(true);
        }

        fn service_log(sequence: Sequence, masked: bool, comptime format: []const u8, args: anytype) void {
            if (hold_size < entry_size + 2) {
                producer_publish(sequence, 0, 0, true, false);
                return;
            }
            const tail = producer_claim(sequence) orelse return;
            var scratch: [64]u8 = undefined;
            var out: RingWriter = .{
                .interface = .{ .buffer = &scratch, .vtable = &RingWriter.vtable },
                .scratch = &scratch,
                .start = tail + entry_size,
                .masked = masked,
            };
            out.write_line(format, args) catch {
                producer_publish(sequence, tail, 0, true, true);
                return;
            };
            const len = out.len;
            const entry_len = entry_size + len;
            if (out.truncated) ring_write(tail + entry_len - 2, "\r\n");
            var header: [entry_size]u8 = undefined;
            std.mem.writeInt(usize, header[0..length_size], len, .little);
            if (loss_trace != null) header[length_size] = sequence;
            ring_write(tail, &header);

            producer_publish(sequence, tail, entry_len, out.truncated, true);
            if (!masked) if (bench) |trace| if (@hasDecl(trace.Timing, "publish")) trace.Timing.publish();
        }

        noinline fn service_owed() linksection(".ram_text") bool {
            const cs = service_section(.waiter);
            defer leave_section(cs);
            return hold.lines != 0 or state.dropped_lines != 0 or irq_state.unit_in_flight;
        }

        fn service_flush(deadline: Deadline) error{ Busy, Timeout }!void {
            while (service_owed()) {
                if (caller_masked()) {
                    pend();
                    return error.Busy;
                }
                if (deadline.is_reached_by(service_now())) return error.Timeout;
                pend();
            }
        }

        noinline fn request_raw(deadline: Deadline) linksection(".ram_text") ?u32 {
            const cs = service_section(.raw_request);
            defer leave_section(cs);
            if (requests.raw != null) return null;
            requests.raw = deadline;
            requests.raw_mark +%= 1;
            set_service_pend(true);
            return requests.raw_mark;
        }

        const RawStatus = enum { waiting, granted, immediate };

        noinline fn raw_status(mark: u32) linksection(".ram_text") RawStatus {
            const cs = service_section(.raw_status);
            defer leave_section(cs);
            if (!irq_state.raw_granted or irq_state.raw_applied != mark) return .waiting;
            return if (irq_state.raw_immediate) .immediate else .granted;
        }

        noinline fn release_raw(comptime site: CriticalSectionSite) linksection(".ram_text") void {
            const cs = service_section(site);
            defer leave_section(cs);
            if (irq_state.raw_granted) requests.release_mark +%= 1;
            irq_state.raw_granted = false;
            requests.raw = null;
            requests.raw_mark +%= 1;
            set_service_pend(true);
        }

        fn service_lock_tx(deadline: Deadline) error{Busy}!void {
            if (caller_masked()) return error.Busy;
            const already_due = deadline_reached_service(deadline);
            const mark = request_raw(deadline) orelse waiting: {
                while (!deadline_reached_service(deadline)) {
                    pend();
                    if (deadline_reached_service(deadline)) return error.Busy;
                    if (request_raw(deadline)) |mark| break :waiting mark;
                }
                return error.Busy;
            };
            while (true) {
                const due = deadline_reached_service(deadline);
                const status = raw_status(mark);
                if (status == .immediate and already_due) return;
                if (due) {
                    release_raw(.raw_cancel);
                    return error.Busy;
                }
                if (status != .waiting) return;
                pend();
            }
        }

        fn deadline_reached_service(deadline: Deadline) bool {
            return deadline.can_be_reached() and deadline.is_reached_by(service_now());
        }

        fn prepare_service_panic() void {
            panic_mode = true;
            set_service_pend(false);
            set_int_ena(0);
            state.takeover(&writer.interface.end);
            writer.abandon_transfer();
            const attached_logger = !irq_state.raw_granted and !irq_state.detached;
            const requests_applied = requests.hold.mark == irq_state.hold_applied and requests.raw_mark == irq_state.raw_applied;
            const replay_allowed = !body_active and requests_applied and attached_logger and (hold.phase == .idle or hold.phase == .draining);
            requests.raw = null;
            irq_state.raw_granted = false;
            if (body_active) {
                // The cursor and the packet may be between updates. None
                // of the in-flight report has been confirmed by takeover.
                state.dropped_lines +|= hold.lines;
                hold.lines = 0;
                irq_state.used = 0;
                irq_state.unit = null;
                fold_reset_latch();
                return;
            }
            // A committed final report packet can still drain. Replay confirms
            // it on a reset-checked drain; otherwise it retires unconfirmed below.
            if (irq_state.unit) |unit| {
                if (unit.report_count != 0 and !unit.final) service_retire(false);
            }
            if (replay_allowed) panic_drain(false, panic_replay_limit);
            service_retire(false);
            while (hold.lines != 0) ring_remove_line(true);
            // Reset can destroy an in-flight packet. Reconcile that unit
            // before acknowledging reset, then let the fatal writer try anew.
            fold_reset_latch();
        }

        // Only the fatal owner runs here. Each packet gets its own drain
        // timeout, with an absolute cap for the entire attempt.
        fn panic_drain(comptime report: bool, limit: microzig.drivers.time.Duration) void {
            if (irq_state.unit == null and (if (report) state.dropped_lines == 0 else hold.lines == 0))
                return;
            var since = tx_clock.get_time_since_boot_for_panic();
            const deadline = time.deadline_from(since, limit);
            while (true) {
                const full = fifo_full();
                const now = tx_clock.get_time_since_boot_for_panic();
                // Reset can make DATA_FREE rise without host delivery.
                if (int_raw() & reset != 0) return;
                if (!full) {
                    if (irq_state.unit) |unit| if (unit.final) service_retire(true);
                    if (irq_state.unit == null and (if (report) state.dropped_lines == 0 else hold.lines == 0))
                        return;
                }
                if (deadline.is_reached_by(now)) return;
                const stalled = full and elapsed(since, packet_timeout, now);
                if (stalled) {
                    if (deadline.is_reached_by(tx_clock.get_time_since_boot_for_panic())) return;
                    // The host can drain EP1 during the clock reads. A drain
                    // goes back through the delivery path, not recovery.
                    const still_full = fifo_full();
                    if (int_raw() & reset != 0) return;
                    if (!still_full) continue;
                    release_stuck_tx();
                    state.host_stalled = true;
                    boot_tx_checked = true;
                    return;
                }
                if (!full) {
                    service_send_packet(.fatal, now, if (report) state.dropped_lines else 0, deadline) catch return;
                    if (int_raw() & reset != 0) return;
                    since = irq_state.unit.?.commit_time;
                }
            }
        }

        fn service_panic_report() void {
            panic_drain(true, panic_report_limit);
            service_retire(false);
        }

        fn service_panic_log(sequence: Sequence, comptime format: []const u8, args: anytype) void {
            if (state.claim() == null) {
                if (loss_trace) |trace| trace.drop(sequence);
                return;
            }
            defer state.release();
            fold_reset_latch();
            if (state.host_stalled and fifo_full()) {
                record_drop(sequence);
                return;
            }
            state.host_stalled = false;
            writer.panic_start_us = @truncate(tx_clock.get_time_since_boot_for_panic().to_us());
            var guard: TransferGuard = .{ .count = 0, .panic_mode = true, .service_panic = true };
            writer.guard = &guard;
            defer writer.guard = null;
            send_line(format, args) catch {
                writer.abandon_transfer();
                state.host_stalled = true;
                record_drop(sequence);
                return;
            };
            if (!irq_state.detached) service_panic_report();
        }

        // One foreground poll, with the phase re-read after every reset fold.
        fn hold_wait(probe_waited: bool, masked: bool, deadline: Deadline) ?HoldWait {
            if (hold.phase == .inactive) return null;
            const polled = int_raw() & token != 0;
            if (polled and pending()) clear_interrupts(token);
            const needs_sample = pending() or (hold.phase == .probe and hold.phase.probe != null);
            const full = needs_sample and fifo_full();
            if (fold_reset()) return null;
            const now = tx_clock.get_time_since_boot();
            switch (hold.phase) {
                .probe => |since| {
                    if (polled and !masked) {
                        if (!probe_commit(.{ .probe_pending = now }, .fresh, deadline)) return null;
                        hold.polled_at = null;
                        hold.blind = 0;
                        return .probe;
                    }
                    if (since) |start| {
                        if (!full) {
                            hold.phase = .{ .probe = null };
                        } else if (retry_due(start, now)) {
                            retry_probe(now, deadline);
                        }
                    }
                    if (!probe_waited and !masked) return .probe;
                },
                .probe_pending, .tx_pending => |last| {
                    var ready = !full;
                    if (!ready) {
                        if (polled) observed_token(now);
                        if (retry_due(last, now) and retry_pending(now, deadline)) {
                            ready = !fifo_full();
                            if (fold_reset()) return null;
                        }
                    }
                    if (ready) {
                        const observed_at = tx_clock.get_time_since_boot();
                        if (fold_reset()) return null;
                        settle(observed_at);
                        if (!masked) return .{ .settle = hold.phase.settling };
                    } else if (hold.phase == .probe_pending and !probe_waited and !masked) {
                        return .probe;
                    }
                },
                .settling => |until| if (!masked and !until.is_reached_by(now)) return .{ .settle = until },
                .idle, .inactive => {},
                .draining => unreachable,
            }
            return null;
        }

        noinline fn wait_for_hold_step(wait: HoldWait, limit: ?Deadline) void {
            const probe_end = time.deadline_from(tx_clock.get_time_since_boot(), packet_timeout);
            while (true) {
                const waiting = blk: {
                    const cs = log_interrupt.enter_critical_section();
                    defer cs.leave();
                    if (fold_reset()) break :blk false;
                    break :blk switch (wait) {
                        .probe => switch (hold.phase) {
                            .probe => int_raw() & token == 0,
                            .probe_pending => fifo_full(),
                            else => false,
                        },
                        .settle => |until| hold.phase == .settling and !until.is_reached_by(tx_clock.get_time_since_boot()),
                    };
                };
                if (!waiting) return;
                const now = tx_clock.get_time_since_boot();
                if (limit) |deadline| if (deadline.is_reached_by(now)) return;
                if (wait == .probe and probe_end.is_reached_by(now)) return;
            }
        }

        fn send_loss_report(unreported: usize) std.Io.Writer.Error!void {
            try writer.interface.print(loss_format, .{unreported});
            try writer.interface.flush();
        }

        // Poll out queued packets under the call-driven claim.
        noinline fn replay(limit: ?Deadline, allow_report: bool, finish_only: bool, count: u32) error{ Timeout, Reset }!void {
            var last_sent: ?Absolute = null;
            while (true) {
                const cs = log_interrupt.enter_critical_section();
                defer cs.leave();
                const work = hold.inflight != null or
                    (!finish_only and (hold.lines != 0 or (allow_report and state.dropped_lines != 0)));
                if (!work) return;
                const full = fifo_full();
                const now = tx_clock.get_time_since_boot();
                _ = fold_reset();
                if (count != hold.applied_reset_count) {
                    reconcile_unit();
                    return error.Reset;
                }
                if (!full) {
                    confirm_drained_unit();
                    if (hold.inflight == null and
                        (finish_only or (hold.lines == 0 and (!allow_report or state.dropped_lines == 0)))) return;
                }
                if (limit) |deadline| if (deadline.is_reached_by(now)) return error.Timeout;
                if (full) {
                    const start = last_sent orelse now;
                    last_sent = start;
                    if ((limit == null or finish_only) and elapsed(start, packet_timeout, now)) return error.Timeout;
                } else {
                    try send_next(now, allow_report and !finish_only, limit orelse .no_deadline);
                    last_sent = if (hold.inflight) |unit| unit.commit_time else null;
                }
            }
        }

        const TimeoutSource = enum { replay, guarded_writer };

        noinline fn recover_timeout(count: u32, comptime source: TimeoutSource, deadline: Deadline) void {
            const cs = log_interrupt.enter_critical_section();
            defer cs.leave();
            const full = source == .replay and fifo_full();
            const can_recover = full and !deadline_reached(deadline);
            _ = fold_reset();
            if (count != hold.applied_reset_count or hold.phase == .probe) {
                reconcile_unit();
                return;
            }
            if (can_recover) {
                clear_interrupts(token);
                release_stuck_tx();
            }
            retire_unit(false);
            rehold(tx_clock.get_time_since_boot());
        }

        noinline fn raw_granted() linksection(".ram_text") bool {
            const cs = service_section(.raw_check);
            defer leave_section(cs);
            return irq_state.raw_granted;
        }

        fn require_service_grant() void {
            if (!panic_mode and !raw_granted()) @panic("USB Serial/JTAG raw TX requires lock_tx");
        }

        inline fn may_poll_tx() bool {
            if (panic_mode) return false;
            if (!hold_enabled) return true;
            if (service_active) return @as(*volatile bool, &irq_state.raw_granted).* and
                !@as(*volatile bool, &requests.hold.detached).*;
            return raw_claim;
        }

        fn raw_full() linksection(call_text) bool {
            if (!fifo_full()) return false;
            if (!may_poll_tx()) return true;
            const granted = hold_enabled and service_active;
            var stamp = false;
            while (true) {
                const now = raw_poll_now();
                const result = if (granted) recover_poll(now, stamp, true) else call_raw_poll(now, stamp);
                // Preemption can make the decision sample older than WR_DONE.
                // Only a release needs a second pass to start the retry timer.
                if (result != .released) return stamp or result == .full;
                stamp = true;
            }
        }

        const PollResult = enum { room, full, released };

        noinline fn call_raw_poll(now: ?Absolute, stamp: bool) linksection(call_text) PollResult {
            const cs = call_section(.zero_raw_recover);
            defer leave_section(cs);
            return recover_poll(now, stamp, false);
        }

        inline fn recover_poll(now: ?Absolute, stamp: bool, comptime in_service: bool) PollResult {
            // Reset can drain EP1 without ending the grant. A newer writer's
            // timestamp must also win over a sample taken before preemption.
            if (!fifo_full()) return .room;
            if (!may_poll_tx() or (hold_enabled and service_active != in_service)) return .full;
            if (if (host_test) !test_host.pads_enabled else USB_SERIAL_JTAG.CONF0.read().USB_PAD_ENABLE == 0)
                return .full;

            if (stamp) {
                if (!boot_tx_checked or raw_retry_since != null) return .full;
                raw_retry_since = now;
                if (in_service) return .full;
                // Unlock can stamp a probe. Pending phases require a stamp,
                // so on a missed sample they read the clock under the held mask.
                if (hold_enabled and now == null and hold.phase == .probe) {
                    hold.phase.probe = null;
                    hold.polled_at = null;
                } else {
                    note_raw_commit(now);
                }
                return .full;
            }
            if (raw_retry_since) |since| {
                const sample = now orelse return .full;
                if (sample.to_us() -| since.to_us() < probe_retry_interval.to_us()) return .full;
            } else if (boot_tx_checked) {
                raw_retry_since = now;
                return .full;
            }
            boot_tx_checked = true;
            if (!in_service) prepare_raw_commit();
            release_stuck_tx();
            return .released;
        }

        fn raw_flush() void {
            boot_tx_checked = true;
            if (hold_enabled and service_active) {
                require_service_grant();
                return fifo_flush();
            }
            call_raw_flush();
        }

        noinline fn call_raw_flush() linksection(call_text) void {
            const cs = call_section(.zero_raw_flush);
            defer leave_section(cs);
            check_raw();
            prepare_raw_commit();
            fifo_flush();
            note_raw_commit(null);
        }

        fn raw_write(byte: u8) void {
            boot_tx_checked = true;
            if (!hold_enabled) return fifo_write(byte);
            if (service_active) {
                require_service_grant();
                return fifo_write(byte);
            }
            const cs = log_interrupt.enter_critical_section();
            defer cs.leave();
            check_raw();
            // The final byte commits the buffer. The raw API does not own a
            // byte cursor, so detect that boundary from the FIFO becoming full.
            prepare_raw_commit();
            fifo_write(byte);
            if (!panic_mode and (hold.phase == .probe or pending()) and fifo_full())
                note_raw_commit(null);
        }

        // Called after a raw commit while the write and its state change are
        // still protected. Preserve the hold's blind-retry budget.
        fn note_raw_commit(sample: ?Absolute) void {
            if (!hold_enabled or service_active or panic_mode) return;
            switch (hold.phase) {
                .probe => hold.phase.probe = sample orelse tx_clock.get_time_since_boot(),
                .probe_pending => hold.phase.probe_pending = sample orelse tx_clock.get_time_since_boot(),
                .tx_pending => hold.phase.tx_pending = sample orelse tx_clock.get_time_since_boot(),
                .draining => unreachable,
                .settling, .inactive, .idle => return,
            }
            hold.polled_at = null;
        }

        fn prepare_raw_commit() void {
            if (!hold_enabled or service_active or panic_mode) return;
            clear_interrupts(token);
        }

        // Caller holds the critical section.
        fn check_raw() void {
            if (!hold_enabled or panic_mode) return;
            if (!raw_claim)
                @panic("USB Serial/JTAG raw TX requires lock_tx");
        }

        noinline fn try_claim() linksection(call_text) bool {
            const cs = call_section(.zero_claim);
            defer leave_section(cs);
            _ = fold_reset();
            if (state.busy) return false;
            state.busy = true;
            reconcile_unit();
            return true;
        }

        fn claim_until(deadline: Deadline) error{Busy}!void {
            while (!try_claim()) {
                if (deadline.is_reached_by(tx_clock.get_time_since_boot())) return error.Busy;
            }
        }

        fn write_blocking(data: []const u8, deadline: Deadline) error{ Timeout, Busy }!usize {
            if (comptime primary_owned) require_primary();
            if (hold_enabled and service_active and caller_masked()) return error.Busy;
            if (data.len == 0) return 0;
            try @This().lock_tx(deadline);
            defer unlock_tx_after(deadline);
            const tx_deadline: TxDeadline = if (hold_enabled and service_active) .{ .service_absolute = deadline } else .{ .caller_absolute = deadline };
            try write_data(data, tx_deadline);
            if (data.len % 64 == 0) try send_zlp(tx_deadline);
            return data.len;
        }

        noinline fn lock_tx(deadline: Deadline) error{Busy}!void {
            if (!hold_enabled) return;
            if (!begin_call_driven()) return service_lock_tx(deadline);
            return lock_tx_held(deadline);
        }

        noinline fn lock_tx_held(deadline: Deadline) error{Busy}!void {
            defer end_call_driven();
            try claim_until(deadline);
            const count = blk: {
                const cs = log_interrupt.enter_critical_section();
                defer cs.leave();
                break :blk hold.applied_reset_count;
            };
            replay(deadline, false, true, count) catch |err| switch (err) {
                error.Timeout => recover_timeout(count, .replay, deadline),
                error.Reset => {},
            };
            const cs = log_interrupt.enter_critical_section();
            defer cs.leave();
            raw_claim = true;
        }

        fn unlock_tx() void {
            unlock_tx_after(.no_deadline);
        }

        noinline fn unlock_tx_after(_: Deadline) void {
            if (!hold_enabled) return;
            if (service_active) {
                require_service_grant();
                return release_raw(.raw_release);
            }
            unlock_tx_held();
        }

        noinline fn unlock_tx_held() void {
            {
                const cs = log_interrupt.enter_critical_section();
                defer cs.leave();
                check_raw();
                raw_claim = false;
                _ = fold_reset();
                if (hold.phase == .probe and hold.phase.probe == null and fifo_full())
                    hold.phase.probe = tx_clock.get_time_since_boot();
            }
            release();
        }

        pub noinline fn flush(deadline: Deadline) error{ Busy, Timeout }!void {
            if (comptime primary_owned) require_primary();
            if (panic_mode) return;
            if (!hold_enabled) {
                try claim_until(deadline);
                release();
                return;
            }
            if (!begin_call_driven()) return service_flush(deadline);
            return flush_held(deadline);
        }

        noinline fn flush_held(deadline: Deadline) error{ Busy, Timeout }!void {
            defer end_call_driven();
            try claim_until(deadline);
            defer release();
            while (true) {
                const pass = blk: {
                    const cs = log_interrupt.enter_critical_section();
                    defer cs.leave();
                    _ = fold_reset();
                    reconcile_unit();
                    if (!owed()) return;
                    if (deadline.is_reached_by(tx_clock.get_time_since_boot())) return error.Timeout;
                    const wait = hold_wait(true, false, deadline);
                    if (hold.phase == .settling and wait == null)
                        hold.phase = .inactive;
                    break :blk .{
                        .wait = wait,
                        .ready = hold.phase == .inactive,
                        .count = hold.applied_reset_count,
                    };
                };
                if (pass.wait) |step| {
                    wait_for_hold_step(step, deadline);
                } else if (pass.ready) {
                    replay(deadline, true, false, pass.count) catch |err| switch (err) {
                        error.Reset => continue,
                        error.Timeout => {
                            recover_timeout(pass.count, .replay, deadline);
                            return error.Timeout;
                        },
                    };
                }
            }
        }

        const LogClaim = union(enum) {
            dropped,
            wait: HoldWait,
            claimed: struct { unreported: usize, queue: bool, count: u32 },
        };

        noinline fn claim_log(sequence: Sequence, probe_waited: bool, masked_by_caller: bool) linksection(call_text) LogClaim {
            const cs = call_section(.zero_log_claim);
            defer leave_section(cs);
            _ = fold_reset();
            if (state.busy) {
                record_drop(sequence);
                return .dropped;
            }
            reconcile_unit();
            const from_hold = hold_enabled and !panic_mode and hold.phase != .inactive;
            if (from_hold) {
                if (hold_wait(probe_waited, masked_by_caller, .no_deadline)) |wait|
                    return .{ .wait = wait };
            }
            const unreported = state.claim().?;
            const queue = from_hold and (masked_by_caller or hold.phase != .settling);
            if (from_hold and !queue) hold.phase = .inactive;
            if (!queue and !panic_mode and unreported != 0)
                if (loss_trace) |trace| trace.begin_report();
            return .{ .claimed = .{ .unreported = unreported, .queue = queue, .count = bus_reset.count } };
        }

        noinline fn drop_if_stalled(guard: *const TransferGuard, sequence: Sequence) linksection(call_text) bool {
            const cs = call_section(.zero_stalled);
            defer leave_section(cs);
            if (!state.host_stalled or !fifo_full()) return false;
            if (guard.current()) {
                if (!panic_mode) clear_interrupts(token);
                release_stuck_tx();
            }
            if (zero_hold) mark_dropped(guard, sequence) else drop_line(guard, sequence);
            return true;
        }

        noinline fn confirm_guarded_report(guard: *TransferGuard, unreported: usize) linksection(call_text) void {
            const cs = call_section(.zero_confirm_report);
            defer leave_section(cs);
            if (guard.current()) confirm_report(unreported);
            guard.touched = false;
        }

        noinline fn finish_log(guard: *const TransferGuard, sequence: Sequence) linksection(call_text) void {
            const cs = call_section(.zero_log_finish);
            defer leave_section(cs);
            if (!guard.current()) record_drop(sequence);
        }

        pub fn log(
            comptime level: std.log.Level,
            comptime scope: @TypeOf(.EnumLiteral),
            comptime format: []const u8,
            args: anytype,
        ) void {
            if (comptime primary_owned) require_primary();
            const level_prefix = comptime "[{}.{:0>6}] " ++ level.asText();
            const prefix = comptime level_prefix ++ switch (scope) {
                .default => ": ",
                else => " (" ++ @tagName(scope) ++ "): ",
            };

            const sequence = if (loss_trace) |trace| trace.sequence(scope, args) else {};
            const masked_by_caller = caller_masked();
            if (hold_enabled and !begin_call_driven()) {
                if (panic_mode) return service_panic_log(sequence, prefix ++ format, args);
                return service_log(sequence, masked_by_caller, prefix ++ format, args);
            }
            defer end_call_driven();
            var probe_waited = false;
            const claimed = while (true) {
                switch (claim_log(sequence, probe_waited, masked_by_caller)) {
                    .dropped => return,
                    .claimed => |claim| break claim,
                    .wait => |wait| {
                        if (!hold_enabled) unreachable;
                        wait_for_hold_step(wait, null);
                        if (wait == .probe) probe_waited = true;
                    },
                }
            };
            defer release();
            if (hold_enabled) compact();
            if (hold_enabled and claimed.queue) {
                save_line(sequence, prefix ++ format, args) catch count_dropped(sequence);
                return;
            }

            if (!hold_enabled or panic_mode)
                release_stuck_tx_at_boot(.{ .absolute = .no_deadline }) catch unreachable;
            writer.timeout = packet_timeout;
            writer.panic_start_us = if (panic_mode) @truncate(tx_clock.get_time_since_boot_for_panic().to_us()) else null;
            writer.deadline = if (masked_by_caller and !panic_mode)
                time.deadline_from(tx_clock.get_time_since_boot(), writer.timeout)
            else
                null;
            var guard: TransferGuard = .{ .count = claimed.count, .panic_mode = panic_mode };
            writer.guard = &guard;
            defer writer.guard = null;

            if (drop_if_stalled(&guard, sequence)) {
                if (zero_hold) writer.abandon_transfer();
                return;
            }
            const can_rehold = hold_enabled and !panic_mode;
            if (claimed.unreported != 0 and !(hold_enabled and panic_mode)) {
                send_loss_report(claimed.unreported) catch {
                    if (can_rehold) {
                        recover_timeout(claimed.count, .guarded_writer, .no_deadline);
                        save_line(sequence, prefix ++ format, args) catch count_dropped(sequence);
                    } else {
                        drop_line(&guard, sequence);
                    }
                    return;
                };
                confirm_guarded_report(&guard, claimed.unreported);
            }
            state.host_stalled = false;

            if (can_rehold) {
                replay(writer.deadline, false, false, claimed.count) catch |err| {
                    if (err == error.Timeout) recover_timeout(claimed.count, .replay, .no_deadline);
                    compact();
                    save_line(sequence, prefix ++ format, args) catch count_dropped(sequence);
                    return;
                };
                compact();
                stage_or_send_line(sequence, prefix ++ format, args) catch {
                    if (writer.err != null) recover_timeout(claimed.count, .guarded_writer, .no_deadline);
                    count_dropped(sequence);
                    return;
                };
                replay(writer.deadline, false, false, claimed.count) catch |err| {
                    if (err == error.Timeout) recover_timeout(claimed.count, .replay, .no_deadline);
                };
                if (guard.touched) {
                    finish_log(&guard, sequence);
                }
                return;
            }
            send_line(prefix ++ format, args) catch {
                drop_line(&guard, sequence);
                return;
            };
            finish_log(&guard, sequence);
        }

        /// Send a buffered diagnostic after the operation under test. Report
        /// delivery backpressure to the caller, using its whole-write deadline.
        pub fn write_diagnostic(line: []const u8, timeout: microzig.drivers.time.Duration) error{ Busy, Timeout }!void {
            if (comptime primary_owned) require_primary();
            if (!panic_mode) {
                const deadline = Deadline.init_relative(tx_clock.get_time_since_boot(), timeout);
                // A held logger excludes the raw write through lock_tx, which
                // replays held lines first. Without holding, claim the writer here.
                if (hold_enabled) {
                    _ = try @This().write_blocking(line, deadline);
                    return;
                }
                if (!try_claim()) return error.Busy;
                defer release();
                _ = try @This().write_blocking(line, deadline);
                return;
            }
            {
                const cs = log_interrupt.enter_critical_section();
                defer cs.leave();
                if (state.busy) return error.Busy;
                _ = state.claim();
            }
            defer {
                const cs = log_interrupt.enter_critical_section();
                defer cs.leave();
                state.release();
            }
            var wait: DiagnosticWait = .{
                .start_us = @truncate(tx_clock.get_time_since_boot_for_panic().to_us()),
                .timeout = timeout,
            };
            const deadline: TxDeadline = .{ .panic_start_us = wait.start_us };
            try release_stuck_tx_at_boot(deadline);
            try log_state.wait_for_tx(&wait);
            var rest = line;
            while (true) {
                const packet = rest[0..@min(64, rest.len)];
                try commit_packet(packet, deadline);
                try log_state.wait_for_tx(&wait);
                rest = rest[packet.len..];
                // A short packet, empty after a full one, ends the transfer.
                if (packet.len < 64) break;
            }
        }
    };
}

test "buffered diagnostic waits past the normal logger packet timeout" {
    if (!host_test) return error.SkipZigTest;
    reset_test_logger();
    test_host.latency_us = 3_000;
    const line = "COEX BLE park step=finished\r\n";
    try logger.write_diagnostic(line, .from_ms(10));
    try std.testing.expectEqualStrings(line, test_host.output());
    try std.testing.expect(!logger.state.busy);
}

test "panic diagnostic waits past the normal logger packet timeout" {
    if (!host_test) return error.SkipZigTest;
    reset_test_logger();
    defer reset_test_logger();
    logger.prepare_panic();
    test_host.latency_us = 3_000;
    const line = "COEX BLE park step=finished\r\n";
    try logger.write_diagnostic(line, .from_ms(30));
    try std.testing.expectEqualStrings(line, test_host.output());
    try std.testing.expect(!logger.state.busy);
}

test "checked panic diagnostic can continue after host backpressure" {
    if (!host_test) return error.SkipZigTest;
    reset_test_logger();
    defer reset_test_logger();
    logger.prepare_panic();
    test_host.set_reading(false);
    try std.testing.expectError(error.Timeout, logger.write_diagnostic("first\r\n", .from_ms(30)));
    try std.testing.expect(!logger.state.busy);
    test_host.set_reading(true);
    try logger.write_diagnostic("later\r\n", .from_ms(30));
    try std.testing.expect(std.mem.indexOf(u8, test_host.output(), "later\r\n") != null);
}

test "logger strings crossing the line buffer keep their fields" {
    if (!host_test) return error.SkipZigTest;
    inline for (.{ 31, 32, 63, 64, 65, 100, 200 }) |len| {
        test_host.reset();
        test_host.latency_us = 1100;
        bus_reset.count = 0;
        bus_reset.attach_mark = 0;
        logger.hold = .{};
        logger.state = .{};
        logger.writer.abandon_transfer();
        const field: [len]u8 = @splat('h');
        logger.log(.info, .default, "FIELD {s} END", .{&field});
        try std.testing.expect(std.mem.indexOf(u8, test_host.output(), comptime std.fmt.comptimePrint("FIELD {s} END\r\n", .{field})) != null);
        try std.testing.expectEqual(@as(usize, 0), logger.state.dropped_lines);
    }
}

// Host tests exercise both logger configurations against the same FIFO.
var test_held_tx = false;

fn reset_test_logger() void {
    test_held_tx = false;
    if (record_sleep_usb) microzig.usb_sleep_trace.active = false;
    test_host.reset();
    raw_retry_since = null;
    bus_reset.count = 0;
    bus_reset.attach_mark = 0;
    logger.hold = .{};
    logger.state = .{};
    logger.panic_mode = false;
    logger.service_active = false;
    logger.call_driven_users = 0;
    logger.raw_claim = false;
    logger.irq_state = .{};
    logger.requests = .{};
    logger.body_hold_mark = 0;
    logger.body_release_mark = 0;
    logger.body_had_grant = false;
    logger.body_active = false;
    logger.writer.abandon_transfer();
}

const HeldTestLogger = Logger(256, null);
const test_reattach_interval_us = 100_000;

fn reset_held_test_logger() void {
    test_held_tx = true;
    if (record_sleep_usb) microzig.usb_sleep_trace.active = false;
    test_host.reset();
    raw_retry_since = null;
    bus_reset.count = 0;
    bus_reset.attach_mark = 0;
    HeldTestLogger.service_active = false;
    HeldTestLogger.call_driven_users = 0;
    HeldTestLogger.raw_claim = false;
    HeldTestLogger.state = .{};
    HeldTestLogger.hold = .{};
    HeldTestLogger.irq_state = .{};
    HeldTestLogger.requests = .{};
    HeldTestLogger.body_hold_mark = 0;
    HeldTestLogger.body_release_mark = 0;
    HeldTestLogger.body_had_grant = false;
    HeldTestLogger.body_active = false;
    HeldTestLogger.panic_mode = false;
    HeldTestLogger.writer.abandon_transfer();
    boot_tx_checked = false;
}

fn expect_log_order(lines: []const []const u8) !void {
    var output = test_host.output();
    for (lines) |line| {
        const index = std.mem.indexOf(u8, output, line) orelse return error.MissingLogLine;
        output = output[index + line.len ..];
    }
}

test "logger queues after reattach until a token even with a free FIFO" {
    if (!host_test) return error.SkipZigTest;
    reset_held_test_logger();
    test_host.set_reading(false);
    HeldTestLogger.start_hold();
    HeldTestLogger.log(.info, .default, "BEFORE PROBE", .{});
    test_host.advance(3_000_000);
    HeldTestLogger.log(.info, .default, "PORT CLOSED", .{});
    try std.testing.expectEqual(0, test_host.packet_count);
    try std.testing.expectEqual(0, test_host.output().len);
    test_host.set_reading(true);
    HeldTestLogger.log(.info, .default, "PORT OPEN", .{});
    try expect_log_order(&.{ "BEFORE PROBE\r\n", "PORT CLOSED\r\n", "PORT OPEN\r\n" });
}

test "logger re-commits a stuck probe at 500 ms intervals and settles after drain" {
    if (!host_test) return error.SkipZigTest;
    reset_held_test_logger();
    test_host.stall_commit = true;
    HeldTestLogger.log(.info, .default, "FIRST PROBE", .{});
    test_host.set_reading(false);
    const first = test_host.last_commit_us;
    const interval = probe_retry_interval.to_us();
    test_host.advance(first + interval - 3_000 - test_host.clock_us());
    HeldTestLogger.log(.info, .default, "EARLY", .{});
    try std.testing.expectEqual(0, test_host.recommits);

    test_host.advance(3_000);
    HeldTestLogger.log(.info, .default, "STILL STUCK", .{});
    try std.testing.expectEqual(1, test_host.recommits);
    try std.testing.expect(test_host.last_commit_us - first >= interval);
    const retry = test_host.last_commit_us;
    test_host.stall_commit = false;
    test_host.set_reading(true);
    test_host.advance(retry + interval - test_host.clock_us() - 3_000);
    HeldTestLogger.log(.info, .default, "POLLING", .{});
    test_host.advance(3_000);
    const reopened = test_host.clock_us();
    HeldTestLogger.log(.info, .default, "RECOVERED", .{});
    try std.testing.expectEqual(2, test_host.recommits);
    try std.testing.expect(test_host.last_commit_us - reopened >= open_settle.to_us());
    try expect_log_order(&.{ "FIRST PROBE\r\n", "EARLY\r\n", "STILL STUCK\r\n", "POLLING\r\n", "RECOVERED\r\n" });
    try std.testing.expectEqual(0, HeldTestLogger.state.dropped_lines);
}

test "logger bounds each token wait while the port is closed and replays after open" {
    if (!host_test) return error.SkipZigTest;
    reset_held_test_logger();
    test_host.set_reading(false);
    const field: [72]u8 = @splat('x');
    for ([_][]const u8{ "FIRST", "SECOND" }) |name| {
        const start = test_host.clock_us();
        HeldTestLogger.log(.info, .default, "{s} {s}", .{ name, &field });
        try std.testing.expect(test_host.clock_us() - start <= 2_060);
        try std.testing.expectEqual(0, test_host.fifo_accesses - test_host.status_reads);
        test_host.advance(3_000_000);
    }
    try std.testing.expectEqual(0, test_host.output().len);

    test_host.set_reading(true);
    HeldTestLogger.log(.info, .default, "REPLAY", .{});
    try expect_log_order(&.{ "FIRST " ++ field ++ "\r\n", "SECOND " ++ field ++ "\r\n", "REPLAY\r\n" });
    try std.testing.expectEqual(0, HeldTestLogger.state.dropped_lines);
}

test "a single unmasked boot log reaches an already reading host before returning" {
    if (!host_test) return error.SkipZigTest;
    reset_held_test_logger();
    test_host.latency_us = 1100;
    HeldTestLogger.log(.info, .default, "ONLY LINE", .{});
    try expect_log_order(&.{"ONLY LINE\r\n"});
    try std.testing.expectEqual(2, test_host.packet_count);
    try std.testing.expect(test_host.last_commit_us >= 1100 + open_settle.to_us());
    try std.testing.expect(test_host.clock_us() < 103_000);
}

test "logger flushes an early boot burst on its first unmasked call" {
    if (!host_test) return error.SkipZigTest;
    reset_held_test_logger();
    test_host.masked = true;
    HeldTestLogger.log(.info, .default, "FIRST", .{});
    HeldTestLogger.log(.info, .default, "SECOND", .{});
    try std.testing.expectEqual(0, test_host.fifo_accesses - test_host.status_reads);

    test_host.masked = false;
    try std.testing.expect(test_host.clock_us() < test_reattach_interval_us);
    HeldTestLogger.log(.info, .default, "LAST", .{});
    try expect_log_order(&.{ "FIRST\r\n", "SECOND\r\n", "LAST\r\n" });
    try std.testing.expectEqual(4, test_host.packet_count);
    try std.testing.expectEqual(0, HeldTestLogger.state.dropped_lines);
    try std.testing.expect(test_host.clock_us() < 102_000);
}

test "logger sends a finite FIELD HEX DONE burst with one settle delay" {
    if (!host_test) return error.SkipZigTest;
    reset_held_test_logger();
    test_host.advance(test_reattach_interval_us);
    const field: [200]u8 = @splat('h');
    HeldTestLogger.log(.info, .default, "FIELD {s}", .{&field});
    HeldTestLogger.log(.info, .default, "HEX 00010203", .{});
    HeldTestLogger.log(.info, .default, "DONE", .{});
    try expect_log_order(&.{ "FIELD " ++ field ++ "\r\n", "HEX 00010203\r\n", "DONE\r\n" });
    try std.testing.expectEqual(0, HeldTestLogger.state.dropped_lines);
    try std.testing.expect(test_host.clock_us() < test_reattach_interval_us + 102_000);
}

test "logger probes a stuck boot FIFO even when the port is already open" {
    if (!host_test) return error.SkipZigTest;
    reset_held_test_logger();
    test_host.advance(test_reattach_interval_us);
    test_host.stuck_at_boot = true;
    HeldTestLogger.log(.info, .default, "OPEN AT BOOT", .{});
    try std.testing.expectEqual(2, test_host.packet_count);
    try expect_log_order(&.{"OPEN AT BOOT\r\n"});
}

test "the first token after reattach starts a fresh probe" {
    if (!host_test) return error.SkipZigTest;
    reset_held_test_logger();
    HeldTestLogger.log(.info, .default, "BEFORE DETACH", .{});
    const packets = test_host.packet_count;
    test_host.set_reading(false);
    HeldTestLogger.start_hold();
    HeldTestLogger.log(.info, .default, "AFTER ATTACH", .{});
    try std.testing.expectEqual(packets, test_host.packet_count);
    test_host.set_reading(true);
    HeldTestLogger.log(.info, .default, "AFTER SETTLE", .{});
    try std.testing.expectEqual(packets + 3, test_host.packet_count);
    try expect_log_order(&.{ "BEFORE DETACH\r\n", "AFTER ATTACH\r\n", "AFTER SETTLE\r\n" });
}

test "Disconnect finish starts the hold after a slow bus reset" {
    if (!host_test) return error.SkipZigTest;
    reset_held_test_logger();
    HeldTestLogger.log(.info, .default, "BOOT", .{});
    const packets = test_host.packet_count;

    var attachment: Attachment = .{};
    const disconnected: Disconnect = .{
        .dropped = true,
        .conf0 = .{ .USB_PAD_ENABLE = 1 },
        .int_ena = sof,
        .host_attached = true,
        .options = .{ .attachment = &attachment },
    };
    test_host.set_reading(false);
    const reset_at = test_host.clock_us() + 150_000;
    test_host.bus_reset_at_us = reset_at;
    try std.testing.expectEqual(@as(?bool, true), disconnected.finish(true));
    try std.testing.expect(attachment.reset_seen);
    try std.testing.expect(test_host.clock_us() >= reset_at);
    try std.testing.expectEqual(sof, int_ena());

    HeldTestLogger.log(.info, .default, "AFTER RESET", .{});
    try std.testing.expectEqual(packets, test_host.packet_count);
    try std.testing.expectEqual(1, bus_reset.count);
    try std.testing.expectEqual(0, int_raw() & reset);
    test_host.set_reading(true);
    HeldTestLogger.log(.info, .default, "PORT OPEN", .{});
    try expect_log_order(&.{ "BOOT\r\n", "AFTER RESET\r\n", "PORT OPEN\r\n" });
}

test "logger waits for a previously stalled FIFO on reattach" {
    if (!host_test) return error.SkipZigTest;
    reset_held_test_logger();
    test_host.advance(test_reattach_interval_us);
    HeldTestLogger.log(.info, .default, "BOOT", .{});
    HeldTestLogger.log(.info, .default, "BOOT REPLAY", .{});

    test_host.set_reading(false);
    HeldTestLogger.log(.info, .default, "BEFORE DETACH", .{});
    try std.testing.expectEqual(1, HeldTestLogger.state.dropped_lines);
    try std.testing.expectEqual(.tx_pending, std.meta.activeTag(HeldTestLogger.hold.phase));
    HeldTestLogger.start_hold();
    test_host.advance(test_reattach_interval_us);

    HeldTestLogger.log(.info, .default, "HELD AFTER ATTACH", .{});
    const retry = test_host.clock_us();
    HeldTestLogger.log(.info, .default, "STILL PENDING", .{});
    try std.testing.expect(test_host.clock_us() - retry <= 2_060);
    try std.testing.expectEqual(1, HeldTestLogger.state.dropped_lines);
    test_host.set_reading(true);
    HeldTestLogger.log(.info, .default, "REOPENED", .{});
    try expect_log_order(&.{ "BEFORE DETACH\r\n", "lost at most 1 lines", "HELD AFTER ATTACH\r\n", "STILL PENDING\r\n", "REOPENED\r\n" });
    try std.testing.expectEqual(0, HeldTestLogger.state.dropped_lines);
}

test "logger counts hold overflow and keeps complete earlier lines" {
    if (!host_test) return error.SkipZigTest;
    reset_held_test_logger();
    test_host.advance(test_reattach_interval_us);
    test_host.set_reading(false);
    HeldTestLogger.log(.info, .default, "KEPT", .{});
    const oversized: [256]u8 = @splat('x');
    HeldTestLogger.log(.info, .default, "OVERFLOW {s}", .{&oversized});
    HeldTestLogger.log(.info, .default, "ALSO KEPT", .{});
    try std.testing.expectEqual(1, HeldTestLogger.state.dropped_lines);
    try std.testing.expectEqual(0, test_host.packet_count);

    test_host.set_reading(true);
    HeldTestLogger.log(.info, .default, "CURRENT", .{});
    try expect_log_order(&.{ "lost at most 1 lines", ": KEPT\r\n", "ALSO KEPT\r\n", "CURRENT\r\n" });
    try std.testing.expect(std.mem.indexOf(u8, test_host.output(), "OVERFLOW") == null);
    try std.testing.expectEqual(0, HeldTestLogger.state.dropped_lines);
}

test "masked logger leaves probing and replay for unmasked calls" {
    if (!host_test) return error.SkipZigTest;
    reset_held_test_logger();
    test_host.advance(test_reattach_interval_us);
    test_host.latency_us = 1100;
    test_host.set_reading(false);
    test_host.masked = true;
    HeldTestLogger.log(.info, .default, "MASKED AT BOOT", .{});
    try std.testing.expectEqual(0, test_host.fifo_accesses - test_host.status_reads);

    test_host.masked = false;
    HeldTestLogger.log(.info, .default, "PROBE", .{});
    test_host.set_reading(true);
    test_host.advance(1100);

    const fifo_accesses = test_host.fifo_accesses - test_host.status_reads;
    test_host.masked = true;
    HeldTestLogger.log(.info, .default, "MASKED RELEASE", .{});
    HeldTestLogger.log(.info, .default, "STILL MASKED", .{});
    try std.testing.expectEqual(fifo_accesses, test_host.fifo_accesses - test_host.status_reads);
    try std.testing.expectEqual(0, test_host.output().len);

    test_host.masked = false;
    HeldTestLogger.log(.info, .default, "UNMASKED", .{});
    try expect_log_order(&.{ "MASKED AT BOOT\r\n", "PROBE\r\n", "MASKED RELEASE\r\n", "STILL MASKED\r\n", "UNMASKED\r\n" });
    try std.testing.expectEqual(0, HeldTestLogger.state.dropped_lines);
}

test "masked calls queue without FIFO access during the probe and settle waits" {
    if (!host_test) return error.SkipZigTest;
    reset_held_test_logger();
    test_host.advance(test_reattach_interval_us);
    test_host.latency_us = 1100;
    const Preempt = struct {
        var fifo_accesses: usize = 0;

        fn masked_log(comptime message: []const u8) void {
            const before = test_host.fifo_accesses - test_host.status_reads;
            test_host.masked = true;
            defer test_host.masked = false;
            HeldTestLogger.log(.info, .default, message, .{});
            fifo_accesses += test_host.fifo_accesses - test_host.status_reads - before;
        }

        fn during_probe() void {
            masked_log("MASKED DURING PROBE");
            test_host.preemption = .{ .at_us = test_reattach_interval_us + 5_000, .run = during_settle };
        }

        fn during_settle() void {
            masked_log("MASKED DURING SETTLE");
        }
    };
    Preempt.fifo_accesses = 0;
    test_host.preemption = .{ .at_us = test_reattach_interval_us + 100, .run = Preempt.during_probe };
    HeldTestLogger.log(.info, .default, "OUTER", .{});
    try expect_log_order(&.{ "MASKED DURING PROBE\r\n", "MASKED DURING SETTLE\r\n", "OUTER\r\n" });
    try std.testing.expectEqual(0, Preempt.fifo_accesses);
    try std.testing.expectEqual(0, HeldTestLogger.state.dropped_lines);
}

test "preemption at settle entry or during settle does not extend the deadline" {
    if (!host_test) return error.SkipZigTest;
    const Preempt = struct {
        fn during_settle() void {
            HeldTestLogger.log(.info, .default, "PREEMPTING", .{});
        }
    };
    // The first case preempts at the first clock sample of the settle wait.
    for ([_]u64{ 50, 5_000 }) |preempt_after_us| {
        reset_held_test_logger();
        test_host.advance(test_reattach_interval_us);
        test_host.masked = true;
        HeldTestLogger.log(.info, .default, "QUEUED", .{});
        test_host.masked = false;
        test_host.preemption = .{
            .at_us = test_host.clock_us() + preempt_after_us,
            .run = Preempt.during_settle,
        };
        HeldTestLogger.log(.info, .default, "OUTER", .{});
        try expect_log_order(&.{ "QUEUED\r\n", "PREEMPTING\r\n", "OUTER\r\n" });
        try std.testing.expectEqual(1, std.mem.count(u8, test_host.output(), "QUEUED\r\n"));
        try std.testing.expectEqual(4, test_host.packet_count);
        try std.testing.expectEqual(0, HeldTestLogger.state.dropped_lines);
        try std.testing.expect(test_host.clock_us() < test_reattach_interval_us + 102_000);
    }
}

test "logger keeps untouched queued lines when replay stalls and settles again" {
    if (!host_test) return error.SkipZigTest;
    reset_held_test_logger();
    test_host.advance(test_reattach_interval_us);
    test_host.set_reading(false);
    HeldTestLogger.log(.info, .default, "FIRST", .{});
    HeldTestLogger.log(.info, .default, "STALLED", .{});
    HeldTestLogger.log(.info, .default, "UNSENT", .{});
    test_host.stall_packet = 3; // Empty probe, FIRST, STALLED.
    test_host.set_reading(true);
    HeldTestLogger.log(.info, .default, "QUEUED CURRENT", .{});
    try std.testing.expectEqual(1, HeldTestLogger.state.dropped_lines);

    const reads = test_host.status_reads;
    HeldTestLogger.log(.info, .default, "STILL FULL", .{});
    try std.testing.expectEqual(reads + 1, test_host.status_reads);
    test_host.advance(10_000);
    const observed = test_host.clock_us();
    HeldTestLogger.log(.info, .default, "RECOVERED", .{});
    try std.testing.expect(test_host.last_commit_us - observed >= open_settle.to_us());
    try expect_log_order(&.{ "FIRST\r\n", "STALLED\r\n", "lost at most 1 lines", "UNSENT\r\n", "QUEUED CURRENT\r\n", "STILL FULL\r\n", "RECOVERED\r\n" });
    try std.testing.expectEqual(1, std.mem.count(u8, test_host.output(), "STALLED\r\n"));
    try std.testing.expectEqual(0, HeldTestLogger.state.dropped_lines);
}

test "logger re-commits a stuck replay after the retry interval and settles after drain" {
    if (!host_test) return error.SkipZigTest;
    reset_held_test_logger();
    test_host.masked = true;
    HeldTestLogger.log(.info, .default, "STALLED", .{});
    HeldTestLogger.log(.info, .default, "UNSENT", .{});
    test_host.masked = false;
    const HostReset = struct {
        fn during_settle() void {
            test_host.enumerating = true;
        }
    };
    test_host.preemption = .{ .at_us = test_host.clock_us() + 5_000, .run = HostReset.during_settle };
    HeldTestLogger.log(.info, .default, "QUEUED CURRENT", .{});
    try std.testing.expectEqual(1, HeldTestLogger.state.dropped_lines);
    // The timeout already re-committed once, while the host was enumerating.
    try std.testing.expectEqual(1, test_host.recommits);
    const retry_at = test_host.last_commit_us + probe_retry_interval.to_us();
    test_host.enumerating = false;
    test_host.advance(retry_at - 100 - test_host.clock_us());
    HeldTestLogger.log(.info, .default, "TOO EARLY", .{});
    try std.testing.expectEqual(1, test_host.recommits);
    try std.testing.expectEqual(0, test_host.output().len);

    test_host.advance(retry_at + 2_000 - test_host.clock_us());
    test_host.masked = true;
    HeldTestLogger.log(.info, .default, "MASKED", .{});
    test_host.masked = false;
    try std.testing.expectEqual(2, test_host.recommits);

    const observed = test_host.clock_us() - 100;
    HeldTestLogger.log(.info, .default, "RECOVERED", .{});
    try std.testing.expectEqual(2, test_host.recommits);
    try std.testing.expect(test_host.last_commit_us - observed >= open_settle.to_us());
    try expect_log_order(&.{ "STALLED\r\n", "lost at most 1 lines", "UNSENT\r\n", "QUEUED CURRENT\r\n", "TOO EARLY\r\n", "MASKED\r\n", "RECOVERED\r\n" });
    try std.testing.expectEqual(1, std.mem.count(u8, test_host.output(), "STALLED\r\n"));
    try std.testing.expectEqual(0, HeldTestLogger.state.dropped_lines);
}

test "logger keeps the queue when the loss report stalls before replay" {
    if (!host_test) return error.SkipZigTest;
    reset_held_test_logger();
    test_host.advance(test_reattach_interval_us);
    test_host.set_reading(false);
    HeldTestLogger.log(.info, .default, "QUEUED", .{});
    const oversized: [256]u8 = @splat('x');
    HeldTestLogger.log(.info, .default, "{s}", .{&oversized});

    test_host.stall_packet = 2;
    test_host.set_reading(true);
    HeldTestLogger.log(.info, .default, "QUEUED CURRENT", .{});
    try std.testing.expectEqual(1, HeldTestLogger.state.dropped_lines);

    const reads = test_host.status_reads;
    HeldTestLogger.log(.info, .default, "WHILE REPORT PENDING", .{});
    try std.testing.expectEqual(reads + 1, test_host.status_reads);
    test_host.advance(10_000);
    HeldTestLogger.log(.info, .default, "RECOVERED", .{});
    try expect_log_order(&.{
        "lost at most 1 lines since last confirmed report]\r\n",
        "QUEUED\r\n",
        "QUEUED CURRENT\r\n",
        "WHILE REPORT PENDING\r\n",
        "RECOVERED\r\n",
    });
    try std.testing.expectEqual(0, HeldTestLogger.state.dropped_lines);
}

test "logger reholds when the loss report stalls after releasing an empty queue" {
    if (!host_test) return error.SkipZigTest;
    const oversized: [256]u8 = @splat('x');
    for ([_]bool{ false, true }) |after_replay| {
        reset_held_test_logger();
        test_host.advance(test_reattach_interval_us);
        test_host.set_reading(false);
        if (after_replay) {
            HeldTestLogger.log(.info, .default, "LAST QUEUED", .{});
            HeldTestLogger.log(.info, .default, "{s}", .{&oversized});
            test_host.set_reading(true);
            // The report succeeds, then replay retires the last line on timeout.
            test_host.stall_packet = 4;
            HeldTestLogger.log(.info, .default, "{s}", .{&oversized});
            HeldTestLogger.log(.info, .default, "{s}", .{&oversized});
            test_host.advance(10_000);
            test_host.stall_packet = 5;
        } else {
            // All calls during the initial hold overflow.
            HeldTestLogger.log(.info, .default, "{s}", .{&oversized});
            HeldTestLogger.log(.info, .default, "{s}", .{&oversized});
            test_host.stall_packet = 2;
            test_host.set_reading(true);
        }
        const dropped = HeldTestLogger.state.dropped_lines;
        try std.testing.expectEqual(if (after_replay) @as(usize, 3) else 2, dropped);
        try std.testing.expectEqual(0, HeldTestLogger.hold.lines);

        const recommits_before = test_host.recommits;
        HeldTestLogger.log(.info, .default, "QUEUED CURRENT", .{});
        try std.testing.expectEqual(recommits_before + 1, test_host.recommits);
        const reads = test_host.status_reads;
        HeldTestLogger.log(.info, .default, "WHILE REPORT PENDING", .{});
        try std.testing.expectEqual(reads + 1, test_host.status_reads);
        try std.testing.expectEqual(dropped, HeldTestLogger.state.dropped_lines);
        test_host.advance(10_000);
        HeldTestLogger.log(.info, .default, "RECOVERED", .{});
        try expect_log_order(&.{
            if (after_replay) "lost at most 3 lines since last confirmed report]\r\n" else "lost at most 2 lines since last confirmed report]\r\n",
            "QUEUED CURRENT\r\n",
            "WHILE REPORT PENDING\r\n",
            "RECOVERED\r\n",
        });
        try std.testing.expectEqual(0, HeldTestLogger.state.dropped_lines);
    }
}

test "logger re-holds when the host stops reading after boot" {
    if (!host_test) return error.SkipZigTest;
    for ([_]bool{ false, true }) |masked| {
        reset_held_test_logger();
        HeldTestLogger.log(.info, .default, "BOOT", .{});
        try expect_log_order(&.{"BOOT\r\n"});
        const packets = test_host.packet_count;

        test_host.set_reading(false);
        test_host.masked = masked;
        const start = test_host.clock_us();
        const field: [100]u8 = @splat('x');
        HeldTestLogger.log(.info, .default, "TIMED OUT {s} END", .{&field});
        try std.testing.expect(test_host.clock_us() - start <= 2_040);
        try std.testing.expectEqual(1, HeldTestLogger.state.dropped_lines);
        try std.testing.expectEqual(packets + 1, test_host.packet_count);
        try std.testing.expectEqual(1, test_host.recommits);
        const retry_at = test_host.last_commit_us + probe_retry_interval.to_us();

        const accesses = test_host.fifo_accesses - test_host.status_reads;
        test_host.masked = true;
        HeldTestLogger.log(.info, .default, "MASKED", .{});
        try std.testing.expectEqual(accesses, test_host.fifo_accesses - test_host.status_reads);
        test_host.masked = false;
        test_host.advance(retry_at - 100 - test_host.clock_us());
        HeldTestLogger.log(.info, .default, "BEFORE RETRY", .{});
        try std.testing.expect(test_host.clock_us() < retry_at);
        try std.testing.expectEqual(1, test_host.recommits);
        test_host.advance(retry_at - test_host.clock_us());
        HeldTestLogger.log(.info, .default, "AFTER RETRY", .{});
        try std.testing.expect(test_host.clock_us() - retry_at < 100);
        try std.testing.expectEqual(2, test_host.recommits);
        try std.testing.expectEqual(packets + 1, test_host.packet_count);
        try std.testing.expectEqual(1, HeldTestLogger.state.dropped_lines);

        test_host.set_reading(true);
        const observed = test_host.clock_us();
        HeldTestLogger.log(.info, .default, "REPLUGGED", .{});
        try std.testing.expect(test_host.last_commit_us - observed >= open_settle.to_us());
        try expect_log_order(&.{ "BOOT\r\n", "TIMED OUT ", "lost at most 1 lines", "MASKED\r\n", "BEFORE RETRY\r\n", "AFTER RETRY\r\n", "REPLUGGED\r\n" });
        try std.testing.expectEqual(1, std.mem.count(u8, test_host.output(), "TIMED OUT "));
        try std.testing.expectEqual(0, std.mem.count(u8, test_host.output(), " END\r\n"));
        try std.testing.expectEqual(0, HeldTestLogger.state.dropped_lines);
    }
}

test "logger preserves the original formatted line when a pending packet prevents its first commit" {
    if (!host_test) return error.SkipZigTest;
    const Record = struct {
        calls: usize = 0,
        sampled_us: u64 = 0,
        text: []const u8 = "ORIGINAL",

        pub fn format(self: *@This(), w: *std.Io.Writer) std.Io.Writer.Error!void {
            self.calls += 1;
            self.sampled_us = test_host.clock_us();
            defer self.text = "CHANGED";
            try w.writeAll(self.text);
        }
    };
    for ([_]bool{ false, true }) |masked| {
        reset_held_test_logger();
        HeldTestLogger.log(.info, .default, "BOOT", .{});
        test_host.set_reading(false);
        try std.testing.expectError(error.Timeout, write_blocking("RAW\r\n", .init_relative(tx_clock.get_time_since_boot(), packet_timeout)));
        test_host.masked = masked;
        var message: Record = .{};
        const started = test_host.clock_us();
        HeldTestLogger.log(.info, .default, "NOT COMMITTED {f}", .{&message});
        try std.testing.expectEqual(1, message.calls);
        try std.testing.expect(message.sampled_us - started < 100);
        try std.testing.expect(test_host.clock_us() - started <= 2_040);
        try std.testing.expectEqual(0, HeldTestLogger.state.dropped_lines);
        var line: [80]u8 = undefined;
        const expected = try std.fmt.bufPrint(&line, "[{}.{:0>6}] info: NOT COMMITTED ORIGINAL\r\n", .{
            message.sampled_us / std.time.us_per_s,
            message.sampled_us % std.time.us_per_s,
        });

        test_host.masked = false;
        test_host.set_reading(true);
        HeldTestLogger.log(.info, .default, "RECOVERED", .{});
        try expect_log_order(&.{ "BOOT\r\n", "RAW\r\n", expected, "RECOVERED\r\n" });
        try std.testing.expectEqual(1, std.mem.count(u8, test_host.output(), expected));
        try std.testing.expectEqual(1, message.calls);
    }
}

test "logger streams an oversized line without restarting its formatter" {
    if (!host_test) return error.SkipZigTest;
    const field: [200]u8 = @splat('x');
    const tail: [48]u8 = @splat('y');
    const Oversized = struct {
        calls: *usize,
        reserve: bool,

        pub fn format(self: @This(), w: *std.Io.Writer) std.Io.Writer.Error!void {
            self.calls.* += 1;
            try w.writeAll(&field);
            try w.writeAll("KEEP");
            if (self.reserve) {
                const dest = try w.writableSlicePreserve("KEEP".len, tail.len);
                @memcpy(dest, &tail);
            } else {
                try w.writeAll(&tail);
            }
        }
    };
    for ([_]bool{ false, true }) |reserve| {
        reset_held_test_logger();
        HeldTestLogger.log(.info, .default, "BOOT", .{});
        var calls: usize = 0;
        const message: Oversized = .{ .calls = &calls, .reserve = reserve };
        HeldTestLogger.log(.info, .default, "OVERSIZED {f}", .{message});
        try expect_log_order(&.{ "BOOT\r\n", field ++ "KEEP" ++ tail ++ "\r\n" });
        try std.testing.expectEqual(1, calls);

        test_host.set_reading(false);
        try std.testing.expectError(error.Timeout, write_blocking("RAW\r\n", .init_relative(tx_clock.get_time_since_boot(), packet_timeout)));
        const recommits_before = test_host.recommits;
        HeldTestLogger.log(.info, .default, "TIMED OUT {f}", .{message});
        try std.testing.expectEqual(recommits_before + 1, test_host.recommits);
        try std.testing.expectEqual(2, calls);
        try std.testing.expectEqual(1, HeldTestLogger.state.dropped_lines);
        HeldTestLogger.log(.info, .default, "QUEUED", .{});
        test_host.set_reading(true);
        HeldTestLogger.log(.info, .default, "RECOVERED", .{});
        try expect_log_order(&.{ "RAW\r\n", "lost at most 1 lines", "QUEUED\r\n", "RECOVERED\r\n" });
        try std.testing.expectEqual(0, std.mem.count(u8, test_host.output(), "TIMED OUT"));
        try std.testing.expectEqual(2, calls);
    }
}

test "zero hold size drops lines while a direct write or loss report is stalled" {
    if (!host_test) return error.SkipZigTest;
    reset_test_logger();
    test_host.stall_packet = 1;
    logger.log(.info, .default, "DIRECT WRITE", .{});
    const stalled_at = test_host.clock_us();
    logger.log(.info, .default, "DROPPED AFTER WRITE", .{});
    try std.testing.expectEqual(stalled_at, test_host.clock_us());
    try std.testing.expectEqual(2, logger.state.dropped_lines);

    test_host.advance(10_000);
    test_host.stall_packet = test_host.packet_count + 1;
    logger.log(.info, .default, "DROPPED DURING REPORT", .{});
    logger.log(.info, .default, "DROPPED WHILE STALLED", .{});
    try std.testing.expectEqual(4, logger.state.dropped_lines);

    test_host.advance(10_000);
    const resumed_at = test_host.clock_us();
    logger.log(.info, .default, "RECOVERED", .{});
    try std.testing.expect(test_host.clock_us() - resumed_at < 100);
    try expect_log_order(&.{ "lost at most 4 lines since last confirmed report]\r\n", "RECOVERED\r\n" });
    try std.testing.expectEqual(0, std.mem.count(u8, test_host.output(), "DROPPED"));
}

test "logger holds through Linux enumeration until tty open submits IN reads" {
    if (!host_test) return error.SkipZigTest;
    reset_held_test_logger();
    test_host.advance(test_reattach_interval_us);
    test_host.set_reading(false);
    const field: [72]u8 = @splat('x');
    HeldTestLogger.log(.info, .default, "BOOT {s} COMPLETE", .{&field});

    // acm_probe sends line coding, but acm_port_activate has not submitted reads.
    HeldTestLogger.log(.info, .default, "ENUMERATED", .{});
    test_host.advance(3_000_000);
    HeldTestLogger.log(.info, .default, "LATE OPEN", .{});
    try std.testing.expectEqual(0, test_host.packet_count);
    try std.testing.expectEqual(0, test_host.output().len);
    try std.testing.expectEqual(0, HeldTestLogger.state.dropped_lines);

    test_host.set_reading(true);
    HeldTestLogger.log(.info, .default, "OPEN", .{});
    try expect_log_order(&.{ "BOOT " ++ field ++ " COMPLETE\r\n", "ENUMERATED\r\n", "LATE OPEN\r\n", "OPEN\r\n" });
    try std.testing.expectEqual(0, HeldTestLogger.state.dropped_lines);
}

test "logger counts overflow during a long hold while the host stays closed" {
    if (!host_test) return error.SkipZigTest;
    reset_held_test_logger();
    test_host.advance(test_reattach_interval_us);
    test_host.set_reading(false);
    HeldTestLogger.log(.info, .default, "FIRST", .{});
    HeldTestLogger.log(.info, .default, "KEPT", .{});
    test_host.advance(3_000_000);

    const field: [80]u8 = @splat('x');
    HeldTestLogger.log(.info, .default, "FILL {s}", .{&field});
    HeldTestLogger.log(.info, .default, "OVERFLOW {s}", .{&field});
    HeldTestLogger.log(.info, .default, "STILL FITS", .{});
    try std.testing.expectEqual(0, test_host.packet_count);
    try std.testing.expectEqual(1, HeldTestLogger.state.dropped_lines);
    try std.testing.expectEqual(0, test_host.output().len);

    test_host.set_reading(true);
    HeldTestLogger.log(.info, .default, "READING", .{});
    try expect_log_order(&.{ "lost at most 1 lines", "FIRST\r\n", "KEPT\r\n", "FILL " ++ field ++ "\r\n", "STILL FITS\r\n", "READING\r\n" });
    try std.testing.expectEqual(0, std.mem.count(u8, test_host.output(), "OVERFLOW"));
    try std.testing.expectEqual(0, HeldTestLogger.state.dropped_lines);
}

test "logger keeps the first queued line when an earlier packet blocks the FIFO" {
    if (!host_test) return error.SkipZigTest;
    reset_held_test_logger();
    test_host.advance(test_reattach_interval_us);
    test_host.set_reading(false);
    try std.testing.expectError(error.Timeout, write_blocking("PENDING\r\n", .init_relative(tx_clock.get_time_since_boot(), .from_ms(2))));
    HeldTestLogger.log(.info, .default, "FIRST QUEUED", .{});
    HeldTestLogger.log(.info, .default, "RELEASE", .{});
    try std.testing.expectEqual(0, HeldTestLogger.state.dropped_lines);
    try std.testing.expectEqual(0, test_host.output().len);

    test_host.set_reading(true);
    HeldTestLogger.log(.info, .default, "RECOVERED", .{});
    try expect_log_order(&.{ "PENDING\r\n", "FIRST QUEUED\r\n", "RELEASE\r\n", "RECOVERED\r\n" });
}

test "logger panic commits fatal text first when the first data packet stalls" {
    if (!host_test) return error.SkipZigTest;
    reset_held_test_logger();
    test_host.advance(test_reattach_interval_us);
    test_host.set_reading(false);
    HeldTestLogger.log(.info, .default, "HELD LINE", .{});
    try std.testing.expectEqual(0, test_host.packet_count);
    test_host.set_reading(true);
    test_host.stall_packet = 1;
    HeldTestLogger.prepare_panic();
    HeldTestLogger.log(.err, .default, "PANIC TEXT", .{});
    try std.testing.expectEqual(error.Timeout, HeldTestLogger.writer.err.?);
    test_host.advance(10_000);
    try std.testing.expect(!test_host.full());
    HeldTestLogger.log(.err, .default, "PANIC DETAIL", .{});
    try expect_log_order(&.{ "PANIC TEXT\r\n", "PANIC DETAIL\r\n" });
    try std.testing.expect(std.mem.indexOf(u8, test_host.output(), "HELD LINE") == null);
    try std.testing.expect(std.mem.indexOf(u8, test_host.output(), "lost at most") == null);
}

test "a panic write times out within its packet budget when the probe is pending" {
    if (!host_test) return error.SkipZigTest;
    reset_held_test_logger();
    test_host.advance(test_reattach_interval_us);
    test_host.latency_us = 10_000;
    HeldTestLogger.log(.info, .default, "HELD LINE", .{});
    try std.testing.expectEqual(1, test_host.packet_count);

    test_host.set_reading(false);
    HeldTestLogger.prepare_panic();
    const start = test_host.clock_us();
    HeldTestLogger.log(.err, .default, "PANIC TEXT", .{});
    try std.testing.expectEqual(error.Timeout, HeldTestLogger.writer.err.?);
    try std.testing.expect(test_host.clock_us() - start <= 2_030);
    try std.testing.expectEqual(0, HeldTestLogger.hold.lines);
    try std.testing.expectEqual(1, test_host.packet_count);

    test_host.set_reading(true);
    test_host.advance(10_000);
    test_host.latency_us = 0;
    try std.testing.expectEqual(1, test_host.packets_read);
    try std.testing.expectEqual(0, test_host.output().len);
    HeldTestLogger.log(.err, .default, "PANIC DETAIL", .{});
    try expect_log_order(&.{"PANIC DETAIL\r\n"});
    try std.testing.expectEqual(0, std.mem.count(u8, test_host.output(), "lost at most"));
}

test "logger emits the full panic message when SYSTIMER has never latched" {
    if (!host_test) return error.SkipZigTest;
    reset_test_logger();
    defer reset_test_logger();
    test_host.never_latches = true;
    test_host.latency_us = 20;
    const message = "Original panic: uninitialized clock before setup. " ++
        "The complete diagnostic must survive this failure and span more than one USB packet.";
    try std.testing.expect(!logger.is_panicking());
    logger.prepare_panic();
    try std.testing.expect(logger.is_panicking());
    logger.log(.err, .default, "{s}", .{message});
    test_host.advance(20);
    try expect_log_order(&.{message ++ "\r\n"});
    try std.testing.expectEqual(@import("systimer_read.zig").reissue_limit, test_host.latch_requests);
    try std.testing.expect(logger.writer.err == null);
}

test "a stalled panic write times out across the SYSTIMER wrap" {
    if (!host_test) return error.SkipZigTest;
    reset_test_logger();
    defer reset_test_logger();
    test_host.advance(std.math.maxInt(u48) - 500);
    test_host.set_reading(false);
    test_host.time_reads_left = 512;

    logger.prepare_panic();
    const start = test_host.clock_us();
    logger.log(.err, .default, "PANIC TEXT", .{});
    try std.testing.expectEqual(error.Timeout, logger.writer.err.?);
    const elapsed = test_host.clock_us() - start;
    try std.testing.expect(elapsed >= 2000 and elapsed <= 2030);
    try std.testing.expectEqual(1, test_host.packet_count);
}

test "a stalled panic ZLP after a full packet times out across the SYSTIMER wrap" {
    if (!host_test) return error.SkipZigTest;
    reset_test_logger();
    defer reset_test_logger();
    // The timestamped prefix goes out as its own short packet; the payload
    // and CRLF fill the next one exactly.
    const payload: [62]u8 = @splat('x');
    test_host.advance(std.math.maxInt(u48) - 500);
    test_host.latency_us = 500;
    test_host.stall_packet = 3; // The ZLP.
    test_host.time_reads_left = 4096;

    logger.prepare_panic();
    const start = test_host.clock_us();
    logger.log(.err, .default, "{s}", .{&payload});
    try std.testing.expectEqual(error.Timeout, logger.writer.err.?);
    const elapsed = test_host.clock_us() - start;
    try std.testing.expect(elapsed >= 2000 and elapsed <= 2030);
    // Both data packets drained; the ZLP was committed but never read.
    try std.testing.expectEqualSlices(u8, &.{ 26, 64 }, test_host.packet_lengths());
    try std.testing.expectEqual(3, test_host.packet_count);
}

test "zero hold size writes immediately at boot and after reattach" {
    if (!host_test) return error.SkipZigTest;
    reset_test_logger();
    boot_tx_checked = false;
    logger.log(.info, .default, "IMMEDIATE AT BOOT", .{});
    try expect_log_order(&.{"IMMEDIATE AT BOOT\r\n"});
    try std.testing.expectEqual(1, test_host.packet_count);
    logger.start_hold();
    logger.log(.info, .default, "IMMEDIATE AFTER ATTACH", .{});
    try expect_log_order(&.{"IMMEDIATE AFTER ATTACH\r\n"});
    try std.testing.expectEqual(2, test_host.packet_count);
}

test "logger named and temporary bytesToHex slices and raw hex" {
    if (!host_test) return error.SkipZigTest;
    inline for (.{ 0, 1100 }) |latency_us| {
        reset_test_logger();
        test_host.latency_us = latency_us;
        var raw: [32]u8 = undefined;
        for (&raw, 0..) |*byte, i| byte.* = @intCast(i);
        const expected = "000102030405060708090a0b0c0d0e0f101112131415161718191a1b1c1d1e1f";
        const hex = std.fmt.bytesToHex(raw, .lower);
        logger.log(.info, .default, "NAMED {s} END", .{hex[0..]});
        logger.log(.info, .default, "TEMP {s} END", .{std.fmt.bytesToHex(raw, .lower)[0..]});
        logger.log(.info, .default, "CHUNKS {s}{s} END", .{ hex[0..32], hex[32..64] });
        logger.log(.info, .default, "RAW {x} END", .{&raw});
        inline for (.{ "NAMED ", "TEMP ", "CHUNKS ", "RAW " }) |prefix| {
            try std.testing.expect(std.mem.indexOf(u8, test_host.output(), prefix ++ expected ++ " END\r\n") != null);
        }
        try std.testing.expectEqual(@as(usize, 0), logger.state.dropped_lines);
    }
}

test "Writer drain accounts only input bytes and handles vectors and splats" {
    if (!host_test) return error.SkipZigTest;
    inline for (.{ 0, 1, 64, 100 }) |capacity| {
        test_host.reset();
        test_host.latency_us = 1100;
        var buffer: [capacity]u8 = undefined;
        var writer = Writer.init(&buffer);
        writer.timeout = .from_ms(2);
        try writer.interface.writeAll("buffered");
        var vec: [3][]const u8 = .{ "", "head", "ab" };
        try writer.interface.writeSplatAll(&vec, 40);
        var zero: [2][]const u8 = .{ "tail", "excluded" };
        try writer.interface.writeSplatAll(&zero, 0);
        try writer.interface.flush();
        var expected: [256]u8 = undefined;
        var w: std.Io.Writer = .fixed(&expected);
        try w.writeAll("bufferedhead");
        for (0..40) |_| try w.writeAll("ab");
        try w.writeAll("tail");
        try std.testing.expectEqualStrings(w.buffered(), test_host.output());
        try std.testing.expectEqual(@as(usize, 0), writer.interface.end);
        try std.testing.expectEqual(@as(?error{Timeout}, null), writer.err);
    }
    test_host.reset();
    var buffer: [64]u8 = undefined;
    var writer = Writer.init(&buffer);
    try writer.interface.writeAll("prefix");
    // The return count excludes buffer bytes, including when only those drain.
    const consumed = try Writer.drain(&writer.interface, &.{"field"}, 1);
    try std.testing.expect(consumed <= "field".len);
    try writer.interface.writeAll("field"[consumed..]);
    try writer.interface.flush();
    try std.testing.expectEqualStrings("prefixfield", test_host.output());
}

test "logger counts a timeout and reports it before the next line" {
    if (!host_test) return error.SkipZigTest;
    inline for (.{ 1, 2 }) |stalled_packet| {
        reset_test_logger();
        test_host.latency_us = 100;
        test_host.stall_packet = stalled_packet;
        const field: [200]u8 = @splat('h');
        logger.log(.info, .default, "FIELD {s} END", .{&field});
        try std.testing.expectEqual(@as(usize, 1), logger.state.dropped_lines);
        try std.testing.expectEqual(@as(usize, 0), logger.writer.interface.end);
        try std.testing.expectEqual(error.Timeout, logger.writer.err.?);
        // Host resumes and consumes the already committed fragment.
        test_host.advance(20_000);
        test_host.stall_packet = null;
        logger.log(.info, .default, "RECOVERED", .{});
        try std.testing.expect(std.mem.indexOf(u8, test_host.output(), "lost at most 1 lines since last confirmed report]\r\n") != null);
        try std.testing.expect(std.mem.endsWith(u8, test_host.output(), "RECOVERED\r\n"));
        try std.testing.expectEqual(@as(usize, 0), logger.state.dropped_lines);
    }
}

test "masked logger keeps one deadline for the entire line" {
    if (!host_test) return error.SkipZigTest;
    reset_test_logger();
    test_host.masked = true;
    test_host.latency_us = 1100;
    const field: [200]u8 = @splat('h');
    logger.log(.info, .default, "FIELD {s} END", .{&field});
    try std.testing.expectEqual(@as(usize, 1), logger.state.dropped_lines);
    try std.testing.expectEqual(@as(usize, 0), logger.writer.interface.end);
    try std.testing.expectEqual(error.Timeout, logger.writer.err.?);
}

test "write_blocking accepts driver deadlines on the host" {
    if (!host_test) return error.SkipZigTest;
    test_host.reset();
    try std.testing.expectEqual(0, try write_blocking("", .no_deadline));
    const deadline: microzig.drivers.time.Deadline = .init_absolute(.from_us(1000));
    try std.testing.expectEqual(1, try write_blocking("x", deadline));
}

test "writes terminate with a ZLP only after a final full packet" {
    if (!host_test) return error.SkipZigTest;
    const cases = .{
        .{ 63, &.{63} },
        .{ 64, &.{ 64, 0 } },
        .{ 65, &.{ 64, 1 } },
        .{ 128, &.{ 64, 64, 0 } },
    };
    inline for (cases) |case| {
        const payload: [case[0]]u8 = @splat('x');
        test_host.reset();
        test_host.latency_us = 500;
        try std.testing.expectEqual(payload.len, try write_blocking(&payload, .init_absolute(.from_us(3000))));
        try std.testing.expectEqualSlices(u8, case[1], test_host.packet_lengths());
        try std.testing.expectEqualStrings(&payload, test_host.output());

        // A full packet can drain either while writing or during flush.
        inline for (.{ 0, 64, 128 }) |capacity| {
            test_host.reset();
            test_host.latency_us = 500;
            var buffer: [capacity]u8 = undefined;
            var writer = Writer.init(&buffer);
            try writer.interface.writeAll(&payload);
            try writer.interface.flush();
            try writer.interface.flush();
            try std.testing.expectEqualSlices(u8, case[1], test_host.packet_lengths());
            try std.testing.expectEqualStrings(&payload, test_host.output());
        }
    }
}

test "direct and replayed 64-byte log lines terminate with a ZLP" {
    if (!host_test) return error.SkipZigTest;
    const payload: [45]u8 = @splat('x');
    reset_test_logger();
    test_host.latency_us = 500;
    logger.log(.info, .default, "{s}", .{&payload});
    try std.testing.expectEqualSlices(u8, &.{ 64, 0 }, test_host.packet_lengths());
    try std.testing.expectEqual(@as(usize, 0), logger.state.dropped_lines);

    reset_held_test_logger();
    test_host.latency_us = 500;
    test_host.masked = true;
    HeldTestLogger.log(.info, .default, "{s}", .{&payload});
    test_host.masked = false;
    HeldTestLogger.log(.info, .default, "{s}", .{&payload});
    // The initial empty probe precedes both replayed lines.
    try std.testing.expectEqualSlices(u8, &.{ 0, 64, 0, 64, 0 }, test_host.packet_lengths());
    try std.testing.expectEqual(@as(usize, 0), HeldTestLogger.state.dropped_lines);
}

test "Writer discard preserves the terminator for bytes already sent" {
    if (!host_test) return error.SkipZigTest;
    test_host.reset();
    var writer = Writer.init(&.{});
    const payload: [64]u8 = @splat('x');
    try writer.interface.writeAll(&payload);
    try std.testing.expectEqualSlices(u8, &.{64}, test_host.packet_lengths());

    writer.discard();
    try writer.interface.flush();
    try std.testing.expectEqualSlices(u8, &.{ 64, 0 }, test_host.packet_lengths());
}

test "the ZLP uses the final data packet deadline" {
    if (!host_test) return error.SkipZigTest;
    const payload: [64]u8 = @splat('x');
    test_host.reset();
    test_host.latency_us = 1100;
    try std.testing.expectError(error.Timeout, write_blocking(&payload, .init_absolute(.from_us(2000))));
    try std.testing.expectEqualSlices(u8, &.{64}, test_host.packet_lengths());
    try std.testing.expectEqual(@as(usize, 2), test_host.packet_count);

    test_host.reset();
    test_host.latency_us = 1100;
    var writer = Writer.init(&.{});
    writer.timeout = .from_ms(2);
    try writer.interface.writeAll(&payload);
    try std.testing.expectError(error.WriteFailed, writer.interface.flush());
    try std.testing.expectEqual(error.Timeout, writer.err.?);
    try std.testing.expectEqualSlices(u8, &.{64}, test_host.packet_lengths());
    try std.testing.expectEqual(@as(usize, 2), test_host.packet_count);
}

test "zero-hold bounded raw TX recovers a previous timeout within the next deadline" {
    if (logger.hold_enabled) return error.SkipZigTest;
    for ([_]bool{ false, true }) |use_writer| {
        reset_test_logger();
        boot_tx_checked = false;
        _ = try write_blocking("BOOT", test_deadline(5));
        try std.testing.expect(boot_tx_checked);

        var raw = Writer.init(&.{});
        raw.deadline = test_deadline(1);
        test_host.stall_commit = true;
        if (use_writer) {
            try std.testing.expectError(error.WriteFailed, raw.interface.writeAll("STUCK"));
        } else {
            try std.testing.expectError(error.Timeout, write_blocking("STUCK", raw.deadline.?));
        }
        try std.testing.expect(tx_fifo_full());
        try std.testing.expect(!boot_tx_checked);
        try std.testing.expectEqual(0, test_host.recommits);

        test_host.stall_commit = false;
        try std.testing.expectError(error.Timeout, write_blocking("EXPIRED", test_deadline(0)));
        try std.testing.expectEqual(0, test_host.recommits);
        try std.testing.expect(!boot_tx_checked);
        raw.deadline = test_deadline(5);
        if (use_writer) {
            try raw.interface.writeAll("RECOVERED");
            try raw.interface.flush();
        } else {
            _ = try write_blocking("RECOVERED", raw.deadline.?);
        }
        try std.testing.expectEqual(1, test_host.recommits);
        try std.testing.expect(boot_tx_checked);
        try std.testing.expectEqualStrings("BOOTSTUCKRECOVERED", test_host.output());
    }
}

// Runs under stop_panic_runner, whose public logger holds lines.
test "held bounded raw TX recovers a previous timeout within the next deadline" {
    const root = @import("root");
    if (!@hasDecl(root, "stop_panic_runner")) return error.SkipZigTest;
    reset_held_test_logger();
    reset_test_logger();
    try std.testing.expect(logger.hold_enabled);
    test_host.frames = false;
    if (std.mem.eql(u8, root.scenario, "service")) {
        init_interrupt();
        try std.testing.expect(logger.service_active);
    } else if (!std.mem.eql(u8, root.scenario, "call-driven")) return error.UnknownScenario;
    _ = try write_blocking("BOOT", test_deadline(5));
    try std.testing.expect(boot_tx_checked);

    test_host.stall_commit = true;
    try std.testing.expectError(error.Timeout, write_blocking("STUCK", test_deadline(1)));
    try std.testing.expect(tx_fifo_full());
    try std.testing.expect(!boot_tx_checked);
    try std.testing.expectEqual(0, test_host.recommits);

    test_host.stall_commit = false;
    _ = try write_blocking("RECOVERED", test_deadline(5));
    try std.testing.expectEqual(1, test_host.recommits);
    // The call-driven claim clears the token latch before the re-commit.
    if (!logger.service_active) try std.testing.expectEqual(0, test_host.last_recommit_raw & token);
    try std.testing.expect(boot_tx_checked);
    try std.testing.expectEqualStrings("BOOTSTUCKRECOVERED", test_host.output());
    if (logger.service_active) {
        try lock_tx(test_deadline(5));
        for ([_]bool{ false, true }) |handler| {
            test_host.masked = !handler;
            test_host.higher_handler = handler;
            var raw = Writer.init(&.{});
            try raw.interface.writeAll("WRITER");
            try raw.interface.flush();
            tx_fifo_write('!');
            tx_fifo_flush();
        }
        test_host.masked = false;
        test_host.higher_handler = false;
        unlock_tx();
        try std.testing.expectEqualStrings("BOOTSTUCKRECOVEREDWRITER!WRITER!", test_host.output());

        const Handler = struct {
            fn send_and_release() void {
                std.debug.assert(service_body_active());
                std.debug.assert(!test_host.globally_masked());
                test_host.higher_handler = true;
                defer test_host.higher_handler = false;
                var raw = Writer.init(&.{});
                raw.interface.writeAll("PREEMPT") catch unreachable;
                raw.interface.flush() catch unreachable;
                unlock_tx();
                std.debug.assert(test_host.pended);
            }
        };
        try lock_tx(test_deadline(5));
        test_host.after_status = &Handler.send_and_release;
        logger.pend();
        try std.testing.expectEqual(null, test_host.after_status);
        try std.testing.expect(!logger.irq_state.raw_granted);
        try std.testing.expectEqualStrings("BOOTSTUCKRECOVEREDWRITER!WRITER!PREEMPT", test_host.output());
    }
}

test "draining a large buffer bounds bytes relocated" {
    if (!host_test) return error.SkipZigTest;
    test_host.reset();
    var payload: [4096]u8 = undefined;
    for (&payload, 0..) |*byte, i| byte.* = @truncate(i / 64);
    var buffer: [payload.len]u8 = undefined;
    var writer = Writer.init(&buffer);
    try writer.interface.writeAll(&payload);
    var relocated: usize = 0;
    while (writer.interface.end != 0) {
        const before = writer.interface.buffered();
        const sent = test_host.output().len;
        try std.testing.expectEqual(0, try Writer.drain(&writer.interface, &.{""}, 1));
        const n = test_host.output().len - sent;
        try std.testing.expectEqual(64, n);
        const pending = writer.interface.buffered();
        // A pending suffix at a new address has been copied.
        if (pending.ptr != before[n..].ptr) relocated += pending.len;
    }
    try std.testing.expectEqualSlices(u8, &payload, test_host.output());
    try std.testing.expect(relocated <= payload.len);
}

test "repeated reservations on a full writer bound bytes relocated" {
    if (!host_test) return error.SkipZigTest;
    test_host.reset();
    var initial: [4096]u8 = undefined;
    for (&initial, 0..) |*byte, i| byte.* = @truncate(i / 64);
    var buffer: [initial.len]u8 = undefined;
    var writer = Writer.init(&buffer);
    try writer.interface.writeAll(&initial);
    var relocated: usize = 0;
    for (0..64) |i| {
        const before = writer.interface.buffered();
        const sent = test_host.output().len;
        const reserved = if (i % 2 == 0) try writer.interface.writableSlice(64) else blk: {
            const greedy = try writer.interface.writableSliceGreedy(64);
            writer.interface.advance(64);
            break :blk greedy[0..64];
        };
        @memset(reserved, @intCast(0x80 + i));
        const n = test_host.output().len - sent;
        const pending = writer.interface.buffered()[0 .. before.len - n];
        // A pending suffix at a new address has been copied.
        if (pending.ptr != before[n..].ptr) relocated += pending.len;
    }
    const sent_while_reserving = test_host.output().len;
    try writer.interface.flush();
    try std.testing.expectEqualSlices(u8, &initial, test_host.output()[0..initial.len]);
    for (0..64) |i| {
        const expected: [64]u8 = @splat(@intCast(0x80 + i));
        try std.testing.expectEqualSlices(u8, &expected, test_host.output()[initial.len + 64 * i ..][0..64]);
    }
    try std.testing.expectEqual(initial.len + 64 * 64, test_host.output().len);
    // Every relocated byte moves into a prefix sent since the last compaction.
    try std.testing.expect(relocated <= sent_while_reserving);
}

test "Writer rebase preserves the suffix after a partial drain" {
    if (!host_test) return error.SkipZigTest;
    test_host.reset();
    var buffer: [256]u8 = undefined;
    var writer = Writer.init(&buffer);
    var payload: [buffer.len]u8 = undefined;
    for (&payload, 0..) |*byte, i| byte.* = @intCast(i);
    try writer.interface.writeAll(&payload);
    try std.testing.expectEqual(0, try Writer.drain(&writer.interface, &.{""}, 1));
    const reserved = try writer.interface.writableSlicePreserve(16, 240);
    @memset(reserved, 'x');
    try writer.interface.flush();
    try std.testing.expectEqualSlices(u8, &payload, test_host.output()[0..payload.len]);
    const expected: [240]u8 = @splat('x');
    try std.testing.expectEqualSlices(u8, &expected, test_host.output()[payload.len..]);
    try std.testing.expectEqual(buffer.len, writer.interface.buffer.len);
}

test "Writer restores its full buffer after a failed partial drain" {
    if (!host_test) return error.SkipZigTest;
    test_host.reset();
    var buffer: [256]u8 = undefined;
    var writer = Writer.init(&buffer);
    writer.timeout = .from_ms(2);
    const first: [buffer.len]u8 = @splat('a');
    try writer.interface.writeAll(&first);
    try std.testing.expectEqual(0, try Writer.drain(&writer.interface, &.{""}, 1));
    try std.testing.expect(writer.interface.buffer.len < buffer.len);
    test_host.stall_packet = 2;
    try std.testing.expectError(error.WriteFailed, writer.interface.flush());
    try std.testing.expectEqual(error.Timeout, writer.err.?);
    try std.testing.expectEqual(@as(usize, 0), writer.interface.end);
    try std.testing.expectEqual(@as([*]u8, &buffer), writer.interface.buffer.ptr);
    try std.testing.expectEqual(buffer.len, writer.interface.buffer.len);
    // The host consumes the committed packet; the next line goes out whole.
    test_host.advance(20_000);
    test_host.stall_packet = null;
    const sent = test_host.output().len;
    const line: [200]u8 = @splat('b');
    try writer.interface.writeAll(&line);
    try writer.interface.flush();
    try std.testing.expectEqual(@as(?error{Timeout}, null), writer.err);
    try std.testing.expect(std.mem.endsWith(u8, test_host.output()[sent..], &line));
}

test "dropping a logger line restores its full buffer" {
    if (!host_test) return error.SkipZigTest;
    reset_test_logger();
    // As left by a drain that sent part of the buffered bytes.
    logger.writer.interface.buffer = logger.writer.storage[16..];
    logger.writer.interface.end = 8;
    logger.drop_line(&.{ .count = bus_reset.count }, {});
    try std.testing.expectEqual(@as(usize, 0), logger.writer.interface.end);
    try std.testing.expectEqual(logger.writer.storage.ptr, logger.writer.interface.buffer.ptr);
    try std.testing.expectEqual(logger.writer.storage.len, logger.writer.interface.buffer.len);
    reset_test_logger();
}

test "logger measures settle from observation even if the packet drained long ago" {
    if (!host_test) return error.SkipZigTest;
    reset_held_test_logger();
    test_host.advance(test_reattach_interval_us);
    test_host.latency_us = 10_000;
    HeldTestLogger.log(.info, .default, "HELD", .{});
    const reads = test_host.status_reads;
    try std.testing.expectEqual(0, test_host.packets_read);

    test_host.set_reading(true);
    try std.testing.expectEqual(0, test_host.packets_read);
    test_host.advance(10_000);
    try std.testing.expectEqual(1, test_host.packets_read);
    test_host.advance(3_000_000);
    try std.testing.expectEqual(reads, test_host.status_reads);
    try std.testing.expectEqual(0, test_host.output().len);

    test_host.latency_us = 0;
    const observed = test_host.clock_us();
    HeldTestLogger.log(.info, .default, "OPEN", .{});
    try std.testing.expect(test_host.last_commit_us - observed >= open_settle.to_us());
    try std.testing.expectEqual(0, test_host.recommits);
    try expect_log_order(&.{ "HELD\r\n", "OPEN\r\n" });
}

test "reattach commits a fresh probe after a previous commit drained while idle" {
    if (!host_test) return error.SkipZigTest;
    reset_held_test_logger();
    test_host.advance(test_reattach_interval_us);
    test_host.latency_us = 10_000;
    HeldTestLogger.log(.info, .default, "BEFORE ATTACH", .{});
    const reads = test_host.status_reads;
    test_host.set_reading(true);
    test_host.advance(150_000);
    try std.testing.expectEqual(1, test_host.packets_read);
    try std.testing.expectEqual(reads, test_host.status_reads);

    HeldTestLogger.start_hold();
    test_host.set_reading(false);
    test_host.latency_us = 0;
    test_host.advance(test_reattach_interval_us);
    HeldTestLogger.log(.info, .default, "AFTER ATTACH", .{});
    try std.testing.expectEqual(1, test_host.packet_count);
    try std.testing.expectEqual(1, test_host.packets_read);
    try std.testing.expectEqual(0, test_host.output().len);

    test_host.set_reading(true);
    HeldTestLogger.log(.info, .default, "REPLAY", .{});
    try expect_log_order(&.{ "BEFORE ATTACH\r\n", "AFTER ATTACH\r\n", "REPLAY\r\n" });
}

test "destructive reattach probes again after the controller discards a pending probe" {
    if (!host_test) return error.SkipZigTest;
    reset_held_test_logger();
    test_host.advance(test_reattach_interval_us);
    test_host.latency_us = 10_000;
    HeldTestLogger.log(.info, .default, "BEFORE RESET", .{});
    try std.testing.expect(test_host.full());

    const detached = Reenumeration.detach_and_reset();
    try std.testing.expect(!test_host.full());
    try std.testing.expectEqual(0, test_host.packets_read);
    test_host.set_reading(false);
    test_host.latency_us = 0;
    detached.attach();
    test_host.advance(test_reattach_interval_us);

    HeldTestLogger.log(.info, .default, "AFTER RESET", .{});
    try std.testing.expectEqual(1, test_host.packet_count);
    try std.testing.expect(!test_host.full());
    try std.testing.expectEqual(2, HeldTestLogger.hold.lines);
    try std.testing.expectEqual(0, HeldTestLogger.state.dropped_lines);
    try std.testing.expectEqual(0, test_host.output().len);

    test_host.set_reading(true);
    HeldTestLogger.log(.info, .default, "REOPENED", .{});
    try expect_log_order(&.{ "BEFORE RESET\r\n", "AFTER RESET\r\n", "REOPENED\r\n" });
    try std.testing.expectEqual(0, HeldTestLogger.state.dropped_lines);
}

fn run_host_frames(frames: usize) void {
    for (0..frames) |_| test_host.advance(1000);
}

fn test_deadline(ms: u64) Deadline {
    return time.deadline_from(tx_clock.get_time_since_boot(), .from_ms(ms));
}

test "held lines reach a reading host after a late port open with no further log call" {
    reset_held_test_logger();
    test_host.set_reading(false);
    init_interrupt();
    HeldTestLogger.log(.info, .default, "BOOT ONE", .{});
    HeldTestLogger.log(.info, .default, "BOOT TWO", .{});
    test_host.advance(4_000_000);
    HeldTestLogger.log(.info, .default, "LAST LINE", .{});
    try std.testing.expectEqual(4, test_host.handler_runs);
    try std.testing.expectEqual(0, test_host.packet_count);
    test_host.set_reading(true);
    run_host_frames(110);
    try expect_log_order(&.{ "BOOT ONE\r\n", "BOOT TWO\r\n", "LAST LINE\r\n" });
    try std.testing.expectEqual(reset, int_ena());
    try std.testing.expectEqual(.idle, std.meta.activeTag(HeldTestLogger.hold.phase));
}

test "a token latched before boot does not commit the boot probe" {
    for ([_]bool{ false, true }) |service_mode| {
        reset_held_test_logger();
        test_host.advance(1000);
        test_host.set_reading(false);
        try std.testing.expect(int_raw() & token != 0);
        if (service_mode) init_interrupt();
        HeldTestLogger.log(.info, .default, "NEEDS NEW TOKEN", .{});
        try std.testing.expectEqual(0, test_host.packet_count);
        test_host.set_reading(true);
        if (service_mode) run_host_frames(110) else try HeldTestLogger.flush(test_deadline(150));
        try expect_log_order(&.{"NEEDS NEW TOKEN\r\n"});
    }
}

test "the SOF tick ends settle and replays without a log call" {
    reset_held_test_logger();
    init_interrupt();
    HeldTestLogger.log(.info, .default, "SINGLE LINE", .{});
    run_host_frames(1);
    try std.testing.expectEqual(.settling, std.meta.activeTag(HeldTestLogger.hold.phase));
    try std.testing.expectEqual(0, int_raw() & sof);
    try std.testing.expectEqual(0, test_host.output().len);
    test_host.advance(98_000);
    try std.testing.expectEqual(0, test_host.output().len);
    run_host_frames(5);
    try expect_log_order(&.{"SINGLE LINE\r\n"});
}

test "flush delivers held lines without SOF and without a new line" {
    for ([_]bool{ false, true }) |service_mode| {
        reset_held_test_logger();
        test_host.frames = false;
        test_host.masked = service_mode;
        test_host.set_reading(false);
        if (service_mode) init_interrupt();
        HeldTestLogger.log(.info, .default, "FLUSH ME", .{});
        try std.testing.expectError(if (service_mode) error.Busy else error.Timeout, HeldTestLogger.flush(test_deadline(2)));
        try std.testing.expectEqual(1, HeldTestLogger.hold.lines);
        test_host.masked = false;
        test_host.set_reading(true);
        try HeldTestLogger.flush(test_deadline(150));
        try expect_log_order(&.{"FLUSH ME\r\n"});
        try std.testing.expectEqual(0, HeldTestLogger.hold.lines);
    }
}

test "a bus reset following a masked publication holds the next line until a fresh probe drains" {
    try reset_during_idle_send(true);
}

test "a bus reset during an IRQ send holds the next line until a fresh probe drains" {
    try reset_during_idle_send(false);
}

fn reset_during_idle_send(comptime masked: bool) !void {
    reset_held_test_logger();
    init_interrupt();
    HeldTestLogger.log(.info, .default, "BOOT", .{});
    run_host_frames(110);
    try std.testing.expect(HeldTestLogger.hold.phase == .idle);
    const Reset = struct {
        var irq_before: usize = undefined;
        var injected: bool = false;

        fn during_write() void {
            std.debug.assert(test_host.handler_runs == irq_before + 1);
            injected = true;
            test_host.set_reading(false);
            test_host.bus_reset();
        }
    };
    Reset.irq_before = test_host.handler_runs;
    Reset.injected = false;
    test_host.masked = masked;
    test_host.after_byte = &Reset.during_write;
    const bytes = test_host.byte_writes;
    const commits = test_host.wr_done_writes;
    HeldTestLogger.log(.info, .default, "TOUCHED", .{});
    if (masked) {
        try std.testing.expect(!Reset.injected);
        try std.testing.expectEqual(Reset.irq_before, test_host.handler_runs);
        test_host.masked = false;
        test_host.advance(0);
    }
    try std.testing.expect(Reset.injected);
    try std.testing.expectEqual(bytes + 1, test_host.byte_writes);
    try std.testing.expectEqual(commits, test_host.wr_done_writes);
    try std.testing.expectEqual(1, bus_reset.count);
    try std.testing.expectEqual(1, HeldTestLogger.state.dropped_lines);
    try std.testing.expectEqual(.probe, std.meta.activeTag(HeldTestLogger.hold.phase));
    test_host.masked = false;

    const packets = test_host.packet_count;
    HeldTestLogger.log(.info, .default, "AFTER RESET", .{});
    run_host_frames(250);
    try std.testing.expectEqual(packets, test_host.packet_count);
    test_host.set_reading(true);
    run_host_frames(120);
    try expect_log_order(&.{ "BOOT\r\n", "lost at most 1 lines", "AFTER RESET\r\n" });
}

test "a reset between the claim and the first byte sends nothing and keeps the line queued" {
    reset_held_test_logger();
    HeldTestLogger.log(.info, .default, "BOOT", .{});
    const Argument = struct {
        pub fn format(_: @This(), writer_: *std.Io.Writer) std.Io.Writer.Error!void {
            test_host.set_reading(false);
            test_host.bus_reset();
            try writer_.writeAll("FORMATTED ONCE");
        }
    };
    HeldTestLogger.log(.info, .default, "{f}", .{Argument{}});
    try std.testing.expectEqual(1, HeldTestLogger.hold.lines);
    try std.testing.expectEqual(0, HeldTestLogger.state.dropped_lines);
    test_host.set_reading(true);
    try HeldTestLogger.flush(test_deadline(150));
    try expect_log_order(&.{ "BOOT\r\n", "FORMATTED ONCE\r\n" });
}

test "a bus reset during draining counts the in-flight unit and keeps untouched lines" {
    reset_held_test_logger();
    test_host.set_reading(false);
    init_interrupt();
    HeldTestLogger.log(.info, .default, "IN FLIGHT", .{});
    HeldTestLogger.log(.info, .default, "UNTOUCHED", .{});
    test_host.set_reading(true);
    run_host_frames(50);
    test_host.latency_us = 1500;
    while (HeldTestLogger.irq_state.unit == null) {
        try std.testing.expect(test_host.clock_us() < 120_000);
        test_host.advance(1000);
    }
    test_host.set_reading(false);
    test_host.bus_reset();
    run_host_frames(1);
    try std.testing.expectEqual(.probe, std.meta.activeTag(HeldTestLogger.hold.phase));
    try HeldTestLogger.lock_tx(test_deadline(2));
    try std.testing.expectEqual(1, HeldTestLogger.hold.lines);
    try std.testing.expectEqual(1, HeldTestLogger.state.dropped_lines);
    HeldTestLogger.unlock_tx();
    test_host.set_reading(true);
    run_host_frames(120);
    try expect_log_order(&.{ "lost at most 1 lines", "UNTOUCHED\r\n" });
    try std.testing.expect(std.mem.indexOf(u8, test_host.output(), "IN FLIGHT") == null);
}

test "a drain latch after a reset is not evidence" {
    reset_held_test_logger();
    test_host.set_reading(false);
    init_interrupt();
    test_host.latency_us = 1000;
    HeldTestLogger.log(.info, .default, "NEEDS REPROBE", .{});
    test_host.set_reading(true);
    test_host.set_reading(false);
    try std.testing.expectEqual(.probe_pending, std.meta.activeTag(HeldTestLogger.hold.phase));

    // A drain IRQ is already pending. Inject the reset bit at the
    // dispatcher's readiness sample, after the peripheral frees the FIFO.
    test_host.masked = true;
    test_host.bus_reset();
    clear_interrupts(reset);
    try std.testing.expect(!tx_fifo_full());
    try std.testing.expect(int_raw() & empty != 0);
    const Latch = struct {
        fn after_sample() void {
            test_host.int_raw |= reset;
        }
    };
    test_host.after_status = &Latch.after_sample;
    const runs = test_host.handler_runs;
    test_host.masked = false;
    test_host.advance(0);
    try std.testing.expectEqual(runs + 1, test_host.handler_runs);
    try std.testing.expectEqual(.probe, std.meta.activeTag(HeldTestLogger.hold.phase));
    try std.testing.expectEqual(1, bus_reset.count);
    run_host_frames(110);
    try std.testing.expectEqual(0, test_host.output().len);
}

test "no logger interrupt stays enabled with the port closed once the blind retries are spent" {
    reset_held_test_logger();
    test_host.set_reading(false);
    fifo_flush();
    init_interrupt();
    HeldTestLogger.log(.info, .default, "WAITING", .{});
    run_host_frames(1510);
    try std.testing.expectEqual(2, test_host.recommits);
    try std.testing.expectEqual(reset | token, int_ena());
    const runs = test_host.handler_runs;
    run_host_frames(600);
    try std.testing.expectEqual(runs, test_host.handler_runs);
    HeldTestLogger.log(.info, .default, "FORCE RETRY", .{});
    try std.testing.expectEqual(3, test_host.recommits);
    try std.testing.expectEqual(.probe, std.meta.activeTag(HeldTestLogger.hold.phase));
    test_host.set_reading(true);
    run_host_frames(110);
    try expect_log_order(&.{ "WAITING\r\n", "FORCE RETRY\r\n" });
}

test "a line queued long after a reset commits at the first IN token" {
    reset_held_test_logger();
    test_host.set_reading(false);
    init_interrupt();
    test_host.bus_reset();
    run_host_frames(1100);
    try std.testing.expectEqual(1, bus_reset.count);
    try std.testing.expectEqual(reset, int_ena());
    HeldTestLogger.log(.info, .default, "AFTER IDLE", .{});
    try std.testing.expectEqual(reset | token, int_ena());
    test_host.set_reading(true);
    try std.testing.expectEqual(1, test_host.packet_count);
    run_host_frames(110);
    try expect_log_order(&.{"AFTER IDLE\r\n"});
}

test "each run clears the latches it reads before it samples" {
    reset_held_test_logger();
    test_host.latency_us = 1000;
    test_host.set_reading(false);
    init_interrupt();
    HeldTestLogger.log(.info, .default, "PROBE", .{});
    test_host.set_reading(true);
    test_host.set_reading(false);
    const Observe = struct {
        fn before_sample() void {
            std.debug.assert(int_raw() & (sof | empty | token) == 0);
        }
    };
    try std.testing.expectEqual(sof | empty | token, int_ena() & (sof | empty | token));
    test_host.int_raw |= sof | empty | token;
    test_host.after_status = &Observe.before_sample;
    test_host.advance(0);
    try std.testing.expectEqual(.probe_pending, std.meta.activeTag(HeldTestLogger.hold.phase));
    try std.testing.expectEqual(0, int_raw() & (sof | empty));
}

test "arming catches a drain before and after the clear" {
    const Drain = struct {
        fn after_clear(bits: u32) void {
            if (bits & empty == 0) return;
            test_host.after_clear = null;
            test_host.set_reading(true);
            test_host.advance(200);
        }
    };
    for ([_]bool{ false, true }) |after_clear| {
        reset_held_test_logger();
        test_host.latency_us = 100;
        if (after_clear) test_host.set_reading(false);
        HeldTestLogger.hold.boot = false;
        HeldTestLogger.hold.phase = .{ .probe_pending = .from_us(0) };
        fifo_flush();
        if (after_clear) {
            test_host.int_raw |= empty;
            test_host.after_clear = &Drain.after_clear;
        } else {
            test_host.advance(200);
            try std.testing.expect(int_raw() & empty != 0);
        }
        init_interrupt();
        try std.testing.expectEqual(.settling, std.meta.activeTag(HeldTestLogger.hold.phase));
        try std.testing.expectEqual(reset | sof, int_ena());
    }
}

fn start_pending(tx_pending: bool, stuck: bool, comptime line: []const u8) !void {
    reset_held_test_logger();
    test_host.frames = false;
    test_host.set_reading(false);
    init_interrupt();
    test_host.latency_us = 500;
    test_host.stall_commit = stuck;
    HeldTestLogger.log(.info, .default, line, .{});
    if (tx_pending) {
        try HeldTestLogger.lock_tx(test_deadline(1));
        HeldTestLogger.raw_flush();
        HeldTestLogger.unlock_tx();
    } else {
        test_host.int_raw |= token;
        test_host.advance(0);
    }
    const phase: std.meta.Tag(HeldTestLogger.HoldPhase) = if (tx_pending) .tx_pending else .probe_pending;
    try std.testing.expectEqual(phase, std.meta.activeTag(HeldTestLogger.hold.phase));
}

fn expect_late_free_wake(wake: u32) !void {
    for ([_]bool{ false, true }) |tx_pending| {
        try start_pending(tx_pending, false, "LATE FREE");
        const pending_phase = std.meta.activeTag(HeldTestLogger.hold.phase);
        test_host.tokens = false;
        test_host.latch_empty_on_drain = false;

        // EMPTY arrives before readiness rises. Deliver it exactly once.
        test_host.int_raw |= empty;
        test_host.advance(10);
        try std.testing.expectEqual(pending_phase, std.meta.activeTag(HeldTestLogger.hold.phase));
        try std.testing.expectEqual(0, int_raw() & (empty | sof | token));
        const runs = test_host.handler_runs;
        test_host.set_reading(true);
        test_host.advance(500);
        try std.testing.expectEqual(runs, test_host.handler_runs);
        try std.testing.expectEqual(0, int_raw() & (empty | sof | token));
        try std.testing.expectEqual(pending_phase, std.meta.activeTag(HeldTestLogger.hold.phase));
        try std.testing.expect(!tx_fifo_full());

        try std.testing.expect(int_ena() & wake != 0);
        if (wake == sof) {
            test_host.frames = true;
            run_host_frames(1);
        } else {
            test_host.tokens = true;
            test_host.advance(0);
        }
        try std.testing.expectEqual(runs + 1, test_host.handler_runs);
        try std.testing.expectEqual(.settling, std.meta.activeTag(HeldTestLogger.hold.phase));
        test_host.frames = true;
        run_host_frames(110);
        try expect_log_order(&.{"LATE FREE\r\n"});
    }
}

test "a late DATA_FREE rise is recovered by a token alone" {
    try expect_late_free_wake(token);
}

test "a late DATA_FREE rise is recovered by SOF alone" {
    try expect_late_free_wake(sof);
}

test "a token with the buffer full re-commits only after packet_timeout and once due" {
    reset_held_test_logger();
    test_host.set_reading(false);
    test_host.stall_commit = true;
    HeldTestLogger.log(.info, .default, "PENDING", .{});
    const start = tx_clock.get_time_since_boot();
    try std.testing.expect(HeldTestLogger.probe_commit(.{ .probe_pending = start }, .fresh, .no_deadline));
    const last = start.to_us();
    // The first token comes just as the retry becomes due.
    test_host.advance(last + probe_retry_interval.to_us() - test_host.clock_us());
    test_host.set_reading(true);
    test_host.masked = true;
    HeldTestLogger.log(.info, .default, "FIRST TOKEN", .{});
    try std.testing.expectEqual(0, test_host.recommits);
    const first = HeldTestLogger.hold.polled_at.?;
    test_host.advance(1000);
    HeldTestLogger.log(.info, .default, "LATER TOKEN", .{});
    try std.testing.expectEqual(first, HeldTestLogger.hold.polled_at.?);
    try std.testing.expectEqual(0, test_host.recommits);
    test_host.advance(1000);
    test_host.stall_commit = false;
    HeldTestLogger.log(.info, .default, "RETRY", .{});
    try std.testing.expectEqual(1, test_host.recommits);
}

test "a call-driven pass with full_since set commits at a latched token at once" {
    reset_held_test_logger();
    test_host.set_reading(false);
    test_host.stuck_at_boot = true;
    HeldTestLogger.log(.info, .default, "HELD", .{});
    test_host.advance(probe_retry_interval.to_us());
    test_host.set_reading(true);
    HeldTestLogger.log(.info, .default, "FRESH TOKEN", .{});
    try std.testing.expectEqual(0, test_host.recommits);
    try std.testing.expectEqual(3, test_host.packet_count);
    try expect_log_order(&.{ "HELD\r\n", "FRESH TOKEN\r\n" });
}

test "a blind re-commit in probe stays in probe and a free sample there is not evidence" {
    reset_held_test_logger();
    test_host.set_reading(false);
    fifo_flush();
    HeldTestLogger.log(.info, .default, "HELD", .{});
    const start = HeldTestLogger.hold.phase.probe.?;
    for (0..4) |_| {
        test_host.advance(100_000);
        try HeldTestLogger.lock_tx(test_deadline(1));
        HeldTestLogger.unlock_tx();
        try std.testing.expectEqual(start, HeldTestLogger.hold.phase.probe.?);
    }
    test_host.advance(100_000);
    HeldTestLogger.log(.info, .default, "RETRY", .{});
    try std.testing.expectEqual(1, test_host.recommits);
    try std.testing.expectEqual(.probe, std.meta.activeTag(HeldTestLogger.hold.phase));
    test_host.set_reading(true);
    test_host.set_reading(false);
    clear_interrupts(token);
    HeldTestLogger.log(.info, .default, "FREE", .{});
    try std.testing.expectEqual(.probe, std.meta.activeTag(HeldTestLogger.hold.phase));
    try std.testing.expectEqual(null, HeldTestLogger.hold.phase.probe);
    try std.testing.expectEqual(0, test_host.output().len);
}

test "a service replay stall re-holds and counts the in-flight unit" {
    reset_held_test_logger();
    init_interrupt();
    test_host.set_reading(false);
    HeldTestLogger.log(.info, .default, "STALLS", .{});
    HeldTestLogger.log(.info, .default, "NEXT", .{});
    test_host.stall_packet = 2;
    test_host.set_reading(true);
    run_host_frames(107);
    try std.testing.expectEqual(1, HeldTestLogger.state.dropped_lines);
    try std.testing.expectEqual(.tx_pending, std.meta.activeTag(HeldTestLogger.hold.phase));
    run_host_frames(120);
    try expect_log_order(&.{ "STALLS\r\n", "lost at most 1 lines", "NEXT\r\n" });
}

test "a call during service replay queues behind the replayed lines" {
    reset_held_test_logger();
    test_host.set_reading(false);
    init_interrupt();
    HeldTestLogger.log(.info, .default, "FIRST", .{});
    HeldTestLogger.log(.info, .default, "SECOND", .{});
    test_host.set_reading(true);
    run_host_frames(80);
    test_host.latency_us = 1500;
    while (HeldTestLogger.irq_state.unit == null) {
        try std.testing.expect(test_host.clock_us() < 120_000);
        test_host.advance(1000);
    }
    HeldTestLogger.log(.info, .default, "THIRD", .{});
    run_host_frames(20);
    try expect_log_order(&.{ "FIRST\r\n", "SECOND\r\n", "THIRD\r\n" });
}

test "lock_tx waits for the unit in flight and the body sends nothing until unlock" {
    reset_held_test_logger();
    test_host.set_reading(false);
    init_interrupt();
    HeldTestLogger.log(.info, .default, "IN FLIGHT", .{});
    HeldTestLogger.log(.info, .default, "BACKLOG", .{});
    test_host.set_reading(true);
    run_host_frames(80);
    test_host.latency_us = 1500;
    while (HeldTestLogger.irq_state.unit == null) {
        try std.testing.expect(test_host.clock_us() < 120_000);
        test_host.advance(1000);
    }
    try HeldTestLogger.lock_tx(test_deadline(5));
    try expect_log_order(&.{"IN FLIGHT\r\n"});
    try std.testing.expect(null == HeldTestLogger.irq_state.unit);
    try std.testing.expect(HeldTestLogger.irq_state.raw_granted);
    try std.testing.expect(std.mem.indexOf(u8, test_host.output(), "BACKLOG") == null);
    HeldTestLogger.unlock_tx();
    run_host_frames(10);
    try expect_log_order(&.{"BACKLOG\r\n"});
}

test "flush timing out mid-unit leaves it to service or counts it in call-driven mode" {
    for ([_]bool{ false, true }) |service_mode| {
        reset_held_test_logger();
        test_host.set_reading(false);
        test_host.frames = false;
        if (service_mode) init_interrupt();
        const field: [80]u8 = @splat('f');
        HeldTestLogger.log(.info, .default, "FLUSH STARTED {s}", .{&field});
        test_host.set_reading(true);
        test_host.stall_packet = 2;
        if (service_mode) {
            test_host.frames = true;
            while (HeldTestLogger.irq_state.unit == null) {
                try std.testing.expect(test_host.clock_us() < 120_000);
                run_host_frames(1);
            }
            test_host.frames = false;
            // Expire before the packet's own stall deadline. A longer
            // waiter now drives the stall even with SOF disabled.
            const early = time.deadline_from(HeldTestLogger.irq_state.unit.?.commit_time, .from_ms(1));
            try std.testing.expectError(error.Timeout, HeldTestLogger.flush(early));
        } else {
            try std.testing.expectError(error.Timeout, HeldTestLogger.flush(test_deadline(102)));
        }
        if (service_mode) {
            try std.testing.expectEqual(.draining, std.meta.activeTag(HeldTestLogger.hold.phase));
            try std.testing.expect(HeldTestLogger.irq_state.unit != null);
            try std.testing.expectEqual(0, HeldTestLogger.state.dropped_lines);
            // The EMPTY latch resumes the existing cursor with no SOF,
            // additional log or second flush.
            test_host.advance(10_000);
            try expect_log_order(&.{"FLUSH STARTED " ++ field ++ "\r\n"});
            try std.testing.expectEqual(0, HeldTestLogger.hold.lines);
            try std.testing.expectEqual(.idle, std.meta.activeTag(HeldTestLogger.hold.phase));
        } else {
            try std.testing.expectEqual(.tx_pending, std.meta.activeTag(HeldTestLogger.hold.phase));
            try std.testing.expectEqual(1, HeldTestLogger.state.dropped_lines);
        }
    }
}

test "init_interrupt adopts the boot hold's queue and phase" {
    for ([_]bool{ false, true }) |settling| {
        reset_held_test_logger();
        test_host.latency_us = 10_000;
        HeldTestLogger.log(.info, .default, "BEFORE INIT", .{});
        try std.testing.expectEqual(.probe_pending, std.meta.activeTag(HeldTestLogger.hold.phase));
        if (settling) {
            test_host.advance(10_000);
            test_host.masked = true;
            HeldTestLogger.log(.info, .default, "ALREADY SETTLING", .{});
            test_host.masked = false;
            try std.testing.expectEqual(.settling, std.meta.activeTag(HeldTestLogger.hold.phase));
        }
        const initial = HeldTestLogger.hold.phase;
        try std.testing.expectEqual(0, int_ena());
        init_interrupt();
        try std.testing.expectEqual(initial, HeldTestLogger.hold.phase);
        if (settling) {
            try std.testing.expectEqual(reset | sof, int_ena());
        } else {
            try std.testing.expect(int_ena() & empty != 0);
        }
        test_host.latency_us = 0;
        run_host_frames(125);
        try expect_log_order(&.{"BEFORE INIT\r\n"});
        if (settling) try expect_log_order(&.{"ALREADY SETTLING\r\n"});
    }
}

test "finish waits the full hold after a drop" {
    reset_held_test_logger();
    var connection = try Disconnect.begin(.{}, false);
    try std.testing.expect(test_host.pads_enabled);
    connection.drop_pads();
    try std.testing.expect(!test_host.pads_enabled);
    const start = test_host.clock_us();
    try std.testing.expectEqual(null, connection.finish(true));
    try std.testing.expect(test_host.clock_us() - start >= 10_000);
    try std.testing.expect(test_host.pads_enabled);
}

test "finish leaves pads off and skips all waits on a bad clock" {
    reset_held_test_logger();
    const application_bits = sof | (1 << 2);
    set_int_ena(application_bits);
    var connection = try Disconnect.begin(.{}, false);
    connection.drop_pads();
    const start = test_host.clock_us();
    try std.testing.expectEqual(null, connection.finish(false));
    try std.testing.expectEqual(start, test_host.clock_us());
    try std.testing.expect(!test_host.pads_enabled);
    try std.testing.expectEqual(application_bits, int_ena());
}

test "Disconnect with the pads disabled leaves INT_ENA untouched" {
    reset_held_test_logger();
    test_host.pads_enabled = false;
    const application_bit: u32 = 1 << 2;
    set_int_ena(application_bit);
    var disconnected = try Disconnect.begin(.{}, true);
    disconnected.drop_pads();
    try std.testing.expectEqual(null, disconnected.finish(true));
    try std.testing.expectEqual(application_bit, int_ena());
}

test "Disconnect counts a reset the logger folded as pending" {
    reset_held_test_logger();
    test_host.bus_reset();
    fold_bus_reset();
    try std.testing.expectEqual(0, int_raw() & reset);
    var disconnected = try Disconnect.begin(.{}, true);
    disconnected.drop_pads();
    try std.testing.expect(disconnected.host_attached);
    test_host.bus_reset_at_us = test_host.clock_us() + 20_000;
    try std.testing.expectEqual(true, disconnected.finish(true).?);
    try std.testing.expectEqual(2, bus_reset.count);
}

test "reconnect refuses a live radio under its own mask and touches nothing" {
    reset_held_test_logger();
    const application_bit: u32 = 1 << 2;
    set_int_ena(application_bit);
    test_host.radio_active = true;
    try std.testing.expectError(error.RadioActive, reconnect(.{}));
    try std.testing.expectEqual(true, test_host.radio_checked_masked.?);
    try std.testing.expect(test_host.pads_enabled);
    try std.testing.expectEqual(application_bit, int_ena());
    try std.testing.expect(!test_host.globally_masked());
    // Once the radio is released, the same call detaches and reattaches.
    test_host.radio_active = false;
    test_host.radio_checked_masked = null;
    test_host.bus_reset();
    test_host.bus_reset_at_us = test_host.clock_us() + 11_000;
    try std.testing.expectEqual(true, (try reconnect(.{})).?);
    try std.testing.expectEqual(true, test_host.radio_checked_masked.?);
    try std.testing.expectEqual(application_bit, int_ena());
}

test "Disconnect.begin refuses a live radio under the caller's mask" {
    reset_held_test_logger();
    const application_bit: u32 = 1 << 2;
    set_int_ena(application_bit);
    test_host.masked = true;
    defer test_host.masked = false;
    test_host.radio_active = true;
    try std.testing.expectError(error.RadioActive, Disconnect.begin(.{}, true));
    try std.testing.expectEqual(true, test_host.radio_checked_masked.?);
    try std.testing.expect(test_host.pads_enabled);
    try std.testing.expectEqual(application_bit, int_ena());
}

test "a radio start due during a held reconnect runs only after its waits" {
    reset_held_test_logger();
    const Start = struct {
        var pads_at_start: ?bool = null;

        fn run() void {
            pads_at_start = test_host.pads_enabled;
            test_host.radio_active = true;
        }
    };
    Start.pads_at_start = null;
    test_host.bus_reset();
    const due = test_host.clock_us() + 1;
    test_host.preemption = .{ .at_us = due, .run = &Start.run };
    test_host.bus_reset_at_us = test_host.clock_us() + 11_000;
    try std.testing.expectEqual(true, (try reconnect(.{})).?);
    // The start fell due inside the masked waits and did not run there.
    try std.testing.expect(test_host.clock_us() > due);
    try std.testing.expectEqual(null, Start.pads_at_start);
    test_host.advance(0);
    try std.testing.expectEqual(true, Start.pads_at_start.?);
    try std.testing.expectError(error.RadioActive, reconnect(.{}));
}

test "a reset at final loss report drain keeps its count owed" {
    const Reset = struct {
        fn after_drain() void {
            if (std.mem.indexOf(u8, test_host.output(), "lost at most 3 lines since last confirmed report]\r\n") == null)
                return;
            test_host.after_drain = null;
            test_host.after_status = &on_free_sample;
        }

        fn on_free_sample() void {
            test_host.set_reading(false);
            test_host.bus_reset();
        }
    };
    for ([_]bool{ false, true }) |service_mode| {
        reset_held_test_logger();
        if (service_mode) init_interrupt();
        HeldTestLogger.log(.info, .default, "BOOT", .{});
        if (service_mode) run_host_frames(110);
        HeldTestLogger.state.dropped_lines = 3;
        test_host.after_drain = &Reset.after_drain;
        if (service_mode) {
            // Release an idle claim to schedule the report in the handler.
            try HeldTestLogger.lock_tx(test_deadline(2));
            HeldTestLogger.unlock_tx();
            run_host_frames(10);
        } else {
            HeldTestLogger.log(.info, .default, "QUEUED", .{});
            try std.testing.expectEqual(1, HeldTestLogger.hold.lines);
        }
        try expect_log_order(&.{ "BOOT\r\n", "lost at most 3 lines since last confirmed report]\r\n" });
        try std.testing.expectEqual(null, test_host.after_drain);
        try std.testing.expectEqual(1, bus_reset.count);
        try std.testing.expectEqual(3, HeldTestLogger.state.dropped_lines);
        try std.testing.expectEqual(.probe, std.meta.activeTag(HeldTestLogger.hold.phase));

        test_host.set_reading(true);
        if (service_mode) run_host_frames(120) else try HeldTestLogger.flush(test_deadline(150));
        try std.testing.expectEqual(2, std.mem.count(u8, test_host.output(), "lost at most 3 lines"));
        try std.testing.expectEqual(0, HeldTestLogger.state.dropped_lines);
    }
}

test "a reset while a queueing claimant holds the claim counts the in-flight unit before release" {
    reset_held_test_logger();
    test_host.set_reading(false);
    init_interrupt();
    HeldTestLogger.log(.info, .default, "IN FLIGHT", .{});
    test_host.set_reading(true);
    run_host_frames(80);
    test_host.latency_us = 1500;
    while (HeldTestLogger.irq_state.unit == null) {
        try std.testing.expect(test_host.clock_us() < 120_000);
        test_host.advance(1000);
    }
    const Argument = struct {
        pub fn format(_: @This(), out: *std.Io.Writer) std.Io.Writer.Error!void {
            test_host.set_reading(false);
            test_host.bus_reset();
            test_host.advance(10);
            try out.writeAll("QUEUED WHILE RESET");
        }
    };
    HeldTestLogger.log(.info, .default, "{f}", .{Argument{}});
    try std.testing.expectEqual(1, HeldTestLogger.hold.lines);
    try std.testing.expectEqual(1, HeldTestLogger.state.dropped_lines);
    try std.testing.expectEqual(.probe, std.meta.activeTag(HeldTestLogger.hold.phase));
    test_host.set_reading(true);
    run_host_frames(115);
    try expect_log_order(&.{ "lost at most 1 lines", "QUEUED WHILE RESET\r\n" });
}

test "a reset latched during a probe poll or settle wait is folded before the claim" {
    for ([_]u64{ 500, 10_000 }) |reset_at| {
        reset_held_test_logger();
        test_host.latency_us = 1000;
        const DisconnectHost = struct {
            fn run() void {
                test_host.set_reading(false);
                test_host.bus_reset();
            }
        };
        test_host.preemption = .{ .at_us = reset_at, .run = &DisconnectHost.run };
        HeldTestLogger.log(.info, .default, "WAITED", .{});
        try std.testing.expectEqual(1, bus_reset.count);
        try std.testing.expectEqual(0, test_host.output().len);
        try std.testing.expectEqual(1, HeldTestLogger.hold.lines);
        try std.testing.expectEqual(.probe, std.meta.activeTag(HeldTestLogger.hold.phase));
        test_host.set_reading(true);
        try HeldTestLogger.flush(test_deadline(150));
        try expect_log_order(&.{"WAITED\r\n"});
    }
}

test "an old reset folded by an unmasked call-driven log commits only after an IN token" {
    reset_held_test_logger();
    HeldTestLogger.log(.info, .default, "BOOT", .{});
    const packets = test_host.packet_count;
    test_host.advance(1000);
    test_host.set_reading(false);
    test_host.bus_reset();
    HeldTestLogger.log(.info, .default, "AFTER RESET", .{});
    try std.testing.expectEqual(packets, test_host.packet_count);
    try std.testing.expectEqual(.probe, std.meta.activeTag(HeldTestLogger.hold.phase));
    test_host.set_reading(true);
    HeldTestLogger.log(.info, .default, "OPEN", .{});
    try expect_log_order(&.{ "BOOT\r\n", "AFTER RESET\r\n", "OPEN\r\n" });
}

test "public raw TX without lock_tx rejects the caller" {
    const root = @import("root");
    if (!@hasDecl(root, "stop_panic_runner")) return error.SkipZigTest;
    reset_held_test_logger();
    try std.testing.expect(logger.hold_enabled);
    reset_test_logger();
    const scenario = if (std.mem.startsWith(u8, root.scenario, "service-")) scenario: {
        init_interrupt();
        break :scenario root.scenario["service-".len..];
    } else root.scenario;
    if (std.mem.eql(u8, scenario, "byte")) {
        tx_fifo_write('x');
    } else if (std.mem.eql(u8, scenario, "flush")) {
        tx_fifo_flush();
    } else if (std.mem.eql(u8, scenario, "writer-drain")) {
        var raw: Writer = .init(&.{});
        try raw.interface.writeAll("x");
    } else if (std.mem.eql(u8, scenario, "writer-flush")) {
        var storage: [64]u8 = undefined;
        var raw: Writer = .init(&storage);
        try raw.interface.writeAll("x");
        try raw.interface.flush();
    } else if (std.mem.eql(u8, scenario, "writer-zlp")) {
        var raw: Writer = .init(&.{});
        const packet: [64]u8 = @splat('x');
        try lock_tx(test_deadline(10));
        try raw.interface.writeAll(&packet);
        unlock_tx();
        try std.testing.expect(raw.zlp_deadline != null);
        try raw.interface.flush();
    } else return error.UnknownScenario;
}

test "interrupt activation rejects a live call-driven transfer" {
    const root = @import("root");
    if (!@hasDecl(root, "stop_panic_runner")) return error.SkipZigTest;
    reset_test_logger();
    if (std.mem.eql(u8, root.scenario, "claimed")) {
        try lock_tx(test_deadline(1));
    } else if (std.mem.eql(u8, root.scenario, "inflight")) {
        logger.hold.inflight = .{
            .guard = .{ .count = bus_reset.count },
            .commit_time = tx_clock.get_time_since_boot(),
            .report_count = 0,
        };
    } else if (std.mem.eql(u8, root.scenario, "disconnect")) {
        test_host.masked = true;
        set_int_ena(sof);
        var disconnected = try Disconnect.begin(.{}, true);
        disconnected.drop_pads();
        try std.testing.expect(!test_host.pads_enabled);
        try std.testing.expectEqual(0, int_ena());
        init_interrupt();
        _ = disconnected.finish(true);
        return error.ActivationDidNotRejectDetach;
    } else if (std.mem.eql(u8, root.scenario, "probe-wait") or std.mem.eql(u8, root.scenario, "settle-wait")) {
        const Preempt = struct {
            fn activate() void {
                if (logger.state.busy or logger.hold.inflight != null) return;
                init_interrupt();
            }
        };
        test_host.set_reading(false);
        if (std.mem.eql(u8, root.scenario, "settle-wait")) {
            logger.hold.boot = false;
            logger.hold.phase = .{ .settling = .from_us(1000) };
        }
        test_host.preemption = .{ .at_us = 20, .run = &Preempt.activate };
        logger.log(.info, .default, "UNCLAIMED HOLD WAIT", .{});
        return error.ActivationDidNotRejectHoldWait;
    } else return error.UnknownScenario;
    init_interrupt();
}

test "public raw TX honors the claim and rejects a nested blocking write" {
    if (!@hasDecl(@import("root"), "stop_panic_runner")) return error.SkipZigTest;
    reset_held_test_logger();
    try std.testing.expect(logger.hold_enabled);
    logger.log(.info, .default, "LOGGER SEND", .{});
    try lock_tx(test_deadline(5));
    try std.testing.expectError(error.Busy, write_blocking("nested", test_deadline(1)));
    tx_fifo_write('r');
    tx_fifo_flush();
    unlock_tx();
    try std.testing.expectEqual(3, try write_blocking("raw", test_deadline(5)));
    try expect_log_order(&.{ "LOGGER SEND\r\n", "rraw" });
}

test "a stale SOF latch does not tick at enable" {
    reset_held_test_logger();
    test_host.set_reading(false);
    HeldTestLogger.log(.info, .default, "AFTER REAL SOF", .{});
    test_host.advance(1000 - test_host.clock_us() % 1000);
    HeldTestLogger.hold.phase = .{ .settling = .from_us(test_host.clock_us() + 100) };
    test_host.int_raw |= sof;
    init_interrupt();
    try std.testing.expectEqual(.settling, std.meta.activeTag(HeldTestLogger.hold.phase));
    try std.testing.expectEqual(reset | sof, int_ena());
    try std.testing.expectEqual(0, int_raw() & sof);
    try std.testing.expectEqual(1, test_host.handler_runs);
    test_host.set_reading(true);
    test_host.advance(999 - test_host.clock_us() % 1000);
    try std.testing.expectEqual(.settling, std.meta.activeTag(HeldTestLogger.hold.phase));
    try std.testing.expectEqual(0, test_host.output().len);
    try std.testing.expectEqual(1, test_host.handler_runs);

    test_host.advance(1);
    try expect_log_order(&.{"AFTER REAL SOF\r\n"});
    try std.testing.expectEqual(.idle, std.meta.activeTag(HeldTestLogger.hold.phase));
}

test "a reset between the writer timeout and its caller preserves probe" {
    const Reset = struct {
        fn apply() void {
            test_host.bus_reset();
            fold_bus_reset();
        }
    };
    reset_held_test_logger();
    HeldTestLogger.log(.info, .default, "BOOT", .{});
    test_host.set_reading(false);
    test_host.after_recommit = &Reset.apply;
    const oversized: [300]u8 = @splat('x');
    HeldTestLogger.log(.info, .default, "STALE WRITER {s}", .{&oversized});
    try std.testing.expectEqual(null, test_host.after_recommit);
    try std.testing.expectEqual(1, bus_reset.count);
    try std.testing.expectEqual(.probe, std.meta.activeTag(HeldTestLogger.hold.phase));
    try std.testing.expectEqual(1, test_host.recommits);
}

test "a reset makes a zero-size stalled logger try the next line" {
    reset_test_logger();
    test_host.set_reading(false);
    logger.log(.info, .default, "MISSING", .{});
    try std.testing.expect(logger.state.host_stalled);
    test_host.bus_reset();
    test_host.set_reading(true);
    logger.log(.info, .default, "AFTER RESET", .{});
    try expect_log_order(&.{ "lost at most 1 lines", "AFTER RESET\r\n" });
    try std.testing.expectEqual(0, int_ena());
    try std.testing.expectEqual(1, bus_reset.count);
}

test "wait_for_host and Attachment use the folded reset count" {
    reset_held_test_logger();
    test_host.frames = false;
    test_host.set_reading(false);
    var attachment: Attachment = .{};
    test_host.bus_reset();
    fold_bus_reset();
    try std.testing.expect(wait_for_host(.from_ms(1), &attachment));
    try std.testing.expect(int_raw() & reset == 0);
    try std.testing.expect(attachment.reset_seen);

    const options: ReattachOptions = .{ .attachment = &attachment, .bus_reset_timeout = .from_ms(1) };
    var disconnected = try Disconnect.begin(options, true);
    disconnected.drop_pads();
    test_host.bus_reset_at_us = test_host.clock_us() + 10_500;
    try std.testing.expectEqual(true, disconnected.finish(true).?);
    try std.testing.expectEqual(2, bus_reset.count);
    try std.testing.expect(wait_for_host(.from_ms(1), null));

    // The next detach marks the earlier reset. Without a new one its wait
    // times out, and the attachment history no longer counts the host.
    try std.testing.expectEqual(false, (try reconnect(options)).?);
    try std.testing.expect(!attachment.reset_seen);
    try std.testing.expect(!wait_for_host(.from_ms(1), &attachment));
    const absent = try Disconnect.begin(options, true);
    try std.testing.expect(!absent.host_attached);
    _ = absent.finish(true);
}

test "pending phases disable SOF after the closed-port blind retries" {
    for ([_]bool{ false, true }) |tx_pending| {
        reset_held_test_logger();
        test_host.set_reading(false);
        init_interrupt();
        HeldTestLogger.log(.info, .default, "WAITING", .{});
        if (tx_pending) {
            test_host.set_reading(true);
            run_host_frames(110);
            test_host.set_reading(false);
            HeldTestLogger.log(.info, .default, "STALLED", .{});
            HeldTestLogger.log(.info, .default, "LATER", .{});
            run_host_frames(3);
        } else {
            test_host.latency_us = 10_000;
            test_host.set_reading(true);
            test_host.set_reading(false);
        }
        const phase: std.meta.Tag(HeldTestLogger.HoldPhase) = if (tx_pending) .tx_pending else .probe_pending;
        try std.testing.expectEqual(phase, std.meta.activeTag(HeldTestLogger.hold.phase));
        try std.testing.expect(int_ena() & sof != 0);
        const retries = test_host.recommits;
        run_host_frames(1010);
        try std.testing.expectEqual(retries + blind_retry_limit, test_host.recommits);
        try std.testing.expectEqual(phase, std.meta.activeTag(HeldTestLogger.hold.phase));
        try std.testing.expectEqual(reset | token | empty, int_ena());
        const runs = test_host.handler_runs;
        run_host_frames(600);
        try std.testing.expectEqual(runs, test_host.handler_runs);

        test_host.latency_us = 0;
        test_host.set_reading(true);
        run_host_frames(120);
        if (tx_pending) try expect_log_order(&.{ "lost at most 1 lines", "LATER\r\n" }) else try expect_log_order(&.{"WAITING\r\n"});
        try std.testing.expectEqual(reset, int_ena());
    }
}

test "call-driven recovery discards the pre-commit token" {
    const Token = struct {
        fn after_commit() void {
            test_host.int_raw |= token;
        }
    };
    reset_held_test_logger();
    HeldTestLogger.log(.info, .default, "BOOT", .{});
    test_host.set_reading(false);
    test_host.after_commit = &Token.after_commit;
    HeldTestLogger.log(.info, .default, "STALLED", .{});
    try std.testing.expectEqual(.tx_pending, std.meta.activeTag(HeldTestLogger.hold.phase));
    try std.testing.expectEqual(null, test_host.after_commit);
    try std.testing.expectEqual(1, test_host.recommits);
    try std.testing.expectEqual(0, test_host.last_recommit_raw & token);
    try std.testing.expectEqual(1, HeldTestLogger.state.dropped_lines);
}

test "log packet commits discard tokens latched during staging" {
    const Token = struct {
        var at_commit: u32 = 0;
        fn during_staging() void {
            test_host.int_raw |= token;
        }
        fn after_commit() void {
            at_commit = int_raw();
        }
    };
    for ([_]usize{ 63, 64 }) |len| {
        reset_held_test_logger();
        HeldTestLogger.log(.info, .default, "BOOT", .{});
        const prefix_len = "[0.000000] info: ".len;
        const line: [64]u8 = @splat('x');
        Token.at_commit = token;
        test_host.after_byte = &Token.during_staging;
        test_host.after_commit = &Token.after_commit;
        HeldTestLogger.log(.info, .default, "{s}", .{line[0 .. len - prefix_len - 2]});
        try std.testing.expectEqual(null, test_host.after_commit);
        try std.testing.expectEqual(0, Token.at_commit & token);
        try std.testing.expectEqual(len, test_host.packet_lengths()[2]);
    }
}

test "foreground clears the pending token before sampling readiness" {
    const Drain = struct {
        var reads_before: usize = 0;

        fn on_clear(bits: u32) void {
            if (bits & token == 0) return;
            std.debug.assert(test_host.status_reads == reads_before);
            test_host.after_clear = null;
            test_host.advance(10_000);
            test_host.latency_us = 0;
        }
    };
    for ([_]bool{ false, true }) |tx_pending| {
        reset_held_test_logger();
        if (tx_pending) HeldTestLogger.log(.info, .default, "BOOT", .{});
        test_host.latency_us = 10_000;
        HeldTestLogger.log(.info, .default, "PENDING", .{});
        const phase: std.meta.Tag(HeldTestLogger.HoldPhase) = if (tx_pending) .tx_pending else .probe_pending;
        try std.testing.expectEqual(phase, std.meta.activeTag(HeldTestLogger.hold.phase));
        try std.testing.expect(int_raw() & token != 0);
        Drain.reads_before = test_host.status_reads;
        test_host.after_clear = &Drain.on_clear;
        HeldTestLogger.log(.info, .default, "DRAIN ON CLEAR", .{});
        try std.testing.expectEqual(null, test_host.after_clear);
        try expect_log_order(&.{ "PENDING\r\n", "DRAIN ON CLEAR\r\n" });
        try std.testing.expectEqual(.inactive, std.meta.activeTag(HeldTestLogger.hold.phase));
    }
}

test "last call-driven retry observes drain and folds a reset before replay" {
    const Reset = struct {
        fn on_drain() void {
            test_host.after_drain = null;
            test_host.after_status = &after_sample;
        }
        fn after_sample() void {
            test_host.set_reading(false);
            test_host.bus_reset();
        }
    };
    for ([_]bool{ false, true }) |reset_at_sample| {
        reset_held_test_logger();
        HeldTestLogger.log(.info, .default, "BOOT", .{});
        test_host.stall_commit = true;
        HeldTestLogger.log(.info, .default, "STALLED", .{});
        HeldTestLogger.log(.info, .default, "BACKLOG", .{});
        try std.testing.expectEqual(.tx_pending, std.meta.activeTag(HeldTestLogger.hold.phase));
        try std.testing.expect(HeldTestLogger.hold.polled_at != null);
        test_host.advance(probe_retry_interval.to_us());
        test_host.stall_commit = false;
        if (reset_at_sample) test_host.after_drain = &Reset.on_drain;
        const recommits_before = test_host.recommits;
        HeldTestLogger.log(.info, .default, "LAST CALL", .{});
        try std.testing.expectEqual(recommits_before + 1, test_host.recommits);
        if (reset_at_sample) {
            try std.testing.expectEqual(1, bus_reset.count);
            try std.testing.expectEqual(.probe, std.meta.activeTag(HeldTestLogger.hold.phase));
            try std.testing.expect(std.mem.indexOf(u8, test_host.output(), "BACKLOG") == null);
            try std.testing.expectEqual(2, HeldTestLogger.hold.lines);
        } else {
            try expect_log_order(&.{ "BACKLOG\r\n", "LAST CALL\r\n" });
            try std.testing.expectEqual(0, HeldTestLogger.hold.lines);
        }
    }
}

test "confirmed replay loss reports retain the queued sequence identity" {
    const Trace = struct {
        var pending_ids: u8 = 0;
        var report_ids: u8 = 0;
        var confirmed_ids: u8 = 0;

        fn sequence(comptime scope: @EnumLiteral(), args: anytype) u8 {
            return if (scope == .numbered) @intCast(args[0]) else 0;
        }

        fn drop(id: u8) void {
            std.debug.assert(test_host.globally_masked());
            if (id != 0) pending_ids |= @as(u8, 1) << @as(u3, @intCast(id - 1));
        }

        fn begin_report() void {
            std.debug.assert(test_host.globally_masked());
            report_ids = pending_ids;
        }

        fn confirm_report() void {
            std.debug.assert(test_host.globally_masked());
            confirmed_ids |= report_ids;
            pending_ids &= ~report_ids;
        }
    };
    const TracedLogger = Logger(256, Trace);
    for ([_]bool{ false, true }) |service_mode| {
        reset_held_test_logger();
        TracedLogger.state = .{};
        TracedLogger.hold = .{};
        TracedLogger.irq_state = .{};
        TracedLogger.requests = .{};
        TracedLogger.body_hold_mark = 0;
        TracedLogger.body_release_mark = 0;
        TracedLogger.body_had_grant = false;
        TracedLogger.body_active = false;
        TracedLogger.service_active = false;
        Trace.pending_ids = 0;
        Trace.report_ids = 0;
        Trace.confirmed_ids = 0;
        test_host.set_reading(false);
        if (service_mode) {
            test_host.handler = &struct {
                fn handler() void {
                    dispatch_service_interrupt(TracedLogger);
                }
            }.handler;
            TracedLogger.activate_service();
        }
        TracedLogger.log(.info, .numbered, "NUMBER {d}", .{@as(u8, 1)});
        TracedLogger.log(.info, .numbered, "NUMBER {d}", .{@as(u8, 2)});
        const oversized: [300]u8 = @splat('x');
        TracedLogger.log(.info, .numbered, "NUMBER {d} {s}", .{ @as(u8, 3), &oversized });
        try std.testing.expectEqual(0b100, Trace.pending_ids);
        try std.testing.expectEqual(0, Trace.confirmed_ids);

        // The report covers the overflow. The first queued packet then stalls
        // and is counted under its stored identity, independent of the caller.
        test_host.stall_packet = 4; // probe, two loss-report packets, first line
        test_host.set_reading(true);
        if (service_mode) {
            run_host_frames(110);
            try std.testing.expectEqual(0b001, Trace.pending_ids);
            run_host_frames(120);
        } else {
            try std.testing.expectError(error.Timeout, TracedLogger.flush(test_deadline(104)));
            try std.testing.expectEqual(0b001, Trace.pending_ids);
            test_host.advance(10_000);
            try TracedLogger.flush(test_deadline(150));
        }
        try std.testing.expectEqual(0b101, Trace.confirmed_ids);
        try std.testing.expectEqual(0, Trace.pending_ids);
        try expect_log_order(&.{ "lost at most 1 lines", "NUMBER 1\r\n", "lost at most 1 lines", "NUMBER 2\r\n" });

        if (service_mode) {
            // Model a producer publishing a loss after the body sampled its
            // report count but before it stages the first report packet.
            test_host.handler = null;
            TracedLogger.producer_publish(4, 0, 0, true, false);
            var sample: TracedLogger.ServiceSample = undefined;
            TracedLogger.sample_service(&sample);
            TracedLogger.producer_publish(5, 0, 0, true, false);
            try std.testing.expectEqual(1, sample.losses);
            for (0..2) |_| {
                try TracedLogger.service_send_packet(.service, service_now(), sample.losses, .no_deadline);
                test_host.advance(1_000);
                if (TracedLogger.irq_state.unit.?.final) break;
            }
            try std.testing.expect(TracedLogger.irq_state.unit.?.final);
            TracedLogger.service_retire(true);
            try std.testing.expectEqual(0b01101, Trace.confirmed_ids);
            try std.testing.expectEqual(0b10000, Trace.pending_ids);
            try std.testing.expectEqual(1, TracedLogger.state.dropped_lines);
        }
    }
}

fn ready_service() !void {
    init_interrupt();
    HeldTestLogger.log(.info, .default, "BOOT", .{});
    run_host_frames(110);
    try expect_log_order(&.{"BOOT\r\n"});
    try std.testing.expectEqual(.idle, std.meta.activeTag(HeldTestLogger.hold.phase));
}

test "flush with nothing owed in probe" {
    reset_held_test_logger();
    test_host.set_reading(false);
    init_interrupt();
    for ([_]bool{ false, true }) |masked| {
        test_host.masked = masked;
        const runs = test_host.handler_runs;
        const samples = test_host.status_reads;
        try HeldTestLogger.flush(test_deadline(0));
        try std.testing.expectEqual(runs, test_host.handler_runs);
        try std.testing.expectEqual(samples, test_host.status_reads);
        try std.testing.expect(!test_host.pended);
        if (masked) {
            try std.testing.expectError(error.Busy, HeldTestLogger.lock_tx(test_deadline(0)));
        } else {
            try HeldTestLogger.lock_tx(test_deadline(0));
            try HeldTestLogger.flush(test_deadline(0));
            HeldTestLogger.unlock_tx();
        }
    }
    try std.testing.expectEqual(0, test_host.packet_count);
    try std.testing.expectEqual(.probe, std.meta.activeTag(HeldTestLogger.hold.phase));
}

test "the probe commits at the first IN token after the hold starts" {
    reset_held_test_logger();
    test_host.set_reading(false);
    init_interrupt();
    HeldTestLogger.log(.info, .default, "FIRST POLL", .{});
    try std.testing.expectEqual(0, test_host.packet_count);
    test_host.latency_us = 500;
    test_host.set_reading(true);
    try std.testing.expectEqual(1, test_host.packet_count);
    try std.testing.expectEqual(.probe_pending, std.meta.activeTag(HeldTestLogger.hold.phase));
    run_host_frames(110);
    try expect_log_order(&.{"FIRST POLL\r\n"});
}

test "a pend from a masked producer runs the body once interrupts are restored" {
    reset_held_test_logger();
    test_host.set_reading(false);
    init_interrupt();
    const runs = test_host.handler_runs;
    test_host.masked = true;
    HeldTestLogger.log(.info, .default, "MASKED PRODUCER", .{});
    try std.testing.expect(test_host.pended);
    try std.testing.expectEqual(reset, int_ena());
    try std.testing.expectEqual(0, test_host.int_raw & test_host.int_ena);
    try std.testing.expectEqual(runs, test_host.handler_runs);
    test_host.masked = false;
    test_host.advance(0);
    try std.testing.expectEqual(runs + 1, test_host.handler_runs);
    try std.testing.expectEqual(runs + 1, test_host.handler_service_runs);
    try std.testing.expectEqual(reset | token, int_ena());
    test_host.set_reading(true);
    run_host_frames(110);
    try expect_log_order(&.{"MASKED PRODUCER\r\n"});
}

test "an append after the body's pend clear runs the body again" {
    const Producer = struct {
        var runs_before: usize = 0;

        fn after_body() void {
            if (HeldTestLogger.hold.phase != .idle or test_host.handler_runs == runs_before) return;
            test_host.after_unmask = null;
            HeldTestLogger.log(.info, .default, "AFTER CLEAR", .{});
        }
    };
    reset_held_test_logger();
    try ready_service();
    Producer.runs_before = test_host.handler_runs;
    test_host.after_unmask = &Producer.after_body;
    HeldTestLogger.log(.info, .default, "BEFORE CLEAR", .{});
    try std.testing.expectEqual(Producer.runs_before + 3, test_host.handler_runs);
    try std.testing.expect(!test_host.pended);
    try expect_log_order(&.{ "BEFORE CLEAR\r\n", "AFTER CLEAR\r\n" });
}

test "a latch set after a run's clear runs the body again once enabled" {
    const Token = struct {
        fn after_clear(bits: u32) void {
            if (bits & sof == 0) return;
            test_host.after_clear = null;
            test_host.int_raw |= token;
        }
    };
    reset_held_test_logger();
    test_host.set_reading(false);
    init_interrupt();
    test_host.int_raw |= sof;
    test_host.after_clear = &Token.after_clear;
    HeldTestLogger.log(.info, .default, "LATCH AFTER CLEAR", .{});
    try std.testing.expectEqual(3, test_host.handler_runs);
    try std.testing.expectEqual(1, test_host.packet_count);
    try std.testing.expectEqual(.probe_pending, std.meta.activeTag(HeldTestLogger.hold.phase));
    test_host.set_reading(true);
    run_host_frames(110);
    try expect_log_order(&.{"LATCH AFTER CLEAR\r\n"});
}

test "a token seen before the retry's sample defers it by packet_timeout" {
    for ([_]bool{ false, true }) |tx_pending| {
        try start_pending(tx_pending, true, "PACED");
        test_host.advance(probe_retry_interval.to_us());
        test_host.int_raw |= token;
        test_host.advance(0);
        try std.testing.expectEqual(0, test_host.recommits);
        try std.testing.expect(HeldTestLogger.hold.polled_at != null);

        test_host.masked = true;
        try std.testing.expectError(error.Busy, HeldTestLogger.flush(test_deadline(1)));
        try std.testing.expectEqual(0, test_host.recommits);
        test_host.masked = false;
        test_host.stall_commit = false;
        test_host.set_reading(true);
        try HeldTestLogger.flush(test_deadline(150));
        try std.testing.expectEqual(1, test_host.recommits);
        try expect_log_order(&.{"PACED\r\n"});
    }
}

test "a token latched after the run's clear coincides with a blind re-commit and the next due retry recovers" {
    const Token = struct {
        fn after_clear(bits: u32) void {
            if (bits & sof == 0) return;
            test_host.after_clear = null;
            test_host.int_raw |= token;
        }
    };
    for ([_]bool{ false, true }) |tx_pending| {
        try start_pending(tx_pending, true, "LATER RETRY");
        test_host.advance(probe_retry_interval.to_us());
        test_host.after_clear = &Token.after_clear;
        test_host.int_raw |= sof;
        test_host.advance(0);
        try std.testing.expectEqual(1, test_host.recommits);
        try std.testing.expect(test_host.last_recommit_raw & token != 0);
        try std.testing.expect(HeldTestLogger.hold.polled_at != null);
        test_host.stall_commit = false;
        test_host.set_reading(true);
        test_host.frames = true;
        run_host_frames(620);
        try std.testing.expectEqual(2, test_host.recommits);
        try expect_log_order(&.{"LATER RETRY\r\n"});
    }
}

test "a producer preempted mid-format leaves committed lines intact" {
    const staged: [70]u8 = @splat('s');
    const Argument = struct {
        pub fn format(_: @This(), w: *std.Io.Writer) std.Io.Writer.Error!void {
            try w.writeAll("STAGED " ++ staged);
            test_host.set_reading(true);
            run_host_frames(110);
            try w.writeAll(" SUFFIX");
        }
    };
    reset_held_test_logger();
    test_host.set_reading(false);
    init_interrupt();
    HeldTestLogger.log(.info, .default, "ALREADY COMMITTED", .{});
    HeldTestLogger.log(.info, .default, "{f}", .{Argument{}});
    run_host_frames(5);
    try expect_log_order(&.{ "ALREADY COMMITTED\r\n", "STAGED " ++ staged ++ " SUFFIX\r\n" });
    try std.testing.expectEqual(0, HeldTestLogger.state.dropped_lines);
}

test "a line that wraps the ring replays intact" {
    reset_held_test_logger();
    try ready_service();
    const field: [70]u8 = @splat('w');
    for (0..8) |index| {
        HeldTestLogger.log(.info, .default, "WRAP {d} {s}", .{ index, &field });
        run_host_frames(3);
    }
    for (0..8) |index| {
        var expected: [96]u8 = undefined;
        const line = try std.fmt.bufPrint(&expected, "WRAP {d} {s}\r\n", .{ index, &field });
        try expect_log_order(&.{line});
    }
    try std.testing.expectEqual(0, HeldTestLogger.irq_state.used);
}

test "a masked log with a full queue drops and counts" {
    reset_held_test_logger();
    test_host.set_reading(false);
    init_interrupt();
    test_host.masked = true;
    const field: [200]u8 = @splat('m');
    HeldTestLogger.log(.info, .default, "{s}", .{&field});
    HeldTestLogger.log(.info, .default, "DROPPED {s}", .{&field});
    try std.testing.expectEqual(1, HeldTestLogger.state.dropped_lines);
    try std.testing.expectEqual(0, test_host.packet_count);
    test_host.masked = false;
    test_host.set_reading(true);
    run_host_frames(110);
    try expect_log_order(&.{ "lost at most 1 lines", field ++ "\r\n" });
    try std.testing.expect(std.mem.indexOf(u8, test_host.output(), "DROPPED") == null);
}

test "an unmasked log waits while progress advances and drops after packet_timeout without it" {
    const field: [125]u8 = @splat('p');
    const backlog: [110]u8 = @splat('q');
    for ([_]bool{ false, true }) |stalled| {
        reset_held_test_logger();
        try ready_service();
        test_host.frames = false;
        test_host.latch_empty_on_drain = false;
        test_host.latency_us = 900;
        test_host.stall_commit = stalled;
        if (stalled) {
            const oversized: [300]u8 = @splat('x');
            HeldTestLogger.log(.info, .default, "{s}", .{&oversized});
        } else {
            HeldTestLogger.log(.info, .default, "START {s}", .{&field});
        }
        const start = test_host.clock_us();
        const runs = test_host.handler_runs;
        HeldTestLogger.log(.info, .default, "NEXT {s}", .{&backlog});
        const wait_us = test_host.clock_us() - start;
        try std.testing.expect(wait_us >= packet_timeout.to_us());
        try std.testing.expect(test_host.handler_runs > runs);
        if (stalled) {
            try std.testing.expectEqual(.tx_pending, std.meta.activeTag(HeldTestLogger.hold.phase));
            try std.testing.expectEqual(2, HeldTestLogger.state.dropped_lines);
            try std.testing.expectEqual(1, HeldTestLogger.hold.lines);
        } else {
            test_host.frames = true;
            run_host_frames(15);
            try expect_log_order(&.{ "START " ++ field ++ "\r\n", "NEXT " ++ backlog ++ "\r\n" });
            try std.testing.expectEqual(0, HeldTestLogger.state.dropped_lines);
        }
    }
}

test "recurring loss reports cannot renew a producer's ring space wait" {
    const Host = struct {
        const limit = 8;
        var drops: usize = 0;
        var last_drain: usize = 0;

        fn compete_during_report() void {
            if (!HeldTestLogger.state.busy or tx_fifo_full()) return;
            const unit = HeldTestLogger.irq_state.unit orelse return;
            // Compete after the first packet so a handler dispatched by
            // entering log can send the terminator, but cannot confirm it yet.
            if (unit.final or unit.report_count == 0 or test_host.packets_read == last_drain) return;
            last_drain = test_host.packets_read;
            drops += 1;
            test_host.after_unmask = null;
            HeldTestLogger.log(.info, .default, "COMPETING DROP", .{});
            if (drops < limit) test_host.after_unmask = &compete_during_report;
        }
    };

    reset_held_test_logger();
    try ready_service();
    test_host.frames = false;
    test_host.latency_us = 250;
    const payload: [300]u8 = @splat('p');
    HeldTestLogger.log(.info, .default, "FILL RING {s}", .{&payload});
    try std.testing.expectEqual(256, HeldTestLogger.irq_state.used);
    try std.testing.expect(HeldTestLogger.irq_state.unit.?.report_count != 0);

    Host.drops = 0;
    Host.last_drain = test_host.packets_read;
    test_host.after_unmask = &Host.compete_during_report;
    const start = test_host.clock_us();
    const runs = test_host.handler_runs;
    HeldTestLogger.log(.info, .default, "SPACE WAITER", .{});
    test_host.after_unmask = null;

    const elapsed_us = test_host.clock_us() - start;
    try std.testing.expect(elapsed_us >= packet_timeout.to_us());
    try std.testing.expect(elapsed_us < packet_timeout.to_us() + 250);
    try std.testing.expect(Host.drops >= 2 and Host.drops < Host.limit);
    try std.testing.expect(test_host.handler_runs > runs);
    try std.testing.expectEqual(256, HeldTestLogger.irq_state.used);
    try std.testing.expectEqual(1, HeldTestLogger.hold.lines);

    run_host_frames(12);
    try expect_log_order(&.{ "lost at most 1 lines", "FILL RING pppp" });
    try std.testing.expect(std.mem.indexOf(u8, test_host.output(), "SPACE WAITER") == null);
    try std.testing.expectEqual(0, HeldTestLogger.state.dropped_lines);
}

test "an oversized line is truncated and counted" {
    reset_held_test_logger();
    test_host.set_reading(false);
    init_interrupt();
    const field: [300]u8 = @splat('x');
    HeldTestLogger.log(.info, .default, "TRUNCATED {s} END", .{&field});
    try std.testing.expectEqual(1, HeldTestLogger.state.dropped_lines);
    try std.testing.expectEqual(256, HeldTestLogger.irq_state.used);
    const start = test_host.clock_us();
    HeldTestLogger.log(.info, .default, "DROPPED {s}", .{&field});
    try std.testing.expect(test_host.clock_us() - start < packet_timeout.to_us());
    try std.testing.expectEqual(2, HeldTestLogger.state.dropped_lines);
    test_host.set_reading(true);
    run_host_frames(110);
    try expect_log_order(&.{ "lost at most 2 lines", "TRUNCATED " });
    try std.testing.expect(std.mem.endsWith(u8, test_host.output(), "xxx\r\n"));
    try std.testing.expect(std.mem.indexOf(u8, test_host.output(), "END") == null);
    try std.testing.expectEqual(0, HeldTestLogger.state.dropped_lines);
}

test "service formatter consumes independent splats whose cumulative size exceeds usize" {
    const Record = struct {
        pub fn format(_: @This(), out: *std.Io.Writer) std.Io.Writer.Error!void {
            const repeat = std.math.maxInt(usize) / 2 + 128;
            try out.splatByteAll('a', repeat);
            // Check the consumed count directly so a short write fails the
            // test instead of retrying forever in splatByteAll.
            if (try out.splatByte('b', repeat) != repeat) return error.WriteFailed;
        }
    };
    reset_held_test_logger();
    test_host.set_reading(false);
    init_interrupt();
    HeldTestLogger.log(.info, .default, "SPLAT {f}", .{Record{}});
    try std.testing.expect(!HeldTestLogger.state.busy);
    try std.testing.expectEqual(256, HeldTestLogger.irq_state.used);
    try std.testing.expectEqual(1, HeldTestLogger.state.dropped_lines);

    test_host.set_reading(true);
    run_host_frames(110);
    try expect_log_order(&.{ "lost at most 1 lines", "SPLAT aaaa", "aaaa\r\n" });
    try std.testing.expectEqual(0, HeldTestLogger.state.dropped_lines);
}

test "the report confirmed after its final drain subtracts only its snapshot" {
    reset_held_test_logger();
    test_host.set_reading(false);
    init_interrupt();
    const field: [300]u8 = @splat('x');
    HeldTestLogger.log(.info, .default, "TRUNCATED {s}", .{&field});
    test_host.latency_us = 900;
    test_host.set_reading(true);
    while (HeldTestLogger.irq_state.unit == null) {
        try std.testing.expect(test_host.clock_us() < 115_000);
        run_host_frames(1);
    }
    try std.testing.expectEqual(1, HeldTestLogger.irq_state.unit.?.report_count);
    test_host.masked = true;
    HeldTestLogger.log(.info, .default, "SECOND DROP", .{});
    test_host.masked = false;
    try std.testing.expectEqual(2, HeldTestLogger.state.dropped_lines);
    run_host_frames(20);
    try std.testing.expectEqual(2, std.mem.count(u8, test_host.output(), "lost at most 1 lines"));
    try std.testing.expectEqual(0, HeldTestLogger.state.dropped_lines);
}

test "a masked flush pends and lets the thread finish delivery" {
    reset_held_test_logger();
    test_host.set_reading(false);
    test_host.frames = false;
    init_interrupt();
    const runs = test_host.handler_runs;
    test_host.masked = true;
    HeldTestLogger.log(.info, .default, "DEFERRED FLUSH", .{});
    test_host.set_reading(true);
    try std.testing.expectError(error.Busy, HeldTestLogger.flush(test_deadline(150)));
    try std.testing.expectEqual(runs, test_host.handler_runs);
    try std.testing.expect(test_host.pended);
    test_host.masked = false;
    try HeldTestLogger.flush(test_deadline(150));
    try expect_log_order(&.{"DEFERRED FLUSH\r\n"});
    try std.testing.expectEqual(.idle, std.meta.activeTag(HeldTestLogger.hold.phase));
}

test "an unmasked flush times out with lines still queued and the body finishes them" {
    reset_held_test_logger();
    test_host.set_reading(false);
    init_interrupt();
    HeldTestLogger.log(.info, .default, "ASYNC FLUSH", .{});
    const runs = test_host.handler_runs;
    try std.testing.expectError(error.Timeout, HeldTestLogger.flush(test_deadline(1)));
    try std.testing.expect(test_host.handler_runs > runs);
    try std.testing.expectEqual(1, HeldTestLogger.hold.lines);
    test_host.set_reading(true);
    run_host_frames(110);
    try expect_log_order(&.{"ASYNC FLUSH\r\n"});
    try std.testing.expectEqual(.idle, std.meta.activeTag(HeldTestLogger.hold.phase));
}

test "grant under steady logging" {
    const Producer = struct {
        fn run() void {
            if (HeldTestLogger.requests.raw == null) return;
            test_host.after_unmask = null;
            HeldTestLogger.log(.info, .default, "DURING REQUEST", .{});
        }
    };
    reset_held_test_logger();
    try ready_service();
    test_host.latency_us = 900;
    const payload: [70]u8 = @splat('g');
    HeldTestLogger.log(.info, .default, "IN FLIGHT {s}", .{&payload});
    HeldTestLogger.log(.info, .default, "BEFORE REQUEST", .{});
    test_host.after_unmask = &Producer.run;
    try HeldTestLogger.lock_tx(test_deadline(8));
    try std.testing.expectEqual(2, HeldTestLogger.hold.lines);
    try std.testing.expectEqual(reset, int_ena());
    try expect_log_order(&.{"IN FLIGHT " ++ payload ++ "\r\n"});
    test_host.advance(10_000);
    try std.testing.expect(std.mem.indexOf(u8, test_host.output(), "REQUEST") == null);
    HeldTestLogger.unlock_tx();
    run_host_frames(10);
    try expect_log_order(&.{ "BEFORE REQUEST\r\n", "DURING REQUEST\r\n" });
}

test "an expired queued raw request cannot acquire ownership at a boundary" {
    const Event = enum { drain, reset, attach };
    const Host = struct {
        var event: Event = undefined;
        var detached: Reenumeration = undefined;
        var ran = false;

        fn after_queue() void {
            if (HeldTestLogger.requests.raw == null) return;
            test_host.after_unmask = null;
            test_host.advance(1500);
            switch (event) {
                .drain => {
                    test_host.set_reading(true);
                    std.debug.assert(HeldTestLogger.irq_state.unit == null);
                    std.debug.assert(!HeldTestLogger.irq_state.raw_granted);
                    // Another source snapshot at the existing boundary must
                    // also refuse the expired request.
                    test_host.pended = true;
                    test_host.advance(0);
                },
                .reset => {
                    test_host.bus_reset();
                    test_host.advance(0);
                    std.debug.assert(HeldTestLogger.hold.phase == .probe);
                },
                .attach => {
                    detached.attach();
                    std.debug.assert(!HeldTestLogger.irq_state.detached);
                },
            }
            std.debug.assert(!HeldTestLogger.irq_state.raw_granted);
            ran = true;
        }
    };

    for ([_]Event{ .drain, .reset, .attach }) |event| {
        reset_held_test_logger();
        try ready_service();
        test_host.frames = false;
        test_host.set_reading(false);
        Host.event = event;
        Host.ran = false;
        if (event == .attach) {
            Host.detached = Reenumeration.detach_and_reset();
        } else {
            HeldTestLogger.log(.info, .default, "IN FLIGHT", .{});
            try std.testing.expect(HeldTestLogger.irq_state.unit.?.final);
        }
        const commits = test_host.wr_done_writes;
        test_host.after_unmask = &Host.after_queue;
        try std.testing.expectError(error.Busy, HeldTestLogger.lock_tx(test_deadline(1)));
        try std.testing.expect(Host.ran);
        try std.testing.expectEqual(null, HeldTestLogger.requests.raw);
        try std.testing.expect(!HeldTestLogger.irq_state.raw_granted);
        try std.testing.expectEqual(commits, test_host.wr_done_writes);
        try HeldTestLogger.lock_tx(test_deadline(0));
        HeldTestLogger.unlock_tx();
    }
}

test "a raw waiter cannot take a grant released after its deadline" {
    const Holder = struct {
        var wait_started_at: u64 = undefined;

        fn release_after_deadline() void {
            // Mode selection unmasks before service_lock_tx. Wait until the
            // first pass has found the grant busy and sampled the clock.
            if (test_host.clock_us() == wait_started_at) return;
            test_host.after_unmask = null;
            std.debug.assert(HeldTestLogger.irq_state.raw_granted);
            test_host.advance(1500);
            HeldTestLogger.unlock_tx();
        }
    };
    reset_held_test_logger();
    try ready_service();
    try HeldTestLogger.lock_tx(test_deadline(0));

    const deadline = test_deadline(1);
    Holder.wait_started_at = test_host.clock_us();
    test_host.after_unmask = &Holder.release_after_deadline;
    try std.testing.expectError(error.Busy, HeldTestLogger.lock_tx(deadline));
    try std.testing.expectEqual(null, HeldTestLogger.requests.raw);
    try std.testing.expect(!HeldTestLogger.irq_state.raw_granted);

    try HeldTestLogger.lock_tx(test_deadline(0));
    HeldTestLogger.unlock_tx();
}

test "a queued grant left uncollected past its deadline releases the logger" {
    const Host = struct {
        fn after_queue() void {
            if (HeldTestLogger.requests.raw == null) return;
            test_host.after_unmask = null;
            test_host.set_reading(true);
            std.debug.assert(HeldTestLogger.irq_state.raw_granted);
            HeldTestLogger.log(.info, .default, "AFTER CANCELED GRANT", .{});
            test_host.advance(1500);
            std.debug.assert(HeldTestLogger.irq_state.raw_granted);
        }
    };
    reset_held_test_logger();
    try ready_service();
    test_host.frames = false;
    test_host.set_reading(false);
    HeldTestLogger.log(.info, .default, "DELIVERED BEFORE GRANT", .{});
    test_host.after_unmask = &Host.after_queue;
    try std.testing.expectError(error.Busy, HeldTestLogger.lock_tx(test_deadline(1)));
    try std.testing.expectEqual(null, HeldTestLogger.requests.raw);
    try std.testing.expect(!HeldTestLogger.irq_state.raw_granted);
    try expect_log_order(&.{ "DELIVERED BEFORE GRANT\r\n", "AFTER CANCELED GRANT\r\n" });
}

test "expired write_blocking sends nothing with an immediately available raw grant" {
    const Host = struct {
        fn delay_after_ready_sample() void {
            if (!HeldTestLogger.irq_state.raw_granted) {
                test_host.after_status = &delay_after_ready_sample;
                return;
            }
            test_host.advance(1500);
        }
    };
    reset_held_test_logger();
    try ready_service();
    const bytes = test_host.byte_writes;
    const commits = test_host.wr_done_writes;
    try std.testing.expectError(error.Timeout, HeldTestLogger.write_blocking("OUT OF TIME", test_deadline(0)));
    try std.testing.expectEqual(bytes, test_host.byte_writes);
    try std.testing.expectEqual(commits, test_host.wr_done_writes);
    try std.testing.expect(!HeldTestLogger.irq_state.raw_granted);

    try std.testing.expect(boot_tx_checked);
    test_host.after_status = &Host.delay_after_ready_sample;
    try std.testing.expectError(error.Timeout, HeldTestLogger.write_blocking("PAST DEADLINE AT COMMIT", test_deadline(1)));
    try std.testing.expectEqual(bytes, test_host.byte_writes);
    try std.testing.expectEqual(commits, test_host.wr_done_writes);
    try std.testing.expect(!HeldTestLogger.irq_state.raw_granted);
}

test "first-use write_blocking rechecks its deadline after a full boot FIFO sample" {
    const Host = struct {
        fn delay_full_sample() void {
            if (!HeldTestLogger.irq_state.raw_granted) {
                test_host.after_status = &delay_full_sample;
                return;
            }
            std.debug.assert(test_host.stuck_at_boot);
            test_host.advance(1500);
        }
    };
    reset_held_test_logger();
    test_host.stuck_at_boot = true;
    init_interrupt();
    try std.testing.expect(!boot_tx_checked);
    const bytes = test_host.byte_writes;
    const commits = test_host.wr_done_writes;
    const packets = test_host.packet_count;
    const deadline = test_deadline(1);
    test_host.after_status = &Host.delay_full_sample;

    try std.testing.expectError(error.Timeout, HeldTestLogger.write_blocking("EXPIRED BOOT TX", deadline));
    try std.testing.expectEqual(null, test_host.after_status);
    try std.testing.expectEqual(bytes, test_host.byte_writes);
    try std.testing.expectEqual(commits, test_host.wr_done_writes);
    try std.testing.expectEqual(packets, test_host.packet_count);
    try std.testing.expect(!boot_tx_checked);
    try std.testing.expect(!HeldTestLogger.irq_state.raw_granted);

    const retry = "BOOT RETRY";
    try std.testing.expectEqual(retry.len, try HeldTestLogger.write_blocking(retry, test_deadline(10)));
    try std.testing.expect(boot_tx_checked);
    try expect_log_order(&.{retry});
}

test "a reset during a raw grant starts a hold and the grant stands" {
    reset_held_test_logger();
    try ready_service();
    try HeldTestLogger.lock_tx(test_deadline(1));
    test_host.set_reading(false);
    test_host.bus_reset();
    test_host.advance(0);
    try std.testing.expectEqual(1, bus_reset.count);
    try std.testing.expectEqual(.probe, std.meta.activeTag(HeldTestLogger.hold.phase));
    try std.testing.expectEqual(reset, int_ena());
    try std.testing.expectError(error.Busy, HeldTestLogger.lock_tx(test_deadline(1)));
    HeldTestLogger.log(.info, .default, "AFTER GRANT RESET", .{});
    HeldTestLogger.unlock_tx();
    try std.testing.expectEqual(.probe, std.meta.activeTag(HeldTestLogger.hold.phase));
    test_host.set_reading(true);
    run_host_frames(110);
    try expect_log_order(&.{"AFTER GRANT RESET\r\n"});
}

test "a bus reset after the lock deadline preserves the raw grant until unlock" {
    reset_held_test_logger();
    try ready_service();
    const deadline = test_deadline(100);
    try HeldTestLogger.lock_tx(deadline);
    test_host.advance(101_000);
    try std.testing.expect(deadline.is_reached_by(service_now()));
    test_host.bus_reset();
    test_host.advance(0);
    try std.testing.expectEqual(1, bus_reset.count);
    try std.testing.expectEqual(.probe, std.meta.activeTag(HeldTestLogger.hold.phase));
    try std.testing.expect(HeldTestLogger.irq_state.raw_granted);

    const sent = test_host.output().len;
    HeldTestLogger.log(.info, .default, "QUEUED DURING GRANT", .{});
    for ("RAW") |byte| HeldTestLogger.raw_write(byte);
    HeldTestLogger.raw_flush();
    run_host_frames(2);
    try std.testing.expectEqualStrings("RAW", test_host.output()[sent..]);
    HeldTestLogger.unlock_tx();
    run_host_frames(110);
    try expect_log_order(&.{ "RAW", "QUEUED DURING GRANT\r\n" });
}

test "grant end with a full buffer enters tx_pending with fresh timers and carries blind from pending" {
    reset_held_test_logger();
    test_host.set_reading(false);
    init_interrupt();
    HeldTestLogger.log(.info, .default, "HELD", .{});
    test_host.latency_us = 1000;
    test_host.set_reading(true);
    test_host.set_reading(false);
    run_host_frames(510);
    try std.testing.expectEqual(1, HeldTestLogger.hold.blind);
    try HeldTestLogger.lock_tx(test_deadline(1));
    test_host.set_reading(true);
    run_host_frames(2);
    test_host.set_reading(false);
    HeldTestLogger.raw_write('r');
    HeldTestLogger.raw_flush();
    const raw_commit = test_host.last_commit_us;
    HeldTestLogger.unlock_tx();
    try std.testing.expect(HeldTestLogger.hold.phase.tx_pending.to_us() >= raw_commit);
    try std.testing.expectEqual(null, HeldTestLogger.hold.polled_at);
    try std.testing.expectEqual(1, HeldTestLogger.hold.blind);
    run_host_frames(510);
    try std.testing.expectEqual(2, HeldTestLogger.hold.blind);
    try std.testing.expectEqual(reset | token | empty, int_ena());
    test_host.set_reading(true);
    run_host_frames(110);
    try expect_log_order(&.{ "r", "HELD\r\n" });
}

test "grant end with a free buffer keeps the hold phase" {
    reset_held_test_logger();
    test_host.set_reading(false);
    init_interrupt();
    HeldTestLogger.log(.info, .default, "UNLOCKED IN PROBE", .{});
    try HeldTestLogger.lock_tx(test_deadline(1));
    HeldTestLogger.unlock_tx();
    try std.testing.expectEqual(.probe, std.meta.activeTag(HeldTestLogger.hold.phase));
    try std.testing.expectEqual(0, test_host.packet_count);
    test_host.set_reading(true);
    run_host_frames(110);
    try expect_log_order(&.{"UNLOCKED IN PROBE\r\n"});
}

test "lock_tx stalls an in-flight unit without SOF" {
    for ([_]bool{ false, true }) |masked| {
        reset_held_test_logger();
        try ready_service();
        test_host.frames = false;
        test_host.set_reading(false);
        HeldTestLogger.log(.info, .default, "STALLED", .{});
        try std.testing.expect(HeldTestLogger.irq_state.unit != null);
        test_host.masked = masked;
        const runs = test_host.handler_runs;
        if (masked) {
            try std.testing.expectError(error.Busy, HeldTestLogger.lock_tx(test_deadline(5)));
            try std.testing.expectEqual(runs, test_host.handler_runs);
            test_host.masked = false;
        }
        try HeldTestLogger.lock_tx(test_deadline(5));
        try std.testing.expect(test_host.handler_runs > runs);
        try std.testing.expectEqual(1, test_host.recommits);
        try std.testing.expectEqual(.tx_pending, std.meta.activeTag(HeldTestLogger.hold.phase));
        try std.testing.expectEqual(1, HeldTestLogger.state.dropped_lines);
        HeldTestLogger.unlock_tx();
    }
}

test "a log between Reenumeration detach and attach stays queued" {
    reset_held_test_logger();
    try ready_service();
    test_host.set_reading(false);
    HeldTestLogger.log(.info, .default, "DESTROYED BY PULSE", .{});
    const detached = Reenumeration.detach_and_reset();
    try std.testing.expectEqual(1, HeldTestLogger.state.dropped_lines);
    const packets = test_host.packet_count;
    HeldTestLogger.log(.info, .default, "BETWEEN DETACH AND ATTACH", .{});
    fold_bus_reset();
    try std.testing.expectEqual(0, int_ena());
    try std.testing.expectEqual(packets, test_host.packet_count);
    detached.attach();
    test_host.set_reading(true);
    run_host_frames(110);
    try expect_log_order(&.{ "lost at most 1 lines", "BETWEEN DETACH AND ATTACH\r\n" });
    try std.testing.expect(std.mem.indexOf(u8, test_host.output(), "DESTROYED") == null);
}

test "the begin and finish round trip leaves INT_ENA as the last run wrote it" {
    reset_held_test_logger();
    try ready_service();
    test_host.masked = true;
    var disconnected = try Disconnect.begin(.{}, true);
    disconnected.drop_pads();
    HeldTestLogger.log(.info, .default, "BETWEEN BEGIN AND FINISH", .{});
    fold_bus_reset();
    try std.testing.expectEqual(reset, int_ena());
    test_host.bus_reset_at_us = test_host.clock_us() + 11_000;
    try std.testing.expectEqual(true, disconnected.finish(true).?);
    try std.testing.expectEqual(reset, int_ena());
    test_host.masked = false;
    test_host.advance(0);
    try std.testing.expectEqual(reset | token, int_ena());
    run_host_frames(110);
    try expect_log_order(&.{"BETWEEN BEGIN AND FINISH\r\n"});
    try std.testing.expectEqual(reset, int_ena());
}

test "the begin and finish round trip restores nonzero application bits" {
    reset_held_test_logger();
    const application_bits = sof | (1 << 2);
    set_int_ena(application_bits);
    var disconnected = try Disconnect.begin(.{}, true);
    disconnected.drop_pads();
    try std.testing.expectEqual(0, int_ena());
    test_host.bus_reset_at_us = test_host.clock_us() + 11_000;
    try std.testing.expectEqual(true, disconnected.finish(true).?);
    try std.testing.expectEqual(application_bits, int_ena());
    init_interrupt();
    try std.testing.expect(HeldTestLogger.service_active);
}

test "prepare_panic replays queued lines when the host was reading and counts them otherwise" {
    for ([_]bool{ false, true }) |replay| {
        reset_held_test_logger();
        if (replay) {
            try ready_service();
            test_host.latency_us = 150;
        } else {
            test_host.set_reading(false);
            init_interrupt();
        }
        HeldTestLogger.log(.info, .default, "PANIC BACKLOG", .{});
        HeldTestLogger.prepare_panic();
        test_host.set_reading(true);
        HeldTestLogger.log(.err, .default, "FATAL", .{});
        if (replay) {
            try expect_log_order(&.{ "PANIC BACKLOG\r\n", "FATAL\r\n" });
            try std.testing.expectEqual(0, HeldTestLogger.state.dropped_lines);
        } else {
            try expect_log_order(&.{ "FATAL\r\n", "lost at most 1 lines" });
            try std.testing.expect(std.mem.indexOf(u8, test_host.output(), "PANIC BACKLOG") == null);
            try std.testing.expectEqual(0, HeldTestLogger.state.dropped_lines);
        }
    }
}

test "service panic commits fatal text ahead of a loss report when the port is closed" {
    reset_held_test_logger();
    test_host.set_reading(false);
    init_interrupt();
    HeldTestLogger.log(.info, .default, "CLOSED PORT BACKLOG", .{});
    HeldTestLogger.prepare_panic();
    try std.testing.expectEqual(1, HeldTestLogger.state.dropped_lines);
    try std.testing.expectEqual(0, test_host.packet_count);

    HeldTestLogger.log(.err, .default, "FATAL FIRST", .{});
    try std.testing.expectEqual(1, test_host.packet_count);
    test_host.set_reading(true);
    try std.testing.expectEqual(1, test_host.packets_read);
    try std.testing.expect(std.mem.endsWith(u8, test_host.output(), "FATAL FIRST\r\n"));
}

test "service panic abandons an unfinished loss report before fatal text" {
    reset_held_test_logger();
    try ready_service();
    test_host.frames = false;
    test_host.latch_empty_on_drain = false;
    test_host.latency_us = 500;
    HeldTestLogger.state.dropped_lines = 2;
    fold_bus_reset();
    try std.testing.expectEqual(2, HeldTestLogger.irq_state.unit.?.report_count);
    try std.testing.expect(!HeldTestLogger.irq_state.unit.?.final);
    test_host.advance(500);
    try std.testing.expect(!tx_fifo_full());
    test_host.set_reading(false);
    const packets = test_host.packet_count;
    const received = test_host.output().len;

    HeldTestLogger.prepare_panic();
    try std.testing.expectEqual(2, HeldTestLogger.state.dropped_lines);
    try std.testing.expectEqual(packets, test_host.packet_count);
    HeldTestLogger.log(.err, .default, "FATAL AFTER REPORT", .{});
    try std.testing.expectEqual(packets + 1, test_host.packet_count);
    test_host.set_reading(true);
    test_host.advance(500);
    try std.testing.expect(std.mem.endsWith(u8, test_host.output()[received..], "FATAL AFTER REPORT\r\n"));

    HeldTestLogger.log(.err, .default, "FATAL FOLLOWUP", .{});
    try expect_log_order(&.{ "FATAL FOLLOWUP\r\n", "lost at most 3 lines since last confirmed report]\r\n" });
    try std.testing.expectEqual(0, HeldTestLogger.state.dropped_lines);
}

test "fatal replay allows successive packets their own drain time" {
    reset_held_test_logger();
    try ready_service();
    test_host.latency_us = 1500;
    const payload: [180]u8 = @splat('p');
    HeldTestLogger.log(.info, .default, "REPLAY {s}", .{&payload});

    const start = test_host.clock_us();
    HeldTestLogger.prepare_panic();
    try std.testing.expect(test_host.clock_us() - start > packet_timeout.to_us());
    try std.testing.expectEqual(0, HeldTestLogger.state.dropped_lines);
    try std.testing.expectEqual(0, test_host.recommits);
    try expect_log_order(&.{"REPLAY " ++ payload ++ "\r\n"});
}

test "fatal replay caps total time with a progressing backlog" {
    const LargeLogger = Logger(2048, null);
    reset_held_test_logger();
    test_host.handler = &struct {
        fn handler() void {
            dispatch_service_interrupt(LargeLogger);
        }
    }.handler;
    LargeLogger.activate_service();
    LargeLogger.log(.info, .default, "BOOT", .{});
    run_host_frames(110);
    try std.testing.expect(LargeLogger.hold.phase == .idle);

    test_host.latency_us = 1500;
    const backlog: [1500]u8 = @splat('x');
    LargeLogger.log(.info, .default, "LONG {s} END", .{&backlog});
    const start = test_host.clock_us();
    const packets = test_host.packets_read;
    LargeLogger.prepare_panic();
    const elapsed_us = test_host.clock_us() - start;
    try std.testing.expect(elapsed_us >= panic_replay_limit.to_us());
    try std.testing.expect(elapsed_us <= panic_replay_limit.to_us() + panic_report_limit.to_us());
    try std.testing.expect(test_host.packets_read > packets + 1);
    try std.testing.expectEqual(0, test_host.recommits);
    try std.testing.expectEqual(1, LargeLogger.state.dropped_lines);
    try std.testing.expectEqual(0, LargeLogger.hold.lines);

    // A reset left pending after takeover cannot suppress this diagnostic.
    test_host.bus_reset();
    LargeLogger.log(.err, .default, "FATAL AFTER CAP", .{});
    try expect_log_order(&.{ "FATAL AFTER CAP\r\n", "lost at most 1 lines" });
    try std.testing.expectEqual(0, LargeLogger.state.dropped_lines);
}

test "fatal replay respects its cap after readiness sampling" {
    const Host = struct {
        fn expire_replay() void {
            test_host.advance(panic_replay_limit.to_us());
        }
    };

    for ([_]bool{ false, true }) |full| {
        reset_held_test_logger();
        try ready_service();
        test_host.frames = false;
        test_host.latch_empty_on_drain = false;
        test_host.latency_us = 500;
        test_host.set_reading(false);
        HeldTestLogger.log(.info, .default, "FIRST IN FLIGHT", .{});
        HeldTestLogger.log(.info, .default, "REPLAY PAST CAP", .{});
        if (!full) {
            test_host.set_reading(true);
            test_host.advance(500);
        }
        try std.testing.expectEqual(full, tx_fifo_full());
        test_host.after_status = &Host.expire_replay;
        const bytes = test_host.byte_writes;
        const commits = test_host.wr_done_writes;
        HeldTestLogger.prepare_panic();
        try std.testing.expectEqual(null, test_host.after_status);
        try std.testing.expectEqual(bytes, test_host.byte_writes);
        try std.testing.expectEqual(commits, test_host.wr_done_writes);
        try std.testing.expectEqual(0, test_host.recommits);
        try std.testing.expectEqual(@as(usize, if (full) 2 else 1), HeldTestLogger.state.dropped_lines);
    }
}

test "fatal loss reports respect their cap after readiness sampling" {
    const Host = struct {
        var full: bool = undefined;
        var expired: bool = false;

        fn expire_report() void {
            expired = true;
            test_host.advance(panic_report_limit.to_us());
        }

        fn after_fatal_readiness() void {
            test_host.stuck_at_boot = full;
            test_host.after_status = &expire_report;
        }

        fn after_fatal_drain() void {
            test_host.after_drain = null;
            test_host.after_status = &after_fatal_readiness;
        }
    };

    for ([_]bool{ false, true }) |full| {
        reset_held_test_logger();
        test_host.set_reading(false);
        init_interrupt();
        HeldTestLogger.log(.info, .default, "COUNT ONLY", .{});
        HeldTestLogger.prepare_panic();
        test_host.set_reading(true);
        Host.full = full;
        Host.expired = false;
        test_host.after_drain = &Host.after_fatal_drain;
        HeldTestLogger.log(.err, .default, "FATAL BEFORE REPORT", .{});
        try std.testing.expect(Host.expired);
        try std.testing.expectEqual(1, test_host.packet_count);
        try std.testing.expectEqual(1, test_host.wr_done_writes);
        try std.testing.expectEqual(0, test_host.recommits);
        try std.testing.expectEqual(1, HeldTestLogger.state.dropped_lines);
    }
}

test "panic replay stall writes one recovery commit" {
    reset_held_test_logger();
    try ready_service();
    test_host.stall_commit = true;
    HeldTestLogger.log(.info, .default, "STUCK DURING PANIC", .{});
    HeldTestLogger.log(.info, .default, "BEHIND STUCK LINE", .{});
    const start = test_host.clock_us();
    HeldTestLogger.prepare_panic();
    try std.testing.expectEqual(1, test_host.recommits);
    try std.testing.expect(HeldTestLogger.state.host_stalled);
    HeldTestLogger.log(.err, .default, "TRAP DIAGNOSTIC", .{});

    const after_trap = test_host.clock_us();
    HeldTestLogger.prepare_panic();
    try std.testing.expect(HeldTestLogger.state.host_stalled);
    HeldTestLogger.log(.err, .default, "FATAL", .{});
    try std.testing.expectEqual(after_trap, test_host.clock_us());
    try std.testing.expectEqual(1, test_host.recommits);
    try std.testing.expectEqual(4, HeldTestLogger.state.dropped_lines);
    try std.testing.expectEqual(0, HeldTestLogger.hold.lines);
    try std.testing.expect(test_host.clock_us() - start < 3000);
}

const FatalStallDrain = struct {
    var drained = false;

    fn arm() void {
        drained = false;
        test_host.after_status = &drain_after_full_sample;
    }

    // The sample reads full, then the host drains EP1 while the stall
    // decision reads the clock past the packet timeout.
    fn drain_after_full_sample() void {
        std.debug.assert(tx_fifo_full());
        test_host.advance(packet_timeout.to_us());
        test_host.set_reading(true);
        std.debug.assert(!tx_fifo_full());
        drained = true;
    }
};

test "fatal replay delivers a final line drained during the stall decision" {
    const Host = struct {
        fn arm_in_panic() void {
            if (!HeldTestLogger.panic_mode) {
                test_host.after_status = &arm_in_panic;
                return;
            }
            FatalStallDrain.drain_after_full_sample();
        }
    };
    reset_held_test_logger();
    try ready_service();
    test_host.frames = false;
    test_host.latch_empty_on_drain = false;
    test_host.set_reading(false);
    HeldTestLogger.log(.info, .default, "FINAL REPLAY", .{});
    try std.testing.expect(HeldTestLogger.irq_state.unit.?.final);
    try std.testing.expect(tx_fifo_full());

    const commits = test_host.wr_done_writes;
    FatalStallDrain.drained = false;
    test_host.after_status = &Host.arm_in_panic;
    HeldTestLogger.prepare_panic();
    try std.testing.expect(FatalStallDrain.drained);
    try std.testing.expectEqual(commits, test_host.wr_done_writes);
    try std.testing.expect(!HeldTestLogger.state.host_stalled);
    try std.testing.expectEqual(0, HeldTestLogger.state.dropped_lines);
    try std.testing.expectEqual(0, HeldTestLogger.hold.lines);
    try expect_log_order(&.{"FINAL REPLAY\r\n"});
}

test "a fatal loss report drained during the stall decision is not owed again" {
    const Host = struct {
        fn hold_report() void {
            test_host.after_drain = null;
            test_host.set_reading(false);
            test_host.after_commit = &FatalStallDrain.arm;
        }
    };
    reset_held_test_logger();
    test_host.set_reading(false);
    init_interrupt();
    HeldTestLogger.log(.info, .default, "COUNT ONLY", .{});
    HeldTestLogger.prepare_panic();
    try std.testing.expectEqual(1, HeldTestLogger.state.dropped_lines);
    test_host.set_reading(true);
    test_host.latch_empty_on_drain = false;

    // The diagnostic drains; the report packet after it reads full.
    test_host.after_drain = &Host.hold_report;
    HeldTestLogger.log(.err, .default, "FATAL BEFORE REPORT", .{});
    try std.testing.expect(FatalStallDrain.drained);
    try std.testing.expectEqual(2, test_host.wr_done_writes);
    try std.testing.expectEqual(0, test_host.recommits);
    try std.testing.expect(!HeldTestLogger.state.host_stalled);
    try std.testing.expectEqual(0, HeldTestLogger.state.dropped_lines);
    try expect_log_order(&.{ "FATAL BEFORE REPORT\r\n", "lost at most 1 lines since last confirmed report]\r\n" });
}

test "a reset between ordinary bytes stops a fatal diagnostic before the next write" {
    const Host = struct {
        fn reset_after_byte() void {
            test_host.bus_reset();
        }
    };
    reset_held_test_logger();
    try ready_service();
    HeldTestLogger.prepare_panic();

    const bytes = test_host.byte_writes;
    const commits = test_host.wr_done_writes;
    test_host.after_byte = &Host.reset_after_byte;
    HeldTestLogger.log(.err, .default, "DIAGNOSTIC WITH RESET", .{});
    try std.testing.expectEqual(bytes + 1, test_host.byte_writes);
    try std.testing.expectEqual(commits, test_host.wr_done_writes);
    try std.testing.expectEqual(1, HeldTestLogger.state.dropped_lines);

    HeldTestLogger.log(.err, .default, "NEXT DIAGNOSTIC", .{});
    try expect_log_order(&.{ "NEXT DIAGNOSTIC\r\n", "lost at most 1 lines since last confirmed report]\r\n" });
    try std.testing.expectEqual(0, HeldTestLogger.state.dropped_lines);
    try std.testing.expectEqual(1, bus_reset.count);
}

test "an expired fatal diagnostic cannot start a data packet or terminating ZLP" {
    const Slow = struct {
        pub fn format(_: @This(), out: *std.Io.Writer) std.Io.Writer.Error!void {
            test_host.advance(packet_timeout.to_us());
            try out.writeAll("EXPIRED DATA");
        }
    };
    const FullPacket = struct {
        pub fn format(_: @This(), out: *std.Io.Writer) std.Io.Writer.Error!void {
            // Leave room for the CRLF so the diagnostic fits exactly in EP1.
            @memset(try out.writableSlice(64 - out.end - 2), 'x');
        }

        fn delay_after_delivery() void {
            test_host.after_drain = null;
            std.debug.assert(!tx_fifo_full());
            test_host.advance(packet_timeout.to_us());
        }
    };

    for ([_]bool{ false, true }) |zlp| {
        reset_held_test_logger();
        try ready_service();
        HeldTestLogger.prepare_panic();
        const bytes = test_host.byte_writes;
        const commits = test_host.wr_done_writes;
        const packets = test_host.packets_read;
        if (zlp) {
            test_host.after_drain = &FullPacket.delay_after_delivery;
            HeldTestLogger.log(.err, .default, "{f}", .{FullPacket{}});
            try std.testing.expectEqual(null, test_host.after_drain);
        } else {
            HeldTestLogger.log(.err, .default, "{f}", .{Slow{}});
        }
        try std.testing.expect(!tx_fifo_full());
        try std.testing.expectEqual(bytes + @as(usize, if (zlp) 64 else 0), test_host.byte_writes);
        try std.testing.expectEqual(commits, test_host.wr_done_writes);
        try std.testing.expectEqual(packets + @as(usize, if (zlp) 1 else 0), test_host.packets_read);
        try std.testing.expectEqual(1, HeldTestLogger.state.dropped_lines);

        HeldTestLogger.log(.err, .default, "AFTER TIMEOUT", .{});
        try expect_log_order(&.{ "AFTER TIMEOUT\r\n", "lost at most 1 lines since last confirmed report]\r\n" });
        try std.testing.expectEqual(0, HeldTestLogger.state.dropped_lines);
    }
}

test "a recovered fatal writer reports replay loss and skipped and failed diagnostics" {
    const Failed = struct {
        pub fn format(_: @This(), out: *std.Io.Writer) std.Io.Writer.Error!void {
            try out.writeAll("PARTIAL FORMAT");
            return error.WriteFailed;
        }
    };
    reset_held_test_logger();
    try ready_service();
    test_host.set_reading(false);
    HeldTestLogger.log(.info, .default, "ABANDONED REPLAY", .{});
    HeldTestLogger.prepare_panic();
    try std.testing.expectEqual(1, HeldTestLogger.state.dropped_lines);

    const packets = test_host.packet_count;
    HeldTestLogger.log(.err, .default, "SKIPPED WHILE FULL", .{});
    try std.testing.expectEqual(packets, test_host.packet_count);
    try std.testing.expectEqual(2, HeldTestLogger.state.dropped_lines);

    test_host.set_reading(true);
    HeldTestLogger.log(.err, .default, "{f}", .{Failed{}});
    try std.testing.expectEqual(packets, test_host.packet_count);
    try std.testing.expectEqual(3, HeldTestLogger.state.dropped_lines);

    test_host.set_reading(false);
    HeldTestLogger.log(.err, .default, "TIMED OUT", .{});
    try std.testing.expectEqual(packets + 1, test_host.packet_count);
    try std.testing.expectEqual(4, HeldTestLogger.state.dropped_lines);

    test_host.set_reading(true);
    HeldTestLogger.log(.err, .default, "RECOVERED", .{});
    try expect_log_order(&.{ "RECOVERED\r\n", "lost at most 4 lines since last confirmed report]\r\n" });
    try std.testing.expectEqual(0, HeldTestLogger.state.dropped_lines);
}

test "requests around source sampling are acknowledged before body work" {
    const Interleave = struct {
        var ran = false;

        fn before_handler() void {
            const packets = test_host.packet_count;
            std.debug.assert(HeldTestLogger.hold.phase == .probe);
            fold_bus_reset();
            std.debug.assert(test_host.packet_count == packets);
            std.debug.assert(test_host.pended);
            ran = true;
        }
    };
    const Source = enum { usb, from_cpu, both };
    for ([_]Source{ .usb, .from_cpu, .both }) |source| {
        for ([_]bool{ false, true }) |after_status| {
            reset_held_test_logger();
            Interleave.ran = false;
            test_host.set_reading(false);
            test_host.latency_us = 200;
            init_interrupt();
            test_host.masked = source == .from_cpu;
            HeldTestLogger.log(.info, .default, "ONCE", .{});
            test_host.masked = true;
            const runs = test_host.handler_runs;
            const service_runs = test_host.handler_service_runs;
            if (source == .both) test_host.pended = true;
            if (source != .from_cpu) test_host.set_reading(true);
            try std.testing.expectEqual(source != .usb, test_host.pended);
            try std.testing.expectEqual(source != .from_cpu, test_host.int_raw & test_host.int_ena != 0);
            if (after_status) {
                test_host.after_source_status = &Interleave.before_handler;
            } else {
                test_host.before_source_status = &Interleave.before_handler;
            }
            test_host.masked = false;
            test_host.advance(0);
            try std.testing.expect(Interleave.ran);
            try std.testing.expectEqual(runs + 1, test_host.handler_runs);
            try std.testing.expectEqual(service_runs + 1, test_host.handler_service_runs);
            test_host.set_reading(true);
            run_host_frames(110);
            try std.testing.expectEqual(1, std.mem.count(u8, test_host.output(), "ONCE\r\n"));
            try std.testing.expectEqualSlices(u8, &.{ 0, @intCast(test_host.output().len) }, test_host.packet_lengths());
            try std.testing.expectEqual(reset, int_ena());
        }
    }
}

test "a reset at the final drain sample does not confirm the unit" {
    const Reset = struct {
        fn on_free_sample() void {
            test_host.set_reading(false);
            test_host.bus_reset();
        }
    };
    reset_held_test_logger();
    try ready_service();
    test_host.latency_us = 500;
    HeldTestLogger.log(.info, .default, "RESET AT FINAL DRAIN", .{});
    try std.testing.expect(HeldTestLogger.irq_state.unit.?.final);
    test_host.after_status = &Reset.on_free_sample;
    test_host.advance(600);
    try std.testing.expectEqual(.probe, std.meta.activeTag(HeldTestLogger.hold.phase));
    try std.testing.expectEqual(1, bus_reset.count);
    try std.testing.expectEqual(1, HeldTestLogger.state.dropped_lines);
    try std.testing.expectEqual(0, HeldTestLogger.hold.lines);
    test_host.set_reading(true);
    run_host_frames(110);
    try expect_log_order(&.{ "RESET AT FINAL DRAIN\r\n", "lost at most 1 lines" });
}

test "a masked idle log only publishes" {
    reset_held_test_logger();
    try ready_service();
    const packets = test_host.packet_count;
    const runs = test_host.handler_runs;
    test_host.masked = true;
    const field: [80]u8 = @splat('s');
    HeldTestLogger.log(.info, .default, "SYNC SEND {s} END", .{&field});
    try std.testing.expectEqual(packets, test_host.packet_count);
    try std.testing.expectEqual(runs, test_host.handler_runs);
    try std.testing.expectEqual(.idle, std.meta.activeTag(HeldTestLogger.hold.phase));
    try std.testing.expect(std.mem.indexOf(u8, test_host.output(), " END\r\n") == null);
    try std.testing.expect(test_host.pended);
    test_host.masked = false;
    run_host_frames(5);
    try expect_log_order(&.{"SYNC SEND " ++ field ++ " END\r\n"});
    try std.testing.expectEqual(.idle, std.meta.activeTag(HeldTestLogger.hold.phase));
}

test "the first token after a reset hold clear survives either reset fold" {
    const Host = struct {
        fn poll_after_hold_clear(bits: u32) void {
            if (bits & token == 0) return;
            test_host.after_clear = null;
            test_host.int_raw |= token;
        }

        fn reset_at_sample() void {
            test_host.bus_reset();
            test_host.after_clear = &poll_after_hold_clear;
        }
    };
    for ([_]bool{ false, true }) |reset_at_sample| {
        reset_held_test_logger();
        test_host.set_reading(false);
        init_interrupt();
        HeldTestLogger.log(.info, .default, "FIRST POST-RESET TOKEN", .{});
        if (reset_at_sample) {
            test_host.int_raw |= token;
            test_host.after_status = &Host.reset_at_sample;
        } else {
            test_host.bus_reset();
            test_host.after_clear = &Host.poll_after_hold_clear;
        }
        const runs = test_host.handler_runs;
        test_host.advance(0);
        try std.testing.expectEqual(1, bus_reset.count);
        try std.testing.expectEqual(1, test_host.packet_count);
        try std.testing.expectEqual(.probe_pending, std.meta.activeTag(HeldTestLogger.hold.phase));
        try std.testing.expectEqual(runs + 2, test_host.handler_runs);
        test_host.set_reading(true);
        run_host_frames(110);
        try expect_log_order(&.{"FIRST POST-RESET TOKEN\r\n"});
    }
}

test "TX waiters leave an open raw grant and its wake latches alone" {
    reset_held_test_logger();
    test_host.set_reading(false);
    init_interrupt();
    test_host.frames = false;
    try HeldTestLogger.lock_tx(test_deadline(1));
    test_host.int_raw |= token;
    try std.testing.expect(int_raw() & token != 0);
    HeldTestLogger.log(.info, .default, "AFTER RAW WAIT", .{});
    try std.testing.expectError(error.Busy, HeldTestLogger.lock_tx(test_deadline(1)));
    try std.testing.expectError(error.Timeout, HeldTestLogger.flush(test_deadline(1)));

    test_host.masked = true;
    try std.testing.expectError(error.Busy, HeldTestLogger.flush(test_deadline(1)));
    try std.testing.expect(int_raw() & token != 0);
    try std.testing.expectEqual(reset, int_ena());
    HeldTestLogger.unlock_tx();
    try std.testing.expectEqual(.probe, std.meta.activeTag(HeldTestLogger.hold.phase));
    test_host.masked = false;
    test_host.advance(0);
    try std.testing.expectEqual(.probe_pending, std.meta.activeTag(HeldTestLogger.hold.phase));
    test_host.frames = true;
    test_host.set_reading(true);
    run_host_frames(110);
    try expect_log_order(&.{"AFTER RAW WAIT\r\n"});
}

test "a reset after the readiness fold prevents a stale probe or re-commit" {
    const Reset = struct {
        fn on_sample() void {
            // The readiness fold still sees the old reset count. The
            // subsequent clock read latches reset before the write.
            test_host.bus_reset_at_us = test_host.clock_us() + 1;
        }
    };
    const Case = enum { probe, blind_probe, probe_pending, tx_pending, draining };
    for (std.enums.values(Case)) |case| {
        switch (case) {
            .probe, .blind_probe => {
                reset_held_test_logger();
                test_host.frames = false;
                test_host.set_reading(false);
                if (case == .blind_probe) fifo_flush();
                init_interrupt();
                HeldTestLogger.log(.info, .default, "AFTER LATE RESET", .{});
            },
            .probe_pending, .tx_pending => try start_pending(case == .tx_pending, true, "AFTER LATE RESET"),
            .draining => {
                reset_held_test_logger();
                try ready_service();
                test_host.frames = false;
                test_host.set_reading(false);
                HeldTestLogger.log(.info, .default, "TOUCHED BEFORE RESET", .{});
                HeldTestLogger.log(.info, .default, "AFTER LATE RESET", .{});
            },
        }
        test_host.advance(probe_retry_interval.to_us());
        const packets = test_host.packet_count;
        const retries = test_host.recommits;
        test_host.after_status = &Reset.on_sample;
        test_host.int_raw |= if (case == .probe) token else sof;
        test_host.advance(0);
        try std.testing.expectEqual(1, bus_reset.count);
        try std.testing.expectEqual(packets, test_host.packet_count);
        try std.testing.expectEqual(retries, test_host.recommits);
        try std.testing.expectEqual(.probe, std.meta.activeTag(HeldTestLogger.hold.phase));
        try std.testing.expectEqual(1, HeldTestLogger.hold.lines);
        try std.testing.expectEqual(@as(usize, if (case == .draining) 1 else 0), HeldTestLogger.state.dropped_lines);

        test_host.stall_commit = false;
        test_host.frames = true;
        test_host.set_reading(true);
        run_host_frames(110);
        try expect_log_order(&.{"AFTER LATE RESET\r\n"});
    }
}

test "a closed probe and a detached logger do not run synchronous waiter bodies" {
    reset_held_test_logger();
    test_host.set_reading(false);
    init_interrupt();
    HeldTestLogger.log(.info, .default, "WAIT WITHOUT WORK", .{});
    const runs = test_host.handler_runs;
    const samples = test_host.status_reads;
    test_host.masked = true;
    try std.testing.expectError(error.Busy, HeldTestLogger.flush(test_deadline(3)));
    try std.testing.expectEqual(runs, test_host.handler_runs);
    try std.testing.expectEqual(samples, test_host.status_reads);
    test_host.masked = false;

    const detached = Reenumeration.detach_and_reset();
    for ([_]bool{ false, true }) |masked| {
        test_host.masked = masked;
        HeldTestLogger.log(.info, .default, "DETACHED {s}", .{if (masked) "MASKED" else "UNMASKED"});
        try std.testing.expectError(if (masked) error.Busy else error.Timeout, HeldTestLogger.flush(test_deadline(1)));
        try std.testing.expectError(error.Busy, HeldTestLogger.lock_tx(test_deadline(1)));
        try std.testing.expectEqual(masked, test_host.pended);
    }
    detached.attach();
    test_host.masked = false;
    test_host.set_reading(true);
    run_host_frames(110);
    try expect_log_order(&.{ "WAIT WITHOUT WORK\r\n", "DETACHED UNMASKED\r\n", "DETACHED MASKED\r\n" });
}

test "unmasked flush advances settle and drain without SOF or EMPTY" {
    reset_held_test_logger();
    test_host.frames = false;
    test_host.set_reading(false);
    init_interrupt();
    HeldTestLogger.log(.info, .default, "FLUSH WITHOUT WAKES", .{});
    test_host.set_reading(true);
    try std.testing.expectEqual(.settling, std.meta.activeTag(HeldTestLogger.hold.phase));
    test_host.latch_empty_on_drain = false;
    test_host.tokens = false;
    const runs = test_host.handler_runs;
    try HeldTestLogger.flush(test_deadline(150));
    try std.testing.expect(test_host.handler_runs >= runs + 2);
    try expect_log_order(&.{"FLUSH WITHOUT WAKES\r\n"});
    try std.testing.expectEqual(.idle, std.meta.activeTag(HeldTestLogger.hold.phase));
}

test "an expired flush cannot start a probe or a due settled packet" {
    reset_held_test_logger();
    test_host.frames = false;
    test_host.set_reading(false);
    init_interrupt();
    HeldTestLogger.log(.info, .default, "AFTER DEADLINE", .{});
    test_host.masked = true;
    test_host.set_reading(true);
    try std.testing.expectError(if (test_host.masked) error.Busy else error.Timeout, HeldTestLogger.flush(test_deadline(0)));
    try std.testing.expectEqual(0, test_host.packet_count);

    test_host.masked = false;
    test_host.advance(0);
    try std.testing.expectEqual(.settling, std.meta.activeTag(HeldTestLogger.hold.phase));
    test_host.advance(open_settle.to_us());
    const runs = test_host.handler_runs;
    for ([_]bool{ false, true }) |masked| {
        test_host.masked = masked;
        try std.testing.expectError(if (test_host.masked) error.Busy else error.Timeout, HeldTestLogger.flush(test_deadline(0)));
        try std.testing.expectEqual(1, test_host.packet_count);
        try std.testing.expectEqual(runs, test_host.handler_runs);
        try std.testing.expectEqual(masked, test_host.pended);
    }
    test_host.masked = false;
    try HeldTestLogger.flush(test_deadline(5));
    try expect_log_order(&.{"AFTER DEADLINE\r\n"});
}

test "only the handler can advance a ready in-flight packet" {
    reset_held_test_logger();
    try ready_service();
    test_host.frames = false;
    test_host.latch_empty_on_drain = false;
    test_host.latency_us = 300;
    const payload: [80]u8 = @splat('p');
    HeldTestLogger.log(.info, .default, "IN FLIGHT {s}", .{&payload});
    test_host.advance(400);
    try std.testing.expect(!tx_fifo_full());
    try std.testing.expectEqual(64, HeldTestLogger.irq_state.unit.?.sent);
    const packets = test_host.packet_count;
    const runs = test_host.handler_runs;
    for ([_]bool{ true, false }) |masked| {
        test_host.masked = masked;
        try std.testing.expectError(error.Busy, HeldTestLogger.lock_tx(test_deadline(0)));
        if (masked) {
            try std.testing.expectEqual(packets, test_host.packet_count);
            try std.testing.expectEqual(runs, test_host.handler_runs);
        }
        try std.testing.expectEqual(null, HeldTestLogger.requests.raw);
        try std.testing.expect(!test_host.pended);
    }
    test_host.masked = false;
    try HeldTestLogger.lock_tx(test_deadline(5));
    try expect_log_order(&.{"IN FLIGHT " ++ payload ++ "\r\n"});
    HeldTestLogger.unlock_tx();
}

test "a masked flush leaves the probe token for the handler" {
    const Host = struct {
        fn expire() void {
            test_host.advance(1500);
        }
    };
    reset_held_test_logger();
    test_host.frames = false;
    test_host.set_reading(false);
    init_interrupt();
    HeldTestLogger.log(.info, .default, "PROBE AFTER TIMEOUT", .{});
    test_host.masked = true;
    test_host.set_reading(true);
    test_host.tokens = false;
    test_host.after_status = &Host.expire;
    try std.testing.expectError(error.Busy, HeldTestLogger.flush(test_deadline(1)));
    try std.testing.expect(test_host.after_status != null);
    try std.testing.expectEqual(0, test_host.wr_done_writes);
    try std.testing.expect(int_raw() & token != 0);

    test_host.masked = false;
    test_host.advance(0);
    try std.testing.expectEqual(1, test_host.wr_done_writes);
    try HeldTestLogger.flush(test_deadline(150));
    try expect_log_order(&.{"PROBE AFTER TIMEOUT\r\n"});
}

test "wake acknowledgement precedes readiness even when a drain merges into EMPTY" {
    const Host = struct {
        var drained = false;

        fn during_clear(bits: u32) void {
            if (bits & empty == 0) return;
            std.debug.assert(!test_host.pended);
            std.debug.assert(!test_host.globally_masked());
            test_host.after_clear = null;
            test_host.set_reading(true);
            drained = true;
        }
    };
    reset_held_test_logger();
    try ready_service();
    test_host.frames = false;
    test_host.tokens = false;
    test_host.set_reading(false);
    HeldTestLogger.log(.info, .default, "LAST DRAIN", .{});
    try std.testing.expect(HeldTestLogger.irq_state.unit.?.final);

    test_host.masked = true;
    test_host.int_raw |= empty;
    test_host.after_clear = &Host.during_clear;
    Host.drained = false;
    try std.testing.expectError(error.Busy, HeldTestLogger.flush(test_deadline(1)));
    try std.testing.expect(!Host.drained);
    test_host.masked = false;
    test_host.advance(0);
    try std.testing.expect(Host.drained);
    try std.testing.expect(HeldTestLogger.hold.phase == .idle);
    try std.testing.expectEqual(0, HeldTestLogger.hold.lines);
    try expect_log_order(&.{"LAST DRAIN\r\n"});
}

test "handler retries and stall recovery revalidate full regardless of the wake source" {
    const Host = struct {
        var drained = false;

        fn drain_after_full_sample() void {
            std.debug.assert(int_raw() & (empty | token | sof) == 0);
            std.debug.assert(tx_fifo_full());
            drained = true;
            test_host.set_reading(true);
        }
    };
    const Phase = enum { probe, probe_pending, tx_pending, draining };
    const cases = [_]struct { phase: Phase, wake_bits: u32 }{
        .{ .phase = .probe, .wake_bits = empty | sof },
        .{ .phase = .probe, .wake_bits = sof },
        .{ .phase = .probe_pending, .wake_bits = token },
        .{ .phase = .tx_pending, .wake_bits = 0 }, // Software pend alone.
        .{ .phase = .draining, .wake_bits = empty | sof },
        .{ .phase = .draining, .wake_bits = 0 },
    };
    for (cases) |case| {
        const phase = case.phase;
        reset_held_test_logger();
        if (phase == .draining) try ready_service();
        test_host.frames = false;
        test_host.tokens = false;
        test_host.latch_empty_on_drain = false;
        test_host.set_reading(false);
        if (phase != .draining) {
            fifo_flush();
            init_interrupt();
        }
        HeldTestLogger.log(.info, .default, "DRAIN AT RETRY", .{});
        const now = tx_clock.get_time_since_boot();
        switch (phase) {
            .probe => {},
            .probe_pending => {
                HeldTestLogger.hold.phase = .{ .probe_pending = now };
                // The first poll has already established the retry spacing.
                HeldTestLogger.hold.polled_at = now;
            },
            .tx_pending => HeldTestLogger.hold.phase = .{ .tx_pending = now },
            .draining => try std.testing.expect(HeldTestLogger.irq_state.unit.?.final),
        }

        test_host.masked = true;
        test_host.advance(if (phase == .draining) packet_timeout.to_us() else probe_retry_interval.to_us());
        const commits = test_host.wr_done_writes;
        test_host.int_raw &= ~(empty | token | sof);
        test_host.int_raw |= case.wake_bits;
        test_host.pended = case.wake_bits == 0;
        Host.drained = false;
        test_host.after_status = &Host.drain_after_full_sample;
        test_host.pended = true;
        test_host.masked = false;
        test_host.advance(0);
        try std.testing.expect(Host.drained);
        try std.testing.expectEqual(null, test_host.after_status);
        try std.testing.expectEqual(commits, test_host.wr_done_writes);
        try std.testing.expectEqual(0, HeldTestLogger.state.dropped_lines);
        try std.testing.expect(!test_host.pended);
    }
}

test "a software-pend handler run skips the re-commit after a drain and wakes again" {
    const Host = struct {
        var runs: usize = 0;
        var sole_source = false;
        var drained = false;
        var pended_after_first: ?bool = null;

        fn handler() void {
            const first = runs == 0;
            runs += 1;
            if (first) test_host.before_source_status = &check_source;
            dispatch_service_interrupt(HeldTestLogger);
            if (first) pended_after_first = test_host.pended;
        }

        fn check_source() void {
            sole_source = test_host.pended and test_host.int_raw & test_host.int_ena == 0;
            test_host.after_status = &drain_after_full_sample;
        }

        fn drain_after_full_sample() void {
            // The run consumed the initial pend before sampling.
            std.debug.assert(!test_host.pended);
            std.debug.assert(tx_fifo_full());
            drained = true;
            test_host.set_reading(true);
        }
    };
    const Phase = enum { tx_pending, draining };
    for ([_]Phase{ .tx_pending, .draining }) |phase| {
        reset_held_test_logger();
        if (phase == .draining) try ready_service();
        test_host.frames = false;
        test_host.tokens = false;
        test_host.latch_empty_on_drain = false;
        test_host.set_reading(false);
        if (phase != .draining) {
            fifo_flush();
            init_interrupt();
        }
        HeldTestLogger.log(.info, .default, "DRAIN AT HANDLER RETRY", .{});
        switch (phase) {
            .tx_pending => HeldTestLogger.hold.phase = .{ .tx_pending = tx_clock.get_time_since_boot() },
            .draining => try std.testing.expect(HeldTestLogger.irq_state.unit.?.final),
        }

        test_host.masked = true;
        test_host.advance(if (phase == .draining) packet_timeout.to_us() else probe_retry_interval.to_us());
        const commits = test_host.wr_done_writes;
        test_host.int_raw &= ~(empty | token | sof);
        test_host.pended = true;
        test_host.handler = &Host.handler;
        Host.runs = 0;
        Host.sole_source = false;
        Host.drained = false;
        Host.pended_after_first = null;
        test_host.masked = false;
        test_host.advance(0);
        try std.testing.expect(Host.sole_source);
        try std.testing.expect(Host.drained);
        try std.testing.expectEqual(true, Host.pended_after_first);
        // The follow-up wake runs the body again, which sees the drain.
        try std.testing.expectEqual(2, Host.runs);
        try std.testing.expectEqual(null, test_host.after_status);
        try std.testing.expectEqual(commits, test_host.wr_done_writes);
        try std.testing.expectEqual(0, HeldTestLogger.state.dropped_lines);
        try std.testing.expect(!test_host.pended);
        try std.testing.expectEqual(@as(usize, if (phase == .draining) 0 else 1), HeldTestLogger.hold.lines);
    }
}

test "a closed-port burst publishes every line and drop without FIFO work" {
    const Reentrant = struct {
        pub fn format(_: @This(), out: *std.Io.Writer) std.Io.Writer.Error!void {
            // The nested producer drops while this producer holds its claim.
            HeldTestLogger.log(.info, .default, "BUSY DROP", .{});
            return out.writeByte('r');
        }
    };

    const Unformattable = struct {
        pub fn format(_: @This(), _: *std.Io.Writer) std.Io.Writer.Error!void {
            return error.WriteFailed;
        }
    };

    for ([_]bool{ false, true }) |masked| {
        reset_held_test_logger();
        test_host.set_reading(false);
        init_interrupt();
        test_host.masked = masked;
        const runs = test_host.handler_runs;
        HeldTestLogger.log(.info, .default, "ARM TOKEN", .{});
        HeldTestLogger.log(.info, .default, "REENTRANT {f}", .{Reentrant{}});
        HeldTestLogger.log(.info, .default, "INCOMPLETE {f}", .{Unformattable{}});
        try std.testing.expectEqual(2, HeldTestLogger.state.dropped_lines);
        for (0..32) |index| {
            HeldTestLogger.log(.info, .default, "BURST {d}", .{index});
        }
        const drops = HeldTestLogger.state.dropped_lines;
        try std.testing.expect(drops > 1);
        try std.testing.expect(HeldTestLogger.hold.lines > 2);
        try std.testing.expectEqual(0, test_host.packet_count);
        try std.testing.expectEqual(runs + @as(usize, if (masked) 0 else 36), test_host.handler_runs);
        test_host.masked = false;
        test_host.advance(0);
        try std.testing.expectEqual(runs + @as(usize, if (masked) 1 else 36), test_host.handler_runs);
        try std.testing.expectEqual(reset | token, int_ena());

        test_host.set_reading(true);
        run_host_frames(110);
        try expect_log_order(&.{ "ARM TOKEN\r\n", "REENTRANT r\r\n", "BURST 0\r\n" });
        try std.testing.expectEqual(0, HeldTestLogger.state.dropped_lines);
        try std.testing.expectEqual(0, HeldTestLogger.hold.lines);
    }
}

test "a cancelled raw request lets a producer wait for space again" {
    reset_held_test_logger();
    try ready_service();
    test_host.frames = false;
    test_host.latch_empty_on_drain = false;
    test_host.latency_us = 700;
    const original: [150]u8 = @splat('a');
    const next: [120]u8 = @splat('b');
    HeldTestLogger.log(.info, .default, "FIRST {s}", .{&original});
    try std.testing.expectError(error.Busy, HeldTestLogger.lock_tx(test_deadline(1)));
    try std.testing.expectEqual(128, HeldTestLogger.irq_state.unit.?.sent);
    try std.testing.expectEqual(null, HeldTestLogger.requests.raw);

    const runs = test_host.handler_runs;
    HeldTestLogger.log(.info, .default, "SECOND {s}", .{&next});
    try std.testing.expectEqual(0, HeldTestLogger.state.dropped_lines);
    try std.testing.expect(test_host.handler_runs > runs);
    try HeldTestLogger.flush(test_deadline(10));
    try expect_log_order(&.{ "FIRST " ++ original ++ "\r\n", "SECOND " ++ next ++ "\r\n" });
}

test "a service formatter can reserve a contiguous span larger than its staging buffer" {
    const Record = struct {
        pub fn format(_: @This(), out: *std.Io.Writer) std.Io.Writer.Error!void {
            try out.writeAll("KEEP");
            const reserved = try out.writableSlicePreserve("KEEP".len, 80);
            @memset(reserved, 'x');
            try out.writeAll("END");
        }
    };
    reset_held_test_logger();
    test_host.set_reading(false);
    init_interrupt();
    HeldTestLogger.log(.info, .default, "{f}", .{Record{}});
    try std.testing.expectEqual(1, HeldTestLogger.hold.lines);
    try std.testing.expectEqual(0, HeldTestLogger.state.dropped_lines);
    test_host.set_reading(true);
    run_host_frames(110);
    const payload: [80]u8 = @splat('x');
    try expect_log_order(&.{"KEEP" ++ payload ++ "END\r\n"});
}

test "service backpressure preserves a stateful formatter's first result" {
    const Record = struct {
        calls: usize = 0,
        text: []const u8 = "ORIGINAL",
        const suffix: [100]u8 = @splat('x');

        pub fn format(self: *@This(), w: *std.Io.Writer) std.Io.Writer.Error!void {
            self.calls += 1;
            defer self.text = "CHANGED";
            try w.writeAll(self.text);
            try w.writeAll(&suffix);
        }
    };
    for ([_]bool{ false, true }) |masked| {
        reset_held_test_logger();
        try ready_service();
        test_host.frames = false;
        test_host.latch_empty_on_drain = false;
        test_host.latency_us = 700;
        const first: [150]u8 = @splat('a');
        HeldTestLogger.log(.info, .default, "BEFORE {s}", .{&first});
        try std.testing.expect(HeldTestLogger.irq_state.unit != null);
        const packets = test_host.packet_count;
        test_host.masked = masked;
        var message: Record = .{};
        HeldTestLogger.log(.info, .default, "RECORD {f}", .{&message});
        try std.testing.expectEqual(1, message.calls);
        try std.testing.expectEqual(@as(usize, if (masked) 1 else 0), HeldTestLogger.state.dropped_lines);
        if (masked) {
            try std.testing.expectEqual(packets, test_host.packet_count);
        } else {
            try std.testing.expect(test_host.packet_count > packets);
        }
        test_host.masked = false;
        try HeldTestLogger.flush(test_deadline(20));
        if (masked) {
            try expect_log_order(&.{ "BEFORE " ++ first ++ "\r\n", "lost at most 1 lines" });
            try std.testing.expect(std.mem.indexOf(u8, test_host.output(), "RECORD ") == null);
        } else {
            try expect_log_order(&.{ "BEFORE " ++ first ++ "\r\n", "RECORD ORIGINAL" ++ Record.suffix ++ "\r\n" });
        }
        try std.testing.expectEqual(1, message.calls);
        try std.testing.expect(std.mem.indexOf(u8, test_host.output(), "CHANGED") == null);
    }
}

test "fatal service on a full boot FIFO recovers once across repeated takeover" {
    reset_held_test_logger();
    test_host.set_reading(false);
    fifo_flush();
    init_interrupt();
    try std.testing.expect(!boot_tx_checked);

    HeldTestLogger.prepare_panic();
    try std.testing.expectEqual(0, test_host.recommits);
    HeldTestLogger.log(.err, .default, "TRAP", .{});
    try std.testing.expectEqual(1, test_host.recommits);
    try std.testing.expect(HeldTestLogger.state.host_stalled);

    const after_trap = test_host.clock_us();
    HeldTestLogger.prepare_panic();
    HeldTestLogger.log(.err, .default, "FATAL", .{});
    try std.testing.expectEqual(after_trap, test_host.clock_us());
    try std.testing.expectEqual(1, test_host.recommits);
    try std.testing.expectEqual(0, test_host.output().len);
}

test "fatal takeover accounts for a line or report when reset destroys its final packet" {
    const Reset = struct {
        fn at_drain_sample() void {
            test_host.int_raw |= reset;
        }
    };
    for ([_]bool{ false, true }) |report_in_flight| {
        for ([_]bool{ false, true }) |latch_at_sample| {
            reset_held_test_logger();
            try ready_service();
            test_host.frames = false;
            test_host.latency_us = 500;
            if (report_in_flight) HeldTestLogger.state.dropped_lines = 3;
            HeldTestLogger.log(.info, .default, "ABANDONED", .{});
            if (report_in_flight) {
                test_host.advance(500);
            } else {
                HeldTestLogger.log(.info, .default, "ALSO ABANDONED", .{});
            }
            const unit = HeldTestLogger.irq_state.unit.?;
            try std.testing.expect(unit.final);
            try std.testing.expectEqual(@as(usize, if (report_in_flight) 3 else 0), unit.report_count);
            try std.testing.expect(tx_fifo_full());

            test_host.set_reading(false);
            const packets = test_host.packet_count;
            test_host.bus_reset();
            if (latch_at_sample) {
                // Model the FIFO becoming ready before the reset is visible.
                clear_interrupts(reset);
                test_host.after_status = &Reset.at_drain_sample;
            }
            HeldTestLogger.prepare_panic();
            try std.testing.expectEqual(null, test_host.after_status);
            try std.testing.expectEqual(0, int_raw() & reset);
            try std.testing.expectEqual(packets, test_host.packet_count);
            try std.testing.expectEqual(0, test_host.recommits);
            try std.testing.expectEqual(0, HeldTestLogger.hold.lines);
            try std.testing.expectEqual(@as(usize, if (report_in_flight) 4 else 2), HeldTestLogger.state.dropped_lines);

            // The pre-reset unit was not confirmed. A later fatal write is
            // independent of the canceled replay and can report its loss.
            HeldTestLogger.prepare_panic();
            test_host.set_reading(true);
            HeldTestLogger.log(.err, .default, "FATAL", .{});
            try expect_log_order(&.{ "FATAL\r\n", if (report_in_flight) "lost at most 4 lines" else "lost at most 2 lines" });
            try std.testing.expectEqual(0, HeldTestLogger.state.dropped_lines);
            try std.testing.expectEqual(0, test_host.recommits);
        }
    }
}

test "fatal takeover confirms a final loss report that drains during replay" {
    reset_held_test_logger();
    try ready_service();
    test_host.frames = false;
    test_host.latency_us = 500;
    HeldTestLogger.state.dropped_lines = 3;
    HeldTestLogger.log(.info, .default, "QUEUED", .{});
    test_host.advance(500);
    const unit = HeldTestLogger.irq_state.unit.?;
    try std.testing.expect(unit.final);
    try std.testing.expectEqual(3, unit.report_count);
    try std.testing.expect(tx_fifo_full());

    HeldTestLogger.prepare_panic();
    try std.testing.expectEqual(0, HeldTestLogger.state.dropped_lines);
    try std.testing.expectEqual(0, HeldTestLogger.hold.lines);
    HeldTestLogger.log(.err, .default, "FATAL", .{});
    try expect_log_order(&.{ "lost at most 3 lines", "QUEUED\r\n", "FATAL\r\n" });
    try std.testing.expectEqual(1, std.mem.count(u8, test_host.output(), "lost at most"));
    try std.testing.expectEqual(0, HeldTestLogger.state.dropped_lines);
}

test "a reset at the final drain of a fatal loss report leaves its count owed" {
    const Reset = struct {
        var at_drain_sample = false;

        fn latch() void {
            test_host.int_raw |= reset;
        }

        // Only a report's final packet is short enough to need WR_DONE.
        fn before_write(kind: test_host.ServiceWrite) void {
            const unit = HeldTestLogger.irq_state.unit orelse return;
            if (kind != .wr_done or unit.report_count == 0) return;
            test_host.before_service_write = null;
            if (at_drain_sample) test_host.after_status = &latch else test_host.after_commit = &latch;
        }
    };
    for ([_]bool{ false, true }) |at_drain_sample| {
        reset_held_test_logger();
        try ready_service();
        test_host.frames = false;
        HeldTestLogger.state.dropped_lines = 3;
        HeldTestLogger.prepare_panic();
        try std.testing.expectEqual(3, HeldTestLogger.state.dropped_lines);

        // The host reads each packet at commit, so only the reset check
        // keeps the drained final packet from confirming the report.
        Reset.at_drain_sample = at_drain_sample;
        test_host.before_service_write = &Reset.before_write;
        HeldTestLogger.log(.err, .default, "FATAL", .{});
        try std.testing.expectEqual(null, test_host.before_service_write);
        try std.testing.expectEqual(null, test_host.after_status);
        try std.testing.expectEqual(null, test_host.after_commit);
        try expect_log_order(&.{ "FATAL\r\n", "lost at most 3 lines since last confirmed report]\r\n" });
        try std.testing.expectEqual(null, HeldTestLogger.irq_state.unit);
        try std.testing.expectEqual(3, HeldTestLogger.state.dropped_lines);

        HeldTestLogger.log(.err, .default, "NEXT", .{});
        try expect_log_order(&.{ "FATAL\r\n", "lost at most 3 lines", "NEXT\r\n", "lost at most 3 lines" });
        try std.testing.expectEqual(0, HeldTestLogger.state.dropped_lines);
    }
}

test "a reset during the clock read after a free sample voids confirmation" {
    const Reset = struct {
        fn at_sample() void {
            test_host.bus_reset_at_us = test_host.clock_us() + 1;
        }
    };
    reset_held_test_logger();
    try ready_service();
    test_host.frames = false;
    test_host.latency_us = 500;
    HeldTestLogger.log(.info, .default, "FINAL BEFORE RESET", .{});
    try std.testing.expect(HeldTestLogger.irq_state.unit.?.final);

    test_host.after_status = &Reset.at_sample;
    test_host.advance(500);
    try std.testing.expectEqual(1, bus_reset.count);
    try std.testing.expectEqual(.probe, std.meta.activeTag(HeldTestLogger.hold.phase));
    try std.testing.expectEqual(1, HeldTestLogger.state.dropped_lines);
}

test "a reset during the unlock clock read voids the raw readiness sample" {
    const Reset = struct {
        fn at_sample() void {
            test_host.bus_reset_at_us = test_host.clock_us() + 1;
        }
    };
    reset_held_test_logger();
    try ready_service();
    test_host.set_reading(false);
    try HeldTestLogger.lock_tx(test_deadline(1));
    test_host.masked = true;
    HeldTestLogger.raw_write('x');
    HeldTestLogger.raw_flush();
    HeldTestLogger.log(.info, .default, "PRESERVED ON UNLOCK", .{});
    test_host.after_status = &Reset.at_sample;
    HeldTestLogger.unlock_tx();
    try std.testing.expectEqual(0, bus_reset.count);
    test_host.masked = false;
    test_host.advance(0);
    try std.testing.expectEqual(1, bus_reset.count);
    try std.testing.expectEqual(.probe, std.meta.activeTag(HeldTestLogger.hold.phase));
    try std.testing.expect(!HeldTestLogger.irq_state.raw_granted);
    try std.testing.expectEqual(0, HeldTestLogger.state.dropped_lines);
    try std.testing.expectEqual(1, HeldTestLogger.hold.lines);

    test_host.masked = false;
    test_host.set_reading(true);
    run_host_frames(110);
    try expect_log_order(&.{"PRESERVED ON UNLOCK\r\n"});
}

test "a recursive fatal formatter cannot borrow the logger writer" {
    const Nested = struct {
        pub fn format(_: @This(), out: *std.Io.Writer) std.Io.Writer.Error!void {
            try out.writeAll("BEFORE ");
            const guard = HeldTestLogger.writer.guard.?;
            const start = HeldTestLogger.writer.panic_start_us;
            const buffered = out.end;
            const writes = test_host.byte_writes;
            HeldTestLogger.log(.err, .default, "NESTED DIAGNOSTIC", .{});
            std.debug.assert(HeldTestLogger.state.busy);
            std.debug.assert(HeldTestLogger.writer.guard == guard);
            std.debug.assert(HeldTestLogger.writer.panic_start_us == start);
            std.debug.assert(out.end == buffered);
            std.debug.assert(test_host.byte_writes == writes);
            try out.writeAll("AFTER");
        }
    };

    reset_held_test_logger();
    init_interrupt();
    HeldTestLogger.prepare_panic();
    HeldTestLogger.log(.err, .default, "OUTER {f}", .{Nested{}});
    try std.testing.expectEqual(0, HeldTestLogger.state.dropped_lines);
    try std.testing.expectEqual(null, HeldTestLogger.writer.guard);
    try std.testing.expect(!HeldTestLogger.state.busy);
    try std.testing.expectEqual(3, test_host.packet_count);
    HeldTestLogger.log(.err, .default, "NEXT", .{});
    try expect_log_order(&.{ "OUTER BEFORE AFTER\r\n", "lost at most 1 lines", "NEXT\r\n" });
    try std.testing.expect(std.mem.indexOf(u8, test_host.output(), "NESTED DIAGNOSTIC") == null);
}

test "a zero-deadline thread grant completes in the reset hold run" {
    reset_held_test_logger();
    try ready_service();
    test_host.set_reading(false);
    test_host.masked = true;
    test_host.bus_reset();
    const bytes = test_host.byte_writes;
    const commits = test_host.wr_done_writes;

    try HeldTestLogger.flush(test_deadline(0));
    try std.testing.expect(int_raw() & reset != 0);
    try std.testing.expectError(error.Busy, HeldTestLogger.lock_tx(test_deadline(0)));
    test_host.masked = false;
    try HeldTestLogger.lock_tx(test_deadline(0));
    try std.testing.expectEqual(1, bus_reset.count);
    try std.testing.expectEqual(.probe, std.meta.activeTag(HeldTestLogger.hold.phase));
    try std.testing.expect(HeldTestLogger.irq_state.raw_granted);
    try std.testing.expect(!test_host.pended);
    try std.testing.expectEqual(bytes, test_host.byte_writes);
    try std.testing.expectEqual(commits, test_host.wr_done_writes);
    try std.testing.expectEqual(reset, int_ena());

    HeldTestLogger.log(.info, .default, "HELD UNTIL UNLOCK", .{});
    HeldTestLogger.unlock_tx();
    test_host.masked = false;
    test_host.set_reading(true);
    run_host_frames(110);
    try expect_log_order(&.{"HELD UNTIL UNLOCK\r\n"});
}

test "service reset guards suppress FIFO writes at each packet boundary" {
    const Reset = struct {
        var kind: test_host.ServiceWrite = .byte;
        var bytes: usize = 0;

        fn before_write(next: test_host.ServiceWrite) void {
            if (next != kind or test_host.byte_writes != bytes) return;
            test_host.before_service_write = null;
            test_host.set_reading(false);
            test_host.bus_reset();
        }
    };
    const field: [45]u8 = @splat('x'); // With prefix and CRLF, exactly one full packet.
    const short = "SHORT";
    const short_bytes = "[0.000000] info: ".len + short.len + 2;
    const report_bytes = "\r\n[usb logger: lost at most 3 lines since last confirmed report]\r\n".len;
    const Case = struct {
        kind: test_host.ServiceWrite,
        accepted_bytes: usize,
        accepted_packets: usize = 0,
        text: []const u8 = &field,
        report_count: usize = 0,
        expected_lines: usize = 0,
        expected_drops: usize = 1,
    };
    for ([_]Case{
        .{ .kind = .byte, .accepted_bytes = 0, .expected_lines = 1, .expected_drops = 0 },
        .{ .kind = .byte, .accepted_bytes = 3 },
        .{ .kind = .byte, .accepted_bytes = 63 },
        .{ .kind = .wr_done, .accepted_bytes = short_bytes, .text = short },
        .{ .kind = .wr_done, .accepted_bytes = 64, .accepted_packets = 1 },
        .{
            .kind = .wr_done,
            .accepted_bytes = report_bytes,
            .accepted_packets = 1,
            .text = "AFTER REPORT",
            .report_count = 3,
            .expected_lines = 1,
            .expected_drops = 3,
        },
    }) |case| {
        reset_held_test_logger();
        try ready_service();
        HeldTestLogger.state.dropped_lines = case.report_count;
        const bytes = test_host.byte_writes;
        const commits = test_host.wr_done_writes;
        const packets = test_host.packet_count;
        Reset.kind = case.kind;
        Reset.bytes = bytes + case.accepted_bytes;
        test_host.before_service_write = &Reset.before_write;

        HeldTestLogger.log(.info, .default, "{s}", .{case.text});

        try std.testing.expectEqual(null, test_host.before_service_write);
        try std.testing.expectEqual(bytes + case.accepted_bytes, test_host.byte_writes);
        try std.testing.expectEqual(commits, test_host.wr_done_writes);
        try std.testing.expectEqual(packets + case.accepted_packets, test_host.packet_count);
        try std.testing.expectEqual(1, bus_reset.count);
        try std.testing.expectEqual(.probe, std.meta.activeTag(HeldTestLogger.hold.phase));
        try std.testing.expectEqual(case.expected_lines, HeldTestLogger.hold.lines);
        try std.testing.expectEqual(case.expected_drops, HeldTestLogger.state.dropped_lines);
        try std.testing.expectEqual(null, HeldTestLogger.irq_state.unit);

        test_host.set_reading(true);
        run_host_frames(110);
        if (case.report_count != 0) {
            try expect_log_order(&.{ "[usb logger: lost at most 3 lines since last confirmed report]\r\n", "AFTER REPORT\r\n" });
        } else if (case.expected_lines != 0) {
            try expect_log_order(&.{field ++ "\r\n"});
        } else {
            try expect_log_order(&.{"[usb logger: lost at most 1 lines since last confirmed report]\r\n"});
        }
        try std.testing.expectEqual(0, HeldTestLogger.hold.lines);
        try std.testing.expectEqual(0, HeldTestLogger.state.dropped_lines);
    }
}

test "service context gates and publication ordering" {
    const Check = struct {
        var visited: bool = false;
        var expected_active: bool = false;
        var published: bool = false;
        var expected_mask: bool = false;

        fn under_mask() void {
            const cs = test_host.interrupt.enter_critical_section();
            defer cs.leave();
            deferred_calls();
        }

        fn on_pend(pending: bool) void {
            if (!pending) return;
            std.debug.assert(test_host.globally_masked());
            std.debug.assert(HeldTestLogger.hold.lines != 0);
            std.debug.assert(!HeldTestLogger.state.busy);
            published = true;
            test_host.after_pend = null;
        }

        fn deferred_calls() void {
            const writes = test_host.byte_writes;
            const commits = test_host.wr_done_writes;
            const runs = test_host.handler_service_runs;
            std.debug.assert(HeldTestLogger.body_active == expected_active);
            std.debug.assert(test_host.globally_masked() == expected_mask);
            test_host.higher_handler = !test_host.globally_masked();
            defer test_host.higher_handler = false;
            test_host.after_pend = &on_pend;
            HeldTestLogger.log(.info, .default, "PUBLISHED FROM CALLER", .{});
            std.debug.assert(published);
            const limit: Deadline = .no_deadline;
            std.testing.expectError(error.Busy, HeldTestLogger.flush(limit)) catch unreachable;
            std.testing.expectError(error.Busy, HeldTestLogger.lock_tx(limit)) catch unreachable;
            std.testing.expectError(error.Busy, HeldTestLogger.write_blocking("raw", limit)) catch unreachable;
            fold_bus_reset();
            init_interrupt();
            std.debug.assert(wait_for_host(.from_ms(1), null));
            std.debug.assert(test_host.pended);
            std.debug.assert(test_host.handler_service_runs == runs);
            std.debug.assert(test_host.byte_writes == writes and test_host.wr_done_writes == commits);
            visited = true;
        }
    };

    for ([_]enum { masked, handler_idle, handler_active, masked_active }{ .masked, .handler_idle, .handler_active, .masked_active }) |context| {
        reset_held_test_logger();
        try ready_service();
        Check.visited = false;
        Check.published = false;
        Check.expected_active = context == .handler_active or context == .masked_active;
        Check.expected_mask = context == .masked or context == .masked_active;
        test_host.bus_reset();
        switch (context) {
            .masked => {
                test_host.masked = true;
                Check.deferred_calls();
                test_host.masked = false;
            },
            .handler_idle => Check.deferred_calls(),
            .handler_active, .masked_active => {
                test_host.after_status = if (context == .masked_active) &Check.under_mask else &Check.deferred_calls;
                test_host.advance(0);
            },
        }
        try std.testing.expect(Check.visited);
        try HeldTestLogger.flush(test_deadline(150));
        try expect_log_order(&.{"PUBLISHED FROM CALLER\r\n"});
        try HeldTestLogger.lock_tx(test_deadline(10));
        HeldTestLogger.raw_write('R');
        HeldTestLogger.raw_flush();
        HeldTestLogger.unlock_tx();
        try std.testing.expectEqual(3, try HeldTestLogger.write_blocking("AW\n", test_deadline(10)));
    }
}

test "fatal takeover refuses a preempted body or an unapplied request" {
    const Takeover = struct {
        fn during_write(_: test_host.ServiceWrite) void {
            test_host.before_service_write = null;
            std.debug.assert(HeldTestLogger.body_active);
            std.debug.assert(!test_host.globally_masked());
            test_host.masked = true;
            HeldTestLogger.prepare_panic();
        }
    };
    for ([_]enum { active_body, detach, unlock }{ .active_body, .detach, .unlock }) |reason| {
        reset_held_test_logger();
        try ready_service();
        const sends = test_host.packet_count;
        const writes = test_host.byte_writes;
        if (reason == .active_body) {
            test_host.before_service_write = &Takeover.during_write;
            HeldTestLogger.log(.info, .default, "DO NOT REPLAY", .{});
        } else {
            if (reason == .unlock) try HeldTestLogger.lock_tx(test_deadline(0));
            test_host.masked = true;
            HeldTestLogger.log(.info, .default, "DO NOT REPLAY", .{});
            if (reason == .unlock) {
                HeldTestLogger.unlock_tx();
                try std.testing.expect(HeldTestLogger.requests.raw_mark != HeldTestLogger.irq_state.raw_applied);
            } else {
                _ = HeldTestLogger.change_hold(.detach_request, true);
                try std.testing.expect(!HeldTestLogger.irq_state.detached);
            }
            HeldTestLogger.prepare_panic();
        }
        try std.testing.expect(HeldTestLogger.panic_mode);
        try std.testing.expectEqual(sends, test_host.packet_count);
        try std.testing.expectEqual(writes, test_host.byte_writes);
        try std.testing.expectEqual(1, HeldTestLogger.state.dropped_lines);
        try std.testing.expectEqual(0, HeldTestLogger.hold.lines);
    }
}

test "detach and reconnect defer the hold from a masked caller or a preempting handler" {
    const Check = struct {
        var reconnecting = false;
        var ran = false;

        fn exercise() void {
            test_host.higher_handler = !test_host.globally_masked();
            defer test_host.higher_handler = false;
            const previous = HeldTestLogger.irq_state.hold_applied;
            const runs = test_host.handler_service_runs;
            if (reconnecting) {
                _ = reconnect(.{}) catch @panic("no radio is live in this test");
            } else {
                const detached = Reenumeration.detach_and_reset();
                std.debug.assert(!test_host.pads_enabled);
                std.debug.assert(!HeldTestLogger.irq_state.detached);
                detached.attach();
            }
            std.debug.assert(test_host.pads_enabled);
            std.debug.assert(test_host.pended);
            std.debug.assert(HeldTestLogger.requests.hold.mark != previous);
            std.debug.assert(HeldTestLogger.irq_state.hold_applied == previous);
            std.debug.assert(test_host.handler_service_runs == runs);
            ran = true;
        }
    };
    for ([_]bool{ false, true }) |reconnecting| {
        for ([_]enum { masked, handler_idle, handler_active }{ .masked, .handler_idle, .handler_active }) |context| {
            reset_held_test_logger();
            try ready_service();
            Check.reconnecting = reconnecting;
            Check.ran = false;
            switch (context) {
                .masked => {
                    test_host.masked = true;
                    Check.exercise();
                    test_host.masked = false;
                },
                .handler_idle => Check.exercise(),
                .handler_active => {
                    test_host.after_status = &Check.exercise;
                    HeldTestLogger.pend();
                },
            }
            try std.testing.expect(Check.ran);
            test_host.advance(0);
            try std.testing.expectEqual(HeldTestLogger.requests.hold.mark, HeldTestLogger.irq_state.hold_applied);
            try std.testing.expect(!HeldTestLogger.irq_state.detached);
            try std.testing.expect(HeldTestLogger.hold.phase == .probe);
        }
    }
}

test "primary ownership guard precedes every owned USB boundary" {
    const source = @embedFile("usb_serial_jtag.zig");
    // Explicit complete production entry inventory. Indentation distinguishes
    // Writer and RingWriter vtable methods with otherwise identical signatures.
    // Pure caller-owned Writer.init/discard intentionally remain unrestricted.
    const entries = [_][]const u8{
        "\npub fn fold_bus_reset() void {",
        "\npub inline fn service_body_active() bool {",
        "\npub fn init() InitError!void {",
        "\npub noinline fn init_interrupt() void {",
        "\npub fn interrupt_handler(_: *microzig.cpu.TrapFrame) callconv(.c) void {",
        "\nfn dispatch_service_interrupt(comptime Active: type) void {",
        "\n    pub fn detach_and_reset() Reenumeration {",
        "\n    pub noinline fn attach(self: Reenumeration) void {",
        "\n    pub fn admit_sleep(policy: @import(\"sleep_usb_policy.zig\").Policy) error{UsbSerialJtagActive}!SleepAdmission {",
        "\n    pub fn begin_admitted(admission: SleepAdmission, options: ReattachOptions, account_for_host: bool) RadioError!Disconnect {",
        "\n    pub fn begin(options: ReattachOptions, account_for_host: bool) RadioError!Disconnect {",
        "\n    pub noinline fn drop_pads(self: *Disconnect) linksection(\".ram_text\") void {",
        "\n    pub fn finish(self: Disconnect, clock_good: bool) ?bool {",
        "\npub fn wait_for_host(timeout: microzig.drivers.time.Duration, attachment: ?*Attachment) bool {",
        "\npub fn reconnect(options: ReattachOptions) RadioError!?bool {",
        "\npub fn tx_fifo_full() linksection(call_text) bool {",
        "\npub fn tx_fifo_flush() void {",
        "\npub fn tx_fifo_write(byte: u8) void {",
        "\npub fn rx_fifo_available() bool {",
        "\npub fn rx_fifo_read() u8 {",
        "\npub fn read(buffer: []u8) usize {",
        "\npub fn read_blocking(buffer: []u8, deadline: Deadline) error{Timeout}!usize {",
        "\n    pub fn full(_: *TxWait) bool {",
        "\n    pub fn expired(self: *TxWait) bool {",
        "\n    pub fn release_stuck(self: *TxWait) void {",
        "\n    pub fn full(_: *DiagnosticWait) bool {",
        "\n    pub fn expired(self: *DiagnosticWait) bool {",
        "\n    pub fn release_stuck(_: *DiagnosticWait) void {",
        "\npub fn lock_tx(deadline: Deadline) error{Busy}!void {",
        "\npub fn unlock_tx() void {",
        "\npub fn write_blocking(data: []const u8, deadline: Deadline) error{ Timeout, Busy }!usize {",
        "\n    fn flush(w: *std.Io.Writer) std.Io.Writer.Error!void {",
        "\n    fn rebase(w: *std.Io.Writer, preserve: usize, capacity: usize) std.Io.Writer.Error!void {",
        "\n    fn drain(w: *std.Io.Writer, data: []const []const u8, splat: usize) std.Io.Writer.Error!usize {",
        "\n        pub fn prepare_panic() void {",
        "\n        pub fn is_panicking() bool {",
        "\n        fn service() void {",
        "\n            fn drain(w: *std.Io.Writer, data: []const []const u8, splat: usize) std.Io.Writer.Error!usize {",
        "\n            fn rebase(w: *std.Io.Writer, preserve: usize, capacity: usize) std.Io.Writer.Error!void {",
        "\n        fn write_blocking(data: []const u8, deadline: Deadline) error{ Timeout, Busy }!usize {",
        "\n        pub noinline fn flush(deadline: Deadline) error{ Busy, Timeout }!void {",
        "\n        pub fn log(",
        "\n        pub fn write_diagnostic(line: []const u8, timeout: microzig.drivers.time.Duration) error{ Busy, Timeout }!void {",
    };
    for (entries) |entry| {
        const start = std.mem.indexOf(u8, source, entry) orelse return error.MissingEntry;
        try std.testing.expect(std.mem.indexOfPos(u8, source, start + entry.len, entry) == null);
        const body = std.mem.indexOf(u8, source[start..], " {\n") orelse return error.MissingBody;
        const first_statement = std.mem.trimStart(u8, source[start + body + 3 ..], " \t");
        try std.testing.expect(std.mem.startsWith(u8, first_statement, "if (comptime primary_owned) require_primary();\n"));
    }
    // Adding another owned boundary requires adding its entry above as well.
    var guarded: usize = 0;
    var source_lines = std.mem.tokenizeScalar(u8, source, '\n');
    while (source_lines.next()) |line| {
        if (std.mem.eql(u8, std.mem.trimStart(u8, line, " \t"), "if (comptime primary_owned) require_primary();"))
            guarded += 1;
    }
    try std.testing.expectEqual(entries.len, guarded);
}

test "raw poll with room only samples status in every mode" {
    for (0..3) |mode| {
        if (mode == 0) reset_test_logger() else reset_held_test_logger();
        if (mode == 2) init_interrupt();
        if (mode != 0) try HeldTestLogger.lock_tx(test_deadline(5));
        defer if (mode != 0) HeldTestLogger.unlock_tx();
        const masks = test_host.mask_entries;
        const reads = test_host.status_reads;
        const now = test_host.clock_us();
        try std.testing.expect(!tx_fifo_full());
        try std.testing.expectEqual(masks, test_host.mask_entries);
        try std.testing.expectEqual(reads + 1, test_host.status_reads);
        try std.testing.expectEqual(now, test_host.clock_us());
    }
}

test "service raw poll releases a full FIFO without a logger mask" {
    reset_held_test_logger();
    test_host.frames = false;
    init_interrupt();
    try HeldTestLogger.lock_tx(test_deadline(5));
    defer HeldTestLogger.unlock_tx();
    test_host.stuck_at_boot = true;
    const masks = test_host.mask_entries;
    try std.testing.expect(tx_fifo_full());
    try std.testing.expectEqual(masks, test_host.mask_entries);
    try std.testing.expectEqual(1, test_host.wr_done_writes);
}

test "raw poll rechecks the FIFO, pads, retry stamp and service grant after preemption" {
    const Hook = struct {
        fn detach() void {
            test_host.pads_enabled = false;
        }
        fn withdraw() void {
            HeldTestLogger.irq_state.raw_granted = false;
        }
        fn retry() void {
            raw_retry_since = .from_us(test_host.clock_us() + 20);
        }
    };
    for ([_]*const fn () void{ test_host.bus_reset, Hook.detach, Hook.retry, Hook.withdraw }) |hook| {
        reset_held_test_logger();
        test_host.frames = false;
        init_interrupt();
        try HeldTestLogger.lock_tx(test_deadline(5));
        defer if (HeldTestLogger.irq_state.raw_granted) HeldTestLogger.unlock_tx();
        test_host.stuck_at_boot = true;
        test_host.preemption = .{ .at_us = test_host.clock_us() + 1, .run = hook };
        _ = tx_fifo_full();
        try std.testing.expect(test_host.preemption == null);
        try std.testing.expectEqual(0, test_host.wr_done_writes);
    }
}

test "terminating empty raw flush starts its own retry interval" {
    for ([_]bool{ false, true }) |service| {
        reset_held_test_logger();
        test_host.frames = false;
        if (service) init_interrupt();
        try HeldTestLogger.lock_tx(test_deadline(5));
        defer HeldTestLogger.unlock_tx();

        test_host.set_reading(false);
        for (0..64) |_| HeldTestLogger.raw_write('x');
        try std.testing.expect(tx_fifo_full());
        test_host.advance(500_000);
        test_host.set_reading(true);
        try std.testing.expect(!tx_fifo_full());

        test_host.set_reading(false);
        HeldTestLogger.raw_flush();
        try std.testing.expect(tx_fifo_full());
        try std.testing.expectEqual(0, test_host.recommits);
        test_host.advance(499_989);
        try std.testing.expect(tx_fifo_full());
        try std.testing.expectEqual(0, test_host.recommits);
        test_host.advance(1);
        try std.testing.expect(tx_fifo_full());
        try std.testing.expectEqual(1, test_host.recommits);
    }
}

test "held logging retries from raw WR_DONE after preemption" {
    const start = Absolute.from_us(0);
    for ([_]HeldTestLogger.HoldPhase{ .{ .probe = null }, .{ .probe_pending = start }, .{ .tx_pending = start } }) |phase| {
        reset_held_test_logger();
        test_host.frames = false;
        test_host.set_reading(false);
        try HeldTestLogger.lock_tx(test_deadline(5));
        HeldTestLogger.hold.phase = phase;
        test_host.stuck_at_boot = true;
        test_host.enumerating = true;
        test_host.preemption = .{ .at_us = test_host.clock_us() + 1, .run = struct {
            fn delay() void {
                test_host.advance(100_000);
            }
        }.delay };
        try std.testing.expect(tx_fifo_full());
        HeldTestLogger.unlock_tx();
        try std.testing.expect(test_host.preemption == null);
        test_host.advance(450_000);
        HeldTestLogger.log(.info, .default, "EARLY", .{});
        try std.testing.expectEqual(1, test_host.wr_done_writes);
        test_host.advance(50_000);
        HeldTestLogger.log(.info, .default, "DUE", .{});
        try std.testing.expectEqual(2, test_host.wr_done_writes);
    }
}

test "preemption before WR_DONE cannot shorten the raw retry interval" {
    reset_test_logger();
    boot_tx_checked = false;
    test_host.stuck_at_boot = true;
    test_host.enumerating = true;
    test_host.preemption = .{ .at_us = 1, .run = struct {
        fn delay() void {
            test_host.advance(100_000);
        }
    }.delay };
    try std.testing.expect(tx_fifo_full());
    test_host.advance(450_000);
    try std.testing.expect(tx_fifo_full());
    try std.testing.expectEqual(1, test_host.wr_done_writes);
}

test "raw poller releases a boot stall and retries through enumeration" {
    reset_test_logger();
    boot_tx_checked = false;
    test_host.stuck_at_boot = true;
    test_host.enumerating = true;
    try std.testing.expect(tx_fifo_full());
    try std.testing.expectEqual(1, test_host.wr_done_writes);
    test_host.enumerating = false;
    test_host.advance(499_989);
    try std.testing.expect(tx_fifo_full());
    try std.testing.expectEqual(1, test_host.wr_done_writes);
    test_host.advance(1);
    _ = tx_fifo_full();
    try std.testing.expectEqual(2, test_host.wr_done_writes);
    try std.testing.expect(!tx_fifo_full());
    test_host.set_reading(false);
    for ("RAW") |byte| tx_fifo_write(byte);
    tx_fifo_flush();
    try std.testing.expect(tx_fifo_full());
    test_host.advance(500_000);
    try std.testing.expect(tx_fifo_full());
    try std.testing.expectEqual(2, test_host.recommits);
    test_host.set_reading(true);
    test_host.advance(1);
    try std.testing.expectEqualStrings("RAW", test_host.output());
}

test "held raw poller releases a boot stall only under a grant" {
    for ([_]bool{ false, true }) |service| {
        reset_held_test_logger();
        test_host.frames = false;
        if (service) init_interrupt();
        test_host.stuck_at_boot = true;
        try std.testing.expect(tx_fifo_full());
        try std.testing.expectEqual(0, test_host.wr_done_writes);
        try std.testing.expect(!boot_tx_checked);
        try HeldTestLogger.lock_tx(test_deadline(5));
        defer HeldTestLogger.unlock_tx();
        _ = tx_fifo_full();
        try std.testing.expect(boot_tx_checked);
        try std.testing.expect(!tx_fifo_full());
        for ("RAW") |byte| HeldTestLogger.raw_write(byte);
        HeldTestLogger.raw_flush();
        try std.testing.expectEqualStrings("RAW", test_host.output());
    }
}

test "raw boot release needs no clock and retries from the first valid sample" {
    reset_test_logger();
    boot_tx_checked = false;
    test_host.stuck_at_boot = true;
    test_host.enumerating = true;
    test_host.never_latches = true;
    defer test_host.never_latches = false;
    try std.testing.expect(tx_fifo_full());
    try std.testing.expectEqual(1, test_host.wr_done_writes);
    test_host.advance(500_000);
    try std.testing.expect(tx_fifo_full());
    test_host.never_latches = false;
    test_host.enumerating = false;
    try std.testing.expect(tx_fifo_full());
    try std.testing.expectEqual(1, test_host.wr_done_writes);
    test_host.advance(500_000);
    _ = tx_fifo_full();
    try std.testing.expectEqual(2, test_host.wr_done_writes);
    try std.testing.expect(!tx_fifo_full());
}
