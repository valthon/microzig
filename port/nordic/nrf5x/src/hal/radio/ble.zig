//! Foreground Bluetooth LE controller for the nRF52840.
const std = @import("std");
const microzig = @import("microzig");
const HCI_Transport = microzig.drivers.base.HCI_Transport;
const SMP_Crypto = microzig.drivers.base.SMP_Crypto;
const entropy = @import("ble/entropy.zig");
const crypto = @import("ble/crypto.zig");
const hci = @import("ble/hci_command.zig");
const memory = @import("ble/memory.zig");
const time = @import("../time.zig");
const sdc = @import("nrf_sdc");
const coex_enabled = @import("../../hal.zig").coex_enabled;
const coex_timing = @import("ieee802154_coex.zig");
const coex = if (coex_enabled) @import("ieee802154.zig") else struct {};
var timeslot_context: if (coex_enabled) [sdc.MPSL_TIMESLOT_CONTEXT_SIZE]u8 else void align(4) = undefined;

pub const Ble = Controller(Hardware);
var owner: ?*Ble = null;

pub const LowFrequencyClock = enum { crystal, rc };
pub const EntropyEvent = entropy.Event;
/// The instrumented critical sections of a BLE image: the BLE glue's own, and `usbd_ep0`, the
/// USBD port's EP0 guard, write and confirm (`hal/usbd.zig:USBD.ep0_mask`).
pub const CriticalSectionSite = enum {
    init_claim_owner,
    init_failure_cleanup,
    service_pending_timestamp,
    usbd_ep0,
};
pub const LowPriorityStats = struct {
    longest_gap_us: u64 = 0,
    handled: u64 = 0,
};

const calibration_interval_us = 4_000_000; // mpsl_clock.h, MPSL_RECOMMENDED_RC_CTIV.
const hfclk_timeout_us = 14_000; // Ten times MPSL_CLOCK_HF_LATENCY_WORST_CASE.
const InitError = error{ AlreadyInitialized, MpslInit };
const HfclkError = error{ NotInitialized, HfclkUnavailable };
const Line = enum { RADIO, RTC0, TIMER0, CLOCK_POWER, ECB, EGU5_SWI5 };
const Config = enum { central, peripheral, buffer, adv, adv_buffer, scan_buffer, fal };
const Support = enum { adv, peripheral, central };

fn Controller(comptime Backend: type) type {
    return struct {
        const Self = @This();
        const Phase = enum { uninitialized, mpsl_only, enabled, init_failed, failed };
        const Reply = struct { bytes: [hci.max_event_size]u8, len: usize };

        phase: Phase = .uninitialized,
        low_priority_pending: bool = false,
        low_priority_pended_at: u64 = undefined,
        stats: LowPriorityStats = .{},
        calibration_due_us: ?u64 = null,
        entropy_pool: Backend.Pool = .{},
        provider: Backend.Provider = .{},
        pool: [Backend.pool_size]u8 align(memory.pool_alignment) = undefined,
        reply: ?Reply = null,
        hfclk_requests: usize = 0,

        /// The handle must stay at this address for the boot, including after init errors.
        pub fn init(self: *Self, clock: LowFrequencyClock) InitError!void {
            {
                const cs = Backend.critical_sections(.init_claim_owner).enter_critical_section();
                defer cs.leave();
                if (Backend.owner_ptr().* != null) return error.AlreadyInitialized;
                Backend.owner_ptr().* = self;
            }
            Backend.install_vectors();
            Backend.set_priorities();
            Backend.unpend(.EGU5_SWI5);
            Backend.clear_power_interrupt_enables(.{
                .POFWARN = .Enabled,
                .SLEEPENTER = .Enabled,
                .SLEEPEXIT = .Enabled,
                .USBDETECTED = .Enabled,
                .USBREMOVED = .Enabled,
                .USBPWRRDY = .Enabled,
            });

            switch (Backend.mpsl_init(clock, mpsl_assert)) {
                0 => {},
                Backend.err_invalid => {
                    {
                        const cs = Backend.critical_sections(.init_failure_cleanup).enter_critical_section();
                        defer cs.leave();
                        inline for (comptime std.meta.tags(Line)) |line| {
                            Backend.disable(line);
                            Backend.unpend(line);
                        }
                    }
                    self.phase = .init_failed;
                    return error.MpslInit;
                },
                // -NRF_EPERM means MPSL already owns the lines. Only -NRF_EINVAL
                // documents a failed initialization that permits cleanup (mpsl.h).
                else => {
                    Backend.reset_chip();
                    return error.MpslInit;
                },
            }

            if (coex_enabled and sdc.mpsl_timeslot_session_count_set(&timeslot_context, 1) != 0)
                reset();
            if (Backend.set_latency() != 0 or !Backend.start_time()) {
                Backend.reset_chip();
                return error.MpslInit;
            }
            Backend.start_entropy(&self.entropy_pool);
            if (@atomicLoad(bool, &self.low_priority_pending, .acquire))
                self.low_priority_pended_at = Backend.read_unchecked();
            if (clock == .rc) self.calibration_due_us = Backend.now_us() +| calibration_interval_us;
            self.provider.pool = &self.entropy_pool;
            self.phase = .mpsl_only;
        }

        pub fn enable(self: *Self) error{ NotInitialized, AlreadyEnabled, Failed, InvalidStaticAddress, SdcInit, SdcSupport, SdcConfig, PoolTooSmall, SdcRandSource, SdcEnable }!void {
            switch (self.phase) {
                .uninitialized => return error.NotInitialized,
                .enabled => return error.AlreadyEnabled,
                .init_failed, .failed => return error.Failed,
                .mpsl_only => {},
            }
            errdefer self.phase = .failed;
            _ = try static_address();
            if (Backend.sdc_init(sdc_fault) != 0) return error.SdcInit;
            inline for (comptime std.meta.tags(Support)) |role| {
                if (Backend.support(role) != 0) return error.SdcSupport;
            }
            inline for (comptime std.meta.tags(Config)) |config| {
                if (Backend.configure(config) < 0) return error.SdcConfig;
            }
            const required = Backend.memory_required();
            if (required < 0) return error.SdcConfig;
            if (required > self.pool.len) return error.PoolTooSmall;
            if (Backend.register_random(rand_poll) != 0) return error.SdcRandSource;
            if (Backend.sdc_enable(sdc_ready, &self.pool) != 0) return error.SdcEnable;
            if (coex_enabled) {
                if (sdc.sdc_hci_cmd_vs_conn_event_extend(&.{ .enable = 0 }) != 0 or
                    sdc.sdc_hci_cmd_vs_event_length_set(&.{ .event_length_us = 7500 }) != 0)
                    return error.SdcConfig;
            }
            self.phase = .enabled;
        }

        fn mpsl_running(self: *const Self) bool {
            return switch (self.phase) {
                .mpsl_only, .enabled, .failed => true,
                .uninitialized, .init_failed => false,
            };
        }

        fn swi5_interrupt() callconv(.c) void {
            const self = Backend.owner_ptr().* orelse return Backend.reset_chip();
            if (!@atomicLoad(bool, &self.low_priority_pending, .monotonic)) {
                self.low_priority_pended_at = Backend.read_unchecked();
                @atomicStore(bool, &self.low_priority_pending, true, .release);
            }
            if (coex_enabled) coex.coex_low_priority_wake();
        }

        fn rng_interrupt() callconv(.c) void {
            const self = Backend.owner_ptr().* orelse return Backend.reset_chip();
            Backend.Pool.rng_interrupt(&self.entropy_pool);
        }

        fn mpsl_assert(_: [*c]const u8, _: u32) callconv(.c) void {
            if (Backend.owner_ptr().* == null) Backend.reset_chip();
        }

        fn sdc_fault(_: [*c]const u8, _: u32) callconv(.c) void {
            if (Backend.owner_ptr().* == null) Backend.reset_chip();
        }

        fn sdc_ready() callconv(.c) void {
            if (Backend.owner_ptr().* == null) Backend.reset_chip();
        }

        fn rand_poll(out: [*c]u8, len: u8) callconv(.c) void {
            const self = Backend.owner_ptr().* orelse return Backend.reset_chip();
            Backend.Pool.rand_poll(&self.entropy_pool, out[0..len]);
        }

        fn hfclk_ready(_: Backend.ClockEvent) callconv(.c) void {
            if (Backend.owner_ptr().* == null) Backend.reset_chip();
        }

        pub fn service(self: *Self) void {
            if (!self.mpsl_running()) return;
            if (@atomicLoad(bool, &self.low_priority_pending, .acquire)) {
                const pended_at = snapshot: {
                    // Allow SWI5 to write a new timestamp only after we copy this one.
                    const cs = Backend.critical_sections(.service_pending_timestamp).enter_critical_section();
                    defer cs.leave();
                    @atomicStore(bool, &self.low_priority_pending, false, .monotonic);
                    break :snapshot self.low_priority_pended_at;
                };
                record_gap(&self.stats, Backend.now_us() -| pended_at);
                Backend.process();
            }
            if (self.calibration_due_us) |due| {
                const now = Backend.now_us();
                if (now >= due) {
                    Backend.calibrate();
                    self.calibration_due_us = now +| calibration_interval_us;
                }
            }
            if (coex_enabled) coex.coex_service();
        }

        pub fn low_priority_stats(self: *Self) LowPriorityStats {
            if (!self.mpsl_running()) return .{};
            var stats = self.stats;
            self.stats = .{};
            if (@atomicLoad(bool, &self.low_priority_pending, .acquire))
                record_gap(&stats, Backend.now_us() -| self.low_priority_pended_at);
            return stats;
        }

        fn record_gap(stats: *LowPriorityStats, gap: u64) void {
            stats.longest_gap_us = @max(stats.longest_gap_us, gap);
            stats.handled +|= 1;
        }

        pub fn transport(self: *Self) HCI_Transport {
            return .{ .ptr = self, .vtable = &.{
                .send_command_fn = send_command,
                .send_acl_fn = send_acl,
                .receive_fn = receive,
                .now_ms_fn = now_ms,
            } };
        }

        pub fn security_crypto(self: *Self) SMP_Crypto {
            return self.provider.interface();
        }

        fn from_context(ctx: *anyopaque) *Self {
            return @ptrCast(@alignCast(ctx));
        }

        fn send_command(ctx: *anyopaque, packet: []const u8) HCI_Transport.Error!void {
            const self = from_context(ctx);
            if (self.phase != .enabled) return error.NotEnabled;
            if (self.reply != null) return error.Busy;
            var reply: Reply = undefined;
            reply.len = try Backend.dispatch(packet, &reply.bytes);
            self.reply = reply;
        }

        fn send_acl(ctx: *anyopaque, packet: []const u8) HCI_Transport.Error!void {
            const self = from_context(ctx);
            if (self.phase != .enabled) return error.NotEnabled;
            // Core v6.2 Vol 4 Part E §5.4.2. SDC receives a pointer without a length.
            if (packet.len < 4 or std.mem.readInt(u16, packet[2..4], .little) != packet.len - 4 or
                packet.len > Backend.max_acl_size) return error.InvalidPacket;
            if (Backend.data_put(packet.ptr) != 0) return error.InvalidPacket;
        }

        fn receive(ctx: *anyopaque, timeout_ms: u32) HCI_Transport.Error!HCI_Transport.Packet {
            const self = from_context(ctx);
            if (self.phase != .enabled) return error.NotEnabled;
            var packet: HCI_Transport.Packet = undefined;
            if (HCI_Transport.observe_receipt_time) packet.received_us = null;
            if (self.reply) |reply| {
                self.reply = null;
                packet.kind = .event;
                packet.len = @intCast(reply.len);
                @memcpy(packet.bytes[0..reply.len], reply.bytes[0..reply.len]);
                return packet;
            }
            const deadline = if (timeout_ms == 0) 0 else Backend.now_us() +| @as(u64, timeout_ms) * 1000;
            while (true) {
                self.service();
                if (try Backend.hci_get(&packet)) return packet;
                if (timeout_ms == 0 or Backend.now_us() >= deadline) return error.Timeout;
            }
        }

        fn now_ms(ctx: *anyopaque) u64 {
            const self = from_context(ctx);
            if (!self.mpsl_running()) {
                time.panic_before_ble_init();
                return 0;
            }
            return Backend.now_us() / 1000;
        }

        fn request_clock(self: *Self) HfclkError!void {
            if (!self.mpsl_running()) return error.NotInitialized;
            if (self.hfclk_requests == 0) {
                const deadline = Backend.now_us() +| hfclk_timeout_us;
                if (Backend.hfclk_request(hfclk_ready) != 0) return error.HfclkUnavailable;
                errdefer self.release_clock_source();
                while (Backend.now_us() < deadline) {
                    if (try Backend.hfclk_running()) break;
                    self.service();
                } else return error.HfclkUnavailable;
            }
            self.hfclk_requests = std.math.add(usize, self.hfclk_requests, 1) catch return error.HfclkUnavailable;
        }

        fn request_clock_bounded(self: *Self) HfclkError!void {
            if (!self.mpsl_running()) return error.NotInitialized;
            if (self.hfclk_requests != 0) return self.request_clock();
            const deadline = Backend.now_us() +| hfclk_timeout_us;
            if (Backend.hfclk_request(hfclk_ready) != 0) return error.HfclkUnavailable;
            errdefer self.release_clock_source();
            for (0..coex_timing.spin_checks(hfclk_timeout_us)) |_| {
                if (Backend.now_us() >= deadline) break;
                if (try Backend.hfclk_running()) {
                    self.hfclk_requests = 1;
                    return;
                }
                self.service();
            }
            return error.HfclkUnavailable;
        }

        fn release_clock(self: *Self) error{NotInitialized}!void {
            if (!self.mpsl_running()) return error.NotInitialized;
            if (self.hfclk_requests == 0) return;
            self.hfclk_requests -= 1;
            if (self.hfclk_requests == 0) self.release_clock_source();
        }

        fn release_clock_source(_: *Self) void {
            if (Backend.hfclk_release() != 0) Backend.reset_chip();
        }

        fn read_temperature(self: *const Self) error{NotInitialized}!i32 {
            if (!self.mpsl_running()) return error.NotInitialized;
            return Backend.temperature();
        }
    };
}

/// Foreground only. USB holds its request for the lifetime of the driver.
pub fn hfclk_request() HfclkError!void {
    const self = owner orelse return error.NotInitialized;
    return self.request_clock();
}

pub fn hfclk_release() error{NotInitialized}!void {
    const self = owner orelse return error.NotInitialized;
    return self.release_clock();
}

/// Draw from the controller's foreground entropy pool.
pub fn random_bytes(out: []u8) error{ NotInitialized, Timeout }!void {
    const self = owner orelse return error.NotInitialized;
    if (!self.mpsl_running()) return error.NotInitialized;
    try self.entropy_pool.take(out);
}

pub fn coex_hfclk_request() HfclkError!void {
    if (!coex_enabled) @compileError("coex_hfclk_request requires both radios");
    const self = owner orelse return error.NotInitialized;
    return self.request_clock_bounded();
}

pub fn coex_random_bytes(out: *[8]u8) error{ NotInitialized, Timeout }!void {
    if (!coex_enabled) @compileError("coex_random_bytes requires both radios");
    const self = owner orelse return error.NotInitialized;
    if (!self.mpsl_running()) return error.NotInitialized;
    return self.entropy_pool.take_coex_seed(out);
}

pub fn coex_lfclk_is_rc() bool {
    if (!coex_enabled) @compileError("coex_lfclk_is_rc requires both radios");
    const self = owner orelse reset();
    return self.calibration_due_us != null;
}

pub fn coex_reset_chip() noreturn {
    if (!coex_enabled) @compileError("coex_reset_chip requires both radios");
    reset();
}

/// Die temperature in quarter degrees Celsius (nrfxlib mpsl_temp.h).
pub fn temperature() error{NotInitialized}!i32 {
    const self = owner orelse return error.NotInitialized;
    return self.read_temperature();
}

pub fn service() void {
    if (owner) |self| self.service();
}

/// Factory identity in HCI byte order. An invalid factory value cannot identify this device.
pub fn static_address() error{InvalidStaticAddress}![6]u8 {
    const ficr = microzig.chip.peripherals.FICR;
    return encode_static_address(ficr.DEVICEADDR[0].read().DEVICEADDR, ficr.DEVICEADDR[1].read().DEVICEADDR);
}

fn encode_static_address(low: u32, high: u32) error{InvalidStaticAddress}![6]u8 {
    // nRF52840 PS, FICR DEVICEADDR; Bluetooth Core v6.2 Vol 6 Part B §1.3.2.1.
    const high_random: u14 = @truncate(high);
    const random = (@as(u46, high_random) << 32) | low;
    if (random == 0 or random == std.math.maxInt(u46)) return error.InvalidStaticAddress;
    var address: [6]u8 = undefined;
    std.mem.writeInt(u48, &address, @as(u48, random) | (0b11 << 46), .little);
    return address;
}

pub const swi5_interrupt = Ble.swi5_interrupt;
pub const rng_interrupt = Ble.rng_interrupt;

pub fn ecb_interrupt() callconv(.c) void {
    reset();
}

const Hardware = struct {
    const cpu = microzig.cpu;
    const irq = cpu.interrupt;
    const Pool = entropy.Pool;
    const Provider = crypto.MpslProvider(sdc);
    const pool_size = memory.pool_size;
    const max_acl_size = sdc.HCI_DATA_PACKET_MAX_SIZE;
    const err_invalid = -sdc.NRF_EINVAL;
    const ClockEvent = sdc.mpsl_clock_evt_type_t;
    fn critical_sections(comptime site: CriticalSectionSite) type {
        return microzig.interrupt.critical_sections(site);
    }

    const reset_chip = reset;
    const dispatch = hci.dispatch;
    const read_unchecked = struct {
        fn read() u64 {
            return time.read_unchecked().to_us();
        }
    }.read;

    fn owner_ptr() *?*Ble {
        return &owner;
    }

    fn install_vectors() void {
        const table = if (cpu.using_ram_vector_table or microzig.config.ram_image)
            @intFromPtr(&cpu.ram_vector_table)
        else
            @intFromPtr(@extern(*const anyopaque, .{ .name = "_vector_table" }));
        cpu.peripherals.scb.VTOR = table;
        asm volatile ("dsb\nisb" ::: .{ .memory = true });
    }

    fn set_priorities() void {
        comptime if (microzig.chip.properties.interrupt_priority_bits != 3)
            @compileError("nRF BLE requires 3 interrupt priority bits");
        inline for (comptime std.meta.tags(cpu.Interrupt)) |line| {
            if (@backingInt(line) >= 0) irq.set_priority(line, @fromBackingInt(switch (line) {
                .RADIO, .RTC0, .TIMER0, .ECB => 0,
                .CLOCK_POWER, .EGU5_SWI5 => 6,
                .TIMER3 => if (coex_enabled) 1 else 2,
                else => 2,
            }));
        }
    }

    fn unpend(comptime line: Line) void {
        irq.clear_pending(@field(cpu.Interrupt, @tagName(line)));
    }

    fn disable(comptime line: Line) void {
        irq.disable(@field(cpu.Interrupt, @tagName(line)));
    }

    const PowerIntenclr = @TypeOf(microzig.chip.peripherals.POWER.INTENCLR).underlying_type;

    fn clear_power_interrupt_enables(events: PowerIntenclr) void {
        // nRF52840 PS v1.11, POWER and CLOCK INTENCLR share an address.
        microzig.chip.peripherals.POWER.INTENCLR.write(events);
    }

    fn mpsl_init(clock: LowFrequencyClock, handler: sdc.mpsl_assert_handler_t) i32 {
        const config: sdc.mpsl_clock_lfclk_cfg_t = .{
            .source = if (clock == .rc) sdc.MPSL_CLOCK_LF_SRC_RC else sdc.MPSL_CLOCK_LF_SRC_XTAL,
            .rc_ctiv = if (clock == .rc) sdc.MPSL_RECOMMENDED_RC_CTIV else 0,
            .rc_temp_ctiv = if (clock == .rc) sdc.MPSL_RECOMMENDED_RC_TEMP_CTIV else 0,
            .accuracy_ppm = if (clock == .rc) 500 else sdc.MPSL_DEFAULT_CLOCK_ACCURACY_PPM,
            .skip_wait_lfclk_started = false,
        };
        return sdc.mpsl_init(&config, sdc.EGU5_SWI5_IRQn, handler);
    }

    fn set_latency() i32 {
        return sdc.mpsl_clock_hfclk_latency_set(sdc.MPSL_CLOCK_HF_LATENCY_WORST_CASE);
    }

    fn start_time() bool {
        time.start_ble() catch return false;
        return true;
    }

    fn start_entropy(pool: *Pool) void {
        pool.start();
    }

    fn now_us() u64 {
        return time.get_time_since_boot().to_us();
    }

    const process = sdc.mpsl_low_priority_process;
    const calibrate = sdc.mpsl_calibration_timer_handle;
    const sdc_init = sdc.sdc_init;
    const sdc_enable = sdc.sdc_enable;
    const data_put = sdc.sdc_hci_data_put;

    fn support(comptime role: Support) i32 {
        return sdc.sdc_support_helper(switch (role) {
            .adv => sdc.sdc_support_adv,
            .peripheral => sdc.sdc_support_peripheral,
            .central => sdc.sdc_support_central,
        });
    }

    fn configure(comptime config: Config) i32 {
        const setting: struct { u8, sdc.sdc_cfg_t } = switch (config) {
            .central => .{ sdc.SDC_CFG_TYPE_CENTRAL_COUNT, .{ .central_count = .{ .count = memory.central_count } } },
            .peripheral => .{ sdc.SDC_CFG_TYPE_PERIPHERAL_COUNT, .{ .peripheral_count = .{ .count = memory.peripheral_count } } },
            .buffer => .{ sdc.SDC_CFG_TYPE_BUFFER_CFG, .{ .buffer_cfg = .{
                .tx_packet_size = memory.tx_packet_size,
                .rx_packet_size = memory.rx_packet_size,
                .tx_packet_count = memory.tx_packet_count,
                .rx_packet_count = memory.rx_packet_count,
            } } },
            .adv => .{ sdc.SDC_CFG_TYPE_ADV_COUNT, .{ .adv_count = .{ .count = memory.advertising_set_count } } },
            .adv_buffer => .{ sdc.SDC_CFG_TYPE_ADV_BUFFER_CFG, .{ .adv_buffer_cfg = .{ .max_adv_data = memory.advertising_buffer_size } } },
            .scan_buffer => .{ sdc.SDC_CFG_TYPE_SCAN_BUFFER_CFG, .{ .scan_buffer_cfg = .{ .count = memory.scan_buffer_count } } },
            .fal => .{ sdc.SDC_CFG_TYPE_FAL_SIZE, .{ .fal_size = memory.filter_accept_list_size } },
        };
        return sdc.sdc_cfg_set(sdc.SDC_DEFAULT_RESOURCE_CFG_TAG, setting[0], &setting[1]);
    }

    fn memory_required() i32 {
        return sdc.sdc_cfg_set(sdc.SDC_DEFAULT_RESOURCE_CFG_TAG, sdc.SDC_CFG_TYPE_NONE, null);
    }

    fn register_random(comptime callback: @FieldType(sdc.sdc_rand_source_t, "rand_poll")) i32 {
        const callbacks = struct {
            const source: sdc.sdc_rand_source_t = .{ .rand_poll = callback };
        };
        return sdc.sdc_rand_source_register(&callbacks.source);
    }

    fn hci_get(packet: *HCI_Transport.Packet) HCI_Transport.Error!bool {
        comptime std.debug.assert(@sizeOf(@FieldType(HCI_Transport.Packet, "bytes")) >= sdc.HCI_MSG_BUFFER_MAX_SIZE);
        var kind: u8 = undefined;
        switch (sdc.sdc_hci_get(&packet.bytes, &kind)) {
            0 => {},
            -sdc.NRF_EAGAIN => return false,
            else => return error.TransportFailed,
        }
        switch (kind) {
            sdc.SDC_HCI_MSG_TYPE_EVT => {
                packet.kind = .event;
                packet.len = @as(u16, packet.bytes[1]) + @as(u16, sdc.HCI_EVENT_HEADER_SIZE);
            },
            sdc.SDC_HCI_MSG_TYPE_DATA => {
                packet.kind = .acl;
                const len = std.mem.readInt(u16, packet.bytes[2..4], .little);
                if (len > @as(u16, sdc.HCI_DATA_MAX_SIZE)) return error.TransportFailed;
                packet.len = len + @as(u16, sdc.HCI_DATA_HEADER_SIZE);
            },
            else => return error.TransportFailed,
        }
        return true;
    }

    fn hfclk_request(callback: sdc.mpsl_clock_hfclk_request_callback_t) i32 {
        return sdc.mpsl_clock_hfclk_src_request(sdc.MPSL_CLOCK_HF_SRC_XO, callback);
    }

    fn hfclk_running() error{HfclkUnavailable}!bool {
        var running: u32 = undefined;
        if (sdc.mpsl_clock_hfclk_src_is_running(sdc.MPSL_CLOCK_HF_SRC_XO, &running) != 0)
            return error.HfclkUnavailable;
        return running != 0;
    }

    fn hfclk_release() i32 {
        return sdc.mpsl_clock_hfclk_src_release(sdc.MPSL_CLOCK_HF_SRC_XO);
    }

    const temperature = sdc.mpsl_temperature_get;
};

pub fn reset() noreturn {
    microzig.cpu.interrupt.disable_interrupts();
    nvic_system_reset();
}

// CMSIS Core (core_cm4.h, NVIC_SystemReset). The translated header exposes
// an extern declaration for this inline routine, so issue the request via Mmio.
fn nvic_system_reset() noreturn {
    const scb = microzig.cpu.peripherals.scb;
    asm volatile ("dsb" ::: .{ .memory = true });
    scb.AIRCR.write(.{
        .VECTRESET = 0,
        .VECTCLRACTIVE = 0,
        .SYSRESETREQ = 1,
        .PRIGROUP = scb.AIRCR.read().PRIGROUP,
        .ENDIANNESS = 0,
        .VECTKEY = 0x05FA,
    });
    asm volatile ("dsb" ::: .{ .memory = true });
    while (true) microzig.cpu.nop();
}

const TestBle = Controller(Fake);
const Fake = struct {
    const Pool = entropy.TestPool;
    const Provider = crypto.TestProvider;
    const pool_size = 3778;
    const max_acl_size = 255;
    const err_permission = -1;
    const err_invalid = -22;
    const ClockEvent = c_uint;
    const FaultHandler = *const fn ([*c]const u8, u32) callconv(.c) void;
    const State = struct {
        owner: ?*TestBle = null,
        calls: [128]Call = undefined,
        count: usize = 0,
        clock_reads: usize = 0,
        clock_us: u64 = 0,
        tick_us: u64 = 0,
        init_status: i32 = 0,
        latency_status: i32 = 0,
        requirement: i32 = pool_size,
        inject_init: bool = false,
        inject_process: bool = false,
        process_us: u64 = 0,
        swi_injections: usize = 0,
        rng_injections: usize = 0,
        early_timestamp: ?u64 = null,
        critical: bool = false,
        quiet_clock_wait: bool = false,
        hfclk_available: bool = false,
        hfclk_ready_after_process: bool = false,
        hfclk_status: i32 = 0,
        event_ready: bool = false,
    };
    const Call = union(enum) {
        lock,
        unlock,
        vectors,
        priorities,
        unpend: Line,
        clear_power_interrupt_enables: u32,
        mpsl_init,
        latency,
        start_time,
        start_entropy,
        unchecked_time,
        disable: Line,
        reset,
        sdc_init,
        support: Support,
        configure: Config,
        memory_required,
        register_random,
        sdc_enable,
        process,
        calibrate,
        dispatch,
        data_put,
        hci_get,
        hfclk_request,
        hfclk_poll,
        hfclk_release,
        temperature,
    };
    var state: State = .{};

    fn begin() void {
        state = .{};
        time.testing.reset();
        microzig.chip.peripherals.RTC1.COUNTER.raw = 0;
        microzig.chip.peripherals.RTC1.TASKS_START.raw = 0;
        microzig.chip.peripherals.FICR.DEVICEADDR = .{ .{ .raw = 0x76543210 }, .{ .raw = 0xbeef3629 } };
    }

    fn log(call: Call) void {
        if (state.quiet_clock_wait and call != .hfclk_request and call != .hfclk_release) return;
        state.calls[state.count] = call;
        state.count += 1;
    }

    fn trace() []const Call {
        return state.calls[0..state.count];
    }

    fn owner_ptr() *?*TestBle {
        return &state.owner;
    }

    fn critical_sections(comptime _: CriticalSectionSite) type {
        return @This();
    }

    fn enter_critical_section() struct {
        fn leave(_: @This()) void {
            std.debug.assert(state.critical);
            state.critical = false;
            log(.unlock);
        }
    } {
        std.debug.assert(!state.critical);
        state.critical = true;
        log(.lock);
        return .{};
    }

    fn during_init() void {
        std.debug.assert(state.owner.?.phase == .uninitialized);
    }

    fn install_vectors() void {
        during_init();
        log(.vectors);
    }

    fn set_priorities() void {
        during_init();
        log(.priorities);
    }

    fn unpend(comptime line: Line) void {
        during_init();
        std.debug.assert(state.critical == (state.count > 4));
        log(.{ .unpend = line });
    }

    fn disable(comptime line: Line) void {
        during_init();
        std.debug.assert(state.critical);
        log(.{ .disable = line });
    }

    const InterruptEnable = enum(u1) { Disabled, Enabled };
    // Model the POWER view of INTENCLR for the host's raw write trace.
    const PowerIntenclr = packed struct(u32) {
        reserved2: u2 = 0,
        POFWARN: InterruptEnable = .Disabled,
        reserved5: u2 = 0,
        SLEEPENTER: InterruptEnable = .Disabled,
        SLEEPEXIT: InterruptEnable = .Disabled,
        USBDETECTED: InterruptEnable = .Disabled,
        USBREMOVED: InterruptEnable = .Disabled,
        USBPWRRDY: InterruptEnable = .Disabled,
        padding: u22 = 0,
    };

    fn clear_power_interrupt_enables(events: PowerIntenclr) void {
        during_init();
        log(.{ .clear_power_interrupt_enables = @bitCast(events) });
    }

    fn mpsl_init(_: LowFrequencyClock, _: FaultHandler) i32 {
        during_init();
        log(.mpsl_init);
        if (state.inject_init) {
            std.debug.assert(!time.testing.ready());
            microzig.chip.peripherals.RTC1.COUNTER.raw = 7;
            TestBle.swi5_interrupt();
            state.swi_injections += 1;
            state.early_timestamp = state.owner.?.low_priority_pended_at;
        }
        return state.init_status;
    }

    fn set_latency() i32 {
        during_init();
        log(.latency);
        return state.latency_status;
    }

    fn start_time() bool {
        during_init();
        log(.start_time);
        std.debug.assert(!time.testing.ready());
        time.start_ble() catch return false;
        microzig.chip.peripherals.RTC1.COUNTER.raw = 33;
        return true;
    }

    fn start_entropy(pool: *Pool) void {
        during_init();
        log(.start_entropy);
        pool.start();
        if (state.inject_init) {
            pool.regs.value = 0x3e;
            pool.regs.event = true;
            TestBle.rng_interrupt();
            state.rng_injections += 1;
        }
    }

    fn read_unchecked() u64 {
        log(.unchecked_time);
        return state.clock_us + time.read_unchecked().to_us();
    }

    fn now_us() u64 {
        const rtc_now = time.get_time_since_boot().to_us();
        state.clock_reads += 1;
        defer state.clock_us += state.tick_us;
        return state.clock_us + rtc_now;
    }

    fn reset_chip() void {
        log(.reset);
    }

    fn sdc_init(_: FaultHandler) i32 {
        log(.sdc_init);
        return 0;
    }

    fn support(comptime role: Support) i32 {
        log(.{ .support = role });
        return 0;
    }

    fn configure(comptime config: Config) i32 {
        log(.{ .configure = config });
        return 0;
    }

    fn memory_required() i32 {
        log(.memory_required);
        return state.requirement;
    }

    fn register_random(_: *const fn ([*c]u8, u8) callconv(.c) void) i32 {
        log(.register_random);
        return 0;
    }

    fn sdc_enable(callback: *const fn () callconv(.c) void, memory_ptr: [*]u8) i32 {
        log(.sdc_enable);
        std.debug.assert(@intFromPtr(memory_ptr) % memory.pool_alignment == 0);
        callback();
        return 0;
    }

    fn process() void {
        std.debug.assert(!state.critical);
        log(.process);
        state.clock_us += state.process_us;
        if (state.hfclk_ready_after_process) state.hfclk_available = true;
        if (state.inject_process) {
            state.inject_process = false;
            TestBle.swi5_interrupt();
            state.swi_injections += 1;
        }
    }

    fn calibrate() void {
        log(.calibrate);
    }

    fn dispatch(packet: []const u8, event: *[hci.max_event_size]u8) error{InvalidPacket}!usize {
        log(.dispatch);
        return hci.dispatch_for_test(packet, event);
    }

    fn data_put(_: [*]const u8) i32 {
        log(.data_put);
        return 0;
    }

    fn hci_get(packet: *HCI_Transport.Packet) HCI_Transport.Error!bool {
        log(.hci_get);
        if (!state.event_ready) return false;
        state.event_ready = false;
        packet.kind = .event;
        packet.len = 2;
        packet.bytes[0..2].* = .{ 0xff, 0 };
        return true;
    }

    fn hfclk_request(callback: *const fn (ClockEvent) callconv(.c) void) i32 {
        log(.hfclk_request);
        callback(0);
        return state.hfclk_status;
    }

    fn hfclk_running() HfclkError!bool {
        log(.hfclk_poll);
        return state.hfclk_available;
    }

    fn hfclk_release() i32 {
        log(.hfclk_release);
        return 0;
    }

    fn temperature() i32 {
        log(.temperature);
        return 112;
    }
};

const init_through_mpsl = [_]Fake.Call{
    .lock,
    .unlock,
    .vectors,
    .priorities,
    .{ .unpend = .EGU5_SWI5 },
    .{ .clear_power_interrupt_enables = 0x3e4 },
    .mpsl_init,
};
const enable_trace: []const Fake.Call = &.{
    .sdc_init,
    .{ .support = .adv },
    .{ .support = .peripheral },
    .{ .support = .central },
    .{ .configure = .central },
    .{ .configure = .peripheral },
    .{ .configure = .buffer },
    .{ .configure = .adv },
    .{ .configure = .adv_buffer },
    .{ .configure = .scan_buffer },
    .{ .configure = .fal },
    .memory_required,
    .register_random,
    .sdc_enable,
};

test "ble: init clears only POWER interrupt enables before mpsl_init" {
    Fake.begin();
    var ble: TestBle = .{};
    try ble.init(.crystal);
    const expected: []const Fake.Call = &(init_through_mpsl ++ .{ .latency, .start_time, .start_entropy });
    try std.testing.expectEqualDeep(expected, Fake.trace());
}

test "ble: successful init starts the RTC and enters mpsl_only" {
    Fake.begin();
    var ble: TestBle = .{};
    try ble.init(.crystal);
    try std.testing.expectEqual(&ble, Fake.state.owner.?);
    try std.testing.expectEqual(.mpsl_only, ble.phase);
    try std.testing.expectEqual(@as(u32, 1), microzig.chip.peripherals.RTC1.TASKS_START.raw);
    try std.testing.expectEqual(@as(u64, 1007), time.get_time_since_boot().to_us());
    try std.testing.expectEqual(@as(u64, 1), ble.transport().now_ms());
    try std.testing.expectError(error.AlreadyStarted, time.start_ble());
}

test "ble: SWI5 and RNG fired inside init act as in mpsl_only with the phase uninitialized" {
    Fake.begin();
    Fake.state.inject_init = true;
    var ble: TestBle = .{};
    try ble.init(.crystal);
    try std.testing.expectEqual(1, Fake.state.swi_injections);
    try std.testing.expectEqual(1, Fake.state.rng_injections);
    try std.testing.expect(ble.low_priority_pending);
    var byte: [1]u8 = undefined;
    try ble.security_crypto().random(&byte);
    try std.testing.expectEqual(@as(u8, 0x3e), byte[0]);
    try std.testing.expectEqual(.mpsl_only, ble.phase);
}

test "ble: a handler finding owner null resets" {
    Fake.begin();
    TestBle.swi5_interrupt();
    TestBle.rng_interrupt();
    TestBle.mpsl_assert(null, 0);
    TestBle.sdc_fault(null, 0);
    TestBle.sdc_ready();
    TestBle.hfclk_ready(0);
    TestBle.rand_poll(null, 0);
    try std.testing.expectEqualDeep(@as([]const Fake.Call, &@as([7]Fake.Call, @splat(.reset))), Fake.trace());
}

test "ble: enable order and PoolTooSmall" {
    for ([_]bool{ false, true }) |too_small| {
        Fake.begin();
        var ble: TestBle = .{};
        try ble.init(.crystal);
        Fake.state.count = 0;
        Fake.state.requirement += @intFromBool(too_small);
        if (too_small) {
            try std.testing.expectError(error.PoolTooSmall, ble.enable());
            try std.testing.expectEqual(.failed, ble.phase);
            try std.testing.expectEqualDeep(enable_trace[0 .. enable_trace.len - 2], Fake.trace());
            try std.testing.expectError(error.Failed, ble.enable());
        } else {
            try ble.enable();
            try std.testing.expectEqual(.enabled, ble.phase);
            try std.testing.expectEqualDeep(enable_trace, Fake.trace());
            try std.testing.expectError(error.AlreadyEnabled, ble.enable());
        }
    }
}

test "ble: provider encryption runs in mpsl_only, enabled and failed" {
    for ([_]bool{ false, true }) |too_small| {
        Fake.begin();
        var ble: TestBle = .{};
        const provider = ble.security_crypto();
        try ble.init(.crystal);
        const key: [16]u8 = @splat(0xa5);
        const block: [16]u8 = @splat(0x55);
        const expected: [16]u8 = @splat(0xf0);
        try std.testing.expectEqual(expected, try provider.encrypt(&key, &block));
        if (too_small) {
            Fake.state.requirement += 1;
            try std.testing.expectError(error.PoolTooSmall, ble.enable());
        } else try ble.enable();
        try std.testing.expectEqual(expected, try provider.encrypt(&key, &block));
    }
}

test "ble: SWI5 during the process call runs it again" {
    Fake.begin();
    var ble: TestBle = .{};
    try ble.init(.crystal);
    Fake.state.inject_process = true;
    TestBle.swi5_interrupt();
    ble.service();
    try std.testing.expectEqual(1, Fake.state.swi_injections);
    try std.testing.expect(ble.low_priority_pending);
    ble.service();
    try std.testing.expect(!ble.low_priority_pending);
    try std.testing.expectEqual(2, ble.low_priority_stats().handled);
}

test "ble: reply slot is returned before sdc_hci_get" {
    Fake.begin();
    var ble: TestBle = .{};
    try ble.init(.crystal);
    try ble.enable();
    Fake.state.count = 0;
    Fake.state.event_ready = true;
    const link = ble.transport();
    try link.send_command(&.{ 0x03, 0x0c, 0 });
    try std.testing.expectError(error.Busy, link.send_command(&.{ 0x03, 0x0c, 0 }));
    const reply = try link.receive(0);
    if (HCI_Transport.observe_receipt_time) try std.testing.expectEqual(null, reply.received_us);
    try std.testing.expectEqualSlices(u8, &.{ 0x0e, 4, 1, 3, 0x0c, 0 }, reply.data());
    try std.testing.expectEqualDeep(@as([]const Fake.Call, &.{.dispatch}), Fake.trace());
    const queued = try link.receive(0);
    if (HCI_Transport.observe_receipt_time) try std.testing.expectEqual(null, queued.received_us);
    try std.testing.expectEqualSlices(u8, &.{ 0xff, 0 }, queued.data());
    try std.testing.expectError(error.Timeout, link.receive(0));
}

test "ble: receive polls service and get until the clock reaches its deadline" {
    Fake.begin();
    var ble: TestBle = .{};
    try ble.init(.crystal);
    try ble.enable();
    TestBle.swi5_interrupt();
    Fake.state.count = 0;
    Fake.state.tick_us = 1000;
    try std.testing.expectError(error.Timeout, ble.transport().receive(3));
    try std.testing.expectEqualDeep(@as([]const Fake.Call, &.{
        .lock, .unlock, .process, .hci_get, .hci_get,
    }), Fake.trace());
}

const ClockPanic = struct {
    var message: ?[]const u8 = null;

    fn capture(text: []const u8) void {
        message = text;
    }

    fn expect_reported() !void {
        try std.testing.expectEqualStrings("hal.time before hal.ble init", message orelse return error.PanicNotCalled);
    }
};

fn expect_transport_unavailable(ble: *TestBle) !void {
    const calls = Fake.state.count;
    const clock_reads = Fake.state.clock_reads;
    const link = ble.transport();
    try std.testing.expectError(error.NotEnabled, link.send_command(&.{ 3, 0x0c, 0 }));
    try std.testing.expectError(error.NotEnabled, link.send_acl(&.{ 0, 0, 0, 0 }));
    try std.testing.expectError(error.NotEnabled, link.receive(1));

    time.testing.on_panic = ClockPanic.capture;
    defer time.testing.on_panic = null;
    ClockPanic.message = null;
    _ = link.now_ms();
    try ClockPanic.expect_reported();
    try std.testing.expectEqual(calls, Fake.state.count);
    try std.testing.expectEqual(clock_reads, Fake.state.clock_reads);
}

fn expect_unavailable(ble: *TestBle, enable_error: anyerror) !void {
    const calls = Fake.state.count;
    try std.testing.expectError(enable_error, ble.enable());
    try expect_transport_unavailable(ble);
    ble.service();
    try std.testing.expectEqual(LowPriorityStats{}, ble.low_priority_stats());
    try std.testing.expectError(error.NotInitialized, ble.request_clock());
    try std.testing.expectError(error.NotInitialized, ble.release_clock());
    try std.testing.expectError(error.NotInitialized, ble.read_temperature());
    const provider = ble.security_crypto();
    var random: [1]u8 = undefined;
    try std.testing.expectError(error.CryptoFailed, provider.random(&random));
    const zero: [16]u8 = @splat(0);
    try std.testing.expectError(error.CryptoFailed, provider.encrypt(&zero, &zero));
    try std.testing.expectError(error.CryptoFailed, provider.start(.key_pair));
    provider.cancel();
    const base = std.crypto.ecc.P256.basePoint;
    var one: [32]u8 = @splat(0);
    one[31] = 1;
    try provider.start(.{ .dh = .{
        .private = one,
        .peer = .{ .x = base.x.toBytes(.big), .y = base.y.toBytes(.big) },
    } });
    try std.testing.expectEqual(null, try provider.step());
    provider.cancel();
    try std.testing.expectEqual(calls, Fake.state.count);
    try std.testing.expectEqual(0, Fake.state.clock_reads);

    time.testing.on_panic = ClockPanic.capture;
    defer time.testing.on_panic = null;
    const public_time = @import("../../hal.zig").time;
    ClockPanic.message = null;
    _ = public_time.get_time_since_boot();
    try ClockPanic.expect_reported();
}

test "ble: every entry point in uninitialized" {
    Fake.begin();
    var ble: TestBle = .{};
    try expect_unavailable(&ble, error.NotInitialized);
    try ble.init(.crystal);
}

test "ble: every entry point in init_failed" {
    Fake.begin();
    Fake.state.init_status = Fake.err_invalid;
    var ble: TestBle = .{};
    try std.testing.expectError(error.MpslInit, ble.init(.crystal));
    try expect_unavailable(&ble, error.Failed);
    try std.testing.expectError(error.AlreadyInitialized, ble.init(.crystal));
}

test "ble: AlreadyInitialized touches nothing" {
    Fake.begin();
    var first: TestBle = .{};
    var second: TestBle = .{};
    try first.init(.crystal);
    Fake.state.count = 0;
    try std.testing.expectError(error.AlreadyInitialized, second.init(.rc));
    try std.testing.expectEqualDeep(@as([]const Fake.Call, &.{ .lock, .unlock }), Fake.trace());
    try std.testing.expectEqual(&first, Fake.state.owner.?);
    try std.testing.expectEqual(.uninitialized, second.phase);
}

test "ble: a rejected second handle cannot use any transport entry point" {
    Fake.begin();
    var first: TestBle = .{};
    var second: TestBle = .{};
    try first.init(.crystal);
    try first.enable();
    try std.testing.expectError(error.AlreadyInitialized, second.init(.crystal));
    try std.testing.expectEqual(.uninitialized, second.phase);
    try std.testing.expectEqual(@as(u64, 1), first.transport().now_ms());
    try expect_transport_unavailable(&second);
}

test "ble: MpslInit disables and unpends the MPSL lines and SWI5 before init_failed" {
    Fake.begin();
    Fake.state.init_status = Fake.err_invalid;
    var ble: TestBle = .{};
    try std.testing.expectError(error.MpslInit, ble.init(.crystal));
    try std.testing.expectEqual(.init_failed, ble.phase);
    try std.testing.expectEqualDeep(@as([]const Fake.Call, &init_through_mpsl), Fake.trace()[0..init_through_mpsl.len]);
    try std.testing.expectEqualDeep(@as([]const Fake.Call, &.{
        .lock,
        .{ .disable = .RADIO },
        .{ .unpend = .RADIO },
        .{ .disable = .RTC0 },
        .{ .unpend = .RTC0 },
        .{ .disable = .TIMER0 },
        .{ .unpend = .TIMER0 },
        .{ .disable = .CLOCK_POWER },
        .{ .unpend = .CLOCK_POWER },
        .{ .disable = .ECB },
        .{ .unpend = .ECB },
        .{ .disable = .EGU5_SWI5 },
        .{ .unpend = .EGU5_SWI5 },
        .unlock,
    }), Fake.trace()[init_through_mpsl.len..]);
}

test "ble: -NRF_EPERM resets without touching a line" {
    Fake.begin();
    Fake.state.init_status = Fake.err_permission;
    var ble: TestBle = .{};
    try std.testing.expectError(error.MpslInit, ble.init(.crystal));
    const expected: []const Fake.Call = &(init_through_mpsl ++ .{.reset});
    try std.testing.expectEqualDeep(expected, Fake.trace());
    try std.testing.expectEqual(.uninitialized, ble.phase);
}

test "ble: non-zero latency return resets" {
    Fake.begin();
    Fake.state.latency_status = -1;
    var ble: TestBle = .{};
    try std.testing.expectError(error.MpslInit, ble.init(.crystal));
    const expected: []const Fake.Call = &(init_through_mpsl ++ .{ .latency, .reset });
    try std.testing.expectEqualDeep(expected, Fake.trace());
    try std.testing.expectEqual(.uninitialized, ble.phase);
}

test "ble: SWI5 before RTC1 starts stores a reading without the time_ready check" {
    Fake.begin();
    Fake.state.inject_init = true;
    var ble: TestBle = .{};
    try ble.init(.crystal);
    try std.testing.expectEqual(1, Fake.state.swi_injections);
    try std.testing.expectEqual(@as(?u64, 213), Fake.state.early_timestamp);
    try std.testing.expectEqual(@as(u64, 1007), ble.low_priority_pended_at);
}

test "ble: a pend outstanding at a stats read counts in that read and again in the next" {
    Fake.begin();
    var ble: TestBle = .{};
    try ble.init(.crystal);
    TestBle.swi5_interrupt();
    Fake.state.clock_us = 100;
    try std.testing.expectEqual(LowPriorityStats{ .handled = 1, .longest_gap_us = 100 }, ble.low_priority_stats());
    Fake.state.clock_us = 500;
    ble.service();
    try std.testing.expectEqual(LowPriorityStats{ .handled = 1, .longest_gap_us = 500 }, ble.low_priority_stats());
    try std.testing.expectEqual(LowPriorityStats{}, ble.low_priority_stats());
}

test "ble: low_priority_stats is zeros in uninitialized and init_failed without reading the clock" {
    Fake.begin();
    Fake.state.init_status = Fake.err_invalid;
    Fake.state.inject_init = true;
    var ble: TestBle = .{};
    try std.testing.expectEqual(LowPriorityStats{}, ble.low_priority_stats());
    try std.testing.expectError(error.MpslInit, ble.init(.crystal));
    try std.testing.expect(ble.low_priority_pending);
    try std.testing.expectEqual(LowPriorityStats{}, ble.low_priority_stats());
    try std.testing.expectEqual(0, Fake.state.clock_reads);
}

test "ble: hfclk_request polls with service and fails past 14 ms" {
    Fake.begin();
    var ble: TestBle = .{};
    try ble.init(.crystal);
    TestBle.swi5_interrupt();
    Fake.state.count = 0;
    Fake.state.process_us = 14_001;
    Fake.state.inject_process = true;
    Fake.state.hfclk_ready_after_process = true;
    try std.testing.expectError(error.HfclkUnavailable, ble.request_clock());
    try std.testing.expectEqualDeep(@as([]const Fake.Call, &.{
        .hfclk_request, .hfclk_poll, .lock, .unlock, .process, .unchecked_time, .hfclk_release,
    }), Fake.trace());
    try std.testing.expectEqual(1, Fake.state.swi_injections);
    try std.testing.expect(Fake.state.hfclk_available);
    try std.testing.expectEqual(@as(u64, 14_001), Fake.state.clock_us);
    try std.testing.expectEqual(0, ble.hfclk_requests);
}

test "ble: HFCLK uses one request and release for overlapping users" {
    Fake.begin();
    var ble: TestBle = .{};
    try ble.init(.crystal);
    Fake.state.count = 0;
    Fake.state.hfclk_available = true;
    try ble.request_clock();
    try ble.request_clock();
    try ble.release_clock();
    try ble.release_clock();
    try std.testing.expectEqualDeep(@as([]const Fake.Call, &.{ .hfclk_request, .hfclk_poll, .hfclk_release }), Fake.trace());
}

test "ble: RC calibration is due every four seconds" {
    Fake.begin();
    var ble: TestBle = .{};
    try ble.init(.rc);
    Fake.state.count = 0;
    Fake.state.clock_us = calibration_interval_us - 1;
    ble.service();
    Fake.state.clock_us += 1;
    ble.service();
    Fake.state.clock_us += calibration_interval_us;
    ble.service();
    try std.testing.expectEqualDeep(@as([]const Fake.Call, &.{
        .calibrate, .calibrate,
    }), Fake.trace());
}

test "identity: FICR address becomes a valid static address" {
    Fake.begin();
    const address = try static_address();
    try std.testing.expectEqual([6]u8{ 0x10, 0x32, 0x54, 0x76, 0x29, 0xf6 }, address);
    const random = std.mem.readInt(u48, &address, .little) & std.math.maxInt(u46);
    try std.testing.expect(random != 0 and random != std.math.maxInt(u46));
}

test "identity: all-zero and all-one FICR random bits prevent enabling SDC" {
    const ficr = microzig.chip.peripherals.FICR;
    for ([_][2]u32{ .{ 0, 0xffffc000 }, .{ 0xffffffff, 0x00003fff } }) |words| {
        Fake.begin();
        ficr.DEVICEADDR[0].raw = words[0];
        ficr.DEVICEADDR[1].raw = words[1];
        try std.testing.expectError(error.InvalidStaticAddress, static_address());

        var ble: TestBle = .{};
        try ble.init(.crystal);
        Fake.state.count = 0;
        try std.testing.expectError(error.InvalidStaticAddress, ble.enable());
        try std.testing.expectEqual(.failed, ble.phase);
        try std.testing.expectEqual(0, Fake.state.count);
        try std.testing.expectError(error.Failed, ble.enable());
    }
}

test "ble: coexistence HFCLK acquisition releases an unready clock even when HAL time stops" {
    Fake.begin();
    var ble: TestBle = .{};
    try ble.init(.crystal);
    Fake.state.count = 0;
    Fake.state.quiet_clock_wait = true;
    Fake.state.hfclk_available = false;
    const started = Fake.state.clock_us;
    try std.testing.expectError(error.HfclkUnavailable, ble.request_clock_bounded());
    try std.testing.expectEqual(started, Fake.state.clock_us);
    try std.testing.expectEqual(0, ble.hfclk_requests);
    try std.testing.expectEqualSlices(Fake.Call, &.{ .hfclk_request, .hfclk_release }, Fake.trace());
}
