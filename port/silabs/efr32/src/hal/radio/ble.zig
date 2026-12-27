//! EFR32MG24 single-protocol controller. See docs/design/efr32-ble.md.
const std = @import("std");
const mz = @import("microzig");
const hal = @import("../../hal.zig");
const platform = hal.radio;
const Bus = @import("../power_bus.zig").Bus;
const irq = mz.cpu.interrupt;
const ll = @import("btctrl");
const state = @import("ble_state.zig");
const api = @import("ble_calls.zig");
const memory = @import("ble_memory.zig");
const aes = hal.radioaes;
const time = hal.time;

pub const Probe = enum { accepted, radio, process, completion };

/// The self-test passes with this packet memory, and not with 3072 bytes.
pub const min_buffer_memory = 4096;
/// Heap for the rest of the library's state and for the bookkeeping of its pools.
pub const min_heap_margin = 1024;

pub const Options = struct {
    /// Bench observation at library entry and before a successful send returns.
    probe: ?*const fn (Probe) void = null,
    /// The library's packet memory. It is part of the heap.
    buffer_memory: u32 = 8192,
    heap_size: usize = 10240,
    /// CPU cycle probes. SW0 runs in interrupt context, masked_sample under PRIMASK.
    sw0_sample: ?*const fn (u32) void = null,
    masked_sample: ?*const fn (u32) void = null,
    /// Bench only. Called under PRIMASK at the packet engine boundary.
    fail_packet: ?*const fn (encrypt: bool, data: []const u8) bool = null,
    max_power_dbm: i8 = 8,
};

const options = hal.options.bluetooth orelse @compileError("Set HAL_Options.bluetooth to use the controller");
const priority = hal.options.radio.?.priority;
const sw_priority: irq.Priority = @fromBackingInt(@backingInt(priority) + 1);
const mask: api.Mask = .{ .enter = enter, .leave = leave };
const Controller = state.Controller(mz.drivers, .{
    .mask = mask,
    .start = start,
    .enable_sw0 = enable_sw0,
    .pend_sw0 = pend_sw0,
    .disable_lines = disable_lines,
    .now_us = time.get_time_since_boot,
    .wait = wait,
    .process_events = process_events,
    .hci_receive = receive,
    .transmit_complete = complete,
});

/// All that the library allocates. The application owns one, initialized with
/// `.{}`, in static memory.
pub const Memory = memory.Heap(options.heap_size, mask);

var controller: Controller = .{};
var heap: ?*Memory = null;
var random: @import("ble_random.zig").Generator = undefined;
var failures: u32 = 0;

// Only the outer PRIMASK owner starts/stops the clock. An already
// masked caller leaves the outer interval intact.
var masked_since: u32 = 0;

fn enter() bool {
    const enabled = Bus.mask().enable_on_leave;
    if (options.masked_sample != null and enabled) masked_since = hal.clocks.cycles();
    return enabled;
}

fn leave(enabled: bool) void {
    const section: Bus.CriticalSection = .{ .enable_on_leave = enabled };
    if (options.masked_sample) |sample| {
        if (enabled) sample(hal.clocks.cycles() -% masked_since);
    }
    section.leave();
}

/// Call once, after se.init and before starting a scheduler. The library keeps
/// `storage` until the chip resets, also if its start fails.
pub fn enable(storage: *Memory) !void {
    try controller.begin_enable();
    errdefer controller.cancel_enable();
    {
        var seed: [36]u8 = undefined;
        defer std.crypto.secureZero(u8, &seed);
        try hal.se.random(&seed);
        try aes.init(std.mem.readInt(u32, seed[0..4], .little));
        random.seed(seed[4..36]);
    }
    platform.rail.prepare_bluetooth();
    heap = storage;
    try controller.start();
}

/// Exercise both latched handlers with real pending SW0 work. The test
/// supplies the assertion code and no event can escape before the fault.
pub fn test_fault(reason: Fault) void {
    if (options.probe == null) @compileError("requires the BLE self-test probe");
    const old = enter();
    defer leave(old);
    controller.raise_events(1);
    if (reason == .rail) assertion(reason.rail) else controller.fail(reason);
}

pub fn assertion(code: u32) void {
    controller.fail(.{ .rail = code });
}

pub fn transport() mz.drivers.base.HCI_Transport {
    return controller.transport();
}

pub const security_crypto = hal.smp_crypto.interface;
pub const Fault = state.Fault;

pub fn packet_ready() bool {
    return controller.packet_ready();
}

pub fn fault() ?Fault {
    return controller.fault();
}

/// High-water mark of the controller heap in bytes, including headers.
pub fn memory_used() usize {
    return if (heap) |used| used.memory_used() else 0;
}

/// Allocated controller heap bytes including headers at this instant.
pub fn live_bytes() usize {
    return if (heap) |used| used.live_bytes() else 0;
}

/// RADIOAES block and packet failures, excluding rejected MICs.
pub fn crypto_failures() u32 {
    return @atomicLoad(u32, &failures, .monotonic);
}

fn wait(remaining_us: u64) void {
    // Receive holds PRIMASK. As in power.zig, cap the compare at half a
    // TIMER1 wrap and recheck after arming in case we already passed it.
    const until = time.get_time_since_boot() + @min(remaining_us, 0x7fff_ffff);
    time.ensure_alarm();
    if (!time.arm_alarm(until)) return;
    defer time.disarm_alarm();
    if (time.get_time_since_boot() >= until) return;
    // Sleep isn't interrupt latency. Count setup and wake-up together.
    const before = if (options.masked_sample != null) hal.clocks.cycles();
    Bus.dsb();
    Bus.wfi();
    Bus.isb();
    if (options.masked_sample != null) masked_since +%= hal.clocks.cycles() -% before;
}

fn set_priorities() void {
    platform.set_priorities(priority);
    irq.set_priority(.SW0, sw_priority);
}

fn enable_sw0() void {
    set_priorities();
    irq.clear_pending(.SW0);
    irq.enable(.SW0);
}

fn pend_sw0() void {
    irq.set_pending(.SW0);
}

fn disable_lines() void {
    platform.disable_lines();
    irq.disable(.SW0);
}

pub fn sw0() callconv(.c) void {
    const before = if (options.sw0_sample != null) hal.clocks.cycles();
    controller.sw0();
    if (options.sw0_sample) |sample| sample(hal.clocks.cycles() -% before);
}

pub fn radio_interrupt(comptime handler: *const fn () callconv(.c) void) void {
    controller.radio_interrupt(struct {
        fn run() void {
            if (options.probe) |probe| probe(.radio);
            handler();
        }
    }.run);
}

fn process_events(bits: u32) void {
    if (options.probe) |probe| probe(.process);
    ll.sl_btctrl_process_events(bits);
}

fn receive(bytes: []u8) i16 {
    const status = ll.sl_btctrl_hci_receive(bytes.ptr, @intCast(bytes.len), true);
    if (options.probe) |probe| {
        if (status == 0) probe(.accepted);
    }
    return status;
}

fn complete() void {
    if (options.probe) |probe| probe(.completion);
    ll.sl_btctrl_hci_transmit_complete(0);
}

fn start() u32 {
    // Cortex-M33 SHPR starts at exception 4. LL writes PendSV (14).
    const pendsv = &mz.cpu.peripherals.scb.SHPR[14 - 4];
    const saved = pendsv.*;
    defer {
        set_priorities();
        pendsv.* = saved;
        // An admitted init call could have enabled lines after an assertion.
        if (fault() != null) disable_lines();
    }
    return Hooks.sl_btctrl_init();
}

const common = extern struct { buffer_memory_size: u32 }{ .buffer_memory_size = options.buffer_memory };

fn transmit(data: [*]const u8, len: i16) callconv(.c) u32 {
    controller.transmit(data[0..@intCast(@max(0, len))]);
    return 0;
}

// RADIOAES owns an inner mask. In measurement images bracket the whole
// call with PRIMASK so a preemption cannot inflate its duration.
const engine = if (options.masked_sample == null and options.fail_packet == null) aes else struct {
    pub fn encrypt_block(key: *const aes.Block, input: *const aes.Block, output: *aes.Block) aes.Error!void {
        const enabled = enter();
        defer leave(enabled);
        try aes.encrypt_block(key, input, output);
    }

    pub fn ccm_ble(key: *const aes.Block, nonce: *const [13]u8, header: u8, data: []u8, mic: aes.Mic) aes.PacketError!void {
        const enabled = enter();
        defer leave(enabled);
        if (options.fail_packet) |inject| {
            if (inject(mic == .write, data)) {
                // Honour the engine error contract before returning to Bindings.
                std.crypto.secureZero(u8, data);
                if (mic == .write) mic.write.* = @splat(0);
                return error.EngineFault;
            }
        }
        try aes.ccm_ble(key, nonce, header, data, mic);
    }
};

/// The self-test exercises the same entry points exported to the controller.
pub const crypto = @import("ble_crypto.zig").Bindings(engine, &failures);
pub const KeyDescriptor = @import("ble_crypto.zig").Descriptor;

pub fn export_functions() void {
    comptime {
        // The library supplies a weak fallback, so require this hook by name.
        @export(&transmit, .{ .name = "hci_common_transport_transmit" });
        platform.export_bluetooth_functions();
        platform.rail.export_assertion();
        memory.export_functions(Memory, &heap);
        for (std.meta.declarations(crypto)) |name| @export(&@field(crypto, name), .{ .name = name });
        @export(&common, .{ .name = "sli_bluetooth_common_default_config" });
        for (std.meta.declarations(Hooks)) |name| @export(&@field(Hooks, name), .{ .name = name });
    }
}

// sl_btctrl_init.c, sl_btctrl_config.h and sl_btctrl_scheduler_priority_config.h.
// Check the phase immediately before each call, including the void ones.
fn initialize() u32 {
    const failed = ll.SL_STATUS_FAIL;
    if (fault() != null) return failed;
    if (ll.sl_btctrl_is_initialized()) return 0;
    if (!controller.starting()) {
        controller.fail(.unexpected_start);
        return failed;
    }
    var config: ll.struct_sl_btctrl_config = undefined;
    ll.sl_btctrl_init_config(&config);
    config.buffer_memory = options.buffer_memory;
    if (fault() != null) return failed;
    ll.sl_btctrl_configure_le_buffer_size(3);
    if (fault() != null) return failed;
    var status = ll.sl_btctrl_init_mem(&config);
    if (status != 0) return status;

    config.conn_ce_length_min = 3;
    config.rtos_enabled = false;
    config.tx_power_min = std.math.minInt(i16);
    config.tx_power_max = @as(i16, options.max_power_dbm) * 10;
    config.txGain = 0;
    config.rxGain = 0;
    config.linklayer_irq_priority = @backingInt(sw_priority);
    config.radio_irq_priority = @backingInt(priority);
    config.sleepClockAccuracy = 50;
    if (fault() != null) return failed;
    status = ll.sl_btctrl_init_ll(&config);
    if (status != 0) return status;
    var table: ll.sl_btctrl_ll_priorities = .{
        .scan_min = 191,
        .scan_max = 143,
        .scan_step = 4,
        .adv_min = 175,
        .adv_max = 127,
        .adv_step = 4,
        .conn_min = 135,
        .conn_max = 0,
        .init_min = 55,
        .init_max = 15,
        .rail_mapping_offset = 16,
        .rail_mapping_range = 16,
        .pawr_tx_min = 15,
        .pawr_tx_max = 5,
        .pawr_rx_min = 20,
        .pawr_rx_max = 10,
        .iso_conn_min = 120,
        .iso_conn_max = 64,
    };
    if (fault() != null) return failed;
    ll.sl_btctrl_configure_scheduler_priorities(&table);
    inline for (.{ ll.sl_btctrl_init_adv, ll.sl_btctrl_init_scan, ll.sl_btctrl_init_conn, ll.sl_btctrl_init_phy }) |init| {
        if (fault() != null) return failed;
        init();
    }
    if (fault() != null) return failed;
    status = ll.sl_btctrl_init_basic(1, 1, 1);
    if (status != 0) return status;
    var adv: ll.struct_sl_btctrl_adv_config = .{};
    if (fault() != null) return failed;
    status = ll.sl_btctrl_config_adv(&adv);
    if (status != 0) return status;
    if (fault() != null) return failed;
    ll.sl_btctrl_configure_completed_packets_reporting(4, 3);
    if (fault() != null) return failed;
    ll.sl_btctrl_configure_max_queued_adv_reports(10);
    inline for (.{
        ll.sl_bthci_init_upper,
        ll.sl_bthci_init_vs,
        ll.sl_btctrl_hci_parser_init_default,
        ll.sl_btctrl_hci_parser_init_conn,
        ll.sl_btctrl_hci_parser_init_adv,
        ll.sl_btctrl_hci_parser_init_phy,
    }) |init| {
        if (fault() != null) return failed;
        init();
    }
    return 0;
}

// em_cmu.h, Series 2 CMU_Clock_TypeDef. SYSRTC can be named by
// branch or by peripheral. Both LF sources in clocks.zig run at 32768 Hz.
fn gate(comptime name: []const u8) u32 {
    return 1 << 5 | @bitOffsetOf(@TypeOf(mz.chip.peripherals.CMU.CLKEN0).underlying_type, name);
}

const Hooks = struct {
    pub fn CMU_ClockFreqGet(clock: c_uint) callconv(.c) u32 {
        const rates = hal.clocks.rates;
        switch (clock) {
            1 << 7, 3 << 7 => return rates.cpu,
            5 << 7 => return rates.pclk,
            8 << 7 => return rates.em01a,
            gate("HFXO0") => return hal.board_options.hfxo_hz,
            gate("LFXO"), gate("LFRCO"), gate("SYSRTC0"), 12 << 7, 14 << 7, 15 << 7 => return 32768,
            else => {
                controller.fail(.{ .unknown_clock = clock });
                return 0;
            },
        }
    }

    pub fn sl_btctrl_init() callconv(.c) u32 {
        return initialize();
    }

    pub fn sl_btctrl_init_tasklets() callconv(.c) void {
        if (fault() == null) ll.sl_btctrl_init_adv_tasklet();
        if (fault() == null) ll.sl_btctrl_init_conn_tasklet();
    }

    pub fn sl_btctrl_raise_events(bits: u32) callconv(.c) void {
        controller.raise_events(bits);
    }

    // In-process HCI Reset never resets the chip (Zephyr sl_btctrl_hci_reset_shim.c).
    pub fn sl_btctrl_hci_reset() callconv(.c) void {}
    pub fn sl_btctrl_reset_set_custom_reason(_: u32) callconv(.c) void {}
    pub fn sl_btctrl_reset_clear_custom_reason() callconv(.c) void {}
    pub fn sl_btctrl_reset_get_custom_reason() callconv(.c) u32 {
        return 0;
    }

    pub fn psa_crypto_init() callconv(.c) i32 {
        return 0;
    }

    pub fn psa_generate_random(out: [*]u8, len: usize) callconv(.c) i32 {
        random.fill(mask, engine.encrypt_block, &failures, out[0..len]);
        return 0;
    }
};
