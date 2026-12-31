const fatal = @import("radio/fatal.zig");
const Cutoff = @import("radio/ieee802154_coex.zig").Cutoff;
/// ESP Wi-Fi drivers integration.
///
/// Based on https://github.com/esp-rs/esp-hal/tree/main/esp-radio.
const shared = @import("shared-registers");
const builtin = @import("builtin");
const std = @import("std");
const assert = std.debug.assert;
const Allocator = std.mem.Allocator;

const c = @import("esp-wifi-driver");
const microzig = @import("microzig");
const TrapFrame = microzig.cpu.TrapFrame;
const peripherals = microzig.chip.peripherals;
const compatibility = @import("compatibility.zig");
const clocks_c6 = @import("analog/esp32_c6.zig");

const efuse = @import("efuse.zig");
pub const bluetooth = @import("radio/bluetooth.zig");
const osi = @import("radio/osi.zig");
const phy_i2c = @import("radio/phy_i2c.zig");
const h2_modem_access = @import("radio/esp32_h2_modem_access.zig");

/// Cumulative blob analog-bus hook invocations, for diagnostics.
pub const phy_i2c_counts = phy_i2c.read_counts;
const timer = @import("radio/timer.zig");
const callbacks = @import("radio/callback_context.zig");
pub const espnow = @import("radio/espnow.zig");
pub const wifi = @import("radio/wifi.zig");
pub const ieee802154 = if (compatibility.chip == .esp32_c6) @import("radio/ieee802154.zig") else void;

const log = std.log.scoped(.esp_radio);

const selection = @import("radio/radios.zig");
pub const Radios = selection.Radios;
pub const coex_enabled = microzig.options.hal.radio.radios.coexistence();

const pause = @import("radio/ieee802154_pause.zig");
pub const wifi_connect_154_interrupt_handler = timer.PauseDeadline.handler;

pub const Options = struct {
    wifi_connect_154_interrupt: ?microzig.cpu.Interrupt = null,
    radios: Radios = selection.default,
    interrupt: microzig.cpu.Interrupt = .interrupt30,
    wifi: wifi.Options = .{},
    /// Stop through the radio fail-stop when an allocation for a closed blob
    /// fails outside a blob call whose failure the HAL returns as a Zig
    /// error, instead of handing the blob a null. IDF's
    /// `HEAP_ABORT_WHEN_ALLOCATION_FAILS` for the blob-facing slots.
    fail_stop_on_allocation_failure: bool = false,
    /// Answer an external host's HCI LE Read Local P-256 Public Key and
    /// LE Generate DHKey (Bluetooth Core v6.2 Vol 4 Part E §7.8.36,
    /// §7.8.37) with the HAL's P-256 on the ECC engine, through the BLE
    /// controller's ext-funcs P-256 hooks. Without it both commands get
    /// an HCI Command Status of Unknown HCI Command (0x01) and the HAL
    /// logs a warning naming this option; the image then links no P-256
    /// for the controller. The Zig host's SMP needs no option: it runs
    /// P-256 through `bluetooth.SecurityProvider`. The C3 has no BLE
    /// controller in this HAL and ignores it.
    ble_controller_p256: bool = false,
};

const serialize_init = coex_enabled or (compatibility.chip == .esp32_c6 and microzig.options.hal.radio.radios.ble);
const pair_selected = @import("radio/ieee802154_admission.zig").selected;
const h2_pair = pair_selected and compatibility.chip == .esp32_h2;
const init_mutex = if (pair_selected) &@import("radio/ieee802154_admission.zig").mutex else &radio_init_mutex;
const coex_clock = @import("radio/ieee802154_coex.zig");
var radio_init_mutex: if (callbacks.host_test) microzig.radio_test.Mutex else @import("rtos.zig").Mutex = .{};
var refcount: std.atomic.Value(usize) = .init(0);
pub const InitError = Allocator.Error || error{ CpuClockNotPll, SlowClockCalibrationTimeout } ||
    (if (coex_enabled) (@import("radio/coex_abi.zig").InitError || error{ WouldBlock, SharedHeapNotAttached }) else error{}) ||
    (if (pair_selected) error{ Busy, Timeout } else error{}) ||
    (if (h2_pair) error{ InvalidCpuClock, ModemAccessDenied } else error{});

const shared_heap = @import("radio/shared_heap.zig");

/// The heap a coexistence image's radios share. It backs the blob OSI
/// adapter's allocations and the radio HAL's own init allocations: the
/// radio timer worker, the PHY and coex timer nodes, and the Wi-Fi eloop
/// reservation. In a coexistence image the allocator argument of `init` and
/// `Wifi.init` is not used; the BLE controller's allocator still backs its
/// NPL state. Either radio can be torn down while the other runs, so this
/// storage cannot come from either radio's allocator.
///
/// The application owns the buffer and this handle. Both must stay valid,
/// unmoved and otherwise unused for the rest of the boot: the blobs keep
/// allocations from it after every radio has been deinitialized.
pub const SharedHeap = shared_heap.SharedHeap;

pub const AttachError = error{ SharedHeapAlreadyAttached, WouldBlock };

/// Attach the shared heap once, from task context, before the first radio
/// init of a coexistence image. Until then every radio init returns
/// `error.SharedHeapNotAttached`. A second attach returns
/// `error.SharedHeapAlreadyAttached` and leaves the first heap in use.
///
/// The attach writes the image's one allocator route: the blob OSI
/// callbacks, which take no context argument, and the radio code that frees
/// what they allocated read their allocator from it for the rest of the boot.
pub fn attach_shared_heap(heap: *SharedHeap) AttachError!void {
    if (!coex_enabled) @compileError("attach_shared_heap requires a coexistence radio selection; single-radio inits take their allocator");
    if (callbacks.active()) return error.WouldBlock;
    init_mutex.lock();
    defer init_mutex.unlock();
    try shared_heap.attach(heap);
}

/// In a coexistence image the radio allocates from the attached
/// `SharedHeap` and `session_allocator` is not used. The parameter stays so
/// that `init` has one signature in every radio selection; single-radio
/// images allocate from it.
pub fn init(session_allocator: Allocator) InitError!void {
    return init_radio(session_allocator, false);
}

/// Take the BLE radio reference only after the controller accepts the effective
/// allocator. Both steps run under the same lock as radio init and deinit.
pub fn init_ble(
    session_allocator: Allocator,
    context: anytype,
    comptime ClaimError: type,
    comptime claim: fn (@TypeOf(context), InitError!Allocator) ClaimError!void,
) (InitError || ClaimError)!void {
    comptime assert(serialize_init and microzig.options.hal.radio.radios.ble);
    if (coex_enabled and callbacks.active()) return error.WouldBlock;
    try lock_init(if (pair_selected) coex_clock.parked_backstop() else null);
    defer init_mutex.unlock();

    const effective_allocator = if (coex_enabled)
        shared_heap.allocator()
    else if (refcount.load(.monotonic) == 0)
        session_allocator
    else
        // The residency check applies to the allocator behind the
        // recording callback route.
        @import("radio/blob_osi.zig").gpa;
    try claim(context, effective_allocator);
    try init_radio(session_allocator, true);
}

inline fn lock_init(cutoff: ?Cutoff) InitError!void {
    if (pair_selected and !callbacks.host_test) {
        if (cutoff) |end| return coex_clock.lock_before(init_mutex, end);
    }
    init_mutex.lock();
}

inline fn init_radio(session_allocator: Allocator, comptime already_locked: bool) InitError!void {
    if (coex_enabled and callbacks.active()) return error.WouldBlock;
    {
        const companion = @import("lp_companion_config.zig");
        const cs = if (companion.enabled) microzig.interrupt.enter_critical_section() else {};
        defer if (companion.enabled) cs.leave();
        if (comptime companion.enabled)
            @import("lp_companion_hp.zig").require_hp_owned_lp_access();
        // C6 TRM v1.2 §8.2.4.4: Wi-Fi requires the PLL CPU clock source.
        // Read hardware so custom hal.init_sequence clock configurations are checked too.
        if (h2_pair and !callbacks.host_test) {
            const clocks_h2 = @import("clocks/esp32_h2.zig");
            try @import("radio/ble/esp32_h2_clocks.zig").check_frequencies(clocks_h2.read_frequencies() orelse return error.InvalidCpuClock);
        }
        const source = if (callbacks.host_test) microzig.radio_test.clock_source else if (h2_pair) 1 else switch (compatibility.chip) {
            .esp32_s31 => @compileError("hal.radio is not ported to ESP32-S31"),
            .esp32_p4 => @compileError("hal.radio is not ported to ESP32-P4"),
            .esp32_h2 => @compileError("radio is not ported to ESP32-H2"),
            .esp32_c3 => peripherals.SYSTEM.SYSCLK_CONF.read().SOC_CLK_SEL,
            .esp32_c6 => peripherals.PCR.SYSCLK_CONF.read().SOC_CLK_SEL,
        };
        if (source != 1) return error.CpuClockNotPll;

        comptime {
            if (!microzig.options.hal.rtos.enable)
                @compileError("radio requires the rtos option to be enabled");

            if (!callbacks.host_test) {
                if (!h2_pair) microzig.cpu.interrupt.expect_handler(microzig.options.hal.radio.interrupt, interrupt_handler);
                osi.export_symbols();
                phy_i2c.export_symbols();
            }
        }
    }
    const cutoff = if (pair_selected) coex_clock.parked_backstop() else null;
    if (serialize_init and !already_locked) try lock_init(cutoff);
    defer if (serialize_init and !already_locked) init_mutex.unlock();
    const gpa = if (coex_enabled) try shared_heap.allocator() else session_allocator;
    const previous = refcount.rmw(.Add, 1, .monotonic);
    if (previous > 0) return;
    errdefer _ = refcount.rmw(.Sub, 1, .monotonic);

    if (callbacks.host_test) {
        try HostResources.start(gpa);
        if (pair_selected) timer.reopen_for_test();
        if (!coex_enabled) @import("radio/blob_osi.zig").gpa = gpa;
        return;
    }
    const radio_interrupt = microzig.options.hal.radio.interrupt;
    try timer.init(gpa);
    errdefer if (!pair_selected) timer.deinit(gpa);
    if (pair_selected) try finish_start_step(osi.phy_timer_init(gpa), gpa, cutoff) else try osi.phy_timer_init(gpa);
    if (pair_selected) timer.prioritize_phy_worker();
    if (pause.selected) try finish_start_step(pause.init(gpa), gpa, cutoff);

    if (h2_pair) {
        try finish_start_step(h2_modem_access.open(), gpa, cutoff);
    } else {
        const cs = microzig.interrupt.enter_critical_section();
        defer cs.leave();

        if (comptime @import("lp_companion_config.zig").enabled)
            @import("lp_companion_hp.zig").require_hp_owned_lp_access();
        if (compatibility.chip == .esp32_c6) clocks_c6.set_radio_calibrating(true);
        enable_wifi_power_domain_and_init_clocks();
        // phy_mem_init(); // only sets some global variable on esp32c3

        // A coexistence image routes the callbacks from attach_shared_heap.
        if (!coex_enabled) @import("radio/blob_osi.zig").gpa = gpa;

        microzig.cpu.interrupt.map(.wifi_mac, radio_interrupt);
        microzig.cpu.interrupt.map(.wifi_pwr, radio_interrupt);
        microzig.cpu.interrupt.set_type(radio_interrupt, .level);
        microzig.cpu.interrupt.set_priority(radio_interrupt, .highest);
    }

    if (compatibility.chip == .esp32_c6) {
        if (pair_selected) {
            const calibrated = calibrated: {
                defer clocks_c6.set_radio_calibrating(false);
                break :calibrated clocks_c6.calibrate_slow_clock();
            };
            try finish_start_step(calibrated, gpa, cutoff);
        } else {
            defer clocks_c6.set_radio_calibrating(false);
            try clocks_c6.calibrate_slow_clock();
        }
    }

    if (pair_selected) {
        try finish_start_step(@import("radio/coex.zig").init(gpa), gpa, cutoff);
    } else if (coex_enabled) try @import("radio/coex.zig").init(gpa);

    if (cutoff == null) log.debug("initialization complete", .{});

    const internal_wifi_log_level = switch (builtin.mode) {
        .Debug => c.WIFI_LOG_VERBOSE,
        else => c.WIFI_LOG_NONE,
    };
    // BLE-only images leave the Wi-Fi blob's log level alone.
    const radios = microzig.options.hal.radio.radios;
    if (!radios.ble or radios.wifi) wifi.c_err(c.esp_wifi_internal_set_log_level(internal_wifi_log_level)) catch {
        if (pair_selected and cutoff != null) {
            coex_clock.record_park_failure(.{ .step = "Wi-Fi internal log level" });
        } else log.warn("failed to set wifi internal log level", .{});
    };
}

// First-owner startup failed before the reference was published.
inline fn finish_start_step(result: InitError!void, gpa: Allocator, cutoff: ?Cutoff) InitError!void {
    result catch |err| {
        close_pair();
        retire_common(gpa, cutoff);
        return err;
    };
}

/// The radio heap exhaustion record: failed allocations through the image's
/// recording route (the shared heap, the single-radio callback allocator
/// and the BLE NPL allocator), with the last failure's size and the return
/// address its allocator received. Safe from task or ISR context, and with
/// the flash cache off: it runs from RAM.
pub fn heap_exhaustion() linksection(".ram_text") @import("radio/heap_record.zig").Snapshot {
    return @import("radio/heap_record.zig").snapshot();
}

/// A bench root's `esp_radio_heap_fault` names the one allocation site it
/// fails (docs/design/esp-radio.md, "Test plan").
pub const HeapFaultSite = @import("radio/heap_record.zig").FaultSite;

pub const DeinitError = error{WouldBlock};

pub fn deinit() if (coex_enabled) DeinitError!void else void {
    if (coex_enabled and callbacks.active()) return error.WouldBlock;
    if (serialize_init) init_mutex.lock();
    defer if (serialize_init) init_mutex.unlock();
    if (pair_selected) return release_pair(null);
    const prev_count = refcount.rmw(.Sub, 1, .monotonic);
    assert(prev_count != 0);
    if (prev_count != 1) {
        return;
    }

    // The worker and its nodes came from this route: the attached heap in a
    // coexistence image, the first owner's allocator in a single-radio image.
    const gpa = osi.callback_allocator();
    if (callbacks.host_test) HostResources.stop(gpa);
    timer.deinit(gpa);
}

pub fn deinit_verified() void {
    deinit() catch @panic("radio release was admitted from a callback");
}

/// Drop a reference inside a park: the release is bounded by the park
/// backstop, and time past its 50 ms bound is recorded as lateness.
pub fn deinit_parked(backstop: Cutoff) void {
    if (callbacks.active()) @panic("radio release was admitted from a callback");
    if (callbacks.host_test) {
        init_mutex.lock();
    } else coex_clock.lock_for_release(init_mutex, .within_park(backstop), "common release lock timed out");
    defer init_mutex.unlock();
    release_pair(backstop);
}

fn release_pair(park_backstop: ?Cutoff) void {
    {
        const cs = microzig.interrupt.enter_critical_section();
        defer cs.leave();
        if (park_backstop) |backstop| coex_clock.require_release_time(.within_park(backstop));
        const previous = refcount.rmw(.Sub, 1, .monotonic);
        assert(previous != 0);
        if (previous != 1) return;
        if (pause.selected) pause.close_locked();
        timer.close_pair_locked();
    }
    retire_common(osi.callback_allocator(), park_backstop);
}

fn close_pair() void {
    const cs = microzig.interrupt.enter_critical_section();
    defer cs.leave();
    if (pause.selected) pause.close_locked();
    timer.close_pair_locked();
}

fn retire_common(gpa: Allocator, park_backstop: ?Cutoff) void {
    if (pause.selected) pause.join(gpa);
    @import("radio/coex.zig").retire_pair(gpa, park_backstop);
    if (h2_pair and !callbacks.host_test) h2_modem_access.close();
    if (callbacks.host_test) HostResources.stop(gpa);
}

pub const bench_fault = if (@hasDecl(@import("root"), "esp_coex_fault"))
    @import("root").esp_coex_fault
else
    .off;

pub fn bench_fail_live_vote() void {
    if (bench_fault != .live) @compileError("select the live coexistence fault bench");
    const expired = coex_clock.lifecycle_now() catch @panic("fault bench could not read lifecycle clock");
    const cs = microzig.interrupt.enter_critical_section();
    defer cs.leave();
    @import("root").esp_coex_fault_armed = true;
    _ = @import("radio/coex.zig").pair_enable_before(.wifi, expired);
}

/// Panic handler `call` for a bench that provokes a HAL `@panic`: reports the
/// message through the shared-radio fail-stop, which is safe from RAM code.
pub fn bench_report_panic(message: []const u8, _: ?usize) linksection(".ram_text") noreturn {
    if (!@hasDecl(@import("root"), "esp_coex_expected_fatal")) @compileError("declare esp_coex_expected_fatal");
    fatal.panic(message);
}

pub fn bench_unexpected_trap() linksection(".ram_text") noreturn {
    if (bench_fault == .off) @compileError("select a coexistence fault bench");
    fatal.panic("unexpected CPU trap");
}

/// Semaphore slot counters for a coexistence image. `task_calls` counts
/// take/give calls on the task slots, which the coex scheme locks and every
/// Wi-Fi driver semaphore share; `from_isr_calls` counts interrupt-context
/// entries: the coex core lock's from-ISR slots, Wi-Fi semaphore gives from
/// an interrupt, and zero-tick takes from an interrupt. Any other interrupt
/// entry into a task slot panics rather than counting. Coexistence images only.
pub fn coex_semaphore_stats() @import("radio/coex.zig").SemaphoreStats {
    if (!coex_enabled) @compileError("coex_semaphore_stats requires a coexistence radio selection");
    return @import("radio/coex.zig").semaphore_stats();
}

pub fn read_mac(iface: enum {
    sta,
    ap,
    bt,
}) [6]u8 {
    // IDF v6.1.1 port/esp32h2/Kconfig.mac: BLE uses the base address, and
    // there is no Wi-Fi interface.
    if (compatibility.chip == .esp32_h2) return @import("efuse_h2.zig").read_mac();
    var mac = efuse.read_mac();
    switch (iface) {
        .sta => {},
        .ap => mac[5] += 1,
        .bt => mac[5] += 2,
    }
    return mac;
}

fn enable_wifi_power_domain_and_init_clocks() void {
    switch (compatibility.chip) {
        .esp32_s31 => @compileError("hal.radio is not ported to ESP32-S31"),
        .esp32_p4 => @compileError("hal.radio is not ported to ESP32-P4"),
        .esp32_h2 => @compileError("radio is not ported to ESP32-H2"),
        .esp32_c3 => enable_wifi_power_domain_and_init_clocks_c3(),
        .esp32_c6 => clocks_c6.radio_init(),
    }
}

fn enable_wifi_power_domain_and_init_clocks_c3() void {
    const RTC_CNTL = peripherals.RTC_CNTL;
    const APB_CTRL = peripherals.APB_CTRL;

    const system_wifibb_rst: u32 = 1 << 0;
    const system_fe_rst: u32 = 1 << 1;
    const system_wifimac_rst: u32 = 1 << 2;
    const system_btbb_rst: u32 = 1 << 3; // bluetooth baseband
    const system_btmac_rst: u32 = 1 << 4; // deprecated
    const system_rw_btmac_rst: u32 = 1 << 9; // bluetooth mac
    const system_rw_btmac_reg_rst: u32 = 1 << 11; // bluetooth mac registers
    const system_btbb_reg_rst: u32 = 1 << 13; // bluetooth baseband registers

    const modem_reset_field_when_pu: u32 = system_wifibb_rst |
        system_fe_rst |
        system_wifimac_rst |
        system_btbb_rst |
        system_btmac_rst |
        system_rw_btmac_rst |
        system_rw_btmac_reg_rst |
        system_btbb_reg_rst;

    RTC_CNTL.DIG_PWC.modify(.{
        .WIFI_FORCE_PD = 0,
        .BT_FORCE_PD = 0,
    });

    shared.update(shared.VolatileWord{ .ptr = &APB_CTRL.WIFI_RST_EN.raw }, 0, modem_reset_field_when_pu);
    shared.update(shared.VolatileWord{ .ptr = &APB_CTRL.WIFI_RST_EN.raw }, modem_reset_field_when_pu, 0);

    RTC_CNTL.DIG_ISO.modify(.{
        .WIFI_FORCE_ISO = 0,
        .BT_FORCE_ISO = 0,
    });

    const system_wifi_clk_i2c_clk_en: u32 = 1 << 5;
    const system_wifi_clk_unused_bit12: u32 = 1 << 12;
    const wifi_bt_sdio_clk: u32 = system_wifi_clk_i2c_clk_en | system_wifi_clk_unused_bit12;
    const system_wifi_clk_en: u32 = 0x00FB9FCF;

    RTC_CNTL.DIG_ISO.modify(.{
        .WIFI_FORCE_ISO = 0,
        .BT_FORCE_ISO = 0,
    });

    RTC_CNTL.DIG_PWC.modify(.{
        .WIFI_FORCE_PD = 0,
        .BT_FORCE_PD = 0,
    });

    shared.update(shared.VolatileWord{ .ptr = &APB_CTRL.WIFI_CLK_EN.raw }, wifi_bt_sdio_clk, system_wifi_clk_en);
}

pub const interrupt_handler: microzig.cpu.InterruptHandler = .{
    .c = struct {
        fn handler_fn(_: *TrapFrame) linksection(".ram_text") callconv(.c) void {
            if (pair_selected and osi.wifi_init_fenced()) {
                microzig.cpu.interrupt.disable(microzig.options.hal.radio.interrupt);
                return;
            }
            const status: microzig.cpu.interrupt.Status = .init();
            if (status.is_set(.wifi_mac) or status.is_set(.wifi_pwr)) {
                if (osi.wifi_interrupt_handler) |handler| {
                    handler.f(handler.arg);
                } else {
                    // should be unreachable
                }
            }
        }
    }.handler_fn,
};

test {
    if (selection.host_pair_fixture) _ = @import("radio/ieee802154/portable_core.zig");
    _ = wifi;
    _ = osi;
    _ = phy_i2c;
    _ = @import("radio/ble/npl.zig");
    _ = @import("radio/ble/startup_memory.zig");
    _ = @import("radio/ble/os_mempool.zig");
    _ = @import("radio/coex.zig");
    _ = @import("radio/coex_abi.zig");
    _ = @import("radio/coex_timer_wait.zig");
    _ = @import("radio/tlsf.zig");
    _ = @import("radio/heap_record.zig");
    _ = @import("radio/phy_modems.zig");
    _ = @import("radio/radios.zig");
    _ = @import("radio/shared_clocks.zig");
    _ = timer;
    _ = bluetooth;
}

// Replace the hardware timer worker on the host: a stack from init's
// allocator in its place, and a node from it on the timer list as the PHY
// timer's is. `deinit` frees both through the allocator it routes to, so a
// wrong route leaks them.
const HostResources = struct {
    const Allocation = struct {
        stack: []u8,
        node: *timer.Timer,
    };
    var live: ?Allocation = null;
    var key: c.ets_timer = std.mem.zeroes(c.ets_timer);
    fn start(gpa: Allocator) Allocator.Error!void {
        assert(live == null);
        const stack = try gpa.alloc(u8, 4096);
        errdefer gpa.free(stack);
        const node = try gpa.create(timer.Timer);
        timer.insert_for_test(node, &key);
        live = .{ .stack = stack, .node = node };
    }
    fn stop(gpa: Allocator) void {
        gpa.free(live.?.stack);
        live = null;
    }
};

test "coexistence radio allocations come from the shared heap and survive release of the first radio owner" {
    const host_test_heap = @import("radio/host_test_heap.zig");
    host_test_heap.attach();
    // Each init gets a failing allocator: in a coexistence image the
    // argument is not used, so an allocation through it fails the test.
    var wifi_handle: wifi.Wifi = .{};
    try wifi_handle.init(std.testing.failing_allocator, .{});
    try init(std.testing.failing_allocator);
    try wifi_handle.deinit();

    try std.testing.expect(refcount.load(.monotonic) == 1);
    const lo = @intFromPtr(&host_test_heap.buffer);
    const hi = lo + host_test_heap.buffer.len;
    const live = HostResources.live.?;
    try std.testing.expect(@intFromPtr(live.stack.ptr) >= lo and @intFromPtr(live.stack.ptr) + live.stack.len <= hi);
    try std.testing.expect(@intFromPtr(live.node) >= lo and @intFromPtr(live.node) + @sizeOf(timer.Timer) <= hi);
    @memset(live.stack, 0xa5);
    live.node.arg = null;
    const blob_object = osi.calloc(1, 64) orelse return error.OutOfMemory;
    try std.testing.expect(@intFromPtr(blob_object) >= lo and @intFromPtr(blob_object) + 64 <= hi);
    osi.free(blob_object);
    const before_release = host_test_heap.heap.heap.free_heap();
    try deinit();
    try std.testing.expect(refcount.load(.monotonic) == 0 and host_test_heap.heap.heap.free_heap() >= before_release + 4096 + @sizeOf(timer.Timer));
    // No shared-heap caller asks for more than the TLSF granule's 8-byte alignment.
    try std.testing.expectEqual(@as(usize, 0), host_test_heap.heap.heap.over_aligned_requests);
}

// Runs with the process heap detached whatever the test order, and restores it.
fn expect_detached(comptime body: fn () anyerror!void) !void {
    const previous = shared_heap.swap_for_test(null);
    defer _ = shared_heap.swap_for_test(previous);
    try body();
}

test "a coexistence radio init before attach_shared_heap returns SharedHeapNotAttached and acquires nothing" {
    try expect_detached(struct {
        fn body() !void {
            try std.testing.expectError(error.SharedHeapNotAttached, init(std.testing.allocator));
            try std.testing.expect(refcount.load(.monotonic) == 0 and HostResources.live == null);
            if (microzig.options.hal.radio.radios.wifi) {
                var wifi_handle: wifi.Wifi = .{};
                try std.testing.expectError(error.SharedHeapNotAttached, wifi_handle.init(std.testing.allocator, .{}));
                try std.testing.expect(osi.wifi_shutdown.stage == .off and refcount.load(.monotonic) == 0);
                try std.testing.expectError(error.WifiNotInitialized, wifi_handle.deinit());
            }
            // Still unattached: the blob allocation callbacks fail instead of
            // reaching storage nobody owns.
            try std.testing.expect(osi.malloc(16) == null);
        }
    }.body);
}

test "attach_shared_heap attaches once; a second attach is rejected and keeps the first heap" {
    try expect_detached(struct {
        var first_buffer: [8192]u8 align(16) = undefined;
        var second_buffer: [1024]u8 align(16) = undefined;
        fn body() !void {
            var first: SharedHeap = try .init(&first_buffer);
            var second: SharedHeap = try .init(&second_buffer);
            microzig.radio_test.in_isr = true;
            const from_isr = attach_shared_heap(&first);
            microzig.radio_test.in_isr = false;
            try std.testing.expectError(error.WouldBlock, from_isr);
            try std.testing.expectError(error.SharedHeapNotAttached, shared_heap.allocator());

            try attach_shared_heap(&first);
            try std.testing.expectError(error.SharedHeapAlreadyAttached, attach_shared_heap(&second));
            try std.testing.expect(shared_heap.attached_for_test() == &first and osi.callback_allocator().ptr == @as(*anyopaque, &first.heap));

            // Attach, then init: the radio's shared allocations come from the attached heap.
            try init(std.testing.failing_allocator);
            const live = HostResources.live.?;
            const lo = @intFromPtr(&first_buffer);
            try std.testing.expect(@intFromPtr(live.stack.ptr) >= lo and @intFromPtr(live.stack.ptr) + live.stack.len <= lo + first_buffer.len);
            try deinit();
            try std.testing.expect(refcount.load(.monotonic) == 0 and shared_heap.attached_for_test() == &first);
        }
    }.body);
}

test "host radio rejects interrupt entry and a non-PLL clock before acquiring resources" {
    const hw = microzig.radio_test;
    const previous_clock = hw.clock_source;
    const previous_isr = hw.in_isr;
    defer hw.clock_source = previous_clock;
    defer hw.in_isr = previous_isr;
    hw.clock_source = 0;
    hw.in_isr = true;
    try std.testing.expectError(error.WouldBlock, init(std.testing.failing_allocator));
    hw.in_isr = false;
    try std.testing.expectError(error.CpuClockNotPll, init(std.testing.failing_allocator));
    try std.testing.expect(refcount.load(.monotonic) == 0 and HostResources.live == null);
}

test "paired final timer join timeout panics" {
    if (!selection.host_pair_fixture or !@hasDecl(@import("root"), "stop_panic_runner")) return error.SkipZigTest;
    try init_final_release_probe();
    timer.test_pair_join_timeout = true;
    try deinit();
}

test "paired final clock readback mismatch panics" {
    if (!selection.host_pair_fixture or !@hasDecl(@import("root"), "stop_panic_runner")) return error.SkipZigTest;
    try init_final_release_probe();
    @import("radio/coex.zig").test_pair_bad_readback = true;
    try deinit();
}

fn init_final_release_probe() !void {
    @import("radio/host_test_heap.zig").attach();
    const Fixture = struct {
        var task: @import("rtos.zig").Task = .{ .context = undefined, .stack = &.{}, .priority = .lowest };
    };
    @import("rtos.zig").TestScheduler.init(&Fixture.task);
    try init(.failing);
}

test "paired arbitration semaphore backstop panics with a live reference" {
    if (!selection.host_pair_fixture or !@hasDecl(@import("root"), "stop_panic_runner")) return error.SkipZigTest;
    @import("radio/host_test_heap.zig").attach();
    const rtos = @import("rtos.zig");
    var task: rtos.Task = .{ .context = undefined, .stack = &.{}, .priority = .lowest };
    rtos.TestScheduler.init(&task);
    callbacks.host_current = &task;
    try init(.failing);
    coex_clock.begin_park_wait(try coex_clock.lifecycle_now());
    var semaphore: rtos.Semaphore = .init(0, 1);
    _ = osi.semphr_take(&semaphore, c.OSI_FUNCS_TIME_BLOCKING);
}

test "paired final release backstop panics" {
    if (!selection.host_pair_fixture or !@hasDecl(@import("root"), "stop_panic_runner")) return error.SkipZigTest;
    try init_final_release_probe();
    deinit_parked(try coex_clock.lifecycle_now());
}

test "paired final release without a park panics past its 50 ms bound" {
    if (!selection.host_pair_fixture or !@hasDecl(@import("root"), "stop_panic_runner")) return error.SkipZigTest;
    try init_final_release_probe();
    @import("radio/coex.zig").test_release_stall_ms = 60;
    try deinit();
}

test "paired final release inside a park records time past its 50 ms bound" {
    if (!selection.host_pair_fixture) return error.SkipZigTest;
    try init_final_release_probe();
    const coex = @import("radio/coex.zig");
    coex.test_release_stall_ms = 60;
    defer coex.test_release_stall_ms = 0;
    // Start from a clean transaction record: earlier tests may leave one.
    _ = coex_clock.take_transaction_lateness();
    const before = coex_clock.park_overrun_snapshot();
    deinit_parked((try coex_clock.lifecycle_now()).add(1_500_000 * 16));
    const after = coex_clock.park_overrun_snapshot();
    try std.testing.expectEqual(before.count + 1, after.count);
    // The 60 ms stall ends 10 ms past the 50 ms bound.
    try std.testing.expect((coex_clock.take_transaction_lateness() orelse 0) >= 10_000 * 16);
}

test "paired release backstop with an incumbent panics" {
    if (!selection.host_pair_fixture or !@hasDecl(@import("root"), "stop_panic_runner")) return error.SkipZigTest;
    try init_final_release_probe();
    try init(.failing);
    deinit_parked(try coex_clock.lifecycle_now());
}

test "paired release lock names the passed backstop even if free" {
    if (!selection.host_pair_fixture or !@hasDecl(@import("root"), "stop_panic_runner")) return error.SkipZigTest;
    try init_final_release_probe();
    var mutex: @import("rtos.zig").Mutex = .{};
    coex_clock.lock_for_release(&mutex, .within_park(try coex_clock.lifecycle_now()), "common release test lock timed out");
}
